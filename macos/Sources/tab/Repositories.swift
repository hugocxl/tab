import Foundation
import TabClient
import TabCore
import TabProtocol

/// `repository` and `worktree`.
enum Repositories {
    static func run(_ command: CLIRepository, client: ServerClient, target: Target, json: Bool) async throws {
        switch command {
        case .list:
            let repositories = ordered(try await client.catalog().repositories)
            Output.list(repositories.map(record), columns: ["id", "name", "directory"], json: json)
        case .new(let directory, let name, let create, let reuse):
            var directory = try target.directory(directory)
            if create { try await makeDirectory(directory, client: client, target: target) }
            if !target.isRemote {
                guard Paths.isDirectory(directory), let canonical = Paths.canonical(directory) else {
                    throw CLIError("repository directory must exist")
                }
                directory = canonical
            }
            let repositories = try await client.catalog().repositories
            if reuse, let existing = existing(repositories, directory: directory, local: !target.isRemote) {
                return Output.record(record(existing), columns: ["id", "name"], json: json)
            }
            var repository = RepositoryDescriptor.new(directory: ServerPath(directory))
            if let name { repository.name = name.trimmingCharacters(in: .whitespaces) }
            try await mutate(.create(repository), client: client)
            Output.record(record(repository), columns: ["id", "name"], json: json)
        case .rename(let selector, let name):
            let repository = try await resolve(selector, client: client, target: target)
            try await mutate(.rename(repository: repository.id, name: name), client: client)
            Output.ok(json: json)
        case .remove(let selector):
            let repository = try await resolve(selector, client: client, target: target)
            try await mutate(.delete(repository.id), client: client)
            Output.ok(json: json)
        }
    }

    /// Home first, then each repository followed by its worktrees.
    static func ordered(_ repositories: [RepositoryDescriptor]) -> [RepositoryDescriptor] {
        let tops = Set(repositories.filter { $0.parentId == nil }.map(\.id))
        var roots: [RepositoryDescriptor] = []
        var children: [RepositoryId: [RepositoryDescriptor]] = [:]
        for repository in repositories {
            if let parent = repository.parentId, tops.contains(parent) {
                children[parent, default: []].append(repository)
            } else {
                roots.append(repository)
            }
        }
        let homeFirst = roots.filter(\.home) + roots.filter { !$0.home }
        return homeFirst.flatMap { [$0] + (children[$0.id] ?? []) }
    }

    /// A repository by ID, unique name (ignoring case) or directory.
    static func resolve(_ selector: String, client: ServerClient, target: Target) async throws -> RepositoryDescriptor {
        try select(try await client.catalog().repositories, selector, local: !target.isRemote)
    }

    static func select(_ repositories: [RepositoryDescriptor], _ selector: String, local: Bool) throws -> RepositoryDescriptor {
        if let id = RepositoryId(string: selector) {
            guard let repository = repositories.first(where: { $0.id == id }) else {
                throw CLIError("repository not found: \(selector)")
            }
            return repository
        }
        let path = local ? Paths.absolute(selector) : selector
        let canonical = local ? Paths.canonical(path) : nil
        let matches = repositories.filter { repository in
            repository.name.caseInsensitiveCompare(selector) == .orderedSame
                || repository.directory.rawValue == path
                || (canonical != nil && Paths.canonical(repository.directory.rawValue) == canonical)
        }
        guard let found = matches.first else { throw CLIError("repository not found: \(selector)") }
        guard matches.count == 1 else { throw CLIError("ambiguous repository: \(selector); use its ID") }
        return found
    }

    /// The repository already in `directory`, preferring one that isn't a worktree.
    static func existing(_ repositories: [RepositoryDescriptor], directory: String, local: Bool) -> RepositoryDescriptor? {
        let matches = repositories.filter { repository in
            repository.directory.rawValue == directory
                || (local && Paths.canonical(repository.directory.rawValue) == directory)
        }
        return matches.first { $0.parentId == nil } ?? matches.first
    }

    /// The repository for this computer's `folder`: one already there, or a new one.
    static func folderRepository(_ folder: String, client: ServerClient) async throws -> RepositoryDescriptor {
        let repositories = try await client.catalog().repositories
        if let repository = existing(repositories, directory: folder, local: true) { return repository }
        let repository = RepositoryDescriptor.new(directory: ServerPath(folder))
        try await mutate(.create(repository), client: client)
        return repository
    }

    static func record(_ repository: RepositoryDescriptor) -> JSONValue {
        .object([
            "id": .string(repository.id.description),
            "name": .string(repository.name),
            "directory": .string(repository.directory.rawValue),
            "home": .bool(repository.home),
            "parentId": repository.parentId.map { .string($0.description) } ?? .null,
            "kind": repository.kind.map { .string($0.rawValue) } ?? .null,
        ])
    }

    static func mutate(_ mutation: RepositoryMutation, client: ServerClient) async throws {
        do {
            try mutation.validate()
        } catch {
            throw CLIError("invalid repository: \(error.rawValue)")
        }
        _ = try await client.mutateRepository(RepositoryIntent(mutation: mutation))
    }

    /// Creates `directory` and its parents; another computer's by running
    /// mkdir in its Home.
    static func makeDirectory(_ directory: String, client: ServerClient, target: Target) async throws {
        guard target.isRemote else {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            return
        }
        let home = try await client.catalogPage().home
        let result = try await client.exec(ExecRequest(job: 1, repository: home, argv: ["mkdir", "-p", "--", directory],
                                                       timeoutMs: 30000))
        guard result.exitCode == 0, !result.timedOut, !result.cancelled else {
            throw CLIError("could not create \(directory): \(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    // MARK: Worktrees

    static func worktree(_ command: CLIWorktree, client: ServerClient, target: Target, json: Bool) async throws {
        switch command {
        case .list(let selector):
            let root = try await root(selector, client: client, target: target)
            guard case .worktrees(let worktrees) = try await client.git(GitRequest(repository: root.id, action: .worktrees))
            else { throw CLIError("unexpected worktree list reply") }
            Output.list(worktrees.map(worktreeRecord), columns: ["repositoryId", "branch", "directory"], json: json)
        case .new(let repository, let name, let branch, let base, let directory):
            let root = try await root(repository, client: client, target: target)
            let settings = try await branchSettings(root, client: client)
            let folder = try await worktreeDirectory(directory, root: root, branch: branch, settings: settings,
                                                     client: client, target: target)
            let start: String? = switch base {
            case .defaultBranch: settings.defaultBranch ?? "HEAD"
            case .ref(let ref): ref
            case .existing: nil
            }
            try await create(.create(repository: RepositoryId(), directory: ServerPath(folder), branch: branch, base: start),
                             root: root, name: name, client: client, json: json)
        case .pullRequest(let repository, let number, let name, let directory):
            let root = try await root(repository, client: client, target: target)
            let settings = try await branchSettings(root, client: client)
            let folder = try await worktreeDirectory(directory, root: root, branch: name ?? "pr-\(number)",
                                                     settings: settings, client: client, target: target)
            try await create(.checkoutPullRequest(repository: RepositoryId(), directory: ServerPath(folder), number: number),
                             root: root, name: name, client: client, json: json)
        case .register(let repository, let directory):
            let root = try await root(repository, client: client, target: target)
            let action = WorktreeAction.register(repository: RepositoryId(), directory: ServerPath(try target.directory(directory)))
            guard case .repository(let registered) = try await client.git(
                GitRequest(repository: root.id, action: .worktree(WorktreeIntent(action: action))))
            else { throw CLIError("unexpected worktree registration reply") }
            Output.record(record(registered), columns: ["id", "name", "directory"], json: json)
        case .prune(let selector, let days, let apply):
            try await prune(selector, olderThanDays: days, apply: apply, client: client, target: target, json: json)
        case .remove(let selector, let force):
            let repository = try await resolve(selector, client: client, target: target)
            guard repository.parentId != nil else { throw CLIError("repository is not a worktree") }
            let inspected: GitReply
            do {
                inspected = try await client.git(GitRequest(repository: repository.id, action: .inspectRemoval))
            } catch let error as ClientError where error.serverCode == .badPath {
                // Its folder is already gone, so nothing is deleted: Tab forgets it, its tabs and terminals.
                try await mutate(.pruneWorktree(repository.id), client: client)
                return Output.ok(json: json)
            }
            guard case .removal(let expected) = inspected else { throw CLIError("unexpected worktree inspection reply") }
            if !force, !expected.losses.isEmpty {
                throw CLIError("removing \(repository.name) deletes its folder, and " + expected.losses.joined(separator: "; ")
                    + ". Its branch stays. Ask the user, and with their yes run it again with --force")
            }
            let reply = try await client.git(GitRequest(repository: repository.id, action: .worktree(
                WorktreeIntent(action: .remove(expected: expected), options: WorktreeOptions(runCommands: true)))))
            Output.ok(json: json)
            if case .commandsFailed(let message) = reply {
                throw CLIError("worktree removed, but its close commands failed: \(message)")
            }
        }
    }

    /// Lists, or with `apply` removes, the worktrees `pruneReason` lets go, and forgets
    /// those whose folder is gone. Worktrees whose removal would lose work, with
    /// terminals running, or with a tab open in Tab always stay.
    static func prune(_ selector: String, olderThanDays days: Int?, apply: Bool, client: ServerClient,
                      target: Target, json: Bool) async throws {
        let root = try await root(selector, client: client, target: target)
        let worktrees = try await client.catalog().repositories.filter { $0.parentId == root.id && $0.kind == .worktree }
        let open = Set(try await client.tabs().repositories.filter { !$0.tabs.isEmpty }.map(\.repository))
        var rows: [JSONValue] = []
        var removable = 0
        for worktree in worktrees {
            var keep: String?
            var reason: String?
            let inspected: Result<GitReply, Error>
            do {
                inspected = .success(try await client.git(GitRequest(repository: worktree.id, action: .inspectRemoval)))
            } catch {
                inspected = .failure(error)
            }
            if case .failure(let error as ClientError) = inspected, error.serverCode == .badPath {
                if open.contains(worktree.id) {
                    keep = "its folder is gone; close its tab to forget it"
                } else {
                    reason = "its folder is gone"
                    if apply {
                        do {
                            try await mutate(.pruneWorktree(worktree.id), client: client)
                        } catch {
                            keep = "couldn't be forgotten: \(CLI.message(error))"
                            reason = nil
                        }
                    }
                }
            } else if open.contains(worktree.id) {
                keep = "has a tab open"
            } else if try await client.allRepositorySessions(worktree.id).contains(where: { $0.status == .live || $0.status == .starting }) {
                // Removing ends them: a background terminal, or a project thread's agent at work.
                keep = "has terminals running"
            } else if case .success(.removal(let removal)) = inspected {
                if !removal.losses.isEmpty {
                    keep = removal.losses.joined(separator: "; ")
                } else {
                    let summary: GitSummary? = if case .summary(let value)? = try? await client.git(
                        GitRequest(repository: worktree.id, action: .summary)) { value } else { nil }
                    let pullRequest: GitPullRequest? = if case .pullRequest(let value)? = try? await client.git(
                        GitRequest(repository: worktree.id, action: .pullRequest(.info))) { value } else { nil }
                    reason = WorktreePrune.reason(summary, pullRequest: pullRequest, olderThanDays: days)
                    if reason != nil, apply {
                        do {
                            _ = try await client.git(GitRequest(repository: worktree.id, action: .worktree(
                                WorktreeIntent(action: .remove(expected: removal), options: WorktreeOptions(runCommands: true)))))
                        } catch {
                            keep = "couldn't be removed: \(CLI.message(error))"
                            reason = nil
                        }
                    }
                }
            } else {
                keep = "couldn't be inspected"
            }
            guard reason != nil || keep != nil else { continue }
            if reason != nil { removable += 1 }
            rows.append(.object([
                "worktree": .string(worktree.name),
                "action": .string(reason != nil ? (apply ? "removed" : "would remove") : "kept"),
                "why": .string(reason ?? keep ?? ""),
            ]))
        }
        Output.list(rows, columns: ["worktree", "action", "why"], json: json)
        if !apply, removable > 0 {
            FileHandle.standardError.write(Data("Run again with --yes to remove them.\n".utf8))
        }
    }

    /// The repository at `selector`, or its parent when it is a worktree.
    static func root(_ selector: String, client: ServerClient, target: Target) async throws -> RepositoryDescriptor {
        let repositories = try await client.catalog().repositories
        let repository = try select(repositories.filter { !$0.isProject }, selector, local: !target.isRemote)
        guard let parent = repository.parentId else { return repository }
        guard let root = repositories.first(where: { $0.id == parent }) else {
            throw CLIError("the parent of \(selector) no longer exists")
        }
        return root
    }

    /// `root`'s branch settings.
    static func branchSettings(_ root: RepositoryDescriptor, client: ServerClient) async throws -> BranchSettings {
        guard case .branchSettings(let settings) = try await client.git(GitRequest(repository: root.id,
                                                                                action: .branchSettings))
        else { throw CLIError("unexpected settings reply") }
        return settings
    }

    /// `directory`, else where the settings put a worktree on `branch`, in
    /// the server's home folder.
    static func worktreeDirectory(_ directory: String?, root: RepositoryDescriptor, branch: String, settings: BranchSettings,
                                  client: ServerClient, target: Target) async throws -> String {
        if let directory { return try target.directory(directory) }
        let home: String
        if target.isRemote {
            let repositories = try await client.catalog().repositories
            guard let serverHome = repositories.first(where: \.home)?.directory.rawValue else {
                throw CLIError("the server has no Home repository; give --directory")
            }
            home = serverHome
        } else {
            home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        }
        do {
            return try TabConfig.worktreeDirectory(location: settings.worktreeLocation, repositoryName: root.name,
                                                   repositoryDirectory: root.directory.rawValue, branch: branch, home: home)
        } catch let error as SettingsError {
            throw CLIError("invalid \(error.description)")
        }
    }

    static func create(_ action: WorktreeAction, root: RepositoryDescriptor, name: String?,
                       client: ServerClient, json: Bool) async throws {
        let (repository, failure) = try await makeWorktree(action, root: root, name: name, client: client)
        Output.record(record(repository), columns: ["id", "name", "directory"], json: json)
        if let failure { throw CLIError("worktree created, but its open commands failed: \(failure)") }
    }

    /// A new worktree of `root` on the branch `name`, from its HEAD, where the
    /// settings put worktrees, running their open commands: where `pane new agent
    /// --worktree` starts an agent.
    static func newWorktree(_ name: String, of repository: RepositoryDescriptor, client: ServerClient,
                            target: Target) async throws -> RepositoryDescriptor {
        let root = try await root(repository.id.description, client: client, target: target)
        let settings = try await branchSettings(root, client: client)
        let folder = try await worktreeDirectory(nil, root: root, branch: name, settings: settings, client: client,
                                                 target: target)
        let (created, failure) = try await makeWorktree(
            .create(repository: RepositoryId(), directory: ServerPath(folder), branch: name, base: "HEAD"),
            root: root, name: name, client: client)
        if let failure { throw CLIError("worktree \(created.name) created, but its open commands failed: \(failure)") }
        return created
    }

    /// Creates the worktree `action` describes, running its open commands, and
    /// returns its repository and, when the worktree exists but a command failed, why.
    static func makeWorktree(_ action: WorktreeAction, root: RepositoryDescriptor, name: String?,
                             client: ServerClient) async throws -> (RepositoryDescriptor, String?) {
        // A pull request's worktree starts under the branch name the server
        // prepares, since the server checks out that name; it is renamed once
        // it exists.
        let requested: String? = if case .checkoutPullRequest = action { nil } else { name }
        let options = WorktreeOptions(name: requested, runCommands: true)
        var repository: RepositoryDescriptor
        var failure: String?
        switch try await client.git(GitRequest(repository: root.id, action: .worktree(WorktreeIntent(action: action,
                                                                                                     options: options)))) {
        case .repository(let created): repository = created
        case .worktreeSetupFailed(let created, let message):
            repository = created
            failure = message
        default: throw CLIError("unexpected worktree creation reply")
        }
        if requested == nil, let name, name != repository.name {
            try await mutate(.rename(repository: repository.id, name: name), client: client)
            repository.name = name
        }
        return (repository, failure)
    }

    static func worktreeRecord(_ worktree: GitWorktree) -> JSONValue {
        .object([
            "repositoryId": worktree.registered.map { .string($0.description) } ?? .null,
            "branch": worktree.branch.map(JSONValue.string) ?? .null,
            "directory": .string(worktree.directory.rawValue),
            "head": worktree.head.map(JSONValue.string) ?? .null,
            "primary": .bool(worktree.primary),
            "locked": .bool(worktree.locked),
            "detached": .bool(worktree.detached),
            "prunable": .bool(worktree.prunable),
        ])
    }
}
