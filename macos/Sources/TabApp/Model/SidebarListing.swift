import Foundation
import TabCore

/// What the sidebar lists, grouped by host: Home terminals as cards, then
/// each project's header with its primary checkout and worktrees as cards.
/// Pure, so the order and the name filter are tested without views.
public struct SidebarListing: Equatable {
    public struct Group: Equatable {
        public var project: ProjectId
        /// Cards under the header: the project itself (primary) and its
        /// worktrees. Empty for a missing folder.
        public var cards: [Card]
    }

    public struct Card: Equatable {
        public var project: ProjectId
        /// The repository's own checkout, as opposed to a worktree.
        public var primary: Bool
    }

    /// A card the number shortcuts (Cmd+1–9) jump to.
    public enum Target: Hashable {
        case tab(TabId)
        case project(ProjectId)
    }

    public struct Host: Equatable {
        public var server: ServerId
        public var terminals: [(project: ProjectId, tab: TabId)]
        public var groups: [Group]
        /// The Open Tabs layout's cards in order: the open tabs, oldest
        /// first. Nil when the sidebar groups by project.
        public var openTabs: [Target]?
        /// The Projects layout's groups: each of `groups` with only its open
        /// cards, in the Open Tabs order. Nil in the Open Tabs layout.
        public var openGroups: [Group]?

        public static func == (left: Host, right: Host) -> Bool {
            left.server == right.server && left.groups == right.groups && left.openTabs == right.openTabs
                && left.openGroups == right.openGroups
                && left.terminals.map(\.tab) == right.terminals.map(\.tab)
                && left.terminals.map(\.project) == right.terminals.map(\.project)
        }

        public var targets: [Target] {
            if let openTabs { return openTabs }
            return terminals.map { .tab($0.tab) } + (openGroups ?? groups).flatMap { $0.cards.map { .project($0.project) } }
        }
    }

    public var hosts: [Host]
    /// Coordinated projects, listed at the root above every host, whichever
    /// computer keeps them.
    public var coordinatedProjects: [ProjectId] = []
    public var terminals: [(project: ProjectId, tab: TabId)] { hosts.flatMap(\.terminals) }
    public var groups: [Group] { hosts.flatMap(\.groups) }

    public static func == (left: SidebarListing, right: SidebarListing) -> Bool {
        left.hosts == right.hosts && left.coordinatedProjects == right.coordinatedProjects
    }

    /// Cards in sidebar order, for the number shortcuts: the coordinated projects first.
    public var targets: [Target] {
        coordinatedProjects.map { .project($0) } + hosts.flatMap(\.targets)
    }

    /// Top-level projects in sidebar order, for Ctrl+1–9 and next/previous.
    public var projects: [ProjectId] { groups.map(\.project) }
}

/// Builds the listing from the model's state.
public struct SidebarListingBuilder {
    public var state: AppState
    public var appearance: Appearance
    public var servers: [ServerEntry]
    /// The name filter; empty lists everything.
    public var query: String
    /// Projects known to be Git repositories.
    public var repositories: Set<ProjectId>
    /// What the servers last said of their coordinated projects.
    public var coordinated: [ProjectId: CoordinatedProjectSnapshot]

    public init(state: AppState, appearance: Appearance, servers: [ServerEntry], query: String,
                repositories: Set<ProjectId>, coordinated: [ProjectId: CoordinatedProjectSnapshot] = [:]) {
        self.state = state
        self.appearance = appearance
        self.servers = servers
        self.query = query
        self.repositories = repositories
        self.coordinated = coordinated
    }

    public func build() -> SidebarListing {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        let terminals = standaloneTerminals().filter { project, tab in
            needle.isEmpty || hostMatches(project.serverId, needle) || matches(terminalTitle(project, tab), needle)
        }.map { (project: $0.0.id, tab: $0.1.id) }
        var groups: [SidebarListing.Group] = []
        for parent in listedParents() {
            var cards: [SidebarListing.Card] = []
            if parent.status == .available {
                cards.append(SidebarListing.Card(project: parent.id, primary: repositories.contains(parent.id)))
                cards += children(of: parent.id).map { SidebarListing.Card(project: $0.id, primary: false) }
            }
            if !needle.isEmpty, !hostMatches(parent.serverId, needle) {
                let parentMatches = matches(title(parent), needle)
                if !parentMatches {
                    cards = cards.filter { card in
                        guard let project = state.project(card.project), !card.primary else { return false }
                        return matches(project.name, needle)
                    }
                    if cards.isEmpty { continue }
                }
            }
            groups.append(SidebarListing.Group(project: parent.id, cards: cards))
        }
        var serverOrder: [ServerId] = [.local] + servers.map(\.id)
        for project in state.projects where !serverOrder.contains(project.serverId) {
            serverOrder.append(project.serverId)
        }
        let hosts = serverOrder.compactMap { server -> SidebarListing.Host? in
            let hostTerminals = terminals.filter { state.project($0.project)?.serverId == server }
            let hostGroups = groups.filter { state.project($0.project)?.serverId == server }
            guard !hostTerminals.isEmpty || !hostGroups.isEmpty else { return nil }
            var host = SidebarListing.Host(server: server, terminals: hostTerminals, groups: hostGroups)
            switch appearance.sidebarLayout {
            case .tabs: host.openTabs = openTabs(host)
            case .projects: host.openGroups = openGroups(host)
            }
            return host
        }
        return SidebarListing(hosts: hosts, coordinatedProjects: coordinatedProjects(needle))
    }

    /// Every computer's coordinated projects not archived, oldest first. A
    /// project whose settings aren't read yet counts as not archived, so none
    /// vanish while their server connects.
    func coordinatedProjects(_ needle: String) -> [ProjectId] {
        let projects = state.projects.enumerated().filter { _, project in
            guard project.isCoordinated, coordinated[project.id]?.config.archived != true else { return false }
            return needle.isEmpty || hostMatches(project.serverId, needle) || matches(coordinatedName(project), needle)
        }
        return projects.sorted { left, right in
            let leftDate = coordinated[left.element.id]?.config.createdAt ?? left.element.createdAt ?? .distantPast
            let rightDate = coordinated[right.element.id]?.config.createdAt ?? right.element.createdAt ?? .distantPast
            return leftDate != rightDate ? leftDate < rightDate : left.offset < right.offset
        }.map(\.element.id)
    }

    /// A coordinated project's name, as its settings give it once read.
    public func coordinatedName(_ project: Project) -> String {
        coordinated[project.id]?.config.name ?? project.name
    }

    /// `host`'s cards with a pane open, by when their tab opened. Tabs saved
    /// before Tab recorded that come first, in the grouped order.
    func openTabs(_ host: SidebarListing.Host) -> [SidebarListing.Target] {
        let terminals = host.terminals.map { entry -> (SidebarListing.Target, Date?) in
            (.tab(entry.tab), state.project(entry.project)?.tabs.first { $0.id == entry.tab }?.createdAt)
        }
        let cards = host.groups.flatMap(\.cards).compactMap { card -> (SidebarListing.Target, Date?)? in
            let tabs = state.project(card.project)?.tabs.filter { !$0.panes.isEmpty } ?? []
            guard !tabs.isEmpty else { return nil }
            // An undated tab is older than any dated one.
            return (.project(card.project), tabs.contains { $0.createdAt == nil } ? nil : tabs.compactMap(\.createdAt).min())
        }
        let open = terminals + cards
        return open.enumerated().sorted { left, right in
            switch (left.element.1, right.element.1) {
            case let (l?, r?) where l != r: return l < r
            case (nil, _?): return true
            case (_?, nil): return false
            default: return left.offset < right.offset
            }
        }.map(\.element.0)
    }

    /// `host`'s groups with only the cards that have a pane open, in the
    /// Open Tabs order, so grouping by project shows the same tabs.
    func openGroups(_ host: SidebarListing.Host) -> [SidebarListing.Group] {
        let rank = Dictionary(openTabs(host).enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        return host.groups.map { group in
            var open = group
            open.cards = group.cards
                .compactMap { card in rank[.project(card.project)].map { (card, $0) } }
                .sorted { $0.1 < $1.1 }
                .map(\.0)
            return open
        }
    }

    /// The name a project goes by: another computer's Home by its server.
    public func title(_ project: Project) -> String {
        if project.isRemoteHome, let server = servers.first(where: { $0.id == project.serverId }) {
            return server.name
        }
        return project.name
    }

    /// The heading a host goes by in the sidebar.
    public func hostTitle(_ server: ServerId) -> String {
        if server.isLocal { return "This Mac" }
        return servers.first(where: { $0.id == server })?.name ?? "Remote"
    }

    /// Whether the filter names the host: then it keeps all the host's rows.
    private func hostMatches(_ server: ServerId, _ needle: String) -> Bool {
        matches(hostTitle(server), needle)
    }

    private func matches(_ text: String, _ needle: String) -> Bool {
        text.lowercased().contains(needle)
    }

    private func terminalTitle(_ project: Project, _ tab: Tab) -> String {
        tab.title(active: state.shownPane(tab))
    }

    /// Home tabs: this computer's always, other computers' with their host.
    func standaloneTerminals() -> [(Project, Tab)] {
        state.projects.filter { project in
            project.home && (project.serverId.isLocal || appearance.sidebarHost.matches(project.serverId))
        }.flatMap { project in project.tabs.map { (project, $0) } }
    }

    /// Whether the project has worktrees: a repository, or one with
    /// worktree projects.
    public func hasWorktrees(_ project: Project) -> Bool {
        guard !project.home, project.parentId == nil else { return false }
        return repositories.contains(project.id) || state.projects.contains { $0.parentId == project.id }
    }

    public func children(of parent: ProjectId) -> [Project] {
        state.projects.filter { $0.parentId == parent }
    }

    /// Top-level projects the workspace and host filters list, in sidebar
    /// order: this computer's first, each server's Home first among its own.
    /// `everyHost` lists every computer's projects, for pickers that open
    /// panes anywhere whichever computer the sidebar shows.
    public func listedParents(everyHost: Bool = false) -> [Project] {
        var parents = state.projects.filter { project in
            project.parentId == nil
                && !project.isCoordinated
                && (!project.home || project.isRemoteHome)
                && state.isListed(project)
                && (everyHost || appearance.sidebarHost.matches(project.serverId))
        }
        sort(&parents)
        let byServer = state.remoteServersSelected || appearance.sidebarProjectOrder != .manual
        let serverIndex: (Project) -> Int = { project in
            guard byServer else { return 0 }
            return (servers.firstIndex { $0.id == project.serverId }).map { $0 + 1 } ?? 0
        }
        return parents.enumerated().sorted { left, right in
            let leftKey = (left.element.serverId.isLocal ? 0 : 1, serverIndex(left.element))
            let rightKey = (right.element.serverId.isLocal ? 0 : 1, serverIndex(right.element))
            if leftKey != rightKey { return leftKey < rightKey }
            return left.offset < right.offset
        }.map(\.element)
    }

    private func sort(_ projects: inout [Project]) {
        switch appearance.sidebarProjectOrder {
        case .manual:
            return
        case .name, .nameDescending:
            let descending = appearance.sidebarProjectOrder == .nameDescending
            projects.sort { left, right in
                if left.home != right.home { return left.home }
                let order = left.name.localizedStandardCompare(right.name)
                return descending ? order == .orderedDescending : order == .orderedAscending
            }
        case .recentlyActive:
            let recent = Dictionary(appearance.projectRecent.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
            projects = projects.enumerated().sorted { left, right in
                if left.element.home != right.element.home { return left.element.home }
                let leftRank = recent[left.element.id] ?? Int.max
                let rightRank = recent[right.element.id] ?? Int.max
                return leftRank != rightRank ? leftRank < rightRank : left.offset < right.offset
            }.map(\.element)
        case .dateAdded:
            projects = projects.enumerated().sorted { left, right in
                if left.element.home != right.element.home { return left.element.home }
                let leftDate = left.element.createdAt ?? .distantPast
                let rightDate = right.element.createdAt ?? .distantPast
                return leftDate != rightDate ? leftDate < rightDate : left.offset < right.offset
            }.map(\.element)
        }
    }
}
