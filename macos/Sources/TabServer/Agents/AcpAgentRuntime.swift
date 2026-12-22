import Foundation
import os
import TabCore
import TabProtocol

// Agent Client Protocol (https://agentclientprotocol.com): JSON-RPC 2.0, one message a line
// on stdio. Behavioral reference: the provider source's packages/provider-acp
// AcpSessionRuntime.ts (initialize, authenticate, session/new|load|resume, set_mode only
// without a mode option, set_config_option, set_model, prompt, cancel) and adapter.ts
// (request_permission outcomes), checked against Gemini CLI 0.70.0 and OpenCode 2.3.2.

/// What an ACP agent lets a session choose: a model, a reasoning level and a mode, as
/// `configOptions` (newer agents) or `models` and `modes` (older ones, such as Gemini CLI).
struct AcpSessionOptions: Equatable {
    struct Choice: Equatable {
        var id: String
        var name: String
        var description: String?
    }

    struct Option: Equatable {
        var id: String
        var category: String?
        var current: String?
        var choices: [Choice]
        /// `select`, or `boolean`, whose current value is `true` or `false` and has no choices.
        var type = "select"
        var name: String?
    }

    var configOptions: [Option] = []
    var models: [Choice] = []
    var currentModel: String?
    var modes: [Choice] = []
    var currentMode: String?

    init() {}

    init(_ response: [String: Any]) {
        update(response)
    }

    mutating func update(_ response: [String: Any]) {
        if let options = response["configOptions"] as? [[String: Any]] { configOptions = options.compactMap(Self.option) }
        if let models = response["models"] as? [String: Any] {
            self.models = (models["availableModels"] as? [[String: Any]] ?? []).compactMap {
                guard let id = $0["modelId"] as? String, !id.isEmpty else { return nil }
                return Choice(id: id, name: ($0["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id,
                              description: $0["description"] as? String)
            }
            currentModel = models["currentModelId"] as? String ?? currentModel
        }
        if let modes = response["modes"] as? [String: Any] {
            self.modes = (modes["availableModes"] as? [[String: Any]] ?? []).compactMap {
                guard let id = $0["id"] as? String, !id.isEmpty else { return nil }
                return Choice(id: id, name: $0["name"] as? String ?? id, description: $0["description"] as? String)
            }
            currentMode = modes["currentModeId"] as? String ?? currentMode
        }
    }

    private static func option(_ row: [String: Any]) -> Option? {
        // v2 names an option by `configId`.
        guard let id = (row["id"] ?? row["configId"]) as? String, !id.isEmpty else { return nil }
        let type = row["type"] as? String ?? "select"
        if type == "boolean" {
            let current = (row["currentValue"] as? Bool).map { $0 ? "true" : "false" }
            return Option(id: id, category: row["category"] as? String, current: current, choices: [], type: type,
                          name: row["name"] as? String)
        }
        guard type == "select" else { return nil }
        var choices: [Choice] = []
        for entry in row["options"] as? [[String: Any]] ?? [] {
            if let value = entry["value"] as? String {
                choices.append(Choice(id: value, name: entry["name"] as? String ?? value, description: entry["description"] as? String))
            } else if let group = entry["options"] as? [[String: Any]] {
                // A grouped select lists its choices under each group.
                for nested in group {
                    guard let value = nested["value"] as? String else { continue }
                    choices.append(Choice(id: value, name: nested["name"] as? String ?? value, description: nested["description"] as? String))
                }
            }
        }
        return Option(id: id, category: row["category"] as? String, current: row["currentValue"] as? String, choices: choices,
                      name: row["name"] as? String)
    }

    /// The option of `category`, or with that ID. The reasoning level is `thought_level`, or
    /// a select under `thinking`, as Mistral Vibe sends it.
    func option(_ category: String) -> Option? {
        let selects = configOptions.filter { $0.type == "select" }
        if category == "thought_level",
           let thinking = selects.first(where: { $0.category == "thought_level" }) ?? selects.first(where: { $0.category == "thinking" }) {
            return thinking
        }
        return selects.first { $0.category == category } ?? selects.first { $0.id == category }
    }

    /// The agent's on-or-off options, such as a v2 agent's boolean config options.
    var booleanOptions: [Option] { configOptions.filter { $0.type == "boolean" } }

    /// The models to offer, as the option or the model list has them.
    var modelChoices: [Choice] { option("model")?.choices ?? models }
    var model: String? { option("model")?.current ?? currentModel }
    var modeChoices: [Choice] { option("mode")?.choices ?? modes }
    var mode: String? { option("mode")?.current ?? currentMode }
    var effortChoices: [Choice] { effortOption?.choices ?? [] }
    /// The reasoning option: the `thought_level` category, or Kiro's `effortLevel`.
    var effortOption: Option? { option("thought_level") ?? configOptions.first { $0.id == KiroAcp.effortConfigID } }

    /// The agent's plan mode, when it has one: `plan` or `architect`, also as the end of a
    /// URL-shaped ID such as Copilot's `https://agentclientprotocol.com/protocol/session-modes#plan`.
    var planMode: String? {
        modeChoices.first { Self.isPlanMode($0.id) }?.id
            ?? modeChoices.first { $0.id.lowercased().contains("plan") || $0.name.lowercased().contains("plan") }?.id
    }

    static func isPlanMode(_ id: String) -> Bool {
        let name = id.split(whereSeparator: { $0 == "#" || $0 == "/" }).last.map { $0.lowercased() } ?? ""
        return name == "plan" || name == "architect"
    }

    /// The mode that approves every tool itself, such as Gemini's `yolo`.
    var fullAccessMode: String? {
        let names = ["yolo", "bypasspermissions", "full-access", "fullaccess", "full_access", "autopilot", "dangerously"]
        return modeChoices.first { choice in names.contains { choice.id.lowercased().contains($0) || choice.name.lowercased().contains($0) } }?.id
    }

    /// The agent's native auto-review mode (such as Antigravity's `auto`), which approves
    /// routine steps itself and escalates only when it needs the user.
    var autoMode: String? {
        modeChoices.first { $0.id.lowercased() == "auto" }?.id
    }

    /// The reasoning levels a model ID may end in, as Antigravity's `gemini-4-neon-xhigh`.
    static let levelSuffixes = ["minimal", "low", "medium", "high", "xhigh", "max"]

    /// A model ID as the agent lists it, with the reasoning level it names: `gemini-4-neon-xhigh`,
    /// as `agy models` prints it, is the listed `gemini-4-neon` at `xhigh` when the full ID isn't
    /// listed itself. Other IDs are as given, with no level.
    func split(_ id: String) -> (model: String, level: String?) {
        let listed = Set(modelChoices.map(\.id))
        guard !listed.contains(id), let dash = id.lastIndex(of: "-") else { return (id, nil) }
        let family = String(id[..<dash]), level = String(id[id.index(after: dash)...])
        guard listed.contains(family), Self.levelSuffixes.contains(level) else { return (id, nil) }
        return (family, level)
    }

    /// The descriptors the model menu lists, each with the reasoning levels the agent offers.
    /// The reasoning option lists only the current model's levels; where the model list also
    /// names each family's variants, such as Antigravity's `gemini-4-neon-xhigh`, those say
    /// which levels each family has.
    func descriptors() -> [AgentModelDescriptor] {
        let levels: [AgentReasoningEffort] = [.init(rawValue: "minimal"), .low, .medium, .high, .xhigh, .max]
        let efforts = effortChoices.map(\.id).filter { $0 != "default" && $0 != "auto" }
            .map(AgentReasoningEffort.init(rawValue:)).filter { (try? $0.validate()) != nil }
        let defaultEffort = effortOption?.current.flatMap { $0 == "default" ? nil : AgentReasoningEffort(rawValue: $0) }
        let variants = option("model") == nil ? [] : models.map(\.id)
        var seen = Set<String>()
        return modelChoices.compactMap { choice in
            guard seen.insert(choice.id).inserted else { return nil }
            let named = levels.filter { variants.contains(choice.id + "-" + $0.rawValue) }
            // The reasoning option is the current model's; a model listed without variants of its
            // own, such as Antigravity's orchestrator, has no levels to choose from.
            let efforts = !named.isEmpty ? named : variants.isEmpty || choice.id == model ? efforts : []
            let descriptor = AgentModelDescriptor(id: choice.id, title: choice.name, reasoningEfforts: efforts,
                                                  defaultReasoningEffort: defaultEffort, isDefault: choice.id == model)
            return (try? AgentModelCatalogReply(models: [descriptor]).validate()) == nil ? nil : descriptor
        }
    }
}

/// A conversation with an agent that speaks the Agent Client Protocol, such as Gemini CLI.
/// All protocol state is confined to `queue`; process readers never call client code directly.
internal final class AcpAgentRuntime: AgentSessionRuntime, @unchecked Sendable {
    private let queue = DispatchQueue(label: "tab.acp-runtime")
    private let provider: AgentChatProvider
    private let directory: String
    private var resumeSession: String?
    private let onEvent: @Sendable (AgentRuntimeEvent) -> Void
    private let launchOverride: AgentProcess.Launch?
    private let requestTimeout: TimeInterval
    private var launch = AgentLaunch()
    private var process: AgentProcess?
    private var processGeneration = UUID()
    private var closed = false
    private var failed = false
    private var sequence = 0
    private var pending: [String: (Result<Any, Error>) -> Void] = [:]

    private var initialized: [String: Any]? {
        didSet {
            let capabilities = initialized?["agentCapabilities"] as? [String: Any] ?? [:]
            let sessions = capabilities["sessionCapabilities"] as? [String: Any] ?? [:]
            let resumes = capabilities["loadSession"] as? Bool == true || Self.advertises(sessions["resume"])
            resumable.withLock { $0 = resumes }
        }
    }

    /// The protocol versions Tab speaks: it offers 2 and takes 1 back; see `AcpWire`.
    static let protocolVersions = 1...AcpWire.offeredVersion

    /// What Tab tells an agent it handles in `initialize`: form and link elicitations, live
    /// notices, compaction entities and identified plans; reading files in the conversation's
    /// folder, writing them unless `writes` is off, and running commands as its policy allows.
    /// Kiro also hears that Tab opts in to its hooks; see `KiroAcp.clientCapabilitiesMeta`.
    static func clientCapabilities(provider: AgentChatProvider = .acp, writes: Bool = true,
                                   meta: [String: Any]? = nil) -> [String: Any] {
        var capabilities: [String: Any] = [
            "fs": ["readTextFile": true, "writeTextFile": writes],
            "terminal": true,
            "elicitation": ["form": [String: Any](), "url": [String: Any]()],
            "session": ["notices": [String: Any](), "compaction": [String: Any]()],
            "plan": [String: Any](),
        ]
        if provider == .kiro { capabilities["_meta"] = KiroAcp.clientCapabilitiesMeta }
        // Agents with habits of their own, such as Copilot and Devin, opt in to more.
        if let meta { capabilities["_meta"] = (capabilities["_meta"] as? [String: Any] ?? [:]).merging(meta) { _, new in new } }
        return capabilities
    }

    /// What every `initialize` sends an agent, a conversation's and a model discovery's
    /// alike: the protocol version, the client capabilities and who it is, in both
    /// generations' fields at once, so one handshake reaches a v1 or a v2 agent.
    static func initializeParams(provider: AgentChatProvider = .acp, writes: Bool = true, meta: [String: Any]? = nil) -> [String: Any] {
        let info: [String: Any] = ["name": "tab", "title": "Tab", "version": Release.version]
        return ["protocolVersion": AcpWire.offeredVersion,
                "clientCapabilities": clientCapabilities(provider: provider, writes: writes, meta: meta),
                "clientInfo": info, "info": info,
                "capabilities": ["elicitation": ["form": [String: Any](), "url": [String: Any]()]]]
    }

    /// Whether an agent advertises a capability: an object, as the protocol sends, or `true`.
    /// Omitted and `null` both mean it doesn't.
    static func advertises(_ value: Any?) -> Bool {
        value is [String: Any] || (value as? Bool) == true
    }
    /// Whether the initialized agent loads or resumes sessions, read without its queue.
    private let resumable = OSAllocatedUnfairLock(initialState: false)
    private var sessionID: String?
    private var options = AcpSessionOptions()
    /// The selection the session started with, which an empty choice returns to.
    private var initialModel: String?
    private var initialEffort: String?
    private var initialMode: String?
    /// The first prompt of a new session carries Tab's instructions.
    private var sentInstructions = false
    private var starting: [(Result<Void, Error>) -> Void]?

    private var busy = false
    /// Whether the prompt under way runs in the agent's own unprompted mode.
    private var promptAsksNothing = false
    /// Incremented on every `session/prompt` so a superseded prompt's reply doesn't close a steered turn.
    private var promptGeneration = 0
    /// For Antigravity: the highest step index in its session log before the current prompt,
    /// and before the turn's first prompt, kept across steers, to read how the turn really ended.
    private var antigravityStepBeforePrompt: Int?
    private var antigravityTurnStart: Int?
    /// The turn already carried on once past a passing error with a prompt of Tab's.
    private var resumedPastError = false
    /// Antigravity's app data root, where its step logs and brain are, as its process was started.
    private var antigravityAppData = AntigravityAppData.root(arguments: [], environment: [:])
    /// Test seam: the app data root to read in place of the one `agy` would write to.
    var antigravityAppDataOverride: URL?
    private var antigravityConversationsDirectory: URL { AntigravityAppData.conversations(antigravityAppData) }
    /// The turn's prompt has answered, but work it started goes on, such as a command the agent
    /// waits on or a scheduled wake, and the agent will reply by itself. Also set for a turn the
    /// agent began on its own. Such a turn ends after a quiet spell.
    private var promptSettled = false
    private var lastProgress = Date()
    private var holdGeneration = 0
    /// How long a held turn waits after the agent's last update before it ends: briefly once
    /// nothing runs, and at most half an hour for a command that never reports back, as the
    /// provider source bounds it.
    var quietAfterWork: TimeInterval = 10
    var quietWhileWorking: TimeInterval = 30 * 60
    var quietWhileReplying: TimeInterval = 2 * 60
    private var interruptRequested = false
    /// When the user last stopped a turn. Updates that trail a stopped prompt's answer are
    /// what it left behind, not new work, for `cancelGrace`.
    private var cancelledAt: Date?
    var cancelGrace: TimeInterval = 3
    /// Counts sends, so a send the user stopped while the session opened doesn't prompt once it opens.
    private var sendAttempt = 0
    /// The send waiting for its session to open and its prompt to go out.
    private var opening: CheckedContinuation<Void, Error>?
    /// When the agent last said anything: a response, a request or an update, in system
    /// uptime, which stands still while the Mac sleeps, as the watch's own timers do: a long
    /// sleep isn't silence, and a turn the Mac slept through isn't taken for stuck on wake.
    private var lastHeard = AcpAgentRuntime.uptime
    private static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var watchGeneration = 0
    /// How long a prompt may go without a word from the agent before the conversation says
    /// so, and before Tab takes it for stuck and stops it: while nothing runs, and while
    /// a tool the agent reported runs. A question waiting on the user pauses the count, and
    /// any word from the agent restarts it, so a long turn that keeps working is never cut short.
    var stallLimits = AgentStallLimits()
    /// The silence the stall notice was last shown for, by when it began, so it shows once per silence.
    private var noticedSilence: TimeInterval?
    private var planMode = false
    private var accessMode: AgentAccessMode = .standard
    private var noticedModel = false
    /// Whether an `authenticate` request is waiting, so an exit then is a failed sign-in.
    private var signingIn = false
    private lazy var updates = AcpSessionUpdates(onEvent: onEvent)

    // Kiro's own session state; see `KiroAcp`.
    private var kiroCloudConfig = KiroCloudConfigFilter()
    private var kiroSteeringNotes = KiroSteeringNoteFilter()
    private let kiroSubagents = KiroSubagents()
    /// The `autopilot` value written to this session, so a change of access writes it again.
    private var kiroAutopilot: String?
    /// Kiro showed it started the latest prompt, so a cancel now is honored.
    private var kiroPromptStarted = true
    /// A stop waits for Kiro to start its prompt before it sends `session/cancel`.
    private var kiroCancelPending = false
    /// How long that stop waits at most; tests shorten it.
    var kiroCancelHold = KiroAcp.cancelHoldBound
    /// How long the effort write waits for Kiro to advertise the written model; tests shorten it.
    var kiroModelAdvertBound = KiroAcp.modelAdvertBound
    /// The model the effort write waits on Kiro to advertise, and what then goes on.
    private var kiroAdvert: (model: String?, done: () -> Void)?
    private var kiroAdvertGeneration = 0
    /// Steers Kiro queued that it hasn't given the model yet.
    private var kiroSteers: Set<String> = []

    // A custom ACP agent's own habits; see `AcpQuirks`, `FxAcp` and `AcpMcpBridge`.
    private(set) var quirks = AcpQuirks()
    /// The agent is Vercel's fx.
    private(set) var runsFx = false
    /// fx enforces its saved mode until one is written, so the first write after a session opens goes out.
    private var fxModeFirstWrite = false
    /// Subagents the agent reports through its tool calls or events.
    private let acpSubagents = AcpSubagentTracker()
    /// MCP servers Tab carries over ACP for this process.
    private var mcpBridge: AcpMcpBridge?
    /// For Kimi Code: its session log and where it ended when the prompt went out.
    private var kimiWire: AcpKimi.Watch?
    /// How many times, 50 ms apart, Tab reads Kimi's log for the turn's outcome; tests shorten it.
    var kimiOutcomeAttempts = 40
    /// How long a turn whose agent goes on after its prompt answers waits for quiet.
    var quietAfterSettle: TimeInterval = 1.5
    /// Per-model options learned from live sessions.
    private var learnedOptions: AcpLearnedModelOptionsStore?
    /// Pages of `session/list`.
    private let sessionPages = AcpSessionPages()
    /// Mistral Vibe said it retries, so its next word clears the wait.
    private var vibeRetrying = false

    /// One allowed command or edit the agent may then carry out through Tab: the command, or
    /// the files, it named (none when it named nothing, which then allows one), in one turn.
    struct ClientApproval: Equatable {
        var turn: String?
        var command: String?
        var paths: [String] = []
    }
    private struct Permission {
        var wireID: Any
        var toolKind: String?
        var row: AgentChatItem
        var request: AgentApprovalRequest
        /// Whether it edits a protected path, which only the person may allow.
        var protectedEdit = false
        /// The shell command it runs, for a command, which Tab's own grants may cover.
        var command: String?
        /// What its “always allow”, offered while the host has a policy, has Tab keep in
        /// place of the agent; see `heldGrant(for:options:policy:)`.
        var heldGrant: AgentApprovalGrant?
        /// The files an edit names, resolved inside the conversation's folder.
        var paths: [String] = []
    }
    private struct Elicitation {
        var wireID: Any
        var row: AgentChatItem
        var presentation: AgentProviderRequests.Presented
        /// The method that asked, which decides the shape of the answer.
        var method = "elicitation/create"
        /// For an Antigravity question sent as a permission request: its options by the value
        /// each answer carries, answered as a selected option.
        var permissionOptions: [String: String]?
        /// An agent's own form folded into Tab's, whose answers map back; see `AcpElicitationFold`.
        var fold: AcpElicitationFold?

        /// The answer that dismisses it.
        var cancelResult: [String: Any] {
            permissionOptions != nil ? ["outcome": ["outcome": "cancelled"]]
                : AcpWire.elicitationResult(method: method, ["action": "cancel"])
        }
    }
    private var permissions: [String: Permission] = [:]
    /// The protocol generation the agent answered `initialize` in.
    private(set) var generation = AcpWire.Generation.v1
    /// Mode, option and command updates that came before the session started, by the session
    /// each names, applied once it has.
    private var startupUpdates: [(session: String?, update: [String: Any])] = []
    /// A `session/load` still out, while the agent replays its history.
    private struct LoadGate {
        var requestID: String
        var lastActivity: TimeInterval?
        var ready: () -> Void
    }
    private var loadGate: LoadGate?
    /// How long a replay may go quiet before a load that hasn't answered counts as done.
    var sessionLoadReplayIdle: TimeInterval = 2
    /// The prompt a v2 agent took, which ends with its `state_update` to `idle`.
    private var awaitingIdle: Int?
    /// Commands the agent runs through Tab, and the files it reads and writes, for this process.
    private var terminals: AcpClientTerminals?
    /// Folders of the files attached to prompts, which the agent may read.
    private var attachmentRoots: Set<String> = []
    /// Commands the person or Tab allowed this turn, each of which lets the agent start that
    /// command once in Tab's terminals; see `allowsClientCommand(_:)`.
    private var executeApprovals: [ClientApproval] = []
    /// Edits the person or Tab allowed this turn, which let the agent write those files through
    /// Tab short of Full access; see `allowsClientWrite(_:)`.
    private var editApprovals: [ClientApproval] = []
    /// Antigravity's reads Tab served for its subagents, which it never closes itself.
    private var readRepair = AntigravityReadRepair()
    /// Command grants Tab keeps in place of the agent's “always allow”.
    private var approvalGrants: [AgentApprovalGrant] = []
    private var elicitations: [String: Elicitation] = [:]
    private var settledRequests: Set<String> = []

    private var name: String { (launch.provider ?? .builtIn(provider)).title }

    init(provider: AgentChatProvider, directory: String, resumeSession: String?,
         onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.provider = provider
        self.directory = directory
        self.resumeSession = resumeSession
        self.onEvent = onEvent
        launchOverride = nil
        requestTimeout = 60
    }

    /// Test seam: a local fake agent, never a real provider or account.
    init(provider: AgentChatProvider, directory: String, resumeSession: String?, launch: AgentProcess.Launch,
         requestTimeout: TimeInterval = 30, onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.provider = provider
        self.directory = directory
        self.resumeSession = resumeSession
        self.onEvent = onEvent
        launchOverride = launch
        self.requestTimeout = requestTimeout
    }

    func prepare(_ launch: AgentLaunch) {
        queue.sync {
            self.launch = launch
            if let limits = launch.stallLimits { self.stallLimits = limits }
        }
    }

    // MARK: Sending

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {
        try await send(text: text, model: model, reasoningEffort: reasoningEffort, attachments: [])
    }

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?,
              attachments: [StagedAgentAttachment]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.closed, !self.failed else {
                    continuation.resume(throwing: AgentRuntimeError("Agent is closed or failed; open a new agent pane to resume."))
                    return
                }
                guard !self.busy else {
                    continuation.resume(throwing: AgentRuntimeError("Wait for the current turn or interrupt it first."))
                    return
                }
                self.busy = true
                self.interruptRequested = false
                self.cancelledAt = nil
                self.sendAttempt += 1
                // Children that finished have been seen once the user writes again.
                if self.children.clearFinished() { self.onEvent(.subagents(self.children.subagents())) }
                if self.kiroSubagents.clearFinished() { self.onEvent(.subagents(self.kiroSubagents.subagents())) }
                if self.acpSubagents.clearFinished() { self.onEvent(.subagents(self.acpSubagents.subagents())) }
                let attempt = self.sendAttempt
                self.opening = continuation
                self.onEvent(.status(.working))
                // Each step goes on only while this send still owns the turn: a stop while
                // the session opens ends the turn at once, and the session opens unprompted.
                let take = { () -> CheckedContinuation<Void, Error>? in
                    guard attempt == self.sendAttempt, let continuation = self.opening else { return nil }
                    self.opening = nil
                    return continuation
                }
                self.ensureSession { result in
                    guard attempt == self.sendAttempt, self.opening != nil else { return }
                    do {
                        try result.get()
                        if self.provider == .kiro, attachments.isEmpty, AgentSlashCommand(text: text)?.name == "compact",
                           KiroAcp.compacts(self.initialized) {
                            // Kiro answers a `/compact` prompt as chat; its own request compacts.
                            guard let continuation = take() else { return }
                            self.compactKiro()
                            continuation.resume()
                            return
                        }
                        let select = self.provider == .kiro ? self.selectKiro : self.runsFx ? self.selectFx : self.select
                        select(model, reasoningEffort) { result in
                            self.waitForMCPServers(attempt: attempt) {
                                guard let continuation = take() else { return }
                                do {
                                    try result.get()
                                    try self.prompt(text: text, attachments: attachments)
                                    continuation.resume()
                                } catch {
                                    self.fail(error.localizedDescription)
                                    continuation.resume(throwing: error)
                                }
                            }
                        }
                    } catch {
                        guard let continuation = take() else { return }
                        self.fail(error)
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    private func prompt(text: String, attachments: [StagedAgentAttachment], beginTurn: Bool = true, steering: Bool = false,
                        meta: [String: Any]? = nil) throws {
        guard sessionID != nil else { throw AgentRuntimeError("\(name) has no session.") }
        let capabilities = (initialized?["agentCapabilities"] as? [String: Any])?["promptCapabilities"] as? [String: Any]
        let images = capabilities?["image"] as? Bool == true
        let audio = capabilities?["audio"] as? Bool == true
        let embedded = capabilities?["embeddedContext"] as? Bool == true
        var content: [[String: Any]] = []
        var paths: [StagedAgentAttachment] = []
        for staged in attachments {
            if staged.url.isFileURL {
                if attachmentRoots.count >= 64 { attachmentRoots.removeAll() }
                attachmentRoots.insert(staged.url.deletingLastPathComponent().path)
            }
            let data = staged.attachment.data
            // A picture is sent as what its bytes are, whatever its name says.
            let mime = AcpAttachmentContent.imageType(data) ?? staged.attachment.mimeType.lowercased()
            if images, AgentAttachments.imageTypes.contains(mime) {
                content.append(["type": "image", "mimeType": mime, "data": data.base64EncodedString()])
            } else if audio, AgentAttachments.audioTypes.contains(mime), data.count <= AgentAttachments.maxAudioBytes {
                content.append(["type": "audio", "mimeType": mime, "data": data.base64EncodedString()])
            } else if provider == .antigravity, mime == "application/pdf", staged.url.isFileURL {
                // Antigravity reads a PDF it is linked to, which it can't take as text.
                content.append(["type": "resource_link", "uri": staged.url.absoluteString, "name": staged.url.lastPathComponent,
                                "mimeType": mime, "size": data.count])
            } else if embedded, mime.hasPrefix("text/") || mime == "application/json",
                      let text = AcpAttachmentContent.text(data) {
                content.append(["type": "resource", "resource": ["uri": staged.url.absoluteString, "mimeType": mime, "text": text]])
            } else {
                // Files the agent can't take as content go as paths it reads itself.
                paths.append(staged)
            }
        }
        var blocks: [[String: Any]] = []
        // ACP has no system prompt, so a new session's first prompt carries Tab's instructions.
        if !sentInstructions, resumeSession == nil, let instructions = launch.instructions {
            blocks.append(["type": "text", "text": "<system-reminder>\n\(instructions)\n</system-reminder>"])
        }
        sentInstructions = true
        blocks.append(["type": "text", "text": AgentAttachments.prompt(text: text, attachments: paths)])
        blocks += content
        if beginTurn { promptRetries = 0 }
        lastPrompt = blocks
        try send(prompt: blocks, beginTurn: beginTurn, steering: steering, meta: meta)
    }

    /// Sends `blocks` as the session's next prompt, which ends the turn when it answers.
    private func send(prompt blocks: [[String: Any]], beginTurn: Bool, steering: Bool = false, meta: [String: Any]? = nil) throws {
        guard let sessionID else { throw AgentRuntimeError("\(name) has no session.") }
        if quirks.flavor == .kimi, !steering {
            // Kimi's log says how the turn really ended, after where it ends now.
            let config = launch.provider ?? .builtIn(provider)
            let sessions = AcpKimi.sessionsDirectory(environment: AgentProviderLaunch.environment(config, base: ProcessInfo.processInfo.environment))
            kimiWire = AcpKimi.Watch(sessions: sessions, session: sessionID)
        }
        promptProgressed = false
        kiroPromptStarted = false
        if beginTurn { updates.beginTurn() }
        if provider == .antigravity {
            antigravityStepBeforePrompt = AntigravityTurnOutcome.lastStepIndex(
                sessionID: sessionID, in: antigravityConversationsDirectory)
            if beginTurn || antigravityTurnStart == nil {
                antigravityTurnStart = antigravityStepBeforePrompt
                resumedPastError = false
            }
        }
        promptGeneration += 1
        let generation = promptGeneration
        // A v2 agent takes the prompt at once and says the turn ended with `state_update`.
        let asynchronous = self.generation == .v2
        if asynchronous { awaitingIdle = generation }
        var params: [String: Any] = ["sessionId": sessionID, "prompt": blocks]
        if let meta { params["_meta"] = meta }
        let requestID = try request("session/prompt", params: params, timeout: nil) { [weak self] result in
            guard let self else { return }
            if asynchronous, case .success = result { return }
            if asynchronous, self.awaitingIdle == generation { self.awaitingIdle = nil }
            self.finishTurn(result, generation: generation)
        }
        // A steer adds to a prompt already out: it isn't a word from the agent, so the
        // silence the turn had kept counting toward the stall limits.
        if !steering { lastHeard = Self.uptime }
        watch(prompt: requestID, generation: generation)
    }

    // MARK: Antigravity's subagents

    /// The subagents and swarm workers the session started, which work on after the call
    /// that started them returned, followed in Antigravity's records while they work.
    private var children = AntigravityChildren()
    private var childrenSession: String?
    private var childPollGeneration = 0
    private var childPolling = false
    /// How often the records are read while children work; tests shorten it.
    var childPollInterval: TimeInterval = 2

    /// Whether the turn waits on children: one works, or a launch waits to find its child.
    private var childrenHoldTurn: Bool { provider == .antigravity && children.needsPolling() }

    private func startChildPolling() {
        guard !childPolling else { return }
        childPolling = true
        childPollGeneration += 1
        scheduleChildPoll(childPollGeneration)
    }

    /// Reads the records on the runtime's queue, only while children work.
    private func scheduleChildPoll(_ generation: Int) {
        queue.asyncAfter(deadline: .now() + childPollInterval) { [weak self] in
            guard let self, generation == self.childPollGeneration, !self.closed, !self.failed else { return }
            self.pollChildren()
            if self.children.needsPolling() { self.scheduleChildPoll(generation) } else { self.childPolling = false }
        }
    }

    /// Publishes what the records say of the children; their progress keeps a held turn open.
    private func pollChildren() {
        guard let sessionID, sessionID == childrenSession else { return }
        let held = childrenHoldTurn
        let (listChanged, steps) = children.refresh(root: antigravityAppData, session: sessionID)
        if listChanged { onEvent(.subagents(children.subagents())) }
        for id in steps {
            if let items = children.items(toolUseID: id) { onEvent(.subagentSteps(toolUseID: id, items: items)) }
        }
        if busy, promptSettled, !steps.isEmpty || held != childrenHoldTurn { touchHold() }
    }

    /// Leaves the session's children behind, as when the session itself is left.
    private func resetChildren() {
        if !children.isEmpty { onEvent(.subagents([])) }
        children = AntigravityChildren()
        childrenSession = nil
        childPollGeneration += 1
        childPolling = false
    }

    /// Follows the children an earlier run of a resumed session started that still work.
    private func adoptDetachedChildren(session id: String) {
        guard provider == .antigravity else { return }
        if childrenSession != id {
            children = AntigravityChildren()
            childrenSession = id
        }
        guard children.adoptDetached(root: antigravityAppData, session: id) else { return }
        pollChildren()
        onEvent(.subagents(children.subagents()))
        startChildPolling()
    }

    /// Notes a tool call that may start children.
    private func noteChildLaunch(_ update: [String: Any]) {
        guard provider == .antigravity, let callID = update["toolCallId"] as? String, let sessionID else { return }
        if childrenSession != sessionID {
            children = AntigravityChildren()
            childrenSession = sessionID
        }
        if children.note(update, itemID: updates.itemID(forToolCall: callID)) { startChildPolling() }
    }

    /// Whether the session will reply to what its children sent before it says anything.
    private var childReplyPending: Bool {
        guard provider == .antigravity, !children.isEmpty, let sessionID else { return false }
        return children.rootReplyPending(root: antigravityAppData, session: sessionID)
    }

    // MARK: MCP servers starting

    /// The MCP servers Antigravity's config turns on, which the process's first prompt waits for.
    private var mcpServers: [String] = []
    /// The log `agy` was told to write, which names its language server's port; removed when it exits.
    private var mcpLogFile: URL?
    private var checkedMCP = true
    /// Test seams: Antigravity's Gemini folder, its log, and how the server states are asked for.
    var antigravityGeminiDirectoryOverride: URL?
    var antigravityLogFileOverride: URL?
    var mcpStates: @Sendable (Int, @escaping @Sendable (Data?) -> Void) -> Void = { port, done in
        AntigravityMCPStartup.session.dataTask(with: AntigravityMCPStartup.statesRequest(port: port)) { data, response, _ in
            done((response as? HTTPURLResponse)?.statusCode == 200 ? data : nil)
        }.resume()
    }

    /// Waits, before the process's first prompt, until the MCP servers Antigravity starts
    /// in the background have settled, for at most `AntigravityMCPStartup.limit`; at once
    /// when there are none, when it can't tell, or when the send is stopped.
    private func waitForMCPServers(attempt: Int, _ completion: @escaping () -> Void) {
        guard !checkedMCP, let log = mcpLogFile else { return completion() }
        checkedMCP = true
        guard let data = try? FileHandle(forReadingFrom: log).read(upToCount: 1024 * 1024),
              let port = AntigravityMCPStartup.port(log: String(decoding: data, as: UTF8.self)) else { return completion() }
        pollMCPServers(port: port, until: Self.uptime + AntigravityMCPStartup.limit, attempt: attempt, completion)
    }

    private func pollMCPServers(port: Int, until deadline: TimeInterval, attempt: Int, _ completion: @escaping () -> Void) {
        let names = mcpServers
        mcpStates(port) { [weak self] body in
            self?.queue.async {
                guard let self else { return }
                let waiting = body.flatMap { AntigravityMCPStartup.settled(names, states: $0) } == false
                guard waiting, attempt == self.sendAttempt, self.opening != nil, !self.closed, !self.failed,
                      Self.uptime + AntigravityMCPStartup.interval < deadline else { return completion() }
                self.queue.asyncAfter(deadline: .now() + AntigravityMCPStartup.interval) {
                    guard attempt == self.sendAttempt, self.opening != nil, !self.closed, !self.failed else { return completion() }
                    self.pollMCPServers(port: port, until: deadline, attempt: attempt, completion)
                }
            }
        }
    }

    // MARK: Stalls

    /// Checks, once the agent could have gone quiet too long, that the prompt still hears from
    /// it: past the notice limit the conversation says so, once per silence, and past the stop
    /// limit, when there is one, the agent is stopped.
    private func watch(prompt requestID: String, generation: Int) {
        watchGeneration += 1
        let watch = watchGeneration
        let wait = max(0.01, nextStallCheck(silent: Self.uptime - lastHeard))
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.watchGeneration == watch, generation == self.promptGeneration,
                  self.busy, !self.promptSettled, !self.closed, !self.failed,
                  self.pending[requestID] != nil || self.awaitingIdle == generation else { return }
            // A question for the user waits on the user, not the agent.
            if !self.permissions.isEmpty || !self.elicitations.isEmpty { self.lastHeard = Self.uptime }
            let silent = Self.uptime - self.lastHeard
            let (notice, stop) = self.stallLimit
            if self.provider == .antigravity, silent >= self.antigravitySilenceCheck, self.checkedSilence != self.lastHeard {
                self.checkedSilence = self.lastHeard
                if self.settleSilentPrompt(requestID) { return }
            }
            if let stop, silent >= stop { return self.stalled(prompt: requestID, after: stop) }
            if silent >= notice, self.noticedSilence != self.lastHeard {
                self.noticedSilence = self.lastHeard
                self.onEvent(.item(AgentChatItem(kind: .notice, text: Self.silenceNotice(name: self.name, after: notice))))
            }
            self.watch(prompt: requestID, generation: generation)
        }
    }

    /// How long the agent may be quiet now before the notice, and before it is stopped:
    /// longer while a tool it reported, or a host tool, runs.
    private var stallLimit: (notice: TimeInterval, stop: TimeInterval?) {
        updates.runsTools
            ? (stallLimits.noticeAfterWhileToolsRun, stallLimits.stopAfterWhileToolsRun)
            : (stallLimits.noticeAfter, stallLimits.stopAfter)
    }

    /// How long after `silent` seconds of silence the watch should look again: at the next
    /// limit this silence hasn't reached, or a notice's length later when it reached them all.
    private func nextStallCheck(silent: TimeInterval) -> TimeInterval {
        let (notice, stop) = stallLimit
        let check = provider == .antigravity ? antigravitySilenceCheck : nil
        let ahead = [notice, stop, check].compactMap { $0 }.filter { $0 > silent }.min()
        return (ahead ?? silent + notice) - silent
    }

    /// How long Antigravity may be silent on a prompt before Tab reads its session log for how
    /// the prompt ended: `agy` can finish its reply, or fail, and never answer `session/prompt`.
    var antigravitySilenceCheck: TimeInterval = 15 * 60
    /// The silence the session log was last read for, by when it began, so it's read once per silence.
    private var checkedSilence: TimeInterval?

    /// Ends a prompt Antigravity went silent on when its session log says how it ended: its
    /// reply finished, and the turn completes, or an error stopped it, and the turn fails.
    /// The prompt is cancelled so the agent lets go of it. Says whether it ended.
    private func settleSilentPrompt(_ requestID: String) -> Bool {
        guard let sessionID, let before = antigravityStepBeforePrompt,
              let step = AntigravityTurnOutcome.lastStep(sessionID: sessionID, after: before, turnStart: antigravityTurnStart,
                                                         in: antigravityConversationsDirectory) else { return false }
        // Long after the error, a delay it states has no anchor, and carrying on is no help.
        var outcome = AntigravityTurnOutcome.failure(stopReason: "end_turn", step: step, now: nil)
        outcome?.resumeWith = nil
        guard outcome != nil || step.isFinishedReply else { return false }
        ServerLog.info("\(self.name) went silent on a prompt its session log says \(outcome == nil ? "finished" : "failed")")
        pending.removeValue(forKey: requestID)
        awaitingIdle = nil
        try? notify("session/cancel", params: ["sessionId": sessionID])
        // What trails the cancel is left over from this turn.
        cancelledAt = Date()
        if let outcome { failTurn(outcome) } else {
            updates.endTurn(interrupted: false)
            completeTurn()
        }
        return true
    }

    /// What the conversation says when the agent has said nothing for `limit` seconds.
    static func silenceNotice(name: String, after limit: TimeInterval) -> String {
        "\(name) hasn't responded for \(duration(limit)). It may still be working; press Stop to end this response."
    }

    /// `seconds` as words: "a minute", "10 minutes", "2 hours".
    static func duration(_ seconds: TimeInterval) -> String {
        if seconds >= 2 * 3600, seconds.truncatingRemainder(dividingBy: 3600) == 0 { return "\(Int(seconds / 3600)) hours" }
        if seconds >= 3600, seconds.truncatingRemainder(dividingBy: 3600) == 0 { return "an hour" }
        let minutes = max(1, Int((seconds / 60).rounded()))
        return minutes == 1 ? "a minute" : "\(minutes) minutes"
    }

    /// The agent said nothing for too long while a prompt waited on it: it is stopped, so the
    /// conversation isn't left working forever, and the next message starts it again.
    private func stalled(prompt requestID: String, after limit: TimeInterval) {
        ServerLog.error("\(self.name) said nothing for \(Int(limit)) s while a prompt waited on it; stopping it")
        if let sessionID { try? notify("session/cancel", params: ["sessionId": sessionID]) }
        pending.removeValue(forKey: requestID)
        awaitingIdle = nil
        updates.endTurn(interrupted: false, failed: true)
        fail(AgentTurnFailure(kind: .processCrashed,
                              message: "\(name) stopped responding: nothing came from it for \(Self.duration(limit)), "
                                + "so Tab stopped it. Send your message again to start it afresh.",
                              recovery: .retry, code: "stalled"))
    }

    private func finishTurn(_ result: Result<Any, Error>, generation: Int) {
        guard busy, generation == promptGeneration else { return }
        switch result {
        case .success(let value):
            let response = value as? [String: Any] ?? [:]
            let reason = response["stopReason"] as? String ?? "end_turn"
            let cancelled = reason == "cancelled" || interruptRequested
            if !cancelled, reason == "end_turn", let wire = kimiWire {
                // Kimi answers a failed turn with `end_turn`; its log has the outcome.
                kimiWire = nil
                return awaitKimiOutcome(wire, attempt: 0) { [weak self] failure in
                    guard let self, self.busy, generation == self.promptGeneration else { return }
                    guard let failure else { return self.finishTurn(result, generation: generation) }
                    self.updates.endTurn(interrupted: false, failed: true)
                    if failure.kind == .usageLimit {
                        self.onEvent(.activity(AgentChatActivity(kind: .rateLimited, message: "Usage limit reached")))
                    }
                    self.onEvent(.turnFailed(failure))
                    self.completeTurn()
                }
            }
            if cancelled { cancelledAt = Date() }
            let usage = response["usage"] as? [String: Any]
            var input = agentTokenCount(usage?["inputTokens"])
            // Antigravity counts tokens read from its cache apart from the rest of the input;
            // its output already includes its thinking.
            if provider == .antigravity, let counted = input, let cached = agentTokenCount(usage?["cachedReadTokens"]) {
                input = counted + cached
            }
            // agy names the model it ran, which an Orchestrator model chooses, only in its transcript.
            let executed = provider == .antigravity
                ? sessionID.flatMap { AntigravityTranscript.executedModel(root: antigravityAppData, conversation: $0) } : nil
            if let executed, executed != options.model { onEvent(.resolvedModel(executed)) }
            onEvent(.turnUsage(AgentTurnUsage(inputTokens: input,
                                              outputTokens: agentTokenCount(usage?["outputTokens"]),
                                              model: executed ?? options.model, stopReason: reason)))
            if quirks.reportsPerTurnPromptUsage, let input, input > 0 {
                // GLM counts only this turn's prompt, which is the context the conversation uses.
                onEvent(.contextUsage(AgentContextUsage(usedTokens: input, contextWindow: nil)))
            }
            if !cancelled, provider == .antigravity, reason == "end_turn" || reason == "refusal",
               let outcome = antigravityOutcome(stopReason: reason, now: Date()) {
                return failTurn(outcome)
            }
            if !cancelled, provider == .antigravity, !children.isEmpty { pollChildren() }
            if !cancelled, updates.holdsTurn || childrenHoldTurn || quirks.continuesAfterSettle || acpSubagents.hasRunning {
                // The agent replies by itself when the work it left running finishes.
                promptSettled = true
                touchHold()
                return
            }
            let trailing = kiroSteeringNotes.flush()
            if !trailing.isEmpty {
                updates.receive(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": trailing]])
            }
            updates.endTurn(interrupted: cancelled)
            switch reason {
            case "refusal": onEvent(.item(AgentChatItem(kind: .notice, text: "\(name) refused to continue this request.")))
            case "max_tokens": onEvent(.item(AgentChatItem(kind: .notice, text: "\(name) stopped at its output limit.")))
            case "max_turn_requests": onEvent(.item(AgentChatItem(kind: .notice, text: "\(name) stopped after its most model requests in one turn.")))
            default: break
            }
            completeTurn()
        case .failure(let error):
            if interruptRequested {
                cancelledAt = Date()
                updates.endTurn(interrupted: true)
                completeTurn()
            } else if quirks.restartsOnLostSession, let acp = error as? AcpError, AcpCopilot.isLostSession(acp) {
                // Copilot fails every prompt after this until its process is replaced, which
                // the conversation's recovery does once the runtime fails.
                fail(AgentTurnFailure(kind: .processCrashed, message: "\(name) lost its session, so Tab starts it again.",
                                      detail: String(acp.message.prefix(1000)), recovery: .retry, code: String(acp.code)))
            } else if quirks.flavor == .mistralVibe, let acp = error as? AcpError, let failure = AcpMistralVibe.usageLimit(acp) {
                updates.endTurn(interrupted: false, failed: true)
                onEvent(.activity(AgentChatActivity(kind: .rateLimited, resumesAt: acp.resetsAt, message: "Usage limit reached")))
                onEvent(.turnFailed(failure))
                completeTurn()
            } else if provider == .kiro, let acp = error as? AcpError, let failure = KiroAcp.promptFailure(acp) {
                // Kiro's -32000 says what the person can do, such as choose another model.
                updates.endTurn(interrupted: false, failed: true)
                onEvent(.turnFailed(failure))
                completeTurn()
            } else if let acp = error as? AcpError, !acp.isRateLimit, !acp.isAuthRequired {
                // The agent answered the prompt with an error: the turn failed, not the agent,
                // so it stays running for the next message. A rate limit or a lost sign-in
                // still ends it, as the conversation's recovery for those relaunches it.
                let failure = AgentFailureClassifier.acp(acp, provider: name)
                if retryPrompt(after: failure) { return }
                updates.endTurn(interrupted: false, failed: true)
                // Recorded as the turn's failure, so the conversation shows the turn failed.
                onEvent(.turnFailed(failure))
                completeTurn()
            } else {
                updates.endTurn(interrupted: false, failed: true)
                if let acp = error as? AcpError, acp.isRateLimit {
                    onEvent(.activity(AgentChatActivity(kind: .rateLimited, resumesAt: acp.resetsAt, message: "Usage limit reached")))
                }
                fail(error)
            }
        }
    }

    // MARK: Antigravity's own account of a turn

    /// How the turn's latest prompt really ended, from Antigravity's session log; nil when it
    /// went well. Without a log to read, a `refusal` still says the quota ran out.
    private func antigravityOutcome(stopReason: String, now: Date?) -> AntigravityTurnFailure? {
        let step = sessionID.flatMap { sessionID in
            antigravityStepBeforePrompt.flatMap {
                AntigravityTurnOutcome.lastStep(sessionID: sessionID, after: $0, turnStart: antigravityTurnStart,
                                                in: antigravityConversationsDirectory)
            }
        }
        return AntigravityTurnOutcome.failure(stopReason: stopReason, step: step, now: now)
    }

    /// Ends the turn as `outcome` says it failed, while the agent goes on: a usage limit with
    /// its reset, so the conversation can resume then, and a broken session dropped, so the
    /// next message opens a fresh one. A passing error after the model answered carries the
    /// turn on instead, once, with Tab's prompt.
    private func failTurn(_ outcome: AntigravityTurnFailure) {
        if let resume = outcome.resumeWith, !resumedPastError {
            resumedPastError = true
            ServerLog.info("\(self.name) met a passing error after it answered; carrying the turn on")
            do { try send(prompt: [["type": "text", "text": resume]], beginTurn: false) } catch { fail(error) }
            return
        }
        updates.endTurn(interrupted: false, failed: true)
        if outcome.isRateLimit {
            onEvent(.activity(AgentChatActivity(kind: .rateLimited, resumesAt: outcome.resetsAt, message: "Usage limit reached")))
        }
        onEvent(.turnFailed(outcome.failure))
        if outcome.disposition == .broken {
            ServerLog.info("\(self.name) can no longer send its session to the model; the next message starts a new one")
            sessionID = nil
            resumeSession = nil
            sentInstructions = false
            resetChildren()
            onEvent(.providerSessionLost)
        }
        completeTurn()
    }

    // MARK: Retrying a prompt

    /// The waits before each automatic retry of a prompt a passing failure ended; tests shorten them.
    var promptRetryDelays: [TimeInterval] = [2, 6]
    /// What the turn's latest prompt sent, instructions included, to send again.
    private var lastPrompt: [[String: Any]]?
    /// The agent wrote or ran something for the turn's prompt, so sending it again could repeat it.
    private var promptProgressed = false
    private var promptRetries = 0
    /// A retry is waiting for its moment, with no prompt out.
    private var retryingPrompt = false

    /// Sends the turn's prompt again, after a pause, when the agent answered it with an
    /// overloaded or network error before it wrote or ran anything, so nothing it did is
    /// repeated; at most `promptRetryDelays.count` times a turn. Says whether it will.
    private func retryPrompt(after failure: AgentTurnFailure) -> Bool {
        guard [.overloaded, .network].contains(failure.kind), !promptProgressed, !promptSettled,
              let last = lastPrompt, promptRetries < promptRetryDelays.count else { return false }
        let delay = promptRetryDelays[promptRetries]
        promptRetries += 1
        retryingPrompt = true
        ServerLog.info("\(self.name) prompt failed transiently; retry \(self.promptRetries)")
        onEvent(.activity(AgentChatActivity(kind: .retrying, attempt: promptRetries, resumesAt: Date().addingTimeInterval(delay),
                                            message: failure.message, maxAttempts: promptRetryDelays.count)))
        let generation = promptGeneration
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.retryingPrompt, self.busy, self.promptGeneration == generation,
                  !self.closed, !self.failed else { return }
            self.retryingPrompt = false
            self.onEvent(.activity(nil))
            do { try self.send(prompt: last, beginTurn: false) }
            catch { self.fail(error) }
        }
        return true
    }

    // MARK: Work that outlives the prompt

    /// Notes progress on a held turn and checks again once the quiet spell could be over.
    private func touchHold() {
        lastProgress = Date()
        holdGeneration += 1
        let generation = holdGeneration
        // Antigravity ends each reply with `usage_update`: one it began, as when a command it
        // waited on finished, may take a while to its first word, and is waited for longer.
        let wait = updates.holdsTurn || childrenHoldTurn || acpSubagents.hasRunning ? quietWhileWorking
            : provider == .antigravity && (updates.replyOpen || childReplyPending) ? quietWhileReplying
            : quirks.continuesAfterSettle ? quietAfterSettle : quietAfterWork
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.busy, self.promptSettled, self.holdGeneration == generation else { return }
            // A question or approval waiting on the user holds the turn: ending it would
            // cancel what they are about to answer.
            if !self.permissions.isEmpty || !self.elicitations.isEmpty { return self.touchHold() }
            self.endHeldTurn(interrupted: false)
        }
    }

    /// A request the agent asked or the user answered is progress on a held turn.
    private func touchHoldIfHeld() {
        if busy, promptSettled { touchHold() }
    }

    /// The user answered a request: the agent goes on with its reply.
    private func answered() {
        updates.replyResumed()
        touchHoldIfHeld()
    }

    /// Ends a held turn: one whose prompt already answered.
    private func endHeldTurn(interrupted: Bool) {
        guard busy, promptSettled else { return }
        if interrupted { cancelledAt = Date() }
        updates.endTurn(interrupted: interrupted)
        completeTurn()
    }

    /// The agent began work nobody prompted, such as its reply when a scheduled wake fires.
    private func beginAgentTurn() {
        busy = true
        promptSettled = true
        interruptRequested = false
        updates.beginTurn()
        onEvent(.providerTurn(reason: "\(name) continued on its own"))
        onEvent(.status(.working))
    }

    private func completeTurn() {
        if provider == .kiro, !kiroSubagents.isEmpty {
            kiroSubagents.endTurn(interrupted: interruptRequested)
            onEvent(.subagents(kiroSubagents.subagents()))
        }
        if !acpSubagents.isEmpty, acpSubagents.hasRunning {
            acpSubagents.endTurn(interrupted: interruptRequested)
            onEvent(.subagents(acpSubagents.subagents()))
        }
        kiroCancelPending = false
        kimiWire = nil
        busy = false
        awaitingIdle = nil
        updates.interrupting = false
        promptSettled = false
        retryingPrompt = false
        holdGeneration += 1
        watchGeneration += 1
        interruptRequested = false
        cancelPermissions(reason: "The response ended")
        onEvent(.status(.idle))
    }

    /// Whether the initialized ACP agent advertises `loadSession` or `sessionCapabilities.resume`.
    /// `agy acp` 1.5.0+ steers an actively running turn when sent a new `session/prompt`.
    private var steersWithPrompt: Bool {
        guard provider == .antigravity,
              let info = initialized?["agentInfo"] as? [String: Any],
              let rawVersion = info["version"] as? String,
              let version = AgentProviderVersion.find(in: rawVersion) else { return false }
        return !AgentProviderVersion.isOlder(version, than: "1.5.0")
    }

    /// Most ACP agents have no way to add to a running prompt, so a follow-up waits in the queue.
    /// A held turn (whose prompt already answered) takes it as its next prompt, and `agy` 1.5.0+
    /// accepts a mid-turn `session/prompt` to steer active work directly.
    func steer(text: String, attachments: [StagedAgentAttachment]) async throws {
        if provider == .kiro, try await steerKiro(text: text, attachments: attachments) { return }
        try await perform {
            let fxSteer = self.runsFx && FxAcp.steers(self.initialized) && attachments.isEmpty
            guard self.busy, self.promptSettled || self.steersWithPrompt || fxSteer else {
                throw AgentRuntimeError("\(self.name) can't take a message while it works. Queue it, or send it when this response ends.")
            }
            if self.promptSettled {
                self.updates.endTurn(interrupted: false)
                self.promptSettled = false
                self.holdGeneration += 1
                try self.prompt(text: text, attachments: attachments, beginTurn: true)
            } else {
                // The steer's answer is a reply of its own, after the one under way.
                self.updates.breakAfterReply()
                try self.prompt(text: text, attachments: attachments, beginTurn: false, steering: true,
                                meta: fxSteer ? FxAcp.steerMeta : nil)
            }
        }
    }

    func interrupt() async throws {
        try await perform {
            if let opening = self.opening {
                // The session is still opening, or the prompt's options are being set: the turn
                // ends now, and the session opens without the prompt.
                self.opening = nil
                self.sendAttempt += 1
                self.cancelledAt = Date()
                self.completeTurn()
                opening.resume()
                return
            }
            if self.retryingPrompt {
                // No prompt is out while a retry waits: the turn ends now, unsent.
                self.retryingPrompt = false
                self.cancelledAt = Date()
                self.onEvent(.activity(nil))
                self.updates.endTurn(interrupted: true)
                self.completeTurn()
                return
            }
            guard self.busy, let sessionID = self.sessionID else { return }
            self.interruptRequested = true
            // Tools the stop cuts short fail as they end; they were stopped, not failed.
            self.updates.interrupting = true
            // The protocol answers pending permission requests with `cancelled` on cancel.
            self.cancelPermissions(reason: "The response was stopped")
            if self.provider == .kiro, !self.promptSettled, !self.kiroPromptStarted {
                // Kiro can drop a cancel that comes before it starts the prompt.
                self.holdKiroCancel()
                return
            }
            try self.notify("session/cancel", params: ["sessionId": sessionID])
            // No prompt is left to answer a held turn's cancel, so it ends now.
            if self.promptSettled { self.endHeldTurn(interrupted: true) }
        }
    }

    func stop() {
        queue.async { self.close() }
    }

    /// Leaves the session while nothing runs: the next message opens a new one in this
    /// process, without Tab's instructions having been sent to it yet.
    func leaveSession() -> Bool {
        queue.sync {
            guard !closed, !failed, !busy, opening == nil, starting == nil, initialized != nil,
                  process?.isRunning == true, sessionID != nil else { return false }
            sessionID = nil
            resumeSession = nil
            sentInstructions = false
            resetChildren()
            return true
        }
    }

    /// Whether the agent can load or resume its session in a fresh process.
    var canResumeSession: Bool { resumable.withLock { $0 } }

    var runsOtherProcesses: Bool {
        let leader: Int32? = queue.sync { process.flatMap { $0.isRunning ? $0.processIdentifier : nil } }
        return leader.map(AgentProcessGroup.hasOtherMembers(leader:)) ?? false
    }

    func stopAndWait(timeout: TimeInterval) {
        let (running, closing): (AgentProcess?, Bool) = queue.sync { (self.process, self.close(promptly: true)) }
        if let running, closing {
            // A short, bounded wait for an agent closing its session to exit by itself.
            let deadline = Date().addingTimeInterval(sessionCloseGrace)
            while running.isRunning, Date() < deadline { usleep(10_000) }
            running.stop()
        }
        running?.stopAndWait(timeout: timeout)
    }

    // MARK: Session

    private func ensureSession(_ completion: @escaping (Result<Void, Error>) -> Void) {
        if sessionID != nil { return completion(.success(())) }
        if starting != nil { starting?.append(completion); return }
        starting = [completion]
        let finish: (Result<Void, Error>) -> Void = { result in
            let waiting = self.starting ?? []
            self.starting = nil
            for completion in waiting { completion(result) }
        }
        if initialized != nil, process?.isRunning == true {
            // The agent runs and dropped its session, which it can't go on with: a new one
            // opens in the same process, which keeps what it started.
            return openSession(authenticated: false, completion: finish)
        }
        do {
            try startProcess()
            try request("initialize", params: Self.initializeParams(provider: provider, writes: accessMode != .ask,
                                                                     meta: quirks.clientCapabilitiesMeta)) { result in
                do {
                    let response = try result.get() as? [String: Any] ?? [:]
                    // An agent answers with the version it speaks; one Tab doesn't can't go on.
                    // Its generation is the answer's shape: Antigravity says 2 in v1's shape.
                    if let version = (response["protocolVersion"] as? NSNumber)?.intValue, !Self.protocolVersions.contains(version) {
                        throw AgentRuntimeError("\(self.name) speaks Agent Client Protocol version \(version), but Tab speaks versions "
                                                + "1 and 2. Install a version of \(self.name) that speaks one of them, or update Tab.")
                    }
                    self.generation = AcpWire.generation(response)
                    self.updates.nullClears = self.generation == .v2
                    self.initialized = AcpWire.normalizeInitialize(response)
                    self.noteAgentInfo()
                    self.openSession(authenticated: false, completion: finish)
                } catch { finish(.failure(error)) }
            }
        } catch { finish(.failure(error)) }
    }

    private func startProcess() throws {
        // `AgentProcess.environment()` comes without the parent agent's session markers.
        let config = launch.provider ?? .builtIn(provider)
        var environment = AgentProviderLaunch.environment(config, base: AgentProcess.environment())
        environment.merge(launch.environment) { _, tab in tab }
        if provider == .acp {
            quirks = AcpQuirks.match(agentID: config.isBuiltIn ? nil : config.id, executable: config.executable)
            runsFx = FxAcp.isFx(config)
            // The user's own variables win over the quirk's.
            for (name, value) in quirks.environment where environment[name] == nil { environment[name] = value }
            learnedOptions = launch.stateDirectory.map {
                AcpLearnedModelOptionsStore(directory: $0, settings: [config.id, config.executable ?? ""] + config.arguments)
            }
        }
        if let path = launch.path { environment["PATH"] = [path, environment["PATH"]].compactMap { $0 }.joined(separator: ":") }
        // The agent keeps the host's temporary folder: the shells it runs inherit it, and a
        // folder of Tab's, removed when the agent exits, would take their files with it.
        var arguments = AgentProviderLaunch.sessionArguments(config)
        if launchOverride == nil { AgentProviderLaunch.prepareAntigravityProfile(config) }
        antigravityAppData = antigravityAppDataOverride ?? AntigravityAppData.root(arguments: arguments, environment: environment)
        mcpLogFile = nil
        checkedMCP = true
        if provider == .antigravity {
            let gemini = antigravityGeminiDirectoryOverride ?? AntigravityAppData.geminiDirectory(arguments: arguments, environment: environment)
            mcpServers = AntigravityMCPStartup.serverNames(geminiDirectory: gemini)
            if !mcpServers.isEmpty, let log = antigravityLogFileOverride ?? (AntigravityAppData.namesLogFile(arguments) ? nil
                : FileManager.default.temporaryDirectory.appendingPathComponent("tab-agy-\(UUID().uuidString.prefix(8).lowercased()).log")) {
                // The log names the language server's port, which says when MCP servers are up.
                if antigravityLogFileOverride == nil { arguments += ["--log-file", log.path] }
                mcpLogFile = log
                checkedMCP = false
            }
        }
        let logFile = antigravityLogFileOverride == nil ? mcpLogFile : nil
        terminals?.disposeAll()
        terminals = AcpClientTerminals(directory: directory, environment: environment,
                                       agent: environment["TAB_AGENT_ID"].flatMap(SessionId.init(string:)),
                                       shellCommands: AcpClientTerminals.sendsShellSource(config) || quirks.shellCommands,
                                       callbackQueue: queue)
        terminals?.onOutput = { [weak self] session, id in
            guard let self, !self.closed, self.sessionID == session else { return }
            self.updates.refreshTerminalTools(id)
        }
        readRepair = AntigravityReadRepair()
        startupUpdates.removeAll()
        updates.clientTerminalOutput = { [weak self] id in
            guard let self, let sessionID = self.sessionID else { return nil }
            return self.terminals?.snapshot(session: sessionID, terminal: id)?.output
        }
        let launch = try launchOverride ?? AgentProcess.Launch(
            executable: AgentProviderLaunch.executable(config, environment: environment),
            arguments: arguments, environment: environment)
        let generation = processGeneration
        process = try AgentProcess(launch: launch, directory: directory, ledger: self.launch.ledger,
                                   onLine: { [weak self] line in
            self?.queue.async { [weak self] in
                guard let self, self.processGeneration == generation else { return }
                self.receive(line)
            }
        }, onExit: { [weak self] code, stderr in
            if let logFile { try? FileManager.default.removeItem(at: logFile) }
            self?.queue.async { [weak self] in
                guard let self, !self.closed, !self.failed, self.processGeneration == generation else { return }
                let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                var failure = AgentRuntime.exitFailure(provider: self.name, code: code, stderr: String(detail.suffix(4000)))
                if self.signingIn, self.provider == .antigravity { failure.message = AcpAuthentication.antigravityExit(code) }
                self.fail(failure)
            }
        })
    }

    /// Resumes the conversation's session when the agent can, else starts a new one.
    private func openSession(authenticated: Bool, completion: @escaping (Result<Void, Error>) -> Void) {
        let capabilities = initialized?["agentCapabilities"] as? [String: Any] ?? [:]
        let sessionCapabilities = capabilities["sessionCapabilities"] as? [String: Any] ?? [:]
        var params: [String: Any] = ["cwd": directory, "mcpServers": sessionMcpServers()]
        if runsFx { params["_meta"] = FxAcp.sessionMeta }
        let method: String
        // Antigravity resumes without replaying, as the provider source has it do.
        let resumes = Self.advertises(sessionCapabilities["resume"])
        let prefersResume = provider == .antigravity && resumes
        if provider == .kiro, let source = launch.forkSource, KiroAcp.forks(initialized) {
            // Kiro forks at the prompt it named, keeping that prompt's reply.
            method = "session/fork"
            params["sessionId"] = source
            if let point = launch.forkPoint, KiroAcp.forksAtMessage(initialized) { params["_meta"] = KiroAcp.forkMeta(point) }
        } else if let resumeSession {
            params["sessionId"] = resumeSession
            if capabilities["loadSession"] as? Bool == true, !prefersResume {
                method = "session/load"
            } else if resumes {
                method = "session/resume"
            } else {
                onEvent(.item(AgentChatItem(kind: .notice, text: "\(name) can't resume its earlier session, so this message starts a new one.")))
                params.removeValue(forKey: "sessionId")
                self.resumeSession = nil
                method = "session/new"
            }
        } else {
            method = "session/new"
        }
        if let instructions = launch.instructions, !instructions.isEmpty {
            if Self.advertises(sessionCapabilities["systemPrompt"]) {
                // The protocol's own system prompt, sent again on load and resume as it asks,
                // so the instructions hold however the session comes back.
                params["systemPrompt"] = ["mode": "append", "content": [["type": "text", "text": instructions]]]
                sentInstructions = true
            } else if method == "session/new", appendsSystemPrompt {
                params["_meta"] = ["antigravity": ["systemPrompt": ["append": instructions]]]
                sentInstructions = true
            }
        }
        // A load the agent answers only after its replay, or never, is ready once the replay
        // goes quiet; its answer, when it comes, still brings the session's options.
        var readyFromReplay = false
        let handle: (Result<Any, Error>) -> Void = { result in
                do {
                    let response = AcpWire.normalizeSessionSetup(try result.get() as? [String: Any] ?? [:])
                    let id = response["sessionId"] as? String ?? self.resumeSession
                    guard let id, !id.isEmpty else { throw AgentRuntimeError("\(self.name) did not return a session ID.") }
                    self.sessionID = id
                    if method == "session/fork" {
                        self.launch.forkSource = nil
                        self.launch.forkPoint = nil
                        self.resumeSession = id
                    }
                    self.resetKiroSession()
                    let probed = self.options
                    self.adoptOptions(response)
                    if method != "session/new", self.quirks.preservesProbedModelsOnLoad {
                        // Kimi answers a load without the models it listed before.
                        self.options = Self.keepingModels(probed, loaded: self.options)
                    }
                    self.fxModeFirstWrite = self.runsFx
                    self.learnCurrentModelOptions(source: .discovered)
                    self.onEvent(.providerSession(id))
                    if let model = self.options.model { self.onEvent(.resolvedModel(model)) }
                    self.replayStartupUpdates(session: id)
                    if method != "session/new" { self.adoptDetachedChildren(session: id) }
                    completion(.success(()))
                } catch {
                    if !authenticated, let method = self.headlessAuthMethod(error) {
                        self.authenticate(method) { result in
                            if case .failure(let error) = result { return completion(.failure(error)) }
                            self.openSession(authenticated: true, completion: completion)
                        }
                        return
                    }
                    // Only the answer to loading or resuming says the session is gone.
                    if method != "session/new", let missing = AgentFailureClassifier.acpSessionLoad(error, provider: self.name) {
                        return completion(.failure(AgentFailureError(failure: missing)))
                    }
                    completion(.failure(self.explain(error)))
                }
        }
        do {
            let requestID = try request(method, params: params) { result in
                if readyFromReplay {
                    // The late answer to a load that replay already made ready.
                    if case .success(let value) = result, let response = value as? [String: Any], self.sessionID != nil {
                        let before = self.options.model
                        self.adoptOptions(AcpWire.normalizeSessionSetup(response), keepInitial: true)
                        if let model = self.options.model, model != before { self.onEvent(.resolvedModel(model)) }
                    }
                    return
                }
                if self.loadGate != nil, method == "session/load" { self.loadGate = nil }
                handle(result)
            }
            if method == "session/load" {
                loadGate = LoadGate(requestID: requestID, lastActivity: nil) { [weak self] in
                    guard let self else { return }
                    readyFromReplay = true
                    self.loadGate = nil
                    ServerLog.info("\(self.name) replayed its session and went quiet before answering; it counts as loaded")
                    handle(.success(["sessionId": self.resumeSession as Any, "_meta": ["tab": ["sessionLoadReady": "replay_idle"]]]))
                }
            }
        } catch { completion(.failure(error)) }
    }

    /// Reads a session's options, and, unless `keepInitial`, the selection it starts with.
    private func adoptOptions(_ response: [String: Any], keepInitial: Bool = false) {
        if keepInitial { options.update(response) } else { options = AcpSessionOptions(response) }
        guard !keepInitial || initialModel == nil && initialMode == nil else { return }
        initialModel = options.model
        initialEffort = options.effortOption?.current
        let specialModes = Set([options.planMode, options.fullAccessMode,
                                provider == .antigravity ? options.autoMode : nil].compactMap { $0 })
        initialMode = options.mode.flatMap { specialModes.contains($0) ? nil : $0 }
            ?? options.modeChoices.first { !specialModes.contains($0.id) }?.id
    }

    /// The replay of a session being loaded said something: a quiet spell after it, with the
    /// load still unanswered, makes the session ready.
    private func noteReplayActivity() {
        guard var gate = loadGate else { return }
        gate.lastActivity = Self.uptime
        loadGate = gate
        let requestID = gate.requestID
        queue.asyncAfter(deadline: .now() + sessionLoadReplayIdle) { [weak self] in
            guard let self, let gate = self.loadGate, gate.requestID == requestID, self.pending[requestID] != nil,
                  let last = gate.lastActivity, Self.uptime - last >= self.sessionLoadReplayIdle - 0.01 else { return }
            gate.ready()
        }
    }

    /// Updates of the session's mode, options and commands that came before it started.
    private static let startupKinds: Set<String> = ["current_mode_update", "config_option_update", "available_commands_update"]

    private func replayStartupUpdates(session id: String) {
        let buffered = startupUpdates
        startupUpdates.removeAll()
        for (session, update) in buffered where session == nil || session == id { applySessionState(update) }
    }

    /// A mode, option or command update.
    private func applySessionState(_ update: [String: Any]) {
        switch update["sessionUpdate"] as? String {
        case "available_commands_update":
            updates.receive(update)
        case "current_mode_update":
            options.currentMode = update["currentModeId"] as? String ?? options.currentMode
            agentChangedMode()
        case "config_option_update":
            let before = options.model
            options.update(["configOptions": update["configOptions"] ?? []])
            if let model = options.model, model != before { onEvent(.resolvedModel(model)) }
            learnCurrentModelOptions(source: .live)
            if provider == .kiro { kiroOptionsChanged() }
            agentChangedMode()
        default:
            break
        }
    }

    /// Whether the agent takes Tab's instructions as an addition to its system prompt, as
    /// Antigravity does, rather than in the first prompt.
    private var appendsSystemPrompt: Bool {
        let meta = (initialized?["agentCapabilities"] as? [String: Any])?["_meta"] as? [String: Any]
        let systemPrompt = (meta?["antigravity"] as? [String: Any])?["systemPrompt"] as? [String: Any]
        return systemPrompt?["append"] as? Bool == true
    }

    /// An auth method that needs no browser or terminal. `nil` leaves the agent signed out.
    private func headlessAuthMethod(_ error: Error) -> String? {
        guard (error as? AcpError)?.isAuthRequired == true else { return nil }
        let config = launch.provider ?? .builtIn(provider)
        let environment = AgentProviderLaunch.environment(config, base: ProcessInfo.processInfo.environment)
        let methods = initialized?["authMethods"] as? [[String: Any]] ?? []
        // The method that signed this agent in before, with the same settings, goes first.
        if let confirmed = authCache?.method(binding: authBinding), AcpAuthMethod.parse(methods).contains(where: {
            if case .agent = $0 { return $0.id == confirmed }
            return false
        }) { return confirmed }
        return AcpAuthentication.method(methods, provider: provider, environment: environment)
    }

    private func authenticate(_ method: String, completion: @escaping (Result<Void, Error>) -> Void) {
        do {
            signingIn = true
            try request("authenticate", params: ["methodId": method], timeout: 30) { result in
                self.signingIn = false
                if case .success(let value) = result {
                    self.authCache?.confirm(method, binding: self.authBinding)
                    if let url = AcpAuthMethod.loginURL(value) {
                        self.onEvent(.item(AgentChatItem(kind: .notice, text: "Open \(url.absoluteString) to finish signing in to \(self.name).")))
                    }
                }
                completion(result.map { _ in () }.mapError { error in
                    if self.provider == .antigravity, let failure = AcpAuthentication.antigravityFailure(error) { return failure }
                    // Any other failure here is a sign-in the agent couldn't make by itself.
                    return self.explain(AcpError(code: -32000, message: error.localizedDescription))
                })
            }
        } catch {
            signingIn = false
            completion(.failure(error))
        }
    }

    /// An auth failure says how to sign in; others say what the agent said.
    private func explain(_ error: Error) -> Error {
        guard (error as? AcpError)?.isAuthRequired == true else { return error }
        let config = launch.provider ?? .builtIn(provider)
        authCache?.forget(binding: authBinding)
        // An agent that names its variables or its terminal sign-in says what to do.
        let hint = AcpAuthMethod.hint(AcpAuthMethod.parse(initialized?["authMethods"] as? [[String: Any]] ?? []), agent: name)
            ?? AgentProviderStore.signInMessage(config)
        return AgentRuntimeError("\(name) isn't signed in. \(hint) (\(error.localizedDescription))")
    }

    // MARK: Model, effort and mode

    /// Sets the model, reasoning level and mode the next prompt runs with, one request at a time.
    private func select(_ model: String?, _ effort: AgentReasoningEffort?, completion: @escaping (Result<Void, Error>) -> Void) {
        var steps: [(@escaping (Result<Void, Error>) -> Void) throws -> Void] = []
        let requested = (model ?? initialModel).map { options.split($0) }
        let targetModel = requested?.model
        // Copilot forgets a model it reports after a load, so it hears the model every time.
        if let targetModel, targetModel != options.model || (quirks.alwaysSetModel && sessionID != nil) {
            if let option = options.option("model") {
                steps.append { done in try self.setOption(option.id, value: targetModel, done) }
            } else if !options.models.isEmpty, let sessionID {
                steps.append { done in
                    try self.request("session/set_model", params: ["sessionId": sessionID, "modelId": targetModel]) { result in
                        if case .success = result { self.options.currentModel = targetModel }
                        done(result.map { _ in () })
                    }
                }
            } else if model != nil, !noticedModel {
                noticedModel = true
                onEvent(.item(AgentChatItem(kind: .notice, text: "\(name) doesn't let Tab choose its model, so it uses the one it is set up with.")))
            }
        }
        // Checked once the model step has run: each model has its own levels.
        // A level the chosen model's ID names wins; the starting model's yields to a chosen level.
        let named = model == nil ? nil : requested?.level
        if let target = named ?? effort?.rawValue ?? requested?.level ?? initialEffort {
            steps.append { done in
                guard let option = self.options.effortOption, target != option.current,
                      option.choices.contains(where: { $0.id == target }) else { return done(.success(())) }
                try self.setOption(option.id, value: target, done)
            }
        }
        let mode: String?
        if planMode {
            guard let plan = options.planMode else {
                return completion(.failure(AgentRuntimeError("\(name) has no plan mode. Turn Plan off to send.")))
            }
            mode = plan
        } else if accessMode == .fullAccess, let full = options.fullAccessMode {
            mode = full
        } else if provider == .antigravity, accessMode == .standard, let auto = options.autoMode {
            mode = auto
        } else {
            mode = initialMode
        }
        promptAsksNothing = !planMode && mode != nil
            && (mode == options.fullAccessMode || mode == options.autoMode)
        if let wanted = mode, wanted != options.mode {
            // agy refuses Gemini's `yolo` and `auto_edit` as modes; Tab's own approvals stand in.
            let mode = provider == .antigravity && ["yolo", "auto_edit"].contains(wanted) ? "default" : wanted
            if mode == options.mode {
                // Already there.
            } else if let option = options.option("mode") {
                steps.append { done in try self.setOption(option.id, value: mode, done) }
            } else if !options.modes.isEmpty, let sessionID {
                steps.append { done in
                    try self.request("session/set_mode", params: ["sessionId": sessionID, "modeId": mode]) { result in
                        if case .success = result { self.options.currentMode = mode }
                        done(result.map { _ in () })
                    }
                }
            }
        }
        func next(_ index: Int) {
            guard index < steps.count else {
                if let model = options.model { onEvent(.resolvedModel(model)) }
                return completion(.success(()))
            }
            do {
                let step = steps[index]
                try step { result in
                    if case .failure(let error) = result { return completion(.failure(error)) }
                    next(index + 1)
                }
            } catch { completion(.failure(error)) }
        }
        next(0)
    }

    private func setOption(_ id: String, value: String, _ done: @escaping (Result<Void, Error>) -> Void) throws {
        guard let sessionID else { throw AgentRuntimeError("\(name) has no session.") }
        try request("session/set_config_option", params: ["sessionId": sessionID, "configId": id, "value": value]) { result in
            switch result {
            case .success(let response):
                if let response = response as? [String: Any], response["configOptions"] != nil {
                    self.options.update(AcpWire.normalizeSessionSetup(response))
                } else if let index = self.options.configOptions.firstIndex(where: { $0.id == id }) {
                    self.options.configOptions[index].current = value
                }
                done(.success(()))
            case .failure(let error):
                done(.failure(error))
            }
        }
    }

    func setPlan(_ enabled: Bool) async throws {
        try await perform { self.planMode = enabled }
    }

    func setAccess(_ mode: AgentAccessMode) async throws {
        try await perform {
            // Less access ends what the agent was allowed to run and write before.
            if self.accessMode.exceeds(mode) {
                self.executeApprovals = []
                self.editApprovals = []
            }
            self.accessMode = mode
            for id in self.permissions.keys.sorted() {
                guard let permission = self.permissions[id], self.allowsByGrantOrAccess(permission),
                      let choice = Self.automaticAllow(permission.request) else { continue }
                try self.resolve(id, decision: choice.id, automatic: true)
            }
        }
    }

    // MARK: Permissions

    /// What Tab answers when it allows a request by itself, for the host's policy or the
    /// access mode: the agent's one-time allow, never its “always allow”. Always would have
    /// the agent run every later call of that kind without asking, where neither the policy
    /// nor a later change of access mode would see it. An agent that offers no one-time allow
    /// leaves the request to the person.
    static func automaticAllow(_ request: AgentApprovalRequest) -> AgentApprovalDecision? {
        request.decisions.first { $0.kind == .allowOnce }
    }

    private func allowsAutomatically(_ toolKind: String?) -> Bool {
        switch accessMode {
        case .fullAccess: return true
        case .ask: return false
        case .standard:
            if provider == .antigravity, let auto = options.autoMode, options.mode == auto {
                // Antigravity's native Auto mode already reviewed what it escalates; let the user decide.
                return false
            }
            return ["read", "search", "fetch", "think"].contains(toolKind ?? "")
        }
    }

    static func securityWarning(_ option: [String: Any]) -> String? {
        guard let meta = option["_meta"] as? [String: Any],
              let warning = meta["agy.security.warning"] as? [String: Any] else { return nil }
        let message = (warning["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (warning["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let text = (message?.isEmpty == false ? message : title), !text.isEmpty else { return nil }
        return text.count > 512 ? String(text.prefix(509)) + "..." : text
    }

    /// The most entries an approval lists before it counts the rest: one under what
    /// `AgentApprovalRequest` carries, leaving room for the count.
    static let listedLocations = 63
    /// The entry counting locations past `listedLocations`.
    static func unlistedLocations(_ count: Int) -> String {
        "And \(count.formatted()) more \(count == 1 ? "location" : "locations") not listed"
    }

    private func presentPermission(wireID: Any, params: [String: Any]) throws {
        let key = "acp-permission:" + agentRuntimeID(wireID)
        // A request may name only its call: what the call's updates said fills in the rest.
        let tool = updates.backfill(params["toolCall"] as? [String: Any] ?? [:])
        let title = (tool["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Tool approval"
        let toolKind = tool["kind"] as? String
        var requested: [AgentApprovalRequest.Field] = [.init(label: "Tool", value: title)]
        if let raw = tool["rawInput"] as? [String: Any] {
            if let command = raw["command"] as? String { requested.append(.init(label: "Command", value: command)) }
            if let path = (raw["path"] ?? raw["file_path"] ?? raw["filePath"]) as? String { requested.append(.init(label: "Path", value: path)) }
            if let url = raw["url"] as? String { requested.append(.init(label: "URL", value: url)) }
        }
        // Every location the call affects is listed, or counted where a request can't carry
        // more, so the approval never shows less than what it allows.
        var unlisted = 0
        for location in tool["locations"] as? [[String: Any]] ?? [] {
            guard let path = location["path"] as? String, !requested.contains(where: { $0.value == path }) else { continue }
            if requested.count < Self.listedLocations { requested.append(.init(label: "Path", value: path)) } else { unlisted += 1 }
        }
        if unlisted > 0 { requested.append(.init(label: "Paths", value: Self.unlistedLocations(unlisted))) }
        let asked = AgentPermissionRequests.acp(provider: provider, tool: tool, directory: directory)
        let options = params["options"] as? [[String: Any]] ?? []
        let held = Self.heldGrant(for: asked, options: options)
        var decisions: [AgentApprovalDecision] = []
        for option in options {
            guard let id = option["optionId"] as? String, !id.isEmpty, decisions.count < 16,
                  !decisions.contains(where: { $0.id == id }) else { continue }
            let label = (option["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            switch option["kind"] as? String {
            case "allow_once":
                decisions.append(.init(id: id, kind: .allowOnce, title: label ?? "Allow once", consequence: "\(name) runs this tool this time."))
            case "allow_always":
                // The agent would keep it and stop asking, where choosing Ask couldn't end it:
                // Tab keeps a grant instead, when it can name one, and answers the agent once.
                guard let held else { continue }
                // Antigravity says what allowing it always risks; the card says it too.
                let warning = Self.securityWarning(option).map { " \(name) warns: \($0)" } ?? ""
                decisions.append(.init(id: id, kind: .allowForSession, title: "Allow in this conversation",
                                       consequence: "Runs it, and allows \(held.summary) without asking for the rest of this conversation."
                                        + warning))
            case "reject_once":
                decisions.append(.init(id: id, kind: .decline, title: label ?? "Decline", consequence: "\(name) skips this tool and carries on."))
            case "reject_always":
                decisions.append(.init(id: id, kind: .declineAlways, title: label ?? "Always decline",
                                       consequence: "\(name) skips matching tools without asking again."))
            default:
                continue
            }
        }
        // Every card can refuse this call alone: without a one-time rejection on offer, a
        // Decline of Tab's own answers `cancelled`, which refuses this call only.
        if decisions.contains(where: { $0.kind.allows }), !decisions.contains(where: { $0.kind == .decline }),
           !decisions.contains(where: { $0.id == Self.declineOnce }) {
            decisions.append(.init(id: Self.declineOnce, kind: .decline, title: "Decline",
                                   consequence: "\(name) skips this tool this time, and may ask again."))
        }
        guard !decisions.isEmpty else {
            try write(["jsonrpc": "2.0", "id": wireID, "result": ["outcome": ["outcome": "cancelled"]]])
            onEvent(.item(AgentChatItem(kind: .notice, text: "\(name) asked to run \(title) without offering a choice Tab can send, so it was declined.")))
            return
        }
        let request = AgentApprovalRequest(kind: "tool", summary: title == "Tool approval" ? nil : title, requested: requested,
                                           decisions: decisions,
                                           origin: AgentRequestOrigin(providerRequestID: agentRuntimeID(wireID),
                                                                      numericID: wireID is NSNumber ? true : nil, threadID: sessionID),
                                           toolItemID: self.toolItemID(tool["toolCallId"]),
                                           fileChanges: AcpSessionUpdates.approvalFileChanges(tool))
        let row = AgentChatItem(id: key, kind: .approval, text: title, detail: agentRuntimeJSON(tool["rawInput"]), isComplete: false,
                                workContext: .init(providerTurnID: updates.turnID, requestKind: toolKind == "execute" ? "command"
                                                   : ["edit", "delete", "move"].contains(toolKind ?? "") ? "file-change" : "tool"),
                                approval: request)
        // Settings of agents, git and the shell are the user's to change: see `AgentProtectedPaths`.
        let protectedEdit = AgentPermissionRequests.editsProtectedPath(asked, protecting: .standard)
        let editPaths = asked.kind == .edit
            ? asked.paths.compactMap { try? AcpClientFiles.resolve($0, cwd: directory, roots: [directory]) } : []
        permissions[key] = Permission(wireID: wireID, toolKind: toolKind, row: row, request: request, protectedEdit: protectedEdit,
                                      command: toolKind == "execute" ? asked.command : nil, heldGrant: held, paths: editPaths)
        if let permission = permissions[key], allowsByGrantOrAccess(permission), let choice = Self.automaticAllow(request) {
            try resolve(key, decision: choice.id, automatic: true)
            return
        }
        onEvent(.item(row))
        onEvent(.status(.waiting))
        touchHoldIfHeld()
    }

    /// Whether Tab allows `permission` itself: Full access approves every tool call, else a
    /// standing grant covers its command or the access mode allows its kind, short of protected paths.
    private func allowsByGrantOrAccess(_ permission: Permission) -> Bool {
        // After a tool call Tab couldn't read, it can't know what a request covers.
        guard !updates.undecodableToolCall else { return false }
        if accessMode == .fullAccess { return true }
        guard !permission.protectedEdit else { return false }
        // A command writes where no edit request shows: short of Full access, grants don't cover a protected path.
        if let command = permission.command, AgentProtectedPaths.standard.named(inCommand: command) { return false }
        if let command = permission.command,
           approvalGrants.contains(where: { $0.covers(tool: AgentRuntime.codexCommandTool, subject: command) }) {
            return true
        }
        return allowsAutomatically(permission.toolKind)
    }

    /// The grant Tab keeps for an “always allow”: the exact command of a call that runs one,
    /// when the agent also offers a one-time allow to answer it with. Nil otherwise, and then
    /// “always allow” isn't offered at all, as the agent would keep it out of Tab's reach.
    private static func heldGrant(for request: AgentPermissionRequest, options: [[String: Any]]) -> AgentApprovalGrant? {
        guard request.kind == .command, let command = request.command, !command.isEmpty, command.utf8.count <= 4096,
              !AgentProtectedPaths.standard.named(inCommand: command),
              options.contains(where: { $0["kind"] as? String == "allow_once" }) else { return nil }
        let grant = AgentApprovalGrant.command(command, tool: AgentRuntime.codexCommandTool)
        return grant.covers(tool: AgentRuntime.codexCommandTool, subject: command) ? grant : nil
    }

    func approve(request: String, allow: Bool) async throws {
        try await approve(request: request, allow: allow, always: false, reason: nil)
    }

    func approve(request id: String, allow: Bool, always: Bool, reason: String?) async throws {
        try await perform {
            if self.settledRequests.contains(id), self.permissions[id] == nil { return }
            guard let permission = self.permissions[id] else { throw AgentRuntimeError("Approval is no longer pending.") }
            guard reason == nil else { throw AgentRuntimeError("\(self.name) can't take a reason with a denial.") }
            let request = permission.request
            let choice = allow ? (always ? request.first(.allowForSession) ?? request.first(.allowAlways) : request.first(.allowOnce))
                : request.first(.decline)
            if !allow, choice == nil, request.decisions.contains(where: { $0.kind == .declineAlways }) {
                // A plain Deny never rejects for good; with no one-time rejection offered, the
                // request is answered `cancelled`, which refuses this call only.
                try self.write(["jsonrpc": "2.0", "id": permission.wireID, "result": ["outcome": ["outcome": "cancelled"]]])
                self.permissions.removeValue(forKey: id)
                self.lastHeard = Self.uptime
                self.answered()
                self.settle(permission, text: "Declined", outcome: .init(kind: .decline, title: "Declined", source: .user))
                self.onEvent(.status(self.permissions.isEmpty && self.elicitations.isEmpty ? (self.busy ? .working : .idle) : .waiting))
                return
            }
            guard let choice else {
                throw AgentRuntimeError(allow && always ? "This request can only be allowed once." : "\(self.name) didn't offer that choice.")
            }
            try self.resolve(id, decision: choice.id)
        }
    }

    func answer(request id: String, answers: [String: [String]], cancelled: Bool) async throws {
        try await perform {
            if self.settledRequests.contains(id), self.elicitations[id] == nil { return }
            guard self.elicitations[id] != nil else { throw AgentRuntimeError("This question is no longer pending.") }
            try self.resolveElicitation(id, decision: cancelled ? "cancel" : "accept", answers: cancelled ? nil : answers)
        }
    }

    func decide(request id: String, decision: String, answers: [String: [String]]?) async throws {
        try await perform {
            if self.settledRequests.contains(id), self.permissions[id] == nil, self.elicitations[id] == nil { return }
            if let elicitation = self.elicitations[id] {
                guard elicitation.presentation.request.decision(decision) != nil else {
                    throw AgentRuntimeError("That option isn't offered for this request.")
                }
                try self.resolveElicitation(id, decision: decision, answers: answers)
                return
            }
            guard self.permissions[id]?.request.decision(decision) != nil else {
                throw AgentRuntimeError(self.permissions[id] == nil ? "This request is no longer pending." : "That option isn't offered for this request.")
            }
            try self.resolve(id, decision: decision)
        }
    }

    func setAlwaysAllowed(_ tools: Set<String>) async throws {}

    /// The conversation's standing approvals for this agent: Tab's own command grants.
    /// Whole-tool grants don't apply to ACP agents.
    func setApprovalGrants(_ grants: [AgentApprovalGrant]) async throws {
        try await perform {
            self.approvalGrants = grants.filter { $0.tool == AgentRuntime.codexCommandTool && $0.rule != nil }
        }
    }

    /// The transcript item of an ACP tool call, by its `toolCallId`.
    private func toolItemID(_ toolCallID: Any?) -> String? {
        guard let id = toolCallID as? String, !id.isEmpty, id.utf8.count <= 1000 else { return nil }
        return updates.itemID(forToolCall: id)
    }

    /// An ACP elicitation, `elicitation/create` or the `session/elicitation` early Antigravity
    /// builds send, such as Antigravity's questions or an MCP server's form or link.
    private func presentElicitation(wireID: Any, method: String, params: [String: Any]) throws {
        let key = "acp-elicitation:" + agentRuntimeID(wireID)
        var params = params
        var fold: AcpElicitationFold?
        if let style = quirks.elicitationFold, let folded = AcpElicitationFold.fold(params, style: style) {
            params = folded.params
            fold = folded.fold
        }
        let origin = AgentRequestOrigin(providerRequestID: agentRuntimeID(wireID),
                                        numericID: wireID is NSNumber ? true : nil, threadID: sessionID)
        var presentation: AgentProviderRequests.Presented
        do {
            presentation = try AgentProviderRequests.acpElicitation(params, providerName: name, origin: origin)
            // A tool call's elicitation names its tool row.
            presentation.request.toolItemID = toolItemID(params["toolCallId"])
        } catch {
            try write(["jsonrpc": "2.0", "id": wireID, "result": AcpWire.elicitationResult(method: method, ["action": "cancel"])])
            onEvent(.item(AgentChatItem(kind: .notice, text: "\(name) sent a prompt Tab can't show (\(error.localizedDescription)), so it was dismissed.")))
            return
        }
        let row: AgentChatItem
        if let form = presentation.form {
            let summary = presentation.request.summary ?? "Questions for you"
            row = AgentChatItem(id: key, kind: .approval, text: summary, isComplete: false,
                                workContext: .init(providerTurnID: updates.turnID, requestKind: "elicitation"),
                                questionnaire: form, approval: presentation.request)
        } else {
            let summary = presentation.request.summary ?? "Respond to \(name)"
            row = AgentChatItem(id: key, kind: .approval, text: summary, isComplete: false,
                                workContext: .init(providerTurnID: updates.turnID, requestKind: "elicitation"),
                                approval: presentation.request)
        }
        elicitations[key] = Elicitation(wireID: wireID, row: row, presentation: presentation, method: method, fold: fold)
        onEvent(.item(row))
        onEvent(.status(.waiting))
        touchHoldIfHeld()
    }

    private func resolveElicitation(_ id: String, decision: String, answers: [String: [String]]?) throws {
        guard let elicitation = elicitations[id],
              let choice = elicitation.presentation.request.decision(decision),
              let action = elicitation.presentation.offered[decision] else {
            throw AgentRuntimeError("That option isn't offered for this request.")
        }
        var result: [String: Any] = ["action": action]
        if choice.kind == .submit {
            guard let form = elicitation.presentation.form else { throw AgentRuntimeError("This request has no form.") }
            let submitted = answers ?? [:]
            do { try form.validate(answers: submitted, cancelled: false) } catch {
                throw AgentRuntimeError("Answer each required question first.")
            }
            result["content"] = try AgentProviderRequests.elicitationContent(submitted, fields: elicitation.presentation.fields)
            if let fold = elicitation.fold {
                guard let mapped = fold.respond(result["content"] as? [String: Any] ?? [:]) else {
                    throw AgentRuntimeError("Answer each question first.")
                }
                result["content"] = mapped
            }
        }
        elicitations.removeValue(forKey: id)
        if let options = elicitation.permissionOptions {
            // An Antigravity question answers its permission request with the chosen option.
            let chosen = (result["content"] as? [String: Any])?["answer"] as? String
            if choice.kind == .submit, let chosen, options[chosen] != nil {
                try write(["jsonrpc": "2.0", "id": elicitation.wireID, "result": ["outcome": ["outcome": "selected", "optionId": chosen]]])
            } else {
                try write(["jsonrpc": "2.0", "id": elicitation.wireID, "result": elicitation.cancelResult])
            }
        } else {
            try write(["jsonrpc": "2.0", "id": elicitation.wireID, "result": AcpWire.elicitationResult(method: elicitation.method, result)])
        }
        lastHeard = Self.uptime
        answered()
        var row = elicitation.row
        row.text = AgentProviderRequests.outcomeText(choice.kind, title: choice.title)
        row.isComplete = true
        row.approval?.outcome = .init(decision: choice.id, kind: choice.kind, title: choice.title, source: .user)
        if settledRequests.count > 512 { settledRequests.removeAll() }
        settledRequests.insert(row.id)
        onEvent(.item(row))
        onEvent(.status(permissions.isEmpty && elicitations.isEmpty ? (busy ? .working : .idle) : .waiting))
    }

    /// The one-time Decline Tab adds when the agent offers no one-time rejection.
    static let declineOnce = "tab.declineOnce"

    private func resolve(_ id: String, decision: String, automatic: Bool = false) throws {
        guard let permission = permissions[id], let choice = permission.request.decision(decision) else {
            throw AgentRuntimeError("That option isn't offered for this request.")
        }
        if decision == Self.declineOnce {
            permissions.removeValue(forKey: id)
            try write(["jsonrpc": "2.0", "id": permission.wireID, "result": ["outcome": ["outcome": "cancelled"]]])
            lastHeard = Self.uptime
            answered()
            settle(permission, text: "Declined", outcome: .init(decision: choice.id, kind: choice.kind, title: choice.title,
                                                                 source: automatic ? .automatic : .user))
            onEvent(.status(permissions.isEmpty && elicitations.isEmpty ? (busy ? .working : .idle) : .waiting))
            return
        }
        // A standing allow is never sent: the agent is answered once, and the grant stays in
        // the server, where choosing Ask ends it.
        var sent = decision, held: AgentApprovalGrant?
        if choice.kind == .allowForSession || choice.kind == .allowAlways {
            guard let once = Self.automaticAllow(permission.request) else {
                throw AgentRuntimeError("\(name) can only be allowed once here, and it offered no one-time allow.")
            }
            sent = once.id
            held = permission.heldGrant
        }
        permissions.removeValue(forKey: id)
        try write(["jsonrpc": "2.0", "id": permission.wireID, "result": ["outcome": ["outcome": "selected", "optionId": sent]]])
        if choice.kind.allows {
            // A command the person or Tab allowed may then run once in Tab's terminals, and an
            // edit write its files, this turn; a standing allow is Tab's grant, kept apart.
            if permission.toolKind == "execute" {
                if executeApprovals.count >= 64 { executeApprovals.removeFirst() }
                executeApprovals.append(ClientApproval(turn: updates.turnID, command: permission.command))
            } else if ["edit", "delete", "move"].contains(permission.toolKind ?? "") {
                if editApprovals.count >= 64 { editApprovals.removeFirst() }
                editApprovals.append(ClientApproval(turn: updates.turnID, paths: permission.paths))
            }
        }
        lastHeard = Self.uptime
        answered()
        let text = automatic ? "Automatically approved" : AgentProviderRequests.outcomeText(choice.kind, title: choice.title)
        settle(permission, text: text, outcome: .init(decision: choice.id, kind: choice.kind, title: choice.title,
                                                       source: automatic ? .automatic : .user))
        if let held { try grant(held) }
        onEvent(.status(permissions.isEmpty && elicitations.isEmpty ? (busy ? .working : .idle) : .waiting))
    }

    /// Keeps `grant`, says so, and answers the pending requests it covers.
    private func grant(_ grant: AgentApprovalGrant) throws {
        if !approvalGrants.contains(grant) { approvalGrants.append(grant) }
        onEvent(.approvalGrant(grant))
        onEvent(.item(AgentChatItem(kind: .notice, text: "Allowed \(grant.summary) for the rest of this conversation.")))
        for id in permissions.keys.sorted() {
            guard let permission = permissions[id], allowsByGrantOrAccess(permission),
                  let choice = Self.automaticAllow(permission.request) else { continue }
            try resolve(id, decision: choice.id, automatic: true)
        }
    }

    /// Answers every pending request `cancelled`, as the protocol asks when a turn ends or stops.
    private func cancelPermissions(reason: String) {
        for id in permissions.keys.sorted() {
            guard let permission = permissions.removeValue(forKey: id) else { continue }
            try? write(["jsonrpc": "2.0", "id": permission.wireID, "result": ["outcome": ["outcome": "cancelled"]]])
            settle(permission, text: "No longer pending", outcome: .init(title: reason, source: .expired))
        }
        for id in elicitations.keys.sorted() {
            guard let elicitation = elicitations.removeValue(forKey: id) else { continue }
            try? write(["jsonrpc": "2.0", "id": elicitation.wireID, "result": elicitation.cancelResult])
            var row = elicitation.row
            row.text = "No longer pending"
            row.isComplete = true
            row.approval?.outcome = .init(title: reason, source: .expired)
            if settledRequests.count > 512 { settledRequests.removeAll() }
            settledRequests.insert(row.id)
            onEvent(.item(row))
        }
    }

    /// The agent withdrew a request it asked, with `$/cancel_request`: its card ends unanswered,
    /// and the request is answered `-32800`, as the protocol asks. Others are ignored.
    private func withdraw(request wireID: Any) throws {
        let id = agentRuntimeID(wireID)
        let cancelled: [String: Any] = ["code": -32800, "message": "Request cancelled"]
        if let permission = permissions.removeValue(forKey: "acp-permission:" + id) {
            try write(["jsonrpc": "2.0", "id": permission.wireID, "error": cancelled])
            settle(permission, text: "No longer pending", outcome: .init(title: "Withdrawn by \(name)", source: .expired))
        } else if let elicitation = elicitations.removeValue(forKey: "acp-elicitation:" + id) {
            try write(["jsonrpc": "2.0", "id": elicitation.wireID, "error": cancelled])
            var row = elicitation.row
            row.text = "No longer pending"
            row.isComplete = true
            row.approval?.outcome = .init(title: "Withdrawn by \(name)", source: .expired)
            if settledRequests.count > 512 { settledRequests.removeAll() }
            settledRequests.insert(row.id)
            onEvent(.item(row))
        } else {
            return
        }
        touchHoldIfHeld()
        onEvent(.status(permissions.isEmpty && elicitations.isEmpty ? (busy ? .working : .idle) : .waiting))
    }

    private func settle(_ permission: Permission, text: String, outcome: AgentApprovalRequest.Outcome) {
        var row = permission.row
        row.text = text
        row.isComplete = true
        row.approval?.outcome = outcome
        if settledRequests.count > 512 { settledRequests.removeAll() }
        settledRequests.insert(row.id)
        onEvent(.item(row))
    }

    // MARK: Antigravity's questions

    /// Antigravity's older builds ask a question as a permission request whose call is named
    /// `interaction_…`: its options are the answers, not approvals.
    static func isAntigravityQuestion(_ params: [String: Any]) -> Bool {
        ((params["toolCall"] as? [String: Any])?["toolCallId"] as? String)?.hasPrefix("interaction_") == true
    }

    /// Shows such a question as one with a choice of its options; the answer selects one.
    private func presentQuestion(wireID: Any, params: [String: Any]) throws {
        let tool = params["toolCall"] as? [String: Any] ?? [:]
        var choices: [[String: Any]] = []
        var options: [String: String] = [:]
        for option in params["options"] as? [[String: Any]] ?? [] {
            guard let id = option["optionId"] as? String, !id.trimmingCharacters(in: .whitespaces).isEmpty, options[id] == nil,
                  choices.count < 64 else { continue }
            let label = (option["name"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? id
            options[id] = label
            choices.append(["const": id, "title": String(label.prefix(256))])
        }
        guard !choices.isEmpty else {
            try write(["jsonrpc": "2.0", "id": wireID, "result": ["outcome": ["outcome": "cancelled"]]])
            return
        }
        let question = (tool["title"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            ?? "Choose an option."
        let form: [String: Any] = ["mode": "form", "message": String(question.prefix(2000)),
                                   "requestedSchema": ["type": "object", "required": ["answer"],
                                                       "properties": ["answer": ["type": "string", "title": String(question.prefix(2000)),
                                                                                 "oneOf": choices]]]]
        try presentElicitation(wireID: wireID, method: "session/request_permission", params: form)
        elicitations["acp-elicitation:" + agentRuntimeID(wireID)]?.permissionOptions = options
    }

    // MARK: Files and commands the agent asks Tab for

    /// The folders the agent may read in: the conversation's, and its attachments'. It writes
    /// only in the conversation's.
    private var fileRoots: [String] { [directory] + attachmentRoots.sorted() }

    private func serveFile(wireID: Any, method: String, params: [String: Any]) throws {
        let path = params["path"] as? String ?? ""
        do {
            if method == "fs/read_text_file" {
                let line = (params["line"] as? NSNumber)?.intValue, limit = (params["limit"] as? NSNumber)?.intValue
                let content: String
                do {
                    content = try AcpClientFiles.read(path: path, line: line, limit: limit, cwd: directory, roots: fileRoots)
                } catch {
                    if provider == .antigravity { _ = readRepair.attempted(path: path, served: false) }
                    throw error
                }
                try write(["jsonrpc": "2.0", "id": wireID, "result": ["content": content]])
                if provider == .antigravity, let callID = readRepair.attempted(path: path, served: true) {
                    // The read a subagent asked for was served: its call is done, whatever agy says next.
                    receiveRepaired(callID)
                }
            } else {
                // Attachments' folders are read, never written.
                let real = try AcpClientFiles.resolve(path, cwd: directory, roots: [directory])
                if accessMode != .fullAccess {
                    guard !AgentPermissionRequests.editsProtectedPath(real, in: directory, protecting: .standard),
                          !AgentPermissionRequests.editsProtectedPath(path, in: directory, protecting: .standard) else {
                        throw AcpClientFiles.Failure.invalid("'\(path)' is a protected file only you can change.")
                    }
                }
                guard allowsClientWrite(real) else {
                    throw AcpClientFiles.Failure.invalid("\(name) can write '\(path)' only once you allow that edit, or in Full access.")
                }
                guard let content = params["content"] as? String else { throw AcpClientFiles.Failure.invalid("The write has no content.") }
                try AcpClientFiles.write(path: path, content: content, cwd: directory, roots: [directory])
                try write(["jsonrpc": "2.0", "id": wireID, "result": [String: Any]()])
            }
        } catch let failure as AcpClientFiles.Failure {
            try write(["jsonrpc": "2.0", "id": wireID, "error": failure.rpc])
        }
    }

    /// Marks a client read Tab served as completed in the transcript.
    private func receiveRepaired(_ callID: String) {
        guard sessionID != nil else { return }
        updates.receive(["sessionUpdate": "tool_call_update", "toolCallId": callID, "status": "completed"])
    }

    /// Whether the agent may write file `real`, resolved inside the conversation's folder,
    /// without asking: in Full access, or once an edit of it was allowed this turn. An allowed
    /// edit that named no file allows one write.
    func allowsClientWrite(_ real: String) -> Bool {
        if accessMode == .fullAccess { return true }
        guard busy else { return false }
        if editApprovals.contains(where: { $0.turn == updates.turnID && $0.paths.contains(real) }) { return true }
        if let index = editApprovals.firstIndex(where: { $0.turn == updates.turnID && $0.paths.isEmpty }) {
            editApprovals.remove(at: index)
            return true
        }
        return false
    }

    /// The ways `command` with `args` may read as the command an approval named: the whole
    /// line, shell source as sent, or the script a shell's `-c` runs.
    static func commandForms(_ command: String, args: [String]) -> [String] {
        var forms = [([command] + args).joined(separator: " "), command]
        if args.count == 2, ["-c", "-lc", "-ic"].contains(args[0]),
           ["sh", "bash", "zsh", "dash"].contains((command as NSString).lastPathComponent) {
            forms.append(args[1])
        }
        return forms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Whether the agent may start `command` with `args` in Tab's terminals: any in Full
    /// access, else one the person allowed this turn (used once), or one a standing grant covers
    /// short of protected paths.
    func allowsClientCommand(_ command: String, args: [String]) -> Bool {
        if accessMode == .fullAccess { return true }
        let forms = Self.commandForms(command, args: args)
        let protected = forms.contains { AgentProtectedPaths.standard.named(inCommand: $0) }
        if busy, let index = executeApprovals.firstIndex(where: { approval in
            approval.turn == updates.turnID
                && approval.command.map { approved in
                    forms.contains(approved.trimmingCharacters(in: .whitespacesAndNewlines))
                } ?? !protected
        }) {
            executeApprovals.remove(at: index)
            return true
        }
        guard !protected else { return false }
        return forms.contains { form in approvalGrants.contains { $0.covers(tool: AgentRuntime.codexCommandTool, subject: form) } }
    }

    private func serveTerminal(wireID: Any, method: String, params: [String: Any]) throws {
        guard let terminals else { throw AgentRuntimeError("\(name) has no terminals.") }
        let session = params["sessionId"] as? String ?? sessionID ?? ""
        let id = params["terminalId"] as? String ?? ""
        do {
            switch method {
            case "terminal/create":
                let command = params["command"] as? String ?? ""
                let args = (params["args"] as? [Any] ?? []).compactMap { $0 as? String }
                guard allowsClientCommand(command, args: args) else {
                    throw AcpClientFiles.Failure.internalError("Tab runs a command for \(name) only once that command was allowed.")
                }
                let env = (params["env"] as? [[String: Any]] ?? []).compactMap { entry -> (String, String)? in
                    guard let name = entry["name"] as? String, let value = entry["value"] as? String else { return nil }
                    return (name, value)
                }
                let created = try terminals.create(session: session, command: command, args: args, env: env, cwd: params["cwd"] as? String,
                                                   outputByteLimit: (params["outputByteLimit"] as? NSNumber)?.intValue)
                try write(["jsonrpc": "2.0", "id": wireID, "result": ["terminalId": created]])
            case "terminal/output":
                let snapshot = try terminals.output(session: session, terminal: id)
                var result: [String: Any] = ["output": snapshot.output, "truncated": snapshot.truncated]
                if let status = snapshot.exitStatus { result["exitStatus"] = status.json }
                try write(["jsonrpc": "2.0", "id": wireID, "result": result])
            case "terminal/wait_for_exit":
                try terminals.waitForExit(session: session, terminal: id) { [weak self] status in
                    try? self?.write(["jsonrpc": "2.0", "id": wireID, "result": status.json])
                }
            case "terminal/kill":
                try terminals.kill(session: session, terminal: id)
                try write(["jsonrpc": "2.0", "id": wireID, "result": [String: Any]()])
            default:
                try terminals.release(session: session, terminal: id)
                try write(["jsonrpc": "2.0", "id": wireID, "result": [String: Any]()])
            }
        } catch let failure as AcpClientFiles.Failure {
            try write(["jsonrpc": "2.0", "id": wireID, "error": failure.rpc])
        }
    }

    // MARK: Protocol

    private func receive(_ data: Data) {
        guard !closed, !failed else { return }
        // Text an agent damaged, such as half an emoji, is repaired rather than the message lost.
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                ?? AgentProviderJSON.repaired(data).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) else {
            // Some agents log to stdout before they start; only JSON is protocol. A sign-in link
            // means the agent wants a browser sign-in, which belongs in its own terminal.
            if AcpAuthentication.asksForBrowser(data) {
                let config = launch.provider ?? .builtIn(provider)
                fail("\(name) isn't signed in. \(AgentProviderStore.signInMessage(config))")
            }
            return
        }
        lastHeard = Self.uptime
        let method = message["method"] as? String
        if method == nil, let wireID = message["id"] {
            guard let completion = pending.removeValue(forKey: agentRuntimeID(wireID)) else { return }
            if let error = message["error"] as? [String: Any] {
                completion(.failure(AcpError(error)))
            } else {
                completion(.success(message["result"] ?? NSNull()))
            }
            return
        }
        guard let method else { return }
        let params = message["params"] as? [String: Any] ?? [:]
        if let wireID = message["id"] {
            do {
                switch method {
                case "session/request_permission":
                    var params = AcpWire.normalizePermission(params, requestID: agentRuntimeID(wireID))
                    // Devin offers `plan_bypass`, which would leave Tab's plan mode behind.
                    if let options = params["options"] as? [[String: Any]] { params["options"] = quirks.answerableOptions(options) }
                    if provider == .antigravity, Self.isAntigravityQuestion(params) {
                        try presentQuestion(wireID: wireID, params: params)
                    } else {
                        try presentPermission(wireID: wireID, params: params)
                    }
                case _ where AcpWire.elicitationMethods.contains(method):
                    try presentElicitation(wireID: wireID, method: method, params: params)
                case "fs/read_text_file", "fs/write_text_file":
                    try serveFile(wireID: wireID, method: method, params: params)
                case "terminal/create", "terminal/output", "terminal/wait_for_exit", "terminal/kill", "terminal/release":
                    try serveTerminal(wireID: wireID, method: method, params: params)
                case _ where AcpMcpBridge.methods.contains(method):
                    try serveMcp(wireID: wireID, method: method, params: params)
                default:
                    try write(["jsonrpc": "2.0", "id": wireID, "error": ["code": -32601, "message": "Tab does not support \(method)."]])
                }
            } catch { fail("Couldn't answer \(name): \(error.localizedDescription)") }
            return
        }
        switch method {
        case "$/cancel_request":
            guard let requestID = params["requestId"] else { return }
            do { try withdraw(request: requestID) } catch { fail("Couldn't answer \(name): \(error.localizedDescription)") }
            return
        case "elicitation/complete":
            // Completes a URL elicitation, which Tab doesn't advertise, so the ID is unknown
            // and ignored, as the protocol asks.
            return
        case "session/update":
            break
        case AcpCopilot.sessionEventMethod:
            noteCopilotEvent(params)
            return
        case AcpMistralVibe.retryingMethod:
            // Vibe retries a model request by itself; the turn shows it waits.
            if busy {
                vibeRetrying = true
                onEvent(.activity(AcpMistralVibe.retrying(params)))
            }
            return
        default:
            return
        }
        guard let raw = params["update"] as? [String: Any] else { return }
        if let id = params["sessionId"] as? String, let sessionID, id != sessionID { return }
        var update = AcpWire.normalizeUpdate(raw, generation: generation)
        let kind = update["sessionUpdate"] as? String ?? ""
        if provider == .kiro { noteKiro(update) }
        if kind == "state_update" {
            // A v2 agent's prompt ends when its session goes idle.
            if update["state"] as? String == "idle", let generation = awaitingIdle {
                awaitingIdle = nil
                if let error = update["error"] as? [String: Any] {
                    finishTurn(.failure(AcpError(error)), generation: generation)
                } else {
                    var response: [String: Any] = ["stopReason": update["stopReason"] as? String ?? "end_turn"]
                    if let usage = update["usage"] { response["usage"] = usage }
                    finishTurn(.success(response), generation: generation)
                }
            }
            return
        }
        if kind == "session_info_update" {
            // Omitted leaves the title alone; null clears it.
            guard update.keys.contains("title") else { return }
            let title = (update["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            onEvent(.sessionTitle(title.flatMap { $0.isEmpty ? nil : String($0.prefix(256)) }))
            return
        }
        guard sessionID != nil else {
            // The session's mode, options and commands, sent before it started, are kept for it.
            if Self.startupKinds.contains(kind) {
                if startupUpdates.count >= 64 { startupUpdates.removeFirst() }
                startupUpdates.append((params["sessionId"] as? String, update))
            }
            // A session being loaded replays its history, which the transcript already holds.
            noteReplayActivity()
            return
        }
        if kind.hasPrefix("tool_call"), !AcpSessionUpdates.decodes(update) {
            // A tool call Tab can't read could be anything: nothing more is allowed by itself.
            updates.undecodableToolCall = true
            ServerLog.error("\(self.name) sent a tool call update Tab can't read")
        }
        if provider == .kiro {
            guard let kept = routeKiro(update) else { return }
            update = kept
        }
        if provider == .acp {
            guard let kept = routeFlavor(update) else { return }
            update = kept
        }
        if provider == .antigravity, kind == "tool_call" || kind == "tool_call_update" {
            update = readRepair.repair(update)
        }
        switch kind {
        case "available_commands_update", "usage_update":
            updates.receive(update)
            // The end of a reply on a held turn starts its short quiet spell.
            if kind == "usage_update", busy, promptSettled { touchHold() }
        case "current_mode_update", "config_option_update":
            applySessionState(update)
        default:
            if !busy {
                if Self.startsWork.contains(kind) {
                    // What trails a stopped prompt, or updates a tool an ended turn settled,
                    // is left over from that turn rather than work the agent began by itself.
                    if updates.isLateUpdate(update) { return }
                    if let cancelledAt, Date().timeIntervalSince(cancelledAt) < cancelGrace { return }
                    beginAgentTurn()
                } else if !Self.showsBetweenTurns.contains(kind) {
                    return
                }
            }
            if busy, ["agent_message_chunk", "agent_message", "tool_call", "tool_call_update", "tool_call_content_chunk"].contains(kind) {
                promptProgressed = true
            }
            updates.receive(update)
            if kind == "tool_call" || kind == "tool_call_update" { noteChildLaunch(update) }
            if provider == .kiro, kind == "tool_call" || kind == "tool_call_update", let callID = update["toolCallId"] as? String,
               kiroSubagents.noteLaunch(update, itemID: updates.itemID(forToolCall: callID)) {
                onEvent(.subagents(kiroSubagents.subagents()))
            }
            if promptSettled { touchHold() }
        }
    }

    /// Updates that mean the agent works, so one arriving between turns begins a turn of its own.
    private static let startsWork: Set<String> = ["agent_message_chunk", "agent_thought_chunk", "tool_call", "tool_call_update",
                                                  "plan", "plan_update", "agent_message", "agent_thought", "tool_call_content_chunk"]
    /// Updates that show between turns without beginning one: live notices, which may come at
    /// any time, compactions and plan removals.
    private static let showsBetweenTurns: Set<String> = ["notice", "compaction_update", "compaction_summary_chunk", "plan_removed",
                                                         "terminal_update", "terminal_output_chunk"]

    /// The agent left plan mode by itself, as when the user approves its plan.
    private func agentChangedMode() {
        guard let plan = options.planMode, let mode = options.mode else { return }
        let inPlan = mode == plan
        guard inPlan != planMode else { return }
        planMode = inPlan
        onEvent(.planMode(inPlan))
    }

    private func perform(_ action: @escaping () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    guard !self.closed, !self.failed else { throw AgentRuntimeError("Agent is not running.") }
                    try action()
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func write(_ message: [String: Any]) throws {
        guard let process, !closed, !failed else { throw AgentRuntimeError("Agent process is not running.") }
        try process.write(message)
    }

    private func notify(_ method: String, params: [String: Any]) throws {
        try write(["jsonrpc": "2.0", "method": method, "params": params])
    }

    /// Sends a request and returns its ID; `timeout` nil waits as long as it takes, as a prompt does.
    @discardableResult
    private func request(_ method: String, params: [String: Any], timeout: TimeInterval? = 0,
                         completion: @escaping (Result<Any, Error>) -> Void) throws -> String {
        sequence += 1
        let id = String(sequence)
        let wire = AcpWire.request(method, params: params, generation: generation)
        try write(["jsonrpc": "2.0", "id": sequence, "method": wire.method, "params": wire.params])
        pending[id] = completion
        guard let wait = timeout.map({ $0 == 0 ? requestTimeout : $0 }) else { return id }
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, let completion = self.pending.removeValue(forKey: id) else { return }
            completion(.failure(AgentRuntimeError("\(self.name) timed out responding to \(method). Check that it is signed in and up to date in Settings › Agents.")))
        }
        return id
    }

    private func resolvePending(_ error: Error) {
        let completions = Array(pending.values)
        pending.removeAll()
        for completion in completions { completion(.failure(error)) }
    }

    /// How long a stopped agent that closes sessions gets to close this one before its process
    /// is stopped; tests shorten it.
    var sessionCloseGrace: TimeInterval = 0.5

    /// Stops the agent. One that advertises `session/close` is told first, so it frees the
    /// session; unless `promptly`, as for a host about to exit, it gets `sessionCloseGrace` to.
    @discardableResult
    private func close(promptly: Bool = false) -> Bool {
        guard !closed else { return false }
        closed = true
        cancelPermissions(reason: "The agent stopped")
        terminals?.disposeAll()
        mcpBridge?.disposeAll()
        let sessions = (initialized?["agentCapabilities"] as? [String: Any])?["sessionCapabilities"] as? [String: Any]
        var closing = false
        if let sessionID, Self.advertises(sessions?["close"]), let process, process.isRunning {
            // Fire and forget: nothing waits for the answer. The input then closes, which an
            // agent may exit on once it closed the session, and the process stops regardless
            // once the grace is over: here, or for `terminate`, by its caller.
            sequence += 1
            try? process.write(["jsonrpc": "2.0", "id": sequence, "method": "session/close", "params": ["sessionId": sessionID]])
            process.closeInput()
            closing = true
            if !promptly {
                // Kept alive meanwhile: releasing the runtime would stop its process at once.
                queue.asyncAfter(deadline: .now() + sessionCloseGrace) { withExtendedLifetime(self) { process.stop() } }
            }
        } else {
            process?.stop()
        }
        resolvePending(AgentRuntimeError("Agent stopped."))
        onEvent(.status(.closed))
        return closing
    }

    private func fail(_ message: String) {
        fail(AgentFailureClassifier.classify(message, provider: name))
    }

    /// Fails with what the agent's error says, by its code where it has one.
    private func fail(_ error: Error) {
        fail(AgentFailureClassifier.acp(error, provider: name))
    }

    private func fail(_ failure: AgentTurnFailure) {
        guard !failed, !closed else { return }
        cancelPermissions(reason: "The agent stopped")
        failed = true
        busy = false
        terminals?.disposeAll()
        mcpBridge?.disposeAll()
        process?.stop()
        onEvent(.runtimeFailed(failure))
        onEvent(.status(.failed))
        resolvePending(AgentFailureError(failure: failure))
    }

    deinit {
        process?.stop()
    }
}

// MARK: - Kiro

extension AcpAgentRuntime {
    /// Forgets what belonged to the previous session.
    fileprivate func resetKiroSession() {
        guard provider == .kiro else { return }
        kiroAutopilot = nil
        kiroCloudConfig = KiroCloudConfigFilter()
        kiroSteeringNotes = KiroSteeringNoteFilter()
        kiroSteers.removeAll()
        kiroAdvert = nil
    }

    /// Kiro's options, in the order it needs them: the agent first, since switching agents
    /// applies the agent's own model; then the model, written even before Kiro advertises
    /// it, which it does only after `session/new`; then, once Kiro advertises the written
    /// model, its reasoning level, which Kiro resets on a model change. `autopilot` goes
    /// first of all, so the session's posture holds whatever else fails.
    fileprivate func selectKiro(_ model: String?, _ effort: AgentReasoningEffort?,
                                completion: @escaping (Result<Void, Error>) -> Void) {
        let agent: String?
        if planMode {
            guard let plan = options.planMode else {
                return completion(.failure(AgentRuntimeError("\(name) has no plan agent. Turn Plan off to send.")))
            }
            agent = plan
        } else {
            agent = initialMode
        }
        let autopilot = KiroAcp.autopilot(accessMode)
        if kiroAutopilot == nil, options.configOptions.first(where: { $0.id == KiroAcp.autopilotConfigID })?.current == autopilot {
            kiroAutopilot = autopilot
        }
        let fail = { (error: Error) in completion(.failure(error)) }
        let writeAutopilot = { (next: @escaping () -> Void) in
            guard self.kiroAutopilot != autopilot else { return next() }
            self.writeKiro(KiroAcp.autopilotConfigID, autopilot) { result in
                if case .failure(let error) = result { return fail(error) }
                self.kiroAutopilot = autopilot
                next()
            }
        }
        let writeAgent = { (next: @escaping (Bool) -> Void) in
            guard let agent, let option = self.options.option(KiroAcp.agentConfigID), option.current != agent,
                  option.choices.contains(where: { $0.id == agent }) else { return next(false) }
            self.writeKiro(option.id, agent) { result in
                if case .failure(let error) = result { return fail(error) }
                next(true)
            }
        }
        let writeModel = { (switched: Bool, next: @escaping (String?) -> Void) in
            let chosen = model?.trimmingCharacters(in: .whitespaces)
            let requested = chosen.flatMap { $0.isEmpty || $0 == "default" ? nil : $0 } ?? (switched ? self.initialModel : nil)
            guard let requested, requested != self.options.model else { return next(nil) }
            // Unlisted IDs go too: Kiro lists its models late and fails a prompt on one it lacks.
            self.writeKiro(self.options.option(KiroAcp.modelConfigID)?.id ?? KiroAcp.modelConfigID, requested) { result in
                if case .failure(let error) = result { return fail(error) }
                next(requested)
            }
        }
        let writeEffort = { (written: String?, next: @escaping () -> Void) in
            guard let target = effort?.rawValue else { return next() }
            self.awaitKiroAdvert(model: written) {
                guard let option = self.options.effortOption, option.current != target,
                      option.choices.contains(where: { $0.id == target }) else { return next() }
                self.writeKiro(option.id, target) { result in
                    // A level Kiro refuses keeps its own rather than failing the turn.
                    if case .failure(let error) = result { ServerLog.info("Kiro refused the reasoning level: \(error.localizedDescription)") }
                    next()
                }
            }
        }
        writeAutopilot {
            writeAgent { switched in
                writeModel(switched) { written in
                    writeEffort(written) {
                        if let model = self.options.model { self.onEvent(.resolvedModel(model)) }
                        completion(.success(()))
                    }
                }
            }
        }
    }

    /// Writes one of Kiro's session options. A model write's current value is left for Kiro
    /// to advertise, so the effort write can tell the new model's levels from the old one's.
    private func writeKiro(_ id: String, _ value: String, _ done: @escaping (Result<Void, Error>) -> Void) {
        guard let sessionID else { return done(.failure(AgentRuntimeError("\(name) has no session."))) }
        do {
            try request("session/set_config_option", params: ["sessionId": sessionID, "configId": id, "value": value]) { result in
                switch result {
                case .success(let response):
                    if let response = response as? [String: Any], response["configOptions"] != nil {
                        self.options.update(response)
                        self.kiroOptionsChanged()
                    } else if id != KiroAcp.modelConfigID, let index = self.options.configOptions.firstIndex(where: { $0.id == id }) {
                        self.options.configOptions[index].current = value
                    }
                    done(.success(()))
                case .failure(let error):
                    done(.failure(error))
                }
            }
        } catch { done(.failure(error)) }
    }

    /// Goes on once Kiro advertises `model` (or, with none written, any model), or after
    /// `kiroModelAdvertBound` without it.
    private func awaitKiroAdvert(model: String?, _ done: @escaping () -> Void) {
        if kiroAdvertised(model) { return done() }
        kiroAdvertGeneration += 1
        let generation = kiroAdvertGeneration
        kiroAdvert = (model, done)
        queue.asyncAfter(deadline: .now() + kiroModelAdvertBound) { [weak self] in
            guard let self, self.kiroAdvertGeneration == generation, let waiting = self.kiroAdvert else { return }
            self.kiroAdvert = nil
            ServerLog.info("Kiro did not advertise the model's reasoning levels in time; keeping its own")
            waiting.done()
        }
    }

    private func kiroAdvertised(_ model: String?) -> Bool {
        guard let model else { return options.option(KiroAcp.modelConfigID) != nil }
        return options.model == model
    }

    /// Kiro advertised options: an effort write waiting on them goes on, and a session whose
    /// agent wasn't known when it opened keeps the one it has.
    fileprivate func kiroOptionsChanged() {
        if initialMode == nil, let mode = options.mode, mode != options.planMode { initialMode = mode }
        if let waiting = kiroAdvert, kiroAdvertised(waiting.model) {
            kiroAdvert = nil
            waiting.done()
        }
    }

    /// Notes what any of Kiro's updates says about the turn: its prompt started, a steer
    /// reached the model, or the ID Kiro gave the prompt, where a fork can begin.
    fileprivate func noteKiro(_ update: [String: Any]) {
        if KiroAcp.isPromptActivity(update) {
            kiroPromptStarted = true
            if kiroCancelPending { sendKiroCancel() }
        }
        kiroSteeringNotes.note(update)
        if let id = KiroAcp.userMessageID(update) { onEvent(.providerMessage(id)) }
        if let steer = KiroAcp.injectedSteerID(update), kiroSteers.remove(steer) != nil {
            // What Kiro says next answers the steer.
            updates.breakOpenChunks()
        }
    }

    /// The update as the transcript takes it, or nil when it isn't shown there: Kiro's own
    /// cloud-config fetch, or a sub-agent's step, which goes to that agent's steps.
    fileprivate func routeKiro(_ update: [String: Any]) -> [String: Any]? {
        if kiroCloudConfig.drops(update) { return nil }
        if let subtask = KiroAcp.subtaskID(update) {
            if let (toolUseID, items) = kiroSubagents.route(update, subtask: subtask) {
                onEvent(.subagentSteps(toolUseID: toolUseID, items: items))
                onEvent(.subagents(kiroSubagents.subagents()))
            }
            if busy, promptSettled { touchHold() }
            return nil
        }
        guard update["sessionUpdate"] as? String == "agent_message_chunk",
              var content = update["content"] as? [String: Any], content["type"] as? String == "text",
              let text = content["text"] as? String else { return update }
        var update = update
        content["text"] = kiroSteeringNotes.filter(text)
        update["content"] = content
        return update
    }

    /// Sends Kiro's stop once it started the prompt, or after `kiroCancelHold` regardless.
    fileprivate func holdKiroCancel() {
        kiroCancelPending = true
        let generation = promptGeneration
        queue.asyncAfter(deadline: .now() + kiroCancelHold) { [weak self] in
            guard let self, self.kiroCancelPending, self.promptGeneration == generation else { return }
            self.sendKiroCancel()
        }
    }

    private func sendKiroCancel() {
        kiroCancelPending = false
        guard busy, let sessionID else { return }
        do { try notify("session/cancel", params: ["sessionId": sessionID]) } catch { fail(error) }
    }

    /// Adds a text message to the turn under way with `_session/steer`. False when the turn
    /// isn't one Kiro can steer, so the message goes the usual way.
    fileprivate func steerKiro(text: String, attachments: [StagedAgentAttachment]) async throws -> Bool {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
            queue.async {
                guard !self.closed, !self.failed else {
                    return continuation.resume(throwing: AgentRuntimeError("Agent is not running."))
                }
                guard self.busy, !self.promptSettled, let sessionID = self.sessionID else { return continuation.resume(returning: false) }
                guard attachments.isEmpty else {
                    return continuation.resume(throwing: AgentRuntimeError(
                        "\(self.name) takes only text while it works. Queue the message, or send it when this response ends."))
                }
                do {
                    try self.request(KiroAcp.steerMethod, params: ["sessionId": sessionID, "message": text]) { result in
                        switch result {
                        case .success(let value):
                            guard let id = KiroAcp.queuedSteerID(value) else {
                                return continuation.resume(throwing: AgentRuntimeError(
                                    "\(self.name) didn't take the message. Queue it, or send it when this response ends."))
                            }
                            if self.kiroSteers.count >= 64 { self.kiroSteers.removeAll() }
                            self.kiroSteers.insert(id)
                            continuation.resume(returning: true)
                        case .failure(let error):
                            continuation.resume(throwing: error)
                        }
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Compacts the session with Kiro's own request, as a turn of its own.
    fileprivate func compactKiro() {
        guard let sessionID else { return }
        updates.beginTurn()
        promptGeneration += 1
        let generation = promptGeneration
        let compaction = "kiro-" + UUID().uuidString.prefix(8).lowercased()
        updates.receive(["sessionUpdate": "compaction_update", "compactionId": compaction, "status": "in_progress"])
        do {
            try request(KiroAcp.compactMethod, params: ["sessionId": sessionID], timeout: 10 * 60) { result in
                guard self.busy, generation == self.promptGeneration else { return }
                var update: [String: Any] = ["sessionUpdate": "compaction_update", "compactionId": compaction, "status": "completed"]
                if case .success(let value) = result, KiroAcp.compacted(value) {} else {
                    update["status"] = "failed"
                    update["error"] = "\(self.name) couldn't compact the conversation."
                }
                self.updates.receive(update)
                self.updates.endTurn(interrupted: false, failed: update["status"] as? String == "failed")
                self.completeTurn()
            }
        } catch {
            updates.endTurn(interrupted: false, failed: true)
            fail(error)
        }
    }
}

/// A JSON-RPC error an ACP agent answered with.
// MARK: - Custom ACP agents' habits

extension AcpAgentRuntime {
    /// What the agent said of itself in `initialize`: a custom agent with no known executable
    /// may still be one Tab knows by name, and its version keys the options learned for it.
    fileprivate func noteAgentInfo() {
        let info = initialized?["agentInfo"] as? [String: Any]
        let name = info?["name"] as? String
        if provider == .acp, quirks.flavor == .generic, let name {
            let matched = AcpQuirks.match(agentName: name)
            if matched.flavor != .generic { quirks = matched }
        }
        if provider == .acp, !runsFx, name?.lowercased() == "fx" { runsFx = true }
        learnedOptions?.setVersion(info?["version"] as? String)
    }

    /// The `mcpServers` a session opens with, by the transports the agent advertises, and the
    /// bridge for those Tab carries over ACP.
    fileprivate func sessionMcpServers() -> [[String: Any]] {
        guard !launch.mcpServers.isEmpty else { return [] }
        let negotiated = AcpMcpNegotiation.descriptors(launch.mcpServers, capabilities: AcpMcpNegotiation.capabilities(initialized),
                                                       prefersHttp: quirks.prefersHttpMcp)
        mcpBridge?.disposeAll()
        mcpBridge = negotiated.bridged.isEmpty ? nil : AcpMcpBridge(servers: negotiated.bridged)
        return negotiated.descriptors
    }

    /// `loaded`, with the models `probed` listed when the load answered without any.
    static func keepingModels(_ probed: AcpSessionOptions, loaded: AcpSessionOptions) -> AcpSessionOptions {
        guard loaded.modelChoices.isEmpty, !probed.modelChoices.isEmpty else { return loaded }
        var kept = loaded
        if let option = probed.option("model"), !kept.configOptions.contains(where: { $0.id == option.id }) {
            kept.configOptions.append(option)
        }
        if kept.models.isEmpty {
            kept.models = probed.models
            kept.currentModel = kept.currentModel ?? probed.currentModel
        }
        return kept
    }

    /// Notes the options the session reports for its current model.
    fileprivate func learnCurrentModelOptions(source: AcpLearnedModelOptionsStore.Source) {
        guard let learnedOptions, let current = AcpLearnedModelOptions.current(options) else { return }
        learnedOptions.learn(model: current.model, options: current.options, source: source)
    }

    // MARK: fx

    /// fx's options, in the order it needs them: the backend, then the model, whose list
    /// changes with the backend, rolled back to what the session had if the model write
    /// fails; then the effort, `medium` unless chosen; then the mode, written once after a
    /// session opens even when fx reports it.
    fileprivate func selectFx(_ model: String?, _ effort: AgentReasoningEffort?, completion: @escaping (Result<Void, Error>) -> Void) {
        let probe = options
        let plan = FxAcp.selectionPlan(model, options: probe, defaultChoice: nil)
        func write(_ writes: [FxAcp.SelectionPlan.Write], _ done: @escaping (Result<Void, Error>) -> Void) {
            guard let first = writes.first else { return done(.success(())) }
            do {
                try setOption(first.id, value: first.value) { result in
                    if case .failure(let error) = result { return done(.failure(error)) }
                    write(Array(writes.dropFirst()), done)
                }
            } catch { done(.failure(error)) }
        }
        write(plan.writes) { result in
            if case .failure(let error) = result {
                // The backend went back to what it was, so a failed model leaves the session as it found it.
                return write(plan.rollback) { _ in completion(.failure(error)) }
            }
            var rest: [FxAcp.SelectionPlan.Write] = []
            let requested = effort?.rawValue
            if let requested, let option = self.options.configOptions.first(where: { $0.id == FxAcp.effortConfigID }),
               option.current != requested, option.choices.contains(where: { $0.id == requested }) {
                rest.append(.init(id: FxAcp.effortConfigID, value: requested))
            } else if let level = FxAcp.effortDefault(requested: requested, options: self.options) {
                rest.append(.init(id: FxAcp.effortConfigID, value: level))
            }
            let advertised = self.options.modeChoices.map(\.id)
            let wanted = self.planMode ? (self.options.planMode ?? "") : FxAcp.mode(for: self.accessMode)
            let target = FxAcp.modeID(wanted, advertised: advertised) ?? (self.accessMode == .fullAccess
                ? FxAcp.modeID("auto", advertised: advertised) : nil)
            if let target, FxAcp.needsModeWrite(target: target, current: self.options.mode, firstWrite: self.fxModeFirstWrite) {
                rest.append(.init(id: self.options.option("mode")?.id ?? FxAcp.modeConfigID, value: target))
            }
            self.promptAsksNothing = target == FxAcp.fullAccessMode
            write(rest) { result in
                // Only a mode fx took counts, so a retried setup sends it again.
                if case .success = result, target != nil { self.fxModeFirstWrite = false }
                if let model = self.options.model { self.onEvent(.resolvedModel(model)) }
                completion(result)
            }
        }
    }

    // MARK: Kimi

    /// Reads Kimi's log for the turn's `turn.ended`, 50 ms apart, and hands on its failure,
    /// or nil once it ended well or never said.
    fileprivate func awaitKimiOutcome(_ wire: AcpKimi.Watch, attempt: Int,
                                      _ done: @escaping (AgentTurnFailure?) -> Void) {
        let outcome = wire.outcome()
        if outcome.ended { return done(outcome.failure) }
        guard attempt + 1 < kimiOutcomeAttempts else {
            ServerLog.info("Kimi's session log has no outcome for this turn")
            return done(nil)
        }
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.awaitKimiOutcome(wire, attempt: attempt + 1, done) }
    }

    // MARK: MCP over ACP

    fileprivate func serveMcp(wireID: Any, method: String, params: [String: Any]) throws {
        guard let mcpBridge else {
            return try write(["jsonrpc": "2.0", "id": wireID, "error": ["code": -32601, "message": "Tab carries no MCP servers for \(name)."]])
        }
        switch method {
        case "mcp/connect":
            do { try write(["jsonrpc": "2.0", "id": wireID, "result": try mcpBridge.connect(params)]) }
            catch { try write(["jsonrpc": "2.0", "id": wireID, "error": ["code": -32603, "message": error.localizedDescription]]) }
        case "mcp/disconnect":
            try write(["jsonrpc": "2.0", "id": wireID, "result": mcpBridge.disconnect(params)])
        default:
            mcpBridge.message(params) { [weak self] result in
                self?.queue.async { [weak self] in
                    guard let self, !self.closed, !self.failed else { return }
                    switch result {
                    case .success(let value): try? self.write(["jsonrpc": "2.0", "id": wireID, "result": value])
                    case .failure(let error):
                        try? self.write(["jsonrpc": "2.0", "id": wireID, "error": ["code": -32603, "message": error.localizedDescription]])
                    }
                }
            }
        }
    }

    // MARK: Subagents and routing

    /// Copilot's raw event, opted in at `initialize`, starting or ending a subagent.
    fileprivate func noteCopilotEvent(_ params: [String: Any]) {
        guard quirks.flavor == .copilot, let change = AcpSubagentTracker.copilotChange(params) else { return }
        var itemID: String?
        if case .started(_, let callID?, _, _) = change { itemID = updates.itemID(forToolCall: callID) }
        if acpSubagents.apply(change, itemID: itemID) { onEvent(.subagents(acpSubagents.subagents())) }
        if busy, promptSettled { touchHold() }
    }

    /// The update as the main transcript takes it, or nil when it belongs to a subagent,
    /// whose work shows in the agents list instead.
    fileprivate func routeFlavor(_ update: [String: Any]) -> [String: Any]? {
        var update = update
        let kind = update["sessionUpdate"] as? String ?? ""
        if vibeRetrying, Self.startsWork.contains(kind) {
            vibeRetrying = false
            onEvent(.activity(nil))
        }
        var change: AcpSubagentTracker.Change?
        var child: String?
        switch quirks.flavor {
        case .devin:
            let normalized = AcpDevin.normalize(update)
            update = normalized.update
            child = normalized.subagent
            change = AcpDevin.subagentChange(update)
        case .copilot:
            child = AcpCopilot.subagentID(update)
        case .claudeAcp:
            child = AcpClaudeAcp.parentToolUseID(update)
            change = AcpClaudeAcp.subagentChange(update)
        default:
            break
        }
        if runsFx, kind == "tool_call" || kind == "tool_call_update" { change = fxSubagentChange(update) }
        if let child, acpSubagents.contains(child) {
            if acpSubagents.noteActivity(child, update: update) { onEvent(.subagents(acpSubagents.subagents())) }
            if busy, promptSettled { touchHold() }
            return nil
        }
        if let change {
            var itemID: String?
            if case .started(_, let callID?, _, _) = change { itemID = updates.itemID(forToolCall: callID) }
            if acpSubagents.apply(change, itemID: itemID) { onEvent(.subagents(acpSubagents.subagents())) }
        }
        return update
    }

    /// fx's `subagent` tool call as a subagent: its task when it starts, and when it ends,
    /// the outcome in its clipped JSON reply, or stopped when fx says it was cancelled.
    fileprivate func fxSubagentChange(_ update: [String: Any]) -> AcpSubagentTracker.Change? {
        guard let id = update["toolCallId"] as? String else { return nil }
        if let task = FxAcp.subagentTask(update["rawInput"]) {
            if !acpSubagents.contains(id) {
                return .started(id: id, toolCallID: id, description: String(task.prefix(512)), agentType: "fx subagent")
            }
        }
        guard acpSubagents.contains(id) else { return nil }
        switch update["status"] as? String {
        case "completed", "failed":
            if FxAcp.toolCallWasCancelled(update) { return .finished(id: id, status: .stopped) }
            let text = ((update["content"] as? [[String: Any]])?.first?["content"] as? [String: Any])?["text"] as? String
            let ok = text.flatMap(FxAcp.subagentOutcome)?.ok ?? (update["status"] as? String == "completed")
            return .finished(id: id, status: ok ? .completed : .failed)
        default:
            return nil
        }
    }

    // MARK: Sessions and sign-out

    /// The agent's sessions in this folder, at most 256 a page; see `AcpSessionPages`.
    func listSessions(cursor: String?) async throws -> AcpSessionPages.Page {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AcpSessionPages.Page, Error>) in
            queue.async {
                let sessions = (self.initialized?["agentCapabilities"] as? [String: Any])?["sessionCapabilities"] as? [String: Any]
                guard Self.advertises(sessions?["list"]) else {
                    return continuation.resume(throwing: AgentRuntimeError("\(self.name) doesn't list its sessions."))
                }
                let directory = self.directory
                if let cursor, cursor.hasPrefix(AcpSessionPages.prefix) {
                    // A cursor of Tab's answers from what an earlier page kept, without asking the agent.
                    return continuation.resume(with: Result { try self.sessionPages.list(cwd: directory, cursor: cursor) { _ in
                        throw AcpSessionPages.Expired()
                    } })
                }
                var params: [String: Any] = ["cwd": directory]
                if let cursor { params["cursor"] = cursor }
                do {
                    try self.request("session/list", params: params) { result in
                        continuation.resume(with: Result {
                            let response = try result.get() as? [String: Any] ?? [:]
                            let listed = AcpSessionPages.Page(sessions: response["sessions"] as? [[String: Any]] ?? [],
                                                              nextCursor: response["nextCursor"] as? String)
                            return try self.sessionPages.list(cwd: directory, cursor: nil) { _ in listed }
                        })
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Signs the agent out with `auth/logout`, where it advertises it, and forgets the method
    /// that signed it in.
    func signOut() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.authCache?.forget(binding: self.authBinding)
                let auth = (self.initialized?["agentCapabilities"] as? [String: Any])?["auth"] as? [String: Any]
                guard Self.advertises(auth?["logout"]) else { return continuation.resume() }
                do {
                    try self.request("auth/logout", params: [:]) { result in continuation.resume(with: result.map { _ in () }) }
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    fileprivate var authCache: AcpConfirmedAuthCache? {
        launch.stateDirectory.map { AcpConfirmedAuthCache(url: $0.appendingPathComponent("acp-auth.json")) }
    }

    fileprivate var authBinding: String {
        let config = launch.provider ?? .builtIn(provider)
        return AcpConfirmedAuthCache.binding(executable: config.executable ?? provider.rawValue, arguments: config.arguments,
                                             environment: Dictionary(config.environment.map { ($0.name, $0.value) },
                                                                     uniquingKeysWith: { _, last in last }))
    }
}

struct AcpError: LocalizedError {
    var code: Int
    var message: String
    var isRateLimit: Bool
    var resetsAt: Date?

    init(code: Int, message: String, isRateLimit: Bool = false, resetsAt: Date? = nil) {
        self.code = code
        self.message = message
        self.isRateLimit = isRateLimit
        self.resetsAt = resetsAt
    }

    init(_ error: [String: Any]) {
        code = (error["code"] as? NSNumber)?.intValue ?? 0
        let dataDict = error["data"] as? [String: Any]
        // Agents put the cause behind a generic message, under `details` or `message`.
        let data = dataDict?["details"] as? String ?? dataDict?["message"] as? String ?? error["data"] as? String
        message = [error["message"] as? String ?? "The agent reported an error.", data].compactMap { $0 }.joined(separator: ": ")
        let status = (dataDict?["status"] as? String ?? error["status"] as? String ?? "").uppercased()
        let lower = message.lowercased()
        isRateLimit = code == 429 || status == "RESOURCE_EXHAUSTED"
            || lower.contains("rate limit") || lower.contains("rate_limit")
            || lower.contains("quota_exhausted") || lower.contains("resource_exhausted")
            || lower.contains("usage limit") || lower.contains("too many requests")
        resetsAt = Self.parseReset(from: dataDict) ?? Self.parseReset(from: error)
    }

    private static func parseReset(from dict: [String: Any]?) -> Date? {
        guard let dict else { return nil }
        for key in ["resetsAt", "resetAt", "resets_at", "reset_at"] {
            if let value = dict[key] as? NSNumber {
                let seconds = value.doubleValue
                if seconds > 1_000_000_000_000 { return Date(timeIntervalSince1970: seconds / 1000) }
                if seconds > 1_000_000_000 { return Date(timeIntervalSince1970: seconds) }
            }
            if let text = dict[key] as? String {
                let iso = ISO8601DateFormatter()
                iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = iso.date(from: text) { return date }
                iso.formatOptions = [.withInternetDateTime]
                if let date = iso.date(from: text) { return date }
            }
        }
        for key in ["retryAfter", "retry_after", "retryAfterSeconds", "retry_after_seconds"] {
            if let value = dict[key] as? NSNumber, value.doubleValue > 0 {
                return Date().addingTimeInterval(value.doubleValue)
            }
        }
        return nil
    }

    /// ACP's `auth_required`, -32000, which Gemini CLI also sends when a session can't sign in.
    var isAuthRequired: Bool { code == -32000 }

    var errorDescription: String? { message }
}

/// How Tab signs an ACP agent in without a browser or a terminal.
enum AcpAuthentication {
    /// An API key method when the provider's variables hold a key; for Antigravity, the method
    /// its key chooses (`antigravityMethod`), else its Google sign-in, which reuses the account
    /// `agy` keeps. Nil leaves it signed out.
    static func method(_ methods: [[String: Any]], provider: AgentChatProvider, environment: [String: String]) -> String? {
        let ids = methods.compactMap { $0["id"] as? String }
        if provider == .antigravity {
            let wanted = antigravityMethod(environment: environment)
            if ids.contains(wanted) { return wanted }
        }
        let hasKey = provider.spec.apiKeyVariables.contains { environment[$0]?.isEmpty == false }
        if hasKey, let key = ids.first(where: { $0.lowercased().contains("api-key") || $0.lowercased().contains("api_key") }) {
            return key
        }
        if provider == .antigravity, ids.contains(antigravityGoogle) { return antigravityGoogle }
        return nil
    }

    /// What a failed Antigravity `authenticate` means when it isn't simply signed out, as the
    /// provider source's AntigravityAuth.ts reads it; nil leaves it signed out, as for -32603
    /// "No browser is available here" from a CLI with no sign-in.
    static func antigravityFailure(_ error: Error) -> Error? {
        if let exited = error as? AgentFailureError, exited.failure.kind == .processCrashed { return exited }
        let message = (error as? AcpError)?.message ?? error.localizedDescription
        if message.contains("SUBSCRIPTION_REQUIRED") {
            return AgentFailureError(failure: AgentTurnFailure(
                kind: .authenticationRequired, message: "Google requires an eligible Antigravity subscription for this account.",
                detail: "See the plans at https://antigravity.google/docs/plans.", code: "SUBSCRIPTION_REQUIRED"))
        }
        return nil
    }

    /// An Antigravity that exited while signing in.
    static func antigravityExit(_ code: Int32) -> String {
        "Antigravity exited unexpectedly with code \(code)."
    }

    /// Antigravity's Google sign-in, which reuses the account `agy` keeps.
    static let antigravityGoogle = "oauth-personal"

    /// The Antigravity sign-in a provider's variables choose: a Gemini API key, an Agent Platform
    /// (Vertex AI) API key, else its Google sign-in. Inherited keys never reach this; see
    /// `AgentLaunchEnvironment.antigravityCredentials`.
    static func antigravityMethod(environment: [String: String]) -> String {
        if environment["GEMINI_API_KEY"]?.isEmpty == false { return "gemini-api-key" }
        if environment["GOOGLE_API_KEY"]?.isEmpty == false { return "agent-platform" }
        return antigravityGoogle
    }

    /// Whether a line the agent printed asks the user to open a Google sign-in page.
    static func asksForBrowser(_ line: Data) -> Bool {
        let text = String(decoding: line.prefix(4096), as: UTF8.self)
        return text.contains("https://accounts.google.com/") || text.hasPrefix("Open the following link to authenticate")
    }
}

/// How an attachment's bytes go to an ACP agent.
enum AcpAttachmentContent {
    /// The picture type the bytes are, by their first bytes; nil for anything else.
    static func imageType(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "image/png" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if bytes.starts(with: Array("GIF87a".utf8)) || bytes.starts(with: Array("GIF89a".utf8)) { return "image/gif" }
        if bytes.count >= 12, bytes.starts(with: Array("RIFF".utf8)), Array(bytes[8..<12]) == Array("WEBP".utf8) { return "image/webp" }
        return nil
    }

    /// A text file's text: UTF-8, with or without its byte order mark, or UTF-16 with one.
    static func text(_ data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) { return String(data: data.dropFirst(2), encoding: .utf16LittleEndian) }
        if data.starts(with: [0xFE, 0xFF]) { return String(data: data.dropFirst(2), encoding: .utf16BigEndian) }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return String(data: data.dropFirst(3), encoding: .utf8) }
        return String(data: data, encoding: .utf8)
    }
}
