import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// A navigation tab's list. Repositories is the desktop sidebar's Open Tabs
/// layout: every open tab of every paired Mac but the projects', oldest first,
/// each card saying what runs there, where, and in which repository. With more
/// than one Mac, each gets a heading. Grouped by repository, it is the sidebar's
/// Repositories layout: Home's tabs, then each repository's under its header.
/// Projects is the sidebar's Projects section: each project's tab, named for it.
/// Search lists both, for the search tab.
final class TabListViewController: UICollectionViewController {
    /// Which tabs the list shows.
    enum Scope: String {
        case repositories, projects, search

        /// The navigation tabs that hold a list beside the chosen tab.
        static let navigation: [Scope] = [.repositories, .projects]

        var title: String {
            switch self {
            case .repositories: "Repositories"
            case .projects: "Projects"
            case .search: "Search"
            }
        }

        var image: UIImage? {
            switch self {
            case .repositories: AppIcon.folder.systemImage
            case .projects: AppIcon.layers.systemImage
            case .search: AppIcon.search.systemImage
            }
        }

        /// The list a card belongs in.
        init(_ card: TabCard) {
            self = card.repository.isProject ? .projects : .repositories
        }

        @MainActor func cards(on server: ServerModel) -> [TabCard] {
            switch self {
            case .repositories: server.repositoryCards
            case .projects: server.projectCards
            case .search: server.repositoryCards + server.projectCards
            }
        }

        /// The filters that make sense here: a project's tab holds agents only.
        var filters: [Shown] {
            switch self {
            case .repositories, .search: Shown.allCases
            case .projects: [.all, .attention]
            }
        }
    }

    let scope: Scope
    let app: AppModel
    private let preferences = Preferences.shared
    /// A Mac's Home tabs, or with grouping one repository's.
    private struct Section: Hashable {
        var server: ServerId
        var repository: RepositoryId?
    }
    private var dataSource: UICollectionViewDiffableDataSource<Section, TabId>!
    private var groupedRepositories: [RepositoryId: RepositoryDescriptor] = [:]
    /// Repositories whose tabs are hidden under their header, with how many.
    private var collapsedCounts: [RepositoryId: Int] = [:]
    private var grouped = false
    private var cards: [TabId: (server: ServerModel, card: TabCard)] = [:]
    /// The Macs with cards in the list, as the desktop's sidebar leaves out a computer with none.
    private var listedServers: [ServerId] = []
    /// Repository icons decoded once, with the bytes they came from.
    private var icons: [RepositoryId: (data: Data, image: UIImage?)] = [:]
    private var decodingIcons: Set<RepositoryId> = []
    private var filter = ""
    private let statusView = UIContentUnavailableView(configuration: .empty())
    /// What the list shows and, outside search, Settings: one button, so the title keeps its room.
    private let optionsButton = UIBarButtonItem()
    private lazy var newTabButton = makeNewTabButton()
    /// Which tabs the filter button lets through.
    enum Shown: CaseIterable {
        case all, agents, terminals, attention

        var title: String {
            switch self {
            case .all: "All Tabs"
            case .agents: "Agents"
            case .terminals: "Terminals"
            case .attention: "Needs Attention"
            }
        }

        /// What the list says when nothing is left.
        var emptyTitle: String {
            switch self {
            case .all: "No Open Tabs"
            case .agents: "No Agents"
            case .terminals: "No Terminals"
            case .attention: "Nothing Needs Attention"
            }
        }

        /// The same marks as the New Pane menus.
        var image: UIImage? {
            switch self {
            case .all: UIImage(systemName: "rectangle.stack")
            case .agents: PaneKind.agent.symbol.systemImage
            case .terminals: PaneKind.terminal.symbol.systemImage
            case .attention: AppIcon.circleAlert.systemImage
            }
        }

        func admits(_ card: TabCard) -> Bool {
            switch self {
            case .all: true
            case .agents: card.panes.contains { if case .agent = $0.kind { true } else { false } }
            case .terminals: card.panes.contains { $0.kind == .terminal }
            case .attention: card.needsAttention
            }
        }
    }
    private var shown = Shown.all
    /// The one Mac whose tabs show; nil for all of them.
    private var shownServer: ServerId?
    /// Shows a tab in the detail column, on a pane when one is given.
    var onOpen: ((ServerModel, TabCard, PaneId?) -> Void)?
    var onSettings: (() -> Void)?
    var onPair: (() -> Void)?
    private(set) var selected: TabId?
    /// A project just made here, opened once its Mac reports its tab.
    var awaitedProject: (server: ServerModel, project: ProjectId)?
    /// The tab shown last time, reopened on an iPad once its Mac reports it.
    private var restoring = LastTab.load()

    private struct LastTab: Codable {
        var server: UUID
        var tab: UUID

        static let key = "lastTab"

        static func load() -> LastTab? {
            guard UIDevice.current.userInterfaceIdiom == .pad, let data = UserDefaults.standard.data(forKey: key) else {
                return nil
            }
            return try? JSONDecoder().decode(LastTab.self, from: data)
        }

        func save() {
            guard let data = try? JSONEncoder().encode(self) else { return }
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    init(app: AppModel, scope: Scope) {
        self.app = app
        self.scope = scope
        super.init(collectionViewLayout: UICollectionViewLayout())
        // Search opens tabs in their own list, which reopens the last one.
        if scope == .search { restoring = nil }
        let layout = UICollectionViewCompositionalLayout { [weak self] index, environment in
            var configuration = UICollectionLayoutListConfiguration(appearance: .plain)
            configuration.backgroundColor = .clear
            configuration.headerMode = self?.showsHeader(section: index) ?? false ? .supplementary : .none
            configuration.trailingSwipeActionsConfigurationProvider = { path in self?.swipeActions(path) }
            configuration.leadingSwipeActionsConfigurationProvider = { path in self?.leadingSwipeActions(path) }
            // A hairline between cards, as wide as a card's fill, except beside
            // the selected one and after the last.
            configuration.itemSeparatorHandler = { path, separators in
                guard let self else { return separators }
                var separators = separators
                let next = IndexPath(item: path.item + 1, section: path.section)
                let selected = Set(self.collectionView.indexPathsForSelectedItems ?? [])
                let isLast = path.item + 1 >= self.collectionView.numberOfItems(inSection: path.section)
                if isLast || selected.contains(path) || selected.contains(next) { separators.bottomSeparatorVisibility = .hidden }
                separators.topSeparatorVisibility = .hidden
                let inset = TabCardCell.cardInset
                separators.bottomSeparatorInsets = NSDirectionalEdgeInsets(top: 0, leading: inset, bottom: 0, trailing: inset)
                return separators
            }
            return .list(using: configuration, layoutEnvironment: environment)
        }
        collectionView.collectionViewLayout = layout
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.navigationBar.prefersLargeTitles = false
        navigationController?.setToolbarHidden(true, animated: animated)
        // Back from a phone's tab, which hid the navigation tabs.
        tabBarController?.setTabBarHidden(false, animated: animated)
        if splitViewController?.isCollapsed ?? true, let selection = collectionView.indexPathsForSelectedItems {
            selection.forEach { collectionView.deselectItem(at: $0, animated: animated) }
        }
    }

    private var isPhone: Bool { traitCollection.userInterfaceIdiom == .phone }

    override func viewDidLoad() {
        super.viewDidLoad()
        // A leading title, the same on every navigation tab: a centered one
        // beside several buttons moves aside or truncates.
        navigationItem.largeTitleDisplayMode = .inline
        // Clear, so an iPad's sidebar shows its own material.
        collectionView.backgroundColor = isPhone ? .systemBackground : .clear
        // Cards fade under the bar instead of meeting a hairline.
        collectionView.topEdgeEffect.style = .soft
        configureDataSource()
        // A phone searches from its search tab; an iPad's sidebar keeps its own field.
        if scope == .search || !isPhone {
            let search = UISearchController()
            search.searchResultsUpdater = self
            search.obscuresBackgroundDuringPresentation = false
            search.searchBar.placeholder = scope == .search ? "Search Tabs" : "Search"
            navigationItem.searchController = search
            // Below the bar's buttons in a sidebar.
            navigationItem.preferredSearchBarPlacement = scope == .search ? .automatic : .stacked
        }
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak self, weak refresh] _ in self?.refresh(refresh) }, for: .valueChanged)
        collectionView.refreshControl = refresh
        // Card sizes follow Dynamic Type, which a cell reads only when configured.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _: UITraitCollection) in
            var snapshot = self.dataSource.snapshot()
            snapshot.reconfigureItems(snapshot.itemIdentifiers)
            self.dataSource.apply(snapshot, animatingDifferences: false)
            self.collectionView.collectionViewLayout.invalidateLayout()
        }

        optionsButton.title = scope == .search ? "Filter" : "Options"
        optionsButton.accessibilityLabel = optionsButton.title
        navigationItem.rightBarButtonItems = [optionsButton]

        statusView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusView)
        NSLayoutConstraint.activate([
            statusView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            statusView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
        ])
    }

    /// Pull to refresh: every Mac connects now or reads its tabs again.
    private func refresh(_ control: UIRefreshControl?) {
        let servers = app.servers
        Task {
            await withTaskGroup { group in
                for server in servers { group.addTask { await server.refresh() } }
            }
            control?.endRefreshing()
        }
    }

    override func updateProperties() {
        super.updateProperties()
        let servers = visibleServers
        // Every list keeps its own title; one Mac's name and status follow it.
        title = scope.title
        let filtering = shown != .all || shownServer != nil
        // While a filter hides tabs, the button says so.
        optionsButton.image = filtering ? UIImage(systemName: "line.3.horizontal.decrease.circle.fill")
            : scope == .search ? UIImage(systemName: "line.3.horizontal.decrease") : AppIcon.ellipsis.systemImage
        optionsButton.accessibilityValue = filtering ? "Filtered" : nil
        optionsButton.menu = optionsMenu()
        // A project's tab takes no new panes, so the Projects list makes projects instead.
        switch scope {
        case .repositories: navigationItem.rightBarButtonItems = [newTabButton, .fixedSpace(0), optionsButton]
        case .projects: navigationItem.rightBarButtonItems = [makeNewProjectButton(), .fixedSpace(0), optionsButton]
        case .search: navigationItem.rightBarButtonItems = [optionsButton]
        }
        newTabButton.isEnabled = app.servers.contains { $0.board != nil }
        newTabButton.menu = newTabMenu()
        apply(servers)
        openAwaitedProject()
        // One Mac's name and status follow the title: the only one listed, or the only one paired.
        let named = listedServers.count == 1 ? servers.first { $0.id == listedServers[0] } : servers.count == 1 ? servers.first : nil
        navigationItem.subtitle = named.map { "\($0.server.name) · \(Self.describe($0.status))" }
        updateHeaders()
    }

    /// A repository's section always has its header; Home's names its Mac when
    /// more than one has cards to list.
    private func showsHeader(section index: Int) -> Bool {
        guard let dataSource, let section = dataSource.sectionIdentifier(for: index) else { return false }
        return section.repository != nil || listedServers.count > 1
    }

    /// Headers aren't items, so a snapshot never reconfigures them; their Mac's
    /// status is read here, where a change brings the next update.
    private func updateHeaders() {
        let kind = UICollectionView.elementKindSectionHeader
        for path in collectionView.indexPathsForVisibleSupplementaryElements(ofKind: kind) {
            guard let header = collectionView.supplementaryView(forElementKind: kind, at: path) as? TabSectionHeader,
                  let section = dataSource.sectionIdentifier(for: path.section) else { continue }
            configure(header, for: section)
        }
        // Also for headers scrolled out of view, so they're right when they return.
        for server in app.servers { _ = server.status }
    }

    private func configure(_ header: TabSectionHeader, for section: Section) {
        guard let server = app.server(section.server) else { return }
        var content = UIListContentConfiguration.header()
        content.prefersSideBySideTextAndSecondaryText = true
        guard let id = section.repository, let repository = groupedRepositories[id] else {
            content.text = server.server.name
            content.secondaryText = Self.describe(server.status)
            header.contentConfiguration = content
            header.showMac()
            return
        }
        let hidden = collapsedCounts[id]
        content.text = repository.name
        // With several Macs, which one the repository is on; collapsed, how many tabs it hides.
        let mac = listedServers.count > 1 ? server.server.name : nil
        let count = hidden.map { $0 == 1 ? "1 tab" : "\($0) tabs" }
        content.secondaryText = [mac, count].compactMap { $0 }.joined(separator: " · ")
        let icon = self.icon(id, on: server)
        content.image = icon ?? AppIcon.folder.systemImage
        content.imageProperties.tintColor = icon == nil ? AppIcon.folder.color() : nil
        let side = CardStyle.iconSide
        content.imageProperties.maximumSize = CGSize(width: side, height: side)
        content.imageProperties.cornerRadius = 4
        header.contentConfiguration = content
        header.showRepository(repository.name, collapsed: hidden != nil, menu: repositoryMenu(repository, on: server)) { [weak self] in
            guard let self else { return }
            // While searching every group is open, so collapsing waits for the search to end.
            guard filter.isEmpty else { return }
            if preferences.collapsedRepositories.remove(id) == nil { preferences.collapsedRepositories.insert(id) }
        }
    }

    /// A repository header's menu: new panes and worktrees in the repository, as
    /// the desktop header's menu and New Worktree button offer, its terminals
    /// no tab shows, and managing it and its worktrees as the sidebar does.
    private func repositoryMenu(_ repository: RepositoryDescriptor, on server: ServerModel) -> UIMenu {
        let panes = NewPaneMenu.elements(on: server) { [weak self] kind, provider in
            self?.newPane(kind, provider: provider, in: repository.id, on: server)
        }
        var children: [UIMenuElement] = [
            UIMenu(title: "New Pane", image: UIImage(systemName: "plus.square.on.square"), children: panes),
        ]
        if (server.gitSummaries[repository.id] ?? nil) != nil {
            children.append(UIAction(title: "New Worktree…", image: AppIcon.gitBranch.systemImage) { [weak self] _ in
                self?.showNewTab(kind: nil, on: server, location: repository.id, checkout: .worktree)
            })
        }
        children.append(UIAction(title: "Detached Terminals…", image: PaneKind.terminal.symbol.systemImage) { [weak self] _ in
            self?.showDetachedTerminals(in: repository, on: server)
        })
        let worktrees = server.repositories.filter { $0.parentId == repository.id }
        if !worktrees.isEmpty {
            children.append(UIMenu(title: "Worktrees", image: AppIcon.gitBranch.systemImage, children: worktrees.map { worktree in
                UIMenu(title: worktree.name, subtitle: ServerModel.abbreviate(worktree.directory), children: [
                    UIAction(title: "Rename…", image: AppIcon.pencil.systemImage) { [weak self] _ in
                        self?.rename(worktree, on: server)
                    },
                    UIAction(title: "Prune Missing Worktree…", image: AppIcon.trash.systemImage, attributes: .destructive) {
                        [weak self] _ in self?.prune(worktree, on: server)
                    },
                ])
            }))
        }
        children.append(UIMenu(options: .displayInline, children: [
            UIAction(title: "Copy Path", image: AppIcon.copy.systemImage) { _ in
                UIPasteboard.general.string = repository.directory.rawValue
            },
            UIAction(title: "Rename…", image: AppIcon.pencil.systemImage) { [weak self] _ in
                self?.rename(repository, on: server)
            },
            UIAction(title: "Add Repository…", image: AppIcon.folderPlus.systemImage) { [weak self] _ in
                self?.showAddRepository(on: server)
            },
        ]))
        children.append(UIMenu(options: .displayInline, children: [
            UIAction(title: "Remove Repository…", image: AppIcon.trash.systemImage, attributes: .destructive) { [weak self] _ in
                self?.remove(repository, on: server)
            },
        ]))
        return UIMenu(title: repository.name, children: children)
    }

    static func describe(_ status: ServerModel.Status) -> String {
        switch status {
        case .connected: "Connected"
        case .connecting: "Connecting…"
        case .offline: "Offline · retrying"
        case .needsPairing: "Not paired"
        }
    }

    /// The paired Macs the list shows: the chosen one, else all of them.
    private var visibleServers: [ServerModel] {
        let servers = app.servers
        guard let shownServer, let server = servers.first(where: { $0.id == shownServer }) else { return servers }
        return [server]
    }

    private func show(server: ServerId?) {
        shownServer = server
        // Headings come and go with the number of Macs shown.
        collectionView.collectionViewLayout.invalidateLayout()
        setNeedsUpdateProperties()
    }

    /// Which tabs show, by what runs in them and, with more than one, by Mac; then Settings.
    private func optionsMenu() -> UIMenu {
        let kinds = scope.filters.map { kind in
            UIAction(title: kind == .all && scope == .projects ? "All Projects" : kind.title, image: kind.image,
                     state: shown == kind ? .on : .off) { [weak self] _ in
                self?.shown = kind
                self?.setNeedsUpdateProperties()
            }
        }
        let grouping = UIAction(title: "Group by Repository", image: AppIcon.folder.systemImage,
                                state: preferences.groupsByRepository ? .on : .off) { [weak self] _ in
            self?.preferences.groupsByRepository.toggle()
        }
        var children: [UIMenuElement] = [UIMenu(title: "Show", options: .displayInline, children: kinds)]
        if scope == .repositories { children.append(UIMenu(options: .displayInline, children: [grouping])) }
        let servers = app.servers
        if servers.count > 1 {
            let all = UIAction(title: "All Macs", image: UIImage(systemName: "laptopcomputer.and.iphone"),
                               state: shownServer == nil ? .on : .off) { [weak self] _ in
                self?.show(server: nil)
            }
            let macs = servers.map { model in
                UIAction(title: model.server.name, subtitle: Self.describe(model.status),
                         image: UIImage(systemName: "laptopcomputer"),
                         state: shownServer == model.id ? .on : .off) { [weak self] _ in
                    self?.show(server: model.id)
                    model.retryNow()
                }
            }
            children.append(UIMenu(options: .displayInline, children: [all] + macs))
        }
        if scope != .search {
            children.append(UIMenu(options: .displayInline, children: [
                UIAction(title: "Settings", image: UIImage(systemName: "gearshape")) { [weak self] _ in self?.onSettings?() },
            ]))
        }
        return UIMenu(children: children)
    }

    // MARK: Repositories

    private func rename(_ repository: RepositoryDescriptor, on server: ServerModel) {
        let noun = repository.kind == .worktree ? "Worktree" : "Repository"
        let alert = UIAlertController(title: "Rename \(noun)", message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = repository.name
            field.placeholder = "Name"
            field.autocapitalizationType = .none
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        let rename = UIAlertAction(title: "Rename", style: .default) { [weak self, weak alert] _ in
            let name = alert?.textFields?.first?.text ?? ""
            self?.run("Couldn't Rename the \(noun)") { try await server.renameRepository(repository.id, to: name) }
        }
        alert.addAction(rename)
        alert.preferredAction = rename
        present(alert, animated: true)
    }

    private func remove(_ repository: RepositoryDescriptor, on server: ServerModel) {
        let alert = UIAlertController(
            title: "Remove “\(repository.name)”?",
            message: "Its terminals end and it leaves Tab on every device. Its folder and files stay where they are.",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Remove Repository", style: .destructive) { [weak self] _ in
            self?.run("Couldn't Remove the Repository") { try await server.removeRepository(repository.id) }
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(alert, animated: true)
    }

    private func prune(_ worktree: RepositoryDescriptor, on server: ServerModel) {
        let alert = UIAlertController(
            title: "Prune “\(worktree.name)”?",
            message: "For a worktree whose folder was deleted outside Tab: Tab forgets it and its tabs.",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Prune", style: .destructive) { [weak self] _ in
            self?.run("Couldn't Prune the Worktree") { try await server.pruneWorktree(worktree.id) }
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(alert, animated: true)
    }

    /// Runs a change on the Mac, saying so when it fails.
    private func run(_ failure: String, _ change: @escaping () async throws -> Void) {
        Task {
            do {
                try await change()
            } catch {
                let alert = UIAlertController(title: failure, message: error.localizedDescription, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                present(alert, animated: true)
            }
        }
    }

    /// Where sheets open: over the split view, unless one shows already.
    private var sheetPresenter: UIViewController? {
        let presenter = splitViewController ?? navigationController ?? self
        return presenter.presentedViewController == nil ? presenter : nil
    }

    /// Browses the Mac's folders to add one as a repository.
    func showAddRepository(on server: ServerModel? = nil) {
        guard let server = server ?? newTabServer, let presenter = sheetPresenter else { return }
        FolderBrowserViewController.present(over: presenter, server: server) { [weak self] repository in
            self?.preferences.collapsedRepositories.remove(repository)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }

    /// Lists `repository`'s terminals no tab shows, to show one again.
    private func showDetachedTerminals(in repository: RepositoryDescriptor, on server: ServerModel) {
        guard let presenter = sheetPresenter else { return }
        DetachedTerminalsViewController.present(over: presenter, server: server, repository: repository) { [weak self] tab, pane in
            guard let card = server.cards.first(where: { $0.id == tab }) else { return }
            self?.open(card, on: server, focus: pane)
        }
    }

    // MARK: New tabs

    /// Opens the New Tab sheet: the desktop's New in Repository page as a form.
    private func makeNewTabButton() -> UIBarButtonItem {
        let item = UIBarButtonItem()
        item.primaryAction = UIAction(title: "New Tab", image: UIImage(systemName: "square.and.pencil")) { [weak self, weak item] _ in
            self?.showNewTab(kind: nil, source: item)
        }
        item.accessibilityLabel = "New Tab"
        return item
    }

    /// The New Tab button's long-press menu: a tab in Home at once, or a repository to add.
    private func newTabMenu() -> UIMenu? {
        guard let server = newTabServer else { return nil }
        let panes = NewPaneMenu.elements(on: server) { [weak self] kind, provider in self?.newTab(kind, provider: provider) }
        return UIMenu(children: [
            UIMenu(title: "New Tab in Home", options: .displayInline, children: panes),
            UIAction(title: "Add Repository…", image: AppIcon.folderPlus.systemImage) { [weak self] _ in
                self?.showAddRepository(on: server)
            },
        ])
    }

    /// The Mac new tabs open on: the chosen tab's, else the first connected one.
    private var newTabServer: ServerModel? {
        selected.flatMap { cards[$0]?.server } ?? app.servers.first(where: { $0.board != nil })
    }

    /// The New Tab sheet, on the chosen tab's Mac and in its repository, else
    /// the first connected Mac's Home. `kind` nil opens the kind used last.
    func showNewTab(kind: MobilePaneKind?, source: UIBarButtonItem? = nil) {
        let current = selected.flatMap { cards[$0] }
        guard let server = current?.server ?? app.servers.first(where: { $0.board != nil }) else { return }
        showNewTab(kind: kind, on: server, location: current?.card.repository.id, source: source)
    }

    private func showNewTab(kind: MobilePaneKind?, on server: ServerModel, location: RepositoryId?,
                            checkout: NewTabForm.Checkout? = nil, source: UIBarButtonItem? = nil) {
        let presenter = splitViewController ?? self
        guard presenter.presentedViewController == nil else { return }
        NewTabViewController.present(over: presenter, app: app, server: server, kind: kind, location: location,
                                     checkout: checkout, source: source) { [weak self] server, tab in
            guard let card = server.cards.first(where: { $0.id == tab }) else { return }
            self?.open(card, on: server)
        }
    }

    /// A terminal or agent tab in Home at once, for ⌘T, ⌥⌘A and the New Tab menu.
    func newTab(_ kind: MobilePaneKind, provider: AgentProviderConfig? = nil) {
        guard let server = newTabServer,
              let tab = try? server.newTab(kind, provider: provider, size: Size(cols: 80, rows: 24)),
              let card = server.cards.first(where: { $0.id == tab }) else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        open(card, on: server)
    }

    /// An agent tab in Home at once, on the provider chosen last.
    func newAgentTab() {
        guard let server = newTabServer, let provider = AgentChoiceMemory().choice(from: server.agentChoices) else { return }
        newTab(.agent(provider.kind), provider: provider)
    }

    /// A terminal or agent in `repository` at once, as a Home Screen quick
    /// action asks.
    func newTab(_ kind: MobilePaneKind, provider: AgentProviderConfig? = nil, in repository: RepositoryId, on server: ServerModel) {
        newPane(kind, provider: provider, in: repository, on: server)
    }

    /// A terminal or agent pane in `repository` at once, from its header: the
    /// repository's one tab gains it on the right, or it starts that tab.
    private func newPane(_ kind: MobilePaneKind, provider: AgentProviderConfig?, in repository: RepositoryId, on server: ServerModel) {
        preferences.collapsedRepositories.remove(repository)
        let size = Size(cols: 80, rows: 24)
        guard let tab = try? server.newTab(kind, provider: provider, in: repository, size: size),
              let card = server.cards.first(where: { $0.id == tab }) ?? server.cards.first(where: { $0.repository.id == repository })
        else { return }
        if server.repository(repository)?.home == false { RecentRepositories().note(repository, on: server.id) }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        // A repository's one tab shows the pane it gained last.
        let pane = card.id == tab ? nil : server.tab(card.id)?.tab.panes.last?.id
        open(card, on: server, focus: pane)
    }

    /// A pane in the card's tab at once, below its last, shown focused.
    private func newPane(_ kind: MobilePaneKind, provider: AgentProviderConfig?, in card: TabCard, on server: ServerModel) {
        let anchor = card.tab.panes.last?.id
        guard let pane = try? server.newPane(kind, provider: provider, repository: card.repository.id, beside: anchor,
                                             size: Size(cols: 80, rows: 24)),
              let updated = server.cards.first(where: { $0.tab.panes.contains { $0.id == pane } }) else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        open(updated, on: server, focus: pane)
    }

    // MARK: Keyboard navigation

    private var listedCards: [(server: ServerModel, card: TabCard)] {
        dataSource.snapshot().itemIdentifiers.compactMap { cards[$0] }
    }

    func selectTab(number: Int) {
        let listed = listedCards
        guard listed.indices.contains(number - 1) else { return }
        open(listed[number - 1].card, on: listed[number - 1].server)
    }

    func selectAdjacentTab(_ offset: Int) {
        let listed = listedCards
        guard !listed.isEmpty else { return }
        let current = listed.firstIndex { $0.card.id == selected }
        let next = current.map { ($0 + offset + listed.count) % listed.count } ?? (offset > 0 ? 0 : listed.count - 1)
        open(listed[next].card, on: listed[next].server)
    }

    /// Focuses the list's search field; false when it has none, as on a phone.
    @discardableResult
    func focusFilter() -> Bool {
        guard let search = navigationItem.searchController else { return false }
        search.isActive = true
        search.searchBar.becomeFirstResponder()
        return true
    }

    // MARK: Cards

    private func configureDataSource() {
        let cell = UICollectionView.CellRegistration<TabCardCell, TabId> { [weak self] cell, _, id in
            guard let self, let entry = cards[id] else { return }
            cell.configure(entry.card, icon: icon(entry.card.iconRepository, on: entry.server), showsRepository: !grouped)
            cell.onOpenPane = { [weak self] pane in
                guard let self, let entry = cards[id] else { return }
                // A project's card opens the project wherever it's tapped, its thread rows included.
                open(entry.card, on: entry.server, focus: entry.card.repository.isProject ? nil : pane)
            }
            cell.accessibilityCustomActions = accessibilityActions(entry.card, on: entry.server)
        }
        let header = UICollectionView.SupplementaryRegistration<TabSectionHeader>(
            elementKind: UICollectionView.elementKindSectionHeader) { [weak self] header, _, path in
            guard let self, let section = dataSource.sectionIdentifier(for: path.section) else { return }
            configure(header, for: section)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { view, path, id in
            view.dequeueConfiguredReusableCell(using: cell, for: path, item: id)
        }
        dataSource.supplementaryViewProvider = { view, _, path in
            view.dequeueConfiguredReusableSupplementary(using: header, for: path)
        }
    }

    /// The repository's icon, decoded once per icon the server finds, off
    /// the main thread and only as large as it is drawn; starts the search on
    /// first use. Until it's decoded, the icon it replaces shows.
    private func icon(_ repository: RepositoryId?, on server: ServerModel) -> UIImage? {
        guard let repository, let data = server.icon(repository) else { return nil }
        if let icon = icons[repository], icon.data == data { return icon.image }
        if decodingIcons.insert(repository).inserted {
            Task { [weak self] in
                let image = await Task.detached(priority: .userInitiated) {
                    SafeImage.thumbnail(data, maxPixelSize: SafeImage.iconPixelSize)
                        .map { UIImage(cgImage: $0, scale: CGFloat(SafeImage.iconPixelSize) / 32, orientation: .up) }
                }.value
                guard let self else { return }
                decodingIcons.remove(repository)
                icons[repository] = (data, image)
                var snapshot = dataSource.snapshot()
                snapshot.reconfigureItems(snapshot.itemIdentifiers)
                await dataSource.apply(snapshot, animatingDifferences: false)
                updateHeaders()
            }
        }
        return icons[repository]?.image
    }

    private func apply(_ servers: [ServerModel]) {
        var snapshot = NSDiffableDataSourceSnapshot<Section, TabId>()
        var next: [TabId: (ServerModel, TabCard)] = [:]
        var repositories: [RepositoryId: RepositoryDescriptor] = [:]
        var collapsed: [RepositoryId: Int] = [:]
        let grouping = scope == .repositories && preferences.groupsByRepository
        let query = filter.lowercased()
        // A search shows what it found in every repository.
        let collapsedRepositories = query.isEmpty ? preferences.collapsedRepositories : []
        let listing = servers.map { server in
            (server, scope.cards(on: server).filter { card in
                guard shown.admits(card) else { return false }
                guard !query.isEmpty else { return true }
                let fields = [card.title, card.location, card.branch, card.repositoryName, server.server.name] + card.rows.map(\.title)
                return fields.compactMap { $0 }.contains { $0.lowercased().contains(query) }
            })
        }.filter { !$0.1.isEmpty }
        let several = listing.count > 1
        for (server, cards) in listing {
            // Icons that arrived since: touching them registers the dependency.
            _ = server.repositoryIcons.count
            for card in cards { next[card.id] = (server, card) }
            let groups = grouping ? server.groups(cards) : [TabGroup(repository: nil, cards: cards)]
            // With several Macs listed, each keeps its Home section for its heading.
            if several, groups.first.map({ $0.repository != nil }) ?? true {
                snapshot.appendSections([Section(server: server.id)])
            }
            for group in groups {
                let section = Section(server: server.id, repository: group.repository?.id)
                snapshot.appendSections([section])
                if let repository = group.repository {
                    repositories[repository.id] = repository
                    if collapsedRepositories.contains(repository.id) {
                        collapsed[repository.id] = group.cards.count
                        continue
                    }
                }
                snapshot.appendItems(group.cards.map(\.id), toSection: section)
            }
        }
        let listed = Set(snapshot.itemIdentifiers)
        let changed = listed.filter { id in cards[id].map { $0.card != next[id]?.1 } ?? false }
        let iconsArrived = servers.contains { server in server.repositoryIcons.contains { icons[$0.key]?.data != $0.value } }
        let regrouped = grouping != grouped
        cards = next.mapValues { (server: $0.0, card: $0.1) }
        let listedChanged = listedServers != listing.map(\.0.id)
        listedServers = listing.map(\.0.id)
        groupedRepositories = repositories
        collapsedCounts = collapsed
        grouped = grouping
        snapshot.reconfigureItems(Array(iconsArrived || regrouped ? listed : changed))
        dataSource.apply(snapshot, animatingDifferences: view.window != nil)
        // Cards lose or regain their repository row, and the headers change.
        if regrouped || listedChanged { collectionView.collectionViewLayout.invalidateLayout() }
        if let selected, let path = dataSource.indexPath(for: selected), splitViewController?.isCollapsed == false {
            collectionView.selectItem(at: path, animated: false, scrollPosition: [])
        }
        showStatus(servers, empty: next.isEmpty)
        restoreLastTab(servers)
    }

    private func restoreLastTab(_ servers: [ServerModel]) {
        guard let last = restoring, selected == nil, let server = servers.first(where: { $0.id.uuid == last.server }),
              server.board != nil else { return }
        if let entry = cards[TabId(uuid: last.tab)] {
            restoring = nil
            DispatchQueue.main.async { [weak self] in self?.open(entry.card, on: entry.server) }
        } else if !server.cards.isEmpty {
            // The Mac reports its tabs and that one is gone, or the other list shows it.
            restoring = nil
        }
    }

    private func showStatus(_ servers: [ServerModel], empty: Bool) {
        var configuration: UIContentUnavailableConfiguration?
        let connected = servers.contains { $0.board != nil }
        let server = servers.first
        switch server?.status {
        case .connecting? where !connected:
            configuration = .loading()
            configuration?.text = "Connecting to \(server?.server.name ?? "your Mac")…"
        case .offline(let reason)? where !connected:
            var value = UIContentUnavailableConfiguration.empty()
            value.image = UIImage(systemName: "wifi.exclamationmark")
            value.text = "Can't Reach \(server?.server.name ?? "Your Mac")"
            value.secondaryText = reason
            var button = UIButton.Configuration.glass()
            button.title = "Try Again"
            value.button = button
            value.buttonProperties.primaryAction = UIAction { _ in servers.forEach { $0.retryNow() } }
            configuration = value
        case .needsPairing(let reason)? where servers.count == 1:
            var value = UIContentUnavailableConfiguration.empty()
            value.image = UIImage(systemName: "lock.slash")
            value.text = "Pair Again"
            value.secondaryText = reason
            var button = UIButton.Configuration.prominentGlass()
            button.title = "Scan Pairing Code"
            value.button = button
            value.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.onPair?() }
            configuration = value
        default:
            if empty && filter.isEmpty && shown != .all {
                var value = UIContentUnavailableConfiguration.empty()
                value.image = shown.image
                value.text = shown.emptyTitle
                var button = UIButton.Configuration.glass()
                button.title = "Show All Tabs"
                value.button = button
                value.buttonProperties.primaryAction = UIAction { [weak self] _ in
                    self?.shown = .all
                    self?.setNeedsUpdateProperties()
                }
                configuration = value
            } else if empty && filter.isEmpty && scope == .projects {
                configuration = noProjectsConfiguration()
            } else if empty && filter.isEmpty {
                var value = UIContentUnavailableConfiguration.empty()
                value.image = UIImage(systemName: "rectangle.stack.badge.plus")
                value.text = "No Open Tabs"
                value.secondaryText = "Start a terminal or an agent in Home or in one of your repositories."
                if scope == .repositories {
                    var button = UIButton.Configuration.prominentGlass()
                    button.title = "New Tab"
                    button.image = UIImage(systemName: "square.and.pencil")
                    button.imagePadding = 6
                    value.button = button
                    value.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.showNewTab(kind: nil) }
                }
                configuration = value
            } else if empty {
                configuration = .search()
            }
        }
        statusView.configuration = configuration ?? .empty()
        statusView.isHidden = configuration == nil
    }

    // MARK: Opening and closing

    override func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let id = dataSource.itemIdentifier(for: indexPath), let entry = cards[id] else { return }
        if scope == .search { collectionView.deselectItem(at: indexPath, animated: true) }
        open(entry.card, on: entry.server)
    }

    /// Forgets the shown tab, which closed.
    func clearSelection() {
        selected = nil
        for path in collectionView.indexPathsForSelectedItems ?? [] {
            collectionView.deselectItem(at: path, animated: true)
        }
    }

    /// Shows `card`, on `focus` when given, and marks what it showed read.
    func open(_ card: TabCard, on server: ServerModel, focus: PaneId? = nil) {
        // Search finds tabs; their own list shows them.
        guard scope != .search else {
            onOpen?(server, card, focus)
            return
        }
        selected = card.id
        restoring = nil
        awaitedProject = nil
        LastTab(server: server.id.uuid, tab: card.id.uuid).save()
        Self.markRead(card, on: server)
        if let path = dataSource.indexPath(for: card.id), splitViewController?.isCollapsed == false {
            collectionView.selectItem(at: path, animated: false, scrollPosition: [])
            collectionView.collectionViewLayout.invalidateLayout()
        }
        onOpen?(server, card, focus)
    }

    private static func markRead(_ card: TabCard, on server: ServerModel) {
        server.markRead(sessions: Set(card.tab.panes.compactMap(\.content.activitySession)))
    }

    private func swipeActions(_ path: IndexPath) -> UISwipeActionsConfiguration? {
        guard let id = dataSource.itemIdentifier(for: path), let entry = cards[id], Scope(entry.card) == .repositories else {
            return nil
        }
        let close = UIContextualAction(style: .destructive, title: "Close Tab") { [weak self] _, _, done in
            guard let self else { return done(false) }
            WorktreeClosingAlert.closeTab(id, on: entry.server, from: self)
            done(true)
        }
        close.image = AppIcon.close.systemImage
        close.backgroundColor = TabTheme.danger
        return UISwipeActionsConfiguration(actions: [close])
    }

    /// Mark Read, for a tab with something unread.
    private func leadingSwipeActions(_ path: IndexPath) -> UISwipeActionsConfiguration? {
        guard let id = dataSource.itemIdentifier(for: path), let entry = cards[id], entry.card.needsAttention else { return nil }
        let read = UIContextualAction(style: .normal, title: "Mark Read") { _, _, done in
            Self.markRead(entry.card, on: entry.server)
            done(true)
        }
        read.image = AppIcon.circleCheck.systemImage
        read.backgroundColor = TabTheme.accent
        return UISwipeActionsConfiguration(actions: [read])
    }

    /// VoiceOver's actions on a card: what its context menu and swipes do,
    /// and each of its panes to open.
    private func accessibilityActions(_ card: TabCard, on server: ServerModel) -> [UIAccessibilityCustomAction] {
        var actions = card.rows.count > 1 ? card.rows.map { row in
            UIAccessibilityCustomAction(name: "Open \(row.title)") { [weak self] _ in
                guard let self, let current = cards[card.id] else { return false }
                open(current.card, on: current.server, focus: row.id)
                return true
            }
        } : []
        if card.needsAttention {
            actions.append(UIAccessibilityCustomAction(name: "Mark Read") { _ in
                Self.markRead(card, on: server)
                return true
            })
        }
        guard Scope(card) == .repositories else { return actions }
        actions.append(UIAccessibilityCustomAction(name: "New Terminal Pane") { [weak self] _ in
            self?.newPane(.terminal, provider: nil, in: card, on: server)
            return true
        })
        if let provider = AgentChoiceMemory().choice(from: server.agentChoices) {
            actions.append(UIAccessibilityCustomAction(name: "New \(provider.title) Pane") { [weak self] _ in
                self?.newPane(.agent(provider.kind), provider: provider, in: card, on: server)
                return true
            })
        }
        actions.append(UIAccessibilityCustomAction(name: "Close Tab") { [weak self] _ in
            guard let self else { return false }
            WorktreeClosingAlert.closeTab(card.id, on: server, from: self)
            return true
        })
        return actions
    }

    override func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                                 point: CGPoint) -> UIContextMenuConfiguration? {
        guard let path = indexPaths.first, let id = dataSource.itemIdentifier(for: path), let entry = cards[id] else { return nil }
        // A project keeps its one tab, which takes only its coordinator and threads.
        if entry.card.repository.isProject { return projectContextMenu(entry.card, on: entry.server) }
        let server = entry.server
        let card = entry.card
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            guard let self else { return nil }
            var children: [UIMenuElement] = []
            if card.needsAttention {
                children.append(UIAction(title: "Mark Read", image: AppIcon.circleCheck.systemImage) { _ in
                    Self.markRead(card, on: server)
                })
            }
            // A project keeps its one tab, which takes only its coordinator and threads.
            guard Scope(card) == .repositories else { return children.isEmpty ? nil : UIMenu(children: children) }
            let panes = NewPaneMenu.elements(on: server) { [weak self] kind, provider in
                self?.newPane(kind, provider: provider, in: card, on: server)
            }
            children.insert(UIMenu(title: "New Pane", image: UIImage(systemName: "plus.square.on.square"), children: panes), at: 0)
            children.append(UIAction(title: "Detached Terminals…", image: PaneKind.terminal.symbol.systemImage) { [weak self] _ in
                self?.showDetachedTerminals(in: card.repository, on: server)
            })
            if !card.repository.home {
                children.append(UIAction(title: "Copy Path", image: AppIcon.copy.systemImage) { _ in
                    UIPasteboard.general.string = card.repository.directory.rawValue
                })
            }
            children.append(UIMenu(options: .displayInline, children: [
                UIAction(title: "Close Tab", image: AppIcon.close.systemImage, attributes: .destructive) { [weak self] _ in
                    guard let self else { return }
                    WorktreeClosingAlert.closeTab(id, on: server, from: self)
                },
            ]))
            return UIMenu(children: children)
        })
    }
}

extension TabListViewController: UISearchResultsUpdating {
    func updateSearchResults(for searchController: UISearchController) {
        filter = searchController.searchBar.text ?? ""
        setNeedsUpdateProperties()
    }
}
