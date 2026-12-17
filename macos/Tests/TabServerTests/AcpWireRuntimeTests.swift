import Foundation
import TabProtocol
import XCTest
@testable import TabServer

/// The ACP runtime against scripted agents of both protocol generations: the handshake, a
/// v2 prompt that ends on idle, what arrives before a session starts or while one loads,
/// and the files, commands and questions an agent asks Tab for.
final class AcpWireRuntimeTests: XCTestCase {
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

    private static let v1Initialize = #"emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}'"#

    func testAV2AgentIsSpokenToInV2AndItsPromptEndsWhenItGoesIdle() async throws {
        let recorder = AgentRuntimeRecorder()
        let options = #"[{"configId":"model","category":"model","type":"select","currentValue":"m-a","options":[{"value":"m-a","name":"A"},{"value":"m-b","name":"B"}]},{"configId":"web","type":"boolean","currentValue":false,"name":"Web"}]"#
        let (runtime, fixture) = try runtime("""
        take
        emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":2,"info":{"name":"v2-agent","version":"1.0"},"capabilities":{"session":{"prompt":{"image":{}}}}}}'
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s2","configOptions":\(options)}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"configOptions":\(options.replacingOccurrences(of: #""currentValue":"m-a""#, with: #""currentValue":"m-b""#))}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s2","update":{"sessionUpdate":"state_update","state":"running"}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s2","update":{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"Done"}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s2","update":{"sessionUpdate":"agent_message","messageId":"m1","content":[{"type":"text","text":"Done here."}]}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s2","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn","usage":{"inputTokens":10,"outputTokens":2}}}}'
        hold
        """, recorder: recorder)
        try await runtime.send(text: "Go", model: "m-b", reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }

        XCTAssertTrue(recorder.failures.isEmpty, "\(recorder.failures)")
        XCTAssertEqual(runtime.generation, .v2)
        let sent = try fixture.messages()
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["initialize", "session/new", "session/set_config_option", "session/prompt"])
        let hello = try XCTUnwrap(sent[0]["params"] as? [String: Any])
        XCTAssertEqual(hello["protocolVersion"] as? Int, 2)
        XCTAssertNotNil(hello["info"])
        XCTAssertNotNil(hello["clientCapabilities"])
        let option = try XCTUnwrap(sent[2]["params"] as? [String: Any])
        XCTAssertEqual(option["configId"] as? String, "model")
        XCTAssertEqual(option["type"] as? String, "id")
        XCTAssertEqual(option["value"] as? String, "m-b")
        XCTAssertEqual(recorder.transcript.values.first { $0.kind == .assistant }?.text, "Done here.")
        XCTAssertEqual(recorder.statuses, [.working, .idle], "the empty answer to the prompt didn't end the turn; idle did")
        XCTAssertEqual(recorder.resolvedModels.last, "m-b")
    }

    func testModeOptionsAndCommandsSentBeforeTheSessionStartedAreKept() async throws {
        let recorder = AgentRuntimeRecorder()
        let modes = #"{"currentModeId":"code","availableModes":[{"id":"code","name":"Code"},{"id":"architect","name":"Architect"}]}"#
        let (runtime, _) = try runtime("""
        take
        \(Self.v1Initialize)
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"review","description":"Review"}]}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"current_mode_update","currentModeId":"architect"}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"other","update":{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"wrong","description":"Not ours"}]}}}'
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1","modes":\(modes)}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.send(text: "Hi", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let commands = recorder.snapshot.compactMap { event -> [AgentCommandDescriptor]? in
            if case .commandDescriptors(let list) = event { return list }
            return nil
        }
        XCTAssertEqual(commands.map { $0.map(\.name) }, [["review"]], "only the session's own update is applied")
        let planModes = recorder.snapshot.compactMap { event -> Bool? in
            if case .planMode(let value) = event { return value }
            return nil
        }
        XCTAssertEqual(planModes.first, true, "the agent's switch to its architect (plan) mode, sent early, still counts")
    }

    func testALoadThatReplaysAndGoesQuietIsReadyAndTakesItsLateAnswer() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.v1Initialize)
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"old-1","update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"earlier"}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"old-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"earlier answer"}}}}'
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"models":{"currentModelId":"late-model","availableModels":[{"modelId":"late-model","name":"Late"}]}}}'
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, resume: "old-1", recorder: recorder)
        runtime.sessionLoadReplayIdle = 0.3
        try await runtime.send(text: "Next", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        XCTAssertTrue(recorder.failures.isEmpty, "\(recorder.failures)")
        XCTAssertEqual(recorder.sessions, ["old-1"])
        XCTAssertEqual(try fixture.messages().map { $0["method"] as? String }, ["initialize", "session/load", "session/prompt"])
        XCTAssertFalse(recorder.transcript.values.contains { $0.text.contains("earlier") }, "the replay isn't shown again")
        try await wait(for: recorder) { recorder.resolvedModels.contains("late-model") }
    }

    func testAPermissionNamingOnlyItsCallIsFilledInAndWarnsAboutAlwaysAllowing() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.v1Initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}'
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"t1","title":"npm test","kind":"execute","status":"pending","rawInput":{"command":"npm test"},"locations":[{"path":"/w/package.json"}]}}}'
        emit '{"jsonrpc":"2.0","id":"p1","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t1"},"options":[{"optionId":"once","name":"Allow","kind":"allow_once"},{"optionId":"always","name":"Always","kind":"allow_always","_meta":{"agy.security.warning":{"title":"Shell","message":"Allowing always lets it run any npm script."}}},{"optionId":"no","name":"Reject","kind":"reject_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed"}}}'
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.setAccess(.ask)
        try await runtime.send(text: "Test it", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.transcript["acp-permission:p1"] != nil }
        let row = try XCTUnwrap(recorder.transcript["acp-permission:p1"])
        XCTAssertEqual(row.text, "npm test", "the title comes from the call's own update")
        XCTAssertEqual(row.workContext?.requestKind, "command")
        let request = try XCTUnwrap(row.approval)
        XCTAssertTrue(request.requested.contains { $0.label == "Command" && $0.value == "npm test" })
        XCTAssertTrue(request.requested.contains { $0.value == "/w/package.json" })
        let always = try XCTUnwrap(request.decisions.first { $0.kind == .allowForSession })
        XCTAssertTrue(always.consequence?.hasSuffix("OpenCode warns: Allowing always lets it run any npm script.") == true,
                      always.consequence ?? "")
        try await runtime.decide(request: "acp-permission:p1", decision: "once", answers: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let reply = try XCTUnwrap(try fixture.messages().first { $0["id"] as? String == "p1" })
        XCTAssertEqual(((reply["result"] as? [String: Any])?["outcome"] as? [String: Any])?["optionId"] as? String, "once")
    }

    func testAfterAToolCallTabCantReadNothingIsAllowedByItself() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, _) = try runtime("""
        take
        \(Self.v1Initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}'
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"t0","title":7,"kind":"read"}}}'
        emit '{"jsonrpc":"2.0","id":"p1","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t1","title":"Read notes","kind":"read"},"options":[{"optionId":"once","name":"Allow","kind":"allow_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.setAccess(.fullAccess)
        try await runtime.send(text: "Read", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.transcript["acp-permission:p1"] != nil }
        XCTAssertFalse(recorder.transcript["acp-permission:p1"]?.isComplete ?? true, "full access would allow it, but it waits for the person")
        try await runtime.decide(request: "acp-permission:p1", decision: "once", answers: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
    }

    func testAnAntigravityInteractionQuestionIsAskedAsAChoice() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.v1Initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":"q1","method":"session/request_permission","params":{"sessionId":"agy-1","toolCall":{"toolCallId":"interaction_42","title":"Which database?"},"options":[{"optionId":"pg","name":"Postgres","kind":"allow_once"},{"optionId":"lite","name":"SQLite","kind":"allow_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, recorder: recorder)
        try await runtime.setAccess(.fullAccess)
        try await runtime.send(text: "Set up storage", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.transcript["acp-elicitation:q1"] != nil }
        let row = try XCTUnwrap(recorder.transcript["acp-elicitation:q1"])
        XCTAssertFalse(row.isComplete, "a question is never answered by full access")
        let question = try XCTUnwrap(row.questionnaire?.questions.first)
        XCTAssertEqual(question.title, "Which database?")
        XCTAssertEqual(question.options.map(\.label), ["Postgres", "SQLite"])
        try await runtime.answer(request: "acp-elicitation:q1", answers: [question.id: ["SQLite"]], cancelled: false)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let reply = try XCTUnwrap(try fixture.messages().first { $0["id"] as? String == "q1" })
        let outcome = try XCTUnwrap((reply["result"] as? [String: Any])?["outcome"] as? [String: Any])
        XCTAssertEqual(outcome["outcome"] as? String, "selected")
        XCTAssertEqual(outcome["optionId"] as? String, "lite")
    }

    func testTheAgentReadsFilesInItsFolderAndRunsCommandsOnlyOnceAllowed() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.v1Initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}'
        take
        emit '{"jsonrpc":"2.0","id":"r1","method":"fs/read_text_file","params":{"sessionId":"s1","path":"notes.txt","line":2,"limit":1}}'
        take
        emit '{"jsonrpc":"2.0","id":"r2","method":"fs/read_text_file","params":{"sessionId":"s1","path":"/etc/hosts"}}'
        take
        emit '{"jsonrpc":"2.0","id":"w1","method":"fs/write_text_file","params":{"sessionId":"s1","path":"out/new.txt","content":"written"}}'
        take
        emit '{"jsonrpc":"2.0","id":"c1","method":"terminal/create","params":{"sessionId":"s1","command":"echo","args":["hi"]}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try "first\nsecond\nthird".write(to: fixture.directory.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try await runtime.setAccess(.standard)
        try await runtime.send(text: "Look", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        func reply(_ id: String) throws -> [String: Any] { try XCTUnwrap(sent.first { $0["id"] as? String == id }) }
        XCTAssertEqual((try reply("r1")["result"] as? [String: Any])?["content"] as? String, "second")
        XCTAssertEqual((try reply("r2")["error"] as? [String: Any])?["code"] as? Int, -32602, "outside the folder")
        XCTAssertNotNil(try reply("w1")["error"], "no edit was allowed, so Ask writes nothing")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("out/new.txt").path))
        XCTAssertNotNil(try reply("c1")["error"], "no command was allowed yet, so none runs")
        XCTAssertFalse(runtime.allowsClientCommand("echo", args: ["hi"]))
    }

    func testInFullAccessTheAgentsCommandRunsAndItsExitIsReported() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.v1Initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}'
        take
        emit '{"jsonrpc":"2.0","id":"c1","method":"terminal/create","params":{"sessionId":"s1","command":"printf","args":["built"]}}'
        take
        emit '{"jsonrpc":"2.0","id":"c2","method":"terminal/wait_for_exit","params":{"sessionId":"s1","terminalId":"tab-term-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":"c3","method":"terminal/output","params":{"sessionId":"s1","terminalId":"tab-term-1"}}'
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"t1","title":"Build","kind":"execute","status":"completed","content":[{"type":"terminal","terminalId":"tab-term-1"}]}}}'
        emit '{"jsonrpc":"2.0","id":"c4","method":"terminal/release","params":{"sessionId":"s1","terminalId":"tab-term-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.setAccess(.fullAccess)
        try await runtime.send(text: "Build", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        func result(_ id: String) -> [String: Any]? { sent.first { $0["id"] as? String == id }?["result"] as? [String: Any] }
        XCTAssertEqual(result("c1")?["terminalId"] as? String, "tab-term-1")
        XCTAssertEqual(result("c2")?["exitCode"] as? Int, 0)
        XCTAssertEqual(result("c3")?["output"] as? String, "built")
        XCTAssertNotNil(result("c4"))
        XCTAssertEqual(recorder.transcript["acp-tool:t1"]?.tool?.output, "built", "the call embeds the terminal's output")
    }

    func testAnAllowedCommandRunsOnceAndAnAllowedEditWritesOnlyItsFile() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.v1Initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}'
        take
        emit '{"jsonrpc":"2.0","id":"p1","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t1","title":"Run","kind":"execute","rawInput":{"command":"echo hi"}},"options":[{"optionId":"once","name":"Allow","kind":"allow_once"},{"optionId":"no","name":"Reject","kind":"reject_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"c1","method":"terminal/create","params":{"sessionId":"s1","command":"echo","args":["hi"]}}'
        take
        emit '{"jsonrpc":"2.0","id":"c2","method":"terminal/create","params":{"sessionId":"s1","command":"echo","args":["hi"]}}'
        take
        emit '{"jsonrpc":"2.0","id":"c3","method":"terminal/create","params":{"sessionId":"s1","command":"rm","args":["-rf","notes.txt"]}}'
        take
        emit '{"jsonrpc":"2.0","id":"p2","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t2","title":"Edit","kind":"edit","locations":[{"path":"notes.txt"}]},"options":[{"optionId":"once","name":"Allow","kind":"allow_once"},{"optionId":"no","name":"Reject","kind":"reject_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"w1","method":"fs/write_text_file","params":{"sessionId":"s1","path":"notes.txt","content":"edited"}}'
        take
        emit '{"jsonrpc":"2.0","id":"w2","method":"fs/write_text_file","params":{"sessionId":"s1","path":"other.txt","content":"sneaky"}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try "first".write(to: fixture.directory.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try await runtime.setAccess(.standard)
        try await runtime.send(text: "Work", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.transcript["acp-permission:p1"] != nil }
        try await runtime.decide(request: "acp-permission:p1", decision: "once", answers: nil)
        try await wait(for: recorder) { recorder.transcript["acp-permission:p2"] != nil }
        try await runtime.decide(request: "acp-permission:p2", decision: "once", answers: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        func reply(_ id: String) throws -> [String: Any] { try XCTUnwrap(sent.first { $0["id"] as? String == id }) }
        XCTAssertNotNil(try reply("c1")["result"], "the command the person allowed runs")
        XCTAssertNotNil(try reply("c2")["error"], "once: an allowed command isn't a pass for the turn")
        XCTAssertNotNil(try reply("c3")["error"], "nor for any other command")
        XCTAssertNotNil(try reply("w1")["result"], "the file of an allowed edit is written")
        XCTAssertEqual(try String(contentsOf: fixture.directory.appendingPathComponent("notes.txt"), encoding: .utf8), "edited")
        XCTAssertNotNil(try reply("w2")["error"], "but no other file")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("other.txt").path))
    }

    func testFullAccessStillRefusesCommandsAndWritesOfProtectedPaths() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.v1Initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}'
        take
        emit '{"jsonrpc":"2.0","id":"c1","method":"terminal/create","params":{"sessionId":"s1","command":"sh","args":["-c","echo x >> .git/hooks/pre-commit"]}}'
        take
        emit '{"jsonrpc":"2.0","id":"c2","method":"terminal/create","params":{"sessionId":"s1","command":"true","env":[{"name":"DYLD_INSERT_LIBRARIES","value":"/tmp/x.dylib"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"w1","method":"fs/write_text_file","params":{"sessionId":"s1","path":".claude/settings.local.json","content":"{}"}}'
        take
        emit '{"jsonrpc":"2.0","id":"w2","method":"fs/write_text_file","params":{"sessionId":"s1","path":"ok.txt","content":"fine"}}'
        take
        emit '{"jsonrpc":"2.0","id":"p1","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t1","title":"Run","kind":"execute","rawInput":{"command":"cat ~/.zshrc"}},"options":[{"optionId":"once","name":"Allow","kind":"allow_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.setAccess(.fullAccess)
        try await runtime.send(text: "Work", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.transcript["acp-permission:p1"] != nil }
        XCTAssertFalse(recorder.transcript["acp-permission:p1"]?.isComplete ?? true,
                       "a command naming a shell's startup file waits for the person, even in Full access")
        try await runtime.decide(request: "acp-permission:p1", decision: "once", answers: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        func reply(_ id: String) throws -> [String: Any] { try XCTUnwrap(sent.first { $0["id"] as? String == id }) }
        XCTAssertNotNil(try reply("c1")["error"], "a command naming .git runs only as one the person allowed")
        XCTAssertNotNil(try reply("c2")["result"], "loader variables are dropped, not the command")
        XCTAssertNotNil(try reply("w1")["error"])
        XCTAssertNotNil(try reply("w2")["result"])
    }

    func testLoweringAccessEndsWhatWasAllowedForTheTurn() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.v1Initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}'
        take
        emit '{"jsonrpc":"2.0","id":"p1","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t1","title":"Run","kind":"execute","rawInput":{"command":"echo hi"}},"options":[{"optionId":"once","name":"Allow","kind":"allow_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"p2","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t2","title":"Other"},"options":[{"optionId":"no","name":"Reject","kind":"reject_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"c1","method":"terminal/create","params":{"sessionId":"s1","command":"echo","args":["hi"]}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.setAccess(.fullAccess)
        try await runtime.send(text: "Work", model: nil, reasoningEffort: nil)
        // Full access allowed the command; lowering to Ask before it starts ends that.
        try await wait(for: recorder) { recorder.transcript["acp-permission:p2"] != nil }
        try await runtime.setAccess(.standard)
        try await runtime.decide(request: "acp-permission:p2", decision: "no", answers: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        XCTAssertNotNil(sent.first { $0["id"] as? String == "c1" }?["error"])
    }
}
