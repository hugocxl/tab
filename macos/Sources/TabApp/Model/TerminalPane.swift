import AppKit
import UniformTypeIdentifiers
import TabClient
import TabCore
import TabProtocol

/// A terminal pane: a `TerminalSessionController` attached through its
/// server's main connection, made once the server created the session and
/// again after a reconnect, keeping the last screen meanwhile.
@MainActor
final class TerminalPane: PaneContentController {
    let pane: PaneId
    let server: ServerId
    let repository: RepositoryId
    weak var model: AppModel?
    let view: NSView
    var titleDidChange: (() -> Void)?

    private let host: TerminalHostView
    private(set) var session: TerminalSessionController?
    /// A plugin shows the terminal in a floating window over other apps,
    /// where it sizes itself to fit though Tab isn't the app in use.
    var isFloating = false {
        didSet { session?.sizesWhileInactive = isFloating }
    }
    private var backend: ObjectIdentifier?
    private var visible = false
    private var lastGrid: RunGrid?
    private var fontSize: Double?

    init(context: PaneContext) {
        pane = context.pane.id
        server = context.repository.serverId
        repository = context.repository.id
        model = context.model
        fontSize = context.model.terminalFontSizes[pane.description]
        host = TerminalHostView()
        view = host
        refresh()
    }

    // MARK: PaneContentController

    var title: String {
        if let session, !session.displayTitle.isEmpty { return session.displayTitle }
        return model?.state.pane(pane)?.title ?? "Terminal"
    }

    var icon: NSImage? {
        guard let agent = model?.agent(in: pane) else { return nil }
        return AgentLogo.image(for: agent.provider, lightBackground: AppTheme.shared.palette.isLight)
    }

    var progress: TerminalProgress? { model?.progress(in: pane) }

    var directory: ServerPath? { session?.directory }

    /// The grid size to create the session with, from the pane's size.
    var estimatedSize: Size? {
        guard let session, session.view.bounds.width > 0 else { return nil }
        return session.view.viewport
    }

    var hasFocus: Bool { session?.view.isFocused ?? false }

    func focusContent() {
        guard let session else {
            view.window?.makeFirstResponder(host)
            return
        }
        view.window?.makeFirstResponder(session.view)
    }

    func didShow() {
        visible = true
        refresh()
        guard let session else { return }
        session.setVisible(true)
        if session.state == .detached { attachWhenLaidOut(session) }
    }

    func didHide() {
        visible = false
        session?.setVisible(false)
    }

    func dispose() {
        session?.detach()
        session = nil
    }

    var headerActions: [PaneAction] {
        guard let model, model.state.pane(pane)?.proxy == true else { return [] }
        return [PaneAction(id: "proxy", icon: .network, label: "Uses the proxy", isActive: true) { [weak model] in
            model?.proxyController.showSetUp()
        }]
    }

    var contextMenu: NSMenu? { nil }

    /// Terminal key bindings and the terminal's own shortcuts come before the
    /// app's while the terminal has the keyboard.
    func handleKeyFirst(_ event: NSEvent) -> Bool {
        guard let view = session?.view, view.isFocused, view.handledShortcut(event) != nil else { return false }
        return view.performKeyEquivalent(with: event)
    }

    /// Asks before closing while a program other than the shell runs.
    func willClose() async -> Bool {
        guard let model, model.settings.window.confirmRunningProcess,
              let process = session?.process, !process.isShell, !process.name.isEmpty,
              model.settings.window.closeBehavior == .closeSession
        else { return true }
        return await model.presenter?.confirm(
            title: "Close this terminal?",
            message: "“\(process.name)” is still running in it. Closing the terminal ends it.",
            confirm: "Close",
            destructive: true
        ) ?? true
    }

    // MARK: Session

    /// Makes or remakes the session controller when the pane has a session
    /// and its server is connected.
    func refresh() {
        guard let model else { return }
        let sessionId = model.state.pane(pane)?.content.session
        let connection = model.connections[server]
        guard let sessionId, let client = connection?.main, connection?.state.isReady == true else {
            if session == nil { host.status = statusText() }
            return
        }
        let identity = ObjectIdentifier(client)
        if let session, session.session == sessionId, backend == identity { return }
        let responder = host.window?.firstResponder
        let unfocused = responder == nil || responder === host.window
        let hadFocus = responder === host || (session.map { responder === $0.view } ?? false)
            || unfocused && model.activePane == pane
        if let old = session {
            lastGrid = old.view.grid
            fontSize = old.view.fontSize
            old.detach()
        }
        let controller = TerminalSessionController(
            session: sessionId, backend: client.terminalBackend, settings: model.terminalSettings,
            palette: palette(), remote: !server.isLocal, directory: nil, cachedGrid: lastGrid
        )
        controller.view.basePadding = 2
        controller.view.shortcuts = Self.shortcuts(model.settings.keymap)
        if let fontSize { controller.view.setFontSize(fontSize) }
        controller.delegate = self
        controller.view.delegate = self
        controller.sizesWhileInactive = isFloating
        session = controller
        backend = identity
        host.content = controller.containerView
        if hadFocus { host.window?.makeFirstResponder(controller.view) }
        host.status = nil
        if visible {
            attachWhenLaidOut(controller)
        } else {
            controller.setVisible(false)
        }
        titleDidChange?()
    }

    /// Attaches once the view has its size, so the session gets the pane's
    /// grid rather than an empty one.
    private func attachWhenLaidOut(_ controller: TerminalSessionController, attempt: Int = 0) {
        guard attempt < 40 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0 : 0.05)) { [weak self, weak controller] in
            MainActor.assumeIsolated {
                guard let self, let controller, self.session === controller, self.visible else { return }
                self.host.layoutSubtreeIfNeeded()
                // The viewport is never under 1×1, so only the bounds tell a
                // laid-out view from one still waiting for its pane's size.
                guard controller.view.bounds.width > 0, controller.view.bounds.height > 0 else {
                    self.attachWhenLaidOut(controller, attempt: attempt + 1)
                    return
                }
                controller.attach()
            }
        }
    }

    func connectionChanged() {
        refresh()
        if let state = model?.connectionState(server), state.isOffline {
            host.status = session == nil ? statusText() : nil
            host.banner = "Disconnected"
        } else {
            host.banner = nil
        }
    }

    func progressChanged() { titleDidChange?() }

    func apply(settings: TerminalSettings) {
        guard let session else { return }
        session.apply(settings: settings, palette: palette(settings))
        fontSize = session.view.fontSize
        if let model { session.view.shortcuts = Self.shortcuts(model.settings.keymap) }
        updateTitle()
    }

    private func statusText() -> String {
        guard let model else { return "" }
        switch model.connectionState(server) {
        case .ready: return model.state.pane(pane)?.content.session == nil ? "Starting…" : "Connecting…"
        case .connecting, .idle: return "Connecting…"
        case .reconnecting: return "Disconnected"
        case .needsUser(let message): return message
        }
    }

    private func palette(_ settings: TerminalSettings? = nil) -> TerminalPalette {
        let theme = model?.theme ?? AppTheme.shared
        var palette = TerminalPalette(scheme: theme.scheme, settings: settings ?? model?.terminalSettings ?? TerminalSettings(),
                               dark: !theme.palette.isLight, background: RGBColor(theme.card))
        palette.transparentBackground = theme.glassPanes
        return palette
    }

    /// The terminal's shortcuts as the keymap binds them.
    static func shortcuts(_ keymap: Keymap) -> [KeyChord: TerminalCommand] {
        let commands: [(ShortcutId, TerminalCommand)] = [
            (.copy, .copy), (.paste, .paste), (.find, .find), (.findNext, .findNext), (.findPrevious, .findPrevious),
            (.previousPrompt, .previousPrompt), (.nextPrompt, .nextPrompt), (.scrollToBottom, .scrollToBottom),
            (.selectCommandOutput, .selectCommandOutput),
            (.increaseFontSize, .increaseFontSize(1)), (.decreaseFontSize, .decreaseFontSize(1)),
        ]
        var shortcuts: [KeyChord: TerminalCommand] = [:]
        for (id, command) in commands {
            let context = id.definition.contexts.first ?? nil
            for key in keymap.keys(id.rawValue, context: context) {
                if let chord = try? KeyChord(key) { shortcuts[chord] = command }
            }
            if id == .findPrevious, let chord = keymap.chord(id) { shortcuts[chord] = command }
        }
        if let reset = try? KeyChord("cmd-0") { shortcuts[reset] = .resetFontSize }
        return shortcuts
    }

    /// Runs a terminal command on this pane, from the menu bar or palette.
    func perform(_ command: TerminalCommand) {
        session?.view.perform(command)
    }
}

extension TerminalPane: PanePrewarming {
    func prewarm() {
        guard !visible else { return }
        refresh()
        session?.fetchScreen()
    }
}

extension TerminalPane: TerminalSessionControllerDelegate {
    func terminalSession(_ session: TerminalSessionController, didChangeState state: TerminalSessionState) {
        if case .ended = state, let model, let id = model.state.pane(pane)?.content.session {
            model.sessionEnded(server, id)
        }
        if case .failed(let message) = state {
            host.status = message
        } else if self.session === session {
            host.status = nil
        }
        titleDidChange?()
    }

    func terminalSession(_ session: TerminalSessionController, didChangeTitle title: String) {
        updateTitle()
    }

    func terminalSession(_ session: TerminalSessionController, didChangeDirectory directory: ServerPath) {
        updateTitle()
        if model?.activePane == pane { model?.updateFilesRoot() }
    }

    func terminalSession(_ session: TerminalSessionController, didChangeForegroundProcess process: ForegroundProcess) {
        updateTitle()
        model?.notify(.state)
    }

    func terminalSession(_ session: TerminalSessionController, didWriteClipboard text: String) {
        model?.presenter?.showToast("A program in the terminal copied to the clipboard", style: .info)
    }

    func terminalSession(_ session: TerminalSessionController, didRefuseClipboardWrite text: String) {
        model?.presenter?.showToast("Kept the clipboard: a terminal you are not typing in tried to copy to it", style: .info)
    }

    func terminalSession(_ session: TerminalSessionController, didChangeFontSize size: Double) {
        fontSize = size
        model?.terminalFontSizes[pane.description] = size
        model?.scheduleSave()
    }

    private func updateTitle() {
        guard let model, let session else { return }
        let title = session.displayTitle
        if !title.isEmpty, model.state.pane(pane)?.title != TerminalTitle.sanitizeOrDefault(title) {
            model.edit { try $0.setPaneTitle(pane, title) }
        }
        titleDidChange?()
    }
}

extension TerminalPane: TerminalViewDelegate {
    func terminalView(_ view: TerminalView, openURL url: URL) {
        guard let model else { return }
        let scheme = url.scheme?.lowercased() ?? ""
        if url.isFileURL {
            // Never straight to Launch Services: a file link could name an
            // app or script, which would run without asking.
            let path = url.path
            guard !path.isEmpty else { return }
            if session?.isRemote ?? false {
                terminalView(view, openRemoteFile: path, line: nil, column: nil)
            } else {
                terminalView(view, openFile: path, line: nil, column: nil)
            }
            return
        }
        if model.settings.browser.enabled, model.settings.browser.openTerminalLinks, ["http", "https"].contains(scheme) {
            model.openBrowser(url: url.absoluteString, repository: repository)
            return
        }
        guard !Self.directLinkSchemes.contains(scheme) else {
            NSWorkspace.shared.open(url)
            return
        }
        switch model.terminalSettings.appLinks {
        case .always:
            NSWorkspace.shared.open(url)
        case .never:
            model.presenter?.showToast("Links that open apps are off in Terminal settings", error: true)
        case .ask:
            guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else {
                model.presenter?.showToast("No app opens \(scheme): links", error: true)
                return
            }
            let name = FileManager.default.displayName(atPath: app.path)
            Task { @MainActor in
                let open = await model.presenter?.confirm(
                    title: "Open this link in \(name)?",
                    message: "A program in the terminal printed “\(TerminalLinkPreview.text(for: .url(url)))”.",
                    confirm: "Open", destructive: false
                ) ?? false
                if open { NSWorkspace.shared.open(url) }
            }
        }
    }

    /// Links that open without asking: web and mail. File links never do,
    /// since a file can be an app or script.
    static let directLinkSchemes: Set<String> = ["http", "https", "mailto"]

    /// What a local file link does.
    enum FileLinkAction: Equatable {
        /// Inside a repository other than Home: Tab's editor.
        case editor(RepositoryId)
        /// The user's chosen file opener, given the file as a document.
        case openWith(app: URL)
        /// An app, script, executable or package: shown in Finder, never run.
        case reveal
        /// A plain folder: opens in Finder.
        case folder
        /// A document outside the repositories: opens in its default app,
        /// as the Terminal settings' app link policy says.
        case document
    }

    static func fileLinkAction(path: String, opener: String, server: ServerId, repositories: [Repository],
                               launchable: (String) -> Bool = TerminalPane.isLaunchable,
                               isFolder: (String) -> Bool = TerminalPane.isPlainFolder) -> FileLinkAction {
        let path = URL(fileURLWithPath: path).standardizedFileURL.path
        guard opener == OpenerSettings.tabEditor else { return .openWith(app: URL(fileURLWithPath: opener)) }
        if let owner = repositories
            .filter({ $0.serverId == server && !$0.home && RemoteFileCopy.relative(path, to: $0.directory) != nil })
            .max(by: { $0.directory.rawValue.count < $1.directory.rawValue.count }) {
            return .editor(owner.id)
        }
        if launchable(path) { return .reveal }
        if isFolder(path) { return .folder }
        return .document
    }

    /// Extensions Launch Services runs or installs rather than shows.
    nonisolated static let launchableExtensions: Set<String> = [
        "app", "appex", "action", "applescript", "bash", "command", "csh", "definition", "fileloc", "inetloc",
        "jar", "js", "jxa", "kext", "ksh", "mobileconfig", "mpkg", "osax", "pkg", "pl", "plugin", "prefpane",
        "py", "rb", "saver", "scpt", "scptd", "service", "sh", "shortcut", "terminal", "tool", "url", "webloc",
        "workflow", "wflow", "zsh",
    ]

    /// Whether opening `path` could run code: a known script or app
    /// extension, a package or app bundle, an executable type, or a file
    /// with its execute bit set.
    nonisolated static func isLaunchable(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        for candidate in [url, url.resolvingSymlinksInPath()] {
            if launchableExtensions.contains(candidate.pathExtension.lowercased()) { return true }
            let values = try? candidate.resourceValues(forKeys: [
                .isDirectoryKey, .isApplicationKey, .isExecutableKey, .contentTypeKey,
            ])
            if values?.isApplication == true { return true }
            if let type = values?.contentType,
               [UTType.application, .executable, .script, .shellScript, .appleScript, .unixExecutable,
                .applicationBundle, .bundle].contains(where: { type.conforms(to: $0) }) { return true }
            if values?.isDirectory != true, values?.isExecutable == true { return true }
        }
        return false
    }

    nonisolated static func isPlainFolder(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    func terminalView(_ view: TerminalView, openFile path: String, line: Int?, column: Int?) {
        guard let model else { return }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        switch Self.fileLinkAction(path: path, opener: model.settings.openers.file, server: server,
                                   repositories: model.state.repositories) {
        case .editor(let owner):
            model.openEditor(repository: owner, path: url.path, line: line, column: column)
        case .openWith(let app):
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        case .folder:
            NSWorkspace.shared.open(url)
        case .reveal:
            NSWorkspace.shared.activateFileViewerSelecting([url])
            model.presenter?.showToast("Showed “\(url.lastPathComponent)” in Finder instead of running it", style: .info)
        case .document:
            openDocument(url, model: model)
        }
    }

    /// A document outside the repositories: asks first, naming the file and
    /// the app it opens in, unless the app link policy says otherwise.
    private func openDocument(_ url: URL, model: AppModel) {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return
        }
        switch model.terminalSettings.appLinks {
        case .always:
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        case .never:
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .ask:
            let name = FileManager.default.displayName(atPath: app.path)
            Task { @MainActor in
                let open = await model.presenter?.confirm(
                    title: "Open this file in \(name)?",
                    message: "A program in the terminal linked to “\(TerminalLinkPreview.text(for: .file(path: url.path, line: nil, column: nil)))”.",
                    confirm: "Open", destructive: false
                ) ?? false
                if open {
                    NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration(),
                                            completionHandler: nil)
                }
            }
        }
    }

    func terminalView(_ view: TerminalView, openRemoteFile path: String, line: Int?, column: Int?) {
        let menu = remoteFileMenu(path: path, line: line, column: column)
        menu.popUp(positioning: nil, at: view.convert(view.window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil), in: view)
    }

    /// The remote link's two actions, with the download disabled while offline.
    func remoteFileMenu(path: String, line: Int?, column: Int?) -> NSMenu {
        let open = ClosureMenuItem("Open a Copy") { [weak self] in
            guard let self, let model = self.model,
                  let owner = RemoteFileCopy.repository(for: path, server: self.server, in: model.state.repositories),
                  let side = model.sideClient(for: owner.id) else { return }
            let name = model.serverName(self.server) ?? "the server"
            Task {
                do {
                    let copy = try await RemoteFileCopy.download(path, repository: owner.id, directory: owner.directory, serverName: name, through: side)
                    model.openEditor(repository: self.repository, path: copy.path, line: line, column: column)
                } catch {
                    model.report("Could not open a copy: \(error.message)")
                }
            }
        }
        let owner = model.flatMap { RemoteFileCopy.repository(for: path, server: server, in: $0.state.repositories) }
        open.isEnabled = owner.flatMap { model?.sideClient(for: $0.id) } != nil
        let copy = ClosureMenuItem("Copy Path") { [weak self] in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
            self?.model?.presenter?.showToast("Copied the path", style: .success)
        }
        return NSMenu.make([open, copy])
    }

    func terminalViewContextMenuItems(_ view: TerminalView) -> TerminalContextMenu.ShellItems {
        var items = TerminalContextMenu.ShellItems()
        if let model, let tab = model.activeTab, tab.panes.count < 2 {
            items.disabled = [.equalizeSplits, .toggleZoom]
        }
        if model?.activeTab?.zoomed == pane { items.titles[.toggleZoom] = "Restore Pane" }
        guard let model else { return items }
        let proxy = proxyItem(model)
        items.shown.removeAll { $0 == .applyProxy }
        if proxy != .setUp, let index = items.shown.firstIndex(of: .setUpProxy) {
            items.shown.insert(.applyProxy, at: index + 1)
            items.titles[.applyProxy] = proxy.title
            if !proxy.isEnabled { items.disabled.insert(.applyProxy) }
        }
        return items
    }

    func terminalView(_ view: TerminalView, perform item: TerminalContextMenu.Item) {
        guard let model else { return }
        model.focusPane(pane)
        switch item {
        case .splitRight: model.split(.right)
        case .splitDown: model.split(.down)
        case .toggleZoom: model.toggleZoom(pane)
        case .equalizeSplits: model.equalizeSplits()
        case .detach: model.detachTerminal(pane)
        case .close: model.closePane(pane)
        case .setUpProxy: model.proxyController.showSetUp()
        case .applyProxy: model.proxyController.perform(proxyItem(model), pane: pane)
        case .copy, .paste, .selectAll, .selectCommandOutput, .find, .clear: break
        }
    }

    private func proxyItem(_ model: AppModel) -> ProxyMenuItem {
        let live = session?.state == .live
        return model.proxy.menuItem(paneUsesProxy: model.state.pane(pane)?.proxy ?? false, canRestart: live)
    }

    func terminalView(_ view: TerminalView, didChangeFocus focused: Bool) {
        guard focused, let model else { return }
        if model.activePane != pane { model.focusPane(pane) }
        model.acknowledgeFocusedActivity()
    }
}

/// Holds a terminal's content, or a status line before it has one, with
/// an offline banner over it.
final class TerminalHostView: ThemedView {
    var content: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let content {
                content.frame = bounds
                content.autoresizingMask = [.width, .height]
                addSubview(content, positioned: .below, relativeTo: nil)
            }
        }
    }

    var status: String? {
        didSet {
            statusLabel.stringValue = status ?? ""
            statusLabel.isHidden = status == nil
        }
    }

    var banner: String? {
        didSet {
            bannerLabel.stringValue = banner ?? ""
            bannerView.isHidden = banner == nil
        }
    }

    private let statusLabel = makeLabel("", font: AppFont.body)
    private let bannerView = ThemedBackground(color: { $0.raised })
    private let bannerLabel = makeLabel("", font: AppFont.footnoteMedium)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        statusLabel.alignment = .center
        statusLabel.isHidden = true
        addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            statusLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
        ])
        bannerView.cornerRadius = 6
        bannerView.translatesAutoresizingMaskIntoConstraints = false
        bannerView.isHidden = true
        bannerView.addSubview(bannerLabel)
        addSubview(bannerView)
        NSLayoutConstraint.activate([
            bannerView.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            bannerView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            bannerLabel.leadingAnchor.constraint(equalTo: bannerView.leadingAnchor, constant: 8),
            bannerLabel.trailingAnchor.constraint(equalTo: bannerView.trailingAnchor, constant: -8),
            bannerLabel.topAnchor.constraint(equalTo: bannerView.topAnchor, constant: 3),
            bannerLabel.bottomAnchor.constraint(equalTo: bannerView.bottomAnchor, constant: -3),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { content == nil }

    override func themeDidChange() {
        statusLabel.textColor = theme.fgDim
        bannerLabel.textColor = theme.warning
    }
}
