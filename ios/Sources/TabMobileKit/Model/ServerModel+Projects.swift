import Foundation
import TabCommon
import TabConnection
import TabProtocol

/// Projects: the server keeps each one's settings, memory, files and threads;
/// the model keeps what it last read, for the Projects list and the project
/// screens, as the desktop's `AppModel` does.
extension ServerModel {
    // MARK: Reading

    /// Keeps `snapshots` as the server's projects, forgetting the ones gone,
    /// then reads the threads of those not archived.
    func applyProjectList(_ snapshots: [ProjectSnapshot]) {
        let listed = Set(snapshots.map(\.config.project))
        projects = Dictionary(snapshots.map { ($0.config.project, $0.config) }, uniquingKeysWith: { _, last in last })
        projectSnapshots = Dictionary(snapshots.map { ($0.config.project, $0) }, uniquingKeysWith: { _, last in last })
        for project in projectThreads.keys where !listed.contains(project) { projectThreads[project] = nil }
        readProjectThreads(snapshots.filter { !$0.config.archived }.map(\.config.project))
    }

    /// Reads every one of `projects`' threads at once, and applies them together,
    /// without holding up the connection's setup.
    private func readProjectThreads(_ projects: [ProjectId]) {
        guard let client, !projects.isEmpty else { return }
        Task {
            let lists = await withTaskGroup(of: (ProjectId, [ProjectThread]?).self) { group in
                for project in projects {
                    group.addTask {
                        guard case .threads(let threads)? = try? await client.project(.listThreads(project: project)) else {
                            return (project, nil)
                        }
                        return (project, threads)
                    }
                }
                var lists: [ProjectId: [ProjectThread]] = [:]
                for await (project, threads) in group {
                    if let threads { lists[project] = threads }
                }
                return lists
            }
            guard self.client === client else { return }
            for (project, threads) in lists where projectThreads[project] != threads { projectThreads[project] = threads }
        }
    }

    /// Reads one project's snapshot and threads again, such as when its screen opens.
    public func refreshProject(_ project: ProjectId) {
        Task {
            _ = try? await projectRequest(.read(project: project))
            _ = try? await projectRequest(.listThreads(project: project))
        }
    }

    /// `project`'s threads, each with what its agent is doing now when the
    /// server's activity says so, which is newer than the list.
    public func threads(of project: ProjectId) -> [ProjectThread] {
        (projectThreads[project] ?? []).map(liveThread)
    }

    /// `thread` with its status and attention from the server's live activity, if it reports the agent.
    public func liveThread(_ thread: ProjectThread) -> ProjectThread {
        guard let agent = agentActivity(thread.id) else { return thread }
        var thread = thread
        thread.status = Self.chatStatus(agent)
        if let attention = agent.attention { thread.attention = attention }
        if let note = agent.note, !note.isEmpty { thread.note = note }
        return thread
    }

    /// An agent's live state as a conversation's status.
    static func chatStatus(_ agent: AgentActivity) -> AgentChatStatus {
        if agent.condition == .failed { return .failed }
        switch agent.state {
        case .working: return .working
        case .blocked: return .waiting
        case .idle, .unknown: return .idle
        }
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
        case .list, .thread, .fileContent, .lanes, .diff:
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
        case .create, .list: nil
        case .read(let project), .delete(let project), .listThreads(let project): project
        case .update(let update): update.project
        case .createThread(let thread): thread.project
        case .compareThreads(let project, _, _, _, _, _, _, _, _, _): project
        case .deleteThread(let project, _, _), .threadDiff(let project, _), .archiveThread(let project, _, _),
             .laneStatus(let project, _), .mergeThread(let project, _, _), .cleanThread(let project, _, _),
             .openThread(let project, _), .resetCoordinator(let project, _), .readFile(let project, _, _),
             .writeMemory(let project, _, _), .appendMemory(let project, _, _), .deleteFile(let project, _, _),
             .uploadContextFile(let project, _, _), .importContextUpload(let project, _, _): project
        case .sendThread(let project, _, _, _, _, _, _, _, _): project
        }
    }
}
