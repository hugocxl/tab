import SwiftUI
import TabMobileKit
import TabProtocol
import UIKit
import UserNotifications

/// The app's window content: the welcome screen until a Mac is paired, then
/// the Repositories and Projects navigation tabs, each its list beside the
/// chosen tab, and a search tab over both.
public final class RootViewController: UIViewController {
    private let app: AppModel
    private var tabs: UITabBarController?
    private var columns: [TabListViewController.Scope: TabColumn] = [:]
    private var welcome: WelcomeViewController?
    /// The phone's accessory above the tab bar, while an agent needs you.
    private lazy var accessoryView: AgentAccessoryView = {
        let view = AgentAccessoryView()
        view.addAction(UIAction { [weak self] _ in self?.openUrgentAgent() }, for: .touchUpInside)
        return view
    }()
    private var shownAccessory: UrgentAgent?
    /// The app icon's badge as last set, so it's set only when it changes.
    private var iconBadge: Int?
    private var shownQuickActions: [QuickActionItem]?
    /// A Home Screen quick action waiting for its Mac to list repositories.
    private var pendingQuickAction: QuickAction?
    /// The navigation tab shown last time, shown again at launch.
    private static let scopeKey = "navigationTab"
    private lazy var pairing: PairingFlow = {
        let flow = PairingFlow(app: app, presenter: self)
        flow.onPaired = { [weak self] server in self?.paired(server) }
        return flow
    }()

    public init(app: AppModel) {
        self.app = app
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
    }

    public override func updateProperties() {
        super.updateProperties()
        let preferences = Preferences.shared
        if let window = view.window {
            if window.overrideUserInterfaceStyle != preferences.appearance.style {
                window.overrideUserInterfaceStyle = preferences.appearance.style
            }
            // The chrome's colors and the tint follow the chosen terminal themes, as on the Mac.
            TabTheme.apply(darkTheme: preferences.darkTheme, lightTheme: preferences.lightTheme, to: window)
        }
        if app.servers.isEmpty {
            showWelcome()
        } else {
            showTabs()
            openPending()
            runPendingQuickAction()
        }
        updateAttention()
        updateQuickActions()
    }

    // MARK: Attention

    /// Badges each navigation tab and the app icon with the tabs that need
    /// you, and puts the agent that most needs you above a phone's tab bar.
    private func updateAttention() {
        guard let tabs else {
            setIconBadge(0)
            return
        }
        var total = 0
        for scope in TabListViewController.Scope.navigation {
            let count = app.servers.reduce(0) { $0 + ServerModel.attentionCount(scope.cards(on: $1)) }
            total += count
            let badge = count > 0 ? "\(count)" : nil
            if let tab = tabs.tab(forIdentifier: scope.rawValue), tab.badgeValue != badge { tab.badgeValue = badge }
        }
        setIconBadge(total)
        // An iPad lists every tab beside the one it shows; the accessory is a phone's shortcut.
        guard traitCollection.userInterfaceIdiom == .phone else { return }
        let urgent = ServerModel.mostUrgent(app.servers.flatMap(\.cards))
        guard urgent != shownAccessory else { return }
        shownAccessory = urgent
        if let urgent {
            accessoryView.show(urgent)
            if tabs.bottomAccessory == nil { tabs.setBottomAccessory(UITabAccessory(contentView: accessoryView), animated: true) }
        } else if tabs.bottomAccessory != nil {
            tabs.setBottomAccessory(nil, animated: true)
        }
    }

    private func setIconBadge(_ count: Int) {
        guard iconBadge != count else { return }
        iconBadge = count
        UNUserNotificationCenter.current().setBadgeCount(count)
    }

    /// The accessory, tapped: the agent's tab, on its pane.
    private func openUrgentAgent() {
        guard let urgent = shownAccessory,
              let server = app.servers.first(where: { $0.cards.contains { $0.id == urgent.card.id } }),
              let card = server.cards.first(where: { $0.id == urgent.card.id }) else { return }
        columns[TabListViewController.Scope(card)]?.list.open(card, on: server, focus: urgent.pane.id)
    }

    // MARK: Quick actions

    /// The Home Screen quick actions follow the agent and repository used last.
    private func updateQuickActions() {
        let items = app.quickActions()
        guard items != shownQuickActions else { return }
        shownQuickActions = items
        UIApplication.shared.shortcutItems = items.map { item in
            let icon: UIApplicationShortcutIcon = switch item.action {
            case .newTerminal: UIApplicationShortcutIcon(systemImageName: "apple.terminal")
            case .newAgent: UIApplicationShortcutIcon(systemImageName: "sparkles")
            case .newAgentIn: UIApplicationShortcutIcon(systemImageName: "folder")
            }
            return UIApplicationShortcutItem(type: item.action.type, localizedTitle: item.title, localizedSubtitle: item.subtitle,
                                             icon: icon, userInfo: item.action.userInfo as [String: NSSecureCoding])
        }
    }

    /// Runs a Home Screen quick action, now or once its Mac lists repositories.
    public func perform(_ item: UIApplicationShortcutItem) {
        guard let action = QuickAction(type: item.type, userInfo: item.userInfo) else { return }
        pendingQuickAction = action
        if presentedViewController != nil { dismiss(animated: true) }
        setNeedsUpdateProperties()
    }

    private func runPendingQuickAction() {
        guard let action = pendingQuickAction, columns[.repositories] != nil else { return }
        switch action {
        case .newTerminal, .newAgent:
            guard let server = app.servers.first(where: { $0.board != nil }) else { return }
            pendingQuickAction = nil
            if case .newAgent(let id) = action {
                let provider = server.agentChoices.first { $0.id == id } ?? AgentChoiceMemory().choice(from: server.agentChoices)
                repositoriesList?.newTab(provider.map { .agent($0.kind) } ?? .terminal, provider: provider)
            } else {
                repositoriesList?.newTab(.terminal)
            }
        case .newAgentIn(let id, let repository, let providerId):
            guard let server = app.server(id) else {
                pendingQuickAction = nil
                return
            }
            guard server.board != nil else { return }
            pendingQuickAction = nil
            guard server.repository(repository) != nil,
                  let provider = server.agentChoices.first(where: { $0.id == providerId })
                    ?? AgentChoiceMemory().choice(from: server.agentChoices) else { return }
            repositoriesList?.newTab(.agent(provider.kind), provider: provider, in: repository, on: server)
        }
    }

    /// Shows the tab of a tapped notification once its Mac lists it; reading
    /// the cards here follows them until then.
    private func openPending() {
        guard let pending = app.pendingOpen else { return }
        guard let server = app.server(pending.server) else {
            app.pendingOpen = nil
            return
        }
        guard let (card, pane) = server.pane(showing: pending.session) else { return }
        app.pendingOpen = nil
        if presentedViewController != nil { dismiss(animated: true) }
        // Through the list, so it selects the card and remembers it.
        columns[TabListViewController.Scope(card)]?.list.open(card, on: server, focus: pane)
    }

    /// The navigation tab on screen.
    private var current: TabColumn? {
        guard let identifier = tabs?.selectedTab?.identifier, let scope = TabListViewController.Scope(rawValue: identifier) else {
            return nil
        }
        return columns[scope]
    }

    private var list: TabListViewController? { current?.list }

    /// The Repositories list, shown, for shortcuts that make tabs.
    private var repositoriesList: TabListViewController? {
        select(.repositories)
        return columns[.repositories]?.list
    }

    private func select(_ scope: TabListViewController.Scope) {
        guard let tabs, let tab = tabs.tab(forIdentifier: scope.rawValue), tabs.selectedTab !== tab else { return }
        tabs.selectedTab = tab
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        setNeedsUpdateProperties()
    }

    // MARK: Hardware keyboard

    /// The desktop's shortcuts for tabs, so an iPad with a keyboard works the same.
    public override var keyCommands: [UIKeyCommand]? {
        guard tabs != nil else { return nil }
        var commands = [
            UIKeyCommand(title: "New Terminal Tab", action: #selector(newTerminalTab), input: "t", modifierFlags: .command),
            UIKeyCommand(title: "New Agent Tab", action: #selector(newAgentTab), input: "a", modifierFlags: [.command, .alternate]),
            UIKeyCommand(title: "New Terminal in Repository…", action: #selector(newTerminalInRepository), input: "n",
                         modifierFlags: [.command, .shift]),
            UIKeyCommand(title: "New Agent in Repository…", action: #selector(newAgentInRepository), input: "o",
                         modifierFlags: [.command, .shift]),
            UIKeyCommand(title: "Next Tab", action: #selector(nextTab), input: "]", modifierFlags: .command),
            UIKeyCommand(title: "Previous Tab", action: #selector(previousTab), input: "[", modifierFlags: .command),
            UIKeyCommand(title: "Filter Tabs", action: #selector(filterTabs), input: "f", modifierFlags: .command),
            UIKeyCommand(title: "Toggle Sidebar", action: #selector(toggleSidebarCommand), input: "b", modifierFlags: .command),
            UIKeyCommand(title: "Settings", action: #selector(settingsCommand), input: ",", modifierFlags: .command),
        ]
        for number in 1...9 {
            // One entry in the shortcut overlay stands for all nine.
            commands.append(UIKeyCommand(title: number == 1 ? "Tab 1…9" : "", action: #selector(selectNumberedTab),
                                         input: "\(number)", modifierFlags: .command))
        }
        return commands
    }

    @objc private func newTerminalTab() { repositoriesList?.newTab(.terminal) }
    @objc private func newAgentTab() { repositoriesList?.newAgentTab() }
    @objc private func newTerminalInRepository() { repositoriesList?.showNewTab(kind: .terminal) }
    @objc private func newAgentInRepository() {
        let kind = AgentChoiceMemory().kind ?? .claude
        repositoriesList?.showNewTab(kind: .agent(kind))
    }
    @objc private func nextTab() { list?.selectAdjacentTab(1) }
    @objc private func previousTab() { list?.selectAdjacentTab(-1) }

    /// Focuses the list's search field, or the search tab where lists have none.
    @objc private func filterTabs() {
        guard list?.focusFilter() != true, let tabs, let search = tabs.tabs.first(where: { $0 is UISearchTab }) else { return }
        tabs.selectedTab = search
    }
    @objc private func settingsCommand() { showSettings() }

    @objc private func selectNumberedTab(_ command: UIKeyCommand) {
        guard let number = command.input.flatMap(Int.init) else { return }
        list?.selectTab(number: number)
    }

    @objc private func toggleSidebarCommand() {
        guard let split = current?.split else { return }
        let hidden = split.displayMode == .secondaryOnly
        split.preferredDisplayMode = hidden ? .oneBesideSecondary : .secondaryOnly
    }

    /// Pairs from a `tab://pair` link the system opened.
    public func open(_ url: URL) {
        guard url.scheme == "tab", url.host() == "pair" else { return }
        let link = url.absoluteString
        let presentAlert = { [weak self] in
            guard let self else { return }
            let alert = UIAlertController(title: "Pair with this Mac?",
                                          message: "This \(UIDevice.current.model) will see its tabs, terminals and agents.",
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            let pair = UIAlertAction(title: "Pair", style: .default) { [weak self] _ in self?.pairing.pair(link: link) }
            alert.addAction(pair)
            alert.preferredAction = pair
            topPresenter.present(alert, animated: true)
        }
        if presentedViewController != nil { dismiss(animated: true, completion: presentAlert) } else { presentAlert() }
    }

    private var topPresenter: UIViewController {
        var top: UIViewController = self
        while let presented = top.presentedViewController { top = presented }
        return top
    }

    private func showWelcome() {
        guard welcome == nil else { return }
        let controller = WelcomeViewController()
        controller.onScan = { [weak self] in self?.pairing.scan() }
        controller.onPaste = { [weak self] in self?.pairing.askForLink(message: nil) }
        swap(to: controller)
        welcome = controller
        tabs = nil
        columns = [:]
        shownAccessory = nil
    }

    private func showTabs() {
        guard tabs == nil else { return }
        var columns: [TabListViewController.Scope: TabColumn] = [:]
        let tabs = UITabBarController()
        var items: [UITab] = TabListViewController.Scope.navigation.map { scope in
            let column = TabColumn(app: app, scope: scope)
            column.list.onOpen = { [weak self] server, card, focus in self?.show(card, on: server, focus: focus) }
            column.list.onSettings = { [weak self] in self?.showSettings() }
            column.list.onPair = { [weak self] in self?.pairing.scan() }
            columns[scope] = column
            return UITab(title: scope.title, image: scope.image, identifier: scope.rawValue) { _ in column.split }
        }
        // Searches both lists; a tab found opens in its own list.
        let search = TabListViewController(app: app, scope: .search)
        search.onOpen = { [weak self] server, card, focus in self?.show(card, on: server, focus: focus) }
        let searchNavigation = UINavigationController(rootViewController: search)
        let searchTab = UISearchTab { _ in searchNavigation }
        searchTab.automaticallyActivatesSearch = true
        items.append(searchTab)
        tabs.tabs = items
        // Each tab's split view keeps its own list as the sidebar.
        tabs.mode = .tabBar
        // A phone's bar shrinks while its lists scroll down, leaving the cards the room.
        tabs.tabBarMinimizeBehavior = traitCollection.userInterfaceIdiom == .phone ? .onScrollDown : .automatic
        let saved = UserDefaults.standard.string(forKey: Self.scopeKey)
        if let saved, let tab = tabs.tab(forIdentifier: saved) { tabs.selectedTab = tab }
        tabs.delegate = self
        swap(to: tabs)
        self.tabs = tabs
        self.columns = columns
        welcome = nil
    }

    private func swap(to controller: UIViewController) {
        for child in children {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        addChild(controller)
        controller.view.frame = view.bounds
        controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(controller.view)
        controller.didMove(toParent: self)
        // Pairing and the lists fade into each other rather than cut.
        if view.window != nil { Crossfade.run(on: view) }
    }

    /// Shows `card` beside the list it belongs in, on `focus` when given,
    /// switching to that navigation tab.
    private func show(_ card: TabCard, on server: ServerModel, focus: PaneId? = nil) {
        let scope = TabListViewController.Scope(card)
        guard let column = columns[scope] else { return }
        // Found by search: the card's own list selects and remembers it.
        if tabs?.selectedTab is UISearchTab {
            select(scope)
            column.list.open(card, on: server, focus: focus)
            return
        }
        select(scope)
        server.watchGit(card.repository.id)
        column.show(card, on: server, focus: focus)
    }

    private func showSettings() {
        let settings = SettingsView(app: app, preferences: Preferences.shared) { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self?.pairing.scan() }
        }
        let host = UIHostingController(rootView: settings)
        host.modalPresentationStyle = .formSheet
        present(host, animated: true)
    }

    private func paired(_ server: ServerModel) {
        TabApplication.shared.requestPushNotifications()
        setNeedsUpdateProperties()
        updatePropertiesIfNeeded()
    }
}

extension RootViewController: UITabBarControllerDelegate {
    public func tabBarController(_ tabBarController: UITabBarController, didSelectTab selectedTab: UITab, previousTab: UITab?) {
        UserDefaults.standard.set(selectedTab.identifier, forKey: Self.scopeKey)
    }

    /// Navigation tabs fade into each other.
    public func tabBarController(_ tabBarController: UITabBarController, animationControllerForTransitionFrom fromVC: UIViewController,
                                 to toVC: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        Crossfade()
    }
}

/// The system's cross-dissolve, for screens that would otherwise cut from one to the next.
final class Crossfade: NSObject, UIViewControllerAnimatedTransitioning {
    static let duration: TimeInterval = 0.22

    /// Cross-dissolves `view` from how it looked to how it looks after this run loop's changes; a
    /// dissolve stays under Reduce Motion, which only asks to avoid movement.
    @MainActor
    static func run(on view: UIView) {
        UIView.transition(with: view, duration: duration, options: [.transitionCrossDissolve, .allowUserInteraction], animations: nil)
    }

    func transitionDuration(using context: (any UIViewControllerContextTransitioning)?) -> TimeInterval { Self.duration }

    func animateTransition(using context: any UIViewControllerContextTransitioning) {
        guard let to = context.view(forKey: .to) else { return context.completeTransition(true) }
        to.frame = context.finalFrame(for: context.viewController(forKey: .to)!)
        to.alpha = 0
        context.containerView.addSubview(to)
        UIView.animate(withDuration: Self.duration, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            to.alpha = 1
        } completion: { _ in
            to.alpha = 1
            context.completeTransition(!context.transitionWasCancelled)
        }
    }
}

/// One navigation tab: its list beside the tab chosen from it.
@MainActor
private final class TabColumn: NSObject, UISplitViewControllerDelegate {
    let split = UISplitViewController(style: .doubleColumn)
    let list: TabListViewController
    /// Whether the detail column shows a tab; until then a phone shows the list.
    private var showsDetail = false

    init(app: AppModel, scope: TabListViewController.Scope) {
        list = TabListViewController(app: app, scope: scope)
        super.init()
        split.delegate = self
        split.preferredDisplayMode = .oneBesideSecondary
        split.preferredSplitBehavior = .tile
        split.primaryBackgroundStyle = .sidebar
        split.preferredPrimaryColumnWidthFraction = 0.32
        split.minimumPrimaryColumnWidth = 340
        split.maximumPrimaryColumnWidth = 400
        split.setViewController(list, for: .primary)
        split.setViewController(PlaceholderViewController(), for: .secondary)
        split.show(.primary)
    }

    func show(_ card: TabCard, on server: ServerModel, focus: PaneId? = nil) {
        showsDetail = true
        // The same tab when the detail already shows it: refocus, no reload.
        if let current = (split.viewController(for: .secondary) as? UINavigationController)?.viewControllers.first
            as? TabViewController, current.server === server, current.tabId == card.tab.id {
            if let focus { current.focus(focus) }
            split.show(.secondary)
            return
        }
        let tab = TabViewController(server: server, tab: card.tab.id, focus: focus)
        tab.onClosed = { [weak self, weak tab] in
            guard let tab else { return }
            self?.leave(tab)
        }
        let collapsed = split.isCollapsed
        split.setViewController(UINavigationController(rootViewController: tab), for: .secondary)
        // Beside the list, the next tab fades in over the last; a phone pushes it as usual.
        if !collapsed { Crossfade.run(on: split.view) }
        split.show(.secondary)
    }

    /// Leaves a tab that closed while it showed: back to the list on a
    /// phone, the placeholder beside it on an iPad.
    private func leave(_ tab: TabViewController) {
        guard (split.viewController(for: .secondary) as? UINavigationController)?.viewControllers.first === tab else { return }
        showsDetail = false
        list.clearSelection()
        if split.isCollapsed {
            split.show(.primary)
            return
        }
        split.setViewController(PlaceholderViewController(), for: .secondary)
        Crossfade.run(on: split.view)
    }

    func splitViewController(_ split: UISplitViewController,
                             topColumnForCollapsingToProposedTopColumn proposed: UISplitViewController.Column)
        -> UISplitViewController.Column {
        showsDetail ? proposed : .primary
    }
}

/// What the detail column shows before a tab is chosen.
final class PlaceholderViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        var configuration = UIContentUnavailableConfiguration.empty()
        configuration.image = UIImage(systemName: "sidebar.left")
        configuration.text = "Choose a Tab"
        configuration.secondaryText = "Pick a tab from the list, or start a new one."
        let content = UIContentUnavailableView(configuration: configuration)
        content.frame = view.bounds
        content.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(content)
    }
}
