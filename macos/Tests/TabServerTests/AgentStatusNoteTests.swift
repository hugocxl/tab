import Foundation
import TabProtocol
import XCTest
@testable import TabServer

/// A runtime that never runs: status notes need no turn.
private struct IdleRuntime: AgentSessionRuntime {
    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {}
    func steer(text: String, attachments: [StagedAgentAttachment]) async throws {}
    func approve(request: String, allow: Bool) async throws {}
    func setAccess(_ mode: AgentAccessMode) async throws {}
    func interrupt() async throws {}
    func stop() {}
}

final class AgentStatusNoteTests: XCTestCase {
    func testAnAgentPostsOneTrimmedLineThatReachesActivityAndClears() async throws {
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent("tab-note-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: storage) }
        let directory = NSTemporaryDirectory()
        let factory: AgentSessions.Factory = { _, _, _, _ in IdleRuntime() }
        let sessions = try AgentSessions(root: storage, repositoryDirectory: { _ in directory }, factory: factory)
        defer { sessions.shutdown() }
        let activity = Activity()
        sessions.activityChanged = { snapshot, _ in activity.updateChat(snapshot) }
        let repository = RepositoryId(), agent = SessionId(), stranger = SessionId()
        _ = try await sessions.handle(.create(session: agent, repository: repository, provider: .claude))
        _ = try await sessions.handle(.create(session: stranger, repository: repository, provider: .claude))

        guard case .conversation(let posted) = try await sessions.conversation(
            .setStatus(session: agent, text: "  tests pass; opening the PR \nsecond line"), caller: agent) else { return XCTFail() }
        XCTAssertEqual(posted.statusNote, "tests pass; opening the PR")
        XCTAssertEqual(activity.snapshot().agents.first { $0.session == agent }?.note, "tests pass; opening the PR")

        do {
            _ = try await sessions.conversation(.setStatus(session: stranger, text: "not mine"), caller: agent)
            XCTFail("An agent sets only its own status or its children's")
        } catch {}
        let untouched = try await sessions.handle(.read(session: stranger))
        XCTAssertNil(untouched.statusNote)

        guard case .conversation(let cleared) = try await sessions.conversation(.setStatus(session: agent, text: nil)) else {
            return XCTFail()
        }
        XCTAssertNil(cleared.statusNote)
        XCTAssertNil(activity.snapshot().agents.first { $0.session == agent }?.note)
    }
}
