import Foundation
import Network
import SQLite3
import TabProtocol
import XCTest
@testable import TabServer

/// OpenCode's native runtime against a loopback HTTP and SSE server that answers as
/// `opencode serve` 1.x or 2.x would: no real network, no `opencode` binary.
final class OpenCodeRuntimeTests: XCTestCase {
    private var servers: [MockOpenCodeServer] = []
    private var folders: [URL] = []

    override func tearDown() {
        for server in servers { server.stop() }
        servers = []
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
        super.tearDown()
    }

    private func server(_ generation: OpenCodeGeneration, password: String? = "secret") throws -> MockOpenCodeServer {
        let server = try MockOpenCodeServer(generation: generation, password: password)
        servers.append(server)
        return server
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tab-oc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        folders.append(url)
        return url
    }

    private func runtime(_ server: MockOpenCodeServer, resume: String? = nil, recorder: AgentRuntimeRecorder) -> OpenCodeRuntime {
        let endpoint = OpenCodeEndpoint(baseURL: server.url, password: server.password)
        let info = OpenCodeServerInfo(generation: server.generation, version: server.generation == .v2 ? "2.3.2" : "1.14.20")
        let runtime = OpenCodeRuntime(directory: "/tmp/project", resumeSession: resume, leaseProvider: { _ in
            OpenCodeServerLease(endpoint: endpoint, info: info, external: true, onRelease: {})
        }, onEvent: { recorder.receive($0) })
        runtime.interruptGrace = 2
        return runtime
    }

    private func wait(_ what: String = "condition", timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func usages(_ recorder: AgentRuntimeRecorder) -> [AgentTurnUsage] {
        recorder.snapshot.compactMap { if case .turnUsage(let usage) = $0 { return usage }; return nil }
    }

    private func approvals(_ recorder: AgentRuntimeRecorder) -> [AgentChatItem] {
        recorder.transcript.values.filter { $0.kind == .approval }.sorted { $0.id < $1.id }
    }

    // MARK: Generations

    func testVersionProbeTellsGenerationsApart() async throws {
        XCTAssertEqual(OpenCodeVersionProbe.classifyCLI("2.3.2\n")?.generation, .v2)
        XCTAssertEqual(OpenCodeVersionProbe.classifyCLI("opencode 1.14.20")?.generation, .v1)
        XCTAssertNil(OpenCodeVersionProbe.classifyCLI("command not found"))

        func reply(_ status: Int, _ type: String, _ body: String) -> OpenCodeHTTPResponse {
            OpenCodeHTTPResponse(status: status, contentType: type, body: Data(body.utf8))
        }
        XCTAssertEqual(OpenCodeVersionProbe.classify(path: "/api/info", response: reply(200, "application/json", #"{"version":"2.1.0","pid":42}"#)),
                       .found(OpenCodeServerInfo(generation: .v2, version: "2.1.0")))
        XCTAssertEqual(OpenCodeVersionProbe.classify(path: "/global/health", response: reply(200, "application/json; charset=utf-8",
                                                                                              #"{"healthy":true,"version":"1.14.20"}"#)),
                       .found(OpenCodeServerInfo(generation: .v1, version: "1.14.20")))
        // 1.x answers unknown paths with its web app.
        XCTAssertEqual(OpenCodeVersionProbe.classify(path: "/api/info", response: reply(200, "text/html", "<html></html>")), .notOpenCode)
        XCTAssertEqual(OpenCodeVersionProbe.classify(path: "/api/info", response: reply(401, "text/plain", "")), .unauthorized)

        let v1 = try server(.v1)
        let v2 = try server(.v2)
        let probedV1 = try await OpenCodeVersionProbe.probe(OpenCodeEndpoint(baseURL: v1.url, password: "secret"))
        XCTAssertEqual(probedV1.generation, .v1)
        let probedV2 = try await OpenCodeVersionProbe.probe(OpenCodeEndpoint(baseURL: v2.url, password: "secret"))
        XCTAssertEqual(probedV2.generation, .v2)
        XCTAssertEqual(v2.requests.first?.headers["authorization"], "Basic " + Data("opencode:secret".utf8).base64EncodedString())
        do {
            _ = try await OpenCodeVersionProbe.probe(OpenCodeEndpoint(baseURL: v2.url, password: "wrong"))
            XCTFail("a wrong password was accepted")
        } catch let error as OpenCodeClientError {
            XCTAssertEqual(error.kind, .unauthorized)
            XCTAssertFalse(error.message.contains("wrong"))
        }
    }

    func testServerStartupFailuresAreTold() {
        XCTAssertEqual(OpenCodeServeError.startupExit(stderr: "Error: SQLITE_BUSY: database is locked").kind, .databaseLocked)
        XCTAssertEqual(OpenCodeServeError.startupExit(stderr: "error: unknown command serve").kind, .unavailable)
        XCTAssertEqual(OpenCodeServerProcess.listeningURL("opencode server listening on http://127.0.0.1:51234"),
                       URL(string: "http://127.0.0.1:51234"))
        XCTAssertNil(OpenCodeServerProcess.listeningURL("starting"))
        XCTAssertGreaterThan((try? OpenCodeServerProcess.freePort()) ?? 0, 0)
        XCTAssertEqual(OpenCodeGeneration.v1.passwordVariable, "OPENCODE_SERVER_PASSWORD")
        XCTAssertEqual(OpenCodeGeneration.v2.passwordVariable, "OPENCODE_PASSWORD")
    }

    // MARK: Shared server

    func testSharedServerIsRefCountedAndStopsAfterItsIdleTime() async throws {
        let mock = try server(.v2)
        let stops = Counter()
        let manager = OpenCodeServerManager(idleTTL: 0.3, spawner: { _, generation, _, environment, _ in
            XCTAssertEqual(generation, .v2)
            XCTAssertNil(environment["TAB_AGENT_ID"])
            return OpenCodeSpawnedServer(endpoint: OpenCodeEndpoint(baseURL: mock.url, password: "secret"),
                                         info: OpenCodeServerInfo(generation: .v2, version: "2.3.2"),
                                         isRunning: { true }, stop: { stops.increment() }, onExit: { _ in })
        }, versionProbe: { _, _ in OpenCodeServerInfo(generation: .v2, version: "2.3.2") })
        let key = OpenCodeServerManager.Key(executable: "/opt/opencode", configDirectory: "/tmp/config")
        async let first = manager.lease(executable: key.executable, configDirectory: key.configDirectory, arguments: [],
                                        environment: [:], ledger: nil)
        async let second = manager.lease(executable: key.executable, configDirectory: key.configDirectory, arguments: [],
                                         environment: [:], ledger: nil)
        let (a, b) = try await (first, second)
        var started = await manager.started
        XCTAssertEqual(started, 1, "two borrowers share one server")
        var borrowers = await manager.borrowers(key)
        XCTAssertEqual(borrowers, 2)

        a.release()
        a.release()
        try await Task.sleep(for: .milliseconds(100))
        borrowers = await manager.borrowers(key)
        XCTAssertEqual(borrowers, 1, "a second release of one lease changes nothing")

        b.release()
        try await Task.sleep(for: .milliseconds(100))
        // Borrowed again within its idle time: still the same server.
        let c = try await manager.lease(executable: key.executable, configDirectory: key.configDirectory, arguments: [],
                                        environment: [:], ledger: nil)
        try await Task.sleep(for: .milliseconds(450))
        started = await manager.started
        XCTAssertEqual(started, 1)
        XCTAssertEqual(stops.value, 0)
        c.release()
        try await wait("idle stop") { stops.value == 1 }
        let running = await manager.running(key)
        XCTAssertNil(running)
    }

    func testFailedStartReleasesItsBorrower() async throws {
        let manager = OpenCodeServerManager(idleTTL: 0.1, spawner: { _, _, _, _, _ in
            throw OpenCodeServeError.startupExit(stderr: "SQLITE_BUSY")
        }, versionProbe: { _, _ in OpenCodeServerInfo(generation: .v1, version: "1.14.0") })
        do {
            _ = try await manager.lease(executable: "/opt/opencode", configDirectory: nil, arguments: [], environment: [:], ledger: nil)
            XCTFail("started")
        } catch let error as OpenCodeServeError {
            XCTAssertEqual(error.kind, .databaseLocked)
        }
        let borrowers = await manager.borrowers(.init(executable: "/opt/opencode", configDirectory: nil))
        XCTAssertEqual(borrowers, 0)
    }

    func testExternalServerIsUsedAsConfigured() async throws {
        let mock = try server(.v1, password: "pw")
        let manager = OpenCodeServerManager(spawner: { _, _, _, _, _ in
            XCTFail("an external server is never started")
            throw OpenCodeServeError(.unavailable, "")
        }, versionProbe: { _, _ in nil })
        let lease = try await manager.lease(executable: "", configDirectory: nil, arguments: [],
                                            environment: ["OPENCODE_SERVER_URL": mock.url.absoluteString, "OPENCODE_SERVER_PASSWORD": "pw"],
                                            ledger: nil)
        XCTAssertTrue(lease.external)
        XCTAssertEqual(lease.info.generation, .v1)
        let started = await manager.started
        XCTAssertEqual(started, 0)
        XCTAssertNil(OpenCodeEndpoint.parse("ftp://host", password: nil))
        XCTAssertNil(OpenCodeEndpoint.parse("  ", password: nil))
    }

    // MARK: Events

    func testSSEParserJoinsDataLinesAndSkipsComments() {
        var parser = OpenCodeSSEParser()
        var frames = parser.feed(Array(": heartbeat\r\n\r\nevent: message\r\ndata: {\"a\":\r\n".utf8))
        XCTAssertEqual(frames, [])
        frames = parser.feed(Array("data: 1}\n\nid: 3\ndata:{\"type\":\"x\"}\n\n".utf8))
        XCTAssertEqual(frames, ["{\"a\":\n1}", "{\"type\":\"x\"}"])
        // Both envelopes, and one this build doesn't know, are read.
        XCTAssertEqual(OpenCodeEvent(frame: #"{"type":"session.idle","properties":{"sessionID":"s"}}"#)?.sessionID, "s")
        XCTAssertEqual(OpenCodeEvent(frame: #"{"type":"session.text.delta","data":{"sessionID":"s","delta":"x"}}"#)?.sessionID, "s")
        XCTAssertEqual(OpenCodeEvent(frame: #"{"directory":"/p","payload":{"type":"future.thing","properties":{}}}"#)?.type, "future.thing")
        XCTAssertNil(OpenCodeEvent(frame: "not json"))
    }

    func testEventStreamReconnectsAfterSilence() async throws {
        let mock = try server(.v2)
        let client = OpenCodeHTTPClient(endpoint: OpenCodeEndpoint(baseURL: mock.url, password: "secret"), generation: .v2)
        let events = Locked<[String]>([])
        let states = Locked<[OpenCodeEventStream.State]>([])
        let stream = OpenCodeEventStream(client: client, silence: 0.4, reconnectDelay: 0.05, onEvent: { event in
            events.mutate { $0.append(event.type) }
        }, onState: { state in states.mutate { $0.append(state) } })
        stream.start()
        defer { stream.stop() }
        try await wait("first connection") { mock.streamCount == 1 && states.value.contains(.connected) }
        mock.emit(["type": "future.event", "data": [String: Any]()])
        mock.emit(["type": "server.heartbeat", "data": [String: Any]()])
        try await wait("events") { events.value.contains("future.event") && events.value.contains("server.heartbeat") }
        // Then nothing at all: the stream is taken for stuck and opened again.
        try await wait("silent reconnect", timeout: 5) { mock.streamCount >= 2 }
        XCTAssertTrue(states.value.contains(.reconnecting(OpenCodeClientError.silent.message)), "\(states.value)")
        mock.emit(["type": "after.reconnect", "data": [String: Any]()])
        try await wait("event after reconnect") { events.value.contains("after.reconnect") }
        XCTAssertEqual(mock.requests.filter { $0.path == "/api/event" }.count, mock.streamCount)
    }

    // MARK: Catalog

    func testCatalogReadsVariantsContextWindowsAndDefaults() async throws {
        let v1 = OpenCodeCatalog.parseV1([
            "all": [
                ["id": "anthropic", "name": "Anthropic", "models": [
                    "fable-5": ["id": "fable-5", "name": "Fable 5", "limit": ["context": 400_000, "input": 380_000],
                                "variants": ["max": [:], "high": [:], "low": [:]], "cost": ["input": 3, "output": 15]],
                    "old": ["id": "old", "name": "Old", "status": "deprecated"],
                ]],
                ["id": "openai", "name": "OpenAI", "models": ["gpt": ["id": "gpt", "name": "GPT", "limit": ["context": 1_000]]]],
            ],
            "connected": ["anthropic"],
            "default": ["anthropic": "fable-5"],
        ])
        XCTAssertEqual(v1.models.map(\.id), ["anthropic/fable-5", "anthropic/old"], "only signed-in providers")
        XCTAssertEqual(v1.defaultModel, "anthropic/fable-5")
        let fable = try XCTUnwrap(v1.models.first)
        XCTAssertEqual(fable.variants, ["low", "high", "max"])
        XCTAssertEqual(fable.contextWindow, 380_000, "input limit before context")
        XCTAssertEqual(fable.inputPrice, 3)
        XCTAssertEqual(fable.defaultVariant, "high")
        let descriptors = OpenCodeCatalog.descriptors(v1.models, defaultModel: v1.defaultModel)
        XCTAssertEqual(descriptors.map(\.id), ["anthropic/fable-5"], "deprecated models are left out")
        XCTAssertEqual(descriptors.first?.reasoningEfforts, [.low, .high, .max])
        XCTAssertEqual(descriptors.first?.defaultReasoningEffort, .high)
        XCTAssertEqual(descriptors.first?.title, "Fable 5 · Anthropic")
        XCTAssertTrue(descriptors.first?.isDefault == true)

        let mock = try server(.v2)
        mock.route("GET", "/api/model") { _ in .json(["data": [
            ["providerID": "opencode", "id": "big", "name": "Big", "variants": [["id": "default"], ["id": "medium"], ["id": "xhigh"]],
             "cost": [["input": 1, "output": 2], ["tier": "200k", "input": 2, "output": 4]], "limit": ["context": 200_000], "status": "active"],
            ["providerID": "opencode", "id": "gone", "name": "Gone", "variants": [], "status": "deprecated"],
        ]]) }
        mock.route("GET", "/api/provider") { _ in .json(["data": [["id": "opencode", "name": "OpenCode Zen"]]]) }
        let client = OpenCodeHTTPClient(endpoint: OpenCodeEndpoint(baseURL: mock.url, password: "secret"), generation: .v2)
        let models = try await OpenCodeCatalog.read(client, directory: "/tmp/project")
        XCTAssertEqual(models.map(\.id), ["opencode/big"])
        XCTAssertEqual(models.first?.reasoningEfforts, [.medium, .xhigh])
        XCTAssertNil(models.first?.defaultReasoningEffort, "an explicit default variant is the model's own")
        XCTAssertEqual(models.first?.title, "Big · OpenCode Zen")
        XCTAssertEqual(mock.requests.first { $0.path == "/api/model" }?.query["location[directory]"], "/tmp/project")
        let parsed = OpenCodeCatalog.parseV2(models: ["data": [["providerID": "opencode", "id": "big",
                                                                 "cost": [["input": 1, "output": 2]], "limit": ["context": 200_000]]]],
                                             providers: nil)
        XCTAssertEqual(parsed.first?.contextWindow, 200_000)
        XCTAssertEqual(parsed.first?.inputPrice, 1)
    }

    // MARK: Turns, 1.x

    func testV1TurnStreamsTextReasoningToolsAndUsageThenEnds() async throws {
        let mock = try server(.v1)
        mock.route("POST", "/session") { _ in .json(["id": "ses_1"]) }
        mock.route("POST", "/session/ses_1/prompt_async") { _ in
            mock.later([
                ["type": "message.updated", "properties": ["info": ["id": "msg_1", "sessionID": "ses_1", "role": "user"]]],
                ["type": "message.part.updated", "properties": ["part": ["id": "p_u", "sessionID": "ses_1", "messageID": "msg_1",
                                                                          "type": "text", "text": "Hello"]]],
                ["type": "message.updated", "properties": ["info": ["id": "msg_2", "sessionID": "ses_1", "role": "assistant",
                                                                    "providerID": "anthropic", "modelID": "fable-5"]]],
                ["type": "message.part.updated", "properties": ["part": ["id": "p_r", "sessionID": "ses_1", "messageID": "msg_2",
                                                                          "type": "reasoning", "text": "Thinking it over."]]],
                ["type": "message.part.updated", "properties": ["part": ["id": "p_t", "sessionID": "ses_1", "messageID": "msg_2",
                                                                          "type": "tool", "tool": "bash", "callID": "call_1",
                                                                          "state": ["status": "running", "input": ["command": "ls"]]]]],
                ["type": "message.part.updated", "properties": ["part": ["id": "p_t", "sessionID": "ses_1", "messageID": "msg_2",
                                                                          "type": "tool", "tool": "bash", "callID": "call_1",
                                                                          "state": ["status": "completed", "input": ["command": "ls"],
                                                                                    "output": "a.txt", "title": "ls",
                                                                                    "metadata": ["exit": 0]]]]],
                ["type": "todo.updated", "properties": ["sessionID": "ses_1", "todos": [
                    ["id": "t1", "content": "Look around", "status": "completed", "priority": "high"],
                    ["id": "t2", "content": "Answer", "status": "in_progress", "priority": "low"]]]],
                ["type": "message.part.updated", "properties": ["part": ["id": "p_x", "sessionID": "ses_1", "messageID": "msg_2",
                                                                          "type": "text", "text": "Found "]]],
                ["type": "message.part.delta", "properties": ["sessionID": "ses_1", "messageID": "msg_2", "partID": "p_x",
                                                               "field": "text", "delta": "a.txt."]],
                ["type": "unknown.future.event", "properties": ["sessionID": "ses_1"]],
                ["type": "message.updated", "properties": ["info": ["id": "msg_2", "sessionID": "ses_1", "role": "assistant",
                                                                    "providerID": "anthropic", "modelID": "fable-5", "cost": 0.25,
                                                                    "time": ["completed": 1],
                                                                    "tokens": ["input": 100, "output": 20, "reasoning": 5,
                                                                               "cache": ["read": 900, "write": 0]]]]],
                ["type": "message.updated", "properties": ["info": ["id": "msg_9", "sessionID": "other", "role": "assistant"]]],
                ["type": "session.idle", "properties": ["sessionID": "ses_1"]],
            ])
            return .noContent
        }
        mock.route("GET", "/provider") { _ in .json(["all": [["id": "anthropic", "name": "Anthropic", "models": [
            "fable-5": ["id": "fable-5", "name": "Fable 5", "limit": ["context": 200_000]]]]]]) }
        let recorder = AgentRuntimeRecorder()
        let runtime = runtime(mock, recorder: recorder)
        runtime.prepare(AgentLaunch(instructions: "You run in Tab."))
        try await runtime.send(text: "Hello", model: "anthropic/fable-5", reasoningEffort: .high)
        try await wait("turn end") { recorder.statuses.last == .idle && !usages(recorder).isEmpty }
        try await wait("context window") { recorder.contextUsage.last?.contextWindow == 200_000 }

        XCTAssertEqual(recorder.sessions, ["ses_1"])
        XCTAssertEqual(recorder.statuses.first, .working)
        let prompt = try XCTUnwrap(mock.requests.first { $0.path == "/session/ses_1/prompt_async" }?.json)
        XCTAssertEqual(prompt["model"] as? [String: String], ["providerID": "anthropic", "modelID": "fable-5"])
        XCTAssertEqual(prompt["variant"] as? String, "high")
        XCTAssertEqual(prompt["system"] as? String, "You run in Tab.")
        XCTAssertEqual(prompt["agent"] as? String, "build")
        XCTAssertEqual(mock.requests.first { $0.path == "/session" }?.query["directory"], "/tmp/project")

        let transcript = recorder.transcript
        XCTAssertNil(transcript["opencode-text:p_u"], "the user's own message isn't echoed")
        XCTAssertEqual(transcript["opencode-text:p_x"]?.text, "Found a.txt.")
        XCTAssertEqual(transcript["opencode-text:p_x"]?.isComplete, true)
        XCTAssertEqual(transcript["opencode-reasoning:p_r"]?.detail, "Thinking it over.")
        let tool = try XCTUnwrap(transcript["opencode-tool:call_1"]?.tool)
        XCTAssertEqual(tool.status, .completed)
        XCTAssertEqual(tool.output, "a.txt")
        XCTAssertEqual(tool.category, .command)
        XCTAssertEqual(tool.exitCode, 0)
        let plan = try XCTUnwrap(transcript["opencode-todo:ses_1"])
        XCTAssertEqual(plan.workContext?.itemType, "todo_list")
        XCTAssertTrue(plan.detail?.contains("Look around") == true)

        let usage = try XCTUnwrap(usages(recorder).last)
        XCTAssertEqual(usage.inputTokens, 1000)
        XCTAssertEqual(usage.outputTokens, 25)
        XCTAssertEqual(usage.costUSD, 0.25)
        XCTAssertEqual(usage.stopReason, "end_turn")
        XCTAssertEqual(recorder.messages.last, "msg_2", "the turn's last message is where a fork begins")
        XCTAssertEqual(recorder.contextUsage.last?.usedTokens, 1025)
        XCTAssertTrue(recorder.failures.isEmpty, "\(recorder.failures)")

        // The next prompt carries no instructions again.
        try await runtime.send(text: "Again", model: nil, reasoningEffort: nil)
        let second = try XCTUnwrap(mock.requests.filter { $0.path == "/session/ses_1/prompt_async" }.last?.json)
        XCTAssertNil(second["system"])
        XCTAssertNil(second["model"])
        runtime.stopAndWait(timeout: 1)
    }

    func testV1SessionApprovalIsAnsweredOnceAndKeptByTab() async throws {
        let mock = try server(.v1)
        mock.route("POST", "/session") { _ in .json(["id": "ses_1"]) }
        let ask: [String: Any] = ["type": "permission.asked", "properties": [
            "id": "per_1", "sessionID": "ses_1", "permission": "bash", "patterns": ["git status"],
            "metadata": ["command": "git status"], "always": ["git status"], "tool": ["messageID": "msg_2", "callID": "call_1"]]]
        mock.route("POST", "/session/ses_1/prompt_async") { _ in mock.later([ask]); return .noContent }
        mock.route("POST", "/permission/per_1/reply") { _ in .json(true) }
        mock.route("POST", "/permission/per_2/reply") { _ in .json(true) }
        let recorder = AgentRuntimeRecorder()
        let runtime = runtime(mock, recorder: recorder)
        try await runtime.send(text: "Check", model: nil, reasoningEffort: nil)
        try await wait("approval") { !approvals(recorder).isEmpty }
        XCTAssertEqual(recorder.statuses.last, .waiting)
        let card = try XCTUnwrap(approvals(recorder).first)
        XCTAssertEqual(card.id, "opencode-request:per_1")
        XCTAssertEqual(card.approval?.kind, "command")
        XCTAssertEqual(card.approval?.toolItemID, "opencode-tool:call_1")
        XCTAssertEqual(card.approval?.decisions.map(\.kind), [.allowOnce, .allowForSession, .decline])

        try await runtime.decide(request: card.id, decision: "session", answers: nil)
        let reply = try XCTUnwrap(mock.requests.first { $0.path == "/permission/per_1/reply" }?.json)
        // 1.x's own `always` would allow it for the whole project.
        XCTAssertEqual(reply["reply"] as? String, "once")
        XCTAssertEqual(approvals(recorder).first?.approval?.outcome?.kind, .allowForSession)

        // The same request again is answered by Tab's grant, without asking.
        var again = ask
        again["properties"] = (ask["properties"] as! [String: Any]).merging(["id": "per_2"]) { _, new in new }
        mock.emit(again)
        try await wait("automatic reply") { mock.requests.contains { $0.path == "/permission/per_2/reply" } }
        XCTAssertEqual(mock.requests.first { $0.path == "/permission/per_2/reply" }?.json["reply"] as? String, "once")
        try await wait("automatic outcome") { recorder.transcript["opencode-request:per_2"]?.approval?.outcome?.source == .automatic }

        XCTAssertEqual(OpenCodeRuntime.reply(for: "session", generation: .v1), "once")
        XCTAssertEqual(OpenCodeRuntime.reply(for: "session", generation: .v2), "once", "Tab keeps the grant, so Ask can end it")
        XCTAssertEqual(OpenCodeRuntime.reply(for: "reject", generation: .v1), "reject")
        runtime.stopAndWait(timeout: 1)
    }

    func testQuestionsAreAnsweredInTheirOrder() async throws {
        let mock = try server(.v1)
        mock.route("POST", "/session") { _ in .json(["id": "ses_1"]) }
        mock.route("POST", "/session/ses_1/prompt_async") { _ in
            mock.later([["type": "question.asked", "properties": ["id": "que_1", "sessionID": "ses_1", "questions": [
                ["question": "Which database?", "header": "Database", "options": [["label": "SQLite"], ["label": "Postgres"]]],
                ["question": "Which features?", "multiple": true, "options": [["label": "Auth"], ["label": "Search"]]],
            ]]]])
            return .noContent
        }
        mock.route("POST", "/question/que_1/reply") { _ in .json(true) }
        let recorder = AgentRuntimeRecorder()
        let runtime = runtime(mock, recorder: recorder)
        try await runtime.send(text: "Build it", model: nil, reasoningEffort: nil)
        try await wait("question") { !approvals(recorder).isEmpty }
        let card = try XCTUnwrap(approvals(recorder).first)
        XCTAssertEqual(card.questionnaire?.questions.map(\.title), ["Which database?", "Which features?"])
        XCTAssertEqual(card.questionnaire?.questions.last?.multiple, true)
        try await runtime.answer(request: card.id, answers: ["1": ["Auth", "Search"], "0": ["Postgres"]], cancelled: false)
        let body = try XCTUnwrap(mock.requests.first { $0.path == "/question/que_1/reply" }?.json)
        XCTAssertEqual(body["answers"] as? [[String]], [["Postgres"], ["Auth", "Search"]])
        XCTAssertEqual(OpenCodeRuntime.questionAnswers(["b": ["2"]], questions: ["a", "b"]), [[], ["2"]])
        runtime.stopAndWait(timeout: 1)
    }

    func testSteeringGoesToTheRunningTurnAndAStopAbortsIt() async throws {
        let mock = try server(.v1)
        mock.route("POST", "/session") { _ in .json(["id": "ses_1"]) }
        mock.route("POST", "/session/ses_1/prompt_async") { _ in .noContent }
        mock.route("POST", "/session/ses_1/abort") { _ in
            mock.later([["type": "session.error", "properties": ["sessionID": "ses_1", "error": ["name": "MessageAbortedError"]]],
                        ["type": "session.idle", "properties": ["sessionID": "ses_1"]]])
            return .json(true)
        }
        let recorder = AgentRuntimeRecorder()
        let runtime = runtime(mock, recorder: recorder)
        do {
            try await runtime.steer(text: "too early", attachments: [])
            XCTFail("steered with nothing running")
        } catch is AgentTurnFinishedError {}
        try await runtime.send(text: "Long job", model: "anthropic/fable-5", reasoningEffort: nil)
        try await runtime.steer(text: "Also check the tests", attachments: [])
        let prompts = mock.requests.filter { $0.path == "/session/ses_1/prompt_async" }
        XCTAssertEqual(prompts.count, 2)
        let parts = prompts.last?.json["parts"] as? [[String: Any]]
        XCTAssertEqual(parts?.first?["text"] as? String, "Also check the tests")
        XCTAssertEqual((prompts.last?.json["model"] as? [String: String])?["modelID"], "fable-5", "a steer keeps the turn's model")
        try await runtime.interrupt()
        try await wait("stopped") { recorder.statuses.last == .idle }
        XCTAssertEqual(usages(recorder).last?.stopReason, "cancelled")
        XCTAssertTrue(recorder.turnFailures.isEmpty, "an aborted turn isn't a failure")
        XCTAssertEqual(OpenCodeRuntime.promptBody(.v2, text: "x", model: nil, variant: nil, attachments: [], instructions: nil,
                                                  plan: false, steer: true)["delivery"] as? String, "steer")
        runtime.stopAndWait(timeout: 1)
    }

    func testSubagentsRunInChildSessionsAndAskThroughTheConversation() async throws {
        let mock = try server(.v1)
        mock.route("POST", "/session") { _ in .json(["id": "ses_1"]) }
        mock.route("POST", "/session/ses_1/prompt_async") { _ in
            mock.later([
                ["type": "message.updated", "properties": ["info": ["id": "msg_2", "sessionID": "ses_1", "role": "assistant"]]],
                ["type": "message.part.updated", "properties": ["part": ["id": "p_task", "sessionID": "ses_1", "messageID": "msg_2",
                    "type": "tool", "tool": "task", "callID": "call_task",
                    "state": ["status": "running", "input": ["description": "Explore the code", "subagent_type": "explore"],
                              "metadata": ["sessionId": "ses_child"]]]]],
                ["type": "session.created", "properties": ["info": ["id": "ses_child", "parentID": "ses_1", "title": "Explore"]]],
                ["type": "message.updated", "properties": ["info": ["id": "msg_c1", "sessionID": "ses_child", "role": "assistant"]]],
                ["type": "message.part.updated", "properties": ["part": ["id": "p_c1", "sessionID": "ses_child", "messageID": "msg_c1",
                    "type": "tool", "tool": "read", "callID": "call_c1", "state": ["status": "completed", "input": ["filePath": "/a.swift"],
                                                                                    "output": "code"]]]],
                ["type": "permission.asked", "properties": ["id": "per_c", "sessionID": "ses_child", "permission": "edit",
                                                            "patterns": ["/a.swift"], "metadata": [String: Any]()]],
            ])
            return .noContent
        }
        let recorder = AgentRuntimeRecorder()
        let runtime = runtime(mock, recorder: recorder)
        try await runtime.send(text: "Explore", model: nil, reasoningEffort: nil)
        try await wait("child approval") { !approvals(recorder).isEmpty }
        let agent = try XCTUnwrap(recorder.subagentLists.last?.first)
        XCTAssertEqual(agent.id, "ses_child")
        XCTAssertEqual(agent.toolUseID, "opencode-tool:call_task")
        XCTAssertEqual(agent.description, "Explore the code")
        XCTAssertEqual(agent.agentType, "explore")
        let steps = recorder.snapshot.compactMap { event -> [AgentChatItem]? in
            if case .subagentSteps(let id, let items) = event, id == "opencode-tool:call_task" { return items }
            return nil
        }
        XCTAssertEqual(steps.last?.first?.tool?.name, "read")
        XCTAssertNil(recorder.transcript["opencode-tool:call_c1"], "a child's steps stay with its agent")
        let origin = try XCTUnwrap(approvals(recorder).first?.approval?.origin)
        XCTAssertEqual(origin.childAgentID, "ses_child")
        XCTAssertEqual(origin.childToolUseID, "opencode-tool:call_task")
        XCTAssertEqual(origin.childTitle, "Explore the code")
        XCTAssertEqual(origin.threadID, "ses_child")
        runtime.stopAndWait(timeout: 1)
    }

    func testForkFromATurnForksBeforeTheMessageAfterIt() async throws {
        let mock = try server(.v1)
        mock.route("GET", "/session/ses_1/message") { _ in .json([
            ["info": ["id": "msg_1", "role": "user"], "parts": []],
            ["info": ["id": "msg_2", "role": "assistant"], "parts": []],
            ["info": ["id": "msg_3", "role": "user"], "parts": []],
        ]) }
        mock.route("POST", "/session/ses_1/fork") { _ in .json(["id": "ses_fork"]) }
        mock.route("POST", "/session/ses_fork/prompt_async") { _ in .noContent }
        let recorder = AgentRuntimeRecorder()
        let runtime = runtime(mock, resume: "ses_1", recorder: recorder)
        runtime.prepare(AgentLaunch(forkSource: "ses_1", forkPoint: "msg_2"))
        try await runtime.send(text: "Try another way", model: nil, reasoningEffort: nil)
        XCTAssertEqual(mock.requests.first { $0.path == "/session/ses_1/fork" }?.json["messageID"] as? String, "msg_3")
        XCTAssertEqual(recorder.sessions, ["ses_fork"])
        XCTAssertEqual(OpenCodeRuntime.messageIDs(["data": [["id": "a"], ["id": "b"]]]), ["a", "b"])
        runtime.stopAndWait(timeout: 1)

        // A session OpenCode no longer has continues in a new one.
        let gone = try server(.v1)
        gone.route("POST", "/session") { _ in .json(["id": "ses_new"]) }
        gone.route("POST", "/session/ses_new/prompt_async") { _ in .noContent }
        let lost = AgentRuntimeRecorder()
        let resumed = self.runtime(gone, resume: "ses_gone", recorder: lost)
        try await resumed.send(text: "Hi", model: nil, reasoningEffort: nil)
        XCTAssertEqual(lost.sessions, ["ses_new"])
        XCTAssertTrue(lost.transcript.values.contains { $0.kind == .notice })
        resumed.stopAndWait(timeout: 1)
    }

    // MARK: Turns, 2.x

    func testV2TurnStreamsTextToolsAndShellsThenEndsOnItsExecution() async throws {
        let mock = try server(.v2)
        mock.route("POST", "/api/session") { _ in .json(["data": ["id": "ses_2"]]) }
        mock.route("POST", "/api/session/ses_2/model") { _ in .json(["data": true]) }
        mock.route("POST", "/api/session/ses_2/agent") { _ in .json(["data": true]) }
        mock.route("POST", "/api/session/ses_2/prompt") { _ in
            mock.later([
                ["type": "session.execution.started", "data": ["sessionID": "ses_2"]],
                ["type": "session.step.started", "data": ["sessionID": "ses_2", "model": ["providerID": "opencode", "id": "big"]]],
                ["type": "session.text.started", "data": ["sessionID": "ses_2", "assistantMessageID": "msg_a", "ordinal": 0]],
                ["type": "session.text.delta", "data": ["sessionID": "ses_2", "assistantMessageID": "msg_a", "ordinal": 0, "delta": "Hi "]],
                ["type": "session.text.delta", "data": ["sessionID": "ses_2", "assistantMessageID": "msg_a", "ordinal": 0, "delta": "there"]],
                ["type": "session.text.ended", "data": ["sessionID": "ses_2", "assistantMessageID": "msg_a", "ordinal": 0, "text": "Hi there"]],
                ["type": "session.tool.input.started", "data": ["sessionID": "ses_2", "id": "t1", "name": "shell"]],
                ["type": "session.tool.called", "data": ["sessionID": "ses_2", "id": "t1", "input": ["command": "npm run dev"]]],
                ["type": "session.tool.success", "data": ["sessionID": "ses_2", "id": "t1", "content": [["type": "text", "text": "started"]],
                                                          "metadata": ["shellID": "sh_1"]]],
                ["type": "session.tool.input.started", "data": ["sessionID": "ses_2", "id": "t2", "name": "send_to_user"]],
                ["type": "session.tool.called", "data": ["sessionID": "ses_2", "id": "t2", "input": ["message": "Server is up."]]],
                ["type": "session.tool.success", "data": ["sessionID": "ses_2", "id": "t2", "content": [[String: Any]]()]],
                ["type": "session.step.ended", "data": ["sessionID": "ses_2", "cost": 0.01,
                                                        "tokens": ["input": 10, "output": 5, "reasoning": 1, "cache": ["read": 4, "write": 1]]]],
                ["type": "skill.updated", "data": [String: Any]()],
                ["type": "session.execution.succeeded", "data": ["sessionID": "ses_2"]],
                ["type": "shell.exited", "data": ["shellID": "sh_1", "exit": 0]],
            ])
            return .json(["data": true])
        }
        let stamp = OpenCodeCatalogInvalidation.stamp
        let recorder = AgentRuntimeRecorder()
        let runtime = runtime(mock, recorder: recorder)
        runtime.prepare(AgentLaunch(instructions: "You run in Tab."))
        try await runtime.send(text: "Start it", model: "opencode/big", reasoningEffort: .xhigh)
        try await wait("execution end") { recorder.statuses.last == .idle && !usages(recorder).isEmpty }
        try await wait("shell exit") { recorder.transcript["opencode-tool:t1"]?.tool?.status == .completed }

        let model = try XCTUnwrap(mock.requests.first { $0.path == "/api/session/ses_2/model" }?.json)
        XCTAssertEqual(model["variant"] as? String, "xhigh")
        XCTAssertEqual(mock.requests.first { $0.path == "/api/session/ses_2/agent" }?.json["agent"] as? String, "build")
        let prompt = try XCTUnwrap(mock.requests.first { $0.path == "/api/session/ses_2/prompt" })
        XCTAssertTrue((prompt.json["text"] as? String)?.hasPrefix("<system-reminder>\nYou run in Tab.") == true)
        XCTAssertEqual(prompt.query["location[directory]"], "/tmp/project")
        let transcript = recorder.transcript
        XCTAssertEqual(transcript["opencode-text:msg_a:text:0"]?.text, "Hi there")
        XCTAssertEqual(transcript["opencode-message:t2:0"]?.text, "Server is up.", "Code Mode's message shows as a reply")
        XCTAssertEqual(transcript["opencode-tool:t1"]?.tool?.exitCode, 0)
        let usage = try XCTUnwrap(usages(recorder).last)
        XCTAssertEqual(usage.inputTokens, 15)
        XCTAssertEqual(usage.outputTokens, 6)
        XCTAssertEqual(usage.model, "opencode/big")
        XCTAssertEqual(recorder.messages.last, "msg_a")
        XCTAssertGreaterThan(OpenCodeCatalogInvalidation.stamp, stamp, "a changed skill set invalidates the catalog")
        runtime.stopAndWait(timeout: 1)
    }

    func testV2PermissionAndFailedExecution() async throws {
        let mock = try server(.v2)
        mock.route("POST", "/api/session") { _ in .json(["data": ["id": "ses_2"]]) }
        mock.route("POST", "/api/session/ses_2/agent") { _ in .json(["data": true]) }
        mock.route("POST", "/api/session/ses_2/prompt") { _ in
            mock.later([["type": "permission.asked", "data": ["sessionID": "ses_2", "request": [
                "id": "per_9", "action": "edit", "resources": ["/x.swift"]]]]])
            return .json(["data": true])
        }
        mock.route("POST", "/api/session/ses_2/permission/per_9/reply") { _ in
            mock.later([["type": "session.execution.failed", "data": ["sessionID": "ses_2", "error": [
                "type": "provider", "message": "Rate limit exceeded", "status": 429]]]])
            return .json(["data": true])
        }
        let recorder = AgentRuntimeRecorder()
        let runtime = runtime(mock, recorder: recorder)
        try await runtime.send(text: "Edit", model: nil, reasoningEffort: nil)
        try await wait("approval") { !approvals(recorder).isEmpty }
        let card = try XCTUnwrap(approvals(recorder).first)
        XCTAssertEqual(card.approval?.kind, "file-change")
        try await runtime.approve(request: card.id, allow: true, always: true, reason: nil)
        XCTAssertEqual(mock.requests.first { $0.path == "/api/session/ses_2/permission/per_9/reply" }?.json["decision"] as? String, "once",
                       "Tab keeps the conversation's grant itself, so lowering access can end it")
        try await wait("failure") { recorder.statuses.last == .idle && !recorder.turnFailures.isEmpty }
        XCTAssertTrue(recorder.turnFailures.first?.message.isEmpty == false)
        runtime.stopAndWait(timeout: 1)
    }

    func testCodeModeMessagesAreFoundAloneAndNested() {
        XCTAssertEqual(OpenCodeRuntime.codeModeMessages(tool: "send_to_user", input: ["message": "Done."], metadata: [:]), ["Done."])
        XCTAssertEqual(OpenCodeRuntime.codeModeMessages(tool: "html_render", input: ["html": "<b>x</b>"], metadata: [:]),
                       ["```html\n<b>x</b>\n```"])
        XCTAssertEqual(OpenCodeRuntime.codeModeMessages(tool: "code", input: [:], metadata: ["calls": [
            ["tool": "read", "input": ["filePath": "/a"]],
            ["tool": "send_to_user", "input": ["text": "Nested."]],
            ["name": "html_render", "args": ["content": "<p/>"]],
        ]]), ["Nested.", "```html\n<p/>\n```"])
        XCTAssertEqual(OpenCodeRuntime.codeModeMessages(tool: "bash", input: ["command": "ls"], metadata: [:]), [])
    }

    // MARK: Fallback

    func testACLIWithoutAServerRunsOverACP() async throws {
        let fake = FakeRuntime()
        let recorder = AgentRuntimeRecorder()
        let runtime = OpenCodeRuntime(directory: "/tmp/project", resumeSession: "ses_1", leaseProvider: { _ in
            throw OpenCodeServeError(.unavailable, "no serve")
        }, fallback: { provider, _, resume, _ in
            fake.resume = resume
            fake.provider = provider
            return fake
        }, onEvent: { recorder.receive($0) })
        runtime.prepare(AgentLaunch(instructions: "Tab"))
        try await runtime.setAccess(.fullAccess)
        try await runtime.send(text: "Hi", model: "a/b", reasoningEffort: .low)
        try await runtime.interrupt()
        XCTAssertEqual(fake.sent, ["Hi"])
        XCTAssertEqual(fake.resume, "ses_1")
        XCTAssertEqual(fake.provider, .openCode)
        XCTAssertEqual(fake.launches.first?.instructions, "Tab")
        try await wait("access replayed") { fake.access == .fullAccess }
        XCTAssertEqual(fake.interrupts, 1)
        XCTAssertFalse(runtime.leaveSession())
    }

    func testSessionsRunOpenCodeNatively() {
        XCTAssertTrue(AgentSessions.defaultRuntime(.openCode, directory: "/tmp", resume: nil, onEvent: { _ in }) is OpenCodeRuntime)
        XCTAssertTrue(AgentSessions.defaultRuntime(.gemini, directory: "/tmp", resume: nil, onEvent: { _ in }) is AcpAgentRuntime)
        XCTAssertTrue(AgentSessions.forksAtTurns(.openCode))
        XCTAssertFalse(AgentSessions.forksAtTurns(.gemini))
    }

    // MARK: Usage limits

    func testServerUsageLimitsAreReadFromVersion2() async throws {
        let mock = try server(.v2)
        let reset = "2026-12-10T00:00:00Z"
        mock.route("GET", "/api/experimental/usage/limits") { _ in .json(["location": ["directory": "/"], "data": [
            "workspace": ["id": "wrk_1", "name": "Team", "usageURL": "https://opencode.ai/workspace/wrk_1"],
            "go": ["rolling": ["percent": 40, "limited": false, "resetsAt": reset],
                   "weekly": ["percent": 10, "limited": false, "resetsAt": reset],
                   "monthly": ["percent": 5, "limited": true, "resetsAt": reset]],
            "budgets": [],
        ]]) }
        let client = OpenCodeHTTPClient(endpoint: OpenCodeEndpoint(baseURL: mock.url, password: "secret"), generation: .v2)
        guard case .limits(let limits) = await OpenCodeUsageLimits.server(client, directory: nil) else { return XCTFail("no limits") }
        XCTAssertEqual(limits.windows.map(\.usedPercent), [40, 10, 100])
        XCTAssertEqual(limits.account, "Team")
        XCTAssertEqual(limits.plan, "Go")

        let none = try server(.v2)
        none.route("GET", "/api/experimental/usage/limits") { _ in .json(["location": ["directory": "/"], "data": NSNull()]) }
        let noneClient = OpenCodeHTTPClient(endpoint: OpenCodeEndpoint(baseURL: none.url, password: "secret"), generation: .v2)
        let leftOut = await OpenCodeUsageLimits.server(noneClient, directory: nil)
        XCTAssertEqual(leftOut, .leaveOut)
        let missing = try server(.v2)
        let missingClient = OpenCodeHTTPClient(endpoint: OpenCodeEndpoint(baseURL: missing.url, password: "secret"), generation: .v2)
        let fallback = await OpenCodeUsageLimits.server(missingClient, directory: nil)
        XCTAssertNil(fallback, "a server without the route leaves it to the CLI")
    }

    func testGoUsageLimitsForVersion1ReadStoredKeys() async throws {
        let home = try folder()
        let data = home.appendingPathComponent(".local/share/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try #"{"opencode-go":{"type":"api","key":"go-key"}}"#.write(to: data.appendingPathComponent("auth.json"), atomically: true, encoding: .utf8)
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(data.appendingPathComponent("opencode.db").path, &database), SQLITE_OK)
        let setup = """
            CREATE TABLE credential (id INTEGER PRIMARY KEY, integration_id TEXT, value TEXT, active INTEGER, time_created INTEGER);
            INSERT INTO credential VALUES (1, 'opencode', '{"type":"key","key":"console-key","metadata":{"server":"https://opencode.ai/console/"}}', 1, 2);
            INSERT INTO credential VALUES (2, 'opencode-go', '{"type":"key","key":"self-hosted","metadata":{"server":"https://example.com/console"}}', 1, 3);
            """
        XCTAssertEqual(sqlite3_exec(database, setup, nil, nil, nil), SQLITE_OK)
        sqlite3_close(database)
        XCTAssertEqual(OpenCodeUsageLimits.goKeys(environment: [:], home: home.path), ["console-key", "go-key"])
        XCTAssertEqual(OpenCodeUsageLimits.goKeys(environment: ["OPENCODE_AUTH_CONTENT": "{}", "OPENCODE_API_KEY": "env"], home: home.path), ["env"])

        let mock = try server(.v1, password: nil)
        mock.route("GET", "/zen/go/v1/usage") { request in
            guard request.headers["authorization"] == "Bearer go-key" else { return .json(["error": "no"], status: 401) }
            return .json(["usage": ["rolling": ["percent": 12.5, "resetsAt": "2026-12-09T05:00:00Z"],
                                    "weekly": ["percent": 50, "resetsAt": "2026-12-14T00:00:00Z"],
                                    "monthly": ["percent": 99, "resetsAt": "2027-01-01T00:00:00Z"]]])
        }
        let url = mock.url.appendingPathComponent("zen/go/v1/usage")
        guard case .limits(let limits) = await OpenCodeUsageLimits.go(environment: [:], home: home.path, url: url) else {
            return XCTFail("no limits")
        }
        XCTAssertEqual(limits.plan, "Go")
        XCTAssertEqual(limits.windows.map(\.id), ["rolling", "weekly", "monthly"])
        XCTAssertEqual(limits.windows.first?.usedPercent, 12.5)
        XCTAssertEqual(limits.windows.first?.windowDurationMinutes, 300)
        XCTAssertEqual(mock.requests.filter { $0.path == "/zen/go/v1/usage" }.count, 2, "the next key after a refused one")

        let refused = try server(.v1, password: nil)
        refused.route("GET", "/zen/go/v1/usage") { _ in .json(["error": "no plan"], status: 403) }
        let outcome = await OpenCodeUsageLimits.go(environment: [:], home: home.path,
                                                   url: refused.url.appendingPathComponent("zen/go/v1/usage"))
        XCTAssertEqual(outcome, .leaveOut, "a key without a Go plan has no limits")
        let empty = try folder()
        let nothing = await OpenCodeUsageLimits.go(environment: [:], home: empty.path, url: url)
        XCTAssertEqual(nothing, .leaveOut)
    }

    func testV1EmptyInitialPartStreamsSubsequentDeltasAndRunningToolOutputAndScopesEventStream() async throws {
        let mock = try server(.v1)
        mock.route("POST", "/session") { _ in .json(["id": "ses_stream"]) }
        mock.route("POST", "/session/ses_stream/prompt_async") { _ in
            mock.later([
                ["type": "message.updated", "properties": ["info": ["id": "msg_1", "sessionID": "ses_stream", "role": "assistant"]]],
                // Empty initial reasoning and text parts followed by message.part.delta chunks.
                ["type": "message.part.updated", "properties": ["part": ["id": "p_r", "sessionID": "ses_stream", "messageID": "msg_1",
                                                                          "type": "reasoning", "text": ""]]],
                ["type": "message.part.delta", "properties": ["sessionID": "ses_stream", "messageID": "msg_1", "partID": "p_r",
                                                               "field": "text", "delta": "Checking files"]],
                ["type": "message.part.updated", "properties": ["part": ["id": "p_t", "sessionID": "ses_stream", "messageID": "msg_1",
                                                                          "type": "tool", "tool": "bash", "callID": "call_run",
                                                                          "state": ["status": "running", "input": ["command": "echo hi"],
                                                                                    "metadata": ["output": "hi\n"]]]]],
                ["type": "message.part.updated", "properties": ["part": ["id": "p_x", "sessionID": "ses_stream", "messageID": "msg_1",
                                                                          "type": "text", "text": ""]]],
                ["type": "message.part.delta", "properties": ["sessionID": "ses_stream", "messageID": "msg_1", "partID": "p_x",
                                                               "field": "text", "delta": "Hello "]],
                ["type": "message.part.delta", "properties": ["sessionID": "ses_stream", "messageID": "msg_1", "partID": "p_x",
                                                               "field": "text", "delta": "world!"]],
                ["type": "session.idle", "properties": ["sessionID": "ses_stream"]],
            ])
            return .noContent
        }
        let recorder = AgentRuntimeRecorder()
        let runtime = runtime(mock, recorder: recorder)
        try await runtime.send(text: "Stream it", model: nil, reasoningEffort: nil)
        try await wait("turn end") { recorder.statuses.last == .idle }

        XCTAssertEqual(mock.requests.first { $0.path == "/event" }?.query["directory"], "/tmp/project",
                       "SSE stream must scope to the repository directory")
        let transcript = recorder.transcript
        XCTAssertEqual(transcript["opencode-reasoning:p_r"]?.detail, "Checking files")
        XCTAssertEqual(transcript["opencode-text:p_x"]?.text, "Hello world!")
        XCTAssertEqual(transcript["opencode-tool:call_run"]?.tool?.output, "hi\n")
        let deltas = recorder.snapshot.compactMap { if case .textDelta(_, let text) = $0 { return text }; return nil }
        XCTAssertTrue(deltas.contains("world!"), "second chunk must stream as a textDelta")
    }
}

// MARK: Support

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}

private final class FakeRuntime: AgentSessionRuntime, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [String] = []
    private var _launches: [AgentLaunch] = []
    private var _access: AgentAccessMode?
    private var _interrupts = 0
    var resume: String?
    var provider: AgentChatProvider?
    var sent: [String] { lock.withLock { _sent } }
    var launches: [AgentLaunch] { lock.withLock { _launches } }
    var access: AgentAccessMode? { lock.withLock { _access } }
    var interrupts: Int { lock.withLock { _interrupts } }
    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws { lock.withLock { _sent.append(text) } }
    func approve(request: String, allow: Bool) async throws {}
    func setAccess(_ mode: AgentAccessMode) async throws { lock.withLock { _access = mode } }
    func interrupt() async throws { lock.withLock { _interrupts += 1 } }
    func stop() {}
    func prepare(_ launch: AgentLaunch) { lock.withLock { _launches.append(launch) } }
}

/// A loopback HTTP/1.1 server answering as `opencode serve`: `/global/health` (1.x) or
/// `/api/info` (2.x), its event stream as chunked Server-Sent Events, and routes tests add.
final class MockOpenCodeServer: @unchecked Sendable {
    struct Request: @unchecked Sendable {
        var method: String
        var path: String
        var query: [String: String]
        var headers: [String: String]
        var body: Data
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed])) as? [String: Any] ?? [:] }
    }

    struct Response {
        var status: Int
        var contentType: String
        var body: Data
        static func json(_ value: Any, status: Int = 200) -> Response {
            Response(status: status, contentType: "application/json",
                     body: (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])) ?? Data())
        }
        static let noContent = Response(status: 204, contentType: "application/json", body: Data())
    }

    let generation: OpenCodeGeneration
    let password: String?
    private let queue = DispatchQueue(label: "tab.mock-opencode")
    private let listener: NWListener
    private let lock = NSLock()
    private var routes: [String: (Request) -> Response] = [:]
    private var log: [Request] = []
    private var streams: [NWConnection] = []
    private var opened = 0
    private(set) var port: UInt16 = 0

    var url: URL { URL(string: "http://127.0.0.1:\(port)")! }
    var requests: [Request] { lock.withLock { log } }
    var streamCount: Int { lock.withLock { opened } }
    private var eventPath: String { generation.eventPath }

    init(generation: OpenCodeGeneration, password: String?) throws {
        self.generation = generation
        self.password = password
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        port = listener.port?.rawValue ?? 0
        if generation == .v2 {
            route("GET", "/api/info") { _ in .json(["version": "2.3.2", "pid": 4242]) }
        } else {
            route("GET", "/global/health") { _ in .json(["healthy": true, "version": "1.14.20"]) }
            // 1.x answers paths it doesn't know with its web app.
            route("GET", "/api/info") { _ in Response(status: 200, contentType: "text/html", body: Data("<html/>".utf8)) }
        }
    }

    func route(_ method: String, _ path: String, _ handler: @escaping (Request) -> Response) {
        lock.withLock { routes[method + " " + path] = handler }
    }

    /// Sends one event to every open stream.
    func emit(_ event: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: event) else { return }
        send(chunk: Data("data: ".utf8) + data + Data("\n\n".utf8))
    }

    /// Sends events shortly, after the request that prompts them has been answered.
    func later(_ events: [[String: Any]]) {
        let boxed = events.map { event in (try? JSONSerialization.data(withJSONObject: event)) ?? Data() }
        queue.asyncAfter(deadline: .now() + 0.05) { [self] in
            for data in boxed { send(chunk: Data("data: ".utf8) + data + Data("\n\n".utf8)) }
        }
    }

    func stop() {
        listener.cancel()
        let open = lock.withLock { () -> [NWConnection] in defer { streams = [] }; return streams }
        for connection in open { connection.cancel() }
    }

    private func send(chunk: Data) {
        let open = lock.withLock { streams }
        var framed = Data((String(chunk.count, radix: 16) + "\r\n").utf8)
        framed.append(chunk)
        framed.append(Data("\r\n".utf8))
        for connection in open { connection.send(content: framed, completion: .contentProcessed { _ in }) }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                self.handle(connection, request)
            } else if done || error != nil {
                connection.cancel()
            } else {
                self.read(connection, buffer)
            }
        }
    }

    private static func parse(_ buffer: Data) -> Request? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let start = lines.removeFirst().split(separator: " ")
        guard start.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = buffer[end.upperBound...]
        guard body.count >= length else { return nil }
        let components = URLComponents(string: String(start[1]))
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return Request(method: String(start[0]), path: components?.path ?? String(start[1]), query: query, headers: headers,
                       body: Data(body.prefix(length)))
    }

    private func handle(_ connection: NWConnection, _ request: Request) {
        lock.withLock { log.append(request) }
        if let password, request.path != "/zen/go/v1/usage",
           request.headers["authorization"] != "Basic " + Data("opencode:\(password)".utf8).base64EncodedString() {
            return respond(connection, Response(status: 401, contentType: "text/plain", body: Data()))
        }
        if request.method == "GET", request.path == eventPath {
            lock.withLock {
                streams.append(connection)
                opened += 1
            }
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nTransfer-Encoding: chunked\r\n\r\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            // The server says it is connected, as OpenCode does.
            send(chunk: Data("data: {\"type\":\"server.connected\",\"properties\":{}}\n\n".utf8))
            return
        }
        let handler = lock.withLock { routes[request.method + " " + request.path] }
        respond(connection, handler?(request) ?? .json(["message": "Not found"], status: 404))
    }

    private func respond(_ connection: NWConnection, _ response: Response) {
        let head = "HTTP/1.1 \(response.status) Status\r\nContent-Type: \(response.contentType)\r\n"
            + "Content-Length: \(response.body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + response.body, completion: .contentProcessed { _ in connection.cancel() })
    }
}

// MARK: Protected paths and revoking grants

extension OpenCodeRuntimeTests {
    func testProtectedEditsAndCommandsOfferNoStandingGrantAndFullAccessAllowsThem() async throws {
        let mock = try server(.v1)
        mock.route("POST", "/session") { _ in .json(["id": "ses_1"]) }
        func ask(_ id: String, _ permission: String, _ patterns: [String], _ metadata: [String: Any]) -> [String: Any] {
            ["type": "permission.asked", "properties": ["id": id, "sessionID": "ses_1", "permission": permission,
                                                         "patterns": patterns, "metadata": metadata]]
        }
        let events = [
            ask("per_1", "edit", [".git/config"], ["filepath": "/tmp/project/.git/config"]),
            ask("per_2", "bash", ["echo x >> ~/.zshrc"], ["command": "echo x >> ~/.zshrc"]),
            ask("per_3", "bash", ["ls"], ["command": "ls"]),
        ]
        mock.route("POST", "/session/ses_1/prompt_async") { _ in mock.later(events); return .noContent }
        for id in ["per_1", "per_2", "per_3"] { mock.route("POST", "/permission/\(id)/reply") { _ in .json(true) } }
        let recorder = AgentRuntimeRecorder()
        let runtime = runtime(mock, recorder: recorder)
        try await runtime.setAccess(.standard)
        try await runtime.send(text: "Work", model: nil, reasoningEffort: nil)
        try await wait("all three approvals shown in Ask") { approvals(recorder).filter { !$0.isComplete }.count == 3 }
        XCTAssertEqual(recorder.transcript["opencode-request:per_1"]?.approval?.decisions.map(\.kind), [.allowOnce, .decline])
        XCTAssertEqual(recorder.transcript["opencode-request:per_2"]?.approval?.decisions.map(\.kind), [.allowOnce, .decline])
        XCTAssertEqual(recorder.transcript["opencode-request:per_3"]?.approval?.decisions.map(\.kind), [.allowOnce, .allowForSession, .decline])

        try await runtime.setAccess(.fullAccess)
        try await wait("Full access approves every pending request") {
            ["per_1", "per_2", "per_3"].allSatisfy { id in mock.requests.contains { $0.path == "/permission/\(id)/reply" } }
        }
        runtime.stopAndWait(timeout: 1)
    }

    func testLoweringAccessEndsTheConversationsGrants() async throws {
        let mock = try server(.v1)
        mock.route("POST", "/session") { _ in .json(["id": "ses_1"]) }
        func ask(_ id: String) -> [String: Any] {
            ["type": "permission.asked", "properties": ["id": id, "sessionID": "ses_1", "permission": "bash",
                                                         "patterns": ["git status"], "metadata": ["command": "git status"]]]
        }
        mock.route("POST", "/session/ses_1/prompt_async") { _ in mock.later([ask("per_1")]); return .noContent }
        for id in ["per_1", "per_2", "per_3"] { mock.route("POST", "/permission/\(id)/reply") { _ in .json(true) } }
        let recorder = AgentRuntimeRecorder()
        let runtime = runtime(mock, recorder: recorder)
        try await runtime.send(text: "Check", model: nil, reasoningEffort: nil)
        try await wait("approval") { !approvals(recorder).isEmpty }
        try await runtime.decide(request: "opencode-request:per_1", decision: "session", answers: nil)
        mock.emit(ask("per_2"))
        try await wait("the grant answers it") { mock.requests.contains { $0.path == "/permission/per_2/reply" } }

        try await runtime.setAccess(.fullAccess)
        try await runtime.setAccess(.standard)
        mock.emit(ask("per_3"))
        try await wait("asked again") { recorder.transcript["opencode-request:per_3"]?.isComplete == false }
        XCTAssertFalse(mock.requests.contains { $0.path == "/permission/per_3/reply" }, "lowering access ended the grant")
        runtime.stopAndWait(timeout: 1)
    }
}
