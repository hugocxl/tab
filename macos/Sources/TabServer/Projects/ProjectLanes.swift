import Foundation
import TabCore
import TabProtocol

/// A thread's lane: the repositories it works in, each a Git worktree the project made on
/// the lane's branch, or a repository or worktree used as it is. The project merges a lane
/// into each repository's base branch and removes the worktrees it made once their work is in.
extension Server {
    // MARK: Making lanes

    /// The lanes a new thread works in. With `worktree`, makes a worktree on that branch in
    /// each repository (the project's one linked repository when none are named); without,
    /// the thread works in the named repositories as they are. A failure removes the
    /// worktrees made so far.
    func makeLanes(project: ProjectId, config: ProjectConfig, repositories ids: [RepositoryId],
                   worktree: String?) throws -> [ProjectLane] {
        var ids = ids
        if ids.isEmpty, worktree != nil {
            let linked = config.repositories.filter { (try? catalog.repository($0.repository)) != nil }
            guard linked.count == 1 else {
                throw ServiceError(.badRequest, linked.isEmpty
                    ? "The project links no repository to make a worktree of; name one with --repo."
                    : "The project links several repositories; name the ones this thread works in with --repo.")
            }
            ids = [linked[0].repository]
        }
        let repositories = try ids.map { id -> RepositoryDescriptor in
            let repository = try catalog.repository(id)
            guard !repository.isProject, repository.id != project else {
                throw ServiceError(.badRequest, "\(repository.name) is a project; a thread works in repositories.")
            }
            return repository
        }
        let roots = try repositories.map { try root(of: $0) }
        guard Set(roots.map(\.id)).count == roots.count else {
            throw ServiceError(.badRequest, "A lane holds one checkout per repository.")
        }
        if config.onlyLinkedRepositories {
            for root in roots where config.link(root.id) == nil {
                throw ServiceError(.unauthorized, "\(root.name) isn't linked to this project, which works only in its linked repositories.")
            }
        }
        guard let worktree else {
            return zip(repositories, roots).map { repository, root in
                let current = laneGit.currentBranch(repository.directory.rawValue)
                var base = config.link(root.id)?.baseBranch
                    ?? (repository.id == root.id ? nil : laneGit.currentBranch(root.directory.rawValue))
                // A thread working in the repository itself, on its base branch, has no lane to merge.
                if repository.id == root.id, current != nil, current == base { base = nil }
                return ProjectLane(repository: root.id, worktree: repository.id, name: repository.name,
                                   directory: repository.directory.rawValue, branch: current, base: base, owned: false)
            }
        }
        var made: [ProjectLane] = []
        do {
            for root in roots {
                guard !root.home else { throw ServiceError(.badRequest, "Home isn't a Git repository to make a worktree of.") }
                made.append(try makeWorktree(worktree, of: root, base: config.link(root.id)?.baseBranch))
            }
        } catch {
            for lane in made { _ = try? removeLaneWorktree(lane, force: true) }
            throw error
        }
        return made
    }

    /// The repository a worktree belongs to, or the repository itself.
    func root(of repository: RepositoryDescriptor) throws -> RepositoryDescriptor {
        guard repository.kind == .worktree, let parent = repository.parentId else { return repository }
        return try catalog.repository(parent)
    }

    private func makeWorktree(_ branch: String, of root: RepositoryDescriptor, base: String?) throws -> ProjectLane {
        guard let git = services.git else { throw ServiceError(.unsupported, "This server runs no Git.") }
        let client = ClientId()
        let start = base ?? laneGit.currentBranch(root.directory.rawValue)
        let settingsReply = try Self.result { try await git.handle(GitRequest(repository: root.id, action: .branchSettings),
                                                                     client: client) }
        guard case .branchSettings(let settings) = settingsReply else { throw gitError("Unexpected branch settings reply") }
        let home = (try? catalog.repository(catalog.homeId).directory.rawValue) ?? configuration.homeDirectory
        let directory: String
        do {
            directory = try TabConfig.worktreeDirectory(location: settings.worktreeLocation, repositoryName: root.name,
                                                        repositoryDirectory: root.directory.rawValue, branch: branch, home: home)
        } catch {
            throw ServiceError(.badRequest, "The worktree location in settings.json is invalid: \(error)")
        }
        let intent = WorktreeIntent(action: .create(repository: RepositoryId(), directory: ServerPath(directory), branch: branch,
                                                    base: start ?? "HEAD"),
                                    options: WorktreeOptions(name: branch, runCommands: true))
        let reply = try Self.result { try await git.handle(GitRequest(repository: root.id, action: .worktree(intent)),
                                                            client: client) }
        let created: RepositoryDescriptor
        switch reply {
        case .repository(let repository): created = repository
        case .worktreeSetupFailed(let repository, let message):
            ServerLog.error("lane worktree \(repository.name): open commands failed: \(message)")
            created = repository
        default: throw gitError("Unexpected worktree reply")
        }
        return ProjectLane(repository: root.id, worktree: created.id, name: created.name,
                           directory: created.directory.rawValue, branch: branch, base: start, owned: true)
    }

    // MARK: Status, merge and cleanup

    var laneGit: ProjectLaneGit { ProjectLaneGit(git: GitCommand()) }

    func laneStatus(project: ProjectId, thread: SessionId, caller: SessionId?) throws -> [ProjectLaneStatus] {
        try checkProjectAgent(caller, project: project, "read its threads' lanes")
        return try agents.threadLanes(thread, in: project).map(laneGit.status)
    }

    /// The bytes a thread's diff may take in all, split across its lanes, well inside a reply.
    static let threadDiffLimit = 128 * 1024

    func threadDiff(project: ProjectId, thread: SessionId, caller: SessionId?) throws -> [ProjectLaneDiff] {
        try checkProjectAgent(caller, project: project, "read its threads' diffs")
        let lanes = try agents.threadLanes(thread, in: project)
        let perLane = min(Self.threadDiffLimit, (Limits.maxFileBytes / 2) / max(1, lanes.count))
        return lanes.map { laneGit.diff($0, maxBytes: perLane) }
    }

    func mergeThread(project: ProjectId, thread: SessionId, clean: Bool, caller: SessionId?) throws -> [ProjectMergeOutcome] {
        try checkProjectAgent(caller, project: project, "merge its threads")
        let lanes = try agents.threadLanes(thread, in: project)
        if let snapshot = agents.snapshot(thread), snapshot.status == .working || snapshot.status == .waiting {
            throw ServiceError(.badRequest, "The thread is still at work; stop it first.")
        }
        guard lanes.contains(where: { $0.branch != nil && $0.base != nil }) else {
            throw ServiceError(.badRequest, "The thread has no lane with a branch and a base to merge.")
        }
        // One merge at a time, so two lanes never race for a base.
        var outcomes = ProjectLaneGit.mergeLock.withLock { laneGit.merge(lanes) }
        // Whatever cleanup does next, clients hear of every base that moved.
        defer {
            for repository in Set(lanes.map(\.repository)) { broadcast(.gitChanged(repository: repository)) }
            projectStore.touched()
        }
        if clean, agents.hasJobs(thread) {
            for index in outcomes.indices where outcomes[index].message == nil {
                outcomes[index].message = "Kept worktree and thread: a command the thread started still runs."
            }
        } else if clean, outcomes.allSatisfy({ $0.result == .merged || $0.result == .upToDate }) {
            let shared: Set<RepositoryId>
            do {
                shared = try cleanLanes(lanes, excluding: thread, in: project, force: false)
            } catch {
                guard outcomes.contains(where: { $0.result == .merged }) else { throw error }
                let reason = (error as? ServiceError)?.message ?? "\(error)"
                throw ServiceError(.badRequest, "Merged the lane, but its worktrees couldn't be removed: \(reason)")
            }
            let unowned = Set(lanes.filter { !$0.owned && $0.branch != nil && $0.base != nil }.map(\.repository))
            if !unowned.isEmpty {
                for index in outcomes.indices where unowned.contains(outcomes[index].repository) && outcomes[index].message == nil {
                    outcomes[index].message = "Kept worktree (not created by this project); remove with tab worktree remove if done."
                }
            }
            if !shared.isEmpty {
                for index in outcomes.indices where shared.contains(outcomes[index].repository) && outcomes[index].message == nil {
                    outcomes[index].message = "Kept worktree (still used by another thread)."
                }
            }
            try closeThread(thread, in: project)
        }
        return outcomes
    }

    func cleanThread(project: ProjectId, thread: SessionId, force: Bool, caller: SessionId?) throws {
        try checkProjectAgent(caller, project: project, "clean up its threads")
        let lanes = try agents.threadLanes(thread, in: project)
        if let snapshot = agents.snapshot(thread), snapshot.status == .working || snapshot.status == .waiting, !force {
            throw ServiceError(.badRequest, "The thread is still at work; stop it first, or pass force.")
        }
        if agents.hasJobs(thread), !force {
            throw ServiceError(.badRequest, "The thread still waits on a command it started; let it end, or pass force.")
        }
        _ = try cleanLanes(lanes, excluding: thread, in: project, force: force)
        try closeThread(thread, in: project)
        projectStore.touched()
    }

    /// Shows `thread` in the sidebar tab of its first lane's worktree, so every connected app
    /// displays the worktree card with that conversation. Moves it out of the project's own tab
    /// if it was open beside the coordinator.
    func openLaneTab(project: ProjectId, thread: SessionId, provider: AgentChatProvider,
                     lanes: [ProjectLane]) throws {
        guard let lane = lanes.first else {
            throw ServiceError(.badRequest, "The thread works in the project's folder; it has no worktree or repository tab to open.")
        }
        let target = try catalog.repository(lane.worktree)
        guard !target.isProject else {
            throw ServiceError(.badRequest, "\(target.name) is a project, not a repository or worktree.")
        }
        let snapshot = tabs.snapshot()
        // A conversation shows in one place: detach it from the coordinator's side if open there.
        for tab in snapshot.tabs(project) {
            for pane in tab.panes where pane.content.agentSession == thread {
                _ = try mutateTabs(TabIntent(mutation: .removePane(pane.id, keepSession: true)))
            }
        }
        let current = tabs.snapshot().tabs(lane.worktree)
        if current.contains(where: { $0.panes.contains { $0.content.agentSession == thread } }) {
            return
        }
        let pane = Pane(content: .agent(session: thread, provider: provider))
        if let existing = current.first, let anchor = existing.layout.leaves.last {
            _ = try mutateTabs(TabIntent(mutation: .insertPane(pane, anchor: anchor, edge: .right)))
        } else {
            _ = try mutateTabs(TabIntent(mutation: .createTab(repository: lane.worktree, tab: Tab(pane: pane), after: nil)))
        }
    }

    /// Removes the worktrees the project made; refuses before removing any while one holds
    /// work that isn't on its base, unless `force`. A worktree still used by another open
    /// thread in `project` is kept and its ownership transfers to that thread; returns the
    /// parent repository IDs of any kept shared worktrees.
    @discardableResult
    func cleanLanes(_ lanes: [ProjectLane], excluding thread: SessionId? = nil, in project: ProjectId? = nil,
                    force: Bool) throws -> Set<RepositoryId> {
        let owned = lanes.filter(\.owned)
        var removable: [ProjectLane] = []
        var kept: [(lane: ProjectLane, successor: SessionId)] = []
        for lane in owned {
            if let thread, let project,
               let successor = agents.otherOpenThreads(using: lane.worktree, excluding: thread, in: project).first {
                kept.append((lane, successor))
            } else {
                removable.append(lane)
            }
        }
        if !force {
            for lane in removable {
                let status = laneGit.status(lane)
                guard status.exists else { continue }
                if status.uncommitted > 0 {
                    throw ServiceError(.badRequest, "\(lane.name) has \(status.uncommitted) uncommitted change\(status.uncommitted == 1 ? "" : "s"); commit or discard them, or pass force.")
                }
                if !status.merged, status.ahead > 0 {
                    throw ServiceError(.badRequest, "\(lane.name) has \(status.ahead) commit\(status.ahead == 1 ? "" : "s") not on \(lane.base ?? "its base"); merge it, or pass force.")
                }
            }
        }
        for lane in removable { try removeLaneWorktree(lane, force: force) }
        if let thread, let project {
            for item in kept {
                agents.transferLaneOwnership(worktree: item.lane.worktree, from: thread, to: item.successor, in: project)
            }
        }
        return Set(kept.map(\.lane.repository))
    }

    /// Removes a worktree the project made, then its branch when nothing on it would be lost;
    /// a forced removal keeps an unmerged branch so its commits stay reachable.
    @discardableResult
    func removeLaneWorktree(_ lane: ProjectLane, force: Bool) throws -> Bool {
        guard lane.owned else { return false }
        guard let descriptor = try? catalog.repository(lane.worktree) else { return false }
        let rootDirectory = (try? catalog.repository(lane.repository))?.directory.rawValue
        if !Catalog.isGone(descriptor) {
            guard let git = services.git else { throw ServiceError(.unsupported, "This server runs no Git.") }
            let client = ClientId()
            let inspected = try Self.result { try await git.handle(GitRequest(repository: descriptor.id, action: .inspectRemoval),
                                                                    client: client) }
            guard case .removal(let removal) = inspected else { throw gitError("Unexpected worktree inspection reply") }
            if removal.dirty, !force {
                throw ServiceError(.badRequest, "\(lane.name) has uncommitted changes; commit or discard them, or pass force.")
            }
            let intent = WorktreeIntent(action: .remove(expected: removal), options: WorktreeOptions(runCommands: true))
            _ = try Self.result { try await git.handle(GitRequest(repository: descriptor.id, action: .worktree(intent)),
                                                        client: client) }
        } else {
            _ = try mutateRepository(RepositoryIntent(mutation: .pruneWorktree(descriptor.id)))
        }
        if let rootDirectory, let branch = lane.branch {
            laneGit.deleteBranchIfMerged(branch, base: lane.base, in: rootDirectory)
        }
        return true
    }

    /// Removes the worktrees the project made whose work is all on their base, as the
    /// project goes; the rest stay as ordinary worktrees.
    func releaseLanes(project: ProjectId) {
        for (_, lanes) in agents.allThreadLanes(project: project) {
            for lane in lanes where lane.owned {
                let status = laneGit.status(lane)
                guard !status.exists || (status.uncommitted == 0 && (status.merged || status.ahead == 0)) else { continue }
                do { try removeLaneWorktree(lane, force: false) } catch {
                    ServerLog.error("project lane \(lane.name) kept: \(error)")
                }
            }
        }
    }

    /// The user, or an agent of `project`.
    func checkProjectAgent(_ caller: SessionId?, project: ProjectId, _ action: String) throws {
        guard let caller else { return }
        guard let entry = agents.snapshot(caller),
              agents.projectId(of: caller) == project || entry.repository == project else {
            throw ServiceError(.unauthorized, "Only the project's agents or the user can \(action).")
        }
    }

    /// Runs `body` to completion from a blocking caller and returns its value.
    static func result<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
        let box = LockedBox<T?>(nil)
        try wait { box.set(try await body()) }
        guard let value = box.get() else { throw ServiceError(.persistenceFailed, "No result") }
        return value
    }
}

/// The Git a lane needs, run in its folders with `GitCommand`.
struct ProjectLaneGit: Sendable {
    /// Held while a lane merges.
    static let mergeLock = NSLock()

    let git: GitCommand

    func currentBranch(_ directory: String) -> String? {
        git.optionalText(directory, ["symbolic-ref", "--quiet", "--short", "HEAD"]).flatMap { $0.isEmpty ? nil : $0 }
    }

    func status(_ lane: ProjectLane) -> ProjectLaneStatus {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: lane.directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            return ProjectLaneStatus(lane: lane, exists: false)
        }
        let uncommitted = changes(lane.directory)
        guard let branch = lane.branch, let base = lane.base, verify(base, in: lane.directory),
              verify(branch, in: lane.directory) else {
            return ProjectLaneStatus(lane: lane, exists: true, uncommitted: uncommitted)
        }
        let ahead = count("\(Self.ref(base))..\(Self.ref(branch))", in: lane.directory)
        let behind = count("\(Self.ref(branch))..\(Self.ref(base))", in: lane.directory)
        let files = git.optionalText(lane.directory, Self.diff + ["--name-only", "\(Self.ref(base))...\(Self.ref(branch))", "--"])
            .map { $0.split(separator: "\n").count } ?? 0
        let onBase = isAncestor(branch, of: base, in: lane.directory)
        return ProjectLaneStatus(lane: lane, exists: true, ahead: ahead, behind: behind, changedFiles: files,
                                 uncommitted: uncommitted, merged: onBase && uncommitted == 0)
    }

    /// Merges each lane's branch into its base: first checks every lane can, then brings each
    /// base into its lane (a conflict there stops everything before any base moves), then
    /// fast-forwards each base, in its checkout when one has it out.
    func merge(_ lanes: [ProjectLane]) -> [ProjectMergeOutcome] {
        func outcome(_ lane: ProjectLane, _ result: ProjectMergeOutcome.Result, files: [String] = [],
                     _ message: String? = nil) -> ProjectMergeOutcome {
            ProjectMergeOutcome(repository: lane.repository, name: lane.name, branch: lane.branch, base: lane.base,
                                result: result, files: files, message: message)
        }
        // Lanes without a branch and base (a repository used as it is) have nothing to merge.
        let mergeable = lanes.filter { $0.branch != nil && $0.base != nil }
        var blocked: [Int: String] = [:]
        var baseCheckouts: [Int: String] = [:]
        for (index, lane) in mergeable.enumerated() {
            if let reason = blocker(lane) { blocked[index] = reason; continue }
            if let checkout = checkout(of: lane.base!, from: lane.directory), checkout != lane.directory {
                // Someone may be working in the base's checkout. Edits to other files stay as they
                // are; ones to files the lane changes, untracked ones too, would make the
                // fast-forward fail once other repositories have moved.
                if let reason = editsInTheWay(of: lane, in: checkout) {
                    blocked[index] = reason
                    continue
                }
                baseCheckouts[index] = checkout
            }
        }
        if !blocked.isEmpty {
            return mergeable.enumerated().map { index, lane in
                outcome(lane, .blocked, blocked[index] ?? "Not merged: another repository in the lane can't merge yet.")
            }
        }
        var conflicts: [Int: [String]] = [:]
        var failures: [Int: String] = [:]
        var pending: [Int] = []
        // Each lane's commit before its base came in, to put back if another lane can't merge.
        var before: [Int: String] = [:]
        for (index, lane) in mergeable.enumerated() {
            let branch = lane.branch!, base = lane.base!
            if count("\(Self.ref(base))..\(Self.ref(branch))", in: lane.directory) == 0 { continue }
            pending.append(index)
            guard let head = git.optionalText(lane.directory, ["rev-parse", "--verify", "HEAD"]), !head.isEmpty else {
                failures[index] = "\(lane.directory) has no commit to merge."
                continue
            }
            before[index] = head
            do {
                try git.run(lane.directory, ["merge", "--no-edit", Self.ref(base)])
            } catch {
                let files = git.optionalText(lane.directory, Self.diff + ["--name-only", "--diff-filter=U"])
                    .map { $0.split(separator: "\n").map(String.init) } ?? []
                _ = git.optionalText(lane.directory, ["merge", "--abort"])
                if files.isEmpty { failures[index] = "\(error)" } else { conflicts[index] = files }
            }
        }
        if !conflicts.isEmpty || !failures.isEmpty {
            // Nothing changes anywhere: lanes that already took their base go back to where they were.
            for (index, head) in before where conflicts[index] == nil && failures[index] == nil {
                let directory = mergeable[index].directory
                if git.optionalText(directory, ["rev-parse", "--verify", "HEAD"]) != head {
                    _ = git.optionalText(directory, ["reset", "--hard", "--quiet", head])
                }
            }
            return mergeable.enumerated().map { index, lane in
                if let files = conflicts[index] {
                    return outcome(lane, .conflicts, files: files,
                                   "Merging \(lane.base!) into \(lane.branch!) conflicts; resolve it in \(lane.directory) and merge again.")
                }
                if let failure = failures[index] { return outcome(lane, .blocked, failure) }
                return outcome(lane, .blocked, "Not merged: another repository in the lane conflicts.")
            }
        }
        return mergeable.enumerated().map { index, lane in
            guard pending.contains(index) else { return outcome(lane, .upToDate) }
            let branch = lane.branch!, base = lane.base!
            do {
                if let checkout = baseCheckouts[index] {
                    try git.run(checkout, ["merge", "--ff-only", "--no-autostash", Self.ref(branch)])
                } else {
                    let old = try git.text(lane.directory, ["rev-parse", "--verify", "refs/heads/\(base)"])
                    let new = try git.text(lane.directory, ["rev-parse", "--verify", "refs/heads/\(branch)"])
                    try git.run(lane.directory, ["update-ref", "refs/heads/\(base)", new, old])
                }
                return outcome(lane, .merged)
            } catch {
                return outcome(lane, .blocked, "\(error)")
            }
        }
    }

    /// The lane's changes against its base (or, used in place, against its last commit), with
    /// the unified diff cut to `maxBytes` UTF-8 bytes.
    func diff(_ lane: ProjectLane, maxBytes: Int) -> ProjectLaneDiff {
        var result = ProjectLaneDiff(repository: lane.repository, name: lane.name, branch: lane.branch, base: lane.base)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: lane.directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            return result
        }
        let directory = lane.directory
        var stat: [String] = []
        var patch = ""
        var cut = false
        func unified(_ arguments: [String]) -> String {
            guard let (data, truncated) = try? git.diff(directory, arguments, noIndex: false) else { return "" }
            if truncated { cut = true }
            return String(decoding: data, as: UTF8.self)
        }
        let hasHead = git.optionalText(directory, ["rev-parse", "--verify", "--quiet", "HEAD"]) != nil
        if let branch = lane.branch, let base = lane.base, branch != base,
           verify(base, in: directory), verify(branch, in: directory) {
            let range = "\(Self.ref(base))...\(Self.ref(branch))"
            stat.append(git.optionalText(directory, Self.diff + ["--stat", range, "--"]) ?? "")
            patch = unified(Self.diff + [range, "--"])
            let status = git.porcelain(directory, tracked: false)
            if !status.isEmpty {
                let short = git.optionalText(directory, ["status", "--short"]) ?? status
                stat.append("Uncommitted changes:\n" + short)
                if hasHead {
                    let uncommitted = unified(Self.diff + ["HEAD", "--"])
                    if !uncommitted.isEmpty {
                        patch += (patch.isEmpty || patch.hasSuffix("\n") ? "" : "\n") + "Uncommitted changes:\n" + uncommitted
                    }
                }
            }
        } else if hasHead {
            stat.append(git.optionalText(directory, Self.diff + ["--stat", "HEAD", "--"]) ?? "")
            patch = unified(Self.diff + ["HEAD", "--"])
            let untracked = git.optionalText(directory, ["ls-files", "--others", "--exclude-standard"]) ?? ""
            if !untracked.isEmpty { stat.append("Untracked files:\n" + untracked) }
        } else {
            stat.append(git.optionalText(directory, ["status", "--short"]) ?? "")
        }
        result.stat = stat.filter { !$0.isEmpty }.joined(separator: "\n\n")
        let bounded = AgentSessions.utf8Prefix(patch, bytes: maxBytes)
        result.diff = bounded
        result.truncated = cut || bounded.utf8.count < patch.utf8.count
        return result
    }

    func deleteBranchIfMerged(_ branch: String, base: String?, in directory: String) {
        guard let base, verify(branch, in: directory), verify(base, in: directory),
              isAncestor(branch, of: base, in: directory) else { return }
        _ = git.optionalText(directory, ["branch", "-d", "--", branch])
    }

    /// Why `lane` can't merge now, if it can't.
    private func blocker(_ lane: ProjectLane) -> String? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: lane.directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            return "\(lane.directory) is gone."
        }
        guard let branch = lane.branch, let base = lane.base else { return "The lane has no branch and base." }
        guard Self.isSafeBranch(branch), Self.isSafeBranch(base) else { return "The lane's branch or base isn't a valid branch name." }
        guard currentBranch(lane.directory) == branch else { return "\(lane.directory) isn't on \(branch) any more." }
        guard verify(base, in: lane.directory) else { return "There is no branch \(base) to merge into." }
        let uncommitted = changes(lane.directory)
        if uncommitted > 0 {
            return "\(lane.name) has \(uncommitted) uncommitted change\(uncommitted == 1 ? "" : "s"); commit or discard them first."
        }
        return nil
    }

    /// Why `lane` can't fast-forward `checkout`, which has its base checked out: an operation under
    /// way there, or uncommitted edits to files the lane changes.
    private func editsInTheWay(of lane: ProjectLane, in checkout: String) -> String? {
        let base = lane.base!
        for head in ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD"]
        where git.optionalText(checkout, ["rev-parse", "-q", "--verify", head])?.isEmpty == false {
            return "\(checkout) is in the middle of a merge, cherry-pick or revert; finish it first."
        }
        func paths(_ directory: String, _ arguments: [String]) -> [String]? {
            git.optionalText(directory, arguments).map { $0.split(separator: "\0").map(String.init) }
        }
        let names = Self.diff + ["--name-only", "--no-renames", "-z"]
        guard let tracked = paths(checkout, names + ["HEAD"]),
              let untracked = paths(checkout, ["ls-files", "--others", "--exclude-standard", "--full-name", "-z"]),
              let incoming = paths(lane.directory, names + ["\(Self.ref(base))...\(Self.ref(lane.branch!))"]) else {
            return "Couldn't read the changes in \(checkout)."
        }
        // Compared without case, as the disk does, and by folder: a file may stand where the
        // lane puts a folder, or the other way around.
        func folders(_ path: String) -> [String] {
            let parts = path.lowercased().split(separator: "/")
            return parts.indices.map { parts[...$0].joined(separator: "/") }
        }
        let changed = Set(incoming.map { $0.lowercased() })
        let changedFolders = Set(incoming.flatMap(folders))
        let clashing = (tracked + untracked).filter { path in
            changedFolders.contains(path.lowercased()) || folders(path).contains(where: changed.contains)
        }
        guard !clashing.isEmpty else { return nil }
        let listed = clashing.prefix(3).joined(separator: ", ") + (clashing.count > 3 ? " and \(clashing.count - 3) more" : "")
        return "\(checkout) has \(base) checked out with uncommitted changes to files this lane changes (\(listed)); commit or discard them first."
    }

    /// The folder that has `branch` checked out, if any.
    private func checkout(of branch: String, from directory: String) -> String? {
        guard let list = git.optionalText(directory, ["worktree", "list", "--porcelain"]) else { return nil }
        var folder: String?
        for line in list.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("worktree ") { folder = String(line.dropFirst("worktree ".count)) }
            if line == "branch refs/heads/\(branch)" { return folder }
        }
        return nil
    }

    /// `git diff` that never runs a program the repository's config names:
    /// no external diff driver and no textconv filter.
    static let diff = ["diff", "--no-ext-diff", "--no-textconv"]

    /// A branch name a lane may use: never read by Git as an option.
    static func isSafeBranch(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("-") && !name.contains("\0")
    }

    /// The full ref of the branch `name`, so Git never reads it as an option or another kind of ref.
    static func ref(_ name: String) -> String { "refs/heads/\(name)" }

    private func verify(_ branch: String, in directory: String) -> Bool {
        Self.isSafeBranch(branch)
            && git.optionalText(directory, ["rev-parse", "--verify", "--quiet", Self.ref(branch)]) != nil
    }

    private func isAncestor(_ branch: String, of base: String, in directory: String) -> Bool {
        git.optionalText(directory, ["merge-base", "--is-ancestor", Self.ref(branch), Self.ref(base)]) != nil
    }

    private func count(_ range: String, in directory: String) -> Int {
        git.optionalText(directory, ["rev-list", "--count", range, "--"]).flatMap { Int($0) } ?? 0
    }

    /// Changed and untracked files Git doesn't ignore.
    private func changes(_ directory: String) -> Int {
        git.porcelain(directory, tracked: false).split(separator: "\n").count
    }
}

private extension GitCommand {
    /// `git status --porcelain`, only tracked files when `tracked`; empty when it fails.
    func porcelain(_ directory: String, tracked: Bool) -> String {
        optionalText(directory, ["status", "--porcelain=v1", tracked ? "--untracked-files=no" : "--untracked-files=normal"]) ?? ""
    }
}
