import AppKit
import TabClient
import TabCore
import TabProtocol

extension AppModel {
    /// How `server` is reached: the test override, this computer's socket,
    /// or the Remote Servers model's SSH connector.
    func connector(_ server: ServerId, _ entry: ServerEntry?) -> ServerConnector? {
        if let connectorOverride { return connectorOverride(server, entry) }
        if server.isLocal {
            var local = LocalServer(dirs: dirs)
            if let app = Executable.currentURL(), Executable.containingBundle(of: app) != nil {
                local.hostApp = app
            }
            return LocalConnector(server: local)
        }
        guard let entry else { return nil }
        return remoteServers.connector(for: entry)
    }

    /// Starts the parts that run beside the window: updates.
    func startIntegrations() {
        updater.start()
    }

    /// Every connection change: Remote Servers redraws and the updater
    /// checks whether it can install.
    func integrationsConnectionChanged(_ connection: ServerConnection) {
        remoteServers.connectionsDidChange()
        if connection.id.isLocal { updater.reconcile() }
    }

    /// The environment of a new terminal: the proxy when it applies.
    func creationEnvironment(_ pane: PaneId, server: ServerId) -> (environment: [String: String], proxied: Bool) {
        let supports = connections[server]?.main?.supportsSessionEnvironment ?? false
        return proxy.creationEnvironment(for: pane, localServer: server.isLocal, serverSupportsEnvironment: supports)
    }
}

// MARK: Remote servers

extension AppModel: RemoteServersHost {
    public var remoteServersWindow: NSWindow? { presenter?.window }
    public var settingsURL: URL { dirs.settings }
    public var sshProxy: ProxyCommand? { try? proxy.sshCommand() }

    public func remoteConnection(_ server: ServerId) -> RemoteConnectionSnapshot {
        guard let connection = connections[server] else { return .offline }
        return RemoteConnectionSnapshot(connection.state, failure: connection.lastFailure)
    }

    public func connectRemoteServer(_ server: ServerId, fresh: Bool) {
        if fresh { connections.removeValue(forKey: server)?.disconnect() }
        guard let connection = connection(server) else { return }
        if case .needsUser = connection.state { connection.retryNow() } else { connection.start() }
    }

    public func disconnectRemoteServer(_ server: ServerId) {
        connections[server]?.disconnect()
    }

    public func remoteServerAPI(_ server: ServerId) -> ServerAPI? {
        connections[server]?.main
    }

    public func remoteServerListDidChange(_ servers: [ServerEntry]) {
        var updated = settings
        updated.servers = servers
        apply(settings: updated)
    }

    public func forgetRepositories(on servers: [ServerId]) {
        edit { state in
            for server in servers { try state.forgetServer(server) }
        }
        for server in servers { connections.removeValue(forKey: server)?.disconnect() }
    }

    public func openRemoteHome(on server: ServerId) {
        if let entry = settings.server(server), !entry.isTabServer {
            guard let home = state.serverHome(.local) else { return }
            newTerminal(in: home.id, command: entry.interactiveSSHCommand)
            return
        }
        connectOnDemand(server)
        guard let home = state.serverHome(server) else {
            pendingRemoteHomes.insert(server)
            return
        }
        newTerminal(in: home.id)
    }

    public func addRemoteRepository(on server: ServerId) {
        presenter?.showRemoteFolderBrowser(server)
    }

    public func showRemoteServersSettings() {
        showSettingsAction?(.remoteServers)
    }

    public func showRemoteError(_ message: String) {
        report(message)
    }
}

// MARK: Proxy

extension AppModel: ProxyHost {
    public var proxyWindow: NSWindow? { presenter?.window }

    public var localServerSupportsProxy: Bool {
        connections[.local]?.main?.supportsSessionEnvironment ?? true
    }

    public func restartTerminal(_ pane: PaneId) {
        Task {
            defer { proxy.forget(pane) }
            guard await controller(for: pane)?.willClose() ?? true else { return }
            guard state.pane(pane)?.content.session != nil,
                  let repositoryId = state.paneRepository(pane), let repository = state.repository(repositoryId) else { return }
            let directory = (panes.controller(for: pane) as? TerminalPane)?.directory ?? repository.directory
            let launch = Self.launch(in: repository, directory: directory)
            var created: PaneId?
            edit { state in
                created = try state.restartTerminal(pane, launch: launch)
                if let created { proxy.transferChoice(from: pane, to: created) }
            }
            panes.remove(pane)
            if let created { focusPane(created) }
        }
    }

    public func proxyDidChange(_ model: ProxyModel) {
        updater.setSessionConfiguration(model.sessionConfiguration())
        for entry in settings.servers where entry.isTabServer {
            guard let connection = connections[entry.id],
                  connection.sshTarget != (try? ServerForm.target(for: entry, proxy: sshProxy)) else { continue }
            let active: Bool
            switch connection.state {
            case .idle, .needsUser: active = false
            case .ready, .connecting, .reconnecting: active = true
            }
            connections.removeValue(forKey: entry.id)?.disconnect()
            if active { connectOnDemand(entry.id) }
        }
        notify(.settings)
    }

    public func showProxyNotice(_ message: String) {
        presenter?.showToast(message, error: false)
    }
}

extension ServerAPI {
    /// Whether the server can start terminals with an environment.
    var supportsSessionEnvironment: Bool {
        (self as? ServerClient)?.supports(.sessionEnvironment) ?? true
    }

    /// Whether a restart can keep the server's terminals in their panes.
    var keepsTerminalsThroughRestarts: Bool {
        (self as? ServerClient)?.supports(.restartKeepingTerminals) ?? false
    }
}

// MARK: Updates

extension AppModel: UpdaterHost {
    public var localServerBuild: BuildInfo? { connections[.local]?.main?.server.build }

    public var localServerInstance: UInt64? { connections[.local]?.main?.server.instance }

    public var runningSessionCount: Int { localSessionCount }

    public var runningAgentCount: Int { connections[.local]?.activity.agents.count ?? 0 }

    public var workingAgentCount: Int {
        connections[.local]?.activity.agents.filter { $0.state == .working || $0.state == .blocked }.count ?? 0
    }

    public var localServerKeepsTerminals: Bool { connections[.local]?.main?.keepsTerminalsThroughRestarts ?? false }

    public func endAllSessions() async throws {
        guard let main = connections[.local]?.main else { throw ModelError("This Mac's server is not running.") }
        _ = try await main.stopServer(force: true)
    }

    public func restartLocalServer() async throws {
        guard let main = connections[.local]?.main else { throw ModelError("This Mac's server is not running.") }
        try await main.restartServer()
    }

    public func restartLocalServerKeepingTerminals(onlyWhenIdle: Bool) async throws -> ServerWork? {
        guard let connection = connections[.local], let main = connection.main else {
            throw ModelError("This Mac's server is not running.")
        }
        let work = try await main.restartServerKeepingTerminals(onlyWhenIdle: onlyWhenIdle)
        if work == nil { connection.expectRestart() }
        return work
    }

    public func startLocalServer() {
        guard let local = connector(.local, nil) as? LocalConnector else { return }
        do {
            try local.server.launch()
        } catch {
            Log.app.error("could not start the local server: \(error.localizedDescription, privacy: .public)")
        }
    }

    public func stopLocalServerIfIdle() async -> Bool {
        guard let main = connections[.local]?.main else { return true }
        return (try? await main.stopServerIfIdle()) ?? false
    }

    public func prepareToQuitForUpdate() async throws -> Bool {
        guard !openEditors.contains(where: \.isDirty) else { return false }
        try await flushAgentDrafts()
        saveNow()
        browserProfiles.saveHistories()
        return !openEditors.contains(where: \.isDirty)
    }

    public func quitForUpdate() {
        NSApp.terminate(nil)
    }

    public var automaticInstallEnvironment: AutomaticInstallEnvironment {
        AutomaticInstallEnvironment.current(hasUnsavedEditors: openEditors.contains(where: \.isDirty))
    }

    public func updaterDidChange() {
        notify(.activity)
    }
}
