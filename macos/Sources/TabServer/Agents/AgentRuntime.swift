import Foundation
import TabCore
import TabProtocol

internal enum AgentRuntimeEvent: Sendable {
    case item(AgentChatItem)
    /// Replaces an item the conversation still holds; one it no longer has, as after
    /// trimming, stays gone rather than coming back out of order.
    case itemUpdate(AgentChatItem)
    case toolItem(AgentChatItem, images: [AgentChatAttachment])
    case textDelta(id: String, text: String)
    case status(AgentChatStatus)
    case providerSession(String)
    /// The latest message the provider wrote to its conversation, where a fork made now begins.
    case providerMessage(String)
    case contextUsage(AgentContextUsage)
    /// The agents still running for the conversation, then those finished since the
    /// user's last prompt, replacing the previous list.
    case subagents([AgentSubagent])
    /// An agent's own steps so far, keyed by the tool call that started it.
    case subagentSteps(toolUseID: String, items: [AgentChatItem])
    /// The provider began a turn nobody sent, such as Claude answering a background
    /// agent that finished; `reason` says why when it is known.
    case providerTurn(reason: String)
    /// What holds the provider up now, or nil when nothing does.
    case activity(AgentChatActivity?)
    /// What the turn that just ended used, and why it stopped.
    case turnUsage(AgentTurnUsage)
    case resolvedModel(String)
    case commands([String])
    case commandDescriptors([AgentCommandDescriptor])
    case planMode(Bool)
    case failure(String)
    /// The title the provider gave its session, such as ACP's `session_info_update`; nil clears it.
    case sessionTitle(String?)
    /// The turn failed while the provider stays healthy: the turn ends failed, and the
    /// process, its background agents and its warm state carry on for the next message.
    /// The runtime ends the turn itself after this, with its status.
    case turnFailed(AgentTurnFailure)
    /// The runtime failed and stopped: its process exited, or can't go on.
    case runtimeFailed(AgentTurnFailure)
    /// The provider's session can't take another message, though the provider runs, as when
    /// its saved history can no longer be sent to the model: the next message starts a new
    /// provider session that reads the conversation so far. Comes after the turn's failure.
    case providerSessionLost
    /// The user granted a standing approval the conversation keeps while the server runs.
    case approvalGrant(AgentApprovalGrant)
    /// The provider's own permission mode changed without the user choosing so, as when
    /// its CLI refused the one asked for.
    case nativePermissionMode(AgentNativePermissionMode?)
    /// A usage window Claude reported during the turn, for the server's cached limits.
    case claudeRateLimit(ClaudeRateLimitUpdate)
    /// An item the provider withdrew, such as an answer a retry repeated or replaced.
    case removeItem(id: String)
    /// The account's usage limits, as a running conversation's provider reported them.
    case usageLimits(AgentUsageLimits)
}

/// A follow-up arrived after the provider finished its turn; it needs a turn of its own.
internal struct AgentTurnFinishedError: LocalizedError {
    var errorDescription: String? { "The response has finished. Send the message again to start a follow-up." }
}

internal struct AgentRuntimeError: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// A JSON-RPC error Codex answered a request with, keeping its code.
internal struct CodexRequestError: LocalizedError {
    var code: Int?
    var message: String
    var errorDescription: String? { message }
}

/// All protocol state is confined to queue; process readers never call client code directly.
// Raw control envelope reference: the provider source
// apps/server/src/orchestration-v2/Adapters/ClaudeAdapterV2.test.ts:2366–2402.
// Codex handshake/request lifecycle: the adjacent CodexAdapterV2.ts,
// ensureInitialized, ensureThread/resumeThread, startNativeTurn, interruptTurn.
internal final class AgentRuntime: @unchecked Sendable {
    private let queue = DispatchQueue(label: "tab.agent-runtime")
    private let provider: AgentChatProvider
    private let directory: String
    private var resumeSession: String?
    private let onEvent: @Sendable (AgentRuntimeEvent) -> Void
    private let launchOverride: AgentProcess.Launch?
    private let launchBuilder: (@Sendable ([String]) -> AgentProcess.Launch)?
    private let requestTimeout: TimeInterval
    private var process: AgentProcess?
    private var closed = false
    private var failed = false
    private var busy = false
    /// The user stopped the running turn. Providers end such a turn with an error
    /// (Claude's `error_during_execution` result); that error is the stop, not a failure.
    private var interruptRequested = false
    /// Follow-ups written to Claude that it has not echoed back yet. Claude folds a
    /// follow-up into the running turn at a tool boundary, or else answers it in
    /// its own turn after the current result; only the echo tells which.
    private var unconsumedClaudeInputs: Set<String> = []
    /// Retries the provider announced since its last successful output.
    private var retryAttempts = 0
    /// The running turn is one the provider began on its own, such as Claude answering
    /// a background agent that finished.
    private var providerInitiatedTurn = false
    /// The Claude messages of the latest turn, so frames it flushes after its result start no other.
    private var turnMessages: Set<String> = []
    /// Counts turns begun and ended, so a timer armed for one turn does nothing to the next.
    private var turnSerial = 0
    /// Counts Claude's reports of its session state, so an idle report a later one
    /// contradicts ends nothing.
    private var sessionStateSerial = 0
    /// How long after Claude reports itself idle a turn whose result never came is ended.
    var idleTurnGrace: TimeInterval = 0.5
    /// How long Claude may stay silent after a result while follow-ups it hasn't echoed are
    /// pending, before they count as lost and the turn ends.
    var followUpQuiet: TimeInterval = 60
    /// When the provider last wrote a line.
    private var lastFrame = Date()
    /// Claude's result ended the turn, and only unechoed follow-ups keep it open.
    private var awaitingFollowUps = false
    /// Sends that arrived during a provider-initiated turn; they start when it ends,
    /// so a queued prompt's delivery is never refused or folded into that turn.
    private var deferredSends: [(Error?) -> Void] = []
    private var ready = false
    private var sequence = 0
    private var pending: [String: (Result<[String: Any], Error>) -> Void] = [:]
    private var approvals: [String: [String: Any]] = [:]
    private var questions: [String: (form: AgentQuestionnaire, wire: [String: Any])] = [:]
    private var answeredQuestions: Set<String> = []
    private var completedApprovals: Set<String> = []
    private var completedApprovalOrder: [String] = []
    /// What each pending request offered and how its row looked, by request key.
    private var presented: [String: AgentProviderRequests.Presented] = [:]
    private var pendingRows: [String: AgentChatItem] = [:]
    /// The key of each pending provider request: a number and a string are different IDs.
    private var requestKeys: [AgentProviderRequestID: String] = [:]
    /// Requests that ended unanswered because the agent that asked ended, so a late answer says so.
    private var expiredRequests: [String: String] = [:]
    /// Codex agents' threads, by thread ID: the collab tool call that started each, and its prompt.
    private var codexChildren: [String: (toolUseID: String, title: String?)] = [:]
    /// Claude's subagents, by `agent_id`: the Agent tool call that started each.
    private var claudeChildren: [String: String] = [:]
    /// The description of each Agent tool call, by its ID.
    private var claudeAgentTitles: [String: String] = [:]
    /// When Codex's exhausted usage window resets, from its latest rate-limit report.
    private var codexLimitReset: Date?
    private var threadID: String?
    private var turnID: String?
    private var model: String?
    private var reasoningEffort: AgentReasoningEffort?
    private var hasSubmittedTurn = false
    private var processGeneration = UUID()
    private var accessMode: AgentAccessMode = .standard
    private var launch = AgentLaunch()
    private lazy var claude = ClaudeAgentRuntime(onEvent: onEvent)
    /// Live output readers of the running foreground shells, by their tool calls.
    private var outputTails: [String: ClaudeTaskOutputTail] = [:]
    /// The environment the running Claude process started with.
    private var claudeEnvironment: [String: String] = [:]
    /// What the conversation's Claude session holds of attached PDFs and inline files.
    private var attachmentBudget = ClaudeAttachmentBudget()
    /// The messages the running Claude process wrote, to tell when a terminal resumed its session.
    private var emittedClaudeMessages: Set<String> = []
    private var emittedClaudeOrder: [String] = []
    /// The modes Claude's settings turn off, read before each launch.
    private var claudeLockouts = ClaudeSettingsLayers.Lockouts()
    /// A forked conversation's title, given to Claude's session once it starts.
    private var pendingClaudeTitle: String?
    /// How long a foreground agent may take to move to the background before a follow-up is sent anyway.
    var backgroundAgentsDeadline: TimeInterval = 5
    private lazy var codex = CodexAgentRuntime(onEvent: onEvent)
    /// The paths and kinds of each Codex `fileChange` item, by item ID: a newer Codex leaves
    /// them off the item's approval request.
    private var codexFileChanges: [String: [[String: Any]]] = [:]
    /// Codex's account limits, merged from its partial `account/rateLimits/updated` reports.
    private var codexRateLimits: [String: Any]?
    /// Follow-ups sent to the running Codex turn that it hasn't recorded yet, by the ID sent with each.
    private var pendingCodexSteers: Set<String> = []
    /// Times the running Codex turn was continued after its service was overloaded.
    private var capacityRetries = 0
    /// A continuation of an overloaded Codex turn is waiting to start.
    private var capacityRetryPending = false
    /// When Codex began retrying the running turn's request, for the retry budget.
    private var retryStartedAt: Date?
    /// Turns Tab ended itself, whose late completion must not end the next turn.
    private var endedCodexTurns: Set<String> = []
    /// The agents Codex started, each in its own thread.
    private lazy var codexAgents: CodexSubagentTracker = makeCodexAgents()
    /// Commands running in Codex's background terminals, which outlive their turns.
    private var codexTerminals = CodexBackgroundTerminals()
    /// Codex's MCP servers: those starting, failures told, and stdio servers threads hold.
    private var codexMcp = CodexMcpServers()
    /// Whether the conversation shows MCP servers starting, so only that is cleared.
    private var codexMcpActivityShown = false
    /// Sign-ins to MCP servers waiting for Codex to say they finished, by server name.
    private var codexMcpSignIns: [String: CheckedContinuation<Bool, Error>] = [:]
    /// The service tier chosen for this conversation; nil leaves the launch's or Codex's own.
    private var chosenServiceTier: String?
    /// The tier the person's Codex config chooses, once read.
    private var codexConfiguredServiceTier: String?
    /// The tier Codex's thread holds, as last sent or reported.
    private var appliedServiceTier: String?
    /// Codex's `model/list` entries, by model, once read.
    private var codexModelEntries: [String: [String: Any]] = [:]
    /// The Codex version, from its `initialize` answer.
    private var codexVersion: String?
    /// The `additionalContext` last sent to the thread, restored after an older Codex compacts it away.
    private var codexSentContext: [String: Any]?
    /// The thread compacted during the running turn.
    private var codexCompacted = false
    /// Whether Codex's config sets how its reasoning is summarized; nil until a turn's defaults
    /// are read, and then no summary is asked for, leaving Codex's own (also `auto`).
    private var codexSummaryConfigured: Bool?
    /// Most times an overloaded Codex turn is continued, and the longest Codex may retry one request.
    static let capacityRetryLimit = 5
    var retryBudget: TimeInterval = 10 * 60
    /// How long the first continuation of an overloaded turn waits; each later one doubles it, to 30 seconds.
    var capacityRetryDelay: TimeInterval = 2

    init(provider: AgentChatProvider, directory: String, resumeSession: String?,
         onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.provider = provider
        self.directory = directory
        self.resumeSession = resumeSession
        self.onEvent = onEvent
        launchOverride = nil
        launchBuilder = nil
        requestTimeout = 30
    }

    /// Test seam uses an actual local fake subprocess, never a provider/account.
    init(provider: AgentChatProvider, directory: String, resumeSession: String?,
         launch: AgentProcess.Launch, requestTimeout: TimeInterval = 30,
         onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.provider = provider
        self.directory = directory
        self.resumeSession = resumeSession
        self.onEvent = onEvent
        launchOverride = launch
        launchBuilder = nil
        self.requestTimeout = requestTimeout
    }

    /// Replays the actual generated provider arguments against a synthetic subprocess.
    init(provider: AgentChatProvider, directory: String, resumeSession: String?,
         launchBuilder: @escaping @Sendable ([String]) -> AgentProcess.Launch, requestTimeout: TimeInterval = 30,
         onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.provider = provider
        self.directory = directory
        self.resumeSession = resumeSession
        self.onEvent = onEvent
        launchOverride = nil
        self.launchBuilder = launchBuilder
        self.requestTimeout = requestTimeout
    }

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort? = nil) async throws {
        try await send(text: text, model: model, reasoningEffort: reasoningEffort, attachments: [])
    }

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?,
              attachments: [StagedAgentAttachment]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.startSend(text: text, model: model, reasoningEffort: reasoningEffort, attachments: attachments,
                               continuation: continuation)
            }
        }
    }

    private func startSend(text: String, model: String?, reasoningEffort: AgentReasoningEffort?,
                           attachments: [StagedAgentAttachment], continuation: CheckedContinuation<Void, Error>) {
                guard !self.closed, !self.failed else {
                    continuation.resume(throwing: AgentRuntimeError("Agent is closed or failed; open a new agent pane to resume."))
                    return
                }
                if self.busy, self.providerInitiatedTurn {
                    self.deferredSends.append { error in
                        if let error { continuation.resume(throwing: error); return }
                        self.startSend(text: text, model: model, reasoningEffort: reasoningEffort,
                                       attachments: attachments, continuation: continuation)
                    }
                    return
                }
                guard !self.busy else {
                    continuation.resume(throwing: AgentRuntimeError("Wait for the current turn or interrupt it first."))
                    return
                }
                if let reasoningEffort,
                   !reasoningEffort.isAccepted(provider: self.provider, model: model) {
                    continuation.resume(throwing: AgentRuntimeError("This provider/model does not support \(reasoningEffort.title) reasoning."))
                    return
                }
                do { if self.provider == .claude { _ = try self.reserveAttachments(attachments) } } catch {
                    continuation.resume(throwing: error)
                    return
                }
                // A terminal `claude --resume` added to the session while this process sat idle:
                // its process is restarted, so the next message carries on from what it added.
                if self.provider == .claude, self.ready, self.claudeSessionDiverged() {
                    do { try self.restartClaudeSelection(because: "the session continued in another Claude Code, which restarts Claude here") } catch {
                        continuation.resume(throwing: error)
                        return
                    }
                }
                self.busy = true
                self.turnSerial += 1
                self.interruptRequested = false
                self.turnMessages.removeAll()
                if self.provider == .codex {
                    self.codexAgents.beginTurn()
                    self.codexCompacted = false
                }
                self.onEvent(.status(.working))
                let submit: (Result<[String: Any], Error>) -> Void = { result in
                    do {
                        _ = try result.get()
                        try self.submit(text: text, model: model, reasoningEffort: reasoningEffort,
                                        attachments: attachments, continuation: continuation)
                    } catch {
                        self.fail(error)
                        continuation.resume(throwing: error)
                    }
                }
                let launch = {
                    do {
                        if self.ready { submit(.success([:])); return }
                        try self.start(model: model, reasoningEffort: reasoningEffort, completion: submit)
                    } catch {
                        self.fail(error)
                        continuation.resume(throwing: error)
                    }
                }
                guard self.provider == .claude, self.ready,
                      model != self.model || reasoningEffort != self.reasoningEffort else { return launch() }
                // Claude changes model and effort in place, keeping its process and the agents
                // it runs in the background; a CLI that can't is restarted with the new choice.
                self.changeClaudeSelection(model: model, effort: reasoningEffort) { changed in
                    guard !self.closed, !self.failed else {
                        return continuation.resume(throwing: AgentRuntimeError("The agent stopped. Send your message again to start it afresh."))
                    }
                    if !changed {
                        do { try self.restartClaudeSelection() } catch {
                            self.busy = false
                            return continuation.resume(throwing: error)
                        }
                    }
                    launch()
                }
    }

    /// Changes the running Claude's model and reasoning effort with its `set_model` and
    /// `apply_flag_settings` control requests. `completion` gets false when the CLI refused
    /// either, or when the effort is cleared, which only a restart reverts to Claude's default.
    private func changeClaudeSelection(model: String?, effort: AgentReasoningEffort?, completion: @escaping (Bool) -> Void) {
        var steps: [(method: String, params: [String: Any])] = []
        if model != self.model { steps.append(("set_model", model.map { ["model": $0] } ?? [:])) }
        if effort != reasoningEffort {
            guard let effort else { return completion(false) }
            steps.append(("apply_flag_settings", ["settings": ["effortLevel": claudeWireEffort(effort, model: model ?? self.model)]]))
        }
        func run(_ index: Int) {
            guard index < steps.count else {
                self.model = model
                self.reasoningEffort = effort
                return completion(true)
            }
            do {
                try request(steps[index].method, params: steps[index].params) { result in
                    if case .success = result { run(index + 1) } else {
                        ServerLog.info("claude selection change refused (\(steps[index].method)); restarting")
                        completion(false)
                    }
                }
            } catch { completion(false) }
        }
        run(0)
    }

    func steer(text: String, attachments: [StagedAgentAttachment]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    guard !self.closed, !self.failed else {
                        throw AgentRuntimeError("Agent is closed or failed; open a new agent pane to resume.")
                    }
                    guard self.busy, self.ready else { throw AgentTurnFinishedError() }
                    if self.provider == .claude {
                        let cost = try self.reserveAttachments(attachments)
                        let send = {
                            do {
                                guard !self.closed, !self.failed else { throw AgentRuntimeError("Agent is closed or failed; open a new agent pane to resume.") }
                                let input = UUID().uuidString.lowercased()
                                try self.write(["type": "user", "message": ["role": "user",
                                    "content": AgentAttachments.claudeContent(text: text, attachments: attachments)],
                                    "parent_tool_use_id": NSNull(), "session_id": self.claude.sessionID ?? self.resumeSession ?? "",
                                    // "next" joins the turn at its next step; "now" would cancel the tools
                                    // in flight as if the user refused them, and can break a compaction.
                                    "uuid": input, "priority": "next"])
                                self.attachmentBudget.commit(cost)
                                self.unconsumedClaudeInputs.insert(input)
                                continuation.resume()
                            } catch { continuation.resume(throwing: error) }
                        }
                        // A foreground agent holds the turn until it finishes, so the follow-up would
                        // wait for it: it moves to the background first, as Ctrl+B does.
                        self.backgroundForegroundAgents(then: send)
                    } else {
                        guard let thread = self.threadID, let turn = self.turnID else {
                            throw AgentRuntimeError("The response is still starting. Try sending again shortly.")
                        }
                        // Codex echoes the ID in the user message it records, which tells a
                        // follow-up it took from one a stop dropped.
                        let client = UUID().uuidString.lowercased()
                        if self.pendingCodexSteers.count < 64 { self.pendingCodexSteers.insert(client) }
                        let steer = {
                            try self.request("turn/steer", params: ["threadId": thread, "expectedTurnId": turn, "clientUserMessageId": client,
                                "input": AgentAttachments.codexInput(text: text, attachments: attachments)]) { result in
                                do { _ = try result.get(); continuation.resume() }
                                catch {
                                    self.pendingCodexSteers.remove(client)
                                    continuation.resume(throwing: error)
                                }
                            }
                        }
                        // A tier changed since the turn started holds for the follow-up too.
                        guard let tier = self.codexServiceTier(model: self.codex.model), tier != self.appliedServiceTier else { return try steer() }
                        try self.request("thread/settings/update", params: CodexServiceTier.settingsUpdate(threadID: thread, tier: tier)) { result in
                            if case .success = result { self.appliedServiceTier = tier }
                            do { try steer() } catch {
                                self.pendingCodexSteers.remove(client)
                                continuation.resume(throwing: error)
                            }
                        }
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func restartClaudeSelection(because reason: String = "the model or reasoning effort changed, which restarts Claude") throws {
        // the source renderer's query identity includes model and effort. Clearing effort must
        // reload provider settings, not silently retain the previous override.
        guard let session = claude.sessionID ?? resumeSession else {
            throw AgentRuntimeError("Claude has not supplied a session ID to resume after changing model or effort.")
        }
        processGeneration = UUID()
        process?.stop()
        process = nil
        stopOutputTails()
        let stopped = claude.endProcess()
        if stopped > 0 {
            onEvent(.item(AgentChatItem(kind: .notice, text: Self.stoppedAgents(stopped, because: reason))))
        }
        pending.removeAll() // Only non-awaited interrupt acknowledgments can remain after an idle turn.
        resumeSession = session
        ready = false
    }

    private func start(model: String?, reasoningEffort: AgentReasoningEffort?,
                       completion: @escaping (Result<[String: Any], Error>) -> Void) throws {
        var environment = AgentProcess.environment()
        // A nested SDK process is intentional, not an interactive Claude session.
        environment.removeValue(forKey: "CLAUDECODE")
        // Only terminals are Tab sessions; an inherited one isn't this agent's.
        environment.removeValue(forKey: "TAB_SESSION_ID")
        let config = launch.provider ?? .builtIn(provider)
        environment = AgentProviderLaunch.environment(config, base: environment)
        environment.merge(launch.environment) { _, tab in tab }

        if let path = launch.path { environment["PATH"] = [path, environment["PATH"]].compactMap { $0 }.joined(separator: ":") }
        if provider == .codex, environment[Self.codexOriginatorVariable] == nil {
            // Codex tailors its model catalog to its client and caches it per originator.
            environment[Self.codexOriginatorVariable] = Self.codexOriginator
        }
        let forking = launch.forkSource != nil && resumeSession == launch.forkSource
        var arguments = provider == .claude
            ? ["--print", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json",
               "--include-partial-messages", "--replay-user-messages", "--permission-prompt-tool", "stdio", "--permission-mode", "default"]
            : Self.codexAppServerArguments(providerArguments: config.arguments)
        if provider == .claude {
            appliedClaudePlanMode = false; appliedNativeMode = nil
            claudeSessionStarted = false
            if let resumeSession { arguments += ["--resume", resumeSession] }
            if forking {
                arguments.append("--fork-session")
                if let point = launch.forkPoint { arguments += ["--resume-session-at", point] }
            }
            prepareClaudeLaunch(&environment, arguments: &arguments, model: model, forking: forking, userArguments: config.arguments)
            if let model { arguments += ["--model", model] }
            if let reasoningEffort { arguments += ["--effort", claudeWireEffort(reasoningEffort, model: model)] }
            if let instructions = self.launch.instructions { arguments += ["--append-system-prompt", instructions] }
            arguments += Self.claudeThinkingArguments(userArguments: config.arguments)
            self.model = model
            self.reasoningEffort = reasoningEffort
            claude.startProcess(resuming: resumeSession != nil)
            claude.autoCompactWindow = ClaudeAgentRuntime.autoCompactWindow(environment["CLAUDE_CODE_AUTO_COMPACT_WINDOW"])
            turnRateLimited = false
            paneFocusFailedTurn = nil
        }
        if provider == .codex { try AgentProviderLaunch.prepareShadowHome(config) }
        arguments += AgentProviderLaunch.homeArguments(config) + config.arguments
        let launch = try launchBuilder?(arguments) ?? launchOverride ?? AgentProcess.Launch(
            executable: AgentProviderLaunch.executable(config, environment: environment),
            arguments: arguments, environment: environment)
        let generation = processGeneration
        process = try AgentProcess(launch: launch, directory: directory, ledger: self.launch.ledger, onLine: { [weak self] line in
            self?.queue.async { [weak self] in
                guard let self, self.processGeneration == generation else { return }
                self.receive(line)
            }
        }, onExit: { [weak self] code, stderr in
            self?.queue.async { [weak self] in
                guard let self, !self.closed, !self.failed, self.processGeneration == generation else { return }
                self.fail(Self.exitFailure(provider: self.provider.name, code: code, stderr: stderr, resuming: self.resumingClaudeSession))
            }
        })
        if provider == .claude {
            // Tab answers Claude's resume-compaction dialog itself; no other dialog is declared.
            try request("initialize", params: ["hooks": [:], "supportedDialogKinds": ["resume_return"]], completion: { result in
                if case .success(let response) = result {
                    self.ready = true
                    let descriptors = AgentCommandDiscovery.descriptors(response["commands"] as? [[String: Any]] ?? [])
                    self.onEvent(.commandDescriptors(Array(descriptors.prefix(256))))
                }
                completion(result)
            })
        } else {
            try request("initialize", params: Self.codexInitializeParams(), completion: { result in
                do {
                    let initialized = try result.get()
                    self.codexVersion = CodexContextInjection.version(userAgent: initialized["userAgent"] as? String)
                    try self.write(["method": "initialized"])
                    var params: [String: Any] = ["cwd": self.directory,
                        "approvalPolicy": Self.codexApprovalPolicy(self.accessMode),
                        "approvalsReviewer": self.codexReviewer,
                        "sandbox": self.accessMode == .fullAccess ? "danger-full-access" : self.accessMode == .ask ? "read-only" : "workspace-write",
                        "config": Self.codexThreadConfig(effort: reasoningEffort?.rawValue)]
                    if let model { params["model"] = model }
                    // Tab's instructions go with each turn as `additionalContext`, which plan
                    // mode's own instructions don't replace.
                    if let resumeSession = self.resumeSession { params["threadId"] = resumeSession }
                    let method = self.resumeSession == nil ? "thread/start" : forking ? "thread/fork" : "thread/resume"
                    let point = forking ? self.launch.forkPoint : nil
                    if method == "thread/fork" {
                        // Only the turns up to the fork point, and none of them sent back.
                        params["excludeTurns"] = true
                        if let point { params["lastTurnId"] = point }
                    }
                    try self.openCodexThread(method, params: params, keptTurn: point) { result in
                        do {
                            let response: [String: Any]
                            do { response = try result.get() } catch where method == "thread/resume" {
                                if let error = error as? CodexRequestError,
                                   AgentFailureClassifier.codexActiveWriter(code: error.code, message: error.message) {
                                    throw AgentFailureError(failure: AgentTurnFailure(kind: .unknown, message: AgentFailureClassifier.codexThreadInUse,
                                        detail: AgentFailureClassifier.diagnostic(error.message), recovery: .retry, code: error.code.map(String.init)))
                                }
                                // A thread Codex no longer has, said in its answer to resuming it:
                                // the conversation carries on in a new one.
                                guard AgentFailureClassifier.codexResumeFoundNothing(error.localizedDescription) else { throw error }
                                throw AgentFailureError(failure: AgentFailureClassifier.classify(
                                    error.localizedDescription, provider: "Codex", kind: .sessionNotFound))
                            }
                            guard let thread = response["thread"] as? [String: Any], let id = thread["id"] as? String else {
                                throw AgentRuntimeError("Codex did not return a thread ID.")
                            }
                            self.threadID = id
                            self.codexAgents.root = id
                            if forking {
                                self.resumeSession = id
                                self.nameForkedCodexThread(id, thread: thread)
                            }
                            self.ready = true
                            self.onEvent(.providerSession(id))
                            if let model = response["model"] as? String {
                                self.codex.model = model
                                self.onEvent(.resolvedModel(model))
                            }
                            if let tier = response["serviceTier"] as? String { self.appliedServiceTier = tier }
                            let history = CodexContextInjection.historyItems(self.launch.injectHistory)
                            guard method == "thread/start", !history.isEmpty else { return completion(.success(response)) }
                            // A conversation handed over from another provider becomes the new
                            // thread's own history; a Codex without the request reads it as before.
                            try self.request("thread/inject_items", params: ["threadId": id, "items": history]) { injected in
                                if case .failure(let error) = injected {
                                    ServerLog.info("codex history not injected: \(error.localizedDescription.prefix(200))")
                                }
                                completion(.success(response))
                            }
                        } catch { completion(.failure(error)) }
                    }
                } catch { completion(.failure(error)) }
            })
        }
    }

    // MARK: Codex threads

    /// Codex's environment variable naming the client its requests come from.
    static let codexOriginatorVariable = "CODEX_INTERNAL_ORIGINATOR_OVERRIDE"
    static let codexOriginator = "tab"

    /// `app-server` and what Tab adds before the provider's own arguments: a thread Tab stops
    /// using unloads at once, releasing its writer lock for other Codex clients. A strict
    /// config refuses the key before Codex 0.154, and Tab can't tell the version, so a
    /// provider that passes `--strict-config` goes without it.
    static func codexAppServerArguments(providerArguments: [String]) -> [String] {
        providerArguments.contains("--strict-config") ? ["app-server"] : ["app-server", "-c", "thread_unload_delay_secs=0"]
    }

    static func codexInitializeParams() -> [String: Any] {
        ["clientInfo": ["name": "tab", "version": Release.version],
         // Tab records each turn's changes itself; Codex's running diff is only traffic.
         "capabilities": ["experimentalApi": true, "optOutNotificationMethods": ["turn/diff/updated"]]]
    }

    /// Settings a Codex thread takes when it loads. Codex holds a turn to the reasoning
    /// effort its thread loaded with, so the effort goes here too. Optional MCP servers get
    /// ten seconds to start, as one run with `npx` or `uvx` takes longer than the default.
    static func codexThreadConfig(effort: String?) -> [String: Any] {
        var config: [String: Any] = ["tools.update_plan.enabled": true, "mcp_optional_startup_grace_ms": 10_000,
                                     "features.concurrent_reasoning_summaries": true]
        if let effort { config["model_reasoning_effort"] = effort }
        return config
    }

    /// The approval policy for `mode`. Full access answers every command and file change, yet
    /// lets MCP servers' questions through: `never` would refuse them before Tab sees them.
    static func codexApprovalPolicy(_ mode: AgentAccessMode) -> Any {
        switch mode {
        case .fullAccess:
            ["granular": ["mcp_elicitations": true, "request_permissions": false, "rules": false,
                          "sandbox_approval": false, "skill_approval": false]]
        case .ask: "untrusted"
        case .standard: "on-request"
        }
    }

    /// Who answers Codex's approvals: its own reviewer in Auto, else the person. Sent every
    /// time, so a resumed thread doesn't keep a reviewer chosen before.
    private var codexReviewer: String { nativeMode == .auto ? "auto_review" : "user" }

    /// Starts, resumes or forks a Codex thread. A conversation archived in another client is
    /// unarchived first. A fork Codex can't cut at `keptTurn` is made whole, then its later
    /// turns are reverted.
    private func openCodexThread(_ method: String, params: [String: Any], keptTurn: String?, unarchived: Bool = false,
                                 completion: @escaping (Result<[String: Any], Error>) -> Void) throws {
        try request(method, params: params) { result in
            guard case .failure(let error) = result, method != "thread/start" else { return completion(result) }
            let message = (error as? CodexRequestError)?.message ?? error.localizedDescription
            do {
                if !unarchived, AgentFailureClassifier.codexArchived(message), let thread = params["threadId"] as? String {
                    try self.request("thread/unarchive", params: ["threadId": thread]) { unarchive in
                        if case .failure = unarchive { return completion(result) }
                        do { try self.openCodexThread(method, params: params, keptTurn: keptTurn, unarchived: true, completion: completion) }
                        catch { completion(.failure(error)) }
                    }
                    return
                }
                if method == "thread/fork", let keptTurn, params["lastTurnId"] != nil, message.contains("lastTurnId") {
                    var whole = params
                    whole["lastTurnId"] = nil
                    try self.request("thread/fork", params: whole) { fork in
                        guard case .success(let response) = fork, let thread = (response["thread"] as? [String: Any])?["id"] as? String else {
                            return completion(fork)
                        }
                        self.revertCodexThread(thread, after: keptTurn) { reverted in
                            completion(reverted.map { _ in response })
                        }
                    }
                    return
                }
            } catch { return completion(.failure(error)) }
            completion(result)
        }
    }

    /// Gives a thread a fork made the conversation's title, when Codex gave it none, so its
    /// history names it as Tab does. A Codex without `thread/name/set` leaves it unnamed.
    private func nameForkedCodexThread(_ id: String, thread: [String: Any]) {
        let existing = (thread["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard existing.isEmpty, let title = launch.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return }
        try? request("thread/name/set", params: ["threadId": id, "name": String(title.prefix(256))]) { result in
            if case .failure(let error) = result { ServerLog.info("codex thread name not set: \(error.localizedDescription.prefix(200))") }
        }
    }

    /// Reverts every turn of Codex thread `thread` after `keptTurn`, found by listing its turns
    /// newest first. Safe to repeat: once the kept turn is the newest, nothing is reverted.
    private func revertCodexThread(_ thread: String, after keptTurn: String, cursor: String? = nil, seen: Set<String> = [],
                                   oldest: String? = nil, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        var params: [String: Any] = ["threadId": thread, "limit": 100, "sortDirection": "desc", "itemsView": "summary"]
        if let cursor { params["cursor"] = cursor }
        do {
            try request("thread/turns/list", params: params) { result in
                do {
                    let page = try result.get()
                    var oldest = oldest
                    for turn in (page["data"] as? [[String: Any]] ?? []) {
                        guard let id = turn["id"] as? String else { continue }
                        if id == keptTurn {
                            guard let before = oldest else { return completion(.success([:])) }
                            try self.request("thread/revert", params: ["threadId": thread, "beforeTurnId": before], completion: completion)
                            return
                        }
                        oldest = id
                    }
                    guard let next = page["nextCursor"] as? String, !next.isEmpty, !seen.contains(next), seen.count < 64 else {
                        throw AgentRuntimeError("Codex no longer has the turn this conversation continues from.")
                    }
                    self.revertCodexThread(thread, after: keptTurn, cursor: next, seen: seen.union([next]), oldest: oldest, completion: completion)
                } catch { completion(.failure(error)) }
            }
        } catch { completion(.failure(error)) }
    }

    private func submit(text: String, model: String?, reasoningEffort: AgentReasoningEffort?,
                        attachments: [StagedAgentAttachment],
                        continuation: CheckedContinuation<Void, Error>) throws {
        if provider == .claude {
            let submitUser: (Result<[String: Any], Error>) -> Void = { result in
                do {
                    _ = try result.get()
                    self.claude.beginTurn()
                    self.claude.clearFinishedSubagents()
                    try self.write(["type": "user", "message": ["role": "user", "content": AgentAttachments.claudeContent(text: text, attachments: attachments)],
                                     "parent_tool_use_id": NSNull(), "session_id": self.claude.sessionID ?? self.resumeSession ?? ""])
                    self.attachmentBudget.commit(ClaudeAttachmentBudget.cost(attachments.map(\.attachment)))
                    self.hasSubmittedTurn = true
                    continuation.resume()
                } catch {
                    self.fail(error)
                    continuation.resume(throwing: error)
                }
            }
            try applyClaudeMode(then: submitUser)
        } else {
            guard let threadID else { throw AgentRuntimeError("Codex thread is not initialized.") }
            let invocation = AgentSlashCommand(text: text)
            if let command = invocation, ["compact", "review"].contains(command.name) {
                if let error = command.validationError(provider: .codex, commands: ["compact", "review"], hasAttachments: !attachments.isEmpty) {
                    throw AgentRuntimeError(error)
                }
                guard attachments.isEmpty else { throw AgentRuntimeError("This command does not accept attachments.") }
                let method = command.name == "compact" ? "thread/compact/start" : "review/start"
                var params: [String: Any] = ["threadId": threadID]
                if command.name == "review" {
                    var target = ["type": "uncommittedChanges"]
                    if command.arguments.hasPrefix("branch ") { target = ["type": "baseBranch", "branch": String(command.arguments.dropFirst(7)).trimmingCharacters(in: .whitespaces)] }
                    if command.arguments.hasPrefix("commit ") { target = ["type": "commit", "sha": String(command.arguments.dropFirst(7)).trimmingCharacters(in: .whitespaces)] }
                    params["target"] = target; params["delivery"] = "inline"
                }
                try request(method, params: params) { result in
                    do { _ = try result.get(); continuation.resume() }
                    catch { self.fail(error); continuation.resume(throwing: error) }
                }
                return
            }
            try codexSelection(model: model, reasoningEffort: reasoningEffort) { selection in
                do {
                    let (wireModel, effort) = try selection.get()
                    var params: [String: Any] = ["threadId": threadID, "input": AgentAttachments.codexInput(text: text, attachments: attachments)]
                    // Source codexRuntimeModeTurnDefaults: explicitly reset on every
                    // turn so leaving Full access restores native prompting/sandboxing.
                    self.applyCodexTurnPolicy(&params)
                    if let wireModel { params["model"] = wireModel }
                    if let effort { params["effort"] = effort }
                    // Reasoning summaries unless the person's config chose how Codex writes them.
                    if self.codexSummaryConfigured == false { params["summary"] = "auto" }
                    if let context = self.codexAdditionalContext() {
                        params["additionalContext"] = context
                        self.codexSentContext = context
                    }
                    let tier = self.codexServiceTier(model: wireModel)
                    if let tier { params["serviceTier"] = tier }
                    if self.planModeConfigured, let collaborationModel = wireModel {
                        params["collaborationMode"] = ["mode": self.planMode ? "plan" : "default",
                            "settings": ["model": collaborationModel, "reasoning_effort": effort as Any? ?? NSNull(),
                                         "developer_instructions": NSNull()]]
                    } else if self.planMode {
                        throw AgentRuntimeError("Choose an explicit model before starting plan mode.")
                    }
                    try self.request("turn/start", params: params) { result in
                        do {
                            let response = try result.get()
                            self.model = model
                            if let tier { self.appliedServiceTier = tier }
                            if let wireModel {
                                self.codex.model = wireModel
                                self.onEvent(.resolvedModel(wireModel))
                            }
                            self.reasoningEffort = reasoningEffort
                            self.hasSubmittedTurn = true
                            if self.busy, let turn = response["turn"] as? [String: Any] { self.turnID = turn["id"] as? String }
                            continuation.resume()
                        } catch {
                            self.fail(error)
                            continuation.resume(throwing: error)
                        }
                    }
                } catch {
                    self.fail(error)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Asks Claude for summaries of its thinking, which it otherwise leaves empty, unless the
    /// provider's own arguments already choose how thinking shows or load settings.
    static func claudeThinkingArguments(userArguments: [String]) -> [String] {
        let chosen = { (flag: String) in userArguments.contains { $0 == flag || $0.hasPrefix(flag + "=") } }
        var arguments: [String] = []
        if !chosen("--thinking-display") { arguments += ["--thinking-display", "summarized"] }
        if !chosen("--settings") { arguments += ["--settings", #"{"showThinkingSummaries":true}"#] }
        return arguments
    }

    /// The approval policy, reviewer and sandbox every Codex turn sends, so leaving Full
    /// access or Auto restores Codex's own prompting and sandbox.
    private func applyCodexTurnPolicy(_ params: inout [String: Any]) {
        params["approvalPolicy"] = Self.codexApprovalPolicy(accessMode)
        params["approvalsReviewer"] = codexReviewer
        params["sandboxPolicy"] = ["type": accessMode == .fullAccess ? "dangerFullAccess" : accessMode == .ask ? "readOnly" : "workspaceWrite"]
    }

    private func claudeWireEffort(_ effort: AgentReasoningEffort, model: String?) -> String {
        let model = (model ?? "").lowercased().replacingOccurrences(of: ".", with: "-")
        // Source manifest adapter.claudeCode.effortMap for the two legacy profiles.
        if effort == .xhigh, model.contains("opus-4-7") { return "max" }
        if effort == .max, model.contains("sonnet-4-6") { return "high" }
        return effort.rawValue
    }

    private func codexSelection(model: String?, reasoningEffort: AgentReasoningEffort?,
                                completion: @escaping (Result<(String?, String?), Error>) -> Void) throws {
        let resumedDefaults = !hasSubmittedTurn && resumeSession != nil
        let resetModel = model == nil && (planModeConfigured || resumedDefaults || (hasSubmittedTurn && self.model != nil))
        let resetEffort = reasoningEffort == nil && (resumedDefaults
            || (hasSubmittedTurn && (self.reasoningEffort != nil || model != self.model)))
        guard resetModel || resetEffort else {
            completion(.success((model, reasoningEffort?.rawValue)))
            return
        }
        // Codex turn/start overrides persist to subsequent turns. Omitting a
        // cleared selector would keep its old value. Read real provider defaults.
        try request("config/read", params: ["includeLayers": false, "cwd": directory]) { result in
            do {
                let config = try result.get()["config"] as? [String: Any] ?? [:]
                // Read anyway here: whether the person chose how reasoning is summarized.
                if let summary = config["model_reasoning_summary"], !(summary is NSNull) {
                    self.codexSummaryConfigured = true
                } else { self.codexSummaryConfigured = false }
                self.codexConfiguredServiceTier = CodexServiceTier.configured(config)
                try self.reloadThreadIfMcpServerRemoved(config: config)
                try self.codexModels { result in
                    do {
                        let models = try result.get()
                        for entry in models.prefix(512) {
                            if let id = (entry["model"] ?? entry["id"]) as? String { self.codexModelEntries[id] = entry }
                        }
                        let defaultModel = config["model"] as? String
                            ?? models.first(where: { $0["isDefault"] as? Bool == true })?["model"] as? String
                        let effectiveModel = model ?? defaultModel
                        let descriptor = models.first { ($0["model"] as? String ?? $0["id"] as? String) == effectiveModel }
                        let defaultEffort = config["model_reasoning_effort"] as? String
                            ?? descriptor?["defaultReasoningEffort"] as? String
                        guard (!resetModel || defaultModel != nil), (!resetEffort || defaultEffort != nil) else {
                            throw AgentRuntimeError("Codex did not report its default model/effort. Cannot safely reset this selection; choose explicit values.")
                        }
                        completion(.success((resetModel ? defaultModel : model,
                                             resetEffort ? defaultEffort : reasoningEffort?.rawValue)))
                    } catch { completion(.failure(error)) }
                }
            } catch { completion(.failure(error)) }
        }
    }

    private func codexModels(cursor: String? = nil, rows: [[String: Any]] = [],
                             cursors: Set<String> = [],
                             completion: @escaping (Result<[[String: Any]], Error>) -> Void) throws {
        var params: [String: Any] = ["includeHidden": false, "limit": 100]
        if let cursor { params["cursor"] = cursor }
        try request("model/list", params: params) { result in
            do {
                let response = try result.get()
                let models = rows + (response["data"] as? [[String: Any]] ?? [])
                guard models.count <= 4096 else { throw AgentRuntimeError("Codex model catalog is too large.") }
                if let next = response["nextCursor"] as? String, !next.isEmpty {
                    guard cursors.count < 32, !cursors.contains(next) else {
                        throw AgentRuntimeError("Codex model catalog pagination did not finish.")
                    }
                    try self.codexModels(cursor: next, rows: models, cursors: cursors.union([next]), completion: completion)
                } else { completion(.success(models)) }
            } catch { completion(.failure(error)) }
        }
    }

    private var planMode = false
    /// Standing approvals the user granted in this conversation, each as narrow as its tool
    /// allows; never questions or plans. They stay here, in the server: the provider is never
    /// handed a rule, so ending a grant takes effect for the very next call.
    private var approvalGrants: [AgentApprovalGrant] = []
    private var planModeConfigured = false
    private var appliedClaudePlanMode = false

    /// Claude's own permission mode the conversation asks for, and the one its process runs in.
    private var nativeMode: AgentNativePermissionMode?
    private var appliedNativeMode: AgentNativePermissionMode?

    /// Takes effect with the next message, as plan mode does. Only the modes Tab knows reach
    /// Claude: any other, as a newer build or a hand edit may have saved, such as
    /// `bypassPermissions`, is dropped, and the conversation says so.
    func setNativePermissionMode(_ mode: AgentNativePermissionMode?) async throws {
        try await perform {
            if self.provider == .codex {
                // Codex takes Auto, its own reviewer; it applies from the next message.
                guard let mode, mode != .auto else { self.nativeMode = mode; return }
                ServerLog.info("codex permission mode unknown: \(mode.rawValue.prefix(64))")
                self.nativeMode = nil
                self.onEvent(.nativePermissionMode(nil))
                self.onEvent(.item(AgentChatItem(kind: .notice, text: "Codex doesn't take the “\(String(mode.title.prefix(64)))” permission mode, so it asks as usual.")))
                return
            }
            guard self.provider == .claude else { return }
            if let mode, !AgentNativePermissionMode.available(for: .claude).contains(mode) {
                ServerLog.info("claude permission mode unknown: \(mode.rawValue.prefix(64))")
                self.nativeMode = nil
                self.onEvent(.nativePermissionMode(nil))
                self.onEvent(.item(AgentChatItem(kind: .notice, text: "Tab doesn't know the “\(String(mode.rawValue.prefix(64)))” permission mode, so Claude Code asks as usual.")))
                return
            }
            self.nativeMode = mode
        }
    }

    /// Puts Claude in plan mode, the conversation's native mode or its default, as the next
    /// message needs, then calls `next`. A native mode Claude refuses, as an older CLI refuses
    /// `auto`, is dropped with a notice saying why, and the message goes in the default mode.
    private func applyClaudeMode(then next: @escaping (Result<[String: Any], Error>) -> Void) throws {
        let native = nativeMode
        let wanted = planMode ? "plan" : native?.rawValue ?? "default"
        let applied = appliedClaudePlanMode ? "plan" : appliedNativeMode?.rawValue ?? "default"
        guard wanted != applied else { return next(.success([:])) }
        if !planMode, let native, let locked = claudeModeLockout(native.rawValue) {
            // Claude's settings turn this mode off, so it would refuse it: said once, before asking.
            nativeMode = nil
            onEvent(.nativePermissionMode(nil))
            onEvent(.item(AgentChatItem(kind: .notice, text: "Claude Code's settings turn off \(locked) mode, so it asks as usual.")))
            return try applyClaudeMode(then: next)
        }
        try request("set_permission_mode", params: ["mode": wanted]) { result in
            switch result {
            case .success:
                self.appliedClaudePlanMode = self.planMode
                if !self.planMode { self.appliedNativeMode = native }
                next(result)
            case .failure(let error):
                guard !self.planMode, let refused = self.nativeMode else { return next(result) }
                ServerLog.info("claude permission mode refused: \(refused.rawValue)")
                self.nativeMode = nil
                self.onEvent(.nativePermissionMode(nil))
                self.onEvent(.item(AgentChatItem(kind: .notice, text: "Claude Code didn't accept the \(refused.title) mode, so it asks as usual.",
                                                 detail: error.localizedDescription)))
                do { try self.applyClaudeMode(then: next) } catch { next(.failure(error)) }
            }
        }
    }

    func setPlan(_ enabled: Bool) async throws {
        try await perform { self.planMode = enabled; self.planModeConfigured = true }
    }

    func approve(request: String, allow: Bool) async throws {
        try await approve(request: request, allow: allow, always: false, reason: nil)
    }

    func approve(request: String, allow: Bool, always: Bool, reason: String?) async throws {
        try await perform {
            // A mode change may have answered the same request while a manual
            // response was in flight. Return the real, already-completed outcome.
            if self.approvals[request] == nil, self.completedApprovals.contains(request) { return }
            if let reason = self.expiredRequests[request] { throw AgentRuntimeError(reason) }
            guard let approval = self.approvals[request] else { throw AgentRuntimeError("Approval is no longer pending.") }
            if reason != nil, self.provider != .claude {
                throw AgentRuntimeError("Codex can't take a reason with a denial.")
            }
            guard always else {
                try self.resolveApproval(request, allow: allow, reason: reason)
                return
            }
            guard allow, self.provider == .claude, Self.proposedGrant(approval) != nil else {
                throw AgentRuntimeError("This request can only be allowed once.")
            }
            try self.resolve(request, decision: "allowAlways")
        }
    }

    /// Keeps `grant`, says so, and answers the pending requests it covers.
    private func grant(_ grant: AgentApprovalGrant) throws {
        if !approvalGrants.contains(grant) { approvalGrants.append(grant) }
        onEvent(.approvalGrant(grant))
        onEvent(.item(AgentChatItem(kind: .notice, text: "Allowed \(grant.summary) for the rest of this conversation.")))
        try allowPendingAutomatically()
    }

    /// Whole-tool grants, as conversations saved them before grants were scoped.
    func setAlwaysAllowed(_ tools: Set<String>) async throws {
        try await setApprovalGrants(tools.sorted().map { AgentApprovalGrant(tool: $0) })
    }

    /// The conversation's standing approvals, replacing those held.
    func setApprovalGrants(_ grants: [AgentApprovalGrant]) async throws {
        try await perform {
            self.approvalGrants = grants
            try self.allowPendingAutomatically()
        }
    }

    /// What a Claude tool call is about, for grants: its command, file path or URL.
    static func grantSubject(tool: String, input: [String: Any]) -> String? {
        switch AgentApprovalScope.subject(of: tool) {
        case .command: input["command"] as? String
        case .path: (input["file_path"] ?? input["notebook_path"] ?? input["path"]) as? String
        case .domain: input["url"] as? String
        case .tool: nil
        }
    }

    /// Whether a Claude call asks to run outside its sandbox: never answered by a grant or an
    /// access mode, only by the user.
    static func disablesSandbox(_ input: [String: Any]) -> Bool {
        guard let value = input["dangerouslyDisableSandbox"] else { return false }
        if let flag = value as? Bool { return flag }
        // Anything but a plain `false` might be read as true by the CLI.
        return !(value is NSNull)
    }

    /// What Always Allow grants for a Claude request: one grant, exactly what its button names.
    ///
    /// The grant stays in the server; Claude is never sent a rule (`updatedPermissions`), so
    /// ending the grant takes effect at once. Claude's own allow rules for the tool
    /// (`permission_suggestions` of type `addRules`) may only shape it: the first of them that
    /// the strict matcher agrees covers this very request becomes the grant, and every other
    /// rule is dropped. Without one, the grant is this command, this file or this host exactly,
    /// and only tools named for one narrow kind of call can be granted whole. Nil when the
    /// request can only be allowed once, as one that disables the sandbox can.
    static func proposedGrant(_ request: [String: Any]) -> AgentApprovalGrant? {
        guard let tool = request["tool_name"] as? String, AgentApprovalScope.canAlwaysAllow(tool) else { return nil }
        let input = request["input"] as? [String: Any] ?? [:]
        guard !disablesSandbox(input) else { return nil }
        let kind = AgentApprovalScope.subject(of: tool)
        if kind == .tool { return AgentApprovalGrant(tool: tool) }
        guard let subject = grantSubject(tool: tool, input: input), !subject.isEmpty, subject.utf8.count <= 4096 else { return nil }
        if kind == .command, AgentProtectedPaths.standard.named(inCommand: subject) { return nil }
        for suggestion in (request["permission_suggestions"] as? [[String: Any]] ?? []).prefix(16)
            where suggestion["type"] as? String == "addRules" && suggestion["behavior"] as? String == "allow" {
            for entry in (suggestion["rules"] as? [[String: Any]] ?? []).prefix(16) where entry["toolName"] as? String == tool {
                guard let content = entry["ruleContent"] as? String, let grant = suggestedGrant(tool: tool, kind: kind, rule: content),
                      grant.covers(tool: tool, subject: subject) else { continue }
                return grant
            }
        }
        let exact: AgentApprovalGrant?
        switch kind {
        case .tool:
            exact = nil
        case .command:
            exact = .command(subject, tool: tool)
        case .path:
            exact = subject.hasPrefix("/") ? AgentApprovalGrant(tool: tool, rule: URL(fileURLWithPath: subject).standardizedFileURL.path) : nil
        case .domain:
            exact = AgentWebOrigin(subject).map { origin in
                AgentApprovalGrant(tool: tool, rule: "domain:" + origin.host + (origin.hasDefaultPort ? "" : ":\(origin.port)"))
            }
        }
        // Offered only when it answers this very request, so the button never names a grant
        // that wouldn't cover the call it is shown on.
        return exact.flatMap { $0.covers(tool: tool, subject: subject) ? $0 : nil }
    }

    /// Claude's suggested rule `rule` for `tool` as a grant, when it is one the matcher reads:
    /// a command prefix (`prefix:*` or `prefix *`) or exact command, an absolute path or
    /// folder, or a `domain:` host.
    private static func suggestedGrant(tool: String, kind: AgentApprovalScope.Subject, rule: String) -> AgentApprovalGrant? {
        let rule = rule.trimmingCharacters(in: .whitespaces)
        guard !rule.isEmpty, rule.utf8.count <= 4096, rule != "*" else { return nil }
        switch kind {
        case .command:
            for suffix in [":*", " *"] where rule.hasSuffix(suffix) {
                return .commandPrefix(String(rule.dropLast(suffix.count)), tool: tool)
            }
            return .command(rule, tool: tool)
        case .path, .domain:
            return AgentApprovalGrant(tool: tool, rule: rule)
        case .tool:
            return nil
        }
    }

    /// The tool name Tab's own grants for Codex and ACP commands carry, matched as shell commands.
    static let codexCommandTool = "Bash"

    /// The grant `holdStandingDecisions` kept with a Codex request.
    static func heldGrant(_ approval: [String: Any]) -> AgentApprovalGrant? {
        guard let held = approval["heldGrant"] as? [String: Any], let rule = held["rule"] as? String else { return nil }
        if held["exact"] as? Bool == true { return .command(rule, tool: codexCommandTool) }
        return rule.hasSuffix(":*") ? .commandPrefix(String(rule.dropLast(2)), tool: codexCommandTool) : nil
    }

    /// The decision that stands for a standing approval Tab keeps rather than Codex.
    static let heldStandingDecision = "tabConversation"
    /// The decision Tab adds when Codex offers no way to refuse a request.
    static let ownDecline = "decline"

    /// Takes Codex's own standing approvals off a request. Codex keeps one itself, for the
    /// session or in its exec-policy rules for every later session, and stops asking about
    /// what it covers, where choosing Ask in Tab couldn't end it. Instead a command is
    /// answered once and Tab keeps the grant, as for Claude: an exact command, or the prefix
    /// Codex proposed when the strict matcher offers it. Other standing allows, such as for
    /// file changes, more permissions or a network host, aren't offered. Returns the grant
    /// the request's "Allow in this conversation" keeps, if it has one.
    static func holdStandingDecisions(_ presentation: inout AgentProviderRequests.Presented, method: String,
                                      params: [String: Any], directory: String) -> AgentApprovalGrant? {
        let standing = { (decision: AgentApprovalDecision) in decision.kind == .allowForSession || decision.kind == .allowAlways }
        guard presentation.request.decisions.contains(where: standing) else { return nil }
        for decision in presentation.request.decisions where standing(decision) { presentation.offered[decision.id] = nil }
        presentation.request.decisions.removeAll(where: standing)
        let request = AgentPermissionRequests.codex(method: method, params: params, directory: directory)
        guard request.kind == .command, let command = request.command, !command.isEmpty, command.utf8.count <= 4096,
              !AgentProtectedPaths.standard.named(inCommand: command),
              let once = presentation.request.decisions.firstIndex(where: { $0.kind == .allowOnce }) else { return nil }
        let proposed = (params["availableDecisions"] as? [Any] ?? []).lazy
            .compactMap { (($0 as? [String: Any])?["acceptWithExecpolicyAmendment"] as? [String: Any])?["execpolicy_amendment"] as? [String] }
            .compactMap { AgentApprovalGrant.commandPrefix($0.joined(separator: " "), tool: codexCommandTool) }
            .first { $0.covers(tool: codexCommandTool, subject: command) }
        let grant = proposed ?? .command(command, tool: codexCommandTool)
        guard grant.covers(tool: codexCommandTool, subject: command) else { return nil }
        let onceID = presentation.request.decisions[once].id
        presentation.request.decisions.insert(
            .init(id: heldStandingDecision, kind: .allowForSession, title: "Allow in this conversation",
                  consequence: "Runs it, and allows \(grant.summary) without asking for the rest of this conversation."),
            at: presentation.request.decisions.index(after: once))
        presentation.offered[heldStandingDecision] = presentation.offered[onceID]
        return grant
    }

    /// The paths whose edits always ask.
    private var protectedPaths: AgentProtectedPaths { .standard }

    /// The access mode approvals are answered by. Answering every Claude request is bypassing
    /// its permissions, so where Claude's settings, an organization's managed ones above all,
    /// turn bypassing off, Full access answers as the standard mode does.
    private var effectiveAccessMode: AgentAccessMode {
        accessMode == .fullAccess && provider == .claude && claudeLockouts.bypassPermissionsDisabled ? .standard : accessMode
    }

    /// Says once per conversation that Claude's settings hold Full access back.
    private func noteBypassLockout() {
        guard accessMode == .fullAccess, provider == .claude, claudeLockouts.bypassPermissionsDisabled, !notedBypassLockout else { return }
        notedBypassLockout = true
        onEvent(.item(AgentChatItem(kind: .notice,
            text: "Claude Code's settings turn off bypassing permissions, so Full access asks as Ask does.")))
    }
    private var notedBypassLockout = false

    /// Whether an edit of `path`, relative to the working folder or absolute, touches a protected path.
    private func editsProtectedPath(_ path: String?) -> Bool {
        path.map { AgentPermissionRequests.editsProtectedPath($0, in: directory, protecting: protectedPaths) } ?? false
    }

    private func allowPendingAutomatically() throws {
        for id in approvals.keys.sorted() {
            guard let approval = approvals[id], automaticallyAllows(approval), presented[id]?.request.first(.allowOnce) != nil else { continue }
            try resolveApproval(id, allow: true, automatic: true)
        }
    }

    /// Changes host approvals immediately without restarting an active turn.
    /// Codex native prompting/sandbox changes are sent on its next turn/start.
    func setAccess(_ mode: AgentAccessMode) async throws {
        try await perform {
            self.accessMode = mode
            self.noteBypassLockout()
            try self.allowPendingAutomatically()
        }
    }

    private func automaticallyAllows(_ approval: [String: Any]) -> Bool {
        let tool = approval["tool_name"] as? String
        guard tool != "AskUserQuestion", tool != "ExitPlanMode",
              approval["method"] as? String != "mcpServer/elicitation/request" else { return false }
        if effectiveAccessMode == .fullAccess { return true }
        if provider == .claude {
            let input = approval["input"] as? [String: Any] ?? [:]
            // Running unsandboxed is the user's call every time when short of Full access.
            if Self.disablesSandbox(input) { return false }
            // A shell command writes where no edit request shows: short of Full access, grants don't cover a protected path.
            if let tool, AgentApprovalScope.subject(of: tool) == .command, let command = input["command"] as? String,
               protectedPaths.named(inCommand: command) { return false }
            if let tool {
                let subject = Self.grantSubject(tool: tool, input: input)
                // Short of Full access, standing grants don't cover protected paths: see `AgentProtectedPaths`.
                if AgentApprovalScope.subject(of: tool) == .path, editsProtectedPath(subject) { return false }
                if approvalGrants.contains(where: { $0.covers(tool: tool, subject: subject, protecting: protectedPaths, within: directory) }) { return true }
            }
        } else if let method = approval["method"] as? String {
            let request = AgentPermissionRequests.codex(method: method, params: approval, directory: directory)
            if AgentPermissionRequests.editsProtectedPath(request, protecting: protectedPaths) { return false }
            if request.kind == .command, let command = request.command, protectedPaths.named(inCommand: command) { return false }
            // A standing approval kept here rather than in Codex (see `holdStandingDecisions`).
            if request.kind == .command, let command = request.command,
               approvalGrants.contains(where: { $0.covers(tool: Self.codexCommandTool, subject: command) }) { return true }
        }
        switch effectiveAccessMode {
        case .ask: return false
        case .fullAccess: return true
        case .standard:
            // Reading and searching only. Fetching a URL can carry what the agent read
            // anywhere, so WebFetch asks.
            guard provider == .claude, let tool else { return false }
            return ["Read", "Glob", "Grep", "WebSearch"].contains(tool)
        }
    }

    /// The legacy Allow and Deny: Allow is the one-time approval, Deny declines, or
    /// cancels when the provider offered no plain decline.
    private func resolveApproval(_ id: String, allow: Bool, automatic: Bool = false, reason: String? = nil) throws {
        guard let offered = presented[id]?.request else { throw AgentRuntimeError("Approval is no longer pending.") }
        let choice = allow ? offered.first(.allowOnce) : offered.first(.decline) ?? offered.first(.cancel)
        guard let choice else {
            throw AgentRuntimeError("\(provider.name) did not offer a one-time \(allow ? "approval" : "rejection"). Choose one of the request's own options.")
        }
        try resolve(id, decision: choice.id, automatic: automatic, reason: reason)
    }

    /// Sends the provider's own value for `decision` and records it on the request's row.
    private func resolve(_ id: String, decision: String, automatic: Bool = false, reason: String? = nil,
                         answers: [String: [String]]? = nil) throws {
        guard let approval = approvals[id] ?? questions[id]?.wire, let presentation = presented[id],
              let choice = presentation.request.decision(decision), let value = presentation.offered[decision] else {
            throw AgentRuntimeError("That option isn't offered for this request.")
        }
        // What a Claude Always Allow keeps: read before the request is answered, and refused
        // when there is nothing narrow to keep.
        let proposal = provider == .claude && choice.kind == .allowAlways && !automatic ? Self.proposedGrant(approval) : nil
        if provider == .claude, choice.kind == .allowAlways, !automatic, proposal == nil {
            throw AgentRuntimeError("This request can only be allowed once.")
        }
        if provider == .claude, approval[Self.claudeElicitationKey] != nil {
            var result: [String: Any] = ["action": value]
            if choice.kind == .submit {
                guard let form = presentation.form else { throw AgentRuntimeError("This request has no form.") }
                let answers = answers ?? [:]
                do { try form.validate(answers: answers, cancelled: false) } catch { throw AgentRuntimeError("Answer each required question first.") }
                result["content"] = try AgentProviderRequests.elicitationContent(answers, fields: presentation.fields)
            }
            try write(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": result]])
        } else if provider == .claude {
            let input = approval["input"] as? [String: Any] ?? [:]
            let allow = choice.kind.allows
            var response: [String: Any] = ["behavior": allow ? "allow" : "deny"]
            let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if allow { response["updatedInput"] = input }
            else { response["message"] = reason.isEmpty ? "User declined tool execution." : "User declined tool execution: " + reason }
            if let toolID = approval["tool_use_id"] { response["toolUseID"] = toolID }
            // How the person decided, which Claude records for its permission analytics and hooks.
            if !automatic { response["decisionClassification"] = choice.kind == .allowAlways ? "user_permanent" : allow ? "user_temporary" : "user_reject" }
            try write(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": response]])
            // A refused plan leaves Claude planning: the mode it opened in is asked for again.
            if !allow, approval["tool_name"] as? String == "ExitPlanMode", planMode { appliedClaudePlanMode = false }
        } else {
            let wireID = approval["wireID"] ?? id
            switch approval["method"] as? String {
            case _ where value is NSNull:
                // Tab's own Decline, for a request Codex offered no refusal for.
                try write(["id": wireID, "error": ["code": -32000, "message": "The person declined this request."]])
            case "item/permissions/requestApproval":
                try write(["id": wireID, "result": AgentProviderRequests.codexPermissionsResponse(decision: decision, offered: value)])
            case "mcpServer/elicitation/request":
                var result: [String: Any] = ["action": value]
                if choice.kind == .submit {
                    guard let form = presentation.form else { throw AgentRuntimeError("This request has no form.") }
                    let answers = answers ?? [:]
                    do { try form.validate(answers: answers, cancelled: false) } catch { throw AgentRuntimeError("Answer each required question first.") }
                    result["content"] = try AgentProviderRequests.elicitationContent(answers, fields: presentation.fields)
                }
                try write(["id": wireID, "result": result])
            default:
                try write(["id": wireID, "result": ["decision": value]])
            }
        }
        if choice.kind.allows, approval["tool_name"] as? String == "ExitPlanMode" {
            planMode = false; appliedClaudePlanMode = false; appliedNativeMode = nil
            onEvent(.planMode(false))
        }
        approvals.removeValue(forKey: id)
        questions.removeValue(forKey: id)
        if id.utf8.count <= 1024, completedApprovals.insert(id).inserted {
            completedApprovalOrder.append(id)
            if completedApprovalOrder.count > 512 {
                completedApprovals.remove(completedApprovalOrder.removeFirst())
            }
        }
        let text = automatic ? "Automatically approved" : AgentProviderRequests.outcomeText(choice.kind, title: choice.title)
        settle(id, text: text, outcome: .init(decision: choice.id, kind: choice.kind, title: choice.title,
                                              source: automatic ? .automatic : .user))
        if let proposal { try grant(proposal) }
        if provider != .claude, decision == Self.heldStandingDecision, !automatic, let held = Self.heldGrant(approval) { try grant(held) }
        onEvent(.status(approvals.isEmpty && questions.isEmpty ? (busy ? .working : .idle) : .waiting))
    }

    /// Answers a pending request with one of the decisions it offered.
    func decide(request id: String, decision: String, answers: [String: [String]]?) async throws {
        try await perform {
            if let reason = self.expiredRequests[id] { throw AgentRuntimeError(reason) }
            guard self.approvals[id] != nil || self.questions[id] != nil else {
                if self.completedApprovals.contains(id) || self.answeredQuestions.contains(id) { return }
                throw AgentRuntimeError("This request is no longer pending.")
            }
            guard self.presented[id]?.request.decision(decision) != nil else {
                throw AgentRuntimeError("That option isn't offered for this request.")
            }
            try self.resolve(id, decision: decision, answers: answers)
            if self.questions[id] == nil { self.answeredQuestions.insert(id) }
        }
    }

    /// Records how a request ended on its row, keeping what it asked for.
    private func settle(_ id: String, text: String, outcome: AgentApprovalRequest.Outcome) {
        var row = pendingRows.removeValue(forKey: id) ?? AgentChatItem(id: id, kind: .approval, text: text)
        row.text = text
        row.isComplete = true
        row.updatedAt = nil
        if var request = presented.removeValue(forKey: id)?.request ?? row.approval {
            request.outcome = outcome
            row.approval = request
        }
        for (key, value) in requestKeys where value == id { requestKeys.removeValue(forKey: key) }
        onEvent(.item(row))
    }

    /// A key for a new provider request that no pending one uses: a string ID equal to a
    /// pending number's text gets a suffix rather than answering the other request.
    private func requestKey(_ raw: AgentProviderRequestID) -> String {
        if let existing = requestKeys[raw] { return existing }
        let key = raw.text
        guard approvals[key] != nil || questions[key] != nil || requestKeys.values.contains(key) else { return key }
        return key + (raw.isNumber ? "#number" : "#string")
    }

    private func refuseCodex(_ wireID: Any, method: String, reason: String) throws {
        try write(["id": wireID, "error": ["code": -32601, "message": "Tab does not support this request: \(reason)"]])
        onEvent(.item(AgentChatItem(kind: .notice, text: "Unsupported Codex request (\(method)): \(reason)")))
    }

    func interrupt() async throws {
        try await perform {
            // Codex's agents and background terminals run on after `turn/interrupt`; Stop ends them.
            if self.provider == .codex { self.stopCodexBackgroundWork() }
            guard self.busy else { return }
            self.interruptRequested = true
            if self.provider == .claude {
                if !self.unconsumedClaudeInputs.isEmpty {
                    // A CLI that can withdraw follow-ups it hasn't taken stops without a restart,
                    // keeping its background agents.
                    guard self.claude.capabilities.contains("interrupt_cancel_queued_v1") else { return self.restartToStop() }
                    try self.request("interrupt", params: ["cancel_queued": true]) { result in
                        self.withdrawFollowUps(after: result)
                    }
                    return
                }
                try self.request("interrupt", params: [:], completion: self.interruptAcknowledged)
            } else if self.capacityRetryPending {
                // Waiting to continue an overloaded turn: nothing runs in Codex to stop.
                self.capacityRetryPending = false
                self.onEvent(.activity(nil))
                self.settleCodexSteers(delivered: false)
                self.completeTurn()
            } else if let threadID = self.threadID, let turnID = self.turnID {
                try self.request("turn/interrupt", params: ["threadId": threadID, "turnId": turnID],
                                 completion: self.interruptAcknowledged)
            } else { self.close() }
        }
    }

    /// A refused or unanswered stop isn't a failure: the turn may have just finished, and one
    /// that keeps running is stopped by its session after a bounded wait.
    private func interruptAcknowledged(_ result: Result<[String: Any], Error>) {
        if case .failure(let error) = result {
            ServerLog.error("\(provider.name) did not acknowledge an interrupt: \(error.localizedDescription)")
        }
    }

    /// Stops one task Claude runs in the background, such as an agent or a shell, with its
    /// `stop_task` control request; the conversation and its other work carry on. Claude
    /// reports the task's end as it does any other.
    func stopTask(_ id: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    guard !self.closed, !self.failed, self.ready else { throw AgentRuntimeError("The agent isn't running.") }
                    guard self.provider == .claude else {
                        throw ServiceError(.unsupported, "\(self.provider.name) can't stop one background task. Stop the response instead.")
                    }
                    try self.request("stop_task", params: ["task_id": id]) { result in
                        continuation.resume(with: result.map { _ in () })
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    func stop() {
        queue.async { self.close() }
    }

    var runsOtherProcesses: Bool {
        // A Claude monitor, scheduled wakeup or `/loop` cron would end with the process.
        if queue.sync(execute: { provider == .claude && process?.isRunning == true && claude.holds.holds() }) { return true }
        let leader: Int32? = queue.sync { process.flatMap { $0.isRunning ? $0.processIdentifier : nil } }
        return leader.map(AgentProcessGroup.hasOtherMembers(leader:)) ?? false
    }

    func stopAndWait(timeout: TimeInterval) {
        let running = queue.sync { () -> AgentProcess? in
            let current = self.process
            self.close()
            return current
        }
        running?.stopAndWait(timeout: timeout)
    }

    private func close() {
        guard !closed else { return }
        var unsubscribed = false
        if provider == .codex, ready, !failed, let threadID, let process {
            // Unloads the thread before Codex stops, so its writer lock is released for the
            // other Codex clients at once, then stops it a moment later.
            // Agents and background terminals don't stop with the thread's turn: a rewind or a
            // closed conversation ends them first.
            for (method, params) in codexStopRequests(threadID: threadID) {
                sequence += 1
                try? process.write(["id": sequence, "method": method, "params": params])
            }
            sequence += 1
            if (try? process.write(["id": sequence, "method": "thread/unsubscribe", "params": ["threadId": threadID]])) != nil {
                unsubscribed = true
                queue.asyncAfter(deadline: .now() + 0.3) { process.stop() }
            }
        }
        closed = true
        stopOutputTails()
        if !unsubscribed { process?.stop() }
        resolvePending(AgentRuntimeError("Agent stopped."))
        resolveDeferredSends(AgentRuntimeError("Agent stopped."))
        finishApprovals()
        onEvent(.status(.closed))
    }

    func prepare(_ launch: AgentLaunch) {
        queue.sync { self.launch = launch }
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

    private func request(_ method: String, params: [String: Any], completion: @escaping (Result<[String: Any], Error>) -> Void) throws {
        sequence += 1
        let id = String(sequence)
        if provider == .claude {
            var request = params
            request["subtype"] = method
            try write(["type": "control_request", "request_id": id, "request": request])
        } else { try write(["id": sequence, "method": method, "params": params]) }
        pending[id] = completion
        queue.asyncAfter(deadline: .now() + requestTimeout) { [weak self] in
            guard let self, let completion = self.pending.removeValue(forKey: id) else { return }
            completion(.failure(AgentRuntimeError("\(self.provider.name) timed out responding to \(method). Check CLI authentication and updates; on macOS, also check whether system security is blocking the executable.")))
        }
    }

    private func receive(_ line: Data) {
        guard !closed, !failed else { return }
        var data = line
        if (try? JSONSerialization.jsonObject(with: data)) == nil {
            // Text a CLI damaged, such as half an emoji, is repaired rather than ending the
            // session; a line that isn't a message at all, such as a debugger's notice, is skipped.
            if let repaired = AgentProviderJSON.repaired(data), (try? JSONSerialization.jsonObject(with: repaired)) != nil {
                data = repaired
            } else if AgentProviderJSON.isStray(data) {
                ServerLog.info("agent stray output skipped: \(provider.rawValue): \(data.count) bytes")
                return
            }
        }
        do {
            guard let message = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw AgentRuntimeError("Expected a JSON object from agent.")
            }
            let source = AgentProviderJSON(data: data)
            if provider == .claude { try receiveClaude(message, source: source) } else { try receiveCodex(message, source: source) }
        } catch { fail("Invalid \(provider.name) protocol: \(error.localizedDescription)") }
    }

    private func receiveClaude(_ message: [String: Any], source: AgentProviderJSON) throws {
        lastFrame = Date()
        let type = message["type"] as? String
        if type == "control_response", let response = message["response"] as? [String: Any],
           let id = response["request_id"] as? String, let completion = pending.removeValue(forKey: id) {
            if response["subtype"] as? String == "error" {
                completion(.failure(AgentRuntimeError(response["error"] as? String ?? "Claude control request failed.")))
            } else { completion(.success(response["response"] as? [String: Any] ?? [:])) }
            return
        }
        if type == "control_request", let id = message["request_id"] as? String,
           let request = message["request"] as? [String: Any] {
            if request["subtype"] as? String == "elicitation" { return try presentClaudeElicitation(id: id, request: request) }
            if request["subtype"] as? String == "request_user_dialog" { return try answerClaudeDialog(id: id, request: request) }
            guard request["subtype"] as? String == "can_use_tool" else {
                try write(["type": "control_response", "response": ["subtype": "error", "request_id": id,
                            "error": "Tab supports tool approvals only; this interactive request is unsupported."]])
                onEvent(.item(AgentChatItem(kind: .notice, text: "Unsupported Claude interaction: \(request["subtype"] as? String ?? "unknown")")))
                return
            }
            if request["tool_name"] as? String == "AskUserQuestion" {
                let input = request["input"] as? [String: Any] ?? [:]
                try presentQuestions(id: id, form: AgentQuestionParser.parse(input, claude: true), wire: request,
                                     approval: AgentApprovalRequest(kind: "question", decisions: [], origin: claudeOrigin(id, request: request)))
                return
            }
            if request["tool_name"] as? String == "ExitPlanMode" {
                // Capture actual supplied proposal content without changing this
                // native provider's existing approval/permission behavior.
                claude.capturePlan(nativeID: request["tool_use_id"] as? String ?? id, name: "ExitPlanMode", input: request["input"])
            }
            approvals[id] = request
            let presentation = AgentProviderRequests.claude(request, origin: claudeOrigin(id, request: request))
            presented[id] = presentation
            if automaticallyAllows(request) {
                try resolveApproval(id, allow: true, automatic: true)
                return
            }
            let row = AgentChatItem(id: id, kind: .approval, text: request["tool_name"] as? String ?? "Tool approval",
                                    detail: agentRuntimeJSON(request["input"]), isComplete: false,
                                    workContext: .init(requestKind: agentClaudeApprovalKind(request["tool_name"] as? String ?? "")),
                                    approval: presentation.request, grant: Self.proposedGrant(request))
            pendingRows[id] = row
            onEvent(.item(row))
            onEvent(.status(.waiting))
            return
        }
        if type == "control_cancel_request", let id = message["request_id"] as? String {
            if questions.removeValue(forKey: id) != nil || approvals.removeValue(forKey: id) != nil {
                if expiredRequests.count >= 512 { expiredRequests.removeAll() }
                expiredRequests[id] = "Claude cancelled this request; nothing was sent."
                settle(id, text: "Cancelled", outcome: .init(title: "Cancelled by Claude", source: .provider))
                onEvent(.status(approvals.isEmpty && questions.isEmpty ? .working : .waiting))
            }
            return
        }
        // A control request such as `set_model` is answered with a replayed local-command
        // frame. It belongs to no turn, so an idle session takes no message from it.
        if !busy, Self.isClaudeLocalCommandEcho(message) { return }
        // A task's lifecycle-only result ends no turn: the real one follows it.
        if busy, Self.isClaudeEmptyTaskNotification(message) { return }
        observeClaudeChildren(message)
        if type == "user", message["isReplay"] as? Bool == true, let input = message["uuid"] as? String {
            unconsumedClaudeInputs.remove(input.lowercased())
        }
        let subtype = message["subtype"] as? String
        if type == "system", subtype == "init" {
            claudeSessionStarted = true
            if let title = pendingClaudeTitle {
                pendingClaudeTitle = nil
                try? request("rename_session", params: ["title": title, "source": "host"]) { _ in }
            }
        }
        if type == "assistant" || type == "user", message["parent_tool_use_id"] == nil || message["parent_tool_use_id"] is NSNull,
           let uuid = message["uuid"] as? String { recordEmitted(uuid) }
        if type == "system", subtype == "session_state_changed" {
            sessionStateSerial += 1
            if message["state"] as? String == "idle", busy { endTurnIfResultMissing(serial: turnSerial, state: sessionStateSerial) }
        }
        if type == "stream_event" || type == "assistant" { awaitingFollowUps = false }
        if type == "system", subtype == "api_retry" {
            retryAttempts = max(1, (message["attempt"] as? NSNumber)?.intValue ?? retryAttempts + 1)
            onEvent(.activity(Self.claudeRetryActivity(message, attempt: retryAttempts)))
        } else if retryAttempts > 0, type == "stream_event" || type == "assistant" {
            // The request got through.
            retryAttempts = 0
            onEvent(.activity(nil))
        }
        // Output with no turn running is a turn Claude began itself, such as its answer
        // to a background agent that finished. It gets a turn, so it can be watched and stopped.
        // Only a new message begins one: the frames a stopped turn still flushes after its
        // result, such as `message_stop`, or more of a message it was writing, belong to it.
        let messageID = Self.claudeMessageID(message)
        if busy, let messageID, turnMessages.count < 1024 { turnMessages.insert(messageID) }
        if !busy, ready, type == "assistant" || (message["event"] as? [String: Any])?["type"] as? String == "message_start",
           messageID.map({ !turnMessages.contains($0) }) ?? true,
           message["parent_tool_use_id"] == nil || message["parent_tool_use_id"] is NSNull {
            turnMessages = messageID.map { [$0] } ?? []
            busy = true
            turnSerial += 1
            providerInitiatedTurn = true
            interruptRequested = false
            claude.beginTurn()
            claude.providerTurnStarted()
            let reason = claude.lastFinishedBackground.map { "Background agent “\($0.description)” finished" }
                ?? "Claude continued on its own"
            onEvent(.providerTurn(reason: reason))
            onEvent(.status(.working))
        }
        claude.interrupted = interruptRequested
        if type == "rate_limit_event", let info = message["rate_limit_info"] as? [String: Any] {
            let update = ClaudeRateLimitUpdate(info)
            if busy, update.blocks { turnRateLimited = true }
            onEvent(.activity(Self.rateLimitActivity(info)))
            onEvent(.claudeRateLimit(update))
        }
        // The CLI throttles unchanged `rate_limit_event`s but repeats the limit on each
        // message it blocks.
        if type == "assistant", message["error"] as? String == "rate_limit",
           let info = (message["api_error_params"] as? [String: Any])?["rate_limit_info"] as? [String: Any] {
            let update = ClaudeRateLimitUpdate(info)
            if update.blocks {
                if busy { turnRateLimited = true }
                onEvent(.activity(AgentChatActivity(kind: .rateLimited, resumesAt: update.resetsAt, message: "Usage limit reached")))
                onEvent(.claudeRateLimit(update))
            }
        }
        if type == "system", subtype == "ui_panes", busy, paneFocusFailedTurn != turnSerial,
           let pane = Self.claudeFocusRequestedPane(message) {
            // A Claude Code mod holds its tool call until someone acts in its terminal pane,
            // which Tab can't show; the turn stops rather than waiting for ever.
            paneFocusFailedTurn = turnSerial
            onEvent(.turnFailed(AgentTurnFailure(kind: .unknown,
                message: "Claude Code is waiting for input in its “\(pane)” terminal pane, which Tab can't show.",
                detail: "Turn off the Claude Code mod that opens this pane, or use it in Claude Code's own terminal.",
                recovery: nil, code: "ui_panes")))
            interruptRequested = true
            claude.interrupted = true
            try request("interrupt", params: [:], completion: interruptAcknowledged)
        }
        claude.receive(message, source: source)
        if type == "result" {
            guard busy else { return }
            let limited = turnRateLimited
            turnRateLimited = false
            if let resets = Self.claudeResultCooldown(message) {
                onEvent(.activity(AgentChatActivity(kind: .rateLimited, resumesAt: resets, message: "Usage limit reached")))
            }
            if AgentFailureClassifier.claudeResultFailed(message), !interruptRequested {
                let failure = AgentFailureClassifier.claudeResult(message, provider: provider.name, resuming: resumingClaudeSession,
                                                                  rateLimited: limited)
                // A resumed session Claude no longer has can't carry this conversation on;
                // its runtime ends, and the conversation continues in a new session.
                if failure.kind == .sessionNotFound { return fail(failure) }
                // The turn failed; Claude, its session and its background agents carry on.
                onEvent(.turnFailed(failure))
            }
            completeTurn()
        }
    }

    /// The running turn met a usage limit, from a `rate_limit_event` or a blocked message.
    private var turnRateLimited = false
    /// The turn a Claude mod's terminal pane asked for focus in, which already failed it.
    private var paneFocusFailedTurn: Int?

    /// Whether `message` is Claude's replayed answer to a local command, such as `set_model`.
    static func isClaudeLocalCommandEcho(_ message: [String: Any]) -> Bool {
        guard message["type"] as? String == "user", message["isReplay"] as? Bool == true else { return false }
        return ((message["message"] as? [String: Any])?["content"] as? String)?.hasPrefix("<local-command-stdout>") == true
    }

    /// Whether `message` is the empty result of a task's lifecycle, which can come before a
    /// turn's real one: no turns taken, nothing said, nothing failed.
    static func isClaudeEmptyTaskNotification(_ message: [String: Any]) -> Bool {
        guard message["type"] as? String == "result",
              (message["origin"] as? [String: Any])?["kind"] as? String == "task-notification",
              message["subtype"] as? String == "success", message["is_error"] as? Bool != true,
              (message["num_turns"] as? NSNumber)?.intValue == 0,
              (message["result"] as? String ?? "").isEmpty else { return false }
        return !AgentFailureClassifier.claudeResultFailed(message)
    }

    /// The pane a Claude Code mod asks to focus in its `system/ui_panes`, by its plugin's name
    /// when it gives one; nil when no pane asks, as passive panes never do.
    static func claudeFocusRequestedPane(_ message: [String: Any]) -> String? {
        guard message["type"] as? String == "system", message["subtype"] as? String == "ui_panes",
              let id = (message["focus_requested_id"] as? String)?.trimmingCharacters(in: .whitespaces), !id.isEmpty else { return nil }
        let pane = (message["panes"] as? [[String: Any]])?.prefix(64).first { $0["id"] as? String == id }
        let name = (pane?["plugin"] as? String)?.trimmingCharacters(in: .whitespaces)
        return String((name.flatMap { $0.isEmpty ? nil : $0 } ?? id).prefix(128))
    }

    /// When a gateway that refused a Claude request for a limit lets it through again.
    static func claudeResultCooldown(_ message: [String: Any], now: Date = Date()) -> Date? {
        guard AgentFailureClassifier.claudeResultFailed(message) else { return nil }
        let text = ([message["result"] as? String] + AgentFailureClassifier.claudeErrors(message).map { Optional($0) })
            .compactMap { $0 }.joined(separator: "\n")
        return AgentFailureClassifier.claudeGatewayCooldown(text, now: now)
    }

    /// Whether this Claude process said its session started (`system/init`).
    private var claudeSessionStarted = false
    /// A Claude process started to resume a session, which hasn't started it yet: only then
    /// does its word that the session is missing mean the session is gone.
    private var resumingClaudeSession: Bool { provider == .claude && resumeSession != nil && !claudeSessionStarted }

    /// A provider process that exited by itself: what its stderr says, else that it stopped.
    /// `resuming` is a Claude process that was resuming a session it hadn't started.
    static func exitFailure(provider name: String, code: Int32, stderr: String, resuming: Bool = false) -> AgentTurnFailure {
        if resuming, AgentFailureClassifier.claudeResumeFoundNothing(stderr) {
            return AgentFailureClassifier.failure(.sessionNotFound, provider: name, detail: AgentFailureClassifier.diagnostic(stderr),
                                                  code: "exit \(code)")
        }
        let kind = AgentFailureClassifier.kind(of: stderr)
        guard kind == .unknown || kind == .cancelled else {
            return AgentFailureClassifier.failure(kind, provider: name, detail: AgentFailureClassifier.diagnostic(stderr), code: "exit \(code)")
        }
        if AgentFailureClassifier.deniedByMacOSPrivacy(stderr) {
            return AgentTurnFailure(kind: .processCrashed, message: "\(name) stopped (exit code \(code)). "
                                        + AgentFailureClassifier.processExitGuidance(stderr),
                                    detail: AgentFailureClassifier.diagnostic(stderr), recovery: .retry, code: "exit \(code)")
        }
        return AgentTurnFailure(kind: .processCrashed, message: "\(name) stopped unexpectedly (exit code \(code)).",
                                detail: AgentFailureClassifier.diagnostic(stderr)
                                    ?? "It wrote nothing to stderr. Check that it is installed, signed in and up to date in Settings › Agents.",
                                recovery: .retry, code: "exit \(code)")
    }

    /// Claude's `api_retry`: which attempt, of how many, when the next one goes, and why.
    /// The Claude message a frame belongs to, when it names one.
    static func claudeMessageID(_ message: [String: Any]) -> String? {
        let event = message["event"] as? [String: Any]
        let owner = message["message"] as? [String: Any] ?? event?["message"] as? [String: Any]
        return owner?["id"] as? String
    }

    static func claudeRetryActivity(_ message: [String: Any], attempt: Int) -> AgentChatActivity {
        let status = (message["error_status"] as? NSNumber)?.intValue
        let delay = (message["retry_delay_ms"] as? NSNumber).map { max(0, $0.doubleValue) / 1000 }
        let reason: String
        switch (status, message["error"] as? String) {
        case (529?, _), (_, "overloaded"?): reason = "Overloaded"
        case (429?, _), (_, "rate_limit"?): reason = "Rate limited"
        case (let code?, _) where code >= 500: reason = "Server error"
        case (_, "authentication_failed"?): reason = "Authentication failed"
        case (_, let error?) where !error.isEmpty && error.utf8.count <= 64:
            reason = error.replacingOccurrences(of: "_", with: " ").prefix(1).uppercased() + error.replacingOccurrences(of: "_", with: " ").dropFirst()
        default: reason = "Request failed"
        }
        let maxAttempts = (message["max_retries"] as? NSNumber)?.intValue
        return AgentChatActivity(kind: .retrying, attempt: attempt, resumesAt: delay.map { Date().addingTimeInterval($0) },
                                 message: status.map { "\(reason) (\($0))" } ?? reason,
                                 maxAttempts: maxAttempts.flatMap { $0 > 0 ? $0 : nil })
    }

    private func receiveCodex(_ message: [String: Any], source: AgentProviderJSON) throws {
        let method = message["method"] as? String
        let params = message["params"] as? [String: Any] ?? [:]
        if method == nil, let wireID = message["id"], let completion = pending.removeValue(forKey: agentRuntimeID(wireID)) {
            if let error = message["error"] as? [String: Any] {
                completion(.failure(CodexRequestError(code: (error["code"] as? NSNumber)?.intValue,
                                                      message: error["message"] as? String ?? "Codex request failed.")))
            } else { completion(.success(message["result"] as? [String: Any] ?? [:])) }
            return
        }
        if let method, let wireID = message["id"] {
            let raw = AgentProviderRequestID(wireID)
            let id = requestKey(raw)
            let origin = codexOrigin(raw, params: params)
            if method == "item/tool/requestUserInput" || method == "tool/requestUserInput" {
                var wire = params
                wire["wireID"] = wireID
                try presentQuestions(id: id, form: AgentQuestionParser.parse(params, claude: false), wire: wire,
                                     approval: AgentApprovalRequest(kind: "question", decisions: [], origin: origin))
                requestKeys[raw] = id
                return
            }
            if method == "item/commandExecution/requestApproval" || method == "item/fileChange/requestApproval"
                || method == "item/permissions/requestApproval" {
                var params = params
                if method == "item/fileChange/requestApproval", params["changes"] == nil,
                   let item = params["itemId"] as? String, let changes = codexFileChanges[item] {
                    // A newer Codex leaves the files off the request; its item named them.
                    params["changes"] = changes
                }
                var presentation: AgentProviderRequests.Presented
                do {
                    presentation = method == "item/permissions/requestApproval"
                        ? try AgentProviderRequests.codexPermissions(params, origin: origin)
                        : AgentProviderRequests.codexCommandOrFile(method, params: params, origin: origin)
                } catch {
                    try refuseCodex(wireID, method: method, reason: error.localizedDescription)
                    return
                }
                let held = Self.holdStandingDecisions(&presentation, method: method, params: params, directory: directory)
                // Every card can refuse the request: offered no refusal, a Decline of Tab's own
                // answers it with an error, as a request Tab can't show is refused.
                if !presentation.request.decisions.isEmpty,
                   !presentation.request.decisions.contains(where: { $0.kind == .decline || $0.kind == .cancel }),
                   presentation.offered[Self.ownDecline] == nil {
                    presentation.request.decisions.append(.init(id: Self.ownDecline, kind: .decline, title: "Decline",
                                                                consequence: "Refuses it; Codex carries on without it."))
                    presentation.offered[Self.ownDecline] = NSNull()
                }
                guard !presentation.request.decisions.isEmpty else {
                    try refuseCodex(wireID, method: method, reason: "Codex offered no decision Tab can send.")
                    return
                }
                var approval = params
                approval["wireID"] = wireID
                approval["method"] = method
                // As JSON, like the rest of the request it is kept with.
                if let held, let rule = held.rule { approval["heldGrant"] = ["rule": rule, "exact": held.exact == true] }
                approvals[id] = approval
                presented[id] = presentation
                requestKeys[raw] = id
                if automaticallyAllows(approval), presentation.request.first(.allowOnce) != nil {
                    try resolveApproval(id, allow: true, automatic: true)
                    return
                }
                let kind = method == "item/fileChange/requestApproval" ? "file-change" : method == "item/permissions/requestApproval" ? "permissions" : "command"
                let title = params["command"] as? String ?? params["reason"] as? String
                    ?? (kind == "permissions" ? "Grant extra permissions" : "Approve file changes")
                let row = AgentChatItem(id: id, kind: .approval, text: title,
                                        detail: agentRuntimeJSON(params), isComplete: false,
                                        workContext: .init(providerTurnID: params["turnId"] as? String, requestKind: kind),
                                        approval: presentation.request, grant: held)
                pendingRows[id] = row
                onEvent(.item(row))
                onEvent(.status(.waiting))
            } else if method == "mcpServer/elicitation/request" {
                let presentation: AgentProviderRequests.Presented
                do { presentation = try AgentProviderRequests.codexElicitation(params, origin: origin) } catch {
                    try refuseCodex(wireID, method: method, reason: error.localizedDescription)
                    return
                }
                var wire = params
                wire["wireID"] = wireID
                wire["method"] = method
                presented[id] = presentation
                requestKeys[raw] = id
                if let form = presentation.form {
                    try presentQuestions(id: id, form: form, wire: wire, approval: presentation.request,
                                         title: presentation.request.summary ?? "Questions for you")
                } else {
                    approvals[id] = wire
                    let row = AgentChatItem(id: id, kind: .approval, text: presentation.request.summary ?? "Respond to an MCP server",
                                            isComplete: false, workContext: .init(providerTurnID: params["turnId"] as? String, requestKind: "elicitation"),
                                            approval: presentation.request)
                    pendingRows[id] = row
                    onEvent(.item(row))
                    onEvent(.status(.waiting))
                }
            } else {
                try write(["id": wireID, "error": ["code": -32601, "message": "Tab does not support this interaction: \(method)"]])
                onEvent(.item(AgentChatItem(kind: .notice, text: "Unsupported Codex interaction: \(method)")))
            }
            return
        }
        if method == "serverRequest/resolved", let requestID = params["requestId"] {
            let id = requestKeys[AgentProviderRequestID(requestID)] ?? agentRuntimeID(requestID)
            if questions.removeValue(forKey: id) != nil || approvals.removeValue(forKey: id) != nil {
                if expiredRequests.count >= 512 { expiredRequests.removeAll() }
                expiredRequests[id] = "This request was already settled elsewhere; nothing was sent."
                settle(id, text: "Request resolved or cancelled by the provider",
                       outcome: .init(title: "Resolved elsewhere", source: .provider))
                onEvent(.status(approvals.isEmpty && questions.isEmpty ? (busy ? .working : .idle) : .waiting))
            }
        }
        observeCodexChildren(method: method, params: params)
        if observeCodexServers(method: method, params: params) { return }
        if method == "item/started" || method == "item/completed", let item = params["item"] as? [String: Any] {
            let thread = params["threadId"] as? String ?? threadID
            codexAgents.observe(item: item, thread: thread)
            observeCodexTerminal(item, thread: thread, completed: method == "item/completed")
        }
        // Agents Codex starts run in threads of their own: their notifications fill their own
        // steps, and never end or fill this conversation's turn.
        if message["id"] == nil, let thread = params["threadId"] as? String, let threadID, thread != threadID {
            codexAgents.receive(message, source: source)
            return
        }
        if method == "thread/tokenUsage/updated", params["threadId"] as? String != threadID { return }
        if method == "item/started" || method == "item/completed", let item = params["item"] as? [String: Any] {
            observeCodexItem(item)
        }
        if method == "turn/completed", let ended = (params["turn"] as? [String: Any])?["id"] as? String,
           endedCodexTurns.remove(ended) != nil {
            // A turn Tab already ended, as after its retries ran out of time: its late end
            // isn't the next turn's.
            return
        }
        if method == "turn/completed", let ended = (params["turn"] as? [String: Any])?["id"] as? String,
           let turnID, ended != turnID, busy {
            return
        }
        codex.receive(message, source: source)
        if method == "turn/started", let turn = params["turn"] as? [String: Any] { turnID = turn["id"] as? String }
        if method == "item/completed", (params["item"] as? [String: Any])?["type"] as? String == "contextCompaction" { codexCompacted = true }
        if method == "thread/settings/updated", let tier = CodexServiceTier.updated(params) { appliedServiceTier = tier }
        if method == "turn/completed" {
            if !codex.backgroundCommands.isEmpty { reconcileCodexTerminals() }
            restoreCodexContextIfCompacted()
        }
        if method == "thread/name/updated", params["threadId"] as? String == threadID {
            let name = (params["threadName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            onEvent(.sessionTitle(name.flatMap { $0.isEmpty ? nil : String($0.prefix(256)) }))
        }
        if method == "turn/completed" {
            let turn = params["turn"] as? [String: Any] ?? [:]
            if turn["status"] as? String == "failed", !interruptRequested {
                let error = turn["error"] as? [String: Any]
                if continueOverloadedTurn(error) { return }
                reportCodexLimit(error)
                // The turn failed; Codex and its thread carry on for the next message.
                onEvent(.turnFailed(AgentFailureClassifier.codexError(error)))
            } else if capacityRetryPending { return }
            // Where a fork or rewind from the next message continues this thread.
            if let ended = turn["id"] as? String, !ended.isEmpty, ended.utf8.count <= 1024 { onEvent(.providerMessage(ended)) }
            settleCodexSteers(delivered: turn["status"] as? String == "completed")
            completeTurn()
        }
        if method == "error", params["willRetry"] as? Bool == true {
            retryAttempts += 1
            let error = params["error"] as? [String: Any]
            onEvent(.activity(AgentChatActivity(kind: .retrying, attempt: retryAttempts,
                message: (error?["message"] as? String).flatMap(agentSubagentText))))
            enforceRetryBudget(error)
        } else if method != nil, method != "error", retryAttempts > 0 {
            // The provider got through.
            retryAttempts = 0
            retryStartedAt = nil
            onEvent(.activity(nil))
        }
        if method == "error", params["willRetry"] as? Bool != true, !interruptRequested {
            let error = params["error"] as? [String: Any]
            let failure = AgentFailureClassifier.codexError(error)
            if busy {
                if continueOverloadedTurn(error) { return }
                reportCodexLimit(error)
                // Codex gave up on the turn; it and its thread carry on for the next message.
                onEvent(.turnFailed(failure))
                if let turnID { endedCodexTurns.insert(turnID) }
                settleCodexSteers()
                completeTurn()
            } else {
                onEvent(.item(AgentChatItem(kind: .notice, text: failure.message, detail: failure.detail,
                                            workContext: .init(itemType: "error", sourceStatus: "failed"), failure: failure)))
            }
        }
    }

    /// Stops Claude by restarting it, which cancels the follow-ups it hasn't taken and the
    /// agents it runs in the background: for a CLI that can't withdraw follow-ups.
    private func restartToStop() {
        resumeSession = claude.sessionID ?? resumeSession
        processGeneration = UUID()
        process?.stop()
        process = nil
        let stopped = claude.endProcess()
        if stopped > 0 {
            onEvent(.item(AgentChatItem(kind: .notice, text: Self.stoppedAgents(stopped, because: "Claude was restarted to stop the response"))))
        }
        ready = false
        let count = unconsumedClaudeInputs.count
        unconsumedClaudeInputs.removeAll()
        onEvent(.item(AgentChatItem(kind: .notice, text: "Stopped Claude and cancelled \(count) unconsumed follow-up(s). Delivered prompts remain in the transcript; review them before retrying.")))
        resolvePending(AgentRuntimeError("Interrupted"))
        completeTurn()
    }

    /// Settles the follow-ups an `interrupt` with `cancel_queued` withdrew, as its receipt
    /// lists them; any it says are still queued are withdrawn one by one with
    /// `cancel_async_message`. A CLI that answers without a receipt is restarted instead.
    private func withdrawFollowUps(after result: Result<[String: Any], Error>) {
        guard !closed, !failed else { return }
        guard case .success(let receipt) = result, let queued = receipt["still_queued"] as? [Any] else {
            if case .failure(let error) = result { ServerLog.error("Claude did not withdraw follow-ups: \(error.localizedDescription)") }
            if busy, !unconsumedClaudeInputs.isEmpty { restartToStop() }
            return
        }
        var withdrawn = 0
        for id in (receipt["cancelled"] as? [Any] ?? []).compactMap({ $0 as? String }) {
            if unconsumedClaudeInputs.remove(id.lowercased()) != nil { withdrawn += 1 }
        }
        let remaining = queued.compactMap { $0 as? String }.filter { unconsumedClaudeInputs.contains($0.lowercased()) }
        var waiting = remaining.count
        let settle = {
            if withdrawn > 0 {
                self.onEvent(.item(AgentChatItem(kind: .notice, text: withdrawn == 1 ? "Cancelled 1 follow-up that hadn't reached Claude."
                    : "Cancelled \(withdrawn) follow-ups that hadn't reached Claude.")))
            }
            // The turn already ended and waited only for them.
            if self.awaitingFollowUps, self.busy, self.unconsumedClaudeInputs.isEmpty { self.completeTurn() }
        }
        guard waiting > 0 else { return settle() }
        for id in remaining {
            do {
                try request("cancel_async_message", params: ["message_uuid": id]) { result in
                    if case .success(let answer) = result, answer["cancelled"] as? Bool != false,
                       self.unconsumedClaudeInputs.remove(id.lowercased()) != nil { withdrawn += 1 }
                    waiting -= 1
                    if waiting == 0 { settle() }
                }
            } catch {
                waiting -= 1
                if waiting == 0 { settle() }
            }
        }
    }

    /// Claude reported itself idle. Its result comes first, so a turn still running a moment
    /// later lost it, or waits on follow-ups Claude won't answer: the turn ends, rather than
    /// working until the user stops it.
    private func endTurnIfResultMissing(serial: Int, state: Int) {
        queue.asyncAfter(deadline: .now() + idleTurnGrace) { [weak self] in
            guard let self, !self.closed, !self.failed, self.busy, self.turnSerial == serial,
                  self.sessionStateSerial == state else { return }
            ServerLog.info("claude turn ended idle: followups=\(self.unconsumedClaudeInputs.count)")
            self.endTurnWithoutResult()
        }
    }

    /// Ends a Claude turn whose result never came, or whose follow-ups were never answered.
    private func endTurnWithoutResult() {
        if !unconsumedClaudeInputs.isEmpty {
            let count = unconsumedClaudeInputs.count
            unconsumedClaudeInputs.removeAll()
            onEvent(.item(AgentChatItem(kind: .notice, text: count == 1
                ? "Claude finished without answering a follow-up. Send it again if it still matters."
                : "Claude finished without answering \(count) follow-ups. Send them again if they still matter.")))
        }
        if !awaitingFollowUps { claude.receive(["type": "result", "subtype": "success", "is_error": false], source: nil) }
        completeTurn()
    }

    /// Claude's result came with follow-ups still unechoed. It usually answers them in a turn
    /// of their own; when it says nothing more, a turn waiting only for them and gone
    /// silent for `followUpQuiet` ends.
    private func watchFollowUps(serial: Int) {
        queue.asyncAfter(deadline: .now() + followUpQuiet) { [weak self] in
            guard let self, !self.closed, !self.failed, self.busy, self.awaitingFollowUps,
                  self.turnSerial == serial, !self.unconsumedClaudeInputs.isEmpty else { return }
            guard Date().timeIntervalSince(self.lastFrame) >= self.followUpQuiet else { return self.watchFollowUps(serial: serial) }
            self.endTurnWithoutResult()
        }
    }

    private func completeTurn() {
        turnSerial += 1
        if provider == .claude, !unconsumedClaudeInputs.isEmpty {
            // Claude answers the remaining follow-ups in a turn of their own.
            claude.beginTurn()
            finishApprovals()
            awaitingFollowUps = true
            watchFollowUps(serial: turnSerial)
            onEvent(.status(.working))
            return
        }
        awaitingFollowUps = false
        capacityRetries = 0
        capacityRetryPending = false
        retryStartedAt = nil
        if endedCodexTurns.count > 16 { endedCodexTurns.removeAll() }
        let deferred = deferredSends
        deferredSends.removeAll()
        providerInitiatedTurn = false
        busy = false
        interruptRequested = false
        turnID = nil
        finishApprovals()
        // A send that waited for this turn starts now, so its own turn follows without
        // an idle moment in which the queue could deliver something else.
        if let next = deferred.first {
            next(nil)
            for send in deferred.dropFirst() { send(nil) }
            return
        }
        onEvent(.status(.idle))
    }

    private func resolveDeferredSends(_ error: Error) {
        let deferred = deferredSends
        deferredSends.removeAll()
        providerInitiatedTurn = false
        for send in deferred { send(error) }
    }

    /// Claude's `rate_limit_event`: a warning near the limit, a stop at it, else nothing.
    static func rateLimitActivity(_ info: [String: Any]) -> AgentChatActivity? {
        let resets = (info["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        switch info["status"] as? String {
        case "allowed_warning":
            let used = (info["utilization"] as? NSNumber).map { "\(Int(($0.doubleValue * 100).rounded()))% of the usage limit used" }
            return AgentChatActivity(kind: .rateLimitWarning, resumesAt: resets, message: used)
        case "rejected":
            // Extra usage carries the account past the limit, so nothing is blocked.
            if ClaudeRateLimitUpdate(info).usingOverage {
                return AgentChatActivity(kind: .rateLimitWarning, resumesAt: resets, message: "Usage limit reached; using extra usage")
            }
            return AgentChatActivity(kind: .rateLimited, resumesAt: resets, message: "Usage limit reached")
        default: return nil
        }
    }

    /// A transcript note for agents that stopped with their provider process.
    static func stoppedAgents(_ count: Int, because reason: String) -> String {
        (count == 1 ? "Stopped 1 running agent" : "Stopped \(count) running agents") + " because " + reason + "."
    }

    private func finishApprovals() {
        for id in questions.keys.sorted() {
            settle(id, text: "Question cancelled — response ended", outcome: .init(title: "The response ended", source: .expired))
        }
        questions.removeAll()
        for id in approvals.keys.sorted() {
            settle(id, text: "No longer pending", outcome: .init(title: "The response ended", source: .expired))
        }
        approvals.removeAll()
        presented.removeAll()
        pendingRows.removeAll()
        requestKeys.removeAll()
    }

    private func resolvePending(_ error: Error) {
        let completions = Array(pending.values)
        pending.removeAll()
        for completion in completions { completion(.failure(error)) }
        let signIns = Array(codexMcpSignIns.values)
        codexMcpSignIns.removeAll()
        for signIn in signIns { signIn.resume(throwing: error) }
    }

    /// Ends the runtime for a failure it can't carry on after, such as its process exiting,
    /// a broken protocol or a handshake refused. A failed turn is `.turnFailed` instead.
    private func fail(_ failure: AgentTurnFailure) {
        guard !failed, !closed else { return }
        failed = true
        busy = false
        let error = AgentFailureError(failure: failure)
        resolveDeferredSends(error)
        stopOutputTails()
        process?.stop()
        finishApprovals()
        onEvent(.runtimeFailed(failure))
        onEvent(.status(.failed))
        resolvePending(error)
    }

    private func fail(_ message: String) {
        fail(AgentFailureClassifier.classify(message, provider: provider.name))
    }

    private func fail(_ error: Error) {
        if let typed = error as? AgentFailureError { return fail(typed.failure) }
        fail(error.localizedDescription)
    }

    deinit { process?.stop() }
}

internal func agentRuntimeID(_ value: Any) -> String { (value as? String) ?? String(describing: value) }

internal func agentRuntimeJSON(_ value: Any?, originalJSON: String? = nil) -> String? {
    if let value, JSONSerialization.isValidJSONObject(value), let originalJSON { return originalJSON }
    guard let value, JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
          let text = String(data: data, encoding: .utf8) else { return value as? String }
    return text
}

internal func agentRuntimeStructuredJSON(_ value: Any) -> String? {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]),
          let string = String(data: data, encoding: .utf8) else { return nil }
    return string
}


extension AgentRuntime {
    private func presentQuestions(id: String, form: AgentQuestionnaire, wire: [String: Any],
                                  approval: AgentApprovalRequest? = nil, title: String = "Questions for you") throws {
        guard questions.count < 12, questions.values.reduce(0, { $0 + $1.form.transcriptByteCount }) + form.transcriptByteCount <= 128 * 1024 else { throw AgentRuntimeError("Too many pending question forms.") }
        questions[id] = (form, wire)
        if let approval, presented[id] == nil { presented[id] = .init(request: approval, offered: [:]) }
        let row = AgentChatItem(id: id, kind: .approval, text: title, isComplete: false,
                                questionnaire: form, approval: approval)
        pendingRows[id] = row
        onEvent(.item(row))
        onEvent(.status(.waiting))
    }

    func answer(request id: String, answers: [String: [String]], cancelled: Bool) async throws {
        try await perform {
            if let reason = self.expiredRequests[id] { throw AgentRuntimeError(reason) }
            guard let pending = self.questions[id] else {
                if self.answeredQuestions.contains(id) { return }
                throw AgentRuntimeError("This question is no longer pending.")
            }
            try pending.form.validate(answers: answers, cancelled: cancelled)
            if pending.wire["method"] as? String == "mcpServer/elicitation/request" {
                try self.resolve(id, decision: cancelled ? "cancel" : "accept", answers: answers)
                self.answeredQuestions.insert(id)
                return
            }
            if self.provider == .claude {
                var response: [String: Any] = ["behavior": cancelled ? "deny" : "allow"]
                if cancelled { response["message"] = "The user cancelled the questions." }
                else {
                    var input = pending.wire["input"] as? [String: Any] ?? [:]
                    input["answers"] = answers.mapValues { $0.joined(separator: ", ") }
                    response["updatedInput"] = input
                }
                if let tool = pending.wire["tool_use_id"] { response["toolUseID"] = tool }
                try self.write(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": response]])
            } else {
                let values: [String: Any] = cancelled ? [:] : answers.mapValues { ["answers": $0] }
                try self.write(["id": pending.wire["wireID"] ?? id, "result": ["answers": values]])
            }
            self.questions.removeValue(forKey: id)
            self.answeredQuestions.insert(id)
            if self.answeredQuestions.count > 512 { self.answeredQuestions = [id] }
            let summary = cancelled ? nil : pending.form.questions.map { question in
                question.title + ": " + (question.secret ? "[Private answer provided]" : (answers[question.id] ?? []).joined(separator: ", "))
            }.joined(separator: "\n")
            var row = self.pendingRows[id] ?? AgentChatItem(id: id, kind: .approval, text: "")
            row.detail = summary
            self.pendingRows[id] = row
            self.settle(id, text: cancelled ? "Questions cancelled" : "Answered \(pending.form.questions.count) question(s)",
                        outcome: .init(title: cancelled ? "Cancelled" : "Answered", source: .user))
            self.onEvent(.status(self.approvals.isEmpty && self.questions.isEmpty ? (self.busy ? .working : .idle) : .waiting))
        }
    }
}

// MARK: Request origins, child agents and usage limits

extension AgentRuntime {
    fileprivate static let maxTrackedChildren = 256

    fileprivate func claudeOrigin(_ id: String, request: [String: Any]) -> AgentRequestOrigin {
        let agent = request["agent_id"] as? String
        let tool = agent.flatMap { claudeChildren[$0] }
        return AgentRequestOrigin(providerRequestID: id, threadID: claude.sessionID ?? resumeSession,
                                  childAgentID: agent, childToolUseID: tool, childTitle: tool.flatMap { claudeAgentTitles[$0] })
    }

    fileprivate func codexOrigin(_ raw: AgentProviderRequestID, params: [String: Any]) -> AgentRequestOrigin {
        let thread = params["threadId"] as? String
        let child = thread.flatMap { thread in thread == threadID ? nil : codexChildren[thread] }
        let isChild = thread != nil && threadID != nil && thread != threadID
        return AgentRequestOrigin(providerRequestID: raw.text, numericID: raw.isNumber ? true : nil, threadID: thread,
                                  childAgentID: isChild ? thread : nil, childToolUseID: child?.toolUseID, childTitle: child?.title)
    }

    /// Learns which Agent tool call each Claude subagent belongs to, and expires a
    /// subagent's pending requests once its Agent tool call has a result.
    fileprivate func observeClaudeChildren(_ message: [String: Any]) {
        let content = (message["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        if let agent = message["agent_id"] as? String, let parent = message["parent_tool_use_id"] as? String,
           claudeChildren[agent] == nil, claudeChildren.count < Self.maxTrackedChildren {
            claudeChildren[agent] = parent
        }
        let topLevel = message["parent_tool_use_id"] == nil || message["parent_tool_use_id"] is NSNull
        guard topLevel else { return }
        for block in content {
            if block["type"] as? String == "tool_use", let id = block["id"] as? String,
               ["Agent", "Task"].contains(block["name"] as? String ?? ""),
               let description = (block["input"] as? [String: Any])?["description"] as? String,
               claudeAgentTitles.count < Self.maxTrackedChildren {
                claudeAgentTitles[id] = String(description.prefix(200))
            }
            if block["type"] as? String == "tool_result", let id = block["tool_use_id"] as? String,
               claudeChildren.values.contains(id) {
                expireChildRequests(toolUseID: id, childAgentID: nil)
            }
        }
    }

    /// Learns which collab tool call started each Codex agent thread, and expires its
    /// pending requests when that thread closes or the agent ends.
    fileprivate func observeCodexChildren(method: String?, params: [String: Any]) {
        if method == "account/rateLimits/updated", let update = params["rateLimits"] as? [String: Any] {
            // Partial: what it leaves out stands. A model's own bucket isn't the account's.
            guard let limits = AgentUsageLimitsService.mergeCodexRateLimits(codexRateLimits, update: update) else { return }
            codexRateLimits = limits
            let windows = ["primary", "secondary"].compactMap { limits[$0] as? [String: Any] }
            let exhausted = windows.filter { ($0["usedPercent"] as? NSNumber)?.intValue ?? 0 >= 100 }
            let resets = exhausted.compactMap { ($0["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) } }
            codexLimitReset = resets.max() ?? (exhausted.isEmpty ? nil : codexLimitReset)
            let reading = AgentUsageLimitsService.codexLimits(["rateLimits": limits], checkedAt: Date())
            if reading.failure == nil { onEvent(.usageLimits(reading)) }
            return
        }
        if method == "thread/closed", let thread = params["threadId"] as? String, thread != threadID {
            expireChildRequests(toolUseID: nil, childAgentID: thread)
            return
        }
        guard method == "item/started" || method == "item/completed",
              let item = params["item"] as? [String: Any], let id = item["id"] as? String else { return }
        if item["type"] as? String == "subAgentActivity", let thread = item["agentThreadId"] as? String {
            if item["kind"] as? String == "started", codexChildren[thread] == nil, codexChildren.count < Self.maxTrackedChildren {
                codexChildren[thread] = (id, (item["agentPath"] as? String).map { String($0.prefix(200)) })
            } else if ["completed", "interrupted", "failed", "errored"].contains(item["kind"] as? String ?? "") {
                expireChildRequests(toolUseID: nil, childAgentID: thread)
            }
            return
        }
        guard item["type"] as? String == "collabAgentToolCall" else { return }
        let title = (item["prompt"] as? String).map { String($0.split(whereSeparator: \.isNewline).first?.prefix(200) ?? "") }
        for thread in item["receiverThreadIds"] as? [String] ?? [] where codexChildren[thread] == nil {
            guard codexChildren.count < Self.maxTrackedChildren else { break }
            codexChildren[thread] = (id, title)
        }
        let ended: Set<String> = ["completed", "errored", "shutdown", "notFound", "interrupted"]
        for (thread, state) in item["agentsStates"] as? [String: [String: Any]] ?? [:]
            where ended.contains(state["status"] as? String ?? "") {
            expireChildRequests(toolUseID: nil, childAgentID: thread)
        }
    }

    /// A child agent ended with requests pending: nobody is left to receive an answer,
    /// so they end unanswered and a late answer is refused rather than sent elsewhere.
    fileprivate func expireChildRequests(toolUseID: String?, childAgentID: String?) {
        let ids = presented.compactMap { id, presentation -> String? in
            guard let origin = presentation.request.origin, origin.isChild else { return nil }
            let matches = (childAgentID != nil && origin.childAgentID == childAgentID)
                || (toolUseID != nil && origin.childToolUseID == toolUseID)
            return matches ? id : nil
        }
        for id in ids.sorted() {
            guard approvals.removeValue(forKey: id) != nil || questions.removeValue(forKey: id) != nil else { continue }
            let reason = "The agent that asked has ended, so this request can no longer be answered."
            if expiredRequests.count >= 512 { expiredRequests.removeAll() }
            expiredRequests[id] = reason
            settle(id, text: "No longer pending — the agent that asked ended",
                   outcome: .init(title: "The agent that asked ended", source: .expired))
        }
        if !ids.isEmpty { onEvent(.status(approvals.isEmpty && questions.isEmpty ? (busy ? .working : .idle) : .waiting)) }
    }

    /// A Codex turn that failed at a usage or rate limit reports when it resets: from Codex's
    /// latest rate-limit report, else from the time its error names.
    fileprivate func reportCodexLimit(_ error: [String: Any]?) {
        guard AgentFailureClassifier.codexError(error).kind == .usageLimit || AgentFailureClassifier.codexHTTPStatus(error) == 429 else { return }
        let message = error?["message"] as? String
        let resets = codexLimitReset ?? message.flatMap { AgentFailureClassifier.codexMessageResetAt($0, failedAt: Date()) }
        onEvent(.activity(AgentChatActivity(kind: .rateLimited, resumesAt: resets,
                                            message: message.flatMap(agentSubagentText) ?? "Usage limit reached")))
    }

    /// Keeps the files of each Codex `fileChange` item, and settles follow-ups Codex recorded.
    fileprivate func observeCodexItem(_ item: [String: Any]) {
        guard let id = item["id"] as? String else { return }
        switch item["type"] as? String {
        case "fileChange":
            let changes = (item["changes"] as? [[String: Any]] ?? []).prefix(256).compactMap { change -> [String: Any]? in
                guard let path = change["path"] as? String else { return nil }
                var kept: [String: Any] = ["path": path]
                if let kind = change["kind"] { kept["kind"] = kind }
                return kept
            }
            guard !changes.isEmpty else { return }
            if codexFileChanges.count >= 256 { codexFileChanges.removeAll() }
            codexFileChanges[id] = changes
        case "userMessage":
            if let client = item["clientId"] as? String { pendingCodexSteers.remove(client) }
        default: break
        }
    }

    /// Follow-ups Codex never recorded before its turn stopped, as when Stop dropped them, are
    /// said to have not reached it. A turn that completed answered them: a Codex too old to
    /// echo their IDs still took them.
    fileprivate func settleCodexSteers(delivered: Bool = false) {
        guard !pendingCodexSteers.isEmpty else { return }
        let count = pendingCodexSteers.count
        pendingCodexSteers.removeAll()
        guard !delivered else { return }
        onEvent(.item(AgentChatItem(kind: .notice, text: count == 1
            ? "A follow-up didn't reach Codex before the response ended. Send it again if it still matters."
            : "\(count) follow-ups didn't reach Codex before the response ended. Send them again if they still matter.")))
    }

    /// Continues a Codex turn that ended because its service was overloaded: after a wait
    /// that doubles each time, from `capacityRetryDelay` up to 30 seconds, Codex carries on
    /// from its saved history with no new input, up to `capacityRetryLimit` times. Returns
    /// whether the turn carries on, so its failure isn't reported yet.
    fileprivate func continueOverloadedTurn(_ error: [String: Any]?) -> Bool {
        if capacityRetryPending { return true }
        let info = error?["codexErrorInfo"]
        let code = (info as? String) ?? (info as? [String: Any])?.keys.sorted().first
        guard code == "serverOverloaded", busy, !interruptRequested, capacityRetries < Self.capacityRetryLimit,
              let threadID else { return false }
        capacityRetries += 1
        capacityRetryPending = true
        let attempt = capacityRetries
        let overloaded = AgentFailureClassifier.codexError(error)
        let delay = min(capacityRetryDelay * pow(2, Double(attempt - 1)), 30)
        if let turnID { endedCodexTurns.insert(turnID) }
        turnID = nil
        onEvent(.activity(AgentChatActivity(kind: .retrying, attempt: attempt,
            message: "Codex's service is overloaded. Trying again (\(attempt) of \(Self.capacityRetryLimit)).")))
        let serial = turnSerial
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.closed, !self.failed, self.busy, self.turnSerial == serial, self.capacityRetryPending else { return }
            guard !self.interruptRequested else {
                self.capacityRetryPending = false
                self.onEvent(.activity(nil))
                return self.completeTurn()
            }
            var params: [String: Any] = ["threadId": threadID, "input": [Any]()]
            self.applyCodexTurnPolicy(&params)
            do {
                try self.request("turn/start", params: params) { result in
                    guard self.busy, self.turnSerial == serial else { return }
                    self.capacityRetryPending = false
                    switch result {
                    case .success(let response):
                        if let turn = response["turn"] as? [String: Any] { self.turnID = turn["id"] as? String }
                    case .failure(let failure):
                        ServerLog.error("codex could not continue an overloaded turn: \(failure.localizedDescription)")
                        self.onEvent(.activity(nil))
                        self.onEvent(.turnFailed(overloaded))
                        self.settleCodexSteers()
                        self.completeTurn()
                    }
                }
            } catch {
                self.capacityRetryPending = false
                self.onEvent(.activity(nil))
                self.onEvent(.turnFailed(overloaded))
                self.completeTurn()
            }
        }
        return true
    }

    /// Codex retries a failed request for as long as the network takes; past `retryBudget`
    /// since its first retry, the turn ends failed and Codex is asked to stop it.
    fileprivate func enforceRetryBudget(_ error: [String: Any]?) {
        let started = retryStartedAt ?? Date()
        if retryStartedAt == nil { retryStartedAt = started }
        let serial = turnSerial
        let remaining = max(0, retryBudget - Date().timeIntervalSince(started))
        queue.asyncAfter(deadline: .now() + remaining) { [weak self] in
            guard let self, !self.closed, !self.failed, self.busy, self.turnSerial == serial,
                  self.retryAttempts > 0, self.retryStartedAt == started else { return }
            var failure = AgentFailureClassifier.codexError(error)
            // A 429 Codex kept retrying is the usage limit, whatever broke the stream.
            if failure.kind != .usageLimit, AgentFailureClassifier.codexHTTPStatus(error) == 429 {
                failure = AgentFailureClassifier.failure(.usageLimit, provider: "Codex", detail: failure.detail, code: failure.code)
            }
            failure.recovery = failure.kind == .usageLimit ? .waitForReset : .retry
            if failure.kind != .usageLimit { failure.message = "Codex kept retrying for \(Int(self.retryBudget / 60)) minutes without reaching its service, so the response stopped." }
            if let threadID = self.threadID, let turnID = self.turnID {
                self.endedCodexTurns.insert(turnID)
                try? self.request("turn/interrupt", params: ["threadId": threadID, "turnId": turnID], completion: self.interruptAcknowledged)
            }
            self.retryAttempts = 0
            self.onEvent(.activity(nil))
            if failure.kind == .usageLimit { self.reportCodexLimit(error) }
            self.onEvent(.turnFailed(failure))
            self.settleCodexSteers()
            self.completeTurn()
        }
    }

    // MARK: Codex agents and background terminals

    fileprivate func makeCodexAgents() -> CodexSubagentTracker {
        let tracker = CodexSubagentTracker(request: { [weak self] method, params, completion in
            guard let self else { return }
            do { try self.request(method, params: params, completion: completion) } catch { completion(.failure(error)) }
        }, emit: { [weak self] event in self?.onEvent(event) })
        tracker.onDirectChildFinished = { [weak self] child in self?.wakeForFinishedAgent(child) }
        return tracker
    }

    /// Codex doesn't wake a conversation whose turn ended when an agent it started finishes,
    /// which would leave the agent's result unread: a turn of the provider's own reads it.
    /// A running turn gets the result from Codex itself.
    fileprivate func wakeForFinishedAgent(_ child: CodexSubagentTracker.Child) {
        guard provider == .codex, !busy, !closed, !failed, ready, let threadID else { return }
        busy = true
        providerInitiatedTurn = true
        turnSerial += 1
        interruptRequested = false
        onEvent(.providerTurn(reason: "An agent finished"))
        onEvent(.status(.working))
        var params: [String: Any] = ["threadId": threadID,
                                     "input": AgentAttachments.codexInput(text: CodexSubagentTracker.wakeText(child), attachments: [])]
        applyCodexTurnPolicy(&params)
        if let tier = codexServiceTier(model: codex.model) { params["serviceTier"] = tier }
        let serial = turnSerial
        do {
            try request("turn/start", params: params) { result in
                guard self.busy, self.turnSerial == serial else { return }
                switch result {
                case .success(let response):
                    if self.turnID == nil, let turn = response["turn"] as? [String: Any] { self.turnID = turn["id"] as? String }
                case .failure(let error):
                    ServerLog.error("codex did not wake for a finished agent: \(error.localizedDescription.prefix(200))")
                    self.completeTurn()
                }
            }
        } catch { completeTurn() }
    }

    /// Notes the terminal a running command runs in, and forgets it when the command ends.
    fileprivate func observeCodexTerminal(_ item: [String: Any], thread: String?, completed: Bool) {
        guard item["type"] as? String == "commandExecution", let id = item["id"] as? String else { return }
        let status = item["status"] as? String
        if completed || (status != nil && status != "inProgress") { return codexTerminals.ended(itemID: id) }
        guard let thread, let process = CodexBackgroundTerminals.processID(item) else { return }
        codexTerminals.track(threadID: thread, processID: process, itemID: id)
    }

    /// Stops what outlives a Codex turn: agents below the conversation, and its background
    /// terminals, which `turn/interrupt` leaves running.
    fileprivate func stopCodexBackgroundWork() {
        guard let threadID else { return }
        codexAgents.interruptDescendants(of: threadID)
        for terminal in codexTerminals.takeAll() {
            try? request("thread/backgroundTerminals/terminate",
                         params: ["threadId": terminal.threadID, "processId": terminal.processID]) { result in
                // A thread Codex already unloaded took its terminals with it.
                if case .failure(let error) = result {
                    ServerLog.info("codex background terminal not terminated: \(error.localizedDescription.prefix(200))")
                }
            }
        }
        codex.stopBackgroundCommands()
    }

    /// The requests that stop agents and terminals before the thread unloads, written without
    /// waiting for answers.
    fileprivate func codexStopRequests(threadID: String) -> [(String, [String: Any])] {
        var requests: [(String, [String: Any])] = []
        for id in codexAgents.descendants(of: threadID) {
            if let turn = codexAgents.child(id)?.activeTurn { requests.append(("turn/interrupt", ["threadId": id, "turnId": turn])) }
        }
        for terminal in codexTerminals.takeAll() {
            requests.append(("thread/backgroundTerminals/terminate", ["threadId": terminal.threadID, "processId": terminal.processID]))
        }
        return requests
    }

    /// Asks Codex which background terminals still run once a turn completed with commands
    /// open: those whose terminal ended settle; a Codex without the request ends them all.
    fileprivate func reconcileCodexTerminals(cursor: String? = nil, live: Set<String> = [], pages: Int = 0) {
        guard let threadID else { return }
        var params: [String: Any] = ["threadId": threadID]
        if let cursor { params["cursor"] = cursor }
        do {
            try request("thread/backgroundTerminals/list", params: params) { result in
                switch result {
                case .success(let response):
                    let page = CodexBackgroundTerminals.page(response)
                    let live = live.union(page.processIDs)
                    if let next = page.next, pages + 1 < CodexBackgroundTerminals.maxPages {
                        return self.reconcileCodexTerminals(cursor: next, live: live, pages: pages + 1)
                    }
                    self.codexTerminals.reconcile(threadID: threadID, live: live)
                    self.codex.settleBackgroundCommands(live: live)
                case .failure:
                    self.codex.settleBackgroundCommands(live: nil)
                }
            }
        } catch { codex.settleBackgroundCommands(live: nil) }
    }

    // MARK: Codex service tiers and context

    /// The tier a turn on `model` asks for: the conversation's choice or its launch's, else the config's.
    fileprivate func codexServiceTier(model: String?) -> String? {
        CodexServiceTier.resolve(chosen: chosenServiceTier ?? launch.serviceTier, configured: codexConfiguredServiceTier,
                                 model: model.flatMap { codexModelEntries[$0] })
    }

    /// The `additionalContext` each turn carries: Tab's instructions and the launch's entries.
    fileprivate func codexAdditionalContext() -> [String: Any]? {
        var entries: [CodexContextInjection.Entry] = []
        if let instructions = launch.instructions { entries.append(.init(key: "tab_runtime", value: instructions)) }
        entries += launch.contextEntries
        return CodexContextInjection.additionalContext(entries)
    }

    /// A Codex older than 0.171 drops `additionalContext` when it compacts the thread and only
    /// sends it again when it changes: once the turn that compacted ends, it is restored.
    /// Items injected mid-turn would make the turn sample again.
    fileprivate func restoreCodexContextIfCompacted() {
        guard codexCompacted else { return }
        codexCompacted = false
        guard CodexContextInjection.compactionDropsContext(version: codexVersion), let threadID,
              let context = codexSentContext else { return }
        let items = CodexContextInjection.injectItems(context)
        guard !items.isEmpty else { return }
        try? request("thread/inject_items", params: ["threadId": threadID, "items": items]) { result in
            if case .failure(let error) = result {
                ServerLog.info("codex context not restored after compaction: \(error.localizedDescription.prefix(200))")
            }
        }
    }

    // MARK: Codex MCP servers

    /// MCP servers starting, failing and signing in; true when the notification is used up.
    fileprivate func observeCodexServers(method: String?, params: [String: Any]) -> Bool {
        switch method {
        case "mcpServer/startupStatus/updated":
            if let thread = params["threadId"] as? String, let threadID, thread != threadID, codexAgents.child(thread) != nil {
                return true // An agent's servers are its own.
            }
            guard let update = codexMcp.startupStatus(params) else { return true }
            if let activity = update.activity {
                codexMcpActivityShown = true
                onEvent(.activity(AgentChatActivity(kind: .starting, message: activity)))
            } else if codexMcpActivityShown {
                codexMcpActivityShown = false
                onEvent(.activity(nil))
            }
            if let failure = update.failure { onEvent(.item(CodexMcpServers.notice(failure))) }
            return true
        case "mcpServer/oauthLogin/completed":
            guard let name = params["name"] as? String else { return true }
            let success = params["success"] as? Bool == true
            let error = (params["error"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(1024)) }
            onEvent(.item(AgentChatItem(kind: .notice, text: success ? "Signed in to MCP server \(name.prefix(128))."
                                            : "Signing in to MCP server \(name.prefix(128)) didn't finish.",
                                        detail: success ? nil : error, workContext: .init(itemType: "mcp_sign_in"))))
            codexMcpSignIns.removeValue(forKey: name)?.resume(returning: success)
            return true
        default:
            return false
        }
    }

    /// Loads the thread afresh when a stdio MCP server it holds left the config: Codex keeps
    /// the server for a loaded thread, and only unsubscribing and resuming drops it.
    fileprivate func reloadThreadIfMcpServerRemoved(config: [String: Any]) throws {
        guard let threadID else { return }
        guard codexMcp.pinned[threadID] != nil else { return codexMcp.pin(thread: threadID, config: config) }
        guard codexMcp.needsFreshLoad(thread: threadID, config: config) else { return }
        try request("thread/unsubscribe", params: ["threadId": threadID]) { _ in
            var params: [String: Any] = ["threadId": threadID, "cwd": self.directory, "excludeTurns": true,
                                         "approvalPolicy": Self.codexApprovalPolicy(self.accessMode),
                                         "approvalsReviewer": self.codexReviewer,
                                         "config": Self.codexThreadConfig(effort: self.reasoningEffort?.rawValue)]
            if let model = self.codex.model { params["model"] = model }
            try? self.request("thread/resume", params: params) { result in
                if case .failure(let error) = result {
                    ServerLog.info("codex thread not reloaded for MCP servers: \(error.localizedDescription.prefix(200))")
                }
            }
        }
    }

    /// Runs a Codex request on the runtime's queue and returns its answer.
    fileprivate func codexCall(_ method: String, params: [String: Any]) async throws -> CodexJSON {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CodexJSON, Error>) in
            queue.async {
                do {
                    guard !self.closed, !self.failed, self.ready, self.provider == .codex else {
                        throw AgentRuntimeError("Codex isn't running for this conversation.")
                    }
                    try self.request(method, params: params) { result in
                        continuation.resume(with: result.map { CodexJSON(object: $0) })
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

// MARK: Codex requests outside a turn

extension AgentRuntime {
    /// Chooses the Codex service tier, such as `fast`, from the next turn on; a running turn
    /// changes at once with `thread/settings/update`. Nil goes back to the launch's or Codex's own.
    func setServiceTier(_ tier: String?) async throws {
        let tier = tier?.trimmingCharacters(in: .whitespacesAndNewlines)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.chosenServiceTier = tier.flatMap { $0.isEmpty ? nil : String($0.prefix(64)) }
                guard self.provider == .codex, self.busy, self.ready, !self.closed, !self.failed, let threadID = self.threadID else {
                    return continuation.resume()
                }
                let wanted = self.codexServiceTier(model: self.codex.model)
                guard wanted != self.appliedServiceTier else { return continuation.resume() }
                do {
                    try self.request("thread/settings/update", params: CodexServiceTier.settingsUpdate(threadID: threadID, tier: wanted)) { result in
                        if case .success = result { self.appliedServiceTier = wanted }
                        continuation.resume(with: result.map { _ in () })
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Codex's MCP servers and how each stands, from `mcpServerStatus/list`.
    func mcpServerStatuses() async throws -> [CodexMcpServers.Status] {
        var statuses: [CodexMcpServers.Status] = []
        var cursor: String?
        for _ in 0..<16 {
            var params: [String: Any] = ["limit": 100]
            if let cursor { params["cursor"] = cursor }
            let page = CodexMcpServers.statuses(try await codexCall("mcpServerStatus/list", params: params).object)
            statuses += page.statuses
            guard let next = page.next else { break }
            cursor = next
        }
        return statuses
    }

    /// Starts signing in to MCP server `name`; returns the page to open. The transcript says
    /// when Codex reports the sign-in finished, and `waitForMcpSignIn(_:)` waits for it.
    func startMcpSignIn(_ name: String) async throws -> URL {
        var params: [String: Any] = ["name": name]
        if let threadID = queue.sync(execute: { threadID }) { params["threadId"] = threadID }
        let response = try await codexCall("mcpServer/oauth/login", params: params).object
        guard let link = response["authorizationUrl"] as? String, let url = URL(string: link),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw AgentRuntimeError("Codex returned an invalid sign-in link for MCP server \(name.prefix(128)).")
        }
        return url
    }

    /// Whether the sign-in to MCP server `name` finished well, once Codex says.
    func waitForMcpSignIn(_ name: String) async throws -> Bool {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
            queue.async {
                self.codexMcpSignIns.removeValue(forKey: name)?.resume(throwing: AgentRuntimeError("A newer sign-in replaced this one."))
                guard !self.closed, !self.failed else { return continuation.resume(throwing: AgentRuntimeError("Agent stopped.")) }
                self.codexMcpSignIns[name] = continuation
            }
        }
    }

    /// Has Codex read its MCP servers' config again, for threads loaded from now on.
    func reloadMcpServers() async throws {
        _ = try await codexCall("config/mcpServer/reload", params: [:])
    }
}

// MARK: Claude Code sessions, live output, elicitations and dialogs

extension AgentRuntime {
    fileprivate static let claudeElicitationKey = "tab_claude_elicitation"

    /// What a Claude launch adds beyond its arguments: the conversation's task list, where an
    /// interrupted turn resumes, tool search on long-context models, live shell output, and
    /// the permission modes its settings turn off.
    fileprivate func prepareClaudeLaunch(_ environment: inout [String: String], arguments: inout [String], model: String?,
                                         forking: Bool, userArguments: [String]) {
        let configDirectory = ClaudeTaskList.configDirectory(environment: environment, directory: directory)
        // Keyed to the conversation, so a `/clear` or a new session keeps the list.
        if environment[ClaudeTaskList.environmentKey]?.trimmingCharacters(in: .whitespaces).isEmpty ?? true,
           let conversation = launch.environment["TAB_AGENT_ID"], !conversation.isEmpty {
            environment[ClaudeTaskList.environmentKey] = ClaudeTaskList.listID(conversation: conversation)
        }
        let listID = environment[ClaudeTaskList.environmentKey]?.trimmingCharacters(in: .whitespaces)
        claude.taskListID = listID.flatMap { $0.isEmpty ? nil : $0 }
        if let resumeSession, !forking {
            if let listID, !listID.isEmpty {
                ClaudeTaskList.adoptSessionList(configDirectory: configDirectory, listID: listID, session: resumeSession)
            }
            if let file = ClaudeSessionTranscript.file(configDirectory: configDirectory, directory: directory, session: resumeSession),
               let lines = ClaudeSessionTranscript.tailLines(file) {
                let plan = ClaudeSessionTranscript.resumePlan(ClaudeSessionTranscript.messages(lines), environment: environment)
                if let point = plan.resumeAt { arguments += ["--resume-session-at", point] }
                environment.merge(plan.environment) { current, _ in current }
            } else if environment["MCP_CONNECTION_NONBLOCKING"] == nil {
                environment["MCP_CONNECTION_NONBLOCKING"] = "0"
            }
        }
        if let value = ClaudeCodeModelRoutes.toolSearchOverride(environment["ENABLE_TOOL_SEARCH"], model: model) {
            environment["ENABLE_TOOL_SEARCH"] = value
        }
        if forking { pendingClaudeTitle = launch.title.flatMap { $0.isEmpty ? nil : String($0.prefix(256)) } }
        claudeEnvironment = environment
        claudeLockouts = ClaudeSettingsLayers.lockouts(configDirectory: configDirectory, directory: directory, arguments: userArguments)
        noteBypassLockout()
        emittedClaudeMessages.removeAll(); emittedClaudeOrder.removeAll()
        attachmentBudget.reset()
        claude.onForegroundShell = { [weak self] task, toolUseID in self?.startOutputTail(task: task, toolUseID: toolUseID) }
        claude.onToolSettled = { [weak self] toolUseID in self?.outputTails.removeValue(forKey: toolUseID)?.stop() }
        claude.onCompacted = { [weak self] in self?.attachmentBudget.reset() }
        if let listID, !listID.isEmpty {
            let list = ClaudeTaskList.read(directory: ClaudeTaskList.directory(configDirectory: configDirectory, listID: listID))
            claude.restoreTaskList(list)
        }
    }

    /// Whether the mode Claude's settings turn off is `mode`; nil when it is allowed.
    fileprivate func claudeModeLockout(_ mode: String) -> String? {
        if mode == "auto", claudeLockouts.autoModeDisabled { return "Auto" }
        if mode == "bypassPermissions", claudeLockouts.bypassPermissionsDisabled { return "Bypass permissions" }
        return nil
    }

    // MARK: Live shell output

    fileprivate func startOutputTail(task: String, toolUseID: String) {
        guard outputTails[toolUseID] == nil, outputTails.count < 16, let session = claude.sessionID ?? resumeSession else { return }
        let root = ClaudeTaskOutputTail.outputRoot(environment: claudeEnvironment, directory: directory)
        outputTails[toolUseID] = ClaudeTaskOutputTail(root: root, session: session, task: task, queue: queue) { [weak self] text in
            self?.claude.appendLiveOutput(toolUseID: toolUseID, text: text)
        }
    }

    fileprivate func stopOutputTails() {
        let tails = outputTails
        outputTails.removeAll()
        for tail in tails.values { tail.stop() }
    }

    // MARK: Attachments

    /// The cost of `attachments` in the Claude session, or why they can't be sent now.
    fileprivate func reserveAttachments(_ attachments: [StagedAgentAttachment]) throws -> ClaudeAttachmentBudget.Cost {
        let cost = ClaudeAttachmentBudget.cost(attachments.map(\.attachment))
        if let refusal = attachmentBudget.refusal(cost) { throw AgentRuntimeError(refusal) }
        return cost
    }

    // MARK: Sessions resumed elsewhere

    fileprivate func recordEmitted(_ uuid: String) {
        guard uuid.utf8.count <= 128, emittedClaudeMessages.insert(uuid).inserted else { return }
        emittedClaudeOrder.append(uuid)
        if emittedClaudeOrder.count > 512 { emittedClaudeMessages.remove(emittedClaudeOrder.removeFirst()) }
    }

    /// Whether the session's file gained messages this idle process never wrote.
    fileprivate func claudeSessionDiverged() -> Bool {
        guard !busy, !emittedClaudeMessages.isEmpty, let session = claude.sessionID ?? resumeSession,
              let file = ClaudeSessionTranscript.file(configDirectory: ClaudeTaskList.configDirectory(environment: claudeEnvironment, directory: directory),
                                                      directory: directory, session: session),
              let lines = ClaudeSessionTranscript.tailLines(file) else { return false }
        return ClaudeSessionTranscript.hasUnseenMessages(lines, emitted: emittedClaudeMessages) == true
    }

    // MARK: Foreground agents

    /// Moves the turn's foreground agents to the background, as Ctrl+B does, then calls `next`;
    /// after `backgroundAgentsDeadline`, or when Claude refuses, `next` runs anyway.
    fileprivate func backgroundForegroundAgents(then next: @escaping () -> Void) {
        let agents = claude.foregroundAgentTools
        guard !agents.isEmpty else { return next() }
        var remaining = agents.count
        var done = false
        let finish = {
            guard !done else { return }
            done = true
            next()
        }
        queue.asyncAfter(deadline: .now() + backgroundAgentsDeadline) { finish() }
        for toolUseID in agents {
            do {
                try request("background_tasks", params: ["tool_use_id": toolUseID]) { result in
                    if case .failure(let error) = result { ServerLog.info("claude agent not backgrounded: \(error.localizedDescription.prefix(200))") }
                    remaining -= 1
                    if remaining == 0 { finish() }
                }
            } catch {
                remaining -= 1
                if remaining == 0 { finish() }
            }
        }
    }

    // MARK: Titles

    /// Names Claude's session, as a rename made in Tab.
    func renameClaudeSession(_ title: String) async throws {
        try await perform {
            guard self.provider == .claude, self.ready else { return }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            var params: [String: Any] = ["title": String(trimmed.prefix(256)), "source": "host"]
            if let session = self.claude.sessionID { params["session_id"] = session }
            try self.request("rename_session", params: params) { result in
                if case .failure(let error) = result { ServerLog.info("claude session not renamed: \(error.localizedDescription.prefix(200))") }
            }
        }
    }

    // MARK: MCP elicitations and dialogs

    /// An MCP server's request for input, shown as a form or a link like Codex's.
    fileprivate func presentClaudeElicitation(id: String, request: [String: Any]) throws {
        let params = Self.claudeElicitationParams(request)
        let presentation: AgentProviderRequests.Presented
        do { presentation = try AgentProviderRequests.codexElicitation(params, origin: claudeOrigin(id, request: request)) } catch {
            try write(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": ["action": "cancel"]]])
            onEvent(.item(AgentChatItem(kind: .notice, text: "An MCP server sent a prompt Tab can't show (\(error.localizedDescription)), so it was dismissed.")))
            return
        }
        var wire = request
        wire[Self.claudeElicitationKey] = true
        wire["method"] = "mcpServer/elicitation/request"
        presented[id] = presentation
        if let form = presentation.form {
            try presentQuestions(id: id, form: form, wire: wire, approval: presentation.request,
                                 title: presentation.request.summary ?? "Questions for you")
        } else {
            approvals[id] = wire
            let row = AgentChatItem(id: id, kind: .approval, text: presentation.request.summary ?? "Respond to an MCP server",
                                    isComplete: false, workContext: .init(requestKind: "elicitation"), approval: presentation.request)
            pendingRows[id] = row
            onEvent(.item(row))
            onEvent(.status(.waiting))
        }
    }

    /// Claude's elicitation request in the shape `AgentProviderRequests` reads.
    static func claudeElicitationParams(_ request: [String: Any]) -> [String: Any] {
        var params: [String: Any] = [:]
        let server = (request["display_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? request["mcp_server_name"] as? String
        if let server { params["serverName"] = server }
        let message = [request["title"] as? String, request["message"] as? String].compactMap { $0?.isEmpty == false ? $0 : nil }
        if !message.isEmpty { params["message"] = message.joined(separator: "\n\n") }
        let mode = request["mode"] as? String ?? (request["url"] is String ? "url" : "form")
        params["mode"] = mode
        if let url = request["url"] { params["url"] = url }
        params["requestedSchema"] = request["requested_schema"] ?? ["type": "object", "properties": [String: Any]()]
        return params
    }

    /// A dialog Claude's tool asks the host to show. Tab declares only `resume_return`, which
    /// offers to compact a long idle session before resuming it: Tab carries on without
    /// compacting, keeping the conversation whole. Any other kind is left unanswered, as Claude
    /// requires of a host that didn't declare it.
    fileprivate func answerClaudeDialog(id: String, request: [String: Any]) throws {
        guard let response = Self.claudeDialogResponse(request) else {
            ServerLog.info("claude dialog left unanswered: \(String((request["dialog_kind"] as? String ?? "unknown").prefix(64)))")
            return
        }
        try write(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": response]])
    }

    static func claudeDialogResponse(_ request: [String: Any]) -> [String: Any]? {
        guard request["dialog_kind"] as? String == "resume_return" else { return nil }
        return ["behavior": "completed", "result": "continue"]
    }
}
