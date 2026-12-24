import AppKit
import struct SwiftUI.AnyView
import TabCore
import TabProtocol

/// The host API passed to a plugin during `activate(context:)`.
/// Every registration made through `PluginContext` is tracked under the plugin's
/// `PluginId` and automatically torn down when the plugin is uninstalled.
@MainActor
public final class PluginContext {
    public let pluginId: PluginId
    public unowned let model: AppModel
    private unowned let manager: PluginManager

    init(pluginId: PluginId, model: AppModel, manager: PluginManager) {
        self.pluginId = pluginId
        self.model = model
        self.manager = manager
    }

    /// Returns the shared repository host for `repository`.
    public func repositoryHost(for repository: RepositoryId) -> RepositoryHost {
        model.repositoryHost(repository)
    }

    /// Registers a right-sidebar panel owned by this plugin.
    public func registerSidebarPanel(_ panel: PluginSidebarPanel) {
        manager.registerSidebarPanel(panel, for: pluginId)
    }

    /// Registers a left-sidebar footer button and its floating card owned by this plugin.
    public func registerSidebarFooterItem(_ item: PluginSidebarFooterItem) {
        manager.registerSidebarFooterItem(item, for: pluginId)
    }

    /// Registers a pane content provider (such as `.diff`) owned by this plugin.
    public func registerPane(_ kind: PaneKind, factory: @escaping PaneRegistry.Factory) {
        manager.registerPane(kind, factory: factory, for: pluginId)
    }

    /// Subscribes to server file-change events.
    public func onFilesChanged(_ handler: @escaping @MainActor (RepositoryId, FileChanges) -> Void) {
        manager.addFilesChangedHandler(handler, for: pluginId)
    }

    /// Subscribes to Git repository change events.
    public func onGitChanged(_ handler: @escaping @MainActor (RepositoryId) -> Void) {
        manager.addGitChangedHandler(handler, for: pluginId)
    }

    /// Subscribes to server reconnect events.
    public func onReconnected(_ handler: @escaping @MainActor (ServerId) -> Void) {
        manager.addReconnectedHandler(handler, for: pluginId)
    }

    /// Subscribes to changes Settings saves to a server's coding agents.
    public func onAgentProvidersChanged(_ handler: @escaping @MainActor (ServerId) -> Void) {
        manager.addAgentProvidersChangedHandler(handler, for: pluginId)
    }

    /// Subscribes to Home terminal folder changes (used by Explorer).
    public func onUpdateFilesRoot(_ handler: @escaping @MainActor (Repository) -> Void) {
        manager.addUpdateFilesRootHandler(handler, for: pluginId)
    }

    /// Registers a Settings configuration page for this plugin, opened from
    /// Settings → Plugins → Configure.
    public func registerSettingsView(_ makeView: @escaping @MainActor (SettingsStore) -> AnyView) {
        manager.registerSettingsView(makeView, for: pluginId)
    }

    /// The sidebar's cards and their panes, on every connected computer.
    public var cards: [PluginCardSummary] { model.pluginCards }

    /// Subscribes to changes in `cards`; the handler runs once right away.
    public func onCardsChanged(_ handler: @escaping @MainActor ([PluginCardSummary]) -> Void) {
        manager.addCardsChangedHandler(handler, for: pluginId)
    }

    /// Selects a sidebar card in Tab's window and brings it forward.
    public func revealCard(_ target: SidebarListing.Target) {
        model.revealCard(target)
    }

    /// Shows any pane's content (a terminal, an agent, a browser…) live in the
    /// plugin's own window: add `lease.view` to a container and keep its
    /// frame on the container's bounds. The pane counts as on screen, so a
    /// terminal stays attached, and its card shows a placeholder until
    /// `lease.end()`. `nil` when the pane is gone or another plugin floats it.
    public func floatPane(_ pane: PaneId) -> FloatingPaneLease? {
        manager.floatPane(pane, for: pluginId)
    }

    /// Opens `pane` in Tab's window, ending any floating lease on it.
    public func revealPane(_ pane: PaneId) {
        model.revealPane(pane)
    }

    /// Adds files, such as a screenshot, to a native agent pane's draft.
    @discardableResult
    public func attachFiles(_ urls: [URL], toAgent pane: PaneId) -> Bool {
        model.attachFiles(urls, toAgent: pane)
    }

    /// Subscribes to `settings.json` updates (including changes to this plugin's config).
    public func onSettingsChanged(_ handler: @escaping @MainActor (Settings) -> Void) {
        manager.addSettingsChangedHandler(handler, for: pluginId)
    }
}
