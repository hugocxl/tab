import Foundation
import TabProtocol

// Behavioral reference: the provider source 6fc9144a60c4a5f45089316ddd5f7371bafd3bf2,
// apps/server/src/orchestration-v2/Adapters/ClaudeAdapterV2.ts (partial messages,
// permissionResultFromDecision, interruptTurn) and ClaudeAdapterV2.test.ts:2366–2402
// (raw CLI control envelopes). SDK recordings are not raw stdio wire fixtures.
internal final class ClaudeAgentRuntime {
    private let onEvent: @Sendable (AgentRuntimeEvent) -> Void
    private(set) var sessionID: String?
    private var messageID: String?
    /// Synthetic ID created when `message_start` omits `message.id`, replaced once the
    /// assembled `assistant` frame supplies the real ID.
    private var syntheticMessageID: String?
    private var texts: [String: String] = [:]
    private var streamedIDs: Set<String> = []
    private var tools: [String: AgentChatItem] = [:]
    private var blocks: [Int: String] = [:]
    private var partialInputs: [String: String] = [:]
    /// The input fields already sent for a tool whose input is still being written.
    private var shownPartialFields: [String: [String: String]] = [:]
    private var contextUsage: AgentContextUsage?
    private var contextModel: String?
    private var contextWindows: [String: Int] = [:]
    /// The latest root message's usage as `message_start` gave it, merged with each
    /// `message_delta`'s cumulative counts while it streams.
    private var streamUsage: [String: Any]?
    private var streamModel: String?
    /// The process-wide `modelUsage` ledger at the previous result, which the next one is
    /// measured against; nil when unknown, as for a resumed session whose CLI restores its
    /// ledger from before this process.
    private var ledger: ClaudeModelLedger?
    /// The process resumed a session, so a CLI that restores the session's ledger starts above zero.
    private var resumedProcess = false
    /// Claude Code's version, from its `system/init`.
    private(set) var cliVersion: String?
    /// `CLAUDE_CODE_AUTO_COMPACT_WINDOW` as the process was started with it, in tokens.
    var autoCompactWindow: Int?
    private var reasoning: [String: AgentChatItem] = [:]
    private var reasoningStreamBlocks: [Int: String] = [:]
    private var nextReasoningBlock: [String: Int] = [:]
    private var snapshotReasoningBlock: [String: Int] = [:]
    private var reasoningSnapshots: Set<String> = []
    private struct ThinkingUpdate {
        var messageID: String
        var itemID: String
        var text: String
        var followsThinking: Bool
    }
    private var lastThinking: ThinkingUpdate?
    private var compaction: AgentChatItem?
    private var subagents: [AgentSubagent] = []
    /// Agents that finished since the user's last prompt, newest last, so their outcome
    /// stays visible; the next prompt clears them.
    private var finishedSubagents: [AgentSubagent] = []
    /// Background agents' task IDs, with the tool rows that started them, which
    /// take their final report when they finish after the turn has ended.
    private var backgroundTasks: [String: String] = [:]
    private var backgroundTools: [String: AgentChatItem] = [:]
    /// Each agent's own steps, from the messages Claude tags with its Agent tool's ID.
    private var children: [String: AgentSubagentTranscript] = [:]
    private var childOrder: [String] = []
    /// The background agent that finished most recently, which Claude may answer
    /// in a turn of its own.
    private(set) var lastFinishedBackground: AgentSubagent?
    private var reportedServers: Set<String> = []
    /// What this Claude says it supports, from its `system/init` `capabilities`, such as
    /// `interrupt_cancel_queued_v1`. Empty for CLIs that predate them.
    private(set) var capabilities: Set<String> = []

    /// The user stopped the turn, so tools its result leaves unfinished were interrupted.
    var interrupted = false

    /// Claude's task list (`TaskCreate`, `TaskUpdate`, `TaskList`), shown as the live plan.
    private(set) var taskList = ClaudeTaskList()
    /// The conversation's task list ID, `CLAUDE_CODE_TASK_LIST_ID`; nil in an agent's own runtime.
    var taskListID: String?
    /// Monitors, wakeups and crons the process still waits on.
    private(set) var holds = ClaudeBackgroundHolds()
    /// Workflows (`local_workflow` tasks), by task ID, and the tool call that launched each.
    private var workflows: [String: ClaudeWorkflowProgress] = [:]
    private var workflowTools: [String: String] = [:]
    /// Agents an agent started (`spawn_depth` above 1): they belong to their parent, so their
    /// lifecycle is not the conversation's.
    private var nestedTasks: Set<String> = []
    /// The Agent tool call that launched each agent, by its task (agent) ID, so a `SendMessage`
    /// that resumes one shows its steps on the original row.
    private var agentTools: [String: String] = [:]
    /// Tool calls whose agent frames belong to another call's row.
    private var parentAliases: [String: String] = [:]
    /// Each tool call's input as Claude sent it, for tools whose results are read with it.
    private var toolInputs: [String: Any] = [:]
    /// A foreground shell started, whose output file can be read while it runs.
    var onForegroundShell: ((_ taskID: String, _ toolUseID: String) -> Void)?
    /// A tool call settled, with its result or the turn's end.
    var onToolSettled: ((_ toolUseID: String) -> Void)?
    /// Claude compacted the conversation, dropping the files it held.
    var onCompacted: (() -> Void)?

    init(onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) { self.onEvent = onEvent }

    /// The agents running in the foreground of the turn, by their tool calls, which a
    /// follow-up would otherwise wait for.
    var foregroundAgentTools: [String] {
        subagents.compactMap { $0.background || $0.agentType == "Shell" ? nil : $0.toolUseID }
            .filter { !$0.hasPrefix("forked-command-") }
    }

    /// Shows a task list Claude saved before this process, as when a conversation resumes.
    func restoreTaskList(_ list: ClaudeTaskList) {
        guard let taskListID, !list.isEmpty, list != taskList else { return }
        taskList = list
        onEvent(.item(list.planItem(listID: taskListID)))
    }

    /// Output a running foreground shell wrote, shown on its row until its result replaces it.
    func appendLiveOutput(toolUseID: String, text: String) {
        guard var item = tools[toolUseID], !item.isComplete, !text.isEmpty else { return }
        var activity = item.tool ?? agentToolActivity(name: item.text, input: nil)
        var output = (activity.output ?? "") + text
        if output.utf8.count > Self.maxLiveOutput {
            output = String(decoding: output.utf8.suffix(Self.maxLiveOutput), as: UTF8.self)
        }
        activity.output = output
        activity.outputIsJSON = false
        item.tool = activity
        item.updatedAt = Date()
        tools[toolUseID] = item
        onEvent(.item(item))
    }

    static let maxLiveOutput = 64 * 1024

    /// A turn Claude began by itself, as a scheduled wakeup does.
    func providerTurnStarted() { holds.turnStarted() }

    /// A new Claude process starts: its `modelUsage` ledger starts at zero, unless it resumes
    /// a session with a CLI that restores the session's ledger (checked at `system/init`).
    func startProcess(resuming: Bool) {
        ledger = ClaudeModelLedger()
        resumedProcess = resuming
        cliVersion = nil
    }

    /// The context size at which Claude compacts by itself, when a window below the model's is set.
    var autoCompactThreshold: Int? {
        Self.autoCompactThreshold(window: autoCompactWindow, contextWindow: contextUsage?.contextWindow)
    }

    func beginTurn() {
        messageID = nil; blocks.removeAll(); partialInputs.removeAll(); shownPartialFields.removeAll()
        reasoning.removeAll(); reasoningStreamBlocks.removeAll()
        nextReasoningBlock.removeAll(); snapshotReasoningBlock.removeAll(); reasoningSnapshots.removeAll()
        lastThinking = nil
        compaction = nil
    }

    func receive(_ message: [String: Any]) { receive(message, source: nil) }

    func receive(_ message: [String: Any], source: AgentProviderJSON?) {
        if let session = message["session_id"] as? String, session != sessionID {
            sessionID = session
            onEvent(.providerSession(session))
        }
        // Subagent messages belong to their tool, not the root assistant stream.
        if let parent = message["parent_tool_use_id"], !(parent is NSNull) {
            if let parent = parent as? String {
                observeChildTasks(message)
                receiveChild(message, parent: parentAliases[parent] ?? parent, source: source)
            }
            return
        }
        if message["type"] as? String == "system" {
            if message["subtype"] as? String == "session_title_changed", let title = message["title"] as? String {
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                onEvent(.sessionTitle(trimmed.isEmpty ? nil : String(trimmed.prefix(256))))
            }
            if message["session_crons"] != nil { holds.sessionCrons(message["session_crons"]) }
        }
        if ["assistant", "user"].contains(message["type"] as? String), let uuid = message["uuid"] as? String {
            onEvent(.providerMessage(uuid))
        }
        switch message["type"] as? String {
        case "system":
            receiveCompaction(message)
            receiveTask(message)
            if message["subtype"] as? String == "init", let commands = message["slash_commands"] as? [String] {
                onEvent(.commands(commands))
            }
            if message["subtype"] as? String == "init", let model = message["model"] as? String {
                onEvent(.resolvedModel(model))
            }
            if message["subtype"] as? String == "init" { reportServers(message["mcp_servers"] as? [[String: Any]] ?? []) }
            if message["subtype"] as? String == "init", let list = message["capabilities"] as? [Any] {
                capabilities = Set(list.prefix(256).compactMap { $0 as? String })
            }
            if message["subtype"] as? String == "init", let version = (message["claude_code_version"] as? String).flatMap({ $0.utf8.count <= 64 ? $0 : nil }) {
                cliVersion = version
                // From 2.1.280 a resumed session's ledger carries its earlier spend, so the first
                // result has no baseline in this process.
                if resumedProcess, agentVersion(version, atLeast: Self.ledgerRestoringVersion) { ledger = nil }
            }
            receiveNotice(message)
        case "stream_event":
            guard let event = message["event"] as? [String: Any] else { return }
            stream(event, source: source)
        case "assistant":
            if let assistant = message["message"] as? [String: Any] { recordContext(assistant) }
            guard let assistant = message["message"] as? [String: Any],
                  let id = assistant["id"] as? String,
                  let content = assistant["content"] as? [[String: Any]] else { return }
            receiveReasoningSnapshot(message, messageID: id, model: assistant["model"] as? String, content: content)
            let text = content.compactMap { block -> String? in
                block["type"] as? String == "text" ? block["text"] as? String : nil
            }.joined()
            if !text.isEmpty {
                if let synthetic = syntheticMessageID, synthetic != id {
                    syntheticMessageID = nil
                    if texts.removeValue(forKey: synthetic) != nil { onEvent(.removeItem(id: synthetic)) }
                    streamedIDs.remove(synthetic)
                }
                // The SDK can emit one assistant frame per content block with the
                // SAME message ID. A tool-only frame must not erase prior prose,
                // and a later text block must not replace the streamed aggregate.
                if !streamedIDs.contains(id) { texts[id, default: ""] += text }
                // Replacement, never an additional delta: SDK emits the assembled message too.
                onEvent(.item(AgentChatItem(id: id, kind: .assistant, text: texts[id] ?? text)))
            }
            let meta = Self.toolUseMeta(message["tool_use_meta"])
            for (index, block) in content.enumerated() where Self.toolUseTypes.contains(block["type"] as? String ?? "") {
                capturePlan(nativeID: block["id"] as? String, name: block["name"] as? String, input: block["input"])
                if let id = block["id"] as? String, let name = block["name"] as? String {
                    holds.toolUse(id: id, name: name, input: block["input"])
                    if toolInputs.count < 512 { toolInputs[id] = block["input"] }
                    // A message to a running or finished agent resumes it; its frames name the launch call.
                    if name == "SendMessage", let to = (block["input"] as? [String: Any])?["to"] as? String,
                       let launch = agentTools[to], parentAliases.count < 512 {
                        parentAliases[id] = launch
                    }
                }
                tool(block, originalInput: source?.value(at: [.key("message"), .key("content"), .index(index), .key("input")]),
                     displayName: (block["id"] as? String).flatMap { meta[$0] })
            }
            // A server tool's result comes in the same assistant message as its call.
            for block in content {
                guard let type = block["type"] as? String, Self.serverToolResultTypes.contains(type),
                      let id = block["tool_use_id"] as? String else { continue }
                serverToolResult(id: id, type: type, block: block)
            }
        case "user":
            guard let user = message["message"] as? [String: Any],
                  let content = user["content"] as? [[String: Any]] else { return }
            for (index, block) in content.enumerated() where block["type"] as? String == "tool_result" {
                guard let id = block["tool_use_id"] as? String else { continue }
                var item = tools[id] ?? AgentChatItem(id: id, kind: .tool, text: "Tool")
                let content = block["content"]
                let output = (content as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n")
                    ?? content as? String ?? content.flatMap { value in
                        source?.value(at: [.key("message"), .key("content"), .index(index), .key("content")])
                            ?? agentRuntimeStructuredJSON(value)
                    }
                item.detail = output
                item.isComplete = true
                var activity = item.tool ?? AgentToolActivity(name: item.text)
                activity.output = output
                activity.outputIsJSON = agentToolOutputIsJSON(content)
                agentUpdateClaudeWebSearch(&activity, result: message["tool_use_result"])
                agentUpdateClaudeFileChange(&activity, result: message["tool_use_result"])
                // Grep and Glob list files; the file-search panel shows them as links.
                if let search = agentClaudeFileSearch(name: activity.name ?? item.text, input: activity.input, output: output) {
                    activity.fileSearchDetails = search
                    activity.presentation = .fileSearch
                }
                let failed = block["is_error"] as? Bool == true
                let nonExecutionKind = (message["tool_result_meta"] as? [[String: Any]])?
                    .first(where: { $0["id"] as? String == id })?["non_execution_kind"] as? String
                var context = item.workContext ?? AgentChatWorkContext()
                context.sourceStatus = nonExecutionKind == "cancelled" ? "cancelled" : failed ? "failed" : "completed"
                context.toolNonExecutionKind = nonExecutionKind
                item.workContext = context
                let denied = (message["tool_result_meta"] as? [[String: Any]])?.contains {
                    $0["id"] as? String == id && $0["non_execution_kind"] as? String == "permission-rule"
                } == true
                activity.status = failed ? (denied || agentToolDenied(output)
                    || agentToolDenied(message["tool_use_result"] as? String) ? .denied : .failed) : .completed
                activity.completedAt = agentToolObservedDate(message["timestamp"]) ?? Date()
                let media = activity.presentation == .dynamicTool ? AgentToolImages.project(content) : .init(output: content, images: [])
                if !media.images.isEmpty {
                    activity.output = source?.value(at: [.key("message"), .key("content"), .index(index), .key("content")], replacing: media.replacements)
                        ?? agentRuntimeJSON(media.output)
                    activity.outputIsJSON = true
                    item.detail = activity.output
                    item.attachments = media.images.map(\.descriptor)
                }
                item.tool = activity
                tools[id] = item
                if backgroundTools[id] != nil { backgroundTools[id] = item }
                onToolSettled?(id)
                onEvent(media.images.isEmpty ? .item(item) : .toolItem(item, images: media.images))
                observeToolResult(id: id, name: activity.name ?? item.text, result: message["tool_use_result"] ?? content,
                                  output: output, failed: failed)
            }
        case "result":
            for (id, var item) in reasoning where !item.isComplete {
                item.isComplete = true
                // Source flushTurn completes delivered reasoning independently
                // of a later provider failure; it is not a failed tool call.
                item.workContext?.sourceStatus = "completed"
                item.updatedAt = Date()
                reasoning[id] = item
                if !(item.detail ?? "").isEmpty { onEvent(.item(item)) }
            }
            if var item = compaction, !item.isComplete {
                item.isComplete = true
                // A result without compact_boundary/compact_result success does
                // not establish successful compaction (pinned finalizeActiveTurn).
                item.workContext?.sourceStatus = "failed"
                item.text = "Context compaction failed"
                if message["subtype"] as? String == "success", let reason = message["result"] as? String, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    item.detail = reason
                }
                item.updatedAt = Date(); compaction = item; onEvent(.item(item))
            }
            // modelUsage aggregates billed input across requests (and possibly subagents).
            // Only its capacity is usable as context telemetry.
            if let models = message["modelUsage"] as? [String: [String: Any]] {
                for (model, usage) in models.prefix(64) {
                    if let window = agentContextWindow(usage["contextWindow"]) { contextWindows[model] = window }
                }
                if let model = contextModel, var usage = contextUsage,
                   let window = contextWindow(model), usage.contextWindow != window {
                    usage.contextWindow = window
                    contextUsage = usage
                    onEvent(.contextUsage(usage))
                }
            }
            let current = ClaudeModelLedger(message["modelUsage"])
            let spent = ledger.flatMap { previous in current.flatMap { previous.delta(to: $0) } }
            if let current { ledger = current }
            if let usage = Self.turnUsage(message, model: contextModel, ledger: spent) { onEvent(.turnUsage(usage)) }
            // The result string repeats the final assistant answer. Never append it again.
            for (id, text) in texts { onEvent(.itemUpdate(AgentChatItem(id: id, kind: .assistant, text: text))) }
            // A command such as `/cost` answers with its result alone; show that once.
            if texts.isEmpty, tools.isEmpty, message["is_error"] as? Bool != true, message["subtype"] as? String == "success",
               let result = message["result"] as? String, !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let id = "result:" + (message["uuid"] as? String ?? UUID().uuidString)
                onEvent(.item(AgentChatItem(id: id, kind: .assistant, text: result)))
            }
            for (_, var item) in tools where !item.isComplete {
                onToolSettled?(item.id)
                item.isComplete = true
                let denied = (message["permission_denials"] as? [[String: Any]])?.contains {
                    $0["tool_use_id"] as? String == item.id
                } == true
                let failed = message["is_error"] as? Bool == true
                item.tool?.status = denied ? .denied : interrupted ? .interrupted : failed ? .failed : .completed
                var context = item.workContext ?? AgentChatWorkContext()
                context.sourceStatus = denied || (failed && !interrupted) ? "failed" : interrupted ? "cancelled" : "completed"
                if denied { context.toolNonExecutionKind = "permission-rule" }
                item.workContext = context
                item.tool?.completedAt = Date()
                onEvent(.item(item))
            }
            // A turn's foreground agents have all reported by its result.
            if subagents.contains(where: { !$0.background }) {
                for agent in subagents where !agent.background { retire(agent, status: .completed) }
                subagents.removeAll { !$0.background }
                publishSubagents()
            }
            texts.removeAll()
            tools.removeAll()
            toolInputs.removeAll()
            streamedIDs.removeAll()
            reasoning.removeAll(); reasoningStreamBlocks.removeAll()
            nextReasoningBlock.removeAll(); snapshotReasoningBlock.removeAll(); reasoningSnapshots.removeAll()
            lastThinking = nil
            compaction = nil
        default: break
        }
    }

    /// Claude's own notices: its fallback from a model that refused, and warnings or notices
    /// that explain a blocked turn, such as a hook that stopped it. Informational ones, and a
    /// Stop hook's message that doesn't stop anything, stay quiet.
    private func receiveNotice(_ message: [String: Any]) {
        let subtype = message["subtype"] as? String, level = message["level"] as? String
        guard subtype == "model_refusal_fallback" || (subtype == "informational" && level != nil && level != "info"),
              let content = (message["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !content.isEmpty else { return }
        if subtype == "informational", level == "notice", content.hasPrefix("Stop says: "),
           message["prevent_continuation"] as? Bool != true { return }
        let id = "claude-notice:" + ((message["uuid"] as? String).flatMap { $0.utf8.count <= 256 ? $0 : nil } ?? UUID().uuidString)
        let text = content.count > 4000 ? String(content.prefix(3999)) + "…" : content
        onEvent(.item(AgentChatItem(id: id, kind: .notice, text: text,
                                    workContext: .init(itemType: subtype == "model_refusal_fallback" ? "model_refusal" : "provider_notice"))))
    }

    /// MCP servers that failed to start, said once in one notice, since their tools are
    /// missing. Servers waiting for sign-in are connectors the user hasn't connected, so
    /// they stay quiet.
    private func reportServers(_ servers: [[String: Any]]) {
        let failed = servers.prefix(64).compactMap { server -> String? in
            guard server["status"] as? String == "failed",
                  let name = (server["name"] as? String).flatMap(agentSubagentText),
                  reportedServers.insert(name).inserted else { return nil }
            return name
        }
        guard let first = failed.first else { return }
        let text = failed.count == 1 ? "The MCP server “\(first)” failed to start; its tools are unavailable."
            : "\(failed.count) MCP servers failed to start; their tools are unavailable: "
                + failed.map { "“\($0)”" }.joined(separator: ", ") + "."
        onEvent(.item(AgentChatItem(id: "mcp-servers:" + failed.joined(separator: ","), kind: .notice, text: text)))
    }

    /// A `result`'s usage: tokens across the turn's requests, its cost, model and stop reason.
    /// `ledger` is what the process's `modelUsage` grew by over the turn: it also counts the
    /// turn's agents and compaction, which the result's own usage leaves out, so it replaces
    /// that usage when it holds at least as much.
    static func turnUsage(_ message: [String: Any], model: String?, ledger: ClaudeModelLedger.Usage? = nil) -> AgentTurnUsage? {
        let breakdown = ClaudeUsageBreakdown(message["usage"] as? [String: Any])
        var input = breakdown.input
        for value in [breakdown.cacheRead, breakdown.cacheCreation] {
            if let value { input = (input ?? 0) + value }
        }
        var output = breakdown.output
        if let ledger, let main = input, let written = output, ledger.input >= main, ledger.output >= written {
            input = ledger.input
            output = ledger.output
        }
        let cost = (message["total_cost_usd"] as? NSNumber)?.doubleValue
        let stop = (message["stop_reason"] as? String) ?? (message["subtype"] as? String).flatMap { $0.hasPrefix("error_max") ? $0 : nil }
        let resolved = model ?? (message["modelUsage"] as? [String: Any])?.keys.sorted().first
        guard input != nil || output != nil || cost != nil || stop != nil else { return nil }
        return AgentTurnUsage(inputTokens: input, outputTokens: output, costUSD: cost.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil },
                              model: resolved.flatMap { $0.utf8.count <= 256 ? $0 : nil },
                              stopReason: stop.flatMap { $0.utf8.count <= 64 ? $0 : nil })
    }

    /// The provider process stopped, and every agent it ran with it. Returns how many
    /// were still running, so the caller can say they were stopped.
    @discardableResult
    func endProcess() -> Int {
        ledger = nil
        streamUsage = nil
        backgroundTasks.removeAll()
        backgroundTools.removeAll()
        children.removeAll()
        childOrder.removeAll()
        holds.reset()
        workflows.removeAll()
        workflowTools.removeAll()
        nestedTasks.removeAll()
        parentAliases.removeAll()
        toolInputs.removeAll()
        let running = subagents.count
        guard !subagents.isEmpty || !finishedSubagents.isEmpty else { return 0 }
        subagents.removeAll()
        finishedSubagents.removeAll()
        onEvent(.subagents([]))
        return running
    }

    /// The user sent a prompt: finished agents have been seen, so they leave the list.
    func clearFinishedSubagents() {
        lastFinishedBackground = nil
        guard !finishedSubagents.isEmpty else { return }
        finishedSubagents.removeAll()
        publishSubagents()
    }

    private func publishSubagents() {
        onEvent(.subagents(subagents + finishedSubagents))
    }

    /// Rebuilds an agent's steps with a nested runtime fed the messages tagged with it.
    private func receiveChild(_ message: [String: Any], parent: String, source: AgentProviderJSON?) {
        guard parent.utf8.count <= 1024, ["assistant", "user", "stream_event"].contains(message["type"] as? String) else { return }
        let transcript: AgentSubagentTranscript
        if let existing = children[parent] { transcript = existing }
        else {
            if childOrder.count >= AgentSubagentTranscript.maxAgents {
                children.removeValue(forKey: childOrder.removeFirst())
            }
            transcript = AgentSubagentTranscript()
            children[parent] = transcript
            childOrder.append(parent)
        }
        var own = message
        own["parent_tool_use_id"] = NSNull()
        own.removeValue(forKey: "session_id")
        own.removeValue(forKey: "uuid")
        transcript.runtime.receive(own, source: nil)
        onEvent(.subagentSteps(toolUseID: parent, items: transcript.items))
    }

    private func retire(_ agent: AgentSubagent, status: AgentSubagent.Status, summary: String? = nil) {
        if let toolUseID = agent.toolUseID, let transcript = children[toolUseID] {
            transcript.finish()
            onEvent(.subagentSteps(toolUseID: toolUseID, items: transcript.items))
        }
        var finished = agent
        finished.status = status
        finished.finishedAt = Date()
        if let line = summary.flatMap(agentSubagentText) { finished.activity = line }
        finishedSubagents.removeAll { $0.id == agent.id }
        finishedSubagents.append(finished)
        if finishedSubagents.count > AgentSubagent.maxFinished { finishedSubagents.removeFirst() }
        if agent.background { lastFinishedBackground = finished }
    }

    /// Claude reports each agent it starts as a task: started, then progress, then a
    /// notification when it finishes. Its shell tasks aren't agents.
    private func receiveTask(_ message: [String: Any]) {
        if message["subtype"] as? String == "background_tasks_changed" {
            let tasks = message["tasks"] as? [[String: Any]] ?? []
            holds.backgroundTasks(Set(tasks.prefix(AgentSubagent.maxCount * 4).compactMap { $0["task_id"] as? String }))
            reconcileBackgroundTasks(tasks)
            return
        }
        guard let id = message["task_id"] as? String, id.utf8.count <= 1024 else { return }
        // An agent's own agents are its business: their ends wake nothing at the top.
        if nestedTasks.contains(id) {
            if message["subtype"] as? String == "task_notification" { nestedTasks.remove(id) }
            return
        }
        switch message["subtype"] as? String {
        case "task_started":
            if (message["spawn_depth"] as? NSNumber)?.intValue ?? 1 > 1 {
                if nestedTasks.count < 512 { nestedTasks.insert(id) }
                return
            }
            let type = message["task_type"] as? String ?? ""
            var toolUseID = (message["tool_use_id"] as? String).flatMap { $0.utf8.count <= 1024 ? $0 : nil }
            let monitor = holds.taskStarted(taskID: id, toolUseID: toolUseID)
            if type == "local_bash", !monitor, message["is_backgrounded"] as? Bool != true, let toolUseID {
                onForegroundShell?(id, toolUseID)
            }
            // A `context: fork` skill's agent names no tool call; its frames use this parent instead.
            if toolUseID == nil, type == "local_agent", let skill = (message["description"] as? String)?.trimmingCharacters(in: .whitespaces),
               skill.count > 1, skill.hasPrefix("/") {
                toolUseID = "forked-command-" + skill.dropFirst()
            }
            // A resumed agent's start names the SendMessage call; its row is the launch call's.
            if let launch = agentTools[id], let resumed = toolUseID, resumed != launch {
                if parentAliases.count < 512 { parentAliases[resumed] = launch }
                toolUseID = launch
            } else if let toolUseID, type.hasSuffix("agent"), agentTools.count < 512 {
                agentTools[id] = toolUseID
            }
            let workflow = type == ClaudeWorkflowProgress.taskType
            if workflow {
                let name = agentSubagentText(message["workflow_name"])
                workflows[id] = ClaudeWorkflowProgress.merge(workflows[id], name: name ?? agentSubagentText(message["description"]),
                                                             message: message)
                if let toolUseID { workflowTools[id] = toolUseID }
            }
            // A shell the agent left running in the background shows with its agents.
            let shell = type == "local_bash" && message["is_backgrounded"] as? Bool == true && message["owned_by_subagent"] as? Bool != true
            guard type.hasSuffix("agent") || message["subagent_type"] is String || shell || workflow else { return }
            let background = message["is_backgrounded"] as? Bool == true
            if let index = subagents.firstIndex(where: { $0.id == id }) {
                // Known from the background task list, which doesn't name its tool.
                subagents[index].toolUseID = subagents[index].toolUseID ?? toolUseID
                subagents[index].background = subagents[index].background || background
                subagents[index].agentType = subagents[index].agentType ?? agentSubagentText(message["subagent_type"])
            } else {
                guard subagents.count < AgentSubagent.maxCount else { return }
                subagents.append(AgentSubagent(id: id, toolUseID: toolUseID,
                    description: (workflow ? workflows[id]?.name : nil) ?? agentSubagentText(message["description"]) ?? (shell ? "Shell" : "Agent"),
                    agentType: shell ? "Shell" : workflow ? "Workflow" : agentSubagentText(message["subagent_type"]), background: background,
                    startedAt: Date()))
            }
            if background, let toolUseID, backgroundTasks[id] == nil, backgroundTasks.count < AgentSubagent.maxCount {
                backgroundTasks[id] = toolUseID
                backgroundTools[toolUseID] = tools[toolUseID]
                    ?? AgentChatItem(id: toolUseID, kind: .tool, text: "Agent", tool: agentToolActivity(name: "Agent", input: nil))
            }
        case "task_progress":
            if workflows[id] != nil || ClaudeWorkflowProgress.hasSnapshot(message),
               let merged = ClaudeWorkflowProgress.merge(workflows[id], message: message) {
                workflows[id] = merged
                if let toolUseID = workflowTools[id] ?? subagents.first(where: { $0.id == id })?.toolUseID {
                    onEvent(.subagentSteps(toolUseID: toolUseID, items: merged.steps(toolUseID: toolUseID)))
                }
            }
            guard let index = subagents.firstIndex(where: { $0.id == id }) else { return }
            let usage = message["usage"] as? [String: Any]
            subagents[index].activity = workflows[id]?.activity ?? agentSubagentText(message["description"]) ?? subagents[index].activity
            subagents[index].toolUses = agentTokenCount(usage?["tool_uses"]) ?? subagents[index].toolUses
            subagents[index].tokens = agentTokenCount(usage?["total_tokens"]) ?? subagents[index].tokens
        case "task_updated":
            guard let status = (message["patch"] as? [String: Any])?["status"] as? String,
                  let finished = agentSubagentFinish(status) else { return }
            holds.taskEnded(id)
            guard subagents.contains(where: { $0.id == id }) else { return }
            finishTask(id, status: finished, summary: nil)
        case "task_notification":
            holds.taskEnded(id)
            finishTask(id, status: agentSubagentFinish(message["status"] as? String ?? "") ?? .completed,
                       summary: message["summary"] as? String)
            return
        default: return
        }
        publishSubagents()
    }

    /// Claude lists every running background task after each change. An agent in the
    /// list this runtime missed is added; a background agent no longer listed has
    /// finished, even if its own notification never came.
    private func reconcileBackgroundTasks(_ tasks: [[String: Any]]) {
        var listed: Set<String> = []
        var changed = false
        for task in tasks.prefix(AgentSubagent.maxCount) {
            guard let id = task["task_id"] as? String, id.utf8.count <= 1024 else { continue }
            listed.insert(id)
            let type = task["task_type"] as? String ?? ""
            guard type.hasSuffix("agent") || task["subagent_type"] is String else { continue }
            guard !subagents.contains(where: { $0.id == id }), subagents.count < AgentSubagent.maxCount else { continue }
            subagents.append(AgentSubagent(id: id, toolUseID: task["tool_use_id"] as? String,
                                           description: agentSubagentText(task["description"]) ?? "Agent",
                                           agentType: agentSubagentText(task["subagent_type"]), background: true,
                                           startedAt: Date()))
            changed = true
        }
        for agent in subagents where agent.background && !listed.contains(agent.id) {
            retire(agent, status: .completed)
            subagents.removeAll { $0.id == agent.id }
            changed = true
        }
        if changed { publishSubagents() }
    }

    private func finishTask(_ id: String, status: AgentSubagent.Status, summary: String?) {
        if let agent = subagents.first(where: { $0.id == id }) {
            subagents.removeAll { $0.id == id }
            retire(agent, status: status, summary: summary)
            publishSubagents()
        } else if let summary, let index = finishedSubagents.firstIndex(where: { $0.id == id }),
                  let line = agentSubagentText(summary) {
            // `task_updated` finished it first; the notification brings its report.
            finishedSubagents[index].activity = line
            publishSubagents()
        }
        // A background agent's row said only that it launched; its report replaces that.
        guard let summary, !summary.isEmpty, let toolUseID = backgroundTasks.removeValue(forKey: id),
              var item = backgroundTools.removeValue(forKey: toolUseID) else { return }
        var activity = item.tool ?? agentToolActivity(name: item.text, input: nil)
        // A shell's result names its output file, which its row reads after it ends.
        let outputFile = activity.presentsCommand ? activity.output.flatMap { AgentBackgroundShell.outputFile(in: $0, task: id) } : nil
        activity.output = outputFile.map { summary + "\n\nOutput was written to: " + $0.path } ?? summary
        activity.outputIsJSON = false
        activity.status = status == .completed ? .completed : status == .failed ? .failed : .interrupted
        activity.completedAt = Date()
        item.tool = activity
        item.detail = summary
        item.isComplete = true
        var context = item.workContext ?? AgentChatWorkContext()
        context.sourceStatus = status == .completed ? "completed" : status == .failed ? "failed" : "cancelled"
        item.workContext = context
        item.updatedAt = Date()
        onEvent(.item(item))
    }

    /// Whether `message` is a nested agent's notification, which ends nothing at the top.
    func isNestedTaskNotification(_ message: [String: Any]) -> Bool {
        guard message["type"] as? String == "system", message["subtype"] as? String == "task_notification",
              let id = message["task_id"] as? String else { return false }
        return nestedTasks.contains(id)
    }

    /// What a tool's result tells beyond its row: task list changes, wakeups and crons, a
    /// workflow's folders, and which agent a launch started.
    private func observeToolResult(id: String, name: String, result: Any?, output: String?, failed: Bool) {
        holds.toolResult(id: id, result: result, failed: failed)
        if ClaudeTaskList.toolNames.contains(name), !failed, let taskListID,
           taskList.apply(tool: name, input: toolInputs[id], result: result ?? output) {
            onEvent(.item(taskList.planItem(listID: taskListID)))
        }
        if let handles = ClaudeWorkflowProgress.runHandles(result),
           let task = workflowTools.first(where: { $0.value == id })?.key ?? (result as? [String: Any])?["taskId"] as? String {
            workflows[task] = ClaudeWorkflowProgress.merge(workflows[task], runHandles: handles, message: [:])
            if workflowTools[task] == nil, workflowTools.count < 256 { workflowTools[task] = id }
        }
        if ["Agent", "Task"].contains(name), let agent = output.flatMap(Self.launchedAgentID), agentTools[agent] == nil, agentTools.count < 512 {
            agentTools[agent] = id
        }
        toolInputs.removeValue(forKey: id)
    }

    /// The agent an Agent call's result names in its `agentId: … (use SendMessage …)` trailer.
    static func launchedAgentID(_ output: String) -> String? {
        guard let line = output.split(separator: "\n").last(where: { $0.hasPrefix("agentId: ") }) else { return nil }
        let rest = line.dropFirst(9)
        guard let end = rest.firstIndex(of: " "), rest[end...].hasPrefix(" (use SendMessage") else { return nil }
        let id = String(rest[..<end])
        return !id.isEmpty && id.utf8.count <= 128 && id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) ? id : nil
    }

    /// Tasks an agent creates show in the conversation's list: an agent's `TaskCreate`
    /// result is only the text `Task #3 created successfully: <subject>`.
    private func observeChildTasks(_ message: [String: Any]) {
        guard let taskListID, message["type"] as? String == "user",
              let content = (message["message"] as? [String: Any])?["content"] as? [[String: Any]] else { return }
        var changed = false
        for block in content where block["type"] as? String == "tool_result" && block["is_error"] as? Bool != true {
            let text = block["content"] as? String
                ?? (block["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if let text, taskList.applyCreatedText(text) { changed = true }
        }
        if changed { onEvent(.item(taskList.planItem(listID: taskListID))) }
    }

    /// Block types that call a tool: client tools, and those Anthropic's servers or an MCP
    /// connector run.
    static let toolUseTypes: Set<String> = ["tool_use", "server_tool_use", "mcp_tool_use"]
    /// Results of tools that ran on Anthropic's servers, typed by tool.
    static let serverToolResultTypes: Set<String> = [
        "mcp_tool_result", "advisor_tool_result", "bash_code_execution_tool_result", "code_execution_tool_result",
        "text_editor_code_execution_tool_result", "tool_search_tool_result", "web_fetch_tool_result", "web_search_tool_result",
    ]

    /// `tool_use_meta`: each tool call's display name, with its server's for an MCP tool.
    static func toolUseMeta(_ value: Any?) -> [String: String] {
        var names: [String: String] = [:]
        for entry in (value as? [Any] ?? []).prefix(256) {
            guard let entry = entry as? [String: Any], let id = entry["id"] as? String, id.utf8.count <= 512,
                  let title = agentSubagentText(entry["display_name"]).map({ String($0.prefix(200)) }) else { continue }
            let server = agentSubagentText(entry["server_display_name"]).map { String($0.prefix(200)) }
            names[id] = server.map { "\($0): \(title)" } ?? title
        }
        return names
    }

    /// Completes a server tool's row with its typed result.
    private func serverToolResult(id: String, type: String, block: [String: Any]) {
        var item = tools[id] ?? AgentChatItem(id: id, kind: .tool, text: "Tool", isComplete: false)
        var activity = item.tool ?? agentToolActivity(name: item.text, input: nil)
        let content = block["content"]
        let errorCode = (content as? [String: Any])?["error_code"] as? String
        let failed = block["is_error"] as? Bool == true || errorCode != nil
            || ((content as? [String: Any])?["type"] as? String)?.hasSuffix("_error") == true
        let output = agentToolOutput(content)
        activity.output = errorCode.map { "Failed: " + $0.replacingOccurrences(of: "_", with: " ") } ?? output
        activity.outputIsJSON = errorCode == nil && agentToolOutputIsJSON(content)
        if type == "web_search_tool_result" {
            let results = (content as? [[String: Any]] ?? []).prefix(32).compactMap { result -> AgentToolActivity.WebResult? in
                guard result["type"] as? String == "web_search_result" else { return nil }
                return AgentToolActivity.WebResult(title: result["title"] as? String, url: result["url"] as? String)
            }
            if !results.isEmpty { activity.webResults = results }
        }
        activity.status = failed ? .failed : .completed
        activity.completedAt = Date()
        item.tool = activity
        item.detail = activity.output
        item.isComplete = true
        var context = item.workContext ?? AgentChatWorkContext()
        context.sourceStatus = failed ? "failed" : "completed"
        item.workContext = context
        tools[id] = item
        onToolSettled?(id)
        onEvent(.item(item))
    }

    func capturePlan(nativeID: String?, name: String?, input: Any?) {
        guard let nativeID, let name, let item = agentClaudePlanItem(nativeID: nativeID, name: name, input: input) else { return }
        onEvent(.item(item))
    }

    private func stream(_ event: [String: Any], source: AgentProviderJSON?) {
        switch event["type"] as? String {
        case "message_start":
            let message = event["message"] as? [String: Any]
            if let id = message?["id"] as? String, !id.isEmpty {
                messageID = id
                syntheticMessageID = nil
            } else {
                let synthetic = "claude-stream:\(UUID().uuidString)"
                messageID = synthetic
                syntheticMessageID = synthetic
            }
            streamUsage = message?["usage"] as? [String: Any]
            streamModel = message?["model"] as? String
            if let message { recordContext(message) }
        case "message_delta":
            // Its usage is the message's so far: a count it gives replaces the start's, one it
            // leaves out or sends as null keeps it.
            guard let delta = event["usage"] as? [String: Any], let start = streamUsage else { return }
            let merged = Self.mergeStreamUsage(start, delta)
            streamUsage = merged
            var message: [String: Any] = ["usage": merged]
            if let streamModel { message["model"] = streamModel }
            recordContext(message)
            blocks.removeAll()
            reasoningStreamBlocks.removeAll()
        case "content_block_start":
            guard let block = event["content_block"] as? [String: Any], let index = event["index"] as? Int else { return }
            if Self.toolUseTypes.contains(block["type"] as? String ?? ""), let id = block["id"] as? String {
                blocks[index] = id
                tool(block, originalInput: source?.value(at: [.key("event"), .key("content_block"), .key("input")]))
            } else if block["type"] as? String == "thinking", let messageID {
                let ordinal = nextReasoningBlock[messageID, default: 0]
                nextReasoningBlock[messageID] = ordinal + 1
                let id = "\(messageID):thinking:\(ordinal)"
                reasoningStreamBlocks[index] = id
                updateReasoning(id: id, text: block["thinking"] as? String ?? "", complete: false, append: true)
            } else if block["type"] as? String == "text", let text = block["text"] as? String, !text.isEmpty {
                append(text)
            }
        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any] else { return }
            if delta["type"] as? String == "text_delta", let text = delta["text"] as? String { append(text) }
            if delta["type"] as? String == "thinking_delta", let index = event["index"] as? Int,
               let id = reasoningStreamBlocks[index], let text = delta["thinking"] as? String {
                updateReasoning(id: id, text: text, complete: false, append: true)
            }
            if delta["type"] as? String == "input_json_delta", let index = event["index"] as? Int,
               let id = blocks[index], let fragment = delta["partial_json"] as? String {
                partialInputs[id, default: ""] += fragment
                showPartialInput(id)
            }
        case "content_block_stop":
            if let index = event["index"] as? Int, let id = reasoningStreamBlocks.removeValue(forKey: index) {
                updateReasoning(id: id, text: "", complete: true, append: true)
            }
            if let index = event["index"] as? Int, let id = blocks[index], var item = tools[id], let input = partialInputs[id] {
                item.detail = input
                item.tool = agentToolActivity(name: item.tool?.name ?? item.text, input: input, previous: item.tool)
                tools[id] = item
                onEvent(.item(item))
            }
        default: break
        }
    }

    private static let partialField = try? NSRegularExpression(
        pattern: #""(command|file_path|notebook_path|path|pattern|url|query|description)"\s*:\s*"((?:[^"\\]|\\.)*)""#)

    /// While Claude writes a tool's input, its path or command is sent as soon as it is
    /// complete, so a row writing a large file says which; each field is sent once.
    private func showPartialInput(_ id: String) {
        let unknown = tools[id]?.tool?.input.map { $0.isEmpty || $0 == "{}" } ?? true
        guard var item = tools[id], unknown || shownPartialFields[id] != nil,
              let partial = partialInputs[id], partial.utf8.count <= 256 * 1024, let pattern = Self.partialField else { return }
        var fields: [String: String] = [:]
        for match in pattern.matches(in: partial, range: NSRange(partial.startIndex..., in: partial)) {
            guard let key = Range(match.range(at: 1), in: partial), let value = Range(match.range(at: 2), in: partial) else { continue }
            let raw = "\"" + partial[value] + "\""
            fields[String(partial[key])] = (try? JSONDecoder().decode(String.self, from: Data(raw.utf8))) ?? String(partial[value])
        }
        guard !fields.isEmpty, fields != shownPartialFields[id] else { return }
        shownPartialFields[id] = fields
        item.tool = agentToolActivity(name: item.tool?.name ?? item.text, input: agentRuntimeJSON(fields), previous: item.tool)
        tools[id] = item
        onEvent(.item(item))
    }

    private func updateReasoning(id: String, text: String, complete: Bool, append: Bool) {
        var item = reasoning[id] ?? AgentChatItem(id: id, kind: .tool, text: "Thinking", detail: "", isComplete: false,
            workContext: .init(itemType: "reasoning", sourceStatus: "running"))
        item.detail = append ? (item.detail ?? "") + text : text
        item.isComplete = complete; item.updatedAt = Date()
        item.workContext?.sourceStatus = complete ? "completed" : "running"
        reasoning[id] = item
        if !(item.detail ?? "").isEmpty { onEvent(.item(item)) }
    }

    private func receiveReasoningSnapshot(_ message: [String: Any], messageID: String, model: String?, content: [[String: Any]]) {
        if let uuid = message["uuid"] as? String, !reasoningSnapshots.insert(uuid).inserted { return }
        for block in content {
            guard block["type"] as? String == "thinking" else {
                let update = lastThinking
                lastThinking = nil
                // Pinned Claude 5.1+ behavior: only the second consecutive
                // thinking block immediately before a tool is a prose update.
                if block["type"] as? String == "tool_use", let update,
                   update.messageID == messageID, update.followsThinking,
                   model.map(agentClaudeWritesUpdatesAsThinking) == true {
                    reasoning.removeValue(forKey: update.itemID)
                    texts[update.itemID] = update.text
                    onEvent(.item(AgentChatItem(id: update.itemID, kind: .assistant, text: update.text,
                        workContext: .init(itemType: "assistant_message", sourceStatus: "completed"))))
                }
                continue
            }
            let ordinal = snapshotReasoningBlock[messageID, default: 0]
            snapshotReasoningBlock[messageID] = ordinal + 1
            let id = "\(messageID):thinking:\(ordinal)"
            let text = (block["thinking"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? reasoning[id]?.detail ?? ""
            updateReasoning(id: id, text: text, complete: true, append: false)
            let previous = lastThinking
            lastThinking = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil
                : ThinkingUpdate(messageID: messageID, itemID: id, text: text, followsThinking: previous?.messageID == messageID)
        }
    }

    private func receiveCompaction(_ message: [String: Any]) {
        let subtype = message["subtype"] as? String
        if subtype == "status", var item = compaction, !item.isComplete,
           message["compact_result"] != nil || (message["status"] is NSNull && message["permissionMode"] == nil) {
            let result = message["compact_result"] as? String
            let status = result == "success" ? "completed" : result == "failed" ? "failed" : "interrupted"
            item.isComplete = true; item.updatedAt = Date(); item.workContext?.sourceStatus = status
            item.text = status == "completed" ? "Context compacted" : status == "failed" ? "Context compaction failed" : "Context compaction stopped"
            if status == "failed" { item.detail = message["compact_error"] as? String }
            compaction = status == "completed" ? item : nil
            onEvent(.item(item))
        }
        guard subtype == "compact_boundary" || (subtype == "status" && message["status"] as? String == "compacting") else { return }
        if subtype == "status", compaction?.isComplete == false { return }
        guard let id = (subtype == "compact_boundary" ? compaction?.id : nil) ?? message["uuid"] as? String else { return }
        let now = Date(), completed = subtype == "compact_boundary"
        if completed { onCompacted?() }
        var item = (completed ? compaction : nil) ?? AgentChatItem(id: id, kind: .tool, text: "Compacting context", isComplete: false,
            createdAt: now, workContext: .init(itemType: "compaction", sourceStatus: "running"))
        item.isComplete = completed; item.updatedAt = now
        item.text = completed ? "Context compacted" : "Compacting context"
        item.workContext?.sourceStatus = completed ? "completed" : "running"
        if completed, let metadata = message["compact_metadata"] as? [String: Any] {
            item.workContext?.beforeTokenCount = agentTokenCount(metadata["pre_tokens"]).flatMap { $0 <= 9_007_199_254_740_991 ? $0 : nil }
            item.workContext?.afterTokenCount = agentCompactionAfterTokens(metadata["post_tokens"])
            if let count = item.workContext?.afterTokenCount {
                let usage = AgentContextUsage(usedTokens: count, contextWindow: contextUsage?.contextWindow)
                contextUsage = usage
                onEvent(.contextUsage(usage))
                if let before = item.workContext?.beforeTokenCount { item.detail = "Context: \(before) → \(count) tokens" }
            }
        }
        compaction = completed ? nil : item; onEvent(.item(item))
    }

    private func recordContext(_ message: [String: Any]) {
        guard let usage = message["usage"] as? [String: Any], let tokens = Self.contextTokens(usage) else { return }
        let model = message["model"] as? String
        let current = AgentContextUsage(usedTokens: tokens, contextWindow: model.flatMap(contextWindow))
        contextModel = model
        guard current != contextUsage else { return }
        contextUsage = current
        onEvent(.contextUsage(current))
    }

    /// The window Claude Code reported for `model`. It drops a `[1m]` suffix before sending a
    /// model, so the window of `claude-opus-5-5[1m]` is reported under `claude-opus-5-5`.
    private func contextWindow(_ model: String) -> Int? {
        if let window = contextWindows[model] { return window }
        let plain = AgentModelCatalogService.claudeWithoutLongContext(model)
        return contextWindows[plain] ?? contextWindows.first { AgentModelCatalogService.claudeWithoutLongContext($0.key) == plain }?.value
    }

    /// The tokens a message's request held in context. After an advisor call the message's
    /// totals count the same context twice, so its last `message` iteration is read instead.
    static func contextTokens(_ usage: [String: Any]) -> Int? {
        let sample = (usage["iterations"] as? [[String: Any]])?.last { $0["type"] as? String == "message" } ?? usage
        guard let input = agentTokenCount(sample["input_tokens"]) else { return nil }
        var tokens = input
        for key in ["cache_read_input_tokens", "cache_creation_input_tokens"] {
            let count: Int
            if let value = sample[key], !(value is NSNull) {
                guard let parsed = agentTokenCount(value) else { return nil }
                count = parsed
            } else if key == "cache_creation_input_tokens", let split = ClaudeUsageBreakdown.cacheCreationSplit(sample) {
                count = (split.fiveMinute ?? 0) + (split.oneHour ?? 0)
            } else { count = 0 }
            let sum = tokens.addingReportingOverflow(count)
            guard !sum.overflow else { return nil }
            tokens = sum.partialValue
        }
        return tokens
    }

    /// `message_delta` usage merged into `message_start`'s: counts are cumulative for the
    /// message, so a delta's replaces the start's, and one that is null or absent keeps it.
    static func mergeStreamUsage(_ start: [String: Any], _ delta: [String: Any]) -> [String: Any] {
        var merged = start
        for key in ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens"] {
            if let value = agentTokenCount(delta[key]) { merged[key] = value }
        }
        for key in ["iterations", "cache_creation", "output_tokens_details"] where delta[key] != nil && !(delta[key] is NSNull) {
            merged[key] = delta[key]
        }
        return merged
    }

    /// Claude compacts this many tokens short of a window set below the model's own.
    static let autoCompactReserve = 33_000

    /// From this version a resumed session's `modelUsage` ledger carries its earlier spend.
    static let ledgerRestoringVersion = "2.1.280"

    /// `CLAUDE_CODE_AUTO_COMPACT_WINDOW` in tokens: a count, or one with `k` or `m`, such as
    /// `400k` or `1M`. Nil outside the 100,000 to 1,000,000 Claude Code takes.
    static func autoCompactWindow(_ raw: String?) -> Int? {
        guard var text = raw?.trimmingCharacters(in: .whitespaces).lowercased(), !text.isEmpty, text.count <= 32 else { return nil }
        var scale = 1.0
        if text.hasSuffix("k") { scale = 1_000; text.removeLast() } else if text.hasSuffix("m") { scale = 1_000_000; text.removeLast() }
        guard let number = Double(text.trimmingCharacters(in: .whitespaces)), number.isFinite, number > 0 else { return nil }
        let tokens = (number * scale).rounded()
        guard tokens >= 100_000, tokens <= 1_000_000 else { return nil }
        return Int(tokens)
    }

    /// When Claude compacts by itself: `autoCompactReserve` short of a window set below the
    /// model's; a window at or above the model's never applies.
    static func autoCompactThreshold(window: Int?, contextWindow: Int?) -> Int? {
        guard let window, window > autoCompactReserve, contextWindow.map({ window < $0 }) ?? true else { return nil }
        return window - autoCompactReserve
    }

    private func append(_ text: String) {
        guard let id = messageID, !text.isEmpty else { return }
        if texts[id] == nil {
            texts[id] = ""
            onEvent(.item(AgentChatItem(id: id, kind: .assistant, text: "", isComplete: false)))
        }
        texts[id, default: ""] += text
        streamedIDs.insert(id)
        onEvent(.textDelta(id: id, text: text))
    }

    private func tool(_ block: [String: Any], originalInput: String?, displayName: String? = nil) {
        guard let id = block["id"] as? String else { return }
        var item = tools[id] ?? AgentChatItem(id: id, kind: .tool, text: block["name"] as? String ?? "Tool",
                                            isComplete: false)
        let name = item.tool?.name ?? block["name"] as? String ?? item.text
        let input = agentRuntimeJSON(block["input"], originalJSON: originalInput)
        item.detail = item.tool?.output ?? input
        item.tool = agentToolActivity(name: name, input: input, previous: item.tool)
        // An MCP tool's own title, such as “Linear: Create issue”, names its row.
        if let displayName { item.text = displayName }
        tools[id] = item
        onEvent(.item(item))
    }
}

/// Shared provider presentation extraction; raw input is always retained alongside its output.
internal func agentToolActivity(name: String, input: String?, previous: AgentToolActivity? = nil) -> AgentToolActivity {
    var activity = previous ?? AgentToolActivity(name: name, category: AgentToolActivity.category(for: name),
                                                status: .running, startedAt: Date())
    activity.name = name
    activity.category = AgentToolActivity.category(for: name)
    activity.presentation = agentClaudeToolPresentation(name)
    let normalizedCategory = AgentToolActivity.category(for: agentNormalizedClaudeToolName(name))
    if normalizedCategory != .other { activity.category = normalizedCategory }
    if activity.presentation == .fileChange, activity.fileChangeDetails == nil {
        activity.fileChangeDetails = .init(fileName: "\(name) result")
    }
    if let input { activity.input = input }
    guard let data = input?.data(using: .utf8),
          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return activity }
    let paths = ["file_path", "notebook_path", "path", "filename", "fileName", "filePath"].compactMap { object[$0] as? String }
    if !paths.isEmpty { activity.filePaths = Array(Set(paths)).sorted() }
    if let url = object["url"] as? String { activity.urls = [url] }
    if activity.presentation == .webSearch { agentUpdateClaudeWebSearch(&activity, result: nil) }
    if activity.presentation == .fileChange {
        activity.fileChangeDetails = .init(fileName: paths.first ?? "\(name) result", diff: activity.fileChangeDetails?.diff)
    }
    if activity.presentation == .fileChange, let path = paths.first {
        if let old = object["old_string"] as? String, let new = object["new_string"] as? String {
            let diff = old.components(separatedBy: "\n").map { "-" + $0 }.joined(separator: "\n")
                + "\n" + new.components(separatedBy: "\n").map { "+" + $0 }.joined(separator: "\n")
            activity.fileChanges = [.init(path: path, diff: diff, kind: "update")]
        } else if let content = object["content"] as? String {
            activity.fileChanges = [.init(path: path, diff: content.components(separatedBy: "\n").map { "+" + $0 }.joined(separator: "\n"), kind: "write")]
        }
    }
    return activity
}

/// A provider's short subagent label, on one line and bounded for the snapshot.
internal func agentSubagentText(_ value: Any?) -> String? {
    guard let text = value as? String else { return nil }
    let line = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    guard !line.isEmpty else { return nil }
    return line.utf8.count <= 1024 ? line : String(line.prefix(240))
}

/// A finished task's provider status, or nil while it still runs.
internal func agentSubagentFinish(_ status: String) -> AgentSubagent.Status? {
    switch status {
    case "completed": return .completed
    case "failed", "error": return .failed
    case "killed", "stopped", "cancelled", "interrupted": return .stopped
    default: return nil
    }
}

/// Whether a failed tool's result says the user or a permission rule refused it. A
/// command's own "Permission denied" (a file it couldn't open) is an ordinary failure.
internal func agentToolDenied(_ output: String?) -> Bool {
    let output = (output ?? "").lowercased()
    return (output.contains("permission to use") && output.contains("denied")) || output.contains("user denied") || output.contains("user rejected")
        || output.contains("user declined tool execution")
        || output.contains("tool use was rejected")
}

internal func agentToolOutput(_ value: Any?) -> String? {
    if let text = value as? String { return text }
    if let object = value as? [String: Any], let content = object["content"] {
        return agentToolOutput(content)
    }
    if let content = value as? [[String: Any]] {
        let text = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
        if !text.isEmpty { return text }
    }
    return agentRuntimeJSON(value)
}

internal func agentToolOutputIsJSON(_ value: Any?) -> Bool {
    guard let value, !(value is String) else { return false }
    if let object = value as? [String: Any], let content = object["content"] { return agentToolOutputIsJSON(content) }
    if let content = value as? [[String: Any]], !content.compactMap({ $0["text"] as? String }).joined(separator: "\n").isEmpty { return false }
    return true
}

internal func agentToolObservedDate(_ value: Any?) -> Date? {
    guard let string = value as? String else { return nil }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.date(from: string) ?? ISO8601DateFormatter().date(from: string)
}

/// Pinned ClaudeAdapterV2 classification; unknown/MCP tools request command access.
internal func agentClaudeApprovalKind(_ tool: String) -> String {
    let normalized = agentNormalizedClaudeToolName(tool)
    switch normalized {
    case "edit", "multiedit", "notebookedit", "write": return "file-change"
    case "glob", "grep", "ls", "read": return "file-read"
    default: return "command"
    }
}

internal func agentClaudeWritesUpdatesAsThinking(_ model: String) -> Bool {
    guard let regex = try? NSRegularExpression(pattern: #"claude-[a-z]+-(\d+)(?:-(\d{1,2}))?(?!\d)"#),
          let match = regex.firstMatch(in: model, range: NSRange(model.startIndex..., in: model)),
          let majorRange = Range(match.range(at: 1), in: model), let major = Int(model[majorRange]) else { return false }
    let minor = Range(match.range(at: 2), in: model).flatMap { Int(model[$0]) } ?? 0
    return major > 5 || (major == 5 && minor >= 1)
}

/// One agent's own steps: its tool calls and text, rebuilt by a nested runtime from
/// the messages Claude tags with the agent's tool ID. Held in memory with its
/// provider process, keeping the newest `maxItems` within `maxBytes`.
final class AgentSubagentTranscript: @unchecked Sendable {
    static let maxItems = 200
    static let maxBytes = 256 * 1024
    static let maxAgents = 16
    private static let maxField = 16 * 1024

    private(set) var items: [AgentChatItem] = []
    private(set) lazy var runtime = ClaudeAgentRuntime(onEvent: { [weak self] event in self?.apply(event) })
    /// A Codex agent's own thread, read the way the conversation's thread is.
    private(set) lazy var codexRuntime = CodexAgentRuntime(onEvent: { [weak self] event in self?.apply(event) })

    private func apply(_ event: AgentRuntimeEvent) {
        switch event {
        case .item(let item), .toolItem(let item, _): upsert(item)
        case .textDelta(let id, let text):
            if let index = items.firstIndex(where: { $0.id == id }) {
                items[index].text = Self.clip(items[index].text + text)
            } else { upsert(AgentChatItem(id: id, kind: .assistant, text: text, isComplete: false)) }
        default: return
        }
        bound()
    }

    /// The agent ended: nothing of its own is still running.
    func finish() {
        AgentSessions.finishItems(&items)
    }

    private func upsert(_ source: AgentChatItem) {
        var item = source
        item.text = Self.clip(item.text)
        item.detail = item.detail.map(Self.clip)
        if var tool = item.tool {
            tool.input = tool.input.map(Self.clip)
            tool.output = tool.output.map(Self.clip)
            item.tool = tool
        }
        item.attachments = nil
        if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = item }
        else { items.append(item) }
    }

    private func bound() {
        if items.count > Self.maxItems { items.removeFirst(items.count - Self.maxItems) }
        var bytes = items.reduce(0) { $0 + $1.transcriptByteCount }
        while bytes > Self.maxBytes, items.count > 1 { bytes -= items.removeFirst().transcriptByteCount }
    }

    private static func clip(_ text: String) -> String {
        guard text.utf8.count > maxField else { return text }
        return String(decoding: text.utf8.prefix(maxField), as: UTF8.self) + "\n[Truncated]"
    }
}

/// A Claude message's or result's usage, read the way Claude Code reports it.
struct ClaudeUsageBreakdown: Equatable {
    var input: Int?
    var cacheRead: Int?
    /// Tokens written to the prompt cache, from `cache_creation_input_tokens` or, without it,
    /// the sum of its five-minute and one-hour parts.
    var cacheCreation: Int?
    var cacheCreationFiveMinute: Int?
    var cacheCreationOneHour: Int?
    var output: Int?
    /// The output tokens spent thinking, at most `output`.
    var thinking: Int?

    init(_ usage: [String: Any]?) {
        let usage = usage ?? [:]
        input = agentTokenCount(usage["input_tokens"])
        cacheRead = agentTokenCount(usage["cache_read_input_tokens"])
        let split = Self.cacheCreationSplit(usage)
        cacheCreationFiveMinute = split?.fiveMinute
        cacheCreationOneHour = split?.oneHour
        cacheCreation = agentTokenCount(usage["cache_creation_input_tokens"])
            ?? split.map { ($0.fiveMinute ?? 0) + ($0.oneHour ?? 0) }
        output = agentTokenCount(usage["output_tokens"])
        let thinking = agentTokenCount((usage["output_tokens_details"] as? [String: Any])?["thinking_tokens"])
        self.thinking = thinking.map { value in output.map { Swift.min(value, $0) } ?? value }
    }

    /// `usage.cache_creation`'s split by cache lifetime; nil when it gives neither part.
    static func cacheCreationSplit(_ usage: [String: Any]) -> (fiveMinute: Int?, oneHour: Int?)? {
        guard let creation = usage["cache_creation"] as? [String: Any] else { return nil }
        let fiveMinute = agentTokenCount(creation["ephemeral_5m_input_tokens"])
        let oneHour = agentTokenCount(creation["ephemeral_1h_input_tokens"])
        return fiveMinute == nil && oneHour == nil ? nil : (fiveMinute, oneHour)
    }
}

/// Claude Code's `modelUsage`: each model's input (with cache reads and writes) and output
/// over the whole process, which grows with every request, its agents' and compaction's too.
struct ClaudeModelLedger: Equatable {
    struct Usage: Equatable {
        var input: Int
        var output: Int
    }
    var models: [String: Usage] = [:]

    init() {}

    /// Nil when absent, empty or unreadable: a process that did work never reports an empty ledger.
    init?(_ value: Any?) {
        guard let entries = value as? [String: Any], !entries.isEmpty, entries.count <= 256 else { return nil }
        for (model, entry) in entries {
            let fields = entry as? [String: Any] ?? [:]
            guard let input = agentTokenCount(fields["inputTokens"]), let output = agentTokenCount(fields["outputTokens"]) else { return nil }
            let cached = (agentTokenCount(fields["cacheReadInputTokens"]) ?? 0) + (agentTokenCount(fields["cacheCreationInputTokens"]) ?? 0)
            models[model] = Usage(input: input + cached, output: output)
        }
    }

    /// What the ledger grew by to reach `current`; nil when a counter went backwards or a
    /// model vanished, as when the CLI's ledger restarted.
    func delta(to current: ClaudeModelLedger) -> Usage? {
        for (model, before) in models {
            guard let after = current.models[model], after.input >= before.input, after.output >= before.output else { return nil }
        }
        var total = Usage(input: 0, output: 0)
        for (model, after) in current.models {
            total.input += after.input - (models[model]?.input ?? 0)
            total.output += after.output - (models[model]?.output ?? 0)
        }
        return total
    }
}

/// Whether dotted version `version` is at least `minimum`, comparing numbers part by part.
internal func agentVersion(_ version: String, atLeast minimum: String) -> Bool {
    func parts(_ text: String) -> [Int] {
        text.split(separator: "-").first.map { $0.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 } } ?? []
    }
    let left = parts(version), right = parts(minimum)
    for index in 0..<max(left.count, right.count) {
        let a = index < left.count ? left[index] : 0, b = index < right.count ? right[index] : 0
        if a != b { return a > b }
    }
    return true
}
