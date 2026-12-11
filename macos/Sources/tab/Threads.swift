import Foundation
import TabClient
import TabCore
import TabProtocol

/// `thread`: the threads of a project, started, listed and archived on the server
/// this computer's, or the one `--host` names.
enum Threads {
    static func run(_ command: CLIThread, json: Bool, host: SSHTarget?) async throws {
        let target = Target(host: host)
        let client = try await target.connect(start: true)
        defer { client.close() }
        try await target.explaining {
            _ = try await client.identify(.cli)
            switch command {
            case let .new(selector, title, provider, model, effort, profile, excludeProviders, group,
                          notify, repository, worktree, compare, prompt):
                let project = try await project(selector, client: client, target: target)
                let workingRepository = try await resolveWorkingRepository(
                    repository: repository, worktree: worktree, client: client, target: target)
                if !compare.isEmpty {
                    let reply = try await client.project(.compareThreads(
                        project: project.id, title: title, prompt: prompt, providers: compare,
                        group: group, workingRepository: workingRepository))
                    guard case .threads(let threads) = reply else { throw CLIError("invalid reply from the server") }
                    Output.list(threads.map(record), columns: ["id", "name", "status", "provider", "model", "title", "note"], json: json)
                } else {
                    let snapshot = try await create(
                        in: project, title: title, prompt: prompt, provider: provider,
                        model: model, effort: effort, profile: profile, excludeProviders: excludeProviders,
                        group: group, notify: notify, workingRepository: workingRepository, client: client)
                    Output.record(Panes.agentRecord(snapshot), columns: ["id"], json: json)
                }
            case .list(let selector, let includeArchived):
                let project = try await project(selector, client: client, target: target)
                let reply = try await client.project(.listThreads(project: project.id))
                guard case .threads(let all) = reply else { throw CLIError("invalid reply from the server") }
                let threads = includeArchived ? all : all.filter { !$0.archived }
                Output.list(threads.map(record), columns: ["id", "name", "status", "provider", "model", "title", "note"], json: json)
            case .archive(let selector, let threadSelector, let archived):
                let project = try await project(selector, client: client, target: target)
                let thread = try await Agents.resolve(threadSelector, client: client)
                _ = try await client.project(.archiveThread(project: project.id, thread: thread, archived: archived))
                Output.ok(json: json)
            }
        }
    }

    /// Resolves `--repo` (and optional `--worktree` branched from it) for a project thread.
    static func resolveWorkingRepository(repository: String?, worktree: String?,
                                         client: ServerClient, target: Target) async throws -> RepositoryId? {
        guard let repository else { return nil }
        let repo = try await Sessions.repository(repository, client: client, target: target)
        guard let worktree else { return repo.id }
        guard !repo.home, !repo.isProject else {
            throw CLIError("\(repo.name) isn't a Git repository; give --repo a Git repository to make a worktree of")
        }
        return try await Repositories.newWorktree(worktree, of: repo, client: client, target: target).id
    }

    /// The project `selector` names, else the one this command runs in, checked to be a project.
    static func project(_ selector: String?, client: ServerClient,
                        target: Target) async throws -> RepositoryDescriptor {
        let project = try await Sessions.repository(selector, client: client, target: target)
        guard project.isProject else {
            throw CLIError(selector == nil
                ? "this command doesn't run in a project; give one with --project"
                : "\(project.name) isn't a project; start an agent there with tab pane new agent")
        }
        return project
    }

    /// Starts a thread in `project` with `prompt` as its task. Server-side routing validates
    /// provider health and usage limits for explicit, profile and default starts alike.
    static func create(in project: RepositoryDescriptor, title: String?, prompt: String, provider name: String?,
                       model: String?, effort: AgentReasoningEffort?, profile: ProjectModelProfile? = nil,
                       excludeProviders: [String] = [], group: String? = nil, notify: ProjectThreadNotify? = nil,
                       workingRepository: RepositoryId? = nil, client: ServerClient) async throws -> AgentChatSnapshot {
        var provider: AgentChatProvider?
        var providerID: String?
        if let name {
            (provider, providerID) = try await Agents.provider(name, sending: true, model: model, client: client)
        }
        let thread = ProjectThreadCreate(
            project: project.id, title: title, prompt: prompt, provider: provider,
            providerID: providerID, model: model, effort: effort, profile: profile,
            excludeProviders: excludeProviders.isEmpty ? nil : excludeProviders,
            group: group, notify: notify, workingRepository: workingRepository)
        do {
            try thread.validate()
        } catch {
            throw CLIError("the thread's title, options or task are too long, or hold characters a thread can't take")
        }
        let reply = try await client.project(.createThread(thread))
        guard case .thread(let snapshot) = reply else { throw CLIError("invalid reply from the server") }
        return snapshot
    }

    static func record(_ thread: ProjectThread) -> JSONValue {
        .object([
            "id": .string(thread.id.description),
            "name": .string(SessionName.of(thread.id)),
            "status": .string(thread.status.rawValue),
            "provider": .string(thread.providerID ?? thread.provider.rawValue),
            "model": thread.model.map(JSONValue.string) ?? .null,
            "title": .string(thread.title),
            "note": thread.note.map(JSONValue.string) ?? .null,
            "attention": thread.attention.map { .string($0.rawValue) } ?? .null,
            "turns": .int(Int64(thread.turnCount)),
            "archived": .bool(thread.archived),
            "profile": thread.profile.map { .string($0.rawValue) } ?? .null,
            "routingReason": thread.routingReason.map(JSONValue.string) ?? .null,
            "group": thread.group.map(JSONValue.string) ?? .null,
            "workingDirectory": thread.workingDirectory.map(JSONValue.string) ?? .null,
            "parent": thread.parent.map { .string($0.description) } ?? .null,
        ])
    }
}
