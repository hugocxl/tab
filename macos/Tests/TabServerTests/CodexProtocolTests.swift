import Foundation
import TabProtocol
import XCTest
@testable import TabServer

/// Codex's app-server protocol as Tab speaks it: thread settings, approvals, forks and
/// rewinds, usage, retries and how its items read in the transcript.
final class CodexProtocolTests: XCTestCase {
    // MARK: Shadow homes

    /// A catalog Codex keeps for one originator holds the account's own models, as
    /// `models_cache.json` does: it is never shared.
    func testOriginatorModelCachesStayWithTheirAccount() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-shadow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let shared = root.appendingPathComponent("shared"), shadow = root.appendingPathComponent("shadow")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shadow, withIntermediateDirectories: true)
        for name in ["models_cache.tab.json", "models_cache.codex_cli_rs.json", "config.toml"] {
            try "{}".write(to: shared.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try CodexShadowHome.prepare(shared: shared, shadow: shadow)
        let fm = FileManager.default
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: shadow.appendingPathComponent("models_cache.tab.json").path))
        XCTAssertFalse(fm.fileExists(atPath: shadow.appendingPathComponent("models_cache.tab.json").path))
        XCTAssertFalse(fm.fileExists(atPath: shadow.appendingPathComponent("models_cache.codex_cli_rs.json").path))
        XCTAssertNotNil(try? fm.destinationOfSymbolicLink(atPath: shadow.appendingPathComponent("config.toml").path))
        XCTAssertTrue(CodexShadowHome.isPrivate("models_cache.tab.json"))
        XCTAssertFalse(CodexShadowHome.isPrivate("models_cache.a.b.json"))
        XCTAssertFalse(CodexShadowHome.isPrivate("models_cache..json"))
    }

    // MARK: Failures and usage limits

    func testTooManyFailedAttemptsAt429IsAUsageLimit() {
        let failure = AgentFailureClassifier.codexError(["message": "exceeded retry limit, last status: 429",
            "codexErrorInfo": ["responseTooManyFailedAttempts": ["httpStatusCode": 429]]])
        XCTAssertEqual(failure.kind, .usageLimit)
        let other = AgentFailureClassifier.codexError(["message": "exceeded retry limit, last status: 502",
            "codexErrorInfo": ["responseTooManyFailedAttempts": ["httpStatusCode": 502]]])
        XCTAssertEqual(other.kind, .overloaded)
        XCTAssertTrue(AgentFailureClassifier.codexActiveWriter(code: -32600, message: "thread t already has an active writer"))
        XCTAssertFalse(AgentFailureClassifier.codexActiveWriter(code: -32603, message: "thread t already has an active writer"))
        XCTAssertTrue(AgentFailureClassifier.codexArchived("session abc is archived; run codex unarchive abc"))
        XCTAssertTrue(AgentFailureClassifier.codexArchived("session 019a is archived"))
        XCTAssertFalse(AgentFailureClassifier.codexArchived("thread not found: abc"))
    }

    /// The reset Codex writes into its error, in its own time zone, when no snapshot says it.
    func testProseResetTimesAreReadInCodexsTimeZone() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Madrid"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let failedAt = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 3, hour: 10, minute: 5)))
        let today = AgentFailureClassifier.codexMessageResetAt("You've hit your usage limit. Try again at 3:37 PM.", failedAt: failedAt, timeZone: zone)
        XCTAssertEqual(today, calendar.date(from: DateComponents(year: 2026, month: 11, day: 3, hour: 15, minute: 38)))
        let dated = AgentFailureClassifier.codexMessageResetAt("Upgrade, or try again at Nov 11th, 2026 12:07 AM.", failedAt: failedAt, timeZone: zone)
        XCTAssertEqual(dated, calendar.date(from: DateComponents(year: 2026, month: 11, day: 11, hour: 0, minute: 8)))
        XCTAssertNil(AgentFailureClassifier.codexMessageResetAt("Try again at 9:00 AM.", failedAt: failedAt, timeZone: zone), "already past")
        XCTAssertNil(AgentFailureClassifier.codexMessageResetAt("Try again later.", failedAt: failedAt, timeZone: zone))
    }

    func testPlanCodesReadAsChatGPTNamesThem() {
        let names: [String: String?] = ["pro": "Pro 200", "prolite": "Pro 100", "promax": "Pro 500", "plus": "Plus", "free": "Free",
            "go": "Go", "team": "Business", "business": "Business", "self_serve_business_usage_based": "Business",
            "ent26": "Enterprise", "enterprise_cbp_automation": "Enterprise", "edu_plus": "Edu", "unknown": nil, "mystery": nil]
        for (code, name) in names { XCTAssertEqual(AgentUsageLimitsService.codexPlanName(code), name, code) }
    }

    func testCustomEndpointsSkipTheAccountsLimits() {
        XCTAssertFalse(AgentUsageLimitsService.codexUsesCustomEndpoint([:]))
        XCTAssertFalse(AgentUsageLimitsService.codexUsesCustomEndpoint(["openai_base_url": "https://api.openai.com/v1"]))
        XCTAssertTrue(AgentUsageLimitsService.codexUsesCustomEndpoint(["openai_base_url": "http://localhost:8317/v1"]))
        XCTAssertTrue(AgentUsageLimitsService.codexUsesCustomEndpoint(["model_provider": "ollama",
            "model_providers": ["ollama": ["base_url": "http://localhost:11434/v1"]]]))
        XCTAssertTrue(AgentUsageLimitsService.codexUsesCustomEndpoint(["model_provider": "unlisted"]))
        XCTAssertFalse(AgentUsageLimitsService.codexUsesCustomEndpoint(["model_provider": "openai-proxy",
            "model_providers": ["openai-proxy": ["base_url": "https://chatgpt.com/backend-api/codex"]]]))
    }

    /// Partial updates keep what they leave out; a model's own bucket changes nothing.
    func testRateLimitUpdatesMergeAndModelBucketsStayOut() throws {
        let first = try XCTUnwrap(AgentUsageLimitsService.mergeCodexRateLimits(nil, update: [
            "limitId": "codex", "planType": "plus",
            "primary": ["usedPercent": 40, "windowDurationMins": 300, "resetsAt": 1_800_000_000],
            "secondary": ["usedPercent": 10, "windowDurationMins": 10_080]]))
        XCTAssertNil(AgentUsageLimitsService.mergeCodexRateLimits(first, update: ["limitId": "gpt-5-codex-mini", "primary": ["usedPercent": 100]]))
        let merged = try XCTUnwrap(AgentUsageLimitsService.mergeCodexRateLimits(first, update: [
            "primary": ["usedPercent": 100, "windowDurationMins": 300, "resetsAt": 1_800_000_000], "planType": NSNull()]))
        XCTAssertEqual((merged["secondary"] as? [String: Any])?["usedPercent"] as? Int, 10, "an update without it keeps the weekly window")
        XCTAssertNil(merged["planType"])
        XCTAssertEqual(AgentUsageLimitsService.codexResetAt(merged), Date(timeIntervalSince1970: 1_800_000_000))
        let limits = AgentUsageLimitsService.codexLimits(["rateLimits": merged], checkedAt: Date())
        XCTAssertEqual(limits.windows.map(\.usedPercent), [100, 10])
        let model = AgentUsageLimitsService.codexLimits(["rateLimits": ["limitId": "gpt-5-codex-mini", "primary": ["usedPercent": 5]]], checkedAt: Date())
        XCTAssertNotNil(model.failure, "A model's own bucket isn't the account's allowance")
        let plan = AgentUsageLimitsService.codexLimits(["rateLimits": ["planType": "prolite", "primary": ["usedPercent": 5]]], checkedAt: Date())
        XCTAssertEqual(plan.plan, "Pro 100")
    }

    /// A running conversation's report replaces the cached reading, keeping its plan and account.
    func testLiveRateLimitsUpdateTheCachedReading() async throws {
        let read = AgentUsageLimits(provider: .codex, plan: "Plus", account: "a@example.com",
            windows: [.init(id: "primary", kind: .session, label: "Session", usedPercent: 10)], checkedAt: Date())
        let service = AgentUsageLimitsService(providers: { [.builtIn(.codex)] }, probe: { _ in read })
        let before = await service.handle(.init())
        XCTAssertEqual(before.providers.first?.windows.first?.usedPercent, 10)
        await service.observe(AgentUsageLimits(provider: .codex,
            windows: [.init(id: "primary", kind: .session, label: "Session", usedPercent: 80)]), providerID: "codex")
        let after = await service.handle(.init())
        XCTAssertEqual(after.providers.first?.windows.first?.usedPercent, 80)
        XCTAssertEqual(after.providers.first?.plan, "Plus")
        XCTAssertEqual(after.providers.first?.account, "a@example.com")
    }

    // MARK: Items

    /// Each turn's share of the thread's usage, from the growth of Codex's running total, or
    /// its latest request when the total went back, with the model a reroute chose.
    func testTurnUsageCountsTheTurnsShareOfTheThreadsTotal() {
        let recorder = AgentRuntimeRecorder()
        let codex = CodexAgentRuntime(onEvent: { recorder.receive($0) })
        codex.model = "gpt-5"
        func usage(_ turn: String, total: (Int, Int, Int, Int), last: (Int, Int, Int, Int)) {
            func counts(_ c: (Int, Int, Int, Int)) -> [String: Any] {
                ["inputTokens": c.0, "cachedInputTokens": c.1, "outputTokens": c.2, "reasoningOutputTokens": c.3, "totalTokens": c.0 + c.2]
            }
            codex.receive(["method": "thread/tokenUsage/updated", "params": ["threadId": "t", "turnId": turn,
                "tokenUsage": ["total": counts(total), "last": counts(last), "modelContextWindow": 200_000]]])
        }
        usage("earlier", total: (1_000, 200, 100, 50), last: (1_000, 200, 100, 50))
        codex.receive(["method": "turn/started", "params": ["turn": ["id": "one"]]])
        usage("one", total: (1_300, 300, 150, 60), last: (300, 100, 50, 10))
        usage("one", total: (1_500, 400, 170, 70), last: (200, 100, 20, 10))
        codex.receive(["method": "model/rerouted", "params": ["threadId": "t", "turnId": "one", "fromModel": "gpt-5", "toModel": "gpt-5-mini"]])
        codex.receive(["method": "turn/completed", "params": ["turn": ["id": "one", "status": "completed"]]])
        codex.receive(["method": "turn/started", "params": ["turn": ["id": "two"]]])
        // The total went back, as after a compaction: the latest request counts.
        usage("two", total: (400, 0, 30, 0), last: (400, 0, 30, 0))
        codex.receive(["method": "turn/completed", "params": ["turn": ["id": "two", "status": "completed"]]])
        let reports = recorder.snapshot.compactMap { if case .turnUsage(let usage) = $0 { return usage }; return nil }
        XCTAssertEqual(reports, [AgentTurnUsage(inputTokens: 500, outputTokens: 70, model: "gpt-5-mini"),
                                 AgentTurnUsage(inputTokens: 400, outputTokens: 30, model: "gpt-5")])
    }

    func testFileChangesBecomeOnePatchOfEveryFile() throws {
        let recorder = AgentRuntimeRecorder()
        let codex = CodexAgentRuntime(onEvent: { recorder.receive($0) })
        codex.receive(["method": "item/completed", "params": ["turnId": "t", "item": [
            "id": "edit", "type": "fileChange", "status": "completed", "changes": [
                ["path": "new file.txt", "kind": ["type": "add"], "diff": "one\ntwo\n"],
                ["path": "gone.txt", "kind": ["type": "delete"], "diff": "bye"],
                ["path": "kept.swift", "kind": ["type": "update"], "diff": "@@ -1 +1 @@\n-a\n+b\n"],
            ]]]])
        let tool = try XCTUnwrap(recorder.transcript["edit"]?.tool)
        XCTAssertEqual(tool.fileChangeDetails?.diff, """
            diff --git "a/new file.txt" "b/new file.txt"
            --- /dev/null
            +++ "b/new file.txt"
            @@ -0,0 +1,2 @@
            +one
            +two
            diff --git a/gone.txt b/gone.txt
            --- a/gone.txt
            +++ /dev/null
            @@ -1,1 +0,0 @@
            -bye
            \\ No newline at end of file
            diff --git a/kept.swift b/kept.swift
            --- a/kept.swift
            +++ b/kept.swift
            @@ -1 +1 @@
            -a
            +b

            """)
        XCTAssertEqual(tool.fileChanges?.map(\.kind), ["add", "delete", "update"])
        XCTAssertEqual(tool.fileChangeDetails?.operations?.map(\.operation), ["add", "delete", "update"])
    }

    func testHooksWarningsAndStopsShowInTheTranscript() {
        let recorder = AgentRuntimeRecorder()
        let codex = CodexAgentRuntime(onEvent: { recorder.receive($0) })
        codex.receive(["method": "hook/completed", "params": ["threadId": "t", "turnId": "one", "run": [
            "id": "h", "eventName": "PreToolUse", "source": "project", "status": "completed",
            "entries": [["kind": "warning", "text": " Formatting is off "], ["kind": "context", "text": "ignored"]]]]])
        codex.receive(["method": "hook/completed", "params": ["threadId": "t", "turnId": "one", "run": [
            "id": "h2", "eventName": "Stop", "status": "stopped", "entries": [["kind": "stop", "text": "Tests must pass first"]]]]])
        codex.receive(["method": "hook/completed", "params": ["threadId": "t", "run": ["id": "h3", "eventName": "Stop", "status": "completed", "entries": []]]])
        let notices = recorder.transcript.values.filter { $0.kind == .notice }.sorted { $0.text < $1.text }
        XCTAssertEqual(notices.map(\.text), ["The PreToolUse hook (project) reported a warning.", "The Stop hook stopped the response."])
        XCTAssertEqual(notices.map(\.detail), ["Formatting is off", "Tests must pass first"])
    }

    func testAutoReviewDenialsSayWhy() throws {
        let recorder = AgentRuntimeRecorder()
        let codex = CodexAgentRuntime(onEvent: { recorder.receive($0) })
        codex.receive(["method": "item/started", "params": ["turnId": "t", "item": ["id": "cmd", "type": "commandExecution", "command": "rm -rf /"]]])
        codex.receive(["method": "item/autoApprovalReview/completed", "params": ["turnId": "t", "targetItemId": "cmd",
            "review": ["status": "denied", "rationale": "Deletes the whole disk."]]])
        codex.receive(["method": "item/completed", "params": ["turnId": "t", "item": ["id": "cmd", "type": "commandExecution",
            "command": "rm -rf /", "status": "declined"]]])
        let tool = try XCTUnwrap(recorder.transcript["cmd"]?.tool)
        XCTAssertEqual(tool.status, .denied)
        XCTAssertEqual(tool.output, "Auto-review denied this: Deletes the whole disk.")
        // A review that comes after the item ended still says why.
        codex.receive(["method": "item/completed", "params": ["turnId": "t", "item": ["id": "late", "type": "commandExecution",
            "command": "curl x", "status": "declined"]]])
        codex.receive(["method": "item/autoApprovalReview/completed", "params": ["turnId": "t", "targetItemId": "late",
            "review": ["status": "denied", "rationale": "Reaches the network."]]])
        XCTAssertEqual(recorder.transcript["late"]?.tool?.output, "Auto-review denied this: Reaches the network.")
    }

    /// A retry's repeat of an answer isn't shown twice, and the answer a retry cut off goes
    /// once the retry's own completes.
    func testRetriedFinalAnswersAreNotShownTwice() {
        let recorder = AgentRuntimeRecorder()
        let codex = CodexAgentRuntime(onEvent: { recorder.receive($0) })
        codex.receive(["method": "item/agentMessage/delta", "params": ["turnId": "t", "itemId": "cut", "delta": "Half an ans"]])
        codex.receive(["method": "error", "params": ["turnId": "t", "willRetry": true, "error": ["message": "stream disconnected"]]])
        codex.receive(["method": "item/completed", "params": ["turnId": "t", "item": ["id": "whole", "type": "agentMessage", "text": "The answer.", "phase": "final_answer"]]])
        codex.receive(["method": "item/completed", "params": ["turnId": "t", "item": ["id": "again", "type": "agentMessage", "text": "The answer."]]])
        codex.receive(["method": "item/completed", "params": ["turnId": "t", "item": ["id": "note", "type": "agentMessage", "text": "Looking.", "phase": "commentary"]]])
        let removed = recorder.snapshot.compactMap { if case .removeItem(let id) = $0 { return id }; return nil }
        XCTAssertEqual(removed, ["cut"])
        let shown = recorder.snapshot.compactMap { if case .item(let item) = $0 { return item.id }; return nil }
        XCTAssertFalse(shown.contains("again"))
        XCTAssertEqual(recorder.transcript["note"]?.workContext?.itemType, "commentary")
    }

    func testToolSurfacesNameTheBrowserAppOrConnector() throws {
        let recorder = AgentRuntimeRecorder()
        let codex = CodexAgentRuntime(onEvent: { recorder.receive($0) })
        codex.receive(["method": "item/completed", "params": ["turnId": "t", "item": [
            "id": "browse", "type": "mcpToolCall", "server": "browser", "tool": "navigate", "status": "completed",
            "result": ["content": [["type": "text", "text": "ok"]], "_meta": ["codex/toolSurface": [
                "kind": "browserUse", "browserFamily": "chrome", "screenshot": ["pageUrl": "https://example.com/a"]]]]]]])
        codex.receive(["method": "item/completed", "params": ["turnId": "t", "item": [
            "id": "app", "type": "mcpToolCall", "server": "codex_apps", "tool": "search", "status": "completed",
            "appContext": ["connectorId": "linear", "appName": "Linear", "actionName": "Search issues"], "result": ["content": []]]]])
        codex.receive(["method": "item/completed", "params": ["turnId": "t", "item": [
            "id": "computer", "type": "mcpToolCall", "server": "computer", "tool": "click", "status": "completed",
            "result": ["content": [], "_meta": ["codex/toolSurface": ["kind": "computerUse", "app": ["kind": "displayName", "displayName": "Finder"]]]]]]])
        XCTAssertEqual(recorder.transcript["browse"]?.text, "Chrome · navigate")
        XCTAssertEqual(recorder.transcript["browse"]?.tool?.urls, ["https://example.com/a"])
        XCTAssertEqual(recorder.transcript["browse"]?.tool?.category, .web)
        XCTAssertEqual(recorder.transcript["app"]?.text, "Linear · Search issues")
        XCTAssertEqual(recorder.transcript["computer"]?.text, "Finder · click")
    }

    func testDynamicToolImagesFromDataURLsBecomeAttachments() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).base64EncodedString()
        let projection = AgentToolImages.project([["type": "inputText", "text": "shot"],
                                                  ["type": "inputImage", "imageUrl": "data:image/png;base64," + png]])
        XCTAssertEqual(projection.images.count, 1)
        XCTAssertEqual(projection.images.first?.mimeType, "image/png")
        XCTAssertEqual(projection.images.first?.data.count, 8)
        XCTAssertNil(AgentToolImages.dataURL("https://example.com/a.png"))
    }

    // MARK: The runtime against a scripted Codex

    func testThreadsLoadWithTabsSettingsAndUnloadAtOnce() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"id":1,"result":{}}'
        take
        take
        emit '{"id":2,"result":{"thread":{"id":"thread"},"model":"gpt-5"}}'
        take
        emit '{"id":3,"result":{"turn":{"id":"one"}}}'
        emit '{"method":"turn/started","params":{"threadId":"thread","turn":{"id":"one"}}}'
        emit '{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"one","status":"completed"}}}'
        take
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.codex, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.setAccess(.fullAccess)
        try await runtime.send(text: "Hello", model: "gpt-5", reasoningEffort: .high)
        try await waitFor { recorder.statuses.last == .idle }
        let launch = try XCTUnwrap(try fixture.launches().first)
        XCTAssertTrue(launch.contains("app-server\n-c\nthread_unload_delay_secs=0\n"), launch)
        let messages = try fixture.messages()
        let initialize = try XCTUnwrap(messages.first { $0["method"] as? String == "initialize" }?["params"] as? [String: Any])
        XCTAssertEqual((initialize["capabilities"] as? [String: Any])?["optOutNotificationMethods"] as? [String], ["turn/diff/updated"])
        let start = try XCTUnwrap(messages.first { $0["method"] as? String == "thread/start" }?["params"] as? [String: Any])
        let config = try XCTUnwrap(start["config"] as? [String: Any])
        XCTAssertEqual(config["model_reasoning_effort"] as? String, "high", "Codex holds a turn to the effort its thread loaded with")
        XCTAssertEqual(config["mcp_optional_startup_grace_ms"] as? Int, 10_000)
        XCTAssertEqual(config["tools.update_plan.enabled"] as? Bool, true)
        XCTAssertEqual(config["features.concurrent_reasoning_summaries"] as? Bool, true)
        XCTAssertEqual(start["approvalsReviewer"] as? String, "user")
        XCTAssertNotNil((start["approvalPolicy"] as? [String: Any])?["granular"])
        XCTAssertEqual(recorder.messages, ["one"], "The turn is where a fork from the next message continues")
        runtime.stop()
        try await waitFor { ((try? fixture.messages()) ?? []).contains { $0["method"] as? String == "thread/unsubscribe" } }
    }

    /// A newer Codex leaves the files off a file change's approval; the item named them, and
    /// Full access answers it automatically once enabled.
    func testFileChangeApprovalsGetTheirItemsFiles() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"id":1,"result":{}}'
        take
        take
        emit '{"id":2,"result":{"thread":{"id":"thread"}}}'
        take
        emit '{"id":3,"result":{"turn":{"id":"one"}}}'
        emit '{"method":"item/started","params":{"threadId":"thread","turnId":"one","item":{"id":"fc","type":"fileChange","status":"inProgress","changes":[{"path":".git/config","kind":{"type":"update","move_path":null},"diff":""},{"path":"Sources/new.swift","kind":{"type":"add"},"diff":"x"}]}}}'
        emit '{"id":"ask","method":"item/fileChange/requestApproval","params":{"threadId":"thread","turnId":"one","itemId":"fc","reason":"write files"}}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.codex, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.setAccess(.standard)
        try await runtime.send(text: "Edit", model: "gpt-5", reasoningEffort: .medium)
        try await waitFor { recorder.statuses.last == .waiting }
        let card = try XCTUnwrap(recorder.transcript["ask"]?.approval)
        XCTAssertEqual(card.requested.map(\.label), ["Edits", "Creates"])
        XCTAssertEqual(card.requested.map(\.value), [".git/config", "Sources/new.swift"])
        XCTAssertNil(card.outcome)
        try await runtime.setAccess(.fullAccess)
        try await waitFor { recorder.transcript["ask"]?.approval?.outcome?.source == .automatic }
    }

    func testSteersCarryTheirIDAndOnesCodexNeverTookAreSaidToHaveNotReachedIt() async throws {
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
        take
        emit '{"id":5,"result":{}}'
        take
        emit '{"method":"item/started","params":{"threadId":"thread","turnId":"one","item":{"id":"u1","type":"userMessage","clientId":"CLIENT"}}}'
        emit '{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"one","status":"interrupted"}}}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.codex, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.send(text: "Start", model: "gpt-5", reasoningEffort: .medium)
        try await waitFor { recorder.statuses.last == .working && ((try? fixture.messages().count) ?? 0) >= 4 }
        try await Task.sleep(for: .milliseconds(100))
        try await runtime.steer(text: "First", attachments: [])
        try await runtime.steer(text: "Second", attachments: [])
        let steers = try fixture.messages().filter { $0["method"] as? String == "turn/steer" }.compactMap { $0["params"] as? [String: Any] }
        XCTAssertEqual(steers.count, 2)
        let ids = steers.compactMap { $0["clientUserMessageId"] as? String }
        XCTAssertEqual(Set(ids).count, 2)
        try await runtime.interrupt()
        try await waitFor { recorder.statuses.last == .idle }
        // Neither ID was echoed (the script echoes a stand-in), so both are reported.
        XCTAssertTrue(recorder.transcript.values.contains { $0.kind == .notice && $0.text.hasPrefix("2 follow-ups didn't reach Codex") })
    }

    /// An overloaded service ends a turn; Codex carries on from its saved history with no
    /// new input, and the turn ends well.
    func testOverloadedTurnsContinueWithEmptyInput() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"id":1,"result":{}}'
        take
        take
        emit '{"id":2,"result":{"thread":{"id":"thread"}}}'
        take
        emit '{"id":3,"result":{"turn":{"id":"one"}}}'
        emit '{"method":"turn/started","params":{"threadId":"thread","turn":{"id":"one"}}}'
        emit '{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"one","status":"failed","error":{"message":"Selected model is at capacity.","codexErrorInfo":"serverOverloaded"}}}}'
        take
        emit '{"id":4,"result":{"turn":{"id":"two"}}}'
        emit '{"method":"turn/started","params":{"threadId":"thread","turn":{"id":"two"}}}'
        emit '{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"two","status":"completed"}}}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.codex, recorder: recorder)
        runtime.capacityRetryDelay = 0.05
        defer { runtime.stop() }
        try await runtime.send(text: "Work", model: "gpt-5", reasoningEffort: .medium)
        try await waitFor { recorder.statuses.last == .idle }
        XCTAssertTrue(recorder.turnFailures.isEmpty)
        let starts = try fixture.messages().filter { $0["method"] as? String == "turn/start" }.compactMap { $0["params"] as? [String: Any] }
        XCTAssertEqual(starts.count, 2)
        XCTAssertEqual((starts.last?["input"] as? [Any])?.count, 0, "The continuation resends nothing")
        XCTAssertEqual(recorder.activities.compactMap { $0?.kind }.first, .retrying)
        XCTAssertEqual(recorder.messages, ["two"])
    }

    /// A rewind or fork continues the thread up to the turn before its message; an archived
    /// thread is unarchived first, and a Codex that can't cut a fork reverts the later turns.
    func testForksCutAtTheirTurnUnarchivingAndRevertingAsNeeded() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"id":1,"result":{}}'
        take
        take
        emit '{"id":2,"error":{"code":-32600,"message":"session source is archived; run `codex unarchive source`"}}'
        take
        emit '{"id":3,"result":{}}'
        take
        emit '{"id":4,"error":{"code":-32602,"message":"unknown field `lastTurnId`"}}'
        take
        emit '{"id":5,"result":{"thread":{"id":"forked"}}}'
        take
        emit '{"id":6,"result":{"data":[{"id":"three"},{"id":"two"}],"nextCursor":"page-2"}}'
        take
        emit '{"id":7,"result":{"data":[{"id":"one"}],"nextCursor":null}}'
        take
        emit '{"id":8,"result":{"thread":{"id":"forked"}}}'
        take
        emit '{"id":9,"result":{}}'
        take
        emit '{"id":10,"result":{"turn":{"id":"four"}}}'
        emit '{"method":"turn/completed","params":{"threadId":"forked","turn":{"id":"four","status":"completed"}}}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.codex, recorder: recorder, resume: "source")
        runtime.prepare(AgentLaunch(forkSource: "source", forkPoint: "one", title: "Fix the login"))
        defer { runtime.stop() }
        try await runtime.send(text: "Differently", model: "gpt-5", reasoningEffort: .medium)
        try await waitFor { recorder.statuses.last == .idle }
        let messages = try fixture.messages().filter { $0["method"] != nil && $0["method"] as? String != "initialized" }
        XCTAssertEqual(messages.compactMap { $0["method"] as? String }, ["initialize", "thread/fork", "thread/unarchive", "thread/fork",
            "thread/fork", "thread/turns/list", "thread/turns/list", "thread/revert", "thread/name/set", "turn/start"])
        let fork = try XCTUnwrap(messages[1]["params"] as? [String: Any])
        XCTAssertEqual(fork["threadId"] as? String, "source")
        XCTAssertEqual(fork["lastTurnId"] as? String, "one")
        XCTAssertEqual(fork["excludeTurns"] as? Bool, true)
        XCTAssertNil((messages[4]["params"] as? [String: Any])?["lastTurnId"])
        let list = try XCTUnwrap(messages[5]["params"] as? [String: Any])
        XCTAssertEqual(list["sortDirection"] as? String, "desc")
        XCTAssertEqual(list["itemsView"] as? String, "summary")
        XCTAssertEqual(list["threadId"] as? String, "forked")
        XCTAssertEqual((messages[7]["params"] as? [String: Any])?["beforeTurnId"] as? String, "two")
        XCTAssertEqual((messages[8]["params"] as? [String: Any])?["name"] as? String, "Fix the login")
        XCTAssertEqual(recorder.sessions, ["forked"])
    }

    func testAnotherClientWritingTheThreadIsSaidPlainly() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"id":1,"result":{}}'
        take
        take
        emit '{"id":2,"error":{"code":-32600,"message":"thread source already has an active writer"}}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.codex, recorder: recorder, resume: "source")
        defer { runtime.stop() }
        do {
            try await runtime.send(text: "Hello", model: "gpt-5", reasoningEffort: .medium)
            XCTFail("The resume is refused")
        } catch {}
        let failure = try XCTUnwrap(recorder.runtimeFailures.first)
        XCTAssertEqual(failure.message, AgentFailureClassifier.codexThreadInUse)
        XCTAssertNotEqual(failure.kind, .sessionNotFound, "The thread is there; it stays the conversation's")
    }

    /// Auto lets Codex's own reviewer answer; leaving it hands approvals back to the person.
    func testAutoModeHandsApprovalsToCodexsReviewer() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"id":1,"result":{}}'
        take
        take
        emit '{"id":2,"result":{"thread":{"id":"thread"}}}'
        take
        emit '{"id":3,"result":{"turn":{"id":"one"}}}'
        emit '{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"one","status":"completed"}}}'
        take
        emit '{"id":4,"result":{"turn":{"id":"two"}}}'
        emit '{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"two","status":"completed"}}}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.codex, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.setNativePermissionMode(.auto)
        try await runtime.send(text: "One", model: "gpt-5", reasoningEffort: .medium)
        try await waitFor { recorder.statuses.last == .idle }
        try await runtime.setNativePermissionMode(nil)
        try await runtime.send(text: "Two", model: "gpt-5", reasoningEffort: .medium)
        try await waitFor { recorder.statuses.filter { $0 == .idle }.count == 2 }
        let messages = try fixture.messages()
        XCTAssertEqual(messages.first { $0["method"] as? String == "thread/start" }.flatMap { ($0["params"] as? [String: Any])?["approvalsReviewer"] as? String }, "auto_review")
        let turns = messages.filter { $0["method"] as? String == "turn/start" }.compactMap { $0["params"] as? [String: Any] }
        XCTAssertEqual(turns.map { $0["approvalsReviewer"] as? String }, ["auto_review", "user"])
        XCTAssertTrue(AgentSessions.takesNativeMode(.codex, .auto))
        XCTAssertFalse(AgentSessions.takesNativeMode(.codex, .acceptEdits))
    }

    /// Codex's partial limit reports reach usage as one reading; a model's own bucket doesn't.
    func testLiveRateLimitReportsReachUsage() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"id":1,"result":{}}'
        take
        take
        emit '{"id":2,"result":{"thread":{"id":"thread"}}}'
        take
        emit '{"id":3,"result":{"turn":{"id":"one"}}}'
        emit '{"method":"account/rateLimits/updated","params":{"rateLimits":{"limitId":"codex","planType":"plus","primary":{"usedPercent":20,"windowDurationMins":300},"secondary":{"usedPercent":5,"windowDurationMins":10080}}}}'
        emit '{"method":"account/rateLimits/updated","params":{"rateLimits":{"limitId":"gpt-5-codex-mini","primary":{"usedPercent":99}}}}'
        emit '{"method":"account/rateLimits/updated","params":{"rateLimits":{"primary":{"usedPercent":30,"windowDurationMins":300}}}}'
        emit '{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"one","status":"completed"}}}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.codex, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.send(text: "One", model: "gpt-5", reasoningEffort: .medium)
        try await waitFor { recorder.statuses.last == .idle }
        let readings = recorder.snapshot.compactMap { if case .usageLimits(let limits) = $0 { return limits }; return nil }
        XCTAssertEqual(readings.map { $0.windows.map(\.usedPercent) }, [[20, 5], [30, 5]])
        XCTAssertEqual(readings.last?.plan, "Plus")
    }

    /// Codex retries a request for as long as the network takes; past the budget the turn
    /// ends failed and Codex is asked to stop it, and its late end changes nothing.
    func testEndlessRetriesEndAtTheBudget() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"id":1,"result":{}}'
        take
        take
        emit '{"id":2,"result":{"thread":{"id":"thread"}}}'
        take
        emit '{"id":3,"result":{"turn":{"id":"one"}}}'
        emit '{"method":"turn/started","params":{"threadId":"thread","turn":{"id":"one"}}}'
        emit '{"method":"error","params":{"threadId":"thread","turnId":"one","willRetry":true,"error":{"message":"Reconnecting... 1/5","codexErrorInfo":{"responseStreamDisconnected":{"httpStatusCode":429}}}}}'
        emit '{"method":"error","params":{"threadId":"thread","turnId":"one","willRetry":true,"error":{"message":"Reconnecting... 2/5","codexErrorInfo":{"responseStreamDisconnected":{"httpStatusCode":429}}}}}'
        take
        emit '{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"one","status":"interrupted"}}}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.codex, recorder: recorder)
        runtime.retryBudget = 0.2
        defer { runtime.stop() }
        try await runtime.send(text: "Work", model: "gpt-5", reasoningEffort: .medium)
        try await waitFor { recorder.statuses.last == .idle }
        XCTAssertEqual(recorder.turnFailures.map(\.kind), [.usageLimit], "A 429 that never clears is the usage limit")
        try await waitFor { ((try? fixture.messages()) ?? []).contains { $0["method"] as? String == "turn/interrupt" } }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recorder.statuses.filter { $0 == .idle }.count, 1)
        XCTAssertTrue(recorder.messages.isEmpty, "The stopped turn isn't a fork point")
    }

    func testFileChangeOutputDeltaAndMcpToolCallProgressStreamWhileRunning() {
        let recorder = AgentRuntimeRecorder()
        let runtime = CodexAgentRuntime { recorder.receive($0) }
        runtime.receive(["method": "item/fileChange/outputDelta",
                         "params": ["turnId": "t1", "itemId": "fc1", "delta": "Applying patch...\n"]])
        XCTAssertEqual(recorder.transcript["fc1"]?.tool?.presentation, .fileChange)
        XCTAssertEqual(recorder.transcript["fc1"]?.tool?.output, "Applying patch...\n")
        runtime.receive(["method": "item/mcpToolCall/progress",
                         "params": ["turnId": "t1", "itemId": "mcp1", "message": "Connecting..."]])
        runtime.receive(["method": "item/mcpToolCall/progress",
                         "params": ["turnId": "t1", "itemId": "mcp1", "message": "Fetched 3 rows"]])
        XCTAssertEqual(recorder.transcript["mcp1"]?.tool?.output, "Connecting...\nFetched 3 rows")
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Condition never held")
    }
}
