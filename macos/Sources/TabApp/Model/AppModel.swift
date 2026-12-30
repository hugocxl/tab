import AppKit
import Combine
import TabClient
import TabCore
import TabProtocol

/// What changed in the model, so views redraw only what depends on it.
public enum ModelChange: Hashable, Sendable {
    /// Repositories, tabs, panes, focus or workspaces.
    case state
    /// Connections, activity, Git metadata: what cards and banners show.
    case activity
    /// Settings, keymap or appearance.
    case settings
    /// The right panel opened, closed or changed width.
    case panel
    /// The local server changed mobile pairing or access.
    case remoteAccess
}

/// The window's UI, as the model needs it: dialogs, the palette, toasts.
@MainActor
public protocol AppPresenter: AnyObject {
    var window: NSWindow? { get }
    /// The pane split canvas size in points, when laid out.
    var workspaceViewport: CGSize? { get }
    /// A palette or confirmation covers the terminal the user was viewing.
    var terminalActivityObscured: Bool { get }
    /// Asks a question as a sheet; the answer is whether the user confirmed.
    func confirm(title: String, message: String, confirm: String, destructive: Bool) async -> Bool
    /// Shows `message` among the window's notices for a few seconds.
    func showToast(_ message: String, style: Toast.Style)
    /// Add Repository on another computer: its folder browser.
    func showRemoteFolderBrowser(_ server: ServerId)
    func bringToFront()
}

extension AppPresenter {
    public var workspaceViewport: CGSize? { nil }
    public var terminalActivityObscured: Bool { false }

    public func showToast(_ message: String, error: Bool) {
        showToast(message, style: error ? .error : .info)
    }
}

/// Git facts the sidebar cards show.
public struct GitInfo: Equatable, Sendable {
    public var summary: GitSummary?
    public var pullRequest: UInt64?
    public var isRepository: Bool { summary != nil }
}

/// A worktree currently being created on the server.
public struct WorktreeCreation: Identifiable, Equatable, Sendable {
    static let placeholderName = "New worktree"

    public let id: UUID
    public let parent: RepositoryId
    public var name: String
    public var branch: String?
    public var base: String?
    public var pullRequest: UInt64?
    public var opening: PaneKind?
    public var status: String

    public init(id: UUID = UUID(), parent: RepositoryId, name: String, branch: String? = nil,
                base: String? = nil, pullRequest: UInt64? = nil, opening: PaneKind? = nil,
                status: String = "Creating worktree…") {
        self.id = id
        self.parent = parent
        self.name = name
        self.branch = branch
        self.base = base
        self.pullRequest = pullRequest
        self.opening = opening
        self.status = status
    }
}

/// The app's state and its connections to servers. Views observe
/// `changes`; every mutation goes through the model, which saves
/// `state.json` shortly after and keeps the servers in step.
@MainActor
public final class AppModel {
    public let dirs: TabDirs
    public let theme: AppTheme
    public let panes = PaneRegistry()

    public internal(set) var settings: Settings
    public private(set) var terminalSettings: TerminalSettings
    public internal(set) var state: AppState
    /// Problems found while loading, shown once the window is up.
    public private(set) var loadProblems: [String] = []

    /// Coalesced change notifications, at most one per run loop turn.
    public let changes = PassthroughSubject<Set<ModelChange>, Never>()

    public weak var presenter: AppPresenter?
    /// Current split canvas size in points, for content-aware pane composition.
    var paneViewport: PaneComposition.Viewport? {
        guard let size = presenter?.workspaceViewport, size.width > 0, size.height > 0 else { return nil }
        return PaneComposition.Viewport(width: Double(size.width), height: Double(size.height))
    }
    /// Browser profiles, their data stores and the live browser panes.
    public let browserProfiles: BrowserProfiles
    /// Runs `tab browser` commands.
    public private(set) lazy var browserAutomation = BrowserAutomation(host: self)
    /// Opens Settings, on a page when given; set by the window.
    public var showSettingsAction: ((SettingsCategory?) -> Void)?
    /// Opens Settings › Agents on a computer's providers with the Add Provider dialog.
    public var addAgentProviderAction: ((ServerId) -> Void)?
    /// A server said its coding agents, or what its checks found of them, changed.
    public var agentProvidersChangedAction: ((ServerId) -> Void)?
    /// Opens Settings › Agents on a computer's providers, or on one provider's page.
    public var showAgentProvidersAction: ((ServerId, String?) -> Void)?
    /// Readies a hidden tab's panes; set by the window.
    var prepareTabAction: ((TabId) -> Void)?
    var repositoryHosts: [RepositoryId: RepositoryHost] = [:]
    /// Makes the right panel's content; set by the panels module.
    public var rightPanelFactory: RightPanelFactory?

    /// The sidebar's name filter. Not saved.
    public var nameFilter = "" {
        didSet { if nameFilter != oldValue { notify(.state) } }
    }

    /// Git facts by repository, filled by the side connections.
    public internal(set) var git: [RepositoryId: GitInfo] = [:]
    var connections: [ServerId: ServerConnection] = [:]
    /// The proxies remote tabs' browser panes load pages through, by server.
    var browserProxies: [ServerId: ServerProxy] = [:]
    /// Browser panes closed since launch, for Reopen Closed Browser.
    var closedBrowsers: [ClosedBrowser] = []
    /// Ports of remote servers reachable on this Mac's loopback, by server and remote port.
    var portForwards: [ServerId: [UInt16: PortForwarder]] = [:]
    var navigation = NavigationHistory()
    var creating: Set<PaneId> = []
    var replaying: Set<ServerId> = []
    /// Servers whose tab changes are being sent now.
    var sendingTabs: Set<ServerId> = []
    var shownPanes: Set<PaneId> = []
    var deliveredNotifications: [ServerId: Set<UInt64>] = [:]
    /// Server starts whose unclean predecessor was already reported, by instance.
    var reportedUncleanStops: Set<UInt64> = []
    var gitRefreshing: Set<RepositoryId> = []
    /// The repository whose working tree the shell watches, and on which side
    /// connection.
    var gitWatch: (repository: RepositoryId, connection: ObjectIdentifier)?
    var rightPanels: [String: RightPanelContent] = [:]
    /// The right panel to give the keyboard once the shell shows it.
    var rightPanelAwaitingFocus: String?
    /// Whether the right sidebar is open showing its empty state (no plugins installed).
    var rightSidebarShowingEmpty = false
    /// Installed and active plugins, loaded lazily on demand.
    public private(set) lazy var plugins = PluginManager(model: self)
    var editorLocations: [PaneId: (line: Int, column: Int)] = [:]
    /// The modifiers held long enough to show shortcut numbers in the
    /// sidebar, or `nil`.
    public var shortcutHints: ChordModifiers? {
        didSet { if shortcutHints != oldValue { notify(.state) } }
    }
    /// Worktrees currently being created on the server.
    public internal(set) var worktreeCreations: [WorktreeCreation] = []
    /// The in-progress worktree creation currently shown in the workspace.
    public internal(set) var selectedWorktreeCreation: UUID?
    /// Worktree repositories being removed.
    public internal(set) var worktreeRemovals: Set<RepositoryId> = []
    /// What each server last said of its projects, by id.
    public internal(set) var projects: [ProjectId: ProjectSnapshot] = [:]
    /// Each project's threads, newest first, once read.
    public internal(set) var projectThreads: [ProjectId: [ProjectThread]] = [:]
    /// The projects reads underway, by server, and those a change made stale meanwhile, so a
    /// burst of changes costs one read at a time.
    var projectsRefreshTasks: [ServerId: Task<Void, Error>] = [:]
    var projectsRefreshAgain: Set<ServerId> = []
    /// Each server's projects as it last sent them, which the next read adds its changes to.
    var projectSyncs: [ServerId: ProjectSyncState] = [:]
    /// Worktrees with a removal or close underway, from its first question
    /// on, so a second click doesn't start another.
    var pendingWorktreeRemovals: Set<RepositoryId> = []
    let connectorOverride: ((ServerId, ServerEntry?) -> ServerConnector?)?
    /// The app's proxy from `proxy.json`.
    public let proxy: ProxyModel
    let askpass: AskpassServer
    /// Remote Servers: entries, statuses, passwords, installs.
    public private(set) lazy var remoteServers = RemoteServersModel(entries: settings.servers, askpass: askpass, host: self)
    /// The host menu, the Remote Servers settings page and its dialogs.
    public private(set) lazy var remoteController = RemoteServersController(model: remoteServers)
    public private(set) lazy var proxyController = ProxyController(model: proxy, host: self)
    /// AI commit and pull request actions.
    /// Updates from GitHub Releases.
    public private(set) lazy var updater = UpdaterController(host: self, dirs: dirs, settings: settings.updates,
                                                             configuration: proxy.sessionConfiguration(),
                                                             quietRelaunch: launchedQuietly)
    /// This launch relaunched into an update the person didn't start; set
    /// before anything reads `updater`.
    public var launchedQuietly = false
    /// Icons of this computer's repository folders, by path.
    public let iconCache = RepositoryIconCache()
    /// Icons of other computers' repositories, by repository id.
    public private(set) lazy var remoteIconCache = RepositoryIconCache { [weak self] key in
        guard let repository = RepositoryId(string: key), let side = await self?.sideClient(for: repository) else { return .unavailable }
        return await AppModel.findRemoteIcon(side: side, repository: repository)
    }
    /// What the sidebar showed last time, drawn until live values arrive.
    let sidebarMemory: SidebarMemory
    /// Remote Homes asked for before their server's catalog arrived.
    var pendingRemoteHomes: Set<ServerId> = []
    /// What each remote server said it runs on, kept while offline.
    var serverMachines: [ServerId: MachineInfo] = [:]
    /// `user@host` as this Mac's SSH config resolves each server, by destination.
    var resolvedAddresses: [String: String] = [:]
    /// The description each server last got, so it is sent only on change.
    var describedInfrastructure: [ServerId: Infrastructure] = [:]
    /// Terminals on this computer's server, for the updater.
    var localSessionCount = 0 {
        didSet { if localSessionCount != oldValue { notify(.activity) } }
    }
    let notifier: Notifier
    var windowActive = true
    /// Font overrides belong to panes and survive app and server restarts.
    var terminalFontSizes: [String: Double] = [:]
    private var themeObservations: Set<AnyCancellable> = []

    private var pending: Set<ModelChange> = []
    private var flushScheduled = false
    private var saveWork: DispatchWorkItem?
    /// Writes `state.json` in order, off the main thread.
    private let stateWriter = DispatchQueue(label: "Tab.state", qos: .utility)
    private var appearanceSaveWork: DispatchWorkItem?
    var referencesWork: DispatchWorkItem?
    private var savedAppearance: Appearance

    /// Loads the profile: a waiting backup first, then settings, terminal
    /// settings and `state.json`. A file that does not load keeps the
    /// defaults and is reported.
    public init(
        dirs: TabDirs,
        theme: AppTheme? = nil,
        notifier: Notifier? = nil,
        connectorFactory: ((ServerId, ServerEntry?) -> ServerConnector?)? = nil
    ) {
        self.dirs = dirs
        let theme = theme ?? .shared
        self.theme = theme
        browserProfiles = BrowserProfiles(dirs: dirs)
        var problems: [String] = []
        do {
            try BackupArchive.applyPending(in: dirs) { imported, current in
                try BackupStateMerge.merge(imported: imported, current: current)
            }
        } catch {
            problems.append("Could not restore the backup: \(error.localizedDescription)")
        }
        var settings: Settings
        do {
            settings = try Settings.load(dirs.settings)
        } catch {
            settings = Settings()
            problems.append("settings.json: \(error)")
        }
        do {
            terminalSettings = try TerminalSettings.load(dirs.terminalSettings)
        } catch {
            terminalSettings = TerminalSettings()
            problems.append("terminal.json: \(error)")
        }
        var state: AppState
        do {
            state = try AppStateStore.load(dirs.state)
        } catch {
            problems.append("\(error)")
            state = (try? AppState.bootstrap()) ?? Self.emergencyState()
        }
        for server in Set(state.repositories.map(\.serverId)) where !server.isLocal {
            state.forgetRemoteStatuses(server)
        }
        self.settings = settings
        savedAppearance = settings.appearance
        self.state = state
        sidebarMemory = SidebarMemory(file: dirs.sidebarCache)
        if let data = try? Data(contentsOf: dirs.state),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let sizes = root["terminalFontSizes"] as? [String: Double] {
            terminalFontSizes = sizes.filter { $0.value.isFinite && (1...256).contains($0.value) }
        }
        loadProblems = problems
        self.notifier = notifier ?? Notifier()
        connectorOverride = connectorFactory
        proxy = ProxyModel(file: dirs.proxy)
        askpass = AskpassServer(socket: dirs.root.appendingPathComponent("askpass.sock"))
        theme.setInterface(settings.appearance)
        theme.setThemes(dark: settings.appearance.darkTheme, light: settings.appearance.lightTheme)
        self.notifier.model = self
        panes.register(.terminal) { TerminalPane(context: $0) }
        panes.register(.agent) { AgentPaneController(context: $0) }
        AgentLinkFavicon.shared.policy = { [weak self] in self?.settings.agents.remoteImages ?? AgentSettings().remoteImages }
        registerNativeContent()
        plugins.loadInstalled()
        browserProfiles.defaultProfileId = settings.browser.defaultProfile
        browserProfiles.notify = { [weak self] message, isError in self?.presenter?.showToast(message, error: isError) }
        browserProfiles.proxy = { [weak self] server in self?.browserProxy(server)?.configuration }
        browserProfiles.remoteServers = { [weak self] in self?.settings.servers.filter(\.isTabServer).map(\.id) ?? [] }
        for cache in [iconCache, remoteIconCache] {
            cache.onChange = { [weak self] _ in self?.notify(.activity) }
            cache.remembered = { [weak self] key in self?.sidebarMemory.iconPNG(key) }
            cache.onLookedUp = { [weak self] key, png in self?.sidebarMemory.setIcon(key, png: png) }
        }
        recordNavigation()
        let iconKeys = repositoryIconKeys()
        sidebarMemory.retain(repositories: Set(state.repositories.map(\.id)))
        sidebarMemory.retain(iconKeys: iconKeys.local.union(iconKeys.remote))
        Publishers.Merge3(theme.$palette.dropFirst().map { _ in () }, theme.$interface.dropFirst().map { _ in () }, theme.$accessibility.dropFirst().map { _ in () }).sink { [weak self] _ in
            DispatchQueue.main.async { [weak self] in self?.refreshTerminalAppearance() }
        }.store(in: &themeObservations)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification).sink { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for (server, connection) in self.connections where !server.isLocal {
                    connection.probe()
                }
            }
        }.store(in: &themeObservations)
    }

    private static func emergencyState() -> AppState {
        // `bootstrap` only fails without a home folder; decode a minimal one.
        let home = RepositoryId()
        let json = """
        {"version":1,"repositories":[{"id":"\(home)","home":true,"name":"Home","serverId":"\(ServerId.local)","directory":"/","tabs":[]}],"window":{"currentRepository":"\(home)"}}
        """
        return (try? AppStateStore.decode(Data(json.utf8)))!
    }

    // MARK: Starting

    /// Connects this computer's server and every remote server, and starts
    /// following activity.
    public func start() {
        connection(.local)?.start()
        startServers()
        startIntegrations()
        notifier.start()
        syncVisible()
    }

    // MARK: Reading

    public var appearance: Appearance { settings.appearance }
    public var currentRepository: Repository { state.currentRepository }
    public var activePane: PaneId? { state.window.activePane }

    /// The tab the window shows for the current repository.
    public var activeTab: Tab? {
        let repository = currentRepository
        let selected = state.window.selectedTab[repository.id]
        return repository.tabs.first { $0.id == selected } ?? repository.tabs.first
    }

    /// The in-progress worktree creation currently on screen, if any.
    public var activeWorktreeCreation: WorktreeCreation? {
        guard let id = selectedWorktreeCreation else { return nil }
        return worktreeCreations.first { $0.id == id }
    }

    /// Shows an in-progress worktree creation in the workspace.
    public func selectWorktreeCreation(_ id: UUID) {
        guard worktreeCreations.contains(where: { $0.id == id }) else { return }
        guard selectedWorktreeCreation != id else { return }
        selectedWorktreeCreation = id
        syncVisible()
        notify(.state)
    }

    /// Leaves an in-progress worktree creation view for the current tab.
    func clearSelectedWorktreeCreation() {
        guard selectedWorktreeCreation != nil else { return }
        selectedWorktreeCreation = nil
        syncVisible()
        notify(.state)
    }

    /// The panes on screen now.
    public var visiblePanes: [PaneId] {
        activeWorktreeCreation == nil ? (activeTab?.visiblePanes ?? []) : []
    }

    /// The main connection of `repository`'s server.
    public func client(for repository: RepositoryId) -> ServerAPI? {
        guard let server = state.repositoryServer(repository) else { return nil }
        return connections[server]?.main
    }

    /// The side connection of `repository`'s server, for Git, files, search and
    /// uploads.
    public func sideClient(for repository: RepositoryId) -> ServerAPI? {
        guard let server = state.repositoryServer(repository) else { return nil }
        return connections[server]?.side
    }

    public func connectionState(_ server: ServerId) -> ConnectionState {
        connections[server]?.state ?? .idle
    }

    /// The name a repository goes by: another computer's Home by its server.
    public func title(of repository: Repository) -> String {
        listingBuilder().title(repository)
    }

    /// The server entry's name, for remote repositories.
    public func serverName(_ server: ServerId) -> String? {
        server.isLocal ? nil : settings.server(server)?.name
    }

    func listingBuilder() -> SidebarListingBuilder {
        SidebarListingBuilder(
            state: state, appearance: appearance, servers: settings.servers, query: nameFilter,
            gitRepositories: Set(state.repositories.map(\.id).filter { shownGit($0)?.isRepository ?? false }),
            projectSnapshots: projects
        )
    }

    /// The Git facts to show for `repository`: the live ones once known, else
    /// those remembered from the last launch. Decisions use `git`.
    public func shownGit(_ repository: RepositoryId) -> GitInfo? {
        git[repository] ?? sidebarMemory.git(repository)
    }

    /// What the sidebar lists now.
    public var sidebarListing: SidebarListing { listingBuilder().build() }

    // MARK: Changing

    /// Applies `change` to a copy of the state and keeps it when it
    /// succeeds; a refused change is reported and nothing changes.
    @discardableResult
    public func edit(_ change: (inout AppState) throws -> Void) -> Bool {
        var next = state
        do {
            try change(&next)
        } catch {
            report(error)
            return false
        }
        guard next != state else { return true }
        state = next
        stateDidChange()
        return true
    }

    func stateDidChange() {
        proxy.retainChoices(for: Set(state.repositories.flatMap(\.tabs).flatMap(\.panes).map(\.id)))
        scheduleSave()
        scheduleReferenceSync()
        replayAllIntents()
        sendAllTabIntents()
        recordNavigation()
        clearUnreferencedNotifications()
        syncVisible()
        syncGitWatch()
        notify(.state)
    }

    /// Queues a notification of `change` for the end of this run loop turn.
    public func notify(_ change: ModelChange) {
        pending.insert(change)
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.flushChanges() }
        }
    }

    private func flushChanges() {
        flushScheduled = false
        let changed = pending
        pending = []
        if !changed.isDisjoint(with: [.activity, .state, .settings]) { updateDockBadge() }
        if !changed.isEmpty { changes.send(changed) }
    }

    /// Shows a problem in the window.
    public func report(_ error: Error) {
        report((error as? LocalizedError)?.errorDescription ?? "\(error)")
    }

    public func report(_ message: String) {
        Log.app.error("\(message, privacy: .public)")
        presenter?.showToast(message, error: true)
    }

    // MARK: Saving

    func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.saveInBackground() }
        }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// Writes `state.json` and Appearance changes not yet saved now, such as
    /// when quitting.
    public func saveNow() {
        saveAppearanceNow()
        saveWork?.cancel()
        saveWork = nil
        let (state, fontSizes, url) = stateToSave()
        do {
            try stateWriter.sync { try Self.writeState(state, fontSizes: fontSizes, to: url) }
        } catch {
            report(error)
        }
    }

    /// Writes `state.json` off the main thread: encoding it and making the
    /// write durable would stall the window right after a tab switch.
    private func saveInBackground() {
        saveWork = nil
        let (state, fontSizes, url) = stateToSave()
        stateWriter.async { [weak self] in
            do {
                try Self.writeState(state, fontSizes: fontSizes, to: url)
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.report(message) } }
            }
        }
    }

    private func stateToSave() -> (AppState, [String: Double], URL) {
        let ids = Set(state.repositories.flatMap(\.tabs).flatMap(\.panes).map { $0.id.description })
        terminalFontSizes = terminalFontSizes.filter { ids.contains($0.key) }
        return (state, terminalFontSizes, dirs.state)
    }

    private nonisolated static func writeState(_ state: AppState, fontSizes: [String: Double], to url: URL) throws {
        let encoded = try AppStateStore.encode(state)
        var root = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] ?? [:]
        root["terminalFontSizes"] = fontSizes
        try AtomicFile.write(JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .prettyPrinted]), to: url)
    }

    /// Saves what changed in Appearance, keeping edits made elsewhere.
    public func updateAppearance(_ change: (inout Appearance) -> Void) {
        var appearance = settings.appearance
        change(&appearance)
        guard appearance != settings.appearance else { return }
        settings.appearance = appearance
        appearanceSaveWork?.cancel()
        appearanceSaveWork = nil
        do {
            let saved = try appearance.saveChanges(since: savedAppearance, to: dirs.settings)
            settings.appearance = saved
            savedAppearance = saved
        } catch {
            report(error)
        }
        theme.setInterface(settings.appearance)
        theme.setThemes(dark: settings.appearance.darkTheme, light: settings.appearance.lightTheme)
        notify(.settings)
        notify(.state)
    }

    /// Writes Appearance changed only in memory, such as the recent
    /// repositories, a moment after the last change.
    func scheduleAppearanceSave() {
        appearanceSaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.saveAppearanceNow() }
        }
        appearanceSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func saveAppearanceNow() {
        appearanceSaveWork?.cancel()
        appearanceSaveWork = nil
        guard settings.appearance != savedAppearance else { return }
        do {
            let saved = try settings.appearance.saveChanges(since: savedAppearance, to: dirs.settings)
            savedAppearance = saved
            // Edits made elsewhere meanwhile come back with the save.
            guard saved != settings.appearance else { return }
            settings.appearance = saved
            theme.setInterface(saved)
            theme.setThemes(dark: saved.darkTheme, light: saved.lightTheme)
            notify(.settings)
            notify(.state)
        } catch {
            report(error)
        }
    }

    /// Settings changed elsewhere, such as in the Settings window.
    public func apply(settings: Settings) {
        let servers = self.settings.servers
        let showsSidebar = !appearance.sidebarExpanded && settings.appearance.sidebarExpanded
        let saved = settings.appearance
        var settings = settings
        if appearanceSaveWork != nil {
            // Recent repositories not written yet stay, and are written as planned.
            settings.appearance.repositoryRecent = self.settings.appearance.repositoryRecent
            settings.appearance.worktreeRecent = self.settings.appearance.worktreeRecent
        }
        self.settings = settings
        // Showing the sidebar restores an expanded pane, as toggling it does.
        if showsSidebar, activeTab?.zoomed != nil { toggleZoom() }
        browserProfiles.defaultProfileId = settings.browser.defaultProfile
        for controller in browserProfiles.panes.all { controller.apply(settings: settings.browser) }
        updater.setSettings(settings.updates)
        savedAppearance = saved
        theme.setInterface(settings.appearance)
        theme.setThemes(dark: settings.appearance.darkTheme, light: settings.appearance.lightTheme)
        if servers != settings.servers {
            serversDidChange(old: servers)
            remoteServers.sync(settings.servers)
        }
        for (_, controller) in panes.all {
            (controller as? TerminalPane)?.apply(settings: terminalSettings)
        }
        plugins.dispatchSettingsChanged(settings)
        notify(.settings)
        notify(.state)
    }

    /// Applies new terminal settings to every terminal.
    public func apply(terminalSettings: TerminalSettings) {
        if self.terminalSettings.fontSize != terminalSettings.fontSize {
            terminalFontSizes.removeAll()
            scheduleSave()
        }
        self.terminalSettings = terminalSettings
        notify(.settings)
        for (_, controller) in panes.all {
            (controller as? TerminalPane)?.apply(settings: terminalSettings)
        }
    }

    /// Refreshes terminal colors after the theme changes.
    private func refreshTerminalAppearance() {
        for (_, controller) in panes.all {
            (controller as? TerminalPane)?.apply(settings: terminalSettings)
        }
        notify(.settings)
    }

    // MARK: Visibility

    /// Shows and hides pane contents to match the window, attaching the
    /// terminals on screen and detaching the rest.
    func syncVisible() {
        let allPanes = Set(state.repositories.flatMap(\.tabs).flatMap(\.panes).map(\.id))
        panes.retain(allPanes)
        // A pane a plugin shows in its own window is on screen too.
        let visible = Set(visiblePanes).union(floatingPanes.intersection(allPanes))
        for pane in shownPanes.subtracting(visible) {
            panes.controller(for: pane)?.didHide()
        }
        let appeared = visible.subtracting(shownPanes)
        shownPanes = visible
        for pane in appeared {
            controller(for: pane)?.didShow()
        }
        for pane in visible {
            (panes.controller(for: pane) as? TerminalPane)?.refresh()
            (panes.controller(for: pane) as? AgentPaneController)?.refresh()
        }
        createMissingSessions()
        acknowledgeFocusedActivity()
    }

    /// The controller for a pane in the current state, made if needed.
    public func controller(for pane: PaneId) -> PaneContentController? {
        guard let found = state.pane(pane), let repositoryId = state.paneRepository(pane),
              let repository = state.repository(repositoryId) else { return nil }
        return panes.controller(for: PaneContext(pane: found, repository: repository, model: self))
    }

    // MARK: Navigation

    func recordNavigation() {
        let repository = currentRepository
        let tab = repository.home ? state.window.selectedTab[repository.id] : nil
        navigation.record(NavigationHistory.Location(repository: repository.id, tab: tab))
    }

    /// Goes back or forward to the last repository or Home terminal shown.
    public func navigate(forward: Bool) {
        if !forward, selectedWorktreeCreation != nil {
            clearSelectedWorktreeCreation()
            return
        }
        let live: (NavigationHistory.Location) -> Bool = { [state] location in
            guard let repository = state.repository(location.repository), repository.status == .available else { return false }
            guard let tab = location.tab else { return true }
            return repository.tabs.contains { $0.id == tab }
        }
        guard let (index, location) = navigation.target(forward: forward, live: live) else { return }
        clearSelectedWorktreeCreation()
        navigation.commit(index)
        edit { state in
            if let tab = location.tab {
                try state.selectTab(location.repository, tab)
            } else {
                try state.selectRepository(location.repository)
            }
        }
    }

    // MARK: Window

    public func saveWindowFrame(_ frame: NSRect) {
        let bounds = WindowBounds(x: frame.origin.x, y: frame.origin.y, width: frame.width, height: frame.height)
        guard state.window.bounds != bounds else { return }
        edit { try $0.setWindowBounds(bounds) }
    }

    /// Rechecks missing repository folders when returning to the app.
    public func windowDidChangeActive(_ active: Bool) {
        windowActive = active
        if active {
            acknowledgeFocusedActivity()
            edit { $0.refreshRepositoryStatuses() }
            for pane in visiblePanes { (panes.controller(for: pane) as? TerminalPane)?.session?.reclaimSize() }
        }
    }
}
