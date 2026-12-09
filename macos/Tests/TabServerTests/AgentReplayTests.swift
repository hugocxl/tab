import TabProtocol
import Foundation
import XCTest
@testable import TabServer

/// Provider sessions replayed through the runtime and the conversation state machine against
/// a scripted provider process: each scenario is a fixture in `Fixtures/Replays` with its
/// expected outcome. See `AgentReplay` for the format.
final class AgentReplayTests: XCTestCase {
    /// Replays `name` and returns it, finished at teardown.
    @discardableResult
    private func replay(_ name: String) async throws -> (AgentReplay, AgentChatSnapshot) {
        let replay = try AgentReplay(name)
        addTeardownBlock { replay.finish() }
        let snapshot = try await replay.run()
        return (replay, snapshot)
    }

    func testClaudeNormalTurn() async throws { try await replay("claude-normal-turn") }
    func testClaudeApprovalAllowed() async throws { try await replay("claude-approval-allow") }
    func testClaudeApprovalDeniedWithAReason() async throws { try await replay("claude-approval-deny") }
    func testClaudeInterruptMidToolThenLateFrames() async throws { try await replay("claude-interrupt-mid-tool") }
    func testClaudeFollowUpWhileRunningJoinsTheTurn() async throws { try await replay("claude-followup-while-running") }
    func testClaudeTurnErrorsKeepTheProcessForTheNextTurn() async throws { try await replay("claude-error-then-success") }
    func testClaudeCrashMidTurnThenResume() async throws {
        let (replay, snapshot) = try await replay("claude-crash-then-resume")
        XCTAssertFalse(snapshot.items.contains { ($0.text + ($0.detail ?? "")).contains("sk-ant-api03") }, "stderr is redacted")
        XCTAssertEqual(replay.launchCount, 2)
    }
    func testClaudeMissingSessionContinuesInAHandoff() async throws { try await replay("claude-missing-session-handoff") }
    func testClaudeApiRetryProgress() async throws { try await replay("claude-api-retry") }
    func testClaudeDamagedOutputDoesNotEndTheSession() async throws { try await replay("claude-damaged-output") }
    func testClaudeBackgroundAgentLifecycle() async throws { try await replay("claude-background-agent") }
    func testClaudeCompaction() async throws { try await replay("claude-compaction") }
    func testClaudeNativePermissionModesAndARefusedOne() async throws {
        let (replay, _) = try await replay("claude-native-permission-mode")
        // Kept with the conversation, apart from the access mode older readers know.
        let saved = try JSONEncoder().encode(try await replay.snapshot())
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        XCTAssertEqual(object["accessMode"] as? String, "standard")
        let cleared = try await replay.sessions?.setNativePermissionMode(nil, session: replay.session)
        XCTAssertNil(cleared?.nativePermissionMode)
    }

    func testANativeModeIsKeptApartAndReadByOlderAndNewerBuilds() throws {
        var snapshot = AgentChatSnapshot(session: SessionId(), repository: RepositoryId(), provider: .claude)
        snapshot.nativePermissionMode = .acceptEdits
        let data = try JSONEncoder().encode(snapshot)
        XCTAssertEqual(try JSONDecoder().decode(AgentChatSnapshot.self, from: data).nativePermissionMode, .acceptEdits)
        // A mode a newer build adds round-trips; a record without one has none.
        let newer = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"acceptEdits\"", with: "\"reviewEverything\"")
        XCTAssertEqual(try JSONDecoder().decode(AgentChatSnapshot.self, from: Data(newer.utf8)).nativePermissionMode?.rawValue, "reviewEverything")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "nativePermissionMode")
        XCTAssertNil(try JSONDecoder().decode(AgentChatSnapshot.self, from: JSONSerialization.data(withJSONObject: object)).nativePermissionMode)
        XCTAssertEqual(AgentNativePermissionMode.available(for: .codex), [])
    }

    func testCodexApprovalThenFailedTurnKeepsTheProcess() async throws { try await replay("codex-approval-then-failed-turn") }

    func testAcpCancelIgnoresTheStoppedTurnsLateUpdate() async throws {
        let (_, snapshot) = try await replay("acp-permission-cancel-late-update")
        XCTAssertFalse(snapshot.items.contains(where: \.isProviderTurn), "No turn the agent began on its own")
    }
    func testAcpPromptErrorAfterAToolFailsTheTurnOnly() async throws { try await replay("acp-prompt-error-then-success") }
    func testAcpFollowUpWaitsInTheQueueForTheNextPrompt() async throws { try await replay("acp-followup-queued") }
    func testAcpRetriesAPassingPromptErrorBeforeAnythingRan() async throws { try await replay("acp-retry-transient-error") }
    func testAcpClosesTheSessionOfAnAgentThatClosesSessions() async throws { try await replay("acp-session-close") }

    // MARK: The approval boundary (review 3)

    func testAlwaysAllowOnAMultiRuleSuggestionGrantsOnlyWhatItNames() async throws {
        try await replay("claude-always-allow-multi-rule")
    }

    func testEndingAGrantWhileClaudeRunsAsksAgainAtOnce() async throws {
        try await replay("claude-revoke-grant-live")
    }

    func testAnAcpSessionIsTakenForGoneOnlyWhenLoadingItFails() async throws {
        try await replay("acp-session-not-found-only-on-load")
    }

    func testAHandoffKeepsForgedDelimitersInsideItsFencedRecord() async throws {
        try await replay("claude-handoff-forged-delimiter")
    }


    /// An ACP request touching more locations than an approval carries lists what fits and
    /// counts the rest, so the card never shows less than the call affects.
    func testAnAcpApprovalListsOrCountsEveryLocation() async throws {
        let locations = (1...70).map { #"{"path":"/repo/file\#($0).swift"}"# }.joined(separator: ",")
        let scenario = """
        {"agentkitRecording":1,"provider":"opencode","wire":"acp"}
        {"host":"send","text":"Rename the type"}
        {"d":"launch"}
        {"d":"out","json":{"jsonrpc":"2.0","id":1,"method":"initialize"}}
        {"d":"in","json":{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{}}}}
        {"d":"out","json":{"jsonrpc":"2.0","id":2,"method":"session/new"}}
        {"d":"in","json":{"jsonrpc":"2.0","id":2,"result":{"sessionId":"acp-many"}}}
        {"d":"out","json":{"jsonrpc":"2.0","id":3,"method":"session/prompt"}}
        {"d":"in","json":{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"acp-many","toolCall":{"toolCallId":"call-1","title":"Rename","kind":"edit","locations":[\(locations)]},"options":[{"optionId":"yes","name":"Allow","kind":"allow_once"},{"optionId":"no","name":"Reject","kind":"reject_once"}]}}}
        {"expect":{"approvalPending":true,"status":"waiting"}}
        """
        let replay = try AgentReplay("many-locations", text: scenario)
        addTeardownBlock { replay.finish() }
        let snapshot = try await replay.run()
        let requested = try XCTUnwrap(snapshot.items.last { $0.kind == .approval }?.approval?.requested)
        XCTAssertEqual(requested.count, 64, "As many as a request carries")
        XCTAssertEqual(requested.filter { $0.label == "Path" }.count, 62)
        XCTAssertEqual(requested.last?.value, "And 8 more locations not listed")
    }

    // MARK: Review 4


    /// Every approval offers a one-time Decline, even when the agent offers no such refusal.
    func testAnAcpAgentWithoutAOneTimeRejectionCanStillBeDeclinedOnce() async throws {
        try await replay("acp-decline-without-reject-once")
    }

    func testCodexOfferingNoRefusalCanStillBeDeclined() async throws {
        try await replay("codex-decline-without-refusal")
    }

    // MARK: Recording

    // MARK: Recording: review 3 L5

}
