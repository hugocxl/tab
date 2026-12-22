import Foundation
import SQLite3
import TabCore
import TabProtocol
import XCTest
@testable import TabServer

// MARK: - Pi RPC

final class PiRpcTests: XCTestCase {
    func testFramerSplitsOnLineFeedOnlyAndDropsCarriageReturns() {
        var framer = PiRpc.Framer()
        XCTAssertEqual(framer.append(Data("{\"a\":1}\r\n{\"b\":".utf8)), [Data("{\"a\":1}".utf8)])
        // U+2028 inside a string is part of the record, not a line end.
        let separator = "{\"b\":\"x\u{2028}y\"}"
        XCTAssertEqual(framer.append(Data("\"x\u{2028}y\"}\n".utf8)), [Data(separator.utf8)])
        XCTAssertEqual(PiRpc.record(Data(separator.utf8))?["b"] as? String, "x\u{2028}y")
        XCTAssertEqual(framer.append(Data("{\"c\":3}".utf8)), [])
        XCTAssertEqual(framer.finish(), [Data("{\"c\":3}".utf8)])
    }

    func testFramerDropsAnOversizedRecordWholeAndKeepsTheNext() {
        var framer = PiRpc.Framer(limit: 8)
        XCTAssertEqual(framer.append(Data("0123456789".utf8)), [])
        XCTAssertEqual(framer.append(Data("abc\n{\"k\":1}\n".utf8)), [Data("{\"k\":1}".utf8)])
    }

    func testRecordsAndRequestIDs() throws {
        XCTAssertNil(PiRpc.record(Data("not json".utf8)))
        XCTAssertNil(PiRpc.record(Data("[1,2]".utf8)))
        XCTAssertEqual(PiRpc.requestID(7), "tab-7")
        let line = try PiRpc.line(["type": "get_state", "id": "tab-0"])
        XCTAssertEqual(line.last, 10)
        XCTAssertEqual(PiRpc.record(line)?["type"] as? String, "get_state")
        XCTAssertEqual(PiRpc.errorText(["error": String(repeating: "x", count: 300)]).count, 201)
    }

    func testModelSlugsResolveThroughReportedPairsBeforeTheFirstSlash() {
        let reported: [[String: Any]] = [["provider": "openrouter", "id": "anthropic/claude"], ["provider": "my/proxy", "id": "m"]]
        XCTAssertEqual(PiRpc.resolveModel("openrouter/anthropic/claude", reported: reported)?.modelId, "anthropic/claude")
        XCTAssertEqual(PiRpc.resolveModel("my/proxy/m", reported: reported)?.provider, "my/proxy")
        XCTAssertEqual(PiRpc.resolveModel("anthropic/sonnet", reported: [])?.provider, "anthropic")
        XCTAssertNil(PiRpc.resolveModel("no-slash", reported: []))
        XCTAssertNil(PiRpc.resolveModel("/leading", reported: []))
        XCTAssertNil(PiRpc.resolveModel("trailing/", reported: []))
    }

    func testModelsCarryThinkingLevelsAndTheActiveModelFirst() throws {
        let data: [String: Any] = ["models": [
            ["provider": "openai", "id": "gpt", "name": "GPT", "reasoning": false],
            ["provider": "anthropic", "id": "sonnet", "name": "Sonnet", "reasoning": true,
             "thinkingLevelMap": ["xhigh": "max-budget", "minimal": NSNull()]],
            ["provider": "anthropic", "id": "sonnet", "name": "Duplicate"],
        ]]
        let state: [String: Any] = ["model": ["provider": "anthropic", "id": "sonnet"], "thinkingLevel": "high"]
        let models = try XCTUnwrap(PiRpc.models(data, state: state))
        XCTAssertEqual(models.map(\.id), ["anthropic/sonnet", "openai/gpt"])
        XCTAssertTrue(models[0].isDefault)
        XCTAssertEqual(models[0].reasoningEfforts.map(\.rawValue), ["off", "low", "medium", "high", "xhigh"])
        XCTAssertEqual(models[0].defaultReasoningEffort?.rawValue, "high")
        XCTAssertEqual(models[1].reasoningEfforts, [])
        XCTAssertNil(PiRpc.models(["models": [["provider": "", "id": "x"]]]), "an unnamed model makes the list malformed")
        XCTAssertNil(PiRpc.models(["nothing": true]))
    }

    func testCommandsPutCompactFirstAndKeepSkillNames() {
        let commands = PiRpc.commands(["commands": [
            ["name": "review", "description": "Review changes"],
            ["name": "skill:docs", "source": "skill", "description": "Write docs"],
            ["name": "compact", "description": "Pi's own"],
            ["name": ""],
        ]])
        XCTAssertEqual(commands.map(\.name), ["compact", "review", "docs"])
        XCTAssertEqual(commands.last?.isSkill, true)
        XCTAssertEqual(PiRpc.commands(nil).map(\.name), ["compact"])
        XCTAssertEqual(PiRpc.compact("/compact") as NSDictionary?, ["type": "compact"])
        XCTAssertEqual(PiRpc.compact("  /compact keep the API notes ") as NSDictionary?,
                       ["type": "compact", "customInstructions": "keep the API notes"])
        XCTAssertNil(PiRpc.compact("/compacting"))
        XCTAssertNil(PiRpc.compact("compact"))
    }

    func testAuthCheckReadsReasonsWithoutCredentials() {
        XCTAssertEqual(PiRpc.auth(Data(#"{"reason":"credentials_not_configured"}"#.utf8), succeeded: false), .signedOut)
        XCTAssertEqual(PiRpc.auth(Data(#"{"configured":true}"#.utf8), succeeded: true), .signedIn)
        XCTAssertEqual(PiRpc.auth(Data(#"{"ok":false}"#.utf8), succeeded: true), .signedOut)
        XCTAssertEqual(PiRpc.auth(Data(#"{"provider":"anthropic"}"#.utf8), succeeded: true), .signedIn)
        XCTAssertEqual(PiRpc.auth(Data("Usage: pi auth".utf8), succeeded: false), .unknown)
    }

    func testDefaultProviderComesFromSettings() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tab-pi-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        XCTAssertNil(PiRpc.defaultProvider(home: home.path))
        try Data(#"{"defaultProvider":"openrouter"}"#.utf8).write(to: home.appendingPathComponent("settings.json"))
        XCTAssertEqual(PiRpc.defaultProvider(home: home.path), "openrouter")
    }

    func testLaunchArgumentsDropWhatTabSetsAndAddTheExtensionLast() {
        let own = ["--mode", "json", "--provider", "openrouter", "--session=/x", "--no-session", "--approve"]
        XCTAssertEqual(PiRpc.userArguments(own), ["--provider", "openrouter", "--approve"])
        XCTAssertEqual(PiRpc.sessionArguments(provider: own, session: "/s.jsonl", extensionPath: "/e.ts"),
                       ["--mode", "rpc", "--session", "/s.jsonl", "--provider", "openrouter", "--approve", "--extension", "/e.ts"])
        XCTAssertEqual(PiRpc.sessionArguments(provider: [], session: "/s", extensionPath: "/e.ts", ephemeral: true, disableTools: true),
                       ["--mode", "rpc", "--no-session", "--no-extensions", "--no-tools"])
        XCTAssertEqual(PiRpc.sessionArguments(provider: [], session: nil, extensionPath: nil, noApprove: true),
                       ["--mode", "rpc", "--no-approve"])
    }

    func testAsyncSubagentWidgetLines() {
        let line = PiRpc.asyncPrefix + #"{"runs":[{"id":"r1","state":"running","agent":"scout","task":"Map the repo"},{"id":"r2","state":"complete"}]}"#
        let agents = PiRpc.asyncSubagents([line, "unrelated"])
        XCTAssertEqual(agents.map(\.id), ["pi-async:r1", "pi-async:r2"])
        XCTAssertEqual(agents.map(\.status), [.running, .completed])
        XCTAssertEqual(agents.first?.description, "Map the repo")
        XCTAssertTrue(agents.allSatisfy { $0.background && $0.provider == .pi })
    }

    func testSpecIsAppendOnlyAndOffByDefault() {
        let spec = AgentChatProvider.pi.spec
        XCTAssertEqual(AgentChatProvider(rawValue: "pi"), .pi)
        XCTAssertEqual(spec.name, "Pi")
        XCTAssertEqual(spec.wire, .piRpc)
        XCTAssertEqual(spec.executable, "pi")
        XCTAssertEqual(spec.sessionArguments, ["--mode", "rpc"])
        XCTAssertEqual(spec.npmPackage, "@earendil-works/pi-coding-agent")
        XCTAssertEqual(spec.selfUpdateArguments, ["update", "--self"])
        XCTAssertFalse(spec.enabledByDefault)
        XCTAssertEqual(AgentChatProvider.pi.activityProvider, .pi)
        XCTAssertTrue(AgentChatProvider.builtIn.contains(.pi))
        // An older client reading a newer server's kinds leaves Pi out rather than failing.
        XCTAssertNil(AgentChatProvider(rawValue: "pi-next"))
    }

    func testToolPresentation() {
        XCTAssertEqual(PiAgentRuntime.toolTitle("bash", ["command": "ls -la"]), "Ran ls -la")
        XCTAssertEqual(PiAgentRuntime.toolTitle("edit", ["path": "a.swift"]), "Edited a.swift")
        XCTAssertEqual(PiAgentRuntime.category("grep"), .search)
        XCTAssertEqual(PiAgentRuntime.contentText([["type": "text", "text": "a"], ["type": "image"], ["type": "text", "text": "b"]]), "a\nb")
        XCTAssertEqual(PiAgentRuntime.safeError("401 {\"error\":\"key sk-123 is invalid\"}"), "The model provider returned HTTP 401.")
        XCTAssertEqual(PiAgentRuntime.lastEntryID(["entries": [["id": "e1"], ["id": "e2"]]]), "e2")
    }
}

// MARK: - Pi extension

final class PiExtensionTests: XCTestCase {
    func testExtensionIsWrittenOnceAndAtomicallyUnderAVersionedName() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tab-pi-ext-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try PiExtensionSource.install(in: directory)
        XCTAssertTrue(url.lastPathComponent.hasPrefix("tab-pi-extension-"))
        XCTAssertEqual(url.pathExtension, "ts")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), PiExtensionSource.source)
        let written = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        XCTAssertEqual(try PiExtensionSource.install(in: directory), url)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date, written)
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [url.lastPathComponent],
                       "no temporary file is left beside it")
    }

    func testExtensionGatesToolsExpandsSkillsAndFixesRequests() {
        let source = PiExtensionSource.source
        for needle in ["pi.on(\"tool_call\"", "ctx.ui.confirm", "TAB_PI_ACCESS_MODE", "\"fullAccess\"", "NodeFSP.realpath",
                       "nlink > 1", "editsProtectedPath", "commandNamesProtectedPath", "\".mcp.json\"", "\".git\"", "pi.on(\"input\"", "stripFrontmatter", "image/png", "image/webp", "\"openrouter\"",
                       "32768", "max_completion_tokens", "isProjectTrusted", "block: true"] {
            XCTAssertTrue(source.contains(needle), "the extension lacks \(needle)")
        }
    }

    func testAccessModes() {
        XCTAssertEqual(PiExtensionSource.accessMode(.ask), "ask")
        XCTAssertEqual(PiExtensionSource.accessMode(.standard), "auto")
        XCTAssertEqual(PiExtensionSource.accessMode(.fullAccess), "fullAccess")
    }
}

// MARK: - Pi runtime against a scripted Pi

final class PiAgentRuntimeTests: XCTestCase {
    private var fixture: AgentRuntimeFixture?

    override func tearDown() {
        fixture?.remove()
        fixture = nil
        super.tearDown()
    }

    private func runtime(_ body: String, recorder: AgentRuntimeRecorder, resume: String? = nil) throws -> (PiAgentRuntime, AgentRuntimeFixture) {
        let fixture = try AgentRuntimeFixture(body)
        self.fixture = fixture
        let launch = AgentProcess.Launch(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [fixture.script.path, fixture.log.path],
                                         environment: AgentProcess.environment())
        let runtime = PiAgentRuntime(directory: fixture.directory.path, resumeSession: resume, launch: launch, requestTimeout: 5,
                                     extensionDirectory: fixture.directory.appendingPathComponent("ext"),
                                     onEvent: { recorder.receive($0) })
        return (runtime, fixture)
    }

    private func wait(_ recorder: AgentRuntimeRecorder, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out; statuses \(recorder.statuses), failures \(recorder.failures)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static let state = #"emit '{"type":"response","id":"tab-0","command":"get_state","success":true,"data":{"sessionFile":"/tmp/pi-s1.jsonl","model":{"provider":"anthropic","id":"sonnet","contextWindow":200000},"thinkingLevel":"medium"}}'"#
    private static let commands = #"emit '{"type":"response","id":"tab-1","command":"get_commands","success":true,"data":{"commands":[{"name":"review","description":"Review"},{"name":"skill:docs","source":"skill","description":"Docs"}]}}'"#
    private static let models = #"{"type":"response","id":"ID","success":true,"data":{"models":[{"provider":"anthropic","id":"sonnet","name":"Sonnet","reasoning":true},{"provider":"openrouter","id":"x/y","name":"XY"}]}}"#

    func testATurnSelectsTheModelInPlaceStreamsAndEnds() async throws {
        let recorder = AgentRuntimeRecorder()
        let models2 = Self.models.replacingOccurrences(of: "ID", with: "tab-2")
        let models3 = Self.models.replacingOccurrences(of: "ID", with: "tab-3")
        let (runtime, fixture) = try runtime(#"""
        take
        \#(Self.state)
        take
        \#(Self.commands)
        take
        emit '\#(models2)'
        take
        emit '\#(models3)'
        take
        emit '{"type":"response","id":"tab-4","command":"set_model","success":true,"data":{"provider":"openrouter","id":"x/y","contextWindow":100000}}'
        take
        emit '{"type":"response","id":"tab-5","command":"set_thinking_level","success":true}'
        take
        emit '{"type":"response","id":"tab-6","command":"prompt","success":true}'
        emit '{"type":"agent_start"}'
        emit '{"type":"message_start","message":{"role":"assistant"}}'
        emit '{"type":"message_update","assistantMessageEvent":{"type":"thinking_delta","contentIndex":0,"delta":"Looking."}}'
        emit '{"type":"message_update","assistantMessageEvent":{"type":"thinking_end","contentIndex":0,"content":"Looking around."}}'
        emit '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":1,"delta":"It is "}}'
        emit '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","contentIndex":1,"delta":"pineapple."}}'
        emit '{"type":"tool_execution_start","toolCallId":"c1","toolName":"read","args":{"path":"notes.txt"}}'
        emit '{"type":"tool_execution_end","toolCallId":"c1","toolName":"read","result":{"content":[{"type":"text","text":"pineapple"}]},"isError":false}'
        emit '{"type":"message_end","message":{"role":"assistant","provider":"openrouter","model":"x/y","stopReason":"stop","usage":{"input":100,"cacheRead":20,"output":7,"totalTokens":127,"cost":{"total":0.01}}}}'
        emit '{"type":"agent_end"}'
        take
        emit '{"type":"response","id":"tab-7","command":"get_entries","success":true,"data":{"entries":[{"id":"e1"},{"id":"e2"}]}}'
        take
        emit '{"type":"response","id":"tab-8","command":"fork","success":true,"data":{}}'
        take
        emit '{"type":"response","id":"tab-9","command":"get_state","success":true,"data":{"sessionFile":"/tmp/pi-s2.jsonl"}}'
        hold
        """#, recorder: recorder)
        runtime.prepare(AgentLaunch(instructions: "You run in Tab."))
        try await runtime.send(text: "What is the word?", model: "openrouter/x/y", reasoningEffort: .high)
        try await wait(recorder) { recorder.statuses.last == .idle && recorder.messages == ["e2"] }

        XCTAssertTrue(recorder.failures.isEmpty, "\(recorder.failures)")
        XCTAssertEqual(recorder.sessions, ["/tmp/pi-s1.jsonl"])
        XCTAssertEqual(recorder.resolvedModels, ["openrouter/x/y"])
        let sent = try fixture.messages()
        XCTAssertEqual(sent.map { $0["type"] as? String },
                       ["get_state", "get_commands", "get_available_models", "get_available_models", "set_model",
                        "set_thinking_level", "prompt", "get_entries"])
        XCTAssertEqual(sent.map { $0["id"] as? String }, (0 ..< 8).map { "tab-\($0)" })
        XCTAssertEqual(sent[4]["provider"] as? String, "openrouter")
        XCTAssertEqual(sent[4]["modelId"] as? String, "x/y")
        XCTAssertEqual(sent[5]["level"] as? String, "high")
        let prompt = try XCTUnwrap(sent[6]["message"] as? String)
        XCTAssertTrue(prompt.hasPrefix("<system-reminder>\nYou run in Tab."))
        XCTAssertTrue(prompt.hasSuffix("What is the word?"))

        let transcript = recorder.transcript
        XCTAssertEqual(transcript["pi:1:1:1"]?.text, "It is pineapple.")
        XCTAssertEqual(transcript["pi:1:1:1"]?.isComplete, true)
        XCTAssertEqual(transcript["pi:1:1:0"]?.detail, "Looking around.")
        XCTAssertEqual(transcript["pi:1:1:0"]?.workContext?.itemType, "reasoning")
        XCTAssertEqual(transcript["pi-tool:c1"]?.tool?.status, .completed)
        XCTAssertEqual(transcript["pi-tool:c1"]?.tool?.output, "pineapple")
        XCTAssertEqual(recorder.contextUsage.last, AgentContextUsage(usedTokens: 127, contextWindow: 100000))
        let usage = recorder.snapshot.compactMap { if case .turnUsage(let usage) = $0 { return usage }; return nil }
        XCTAssertEqual(usage.first?.inputTokens, 120)
        XCTAssertEqual(usage.first?.outputTokens, 7)
        XCTAssertEqual(usage.first?.model, "openrouter/x/y")
        let commands = recorder.snapshot.compactMap { if case .commandDescriptors(let list) = $0 { return list }; return nil }
        XCTAssertEqual(commands.first?.map(\.name), ["compact", "review", "docs"])
        let arguments = try fixture.launches().first ?? ""
        XCTAssertTrue(arguments.contains("--mode\nrpc\n"), arguments)
        XCTAssertTrue(arguments.contains("--extension\n"), arguments)

        // Rolling back forks the session before the entry and goes on in the fork.
        try await runtime.rollback(beforeEntry: "e1")
        XCTAssertEqual(recorder.sessions, ["/tmp/pi-s1.jsonl", "/tmp/pi-s2.jsonl"])
        let fork = try fixture.messages()[8]
        XCTAssertEqual(fork["type"] as? String, "fork")
        XCTAssertEqual(fork["entryId"] as? String, "e1")
        runtime.stopAndWait(timeout: 2)
    }

    func testApprovalsQuestionsAndSteeringDuringATurn() async throws {
        let recorder = AgentRuntimeRecorder()
        let models = Self.models.replacingOccurrences(of: "ID", with: "tab-2")
        let (runtime, fixture) = try runtime(#"""
        take
        \#(Self.state)
        take
        \#(Self.commands)
        take
        emit '\#(models)'
        take
        emit '{"type":"response","id":"tab-3","command":"prompt","success":true}'
        emit '{"type":"agent_start"}'
        emit '{"type":"extension_ui_request","id":"ui-1","method":"confirm","title":"Allow bash?","message":"{\"command\":\"ls\"}"}'
        take
        emit '{"type":"extension_ui_request","id":"ui-2","method":"select","title":"Which file?","options":["a.txt","b.txt"]}'
        take
        take
        emit '{"type":"response","id":"tab-4","command":"prompt","success":true}'
        emit '{"type":"agent_end"}'
        emit '{"type":"message_start","message":{"role":"user"}}'
        emit '{"type":"agent_end"}'
        take
        emit '{"type":"response","id":"tab-5","command":"get_entries","success":true,"data":{"entries":[]}}'
        hold
        """#, recorder: recorder)
        try await runtime.send(text: "List files", model: nil, reasoningEffort: nil)
        try await wait(recorder) { recorder.transcript["pi-request:ui-1"] != nil }
        let approval = try XCTUnwrap(recorder.transcript["pi-request:ui-1"])
        XCTAssertEqual(approval.kind, .approval)
        XCTAssertEqual(approval.approval?.kind, "command")
        XCTAssertEqual(approval.approval?.decisions.map(\.kind), [.allowOnce, .allowForSession, .decline])
        XCTAssertEqual(recorder.statuses.last, .waiting)
        try await runtime.decide(request: "pi-request:ui-1", decision: "session", answers: nil)

        try await wait(recorder) { recorder.transcript["pi-request:ui-2"] != nil }
        XCTAssertEqual(recorder.transcript["pi-request:ui-2"]?.questionnaire?.questions.first?.options.map(\.label), ["a.txt", "b.txt"])
        try await runtime.answer(request: "pi-request:ui-2", answers: ["answer": ["b.txt"]], cancelled: false)
        do {
            try await runtime.answer(request: "pi-request:ui-2", answers: ["answer": ["a.txt"]], cancelled: false)
            XCTFail("a request is answered once")
        } catch {}
        try await runtime.steer(text: "Only Swift files", attachments: [])
        // The first agent_end comes before Pi read the steer, so the turn goes on until the next.
        try await wait(recorder) { recorder.statuses.last == .idle }

        let sent = try fixture.messages()
        XCTAssertEqual(sent.map { $0["type"] as? String },
                       ["get_state", "get_commands", "get_available_models", "prompt", "extension_ui_response",
                        "extension_ui_response", "prompt", "get_entries"])
        XCTAssertEqual(sent[4]["id"] as? String, "ui-1")
        XCTAssertEqual(sent[4]["confirmed"] as? Bool, true)
        XCTAssertEqual(sent[5]["value"] as? String, "b.txt")
        XCTAssertEqual(sent[6]["streamingBehavior"] as? String, "steer")
        XCTAssertEqual(sent[6]["message"] as? String, "Only Swift files")
        XCTAssertEqual(recorder.statuses.filter { $0 == .idle }.count, 1, "the turn ended once")
        runtime.stopAndWait(timeout: 2)
    }

    func testInterruptAbortsAndAPromptFailureFailsOnlyTheTurn() async throws {
        let recorder = AgentRuntimeRecorder()
        let models = Self.models.replacingOccurrences(of: "ID", with: "tab-2")
        let (runtime, fixture) = try runtime(#"""
        take
        \#(Self.state)
        take
        \#(Self.commands)
        take
        emit '\#(models)'
        take
        emit '{"type":"response","id":"tab-3","command":"prompt","success":true}'
        emit '{"type":"agent_start"}'
        take
        emit '{"type":"response","id":"tab-4","command":"abort","success":true}'
        emit '{"type":"agent_end"}'
        take
        emit '{"type":"response","id":"tab-5","command":"get_entries","success":true,"data":{"entries":[]}}'
        take
        emit '{"type":"response","id":"tab-6","command":"prompt","success":false,"error":"No API key for anthropic"}'
        take
        emit '{"type":"response","id":"tab-7","command":"get_entries","success":true,"data":{"entries":[]}}'
        hold
        """#, recorder: recorder)
        try await runtime.send(text: "Go", model: nil, reasoningEffort: nil)
        try await wait(recorder) { recorder.snapshot.contains { if case .status(.working) = $0 { return true }; return false } }
        try await Task.sleep(for: .milliseconds(100))
        try await runtime.interrupt()
        try await wait(recorder) { recorder.statuses.last == .idle }
        XCTAssertTrue(recorder.turnFailures.isEmpty, "a stop isn't a failure")

        try await runtime.send(text: "Again", model: nil, reasoningEffort: nil)
        try await wait(recorder) { recorder.turnFailures.count == 1 && recorder.statuses.last == .idle }
        XCTAssertEqual(recorder.turnFailures.first?.message, "No API key for anthropic")
        XCTAssertTrue(recorder.runtimeFailures.isEmpty, "Pi keeps running")
        XCTAssertEqual(try fixture.messages().map { $0["type"] as? String },
                       ["get_state", "get_commands", "get_available_models", "prompt", "abort", "get_entries", "prompt", "get_entries"])
        runtime.stopAndWait(timeout: 2)
    }

    func testStoppingSignalsPiWithItsInputStillOpen() throws {
        let fixture = try AgentRuntimeFixture(#"""
        trap 'printf term > "$log.signal"; exit 0' TERM
        emit '{"type":"ready"}'
        while IFS= read -r line; do :; done
        printf eof > "$log.signal"
        """#)
        self.fixture = fixture
        let ready = expectation(description: "ready")
        let process = try AgentProcess(launch: .init(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [fixture.script.path, fixture.log.path],
                                                     environment: AgentProcess.environment()),
                                       directory: fixture.directory.path, onLine: { _ in ready.fulfill() }, onExit: { _, _ in })
        wait(for: [ready], timeout: 10)
        process.stop(keepingInput: true)
        process.waitForExit(grace: 5)
        XCTAssertEqual(try String(contentsOfFile: fixture.log.path + ".signal", encoding: .utf8), "term",
                       "Pi got the signal before end of input, so its cleanup ran")
    }

    func testDiscoveryRetriesWithoutProjectTrustWhenPiExitsAtStart() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        case "$*" in *--no-approve*) ;; *) exit 1 ;; esac
        take
        emit '{"type":"response","id":"tab-0","success":true,"data":{"model":{"provider":"anthropic","id":"sonnet"},"thinkingLevel":"low"}}'
        take
        emit '{"type":"response","id":"tab-1","success":true,"data":{"models":[{"provider":"anthropic","id":"sonnet","name":"Sonnet","reasoning":true}]}}'
        take
        emit '{"type":"response","id":"tab-2","success":true,"data":{"commands":[{"name":"review"}]}}'
        hold
        """#)
        self.fixture = fixture
        let launch = AgentProcess.Launch(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [fixture.script.path, fixture.log.path],
                                         environment: AgentProcess.environment())
        let discovered = await PiDiscovery.discover(launch: launch, directory: fixture.directory.path, timeout: 10)
        let inventory = try XCTUnwrap(discovered)
        XCTAssertEqual(inventory.models.map(\.id), ["anthropic/sonnet"])
        XCTAssertEqual(inventory.models.first?.defaultReasoningEffort?.rawValue, "low")
        XCTAssertEqual(inventory.activeModel, "anthropic/sonnet")
        XCTAssertEqual(inventory.commands.map(\.name), ["compact", "review"])
        XCTAssertEqual(try fixture.launches().count, 2)
    }

    func testToolCallStreamingUnstreamedMessageEndAndProviderTurnOrder() async throws {
        let recorder = AgentRuntimeRecorder()
        let models = Self.models.replacingOccurrences(of: "ID", with: "tab-2")
        let (runtime, _) = try runtime(#"""
        take
        \#(Self.state)
        take
        \#(Self.commands)
        take
        emit '\#(models)'
        take
        emit '{"type":"response","id":"tab-3","command":"prompt","success":true}'
        emit '{"type":"agent_start"}'
        emit '{"type":"message_start","message":{"role":"assistant"}}'
        emit '{"type":"message_update","assistantMessageEvent":{"type":"toolcall_start","contentIndex":0,"partial":{"content":[{"type":"toolCall","id":"tc1","name":"bash","arguments":{"command":"echo hi"}}]}}}'
        emit '{"type":"message_update","assistantMessageEvent":{"type":"toolcall_end","contentIndex":0,"toolCall":{"type":"toolCall","id":"tc1","name":"bash","arguments":{"command":"echo hi"}}}}'
        emit '{"type":"tool_execution_start","toolCallId":"tc1","toolName":"bash","args":{"command":"echo hi"}}'
        emit '{"type":"tool_execution_end","toolCallId":"tc1","toolName":"bash","result":{"content":[{"type":"text","text":"hi"}]},"isError":false}'
        emit '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"Non-streamed answer"}],"stopReason":"stop"}}'
        emit '{"type":"agent_end"}'
        take
        emit '{"type":"response","id":"tab-4","command":"get_entries","success":true,"data":{"entries":[]}}'
        emit '{"type":"agent_start"}'
        emit '{"type":"message_start","message":{"role":"assistant"}}'
        emit '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"Follow-up"}],"stopReason":"stop"}}'
        emit '{"type":"agent_end"}'
        take
        emit '{"type":"response","id":"tab-5","command":"get_entries","success":true,"data":{"entries":[]}}'
        hold
        """#, recorder: recorder)
        try await runtime.send(text: "Run", model: nil, reasoningEffort: nil)
        try await wait(recorder) { recorder.statuses.filter { $0 == .idle }.count >= 2 }

        XCTAssertEqual(recorder.transcript["pi-tool:tc1"]?.tool?.output, "hi")
        XCTAssertTrue(recorder.transcript.values.contains { $0.kind == .assistant && $0.text == "Non-streamed answer" })
        XCTAssertTrue(recorder.transcript.values.contains { $0.kind == .assistant && $0.text == "Follow-up" })
        let events = recorder.snapshot
        let providerTurnIndex = try XCTUnwrap(events.firstIndex { if case .providerTurn = $0 { return true }; return false })
        let workingAfterFirstIdle = try XCTUnwrap(events[providerTurnIndex...].firstIndex { if case .status(.working) = $0 { return true }; return false })
        XCTAssertLessThan(providerTurnIndex, workingAfterFirstIdle, ".providerTurn must precede .status(.working)")
        runtime.stopAndWait(timeout: 2)
    }
}

// MARK: - Model manifest

extension PiAgentRuntimeTests {
    func testProtectedPathsOfferNoStandingAllowInAskAndFullAccessAllowsEverything() async throws {
        let recorder = AgentRuntimeRecorder()
        let models = Self.models.replacingOccurrences(of: "ID", with: "tab-2")
        let (runtime, fixture) = try runtime(#"""
        take
        \#(Self.state)
        take
        \#(Self.commands)
        take
        emit '\#(models)'
        take
        emit '{"type":"response","id":"tab-3","command":"prompt","success":true}'
        emit '{"type":"agent_start"}'
        emit '{"type":"extension_ui_request","id":"ui-1","method":"confirm","title":"Allow bash?","message":"{\"command\":\"echo x >> .git/hooks/pre-commit\"}"}'
        take
        emit '{"type":"extension_ui_request","id":"ui-2","method":"confirm","title":"Allow bash?","message":"{\"command\":\"echo x >> .git/hooks/pre-commit\"}"}'
        take
        emit '{"type":"agent_end"}'
        take
        emit '{"type":"response","id":"tab-4","command":"get_entries","success":true,"data":{"entries":[]}}'
        hold
        """#, recorder: recorder)
        try await runtime.setAccess(.standard)
        try await runtime.send(text: "Work", model: nil, reasoningEffort: nil)
        try await wait(recorder) { recorder.transcript["pi-request:ui-1"] != nil }
        let card = try XCTUnwrap(recorder.transcript["pi-request:ui-1"])
        XCTAssertEqual(card.approval?.decisions.map(\.kind), [.allowOnce, .decline], "short of Full access, a protected path is allowed once at most")
        do {
            try await runtime.decide(request: "pi-request:ui-1", decision: "session", answers: nil)
            XCTFail("no standing allow for a protected path")
        } catch {}
        try await runtime.setAccess(.fullAccess)
        try await wait(recorder) { recorder.statuses.last == .idle }
        XCTAssertNil(recorder.transcript["pi-request:ui-2"], "Full access answers even protected-path confirms itself")
        let sent = try fixture.messages()
        XCTAssertEqual(sent.first { $0["id"] as? String == "ui-1" }?["confirmed"] as? Bool, true)
        XCTAssertEqual(sent.first { $0["id"] as? String == "ui-2" }?["confirmed"] as? Bool, true)
        runtime.stopAndWait(timeout: 2)
    }
}

final class AgentModelManifestTests: XCTestCase {
    private func manifest(updatedAt: String?, piRanges: String, extra: String = "") -> Data {
        let date = updatedAt.map { "\"updatedAt\": \"\($0)\"," } ?? ""
        return Data("""
        { "version": 1, \(date)
          "compatibility": [ { "provider": "pi", "ranges": \(piRanges) } ],
          "providers": { "pi": { "defaultContextWindow": 64000, "models": [
            { "slug": "anthropic/sonnet", "name": "Sonnet", "status": "current", "releasedAt": "2026-12-05", "contextWindow": 200000 },
            { "slug": "openai/old", "name": "Old", "aliases": ["old"], "status": "legacy" } \(extra) ] } } }
        """.utf8)
    }

    private let fixed = Date(timeIntervalSince1970: 1_796_947_200) // 2026-12-11

    func testRangesAndTiers() throws {
        XCTAssertEqual(AgentVersionRange(">=1.2.0 <2.0.0")?.contains("1.5.3"), true)
        XCTAssertEqual(AgentVersionRange(">=1.2.0 <2.0.0")?.contains("2.0.0"), false)
        XCTAssertEqual(AgentVersionRange("<1.0.0 || >=3.0.0")?.contains("3.1.0"), true)
        XCTAssertEqual(AgentVersionRange("1.2.3")?.contains("1.2.3"), true)
        XCTAssertNil(AgentVersionRange(">=banana"))

        let bundled = AgentModelManifest(cacheURL: nil, fetch: nil)
        XCTAssertEqual(bundled.tier(.pi, version: "0.84.2"), .broken)
        XCTAssertEqual(bundled.tier(.pi, version: "0.84.3"), .supported)
        XCTAssertEqual(bundled.tier(.claude, version: "2.1.300"), .supported)
        XCTAssertEqual(bundled.tier(.claude, version: "2.1.200"), .graceful)
        XCTAssertEqual(bundled.tier(.claude, version: "2.1.100"), .unsupported)
        XCTAssertEqual(bundled.tier(.acp, version: "1.0.0"), .unknown)
        XCTAssertEqual(bundled.tier(.pi, version: nil), .unknown)
        XCTAssertEqual([AgentCompatibilityTier.graceful, .broken, .supported, .unsupported].sorted(), [.supported, .graceful, .unsupported, .broken])
    }

    func testBrokenInstallRefusesToLaunchAndBrokenLatestRefusesTheUpdate() throws {
        let data = manifest(updatedAt: "2026-12-09T00:00:00Z", piRanges: """
            [ { "range": ">=2.0.0 <2.0.2", "status": "broken" }, { "range": ">=1.0.0", "status": "supported" },
              { "range": ">=0.90.0 <1.0.0", "status": "graceful" }, { "range": "<0.90.0", "status": "broken" } ]
            """)
        let manifest = AgentModelManifest(bundled: try AgentModelManifestData.decode(data), cacheURL: nil, fetch: nil)
        let broken = manifest.assess(.pi, installed: "0.85.0", latest: "1.4.0")
        XCTAssertEqual(broken.installed, .broken)
        XCTAssertNotNil(broken.launchRefusal)
        XCTAssertNil(broken.updateRefusal)
        let badLatest = manifest.assess(.pi, installed: "1.9.0", latest: "2.0.1")
        XCTAssertNil(badLatest.launchRefusal)
        XCTAssertEqual(badLatest.latest, .broken)
        XCTAssertEqual(badLatest.updateRefusal, "Pi 2.0.1 is known not to work with Tab, so Tab won't update to it. Wait for a later release.")
        XCTAssertEqual(manifest.assess(.pi, installed: "0.95.0", latest: nil).installed, .graceful)
        XCTAssertNotNil(manifest.assess(.pi, installed: "0.95.0", latest: nil).note)
        XCTAssertNil(manifest.assess(.pi, installed: "1.2.0", latest: "1.3.0").note)

        // In the provider's status: unsupported, with no one-click update.
        var health = AgentProviderHealth(provider: "pi", installed: true, version: "1.9.0", checkedAt: fixed,
                                         versionAdvisory: .init(status: .behindLatest, latestVersion: "2.0.1", canUpdate: true))
        AgentProviderStore.applyManifest(&health, provider: .builtIn(.pi), manifest: manifest)
        XCTAssertEqual(health.versionAdvisory?.canUpdate, false)
        XCTAssertTrue(health.message?.contains("won't update") == true)
        var old = AgentProviderHealth(provider: "pi", installed: true, version: "0.5.0", checkedAt: fixed,
                                      versionAdvisory: .init(status: .current, canUpdate: true))
        AgentProviderStore.applyManifest(&old, provider: .builtIn(.pi), manifest: manifest)
        XCTAssertEqual(old.versionAdvisory?.status, .unsupported)
        XCTAssertEqual(old.derivedStatus, .error)
    }

    func testValidationRejectsBadManifests() {
        XCTAssertThrowsError(try AgentModelManifestData.decode(manifest(updatedAt: nil, piRanges: #"[{"range":">=x","status":"supported"}]"#)))
        XCTAssertThrowsError(try AgentModelManifestData.decode(manifest(updatedAt: nil, piRanges: #"[{"range":">=1.0.0","status":"supported"}]"#,
            extra: #", { "slug": "x", "name": "Dup", "aliases": ["old"], "status": "current" }"#)), "an alias is named twice")
        XCTAssertThrowsError(try AgentModelManifestData.decode(Data(#"{"version":2,"compatibility":[],"providers":{}}"#.utf8)))
        XCTAssertThrowsError(try AgentModelManifestData.decode(Data(#"{"version":1,"compatibility":[],"providers":{"pi":{"defaultModel":"nope","models":[]}}}"#.utf8)))
        XCTAssertNoThrow(try AgentModelManifestData.decode(Data(AgentModelManifest.bundledJSON.utf8)))
    }

    func testCacheAndRefreshNeverDowngradeAndBackOff() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tab-manifest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let cache = folder.appendingPathComponent("manifest.json")
        let bundled = try AgentModelManifestData.decode(manifest(updatedAt: "2026-12-01T00:00:00Z", piRanges: #"[{"range":">=1.0.0","status":"supported"}]"#))

        // A stale cache never replaces what this build ships.
        try manifest(updatedAt: "2026-11-01T00:00:00Z", piRanges: #"[{"range":">=0.0.0","status":"broken"}]"#).write(to: cache)
        XCTAssertEqual(AgentModelManifest(bundled: bundled, cacheURL: cache, fetch: nil).tier(.pi, version: "1.0.0"), .supported)
        try manifest(updatedAt: "2026-12-05T00:00:00Z", piRanges: #"[{"range":">=0.0.0","status":"graceful"}]"#).write(to: cache)
        XCTAssertEqual(AgentModelManifest(bundled: bundled, cacheURL: cache, fetch: nil).tier(.pi, version: "1.0.0"), .graceful)
        try FileManager.default.removeItem(at: cache)

        final class Remote: @unchecked Sendable {
            let lock = NSLock()
            var calls = 0
            var data: Data?
            var now = Date(timeIntervalSince1970: 1_796_947_200)
        }
        let remote = Remote()
        let manager = AgentModelManifest(bundled: bundled, cacheURL: cache, fetch: {
            try remote.lock.withLock {
                remote.calls += 1
                guard let data = remote.data else { throw URLError(.notConnectedToInternet) }
                return data
            }
        }, now: { remote.lock.withLock { remote.now } })

        // A failed fetch backs off for five minutes.
        let failed = await manager.refresh()
        XCTAssertFalse(failed)
        _ = await manager.refresh()
        XCTAssertEqual(remote.calls, 1)
        remote.lock.withLock {
            remote.now += AgentModelManifest.retryInterval
            remote.data = manifest(updatedAt: "2026-11-15T00:00:00Z", piRanges: #"[{"range":">=0.0.0","status":"broken"}]"#)
        }
        let older = await manager.refresh()
        XCTAssertFalse(older, "an older manifest is fetched but not used")
        XCTAssertEqual(manager.tier(.pi, version: "1.0.0"), .supported)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))

        // Fetched within the hour: not fetched again unless forced.
        remote.lock.withLock {
            remote.now += 60
            remote.data = manifest(updatedAt: "2026-12-08T00:00:00Z", piRanges: #"[{"range":">=0.0.0","status":"unsupported"}]"#)
        }
        let early = await manager.refresh()
        XCTAssertFalse(early)
        XCTAssertEqual(remote.calls, 2)
        let forced = await manager.refresh(force: true)
        XCTAssertTrue(forced)
        XCTAssertEqual(manager.tier(.pi, version: "1.0.0"), .unsupported)
        XCTAssertEqual(try AgentModelManifestData.decode(Data(contentsOf: cache)).updatedAt, manager.manifest.updatedAt,
                       "the newer manifest is cached, atomically")
    }

    func testModelLifecycleMetadata() throws {
        let data = manifest(updatedAt: "2026-12-09T00:00:00Z", piRanges: #"[{"range":">=1.0.0","status":"supported"}]"#)
        let manifest = AgentModelManifest(bundled: try AgentModelManifestData.decode(data), cacheURL: nil, fetch: nil, now: { [fixed] in fixed })
        let models = [AgentModelDescriptor(id: "openai/old", title: "openai/old", reasoningEfforts: []),
                      AgentModelDescriptor(id: "anthropic/sonnet", title: "anthropic/sonnet", reasoningEfforts: []),
                      AgentModelDescriptor(id: "x/unknown", title: "Unknown", reasoningEfforts: [])]
        XCTAssertEqual(manifest.decorate(models, kind: .pi).map(\.title), ["Sonnet (New)", "Unknown", "Old"])
        XCTAssertEqual(manifest.model(.pi, "old")?.slug, "openai/old")
        XCTAssertEqual(manifest.contextWindow(.pi, "anthropic/sonnet"), 200000)
        XCTAssertEqual(manifest.contextWindow(.pi, "openai/old"), 64000)
        let later = AgentModelManifest(bundled: try AgentModelManifestData.decode(data), cacheURL: nil, fetch: nil,
                                       now: { [fixed] in fixed.addingTimeInterval(8 * 86_400) })
        XCTAssertFalse(later.isNew(try XCTUnwrap(later.model(.pi, "anthropic/sonnet"))), "New lasts seven days")
        XCTAssertEqual(AgentModelManifest(cacheURL: nil, fetch: nil).defaultModel(.claude), "claude-opus-5-5")
    }
}

// MARK: - Structured text

final class AgentTextWriterTests: XCTestCase {
    func testStructuredAnswersParseFromJSONFencesOrPlainText() throws {
        let commit = try AgentTextWriter.parse(#"{"subject":"Add Pi support","body":"Runs pi --mode rpc.","branch":"Add Pi Support!"}"#,
                                               kind: .commitMessage)
        XCTAssertEqual(commit, .init(title: "Add Pi support", body: "Runs pi --mode rpc.", branch: "add-pi-support"))
        let fenced = try AgentTextWriter.parse("Here it is:\n```json\n{\"title\":\"Pi\",\"body\":\"## Summary\"}\n```", kind: .pullRequest)
        XCTAssertEqual(fenced.title, "Pi")
        XCTAssertEqual(fenced.body, "## Summary")
        let plain = try AgentTextWriter.parse("Fix the scanner\n\nIt read the WAL twice.", kind: .commitMessage)
        XCTAssertEqual(plain, .init(title: "Fix the scanner", body: "It read the WAL twice.", branch: nil))
        XCTAssertEqual(try AgentTextWriter.parse(#"{"branch":"feature/Usage Scanner"}"#, kind: .branchName).title, "feature/usage-scanner")
        XCTAssertEqual(try AgentTextWriter.parse(#"{"title":"Pi provider setup."}"#, kind: .threadTitle).title, "Pi provider setup")
        XCTAssertThrowsError(try AgentTextWriter.parse("   ", kind: .commitMessage))
        XCTAssertEqual(commit.gitDraft.message, "Add Pi support\n\nRuns pi --mode rpc.")
    }

    func testBranchNames() {
        XCTAssertEqual(AgentTextWriter.branchName("  Fix: the WAL // reader  "), "fix-the-wal/reader")
        XCTAssertEqual(AgentTextWriter.branchName(String(repeating: "a", count: 60))?.count, 48)
        XCTAssertNil(AgentTextWriter.branchName("!!!"))
    }

    func testPoliciesAndSchemas() throws {
        XCTAssertTrue(AgentTextWriter.instructions(.commitMessage, policy: .conventionalCommits).contains("Conventional Commits"))
        XCTAssertTrue(AgentTextWriter.instructions(.commitMessage, policy: .repoConventions).contains("recent commits"))
        XCTAssertTrue(AgentTextWriter.instructions(.commitMessage, policy: .default).contains("imperative"))
        XCTAssertTrue(AgentTextWriter.instructions(.commitMessage, policy: .custom("Start with a ticket ID.")).contains("Start with a ticket ID."))
        for kind in AgentTextWriter.Kind.allCases {
            let schema = AgentTextWriter.schema(kind)
            let required = try XCTUnwrap(schema["required"] as? [String])
            let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
            XCTAssertEqual(Set(required), Set(properties.keys), "\(kind) requires every field, as strict schemas want")
            XCTAssertTrue(AgentTextWriter.instructions(kind).contains(AgentTextWriter.schemaText(kind)))
        }
        XCTAssertEqual(AgentTextWriter.order.first, .claude)
        XCTAssertTrue(AgentTextWriter.order.contains(.pi) && AgentTextWriter.order.contains(.openCode) && AgentTextWriter.order.contains(.acp))
    }

    func testPullRequestTemplateIsReadFromTheRepository() throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("tab-pr-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: repo) }
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".github"), withIntermediateDirectories: true)
        XCTAssertNil(AgentTextWriter.pullRequestTemplate(directory: repo.path))
        try Data("## What\n\n## Why\n".utf8).write(to: repo.appendingPathComponent(".github/pull_request_template.md"))
        XCTAssertEqual(AgentTextWriter.pullRequestTemplate(directory: repo.path), "## What\n\n## Why")
        XCTAssertTrue(AgentTextWriter.instructions(.pullRequest, template: "## What").contains("## What"))

        // A template that links outside the repository isn't read.
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("tab-outside-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("secret".utf8).write(to: outside)
        try FileManager.default.removeItem(at: repo.appendingPathComponent(".github/pull_request_template.md"))
        try FileManager.default.createSymbolicLink(at: repo.appendingPathComponent(".github/pull_request_template.md"), withDestinationURL: outside)
        XCTAssertNil(AgentTextWriter.pullRequestTemplate(directory: repo.path))
    }

    func testClaudeStructuredOutputIsPreferred() {
        XCTAssertEqual(AgentTextWriter.claudeAnswer(Data(#"{"result":"ignored","structured_output":{"title":"T"}}"#.utf8)), #"{"title":"T"}"#)
        XCTAssertEqual(AgentTextWriter.claudeAnswer(Data(#"{"result":" plain "}"#.utf8)), "plain")
        XCTAssertEqual(AgentTextWriter.claudeAnswer(Data("not json".utf8)), "not json")
    }

    func testPiDraftsOverRPCWithoutToolsOrASession() throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"type":"response","id":"tab-0","command":"prompt","success":true}'
        emit '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"{\"subject\":\"Add a scanner\","}}'
        emit '{"type":"message_end","message":{"role":"assistant","stopReason":"stop"}}'
        emit '{"type":"agent_end"}'
        take
        emit '{"type":"response","id":"tab-1","success":true,"data":{"text":"{\"subject\":\"Add a scanner\",\"body\":\"\",\"branch\":\"usage-scanner\"}"}}'
        hold
        """#)
        defer { fixture.remove() }
        let launch = AgentProcess.Launch(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [fixture.script.path, fixture.log.path],
                                         environment: AgentProcess.environment())
        let text = try AgentOneShot.pi(launch: launch, prompt: "Write it", directory: fixture.directory.path, timeout: 10)
        XCTAssertEqual(try AgentTextWriter.parse(text, kind: .commitMessage), .init(title: "Add a scanner", body: "", branch: "usage-scanner"))
        XCTAssertEqual(try fixture.messages().map { $0["type"] as? String }, ["prompt", "get_last_assistant_text"])
    }

    func testAnACPAgentDraftsAndIsRefusedEveryPermission() throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{}}}'
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}'
        take
        emit '{"jsonrpc":"2.0","id":9,"method":"session/request_permission","params":{"sessionId":"s1","options":[]}}'
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Fix the reader\n\nBody."}}}}'
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """#)
        defer { fixture.remove() }
        let launch = AgentProcess.Launch(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [fixture.script.path, fixture.log.path],
                                         environment: AgentProcess.environment())
        let text = try AgentOneShot.acp(launch: launch, provider: .acp, prompt: "Write it", directory: fixture.directory.path, timeout: 10)
        XCTAssertEqual(try AgentTextWriter.parse(text, kind: .commitMessage).title, "Fix the reader")
        let sent = try fixture.messages()
        XCTAssertEqual(sent.compactMap { $0["method"] as? String }, ["initialize", "session/new", "session/prompt"])
        let refusal = try XCTUnwrap(sent.first { $0["id"] as? Int == 9 })
        XCTAssertEqual(((refusal["result"] as? [String: Any])?["outcome"] as? [String: Any])?["outcome"] as? String, "cancelled")
    }
}

// MARK: - Usage scanner

final class AgentUsageScannerTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("tab-usage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func write(_ lines: [String], to path: String, append: Bool = false) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = lines.map { $0 + "\n" }.joined()
        if append, let handle = try? FileHandle(forWritingTo: url) {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
        } else {
            try Data(text.utf8).write(to: url)
        }
    }

    private var roots: AgentUsageScanner.Roots {
        .init(claude: [root.appendingPathComponent("claude/projects")], codex: [root.appendingPathComponent("codex/sessions")],
              pi: [root.appendingPathComponent("pi/sessions")], openCode: [root.appendingPathComponent("opencode")],
              antigravity: [root.appendingPathComponent("agy/conversations")])
    }

    func testClaudeCountsEachRequestOnceWithCacheTiersAdvisorsAndCost() throws {
        let partial = #"{"type":"assistant","timestamp":"2026-12-01T10:00:00.000Z","requestId":"r1","sessionId":"s","message":{"id":"m1","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":1}}}"#
        let final = #"{"type":"assistant","timestamp":"2026-12-01T10:00:01.000Z","requestId":"r1","sessionId":"s","costUSD":0.5,"message":{"id":"m1","model":"claude-opus-5-5","usage":{"input_tokens":10,"cache_read_input_tokens":200,"cache_creation_input_tokens":50,"cache_creation":{"ephemeral_1h_input_tokens":30},"output_tokens":40,"iterations":[{"type":"advisor_message","model":"claude-fable-5-2","input_tokens":5,"output_tokens":6}]}}}"#
        let synthetic = #"{"type":"assistant","timestamp":"2026-12-01T10:00:02Z","message":{"id":"m2","model":"<synthetic>","usage":{"input_tokens":99}}}"#
        try write([partial, "not json", final, synthetic, #"{"type":"user","message":{"content":"hi"}}"#], to: "claude/projects/p/a.jsonl")
        let summary = AgentUsageScanner(roots: roots).scan()
        let opus = try XCTUnwrap(summary.providers["claude"]?["claude-opus-5-5"])
        XCTAssertEqual(opus, AgentUsageTotals(uncachedInput: 10, cachedInput: 200, cacheCreation5m: 20, cacheCreation1h: 30,
                                              output: 40, reasoning: 0, costUSD: 0.5))
        XCTAssertEqual(summary.providers["claude"]?["claude-fable-5-2"]?.output, 6)
        XCTAssertNil(summary.providers["claude"]?["<synthetic>"])
    }

    func testCodexUsesRequestRecordsSkipsRepeatedSnapshotsAndForkCopies() throws {
        let lines = [
            #"{"type":"session_meta","timestamp":"2026-12-01T10:00:00Z","payload":{"id":"c1"}}"#,
            #"{"type":"turn_context","timestamp":"2026-12-01T10:00:00Z","payload":{"model":"gpt-6"}}"#,
            #"{"type":"event_msg","timestamp":"2026-12-01T10:00:05Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":10,"reasoning_output_tokens":4,"total_tokens":110},"total_token_usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":10,"reasoning_output_tokens":4,"total_tokens":110}}}}"#,
            #"{"type":"event_msg","timestamp":"2026-12-01T10:00:06Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":10,"reasoning_output_tokens":4,"total_tokens":110},"total_token_usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":10,"reasoning_output_tokens":4,"total_tokens":110}}}}"#,
            #"{"type":"token_usage_record","timestamp":"2026-12-01T10:01:00Z","payload":{"response_id":"resp-1","usage":{"input_tokens":50,"cached_input_tokens":0,"output_tokens":5}}}"#,
            #"{"type":"event_msg","timestamp":"2026-12-01T10:01:01Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":50,"output_tokens":5},"total_token_usage":{"input_tokens":150,"output_tokens":15}}}}"#,
        ]
        try write(lines, to: "codex/sessions/2026/12/01/rollout-c1.jsonl")
        let fork = [
            #"{"type":"session_meta","timestamp":"2026-12-01T11:00:00.000Z","payload":{"id":"c2","forked_from_id":"c1"}}"#,
            #"{"type":"turn_context","timestamp":"2026-12-01T11:00:00.000Z","payload":{"model":"gpt-6"}}"#,
            #"{"type":"token_usage_record","timestamp":"2026-12-01T11:00:00.020Z","payload":{"response_id":"resp-1","usage":{"input_tokens":50,"output_tokens":5}}}"#,
            #"{"type":"token_usage_record","timestamp":"2026-12-01T11:00:30.000Z","payload":{"response_id":"resp-9","usage":{"input_tokens":7,"output_tokens":1}}}"#,
        ]
        try write(fork, to: "codex/sessions/2026/12/01/rollout-c2.jsonl")
        let totals = try XCTUnwrap(AgentUsageScanner(roots: roots).scan().providers["codex"]?["gpt-6"])
        XCTAssertEqual(totals.uncachedInput, 60 + 50 + 7)
        XCTAssertEqual(totals.cachedInput, 40)
        XCTAssertEqual(totals.output, 10 + 5 + 1)
        XCTAssertEqual(totals.reasoning, 4)
    }

    func testPiAndIncrementalScansReadOnlyWhatGrewAndSurviveARestart() throws {
        let cache = root.appendingPathComponent("cache/usage.json")
        try write([
            #"{"type":"session","id":"p1","timestamp":"2026-12-01T09:00:00Z"}"#,
            #"{"type":"message","id":"a1","timestamp":"2026-12-01T09:00:01Z","message":{"role":"assistant","provider":"anthropic","model":"sonnet","usage":{"input":10,"output":5,"cacheRead":3,"cacheWrite":2,"reasoning":9,"cost":{"total":0.02}}}}"#,
            #"{"type":"compaction","id":"c1","timestamp":"2026-12-01T09:00:02Z","usage":{"input":4,"output":1}}"#,
        ], to: "pi/sessions/--work--/s.jsonl")
        let scanner = AgentUsageScanner(roots: roots, cacheURL: cache)
        var summary = scanner.scan()
        XCTAssertEqual(summary.providers["pi"]?["anthropic/sonnet"],
                       AgentUsageTotals(uncachedInput: 10, cachedInput: 3, cacheCreation5m: 2, output: 5, reasoning: 5, costUSD: 0.02))
        XCTAssertEqual(summary.providers["pi"]?["Tools and summaries"]?.uncachedInput, 4)

        // A line still being written isn't read until it ends.
        let handle = try FileHandle(forWritingTo: root.appendingPathComponent("pi/sessions/--work--/s.jsonl"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"type":"message","id":"a2","timestamp":"2026-12-01T09:05:00Z","message":{"role":"assistant","provider":"anthropic","model":"sonnet","usage":{"input":100,"#.utf8))
        try handle.close()
        XCTAssertEqual(scanner.scan().providers["pi"]?["anthropic/sonnet"]?.uncachedInput, 10)
        try write([#""output":1}}}"#], to: "pi/sessions/--work--/s.jsonl", append: true)
        summary = scanner.scan()
        XCTAssertEqual(summary.providers["pi"]?["anthropic/sonnet"]?.uncachedInput, 110)
        XCTAssertEqual(scanner.scan(since: ISO8601DateFormatter().date(from: "2026-12-01T09:01:00Z")).providers["pi"]?["anthropic/sonnet"]?.uncachedInput, 100)

        // A new scanner starts from the saved cursors, and a replaced file is read again.
        let restarted = AgentUsageScanner(roots: roots, cacheURL: cache)
        XCTAssertEqual(restarted.scan(), summary)
        try write([#"{"type":"message","id":"b1","timestamp":"2026-12-02T09:00:00Z","message":{"role":"assistant","provider":"openai","model":"gpt","usage":{"input":1,"output":1}}}"#],
                  to: "pi/sessions/--work--/s.jsonl")
        let replaced = restarted.scan()
        XCTAssertNil(replaced.providers["pi"]?["anthropic/sonnet"])
        XCTAssertEqual(replaced.providers["pi"]?["openai/gpt"]?.output, 1)
        try FileManager.default.removeItem(at: root.appendingPathComponent("pi"))
        XCTAssertNil(restarted.scan().providers["pi"], "a deleted session takes its usage with it")
    }

    func testOpenCodeDatabaseIsReadOnlyAndRereadOnlyWhenItChanges() throws {
        let folder = root.appendingPathComponent("opencode")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("opencode.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        func exec(_ sql: String) { XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql) }
        exec("CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)")
        exec(#"INSERT INTO message VALUES ('m1','s1',1764583200000,'{"role":"assistant","modelID":"kimi","providerID":"moon","tokens":{"input":10,"output":3,"reasoning":2,"cache":{"read":5,"write":1}},"cost":0.25,"time":{"created":1764583200000}}')"#)
        exec(#"INSERT INTO message VALUES ('m2','s1',1764583200000,'{"role":"user","tokens":{"input":999}}')"#)
        sqlite3_close(db)
        let scanner = AgentUsageScanner(roots: roots)
        XCTAssertEqual(scanner.scan().providers["opencode"]?["kimi"],
                       AgentUsageTotals(uncachedInput: 10, cachedInput: 5, cacheCreation5m: 1, output: 5, reasoning: 2, costUSD: 0.25))
        let modified = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        _ = scanner.scan()
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date, modified, "never written")
    }

    func testAntigravityGenerationsDecodeFromProtobuf() throws {
        let folder = root.appendingPathComponent("agy/conversations")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(folder.appendingPathComponent("conv-1.db").path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB)", nil, nil, nil), SQLITE_OK)
        let usage = Proto.varint(1, 1402) + Proto.varint(2, 300) + Proto.varint(3, 20) + Proto.varint(5, 100) + Proto.varint(9, 8)
            + Proto.bytes(11, Data("resp-a".utf8))
        let time = Proto.bytes(4, Proto.varint(1, 1_764_583_200))
        let generation = Proto.bytes(4, usage) + Proto.bytes(9, time) + Proto.bytes(19, Data("Claude Opus 5.5".utf8))
        let blob = Proto.bytes(1, generation)
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO gen_metadata (data) VALUES (?)", -1, &statement, nil), SQLITE_OK)
        for _ in 0 ..< 2 {
            _ = blob.withUnsafeBytes {
                sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
            sqlite3_reset(statement)
        }
        sqlite3_finalize(statement)
        sqlite3_close(db)
        let summary = AgentUsageScanner(roots: roots).scan()
        // The same response ID twice is one request.
        XCTAssertEqual(summary.providers["antigravity"]?["claude-opus-5.5"],
                       AgentUsageTotals(uncachedInput: 300, cachedInput: 100, output: 20, reasoning: 8))
        XCTAssertNil(Protobuf.fields(Data([0x0a, 0x05, 0x01])), "a field longer than its message is malformed")
    }

    func testSummaryAddsUpByProviderAndModel() {
        let time = Date()
        let summary = AgentUsageScanner.summarize([
            .init(provider: "a", model: "m", session: "", timestamp: time, totals: .init(uncachedInput: 1, output: 1), key: "k"),
            .init(provider: "a", model: "m", session: "", timestamp: time, totals: .init(uncachedInput: 3), key: "k"),
            .init(provider: "a", model: "n", session: "", timestamp: time, totals: .init(output: 2, costUSD: 1), key: nil),
            .init(provider: "b", model: "m", session: "", timestamp: time, totals: .init(cachedInput: 4), key: nil),
        ])
        XCTAssertEqual(summary.providers["a"]?["m"], .init(uncachedInput: 3, output: 1))
        XCTAssertEqual(summary.total("a"), .init(uncachedInput: 3, output: 3, costUSD: 1))
        XCTAssertEqual(summary.total.tokens, 3 + 3 + 4)
    }

    func testDefaultRootsFollowConfigVariables() {
        let home = URL(fileURLWithPath: "/Users/someone")
        let roots = AgentUsageScanner.defaultRoots(environment: ["CLAUDE_CONFIG_DIR": "/c1,/c2", "CODEX_HOME": "/codex",
                                                                 "PI_CODING_AGENT_DIR": "/pi"], home: home)
        XCTAssertEqual(roots.claude.map(\.path), ["/Users/someone/.claude/projects", "/c1/projects", "/c2/projects"])
        XCTAssertEqual(roots.codex.map(\.path), ["/codex/sessions"])
        XCTAssertEqual(roots.pi.map(\.path), ["/pi/sessions"])
        XCTAssertEqual(roots.openCode.map(\.path), ["/Users/someone/.local/share/opencode"])
    }
}

/// Builds protobuf bytes for tests.
private enum Proto {
    static func varintBytes(_ value: UInt64) -> Data {
        var value = value
        var data = Data()
        repeat {
            var byte = UInt8(value & 0x7f)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            data.append(byte)
        } while value != 0
        return data
    }
    static func varint(_ field: Int, _ value: UInt64) -> Data { varintBytes(UInt64(field << 3)) + varintBytes(value) }
    static func bytes(_ field: Int, _ value: Data) -> Data { varintBytes(UInt64(field << 3 | 2)) + varintBytes(UInt64(value.count)) + value }
}

// MARK: - Auth flows

final class AgentAuthFlowTests: XCTestCase {
    func testOnlyHTTPSLinksToClaudeHostsCount() {
        XCTAssertEqual(AgentAuthFlow.claudeSignInURL(" https://claude.ai/oauth/authorize?code=true \n"), "https://claude.ai/oauth/authorize?code=true")
        XCTAssertNotNil(AgentAuthFlow.claudeSignInURL("https://console.anthropic.com/oauth"))
        XCTAssertNil(AgentAuthFlow.claudeSignInURL("http://claude.ai/oauth"))
        XCTAssertNil(AgentAuthFlow.claudeSignInURL("https://claude.ai.example.com/oauth"))
        XCTAssertNil(AgentAuthFlow.claudeSignInURL("https://evilclaude.ai/oauth"))
        XCTAssertNil(AgentAuthFlow.claudeSignInURL("https://user:pass@claude.ai/oauth"))
        XCTAssertNil(AgentAuthFlow.claudeSignInURL("https://claude.ai/a b"))
        XCTAssertNil(AgentAuthFlow.claudeSignInURL("https://claude.ai/" + String(repeating: "a", count: 17_000)))
        XCTAssertEqual(AgentAuthFlow.validCode("  abc#123 "), "abc#123")
        XCTAssertNil(AgentAuthFlow.validCode("a b"))
        XCTAssertNil(AgentAuthFlow.validCode(""))
    }

    func testTheBrowserScriptCapturesTheLinkWithAQuotedPath() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tab login's \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let capture = folder.appendingPathComponent("url")
        let script = folder.appendingPathComponent("browser")
        try Data(AgentAuthFlow.browserScript(capture: capture).utf8).write(to: script)
        let result = try ProcessRunner.run("/bin/sh", [script.path, "https://claude.ai/x?y=1&z=2"], timeout: 5)
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(try String(contentsOf: capture, encoding: .utf8), "https://claude.ai/x?y=1&z=2\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: capture.path + ".partial"))
    }

    func testAntigravityLinksAndCallbacks() throws {
        let loopback = "Open https://accounts.google.com/o/oauth2/v2/auth?client_id=c&redirect_uri=http%3A%2F%2F127.0.0.1%3A51234%2Foauth2callback&state=st1 to sign in"
        let link = try XCTUnwrap(AgentAuthFlow.antigravityLink(loopback))
        XCTAssertTrue(link.url.hasPrefix("https://accounts.google.com/"))
        let pending = try XCTUnwrap(link.callback)
        XCTAssertEqual(pending.state, "st1")
        XCTAssertEqual(pending.redirect.absoluteString, "http://127.0.0.1:51234/oauth2callback")
        let code = try XCTUnwrap(AgentAuthFlow.antigravityLink("https://accounts.google.com/o/oauth2/auth?redirect_uri=https%3A%2F%2Fantigravity.google%2Fcode&state=s"))
        XCTAssertNil(code.callback, "a page that shows a code takes the code")
        XCTAssertNil(AgentAuthFlow.antigravityLink("https://evil.example.com/?x"))

        let good = "http://127.0.0.1:51234/oauth2callback?state=st1&code=4/abc&iss=https://accounts.google.com"
        XCTAssertNoThrow(try AgentAuthFlow.validateCallback(good, redirect: pending.redirect, state: "st1"))
        for bad in ["http://127.0.0.1:51234/oauth2callback?state=other&code=x",
                    "http://127.0.0.1:9999/oauth2callback?state=st1&code=x",
                    "http://127.0.0.1:51234/elsewhere?state=st1&code=x",
                    "http://127.0.0.1:51234/oauth2callback?state=st1&code=x&code=y",
                    "http://127.0.0.1:51234/oauth2callback?state=st1&code=x&error=denied",
                    "http://127.0.0.1:51234/oauth2callback?state=st1&code=x&iss=https://evil.example.com",
                    "https://127.0.0.1:51234/oauth2callback?state=st1&code=x",
                    "http://127.0.0.1:51234/oauth2callback?state=st1&code=x#frag"] {
            XCTAssertThrowsError(try AgentAuthFlow.validateCallback(bad, redirect: pending.redirect, state: "st1"), bad)
        }
    }

    func testClaudeSignInCapturesTheLinkTakesTheCodeAndIsScopedToItsClient() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tab-auth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("claude.sh")
        try Data("""
        "$BROWSER" 'https://claude.ai/oauth/authorize?state=1'
        IFS= read -r code
        printf '%s' "$code" > '\(folder.path)/code'
        """.utf8).write(to: script)
        let flows = AgentAuthFlow(verify: { _ in true })
        let provider = AgentProviderConfig.builtIn(.claude)
        let started = try flows.start(provider, owner: "phone", executable: URL(fileURLWithPath: "/bin/sh"),
                                      environment: AgentProcess.environment(), arguments: [script.path], directory: folder.path)
        XCTAssertEqual(started.state, .starting)
        XCTAssertThrowsError(try flows.start(provider, owner: "mac", executable: URL(fileURLWithPath: "/bin/sh"),
                                             environment: [:], arguments: [script.path]), "one flow per provider")
        let deadline = Date().addingTimeInterval(10)
        while flows.snapshot(started.id, owner: "phone")?.state == .starting, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(flows.snapshot(started.id, owner: "phone")?.state,
                       .awaitingBrowser(url: "https://claude.ai/oauth/authorize?state=1", accepts: .code))
        XCTAssertNil(flows.snapshot(started.id, owner: "mac"), "another client can't see it")
        XCTAssertEqual(flows.snapshots(owner: "mac"), [])
        do {
            try await flows.submit(started.id, owner: "mac", answer: "stolen")
            XCTFail("another client can't answer it")
        } catch {}
        do {
            try await flows.submit(started.id, owner: "phone", answer: "bad code")
            XCTFail("a code has no spaces")
        } catch {}
        try await flows.submit(started.id, owner: "phone", answer: "code-123")
        while flows.snapshot(started.id, owner: "phone")?.state != .signedIn, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(flows.snapshot(started.id, owner: "phone")?.state, .signedIn)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("code"), encoding: .utf8), "code-123")
    }

    func testCancelStopsTheCLIAndFreesTheProvider() throws {
        let flows = AgentAuthFlow(verify: { _ in false })
        let provider = AgentProviderConfig.builtIn(.antigravity)
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("tab-agy-\(UUID().uuidString).sh")
        try Data("while IFS= read -r line; do :; done\n".utf8).write(to: script)
        defer { try? FileManager.default.removeItem(at: script) }
        let started = try flows.start(provider, owner: "a", executable: URL(fileURLWithPath: "/bin/sh"), environment: [:], arguments: [script.path])
        flows.cancel(started.id, owner: "b")
        XCTAssertEqual(flows.snapshot(started.id, owner: "a")?.state, .starting, "only its client cancels it")
        flows.cancelAll(owner: "a")
        XCTAssertEqual(flows.snapshot(started.id, owner: "a")?.state, .cancelled)
        XCTAssertNoThrow(try flows.start(provider, owner: "b", executable: URL(fileURLWithPath: "/bin/sh"), environment: [:], arguments: [script.path]))
        flows.cancelAll(owner: "b")
        XCTAssertThrowsError(try flows.start(.builtIn(.pi), owner: "a", executable: URL(fileURLWithPath: "/bin/sh"), environment: [:]))
        XCTAssertEqual(AgentAuthFlow.signOutArguments(.claude), ["auth", "logout"])
        XCTAssertNil(AgentAuthFlow.signOutArguments(.pi))
    }
}

// MARK: - Secrets

final class AgentSecretStoreTests: XCTestCase {
    func testReferencesResolveInOneReadAndMissingOnesAreLeftOut() {
        let store = AgentMemorySecretStore(["openrouter": "sk-or-1", "anthropic": "sk-ant-2"])
        let resolution = AgentSecrets.resolve(["OPENROUTER_API_KEY": "keychain:openrouter", "ANTHROPIC_API_KEY": "keychain: anthropic",
                                               "GEMINI_API_KEY": "keychain:gone", "PLAIN": "value"], store: store)
        XCTAssertEqual(resolution.environment, ["OPENROUTER_API_KEY": "sk-or-1", "ANTHROPIC_API_KEY": "sk-ant-2", "PLAIN": "value"])
        XCTAssertEqual(resolution.missing, ["GEMINI_API_KEY"])
        XCTAssertEqual(store.reads, 1, "one read, so a locked keychain asks once")
    }

    func testNoReferencesNeverReadTheStoreAndALockedStoreDefers() {
        let store = AgentMemorySecretStore(["k": "v"])
        XCTAssertEqual(AgentSecrets.resolve(["A": "b", "C": "keychain:"], store: store).environment, ["A": "b", "C": "keychain:"])
        XCTAssertEqual(store.reads, 0)
        store.locked = true
        let locked = AgentSecrets.resolve(["KEY": "keychain:k", "A": "b"], store: store)
        XCTAssertEqual(locked.environment, ["A": "b"])
        XCTAssertEqual(locked.deferred, ["KEY"])
        store.locked = false
        XCTAssertEqual(AgentSecrets.resolve(["KEY": "keychain:k"], store: store).environment, ["KEY": "v"])
    }

    func testProviderEnvironmentResolvesFromTheCurrentStore() throws {
        let previous = AgentSecrets.current
        defer { AgentSecrets.current = previous }
        let store = AgentMemorySecretStore(["or": "sk-or"])
        AgentSecrets.current = store
        var provider = AgentProviderConfig.builtIn(.pi)
        provider.environment = [.init(name: "OPENROUTER_API_KEY", value: "keychain:or"), .init(name: "OPENAI_API_KEY", value: "keychain:none"),
                                .init(name: "PI_FLAG", value: "1")]
        let environment = AgentProviderLaunch.environment(provider, base: ["OPENAI_API_KEY": "from-shell", "PATH": "/bin"])
        XCTAssertEqual(environment["OPENROUTER_API_KEY"], "sk-or")
        XCTAssertNil(environment["OPENAI_API_KEY"], "neither the reference nor the shell's key is sent in its place")
        XCTAssertEqual(environment["PI_FLAG"], "1")
        XCTAssertEqual(environment["PATH"], "/bin")
        XCTAssertEqual(AgentSecrets.reference("keychain:x"), "x")
        XCTAssertNil(AgentSecrets.reference("sk-keychain:x"))
    }

    func testMemoryStoreSetsAndRemoves() throws {
        let store = AgentMemorySecretStore()
        try store.set("v", for: "k")
        XCTAssertEqual(try store.secrets(["k", "other"]), ["k": "v"])
        try store.remove("k")
        XCTAssertEqual(try store.secrets(["k"]), [:])
    }
}

// MARK: - Replay gate

final class AgentReplayGateTests: XCTestCase {
    func testAHeldStreamPausesUntilReleased() {
        let gate = AgentReplayGate(holding: ["second"])
        let emitted = NSMutableArray()
        let lock = NSLock()
        let finished = expectation(description: "finished")
        DispatchQueue.global().async {
            for event in ["first", "second", "third"] {
                gate.beforeEmit(event)
                lock.withLock { emitted.add(event) }
            }
            finished.fulfill()
        }
        XCTAssertTrue(gate.waitForReached("second"))
        XCTAssertEqual(lock.withLock { emitted as? [String] }, ["first"], "the stream stops before the held event")
        XCTAssertEqual(gate.count("third"), 0)
        gate.release("second")
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(lock.withLock { emitted as? [String] }, ["first", "second", "third"])
        XCTAssertFalse(gate.waitForReached("fourth", timeout: 0.05))
    }

    func testReleaseAllFreesEveryHeldProducer() {
        let gate = AgentReplayGate(holding: ["a", "b"])
        let done = expectation(description: "done")
        done.expectedFulfillmentCount = 2
        for point in ["a", "b"] {
            DispatchQueue.global().async {
                gate.beforeEmit(point)
                done.fulfill()
            }
        }
        XCTAssertTrue(gate.waitForReached("a"))
        XCTAssertTrue(gate.waitForReached("b"))
        gate.releaseAll()
        wait(for: [done], timeout: 5)
        gate.beforeEmit("a")
        XCTAssertEqual(gate.count("a"), 2, "nothing is held after releaseAll")
        gate.hold("c")
        let later = expectation(description: "later")
        DispatchQueue.global().async {
            gate.beforeEmit("c")
            later.fulfill()
        }
        XCTAssertTrue(gate.waitForReached("c"))
        gate.release("c")
        wait(for: [later], timeout: 5)
    }
}
