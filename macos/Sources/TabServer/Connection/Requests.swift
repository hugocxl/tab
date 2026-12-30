import Foundation
import TabCore
import TabProtocol

extension ClientConnection {
    /// Routes a control request. Pings answer at once; Git, files and exec
    /// run concurrently; everything else runs in order on the worker.
    func request(_ id: RequestId, _ body: RequestBody) {
        do {
            try body.validate()
            try permit(body)
            try permitAgent(body)
        } catch {
            reply(id, .error(errorReply(error)))
            return
        }
        switch body {
        case .ping:
            reply(id, .pong)
        case .hello:
            reply(id, .error(ErrorReply(code: .badRequest, message: "The connection already said hello")))
        case .unknown:
            reply(id, .error(errorReply(ServiceError.unsupportedRequest)))
        case .authenticate, .pair:
            reply(id, .error(ErrorReply(code: .badRequest,
                                        message: "Authentication is only the first request of a phone's connection")))
        case .git(let request):
            guard let git = server.services.git else { return unavailable(id, "Git") }
            let client = self.client.id
            Task { [self] in
                reply(id, await asyncResult { .git(try await git.handle(request, client: client)) })
            }
        case .files(let request):
            guard let files = server.services.files else { return unavailable(id, "Files") }
            let client = self.client
            // Only the person's own desktop app on this Mac may browse outside a repository.
            let allowCustomRoot = origin == .local && agent == nil && client.kind == .desktop
            Task { [self] in
                reply(id, await asyncResult {
                    .files(try await files.handle(request, client: client.id, allowCustomRoot: allowCustomRoot))
                })
            }
        case .agentAttachment(let request):
            Task { [self] in
                reply(id, await asyncResult { .agentAttachment(try await server.agents.attachment(request)) })
            }
        case .agentCheckpoint(let request):
            Task { [self] in
                reply(id, await asyncResult { .agentCheckpoint(try await server.agents.checkpoint(request)) })
            }
        case .agentChat(let request):
            let caller = agent
            let viewer: (viewer: AgentContext.Viewer?, infrastructure: Infrastructure?) = caller == nil ? viewerContext() : (nil, nil)
            Task { [self] in
                switch request {
                case .send(let session, _, _, _, _, _, _), .submit(let session, _):
                    let server = server
                    try? await runBlocking { server.noteLaneDrift(session) }
                default: break
                }
                reply(id, await asyncResult {
                    .agentChat(try await server.agents.handle(request, caller: caller,
                                                              viewer: viewer.viewer,
                                                              infrastructure: viewer.infrastructure))
                })
            }
        case .agentConversation(let request):
            let caller = agent
            Task { [self] in
                reply(id, await asyncResult { .agentConversation(try await server.agents.conversation(request, caller: caller)) })
            }
        case .checkAgentProviders:
            Task { [self] in
                reply(id, await asyncResult { .agentProviders(await server.agentProviders.check()) })
            }
        case .probeAgentProvider(let provider):
            Task { [self] in
                reply(id, .agentProviderHealth(await server.agentProviders.probe(provider)))
            }
        case .agentModelCatalog(let request):
            Task { [self] in
                reply(id, await asyncResult { .agentModelCatalog(try await server.agentModelCatalog.handle(request)) })
            }
        case .agentUsageLimits(let request):
            Task { [self] in
                reply(id, .agentUsageLimits(await server.agentUsageLimits.handle(request)))
            }
        case .agentComposerContext(let request):
            Task { [self] in
                reply(id, await asyncResult { .agentComposerContext(try await server.agentComposerContext.catalog(request)) })
            }
        case .agentHistory(let request):
            Task { [self] in
                reply(id, await asyncResult {
                    let directory = try server.agentDirectory(request.repository)
                    let open = server.agents.openProviderSessions()
                    let history = server.agentHistory
                    let settings = server.agentProviders.settings
                    var reply = try await runBlocking { history.list(settings, directory: directory, excluding: open) }
                    reply.conversations = server.agents.savedConversations(repository: request.repository)
                    return .agentHistory(reply)
                })
            }
        case .importAgentHistory(let asked):
            guard agent == nil else {
                return reply(id, .error(errorReply(ServiceError(.unauthorized, "Only the user can continue a conversation from history."))))
            }
            Task { [self] in
                let settings = server.agentProviders.settings
                let request = AgentHistoryImport(session: asked.session, repository: asked.repository, provider: asked.provider,
                    providerSession: asked.providerSession,
                    providerID: AgentHistory.source(asked.providerID, kind: asked.provider, settings: settings)?.id)
                let history = server.agentHistory.of(request.providerID, kind: request.provider, settings: settings)
                reply(id, await asyncResult {
                    .agentChat(try await server.agents.importHistory(request) { directory in
                        try history.transcript(provider: request.provider, session: request.providerSession, directory: directory)
                    })
                })
            }
        case .exec(let request):
            do {
                let root = try server.repositoryPath(request.repository)
                try jobs.start(request, root: root, agent: agent, disconnected: { [weak self] in self?.isClosed ?? true }) {
                    [weak self] result in
                    self?.reply(id, result.map { ReplyBody.exec($0) })
                }
            } catch {
                reply(id, .error(errorReply(error)))
            }
        case .cancelExec(let job):
            jobs.cancel(job)
            reply(id, .execCancelled)
        case .automation(let request):
            // A scheduled prompt runs with the user's access, so agents may only look.
            if agent != nil, request != .list {
                return reply(id, .error(errorReply(ServiceError(.unauthorized, "Only the user can schedule or run automations."))))
            }
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                do {
                    reply(id, .automation(try server.automations.handle(request)))
                } catch {
                    reply(id, .error(errorReply(error)))
                }
            }
        case .project(let request):
            let caller = agent
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                do {
                    reply(id, .project(try server.project(request, caller: caller)))
                } catch {
                    reply(id, .error(errorReply(error)))
                }
            }
        case .openTunnel(let host, let port):
            tunnels.open(host: host, port: port, channel: { [weak self] in self?.reserveChannel() ?? ChannelId(0) }) {
                [weak self] body in self?.reply(id, body)
            }
        case .closeTunnel(let channel):
            tunnels.close(channel)
            reply(id, .tunnelClosed)
        case .listSimulators, .simulatorAction, .attachSimulator, .detachSimulator, .simulatorScreenshot, .simulatorDrive:
            guard let simulators = server.simulators else { return unavailable(id, "Simulators") }
            simulator(id, body, simulators)
        default:
            worker.async { [self] in
                guard !isClosed else { return }
                do {
                    if let body = try ordered(id, body) { reply(id, body) }
                } catch {
                    reply(id, .error(errorReply(error)))
                }
            }
        }
    }

    private func simulator(_ id: RequestId, _ body: RequestBody, _ simulators: SimulatorService) {
        if case .attachSimulator(let request) = body {
            Task { [self] in
                do {
                    let stream = try await simulators.attach(request, channel: reserveChannel(), connection: self)
                    reply(id, .simulatorAttached(stream))
                    simulators.begin(stream.channel, connection: self)
                } catch {
                    reply(id, .error(errorReply(error)))
                }
            }
            return
        }
        Task { [self] in
            reply(id, await asyncResult {
                switch body {
                case .listSimulators:
                    return .simulators(await simulators.list())
                case .simulatorAction(let simulator, let action):
                    return .simulatorSettings(try await simulators.perform(action, on: simulator))
                case .simulatorScreenshot(let simulator):
                    return .simulatorScreenshot(png: try await simulators.screenshot(simulator))
                case .simulatorDrive(let simulator, let drive):
                    return .simulatorDriven(try await simulators.drive(drive, on: simulator))
                case .detachSimulator(let channel):
                    simulators.detach(channel, connection: self)
                    return .simulatorDetached
                default:
                    throw ServiceError(.badRequest, "Unexpected request")
                }
            })
        }
    }

    private func unavailable(_ id: RequestId, _ service: String) {
        reply(id, .error(ErrorReply(code: .unsupported, message: "\(service) is not available on this server")))
    }

    /// Phones can reach a shell already, so the limits guard the server's
    /// lifecycle, settings, commands, tunnels and access management, not data.
    /// Only what the iPhone and iPad app sends is allowed; anything new is refused
    /// until it is added here on purpose.
    func permit(_ body: RequestBody) throws {
        guard case .mobile = origin else { return }
        guard Self.mobileMayRequest(body) else { throw ServiceError(.unauthorized, "Not available to paired devices") }
    }

    /// The requests a paired phone may send.
    static func mobileMayRequest(_ body: RequestBody) -> Bool {
        switch body {
        // Answered, or refused with their own error, before they reach a service.
        case .hello, .ping, .authenticate, .pair, .unknown:
            return true
        case .identifyClient(let kind):
            return kind == .mobile
        // Agents
        case .agentModelCatalog, .agentUsageLimits, .agentAttachment, .agentCheckpoint, .agentChat, .agentConversation,
             .agentComposerContext, .agentHistory, .importAgentHistory, .readAgentProviders, .checkAgentProviders,
             .maintainAgentProvider:
            return true
        case .automation(let request):
            return request == .list
        case .project:
            return true
        // Sessions
        case .listSessions, .createSession, .attach, .attachWithoutResize, .detach, .endSession, .closeSession,
             .discardSession, .readSavedScreen, .historyPage, .savedHistoryPage, .searchHistory, .clearScreen,
             .setTerminalColors, .syncSessionReferences, .cancelCreation, .writeInput, .upload:
            return true
        // Catalog, tabs, Git and files
        case .readCatalog, .listRepositorySessions, .listFolders, .readTabs, .mutateTabs, .git, .files:
            return true
        case .mutateRepository(let intent):
            if case .setRunsSettingsCommands = intent.mutation { return false }
            return true
        // Activity and push
        case .readActivity, .acknowledgeActivity, .claimActivity, .registerPush:
            return true
        // Simulators the phone shows; driving them is for agents.
        case .listSimulators, .simulatorAction, .attachSimulator, .detachSimulator, .simulatorScreenshot:
            return true
        case .closeTunnel:
            return true
        case .reportAgentState, .readServerSettings, .writeServerSettings, .describeInfrastructure, .writeAgentProviders,
             .probeAgentProvider, .stopServer, .stopServerIfIdle, .restartServer, .restartServerKeepingTerminals,
             .exec, .cancelExec, .readRemoteAccess, .writeRemoteAccess, .startPairing, .cancelPairing, .revokeDevice,
             .openTunnel, .simulatorDrive:
            return false
        }
    }

    /// What an agent running `tab` may not do, whatever its access: change how the server
    /// runs, its providers, mobile access or repository settings commands, reach other hosts
    /// through tunnels, or change files behind its own tools' protected-path checks. Running
    /// commands, and ending terminals it didn't start, takes Full access.
    func permitAgent(_ body: RequestBody) throws {
        guard let agent else { return }
        guard Self.agentMayRequest(body) else {
            throw ServiceError(.unauthorized, "Only the user can do that. Ask them to do it in Tab.")
        }
        switch body {
        case .exec:
            guard server.agents.mayType(agent, into: nil) else {
                throw ServiceError(.unauthorized, "An agent short of Full access can't run commands through Tab. Ask the user to run it, or start a terminal of your own with tab session new.")
            }
        case .endSession(let session), .closeSession(let session, _), .discardSession(let session):
            let allowed = server.owner(session).map { mayType(into: $0) } ?? server.agents.mayType(agent, into: nil)
            guard allowed else {
                throw ServiceError(.unauthorized, "An agent short of Full access ends only terminals it started.")
            }
        default:
            break
        }
    }

    /// Whether an agent may send `body` at all; see `permitAgent`.
    static func agentMayRequest(_ body: RequestBody) -> Bool {
        switch body {
        case .writeServerSettings, .describeInfrastructure, .writeAgentProviders, .maintainAgentProvider,
             .probeAgentProvider, .writeRemoteAccess, .readRemoteAccess, .startPairing, .cancelPairing, .revokeDevice,
             .registerPush, .stopServer, .stopServerIfIdle, .restartServer, .restartServerKeepingTerminals, .openTunnel:
            return false
        case .mutateRepository(let intent):
            switch intent.mutation {
            case .setRunsSettingsCommands, .delete: return false
            default: return true
            }
        case .files(let request):
            switch request.action {
            case .write, .writeBytes, .mkdir, .rename, .move, .delete: return false
            default: return true
            }
        default:
            return true
        }
    }

    /// Handles a request on the worker. `nil` means the reply comes later.
    private func ordered(_ id: RequestId, _ body: RequestBody) throws -> ReplyBody? {
        switch body {
        // Sessions
        case .listSessions:
            return .sessions(server.liveSessions())
        case .createSession(let request):
            return .sessionCreated(try server.createSession(request, requester: self))
        case .attach(let session, let size):
            try attach(server.attachable(session, requester: self), size: size, request: id)
            return nil
        case .attachWithoutResize(let session):
            try attach(server.attachable(session, requester: self), size: nil, request: id)
            return nil
        case .detach(let channel):
            try detach(channel)
            return .detached
        case .endSession(let session):
            guard let owner = server.owner(session) else { throw ServiceError.unknownSession(session) }
            owner.end(.ended) { [weak self] _ in self?.reply(id, .sessionEnded) }
            return nil
        case .closeSession(let session, let operation):
            try server.closeSession(session, operation: operation, requester: self)
            return .sessionClosed
        case .discardSession(let session):
            try server.discard(session)
            return .sessionDiscarded
        case .cancelCreation(let operation):
            try server.cancelCreation(operation)
            return .creationCancelled
        case .readSavedScreen(let session):
            return .savedScreen(try server.archive.readScreen(session))
        case .historyPage(let channel, let before, let maxRows):
            try owner(of: channel).historyPage(before: before, maxRows: maxRows) { [weak self] result in
                self?.reply(id, result.map { ReplyBody.historyPage($0) })
            }
            return nil
        case .savedHistoryPage(let session, let before, let maxRows):
            return .historyPage(try server.archive.historyPage(session, before: before, maxRows: maxRows))
        case .searchHistory(.live(let channel), let query, let ignoreCase, let before, let maxResults):
            try owner(of: channel).search(query: query, ignoreCase: ignoreCase, before: before,
                                          maxResults: maxResults) { [weak self] result in
                self?.reply(id, result.map { ReplyBody.searchPage($0) })
            }
            return nil
        case .searchHistory(.saved(let session), let query, let ignoreCase, let before, let maxResults):
            return .searchPage(try server.archive.search(session, query: query, ignoreCase: ignoreCase,
                                                         before: before, maxResults: maxResults))
        case .clearScreen(let channel):
            try owner(of: channel).clearScreen { [weak self] error in
                self?.reply(id, error.map { .error(errorReply($0)) } ?? .screenCleared)
            }
            return nil
        case .setTerminalColors(let colors):
            setColors(colors)
            return .terminalColorsSet
        case .syncSessionReferences(let owner, let revision, let sessions):
            server.syncReferences(requester: self, owner: owner, revision: revision, sessions: sessions)
            return .sessionReferencesSynced
        case .reportAgentState(let report):
            guard let owner = server.owner(report.session) else { throw ServiceError.unknownSession(report.session) }
            owner.reportAgent(report.provider, state: report.state)
            return .agentStateReported
        case .identifyClient(let kind):
            guard kind.isKnown else { throw ServiceError(.unsupported, "This server doesn't know the client kind") }
            return .clientIdentified(setKind(kind))
        case .writeInput(let session, let bytes):
            guard let owner = server.owner(session) else { throw ServiceError.unknownSession(session) }
            guard mayType(into: owner) else {
                throw ServiceError(.unauthorized, "An agent short of Full access types only into terminals it started. Ask the user to run it, or start a terminal of your own with tab session new.")
            }
            owner.writeInput(bytes) { [weak self] error in
                let failure = error.map { ServiceError(.badRequest, "The terminal didn't take the input: \($0)") }
                self?.reply(id, failure.map { .error(errorReply($0)) } ?? .inputWritten)
            }
            return nil

        // Catalog
        case .readCatalog(let after, let revision):
            watchCatalog()
            return .catalog(try server.catalog.page(after: after, revision: revision))
        case .mutateRepository(let intent):
            return .repositoryMutated(revision: try server.mutateRepository(intent))
        case .listRepositorySessions(let repository, let after, let revision):
            watchCatalog()
            return .repositorySessions(try server.repositorySessions(repository, after: after, revision: revision,
                                                                     requester: self))
        case .listFolders(let path):
            return .folders(try Folders.list(path))

        // Tabs
        case .readTabs:
            watchTabs()
            return .tabs(server.tabs.snapshot())
        case .mutateTabs(let intent):
            return .tabsMutated(revision: try server.mutateTabs(intent))

        // Server
        case .readServerSettings:
            return .serverSettings(server.settings.settings)
        case .writeServerSettings(let settings):
            try server.settings.write(settings)
            return .serverSettingsWritten
        case .describeInfrastructure(let infrastructure):
            setInfrastructure(infrastructure)
            try server.infrastructure.write(infrastructure)
            return .infrastructureDescribed
        case .readAgentProviders:
            var state = server.agentProviders.refreshingState()
            // An agent asking which providers exist never reads the person's keys.
            if agent != nil { state.settings = state.settings.redactedForAgent() }
            return .agentProviders(state)
        case .writeAgentProviders(let settings):
            return .agentProviders(try server.agentProviders.write(settings))
        case let .maintainAgentProvider(id, action):
            return .agentProviders(try server.agentProviders.maintain(id, action: action))
        case .stopServer(let force):
            return server.requestStop(force: force)
        case .stopServerIfIdle:
            return server.requestStopIfIdle()
        case .restartServer:
            return server.requestRestart()
        case .restartServerKeepingTerminals(let onlyWhenIdle):
            return try server.requestRestartKeepingTerminals(onlyWhenIdle: onlyWhenIdle)

        // Uploads and activity
        case .upload(let chunk):
            guard server.catalog.record(chunk.session) != nil else { throw ServiceError.unknownSession(chunk.session) }
            return .uploaded(try server.uploads.receive(chunk))
        case .readActivity:
            watchActivity()
            return .activity(server.activity.snapshot())
        case .acknowledgeActivity(let ids):
            server.activity.acknowledge(ids)
            return .activityAcknowledged
        case .claimActivity(let ids):
            return .activityClaimed(server.claimActivity(ids, requester: self))

        // Mobile access
        case .readRemoteAccess:
            return .remoteAccess(try remote().state())
        case .writeRemoteAccess(let settings):
            let remote = try remote()
            try remote.write(settings)
            return .remoteAccess(remote.state())
        case .startPairing(let hosts):
            let offer = try remote().startPairing(hosts: hosts)
            lock.withLock { pairingCode = offer.invite.code }
            return .pairing(offer)
        case .cancelPairing:
            let remote = try remote()
            remote.cancelPairing()
            return .remoteAccess(remote.state())
        case .revokeDevice(let device):
            let remote = try remote()
            try remote.revoke(device)
            return .remoteAccess(remote.state())
        case .registerPush(let registration):
            guard let device else { throw ServiceError(.unauthorized, "Only paired phones receive push notifications") }
            try remote().registerPush(registration, for: device)
            return .pushRegistered

        case .hello, .ping, .unknown, .authenticate, .pair, .git, .files, .exec, .cancelExec, .agentChat, .agentConversation, .agentCheckpoint, .agentAttachment,
             .agentComposerContext, .agentModelCatalog, .agentUsageLimits, .checkAgentProviders, .probeAgentProvider, .agentHistory, .importAgentHistory, .openTunnel, .closeTunnel, .listSimulators, .simulatorAction, .attachSimulator,
             .detachSimulator, .simulatorScreenshot, .simulatorDrive, .automation, .project:
            throw ServiceError(.badRequest, "Unexpected request")
        }
    }

    private func remote() throws -> RemoteAccessProtocol {
        guard let remote = server.services.remote else {
            throw ServiceError(.unsupported, "Mobile access is not available on this server")
        }
        return remote
    }
}

/// Folder names in a directory, for remote repository pickers.
enum Folders {
    static func list(_ path: ServerPath) throws -> [ServerPath] {
        guard path.isDirectory else { throw ServiceError(.badPath, "\(path.rawValue) is not a folder") }
        let url = path.url
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [])
        } catch {
            throw ServiceError(.badPath, "\(path.rawValue) can't be read: \(error.localizedDescription)")
        }
        var names: [String] = []
        var bytes = 0
        for entry in entries {
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            let name = entry.lastPathComponent
            guard !name.isEmpty, name != ".", name != "..", !name.contains("\0") else { continue }
            bytes += name.utf8.count
            guard names.count < Limits.maxFileEntries, bytes <= Limits.maxFilePathBytes else { break }
            names.append(name)
        }
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }.map { ServerPath($0) }
    }
}

private func asyncResult(_ body: () async throws -> ReplyBody) async -> Result<ReplyBody, Error> {
    do {
        return .success(try await body())
    } catch {
        return .failure(error)
    }
}
