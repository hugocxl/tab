import Foundation
import TabCore
import TabProtocol

/// Projects: a managed folder (`ProjectStore`), a catalog entry of
/// kind `.project`, a coordinator conversation shown in the project's one tab, and the
/// threads started under it.
extension Server {
    /// Answers a `ProjectRequest`. `caller` is the agent conversation asking, nil
    /// for the user. Blocks while agents start; call it off the connection's worker.
    func project(_ request: ProjectRequest, caller: SessionId?) throws -> ProjectReply {
        switch request {
        case .create(let create):
            try userOnly(caller, "create projects")
            return try createProject(create)
        case .list:
            let projects = catalog.repositories().filter(\.isProject).map(\.id)
            return .list(projects.compactMap { try? projectStore.snapshot($0) })
        case .read(let project):
            try projectDescriptor(project)
            return .snapshot(try projectStore.snapshot(project))
        case .update(let update):
            try userOnly(caller, "change a project's settings")
            return .snapshot(try updateProject(update))
        case .delete(let project):
            try userOnly(caller, "delete projects")
            try projectDescriptor(project)
            _ = try mutateRepository(RepositoryIntent(mutation: .delete(project)))
            try projectStore.remove(project)
            return .deleted(project)
        case .listThreads(let project):
            try projectDescriptor(project)
            return .threads(projectThreads(project))
        case .createThread(let thread):
            return .thread(try createProjectThread(thread, caller: caller))
        case .readFile(let project, let kind, let name):
            try projectDescriptor(project)
            return .fileContent(name: name, data: try projectStore.read(project, kind: kind, name: name))
        case .writeMemory(let project, let name, let content):
            try projectDescriptor(project)
            try projectStore.writeMemory(project, name: name, content: content)
            return .snapshot(try projectStore.snapshot(project))
        case .deleteFile(let project, let kind, let name):
            try projectDescriptor(project)
            try projectStore.delete(project, kind: kind, name: name)
            return .snapshot(try projectStore.snapshot(project))
        case .uploadContextFile(let project, let name, let data):
            try projectDescriptor(project)
            try projectStore.addContextFile(project, name: name, data: data)
            return .snapshot(try projectStore.snapshot(project))
        case .importContextUpload(let project, let uploadPath, let name):
            try projectDescriptor(project)
            try projectStore.importContextFile(project, from: try uploadedFile(uploadPath), name: name)
            return .snapshot(try projectStore.snapshot(project))
        }
    }

    /// What agents in a project are told of it, read from its folder now.
    static func projectContext(_ store: ProjectStore, project: RepositoryDescriptor,
                               session: SessionId) -> AgentContext.Repository.Kind? {
        guard project.isProject, let snapshot = try? store.snapshot(project.id) else { return nil }
        return .project(AgentContext.Repository.ProjectInfo(
            isCoordinator: session == snapshot.config.coordinatorSession, description: snapshot.config.description,
            instructions: snapshot.config.instructions, memory: snapshot.memory,
            memoryFiles: snapshot.memoryFiles.map(\.name), contextFiles: snapshot.contextFiles.map(\.name),
            threadAuto: snapshot.config.threadAuto))
    }

    // MARK: Projects

    private func createProject(_ create: ProjectCreate) throws -> ProjectReply {
        let id = RepositoryId()
        let name = create.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = Date()
        var config = ProjectConfig(
            project: id, name: name, icon: create.icon, description: create.description, instructions: create.instructions,
            coordinatorProvider: create.coordinatorProvider, coordinatorProviderID: create.coordinatorProviderID,
            coordinatorModel: create.coordinatorModel, coordinatorEffort: create.coordinatorEffort,
            threadProvider: create.threadProvider, threadProviderID: create.threadProviderID, threadModel: create.threadModel,
            threadEffort: create.threadEffort, autoContinueOnReset: create.autoContinueOnReset, createdAt: now, updatedAt: now)
        let folder = try projectStore.create(config)
        let descriptor = RepositoryDescriptor(id: id, directory: ServerPath(folder.path), name: name, kind: .project)
        do {
            _ = try mutateRepository(RepositoryIntent(mutation: .create(descriptor)))
        } catch {
            try? projectStore.remove(id)
            throw error
        }
        do {
            let (provider, providerID) = resolveProvider(create.coordinatorProvider, create.coordinatorProviderID)
            let start = AgentProjectStart(project: id, provider: provider, providerID: providerID,
                                          model: create.coordinatorModel, effort: create.coordinatorEffort,
                                          autoResume: create.autoContinueOnReset)
            let agents = self.agents
            try Self.wait { _ = try await agents.start(start) }
            config = try projectStore.update(id) {
                $0.coordinatorSession = start.session
                $0.coordinatorProvider = provider
                $0.coordinatorProviderID = providerID
            }
            let pane = Pane(content: .agent(session: start.session, provider: provider))
            _ = try mutateTabs(TabIntent(mutation: .createTab(repository: id, tab: Tab(pane: pane), after: nil)))
        } catch {
            ServerLog.error("project \(id) not created: \(error)")
            _ = try? mutateRepository(RepositoryIntent(mutation: .delete(id)))
            try? projectStore.remove(id)
            throw error
        }
        ServerLog.info("project \(id) created with coordinator \(config.coordinatorSession?.description ?? "none")")
        return .created(project: (try? catalog.repository(id)) ?? descriptor, snapshot: try projectStore.snapshot(id))
    }

    private func updateProject(_ update: ProjectUpdate) throws -> ProjectSnapshot {
        let project = update.project
        try projectDescriptor(project)
        let before = try projectStore.config(project)
        let after = try projectStore.update(project) { config in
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
            if let auto = update.threadAuto { config.threadAuto = auto }
            if let auto = update.autoContinueOnReset { config.autoContinueOnReset = auto }
            if let archived = update.archived { config.archived = archived }
        }
        if after.name != before.name {
            _ = try mutateRepository(RepositoryIntent(mutation: .rename(repository: project, name: after.name)))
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
        return try projectStore.snapshot(project)
    }

    // MARK: Threads

    private func projectThreads(_ project: ProjectId) -> [ProjectThread] {
        let coordinator = (try? projectStore.config(project))?.coordinatorSession
        return agents.snapshots(project: project).filter { $0.session != coordinator }.map(Self.thread)
            .sorted { ($0.updatedAt ?? $0.createdAt ?? .distantPast) > ($1.updatedAt ?? $1.createdAt ?? .distantPast) }
    }

    static func thread(_ snapshot: AgentChatSnapshot) -> ProjectThread {
        let first = snapshot.items.first { $0.kind == .user && !$0.isProviderTurn }?.text
            .split(whereSeparator: \.isNewline).first.map { String($0.prefix(ProjectConfig.maxName)) }
        let title = [snapshot.providerTitle, first].compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? "Untitled thread"
        let turns = snapshot.turns ?? []
        let started = turns.last?.startedAt
        let updated = turns.last?.completedAt ?? started ?? snapshot.items.compactMap { $0.updatedAt ?? $0.createdAt }.max()
        let created = turns.first?.startedAt ?? snapshot.items.compactMap(\.createdAt).min()
        return ProjectThread(id: snapshot.session, title: title, provider: snapshot.provider,
                             providerID: snapshot.providerID, model: snapshot.model, status: snapshot.status,
                             attention: snapshot.attention?.reason, note: snapshot.statusNote,
                             startedAt: started, updatedAt: updated, createdAt: created, turnCount: turns.count)
    }

    private func createProjectThread(_ thread: ProjectThreadCreate, caller: SessionId?) throws -> AgentChatSnapshot {
        try projectDescriptor(thread.project)
        let config = try projectStore.config(thread.project)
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
        projectStore.touched()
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

    /// The catalog's entry for `project`, which must be a project.
    @discardableResult
    private func projectDescriptor(_ project: ProjectId) throws -> RepositoryDescriptor {
        let descriptor = try catalog.repository(project)
        guard descriptor.isProject, projectStore.exists(project) else {
            throw ServiceError(.badRequest, "\(descriptor.name) is not a project")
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
