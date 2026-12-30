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
                          groupSize, notify, repositorySelectors, worktree, openLane, compare, allowStaleBase, after, check, merges, prompt):
                let project = try await project(selector, client: client, target: target)
                var repositories: [RepositoryId] = []
                for selector in repositorySelectors {
                    repositories.append(try await Threads.repository(selector, client: client, target: target).id)
                }
                if !compare.isEmpty {
                    let reply = try await client.project(.compareThreads(
                        project: project.id, title: title, prompt: prompt, providers: compare,
                        model: model, effort: effort, group: group, notify: notify,
                        repositories: repositories, worktree: worktree, allowStaleBase: allowStaleBase))
                    guard case .threads(let threads) = reply else { throw CLIError("invalid reply from the server") }
                    Output.list(threads.map(record), columns: listColumns, json: json)
                } else {
                    var follows: [SessionId] = []
                    for selector in after { follows.append(try await thread(selector, in: project, client: client)) }
                    let snapshot = try await create(
                        in: project, title: title, prompt: prompt, provider: provider,
                        model: model, effort: effort, profile: profile, excludeProviders: excludeProviders,
                        group: group, groupSize: groupSize, notify: notify, repositories: repositories,
                        worktree: worktree, openLane: openLane, allowStaleBase: allowStaleBase, after: follows,
                        check: check, merges: merges, client: client)
                    Output.record(Panes.agentRecord(snapshot), columns: ["id"], json: json)
                }
            case .start(let selector, let threadSelector):
                let project = try await project(selector, client: client, target: target)
                let thread = try await thread(threadSelector, in: project, client: client)
                guard case .thread(let snapshot) = try await client.project(.startThread(project: project.id, thread: thread))
                else { throw CLIError("invalid reply from the server") }
                Output.record(Panes.agentRecord(snapshot), columns: ["id"], json: json)
            case .list(let selector, let includeArchived):
                let project = try await project(selector, client: client, target: target)
                let reply = try await client.project(.listThreads(project: project.id))
                guard case .threads(let all) = reply else { throw CLIError("invalid reply from the server") }
                let threads = includeArchived ? all : all.filter { !$0.archived }
                Output.list(threads.map(record), columns: listColumns, json: json)
            case .open(let selector, let threadSelector):
                let project = try await project(selector, client: client, target: target)
                let thread = try await Agents.resolve(threadSelector, client: client)
                guard case .thread(let snapshot) = try await client.project(.openThread(project: project.id, thread: thread))
                else { throw CLIError("invalid reply from the server") }
                Output.record(Panes.agentRecord(snapshot), columns: ["id"], json: json)
            case .archive(let selector, let threadSelector, let archived):
                let project = try await project(selector, client: client, target: target)
                let thread = try await Agents.resolve(threadSelector, client: client)
                _ = try await client.project(.archiveThread(project: project.id, thread: thread, archived: archived))
                Output.ok(json: json)
            case .status(let selector, let threadSelector):
                let project = try await project(selector, client: client, target: target)
                let thread = try await Agents.resolve(threadSelector, client: client)
                guard case .lanes(let lanes) = try await client.project(.laneStatus(project: project.id, thread: thread))
                else { throw CLIError("invalid reply from the server") }
                if lanes.isEmpty, !json { throw CLIError("the thread works in the project's folder; it has no lane") }
                Output.list(lanes.map(record), columns: ["name", "branch", "base", "ahead", "behind", "files",
                                                         "uncommitted", "merged", "basebehind", "directory"], json: json)
            case .merge(let selector, let threadSelector, let clean):
                let project = try await project(selector, client: client, target: target)
                let thread = try await Agents.resolve(threadSelector, client: client)
                guard case .merged(let outcomes, _) = try await client.project(.mergeThread(project: project.id,
                                                                                            thread: thread, clean: clean))
                else { throw CLIError("invalid reply from the server") }
                Output.list(outcomes.map(record), columns: ["name", "branch", "base", "result", "message"], json: json)
                if let failed = outcomes.first(where: { $0.result == .conflicts || $0.result == .blocked }) {
                    throw CLIError(failed.result == .conflicts
                        ? "nothing merged: \(failed.name) conflicts in \(failed.files.joined(separator: ", "))"
                        : "nothing merged: \(failed.message ?? "\(failed.name) can't merge")")
                }
            case .clean(let selector, let threadSelector, let force):
                let project = try await project(selector, client: client, target: target)
                let thread = try await Agents.resolve(threadSelector, client: client)
                _ = try await client.project(.cleanThread(project: project.id, thread: thread, force: force))
                Output.ok(json: json)
            case .diff(let selector, let threadSelector):
                let project = try await project(selector, client: client, target: target)
                let thread = try await Agents.resolve(threadSelector, client: client)
                guard case .diff(let diffs) = try await client.project(.threadDiff(project: project.id, thread: thread))
                else { throw CLIError("invalid reply from the server") }
                if json {
                    Output.json(.array(diffs.map(record)))
                } else {
                    if diffs.isEmpty { throw CLIError("the thread works in the project's folder; it has no lane") }
                    for diff in diffs { printDiff(diff) }
                }
            case let .send(selector, threadSelector, text, profile, providerName, model, effort, excludeProviders):
                let project = try await project(selector, client: client, target: target)
                let thread = try await Agents.resolve(threadSelector, client: client)
                let (provider, providerID) = try await provider(providerName, client: client)
                let request = ProjectRequest.sendThread(
                    project: project.id, thread: thread, prompt: text, profile: profile, provider: provider,
                    providerID: providerID, model: model, effort: effort,
                    excludeProviders: excludeProviders.isEmpty ? nil : excludeProviders)
                do { try request.validate() } catch {
                    throw CLIError("the message or options are too long, or hold characters a thread can't take")
                }
                guard case .thread(let snapshot) = try await client.project(request)
                else { throw CLIError("invalid reply from the server") }
                Output.record(Panes.agentRecord(snapshot), columns: ["id"], json: json)
            case .delete(let selector, let threadSelector, let force):
                let project = try await project(selector, client: client, target: target)
                let thread = try await thread(threadSelector, in: project, client: client)
                _ = try await client.project(.deleteThread(project: project.id, thread: thread, force: force))
                Output.ok(json: json)
            }
        }
    }

    /// The thread `selector` names, a queued one too, which no agent runs yet.
    static func thread(_ selector: String, in project: RepositoryDescriptor, client: ServerClient) async throws -> SessionId {
        if let id = SessionId(string: selector) { return id }
        guard SessionSelector.isValid(selector) else { return try await Agents.resolve(selector, client: client) }
        guard case .threads(let threads) = try await client.project(.listThreads(project: project.id)) else {
            throw CLIError("invalid reply from the server")
        }
        return try SessionSelector.resolve(selector, among: threads.map(\.id))
    }

    static let listColumns = ["id", "name", "status", "provider", "model", "profile", "group", "lane", "title", "note"]

    /// The project `selector` names, else the one this command runs in, checked to be a project.
    /// A thread working in a lane's worktree finds its project from `TAB_PROJECT_ID`.
    static func project(_ selector: String?, client: ServerClient, target: Target,
                        environment: [String: String] = ProcessInfo.processInfo.environment) async throws -> RepositoryDescriptor {
        let all = try await client.catalog().repositories
        if selector == nil, let id = hostingProject(server: client.server.server, environment: environment),
           let project = all.first(where: { $0.id == id }), project.isProject {
            return project
        }
        if let selector {
            return try selectProject(selector, in: all, local: !target.isRemote)
        }
        let own = try await Sessions.ownRepository(client: client)
        guard own.isProject else {
            throw CLIError("this command doesn't run in a project; give one with --project")
        }
        return own
    }

    /// Resolves a project by ID, name or directory, ignoring non-project repositories of the same name.
    static func selectProject(_ selector: String, in repositories: [RepositoryDescriptor],
                              local: Bool) throws -> RepositoryDescriptor {
        let projects = repositories.filter(\.isProject)
        do {
            return try Repositories.select(projects, selector, local: local)
        } catch let error as CLIError where error.message.hasPrefix("ambiguous repository:") {
            throw CLIError("ambiguous project: \(selector); use its ID")
        } catch {
            if let other = try? Repositories.select(repositories.filter { !$0.isProject }, selector, local: local) {
                throw CLIError("\(other.name) isn't a project; start an agent there with tab pane new agent")
            }
            throw CLIError("project not found: \(selector)")
        }
    }

    /// Resolves a non-project repository for a thread's `--repo`, ignoring projects of the same name.
    static func repository(_ selector: String, client: ServerClient, target: Target) async throws -> RepositoryDescriptor {
        try selectRepository(selector, in: try await client.catalog().repositories, local: !target.isRemote)
    }

    static func selectRepository(_ selector: String, in repositories: [RepositoryDescriptor],
                                 local: Bool) throws -> RepositoryDescriptor {
        let nonProjects = repositories.filter { !$0.isProject }
        do {
            return try Repositories.select(nonProjects, selector, local: local)
        } catch let error as CLIError where error.message.hasPrefix("repository not found:") {
            if let project = try? Repositories.select(repositories.filter(\.isProject), selector, local: local) {
                throw CLIError("\(project.name) is a project; a thread works in repositories")
            }
            throw error
        }
    }

    /// The project of the Tab agent this command runs in, when its server set one and is this server.
    static func hostingProject(server: ServerId, environment: [String: String]) -> ProjectId? {
        guard let inherited = environment["TAB_SERVER_ID"].flatMap(ServerId.init(string:)), inherited == server else {
            return nil
        }
        return environment["TAB_PROJECT_ID"].flatMap(ProjectId.init(string:))
    }

    /// The provider kind and configuration `name` means: one of the server's provider IDs, else a
    /// kind. The server's router checks sign-in and usage and picks the account.
    static func provider(_ name: String?, client: ServerClient) async throws -> (AgentChatProvider?, String?) {
        guard let name else { return (nil, nil) }
        let configured = try await client.agentProviders().settings.providers
        if let config = configured.first(where: { $0.id == name }) { return (config.kind, config.id) }
        if let kind = AgentChatProvider(rawValue: name) { return (kind, nil) }
        let choices = configured.filter(\.enabled).map(\.id).joined(separator: ", ")
        throw CLIError("no provider \(name)" + (choices.isEmpty ? "" : "; the server has \(choices)"))
    }

    /// Starts a thread in `project` with `prompt` as its task. Server-side routing validates
    /// provider health and usage limits for explicit, profile and default starts alike.
    static func create(in project: RepositoryDescriptor, title: String?, prompt: String, provider name: String?,
                       model: String?, effort: AgentReasoningEffort?, profile: ProjectModelProfile? = nil,
                       excludeProviders: [String] = [], group: String? = nil, groupSize: Int? = nil,
                       notify: ProjectThreadNotify? = nil, repositories: [RepositoryId] = [], worktree: String? = nil,
                       openLane: Bool = false, allowStaleBase: Bool = false, after: [SessionId] = [],
                       check: String? = nil, merges: Bool = false,
                       client: ServerClient) async throws -> AgentChatSnapshot {
        let (provider, providerID) = try await self.provider(name, client: client)
        let thread = ProjectThreadCreate(
            project: project.id, title: title, prompt: prompt, provider: provider,
            providerID: providerID, model: model, effort: effort, profile: profile,
            excludeProviders: excludeProviders.isEmpty ? nil : excludeProviders,
            group: group, groupSize: groupSize, notify: notify, repositories: repositories, worktree: worktree,
            openLane: openLane, allowStaleBase: allowStaleBase, after: after, check: check, mergesWhenDone: merges)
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
            "status": .string(thread.phase?.rawValue ?? thread.status.rawValue),
            "latest": thread.latest.map(JSONValue.string) ?? .null,
            "provider": .string(thread.providerID ?? thread.provider.rawValue),
            "model": thread.model.map(JSONValue.string) ?? .null,
            "title": .string(thread.title),
            "note": thread.note.map(JSONValue.string) ?? .null,
            "stalledSince": thread.stalledSince.map { .string($0.formatted(.iso8601)) } ?? .null,
            "attention": thread.attention.map { .string($0.rawValue) } ?? .null,
            "turns": .int(Int64(thread.turnCount)),
            "archived": .bool(thread.archived),
            "profile": thread.profile.map { .string($0.rawValue) } ?? .null,
            "routingReason": thread.routingReason.map(JSONValue.string) ?? .null,
            "group": thread.group.map(JSONValue.string) ?? .null,
            "lanes": .array(thread.lanes.map(record)),
            "lane": laneSummary(thread.lanes).map(JSONValue.string) ?? .null,
            "parent": thread.parent.map { .string($0.description) } ?? .null,
        ])
    }

    /// A thread's lane in a few words: its branch and the repositories it spans.
    static func laneSummary(_ lanes: [ProjectLane]) -> String? {
        guard !lanes.isEmpty else { return nil }
        let names = lanes.map(\.name).joined(separator: ",")
        let branches = Set(lanes.compactMap(\.branch))
        guard branches.count == 1, let branch = branches.first else { return names }
        return lanes.count == 1 ? branch : "\(branch) (\(lanes.count) repos)"
    }

    static func record(_ diff: ProjectLaneDiff) -> JSONValue {
        .object([
            "repositoryId": .string(diff.repository.description),
            "name": .string(diff.name),
            "branch": diff.branch.map(JSONValue.string) ?? .null,
            "base": diff.base.map(JSONValue.string) ?? .null,
            "stat": .string(diff.stat),
            "diff": .string(diff.diff),
            "truncated": .bool(diff.truncated),
        ])
    }

    static func printDiff(_ diff: ProjectLaneDiff) {
        let range = [diff.branch, diff.base].compactMap { $0 }.joined(separator: " against ")
        Output.line("== \(diff.name)" + (range.isEmpty ? "" : " (\(range))") + " ==")
        let stat = diff.stat.trimmingCharacters(in: .newlines)
        Output.line(stat.isEmpty ? "no changes" : stat)
        let body = diff.diff.trimmingCharacters(in: .newlines)
        if !body.isEmpty { Output.line("\n" + body) }
        if diff.truncated { Output.line("[diff truncated]") }
        Output.line("")
    }

    static func record(_ lane: ProjectLane) -> JSONValue {
        .object([
            "repositoryId": .string(lane.repository.description),
            "worktreeId": .string(lane.worktree.description),
            "name": .string(lane.name),
            "directory": .string(lane.directory),
            "branch": lane.branch.map(JSONValue.string) ?? .null,
            "base": lane.base.map(JSONValue.string) ?? .null,
            "owned": .bool(lane.owned),
        ])
    }

    static func record(_ status: ProjectLaneStatus) -> JSONValue {
        guard case .object(var fields) = record(status.lane) else { return .null }
        fields["exists"] = .bool(status.exists)
        fields["ahead"] = .int(Int64(status.ahead))
        fields["behind"] = .int(Int64(status.behind))
        fields["files"] = .int(Int64(status.changedFiles))
        fields["uncommitted"] = .int(Int64(status.uncommitted))
        fields["merged"] = .bool(status.merged)
        fields["basebehind"] = .int(Int64(status.baseBehind))
        return .object(fields)
    }

    static func record(_ outcome: ProjectMergeOutcome) -> JSONValue {
        .object([
            "repositoryId": .string(outcome.repository.description),
            "name": .string(outcome.name),
            "branch": outcome.branch.map(JSONValue.string) ?? .null,
            "base": outcome.base.map(JSONValue.string) ?? .null,
            "result": .string(outcome.result.rawValue),
            "files": .array(outcome.files.map(JSONValue.string)),
            "message": outcome.message.map(JSONValue.string) ?? .null,
        ])
    }
}
