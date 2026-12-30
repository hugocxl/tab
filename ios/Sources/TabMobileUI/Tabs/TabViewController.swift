import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// One tab's panes. With room (iPad), the tab's split layout as on the Mac,
/// panes as rounded cards; on a phone, one pane at a time, chosen from a row
/// of chips under the navigation bar or the title's menu, or by swiping in
/// from either edge of the screen.
///
/// Paging starts only at a screen edge, so a terminal's drags, a transcript's
/// code blocks and text selection keep every other touch. On the first pane
/// the leading edge and the system's full-width swipe go back to the list as
/// usual; on any later pane the leading edge pages back instead, and the
/// full-width swipe waits until the first pane, so it never leaves the tab
/// mid-way through its panes.
final class TabViewController: UIViewController, UIGestureRecognizerDelegate {
    let server: ServerModel
    let tabId: TabId
    private var panes: [PaneId: UIViewController] = [:]
    private var focused: PaneId?
    private var shownLayout: [(PaneId, UnitRect)] = []
    private let paneGap: CGFloat = 8
    private let emptyView = UIContentUnavailableView(configuration: .empty())
    private let switcher = PaneSwitcherView()
    /// Glass under the switcher, so content scrolling beneath stays out of its way.
    private let switcherGlass = UIVisualEffectView(effect: UIGlassEffect())
    /// Extends the focused pane's top edge effect under the switcher, so it
    /// reads as part of the navigation bar.
    private let switcherEdge = UIScrollEdgeElementContainerInteraction()
    private var switcherTop: NSLayoutConstraint!
    /// The panes the switcher, the title menu and the swipes go through, in order.
    private var switcherPanes: [CardPane] = []
    private let leadingEdgePan = UIScreenEdgePanGestureRecognizer()
    private let trailingEdgePan = UIScreenEdgePanGestureRecognizer()
    /// The pane sliding in while the panes page, beside the focused one.
    private var paging: (pane: PaneId, direction: CGFloat)?
    /// Called once when the tab closes, here, on the Mac or on another
    /// device, so whoever shows it can leave it.
    var onClosed: (() -> Void)?

    init(server: ServerModel, tab: TabId, focus: PaneId? = nil) {
        self.server = server
        tabId = tab
        focused = focus
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // A phone's tab takes the whole screen, over the navigation tabs; an
        // iPad keeps them beside the list.
        if splitViewController?.isCollapsed ?? false { tabBarController?.setTabBarHidden(true, animated: animated) }
        updateContentPop()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // The navigation controller's own swipe is shared with the list.
        navigationController?.interactiveContentPopGestureRecognizer?.isEnabled = true
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.style = .editor
        emptyView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyView)
        NSLayoutConstraint.activate([
            emptyView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            emptyView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            emptyView.topAnchor.constraint(equalTo: view.topAnchor),
            emptyView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        switcherGlass.isHidden = true
        switcherGlass.cornerConfiguration = .capsule()
        switcherGlass.translatesAutoresizingMaskIntoConstraints = false
        switcher.translatesAutoresizingMaskIntoConstraints = false
        switcher.onSelect = { [weak self] pane in
            UISelectionFeedbackGenerator().selectionChanged()
            self?.focus(pane)
        }
        switcherGlass.contentView.addSubview(switcher)
        switcherEdge.edge = .top
        switcherGlass.addInteraction(switcherEdge)
        view.addSubview(switcherGlass)
        // Above the panes' own safe area, so their content scrolls under it.
        switcherTop = switcherGlass.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor)
        NSLayoutConstraint.activate([
            switcherTop,
            switcherGlass.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            switcherGlass.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            switcher.topAnchor.constraint(equalTo: switcherGlass.contentView.topAnchor, constant: 2),
            switcher.bottomAnchor.constraint(equalTo: switcherGlass.contentView.bottomAnchor, constant: -2),
            switcher.leadingAnchor.constraint(equalTo: switcherGlass.contentView.leadingAnchor, constant: 2),
            switcher.trailingAnchor.constraint(equalTo: switcherGlass.contentView.trailingAnchor, constant: -2),
        ])
        for (pan, edge) in [(leadingEdgePan, UIRectEdge.left), (trailingEdgePan, .right)] {
            pan.edges = edge
            pan.delegate = self
            pan.addTarget(self, action: #selector(edgePanned))
            view.addGestureRecognizer(pan)
        }
        registerForTraitChanges([UITraitHorizontalSizeClass.self]) { (self: Self, _) in
            self.setNeedsUpdateProperties()
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.fitSwitcherSpace()
        }
    }

    private var isCompact: Bool { traitCollection.horizontalSizeClass == .compact }

    override func updateProperties() {
        super.updateProperties()
        guard let (repository, tab) = server.tab(tabId) else {
            showClosed()
            let closed = onClosed
            onClosed = nil
            // Out of the update pass, which mustn't change the navigation stack.
            if let closed { DispatchQueue.main.async(execute: closed) }
            return
        }
        emptyView.isHidden = true
        let layout = tab.layout.rects
        switcherPanes = server.switcherPanes(in: tab, repository: repository)
        if focused == nil || !tab.panes.contains(where: { $0.id == focused }) {
            // A project's coordinator, else the first terminal or agent.
            let first = switcherPanes.first.flatMap { tab.pane($0.id) }
            let coordinator = server.projects[repository]?.coordinatorSession
            let preferred = coordinator != nil && first?.content.agentSession == coordinator ? first : nil
            focused = preferred?.id ?? tab.panes.first { $0.content.isTerminal || $0.content.agentSession != nil }?.id
                ?? tab.panes.first?.id
        }
        if let paging, !tab.panes.contains(where: { $0.id == paging.pane }) { cancelPaging() }
        syncChildren(tab, repository: repository)
        let visible: [(PaneId, UnitRect)] = isCompact
            ? focused.map { [($0, UnitRect(x: 0, y: 0, width: 1, height: 1))] } ?? []
            : layout
        shownLayout = visible
        for (id, controller) in panes {
            let shown = visible.contains { $0.0 == id } || id == paging?.pane
            if shown, controller.view.superview == nil {
                attach(controller)
            } else if !shown, controller.view.superview != nil {
                detach(controller)
            }
        }
        view.setNeedsLayout()
        updateNavigation(tab, repository: repository)
        updateContentPop()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // While panes page, their frames follow the finger.
        guard paging == nil else { return }
        let compact = isCompact
        let area = compact ? view.bounds : view.bounds.inset(by: view.safeAreaInsets).insetBy(dx: paneGap, dy: paneGap)
        for (id, unit) in shownLayout {
            guard let controller = panes[id] else { continue }
            var frame = CGRect(x: area.minX + unit.x * area.width, y: area.minY + unit.y * area.height,
                               width: unit.width * area.width, height: unit.height * area.height)
            if !compact { frame = frame.insetBy(dx: paneGap / 2, dy: paneGap / 2) }
            controller.view.transform = .identity
            controller.view.frame = frame.integral
            let card = !compact && shownLayout.count > 1
            controller.view.layer.cornerRadius = card ? 16 : 0
            controller.view.layer.cornerCurve = .continuous
            controller.view.layer.masksToBounds = card
            controller.view.layer.borderWidth = card && id == focused ? 2 : 0
            controller.view.layer.borderColor = UIColor.tintColor.withAlphaComponent(0.6).cgColor
        }
        let edgeScrollView = switcherGlass.isHidden ? nil : focused.flatMap { panes[$0] }.flatMap(Self.topScrollView)
        if switcherEdge.scrollView !== edgeScrollView { switcherEdge.scrollView = edgeScrollView }
    }

    /// The scroll view a pane shows its content in, such as an agent's
    /// transcript: the largest one that isn't a text field.
    private static func topScrollView(of pane: UIViewController) -> UIScrollView? {
        if let declared = pane.contentScrollView(for: .top) { return declared }
        var found: UIScrollView?
        var queue: [UIView] = [pane.view]
        while !queue.isEmpty {
            let next = queue.removeFirst()
            if let scrollView = next as? UIScrollView, !(scrollView is UITextView),
               scrollView.bounds.height * scrollView.bounds.width > (found.map { $0.bounds.height * $0.bounds.width } ?? 0) {
                found = scrollView
            }
            queue += next.subviews.filter { !$0.isHidden }
        }
        return found
    }

    // MARK: Panes

    private func syncChildren(_ tab: Tab, repository: RepositoryId) {
        let ids = Set(tab.panes.map(\.id))
        for (id, controller) in panes where !ids.contains(id) {
            controller.willMove(toParent: nil)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
            panes[id] = nil
        }
        for pane in tab.panes {
            if let existing = panes[pane.id], matches(existing, pane) { continue }
            if let stale = panes[pane.id] {
                stale.willMove(toParent: nil)
                stale.view.removeFromSuperview()
                stale.removeFromParent()
            }
            let controller = makeController(pane, repository: repository)
            addChild(controller)
            controller.didMove(toParent: self)
            let tap = UITapGestureRecognizer(target: self, action: #selector(paneTapped))
            tap.cancelsTouchesInView = false
            controller.view.addGestureRecognizer(tap)
            controller.view.accessibilityIdentifier = pane.id.description
            panes[pane.id] = controller
        }
        server.pruneControllers()
    }

    private func matches(_ controller: UIViewController, _ pane: Pane) -> Bool {
        switch pane.content {
        case .terminal(let session?): (controller as? TerminalPaneViewController)?.controller.session == session
        case .terminal(nil): controller is StartingPaneViewController
        case .agent(let session, _): (controller as? AgentPaneViewController)?.controller.session == session
        case .simulator: (controller as? SimulatorPaneViewController)?.controller.pane == pane.id
        case .editor(let path): (controller as? EditorPaneViewController)?.path == path
        case let .diff(path, staged): (controller as? DiffPaneViewController).map { $0.path == path && $0.staged == staged } ?? false
        case .browser(let browser): (controller as? BrowserPaneViewController)?.pane == browser
        }
    }

    private func makeController(_ pane: Pane, repository: RepositoryId) -> UIViewController {
        switch pane.content {
        case .terminal(let session?):
            return TerminalPaneViewController(controller: server.terminal(session), server: server)
        case .terminal(nil):
            return StartingPaneViewController()
        case .agent(let session, let provider):
            let agent = AgentPaneViewController(controller: server.agent(session, repository: repository, provider: provider))
            agent.onOpenBeside = { [weak self] other in self?.openConversation(other, beside: pane.id) }
            agent.onOpenThread = { [weak self] thread, session in self?.openLinkedThread(session, in: thread) }
            return agent
        case .simulator(let choice):
            return SimulatorPaneViewController(controller: server.simulator(pane.id, choice: choice), server: server)
        case .editor(let path):
            return EditorPaneViewController(server: server, repository: repository, path: path)
        case let .diff(path, staged):
            return DiffPaneViewController(server: server, repository: repository, path: path, staged: staged)
        case .browser(let browser):
            return BrowserPaneViewController(server: server, pane: browser)
        }
    }

    /// Puts a pane's view on screen, under the switcher; an agent follows
    /// its conversation only while shown.
    private func attach(_ controller: UIViewController) {
        view.insertSubview(controller.view, belowSubview: switcherGlass)
        if view.window != nil { (controller as? AgentPaneViewController)?.controller.open() }
    }

    private func detach(_ controller: UIViewController) {
        controller.view.removeFromSuperview()
        controller.view.transform = .identity
        (controller as? AgentPaneViewController)?.controller.close()
    }

    @objc private func paneTapped(_ gesture: UITapGestureRecognizer) {
        guard let id = panes.first(where: { $0.value.view === gesture.view })?.key, id != focused else { return }
        focused = id
        view.setNeedsLayout()
        setNeedsUpdateProperties()
    }

    /// Shows `pane`: on a phone it slides in from the side it sits on in the
    /// switcher; on an iPad it takes the focus ring.
    func focus(_ pane: PaneId) {
        guard pane != focused else {
            (panes[pane] as? TerminalPaneViewController)?.focus()
            return
        }
        let ids = switcherPanes.map(\.id)
        if isCompact, paging == nil, view.window != nil, let from = focused.flatMap(ids.firstIndex(of:)),
           let to = ids.firstIndex(of: pane), panes[pane] != nil {
            slide(to: pane, direction: to > from ? 1 : -1)
            return
        }
        cancelPaging()
        focused = pane
        setNeedsUpdateProperties()
        updatePropertiesIfNeeded()
        (panes[pane] as? TerminalPaneViewController)?.focus()
    }

    // MARK: Paging

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === leadingEdgePan || gestureRecognizer === trailingEdgePan else { return true }
        guard isCompact, paging == nil, presentedViewController == nil else { return false }
        return neighbor(gestureRecognizer === trailingEdgePan ? 1 : -1) != nil
    }

    /// The navigation controller's swipes back wait for an edge swipe that
    /// pages, and go ahead once it fails, as it does on the first pane.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === leadingEdgePan, let navigation = navigationController else { return false }
        return otherGestureRecognizer === navigation.interactivePopGestureRecognizer
            || otherGestureRecognizer === navigation.interactiveContentPopGestureRecognizer
    }

    /// The system's full-width swipe back works from the first pane only;
    /// on later panes the leading edge pages back instead.
    private func updateContentPop() {
        guard isViewLoaded, let navigation = navigationController,
              navigation.topViewController === self else { return }
        let first = !isCompact || switcherPanes.first?.id == focused || switcherPanes.count < 2
        navigation.interactiveContentPopGestureRecognizer?.isEnabled = first
    }

    private func neighbor(_ offset: Int) -> PaneId? {
        PaneSwitcher.neighbor(of: focused, in: switcherPanes.map(\.id), offset: offset, wraps: false)
    }

    @objc private func edgePanned(_ gesture: UIScreenEdgePanGestureRecognizer) {
        let width = max(view.bounds.width, 1)
        // The trailing edge brings the next pane, which comes in from the right.
        let direction: CGFloat = gesture === trailingEdgePan ? 1 : -1
        switch gesture.state {
        case .began:
            guard let next = neighbor(Int(direction)) else { return }
            beginPaging(to: next, direction: direction)
        case .changed:
            guard paging != nil else { return }
            let shift = gesture.translation(in: view).x
            movePages(progress: min(max(-shift * direction / width, 0), 1))
        case .ended:
            guard paging != nil else { return }
            let progress = -gesture.translation(in: view).x * direction / width
            let speed = -gesture.velocity(in: view).x * direction
            finishPaging(complete: speed > 400 || (progress > 0.35 && speed > -200), speed: abs(speed))
        case .cancelled, .failed:
            guard paging != nil else { return }
            finishPaging(complete: false, speed: 0)
        default:
            break
        }
    }

    /// Lays the pane coming in beside the focused one, off screen on the side
    /// it comes from.
    private func beginPaging(to pane: PaneId, direction: CGFloat) {
        guard let controller = panes[pane] else { return }
        paging = (pane, direction)
        if controller.view.superview == nil { attach(controller) }
        controller.view.transform = .identity
        controller.view.frame = view.bounds
        controller.view.layer.cornerRadius = 0
        controller.view.layer.borderWidth = 0
        movePages(progress: 0)
    }

    /// Slides both panes; `progress` 1 shows the incoming pane in full.
    private func movePages(progress: CGFloat) {
        guard let paging else { return }
        let width = view.bounds.width
        let shift = -progress * width * paging.direction
        if let current = focused.flatMap({ panes[$0] }) { current.view.transform = CGAffineTransform(translationX: shift, y: 0) }
        panes[paging.pane]?.view.transform = CGAffineTransform(translationX: shift + width * paging.direction, y: 0)
    }

    private func finishPaging(complete: Bool, speed: CGFloat) {
        guard paging != nil else { return }
        let width = max(view.bounds.width, 1)
        let animations = { self.movePages(progress: complete ? 1 : 0) }
        let done = { (_: Bool) in self.endPaging(complete: complete) }
        guard !UIAccessibility.isReduceMotionEnabled else {
            animations()
            done(true)
            return
        }
        UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 1,
                       initialSpringVelocity: min(speed / width, 6), options: [.allowUserInteraction, .beginFromCurrentState],
                       animations: animations, completion: done)
    }

    private func endPaging(complete: Bool) {
        guard let paging else { return }
        self.paging = nil
        if let current = focused.flatMap({ panes[$0] }) { current.view.transform = .identity }
        panes[paging.pane]?.view.transform = .identity
        if complete {
            UISelectionFeedbackGenerator().selectionChanged()
            focused = paging.pane
        }
        setNeedsUpdateProperties()
        updatePropertiesIfNeeded()
        view.setNeedsLayout()
        if complete { UIAccessibility.post(notification: .screenChanged, argument: panes[paging.pane]?.view) }
    }

    /// Stops a page turn at once, such as when its pane closed.
    private func cancelPaging() {
        guard let paging else { return }
        self.paging = nil
        if let current = focused.flatMap({ panes[$0] }) { current.view.transform = .identity }
        if let incoming = panes[paging.pane] { detach(incoming) }
        view.setNeedsLayout()
    }

    /// Pages to `pane` without a finger, as a chip or the title menu asks.
    private func slide(to pane: PaneId, direction: CGFloat) {
        beginPaging(to: pane, direction: direction)
        finishPaging(complete: true, speed: 0)
        (panes[pane] as? TerminalPaneViewController)?.focus()
    }

    // MARK: Navigation bar

    private func updateNavigation(_ tab: Tab, repository: RepositoryId) {
        let current = switcherPanes.first { $0.id == focused }
        let repositoryName = server.repository(repository).map { $0.home ? nil : $0.name } ?? nil
        title = tab.customTitle ?? current?.title ?? repositoryName ?? "Tab"
        if switcherPanes.count > 1, let index = switcherPanes.firstIndex(where: { $0.id == focused }) {
            navigationItem.subtitle = ["Pane \(index + 1) of \(switcherPanes.count)", current?.status.spokenName]
                .compactMap { $0 }.joined(separator: " · ")
        } else {
            navigationItem.subtitle = repositoryName
        }
        updateSwitcher(isCompact && switcherPanes.count > 1 ? switcherPanes : [])
        // With one pane there is nothing to choose, so the title is only a title.
        if switcherPanes.count < 2 {
            navigationItem.titleMenuProvider = nil
        } else if navigationItem.titleMenuProvider == nil {
            navigationItem.titleMenuProvider = { [weak self] _ in self?.titleMenu() }
        }
        // Pinned, so a long title shortens rather than sending the buttons to an overflow menu.
        navigationItem.pinnedTrailingGroup = .fixedGroup(items: barItems(for: tab, repository: repository))
    }

    /// The trailing bar items, the more menu last. The seam for project
    /// tabs, whose own items join these.
    func barItems(for tab: Tab, repository: RepositoryId) -> [UIBarButtonItem] {
        if let project = server.repository(repository), project.isProject {
            // A project keeps its one tab and takes no new panes: its threads open beside the coordinator.
            return projectBarItems(project.id, in: tab, paneMenu: focusedPaneMenu())
        }
        let add = UIBarButtonItem(title: "New Pane", image: AppIcon.plus.systemImage, menu: newPaneMenu(repository: repository))
        add.accessibilityLabel = "New Pane"
        let menu = UIBarButtonItem(title: "More", image: AppIcon.ellipsis.systemImage,
                                   menu: UIMenu(children: moreActions(tab, repository: repository)))
        menu.accessibilityLabel = "More"
        return [add, menu]
    }

    /// The focused terminal or agent pane's own menu, built as it opens so
    /// the pane's updates leave the bar alone.
    private func focusedPaneMenu() -> [UIMenuElement] {
        if let focused, let terminal = panes[focused] as? TerminalPaneViewController {
            // Built as it opens, so Copy Last Output reflects the output now.
            return [UIDeferredMenuElement.uncached { [weak terminal] completion in
                completion(terminal.map { [$0.paneMenu()] } ?? [])
            }]
        }
        guard let focused, let agent = panes[focused] as? AgentPaneViewController else { return [] }
        return [UIDeferredMenuElement.uncached { [weak self, weak agent] completion in
            guard let agent else { return completion([]) }
            completion([agent.paneMenu { [weak self] other in self?.openConversation(other, beside: focused) }])
        }]
    }

    /// The more menu: the repository's source control and files first, then the
    /// focused pane's own actions, its place in the tab, and closing the tab.
    private func moreActions(_ tab: Tab, repository: RepositoryId) -> [UIMenuElement] {
        var sections: [[UIMenuElement]] = []
        // Home has neither source control nor files.
        if let target = server.repository(repository), !target.home {
            sections.append([
                UIAction(title: "Source Control", image: AppIcon.gitBranch.systemImage) { [weak self, server] _ in
                    self?.present(SourceControlViewController(server: server, repository: repository).inSheet(), animated: true)
                },
                UIAction(title: "Files", image: AppIcon.folder.systemImage) { [weak self, server] _ in
                    self?.present(FileBrowserViewController(server: server, repository: repository).inSheet(), animated: true)
                },
            ])
        }
        sections.append(focusedPaneMenu())
        if let focused, tab.panes.count > 1 {
            sections.append([
                positionMenu(focused, in: tab),
                UIAction(title: "Close Pane", image: UIImage(systemName: "xmark.square")) { [weak self] _ in
                    self?.closePane(focused)
                },
            ].compactMap { $0 })
        }
        sections.append([
            UIAction(title: "Close Tab", image: AppIcon.close.systemImage, attributes: .destructive) { [weak self] _ in
                self?.confirmCloseTab()
            },
        ])
        return sections.filter { !$0.isEmpty }.map { UIMenu(options: .displayInline, children: $0) }
    }

    /// Every pane with its icon and what it is doing: the title's menu, built
    /// as it opens so its statuses are live.
    private func titleMenu() -> UIMenu? {
        guard let (repository, tab) = server.tab(tabId) else { return nil }
        return UIMenu(title: "Panes", children: server.switcherPanes(in: tab, repository: repository).map { row in
            UIAction(title: row.title, subtitle: row.status.spokenName,
                     image: row.icon.mark.image(side: 20, artwork: row.icon.artwork, hue: row.hue),
                     state: row.id == focused ? .on : .off) { [weak self] _ in
                self?.focus(row.id)
            }
        })
    }

    /// New terminal, agent or simulator panes beside the focused one: the
    /// agent chosen last first, then the Mac's other agents.
    private func newPaneMenu(repository: RepositoryId) -> UIMenu {
        var kinds = NewPaneMenu.elements(on: server) { [weak self] kind, provider in
            self?.addPane(kind, provider: provider, repository: repository)
        }
        kinds.append(UIAction(title: "Simulator", image: AppIcon.simulator.systemImage) { [weak self] _ in
            self?.addPane(.simulator, repository: repository)
        })
        return UIMenu(title: "New Pane", image: AppIcon.plus.systemImage, children: kinds)
    }

    /// Places the focused pane at an edge of the tab, as the desktop's
    /// command palette does: offered when the tab has other panes.
    private func positionMenu(_ pane: PaneId, in tab: Tab) -> UIMenu? {
        let positions = server.panePositions(in: tab)
        guard !positions.isEmpty else { return nil }
        let edges = Dictionary(grouping: positions, by: \.edge)
        let sections = [Direction.left, .right, .up, .down].compactMap { edge -> UIMenu? in
            guard let choices = edges[edge] else { return nil }
            let actions = choices.map { position in
                UIAction(title: position.title, image: UIImage(systemName: Self.symbol(edge))) { [weak self] _ in
                    guard let self else { return }
                    try? server.positionPane(pane, at: position)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            }
            return UIMenu(title: PanePosition.name(edge), options: .displayInline, children: actions)
        }
        return UIMenu(title: "Position", image: UIImage(systemName: "rectangle.split.3x1"), children: sections)
    }

    private static func symbol(_ edge: Direction) -> String {
        switch edge {
        case .left: "rectangle.lefthalf.filled"
        case .right: "rectangle.righthalf.filled"
        case .up: "rectangle.tophalf.filled"
        case .down: "rectangle.bottomhalf.filled"
        }
    }

    // MARK: Pane switcher

    /// The switcher's chips on a phone, hidden with one pane or with room
    /// for the tab's layout.
    private func updateSwitcher(_ rows: [CardPane]) {
        switcher.show(rows, selected: focused)
        let shown = !rows.isEmpty
        guard shown == switcherGlass.isHidden else { return }
        switcherGlass.isHidden = !shown
        fitSwitcherSpace()
    }

    /// Keeps the panes' content starting under the switcher, which grows
    /// with the reader's text size, so it scrolls beneath it.
    private func fitSwitcherSpace() {
        guard !switcherGlass.isHidden else {
            additionalSafeAreaInsets.top = 0
            return
        }
        let width = view.bounds.width - 32
        let height = switcherGlass.systemLayoutSizeFitting(CGSize(width: width, height: 0),
                                                           withHorizontalFittingPriority: .required,
                                                           verticalFittingPriority: .fittingSizeLevel).height
        let space = ceil(height) + 8
        additionalSafeAreaInsets.top = space
        switcherTop.constant = -space + 4
    }

    private func addPane(_ kind: MobilePaneKind, provider: AgentProviderConfig? = nil, repository: RepositoryId) {
        let size = Size(cols: 80, rows: 24)
        guard let id = try? server.newPane(kind, provider: provider, repository: repository, beside: focused, size: size) else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        // The new pane is the tab's now; show it without sliding past the others.
        cancelPaging()
        focused = id
        setNeedsUpdateProperties()
        updatePropertiesIfNeeded()
        (panes[id] as? TerminalPaneViewController)?.focus()
    }

    /// Shows a conversation continued from the agent's saved history beside `anchor`.
    private func openConversation(_ snapshot: AgentChatSnapshot, beside anchor: PaneId) {
        guard let id = try? server.openAgent(snapshot.session, provider: snapshot.provider, beside: anchor) else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        focus(id)
    }

    /// Closes a pane; a working agent and the last pane of a worktree ask first.
    private func closePane(_ pane: PaneId) {
        WorktreeClosingAlert.closePane(pane, on: server, from: self)
    }

    private func confirmCloseTab() {
        // A worktree's last tab asks about the worktree instead.
        if server.worktreeClosed(byClosing: tabId) != nil {
            WorktreeClosingAlert.closeTab(tabId, on: server, from: self)
            return
        }
        let alert = UIAlertController(title: "Close this tab?", message: "Its terminals end and its agents stop, on every device.",
                                      preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: "Close Tab", style: .destructive) { [weak self] _ in
            guard let self else { return }
            WorktreeClosingAlert.closeTab(tabId, on: server, from: self, agentsConfirmed: true)
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.popoverPresentationController?.sourceItem = navigationItem.pinnedTrailingGroup?.barButtonItems.last
        present(alert, animated: true)
    }

    // MARK: Hardware keyboard

    /// The desktop's pane shortcuts. In Home, new terminals and agents are
    /// tabs, which the root handles when these leave ⌘T and ⌘⌥A alone.
    override var keyCommands: [UIKeyCommand]? {
        guard let (repository, tab) = server.tab(tabId) else { return nil }
        // A project keeps its one tab, so only the thread beside its coordinator closes.
        let isProject = server.repository(repository)?.isProject == true
        var commands = isProject ? (tab.panes.count > 1 ? [
            UIKeyCommand(title: "Close Thread", action: #selector(closeThreadCommand), input: "w", modifierFlags: .command),
        ] : []) : [
            UIKeyCommand(title: tab.panes.count > 1 ? "Close Pane" : "Close Tab", action: #selector(closeCommand),
                         input: "w", modifierFlags: .command),
            UIKeyCommand(title: "Close Tab", action: #selector(closeTabCommand), input: "w", modifierFlags: [.command, .shift]),
        ]
        if let target = server.repository(repository), !target.home, !isProject {
            commands += [
                UIKeyCommand(title: "New Terminal Pane", action: #selector(newTerminalPane), input: "t", modifierFlags: .command),
                UIKeyCommand(title: "New Agent Pane", action: #selector(newAgentPane), input: "a",
                             modifierFlags: [.command, .alternate]),
            ]
        }
        if tab.panes.count > 1 {
            commands += [
                UIKeyCommand(title: "Next Pane", action: #selector(nextPane), input: "]", modifierFlags: [.command, .shift]),
                UIKeyCommand(title: "Previous Pane", action: #selector(previousPane), input: "[", modifierFlags: [.command, .shift]),
            ]
        }
        return commands
    }

    @objc private func closeCommand() {
        guard let focused, let tab = server.tab(tabId)?.tab, tab.panes.count > 1 else {
            confirmCloseTab()
            return
        }
        closePane(focused)
    }

    @objc private func closeThreadCommand() { try? server.closeProjectThread(in: tabId) }
    @objc private func closeTabCommand() { confirmCloseTab() }

    @objc private func newTerminalPane() {
        guard let repository = server.tab(tabId)?.repository else { return }
        addPane(.terminal, repository: repository)
    }

    @objc private func newAgentPane() {
        let memory = AgentChoiceMemory()
        guard let repository = server.tab(tabId)?.repository, let provider = memory.choice(from: server.agentChoices) else { return }
        memory.remember(provider)
        addPane(.agent(provider.kind), provider: provider, repository: repository)
    }

    @objc private func nextPane() { focusAdjacentPane(1) }
    @objc private func previousPane() { focusAdjacentPane(-1) }

    private func focusAdjacentPane(_ offset: Int) {
        guard let next = PaneSwitcher.neighbor(of: focused, in: switcherPanes.map(\.id), offset: offset, wraps: true) else { return }
        focus(next)
    }

    private func showClosed() {
        cancelPaging()
        for controller in panes.values {
            controller.willMove(toParent: nil)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
        }
        panes = [:]
        shownLayout = []
        switcherPanes = []
        updateSwitcher([])
        title = nil
        navigationItem.subtitle = nil
        navigationItem.titleMenuProvider = nil
        navigationItem.pinnedTrailingGroup = nil
        var configuration = UIContentUnavailableConfiguration.empty()
        configuration.image = UIImage(systemName: "rectangle.on.rectangle.slash")
        configuration.text = "Tab Closed"
        configuration.secondaryText = "This tab was closed. Choose another from the list."
        emptyView.configuration = configuration
        emptyView.isHidden = false
        view.bringSubviewToFront(emptyView)
    }
}

/// A terminal pane whose session the server is still starting.
final class StartingPaneViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let loading = UIContentUnavailableView(configuration: .loading())
        loading.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(loading)
        NSLayoutConstraint.activate([
            loading.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            loading.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }
}
