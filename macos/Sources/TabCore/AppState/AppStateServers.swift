import Foundation

/// What the app keeps per server: its identity, queued repository edits, and
/// its tabs with this app's changes on their way to it.
struct ServerState: Codable, Equatable, Sendable {
    /// The server that answered last time; another one is refused.
    var identity: ServerId?
    var catalogRevision: UInt64 = 0
    var repositoryIntents: [RepositoryIntent] = []
    /// The server's tabs as it last sent them, shown until it sends newer.
    var tabs: TabsSnapshot?
    /// Tabs this app kept before servers kept them, until the server takes them.
    var legacyTabs: [RepositoryTabs] = []
    /// Tab changes made here that the server hasn't confirmed, oldest first.
    /// Saved, so a change made while the server can't be reached survives a
    /// relaunch; its operation id makes sending it again safe.
    var pendingTabs: [TabIntent] = []
    /// The revision at which the server took each pending change, which
    /// stays shown until a snapshot that new arrives. Not saved: sending a
    /// change again is safe.
    var acknowledgedTabs: [OperationId: UInt64] = [:]

    init() {}

    enum CodingKeys: String, CodingKey {
        // Saved under the names from before folders were called repositories; `renamed…` is
        // what versions 0.200 to 0.204 wrote, still read.
        case identity, catalogRevision, tabs, legacyTabs, pendingTabs
        case repositoryIntents = "projectIntents", renamedRepositoryIntents = "repositoryIntents"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        identity = try container.decodeIfPresent(ServerId.self, forKey: .identity)
        catalogRevision = try container.value(.catalogRevision, 0)
        repositoryIntents = try container.decodeIfPresent([RepositoryIntent].self, forKey: .repositoryIntents)
            ?? container.value(.renamedRepositoryIntents, [])
        tabs = try container.decodeIfPresent(TabsSnapshot.self, forKey: .tabs)
        legacyTabs = try container.value(.legacyTabs, [])
        pendingTabs = try container.value(.pendingTabs, [])
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(identity, forKey: .identity)
        try container.encode(catalogRevision, forKey: .catalogRevision)
        if !repositoryIntents.isEmpty { try container.encode(repositoryIntents, forKey: .repositoryIntents) }
        try container.encodeIfPresent(tabs, forKey: .tabs)
        if !legacyTabs.isEmpty { try container.encode(legacyTabs, forKey: .legacyTabs) }
        if !pendingTabs.isEmpty { try container.encode(pendingTabs, forKey: .pendingTabs) }
    }
}

// Which server each repository and pane belongs to, and the edits waiting for
// each server. Session ids are per server, so session state lives with it.
extension AppState {
    /// The most repository edits a server can have waiting.
    public static let maximumRepositoryIntents = 1024

    public func repositoryServer(_ repository: RepositoryId) -> ServerId? { self.repository(repository)?.serverId }

    public func paneServer(_ pane: PaneId) -> ServerId? {
        repositories.first { $0.tabs.contains { $0.pane(pane) != nil } }?.serverId
    }

    /// A remote server has a Home once its catalog has been applied.
    public func serverHome(_ server: ServerId) -> Repository? {
        repositories.first { $0.home && $0.serverId == server }
    }

    /// Sessions shown by `server`'s panes, sorted and without repeats.
    public func sessionReferences(_ server: ServerId) -> [SessionId] {
        Set(repositories.filter { $0.serverId == server }.flatMap(\.tabs).flatMap(\.panes).compactMap(\.content.session))
            .sorted()
    }

    // MARK: Catalog

    public func repositoryIntents(_ server: ServerId) -> [RepositoryIntent] { servers[server]?.repositoryIntents ?? [] }

    /// Whether `repository` still waits for its server to create it, even if it
    /// was removed in the meantime.
    public func repositoryCreationPending(_ repository: RepositoryId) -> Bool {
        servers.values.flatMap(\.repositoryIntents).contains {
            if case .create(let record) = $0.mutation { return record.id == repository }
            return false
        }
    }

    public func catalogRevision(_ server: ServerId) -> UInt64 { servers[server]?.catalogRevision ?? 0 }

    /// The identity of the server that answered for the `server` entry last time.
    public func serverIdentity(_ server: ServerId) -> ServerId? { servers[server]?.identity }

    /// How many more repository edits `server` can hold before it confirms some.
    public func repositoryIntentCapacity(_ server: ServerId) -> Int {
        max(0, Self.maximumRepositoryIntents - repositoryIntents(server).count)
    }

    mutating func queueRepository(_ server: ServerId, _ mutation: RepositoryMutation) throws {
        try mutation.check()
        guard repositoryIntentCapacity(server) > 0 else {
            throw AppError.invalidState("pending repository edits are full; reconnect before editing more repositories")
        }
        var state = servers[server] ?? ServerState()
        state.repositoryIntents.append(RepositoryIntent(mutation: mutation))
        servers[server] = state
    }

    /// The server confirmed its oldest waiting edit.
    public mutating func completeRepositoryIntent(_ server: ServerId, _ operation: OperationId) throws {
        guard servers[server]?.repositoryIntents.first?.operation == operation else {
            throw AppError.invalidState("repository acknowledgement is out of order")
        }
        servers[server]?.repositoryIntents.removeFirst()
    }

    /// Removes a worktree repository deleted outside Tab, unless it has panes
    /// or edits waiting.
    public mutating func pruneWorktree(_ id: RepositoryId) throws {
        guard let repository = repository(id), repository.kind == .worktree, repository.parentId != nil, repository.tabs.isEmpty else {
            return
        }
        let waiting = repositoryIntents(repository.serverId).contains { intent in
            switch intent.mutation {
            case .create(let record): return record.id == id
            case .delete(let other), .pruneWorktree(let other): return other == id
            case .rename: return false
            }
        }
        guard !waiting else { return }
        _ = try removeRepository(id, mutation: .pruneWorktree(id))
    }

    /// Replaces `server`'s repositories with its catalog, overlaid with the
    /// edits still waiting for it. Other servers' repositories are untouched.
    /// Nothing changes when the catalog is refused.
    public mutating func applyCatalog(_ server: ServerId, _ catalog: CatalogPage) throws {
        guard catalog.next == nil else { throw AppError.invalidState("incomplete repository catalog") }
        if let identity = servers[server]?.identity, identity != catalog.server {
            throw AppError.serverChanged(server)
        }
        if let existing = servers.first(where: { $0.key != server && $0.value.identity == catalog.server })?.key {
            throw AppError.duplicateServer(server: server, existing: existing)
        }
        var next = self
        try next.mergeCatalog(server, catalog)
        try next.validate()
        var state = next.servers[server] ?? ServerState()
        state.identity = catalog.server
        state.catalogRevision = catalog.revision
        next.servers[server] = state
        self = next
    }

    private mutating func mergeCatalog(_ server: ServerId, _ catalog: CatalogPage) throws {
        remapHome(server, to: catalog.home)
        var descriptors = Dictionary(catalog.repositories.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        for intent in repositoryIntents(server) {
            switch intent.mutation {
            case .create(let repository):
                descriptors[repository.id] = repository
            case let .rename(repository, name):
                descriptors[repository]?.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            case .delete(let repository), .pruneWorktree(let repository):
                descriptors = descriptors.filter { $0.key != repository && $0.value.parentId != repository }
            }
        }
        repositories.removeAll { $0.serverId == server && descriptors[$0.id] == nil }
        for index in repositories.indices where repositories[index].serverId == server {
            if let descriptor = descriptors.removeValue(forKey: repositories[index].id) {
                repositories[index].apply(descriptor)
            }
        }
        for descriptor in catalog.repositories where descriptors[descriptor.id] != nil {
            repositories.append(Repository(server: server, descriptor: descriptor))
            descriptors[descriptor.id] = nil
        }
        for descriptor in descriptors.values.sorted(by: { $0.id < $1.id }) {
            repositories.append(Repository(server: server, descriptor: descriptor))
        }
        guard let home = repositories.firstIndex(where: { $0.id == catalog.home && $0.serverId == server }) else {
            throw AppError.invalidState("catalog has no Home")
        }
        placeHome(home)
        retainWorkspaceMembers()
        let repositoryIds = Set(repositories.map(\.id))
        window.selectedTab = window.selectedTab.filter { repositoryIds.contains($0.key) }
        if !repositoryIds.contains(window.currentRepository) { window.currentRepository = catalog.home }
        materializeTabs(server)
    }

    /// A server whose Home has a new id keeps its old Home's tabs.
    private mutating func remapHome(_ server: ServerId, to home: RepositoryId) {
        guard let old = serverHome(server)?.id, old != home else { return }
        if let index = repositories.firstIndex(where: { $0.id == old }) { repositories[index].id = home }
        if window.currentRepository == old { window.currentRepository = home }
        if let tab = window.selectedTab.removeValue(forKey: old) { window.selectedTab[home] = tab }
        guard var state = servers[server] else { return }
        for index in state.repositoryIntents.indices {
            switch state.repositoryIntents[index].mutation {
            case let .rename(repository, name) where repository == old:
                state.repositoryIntents[index].mutation = .rename(repository: home, name: name)
            case .delete(let repository) where repository == old:
                state.repositoryIntents[index].mutation = .delete(home)
            default:
                break
            }
        }
        for index in state.pendingTabs.indices {
            switch state.pendingTabs[index].mutation {
            case let .createTab(repository, tab, after) where repository == old:
                state.pendingTabs[index].mutation = .createTab(repository: home, tab: tab, after: after)
            case let .adoptTabs(repository, tabs) where repository == old:
                state.pendingTabs[index].mutation = .adoptTabs(repository: home, tabs: tabs)
            default:
                break
            }
        }
        for index in state.legacyTabs.indices where state.legacyTabs[index].repository == old {
            state.legacyTabs[index].repository = home
        }
        if var snapshot = state.tabs {
            for index in snapshot.repositories.indices where snapshot.repositories[index].repository == old {
                snapshot.repositories[index].repository = home
            }
            state.tabs = snapshot
        }
        servers[server] = state
    }

    /// Removes `server`'s repositories with their tabs and workspace memberships,
    /// and what the app kept for it. Nothing changes on the server.
    public mutating func forgetServer(_ server: ServerId) throws {
        guard !server.isLocal else { throw AppError.invalidState("this computer's server cannot be forgotten") }
        removeRemoteRepositories(server)
        servers[server] = nil
    }

    /// Removes a remote server's repositories and every reference to them. The
    /// window moves to the local Home if it showed one of them.
    mutating func removeRemoteRepositories(_ server: ServerId) {
        guard !server.isLocal else { return }
        let removed = repositories.filter { $0.serverId == server }
        repositories.removeAll { $0.serverId == server }
        let repositoryIds = Set(removed.map(\.id))
        let panes = Set(removed.flatMap(\.tabs).flatMap(\.panes).map(\.id))
        window.selectedTab = window.selectedTab.filter { !repositoryIds.contains($0.key) }
        window.focusHistory.removeAll { panes.contains($0) }
        paneTitles = paneTitles.filter { !panes.contains($0.key) }
        window.zoomed = window.zoomed.filter { !panes.contains($0.value) }
        retainWorkspaceMembers()
        if repositoryIds.contains(window.currentRepository) {
            window.currentRepository = home.id
            window.activePane = nil
            focusSelectedTab()
        }
    }
}

// MARK: Workspaces

extension AppState {
    public func workspace(_ id: WorkspaceId) -> Workspace? { workspaces.first { $0.id == id } }

    /// The workspace filtering the sidebar; `nil` lists every repository.
    public var activeWorkspace: Workspace? { window.workspace.flatMap(workspace) }

    /// Whether the fixed Remote Servers workspace filters the sidebar.
    public var remoteServersSelected: Bool { window.remoteServers }

    /// Whether the sidebar lists `repository` now. Remote Servers lists each
    /// remote server's Home and nothing else; every other workspace lists
    /// this computer's Home, and worktrees follow their parent.
    public func isListed(_ repository: Repository) -> Bool {
        if repository.isRemoteHome || window.remoteServers {
            return repository.isRemoteHome && window.remoteServers
        }
        guard let workspace = activeWorkspace else { return true }
        return repository.home || workspace.repositories.contains(repository.parentId ?? repository.id)
    }

    @discardableResult
    public mutating func createWorkspace(_ name: String) throws -> WorkspaceId {
        let workspace = Workspace(name: try Self.workspaceName(name))
        workspaces.append(workspace)
        return workspace.id
    }

    public mutating func renameWorkspace(_ id: WorkspaceId, to name: String) throws {
        let index = try workspaceIndex(id)
        workspaces[index].name = try Self.workspaceName(name)
    }

    public mutating func deleteWorkspace(_ id: WorkspaceId) throws {
        workspaces.remove(at: try workspaceIndex(id))
        if window.workspace == id { window.workspace = nil }
    }

    public mutating func selectWorkspace(_ id: WorkspaceId?) throws {
        if let id { _ = try workspaceIndex(id) }
        window.workspace = id
        window.remoteServers = false
    }

    /// Remembers whether New Terminal in Repository makes a new worktree.
    public mutating func setNewTerminalInWorktree(_ inWorktree: Bool) {
        window.newTerminalInWorktree = inWorktree
    }

    /// Filters the sidebar to each remote server's Home.
    public mutating func selectRemoteServers() {
        window.workspace = nil
        window.remoteServers = true
    }

    /// Adds or removes a top-level repository other than Home.
    public mutating func setWorkspaceMember(_ id: WorkspaceId, repository: RepositoryId, member: Bool) throws {
        guard let candidate = self.repository(repository) else { throw AppError.unknownRepository(repository) }
        guard !candidate.home, candidate.parentId == nil else {
            throw AppError.invalidState("only top-level repositories other than Home can join a workspace")
        }
        let index = try workspaceIndex(id)
        if member {
            workspaces[index].repositories.insert(repository)
        } else {
            workspaces[index].repositories.remove(repository)
        }
    }

    /// Adds an opened repository, or a worktree's parent, to the active
    /// workspace; Home is skipped. No repository joins Remote Servers, so the
    /// sidebar goes back to all repositories instead.
    public mutating func joinActiveWorkspace(_ repository: RepositoryId) {
        let root = self.repository(repository).map { $0.parentId ?? $0.id } ?? repository
        if let id = window.workspace { try? setWorkspaceMember(id, repository: root, member: true) }
        window.remoteServers = false
    }

    /// Whether the sidebar shows `repository`'s tabs: every Home's tabs are
    /// listed under their host whatever the workspace, other repositories only
    /// when listed.
    public func showsTabs(of repository: Repository) -> Bool {
        repository.home || isListed(repository)
    }

    /// Keeps the current repository shown by switching to a workspace that
    /// contains it, or to all repositories.
    public mutating func revealCurrentRepository() {
        let current = currentRepository
        guard !showsTabs(of: current) else { return }
        let root = current.parentId ?? current.id
        window.remoteServers = false
        window.workspace = workspaces.first { $0.repositories.contains(root) }?.id
    }

    mutating func retainWorkspaceMembers() {
        let members = Set(repositories.filter { !$0.home && $0.parentId == nil }.map(\.id))
        for index in workspaces.indices { workspaces[index].repositories.formIntersection(members) }
        if activeWorkspace == nil { window.workspace = nil }
        if !repositories.contains(where: \.isRemoteHome) { window.remoteServers = false }
    }

    private func workspaceIndex(_ id: WorkspaceId) throws -> Int {
        guard let index = workspaces.firstIndex(where: { $0.id == id }) else {
            throw AppError.invalidState("unknown workspace")
        }
        return index
    }

    private static func workspaceName(_ name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw AppError.invalidState("workspace name cannot be empty") }
        return name
    }
}

// MARK: Browser panes

extension AppState {
    /// Opens a browser pane in `repository`'s tab, or as a new tab in Home.
    /// With `select`, the window shows it; otherwise it waits there without
    /// moving the user's view.
    @discardableResult
    public mutating func openBrowser(_ repository: RepositoryId, _ browser: BrowserPane, select: Bool) throws -> (TabId, PaneId) {
        let pane = Pane(content: .browser(browser))
        if isSingleTab(repository) {
            let (tab, id) = try openPaneInContainer(repository, pane: pane, focusLeaf: window.activePane)
            if select {
                try selectRepository(repository)
                try selectTab(repository, tab)
                try focusPane(id)
            }
            return (tab, id)
        }
        try repositories[repositoryIndex(repository)].requireAvailable()
        let tab = try addTab(repository, Tab(pane: pane))
        if select {
            try selectRepository(repository)
            try selectTab(repository, tab)
        }
        return (tab, pane.id)
    }

    /// Splits `pane` with a browser on its right.
    @discardableResult
    public mutating func splitBrowser(_ pane: PaneId, _ browser: BrowserPane, focus: Bool,
                                      edge: Direction = .right) throws -> PaneId {
        let new = Pane(content: .browser(browser))
        try insertSplitPane(after: pane, new, edge: edge)
        if focus { try focusPane(new.id) }
        return new.id
    }

    public func browser(_ pane: PaneId) -> BrowserPane? {
        if case .browser(let browser) = self.pane(pane)?.content { return browser }
        return nil
    }

    /// The browser pane `id` names: that pane, or the one a tab of that id
    /// shows, else the tab's first browser pane.
    public func browserPane(named id: String) -> PaneId? {
        if let pane = PaneId(id), browser(pane) != nil { return pane }
        guard let tabId = TabId(id), let tab = repositories.lazy.flatMap(\.tabs).first(where: { $0.id == tabId }) else {
            return nil
        }
        if let shown = shownPane(tab), browser(shown) != nil { return shown }
        return tab.layout.leaves.first { browser($0) != nil }
    }

    /// Records the page a browser pane shows, reporting whether it changed.
    @discardableResult
    public mutating func setBrowserURL(_ pane: PaneId, _ url: String?) throws -> Bool {
        guard var browser = browser(pane) else { throw AppError.invalidState("pane is not a browser") }
        let url = url.flatMap { BrowserAddress.isBlank($0) ? nil : $0 }
        guard browser.url != url else { return false }
        browser.url = url
        try changePane(pane, .browser(browser))
        return true
    }

    @discardableResult
    public mutating func setBrowserProfile(_ pane: PaneId, _ profile: String?) throws -> Bool {
        guard var browser = browser(pane) else { throw AppError.invalidState("pane is not a browser") }
        guard browser.profile != profile else { return false }
        browser.profile = profile
        try changePane(pane, .browser(browser))
        return true
    }

    /// Changes what a browser or simulator pane shows, on its server.
    private mutating func changePane(_ pane: PaneId, _ content: PaneContent) throws {
        guard let server = paneServer(pane) else { throw AppError.unknownPane(pane) }
        try perform(server, .updatePane(pane, content: content))
    }
}

// MARK: Simulator panes

extension AppState {
    /// Opens a simulator pane in `repository`'s tab, or as a new tab in Home, like
    /// `openBrowser`.
    @discardableResult
    public mutating func openSimulator(_ repository: RepositoryId, _ simulator: SimulatorPane, select: Bool) throws -> (TabId, PaneId) {
        let pane = Pane(content: .simulator(simulator))
        if isSingleTab(repository) {
            let (tab, id) = try openPaneInContainer(repository, pane: pane, focusLeaf: window.activePane)
            if select {
                try selectRepository(repository)
                try selectTab(repository, tab)
                try focusPane(id)
            }
            return (tab, id)
        }
        try repositories[repositoryIndex(repository)].requireAvailable()
        let tab = try addTab(repository, Tab(pane: pane))
        if select {
            try selectRepository(repository)
            try selectTab(repository, tab)
        }
        return (tab, pane.id)
    }

    public func simulator(_ pane: PaneId) -> SimulatorPane? {
        if case .simulator(let simulator) = self.pane(pane)?.content { return simulator }
        return nil
    }

    /// Records the simulator a simulator pane shows, reporting whether it changed.
    @discardableResult
    public mutating func setSimulator(_ pane: PaneId, _ simulator: SimulatorPane) throws -> Bool {
        guard let current = self.simulator(pane) else { throw AppError.invalidState("pane is not a simulator") }
        guard current != simulator else { return false }
        try changePane(pane, .simulator(simulator))
        if paneTitles[pane] == nil { try updatePane(pane) { $0.title = $0.content.defaultTitle } }
        return true
    }
}

// MARK: Restore

/// A pane and the session it shows.
public struct PaneSession: Hashable, Sendable {
    public var pane: PaneId
    public var session: SessionId

    public init(_ pane: PaneId, _ session: SessionId) {
        self.pane = pane
        self.session = session
    }
}

/// A session a server lists, with the repository it belongs to.
public struct LiveSession: Hashable, Sendable {
    public var repository: RepositoryId
    public var session: SessionId

    public init(repository: RepositoryId, session: SessionId) {
        self.repository = repository
        self.session = session
    }
}

/// What to do with a server's terminal panes after connecting to it. Panes
/// whose terminal ended are the server's to remove.
public struct RestorePlan: Equatable, Sendable {
    /// Panes whose session is still running.
    public var attach: [PaneSession] = []
    /// Panes that never got a session, in available repositories.
    public var create: [PaneId] = []

    public init() {}

    /// Plans `server`'s panes against the sessions that server listed.
    public static func plan(_ state: AppState, server: ServerId, sessions: [LiveSession]) -> RestorePlan {
        let live = Set(sessions)
        var plan = RestorePlan()
        for repository in state.repositories where repository.serverId == server {
            for pane in repository.tabs.flatMap(\.panes) {
                guard case .terminal(let session) = pane.content else { continue }
                if let session {
                    if live.contains(LiveSession(repository: repository.id, session: session)) {
                        plan.attach.append(PaneSession(pane.id, session))
                    }
                } else if repository.status == .available {
                    plan.create.append(pane.id)
                }
            }
        }
        return plan
    }
}

// MARK: Store

/// Reads and writes `state.json`.
public enum AppStateStore {
    /// The saved state, or a fresh one when there is no file. A file that
    /// does not load is an error naming it, and is left as it is.
    public static func load(_ url: URL) throws -> AppState {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return try AppState.bootstrap()
        } catch {
            throw AppError.io(path: url.path, message: error.localizedDescription)
        }
        do {
            return try decode(data)
        } catch {
            throw AppError.json(path: url.path, message: SettingsJSON.describe(error))
        }
    }

    public static func decode(_ data: Data) throws -> AppState {
        try JSONDecoder().decode(AppState.self, from: data)
    }

    public static func encode(_ state: AppState) throws -> Data {
        try SettingsJSON.encode(state)
    }

    /// Replaces the file atomically, readable only by this user.
    public static func save(_ state: AppState, to url: URL) throws {
        do {
            try AtomicFile.write(encode(state), to: url)
        } catch {
            throw AppError.io(path: url.path, message: error.localizedDescription)
        }
    }
}
