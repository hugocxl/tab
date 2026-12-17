import Foundation
import Observation
import TabCommon
import TabConnection
import TabProtocol

/// One paired Mac as this app sees it: the connection, its repositories, its tabs
/// with this app's unconfirmed changes on top, and what its agents and
/// terminals are doing.
///
/// Tabs follow the desktop app's rules: every change goes through the same
/// `TabReducer` the server runs, shows at once, and is sent as a `TabIntent`
/// the server applies exactly once, even when a reconnect sends it again.
@MainActor
@Observable
public final class ServerModel: Identifiable {
    public enum Status: Equatable {
        case connecting
        case connected
        /// Lost or unreachable; retrying on its own after the backoff.
        case offline(String)
        /// The server refused this device; only pairing again helps.
        case needsPairing(String)
    }

    public nonisolated let id: ServerId
    public private(set) var server: PairedServer
    public private(set) var status: Status = .connecting {
        didSet {
            switch status {
            case .connected: settleConnectionWaiters(true)
            case .needsPairing: settleConnectionWaiters(false)
            case .connecting, .offline: break
            }
        }
    }
    public private(set) var home: RepositoryId?
    /// Repositories in catalog order.
    public private(set) var repositories: [RepositoryDescriptor] = []
    /// The server's tabs with this app's pending changes applied.
    public private(set) var board: TabBoard?
    public private(set) var activity = ActivitySnapshot(revision: 0)
    /// The server's coding agents, each account its own, with what their last checks found.
    /// Observed, so Settings and New Pane menus follow the providers the Mac
    /// checks, installs, updates, and turns on and off.
    public internal(set) var agentProviders: AgentProvidersState?
    /// Providers that agent panes this app opened start on, until their controllers take them.
    @ObservationIgnored var openingProviders: [SessionId: AgentProviderConfig] = [:]
    /// Callers waiting for the connection, such as a notification's action in the background.
    @ObservationIgnored private var connectionWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    public private(set) var metadata: [SessionId: SessionMetadata] = [:]
    public private(set) var progress: [SessionId: SessionProgress] = [:]
    /// Branch and base of repositories with open tabs; nil for a folder that isn't
    /// a repository. Until the server answers, what the cards showed last time.
    public private(set) var gitSummaries: [RepositoryId: GitSummary?] = [:]
    /// Repository icon file bytes, once found; until the server answers, the ones found last time.
    public private(set) var repositoryIcons: [RepositoryId: Data] = [:]
    /// Each project's settings, such as its name and whether it is archived; a project
    /// not read yet counts as not archived, so none vanish while the server connects.
    public internal(set) var projects: [ProjectId: ProjectConfig] = [:]
    /// Each project's memory and file lists with its settings, as last read.
    public internal(set) var projectSnapshots: [ProjectId: ProjectSnapshot] = [:]
    /// Each project's threads, as its thread list last said; archived projects' aren't read.
    public internal(set) var projectThreads: [ProjectId: [ProjectThread]] = [:]

    /// The colors this app draws terminals in, so programs that ask for them
    /// get the same answer. The server keeps them per connection.
    @ObservationIgnored public var terminalColors: TerminalColors? {
        didSet {
            guard terminalColors != oldValue, let terminalColors, let client else { return }
            Task { try? await client.setTerminalColors(terminalColors) }
        }
    }

    /// The live connection; nil while connecting or offline.
    @ObservationIgnored public private(set) var client: ServerClient?
    @ObservationIgnored private let store: PairedServerStore
    @ObservationIgnored private let clientId: ClientId
    @ObservationIgnored private var snapshot: TabsSnapshot?
    @ObservationIgnored private var pending: [TabIntent] = []
    @ObservationIgnored private var acknowledged: [OperationId: UInt64] = [:]
    /// Where this device receives push notifications; the Mac learns it on every connection.
    @ObservationIgnored public var pushRegistration: PushRegistration? {
        didSet { if pushRegistration != oldValue { sendPushRegistration() } }
    }
    @ObservationIgnored private var sending = false
    /// Terminal panes this app added, whose sessions it starts once the server keeps the pane.
    @ObservationIgnored private var panesToStart: [PaneId: TerminalStart] = [:]
    @ObservationIgnored private var starting: Set<PaneId> = []
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    /// The attempt under way, cancelled when another replaces it or the app leaves.
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var attemptStarted: Date?
    /// When the live connection was ready, to tell a working one that dropped from one that never held.
    @ObservationIgnored private var connectedAt: Date?
    /// Why the last connection gave up before it was ready, shown instead of its bare disconnect.
    @ObservationIgnored private var setupFailure: String?
    @ObservationIgnored private var probing = false
    @ObservationIgnored private var refreshingTabs = false
    @ObservationIgnored private var tabsDirty = false
    @ObservationIgnored private var active = false
    @ObservationIgnored private var terminals: [SessionId: TerminalController] = [:]
    @ObservationIgnored private var simulators: [PaneId: SimulatorController] = [:]
    @ObservationIgnored private var listingSimulators = false
    @ObservationIgnored private var simulatorsDirty = false
    // Observed, so cards that read a pane's chosen agent follow it from the moment the pane opens.
    private var agents: [SessionId: AgentChatController] = [:]
    /// Agent panes' unsent drafts, kept beside `servers.json` in this Mac's own folder.
    @ObservationIgnored private lazy var drafts = AgentDraftStore(
        directory: draftDirectory, legacyDirectory: draftDirectory.deletingLastPathComponent())
    @ObservationIgnored private let draftDirectory: URL
    /// How long a draft of a pane no longer on the board is kept.
    static let draftRetention: TimeInterval = 14 * 24 * 60 * 60
    @ObservationIgnored private var draftsPruned = false
    @ObservationIgnored private var gitRead: [RepositoryId: Date] = [:]
    @ObservationIgnored private var watchedRepository: RepositoryId?
    /// Repositories whose icon was read from Caches, looked for on the server, and found there, since launch.
    @ObservationIgnored private var iconsRead: Set<RepositoryId> = []
    @ObservationIgnored private var iconSearches: Set<RepositoryId> = []
    @ObservationIgnored private var iconsAnswered: Set<RepositoryId> = []
    @ObservationIgnored private let iconDirectory: URL?
    @ObservationIgnored private let memory: CardMemory
    /// Decides whether found icon bytes are an image of a size it's safe to decode.
    @ObservationIgnored public var isImage: @Sendable (Data) -> Bool = { SafeImage.isAcceptable($0) }
    /// Called when work in flight may have finished; see `hasWorkInFlight`.
    @ObservationIgnored var onWorkSettled: (() -> Void)?

    struct TerminalStart {
        var repository: RepositoryId
        var size: Size
    }

    /// `cacheDirectory` keeps what the cards showed last time; nil keeps nothing.
    public init(server: PairedServer, store: PairedServerStore, clientId: ClientId,
                cacheDirectory: URL? = ServerModel.defaultCacheDirectory) {
        id = server.id
        self.server = server
        self.store = store
        self.clientId = clientId
        draftDirectory = store.directory.appendingPathComponent("Drafts", isDirectory: true)
            .appendingPathComponent(server.id.description, isDirectory: true)
        let icons = cacheDirectory?.appendingPathComponent("RepositoryIcons", isDirectory: true)
        iconDirectory = icons?.appendingPathComponent(server.id.description, isDirectory: true)
        // Icons of older versions, kept in one folder for every Mac: found again.
        if let icons { Self.removeLooseFiles(in: icons) }
        memory = CardMemory(file: cacheDirectory?.appendingPathComponent("Cards", isDirectory: true)
            .appendingPathComponent("\(server.id.description).json"))
        gitSummaries = memory.gitSummaries
    }

    /// The app's Caches folder.
    public nonisolated static var defaultCacheDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    }

    /// Whether the server answers now; cards dim while it doesn't.
    public var isConnected: Bool { status == .connected }

    /// Deletes what the cards remembered of this Mac, its repositories'
    /// icons and its agent panes' drafts, once it is forgotten.
    public func forgetCache() {
        memory.erase()
        if let iconDirectory { try? FileManager.default.removeItem(at: iconDirectory) }
        try? FileManager.default.removeItem(at: draftDirectory)
    }

    /// Deletes `directory`'s files, leaving its folders.
    private static func removeLooseFiles(in directory: URL) {
        let items = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        for item in items where (try? item.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            try? FileManager.default.removeItem(at: item)
        }
    }

    // MARK: Connecting

    /// Connects, and keeps reconnecting until `suspend`.
    public func start() {
        guard !active else {
            // Back before the connection was let go: it may have died meanwhile.
            if client != nil {
                probeConnection()
            } else if connectTask == nil {
                retryNow()
            }
            return
        }
        active = true
        // Coming back often means another network: start over without the old backoff.
        failures = 0
        connect()
    }

    /// Drops the connection, as iOS does to a suspended app anyway.
    public func suspend() {
        active = false
        retryTask?.cancel()
        connectTask?.cancel()
        connectTask = nil
        attemptStarted = nil
        generation += 1
        client?.close()
        client = nil
        for terminal in terminals.values { terminal.connectionLost() }
        for agent in agents.values { agent.connectionLost() }
        for simulator in simulators.values { simulator.connectionLost() }
    }

    /// Changes and messages this app sent that the server hasn't taken yet,
    /// while a connection could still deliver them.
    var hasWorkInFlight: Bool {
        guard client != nil else { return false }
        return pending.contains { acknowledged[$0.operation] == nil } || refreshingTabs || !starting.isEmpty
            || agents.values.contains { $0.hasWorkInFlight }
    }

    /// Something in flight finished, or can't any more.
    func workMayHaveSettled() {
        guard !hasWorkInFlight else { return }
        onWorkSettled?()
    }

    /// Connects now instead of waiting out the backoff.
    public func retryNow() {
        guard active, client == nil else { return }
        failures = 0
        connect()
    }

    /// Pull to refresh: connects now when offline, else checks the connection
    /// and reads the catalog, tabs, activity and projects again.
    public func refresh() async {
        guard let client, status == .connected else {
            retryNow()
            _ = await connection(within: .seconds(8))
            return
        }
        probeConnection()
        guard (try? await readCatalog()) != nil, self.client === client else { return }
        async let tabsRead: Void = readTabs()
        async let activityRead: Void = readActivity()
        async let projectsRead: Void = readProjects()
        _ = try? await (tabsRead, activityRead, projectsRead)
        refreshAgentProviders()
    }

    /// The live connection, once ready within `timeout`; starts connecting
    /// when it isn't. For work outside a window, such as a notification's action.
    public func connection(within timeout: Duration) async -> ServerClient? {
        if status == .connected, let client { return client }
        start()
        if case .needsPairing = status { return nil }
        let id = UUID()
        let connected = await withCheckedContinuation { continuation in
            connectionWaiters[id] = continuation
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.connectionWaiters.removeValue(forKey: id)?.resume(returning: false)
            }
        }
        return connected ? client : nil
    }

    private func settleConnectionWaiters(_ connected: Bool) {
        let waiters = connectionWaiters.values
        connectionWaiters = [:]
        for waiter in waiters { waiter.resume(returning: connected) }
    }

    /// How long the server gets to answer a ping, or to send anything at
    /// all, before its connection counts as dead.
    static let probeTimeout: TimeInterval = 4

    /// The network changed: connects now if offline, and otherwise pings the
    /// server, replacing a connection the old network left dead rather than
    /// waiting for TCP to give up on it.
    public func networkChanged() {
        guard active else { return }
        guard client != nil, status == .connected else {
            // An attempt begun moments ago already uses the new network;
            // the monitor reports one change several times.
            if let attemptStarted, Date().timeIntervalSince(attemptStarted) < Self.freshAttempt { return }
            retryNow()
            return
        }
        probeConnection()
    }

    /// How young an attempt is when a network change leaves it running.
    static let freshAttempt: TimeInterval = 1

    /// Pings the server: a connection that answers gets interrupted messages
    /// sent again and terminals whose attach went unanswered attached again;
    /// one that doesn't is replaced. A slow answer on a link that is busy,
    /// such as with a long conversation on mobile data, is still an answer.
    func probeConnection() {
        guard let client, status == .connected, !probing else { return }
        probing = true
        Task {
            defer { probing = false }
            let answers = await client.answers(within: Self.probeTimeout)
            guard self.client === client else { return }
            if answers {
                for agent in agents.values { agent.resendInterrupted() }
                for terminal in terminals.values { terminal.connectionRestored(client) }
            } else {
                // Closing reports `disconnected`, which connects again.
                client.close()
            }
        }
    }

    private func connect() {
        retryTask?.cancel()
        // An attempt still trying the old network's addresses only holds this one up.
        connectTask?.cancel()
        connectTask = nil
        attemptStarted = nil
        generation += 1
        let attempt = generation
        if case .needsPairing = status { return }
        status = .connecting
        guard let token = store.token(for: server) else {
            status = .needsPairing("This device's pairing is missing. Pair again.")
            return
        }
        let server = server
        let clientId = clientId
        attemptStarted = Date()
        connectTask = Task {
            defer {
                if attempt == generation {
                    connectTask = nil
                    attemptStarted = nil
                }
            }
            do {
                let (client, host) = try await Connector.connect(server, token: token, clientId: clientId)
                guard attempt == generation, active else {
                    client.close()
                    return
                }
                connectTask = nil
                attemptStarted = nil
                store.remember(host: host, for: server.id)
                self.server.lastHost = host
                await connected(client, attempt: attempt)
            } catch let error as ConnectError {
                guard attempt == generation else { return }
                if error.recoverable {
                    scheduleRetry(error.localizedDescription)
                } else {
                    status = .needsPairing(error.localizedDescription)
                }
            } catch {
                guard attempt == generation else { return }
                scheduleRetry(String(describing: error))
            }
        }
    }

    private func scheduleRetry(_ reason: String) {
        status = .offline(reason)
        failures += 1
        guard active else { return }
        let delay = Self.retryDelay(afterFailures: failures)
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }

    /// 1, 2, 4, 8, 15 seconds: a phone moves between networks often and briefly.
    static func retryDelay(afterFailures failures: Int) -> TimeInterval {
        min(Double(1 << min(max(failures - 1, 0), 4)), 15)
    }

    /// How long a connection must have worked for its drop to count as a
    /// blip, reconnected at once, rather than one more failure in a row.
    static let stableConnection: TimeInterval = 10

    /// Whether a connection that dropped after `lasted` seconds connects
    /// again at once; one that never got ready, or kept dropping right
    /// away, waits out the backoff.
    static func reconnectsAtOnce(lasted: TimeInterval?) -> Bool {
        guard let lasted else { return false }
        return lasted >= stableConnection
    }

    private func connected(_ client: ServerClient, attempt: Int) async {
        self.client = client
        connectedAt = nil
        setupFailure = nil
        acknowledged = [:]
        let events = client.events
        Task { [weak self] in
            for await event in events {
                guard let self, attempt == self.generation else { return }
                self.handle(event, attempt: attempt)
            }
        }
        do {
            try await readCatalog()
            // Together, so a reconnect on a slow link is ready a round trip sooner.
            async let tabsRead: Void = readTabs()
            async let activityRead: Void = readActivity()
            async let projectsRead: Void = readProjects()
            _ = try await (tabsRead, activityRead, projectsRead)
        } catch {
            // Cut off, or the server failed to answer: a stale connection must not stay open either.
            if attempt == generation { setupFailure = (error as? ClientError)?.description ?? error.localizedDescription }
            client.close()
            return
        }
        guard attempt == generation else { return }
        status = .connected
        connectedAt = Date()
        gitRead = [:]
        refreshGit()
        if let watchedRepository { watchGit(watchedRepository) }
        if let terminalColors { try? await client.setTerminalColors(terminalColors) }
        sendIntents()
        sendPushRegistration()
        for terminal in terminals.values { terminal.connectionRestored(client) }
        for agent in agents.values { agent.connectionRestored(client) }
        for simulator in simulators.values { simulator.refresh() }
        refreshAgentProviders()
    }

    private func handle(_ event: ClientEvent, attempt: Int) {
        switch event {
        case .changed(let topic, _):
            switch topic {
            case .tabs: refreshTabs()
            case .catalog: Task { try? await readCatalog() }
            case .activity: Task { try? await readActivity() }
            case .simulators: listSimulators()
            case .agentProviders: refreshAgentProviders()
            case .projects:
                // Projects reach the phone as catalog entries, their agents' activity and their
                // settings: a project made, renamed, archived or changed on the Mac shows here once
                // all three are read again.
                Task {
                    try? await readCatalog()
                    try? await readActivity()
                    try? await readProjects()
                }
            case .sessions, .remoteAccess, .unknown: break
            }
        case .agentChatChanged(let session, let revision):
            agents[session]?.changed(revision: revision)
        case .sessionMetadata(let session, let value):
            metadata[session] = value
        case .progress(let session, let value):
            progress[session] = value
        case .sessionEnded(let session, _):
            metadata[session] = nil
            progress[session] = nil
        case .serverRestarting:
            client?.close()
        case .disconnected(let error):
            guard attempt == generation else { return }
            let lasted = status == .connected ? connectedAt.map { Date().timeIntervalSince($0) } : nil
            let reason = setupFailure ?? error.description
            client = nil
            connectedAt = nil
            setupFailure = nil
            for terminal in terminals.values { terminal.connectionLost() }
            for agent in agents.values { agent.connectionLost() }
            for simulator in simulators.values { simulator.connectionLost() }
            workMayHaveSettled()
            guard active else { return }
            // A connection that worked dropped, such as on a Wi-Fi blip: connect
            // again at once, so what was on its way goes again before anyone
            // notices. One the Mac keeps dropping right away backs off instead.
            if Self.reconnectsAtOnce(lasted: lasted) {
                failures = 0
                connect()
            } else {
                scheduleRetry(reason)
            }
        case .gitChanged(let repository):
            refreshGit(force: [repository])
        case .filesChanged, .branchCommandsFailed:
            break
        }
    }

    // MARK: Reading shared state

    func readCatalog() async throws {
        guard let client else { return }
        let page = try await client.catalog()
        home = page.home
        repositories = page.repositories
        memory.retain(repositories: Set(page.repositories.map(\.id)))
        materialize()
    }

    private func readProjects() async throws {
        guard let client else { return }
        guard case .list(let snapshots) = try await client.project(.list) else { return }
        applyProjectList(snapshots)
    }

    private func readActivity() async throws {
        guard let client else { return }
        let next = try await client.activity()
        if next.revision >= activity.revision || next.revision == 0 { activity = next }
    }

    /// Reads the tabs again; a burst of changes costs one read at a time.
    private func refreshTabs() {
        guard !refreshingTabs else {
            tabsDirty = true
            return
        }
        refreshingTabs = true
        Task {
            defer {
                refreshingTabs = false
                workMayHaveSettled()
            }
            repeat {
                tabsDirty = false
                try? await readTabs()
            } while tabsDirty
        }
    }

    private func readTabs() async throws {
        guard let client else { return }
        let next = try await client.tabs()
        if let snapshot, next.revision < snapshot.revision { return }
        let applied = Set(next.applied)
        let included = { [acknowledged] (intent: TabIntent) in
            applied.contains(intent.operation) || acknowledged[intent.operation].map { $0 <= next.revision } == true
        }
        for intent in pending where included(intent) { acknowledged[intent.operation] = nil }
        pending.removeAll(where: included)
        snapshot = next
        materialize()
        pruneDrafts()
        startConfirmedTerminals()
        syncReferences()
        refreshGit()
    }

    /// The board: the server's tabs, then every pending change, through the reducer.
    private func materialize() {
        guard let home else { return }
        var next = TabBoard(home: home, repositories: snapshot?.repositories ?? [])
        let known = Set(repositories.map(\.id))
        for intent in pending {
            _ = try? TabReducer.apply(intent.mutation, to: &next) { known.contains($0) }
        }
        board = next
        followSimulatorPanes()
    }

    /// Once a connection, deletes old drafts of agent panes the Mac closed.
    private func pruneDrafts() {
        guard !draftsPruned, let board else { return }
        draftsPruned = true
        let open = Set(board.repositories.flatMap(\.tabs).flatMap(\.panes).compactMap(\.content.activitySession))
        let cutoff = Date().addingTimeInterval(-Self.draftRetention)
        let drafts = drafts
        Task { await drafts.prune(keeping: open, savedBefore: cutoff) }
    }

    // MARK: Changing tabs

    /// Applies `mutation` here at once and queues it for the server.
    public func perform(_ mutation: TabMutation) throws {
        guard var next = board else { throw ConnectError.failed("Not connected to \(server.name) yet.") }
        let known = Set(repositories.map(\.id))
        try TabReducer.apply(mutation, to: &next) { known.contains($0) }
        pending.append(TabIntent(mutation: mutation))
        board = next
        followSimulatorPanes()
        sendIntents()
    }

    /// Sends waiting changes one at a time, oldest first.
    private func sendIntents() {
        guard !sending, let client, status == .connected else { return }
        guard let intent = pending.first(where: { acknowledged[$0.operation] == nil }) else { return }
        sending = true
        Task {
            defer {
                sending = false
                if self.client === client { sendIntents() }
                workMayHaveSettled()
            }
            do {
                let revision = try await client.mutateTabs(intent)
                acknowledged[intent.operation] = revision
            } catch let error as ClientError where error.serverCode != nil {
                // Another app changed the same tab first; the server's tabs win.
                pending.removeAll { $0.operation == intent.operation }
                materialize()
            } catch {
                return
            }
            refreshTabs()
        }
    }

    // MARK: Tabs and panes

    public func repository(_ id: RepositoryId) -> RepositoryDescriptor? { repositories.first { $0.id == id } }

    public func tab(_ id: TabId) -> (repository: RepositoryId, tab: Tab)? {
        guard let board else { return nil }
        for entry in board.repositories {
            if let tab = entry.tabs.first(where: { $0.id == id }) { return (entry.repository, tab) }
        }
        return nil
    }

    /// A new tab in Home showing one pane of `kind`.
    @discardableResult
    public func newTab(_ kind: MobilePaneKind, provider: AgentProviderConfig? = nil, size: Size) throws -> TabId {
        guard let home else { throw ConnectError.failed("Not connected to \(server.name) yet.") }
        return try newTab(kind, provider: provider, in: home, size: size)
    }

    /// A new tab after `repository`'s last one, showing one pane of `kind`. With
    /// `setup`, a terminal first types it, and an agent opens beside that
    /// terminal, as the desktop opens a new worktree. An agent starts on
    /// `provider`, one of `agentChoices`, else its kind's first.
    @discardableResult
    public func newTab(_ kind: MobilePaneKind, provider: AgentProviderConfig? = nil, in repository: RepositoryId,
                       setup: String? = nil, size: Size) throws -> TabId {
        let after = board?.repositories.first { $0.repository == repository }?.tabs.last?.id
        guard let setup else {
            let tab = Tab(pane: makePane(kind, repository: repository, size: size, provider: provider))
            try perform(.createTab(repository: repository, tab: tab, after: after))
            return tab.id
        }
        let terminal = makePane(.terminal, repository: repository, size: size, launch: TerminalLaunch(command: setup))
        let tab = Tab(pane: terminal)
        try perform(.createTab(repository: repository, tab: tab, after: after))
        if kind != .terminal {
            try perform(.insertPane(makePane(kind, repository: repository, size: size, provider: provider), anchor: terminal.id,
                                    edge: .right))
        }
        return tab.id
    }

    /// A pane of `kind` below `anchor` in `tab`, or the first tab of a
    /// repository that has none.
    @discardableResult
    public func newPane(_ kind: MobilePaneKind, provider: AgentProviderConfig? = nil, repository: RepositoryId,
                        beside anchor: PaneId?, edge: Direction = .down, size: Size) throws -> PaneId {
        let pane = makePane(kind, repository: repository, size: size, provider: provider)
        if let anchor {
            try perform(.insertPane(pane, anchor: anchor, edge: edge))
        } else {
            try perform(.createTab(repository: repository, tab: Tab(pane: pane), after: nil))
        }
        return pane.id
    }

    /// A pane beside `anchor` showing the agent conversation `session`, such as
    /// one continued from the agent's saved history.
    @discardableResult
    public func openAgent(_ session: SessionId, provider: AgentChatProvider, beside anchor: PaneId,
                          edge: Direction = .down) throws -> PaneId {
        let pane = Pane(content: .agent(session: session, provider: provider))
        try perform(.insertPane(pane, anchor: anchor, edge: edge))
        return pane.id
    }

    /// Records the simulator a simulator pane shows, on every device.
    public func setSimulator(_ pane: PaneId, _ simulator: SimulatorPane) throws {
        try perform(.updatePane(pane, content: .simulator(simulator)))
    }

    public func closePane(_ pane: PaneId) throws {
        try perform(.removePane(pane, keepSession: false))
    }

    public func closeTab(_ tab: TabId) throws {
        try perform(.closeTab(tab, keepSessions: false))
    }

    private func makePane(_ kind: MobilePaneKind, repository: RepositoryId, size: Size, launch: TerminalLaunch? = nil,
                          provider: AgentProviderConfig? = nil) -> Pane {
        switch kind {
        case .terminal:
            let pane = Pane(content: .terminal(session: nil), launch: launch)
            panesToStart[pane.id] = TerminalStart(repository: repository, size: size)
            return pane
        case .agent(let kind):
            let pane = Pane(content: .agent(session: SessionId(), provider: kind))
            prepare(pane, for: provider.flatMap { $0.kind == kind ? $0 : nil })
            return pane
        case .simulator:
            return Pane(content: .simulator(SimulatorPane()))
        }
    }

    /// Starts the terminals of panes this app added once the server keeps them.
    private func startConfirmedTerminals() {
        guard let client, let snapshot, !panesToStart.isEmpty else { return }
        for entry in snapshot.repositories {
            for pane in entry.tabs.flatMap(\.panes) {
                guard let start = panesToStart[pane.id], !starting.contains(pane.id) else { continue }
                guard case .terminal(nil) = pane.content else {
                    panesToStart[pane.id] = nil
                    continue
                }
                let directory = pane.launch?.directory ?? repository(entry.repository)?.directory ?? ServerPath("~")
                starting.insert(pane.id)
                let request = CreateSession(repository: start.repository, operation: pane.id.creationToken,
                                            directory: directory, size: start.size, pane: pane.id,
                                            input: pane.launch?.command)
                Task {
                    defer {
                        starting.remove(pane.id)
                        workMayHaveSettled()
                    }
                    do {
                        _ = try await client.createSession(request)
                        panesToStart[pane.id] = nil
                    } catch let error as ClientError where error.serverCode != nil {
                        panesToStart[pane.id] = nil
                    } catch {}
                    refreshTabs()
                }
            }
        }
    }

    /// Tells the server which terminals this app shows, so it sends their titles.
    private func syncReferences() {
        guard let client, let board else { return }
        let sessions = board.repositories.flatMap(\.tabs).flatMap(\.panes).compactMap(\.content.session)
        Task { try? await client.syncSessionReferences(owner: nil, revision: 0, sessions: sessions) }
    }

    // MARK: Git and icons

    /// Reads branch and base for repositories with open tabs: those not read in
    /// the last half minute, and `force`.
    func refreshGit(force: Set<RepositoryId> = []) {
        guard let client, let board else { return }
        let now = Date()
        let open = Set(board.repositories.filter { $0.repository != home && $0.tabs.contains { !$0.panes.isEmpty } }.map(\.repository))
        for repository in open where force.contains(repository) || gitRead[repository].map({ now.timeIntervalSince($0) > 30 }) ?? true {
            gitRead[repository] = now
            Task {
                guard case .summary(let summary)? = try? await client.git(GitRequest(repository: repository, action: .summary)) else {
                    return
                }
                memory.setGit(repository, summary)
                if gitSummaries[repository] != .some(summary) { gitSummaries[repository] = .some(summary) }
            }
        }
    }

    /// Follows `repository`'s working tree, so its branch updates while its tab shows.
    public func watchGit(_ repository: RepositoryId) {
        watchedRepository = repository
        guard let client, repository != home else { return }
        Task { _ = try? await client.git(GitRequest(repository: repository, action: .watch)) }
        refreshGit(force: [repository])
    }

    /// The repository's icon bytes. On first use, the icon found last time shows
    /// at once, and the server is asked again once connected.
    public func icon(_ repository: RepositoryId) -> Data? {
        let shown = repositoryIcons[repository]
        guard let target = self.repository(repository), !target.home else { return shown }
        let cache = iconDirectory?.appendingPathComponent(repository.description)
        if iconsRead.insert(repository).inserted, let cache {
            Task {
                // Unless the server answered first.
                guard !iconsAnswered.contains(repository), let cached = try? Data(contentsOf: cache), !cached.isEmpty else { return }
                repositoryIcons[repository] = cached
            }
        }
        guard let client, iconSearches.insert(repository).inserted else { return shown }
        let isImage = isImage
        Task {
            let found = await RepositoryIconFinder.find(client: client, repository: repository, isImage: isImage)
            guard self.client === client else {
                // Cut off; ask again on the next connection.
                iconSearches.remove(repository)
                return
            }
            if let cache {
                try? FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
                // An empty file remembers that there is none.
                try? (found ?? Data()).write(to: cache)
            }
            iconsAnswered.insert(repository)
            if repositoryIcons[repository] != found { repositoryIcons[repository] = found }
        }
        return shown
    }

    // MARK: Activity

    /// Tells the Mac where to push this device's notifications.
    private func sendPushRegistration() {
        guard let client, status == .connected, let pushRegistration else { return }
        Task { try? await client.registerPush(pushRegistration) }
    }

    /// The tab whose panes include `session`'s.
    public func card(showing session: SessionId) -> TabCard? {
        cards.first { card in card.tab.panes.contains { $0.content.activitySession == session } }
    }

    public func agentActivity(_ session: SessionId) -> AgentActivity? {
        activity.agents.first { $0.session == session }
    }

    public func markRead(sessions: Set<SessionId>) {
        let unread = activity.events.filter { !$0.read && sessions.contains($0.session) }.map(\.id)
        guard !unread.isEmpty, let client else { return }
        Task { try? await client.acknowledgeActivity(unread) }
    }

    // MARK: Panes' controllers

    /// The controller for a terminal session, shared by every view of it.
    public func terminal(_ session: SessionId) -> TerminalController {
        if let existing = terminals[session] { return existing }
        let controller = TerminalController(session: session, server: self)
        terminals[session] = controller
        return controller
    }

    /// The controller for an agent pane's chat.
    public func agent(_ session: SessionId, repository: RepositoryId, provider: AgentChatProvider) -> AgentChatController {
        if let existing = agents[session] { return existing }
        let controller = AgentChatController(session: session, repository: repository, provider: provider, server: self,
                                             drafts: drafts, providers: agentProviders)
        controller.openingProvider = openingProviders.removeValue(forKey: session)
        agents[session] = controller
        return controller
    }

    /// Reads the server's coding agents and their sign-ins for the agent panes' model
    /// pickers. Until it answers, the pickers list every kind.
    func refreshAgentProviders() {
        guard let client else { return }
        Task {
            guard let state = try? await client.agentProviders(), self.client === client else { return }
            agentProviders = state
            for agent in agents.values { agent.providersChanged(state) }
        }
    }

    /// The controller for a simulator pane, shared by every view of it.
    public func simulator(_ pane: PaneId, choice: SimulatorPane) -> SimulatorController {
        if let existing = simulators[pane] { return existing }
        let controller = SimulatorController(pane: pane, choice: choice, server: self)
        simulators[pane] = controller
        controller.refresh()
        return controller
    }

    /// Lists the server's simulators for every simulator pane: one request
    /// at a time, and a burst of changes costs one more.
    func listSimulators() {
        guard let client, !simulators.isEmpty else { return }
        guard !listingSimulators else {
            simulatorsDirty = true
            return
        }
        listingSimulators = true
        Task {
            defer { listingSimulators = false }
            repeat {
                simulatorsDirty = false
                do {
                    let list = try await client.listSimulators()
                    guard self.client === client else { return }
                    for simulator in simulators.values { simulator.listed(list) }
                } catch {
                    guard self.client === client else { return }
                    for simulator in simulators.values { simulator.fail(error) }
                }
            } while simulatorsDirty
        }
    }

    /// Tells simulator panes what the tabs now say they show.
    private func followSimulatorPanes() {
        guard !simulators.isEmpty, let board else { return }
        for pane in board.repositories.flatMap(\.tabs).flatMap(\.panes) {
            guard case .simulator(let choice) = pane.content else { continue }
            simulators[pane.id]?.paneChanged(choice)
        }
    }

    /// The open controller of an agent pane, if one is shown.
    /// What closing `panes` would stop: agents at work, and agents they run in
    /// the background. Panes this device hasn't opened count by their activity.
    public func workStopped(byClosing panes: Set<PaneId>) -> (agents: Int, background: Int) {
        let sessions = (board?.repositories ?? []).flatMap(\.tabs).flatMap(\.panes)
            .filter { panes.contains($0.id) }.compactMap(\.content.agentSession)
        var agents = 0
        var background = 0
        for session in sessions {
            if let controller = self.agents[session] {
                if controller.isBusy { agents += 1 }
                background += controller.runningSubagents.count
            } else if let state = agentActivity(session)?.state, state == .working || state == .blocked {
                agents += 1
            }
        }
        return (agents, background)
    }

    /// The controller of an agent pane this device shows, if any.
    public func agentController(_ session: SessionId) -> AgentChatController? { agents[session] }

    /// Drops controllers of panes no longer on the board.
    public func pruneControllers() {
        guard let board else { return }
        let contents = board.repositories.flatMap(\.tabs).flatMap(\.panes).map(\.content)
        let liveTerminals = Set(contents.compactMap(\.session))
        let liveAgents = Set(contents.compactMap(\.agentSession))
        for (session, terminal) in terminals where !liveTerminals.contains(session) {
            terminal.detach()
            terminals[session] = nil
        }
        for session in agents.keys where !liveAgents.contains(session) { agents[session] = nil }
        let liveSimulators = Set(board.repositories.flatMap(\.tabs).flatMap(\.panes).filter {
            if case .simulator = $0.content { return true }
            return false
        }.map(\.id))
        for (pane, simulator) in simulators where !liveSimulators.contains(pane) {
            simulator.close()
            simulators[pane] = nil
        }
    }
}

/// The pane kinds this app opens.
public enum MobilePaneKind: Hashable, Sendable {
    case terminal
    case agent(AgentChatProvider)
    /// A simulator pane, which then lists the server's simulators to choose one.
    case simulator
}
