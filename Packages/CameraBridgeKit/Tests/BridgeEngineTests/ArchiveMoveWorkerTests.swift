#if os(Linux)
import Foundation
#if canImport(Glibc)
import Glibc
#endif
import Testing
@testable import BridgeEngine

/// The archive mover's thread runs at `nice` 19 and in the idle I/O class (on the box, `ArchivePlatformPolicy.lowerThreadPriority`). On Linux a thread
/// starts with its creator's priority: when the mover's thread itself handed a move's result to its caller, and the cooperative pool had no thread
/// free (idle threads end after 5 s), libdispatch made one there, from the mover's thread, and that thread and the ones it made in turn ran the
/// engine's work at the mover's priority from then on (review O1, Nov 11). The caller is now answered from a thread of normal priority.
@Suite(.timeLimit(.minutes(1))) struct ArchiveMoveWorkerTests {
    static func nice() -> Int32 {
        errno = 0
        return getpriority(__priority_which_t(PRIO_PROCESS.rawValue), 0)
    }

    @Test func theMoversCallerGoesOnAtItsOwnPriorityNotTheMoversThread() async throws {
        let worker = ArchiveMoveWorker(prepare: { _ = setpriority(__priority_which_t(PRIO_PROCESS.rawValue), 0, 19) })
        let before = Self.nice()
        let moverNice = await worker.run { () -> Int32 in
            Thread.sleep(forTimeInterval: 6)   // a move long enough for the pool's idle threads to end
            return Self.nice()
        }
        #expect(moverNice == 19, "the move ran at the mover's priority")
        #expect(Self.nice() == before, "the caller went on at nice \(Self.nice()), on a thread the mover's made")
        let next = await Task.detached { Self.nice() }.value
        #expect(next == before, "and so did the work after it: nice \(next)")
    }
}
#endif
