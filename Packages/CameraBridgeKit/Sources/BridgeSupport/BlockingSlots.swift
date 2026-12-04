import Dispatch
import Foundation
import Synchronization

/// Runs blocking work (disk reads, codec calls, name lookups) on threads of its own, never on Swift concurrency's cooperative ones, at most `width`
/// at a time, each call with a deadline. Each slot is a thread that stays for the next call (`idleLifetime`).
///
/// - **Bounded.** A call waits for a free slot and holds nothing while it waits: no thread, no slot. A call that is still waiting when its deadline
///   passes, or whose caller is cancelled, leaves the queue and never runs. A call already running when that happens keeps its slot until its work
///   returns (it cannot be stopped); its caller gets `DeadlineExceeded` (or `CancellationError`) at once, and `late` gets the result. So however many
///   calls hang, at most `width` threads hang with them.
/// - **Its own threads.** Not Dispatch's: on Linux libdispatch gives every concurrent queue of a priority, and Swift concurrency's tasks of that
///   priority, one pool of about as many threads as the cores (four on the box), adding one a second past that. Work that blocks there holds up
///   everything else of its priority. Serial queues get a thread at once, but libdispatch ends a worker that has been idle for 5 s, so work that
///   comes every few seconds made a new thread each time (and on the box, each new userInitiated worker logged a line that it could not raise its
///   priority). A slot's thread here is made when the slot is first used and ends after `idleLifetime` without work, or when the slots are released.
/// - **Named.** Each thread is called `threadName` (what a backtrace shows; on Linux libdispatch names all of its workers "DispatchWorker"), and
///   each call's work runs inside a serial Dispatch queue labelled `label` (`DispatchQueue.sync` on the slot's own thread), so
///   `__dispatch_queue_get_label(nil)` names it, as it did when the work ran on a queue of that label.
///
/// A thread starts at the priority of the thread that made it (on Linux a thread inherits its creator's `nice` value and I/O class, and Foundation
/// does not apply `qualityOfService` there); `prepareThread` runs first on each new thread, to set its own.
package final class BlockingSlots: Sendable {
    /// The label of the queue each call's work runs in.
    package let label: String
    package let width: Int
    private let core: Core

    /// `threadName`: the threads' name (its first 15 bytes, Linux's limit); `label` when nil. `idleLifetime`: how long a slot's thread waits for
    /// another call before it ends.
    package init(label: String, width: Int, threadName: String? = nil, qualityOfService: QualityOfService = .userInitiated,
                 idleLifetime: Duration = .seconds(120), prepareThread: (@Sendable () -> Void)? = nil) {
        self.label = label
        self.width = max(1, width)
        core = Core(label: label, width: self.width, threadName: threadName ?? label, qualityOfService: qualityOfService,
                    idleLifetime: idleLifetime, prepareThread: prepareThread)
    }

    deinit {
        core.close()
    }

    /// `work` on a slot's thread, and what it returns or throws. Throws `DeadlineExceeded` once `deadline` passes and `CancellationError` when the
    /// caller is cancelled, at once in both cases, whether the work waited or ran (a call that waited never runs then). `late` receives the result of
    /// work that ran on after its caller was answered that way (nobody uses it: release what it holds).
    package func run<Value: Sendable>(deadline: Duration, late: (@Sendable (Result<Value, any Error>) -> Void)? = nil,
                                      _ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        let call = Call<Value>()
        let core = core
        let id = core.register()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, any Error>) in
                call.attach(continuation)
                let queued = core.submit(Core.Job(id: id) {
                    let result = Result { try work() }
                    if !call.settle(result) { late?(result) }
                })
                guard queued else {
                    call.settle(.failure(CancellationError()))   // cancelled before it was queued
                    return
                }
                call.setTimer(Task {
                    try? await Task.sleep(for: deadline)
                    guard !Task.isCancelled else { return }
                    core.withdraw(id)   // a call still waiting never runs; a running one keeps its slot until its work returns
                    call.settle(.failure(DeadlineExceeded(limit: deadline)))
                })
            }
        } onCancel: {
            core.withdraw(id)
            call.settle(.failure(CancellationError()))
        }
    }

    /// `work` on a slot's thread when one is free, with nobody waiting for it and no deadline (a teardown that must run).
    package func submit(_ work: @escaping @Sendable () -> Void) {
        _ = core.submit(Core.Job(id: core.register(), start: work))
    }

    /// Slots held (by calls running or about to) and calls waiting for one.
    package var load: (running: Int, waiting: Int) { core.load }

    /// The slots' threads alive now (tests).
    package var threadCount: Int { core.threadCount }
}

/// One `run` call: its caller's continuation, the first outcome, the deadline's timer.
private final class Call<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, any Error>?
        var outcome: Result<Value, any Error>?
        var timer: Task<Void, Never>?
    }

    private let state = Mutex(State())

    func attach(_ continuation: CheckedContinuation<Value, any Error>) {
        let early = state.withLock { state -> Result<Value, any Error>? in
            if let outcome = state.outcome { return outcome }   // the caller was cancelled before it got here
            state.continuation = continuation
            return nil
        }
        if let early { continuation.resume(with: early) }
    }

    func setTimer(_ timer: Task<Void, Never>) {
        let settled = state.withLock { state -> Bool in
            guard state.outcome == nil else { return true }
            state.timer = timer
            return false
        }
        if settled { timer.cancel() }
    }

    /// Answers the caller with `result` unless it was answered before; true if this call did.
    @discardableResult
    func settle(_ result: Result<Value, any Error>) -> Bool {
        let won = state.withLock { state -> (CheckedContinuation<Value, any Error>?, Task<Void, Never>?)? in
            guard state.outcome == nil else { return nil }
            state.outcome = result
            defer {
                state.continuation = nil
                state.timer = nil
            }
            return (state.continuation, state.timer)
        }
        guard let (continuation, timer) = won else { return false }
        timer?.cancel()
        continuation?.resume(with: result)
        return true
    }
}

/// The slots, the calls waiting for one and the threads; shared with the threads, which never keep `BlockingSlots` itself alive.
private final class Core: Sendable {
    struct Job: Sendable {
        let id: UInt64
        let start: @Sendable () -> Void
    }

    private struct State {
        var nextID: UInt64 = 0
        /// Calls registered and not yet queued: a call withdrawn meanwhile is not queued.
        var registered: Set<UInt64> = []
        /// The slots nobody holds, the most recently used last (its thread is the likeliest to be alive).
        var free: [Int]
        /// The job each held slot's thread is to run next.
        var assigned: [Job?]
        var threadAlive: [Bool]
        var waiting: [Job] = []
        var closed = false
    }

    private let state: Mutex<State>
    private let queues: [DispatchQueue]
    private let wakes: [DispatchSemaphore]
    private let width: Int
    private let threadName: String
    private let qualityOfService: QualityOfService
    private let idleLifetime: Duration
    private let prepareThread: (@Sendable () -> Void)?

    init(label: String, width: Int, threadName: String, qualityOfService: QualityOfService, idleLifetime: Duration,
         prepareThread: (@Sendable () -> Void)?) {
        self.width = width
        self.threadName = String(decoding: Array(threadName.utf8.prefix(15)), as: UTF8.self)   // Linux refuses a longer one
        self.qualityOfService = qualityOfService
        self.idleLifetime = idleLifetime
        self.prepareThread = prepareThread
        let dispatchQoS: DispatchQoS = switch qualityOfService {
        case .userInteractive: .userInteractive
        case .userInitiated: .userInitiated
        case .utility: .utility
        case .background: .background
        default: .default
        }
        queues = (0..<width).map { _ in DispatchQueue(label: label, qos: dispatchQoS) }
        wakes = (0..<width).map { _ in DispatchSemaphore(value: 0) }
        state = Mutex(State(free: Array((0..<width).reversed()), assigned: Array(repeating: nil, count: width),
                            threadAlive: Array(repeating: false, count: width)))
    }

    var load: (running: Int, waiting: Int) { state.withLock { (width - $0.free.count, $0.waiting.count) } }

    var threadCount: Int { state.withLock { $0.threadAlive.filter { $0 }.count } }

    func register() -> UInt64 {
        state.withLock { state in
            state.nextID &+= 1
            state.registered.insert(state.nextID)
            return state.nextID
        }
    }

    /// Gives `job` a free slot (waking or making its thread) or queues it. False when it was withdrawn before it got here.
    func submit(_ job: Job) -> Bool {
        enum Start { case withdrawn, queued, wake(Int), spawn(Int) }
        let start = state.withLock { state -> Start in
            guard state.registered.remove(job.id) != nil else { return .withdrawn }
            guard let slot = state.free.popLast() else {
                state.waiting.append(job)
                return .queued
            }
            state.assigned[slot] = job
            guard !state.threadAlive[slot] else { return .wake(slot) }
            state.threadAlive[slot] = true
            return .spawn(slot)
        }
        switch start {
        case .withdrawn: return false
        case .queued: break
        case .wake(let slot): wakes[slot].signal()
        case .spawn(let slot): spawn(slot)
        }
        return true
    }

    /// The call `id` will not run if it has not started: not queued yet, or waiting for a slot. A running one is left alone.
    func withdraw(_ id: UInt64) {
        state.withLock { state in
            if state.registered.remove(id) != nil { return }
            if let position = state.waiting.firstIndex(where: { $0.id == id }) { state.waiting.remove(at: position) }
        }
    }

    /// No more calls come (`BlockingSlots` is gone): idle threads end now, busy ones once nothing is left for them.
    func close() {
        let idle = state.withLock { state -> [Int] in
            state.closed = true
            return (0..<width).filter { state.threadAlive[$0] && state.assigned[$0] == nil }
        }
        for slot in idle { wakes[slot].signal() }
    }

    private func spawn(_ slot: Int) {
        let thread = Thread { [self] in serve(slot) }
        thread.qualityOfService = qualityOfService
        thread.start()
    }

    private func serve(_ slot: Int) {
        Thread.current.name = threadName   // from the thread itself: on Linux, Foundation gives a name set before `start()` to no thread
        prepareThread?()
        while let job = next(for: slot) {
            // `sync`, so the work runs here, on the slot's own thread, inside the label's queue (whatever that queue targets). Never `async`: that would
            // hand it to one of libdispatch's threads, the shared pool this type exists to stay off.
            queues[slot].sync { job.start() }
            finished(slot)
        }
    }

    /// The next job of `slot`'s thread, waiting for one up to `idleLifetime`; nil when the thread is to end.
    private func next(for slot: Int) -> Job? {
        enum Next { case run(Job), wait, end }
        while true {
            let next = state.withLock { state -> Next in
                if let job = state.assigned[slot] {
                    state.assigned[slot] = nil
                    return .run(job)
                }
                guard !state.closed else {
                    state.threadAlive[slot] = false
                    return .end
                }
                return .wait
            }
            switch next {
            case .run(let job): return job
            case .end: return nil
            case .wait:
                guard wakes[slot].wait(timeout: .now() + idleLifetime.timeInterval) == .timedOut else { continue }
                let ends = state.withLock { state -> Bool in
                    guard state.assigned[slot] == nil else { return false }   // a job came just as the wait ran out
                    state.threadAlive[slot] = false
                    return true
                }
                if ends { return nil }
            }
        }
    }

    /// `slot`'s job returned: the slot passes to the next waiting job, or is free again.
    private func finished(_ slot: Int) {
        state.withLock { state in
            if state.waiting.isEmpty {
                state.free.append(slot)
            } else {
                state.assigned[slot] = state.waiting.removeFirst()
            }
        }
    }
}
