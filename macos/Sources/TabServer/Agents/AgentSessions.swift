import Foundation
import TabCore
import TabProtocol

/// Injectable boundary: tests never need a provider executable.
protocol AgentSessionRuntime: Sendable {
    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws
    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?,
              attachments: [StagedAgentAttachment]) async throws
    func steer(text: String, attachments: [StagedAgentAttachment]) async throws
    func answer(request: String, answers: [String: [String]], cancelled: Bool) async throws
    func approve(request: String, allow: Bool) async throws
    /// Answers an approval, with `always` letting the same tool run unasked from now on
    /// and `reason` telling the agent why it was denied.
    func approve(request: String, allow: Bool, always: Bool, reason: String?) async throws
    /// Answers a pending request with one of the decisions it offered.
    func decide(request: String, decision: String, answers: [String: [String]]?) async throws
    /// The tools this conversation lets run without asking, held with its access mode.
    func setAlwaysAllowed(_ tools: Set<String>) async throws
    /// The conversation's standing approvals, replacing those held: whole tools saved before
    /// grants were scoped, and the scoped ones granted since the server started.
    func setApprovalGrants(_ grants: [AgentApprovalGrant]) async throws
    /// The provider's own permission mode for the next message; nil is its default.
    func setNativePermissionMode(_ mode: AgentNativePermissionMode?) async throws
    /// Stops one background task or agent, leaving the conversation running.
    func stopTask(_ id: String) async throws
    func setPlan(_ enabled: Bool) async throws
    func setAccess(_ mode: AgentAccessMode) async throws
    func interrupt() async throws
    func stop()
    /// Stops the provider process and waits up to `timeout` for it (and its process group) to exit.
    func stopAndWait(timeout: TimeInterval)
    /// Whether this runtime's provider supports resuming the conversation in a fresh
    /// process, so an idle process can be retired and relaunched lazily on the next prompt.
    var canResumeSession: Bool { get }
    /// Whether a process the provider started, such as a dev server or one of its MCP
    /// servers, still runs in its process group beside it: retiring it would end them.
    var runsOtherProcesses: Bool { get }
    /// Called once, before the first message: what the provider process starts with.
    func prepare(_ launch: AgentLaunch)
    /// Leaves the provider's session, while idle, so the next message opens a new one in the
    /// same process, which keeps the dev servers and other processes it started. False when
    /// the runtime can't, and must be retired for a new session instead.
    func leaveSession() -> Bool
}

extension AgentSessionRuntime {
    func leaveSession() -> Bool { false }
}

/// What a conversation's provider process starts with beyond its arguments.
struct AgentLaunch: Sendable, Equatable {
    /// Added to the provider's environment, such as `TAB_AGENT_ID`.
    var environment: [String: String] = [:]
    /// Searched first on `PATH`, so the agent finds this Tab's `tab`.
    var path: String?
    /// The provider conversation to fork rather than resume, until the provider
    /// names the new one.
    var forkSource: String?
    /// The message of `forkSource` to fork at, rather than its latest.
    var forkPoint: String?
    /// Added to the provider's system prompt: where in Tab the agent runs.
    var instructions: String?
    /// The CLI, home folder, arguments and variables from Settings › Agents.
    var provider: AgentProviderConfig?
    /// How long an agent may say nothing before the conversation says so, and before it is stopped; nil keeps the defaults.
    var stallLimits: AgentStallLimits?
    /// Where the provider's process group is noted while it runs, so a server that crashes
    /// ends it on its next start.
    var ledger: AgentProcessLedger?
    /// The conversation's title, given to a provider thread a fork makes when it has none.
    var title: String?
    /// MCP servers an ACP agent's session is given, by the transport each agent takes.
    var mcpServers: [AcpMcpServer] = []
    /// Where an ACP agent's learned per-model options and confirmed sign-in method are kept.
    var stateDirectory: URL?
    /// Context a Codex turn carries beside `instructions`, such as workspace notes or text an
    /// MCP server wrote, sent as `additionalContext`.
    var contextEntries: [CodexContextInjection.Entry] = []
    /// A conversation handed to Codex from another provider, given to its new thread as
    /// history with `thread/inject_items`.
    var injectHistory: [CodexContextInjection.HistoryMessage] = []
    /// The Codex service tier turns ask for, such as `fast`; nil leaves Codex's own.
    var serviceTier: String?
}

extension AgentSessions {
    /// Whether `provider` takes native permission mode `mode`: Claude Code's, and Codex's Auto,
    /// in which its own reviewer answers approvals (`approvalsReviewer: auto_review`).
    static func takesNativeMode(_ provider: AgentChatProvider, _ mode: AgentNativePermissionMode) -> Bool {
        AgentNativePermissionMode.available(for: provider).contains(mode) || (provider == .codex && mode == .auto)
    }

    /// The runtime a conversation of `provider` runs: OpenCode on its own server, or over
    /// ACP where its CLI has none; other ACP agents over ACP; Claude and Codex natively.
    static func defaultRuntime(_ provider: AgentChatProvider, directory: String, resume: String?,
                               onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) -> any AgentSessionRuntime {
        if provider == .openCode {
            return OpenCodeRuntime(provider: provider, directory: directory, resumeSession: resume, onEvent: onEvent)
        }
        switch provider.spec.wire {
        case .acp: return AcpAgentRuntime(provider: provider, directory: directory, resumeSession: resume, onEvent: onEvent)
        case .piRpc: return PiAgentRuntime(provider: provider, directory: directory, resumeSession: resume, onEvent: onEvent)
        case .claudeStream, .codexAppServer:
            return AgentRuntime(provider: provider, directory: directory, resumeSession: resume, onEvent: onEvent)
        }
    }

    /// Whether `provider` forks a conversation at an earlier turn: Claude and Codex, and
    /// OpenCode on its own server, which records where each turn began.
    static func forksAtTurns(_ provider: AgentChatProvider) -> Bool {
        provider == .claude || provider == .codex || provider == .openCode
    }

    /// Whether two provider IDs name the same provider of `kind`; nil is its built-in one.
    static func sameProvider(_ a: String?, _ b: String?, kind: AgentChatProvider) -> Bool {
        (a ?? kind.rawValue) == (b ?? kind.rawValue)
    }

    /// Whether `prompt` runs on the conversation's current provider.
    static func keepsProvider(_ prompt: AgentPrompt, _ snapshot: AgentChatSnapshot) -> Bool {
        prompt.provider == snapshot.provider
            && (prompt.providerID == nil || sameProvider(prompt.providerID, snapshot.providerID, kind: snapshot.provider))
    }
}

extension AgentSessionRuntime {
    func answer(request: String, answers: [String: [String]], cancelled: Bool) async throws {
        throw AgentRuntimeError("This runtime does not support question forms.")
    }
    func setPlan(_ enabled: Bool) async throws {
        if enabled { throw AgentRuntimeError("This runtime does not support plan mode.") }
    }

    func steer(text: String, attachments: [StagedAgentAttachment]) async throws {
        throw AgentRuntimeError("This runtime does not support messages during an active response.")
    }

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?,
              attachments: [StagedAgentAttachment]) async throws {
        guard attachments.isEmpty else { throw AgentRuntimeError("This agent runtime does not support attachments.") }
        try await send(text: text, model: model, reasoningEffort: reasoningEffort)
    }

    func stopAndWait(timeout: TimeInterval) { stop() }

    var canResumeSession: Bool { true }

    var runsOtherProcesses: Bool { false }

    func prepare(_ launch: AgentLaunch) {}

    func approve(request: String, allow: Bool, always: Bool, reason: String?) async throws {
        guard !always, reason == nil else { throw AgentRuntimeError("This agent can only answer an approval once.") }
        try await approve(request: request, allow: allow)
    }

    func setAlwaysAllowed(_ tools: Set<String>) async throws {}

    /// A runtime that keeps no scoped grants still honours the whole-tool ones.
    func setApprovalGrants(_ grants: [AgentApprovalGrant]) async throws {
        try await setAlwaysAllowed(Set(grants.filter { $0.rule == nil }.map(\.tool)))
    }

    func setNativePermissionMode(_ mode: AgentNativePermissionMode?) async throws {}

    func stopTask(_ id: String) async throws {
        throw ServiceError(.unsupported, "This agent can't stop one background task. Stop the response instead.")
    }

    func decide(request: String, decision: String, answers: [String: [String]]?) async throws {
        throw AgentRuntimeError("This agent can't answer with the request's own options.")
    }
}

extension AgentRuntime: AgentSessionRuntime {}

/// Conversation ownership is independent of sockets, terminal channels and app references.
final class AgentSessions: @unchecked Sendable {
    typealias Factory = @Sendable (AgentChatProvider, String, String?,
                                  @escaping @Sendable (AgentRuntimeEvent) -> Void) -> any AgentSessionRuntime
    /// All mutable fields are confined to `queue`, including completion callbacks.
    final class Entry: @unchecked Sendable {
        var resetting = false
        var archived = false
        /// When the conversation was closed; nil while open.
        var closedAt: Date?
        var retention = AgentConversationRetention.keep
        var inbox = AgentPromptInbox()
        var inboxError: String?
        /// Why the queue can't change at all: its ledger couldn't be read and couldn't be
        /// moved aside, so saving would replace it.
        var inboxBlocked: String?
        /// Queue saves asked for, and the latest known to be written.
        var inboxSaves: UInt64 = 0
        var inboxSaved: UInt64 = 0
        /// The revision last handed to the writer; nil when a save failed or something
        /// outside the transcript changed, so the next periodic save writes again.
        var savedRevision: UInt64?
        var saveError: String?
        /// Whether a save still owes the cleanup of checkpoints and outputs no item names.
        var cleanupOwed = false
        /// Whole tool outputs not yet written, by item, served from here until they are.
        var pendingOutputs: [String: (write: UUID, text: String)] = [:]
        /// `pendingOutputs`' items, oldest first, to drop past `pendingOutputLimit`.
        var pendingOutputOrder: [String] = []
        var deliveryCancelled = false
        var deliveryID: String?
        var snapshot: AgentChatSnapshot
        let directory: String
        var runtime: (any AgentSessionRuntime)?
        var generation = UUID()
        var submitting = false
        /// The submission in flight is a follow-up to the running turn, not its start.
        var steering = false
        var pendingSubmission: PendingReply?
        var approving: Set<String> = []
        var interrupting: UUID?
        var notifying = false
        var checkpointing = false
        var hasSuccessfulTurn = false
        var accessTask: Task<Void, Error>?
        var baselineTask: Task<AgentCheckpointStore.Snapshot?, Never>?
        var checkpointTask: Task<Void, Never>?
        /// Checkpoint captures in flight in this conversation's folder.
        var capturing = 0
        /// Reverts and rewinds of this conversation admitted and not yet finished.
        var reverts = 0
        var stagingToolImages = false
        /// A turn's attachments by user item until they are written to disk, so previews
        /// of a message that was just sent never miss.
        var stagingAttachments: [String: [AgentChatAttachment]] = [:]
        var deferredEvents: [AgentRuntimeEvent] = []
        var deferredEventBytes = 0
        var deferredEventOverflow = false
        /// The provider conversation this one forks, until the provider names its own.
        var forkSource: String?
        /// The message of `forkSource` the fork ends at, so it leaves out what the
        /// source said after the fork was made.
        var forkPoint: String?
        /// The latest message the provider wrote to this conversation.
        var lastProviderMessage: String?
        /// The provider changed after the conversation began, and the new one hasn't named
        /// its conversation yet: each message carries the transcript, as `AgentHandoff` writes it.
        var handoffFrom: String?
        /// Each agent's own steps, by the tool call that started it; held with the provider process.
        var subagentSteps: [String: [AgentChatItem]] = [:]
        /// Where each turn began in the provider's conversation, by its user item, so a
        /// fork can start from before it.
        var turnForkPoints: [String: ForkPoint] = [:]
        /// Tools the user allowed whole for the rest of this conversation, as builds before
        /// scoped grants saved them. Choosing Ask clears them.
        var alwaysAllowedTools: Set<String> = []
        /// Scoped grants the user made since the server started: one command, file, folder
        /// or web host each. Memory only, so a restarted server asks again.
        var approvalGrants: [AgentApprovalGrant] = []
        /// It already carried on in a new provider session once, and the provider hasn't
        /// named one since: a second loss fails rather than loop.
        var recoveredMissingSession = false
        /// The revision at which each item last changed, for incremental reads, and the
        /// items as of the last revision to find what changed. Memory only: after a restart
        /// every item counts as changed at the loaded revision.
        var itemRevisions: [String: UInt64] = [:]
        var observedItems: [String: AgentChatItem] = [:]
        /// The parent asked for the work under way, so it hears how it ends; see `AgentReports`.
        var owesReport = false
        /// What the latest report said, so the same outcome isn't reported twice.
        var reportedOutcome: String?
        /// The queued prompt being delivered is a report from one of this conversation's agents.
        var deliveringReport = false
        /// The queued prompt being delivered is one the parent queued.
        var deliveringByParent = false
        /// What the parent's sidebar entry last showed of this conversation.
        var shownToParent: String?
        /// The server stopped during a turn that carries on when it starts again; see
        /// `AgentRestartResume`.
        var resumeAfterRestart = false
        /// Wall-clock timer waiting for a scheduled prompt's `notBefore` time.
        var inboxWakeTimer: DispatchSourceTimer?
        /// Timer that retires an idle provider process whose conversation can resume lazily.
        var idleRetireTimer: DispatchSourceTimer?
        /// The project this conversation belongs to (even when executing in a separate repo/worktree).
        var projectId: ProjectId?
        /// Hidden from the project's main threads list while kept readable in history.
        var threadArchived = false
        var threadProfile: ProjectModelProfile?
        var threadRoutingReason: String?
        var threadGroup: String?
        /// Expected total number of threads in `threadGroup`, so the fan-in waits for siblings not started yet.
        var threadGroupSize: Int?
        /// Already reported early (`onFailureOrAllDone`) but still counts toward its group's digest.
        var groupReportedEarly = false
        /// Its group's digest went out with it, so later work it is given reports by itself.
        var groupSettled = false
        var threadNotify: ProjectThreadNotify?
        /// The repositories and worktrees a project thread works in, its own first.
        var threadLanes: [ProjectLane] = []
        /// What Tab does once its agent finishes, and what became of the last turn that did.
        var threadFlow: ThreadFlow?
        var settlement: ThreadSettlement?
        /// The finished turn Tab looks at now, what it does with it, how often it sent the agent back, and
        /// the outcome threads that follow this one heard of. Memory only: a restart looks again.
        var settling: String?
        var phase: ProjectThreadPhase?
        var sendBacks = 0
        var announcedOutcome: String?
        /// Threads whose reports the turn under way took in, by the outcome they told of.
        var reportsTaken: [SessionId: String] = [:]
        /// Its provider compacted the conversation, so its next message says where its threads stand.
        var restatesBoard = false
        /// When the agent last said or did anything, since when a thread counts as stalled, whether its
        /// parent was told, and whether a check waits; see `AgentStalls`. Memory only.
        var heardAt: TimeInterval = 0
        var stalledSince: Date?
        var stallReported = false
        var stallWatched = false
        /// Fingerprint of the project's instructions/memory/files last delivered to this conversation.
        var lastProjectContextFingerprint: String?
        /// Where the user was viewing this conversation on its last delivered turn.
        var lastViewer: AgentContext.Viewer?
        /// Latest live viewer and infrastructure seen on incoming requests (memory only).
        var pendingViewer: AgentContext.Viewer?
        var pendingInfrastructure: Infrastructure?
        /// Consecutive automatic rate-limit failovers without progress on this turn.
        var failoverAttempts = 0
        /// Provider IDs that hit a usage limit on the current turn without progress.
        var failedLimitProviders: [String] = []
        /// True while an async rate-limit failover lookup is in flight.
        var failoverInFlight = false
        /// The queued prompt automatic failover submitted, which carries on the failed turn
        /// rather than starting a new one, even when it repeats the user's words.
        var failoverPromptID: String?
        /// Automatic coordinator rollover state (memory only; never persisted across server restarts).
        enum CoordinatorRolloverPhase: Equatable {
            case none
            case flushing(usedTokens: Int)
            case rotating
        }
        var coordinatorRolloverPhase: CoordinatorRolloverPhase = .none
        var coordinatorRolloverAttempted = false

        init(_ snapshot: AgentChatSnapshot, directory: String) {
            self.snapshot = snapshot
            self.directory = directory
            hasSuccessfulTurn = snapshot.items.contains { $0.kind == .assistant || $0.kind == .tool }
                || (snapshot.status == .idle && snapshot.items.contains { $0.kind == .user })
        }
    }

    /// A provider conversation and the message in it a fork resumes at.
    struct ForkPoint: Codable, Equatable {
        var session: String
        var message: String
    }

    struct Saved: Codable {
        var turnForkPoints: [String: ForkPoint]?
        var alwaysAllowedTools: [String]?
        var snapshot: AgentChatSnapshot
        var directory: String
        var hasSuccessfulTurn: Bool?
        var forkSource: String?
        var forkPoint: String?
        var lastProviderMessage: String?
        var handoffFrom: String?
        var archived: Bool?
        var closedAt: Date?
        var retention: AgentConversationRetention?
        var owesReport: Bool?
        var reportedOutcome: String?
        var resumeAfterRestart: Bool?
        var projectId: ProjectId?
        var threadArchived: Bool?
        var threadProfile: ProjectModelProfile?
        var threadRoutingReason: String?
        var threadGroup: String?
        var threadNotify: ProjectThreadNotify?
        var threadLanes: [ProjectLane]?
        var threadFlow: ThreadFlow?
        var settlement: ThreadSettlement?
        var lastProjectContextFingerprint: String?
        var lastViewer: AgentContext.Viewer?
        var threadGroupSize: Int?
        var groupReportedEarly: Bool?
        var groupSettled: Bool?
    }

    /// Where a request's snapshot goes: a waiting caller, or a queued delivery that
    /// must begin on `queue` before the reply to the submit that started it.
    struct Reply: Sendable {
        let complete: @Sendable (Result<AgentChatSnapshot, Error>) -> Void

        init(_ complete: @escaping @Sendable (Result<AgentChatSnapshot, Error>) -> Void) { self.complete = complete }
        init(_ continuation: CheckedContinuation<AgentChatSnapshot, Error>) {
            complete = { continuation.resume(with: $0) }
        }

        func resume(returning snapshot: AgentChatSnapshot) { complete(.success(snapshot)) }
        func resume(throwing error: Error) { complete(.failure(error)) }
    }

    final class PendingReply: @unchecked Sendable {
        var finished = false // Confined to queue.
        let continuation: Reply
        var task: Task<Void, Never>?

        init(_ continuation: Reply) {
            self.continuation = continuation
        }
    }

    let queue = DispatchQueue(label: "tab.agents.sessions", qos: .userInitiated)
    let writer = DispatchQueue(label: "tab.agents.persistence", qos: .utility)
    /// Line indexes of the archives of dropped items, so paging back stays cheap at any length.
    private let earlierArchive = AgentEarlierArchive()
    var retainedCheckpointIDs: [SessionId: Set<String>] = [:] // writer queue only
    let root: URL
    /// The server's clock, injected so retention can be tested across days.
    let now: @Sendable () -> Date
    /// Cleanups other stores register for a conversation's permanent deletion; see
    /// `registerDeletionCleanup`. Writer queue only.
    var deletionCleanups: [@Sendable (AgentDeletedConversation) -> Void] = []
    /// Restores being applied, each holding back work that may change its files. Confined to `queue`.
    var restoring: [UUID: AgentRestoreReservation] = [:]
    /// Applies restores on Dispatch, so shutdown can wait for them without a task worker.
    let restoreQueue = DispatchQueue(label: "tab.agents.restores", qos: .userInitiated)
    /// Restores admitted and not yet finished; shutdown waits for them.
    let restoreWork = DispatchGroup()
    let checkpointStore: AgentCheckpointStore
    /// Each agent's saved steps; see `AgentSubagentStore`.
    let subagentStore: AgentSubagentStore
    /// Makes the process behind a conversation; tests give their own.
    var factory: Factory
    private let repositoryDirectory: @Sendable (RepositoryId) throws -> String
    private let submissionTimeout: TimeInterval
    private let interruptTimeout: TimeInterval
    /// How long an idle provider process stays alive before retiring for lazy resume; 0 disables.
    let idleRuntimeTimeout: TimeInterval
    /// Delay between simultaneous restart-resumes so boot doesn't stampede providers.
    let restartResumeStagger: TimeInterval
    /// Reports a chat's state with the folder it runs in.
    var activityChanged: @Sendable (AgentChatSnapshot, String) -> Void = { _, _ in }
    /// Fires when whether any agent is actively working (`.working` or running subagents) changes.
    var activeWorkChanged: @Sendable (Bool) -> Void = { _ in }
    private var hasActiveWork = false
    var changed: @Sendable (SessionId, UInt64) -> Void
    var checkDirectory: @Sendable (String) throws -> Void = { _ in }
    /// Tab's variables for every agent; each also gets `TAB_AGENT_ID`.
    var launchEnvironment: [String: String] = [:]
    /// The provider process groups this server runs, kept on disk; see `AgentProcessLedger`.
    var processLedger: AgentProcessLedger?
    /// Where ACP agents keep what Tab learns of them between conversations.
    var agentStateDirectory: URL?
    /// The provider environment before a provider's own variables; tests stand in their own.
    var inheritedEnvironment: @Sendable () -> [String: String] = { AgentLoginEnvironment.shared.inherited() }
    /// Where provider-given conversation titles are kept beside the ones read from history.
    var titles: AgentTitles?
    /// The provider settings a conversation of a kind runs with, given the ID it chose.
    var providers: @Sendable (String?, AgentChatProvider) -> AgentProviderConfig = { _, kind in .builtIn(kind) }
    /// Why a conversation of a provider can't start, such as a CLI release known not to work
    /// with Tab; nil when it can. Takes the provider's ID (nil for the built-in one) and kind.
    var launchRefusal: @Sendable (String?, AgentChatProvider) -> String? = { _, _ in nil }
    /// The folder holding this Tab's `tab`, put first on agents' `PATH`.
    var cliDirectory: String?
    /// The repository an agent works in, as its instructions describe it to that conversation.
    var repositoryContext: @Sendable (RepositoryId, SessionId) -> AgentContext.Repository? = { _, _ in nil }
    /// Returns the latest project context fingerprint and a concise delta message when a project's
    /// instructions, memory or files changed since the runtime started.
    var projectContextUpdate: (@Sendable (ProjectId, SessionId) -> (fingerprint: String, delta: String)?)?
    /// What a thread should hear of its lanes' bases with its next message, once. Called on `queue`; must be quick.
    var laneUpdate: (@Sendable (SessionId) -> String?)?
    /// Looks at a finished thread's work, then calls `settle` or `sendBack`. Called on `queue`; must return at once.
    var settleThread: (@Sendable (ThreadFinish) -> Void)?
    /// The threads that wait for others.
    var queuedThreads: QueuedThreads?
    /// Some thread came to rest, so queued ones may start. Called on `queue`; must return at once.
    var threadCameToRest: (@Sendable () -> Void)?
    /// Archives threads whose reports were taken in. Called on `queue`; must return at once.
    var putAwayThreads: (@Sendable (ProjectId, [SessionId]) -> Void)?
    /// How long a project thread may stay quiet; see `AgentStalls`.
    var quietLimits = QuietLimits()
    /// Resolves a fallback provider/model when a conversation hits a usage limit and failover is enabled.
    var rateLimitFailover: (@Sendable (AgentChatSnapshot, _ project: ProjectId?, _ profile: ProjectModelProfile?, _ failedProviders: [String]) async -> ModelRouteDecision?)?
    /// Commands agents left running and hear the end of, by terminal; see `AgentJob`. On `queue`.
    var jobs: [SessionId: AgentJob] = [:]
    /// Ends a job's terminal.
    var endJobTerminal: (@Sendable (SessionId) -> Void)?
    /// Returns the token threshold at which a project's coordinator automatically flushes memory and
    /// rotates to a fresh session; nil when `session` isn't a coordinator or auto-reset is off.
    var coordinatorAutoResetThreshold: (@Sendable (ProjectId, SessionId) -> Int?)?
    /// Called off `queue` once a coordinator finishes its pre-reset memory flush and is ready to rotate.
    var onCoordinatorRollover: (@Sendable (ProjectId, SessionId, Int) -> Void)?
    /// The user's computers and this one, so an agent knows where it runs.
    var infrastructure: @Sendable () -> Infrastructure? = { nil }
    var machine: MachineInfo?
    var stageToolImages: @Sendable ([AgentChatAttachment], URL) throws -> Void = { images, directory in
        let staged = try AgentAttachments.stageToolImages(images, root: directory)
        try AgentAttachments.record(staged, root: directory)
    }
    var entries: [SessionId: Entry] = [:]
    /// Fast lock-protected mirror of `entry.projectId` so `repositoryContext` (called on `queue`)
    /// can look up a session's project without re-entering `queue`.
    let projectIndexLock = NSLock()
    var sessionProjects: [SessionId: ProjectId] = [:]
    /// Each project thread's lanes, under `projectIndexLock`, for context built while on `queue`.
    var sessionLanes: [SessionId: [ProjectLane]] = [:]
    /// Conversations whose saved record couldn't be read and couldn't be moved aside, with
    /// why: nothing is saved or started under their IDs, so the record is never replaced.
    private var unreadable: [SessionId: String] = [:]
    /// Where unreadable records moved to, until a conversation starting under the ID says so.
    private var setAsideRecords: [SessionId: URL] = [:]
    private let saves = AgentSaveSequence()
    /// How long a working conversation's changes wait to be saved together.
    static let workingSaveInterval: TimeInterval = 2
    /// How long a settled conversation's changes wait.
    static let idleSaveInterval: TimeInterval = 0.5
    /// Conversations that started others, ever; see `AgentLineage`. Confined to `queue`.
    var parents: Set<SessionId> = []
    var composerCatalog: (@Sendable (AgentComposerContextRequest) async throws -> AgentComposerContextReply)?
    /// Hears the slash commands a provider reports in a conversation, with its provider and repository.
    var onCommandDescriptors: ((AgentChatProvider, RepositoryId, [AgentCommandDescriptor]) -> Void)?
    /// A usage window Claude reported during a turn, with the ID of the provider that ran it.
    var onClaudeRateLimit: ((String, ClaudeRateLimitUpdate) -> Void)?
    /// Hears the usage limits a conversation's provider reported, with the provider's ID.
    var onUsageLimits: ((String?, AgentUsageLimits) -> Void)?
    /// The commands a provider last reported in a repository, for a conversation that has none yet.
    var cachedCommands: ((AgentChatProvider, RepositoryId) -> [AgentCommandDescriptor]?)?
    var stopping = false

    init(root: URL, repositoryDirectory: @escaping @Sendable (RepositoryId) throws -> String,
         changed: @escaping @Sendable (SessionId, UInt64) -> Void = { _, _ in },
         submissionTimeout: TimeInterval = 120,
         interruptTimeout: TimeInterval = 15,
         idleRuntimeTimeout: TimeInterval = 20 * 60,
         restartResumeStagger: TimeInterval = 0.15,
         checkpointStore: AgentCheckpointStore = AgentCheckpointStore(),
         clock: @escaping @Sendable () -> Date = { Date() },
         factory: @escaping Factory = { AgentSessions.defaultRuntime($0, directory: $1, resume: $2, onEvent: $3) }) throws {
        self.root = root
        self.checkpointStore = checkpointStore
        subagentStore = AgentSubagentStore(root: root, writer: writer)
        self.factory = factory
        self.repositoryDirectory = repositoryDirectory
        self.submissionTimeout = submissionTimeout
        self.interruptTimeout = interruptTimeout
        self.idleRuntimeTimeout = idleRuntimeTimeout
        self.restartResumeStagger = restartResumeStagger
        self.changed = changed
        now = clock
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let started = clock()
        for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey])
            where file.pathExtension == "json" {
            // Conversation records are named by their ID; other stores keep files here too.
            guard let named = SessionId(string: file.deletingPathExtension().lastPathComponent) else { continue }
            do {
                guard (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= Limits.maxFrame else {
                    throw AgentRuntimeError("The record is larger than a conversation can be.")
                }
                let (saved, repairs) = try Self.savedRecords.decode(Saved.self, from: Data(contentsOf: file))
                guard named == saved.snapshot.session else {
                    throw AgentRuntimeError("The record belongs to conversation \(saved.snapshot.session).")
                }
                // Only a retention the user chose deletes a closed conversation.
                if Self.expired(saved, at: started) {
                    writer.async { _ = self.deleteConversationFiles(saved) }
                    continue
                }
                let entry = Entry(saved.snapshot, directory: saved.directory)
                // A record this build can't keep a copy of isn't opened: saving it would lose
                // what the newer build wrote.
                if !repairs.isEmpty, !keepOriginal(of: entry, file: file, repairs: repairs, at: started) { continue }
                // Agents ran in a provider process that ended with the previous server.
                let running = entry.snapshot.subagents?.filter { $0.status == .running }.count ?? 0
                if running > 0 {
                    entry.snapshot.items.append(AgentChatItem(kind: .notice,
                        text: AgentRuntime.stoppedAgents(running, because: "the server restarted")))
                }
                entry.snapshot.subagents = nil
                loadQueue(entry, at: started)
                entry.hasSuccessfulTurn = saved.hasSuccessfulTurn ?? entry.hasSuccessfulTurn
                entry.archived = saved.archived == true
                entry.closedAt = saved.closedAt
                entry.retention = saved.retention ?? .keep
                entry.forkSource = saved.forkSource
                entry.forkPoint = saved.forkPoint
                entry.lastProviderMessage = saved.lastProviderMessage
                entry.handoffFrom = saved.handoffFrom
                entry.turnForkPoints = saved.turnForkPoints ?? [:]
                // Whole-tool grants of commands, edits and fetches allowed far more than the
                // request approved, so they end here; see `AgentApprovalScope.keepsWholeToolGrant`.
                let saidAlways = Set(saved.alwaysAllowedTools ?? [])
                entry.alwaysAllowedTools = saidAlways.filter(AgentApprovalScope.keepsWholeToolGrant)
                if let dropped = Self.droppedGrantsNotice(saidAlways.subtracting(entry.alwaysAllowedTools)) {
                    entry.snapshot.items.append(dropped)
                }
                entry.owesReport = saved.owesReport == true
                entry.reportedOutcome = saved.reportedOutcome
                entry.projectId = saved.projectId
                if let project = saved.projectId {
                    projectIndexLock.withLock { sessionProjects[entry.snapshot.session] = project }
                }
                entry.threadArchived = saved.threadArchived == true
                entry.threadProfile = saved.threadProfile
                entry.threadRoutingReason = saved.threadRoutingReason
                entry.threadGroup = saved.threadGroup
                entry.threadGroupSize = saved.threadGroupSize
                entry.groupReportedEarly = saved.groupReportedEarly == true
                entry.groupSettled = saved.groupSettled == true
                entry.threadNotify = saved.threadNotify
                entry.threadLanes = saved.threadLanes ?? []
                entry.threadFlow = saved.threadFlow
                entry.settlement = saved.settlement
                if !entry.threadLanes.isEmpty {
                    projectIndexLock.withLock { sessionLanes[entry.snapshot.session] = entry.threadLanes }
                }
                entry.lastProjectContextFingerprint = saved.lastProjectContextFingerprint
                entry.lastViewer = saved.lastViewer
                entry.resumeAfterRestart = saved.resumeAfterRestart == true && !entry.archived
                    && entry.snapshot.status == .failed
                bound(entry)
                let archivedCheckpointIDs = recoverClearedCheckpoints(entry.snapshot)
                let checkpointDirectory = root.appendingPathComponent("checkpoints", isDirectory: true)
                    .appendingPathComponent(entry.snapshot.session.description, isDirectory: true)
                let existing = (try? FileManager.default.contentsOfDirectory(at: checkpointDirectory, includingPropertiesForKeys: nil)) ?? []
                let checkpointIDs = Set(existing.filter { $0.pathExtension == "json" }.map { file in
                    let name = file.deletingPathExtension().lastPathComponent
                    return name.hasPrefix("pending-") ? String(name.dropFirst(8)) : name
                }).subtracting(archivedCheckpointIDs)
                let sessionID = entry.snapshot.session
                writer.async { self.retainedCheckpointIDs[sessionID] = checkpointIDs }
                restoreCheckpoints(entry)
                if entry.snapshot.status == .working || entry.snapshot.status == .waiting {
                    // The previous server ended without stopping the turn, as when it crashed.
                    entry.resumeAfterRestart = !entry.archived
                        && AgentRestartResume.resumes(entry.snapshot, handoff: entry.handoffFrom != nil)
                    interrupted(entry, message: entry.resumeAfterRestart ? AgentRestartResume.stoppedNotice
                        : AgentRestartResume.interruptedNotice)
                } else {
                    updateTurn(entry, status: entry.snapshot.status)
                }
                entries[entry.snapshot.session] = entry
                recordItemRevisions(entry)
                persist(entry)
            } catch {
                setAside(file, of: named, because: error, at: started)
            }
        }
        parents = Set(entries.values.compactMap(\.snapshot.parent))
        loadJobs()
    }

    /// Carries on turns the previous server stopping cut short, reports work a parent
    /// asked for that ended with it, and re-arms scheduled prompts that survived the restart.
    /// The server calls it once it has set up how providers launch, as a resume starts a
    /// provider and a report may start a parent's turn.
    func resumeWorkEndedByRestart() {
        queue.async { [self] in
            let resuming = entries.values
                .filter(\.resumeAfterRestart)
                .sorted { $0.snapshot.session < $1.snapshot.session }
            for (index, entry) in resuming.enumerated() {
                if index == 0 || restartResumeStagger <= 0 {
                    resumeAfterRestart(entry)
                } else {
                    let delay = restartResumeStagger * Double(index)
                    let session = entry.snapshot.session
                    queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, !self.stopping, self.entries[session] === entry, entry.resumeAfterRestart else { return }
                        self.resumeAfterRestart(entry)
                    }
                }
            }
            reportJobsEndedByRestart()
            for entry in entries.values where entry.owesReport || entry.threadFlow != nil { reportIfDue(entry) }
            // Re-arm timers (or deliver overdue prompts) for scheduled prompts loaded from disk.
            for entry in entries.values where !entry.archived && !entry.inbox.paused
                && entry.inbox.records.contains(where: { $0.display?.state == .queued }) {
                drainInbox(entry)
            }
        }
    }

    /// Relaunches `entry`'s provider on its conversation and asks it to continue the turn the
    /// server stopping cut short. Call on `queue`.
    private func resumeAfterRestart(_ entry: Entry) {
        entry.resumeAfterRestart = false
        guard !stopping, entry.snapshot.status == .failed else { persist(entry); return }
        let snapshot = entry.snapshot
        do {
            try begin(.send(session: snapshot.session, text: AgentRestartResume.prompt, model: snapshot.model,
                            reasoningEffort: snapshot.reasoningEffort, provider: snapshot.provider,
                            attachments: nil, providerID: snapshot.providerID),
                      continuation: Reply { _ in }, restartResume: true)
        } catch {
            entry.snapshot.items.append(AgentChatItem(kind: .notice, text:
                "The agent couldn't continue after the restart: \(error.localizedDescription) Send a message to resume."))
            touch(entry)
            persist(entry)
        }
    }

    func publishActivity() {
        queue.sync { for entry in entries.values { activityChanged(activitySnapshot(entry), entry.directory) } }
    }

    var hasSessions: Bool {
        queue.sync { entries.values.contains { $0.snapshot.status != .closed || $0.runtime != nil || $0.submitting } }
    }

    /// `caller` is the agent conversation asking, found from the process tree; nil when the
    /// user asks. See `AgentLineage`.
    func handle(_ request: AgentChatRequest, caller: SessionId? = nil,
                viewer: AgentContext.Viewer? = nil,
                infrastructure clientInfrastructure: Infrastructure? = nil) async throws -> AgentChatSnapshot {
        try request.validate()
        if let logger = AgentProtocolLogger.shared, let record = AgentProtocolLogger.orchestration(request) {
            logger.log(session: record.session, stream: .orchestration, payload: record.payload)
        }
        let submissionContext: (SessionId, SessionId?)? = queue.sync {
            let id: SessionId
            switch request {
            case .submit(let session, _), .send(let session, _, _, _, _, _, _): id = session
            default: return nil
            }
            return (id, entries[id]?.snapshot.resetID)
        }
        if case .clear(let session, _, _) = request {
            let checkpoint = queue.sync { entries[session]?.checkpointTask }
            await checkpoint?.value
        }
        let request = try await resolvingSkill(request)
        try request.validate()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    if let (session, resetID) = submissionContext, entries[session]?.snapshot.resetID != resetID {
                        throw AgentRuntimeError("The conversation was cleared while this message was being prepared. Review the draft before sending it again.")
                    }
                    try authorize(request, caller: caller)
                    try begin(request, continuation: Reply(continuation), caller: caller,
                              viewer: viewer, infrastructure: clientInfrastructure)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Resolve on submission, so selected, typed, recalled, and retried skills agree.
    private func resolvingSkill(_ request: AgentChatRequest) async throws -> AgentChatRequest {
        let session: SessionId, text: String, provider: AgentChatProvider?, attachments: [AgentChatAttachment]
        switch request {
        case .submit(let id, let prompt): session = id; text = prompt.text; provider = prompt.provider; attachments = prompt.attachments
        case .send(let id, let value, _, _, let selected, let files, _): session = id; text = value; provider = selected; attachments = files ?? []
        default: return request
        }
        if case .submit(let id, let prompt) = request {
            let fingerprint = try AgentPromptInbox.fingerprint(prompt)
            if queue.sync(execute: { entries[id]?.inbox.records.contains { $0.id == prompt.id && $0.fingerprint == fingerprint } }) == true {
                return request
            }
        }
        guard let command = AgentSlashCommand(text: text), !command.isPath, !AgentSlashCommand.localNames.contains(command.name) else { return request }
        let snapshot = try queue.sync { () throws -> AgentChatSnapshot in
            guard let entry = entries[session] else { throw ServiceError.unknownSession(session) }
            return entry.snapshot
        }
        let selected = provider ?? snapshot.provider
        if !command.name.hasPrefix("skill:") {
            if selected == .claude, !AgentSlashCommand.unavailable(command.name),
               !(snapshot.commands ?? []).contains(command.name), let composerCatalog {
                let catalog = try await composerCatalog(.init(repository: snapshot.repository, provider: selected))
                queue.sync {
                    guard let entry = entries[session], entry.snapshot.resetID == snapshot.resetID else { return }
                    entry.snapshot.commandDescriptors = catalog.commands ?? entry.snapshot.commandDescriptors
                }
            }
            return request
        }
        guard let composerCatalog else { throw AgentRuntimeError("Skill discovery is unavailable on this server.") }
        let catalog = try await composerCatalog(.init(repository: snapshot.repository, provider: selected))
        let name = String(command.name.dropFirst(6))
        let attachment: AgentChatAttachment
        if let skill = catalog.skills.first(where: { $0.name == name }) {
            let directory = (skill.path.rawValue as NSString).deletingLastPathComponent
            let instructions = "Use the following skill for this request. Resolve relative resources from \(directory).\n\n" + skill.instructions
            attachment = AgentChatAttachment(id: "skill-instructions", name: "Skill-" + name + ".md", mimeType: "text/plain", data: Data(instructions.utf8))
        } else if selected == .claude, catalog.commands?.contains(where: { $0.names.contains(name) && $0.isSkill == true && !AgentSlashCommand.unavailable($0.name) && !AgentSlashCommand.unavailable(name) }) == true {
            attachment = AgentChatAttachment(id: "native-skill", name: "Skill-" + name + ".txt", mimeType: "text/plain", data: Data(name.utf8))
        } else {
            throw AgentRuntimeError("Skill \(name) was not found. Use /skills to choose an available skill.")
        }
        let files = attachments.filter { $0.id != "skill-instructions" && $0.id != "native-skill" } + [attachment]
        switch request {
        case .submit(let session, var prompt): prompt.attachments = files; return .submit(session: session, prompt: prompt)
        case .send(let session, let text, let model, let effort, let provider, _, let providerID):
            return .send(session: session, text: text, model: model, reasoningEffort: effort, provider: provider, attachments: files,
                         providerID: providerID)
        default: return request
        }
    }

    func attachment(_ request: AgentAttachmentRequest) async throws -> AgentAttachmentReply {
        try request.validate()
        if let queued = queuedAttachment(request) { return queued }
        let descriptor = queue.sync {
            entries[request.session]?.snapshot.items.first { $0.id == request.item }?.attachments?.first { $0.id == request.attachment }
        }
        guard let descriptor else { throw ServiceError(.badRequest, "Attachment not found in this conversation message") }
        let directory = root.appendingPathComponent("attachments", isDirectory: true)
            .appendingPathComponent(request.session.description, isDirectory: true)
            .appendingPathComponent(AgentToolImages.directoryName(item: request.item), isDirectory: true)
        return try await runBlocking {
            AgentAttachmentReply(attachment: try AgentAttachments.retrieve(descriptor, root: directory))
        }
    }

    /// `caller` is the agent conversation asking; nil when the user asks. See `AgentLineage`.
    func conversation(_ request: AgentConversationRequest, caller: SessionId? = nil) async throws -> AgentConversationReply {
        try request.validate()
        try queue.sync { try authorize(request, caller: caller) }
        switch request {
        case .subagentSteps(let session, let toolUseID):
            let (items, shell, repository, revision, listed) = try queue.sync { () throws -> ([AgentChatItem]?, (AgentChatItem, AgentSubagent)?, RepositoryId, UInt64?, Bool) in
                guard let entry = entries[session] else { throw ServiceError.unknownSession(session) }
                let repository = entry.snapshot.repository
                let revision = subagentStore.revision(session: session, toolUseID: toolUseID)
                let listed = entry.snapshot.subagents?.contains { $0.toolUseID == toolUseID } == true
                if let steps = entry.subagentSteps[toolUseID] { return (steps, nil, repository, revision, listed) }
                guard let task = entry.snapshot.subagents?.first(where: { $0.toolUseID == toolUseID && $0.agentType == "Shell" }),
                      let item = entry.snapshot.items.last(where: { $0.id == toolUseID }) else { return (nil, nil, repository, revision, listed) }
                return (nil, (item, task), repository, revision, listed)
            }
            guard let (item, task) = shell else {
                let store = subagentStore
                var steps = try await runBlocking {
                    store.steps(session: session, repository: repository, toolUseID: toolUseID, live: items, listed: listed)
                }
                // The provider's own steps are newer than the record being written.
                if items != nil, let revision { steps.revision = revision }
                return .subagentSteps(steps)
            }
            let step = try await runBlocking { AgentBackgroundShell.step(item, task: task) }
            return .subagentSteps(AgentSubagentSteps(toolUseID: toolUseID, items: [step]))
        case .revert(let session, let checkpoint, let paths, let force):
            return .revert(try await revert(session: session, checkpoint: checkpoint, paths: paths, force: force))
        case .rewind(let session, let at, let archive, let revision, let restoreFiles, let force):
            return .rewound(try await rewind(session: session, at: at, archive: archive, revision: revision,
                                             restoreFiles: restoreFiles, force: force))
        case .retryCheckpoint(let session, let turn):
            return .snapshot(try await retryCheckpoint(session: session, turn: turn))
        case .toolOutput(let session, let item):
            let lookup: (known: Bool, kept: Bool, pending: String?) = queue.sync {
                guard let entry = entries[session] else { return (false, false, nil) }
                return (true, entry.snapshot.items.contains { $0.id == item && $0.tool?.fullOutputBytes != nil }, entry.pendingOutputs[item]?.text)
            }
            guard lookup.known else { throw ServiceError.unknownSession(session) }
            guard lookup.kept else { throw ServiceError(.badRequest, "This tool's whole output isn't kept.") }
            let file = outputFile(session: session, item: item)
            // Served from memory until the writer has written it, so a slow or failing disk
            // neither delays nor loses it.
            let pending = lookup.pending
            return .toolOutput(try await runBlocking {
                let data = try pending.map { Data($0.utf8) } ?? Data(contentsOf: file)
                return AgentToolOutput(item: item, text: String(decoding: data, as: UTF8.self),
                                       truncated: data.count >= AgentToolOutput.maximumBytes)
            })
        case .fork(let session, let from, let repository, let at):
            return .forked(try queue.sync { try fork(session, from: from, into: repository, at: at, caller: caller) })
        case .earlier(let session, let before, let limit):
            guard queue.sync(execute: { entries[session] != nil }) else { throw ServiceError.unknownSession(session) }
            return .earlier(try await earlierItems(session: session, before: before, limit: limit))
        case .subagentEarlier(let session, let toolUseID, let before, let limit):
            guard let repository = queue.sync(execute: { entries[session]?.snapshot.repository }) else { throw ServiceError.unknownSession(session) }
            let store = subagentStore
            return .earlier(try await runBlocking {
                store.earlier(session: session, repository: repository, toolUseID: toolUseID, before: before, limit: limit)
            })
        case .searchEarlier(let session, let query, let before):
            guard queue.sync(execute: { entries[session] != nil }) else { throw ServiceError.unknownSession(session) }
            let file = queue.sync { earlierFile(session: session) }
            let writer = writer, earlierArchive = earlierArchive
            return .archiveSearch(try await runBlocking {
                writer.sync {}
                return AgentArchiveSearch.search(earlierArchive.lines(of: file), query: query, before: before)
            })
        case .readSince(let session, let revision):
            return .delta(try queue.sync { () throws -> AgentChatDelta in
                guard let entry = entries[session] else { throw ServiceError.unknownSession(session) }
                return delta(entry, since: revision)
            })
        case .reopen(let session):
            return .conversation(try queue.sync { try reopen(session) })
        case .setRetention(let session, let retention):
            return .conversation(try queue.sync { try setRetention(session, retention) })
        case .setStatus(let session, let text):
            return .conversation(try queue.sync { try setStatus(session, text) })
        case .delete(let session):
            return .deleted(try await delete(session))
        case .stopTask(let session, let task):
            return .snapshot(try await stopTask(session: session, task: task))
        case .markSeen(let session, let revision):
            return .snapshot(try markSeen(session: session, revision: revision))
        case .setNativePermissionMode(let session, let mode):
            return .snapshot(try await setNativePermissionMode(mode, session: session))
        }
    }

    /// Keeps `mode` as conversation `id`'s native permission mode, for its provider's next message.
    func setNativePermissionMode(_ mode: AgentNativePermissionMode?, session id: SessionId) async throws -> AgentChatSnapshot {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AgentChatSnapshot, Error>) in
            queue.async { [self] in
                do {
                    guard let entry = entries[id], entry.snapshot.status != .closed else { throw ServiceError.unknownSession(id) }
                    if let mode, !Self.takesNativeMode(entry.snapshot.provider, mode) {
                        throw ServiceError(.unsupported, "\(entry.snapshot.provider.name) has no \(mode.title) mode.")
                    }
                    let before = Self.level(entry.snapshot)
                    entry.snapshot.nativePermissionMode = mode
                    // Lowered to the provider's Ask, as from Claude's Auto: what was allowed earlier asks again.
                    if before != .ask, Self.level(entry.snapshot) == .ask {
                        entry.alwaysAllowedTools.removeAll()
                        entry.approvalGrants.removeAll()
                    }
                    touch(entry)
                    persist(entry)
                    if let runtime = entry.runtime {
                        _ = configureAccess(entry, runtime: runtime, mode: entry.snapshot.accessMode ?? .standard)
                    }
                    continuation.resume(returning: entry.snapshot)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    // MARK: Failures

    /// `failure` with what to do about a key Tab held back, when it is a Claude sign-in
    /// failure and the user's shell sets a key the provider's own variables don't.
    private func advised(_ failure: AgentTurnFailure, entry: Entry) -> AgentTurnFailure {
        guard entry.snapshot.provider == .claude,
              !providers(entry.snapshot.providerID, .claude).environment.contains(where: {
                  AgentLaunchEnvironment.billingCredentials.contains($0.name) && !$0.value.isEmpty }),
              let advice = AgentLaunchEnvironment.withheldCredentialAdvice(
                  failure: failure.kind == .authenticationRequired ? "not signed in" : failure.message + "\n" + (failure.detail ?? ""),
                  inherited: inheritedEnvironment()) else { return failure }
        return AgentTurnFailure(kind: failure.kind, message: failure.message + " " + advice, detail: failure.detail,
                                recovery: failure.recovery, code: failure.code)
    }

    /// Records `failure` on the running turn and adds its notice: Tab's sentence, with the
    /// provider's own words behind it as the diagnostic.
    private func recordFailure(_ entry: Entry, _ failure: AgentTurnFailure) {
        let failure = advised(failure, entry: entry)
        if let index = entry.snapshot.turns?.indices.last, entry.snapshot.turns?[index].completedAt == nil {
            entry.snapshot.turns?[index].failure = failure
        }
        // The turn keeps the limit; the live activity ends with it.
        if entry.snapshot.activity?.kind == .rateLimited || entry.snapshot.activity?.kind == .retrying { entry.snapshot.activity = nil }
        entry.snapshot.items.append(observedItem(AgentChatItem(kind: .notice, text: failure.message, detail: failure.detail,
            workContext: .init(itemType: "error", sourceStatus: "failed"), failure: failure), entry: entry))
    }

    /// The runtime failed and stopped: the turn ends failed, and the next message starts a new one.
    private func endRuntime(_ entry: Entry, failing failure: AgentTurnFailure) {
        recordFailure(entry, failure)
        entry.snapshot.status = .failed
        updateTurn(entry, status: .failed, outcome: .failed)
        retireRuntime(entry, reason: "the turn failed")
        Self.finishItems(&entry.snapshot.items)
        updateAttention(entry, endedTurn: true, failed: true)
    }

    /// The provider no longer has the session this conversation resumes, as when its history
    /// was cleaned up or its config folder changed: Claude's “No conversation found”, ACP's
    /// `resource_not_found`, or a Codex thread it can't find. Rather than failing every later
    /// message, the conversation carries on in a new provider session that reads the
    /// transcript so far, as `AgentHandoff` writes it. The message that found the session
    /// missing is sent again there, once, when nothing else happened in its turn. Returns
    /// false when it already recovered once without the provider naming a session since.
    private func recoverMissingSession(_ entry: Entry, _ failure: AgentTurnFailure) -> Bool {
        guard !entry.recoveredMissingSession else { return false }
        entry.recoveredMissingSession = true
        let title = providers(entry.snapshot.providerID, entry.snapshot.provider).title
        retireRuntime(entry, reason: "the agent stopped")
        entry.snapshot.providerSession = nil
        entry.forkSource = nil
        entry.forkPoint = nil
        entry.lastProviderMessage = nil
        entry.turnForkPoints.removeAll()
        for index in (entry.snapshot.turns ?? []).indices { entry.snapshot.turns?[index].rewindable = false }
        entry.handoffFrom = entry.handoffFrom ?? "an earlier \(title) session"
        ServerLog.info("agent session missing for \(title); continuing in a new one")
        // The message that found the session missing, when its turn did nothing else, with
        // where it stood and its turn, to put back should sending it again fail.
        var resend: AgentChatItem?, removed: (index: Int, turn: AgentChatTurn?)?
        if let turn = entry.snapshot.turns?.last, turn.completedAt == nil,
           let index = entry.snapshot.items.lastIndex(where: { $0.id == turn.userItemID }),
           entry.snapshot.items[index].kind == .user, !entry.snapshot.items[index].isAutomaticTurn,
           (entry.snapshot.items[index].attachments ?? []).isEmpty,
           !entry.snapshot.items[(index + 1)...].contains(where: { $0.kind == .assistant || $0.kind == .tool || $0.kind == .approval }) {
            resend = entry.snapshot.items[index]
            entry.snapshot.items.remove(at: index)
            removed = (index, entry.snapshot.turns?.removeLast())
        }
        entry.snapshot.items.append(observedItem(AgentChatItem(kind: .notice, text: resend == nil
            ? "\(title) couldn't reopen its earlier session. Send your message again to continue in a new session that includes the earlier messages."
            : "\(title) couldn't reopen its earlier session, so this conversation continues in a new one that includes the earlier messages.",
            detail: failure.detail, workContext: .init(itemType: "session_recovered")), entry: entry))
        Self.finishItems(&entry.snapshot.items)
        entry.snapshot.status = .idle
        guard let resend else {
            updateTurn(entry, status: .idle, outcome: .failed)
            return true
        }
        let request = AgentChatRequest.send(session: entry.snapshot.session, text: resend.text, model: entry.snapshot.model,
                                            reasoningEffort: entry.snapshot.reasoningEffort, provider: entry.snapshot.provider,
                                            attachments: nil, providerID: entry.snapshot.providerID)
        do { try begin(request, continuation: Reply { _ in }) } catch {
            // The user's message stays in the conversation, where it was, for them to send.
            if let removed {
                entry.snapshot.items.insert(resend, at: min(removed.index, entry.snapshot.items.count))
                if let turn = removed.turn {
                    entry.snapshot.turns = (entry.snapshot.turns ?? []) + [turn]
                    updateTurn(entry, status: .idle, outcome: .failed)
                }
            }
            entry.snapshot.items.append(observedItem(AgentChatItem(kind: .notice,
                text: "The message wasn't sent again: \(error.localizedDescription) Send it again to continue."), entry: entry))
        }
        return true
    }

    /// What a conversation is told when whole-tool grants it saved no longer apply.
    static func droppedGrantsNotice(_ tools: Set<String>) -> AgentChatItem? {
        guard !tools.isEmpty else { return nil }
        let names = tools.sorted().prefix(8).joined(separator: ", ")
        return AgentChatItem(kind: .notice, text: "Always Allow for \(names) no longer applies: it now covers one command, "
            + "file or site at a time, so the agent asks again the next time.")
    }

    /// Keeps `snapshot.attention` in step with the conversation: a request or question
    /// waiting for the user, or a turn that finished or failed since a client marked it
    /// seen. New work ends what came before; a stop the user asked for wants nothing.
    /// Call on `queue`.
    private func updateAttention(_ entry: Entry, endedTurn: Bool, failed: Bool) {
        let snapshot = entry.snapshot
        var next = snapshot.attention
        let pending = snapshot.items.filter { $0.kind == .approval && !$0.isComplete }
        switch snapshot.status {
        case .waiting where !pending.isEmpty:
            let reason: AgentAttention.Reason = pending.contains { $0.questionnaire != nil } ? .needsInput : .needsApproval
            if next?.reason != reason { next = AgentAttention(reason: reason, since: Date(), revision: snapshot.revision) }
        case .working, .waiting:
            next = nil
        case .idle, .failed:
            if next?.waitsForAnswer == true { next = nil }
            if endedTurn { next = AgentAttention(reason: failed ? .failed : .finished, since: Date(), revision: snapshot.revision) }
        default:
            next = nil
        }
        if next != snapshot.attention { entry.snapshot.attention = next }
    }

    /// A client showed the conversation as of `revision`; see `AgentConversationRequest.markSeen`.
    private func markSeen(session: SessionId, revision: UInt64) throws -> AgentChatSnapshot {
        try queue.sync {
            guard let entry = entries[session] else { throw ServiceError.unknownSession(session) }
            if let attention = entry.snapshot.attention, !attention.waitsForAnswer, attention.revision <= revision {
                entry.snapshot.attention = nil
                touch(entry)
                persist(entry)
            }
            return entry.snapshot
        }
    }

    /// Stops one background task or agent of the conversation, marking it until the provider
    /// reports it ended.
    private func stopTask(session: SessionId, task: String) async throws -> AgentChatSnapshot {
        let runtime: any AgentSessionRuntime = try queue.sync {
            guard let entry = entries[session] else { throw ServiceError.unknownSession(session) }
            guard entry.snapshot.subagents?.contains(where: { $0.id == task && $0.status == .running }) == true else {
                throw ServiceError(.badRequest, "That task isn't running.")
            }
            guard let runtime = entry.runtime else { throw ServiceError(.badRequest, "The agent isn't running.") }
            return runtime
        }
        try await runtime.stopTask(task)
        return try queue.sync {
            guard let entry = entries[session] else { throw ServiceError.unknownSession(session) }
            if let index = entry.snapshot.subagents?.firstIndex(where: { $0.id == task && $0.status == .running }) {
                entry.snapshot.subagents?[index].stopRequested = true
                touch(entry)
            }
            return entry.snapshot
        }
    }

    /// Restores files a turn changed to their state before it, on the restore queue so the
    /// sessions queue keeps serving. Admitted only while nothing Tab runs may change those
    /// files, and holds back work that would until it ends; see `admitRestore`. Refuses,
    /// changing nothing, when a target file was changed since the turn, unless `force`.
    private func revert(session: SessionId, checkpoint: String, paths: [String]?, force: Bool) async throws -> AgentRevertReply {
        let file = root.appendingPathComponent("checkpoints", isDirectory: true)
            .appendingPathComponent(session.description, isDirectory: true)
            .appendingPathComponent(checkpoint + ".json")
        let folders = try await workspaceFolders(session)
        let store = checkpointStore
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    guard let entry = entries[session], entry.snapshot.turns?.contains(where: { $0.checkpoint?.id == checkpoint }) == true else {
                        throw ServiceError(.badRequest, "Checkpoint not found in this conversation")
                    }
                    let token = try admitRestore(entry, folders: folders, restoresFiles: true)
                    restoreQueue.async { [self] in
                        let result = Result { () throws -> AgentRevertReply in
                            let record = try JSONDecoder().decode(AgentCheckpointRecord.self, from: Data(contentsOf: file))
                            return try AgentRestoreWork.revert(record, paths: paths, force: force, store: store)
                        }
                        queue.sync {
                            if case .success(let reply) = result, !reply.reverted.isEmpty,
                               entries[session] === entry, entry.snapshot.status != .closed {
                                let count = reply.reverted.count
                                entry.snapshot.items.append(observedItem(AgentChatItem(kind: .notice,
                                    text: "Reverted \(count == 1 ? "1 file" : "\(count) files") to before a turn."), entry: entry))
                                touch(entry)
                                persist(entry)
                            }
                            finishRestore(token, entry: entry)
                        }
                        restoreWork.leave()
                        continuation.resume(with: result)
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Every conversation's folder as the disk has it now, read off the sessions queue, with
    /// the folder of `session` first checked to exist.
    private func workspaceFolders(_ session: SessionId) async throws -> [String: AgentWorkspaceFolder] {
        let directories = try queue.sync { () throws -> Set<String> in
            guard entries[session] != nil else { throw ServiceError.unknownSession(session) }
            return Set(entries.values.map(\.directory))
        }
        return await (try? runBlocking { Dictionary(uniqueKeysWithValues: directories.map { ($0, AgentWorkspaceFolder($0)) }) }) ?? [:]
    }

    /// Reserves `entry`'s folder for a restore, or says why it can't be: the server is stopping,
    /// another restore is changing the same files, or work Tab runs there, in this conversation
    /// or another, may change them. While reserved, no conversation in the folder starts a turn,
    /// steers one, delivers from its queue or clears. Call on `queue`; the caller must call
    /// `finishRestore` on `queue` and then leave `restoreWork`.
    private func admitRestore(_ entry: Entry, folders: [String: AgentWorkspaceFolder], restoresFiles: Bool) throws -> UUID {
        guard !stopping else { throw ServiceError(.badRequest, "The server is stopping") }
        var folder: AgentWorkspaceFolder?
        if restoresFiles {
            guard let read = folders[entry.directory] else { throw AgentRuntimeError("This conversation's folder couldn't be read. Try again.") }
            folder = read
        }
        if entry.reverts > 0 || restoring.values.contains(where: { $0.blocks(entry.snapshot.session, directory: entry.directory) })
            || folder.map({ mine in restoring.values.contains { $0.folder?.overlaps(mine) == true } }) == true {
            throw AgentRuntimeError("Another revert is being applied in this folder. Try again when it finishes.")
        }
        var holds: Set<SessionId> = [entry.snapshot.session]
        // This conversation's own work explains itself first.
        for other in [entry] + entries.values.filter({ $0 !== entry }) where other === entry || folder.map({ mine in
            folders[other.directory].map(mine.overlaps) ?? mine.overlaps(path: other.directory) }) == true {
            let own = other === entry
            if !own, other.snapshot.status == .closed, other.runtime == nil { continue }
            if let reason = AgentRestoreWork.blocker(own: own, submitting: other.submitting, delivering: other.deliveryID != nil,
                    status: other.snapshot.status, runningAgents: other.snapshot.subagents?.contains(where: { $0.status == .running }) == true,
                    capturing: other.capturing > 0, resetting: other.resetting) {
                throw AgentRuntimeError(reason)
            }
            holds.insert(other.snapshot.session)
        }
        let token = UUID()
        restoring[token] = AgentRestoreReservation(folder: folder, holds: holds)
        entry.reverts += 1
        restoreWork.enter()
        return token
    }

    /// Releases a restore's reservation and lets the work it held back go on. Call on `queue`.
    private func finishRestore(_ token: UUID, entry: Entry) {
        let held = restoring.removeValue(forKey: token)?.holds ?? []
        entry.reverts -= 1
        for session in held { if let other = entries[session] { drainInbox(other) } }
    }

    /// Why `entry` may not start work that changes files now: a restore is changing its folder.
    func restoreHoldsWork(_ entry: Entry) -> Bool {
        entry.reverts > 0 || restoring.values.contains { $0.blocks(entry.snapshot.session, directory: entry.directory) }
    }

    private static let restoreHoldMessage = "Files are being restored in this folder. Your message wasn't sent; send it again when the restore finishes."

    func checkpoint(_ request: AgentCheckpointRequest) async throws -> AgentCheckpointReply {
        try request.validate()
        let known = queue.sync {
            entries[request.session]?.snapshot.turns?.contains { $0.checkpoint?.id == request.checkpoint } ?? false
        }
        guard known else { throw ServiceError(.badRequest, "Checkpoint not found in this conversation") }
        let file = root.appendingPathComponent("checkpoints", isDirectory: true)
            .appendingPathComponent(request.session.description, isDirectory: true)
            .appendingPathComponent(request.checkpoint + ".json")
        let store = checkpointStore
        return try await runBlocking {
            let record = try JSONDecoder().decode(AgentCheckpointRecord.self, from: Data(contentsOf: file))
            guard request.offset <= record.files.count else { throw ServiceError(.badRequest, "Invalid checkpoint page") }
            let end = min(record.files.count, request.offset + min(128, record.files.count - request.offset))
            let files = Array(record.files[request.offset..<end])
            var diff: GitDiff?
            if let path = request.path {
                guard let file = record.files.first(where: { $0.path == path }) else {
                    throw ServiceError(.badRequest, "File is not part of this checkpoint")
                }
                var content = try store.diff(from: record.before, to: record.after, path: path, context: request.context ?? 3)
                content.additions = file.additions ?? 0
                content.deletions = file.deletions ?? 0
                content.binary = file.additions == nil || file.deletions == nil
                if content.rows.count > 8000 {
                    content.rows = Array(content.rows.prefix(8000))
                    content.truncated = true
                }
                diff = content
            }
            let reply = AgentCheckpointReply(checkpoint: request.checkpoint, files: files,
                totalFiles: record.files.count, nextOffset: end < record.files.count ? end : nil, path: request.path, diff: diff,
                context: request.path == nil ? nil : request.context ?? 3)
            try reply.validate()
            return reply
        }
    }

    /// `caller` is the agent conversation asking, nil for the user and for the server's own
    /// deliveries; `authorize` already let it through.
    /// `restartResume` carries on a turn the server stopping cut short; see `AgentRestartResume`.
    func begin(_ request: AgentChatRequest,
                       continuation: Reply, deliveryID: String? = nil, caller: SessionId? = nil,
                       restartResume: Bool = false,
                       viewer: AgentContext.Viewer? = nil,
                       infrastructure clientInfrastructure: Infrastructure? = nil) throws {
        if case .create(let id, let repository, let provider, let options) = request {
            if let entry = entries[id] {
                guard entry.snapshot.repository == repository else {
                    throw ServiceError(.badRequest, "This agent session ID is already in use")
                }
                continuation.resume(returning: entry.snapshot)
                return
            }
            guard !stopping else { throw ServiceError(.badRequest, "The server is stopping") }
            try refuseUnreadable(id)
            let ceiling = try admitChild(of: caller)
            let directory = try repositoryDirectory(repository)
            try checkDirectory(directory)
            // A conversation nobody chose access for asks before edits and commands: anything it
            // reads could steer it. An agent's start with its own access unless it asks for less.
            var snapshot = AgentChatSnapshot(session: id, repository: repository, provider: provider, model: options?.model,
                                             reasoningEffort: options?.reasoningEffort,
                                             accessMode: options?.accessMode ?? caller.map { access(of: $0) } ?? .standard)
            // At most the level of the agent that starts it, as this provider reads its settings.
            if let ceiling { Self.cap(&snapshot, at: ceiling) }
            snapshot.parent = caller
            if let caller { parents.insert(caller) }
            let entry = Entry(snapshot, directory: directory)
            if let viewer {
                entry.pendingViewer = viewer
                entry.pendingInfrastructure = clientInfrastructure
            } else if let caller, let parent = entries[caller] {
                entry.pendingViewer = parent.pendingViewer ?? parent.lastViewer
                entry.pendingInfrastructure = parent.pendingInfrastructure
            }
            if let notice = setAsideNotice(id) { entry.snapshot.items.append(notice) }
            entries[id] = entry
            touch(entry)
            persist(entry)
            continuation.resume(returning: entry.snapshot)
            return
        }
        if case .fork(let id, let from, let repository) = request {
            let forked = try fork(id, from: from, into: repository, caller: caller)
            if let entry = entries[id] {
                if let viewer {
                    entry.pendingViewer = viewer
                    entry.pendingInfrastructure = clientInfrastructure
                } else if let source = entries[from] {
                    entry.pendingViewer = source.pendingViewer ?? source.lastViewer
                    entry.pendingInfrastructure = source.pendingInfrastructure
                }
            }
            continuation.resume(returning: forked)
            return
        }
        let id: SessionId
        switch request {
        case .clear(let session, _, _), .read(let session), .send(let session, _, _, _, _, _, _), .approve(let session, _, _, _, _),
             .interrupt(let session), .close(let session), .setAccess(let session, _), .setPlan(let session, _),
             .stop(let session, _), .collect(let session): id = session
        case .submit(let session, _), .editQueued(let session, _, _, _, _), .removeQueued(let session, _, _),
             .deliverQueued(let session, _, _), .moveQueued(let session, _, _, _), .resumeQueue(let session), .answer(let session, _, _, _),
             .editQueuedPrompt(let session, _, _, _),
             .decide(let session, _, _, _), .schedule(let session, _, _), .setAutoResume(let session, _): id = session
        case .create, .fork: throw ServiceError(.badRequest, "Unexpected create")
        }
        guard let entry = entries[id] else { throw ServiceError.unknownSession(id) }
        switch request {
        case .submit, .send:
            if let viewer { entry.pendingViewer = viewer }
            if let clientInfrastructure { entry.pendingInfrastructure = clientInfrastructure }
        default: break
        }
        switch request {
        case .read:
            continuation.resume(returning: entry.snapshot)
            return
        case .collect:
            withdrawReport(entry, readBy: caller)
            continuation.resume(returning: entry.snapshot)
            return
        default: break
        }
        // An agent stopping or closing one below it already knows how that work ended.
        switch request {
        case .interrupt, .stop, .close:
            if let caller, caller != id, ancestors(of: id).contains(caller) { entry.owesReport = false }
        default: break
        }
        if case .stop(_, let descendants) = request {
            if descendants {
                for child in openDescendants(of: id) {
                    child.owesReport = false
                    // Each stops as Stop in its pane would; one that can't is left as it is.
                    do { try begin(.interrupt(session: child.snapshot.session), continuation: Reply { _ in }) }
                    catch { ServerLog.error("agent \(child.snapshot.session) not stopped with its parent: \(error)") }
                }
            }
            try begin(.interrupt(session: id), continuation: continuation)
            return
        }
        guard !entry.resetting else { throw AgentRuntimeError("The conversation is being cleared. Try again shortly.") }
        if case .interrupt = request, stopChecking(entry) {
            continuation.resume(returning: entry.snapshot)
            return
        }
        if case .clear(_, let archive, let revision) = request {
            try clear(entry, archive: archive, revision: revision, reply: continuation)
            return
        }
        if case .close = request {
            close(entry)
            continuation.resume(returning: entry.snapshot)
            return
        }
        guard !stopping, entry.snapshot.status != .closed else {
            throw ServiceError(.badRequest, "The agent session is closed or the server is stopping")
        }
        if case .submit(_, let prompt) = request,
           let existing = entry.inbox.records.first(where: { $0.id == prompt.id }) {
            guard existing.fingerprint == (try AgentPromptInbox.fingerprint(prompt)) else {
                throw AgentRuntimeError("This submission ID belongs to a different prompt.")
            }
            continuation.resume(returning: entry.snapshot)
            return
        }
        let submitted: (String, AgentChatProvider, Bool)?
        switch request {
        case .submit(_, let prompt): submitted = (prompt.text, prompt.provider, !prompt.attachments.isEmpty)
        case .send(_, let text, _, _, let provider, let attachments, _): submitted = (text, provider ?? entry.snapshot.provider, attachments?.isEmpty == false)
        default: submitted = nil
        }
        if let (text, provider, attachments) = submitted, let command = AgentSlashCommand(text: text), !command.isPath {
            var descriptors = entry.snapshot.commandDescriptors ?? []
            // Before its first turn an ACP agent has reported nothing; take what it last reported here.
            if descriptors.isEmpty, entry.snapshot.commands?.isEmpty != false {
                descriptors = cachedCommands?(provider, entry.snapshot.repository) ?? []
            }
            let names = provider == .codex ? ["compact", "review"] : (entry.snapshot.commands ?? []) + descriptors.flatMap(\.names)
            if let error = command.validationError(provider: provider, commands: names, hasAttachments: attachments,
                descriptors: descriptors) { throw AgentRuntimeError(error) }
            guard !entry.submitting, entry.snapshot.status != .working, entry.snapshot.status != .waiting,
                  (entry.inbox.visible.isEmpty || (deliveryID != nil && entry.deliveryID == deliveryID)) else { throw AgentRuntimeError("Run commands after active and queued work finishes.") }
        }
        if try handleInbox(request, entry: entry, byParent: caller != nil && caller == entry.snapshot.parent) {
            writer.async { [self] in
                queue.async {
                    if let error = entry.inboxError { continuation.resume(throwing: AgentRuntimeError(error)) }
                    else { continuation.resume(returning: entry.snapshot) }
                }
            }
            return
        }
        if case .interrupt = request {
            entry.deliveryCancelled = true
            pauseQueueForStop(entry)
            if !entry.submitting, entry.snapshot.status != .working, entry.snapshot.status != .waiting {
                // Nothing is running, as when Stop races a turn that just finished:
                // the stop only holds the queue.
                continuation.resume(returning: entry.snapshot)
                return
            }
        }
        if case .setPlan(_, let enabled) = request {
            guard !entry.submitting, entry.snapshot.status != .working, entry.snapshot.status != .waiting else {
                throw ServiceError(.badRequest, "Stop the current response before changing plan mode.")
            }
            entry.snapshot.planMode = enabled
            touch(entry)
            persist(entry)
            continuation.resume(returning: entry.snapshot)
            return
        }
        if case .setAccess(_, let mode) = request {
            let before = Self.level(entry.snapshot)
            entry.snapshot.accessMode = mode
            // Ask means asking for everything, including tools allowed earlier: Tab's `.ask`, or
            // lowering to the provider's Ask, as `.standard` is for Claude Code, OpenCode or Pi.
            if mode == .ask || (before != .ask && Self.level(entry.snapshot) == .ask) {
                entry.alwaysAllowedTools.removeAll(); entry.approvalGrants.removeAll()
            }
            touch(entry)
            persist(entry)
            if let runtime = entry.runtime {
                configureAccess(entry, runtime: runtime, mode: mode)
            } else {
                continuation.resume(returning: entry.snapshot)
                return
            }
        }
        if case .interrupt = request, entry.submitting, !entry.steering {
            // No authoritative turn exists yet, so there is nothing to interrupt
            // gracefully. Fence the startup and settle its reply before stopping it.
            stopTurn(entry)
            settleSubmission(entry)
            continuation.resume(returning: entry.snapshot)
            return
        }
        // Attachment bytes are checked here and written by the turn's task, so up to 8 MiB
        // of disk writes never hold the sessions queue.
        var turnAttachmentFiles: (attachments: [AgentChatAttachment], root: URL, item: String)?
        var handoff: AgentHandoff?
        if case .send(_, let text, let model, let effort, let requestedProvider, let attachments, let requestedProviderID) = request {
            guard entry.deliveryID == nil || entry.deliveryID == deliveryID else {
                throw ServiceError(.badRequest, "A queued prompt is being delivered.")
            }
            if restoreHoldsWork(entry) { throw AgentRuntimeError(Self.restoreHoldMessage) }
            _ = try repositoryDirectory(entry.snapshot.repository)
            try checkDirectory(entry.directory)
            if !entry.submitting, entry.snapshot.status == .working, let runtime = entry.runtime {
                guard requestedProvider == nil || requestedProvider == entry.snapshot.provider,
                      requestedProviderID == nil || Self.sameProvider(requestedProviderID, entry.snapshot.providerID, kind: entry.snapshot.provider),
                      model == entry.snapshot.model, effort == entry.snapshot.reasoningEffort else {
                    throw ServiceError(.badRequest, "Model and reasoning changes apply after the current response.")
                }
                let userID = deliveryID ?? UUID().uuidString
                let steeredReport = deliveryID != nil && deliveryID == entry.deliveryID && entry.deliveringReport
                // Joining the running turn: the parent asking makes it work the parent hears of.
                if (caller != nil && caller == entry.snapshot.parent)
                    || (deliveryID != nil && deliveryID == entry.deliveryID && entry.deliveringByParent) {
                    entry.owesReport = true
                }
                let attachmentRoot = root.appendingPathComponent("attachments", isDirectory: true)
                    .appendingPathComponent(id.description).appendingPathComponent(userID)
                try AgentAttachments.validateForStaging(attachments ?? [])
                let followUpAttachments = attachments ?? []
                let generation = entry.generation
                entry.submitting = true
                entry.steering = true
                let pending = PendingReply(continuation)
                entry.pendingSubmission = pending
                queue.asyncAfter(deadline: .now() + submissionTimeout) { [self] in
                    guard !pending.finished else { return }
                    pending.task?.cancel()
                    receive(.failure("Follow-up delivery timed out. It may have reached the agent; review the conversation before retrying."), session: id, generation: generation)
                    settleSubmission(entry)
                }
                let steerInfrastructure = entry.pendingInfrastructure ?? infrastructure()
                let steerViewer = entry.pendingViewer ?? Self.inferredViewer(from: steerInfrastructure)
                let steerDelivered: String
                if let steerViewer, let previous = entry.lastViewer, previous != steerViewer {
                    entry.lastViewer = steerViewer
                    steerDelivered = AgentContext.viewerDelta(to: steerViewer, here: Self.hereName(in: steerInfrastructure, machine: machine)) + "\n\n" + text
                } else {
                    if let steerViewer, entry.lastViewer == nil { entry.lastViewer = steerViewer }
                    steerDelivered = text
                }
                pending.task = Task {
                    do {
                        let staged = try await AgentAttachments.stageOffQueue(followUpAttachments, root: attachmentRoot)
                        try await runtime.steer(text: steerDelivered, attachments: staged)
                        self.queue.async {
                            guard !pending.finished else { return }
                            pending.finished = true
                            if entry.pendingSubmission === pending { entry.pendingSubmission = nil }
                            guard entry.generation == generation else {
                                continuation.resume(throwing: AgentRuntimeError("The conversation changed before the message was accepted."))
                                return
                            }
                            entry.submitting = false
                            entry.steering = false
                            entry.snapshot.items.append(self.observedItem(.init(id: userID, kind: .user, text: text,
                                attachments: attachments?.map(\.descriptor),
                                workContext: steeredReport ? .init(itemType: AgentChatItem.agentReportType) : nil), entry: entry))
                            self.touch(entry)
                            self.persist(entry)
                            continuation.resume(returning: entry.snapshot)
                        }
                    } catch {
                        self.queue.async {
                            guard !pending.finished else { return }
                            pending.finished = true
                            if entry.pendingSubmission === pending { entry.pendingSubmission = nil }
                            if entry.generation == generation { entry.submitting = false; entry.steering = false }
                            try? FileManager.default.removeItem(at: attachmentRoot)
                            if error is AgentTurnFinishedError, deliveryID != nil, entry.deliveryCancelled {
                                // The user stopped the turn this follow-up was meant for.
                                continuation.resume(throwing: AgentDeliveryNotStarted())
                                return
                            }
                            // The turn ended while the follow-up was on its way; its idle
                            // status is already applied, so the message starts a new turn.
                            guard error is AgentTurnFinishedError, entry.generation == generation,
                                  entry.snapshot.status != .working else {
                                continuation.resume(throwing: error)
                                return
                            }
                            do { try self.begin(request, continuation: continuation, deliveryID: deliveryID) }
                            catch { continuation.resume(throwing: error) }
                        }
                    }
                }
                return
            }
            guard !entry.submitting, entry.snapshot.status != .working, entry.snapshot.status != .waiting else {
                throw ServiceError(.badRequest, "The agent is already handling a message")
            }
            _ = try repositoryDirectory(entry.snapshot.repository)
            try checkDirectory(entry.directory)
            let provider = requestedProvider ?? entry.snapshot.provider
            // A prompt without a provider ID keeps the conversation's provider of its kind.
            let providerID = requestedProviderID ?? (provider == entry.snapshot.provider ? entry.snapshot.providerID : nil)
            let switching = provider != entry.snapshot.provider
                || !Self.sameProvider(providerID, entry.snapshot.providerID, kind: provider)
            // Another provider takes over an established conversation from its transcript.
            let handingOff = switching && (entry.snapshot.providerSession != nil || entry.hasSuccessfulTurn
                || entry.forkSource != nil || entry.handoffFrom != nil)
            if switching {
                guard entry.snapshot.status == .idle || entry.snapshot.status == .failed else {
                    throw ServiceError(.badRequest, "Provider changes apply after the current response.")
                }
            }
            if let effort, !effort.isAccepted(provider: provider, model: model) {
                throw ServiceError(.badRequest, "\(provider.name) does not support \(effort.title) reasoning for this model")
            }
            let config = providers(providerID, provider)
            if !config.enabled, entry.snapshot.providerSession == nil || switching {
                throw ServiceError(.badRequest, "\(config.title) is turned off. Turn it on in Settings › Agents, or choose another provider.")
            }
            // A running Claude changes model and effort in place (`set_model`, `apply_flag_settings`),
            // keeping its process and background agents; it restarts itself only if refused.
            let restart = switching
            if entry.runtime == nil, entry.hasSuccessfulTurn, entry.snapshot.providerSession == nil,
               !handingOff, entry.handoffFrom == nil {
                throw ServiceError(.badRequest, "The provider has not supplied a session ID to resume this conversation")
            }
            let userID = deliveryID ?? UUID().uuidString
            let attachmentRoot = root.appendingPathComponent("attachments", isDirectory: true)
                .appendingPathComponent(id.description, isDirectory: true)
                .appendingPathComponent(userID, isDirectory: true)
            do {
                try AgentAttachments.validateForStaging(attachments ?? [])
                turnAttachmentFiles = (attachments ?? [], attachmentRoot, userID)
            } catch {
                throw ServiceError(.badRequest, error.localizedDescription)
            }
            if restart, entry.runtime != nil {
                retireRuntime(entry, reason: "the provider changed")
            }
            if switching || model != entry.snapshot.model {
                entry.snapshot.contextUsage = nil
                entry.snapshot.resolvedModel = nil
            }
            if handingOff {
                // Neither the old provider's conversation nor its fork points can carry on
                // under the new one, so earlier turns no longer rewind.
                entry.handoffFrom = entry.handoffFrom ?? providers(entry.snapshot.providerID, entry.snapshot.provider).title
                entry.snapshot.providerSession = nil
                entry.forkSource = nil
                entry.forkPoint = nil
                entry.lastProviderMessage = nil
                entry.turnForkPoints.removeAll()
                for index in (entry.snapshot.turns ?? []).indices { entry.snapshot.turns?[index].rewindable = false }
                entry.snapshot.items.append(AgentChatItem(kind: .notice, text:
                    "Switched to \(providers(providerID, provider).title). It reads the conversation so far with your next message."))
            }
            if let previous = entry.handoffFrom {
                handoff = AgentHandoff(previousProvider: previous, items: entry.snapshot.items,
                                       earlierFile: earlierFile(session: id), quotesSlashCommands: provider == .antigravity,
                                       autoCompactThreshold: providers(providerID, provider).autoCompactTokens,
                                       attachments: attachments?.map(\.descriptor) ?? [])
            }
            entry.snapshot.provider = provider
            entry.snapshot.providerID = Self.sameProvider(providerID, nil, kind: provider) ? nil : providerID
            let delivering = deliveryID != nil && deliveryID == entry.deliveryID
            let reported = delivering && entry.deliveringReport
            // The parent hears how a turn it asked for ends; a turn the user or another agent
            // starts is theirs. A report's turn, and one carrying on after a restart, carry on
            // whatever this one owes.
            if !reported, !restartResume {
                entry.owesReport = delivering ? entry.deliveringByParent : caller != nil && caller == entry.snapshot.parent
            }
            entry.resumeAfterRestart = false
            let failingOver = delivering && entry.failoverPromptID.map { id in
                entry.inbox.records.contains { $0.id == id && $0.display?.state == .delivering }
            } == true
            if failingOver { entry.failoverPromptID = nil }
            // A non-automatic user turn resets any consecutive rate-limit failover tracking.
            if !restartResume, !reported, !failingOver,
               text != AgentUsageResume.failoverPrompt, text != AgentUsageResume.prompt {
                entry.failoverAttempts = 0
                entry.failedLimitProviders = []
                entry.sendBacks = 0
            }
            cancelIdleRetire(entry)
            let itemType = restartResume ? AgentChatItem.restartResumeType : reported ? AgentChatItem.agentReportType : nil
            let user = AgentChatItem(id: userID, kind: .user, text: restartResume ? AgentRestartResume.note : text,
                                     attachments: attachments?.map(\.descriptor),
                                     workContext: itemType.map { .init(itemType: $0) })
            let firstMessage = !entry.snapshot.items.contains { $0.kind == .user && !$0.isProviderTurn }
            entry.snapshot.items.append(observedItem(user, entry: entry))
            if let session = entry.snapshot.providerSession, let message = entry.lastProviderMessage {
                entry.turnForkPoints[user.id] = ForkPoint(session: session, message: message)
            }
            // A turn begun since makes an earlier failed recording's result include its work.
            for index in (entry.snapshot.turns ?? []).indices where entry.snapshot.turns?[index].checkpointStatus?.retryable == true {
                entry.snapshot.turns?[index].checkpointStatus?.retryable = false
            }
            var turn = AgentChatTurn(userItemID: user.id, startedAt: Date())
            turn.checkpointStatus = AgentChatTurn.checkpointCapturing
            turn.rewindable = ((provider == .claude || provider == .codex) && (firstMessage || entry.turnForkPoints[user.id] != nil))
                || provider.spec.wire == .acp
            entry.snapshot.turns = (entry.snapshot.turns ?? []) + [turn]
            let priorCheckpoint = entry.checkpointTask
            let captureDirectory = entry.directory
            let pendingDirectory = root.appendingPathComponent("checkpoints", isDirectory: true)
                .appendingPathComponent(id.description, isDirectory: true)
            let store = checkpointStore
            entry.capturing += 1
            entry.baselineTask = Task { [weak self] in
                await priorCheckpoint?.value
                let result: Result<AgentCheckpointStore.Snapshot, Error>
                do {
                    result = .success(try await runBlocking {
                        let before = try store.capture(directory: captureDirectory)
                        do {
                            try FileManager.default.createDirectory(at: pendingDirectory, withIntermediateDirectories: true)
                            try JSONEncoder().encode(AgentCheckpointPending(turnID: user.id, before: before))
                                .write(to: pendingDirectory.appendingPathComponent("pending-" + user.id + ".json"), options: .atomic)
                            return before
                        } catch {
                            try? store.remove(before)
                            throw error
                        }
                    })
                } catch { result = .failure(error) }
                self?.queue.async { [weak self] in
                    entry.capturing -= 1
                    guard case .failure(let error) = result else { return }
                    ServerLog.error("agent checkpoint baseline unavailable: \(error)")
                    let untracked = error as? AgentCheckpointUnavailable == .notRepository
                    self?.setCheckpointStatus(entry, turnID: user.id, .init(state: untracked ? .untracked : .unavailable,
                        reason: error.localizedDescription, retryable: false))
                }
                return try? result.get()
            }
            entry.snapshot.model = model
            entry.snapshot.reasoningEffort = effort
            entry.snapshot.status = .working
            entry.submitting = true
            touch(entry)
            persist(entry)
        }
        if case .answer(_, let request, let answers, let cancelled) = request {
            if entry.snapshot.items.contains(where: { $0.id == request && $0.questionnaire != nil && $0.isComplete }) {
                continuation.resume(returning: entry.snapshot)
                return
            }
            guard !entry.approving.contains(request), let item = entry.snapshot.items.first(where: { $0.id == request && !$0.isComplete }),
                  let form = item.questionnaire, entry.runtime != nil else {
                throw ServiceError(.badRequest, "This question is no longer pending.")
            }
            try form.validate(answers: answers, cancelled: cancelled)
            entry.approving.insert(request)
        }
        if case .approve(_, let request, _, let always, _) = request {
            guard !entry.submitting, entry.snapshot.status == .waiting,
                  !entry.approving.contains(request),
                  let item = entry.snapshot.items.first(where: { $0.id == request && $0.kind == .approval && !$0.isComplete && $0.questionnaire == nil }) else {
                throw ServiceError(.badRequest, "This approval is no longer pending")
            }
            if always == true {
                // Never a question or a plan; the runtime refuses when it has nothing narrow to keep.
                guard entry.snapshot.provider == .claude, AgentApprovalScope.canAlwaysAllow(item.text) else {
                    throw ServiceError(.badRequest, "This request can only be allowed once.")
                }
            }
        }
        if case .decide(_, let request, let decision, let answers) = request {
            // A retry of a decision that already landed gets the conversation as it is.
            if entry.snapshot.items.contains(where: { $0.id == request && $0.isComplete && $0.approval?.outcome?.decision == decision }) {
                continuation.resume(returning: entry.snapshot)
                return
            }
            guard !entry.submitting, entry.snapshot.status == .waiting, !entry.approving.contains(request), entry.runtime != nil,
                  let item = entry.snapshot.items.first(where: { $0.id == request && $0.kind == .approval && !$0.isComplete }),
                  let offered = item.approval?.decision(decision) else {
                throw ServiceError(.badRequest, "This request is no longer pending, or that option isn't offered.")
            }
            if offered.kind == .submit {
                guard let form = item.questionnaire else { throw ServiceError(.badRequest, "This request has no form.") }
                try form.validate(answers: answers ?? [:], cancelled: false)
            } else if answers != nil {
                throw ServiceError(.badRequest, "Only a form's submit takes answers.")
            }
        }
        var projectDelta: String?
        var viewerDelta: String?
        let activeInfrastructure = entry.pendingInfrastructure ?? infrastructure()
        let activeViewer = entry.pendingViewer ?? Self.inferredViewer(from: activeInfrastructure)
        let activeHereName = Self.hereName(in: activeInfrastructure, machine: machine)
        let runtimeWasCold = entry.runtime == nil
        if entry.runtime == nil {
            guard case .send = request else {
                continuation.resume(returning: entry.snapshot)
                return
            }
            if let refusal = launchRefusal(entry.snapshot.providerID, entry.snapshot.provider) {
                throw ServiceError(.badRequest, refusal)
            }
            let generation = entry.generation
            entry.runtime = factory(entry.snapshot.provider, entry.directory, entry.snapshot.providerSession) {
                [weak self] event in
                self?.queue.async { [weak self] in self?.receive(event, session: id, generation: generation) }
            }
            if let runtime = entry.runtime {
                var environment = launchEnvironment
                environment["TAB_AGENT_ID"] = id.description
                if let project = entry.projectId { environment["TAB_PROJECT_ID"] = project.description }
                environment[AgentContext.providedVariable] = "1"
                let context = AgentContext(place: .agentPane(agent: id.description),
                                           repository: repositoryContext(entry.snapshot.repository, id),
                                           cli: cliDirectory.map { ($0 as NSString).appendingPathComponent(Executable.cli) },
                                           infrastructure: activeInfrastructure, machine: machine,
                                           viewer: activeViewer)
                // Claude and Codex apply the launch instructions on resume too; other providers
                // only on a fresh session, so a resumed one gets what changed as a delta.
                let instructionsDelivered = entry.snapshot.providerSession == nil
                    || entry.snapshot.provider == .claude || entry.snapshot.provider == .codex
                if let project = entry.projectId, let update = projectContextUpdate?(project, id) {
                    if !instructionsDelivered, update.fingerprint != entry.lastProjectContextFingerprint {
                        projectDelta = update.delta
                    }
                    entry.lastProjectContextFingerprint = update.fingerprint
                }
                if let activeViewer {
                    if !instructionsDelivered, let previous = entry.lastViewer, previous != activeViewer {
                        viewerDelta = AgentContext.viewerDelta(to: activeViewer, here: activeHereName)
                    }
                    entry.lastViewer = activeViewer
                }
                // A fork carries the conversation's title to the provider's new thread.
                let title = entry.forkSource == nil || entry.snapshot.provider != .codex ? nil
                    : titles?.title(for: entry.snapshot, directory: entry.directory) ?? entry.snapshot.providerTitle
                runtime.prepare(AgentLaunch(environment: environment, path: cliDirectory, forkSource: entry.forkSource,
                                            forkPoint: entry.forkPoint, instructions: context.text,
                                            provider: providers(entry.snapshot.providerID, entry.snapshot.provider),
                                            ledger: processLedger, title: title, stateDirectory: agentStateDirectory))
                configureAccess(entry, runtime: runtime, mode: entry.snapshot.accessMode ?? .standard)
                // A cold start, with MCP servers connecting, can take seconds before the provider
                // says anything: the conversation says it is starting until it does. A usage
                // warning already showing is worth more than this and stays.
                if entry.snapshot.activity == nil || entry.snapshot.activity?.kind == .retrying {
                    entry.snapshot.activity = AgentChatActivity(kind: .starting)
                    touch(entry)
                }
            }
        }
        // For an already-running session, deliver a compact delta whenever project context or the
        // user's viewing computer/device changed since the last turn.
        if case .send = request, !runtimeWasCold {
            if let project = entry.projectId,
               let update = projectContextUpdate?(project, id),
               update.fingerprint != entry.lastProjectContextFingerprint {
                entry.lastProjectContextFingerprint = update.fingerprint
                projectDelta = update.delta
            }
            if let activeViewer {
                if let previous = entry.lastViewer, previous != activeViewer {
                    viewerDelta = AgentContext.viewerDelta(to: activeViewer, here: activeHereName)
                }
                entry.lastViewer = activeViewer
            }
        }
        guard let runtime = entry.runtime else { throw ServiceError(.badRequest, "Agent unavailable") }
        let laneDelta: String? = if case .send = request, !entry.threadLanes.isEmpty { laneUpdate?(id) } else { nil }
        var boardDelta: String?
        if case .send = request, entry.restatesBoard {
            entry.restatesBoard = false
            boardDelta = board(for: entry).map {
                AgentReportFraming.agentOnly(["Your context was compacted, so here is where your threads stand; each reports to you by itself."] + $0)
            }
        }
        let generation = entry.generation
        let model = entry.snapshot.model
        let effort = entry.snapshot.reasoningEffort
        let accessTask = entry.accessTask
        let baselineTask = entry.baselineTask
        if case .approve(_, let request, _, _, _) = request { entry.approving.insert(request) }
        if case .decide(_, let request, _, _) = request { entry.approving.insert(request) }
        if case .interrupt = request {
            guard entry.interrupting == nil else { throw ServiceError(.badRequest, "An interrupt is already pending") }
            entry.interrupting = UUID()
        }
        let pending = PendingReply(continuation)
        let turnAttachments = turnAttachmentFiles
        if let files = turnAttachments, !files.attachments.isEmpty { entry.stagingAttachments[files.item] = files.attachments }
        if case .send = request { entry.pendingSubmission = pending }
        queue.asyncAfter(deadline: .now() + submissionTimeout) { [self] in
            guard !pending.finished else { return }
            pending.finished = true
            pending.task?.cancel()
            if entry.pendingSubmission === pending { entry.pendingSubmission = nil }
            if entry.generation == generation, !stopping, entry.snapshot.status != .closed {
                receive(.failure("Agent submission timed out. The agent was stopped; send a message to retry."),
                        session: id, generation: generation)
            }
            continuation.resume(returning: entry.snapshot)
        }
        let planMode = entry.snapshot.planMode == true
        pending.task = Task { [self] in
            guard !Task.isCancelled else { return }
            let failure: Error?
            do {
                switch request {
                case .send(_, let text, _, _, _, _, _):
                    try await accessTask?.value
                    _ = await baselineTask?.value
                    try Task.checkCancellation()
                    try await runtime.setPlan(planMode)
                    var staged: [StagedAgentAttachment] = []
                    let invocation = AgentSlashCommand(text: text)
                    let skillRequest = invocation?.name.hasPrefix("skill:") == true
                    let nativeSkill = skillRequest ? turnAttachments?.attachments.first(where: { $0.id == "native-skill" }) : nil
                    if let files = turnAttachments {
                        staged = try await AgentAttachments.stageOffQueue(files.attachments, root: files.root)
                    }
                    let baseDelivered: String
                    if let nativeSkill {
                        baseDelivered = "/" + String(decoding: nativeSkill.data, as: UTF8.self) + " " + (invocation?.arguments ?? "")
                    } else if skillRequest {
                        baseDelivered = "Use the attached skill instructions for this request. " + (invocation?.arguments ?? "")
                    } else if let handoff, invocation == nil {
                        let writer = writer, archive = earlierArchive
                        baseDelivered = try await runBlocking {
                            writer.sync {}
                            return try handoff.prompt(for: text, archive: archive)
                        }
                    } else { baseDelivered = text }
                    let deltas = [viewerDelta, projectDelta, laneDelta, boardDelta].compactMap { $0 }
                    let delivered: String = if !deltas.isEmpty, nativeSkill == nil, !skillRequest {
                        deltas.joined(separator: "\n\n") + "\n\n" + baseDelivered
                    } else { baseDelivered }
                    try await runtime.send(text: delivered, model: model, reasoningEffort: effort, attachments: staged.filter { nativeSkill == nil || $0.attachment.id != "native-skill" })
                case .setAccess: try await accessTask?.value
                case .approve(_, let request, let allow, let always, let reason):
                    try await runtime.approve(request: request, allow: allow, always: always == true, reason: reason)
                case .answer(_, let request, let answers, let cancelled): try await runtime.answer(request: request, answers: answers, cancelled: cancelled)
                case .decide(_, let request, let decision, let answers):
                    try await runtime.decide(request: request, decision: decision, answers: answers)
                case .interrupt: try await runtime.interrupt()
                default: break
                }
                failure = nil
            } catch { failure = error }
            queue.async { [self] in
                if let files = turnAttachments { entry.stagingAttachments[files.item] = nil }
                guard !pending.finished else { return }
                pending.finished = true
                if entry.pendingSubmission === pending { entry.pendingSubmission = nil }
                // Synchronous runtime callbacks were enqueued before this completion.
                if entry.generation == generation, entry.snapshot.status != .closed, !stopping {
                    if case .send = request { entry.submitting = false }
                    if case .approve(_, let request, _, _, _) = request { entry.approving.remove(request) }
                    if case .answer(_, let request, _, _) = request { entry.approving.remove(request) }
                    if case .decide(_, let request, _, _) = request { entry.approving.remove(request) }
                    if let failure {
                        if case .interrupt = request {
                            // The provider refused or couldn't take the stop, so its process is
                            // stopped instead; a stop never leaves the turn working.
                            entry.snapshot.items.append(AgentChatItem(kind: .notice,
                                text: "The agent didn't take the stop (\(failure.localizedDescription)), so it was ended."))
                            if entry.snapshot.status == .working || entry.snapshot.status == .waiting {
                                stopTurn(entry)
                            } else {
                                entry.interrupting = nil
                                touch(entry)
                            }
                        } else {
                            receive(.failure(failure.localizedDescription), session: id, generation: generation)
                        }
                    } else if case .interrupt = request {
                        if let interruption = entry.interrupting {
                            if entry.snapshot.status == .idle {
                                entry.interrupting = nil
                                entry.snapshot.items.append(AgentChatItem(kind: .notice, text: "Agent interrupted."))
                            } else {
                                // The stop button already shows the request; the transcript
                                // only records the outcome.
                                queue.asyncAfter(deadline: .now() + interruptTimeout) { [self] in
                                    guard entry.generation == generation, entry.interrupting == interruption,
                                          !stopping, entry.snapshot.status != .closed else { return }
                                    stopTurn(entry)
                                    drainInbox(entry)
                                }
                            }
                            touch(entry)
                        }
                    } else if let approval = Self.answeredRequest(request) {
                        if let index = entry.snapshot.items.firstIndex(where: { $0.id == approval }) {
                            entry.snapshot.items[index].isComplete = true
                        }
                        if entry.snapshot.status == .waiting,
                           !entry.snapshot.items.contains(where: { $0.kind == .approval && !$0.isComplete }) {
                            entry.snapshot.status = .working
                            updateTurn(entry, status: .working)
                        }
                        touch(entry)
                    }
                }
                persist(entry)
                continuation.resume(returning: entry.snapshot)
                self.drainInbox(entry)
                if entry.snapshot.status == .idle { self.scheduleIdleRetire(entry) }
            }
        }
    }

    private func receive(_ event: AgentRuntimeEvent, session: SessionId, generation: UUID) {
        guard !stopping, let entry = entries[session], entry.generation == generation,
              entry.snapshot.status != .closed else { return }
        heard(entry)
        if let logger = AgentProtocolLogger.shared, let record = AgentProtocolLogger.canonical(event) {
            logger.log(session: session.description, stream: .canonical, payload: record)
        }
        if entry.stagingToolImages {
            guard !entry.deferredEventOverflow else { return }
            let bytes = deferredBytes(event)
            guard entry.deferredEvents.count < 512,
                  bytes <= Self.maximumDeferredEventBytes - entry.deferredEventBytes else {
                // Stop the producer instead of retaining an unbounded stream
                // behind slow disk I/O. The failure follows the in-flight image.
                entry.deferredEventOverflow = true
                entry.deferredEvents = [.failure("Agent output exceeded the pending media limit. Send a message to resume.")]
                entry.deferredEventBytes = 0
                let runtime = entry.runtime
                Task { runtime?.stop() }
                return
            }
            entry.deferredEvents.append(event)
            entry.deferredEventBytes += bytes
            return
        }
        if case .toolItem(let item, let images) = event {
            guard item.id.utf8.count <= 1024 else { return }
            let directory = root.appendingPathComponent("attachments", isDirectory: true)
                .appendingPathComponent(session.description, isDirectory: true)
                .appendingPathComponent(AgentToolImages.directoryName(item: item.id), isDirectory: true)
            entry.stagingToolImages = true
            let stage = stageToolImages
            Task { [weak self] in
                var stored = item
                do { try await runBlocking { try stage(images, directory) } }
                catch { stored.detail = (stored.detail ?? "") + "\nImage storage failed: " + error.localizedDescription }
                let completed = stored
                self?.queue.async { [weak self] in
                    guard let self, !self.stopping, entry.generation == generation,
                          entry.snapshot.status != .closed else { return }
                    let deferred = entry.deferredEvents
                    entry.stagingToolImages = false
                    entry.deferredEvents.removeAll()
                    entry.deferredEventBytes = 0
                    entry.deferredEventOverflow = false
                    self.receive(.item(completed), session: session, generation: generation)
                    for event in deferred { self.receive(event, session: session, generation: generation) }
                }
            }
            return
        }
        // The provider answered: it is no longer starting. An activity of its own replaces it.
        if entry.snapshot.activity?.kind == .starting {
            if case .activity = event {} else { entry.snapshot.activity = nil }
        }
        switch event {
        case .toolItem: return
        case .status(.closed) where entry.interrupting != nil:
            // A runtime with no turn to interrupt yet, such as a Codex compaction
            // that has not started, stops its process. The conversation carries on.
            stopTurn(entry)
            settleSubmission(entry)
            drainInbox(entry)
            return
        case .item(var item):
            guard item.id.utf8.count <= 1024 else { return }
            keepFullOutput(&item, entry: entry)
            if item.workContext?.itemType == "compaction", item.isComplete, entry.projectId != nil,
               parents.contains(session) || queuedThreads?.awaits(session) == true { entry.restatesBoard = true }
            if item.kind == .approval, !item.isComplete,
               !entry.snapshot.items.contains(where: { $0.id == item.id }),
               entry.snapshot.items.filter({ $0.kind == .approval && !$0.isComplete }).count >= 128 {
                receive(.failure("Too many pending approvals. The agent was stopped."), session: session,
                        generation: generation)
                return
            }
            if let index = entry.snapshot.items.firstIndex(where: { $0.id == item.id }) {
                entry.snapshot.items[index] = observedItem(item, entry: entry, previous: entry.snapshot.items[index])
            } else { entry.snapshot.items.append(observedItem(item, entry: entry)) }
        case .itemUpdate(let item):
            guard let index = entry.snapshot.items.firstIndex(where: { $0.id == item.id }) else { return }
            entry.snapshot.items[index] = observedItem(item, entry: entry, previous: entry.snapshot.items[index])
        case .removeItem(let id):
            // Only the provider's own answers are withdrawn; nothing the user wrote or decided.
            guard let index = entry.snapshot.items.firstIndex(where: { $0.id == id && $0.kind == .assistant }) else { return }
            entry.snapshot.items.remove(at: index)
        case .usageLimits(let limits):
            onUsageLimits?(entry.snapshot.providerID, limits)
            return
        case .textDelta(let id, let text):
            guard id.utf8.count <= 1024 else { return }
            if let index = entry.snapshot.items.firstIndex(where: { $0.id == id }) {
                entry.snapshot.items[index].text += text
                entry.snapshot.items[index].updatedAt = Date()
            } else {
                entry.snapshot.items.append(observedItem(AgentChatItem(id: id, kind: .assistant,
                                                         text: text, isComplete: false), entry: entry))
            }
        case .status(let status):
            // A turn the provider reported failed ends failed, though its runtime goes on.
            let failedTurn = entry.snapshot.turns?.last.map { $0.completedAt == nil && $0.failure != nil } == true
            let ended = status == .idle && entry.interrupting == nil
                && (entry.snapshot.status == .working || entry.snapshot.status == .waiting)
            // Only a turn that ended by itself counts as progress; a failed one (such as a usage
            // limit) keeps its failover count and failed providers, so failover stops after
            // `AgentUsageResume.maxFailovers` and never returns to a provider that already failed.
            if ended, !failedTurn {
                entry.hasSuccessfulTurn = true
                entry.failoverAttempts = 0
                entry.failedLimitProviders = []
            }
            entry.snapshot.status = status
            let outcome: AgentChatTurn.Outcome? = status == .idle ? (entry.interrupting == nil ? (failedTurn ? .failed : .completed) : .interrupted)
                : status == .failed ? .failed : status == .closed ? .cancelled : nil
            updateTurn(entry, status: status, outcome: outcome)
            updateAttention(entry, endedTurn: ended || status == .failed, failed: status == .failed || failedTurn)
            // A turn a usage limit failed, whose provider carries on, resumes at the reset too.
            if failedTurn, status == .idle { scheduleUsageResume(entry) }
            if status == .idle, entry.interrupting != nil {
                entry.interrupting = nil
                entry.snapshot.items.append(AgentChatItem(kind: .notice, text: "Agent interrupted."))
            }
            if status == .failed { retireRuntime(entry, reason: "the provider stopped") }
            if status == .closed { retireRuntime(entry, reason: entry.interrupting == nil ? "the provider stopped" : nil) }
            if status == .idle || status == .failed || status == .closed {
                Self.finishItems(&entry.snapshot.items)
                // A retry ends with its turn; a usage warning stays until the provider changes it.
                if entry.snapshot.activity?.kind == .retrying || entry.snapshot.activity?.kind == .rateLimited { entry.snapshot.activity = nil }
            }
        case .providerSession(let id):
            guard id.utf8.count <= 4096 else {
                receive(.failure("The agent returned an invalid session identifier."), session: session,
                        generation: generation)
                return
            }
            guard entry.snapshot.providerSession != id else { return }
            entry.snapshot.providerSession = id
            entry.recoveredMissingSession = false
            entry.forkSource = nil
            entry.forkPoint = nil
            entry.lastProviderMessage = nil
            entry.handoffFrom = nil
        case .providerMessage(let id):
            guard id.utf8.count <= 4096 else { return }
            entry.lastProviderMessage = id
            // Saved with the next change, though the transcript didn't change for it.
            entry.savedRevision = nil
            return
        case .contextUsage(let usage):
            guard usage.usedTokens >= 0, usage.contextWindow.map({ $0 > 0 }) ?? true,
                  entry.snapshot.contextUsage != usage else { return }
            entry.snapshot.contextUsage = usage
        case .subagents(let subagents):
            let listed = subagents.isEmpty ? nil : subagents.prefix(AgentSubagent.maxCount).map { agent in
                var agent = agent
                agent.steps = agent.toolUseID.flatMap { entry.subagentSteps[$0]?.count }
                agent.stepsRevision = agent.toolUseID.flatMap { subagentStore.revision(session: session, toolUseID: $0) }
                // A stop asked for holds until the provider says the agent ended.
                if agent.status == .running, agent.stopRequested == nil {
                    agent.stopRequested = entry.snapshot.subagents?.first { $0.id == agent.id }?.stopRequested
                }
                subagentStore.update(session: session, agent: agent)
                return agent
            }
            guard entry.snapshot.subagents != listed else { return }
            entry.snapshot.subagents = listed
        case .subagentSteps(let toolUseID, let items):
            guard toolUseID.utf8.count <= 1024 else { return }
            if entry.subagentSteps[toolUseID] == nil, entry.subagentSteps.count >= AgentSubagentTranscript.maxAgents,
               let oldest = entry.subagentSteps.keys.first(where: { key in
                   !(entry.snapshot.subagents ?? []).contains { $0.toolUseID == key && $0.status == .running }
               }) {
                entry.subagentSteps.removeValue(forKey: oldest)
            }
            let previous = entry.subagentSteps[toolUseID]
            entry.subagentSteps[toolUseID] = items
            let index = entry.snapshot.subagents?.firstIndex(where: { $0.toolUseID == toolUseID })
            // Steps that changed in place leave their count alone; the revision tells clients.
            guard let revision = subagentStore.record(session: session, repository: entry.snapshot.repository, toolUseID: toolUseID,
                                                      agent: index.flatMap { entry.snapshot.subagents?[$0] },
                                                      previous: previous, items: items, revision: entry.snapshot.revision &+ 1),
                  let index else { return }
            entry.snapshot.subagents?[index].steps = items.count
            entry.snapshot.subagents?[index].stepsRevision = revision
        case .turnUsage(let usage):
            guard let index = entry.snapshot.turns?.indices.last, entry.snapshot.turns?[index].completedAt == nil else { return }
            entry.snapshot.turns?[index].usage = usage
        case .activity(let activity):
            guard entry.snapshot.activity != activity else { return }
            entry.snapshot.activity = activity
        case .providerTurn(let reason):
            // A turn the provider began itself gets a record like a sent one, so the
            // conversation shows it working and Stop can end it. A send in flight
            // already owns the turn; the runtime holds it until this one ends.
            guard entry.snapshot.status == .idle, !entry.submitting, entry.deliveryID == nil else { return }
            let anchor = observedItem(AgentChatItem(kind: .user, text: String(reason.prefix(1024)),
                workContext: .init(itemType: AgentChatItem.providerTurnType)), entry: entry)
            entry.snapshot.items.append(anchor)
            entry.snapshot.turns = (entry.snapshot.turns ?? []) + [AgentChatTurn(userItemID: anchor.id, startedAt: Date())]
            entry.snapshot.status = .working
            updateTurn(entry, status: .working)
        case .planMode(let enabled):
            entry.snapshot.planMode = enabled
            persist(entry)
        case .nativePermissionMode(let mode):
            // The provider refused the mode asked for, and runs in its default.
            entry.snapshot.nativePermissionMode = mode
            persist(entry)
        case .approvalGrant(let grant):
            if !entry.approvalGrants.contains(grant) { entry.approvalGrants.append(grant) }
            return
        case .claudeRateLimit(let update):
            onClaudeRateLimit?(providers(entry.snapshot.providerID, entry.snapshot.provider).id, update)
            return
        case .commandDescriptors(let descriptors):
            entry.snapshot.commandDescriptors = Array(descriptors.filter(\.isValid).prefix(256))
            onCommandDescriptors?(entry.snapshot.provider, entry.snapshot.repository, entry.snapshot.commandDescriptors ?? [])
        case .commands(let commands):
            entry.snapshot.commands = Array(commands.filter {
                !$0.isEmpty && $0.utf8.count <= 128 &&
                $0.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "-_:.".unicodeScalars.contains($0) }
            }.prefix(256))
        case .resolvedModel(let model):
            guard !model.isEmpty, model.utf8.count <= 256, !model.contains("\0"),
                  entry.snapshot.resolvedModel != model else { return }
            entry.snapshot.resolvedModel = model
        case .failure(let message):
            // What failed, typed, so clients can offer the step that helps; the provider's
            // own words go to the notice's detail, redacted.
            noteRateLimit(entry)
            let limited = entry.snapshot.turns?.last.map { $0.completedAt == nil && $0.rateLimit != nil } == true
            let failure = AgentFailureClassifier.classify(message, provider: entry.snapshot.provider.name, kind: limited ? .usageLimit : nil)
            endRuntime(entry, failing: failure)
        case .runtimeFailed(let failure):
            if failure.kind == .sessionNotFound, recoverMissingSession(entry, failure) { break }
            noteRateLimit(entry)
            endRuntime(entry, failing: failure)
        case .turnFailed(let failure):
            // The turn ends failed when the runtime reports its status; the runtime, its process
            // and its background agents carry on. A failure the next prompt would meet holds
            // the queue at once; any other does when it repeats, as an error every turn meets
            // would otherwise fail every queued prompt in turn.
            noteRateLimit(entry)
            recordFailure(entry, failure)
            let lastTwo = (entry.snapshot.turns ?? []).suffix(2)
            let repeated = lastTwo.count == 2 && lastTwo.allSatisfy { $0.failure != nil }
            if failure.holdsQueue || repeated {
                do {
                    let wasPaused = entry.inbox.paused
                    try mutateInbox(entry) { $0.paused = true }
                    // The failed prompt itself may still show as delivering; the notice is for
                    // prompts left waiting.
                    if !failure.holdsQueue, !wasPaused, entry.inbox.records.contains(where: { $0.display?.state == .queued }) {
                        entry.snapshot.items.append(observedItem(AgentChatItem(kind: .notice,
                            text: "The queue is paused because messages failed twice in a row. Resume it once the problem is solved."), entry: entry))
                    }
                } catch { entry.inboxError = error.localizedDescription }
            }
        case .providerSessionLost:
            // As for a handoff: the new session reads the transcript, and neither the old
            // session nor its fork points carry on, so earlier turns no longer rewind.
            let title = providers(entry.snapshot.providerID, entry.snapshot.provider).title
            entry.snapshot.providerSession = nil
            entry.forkSource = nil
            entry.forkPoint = nil
            entry.lastProviderMessage = nil
            entry.turnForkPoints.removeAll()
            for index in (entry.snapshot.turns ?? []).indices { entry.snapshot.turns?[index].rewindable = false }
            entry.handoffFrom = entry.handoffFrom ?? "an earlier \(title) session"
            persist(entry)
        case .sessionTitle(let title):
            // Kept with the conversation, so it shows in its views and survives a restart,
            // even when it comes before the provider names its session.
            let title = title.map { String($0.prefix(256)) }
            guard entry.snapshot.providerTitle != title else { return }
            entry.snapshot.providerTitle = title
            titles?.record(title, for: entry.snapshot)
            persist(entry)
        }
        touch(entry)
        if entry.snapshot.status == .idle || entry.snapshot.status == .failed || entry.snapshot.status == .closed {
            persist(entry)
        }
        if entry.snapshot.status == .failed || entry.snapshot.status == .closed {
            settleSubmission(entry)
            do { try mutateInbox(entry) { $0.paused = true } }
            catch { entry.inboxError = error.localizedDescription }
            switch event {
            case .failure, .runtimeFailed: scheduleUsageResume(entry)
            default: break
            }
        }
        drainInbox(entry)
        if case .providerSession = event { persist(entry) }
        if entry.snapshot.status == .idle {
            putAwayReported(entry)
            maybeRolloverCoordinator(entry)
            if entry.snapshot.status == .idle { scheduleIdleRetire(entry) }
        } else {
            cancelIdleRetire(entry)
        }
    }

    /// A new conversation `id` holding `from`'s transcript and choices. Its
    /// provider forks `from`'s conversation on the first message, so neither
    /// sees what the other says next. Claude forks at the message `from` had
    /// reached when the fork was made; Codex forks the whole thread as it is
    /// at the first message.
    private func fork(_ id: SessionId, from: SessionId, into repository: RepositoryId?, caller: SessionId?) throws -> AgentChatSnapshot {
        guard let source = entries[from] else { throw ServiceError.unknownSession(from) }
        let repository = repository ?? source.snapshot.repository
        if let entry = entries[id] {
            guard entry.snapshot.repository == repository else {
                throw ServiceError(.badRequest, "This agent session ID is already in use")
            }
            return entry.snapshot
        }
        guard !stopping else { throw ServiceError(.badRequest, "The server is stopping") }
        try refuseUnreadable(id)
        let ceiling = try admitChild(of: caller)
        let folder = try repositoryDirectory(repository)
        // A fork in its source's repository keeps working where the source does.
        let directory = repository == source.snapshot.repository ? source.directory : folder
        try checkDirectory(directory)
        var snapshot = source.snapshot
        snapshot.session = id
        snapshot.repository = repository
        snapshot.revision = 0
        snapshot.status = .idle
        snapshot.turns = nil
        // The source's queue and agents stay with it: the fork has no ledger for those
        // prompts, so they could never be sent, and its provider runs none of those agents.
        snapshot.queuedPrompts = nil
        snapshot.queuePaused = nil
        snapshot.subagents = nil
        adopt(&snapshot, by: caller, ceiling: ceiling)
        snapshot.items = snapshot.items.filter { $0.kind != .approval || $0.isComplete }
        Self.finishItems(&snapshot.items)
        let entry = Entry(snapshot, directory: directory)
        entry.hasSuccessfulTurn = source.hasSuccessfulTurn
        if let pending = source.forkSource {
            entry.forkSource = pending
            entry.forkPoint = source.forkPoint
        } else {
            entry.forkSource = source.snapshot.providerSession
            entry.forkPoint = source.lastProviderMessage
        }
        entries[id] = entry
        touch(entry)
        persist(entry)
        return entry.snapshot
    }

    /// A new conversation `id` with what `from` said before its user message `at`. Claude
    /// resumes `from`'s provider conversation at the message that turn began after; Codex
    /// forks `from`'s thread at the turn before it.
    private func fork(_ id: SessionId, from: SessionId, into repository: RepositoryId?, at: String,
                      caller: SessionId?) throws -> AgentChatSnapshot {
        guard let source = entries[from] else { throw ServiceError.unknownSession(from) }
        let repository = repository ?? source.snapshot.repository
        if let entry = entries[id] {
            guard entry.snapshot.repository == repository else { throw ServiceError(.badRequest, "This agent session ID is already in use") }
            return entry.snapshot
        }
        guard !stopping else { throw ServiceError(.badRequest, "The server is stopping") }
        try refuseUnreadable(id)
        let ceiling = try admitChild(of: caller)
        guard Self.forksAtTurns(source.snapshot.provider) else {
            throw ServiceError(.badRequest, "\(source.snapshot.provider.name) can fork a conversation only at its latest message.")
        }
        guard let index = source.snapshot.items.firstIndex(where: { $0.id == at && $0.kind == .user && !$0.isProviderTurn }) else {
            throw ServiceError(.badRequest, "That message is not in this conversation.")
        }
        let first = !source.snapshot.items[..<index].contains { $0.kind == .user }
        let point = source.turnForkPoints[at]
        guard first || point != nil else {
            throw ServiceError(.badRequest, "This message predates fork points. Fork from the latest message instead.")
        }
        let folder = try repositoryDirectory(repository)
        let directory = repository == source.snapshot.repository ? source.directory : folder
        try checkDirectory(directory)
        var snapshot = source.snapshot
        snapshot.session = id
        snapshot.repository = repository
        snapshot.revision = 0
        snapshot.status = .idle
        snapshot.turns = nil
        snapshot.subagents = nil
        snapshot.queuedPrompts = nil
        snapshot.queuePaused = nil
        snapshot.omittedItems = nil
        snapshot.contextUsage = nil
        snapshot.providerSession = point?.session
        adopt(&snapshot, by: caller, ceiling: ceiling)
        snapshot.items = source.snapshot.items[..<index].filter { $0.kind != .approval || $0.isComplete }
        Self.finishItems(&snapshot.items)
        let entry = Entry(snapshot, directory: directory)
        entry.hasSuccessfulTurn = !first
        entry.forkSource = point?.session
        entry.forkPoint = point?.message
        entries[id] = entry
        touch(entry)
        persist(entry)
        return entry.snapshot
    }

    /// Provider conversations that open Tab conversations continue.
    func openProviderSessions() -> Set<String> {
        queue.sync {
            Set(entries.values.filter { $0.snapshot.status != .closed }.compactMap(\.snapshot.providerSession))
        }
    }

    /// Continues a conversation a provider CLI saved outside Tab; see `AgentHistoryImport`.
    /// `transcript` reads the saved conversation for the repository's folder.
    func importHistory(_ request: AgentHistoryImport,
                       transcript: @escaping @Sendable (String) throws -> AgentHistoryTranscript) async throws -> AgentChatSnapshot {
        try request.validate()
        if let existing = try queue.sync(execute: { try importTarget(request) }) { return existing }
        let directory = try queue.sync { () throws -> String in
            let directory = try repositoryDirectory(request.repository)
            try checkDirectory(directory)
            return directory
        }
        let attachments = root.appendingPathComponent("attachments", isDirectory: true)
            .appendingPathComponent(request.session.description, isDirectory: true)
        let saved = try await runBlocking { () throws -> AgentHistoryTranscript in
            var saved = try transcript(directory)
            // The person's images are stored as their messages' attachments, as if sent here.
            for (index, item) in saved.items.enumerated() {
                guard let images = saved.images[item.id], item.id.utf8.count <= 1024,
                      let staged = try? AgentAttachments.stageToolImages(images,
                          root: attachments.appendingPathComponent(AgentToolImages.directoryName(item: item.id), isDirectory: true)) else { continue }
                try? AgentAttachments.record(staged, root: attachments.appendingPathComponent(AgentToolImages.directoryName(item: item.id), isDirectory: true))
                saved.items[index].attachments = staged.map(\.attachment.descriptor)
            }
            saved.images = [:]
            return saved
        }
        return try queue.sync {
            if let existing = try importTarget(request) { return existing }
            var snapshot = entries[request.session]?.snapshot
                ?? AgentChatSnapshot(session: request.session, repository: request.repository, provider: request.provider)
            snapshot.provider = request.provider
            snapshot.providerID = request.providerID
            snapshot.providerSession = request.providerSession
            snapshot.model = nil
            snapshot.reasoningEffort = nil
            snapshot.resolvedModel = saved.resolvedModel
            snapshot.contextUsage = nil
            snapshot.turns = AgentHistoryTranscript.turns(saved.items)
            snapshot.status = .idle
            snapshot.items = saved.items
            Self.finishItems(&snapshot.items)
            snapshot.items.append(AgentChatItem(kind: .notice,
                text: "Continued from \(providers(request.providerID, request.provider).title). New messages carry on this conversation."))
            let entry = Entry(snapshot, directory: directory)
            entry.hasSuccessfulTurn = true
            entries[request.session] = entry
            touch(entry)
            persist(entry)
            return entry.snapshot
        }
    }

    /// The conversation that already continues `request`'s, or `nil` when
    /// `request.session` is free to take it.
    private func importTarget(_ request: AgentHistoryImport) throws -> AgentChatSnapshot? {
        guard !stopping else { throw ServiceError(.badRequest, "The server is stopping") }
        if let existing = entries.values.first(where: {
            $0.snapshot.status != .closed && $0.snapshot.provider == request.provider
                && $0.snapshot.providerSession == request.providerSession
        }) {
            return existing.snapshot
        }
        guard let entry = entries[request.session] else { return nil }
        guard entry.snapshot.repository == request.repository, entry.snapshot.items.isEmpty, entry.snapshot.providerSession == nil,
              entry.snapshot.status == .idle, entry.runtime == nil, !entry.submitting, !entry.hasSuccessfulTurn else {
            throw ServiceError(.badRequest, "This agent session ID is already in use")
        }
        return nil
    }

    private func interrupted(_ entry: Entry, message: String) {

        entry.snapshot.status = .failed
        updateTurn(entry, status: .failed, outcome: .interrupted)
        entry.snapshot.revision &+= 1
        Self.finishItems(&entry.snapshot.items)
        entry.snapshot.items.append(AgentChatItem(kind: .notice, text: message))
        bound(entry)
    }

    /// Ends a turn the user stopped by stopping its provider. The conversation stays
    /// usable: the next message resumes it in a new provider process.
    private func stopTurn(_ entry: Entry) {
        retireRuntime(entry, reason: "the response was stopped")
        entry.snapshot.status = .idle
        updateTurn(entry, status: .idle, outcome: .interrupted)
        Self.finishItems(&entry.snapshot.items)
        entry.snapshot.items.append(AgentChatItem(kind: .notice, text: "Agent interrupted."))
        touch(entry)
        persist(entry)
    }

    private func close(_ entry: Entry) {
        guard entry.snapshot.status != .closed else { return }
        cancelInboxWake(entry)
        cancelIdleRetire(entry)
        entry.deliveryCancelled = true
        if !entry.inbox.visible.isEmpty {
            do {
                // Queued prompts the user agreed to cancel go; ones that may have reached
                // the agent stay, held for review when the conversation is reopened.
                try mutateInbox(entry) { inbox in
                    inbox.paused = true
                    for index in inbox.records.indices where inbox.records[index].display?.state == .queued {
                        inbox.records[index].prompt = nil; inbox.records[index].display = nil
                    }
                }
            } catch { entry.snapshot.items.append(AgentChatItem(kind: .notice, text: "Could not save queue cancellation: " + error.localizedDescription)) }
        }
        endJobs(of: entry.snapshot.session)
        retireRuntime(entry)
        entry.snapshot.status = .closed
        entry.closedAt = now()
        updateTurn(entry, status: .closed, outcome: .cancelled)
        Self.finishItems(&entry.snapshot.items)
        touch(entry)
        persist(entry)
        settleSubmission(entry)
    }

    /// Save the archive and reset atomically before publishing the new context.
    private func clear(_ entry: Entry, archive id: SessionId, revision: UInt64, reply: Reply) throws {
        if entry.snapshot.resetID == id { reply.resume(returning: entry.snapshot); return }
        guard !stopping, entry.snapshot.revision == revision, entries[id] == nil else {
            throw AgentRuntimeError("The conversation changed. Review it before clearing.")
        }
        guard !restoreHoldsWork(entry) else {
            throw AgentRuntimeError("Files are being restored for this conversation. Clear it when the restore finishes.")
        }
        guard !entry.submitting, entry.deliveryID == nil,
              entry.snapshot.status == .idle || entry.snapshot.status == .failed || entry.snapshot.status == .closed,
              entry.inbox.visible.isEmpty,
              entry.snapshot.subagents?.contains(where: { $0.status == .running }) != true else {
            throw AgentRuntimeError("Stop active work and remove queued prompts before clearing. Your conversation is kept.")
        }
        let session = entry.snapshot.session
        let oldEarlier = earlierFile(session: session)
        var archived = entry.snapshot
        archived.session = id; archived.status = .closed; archived.resetID = nil
        let saved = Saved(turnForkPoints: entry.turnForkPoints, snapshot: archived, directory: entry.directory,
            hasSuccessfulTurn: entry.hasSuccessfulTurn, forkSource: entry.forkSource, forkPoint: entry.forkPoint,
            lastProviderMessage: entry.lastProviderMessage, archived: true, closedAt: now(),
            retention: entry.retention == .keep ? nil : entry.retention)
        var fresh = AgentChatSnapshot(session: session, repository: archived.repository, provider: archived.provider,
            model: archived.model, reasoningEffort: archived.reasoningEffort, accessMode: archived.accessMode,
            revision: archived.revision + 1)
        fresh.resetID = id; fresh.planMode = archived.planMode; fresh.nativePermissionMode = archived.nativePermissionMode
        fresh.commands = archived.commands; fresh.commandDescriptors = archived.commandDescriptors
        // Clearing keeps it in its tree: it still stops with, and reports to, its parent.
        fresh.parent = archived.parent
        var replacement = Saved(snapshot: fresh, directory: entry.directory, hasSuccessfulTurn: false)
        Self.carryProjectThread(from: entry, to: &replacement)
        entry.resetting = true
        retireRuntime(entry)
        let next = fresh
        let previous = archived
        writer.async { [self] in
            do {
                // Copy before committing: a failed archive leaves the original readable.
                subagentStore.release(session)
                for folder in ["attachments", "outputs", "checkpoints", AgentSubagentStore.folder] {
                    let source = root.appendingPathComponent(folder + "/" + session.description)
                    let target = root.appendingPathComponent(folder + "/" + id.description)
                    if FileManager.default.fileExists(atPath: source.path), !FileManager.default.fileExists(atPath: target.path) {
                        try FileManager.default.copyItem(at: source, to: target)
                    }
                }
                let archivedEarlier = root.appendingPathComponent("earlier/" + id.description + ".jsonl")
                if FileManager.default.fileExists(atPath: oldEarlier.path), !FileManager.default.fileExists(atPath: archivedEarlier.path) {
                    try FileManager.default.copyItem(at: oldEarlier, to: archivedEarlier)
                }
                try JSONEncoder().encode(saved).write(to: root.appendingPathComponent(id.description + ".json"), options: .atomic)
                try JSONEncoder().encode(replacement).write(to: root.appendingPathComponent(session.description + ".json"), options: .atomic)
                retainedCheckpointIDs[id] = retainedCheckpointIDs[session]
                retainedCheckpointIDs[session] = []
                // The archive now owns these files and Git refs. Retiring the old
                // session's checkpoints later must not delete the archive's refs.
                let originals = ["attachments", "outputs", "checkpoints", AgentSubagentStore.folder].map { root.appendingPathComponent($0 + "/" + session.description) } + [oldEarlier]
                for original in originals where FileManager.default.fileExists(atPath: original.path) {
                    do { try FileManager.default.removeItem(at: original) }
                    catch { ServerLog.error("cleared conversation files could not be retired: \(error)") }
                }
                queue.async { [self] in
                    let replacement = Entry(next, directory: entry.directory)
                    // Keep delivery identities so delayed retries cannot replay old messages.
                    replacement.inbox = entry.inbox
                    carryProjectThread(from: entry, to: replacement)
                    let archive = Entry(previous, directory: entry.directory)
                    archive.archived = true
                    archive.closedAt = saved.closedAt
                    archive.retention = entry.retention
                    archive.turnForkPoints = entry.turnForkPoints
                    archive.forkSource = entry.forkSource; archive.forkPoint = entry.forkPoint
                    archive.lastProviderMessage = entry.lastProviderMessage
                    entries[id] = archive
                    entries[session] = replacement
                    changed(session, next.revision)
                    activityChanged(next, entry.directory)
                    reply.resume(returning: next)
                }
            } catch {
                queue.async {
                    entry.resetting = false
                    reply.resume(throwing: error)
                }
            }
        }
    }

    /// What makes `entry` a project thread, for the record that replaces it after a clear or
    /// rewind. The archive is history, not a thread, so it never gets these.
    private static func carryProjectThread(from entry: Entry, to saved: inout Saved) {
        saved.projectId = entry.projectId
        saved.threadArchived = entry.threadArchived ? true : nil
        saved.threadProfile = entry.threadProfile
        saved.threadRoutingReason = entry.threadRoutingReason
        saved.threadGroup = entry.threadGroup
        saved.threadGroupSize = entry.threadGroupSize
        saved.groupSettled = entry.groupSettled ? true : nil
        saved.threadNotify = entry.threadNotify
        saved.threadLanes = entry.threadLanes.isEmpty ? nil : entry.threadLanes
        saved.threadFlow = entry.threadFlow
        saved.lastProjectContextFingerprint = entry.lastProjectContextFingerprint
    }

    /// As `carryProjectThread(from:to:)` for the replacing entry, keeping the project index in
    /// step. Call on `queue`.
    private func carryProjectThread(from entry: Entry, to replacement: Entry) {
        replacement.projectId = entry.projectId
        replacement.threadArchived = entry.threadArchived
        replacement.threadProfile = entry.threadProfile
        replacement.threadRoutingReason = entry.threadRoutingReason
        replacement.threadGroup = entry.threadGroup
        replacement.threadGroupSize = entry.threadGroupSize
        replacement.groupSettled = entry.groupSettled
        replacement.threadNotify = entry.threadNotify
        replacement.threadLanes = entry.threadLanes
        replacement.threadFlow = entry.threadFlow
        replacement.lastProjectContextFingerprint = entry.lastProjectContextFingerprint
        let session = replacement.snapshot.session
        projectIndexLock.withLock {
            sessionProjects[session] = entry.projectId
            sessionLanes[session] = entry.threadLanes.isEmpty ? nil : entry.threadLanes
        }
    }

    /// The most a conversation keeps in memory of tools' whole outputs waiting for, or
    /// failing, their writes: past it the oldest are dropped, and read as missing.
    static let pendingOutputLimit = 32 * 1024 * 1024

    /// The bytes of `session`'s outputs kept in memory, for tests.
    func pendingOutputBytes(_ session: SessionId) -> Int {
        queue.sync { entries[session]?.pendingOutputs.values.reduce(0) { $0 + $1.text.utf8.count } ?? 0 }
    }

    /// The transcript keeps 16 KiB of a tool's output; a finished tool with more keeps the
    /// rest on disk, written by the persistence queue, so "Show full output" can read it.
    private func keepFullOutput(_ item: inout AgentChatItem, entry: Entry) {
        guard item.kind == .tool, item.isComplete || item.tool?.status != .running,
              let output = item.tool?.output, output.utf8.count > 16 * 1024 else { return }
        let command = item.tool?.presentsCommand == true
        item.tool?.fullOutputBytes = output.utf8.count
        let file = outputFile(session: entry.snapshot.session, item: item.id)
        let id = item.id, token = UUID()
        // A command's end matters most; any other tool's start. Bounded once, here, so the
        // copy kept in memory is no larger than the file.
        let bytes = command ? Data(output.utf8.suffix(AgentToolOutput.maximumBytes)) : Data(output.utf8.prefix(AgentToolOutput.maximumBytes))
        entry.pendingOutputs[id] = (token, String(decoding: bytes, as: UTF8.self))
        entry.pendingOutputOrder.removeAll { $0 == id }
        entry.pendingOutputOrder.append(id)
        // A failed write keeps its copy, so many of them could pile up: past the limit the
        // oldest go, and "Show full output" says they weren't kept.
        var total = entry.pendingOutputs.values.reduce(0) { $0 + $1.text.utf8.count }
        while total > Self.pendingOutputLimit, entry.pendingOutputOrder.count > 1 {
            let oldest = entry.pendingOutputOrder.removeFirst()
            total -= entry.pendingOutputs.removeValue(forKey: oldest)?.text.utf8.count ?? 0
        }
        writer.async { [weak self] in
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try bytes.write(to: file, options: .atomic)
            } catch {
                // The conversation keeps serving its copy in memory instead.
                return ServerLog.error("tool output not kept: \(error)")
            }
            // Only this write's copy: a later one for the same item is still on its way.
            self?.queue.async {
                if entry.pendingOutputs[id]?.write == token {
                    entry.pendingOutputs[id] = nil
                    entry.pendingOutputOrder.removeAll { $0 == id }
                }
            }
        }
    }

    /// Where items a conversation dropped past its size limit are kept, one JSON line each,
    /// for as long as the conversation is.
    private func earlierFile(session: SessionId) -> URL {
        let suffix = entries[session]?.snapshot.resetID.map { "-" + $0.description } ?? ""
        return root.appendingPathComponent("earlier", isDirectory: true).appendingPathComponent(session.description + suffix + ".jsonl")
    }

    private func archive(_ items: [AgentChatItem], session: SessionId) {
        let lines = items.compactMap { item -> Data? in
            // Each archived item is bounded like a retained one, so a page always fits a frame.
            guard let bounded = boundedItem(item, budget: 64 * 1024), var data = try? JSONEncoder().encode(bounded) else { return nil }
            data.append(0x0A)
            return data
        }
        guard !lines.isEmpty else { return }
        let file = earlierFile(session: session)
        writer.async {
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.seekToEnd()
                for line in lines { try handle.write(contentsOf: line) }
            } catch { ServerLog.error("agent earlier items not archived: \(error)") }
        }
    }

    /// A page of archived items, read on a blocking worker after earlier archive writes.
    private func earlierItems(session: SessionId, before: Int?, limit: Int) async throws -> AgentEarlierItems {
        let file = queue.sync { earlierFile(session: session) }
        let writer = writer, earlierArchive = earlierArchive
        return try await runBlocking { () throws -> AgentEarlierItems in
            writer.sync {}
            guard let lines = earlierArchive.lines(of: file) else { return AgentEarlierItems(items: [], start: 0, total: 0) }
            let end = min(before ?? lines.count, lines.count)
            var items: [AgentChatItem] = []
            var bytes = 0
            var start = end
            let decoder = JSONDecoder()
            while start > 0, items.count < limit {
                guard let item = try? decoder.decode(AgentChatItem.self, from: lines[start - 1]) else { start -= 1; continue }
                guard bytes + item.transcriptByteCount <= AgentEarlierItems.maxBytes else { break }
                bytes += item.transcriptByteCount
                items.insert(item, at: 0)
                start -= 1
            }
            return AgentEarlierItems(items: items, start: start, total: lines.count)
        }
    }

    private func outputFile(session: SessionId, item: String) -> URL {
        root.appendingPathComponent("outputs", isDirectory: true)
            .appendingPathComponent(session.description, isDirectory: true)
            .appendingPathComponent(AgentToolImages.directoryName(item: item) + ".txt")
    }

    /// Stops the provider process. Agents it still runs stop with it; `reason` says why
    /// in the transcript when that is news to the user.
    func retireRuntime(_ entry: Entry, reason: String? = nil) {
        cancelIdleRetire(entry)
        let running = entry.snapshot.subagents?.filter { $0.status == .running }.count ?? 0
        if running > 0, let reason {
            entry.snapshot.items.append(AgentChatItem(kind: .notice, text: AgentRuntime.stoppedAgents(running, because: reason)))
        }
        entry.subagentSteps.removeAll()
        subagentStore.providerEnded(session: entry.snapshot.session)
        entry.pendingSubmission?.task?.cancel()
        entry.generation = UUID()
        let runtime = entry.runtime
        entry.runtime = nil
        // A runtime ended before it answered never finished starting.
        if entry.snapshot.activity?.kind == .starting { entry.snapshot.activity = nil }
        entry.submitting = false
        entry.steering = false
        entry.approving.removeAll()
        entry.interrupting = nil
        entry.accessTask = nil
        // Its agents stop with its provider process.
        entry.snapshot.subagents = nil
        clearDeferredEvents(entry)
        Task { runtime?.stop() }
    }

    private static let maximumDeferredEventBytes = 8 * AgentChatAttachment.maxPayloadBytes + 512 * 1024

    private func deferredBytes(_ event: AgentRuntimeEvent) -> Int {
        switch event {
        case .item(let item), .itemUpdate(let item): return item.transcriptByteCount
        case .toolItem(let item, let images):
            var bytes = min(item.transcriptByteCount, Self.maximumDeferredEventBytes + 1)
            for image in images {
                guard image.data.count <= Self.maximumDeferredEventBytes - min(bytes, Self.maximumDeferredEventBytes) else {
                    return Self.maximumDeferredEventBytes + 1
                }
                bytes += image.data.count
            }
            return bytes
        case .commandDescriptors(let descriptors): return descriptors.reduce(0) { $0 + $1.name.utf8.count + $1.description.utf8.count + ($1.argumentHint?.utf8.count ?? 0) }
        case .commands(let commands): return commands.reduce(0) { $0 + $1.utf8.count }
        case .subagentSteps(_, let items): return items.reduce(128) { $0 + $1.transcriptByteCount }
        case .textDelta(_, let text), .failure(let text), .providerSession(let text), .resolvedModel(let text): return text.utf8.count
        default: return 128
        }
    }

    private func clearDeferredEvents(_ entry: Entry) {
        entry.stagingToolImages = false
        entry.deferredEvents.removeAll()
        entry.deferredEventBytes = 0
        entry.deferredEventOverflow = false
    }

    @discardableResult
    private func configureAccess(_ entry: Entry, runtime: any AgentSessionRuntime,
                                 mode: AgentAccessMode) -> Task<Void, Error> {
        let previous = entry.accessTask
        let grants = entry.alwaysAllowedTools.sorted().map { AgentApprovalGrant(tool: $0) } + entry.approvalGrants
        let native = entry.snapshot.nativePermissionMode
        let task = Task {
            // Preserve accepted mode-change order even when concurrent request Tasks start out of order.
            _ = try? await previous?.value
            try await runtime.setApprovalGrants(grants)
            try await runtime.setAccess(mode)
            try await runtime.setNativePermissionMode(native)
        }
        entry.accessTask = task
        return task
    }

    private func settleSubmission(_ entry: Entry) {
        guard let pending = entry.pendingSubmission else { return }
        entry.pendingSubmission = nil
        guard !pending.finished else { return }
        pending.finished = true
        pending.continuation.resume(returning: entry.snapshot)
    }

    /// Ends every item with its turn. A tool still running then never reported a
    /// result, so it was interrupted rather than left running forever.
    static func finishItems(_ items: inout [AgentChatItem]) {
        for index in items.indices {
            items[index].isComplete = true
            if items[index].tool?.status == .running { items[index].tool?.status = .interrupted }
        }
    }

    /// A tool's body travels once, in `tool`. Providers also put it in `detail` for older
    /// clients, which counted it twice against the transcript budget; every reader of a
    /// tool item falls back to `detail` only when `tool` has nothing.
    static func dropDuplicateDetail(_ item: inout AgentChatItem) {
        guard item.kind == .tool, let tool = item.tool, let detail = item.detail, !detail.isEmpty else { return }
        let exit = tool.exitCode.map { "\nExit code: \($0)" } ?? ""
        if detail == tool.output || detail == tool.input || detail == (tool.output ?? "") + exit { item.detail = nil }
    }

    private func observedItem(_ value: AgentChatItem, entry: Entry, previous: AgentChatItem? = nil) -> AgentChatItem {
        var item = value
        Self.dropDuplicateDetail(&item)
        item.questionnaire = item.questionnaire ?? previous?.questionnaire
        let now = Date()
        item.createdAt = item.createdAt ?? previous?.createdAt ?? item.tool?.startedAt ?? now
        item.updatedAt = item.updatedAt ?? now
        var context = item.workContext ?? previous?.workContext ?? AgentChatWorkContext()
        context.runID = context.runID ?? previous?.workContext?.runID
            ?? (item.kind == .user ? "native-turn:" + item.id : entry.snapshot.turns?.last.map { "native-turn:" + $0.userItemID })
        if context.itemType == nil {
            switch item.kind {
            case .user: context.itemType = "user_message"
            case .assistant: context.itemType = "assistant_message"
            case .approval: context.itemType = "approval_request"
            case .notice: context.itemType = "system_notice"
            case .tool:
                if item.tool?.presentsCommand == true { context.itemType = "command_execution" }
                else {
                    switch item.tool?.presentation {
                    case .fileChange: context.itemType = "file_change"
                    case .fileSearch: context.itemType = "file_search"
                    case .webSearch: context.itemType = "web_search"
                    default: context.itemType = "dynamic_tool"
                    }
                }
            }
        }
        item.workContext = context
        return item
    }

    func updateTurn(_ entry: Entry, status: AgentChatStatus, outcome: AgentChatTurn.Outcome? = nil) {
        guard var turns = entry.snapshot.turns, let index = turns.indices.last,
              turns[index].completedAt == nil else { return }
        let now = Date()
        turns[index].observe(status, at: now)
        if status == .idle || status == .failed || status == .closed {
            turns[index].completedAt = max(now, turns[index].startedAt)
            turns[index].outcome = outcome
            captureCompletedTurn(entry, turnID: turns[index].userItemID)
        }
        entry.snapshot.turns = turns
    }

    /// Startup recovery is idempotent: a final record can precede its transcript
    /// revision on disk, and a persisted baseline can outlive an interrupted run.
    private func restoreCheckpoints(_ entry: Entry) {
        let directory = root.appendingPathComponent("checkpoints", isDirectory: true)
            .appendingPathComponent(entry.snapshot.session.description, isDirectory: true)
        guard var turns = entry.snapshot.turns else { return }
        var pending: AgentCheckpointPending?
        for index in turns.indices where turns[index].checkpoint == nil {
            let id = turns[index].userItemID
            guard UUID(uuidString: id) != nil else { continue }
            if let data = try? Data(contentsOf: directory.appendingPathComponent(id + ".json")),
               let record = try? JSONDecoder().decode(AgentCheckpointRecord.self, from: data) {
                turns[index].checkpoint = record.summary(id: id)
                turns[index].checkpointStatus = AgentChatTurn.checkpointReady
            } else if index == turns.indices.last,
                      let data = try? Data(contentsOf: directory.appendingPathComponent("pending-" + id + ".json")),
                      let value = try? JSONDecoder().decode(AgentCheckpointPending.self, from: data),
                      value.turnID == id, value.before.directory == entry.directory {
                pending = value
                turns[index].checkpointStatus = AgentChatTurn.checkpointCapturing
            } else if turns[index].checkpointStatus?.state == .capturing {
                // The server stopped before the turn's baseline was saved, or after a later
                // turn began; what the turn changed can't be told apart now.
                turns[index].checkpointStatus = .init(state: .unavailable,
                    reason: "Tab stopped before this turn's file changes were recorded.", retryable: false)
            } else if turns[index].checkpointStatus?.retryable == true, index != turns.indices.last {
                turns[index].checkpointStatus?.retryable = false
            }
        }
        entry.snapshot.turns = turns
        if let pending {
            entry.baselineTask = Task { pending.before }
            // Already-terminal turns do not pass through updateTurn on startup.
            if turns.last?.completedAt != nil { captureCompletedTurn(entry, turnID: pending.turnID) }
        }
    }

    private func captureCompletedTurn(_ entry: Entry, turnID: String) {
        guard let baseline = entry.baselineTask else { return }
        entry.baselineTask = nil
        let directory = entry.directory
        let destination = root.appendingPathComponent("checkpoints", isDirectory: true)
            .appendingPathComponent(entry.snapshot.session.description, isDirectory: true)
        let store = checkpointStore
        entry.capturing += 1
        entry.checkpointTask = Task { [weak self] in
            guard let before = await baseline.value else {
                self?.queue.async { entry.capturing -= 1 }
                return
            }
            let result: Result<AgentTurnCheckpoint, Error>
            do {
                result = .success(try await runBlocking {
                    let after = try store.capture(directory: directory)
                    do {
                        let files = try store.files(from: before, to: after)
                        let id = turnID
                        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                        let record = AgentCheckpointRecord(before: before, after: after, files: files)
                        try JSONEncoder().encode(record).write(to: destination.appendingPathComponent(id + ".json"), options: .atomic)
                        return record.summary(id: id)
                    } catch {
                        try? store.remove(after)
                        throw error
                    }
                })
            } catch {
                // Keep the durable baseline pinned so a retry or restart recovery can try again.
                ServerLog.error("agent checkpoint unavailable: \(error)")
                result = .failure(error)
            }
            self?.queue.async { [weak self] in
                entry.capturing -= 1
                guard let self, !self.stopping, !entry.resetting, self.entries[entry.snapshot.session] === entry,
                      let index = entry.snapshot.turns?.firstIndex(where: { $0.userItemID == turnID }) else { return }
                switch result {
                case .success(let summary):
                    entry.snapshot.turns?[index].checkpoint = summary
                    entry.snapshot.turns?[index].checkpointStatus = AgentChatTurn.checkpointReady
                case .failure(let error):
                    let latest = index == (entry.snapshot.turns?.count ?? 0) - 1
                    entry.snapshot.turns?[index].checkpointStatus = .init(state: .unavailable,
                        reason: error.localizedDescription, retryable: latest)
                }
                self.touch(entry)
                self.persist(entry)
            }
        }
    }

    /// Sets the checkpoint status of the turn `turnID` began, unless it has its checkpoint.
    private func setCheckpointStatus(_ entry: Entry, turnID: String, _ status: AgentTurnCheckpointStatus) {
        guard !stopping, !entry.resetting, entries[entry.snapshot.session] === entry,
              let index = entry.snapshot.turns?.firstIndex(where: { $0.userItemID == turnID }),
              entry.snapshot.turns?[index].checkpoint == nil else { return }
        entry.snapshot.turns?[index].checkpointStatus = status
        touch(entry)
        persist(entry)
    }

    /// Records the turn's file changes again from its saved baseline, after recording them
    /// failed. Only the latest turn, once it ended, while its baseline is still pinned.
    private func retryCheckpoint(session: SessionId, turn: String) async throws -> AgentChatSnapshot {
        let pendingFile = root.appendingPathComponent("checkpoints", isDirectory: true)
            .appendingPathComponent(session.description, isDirectory: true)
            .appendingPathComponent("pending-" + turn + ".json")
        let directory = try queue.sync { () throws -> String in
            guard let entry = entries[session] else { throw ServiceError.unknownSession(session) }
            return entry.directory
        }
        let pending: AgentCheckpointPending? = try await runBlocking {
            guard let data = try? Data(contentsOf: pendingFile),
                  let value = try? JSONDecoder().decode(AgentCheckpointPending.self, from: data),
                  value.turnID == turn, value.before.directory == directory,
                  GitCommand().optionalText(directory, ["rev-parse", "--verify", "--quiet", value.before.reference]) != nil else { return nil }
            return value
        }
        return try queue.sync { () throws -> AgentChatSnapshot in
            guard !stopping, let entry = entries[session], !entry.resetting else {
                throw ServiceError(.badRequest, "The agent session is closed or the server is stopping")
            }
            guard let index = entry.snapshot.turns?.firstIndex(where: { $0.userItemID == turn }),
                  let status = entry.snapshot.turns?[index].checkpointStatus, status.state == .unavailable,
                  entry.snapshot.turns?[index].checkpoint == nil else {
                throw ServiceError(.badRequest, "This turn's file changes aren't waiting to be recorded again.")
            }
            guard status.retryable == true, index == (entry.snapshot.turns?.count ?? 0) - 1,
                  entry.snapshot.turns?[index].completedAt != nil, entry.baselineTask == nil, entry.capturing == 0 else {
                throw AgentRuntimeError("Recording can be tried again only for the latest finished turn.")
            }
            guard let pending else {
                entry.snapshot.turns?[index].checkpointStatus = .init(state: .unavailable,
                    reason: "The turn's original baseline is gone, so its file changes can't be recorded.", retryable: false)
                touch(entry)
                persist(entry)
                throw AgentRuntimeError("The turn's original baseline is gone, so its file changes can't be recorded.")
            }
            entry.snapshot.turns?[index].checkpointStatus = AgentChatTurn.checkpointCapturing
            entry.baselineTask = Task { pending.before }
            captureCompletedTurn(entry, turnID: turn)
            touch(entry)
            return entry.snapshot
        }
    }

    /// Edit from Here; see `AgentConversationRequest.rewind`. Files are restored first, under a
    /// reservation like a revert's; only once that succeeds is the conversation archived whole
    /// and rewound, so a refusal or failure leaves the transcript, provider context and files
    /// as they were, or says exactly which files changed.
    private func rewind(session: SessionId, at: String, archive id: SessionId, revision: UInt64,
                        restoreFiles: Bool, force: Bool) async throws -> AgentRewindReply {
        let folders = restoreFiles ? try await workspaceFolders(session) : [:]
        let directory = root.appendingPathComponent("checkpoints", isDirectory: true)
            .appendingPathComponent(session.description, isDirectory: true)
        let store = checkpointStore
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    guard let entry = entries[session] else { throw ServiceError.unknownSession(session) }
                    let affected = try rewindTurns(entry, at: at, archive: id, revision: revision)
                    if restoreFiles, let missing = affected.first(where: { $0.checkpoint == nil }) {
                        let number = (entry.snapshot.turns?.firstIndex(of: missing) ?? 0) + 1
                        throw AgentRuntimeError("Turn \(number) has no recorded file changes, so files can't be restored. Rewind and keep the files instead.")
                    }
                    let token = try admitRestore(entry, folders: folders, restoresFiles: restoreFiles)
                    let checkpoints = restoreFiles ? affected.compactMap { $0.checkpoint?.id } : []
                    restoreQueue.async { [self] in
                        let files = Result { () throws -> AgentRevertReply in
                            let records = try checkpoints.map {
                                try JSONDecoder().decode(AgentCheckpointRecord.self, from: Data(contentsOf: directory.appendingPathComponent($0 + ".json")))
                            }
                            return try AgentRestoreWork.rewind(records, force: force, store: store)
                        }
                        queue.async { [self] in
                            defer { restoreWork.leave() }
                            let reply = Reply { result in
                                continuation.resume(with: result.map { AgentRewindReply(snapshot: $0, files: (try? files.get()) ?? AgentRevertReply()) })
                            }
                            do {
                                let restored = try files.get()
                                guard restored.conflicts.isEmpty else {
                                    finishRestore(token, entry: entry)
                                    continuation.resume(returning: AgentRewindReply(snapshot: nil, files: restored))
                                    return
                                }
                                do {
                                    _ = try rewindTurns(entry, at: at, archive: id, revision: revision, restoring: true)
                                } catch {
                                    finishRestore(token, entry: entry)
                                    guard restored.reverted.isEmpty else {
                                        throw AgentRuntimeError("Restored \(restored.reverted.joined(separator: ", ")), but the conversation changed meanwhile, so it wasn't rewound: \(error.localizedDescription)")
                                    }
                                    throw error
                                }
                                commitRewind(entry, at: at, archive: id, token: token, restoredFiles: restored.reverted, reply: reply)
                            } catch {
                                if restoring[token] != nil { finishRestore(token, entry: entry) }
                                continuation.resume(throwing: error)
                            }
                        }
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// The turns rewinding `entry` to before its user message `at` removes, oldest first, or
    /// why it can't be rewound there now. With `restoring`, its own restore is under way.
    private func rewindTurns(_ entry: Entry, at: String, archive id: SessionId, revision: UInt64,
                             restoring: Bool = false) throws -> [AgentChatTurn] {
        guard !stopping else { throw ServiceError(.badRequest, "The server is stopping") }
        guard !entry.resetting else { throw AgentRuntimeError("The conversation is being cleared. Try again shortly.") }
        guard entry.snapshot.status != .closed else { throw ServiceError(.badRequest, "The agent session is closed") }
        guard entry.snapshot.revision == revision, entries[id] == nil else {
            throw AgentRuntimeError("The conversation changed. Review it before editing from here.")
        }
        guard entry.snapshot.provider == .claude || entry.snapshot.provider == .codex || entry.snapshot.provider.spec.wire == .acp else {
            throw ServiceError(.badRequest, "\(entry.snapshot.provider.name) can't continue from an earlier message. Use Edit as New Prompt or start a new conversation.")
        }
        guard entry.snapshot.items.contains(where: { $0.id == at && $0.kind == .user && !$0.isProviderTurn }),
              let index = entry.snapshot.turns?.firstIndex(where: { $0.userItemID == at }),
              entry.snapshot.turns?[index].rewindable == true else {
            throw ServiceError(.badRequest, "This conversation can't be rewound to that message.")
        }
        guard !entry.submitting, entry.deliveryID == nil,
              entry.snapshot.status == .idle || entry.snapshot.status == .failed,
              entry.inbox.visible.isEmpty,
              entry.snapshot.subagents?.contains(where: { $0.status == .running }) != true else {
            throw AgentRuntimeError("Stop active work and remove queued prompts before editing from here. Your conversation is kept.")
        }
        guard restoring || !restoreHoldsWork(entry) else {
            throw AgentRuntimeError("Files are being restored for this conversation. Try again when it finishes.")
        }
        guard entry.capturing == 0 else { throw AgentRuntimeError("Tab is still recording the last turn's changes. Try again shortly.") }
        return Array(entry.snapshot.turns?[index...] ?? [])
    }

    /// Archives `entry` whole as `id`, as a clear does, and leaves it holding only what came
    /// before its message `at`, its provider continuing from the message before it. The
    /// archive owns the removed turns' checkpoints; the conversation keeps the rest.
    private func commitRewind(_ entry: Entry, at: String, archive id: SessionId, token: UUID,
                              restoredFiles: [String], reply: Reply) {
        let session = entry.snapshot.session
        guard let cut = entry.snapshot.items.firstIndex(where: { $0.id == at }),
              let turnIndex = entry.snapshot.turns?.firstIndex(where: { $0.userItemID == at }) else {
            finishRestore(token, entry: entry)
            reply.resume(throwing: ServiceError(.badRequest, "This conversation can't be rewound to that message."))
            return
        }
        let turns = entry.snapshot.turns ?? []
        let removed = Set(turns[turnIndex...].map(\.userItemID))
        let first = !entry.snapshot.items[..<cut].contains { $0.kind == .user && !$0.isProviderTurn }
        // OpenCode on its own server forks its session at the turn; over ACP it can't.
        let nativePoint = entry.snapshot.provider == .openCode && !first ? entry.turnForkPoints[at] : nil
        let usesHandoff = entry.snapshot.provider.spec.wire == .acp && nativePoint == nil
        let point = (first || usesHandoff) ? nil : entry.turnForkPoints[at]
        let handoffTitle = (usesHandoff && !first) ? providers(entry.snapshot.providerID, entry.snapshot.provider).title : nil
        var archived = entry.snapshot
        archived.session = id; archived.status = .closed; archived.resetID = nil
        // The conversation keeps its earlier turns' checkpoints, so the archive doesn't show them.
        archived.turns = turns.map { turn in
            guard !removed.contains(turn.userItemID) else { return turn }
            var kept = turn
            kept.checkpoint = nil; kept.checkpointStatus = nil
            return kept
        }
        let saved = Saved(turnForkPoints: entry.turnForkPoints, snapshot: archived, directory: entry.directory,
            hasSuccessfulTurn: entry.hasSuccessfulTurn, forkSource: entry.forkSource, forkPoint: entry.forkPoint,
            lastProviderMessage: entry.lastProviderMessage, archived: true, closedAt: now(),
            retention: entry.retention == .keep ? nil : entry.retention)
        var fresh = entry.snapshot
        fresh.items = Array(entry.snapshot.items[..<cut])
        fresh.turns = Array(turns[..<turnIndex])
        fresh.revision = archived.revision + 1
        fresh.status = .idle
        fresh.resetID = id
        fresh.providerSession = point?.session
        fresh.contextUsage = nil
        fresh.activity = nil
        fresh.subagents = nil
        let kept = Set(fresh.items.lazy.filter { $0.kind == .user }.map(\.id))
        let forkPoints = entry.turnForkPoints.filter { kept.contains($0.key) }
        fresh.items.append(AgentChatItem(kind: .notice, text: restoredFiles.isEmpty
            ? "Rewound to before a message. The full conversation is kept in history."
            : "Rewound to before a message and restored \(restoredFiles.count == 1 ? "1 file" : "\(restoredFiles.count) files"). The full conversation is kept in history."))
        var replacement = Saved(turnForkPoints: forkPoints, alwaysAllowedTools: entry.alwaysAllowedTools.isEmpty ? nil : entry.alwaysAllowedTools.sorted(),
            snapshot: fresh, directory: entry.directory, hasSuccessfulTurn: !first,
            forkSource: point?.session, forkPoint: point?.message, lastProviderMessage: point?.message,
            handoffFrom: handoffTitle)
        Self.carryProjectThread(from: entry, to: &replacement)
        let oldEarlier = earlierFile(session: session)
        let newEarlier = root.appendingPathComponent("earlier", isDirectory: true)
            .appendingPathComponent(session.description + "-" + id.description + ".jsonl")
        entry.resetting = true
        // An ACP agent carries on in a new session of the same process, which reads the
        // conversation up to here, so the dev servers it started keep running. Others stop.
        let keepsRuntime = usesHandoff && entry.runtime != nil
        if keepsRuntime { cancelIdleRetire(entry) } else { retireRuntime(entry) }
        let next = fresh
        let previous = archived
        // Claude's auto-memory notes the removed turns wrote are put back as they were.
        let memoryRollback = entry.snapshot.provider == .claude && (first || point != nil) ? entry.snapshot.providerSession.map { session in
            (session: session, head: entry.lastProviderMessage, cursor: point?.message, directory: entry.directory,
             config: providers(entry.snapshot.providerID, .claude))
        } : nil
        writer.async { [self] in
            if let rollback = memoryRollback {
                let environment = AgentProviderLaunch.environment(rollback.config, base: AgentProcess.environment())
                let outcome = ClaudeAutoMemoryRollback.rollback(
                    configDirectory: ClaudeTaskList.configDirectory(environment: environment, directory: rollback.directory),
                    directory: rollback.directory, session: rollback.session, head: rollback.head, cursor: rollback.cursor)
                if !outcome.restored.isEmpty || !outcome.deleted.isEmpty || !outcome.skipped.isEmpty {
                    ServerLog.info("claude memory rollback: restored=\(outcome.restored.count) deleted=\(outcome.deleted.count) kept=\(outcome.skipped.count)")
                }
            }
            do {
                // Copy before committing: a failed archive leaves the original readable. The
                // conversation keeps its agents' steps too, since its earlier turns still show them.
                subagentStore.release(session)
                for folder in ["attachments", "outputs", AgentSubagentStore.folder] {
                    let source = root.appendingPathComponent(folder + "/" + session.description)
                    let target = root.appendingPathComponent(folder + "/" + id.description)
                    if FileManager.default.fileExists(atPath: source.path), !FileManager.default.fileExists(atPath: target.path) {
                        try FileManager.default.copyItem(at: source, to: target)
                    }
                }
                let checkpoints = root.appendingPathComponent("checkpoints/" + session.description)
                let archivedCheckpoints = root.appendingPathComponent("checkpoints/" + id.description)
                var moved: [URL] = []
                for file in (try? FileManager.default.contentsOfDirectory(at: checkpoints, includingPropertiesForKeys: nil)) ?? []
                    where file.pathExtension == "json" {
                    let name = file.deletingPathExtension().lastPathComponent
                    guard removed.contains(name.hasPrefix("pending-") ? String(name.dropFirst(8)) : name) else { continue }
                    try FileManager.default.createDirectory(at: archivedCheckpoints, withIntermediateDirectories: true)
                    let target = archivedCheckpoints.appendingPathComponent(file.lastPathComponent)
                    if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.copyItem(at: file, to: target) }
                    moved.append(file)
                }
                let archivedEarlier = root.appendingPathComponent("earlier/" + id.description + ".jsonl")
                if FileManager.default.fileExists(atPath: oldEarlier.path) {
                    for target in [archivedEarlier, newEarlier] where !FileManager.default.fileExists(atPath: target.path) {
                        try FileManager.default.copyItem(at: oldEarlier, to: target)
                    }
                }
                try JSONEncoder().encode(saved).write(to: root.appendingPathComponent(id.description + ".json"), options: .atomic)
                try JSONEncoder().encode(replacement).write(to: root.appendingPathComponent(session.description + ".json"), options: .atomic)
                retainedCheckpointIDs[id] = removed
                retainedCheckpointIDs[session] = (retainedCheckpointIDs[session] ?? []).subtracting(removed)
                // The archive now owns the removed turns' records and Git refs.
                for original in moved + (oldEarlier == newEarlier ? [] : [oldEarlier]) where FileManager.default.fileExists(atPath: original.path) {
                    do { try FileManager.default.removeItem(at: original) }
                    catch { ServerLog.error("rewound conversation files could not be retired: \(error)") }
                }
                queue.async { [self] in
                    let replacementEntry = Entry(next, directory: entry.directory)
                    replacementEntry.inbox = entry.inbox
                    replacementEntry.hasSuccessfulTurn = !first
                    replacementEntry.turnForkPoints = forkPoints
                    replacementEntry.alwaysAllowedTools = entry.alwaysAllowedTools
                    replacementEntry.forkSource = point?.session
                    replacementEntry.forkPoint = point?.message
                    replacementEntry.lastProviderMessage = point?.message
                    replacementEntry.handoffFrom = handoffTitle
                    carryProjectThread(from: entry, to: replacementEntry)
                    // The reservation moves to the conversation that replaces this one.
                    replacementEntry.reverts = entry.reverts
                    if keepsRuntime, let runtime = entry.runtime, runtime.leaveSession() {
                        // Its events reach the replacement, which takes the runtime's generation.
                        replacementEntry.runtime = runtime
                        replacementEntry.generation = entry.generation
                        entry.runtime = nil
                    } else if keepsRuntime {
                        retireRuntime(entry)
                    }
                    let archiveEntry = Entry(previous, directory: entry.directory)
                    archiveEntry.archived = true
                    archiveEntry.closedAt = saved.closedAt
                    archiveEntry.retention = entry.retention
                    archiveEntry.turnForkPoints = entry.turnForkPoints
                    archiveEntry.forkSource = entry.forkSource; archiveEntry.forkPoint = entry.forkPoint
                    archiveEntry.lastProviderMessage = entry.lastProviderMessage
                    entries[id] = archiveEntry
                    entries[session] = replacementEntry
                    finishRestore(token, entry: replacementEntry)
                    if replacementEntry.runtime != nil { scheduleIdleRetire(replacementEntry) }
                    recordItemRevisions(replacementEntry)
                    changed(session, next.revision)
                    activityChanged(next, entry.directory)
                    reply.resume(returning: next)
                }
            } catch {
                queue.async { [self] in
                    entry.resetting = false
                    finishRestore(token, entry: entry)
                    if entry.runtime != nil { scheduleIdleRetire(entry) }
                    let files = restoredFiles.isEmpty ? "" : " Restored files stay restored: " + restoredFiles.joined(separator: ", ") + "."
                    reply.resume(throwing: AgentRuntimeError("The conversation couldn't be rewound: " + error.localizedDescription + files))
                }
            }
        }
    }

    /// Called before removing a repository/worktree, including conversations never attached to a client.
    func close(repository: RepositoryId, directory: String? = nil) {
        queue.sync {
            for entry in entries.values {
                let inside = directory.map { WorktreeProcesses.isInside(Catalog.canonical(entry.directory),
                                                                        Catalog.canonical($0)) } ?? false
                if entry.snapshot.repository == repository || inside { close(entry) }
            }
        }
    }

    func shutdown() {
        let runtimes: [any AgentSessionRuntime] = queue.sync {
            stopping = true
            var runtimes: [any AgentSessionRuntime] = []
            for entry in entries.values {
                cancelInboxWake(entry)
                cancelIdleRetire(entry)
                entry.pendingSubmission?.task?.cancel()
                entry.generation = UUID()
                if let runtime = entry.runtime { runtimes.append(runtime) }
                entry.runtime = nil
                if entry.snapshot.status == .working || entry.snapshot.status == .waiting {
                    // A turn the user was stopping stays stopped.
                    entry.resumeAfterRestart = entry.interrupting == nil && !entry.archived
                        && AgentRestartResume.resumes(entry.snapshot, handoff: entry.handoffFrom != nil)
                    interrupted(entry, message: entry.resumeAfterRestart ? AgentRestartResume.stoppedNotice
                        : AgentRestartResume.interruptedNotice)
                }
                entry.submitting = false
                entry.approving.removeAll()
                entry.interrupting = nil
                entry.accessTask = nil
                clearDeferredEvents(entry)
                persist(entry)
                settleSubmission(entry)
            }
            updateActiveWork()
            return runtimes
        }
        if !runtimes.isEmpty {
            let group = DispatchGroup()
            for runtime in runtimes {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    runtime.stopAndWait(timeout: 1.5)
                    group.leave()
                }
            }
            _ = group.wait(timeout: .now() + 2.0)
        }
        // A restore under way finishes, and records what it did, before the store is let go.
        restoreWork.wait()
        writer.sync { subagentStore.flush() }
    }

    func refuseNewRequests() { queue.sync { stopping = true } }

    /// Takes requests again after a restart that refused them didn't happen.
    func allowNewRequests() { queue.sync { stopping = false } }

    /// Conversations a restart would cut short: working, waiting for an
    /// answer, sending, or running shells and subagents in the background.
    /// Idle conversations carry on in the next server.
    func pendingWork() -> [SessionId] {
        queue.sync { entries.values.filter(Self.isWorking).map(\.snapshot.session).sorted() }
    }

    /// Atomically checks that no conversation works and refuses new requests
    /// for a restart. A request either wins first and makes this fail, or
    /// observes the refusal.
    func tryRefuseIfNoWork() -> Bool {
        queue.sync {
            guard !stopping, !entries.values.contains(where: Self.isWorking) else { return false }
            stopping = true
            return true
        }
    }

    private static func isWorking(_ entry: Entry) -> Bool {
        if entry.snapshot.status == .closed { return false }
        return entry.snapshot.status == .working || entry.snapshot.status == .waiting || entry.submitting
            || entry.steering || entry.pendingSubmission != nil || !entry.approving.isEmpty
            || entry.snapshot.subagents?.contains(where: { $0.status == .running }) == true
    }

    /// Atomically checks ownership and reserves the store for an idle shutdown.
    /// A create either wins first and makes this fail, or observes the refusal.
    func tryRefuseIfIdle() -> Bool {
        queue.sync {
            guard !stopping,
                  !entries.values.contains(where: { $0.snapshot.status != .closed || $0.runtime != nil || $0.submitting }) else {
                return false
            }
            stopping = true
            return true
        }
    }

    func touch(_ entry: Entry) {
        guard !entry.resetting, entries[entry.snapshot.session] === entry else { return }
        activityChanged(activitySnapshot(entry), entry.directory)
        updateActiveWork()
        republishParent(of: entry)
        if entry.snapshot.status != .working { endSilence(entry) }
        watchForStall(entry)
        bound(entry)
        entry.snapshot.revision &+= 1
        recordItemRevisions(entry)
        if !entry.notifying {
            entry.notifying = true
            queue.asyncAfter(deadline: .now() + 0.05) { [self] in
                entry.notifying = false
                guard !stopping, !entry.resetting, entries[entry.snapshot.session] === entry else { return }
                changed(entry.snapshot.session, entry.snapshot.revision)
                // Settled for now: the parent hears of it when clients do.
                reportIfDue(entry)
            }
        }
        if !entry.checkpointing {
            entry.checkpointing = true
            // A working conversation changes many times a second, and each save encodes all
            // of it: at most one every two seconds bounds both the cost and what a crash loses.
            let working = entry.snapshot.status == .working || entry.snapshot.status == .waiting
            queue.asyncAfter(deadline: .now() + (working ? Self.workingSaveInterval : Self.idleSaveInterval)) { [self] in
                entry.checkpointing = false
                // A save asked for since already holds every change, unless that save failed.
                guard !stopping, entry.savedRevision != entry.snapshot.revision else { return }
                let streaming = entry.snapshot.status == .working || entry.snapshot.status == .waiting
                persist(entry, cleanup: !streaming)
            }
        }
    }

    private func updateActiveWork() {
        let active = !stopping && entries.values.contains { entry in
            entry.snapshot.status == .working
                || entry.snapshot.subagents?.contains(where: { $0.status == .running }) == true
        }
        guard active != hasActiveWork else { return }
        hasActiveWork = active
        activeWorkChanged(active)
    }

    /// Stamps each item that differs from the last revision with the current one. Items
    /// that didn't change share storage with their last copy, so comparing them is cheap.
    private func recordItemRevisions(_ entry: Entry) {
        var observed: [String: AgentChatItem] = [:]
        observed.reserveCapacity(entry.snapshot.items.count)
        for item in entry.snapshot.items {
            if entry.observedItems[item.id] != item { entry.itemRevisions[item.id] = entry.snapshot.revision }
            observed[item.id] = item
        }
        entry.observedItems = observed
        if entry.itemRevisions.count > observed.count * 2 + 64 {
            entry.itemRevisions = entry.itemRevisions.filter { observed[$0.key] != nil }
        }
    }

    /// The conversation relative to `revision`: everything when the client's revision isn't
    /// one this server can answer for, else only the items changed after it.
    private func delta(_ entry: Entry, since revision: UInt64) -> AgentChatDelta {
        var snapshot = entry.snapshot
        let ids = snapshot.items.map(\.id)
        if revision < snapshot.revision {
            snapshot.items = snapshot.items.filter { (entry.itemRevisions[$0.id] ?? .max) > revision }
            return AgentChatDelta(snapshot: snapshot, since: revision, itemIDs: ids)
        }
        // Equal: nothing changed. Newer than the server: a full answer the client can't apply.
        if revision == snapshot.revision { snapshot.items = [] }
        return AgentChatDelta(snapshot: snapshot, since: revision, itemIDs: ids)
    }

    private func bound(_ entry: Entry) {
        // Even worst-case six-byte JSON escapes for all 512 KiB of bodies and
        // 512 x 1 KiB IDs stay comfortably below the 16 MiB control-frame limit.
        entry.snapshot.items.removeAll { $0.id.utf8.count > 1024 }
        if let id = entry.snapshot.providerSession, id.utf8.count > 4096 { entry.snapshot.providerSession = nil }
        if let model = entry.snapshot.model, model.utf8.count > 256 { entry.snapshot.model = nil }
        if let model = entry.snapshot.resolvedModel, model.utf8.count > 256 { entry.snapshot.resolvedModel = nil }
        if let usage = entry.snapshot.contextUsage,
           usage.usedTokens < 0 || (usage.contextWindow.map({ $0 <= 0 }) ?? false) {
            entry.snapshot.contextUsage = nil
        }
        if entry.snapshot.items.filter({ $0.kind == .approval && !$0.isComplete }).count > 128 {
            entry.snapshot.status = .failed
            updateTurn(entry, status: .failed, outcome: .failed)
            Self.finishItems(&entry.snapshot.items)
        }
        // Retain pending permission IDs even when later tool/output rows overflow.
        // At most 128 are admitted; reserve up to 256 KiB for their display text.
        let pending = entry.snapshot.items.indices.filter {
            entry.snapshot.items[$0].kind == .approval && !entry.snapshot.items[$0].isComplete
        }
        let latestUser = entry.snapshot.items.indices.last { entry.snapshot.items[$0].kind == .user }
        let priority = pending + (latestUser.map { [$0] } ?? [])
        let prioritySet = Set(priority)
        let countBefore = entry.snapshot.items.count
        let original = entry.snapshot.items
        let recent = entry.snapshot.items.indices.filter { !prioritySet.contains($0) }.suffix(512 - priority.count)
        entry.snapshot.items = (priority + recent).sorted().map { entry.snapshot.items[$0] }
        let userID = entry.snapshot.items.last { $0.kind == .user }?.id
        var remaining = 512 * 1024
        var preserved: Set<String> = []
        for index in entry.snapshot.items.indices {
            let item = entry.snapshot.items[index]
            let pending = item.kind == .approval && !item.isComplete
            guard pending || item.id == userID else { continue }
            if let bounded = boundedItem(item, budget: pending ? min(remaining, max(2048, (item.questionnaire?.transcriptByteCount ?? 0) + 1024)) : min(64 * 1024, remaining), pending: pending) {
                entry.snapshot.items[index] = bounded
                remaining -= bounded.transcriptByteCount
                preserved.insert(item.id)
            }
        }
        var remove: [Int] = []
        for index in entry.snapshot.items.indices.reversed() {
            let item = entry.snapshot.items[index]
            if preserved.contains(item.id) { continue }
            guard let bounded = boundedItem(item, budget: remaining) else { remove.append(index); continue }
            entry.snapshot.items[index] = bounded
            remaining -= bounded.transcriptByteCount
        }
        for index in remove { entry.snapshot.items.remove(at: index) }
        // Removed items are counted, so clients can say the conversation's start is gone,
        // and archived, so they can page back to it.
        let dropped = countBefore - entry.snapshot.items.count
        if dropped > 0 {
            entry.snapshot.omittedItems = (entry.snapshot.omittedItems ?? 0) + dropped
            let kept = Set(entry.snapshot.items.map(\.id))
            archive(original.filter { !kept.contains($0.id) }, session: entry.snapshot.session)
        }
        if let turns = entry.snapshot.turns {
            let users = Set(entry.snapshot.items.filter { $0.kind == .user }.map(\.id))
            var retained = Array(turns.filter { users.contains($0.userItemID) }.suffix(512))
            var checkpointBudget = 64 * 1024
            for index in retained.indices.reversed() {
                guard var checkpoint = retained[index].checkpoint else { continue }
                let bytes = checkpoint.files.reduce(0) { $0 + $1.path.utf8.count + 64 }
                if bytes > checkpointBudget {
                    checkpoint.files = []
                    checkpoint.truncated = checkpoint.totalFiles > 0
                } else { checkpointBudget -= bytes }
                retained[index].checkpoint = checkpoint
            }
            entry.snapshot.turns = retained
        }
    }

    private func boundedItem(_ source: AgentChatItem, budget: Int, pending: Bool = false) -> AgentChatItem? {
        guard budget > 0 else { return nil }
        var item = source
        var remaining = budget
        // Reserve all non-body fields before clipping compatibility text/tool data.
        // The same accounting as validation includes observed dates and work IDs.
        remaining -= item.transcriptByteCount - item.text.utf8.count
            - (item.detail?.utf8.count ?? 0) - (item.tool?.transcriptByteCount ?? 0)
        guard remaining >= 0 else { return nil }
        if let tool = item.tool {
            item.tool = boundedTool(tool, budget: min(32 * 1024, max(0, remaining - 1024)))
            if item.tool == nil {
                guard pending else { return nil }
                item.detail = "[Tool metadata truncated]\n" + (item.detail ?? "")
            }
            remaining -= item.tool?.transcriptByteCount ?? 0
        }
        let detailReserve = min(truncationMarker.utf8.count, item.detail?.utf8.count ?? 0)
        let textBudget = min(pending ? 512 : 64 * 1024, max(0, remaining - detailReserve))
        if textBudget < truncationMarker.utf8.count, item.text.utf8.count > textBudget { return nil }
        item.text = clipped(item.text, bytes: textBudget)
        remaining -= item.text.utf8.count
        if let detail = item.detail { item.detail = clipped(detail, bytes: min(pending ? 1536 : 16 * 1024, max(0, remaining))) }
        return item.transcriptByteCount <= budget ? item : nil
    }

    private func boundedTool(_ source: AgentToolActivity, budget: Int) -> AgentToolActivity? {
        let note = "\n[Tool metadata truncated]"
        guard budget >= 512 + note.utf8.count else { return nil }
        if source.transcriptByteCount <= budget,
           (source.name?.utf8.count ?? 0) <= 256,
           (source.input?.utf8.count ?? 0) <= 8 * 1024,
           (source.output?.utf8.count ?? 0) <= 16 * 1024,
           (source.filePaths?.count ?? 0) <= 32, (source.urls?.count ?? 0) <= 32,
           (source.fileChanges?.count ?? 0) <= 32,
           (source.filePaths ?? []).allSatisfy({ $0.utf8.count <= 1024 }),
           (source.urls ?? []).allSatisfy({ $0.utf8.count <= 2048 }),
           (source.fileChanges ?? []).allSatisfy({ $0.path.utf8.count <= 1024
               && ($0.diff?.utf8.count ?? 0) <= 8 * 1024 && ($0.kind?.utf8.count ?? 0) <= 64 }) {
            return source
        }
        var tool = source
        var remaining = budget - 512 - note.utf8.count
        var truncated = source.output?.hasSuffix(note) == true
        func take(_ text: String?, limit: Int) -> String? {
            guard let text else { return nil }
            let bytes = min(limit, remaining)
            if text.utf8.count > bytes { truncated = true }
            guard bytes >= truncationMarker.utf8.count || text.utf8.count <= bytes else { return nil }
            let value = clipped(text, bytes: bytes)
            remaining -= value.utf8.count
            return value
        }
        // A diff keeps its start, cut at a line, so its first hunk header survives.
        func takeDiff(_ text: String?, limit: Int) -> String? {
            guard let text else { return nil }
            let bytes = min(limit, remaining)
            if text.utf8.count > bytes { truncated = true }
            let value = Self.clippedDiff(text, bytes: bytes)
            remaining -= value.utf8.count
            return value
        }
        func strings(_ values: [String]?, limit: Int) -> [String]? {
            guard let values else { return nil }
            if values.count > 32 { truncated = true }
            var result: [String] = []
            for value in values.prefix(32) {
                guard remaining >= 8 else { truncated = true; break }
                remaining -= 8
                guard let text = take(value, limit: limit) else { remaining += 8; break }
                result.append(text)
            }
            return result
        }
        tool.name = take(source.name, limit: 256)
        tool.input = take(source.input, limit: 8 * 1024)
        let output = source.output.map { $0.hasSuffix(note) ? String($0.dropLast(note.count)) : $0 }
        if source.presentsCommand {
            tool.output = take(output, limit: 16 * 1024 - note.utf8.count)
        } else if let output {
            // A file read or search result is read from its start.
            let bytes = min(16 * 1024 - note.utf8.count, remaining)
            if output.utf8.count > bytes { truncated = true }
            tool.output = Self.utf8Prefix(output, bytes: max(0, bytes))
            remaining -= tool.output?.utf8.count ?? 0
        }
        tool.filePaths = strings(source.filePaths, limit: 1024)
        tool.urls = strings(source.urls, limit: 2048)
        if let changes = source.fileChanges {
            if changes.count > 32 { truncated = true }
            var result: [AgentToolActivity.FileChange] = []
            for change in changes.prefix(32) {
                guard remaining >= 64 else { truncated = true; break }
                remaining -= 64
                guard let path = take(change.path, limit: 1024) else { remaining += 64; break }
                result.append(.init(path: path, diff: takeDiff(change.diff, limit: 8 * 1024), kind: take(change.kind, limit: 64)))
            }
            tool.fileChanges = result
        }
        func reserve(_ bytes: Int) -> Bool {
            guard remaining >= bytes else { truncated = true; return false }
            remaining -= bytes
            return true
        }
        tool.searchPatterns = strings(source.searchPatterns, limit: 2048)
        if let results = source.webResults {
            if results.count > 32 { truncated = true }
            tool.webResults = results.prefix(32).compactMap { result in
                guard reserve(64) else { return nil }
                return .init(title: take(result.title, limit: 1024), url: take(result.url, limit: 2048),
                             snippet: take(result.snippet, limit: 8000))
            }
        }
        tool.fileSearchDetails = nil
        if let details = source.fileSearchDetails, reserve(64) {
            var bounded = AgentToolActivity.FileSearchDetails(pattern: take(details.pattern, limit: 2048))
            if let results = details.results {
                if results.count > 32 { truncated = true }
                bounded.results = results.prefix(32).compactMap { result in
                    guard reserve(128), let name = take(result.fileName, limit: 1024), !name.isEmpty else { return nil }
                    return .init(fileName: name, line: result.line, column: result.column,
                                 preview: take(result.preview, limit: 8000))
                }
            }
            tool.fileSearchDetails = bounded
        }
        tool.fileChangeDetails = nil
        if let details = source.fileChangeDetails, reserve(128),
           let name = take(details.fileName, limit: 1024), !name.isEmpty {
            var bounded = AgentToolActivity.FileChangeDetails(fileName: name, diff: takeDiff(details.diff, limit: 8 * 1024),
                                                               additions: details.additions, deletions: details.deletions)
            if let operations = details.operations {
                if operations.count > 32 { truncated = true }
                bounded.operations = operations.prefix(32).compactMap { operation in
                    guard reserve(128), let kind = take(operation.operation, limit: 64),
                          let path = take(operation.path, limit: 1024), !path.isEmpty else { return nil }
                    return .init(operation: kind, path: path, oldPath: take(operation.oldPath, limit: 1024),
                                 fileType: take(operation.fileType, limit: 128), mimeType: take(operation.mimeType, limit: 128))
                }
            }
            tool.fileChangeDetails = bounded
        }
        if truncated { tool.output = (tool.output ?? "") + note }
        return tool
    }

    private let truncationMarker = "[Earlier text truncated]\n"

    /// The end of a diff the transcript dropped; clients mark the diff truncated.
    static let diffTruncationMarker = AgentToolActivity.diffTruncationMarker

    /// `text` within `bytes`, keeping whole lines from its start and saying where it stops.
    static func clippedDiff(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        let marker = "\n" + diffTruncationMarker
        guard bytes > marker.utf8.count else { return "" }
        let head = utf8Prefix(text, bytes: bytes - marker.utf8.count)
        let line = head.lastIndex(of: "\n").map { String(head[..<$0]) } ?? head
        return line + marker
    }

    /// The longest start of `text` within `bytes` that ends between characters.
    static func utf8Prefix(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        var end = text.utf8.index(text.utf8.startIndex, offsetBy: max(0, bytes))
        while end > text.startIndex, end.samePosition(in: text.unicodeScalars) == nil { end = text.utf8.index(before: end) }
        return String(text[..<end])
    }

    private func clipped(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        guard bytes >= truncationMarker.utf8.count else { return "" }
        // Drop a partial leading scalar instead of introducing a replacement character.
        var suffix = text.utf8.suffix(bytes - truncationMarker.utf8.count)
        while let first = suffix.first, first & 0xC0 == 0x80 { suffix = suffix.dropFirst() }
        return truncationMarker + String(decoding: suffix, as: UTF8.self)
    }

    /// Whole tool outputs go with their items: trimmed away, or the conversation closed.
    private func cleanupOutputs(_ saved: Saved) {
        let directory = root.appendingPathComponent("outputs", isDirectory: true)
            .appendingPathComponent(saved.snapshot.session.description, isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        // A closed conversation can be reopened, so its outputs stay with their items.
        let kept = Set(saved.snapshot.items.lazy
            .filter { $0.tool?.fullOutputBytes != nil }.map { AgentToolImages.directoryName(item: $0.id) + ".txt" })
        for file in files where !kept.contains(file.lastPathComponent) { try? FileManager.default.removeItem(at: file) }
    }

    /// Recover ownership if clear committed before removing duplicate checkpoint files.
    private func recoverClearedCheckpoints(_ snapshot: AgentChatSnapshot) -> Set<String> {
        guard let archive = snapshot.resetID else { return [] }
        let archived = root.appendingPathComponent("checkpoints/" + archive.description)
        let current = root.appendingPathComponent("checkpoints/" + snapshot.session.description)
        var transferred = Set<String>()
        // A crash can land after the new snapshot commits but before old files
        // are retired. Those duplicate records belong to the archive, including
        // when removing a duplicate fails; their Git refs must remain pinned.
        for file in (try? FileManager.default.contentsOfDirectory(at: archived, includingPropertiesForKeys: nil)) ?? []
            where file.pathExtension == "json" {
            let duplicate = current.appendingPathComponent(file.lastPathComponent)
            guard FileManager.default.contentsEqual(atPath: file.path, andPath: duplicate.path) else { continue }
            let name = file.deletingPathExtension().lastPathComponent
            transferred.insert(name.hasPrefix("pending-") ? String(name.dropFirst(8)) : name)
            try? FileManager.default.removeItem(at: duplicate)
        }
        return transferred
    }

    /// Only this session's own checkpoint refs are retired, after its bounded
    /// transcript has been persisted. In-flight baselines remain pinned.
    private func cleanupCheckpoints(_ saved: Saved) {
        let directory = root.appendingPathComponent("checkpoints", isDirectory: true)
            .appendingPathComponent(saved.snapshot.session.description, isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        let turns = saved.snapshot.turns ?? []
        let retained = Set(turns.map(\.userItemID)).union(turns.compactMap { $0.checkpoint?.id })
        let finished = Set(turns.compactMap { $0.checkpoint?.id })
        let previous = retainedCheckpointIDs[saved.snapshot.session] ?? retained
        let retired = previous.subtracting(retained)
        retainedCheckpointIDs[saved.snapshot.session] = retained
        let store = checkpointStore
        for file in files where file.pathExtension == "json" {
            let name = file.deletingPathExtension().lastPathComponent
            do {
                if name.hasPrefix("pending-") {
                    let id = String(name.dropFirst(8))
                    guard retired.contains(id) || finished.contains(id) else { continue }
                    let pending = try JSONDecoder().decode(AgentCheckpointPending.self, from: Data(contentsOf: file))
                    if !finished.contains(id) { try store.remove(pending.before) }
                } else {
                    guard retired.contains(name) else { continue }
                    let record = try JSONDecoder().decode(AgentCheckpointRecord.self, from: Data(contentsOf: file))
                    try store.remove(record.before)
                    try store.remove(record.after)
                }
                try FileManager.default.removeItem(at: file)
            } catch { ServerLog.error("agent checkpoint cleanup failed: \(error)") }
        }
    }

    /// Keeps the record `entry` was read from, as it was, before what this build couldn't
    /// read of it is saved over, and says so in the conversation.
    ///
    /// When no copy can be kept, as on a full disk, it returns false and the record is left
    /// as it is, unopened, so nothing this build saves can replace what the newer one wrote.
    private func keepOriginal(of entry: Entry, file: URL, repairs: [String], at now: Date) -> Bool {
        let session = entry.snapshot.session
        ServerLog.error("agent conversation partly unreadable: \(session): left out \(repairs.joined(separator: ", "))")
        do {
            let kept = try AgentQuarantine.copyAside(file, into: root.appendingPathComponent(AgentQuarantine.folder, isDirectory: true),
                                                     name: session.description, at: now)
            entry.snapshot.items.append(AgentChatItem(kind: .notice, text: "Part of this conversation was saved by a newer version and couldn't be read."
                + " The original was kept at \(kept.path)."))
            return true
        } catch {
            ServerLog.error("agent conversation left unopened: \(session): no copy could be kept: \(error)")
            unreadable[session] = "The saved conversation \(session) was saved by a newer version, and a copy of it couldn't be kept "
                + "(\(error.localizedDescription)), so it stays unopened at \(file.path) rather than lose what that version saved. "
                + "Open it in the newer version, or free space and try again."
            return false
        }
    }

    /// Moves a conversation record that couldn't be read out of the way, kept, so the
    /// conversation can start again under its ID without replacing it. One that can't be
    /// moved stays, and nothing may then be saved under its ID.
    private func setAside(_ file: URL, of session: SessionId, because error: Error, at now: Date) {
        ServerLog.error("agent conversation unreadable: \(file.lastPathComponent): \(error)")
        do {
            setAsideRecords[session] = try AgentQuarantine.moveAside(file, into: root.appendingPathComponent(AgentQuarantine.folder, isDirectory: true),
                                                              name: session.description, at: now)
        } catch let moving {
            ServerLog.error("unreadable agent conversation kept in place: \(file.lastPathComponent): \(moving)")
            unreadable[session] = "The saved conversation \(session) couldn't be read and is kept at \(file.path). Move it away to reuse its ID."
        }
    }

    /// Refuses to make conversation `id` while an unreadable record holds its place.
    func refuseUnreadable(_ id: SessionId) throws {
        if let message = unreadable[id] { throw ServiceError(.badRequest, message) }
    }

    /// What a conversation started under `id` says when an earlier, unreadable record
    /// of it was moved aside.
    func setAsideNotice(_ id: SessionId) -> AgentChatItem? {
        guard let kept = setAsideRecords.removeValue(forKey: id) else { return nil }
        return AgentChatItem(kind: .notice, text: "An earlier record of this conversation couldn't be read, so it starts anew. The record was kept at \(kept.path).")
    }

    func inboxFile(_ session: SessionId) -> URL {
        root.appendingPathComponent("inbox/" + session.description + ".json")
    }

    /// Reads `entry`'s queue ledger as the store opens, healing what a previous run left
    /// inconsistent rather than leaving the queue, and Stop with it, unusable:
    /// - prompts the conversation names but no ledger holds, as forks once copied, can't be
    ///   delivered; they are removed with a notice quoting them, so they can be sent again;
    /// - a ledger that can't be read moves aside, kept, and the queue starts empty; only when
    ///   it can't be moved are queue changes refused, so it is never replaced.
    private func loadQueue(_ entry: Entry, at now: Date) {
        let session = entry.snapshot.session, file = inboxFile(session)
        let folder = root.appendingPathComponent(AgentQuarantine.folder, isDirectory: true)
        do {
            let (inbox, repairs) = try AgentPromptInbox.read(file)
            if !repairs.isEmpty {
                ServerLog.error("agent queue partly unreadable: \(session): left out \(repairs.joined(separator: ", "))")
                do {
                    let kept = try AgentQuarantine.copyAside(file, into: folder, name: session.description + ".inbox", at: now)
                    entry.snapshot.items.append(AgentChatItem(kind: .notice, text: "Part of the queue was saved by a newer version and couldn't be read."
                        + " The original was kept at \(kept.path)."))
                } catch {
                    // Changing the queue would save over what the newer version wrote, with no copy kept.
                    entry.inboxBlocked = "Part of it was saved by a newer version, and a copy couldn't be kept: " + error.localizedDescription
                    entry.snapshot.queuePaused = true
                    entry.snapshot.items.append(AgentChatItem(kind: .notice, text: "Part of the queue was saved by a newer version and couldn't be read,"
                        + " and a copy of it couldn't be kept (\(error.localizedDescription)), so the queue can't change until this version can keep one."))
                }
            }
            entry.inbox = inbox
        } catch {
            ServerLog.error("agent queue unreadable: \(session): \(error)")
            do {
                let kept = try AgentQuarantine.moveAside(file, into: folder, name: session.description + ".inbox", at: now)
                entry.snapshot.items.append(AgentChatItem(kind: .notice,
                    text: "The queue couldn't be read, so it starts empty. Its prompts were kept at \(kept.path)."))
            } catch let moving {
                entry.inboxBlocked = error.localizedDescription
                entry.snapshot.queuePaused = true
                entry.snapshot.items.append(AgentChatItem(kind: .notice, text: "Queue recovery failed: " + error.localizedDescription
                    + " It couldn't be moved aside (\(moving.localizedDescription)), so the queue can't change until it is."))
                return
            }
        }
        if !entry.inbox.records.isEmpty || entry.inbox.paused {
            entry.snapshot.queuedPrompts = entry.inbox.visible
            entry.snapshot.queuePaused = entry.inbox.paused
        } else if let orphans = entry.snapshot.queuedPrompts, !orphans.isEmpty {
            entry.snapshot.queuedPrompts = nil
            entry.snapshot.queuePaused = nil
            let quoted = orphans.map { "\u{201C}" + String($0.text.prefix(200)) + "\u{201D}" }.joined(separator: ", ")
            entry.snapshot.items.append(AgentChatItem(kind: .notice, text: (orphans.count == 1
                ? "A queued prompt wasn't in the queue's record, so it was removed without being sent: "
                : "\(orphans.count) queued prompts weren't in the queue's record, so they were removed without being sent: ") + quoted + "."))
        }
    }

    /// Records that `entry` couldn't be saved: the next periodic save tries again, and the
    /// conversation says so once until a save succeeds, as it may lose what it shows if the
    /// server stops meanwhile.
    private func saveFailed(_ entry: Entry, _ error: Error) {
        entry.savedRevision = nil
        guard entry.saveError == nil else { return }
        entry.saveError = error.localizedDescription
        entry.snapshot.items.append(AgentChatItem(kind: .notice, text: "This conversation couldn't be saved: \(error.localizedDescription) "
            + "It is saved again as it changes; until then, what it shows may be lost if Tab quits.",
            workContext: .init(itemType: "error", sourceStatus: "failed")))
        touch(entry)
    }

    private static func inferredViewer(from infrastructure: Infrastructure?) -> AgentContext.Viewer? {
        guard let infrastructure, infrastructure.computers.count > 1 else { return nil }
        let here = infrastructure.receiver.flatMap { id in infrastructure.computers.first { $0.id == id } }
        if here?.role == .seat { return .local }
        if let seat = infrastructure.seat { return .remoteMac(name: seat.name) }
        return nil
    }

    private static func hereName(in infrastructure: Infrastructure?, machine: MachineInfo?) -> String? {
        let here = infrastructure.flatMap { infra in
            infra.receiver.flatMap { id in infra.computers.first { $0.id == id } }
        }
        return here?.name ?? machine?.name
    }

    func persist(_ entry: Entry, cleanup: Bool = true) {
        guard !entry.resetting, entries[entry.snapshot.session] === entry else { return }
        let retained = Set(entry.snapshot.items.lazy.filter { $0.kind == .user }.map(\.id))
        let saved = Saved(turnForkPoints: entry.turnForkPoints.filter { retained.contains($0.key) },
                          alwaysAllowedTools: entry.alwaysAllowedTools.isEmpty ? nil : entry.alwaysAllowedTools.sorted(),
                          snapshot: entry.snapshot, directory: entry.directory, hasSuccessfulTurn: entry.hasSuccessfulTurn,
                          forkSource: entry.forkSource, forkPoint: entry.forkPoint,
                          lastProviderMessage: entry.lastProviderMessage, handoffFrom: entry.handoffFrom,
                          archived: entry.archived ? true : nil,
                          closedAt: entry.closedAt, retention: entry.retention == .keep ? nil : entry.retention,
                          owesReport: entry.owesReport ? true : nil, reportedOutcome: entry.reportedOutcome,
                          resumeAfterRestart: entry.resumeAfterRestart ? true : nil,
                          projectId: entry.projectId,
                          threadArchived: entry.threadArchived ? true : nil,
                          threadProfile: entry.threadProfile,
                          threadRoutingReason: entry.threadRoutingReason,
                          threadGroup: entry.threadGroup,
                          threadNotify: entry.threadNotify,
                          threadLanes: entry.threadLanes.isEmpty ? nil : entry.threadLanes,
                          threadFlow: entry.threadFlow, settlement: entry.settlement,
                          lastProjectContextFingerprint: entry.lastProjectContextFingerprint,
                          lastViewer: entry.lastViewer,
                          threadGroupSize: entry.threadGroupSize,
                          groupReportedEarly: entry.groupReportedEarly ? true : nil,
                          groupSettled: entry.groupSettled ? true : nil)
        let session = entry.snapshot.session
        let file = root.appendingPathComponent(session.description + ".json")
        // An unreadable record kept in place under this ID is never written over.
        guard unreadable[session] == nil else { return }
        entry.savedRevision = entry.snapshot.revision
        let sequence = saves.next(session)
        // Cleanup a superseded save owed is done by the one that supersedes it.
        if cleanup { entry.cleanupOwed = true }
        let cleans = entry.cleanupOwed
        writer.async {
            // A save asked for later writes this one's changes too, in its own turn.
            guard self.saves.isLatest(sequence, of: session) else { return }
            do {
                try JSONEncoder().encode(saved).write(to: file, options: .atomic)
            } catch {
                ServerLog.error("agent conversation save failed: \(session): \(error)")
                return self.queue.async { self.saveFailed(entry, error) }
            }
            self.queue.async {
                entry.saveError = nil
                if cleans, self.saves.isLatest(sequence, of: session) { entry.cleanupOwed = false }
            }
            if cleans {
                self.cleanupCheckpoints(saved)
                self.cleanupOutputs(saved)
            }
        }
    }
}
