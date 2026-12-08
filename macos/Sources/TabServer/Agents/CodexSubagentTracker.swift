import Foundation
import TabProtocol

/// The agents Codex starts, each in a thread of its own: the conversation's `.subagents`
/// and each agent's `.subagentSteps`, read from the notifications of its thread.
///
/// An agent is learned of from the item that started it, a `collabAgentToolCall` naming its
/// thread or a `subAgentActivity` that says it started, in the conversation's thread or in
/// another agent's. Its thread's items, deltas, turns, reroutes and settings changes are its
/// own; a thread that starts without saying its model is asked with `thread/read`.
///
/// Stop ends every agent below the stopped thread with `turn/interrupt`, and an agent whose
/// turn starts after an agent above it was stopped is stopped too. Codex doesn't wake a
/// conversation whose turn already ended when an agent it started finishes, so the
/// runtime is told, and wakes it.
///
/// Confined to the runtime's queue.
///
/// Behavioral reference: orchestration-v2/Adapters/CodexAdapterV2.ts
/// (`registerSubagentThread`, `registerSubagentActivity`, `thread/read` with `includeTurns: false`,
/// child continuation wake, descendant interrupts).
final class CodexSubagentTracker {
    struct Child {
        var thread: String
        /// The thread of the agent, or the conversation, that started it.
        var parent: String
        /// The item that started it, which the transcript shows it under.
        var toolUseID: String
        var description: String
        var role: String?
        var model: String?
        var effort: String?
        var status: AgentSubagent.Status = .running
        var startedAt: Date
        var finishedAt: Date?
        var activeTurn: String?
        var activity: String?
        var toolUses = 0
        var tokens: Int?
        var modelRequested = false
        let transcript = AgentSubagentTranscript()
    }

    typealias Request = (_ method: String, _ params: [String: Any],
                         _ completion: @escaping (Result<[String: Any], Error>) -> Void) -> Void

    /// The conversation's own thread.
    var root: String?
    private let request: Request
    private let emit: (AgentRuntimeEvent) -> Void
    /// A direct child of the conversation's thread finished, completed or failed.
    var onDirectChildFinished: ((Child) -> Void)?
    private(set) var children: [String: Child] = [:]
    private var order: [String] = []
    /// Threads whose work was stopped: an agent below one whose turn starts is stopped too.
    private(set) var stopped: Set<String> = []

    static let maxChildren = AgentSubagent.maxCount

    init(request: @escaping Request, emit: @escaping (AgentRuntimeEvent) -> Void) {
        self.request = request
        self.emit = emit
    }

    var isEmpty: Bool { children.isEmpty }

    func child(_ thread: String) -> Child? { children[thread] }

    /// Running agents, then the newest finished ones.
    func subagents() -> [AgentSubagent] {
        let all = order.compactMap { children[$0] }
        let running = all.filter { $0.status == .running }
        let finished = all.filter { $0.status != .running }.suffix(AgentSubagent.maxFinished)
        return Array((running + finished).prefix(AgentSubagent.maxCount)).map(Self.subagent)
    }

    static func subagent(_ child: Child) -> AgentSubagent {
        let model = [child.model, child.effort].compactMap { $0 }.joined(separator: " · ")
        let activity = child.activity ?? (model.isEmpty ? nil : model)
        return AgentSubagent(id: child.thread, toolUseID: child.toolUseID, description: child.description,
                             agentType: child.role, background: true, status: child.status,
                             activity: activity.flatMap(agentSubagentText).map { String($0.prefix(1024)) },
                             toolUses: child.toolUses, tokens: child.tokens, startedAt: child.startedAt, finishedAt: child.finishedAt,
                             steps: child.transcript.items.count)
    }

    // MARK: Learning of agents

    /// Learns of the agents an item started, in any thread. True when the list changed.
    @discardableResult
    func observe(item: [String: Any], thread: String?) -> Bool {
        guard let id = item["id"] as? String, id.utf8.count <= 1024 else { return false }
        let parent = thread ?? root ?? ""
        var changed = false
        switch item["type"] as? String {
        case "collabAgentToolCall":
            let prompt = (item["prompt"] as? String).map { String($0.split(whereSeparator: \.isNewline).first?.prefix(512) ?? "") }
            for child in item["receiverThreadIds"] as? [String] ?? [] {
                changed = register(thread: child, parent: parent, toolUseID: id, description: prompt,
                                   role: item["agentType"] as? String ?? item["role"] as? String,
                                   model: item["model"] as? String, effort: item["reasoningEffort"] as? String) || changed
            }
            for (child, state) in item["agentsStates"] as? [String: [String: Any]] ?? [:] {
                guard var known = children[child] else { continue }
                let status: AgentSubagent.Status? = switch state["status"] as? String {
                case "completed": .completed
                case "errored", "notFound": .failed
                case "shutdown", "interrupted": .stopped
                case "running", "pendingInit": .running
                default: nil
                }
                if let message = (state["message"] as? String).flatMap(agentSubagentText) { known.activity = message }
                if let status, status != known.status, known.activeTurn == nil {
                    known.status = status
                    known.finishedAt = status == .running ? nil : Date()
                }
                children[child] = known
                changed = true
            }
        case "subAgentActivity":
            guard let child = item["agentThreadId"] as? String else { return false }
            switch item["kind"] as? String {
            case "started":
                changed = register(thread: child, parent: parent, toolUseID: id, description: item["agentPath"] as? String,
                                   role: nil, model: nil, effort: nil)
            case "completed", "interrupted", "failed", "errored":
                guard var known = children[child], known.status == .running else { return false }
                let kind = item["kind"] as? String
                known.status = kind == "completed" ? .completed : kind == "interrupted" ? .stopped : .failed
                known.finishedAt = Date()
                known.activeTurn = nil
                known.transcript.finish()
                children[child] = known
                changed = true
            default: break
            }
        default: break
        }
        if changed { publish() }
        return changed
    }

    @discardableResult
    private func register(thread: String, parent: String, toolUseID: String, description: String?,
                          role: String?, model: String?, effort: String?) -> Bool {
        guard !thread.isEmpty, thread.utf8.count <= 1024, thread != root else { return false }
        if var known = children[thread] {
            if known.model == nil, let model, !model.isEmpty { known.model = String(model.prefix(128)) }
            if known.effort == nil, let effort, !effort.isEmpty { known.effort = String(effort.prefix(32)) }
            children[thread] = known
            return false
        }
        if order.count >= Self.maxChildren {
            // The oldest finished agent goes first; one that still runs stays.
            guard let index = order.firstIndex(where: { children[$0]?.status != .running }) else { return false }
            children[order.remove(at: index)] = nil
        }
        let title = description?.trimmingCharacters(in: .whitespacesAndNewlines)
        children[thread] = Child(thread: thread, parent: parent, toolUseID: toolUseID,
                                 description: title.flatMap { $0.isEmpty ? nil : String($0.prefix(512)) } ?? "Agent",
                                 role: role.flatMap { $0.isEmpty ? nil : String($0.prefix(64)) },
                                 model: model.flatMap { $0.isEmpty ? nil : String($0.prefix(128)) },
                                 effort: effort.flatMap { $0.isEmpty ? nil : String($0.prefix(32)) }, startedAt: Date())
        order.append(thread)
        return true
    }

    // MARK: Agents' threads

    /// Takes a notification of a thread other than the conversation's. Agents' threads fill
    /// their own steps; a thread nobody started here is left alone.
    func receive(_ message: [String: Any], source: AgentProviderJSON?) {
        guard let method = message["method"] as? String, let params = message["params"] as? [String: Any],
              let thread = params["threadId"] as? String, var child = children[thread] else { return }
        var listChanged = false
        switch method {
        case "turn/started":
            let turn = (params["turn"] as? [String: Any])?["id"] as? String
            child.activeTurn = turn
            if child.status != .running { child.status = .running; child.finishedAt = nil; listChanged = true }
            children[thread] = child
            if let turn, stoppedAbove(thread) {
                // An agent above it was stopped; this turn started too late to be stopped with it.
                interrupt(thread: thread, turn: turn)
            }
            if listChanged { publish() }
            // Last: an answer that comes at once must not be overwritten by this copy.
            if child.model == nil, !child.modelRequested { readModel(thread) }
            return
        case "turn/completed":
            let turn = params["turn"] as? [String: Any]
            let status = turn?["status"] as? String
            child.activeTurn = nil
            child.status = status == "completed" ? .completed : status == "failed" ? .failed : .stopped
            child.finishedAt = Date()
            child.transcript.codexRuntime.receive(message, source: source)
            child.transcript.finish()
            children[thread] = child
            emit(.subagentSteps(toolUseID: child.toolUseID, items: child.transcript.items))
            publish()
            if child.parent == root, child.status == .completed || child.status == .failed,
               !stopped.contains(thread), !stoppedAbove(thread) {
                onDirectChildFinished?(child)
            }
            return
        case "model/rerouted":
            if let model = params["toModel"] as? String, !model.isEmpty { child.model = String(model.prefix(128)); listChanged = true }
        case "thread/settings/updated":
            let settings = params["threadSettings"] as? [String: Any] ?? params
            let mode = (settings["collaborationMode"] as? [String: Any])?["settings"] as? [String: Any]
            if let model = (settings["model"] ?? mode?["model"]) as? String, !model.isEmpty {
                child.model = String(model.prefix(128)); listChanged = true
            }
            if let effort = (settings["reasoningEffort"] ?? settings["reasoning_effort"] ?? mode?["reasoning_effort"]) as? String, !effort.isEmpty {
                child.effort = String(effort.prefix(32)); listChanged = true
            }
        case "thread/tokenUsage/updated":
            let total = (params["tokenUsage"] as? [String: Any])?["total"] as? [String: Any]
            if let tokens = agentTokenCount(total?["totalTokens"]) { child.tokens = tokens; listChanged = true }
        case "thread/closed":
            if child.status == .running {
                child.status = .stopped; child.finishedAt = Date(); child.activeTurn = nil
                child.transcript.finish()
                listChanged = true
            }
        case "item/started", "item/completed":
            let item = params["item"] as? [String: Any] ?? [:]
            let type = item["type"] as? String ?? ""
            if !["agentMessage", "reasoning", "userMessage", "plan", "contextCompaction"].contains(type) {
                if method == "item/started" {
                    child.activity = (item["command"] as? String) ?? (item["tool"] as? String) ?? type
                } else {
                    child.toolUses += 1
                }
                listChanged = true
            }
            if method == "item/completed", type == "agentMessage", let text = (item["text"] as? String).flatMap(agentSubagentText) {
                child.activity = text; listChanged = true
            }
            child.transcript.codexRuntime.receive(message, source: source)
            children[thread] = child
            emit(.subagentSteps(toolUseID: child.toolUseID, items: child.transcript.items))
            if listChanged { publish() }
            return
        default:
            if method.hasPrefix("item/") {
                child.transcript.codexRuntime.receive(message, source: source)
                children[thread] = child
                emit(.subagentSteps(toolUseID: child.toolUseID, items: child.transcript.items))
                return
            }
        }
        children[thread] = child
        if listChanged { publish() }
    }

    /// Asks Codex which model an agent's thread runs, as it started without saying.
    private func readModel(_ thread: String) {
        children[thread]?.modelRequested = true
        request("thread/read", ["threadId": thread, "includeTurns": false]) { [weak self] result in
            guard let self, case .success(let response) = result, var child = self.children[thread] else { return }
            let read = response["thread"] as? [String: Any] ?? response
            guard (read["id"] as? String).map({ $0 == thread }) ?? true else { return }
            let model = (read["model"] ?? response["model"]) as? String
            let effort = (read["reasoningEffort"] ?? response["reasoningEffort"]) as? String
            guard model?.isEmpty == false || effort?.isEmpty == false else { return }
            if child.model == nil, let model, !model.isEmpty { child.model = String(model.prefix(128)) }
            if child.effort == nil, let effort, !effort.isEmpty { child.effort = String(effort.prefix(32)) }
            self.children[thread] = child
            self.publish()
        }
    }

    // MARK: Stopping

    /// Whether a thread above `thread` was stopped.
    func stoppedAbove(_ thread: String) -> Bool {
        var current = children[thread]?.parent
        var seen: Set<String> = []
        while let parent = current, !seen.contains(parent) {
            if stopped.contains(parent) { return true }
            seen.insert(parent)
            current = children[parent]?.parent
        }
        return false
    }

    /// The agents below `thread`, at any depth.
    func descendants(of thread: String) -> [String] {
        var found: [String] = []
        var frontier = [thread]
        var seen: Set<String> = [thread]
        while let next = frontier.popLast() {
            for (id, child) in children where child.parent == next && !seen.contains(id) {
                seen.insert(id)
                found.append(id)
                frontier.append(id)
            }
        }
        return found.sorted()
    }

    /// Stops every agent below `thread` that has a turn running, and any of their turns
    /// that start later. Returns how many were asked to stop.
    @discardableResult
    func interruptDescendants(of thread: String) -> Int {
        stopped.insert(thread)
        var count = 0
        for id in descendants(of: thread) {
            stopped.insert(id)
            guard let turn = children[id]?.activeTurn else { continue }
            interrupt(thread: id, turn: turn)
            count += 1
        }
        return count
    }

    private func interrupt(thread: String, turn: String) {
        request("turn/interrupt", ["threadId": thread, "turnId": turn]) { result in
            if case .failure(let error) = result {
                ServerLog.info("codex agent turn not interrupted: \(error.localizedDescription.prefix(200))")
            }
        }
    }

    /// A new message from the person: what was stopped before may run again, and agents
    /// that finished have been seen.
    func beginTurn() {
        stopped.removeAll()
        let finished = order.filter { children[$0]?.status != .running }
        guard !finished.isEmpty else { return }
        for id in finished { children[id] = nil }
        order.removeAll { children[$0] == nil }
        publish()
    }

    /// The message that wakes the conversation when `child` finished after its turn ended.
    static func wakeText(_ child: Child) -> String {
        let outcome = child.status == .failed ? "failed" : "finished"
        return "The agent \"\(child.description.prefix(200))\" (thread \(child.thread)) \(outcome) after your turn ended. "
            + "Read its result and carry on with the task."
    }

    private func publish() {
        emit(.subagents(subagents()))
    }
}
