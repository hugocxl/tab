import Foundation
import TabCore
import TabProtocol

// Kiro CLI's V3 Agent Client Protocol engine (`kiro-cli acp --agent-engine=v3`). Behavioral
// reference: the provider source's packages/provider-kiro (acpSupport.ts, adapter.ts,
// status.ts), checked against Kiro 2.27 to 2.32. Everything here is pure: the runtime and
// the model catalog call it from their own queues.

/// What Tab does differently for Kiro: its session options, extension methods and the
/// shapes of its `_meta.kiro` notes.
enum KiroAcp {
    /// Kiro's agent option: its custom agents are the choices of a `mode` select.
    static let agentConfigID = "mode"
    /// Kiro's model option, which it advertises only after `session/new` answers.
    static let modelConfigID = "model"
    /// Kiro's reasoning option, advertised only while a model with levels runs.
    static let effortConfigID = "effortLevel"
    /// Kiro's permission posture: on (Autopilot) runs tools itself, off (Supervised) asks.
    static let autopilotConfigID = "autopilot"
    /// Compacts the session; Kiro answers a `/compact` prompt as ordinary chat.
    static let compactMethod = "_kiro/session/compact"
    /// Adds a text message to the running turn, read at the agent's next step.
    static let steerMethod = "_session/steer"
    /// Asks for Kiro's session option template without opening a session.
    static let configTemplateMethod = "_kiro/config/template"
    /// The tool ID of Kiro 2.31's own Identity Center cloud-config fetch.
    static let cloudConfigToolID = "fetch_cloud_config"
    /// How long a stop waits for Kiro to show it started the prompt before it cancels anyway:
    /// Kiro 2.27.1 can drop a cancel sent just after `session/prompt` and run the turn to the end.
    static let cancelHoldBound: TimeInterval = 2
    /// How long the effort write waits for Kiro to advertise the model just written; Kiro
    /// 2.27.0 sent it 40 to 90 ms after the write's answer.
    static let modelAdvertBound: TimeInterval = 2

    // MARK: Launch

    /// `clientCapabilities._meta` for `initialize`: Kiro loads the user's hooks only when a
    /// client opts in, and `v2` has it run them itself rather than ask Tab with `_kiro/hooks/*`.
    static let clientCapabilitiesMeta: [String: Any] = ["kiro": ["hooks": ["enabled": true, "v2": true]]]

    /// The `autopilot` value for an access mode: on only for Full access, so Supervised
    /// keeps every tool prompt, and Kiro's end-of-turn review, in front of the person.
    static func autopilot(_ access: AgentAccessMode) -> String {
        access == .fullAccess ? "on" : "off"
    }

    // MARK: Sign-in

    /// Reads `kiro-cli whoami --format json`: `{"account":null}` with a failing exit when
    /// signed out. Only the first non-empty line is JSON; an Identity Center sign-in
    /// follows it with a plain-text `Profile:` block.
    static func whoami(_ data: Data, succeeded: Bool) -> (AgentProviderHealth.Auth, String?, String?) {
        let text = String(decoding: data, as: UTF8.self)
        let line = text.split(whereSeparator: \.isNewline).lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        let json = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        guard succeeded else {
            return (json != nil || text.contains(#""account":null"#) ? .signedOut : .unknown, nil, nil)
        }
        guard let json else { return (.signedIn, nil, nil) }
        if let account = json["account"], account is NSNull { return (.signedOut, nil, nil) }
        let details = json["account"] as? [String: Any]
        let email = (details?["email"] as? String) ?? (json["email"] as? String) ?? (json["account"] as? String)
        let method = (details?["type"] as? String) ?? (json["accountType"] as? String) ?? (json["authMethod"] as? String)
        return (.signedIn, method.map { $0 == "ApiKey" ? "Kiro API key" : $0 }, email.map { String($0.prefix(256)) })
    }

    // MARK: Models

    private static let claudeLevels = ["low", "medium", "high", "xhigh", "max"]
    private static let claude46Levels = ["low", "medium", "high", "max"]
    private static let gpt56Levels = ["none"] + claudeLevels
    private static let kimiLevels = ["low", "high", "max"]

    /// Reasoning levels per Kiro model ID and its default level, as Kiro 2.32.0 advertises
    /// them, since `--list-models` names none. Unlisted models take no level; the runtime
    /// sends only a level the live session offers.
    static let modelEffort: [String: (levels: [String], defaultLevel: String)] = [
        "claude-fable-5.1": (claudeLevels, "high"),
        "claude-opus-5.5": (claudeLevels, "medium"),
        "claude-opus-5": (claudeLevels, "high"),
        "claude-opus-4.8": (claudeLevels, "high"),
        "claude-opus-4.7": (claudeLevels, "xhigh"),
        "claude-opus-4.6": (claude46Levels, "high"),
        "claude-sonnet-5.5": (claudeLevels, "high"),
        "claude-sonnet-5": (claudeLevels, "high"),
        "claude-sonnet-4.6": (claude46Levels, "high"),
        "gpt-5.6-sol": (gpt56Levels, "high"),
        "gpt-5.6-terra": (gpt56Levels, "high"),
        "gpt-5.6-luna": (gpt56Levels, "high"),
        "kimi-k3": (kimiLevels, "max"),
    ]

    /// Reads `kiro-cli chat --list-models --format json`: `{"models":[{"model_id","model_name"}],
    /// "default_model"}`. Nil when it isn't that shape or lists nothing.
    static func models(fromList data: Data) -> [AgentModelDescriptor]? {
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let rows = json["models"] as? [[String: Any]] else { return nil }
        let defaultID = json["default_model"] as? String
        var seen = Set<String>()
        var result: [AgentModelDescriptor] = []
        for row in rows {
            guard let id = (row["model_id"] as? String)?.trimmingCharacters(in: .whitespaces), !id.isEmpty else { continue }
            let name = (row["model_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
            let effort = modelEffort[id]
            let model = AgentModelDescriptor(id: id, title: name,
                                             reasoningEfforts: effort?.levels.map(AgentReasoningEffort.init(rawValue:)) ?? [],
                                             defaultReasoningEffort: effort.map { AgentReasoningEffort(rawValue: $0.defaultLevel) },
                                             isDefault: id == defaultID)
            guard (try? AgentModelCatalogReply(models: [model]).validate()) != nil, seen.insert(id).inserted else { continue }
            result.append(model)
            if result.count == AgentModelCatalogReply.maxModels { break }
        }
        return result.isEmpty ? nil : result
    }

    /// The account's models: `whoami` first, since a signed-out `--list-models` opens a
    /// browser sign-in, then `chat --list-models`. Empty when either fails. `prefix` goes
    /// before each command's arguments, for a test's stand-in.
    static func discoverModels(executable: String, prefix: [String], directory: String,
                               environment: [String: String], timeout: TimeInterval) async -> AgentModelCatalogReply {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                func run(_ arguments: [String]) -> ProcessOutput? {
                    try? ProcessRunner.run(executable, prefix + arguments, directory: directory, environment: environment, timeout: timeout)
                }
                let signedIn = environment["KIRO_API_KEY"]?.isEmpty == false
                    || run(["whoami", "--format", "json"]).map { whoami($0.stdout, succeeded: $0.succeeded).0 == .signedIn } == true
                guard signedIn, let list = run(["chat", "--list-models", "--format", "json"]), list.succeeded,
                      let models = models(fromList: list.stdout) else { return continuation.resume(returning: .init(models: [])) }
                continuation.resume(returning: .init(models: models, source: "live"))
            }
        }
    }

    // MARK: Agents

    /// Kiro's agents, asked with `initialize` and `_kiro/config/template` alone: no
    /// `session/new`, so no MCP server starts and no session is kept. Empty when Kiro
    /// doesn't answer within `timeout`.
    static func discoverAgents(launch: AgentProcess.Launch, directory: String,
                               timeout: TimeInterval) async -> (agents: [AcpSessionOptions.Choice], current: String?) {
        let discovery = KiroAgentDiscovery()
        return await discovery.run(launch: launch, directory: directory, timeout: timeout)
    }

    /// Kiro's agents, from its `_kiro/config/template` answer: the choices of its `mode`
    /// select, with the current one first-class as the default. One agent is nothing to
    /// choose between, so fewer than two read as none.
    static func agents(fromTemplate result: Any?) -> (agents: [AcpSessionOptions.Choice], current: String?) {
        let options = ((result as? [String: Any])?["configOptions"] as? [[String: Any]]) ?? []
        let mode = AcpSessionOptions(["configOptions": options]).configOptions.first { $0.id == agentConfigID }
        var seen = Set<String>()
        let choices = (mode?.choices ?? []).compactMap { choice -> AcpSessionOptions.Choice? in
            let id = choice.id.trimmingCharacters(in: .whitespaces)
            guard !id.isEmpty, seen.insert(id).inserted else { return nil }
            let name = choice.name.trimmingCharacters(in: .whitespaces)
            let description = choice.description?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .init(id: id, name: name.isEmpty ? id : name, description: description?.isEmpty == false ? description : nil)
        }
        guard choices.count >= 2 else { return ([], nil) }
        return (choices, mode?.current.flatMap { current in choices.contains { $0.id == current } ? current : nil })
    }

    // MARK: Capabilities

    /// Whether `initialize` lists `_kiro/session/compact` among Kiro's extension methods.
    static func compacts(_ initialized: [String: Any]?) -> Bool {
        let meta = (initialized?["agentCapabilities"] as? [String: Any])?["_meta"] as? [String: Any]
        let methods = (meta?["kiro"] as? [String: Any])?["extensionMethods"] as? [String] ?? []
        return methods.contains(compactMethod)
    }

    /// Whether Kiro forks at a prompt's `userMessageId`: `sessionCapabilities.fork._meta.kiro.messageId`.
    static func forksAtMessage(_ initialized: [String: Any]?) -> Bool {
        let sessions = (initialized?["agentCapabilities"] as? [String: Any])?["sessionCapabilities"] as? [String: Any]
        let meta = (sessions?["fork"] as? [String: Any])?["_meta"] as? [String: Any]
        return (meta?["kiro"] as? [String: Any])?["messageId"] as? Bool == true
    }

    /// Whether Kiro forks sessions at all.
    static func forks(_ initialized: [String: Any]?) -> Bool {
        let sessions = (initialized?["agentCapabilities"] as? [String: Any])?["sessionCapabilities"] as? [String: Any]
        return AcpAgentRuntime.advertises(sessions?["fork"])
    }

    /// `_meta` for `session/fork` at the prompt Kiro named `messageId`.
    static func forkMeta(_ messageId: String) -> [String: Any] { ["kiro": ["messageId": messageId]] }

    // MARK: Updates

    /// An update's `_meta.kiro`, when it has one.
    static func meta(_ update: [String: Any]) -> [String: Any]? {
        (update["_meta"] as? [String: Any])?["kiro"] as? [String: Any]
    }

    /// The `_meta.kiro.kind` of a `session_info_update`.
    static func infoKind(_ update: [String: Any]) -> String? {
        guard update["sessionUpdate"] as? String == "session_info_update" else { return nil }
        return meta(update)?["kind"] as? String
    }

    /// The ID Kiro gave the prompt just sent (`user_message_id_assigned`), which a fork names.
    static func userMessageID(_ update: [String: Any]) -> String? {
        guard infoKind(update) == "user_message_id_assigned",
              let id = meta(update)?["userMessageId"] as? String, !id.isEmpty, id.utf8.count <= 4096 else { return nil }
        return id
    }

    /// The steer Kiro just gave the model (`steering_injected`), by the ID `_session/steer` returned.
    static func injectedSteerID(_ update: [String: Any]) -> String? {
        guard infoKind(update) == "steering_injected" else { return nil }
        return meta(update)?["messageId"] as? String
    }

    /// The message ID of an accepted steer: `{queued: true, messageId}`; nil when not queued.
    static func queuedSteerID(_ result: Any?) -> String? {
        guard let result = result as? [String: Any], result["queued"] as? Bool == true,
              let id = result["messageId"] as? String else { return nil }
        return id
    }

    /// Whether `_kiro/session/compact` answered `{success: true}`.
    static func compacted(_ result: Any?) -> Bool {
        (result as? [String: Any])?["success"] as? Bool == true
    }

    /// Whether an update shows Kiro started the prompt, so a cancel now is honored: a
    /// `turn_start` note or output only a running prompt makes.
    static func isPromptActivity(_ update: [String: Any]) -> Bool {
        switch update["sessionUpdate"] as? String {
        case "agent_message_chunk", "agent_message", "agent_thought_chunk", "agent_thought", "tool_call",
             "tool_call_update", "tool_call_content_chunk", "plan", "plan_update":
            return true
        case "session_info_update":
            return infoKind(update) == "turn_start"
        default:
            return false
        }
    }

    /// The sub-agent an update belongs to: `_meta.kiro.agentSubtaskId` on anything but the
    /// `invoke_sub_agent` call that started it.
    static func subtaskID(_ update: [String: Any]) -> String? {
        guard let meta = meta(update), meta["kind"] as? String != "agent-subtask",
              let id = meta["agentSubtaskId"] as? String, !id.isEmpty else { return nil }
        return id
    }

    /// Whether a tool call is Kiro's `invoke_sub_agent`, whose `_meta.kiro.kind` is `agent-subtask`.
    static func isSubagentLaunch(_ update: [String: Any]) -> Bool {
        guard let meta = meta(update) else { return false }
        return meta["kind"] as? String == "agent-subtask" && meta["agentSubtaskId"] is String
    }

    /// Kiro's prompt errors carry a sentence meant for the person, such as -32000 "The model
    /// 'x' is not available. Please select a different model and try again." Those that
    /// aren't about signing in fail the turn with Kiro's words; the agent stays up.
    static func promptFailure(_ error: AcpError) -> AgentTurnFailure? {
        guard error.code == -32000, !error.isRateLimit,
              AgentFailureClassifier.kind(of: error.message) != .authenticationRequired else { return nil }
        return AgentFailureClassifier.classify(error.message, provider: AgentChatProvider.kiro.name,
                                               code: String(error.code), kind: .unknown)
    }
}

/// Drops Kiro 2.31's own `fetch_cloud_config` tool call for an Identity Center account,
/// which can land inside the person's turn, and every update that follows it.
struct KiroCloudConfigFilter {
    private var running: Set<String> = []

    /// Whether `update` belongs to the cloud-config fetch and is left out.
    mutating func drops(_ update: [String: Any]) -> Bool {
        guard ["tool_call", "tool_call_update", "tool_call_content_chunk"].contains(update["sessionUpdate"] as? String ?? ""),
              let callID = update["toolCallId"] as? String else { return false }
        if KiroAcp.meta(update)?["toolId"] as? String == KiroAcp.cloudConfigToolID {
            if running.count >= 64 { running.removeAll() }
            running.insert(callID)
        } else if !running.contains(callID) {
            return false
        }
        if let status = update["status"] as? String, status == "completed" || status == "failed" { running.remove(callID) }
        return true
    }
}

/// After an injected steer, Kiro's model can end its reply with a `[STEERING steer-…: …]`
/// note meant for Kiro's own interface. This drops it from the streamed text, holding back
/// the end of a chunk that could be the start of the note until the next chunk says.
struct KiroSteeringNoteFilter {
    static let marker = "[STEERING steer-"
    private var active = false
    private var held = ""
    private var inNote = false

    /// Starts and stops watching on Kiro's `steering_injected` and `steering_cleared` notes.
    mutating func note(_ update: [String: Any]) {
        switch KiroAcp.infoKind(update) {
        case "steering_injected": (active, held, inNote) = (true, "", false)
        case "steering_cleared": (active, held, inNote) = (false, "", false)
        default: break
        }
    }

    /// The visible part of a message chunk's text.
    mutating func filter(_ text: String) -> String {
        guard active else { return text }
        var pending = held + text
        var visible = ""
        held = ""
        while !pending.isEmpty {
            if inNote {
                guard let end = pending.firstIndex(of: "]") else { pending = ""; break }
                pending = String(pending[pending.index(after: end)...])
                inNote = false
                continue
            }
            if let start = pending.range(of: Self.marker) {
                var before = String(pending[..<start.lowerBound])
                while before.last?.isWhitespace == true { before.removeLast() }
                visible += before
                pending = String(pending[start.upperBound...])
                inNote = true
                continue
            }
            let keep = Self.prefixLength(pending)
            visible += pending.dropLast(keep)
            held = String(pending.suffix(keep))
            break
        }
        return visible
    }

    /// Releases any held trailing prefix when a turn finishes without another chunk.
    mutating func flush() -> String {
        let remainder = held
        held = ""
        return remainder
    }

    /// The length of the longest end of `text` that could still grow into the marker.
    static func prefixLength(_ text: String) -> Int {
        var length = min(text.count, marker.count - 1)
        while length > 0 {
            if marker.hasPrefix(text.suffix(length)) { return length }
            length -= 1
        }
        return 0
    }
}

/// Kiro's sub-agents run inside the parent's session: `invoke_sub_agent` starts one, and
/// its own updates carry `_meta.kiro.agentSubtaskId`. Each shows with the conversation's
/// agents, and its updates become its own steps. Confined to the runtime's queue.
final class KiroSubagents: @unchecked Sendable {
    private final class Child: @unchecked Sendable {
        let id: String
        var toolCallID: String
        var toolUseID: String
        var description = "Kiro sub-agent"
        var agentType: String?
        var status: AgentSubagent.Status = .running
        var startedAt = Date()
        var finishedAt: Date?
        var toolUses = 0
        var activity: String?
        var items: [AgentChatItem] = []
        lazy var updates = AcpSessionUpdates { [weak self] event in self?.record(event) }

        init(id: String, toolCallID: String, toolUseID: String) {
            self.id = id
            self.toolCallID = toolCallID
            self.toolUseID = toolUseID
        }

        private func record(_ event: AgentRuntimeEvent) {
            switch event {
            case .item(let item):
                if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = item } else {
                    items.append(item)
                    if items.count > 200 { items.removeFirst(items.count - 200) }
                }
            case .textDelta(let id, let text):
                if let index = items.firstIndex(where: { $0.id == id }) { items[index].text += text }
            default:
                break
            }
        }
    }

    private var children: [String: Child] = [:]
    private var order: [String] = []

    var isEmpty: Bool { children.isEmpty }

    /// Notes an `invoke_sub_agent` call or its update. Says whether the list changed.
    func noteLaunch(_ update: [String: Any], itemID: String) -> Bool {
        guard KiroAcp.isSubagentLaunch(update), let meta = KiroAcp.meta(update),
              let id = meta["agentSubtaskId"] as? String, let callID = update["toolCallId"] as? String else { return false }
        let child = children[id] ?? {
            let child = Child(id: id, toolCallID: callID, toolUseID: itemID)
            if children.count >= AgentSubagent.maxCount, let oldest = order.first {
                children.removeValue(forKey: oldest)
                order.removeFirst()
            }
            children[id] = child
            order.append(id)
            return child
        }()
        if let raw = update["rawInput"] as? [String: Any] {
            if let prompt = (raw["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
                child.description = String((prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? prompt).prefix(512))
            }
            if let name = (raw["name"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
                child.agentType = String(name.prefix(256))
            }
        } else if child.description == "Kiro sub-agent", let title = update["title"] as? String, !title.isEmpty {
            child.description = String(title.prefix(512))
        }
        switch update["status"] as? String {
        case "completed": finish(child, .completed)
        case "failed": finish(child, .failed)
        default: break
        }
        return true
    }

    private func finish(_ child: Child, _ status: AgentSubagent.Status) {
        guard child.status == .running else { return }
        child.status = status
        child.finishedAt = Date()
        child.activity = nil
        child.updates.endTurn(interrupted: false, failed: status == .failed)
    }

    /// Routes a sub-agent's own update into its steps. Returns its tool row's ID and steps,
    /// or nil when no known sub-agent sent it.
    func route(_ update: [String: Any], subtask id: String) -> (toolUseID: String, items: [AgentChatItem])? {
        guard let child = children[id] else { return nil }
        let kind = child.updates.receive(update)
        if kind == "tool_call" {
            child.toolUses += 1
            child.activity = (update["title"] as? String).map { String($0.prefix(512)) }
        }
        return (child.toolUseID, child.items)
    }

    /// Ends every running sub-agent as its turn ended.
    func endTurn(interrupted: Bool) {
        for id in order {
            guard let child = children[id], child.status == .running else { continue }
            finish(child, interrupted ? .stopped : .completed)
        }
    }

    /// Forgets finished sub-agents, as the person writes again. Says whether any were.
    func clearFinished() -> Bool {
        let finished = order.filter { children[$0]?.status != .running }
        for id in finished { children.removeValue(forKey: id) }
        order.removeAll { children[$0] == nil }
        return !finished.isEmpty
    }

    /// The sub-agents, as the conversation's agents list shows them.
    func subagents() -> [AgentSubagent] {
        order.compactMap { children[$0] }.map { child in
            AgentSubagent(id: child.id, toolUseID: child.toolUseID, description: child.description, agentType: child.agentType,
                          status: child.status, activity: child.activity, toolUses: child.toolUses,
                          startedAt: child.startedAt, finishedAt: child.finishedAt, steps: child.items.count)
        }
    }
}

/// One `initialize` and `_kiro/config/template` exchange. State lives on its queue.
private final class KiroAgentDiscovery: @unchecked Sendable {
    private let queue = DispatchQueue(label: "tab.kiro-agents")
    private var process: AgentProcess?
    private var continuation: CheckedContinuation<(agents: [AcpSessionOptions.Choice], current: String?), Never>?
    private var bytes = 0

    func run(launch: AgentProcess.Launch, directory: String,
             timeout: TimeInterval) async -> (agents: [AcpSessionOptions.Choice], current: String?) {
        await withCheckedContinuation { continuation in
            queue.async {
                self.continuation = continuation
                self.queue.asyncAfter(deadline: .now() + timeout) { self.finish(nil) }
                do {
                    self.process = try AgentProcess(launch: launch, directory: directory, onLine: { data in
                        self.queue.async { self.receive(data) }
                    }, onExit: { _, _ in
                        self.queue.async { self.finish(nil) }
                    })
                    try self.write(1, "initialize", AcpAgentRuntime.initializeParams(provider: .kiro))
                } catch { self.finish(nil) }
            }
        }
    }

    private func write(_ id: Int, _ method: String, _ params: [String: Any]) throws {
        try process?.write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    private func receive(_ data: Data) {
        guard continuation != nil else { return }
        bytes += data.count
        guard bytes <= AgentModelCatalogService.maxCacheBytes,
              let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if bytes > AgentModelCatalogService.maxCacheBytes { finish(nil) }
            return
        }
        if message["method"] != nil {
            if let id = message["id"] {
                try? process?.write(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Not supported while listing agents."]])
            }
            return
        }
        switch message["id"] as? Int {
        case 1:
            guard message["result"] != nil else { return finish(nil) }
            do { try write(2, KiroAcp.configTemplateMethod, [:]) } catch { finish(nil) }
        case 2:
            finish(message["result"])
        default:
            break
        }
    }

    private func finish(_ result: Any?) {
        guard let continuation else { return }
        self.continuation = nil
        process?.stop()
        process = nil
        continuation.resume(returning: KiroAcp.agents(fromTemplate: result))
    }
}
