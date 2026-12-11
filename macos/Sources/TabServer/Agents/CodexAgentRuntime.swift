import Foundation
import TabProtocol

// Behavioral reference: the provider source 6fc9144a60c4a5f45089316ddd5f7371bafd3bf2,
// apps/server/src/orchestration-v2/Adapters/CodexAdapterV2.ts (item notifications,
// requestApproval, ensureInitialized, startNativeTurn) and
// packages/effect-codex-app-server/test/fixtures/codex-app-server-mock-peer.ts
// (LF framing, numeric/string RPC IDs, independent stderr drain).
internal final class CodexAgentRuntime {
    private let onEvent: @Sendable (AgentRuntimeEvent) -> Void
    private var items: [String: AgentChatItem] = [:]
    private struct ReasoningPart {
        var turnID: String
        var nativeID: String
        var stream: String
        var index: Int
    }
    private var reasoningParts: [String: ReasoningPart] = [:]
    private var terminalReasoningStatuses: [String: String] = [:]
    private var terminalReasoningOrder: [String] = []

    /// The thread's model as Codex last reported it; a reroute replaces it for its turn.
    var model: String?
    /// Thread-wide token counts Codex reports, as one turn's share needs them.
    struct TokenCounts: Equatable {
        var input = 0, cachedInput = 0, output = 0, reasoning = 0
        init(input: Int = 0, cachedInput: Int = 0, output: Int = 0, reasoning: Int = 0) {
            self.input = input; self.cachedInput = cachedInput; self.output = output; self.reasoning = reasoning
        }
        init?(_ value: Any?) {
            guard let value = value as? [String: Any], let input = agentTokenCount(value["inputTokens"]) else { return nil }
            self.input = input
            cachedInput = agentTokenCount(value["cachedInputTokens"]) ?? 0
            output = agentTokenCount(value["outputTokens"]) ?? 0
            reasoning = agentTokenCount(value["reasoningOutputTokens"]) ?? 0
        }
    }
    /// The thread's total when Codex last reported it, which the running turn's share counts from.
    private var usageBaseline: TokenCounts?
    /// The running turn, whose share of the thread's usage is counted.
    private var usageTurn: String?
    /// What the running turn used so far, when Codex reported any.
    private var turnUsage: TokenCounts?
    /// The model each turn ran on after Codex rerouted it, by turn ID.
    private var reroutedModels: [String: String] = [:]
    /// Why Codex's auto-review declined an item, by the item's ID.
    private var autoReviewDenials: [String: String] = [:]
    /// The final answers each turn completed, by text, so a retry's repeat isn't shown twice.
    private var finalAnswerTexts: [String: Set<String>] = [:]
    /// Final answers a retry interrupted, by ID, and the turn of each: a later answer replaces them.
    private var retriedFinalAnswers: [String: String] = [:]
    /// The terminal each running command runs in, by item ID, when Codex names one.
    private var commandProcesses: [String: String] = [:]
    /// Commands still running in a background terminal after their turn completed, by item
    /// ID, with the terminal's process ID: they stay open until they end or are stopped.
    private(set) var backgroundCommands: [String: String] = [:]

    init(onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) { self.onEvent = onEvent }

    func receive(_ message: [String: Any]) { receive(message, source: nil) }

    func receive(_ message: [String: Any], source: AgentProviderJSON?) {
        guard let method = message["method"] as? String,
              let params = message["params"] as? [String: Any] else { return }
        switch method {
        case "item/plan/delta":
            guard let id = params["itemId"] as? String, let turnID = params["turnId"] as? String,
                  let delta = params["delta"] as? String, !delta.isEmpty else { return }
            var item = items[id] ?? AgentChatItem(id: id, kind: .tool, text: "Proposed plan", detail: "", isComplete: false,
                workContext: .init(providerTurnID: turnID, itemType: "proposed_plan", sourceStatus: "running", planStatus: "active"))
            item.detail = (item.detail ?? "") + delta
            items[id] = item; onEvent(.item(item))
        case "turn/plan/updated":
            if let item = agentCodexTodoItem(params) { items[item.id] = item; onEvent(.item(item)) }
        case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
            let stream = method == "item/reasoning/summaryTextDelta" ? "summary" : "content"
            guard let turnID = params["turnId"] as? String, let nativeID = params["itemId"] as? String,
                  let index = params[stream == "summary" ? "summaryIndex" : "contentIndex"] as? Int, index >= 0,
                  let delta = params["delta"] as? String, !delta.isEmpty else { return }
            let id = reasoningID(turnID: turnID, nativeID: nativeID, stream: stream, index: index)
            var item = items[id] ?? AgentChatItem(id: id, kind: .tool, text: "Thinking", detail: "", isComplete: false,
                workContext: .init(providerTurnID: turnID, itemType: "reasoning", sourceStatus: "running"))
            item.detail = (item.detail ?? "") + delta
            items[id] = item
            onEvent(.item(item))
        case "turn/started":
            if let turn = (params["turn"] as? [String: Any])?["id"] as? String, usageTurn != turn {
                usageTurn = turn
                turnUsage = nil
            }
        case "model/rerouted":
            if let turn = params["turnId"] as? String, let model = params["toModel"] as? String, !model.isEmpty, model.utf8.count <= 256 {
                if reroutedModels.count >= 64 { reroutedModels.removeAll() }
                reroutedModels[turn] = model
            }
        case "item/autoApprovalReview/completed":
            guard let review = params["review"] as? [String: Any], review["status"] as? String == "denied",
                  let target = params["targetItemId"] as? String,
                  let rationale = (review["rationale"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !rationale.isEmpty else { return }
            let note = "Auto-review denied this: " + String(rationale.prefix(2048))
            if autoReviewDenials.count >= 64 { autoReviewDenials.removeAll() }
            autoReviewDenials[target] = note
            // An item that already ended shows why at once.
            if var item = items[target], item.tool?.status == .denied {
                item.tool?.output = note
                item.tool?.outputIsJSON = nil
                items[target] = item
                onEvent(.item(item))
            }
        case "hook/completed":
            guard let notice = agentCodexHookNotice(params) else { return }
            onEvent(.item(AgentChatItem(kind: .notice, text: notice.text, detail: notice.detail,
                workContext: .init(providerTurnID: params["turnId"] as? String, itemType: notice.stopped ? "hook_stop" : "hook_warning"))))
        case "error":
            // Codex retries a failed request; the answer it was streaming is replaced by the retry's.
            guard params["willRetry"] as? Bool == true, let turn = params["turnId"] as? String else { return }
            for (id, item) in items where item.kind == .assistant && !item.isComplete && item.workContext?.providerTurnID == turn
                && item.workContext?.itemType != "commentary" {
                retriedFinalAnswers[id] = turn
            }
        case "thread/tokenUsage/updated":
            guard let usage = params["tokenUsage"] as? [String: Any],
                  let last = usage["last"] as? [String: Any],
                  let tokens = agentTokenCount(last["totalTokens"]) ?? agentTokenCount(last["inputTokens"]) else { return }
            countTurnUsage(total: TokenCounts(usage["total"]), last: TokenCounts(last), turn: params["turnId"] as? String)
            // `total` is lifetime billed usage; `last` is the latest model request.
            // Cached input is already included, and must never be added again.
            onEvent(.contextUsage(AgentContextUsage(usedTokens: tokens,
                contextWindow: agentContextWindow(usage["modelContextWindow"]))))
        case "item/agentMessage/delta":
            guard let id = params["itemId"] as? String, let text = params["delta"] as? String else { return }
            if items[id] == nil {
                items[id] = AgentChatItem(id: id, kind: .assistant, text: "", isComplete: false,
                                          workContext: .init(providerTurnID: params["turnId"] as? String))
                if let item = items[id] { onEvent(.item(item)) }
            }
            items[id]?.text += text
            onEvent(.textDelta(id: id, text: text))
        case "item/commandExecution/outputDelta":
            guard let id = params["itemId"] as? String, let text = params["delta"] as? String else { return }
            var item = items[id] ?? AgentChatItem(id: id, kind: .tool, text: "Command", isComplete: false)
            if item.workContext == nil { item.workContext = .init(providerTurnID: params["turnId"] as? String) }
            // Output streams for as long as a command runs; keep its newest part, bounded,
            // once, in the tool: a second copy in `detail` would double every update.
            item.detail = nil
            var activity = item.tool ?? agentToolActivity(name: "commandExecution", input: nil)
            activity.output = Self.bounded((activity.output ?? "") + text)
            item.tool = activity
            items[id] = item
            onEvent(.item(item))
        case "item/fileChange/outputDelta":
            guard let id = params["itemId"] as? String, let text = params["delta"] as? String, !text.isEmpty else { return }
            var item = items[id] ?? AgentChatItem(id: id, kind: .tool, text: "File changes", isComplete: false)
            if item.workContext == nil { item.workContext = .init(providerTurnID: params["turnId"] as? String) }
            var activity = item.tool ?? agentToolActivity(name: "fileChange", input: nil)
            activity.presentation = .fileChange
            activity.category = .edit
            activity.output = Self.bounded((activity.output ?? "") + text)
            item.tool = activity
            items[id] = item
            onEvent(.item(item))
        case "item/mcpToolCall/progress":
            guard let id = params["itemId"] as? String, let message = params["message"] as? String, !message.isEmpty else { return }
            var item = items[id] ?? AgentChatItem(id: id, kind: .tool, text: "mcpToolCall", isComplete: false)
            if item.workContext == nil { item.workContext = .init(providerTurnID: params["turnId"] as? String) }
            var activity = item.tool ?? agentToolActivity(name: "mcpToolCall", input: nil)
            activity.presentation = .dynamicTool
            let existing = activity.output ?? ""
            activity.output = Self.bounded(existing.isEmpty ? message : existing + "\n" + message)
            activity.outputIsJSON = false
            item.tool = activity
            item.detail = activity.output
            items[id] = item
            onEvent(.item(item))
        case "item/started", "item/completed":
            guard let native = params["item"] as? [String: Any], let id = native["id"] as? String,
                  let type = native["type"] as? String else { return }
            let complete = method == "item/completed"
            if type == "reasoning" {
                if complete, let turnID = params["turnId"] as? String { completeReasoning(native, turnID: turnID) }
                return
            }
            if type == "plan" {
                guard complete, let turnID = params["turnId"] as? String else { return }
                let final = (native["text"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? items[id]?.detail ?? ""
                guard !final.isEmpty else { return }
                let completed = terminalReasoningStatuses[turnID] != "interrupted"
                let item = AgentChatItem(id: id, kind: .tool, text: "Proposed plan", detail: final, isComplete: completed,
                    workContext: .init(providerTurnID: turnID, itemType: "proposed_plan", sourceStatus: completed ? "completed" : "running", planStatus: "active"))
                items[id] = item; onEvent(.item(item))
                return
            }
            if type == "contextCompaction" {
                let now = Date()
                let observedStart = (params["startedAtMs"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
                let updated = ((params[complete ? "completedAtMs" : "startedAtMs"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }) ?? now
                let item = AgentChatItem(id: id, kind: .tool, text: complete ? "Context compacted" : "Compacting context", isComplete: complete,
                    createdAt: items[id]?.createdAt ?? observedStart ?? updated, updatedAt: updated,
                    workContext: .init(providerTurnID: params["turnId"] as? String, itemType: "compaction", sourceStatus: complete ? "completed" : "running"))
                items[id] = item; onEvent(.item(item))
                return
            }
            var item: AgentChatItem
            var toolImages: [AgentChatAttachment] = []
            switch type {
            case "agentMessage":
                // A completion replaces accumulated deltas, not an append of the full text.
                item = AgentChatItem(id: id, kind: .assistant,
                                     text: native["text"] as? String ?? items[id]?.text ?? "", isComplete: complete)
                let phase = native["phase"] as? String
                item.workContext = .init(providerTurnID: params["turnId"] as? String,
                                         itemType: phase == "commentary" ? "commentary" : phase == "partial_answer" ? "partial_answer" : nil)
                if phase == nil || phase == "final_answer", let turn = params["turnId"] as? String {
                    if !complete {
                        retriedFinalAnswers[id] = nil
                    } else if dropRepeatedFinalAnswer(id: id, text: item.text, turn: turn) {
                        return
                    }
                }
            case "commandExecution":
                if complete {
                    commandProcesses[id] = nil
                    backgroundCommands[id] = nil
                } else if let process = CodexBackgroundTerminals.processID(native), commandProcesses.count < 256 {
                    commandProcesses[id] = process
                }
                let output = native["aggregatedOutput"] as? String ?? items[id]?.detail
                let exit = (native["exitCode"] as? Int).map { "\nExit code: \($0)" } ?? ""
                item = AgentChatItem(id: id, kind: .tool, text: native["command"] as? String ?? "Command",
                                     detail: (output ?? "") + exit, isComplete: complete)
            case "fileChange":
                item = AgentChatItem(id: id, kind: .tool, text: "File changes",
                                     detail: agentRuntimeJSON(native["changes"]), isComplete: complete)
            case "mcpToolCall", "dynamicToolCall", "webSearch":
                item = AgentChatItem(id: id, kind: .tool, text: native["tool"] as? String ?? type,
                                      detail: type == "webSearch" ? agentRuntimeJSON(native) : nil, isComplete: complete)
            case "imageGeneration":
                // The image itself is saved where Codex keeps generated images; the row says so.
                let path = (native["savedPath"] ?? native["path"]) as? String
                item = AgentChatItem(id: id, kind: .tool, text: "Generate image",
                                     detail: (native["revisedPrompt"] as? String) ?? path, isComplete: complete)
            case "imageView":
                item = AgentChatItem(id: id, kind: .tool, text: "View image", detail: native["path"] as? String, isComplete: complete)
            case "exitedReviewMode":
                // `/review` delivers its findings as the review item's text, not as a message.
                guard let review = native["review"] as? String, !review.isEmpty else { return }
                item = AgentChatItem(id: id, kind: .assistant, text: review, isComplete: complete)
            case "collabAgentToolCall":
                item = AgentChatItem(id: id, kind: .tool, text: native["tool"] as? String ?? "Agent",
                                     detail: agentRuntimeJSON(native["agentsStates"]), isComplete: complete)
            default: return // Reasoning and internal context are not chat messages.
            }
            if item.kind == .tool {
                let isDynamic = type == "mcpToolCall" || type == "dynamicToolCall"
                let isImage = type == "imageGeneration" || type == "imageView"
                let name = isDynamic ? agentCodexDynamicToolName(native) : isImage ? type : native["tool"] as? String ?? type
                let surface = isDynamic ? agentCodexToolSurface(native) : nil
                if isDynamic { item.text = surface?.title ?? name }
                var activity = agentToolActivity(name: name, input: nil, previous: items[id]?.tool)
                switch type {
                case "commandExecution": activity.presentation = .command
                case "fileChange": activity.presentation = .fileChange
                case "webSearch": activity.presentation = .webSearch
                case "collabAgentToolCall": activity.presentation = .subagent
                default: activity.presentation = .dynamicTool
                }
                if isImage { activity.presentation = nil }
                if complete && items[id] == nil { activity.startedAt = nil }
                activity.category = type == "commandExecution" ? .command
                    : type == "fileChange" ? .edit : type == "webSearch" ? .web
                    : type == "collabAgentToolCall" ? .subagent : type == "imageView" ? .read
                    : surface?.isBrowser == true ? .web : AgentToolActivity.category(for: name)
                if let milliseconds = params["startedAtMs"] as? Double {
                    activity.startedAt = Date(timeIntervalSince1970: milliseconds / 1000)
                }
                switch type {
                case "commandExecution":
                    if let command = native["command"] as? String { activity.input = command }
                    activity.output = native["aggregatedOutput"] as? String ?? activity.output
                    activity.exitCode = native["exitCode"] as? Int
                    let actions = native["commandActions"] as? [[String: Any]] ?? []
                    let actionTypes = Set(actions.compactMap { $0["type"] as? String })
                    if actionTypes == ["read"] { activity.category = .read }
                    else if actionTypes == ["search"] || actionTypes == ["listFiles"] { activity.category = .search }
                    let paths = actions.compactMap { $0["path"] as? String }
                    if !paths.isEmpty { activity.filePaths = paths }
                case "fileChange":
                    let changes = native["changes"] as? [[String: Any]] ?? []
                    activity.fileChanges = changes.compactMap { change in
                        guard let path = change["path"] as? String else { return nil }
                        // Each file keeps Codex's own diff; the item's patch below joins them.
                        return .init(path: path, diff: change["diff"] as? String, kind: agentCodexFileChangeKind(change).kind)
                    }
                    activity.filePaths = activity.fileChanges?.map(\.path)
                    activity.input = agentRuntimeJSON(native["changes"])
                    if let first = changes.first, let path = first["path"] as? String {
                        // One patch of every file, each with its own header, so none is left out
                        // and added or deleted files read as Git shows them.
                        let patch = agentCodexFileChangesPatch(changes)
                        activity.fileChangeDetails = .init(fileName: path, diff: patch.isEmpty ? nil : patch,
                            operations: changes.compactMap { change in
                                guard let path = change["path"] as? String else { return nil }
                                let (operation, move) = agentCodexFileChangeKind(change)
                                return .init(operation: operation, path: move ?? path, oldPath: move == nil ? nil : path)
                            })
                    }
                case "webSearch":
                    activity.input = agentRuntimeJSON(native["action"]) ?? native["query"] as? String
                    activity.searchPatterns = agentCodexWebSearchPatterns(native)
                    if let action = native["action"] as? [String: Any], let url = action["url"] as? String {
                        activity.urls = [url]
                    }
                case "collabAgentToolCall":
                    activity.input = native["prompt"] as? String
                    if let states = native["agentsStates"] as? [String: [String: Any]] {
                        activity.output = states.keys.sorted().map { id in
                            let state = states[id] ?? [:]
                            let status = state["status"] as? String
                            let message = state["message"] as? String
                            return id + (status.map { " · " + $0 } ?? "") + (message.map { "\n" + $0 } ?? "")
                        }.joined(separator: "\n\n")
                    } else { activity.output = agentToolOutput(native["agentsStates"]) }
                case "mcpToolCall", "dynamicToolCall":
                    activity.input = agentRuntimeJSON(native["arguments"], originalJSON: source?.value(at: [.key("params"), .key("item"), .key("arguments")])) ?? activity.input
                    let media = AgentToolImages.project(agentCodexDynamicToolOutput(native))
                    toolImages = media.images
                    if let output = media.output {
                        let original = agentCodexDynamicToolOutputJSON(native, source: source, replacements: media.replacements)
                        activity.output = output as? String ?? original ?? agentRuntimeStructuredJSON(output)
                        activity.outputIsJSON = !(output is String)
                    } else if complete {
                        activity.output = nil; activity.outputIsJSON = nil
                    }
                    if !toolImages.isEmpty { item.attachments = toolImages.map(\.descriptor) }
                    item.detail = activity.output
                    if let urls = surface?.urls, !urls.isEmpty { activity.urls = urls }
                case "imageGeneration", "imageView":
                    let path = (native["savedPath"] ?? native["path"]) as? String
                    activity.input = native["revisedPrompt"] as? String ?? path
                    activity.filePaths = path.map { [$0] }
                    // A generated image's bytes stay out of the transcript; where it was saved shows.
                    activity.output = path ?? activity.output
                default:
                    activity.input = agentRuntimeJSON(native["arguments"], originalJSON: source?.value(at: [.key("params"), .key("item"), .key("arguments")])) ?? activity.input
                    activity.output = agentToolOutput(native["result"]) ?? activity.output
                    if let result = native["result"] { activity.outputIsJSON = agentToolOutputIsJSON(result) }
                }
                let status = native["status"] as? String
                var context = AgentChatWorkContext(providerTurnID: params["turnId"] as? String)
                switch status {
                case "inProgress": context.sourceStatus = "running"
                case "completed", "failed": context.sourceStatus = status
                case "declined", "denied": context.sourceStatus = "cancelled"
                case "interrupted", "cancelled": context.sourceStatus = status
                default: break
                }
                item.workContext = context
                let error = native["error"]
                let hasError = error != nil && !(error is NSNull)
                if status == "declined" || status == "denied" {
                    activity.status = .denied
                    if let denial = autoReviewDenials[id] { activity.output = denial; activity.outputIsJSON = nil }
                }
                else if status == "interrupted" || status == "cancelled" { activity.status = .interrupted }
                else if status == "failed" || hasError || native["isError"] as? Bool == true
                    || (native["result"] as? [String: Any])?["isError"] as? Bool == true
                    || native["success"] as? Bool == false || (activity.exitCode ?? 0) != 0 {
                    activity.status = .failed
                    if hasError && !isDynamic { activity.output = agentRuntimeJSON(error); activity.outputIsJSON = !(error is String) }
                } else { activity.status = complete ? .completed : .running }
                if complete {
                    activity.completedAt = (params["completedAtMs"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
                }
                item.tool = activity
            }
            if item.workContext == nil { item.workContext = .init(providerTurnID: params["turnId"] as? String) }
            items[id] = item
            onEvent(toolImages.isEmpty ? .item(item) : .toolItem(item, images: toolImages))
        case "turn/completed":
            let turn = params["turn"] as? [String: Any]
            if let turnID = turn?["id"] as? String {
                finishTurnUsage(turnID)
                finalAnswerTexts[turnID] = nil
                retriedFinalAnswers = retriedFinalAnswers.filter { $0.value != turnID }
            }
            if let turnID = turn?["id"] as? String, let status = turn?["status"] as? String,
               ["completed", "failed", "interrupted", "cancelled"].contains(status) {
                terminalReasoningStatuses[turnID] = status == "completed" ? "completed" : "interrupted"
                terminalReasoningOrder.removeAll { $0 == turnID }; terminalReasoningOrder.append(turnID)
                if terminalReasoningOrder.count > 64 { terminalReasoningStatuses.removeValue(forKey: terminalReasoningOrder.removeFirst()) }
            }
            // A command in a background terminal outlives a turn that completed; Stop ends it.
            let completed = turn?["status"] as? String == "completed"
            var retained: [String: AgentChatItem] = [:]
            for (id, var item) in items where !item.isComplete {
                if let process = commandProcesses[id] ?? backgroundCommands[id], item.tool?.presentation == .command {
                    if completed {
                        backgroundCommands[id] = process
                        retained[id] = item
                        continue
                    }
                    backgroundCommands[id] = nil
                    commandProcesses[id] = nil
                }
                item.isComplete = true
                if item.workContext?.itemType == "proposed_plan" {
                    let completed = turn?["status"] as? String == "completed"
                    item.isComplete = completed
                    item.workContext?.sourceStatus = completed ? "completed" : "running"
                }
                if item.workContext?.itemType == "reasoning" || item.workContext?.itemType == "compaction" {
                    let status = turn?["status"] as? String == "interrupted" ? "interrupted" : turn?["status"] as? String == "failed" ? "failed" : "completed"
                    let isReasoning = item.workContext?.itemType == "reasoning"
                    item.workContext?.sourceStatus = isReasoning && status != "completed" ? "interrupted" : status
                    item.updatedAt = Date()
                    if item.workContext?.itemType == "compaction" {
                        item.text = status == "completed" ? "Context compacted" : status == "failed" ? "Context compaction failed" : "Context compaction stopped"
                    }
                }
                if item.tool != nil {
                    item.tool?.status = turn?["status"] as? String == "interrupted" ? .interrupted
                        : turn?["status"] as? String == "failed" ? .failed : .completed
                    item.tool?.completedAt = Date()
                    var context = item.workContext ?? AgentChatWorkContext()
                    context.sourceStatus = turn?["status"] as? String == "interrupted" ? "interrupted"
                        : turn?["status"] as? String == "failed" ? "failed" : "completed"
                    item.workContext = context
                }
                items[id] = item
                onEvent(.item(item))
            }
            items = retained
            commandProcesses = commandProcesses.filter { retained[$0.key] != nil }
            reasoningParts.removeAll()
        default: break
        }
    }

    /// Settles the commands kept open past their turn: those whose terminal isn't in `live`
    /// ended without Codex saying how, so they read as cancelled. Nil, when Codex can't list
    /// its terminals, ends them all as completed, as a turn's end did before.
    func settleBackgroundCommands(live: Set<String>?) {
        for (id, process) in backgroundCommands.sorted(by: { $0.key < $1.key }) where live?.contains(process) != true {
            backgroundCommands[id] = nil
            guard var item = items.removeValue(forKey: id) else { continue }
            item.isComplete = true
            item.tool?.status = live == nil ? .completed : .interrupted
            item.tool?.completedAt = Date()
            var context = item.workContext ?? AgentChatWorkContext()
            context.sourceStatus = live == nil ? "completed" : "cancelled"
            item.workContext = context
            onEvent(.item(item))
        }
    }

    /// Ends every command kept open past its turn, as Stop ends their terminals.
    func stopBackgroundCommands() {
        for (id, _) in backgroundCommands.sorted(by: { $0.key < $1.key }) {
            backgroundCommands[id] = nil
            guard var item = items.removeValue(forKey: id) else { continue }
            item.isComplete = true
            item.tool?.status = .interrupted
            item.tool?.completedAt = Date()
            var context = item.workContext ?? AgentChatWorkContext()
            context.sourceStatus = "interrupted"
            item.workContext = context
            onEvent(.item(item))
        }
    }

    /// Counts the share of the thread's usage that `turn` used: the growth of Codex's
    /// thread-wide `total`, or its latest request's `last` when the total went back, as after
    /// a compaction or a resume. Updates for a turn that already ended only move the baseline.
    private func countTurnUsage(total: TokenCounts?, last: TokenCounts?, turn: String?) {
        guard let total else { return }
        defer { usageBaseline = total }
        guard let turn, turn == usageTurn else { return }
        let delta: TokenCounts
        if let previous = usageBaseline, total.input >= previous.input, total.cachedInput >= previous.cachedInput,
           total.output >= previous.output, total.reasoning >= previous.reasoning {
            delta = TokenCounts(input: total.input - previous.input, cachedInput: total.cachedInput - previous.cachedInput,
                                output: total.output - previous.output, reasoning: total.reasoning - previous.reasoning)
        } else if let last {
            delta = last
        } else { return }
        var used = turnUsage ?? TokenCounts()
        used.input += delta.input; used.cachedInput += delta.cachedInput
        used.output += delta.output; used.reasoning += delta.reasoning
        turnUsage = used
    }

    /// Reports what the turn used, and the model that answered it.
    private func finishTurnUsage(_ turn: String) {
        let model = reroutedModels.removeValue(forKey: turn) ?? model
        defer { if usageTurn == turn { usageTurn = nil; turnUsage = nil } }
        guard usageTurn == turn, let used = turnUsage, used.input > 0 || used.output > 0 else {
            if let model { onEvent(.turnUsage(AgentTurnUsage(model: model))) }
            return
        }
        // Codex counts cached input inside input, and reasoning inside output.
        onEvent(.turnUsage(AgentTurnUsage(inputTokens: used.input, outputTokens: used.output, model: model)))
    }

    /// A final answer a retry repeated, or one a later answer replaced: the repeat isn't shown,
    /// and an answer the retry interrupted is removed once the retry's own completes.
    private func dropRepeatedFinalAnswer(id: String, text: String, turn: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        retriedFinalAnswers[id] = nil
        if !trimmed.isEmpty {
            for (stale, staleTurn) in retriedFinalAnswers where staleTurn == turn {
                retriedFinalAnswers[stale] = nil
                items[stale] = nil
                onEvent(.removeItem(id: stale))
            }
        }
        var seen = finalAnswerTexts[turn] ?? []
        guard !trimmed.isEmpty else { return false }
        if seen.contains(trimmed) {
            if items[id] != nil { items[id] = nil; onEvent(.removeItem(id: id)) }
            return true
        }
        if finalAnswerTexts.count >= 16, finalAnswerTexts[turn] == nil { finalAnswerTexts.removeAll() }
        seen.insert(trimmed)
        finalAnswerTexts[turn] = seen
        return false
    }

    /// Command output held per item; the transcript keeps less, so more is never sent.
    static let maximumCommandOutput = 64 * 1024

    static func bounded(_ output: String) -> String {
        guard output.utf8.count > maximumCommandOutput else { return output }
        var tail = output.utf8.suffix(maximumCommandOutput)
        while let first = tail.first, first & 0xC0 == 0x80 { tail = tail.dropFirst() }
        return String(decoding: tail, as: UTF8.self)
    }

    private func reasoningID(turnID: String, nativeID: String, stream: String, index: Int) -> String {
        // This is the exact pinned Codex adapter part identity. Summary/content
        // streams and each indexed block must remain independent.
        let id = (try? JSONSerialization.data(withJSONObject: [turnID, nativeID, stream, index], options: [.withoutEscapingSlashes]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "[\(turnID)|\(nativeID)|\(stream)|\(index)]"
        reasoningParts[id] = ReasoningPart(turnID: turnID, nativeID: nativeID, stream: stream, index: index)
        return id
    }

    private func completeReasoning(_ native: [String: Any], turnID: String) {
        guard let nativeID = native["id"] as? String else { return }
        for stream in ["summary", "content"] {
            for index in (native[stream] as? [String] ?? []).indices {
                _ = reasoningID(turnID: turnID, nativeID: nativeID, stream: stream, index: index)
            }
        }
        // Keep reserved insertion order for streamed parts; append any parts
        // that arrived only in the provider's completion snapshot afterwards.
        let matching = reasoningParts.filter { $0.value.turnID == turnID && $0.value.nativeID == nativeID }
            .sorted { lhs, rhs in
                let left = lhs.value, right = rhs.value
                if left.stream != right.stream { return left.stream == "summary" }
                return left.index < right.index
            }
        for (id, part) in matching {
            let final = (native[part.stream] as? [String]).flatMap { $0.indices.contains(part.index) ? $0[part.index] : nil }
            let text = final.flatMap { $0.isEmpty ? nil : $0 } ?? items[id]?.detail ?? ""
            reasoningParts.removeValue(forKey: id)
            guard !text.isEmpty else { continue }
            var item = items[id] ?? AgentChatItem(id: id, kind: .tool, text: "Thinking",
                workContext: .init(providerTurnID: turnID, itemType: "reasoning"))
            item.detail = text; item.isComplete = true; item.workContext?.sourceStatus = terminalReasoningStatuses[turnID] ?? "completed"
            items[id] = item; onEvent(.item(item))
        }
    }
}
