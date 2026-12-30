import Darwin
import Foundation
import TabCore
import TabProtocol

/// Git for server repositories: status, staging, commits, branches, remotes,
/// diffs, worktrees and pull requests, all through the `git` and `gh`
/// executables. Reads of one repository overlap; changes run one at a time.
public final class GitService: GitServiceProtocol, @unchecked Sendable {
    let catalog: WorktreeCatalog
    let events: ServiceEvents
    let git: GitCommand
    let github: GitHub
    let commands: BranchCommandRunner
    let operations = WorktreeOperations()
    let prepared: PreparedWorktrees

    private let repositoryLocks = LockTable<String, ReadWriteLock> { ReadWriteLock() }
    private let operationLocks = LockTable<OperationId, NSLock> { NSLock() }
    private let mutex = NSLock()
    private var receipts: [OperationId: Receipt] = [:]
    private var receiptOrder: [OperationId] = []
    private var watches: [ClientId: RepositoryWatch] = [:]

    static let maxReceipts = 256

    /// Writes text with the person's coding agent: instructions, input, folder.
    /// Set once before the server runs; without it, drafts are unsupported.
    public var writeText: (@Sendable (String, String, String) throws -> String)?

    /// What a worktree action answered, so a retry with the same operation
    /// id gets the same answer instead of acting twice.
    private struct Receipt {
        var owner: RepositoryId
        var intent: WorktreeIntent
        var result: Result<GitReply, Error>
    }

    /// `catalog` resolves repositories and records worktree repositories; `events`
    /// delivers `gitChanged` to watching clients.
    public convenience init(repositories catalog: WorktreeCatalog, events: ServiceEvents) {
        self.init(repositories: catalog, events: events, lookup: .system, commands: BranchCommandRunner())
    }

    init(repositories catalog: WorktreeCatalog, events: ServiceEvents, lookup: ExecutableLookup, commands: BranchCommandRunner) {
        self.catalog = catalog
        self.events = events
        self.git = GitCommand(lookup: lookup)
        self.github = GitHub(lookup: lookup)
        self.commands = commands
        prepared = PreparedWorktrees(git: git)
    }

    /// Lets the core refuse catalog changes and sessions that would race a
    /// worktree action.
    public var operationGuard: WorktreeOperationGuard { operations }

    public func handle(_ request: GitRequest, client: ClientId) async throws -> GitReply {
        try request.validate()
        return try await runBlocking { try self.perform(request, client: client) }
    }

    public func clientDisconnected(_ client: ClientId) {
        mutex.lock()
        let watch = watches.removeValue(forKey: client)
        mutex.unlock()
        watch?.stop()
    }

    // MARK: - Dispatch

    func perform(_ request: GitRequest, client: ClientId) throws -> GitReply {
        switch request.action {
        case .draftCommitMessage, .draftPullRequest:
            return try draft(request, client: client)
        case .worktree(let intent):
            return try worktree(owner: request.repository, intent: intent)
        case .branchSettings:
            return .branchSettings(try branchSettings(of: try root(of: request.repository)))
        case .unwatch:
            clientDisconnected(client)
            return .done
        case .watch:
            try watch(request.repository, client: client)
            return .done
        default:
            break
        }
        let repository = try catalog.repository(request.repository)
        let directory = repository.directory.rawValue
        // A distinct code, so clients can tell a gone worktree, which they may forget, from a failing one.
        if Catalog.isGone(repository) {
            throw ServiceError(.badPath, "The worktree's folder is gone; close its tab or run tab worktree remove to forget it")
        }
        guard Self.isDirectory(directory) else { throw ServiceError(.badPath, "The repository's folder is missing") }
        let repo = GitRepository(path: directory, git: git)
        if request.action == .initRepository {
            if repository.kind == .worktree { throw gitError("Cannot initialize a registered worktree") }
            let key = try repo.locate()?.common ?? canonical(directory) + "/.git"
            return try repositoryLocks.lock(for: key).writing {
                _ = try catalog.repository(request.repository)
                try git.run(directory, ["init"])
                return .done
            }
        }
        guard let location = try repo.locate() else {
            if request.action == .summary, repository.kind != .worktree { return .summary(nil) }
            throw gitError("Git worktree is missing")
        }
        if repository.kind == .worktree {
            guard let parentId = repository.parentId else { throw gitError("Missing worktree parent") }
            let parent = try catalog.repository(parentId)
            let member = GitRefs(directory).flatMap { own in GitRefs(parent.directory.rawValue).map(own.isWorktree) } == true
            if !member { _ = try validateMember(repo: parent.directory.rawValue, directory: directory) }
        }
        let root = GitRepository(path: location.topLevel, git: git)
        let lock = repositoryLocks.lock(for: location.common)
        let body = {
            // The repository may have been deleted while waiting for another operation.
            _ = try self.catalog.repository(request.repository)
            return try self.dispatch(request.action, repository: repository, repo: root, common: location.common)
        }
        return Self.isRead(request.action) ? try lock.reading(body) : try lock.writing(body)
    }

    /// Reads the changes under the repository's read lock, then has the agent
    /// write about them outside it, so a slow agent never holds up Git.
    private func draft(_ request: GitRequest, client: ClientId) throws -> GitReply {
        guard let writeText else { throw ServiceError(.unsupported, "Drafting isn't available on this server") }
        let directory = try catalog.repository(request.repository).directory.rawValue
        let instructions: String
        var input: String
        func read(_ action: GitAction) throws -> GitReply {
            try perform(GitRequest(repository: request.repository, action: action), client: client)
        }
        switch request.action {
        case .draftPullRequest(let base):
            guard case .status(let status) = try read(.status(local: true)) else { throw gitError("No status") }
            guard let target = base ?? status.defaultBranch else {
                throw gitError("This repository has no default branch to compare with")
            }
            guard case .rawDiff(let diff) = try read(.branchDiff(base: target, lineLimit: 4000)) else { throw gitError("No diff") }
            guard !diff.diff.isEmpty else { throw gitError("This branch has no commits beyond \(target)") }
            let log = (try? git.run(directory, ["log", "--no-color", "--format=- %s%n%b", "refs/remotes/origin/\(target)..HEAD"]))
                .map { String(decoding: $0, as: UTF8.self) } ?? ""
            instructions = AgentTextWriter.pullRequestInstructions
            input = "Branch: \(status.summary.branch ?? "HEAD") into \(target)\n\nCommits:\n\(log)\n\nDiff:\n\(diff.diff)"
        default:
            guard case .changesPreview(let staged) = try read(.stagedPreview(lineLimit: 4000)) else { throw gitError("No diff") }
            var preview = staged
            if staged.diff.diff.isEmpty, case .changesPreview(let all) = try read(.changesPreview(lineLimit: 4000)) {
                preview = all
            }
            guard !preview.diff.diff.isEmpty else { throw gitError("There are no changes to describe") }
            instructions = AgentTextWriter.commitInstructions
            input = preview.diff.diff
            if let recent = try? git.run(directory, ["log", "--no-color", "-8", "--format=%s"]) {
                input = "Recent commit subjects, for the repository's style:\n\(String(decoding: recent, as: UTF8.self))\nDiff:\n" + input
            }
        }
        let draft = GitDraft(parsing: try writeText(instructions, input, directory))
        guard !draft.title.isEmpty else { throw gitError("The agent didn't write a title") }
        return .draft(draft)
    }

    static func isRead(_ action: GitAction) -> Bool {
        switch action {
        case .summary, .branches, .changes, .worktrees, .worktreeHooks, .branchSettings, .inspectRemoval, .status, .repoInfo,
             .remoteBranches, .log, .graph, .diff, .rawDiff, .branchDiff, .changesPreview, .stagedPreview:
            return true
        case .pullRequest(let action):
            switch action {
            case .info, .number, .diff, .list, .preview: return true
            default: return false
            }
        default:
            return false
        }
    }

    private func dispatch(_ action: GitAction, repository: RepositoryDescriptor, repo: GitRepository,
                          common: String) throws -> GitReply {
        switch action {
        case .summary: return .summary(try repo.summary())
        case .branches: return .branches(try repo.branches(defaultBranch: configuredDefaultBranch(repository)))
        case .changes: return .changes(try repo.changes())
        case .status(let local):
            let pullRequest: GitPullRequest? = local ? nil : {
                if case .pullRequest(let info)? = try? github.apply(.info, in: repo) { return info }
                return nil
            }()
            // One `git status` serves both the summary and the files.
            let status = try repo.status()
            let configured = configuredDefaultBranch(repository)
            // A local status never reaches a remote or `gh`: only what the repository already knows.
            let defaultBranch = configured ?? (local ? repo.localDefaultBranch() : github.defaultBranch(repo, common: common))
            return .status(GitStatus(summary: try repo.summary(of: status),
                                     defaultBranch: defaultBranch,
                                     branches: try repo.branches(defaultBranch: configured),
                                     files: try repo.fileStatus(of: status.files), pullRequest: pullRequest))
        case .repoInfo: return .repoInfo(try repo.repoInfo())
        case .remoteBranches: return .remoteBranches(try repo.remoteBranches())
        case .log(let maxCount, let skip): return .log(try repo.log(maxCount: maxCount, skip: skip))
        case .graph(let maxCount, let skip):
            return .log(try repo.log(maxCount: maxCount, skip: skip, everyBranch: true))
        case .diff(let request): return try repo.diff(request, raw: false)
        case .rawDiff(let request): return try repo.diff(request, raw: true)
        case .branchDiff(let base, let lineLimit):
            return .rawDiff(try repo.branchDiff(base: base, lineLimit: lineLimit))
        case .changesPreview(let lineLimit):
            return .changesPreview(try repo.preview(lineLimit: lineLimit, staged: false))
        case .stagedPreview(let lineLimit):
            return .changesPreview(try repo.preview(lineLimit: lineLimit, staged: true))
        case .commitAll(let message, let expectedHead, let expectedTree):
            return .commit(try repo.commitAll(message: message, expectedHead: expectedHead,
                                              expectedTree: expectedTree))
        case .commitStaged(let message, let expectedHead, let expectedTree):
            return .commit(try repo.commitStaged(message: message, expectedHead: expectedHead,
                                                 expectedTree: expectedTree))
        case .publishBranch(let branch, let destination):
            try repo.publish(branch: branch, expected: destination)
            return .done
        case .switchToBase(let base): return .baseSwitch(try repo.switchToBase(base))
        case .pullRequest(let action):
            return try github.apply(action, in: repo, defaultBranch: configuredDefaultBranch(repository))
        case .commit(let message, let stageAll, let amend):
            return .commit(try repo.commit(message: message, stageAll: stageAll, amend: amend))
        case .push(let setUpstream): try repo.push(setUpstream: setUpstream)
        case .pull: try repo.pull()
        case .fetch: try repo.fetch()
        case .checkout(let hash): try repo.checkout(hash)
        case .cherryPick(let hash): try repo.cherryPick(hash)
        case .revert(let hash): try repo.revert(hash)
        case .createTag(let name, let hash): try repo.createTag(name: name, hash: hash)
        case .switchBranch(let branch): try repo.switchBranch(branch)
        case .createBranch(let branch): try repo.createBranch(branch)
        case .deleteBranch(let branch): try repo.deleteLocalBranch(branch, force: false)
        case .deleteLocalBranch(let name, let force): try repo.deleteLocalBranch(name, force: force)
        case .deleteRemoteBranch(let branch): try repo.deleteRemoteBranch(branch)
        case .stage(let paths): try repo.apply(.stage, to: paths)
        case .unstage(let paths): try repo.apply(.unstage, to: paths)
        case .discard(let paths): try repo.apply(.discard, to: paths)
        case .worktrees:
            let children = catalog.children(of: repository.id)
            return .worktrees(try repo.worktrees().filter { !PreparedWorktrees.isPrepared($0.directory.rawValue) }.map { worktree in
                var worktree = worktree
                let directory = canonical(worktree.directory.rawValue)
                worktree.registered = children.first { canonical($0.directory.rawValue) == directory }?.id
                return worktree
            })
        case .worktreeHooks(let teardown):
            let settings = try commands.settings(of: try root(of: repository.id))
            let list = teardown ? settings.worktreeCommands.close : settings.worktreeCommands.open
            return .worktreeHooks(list.map { WorktreeHook(command: $0.command, name: $0.name, repository: $0.repository) })
        case .inspectRemoval: return .removal(try inspectRemoval(repository))
        case .worktree, .branchSettings, .initRepository, .watch, .unwatch, .draftCommitMessage, .draftPullRequest:
            throw ServiceError(.badRequest, "Unsupported Git action")
        }
        return .done
    }

    // MARK: - Watching

    private func watch(_ repositoryId: RepositoryId, client: ClientId) throws {
        let repository = try catalog.repository(repositoryId)
        let repo = GitRepository(path: repository.directory.rawValue, git: git)
        var watch: RepositoryWatch?
        if Self.isDirectory(repo.path), try repo.isRepository() {
            let events = self.events
            watch = try RepositoryWatch(roots: try RepositoryWatch.roots(of: repo)) {
                events.send(.gitChanged(repository: repositoryId), to: client)
            }
        }
        mutex.lock()
        let previous = watches.removeValue(forKey: client)
        if let watch { watches[client] = watch }
        mutex.unlock()
        previous?.stop()
    }

    // MARK: - Branch settings

    /// The repository that owns `repository`'s settings: its parent for a worktree.
    func root(of repository: RepositoryId) throws -> RepositoryDescriptor {
        let descriptor = try catalog.repository(repository)
        return try descriptor.parentId.map { try catalog.repository($0) } ?? descriptor
    }

    /// The settings of `root` the server acts on: until the person trusts the
    /// repository with its settings, neither its commands nor where its
    /// worktrees go and what they clone come from its own file, only from the user's.
    func branchSettings(of root: RepositoryDescriptor) throws -> BranchSettings {
        let settings = try commands.settings(of: root)
        guard root.runsSettingsCommands != true else { return settings }
        let user: TabConfig
        do {
            user = try TabConfig.load(commands.userFile.path, repository: false)
        } catch let error as SettingsError {
            throw gitError("Invalid \(error.description)")
        }
        return TabConfig.untrusted(settings, user: user)
    }

    /// The default branch the repository's settings name; nil when they name
    /// none or can't be read, so a broken file never breaks Git.
    func configuredDefaultBranch(_ repository: RepositoryDescriptor) -> String? {
        let folder = (try? repository.parentId.map { try catalog.repository($0) } ?? repository)?.directory.rawValue
        return folder.flatMap { try? commands.settings(repositoryDirectory: $0).defaultBranch }
    }

    public func runDefaultBranchCommands(_ repository: RepositoryDescriptor, closing: Bool) {
        guard !repository.home, repository.kind == nil, repository.parentId == nil else { return }
        let directory = repository.directory.rawValue
        // The catalog's copy: a removed repository is gone from it, so this one says what it allowed.
        let root = repository
        DispatchQueue.global(qos: .utility).async { [commands, git, events] in
            do {
                let settings = try commands.settings(of: root)
                let list = closing ? settings.defaultBranchCommands.close : settings.defaultBranchCommands.open
                guard !list.isEmpty else { return }
                guard Self.isDirectory(directory) else { throw gitError("its folder is missing") }
                let branch = git.optionalText(directory, ["branch", "--show-current"]) ?? ""
                try commands.run(list, in: directory, variables: BranchCommandRunner.variables(
                    repository: directory, directory: directory, branch: branch))
            } catch {
                let message = "“\(repository.name)”: its \(closing ? "close" : "open") commands failed: \((error as? ServiceError)?.message ?? String(describing: error))"
                ServerLog.error(message)
                events.broadcast(.branchCommandsFailed(repository: repository.id, message: message))
            }
        }
    }

    // MARK: - Helpers

    static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// The worktree of `repository` whose folder is `directory`.
    func validateMember(repo: String, directory: String) throws -> GitWorktree {
        let target = canonical(directory)
        if let refs = GitRefs(directory), let parent = GitRefs(repo), refs.isWorktree(of: parent), let head = refs.head {
            var entry = GitWorktree(directory: ServerPath(target), head: refs.commit)
            if case .branch(let name) = head { entry.branch = name } else { entry.detached = true }
            entry.locked = FileManager.default.fileExists(atPath: refs.directory + "/locked")
            return entry
        }
        guard let entry = try GitRepository(path: repo, git: git).worktrees().first(where: {
            canonical($0.directory.rawValue) == target
        }) else { throw gitError("Directory is not a registered Git worktree") }
        return entry
    }

    func lock(forRepository path: String) throws -> ReadWriteLock {
        repositoryLocks.lock(for: try GitRepository(path: path, git: git).commonDirectory())
    }

    /// Runs a worktree action once per operation id; retries get the first answer.
    private func worktree(owner: RepositoryId, intent: WorktreeIntent) throws -> GitReply {
        let token = operationLocks.lock(for: intent.operation)
        token.lock()
        defer { token.unlock() }
        mutex.lock()
        let previous = receipts[intent.operation]
        mutex.unlock()
        if let previous {
            guard previous.owner == owner, previous.intent == intent else {
                throw gitError("Operation token reused with different worktree request")
            }
            return try previous.result.get()
        }
        let result = Result { try performWorktree(owner: owner, intent: intent) }
        mutex.lock()
        receipts[intent.operation] = Receipt(owner: owner, intent: intent, result: result)
        receiptOrder.append(intent.operation)
        if receiptOrder.count > Self.maxReceipts { receipts.removeValue(forKey: receiptOrder.removeFirst()) }
        mutex.unlock()
        return try result.get()
    }
}
