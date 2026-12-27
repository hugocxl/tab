import AppKit
import Combine
import TabCore

/// The window's content: the sidebar, the current repository's split layout,
/// a project's Threads pane, and the right sidebar with Files and Source Control.
@MainActor
final class WorkspaceView: ThemedView {
    unowned let model: AppModel
    let sidebar: SidebarViewController
    let splits: SplitContainerView
    private let rightSidebar = RightSidebarView()
    private let threadsPane = ProjectThreadsPane()
    private let backdrop = GlassView(style: .window, behindWindow: true)
    /// The window's notices: updates, the connection, toasts.
    let notices = NoticeStack()
    private var shownPanel: String?
    private var shownSidebarVisible = false
    private var shownPanelRepository: RepositoryId?
    private var liveSidebarWidth: CGFloat?
    private var livePanelWidth: CGFloat?
    private var liveThreadsWidth: CGFloat?
    private var shownThreads = false
    private var shownThreadsRepository: RepositoryId?
    private var previousThreads: Bool?
    private var previousIsProject: Bool?
    private var subscription: AnyCancellable?
    private var previousSidebarExpanded: Bool?
    private var previousSidebarVisible: Bool?
    private var resizeStartFrame: NSRect?
    private var resizeStartSidebarWidth: CGFloat = 0
    private var gestureMonitor: Any?
    private var swipeDistance: CGFloat = 0
    private var swipeHandled = false
    private let sidebarToggle = SidebarToggleSlot()
    private let rightSidebarToggle = HeaderButton(.panelRight, label: "Show Sidebar")

    init(model: AppModel, sidebar: SidebarViewController) {
        self.model = model
        self.sidebar = sidebar
        splits = SplitContainerView(model: model)
        super.init(frame: .zero)
        addSubview(backdrop)
        addSubview(sidebar.view)
        addSubview(splits)
        threadsPane.isHidden = true
        addSubview(threadsPane)
        addSubview(rightSidebar)
        notices.position = model.settings.notifications.position
        addSubview(notices)
        sidebar.onResize = { [weak self] width in
            guard let self else { return }
            self.liveSidebarWidth = width
            if let width, self.model.appearance.preservePaneWidth, let window = self.window,
               !window.styleMask.contains(.fullScreen) {
                if self.resizeStartFrame == nil {
                    self.resizeStartFrame = window.frame
                    self.resizeStartSidebarWidth = self.model.sidebarWidth
                }
                if let original = self.resizeStartFrame {
                    var frame = original
                    frame.size.width += width - self.resizeStartSidebarWidth
                    if let screen = window.screen { frame.size.width = min(frame.width, screen.visibleFrame.maxX - frame.minX) }
                    window.setFrame(frame, display: true)
                }
            }
            if width == nil { self.resizeStartFrame = nil }
            self.needsLayout = true
        }
        rightSidebar.onResize = { [weak self] width in
            guard let self else { return }
            self.livePanelWidth = width
            if width == nil, self.shownSidebarVisible {
                self.model.setRightPanelWidth(self.shownPanel, self.rightSidebar.frame.width)
            }
            self.needsLayout = true
        }
        threadsPane.onResize = { [weak self] width in
            guard let self else { return }
            self.liveThreadsWidth = width
            if width == nil, self.shownThreads { self.model.setThreadsPaneWidth(self.threadsPane.frame.width) }
            self.needsLayout = true
        }
        rightSidebar.onSelect = { [weak model] id in model?.toggleRightPanel(id) }
        rightSidebar.onToggle = { [weak model] in model?.toggleRightSidebar() }
        rightSidebar.onOpenPluginSettings = { [weak model] in model?.showSettingsAction?(.plugins) }
        sidebarToggle.button.shortcut = .toggleSidebar
        sidebarToggle.button.onPress = { [weak model] in model?.toggleSidebar() }
        rightSidebarToggle.onPress = { [weak model] in model?.toggleRightSidebar() }
        subscription = model.changes.sink { [weak self] changes in self?.modelChanged(changes) }
        model.prepareTabAction = { [weak splits] tab in splits?.prepare(tab) }
        splits.reload()
        syncPanel()
        updateConnectionNotice()
        updateUpdateNotice()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let gestureMonitor { NSEvent.removeMonitor(gestureMonitor); self.gestureMonitor = nil }
        guard window != nil else { return }
        gestureMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.window,
                  self.model.appearance.sidebarGesture == .swipe,
                  !event.modifierFlags.contains(.option), event.hasPreciseScrollingDeltas,
                  event.momentumPhase.isEmpty else { return event }
            if event.phase.contains(.began) {
                self.swipeDistance = 0
                // Wide code, tables and diagrams scroll sideways themselves.
                self.swipeHandled = Self.scrollsSideways(event, in: self.window)
            }
            if self.swipeHandled, self.swipeDistance == 0 { return event }
            guard abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) else { return event }
            self.swipeDistance += event.scrollingDeltaX
            if !self.swipeHandled, abs(self.swipeDistance) > 65 {
                self.swipeHandled = true
                let expanded = self.swipeDistance > 0
                if self.model.sidebarExpanded != expanded { self.model.toggleSidebar() }
            }
            return nil
        }
    }

    /// Whether `event` is over a scroll view that has more to show sideways.
    static func scrollsSideways(_ event: NSEvent, in window: NSWindow?) -> Bool {
        var view = window?.contentView?.hitTest(event.locationInWindow)
        while let current = view {
            if let scroll = current as? NSScrollView, let document = scroll.documentView,
               document.frame.width > scroll.contentSize.width + 0.5 { return true }
            view = current.superview
        }
        return false
    }

    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }

    override var redrawsOnKeyChange: Bool { true }

    override func updateLayer() {
        backdrop.isHidden = !theme.glassEnabled
        backdrop.appearance = theme.nsAppearance
        backdrop.fill = theme.windowTint(isKey: window?.isKeyWindow ?? true)
        layer?.backgroundColor = (theme.glassEnabled ? NSColor.clear : theme.chrome).cgColor
        window?.isOpaque = !theme.glassEnabled
        window?.backgroundColor = theme.glassEnabled ? .clear : theme.chrome
    }

    private func modelChanged(_ changes: Set<ModelChange>) {
        if changes.contains(.settings), InterfaceMotion.duration(model.appearance.animationStyle) == 0 {
            // Cards, on their tabs' canvases, are the deepest views that move.
            InterfaceMotion.cancel(in: self, depth: 3)
        }
        if changes.contains(.state) || changes.contains(.settings) {
            splits.reload()
        }
        if changes.contains(.activity) { updateUpdateNotice() }
        if changes.contains(.activity) || changes.contains(.state) {
            splits.refreshHeaders()
            updateConnectionNotice()
        }
        if changes.contains(.settings) { notices.position = model.settings.notifications.position }
        if !changes.isDisjoint(with: [.panel, .settings, .state]) { syncPanel() }
        needsLayout = true
    }

    /// Shows the right panel the model asks for, following the repository.
    private func syncPanel() {
        defer { syncThreads() }
        rightSidebar.panels = model.rightSidebarPanels
        let visible = model.rightSidebarVisible
        let id = model.rightPanel
        if id != shownPanel || visible != shownSidebarVisible {
            if let old = shownPanel, old != id {
                model.rightPanelContent(old)?.didHide()
            }
            if !visible && shownSidebarVisible && previousIsProject == model.currentRepository.isProject {
                InterfaceMotion.dismiss(rightSidebar, style: model.appearance.animationStyle, slide: 24)
            }
            // Sized before the content arrives: constraints solved at zero
            // width leave controls such as checkboxes collapsed.
            if visible { rightSidebar.frame = rightSidebarFrame(id) }
            rightSidebar.content = id.flatMap { model.rightPanelContent($0) }?.view
            rightSidebar.selected = id
            rightSidebar.updateEmptyState()
            shownPanel = id
            shownSidebarVisible = visible
            shownPanelRepository = nil
            if let id { model.rightPanelContent(id)?.didShow() }
        }
        guard let id, let content = model.rightPanelContent(id) else { return }
        let repository = model.currentRepository
        if shownPanelRepository != repository.id {
            shownPanelRepository = repository.id
            content.currentRepositoryDidChange(repository)
        }
        model.updateFilesRoot()
        model.focusRightPanelIfRequested(id)
    }

    /// Shows a project's threads beside its coordinator for as long as the project shows.
    private func syncThreads() {
        let id = ProjectRightPanelId.threads
        let visible = model.threadsPaneVisible
        if visible, let panel = model.rightPanelContent(id) {
            if shownThreadsRepository != model.currentRepository.id {
                shownThreadsRepository = model.currentRepository.id
                panel.currentRepositoryDidChange(model.currentRepository)
            }
            if !shownThreads {
                shownThreads = true
                threadsPane.frame = threadsFrame(right: bounds.width - (shownSidebarVisible ? rightSidebarFrame(shownPanel).width : 0))
                threadsPane.content = panel.view
                panel.didShow()
            }
            let thread = model.activeProjectThreadPane(in: model.currentRepository.id)
            threadsPane.isActive = thread != nil && model.activePane == thread
        } else if shownThreads {
            shownThreads = false
            shownThreadsRepository = nil
            model.rightPanelContent(id)?.didHide()
        }
    }

    private static let connectionNotice = "connection"
    private static let updateNotice = "update"

    /// Says while the current repository's server is offline, until it is back.
    private func updateConnectionNotice() {
        let server = model.currentRepository.serverId
        let notice: Notice
        if let connection = model.connections[server], connection.isRestarting {
            // A quick restart goes unmentioned, and the update chip speaks for
            // a restart it started.
            guard connection.isRestartingSlowly, !(server.isLocal && model.updater.mentionsServerRestart) else {
                notices.remove(Self.connectionNotice)
                return
            }
            let name = server.isLocal ? "This Mac’s server" : model.serverName(server) ?? "The server"
            notices.show(Notice(tone: .neutral, icon: .spinner, message: "\(name) is restarting…", dismissible: false),
                         id: Self.connectionNotice)
            return
        }
        switch model.connectionState(server) {
        case .reconnecting:
            let name = server.isLocal ? "This Mac’s server" : model.serverName(server) ?? "The server"
            notice = Notice(tone: .warning, icon: .spinner, message: "\(name) is offline. Reconnecting…", button: "Retry",
                            dismissible: false)
        case .needsUser(let message):
            notice = Notice(tone: .danger, icon: .icon(.circleAlert), message: UpdateChip.sentence(message),
                            button: "Try Again", dismissible: false)
        case .ready, .connecting, .idle:
            notices.remove(Self.connectionNotice)
            return
        }
        notices.show(notice, id: Self.connectionNotice, action: { [weak self] in self?.model.connection(server)?.retryNow() })
    }

    /// A click in a pane makes it the active one: the project thread open in
    /// the Threads pane, or a pane of the split layout.
    func activatePane(for event: NSEvent) {
        let project = model.currentRepository
        if project.isProject, let pane = model.activeProjectThreadPane(in: project.id),
           let view = model.controller(for: pane)?.view, view.window === event.window,
           view.bounds.contains(view.convert(event.locationInWindow, from: nil)) {
            model.activatePane(pane)
            return
        }
        splits.activatePane(for: event)
    }

    var sidebarWidth: CGFloat {
        model.sidebarExpanded ? (liveSidebarWidth ?? model.sidebarWidth) : 0
    }

    /// The least width the splits keep beside the panels.
    private static let minimumSplitsWidth: CGFloat = 240

    /// The Threads pane's frame, ending at `right`.
    private func threadsFrame(right: CGFloat) -> NSRect {
        let room = right - sidebarWidth - Self.minimumSplitsWidth
        let width = min(liveThreadsWidth ?? model.threadsPaneWidth, max(room, RightPanelMetrics.minimumWidth))
        return NSRect(x: right - width, y: 0, width: width, height: bounds.height)
    }

    /// The right sidebar's frame, leaving the splits at least 240pt, and a
    /// project's Threads pane its least width.
    private func rightSidebarFrame(_ panelId: String?) -> NSRect {
        let kept = Self.minimumSplitsWidth + (model.threadsPaneVisible ? RightPanelMetrics.minimumWidth : 0)
        let width = min(livePanelWidth ?? model.rightPanelWidth(panelId),
                        max(bounds.width - sidebarWidth - kept, RightPanelMetrics.minimumWidth))
        return NSRect(x: bounds.width - width, y: 0, width: width, height: bounds.height)
    }

    override func layout() {
        super.layout()
        backdrop.frame = bounds
        let oldSplitFrame = InterfaceMotion.frame(splits)
        let oldSidebarFrame = InterfaceMotion.frame(sidebar.view)
        let oldPanelFrame = InterfaceMotion.frame(rightSidebar)
        let oldThreadsFrame = InterfaceMotion.frame(threadsPane)
        let isProject = model.currentRepository.isProject
        // Going to or from a project swaps the panels at once, as switching tabs does.
        let changed = previousSidebarExpanded != nil && previousIsProject == isProject &&
            (previousSidebarExpanded != model.sidebarExpanded || previousSidebarVisible != shownSidebarVisible)
        let style = model.appearance.animationStyle
        defer {
            if changed {
                splits.layoutForWorkspaceTransition()
                InterfaceMotion.animate(splits, from: oldSplitFrame, style: style)
                if model.sidebarExpanded {
                    InterfaceMotion.animate(sidebar.view, from: previousSidebarExpanded == true ? oldSidebarFrame : nil, style: style)
                }
                if shownThreads, previousThreads == true { InterfaceMotion.animate(threadsPane, from: oldThreadsFrame, style: style) }
                if shownSidebarVisible { InterfaceMotion.animate(rightSidebar, from: previousSidebarVisible == true ? oldPanelFrame : nil, style: style) }
            }
            previousSidebarExpanded = model.sidebarExpanded
            previousSidebarVisible = shownSidebarVisible
            previousThreads = shownThreads
            previousIsProject = isProject
        }
        let sidebarWidth = self.sidebarWidth
        let expanded = model.sidebarExpanded
        sidebar.view.isHidden = !expanded
        sidebar.view.frame = NSRect(x: 0, y: 0, width: sidebarWidth, height: bounds.height)
        sidebarToggle.reserve = max(sidebar.trafficLightsEnd - 2 * Metrics.gutter, 0)
        splits.sidebarToggle = expanded ? nil : sidebarToggle
        var right = bounds.width
        if shownSidebarVisible {
            rightSidebar.isHidden = false
            rightSidebar.frame = rightSidebarFrame(shownPanel)
            right = rightSidebar.frame.minX
        } else {
            rightSidebar.isHidden = true
        }
        threadsPane.isHidden = !shownThreads
        threadsPane.besideSidebar = shownSidebarVisible
        if shownThreads {
            threadsPane.frame = threadsFrame(right: right)
            right = threadsPane.frame.minX
        }
        // The toggle goes to the card at the top right: the Threads pane, or a pane's.
        let toggle = shownSidebarVisible ? nil : rightSidebarToggle
        splits.rightSidebarToggle = shownThreads ? nil : toggle
        (model.rightPanels[ProjectRightPanelId.threads] as? ProjectThreadsPanelContent)?.header.trailingView = shownThreads ? toggle : nil
        splits.frame = NSRect(x: sidebarWidth, y: 0, width: max(right - sidebarWidth, 0), height: bounds.height)
        notices.frame = bounds
    }

    /// Shows the updater's chip among the notices.
    private func updateUpdateNotice() {
        guard let chip = model.updater.chip else {
            notices.remove(Self.updateNotice)
            return
        }
        notices.show(chip.notice, id: Self.updateNotice, action: { [weak model] in
            guard let action = model?.updater.chip?.button?.action else { return }
            if action == .showChangelog { model?.showSettingsAction?(.changelog) }
            model?.updater.handle(action)
        }, dismiss: { [weak model] in model?.updater.dismissChip() })
    }
}

/// The sidebar toggle as the top-left card shows it while the sidebar is
/// collapsed: past the window buttons, then a pane header button.
final class SidebarToggleSlot: NSView {
    let button = HeaderButton(.panelLeft, label: "Show Sidebar")
    var reserve: CGFloat = 0 {
        didSet {
            guard reserve != oldValue else { return }
            invalidateIntrinsicContentSize()
            superview?.needsLayout = true
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var intrinsicContentSize: NSSize { NSSize(width: reserve + HeaderButton.side, height: HeaderButton.side) }

    override func layout() {
        super.layout()
        button.frame = NSRect(x: reserve, y: 0, width: HeaderButton.side, height: HeaderButton.side)
    }
}

/// A vertical edge dragged horizontally; reports the pointer's travel.
final class PanelResizeHandle: NSView {
    var onDrag: ((CGFloat?) -> Void)?
    var onBegin: (() -> Void)?
    var startWidth: CGFloat = 0

    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        onBegin?()
        let start = event.locationInWindow.x
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            onDrag?(next.locationInWindow.x - start)
            if next.type == .leftMouseUp { break }
        }
        onDrag?(nil)
    }
}
