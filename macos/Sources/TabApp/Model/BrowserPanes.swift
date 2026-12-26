import AppKit
import TabClient
import TabCore

/// A browser pane in a pane card.
@MainActor
final class BrowserPaneContent: PaneContentController {
    let pane: PaneId
    let controller: BrowserPaneController
    var titleDidChange: (() -> Void)?

    init(pane: PaneId, state: BrowserPane, model: AppModel) {
        self.pane = pane
        controller = model.browserProfiles.panes.pane(pane.description)
            ?? BrowserPaneController(tabId: pane.description, state: state, host: model)
    }

    var view: NSView { controller.view }
    var title: String { controller.pageTitle ?? "New Browser" }
    var icon: NSImage? { controller.favicon }

    func focusContent() {
        if controller.isBlank {
            controller.focusAddress()
        } else {
            controller.focusPage()
        }
    }

    func willClose() async -> Bool {
        let count = controller.annotator.store.notes.count
        guard count > 0, let model = controller.host as? AppModel, let presenter = model.presenter else { return true }
        return await presenter.confirm(
            title: count == 1 ? "Close this browser and discard its note?" : "Close this browser and discard its \(count) notes?",
            message: "Notes you left on its page haven’t been sent to an agent.", confirm: "Discard and Close", destructive: true)
    }
    func didShow() {}
    func didHide() {}

    func dispose() {
        controller.host?.browserProfiles.panes.unregister(controller.tabId)
    }

    var headerActions: [PaneAction] { [] }
}

extension AppModel: BrowserHost {
    public var browserSettings: BrowserSettings { settings.browser }

    public func browserNetwork(forTab tabId: String) -> BrowserNetwork {
        guard let pane = PaneId(tabId), let server = state.paneServer(pane), !server.isLocal else { return .local }
        return .remote(server: server, name: serverName(server) ?? "the server")
    }

    public func browserServerConnected(_ server: ServerId) -> Bool {
        connections[server]?.state.isReady ?? false
    }

    /// The side connection to `server`, while connected.
    func sideAPI(_ server: ServerId) -> ServerAPI? {
        connections[server]?.side
    }

    /// The proxy for `server`'s pages, started on first use. Its tunnels go
    /// through the side connection, so pages never wait behind terminals.
    func browserProxy(_ server: ServerId) -> ServerProxy? {
        if let proxy = browserProxies[server] { return proxy }
        do {
            let proxy = try ServerProxy(name: server.description) { [weak self] in
                await self?.sideAPI(server)
            }
            browserProxies[server] = proxy
            return proxy
        } catch {
            report(error)
            return nil
        }
    }

    @discardableResult
    public func openBrowserPane(url: String, profile: String, from source: BrowserPaneController) -> String? {
        guard let pane = PaneId(source.tabId), let repository = state.paneRepository(pane) else {
            openBrowser(url: url, profile: profile.isEmpty ? BrowserProfiles.defaultName : profile)
            return nil
        }
        guard state.repository(repository) != nil else { return nil }
        let browser: BrowserPane
        do {
            browser = try newBrowserState(url: url, profile: profile)
        } catch {
            report(error)
            return nil
        }
        // A window an agent's action opens doesn't take the user's focus.
        let focus = source.agent.acting == 0
        var opened: PaneId?
        edit { opened = try $0.splitBrowser(pane, browser, focus: focus) }
        if focus { focusActiveContent() }
        return opened?.description
    }

    public func browserTabs(near session: SessionId) -> [String] {
        guard let caller = state.paneShowing(session),
              let tab = state.repositories.lazy.flatMap(\.tabs).first(where: { $0.layout.contains(caller) }) else { return [] }
        var browsers = tab.layout.leaves.filter { state.browser($0) != nil }
        if let shown = state.shownPane(tab), let index = browsers.firstIndex(of: shown) {
            browsers.insert(browsers.remove(at: index), at: 0)
        }
        return browsers.map(\.description)
    }

    public func browserPane(_ pane: BrowserPaneController, didChange saved: BrowserPane) {
        guard let id = PaneId(pane.tabId), let current = state.browser(id), current != saved else { return }
        edit { state in
            try state.setBrowserURL(id, saved.url)
            try state.setBrowserProfile(id, saved.profile)
        }
    }

    public func browserPane(_ pane: BrowserPaneController, didChangeTitle title: String?, favicon: NSImage?) {
        guard let id = PaneId(pane.tabId) else { return }
        panes.controller(for: id)?.titleDidChange?()
        let title = title ?? "New Browser"
        if state.pane(id)?.title != title { edit { try $0.setPaneTitle(id, title) } }
        // The sidebar shows the page's favicon, which can arrive after its title.
        notify(.activity)
    }

    public func rememberedFavicon(for url: String) -> NSImage? {
        sidebarMemory.favicon(for: url)
    }

    public func browserPane(_ pane: BrowserPaneController, didLoadFavicon favicon: NSImage, for url: String) {
        guard let png = SidebarMemory.thumbnail(favicon, pixels: SidebarMemory.faviconPixels) else { return }
        sidebarMemory.setFavicon(png, for: url)
    }

    public func browserPaneRequestsClose(_ pane: BrowserPaneController) {
        guard let id = PaneId(pane.tabId) else { return }
        remove(id, remembered: false)
    }

    public func showToast(_ message: String, isError: Bool) {
        presenter?.showToast(message, error: isError)
    }

    public func manageBrowserProfiles() {
        showSettingsAction?(.browser)
    }

    public func openBrowserPane(url: String?, profile: String?, repository: String?, beside: SessionId?, newTab: Bool,
                                edge: Direction?, anchor named: String?) throws -> BrowserPaneController {
        try openBrowserPane(url: url, profile: profile, repository: repository, beside: beside, newTab: newTab,
                            edge: edge, anchor: named, share: nil, dock: false)
    }

    public func openBrowserPane(url: String?, profile: String?, repository: String?, beside: SessionId?, newTab: Bool,
                                edge: Direction?, anchor named: String?, share: Int?, dock: Bool) throws -> BrowserPaneController {
        let browser = try newBrowserState(url: url, profile: profile)
        let target = newTab ? state.home.id : try repository.map { try browserRepository(repository: $0, worktree: nil) } ?? state.home.id
        let select = repository == nil
        let caller = beside.flatMap(state.paneShowing)
        let anchor: PaneId?
        if newTab {
            anchor = nil
        } else if let named {
            anchor = try paneSelector(caller: caller).resolve(named)
        } else {
            anchor = caller.flatMap { pane in repository == nil || state.paneRepository(pane) == target ? pane : nil }
        }
        var opened: PaneId?
        let composedPlan: PaneComposition.Plan? = anchor.flatMap { anchor in
            tab(holding: anchor).flatMap {
                PaneComposition.plan(
                    for: .browser,
                    in: $0,
                    caller: caller,
                    explicitEdge: edge,
                    explicitAnchor: named != nil ? anchor : nil,
                    explicitSharePercent: share,
                    dock: dock,
                    viewport: paneViewport
                )
            }
        }
        guard edit({ state in
            if let anchor {
                let pane = Pane(content: .browser(browser))
                let plan = composedPlan ?? PaneComposition.Plan(anchor: anchor, edge: edge ?? .right)
                try state.insertComposedPane(pane, plan: plan, focus: select)
                opened = pane.id
            } else {
                opened = try state.openBrowser(target, browser, select: select).1
            }
        }), let opened, let controller = (controller(for: opened) as? BrowserPaneContent)?.controller else {
            throw ModelError("Could not open a browser pane")
        }
        if select { focusActiveContent() }
        return controller
    }

    public func browserTabs(repository: String?, worktree: String?) throws -> [BrowserTab] {
        let scope: [Repository]
        if repository == nil && worktree == nil {
            scope = state.repositories
        } else {
            let id = try browserRepository(repository: repository, worktree: worktree)
            scope = state.repositories.filter { $0.id == id }
        }
        return scope.flatMap { repository in
            repository.tabs.flatMap { tab in
                tab.panes.compactMap { pane -> BrowserTab? in
                    guard case .browser(let browser) = pane.content else { return nil }
                    let live = browserProfiles.panes.pane(pane.id.description)
                    return BrowserTab(tabId: pane.id.description, state: live?.state ?? browser,
                                      active: shownPane(of: repository.id) == pane.id)
                }
            }
        }
    }

    public func browserPane(tabId: String) -> BrowserPaneController? {
        if let live = browserProfiles.panes.pane(tabId) { return live }
        guard let pane = state.browserPane(named: tabId) else { return nil }
        let controller = (controller(for: pane) as? BrowserPaneContent)?.controller
        _ = controller?.view
        return controller
    }

    public func closeBrowserPane(tabId: String) -> Bool {
        guard let pane = state.browserPane(named: tabId) else { return false }
        remove(pane)
        return true
    }

    /// Resolves creation settings before the pane is saved or shown.
    func newBrowserState(url: String?, profile: String?) throws -> BrowserPane {
        guard settings.browser.enabled else { throw ModelError("the built-in browser is disabled") }
        // Files open only when the user names one in the pane itself.
        if url?.lowercased().hasPrefix("file:") == true { throw ModelError("open local files from the browser's address bar") }
        let chosen = try browserProfiles.profiles.first { $0.id == profile } ?? browserProfiles.resolve(profile)
        return BrowserPane(url: url ?? settings.browser.homeURL, profile: chosen.id)
    }

    /// The pane a repository shows in its selected tab, even in the background.
    func shownPane(of repository: RepositoryId) -> PaneId? {
        if repository == currentRepository.id { return activePane }
        guard let selected = state.window.selectedTab[repository],
              let tab = state.repository(repository)?.tabs.first(where: { $0.id == selected }) else { return nil }
        return state.shownPane(tab) ?? tab.layout.leaves.first
    }

    /// Resolves IDs, names and canonical paths, preferring the current family
    /// before searching all worktrees.
    func browserRepository(repository: String?, worktree: String?) throws -> RepositoryId {
        let root = try repository.map { name in
            try uniqueBrowserRepository(state.repositories.filter { Self.browserNames($0, name) },
                                        missing: "no repository named '\(name)'",
                                        ambiguous: "repository '\(name)' is ambiguous; pass its ID")
        }
        guard let name = worktree else { return root ?? currentRepository.id }
        let family = root ?? currentRepository.parentId ?? currentRepository.id
        let nearby = state.repositories.filter {
            ($0.id == family || $0.parentId == family) && Self.browserNamesWorktree($0, name)
        }
        if nearby.count == 1 || root != nil {
            return try uniqueBrowserRepository(nearby, missing: "no worktree named '\(name)'",
                                               ambiguous: "worktree '\(name)' is ambiguous; pass its ID")
        }
        return try uniqueBrowserRepository(state.repositories.filter {
            $0.parentId != nil && Self.browserNamesWorktree($0, name)
        }, missing: "no worktree named '\(name)'",
           ambiguous: "worktree '\(name)' is ambiguous across repositories; pass --repo to disambiguate")
    }

    private func uniqueBrowserRepository(_ candidates: [Repository], missing: String, ambiguous: String) throws -> RepositoryId {
        guard let first = candidates.first else { throw ModelError(missing) }
        guard candidates.count == 1 else { throw ModelError(ambiguous) }
        return first.id
    }

    private static func browserNames(_ repository: Repository, _ text: String) -> Bool {
        if repository.id.description == text || repository.name == text { return true }
        guard text.hasPrefix("/") else { return false }
        if repository.directory.rawValue == text { return true }
        guard FileManager.default.fileExists(atPath: text) else { return false }
        return URL(fileURLWithPath: text).resolvingSymlinksInPath().path == repository.directory.rawValue
    }

    private static func browserNamesWorktree(_ repository: Repository, _ text: String) -> Bool {
        browserNames(repository, text) || URL(fileURLWithPath: repository.directory.rawValue).lastPathComponent == text
    }
}
