import Foundation
import TabClient
import TabCore
import TabProtocol

/// Coordinated projects: the server keeps each one's settings, memory, files and
/// threads; the model caches what it last read, for the sidebar and the panels.
extension AppModel {
    // MARK: Hosts

    /// Whether more than this Mac can hold projects, so their cards name their computer.
    public var hasMultipleHostsConfigured: Bool {
        !settings.servers.isEmpty || state.projects.contains { !$0.serverId.isLocal }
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
            (id: server, name: projectHostName(for: server), ready: keepsCoordinatedProjects(server))
        }
    }

    /// Whether `server` is connected and keeps coordinated projects.
    func keepsCoordinatedProjects(_ server: ServerId) -> Bool {
        guard connectionState(server).isReady, let main = connections[server]?.main else { return false }
        return main.supports(.coordinatedProjects)
    }

    public func coordinatedSnapshot(for project: ProjectId) -> CoordinatedProjectSnapshot? {
        coordinatedProjects[project]
    }

    // MARK: Reading

    /// Reads `server`'s coordinated projects and their threads again. A read
    /// already underway gives way to this one.
    public func refreshCoordinatedProjects(on server: ServerId) {
        guard let main = connections[server]?.main, main.supports(.coordinatedProjects) else { return }
        coordinatedProjectsRefreshTasks[server]?.cancel()
        coordinatedProjectsRefreshTasks[server] = Task { [weak self] in
            defer { if !Task.isCancelled { self?.coordinatedProjectsRefreshTasks[server] = nil } }
            do {
                guard case .list(let snapshots) = try await main.coordinatedProject(.list) else { return }
                guard let self, !Task.isCancelled, self.connections[server]?.main === main else { return }
                self.applyCoordinatedList(snapshots, server: server)
                for snapshot in snapshots where !snapshot.config.archived {
                    let project = snapshot.config.project
                    guard case .threads(let threads) = try await main.coordinatedProject(.listThreads(project: project)),
                          !Task.isCancelled else { continue }
                    self.coordinatedProjectThreads[project] = threads
                }
                self.notify(.state)
                self.notify(.activity)
            } catch is CancellationError {
            } catch {
                Log.app.error("projects of \(self?.serverLabel(server) ?? "a server", privacy: .public) not read: \(error.message, privacy: .public)")
            }
        }
    }

    /// Replaces what `server` keeps with `snapshots`, forgetting its projects that are gone.
    func applyCoordinatedList(_ snapshots: [CoordinatedProjectSnapshot], server: ServerId) {
        let listed = Set(snapshots.map(\.config.project))
        for (project, _) in coordinatedProjects where state.projectServer(project) == server && !listed.contains(project) {
            coordinatedProjects[project] = nil
            coordinatedProjectThreads[project] = nil
        }
        for snapshot in snapshots { coordinatedProjects[snapshot.config.project] = snapshot }
        notify(.state)
        notify(.activity)
    }

    /// Reads one project's snapshot and threads again.
    public func refreshCoordinatedProject(_ project: ProjectId) {
        guard let main = client(for: project) else { return }
        Task { [weak self] in
            do {
                if case .snapshot(let snapshot) = try await main.coordinatedProject(.read(project: project)) {
                    self?.coordinatedProjects[project] = snapshot
                }
                if case .threads(let threads) = try await main.coordinatedProject(.listThreads(project: project)) {
                    self?.coordinatedProjectThreads[project] = threads
                }
                self?.notify(.state)
                self?.notify(.activity)
            } catch {
                Log.app.error("project not read: \(error.message, privacy: .public)")
            }
        }
    }

    // MARK: Creating and changing

    /// Creates a project on `server`, then shows it.
    public func createCoordinatedProject(_ create: CoordinatedProjectCreate,
                                         on server: ServerId) async -> Result<ProjectDescriptor, ModelError> {
        guard let main = connections[server]?.main, connectionState(server).isReady else {
            return .failure(ModelError("\(projectHostName(for: server)) isn’t connected."))
        }
        guard main.supports(.coordinatedProjects) else {
            return .failure(ModelError("Update the server on \(projectHostName(for: server)) to create projects."))
        }
        do {
            guard case .created(let descriptor, let snapshot) = try await main.coordinatedProject(.create(create)) else {
                return .failure(ModelError("The server gave an unexpected answer."))
            }
            coordinatedProjects[descriptor.id] = snapshot
            coordinatedProjectThreads[descriptor.id] = []
            await refreshCatalog(server)
            await refreshTabs(server)
            selectProject(descriptor.id)
            notify(.state)
            return .success(descriptor)
        } catch {
            return .failure(ModelError(error.message))
        }
    }

    public func updateCoordinatedProject(_ update: CoordinatedProjectUpdate) async -> Result<CoordinatedProjectSnapshot, ModelError> {
        do {
            let snapshot = try await coordinatedSnapshot(.update(update), project: update.project)
            if update.name != nil, let server = state.projectServer(update.project) { await refreshCatalog(server) }
            return .success(snapshot)
        } catch {
            return .failure(ModelError(error.message))
        }
    }

    /// Renames a project, reporting a refusal.
    public func renameCoordinatedProject(_ project: ProjectId, to name: String) {
        Task {
            if case .failure(let error) = await updateCoordinatedProject(CoordinatedProjectUpdate(project: project, name: name)) {
                report(error.message)
            }
        }
    }

    /// Archives or restores a project, reporting a refusal.
    public func setCoordinatedProjectArchived(_ project: ProjectId, _ archived: Bool) {
        Task {
            if case .failure(let error) = await updateCoordinatedProject(CoordinatedProjectUpdate(project: project, archived: archived)) {
                report(error.message)
            }
        }
    }

    // MARK: Deleting

    public func deleteCoordinatedProject(_ project: ProjectId) async -> Result<Void, ModelError> {
        guard let server = state.projectServer(project), let main = connections[server]?.main else {
            return .failure(ModelError("This project’s computer isn’t connected."))
        }
        do {
            _ = try await main.coordinatedProject(.delete(project: project))
            coordinatedProjects[project] = nil
            coordinatedProjectThreads[project] = nil
            await refreshCatalog(server)
            await refreshTabs(server)
            notify(.state)
            return .success(())
        } catch {
            return .failure(ModelError(error.message))
        }
    }

    /// Asks before deleting a project and everything it keeps.
    public func confirmDeleteCoordinatedProject(_ project: ProjectId) {
        guard let target = state.project(project) else { return }
        let name = coordinatedProjects[project]?.config.name ?? target.name
        Task {
            guard await presenter?.confirm(
                title: "Delete “\(name)”?",
                message: "This stops its coordinator and threads and permanently deletes its memory and files. This can’t be undone.",
                confirm: "Delete Project", destructive: true
            ) == true else { return }
            if case .failure(let error) = await deleteCoordinatedProject(project) { report(error.message) }
        }
    }

    // MARK: Memory, files and threads

    public func writeCoordinatedMemory(_ project: ProjectId, name: String = CoordinatedProjectFile.mainMemory,
                                       content: String) async -> Result<CoordinatedProjectSnapshot, ModelError> {
        await snapshotResult(.writeMemory(project: project, name: name, content: content), project: project)
    }

    public func readCoordinatedFile(_ project: ProjectId, kind: CoordinatedProjectFile.Kind,
                                    name: String) async -> Result<Data, ModelError> {
        guard let main = client(for: project) else { return .failure(ModelError("This project’s computer isn’t connected.")) }
        do {
            guard case .fileContent(_, let data) = try await main.coordinatedProject(.readFile(project: project, kind: kind, name: name)) else {
                return .failure(ModelError("The server gave an unexpected answer."))
            }
            return .success(data)
        } catch {
            return .failure(ModelError(error.message))
        }
    }

    public func deleteCoordinatedFile(_ project: ProjectId, kind: CoordinatedProjectFile.Kind,
                                      name: String) async -> Result<CoordinatedProjectSnapshot, ModelError> {
        await snapshotResult(.deleteFile(project: project, kind: kind, name: name), project: project)
    }

    /// Adds a file to the project's context: sent whole when small, else uploaded in
    /// chunks with the coordinator's conversation and moved in.
    public func uploadCoordinatedContextFile(project: ProjectId, url: URL) async -> Result<CoordinatedProjectSnapshot, ModelError> {
        guard let main = client(for: project) else { return .failure(ModelError("This project’s computer isn’t connected.")) }
        let name = url.lastPathComponent
        do {
            let data = try await Task.detached { try Data(contentsOf: url, options: .mappedIfSafe) }.value
            if data.count <= Limits.maxFileBytes {
                return .success(try await coordinatedSnapshot(.uploadContextFile(project: project, name: name, data: data), project: project))
            }
            guard let session = coordinatedProjects[project]?.config.coordinatorSession else {
                return .failure(ModelError("Start the project’s coordinator before adding files over 5 MB."))
            }
            let path = try await main.upload(session: session, name: name, bytes: data)
            return .success(try await coordinatedSnapshot(.importContextUpload(project: project, uploadPath: path, name: name),
                                                          project: project))
        } catch {
            return .failure(ModelError(error.message))
        }
    }

    /// Starts a thread in the project with `create`'s task.
    public func createCoordinatedThread(_ create: CoordinatedProjectThreadCreate) async -> Result<AgentChatSnapshot, ModelError> {
        guard let main = client(for: create.project) else {
            return .failure(ModelError("This project’s computer isn’t connected."))
        }
        do {
            guard case .thread(let thread) = try await main.coordinatedProject(.createThread(create)) else {
                return .failure(ModelError("The server gave an unexpected answer."))
            }
            refreshCoordinatedProject(create.project)
            return .success(thread)
        } catch {
            return .failure(ModelError(error.message))
        }
    }

    // MARK: Helpers

    private func snapshotResult(_ request: CoordinatedProjectRequest,
                                project: ProjectId) async -> Result<CoordinatedProjectSnapshot, ModelError> {
        do {
            return .success(try await coordinatedSnapshot(request, project: project))
        } catch {
            return .failure(ModelError(error.message))
        }
    }

    /// Sends a request that replies with the project's snapshot, and keeps it.
    private func coordinatedSnapshot(_ request: CoordinatedProjectRequest, project: ProjectId) async throws -> CoordinatedProjectSnapshot {
        guard let main = client(for: project) else { throw ModelError("This project’s computer isn’t connected.") }
        guard case .snapshot(let snapshot) = try await main.coordinatedProject(request) else {
            throw ModelError("The server gave an unexpected answer.")
        }
        coordinatedProjects[project] = snapshot
        notify(.state)
        notify(.activity)
        return snapshot
    }
}
