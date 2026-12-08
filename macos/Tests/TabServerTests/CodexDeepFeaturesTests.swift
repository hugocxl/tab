import Foundation
import TabProtocol
import XCTest
@testable import TabServer

/// Codex's deeper app-server features: agents in threads of their own, background terminals,
/// service tiers, `additionalContext` and `thread/inject_items`, MCP servers, reset credits,
/// in-app sign-in and the `account/read` health probe.
final class CodexDeepFeaturesTests: XCTestCase {
    // MARK: Agents in their own threads

    private final class TrackerHarness {
        var requests: [(method: String, params: [String: Any])] = []
        var events: [AgentRuntimeEvent] = []
        var woken: [String] = []
        var answers: [String: [String: Any]] = [:]
        lazy var tracker: CodexSubagentTracker = {
            let tracker = CodexSubagentTracker(request: { [unowned self] method, params, completion in
                self.requests.append((method, params))
                completion(.success(self.answers[method] ?? [:]))
            }, emit: { [unowned self] in self.events.append($0) })
            tracker.root = "root"
            tracker.onDirectChildFinished = { [unowned self] in self.woken.append($0.thread) }
            return tracker
        }()
        var lists: [[AgentSubagent]] { events.compactMap { if case .subagents(let list) = $0 { return list }; return nil } }
        func steps(_ toolUseID: String) -> [AgentChatItem]? {
            events.reversed().lazy.compactMap { event -> [AgentChatItem]? in
                if case .subagentSteps(let id, let items) = event, id == toolUseID { return items }
                return nil
            }.first
        }
        func send(_ method: String, _ params: [String: Any]) {
            tracker.receive(["method": method, "params": params], source: nil)
        }
    }

    func testAgentThreadsFillTheirOwnStepsAndAskForAnUnannouncedModel() throws {
        let harness = TrackerHarness()
        harness.answers["thread/read"] = ["thread": ["id": "child", "model": "gpt-5.2-codex", "reasoningEffort": "high"]]
        let tracker = harness.tracker
        tracker.observe(item: ["id": "spawn", "type": "collabAgentToolCall", "receiverThreadIds": ["child"],
                               "prompt": "Explore the parser\nThen report"], thread: "root")
        XCTAssertEqual(harness.lists.last?.map(\.description), ["Explore the parser"])
        harness.send("turn/started", ["threadId": "child", "turn": ["id": "c1"]])
        let read = try XCTUnwrap(harness.requests.first { $0.method == "thread/read" })
        XCTAssertEqual(read.params["threadId"] as? String, "child")
        XCTAssertEqual(read.params["includeTurns"] as? Bool, false)
        XCTAssertNil(read.params["excludeTurns"])
        XCTAssertEqual(tracker.child("child")?.model, "gpt-5.2-codex")
        XCTAssertEqual(tracker.child("child")?.effort, "high")
        harness.send("item/started", ["threadId": "child", "turnId": "c1",
                                      "item": ["id": "cmd", "type": "commandExecution", "command": "rg parser", "status": "inProgress"]])
        harness.send("item/agentMessage/delta", ["threadId": "child", "turnId": "c1", "itemId": "msg", "delta": "Found "])
        harness.send("item/completed", ["threadId": "child", "turnId": "c1",
                                        "item": ["id": "msg", "type": "agentMessage", "text": "Found it"]])
        harness.send("model/rerouted", ["threadId": "child", "turnId": "c1", "toModel": "gpt-5.2-codex-mini"])
        harness.send("thread/settings/updated", ["threadId": "child", "threadSettings": ["reasoningEffort": "medium"]])
        XCTAssertEqual(tracker.child("child")?.model, "gpt-5.2-codex-mini")
        XCTAssertEqual(tracker.child("child")?.effort, "medium")
        let steps = try XCTUnwrap(harness.steps("spawn"))
        XCTAssertEqual(steps.map(\.id), ["cmd", "msg"])
        XCTAssertEqual(steps.last?.text, "Found it")
        harness.send("turn/completed", ["threadId": "child", "turn": ["id": "c1", "status": "completed"]])
        XCTAssertEqual(harness.lists.last?.first?.status, .completed)
        XCTAssertTrue(harness.steps("spawn")?.allSatisfy(\.isComplete) ?? false)
        XCTAssertEqual(harness.woken, ["child"], "A direct child that finished wakes the conversation")
        // A thread nobody started here is left alone.
        harness.send("turn/started", ["threadId": "stranger", "turn": ["id": "x"]])
        XCTAssertNil(tracker.child("stranger"))
    }

    func testSubAgentActivityStartsAndEndsAnAgent() {
        let harness = TrackerHarness()
        harness.tracker.observe(item: ["id": "act", "type": "subAgentActivity", "kind": "started",
                                       "agentThreadId": "worker", "agentPath": "root/explorer"], thread: "root")
        XCTAssertEqual(harness.lists.last?.first?.description, "root/explorer")
        XCTAssertEqual(harness.lists.last?.first?.toolUseID, "act")
        harness.tracker.observe(item: ["id": "act2", "type": "subAgentActivity", "kind": "interrupted", "agentThreadId": "worker"],
                                thread: "root")
        XCTAssertEqual(harness.lists.last?.first?.status, .stopped)
        harness.tracker.beginTurn()
        XCTAssertEqual(harness.lists.last?.count, 0, "Finished agents leave with the next message")
    }

    func testStopInterruptsEveryDescendantAndLateTurns() {
        let harness = TrackerHarness()
        let tracker = harness.tracker
        tracker.observe(item: ["id": "a", "type": "collabAgentToolCall", "receiverThreadIds": ["child"], "model": "m"], thread: "root")
        tracker.observe(item: ["id": "b", "type": "collabAgentToolCall", "receiverThreadIds": ["grandchild"], "model": "m"], thread: "child")
        tracker.observe(item: ["id": "c", "type": "collabAgentToolCall", "receiverThreadIds": ["late"], "model": "m"], thread: "grandchild")
        harness.send("turn/started", ["threadId": "child", "turn": ["id": "t1"]])
        harness.send("turn/started", ["threadId": "grandchild", "turn": ["id": "t2"]])
        XCTAssertEqual(tracker.descendants(of: "root"), ["child", "grandchild", "late"])
        XCTAssertEqual(tracker.interruptDescendants(of: "root"), 2)
        var interrupts = harness.requests.filter { $0.method == "turn/interrupt" }.map { $0.params["threadId"] as? String }
        XCTAssertEqual(interrupts, ["child", "grandchild"])
        // A turn that starts after its ancestor stopped is stopped too, and wakes nobody.
        harness.send("turn/started", ["threadId": "late", "turn": ["id": "t3"]])
        interrupts = harness.requests.filter { $0.method == "turn/interrupt" }.map { $0.params["threadId"] as? String }
        XCTAssertEqual(interrupts.last ?? nil, "late")
        harness.send("turn/completed", ["threadId": "child", "turn": ["id": "t1", "status": "interrupted"]])
        XCTAssertTrue(harness.woken.isEmpty)
        tracker.beginTurn()
        XCTAssertTrue(tracker.stopped.isEmpty)
    }

    /// The runtime routes an agent's thread to its steps, never its own transcript, and wakes
    /// the conversation when a direct agent finishes after the turn ended.
    func testChildThreadsRouteToSubagentsAndWakeAnIdleConversation() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"id":1,"result":{}}'
        take
        take
        emit '{"id":2,"result":{"thread":{"id":"thread"}}}'
        take
        emit '{"id":3,"result":{"turn":{"id":"one"}}}'
        emit '{"method":"turn/started","params":{"threadId":"thread","turn":{"id":"one"}}}'
        emit '{"method":"item/started","params":{"threadId":"thread","turnId":"one","item":{"id":"spawn","type":"collabAgentToolCall","tool":"spawnAgent","status":"inProgress","receiverThreadIds":["child"],"prompt":"Explore the parser","agentsStates":{}}}}'
        emit '{"method":"turn/started","params":{"threadId":"child","turn":{"id":"c1"}}}'
        take
        emit '{"id":4,"result":{"thread":{"id":"child","model":"gpt-5.2-codex","reasoningEffort":"high"}}}'
        emit '{"method":"item/agentMessage/delta","params":{"threadId":"child","turnId":"c1","itemId":"child-msg","delta":"Found"}}'
        emit '{"method":"item/completed","params":{"threadId":"child","turnId":"c1","item":{"id":"child-msg","type":"agentMessage","text":"Found it"}}}'
        emit '{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"one","status":"completed"}}}'
        emit '{"method":"turn/completed","params":{"threadId":"child","turn":{"id":"c1","status":"completed"}}}'
        take
        emit '{"id":5,"result":{"turn":{"id":"two"}}}'
        emit '{"method":"turn/started","params":{"threadId":"thread","turn":{"id":"two"}}}'
        emit '{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"two","status":"completed"}}}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.codex, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.send(text: "Go", model: "gpt-5", reasoningEffort: .medium)
        try await waitFor { recorder.messages.contains("two") }
        try await waitFor { recorder.statuses.last == .idle }
        XCTAssertNil(recorder.transcript["child-msg"], "An agent's message stays out of the conversation's transcript")
        let steps = recorder.snapshot.compactMap { event -> [AgentChatItem]? in
            if case .subagentSteps("spawn", let items) = event { return items }
            return nil
        }.last
        XCTAssertEqual(steps?.first?.text, "Found it")
        let agent = try XCTUnwrap(recorder.subagentLists.last?.first)
        XCTAssertEqual(agent.status, .completed)
        XCTAssertEqual(agent.id, "child")
        XCTAssertTrue(recorder.snapshot.contains { if case .providerTurn = $0 { return true }; return false })
        let starts = try fixture.messages().filter { $0["method"] as? String == "turn/start" }
        XCTAssertEqual(starts.count, 2)
        let wake = ((starts.last?["params"] as? [String: Any])?["input"] as? [[String: Any]])?.first?["text"] as? String
        XCTAssertTrue(wake?.contains("Explore the parser") ?? false, wake ?? "")
    }

    // MARK: Background terminals

    func testBackgroundCommandsOutliveTheirTurnUntilStopped() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"id":1,"result":{}}'
        take
        take
        emit '{"id":2,"result":{"thread":{"id":"thread"}}}'
        take
        emit '{"id":3,"result":{"turn":{"id":"one"}}}'
        emit '{"method":"turn/started","params":{"threadId":"thread","turn":{"id":"one"}}}'
        emit '{"method":"item/started","params":{"threadId":"thread","turnId":"one","item":{"id":"server","type":"commandExecution","command":"npm run dev","status":"inProgress","processId":"p1"}}}'
        emit '{"method":"item/started","params":{"threadId":"thread","turnId":"one","item":{"id":"gone","type":"commandExecution","command":"sleep 1","status":"inProgress","processId":"p2"}}}'
        emit '{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"one","status":"completed"}}}'
        take
        emit '{"id":4,"result":{"data":[{"processId":"p1","command":"npm run dev"}],"nextCursor":null}}'
        take
        emit '{"id":5,"result":{"terminated":true}}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.codex, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.send(text: "Serve", model: "gpt-5", reasoningEffort: .medium)
        try await waitFor { recorder.statuses.last == .idle && recorder.transcript["gone"]?.isComplete == true }
        XCTAssertEqual(recorder.transcript["gone"]?.workContext?.sourceStatus, "cancelled", "Its terminal ended without a result")
        XCTAssertEqual(recorder.transcript["server"]?.isComplete, false, "A live terminal keeps its command running")
        let list = try XCTUnwrap(try fixture.messages().first { $0["method"] as? String == "thread/backgroundTerminals/list" })
        XCTAssertEqual((list["params"] as? [String: Any])?["threadId"] as? String, "thread")
        try await runtime.interrupt()
        try await waitFor { recorder.transcript["server"]?.isComplete == true }
        XCTAssertEqual(recorder.transcript["server"]?.tool?.status, .interrupted)
        try await waitFor { ((try? fixture.messages()) ?? []).contains { $0["method"] as? String == "thread/backgroundTerminals/terminate" } }
        let terminates = try fixture.messages().filter { $0["method"] as? String == "thread/backgroundTerminals/terminate" }
            .compactMap { ($0["params"] as? [String: Any])?["processId"] as? String }
        XCTAssertEqual(terminates, ["p1"], "Only the terminal still running is stopped")
    }

    func testBackgroundTerminalBookkeeping() {
        var terminals = CodexBackgroundTerminals()
        terminals.track(threadID: "t", processID: "1", itemID: "a")
        terminals.track(threadID: "t", processID: "2", itemID: "b")
        terminals.track(threadID: "child", processID: "3", itemID: "c")
        terminals.reconcile(threadID: "t", live: ["2"])
        terminals.ended(itemID: "c")
        XCTAssertEqual(terminals.takeAll(), [.init(threadID: "t", processID: "2")])
        XCTAssertTrue(terminals.isEmpty)
        let page = CodexBackgroundTerminals.page(["data": [["processId": "9"], ["processId": 10]], "nextCursor": "next"])
        XCTAssertEqual(page.processIDs, ["9", "10"])
        XCTAssertEqual(page.next, "next")
        XCTAssertNil(CodexBackgroundTerminals.page(["data": [], "nextCursor": ""]).next)
    }

    // MARK: Service tiers

    func testServiceTiersComeFromTheModelCatalogAndConfig() {
        let model: [String: Any] = ["model": "gpt-5.5", "defaultServiceTier": "default",
            "serviceTiers": [["id": "fast", "name": "Fast", "description": "Quicker answers"], ["id": "ultrafast", "name": "Ultrafast", "description": ""]]]
        XCTAssertEqual(CodexServiceTier.tiers(model).map(\.id), ["fast", "ultrafast"])
        XCTAssertEqual(CodexServiceTier.tiers(["additionalSpeedTiers": ["priority_fast"]]).map(\.name), ["Priority Fast"])
        XCTAssertEqual(CodexServiceTier.defaultTier(model), "default")
        XCTAssertEqual(CodexServiceTier.configured(["service_tier": "fast"]), "fast")
        XCTAssertEqual(CodexServiceTier.resolve(chosen: nil, configured: "fast", model: model), "fast")
        XCTAssertEqual(CodexServiceTier.resolve(chosen: "ultrafast", configured: "fast", model: model), "ultrafast")
        XCTAssertNil(CodexServiceTier.resolve(chosen: "turbo", configured: nil, model: model), "A model only gets a tier it offers")
        XCTAssertEqual(CodexServiceTier.resolve(chosen: "turbo", configured: nil, model: nil), "turbo")
        XCTAssertEqual(CodexServiceTier.updated(["threadSettings": ["serviceTier": "fast"]]), .some("fast"))
        XCTAssertTrue(CodexServiceTier.updated(["threadSettings": ["model": "x"]]) == nil)
        XCTAssertTrue(CodexServiceTier.settingsUpdate(threadID: "t", tier: nil)["serviceTier"] is NSNull)
    }

    func testServiceTierGoesWithTurnsAndChangesLiveBeforeSteering() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"id":1,"result":{}}'
        take
        take
        emit '{"id":2,"result":{"thread":{"id":"thread"}}}'
        take
        emit '{"id":3,"result":{"turn":{"id":"one"}}}'
        emit '{"method":"turn/started","params":{"threadId":"thread","turn":{"id":"one"}}}'
        take
        emit '{"id":4,"result":{}}'
        emit '{"method":"thread/settings/updated","params":{"threadId":"thread","threadSettings":{"serviceTier":"flex"}}}'
        take
        emit '{"id":5,"result":{}}'
        take
        emit '{"id":6,"result":{}}'
        emit '{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"one","status":"completed"}}}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.codex, recorder: recorder)
        runtime.prepare(AgentLaunch(serviceTier: "fast"))
        defer { runtime.stop() }
        try await runtime.send(text: "Go", model: "gpt-5", reasoningEffort: .medium)
        try await waitFor { ((try? fixture.messages()) ?? []).count >= 4 }
        try await Task.sleep(for: .milliseconds(100))
        try await runtime.setServiceTier("ultrafast")
        try await Task.sleep(for: .milliseconds(100))
        try await runtime.steer(text: "Also this", attachments: [])
        try await waitFor { recorder.statuses.last == .idle }
        let messages = try fixture.messages()
        let start = try XCTUnwrap(messages.first { $0["method"] as? String == "turn/start" }?["params"] as? [String: Any])
        XCTAssertEqual(start["serviceTier"] as? String, "fast")
        XCTAssertEqual(messages.compactMap { $0["method"] as? String }.suffix(3),
                       ["thread/settings/update", "thread/settings/update", "turn/steer"])
        let updates = messages.filter { $0["method"] as? String == "thread/settings/update" }
            .compactMap { ($0["params"] as? [String: Any])?["serviceTier"] as? String }
        XCTAssertEqual(updates, ["ultrafast", "ultrafast"], "Codex reported another tier, so the steer sets it again first")
    }

    // MARK: additionalContext and thread/inject_items

    func testContextValuesAreChunkedStrictlyUnderCodexsCap() throws {
        let line = String(repeating: "é", count: 150) + "\n" // 301 bytes
        let long = String(repeating: line, count: 40)        // 12,040 bytes
        let parts = CodexContextInjection.chunks(long)
        XCTAssertGreaterThan(parts.count, 3)
        XCTAssertTrue(parts.allSatisfy { $0.utf8.count < CodexContextInjection.valueMaxBytes })
        XCTAssertEqual(parts.joined(), long, "Nothing is lost or split inside a character")
        XCTAssertTrue(parts.dropLast().allSatisfy { $0.hasSuffix("\n") }, "Parts end at line breaks")
        let unbroken = String(repeating: "🙂", count: 3000)
        XCTAssertTrue(CodexContextInjection.chunks(unbroken).allSatisfy { $0.utf8.count < 4000 && !$0.isEmpty })
        XCTAssertEqual(CodexContextInjection.chunks(unbroken).joined(), unbroken)

        let context = try XCTUnwrap(CodexContextInjection.additionalContext([
            .init(key: "tab_runtime", value: long),
            .init(key: "notes", kind: .untrusted, value: "From an MCP server"),
            .init(key: "empty", value: "  ")]))
        XCTAssertNil(context["tab_runtime"])
        XCTAssertNotNil(context["tab_runtime_01"])
        XCTAssertNil(context["empty"])
        XCTAssertEqual((context["notes"] as? [String: Any])?["kind"] as? String, "untrusted")
        for value in context.values {
            XCTAssertLessThan(((value as? [String: Any])?["value"] as? String)?.utf8.count ?? .max, 4000)
        }
        let items = CodexContextInjection.injectItems(context)
        XCTAssertEqual(items.first?["role"] as? String, "user", "Untrusted text is quoted user input")
        XCTAssertTrue((((items.first?["content"] as? [[String: Any]])?.first)?["text"] as? String)?.hasPrefix("<external_notes>") ?? false)
        XCTAssertEqual(items.dropFirst().compactMap { $0["role"] as? String }.allSatisfy { $0 == "developer" }, true)
    }

    func testCompactionDropsContextOnlyBefore0171() {
        XCTAssertEqual(CodexContextInjection.version(userAgent: "tab/0.170.2 (Mac OS 27.0; arm64)"), "0.170.2")
        XCTAssertNil(CodexContextInjection.version(userAgent: "no version"))
        XCTAssertTrue(CodexContextInjection.compactionDropsContext(version: "0.170.2"))
        XCTAssertFalse(CodexContextInjection.compactionDropsContext(version: "0.171.0"))
        XCTAssertFalse(CodexContextInjection.compactionDropsContext(version: "1.0.0"))
        XCTAssertTrue(CodexContextInjection.compactionDropsContext(version: nil))
    }

    func testHandedOffHistoryAndCompactedContextAreInjected() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"id":1,"result":{"userAgent":"tab/0.170.0 (Mac OS 27.0; arm64)"}}'
        take
        take
        emit '{"id":2,"result":{"thread":{"id":"thread"}}}'
        take
        emit '{"id":3,"result":{}}'
        take
        emit '{"id":4,"result":{"turn":{"id":"one"}}}'
        emit '{"method":"turn/started","params":{"threadId":"thread","turn":{"id":"one"}}}'
        emit '{"method":"item/completed","params":{"threadId":"thread","turnId":"one","item":{"id":"compact","type":"contextCompaction"}}}'
        emit '{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"one","status":"completed"}}}'
        take
        emit '{"id":5,"result":{}}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.codex, recorder: recorder)
        let instructions = String(repeating: "You run inside Tab.\n", count: 500)
        runtime.prepare(AgentLaunch(instructions: instructions, injectHistory: [
            .init(role: .user, text: "Fix the parser"), .init(role: .assistant, text: "Fixed it.")]))
        defer { runtime.stop() }
        try await runtime.send(text: "Carry on", model: "gpt-5", reasoningEffort: .medium)
        try await waitFor { ((try? fixture.messages()) ?? []).filter { $0["method"] as? String == "thread/inject_items" }.count == 2 }
        let messages = try fixture.messages()
        XCTAssertEqual(messages.compactMap { $0["method"] as? String },
                       ["initialize", "initialized", "thread/start", "thread/inject_items", "turn/start", "thread/inject_items"])
        let history = try XCTUnwrap((messages[3]["params"] as? [String: Any])?["items"] as? [[String: Any]])
        XCTAssertEqual(history.compactMap { $0["role"] as? String }, ["user", "assistant"])
        let context = try XCTUnwrap((messages[4]["params"] as? [String: Any])?["additionalContext"] as? [String: Any])
        XCTAssertEqual(context.keys.sorted().first, "tab_runtime_01")
        XCTAssertTrue(context.values.allSatisfy { (($0 as? [String: Any])?["value"] as? String)?.utf8.count ?? .max < 4000 })
        let restored = try XCTUnwrap((messages[5]["params"] as? [String: Any])?["items"] as? [[String: Any]])
        XCTAssertEqual(restored.count, context.count)
        XCTAssertTrue(restored.allSatisfy { $0["role"] as? String == "developer" })
    }

    // MARK: MCP servers

    func testMcpStartupProgressAndFailuresAreToldOnce() {
        var servers = CodexMcpServers()
        XCTAssertEqual(servers.startupStatus(["threadId": "t", "name": "docs", "status": "starting"])?.activity, "Starting MCP servers: docs")
        _ = servers.startupStatus(["threadId": "t", "name": "github", "status": "starting"])
        XCTAssertEqual(servers.activity, "Starting MCP servers: docs, github")
        let failed = servers.startupStatus(["threadId": "t", "name": "docs", "status": "failed",
                                            "error": "needs auth; run codex mcp login docs", "failureReason": "reauthenticationRequired"])
        XCTAssertEqual(failed?.failure?.needsSignIn, true)
        XCTAssertEqual(failed?.activity, "Starting MCP servers: github")
        XCTAssertNil(servers.startupStatus(["threadId": "t", "name": "docs", "status": "failed"])?.failure, "Told once")
        XCTAssertNil(servers.startupStatus(["threadId": "t", "name": "github", "status": "ready"])?.activity)
        _ = servers.startupStatus(["threadId": "t", "name": "docs", "status": "ready"])
        XCTAssertNotNil(servers.startupStatus(["threadId": "t", "name": "docs", "status": "failed"])?.failure, "Told again after it started")
        XCTAssertTrue(CodexMcpServers.notice(.init(server: "docs", message: "x", needsSignIn: true)).text.contains("sign in"))
    }

    func testPinnedStdioServersReloadTheThreadWhenOneLeavesTheConfig() {
        var servers = CodexMcpServers()
        let both: [String: Any] = ["mcp_servers": ["fs": ["command": "npx"], "web": ["url": "https://example.com/mcp"],
                                                   "off": ["command": "x", "enabled": false]]]
        XCTAssertEqual(CodexMcpServers.stdioServers(both), ["fs"])
        servers.pin(thread: "t", config: both)
        XCTAssertFalse(servers.needsFreshLoad(thread: "t", config: both))
        XCTAssertTrue(servers.needsFreshLoad(thread: "t", config: ["mcp_servers": [String: Any]()]))
        XCTAssertFalse(servers.needsFreshLoad(thread: "t", config: ["mcp_servers": [String: Any]()]), "Pinned anew")
        let page = CodexMcpServers.statuses(["data": [["name": "docs", "status": "ready", "authStatus": "oAuth", "tools": ["a": 1, "b": 2]],
                                                      ["name": "gh", "authStatus": "notLoggedIn"]], "nextCursor": "c"])
        XCTAssertEqual(page.statuses.map(\.tools), [2, 0])
        XCTAssertEqual(page.statuses.map(\.authenticated), [true, false])
        XCTAssertEqual(page.next, "c")
    }

    func testMcpStartupStatusListSignInAndReload() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"id":1,"result":{}}'
        take
        take
        emit '{"id":2,"result":{"thread":{"id":"thread"}}}'
        take
        emit '{"id":3,"result":{"turn":{"id":"one"}}}'
        emit '{"method":"mcpServer/startupStatus/updated","params":{"threadId":"thread","name":"docs","status":"starting"}}'
        emit '{"method":"mcpServer/startupStatus/updated","params":{"threadId":"thread","name":"docs","status":"failed","error":"connection refused"}}'
        emit '{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"one","status":"completed"}}}'
        take
        emit '{"id":4,"result":{"data":[{"name":"docs","status":"failed","authStatus":"notLoggedIn","tools":{}}],"nextCursor":null}}'
        take
        emit '{"id":5,"result":{"authorizationUrl":"https://auth.example.com/authorize?x=1"}}'
        take
        emit '{"id":6,"result":{}}'
        emit '{"method":"mcpServer/oauthLogin/completed","params":{"name":"docs","success":true}}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.codex, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.send(text: "Go", model: "gpt-5", reasoningEffort: .medium)
        try await waitFor { recorder.statuses.last == .idle }
        XCTAssertEqual(recorder.activities.compactMap { $0?.kind }.first, .starting)
        XCTAssertNil(recorder.activities.last ?? nil, "Starting ends once no server is starting")
        XCTAssertEqual(recorder.transcript["codex-mcp-startup-docs"]?.detail, "connection refused")
        let statuses = try await runtime.mcpServerStatuses()
        XCTAssertEqual(statuses.map(\.name), ["docs"])
        XCTAssertEqual(statuses.first?.authenticated, false)
        let url = try await runtime.startMcpSignIn("docs")
        XCTAssertEqual(url.host, "auth.example.com")
        let waiter = Task { try await runtime.waitForMcpSignIn("docs") }
        try await Task.sleep(for: .milliseconds(100))
        try await runtime.reloadMcpServers()
        let signedIn = try await waiter.value
        XCTAssertTrue(signedIn)
        let methods = try fixture.messages().compactMap { $0["method"] as? String }
        XCTAssertEqual(methods.suffix(3), ["mcpServerStatus/list", "mcpServer/oauth/login", "config/mcpServer/reload"])
        try await waitFor { recorder.transcript.values.contains { $0.text == "Signed in to MCP server docs." } }
    }

    // MARK: Reset credits

    func testResetCreditsAreReadFromTheRateLimitReading() {
        let credits = CodexResetCredits(["rateLimitResetCredits": ["availableCount": 2, "credits": [
            ["status": "available", "expiresAt": 1_900_000_000], ["status": "available", "expiresAt": 1_800_000_000],
            ["status": "redeemed", "expiresAt": 1_700_000_000]]]])
        XCTAssertEqual(credits, CodexResetCredits(availableCount: 2, nextExpiresAt: Date(timeIntervalSince1970: 1_800_000_000)))
        XCTAssertEqual(CodexResetCredits(["rateLimitResetCredits": ["availableCount": -1, "credits": NSNull()]])?.availableCount, 0)
        XCTAssertNil(CodexResetCredits(["rateLimits": [:]]))
    }

    private final class KeyLog: @unchecked Sendable {
        private let lock = NSLock()
        private var keys: [String] = []
        private var running = 0
        private(set) var overlapped = false
        func begin(_ key: String) {
            lock.withLock {
                keys.append(key)
                running += 1
                if running > 1 { overlapped = true }
            }
        }
        func end() { lock.withLock { running -= 1 } }
        var all: [String] { lock.withLock { keys } }
    }

    func testRedemptionsKeepTheirKeyUntilSettledAndRunOneAtATime() async throws {
        let counter = KeyLog()
        let made = KeyLog()
        let coordinator = AgentResetCreditCoordinator(makeKey: {
            let key = "key-\(made.all.count + 1)"
            made.begin(key); made.end()
            return key
        })
        // A timeout may have spent the credit: the retry reuses the key.
        do {
            _ = try await coordinator.redeem(account: "/home/codex") { key in
                counter.begin(key); defer { counter.end() }
                throw AgentRuntimeError("Codex did not answer in time.")
            }
            XCTFail("The timeout is reported")
        } catch {}
        let pending = await coordinator.pendingKey(account: "/home/codex")
        XCTAssertEqual(pending, "key-1")
        let outcome = try await coordinator.redeem(account: "/home/codex") { key in
            counter.begin(key); defer { counter.end() }
            return .reset
        }
        XCTAssertEqual(outcome, .reset)
        XCTAssertEqual(counter.all, ["key-1", "key-1"])
        let cleared = await coordinator.pendingKey(account: "/home/codex")
        XCTAssertNil(cleared)
        // An error Codex answered with settles the key.
        _ = try? await coordinator.redeem(account: "/home/codex") { _ in throw CodexRequestError(code: -32600, message: "refused") }
        let settled = await coordinator.pendingKey(account: "/home/codex")
        XCTAssertNil(settled)

        // Siblings sharing the account never redeem at once.
        let concurrent = KeyLog()
        try await withThrowingTaskGroup(of: AgentResetCreditCoordinator.Outcome.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    try await coordinator.redeem(account: "/shared") { key in
                        concurrent.begin(key)
                        try? await Task.sleep(for: .milliseconds(20))
                        concurrent.end()
                        return .nothingToReset
                    }
                }
            }
            for try await outcome in group { XCTAssertEqual(outcome, .nothingToReset) }
        }
        XCTAssertFalse(concurrent.overlapped)
        XCTAssertEqual(Set(concurrent.all).count, 4, "Each settled redemption gets a key of its own")
    }

    private final class Sleeps: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [TimeInterval] = []
        private var reads = 0
        func sleep(_ value: TimeInterval) { lock.withLock { values.append(value) } }
        func read() -> Int { lock.withLock { reads += 1; return reads } }
        var all: [TimeInterval] { lock.withLock { values } }
    }

    func testAResetIsConfirmedWithBackoff() async {
        let before = Date(timeIntervalSince1970: 1000)
        let slow = Sleeps()
        let confirmed = await AgentResetCreditCoordinator.confirm(.reset, before: before, sleep: { slow.sleep($0) }) {
            slow.read() < 3 ? AgentUsageLimitsReading(checkedAt: before, failed: false)
                : AgentUsageLimitsReading(checkedAt: before.addingTimeInterval(5), failed: false)
        }
        XCTAssertTrue(confirmed)
        XCTAssertEqual(slow.all, [1, 2])
        let never = Sleeps()
        let unconfirmed = await AgentResetCreditCoordinator.confirm(.reset, before: before, sleep: { never.sleep($0) }) {
            _ = never.read()
            return AgentUsageLimitsReading(checkedAt: before.addingTimeInterval(9), failed: true)
        }
        XCTAssertFalse(unconfirmed, "A failed read leaves the stale limits, so it isn't a confirmation")
        XCTAssertEqual(never.all, [1, 2, 4], "Three retries from one second")
        let nothing = await AgentResetCreditCoordinator.confirm(.nothingToReset, before: before, sleep: { _ in }) { nil }
        XCTAssertTrue(nothing)
    }

    func testTheUsageServiceRedeemsAndConfirmsTheNewLimits() async throws {
        let used = KeyLog()
        let service = AgentUsageLimitsService(
            providers: { [.builtIn(.codex)] },
            probe: { _ in AgentUsageLimits(provider: .codex, providerId: "codex",
                                           windows: [.init(id: "primary", kind: .session, label: "Session", usedPercent: 0)], checkedAt: Date()) },
            coordinator: AgentResetCreditCoordinator(),
            consumer: { config, key in
                used.begin(config.id + ":" + key); used.end()
                return .reset
            },
            confirmationDelays: [0, 0, 0], sleep: { _ in })
        _ = await service.handle(.init())
        try await Task.sleep(for: .milliseconds(10))
        let outcome = try await service.redeemResetCredit(providerID: "codex")
        XCTAssertEqual(outcome, .reset)
        XCTAssertEqual(used.all.count, 1)
        XCTAssertTrue(used.all.first?.hasPrefix("codex:") ?? false)
        do {
            _ = try await AgentUsageLimitsService(providers: { [.builtIn(.claude)] }).redeemResetCredit(providerID: "claude")
            XCTFail("Only Codex has reset credits")
        } catch {}
    }

    // MARK: Sign-in

    private final class FakeCodex: CodexAppServerConnection, @unchecked Sendable {
        private let lock = NSLock()
        var answers: [String: Result<[String: Any], Error>] = [:]
        var notifications: [(String, [String: Any])] = []
        private(set) var requests: [(String, [String: Any])] = []
        private(set) var closed = false
        func request(_ method: String, params: CodexJSON, timeout: TimeInterval) async throws -> CodexJSON {
            let answer = lock.withLock { () -> Result<[String: Any], Error>? in
                requests.append((method, params.object))
                return answers[method]
            }
            return CodexJSON(object: try (answer ?? .success([:])).get())
        }
        func notification(_ method: String, timeout: TimeInterval,
                          matching: @escaping @Sendable ([String: Any]) -> Bool) async throws -> CodexJSON {
            let found = lock.withLock { notifications.first { $0.0 == method && matching($0.1) } }
            guard let found else { throw AgentRuntimeError("Codex did not finish in time.") }
            return CodexJSON(object: found.1)
        }
        func close() { lock.withLock { closed = true } }
        var methods: [String] { lock.withLock { requests.map(\.0) } }
        func params(_ method: String) -> [String: Any]? { lock.withLock { requests.last { $0.0 == method }?.1 } }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    func testBrowserSignInFinishesWhenCodexSaysSo() async throws {
        let codex = FakeCodex()
        codex.answers["account/login/start"] = .success(["type": "chatgpt", "loginId": "L1", "authUrl": "https://auth.openai.com/oauth?x=1"])
        codex.answers["account/read"] = .success(["account": ["type": "chatgpt", "email": "me@example.com", "planType": "plus"],
                                                  "requiresOpenaiAuth": true])
        codex.notifications = [("account/login/completed", ["loginId": "other", "success": false]),
                               ("account/login/completed", ["loginId": "L1", "success": true])]
        let changed = Counter()
        let service = CodexCliAuthService(connect: { codex }, onChanged: { changed.bump() })
        let challenge = try await service.start(CodexCliAuthService.chatgptMethod(remote: false))
        XCTAssertEqual(challenge, .browser(url: URL(string: "https://auth.openai.com/oauth?x=1")!, loginID: "L1"))
        XCTAssertEqual(codex.params("account/login/start")?["type"] as? String, "chatgpt")
        let reading = try await service.waitForCompletion(loginID: "L1")
        XCTAssertEqual(reading.account, "ChatGPT Plus")
        XCTAssertEqual(reading.email, "me@example.com")
        XCTAssertEqual(changed.count, 1)
        XCTAssertTrue(codex.closed)
    }

    func testDeviceCodeSignInForARemoteMacAndItsRefusal() async throws {
        let codex = FakeCodex()
        codex.answers["account/login/start"] = .success(["type": "chatgptDeviceCode", "loginId": "D1",
                                                         "verificationUrl": "https://auth.openai.com/codex/device", "userCode": " ABCD-1234 "])
        let service = CodexCliAuthService(connect: { codex })
        XCTAssertEqual(CodexCliAuthService.chatgptMethod(remote: true), .chatgptDeviceCode)
        let challenge = try await service.start(.chatgptDeviceCode)
        XCTAssertEqual(challenge, .deviceCode(url: URL(string: "https://auth.openai.com/codex/device")!, userCode: "ABCD-1234", loginID: "D1"))
        XCTAssertEqual(codex.params("account/login/start")?["type"] as? String, "chatgptDeviceCode")
        await service.cancel(loginID: "D1")
        XCTAssertEqual(codex.params("account/login/cancel")?["loginId"] as? String, "D1")

        let refusing = FakeCodex()
        refusing.answers["account/login/start"] = .failure(CodexRequestError(code: -32600, message: "device code login is not enabled for this workspace"))
        do {
            _ = try await CodexCliAuthService(connect: { refusing }).start(.chatgptDeviceCode)
            XCTFail("Refused")
        } catch { XCTAssertEqual((error as? ServiceError)?.message, CodexCliAuthService.deviceCodeDisabled) }
        XCTAssertTrue(CodexCliAuthService.isDeviceCodeDisabled("DEVICE_CODE_DISABLED"))
        XCTAssertTrue(CodexCliAuthService.isDeviceCodeDisabled("Device code request failed with status 404"))
        XCTAssertFalse(CodexCliAuthService.isDeviceCodeDisabled("network unreachable"))

        let failing = FakeCodex()
        failing.answers["account/login/start"] = .success(["type": "chatgpt", "loginId": "L2", "authUrl": "https://auth.openai.com/x"])
        failing.notifications = [("account/login/completed", ["loginId": "L2", "success": false, "error": "device code request failed with status 403"])]
        let flaky = CodexCliAuthService(connect: { failing })
        _ = try await flaky.start(.chatgpt)
        do {
            _ = try await flaky.waitForCompletion(loginID: "L2")
            XCTFail("Failed sign-in")
        } catch { XCTAssertEqual((error as? ServiceError)?.message, CodexCliAuthService.deviceCodeDisabled) }
    }

    func testApiKeySignInAndLogout() async throws {
        let codex = FakeCodex()
        codex.answers["account/read"] = .success(["account": ["type": "apiKey"], "requiresOpenaiAuth": true])
        let changed = Counter()
        let service = CodexCliAuthService(connect: { codex }, onChanged: { changed.bump() })
        let challenge = try await service.start(.apiKey(" sk-test "))
        XCTAssertEqual(challenge, .signedIn(CodexAccountReading(kind: .apiKey)))
        XCTAssertEqual(codex.params("account/login/start")?["apiKey"] as? String, "sk-test")
        try await service.logout()
        XCTAssertEqual(codex.methods.last, "account/logout")
        XCTAssertEqual(changed.count, 2)

        let refusing = FakeCodex()
        refusing.answers["account/login/start"] = .failure(CodexRequestError(code: 1, message: "invalid key sk-secret"))
        do {
            _ = try await CodexCliAuthService(connect: { refusing }).start(.apiKey("sk-secret"))
            XCTFail("Refused")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("sk-secret"), "The key never reaches a message")
            XCTAssertEqual((error as? ServiceError)?.message, "Codex did not accept the API key.")
        }
        do {
            _ = try await CodexCliAuthService(connect: { FakeCodex() }).start(.apiKey("  "))
            XCTFail("Empty")
        } catch { XCTAssertEqual((error as? ServiceError)?.message, "Enter an OpenAI API key.") }
    }

    // MARK: account/read health and auth.json

    func testAccountReadNamesEverySignIn() {
        XCTAssertEqual(CodexAccountReading(["account": ["type": "chatgpt", "email": "a@b.c", "planType": "pro"], "requiresOpenaiAuth": true])?.account,
                       "ChatGPT Pro 200")
        XCTAssertEqual(CodexAccountReading(["account": ["type": "apiKey"], "requiresOpenaiAuth": true])?.account, "OpenAI API key")
        XCTAssertEqual(CodexAccountReading(["account": ["type": "amazonBedrock"], "requiresOpenaiAuth": false])?.account, "Amazon Bedrock")
        XCTAssertEqual(CodexAccountReading(["account": ["type": "gcp"], "requiresOpenaiAuth": false])?.account, "Google Cloud")
        let custom = CodexAccountReading(["account": NSNull(), "requiresOpenaiAuth": false])
        XCTAssertEqual(custom?.kind, .custom)
        XCTAssertEqual(custom?.auth, .signedIn, "A custom provider needs no OpenAI sign-in")
        let signedOut = CodexAccountReading(["requiresOpenaiAuth": true])
        XCTAssertEqual(signedOut?.auth, .signedOut)
        XCTAssertNil(CodexAccountReading(["other": 1]))
    }

    func testHealthChecksPreferAccountReadAndFallBackToLoginStatus() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("codex-account-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let speaking = directory.appendingPathComponent("codex")
        try """
        #!/bin/sh
        case "$1" in
          --version) echo "codex-cli 0.171.0" ;;
          app-server)
            IFS= read -r line; printf '%s\\n' '{"id":1,"result":{"userAgent":"tab/0.171.0"}}'
            IFS= read -r line
            IFS= read -r line; printf '%s\\n' '{"id":2,"result":{"account":{"type":"chatgpt","email":"me@example.com","planType":"plus"},"requiresOpenaiAuth":true}}'
            while IFS= read -r line; do :; done ;;
          login) echo "Not logged in" >&2; exit 1 ;;
        esac
        """.write(to: speaking, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: speaking.path)
        let home = directory.appendingPathComponent("home").path
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let health = AgentProviderStore.check(AgentProviderConfig(id: "codex-2", kind: .codex, executable: speaking.path, home: home),
                                              environment: ["PATH": "/usr/bin:/bin"], now: Date())
        XCTAssertEqual(health.auth, .signedIn)
        XCTAssertEqual(health.account, "ChatGPT Plus")
        XCTAssertEqual(health.email, "me@example.com")

        let old = directory.appendingPathComponent("old-codex")
        try """
        #!/bin/sh
        case "$1" in
          --version) echo "codex-cli 0.150.0" ;;
          login) echo "Logged in using an API key - sk-***" ;;
        esac
        """.write(to: old, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: old.path)
        let fallback = AgentProviderStore.check(AgentProviderConfig(id: "codex-3", kind: .codex, executable: old.path, home: home),
                                                environment: ["PATH": "/usr/bin:/bin"], now: Date())
        XCTAssertEqual(fallback.auth, .signedIn)
        XCTAssertEqual(fallback.account, "OpenAI API key")
    }

    func testCodexAuthFileStaysWatchedWhileSignedIn() {
        let provider = AgentProviderConfig(id: "codex-work", kind: .codex, home: "/tmp/tab-not-yet-created/codex")
        var settings = AgentProviderSettings()
        settings.providers = [provider, .builtIn(.claude)]
        let state = AgentProvidersState(settings: settings, health: [
            AgentProviderHealth(provider: provider.id, installed: true, auth: .signedIn, checkedAt: Date()),
            AgentProviderHealth(provider: "claude", installed: true, auth: .signedIn, checkedAt: Date())])
        XCTAssertEqual(AgentProviderStore.watchTargets(state, environment: [:]),
                       ["/tmp/tab-not-yet-created/codex/auth.json": [provider.id]],
                       "Signed-in Codex watches only auth.json; other signed-in providers aren't watched")
    }

    /// A Codex home that doesn't exist yet is waited for, and its `auth.json` seen once written.
    func testAWatchedAuthFileInAMissingHomeIsSeenWhenWritten() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cx-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let auth = root.appendingPathComponent("home/auth.json").path
        let seen = expectation(description: "auth.json written")
        seen.assertForOverFulfill = false
        let watcher = AgentPathWatcher(paths: [auth], delay: .milliseconds(20)) { changed in
            if changed.contains((auth as NSString).standardizingPath) { seen.fulfill() }
        }
        defer { watcher.cancel() }
        Thread.sleep(forTimeInterval: 0.1)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("home"), withIntermediateDirectories: true)
        Thread.sleep(forTimeInterval: 0.1)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: auth))
        wait(for: [seen], timeout: 5)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Condition never held")
    }
}
