import BridgeSupport
import Dispatch
import Foundation
import Synchronization
import Testing

private final class Counter<Value: Sendable>: Sendable {
    private let storage: Mutex<Value>
    init(_ value: Value) { storage = Mutex(value) }
    var value: Value { storage.withLock { $0 } }
    @discardableResult
    func update<T>(_ change: (inout Value) -> T) -> T { storage.withLock { change(&$0) } }
}

private func eventually(timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

private struct Boom: Error, Equatable {}

/// A thread handed out of the work (`Thread` is not `Sendable`; the test only reads `isFinished`).
private final class ThreadHandle: @unchecked Sendable {
    let thread: Thread
    init() { thread = Thread.current }
    var isFinished: Bool { thread.isFinished }
}

/// The package's blocking work on threads of its own (`BlockingSlots`): the NVR's reads, the live view's and snapshots' codec work, the Linux
/// transport's name lookups.
@Suite(.timeLimit(.minutes(1))) struct BlockingSlotsTests {
    @Test func runsAtMostWidthCallsAtOnceAndEveryOne() async throws {
        let slots = BlockingSlots(label: "test.width", width: 3)
        let running = Counter(0), peak = Counter(0)
        let gate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<10 { gate.signal() } }
        let results = try await withThrowingTaskGroup(of: Int.self) { group -> [Int] in
            for number in 0..<10 {
                group.addTask {
                    try await slots.run(deadline: .seconds(30)) {
                        let now = running.update { count -> Int in count += 1; return count }
                        peak.update { $0 = max($0, now) }
                        gate.wait()
                        running.update { $0 -= 1 }
                        return number
                    }
                }
            }
            #expect(await eventually { running.value == 3 && slots.load.waiting == 7 }, "three run, seven wait: \(slots.load)")
            #expect(slots.threadCount == 3, "a thread for each slot in use, none for the calls that wait")
            for _ in 0..<10 { gate.signal() }
            var all: [Int] = []
            for try await result in group { all.append(result) }
            return all
        }
        #expect(results.sorted() == Array(0..<10) && peak.value == 3)
        #expect(await eventually { slots.load.running == 0 && slots.load.waiting == 0 }, "the slots are free again")
    }

    @Test func aCallStillWaitingAtItsDeadlineIsDroppedAndNeverRuns() async throws {
        let slots = BlockingSlots(label: "test.waiting-deadline", width: 1)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stuck = Task { try await slots.run(deadline: .seconds(30)) { gate.wait(); return 1 } }
        #expect(await eventually { slots.load.running == 1 })
        let ran = Counter(false)
        let asked = ContinuousClock.now
        await #expect(throws: DeadlineExceeded.self) { try await slots.run(deadline: .milliseconds(200)) { ran.update { $0 = true }; return 2 } }
        #expect(asked.duration(to: .now) < .seconds(3), "answered at its deadline, not when the slot was free")
        #expect(slots.load.waiting == 0, "it left the queue")
        gate.signal()
        #expect(try await stuck.value == 1)
        #expect(try await slots.run(deadline: .seconds(30)) { 3 } == 3)
        #expect(!ran.value, "a call that gave up while waiting never runs")
    }

    @Test func aRunningCallPastItsDeadlineAnswersAtOnceKeepsItsSlotAndGivesItsResultToLate() async throws {
        let slots = BlockingSlots(label: "test.running-deadline", width: 1)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let late = Counter<Result<Int, any Error>?>(nil)
        let asked = ContinuousClock.now
        await #expect(throws: DeadlineExceeded.self) {
            try await slots.run(deadline: .milliseconds(200), late: { result in late.update { $0 = result } }) { gate.wait(); return 7 }
        }
        #expect(asked.duration(to: .now) < .seconds(3))
        #expect(slots.load.running == 1, "the work goes on in its slot")
        gate.signal()
        #expect(await eventually { late.value != nil })
        #expect(try late.value?.get() == 7, "what it returned after its caller was answered")
        #expect(await eventually { slots.load.running == 0 })
    }

    /// Review M4 (Nov 11): a caller cancelled while its read waited for a slot left the read in the queue; it ran later, for nobody, ahead of real
    /// requests, and held a slot meanwhile.
    @Test func aCallerCancelledWhileItsCallWaitsLeavesTheQueueAndTheCallNeverRuns() async throws {
        let slots = BlockingSlots(label: "test.cancel-waiting", width: 1)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stuck = Task { try await slots.run(deadline: .seconds(30)) { gate.wait(); return 1 } }
        #expect(await eventually { slots.load.running == 1 })
        let ran = Counter(false)
        let waiting = Task { try await slots.run(deadline: .seconds(30)) { ran.update { $0 = true }; return 2 } }
        #expect(await eventually { slots.load.waiting == 1 })
        let cancelled = ContinuousClock.now
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(cancelled.duration(to: .now) < .seconds(3), "answered at once")
        #expect(slots.load.waiting == 0, "it left the queue")
        gate.signal()
        #expect(try await stuck.value == 1)
        #expect(await eventually { slots.load.running == 0 })
        #expect(!ran.value)
    }

    @Test func aCallerCancelledBeforeItAsksNeverRunsItsWork() async throws {
        let slots = BlockingSlots(label: "test.cancel-before", width: 1)
        let ran = Counter(false)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await slots.run(deadline: .seconds(30)) { ran.update { $0 = true }; return 1 }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!ran.value && slots.load.running == 0 && slots.load.waiting == 0)
    }

    @Test func aRunningCallWhoseCallerIsCancelledAnswersAtOnceAndGivesItsResultToLate() async throws {
        let slots = BlockingSlots(label: "test.cancel-running", width: 1)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let late = Counter<Result<Int, any Error>?>(nil)
        let call = Task { try await slots.run(deadline: .seconds(30), late: { result in late.update { $0 = result } }) { gate.wait(); return 5 } }
        #expect(await eventually { slots.load.running == 1 })
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
        gate.signal()
        #expect(await eventually { late.value != nil })
        #expect(try late.value?.get() == 5)
    }

    @Test func theWorksErrorsPassThrough() async {
        let slots = BlockingSlots(label: "test.errors", width: 2)
        await #expect(throws: Boom.self) { try await slots.run(deadline: .seconds(5)) { () throws -> Int in throw Boom() } }
        #expect(await eventually { slots.load.running == 0 })
    }

    @Test func workSubmittedWithoutACallerWaitsForASlotAndRuns() async throws {
        let slots = BlockingSlots(label: "test.submit", width: 1)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let stuck = Task { try await slots.run(deadline: .seconds(30)) { gate.wait(); return 1 } }
        #expect(await eventually { slots.load.running == 1 })
        let ran = Counter(false)
        slots.submit { ran.update { $0 = true } }
        #expect(slots.load.waiting == 1 && !ran.value, "it waits for the slot")
        gate.signal()
        _ = try await stuck.value
        #expect(await eventually { ran.value })
    }

    @Test func workRunsUnderTheLabelOnAThreadOfItsName() async throws {
        let slots = BlockingSlots(label: "test.where", width: 1, threadName: "test slots")
        let name = try await slots.run(deadline: .seconds(10)) { Thread.current.name }
        #expect(name == "test slots")
        // Linux takes at most 15 bytes and silently keeps the old name for a longer one.
        let long = BlockingSlots(label: "test.long", width: 1, threadName: "a name longer than fifteen bytes")
        #expect(try await long.run(deadline: .seconds(10)) { Thread.current.name } == "a name longer t")
        #if canImport(Darwin)
        let label = try await slots.run(deadline: .seconds(10)) { String(cString: __dispatch_queue_get_label(nil)) }
        #expect(label == "test.where")
        #endif
    }

    @Test func prepareThreadRunsOnceOnEachNewThread() async throws {
        let prepared = Counter(0)
        let slots = BlockingSlots(label: "test.prepare", width: 2) { prepared.update { $0 += 1 } }
        for _ in 0..<5 { _ = try await slots.run(deadline: .seconds(10)) { 0 } }
        #expect(prepared.value == 1, "one thread did all five, one after the other")
    }

    /// Item 7 (Nov 12): libdispatch ends a worker idle for 5 s, so work that came every 10 s (the box logged one every 10.0 s) made a new thread each
    /// time. A slot's thread waits `idleLifetime` (2 minutes unless set) for the next call.
    @Test(.timeLimit(.minutes(1))) func aSlotsThreadWaitsForTheNextCallLongerThanDispatchsFiveSeconds() async throws {
        let slots = BlockingSlots(label: "test.keep", width: 1)
        let marker = UUID().uuidString
        try await slots.run(deadline: .seconds(10)) { Thread.current.threadDictionary["test.keep"] = marker }
        try await Task.sleep(for: .seconds(6))
        let found = try await slots.run(deadline: .seconds(10)) { Thread.current.threadDictionary["test.keep"] as? String }
        #expect(found == marker, "the same thread, 6 s later")
        #expect(slots.threadCount == 1)
    }

    @Test func anIdleThreadEndsAfterItsLifetimeAndANewOneComesForTheNextCall() async throws {
        let prepared = Counter(0)
        let slots = BlockingSlots(label: "test.idle", width: 1, idleLifetime: .milliseconds(200)) { prepared.update { $0 += 1 } }
        let first = try await slots.run(deadline: .seconds(10)) { ThreadHandle() }
        #expect(await eventually { slots.threadCount == 0 && first.isFinished }, "the thread ended")
        #expect(try await slots.run(deadline: .seconds(10)) { 9 } == 9)
        #expect(prepared.value == 2)
    }

    @Test func theThreadsEndWhenTheSlotsAreReleased() async throws {
        var slots: BlockingSlots? = BlockingSlots(label: "test.release", width: 2)
        let thread = try await slots?.run(deadline: .seconds(10)) { ThreadHandle() }
        #expect(slots?.threadCount == 1)
        slots = nil
        #expect(await eventually { thread?.isFinished == true }, "an idle thread ends with its slots")
    }

    /// Calls hung in a drive or a codec hold threads of their own: more of them than the machine has cores leave Swift concurrency's cooperative
    /// threads free (on Linux, work blocked on a concurrent Dispatch queue held them, and libdispatch adds one a second).
    @Test func hungCallsHoldNoThreadOfTheCooperativePool() async throws {
        let hung = ProcessInfo.processInfo.activeProcessorCount + 4
        let slots = BlockingSlots(label: "test.hung", width: hung)
        let gate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<hung { gate.signal() } }
        let inside = Counter(0)
        for _ in 0..<hung { Task.detached { _ = try? await slots.run(deadline: .seconds(30)) { inside.update { $0 += 1 }; gate.wait() } } }
        #expect(await eventually { inside.value == hung }, "every hung call is running: \(inside.value) of \(hung)")
        let asked = ContinuousClock.now
        let waited = await Task.detached { asked.duration(to: .now) }.value
        #expect(waited < .seconds(2), "other work waited \(waited) for a cooperative thread")
    }
}
