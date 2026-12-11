import Foundation
import TabProtocol
import XCTest
@testable import TabServer

/// Kiro's V3 ACP engine: its sign-in and model lists, and the runtime against a scripted
/// stand-in for `kiro-cli acp`, never a real account.
final class KiroAcpSupportTests: XCTestCase {
    private var fixture: AgentRuntimeFixture?

    override func tearDown() {
        fixture?.remove()
        fixture = nil
        super.tearDown()
    }

    // MARK: Launch, sign-in and lists

    func testKiroLaunchesItsV3EngineWithItsOwnSignIn() {
        XCTAssertEqual(AgentProviderLaunch.sessionArguments(.builtIn(.kiro)), ["acp", "--agent-engine=v3", "--auth-method=cli"])
    }

    func testWhoamiReadsOnlyItsFirstLineSoAnIdentityCenterProfileDoesNotHideTheAccount() {
        let identityCenter = """
        {"accountType":"IamIdentityCenter","email":"me@example.com"}
        Profile:
          Name: work
          Region: us-east-1
        """
        XCTAssertTrue(AgentProviderStore.kiroAuth(Data(identityCenter.utf8), succeeded: true) == (.signedIn, "IamIdentityCenter", "me@example.com"))
        XCTAssertTrue(KiroAcp.whoami(Data("\n\n{\"accountType\":\"ApiKey\"}\nProfile: none".utf8), succeeded: true) == (.signedIn, "Kiro API key", nil))
        XCTAssertTrue(KiroAcp.whoami(Data(#"{"account":null}"#.utf8), succeeded: false) == (.signedOut, nil, nil))
        XCTAssertTrue(KiroAcp.whoami(Data("kiro-cli: crashed".utf8), succeeded: false) == (.unknown, nil, nil))
        XCTAssertTrue(KiroAcp.whoami(Data(#"{"account":{"email":"me@example.com","type":"Builder ID"}}"#.utf8), succeeded: true)
                      == (.signedIn, "Builder ID", "me@example.com"))
    }

    func testListModelsMapsEachModelsReasoningLevelsAndTheDefault() throws {
        let list = """
        {"models":[{"model_id":"auto","model_name":"Auto"},{"model_id":"claude-opus-4.6","model_name":"Claude Opus 4.6"},
        {"model_id":"gpt-5.6-sol"},{"model_id":"kimi-k3","model_name":"Kimi K3"},{"model_id":"auto"},{"model_id":""}],
        "default_model":"auto"}
        """
        let models = try XCTUnwrap(KiroAcp.models(fromList: Data(list.utf8)))
        XCTAssertEqual(models.map(\.id), ["auto", "claude-opus-4.6", "gpt-5.6-sol", "kimi-k3"], "repeats and empty IDs are left out")
        XCTAssertEqual(models.map(\.isDefault), [true, false, false, false])
        XCTAssertEqual(models[0].reasoningEfforts, [], "a model Kiro gives no levels takes none")
        XCTAssertEqual(models[1].title, "Claude Opus 4.6")
        XCTAssertEqual(models[1].reasoningEfforts.map(\.rawValue), ["low", "medium", "high", "max"])
        XCTAssertEqual(models[1].defaultReasoningEffort, .high)
        XCTAssertEqual(models[2].title, "gpt-5.6-sol")
        XCTAssertEqual(models[2].reasoningEfforts.map(\.rawValue), ["none", "low", "medium", "high", "xhigh", "max"])
        XCTAssertEqual(models[3].reasoningEfforts.map(\.rawValue), ["low", "high", "max"])
        XCTAssertEqual(models[3].defaultReasoningEffort, .max)
        XCTAssertNoThrow(try AgentModelCatalogReply(models: models).validate())
        XCTAssertNil(KiroAcp.models(fromList: Data(#"{"models":[]}"#.utf8)))
        XCTAssertNil(KiroAcp.models(fromList: Data("Opening the browser to sign in".utf8)))
    }

    /// Signed out, `--list-models` opens a browser sign-in, so it must never run then.
    func testModelDiscoveryListsModelsOnlyOnceWhoamiSaysSignedIn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tab-kiro-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("kiro.sh"), calls = directory.appendingPathComponent("calls")
        try """
        #!/bin/sh
        printf '%s\\n' "$*" >> "\(calls.path)"
        case "$1" in
        whoami) [ -f "\(directory.path)/signed-in" ] || { echo '{"account":null}'; exit 1; }
                printf '%s\\n' '{"accountType":"IamIdentityCenter","email":"me@example.com"}' 'Profile: work' ;;
        chat) echo '{"models":[{"model_id":"claude-sonnet-5","model_name":"Sonnet 5"}],"default_model":"claude-sonnet-5"}' ;;
        esac
        """.write(to: script, atomically: true, encoding: .utf8)
        let environment = ["PATH": "/usr/bin:/bin"]

        let signedOut = await KiroAcp.discoverModels(executable: "/bin/sh", prefix: [script.path], directory: directory.path,
                                                     environment: environment, timeout: 10)
        XCTAssertEqual(signedOut.models, [])
        XCTAssertEqual(try String(contentsOf: calls, encoding: .utf8), "whoami --format json\n")

        FileManager.default.createFile(atPath: directory.appendingPathComponent("signed-in").path, contents: Data())
        let signedIn = await KiroAcp.discoverModels(executable: "/bin/sh", prefix: [script.path], directory: directory.path,
                                                    environment: environment, timeout: 10)
        XCTAssertEqual(signedIn.models.map(\.id), ["claude-sonnet-5"])
        XCTAssertEqual(signedIn.models.first?.defaultReasoningEffort, .high)
        XCTAssertEqual(signedIn.source, "live")
    }

    func testAgentsComeFromTheConfigTemplateWithoutOpeningASession() async throws {
        let fixture = try AgentRuntimeFixture("""
        take
        emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}'
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"configOptions":[{"id":"mode","type":"select","currentValue":"kiro_default","options":[{"value":"kiro_default","name":"Kiro"},{"value":"reviewer","name":"Reviewer","description":" Reviews diffs "},{"value":"reviewer","name":"Again"}]}]}}'
        hold
        """)
        self.fixture = fixture
        let launch = AgentProcess.Launch(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [fixture.script.path, fixture.log.path],
                                         environment: AgentProcess.environment())
        let found = await KiroAcp.discoverAgents(launch: launch, directory: fixture.directory.path, timeout: 10)
        XCTAssertEqual(found.agents.map(\.id), ["kiro_default", "reviewer"])
        XCTAssertEqual(found.agents.last?.description, "Reviews diffs")
        XCTAssertEqual(found.current, "kiro_default")
        let sent = try fixture.messages()
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["initialize", "_kiro/config/template"], "no session/new: no MCP server starts")
        XCTAssertNotNil(((sent[0]["params"] as? [String: Any])?["clientCapabilities"] as? [String: Any])?["_meta"])

        XCTAssertTrue(KiroAcp.agents(fromTemplate: ["configOptions": [["id": "mode", "type": "select",
            "options": [["value": "kiro_default", "name": "Kiro"]]]]]).agents.isEmpty, "one agent is nothing to choose between")
    }

    // MARK: Pure pieces

    func testInitializeOptsKiroIntoRunningItsOwnHooks() throws {
        let kiro = try XCTUnwrap(AcpAgentRuntime.initializeParams(provider: .kiro)["clientCapabilities"] as? [String: Any])
        let hooks = ((kiro["_meta"] as? [String: Any])?["kiro"] as? [String: Any])?["hooks"] as? [String: Any]
        XCTAssertEqual(hooks?["enabled"] as? Bool, true)
        XCTAssertEqual(hooks?["v2"] as? Bool, true)
        let other = try XCTUnwrap(AcpAgentRuntime.initializeParams(provider: .openCode)["clientCapabilities"] as? [String: Any])
        XCTAssertNil(other["_meta"])
    }

    func testAutopilotIsOnOnlyForFullAccess() {
        XCTAssertEqual(KiroAcp.autopilot(.fullAccess), "on")
        XCTAssertEqual(KiroAcp.autopilot(.standard), "off")
        XCTAssertEqual(KiroAcp.autopilot(.ask), "off")
    }

    func testSteeringNotesAreStrippedAcrossChunkBoundaries() {
        var filter = KiroSteeringNoteFilter()
        XCTAssertEqual(filter.filter("Untouched [STEERING steer-0: x]"), "Untouched [STEERING steer-0: x]",
                       "nothing is filtered before Kiro injects a steer")
        filter.note(["sessionUpdate": "session_info_update", "_meta": ["kiro": ["kind": "steering_injected", "messageId": "steer-1"]]])
        var shown = ""
        for chunk in ["Done. [", "STEER", "ING steer-1: the user ", "asked to hurry]", " Next [S", "ee below]."] {
            shown += filter.filter(chunk)
        }
        // What streamed before the note began stays; only the note goes.
        XCTAssertEqual(shown, "Done.  Next [See below].")
        filter.note(["sessionUpdate": "session_info_update", "_meta": ["kiro": ["kind": "steering_cleared"]]])
        XCTAssertEqual(filter.filter("[STEERING steer-2: kept]"), "[STEERING steer-2: kept]")
    }

    func testTheCloudConfigFetchAndItsUpdatesAreDropped() {
        var filter = KiroCloudConfigFilter()
        XCTAssertTrue(filter.drops(["sessionUpdate": "tool_call", "toolCallId": "cc", "_meta": ["kiro": ["toolId": "fetch_cloud_config"]]]))
        XCTAssertTrue(filter.drops(["sessionUpdate": "tool_call_update", "toolCallId": "cc", "status": "completed"]))
        XCTAssertFalse(filter.drops(["sessionUpdate": "tool_call_update", "toolCallId": "cc", "status": "completed"]),
                       "once it completed, the ID is the agent's again")
        XCTAssertFalse(filter.drops(["sessionUpdate": "tool_call", "toolCallId": "t1", "_meta": ["kiro": ["toolId": "read"]]]))
    }

    func testKirosModelErrorsFailTheTurnInItsOwnWords() throws {
        let unavailable = AcpError(code: -32000, message: "The model 'gpt-x' is not available. Please select a different model and try again.")
        let failure = try XCTUnwrap(KiroAcp.promptFailure(unavailable))
        XCTAssertTrue(failure.message.contains("is not available"), failure.message)
        XCTAssertEqual(failure.code, "-32000")
        XCTAssertNil(KiroAcp.promptFailure(AcpError(code: -32000, message: "Not signed in. Please log in.")))
        XCTAssertNil(KiroAcp.promptFailure(AcpError(code: -32603, message: "Internal error")))
    }

    // MARK: The runtime

    private static let initialize = #"emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"sessionCapabilities":{"fork":{"_meta":{"kiro":{"messageId":true}}}},"_meta":{"kiro":{"extensionMethods":["_kiro/session/compact"]}}}}}'"#

    private func runtime(_ body: String, resume: String? = nil, recorder: AgentRuntimeRecorder) throws -> (AcpAgentRuntime, AgentRuntimeFixture) {
        let fixture = try AgentRuntimeFixture(body)
        self.fixture = fixture
        let launch = AgentProcess.Launch(executable: URL(fileURLWithPath: "/bin/sh"),
                                         arguments: [fixture.script.path, fixture.log.path], environment: AgentProcess.environment())
        let runtime = AcpAgentRuntime(provider: .kiro, directory: fixture.directory.path, resumeSession: resume,
                                      launch: launch, requestTimeout: 5, onEvent: { recorder.receive($0) })
        return (runtime, fixture)
    }

    private func wait(_ recorder: AgentRuntimeRecorder, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out; statuses \(recorder.statuses), failures \(recorder.failures)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func requests(_ fixture: AgentRuntimeFixture) throws -> [[String: Any]] {
        try fixture.messages().filter { $0["method"] != nil }
    }

    private func params(_ message: [String: Any]) -> [String: Any] { message["params"] as? [String: Any] ?? [:] }

    /// The agent goes first (it applies its own model), then the model, written before Kiro
    /// lists it, then the level once Kiro advertises the model's levels.
    func testOptionsAreWrittenAgentThenModelThenEffortOnceKiroAdvertisesTheModel() async throws {
        let recorder = AgentRuntimeRecorder()
        let agents = #"{"id":"mode","type":"select","currentValue":"kiro_default","options":[{"value":"kiro_default","name":"Kiro"},{"value":"kiro_planner","name":"Planner"}]}"#
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"k-1","configOptions":[\(agents),{"id":"autopilot","type":"select","currentValue":"on","options":[{"value":"on","name":"On"},{"value":"off","name":"Off"}]}]}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":5,"result":{}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"k-1","update":{"sessionUpdate":"config_option_update","configOptions":[\(agents),{"id":"model","type":"select","currentValue":"claude-sonnet-5","options":[{"value":"claude-sonnet-5","name":"Sonnet 5"}]},{"id":"effortLevel","type":"select","currentValue":"high","options":[{"value":"low","name":"Low"},{"value":"high","name":"High"},{"value":"xhigh","name":"Extra high"}]}]}}}'
        take
        emit '{"jsonrpc":"2.0","id":6,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"k-1","update":{"sessionUpdate":"session_info_update","_meta":{"kiro":{"kind":"user_message_id_assigned","userMessageId":"um-1"}}}}}'
        emit '{"jsonrpc":"2.0","id":7,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.setPlan(true)
        try await runtime.send(text: "Plan it", model: "claude-sonnet-5", reasoningEffort: .xhigh)
        try await wait(recorder) { recorder.statuses.last == .idle }

        XCTAssertTrue(recorder.failures.isEmpty, "\(recorder.failures)")
        let sent = try requests(fixture)
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["initialize", "session/new", "session/set_config_option",
            "session/set_config_option", "session/set_config_option", "session/set_config_option", "session/prompt"])
        let hooks = (((params(sent[0])["clientCapabilities"] as? [String: Any])?["_meta"] as? [String: Any])?["kiro"] as? [String: Any])?["hooks"]
        XCTAssertEqual((hooks as? [String: Any])?["v2"] as? Bool, true)
        let writes = sent[2...5].map { "\(params($0)["configId"] ?? "")=\(params($0)["value"] ?? "")" }
        XCTAssertEqual(writes, ["autopilot=off", "mode=kiro_planner", "model=claude-sonnet-5", "effortLevel=xhigh"])
        XCTAssertEqual(recorder.messages, ["um-1"], "the prompt's ID is where a fork begins")
        XCTAssertEqual(recorder.resolvedModels.last, "claude-sonnet-5")
    }

    func testTheLevelWaitsOnlySoLongForKiroToAdvertiseTheModel() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"k-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":5,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        runtime.kiroModelAdvertBound = 0.2
        try await runtime.send(text: "Hi", model: "unlisted-model", reasoningEffort: .high)
        try await wait(recorder) { recorder.statuses.last == .idle }
        let sent = try requests(fixture)
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["initialize", "session/new", "session/set_config_option",
                                                               "session/set_config_option", "session/prompt"])
        XCTAssertEqual(params(sent[3])["configId"] as? String, "model")
        XCTAssertEqual(params(sent[3])["value"] as? String, "unlisted-model", "an unlisted model is still written")
    }

    /// Kiro's `allow_always` saves consent for the whole workspace, beyond Tab's reach.
    func testFullAccessTurnsAutopilotOnAndNeverAnswersAllowAlways() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"k-1","configOptions":[{"id":"autopilot","type":"select","currentValue":"off","options":[{"value":"on","name":"On"},{"value":"off","name":"Off"}]}]}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":"p1","method":"session/request_permission","params":{"sessionId":"k-1","toolCall":{"toolCallId":"t1","title":"Write file","kind":"edit"},"options":[{"optionId":"always","name":"Always","kind":"allow_always"},{"optionId":"once","name":"Once","kind":"allow_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"p2","method":"session/request_permission","params":{"sessionId":"k-1","toolCall":{"toolCallId":"t2","title":"Delete file","kind":"delete"},"options":[{"optionId":"always","name":"Always","kind":"allow_always"}]}}'
        take
        hold
        """, recorder: recorder)
        try await runtime.setAccess(.fullAccess)
        try await runtime.send(text: "Go", model: nil, reasoningEffort: nil)
        try await wait(recorder) { ((try? fixture.messages()) ?? []).contains { $0["id"] as? String == "p2" } }
        runtime.stop()

        let lines = try fixture.messages()
        let autopilot = try XCTUnwrap(lines.first { params($0)["configId"] as? String == "autopilot" })
        XCTAssertEqual(params(autopilot)["value"] as? String, "on")
        let answer = try XCTUnwrap(lines.first { $0["id"] as? String == "p1" })
        XCTAssertEqual(((answer["result"] as? [String: Any])?["outcome"] as? [String: Any])?["optionId"] as? String, "once")
        // With only allow_always on offer, Tab refuses this call rather than grant the workspace.
        let refusal = try XCTUnwrap(lines.first { $0["id"] as? String == "p2" })
        XCTAssertEqual(((refusal["result"] as? [String: Any])?["outcome"] as? [String: Any])?["outcome"] as? String, "cancelled")
        XCTAssertFalse(lines.contains { (($0["result"] as? [String: Any])?["outcome"] as? [String: Any])?["optionId"] as? String == "always" })
    }

    func testCompactRunsKirosOwnCompactionRatherThanAPrompt() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"k-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"success":true}}'
        hold
        """, recorder: recorder)
        try await runtime.send(text: "/compact", model: nil, reasoningEffort: nil)
        try await wait(recorder) { recorder.statuses.last == .idle }
        let sent = try requests(fixture)
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["initialize", "session/new", "_kiro/session/compact"])
        XCTAssertEqual(params(sent[2])["sessionId"] as? String, "k-1")
        let compaction = try XCTUnwrap(recorder.transcript.values.first { $0.workContext?.itemType == "compaction" })
        XCTAssertEqual(compaction.workContext?.sourceStatus, "completed")
        XCTAssertTrue(recorder.failures.isEmpty, "\(recorder.failures)")
    }

    func testASteerGoesToKiroMidTurnAndItsNoteIsLeftOutOfTheReply() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"k-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"k-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Working."}}}}'
        take
        emit '{"jsonrpc":"2.0","id":5,"result":{"queued":true,"messageId":"steer-1"}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"k-1","update":{"sessionUpdate":"session_info_update","_meta":{"kiro":{"kind":"steering_injected","messageId":"steer-1"}}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"k-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hurrying. [STEER"}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"k-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ING steer-1: the user asked to hurry]"}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"k-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":" Done."}}}}'
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.send(text: "Build it", model: nil, reasoningEffort: nil)
        try await wait(recorder) { recorder.transcript.values.contains { $0.kind == .assistant && $0.text == "Working." } }
        try await runtime.steer(text: "Hurry up", attachments: [])
        try await wait(recorder) { recorder.statuses.last == .idle }

        let steer = try XCTUnwrap(try requests(fixture).first { $0["method"] as? String == "_session/steer" })
        XCTAssertEqual(params(steer)["message"] as? String, "Hurry up")
        XCTAssertEqual(params(steer)["sessionId"] as? String, "k-1")
        let replies = recorder.transcript.values.filter { $0.kind == .assistant }.map(\.text).sorted()
        XCTAssertEqual(replies.count, 2, "the steer's answer is a message of its own: \(replies)")
        XCTAssertFalse(replies.joined().contains("STEER"), "\(replies)")
        XCTAssertTrue(replies.contains { $0.hasPrefix("Hurrying.") && $0.hasSuffix("Done.") }, "\(replies)")
    }

    func testSubagentStepsGoToTheirAgentAndTheCloudConfigFetchIsHidden() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, _) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"k-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"k-1","update":{"sessionUpdate":"tool_call","toolCallId":"cc-1","title":"fetch_cloud_config","status":"in_progress","_meta":{"kiro":{"toolId":"fetch_cloud_config"}}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"k-1","update":{"sessionUpdate":"tool_call_update","toolCallId":"cc-1","status":"completed"}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"k-1","update":{"sessionUpdate":"tool_call","toolCallId":"sub-call","title":"invoke_sub_agent","kind":"other","status":"in_progress","rawInput":{"name":"reviewer","prompt":"Review the diff"},"_meta":{"kiro":{"kind":"agent-subtask","agentSubtaskId":"sub-1"}}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"k-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Child says hi"},"_meta":{"kiro":{"agentSubtaskId":"sub-1"}}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"k-1","update":{"sessionUpdate":"tool_call","toolCallId":"child-1","title":"Read diff","kind":"read","status":"completed","_meta":{"kiro":{"agentSubtaskId":"sub-1"}}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"k-1","update":{"sessionUpdate":"tool_call_update","toolCallId":"sub-call","status":"completed","rawOutput":"Looks good","_meta":{"kiro":{"kind":"agent-subtask","agentSubtaskId":"sub-1"}}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"k-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Parent done."}}}}'
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.send(text: "Review", model: nil, reasoningEffort: nil)
        try await wait(recorder) { recorder.statuses.last == .idle }

        let transcript = recorder.transcript
        XCTAssertNil(transcript["acp-tool:cc-1"], "Kiro's own cloud-config fetch isn't the person's work")
        XCTAssertNil(transcript["acp-tool:child-1"], "the sub-agent's tool is its own step")
        XCTAssertEqual(transcript.values.filter { $0.kind == .assistant }.map(\.text), ["Parent done."])
        XCTAssertEqual(transcript["acp-tool:sub-call"]?.tool?.presentation, .subagent)
        let agent = try XCTUnwrap(recorder.subagentLists.last?.first)
        XCTAssertEqual(agent.id, "sub-1")
        XCTAssertEqual(agent.toolUseID, "acp-tool:sub-call")
        XCTAssertEqual(agent.description, "Review the diff")
        XCTAssertEqual(agent.agentType, "reviewer")
        XCTAssertEqual(agent.status, .completed)
        XCTAssertEqual(agent.toolUses, 1)
        let steps = recorder.snapshot.compactMap { event -> [AgentChatItem]? in
            if case .subagentSteps(let id, let items) = event, id == "acp-tool:sub-call" { return items }
            return nil
        }.last ?? []
        XCTAssertTrue(steps.contains { $0.kind == .assistant && $0.text == "Child says hi" }, "\(steps)")
        XCTAssertTrue(steps.contains { $0.id == "acp-tool:child-1" })
    }

    /// Kiro 2.27.1 can drop a cancel sent before it starts the prompt.
    func testAStopWaitsForKiroToStartThePrompt() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"k-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        sleep 1
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"k-1","update":{"sessionUpdate":"session_info_update","_meta":{"kiro":{"kind":"turn_start"}}}}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"cancelled"}}'
        hold
        """, recorder: recorder)
        runtime.kiroCancelHold = 30
        try await runtime.send(text: "Long job", model: nil, reasoningEffort: nil)
        try await runtime.interrupt()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(try requests(fixture).contains { $0["method"] as? String == "session/cancel" }, "held until Kiro starts")
        try await wait(recorder) { recorder.statuses.last == .idle }
        XCTAssertEqual(try requests(fixture).last?["method"] as? String, "session/cancel")
        XCTAssertTrue(recorder.failures.isEmpty, "\(recorder.failures)")
    }

    func testAStopIsSentAnywayOnceTheHoldRunsOut() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"k-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"cancelled"}}'
        hold
        """, recorder: recorder)
        runtime.kiroCancelHold = 0.3
        try await runtime.send(text: "Long job", model: nil, reasoningEffort: nil)
        try await runtime.interrupt()
        try await wait(recorder) { recorder.statuses.last == .idle }
        XCTAssertEqual(try requests(fixture).last?["method"] as? String, "session/cancel")
    }

    func testAModelKiroCannotUseFailsTheTurnAndKeepsKiroRunning() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, _) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"k-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"error":{"code":-32000,"message":"The model \\u0027gpt-x\\u0027 is not available. Please select a different model and try again. (Request ID: r-1)"}}'
        hold
        """, recorder: recorder)
        try await runtime.send(text: "Hi", model: nil, reasoningEffort: nil)
        try await wait(recorder) { recorder.statuses.last == .idle }
        XCTAssertTrue(recorder.runtimeFailures.isEmpty, "\(recorder.runtimeFailures)")
        let failure = try XCTUnwrap(recorder.turnFailures.first)
        XCTAssertTrue(failure.message.contains("The model 'gpt-x' is not available"), failure.message)
        XCTAssertNotEqual(failure.kind, .authenticationRequired)
    }

    func testAForkOpensKirosForkAtThePromptItNamed() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"fork-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, resume: "src-1", recorder: recorder)
        runtime.prepare(AgentLaunch(forkSource: "src-1", forkPoint: "um-9"))
        try await runtime.send(text: "Go on", model: nil, reasoningEffort: nil)
        try await wait(recorder) { recorder.statuses.last == .idle }
        let fork = try XCTUnwrap(try requests(fixture).dropFirst().first)
        XCTAssertEqual(fork["method"] as? String, "session/fork")
        XCTAssertEqual(params(fork)["sessionId"] as? String, "src-1")
        XCTAssertEqual(((params(fork)["_meta"] as? [String: Any])?["kiro"] as? [String: Any])?["messageId"] as? String, "um-9")
        XCTAssertEqual(recorder.sessions, ["fork-1"])
    }

    func testSteeringNoteFilterFlushesTrailingBracketAtTurnEnd() {
        var filter = KiroSteeringNoteFilter()
        filter.note(["sessionUpdate": "session_info_update", "_meta": ["kiro": ["kind": "steering_injected"]]])
        XCTAssertEqual(filter.filter("Done ["), "Done ")
        XCTAssertEqual(filter.flush(), "[")
        XCTAssertEqual(filter.flush(), "")
    }
}
