import Foundation
import TabProtocol

// What Tab does differently for particular ACP agents, matched by registry ID, the name the
// agent gives in `initialize`, or its executable. Behavioral reference: the provider
// source's packages/provider-acp-registry (copilotAcp, devinAcp, claudeAcp, kimiAcp,
// droidAcp, ompAcp, opencodeAcp, driver). Everything here is pure, apart from the trackers
// the runtime keeps on its own queue.

/// An ACP agent Tab knows the habits of.
enum AcpAgentFlavor: String, CaseIterable, Sendable {
    case generic
    case copilot
    case devin
    case claudeAcp
    case kimi
    case mistralVibe
    case droid
    case omp
    case openCode
    case hermes
    case glm
    case fx
    case commandCode
    case goose
    case piAcp

    /// Registry IDs, `agentInfo.name`s and executable names, lowercased, that mean the flavor.
    fileprivate var names: Set<String> {
        switch self {
        case .generic: []
        case .copilot: ["github-copilot", "github-copilot-cli", "copilot", "copilot-cli", "@github/copilot"]
        case .devin: ["devin", "devin-cli", "cognition-devin"]
        case .claudeAcp: ["claude-acp", "claude-code-acp", "claude-agent-acp", "@zed-industries/claude-code-acp",
                          "@agentclientprotocol/claude-agent-acp"]
        case .kimi: ["kimi", "kimi-code", "kimi-cli", "kimi code"]
        case .mistralVibe: ["mistral-vibe", "vibe", "vibe-acp", "mistral vibe"]
        case .droid: ["factory-droid", "droid", "factory droid"]
        case .omp: ["omp", "oh-my-pi"]
        case .openCode: ["opencode", "sst-opencode"]
        case .hermes: ["hermes-agent", "hermes"]
        case .glm: ["glm-acp-agent", "glm-acp", "glm"]
        case .fx: ["fx", "vercel-fx", "fx-agent"]
        case .commandCode: ["command-code", "commandcode", "cmdc"]
        case .goose: ["goose"]
        case .piAcp: ["pi-acp", "pi"]
        }
    }

    /// The flavor of an agent from what Tab knows of it, the registry ID first, then the
    /// name it gave, then its executable's name.
    static func match(agentID: String? = nil, agentName: String? = nil, executable: String? = nil) -> AcpAgentFlavor {
        let executableName = executable.map { (($0 as NSString).lastPathComponent as String).lowercased() }
        for candidate in [agentID?.lowercased(), agentName?.lowercased(), executableName] {
            guard let candidate = candidate?.trimmingCharacters(in: .whitespaces), !candidate.isEmpty else { continue }
            if let flavor = allCases.first(where: { $0.names.contains(candidate) }) { return flavor }
        }
        return .generic
    }
}

/// What a flavor changes in how Tab runs the agent.
struct AcpQuirks: Equatable, Sendable {
    var flavor: AcpAgentFlavor = .generic
    /// Writes the model before every prompt, even one the agent reports as current: Copilot
    /// forgets a model it reports after a load.
    var alwaysSetModel = false
    /// Offers MCP servers over HTTP when the agent takes both HTTP and stdio.
    var prefersHttpMcp = false
    /// Client terminals run their command through a shell.
    var shellCommands = false
    /// Added to the agent's environment.
    var environment: [String: String] = [:]
    /// A lost session means the agent's process has to be replaced.
    var restartsOnLostSession = false
    /// The agent goes on after its prompt answers, so the turn ends only after a quiet spell.
    var continuesAfterSettle = false
    /// The prompt's usage counts only that turn, so it is also the context in use.
    var reportsPerTurnPromptUsage = false
    /// Models the agent listed are kept when a load answers without them.
    var preservesProbedModelsOnLoad = false
    /// Folds the agent's own question forms into Tab's.
    var elicitationFold: AcpElicitationFold.Style?
    /// Permission options Tab never offers.
    var hiddenPermissionOptions: Set<String> = []

    static func quirks(for flavor: AcpAgentFlavor) -> AcpQuirks {
        var quirks = AcpQuirks(flavor: flavor)
        switch flavor {
        case .copilot:
            quirks.alwaysSetModel = true
            quirks.prefersHttpMcp = true
            quirks.restartsOnLostSession = true
            quirks.continuesAfterSettle = true
        case .devin:
            quirks.shellCommands = true
            quirks.hiddenPermissionOptions = ["plan_bypass"]
        case .claudeAcp:
            quirks.environment = [AcpClaudeAcp.experimentalV2Variable: "1"]
        case .kimi:
            quirks.preservesProbedModelsOnLoad = true
        case .droid:
            quirks.elicitationFold = .droid
        case .omp:
            quirks.elicitationFold = .omp
        case .openCode:
            quirks.elicitationFold = .openCode
        case .hermes:
            quirks.continuesAfterSettle = true
        case .glm:
            quirks.reportsPerTurnPromptUsage = true
        case .commandCode:
            quirks.prefersHttpMcp = true
        case .generic, .mistralVibe, .fx, .goose, .piAcp:
            break
        }
        return quirks
    }

    static func match(agentID: String? = nil, agentName: String? = nil, executable: String? = nil) -> AcpQuirks {
        quirks(for: AcpAgentFlavor.match(agentID: agentID, agentName: agentName, executable: executable))
    }

    /// `clientCapabilities._meta` additions the flavor opts in to.
    var clientCapabilitiesMeta: [String: Any]? {
        switch flavor {
        case .copilot: AcpCopilot.clientCapabilitiesMeta
        case .devin: AcpDevin.clientCapabilitiesMeta
        default: nil
        }
    }

    /// The agent's permission options without the ones Tab never offers.
    func answerableOptions(_ options: [[String: Any]]) -> [[String: Any]] {
        guard !hiddenPermissionOptions.isEmpty else { return options }
        return options.filter { option in
            let id = (option["optionId"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            return !hiddenPermissionOptions.contains(id)
        }
    }
}

// MARK: - GitHub Copilot CLI

enum AcpCopilot {
    static let metaKey = "github.com/copilot"
    /// Copilot's raw event notification, sent once the client opts in.
    static let sessionEventMethod = "github.com/copilot/sessionEvent"

    static let clientCapabilitiesMeta: [String: Any] = [metaKey: ["events": [
        "subagent.started", "subagent.completed", "subagent.failed", "assistant.message_delta",
        "assistant.reasoning_delta", "session.compaction_complete", "assistant.turn_start",
        "assistant.idle", "tool.execution_start",
    ]]]

    /// Copilot keeps failing every prompt with these until its process is replaced.
    private static let lostSessionMarkers = [
        "session event delivery failed: session not found: ",
        "session lock unavailable during is_session_generation_current: acquisition timed out",
    ]

    static func isLostSession(_ error: AcpError) -> Bool {
        error.code == -32603 && lostSessionMarkers.contains { error.message.contains($0) }
    }

    /// The subagent an update belongs to, by `_meta["github.com/copilot"].agentId` or
    /// `parentToolCallId`; nil for the main agent's own.
    static func subagentID(_ update: [String: Any]) -> String? {
        let meta = (update["_meta"] as? [String: Any])?[metaKey] as? [String: Any]
        if let parent = meta?["parentToolCallId"] as? String, !parent.isEmpty { return parent }
        guard let agent = meta?["agentId"] as? String, !agent.isEmpty, agent != "main", agent != "root" else { return nil }
        return agent
    }
}

// MARK: - Devin

enum AcpDevin {
    static let clientCapabilitiesMeta: [String: Any] = [
        "cognition.ai/subagentSupport": true,
        "cognition.ai/messageGrouping": true,
    ]

    /// The update as the main transcript takes it, with what the subagent it belongs to is,
    /// if any: Devin names the parent of a subagent's update in
    /// `_meta["cognition.ai/subagent_context"].parentAgentId`, `root` for the main agent.
    /// A streamed message's ID and a tool's own name fill in what the update leaves out.
    static func normalize(_ update: [String: Any]) -> (update: [String: Any], subagent: String?) {
        var update = update
        let meta = update["_meta"] as? [String: Any]
        let context = meta?["cognition.ai/subagent_context"] as? [String: Any]
        let parent = context?["parentAgentId"] as? String
        let subagent = parent.flatMap { $0 == "root" || $0.isEmpty ? nil : (context?["agentId"] as? String ?? $0) }
        let kind = update["sessionUpdate"] as? String
        if kind == "agent_message_chunk" || kind == "agent_thought_chunk",
           let messageID = meta?["cognition.ai/streamingMessageId"] as? String {
            update["messageId"] = messageID
        }
        if kind == "tool_call" || kind == "tool_call_update", let name = meta?["cognition.ai/inferenceToolName"] as? String,
           (update["title"] as? String).map({ $0.isEmpty || $0 == "Tool" }) ?? true {
            update["title"] = name
        }
        return (update, subagent)
    }

    /// A subagent's start or end, as Devin's tool call meta reports it.
    static func subagentChange(_ update: [String: Any]) -> AcpSubagentTracker.Change? {
        let meta = update["_meta"] as? [String: Any]
        let completed = meta?["cognition.ai/subagent_completed"] as? [String: Any]
        let started = meta?["cognition.ai/subagent_started"] as? [String: Any]
        guard let data = completed ?? started, let id = data["agentId"] as? String, !id.isEmpty else { return nil }
        if let completed {
            return .finished(id: id, status: completed["success"] as? Bool == false ? .failed : .completed)
        }
        return .started(id: id, toolCallID: update["toolCallId"] as? String,
                        description: (started?["title"] as? String) ?? (started?["task"] as? String) ?? "Devin subagent",
                        agentType: started?["model"] as? String)
    }
}

// MARK: - Claude ACP

enum AcpClaudeAcp {
    static let experimentalV2Variable = "CLAUDE_AGENT_ACP_EXPERIMENTAL_V2"
    private static let subagentTools: Set<String> = ["Task", "Agent"]

    /// A Task or Agent tool call starting or ending a subagent.
    static func subagentChange(_ update: [String: Any]) -> AcpSubagentTracker.Change? {
        let claude = (update["_meta"] as? [String: Any])?["claudeCode"] as? [String: Any]
        guard let tool = claude?["toolName"] as? String, subagentTools.contains(tool),
              let id = update["toolCallId"] as? String, !id.isEmpty else { return nil }
        switch update["status"] as? String {
        case "completed": return .finished(id: id, status: .completed)
        case "failed": return .finished(id: id, status: .failed)
        default:
            let raw = update["rawInput"] as? [String: Any]
            let description = (raw?["description"] as? String) ?? (update["title"] as? String) ?? "Claude subagent"
            return .started(id: id, toolCallID: id, description: description, agentType: raw?["subagent_type"] as? String)
        }
    }

    /// The Task call a subagent's own update belongs to.
    static func parentToolUseID(_ update: [String: Any]) -> String? {
        let claude = (update["_meta"] as? [String: Any])?["claudeCode"] as? [String: Any]
        return claude?["parentToolUseId"] as? String
    }
}

// MARK: - Subagents

/// The subagents an agent reports through its tool calls, by their lifecycle alone.
final class AcpSubagentTracker: @unchecked Sendable {
    enum Change: Equatable {
        case started(id: String, toolCallID: String?, description: String, agentType: String?)
        case finished(id: String, status: AgentSubagent.Status)
    }

    private struct Child {
        var id: String
        var toolUseID: String?
        var description: String
        var agentType: String?
        var status: AgentSubagent.Status = .running
        var startedAt = Date()
        var finishedAt: Date?
        var toolUses = 0
        var activity: String?
    }

    private var children: [String: Child] = [:]
    private var order: [String] = []

    var isEmpty: Bool { children.isEmpty }
    var hasRunning: Bool { children.values.contains { $0.status == .running } }

    /// Applies a change. Says whether the list changed.
    @discardableResult
    func apply(_ change: Change, itemID: String? = nil) -> Bool {
        switch change {
        case let .started(id, _, description, agentType):
            if var child = children[id] {
                let before = (child.description, child.agentType)
                child.description = String(description.prefix(512))
                child.agentType = agentType.map { String($0.prefix(256)) } ?? child.agentType
                children[id] = child
                return before != (child.description, child.agentType)
            }
            if children.count >= AgentSubagent.maxCount, let oldest = order.first {
                children.removeValue(forKey: oldest)
                order.removeFirst()
            }
            children[id] = Child(id: id, toolUseID: itemID, description: String(description.prefix(512)),
                                 agentType: agentType.map { String($0.prefix(256)) })
            order.append(id)
            return true
        case let .finished(id, status):
            guard var child = children[id], child.status == .running else { return false }
            child.status = status
            child.finishedAt = Date()
            child.activity = nil
            children[id] = child
            return true
        }
    }

    /// Notes a subagent's own tool call. Says whether the list changed.
    @discardableResult
    func noteActivity(_ id: String, update: [String: Any]) -> Bool {
        guard var child = children[id], child.status == .running, update["sessionUpdate"] as? String == "tool_call" else { return false }
        child.toolUses += 1
        child.activity = (update["title"] as? String).map { String($0.prefix(512)) }
        children[id] = child
        return true
    }

    func endTurn(interrupted: Bool) {
        for id in order where children[id]?.status == .running { apply(.finished(id: id, status: interrupted ? .stopped : .completed)) }
    }

    func clearFinished() -> Bool {
        let finished = order.filter { children[$0]?.status != .running }
        for id in finished { children.removeValue(forKey: id) }
        order.removeAll { children[$0] == nil }
        return !finished.isEmpty
    }

    func contains(_ id: String) -> Bool { children[id] != nil }

    func subagents() -> [AgentSubagent] {
        order.compactMap { children[$0] }.map { child in
            AgentSubagent(id: child.id, toolUseID: child.toolUseID, description: child.description, agentType: child.agentType,
                          status: child.status, activity: child.activity, toolUses: child.toolUses,
                          startedAt: child.startedAt, finishedAt: child.finishedAt)
        }
    }

    /// Copilot's raw session event, when it starts or ends a subagent.
    static func copilotChange(_ params: [String: Any]) -> Change? {
        let data = params["data"] as? [String: Any] ?? [:]
        guard let id = (data["toolCallId"] as? String) ?? (params["agentId"] as? String) ?? (data["agentId"] as? String),
              !id.isEmpty else { return nil }
        switch params["type"] as? String {
        case "subagent.started":
            let description = (data["agentDescription"] as? String) ?? (data["description"] as? String)
                ?? (data["agentDisplayName"] as? String) ?? "Copilot subagent"
            return .started(id: id, toolCallID: data["toolCallId"] as? String, description: description,
                            agentType: (data["agentName"] as? String) ?? (data["agentDisplayName"] as? String))
        case "subagent.completed": return .finished(id: id, status: .completed)
        case "subagent.failed": return .finished(id: id, status: .failed)
        default: return nil
        }
    }
}

// MARK: - Kimi Code

/// Kimi Code answers a failed turn with `end_turn` and no error. Its main agent's
/// `wire.jsonl` records the real outcome as `turn.ended`, which Tab reads from where the
/// file ended when the prompt went out.
enum AcpKimi {
    /// `~/.kimi-code/sessions`, or under `KIMI_CODE_HOME`.
    static func sessionsDirectory(environment: [String: String], home: URL = URL(fileURLWithPath: NSHomeDirectory())) -> URL {
        let root = environment["KIMI_CODE_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".kimi-code")
        return root.appendingPathComponent("sessions", isDirectory: true)
    }

    /// The session's `wire.jsonl`, in whichever workspace folder holds it.
    static func wireFile(session: String, in sessions: URL) -> URL? {
        guard session.range(of: #"^[\w-]+$"#, options: .regularExpression) != nil,
              let workspaces = try? FileManager.default.contentsOfDirectory(atPath: sessions.path) else { return nil }
        return workspaces.sorted().lazy
            .map { sessions.appendingPathComponent($0).appendingPathComponent(session).appendingPathComponent("agents/main/wire.jsonl") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// A prompt's watch on the session's log: where it ended when the prompt went out, or,
    /// for a new session's first prompt, the log Kimi starts for it, read from its start.
    struct Watch {
        var sessions: URL
        var session: String
        var url: URL?
        var offset: UInt64

        init(sessions: URL, session: String) {
            self.sessions = sessions
            self.session = session
            url = AcpKimi.wireFile(session: session, in: sessions)
            offset = AcpKimi.size(url)
        }

        func outcome() -> (ended: Bool, failure: AgentTurnFailure?) {
            guard let file = url ?? AcpKimi.wireFile(session: session, in: sessions) else { return (false, nil) }
            return AcpKimi.outcome(file, from: url == nil ? 0 : offset)
        }
    }

    static func size(_ url: URL?) -> UInt64 {
        guard let url else { return 0 }
        return ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// What the lines appended since `offset` say: whether the turn ended, and how it failed.
    static func outcome(_ url: URL, from offset: UInt64) -> (ended: Bool, failure: AgentTurnFailure?) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return (false, nil) }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.read(upToCount: 8 * 1024 * 1024) else { return (false, nil) }
        return outcome(data)
    }

    /// The last main-agent `turn.ended` in complete lines of `data`.
    static func outcome(_ data: Data) -> (ended: Bool, failure: AgentTurnFailure?) {
        guard let end = data.lastIndex(of: 0x0A) else { return (false, nil) }
        var ended: [String: Any]?
        for line in data[..<end].split(separator: 0x0A) where line.count < 1 << 20 {
            guard let json = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  json["type"] as? String == "turn.ended", json["agentId"] as? String == "main" else { continue }
            ended = json
        }
        guard let ended else { return (false, nil) }
        return (true, failure(ended))
    }

    static func failure(_ ended: [String: Any]) -> AgentTurnFailure? {
        guard ended["reason"] as? String == "failed" else { return nil }
        let error = ended["error"] as? [String: Any]
        let code = error?["code"] as? String
        let message = (error?["message"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Kimi stopped this turn because of an error."
        let kind: AgentTurnFailure.Kind = switch code {
        case "provider.rate_limit": .usageLimit
        case "provider.connection_error": .network
        default: .unknown
        }
        let recovery: AgentTurnFailure.Recovery? = kind == .usageLimit ? .waitForReset : error?["retryable"] as? Bool == true ? .retry : nil
        return AgentTurnFailure(kind: kind, message: String(message.prefix(400)), detail: code, recovery: recovery, code: code)
    }
}

// MARK: - Mistral Vibe

enum AcpMistralVibe {
    /// Vibe's note that it retries a model request.
    static let retryingMethod = "_session/retrying"
    /// Vibe's error code for a spent usage limit.
    static let usageLimitCode = -31001

    /// The activity a retry shows.
    static func retrying(_ params: [String: Any]) -> AgentChatActivity {
        let attempt = (params["attempt"] as? NSNumber)?.intValue
        let maxAttempts = ((params["maxAttempts"] ?? params["max_attempts"]) as? NSNumber)?.intValue
        let delay = ((params["delayMs"] ?? params["delay_ms"]) as? NSNumber).map { $0.doubleValue / 1000 }
        let reason = (params["reason"] as? String) ?? (params["message"] as? String)
        return AgentChatActivity(kind: .retrying, attempt: attempt, resumesAt: delay.map { Date().addingTimeInterval($0) },
                                 message: reason.map { String($0.prefix(256)) } ?? "Retrying the request", maxAttempts: maxAttempts)
    }

    static func usageLimit(_ error: AcpError) -> AgentTurnFailure? {
        guard error.code == usageLimitCode else { return nil }
        return AgentTurnFailure(kind: .usageLimit, message: "Mistral Vibe reached its usage limit.",
                                detail: String(error.message.prefix(1000)), recovery: .waitForReset, code: String(error.code))
    }
}

// MARK: - Question forms

/// An agent's own question form folded into the shape Tab's forms take: each choice with its
/// written answer beside it, and the answer mapped back to the field names the agent reads.
///
/// - Factory Droid: required `question_N` choices with an `other` choice, and `question_N_other`.
/// - OMP: `qN` choices with `qN__other` titled “Other (type your own)”.
/// - OpenCode: `qN` choices or text with an optional `qN_custom`.
struct AcpElicitationFold: Equatable {
    enum Style: String, Sendable { case droid, omp, openCode }

    var style: Style
    /// Question IDs, and for each its written-answer field in the agent's form.
    var companions: [String: String]
    /// Questions that must be answered for the agent to take the form.
    var required: Set<String>

    /// The folded request params, and the fold that maps answers back; nil when the form
    /// isn't the style's shape, so it is shown as sent.
    static func fold(_ params: [String: Any], style: Style) -> (params: [String: Any], fold: AcpElicitationFold)? {
        guard (params["mode"] as? String).map({ $0 == "form" }) ?? true,
              var schema = params["requestedSchema"] as? [String: Any],
              let properties = schema["properties"] as? [String: Any], !properties.isEmpty else { return nil }
        var folded: [String: Any] = [:]
        var companions: [String: String] = [:]
        var required = Set<String>()
        switch style {
        case .droid:
            let listed = Set(schema["required"] as? [String] ?? [])
            for (id, value) in properties where id.range(of: #"^question_[1-9]\d*$"#, options: .regularExpression) != nil {
                guard var field = value as? [String: Any], field["type"] as? String == "string",
                      let choices = field["oneOf"] as? [[String: Any]], choices.contains(where: { $0["const"] as? String == "other" }),
                      (properties["\(id)_other"] as? [String: Any])?["type"] as? String == "string" else { return nil }
                field["oneOf"] = choices.filter { $0["const"] as? String != "other" }
                guard !(field["oneOf"] as? [Any] ?? []).isEmpty else { return nil }
                folded[id] = field
                folded["\(id)__other"] = ["type": "string", "title": "Other"]
                companions[id] = "\(id)_other"
                required.insert(id)
            }
            guard !companions.isEmpty, properties.count == companions.count * 2, listed == Set(companions.keys) else { return nil }
        case .omp:
            for (id, value) in properties where id.range(of: #"^q\d+$"#, options: .regularExpression) != nil {
                guard let field = value as? [String: Any], field["type"] as? String == "string",
                      !(field["oneOf"] as? [Any] ?? []).isEmpty,
                      (properties["\(id)__other"] as? [String: Any])?["type"] as? String == "string" else { return nil }
                folded[id] = field
                folded["\(id)__other"] = ["type": "string", "title": "Other"]
                companions[id] = "\(id)__other"
            }
            guard !companions.isEmpty, properties.count == companions.count * 2 else { return nil }
        case .openCode:
            var choices = 0
            for (id, value) in properties {
                if id.range(of: #"^q\d+$"#, options: .regularExpression) == nil {
                    guard id.hasSuffix("_custom"), properties[String(id.dropLast("_custom".count))] != nil else { return nil }
                    continue
                }
                guard let field = value as? [String: Any], field["type"] as? String == "string" else { return nil }
                if !(field["oneOf"] as? [Any] ?? []).isEmpty { choices += 1 }
                folded[id] = field
                if properties["\(id)_custom"] != nil {
                    folded["\(id)__other"] = ["type": "string", "title": "Other"]
                    companions[id] = "\(id)_custom"
                }
            }
            guard choices > 0 else { return nil }
        }
        schema["properties"] = folded
        schema["required"] = [String]()
        var params = params
        params["requestedSchema"] = schema
        return (params, AcpElicitationFold(style: style, companions: companions, required: required))
    }

    /// The content the agent reads for Tab's `content`; nil to decline, as when a question
    /// the agent needs went unanswered.
    func respond(_ content: [String: Any]) -> [String: Any]? {
        var result: [String: Any] = [:]
        for (key, value) in content {
            if key.hasSuffix("__other"), let question = Optional(String(key.dropLast("__other".count))),
               let companion = companions[question] {
                guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                result[companion] = text
                if style == .droid { result[question] = "other" }
            } else {
                result[key] = value
            }
        }
        for question in required where result[question] == nil { return nil }
        return result
    }
}

// MARK: - Session lists

/// Lists of an agent's sessions, at most 256 a page. An agent may return more in one answer;
/// the rest is kept behind a short-lived cursor of Tab's, so a list that changes between
/// pages neither repeats nor hides a session. The agent's own cursors pass through.
final class AcpSessionPages: @unchecked Sendable {
    static let pageSize = 256
    static let maxContinuations = 16
    static let lifetime: TimeInterval = 10 * 60
    static let prefix = "tab-sessions-"

    struct Page {
        var sessions: [[String: Any]]
        var nextCursor: String?
    }

    struct Expired: LocalizedError {
        var errorDescription: String? { "The session list expired. List sessions again." }
    }

    private struct Continuation {
        var cwd: String
        var sessions: [[String: Any]]
        var agentCursor: String?
        var expires: Date
    }

    private let lock = NSLock()
    private var continuations: [(token: String, entry: Continuation)] = []
    private let now: () -> Date

    init(now: @escaping () -> Date = { Date() }) { self.now = now }

    /// A page of sessions: from a cursor of Tab's when `cursor` is one, else from `fetch`.
    func list(cwd: String, cursor: String?, fetch: (String?) throws -> Page) throws -> Page {
        let date = now()
        let listed: Page
        if let cursor, cursor.hasPrefix(Self.prefix) {
            guard let entry = lock.withLock({ continuations.first { $0.token == cursor }?.entry }),
                  entry.cwd == cwd, entry.expires > date else { throw Expired() }
            listed = Page(sessions: entry.sessions, nextCursor: entry.agentCursor)
        } else {
            listed = try fetch(cursor)
        }
        guard listed.sessions.count > Self.pageSize else { return listed }
        let token = Self.prefix + UUID().uuidString.lowercased()
        let rest = Continuation(cwd: cwd, sessions: Array(listed.sessions.dropFirst(Self.pageSize)),
                                agentCursor: listed.nextCursor, expires: date.addingTimeInterval(Self.lifetime))
        lock.withLock {
            continuations.removeAll { $0.entry.expires <= date }
            continuations.append((token, rest))
            if continuations.count > Self.maxContinuations { continuations.removeFirst(continuations.count - Self.maxContinuations) }
        }
        return Page(sessions: Array(listed.sessions.prefix(Self.pageSize)), nextCursor: token)
    }

    /// Leaves a deleted session out of pages still to come.
    func forget(session id: String) {
        lock.withLock {
            for index in continuations.indices {
                continuations[index].entry.sessions.removeAll { $0["sessionId"] as? String == id }
            }
        }
    }
}

// MARK: - Sign-in

/// The sign-in methods an agent offers in `initialize`, read for what each needs: a terminal
/// of its own, the agent signing in by itself (perhaps opening a link), or a variable.
enum AcpAuthMethod: Equatable {
    /// Runs the agent's command with `args` and `env` in a terminal, interactively.
    case terminal(id: String, name: String, args: [String], env: [String: String])
    /// The agent signs in itself, through `authenticate`, perhaps asking Tab to open a link.
    case agent(id: String, name: String, description: String?)
    /// The agent signs in once the named variables are set.
    case envVar(id: String, name: String, variables: [String], link: URL?)

    var id: String {
        switch self {
        case .terminal(let id, _, _, _), .agent(let id, _, _), .envVar(let id, _, _, _): id
        }
    }

    static func parse(_ methods: [[String: Any]]) -> [AcpAuthMethod] {
        methods.compactMap { method in
            guard let id = method["id"] as? String, !id.isEmpty else { return nil }
            let name = (method["name"] as? String) ?? id
            switch method["type"] as? String {
            case "terminal":
                let env = (method["env"] as? [String: String]) ?? [:]
                return .terminal(id: id, name: name, args: method["args"] as? [String] ?? [], env: env)
            case "env_var":
                let variables = (method["vars"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
                    ?? (method["varName"] as? String).map { [$0] } ?? []
                return .envVar(id: id, name: name, variables: variables, link: AcpRegistry.httpsURL(method["link"]))
            default:
                return .agent(id: id, name: name, description: method["description"] as? String)
            }
        }
    }

    /// What the person can do to sign in, in one sentence, from the methods offered.
    static func hint(_ methods: [AcpAuthMethod], agent: String) -> String? {
        for method in methods {
            if case let .envVar(_, _, variables, link) = method, !variables.isEmpty {
                let names = variables.joined(separator: ", ")
                return "Set \(names) in Settings › Agents for \(agent)" + (link.map { " (\($0.absoluteString))" } ?? "") + "."
            }
        }
        for method in methods {
            if case let .terminal(_, name, args, _) = method {
                return "Sign \(agent) in from a terminal" + (args.isEmpty ? "" : " with \(args.joined(separator: " "))") + " (\(name))."
            }
        }
        return nil
    }

    /// The link a sign-in answer or `auth/login` asks the person to open, if any.
    static func loginURL(_ response: Any?) -> URL? {
        guard let response = response as? [String: Any] else { return nil }
        for key in ["url", "verificationUri", "verificationUrl", "authUrl"] {
            if let url = AcpRegistry.httpsURL(response[key]) { return url }
        }
        return (response["_meta"] as? [String: Any]).flatMap { loginURL($0) }
    }
}

/// The sign-in method that worked for an agent, kept against a SHA-256 of the settings it
/// ran with, so a change of executable, arguments or variables asks again.
struct AcpConfirmedAuthCache {
    let url: URL

    static func binding(executable: String, arguments: [String], environment: [String: String]) -> String {
        let variables = environment.keys.sorted().map { "\($0)=\(environment[$0] ?? "")" }
        return AcpLearnedModelOptions.hash([executable] + ["--"] + arguments + ["--"] + variables)
    }

    func method(binding: String) -> String? {
        guard let data = try? Data(contentsOf: url),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] else { return nil }
        return json[binding]
    }

    func confirm(_ method: String, binding: String) {
        var json = ((try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]) ?? [:]
        json[binding] = method
        if json.count > 64 { json = [binding: method] }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) { try? data.write(to: url, options: .atomic) }
    }

    func forget(binding: String) {
        guard var json = ((try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]) else { return }
        json.removeValue(forKey: binding)
        if let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) { try? data.write(to: url, options: .atomic) }
    }
}
