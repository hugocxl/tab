import Foundation
import XCTest
@testable import TabProtocol

/// Checkpoint requests, review context and rewinds round-trip and stay within bounds.
final class AgentCheckpointProtocolTests: XCTestCase {
    func testNewRequestsRoundTripAndAreBounded() throws {
        let session = SessionId(), archive = SessionId()
        for request in [AgentConversationRequest.rewind(session: session, at: "u", archive: archive, revision: 4, restoreFiles: true, force: false),
                        .retryCheckpoint(session: session, turn: UUID().uuidString)] {
            XCTAssertEqual(try WireJSON.decode(AgentConversationRequest.self, from: WireJSON.encode(request)), request)
            XCTAssertNoThrow(try request.validate())
            XCTAssertEqual(request.session, session)
        }
        XCTAssertThrowsError(try AgentConversationRequest.rewind(session: session, at: "u", archive: session, revision: 0,
                                                                 restoreFiles: false, force: false).validate())
        XCTAssertThrowsError(try AgentConversationRequest.retryCheckpoint(session: session, turn: "not a turn").validate())
        XCTAssertThrowsError(try AgentCheckpointRequest(session: session, checkpoint: UUID().uuidString, context: -1).validate())
        XCTAssertThrowsError(try AgentCheckpointRequest(session: session, checkpoint: UUID().uuidString,
                                                        context: AgentCheckpointRequest.wholeFile + 1).validate())
        let reply = AgentConversationReply.rewound(AgentRewindReply(snapshot: nil, files: AgentRevertReply(conflicts: ["a"])))
        XCTAssertEqual(try WireJSON.decode(AgentConversationReply.self, from: WireJSON.encode(reply)), reply)
        XCTAssertNoThrow(try reply.validate())
    }

    func testASnapshotRejectsAnUnboundedRecordingReason() {
        var turn = AgentChatTurn(userItemID: "u", startedAt: Date(timeIntervalSince1970: 0))
        turn.checkpointStatus = AgentTurnCheckpointStatus(state: .unavailable)
        turn.checkpointStatus?.reason = String(repeating: "x", count: AgentTurnCheckpointStatus.maxReasonBytes + 1)
        let snapshot = AgentChatSnapshot(session: SessionId(), repository: RepositoryId(), provider: .claude, turns: [turn],
                                         items: [.init(id: "u", kind: .user, text: "Hi")])
        XCTAssertThrowsError(try snapshot.validate())
    }
}
