import Foundation
import TabCommon
import TabConnection
import TabProtocol

/// Projects: the server keeps each one's settings, memory, files and threads;
/// the model keeps what it last read, for the Projects list and the project
/// screens, as the desktop's `AppModel` does.
extension ServerModel {
    // MARK: Reading

    /// Reads what changed in the server's projects and their threads since the last read, or
    /// everything the first time. After a reconnect the server only sends what was missed.
    func readProjects() async throws {
        while let client {
            let cursor = projectSync.cursor
            guard case .sync(let sync) = try await client.project(.sync(cursor: cursor)), self.client === client else { return }
            // Another read finished first: these changes are to a state no longer here.
            guard projectSync.cursor == cursor else { continue }
            projectSync.apply(sync)
            applyProjects(projectSync)
            return
        }
    }

    /// Shows the projects as `synced`, touching only what differs so unchanged screens stay as they are.
    func applyProjects(_ synced: ProjectSyncState) {
        for project in Array(projectSnapshots.keys) where synced.projects[project] == nil {
            projects[project] = nil
            projectSnapshots[project] = nil
            projectThreads[project] = nil
        }
        for (project, snapshot) in synced.projects where projectSnapshots[project]?.isSame(as: snapshot) != true {
            projects[project] = snapshot.config
            projectSnapshots[project] = snapshot
        }
        for (project, threads) in synced.threads where projectThreads[project] != threads { projectThreads[project] = threads }
    }

    /// Reads the changes again, one read at a time: a change during one reads once more after.
    func refreshProjects() {
        guard !refreshingProjects else {
            projectsDirty = true
            return
        }
        refreshingProjects = true
        Task {
            defer { refreshingProjects = false }
            repeat {
                projectsDirty = false
                try? await readProjects()
            } while projectsDirty
        }
    }

    /// Reads one project's snapshot and threads again, such as when its screen opens.
    public func refreshProject(_ project: ProjectId) { refreshProjects() }

    /// `project`'s threads, each with what its agent is doing now when the
    /// server's activity says so, which is newer than the list.
    public func threads(of project: ProjectId) -> [ProjectThread] {
        (projectThreads[project] ?? []).map(liveThread)
    }

    /// `thread` with its status and attention from the server's live activity, if it reports the agent.
    public func liveThread(_ thread: ProjectThread) -> ProjectThread {
        thread.live(agentActivity(thread.id))
    }

    /// The repository's name, for a lane's label.
    public func repositoryName(_ id: RepositoryId) -> String? {
        repository(id)?.name
    }

    // MARK: Requests

    /// Sends `request` and keeps what it answers: a snapshot, the thread list, or a
    /// project gone. Throws for a request out of bounds and when not connected.
    @discardableResult
    public func projectRequest(_ request: ProjectRequest) async throws -> ProjectReply {
        guard let client else { throw ConnectError.failed("Not connected to \(server.name).") }
        do {
            try request.validate()
        } catch {
            throw ClientError.invalid(error)
        }
        let reply = try await client.project(request)
        guard self.client === client else { return reply }
        apply(reply, to: request.project)
        return reply
    }

    private func apply(_ reply: ProjectReply, to project: ProjectId?) {
        switch reply {
        case .created(let descriptor, let snapshot):
            projects[descriptor.id] = snapshot.config
            projectSnapshots[descriptor.id] = snapshot
            projectThreads[descriptor.id] = []
            Task { try? await readCatalog() }
        case .snapshot(let snapshot):
            let id = snapshot.config.project
            let renamed = projects[id]?.name != snapshot.config.name
            projects[id] = snapshot.config
            projectSnapshots[id] = snapshot
            if renamed { Task { try? await readCatalog() } }
        case .deleted(let id):
            projects[id] = nil
            projectSnapshots[id] = nil
            projectThreads[id] = nil
            Task { try? await readCatalog() }
        case .threads(let threads), .merged(_, let threads):
            if let project { projectThreads[project] = threads }
        case .list, .sync, .thread, .fileContent, .lanes, .diff:
            break
        }
    }

    /// Makes a project on this Mac, as New Project on the desktop does.
    public func createProject(_ create: ProjectCreate) async throws -> RepositoryDescriptor {
        guard case .created(let descriptor, _) = try await projectRequest(.create(create)) else {
            throw ClientError.unexpectedReply("created")
        }
        return descriptor
    }

    /// Starts a thread, then reads the project's threads again so it is listed.
    public func createThread(_ create: ProjectThreadCreate) async throws -> AgentChatSnapshot {
        guard case .thread(let snapshot) = try await projectRequest(.createThread(create)) else {
            throw ClientError.unexpectedReply("thread")
        }
        _ = try? await projectRequest(.listThreads(project: create.project))
        return snapshot
    }

    /// Stops a thread's turn and the agents it started, then reads the threads again.
    public func stopThread(_ thread: SessionId, in project: ProjectId) async throws {
        guard let client else { throw ConnectError.failed("Not connected to \(server.name).") }
        _ = try await client.agentChat(.stop(session: thread, descendants: true))
        _ = try? await projectRequest(.listThreads(project: project))
    }

    /// The bytes of a memory note or shared file.
    public func projectFile(_ project: ProjectId, kind: ProjectFile.Kind, name: String) async throws -> Data {
        guard case .fileContent(_, let data) = try await projectRequest(.readFile(project: project, kind: kind, name: name)) else {
            throw ClientError.unexpectedReply("fileContent")
        }
        return data
    }

    /// The server's coding agents, for the project's model choices.
    public func readAgentProviders() async throws -> AgentProvidersState {
        guard let client else { throw ConnectError.failed("Not connected to \(server.name).") }
        return try await client.agentProviders()
    }

    /// The models `choice` offers in `project`.
    public func models(for choice: ProjectProviderChoice, in project: ProjectId) async throws -> [AgentModelDescriptor] {
        guard let client else { throw ConnectError.failed("Not connected to \(server.name).") }
        let request = AgentModelCatalogRequest(repository: project, provider: choice.kind, providerID: choice.id)
        return try await client.agentModelCatalog(request).models
    }

    // MARK: The project's tab

    /// The tab showing `project`'s coordinator, if it has one open.
    public func projectTab(_ project: ProjectId) -> TabId? {
        board?.repositories.first { $0.repository == project }?.tabs.first { !$0.panes.isEmpty }?.id
    }

    /// Shows the thread `session` beside the coordinator pane in `tab`, in place of
    /// the thread shown there, so the tab stays `[ Coordinator | Thread ]` as on the
    /// desktop. A thread already shown stays where it is.
    @discardableResult
    public func openProjectThread(_ session: SessionId, provider: AgentChatProvider, in tab: TabId) throws -> PaneId {
        guard let (project, current) = self.tab(tab) else { throw ConnectError.failed("The project's tab is closed.") }
        if let shown = current.panes.first(where: { $0.content.agentSession == session }) { return shown.id }
        let panes = ProjectPanes(current, coordinator: projects[project]?.coordinatorSession)
        guard let coordinator = panes.coordinator else { throw ConnectError.failed("The project's coordinator isn't open.") }
        let pane = try openAgent(session, provider: provider, beside: coordinator, edge: .right)
        // The server keeps a replaced thread's conversation, so the Threads list still has it.
        for old in panes.threads { try perform(.removePane(old, keepSession: true)) }
        return pane
    }

    /// Closes the thread shown beside the coordinator in `tab`, keeping its conversation.
    public func closeProjectThread(in tab: TabId) throws {
        guard let (project, current) = self.tab(tab) else { return }
        let panes = ProjectPanes(current, coordinator: projects[project]?.coordinatorSession)
        for old in panes.threads { try perform(.removePane(old, keepSession: true)) }
    }
}

extension ProjectRequest {
    /// The project the request is about; nil for listing and creating.
    var project: ProjectId? {
        switch self {
        case .create, .list, .sync: nil
        case .read(let project), .delete(let project), .listThreads(let project): project
        case .update(let update): update.project
        case .createThread(let thread): thread.project
        case .compareThreads(let project, _, _, _, _, _, _, _, _, _, _): project
        case .startThread(let project, _), .deleteThread(let project, _, _), .threadDiff(let project, _), .archiveThread(let project, _, _),
             .laneStatus(let project, _), .mergeThread(let project, _, _), .cleanThread(let project, _, _),
             .openThread(let project, _), .resetCoordinator(let project, _), .readFile(let project, _, _),
             .writeMemory(let project, _, _), .appendMemory(let project, _, _), .deleteFile(let project, _, _),
             .uploadContextFile(let project, _, _), .importContextUpload(let project, _, _): project
        case .sendThread(let project, _, _, _, _, _, _, _, _): project
        }
    }
}
