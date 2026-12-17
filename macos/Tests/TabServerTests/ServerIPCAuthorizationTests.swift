import Foundation
import TabCore
import TabProtocol
import XCTest
@testable import TabServer

/// What a paired phone and an agent running `tab` may ask of the server: the phone only
/// what the iOS app sends, an agent nothing that changes how the server runs, its
/// providers, mobile access, tunnels or files behind its own tools' checks.
final class ServerIPCAuthorizationTests: XCTestCase {
    /// Records what the connection says about custom roots, answering every request.
    private final class RecordingFiles: FilesServiceProtocol, @unchecked Sendable {
        let lock = NSLock()
        var allowed: [Bool] = []

        func handle(_ request: FilesRequest, client: ClientId) async throws -> FilesReply {
            try await handle(request, client: client, allowCustomRoot: false)
        }

        func handle(_ request: FilesRequest, client: ClientId, allowCustomRoot: Bool) async throws -> FilesReply {
            lock.withLock { allowed.append(allowCustomRoot) }
            return .done
        }

        func clientDisconnected(_ client: ClientId) {}
    }

    /// A process that stands for an agent's `tab`: its PID is registered as running under
    /// a conversation, like a command an agent started.
    private func agentProcess() throws -> (Process, SessionId) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        let agent = SessionId()
        AgentCallers.shared.register(process.processIdentifier, agent: agent)
        addTeardownBlock {
            AgentCallers.shared.unregister(process.processIdentifier, agent: agent)
            process.terminate()
            process.waitUntilExit()
        }
        return (process, agent)
    }

    /// A local connection whose peer is `pid`, saying hello as `kind`.
    private func connect(_ server: CoreTestServer, peer: pid_t?, kind: ClientKind) throws -> CoreTestClient {
        let (serverSide, clientSide) = try FileDescriptorStream.socketPair()
        server.server.serve(serverSide, origin: .local, peer: peer)
        let client = CoreTestClient(stream: clientSide)
        try client.hello(kind: kind, clientId: nil)
        return client
    }

    // MARK: Agents

    func testAnAgentCantManageTheServerEvenClaimingToBeTheApp() throws {
        let server = try CoreTestServer()
        let (process, _) = try agentProcess()
        // It says it is the desktop app; the peer check finds the agent anyway.
        let agent = try connect(server, peer: process.processIdentifier, kind: .desktop)
        let home = try agent.home()

        let refused: [RequestBody] = [
            .stopServer(force: true), .stopServerIfIdle, .restartServer, .restartServerKeepingTerminals(onlyWhenIdle: false),
            .writeServerSettings(ServerSettingsDoc()), .describeInfrastructure(Infrastructure(computers: [])),
            .writeAgentProviders(AgentProviderSettings(providers: [])),
            .maintainAgentProvider(id: "claude", action: .install),
            .probeAgentProvider(AgentProviderConfig.builtIn(.claude)),
            .readRemoteAccess, .writeRemoteAccess(RemoteAccessSettings()), .startPairing(hosts: []), .cancelPairing,
            .revokeDevice(DeviceId()), .openTunnel(host: "127.0.0.1", port: 80),
            .mutateRepository(RepositoryIntent(mutation: .setRunsSettingsCommands(repository: home, enabled: true))),
            .mutateRepository(RepositoryIntent(mutation: .delete(home))),
            .files(FilesRequest(repository: home, action: .write(path: "x", content: "y"))),
            .files(FilesRequest(repository: home, action: .writeBytes(path: "x", bytes: Data()))),
            .files(FilesRequest(repository: home, action: .mkdir("x"))),
            .files(FilesRequest(repository: home, action: .rename(path: "x", name: "y"))),
            .files(FilesRequest(repository: home, action: .move(paths: ["x"], into: "y"))),
            .files(FilesRequest(repository: home, action: .delete(["x"]))),
            // Short of Full access, no commands.
            .exec(ExecRequest(job: 1, repository: home, argv: ["/bin/echo", "hi"])),
        ]
        for body in refused {
            XCTAssertEqual(try agent.request(body).errorCode, .unauthorized, "\(body)")
        }
        XCTAssertNotNil(server.runner, "the server still runs")
        XCTAssertEqual(try agent.request(.ping), .pong, "it may still use the server")
        XCTAssertEqual(try server.connect().request(.stopServerIfIdle), .serverStopping, "the user may stop it")
    }

    func testAnAgentEndsOnlyTerminalsItStarted() throws {
        let server = try CoreTestServer()
        let user = try server.connect()
        let home = try user.home()
        let mine = try user.createSession(repository: home, directory: server.root.path)
        let (process, _) = try agentProcess()
        let agent = try connect(server, peer: process.processIdentifier, kind: .cli)
        XCTAssertEqual(try agent.request(.endSession(mine.id)).errorCode, .unauthorized)
        XCTAssertEqual(try agent.request(.closeSession(session: mine.id, operation: OperationId())).errorCode, .unauthorized)
        XCTAssertEqual(try agent.request(.discardSession(mine.id)).errorCode, .unauthorized)
        XCTAssertTrue(try user.sessions().contains { $0.id == mine.id }, "the user's terminal still runs")
        XCTAssertEqual(try user.request(.endSession(mine.id)), .sessionEnded)
    }

    func testAnAgentReadsProvidersWithoutTheirSecrets() throws {
        let server = try CoreTestServer()
        var config = AgentProviderConfig.builtIn(.claude)
        config.environment = [AgentProviderVariable(name: "ANTHROPIC_API_KEY", value: "sk-ant-api03-secretsecretsecret")]
        config.arguments = ["--api-key", "hunter2"]
        guard case .agentProviders = try server.connect().request(.writeAgentProviders(AgentProviderSettings(providers: [config])))
        else { return XCTFail("the user saves providers") }

        guard case .agentProviders(let seenByUser) = try server.connect().request(.readAgentProviders) else {
            return XCTFail("expected providers")
        }
        XCTAssertEqual(seenByUser.settings.providers.first { $0.id == config.id }?.environment.first?.value,
                       "sk-ant-api03-secretsecretsecret", "the user sees their own settings")

        let (process, _) = try agentProcess()
        let agent = try connect(server, peer: process.processIdentifier, kind: .cli)
        guard case .agentProviders(let seenByAgent) = try agent.request(.readAgentProviders) else {
            return XCTFail("expected providers")
        }
        let encoded = String(decoding: try JSONEncoder().encode(seenByAgent), as: UTF8.self)
        XCTAssertFalse(encoded.contains("secretsecret"))
        XCTAssertFalse(encoded.contains("hunter2"))
        XCTAssertEqual(seenByAgent.settings.providers.first { $0.id == config.id }?.environment.first?.value,
                       AgentRedaction.placeholder)
    }

    func testOnlyTheUsersDesktopAppMayBrowseOutsideARepository() throws {
        let files = RecordingFiles()
        let server = try CoreTestServer(services: ServerServices(files: files))
        let request = { (home: RepositoryId) in RequestBody.files(FilesRequest(repository: home, root: "/", action: .list("."))) }

        let desktop = try server.connect(kind: .desktop)
        XCTAssertEqual(try desktop.request(request(try desktop.home())), .files(.done))
        let cli = try server.connect(kind: .cli)
        XCTAssertEqual(try cli.request(request(try cli.home())), .files(.done))
        let (serverSide, phoneSide) = try FileDescriptorStream.socketPair()
        server.server.accept(stream: serverSide, origin: .mobile(DeviceId()))
        let phone = CoreTestClient(stream: phoneSide)
        XCTAssertEqual(try phone.request(request(try phone.home())), .files(.done))
        let (process, _) = try agentProcess()
        let agent = try connect(server, peer: process.processIdentifier, kind: .desktop)
        XCTAssertEqual(try agent.request(request(try agent.home())), .files(.done))

        XCTAssertEqual(files.lock.withLock { files.allowed }, [true, false, false, false],
                       "only the desktop app on this Mac, never the CLI, a phone or an agent")
    }

    func testWhatAgentsMayNeverSend() {
        let home = RepositoryId()
        XCTAssertFalse(ClientConnection.agentMayRequest(.writeServerSettings(ServerSettingsDoc())))
        XCTAssertFalse(ClientConnection.agentMayRequest(.openTunnel(host: "localhost", port: 3000)))
        XCTAssertFalse(ClientConnection.agentMayRequest(.registerPush(nil)))
        XCTAssertTrue(ClientConnection.agentMayRequest(.files(FilesRequest(repository: home, action: .read("a")))))
        XCTAssertTrue(ClientConnection.agentMayRequest(.files(FilesRequest(repository: home, action: .list(".")))))
        XCTAssertTrue(ClientConnection.agentMayRequest(.mutateRepository(RepositoryIntent(mutation: .rename(repository: home, name: "x")))))
        XCTAssertTrue(ClientConnection.agentMayRequest(.readAgentProviders), "read, redacted")
        XCTAssertTrue(ClientConnection.agentMayRequest(.listSessions))
    }

    // MARK: Phones

    func testAPhoneMaySendOnlyWhatTheAppSends() throws {
        let server = try CoreTestServer()
        let (serverSide, phoneSide) = try FileDescriptorStream.socketPair()
        server.server.accept(stream: serverSide, origin: .mobile(DeviceId()))
        let phone = CoreTestClient(stream: phoneSide)
        let home = try phone.home()

        let refused: [RequestBody] = [
            .writeAgentProviders(AgentProviderSettings(providers: [])),
            .probeAgentProvider(AgentProviderConfig.builtIn(.claude)),
            .automation(.remove(id: "nightly")), .automation(.run(id: "nightly")),
            .openTunnel(host: "169.254.169.254", port: 80),
            .mutateRepository(RepositoryIntent(mutation: .setRunsSettingsCommands(repository: home, enabled: true))),
            .stopServerIfIdle, .restartServerKeepingTerminals(onlyWhenIdle: true), .readServerSettings,
            .cancelExec(job: 1), .writeRemoteAccess(RemoteAccessSettings()), .startPairing(hosts: []), .cancelPairing,
            .revokeDevice(DeviceId()), .identifyClient(.desktop), .reportAgentState(AgentStateReport(
                session: SessionId(), provider: .claude, state: .working)),
        ]
        for body in refused {
            XCTAssertEqual(try phone.request(body).errorCode, .unauthorized, "\(body)")
        }
        XCTAssertEqual(try phone.request(.automation(.list)), .automation(.automations([])))
        XCTAssertEqual(try phone.request(.identifyClient(.mobile)).errorCode, nil)
        XCTAssertNotEqual(try phone.request(.readTabs).errorCode, .unauthorized)
    }

    func testThePhoneAllowlistCoversWhatTheAppSends() {
        let home = RepositoryId()
        let session = SessionId()
        // What the iPhone and iPad app sends, from TabMobileKit and the shared client.
        let sent: [RequestBody] = [
            .ping, .listSessions, .createSession(CreateSession(repository: home, directory: "/", size: Size(cols: 80, rows: 24))),
            .attach(session: session, size: Size(cols: 80, rows: 24)), .detach(ChannelId(1)),
            .historyPage(channel: ChannelId(1), before: nil, maxRows: 10),
            .searchHistory(source: .live(ChannelId(1)), query: "x", ignoreCase: true, before: nil, maxResults: 1),
            .setTerminalColors(TerminalColors(foreground: RGB(1, 2, 3), background: RGB(4, 5, 6), cursor: RGB(7, 8, 9), ansi: [])), .syncSessionReferences(owner: nil, revision: 1, sessions: []),
            .readCatalog(after: nil, revision: nil), .listRepositorySessions(repository: home, after: nil, revision: nil),
            .mutateRepository(RepositoryIntent(mutation: .rename(repository: home, name: "x"))),
            .mutateRepository(RepositoryIntent(mutation: .delete(home))),
            .mutateRepository(RepositoryIntent(mutation: .pruneWorktree(home))),
            .listFolders("/"), .readTabs, .git(GitRequest(repository: home, action: .summary)),
            .files(FilesRequest(repository: home, action: .list("."))), .readAgentProviders, .checkAgentProviders,
            .maintainAgentProvider(id: "claude", action: .update), .readActivity, .acknowledgeActivity([1]),
            .registerPush(nil), .automation(.list), .listSimulators, .closeTunnel(ChannelId(1)),
            .identifyClient(.mobile),
        ]
        for body in sent {
            XCTAssertTrue(ClientConnection.mobileMayRequest(body), "\(body)")
        }
        XCTAssertFalse(ClientConnection.mobileMayRequest(.exec(ExecRequest(job: 1, repository: home, argv: ["/bin/ls"]))))
        XCTAssertFalse(ClientConnection.mobileMayRequest(.simulatorDrive(simulator: SimulatorRef(platform: .iOS, id: "x"), drive: SimulatorDrive())))
    }
}
