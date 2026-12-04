#if os(Linux)
import BridgeSupport
import Dispatch
import Foundation
#if canImport(Glibc)
import Glibc
#endif
import TestSupport
import Testing
@testable import PlatformLinux

/// Review O2 (Nov 11): a connection's name lookup (`getaddrinfo`, which blocks) ran on `DispatchQueue.global(qos: .userInitiated)`, and its timeout
/// on the shared socket queue: both on the pool of about one thread a core (four on the box) that the web server's accept handlers and every task of
/// that priority share, which libdispatch grows by one a second at most. With DNS not answering, a few hung lookups took it: new web connections
/// waited, and the lookups' own timeouts fired late. Lookups have a small pool of their own now: at most its width hang, the others wait holding
/// nothing and time out on time.
@Suite(.timeLimit(.minutes(1))) struct NameLookupsTests {
    @Test func hungLookupsHoldOnlyTheirOwnThreadsAndTheOthersTimeOutOnTime() async throws {
        let tries = ProcessInfo.processInfo.activeProcessorCount + 4
        let gate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<tries { gate.signal() } }
        let entered = Box(0)
        let lookups = NameLookups(width: 2) { _, _ in
            entered.update { $0 += 1 }
            gate.wait()   // DNS does not answer
            return []
        }
        let asked = ContinuousClock.now
        let timedOut = await withTaskGroup(of: Bool.self) { group -> Int in
            for _ in 0..<tries {
                group.addTask {
                    do {
                        _ = try await lookups.lookup("camera.invalid", port: 80, timeout: .seconds(1))
                        return false
                    } catch {
                        return (error as? TransportError) == .timedOut
                    }
                }
            }
            var count = 0
            for await result in group where result { count += 1 }
            return count
        }
        let took = asked.duration(to: .now)
        #expect(timedOut == tries, "every lookup timed out")
        #expect(took < .seconds(3), "on time, not when a thread came free: \(took)")
        #expect(entered.value == 2, "\(entered.value) lookups hung, each on a thread")
        let started = ContinuousClock.now
        let waited = await Task(priority: .userInitiated) { started.duration(to: .now) }.value
        #expect(waited < .seconds(1), "a task of the lookups' priority waited \(waited) for a thread")
    }

    @Test func aLookupAnswersWithWhatTheResolverFound() async throws {
        let lookups = NameLookups(width: 1)
        let found = try await lookups.lookup("localhost", port: 80, timeout: .seconds(5))
        #expect(!found.isEmpty && found.allSatisfy { $0.family == AF_INET || $0.family == AF_INET6 })
    }
}
#endif
