import Foundation
import TabCore
import TabProtocol

/// Coordinated projects: a managed folder (`CoordinatedProjectStore`), a catalog entry of
/// kind `.coordinated`, a coordinator conversation shown in the project's one tab, and the
/// threads started under it.
extension Server {
    /// Answers a `CoordinatedProjectRequest`. `caller` is the agent conversation asking, nil
    /// for the user. Blocks while agents start; call it off the connection's worker.
    func coordinatedProject(_ request: CoordinatedProjectRequest, caller: SessionId?) throws -> CoordinatedProjectReply {
        switch request {
        case .create(let create):
            try userOnly(caller, "create projects")
            return try createCoordinatedProject(create)
        case .list:
            let projects = catalog.projects().filter(\.isCoordinated).map(\.id)
            return .list(projects.compactMap { try? coordinatedProjects.snapshot($0) })
        case .read(let project):
            try coordinatedDescriptor(project)
            return .snapshot(try coordinatedProjects.snapshot(project))
        case .update(let update):
            try userOnly(caller, "change a project's settings")
            return .snapshot(try updateCoordinatedProject(update))
        case .delete(let project):
            try userOnly(caller, "delete projects")
            try coordinatedDescriptor(project)
            _ = try mutateProject(ProjectIntent(mutation: .delete(project)))
            try coordinatedProjects.remove(project)
            return .deleted(project)
        case .listThreads(let project):
            try coordinatedDescriptor(project)
            return .threads(coordinatedThreads(project))
        case .createThread(let thread):
            return .thread(try createCoordinatedThread(thread, caller: caller))
        case .readFile(let project, let kind, let name):
            try coordinatedDescriptor(project)
            return .fileContent(name: name, data: try coordinatedProjects.read(project, kind: kind, name: name))
        case .writeMemory(let project, let name, let content):
            try coordinatedDescriptor(project)
            try coordinatedProjects.writeMemory(project, name: name, content: content)
            return .snapshot(try coordinatedProjects.snapshot(project))
        case .deleteFile(let project, let kind, let name):
            try coordinatedDescriptor(project)
            try coordinatedProjects.delete(project, kind: kind, name: name)
            return .snapshot(try coordinatedProjects.snapshot(project))
        case .uploadContextFile(let project, let name, let data):
            try coordinatedDescriptor(project)
            try coordinatedProjects.addContextFile(project, name: name, data: data)
            return .snapshot(try coordinatedProjects.snapshot(project))
        case .importContextUpload(let project, let uploadPath, let name):
            try coordinatedDescriptor(project)
            try coordinatedProjects.importContextFile(project, from: try uploadedFile(uploadPath), name: name)
            return .snapshot(try coordinatedProjects.snapshot(project))
        }
    }

    /// What agents in a coordinated project are told of it, read from its folder now.
    static func coordinatedContext(_ store: CoordinatedProjectStore, project: ProjectDescriptor,
                                   session: SessionId) -> AgentContext.Project.Kind? {
        guard project.isCoordinated, let snapshot = try? store.snapshot(project.id) else { return nil }
        return .coordinated(AgentContext.Project.Coordinated(
            isCoordinator: session == snapshot.config.coordinatorSession, description: snapshot.config.description,
            instructions: snapshot.config.instructions, memory: snapshot.memory,
            memoryFiles: snapshot.memoryFiles.map(\.name), contextFiles: snapshot.contextFiles.map(\.name)))
    }

    // MARK: Projects

    private func createCoordinatedProject(_ create: CoordinatedProjectCreate) throws -> CoordinatedProjectReply {
        let id = ProjectId()
        let name = create.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = Date()
        var config = CoordinatedProjectConfig(
            project: id, name: name, icon: create.icon, description: create.description, instructions: create.instructions,
            coordinatorProvider: create.coordinatorProvider, coordinatorProviderID: create.coordinatorProviderID,
            coordinatorModel: create.coordinatorModel, coordinatorEffort: create.coordinatorEffort,
            threadProvider: create.threadProvider, threadProviderID: create.threadProviderID, threadModel: create.threadModel,
            threadEffort: create.threadEffort, autoContinueOnReset: create.autoContinueOnReset, createdAt: now, updatedAt: now)
        let folder = try coordinatedProjects.create(config)
        let descriptor = ProjectDescriptor(id: id, directory: ServerPath(folder.path), name: name, kind: .coordinated)
        do {
            _ = try mutateProject(ProjectIntent(mutation: .create(descriptor)))
        } catch {
            try? coordinatedProjects.remove(id)
            throw error
        }
        do {
            let (provider, providerID) = resolveProvider(create.coordinatorProvider, create.coordinatorProviderID)
            let start = AgentProjectStart(project: id, provider: provider, providerID: providerID,
                                          model: create.coordinatorModel, effort: create.coordinatorEffort,
                                          autoResume: create.autoContinueOnReset)
            let agents = self.agents
            try Self.wait { _ = try await agents.start(start) }
            config = try coordinatedProjects.update(id) {
                $0.coordinatorSession = start.session
                $0.coordinatorProvider = provider
                $0.coordinatorProviderID = providerID
            }
            let pane = Pane(content: .agent(session: start.session, provider: provider))
            _ = try mutateTabs(TabIntent(mutation: .createTab(project: id, tab: Tab(pane: pane), after: nil)))
        } catch {
            ServerLog.error("coordinated project \(id) not created: \(error)")
            _ = try? mutateProject(ProjectIntent(mutation: .delete(id)))
            try? coordinatedProjects.remove(id)
            throw error
        }
        ServerLog.info("coordinated project \(id) created with coordinator \(config.coordinatorSession?.description ?? "none")")
        return .created(project: (try? catalog.project(id)) ?? descriptor, snapshot: try coordinatedProjects.snapshot(id))
    }

    private func updateCoordinatedProject(_ update: CoordinatedProjectUpdate) throws -> CoordinatedProjectSnapshot {
        let project = update.project
        try coordinatedDescriptor(project)
        let before = try coordinatedProjects.config(project)
        let after = try coordinatedProjects.update(project) { config in
            if let name = update.name { config.name = name.trimmingCharacters(in: .whitespacesAndNewlines) }
            if update.clearIcon { config.icon = nil } else if let icon = update.icon { config.icon = icon }
            if let description = update.description { config.description = description }
            if let instructions = update.instructions { config.instructions = instructions }
            if let provider = update.coordinatorProvider { config.coordinatorProvider = provider }
            if let id = update.coordinatorProviderID { config.coordinatorProviderID = id }
            if update.clearCoordinatorModel {
                config.coordinatorModel = nil
                config.coordinatorEffort = nil
            } else {
                if let model = update.coordinatorModel { config.coordinatorModel = model }
                if let effort = update.coordinatorEffort { config.coordinatorEffort = effort }
            }
            if let provider = update.threadProvider { config.threadProvider = provider }
            if let id = update.threadProviderID { config.threadProviderID = id }
            if update.clearThreadModel {
                config.threadModel = nil
                config.threadEffort = nil
            } else {
                if let model = update.threadModel { config.threadModel = model }
                if let effort = update.threadEffort { config.threadEffort = effort }
            }
            if let auto = update.autoContinueOnReset { config.autoContinueOnReset = auto }
            if let archived = update.archived { config.archived = archived }
        }
        if after.name != before.name {
            _ = try mutateProject(ProjectIntent(mutation: .rename(project: project, name: after.name)))
        }
        if after.autoContinueOnReset != before.autoContinueOnReset, let session = after.coordinatorSession,
           agents.snapshot(session).map({ $0.status != .closed }) == true {
            let agents = self.agents
            let enabled = after.autoContinueOnReset
            do {
                try Self.wait { _ = try await agents.handle(.setAutoResume(session: session, enabled: enabled)) }
            } catch {
                ServerLog.error("coordinator \(session) auto-resume not changed: \(error)")
            }
        }
        return try coordinatedProjects.snapshot(project)
    }

    // MARK: Threads

    private func coordinatedThreads(_ project: ProjectId) -> [CoordinatedProjectThread] {
        let coordinator = (try? coordinatedProjects.config(project))?.coordinatorSession
        return agents.snapshots(project: project).filter { $0.session != coordinator }.map(Self.thread)
            .sorted { ($0.updatedAt ?? $0.createdAt ?? .distantPast) > ($1.updatedAt ?? $1.createdAt ?? .distantPast) }
    }

    static func thread(_ snapshot: AgentChatSnapshot) -> CoordinatedProjectThread {
        let first = snapshot.items.first { $0.kind == .user && !$0.isProviderTurn }?.text
            .split(whereSeparator: \.isNewline).first.map { String($0.prefix(CoordinatedProjectConfig.maxName)) }
        let title = [snapshot.providerTitle, first].compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? "Untitled thread"
        let turns = snapshot.turns ?? []
        let started = turns.last?.startedAt
        let updated = turns.last?.completedAt ?? started ?? snapshot.items.compactMap { $0.updatedAt ?? $0.createdAt }.max()
        let created = turns.first?.startedAt ?? snapshot.items.compactMap(\.createdAt).min()
        return CoordinatedProjectThread(id: snapshot.session, title: title, provider: snapshot.provider,
                                        providerID: snapshot.providerID, model: snapshot.model, status: snapshot.status,
                                        attention: snapshot.attention?.reason, note: snapshot.statusNote,
                                        startedAt: started, updatedAt: updated, createdAt: created, turnCount: turns.count)
    }

    private func createCoordinatedThread(_ thread: CoordinatedProjectThreadCreate, caller: SessionId?) throws -> AgentChatSnapshot {
        try coordinatedDescriptor(thread.project)
        let config = try coordinatedProjects.config(thread.project)
        // Explicit choices first, then the project's thread defaults; a default model only
        // goes with the default provider it was chosen for.
        let usesDefaults = thread.provider == nil && thread.providerID == nil
        let (provider, providerID) = usesDefaults
            ? resolveProvider(config.threadProvider, config.threadProviderID)
            : resolveProvider(thread.provider, thread.providerID)
        let model = thread.model ?? (usesDefaults ? config.threadModel : nil)
        let effort = thread.effort ?? (usesDefaults ? config.threadEffort : nil)
        let title = thread.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let start = AgentProjectStart(project: thread.project, provider: provider, providerID: providerID, model: model,
                                      effort: effort, parent: config.coordinatorSession, caller: caller,
                                      autoResume: config.autoContinueOnReset,
                                      title: title.flatMap { $0.isEmpty ? nil : $0 })
        let agents = self.agents
        let prompt = thread.prompt
        let result = LockedBox<AgentChatSnapshot?>(nil)
        try Self.wait {
            let started = try await agents.start(start)
            // Sent as its parent, so the coordinator hears how the task ends whoever started it.
            result.set(try await agents.handle(.send(session: start.session, text: prompt, model: model,
                                                     reasoningEffort: effort, provider: provider, providerID: providerID),
                                               caller: started.parent))
        }
        coordinatedProjects.touched()
        guard let snapshot = result.get() else { throw ServiceError.unknownSession(start.session) }
        return snapshot
    }

    // MARK: Helpers

    /// The provider kind and configuration to run: the one asked for, then the first
    /// enabled one the server has, then Claude.
    func resolveProvider(_ provider: AgentChatProvider?, _ providerID: String?) -> (AgentChatProvider, String?) {
        let configured = agentProviders.settings.providers
        if let provider {
            let matches = providerID.flatMap { id in configured.first { $0.id == id && $0.kind == provider } }
            return (provider, matches?.id)
        }
        if let providerID, let config = configured.first(where: { $0.id == providerID }) {
            return (config.kind, config.id)
        }
        if let config = configured.first(where: \.enabled) { return (config.kind, config.id) }
        return (.claude, nil)
    }

    /// The catalog's entry for `project`, which must be a coordinated project.
    @discardableResult
    private func coordinatedDescriptor(_ project: ProjectId) throws -> ProjectDescriptor {
        let descriptor = try catalog.project(project)
        guard descriptor.isCoordinated, coordinatedProjects.exists(project) else {
            throw ServiceError(.badRequest, "\(descriptor.name) is not a coordinated project")
        }
        return descriptor
    }

    private func userOnly(_ caller: SessionId?, _ action: String) throws {
        guard caller == nil else { throw ServiceError(.unauthorized, "Only the user can \(action).") }
    }

    /// A finished upload's file, which must be in the server's uploads folder.
    private func uploadedFile(_ path: ServerPath) throws -> URL {
        let root = Catalog.canonical(uploads.directory.path)
        let file = Catalog.canonical(path.rawValue)
        guard file.hasPrefix(root + "/") else { throw ServiceError(.badPath, "Only files uploaded to this server can be added") }
        return URL(fileURLWithPath: file)
    }
}
