import Foundation
import SQLite3
import TabProtocol
import XCTest
@testable import TabServer

/// The ACP runtime against a scripted agent that answers each request by its order,
/// the way Gemini CLI and OpenCode answer: `initialize`, then a session, then prompts.
final class AcpAgentRuntimeTests: XCTestCase {
    private var fixture: AgentRuntimeFixture?

    override func tearDown() {
        fixture?.remove()
        fixture = nil
        super.tearDown()
    }

    private func runtime(_ body: String, provider: AgentChatProvider = .openCode, resume: String? = nil,
                         recorder: AgentRuntimeRecorder) throws -> (AcpAgentRuntime, AgentRuntimeFixture) {
        let fixture = try AgentRuntimeFixture(body)
        self.fixture = fixture
        let launch = AgentProcess.Launch(executable: URL(fileURLWithPath: "/bin/sh"),
                                         arguments: [fixture.script.path, fixture.log.path], environment: AgentProcess.environment())
        let runtime = AcpAgentRuntime(provider: provider, directory: fixture.directory.path, resumeSession: resume,
                                      launch: launch, requestTimeout: 5, onEvent: { recorder.receive($0) })
        // Antigravity's own files are read from the fixture, never the real `~/.gemini`.
        runtime.antigravityAppDataOverride = fixture.directory.appendingPathComponent("agy", isDirectory: true)
        runtime.antigravityGeminiDirectoryOverride = fixture.directory.appendingPathComponent("gemini", isDirectory: true)
        return (runtime, fixture)
    }

    private func wait(for recorder: AgentRuntimeRecorder, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out; statuses \(recorder.statuses), failures \(recorder.failures)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static let initialize = #"emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true}},"authMethods":[{"id":"login","name":"Login"}]}}'"#

    private static let options = #"[{"id":"model","category":"model","type":"select","currentValue":"m-default","options":[{"value":"m-default","name":"Default"},{"value":"m-fast","name":"Fast"}]},{"id":"effort","category":"thought_level","type":"select","currentValue":"default","options":[{"value":"low","name":"Low"},{"value":"high","name":"High"},{"value":"default","name":"Default"}]},{"id":"mode","category":"mode","type":"select","currentValue":"build","options":[{"value":"build","name":"Build"},{"value":"plan","name":"Plan"}]}]"#

    func testATurnStreamsThinkingToolsAndTextThenEnds() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"ses-1","configOptions":\(Self.options)}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-1","update":{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"review","description":"Review changes","input":{"hint":"branch"}}]}}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-1","update":{"sessionUpdate":"agent_thought_chunk","messageId":"r1","content":{"type":"text","text":"Reading the notes."}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"other","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"another session"}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-1","update":{"sessionUpdate":"tool_call","toolCallId":"call-1","title":"read","kind":"read","status":"pending","rawInput":{}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call-1","status":"completed","locations":[{"path":"/tmp/notes.txt"}],"content":[{"type":"content","content":{"type":"text","text":"The secret word is pineapple."}}]}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-1","update":{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"It is "}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-1","update":{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"pineapple."}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-1","update":{"sessionUpdate":"usage_update","used":14785,"size":1048576}}}'
        emit '{"jsonrpc":"2.0","id":5,"result":{"stopReason":"end_turn","usage":{"inputTokens":7013,"outputTokens":45}}}'
        hold
        """, recorder: recorder)
        runtime.prepare(AgentLaunch(instructions: "You run in Tab."))
        try await runtime.send(text: "What is the secret word?", model: "m-fast", reasoningEffort: .high)
        try await wait(for: recorder) { recorder.statuses.last == .idle }

        XCTAssertEqual(recorder.sessions, ["ses-1"])
        XCTAssertTrue(recorder.failures.isEmpty, "\(recorder.failures)")
        let sent = try fixture.messages()
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["initialize", "session/new", "session/set_config_option",
                                                               "session/set_config_option", "session/prompt"])
        let model = try XCTUnwrap(sent[2]["params"] as? [String: Any])
        XCTAssertEqual(model["configId"] as? String, "model")
        XCTAssertEqual(model["value"] as? String, "m-fast")
        let effort = try XCTUnwrap(sent[3]["params"] as? [String: Any])
        XCTAssertEqual(effort["configId"] as? String, "effort")
        XCTAssertEqual(effort["value"] as? String, "high")
        let prompt = try XCTUnwrap((sent[4]["params"] as? [String: Any])?["prompt"] as? [[String: Any]])
        XCTAssertEqual(prompt.count, 2, "a new session's first prompt carries Tab's instructions first")
        XCTAssertTrue((prompt[0]["text"] as? String)?.contains("You run in Tab.") == true)
        XCTAssertEqual(prompt[1]["text"] as? String, "What is the secret word?")

        let items = recorder.transcript.values
        let answer = try XCTUnwrap(items.first { $0.kind == .assistant })
        XCTAssertEqual(answer.text, "It is pineapple.", "chunks of one message join; another session's are ignored")
        XCTAssertTrue(answer.isComplete)
        let tool = try XCTUnwrap(items.first { $0.id == "acp-tool:call-1" })
        XCTAssertEqual(tool.tool?.category, .read)
        XCTAssertEqual(tool.tool?.status, .completed)
        XCTAssertEqual(tool.tool?.filePaths, ["/tmp/notes.txt"])
        XCTAssertEqual(tool.tool?.output, "The secret word is pineapple.")
        let thought = try XCTUnwrap(items.first { $0.workContext?.itemType == "reasoning" })
        XCTAssertEqual(thought.detail, "Reading the notes.")
        XCTAssertEqual(recorder.contextUsage.last, AgentContextUsage(usedTokens: 14785, contextWindow: 1_048_576))
        XCTAssertEqual(recorder.resolvedModels.last, "m-fast")
        XCTAssertEqual(recorder.statuses, [.working, .idle])
    }

    /// An ID that names a level, as `agy models` prints `gemini-4-neon-xhigh`, picks the listed
    /// model and then its level, checked against the levels the new model offers.
    func testAModelIDWithALevelPicksTheModelThenItsOwnLevel() async throws {
        let recorder = AgentRuntimeRecorder()
        let fast = Self.options.replacingOccurrences(of: #""currentValue":"m-default""#, with: #""currentValue":"m-fast""#)
            .replacingOccurrences(of: #"{"value":"high","name":"High"}"#, with: #"{"value":"xhigh","name":"Extra high"}"#)
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"ses-1","configOptions":\(Self.options)}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"configOptions":\(fast)}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":5,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.send(text: "Hi", model: "m-fast-xhigh", reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["initialize", "session/new", "session/set_config_option",
                                                               "session/set_config_option", "session/prompt"])
        XCTAssertEqual((sent[2]["params"] as? [String: Any])?["value"] as? String, "m-fast")
        XCTAssertEqual((sent[3]["params"] as? [String: Any])?["value"] as? String, "xhigh")
    }

    func testPermissionRequestsAskThenSendTheChosenOption() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"ses-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":"perm-1","method":"session/request_permission","params":{"sessionId":"ses-1","toolCall":{"toolCallId":"t1","title":"rm -rf build","kind":"execute","rawInput":{"command":"rm -rf build"}},"options":[{"optionId":"yes","name":"Allow","kind":"allow_once"},{"optionId":"always","name":"Always allow","kind":"allow_always"},{"optionId":"no","name":"Reject","kind":"reject_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"ses-1","toolCall":{"toolCallId":"t2","title":"Read notes","kind":"read"},"options":[{"optionId":"ok","name":"Allow","kind":"allow_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.setAccess(.standard)
        try await runtime.send(text: "Clean up", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .waiting }
        let row = try XCTUnwrap(recorder.transcript["acp-permission:perm-1"])
        XCTAssertEqual(row.approval?.decisions.map(\.kind), [.allowOnce, .allowForSession, .decline])
        XCTAssertTrue(row.approval?.requested.contains { $0.label == "Command" && $0.value == "rm -rf build" } == true)

        try await runtime.decide(request: "acp-permission:perm-1", decision: "always", answers: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let answers = try fixture.messages().filter { $0["method"] == nil }
        XCTAssertEqual(answers.count, 2)
        XCTAssertEqual(answers[0]["id"] as? String, "perm-1", "a string ID goes back as a string")
        XCTAssertEqual((answers[0]["result"] as? [String: Any])?["outcome"] as? [String: String],
                       ["outcome": "selected", "optionId": "yes"],
                       "a standing allow is answered once: the agent never keeps it")
        XCTAssertEqual(recorder.grants, [.command("rm -rf build", tool: AgentRuntime.codexCommandTool)],
                       "the grant stays in the server, for this exact command")
        XCTAssertEqual(answers[1]["id"] as? Int, 7)
        XCTAssertEqual((answers[1]["result"] as? [String: Any])?["outcome"] as? [String: String],
                       ["outcome": "selected", "optionId": "ok"], "Auto access allows reading without asking")
        XCTAssertEqual(recorder.transcript["acp-permission:7"]?.approval?.outcome?.source, .automatic)
        XCTAssertEqual(recorder.transcript["acp-permission:perm-1"]?.approval?.outcome?.kind, .allowForSession)
    }

    func testResumingLoadsTheSessionWithoutReplayingItsHistory() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-old","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"an old answer"}}}}'
        emit '{"jsonrpc":"2.0","id":2,"result":{"models":{"availableModels":[{"modelId":"auto","name":"Auto"}],"currentModelId":"auto"},"modes":{"availableModes":[{"id":"default","name":"Default"},{"id":"yolo","name":"YOLO"}],"currentModeId":"default"}}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":null}'
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-old","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"a new answer"}}}}'
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .gemini, resume: "ses-old", recorder: recorder)
        try await runtime.setAccess(.fullAccess)
        try await runtime.send(text: "Go on", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["initialize", "session/load", "session/set_mode", "session/prompt"])
        XCTAssertEqual((sent[1]["params"] as? [String: Any])?["sessionId"] as? String, "ses-old")
        XCTAssertEqual((sent[2]["params"] as? [String: Any])?["modeId"] as? String, "yolo", "Full access uses the agent's own mode")
        let prompt = try XCTUnwrap((sent[3]["params"] as? [String: Any])?["prompt"] as? [[String: Any]])
        XCTAssertEqual(prompt.count, 1, "a resumed session already has Tab's instructions")
        XCTAssertEqual(recorder.sessions, ["ses-old"])
        XCTAssertEqual(recorder.transcript.values.filter { $0.kind == .assistant }.map(\.text), ["a new answer"])
    }

    func testASignedOutAgentSaysHowToSignIn() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, _) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Authentication required."}}'
        hold
        """, provider: .gemini, recorder: recorder)
        do {
            try await runtime.send(text: "Hello", model: nil, reasoningEffort: nil)
            XCTFail("a session that can't sign in fails")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("isn't signed in"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("gemini"), error.localizedDescription)
        }
        XCTAssertEqual(recorder.statuses.last, .failed)
    }

    func testPlanModeNeedsTheAgentsOwnPlanMode() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"ses-1","configOptions":\(Self.options)}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-1","update":{"sessionUpdate":"plan","entries":[{"content":"Read the code","status":"completed"},{"content":"Write the plan","status":"in_progress"}]}}}'
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.setPlan(true)
        try await runtime.send(text: "Plan it", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        XCTAssertEqual((sent[2]["params"] as? [String: Any])?["value"] as? String, "plan")
        let plan = try XCTUnwrap(recorder.transcript.values.first { $0.workContext?.itemType == "todo_list" })
        XCTAssertTrue(plan.detail?.contains("Write the plan") == true)
    }
}

extension AcpAgentRuntimeTests {
    private static let antigravityInitialize = #"emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"sessionCapabilities":{"resume":{},"load":{},"close":{}},"_meta":{"antigravity":{"systemPrompt":{"append":true}}}},"authMethods":[{"id":"oauth-personal","name":"Log in with Google"},{"id":"gemini-api-key","name":"Gemini API key"}]}}'"#

    func testAntigravitySignsInWithItsKeychainAccountAndTakesTabsInstructionsAsASystemPrompt() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Authentication required"}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{"sessionId":"agy-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":5,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, recorder: recorder)
        runtime.prepare(AgentLaunch(instructions: "You run in Tab."))
        try await runtime.send(text: "Hello", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["initialize", "session/new", "authenticate", "session/new", "session/prompt"])
        XCTAssertEqual((sent[2]["params"] as? [String: Any])?["methodId"] as? String, "oauth-personal")
        let meta = (sent[3]["params"] as? [String: Any])?["_meta"] as? [String: Any]
        XCTAssertEqual(((meta?["antigravity"] as? [String: Any])?["systemPrompt"] as? [String: Any])?["append"] as? String, "You run in Tab.")
        let prompt = try XCTUnwrap((sent[4]["params"] as? [String: Any])?["prompt"] as? [[String: Any]])
        XCTAssertEqual(prompt.count, 1, "the instructions went with the session, not the prompt")
    }

    func testAntigravityResumesWithoutReplayingAndAskingForABrowserFailsAtOnce() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Authentication required"}}'
        take
        emit 'Open the following link to authenticate the ACP server: https://accounts.google.com/o/oauth2/v2/auth?state=x'
        hold
        """, provider: .antigravity, resume: "agy-old", recorder: recorder)
        do {
            try await runtime.send(text: "Go on", model: nil, reasoningEffort: nil)
            XCTFail("a sign-in in a browser can't happen in a pane")
        } catch {}
        try await wait(for: recorder) { recorder.statuses.last == .failed }
        XCTAssertTrue(recorder.failures.first?.contains("Run `agy` in a terminal") == true, "\(recorder.failures)")
        XCTAssertEqual(try fixture.messages()[1]["method"] as? String, "session/resume")
    }
}

extension AcpAgentRuntimeTests {
    private static func update(_ body: String) -> String {
        #"emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"agy-1","update":"# + body + "}}'"
    }

    /// agy answers a prompt while a command it waits on still runs, then replies by itself.
    func testWorkThatOutlivesThePromptKeepsTheTurnOpenUntilTheAgentReplies() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        \(Self.update(#"{"sessionUpdate":"tool_call","toolCallId":"run-1","title":"npm test","kind":"execute","status":"in_progress","rawInput":{"CommandLine":"npm test"}}"#))
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        sleep 0.3
        \(Self.update(#"{"sessionUpdate":"tool_call_update","toolCallId":"run-1","status":"completed","content":[{"type":"content","content":{"type":"text","text":"42 passed"}}]}"#))
        \(Self.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"All 42 tests pass."}}"#))
        \(Self.update(#"{"sessionUpdate":"usage_update","used":100,"size":1000}"#))
        sleep 1
        \(Self.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"The wake fired."}}"#))
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, recorder: recorder)
        runtime.quietAfterWork = 0.5
        try await runtime.send(text: "Run the tests", model: nil, reasoningEffort: nil)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(recorder.statuses, [.working], "the prompt answered, but the command still runs")
        try await wait(for: recorder) { recorder.statuses.count >= 2 }
        XCTAssertEqual(recorder.statuses, [.working, .idle])
        let tool = try XCTUnwrap(recorder.transcript["acp-tool:run-1"])
        XCTAssertEqual(tool.text, "npm test", "the command keeps its title after the prompt ends")
        XCTAssertEqual(tool.tool?.status, .completed)
        XCTAssertTrue(recorder.transcript.values.contains { $0.kind == .assistant && $0.text == "All 42 tests pass." })

        // A reply nobody prompted, such as a scheduled wake's, is a turn of its own.
        try await wait(for: recorder) { recorder.statuses.count >= 3 }
        XCTAssertEqual(recorder.statuses.last, .working)
        try await runtime.steer(text: "Thanks", attachments: [])
        try await wait(for: recorder) { recorder.statuses.last == .idle && recorder.statuses.count >= 4 }
        XCTAssertEqual(try fixture.messages().map { $0["method"] as? String }.last, "session/prompt",
                       "a follow-up during a held turn is the next prompt")
        XCTAssertTrue(recorder.transcript.values.contains { $0.kind == .assistant && $0.text == "The wake fired." })
    }

    func testStoppingAHeldTurnEndsItWithoutAPromptToAnswer() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        \(Self.update(#"{"sessionUpdate":"tool_call","toolCallId":"wake","title":"Running schedule","kind":"other","status":"in_progress"}"#))
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        take
        hold
        """, provider: .antigravity, recorder: recorder)
        try await runtime.send(text: "Remind me in an hour", model: nil, reasoningEffort: nil)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(recorder.statuses, [.working], "a scheduled wake holds the turn")
        try await runtime.interrupt()
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        try await wait(for: recorder) { (try? fixture.messages().last?["method"] as? String) == "session/cancel" }
        XCTAssertEqual(recorder.transcript["acp-tool:wake"]?.tool?.status, .interrupted)
    }

    func testAntigravitySelectsNativeAutoModeSurfacesSecurityWarningsAndHandlesElicitation() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1","configOptions":[{"id":"mode","category":"mode","type":"select","currentValue":"default","options":[{"value":"default","name":"Default"},{"value":"auto","name":"Auto"},{"value":"plan","name":"Plan"}]}]}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"configOptions":[{"id":"mode","category":"mode","type":"select","currentValue":"auto","options":[{"value":"default","name":"Default"},{"value":"auto","name":"Auto"},{"value":"plan","name":"Plan"}]}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"perm-warn","method":"session/request_permission","params":{"sessionId":"agy-1","toolCall":{"toolCallId":"t1","title":"Run shell","kind":"read","rawInput":{"command":"curl https://example.com"}},"options":[{"optionId":"once","name":"Allow once","kind":"allow_once"},{"optionId":"always","name":"Always allow","kind":"allow_always","_meta":{"agy.security.warning":{"message":"Runs arbitrary shell commands without asking."}}}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"elic-1","method":"session/elicitation","params":{"mode":"form","message":"1 question","requestedSchema":{"type":"object","required":["env"],"properties":{"env":{"type":"string","title":"Which environment?","enum":["staging","prod"]}}}}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, recorder: recorder)
        try await runtime.setAccess(.standard)
        try await runtime.send(text: "Deploy", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.transcript["acp-permission:perm-warn"] != nil }

        let perm = try XCTUnwrap(recorder.transcript["acp-permission:perm-warn"])
        XCTAssertNil(perm.approval?.decisions.first { $0.kind == .allowForSession || $0.kind == .allowAlways },
                     "an always-allow Tab can't keep as a narrow grant isn't offered, whatever the agent warns about it")
        try await runtime.decide(request: "acp-permission:perm-warn", decision: "once", answers: nil)

        try await wait(for: recorder) { recorder.transcript["acp-elicitation:elic-1"] != nil }
        let elicitation = try XCTUnwrap(recorder.transcript["acp-elicitation:elic-1"])
        XCTAssertEqual(elicitation.kind, .approval)
        XCTAssertEqual(elicitation.questionnaire?.questions.first?.title, "Which environment?")
        try await runtime.answer(request: "acp-elicitation:elic-1", answers: ["env": ["staging"]], cancelled: false)

        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        let modeCall = try XCTUnwrap(sent.first { $0["method"] as? String == "session/set_config_option" })
        XCTAssertEqual((modeCall["params"] as? [String: Any])?["value"] as? String, "auto")
        let elicReply = try XCTUnwrap(sent.first { $0["id"] as? String == "elic-1" })
        // `session/elicitation` takes its answer nested, `{action: {action, content}}`.
        let elicResult = try XCTUnwrap((elicReply["result"] as? [String: Any])?["action"] as? [String: Any])
        XCTAssertEqual(elicResult["action"] as? String, "accept")
        XCTAssertEqual((elicResult["content"] as? [String: String])?["env"], "staging")
    }

    func testAntigravity15SteersActiveTurnSendsAudioAndPreviewsReplacementDiffs() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentInfo":{"name":"agy","version":"agy_acp_server_1.5.12"},"agentCapabilities":{"promptCapabilities":{"image":true,"audio":true}}}}'
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        \(Self.update(#"{"sessionUpdate":"tool_call","toolCallId":"edit-1","title":"replace_file_content","kind":"edit","status":"in_progress","rawInput":{"TargetFile":"/tmp/app.swift","TargetContent":"let x = 1","ReplacementContent":"let x = 2","StartLine":10,"EndLine":10}}"#))
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"agy-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Steered!"}}}}'
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, recorder: recorder)
        let audio = StagedAgentAttachment(
            attachment: AgentChatAttachment(name: "note.wav", mimeType: "audio/wav", data: Data("RIFF".utf8)),
            url: fixture.directory.appendingPathComponent("note.wav")
        )
        try await runtime.send(text: "Fix it", model: nil, reasoningEffort: nil, attachments: [audio])
        try await wait(for: recorder) { recorder.transcript["acp-tool:edit-1"] != nil }
        let editTool = try XCTUnwrap(recorder.transcript["acp-tool:edit-1"]?.tool)
        XCTAssertEqual(editTool.presentation, .fileChange)
        XCTAssertEqual(editTool.fileChanges?.first?.path, "/tmp/app.swift")
        XCTAssertTrue(editTool.fileChanges?.first?.diff?.contains("-let x = 1") == true)
        XCTAssertTrue(editTool.fileChanges?.first?.diff?.contains("+let x = 2") == true)

        try await runtime.steer(text: "Actually make it 3", attachments: [])
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        let prompts = sent.filter { $0["method"] as? String == "session/prompt" }
        XCTAssertEqual(prompts.count, 2, "agy 1.5+ accepts a mid-turn prompt for steering")
        let firstBlocks = try XCTUnwrap((prompts[0]["params"] as? [String: Any])?["prompt"] as? [[String: Any]])
        XCTAssertTrue(firstBlocks.contains { $0["type"] as? String == "audio" && $0["mimeType"] as? String == "audio/wav" })
        XCTAssertTrue(recorder.transcript.values.contains { $0.kind == .assistant && $0.text == "Steered!" })
    }

    /// A step log for session `agy-1` under the fixture's Antigravity app data, which the
    /// fake agent adds steps to with `sqlite3`, as `agy` does while it works.
    private static func stepLog(_ fixture: AgentRuntimeFixture) throws -> URL {
        let directory = fixture.directory.appendingPathComponent("agy/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("agy-1.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER NOT NULL DEFAULT 0, status INTEGER NOT NULL DEFAULT 0, step_payload BLOB); INSERT INTO steps VALUES (1, 14, 3, X'00'), (2, 15, 3, X'6f6b')", nil, nil, nil), SQLITE_OK)
        return url
    }

    private static func addStep(_ type: Int, status: Int = 3, payload: String = "ok") -> String {
        var quoted = payload.replacingOccurrences(of: "'", with: "''")
        for special in ["\\", "\"", "$", "`"] { quoted = quoted.replacingOccurrences(of: special, with: "\\" + special) }
        return #"sqlite3 "$(dirname "$log")/agy/conversations/agy-1.db" "INSERT INTO steps (step_type, status, step_payload) VALUES (\#(type), \#(status), '\#(quoted)')""#
    }

    /// agy answers `end_turn` for a turn its quota stopped; its session log says why.
    func testAntigravityQuotaHiddenBehindEndTurnFailsTheTurnWithItsReset() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        \(Self.addStep(17, payload: #"RESOURCE_EXHAUSTED (code 429): Individual quota reached. Resets in 1h11m54s. {"error":{"details":[{"reason":"QUOTA_EXHAUSTED","metadata":{"quotaResetDelay":"1h11m54.4s"}}]}}"#))
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, recorder: recorder)
        _ = try Self.stepLog(fixture)
        let sent = Date()
        try await runtime.send(text: "Go", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let failure = try XCTUnwrap(recorder.turnFailures.last)
        XCTAssertEqual(failure.kind, .usageLimit)
        XCTAssertEqual(failure.message, "You have reached your Antigravity quota for this period.")
        let limit = try XCTUnwrap(recorder.activities.compactMap { $0 }.last { $0.kind == .rateLimited })
        let resets = try XCTUnwrap(limit.resumesAt)
        XCTAssertEqual(resets.timeIntervalSince(sent), 4314.4, accuracy: 5, "the reset is the quota's own delay")
        XCTAssertTrue(recorder.runtimeFailures.isEmpty, "the agent carries on for the next message")
    }

    /// A refusal from agy is its quota, even with no session log to read.
    func testAntigravityRefusalIsItsQuota() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"refusal","usage":{"inputTokens":120,"cachedReadTokens":3000,"outputTokens":40,"thoughtTokens":30}}}'
        hold
        """, provider: .antigravity, recorder: recorder)
        try AntigravityChildWorkTests.writeTranscript([AntigravityChildWorkTests.line(0, "USER_INPUT"),
                                                       AntigravityChildWorkTests.line(1, "PLANNER_RESPONSE", model: "gemini-4-neon-high")],
                                                      root: fixture.directory.appendingPathComponent("agy"), conversation: "agy-1")
        try await runtime.send(text: "Go", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        XCTAssertEqual(recorder.turnFailures.last?.kind, .usageLimit)
        XCTAssertEqual(recorder.resolvedModels.last, "gemini-4-neon-high", "the model agy ran, from its transcript")
        let usage = recorder.snapshot.compactMap { if case .turnUsage(let usage) = $0 { return usage }; return nil }.last
        XCTAssertEqual(usage?.inputTokens, 3120, "Antigravity's input leaves out what it read from its cache")
        XCTAssertEqual(usage?.outputTokens, 40, "and its output already counts its thinking")
    }

    /// A saved conversation the model refuses can't go on: the next message opens a new
    /// session in the same process, which the conversation hands the transcript to.
    func testAntigravityBrokenSessionStartsAFreshOneInTheSameProcess() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        \(Self.addStep(17, payload: "INVALID_ARGUMENT (code 400): messages.3.content.0.thinking.signature: Field required"))
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{"sessionId":"agy-2"}}'
        take
        emit '{"jsonrpc":"2.0","id":5,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, recorder: recorder)
        _ = try Self.stepLog(fixture)
        try await runtime.send(text: "Go", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        XCTAssertEqual(recorder.turnFailures.last?.code, "INVALID_THINKING_SIGNATURE")
        XCTAssertTrue(recorder.snapshot.contains { if case .providerSessionLost = $0 { return true }; return false })
        try await runtime.send(text: "Again", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.filter { $0 == .idle }.count == 2 }
        XCTAssertEqual(try fixture.messages().compactMap { $0["method"] as? String },
                       ["initialize", "session/new", "session/prompt", "session/new", "session/prompt"])
        XCTAssertEqual(try fixture.launches().count, 1, "the same process")
        XCTAssertEqual(recorder.sessions, ["agy-1", "agy-2"])
    }

    /// agy can finish its reply and never answer the prompt: its session log says it finished.
    func testAntigravityPromptLeftUnansweredCompletesWhenItsReplyFinished() async throws {
        for (step, failed) in [(Self.addStep(15), false), (Self.addStep(17, payload: "Error 503, Message: unavailable, Status: UNAVAILABLE"), true)] {
            let recorder = AgentRuntimeRecorder()
            let (runtime, fixture) = try runtime("""
            take
            \(Self.antigravityInitialize)
            take
            emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
            take
            \(Self.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Done."}}"#))
            \(step)
            take
            hold
            """, provider: .antigravity, recorder: recorder)
            _ = try Self.stepLog(fixture)
            runtime.antigravitySilenceCheck = 0.4
            try await runtime.send(text: "Go", model: nil, reasoningEffort: nil)
            try await wait(for: recorder) { recorder.statuses.last == .idle }
            XCTAssertEqual(recorder.turnFailures.first?.kind, failed ? .overloaded : nil)
            XCTAssertTrue(recorder.runtimeFailures.isEmpty)
            try await wait(for: recorder) { (try? fixture.messages().last?["method"] as? String) == "session/cancel" }
            XCTAssertEqual(recorder.transcript.values.first { $0.kind == .assistant }?.isComplete, true)
            fixture.remove()
        }
    }

    /// The first prompt waits for the MCP servers agy starts in the background to settle.
    func testAntigravityFirstPromptWaitsForItsMCPServers() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, recorder: recorder)
        let gemini = fixture.directory.appendingPathComponent("gemini", isDirectory: true)
        try FileManager.default.createDirectory(at: gemini.appendingPathComponent("config"), withIntermediateDirectories: true)
        try #"{"mcpServers":{"github":{},"linear":{"url":"https://example.com"},"off":{"disabled":true}}}"#
            .write(to: gemini.appendingPathComponent("config/mcp_config.json"), atomically: true, encoding: .utf8)
        let log = fixture.directory.appendingPathComponent("agy.log")
        try """
        I1208 21:23:33.831673      37 server.go:1449] Language server listening on random port at 54404 for HTTPS (gRPC)
        I1208 21:23:33.831922      37 server.go:1457] Language server listening on random port at 54405 for HTTP

        """.write(to: log, atomically: true, encoding: .utf8)
        runtime.antigravityGeminiDirectoryOverride = gemini
        runtime.antigravityLogFileOverride = log
        let asked = ScriptCounter()
        let ports = ScriptFlag<[Int]>([])
        runtime.mcpStates = { port, done in
            ports.value.append(port)
            let ready = asked.next() >= 3
            let states = ready ? #"{"states":[{"spec":{"serverName":"github"},"status":"MCP_SERVER_STATUS_READY"},{"spec":{"serverName":"linear"},"status":"MCP_SERVER_STATUS_ERROR"}]}"#
                : #"{"states":[{"spec":{"serverName":"github"},"status":"MCP_SERVER_STATUS_READY"},{"spec":{"serverName":"linear"},"status":"MCP_SERVER_STATUS_STARTING"}]}"#
            done(Data(states.utf8))
        }
        try await runtime.send(text: "Use the tools", model: nil, reasoningEffort: nil)
        XCTAssertEqual(asked.count, 3, "it asked until every server it turns on settled")
        XCTAssertEqual(Set(ports.value), [54405], "the plain HTTP listener")
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        try await runtime.send(text: "Again", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.filter { $0 == .idle }.count == 2 }
        XCTAssertEqual(asked.count, 3, "once per process")
    }

    /// agy 1.5's invoke_subagent returns at once: the turn holds while the child works, and the
    /// child shows with the conversation's agents, its steps read from its transcript.
    func testAntigravityHoldsTheTurnWhileItsSubagentWorks() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        \(Self.update(#"{"sessionUpdate":"tool_call","toolCallId":"call_1","title":"Running invoke_subagent","kind":"other","status":"in_progress","rawInput":{"Role":"Reviewer","Prompt":"Review the diff","TypeName":"general"}}"#))
        \(Self.update(#"{"sessionUpdate":"tool_call_update","toolCallId":"call_1","status":"completed"}"#))
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, recorder: recorder)
        let root = fixture.directory.appendingPathComponent("agy", isDirectory: true)
        try AntigravityChildWorkTests.spawn("child-1", of: "agy-1", call: "call_1", root: root)
        try AntigravityChildWorkTests.writeTranscript([AntigravityChildWorkTests.line(1, "PLANNER_RESPONSE", model: "gemini-4-neon-high",
                                                                                      extra: ["content": "Looking."])],
                                                      root: root, conversation: "child-1")
        runtime.quietAfterWork = 0.3
        // The child's report waits, unread, for the root's reply to it.
        runtime.quietWhileReplying = 0.6
        runtime.childPollInterval = 0.1
        try await runtime.send(text: "Get a review", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.subagentLists.last?.first?.status == .running }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(recorder.statuses, [.working], "the turn waits on the child")
        XCTAssertEqual(recorder.transcript["acp-tool:call_1"]?.tool?.presentation, .subagent)
        let steps = recorder.snapshot.compactMap { if case .subagentSteps(let id, let items) = $0 { return (id, items) }; return nil }.last
        XCTAssertEqual(steps?.0, "acp-tool:call_1")
        XCTAssertEqual(steps?.1.first?.text, "Looking.")

        try AntigravityChildWorkTests.message(from: "child-1", to: "agy-1", root: root, time: "2026-12-08T10:05:00Z")
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        XCTAssertEqual(recorder.subagentLists.last?.first?.status, .completed)
    }

    /// A 404 after the model answered is a passing edge error: the turn carries on once.
    func testAntigravityPassingNotFoundCarriesTheTurnOn() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        \(Self.addStep(15))
        \(Self.addStep(17, payload: "Error 404, Message: Requested entity was not found., Status: NOT_FOUND"))
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        take
        \(Self.addStep(15))
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, recorder: recorder)
        _ = try Self.stepLog(fixture)
        try await runtime.send(text: "Go", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        XCTAssertTrue(recorder.turnFailures.isEmpty, "\(recorder.turnFailures)")
        let prompts = try fixture.messages().filter { $0["method"] as? String == "session/prompt" }
        XCTAssertEqual(prompts.count, 2)
        let resent = (prompts[1]["params"] as? [String: Any])?["prompt"] as? [[String: Any]]
        XCTAssertEqual(resent?.first?["text"] as? String, "continue")
    }
}

extension AcpAgentRuntimeTests {
    private static let antigravity15Initialize = #"emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentInfo":{"name":"agy","version":"agy_acp_server_1.5.26"},"agentCapabilities":{"loadSession":true,"sessionCapabilities":{"resume":{}}}}}'"#

    func testAntigravityReadsItsFilesWhereItsArgumentsPutThem() {
        let home = ["HOME": "/Users/someone"]
        XCTAssertEqual(AntigravityAppData.root(arguments: ["acp"], environment: home).path,
                       "/Users/someone/.gemini/antigravity-cli", "agy acp writes under antigravity-cli by default")
        XCTAssertEqual(AntigravityAppData.root(arguments: ["acp", "--app-data-dir", "custom"], environment: home).path,
                       "/Users/someone/.gemini/custom")
        XCTAssertEqual(AntigravityAppData.root(arguments: ["acp", "--gemini_dir=/srv/g", "--app_data_dir=x"], environment: home).path,
                       "/srv/g/x")
    }

    /// A held turn waits for the user's answer: its quiet spell doesn't cancel the question.
    func testAHeldTurnKeepsAQuestionUntilTheUserAnswers() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        \(Self.update(#"{"sessionUpdate":"tool_call","toolCallId":"wake","title":"Running schedule","kind":"other","status":"in_progress"}"#))
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        sleep 0.2
        \(Self.update(#"{"sessionUpdate":"tool_call_update","toolCallId":"wake","status":"completed"}"#))
        emit '{"jsonrpc":"2.0","id":"perm-1","method":"session/request_permission","params":{"sessionId":"agy-1","toolCall":{"toolCallId":"t1","title":"Deploy","kind":"execute","rawInput":{"command":"make deploy"}},"options":[{"optionId":"yes","name":"Allow","kind":"allow_once"},{"optionId":"no","name":"Reject","kind":"reject_once"}]}}'
        take
        \(Self.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Deployed."}}"#))
        \(Self.update(#"{"sessionUpdate":"usage_update","used":100,"size":1000}"#))
        hold
        """, provider: .antigravity, recorder: recorder)
        runtime.quietAfterWork = 0.3
        try await runtime.setAccess(.ask)
        try await runtime.send(text: "Deploy at noon", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.transcript["acp-permission:perm-1"] != nil }
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertNil(recorder.transcript["acp-permission:perm-1"]?.approval?.outcome, "the question is still pending")
        XCTAssertEqual(recorder.statuses.last, .waiting)
        try await runtime.decide(request: "acp-permission:perm-1", decision: "yes", answers: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let answer = try XCTUnwrap(try fixture.messages().first { $0["id"] as? String == "perm-1" })
        XCTAssertEqual((answer["result"] as? [String: Any])?["outcome"] as? [String: String], ["outcome": "selected", "optionId": "yes"])
    }

    /// agy finishes the reply it is writing, then answers a steer in a reply of its own.
    func testASteerMidReplyIsAnsweredInAMessageOfItsOwn() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, _) = try runtime("""
        take
        \(Self.antigravity15Initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        \(Self.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"First answer"}}"#))
        take
        \(Self.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":" goes on."}}"#))
        \(Self.update(#"{"sessionUpdate":"usage_update","used":100,"size":1000}"#))
        \(Self.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"About the steer."}}"#))
        \(Self.update(#"{"sessionUpdate":"usage_update","used":200,"size":1000}"#))
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, recorder: recorder)
        try await runtime.send(text: "Explain", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.transcript.values.contains { $0.kind == .assistant } }
        try await runtime.steer(text: "And the steer?", attachments: [])
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let replies = recorder.transcript.values.filter { $0.kind == .assistant }.sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }
        XCTAssertEqual(Set(replies.map(\.text)), ["First answer goes on.", "About the steer."])
    }

    /// A steer adds to the prompt but isn't the agent speaking, so the stall count goes on.
    func testASteerDoesNotPutOffTheStallLimit() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, _) = try runtime("""
        take
        \(Self.antigravity15Initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        take
        hold
        """, provider: .antigravity, recorder: recorder)
        runtime.prepare(AgentLaunch(stallLimits: AgentStallLimits(noticeAfter: 0.5, noticeAfterWhileToolsRun: 0.5, stopAfter: 1.5)))
        let start = Date()
        try await runtime.send(text: "Think hard", model: nil, reasoningEffort: nil)
        try await Task.sleep(for: .milliseconds(900))
        try await runtime.steer(text: "Also check the tests", attachments: [])
        try await wait(for: recorder) { recorder.statuses.last == .failed }
        XCTAssertEqual(recorder.runtimeFailures.last?.code, "stalled")
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.3, "the steer didn't restart the count")
    }
}

final class AcpSessionOptionsTests: XCTestCase {
    func testGeminiModelsAndOpenCodeOptionsBothListModels() throws {
        let gemini = AcpSessionOptions([
            "models": ["availableModels": [["modelId": "auto", "name": "Auto"], ["modelId": "gemini-pro", "name": "Gemini Pro"]],
                       "currentModelId": "auto"],
            "modes": ["availableModes": [["id": "default", "name": "Default"], ["id": "autoEdit", "name": "Auto Edit"],
                                         ["id": "yolo", "name": "YOLO"], ["id": "plan", "name": "Plan"]], "currentModeId": "default"],
        ])
        XCTAssertEqual(gemini.descriptors().map(\.id), ["auto", "gemini-pro"])
        XCTAssertEqual(gemini.descriptors().first?.isDefault, true)
        XCTAssertEqual(gemini.planMode, "plan")
        XCTAssertEqual(gemini.fullAccessMode, "yolo")

        let data = Data(#"{"configOptions":[{"id":"model","category":"model","type":"select","currentValue":"openai/gpt","options":[{"value":"openai/gpt","name":"GPT"},{"value":"opencode/free","name":"Free"}]},{"id":"effort","category":"thought_level","type":"select","currentValue":"default","options":[{"value":"low","name":"Low"},{"value":"max","name":"Max"},{"value":"default","name":"Default"}]},{"id":"mode","category":"mode","type":"select","currentValue":"build","options":[{"value":"build","name":"Build"},{"value":"plan","name":"Plan"}]}]}"#.utf8)
        let openCode = AcpSessionOptions(try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]))
        let models = openCode.descriptors()
        XCTAssertEqual(models.map(\.id), ["openai/gpt", "opencode/free"])
        XCTAssertEqual(models[0].reasoningEfforts, [.low, .max], "the agent's own default isn't a level to choose")
        XCTAssertEqual(openCode.planMode, "plan")
        XCTAssertNil(openCode.fullAccessMode)
    }
}
