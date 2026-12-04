import Dispatch
import Foundation
import TestSupport
import Testing
@testable import BridgeEngine

/// Review M1 (Nov 11): 0.1.135 gave each codec call (a transcoder made or torn down, a snapshot's JPEG work, a straightening) a thread of its own,
/// with no limit. Calls wedged in a codec (a VideoToolbox session that never returns, on a Mac) piled up threads until the process had no more,
/// and on the box a burst of snapshot work all started at once. At most `CodecOffload.width` run now; the others wait for a slot, holding no
/// thread, and are given up at their deadline.
@Suite struct CodecOffloadTests {
    @Test(.timeLimit(.minutes(1))) func aBurstOfCodecWorkRunsAtMostWidthAtOnceAndAllOfIt() async throws {
        let width = CodecOffload.width
        let calls = width * 2   // the offload is the process's: other tests' codec work waits at most two rounds of 50 ms
        let running = Box(0), peak = Box(0)
        let results = try await withThrowingTaskGroup(of: Int.self) { group -> [Int] in
            for number in 0..<calls {
                group.addTask {
                    try await CodecOffload.run(deadline: .seconds(30)) {
                        let now = running.update { count -> Int in count += 1; return count }
                        peak.update { $0 = max($0, now) }
                        Thread.sleep(forTimeInterval: 0.05)
                        running.update { $0 -= 1 }
                        return number
                    }
                }
            }
            var all: [Int] = []
            for try await result in group { all.append(result) }
            return all
        }
        #expect(results.sorted() == Array(0..<calls), "every call ran")
        #expect(peak.value <= width, "\(peak.value) codec calls ran at once")
    }
}
