import Foundation

/// The app's repositories, workspaces and window state, saved as `state.json`.
/// Every change keeps it valid: Home first, layouts matching their panes,
/// focus inside the selected tab.
///
/// Each server keeps its repositories' tabs. `Repository.tabs` shows them: the
/// server's last word with this app's changes still on their way on top,
/// and this app's own titles and zoom. Every non-Home repository has zero or
/// one tab holding its split layout; Home keeps one tab per card.
public struct AppState: Codable, Equatable, Sendable {
    /// The state format this build writes.
    public static let currentVersion = 1

    public var agentComposerDefaults: AgentComposerPreferences?
    public internal(set) var agentComposerDrafts: [PaneId: AgentComposerPreferences] = [:]
    var servers: [ServerId: ServerState]
    /// The titles panes reported here, such as a terminal's or a page's.
    var paneTitles: [PaneId: String]
    /// Servers whose tabs can't change now: they are offline.
    var readOnlyServers: Set<ServerId> = []
    public private(set) var version: Int
    public internal(set) var repositories: [Repository]
    public internal(set) var workspaces: [Workspace]
    public internal(set) var window: WindowState

    enum CodingKeys: String, CodingKey {
        case agentComposerDefaults, agentComposerDrafts, servers, paneTitles, version, workspaces, window, repositories
    }

    /// A fresh state: just this computer's Home.
    public static func bootstrap() throws -> AppState {
        let home = try newHome(directory: homeDirectory())
        return AppState(
            servers: [:],
            paneTitles: [:],
            version: currentVersion,
            repositories: [home],
            workspaces: [],
            window: WindowState(currentRepository: home.id)
        )
    }

    private init(
        servers: [ServerId: ServerState],
        paneTitles: [PaneId: String],
        version: Int,
        repositories: [Repository],
        workspaces: [Workspace],
        window: WindowState
    ) {
        self.servers = servers
        self.paneTitles = paneTitles
        self.version = version
        self.repositories = repositories
        self.workspaces = workspaces
        self.window = window
    }

    /// Loads saved state, repairing what can be repaired (Home, selection,
    /// focus, single-tab repositories) and refusing what cannot.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version == Self.currentVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .version,
                in: container,
                debugDescription: AppError.unsupportedVersion(version).description
            )
        }
        self.init(
            servers: try container.value(.servers, [:]),
            paneTitles: try container.value(.paneTitles, [:]),
            version: version,
            repositories: try container.decode([Repository].self, forKey: .repositories),
            workspaces: try container.value(.workspaces, []),
            window: try container.decode(WindowState.self, forKey: .window)
        )
        agentComposerDefaults = try container.decodeIfPresent(AgentComposerPreferences.self, forKey: .agentComposerDefaults)
        agentComposerDrafts = try container.value(.agentComposerDrafts, [:])
        keepLegacyTabs()
        do {
            try repairLoaded()
        } catch {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "\(error)"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(agentComposerDefaults, forKey: .agentComposerDefaults)
        if !agentComposerDrafts.isEmpty { try container.encode(agentComposerDrafts, forKey: .agentComposerDrafts) }
        try container.encode(servers, forKey: .servers)
        if !paneTitles.isEmpty { try container.encode(paneTitles, forKey: .paneTitles) }
        try container.encode(version, forKey: .version)
        try container.encode(repositories, forKey: .repositories)
        if !workspaces.isEmpty { try container.encode(workspaces, forKey: .workspaces) }
        try container.encode(window, forKey: .window)
    }

    /// Moves the tabs a restored backup put in `state.json` aside, to give to
    /// their servers, with this app's titles and zoom.
    private mutating func keepLegacyTabs() {
        for index in repositories.indices where !repositories[index].tabs.isEmpty {
            let repository = repositories[index]
            var state = servers[repository.serverId] ?? ServerState()
            state.legacyTabs.append(RepositoryTabs(repository: repository.id, tabs: repository.tabs))
            servers[repository.serverId] = state
            for tab in repository.tabs {
                if let zoomed = tab.zoomed { window.zoomed[tab.id] = zoomed }
                for pane in tab.panes where pane.title != pane.content.defaultTitle { paneTitles[pane.id] = pane.title }
            }
        }
    }

    private mutating func repairLoaded() throws {
        let previousRepository = window.currentRepository
        let previousTab = window.selectedTab[previousRepository]
        try ensureHome()
        retainWorkspaceMembers()
        for server in Set(repositories.map(\.serverId)) { materializeTabs(server, repair: false) }
        let panes = Set(repositories.flatMap(\.tabs).flatMap(\.panes).map(\.id))
        if window.currentRepository != previousRepository { window.activePane = nil }
        if let active = window.activePane, !panes.contains(active) { window.activePane = nil }
        if let active = window.activePane {
            // A restored backup's tabs may have merged into one: focus stays.
            if let tab = currentRepository.tabs.first(where: { $0.layout.contains(active) }) {
                window.selectedTab[window.currentRepository] = tab.id
            } else {
                window.activePane = nil
            }
        }
        window.selectedTab = window.selectedTab.filter { repositoryId, tab in
            repository(repositoryId)?.tabs.contains { $0.id == tab } ?? false
        }
        for repository in repositories {
            if let tab = repository.tabs.first, window.selectedTab[repository.id] == nil {
                window.selectedTab[repository.id] = tab.id
            }
        }
        if window.selectedTab[window.currentRepository] != previousTab, let active = window.activePane,
           !currentRepository.tabs.contains(where: { $0.id == window.selectedTab[window.currentRepository] && $0.layout.contains(active) })
        {
            window.activePane = nil
        }
        window.focusHistory.removeAll { !panes.contains($0) }
        focusSelectedTab()
        try validate()
    }

    // MARK: Reading

    public func repository(_ id: RepositoryId) -> Repository? { repositories.first { $0.id == id } }

    /// This computer's Home, always first.
    public var home: Repository { repositories[0] }

    public var currentRepository: Repository { repository(window.currentRepository) ?? home }

    /// The pane `tab` shows as its own: the active pane, or the one last
    /// focused in it.
    public func shownPane(_ tab: Tab) -> PaneId? {
        ([window.activePane].compactMap { $0 } + window.focusHistory.reversed()).first { tab.layout.contains($0) }
    }

    public func neighbor(of pane: PaneId, _ direction: Direction) -> PaneId? {
        repositories.lazy.flatMap(\.tabs).first { $0.layout.contains(pane) }?.layout.neighbor(of: pane, direction)
    }

    /// The repository whose tab holds `pane`.
    public func paneRepository(_ pane: PaneId) -> RepositoryId? {
        repositories.first { $0.tabs.contains { $0.pane(pane) != nil } }?.id
    }

    /// The pane showing the terminal or agent conversation `session`.
    public func paneShowing(_ session: SessionId) -> PaneId? {
        repositories.lazy.flatMap(\.tabs).flatMap(\.panes).first { $0.content.activitySession == session }?.id
    }

    public func pane(_ id: PaneId) -> Pane? {

        for repository in repositories {
            for tab in repository.tabs {
                if let pane = tab.pane(id) { return pane }
            }
        }
        return nil
    }

    // MARK: Repositories

    public mutating func refreshRepositoryStatuses() {
        for index in repositories.indices { repositories[index].refreshStatus() }
    }

    /// Another computer's server says whether the repository's folder is there.
    /// This computer's repositories are checked on disk instead.
    public mutating func setRemoteRepositoryStatus(_ repository: RepositoryId, _ status: RepositoryStatus) throws {
        let index = try repositoryIndex(repository)
        guard !repositories[index].serverId.isLocal else {
            throw AppError.invalidState("this computer's repositories are checked on disk")
        }
        repositories[index].status = status
    }

    /// An offline server's repositories are available: nothing says otherwise.
    public mutating func forgetRemoteStatuses(_ server: ServerId) {
        guard !server.isLocal else { return }
        for index in repositories.indices where repositories[index].serverId == server {
            repositories[index].status = .available
        }
    }

    public mutating func selectRepository(_ id: RepositoryId) throws {
        try repositories[repositoryIndex(id)].requireAvailable()
        window.currentRepository = id
        focusSelectedTab()
    }

    /// Adds the folder as a repository of `server` and selects it. A remote
    /// server checks the folder itself when it creates the repository.
    @discardableResult
    public mutating func addRepository(server: ServerId, directory: String) throws -> RepositoryId {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory) && isDirectory.boolValue
        if server.isLocal && !(directory.hasPrefix("/") && exists) {
            throw AppError.invalidState("repository path must be an existing absolute directory")
        }
        guard directory.hasPrefix("/") else { throw AppError.invalidState("repository path must be absolute") }
        guard serverHome(server) != nil else {
            throw AppError.invalidState("connect to the server before adding repositories to it")
        }
        let descriptor = RepositoryDescriptor.new(directory: ServerPath(directory))
        let repository = Repository(server: server, descriptor: descriptor)
        try queueRepository(server, .create(descriptor))
        repositories.append(repository)
        joinActiveWorkspace(repository.id)
        window.currentRepository = repository.id
        window.activePane = nil
        return repository.id
    }

    public mutating func renameRepository(_ id: RepositoryId, to name: String) throws {
        try repositories[repositoryIndex(id)].requireAvailable()
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw AppError.invalidState("repository name cannot be empty") }
        guard let server = repositoryServer(id) else { throw AppError.unknownRepository(id) }
        try queueRepository(server, .rename(repository: id, name: name))
        repositories[try repositoryIndex(id)].name = name
    }

    /// Turns the repository's own settings commands on or off; see
    /// `RepositoryDescriptor.runsSettingsCommands`.
    public mutating func setRunsSettingsCommands(_ id: RepositoryId, _ enabled: Bool) throws {
        let repository = repositories[try repositoryIndex(id)]
        guard !repository.home, !repository.isProject, repository.parentId == nil else {
            throw AppError.invalidState("only a repository you added runs its own settings commands")
        }
        guard let server = repositoryServer(id) else { throw AppError.unknownRepository(id) }
        try queueRepository(server, .setRunsSettingsCommands(repository: id, enabled: enabled))
        repositories[try repositoryIndex(id)].runsSettingsCommands = enabled
    }

    /// Moves a repository in the sidebar order. Each server's Home stays first
    /// among its repositories.
    public mutating func moveRepository(_ id: RepositoryId, to destination: Int) throws {
        let from = try repositoryIndex(id)
        try repositories[from].requireAvailable()
        let server = repositories[from].serverId
        let serverHome = repositories.firstIndex { $0.home && $0.serverId == server }
        guard !repositories[from].home, destination < repositories.count, let serverHome, destination > serverHome else {
            throw AppError.invalidState("Home stays first; repository destination must be in range")
        }
        let repository = repositories.remove(at: from)
        repositories.insert(repository, at: destination)
    }

    /// Removes a repository with its tabs, returning the sessions its terminals
    /// showed for the caller to end.
    @discardableResult
    public mutating func removeRepository(_ id: RepositoryId) throws -> [SessionId] {
        try removeRepository(id, mutation: .delete(id))
    }

    mutating func removeRepository(_ id: RepositoryId, mutation: RepositoryMutation) throws -> [SessionId] {
        let index = try repositoryIndex(id)
        guard !repositories[index].home else { throw AppError.invalidState("Home cannot be removed") }
        try queueRepository(repositories[index].serverId, mutation)
        let repository = repositories.remove(at: index)
        retainWorkspaceMembers()
        window.selectedTab[id] = nil
        window.focusHistory.removeAll { pane in repository.tabs.contains { $0.layout.contains(pane) } }
        if window.currentRepository == id {
            window.currentRepository = home.id
            focusSelectedTab()
        }
        var sessions: [SessionId] = []
        for pane in repository.tabs.flatMap(\.panes) {
            paneTitles[pane.id] = nil
            if let session = pane.content.session, !sessions.contains(session) { sessions.append(session) }
        }
        return sessions
    }

    // MARK: Tabs

    /// Opens a terminal: in a repository, a new pane in its layout; in Home, a
    /// new standalone tab. Returns the new pane.
    @discardableResult
    public mutating func openTerminal(_ repository: RepositoryId, launch: TerminalLaunch? = nil) throws -> PaneId {
        let pane = Pane.terminal(launch: launch)
        try openPane(repository, pane)
        return pane.id
    }

    /// Opens `pane` in `repository` and focuses it: a new tab in Home, else a
    /// pane in the repository's tab.
    public mutating func openPane(_ repository: RepositoryId, _ pane: Pane) throws {
        try repositories[repositoryIndex(repository)].requireAvailable()
        let tab: TabId
        if isSingleTab(repository) {
            tab = try openPaneInContainer(repository, pane: pane, focusLeaf: window.activePane).0
        } else {
            tab = try addTab(repository, Tab(pane: pane))
        }
        window.selectedTab[repository] = tab
        window.currentRepository = repository
        try focusPane(pane.id)
    }

    /// Closes a tab with its panes. Focus moves to a neighboring tab, or for
    /// a Home terminal to the most recently focused surviving pane.
    public mutating func closeTab(_ repository: RepositoryId, _ tab: TabId) throws {
        guard self.repository(repository)?.tabs.contains(where: { $0.id == tab }) == true else {
            throw AppError.unknownTab(repository: repository, tab: tab)
        }
        try perform(repositories[repositoryIndex(repository)].serverId, .closeTab(tab, keepSessions: false))
    }

    public mutating func selectTab(_ repository: RepositoryId, _ tab: TabId) throws {
        let p = try repositoryIndex(repository)
        try repositories[p].requireAvailable()
        guard repositories[p].tabs.contains(where: { $0.id == tab }) else {
            throw AppError.unknownTab(repository: repository, tab: tab)
        }
        window.selectedTab[repository] = tab
        window.currentRepository = repository
        focusSelectedTab()
    }

    /// Opens a pane in the repository's layout, right of `focusLeaf` or its
    /// last pane, creating the layout when the repository has none. Does not
    /// change focus.
    @discardableResult
    public mutating func openPaneInContainer(_ repository: RepositoryId, pane: Pane, focusLeaf: PaneId?) throws -> (TabId, PaneId) {
        let p = try repositoryIndex(repository)
        try repositories[p].requireAvailable()
        guard let tab = repositories[p].tabs.first else {
            return (try addTab(repository, Tab(pane: pane)), pane.id)
        }
        guard let leaf = focusLeaf.flatMap({ tab.layout.contains($0) ? $0 : nil }) ?? tab.layout.leaves.last else {
            throw AppError.invalidState("container has no panes")
        }
        try insertSplitPane(after: leaf, pane, edge: .right)
        return (tab.id, pane.id)
    }

    /// Opens `pane` as a new tab of `repository`, which must be Home: other
    /// repositories hold a single tab. Selects and focuses it.
    @discardableResult
    public mutating func openTab(_ repository: RepositoryId, _ pane: Pane) throws -> TabId {
        try repositories[repositoryIndex(repository)].requireAvailable()
        guard !isSingleTab(repository) else { throw AppError.invalidState("only Home holds several tabs") }
        let tab = try addTab(repository, Tab(pane: pane))
        try selectRepository(repository)
        try selectTab(repository, tab)
        try focusPane(pane.id)
        revealCurrentRepository()
        return tab
    }

    func isSingleTab(_ repository: RepositoryId) -> Bool {
        self.repository(repository).map { !$0.home } ?? false
    }

    /// Adds `tab` to `repository`, returning the tab that holds its panes: a
    /// repository other than Home that has a tab already merges it in.
    @discardableResult
    mutating func addTab(_ repository: RepositoryId, _ tab: Tab) throws -> TabId {
        let p = try repositoryIndex(repository)
        try perform(repositories[p].serverId, .createTab(repository: repository, tab: tab, after: nil))
        guard let leaf = tab.layout.leaves.first else { return tab.id }
        return repositories[p].tabs.first { $0.layout.contains(leaf) }?.id ?? tab.id
    }

    // MARK: Panes

    /// Closes a pane; it needs no folder, so a repository whose folder is
    /// gone can still be cleared.
    public mutating func closePane(_ pane: PaneId) throws {
        try removePane(pane, keepSession: false)
    }

    /// Closes the pane but leaves its terminal running.
    public mutating func detachPane(_ pane: PaneId) throws {
        try removePane(pane, keepSession: true)
    }

    /// Removes a pane, even in a repository whose folder is missing. Its
    /// neighbor takes focus, and the row it leaves is equalized. Its server
    /// ends its terminal unless `keepSession` or another pane shows it.
    mutating func removePane(_ pane: PaneId, keepSession: Bool) throws {
        guard let server = paneServer(pane) else { throw AppError.unknownPane(pane) }
        try perform(server, .removePane(pane, keepSession: keepSession))
    }

    /// Splits `pane` with a new terminal on its `edge` and focuses it.
    @discardableResult
    public mutating func splitPane(_ pane: PaneId, edge: Direction, launch: TerminalLaunch? = nil) throws -> PaneId {
        let new = Pane.terminal(launch: launch)
        try insertSplitPane(after: pane, new, edge: edge)
        try focusPane(new.id)
        return new.id
    }

    /// Every typed pane goes in through here: split beside `pane`, equalize
    /// the row it joins, and leave zoom.
    public mutating func insertSplitPane(after pane: PaneId, _ new: Pane, edge: Direction) throws {
        _ = try availablePaneTab(pane)
        guard let server = paneServer(pane) else { throw AppError.unknownPane(pane) }
        try perform(server, .insertPane(new, anchor: pane, edge: edge))
    }

    /// Inserts `new` into the tab holding `plan.anchor` following a content-aware
    /// composition plan (optional remainder pre-dock, split, whole-tab edge or share).
    public mutating func insertComposedPane(_ new: Pane, plan: PaneComposition.Plan, focus: Bool = true) throws {
        if let pre = plan.preDock {
            let (p, t) = try availablePaneTab(pre.anchor)
            let server = repositories[p].serverId
            if repositories[p].tabs[t].layout.docked(pre.pane, beside: pre.anchor, edge: pre.edge, level: 0) != nil {
                try perform(server, .dockPane(pre.pane, anchor: pre.anchor, edge: pre.edge, level: 0))
                if let ratio = pre.firstRatio {
                    let (rp, rt) = try availablePaneTab(pre.anchor)
                    let tab = repositories[rp].tabs[rt]
                    if let change = tab.layout.resize(pre.anchor, to: ratio, along: pre.edge.axis) {
                        try setRatio(tab.id, path: change.path, ratio: change.ratio)
                    }
                }
            }
        }
        try insertSplitPane(after: plan.anchor, new, edge: plan.edge)
        if plan.wholeEdge {
            let (p, t) = try availablePaneTab(new.id)
            let tab = repositories[p].tabs[t]
            let share = plan.share ?? 0.5
            if tab.layout.positioned(new.id, edge: plan.edge, share: share) != nil {
                try perform(repositories[p].serverId, .positionPane(new.id, edge: plan.edge, share: share))
                setZoom(tab.id, nil)
            }
        } else if let share = plan.share {
            let (p, t) = try availablePaneTab(new.id)
            let tab = repositories[p].tabs[t]
            if let change = tab.layout.resize(new.id, to: share, along: plan.edge.axis) {
                try setRatio(tab.id, path: change.path, ratio: change.ratio)
            }
        }
        if focus {
            try focusPane(new.id)
        }
    }

    /// Puts a new terminal where `pane` is, with its title, and returns it.
    /// The server ends the old terminal.
    public mutating func restartTerminal(_ pane: PaneId, launch: TerminalLaunch? = nil) throws -> PaneId {
        let (p, t) = try availablePaneTab(pane)
        guard let old = repositories[p].tabs[t].pane(pane) else { throw AppError.unknownPane(pane) }
        guard old.content.isTerminal else { throw AppError.notTerminal(pane) }
        let new = Pane.terminal(title: old.title, launch: launch)
        let saved = (window, paneTitles)
        paneTitles[new.id] = paneTitles[pane]
        window.focusHistory = window.focusHistory.map { $0 == pane ? new.id : $0 }
        if window.activePane == pane { window.activePane = new.id }
        if repositories[p].tabs[t].zoomed == pane { window.zoomed[repositories[p].tabs[t].id] = new.id }
        do {
            try perform(repositories[p].serverId, .replacePane(pane, with: new))
        } catch {
            (window, paneTitles) = saved
            throw error
        }
        return new.id
    }

    /// Drops `pane` on `target`: on its `edge`, or swapping places.
    public mutating func movePane(_ pane: PaneId, onto target: PaneId, edge: Direction?) throws {
        if let edge { return try dockPane(pane, beside: target, edge: edge, level: 0) }
        let (p, t) = try availablePaneTab(pane)
        guard repositories[p].tabs[t].layout.moved(pane, onto: target, edge: nil) != nil else {
            throw AppError.invalidState("invalid pane drop")
        }
        try perform(repositories[p].serverId, .swapPanes(pane, target))
        try focusPane(pane)
    }

    /// Docks `pane` on `edge` of `anchor` or the enclosing row or column
    /// `level` picks.
    public mutating func dockPane(_ pane: PaneId, beside anchor: PaneId, edge: Direction, level: Int) throws {
        let (p, t) = try availablePaneTab(pane)
        guard repositories[p].tabs[t].layout.docked(pane, beside: anchor, edge: edge, level: level) != nil else {
            throw AppError.invalidState("invalid pane dock")
        }
        try perform(repositories[p].serverId, .dockPane(pane, anchor: anchor, edge: edge, level: level))
        try focusPane(pane)
    }

    /// Focuses `pane`, selecting its repository and tab. A zoomed tab zooms it.
    public mutating func focusPane(_ pane: PaneId) throws {
        let (p, t) = try availablePaneTab(pane)
        if repositories[p].tabs[t].zoomed != nil { setZoom(repositories[p].tabs[t].id, pane) }
        window.currentRepository = repositories[p].id
        window.selectedTab[repositories[p].id] = repositories[p].tabs[t].id
        window.activate(pane)
    }

    /// Zooms `pane` alone in its tab, or shows the whole tab again. Only this
    /// app's view changes.
    public mutating func toggleZoom(_ pane: PaneId) throws {
        try focusPane(pane)
        let (p, t) = try availablePaneTab(pane)
        setZoom(repositories[p].tabs[t].id, repositories[p].tabs[t].zoomed == pane ? nil : pane)
    }

    mutating func setZoom(_ tab: TabId, _ pane: PaneId?) {
        window.zoomed[tab] = pane
        for p in repositories.indices {
            guard let t = repositories[p].tabs.firstIndex(where: { $0.id == tab }) else { continue }
            repositories[p].tabs[t].zoomed = pane
        }
    }

    /// Applies an edge preset atomically and reveals the resulting layout.
    public mutating func positionPane(_ pane: PaneId, edge: Direction, share: Double) throws {
        let (p, t) = try availablePaneTab(pane)
        let tab = repositories[p].tabs[t]
        guard tab.layout.positioned(pane, edge: edge, share: share) != nil else {
            throw AppError.invalidState("pane positioning requires another pane and a valid share")
        }
        try perform(repositories[p].serverId, .positionPane(pane, edge: edge, share: share))
        setZoom(tab.id, nil)
        try focusPane(pane)
    }

    public mutating func setRatio(_ tab: TabId, path: [Branch], ratio: Double) throws {
        let (p, t) = try availableTab(tab)
        guard ratio.isFinite, let split = repositories[p].tabs[t].layout.anchor(at: path) else {
            throw AppError.invalidState("unknown split path")
        }
        try perform(repositories[p].serverId, .setRatio(tab, split: split, ratio: ratio))
    }

    /// Gives every row and column of `pane`'s layout equal shares.
    public mutating func equalizeSplits(_ pane: PaneId) throws {
        let (p, t) = try availablePaneTab(pane)
        try perform(repositories[p].serverId, .equalize(repositories[p].tabs[t].id))
    }

    /// Records the title a pane shows here.
    public mutating func setPaneTitle(_ pane: PaneId, _ title: String) throws {
        guard let found = self.pane(pane) else { throw AppError.unknownPane(pane) }
        let title = found.content.isTerminal ? TerminalTitle.sanitizeOrDefault(title) : title
        paneTitles[pane] = title == found.content.defaultTitle ? nil : title
        try updatePane(pane) { $0.title = title }
    }

    public mutating func setWindowBounds(_ bounds: WindowBounds?) throws {
        try bounds?.validate()
        window.bounds = bounds
    }

    /// Opens `path` in an editor pane beside the focused pane, or focuses the
    /// repository's existing editor for it.
    @discardableResult
    public mutating func openEditorPane(_ repository: RepositoryId, path: String) throws -> PaneId {
        try openNativePane(repository, .editor(path: PaneContent.relativePath(path)))
    }

    /// Opens `path`'s diff beside the focused pane, or focuses the repository's
    /// existing diff of the same path and side.
    @discardableResult
    public mutating func openDiffPane(_ repository: RepositoryId, path: String, staged: Bool) throws -> PaneId {
        try openNativePane(repository, .diff(path: PaneContent.relativePath(path), staged: staged))
    }

    private mutating func openNativePane(_ repository: RepositoryId, _ content: PaneContent) throws -> PaneId {
        guard let target = self.repository(repository) else { throw AppError.unknownRepository(repository) }
        if let existing = target.tabs.flatMap(\.panes).first(where: { $0.content == content }) {
            try selectRepository(repository)
            try focusPane(existing.id)
            return existing.id
        }
        let pane = Pane(content: content)
        if isSingleTab(repository) {
            let (tab, id) = try openPaneInContainer(repository, pane: pane, focusLeaf: window.activePane)
            try selectRepository(repository)
            try selectTab(repository, tab)
            try focusPane(id)
            return id
        }
        let tab = try addTab(repository, Tab(pane: pane))
        try selectRepository(repository)
        try selectTab(repository, tab)
        return pane.id
    }

    // MARK: Focus

    /// Focuses the selected tab's own pane: the active one when it is there,
    /// else the zoomed one, else the last focused, else the first.
    mutating func focusSelectedTab() {
        let selected = window.selectedTab[window.currentRepository]
        let tab = currentRepository.tabs.first { $0.id == selected }
        let pane = tab.flatMap { tab in
            window.activePane.flatMap { tab.layout.contains($0) ? $0 : nil }
                ?? tab.zoomed
                ?? window.focusHistory.reversed().first { tab.layout.contains($0) }
                ?? tab.layout.leaves.first
        }
        window.activate(pane)
    }

    // MARK: Lookup

    func repositoryIndex(_ id: RepositoryId) throws -> Int {
        guard let index = repositories.firstIndex(where: { $0.id == id }) else { throw AppError.unknownRepository(id) }
        return index
    }

    /// The repository and tab whose layout holds `pane`.
    func paneTab(_ pane: PaneId) -> (Int, Int)? {
        for (p, repository) in repositories.enumerated() {
            if let t = repository.tabs.firstIndex(where: { $0.layout.contains(pane) }) { return (p, t) }
        }
        return nil
    }

    /// `paneTab` in a repository whose folder is there.
    func availablePaneTab(_ pane: PaneId) throws -> (Int, Int) {
        guard let (p, t) = paneTab(pane) else { throw AppError.unknownPane(pane) }
        try repositories[p].requireAvailable()
        return (p, t)
    }

    func availableTab(_ tab: TabId) throws -> (Int, Int) {
        for (p, repository) in repositories.enumerated() {
            guard let t = repository.tabs.firstIndex(where: { $0.id == tab }) else { continue }
            try repository.requireAvailable()
            return (p, t)
        }
        throw AppError.invalidState("unknown tab")
    }

    mutating func updatePane(_ pane: PaneId, _ change: (inout Pane) -> Void) throws {
        for p in repositories.indices {
            for t in repositories[p].tabs.indices {
                if let i = repositories[p].tabs[t].panes.firstIndex(where: { $0.id == pane }) {
                    change(&repositories[p].tabs[t].panes[i])
                    return
                }
            }
        }
        throw AppError.unknownPane(pane)
    }

    // MARK: Validation

    func validate() throws {
        guard let first = repositories.first, first.home, first.serverId.isLocal else {
            throw AppError.invalidState("exactly one Home repository must be first")
        }
        var repositoryIds = Set<RepositoryId>()
        var serversSeen = Set<ServerId>()
        for repository in repositories {
            guard repositoryIds.insert(repository.id).inserted else {
                throw AppError.invalidState("duplicate repository ID \(repository.id)")
            }
            if serversSeen.insert(repository.serverId).inserted != repository.home {
                throw AppError.invalidState("exactly one Home repository must be first")
            }
            try repository.descriptor.check()
            if let parentId = repository.parentId {
                guard let parent = self.repository(parentId), !parent.home, parent.kind == nil, parent.parentId == nil else {
                    throw AppError.invalidState("invalid repository parent")
                }
            }
        }
        var tabs = Set<TabId>()
        var panes = Set<PaneId>()
        for tab in repositories.flatMap(\.tabs) {
            guard tabs.insert(tab.id).inserted else { throw AppError.invalidState("duplicate tab ID \(tab.id)") }
            try tab.validate()
            for pane in tab.panes where !panes.insert(pane.id).inserted {
                throw AppError.invalidState("duplicate pane ID \(pane.id)")
            }
        }
        if let active = window.activePane {
            let selected = window.selectedTab[window.currentRepository]
            guard currentRepository.tabs.contains(where: { $0.id == selected && $0.layout.contains(active) }) else {
                throw AppError.invalidState("window active pane must belong to the selected tab")
            }
        }
        try window.bounds?.validate()
    }

    // MARK: Home

    /// The local Home goes first, in the home folder; each remote server's
    /// Home goes first among its repositories.
    mutating func ensureHome() throws {
        let directory = try Self.homeDirectory()
        if let index = repositories.firstIndex(where: { $0.home && $0.serverId.isLocal }) {
            var home = repositories.remove(at: index)
            home.home = true
            home.directory = ServerPath(directory)
            repositories.insert(home, at: 0)
        } else {
            repositories.insert(Self.newHome(directory: directory), at: 0)
        }
        for id in repositories.filter({ $0.home && !$0.serverId.isLocal }).map(\.id) {
            if let index = repositories.firstIndex(where: { $0.id == id }) { placeHome(index) }
        }
        refreshRepositoryStatuses()
        if repository(window.currentRepository) == nil { window.currentRepository = home.id }
    }

    /// Moves the Home at `index` in front of its server's other repositories, and
    /// the local Home in front of all.
    mutating func placeHome(_ index: Int) {
        let server = repositories[index].serverId
        let first = server.isLocal ? 0 : repositories.firstIndex { $0.serverId == server } ?? index
        guard first < index else { return }
        let home = repositories.remove(at: index)
        repositories.insert(home, at: first)
    }

    static func homeDirectory() throws -> String {
        let home = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        guard !home.isEmpty else { throw AppError.homeDirectoryUnavailable }
        return home
    }

    static func newHome(directory: String) -> Repository {
        Repository(server: .local, descriptor: .home(directory: ServerPath(directory)))
    }
}
