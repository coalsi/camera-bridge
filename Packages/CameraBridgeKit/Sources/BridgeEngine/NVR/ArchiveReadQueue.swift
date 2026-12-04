import BridgeSupport
import Foundation
import Synchronization

/// Runs blocking disk reads on threads of their own, `width` at a time, each with a deadline (Mac spec 3 and 7: nothing on the cooperative pool
/// touches the disk). A read that is still waiting for a slot or running when its deadline passes is reported as `ArchiveError.timedOut`;
/// a waiting one is dropped, a running one finishes on its own thread (its result is discarded) and keeps its slot until it returns. A read
/// whose caller is cancelled while it waits is dropped too: it would run for nobody, ahead of the reads that still want an answer.
///
/// The slots are `BlockingSlots`: threads of the queue's own, each kept for the next read. Not one concurrent Dispatch queue: on Linux the
/// threads of every concurrent queue of a priority, and of Swift concurrency's tasks of that priority, are about as many as the cores, and
/// libdispatch adds one a second past that, so reads hung on a drive that stopped answering held up the box's own reads for seconds. (0.1.135
/// gave each slot a serial Dispatch queue instead; libdispatch ended its thread after 5 s idle, and the next read made a new one.)
final class ArchiveReadQueue: Sendable {
    private let slots: BlockingSlots
    let deadline: Duration
    var width: Int { slots.width }

    /// `name`: the name of the queue's threads, in a backtrace.
    init(width: Int = ArchiveConstants.maximumConcurrentReads, deadline: Duration = .seconds(ArchiveConstants.readDeadline), name: String = "NVR reads") {
        self.deadline = deadline
        slots = BlockingSlots(label: "CameraBridge.NVR.reads", width: width, threadName: name, qualityOfService: .userInitiated)
    }

    /// Reads (or runs anything blocking) with the queue's width and deadline. Throws `ArchiveError.timedOut` after the deadline, `CancellationError`
    /// when the caller is cancelled (at once, also while the read waits), otherwise what `work` throws.
    func run<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        do {
            return try await slots.run(deadline: deadline, work)
        } catch is DeadlineExceeded {
            throw ArchiveError.timedOut
        }
    }

    /// Slots held by reads and reads waiting for one (tests).
    var load: (running: Int, waiting: Int) { slots.load }
}

/// The open read handles (at most `ArchiveConstants.maximumOpenReadHandles`), least recently used closed first. A handle stays readable after
/// its file is unlinked, so a player in the middle of a file keeps reading what retention just deleted until the handle is retired.
final class ArchiveHandleCache: Sendable {
    /// Reads `count` bytes at `offset` of an open file (blocking; shorter at the end of the file). Tests replace it.
    typealias Reader = @Sendable (_ handle: FileHandle, _ offset: UInt64, _ count: Int) throws -> Data

    /// One open file. Reads on it are serial (seek, then read). `close` never waits for a read in progress (one hung in a drive that stopped
    /// answering would hold up whoever closes: `stop()`, the archive monitor when the drive goes away, the retention sweep): the handle is marked
    /// closed, no read starts on it any more, and the last read in progress closes it when it returns.
    private final class Entry: Sendable {
        private struct State {
            var handle: FileHandle?
            /// Reads that took the handle and have not returned.
            var readers = 0
            var closed = false
        }

        private let state: Mutex<State>
        /// Held across a read's seek and read, never by `close`.
        private let serial = Mutex(())
        private let reader: Reader

        init(_ handle: FileHandle, reader: @escaping Reader) {
            state = Mutex(State(handle: handle))
            self.reader = reader
        }

        /// nil when the entry was closed (evicted) meanwhile.
        func read(offset: UInt64, count: Int) throws -> Data? {
            guard let handle = state.withLock({ state -> FileHandle? in
                guard !state.closed, let handle = state.handle else { return nil }
                state.readers += 1
                return handle
            }) else { return nil }
            defer { finishedReading() }
            return try serial.withLock { _ in try reader(handle, offset, count) }
        }

        func close() {
            let handle = state.withLock { state -> FileHandle? in
                state.closed = true
                guard state.readers == 0 else { return nil }   // the last read closes it
                defer { state.handle = nil }
                return state.handle
            }
            try? handle?.close()
        }

        private func finishedReading() {
            let handle = state.withLock { state -> FileHandle? in
                state.readers -= 1
                guard state.closed, state.readers == 0 else { return nil }
                defer { state.handle = nil }
                return state.handle
            }
            try? handle?.close()
        }

        static func read(from handle: FileHandle, offset: UInt64, count: Int) throws -> Data {
            try handle.seek(toOffset: offset)
            var data = Data()
            data.reserveCapacity(count)
            while data.count < count {
                guard let piece = try handle.read(upToCount: count - data.count), !piece.isEmpty else { break }
                data.append(piece)
            }
            return data
        }
    }

    private struct State {
        var entries: [String: Entry] = [:]
        var order: [String] = []                       // least recently used first
        var retired: [String: ContinuousClock.Instant] = [:]
    }

    private let state = Mutex(State())
    private let reader: Reader
    let capacity: Int

    init(capacity: Int = ArchiveConstants.maximumOpenReadHandles, reader: @escaping Reader = ArchiveHandleCache.readAt) {
        self.capacity = max(1, capacity)
        self.reader = reader
    }

    /// The reader every cache uses unless a test gives it another.
    static let readAt: Reader = { handle, offset, count in try Entry.read(from: handle, offset: offset, count: count) }

    var openCount: Int { state.withLock { $0.entries.count } }

    func isOpen(_ segment: String) -> Bool { state.withLock { $0.entries[segment] != nil } }

    /// `count` bytes at `offset` of the file at `url` (shorter at the end of the file). Opens the file when it is not open (blocking).
    func read(segment: String, url: URL, offset: UInt64, count: Int) throws -> Data {
        let entry = try entry(for: segment, url: url)
        var first: Data?
        var failure: (any Error)?
        do { first = try entry.read(offset: offset, count: count) } catch { failure = error }
        if let first, first.count == count { return first }
        if first != nil || failure != nil {
            // Short or failed: the real end of the file, or a handle gone stale (the volume it was opened on went away and came back, and a stale handle reads
            // nothing or fails for good: the store took that for a damaged file, quarantined it, and the footage stayed unplayable until a restart). Ask again
            // through a new handle; when that does better, the cached one is replaced. When it does not, the first answer stands.
            if let fresh = try? FileHandle(forReadingFrom: url) {
                defer { try? fresh.close() }
                if let again = try? reader(fresh, offset, count), again.count > (first?.count ?? -1) {
                    replace(segment: segment, stale: entry)
                    return again
                }
            }
            if let failure { throw failure }
            if let first { return first }
        }
        // Closed by an eviction between the lookup and the read: a private handle for this one read.
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try reader(handle, offset, count)
    }

    /// Drops the cached handle `stale` of `segment` (if it is still the cached one) and closes it; the next read opens the file again.
    private func replace(segment: String, stale: Entry) {
        let dropped = state.withLock { state -> Bool in
            guard let current = state.entries[segment], current === stale else { return false }
            state.entries[segment] = nil
            state.order.removeAll { $0 == segment }
            state.retired[segment] = nil
            return true
        }
        if dropped { stale.close() }
    }

    /// Closes the handle of `segment` once `grace` has passed (retention deleted the file; its space is free only when the last handle closes).
    func retire(_ segment: String) {
        state.withLock { state in
            if state.entries[segment] != nil { state.retired[segment] = .now }
        }
    }

    /// Closes the handles retired at least `grace` ago.
    func sweep(grace: Duration) {
        let expired = state.withLock { state -> [Entry] in
            let due = state.retired.filter { $0.value.duration(to: .now) >= grace }.map(\.key)
            var entries: [Entry] = []
            for segment in due {
                state.retired[segment] = nil
                state.order.removeAll { $0 == segment }
                if let entry = state.entries.removeValue(forKey: segment) { entries.append(entry) }
            }
            return entries
        }
        expired.forEach { $0.close() }
    }

    func closeAll() {
        let all = state.withLock { state -> [Entry] in
            let all = Array(state.entries.values)
            state = State()
            return all
        }
        all.forEach { $0.close() }
    }

    private func entry(for segment: String, url: URL) throws -> Entry {
        if let existing = state.withLock({ state -> Entry? in
            guard let entry = state.entries[segment] else { return nil }
            state.order.removeAll { $0 == segment }
            state.order.append(segment)
            return entry
        }) { return existing }
        let opened = Entry(try FileHandle(forReadingFrom: url), reader: reader)   // blocking, outside the lock
        let (entry, evicted) = state.withLock { state -> (Entry, [Entry]) in
            if let existing = state.entries[segment] { return (existing, [opened]) }   // another read opened it first
            state.entries[segment] = opened
            state.order.append(segment)
            state.retired[segment] = nil
            var evicted: [Entry] = []
            while state.entries.count > capacity, let oldest = state.order.first {
                state.order.removeFirst()
                state.retired[oldest] = nil
                if let victim = state.entries.removeValue(forKey: oldest) { evicted.append(victim) }
            }
            return (opened, evicted)
        }
        evicted.forEach { $0.close() }
        return entry
    }
}

/// Recently read fragment bytes, at most `capacity` bytes in all, least recently used out first (the 64 MB cache of Mac spec 7). Every
/// operation is constant time (amortized): it runs under the store's lock, which the recorders take for every fragment they write, and finding
/// the least recently used entry by scanning all of them made planning a long clip (thousands of small header parts, then 1 MB fragments, each
/// evicting a thousand) hold that lock for tens of millions of comparisons.
struct ArchiveBlockCache: Sendable {
    struct Key: Hashable, Sendable {
        var segment: String
        var offset: UInt64
        var length: Int
    }

    private var entries: [Key: (data: Data, used: UInt64)] = [:]
    /// The entries by the tick they were last used at. Ticks only count up, so the least recently used entry is the one at the lowest tick still
    /// here: `oldest` walks up to it, past ticks whose entries were used again or removed (each tick is passed once).
    private var byUse: [UInt64: Key] = [:]
    private var oldest: UInt64 = 1
    /// The keys of each segment (`remove(segment:)`).
    private var bySegment: [String: Set<Key>] = [:]
    private var tick: UInt64 = 0
    private(set) var bytes = 0
    let capacity: Int

    init(capacity: Int = ArchiveConstants.readCacheBytes) { self.capacity = max(0, capacity) }

    var count: Int { entries.count }

    mutating func data(for key: Key) -> Data? {
        guard var entry = entries[key] else { return nil }
        byUse[entry.used] = nil
        tick &+= 1
        entry.used = tick
        entries[key] = entry
        byUse[tick] = key
        return entry.data
    }

    mutating func insert(_ data: Data, for key: Key) {
        guard data.count <= capacity else { return }
        if let old = entries[key] {
            bytes -= old.data.count
            byUse[old.used] = nil
        }
        tick &+= 1
        entries[key] = (data, tick)
        byUse[tick] = key
        bySegment[key.segment, default: []].insert(key)
        bytes += data.count
        while bytes > capacity, let victim = takeLeastRecentlyUsed() { drop(victim) }
    }

    /// Forgets everything cached for `segment`.
    mutating func remove(segment: String) {
        guard let keys = bySegment.removeValue(forKey: segment) else { return }
        for key in keys {
            guard let entry = entries.removeValue(forKey: key) else { continue }
            byUse[entry.used] = nil
            bytes -= entry.data.count
        }
    }

    mutating func removeAll() {
        entries = [:]
        byUse = [:]
        bySegment = [:]
        oldest = tick &+ 1
        bytes = 0
    }

    private mutating func takeLeastRecentlyUsed() -> Key? {
        while oldest <= tick {
            defer { oldest += 1 }
            if let key = byUse.removeValue(forKey: oldest) { return key }
        }
        return nil
    }

    private mutating func drop(_ key: Key) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        bytes -= entry.data.count
        bySegment[key.segment]?.remove(key)
        if bySegment[key.segment]?.isEmpty == true { bySegment[key.segment] = nil }
    }
}

/// How file errors become archive errors, and how they are said in the log (never with a path).
enum ArchiveErrors {
    static func map(_ error: any Error) -> ArchiveError {
        if let archive = error as? ArchiveError { return archive }
        let ns = error as NSError
        let missing = [CocoaError.Code.fileNoSuchFile.rawValue, CocoaError.Code.fileReadNoSuchFile.rawValue]
        if ns.domain == NSCocoaErrorDomain, missing.contains(ns.code) { return .fileGone }
        let posixMissing = [Int(POSIXErrorCode.ENOENT.rawValue), Int(POSIXErrorCode.ENOTDIR.rawValue)]
        if ns.domain == NSPOSIXErrorDomain, posixMissing.contains(ns.code) { return .fileGone }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain, posixMissing.contains(underlying.code) {
            return .fileGone
        }
        return .unreadable("The recordings drive reported an error.")
    }

    /// "file error 513" / "POSIX error 13": enough to look up, nothing that names a file.
    static func brief(_ error: any Error) -> String {
        let ns = error as NSError
        return ns.domain == NSPOSIXErrorDomain ? "POSIX error \(ns.code)" : "error \(ns.code)"
    }
}
