import TabConnection
import TabProtocol
import XCTest
@testable import TabMobileKit

final class ConnectorTests: XCTestCase {
    func testAnIncompatibleTabWinsOverAnAddressThatTimedOut() {
        let errors: [Error] = [ClientError.versionUnsupported(server: []), ClientError.timeout]
        XCTAssertEqual(Connector.failure(errors), .incompatible)
    }

    func testAServerThatAnsweredExplainsMoreThanAnUnreachableAddress() {
        let errors: [Error] = [ClientError.protocolViolation("bad hello"), ClientError.transport("refused"),
                               CancellationError()]
        XCTAssertEqual(Connector.failure(errors), .unreachable(ClientError.protocolViolation("bad hello").description))
    }

    func testCancellationsDontHideTheRealFailure() {
        let errors: [Error] = [ClientError.timeout, CancellationError()]
        XCTAssertEqual(Connector.failure(errors), .unreachable(ClientError.timeout.description))
        XCTAssertEqual(Connector.failure([]), .unreachable("no answer"))
    }
}
