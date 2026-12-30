import Foundation
import TabCore
import TabProtocol
import TabTerminal

/// The services the server core dispatches to. Each is optional so a server
/// can run without them (tests); requests for a missing one fail with
/// `unsupported`.
public struct ServerServices: Sendable {
    public var git: GitServiceProtocol?
    public var worktreeGuard: WorktreeOperationGuard?
    public var files: FilesServiceProtocol?
    public var detector: AgentDetector?
    public var remote: RemoteAccessProtocol?
    public var simulators: SimulatorService?

    public init(git: GitServiceProtocol? = nil, worktreeGuard: WorktreeOperationGuard? = nil,
                files: FilesServiceProtocol? = nil, detector: AgentDetector? = nil,
                remote: RemoteAccessProtocol? = nil, simulators: SimulatorService? = nil) {
        self.git = git
        self.worktreeGuard = worktreeGuard
        self.files = files
        self.detector = detector
        self.remote = remote
        self.simulators = simulators
    }
}

/// The server core: repositories, sessions and connections. Construct it, hand
/// it the services (which take it as their `WorktreeCatalog` and
/// `ServiceEvents`), then `run()` or `start()` it.
public final class Server: @unchecked Sendable {
    public let configuration: ServerConfiguration
    /// This running server, as clients see it in `HelloReply`.
    public let info: ServerInfo
    /// The profile's lock, taken before reading any of its state, so a server
    /// waiting for a restarting one never reads what that one still writes.
    let profileLock: FileLock

    let settings: ServerSettingsStore
    let catalog: Catalog
    let tabs: TabStore
    let archive: ArchiveStore
    let activity = Activity()
    /// Set in `init`, once the server can describe its events.
    private(set) var mobilePush: MobilePush!
    /// Prompts sent to new agents on a schedule.
    private(set) var automations: AgentAutomations!
    let uploads: Uploads
    let agents: AgentSessions
    let agentComposerContext: AgentComposerContextService
    let agentModelCatalog: AgentModelCatalogService
    let agentUsageLimits: AgentUsageLimitsService
    let agentProviders: AgentProviderStore
    /// The user's computers, for agents' instructions.
    let infrastructure: InfrastructureStore
    /// The computer this server runs on.
    let machine: MachineInfo
    let agentHistory: AgentHistory
    let agentTitles: AgentTitles
    /// The folders of projects, under `projects/`.
    let projectStore: ProjectStore
    /// What clients were last told of the projects, to tell each only what changed.
    let projectSyncLog = ProjectSyncLog(instance: UInt64.random(in: 1...UInt64.max))
    /// What each project session was last told of its project, for per-section deltas.
    let projectContextTracker: ProjectContextTracker
    let laneDriftNotes = ProjectLaneDriftNotes()
    let upstreamFetches = UpstreamFetches()
    /// Threads that start once others are done.
    let queuedThreads: QueuedThreads
    /// One look at the queued threads at a time.
    let queuedThreadsQueue = DispatchQueue(label: "tab.server.queued-threads", qos: .userInitiated)
    let shellIntegration: ShellIntegration?
    let lifecycle = DispatchQueue(label: "tab.server.lifecycle", qos: .utility)
    /// Ends the terminals of closed panes, which can take a while, away from
    /// requests and from `lifecycle`, where ending sessions report back.
    let cleanup = DispatchQueue(label: "tab.server.cleanup", qos: .utility)

    private let serviceLock = NSLock()
    private var installedServices = ServerServices()

    // Sessions.
    private let sessionLock = NSLock()
    private var sessions: [SessionId: SessionOwner] = [:]
    private var starting: Set<SessionId> = []
    private(set) var stopping = false
    /// Serializes creating, closing and discarding sessions and catalog
    /// changes that end sessions.
    let operations = NSRecursiveLock()

    // Connections.
    private let connectionLock = NSLock()
    private var connections: [Int: ClientConnection] = [:]
    private var nextConnection = 0
    private var counters = (attachment: UInt64(0), position: UInt64(0), attachmentChanges: UInt64(0))

    /// Runs once a client asked the server to stop.
    var stopRequested: (@Sendable () -> Void)?
    /// Keeps the Mac from idle-sleeping while any agent conversation is actively working.
    private let agentSleepAssertion: IdleSleepPreventing = IdleSleepAssertion(reason: "Tab keeps this Mac awake while agents are working")
    /// Terminals the previous server handed over, reopened once this one starts.
    private let carriedTerminals: [TerminalCarryOver.Terminal]

    public init(configuration: ServerConfiguration) throws {
        self.configuration = configuration
        let dirs = configuration.dirs
        profileLock = try ServerRunner.lock(configuration)
        settings = try ServerSettingsStore(url: configuration.settings)
        let archive = try ArchiveStore(root: dirs.sessions)
        self.archive = archive
        let catalog = try Catalog(directory: dirs.sessions, homeDirectory: configuration.homeDirectory,
                                  hasSavedScreen: { archive.contains($0) })
        self.catalog = catalog
        // A restart that kept its terminals handed them over: their panes stay
        // and show new terminals once this server starts.
        let carried = TerminalCarryOver.read(TerminalCarryOver.url(dirs))?.terminals ?? []
        carriedTerminals = carried
        let carriedSessions = Set(carried.map(\.session))
        tabs = try TabStore(directory: dirs.sessions, home: catalog.homeId,
                            isKnownRepository: { (try? catalog.repository($0)) != nil }, isLive: { carriedSessions.contains($0) })
        let commandCache = AgentCommandCache(url: dirs.root.appendingPathComponent("agent-commands.json"))
        agentComposerContext = AgentComposerContextService(home: URL(fileURLWithPath: configuration.homeDirectory),
            discoverProvider: { provider, directory in
                await AgentCommandDiscovery.discover(provider: provider, directory: directory, environment: AgentProcess.environment())
            }, commandCache: commandCache, repositoryDirectory: { repository in
                let directory = try catalog.repository(repository).directory
                guard directory.isDirectory else { throw ServiceError(.badPath, "The agent's repository folder is unavailable") }
                return directory.url
            })
        if !AgentProtocolLogger.disabled(by: ProcessInfo.processInfo.environment) {
            AgentProtocolLogger.shared = AgentProtocolLogger(directory: dirs.root.appendingPathComponent("agent-logs"))
        }
        let agentProviders = AgentProviderStore(url: dirs.agentProviders)
        self.agentProviders = agentProviders
        agentModelCatalog = AgentModelCatalogService(home: URL(fileURLWithPath: configuration.homeDirectory),
            cacheDirectory: dirs.root.appendingPathComponent("agent-model-catalog"),
            providers: { id, kind in agentProviders.provider(id, kind: kind) },
            repositoryDirectory: { repository in
                let directory = try catalog.repository(repository).directory
                guard directory.isDirectory else { throw ServiceError(.badPath, "The agent's repository folder is unavailable") }
                return directory.url
            })
        agentUsageLimits = AgentUsageLimitsService(providers: { agentProviders.settings.providers })
        let agentHistory = AgentHistory(home: URL(fileURLWithPath: configuration.homeDirectory))
        self.agentHistory = agentHistory
        agentTitles = AgentTitles { id, kind in agentHistory.of(id, kind: kind, settings: agentProviders.settings) }
        agents = try AgentSessions(root: dirs.root.appendingPathComponent("agents"), repositoryDirectory: { repository in
            let directory = try catalog.repository(repository).directory
            guard directory.isDirectory else { throw ServiceError(.badPath, "The agent's repository folder is unavailable") }
            return directory.rawValue
        })
        let composerService = agentComposerContext
        let modelCatalog = agentModelCatalog
        let usageLimits = agentUsageLimits
        agentProviders.onChange = {
            Task {
                await modelCatalog.invalidate()
                await usageLimits.invalidate()
            }
        }
        agents.providers = { id, kind in agentProviders.provider(id, kind: kind) }
        agents.launchRefusal = { id, kind in agentProviders.launchRefusal(id ?? kind.rawValue) }
        agentProviders.refreshManifest = { Task.detached { await AgentModelManifest.shared.refresh() } }
        agents.onUsageLimits = { id, limits in
            let providerID = agentProviders.provider(id, kind: limits.provider).id
            Task { await usageLimits.observe(limits, providerID: providerID) }
        }
        agents.composerCatalog = { request in try await composerService.catalog(request) }
        agents.onCommandDescriptors = { provider, repository, commands in
            guard AgentCommandCache.caches(provider), let directory = try? catalog.repository(repository).directory else { return }
            commandCache.record(provider, directory: directory.rawValue, commands: commands)
        }
        agents.onClaudeRateLimit = { providerID, update in
            Task { await usageLimits.apply(update, providerID: providerID) }
        }
        agents.cachedCommands = { provider, repository in
            guard AgentCommandCache.caches(provider), let directory = try? catalog.repository(repository).directory else { return nil }
            return commandCache.commands(provider, directory: directory.rawValue)
        }
        agents.launchEnvironment = ["TAB_SERVER_ID": catalog.serverId.description]
        let projectStore = ProjectStore(root: dirs.root.appendingPathComponent("projects", isDirectory: true))
        self.projectStore = projectStore
        queuedThreads = QueuedThreads(file: dirs.root.appendingPathComponent("queued-threads.json"))
        projectStore.startWatchingAll()
        agents.repositoryContext = { [weak agents] id, session in
            guard let repository = try? catalog.repository(id) else { return nil }
            // A project thread working in a lane of other repositories still gets the project's context.
            if let projectId = agents?.projectId(of: session), projectId != id,
               let projectRepo = try? catalog.repository(projectId),
               let kind = Server.projectContext(projectStore, catalog: catalog, project: projectRepo, session: session,
                                                lanes: agents?.lanes(of: session) ?? []) {
                return AgentContext.Repository(name: projectRepo.name, directory: projectRepo.directory.rawValue, kind: kind)
            }
            let kind: AgentContext.Repository.Kind = if repository.home {
                .home
            } else if repository.kind == .worktree {
                .worktree(of: repository.parentId.flatMap { try? catalog.repository($0).name })
            } else {
                Server.projectContext(projectStore, catalog: catalog, project: repository, session: session) ?? .repository
            }
            return AgentContext.Repository(name: repository.name, directory: repository.directory.rawValue, kind: kind)
        }
        let projectContextTracker = ProjectContextTracker()
        self.projectContextTracker = projectContextTracker
        let infrastructure = InfrastructureStore(url: dirs.infrastructure)
        self.infrastructure = infrastructure
        let machine = MachineInfo.current()
        self.machine = machine
        agents.machine = machine
        agents.infrastructure = { infrastructure.infrastructure }
        agents.cliDirectory = Executable.currentURL().map { $0.deletingLastPathComponent() }
            .flatMap { Executable.isExecutableFile($0.appendingPathComponent("tab")) ? $0.path : nil }
        uploads = Uploads(directory: configuration.uploads)

        do {
            shellIntegration = try ShellIntegration.install(into: dirs.root.appendingPathComponent("shell-integration"))
        } catch {
            ServerLog.error("shell integration unavailable: \(error)")
            shellIntegration = nil
        }
        let unclean = FileManager.default.fileExists(atPath: dirs.serverRunning.path)
        if unclean { ServerLog.error("the previous server stopped without ending its sessions") }
        info = ServerInfo(build: BuildInfo(version: Release.version), instance: UInt64.random(in: 1...UInt64.max),
                          server: catalog.serverId, previousStopUnclean: unclean, machine: machine)
        catalog.onChange = { [weak self] revision in self?.catalogChanged(revision) }
        tabs.onChange = { [weak self] revision in self?.tabsChanged(revision) }
        activity.onChange = { [weak self] revision in self?.activityChanged(revision) }
        let pushFile = dirs.push
        mobilePush = MobilePush(transport: { PushCredentials.load(pushFile)?.transport() }, hooks: MobilePush.Hooks(
            registrations: { [weak self] in self?.services.remote?.pushRegistrations() ?? [] },
            drop: { [weak self] token in self?.services.remote?.dropPush(token: token) },
            unread: { [weak self] id in
                self?.activity.snapshot().events.contains { $0.id == id && !$0.read } ?? false
            },
            describe: { [weak self] event in self?.pushMessage(event) }))
        mobilePush.activityChanged(activity.snapshot().events)
        automations = AgentAutomations(url: dirs.automations)
        automations.start = { [weak self] automation in
            guard let self else { throw ServiceError(.unsupported, "The server is stopping") }
            return try self.startAutomation(automation)
        }
        agents.activityChanged = { [weak self] snapshot, directory in
            guard let self else { return }
            activity.updateChat(snapshot, title: agentTitles.title(for: snapshot, directory: directory))
        }
        agents.activeWorkChanged = { [weak self] working in
            self?.agentSleepAssertion.hold(working)
        }
        agentTitles.onChange = { [weak self] in self?.agents.publishActivity() }
        agents.titles = agentTitles
        // Providers a server that crashed left running, with what they started, are ended
        // now; the ones this server starts are noted until they end.
        let ledger = AgentProcessLedger(directory: dirs.root.appendingPathComponent("agent-processes", isDirectory: true))
        agents.processLedger = ledger
        agents.agentStateDirectory = dirs.root.appendingPathComponent("agent-model-catalog", isDirectory: true)
        // Registry agents whose install was cut short leave unpack folders; they go now.
        let registryAgents = AcpRegistryInstaller(root: dirs.root.appendingPathComponent("acp-agents", isDirectory: true))
        DispatchQueue.global(qos: .utility).async { registryAgents.cleanupLeftovers() }
        // OpenCode's shared servers, started for conversations and model lists alike, are noted too.
        Task { await OpenCodeServerManager.shared.setDefaultLedger(ledger) }
        DispatchQueue.global(qos: .utility).async { AgentProcessLedger.endOrphans(in: ledger.directory) }
        // Asked once, in the background, so the first agent starts with the user's shell PATH,
        // proxy and certificate variables.
        AgentLoginEnvironment.shared.prepare()
        agentProviders.onStateChange = { [weak self] revision in
            self?.broadcast(.changed(topic: .agentProviders, revision: revision))
        }
        projectStore.onChange = { [weak self] revision in
            self?.broadcast(.changed(topic: .projects, revision: revision))
        }
        agents.projectContextUpdate = { [weak self] project, session in
            self?.projectTurnStarting(project, session: session)
            return Server.projectContextDelta(projectStore, catalog: catalog, project: project, session: session,
                                              tracker: projectContextTracker)
        }
        let laneDriftNotes = laneDriftNotes
        agents.queuedThreads = queuedThreads
        agents.settleThread = { [weak self] finish in
            DispatchQueue.global(qos: .userInitiated).async { self?.settleThread(finish) }
        }
        agents.threadCameToRest = { [weak self] in
            DispatchQueue.global(qos: .userInitiated).async { self?.advanceQueuedThreads() }
        }
        agents.putAwayThreads = { [weak self] project, threads in
            DispatchQueue.global(qos: .utility).async {
                guard let self else { return }
                for thread in threads where !self.isShown(thread) { try? self.closeThread(thread, in: project) }
                self.projectStore.touched()
            }
        }
        agents.laneUpdate = { laneDriftNotes.take($0) }
        agents.rateLimitFailover = { [weak self] snapshot, project, profile, failed in
            guard let self else { return nil }
            return await self.resolveRateLimitFailover(snapshot: snapshot, project: project,
                                                       profile: profile, failedProviders: failed)
        }
        agents.coordinatorAutoResetThreshold = { project, session in
            guard let config = try? projectStore.config(project),
                  config.coordinatorSession == session else { return nil }
            return config.coordinatorAutoResetTokens
        }
        agents.onCoordinatorRollover = { [weak self] project, session, usedTokens in
            self?.autoResetProjectCoordinator(project: project, expectedSession: session, usedTokens: usedTokens)
        }
        agents.endJobTerminal = { [weak self] session in self?.owner(session)?.end(.ended) }
        agents.publishActivity()
        agents.changed = { [weak self] session, revision in
            self?.broadcast(.agentChatChanged(session: session, revision: revision))
        }
        agents.checkDirectory = { [weak self] directory in
            try self?.services.worktreeGuard?.checkSession(directory: directory)
        }
        agents.resumeWorkEndedByRestart()
        resumeCleanup()
        pruneExpiredSessions()
    }

    /// Hands the server its services; call before `run()` or `start()`.
    public func install(_ services: ServerServices) {
        serviceLock.withLock { installedServices = services }
        services.git?.removeAbandonedWorktrees(in: catalog.repositories())
        // Ones whose threads were done when the server stopped.
        if !queuedThreads.isEmpty { DispatchQueue.global(qos: .utility).async { [weak self] in self?.advanceQueuedThreads() } }
    }

    var services: ServerServices { serviceLock.withLock { installedServices } }
    var simulators: SimulatorService? { services.simulators }

    // MARK: Counters

    func nextAttachment() -> UInt64 {
        connectionLock.withLock {
            counters.attachment += 1
            return counters.attachment
        }
    }

    func nextPosition() -> UInt64 {
        connectionLock.withLock {
            counters.position += 1
            return counters.position
        }
    }

    /// Which sessions run, who owns them and who shows them changes with
    /// the catalog and with attachments.
    var sessionsRevision: UInt64 {
        catalog.revision &+ connectionLock.withLock { counters.attachmentChanges }
    }

    // MARK: Sessions

    func owner(_ session: SessionId) -> SessionOwner? {
        sessionLock.withLock { sessions[session] }
    }

    func liveSessions() -> [SessionInfo] {
        sessionLock.withLock { sessions.values.map(\.info).sorted { $0.id < $1.id } }
    }

    var hasSessions: Bool {
        sessionLock.withLock { !sessions.isEmpty || !starting.isEmpty }
    }

    /// A previous terminal's output a new one shows before its shell starts.
    struct SessionSeed {
        var archive: TerminalArchive
        var note: String?
    }

    /// - Parameter seeded: hears whether the seed's output shows in the terminal.
    func createSession(_ request: CreateSession, requester: ClientConnection?, seed: SessionSeed? = nil,
                       seeded: ((Bool) -> Void)? = nil) throws -> SessionInfo {
        operations.lock()
        defer { operations.unlock() }
        let directory = request.directory
        do {
            try directory.validateAbsolute()
        } catch {
            throw ServiceError(.badPath, "The session folder must be an absolute path")
        }
        try services.worktreeGuard?.checkSession(directory: directory.rawValue)
        if let info = try catalog.creation(request.operation, repository: request.repository, directory: directory) {
            if owner(info.id) != nil { requester?.createdSession(info.id) }
            return info
        }
        try Validation.size(request.size)
        _ = try catalog.repository(request.repository)
        guard directory.isDirectory else { throw ServiceError(.badPath, "\(directory.rawValue) is not a folder") }
        if let pane = request.pane, tabs.pane(pane)?.content != .terminal(session: nil) {
            throw ServiceError(.badRequest, "The pane for this terminal was closed")
        }

        let id = try sessionLock.withLock { () throws -> SessionId in
            guard !stopping else { throw ServiceError(.spawnFailed, "The server is stopping") }
            var id = SessionId()
            while sessions[id] != nil || starting.contains(id) || archive.contains(id) { id = SessionId() }
            starting.insert(id)
            return id
        }
        let info = SessionInfo(repository: request.repository, id: id, directory: directory)
        do {
            try catalog.reserve(request.operation, info)
        } catch {
            _ = sessionLock.withLock { starting.remove(id) }
            throw error
        }
        let owner: SessionOwner
        var started: SessionOwner?
        do {
            let settings = settings.settings
            let command = try startJob(request, session: id, caller: requester?.agent)
            let spawn = SessionSpawn.request(
                settings: settings, integration: shellIntegration, directory: directory.rawValue, size: request.size,
                command: command, extra: request.environment, server: catalog.serverId, session: id)
            owner = try SessionOwner(info: info, request: spawn, historyBudgetBytes: settings.historyBudgetBytes,
                                     colors: requester?.colorsForNewSession, archive: archive, activity: activity,
                                     detector: services.detector, delegate: self, caller: requester?.agent,
                                     environment: request.environment)
            started = owner
            if let seed { seeded?(owner.seed(seed.archive, note: seed.note)) }
            try owner.start()
        } catch {
            if let started, let agent = started.caller { AgentCallers.shared.unregister(started.processID, agent: agent) }
            if request.report != nil { agents.cancelJob(id) }
            _ = sessionLock.withLock { starting.remove(id) }
            catalog.failCreation(request.operation, error)
            throw error
        }
        let stopNow = sessionLock.withLock { () -> Bool in
            starting.remove(id)
            sessions[id] = owner
            return stopping
        }
        if stopNow { owner.end(.serverStopped) }
        try? catalog.setLive(id)
        ServerLog.info("session created: \(id)")
        requester?.createdSession(id)
        if let input = request.input, !input.isEmpty {
            owner.writeInput(Data((input + "\r").utf8)) { error in
                if let error { ServerLog.error("session \(id) didn't take its startup command: \(error)") }
            }
        }
        if let pane = request.pane { show(id, in: pane, proxy: !request.environment.isEmpty) }
        return info
    }

    /// The command `request`'s terminal runs. When an agent asked to hear how it ends, records
    /// it as that agent's job, waiting its turn when it names a queue.
    private func startJob(_ request: CreateSession, session: SessionId, caller: SessionId?) throws -> String? {
        guard let report = request.report else { return request.command }
        guard let command = request.command, !command.isEmpty else {
            throw ServiceError(.badRequest, "Give the command to run and report on.")
        }
        guard let caller else {
            throw ServiceError(.badRequest, "Only a Tab agent on this server's computer can be told how a command ends.")
        }
        try report.validate()
        let run = try report.queue.map { try AgentJob.queued(command, queue: $0, in: agents.jobsFolder) } ?? command
        let now = Date()
        try agents.startJob(AgentJob(session: session, agent: caller, command: command, startedAt: now,
                                     deadline: now.addingTimeInterval(TimeInterval(report.timeout))))
        return run
    }

    /// Shows a new terminal in the pane it was created for, or ends it when
    /// that pane closed meanwhile.
    private func show(_ session: SessionId, in pane: PaneId, proxy: Bool) {
        let shown: Bool
        do {
            shown = try tabs.edit { TabReducer.bind(session, to: pane, proxy: proxy, in: &$0) }
        } catch {
            ServerLog.error("session \(session) not shown in its pane: \(error)")
            shown = false
        }
        if !shown { endLater([session]) }
    }

    /// A live session a client may attach to.
    func attachable(_ session: SessionId, requester: ClientConnection) throws -> SessionOwner {
        guard !catalog.isDiscarding(session), !requester.isReleased(session), let owner = owner(session) else {
            throw ServiceError.unknownSession(session)
        }
        return owner
    }

    /// Ends a live session and waits until it finished.
    func endAndWait(_ session: SessionId, reason: ExitReason = .ended) throws {
        guard let owner = owner(session) else { return }
        let done = DispatchSemaphore(value: 0)
        owner.end(reason) { _ in done.signal() }
        guard done.wait(timeout: .now() + 10) == .success else {
            throw ServiceError(.badRequest, "The session did not end in time")
        }
    }

    /// Ends the session if it runs and deletes its saved output.
    func discard(_ session: SessionId) throws {
        operations.lock()
        defer { operations.unlock() }
        try discardOwned(session)
    }

    private func discardOwned(_ session: SessionId) throws {
        try catalog.beginDiscard(session)
        try endAndWait(session)
        try archive.discardNow(session)
        try catalog.finishDiscard(session)
    }

    /// Ends and discards `sessions` on the cleanup queue. They are marked
    /// first, so a crash before they end still discards them on restart.
    func endLater(_ sessions: [SessionId]) {
        for session in sessions {
            do {
                try catalog.beginDiscard(session)
            } catch {
                ServerLog.error("session \(session) not marked for discarding: \(error)")
            }
        }
        cleanup.async { [self] in
            for session in sessions {
                do {
                    try discard(session)
                } catch {
                    ServerLog.error("session \(session) not discarded: \(error)")
                }
            }
        }
    }

    func cancelCreation(_ operation: OperationId) throws {
        operations.lock()
        defer { operations.unlock() }
        if let session = try catalog.cancelCreation(operation) {
            try discardOwned(session)
        }
    }

    /// Closing a pane: ends the session unless another client shows it.
    func closeSession(_ session: SessionId, operation: OperationId, requester: ClientConnection) throws {
        operations.lock()
        defer { operations.unlock() }
        let discard: Bool
        if let recorded = try catalog.closeReceipt(operation, session: session) {
            discard = recorded
        } else {
            let local = requester.shows(session, includeChannels: false)
            if !local { requester.detachSession(session) }
            discard = !local && !isShown(session, except: requester)
            try catalog.recordClose(operation, session: session, discard: discard)
        }
        if discard { try discardOwned(session) }
    }

    private func isShown(_ session: SessionId, except requester: ClientConnection) -> Bool {
        liveConnections().contains { $0 !== requester && $0.shows(session, includeChannels: true) }
    }

    /// Removes saved sessions that ended more than a week before `now`.
    func pruneExpiredSessions(now: UInt64 = Clock.now()) {
        for session in catalog.expiredSessions(now: now) where owner(session) == nil {
            operations.lock()
            defer { operations.unlock() }
            do {
                try archive.discardNow(session)
                try catalog.finishDiscard(session)
            } catch {
                ServerLog.error("session \(session) retention cleanup failed: \(error)")
            }
        }
    }

    /// Finishes discards and repository deletions a crash interrupted.
    private func resumeCleanup() {
        do {
            for session in catalog.discarding() { try discardOwned(session) }
            try finishDeletions()
        } catch {
            ServerLog.error("cleanup failed: \(error)")
        }
    }

    private func finishDeletions() throws {
        let deleting = catalog.deleting()
        guard !deleting.isEmpty else { return }
        for repository in deleting {
            agents.close(repository: repository)
            for session in catalog.sessions(of: repository) { try discardOwned(session) }
        }
        try catalog.finishDeletions()
        try pruneTabs()
    }

    /// Drops the tabs of repositories the catalog no longer has.
    private func pruneTabs() throws {
        try tabs.edit { board in
            let before = board.repositories.count
            board.retainRepositories { [catalog] in (try? catalog.repository($0)) != nil }
            return board.repositories.count != before
        }
    }

    // MARK: Tabs

    /// Applies an app's tab change, then ends the terminals and cancels the
    /// creations of the panes it closed.
    func mutateTabs(_ intent: TabIntent) throws -> UInt64 {
        let applying = try checkedSessions(intent.mutation)
        let (revision, effects) = try tabs.mutate(intent, applying: applying) { [catalog] repository in
            (try? catalog.repository(repository)) != nil
        }
        if !effects.endedSessions.isEmpty { endLater(effects.endedSessions) }
        if !effects.cancelledCreations.isEmpty {
            cleanup.async { [self] in
                for operation in effects.cancelledCreations { try? cancelCreation(operation) }
            }
        }
        return revision
    }

    /// The change with its panes' terminals checked: a pane may show only a
    /// running terminal of its own repository. Adopted tabs leave out the rest.
    private func checkedSessions(_ mutation: TabMutation) throws -> TabMutation {
        func runs(_ pane: Pane, in repository: RepositoryId?) -> Bool {
            guard let session = pane.content.session else { return true }
            guard let info = owner(session)?.info, !catalog.isDiscarding(session) else { return false }
            return repository == nil || info.repository == repository
        }
        switch mutation {
        case let .createTab(repository, tab, _):
            guard tab.panes.allSatisfy({ runs($0, in: repository) }) else { throw ServiceError(.badRequest, "A pane can only show a running terminal of its repository") }
        case let .insertPane(pane, anchor, _):
            let repository = TabBoard(home: catalog.homeId, repositories: tabs.snapshot().repositories).locate(pane: anchor)?.repository
            guard runs(pane, in: repository) else { throw ServiceError(.badRequest, "A pane can only show a running terminal of its repository") }
        case .replacePane(_, let pane):
            guard pane.content.session == nil else { throw ServiceError(.badRequest, "A restarted pane starts a new terminal") }
        case let .adoptTabs(repository, tabs):
            return .adoptTabs(repository: repository, tabs: tabs.compactMap { tab in
                var tab = tab
                for pane in tab.panes where !runs(pane, in: repository) {
                    tab.layout.remove(pane.id)
                    tab.panes.removeAll { $0.id == pane.id }
                    if tab.zoomed == pane.id { tab.zoomed = nil }
                }
                return tab.panes.isEmpty ? nil : tab
            })
        default:
            break
        }
        return mutation
    }

    // MARK: Catalog

    func mutateRepository(_ intent: RepositoryIntent) throws -> UInt64 {
        operations.lock()
        defer { operations.unlock() }
        switch intent.mutation {
        case .rename(let repository, _), .pruneWorktree(let repository), .setRunsSettingsCommands(let repository, _):
            try services.worktreeGuard?.checkMutation(of: [repository])
        case .delete(let repository):
            try services.worktreeGuard?.checkMutation(of: [repository] + catalog.children(of: repository).map(\.id))
        case .create:
            break
        }
        // A retried operation must not run the default branch's commands again.
        let existing: RepositoryDescriptor? = switch intent.mutation {
        case .create(let repository): try? catalog.repository(repository.id)
        case .delete(let repository): try? catalog.repository(repository)
        case .rename, .pruneWorktree, .setRunsSettingsCommands: nil
        }
        let revision = try catalog.mutate(intent)
        switch intent.mutation {
        case .delete, .pruneWorktree: try finishDeletions()
        case .create, .rename, .setRunsSettingsCommands: break
        }
        switch intent.mutation {
        case .create(let repository):
            if existing == nil, !repository.isProject, let added = try? catalog.repository(repository.id) {
                services.git?.runDefaultBranchCommands(added, closing: false)
            }
        case .delete(let repository):
            if let existing, (try? catalog.repository(repository)) == nil {
                if existing.isProject {
                    // Its folder is the server's own, so it goes with the project.
                    do { try projectStore.remove(repository) } catch {
                        ServerLog.error("project \(repository)'s folder not removed: \(error)")
                    }
                } else {
                    services.git?.runDefaultBranchCommands(existing, closing: true)
                }
            }
        case .rename, .pruneWorktree, .setRunsSettingsCommands:
            break
        }
        return max(revision, catalog.revision)
    }

    func repositorySessions(_ repository: RepositoryId, after: SessionId?, revision: UInt64?,
                            requester: ClientConnection) throws -> RepositorySessions {
        let current = sessionsRevision
        if let revision, revision != current {
            throw ServiceError(.catalogChanged, "Sessions changed; read them again from the start")
        }
        var page = try catalog.listRepository(repository, after: after, revision: nil)
        let connections = liveConnections()
        for index in page.sessions.indices {
            let id = page.sessions[index].info.id
            guard page.sessions[index].status == .live || page.sessions[index].status == .starting else { continue }
            page.sessions[index].owner = connections.compactMap { $0.position(of: id) }.min { $0.0 < $1.0 }?.1
            page.sessions[index].attached = requester.position(of: id) != nil
        }
        guard current == sessionsRevision else {
            throw ServiceError(.catalogChanged, "Sessions changed; read them again from the start")
        }
        page.revision = current
        return page
    }

    /// Records which sessions a client shows. Connections of one app share
    /// `owner`; a sync with an older revision than the latest is ignored.
    func syncReferences(requester: ClientConnection, owner: OperationId?, revision: UInt64, sessions: [SessionId]) {
        operations.lock()
        defer { operations.unlock() }
        let connections = liveConnections()
        var references = requester.lock.withLock { requester.references }
        if let owner {
            let shared: [References] = connections.map { connection in connection.lock.withLock { connection.references } }
            let newest = shared.filter { $0.owner == owner }.max { $0.revision < $1.revision }
            if let newest { references = newest }
        }
        let accepted = owner == nil || references.owner != owner || revision >= references.revision
        if accepted { references.update(owner: owner, revision: revision, sessions: sessions) }
        requester.setReferences(references, reported: sessions, acknowledgeCreation: accepted)
        guard let owner else { return }
        for connection in connections where connection !== requester
            && connection.lock.withLock({ connection.references.owner }) == owner {
            connection.setReferences(references, reported: nil, acknowledgeCreation: false)
        }
    }

    // MARK: Activity

    /// Only the first desktop app connected delivers notifications.
    func claimActivity(_ ids: [UInt64], requester: ClientConnection) -> [UInt64] {
        let first = liveConnections().first { $0.client.kind == .desktop }
        guard first?.client.id == requester.client.id else { return [] }
        return activity.claim(ids)
    }

    // MARK: Stopping

    func requestStop(force: Bool) -> ReplyBody {
        if !force {
            // Terminal creation also holds operations. Check it before reserving
            // agents, so a busy terminal does not leave agent requests refused.
            guard operations.try() else { return .serverBusy }
            defer { operations.unlock() }
            guard !hasSessions, agents.tryRefuseIfIdle() else { return .serverBusy }
            refuseNewSessions()
            scheduleStop()
            return .serverStopping
        }
        refuseNewSessions()
        scheduleStop()
        return .serverStopping
    }

    func requestStopIfIdle() -> ReplyBody {
        guard operations.try() else { return .serverBusy }
        defer { operations.unlock() }
        let idle = sessionLock.withLock { !stopping && sessions.isEmpty && starting.isEmpty }
        guard idle, agents.tryRefuseIfIdle() else { return .serverBusy }
        sessionLock.withLock { stopping = true }
        broadcast(.serverRestarting)
        scheduleStop()
        return .serverStopping
    }

    func requestRestart() -> ReplyBody {
        refuseNewSessions()
        broadcast(.serverRestarting)
        scheduleStop()
        return .serverRestarting
    }

    /// What a restart would cut short now: terminals running a program,
    /// agents at work, commands and terminals starting. Terminals at their
    /// shell's prompt aren't work; they reopen after a restart.
    func pendingWork() -> ServerWork {
        let (owners, starting) = sessionLock.withLock { (Array(sessions.values), self.starting.count) }
        let programs = owners.compactMap { owner -> (UInt64, ServerWork.Program)? in
            let metadata = owner.metadata
            let name: String
            if let process = metadata.process, !process.isShell {
                name = process.name
            } else if let job = owner.backgroundJob() {
                // A shell at its prompt can still run jobs it put in the background.
                name = job
            } else {
                return nil
            }
            return (metadata.processSince ?? 0, ServerWork.Program(session: owner.info.id, repository: owner.info.repository,
                                                                   name: String(name.prefix(64))))
        }.sorted { $0.0 < $1.0 }.map(\.1)
        let commands = liveConnections().reduce(0) { $0 + $1.jobs.activeCount }
        return ServerWork(programs: Array(programs.prefix(ServerWork.maxPrograms)),
                          agents: Array(agents.pendingWork().prefix(ServerWork.maxPrograms)), jobs: starting + commands)
    }

    /// Restarts, handing every terminal shown in a pane to the next server,
    /// which reopens it there. With `onlyWhenIdle` nothing happens while work
    /// runs, and the reply says what runs.
    func requestRestartKeepingTerminals(onlyWhenIdle: Bool) throws -> ReplyBody {
        // Already going: its handoff stands, and the client reconnects either way.
        if sessionLock.withLock({ stopping }) { return .serverRestarting }
        if onlyWhenIdle {
            // Creating, closing and discarding terminals hold this.
            guard operations.try() else { return .serverWorking(ServerWork(jobs: 1)) }
        } else {
            operations.lock()
        }
        defer { operations.unlock() }
        if onlyWhenIdle {
            let work = pendingWork()
            guard work.isIdle else { return .serverWorking(work) }
            guard agents.tryRefuseIfNoWork() else { return .serverWorking(pendingWork()) }
        }
        let handoff = TerminalCarryOver(terminals: carryOver())
        do {
            try handoff.write(to: TerminalCarryOver.url(configuration.dirs))
        } catch {
            ServerLog.error("the terminals can't be kept through the restart: \(error)")
            if onlyWhenIdle {
                agents.allowNewRequests()
                throw ServiceError(.persistenceFailed, "The server couldn't save its terminals for the restart")
            }
        }
        ServerLog.info("restarting, keeping \(handoff.terminals.count) terminals")
        refuseNewSessions()
        broadcast(.serverRestarting)
        scheduleStop()
        return .serverRestarting
    }

    /// Every terminal shown in a pane, as the next server reopens it.
    private func carryOver() -> [TerminalCarryOver.Terminal] {
        let owners = sessionLock.withLock { Array(sessions.values) }
        return owners.filter { tabs.shows($0.info.id) }.sorted { $0.info.id < $1.info.id }.map { owner in
            let metadata = owner.metadata
            let program = metadata.process.flatMap { $0.isShell ? nil : $0.name } ?? owner.backgroundJob()
            return TerminalCarryOver.Terminal(session: owner.info.id, repository: owner.info.repository,
                                              directory: metadata.directory, size: owner.currentSize,
                                              environment: owner.creationEnvironment, stopped: program)
        }
    }

    /// Reopens the terminals the previous server handed over, each in the
    /// panes that showed it, in its folder, with its output above a new
    /// shell. One that can't reopen loses its panes, as before.
    func reopenCarriedTerminals() {
        for terminal in carriedTerminals where tabs.shows(terminal.session) {
            do {
                let directory = try reopeningFolder(terminal)
                let size = (try? Validation.size(terminal.size)) != nil ? terminal.size : Size(cols: 80, rows: 24)
                let seed = (try? archive.terminalArchive(terminal.session, maxHistory: Self.carriedHistoryRows)).map {
                    SessionSeed(archive: $0, note: TerminalCarryOver.note(stopped: terminal.stopped))
                }
                var shown = false
                let info = try createSession(CreateSession(repository: terminal.repository, directory: directory, size: size,
                                                           environment: terminal.environment),
                                             requester: nil, seed: seed, seeded: { shown = $0 })
                _ = try tabs.edit { TabReducer.replaceSession(terminal.session, with: info.id, in: &$0) }
                ServerLog.info("terminal \(terminal.session) reopened as \(info.id)")
                // Its output lives on in the new terminal; otherwise its saved copy stays.
                if shown { discardQuietly(terminal.session) }
            } catch {
                ServerLog.error("terminal \(terminal.session) didn't reopen: \(error)")
                _ = try? tabs.edit { TabReducer.removePanes(showing: terminal.session, in: &$0) }
            }
        }
        // Only now: a server that stops before this point reopens them next time.
        try? FileManager.default.removeItem(at: TerminalCarryOver.url(configuration.dirs))
    }

    /// The most history a reopened terminal shows again, so many large
    /// terminals don't hold the restarted server up.
    static let carriedHistoryRows = 20_000

    /// The folder a carried terminal was in, or its repository's when that is gone.
    private func reopeningFolder(_ terminal: TerminalCarryOver.Terminal) throws -> ServerPath {
        if (try? terminal.directory.validateAbsolute()) != nil, terminal.directory.isDirectory {
            return terminal.directory
        }
        return try catalog.repository(terminal.repository).directory
    }

    private func discardQuietly(_ session: SessionId) {
        do {
            try catalog.beginDiscard(session)
            try archive.discardNow(session)
            try catalog.finishDiscard(session)
        } catch {
            ServerLog.error("the saved output of terminal \(session) wasn't removed: \(error)")
        }
    }

    /// Once a stop is accepted, a session created before the server goes
    /// would only be ended with it, so creation fails instead.
    private func refuseNewSessions() {
        sessionLock.withLock { stopping = true }
        agents.refuseNewRequests()
    }

    /// Stops after the reply had a moment to go out.
    private func scheduleStop() {
        lifecycle.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.stopRequested?() }
    }

    /// Ends every session (their content is saved) and waits for them.
    func endAllSessions(timeout: TimeInterval = 10) {
        automations?.stop()
        agents.shutdown()
        agentSleepAssertion.hold(false)
        let owners = sessionLock.withLock { () -> [SessionOwner] in
            stopping = true
            return Array(sessions.values)
        }
        let group = DispatchGroup()
        for owner in owners {
            group.enter()
            owner.end(.serverStopped) { _ in group.leave() }
        }
        if group.wait(timeout: .now() + timeout) == .timedOut {
            ServerLog.error("some sessions did not end before the server stopped")
        }
        archive.flush()
    }

    // MARK: Connections

    /// Serves a client on `stream`.
    /// `peer` is the process on the other end of a local socket, which tells which agent
    /// conversation, if any, the client runs under; see `AgentCallers`.
    func serve(_ stream: ByteStream, origin: ConnectionOrigin, peer: pid_t? = nil) {
        let connection = connectionLock.withLock { () -> ClientConnection in
            nextConnection += 1
            let connection = ClientConnection(number: nextConnection, server: self, stream: stream, origin: origin,
                                              peer: peer)
            connections[nextConnection] = connection
            return connection
        }
        if case .mobile(let device) = origin {
            ServerLog.info("device connected: \(device)")
        }
        connection.start()
    }

    func connectionClosed(_ connection: ClientConnection) {
        let (others, hadPositions) = connectionLock.withLock { () -> ([ClientConnection], Bool) in
            connections[connection.number] = nil
            counters.attachmentChanges += 1
            return (Array(connections.values), true)
        }
        if hadPositions { sessionsChanged(bump: false) }
        let client = connection.client.id
        if !others.contains(where: { $0.client.id == client }) {
            services.git?.clientDisconnected(client)
            services.files?.clientDisconnected(client)
        }
    }

    func liveConnections() -> [ClientConnection] {
        connectionLock.withLock { connections.values.sorted { $0.number < $1.number } }.filter { !$0.isClosed }
    }

    /// Closes every connection after sending what they have queued.
    func closeConnections(timeout: TimeInterval = 1) {
        let all = connectionLock.withLock { Array(connections.values) }
        for connection in all { connection.finish() }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, connectionLock.withLock({ !connections.isEmpty }) {
            Thread.sleep(forTimeInterval: 0.01)
        }
        for connection in connectionLock.withLock({ Array(connections.values) }) { connection.disconnect() }
    }

    // MARK: Change events

    func sessionsChanged(bump: Bool = true) {
        if bump { connectionLock.withLock { counters.attachmentChanges += 1 } }
        let revision = sessionsRevision
        for connection in liveConnections() where connection.watchingCatalog {
            connection.outbox.push(.event(.changed(topic: .sessions, revision: revision)))
        }
    }

    private func catalogChanged(_ revision: UInt64) {
        let sessions = sessionsRevision
        for connection in liveConnections() where connection.watchingCatalog {
            connection.outbox.push(.event(.changed(topic: .catalog, revision: revision)))
            connection.outbox.push(.event(.changed(topic: .sessions, revision: sessions)))
        }
    }

    private func tabsChanged(_ revision: UInt64) {
        for connection in liveConnections() where connection.watchingTabs {
            connection.outbox.push(.event(.changed(topic: .tabs, revision: revision)))
        }
    }

    private func activityChanged(_ revision: UInt64) {
        mobilePush?.activityChanged(activity.snapshot().events)
        for connection in liveConnections() where connection.watchingActivity {
            connection.outbox.push(.event(.changed(topic: .activity, revision: revision)))
        }
    }
}

extension Server {
    /// Writes short text with the person's own coding agent, such as a commit message.
    public func writeText(instructions: String, input: String, directory: String) throws -> String {
        try AgentTextWriter(providers: agentProviders).write(instructions: instructions, input: input, directory: directory)
    }

    /// What a phone's push says about `event`: the agent's task, its repository and what happened.
    func pushMessage(_ event: AgentEvent) -> PushMessage? {
        let agent = activity.snapshot().agents.first { $0.session == event.session }
        let repository = try? catalog.repository(event.repository)
        let provider = event.provider == .unknown("terminal") ? "Terminal" : event.provider.displayName
        let task = agent?.title.map { String($0.prefix(120)) }
        let title = event.kind == .notification ? (event.title ?? task ?? provider) : (task ?? provider)
        let body = event.kind == .notification ? (event.body ?? event.kind.displayDescription)
            : "\(provider): \(event.kind.displayDescription)"
        // An agent pane's events offer answers from the notification; a terminal's don't.
        let category: String? = switch event.kind {
        case _ where event.provider == .unknown("terminal"): nil
        case .attention: "agent.approval"
        case .completed, .failed: "agent.finished"
        case .notification, .unknown: nil
        }
        let request = category == "agent.approval" ? pendingApproval(event.session) : nil
        return PushMessage(title: title, subtitle: repository?.name, body: body, server: info.server,
                           session: event.session, event: event.id, category: category, request: request)
    }

    /// The approval `session`'s agent waits on, the one its pane answers: its first
    /// unanswered approval that isn't a question.
    func pendingApproval(_ session: SessionId) -> String? {
        let snapshot = agents.queue.sync { agents.entries[session]?.snapshot }
        return snapshot.flatMap(Self.pendingApproval)
    }

    static func pendingApproval(in snapshot: AgentChatSnapshot) -> String? {
        snapshot.items.first { $0.kind == .approval && !$0.isComplete && $0.questionnaire == nil }?.id
    }
}

// MARK: - Contracts

extension Server: WorktreeCatalog {
    public func repositoryPath(_ id: RepositoryId) throws -> String {
        try catalog.repository(id).directory.rawValue
    }

    /// The folder an agent in `repository` works in, which must exist.
    func agentDirectory(_ repository: RepositoryId) throws -> String {
        let directory = try catalog.repository(repository).directory
        guard directory.isDirectory else { throw ServiceError(.badPath, "The agent's repository folder is unavailable") }
        return directory.rawValue
    }

    public var homeRepository: RepositoryId { catalog.homeId }

    public func repository(_ id: RepositoryId) throws -> RepositoryDescriptor {
        try catalog.repository(id)
    }

    public func children(of parent: RepositoryId) -> [RepositoryDescriptor] {
        catalog.children(of: parent)
    }

    public func addWorktreeRepository(_ repository: RepositoryDescriptor) throws {
        try catalog.addWorktree(repository)
    }

    public func endSessions(repository: RepositoryId, directory: String) throws {
        agents.close(repository: repository, directory: directory)
        let root = Catalog.canonical(directory)
        let targets = liveSessions().filter { info in
            let folder = Catalog.canonical(info.directory.rawValue)
            return info.repository == repository || folder == root || folder.hasPrefix(root + "/")
        }
        for info in targets { try endAndWait(info.id) }
    }

    public func removeWorktreeRepository(_ repository: RepositoryId) throws {
        operations.lock()
        defer { operations.unlock() }
        _ = try catalog.mutate(RepositoryIntent(mutation: .delete(repository)))
        try finishDeletions()
    }
}

extension Server: ServiceEvents {
    public func broadcast(_ event: EventBody) {
        for connection in liveConnections() where connection.isHandshaken {
            connection.outbox.push(.event(event))
        }
    }

    public func send(_ event: EventBody, to client: ClientId) {
        for connection in liveConnections() where connection.client.id == client {
            connection.outbox.push(.event(event))
        }
    }
}

extension Server: ConnectionAcceptor {
    public func accept(stream: ByteStream, origin: ConnectionOrigin) {
        serve(stream, origin: origin)
    }
}

extension Server: SessionOwnerDelegate {
    func sessionMetadataChanged(_ session: SessionId, _ metadata: SessionMetadata) {
        for connection in liveConnections() { connection.sessionMetadata(session, metadata) }
    }

    func sessionProgressChanged(_ session: SessionId, _ progress: SessionProgress) {
        for connection in liveConnections() { connection.sessionProgress(session, progress) }
    }

    func sessionFinished(_ owner: SessionOwner, reason: ExitReason, saved: Bool) {
        if let agent = owner.caller { AgentCallers.shared.unregister(owner.processID, agent: agent) }
        lifecycle.async { [self] in
            let id = owner.info.id
            catalog.recordExit(id, saved: saved)
            sessionLock.withLock { sessions[id] = nil }
            ServerLog.info("session ended: \(id) (\(reason))")
            let rows = agents.isJob(id) ? (try? archive.readScreen(id).rows) ?? [] : []
            agents.finishJob(id, reason: reason, output: rows.map { $0.runs.map(\.text).joined() }.joined(separator: "\n"))
            for connection in liveConnections() { connection.sessionEnded(id, reason: reason) }
            owner.signalFinished()
            // A stopping server's terminals keep their panes until it starts
            // again, which removes them before any app sees them.
            if reason != .serverStopped { removePanes(showing: id) }
        }
    }

    /// The terminal `session` ended: its panes close on every app.
    private func removePanes(showing session: SessionId) {
        do {
            try tabs.edit { TabReducer.removePanes(showing: session, in: &$0) }
        } catch {
            ServerLog.error("panes of session \(session) not removed: \(error)")
        }
    }
}
