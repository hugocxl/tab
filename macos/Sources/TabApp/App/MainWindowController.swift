import AppKit
import Combine
import TabClient
import TabCore
import TabProtocol

/// The one main window: full-size content, hidden title, the window
/// buttons inset on the sidebar's top row, the saved frame. It presents
/// dialogs, the palette and toasts for the model.
@MainActor
public final class MainWindowController: NSWindowController, NSWindowDelegate, AppPresenter, WindowActions {
    public let model: AppModel
    let sidebar: SidebarViewController
    let workspace: WorkspaceView
    let actions: Actions
    let keys: KeyDispatcher
    private let palette: PaletteController
    private let paletteSource: PaletteSource
    private var pendingFolderBrowser: ServerId?
    private var settingsWindow: SettingsWindowController?
    let settingsHost: SettingsHostImpl
    private lazy var settingsStore = SettingsStore(dirs: model.dirs, configFile: TabConfig.userFile(), host: settingsHost, theme: model.theme)
    private var subscriptions: Set<AnyCancellable> = []

    /// The window buttons' left edge.
    static let trafficLightsX: CGFloat = 2 * Metrics.gutter
    /// The space between the window buttons' origins, as AppKit first
    /// lays them out.
    private var windowButtonStep: CGFloat?

    public init(model: AppModel) {
        self.model = model
        sidebar = SidebarViewController(model: model)
        workspace = WorkspaceView(model: model, sidebar: sidebar)
        actions = Actions(model: model)
        keys = KeyDispatcher(model: model, actions: actions)
        GlassTooltip.chord = { [weak model] id in model?.settings.keymap.chord(id) }
        settingsHost = SettingsHostImpl(model: model)
        let window = MainWindow(contentRect: Self.initialFrame(model), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 640, height: 400)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.title = Release.appName
        window.collectionBehavior = [.fullScreenPrimary]
        // The theme styles the content only: the window's own appearance
        // sets its frame and shadow, which follow the system like other apps.
        workspace.appearance = model.theme.nsAppearance
        palette = PaletteController(parent: window)
        paletteSource = PaletteSource(model: model)
        super.init(window: window)
        window.delegate = self
        window.contentView = workspace
        window.onLayout = { [weak self] in self?.placeWindowButtons() }
        sidebar.actions = self
        actions.window = self
        keys.window = window
        keys.commandMouseDown = { [weak self] event in
            guard let self, !self.palette.isOpen else { return false }
            return self.workspace.splits.handleCommandMouseDown(event)
        }
        keys.paneMouseDown = { [weak self] event in
            guard let self, !self.palette.isOpen, self.window?.attachedSheet == nil else { return }
            self.workspace.activatePane(for: event)
        }
        keys.paletteKeyDown = { [weak self] event in
            guard let self, self.palette.isOpen else { return nil }
            return self.palette.handleKey(event)
        }
        keys.install()
        palette.source = paletteSource
        paletteSource.palette = palette
        paletteSource.actions = self
        paletteSource.perform = { [weak self] id in self?.actions.perform(id) }
        palette.actionsChord = model.settings.keymap.chord(.commandPaletteActions)
        settingsHost.store = settingsStore
        model.presenter = self
        model.showSettingsAction = { [weak self] category in self?.showSettings(category) }
        model.addAgentProviderAction = { [weak self] server in self?.showAddAgentProvider(on: server) }
        model.agentProvidersChangedAction = { [weak self] server in
            guard let self else { return }
            settingsStore.agentProvidersChanged(on: server)
            settingsHost.agentProvidersDidChange(on: server)
        }
        model.showAgentProvidersAction = { [weak self] server, provider in self?.showAgentProviders(on: server, provider: provider) }
        model.changes.sink { [weak self] changes in self?.modelChanged(changes) }.store(in: &subscriptions)
        model.theme.$palette.sink { [weak workspace] palette in workspace?.appearance = AppTheme.nsAppearance(palette) }
            .store(in: &subscriptions)
        updateTitle()
    }

    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// A new window's size when no saved bounds fit a screen.
    static let defaultSize = NSSize(width: 1200, height: 800)

    private static func initialFrame(_ model: AppModel) -> NSRect {
        if let bounds = model.state.window.bounds {
            let frame = NSRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height)
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) { return frame }
        }
        let size = defaultSize
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width = min(size.width, screen.width)
        let height = min(size.height, screen.height)
        return NSRect(x: screen.midX - width / 2, y: screen.midY - height / 2, width: width, height: height)
    }

    public func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        placeWindowButtons()
        workspace.layoutSubtreeIfNeeded()
        model.focusActiveContent()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window?.isKeyWindow == true, !self.palette.isOpen else { return }
            self.model.focusActiveContentIfIdle()
        }
        for problem in model.loadProblems { showToast(problem, error: true) }
    }

    private func modelChanged(_ changes: Set<ModelChange>) {
        if let server = pendingFolderBrowser, model.connectionState(server).isReady {
            pendingFolderBrowser = nil
            showRemoteFolderBrowser(server)
        }
        if changes.contains(.state) { updateTitle() }
        if changes.contains(.settings) {
            palette.actionsChord = model.settings.keymap.chord(.commandPaletteActions)
        }
        if changes.contains(.state) || changes.contains(.settings) { placeWindowButtons() }
        if changes.contains(.state) || changes.contains(.activity) {
            if palette.isOpen, palette.page == .root { palette.refresh() }
        }
    }

    private func updateTitle() {
        if let creation = model.activeWorktreeCreation {
            if window?.title != creation.name { window?.title = creation.name }
            window?.representedURL = nil
            window?.standardWindowButton(.documentIconButton)?.isHidden = true
            return
        }
        let repository = model.currentRepository
        let title = repository.home ? (model.activeTab?.title(active: model.activePane) ?? Release.appName) : model.title(of: repository)
        if window?.title != title { window?.title = title }
        // Setting it looks up the folder's icon, so only when it changes.
        let url = repository.serverId.isLocal ? URL(fileURLWithPath: repository.directory.rawValue) : nil
        if window?.representedURL != url { window?.representedURL = url }
        window?.standardWindowButton(.documentIconButton)?.isHidden = true
    }

    // MARK: Window buttons

    /// Puts the close, minimize and zoom buttons on the sidebar's top row,
    /// or on the top-left pane's header while the sidebar is collapsed.
    func placeWindowButtons() {
        guard let window, !window.styleMask.contains(.fullScreen),
              let close = window.standardWindowButton(.closeButton),
              let container = close.superview?.superview else {
            sidebar.trafficLightsEnd = Metrics.gutter
            return
        }
        let height = sidebar.isExpanded ? ChromeButton.rowHeight : Metrics.gutter * 2 + Metrics.headerHeight
        let frame = NSRect(x: 0, y: window.frame.height - height, width: window.frame.width, height: height)
        if container.frame != frame { container.frame = frame }
        // The workspace is added after the titlebar and would cover the buttons.
        if let themeFrame = container.superview, themeFrame.subviews.last !== container {
            themeFrame.addSubview(container, positioned: .above, relativeTo: nil)
        }
        if windowButtonStep == nil, let minimize = window.standardWindowButton(.miniaturizeButton) {
            windowButtonStep = minimize.frame.minX - close.frame.minX
        }
        let step = windowButtonStep ?? close.frame.width + 6
        var x = Self.trafficLightsX
        var end = x
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(kind) else { continue }
            let origin = NSPoint(x: x, y: (height - button.frame.height) / 2)
            if button.frame.origin != origin { button.setFrameOrigin(origin) }
            end = x + button.frame.width
            x += step
        }
        sidebar.trafficLightsEnd = end + 7
    }

    // MARK: NSWindowDelegate

    public func windowDidResize(_ notification: Notification) {
        placeWindowButtons()
        palette.parentFrameChanged()
        saveFrame()
    }

    public func windowDidMove(_ notification: Notification) {
        palette.parentFrameChanged()
        saveFrame()
    }

    private func saveFrame() {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        model.saveWindowFrame(window.frame)
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        model.windowDidChangeActive(true)
        model.focusActiveContentIfIdle()
    }

    public func windowDidResignKey(_ notification: Notification) {
        model.windowDidChangeActive(false)
    }

    public func windowDidEnterFullScreen(_ notification: Notification) {
        sidebar.trafficLightsEnd = Metrics.gutter
    }

    public func windowDidExitFullScreen(_ notification: Notification) {
        placeWindowButtons()
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.terminate(nil)
        return false
    }

    // MARK: AppPresenter

    public var workspaceViewport: CGSize? {
        let size = workspace.splits.bounds.size
        return size.width > 0 && size.height > 0 ? size : nil
    }

    public var terminalActivityObscured: Bool { palette.isOpen || window?.attachedSheet != nil }

    public func confirm(title: String, message: String, confirm: String, destructive: Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            ConfirmSheet.present(on: window, title: title, message: message, confirm: confirm, destructive: destructive,
                                 theme: model.theme) { continuation.resume(returning: $0) }
        }
    }

    public func showToast(_ message: String, style: Toast.Style) {
        workspace.notices.show(Toast.notice(message, style: style), lifetime: Toast.lifetime(style))
    }

    public func bringToFront() {
        NSApp.activate(ignoringOtherApps: true)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
    }

    public func showRemoteFolderBrowser(_ server: ServerId) {
        guard let window else { return }
        model.connectOnDemand(server)
        guard model.connectionState(server).isReady else {
            pendingFolderBrowser = server
            return
        }
        let start = model.state.serverHome(server)?.directory ?? ServerPath("/")
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 420), styleMask: [.titled], backing: .buffered, defer: true)
        panel.appearance = model.theme.nsAppearance
        guard let browser = model.remoteController.makeFolderBrowser(server: server, start: start, choose: { [weak self] path in
            self?.model.addRepository(path.rawValue, server: server)
        }) else { return }
        browser.dismiss = { [weak window, weak panel] in
            guard let panel else { return }
            window?.endSheet(panel)
        }
        let background = ThemedBackground(color: { $0.bg })
        background.addSubview(browser)
        browser.pinEdges(to: background)
        panel.contentView = background
        window.beginSheet(panel)
    }

    // MARK: WindowActions

    public func openPalette(_ page: PalettePage) {
        palette.toggle(page)
    }

    public func newWorktree(parent: RepositoryId) {
        NewWorktreeDialog.present(model: model, parent: parent, on: window)
    }

    public func newProject(anchor: NSView?) {
        NewProjectDialog.present(model: model, on: window)
    }

    public func rename(repository: RepositoryId, anchor: NSView?) {
        guard let target = model.state.repository(repository) else { return }
        let title = target.parentId == nil ? "Rename Repository" : "Rename Worktree"
        TextPrompt.show(title: title, value: target.name, confirm: "Rename", anchor: anchor, in: window) { [weak self] name in
            guard let self else { return nil }
            guard !name.isEmpty else { return "Enter a name." }
            if target.isProject {
                self.model.renameProject(repository, to: name)
            } else {
                self.model.renameRepository(repository, to: name)
            }
            return nil
        }
    }

    public func newWorkspace(adding repository: RepositoryId?, anchor: NSView?) {
        TextPrompt.show(title: "New Workspace", value: "", confirm: "Create", anchor: anchor, in: window) { [weak self] name in
            guard let self else { return nil }
            guard !name.isEmpty else { return "Enter a name." }
            let created = self.model.createWorkspace(name, adding: repository)
            if repository == nil, let created { self.model.selectWorkspace(created) }
            return nil
        }
    }

    public func renameWorkspace(_ id: WorkspaceId, anchor: NSView?) {
        guard let workspace = model.state.workspace(id) else { return }
        TextPrompt.show(title: "Rename Workspace", value: workspace.name, confirm: "Rename", anchor: anchor, in: window) { [weak self] name in
            guard !name.isEmpty else { return "Enter a name." }
            self?.model.renameWorkspace(id, to: name)
            return nil
        }
    }

    public func addRepository(anchor: NSView?) {
        let tabServers = model.settings.servers.filter(\.isTabServer)
        guard !tabServers.isEmpty, let anchor else {
            openPalette(.addRepository(.local))
            return
        }
        var remote: [NSMenuItem] = serversByGroup(tabServers, entry: { $0 }).flatMap { group, servers in
            let items: [NSMenuItem] = servers.map { server in
                ClosureMenuItem(server.name) { [weak self] in self?.openPalette(.addRepository(server.id)) }
            }
            return group.map { [NSMenuItem.submenu($0, items)] } ?? items
        }
        remote.append(.separator())
        remote.append(ClosureMenuItem("Manage Remote Servers…") { [weak self] in self?.model.showRemoteServersSettings() })
        let menu = NSMenu.make([
            ClosureMenuItem("Local") { [weak self] in self?.openPalette(.addRepository(.local)) },
            .submenu("Remote", remote),
        ])
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height), in: anchor)
    }

    public func showSettings() {
        showSettings(nil)
    }

    func showSettings(_ category: SettingsCategory?) {
        let controller = settingsWindow ?? SettingsWindowController(store: settingsStore, remoteController: model.remoteController)
        settingsWindow = controller
        controller.show(category)
    }

    /// Settings › Agents on `server`'s providers with the Add Provider dialog open.
    func showAddAgentProvider(on server: ServerId = .local) {
        let controller = settingsWindow ?? SettingsWindowController(store: settingsStore, remoteController: model.remoteController)
        settingsWindow = controller
        controller.addAgentProvider(on: server)
    }

    /// Settings › Agents on `server`'s providers, or on `provider`'s page.
    func showAgentProviders(on server: ServerId, provider: String?) {
        let controller = settingsWindow ?? SettingsWindowController(store: settingsStore, remoteController: model.remoteController)
        settingsWindow = controller
        controller.showAgents(on: server, provider: provider)
    }

    // MARK: Quitting

    /// Ends this Mac's terminals, then quits without another confirmation.
    func endAllSessionsAndQuit() {
        guard let main = model.connections[.local]?.main, model.connectionState(.local).isReady else {
            model.report("Connect to the server before ending all sessions.")
            return
        }
        Task {
            do {
                for session in try await main.sessions() { try await main.endSession(session.id) }
                NSApp.terminate(nil)
            } catch {
                model.report("Could not end all sessions: \(error.localizedDescription)")
            }
        }
    }
}

/// The main window; it places its buttons again whenever AppKit lays out
/// the title bar.
final class MainWindow: NSWindow {
    var onLayout: (() -> Void)?

    override func layoutIfNeeded() {
        super.layoutIfNeeded()
        onLayout?()
    }
}
