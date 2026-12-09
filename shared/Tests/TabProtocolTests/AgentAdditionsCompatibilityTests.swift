import XCTest
@testable import TabProtocol

/// The agent records grew: a client or server that predates the new fields and cases must
/// keep reading what the other sends, and a newer one must read what an older one saved.
final class AgentAdditionsCompatibilityTests: XCTestCase {
    private func json(_ value: some Encodable) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    func testASnapshotFromAnOlderServerReadsWithoutTheNewFields() throws {
        let old = AgentChatSnapshot(session: SessionId(), repository: RepositoryId(), provider: .claude, status: .idle, revision: 3)
        var object = try json(old)
        for key in ["attention", "providerTitle", "nativePermissionMode"] { XCTAssertNil(object[key], "\(key) is written only when set") }
        object["someFutureField"] = ["x": 1]
        let read = try JSONDecoder().decode(AgentChatSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(read.attention)
        XCTAssertNil(read.providerTitle)
        XCTAssertNil(read.nativePermissionMode)
        XCTAssertEqual(read.revision, 3)
    }

    func testValuesANewerServerAddsRoundTripRatherThanFailTheSnapshot() throws {
        var snapshot = AgentChatSnapshot(session: SessionId(), repository: RepositoryId(), provider: .claude, status: .working, revision: 9)
        snapshot.attention = AgentAttention(reason: .init(rawValue: "somethingNew"), since: Date(timeIntervalSince1970: 10), revision: 9)
        snapshot.nativePermissionMode = .init(rawValue: "futureMode")
        snapshot.activity = AgentChatActivity(kind: .starting)
        var failed = AgentChatItem(id: "n", kind: .notice, text: "Claude Code isn't signed in.")
        failed.failure = AgentTurnFailure(kind: .init(rawValue: "newKind"), message: "Claude Code isn't signed in.",
                                          recovery: .init(rawValue: "newRecovery"))
        var approval = AgentChatItem(id: "a", kind: .approval, text: "Bash", isComplete: false,
                                     approval: AgentApprovalRequest(kind: "tool", decisions: [
                                         .init(id: "never", kind: .declineAlways, title: "Always decline")]))
        approval.grant = .command("ls -la")
        snapshot.items = [failed, approval]
        let read = try JSONDecoder().decode(AgentChatSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(read, snapshot)
        XCTAssertNoThrow(try read.validate())
        XCTAssertEqual(read.attention?.waitsForAnswer, false, "An unknown reason reads as something to look at")
    }

    func testANewConversationRequestIsUnknownToAnOlderServerNotAProtocolError() throws {
        let session = SessionId()
        for request: AgentConversationRequest in [.stopTask(session: session, task: "t1"), .markSeen(session: session, revision: 4),
                                                  .setNativePermissionMode(session: session, mode: .acceptEdits),
                                                  .setNativePermissionMode(session: session, mode: nil)] {
            XCTAssertNoThrow(try request.validate())
            XCTAssertEqual(request.session, session)
            let data = try JSONEncoder().encode(RequestBody.agentConversation(request))
            XCTAssertEqual(try JSONDecoder().decode(RequestBody.self, from: data), .agentConversation(request))
        }
        // What an older server sees: a body it knows by name with a case it doesn't.
        let frame = #"{"type":"request","id":7,"body":{"type":"agentConversation","request":{"caseFromTheFuture":{"session":"\#(session)"}}}}"#
        let message = try JSONDecoder().decode(Message.self, from: Data(frame.utf8))
        guard case .request(_, .unknown(let type)) = message else { return XCTFail("\(message)") }
        XCTAssertEqual(type, "agentConversation")
    }

    func testTheProviderTopicAndFeaturesAreKnownByNameAndUnknownOnesSurvive() throws {
        XCTAssertEqual(Topic.agentProviders.rawValue, "agentProviders")
        let event = try JSONDecoder().decode(EventBody.self, from: JSONEncoder().encode(EventBody.changed(topic: .agentProviders, revision: 2)))
        XCTAssertEqual(event, .changed(topic: .agentProviders, revision: 2))
        for feature: Feature in [.agentNativePermissionModes, .agentTaskStop, .agentProviderEvents] {
            XCTAssertTrue(Feature.all.contains(feature))
        }
    }

    func testAnApprovalWithAnEditPreviewStaysWithinWhatAClientAccepts() throws {
        let diff = String(repeating: "+line\n", count: 2000)
        let request = AgentApprovalRequest(kind: "tool", decisions: [.init(id: "allow", kind: .allowOnce, title: "Allow")],
                                           toolItemID: "acp-tool:1", fileChanges: [.init(path: "/w/a.swift", diff: diff, kind: "update")])
        XCTAssertNoThrow(try request.validate())
        let many = AgentApprovalRequest(kind: "tool", decisions: [.init(id: "allow", kind: .allowOnce, title: "Allow")],
                                        fileChanges: (0...AgentApprovalRequest.maxFileChanges).map { .init(path: "/w/\($0)") })
        XCTAssertThrowsError(try many.validate())
        // A server that predates the fields sends none, and the request reads as before.
        let old = #"{"kind":"tool","requested":[],"decisions":[{"id":"allow","kind":"allowOnce","title":"Allow"}]}"#
        let read = try JSONDecoder().decode(AgentApprovalRequest.self, from: Data(old.utf8))
        XCTAssertNil(read.fileChanges)
        XCTAssertNil(read.toolItemID)
    }
}
