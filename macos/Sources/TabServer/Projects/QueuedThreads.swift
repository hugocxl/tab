import Foundation
import TabCore
import TabProtocol

/// A thread whose agent starts once the threads it follows are done.
struct QueuedThread: Codable, Hashable, Sendable {
    /// The conversation it will be.
    var id: SessionId
    var thread: ProjectThreadCreate
    var title: String
    var provider: AgentChatProvider
    var providerID: String?
    /// The agent that asked for it, whose access it may not exceed; nil for the user.
    var caller: SessionId?
    /// Who it reports to.
    var parent: SessionId?
    var queuedAt = Date()
    /// Those of `thread.after` that were done. One given more work since still counts.
    var done: Set<SessionId> = []
    /// Why it won't start by itself: one it follows didn't finish, or it couldn't be started.
    var problem: String?
}

/// The queued threads of every project, kept across restarts. Has a lock of its own and calls nothing
/// while it holds it, so the agents' queue may ask too.
final class QueuedThreads: @unchecked Sendable {
    private let lock = NSLock()
    private let file: URL
    private var threads: [QueuedThread] = []
    private var starting: Set<SessionId> = []

    init(file: URL) {
        self.file = file
        guard let data = try? Data(contentsOf: file) else { return }
        do { threads = try JSONDecoder().decode([QueuedThread].self, from: data) } catch {
            ServerLog.error("queued threads not read: \(error)")
        }
    }

    var all: [QueuedThread] { lock.withLock { threads } }
    var isEmpty: Bool { lock.withLock { threads.isEmpty } }
    func thread(_ id: SessionId) -> QueuedThread? { all.first { $0.id == id } }
    func of(_ project: ProjectId) -> [QueuedThread] { all.filter { $0.thread.project == project } }
    /// Those that start by themselves once `session` is done, among others.
    func following(_ session: SessionId) -> [QueuedThread] { all.filter { $0.thread.after.contains(session) && !$0.done.contains(session) } }
    /// Whether work `parent` asked for still starts by itself.
    func awaits(_ parent: SessionId) -> Bool { all.contains { $0.parent == parent && $0.problem == nil } }

    func titles(under parent: SessionId) -> [String] {
        all.filter { $0.parent == parent }.map {
            "\"\(AgentSessions.utf8Prefix($0.title, bytes: 80))\" (\($0.id))" + ($0.problem.map { ", held: \($0)" } ?? "")
        }
    }

    func add(_ thread: QueuedThread) throws {
        try lock.withLock {
            threads.append(thread)
            do { try save() } catch {
                threads.removeLast()
                throw error
            }
        }
    }

    /// Changes one in place; returns whether that changed anything.
    @discardableResult
    func update(_ id: SessionId, _ change: (inout QueuedThread) -> Void) -> Bool {
        lock.withLock {
            guard let index = threads.firstIndex(where: { $0.id == id }) else { return false }
            let before = threads[index]
            change(&threads[index])
            guard before != threads[index] else { return false }
            saveOrLog()
            return true
        }
    }

    @discardableResult
    func remove(_ id: SessionId) -> QueuedThread? {
        lock.withLock {
            guard let index = threads.firstIndex(where: { $0.id == id }), !starting.contains(id) else { return nil }
            let removed = threads.remove(at: index)
            saveOrLog()
            return removed
        }
    }

    func remove(project: ProjectId) {
        lock.withLock {
            threads.removeAll { $0.thread.project == project }
            saveOrLog()
        }
    }

    /// Takes `id` to start it, so nothing else does or deletes it meanwhile; `finishStart` lets it go.
    func claim(_ id: SessionId) -> QueuedThread? {
        lock.withLock {
            guard let thread = threads.first(where: { $0.id == id }), starting.insert(id).inserted else { return nil }
            return thread
        }
    }

    func finishStart(_ id: SessionId, started: Bool) {
        lock.withLock {
            starting.remove(id)
            guard started else { return }
            threads.removeAll { $0.id == id }
            saveOrLog()
        }
    }

    private func saveOrLog() {
        do { try save() } catch { ServerLog.error("queued threads not saved: \(error)") }
    }

    private func save() throws {
        try JSONEncoder().encode(threads).write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

/// Starting threads once the ones they follow are done, without waking the coordinator in between.
/// Tasks that wait for others, and handing one's findings to the next, follow Orca; see `THIRD_PARTY_NOTICES.md`.
extension Server {
    /// The most of the followed threads' replies a new thread is told, in all.
    static let followedReportBytes = 24 * 1024

    /// Queues `thread` behind the threads in its `after`, or starts it when those are done already.
    func queueThread(_ thread: ProjectThreadCreate, config: ProjectConfig, caller: SessionId?) throws -> AgentChatSnapshot {
        for id in thread.after {
            guard queuedThreads.thread(id)?.thread.project == thread.project || agents.projectId(of: id) == thread.project,
                  id != config.coordinatorSession else {
                throw ServiceError(.badRequest, "\(id) isn't a thread of this project, so nothing can follow it.")
            }
        }
        if let caller, thread.after.contains(where: { $0 == caller || agents.isBelow(caller, $0) }) {
            throw ServiceError(.badRequest, "A thread can't follow the one that asks for it: that one is only done once this one is.")
        }
        // It would go on in the lane of the one it follows.
        if thread.after.count == 1, thread.worktree == nil, thread.repositories.isEmpty {
            let before = thread.after[0]
            if queuedThreads.thread(before)?.thread.mergesWhenDone ?? agents.mergesWhenDone(before), thread.mergesWhenDone {
                throw ServiceError(.badRequest, "The lane of the thread it follows is merged and removed first; give this one its own with --worktree.")
            }
            if let other = queuedThreads.following(before).first(where: {
                $0.thread.after.count == 1 && $0.thread.worktree == nil && $0.thread.repositories.isEmpty
            }), queuedThreads.thread(before)?.thread.worktree != nil || !agents.lanes(of: before).isEmpty {
                throw ServiceError(.badRequest, "\"\(other.title)\" already goes on in that thread's lane. Give this one its own with --worktree, or let it follow \(other.id).")
            }
        }
        // Whatever is wrong with it is said now, not when the ones before it are done.
        let plan = try planThread(thread, config: config, caller: caller)
        if thread.worktree != nil || !thread.repositories.isEmpty {
            let roots = try laneRepositories(project: thread.project, config: config, repositories: thread.repositories,
                                             worktree: thread.worktree).roots
            if let branch = thread.worktree, let taken = roots.first(where: { GitRefs($0.directory.rawValue)?.tip(branch) != nil }) {
                throw ServiceError(.badRequest, "\(taken.name) already has a branch \(branch); name the lane something else.")
            }
        }
        let title = thread.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let first = thread.prompt.split(whereSeparator: \.isNewline).first.map { String($0.prefix(ProjectConfig.maxName)) }
        let queued = QueuedThread(id: SessionId(), thread: thread,
                                  title: title.flatMap { $0.isEmpty ? nil : $0 } ?? first ?? "Untitled thread",
                                  provider: plan.decision.provider, providerID: plan.decision.providerID,
                                  caller: caller, parent: plan.reportTo)
        try queuedThreads.add(queued)
        advanceQueuedThreads()
        projectStore.touched()
        if let started = agents.snapshot(queued.id) { return started }
        var snapshot = AgentChatSnapshot(session: queued.id, repository: thread.project, provider: queued.provider,
                                         model: plan.decision.model, reasoningEffort: plan.decision.effort)
        snapshot.providerTitle = queued.title
        return snapshot
    }

    /// A queued thread as the threads list shows it.
    func thread(_ queued: QueuedThread) -> ProjectThread {
        let waits = queued.thread.after.filter { !queued.done.contains($0) }.map { id in
            queuedThreads.thread(id)?.title ?? agents.snapshot(id).map { Self.thread($0).title } ?? SessionName.of(id)
        }
        let latest = queued.problem.map { "Held: " + $0 }
            ?? (waits.isEmpty ? "Waiting for room" : "After " + waits.joined(separator: ", "))
        return ProjectThread(id: queued.id, title: queued.title, provider: queued.provider, providerID: queued.providerID,
                             model: queued.thread.model, status: .idle, createdAt: queued.queuedAt, profile: queued.thread.profile,
                             group: queued.thread.group, parent: queued.parent, latest: latest, phase: .queued)
    }

    /// Looks at every queued thread, and starts those whose threads are done. Blocks while they start.
    func advanceQueuedThreads() {
        guard !queuedThreads.isEmpty else { return }
        let ready = queuedThreadsQueue.sync { () -> [SessionId] in
            var ready: [SessionId] = []
            var room: [SessionId?: Int] = [:]
            for queued in queuedThreads.all {
                var done = queued.done
                var held: String?
                for id in queued.thread.after where !done.contains(id) {
                    if let before = queuedThreads.thread(id) {
                        if before.problem != nil { held = held ?? "\"\(before.title)\" is held too" }
                        continue
                    }
                    switch agents.standing(id) {
                    case .done: done.insert(id)
                    case .pending: break
                    case .failed: held = held ?? "\"\(agents.snapshot(id).map { Self.thread($0).title } ?? SessionName.of(id))\" didn't finish"
                    case .gone: held = held ?? "a thread it follows was deleted"
                    }
                }
                let isReady = done.count == queued.thread.after.count
                // One that couldn't start stays held until someone starts it.
                let failedToStart = isReady && queued.done.count == done.count && queued.problem != nil
                let changed = queuedThreads.update(queued.id) {
                    $0.done = done
                    if !failedToStart { $0.problem = held }
                }
                if changed { projectStore.touched() }
                // The digest of its group no longer waits for it, and it says it is held.
                if held != nil, let group = queued.thread.group {
                    queuedThreads.update(queued.id) { $0.thread.group = nil; $0.thread.groupSize = nil }
                    agents.leaveGroup(group, under: queued.parent)
                }
                guard isReady, !failedToStart else { continue }
                // The rest start as others come to rest.
                let left = room[queued.parent] ?? agents.room(under: queued.parent)
                room[queued.parent] = left - 1
                if left > 0 { ready.append(queued.id) }
            }
            return ready
        }
        _ = concurrently(ready) { id in
            guard let queued = self.queuedThreads.thread(id) else { return }
            do { try self.startQueuedThread(id) } catch {
                let reason = (error as? ServiceError)?.message ?? error.localizedDescription
                guard self.queuedThreads.thread(id) != nil else {
                    // Its conversation is there, only its task never reached it.
                    self.agents.notify(queued.parent, of: id, "Thread \"\(queued.title)\" (\(SessionName.of(id)), \(id)) failed: its task couldn't be sent. \(reason)"
                        + "\n\n" + AgentReportFraming.agentOnly(["Send the task again with `tab thread send \(id) -- \"…\"`."]))
                    return
                }
                self.queuedThreads.update(id) {
                    $0.problem = "it couldn't start: \(reason)"
                    $0.thread.group = nil
                    $0.thread.groupSize = nil
                }
                self.projectStore.touched()
                if let group = queued.thread.group { self.agents.leaveGroup(group, under: queued.parent) }
                self.agents.notify(queued.parent, of: id, "Thread \"\(queued.title)\" (\(SessionName.of(id)), \(id)) couldn't start: \(reason)"
                    + "\n\n" + AgentReportFraming.agentOnly(["Start it with `tab thread start \(id)` once that is solved, or drop it with `tab thread delete \(id)`."]))
            }
        }
    }

    /// Starts a queued thread as it stands, whether or not the ones it follows are done.
    @discardableResult
    func startQueuedThread(_ id: SessionId) throws -> AgentChatSnapshot? {
        guard var queued = queuedThreads.claim(id) else { return agents.snapshot(id) }
        var started = false
        defer { queuedThreads.finishStart(id, started: started) }
        // The server stopped right after it started.
        if let snapshot = agents.snapshot(id), snapshot.turns?.isEmpty == false {
            started = true
            return snapshot
        }
        let project = queued.thread.project
        let config = try projectStore.config(project)
        // A coordinator replaced since has a successor.
        if let parent = queued.parent, agents.snapshot(parent).map({ $0.status == .closed }) ?? true { queued.parent = config.coordinatorSession }
        var thread = queued.thread
        // One that follows a single thread goes on in its lane, unless that is merged and gone.
        var inherited: (from: SessionId, lanes: [ProjectLane])?
        if thread.after.count == 1, thread.worktree == nil, thread.repositories.isEmpty,
           !agents.mergesWhenDone(thread.after[0]), let lanes = try? agents.threadLanes(thread.after[0], in: project), !lanes.isEmpty,
           lanes.allSatisfy({ FileManager.default.fileExists(atPath: $0.directory) }) {
            inherited = (thread.after[0], lanes)
        }
        if let inherited {
            let users = inherited.lanes.flatMap { agents.otherOpenThreads(using: $0.worktree, excluding: inherited.from, in: project) } + [inherited.from]
            if let busy = users.first(where: { agents.snapshot($0)?.status == .working || agents.isBusy($0) }) {
                throw ServiceError(.badRequest, "\(SessionName.of(busy)) is at work in the lane it would go on in.")
            }
        }
        let share = Self.followedReportBytes / max(1, thread.after.count)
        let reports = thread.after.map { agents.followedReport($0, bytes: share) ?? "### \(SessionName.of($0))\nIts conversation was deleted." }
        let told = thread.prompt + "\n\n## What the threads before you did\n\n" + reports.joined(separator: "\n\n")
        thread.prompt = told.utf8.count <= Limits.maxInput ? told : thread.prompt
        var plan = try planThread(thread, config: config, caller: queued.caller)
        plan.parent = queued.parent
        plan.reportTo = queued.parent
        let lanes = try inherited.map { inherited in
            inherited.lanes.map { lane in
                var lane = lane
                lane.owned = false
                return lane
            }
        } ?? makeLanes(plan, caller: queued.caller)
        let start = try startThread(plan, lanes: lanes, caller: queued.caller, session: id)
        started = true
        if let inherited {
            // The last thread in a lane is the one that merges and removes it.
            for lane in inherited.lanes where lane.owned {
                agents.transferLaneOwnership(worktree: lane.worktree, from: inherited.from, to: id, in: project)
            }
        }
        if thread.openLane {
            try? openLaneTab(project: project, thread: id, provider: plan.decision.provider, lanes: start.lanes)
        }
        let snapshot = try sendFirstPrompt(plan, start: start)
        // The ones it took over from have nothing left to do.
        for before in queued.thread.after where before == inherited?.from || agents.lanes(of: before).isEmpty {
            if agents.standing(before) == .done, !isShown(before) { try? closeThread(before, in: project) }
        }
        projectStore.touched()
        return snapshot
    }

    /// Whether some pane shows the conversation.
    func isShown(_ session: SessionId) -> Bool {
        tabs.snapshot().repositories.contains { $0.tabs.contains { $0.panes.contains { $0.content.agentSession == session } } }
    }

    // MARK: Finished threads

    /// Looks at what a finished thread left, runs its check and merges its lane, then lets its parent
    /// hear of it. Blocks on Git and the check; call it off the agents' queue.
    func settleThread(_ finish: ThreadFinish) {
        let flow = finish.flow
        let mergeable = finish.lanes.filter { $0.branch != nil && $0.base != nil && $0.branch != $0.base }
        func end(_ addition: String? = nil, succeeded: Bool = true, merged: Bool = false) {
            let facts = concurrently(finish.lanes) { self.laneGit.facts($0) }
            agents.settle(finish, ThreadSettlement(outcome: finish.outcome, succeeded: succeeded, addition: addition,
                                                   lanes: facts.map(\.line), hasWorkToMerge: !merged && facts.contains(where: \.hasWork),
                                                   merged: merged))
        }
        func sendBack(_ problem: String, _ text: String) {
            guard agents.isCurrent(finish) else { return }
            if !agents.sendBack(finish, text) { end(", but \(problem)", succeeded: false) }
        }
        /// Whether the agent left changes it didn't commit, which it is then sent back to do.
        func leavesUncommitted() -> Bool {
            guard flow.merges, let dirty = laneGit.statuses(mergeable).first(where: { $0.uncommitted > 0 }) else { return false }
            let count = "\(dirty.uncommitted) uncommitted change\(dirty.uncommitted == 1 ? "" : "s")"
            sendBack("its lane has \(count).", "Your lane can't be merged yet: `\(dirty.lane.directory)` has \(count). "
                + "Commit what belongs to your task, remove or ignore the rest, and end your turn; Tab then goes on.")
            return true
        }
        guard flow.check != nil || flow.merges else { return end() }
        if leavesUncommitted() { return }
        var checked = false
        // The check runs on what will be merged, so each base comes into its lane first. A base that
        // moves meanwhile is brought in and checked again, up to a point.
        for _ in 0 ..< 3 {
            if flow.merges, let conflict = laneGit.takeBases(mergeable) {
                let files = conflict.files.isEmpty ? "" : " in " + conflict.files.prefix(20).joined(separator: ", ")
                return sendBack("\(conflict.lane.base!) doesn't merge into its lane\(files).",
                                "Your lane can't be merged yet: merging `\(conflict.lane.base!)` into `\(conflict.lane.branch!)` in "
                                    + "`\(conflict.lane.directory)` conflicts\(files). Merge it there, resolve that and end your turn; Tab then goes on.")
            }
            guard let check = flow.check else { break }
            guard agents.isCurrent(finish) else { return }
            agents.setPhase(.checking, of: finish)
            let result = runCheck(check, in: finish)
            guard agents.isCurrent(finish) else { return }
            if let failure = result {
                return sendBack("its check fails: \(failure.what).", "Tab ran your task's check, `\(check)`, and it \(failure.what)."
                    + (failure.output.isEmpty ? "" : " The end of its output:\n\n" + AgentReportFraming.wrap(failure.output))
                    + "\n\nFix what it found and end your turn; Tab then runs it again.")
            }
            checked = true
            if leavesUncommitted() { return }
            if !flow.merges || laneGit.statuses(mergeable).allSatisfy({ $0.behind == 0 }) { break }
        }
        let passed = checked ? "; its check passed" : ""
        guard flow.merges else { return end(passed + ".") }
        guard !mergeable.isEmpty else { return end(passed + "; it has no lane to merge.") }
        guard agents.isCurrent(finish) else { return }
        agents.setPhase(.merging, of: finish)
        let outcomes = ProjectLaneGit.mergeLock.withLock { laneGit.merge(mergeable) }
        for repository in Set(mergeable.map(\.repository)) { broadcast(.gitChanged(repository: repository)) }
        if let conflict = outcomes.first(where: { $0.result == .conflicts }) {
            return sendBack("its lane conflicts with \(conflict.base ?? "its base") in \(conflict.files.prefix(20).joined(separator: ", ")).",
                            "Your lane can't be merged yet. \(conflict.message ?? "It conflicts with its base.") Then end your turn; Tab goes on.")
        }
        // Not the agent's to solve, such as someone's edits in the base's checkout.
        if let blocked = outcomes.first(where: { $0.result == .blocked }) {
            return end(passed + ", but its lane wasn't merged: \(blocked.message ?? "\(blocked.name) can't merge").", succeeded: false)
        }
        let merged = outcomes.filter { $0.result == .merged }.map { "\($0.name) into \($0.base ?? "its base")" }
        end(passed + (merged.isEmpty ? "; it changed nothing to merge." : "; Tab merged \(merged.joined(separator: ", ")). Nothing is left to do for its lane."),
            merged: true)
        // Only once its report is on its way: it goes with its worktrees.
        putAwayMerged(finish)
    }

    private func putAwayMerged(_ finish: ThreadFinish) {
        // Someone looking at its files or its conversation keeps them.
        guard !isShown(finish.session), finish.lanes.allSatisfy({ tabs.snapshot().tabs($0.worktree).isEmpty }),
              agents.snapshot(finish.session)?.status == .idle, !agents.hasJobs(finish.session) else { return }
        do {
            try cleanLanes(finish.lanes, excluding: finish.session, in: finish.project, force: false)
            try closeThread(finish.session, in: finish.project)
        } catch { ServerLog.error("merged thread \(finish.session) kept: \(error)") }
        projectStore.touched()
    }

    /// How long a check may take.
    static let checkLimit: TimeInterval = 45 * 60
    static let checkOutputBytes = 8 * 1024

    /// Runs `command` with the user's shell where the thread works; nil when it passes.
    private func runCheck(_ command: String, in finish: ThreadFinish) -> (what: String, output: String)? {
        let output = LockedBox(Data())
        func tail() -> String {
            let text = String(decoding: output.get(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            // The end says what failed. A character or line the cut fell in goes whole.
            guard text.utf8.count > Self.checkOutputBytes else { return text }
            let end = String(decoding: text.utf8.suffix(Self.checkOutputBytes), as: UTF8.self)
            return String(end[(end.firstIndex(of: "\n").map(end.index(after:)) ?? end.startIndex)...])
        }
        let directory = finish.lanes.first?.directory ?? finish.directory
        var environment = BranchCommandRunner.environment()
        environment["TAB_PROJECT_ID"] = finish.project.description
        environment["CI"] = "1"
        do {
            let result = try ProcessRunner.run(
                BranchCommandRunner.shell(), ["-c", command], directory: directory, environment: environment,
                timeout: Self.checkLimit, outputLimit: 256 * 1024 * 1024, keepsOutput: false,
                isCancelled: { [weak self] in self?.agents.isCurrent(finish) != true },
                onOutput: { chunk in
                    output.update { kept in
                        kept.append(chunk)
                        if kept.count > 8 * Self.checkOutputBytes { kept = Data(kept.suffix(2 * Self.checkOutputBytes)) }
                    }
                })
            return result.succeeded ? nil : ("failed with exit status \(result.status)", tail())
        } catch ProcessFailure.timedOut {
            return ("didn't end within \(Int(Self.checkLimit / 60)) minutes", tail())
        } catch { return ("couldn't run: \(error)", tail()) }
    }
}

extension ProjectLaneGit {
    /// Where a lane stands, in a line, and whether it has commits to merge.
    func facts(_ lane: ProjectLane) -> (line: String, hasWork: Bool) {
        let place = "Lane: " + AgentSessions.describe(lane)
        let status = status(lane)
        guard status.exists else { return (place + ": its folder is gone.", false) }
        guard let branch = lane.branch, let base = lane.base, branch != base else {
            return (place + (status.uncommitted > 0 ? ": \(status.uncommitted) uncommitted." : ": nothing uncommitted."), false)
        }
        var parts: [String] = []
        if status.ahead == 0 { parts.append("no commits of its own") } else {
            let ends = Ends(lane)
            let files = changedFiles(lane, ends, renames: true) ?? []
            parts.append("\(status.ahead) commit\(status.ahead == 1 ? "" : "s") changing \(files.count) file\(files.count == 1 ? "" : "s")"
                + (files.isEmpty ? "" : " (" + files.prefix(12).joined(separator: ", ") + (files.count > 12 ? " and \(files.count - 12) more" : "") + ")"))
            if status.behind == 0 { parts.append("merges cleanly") }
            else if let conflicts = conflicts(lane, ends) {
                parts.append(conflicts.isEmpty ? "merges cleanly" : "conflicts with \(base) in " + conflicts.prefix(8).joined(separator: ", ")
                    + (conflicts.count > 8 ? " and \(conflicts.count - 8) more" : ""))
            }
        }
        parts.append(status.uncommitted == 0 ? "nothing uncommitted" : "\(status.uncommitted) uncommitted")
        return (place + ": " + parts.joined(separator: ", ") + ".", status.ahead > 0)
    }

    /// The files that conflict when the lane meets its base, without touching either; nil when Git can't say.
    func conflicts(_ lane: ProjectLane, _ ends: Ends?) -> [String]? {
        guard let branch = lane.branch, let base = lane.base, Self.isSafeBranch(branch), Self.isSafeBranch(base) else { return nil }
        let ask = { git.mergeTree(lane.directory, ends?.base ?? Self.ref(base), ends?.branch ?? Self.ref(branch)) }
        let answer = if let ends { GitFacts.shared.answer(ends.common, "conflicts \(ends.range)", ask) } else { ask() }
        return answer.map { $0.split(separator: 0).dropFirst().map { String(decoding: $0, as: UTF8.self) } }
    }

    /// Merges each base that moved into its lane; the first lane where that conflicts is left as it was and returned.
    func takeBases(_ lanes: [ProjectLane]) -> (lane: ProjectLane, files: [String])? {
        concurrently(lanes) { lane -> (lane: ProjectLane, files: [String])? in
            guard let base = lane.base, Self.isSafeBranch(base), let apart = divergence(lane, Ends(lane)), apart.ahead > 0, apart.behind > 0,
                  currentBranch(lane.directory) == lane.branch else { return nil }
            do { try git.run(lane.directory, ["merge", "--no-edit", Self.ref(base)]) } catch {
                let files = git.optionalText(lane.directory, Self.diff + ["--name-only", "--diff-filter=U"])
                    .map { $0.split(separator: "\n").map(String.init) } ?? []
                _ = git.optionalText(lane.directory, ["merge", "--abort"])
                return (lane, files)
            }
            return nil
        }.compactMap(\.self).first
    }
}
