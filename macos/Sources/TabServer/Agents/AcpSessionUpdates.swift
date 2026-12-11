import Foundation
import TabProtocol

// Agent Client Protocol `session/update` notifications as transcript items. Shapes are from
// the protocol's schema as Gemini CLI 0.70.0 and OpenCode 2.3.2 send them, and from the
// provider source's packages/provider-acp runtimeModel.ts, which reads the same variants.
internal final class AcpSessionUpdates {
    private let onEvent: @Sendable (AgentRuntimeEvent) -> Void
    private var items: [String: AgentChatItem] = [:]
    /// Tools that go on after their prompt ends, by ID, while they run: a shell command the
    /// agent waits on, or a scheduled wake. The agent replies by itself when they finish.
    private var outliving: Set<String> = []
    /// Tools still running when a turn ended, so a later update keeps their title and input.
    private var carried: [String: AgentChatItem] = [:]
    /// The order items began in, so a turn's end completes them in order.
    private var order: [String] = []
    /// The message or thought chunks without an ID of their own join, until something else starts.
    private var openMessage: String?
    private var openThought: String?
    private var counter = 0
    /// Every item ID this turn begins with, unique per runtime.
    private(set) var turnID = "acp-turn-0"
    private var turnNumber = 0
    /// The model the agent says it runs, from its options.
    var currentModel: String?
    /// Tool calls a turn that ended already settled, so a late update for one, as agents send
    /// after a cancelled prompt answers, doesn't look like new work.
    private var endedToolCalls: Set<String> = []
    /// Item IDs of tool calls that reuse a `toolCallId` an ended turn settled, by that ID, as
    /// agents that number their calls per prompt do: each gets an item of its own, so its
    /// updates aren't taken for the earlier call's and the earlier card stays as it was.
    private var reusedToolCalls: [String: String] = [:]
    /// Plans reported with `plan_update`, by `planId`, which outlive the turn that made them.
    private var plans: [String: AgentChatItem] = [:]
    /// Compactions by ID, which later updates and summary chunks patch in place.
    private var compactions: [String: AgentChatItem] = [:]

    init(onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) { self.onEvent = onEvent }

    /// v2's patch rule: a tool call field sent as `null` clears it. v1's `null` leaves it.
    var nullClears = false
    /// The user stopped the turn: a tool that fails as it ends was stopped, not failed.
    var interrupting = false
    /// A tool call update of this turn couldn't be read, so nothing is allowed by itself.
    var undecodableToolCall = false
    /// The output of a terminal Tab runs for the agent, which a tool call may embed by ID.
    var clientTerminalOutput: ((String) -> String?)?
    /// What each tool call's updates said, by item ID, for a permission request that names
    /// only its call.
    private var toolStates: [String: [String: Any]] = [:]
    /// Each tool call's content, as `tool_call_content_chunk` adds to it.
    private var toolContent: [String: [[String: Any]]] = [:]
    /// Terminals the agent runs itself and reports with `terminal_update`, by ID.
    private var agentTerminals: [String: (output: String, carry: Data, exit: Int?)] = [:]
    /// The tool call items that embed each terminal.
    private var terminalTools: [String: Set<String>] = [:]
    /// The preview of each Antigravity edit, worked out once, while the file held the old text.
    private var editPreviews: [String: AntigravityEditLocation.Preview] = [:]
    /// How a pending edit's file is read; tests replace it.
    var readPreEditFile: (String) -> String? = AntigravityEditLocation.readPreEditFile

    /// Whether a tool that outlives its prompt still runs, so the turn stays open after it.
    var holdsTurn: Bool { !outliving.isEmpty }

    /// Whether a tool call of this turn, or one carried from an earlier turn, still runs.
    var runsTools: Bool {
        !outliving.isEmpty || items.values.contains { $0.tool?.status == .running && !$0.isComplete }
    }

    /// Whether an update arriving between turns is for a tool call an ended turn already
    /// settled, rather than for new work or a tool that outlived its prompt.
    func isLateUpdate(_ update: [String: Any]) -> Bool {
        guard update["sessionUpdate"] as? String == "tool_call_update",
              let callID = update["toolCallId"] as? String else { return false }
        return endedToolCalls.contains(itemID(forToolCall: callID))
    }

    /// The transcript item of the tool call the agent names `callID` now.
    func itemID(forToolCall callID: String) -> String {
        reusedToolCalls[callID] ?? "acp-tool:" + callID
    }

    /// Separates surrounding assistant text or thought chunks around an application tool call.
    func breakOpenChunks() {
        openMessage = nil
        openThought = nil
    }

    /// Whether the agent's reply is under way: it sent output, and not yet the `usage_update`
    /// Antigravity ends each model reply with. Only for agents that end replies so.
    private(set) var replyOpen = false
    /// A steer came while a reply was open: the steer's answer, which comes in a reply of its
    /// own, starts a message of its own once this reply ends.
    private var breakAtReplyEnd = false

    /// The user steered the turn: what the agent says next answers the steer, after the reply
    /// it is writing now, if any, ends.
    func breakAfterReply() {
        if replyOpen { breakAtReplyEnd = true } else { breakOpenChunks() }
    }

    /// The agent goes on with its reply, as after a request it asked was answered.
    func replyResumed() { replyOpen = true }

    func beginTurn() {
        interrupting = false
        undecodableToolCall = false
        replyOpen = false
        breakAtReplyEnd = false
        turnNumber += 1
        turnID = "acp-turn-\(UUID().uuidString.prefix(8).lowercased())-\(turnNumber)"
        items.removeAll()
        order.removeAll()
        openMessage = nil
        openThought = nil
    }

    /// One `session/update`'s `update` object. Returns the `sessionUpdate` it was.
    @discardableResult
    func receive(_ update: [String: Any]) -> String? {
        guard let kind = update["sessionUpdate"] as? String else { return nil }
        if ["agent_message_chunk", "agent_thought_chunk", "tool_call", "tool_call_update", "agent_message", "agent_thought",
            "tool_call_content_chunk"].contains(kind) { replyOpen = true }
        switch kind {
        case "agent_message", "agent_thought":
            // v2 sends a whole message, which replaces what its chunks said so far.
            wholeMessage(update, thought: kind == "agent_thought")
        case "tool_call_content_chunk":
            guard let callID = update["toolCallId"] as? String, !callID.isEmpty,
                  let block = update["content"] as? [String: Any] else { return kind }
            let id = itemID(forToolCall: callID)
            var content = toolContent[id] ?? (toolStates[id]?["content"] as? [[String: Any]] ?? [])
            if content.count < 256 { content.append(block) }
            if toolContent.count >= 512 { toolContent.removeAll() }
            toolContent[id] = content
            toolCall(["sessionUpdate": "tool_call_update", "toolCallId": callID, "content": content])
        case "terminal_update", "terminal_output_chunk":
            terminal(update)
        case "agent_message_chunk":
            guard let text = Self.text(update["content"]), !text.isEmpty else { return kind }
            openThought = nil
            let id = chunkID(update, open: &openMessage, prefix: "msg")
            if items[id] == nil {
                remember(AgentChatItem(id: id, kind: .assistant, text: "", isComplete: false,
                                       workContext: .init(providerTurnID: turnID)))
            }
            items[id]?.text += text
            onEvent(.textDelta(id: id, text: text))
        case "agent_thought_chunk":
            guard let text = Self.text(update["content"]), !text.isEmpty else { return kind }
            openMessage = nil
            let id = chunkID(update, open: &openThought, prefix: "thought")
            var item = items[id] ?? AgentChatItem(id: id, kind: .tool, text: "Thinking", detail: "", isComplete: false,
                workContext: .init(providerTurnID: turnID, itemType: "reasoning", sourceStatus: "running"))
            item.detail = (item.detail ?? "") + text
            remember(item)
        case "tool_call", "tool_call_update":
            if stepList(update) { break }
            // A new tool separates the text around it; an update for one already shown, which
            // can come mid-token, doesn't, so a code fence or a word isn't split in two.
            if let callID = update["toolCallId"] as? String, items[itemID(forToolCall: callID)] == nil,
               carried[itemID(forToolCall: callID)] == nil {
                openMessage = nil
                openThought = nil
            }
            toolCall(update)
        case "plan":
            let entries = update["entries"] as? [[String: Any]] ?? []
            guard !entries.isEmpty else { return kind }
            remember(plan(id: "turn-plan:" + turnID, entries: entries))
        case "plan_update":
            guard let content = update["plan"] as? [String: Any], let item = identifiedPlan(content) else { return kind }
            if plans[item.id] == nil, plans.count >= 64, let oldest = plans.values.min(by: { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }) {
                plans.removeValue(forKey: oldest.id)
            }
            plans[item.id] = item
            remember(item)
        case "plan_removed":
            // A removal for a plan this runtime never saw is ignored, as the protocol asks.
            guard let planID = update["planId"] as? String, var item = plans.removeValue(forKey: Self.planItemID(planID)) else { return kind }
            item.isComplete = true
            item.updatedAt = Date()
            item.workContext?.planStatus = "superseded"
            item.workContext?.sourceStatus = "completed"
            if items[item.id] != nil { items[item.id] = item }
            onEvent(.item(item))
        case "available_commands_update":
            let rows = update["availableCommands"] as? [[String: Any]] ?? []
            onEvent(.commandDescriptors(Self.commands(rows)))
        case "usage_update":
            replyOpen = false
            if breakAtReplyEnd {
                breakAtReplyEnd = false
                breakOpenChunks()
            }
            guard let used = agentTokenCount(update["used"]) else { return kind }
            onEvent(.contextUsage(AgentContextUsage(usedTokens: used, contextWindow: agentContextWindow(update["size"]))))
        case "notice":
            notice(update)
        case "compaction_update":
            compaction(update)
        case "compaction_summary_chunk":
            guard let compactionID = update["compactionId"] as? String, let text = Self.text(update["content"]) else { return kind }
            let id = "acp-compaction:" + compactionID
            var item = items[id] ?? compactions[id] ?? Self.compactionItem(id: id, status: "in_progress", turnID: turnID)
            item.detail = String(((item.detail ?? "") + text).suffix(Self.toolTextLimit))
            item.updatedAt = Date()
            compactions[id] = item
            remember(item)
        default:
            // user_message_chunk is the agent's echo of a prompt the transcript already holds;
            // mode, option and session-info changes are the runtime's; the rest aren't shown.
            break
        }
        return kind
    }

    /// Completes every open item as the turn ended: done, or stopped when `interrupted`.
    func endTurn(interrupted: Bool, failed: Bool = false) {
        for id in order where outliving.contains(id) && !interrupted && !failed {
            if let item = items[id] { carried[id] = item }
        }
        if interrupted || failed {
            outliving.removeAll()
            // Tools carried from earlier turns stop with this one.
            for id in carried.keys { endedToolCalls.insert(id) }
            carried.removeAll()
        }
        if carried.count > 64 { carried.removeAll() }
        if endedToolCalls.count > 512 { endedToolCalls.removeAll(); reusedToolCalls.removeAll() }
        for id in order where id.hasPrefix("acp-tool:") && carried[id] == nil { endedToolCalls.insert(id) }
        for id in order {
            guard var item = items[id], !item.isComplete else { continue }
            item.isComplete = true
            item.updatedAt = Date()
            let status = failed ? "failed" : interrupted ? "interrupted" : "completed"
            switch item.workContext?.itemType {
            case "reasoning":
                item.workContext?.sourceStatus = status == "completed" ? "completed" : "interrupted"
            case "todo_list":
                item.workContext?.sourceStatus = status
            default:
                if var tool = item.tool {
                    if tool.status == .running { tool.status = failed ? .failed : interrupted ? .interrupted : .completed }
                    tool.completedAt = tool.completedAt ?? Date()
                    item.tool = tool
                    item.workContext?.sourceStatus = status
                }
            }
            items[id] = item
            onEvent(.item(item))
        }
        items.removeAll()
        order.removeAll()
        openMessage = nil
        openThought = nil
        replyOpen = false
        breakAtReplyEnd = false
    }

    // MARK: Pieces

    private func remember(_ item: AgentChatItem) {
        if items[item.id] == nil { order.append(item.id) }
        items[item.id] = item
        onEvent(.item(item))
    }

    /// A chunk's item: its message ID when it has one, else the one still open, else a new one.
    private func chunkID(_ update: [String: Any], open: inout String?, prefix: String) -> String {
        if let message = update["messageId"] as? String, !message.isEmpty {
            let id = "acp-\(prefix):\(turnID):\(message)"
            open = id
            return id
        }
        if let open { return open }
        counter += 1
        let id = "acp-\(prefix):\(turnID):\(counter)"
        open = id
        return id
    }

    private func toolCall(_ update: [String: Any]) {
        guard let callID = update["toolCallId"] as? String, !callID.isEmpty else { return }
        if update["sessionUpdate"] as? String == "tool_call", endedToolCalls.contains(itemID(forToolCall: callID)) {
            // A new call under an ID an ended turn used: an item of this turn's own.
            reusedToolCalls[callID] = "acp-tool:\(turnID):\(callID)"
        }
        let id = itemID(forToolCall: callID)
        // Its turn already settled it; a late update would bring it back as new work.
        if update["sessionUpdate"] as? String == "tool_call_update", endedToolCalls.contains(id) { return }
        let previous = items[id] ?? carried[id]
        var update = update
        remember(state: update, id: id)
        if update["content"] as? [[String: Any]] != nil { toolContent[id] = nil }
        if let swarm = Self.swarmPresentation(update, state: toolStates[id]) {
            update["title"] = swarm.title
            update["kind"] = swarm.kind
        }
        // Antigravity sends its edit's text only as input: placed at its lines while the
        // file still holds the old text, once.
        if editPreviews[id] == nil, let raw = (update["rawInput"] ?? toolStates[id]?["rawInput"]) as? [String: Any],
           let preview = antigravityEditPreview(raw: raw, update: update, state: toolStates[id], firstSeen: previous == nil) {
            if editPreviews.count >= 256 { editPreviews.removeAll() }
            editPreviews[id] = preview
        }
        let clears = { (key: String) in self.nullClears && update[key] is NSNull }
        let kind = (update["kind"] as? String) ?? (clears("kind") ? nil : previous?.tool?.name.flatMap { Self.kinds[$0] })
        var title = (update["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (clears("title") ? nil : previous?.text) ?? kind ?? "Tool"
        var activity = previous?.tool ?? AgentToolActivity(name: kind ?? "other", status: .running, startedAt: Date())
        if let kind {
            activity.name = kind
            activity.category = Self.category(kind, title: title)
            activity.presentation = Self.presentation(kind)
        } else if activity.category == nil {
            activity.category = AgentToolActivity.category(for: title)
        }
        if clears("rawInput") { activity.input = nil }
        if clears("content") { activity.output = nil }
        if clears("locations") { activity.filePaths = nil }
        if let raw = update["rawInput"] as? [String: Any], !raw.isEmpty {
            let cleaned = Self.stripToolSummary(raw)
            if activity.presentation == .command {
                let line = (cleaned["command"] ?? cleaned["cmd"] ?? cleaned["CommandLine"] ?? cleaned["command_line"] ?? cleaned["commandLine"]) as? String
                activity.input = Self.boundCommandLine(line ?? agentRuntimeJSON(cleaned) ?? "")
            } else {
                activity.input = agentRuntimeJSON(cleaned)
            }
            if let url = cleaned["url"] as? String { activity.urls = [url] }
            if let query = (cleaned["query"] as? String) ?? (cleaned["pattern"] as? String) { activity.searchPatterns = [query] }
        }
        if let proxied = Self.proxiedMCPTool(update["rawInput"] as? [String: Any]) {
            if mcpTools.count >= 512 { mcpTools.removeAll() }
            mcpTools[id] = proxied.name
            activity.input = proxied.arguments.flatMap { agentRuntimeJSON($0) }
        }
        let mcpTool = mcpTools[id]
        if let mcpTool {
            // Antigravity's call_mcp_tool reaches an MCP tool its context left out, as a
            // command titled "MCP Tool <tool>": it shows as the tool it calls.
            title = mcpTool
            activity.name = mcpTool
            activity.category = .other
            activity.presentation = .dynamicTool
        }
        if AntigravityChildren.isLaunch(update, title: title) || KiroAcp.isSubagentLaunch(update) {
            // `invoke_subagent` returns at once, and Kiro's `invoke_sub_agent` runs its child in
            // the session: either child shows with the conversation's agents.
            activity.category = .subagent
            activity.presentation = .subagent
        }
        let webSearch = kind == nil || kind == "search" || kind == "fetch" ? Self.webSearchTitle(title) : false
        if webSearch {
            title = "Web search"
            activity.category = .web
            activity.presentation = .webSearch
        }
        let paths = (update["locations"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
        if !paths.isEmpty { activity.filePaths = Array(paths.prefix(64)) }
        if let content = update["content"] as? [[String: Any]] {
            let texts = content.compactMap { block -> String? in
                switch block["type"] as? String {
                case "content": return Self.text(block["content"])
                case "terminal":
                    // A terminal the call embeds shows its output, Tab's or the agent's own.
                    guard let terminal = block["terminalId"] as? String, !terminal.isEmpty else { return nil }
                    if terminalTools[terminal] == nil, terminalTools.count >= 256 { terminalTools.removeAll() }
                    terminalTools[terminal, default: []].insert(callID)
                    return clientTerminalOutput?(terminal) ?? agentTerminals[terminal]?.output ?? "[terminal \(terminal)]"
                default: return nil
                }
            }
            if !texts.isEmpty { activity.output = Self.boundOutput(texts.joined(separator: "\n")) }
        }
        // An ACP diff wins; Antigravity's input previews the edit only until one arrives.
        let diffs = Self.diffChanges(update)
        let preview = editPreviews[id]
        let changes = !diffs.isEmpty ? diffs : activity.fileChanges?.isEmpty ?? true ? previewChanges(update, preview: preview) : []
        if !changes.isEmpty {
            activity.fileChanges = Array(changes.prefix(64))
            activity.filePaths = changes.map(\.path)
            activity.presentation = .fileChange
            activity.category = .edit
            activity.fileChangeDetails = .init(fileName: changes[0].path, diff: changes[0].diff,
                operations: changes.map { .init(operation: $0.kind ?? "update", path: $0.path) })
        }
        if let raw = update["rawOutput"] as? [String: Any] {
            let metadata = raw["metadata"] as? [String: Any]
            if let exit = (raw["exitCode"] ?? raw["exit_code"] ?? metadata?["exit"]) as? Int { activity.exitCode = exit }
            // agy reports a command's output as `combinedOutput`, stdout and stderr together.
            if activity.output == nil, let output = (raw["combinedOutput"] ?? raw["combined_output"] ?? raw["output"]
                                                         ?? raw["stdout"] ?? raw["error"]) as? String, !output.isEmpty {
                activity.output = Self.boundOutput(output)
            }
        } else if activity.output == nil, let output = update["rawOutput"] as? String, !output.isEmpty {
            activity.output = Self.boundOutput(output)
        }
        if webSearch, let output = activity.output {
            // Antigravity's search answers with its sources as text: "Sources:\n<https://…>".
            let urls = Self.citedURLs(output)
            if !urls.isEmpty { activity.webResults = urls.map { .init(url: $0) } }
        }
        let status = (update["status"] as? String) ?? (previous == nil ? "pending" : nil)
        switch status {
        case "completed":
            activity.status = (activity.exitCode ?? 0) == 0 ? .completed : .failed
            activity.completedAt = Date()
        case "failed":
            // A tool the user's stop cut short was stopped, not failed.
            activity.status = interrupting ? .interrupted : .failed
            activity.completedAt = Date()
        case "pending", "in_progress":
            activity.status = .running
        default:
            break
        }
        if activity.status == .failed, activity.presentation == .fileChange {
            // A failed edit changed nothing: the diff its input previewed would hide the error.
            activity.fileChanges = nil
            activity.fileChangeDetails = nil
            activity.presentation = .dynamicTool
        }
        let done = activity.status == .completed || activity.status == .failed || activity.status == .interrupted
        let raw = (update["rawInput"] as? [String: Any]) ?? previous.flatMap { $0.tool?.input?.data(using: .utf8) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        if !done, mcpTool == nil, Self.outlivesPrompt(kind: kind, title: title, rawInput: raw) { outliving.insert(id) } else { outliving.remove(id) }
        if done { carried[id] = nil }
        var item = AgentChatItem(id: id, kind: .tool, text: title, isComplete: done, tool: activity,
                                 createdAt: previous?.createdAt ?? Date(), updatedAt: Date(),
                                 workContext: .init(providerTurnID: turnID,
                                                    sourceStatus: done ? (activity.status == .failed ? "failed"
                                                        : activity.status == .interrupted ? "interrupted" : "completed") : "running"))
        item.detail = activity.presentation == .fileChange ? nil : activity.output
        remember(item)
    }

    /// Antigravity's `call_mcp_tool` calls, by item ID, with the MCP tool each calls.
    private var mcpTools: [String: String] = [:]

    /// The MCP tool a `call_mcp_tool` input names, `server.tool`, and its arguments.
    static func proxiedMCPTool(_ raw: [String: Any]?) -> (name: String, arguments: [String: Any]?)? {
        guard let server = (raw?["ServerName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !server.isEmpty,
              let tool = (raw?["ToolName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !tool.isEmpty else { return nil }
        return (String((server + "." + tool).prefix(256)), raw?["Arguments"] as? [String: Any])
    }

    /// Whether a tool's title names a web search, as Antigravity's "Web search" and
    /// "Running search_web" do.
    static func webSearchTitle(_ title: String) -> Bool {
        title.range(of: #"^\s*(?:web search|search the web|(?:run(?:ning)?\s+)?(?:web_search|search_web)\s*$)"#,
                    options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The links a search's text cites, without the punctuation or bracket that closes a citation.
    static func citedURLs(_ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"https?://[^\s<>"]+"#) else { return [] }
        let ns = text as NSString
        var seen = Set<String>()
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).prefix(64).compactMap { match in
            var url = ns.substring(with: match.range)
            while true {
                var trimmed = url
                while let last = trimmed.last, ".,;:".contains(last) { trimmed.removeLast() }
                if let close = trimmed.last, close == ")" || close == "]" {
                    let open: Character = close == ")" ? "(" : "["
                    if trimmed.filter({ $0 == open }).count < trimmed.filter({ $0 == close }).count { trimmed.removeLast() }
                }
                if trimmed == url { break }
                url = trimmed
            }
            return seen.insert(url).inserted ? url : nil
        }
    }

    /// Calls of Antigravity's `update_steps`, by `toolCallId`, while they run.
    private var stepLists: Set<String> = []

    /// Antigravity reports its checklist only as `update_steps` tool calls, never as ACP
    /// `plan` updates: a call carrying steps shows as the turn's plan, as a `plan` update
    /// would, and its tool row and updates naming it by ID only are left out. Says whether
    /// `update` was such a call.
    private func stepList(_ update: [String: Any]) -> Bool {
        guard let callID = update["toolCallId"] as? String, !callID.isEmpty else { return false }
        let kind = update["kind"] as? String
        if update["title"] as? String == "Run update_steps", kind == nil || kind == "other" {
            if stepLists.count >= 256 { stepLists.removeAll() }
            stepLists.insert(callID)
        }
        guard stepLists.contains(callID) else { return false }
        if let status = update["status"] as? String, status == "completed" || status == "failed" { stepLists.remove(callID) }
        guard let steps = (update["rawInput"] as? [String: Any])?["steps"] as? [[String: Any]] else { return true }
        let entries = steps.compactMap { step -> [String: Any]? in
            guard let title = step["title"] as? String else { return nil }
            let status = step["status"] as? String
            return ["content": title, "status": status == "done" ? "completed" : status ?? "pending"]
        }
        if !entries.isEmpty { remember(plan(id: "turn-plan:" + turnID, entries: entries)) }
        return true
    }

    /// A checklist: the legacy `plan` update's entries, or an `items` plan's.
    private func plan(id: String, entries: [[String: Any]]) -> AgentChatItem {
        let steps = entries.prefix(64).enumerated().map { index, entry -> [String: String] in
            let text = (entry["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let status = entry["status"] as? String
            var step = ["id": "step-\(index + 1)", "text": text.isEmpty ? "Step \(index + 1)" : String(text.prefix(2000)),
                        "status": status == "in_progress" ? "running" : status == "completed" ? "completed" : "pending"]
            if let priority = entry["priority"] as? String, ["high", "medium", "low"].contains(priority) { step["priority"] = priority }
            return step
        }
        let done = !steps.isEmpty && steps.allSatisfy { $0["status"] == "completed" }
        return AgentChatItem(id: id, kind: .tool, text: "Updated plan",
                             detail: agentRuntimeJSON(["steps": steps]), isComplete: done,
                             createdAt: items[id]?.createdAt ?? plans[id]?.createdAt ?? Date(), updatedAt: Date(),
                             workContext: .init(providerTurnID: turnID, itemType: "todo_list",
                                                sourceStatus: done ? "completed" : "running", planStatus: done ? "completed" : "active"))
    }

    /// The transcript item of a plan the agent identifies by `planId`.
    static func planItemID(_ planID: String) -> String { "acp-plan:" + planID }

    /// A `plan_update`'s plan, which replaces the whole plan with its ID: a checklist, or a
    /// Markdown document shown as a proposed plan.
    private func identifiedPlan(_ content: [String: Any]) -> AgentChatItem? {
        guard let planID = content["planId"] as? String, !planID.isEmpty, planID.utf8.count <= 512 else { return nil }
        let id = Self.planItemID(planID)
        switch content["type"] as? String {
        case "items":
            return plan(id: id, entries: content["entries"] as? [[String: Any]] ?? [])
        case "markdown":
            let markdown = (content["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !markdown.isEmpty else { return nil }
            return AgentChatItem(id: id, kind: .tool, text: "Proposed plan", detail: String(markdown.prefix(64_000)), isComplete: true,
                                 createdAt: items[id]?.createdAt ?? plans[id]?.createdAt ?? Date(), updatedAt: Date(),
                                 workContext: .init(providerTurnID: turnID, itemType: "proposed_plan",
                                                    sourceStatus: "completed", planStatus: "active"))
        default:
            return nil
        }
    }

    /// A live notice, with its severity: an `error` shows as an error card, others as notices
    /// that keep the severity in `sourceStatus`. A notice never fails or stops the turn.
    private func notice(_ update: [String: Any]) {
        let title = (update["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let description = (update["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard let text = [title, description].compactMap({ $0 }).joined(separator: ": ").nonEmpty else { return }
        let severity = (update["severity"] as? String).map { String($0.prefix(64)) }
        let context = severity == "error" ? AgentChatWorkContext(itemType: "error", sourceStatus: "error")
            : AgentChatWorkContext(sourceStatus: severity)
        onEvent(.item(AgentChatItem(kind: .notice, text: String(text.prefix(4000)), workContext: context)))
    }

    /// A `compaction_update`, which creates the compaction or patches it in place.
    private func compaction(_ update: [String: Any]) {
        guard let compactionID = update["compactionId"] as? String, !compactionID.isEmpty else { return }
        let id = "acp-compaction:" + compactionID
        let status = (update["status"] as? String).map { String($0.prefix(64)) } ?? "in_progress"
        var item = Self.compactionItem(id: id, status: status, turnID: turnID)
        let previous = items[id] ?? compactions[id]
        item.createdAt = previous?.createdAt ?? item.createdAt
        item.detail = previous?.detail
        // `summary` patches: omitted keeps it, null or empty clears it, blocks replace it.
        if update.keys.contains("summary") {
            item.detail = Self.text(update["summary"]).map { String($0.suffix(Self.toolTextLimit)) }
        }
        if status == "failed", let error = update["error"] as? String, !error.isEmpty {
            item.detail = String(error.prefix(Self.toolTextLimit))
        }
        if compactions[id] == nil, compactions.count >= 32 { compactions.removeAll() }
        compactions[id] = item
        remember(item)
    }

    private static func compactionItem(id: String, status: String, turnID: String) -> AgentChatItem {
        let done = ["completed", "failed", "cancelled"].contains(status)
        let text = switch status {
        case "failed": "Context compaction failed"
        case "cancelled": "Context compaction cancelled"
        case "completed": "Context compacted"
        case "in_progress": "Compacting context"
        default: "Context compaction"
        }
        return AgentChatItem(id: id, kind: .tool, text: text, isComplete: done, createdAt: Date(), updatedAt: Date(),
            workContext: .init(providerTurnID: turnID, itemType: "compaction", sourceStatus: status == "in_progress" ? "running" : status))
    }

    // MARK: Shapes

    /// Antigravity's own `schedule` call stays in progress until its wake fires.
    private static let scheduleTitles: Set<String> = ["Run schedule", "Running schedule"]

    /// Whether a running tool goes on after the prompt ends: a command the agent waits on,
    /// which isn't a daemon, or a scheduled wake. From the provider source's AntigravityProtocol.ts.
    static func outlivesPrompt(kind: String?, title: String, rawInput: [String: Any]?) -> Bool {
        if scheduleTitles.contains(title) { return true }
        return kind == "execute" && rawInput?["IsDaemon"] as? Bool != true
    }

    /// The text of a content block, `{type: "text", text}`; other blocks have none.
    static func text(_ content: Any?) -> String? {
        if let blocks = content as? [[String: Any]] { return blocks.compactMap(text).joined().nonEmpty }
        guard let block = content as? [String: Any] else { return nil }
        switch block["type"] as? String {
        case "text": return block["text"] as? String
        case "resource_link": return (block["uri"] as? String).map { "[\(block["name"] as? String ?? $0)](\($0))" }
        default: return nil
        }
    }

    static func commands(_ rows: [[String: Any]]) -> [AgentCommandDescriptor] {
        var seen = Set<String>()
        return rows.prefix(256).compactMap { row in
            guard let name = row["name"] as? String, AgentSlashCommand.validName(name), seen.insert(name).inserted else { return nil }
            let hint = (row["input"] as? [String: Any])?["hint"] as? String
            return AgentCommandDescriptor(name: name, description: String((row["description"] as? String ?? "").prefix(512)),
                                          argumentHint: hint.map { String($0.prefix(128)) }, isSkill: false)
        }
    }

    /// ACP tool kinds by their own name, for updates that leave the kind out.
    private static let kinds: [String: String] = Dictionary(uniqueKeysWithValues:
        ["read", "edit", "delete", "move", "search", "execute", "think", "fetch", "switch_mode", "other"].map { ($0, $0) })

    static func category(_ kind: String, title: String) -> AgentToolActivity.Category {
        switch kind {
        case "read": .read
        case "edit", "delete", "move": .edit
        case "search": .search
        case "execute": .command
        case "fetch": .web
        default: AgentToolActivity.category(for: title)
        }
    }

    static func presentation(_ kind: String) -> AgentToolActivity.Presentation? {
        switch kind {
        case "execute": .command
        case "edit", "delete", "move": .fileChange
        default: .dynamicTool
        }
    }

    /// A whole-file diff of `old` to `new`, as the transcript's diff view reads it.
    static func diff(old: String?, new: String) -> String {
        let removed = (old ?? "").isEmpty ? [] : (old ?? "").components(separatedBy: "\n").map { "-" + $0 }
        let added = new.isEmpty ? [] : new.components(separatedBy: "\n").map { "+" + $0 }
        let lines = removed + added
        let limited = lines.count > 4000 ? Array(lines.prefix(4000)) + [AgentToolActivity.diffTruncationMarker] : lines
        return limited.joined(separator: "\n")
    }

    private static let toolTextLimit = 8_000

    /// The edits a tool call's `diff` content blocks make.
    static func diffChanges(_ toolCall: [String: Any]) -> [AgentToolActivity.FileChange] {
        (toolCall["content"] as? [[String: Any]] ?? []).flatMap { block -> [AgentToolActivity.FileChange] in
            guard block["type"] as? String == "diff" else { return [] }
            let patch = (block["patch"] as? [String: Any])?["text"] as? String
            if let changes = block["changes"] as? [[String: Any]] {
                // v2 lists each file a diff touches, with one patch for them all when it has one.
                return changes.prefix(64).compactMap { change in
                    guard let path = change["path"] as? String, !path.isEmpty else { return nil }
                    let kind: String = switch change["operation"] as? String {
                    case "add": "add"
                    case "delete": "delete"
                    case "move": "move"
                    case "copy": "copy"
                    default: "update"
                    }
                    return .init(path: path, diff: changes.count == 1 ? patch : patch.flatMap { section(of: $0, path: path) }, kind: kind)
                }
            }
            guard let path = block["path"] as? String, !path.isEmpty else { return [] }
            let old = block["oldText"] as? String
            let new = block["newText"] as? String ?? ""
            return [.init(path: path, diff: patch ?? diff(old: old, new: new), kind: old == nil ? "add" : "update")]
        }
    }

    /// The part of a multi-file git patch that is `path`'s.
    static func section(of patch: String, path: String) -> String? {
        var sections: [[Substring]] = []
        for line in patch.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") || sections.isEmpty { sections.append([]) }
            sections[sections.count - 1].append(line)
        }
        // A header names the file as `a/<path>` or `b/<path>`, relative or not.
        func names(_ line: Substring) -> Bool {
            guard line.hasPrefix("+++ ") || line.hasPrefix("--- ") else { return false }
            var named = String(line.dropFirst(4))
            if named.hasPrefix("a/") || named.hasPrefix("b/") { named.removeFirst(2) }
            guard !named.isEmpty, named != "/dev/null" else { return false }
            return path == named || path.hasSuffix("/" + named) || named.hasSuffix(path)
        }
        return sections.first { $0.contains(where: names) }.map { $0.joined(separator: "\n") }
    }

    /// The edit Antigravity's tool input describes, before an ACP `diff` arrives.
    private func previewChanges(_ toolCall: [String: Any], preview: AntigravityEditLocation.Preview?) -> [AgentToolActivity.FileChange] {
        guard let raw = toolCall["rawInput"] as? [String: Any] else { return [] }
        let paths = (toolCall["locations"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
        return Self.antigravityEditChange(raw: raw, locations: paths, preview: preview).map { [$0] } ?? []
    }

    /// The preview of an Antigravity edit, read from its file while the call is pending.
    private func antigravityEditPreview(raw: [String: Any], update: [String: Any], state: [String: Any]?,
                                        firstSeen: Bool) -> AntigravityEditLocation.Preview? {
        let locations = (update["locations"] ?? state?["locations"]) as? [[String: Any]] ?? []
        guard let path = Self.editPath(raw: raw, locations: locations.compactMap { $0["path"] as? String }),
              let chunks = AntigravityEditLocation.chunks(raw, announcedLine: (locations.first?["line"] as? NSNumber)?.intValue) else { return nil }
        let pending = (update["status"] as? String ?? (firstSeen ? "pending" : nil)) == "pending"
        return AntigravityEditLocation.preview(chunks, file: pending ? readPreEditFile(path) : nil)
    }

    /// The edits a permission request's tool call would make, bounded for an approval card:
    /// its diffs, else the edit its input previews, placed in the file it hasn't changed yet.
    static func approvalFileChanges(_ toolCall: [String: Any],
                                    readFile: (String) -> String? = AntigravityEditLocation.readPreEditFile) -> [AgentToolActivity.FileChange]? {
        let diffs = diffChanges(toolCall)
        var previewed: [AgentToolActivity.FileChange] = []
        if diffs.isEmpty, let raw = toolCall["rawInput"] as? [String: Any] {
            let locations = toolCall["locations"] as? [[String: Any]] ?? []
            let paths = locations.compactMap { $0["path"] as? String }
            let preview = editPath(raw: raw, locations: paths).flatMap { path in
                AntigravityEditLocation.chunks(raw, announcedLine: (locations.first?["line"] as? NSNumber)?.intValue)
                    .flatMap { AntigravityEditLocation.preview($0, file: readFile(path)) }
            }
            previewed = antigravityEditChange(raw: raw, locations: paths, preview: preview).map { [$0] } ?? []
        }
        let changes = (diffs.isEmpty ? previewed : diffs).prefix(AgentApprovalRequest.maxFileChanges).map { change in
            var change = change
            if let diff = change.diff, diff.utf8.count > 64 * 1024 {
                change.diff = String(decoding: diff.utf8.prefix(64 * 1024), as: UTF8.self) + "\n" + AgentToolActivity.diffTruncationMarker
            }
            return change
        }
        return changes.isEmpty ? nil : Array(changes)
    }

    /// Keeps the head of a command line, where the program and its target are.
    static func boundCommandLine(_ text: String) -> String {
        guard text.count > toolTextLimit else { return text }
        return String(text.prefix(toolTextLimit)) + "\n\n[Command truncated]"
    }

    /// Keeps the tail of tool output (errors and final results live at the end).
    static func boundOutput(_ text: String) -> String {
        guard text.count > toolTextLimit else { return text }
        return "[Earlier output truncated]\n\n" + String(text.suffix(toolTextLimit))
    }

    /// Strips Antigravity's `toolSummary` noise from raw tool input, and from the arguments
    /// of an MCP call it proxies, `{name, arguments}` or `{ServerName, ToolName, Arguments}`.
    static func stripToolSummary(_ raw: [String: Any]) -> [String: Any] {
        func strip(_ object: [String: Any]) -> [String: Any] {
            var copy = object
            copy.removeValue(forKey: "toolSummary")
            if copy["name"] is String, let arguments = copy["arguments"] as? [String: Any], arguments["toolSummary"] != nil {
                copy["arguments"] = arguments.filter { $0.key != "toolSummary" }
            }
            return copy
        }
        var copy = strip(raw)
        if let arguments = copy["Arguments"] as? [String: Any] { copy["Arguments"] = strip(arguments) }
        return copy
    }

    /// The file an Antigravity edit's input names, else its first location.
    static func editPath(raw: [String: Any], locations: [String]) -> String? {
        ((raw["TargetFile"] ?? raw["target_file"] ?? raw["path"] ?? raw["file_path"] ?? raw["filePath"]) as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? locations.first
    }

    /// The change Antigravity's `replace_file_content` or `multi_replace_file_content` input
    /// describes, in either casing, before an ACP `diff` arrives: its hunks where `preview`
    /// placed them, labeled snippets where it couldn't, and no diff when it was omitted, rather
    /// than hunks at a made-up line. Nil when the input isn't such an edit.
    static func antigravityEditChange(raw: [String: Any], locations: [String],
                                      preview: AntigravityEditLocation.Preview? = nil) -> AgentToolActivity.FileChange? {
        guard let path = editPath(raw: raw, locations: locations),
              let chunks = AntigravityEditLocation.chunks(raw) else { return nil }
        switch preview ?? AntigravityEditLocation.preview(chunks, file: nil) {
        case .placed(let text), .snippet(let text):
            var lines = text.components(separatedBy: "\n")
            if lines.count > 4000 { lines = Array(lines.prefix(4000)) + [AgentToolActivity.diffTruncationMarker] }
            return AgentToolActivity.FileChange(path: path, diff: lines.joined(separator: "\n"), kind: "update")
        case .omitted:
            return AgentToolActivity.FileChange(path: path, diff: nil, kind: "update")
        case nil:
            return nil
        }
    }

    // MARK: v2 and tracked state

    /// Whether a `tool_call*` update has the shape the protocol gives it.
    static func decodes(_ update: [String: Any]) -> Bool {
        guard let callID = update["toolCallId"] as? String, !callID.isEmpty else { return false }
        func optional<T>(_ key: String, _ type: T.Type) -> Bool { update[key] == nil || update[key] is NSNull || update[key] is T }
        guard optional("title", String.self), optional("kind", String.self), optional("status", String.self),
              optional("content", [[String: Any]].self), optional("locations", [[String: Any]].self) else { return false }
        if update["sessionUpdate"] as? String == "tool_call_content_chunk", !(update["content"] is [String: Any]) { return false }
        return (update["locations"] as? [[String: Any]] ?? []).allSatisfy { $0["path"] is String }
    }

    /// Keeps what a tool call's update says, by its item.
    private func remember(state update: [String: Any], id: String) {
        var state = toolStates[id] ?? [:]
        for key in ["title", "kind", "rawInput", "locations", "content", "status", "_meta"] {
            guard let value = update[key] else { continue }
            if value is NSNull { if nullClears { state.removeValue(forKey: key) } } else { state[key] = value }
        }
        if toolStates[id] == nil, toolStates.count >= 512 { toolStates.removeAll() }
        toolStates[id] = state
    }

    /// A permission request's tool call with the title, kind, input and locations it left
    /// out filled in from what the call's own updates said.
    func backfill(_ toolCall: [String: Any]) -> [String: Any] {
        guard let callID = toolCall["toolCallId"] as? String, let state = toolStates[itemID(forToolCall: callID)] else { return toolCall }
        var filled = toolCall
        for key in ["title", "kind", "rawInput", "locations"] where filled[key] == nil || filled[key] is NSNull {
            if let value = state[key] { filled[key] = value }
        }
        if filled["content"] == nil, let content = state["content"] { filled["content"] = content }
        return filled
    }

    /// A v2 whole message, `agent_message` or `agent_thought`, which brings the full text.
    private func wholeMessage(_ update: [String: Any], thought: Bool) {
        guard let message = update["messageId"] as? String, !message.isEmpty else { return }
        let text = Self.text(update["content"]) ?? ""
        if thought {
            openMessage = nil
            let id = "acp-thought:\(turnID):\(message)"
            openThought = id
            var item = items[id] ?? AgentChatItem(id: id, kind: .tool, text: "Thinking", detail: "", isComplete: false,
                workContext: .init(providerTurnID: turnID, itemType: "reasoning", sourceStatus: "running"))
            item.detail = text
            remember(item)
            return
        }
        openThought = nil
        let id = "acp-msg:\(turnID):\(message)"
        openMessage = id
        guard var item = items[id] else {
            remember(AgentChatItem(id: id, kind: .assistant, text: "", isComplete: false, workContext: .init(providerTurnID: turnID)))
            items[id]?.text = text
            if !text.isEmpty { onEvent(.textDelta(id: id, text: text)) }
            return
        }
        if text.hasPrefix(item.text) {
            let rest = String(text.dropFirst(item.text.count))
            items[id]?.text = text
            if !rest.isEmpty { onEvent(.textDelta(id: id, text: rest)) }
        } else {
            item.text = text
            items[id] = item
            onEvent(.item(item))
        }
    }

    /// A terminal the agent runs itself: `terminal_update` replaces what is known of it, and
    /// `terminal_output_chunk` adds base64 output, held over a character split between chunks.
    private func terminal(_ update: [String: Any]) {
        guard let id = update["terminalId"] as? String, !id.isEmpty else { return }
        if agentTerminals[id] == nil, agentTerminals.count >= 64 { agentTerminals.removeAll() }
        var state = agentTerminals[id] ?? ("", Data(), nil)
        if update["sessionUpdate"] as? String == "terminal_output_chunk" {
            guard let data = update["data"] as? String else { return }
            state.output += AcpWire.decodeTerminalChunk(data, carry: &state.carry)
        } else {
            if let output = update["output"] as? [String: Any], let data = output["data"] as? String {
                var carry = Data()
                state.output = AcpWire.decodeTerminalChunk(data, carry: &carry)
                state.carry = carry
            } else if update["output"] is NSNull {
                state.output = ""
                state.carry = Data()
            }
            if let exit = update["exitStatus"] as? [String: Any] {
                state.exit = (exit["exitCode"] as? NSNumber)?.intValue ?? -1
            }
        }
        if state.output.utf8.count > 4 * 1024 * 1024 { state.output = String(state.output.suffix(2 * 1024 * 1024)) }
        agentTerminals[id] = state
        refreshTerminalTools(id)
    }

    /// Re-emits every tool call embedding `terminalID` so live terminal output streams as it grows.
    func refreshTerminalTools(_ terminalID: String) {
        for callID in terminalTools[terminalID] ?? [] {
            let item = itemID(forToolCall: callID)
            guard items[item] != nil || carried[item] != nil, let content = toolStates[item]?["content"] else { continue }
            toolCall(["sessionUpdate": "tool_call_update", "toolCallId": callID, "content": content])
        }
    }

    // MARK: Antigravity's swarm

    /// The legacy titles of Antigravity's swarm tools.
    static let swarmTitles: [String: String] = [
        "Running swarm": "swarm", "Run swarm?": "swarm", "Run swarm": "swarm",
        "Running post_message": "post_message", "Run post_message?": "post_message", "Run post_message": "post_message",
        "Running read_board": "read_board", "Run read_board?": "read_board", "Run read_board": "read_board",
        "Running swarm_wait": "swarm_wait", "Run swarm_wait?": "swarm_wait", "Run swarm_wait": "swarm_wait",
    ]

    /// What a swarm tool call does, as a title and kind, from its action and input; nil for
    /// other calls and for MCP tools that share a name. From the provider source's AntigravityProtocol.ts.
    static func swarmPresentation(_ update: [String: Any], state: [String: Any]?) -> (title: String, kind: String)? {
        let meta = (update["_meta"] ?? state?["_meta"]) as? [String: Any]
        guard meta?["is_mcp_tool_call"] as? Bool != true,
              let title = ((update["title"] ?? state?["title"]) as? String)?.trimmingCharacters(in: .whitespaces),
              let tool = swarmTitles[title] else { return nil }
        let kind = (update["kind"] ?? state?["kind"]) as? String
        switch tool {
        case "swarm", "post_message": if let kind, kind != "other" { return nil }
        case "read_board": if let kind, kind != "other", kind != "read" { return nil }
        default: if let kind, kind != "other", kind != "think" { return nil }
        }
        let input = (update["rawInput"] ?? state?["rawInput"]) as? [String: Any]
        let swarmMeta = (meta?["antigravity"] as? [String: Any])?["swarm"] as? [String: Any]
        let action = ((swarmMeta?["action"] as? String) ?? (input?["action"] as? String))?.trimmingCharacters(in: .whitespaces).lowercased()
        func clean(_ key: String, _ mark: String) -> String {
            let value = (input?[key] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            return value.hasPrefix(mark) ? String(value.dropFirst()) : value
        }
        func text(_ key: String) -> String { (input?[key] as? String)?.trimmingCharacters(in: .whitespaces) ?? "" }
        switch tool {
        case "swarm":
            let name = clean("name", "@")
            switch action {
            case "add":
                let tasks = (input?["tasks"] as? [Any])?.count ?? 0
                let count = max(tasks, (input?["n"] as? NSNumber)?.intValue ?? 0)
                if count > 1 { return (name.isEmpty ? "Add \(count) swarm workers" : "Add \(count) swarm workers (@\(name)-1..\(count))", "other") }
                return (name.isEmpty ? "Add swarm worker" : "Add swarm worker @\(name)", "other")
            case "kill": return (name.isEmpty ? "Stop swarm worker" : "Stop swarm worker @\(name)", "other")
            case "status": return ("Check swarm status", "other")
            case "models": return ("List swarm models", "other")
            case "model":
                let model = text("model")
                if !name.isEmpty, !model.isEmpty { return ("Switch @\(name) model to \(model)", "other") }
                if !name.isEmpty { return ("Switch swarm model for @\(name)", "other") }
                return (model.isEmpty ? "Switch swarm model" : "Switch swarm model to \(model)", "other")
            case "title":
                let value = text("title")
                return (value.isEmpty ? "Set swarm title" : "Set swarm title \"\(value.prefix(200))\"", "other")
            case "channel":
                let operation = text("op"), channel = clean("channel", "#")
                if !operation.isEmpty, !channel.isEmpty { return ("Swarm channel \(operation) #\(channel)", "other") }
                return (operation.isEmpty ? "Manage swarm channels" : "Swarm channel \(operation)", "other")
            case "join":
                let swarm = text("swarm")
                return (swarm.isEmpty ? "Join swarm" : "Join swarm \(swarm)", "other")
            default: return ("Run swarm", "other")
            }
        case "post_message":
            let channel = clean("channel", "#")
            return (channel.isEmpty || channel == "main" ? "Post to swarm board" : "Post to #\(channel)", "other")
        case "read_board":
            if input?["status"] as? Bool == true { return ("Read swarm status", "other") }
            let channel = clean("channel", "#")
            return (channel.isEmpty || channel == "main" || channel == "*" ? "Read swarm board" : "Read #\(channel)", "other")
        default:
            return ("Wait for swarm board", "think")
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
