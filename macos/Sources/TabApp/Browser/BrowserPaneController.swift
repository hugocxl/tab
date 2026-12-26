import AppKit
import TabClient
import TabCore
import TabProtocol
import UniformTypeIdentifiers
import WebKit

/// A browser pane: a toolbar over a `WKWebView` browsing with one profile's
/// website data store. The page keeps running while the pane is hidden. In
/// a remote tab, pages load through the tab's server, so its network and its
/// `localhost` are the ones the page sees.
/// The pane reports its address, profile, title and icon to its host, which
/// saves them; `tabId` is the ID `tab browser` names it by.
@MainActor
public final class BrowserPaneController: NSViewController {
    /// What the live page is doing.
    public struct PageState: Equatable, Sendable {
        public var url = ""
        public var title = ""
        public var loading = false
        public var progress = 0.0
        public var canGoBack = false
        public var canGoForward = false
        /// Loads started so far, for `waitForNavigation`.
        public var loads = 0
        public var error: LoadError?
    }

    public struct LoadError: Equatable, Sendable {
        public var url: String
        public var message: String
    }

    public let tabId: String
    public private(set) weak var host: BrowserHost?
    public private(set) var profile: BrowserProfile
    public private(set) var page = PageState()
    public private(set) var favicon: NSImage?
    public internal(set) var zoom = 1.0
    public private(set) var webView: WKWebView?
    /// The user's notes on the page and the tools that make them.
    private(set) lazy var annotator = BrowserAnnotator(pane: self)
    /// Whether the user is choosing an element to copy.
    public private(set) var selectingElement = false
    /// What agents driving the pane keep on it.
    let agent = BrowserAgentState()
    /// The page's size when an agent set one, else it fills the pane.
    var viewport: CGSize?
    var webViewConstraints: [NSLayoutConstraint] = []

    /// How the page shows: its site's zoom, or a fixed size.
    var display = BrowserDisplayState()
    let memory = BrowserMemoryState()
    let downloads = BrowserDownloads()
    /// Where downloads go instead of ~/Downloads, for tests.
    var downloadFolder: URL?
    /// The local file the user opened here, while the pane shows it.
    private(set) var fileScope: BrowserFileScope?
    /// Whether a question of the page's is on screen.
    private(set) var showingAlert = false

    let profiles: BrowserProfiles
    let toolbar = BrowserToolbar()
    let responsiveBar = BrowserResponsiveBar()
    let downloadShelf = BrowserDownloadShelf()
    let presence = BrowserAgentPresence()
    private let findBar = BrowserFindBar()
    let content = FlippedView()
    private let placeholder = BrowserPlaceholder()
    private let suggestions = BrowserSuggestionsPanel()
    private var observations: [NSKeyValueObservation] = []
    private(set) var settings: BrowserSettings
    private var initialURL: String?
    private var pickerGeneration = 0
    /// Whose network the pane loads from, fixed by its tab.
    private(set) lazy var network: BrowserNetwork = host?.browserNetwork(forTab: tabId) ?? .local
    private var findQuery = ""
    /// While a remote tab's loopback rules compile, the address to load once they are in place.
    private var waitingForRules: String??

    /// A pane showing `state`'s address with its profile (the default
    /// profile when it has none or it is gone).
    public init(tabId: String, state: BrowserPane, host: BrowserHost) {
        self.tabId = tabId
        self.host = host
        profiles = host.browserProfiles
        settings = host.browserSettings
        profile = host.browserProfiles.profile(forSaved: state.profile)
        initialURL = state.url
        super.init(nibName: nil, bundle: nil)
        favicon = state.url.flatMap { host.rememberedFavicon(for: $0) }
        profiles.panes.register(self)
    }

    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func viewWillDisappear() {
        super.viewWillDisappear()
        suggestions.dismiss()
        annotator.paneHidden()
    }

    // MARK: View

    public override func loadView() {
        let root = BrowserPaneView()
        root.controller = self
        let theme = host?.theme ?? .shared
        root.theme = theme
        toolbar.theme = theme
        findBar.theme = theme
        placeholder.theme = theme
        content.translatesAutoresizingMaskIntoConstraints = false
        findBar.isHidden = true
        let column = NSStackView(views: [toolbar, responsiveBar, findBar, downloadShelf, content])
        column.orientation = .vertical
        column.spacing = 0
        column.alignment = .width
        column.distribution = .fill
        column.translatesAutoresizingMaskIntoConstraints = false
        content.setContentHuggingPriority(.defaultLow, for: .vertical)
        root.addSubview(column)
        column.pinEdges(to: root)
        content.addSubview(placeholder)
        placeholder.pinEdges(to: content)
        content.addSubview(presence)
        presence.pinEdges(to: content)
        for part in [responsiveBar, downloadShelf, presence] { part.theme = theme }
        view = root
        annotator.install(in: content)
        wireToolbar()
        wireResponsiveBar()
        wireDownloads()
        toolbar.address.favicon = favicon
        apply(settings: settings)
    }

    private func wireToolbar() {
        toolbar.back.onPress = { [weak self] in self?.goBack() }
        toolbar.forward.onPress = { [weak self] in self?.goForward() }
        toolbar.reload.onPress = { [weak self] in
            guard let self else { return }
            page.loading ? stop() : reload()
        }
        toolbar.annotate.onPress = { [weak self] in self?.annotator.toggle() }
        toolbar.annotateMenu.onPress = { [weak self] in
            guard let self else { return }
            annotator.showMenu(from: toolbar.annotateMenu)
        }
        toolbar.external.onPress = { [weak self] in self?.showExternalMenu() }
        toolbar.profile.onClick = { [weak self] in self?.showProfileMenu() }
        toolbar.more.onPress = { [weak self] in self?.showMoreMenu() }
        let address = toolbar.address
        address.onFocus = { [weak self] in
            guard let self else { return }
            address.field.currentEditor()?.selectAll(nil)
            updateSuggestions("")
        }
        address.onChange = { [weak self] text in self?.updateSuggestions(text) }
        address.onSubmit = { [weak self] text in
            guard let self else { return }
            let chosen = suggestions.isVisible ? suggestions.selected.map { self.suggestions.entries[$0].url } : nil
            submit(chosen ?? text)
        }
        address.onMove = { [weak self] down in self?.moveSuggestion(down: down) ?? false }
        address.onCancel = { [weak self] in
            guard let self else { return false }
            if suggestions.isVisible {
                suggestions.dismiss()
                return true
            }
            focusPage()
            return true
        }
        address.onEndEditing = { [weak self] in
            guard let self else { return }
            suggestions.dismiss()
            toolbar.address.text = Self.displayAddress(page.url)
        }
        suggestions.onChoose = { [weak self] row in
            guard let self, suggestions.entries.indices.contains(row) else { return }
            submit(suggestions.entries[row].url)
        }
        findBar.onChange = { [weak self] query in self?.find(query, backwards: false) }
        findBar.onStep = { [weak self] backwards in
            guard let self else { return }
            find(findBar.field.stringValue, backwards: backwards)
        }
        findBar.onClose = { [weak self] in self?.closeFind() }
        placeholder.onSearch = { [weak self] in self?.focusAddress() }
        placeholder.onRetry = { [weak self] in self?.reload() }
    }

    /// Applies changed browser settings: the search engine, and whether the
    /// built-in browser is on at all.
    public func apply(settings: BrowserSettings) {
        self.settings = settings
        guard isViewLoaded else { return }
        guard settings.enabled else {
            suggestions.dismiss()
            findBar.isHidden = true
            tearDownWebView()
            memory.unloaded = false
            memory.savedPage = nil
            toolbar.isHidden = true
            responsiveBar.isHidden = true
            downloadShelf.isHidden = true
            placeholder.kind = .disabled
            placeholder.isHidden = false
            return
        }
        toolbar.isHidden = false
        responsiveBar.isHidden = display.viewport == nil
        downloadShelf.show(downloads.items)
        if webView == nil, !memory.unloaded { makeWebView(loading: initialURL) }
        scheduleMemorySaver()
        refreshChrome()
    }

    private func makeWebView(loading url: String?) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = profiles.dataStore(for: profile, server: network.server)
        configuration.userContentController.add(BrowserLogHandler(pane: self), contentWorld: .page,
                                                name: BrowserAgentScripts.logHandler)
        if agent.driven { configuration.userContentController.addUserScript(logCaptureScript) }
        listenToFrames(configuration)
        annotator.listen(configuration)
        watchEdits(configuration)
        memory.edited = false
        configuration.preferences.isElementFullscreenEnabled = true
        // Pages open windows only from a click; a popup opens a pane.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let webView = BrowserWebView(frame: content.bounds, configuration: configuration)
        webView.controller = self
        webView.isInspectable = true
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        restoreDisplay(webView)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(webView, positioned: .below, relativeTo: placeholder)
        self.webView = webView
        layOutWebView()
        observe(webView)
        scheduleMemorySaver()
        toolbar.profile.name = profile.name
        if case .remote(_, let name) = network { toolbar.via = name }
        guard network.server != nil else { return start(url) }
        // A remote tab's pages load only once the loopback rules are in place.
        let controller = configuration.userContentController
        waitingForRules = .some(url)
        RemoteLoopbackRules.load { [weak self, weak webView] rules in
            guard let self, let webView, self.webView === webView, case .some(let pending) = self.waitingForRules else { return }
            if let rules { controller.add(rules) }
            self.waitingForRules = nil
            self.start(pending)
        }
    }

    private func start(_ url: String?) {
        if let webView, restorePage(in: webView) {
            page.loading = true
            return refreshChrome()
        }
        if fileScope == nil, network.server == nil, let url { fileScope = profiles.localFiles.scope(forSaved: url) }
        if let fileScope {
            page.url = fileScope.file.absoluteString
            page.loading = true
            toolbar.address.text = page.url
            webView?.loadFileURL(fileScope.file, allowingReadAccessTo: fileScope.folder)
            refreshChrome()
        } else if let url, !BrowserAddress.isBlank(url) {
            load(url)
        } else {
            page = PageState()
            refreshChrome()
        }
    }

    /// Loads `url` in a new web view, with a local file's access or none.
    func replacePage(loading url: String, scope: BrowserFileScope?) {
        tearDownWebView()
        page = PageState()
        fileScope = scope
        initialURL = url
        memory.unloaded = false
        memory.savedPage = nil
        if settings.enabled, isViewLoaded { makeWebView(loading: url) }
        reportState()
        reportTitle()
    }

    func tearDownWebView() {
        cancelElementPicker()
        annotator.pageClosed()
        observations.removeAll()
        guard let webView else { return }
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        if case .some(let pending) = waitingForRules, let pending { initialURL = pending }
        waitingForRules = nil
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.removeFromSuperview()
        webViewConstraints = []
        initialURL = page.url.isEmpty ? initialURL : page.url
        self.webView = nil
    }

    private func observe(_ webView: WKWebView) {
        observations = [
            webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.urlChanged(view.url?.absoluteString) }
            },
            webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.titleChanged(view.title ?? "") }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.page.loading = view.isLoading
                    self.refreshChrome()
                }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.page.progress = view.estimatedProgress
                    self.toolbar.setProgress(self.page.progress, loading: self.page.loading)
                }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    self?.page.canGoBack = view.canGoBack
                    self?.refreshChrome()
                }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    self?.page.canGoForward = view.canGoForward
                    self?.refreshChrome()
                }
            },
        ]
    }

    private func urlChanged(_ url: String?) {
        let url = RemoteLoopback.unproxied(url ?? "")
        guard url != page.url else { return }
        page.url = url
        if !toolbar.address.editing { toolbar.address.text = Self.displayAddress(url) }
        reportState()
        refreshChrome()
        annotator.addressChanged()
    }

    private func titleChanged(_ title: String) {
        page.title = title
        if !page.url.isEmpty { profiles.history(for: profile).updateTitle(url: page.url, title: title) }
        reportTitle()
    }

    private func refreshChrome() {
        guard isViewLoaded else { return }
        toolbar.back.isEnabled = page.canGoBack
        toolbar.forward.isEnabled = page.canGoForward
        toolbar.reload.icon = page.loading ? .close : .refresh
        toolbar.reload.toolTip = page.loading ? "Stop" : "Reload"
        toolbar.reload.setAccessibilityLabel(page.loading ? "Stop" : "Reload")
        toolbar.annotate.isEnabled = annotator.isAvailable
        toolbar.annotateMenu.isEnabled = annotator.isAvailable
        toolbar.annotate.isActive = annotator.tool != nil
        annotator.refresh()
        toolbar.external.isEnabled = !isBlank && fileScope == nil
        toolbar.profile.name = profile.name
        toolbar.setProgress(page.progress, loading: page.loading)
        guard settings.enabled else { return }
        if let error = page.error {
            placeholder.kind = .error(url: error.url, message: error.message)
            placeholder.isHidden = false
        } else if isBlank && !page.loading {
            placeholder.kind = .start(engine: settings.searchEngine.name)
            placeholder.isHidden = false
        } else {
            placeholder.isHidden = true
        }
    }

    /// The annotator's tool changed: its button shows it.
    func annotatorChanged() { refreshChrome() }

    /// Whether the pane shows the start page.
    public var isBlank: Bool { BrowserAddress.isBlank(page.url) }

    /// The pane's title: the page title, else its host; `nil` on the start page.
    public var pageTitle: String? { BrowserAddress.displayTitle(page.title, url: page.url) }

    /// What the pane saves.
    public var state: BrowserPane { BrowserPane(url: page.url.isEmpty ? initialURL : page.url, profile: profile.id) }

    private func reportState() {
        host?.browserPane(self, didChange: state)
    }

    private func reportTitle() {
        host?.browserPane(self, didChangeTitle: pageTitle, favicon: favicon)
    }

    // MARK: Navigation

    /// Loads what was typed in the address bar: an address or a search.
    public func submit(_ input: String) {
        if let file = BrowserFileScope.file(typed: input) {
            suggestions.dismiss()
            openLocalFile(file)
            focusPage()
            return
        }
        guard let url = settings.resolve(input) else { return }
        suggestions.dismiss()
        load(url)
        focusPage()
    }

    /// Loads `url`, which should already be an address.
    public func load(_ url: String) {
        page.error = nil
        // The web never loads in a web view that may read files.
        if fileScope != nil { return replacePage(loading: url, scope: nil) }
        guard let webView else {
            memory.unloaded = false
            memory.savedPage = nil
            initialURL = url
            return
        }
        if waitingForRules != nil {
            waitingForRules = .some(url)
            return
        }
        guard let address = URL(string: url) else {
            page.error = LoadError(url: url, message: "The address is not valid.")
            refreshChrome()
            return
        }
        if address.isFileURL {
            page.url = url
            page.error = LoadError(url: url, message: "Type a file's address or choose Open File… to open it.")
            refreshChrome()
            return
        }
        if !BrowserAddress.engineLoads(url) {
            openExternally(address)
            return
        }
        if network.server != nil, let proxied = URL(string: RemoteLoopback.proxied(url)) {
            webView.load(URLRequest(url: proxied))
        } else {
            webView.load(URLRequest(url: address))
        }
        page.loading = true
        toolbar.address.text = Self.displayAddress(url)
        refreshChrome()
    }

    public func reload() {
        if let error = page.error {
            page.error = nil
            if let fileScope { replacePage(loading: error.url, scope: fileScope) } else { load(error.url) }
            return
        }
        webView?.reload()
    }

    public func stop() {
        webView?.stopLoading()
        page.loading = false
        refreshChrome()
    }

    public func goBack() {
        page.error = nil
        webView?.goBack()
        refreshChrome()
    }

    public func goForward() {
        page.error = nil
        webView?.goForward()
        refreshChrome()
    }

    public func zoomIn() { setZoom(BrowserAddress.zoomIn(zoom)) }
    public func zoomOut() { setZoom(BrowserAddress.zoomOut(zoom)) }
    public func resetZoom() { setZoom(1) }

    private func setZoom(_ value: Double) { chooseZoom(value) }

    /// Copies the page's address.
    public func copyAddress() {
        guard !isBlank else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(page.url, forType: .string)
        host?.showToast("Copied!", isError: false)
    }

    /// Focuses the address bar and selects its text (Cmd+L).
    public func focusAddress() {
        guard settings.enabled else { return }
        toolbar.address.focus()
    }

    /// Gives the keyboard to the page.
    public func focusPage() {
        guard let webView else { return }
        view.window?.makeFirstResponder(webView)
    }

    /// Browses with `profile` from now on: the page loads again in its data store.
    public func switchProfile(to profile: BrowserProfile) {
        guard profile.id != self.profile.id else { return }
        let url = page.url.isEmpty ? initialURL : page.url
        self.profile = profile
        tearDownWebView()
        page = PageState()
        memory.unloaded = false
        memory.savedPage = nil
        display.site = nil
        if settings.enabled, isViewLoaded { makeWebView(loading: url) }
        reportState()
    }

    /// Refreshes a renamed profile without replacing its page or data store.
    func updateProfileName(_ name: String) {
        profile.name = name
        refreshChrome()
    }

    // MARK: Web Inspector

    /// Shows or hides the Web Inspector (Cmd+Opt+I). WebKit has no public
    /// call for this, so the inspector object is reached through the
    /// `_inspector` property only when the running WebKit answers to it;
    /// otherwise the user is told to use Safari's Develop menu, which can
    /// inspect the page because it is `isInspectable`.
    public func toggleWebInspector() {
        guard let webView else { return }
        let inspectorSelector = NSSelectorFromString("_inspector")
        guard webView.responds(to: inspectorSelector),
              let inspector = webView.perform(inspectorSelector)?.takeUnretainedValue() as? NSObject
        else {
            host?.showToast("Open the Web Inspector from Safari's Develop menu", isError: false)
            return
        }
        let visible = inspector.responds(to: NSSelectorFromString("isVisible"))
            && (inspector.value(forKey: "isVisible") as? Bool ?? false)
        let action = NSSelectorFromString(visible ? "close" : "show")
        guard inspector.responds(to: action) else { return }
        inspector.perform(action)
    }

    /// Whether the Web Inspector is open on the page.
    var inspectorVisible: Bool {
        let selector = NSSelectorFromString("_inspector")
        guard let webView, webView.responds(to: selector),
              let inspector = webView.perform(selector)?.takeUnretainedValue() as? NSObject,
              inspector.responds(to: NSSelectorFromString("isVisible")) else { return false }
        return inspector.value(forKey: "isVisible") as? Bool ?? false
    }

    // MARK: Suggestions

    private func updateSuggestions(_ query: String) {
        let entries = profiles.history(for: profile).suggestions(for: query.trimmingCharacters(in: .whitespaces))
        suggestions.show(entries, under: toolbar.address, theme: host?.theme ?? .shared)
    }

    /// Moves the highlighted suggestion; past either end, none is.
    private func moveSuggestion(down: Bool) -> Bool {
        guard suggestions.isVisible, !suggestions.entries.isEmpty else { return false }
        let count = suggestions.entries.count
        switch (suggestions.selected, down) {
        case (nil, true): suggestions.selected = 0
        case (nil, false): suggestions.selected = count - 1
        case (let index?, true): suggestions.selected = index + 1 < count ? index + 1 : nil
        case (let index?, false): suggestions.selected = index > 0 ? index - 1 : nil
        }
        return true
    }

    // MARK: Find

    /// Shows the find bar (Cmd+F).
    public func showFind() {
        guard webView != nil else { return }
        findBar.isHidden = false
        findBar.focus()
    }

    public func closeFind() {
        findBar.isHidden = true
        findBar.notFound = false
        findQuery = ""
        focusPage()
    }

    private func find(_ query: String, backwards: Bool) {
        guard let webView, !query.isEmpty else {
            findBar.notFound = false
            return
        }
        findQuery = query
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.wraps = true
        configuration.caseSensitive = false
        webView.find(query, configuration: configuration) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, self.findQuery == query else { return }
                self.findBar.notFound = !result.matchFound
            }
        }
    }

    // MARK: Menus

    private func showExternalMenu() {
        guard !isBlank, let url = URL(string: page.url) else { return }
        let menu = NSMenu()
        menu.addItem(BrowserMenuItem("Open in Default Browser") { [weak self] in self?.openExternally(url) })
        let browsers = Self.installedBrowsers()
        if !browsers.isEmpty { menu.addItem(.separator()) }
        for app in browsers {
            menu.addItem(BrowserMenuItem(app.deletingPathExtension().lastPathComponent) { [weak self] in
                self?.openExternally(url, application: app)
            })
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: toolbar.external.bounds.height + 4), in: toolbar.external)
    }

    private func showProfileMenu() {
        let menu = NSMenu()
        for candidate in profiles.ordered {
            let item = BrowserMenuItem(candidate.name) { [weak self] in self?.switchProfile(to: candidate) }
            item.state = candidate.id == profile.id ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(BrowserMenuItem("Manage Profiles…") { [weak self] in self?.host?.manageBrowserProfiles() })
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: toolbar.profile.bounds.height + 4), in: toolbar.profile)
    }

    /// Apps that open web pages, by name, as the system lists them.
    static func installedBrowsers() -> [URL] {
        guard let sample = URL(string: "https://example.com") else { return [] }
        var seen = Set<String>()
        return NSWorkspace.shared.urlsForApplications(toOpen: sample)
            .filter { seen.insert($0.deletingPathExtension().lastPathComponent.lowercased()).inserted }
            .filter { $0.lastPathComponent != Bundle.main.bundleURL.lastPathComponent }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// What happens to an address the built-in browser can't load.
    enum ExternalOpen: Equatable {
        /// Web pages and mail: opened in their app.
        case open
        /// Another app's link: opened once the user agrees.
        case confirm
        /// Local files, file shares, scripts and Tab's own links, which a
        /// page could use to run or reveal things on this Mac: never opened.
        case blocked
    }

    nonisolated static let blockedSchemes: Set<String> = ["file", "smb", "afp", "nfs", "cifs", "ftp", "ftps", "vnc",
                                                          "javascript", "vbscript", "tab", "x-apple-helpbook"]

    nonisolated static func externalOpen(_ url: URL) -> ExternalOpen {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme.isEmpty || blockedSchemes.contains(scheme) || scheme.hasPrefix("tab-") { return .blocked }
        if ["http", "https", "mailto"].contains(scheme) { return .open }
        return .confirm
    }

    func openExternally(_ url: URL, application: URL? = nil) {
        switch Self.externalOpen(url) {
        case .blocked:
            host?.showToast("Tab doesn't open \(url.scheme ?? "these") links from the browser", isError: true)
            return
        case .confirm:
            Task { [weak self] in
                guard let self, await confirmExternalOpen(url) else { return }
                self.launch(url, application: application)
            }
            return
        case .open:
            var target = url
            if case .remote(let server, _) = network, RemoteLoopback.isLoopback(url) {
                guard let forwarded = host?.externalLoopbackURL(for: url, on: server) else { return }
                target = forwarded
            }
            launch(target, application: application)
        }
    }

    /// Asks before another app opens a page's link, naming the link and the app.
    private func confirmExternalOpen(_ url: URL) async -> Bool {
        guard let target = NSWorkspace.shared.urlForApplication(toOpen: url) else {
            host?.showToast("No app opens \(url.scheme ?? "this") links", isError: true)
            return false
        }
        let appName = FileManager.default.displayName(atPath: target.path)
        let alert = NSAlert()
        alert.messageText = "Open this link in \(appName)?"
        alert.informativeText = String(url.absoluteString.prefix(2000))
        alert.window.appearance = host?.theme.nsAppearance
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        return await present(alert) == .alertFirstButtonReturn
    }

    private func launch(_ url: URL, application: URL?) {
        guard let application else {
            if !NSWorkspace.shared.open(url) { host?.showToast("Could not open link: \(url.absoluteString)", isError: true) }
            return
        }
        NSWorkspace.shared.open([url], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            guard let error else { return }
            DispatchQueue.main.async {
                self?.host?.showToast("Could not open link: \(error.localizedDescription)", isError: true)
            }
        }
    }

    // MARK: Element picker

    /// Starts or cancels choosing an element whose HTML and text are copied.
    public func toggleElementPicker() {
        guard let webView else { return }
        if selectingElement {
            cancelElementPicker()
            return
        }
        guard !isBlank, page.error == nil else { return }
        pickerGeneration += 1
        let generation = pickerGeneration
        selectingElement = true
        refreshChrome()
        let script = BrowserScripts.elementPicker(accent: Self.hex(host?.theme.accent ?? .controlAccentColor))
        Task { [weak self] in
            // The page's own scripts can't see or tamper with the picker in its own world.
            let result = try? await BrowserPage.run(script, in: webView, timeout: 3600, world: Self.pickerWorld)
            guard let self, pickerGeneration == generation else { return }
            selectingElement = false
            refreshChrome()
            guard let result, result != .null, let text = BrowserScripts.elementClipboardText(result) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            host?.showToast("Copied!", isError: false)
        }
    }

    func cancelElementPicker() {
        guard selectingElement, let webView else { return }
        selectingElement = false
        pickerGeneration += 1
        refreshChrome()
        Task { _ = try? await BrowserPage.run(BrowserScripts.cancelElementPicker, in: webView, timeout: 5, world: Self.pickerWorld) }
    }

    /// The world the element picker runs in, apart from the page's scripts.
    static var pickerWorld: WKContentWorld { .defaultClient }

    static func hex(_ color: NSColor) -> String {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        func byte(_ value: CGFloat) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", byte(rgb.redComponent), byte(rgb.greenComponent), byte(rgb.blueComponent))
    }

    // MARK: Keys

    /// Routes catalog actions from the shell, including remapped shortcuts
    /// and menu or palette actions, to this browser pane.
    public func perform(_ action: ShortcutId) -> Bool {
        guard settings.enabled else { return false }
        switch action {
        case .browserFocusAddress: focusAddress()
        case .browserReload: reload()
        case .browserBack: goBack()
        case .browserForward: goForward()
        case .find: showFind()
        case .findNext: find(findBar.field.stringValue, backwards: false)
        case .findPrevious: find(findBar.field.stringValue, backwards: true)
        case .browserZoomIn, .increaseFontSize: zoomIn()
        case .browserZoomOut, .decreaseFontSize: zoomOut()
        case .browserZoomReset: resetZoom()
        case .browserCopyUrl: copyAddress()
        case .browserInspect: toggleWebInspector()
        case .browserAnnotate: return annotator.toggle()
        case .browserHardReload: hardReload()
        default: return false
        }
        return true
    }

    /// Browser shortcuts while the pane has the keyboard.
    func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        guard settings.enabled else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        guard let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        switch (flags, key) {
        case ([.command], "l"): focusAddress()
        case ([.command], "r"): reload()
        case ([.command, .shift], "r"): hardReload()
        case ([.command], "["): goBack()
        case ([.command], "]"): goForward()
        case ([.command], "f"): showFind()
        case ([.command], "="), ([.command, .shift], "="), ([.command, .shift], "+"), ([.command], "+"): zoomIn()
        case ([.command], "-"): zoomOut()
        case ([.command], "0"): resetZoom()
        case ([.command, .shift], "c"): copyAddress()
        case ([.command, .option], "i"): toggleWebInspector()
        case ([.command], "g"): find(findBar.field.stringValue, backwards: false)
        case ([.command, .shift], "g"): find(findBar.field.stringValue, backwards: true)
        default: return false
        }
        return true
    }

    func pageEscape() {
        if annotator.exit() { return }
        if !findBar.isHidden { closeFind() }
    }

    static func displayAddress(_ url: String) -> String {
        BrowserAddress.isBlank(url) ? "" : url
    }

    // MARK: Favicon

    /// A session for the pane's icons, routed the way its pages are; `nil`
    /// in a remote tab whose server's proxy isn't running, since going
    /// direct would leave the server's network.
    private func faviconSession() -> URLSession? {
        if let server = network.server {
            guard let proxy = profiles.proxy?(server) else { return nil }
            return BrowserFavicons.session(remote: true, proxy: proxy, base: .ephemeral)
        }
        return BrowserFavicons.session(remote: false, proxy: nil,
                                       base: profiles.localSessionConfiguration?() ?? .ephemeral)
    }

    private func loadFavicon() {
        guard let webView else { return }
        let script = """
        const link = document.querySelector('link[rel~="icon"], link[rel="shortcut icon"], link[rel="apple-touch-icon"]');
        return link ? link.href : new URL('/favicon.ico', location.href).href;
        """
        let pageURL = page.url
        let remote = network.server != nil
        let scope = (profile: profile.id, server: network.server.map { "\($0)" })
        Task { [weak self] in
            guard let value = try? await BrowserPage.run(script, in: webView, timeout: 5, world: .defaultClient),
                  let href = value.string, let url = URL(string: href), BrowserFavicons.allows(url, remote: remote),
                  self?.webView === webView, self?.page.url == pageURL
            else { return }
            let key = BrowserFavicons.key(profile: scope.profile, server: scope.server, href: href)
            if let cached = BrowserFavicons.shared.image(for: key) {
                self?.setFavicon(cached)
                return
            }
            guard let session = self?.faviconSession() else { return }
            defer { session.finishTasksAndInvalidate() }
            guard let data = await BrowserFavicons.fetch(url, session: session, remote: remote),
                  let image = NSImage(data: data), image.isValid else { return }
            image.size = NSSize(width: 16, height: 16)
            BrowserFavicons.shared.store(image, for: key)
            guard let self, self.webView === webView, self.page.url == pageURL else { return }
            self.setFavicon(image)
            self.host?.browserPane(self, didLoadFavicon: image, for: pageURL)
        }
    }

    private func setFavicon(_ image: NSImage?) {
        favicon = image
        toolbar.address.favicon = image
        reportTitle()
    }

    // MARK: Automation

    /// Runs `body` as an async function in the page and returns what it
    /// returned, as JSON. A page that hasn't answered within `timeout` fails.
    public func run(_ body: String, timeout: TimeInterval = BrowserCommand.maxWait) async throws -> JSONValue {
        guard let webView = ensureWebView() else { throw BrowserScripts.Failure("the built-in browser is disabled") }
        return try await BrowserPage.run(body, in: webView, timeout: timeout)
    }

    /// The page, created hidden when the pane's view was never loaded.
    func ensureWebView() -> WKWebView? {
        _ = view
        if webView == nil, settings.enabled { makeWebView(loading: initialURL) }
        return webView
    }

    /// A PNG picture of the page.
    public func screenshot() async throws -> Data {
        guard let webView = ensureWebView() else { throw BrowserScripts.Failure("the built-in browser is disabled") }
        if webView.window == nil, webView.bounds.isEmpty {
            webView.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        }
        if webView.window?.isVisible == true {
            if let image = try? await webView.takeSnapshot(configuration: nil),
               let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
               let png = bitmap.representation(using: .png, properties: [:]) { return png }
        }
        let configuration = WKPDFConfiguration()
        configuration.rect = webView.bounds
        let data = try await BrowserPage.pdf(in: webView, configuration: configuration)
        guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider),
              let page = document.page(at: 1),
              let context = CGContext(data: nil, width: max(Int(webView.bounds.width), 1),
                                      height: max(Int(webView.bounds.height), 1), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw BrowserScripts.Failure("the screenshot could not be encoded") }
        let rect = CGRect(x: 0, y: 0, width: context.width, height: context.height)
        context.setFillColor(CGColor.white)
        context.fill(rect)
        context.concatenate(page.getDrawingTransform(.mediaBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        guard let image = context.makeImage(),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw BrowserScripts.Failure("the screenshot could not be encoded") }
        return png
    }

    /// The cookies of the pane's profile.
    public var cookieStore: WKHTTPCookieStore { profiles.dataStore(for: profile, server: network.server).httpCookieStore }
}

// MARK: - Delegates

extension BrowserPaneController: WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                        preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        guard let url = navigationAction.request.url else { return (.cancel, preferences) }
        if navigationAction.targetFrame?.isMainFrame == true {
            memory.submitting = navigationAction.request.httpMethod?.uppercased() == "POST"
        }
        if let fileScope {
            if navigationAction.shouldPerformDownload, !url.isFileURL { return (.download, preferences) }
            return (decideFromLocalFile(navigationAction, scope: fileScope) ? .allow : .cancel, preferences)
        }
        if !BrowserAddress.engineLoads(url.absoluteString) {
            let byUser = navigationAction.navigationType == .linkActivated || navigationAction.navigationType == .formSubmitted
            if byUser { openExternally(url) }
            return (.cancel, preferences)
        }
        if network.server != nil {
            let mainFrame = navigationAction.targetFrame?.isMainFrame == true
            let subframe = navigationAction.targetFrame?.isMainFrame == false
            if mainFrame, RemoteLoopback.isLoopback(url) {
                // A loopback address would bypass the server's proxy; load its reserved name instead.
                let proxied = RemoteLoopback.proxied(url.absoluteString)
                if proxied != url.absoluteString {
                    load(url.absoluteString)
                } else {
                    page.error = LoadError(url: url.absoluteString,
                                           message: "This address names this Mac. Use localhost to reach the server's.")
                    refreshChrome()
                }
                return (.cancel, preferences)
            }
            if subframe, RemoteLoopbackRules.blocksFrameNavigation(to: url, top: webView.url) {
                return (.cancel, preferences)
            }
        }
        if navigationAction.shouldPerformDownload { return (.download, preferences) }
        if navigationAction.modifierFlags.contains(.command), navigationAction.navigationType == .linkActivated {
            openPopup(url.absoluteString)
            return (.cancel, preferences)
        }
        return (.allow, preferences)
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        // Downloads ask first in `decideDestinationUsing`, unless an agent drives the pane.
        navigationResponse.canShowMIMEType ? .allow : .download
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation?) {
        if selectingElement { cancelElementPicker() }
        agent.navigationStarted()
        page.loads += 1
        page.loading = true
        page.error = nil
        page.title = ""
        let url = webView.url.map { RemoteLoopback.unproxied($0.absoluteString) } ?? page.url
        setFavicon(host?.rememberedFavicon(for: url))
        refreshChrome()
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation?) {
        memory.edited = false
        memory.submitted = memory.submitting
        showSite(of: webView.url.map { RemoteLoopback.unproxied($0.absoluteString) } ?? "")
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        fitPageWidth()
        page.loading = false
        page.progress = 1
        let url = webView.url.map { RemoteLoopback.unproxied($0.absoluteString) } ?? page.url
        profiles.history(for: profile).recordVisit(url: url, title: webView.title)
        refreshChrome()
        annotator.pageLoaded()
        loadFavicon()
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: any Error) {
        failed(error, url: ((error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: any Error) {
        failed(error, url: nil)
    }

    private func failed(_ error: any Error, url: String?) {
        page.loading = false
        let error = error as NSError
        let interrupted = error.domain == "WebKitErrorDomain" && error.code == 102
        guard !(error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled), !interrupted else {
            refreshChrome()
            return
        }
        page.error = LoadError(url: url.map(RemoteLoopback.unproxied) ?? page.url, message: failureMessage(error))
        refreshChrome()
    }

    /// A remote tab names its server, which loaded the page, and says when it is offline.
    private func failureMessage(_ error: NSError) -> String {
        guard case .remote(let server, let name) = network else { return error.localizedDescription }
        guard host?.browserServerConnected(server) ?? false else {
            return "Reconnect to \(name) to load pages from its network."
        }
        switch error.code {
        case NSURLErrorCannotConnectToHost:
            return "Nothing on \(name) accepted the connection. Check that the server is running there."
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return "\(name) couldn't find that address."
        case NSURLErrorTimedOut:
            return "\(name) took too long to connect."
        default:
            return "\(error.localizedDescription) (loaded through \(name))"
        }
    }

    public func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        track(download, url: navigationAction.request.url)
    }

    public func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        track(download, url: navigationResponse.response.url)
    }

    private func track(_ download: WKDownload, url: URL?) {
        download.delegate = self
        agent.downloadIds[ObjectIdentifier(download)] = agent.downloadStarted(url: url.map { RemoteLoopback.unproxied($0.absoluteString) } ?? "")
    }

    public func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let id = agent.downloadIds[ObjectIdentifier(download)]
        guard let destination = Self.downloadDestination(for: suggestedFilename, in: downloadFolder) else {
            if let id { agent.download(id, state: "failed", error: "the file name is not allowed") }
            return nil
        }
        // A page can start a download on its own; only an agent's go without asking.
        if !agent.driven {
            let source = RemoteLoopback.unproxied(response.url?.absoluteString ?? "")
            guard await confirmDownload(destination.lastPathComponent, from: source) else {
                if let id { agent.download(id, state: "cancelled") }
                return nil
            }
        }
        if let id { agent.download(id, path: destination.path) }
        downloads.start(download, file: destination)
        return destination
    }

    /// Asks before saving a file a page sent; with no window to ask on, it isn't saved.
    private func confirmDownload(_ name: String, from source: String) async -> Bool {
        let alert = NSAlert()
        alert.messageText = "Download “\(name)”?"
        let origin = URL(string: source)?.host ?? source
        alert.informativeText = origin.isEmpty ? "It will be saved in Downloads." : "From \(origin). It will be saved in Downloads."
        alert.window.appearance = host?.theme.nsAppearance
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Cancel")
        return await present(alert) == .alertFirstButtonReturn
    }

    public func downloadDidFinish(_ download: WKDownload) {
        let name = download.progress.fileURL?.lastPathComponent ?? "file"
        if let id = agent.downloadIds.removeValue(forKey: ObjectIdentifier(download)) { agent.download(id, state: "done") }
        if let file = download.progress.fileURL { Self.quarantine(file, from: download.originalRequest?.url?.absoluteString) }
        downloads.finish(download, state: .done)
        // The shelf says so while the pane is in view.
        if !isInView { host?.showToast("Downloaded \(name)", isError: false) }
    }

    public func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        let cancelled = (error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled
        if let id = agent.downloadIds.removeValue(forKey: ObjectIdentifier(download)), !cancelled {
            agent.download(id, state: "failed", error: error.localizedDescription)
        }
        downloads.finish(download, state: cancelled ? .cancelled : .failed(error.localizedDescription))
        guard !cancelled else { return }
        host?.showToast("Download failed: \(error.localizedDescription)", isError: true)
    }

    /// The longest file name kept, in UTF-8 bytes (APFS allows 255).
    nonisolated static let maximumFileNameBytes = 200

    /// `suggested` as a safe file name: no path separators, control
    /// characters or Unicode direction overrides that could disguise its
    /// extension, at most `maximumFileNameBytes` long with its extension kept.
    nonisolated static func sanitizedFileName(_ suggested: String) -> String {
        let hidden: Set<UInt32> = [0x200E, 0x200F, 0x061C, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
                                   0x2066, 0x2067, 0x2068, 0x2069, 0xFEFF]
        var scalars = String.UnicodeScalarView()
        for scalar in suggested.unicodeScalars {
            if hidden.contains(scalar.value) { continue }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: continue
            default: break
            }
            scalars.append(scalar == "/" || scalar == ":" || scalar == "\\" ? "-" : scalar)
        }
        let clean = String(scalars).trimmingCharacters(in: .whitespaces)
        var name = clean.isEmpty || clean.hasPrefix(".") ? "download\(clean)" : clean
        guard name.utf8.count > maximumFileNameBytes else { return name }
        var ext = (name as NSString).pathExtension
        if ext.utf8.count > 16 { ext = "" }
        var base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        let budget = maximumFileNameBytes - (ext.isEmpty ? 0 : ext.utf8.count + 1)
        while base.utf8.count > budget { base.removeLast() }
        name = ext.isEmpty ? base : base + "." + ext
        return name
    }

    /// A free name for `suggested` in ~/Downloads: `name 2.ext` and so on;
    /// `nil` when the name would leave the folder.
    nonisolated static func downloadDestination(for suggested: String, in folder: URL? = nil) -> URL? {
        let downloads = (folder ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")).standardizedFileURL
        let name = sanitizedFileName(suggested)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = downloads.appendingPathComponent(name)
        var number = 2
        // lstat, so a dangling link with the name counts as taken.
        func taken(_ url: URL) -> Bool {
            var info = stat()
            return lstat(url.path, &info) == 0
        }
        while taken(candidate) {
            guard number < 10_000 else { return nil }
            candidate = downloads.appendingPathComponent(ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)")
            number += 1
        }
        let resolved = candidate.standardizedFileURL
        guard resolved.deletingLastPathComponent().path == downloads.path,
              ![".", ".."].contains(resolved.lastPathComponent) else { return nil }
        return resolved
    }

    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let url = navigationAction.request.url?.absoluteString
        openPopup(url.flatMap { BrowserAddress.engineLoads($0) ? $0 : nil })
        return nil
    }

    /// Opens a page this one opened in a new pane beside it. An agent driving
    /// this pane drives the new one too, and its next action hears of it.
    private func openPopup(_ url: String?) {
        let opened = url.flatMap { host?.openBrowserPane(url: RemoteLoopback.unproxied($0), profile: profile.id, from: self) }
        guard agent.driven else { return }
        agent.pageOpened(opened)
        if let opened { host?.browserPane(tabId: opened)?.beginAgentControl() }
    }

    public func webViewDidClose(_ webView: WKWebView) {
        host?.browserPaneRequestsClose(self)
    }

    public func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                        initiatedByFrame frame: WKFrameInfo) async {
        _ = await runDialog(.alert, message: message, defaultText: nil, frame: frame)
    }

    public func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                        initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await runDialog(.confirm, message: message, defaultText: nil, frame: frame).accepted
    }

    public func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                        defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        let answer = await runDialog(.prompt, message: prompt, defaultText: defaultText, frame: frame)
        return answer.accepted ? answer.text ?? "" : nil
    }

    /// Shows a page's dialog on the pane's sheet, or the app window's while
    /// the pane is hidden; with no window it is dismissed. While an agent
    /// drives the pane, `tab browser dialog` can answer it too, and with no
    /// window to show it on it waits for that answer.
    private func runDialog(_ kind: PendingDialog.Kind, message: String, defaultText: String?,
                           frame: WKFrameInfo) async -> (accepted: Bool, text: String?) {
        let alert = dialog(message, frame: frame)
        var field: NSTextField?
        if kind == .prompt {
            let input = NSTextField(string: defaultText ?? "")
            input.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
            alert.accessoryView = input
            alert.window.initialFirstResponder = input
            field = input
        }
        alert.addButton(withTitle: "OK")
        if kind != .alert { alert.addButton(withTitle: "Cancel") }
        guard agent.driven else {
            let response = await present(alert)
            return (response == .alertFirstButtonReturn, field?.stringValue)
        }
        let origin = frame.securityOrigin.host
        return await withCheckedContinuation { continuation in
            let pending = PendingDialog(kind: kind, message: message, defaultText: defaultText, origin: origin) { accepted, text in
                continuation.resume(returning: (accepted, text))
            }
            pending.field = field
            agent.open(pending)
            if let window = view.window {
                pending.alert = alert
                alert.beginSheetModal(for: window) { [weak self] response in
                    MainActor.assumeIsolated {
                        let accepted = response == .alertFirstButtonReturn
                        self?.agent.closed(pending)
                        pending.resolve(accept: accepted, text: accepted ? field?.stringValue : nil)
                    }
                }
            }
        }
    }

    public func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                        initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        // An agent's upload answers it; with no window to ask on, nobody does.
        let window = view.window ?? (agent.driven ? nil : Self.sheetWindow)
        if let files = agent.fileChooserOpened(canAsk: window != nil) {
            return parameters.allowsMultipleSelection ? files : Array(files.prefix(1))
        }
        guard let window else { return nil }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
    }

    /// The window a hidden pane asks the user on, instead of a modal panel
    /// that would stop the app.
    private static var sheetWindow: NSWindow? {
        (NSApp.mainWindow ?? NSApp.keyWindow).flatMap { $0.attachedSheet == nil && $0.isVisible ? $0 : nil }
    }

    private func dialog(_ message: String, frame: WKFrameInfo) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = frame.securityOrigin.host.isEmpty ? "This page says" : "\(frame.securityOrigin.host) says"
        alert.informativeText = message
        alert.window.appearance = host?.theme.nsAppearance
        return alert
    }

    private func present(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        guard let window = view.window ?? Self.sheetWindow else { return .alertSecondButtonReturn }
        showingAlert = true
        defer { showingAlert = false }
        return await alert.beginSheetModal(for: window)
    }
}

/// Runs scripts in a page and reads back their results as JSON.
@MainActor
enum BrowserPage {
    static func run(_ body: String, in webView: WKWebView, timeout: TimeInterval, world: WKContentWorld? = nil,
                    frame: WKFrameInfo? = nil, arguments: [String: Any] = [:]) async throws -> JSONValue {
        let wrapped = BrowserScripts.jsonWrapped(body)
        let text: String = try await withCheckedThrowingContinuation { continuation in
            var finished = false
            webView.callAsyncJavaScript(wrapped, arguments: arguments, in: frame, in: world ?? .page) { result in
                MainActor.assumeIsolated {
                    guard !finished else { return }
                    finished = true
                    switch result {
                    case .success(let value):
                        if let text = value as? String {
                            continuation.resume(returning: text)
                        } else {
                            continuation.resume(throwing: BrowserScripts.Failure("script error: the script's result could not be read as JSON"))
                        }
                    case .failure(let error): continuation.resume(throwing: BrowserScripts.Failure(Self.message(error)))
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                MainActor.assumeIsolated {
                    guard !finished else { return }
                    finished = true
                    continuation.resume(throwing: BrowserScripts.Failure("the page did not answer in time"))
                }
            }
        }
        do {
            return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        } catch {
            throw BrowserScripts.Failure("the page's answer is not JSON")
        }
    }

    static func pdf(in webView: WKWebView, configuration: WKPDFConfiguration) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            var finished = false
            webView.createPDF(configuration: configuration) { result in
                guard !finished else { return }
                finished = true
                continuation.resume(with: result)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                MainActor.assumeIsolated {
                    guard !finished else { return }
                    finished = true
                    continuation.resume(throwing: BrowserScripts.Failure("webkit backend: snapshot timed out"))
                }
            }
        }
    }

    static func message(_ error: any Error) -> String {
        "script error: " + error.localizedDescription
    }
}

/// The pane's root view: it routes the browser's shortcuts while the pane
/// has the keyboard.
final class BrowserPaneView: ThemedView {
    weak var controller: BrowserPaneController?

    override func draw(_ dirtyRect: NSRect) {
        theme.card.setFill()
        bounds.fill()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let responder = window?.firstResponder as? NSView, responder.isDescendant(of: self),
              let controller
        else { return super.performKeyEquivalent(with: event) }
        return controller.handleKeyEquivalent(event) || super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        controller?.pageEscape()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        controller?.visibilityChanged()
    }

    override func viewDidHide() {
        super.viewDidHide()
        controller?.visibilityChanged()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        controller?.visibilityChanged()
    }
}

/// The page view, which adds Web Inspector to the page's context menu and
/// hands Escape to the pane.
final class BrowserWebView: WKWebView {
    weak var controller: BrowserPaneController?

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        menu.addItem(.separator())
        menu.addItem(BrowserMenuItem("Web Inspector") { [weak self] in self?.controller?.toggleWebInspector() })
    }

    override func keyDown(with event: NSEvent) {
        if controller?.annotator.handleKey(event) == true { return }
        if event.keyCode == 53, controller?.selectingElement == true || controller?.findVisible == true {
            controller?.pageEscape()
            return
        }
        super.keyDown(with: event)
    }
}

extension BrowserPaneController {
    var findVisible: Bool { isViewLoaded && !findBar.isHidden }
}

/// A menu item that runs a closure.
final class BrowserMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func run() { handler() }
}
