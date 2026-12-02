import XCTest
@testable import TabMobileKit

@MainActor
final class ReconnectPolicyTests: XCTestCase {
    func testBackoffDoublesUpToFifteenSeconds() {
        XCTAssertEqual((0...7).map(ServerModel.retryDelay(afterFailures:)), [1, 1, 2, 4, 8, 15, 15, 15])
    }

    func testOnlyAConnectionThatHeldReconnectsAtOnce() {
        XCTAssertTrue(ServerModel.reconnectsAtOnce(lasted: ServerModel.stableConnection + 1))
        XCTAssertFalse(ServerModel.reconnectsAtOnce(lasted: 0.2), "a Mac that drops the connection at once backs off")
        XCTAssertFalse(ServerModel.reconnectsAtOnce(lasted: nil), "one that never got ready backs off")
    }
}
