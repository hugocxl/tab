import Foundation
import XCTest
@testable import TabCore

final class ProcessRunnerTests: XCTestCase {
    /// Blocking work, such as a tool that hangs, must not hold the cooperative pool: with
    /// every pool thread blocked, no Swift task in the process runs, and in `tabd` every
    /// agent submission timed out.
    func testBlockingWorkLeavesTheCooperativePoolFree() async throws {
        let release = DispatchSemaphore(value: 0)
        let count = ProcessInfo.processInfo.activeProcessorCount * 2
        let blocked = (0 ..< count).map { _ in
            Task { try await runBlocking { release.wait() } }
        }
        let started = Date()
        let answered = await Task { 42 }.value
        XCTAssertEqual(answered, 42)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        for _ in 0 ..< count { release.signal() }
        for task in blocked { try await task.value }
    }

    /// A tool that never exits is killed at its deadline instead of blocking its caller.
    func testHungToolEndsAtItsDeadline() async throws {
        let started = Date()
        do {
            _ = try await runBlocking { try ProcessRunner.run("/bin/sleep", ["30"], timeout: 0.5) }
            XCTFail("sleep should have timed out")
        } catch let failure as ProcessFailure {
            XCTAssertEqual(failure, .timedOut("sleep"))
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }
}
