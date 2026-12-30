import Foundation
import TabClient
import TabCore
import TabProtocol

/// Projects: the server keeps each one's settings, memory, files and
/// threads; the model caches what it last read, for the sidebar and the panels.
extension AppModel {
    // MARK: Hosts

    /// Whether more than this Mac can hold projects, so their cards name their computer.
    public var hasMultipleHostsConfigured: Bool {
        !settings.servers.isEmpty || state.repositories.contains { !$0.serverId.isLocal }
    }

    /// The name a project's computer goes by.
    public func projectHostName(for server: ServerId) -> String {
        server.isLocal ? "This Mac" : serverName(server) ?? "Remote"
    }

    /// The computers a new project can go on: this Mac first, then each Tab server,
    /// ready when connected to a server that keeps projects.
    public var availableProjectHosts: [(id: ServerId, name: String, ready: Bool)] {
        let servers: [ServerId] = [.local] + settings.servers.filter(\.isTabServer).map(\.id)
        return servers.map { server in
            (id: server, name: projectHostName(for: server), ready: keepsProjects(server))
        }
    }

    /// Whether `server` is connected, so it can take projects.
    func keepsProjects(_ server: ServerId) -> Bool {
        connectionState(server).isReady && connections[server]?.main != nil
    }

    public func projectSnapshot(for project: ProjectId) -> ProjectSnapshot? {
        projects[project]
    }

    // MARK: Reading

    /// Reads what changed in `server`'s projects and their threads. One read runs at a time: a
    /// change during it reads once more after, so a steady stream of changes neither piles up
    /// reads nor keeps cutting one short. The task ends once nothing newer is wanted.
    @discardableResult
    public func refreshProjects(on server: ServerId) -> Task<Void, Error> {
        if let running = projectsRefreshTasks[server] {
            projectsRefreshAgain.insert(server)
            return running
        }
        let task = Task { [weak self] in
            defer { self?.projectsRefreshTasks[server] = nil }
            while true {
                self?.projectsRefreshAgain.remove(server)
                do {
                    try await self?.syncProjects(server)
                } catch {
                    // A read cut off by a reconnect gives way to the one the new connection asked for.
                    if self?.projectsRefreshAgain.contains(server) == true { continue }
                    Log.app.error("projects of \(self?.serverLabel(server) ?? "a server", privacy: .public) not read: \(error.message, privacy: .public)")
                    throw error
                }
                guard self?.projectsRefreshAgain.contains(server) == true else { return }
            }
        }
        projectsRefreshTasks[server] = task
        return task
    }

    private func syncProjects(_ server: ServerId) async throws {
        guard let main = connections[server]?.main else { throw ModelError("\(projectHostName(for: server)) isn’t connected.") }
        let reply = try await main.project(.sync(cursor: projectSyncs[server]?.cursor))
        guard case .sync(let sync) = reply else { throw ModelError("The server gave an unexpected answer.") }
        guard connections[server]?.main === main else { throw ModelError("The connection was replaced.") }
        projectSyncs[server, default: ProjectSyncState()].apply(sync)
        if let state = projectSyncs[server] { applyProjects(state, server: server) }
    }

    /// Shows `server`'s projects as `synced`, forgetting its projects that are gone. Leaves the
    /// app alone when it already shows them.
    func applyProjects(_ synced: ProjectSyncState, server: ServerId) {
        var changed = false
        for project in Array(projects.keys) where synced.projects[project] == nil && state.repositoryServer(project) == server {
            projects[project] = nil
            projectThreads[project] = nil
            changed = true
        }
        for (project, snapshot) in synced.projects where projects[project]?.isSame(as: snapshot) != true {
            projects[project] = snapshot
            changed = true
        }
        for (project, threads) in synced.threads where projectThreads[project] != threads {
            projectThreads[project] = threads
            changed = true
        }
        guard changed else { return }
        notify(.state)
        notify(.activity)
    }

    /// Reads again what changed on the server `project` is on.
    public func refreshProject(_ project: ProjectId) {
        guard let server = state.repositoryServer(project) else { return }
        refreshProjects(on: server)
    }

    // MARK: Creating and changing

    /// Creates a project on `server`, then shows it.
    public func createProject(_ create: ProjectCreate,
                                         on server: ServerId) async -> Result<RepositoryDescriptor, ModelError> {
        guard let main = connections[server]?.main, connectionState(server).isReady else {
            return .failure(ModelError("\(projectHostName(for: server)) isn’t connected."))
        }
        do {
            guard case .created(let descriptor, let snapshot) = try await main.project(.create(create)) else {
                return .failure(ModelError("The server gave an unexpected answer."))
            }
            projects[descriptor.id] = snapshot
            projectThreads[descriptor.id] = []
            await refreshCatalog(server)
            await refreshTabs(server)
            selectRepository(descriptor.id)
            notify(.state)
            return .success(descriptor)
        } catch {
            return .failure(ModelError(error.message))
        }
    }

    public func updateProject(_ update: ProjectUpdate) async -> Result<ProjectSnapshot, ModelError> {
        do {
            let snapshot = try await projectSnapshot(.update(update), project: update.project)
            if update.name != nil, let server = state.repositoryServer(update.project) { await refreshCatalog(server) }
            return .success(snapshot)
        } catch {
            return .failure(ModelError(error.message))
        }
    }

    /// Renames a project, reporting a refusal.
    public func renameProject(_ project: ProjectId, to name: String) {
        Task {
            if case .failure(let error) = await updateProject(ProjectUpdate(project: project, name: name)) {
                report(error.message)
            }
        }
    }

    /// Archives or restores a project, reporting a refusal.
    public func setProjectArchived(_ project: ProjectId, _ archived: Bool) {
        Task {
            if case .failure(let error) = await updateProject(ProjectUpdate(project: project, archived: archived)) {
                report(error.message)
            }
        }
    }

    /// Starts a fresh coordinator session for `project`, replacing its pane in the project's tab.
    public func resetProjectCoordinator(_ project: ProjectId, carrySummary: Bool = true) async -> Result<ProjectSnapshot, ModelError> {
        do {
            let snapshot = try await projectSnapshot(.resetCoordinator(project: project, carrySummary: carrySummary), project: project)
            if let server = state.repositoryServer(project) { await refreshTabs(server) }
            return .success(snapshot)
        } catch {
            return .failure(ModelError(error.message))
        }
    }

    // MARK: Deleting

    public func deleteProject(_ project: ProjectId) async -> Result<Void, ModelError> {
        guard let server = state.repositoryServer(project), let main = connections[server]?.main else {
            return .failure(ModelError("This project’s computer isn’t connected."))
        }
        do {
            _ = try await main.project(.delete(project: project))
            projects[project] = nil
            projectThreads[project] = nil
            await refreshCatalog(server)
            await refreshTabs(server)
            notify(.state)
            return .success(())
        } catch {
            return .failure(ModelError(error.message))
        }
    }

    /// Asks before deleting a project and everything it keeps.
    public func confirmDeleteProject(_ project: ProjectId) {
        guard let target = state.repository(project) else { return }
        let name = projects[project]?.config.name ?? target.name
        Task {
            guard await presenter?.confirm(
                title: "Delete “\(name)”?",
                message: "This stops its coordinator and threads and permanently deletes its memory and files. This can’t be undone.",
                confirm: "Delete Project", destructive: true
            ) == true else { return }
            if case .failure(let error) = await deleteProject(project) { report(error.message) }
        }
    }

    // MARK: Memory, files and threads

    public func writeProjectMemory(_ project: ProjectId, name: String = ProjectFile.mainMemory,
                                       content: String) async -> Result<ProjectSnapshot, ModelError> {
        await snapshotResult(.writeMemory(project: project, name: name, content: content), project: project)
    }

    public func readProjectFile(_ project: ProjectId, kind: ProjectFile.Kind,
                                    name: String) async -> Result<Data, ModelError> {
        guard let main = client(for: project) else { return .failure(ModelError("This project’s computer isn’t connected.")) }
        do {
            guard case .fileContent(_, let data) = try await main.project(.readFile(project: project, kind: kind, name: name)) else {
                return .failure(ModelError("The server gave an unexpected answer."))
            }
            return .success(data)
        } catch {
            return .failure(ModelError(error.message))
        }
    }

    public func deleteProjectFile(_ project: ProjectId, kind: ProjectFile.Kind,
                                      name: String) async -> Result<ProjectSnapshot, ModelError> {
        await snapshotResult(.deleteFile(project: project, kind: kind, name: name), project: project)
    }

    /// Adds a file to the project's context: sent whole when small, else uploaded in
    /// chunks with the coordinator's conversation and moved in.
    public func uploadProjectContextFile(project: ProjectId, url: URL) async -> Result<ProjectSnapshot, ModelError> {
        guard let main = client(for: project) else { return .failure(ModelError("This project’s computer isn’t connected.")) }
        let name = url.lastPathComponent
        do {
            let data = try await Task.detached { try Data(contentsOf: url, options: .mappedIfSafe) }.value
            if data.count <= Limits.maxFileBytes {
                return .success(try await projectSnapshot(.uploadContextFile(project: project, name: name, data: data), project: project))
            }
            guard let session = projects[project]?.config.coordinatorSession else {
                return .failure(ModelError("Start the project’s coordinator before adding files over 5 MB."))
            }
            let path = try await main.upload(session: session, name: name, bytes: data)
            return .success(try await projectSnapshot(.importContextUpload(project: project, uploadPath: path, name: name),
                                                          project: project))
        } catch {
            return .failure(ModelError(error.message))
        }
    }

    /// Starts a thread in the project with `create`'s task.
    public func createProjectThread(_ create: ProjectThreadCreate) async -> Result<AgentChatSnapshot, ModelError> {
        guard let main = client(for: create.project) else {
            return .failure(ModelError("This project’s computer isn’t connected."))
        }
        do {
            guard case .thread(let thread) = try await main.project(.createThread(create)) else {
                return .failure(ModelError("The server gave an unexpected answer."))
            }
            refreshProject(create.project)
            return .success(thread)
        } catch {
            return .failure(ModelError(error.message))
        }
    }

    // MARK: Helpers

    private func snapshotResult(_ request: ProjectRequest,
                                project: ProjectId) async -> Result<ProjectSnapshot, ModelError> {
        do {
            return .success(try await projectSnapshot(request, project: project))
        } catch {
            return .failure(ModelError(error.message))
        }
    }

    /// Sends a request that replies with the project's snapshot, and keeps it.
    private func projectSnapshot(_ request: ProjectRequest, project: ProjectId) async throws -> ProjectSnapshot {
        guard let main = client(for: project) else { throw ModelError("This project’s computer isn’t connected.") }
        guard case .snapshot(let snapshot) = try await main.project(request) else {
            throw ModelError("The server gave an unexpected answer.")
        }
        projects[project] = snapshot
        notify(.state)
        notify(.activity)
        return snapshot
    }
}
