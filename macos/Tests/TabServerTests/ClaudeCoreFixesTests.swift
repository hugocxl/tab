import Foundation
import TabProtocol
import XCTest
@testable import TabServer

/// Claude Code probes, token accounting, live limits and failure mapping.
final class ClaudeCoreFixesTests: XCTestCase {
    // MARK: Probes

    func testProbesTurnOffHooksAndIDEAndKeepStrictMCPOnlyWithoutAManagedConfig() throws {
        let strict = ClaudeProbe.arguments(isolated: true, managedMcpConfig: false)
        XCTAssertTrue(strict.contains("--safe-mode"))
        XCTAssertTrue(strict.contains("--strict-mcp-config"))
        XCTAssertEqual(strict.firstIndex(of: "--mcp-config").map { strict[$0 + 1] }, #"{"mcpServers":{}}"#)
        let settings = try XCTUnwrap(strict.firstIndex(of: "--settings").map { strict[$0 + 1] })
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(settings.utf8)) as? [String: Any])
        XCTAssertEqual(decoded["disableAllHooks"] as? Bool, true)
        XCTAssertEqual(Array(strict.suffix(2)), ["--tools", ""])

        // An administrator's managed-mcp.json forbids the flag and excludes other MCP config itself.
        let managed = ClaudeProbe.arguments(isolated: true, managedMcpConfig: true)
        XCTAssertFalse(managed.contains("--strict-mcp-config"))
        XCTAssertTrue(managed.contains("--mcp-config"))
        XCTAssertTrue(managed.contains("--settings"))

        // Command discovery keeps the project's skills and MCP prompts, never its hooks.
        let discovery = ClaudeProbe.arguments(isolated: false, managedMcpConfig: false)
        XCTAssertFalse(discovery.contains("--safe-mode"))
        XCTAssertFalse(discovery.contains("--strict-mcp-config"))
        XCTAssertTrue(discovery.contains("--settings"))

        let environment = ClaudeProbe.environment(["PATH": "/bin", "ENABLE_CLAUDEAI_MCP_SERVERS": "true"])
        XCTAssertEqual(environment["ENABLE_CLAUDEAI_MCP_SERVERS"], "false")
        XCTAssertEqual(environment["CLAUDE_CODE_AUTO_CONNECT_IDE"], "0")
        XCTAssertEqual(environment["CLAUDE_CODE_IDE_SKIP_AUTO_INSTALL"], "1")
        XCTAssertEqual(environment["PATH"], "/bin")
    }

    func testManagedMCPConfigIsFoundByItsFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("managed-mcp-\(UUID().uuidString).json")
        XCTAssertFalse(ClaudeProbe.hasManagedMcpConfig(at: file))
        try Data("{}".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertTrue(ClaudeProbe.hasManagedMcpConfig(at: file))
        XCTAssertEqual(ClaudeProbe.managedMcpConfig.path, "/Library/Application Support/ClaudeCode/managed-mcp.json")
    }

    func testUsageProbeSkipsTheTranscriptScan() {
        let request = AgentUsageLimitsProbe.claudeUsageRequest
        XCTAssertEqual(request["subtype"] as? String, "get_usage")
        XCTAssertEqual(request["skipBehaviors"] as? Bool, true)
    }

    func testHostSessionMarkersAreStripped() {
        let inherited = ["CLAUDE_CODE_HOST_SESSION_ID": "host", "CLAUDE_CODE_DESKTOP_APP_VERSION": "1.0", "HOME": "/Users/me"]
        XCTAssertEqual(AgentLaunchEnvironment.sanitized(inherited), ["HOME": "/Users/me"])
        XCTAssertEqual(AgentLaunchEnvironment.withoutSessionMarkers(inherited), ["HOME": "/Users/me"])
    }

    // MARK: Model catalog effort caps

    func testSettingsEffortCapsComeFromEachSourceOrTheEffectiveSettings() {
        let sources = AgentModelCatalogService.claudeEffortCaps(["sources": [
            ["source": "user", "settings": ["maxEffortLevel": "xhigh"]],
            ["source": "project", "settings": ["modelSettings": ["opus[1m]": ["maxEffortLevel": "medium"], "x": ["maxEffortLevel": "nonsense"]]]],
            ["source": "local", "settings": ["theme": "dark"]],
        ]])
        XCTAssertEqual(sources, [.init(maxEffortLevel: .xhigh), .init(maxEffortLevel: nil, models: ["opus[1m]": .medium])])
        XCTAssertEqual(AgentModelCatalogService.claudeEffortCaps(["effective": ["maxEffortLevel": "high"]]), [.init(maxEffortLevel: .high)])
        XCTAssertEqual(AgentModelCatalogService.claudeEffortCaps([:]), [])
    }

    func testEffortCapsLowerTheMenuAndAModelsOwnCapWins() {
        let efforts: [AgentReasoningEffort] = [.low, .medium, .high, .xhigh, .max]
        let models = [
            AgentModelDescriptor(id: "opus", title: "Opus", reasoningEfforts: efforts, defaultReasoningEffort: .xhigh,
                                 resolvedModel: "claude-opus-5-5"),
            AgentModelDescriptor(id: "sonnet", title: "Sonnet", reasoningEfforts: efforts + [.init(rawValue: "future")],
                                 defaultReasoningEffort: .high, resolvedModel: "claude-sonnet-5-5"),
            AgentModelDescriptor(id: "claude-fable-5-2[1m]", title: "Fable", reasoningEfforts: efforts, resolvedModel: nil),
        ]
        let capped = AgentModelCatalogService.capClaudeEfforts(models, caps: [
            .init(maxEffortLevel: .high, models: ["opus[1m]": .medium, "us.anthropic.claude-fable-5-2-v1": .max]),
            .init(maxEffortLevel: .max),
        ])
        XCTAssertEqual(capped[0].reasoningEfforts, [.low, .medium], "the [1m] alias names the same model")
        XCTAssertEqual(capped[0].defaultReasoningEffort, .medium)
        XCTAssertEqual(capped[1].reasoningEfforts, [.low, .medium, .high, .init(rawValue: "future")])
        XCTAssertEqual(capped[1].defaultReasoningEffort, .high)
        XCTAssertEqual(capped[2].reasoningEfforts, efforts, "max caps nothing")
        XCTAssertEqual(AgentModelCatalogService.capClaudeEfforts(models, caps: []), models)
        XCTAssertEqual(AgentModelCatalogService.claudeWithoutLongContext("claude-opus-5-5[1M]"), "claude-opus-5-5")
    }

    func testCatalogProbeReadsSettingsAndCapsItsModels() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tab-claude-caps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try AgentRuntimeFixture("""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{"models":[{"value":"opus","resolvedModel":"claude-opus-5-5","displayName":"Opus","supportedEffortLevels":["low","medium","high","xhigh","max"],"defaultEffort":"xhigh"}]}}}'
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"settings","response":{"effective":{"maxEffortLevel":"high"}}}}'
        hold
        """)
        defer { fixture.remove() }
        let launch = AgentProcess.Launch(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [fixture.script.path, fixture.log.path],
                                         environment: AgentProcess.environment())
        let service = AgentModelCatalogService(home: home, environment: [:], launch: launch, repositoryDirectory: { _ in home })
        let started = Date()
        let reply = try await service.handle(.init(repository: RepositoryId(), provider: .claude))
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "an answered get_settings doesn't wait for its timeout")
        XCTAssertEqual(reply.models.first?.reasoningEfforts, [.low, .medium, .high])
        XCTAssertEqual(reply.models.first?.defaultReasoningEffort, .high)
        let sent = try fixture.messages().compactMap { ($0["request"] as? [String: Any])?["subtype"] as? String }
        XCTAssertEqual(sent, ["initialize", "get_settings"])
    }

    // MARK: Context and turn usage

    func testAdvisorIterationsCountTheLastMessageOnly() {
        let usage: [String: Any] = ["input_tokens": 900, "cache_read_input_tokens": 90_000, "output_tokens": 400, "iterations": [
            ["type": "message", "input_tokens": 400, "cache_read_input_tokens": 40_000, "output_tokens": 100],
            ["type": "advisor_message", "input_tokens": 100, "cache_read_input_tokens": 10_000],
            ["type": "message", "input_tokens": 500, "cache_read_input_tokens": 50_000, "cache_creation_input_tokens": 20],
        ]]
        XCTAssertEqual(ClaudeAgentRuntime.contextTokens(usage), 50_520)
        XCTAssertEqual(ClaudeAgentRuntime.contextTokens(["input_tokens": 10, "cache_read_input_tokens": 5]), 15)
    }

    func testCacheCreationSplitAndThinkingTokensAreRead() {
        let usage: [String: Any] = ["input_tokens": 10, "output_tokens": 50,
                                    "cache_creation": ["ephemeral_5m_input_tokens": 300, "ephemeral_1h_input_tokens": 700],
                                    "output_tokens_details": ["thinking_tokens": 80]]
        let breakdown = ClaudeUsageBreakdown(usage)
        XCTAssertEqual(breakdown.cacheCreationFiveMinute, 300)
        XCTAssertEqual(breakdown.cacheCreationOneHour, 700)
        XCTAssertEqual(breakdown.cacheCreation, 1_000, "the split stands in for a missing total")
        XCTAssertEqual(breakdown.thinking, 50, "thinking never exceeds the output")
        XCTAssertEqual(ClaudeAgentRuntime.contextTokens(usage), 1_010)
        XCTAssertEqual(ClaudeUsageBreakdown(["cache_creation_input_tokens": 5, "cache_creation": ["ephemeral_1h_input_tokens": 9]]).cacheCreation, 5)
    }

    func testMessageDeltaUsageUpdatesTheContextAsItStreams() {
        let recorder = AgentRuntimeRecorder()
        let runtime = ClaudeAgentRuntime { recorder.receive($0) }
        runtime.receive(["type": "stream_event", "event": ["type": "message_start", "message": [
            "id": "m1", "model": "claude-opus-5-5", "usage": ["input_tokens": 1, "cache_read_input_tokens": 1_000, "output_tokens": 1]]]])
        runtime.receive(["type": "stream_event", "event": ["type": "message_delta",
            "usage": ["input_tokens": 3, "cache_read_input_tokens": NSNull(), "cache_creation_input_tokens": 200, "output_tokens": 90]]])
        XCTAssertEqual(recorder.contextUsage.map(\.usedTokens), [1_001, 1_203])
        XCTAssertEqual(ClaudeAgentRuntime.mergeStreamUsage(["input_tokens": 5, "output_tokens": 1], ["output_tokens": 0])["output_tokens"] as? Int, 0,
                       "zero replaces; null keeps")
    }

    func testLongContextSuffixFindsItsReportedWindow() {
        let recorder = AgentRuntimeRecorder()
        let runtime = ClaudeAgentRuntime { recorder.receive($0) }
        runtime.receive(["type": "assistant", "message": ["id": "m1", "model": "claude-opus-5-5[1m]", "content": [],
                                                          "usage": ["input_tokens": 2_000]]])
        runtime.receive(["type": "result", "subtype": "success", "is_error": false,
                         "modelUsage": ["claude-opus-5-5": ["inputTokens": 2_000, "outputTokens": 10, "contextWindow": 1_000_000]]])
        XCTAssertEqual(recorder.contextUsage.last, AgentContextUsage(usedTokens: 2_000, contextWindow: 1_000_000))
    }

    func testTurnUsageCountsAgentsAndCompactionFromTheProcessLedger() {
        let recorder = AgentRuntimeRecorder()
        let runtime = ClaudeAgentRuntime { recorder.receive($0) }
        runtime.startProcess(resuming: false)
        runtime.receive(["type": "result", "subtype": "success", "is_error": false,
                         "usage": ["input_tokens": 40, "cache_read_input_tokens": 10, "output_tokens": 5],
                         "modelUsage": ["claude-opus-5-5": ["inputTokens": 60, "cacheReadInputTokens": 40, "outputTokens": 10],
                                        "claude-haiku-5-5": ["inputTokens": 20, "outputTokens": 2]]])
        runtime.receive(["type": "result", "subtype": "success", "is_error": false,
                         "usage": ["input_tokens": 30, "output_tokens": 3],
                         "modelUsage": ["claude-opus-5-5": ["inputTokens": 100, "cacheReadInputTokens": 40, "outputTokens": 14],
                                        "claude-haiku-5-5": ["inputTokens": 20, "outputTokens": 2]]])
        let usages = recorder.snapshot.compactMap { if case .turnUsage(let usage) = $0 { return usage }; return nil }
        XCTAssertEqual(usages.map(\.inputTokens), [120, 40])
        XCTAssertEqual(usages.map(\.outputTokens), [12, 4])

        // A resumed session on a CLI that restores its ledger has no baseline for its first result.
        let resumed = AgentRuntimeRecorder()
        let other = ClaudeAgentRuntime { resumed.receive($0) }
        other.startProcess(resuming: true)
        other.receive(["type": "system", "subtype": "init", "session_id": "s", "claude_code_version": "2.1.300"])
        other.receive(["type": "result", "subtype": "success", "is_error": false, "usage": ["input_tokens": 7, "output_tokens": 1],
                       "modelUsage": ["claude-opus-5-5": ["inputTokens": 9_000, "outputTokens": 900]]])
        let first = resumed.snapshot.compactMap { if case .turnUsage(let usage) = $0 { return usage }; return nil }
        XCTAssertEqual(first.first?.inputTokens, 7)

        // A ledger that goes backwards is no measure.
        XCTAssertNil(ClaudeModelLedger(["a": ["inputTokens": 5, "outputTokens": 1]])!
            .delta(to: ClaudeModelLedger(["a": ["inputTokens": 4, "outputTokens": 1]])!))
        XCTAssertNil(ClaudeModelLedger([String: Any]()))
        XCTAssertTrue(agentVersion("2.1.280", atLeast: "2.1.280"))
        XCTAssertFalse(agentVersion("2.1.99", atLeast: "2.1.280"))
    }

    func testAutoCompactWindowTakesSuffixesAndLeavesClaudesReserve() {
        XCTAssertEqual(ClaudeAgentRuntime.autoCompactWindow("400k"), 400_000)
        XCTAssertEqual(ClaudeAgentRuntime.autoCompactWindow("1M"), 1_000_000)
        XCTAssertEqual(ClaudeAgentRuntime.autoCompactWindow(" 150000 "), 150_000)
        XCTAssertEqual(ClaudeAgentRuntime.autoCompactWindow("0.5m"), 500_000)
        XCTAssertNil(ClaudeAgentRuntime.autoCompactWindow("50k"))
        XCTAssertNil(ClaudeAgentRuntime.autoCompactWindow("2m"))
        XCTAssertNil(ClaudeAgentRuntime.autoCompactWindow("lots"))
        XCTAssertNil(ClaudeAgentRuntime.autoCompactWindow(nil))
        XCTAssertEqual(ClaudeAgentRuntime.autoCompactThreshold(window: 400_000, contextWindow: 1_000_000), 367_000)
        XCTAssertEqual(ClaudeAgentRuntime.autoCompactThreshold(window: 150_000, contextWindow: nil), 117_000)
        XCTAssertNil(ClaudeAgentRuntime.autoCompactThreshold(window: 1_000_000, contextWindow: 1_000_000), "at the model's window it never applies")
        XCTAssertNil(ClaudeAgentRuntime.autoCompactThreshold(window: nil, contextWindow: 200_000))
    }

    // MARK: Failures

    func testTerminalReasonsFailASuccessResult() {
        let full: [String: Any] = ["type": "result", "subtype": "success", "is_error": false, "terminal_reason": "blocking_limit", "result": ""]
        XCTAssertTrue(AgentFailureClassifier.claudeResultFailed(full))
        XCTAssertEqual(AgentFailureClassifier.claudeResult(full).kind, .contextTooLong)
        XCTAssertEqual(AgentFailureClassifier.claudeResult(full, rateLimited: true).kind, .usageLimit)
        for (reason, kind) in [("prompt_too_long", AgentTurnFailure.Kind.contextTooLong), ("rapid_refill_breaker", .contextTooLong),
                               ("malformed_tool_use_exhausted", .unknown), ("budget_exhausted", .unknown),
                               ("structured_output_retry_exhausted", .unknown), ("tool_deferred_unavailable", .unknown),
                               ("turn_setup_failed", .unknown), ("image_error", .unknown), ("model_error", .unknown)] {
            var message = full
            message["terminal_reason"] = reason
            XCTAssertTrue(AgentFailureClassifier.claudeResultFailed(message), reason)
            let failure = AgentFailureClassifier.claudeResult(message)
            XCTAssertEqual(failure.kind, kind, reason)
            XCTAssertEqual(failure.code, reason)
            XCTAssertFalse(failure.message.contains("!"))
        }
        XCTAssertFalse(AgentFailureClassifier.claudeResultFailed(["subtype": "success", "is_error": false, "terminal_reason": "aborted_tools"]))
        XCTAssertFalse(AgentFailureClassifier.claudeResultFailed(["subtype": "success", "is_error": false, "terminal_reason": "completed"]))
        XCTAssertTrue(AgentFailureClassifier.claudeResultFailed(["subtype": "success", "is_error": false, "api_error_status": 529]))
    }

    func testInternalDiagnosticsStayOutOfTheFailure() {
        let failure = AgentFailureClassifier.claudeResult(["subtype": "error_during_execution", "is_error": true,
            "errors": ["[ede_diagnostic] turn=4 stack=deadbeef", "Tool runner crashed"]])
        XCTAssertFalse(failure.detail?.contains("ede_diagnostic") ?? false)
        XCTAssertTrue(failure.detail?.contains("Tool runner crashed") ?? false)
        XCTAssertEqual(AgentFailureClassifier.claudeErrors(["errors": ["[ede_diagnostic] x", "kept", 3]]), ["kept"])
    }

    func testForbiddenIsNotASignInPrompt() {
        let failure = AgentFailureClassifier.claudeResult(["subtype": "success", "is_error": true, "error": "authentication_failed",
            "api_error_status": 403,
            "result": #"API Error: 403 {"type":"error","error":{"type":"permission_error","message":"Your organization has disabled this model."}}"#])
        XCTAssertNotEqual(failure.kind, .authenticationRequired)
        XCTAssertNotEqual(failure.recovery, .signIn)
        XCTAssertTrue(failure.message.contains("Your organization has disabled this model."), failure.message)
        XCTAssertEqual(failure.code, "403")
    }

    func testGatewayCooldownGivesTheResetTime() {
        let now = Date(timeIntervalSince1970: 1_000)
        let rejected = "API Error: Request rejected (429) · All credentials for model claude-opus-5-5 are cooling down (reset after 1h 2m 3s)"
        XCTAssertEqual(AgentFailureClassifier.claudeGatewayCooldown(rejected, now: now), now.addingTimeInterval(3_723))
        let proxied = #"API Error: 503 [gw] [429]: {"type":"error","error":{"type":"rate_limit_error","message":"slow down"}} (reset after 45s)"#
        XCTAssertEqual(AgentFailureClassifier.claudeGatewayCooldown(proxied, now: now), now.addingTimeInterval(45))
        XCTAssertEqual(AgentFailureClassifier.claudeGatewayCooldown("rate_limit (reset after 5m)", now: now), now.addingTimeInterval(300))
        XCTAssertNil(AgentFailureClassifier.claudeGatewayCooldown("Something else (reset after 5m)", now: now))
        XCTAssertNil(AgentFailureClassifier.claudeGatewayCooldown("429 (reset after )", now: now))
        let result: [String: Any] = ["type": "result", "subtype": "success", "is_error": true, "result": rejected]
        XCTAssertEqual(AgentRuntime.claudeResultCooldown(result, now: now), now.addingTimeInterval(3_723))
    }

    // MARK: Live usage limits

    private func claudeReading() -> AgentUsageLimits {
        AgentUsageLimitsService.claudeLimits(["rate_limits_available": true, "subscription_type": "max", "rate_limits": [
            "five_hour": ["utilization": 10, "resets_at": "2026-12-08T20:00:00Z"],
            "seven_day": ["utilization": 20],
            "model_scoped": [["display_name": "Opus", "utilization": 30]],
        ]], checkedAt: Date())
    }

    func testLiveRateLimitEventsMoveTheCachedReading() async {
        let reading = claudeReading()
        let service = AgentUsageLimitsService(providers: { [.builtIn(.claude)] }, probe: { _ in reading })
        _ = await service.handle(.init())
        await service.apply(ClaudeRateLimitUpdate(["rateLimitType": "five_hour", "utilization": 0.42, "resetsAt": 2_000_000_000, "status": "allowed"]),
                            providerID: AgentChatProvider.claude.rawValue)
        await service.apply(ClaudeRateLimitUpdate(["rateLimitType": "seven_day_overage_included", "utilization": 0.9, "status": "allowed_warning"]),
                            providerID: AgentChatProvider.claude.rawValue)
        await service.apply(ClaudeRateLimitUpdate(["rateLimitType": "mystery", "utilization": 1.0]), providerID: AgentChatProvider.claude.rawValue)
        let windows = await service.handle(.init()).providers.first?.windows ?? []
        XCTAssertEqual(windows.first { $0.id == "five_hour" }?.usedPercent ?? -1, 42, accuracy: 0.001)
        XCTAssertEqual(windows.first { $0.id == "five_hour" }?.resetsAt, Date(timeIntervalSince1970: 2_000_000_000))
        let scoped = windows.first { $0.id.hasPrefix("seven_day_") }
        XCTAssertEqual(scoped?.usedPercent ?? -1, 90, accuracy: 0.001)
        XCTAssertEqual(scoped?.label, "Weekly · Opus", "the scoped name stays")
        XCTAssertEqual(windows.first { $0.id == "seven_day" }?.usedPercent ?? -1, 20, accuracy: 0.001)
        XCTAssertEqual(windows.count, reading.windows.count)
    }

    func testOverageKeepsARejectedWindowFromBlocking() {
        let info: [String: Any] = ["status": "rejected", "rateLimitType": "five_hour", "resetsAt": 2_000_000_000, "isUsingOverage": true]
        XCTAssertFalse(ClaudeRateLimitUpdate(info).blocks)
        XCTAssertEqual(AgentRuntime.rateLimitActivity(info)?.kind, .rateLimitWarning)
        XCTAssertFalse(ClaudeRateLimitUpdate(["status": "rejected", "overageStatus": "allowed"]).blocks)
        XCTAssertFalse(ClaudeRateLimitUpdate(["status": "rejected", "overageInUse": true]).blocks)
        XCTAssertTrue(ClaudeRateLimitUpdate(["status": "rejected", "overageStatus": "rejected"]).blocks)
        XCTAssertEqual(AgentRuntime.rateLimitActivity(["status": "rejected"])?.kind, .rateLimited)
    }

    func testZeroSpendCapShowsNoSpendWindow() {
        let limits = AgentUsageLimitsService.claudeLimits(["rate_limits_available": true, "rate_limits": [
            "five_hour": ["utilization": 1],
            "extra_usage": ["is_enabled": true, "monthly_limit": 0, "used_credits": 0, "utilization": 100],
        ]], checkedAt: Date())
        XCTAssertTrue(AgentUsageLimitsService.claudeZeroSpendCap(["extra_usage": ["is_enabled": true, "monthly_limit": 0]]))
        XCTAssertFalse(AgentUsageLimitsService.claudeZeroSpendCap(["extra_usage": ["is_enabled": false, "monthly_limit": 0]]))
        XCTAssertFalse(limits.windows.contains { $0.id == "monthly_spend" })
    }

    // MARK: Runtime

    func testClaudeLaunchAsksForThinkingSummariesAndSteersAtTheNextStep() async throws {
        let recorder = AgentRuntimeRecorder()
        let fixture = try AgentRuntimeFixture("""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        take
        hold
        """)
        defer { fixture.remove() }
        let runtime = fixture.runtime(.claude, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.send(text: "Start", model: nil)
        try await runtime.steer(text: "Also the tests", attachments: [])
        try await waitUntil { (try? fixture.messages().count) == 3 }
        let launch = try XCTUnwrap(fixture.launches().first)
        XCTAssertTrue(launch.contains("--thinking-display\nsummarized\n"), launch)
        XCTAssertTrue(launch.contains(#"{"showThinkingSummaries":true}"#), launch)
        let users = try fixture.messages().filter { $0["type"] as? String == "user" }
        XCTAssertNil(users[0]["priority"])
        XCTAssertEqual(users[1]["priority"] as? String, "next")
        XCTAssertEqual(AgentRuntime.claudeThinkingArguments(userArguments: ["--settings", "/tmp/s.json", "--thinking-display=omitted"]), [])
    }

    func testFocusRequestingPaneFailsTheTurnInsteadOfHanging() async throws {
        let recorder = AgentRuntimeRecorder()
        let fixture = try AgentRuntimeFixture("""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"system","subtype":"ui_panes","panes":[{"id":"p1","plugin":"Review board"}]}'
        emit '{"type":"system","subtype":"ui_panes","focus_requested_id":"p1","panes":[{"id":"p1","plugin":"Review board"}]}'
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"2","response":{}}}'
        emit '{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["Interrupted"]}'
        hold
        """)
        defer { fixture.remove() }
        let runtime = fixture.runtime(.claude, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.send(text: "Start", model: nil)
        try await waitUntil { recorder.statuses.last == .idle }
        XCTAssertEqual(recorder.turnFailures.map(\.code), ["ui_panes"])
        XCTAssertTrue(recorder.turnFailures.first?.message.contains("“Review board”") == true)
        let interrupt = try fixture.messages().last { ($0["request"] as? [String: Any])?["subtype"] as? String == "interrupt" }
        XCTAssertNotNil(interrupt)
    }

    func testEmptyTaskNotificationAndLocalCommandEchoEndNothing() async throws {
        let recorder = AgentRuntimeRecorder()
        let fixture = try AgentRuntimeFixture("""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"result","subtype":"success","is_error":false,"num_turns":0,"result":"","origin":{"kind":"task-notification"}}'
        emit '{"type":"assistant","uuid":"a1","message":{"id":"m1","content":[{"type":"text","text":"Done"}]}}'
        emit '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"result":"Done"}'
        emit '{"type":"user","isReplay":true,"uuid":"echo-1","message":{"role":"user","content":"<local-command-stdout>Set model to opus</local-command-stdout>"}}'
        emit '{"type":"system","subtype":"init","session_id":"after-echo"}'
        hold
        """)
        defer { fixture.remove() }
        let runtime = fixture.runtime(.claude, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.send(text: "Start", model: nil)
        try await waitUntil { recorder.sessions.contains("after-echo") }
        XCTAssertEqual(recorder.statuses, [.working, .idle], "the lifecycle result ended no turn")
        XCTAssertEqual(recorder.transcript["m1"]?.text, "Done")
        XCTAssertFalse(recorder.messages.contains("echo-1"), "an idle echo is no message of the conversation")
    }

    func testBlockedMessagesAndLiveEventsReportTheLimit() async throws {
        let recorder = AgentRuntimeRecorder()
        let fixture = try AgentRuntimeFixture("""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","rateLimitType":"seven_day","utilization":0.8}}'
        emit '{"type":"assistant","error":"rate_limit","api_error_params":{"rate_limit_info":{"status":"rejected","rateLimitType":"five_hour","resetsAt":2000000000}},"message":{"id":"m1","content":[{"type":"text","text":"Limit reached"}]}}'
        emit '{"type":"result","subtype":"success","is_error":true,"terminal_reason":"blocking_limit","result":"Limit reached"}'
        hold
        """)
        defer { fixture.remove() }
        let runtime = fixture.runtime(.claude, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.send(text: "Start", model: nil)
        try await waitUntil { recorder.statuses.last == .idle }
        let updates = recorder.snapshot.compactMap { if case .claudeRateLimit(let update) = $0 { return update }; return nil }
        XCTAssertEqual(updates.map(\.type), ["seven_day", "five_hour"])
        XCTAssertEqual(updates.first?.utilization, 0.8)
        let limited = recorder.activities.compactMap { $0 }.last { $0.kind == .rateLimited }
        XCTAssertEqual(limited?.resumesAt, Date(timeIntervalSince1970: 2_000_000_000))
        XCTAssertEqual(recorder.turnFailures.map(\.kind), [.usageLimit], "a blocking limit the turn met is the usage limit")
    }

    func testServerAndMcpToolUseStreamAndMissingMessageIDStillStreams() {
        let recorder = AgentRuntimeRecorder()
        let runtime = ClaudeAgentRuntime { recorder.receive($0) }
        // Proxy omits message.id in message_start; text_delta should still stream and reconcile on assistant.
        runtime.receive(["type": "stream_event", "event": ["type": "message_start", "message": ["model": "claude-opus-5-5"]]])
        runtime.receive(["type": "stream_event", "event": ["type": "content_block_start", "index": 0,
                                                           "content_block": ["type": "text", "text": ""]]])
        runtime.receive(["type": "stream_event", "event": ["type": "content_block_delta", "index": 0,
                                                           "delta": ["type": "text_delta", "text": "Streaming "]]])
        XCTAssertEqual(recorder.transcript.values.first(where: { $0.kind == .assistant })?.text, "Streaming ")
        // server_tool_use and mcp_tool_use should register during content_block_start and stream input_json_delta.
        runtime.receive(["type": "stream_event", "event": ["type": "content_block_start", "index": 1,
                                                           "content_block": ["type": "server_tool_use", "id": "srv_1", "name": "web_search", "input": [:]]]])
        runtime.receive(["type": "stream_event", "event": ["type": "content_block_delta", "index": 1,
                                                           "delta": ["type": "input_json_delta", "partial_json": #"{"query":"swift"}"#]]])
        runtime.receive(["type": "stream_event", "event": ["type": "content_block_stop", "index": 1]])
        XCTAssertEqual(recorder.transcript["srv_1"]?.tool?.name, "web_search")
        XCTAssertEqual(recorder.transcript["srv_1"]?.detail, #"{"query":"swift"}"#)
        // Reconcile when assembled assistant frame arrives with a real ID.
        runtime.receive(["type": "assistant", "message": ["id": "msg_real", "content": [["type": "text", "text": "Streaming done"]]]])
        let assistants = recorder.transcript.values.filter { $0.kind == .assistant }
        XCTAssertEqual(assistants.map(\.id), ["msg_real"])
        XCTAssertEqual(assistants.first?.text, "Streaming done")
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
