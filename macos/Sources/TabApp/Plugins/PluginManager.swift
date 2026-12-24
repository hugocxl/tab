import AppKit
import Combine
import struct SwiftUI.AnyView
import TabCore
import TabProtocol

/// Loads, activates, installs and uninstalls Tab plugins lazily on demand.
/// No plugin code is linked into `TabApp` or `TabDesktop`; each plugin's
/// `.bundle` lives in `TAB_DIR/Plugins/` only while installed.
@MainActor
public final class PluginManager {
    private unowned let model: AppModel
    public var installer: PluginInstaller

    private var activePlugins: [PluginId: any TabPlugin] = [:]
    /// Principal factory classes already loaded in this process's dyld image table.
    /// Kept so re-installing a plugin in the same session doesn't re-dlopen it.
    private var loadedFactories: [PluginId: TabPluginFactory.Type] = [:]
    private var states: [PluginId: PluginInstallState] = [:]

    private var panelsByPlugin: [PluginId: [PluginSidebarPanel]] = [:]
    private var footerItemsByPlugin: [PluginId: [PluginSidebarFooterItem]] = [:]
    private var panesByPlugin: [PluginId: Set<PaneKind>] = [:]
    private var settingsViewByPlugin: [PluginId: @MainActor (SettingsStore) -> AnyView] = [:]
    private var filesHandlers: [PluginId: [@MainActor (RepositoryId, FileChanges) -> Void]] = [:]
    private var gitHandlers: [PluginId: [@MainActor (RepositoryId) -> Void]] = [:]
    private var reconnectHandlers: [PluginId: [@MainActor (ServerId) -> Void]] = [:]
    private var filesRootHandlers: [PluginId: [@MainActor (Repository) -> Void]] = [:]
    private var settingsHandlers: [PluginId: [@MainActor (Settings) -> Void]] = [:]
    private var agentProvidersHandlers: [PluginId: [@MainActor (ServerId) -> Void]] = [:]
    private var cardsHandlers: [PluginId: [@MainActor ([PluginCardSummary]) -> Void]] = [:]
    private var cardsSubscription: AnyCancellable?
    private var lastCards: [PluginCardSummary]?
    private var floating: [PaneId: (plugin: PluginId, lease: FloatingPaneLease)] = [:]

    public init(model: AppModel, installer: PluginInstaller? = nil) {
        self.model = model
        self.installer = installer ?? PluginInstaller(dirs: model.dirs)
    }

    // MARK: Queries

    /// Current installation state of `id`.
    public func state(of id: PluginId) -> PluginInstallState {
        if let explicit = states[id] { return explicit }
        return activePlugins[id] != nil ? .installed : .notInstalled
    }

    /// Whether `id` is currently active.
    public func isActive(_ id: PluginId) -> Bool {
        activePlugins[id] != nil
    }

    /// All right-sidebar panels contributed by currently active plugins, in order.
    public var sidebarPanels: [RightPanelDescriptor] {
        panelsByPlugin.values
            .flatMap { $0 }
            .map(\.descriptor)
            .sorted { lhs, rhs in
                if lhs.order != rhs.order { return lhs.order < rhs.order }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
    }

    /// Descriptor for a registered right-sidebar panel, if its plugin is active.
    public func sidebarPanel(_ id: String) -> PluginSidebarPanel? {
        for panels in panelsByPlugin.values {
            if let match = panels.first(where: { $0.id == id }) {
                return match
            }
        }
        return nil
    }

    /// Creates the content controller for a registered right-sidebar panel.
    public func makePanelContent(_ id: String) -> RightPanelContent? {
        sidebarPanel(id)?.makeContent(model)
    }

    /// All left-sidebar footer items contributed by currently active plugins, in order.
    public var sidebarFooterItems: [PluginSidebarFooterItem] {
        footerItemsByPlugin.values
            .flatMap { $0 }
            .sorted { lhs, rhs in
                if lhs.order != rhs.order { return lhs.order < rhs.order }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
    }

    /// A registered left-sidebar footer item, if its plugin is active.
    public func sidebarFooterItem(_ id: String) -> PluginSidebarFooterItem? {
        for items in footerItemsByPlugin.values {
            if let match = items.first(where: { $0.id == id }) {
                return match
            }
        }
        return nil
    }

    /// Whether `id` is active and provides a Settings configuration page.
    public func hasSettingsView(for id: PluginId) -> Bool {
        settingsViewByPlugin[id] != nil
    }

    /// Builds `id`'s Settings configuration view, if registered.
    public func makeSettingsView(for id: PluginId, store: SettingsStore) -> AnyView? {
        settingsViewByPlugin[id]?(store)
    }

    // MARK: Startup

    /// Loads and activates every plugin listed in `settings.plugins.installed`
    /// whose `.bundle` is present in `TAB_DIR/Plugins/`. Bundles built for a
    /// different Tab version are refreshed before loading so stale Swift ABI
    /// binaries are never loaded into `TabDesktop`.
    public func loadInstalled() {
        for id in model.settings.plugins.installed {
            guard activePlugins[id] == nil else { continue }
            guard id.isKnown else {
                Log.app.warning("Ignoring unknown plugin in settings")
                states[id] = .failed(PluginError.unknownPlugin(id).localizedDescription)
                continue
            }
            guard installer.isBundlePresent(id) else {
                Log.app.warning("Installed plugin bundle missing on disk: \(id.rawValue)")
                states[id] = .notInstalled
                continue
            }
            guard installer.isBundleCompatible(id) else {
                let found = installer.installedBundleVersion(id) ?? "unknown"
                let expected = installer.version
                Log.app.info("Refreshing plugin \(id.rawValue) (\(found) → \(expected))")
                states[id] = .installing
                Task { [weak self] in
                    await self?.updateInstalledPlugin(id)
                }
                continue
            }
            do {
                try loadAndActivateBundle(for: id)
            } catch {
                Log.app.error("Failed to load plugin \(id.rawValue): \(error)")
                states[id] = .failed(error.localizedDescription)
            }
        }
    }

    private func updateInstalledPlugin(_ id: PluginId) async {
        guard activePlugins[id] == nil else { return }
        guard let descriptor = PluginCatalog.descriptor(for: id) else {
            states[id] = .failed(PluginError.unknownPlugin(id).localizedDescription)
            model.notify(.settings)
            return
        }
        do {
            _ = try await installer.install(descriptor)
            try loadAndActivateBundle(for: id)
            states[id] = .installed
            model.notify(.panel)
            model.notify(.settings)
            model.notify(.state)
        } catch {
            Log.app.error("Failed to refresh plugin \(id.rawValue): \(error)")
            states[id] = .failed(error.localizedDescription)
            model.notify(.settings)
        }
    }

    // MARK: Install / Uninstall

    /// Installs `id`'s `.bundle` into `TAB_DIR/Plugins/`, loads it dynamically,
    /// activates it, and persists `settings.plugins`.
    public func install(_ id: PluginId) async throws {
        guard let descriptor = PluginCatalog.descriptor(for: id) else {
            throw PluginError.unknownPlugin(id)
        }
        guard activePlugins[id] == nil else {
            states[id] = .installed
            return
        }
        states[id] = .installing
        model.notify(.settings)

        do {
            _ = try await installer.install(descriptor)
            try loadAndActivateBundle(for: id)
            try persistPluginInstalled(id, installed: true)
            states[id] = .installed
            // If the right sidebar was open on the empty state, jump straight to the new plugin's panel.
            if model.rightSidebarShowingEmpty, let first = panelsByPlugin[id]?.first {
                model.rightSidebarShowingEmpty = false
                model.selectRightPanel(first.id)
                model.notify(.settings)
                model.notify(.state)
            } else {
                model.notify(.panel)
                model.notify(.settings)
                model.notify(.state)
            }
        } catch {
            states[id] = .failed(error.localizedDescription)
            model.notify(.settings)
            throw error
        }
    }

    /// Deactivates `id`, removes its UI and hooks, deletes its `.bundle` from
    /// disk, and persists `settings.plugins`.
    public func uninstall(_ id: PluginId) throws {
        deactivate(id)
        try installer.remove(id)
        try persistPluginInstalled(id, installed: false)
        states[id] = .notInstalled
        model.notify(.panel)
        model.notify(.settings)
        model.notify(.state)
    }

    /// Activates an already-instantiated plugin directly (used by tests and
    /// dynamically loaded bundles).
    public func activate(plugin: any TabPlugin) {
        let id = plugin.id
        if activePlugins[id] != nil {
            deactivate(id)
        }
        let context = PluginContext(pluginId: id, model: model, manager: self)
        activePlugins[id] = plugin
        plugin.activate(context: context)
        states[id] = .installed
        if let kinds = panesByPlugin[id] {
            for kind in kinds {
                model.panes.rebuild(kind)
            }
        }
        model.notify(.panel)
        model.notify(.settings)
        model.notify(.state)
    }

    /// Deactivates `id` and cleans up all sidebar panels, pane providers, and
    /// event hooks it registered.
    public func deactivate(_ id: PluginId) {
        if let plugin = activePlugins.removeValue(forKey: id) {
            plugin.deactivate()
        }
        let removedPanels = panelsByPlugin.removeValue(forKey: id) ?? []
        let removedPanelIds = Set(removedPanels.map(\.id))
        for panelId in removedPanelIds {
            model.rightPanels.removeValue(forKey: panelId)
        }
        if let open = model.appearance.sidePanel.panelId, removedPanelIds.contains(open) {
            let fallback = sidebarPanels.first
            if let fallback {
                model.updateAppearance {
                    $0.sidePanel = .panel(fallback.id)
                    $0.lastSidePanel = .panel(fallback.id)
                }
            } else {
                model.updateAppearance { $0.sidePanel = .none }
            }
        }
        if let kinds = panesByPlugin.removeValue(forKey: id) {
            for kind in kinds {
                model.panes.unregister(kind)
                model.panes.rebuild(kind)
            }
        }
        settingsViewByPlugin.removeValue(forKey: id)
        if footerItemsByPlugin.removeValue(forKey: id) != nil {
            model.notify(.panel)
        }
        filesHandlers.removeValue(forKey: id)
        gitHandlers.removeValue(forKey: id)
        reconnectHandlers.removeValue(forKey: id)
        filesRootHandlers.removeValue(forKey: id)
        settingsHandlers.removeValue(forKey: id)
        agentProvidersHandlers.removeValue(forKey: id)
        cardsHandlers.removeValue(forKey: id)
        if cardsHandlers.isEmpty {
            cardsSubscription = nil
            lastCards = nil
        }
        for (_, entry) in floating where entry.plugin == id { entry.lease.end() }
    }

    // MARK: Dynamic Bundle Loading

    private func loadAndActivateBundle(for id: PluginId) throws {
        guard id.isKnown, let descriptor = PluginCatalog.descriptor(for: id) else {
            throw PluginError.unknownPlugin(id)
        }
        let factoryType: TabPluginFactory.Type
        if let cached = loadedFactories[id] {
            factoryType = cached
        } else {
            guard installer.isBundleCompatible(id) else {
                let found = installer.installedBundleVersion(id) ?? "unknown"
                throw PluginError.invalidBundle(
                    "Plugin “\(id.rawValue)” (\(found)) does not match Tab \(installer.version)."
                )
            }
            // Checked again right before loading: a bundle changed in
            // Plugins/ since it was installed never runs.
            let bundleURL = try installer.verifyInstalledBundle(id)
            guard let bundle = Bundle(url: bundleURL),
                  bundle.bundleIdentifier == descriptor.bundleIdentifier
            else {
                throw PluginError.invalidBundle("Could not open bundle at \(bundleURL.path).")
            }
            do {
                try bundle.loadAndReturnError()
            } catch {
                throw PluginError.loadFailed(error.localizedDescription)
            }
            guard let principal = bundle.principalClass as? TabPluginFactory.Type else {
                let name = bundle.object(forInfoDictionaryKey: "NSPrincipalClass") as? String ?? "nil"
                throw PluginError.invalidBundle("Principal class “\(name)” is not a TabPluginFactory subclass.")
            }
            loadedFactories[id] = principal
            factoryType = principal
        }
        let plugin = factoryType.init().makePlugin()
        activate(plugin: plugin)
    }

    private func persistPluginInstalled(_ id: PluginId, installed: Bool) throws {
        var updated = model.settings
        if installed {
            updated.plugins.markInstalled(id)
        } else {
            updated.plugins.markUninstalled(id)
        }
        try updated.savePlugins(to: model.dirs.settings)
        model.settings = updated
    }

    // MARK: Registration (called by PluginContext)

    func registerSidebarPanel(_ panel: PluginSidebarPanel, for pluginId: PluginId) {
        panelsByPlugin[pluginId, default: []].append(panel)
    }

    func registerSidebarFooterItem(_ item: PluginSidebarFooterItem, for pluginId: PluginId) {
        footerItemsByPlugin[pluginId, default: []].append(item)
    }

    func registerPane(_ kind: PaneKind, factory: @escaping PaneRegistry.Factory, for pluginId: PluginId) {
        panesByPlugin[pluginId, default: []].insert(kind)
        model.panes.register(kind, factory: factory)
    }

    func addFilesChangedHandler(_ handler: @escaping @MainActor (RepositoryId, FileChanges) -> Void, for pluginId: PluginId) {
        filesHandlers[pluginId, default: []].append(handler)
    }

    func addGitChangedHandler(_ handler: @escaping @MainActor (RepositoryId) -> Void, for pluginId: PluginId) {
        gitHandlers[pluginId, default: []].append(handler)
    }

    func addReconnectedHandler(_ handler: @escaping @MainActor (ServerId) -> Void, for pluginId: PluginId) {
        reconnectHandlers[pluginId, default: []].append(handler)
    }

    func addAgentProvidersChangedHandler(_ handler: @escaping @MainActor (ServerId) -> Void, for pluginId: PluginId) {
        agentProvidersHandlers[pluginId, default: []].append(handler)
    }

    func addUpdateFilesRootHandler(_ handler: @escaping @MainActor (Repository) -> Void, for pluginId: PluginId) {
        filesRootHandlers[pluginId, default: []].append(handler)
    }

    func registerSettingsView(_ makeView: @escaping @MainActor (SettingsStore) -> AnyView, for pluginId: PluginId) {
        settingsViewByPlugin[pluginId] = makeView
    }

    func addSettingsChangedHandler(_ handler: @escaping @MainActor (Settings) -> Void, for pluginId: PluginId) {
        settingsHandlers[pluginId, default: []].append(handler)
    }

    func addCardsChangedHandler(_ handler: @escaping @MainActor ([PluginCardSummary]) -> Void, for pluginId: PluginId) {
        cardsHandlers[pluginId, default: []].append(handler)
        handler(model.pluginCards)
        guard cardsSubscription == nil else { return }
        cardsSubscription = model.changes
            .filter { $0.contains(.activity) || $0.contains(.state) }
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.dispatchCardsChanged() } }
    }

    // MARK: Floating panes

    /// Moves a pane's content into a plugin's window; its card shows a
    /// placeholder until the lease ends, and the pane counts as on screen.
    func floatPane(_ pane: PaneId, for pluginId: PluginId) -> FloatingPaneLease? {
        if let existing = floating[pane] {
            guard existing.plugin == pluginId else { return nil }
            return existing.lease
        }
        guard let controller = model.controller(for: pane) else { return nil }
        let view = controller.view
        if let window = view.window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: view) {
            window.makeFirstResponder(nil)
        }
        view.removeFromSuperview()
        let lease = FloatingPaneLease(pane: pane, view: view, model: model) { [weak self] lease in
            self?.leaseEnded(lease)
        }
        floating[pane] = (pluginId, lease)
        (controller as? TerminalPane)?.isFloating = true
        model.syncVisible()
        model.notify(.state)
        return lease
    }

    func isPaneFloating(_ pane: PaneId) -> Bool { floating[pane] != nil }

    var floatingPanes: Set<PaneId> { Set(floating.keys) }

    /// Ends the lease on `pane`, if any, so its card shows it again.
    func endFloating(_ pane: PaneId) {
        floating[pane]?.lease.end()
    }

    private func leaseEnded(_ lease: FloatingPaneLease) {
        guard floating[lease.pane]?.lease === lease else { return }
        floating.removeValue(forKey: lease.pane)
        if let window = lease.view.window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: lease.view) {
            window.makeFirstResponder(nil)
        }
        lease.view.removeFromSuperview()
        (model.panes.controller(for: lease.pane) as? TerminalPane)?.isFloating = false
        model.syncVisible()
        model.notify(.state)
    }

    // MARK: Event Dispatch

    private func dispatchCardsChanged() {
        // A pane closed while floating takes its lease with it.
        for (pane, entry) in floating where model.state.pane(pane) == nil { entry.lease.end() }
        let cards = model.pluginCards
        guard cards != lastCards else { return }
        lastCards = cards
        for handlers in cardsHandlers.values {
            for handler in handlers { handler(cards) }
        }
    }

    func dispatchFilesChanged(_ repository: RepositoryId, _ changes: FileChanges) {
        for handlers in filesHandlers.values {
            for handler in handlers { handler(repository, changes) }
        }
    }

    func dispatchGitChanged(_ repository: RepositoryId) {
        for handlers in gitHandlers.values {
            for handler in handlers { handler(repository) }
        }
    }

    func dispatchReconnected(_ server: ServerId) {
        for handlers in reconnectHandlers.values {
            for handler in handlers { handler(server) }
        }
    }

    func dispatchAgentProvidersChanged(_ server: ServerId) {
        for handlers in agentProvidersHandlers.values {
            for handler in handlers { handler(server) }
        }
    }

    func dispatchUpdateFilesRoot(_ repository: Repository) {
        for handlers in filesRootHandlers.values {
            for handler in handlers { handler(repository) }
        }
    }

    func dispatchSettingsChanged(_ settings: Settings) {
        for handlers in settingsHandlers.values {
            for handler in handlers { handler(settings) }
        }
    }
}
