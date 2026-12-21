import AppKit
import Combine
import struct SwiftUI.AnyView
import TabClient
import TabCore
import TabProtocol

/// What Settings needs from the app, backed by the model and this
/// computer's server connection.
@MainActor
public final class SettingsHostImpl: SettingsHost {
    unowned let model: AppModel
    public weak var store: SettingsStore?
    private var subscription: AnyCancellable?

    public init(model: AppModel) {
        self.model = model
        subscription = model.changes.sink { [weak self] changes in
            guard let self else { return }
            if changes.contains(.activity) {
                self.store?.updateServerState(self.serverState)
                self.store?.updateUpdaterSummary(self.updaterSummary)
            }
            if changes.contains(.settings) { self.store?.appearanceDidChange(self.model.settings.appearance) }
            if !changes.isDisjoint(with: [.activity, .settings]) { self.store?.agentComputersChanged() }
            if changes.contains(.remoteAccess) { self.refreshRemoteAccess() }
            if !changes.isDisjoint(with: [.panel, .settings]) { self.store?.pluginsDidChange() }
            if changes.contains(.state) { self.store?.repositoriesChanged() }
        }
    }

    private func refreshRemoteAccess() {
        Task { [weak self] in
            guard let self, let client = try? local(), let access = try? await client.remoteAccess(),
                  model.connections[.local]?.main === client else { return }
            store?.updateRemoteAccess(access)
        }
    }

    private func local() throws -> ServerAPI {
        guard let client = model.connections[.local]?.main else {
            throw ModelError("This Mac's server is not running.")
        }
        return client
    }

    // MARK: Applying preferences

    public func settingsDidChange(_ settings: Settings) { model.apply(settings: settings) }
    public func terminalSettingsDidChange(_ settings: TerminalSettings) { model.apply(terminalSettings: settings) }

    // MARK: Server

    public var serverState: ServerConnectionState {
        switch model.connectionState(.local) {
        case .ready: return .running
        case .connecting, .reconnecting: return .connecting
        case .idle, .needsUser: return .stopped
        }
    }

    public var serverVersion: String? { model.localServerBuild?.version }

    public var canRestartServer: Bool { model.updater.canRestartServer }
    public var serverRestarting: Bool { model.updater.status == .restartingServer }
    public var serverRestartFailure: String? { model.updater.serverRestartFailure }
    public var serverUpdateDetail: String? { model.updater.serverUpdateDetail }

    public func connectServer() {
        model.connection(.local)?.retryNow()
    }

    public func readServerSettings() async throws -> ServerSettingsDoc { try await local().serverSettings() }

    public var settingsRepositories: [SettingsRepository] {
        model.state.repositories.filter { !$0.home && !$0.isProject && $0.parentId == nil }.map { repository in
            SettingsRepository(id: repository.id, name: repository.name, directory: repository.directory.rawValue,
                               computer: repository.serverId.isLocal ? nil : model.serverName(repository.serverId) ?? "Another computer",
                               runsSettingsCommands: repository.runsSettingsCommands)
        }
    }

    public func setRunsSettingsCommands(_ repository: RepositoryId, _ enabled: Bool) {
        model.setRunsSettingsCommands(repository, enabled)
    }

    public var agentComputers: [AgentComputer] {
        [AgentComputer(id: .local, name: "This Mac", connected: model.connectionState(.local).isReady)]
            + model.settings.servers.map { AgentComputer(id: $0.id, name: $0.name, connected: model.connectionState($0.id).isReady) }
    }

    /// `server`'s connection, connecting it when it isn't.
    private func client(_ server: ServerId) throws -> ServerAPI {
        if server.isLocal { return try local() }
        guard let client = model.connections[server]?.main, model.connectionState(server).isReady else {
            model.connection(server)?.retryNow()
            throw ModelError("\(model.serverName(server) ?? "This server") isn't connected.")
        }
        return client
    }

    public func agentProviders(on server: ServerId) async throws -> AgentProvidersState { try await client(server).agentProviders() }
    public func writeAgentProviders(_ settings: AgentProviderSettings, on server: ServerId) async throws -> AgentProvidersState {
        let state = try await client(server).writeAgentProviders(settings)
        agentProvidersDidChange(on: server)
        return state
    }
    public func agentProvidersDidChange(on server: ServerId) {
        model.notify(.settings)
        model.plugins.dispatchAgentProvidersChanged(server)
        // Open conversations on that computer read their providers again, and say so
        // while a new one is being set up.
        for (id, controller) in model.panes.all where model.state.paneServer(id) == server {
            (controller as? AgentPaneController)?.providerSettingsChanged()
        }
    }
    public func checkAgentProviders(on server: ServerId) async throws -> AgentProvidersState {
        try await client(server).checkAgentProviders()
    }
    public func probeAgentProvider(_ provider: AgentProviderConfig, on server: ServerId) async throws -> AgentProviderHealth {
        try await client(server).probeAgentProvider(provider)
    }
    public func maintainAgentProvider(_ id: String, action: AgentProviderMaintenance.Action,
                                      on server: ServerId) async throws -> AgentProvidersState {
        try await client(server).maintainAgentProvider(id, action: action)
    }
    public func agentModels(_ provider: AgentProviderConfig, refresh: Bool, on server: ServerId) async throws -> [AgentModelDescriptor] {
        let home = server.isLocal ? model.state.home.id : model.state.serverHome(server)?.id
        guard let home else { throw ModelError("\(model.serverName(server) ?? "This server")'s Home isn't loaded yet.") }
        return try await client(server).agentModelCatalog(.init(repository: home, provider: provider.kind, forceRefresh: refresh,
                                                                providerID: provider.id, includeHidden: true)).models
    }
    public func writeServerSettings(_ settings: ServerSettingsDoc) async throws { try await local().writeServerSettings(settings) }

    public func stopServer() async throws {
        _ = try await local().stopServer(force: true)
    }

    public func restartServer() async throws {
        _ = try local()
        guard canRestartServer else { throw ModelError("Wait for the current update to finish, then restart the server.") }
        // The person confirmed in Settings, which said what happens.
        model.updater.handle(.restartServerStoppingWork)
    }

    // MARK: Mobile

    public func readRemoteAccess() async throws -> RemoteAccessState { try await local().remoteAccess() }

    public func writeRemoteAccess(_ settings: RemoteAccessSettings) async throws {
        _ = try await local().writeRemoteAccess(settings)
    }

    public func startPairing() async throws -> PairingOffer { try await local().startPairing(hosts: []) }
    public func cancelPairing() async { _ = try? await local().cancelPairing() }
    public func revokeDevice(_ device: DeviceId) async throws { _ = try await local().revokeDevice(device) }

    // MARK: Browser

    public func browserProfiles() -> [BrowserProfileSummary] { model.browserProfiles.browserProfiles() }

    public func addBrowserProfile(named name: String) throws -> BrowserProfileSummary {
        try model.browserProfiles.addBrowserProfile(named: name)
    }

    public func renameBrowserProfile(_ id: String, to name: String) throws {
        try model.browserProfiles.renameBrowserProfile(id, to: name)
    }

    public func deleteBrowserProfile(_ id: String) async throws { try await model.browserProfiles.deleteBrowserProfile(id) }
    public func clearBrowserProfileData(_ id: String) async throws { try await model.browserProfiles.clearBrowserProfileData(id) }
    public func browserImportSources() -> [BrowserImportSource] { model.browserProfiles.browserImportSources() }

    public func importBrowserData(from source: BrowserImportSource, cookies: Bool) async throws {
        try await model.browserProfiles.importBrowserData(from: source, cookies: cookies)
    }

    // MARK: Privacy

    public func privacyAccess(_ permission: PrivacyPermission) -> PrivacyAccess { PrivacyAccess.current(permission) }
    public func requestPrivacyAccess(_ permission: PrivacyPermission) async -> Bool { await permission.request() }
    public func fullDiskAccess() -> Bool? { PrivacyAccess.fullDiskAccess() }

    // MARK: Agents

    public func agentProviderIntegration(_ provider: AgentProviderConfig) async throws -> AgentIntegrationStatus? {
        try await Task.detached(priority: .userInitiated) { try AgentIntegrations.current().status(for: provider) }.value
    }

    public func setAgentProviderIntegration(_ provider: AgentProviderConfig, enabled: Bool) async throws -> AgentIntegrationStatus? {
        try await Task.detached(priority: .userInitiated) {
            let integrations = try AgentIntegrations.current()
            return enabled ? try integrations.install(for: provider) : try integrations.remove(for: provider)
        }.value
    }

    public func openTerminal(command: String, on server: ServerId) {
        // Never on this Mac in place of another computer, whose CLI the command signs in.
        guard let home = server.isLocal ? model.state.home : model.state.serverHome(server) else { return }
        model.newTerminal(in: home.id, command: command)
        NSApp.activate(ignoringOtherApps: true)
        model.presenter?.window?.makeKeyAndOrderFront(nil)
    }

    // MARK: Updates

    public var updaterSummary: UpdaterSummary { model.updater.summary }

    public func performUpdaterAction(_ action: UpdaterSummary.Action) {
        switch action {
        case .check: model.updater.checkForUpdates()
        case .download: model.updater.handle(.download)
        case .install: model.updater.handle(.update)
        }
    }

    public func scheduleRelaunchWhenIdle() {
        model.updater.scheduleRelaunchWhenIdle()
    }

    // MARK: Plugins

    public func pluginState(_ id: PluginId) -> PluginInstallState {
        model.plugins.state(of: id)
    }

    public func installPlugin(_ id: PluginId) async throws {
        try await model.plugins.install(id)
    }

    public func uninstallPlugin(_ id: PluginId) throws {
        try model.plugins.uninstall(id)
    }

    public func hasPluginSettings(_ id: PluginId) -> Bool {
        model.plugins.hasSettingsView(for: id)
    }

    public func pluginSettingsView(for id: PluginId, store: SettingsStore) -> AnyView? {
        model.plugins.makeSettingsView(for: id, store: store)
    }

    // MARK: Backup

    public func backupState() throws -> Data {
        try BackupStateMerge.backup(model.state, terminalFontSizes: model.terminalFontSizes)
    }
}
