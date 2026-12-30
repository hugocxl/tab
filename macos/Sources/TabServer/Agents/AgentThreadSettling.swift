import Foundation
import TabProtocol

/// What Tab does with a thread's work once its agent finishes, asked for when the thread was made.
struct ThreadFlow: Codable, Hashable, Sendable {
    /// Run in the thread's folder; the agent goes on when it fails.
    var check: String?
    /// Merge the lane, then put the thread away.
    var merges = false
}

/// What a finished turn left behind, once Tab looked at its lanes and did what its `ThreadFlow` asks.
struct ThreadSettlement: Codable, Hashable, Sendable {
    /// The `ReportOutcome.key` of the turn it is about.
    var outcome: String
    /// Whether the work is done: threads that follow this one may start.
    var succeeded = true
    /// Goes on "finished" in the report, such as `; its check passed.`
    var addition: String?
    /// Where each lane stands, a line each.
    var lanes: [String] = []
    /// Whether a lane has commits its base lacks.
    var hasWorkToMerge = false
    /// Tab merged the lane, so nothing keeps its worktrees.
    var merged = false
}

/// A finished turn to look at.
struct ThreadFinish: Sendable {
    var session: SessionId
    var project: ProjectId
    var outcome: String
    var lanes: [ProjectLane]
    var directory: String
    var flow: ThreadFlow
}

/// Between a thread's agent finishing and its parent hearing of it, Tab looks at what it left, runs
/// its check and merges its lane. The parent then gets one report that says it all, instead of being
/// woken to ask for the lane's state, start a check and merge.
extension AgentSessions {
    /// How often a thread is sent back to its work before its parent has to look.
    static let maxSendBacks = 3

    /// What `entry`'s latest work came to, with what Tab found and did since. Call on `queue`.
    func outcome(of entry: Entry) -> ReportOutcome? {
        guard let settlement = entry.settlement else { return Self.reportOutcome(entry.snapshot) }
        let turn = entry.snapshot.turns?.last?.userItemID ?? "-"
        // Put away since, it still finished.
        let closed = entry.snapshot.status == .closed && settlement.outcome == "\(turn):finished"
        guard var outcome = closed ? ReportOutcome(key: settlement.outcome, final: true, headline: "finished.", includesReply: true)
            : Self.reportOutcome(entry.snapshot), outcome.key == settlement.outcome else { return Self.reportOutcome(entry.snapshot) }
        outcome.finished = settlement.succeeded
        if let addition = settlement.addition { outcome.headline = "finished" + addition }
        return outcome
    }

    /// Whether `entry`'s finished turn still has to be looked at before anyone hears of it; starts that.
    /// Call on `queue`.
    func isSettling(_ entry: Entry) -> Bool {
        guard let settleThread, !entry.archived, let project = entry.projectId,
              let turns = entry.snapshot.turns, !turns.isEmpty,
              let outcome = Self.reportOutcome(entry.snapshot), outcome.finished, !awaitsAgents(entry) else {
            entry.settling = nil
            entry.phase = nil
            return false
        }
        if entry.settling == outcome.key { return true }
        guard entry.settlement?.outcome != outcome.key, entry.threadFlow != nil || !entry.threadLanes.isEmpty else { return false }
        entry.settling = outcome.key
        settleThread(ThreadFinish(session: entry.snapshot.session, project: project, outcome: outcome.key,
                                  lanes: entry.threadLanes, directory: entry.directory, flow: entry.threadFlow ?? ThreadFlow()))
        return true
    }

    /// Whether `finish` is still the thread's latest work, rather than overtaken by a message, a close or a stop.
    func isCurrent(_ finish: ThreadFinish) -> Bool { queue.sync { currentEntry(finish) != nil } }

    private func currentEntry(_ finish: ThreadFinish) -> Entry? {
        guard !stopping, let entry = entries[finish.session], entry.settling == finish.outcome,
              Self.reportOutcome(entry.snapshot)?.key == finish.outcome else { return nil }
        return entry
    }

    /// Shows what Tab does with the thread.
    func setPhase(_ phase: ProjectThreadPhase?, of finish: ThreadFinish) {
        queue.sync {
            guard let entry = currentEntry(finish), entry.phase != phase else { return }
            entry.phase = phase
            touch(entry)
        }
    }

    /// Whether Tab checks or merges the thread's work now.
    func isBusy(_ session: SessionId) -> Bool {
        queue.sync { entries[session].map { $0.settling != nil && $0.threadFlow != nil } ?? false }
    }

    /// Takes in what became of a finished turn, and reports it. Returns whether the turn was still the latest.
    @discardableResult
    func settle(_ finish: ThreadFinish, _ settlement: ThreadSettlement) -> Bool {
        queue.sync {
            guard let entry = currentEntry(finish) else { return false }
            entry.settling = nil
            entry.phase = nil
            entry.sendBacks = 0
            entry.settlement = settlement
            touch(entry)
            persist(entry)
            reportIfDue(entry)
            return true
        }
    }

    /// Ends the check of a thread whose agent rests, as Stop asks; false when none runs. Call on `queue`.
    func stopChecking(_ entry: Entry) -> Bool {
        guard let outcome = entry.settling, entry.phase == .checking, entry.snapshot.status == .idle else { return false }
        entry.settling = nil
        entry.phase = nil
        entry.sendBacks = 0
        entry.settlement = ThreadSettlement(outcome: outcome, succeeded: false, addition: ", but its check was stopped before it ended.")
        touch(entry)
        persist(entry)
        return true
    }

    /// Sends the agent back to its work with `text`, as a turn that owes what the last one owed. False
    /// once it was sent back often enough, or when it can't be: its parent has to look.
    func sendBack(_ finish: ThreadFinish, _ text: String) -> Bool {
        queue.sync {
            guard let entry = currentEntry(finish), entry.sendBacks < Self.maxSendBacks, !entry.inbox.paused else { return false }
            entry.sendBacks += 1
            entry.settling = nil
            entry.phase = nil
            // A report's turn: nobody typed it, and it leaves what the thread owes as it was.
            deliverReport(text, on: finish.session, headline: "couldn't be sent back.", to: entry)
            touch(entry)
            return true
        }
    }

    // MARK: Threads that follow others

    /// Where a thread stands for one that waits for it.
    enum Standing: Equatable { case done, pending, failed, gone }

    func standing(_ session: SessionId) -> Standing {
        queue.sync {
            guard let entry = entries[session] else { return .gone }
            if isSettling(entry) || entry.snapshot.turns?.isEmpty != false && entry.snapshot.status != .closed { return .pending }
            guard let outcome = outcome(of: entry) else { return .pending }
            if outcome.finished { return awaitsAgents(entry) ? .pending : .done }
            // Closed without a settlement, it was put away after its last turn ended by itself.
            if entry.snapshot.status == .closed, entry.settlement?.outcome != outcome.key, entry.threadFlow == nil,
               entry.snapshot.turns?.last?.outcome == .completed { return .done }
            return !outcome.final || holdsFailureReport(entry) ? .pending : .failed
        }
    }

    /// What a thread that follows `session` is told of it, its reply cut to `bytes`.
    func followedReport(_ session: SessionId, bytes: Int) -> String? {
        queue.sync {
            guard let entry = entries[session] else { return nil }
            let snapshot = entry.snapshot
            var lines = ["### \(Server.thread(snapshot).title) (\(SessionName.of(session)))"]
            lines += Self.laneLines(entry)
            let reply = Self.latestReply(snapshot).trimmingCharacters(in: .whitespacesAndNewlines)
            if !reply.isEmpty {
                let clipped = Self.utf8Prefix(reply, bytes: bytes)
                lines.append("\n" + AgentReportFraming.wrap(clipped)
                    + (clipped.count < reply.count ? "\n\nCut short; `tab agent read \(session) --all` prints all of it." : ""))
            }
            return lines.joined(separator: "\n")
        }
    }

    /// Where each of `entry`'s lanes stands, as last looked at, else where they are.
    static func laneLines(_ entry: Entry) -> [String] {
        if let settlement = entry.settlement, !settlement.lanes.isEmpty { return settlement.lanes }
        return entry.threadLanes.map { "Lane: " + describe($0) }
    }

    static func describe(_ lane: ProjectLane) -> String {
        "\(lane.name) (`\(lane.directory)`\(lane.branch.map { ", branch \($0)" } ?? "")\(lane.base.map { " → \($0)" } ?? ""))"
    }

    /// Whether `session` was started by `ancestor` or an agent below it.
    func isBelow(_ session: SessionId, _ ancestor: SessionId) -> Bool { queue.sync { ancestors(of: session).contains(ancestor) } }

    func mergesWhenDone(_ session: SessionId) -> Bool { queue.sync { entries[session]?.threadFlow?.merges == true } }

    /// How many more threads `parent` may have at work now.
    func room(under parent: SessionId?) -> Int {
        guard let parent else { return .max }
        return queue.sync {
            Self.maxOpenChildren - entries.values.filter {
                $0.snapshot.parent == parent && ($0.snapshot.status == .working || $0.snapshot.status == .waiting)
            }.count
        }
    }

    /// Takes one thread that never started out of its group's count, and settles the group if only it was missing.
    func leaveGroup(_ group: String, under parent: SessionId?) {
        queue.sync {
            let siblings = entries.values.filter {
                $0.threadGroup == group && $0.snapshot.parent == parent && !$0.groupSettled
            }
            for sibling in siblings {
                sibling.threadGroupSize = sibling.threadGroupSize.map { max(1, $0 - 1) }
                persist(sibling)
            }
            for sibling in siblings { reportIfDue(sibling) }
        }
    }

    /// Tells `parent` something of a thread that has no conversation yet.
    func notify(_ parent: SessionId?, of thread: SessionId, _ text: String) {
        queue.sync {
            guard let parent = parent.flatMap({ entries[$0] }), parent.snapshot.status != .closed, !parent.resetting else { return }
            deliverReport(text, on: thread, headline: "couldn't start.", to: parent)
        }
    }

    // MARK: The parent's view

    /// Where the threads under `entry` stand, for its agent alone, leaving out those in `told`; nil outside
    /// a project. It comes with every report, so the agent needn't list its threads. Call on `queue`.
    func board(for entry: Entry, leavingOut told: Set<SessionId> = []) -> [String]? {
        guard entry.projectId != nil else { return nil }
        let id = entry.snapshot.session
        var working: [String] = [], waiting: [String] = [], resting: [String] = []
        for child in entries.values.sorted(by: { $0.snapshot.session < $1.snapshot.session })
            where child.snapshot.parent == id && !child.archived && !child.threadArchived && child.snapshot.status != .closed
                && !told.contains(child.snapshot.session) {
            let name = "\"\(Self.utf8Prefix(Server.thread(child.snapshot).title, bytes: 80))\" (\(SessionName.of(child.snapshot.session)))"
            switch child.snapshot.status {
            case .working: working.append(name)
            case .waiting: waiting.append(name)
            default:
                if let phase = child.phase { working.append(name + ", \(phase.rawValue)") }
                else { resting.append(name + (child.settlement?.hasWorkToMerge == true ? ", not merged" : "")) }
            }
        }
        let queued = queuedThreads?.titles(under: id) ?? []
        func line(_ what: String, _ names: [String]) -> String? {
            guard !names.isEmpty else { return nil }
            return "- \(what): " + names.prefix(12).joined(separator: "; ") + (names.count > 12 ? "; and \(names.count - 12) more" : "")
        }
        let lines = [line("At work", working), line("Waiting for the user", waiting), line("Queued", queued),
                     line("At rest", resting)].compactMap(\.self)
        return lines.isEmpty ? ["You have no other open thread."] : ["Your other threads now:"] + lines
    }

    /// Puts away the threads whose reports `entry` took in and left alone, once its turn is over: those that
    /// finished in the project's own folder, where nothing is left to merge. A message opens one again. Call on `queue`.
    func putAwayReported(_ entry: Entry) {
        guard !entry.reportsTaken.isEmpty, entry.snapshot.status == .idle, entry.deliveryID == nil, !entry.submitting,
              entry.snapshot.turns?.last?.outcome == .completed, let project = entry.projectId else { return }
        let taken = entry.reportsTaken
        entry.reportsTaken = [:]
        let done = taken.compactMap { id, outcome -> SessionId? in
            guard let child = entries[id], child.snapshot.parent == entry.snapshot.session, child.threadLanes.isEmpty,
                  child.projectId == project, !child.threadArchived, child.snapshot.status == .idle, !child.owesReport,
                  child.inbox.visible.isEmpty, !awaitsAgents(child),
                  let now = self.outcome(of: child), now.finished, now.key == outcome else { return nil }
            return id
        }
        if !done.isEmpty { putAwayThreads?(project, done) }
    }
}
