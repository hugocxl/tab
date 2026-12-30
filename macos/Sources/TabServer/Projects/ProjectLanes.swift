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
    /// worktrees made so far. With `refusesStaleBase`, makes none when a base is far behind its remote.
    func makeLanes(project: ProjectId, config: ProjectConfig, repositories ids: [RepositoryId],
                   worktree: String?, refusesStaleBase: Bool = false) throws -> [ProjectLane] {
        let (repositories, roots) = try laneRepositories(project: project, config: config, repositories: ids, worktree: worktree)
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
        if refusesStaleBase {
            let git = laneGit
            for root in roots {
                guard let base = config.link(root.id)?.baseBranch ?? git.currentBranch(root.directory.rawValue) else { continue }
                if let reason = git.staleBase(base, in: root) { throw ServiceError(.badRequest, reason) }
            }
        }
        // Each repository has its own `.git`, so their worktrees are made at once.
        let results = concurrently(roots) { root in
            Result { try self.makeWorktree(worktree, of: root, base: config.link(root.id)?.baseBranch) }
        }
        do {
            let made = try results.map { try $0.get() }
            // A project that makes one lane often makes more: have the next one's files ready.
            for lane in made {
                services.git?.prepareWorktree(of: lane.repository, base: lane.base, home: worktreeHome)
                refreshUpstream(of: lane.repository, base: lane.base)
            }
            return made
        } catch {
            for case .success(let lane) in results { _ = try? removeLaneWorktree(lane, force: true) }
            throw error
        }
    }

    /// The repositories a thread names, or the project's one, and the repository each belongs to; refuses
    /// those it can't work in, and with `worktree` a branch that exists.
    func laneRepositories(project: ProjectId, config: ProjectConfig, repositories ids: [RepositoryId],
                          worktree: String?) throws -> (named: [RepositoryDescriptor], roots: [RepositoryDescriptor]) {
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
        guard worktree != nil else { return (repositories, roots) }
        guard !roots.contains(where: \.home) else {
            throw ServiceError(.badRequest, "Home isn't a Git repository to make a worktree of.")
        }
        return (repositories, roots)
    }

    /// When the turn starting is a coordinator's that gives threads lanes, has what the next
    /// thread needs ready: a worktree of each repository it made lanes of, and fresh usage
    /// limits, which routing would otherwise wait for. Returns at once; called on the agents' queue.
    func projectTurnStarting(_ project: ProjectId, session: SessionId) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self, let config = try? projectStore.config(project), config.coordinatorSession == session else { return }
            let used = Set(agents.allThreadLanes(project: project).flatMap(\.lanes).filter(\.owned).map(\.repository))
            guard !used.isEmpty else { return }
            for repository in used {
                services.git?.prepareWorktree(of: repository, base: config.link(repository)?.baseBranch,
                                              home: worktreeHome)
                refreshUpstream(of: repository, base: config.link(repository)?.baseBranch)
            }
            let limits = agentUsageLimits
            Task { _ = await limits.handle(.init()) }
        }
    }

    /// The repository a worktree belongs to, or the repository itself.
    func root(of repository: RepositoryDescriptor) throws -> RepositoryDescriptor {
        guard repository.kind == .worktree, let parent = repository.parentId else { return repository }
        return try catalog.repository(parent)
    }

    /// What `~` stands for in the location worktrees go.
    private var worktreeHome: String {
        (try? catalog.repository(catalog.homeId).directory.rawValue) ?? configuration.homeDirectory
    }

    private func makeWorktree(_ branch: String, of root: RepositoryDescriptor, base: String?) throws -> ProjectLane {
        guard let git = services.git else { throw ServiceError(.unsupported, "This server runs no Git.") }
        let client = ClientId()
        let start = base ?? laneGit.currentBranch(root.directory.rawValue)
        let settingsReply = try Self.result { try await git.handle(GitRequest(repository: root.id, action: .branchSettings),
                                                                     client: client) }
        guard case .branchSettings(let settings) = settingsReply else { throw gitError("Unexpected branch settings reply") }
        let directory: String
        do {
            directory = try TabConfig.worktreeDirectory(location: settings.worktreeLocation, repositoryName: root.name,
                                                        repositoryDirectory: root.directory.rawValue, branch: branch, home: worktreeHome)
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
        return laneGit.statuses(try agents.threadLanes(thread, in: project))
    }

    /// The bytes a thread's diff may take in all, split across its lanes, well inside a reply.
    static let threadDiffLimit = 128 * 1024

    func threadDiff(project: ProjectId, thread: SessionId, caller: SessionId?) throws -> [ProjectLaneDiff] {
        try checkProjectAgent(caller, project: project, "read its threads' diffs")
        let lanes = try agents.threadLanes(thread, in: project)
        let perLane = min(Self.threadDiffLimit, (Limits.maxFileBytes / 2) / max(1, lanes.count))
        let git = laneGit
        return concurrently(lanes) { git.diff($0, maxBytes: perLane) }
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
        try refuseWhileBusy(thread)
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

    private func refuseWhileBusy(_ thread: SessionId) throws {
        guard agents.isBusy(thread) else { return }
        throw ServiceError(.badRequest, "Tab is checking or merging this thread's work and reports once it is done.")
    }

    func cleanThread(project: ProjectId, thread: SessionId, force: Bool, caller: SessionId?) throws {
        try checkProjectAgent(caller, project: project, "clean up its threads")
        let lanes = try agents.threadLanes(thread, in: project)
        if let snapshot = agents.snapshot(thread), snapshot.status == .working || snapshot.status == .waiting, !force {
            throw ServiceError(.badRequest, "The thread is still at work; stop it first, or pass force.")
        }
        if !force { try refuseWhileBusy(thread) }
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
            for status in laneGit.statuses(removable) {
                let lane = status.lane
                guard status.exists else { continue }
                if status.uncommitted > 0 {
                    throw ServiceError(.badRequest, "\(lane.name) has \(status.uncommitted) uncommitted change\(status.uncommitted == 1 ? "" : "s"); commit or discard them, or pass force.")
                }
                if !status.merged, status.ahead > 0 {
                    throw ServiceError(.badRequest, "\(lane.name) has \(status.ahead) commit\(status.ahead == 1 ? "" : "s") not on \(lane.base ?? "its base"); merge it, or pass force.")
                }
            }
        }
        _ = try concurrentlyTrying(removable) { try self.removeLaneWorktree($0, force: force) }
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
        let owned = agents.allThreadLanes(project: project).flatMap(\.lanes).filter(\.owned)
        for status in laneGit.statuses(owned) {
            guard !status.exists || (status.uncommitted == 0 && (status.merged || status.ahead == 0)) else { continue }
            do { try removeLaneWorktree(status.lane, force: false) } catch {
                ServerLog.error("project lane \(status.lane.name) kept: \(error)")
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
        if let head = GitRefs(directory)?.head {
            guard case .branch(let name) = head else { return nil }
            return name
        }
        return git.optionalText(directory, ["symbolic-ref", "--quiet", "--short", "HEAD"]).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Where each of `lanes` stands, read at once.
    func statuses(_ lanes: [ProjectLane]) -> [ProjectLaneStatus] { concurrently(lanes) { status($0) } }

    func status(_ lane: ProjectLane) -> ProjectLaneStatus {
        guard Self.isFolder(lane.directory) else { return ProjectLaneStatus(lane: lane, exists: false) }
        let ends = Ends(lane)
        // The files are asked for along with the commits, in case there are any.
        let (uncommitted, (apart, files)) = both({ changes(lane.directory) }, {
            both({ divergence(lane, ends) }, { ends?.areSame == true ? [] : changedFiles(lane, ends, renames: true) })
        })
        let baseBehind = lane.base.flatMap { lag(of: $0, in: lane.directory)?.behind } ?? 0
        guard let apart else { return ProjectLaneStatus(lane: lane, exists: true, uncommitted: uncommitted, baseBehind: baseBehind) }
        // A branch with no commit of its own changes nothing.
        return ProjectLaneStatus(lane: lane, exists: true, ahead: apart.ahead, behind: apart.behind,
                                 changedFiles: apart.ahead == 0 ? 0 : files?.count ?? 0,
                                 uncommitted: uncommitted, merged: apart.ahead == 0 && uncommitted == 0, baseBehind: baseBehind)
    }

    /// Merges each lane's branch into its base: first checks every lane can, then brings each
    /// base into its lane (a conflict there stops everything before any base moves), then
    /// fast-forwards each base, in its checkout when one has it out.
    func merge(_ lanes: [ProjectLane]) -> [ProjectMergeOutcome] {
        @Sendable func outcome(_ lane: ProjectLane, _ result: ProjectMergeOutcome.Result, files: [String] = [],
                     _ message: String? = nil) -> ProjectMergeOutcome {
            ProjectMergeOutcome(repository: lane.repository, name: lane.name, branch: lane.branch, base: lane.base,
                                result: result, files: files, message: message)
        }
        // Lanes without a branch and base (a repository used as it is) have nothing to merge.
        let mergeable = lanes.filter { $0.branch != nil && $0.base != nil }
        var blocked: [Int: String] = [:]
        var baseCheckouts: [Int: String] = [:]
        // Lanes are in different repositories, so each step runs in all of them at once.
        let checks = concurrently(mergeable) { lane -> (blocked: String?, checkout: String?) in
            // Someone may be working in the base's checkout. Edits to other files stay as they
            // are; ones to files the lane changes, untracked ones too, would make the
            // fast-forward fail once other repositories have moved.
            // Asked for now so the next step has it at hand.
            let ends = Ends(lane)
            let (reason, ((checkout, inTheWay), _)) = both({ blocker(lane) }, { both({ () -> (String?, String?) in
                guard let branch = lane.branch, let base = lane.base, Self.isSafeBranch(branch), Self.isSafeBranch(base),
                      let checkout = checkout(of: base, from: lane.directory), checkout != lane.directory else { return (nil, nil) }
                return (checkout, editsInTheWay(of: lane, in: checkout))
            }, { divergence(lane, ends) }) })
            if let reason { return (reason, nil) }
            return (inTheWay, checkout)
        }
        for (index, check) in checks.enumerated() {
            if let reason = check.blocked { blocked[index] = reason } else { baseCheckouts[index] = check.checkout }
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
        enum Step { case upToDate, ready(head: String), conflicts([String]), failed(String, head: String?) }
        let steps = concurrently(mergeable) { lane -> Step in
            let (apart, head) = both({ divergence(lane, Ends(lane)) }, {
                GitRefs(lane.directory)?.commit ?? git.optionalText(lane.directory, ["rev-parse", "--verify", "HEAD"]).flatMap { $0.isEmpty ? nil : $0 }
            })
            if let apart, apart.ahead == 0 { return .upToDate }
            guard let head else { return .failed("\(lane.directory) has no commit to merge.", head: nil) }
            // The base has nothing the lane lacks.
            if let apart, apart.behind == 0 { return .ready(head: head) }
            do {
                try git.run(lane.directory, ["merge", "--no-edit", Self.ref(lane.base!)])
                return .ready(head: head)
            } catch {
                let files = git.optionalText(lane.directory, Self.diff + ["--name-only", "--diff-filter=U"])
                    .map { $0.split(separator: "\n").map(String.init) } ?? []
                _ = git.optionalText(lane.directory, ["merge", "--abort"])
                return files.isEmpty ? .failed("\(error)", head: head) : .conflicts(files)
            }
        }
        for (index, step) in steps.enumerated() {
            switch step {
            case .upToDate: continue
            case .ready(let head): before[index] = head
            case .conflicts(let files): conflicts[index] = files
            case .failed(let message, let head):
                failures[index] = message
                before[index] = head
            }
            pending.append(index)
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
        let (moving, checkouts) = (Set(pending), baseCheckouts)
        return concurrently(Array(mergeable.enumerated())) { index, lane in
            guard moving.contains(index) else { return outcome(lane, .upToDate) }
            let branch = lane.branch!, base = lane.base!
            do {
                if let checkout = checkouts[index] {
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
        guard Self.isFolder(lane.directory) else {
            return result
        }
        let directory = lane.directory
        var stat: [String] = []
        var patch = ""
        var cut = false
        struct Patch { var text = "", cut = false }
        @Sendable func unified(_ arguments: [String]) -> Patch {
            guard let (data, truncated) = try? git.diff(directory, arguments, noIndex: false) else { return Patch() }
            return Patch(text: String(decoding: data, as: UTF8.self), cut: truncated)
        }
        let ends = lane.branch == lane.base ? nil : Ends(lane)
        // Knowing both ends' commits is enough; else Git says whether both are there.
        let (hasHead, related) = both({
            GitRefs(directory)?.commit != nil || git.optionalText(directory, ["rev-parse", "--verify", "--quiet", "HEAD"]) != nil
        }, { ends != nil || (lane.branch != lane.base && divergence(lane, nil) != nil) })
        if related, let branch = lane.branch, let base = lane.base {
            let range = ends?.range ?? "\(Self.ref(base))...\(Self.ref(branch))"
            @Sendable func remembered(_ question: String, _ ask: () -> Data?) -> Data? {
                ends.map { GitFacts.shared.answer($0.common, "\(question) \($0.range)", ask) } ?? ask()
            }
            let ((ranged, committed), (short, uncommitted)) = both({
                both({ () -> String in
                    let stat = remembered("stat") { git.optionalText(directory, Self.diff + ["--stat", range, "--"]).map { Data($0.utf8) } }
                    return stat.map { String(decoding: $0, as: UTF8.self) } ?? ""
                }, { () -> Patch in
                    // One byte in front says whether the diff was cut; more than a reply takes isn't kept.
                    let kept = remembered("patch \(maxBytes)") {
                        guard let (data, cut) = try? git.diff(directory, Self.diff + [range, "--"], noIndex: false) else { return nil }
                        return Data([cut || data.count > maxBytes ? 1 : 0]) + data.prefix(maxBytes)
                    }
                    guard let kept else { return Patch() }
                    // A character the limit falls inside of goes whole.
                    let text = String(decoding: kept.dropFirst(), as: UTF8.self)
                    let isCut = kept.first == 1
                    return Patch(text: isCut && text.hasSuffix("\u{FFFD}") ? String(text.dropLast()) : text, cut: isCut)
                })
            }, {
                if GitCleanliness.shared.isClean(directory, git: git) { return ("", Patch()) }
                return both({ git.optionalText(directory, ["status", "--short"]) ?? "" },
                     { hasHead ? unified(Self.diff + ["HEAD", "--"]) : Patch() })
            })
            stat.append(ranged)
            patch = committed.text
            cut = committed.cut
            if !short.isEmpty {
                stat.append("Uncommitted changes:\n" + short)
                cut = cut || uncommitted.cut
                if !uncommitted.text.isEmpty {
                    patch += (patch.isEmpty || patch.hasSuffix("\n") ? "" : "\n") + "Uncommitted changes:\n" + uncommitted.text
                }
            }
        } else if hasHead {
            let ((tracked, changed), untracked) = both({
                both({ git.optionalText(directory, Self.diff + ["--stat", "HEAD", "--"]) ?? "" },
                     { unified(Self.diff + ["HEAD", "--"]) })
            }, { git.optionalText(directory, ["ls-files", "--others", "--exclude-standard"]) ?? "" })
            stat.append(tracked)
            patch = changed.text
            cut = changed.cut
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
        if let base, branch != base, Self.isSafeBranch(branch), let refs = GitRefs(directory), let tip = refs.tip(branch),
           tip == refs.tip(base), refs.checkout(of: branch) == nil {
            // What `git branch -d` does once it has looked at every worktree: only while it is still there.
            let steps = [["update-ref", "-d", Self.ref(branch), tip], ["config", "--remove-section", "branch.\(branch)"]]
            _ = concurrently(steps) { git.optionalText(directory, $0) }
            return
        }
        guard let base, Self.isSafeBranch(branch), Self.isSafeBranch(base),
              isAncestor(branch, of: base, in: directory) else { return }
        _ = git.optionalText(directory, ["branch", "-d", "--", branch])
    }

    /// Why `lane` can't merge now, if it can't.
    private func blocker(_ lane: ProjectLane) -> String? {
        guard Self.isFolder(lane.directory) else {
            return "\(lane.directory) is gone."
        }
        guard let branch = lane.branch, let base = lane.base else { return "The lane has no branch and base." }
        guard Self.isSafeBranch(branch), Self.isSafeBranch(base) else { return "The lane's branch or base isn't a valid branch name." }
        let ((current, hasBase), uncommitted) = both({
            both({ currentBranch(lane.directory) },
                 { GitRefs(lane.directory)?.tip(base) != nil || verify(base, in: lane.directory) })
        }, { changes(lane.directory) })
        guard current == branch else { return "\(lane.directory) isn't on \(branch) any more." }
        guard hasBase else { return "There is no branch \(base) to merge into." }
        if uncommitted > 0 {
            return "\(lane.name) has \(uncommitted) uncommitted change\(uncommitted == 1 ? "" : "s"); commit or discard them first."
        }
        return nil
    }

    /// Why `lane` can't fast-forward `checkout`, which has its base checked out: an operation under
    /// way there, or uncommitted edits to files the lane changes.
    private func editsInTheWay(of lane: ProjectLane, in checkout: String) -> String? {
        let base = lane.base!
        let names = Self.diff + ["--name-only", "--no-renames", "-z"]
        let refs = GitRefs(checkout)
        if let refs, !refs.isMidOperation, GitCleanliness.shared.isClean(checkout, git: git) { return nil }
        let heads = refs != nil ? [] : ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD"].map { ["rev-parse", "-q", "--verify", $0] }
        let (answers, incoming) = both({
            concurrently(heads + [names + ["HEAD"], ["ls-files", "--others", "--exclude-standard", "--full-name", "-z"]]) {
                git.optionalText(checkout, $0)
            }
        }, { changedFiles(lane, Ends(lane)) })
        if refs?.isMidOperation == true || answers.prefix(heads.count).contains(where: { $0?.isEmpty == false }) {
            return "\(checkout) is in the middle of a merge, cherry-pick or revert; finish it first."
        }
        let paths = answers.dropFirst(heads.count).map { $0?.split(separator: "\0").map(String.init) }
        guard let tracked = paths[0], let untracked = paths[1], let incoming else {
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
        if let refs = GitRefs(directory) { return refs.checkout(of: branch) }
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
        if let refs = GitRefs(directory), let tip = refs.tip(branch), tip == refs.tip(base) { return true }
        return git.optionalText(directory, ["merge-base", "--is-ancestor", Self.ref(branch), Self.ref(base)]) != nil
    }

    /// The commits a lane's base and branch are on now, when their files say so. What Git
    /// answers about the two holds for as long as neither moves.
    struct Ends: Sendable {
        var common: String
        var base: String
        var branch: String

        init?(_ lane: ProjectLane) {
            guard let branch = lane.branch, let base = lane.base, let refs = GitRefs(lane.directory),
                  let from = refs.tip(base), let to = refs.tip(branch) else { return nil }
            (common, self.base, self.branch) = (refs.common, from, to)
        }

        var areSame: Bool { base == branch }
        /// What the branch did since it left the base.
        var range: String { "\(base)...\(branch)" }
    }

    /// How many commits the lane's branch and its base each have that the other lacks, from one
    /// `git rev-list`; nil when either is missing.
    func divergence(_ lane: ProjectLane, _ ends: Ends?) -> (ahead: Int, behind: Int)? {
        guard let branch = lane.branch, let base = lane.base, Self.isSafeBranch(branch), Self.isSafeBranch(base) else { return nil }
        if let ends { return divergence(from: ends.base, to: ends.branch, common: ends.common, in: lane.directory) }
        return Self.counts(try? git.run(lane.directory, Self.count + ["\(Self.ref(base))...\(Self.ref(branch))", "--"]))
    }

    /// The same for two commits.
    func divergence(from base: String, to branch: String, common: String, in directory: String) -> (ahead: Int, behind: Int)? {
        if base == branch { return (0, 0) }
        let range = "\(base)...\(branch)"
        return Self.counts(GitFacts.shared.answer(common, "count \(range)") { try? git.run(directory, Self.count + [range, "--"]) })
    }

    private static let count = ["rev-list", "--left-right", "--count"]

    private static func counts(_ answer: Data?) -> (ahead: Int, behind: Int)? {
        let counts = answer.map { String(decoding: $0, as: UTF8.self).split(whereSeparator: \.isWhitespace).compactMap { Int($0) } } ?? []
        return counts.count == 2 ? (ahead: counts[1], behind: counts[0]) : nil
    }

    /// The files the lane's branch changed since it left its base, a renamed one once with
    /// `renames`, else under both names; nil when Git can't say.
    func changedFiles(_ lane: ProjectLane, _ ends: Ends?, renames: Bool = false) -> [String]? {
        guard let branch = lane.branch, let base = lane.base, Self.isSafeBranch(branch), Self.isSafeBranch(base) else { return nil }
        return changedFiles(lane.directory, ends?.range ?? "\(Self.ref(base))...\(Self.ref(branch))", common: ends?.common, renames: renames)
    }

    /// The same for `range`, whose answer is kept when `common` says it names two commits.
    func changedFiles(_ directory: String, _ range: String, common: String?, renames: Bool = false) -> [String]? {
        let how = Self.diff + ["--name-only", "-z"] + (renames ? [] : ["--no-renames"])
        let ask = { try? git.run(directory, how + [range, "--"]) }
        let answer = if let common { GitFacts.shared.answer(common, "names \(renames) \(range)", ask) } else { ask() }
        return answer.map { $0.split(separator: 0).map { String(decoding: $0, as: UTF8.self) } }
    }

    private static func isFolder(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Changed and untracked files Git doesn't ignore.
    private func changes(_ directory: String) -> Int {
        if GitCleanliness.shared.isClean(directory, git: git) { return 0 }
        guard let output = git.optionalText(directory, ["status", "--porcelain=v1", "--untracked-files=normal"]) else { return 0 }
        let count = output.split(separator: "\n").count
        if count == 0 { GitCleanliness.shared.foundClean(directory, git: git) }
        return count
    }
}
