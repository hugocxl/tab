import Darwin
import Foundation
import TabCore
import TabProtocol

/// Git for server projects: status, staging, commits, branches, remotes,
/// diffs, worktrees and pull requests, all through the `git` and `gh`
/// executables. Reads of one repository overlap; changes run one at a time.
public final class GitService: GitServiceProtocol, @unchecked Sendable {
    let catalog: WorktreeCatalog
    let events: ServiceEvents
    let git: GitCommand
    let github: GitHub
    let commands: BranchCommandRunner
    let operations = WorktreeOperations()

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
        var owner: ProjectId
        var intent: WorktreeIntent
        var result: Result<GitReply, Error>
    }

    /// `catalog` resolves projects and records worktree projects; `events`
    /// delivers `gitChanged` to watching clients.
    public convenience init(projects catalog: WorktreeCatalog, events: ServiceEvents) {
        self.init(projects: catalog, events: events, lookup: .system, commands: BranchCommandRunner())
    }

    init(projects catalog: WorktreeCatalog, events: ServiceEvents, lookup: ExecutableLookup, commands: BranchCommandRunner) {
        self.catalog = catalog
        self.events = events
        self.git = GitCommand(lookup: lookup)
        self.github = GitHub(lookup: lookup)
        self.commands = commands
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
            return try worktree(owner: request.project, intent: intent)
        case .branchSettings:
            return .branchSettings(try commands.settings(projectDirectory: try root(of: request.project).directory.rawValue))
        case .unwatch:
            clientDisconnected(client)
            return .done
        case .watch:
            try watch(request.project, client: client)
            return .done
        default:
            break
        }
        let project = try catalog.project(request.project)
        let directory = project.directory.rawValue
        guard Self.isDirectory(directory) else { throw gitError("Project directory is missing") }
        let repository = GitRepository(path: directory, git: git)
        if request.action == .initRepository {
            if project.kind == .worktree { throw gitError("Cannot initialize a registered worktree") }
            let key = try repository.locate()?.common ?? canonical(directory) + "/.git"
            return try repositoryLocks.lock(for: key).writing {
                _ = try catalog.project(request.project)
                try git.run(directory, ["init"])
                return .done
            }
        }
        guard let location = try repository.locate() else {
            if request.action == .summary, project.kind != .worktree { return .summary(nil) }
            throw gitError("Git worktree is missing")
        }
        if project.kind == .worktree {
            guard let parentId = project.parentId else { throw gitError("Missing worktree parent") }
            let parent = try catalog.project(parentId)
            _ = try validateMember(repository: parent.directory.rawValue, directory: directory)
        }
        let root = GitRepository(path: location.topLevel, git: git)
        let lock = repositoryLocks.lock(for: location.common)
        let body = {
            // The project may have been deleted while waiting for another operation.
            _ = try self.catalog.project(request.project)
            return try self.dispatch(request.action, project: project, repository: root, common: location.common)
        }
        return Self.isRead(request.action) ? try lock.reading(body) : try lock.writing(body)
    }

    /// Reads the changes under the repository's read lock, then has the agent
    /// write about them outside it, so a slow agent never holds up Git.
    private func draft(_ request: GitRequest, client: ClientId) throws -> GitReply {
        guard let writeText else { throw ServiceError(.unsupported, "Drafting isn't available on this server") }
        let directory = try catalog.project(request.project).directory.rawValue
        let instructions: String
        var input: String
        func read(_ action: GitAction) throws -> GitReply {
            try perform(GitRequest(project: request.project, action: action), client: client)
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

    private func dispatch(_ action: GitAction, project: ProjectDescriptor, repository: GitRepository,
                          common: String) throws -> GitReply {
        switch action {
        case .summary: return .summary(try repository.summary())
        case .branches: return .branches(try repository.branches(defaultBranch: configuredDefaultBranch(project)))
        case .changes: return .changes(try repository.changes())
        case .status(let local):
            let pullRequest: GitPullRequest? = local ? nil : {
                if case .pullRequest(let info)? = try? github.apply(.info, in: repository) { return info }
                return nil
            }()
            // One `git status` serves both the summary and the files.
            let status = try repository.status()
            let configured = configuredDefaultBranch(project)
            return .status(GitStatus(summary: try repository.summary(of: status),
                                     defaultBranch: configured ?? github.defaultBranch(repository, common: common),
                                     branches: try repository.branches(defaultBranch: configured),
                                     files: try repository.fileStatus(of: status.files), pullRequest: pullRequest))
        case .repoInfo: return .repoInfo(try repository.repoInfo())
        case .remoteBranches: return .remoteBranches(try repository.remoteBranches())
        case .log(let maxCount, let skip): return .log(try repository.log(maxCount: maxCount, skip: skip))
        case .graph(let maxCount, let skip):
            return .log(try repository.log(maxCount: maxCount, skip: skip, everyBranch: true))
        case .diff(let request): return try repository.diff(request, raw: false)
        case .rawDiff(let request): return try repository.diff(request, raw: true)
        case .branchDiff(let base, let lineLimit):
            return .rawDiff(try repository.branchDiff(base: base, lineLimit: lineLimit))
        case .changesPreview(let lineLimit):
            return .changesPreview(try repository.preview(lineLimit: lineLimit, staged: false))
        case .stagedPreview(let lineLimit):
            return .changesPreview(try repository.preview(lineLimit: lineLimit, staged: true))
        case .commitAll(let message, let expectedHead, let expectedTree):
            return .commit(try repository.commitAll(message: message, expectedHead: expectedHead,
                                                    expectedTree: expectedTree))
        case .commitStaged(let message, let expectedHead, let expectedTree):
            return .commit(try repository.commitStaged(message: message, expectedHead: expectedHead,
                                                       expectedTree: expectedTree))
        case .publishBranch(let branch, let destination):
            try repository.publish(branch: branch, expected: destination)
            return .done
        case .switchToBase(let base): return .baseSwitch(try repository.switchToBase(base))
        case .pullRequest(let action):
            return try github.apply(action, in: repository, defaultBranch: configuredDefaultBranch(project))
        case .commit(let message, let stageAll, let amend):
            return .commit(try repository.commit(message: message, stageAll: stageAll, amend: amend))
        case .push(let setUpstream): try repository.push(setUpstream: setUpstream)
        case .pull: try repository.pull()
        case .fetch: try repository.fetch()
        case .checkout(let hash): try repository.checkout(hash)
        case .cherryPick(let hash): try repository.cherryPick(hash)
        case .revert(let hash): try repository.revert(hash)
        case .createTag(let name, let hash): try repository.createTag(name: name, hash: hash)
        case .switchBranch(let branch): try repository.switchBranch(branch)
        case .createBranch(let branch): try repository.createBranch(branch)
        case .deleteBranch(let branch): try repository.deleteLocalBranch(branch, force: false)
        case .deleteLocalBranch(let name, let force): try repository.deleteLocalBranch(name, force: force)
        case .deleteRemoteBranch(let branch): try repository.deleteRemoteBranch(branch)
        case .stage(let paths): try repository.apply(.stage, to: paths)
        case .unstage(let paths): try repository.apply(.unstage, to: paths)
        case .discard(let paths): try repository.apply(.discard, to: paths)
        case .worktrees:
            let children = catalog.children(of: project.id)
            return .worktrees(try repository.worktrees().map { worktree in
                var worktree = worktree
                let directory = canonical(worktree.directory.rawValue)
                worktree.registered = children.first { canonical($0.directory.rawValue) == directory }?.id
                return worktree
            })
        case .worktreeHooks(let teardown):
            let settings = try commands.settings(projectDirectory: try root(of: project.id).directory.rawValue)
            let list = teardown ? settings.worktreeCommands.close : settings.worktreeCommands.open
            return .worktreeHooks(list.map { WorktreeHook(command: $0.command, name: $0.name, project: $0.project) })
        case .inspectRemoval: return .removal(try inspectRemoval(project))
        case .worktree, .branchSettings, .initRepository, .watch, .unwatch, .draftCommitMessage, .draftPullRequest:
            throw ServiceError(.badRequest, "Unsupported Git action")
        }
        return .done
    }

    // MARK: - Watching

    private func watch(_ projectId: ProjectId, client: ClientId) throws {
        let project = try catalog.project(projectId)
        let repository = GitRepository(path: project.directory.rawValue, git: git)
        var watch: RepositoryWatch?
        if Self.isDirectory(repository.path), try repository.isRepository() {
            let events = self.events
            watch = try RepositoryWatch(roots: try RepositoryWatch.roots(of: repository)) {
                events.send(.gitChanged(project: projectId), to: client)
            }
        }
        mutex.lock()
        let previous = watches.removeValue(forKey: client)
        if let watch { watches[client] = watch }
        mutex.unlock()
        previous?.stop()
    }

    // MARK: - Branch settings

    /// The project that owns `project`'s settings: its parent for a worktree.
    func root(of project: ProjectId) throws -> ProjectDescriptor {
        let descriptor = try catalog.project(project)
        return try descriptor.parentId.map { try catalog.project($0) } ?? descriptor
    }

    /// The default branch the project's settings name; nil when they name
    /// none or can't be read, so a broken file never breaks Git.
    func configuredDefaultBranch(_ project: ProjectDescriptor) -> String? {
        let folder = (try? project.parentId.map { try catalog.project($0) } ?? project)?.directory.rawValue
        return folder.flatMap { try? commands.settings(projectDirectory: $0).defaultBranch }
    }

    public func runDefaultBranchCommands(_ project: ProjectDescriptor, closing: Bool) {
        guard !project.home, project.kind == nil, project.parentId == nil else { return }
        let directory = project.directory.rawValue
        DispatchQueue.global(qos: .utility).async { [commands, git, events] in
            do {
                let settings = try commands.settings(projectDirectory: directory)
                let list = closing ? settings.defaultBranchCommands.close : settings.defaultBranchCommands.open
                guard !list.isEmpty else { return }
                guard Self.isDirectory(directory) else { throw gitError("its folder is missing") }
                let branch = git.optionalText(directory, ["branch", "--show-current"]) ?? ""
                try commands.run(list, in: directory, variables: BranchCommandRunner.variables(
                    project: directory, directory: directory, branch: branch))
            } catch {
                let message = "“\(project.name)”: its \(closing ? "close" : "open") commands failed: \((error as? ServiceError)?.message ?? String(describing: error))"
                ServerLog.error(message)
                events.broadcast(.branchCommandsFailed(project: project.id, message: message))
            }
        }
    }

    // MARK: - Helpers

    static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// The worktree of `repository` whose folder is `directory`.
    func validateMember(repository: String, directory: String) throws -> GitWorktree {
        let target = canonical(directory)
        guard let entry = try GitRepository(path: repository, git: git).worktrees().first(where: {
            canonical($0.directory.rawValue) == target
        }) else { throw gitError("Directory is not a registered Git worktree") }
        return entry
    }

    func lock(forRepository path: String) throws -> ReadWriteLock {
        repositoryLocks.lock(for: try GitRepository(path: path, git: git).commonDirectory())
    }

    /// Runs a worktree action once per operation id; retries get the first answer.
    private func worktree(owner: ProjectId, intent: WorktreeIntent) throws -> GitReply {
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
