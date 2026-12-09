import TabProtocol
import XCTest
@testable import TabApp

final class AgentConversationSessionScopeTests: XCTestCase {
    func testFirstAuthoritativeHomeRemapBindsThenContainerChangesCannotRetargetBodyActions() {
        let session = SessionId(), serverHome = RepositoryId(), movedContainer = RepositoryId()
        var scope = AgentConversationSessionScope(session: session)
        XCTAssertTrue(scope.bind(snapshotSession: session, snapshotRepository: serverHome, containerRepository: serverHome))
        XCTAssertEqual(scope.repository, serverHome)
        XCTAssertTrue(scope.bind(snapshotSession: session, snapshotRepository: serverHome, containerRepository: movedContainer))
        XCTAssertEqual(scope.repository, serverHome, "A container move cannot change a saved conversation’s file/server authority")
        XCTAssertFalse(scope.bind(snapshotSession: session, snapshotRepository: movedContainer, containerRepository: movedContainer))
        XCTAssertEqual(scope.repository, serverHome)
    }

    func testWrongSessionOrUnrelatedFirstRepositoryCannotClaimScope() {
        let session = SessionId(), repository = RepositoryId()
        var scope = AgentConversationSessionScope(session: session)
        XCTAssertFalse(scope.bind(snapshotSession: SessionId(), snapshotRepository: repository, containerRepository: repository))
        XCTAssertFalse(scope.bind(snapshotSession: session, snapshotRepository: RepositoryId(), containerRepository: repository))
        XCTAssertNil(scope.repository)
    }
}
