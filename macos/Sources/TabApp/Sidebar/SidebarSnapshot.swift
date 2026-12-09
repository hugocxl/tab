import AppKit
import TabCore

/// Everything the sidebar draws, compared before rebuilding so unrelated
/// model changes cost one comparison.
struct SidebarSnapshot: Equatable {
    struct CardEntry: Equatable {
        var target: SidebarListing.Target
        var data: ActivityCardData
        /// The repository the Open Tabs layout names on the card's first row.
        var header: CardHeader?
    }

    struct CardHeader: Equatable {
        var repository: RepositoryId
        var title: String
        /// Compared by identity, so a changed icon redraws the card.
        var icon: NSImage?
    }

    struct CreatingEntry: Equatable {
        var id: UUID
        var name: String
        var detail: String
        var selected: Bool
        var header: CardHeader?
    }

    struct GroupEntry: Equatable {
        var repository: RepositoryId
        var title: String
        var icon: NSImage?
        var canCreateWorktree: Bool
        var cards: [CardEntry]
        var creating: [CreatingEntry]
    }

    struct HostEntry: Equatable {
        var server: ServerId
        var title: String
        var terminals: [CardEntry]
        var groups: [GroupEntry]
        /// The Open Tabs layout's cards, in the listing's order.
        var openTabs: [CardEntry]?
    }

    var expanded: Bool
    var hints: ChordModifiers?
    /// The name filter, which the headers mark where it matched.
    var query: String
    var showsHostHeaders: Bool
    var hosts: [HostEntry]
    /// Whether the root Projects section shows: only when a project is listed.
    /// New Project stays in the sidebar's + menu.
    var showsProjects: Bool
    /// The projects' cards, at the root above every host.
    var projects: [CardEntry]

    @MainActor
    init(model: AppModel) {
        expanded = model.sidebarExpanded
        hints = model.shortcutHints
        query = model.nameFilter
        let listing = model.sidebarListing
        /// A real repository's name; Home is no repository worth naming on every card.
        func header(_ repository: Repository) -> CardHeader? {
            let root = repository.parentId.flatMap { model.state.repository($0) } ?? repository
            return root.home ? nil : CardHeader(repository: root.id, title: model.title(of: root), icon: model.repositoryIcon(root.id))
        }
        let hosts = listing.hosts.map { host in
            let terminals = host.terminals.compactMap { entry -> CardEntry? in
                guard let repository = model.state.repository(entry.repository),
                      let tab = repository.tabs.first(where: { $0.id == entry.tab }) else { return nil }
                return CardEntry(target: .tab(entry.tab),
                                 data: ActivityCardData.make(repository: repository, tab: tab, primary: false, model: model))
            }
            // Grouping by repository draws only the open cards, like Open Tabs does.
            let groups = (host.openGroups ?? host.groups).compactMap { group -> GroupEntry? in
                guard let repository = model.state.repository(group.repository) else { return nil }
                let cards = group.cards.compactMap { card -> CardEntry? in
                    guard let target = model.state.repository(card.repository) else { return nil }
                    return CardEntry(target: .repository(card.repository),
                                     data: ActivityCardData.make(repository: target, tab: nil, primary: card.primary, model: model))
                }
                let creating = model.worktreeCreations
                    .filter { $0.parent == repository.id }
                    .map { creation in
                        let detail: String
                        if let pr = creation.pullRequest {
                            detail = "#\(pr) · Creating…"
                        } else if let base = creation.base, !base.isEmpty {
                            detail = "← \(base)"
                        } else {
                            detail = creation.status
                        }
                        return CreatingEntry(
                            id: creation.id,
                            name: creation.name,
                            detail: detail,
                            selected: model.selectedWorktreeCreation == creation.id,
                            header: model.appearance.sidebarLayout == .tabs ? header(repository) : nil
                        )
                    }
                return GroupEntry(
                    repository: repository.id, title: model.title(of: repository),
                    icon: model.repositoryIcon(repository.id),
                    canCreateWorktree: repository.status == .available && (model.shownGit(repository.id)?.isRepository ?? false),
                    cards: cards, creating: creating
                )
            }
            let openTabs = host.openTabs.map { order -> [CardEntry] in
                var repositories: [SidebarListing.Target: RepositoryId] = [:]
                for entry in host.terminals { repositories[.tab(entry.tab)] = entry.repository }
                for card in host.groups.flatMap(\.cards) { repositories[.repository(card.repository)] = card.repository }
                let cards = Dictionary((terminals + groups.flatMap(\.cards)).map { ($0.target, $0) }, uniquingKeysWith: { first, _ in first })
                return order.compactMap { target in
                    guard var card = cards[target], let repository = repositories[target].flatMap({ model.state.repository($0) }) else { return nil }
                    card.header = header(repository)
                    return card
                }
            }
            return HostEntry(server: host.server, title: host.server.isLocal ? "This Mac" : model.serverName(host.server) ?? "Remote",
                             terminals: terminals, groups: groups, openTabs: openTabs)
        }
        // A repository, or a computer, with no tab open shows nothing in either layout.
        switch model.appearance.sidebarLayout {
        case .tabs:
            self.hosts = hosts.filter { !($0.openTabs?.isEmpty ?? true) || $0.groups.contains { !$0.creating.isEmpty } }
        case .repositories:
            self.hosts = hosts.map { host in
                var host = host
                host.groups.removeAll { $0.cards.isEmpty && $0.creating.isEmpty }
                return host
            }.filter { !$0.terminals.isEmpty || !$0.groups.isEmpty }
        }
        showsHostHeaders = self.hosts.count > 1
        let showsHost = model.hasMultipleHostsConfigured
        projects = listing.projects.compactMap { id in
            guard let repository = model.state.repository(id) else { return nil }
            return CardEntry(target: .repository(id), data: ActivityCardData.project(repository: repository, showsHost: showsHost, model: model))
        }
        showsProjects = !projects.isEmpty
    }
}
