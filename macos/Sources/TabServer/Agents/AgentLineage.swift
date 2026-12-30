import Foundation
import TabProtocol

/// Agent conversations started by other agent conversations.
///
/// The server records the caller of `create` and `fork` as the new conversation's
/// `parent`, from the process tree rather than anything the caller says (`AgentCallers`).
/// From then on:
///
/// - **Access only narrows.** A conversation an agent starts gets at most that agent's
///   access, and an agent can't drive or raise a conversation with more access than it
///   has, nor approve anything. Access compares as `AgentPermissionLevel`, from both Tab's
///   access mode and the provider's own mode, since `.standard` is Ask for Claude Code but
///   Accept edits for Codex and Auto for Antigravity, and Claude's Auto is `.standard` too. It manages (stops, closes, answers, sets the access of) only
///   itself and the conversations below it. The user, calling with no agent, may do all.
/// - **Stop reaches the whole tree.** `stop` with `descendants` interrupts every open
///   conversation below the one stopped.
/// - **Children report back.** When work the parent asked for ends, fails, or waits for the
///   user, a report is queued to the parent, which delivers it when the parent is free, so
///   the parent can end its turn instead of waiting. Reading the child first withdraws it.
extension AgentSessions {
    /// How deep a tree of agents may grow: the user's agent, its agents, and so on.
    static let maxLineageDepth = 4
    /// Open conversations one agent may have started at once.
    static let maxOpenChildren = 16
    /// The most of a child's reply a report carries; the rest stays in the child.
    static let reportReplyBytes = 8 * 1024

    // MARK: Lineage

    /// `id`'s parent, its parent, and so on, nearest first. Call on `queue`.
    func ancestors(of id: SessionId) -> [SessionId] {
        var chain: [SessionId] = []
        var current = entries[id]?.snapshot.parent
        while let next = current, !chain.contains(next), chain.count <= Self.maxLineageDepth * 4 {
            chain.append(next)
            current = entries[next]?.snapshot.parent
        }
        return chain
    }

    /// Every open conversation below `id`, parents before their children. Call on `queue`.
    func openDescendants(of id: SessionId) -> [Entry] {
        var found: [Entry] = []
        var seen: Set<SessionId> = [id]
        var frontier = [id]
        while !frontier.isEmpty {
            let parents = Set(frontier)
            frontier = []
            for entry in entries.values where entry.snapshot.parent.map(parents.contains) == true
                && entry.snapshot.status != .closed && seen.insert(entry.snapshot.session).inserted {
                found.append(entry)
                frontier.append(entry.snapshot.session)
            }
        }
        return found
    }

    /// The most access a conversation `caller` starts may have, after checking the tree
    /// may grow there; nil when the user starts it. Call on `queue`.
    /// For project threads (`projectThread: true`), caps *actively running* threads
    /// rather than historical finished threads that stay readable in the Threads panel.
    func admitChild(of caller: SessionId?, projectThread: Bool = false) throws -> AgentPermissionLevel? {
        guard let caller else { return nil }
        guard caller != AgentCallers.sharedAgentServer else {
            throw ServiceError(.unauthorized, "Commands a shared agent server runs can't start agents. Ask the user to start it.")
        }
        guard let parent = entries[caller], parent.snapshot.status != .closed else {
            throw ServiceError(.unauthorized, "The agent asking for this is closed.")
        }
        guard ancestors(of: caller).count + 1 < Self.maxLineageDepth else {
            throw ServiceError(.badRequest, "Agents are nested \(Self.maxLineageDepth) deep here, the most Tab allows. Do this work yourself, or report back to the agent that started you.")
        }
        if projectThread {
            let active = entries.values.filter {
                $0.snapshot.parent == caller
                    && ($0.snapshot.status == .working || $0.snapshot.status == .waiting)
            }.count
            guard active < Self.maxOpenChildren else {
                throw ServiceError(.badRequest, "You have \(active) active threads running, the most Tab allows at once. Wait for one to finish or stop it with tab agent stop.")
            }
        } else {
            let open = entries.values.filter { $0.snapshot.parent == caller && $0.snapshot.status != .closed }.count
            guard open < Self.maxOpenChildren else {
                throw ServiceError(.badRequest, "You have \(open) agents open, the most Tab allows. A finished agent counts until its pane closes: close finished ones with tab pane close, or their tabs with tab tab close.")
            }
        }
        return level(of: caller)
    }

    /// Makes a fork the child of whoever forked it, whatever its source's parent was: the
    /// caller, or no one for the user. A caller's fork gets at most `ceiling`, its level,
    /// in both its access mode and its provider's own mode.
    func adopt(_ snapshot: inout AgentChatSnapshot, by caller: SessionId?, ceiling: AgentPermissionLevel?) {
        snapshot.parent = caller
        if let caller { parents.insert(caller) }
        guard let ceiling else { return }
        // Never more than the caller's own access mode, nor its level.
        if let caller, (snapshot.accessMode ?? .standard).exceeds(access(of: caller)) { snapshot.accessMode = access(of: caller) }
        Self.cap(&snapshot, at: ceiling)
    }

    // MARK: Access

    /// What `caller` may do without asking; a conversation that is gone may do the least.
    /// Call on `queue`.
    func access(of caller: SessionId) -> AgentAccessMode {
        entries[caller].map { $0.snapshot.accessMode ?? .standard } ?? .ask
    }

    /// What `caller` may do without asking, across providers; a conversation that is gone,
    /// or a shared agent server, may do the least. Call on `queue`.
    func level(of caller: SessionId) -> AgentPermissionLevel {
        entries[caller].map { Self.level($0.snapshot) } ?? .ask
    }

    /// The level a conversation's access mode and provider mode amount to.
    static func level(_ snapshot: AgentChatSnapshot) -> AgentPermissionLevel {
        AgentPermissionLevel(provider: snapshot.provider, access: snapshot.accessMode, native: snapshot.nativePermissionMode)
    }

    /// `access` and `native` for `provider`, lowered to at most `ceiling`: unchanged when they
    /// don't exceed it, else the settings of `provider`'s highest level that doesn't.
    static func capped(access: AgentAccessMode?, native: AgentNativePermissionMode?, provider: AgentChatProvider,
                       at ceiling: AgentPermissionLevel) -> (access: AgentAccessMode?, native: AgentNativePermissionMode?) {
        guard AgentPermissionLevel(provider: provider, access: access, native: native).exceeds(ceiling) else { return (access, native) }
        let settings = ceiling.highest(for: provider).settings(for: provider)
        return (settings.access, settings.native)
    }

    /// Lowers `snapshot`'s access mode and provider mode to at most `ceiling`.
    static func cap(_ snapshot: inout AgentChatSnapshot, at ceiling: AgentPermissionLevel) {
        let capped = capped(access: snapshot.accessMode, native: snapshot.nativePermissionMode, provider: snapshot.provider, at: ceiling)
        snapshot.accessMode = capped.access
        snapshot.nativePermissionMode = capped.native
    }

    /// Whether `caller` may type into a terminal `starter` asked for (nil: the user's).
    func mayType(_ caller: SessionId, into starter: SessionId?) -> Bool {
        queue.sync {
            if level(of: caller) == .fullAccess { return true }
            guard let starter else { return false }
            return starter == caller || ancestors(of: starter).contains(caller)
        }
    }

    /// Refuses what an agent `caller` may not do to `request`'s conversation: anything that
    /// would get around its own access. The user, with no caller, may do everything.
    /// Call on `queue`.
    func authorize(_ request: AgentChatRequest, caller: SessionId?) throws {
        guard let caller else { return }
        let mine = level(of: caller)
        let myAccess = access(of: caller)
        func target(_ id: SessionId) throws -> Entry {
            guard let entry = entries[id] else { throw ServiceError.unknownSession(id) }
            return entry
        }
        func drivable(_ id: SessionId) throws {
            let snapshot = try target(id).snapshot
            let level = Self.level(snapshot)
            guard !level.exceeds(mine), !(snapshot.accessMode ?? .standard).exceeds(myAccess) else {
                let (theirs, yours) = level.exceeds(mine) ? (level.title, mine.title) : ((snapshot.accessMode ?? .standard).title, myAccess.title)
                throw ServiceError(.unauthorized, "That agent has \(theirs) and you have \(yours), so you can't give it work. Ask the user to do it in its pane, or lower its access first.")
            }
        }
        func mineToManage(_ id: SessionId) throws {
            guard id == caller || ancestors(of: id).contains(caller) else {
                throw ServiceError(.unauthorized, "Only the user, or the agent that started that agent, can do that.")
            }
        }
        switch request {
        case .create(_, _, let provider, let options):
            if let access = options?.accessMode {
                let level = AgentPermissionLevel(provider: provider, access: access, native: nil)
                if level.exceeds(mine) || access.exceeds(myAccess) {
                    let (yours, theirs) = level.exceeds(mine) ? (mine.title, level.title) : (myAccess.title, access.title)
                    throw ServiceError(.unauthorized, "You have \(yours), so the agents you start can't have \(theirs). Ask the user to raise it in the new agent's pane.")
                }
            }
        case .send(let id, _, _, _, _, _, _), .submit(let id, _), .schedule(let id, _, _), .deliverQueued(let id, _, _),
             .resumeQueue(let id), .editQueued(let id, _, _, _, _), .editQueuedPrompt(let id, _, _, _), .moveQueued(let id, _, _, _),
             .removeQueued(let id, _, _), .setAutoResume(let id, _):
            try drivable(id)
        case .setAccess(let id, let access):
            try mineToManage(id)
            let snapshot = try target(id).snapshot
            let level = AgentPermissionLevel(provider: snapshot.provider, access: access, native: snapshot.nativePermissionMode)
            if level.exceeds(mine) || access.exceeds(myAccess) {
                let (yours, theirs) = level.exceeds(mine) ? (mine.title, level.title) : (myAccess.title, access.title)
                throw ServiceError(.unauthorized, "You have \(yours), so you can't give an agent \(theirs). Ask the user to change it in that agent's pane.")
            }
        case .approve, .decide:
            throw ServiceError(.unauthorized, "Only the user can approve an agent's requests, in that agent's pane.")
        case .answer(let id, _, _, _):
            guard id != caller else { throw ServiceError(.unauthorized, "Only the user can answer your own questions.") }
            try mineToManage(id)
            try drivable(id)
        case .setPlan(let id, _), .clear(let id, _, _), .interrupt(let id), .stop(let id, _), .close(let id):
            try mineToManage(id)
        case .read, .collect, .fork:
            break
        }
    }

    /// Refuses conversation changes that are the user's to make, such as restoring files a
    /// turn changed, when an agent asks. Reading and forking stay open. Call on `queue`.
    func authorize(_ request: AgentConversationRequest, caller: SessionId?) throws {
        guard caller != nil else { return }
        switch request {
        case .subagentSteps, .toolOutput, .earlier, .subagentEarlier, .searchEarlier, .readSince, .fork:
            return
        case .revert, .rewind, .retryCheckpoint, .reopen, .setRetention, .delete, .markSeen, .setNativePermissionMode:
            // An agent never widens what a conversation may do without asking, nor says the
            // user has seen something.
            throw ServiceError(.unauthorized, "Only the user can do that, in the agent's pane.")
        case .stopTask(let id, _):
            guard let caller, id == caller || ancestors(of: id).contains(caller) else {
                throw ServiceError(.unauthorized, "Only the user, or the agent that started that agent, can do that.")
            }
        case .setStatus(let id, _):
            // An agent posts its own status, and may for the agents it started.
            guard let caller, id == caller || ancestors(of: id).contains(caller) else {
                throw ServiceError(.unauthorized, "An agent sets only its own status, or that of an agent it started.")
            }
        }
    }

    // MARK: Activity

    /// `entry`'s snapshot as the sidebar sees it. The agents it started that work for it,
    /// or whose reports wait for it, are listed with the agents its provider started, so a
    /// parent that ended its turn to wait on them shows as working until they report.
    /// Call on `queue`.
    func activitySnapshot(_ entry: Entry) -> AgentChatSnapshot {
        var snapshot = entry.snapshot
        let id = snapshot.session
        let running = jobs(of: id).map {
            AgentSubagent(id: $0.session.description, description: $0.title, agentType: "Shell", background: true,
                          startedAt: $0.startedAt)
        }
        if !running.isEmpty {
            snapshot.subagents = Array(((snapshot.subagents ?? []) + running).prefix(AgentSubagent.maxCount))
        }
        // Most conversations never start one; they skip the scan.
        guard parents.contains(id) else { return snapshot }
        let reporting = Set(entry.inbox.records.compactMap { $0.prompt == nil ? nil : $0.report })
        let reportingGroups = Set(entry.inbox.records.compactMap { $0.prompt == nil ? nil : $0.reportGroup })
        let children = entries.values.filter { child in
            child.snapshot.parent == id && (child.owesReport || reporting.contains(child.snapshot.session)
                || child.threadGroup.map(reportingGroups.contains) == true)
        }
        guard !children.isEmpty else { return snapshot }
        let listed = children.map { child -> AgentSubagent in
            let status: AgentSubagent.Status = switch child.snapshot.status {
            case .working, .waiting: child.owesReport ? .running : .completed
            // Idle, it may still be waiting on agents of its own before it reports.
            case .idle where child.owesReport && awaitsAgents(child): .running
            case .idle: child.snapshot.turns?.last?.outcome == .interrupted ? .stopped : .completed
            case .failed: .failed
            case .closed: .stopped
            }
            let started = child.snapshot.turns?.last?.startedAt
            let task = child.snapshot.items.first { $0.kind == .user && !$0.isAutomaticTurn }?.text
                .split(whereSeparator: \.isNewline).first.map { String($0.prefix(160)) }
            return AgentSubagent(id: "tab-agent-" + child.snapshot.session.description,
                                 description: task ?? SessionName.of(child.snapshot.session), agentType: Self.tabAgentType,
                                 background: true, status: status,
                                 activity: child.snapshot.status == .waiting ? "Waiting for the user" : nil,
                                 startedAt: started, finishedAt: status == .running ? nil : child.snapshot.turns?.last?.completedAt,
                                 provider: child.snapshot.provider.activityProvider)
        }.sorted { ($0.startedAt ?? .distantPast) < ($1.startedAt ?? .distantPast) }
        let own = snapshot.subagents ?? []
        snapshot.subagents = own + listed.prefix(max(0, AgentSubagent.maxCount - own.count))
        return snapshot
    }

    /// `AgentSubagent.agentType` of an agent conversation listed under the one that started it.
    static let tabAgentType = "Tab agent"

    /// Tells the sidebar about `entry`'s parent when what it shows of `entry` changed.
    /// Call on `queue` when `entry` changes.
    func republishParent(of entry: Entry) {
        guard let parentID = entry.snapshot.parent, let parent = entries[parentID] else { return }
        let shown = "\(entry.snapshot.status.rawValue):\(entry.owesReport):\(entry.snapshot.turns?.count ?? 0):\(awaitsAgents(entry))"
        guard shown != entry.shownToParent else { return }
        entry.shownToParent = shown
        activityChanged(activitySnapshot(parent), parent.directory)
    }

    // MARK: Reports

    /// What a conversation's latest work came to, for its parent: nil while it works.
    /// `key` tells one outcome from the next; `final` outcomes end what the parent asked for.
    struct ReportOutcome: Equatable {
        var key: String
        var final: Bool
        var headline: String
        var includesReply: Bool
        /// The turn ended by itself, rather than stopping, failing, or closing.
        var finished = false
        /// The turn ended, but commands or agents its provider runs in the background go on.
        var background = false
    }

    static func reportOutcome(_ snapshot: AgentChatSnapshot) -> ReportOutcome? {
        let turn = snapshot.turns?.last?.userItemID ?? "-"
        switch snapshot.status {
        case .working:
            return nil
        case .waiting:
            let pending = snapshot.items.last { $0.kind == .approval && !$0.isComplete }
            let asks = pending?.questionnaire != nil ? "for the user to answer a question" : "for the user to approve \(pending?.text ?? "a request")"
            return ReportOutcome(key: "\(turn):waiting:\(pending?.id ?? "-")", final: false,
                                 headline: "is waiting \(asks) in its pane. You can't answer that for it; tell the user if it holds you up.",
                                 includesReply: false)
        case .idle:
            let last = snapshot.turns?.last
            if last?.outcome == .interrupted {
                return ReportOutcome(key: "\(turn):stopped", final: true, headline: "was stopped before it finished.",
                                     includesReply: true)
            }
            if last?.outcome == .failed {
                // The provider carries on, but this turn failed, such as at a usage limit.
                let notice = last?.failure?.message
                    ?? snapshot.items.last(where: { $0.kind == .notice })?.text ?? "the turn failed"
                return ReportOutcome(key: "\(turn):failed", final: true, headline: "failed: \(notice)", includesReply: true,
                                     finished: false)
            }
            let running = snapshot.subagents?.filter { $0.status == .running } ?? []
            if !running.isEmpty {
                let names = running.prefix(3).map(\.description).joined(separator: ", ")
                    + (running.count > 3 ? " and \(running.count - 3) more" : "")
                return ReportOutcome(key: "\(turn):background", final: false,
                                     headline: "ended its turn, but this is still running: \(names). Its work isn't finished; "
                                         + "Tab reports again when that ends.",
                                     includesReply: true, background: true)
            }
            return ReportOutcome(key: "\(turn):finished", final: true, headline: "finished.", includesReply: true,
                                 finished: true)
        case .failed:
            let notice = snapshot.items.last { $0.kind == .notice }?.text ?? "the provider stopped"
            return ReportOutcome(key: "\(turn):failed", final: true, headline: "failed: \(notice)", includesReply: true)
        case .closed:
            return ReportOutcome(key: "\(turn):closed", final: true, headline: "was closed.", includesReply: false)
        }
    }

    /// The last message of the latest reply, as `tab agent read` prints it.
    static func latestReply(_ snapshot: AgentChatSnapshot) -> String {
        let lastUser = snapshot.items.lastIndex { $0.kind == .user } ?? -1
        return snapshot.items.indices.reversed().first { index in
            index > lastUser && snapshot.items[index].kind == .assistant
        }.map { snapshot.items[$0].text } ?? ""
    }

    static func reportText(_ snapshot: AgentChatSnapshot, _ outcome: ReportOutcome) -> String {
        let id = snapshot.session.description
        var text = "Agent \(SessionName.of(snapshot.session)) (\(id)), which you started, \(outcome.headline)"
        if outcome.includesReply {
            let reply = latestReply(snapshot).trimmingCharacters(in: .whitespacesAndNewlines)
            if !reply.isEmpty {
                let clipped = utf8Prefix(reply, bytes: reportReplyBytes)
                text += "\n\nIts reply" + (clipped.count < reply.count ? ", cut short:" : ":") + "\n\n" + AgentReportFraming.wrap(clipped)
            }
        }
        text += "\n\nRead all of it with `tab agent read \(id) --all`; give it more work with `tab agent send \(id) \"…\"`."
        return text
    }

    /// Richer report text for a project thread: includes title, model, duration, status note,
    /// working directory (when in a repo/worktree) and changed files.
    static func projectThreadReportText(_ entry: Entry, _ outcome: ReportOutcome, following: [QueuedThread] = []) -> String {
        let snapshot = entry.snapshot
        let id = snapshot.session.description
        let name = SessionName.of(snapshot.session)
        let title = Server.thread(snapshot).title
        var meta: [String] = []
        let providerLabel = snapshot.providerID ?? snapshot.provider.rawValue
        if let model = snapshot.model, !model.isEmpty {
            meta.append("\(providerLabel)/\(model)")
        } else {
            meta.append(providerLabel)
        }
        if let profile = entry.threadProfile { meta.append("profile \(profile.rawValue)") }
        if let turn = snapshot.turns?.last, let end = turn.completedAt {
            let secs = max(0, Int(end.timeIntervalSince(turn.startedAt).rounded()))
            meta.append(secs >= 60 ? "\(secs / 60)m \(secs % 60)s" : "\(secs)s")
        }
        if let project = entry.projectId, snapshot.repository != project, entry.threadLanes.isEmpty {
            meta.append("dir \(entry.directory)")
        }
        var lines: [String] = []
        var next: [String] = []
        lines.append("Thread \"\(title)\" (\(name), \(id)) \(outcome.headline)")
        if !meta.isEmpty { lines.append("Details: " + meta.joined(separator: " · ")) }
        if let note = snapshot.statusNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            lines.append("Status note: \(note)")
        }
        if entry.settlement?.lanes.isEmpty == false || !entry.threadLanes.isEmpty {
            lines += laneLines(entry)
        } else if let checkpoint = snapshot.turns?.last?.checkpoint, checkpoint.totalFiles > 0 {
            let listed = checkpoint.files.prefix(8).map(\.path)
            let extra = checkpoint.totalFiles > listed.count ? " (+\(checkpoint.totalFiles - listed.count) more)" : ""
            lines.append("Changed files (\(checkpoint.totalFiles)): " + listed.joined(separator: ", ") + extra)
        }
        if outcome.includesReply {
            let reply = latestReply(snapshot).trimmingCharacters(in: .whitespacesAndNewlines)
            if !reply.isEmpty {
                let clipped = utf8Prefix(reply, bytes: reportReplyBytes)
                lines.append("\nReply" + (clipped.count < reply.count ? " (cut short):" : ":") + "\n\n" + AgentReportFraming.wrap(clipped))
                if clipped.count < reply.count { next.append("`tab agent read \(id) --all` prints the whole reply.") }
            }
        }
        if entry.settlement?.hasWorkToMerge == true {
            next.append("If the work is right, `tab thread merge \(id) --clean` merges it and puts the thread away. More work goes to it "
                + "with `tab thread send \(id) -- \"…\"`.")
        } else if !outcome.finished, outcome.final {
            next.append("`tab thread send \(id) -- \"…\"` sends it on.")
        }
        if !outcome.finished, !following.isEmpty {
            next.append("Queued behind it, and starting once it finishes: " + following.map { "\"\($0.title)\" (\($0.id))" }.joined(separator: ", ")
                + ". `tab thread start` starts one anyway, `tab thread delete` drops it.")
        }
        if !next.isEmpty { lines.append("\n" + AgentReportFraming.agentOnly(next)) }
        return lines.joined(separator: "\n")
    }

    /// Combined report for a fan-in group of project threads once every thread in the group settles.
    static func groupReportText(group: String, members: [(entry: Entry, outcome: ReportOutcome)]) -> String {
        let finished = members.filter { $0.outcome.finished }.count
        let failed = members.filter { $0.outcome.key.hasSuffix(":failed") || $0.outcome.key.hasSuffix(":finished") && !$0.outcome.finished }.count
        let stopped = members.filter { $0.outcome.key.hasSuffix(":stopped") || $0.outcome.key.hasSuffix(":closed") }.count
        var counts = ["\(finished)/\(members.count) finished"]
        if failed > 0 { counts.append("\(failed) failed") }
        if stopped > 0 { counts.append("\(stopped) stopped") }
        let running = members.filter(\.outcome.background).count
        if running > 0 { counts.append("\(running) still running in the background") }
        var sections = ["Thread group \"\(group)\" settled (" + counts.joined(separator: ", ") + "):"]
        // Each reply gets a fair share, and all of them stay well under one prompt's limit.
        let perThreadLimit = min(max(2048, (reportReplyBytes * 2) / max(1, min(members.count, 4))),
                                 max(512, (Limits.maxInput / 2) / max(1, members.count)))
        for (entry, outcome) in members {
            let snapshot = entry.snapshot
            let id = snapshot.session.description
            let title = Server.thread(snapshot).title
            let providerLabel = snapshot.providerID ?? snapshot.provider.rawValue
            let modelPart = snapshot.model.map { "/\($0)" } ?? ""
            var header = "### \(title) (\(SessionName.of(snapshot.session)), \(id)) — \(providerLabel)\(modelPart) — \(outcome.headline)"
            if !entry.threadLanes.isEmpty {
                header += "\n" + laneLines(entry).joined(separator: "\n")
            } else if let project = entry.projectId, snapshot.repository != project {
                header += "\nWorking directory: \(entry.directory)"
            }
            if let note = snapshot.statusNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                header += "\nStatus note: \(note)"
            }
            if entry.threadLanes.isEmpty, let checkpoint = snapshot.turns?.last?.checkpoint, checkpoint.totalFiles > 0 {
                let listed = checkpoint.files.prefix(6).map(\.path)
                let extra = checkpoint.totalFiles > listed.count ? " (+\(checkpoint.totalFiles - listed.count) more)" : ""
                header += "\nChanged files (\(checkpoint.totalFiles)): " + listed.joined(separator: ", ") + extra
            }
            if outcome.includesReply {
                let reply = latestReply(snapshot).trimmingCharacters(in: .whitespacesAndNewlines)
                if !reply.isEmpty {
                    let clipped = utf8Prefix(reply, bytes: perThreadLimit)
                    header += "\n\n" + AgentReportFraming.wrap(clipped + (clipped.count < reply.count ? "\n[…cut; read all with `tab agent read \(id) --all`]" : ""))
                }
            }
            sections.append(header)
        }
        if members.contains(where: { $0.entry.settlement?.hasWorkToMerge == true }) {
            sections.append(AgentReportFraming.agentOnly(["`tab thread merge <id> --clean` merges a lane whose work is right and puts its thread away; "
                + "`tab thread send <id> -- \"…\"` gives one more work."]))
        }
        return sections.joined(separator: "\n\n")
    }

    /// Whether `entry` failed in a way automatic failover or a scheduled usage resume may
    /// still undo, so its parent shouldn't hear of it yet. Call on `queue`.
    func holdsFailureReport(_ entry: Entry) -> Bool {
        let failed = entry.snapshot.status == .failed
            || (entry.snapshot.status == .idle && entry.snapshot.turns?.last?.outcome == .failed)
        guard failed else { return false }
        // The prompt that carries on elsewhere is saved before its turn starts; until then the
        // conversation still reads as failed. One that couldn't be delivered no longer counts.
        let failingOver = entry.failoverPromptID.map { id in
            entry.inbox.records.contains {
                $0.id == id && ($0.display?.state == .delivering || ($0.display?.state == .queued && !entry.inbox.paused))
            }
        } == true
        return entry.failoverInFlight || failingOver
            || entry.inbox.records.contains(where: { $0.usageResume == true && $0.display?.state == .queued })
    }

    /// Queues a report to `entry`'s parent when work the parent asked for reached a new
    /// outcome. Call on `queue` after `entry` changes.
    func reportIfDue(_ entry: Entry) {
        if isSettling(entry) { return }
        announceRest(entry)
        guard let parentID = entry.snapshot.parent else { return }
        if !entry.owesReport {
            // Stopped or taken over before its group settled, it no longer holds the others up.
            if let group = entry.threadGroup, let notify = entry.threadNotify, notify != .onEach, !entry.groupSettled,
               entry.snapshot.status != .working, entry.snapshot.status != .waiting {
                settleGroup(group, under: parentID)
            }
            return
        }
        guard let outcome = outcome(of: entry), outcome.key != entry.reportedOutcome else { return }
        // While automatic rate-limit failover or a scheduled usage resume is pending,
        // hold the failure report so the parent isn't woken by a transient limit stop.
        if holdsFailureReport(entry) { return }
        // A turn that ended to wait on its own agents hasn't finished what the parent asked;
        // it reports once their reports are in and it is done.
        if outcome.finished || outcome.background, awaitsAgents(entry) { return }

        // Fan-in barrier for grouped project threads (`onAllDone` / `onFailureOrAllDone`).
        if let group = entry.threadGroup, let notify = entry.threadNotify, notify != .onEach {
            let wakeEarly = notify == .onFailureOrAllDone && !outcome.finished && !outcome.background
            if !wakeEarly {
                settleGroup(group, under: parentID)
                return
            }
            if outcome.final {
                // It tells the parent now, and still counts toward the group's digest.
                entry.groupReportedEarly = true
                entry.owesReport = false
                entry.reportedOutcome = outcome.key
                persist(entry)
                // The last of the group to settle: the digest says it all, in one wake.
                if settleGroup(group, under: parentID) { return }
                guard let parent = entries[parentID], parent.snapshot.status != .closed, !parent.resetting else { return }
                deliverReport(Self.projectThreadReportText(entry, outcome), on: entry.snapshot.session,
                              headline: outcome.headline, to: parent)
                return
            }
        }

        entry.reportedOutcome = outcome.key
        if outcome.final { entry.owesReport = false }
        persist(entry)
        let following = queuedThreads?.following(entry.snapshot.session).filter { $0.parent == parentID } ?? []
        // The next one takes it from here and tells the parent of both.
        if outcome.finished, following.contains(where: { $0.problem == nil }) { return }
        // A closed parent has no one to tell; the child stays readable.
        guard let parent = entries[parentID], parent.snapshot.status != .closed, !parent.resetting else { return }
        let text = entry.projectId != nil
            ? Self.projectThreadReportText(entry, outcome, following: following)
            : Self.reportText(entry.snapshot, outcome)
        deliverReport(text, on: entry.snapshot.session, headline: outcome.headline, to: parent)
    }

    /// Lets queued threads know, once for each outcome, that `entry` came to rest. Call on `queue`.
    private func announceRest(_ entry: Entry) {
        guard let queuedThreads, !queuedThreads.isEmpty, entry.projectId != nil, let outcome = outcome(of: entry), outcome.final,
              outcome.key != entry.announcedOutcome, !holdsFailureReport(entry), !(outcome.finished && awaitsAgents(entry)) else { return }
        entry.announcedOutcome = outcome.key
        threadCameToRest?()
    }

    /// Delivers the digest of thread group `group` under `parentID` once every member of
    /// its wave has settled and as many as it expects have started. Returns whether it did.
    /// Call on `queue`.
    @discardableResult
    private func settleGroup(_ group: String, under parentID: SessionId) -> Bool {
        let members = entries.values.filter { $0.snapshot.parent == parentID && $0.threadGroup == group }
        let siblings = members.filter { $0.owesReport || $0.groupReportedEarly }
        // The group's size counts every member that started, even one stopped since, but none
        // whose digest went out already: a follow-up to one of those is a wave of its own.
        let started = members.filter {
            !$0.groupSettled && ($0.owesReport || $0.groupReportedEarly || $0.snapshot.turns?.isEmpty == false)
        }
        let expectedSize = started.compactMap(\.threadGroupSize).max() ?? 0
        if siblings.isEmpty || started.count < expectedSize { return false }
        let stillPending = siblings.contains { sibling in
            // One that reported early has settled.
            guard sibling.owesReport else { return false }
            if isSettling(sibling) { return true }
            guard let outcome = outcome(of: sibling) else { return true }
            if outcome.finished || outcome.background, awaitsAgents(sibling) { return true }
            if holdsFailureReport(sibling) { return true }
            return !outcome.final && !outcome.background
        }
        if stillPending { return false }
        let settled: [(entry: Entry, outcome: ReportOutcome)] = siblings.compactMap { sibling in
            guard let outcome = outcome(of: sibling) else { return nil }
            return (sibling, outcome)
        }.sorted { ($0.entry.snapshot.turns?.first?.startedAt ?? .distantPast) < ($1.entry.snapshot.turns?.first?.startedAt ?? .distantPast) }
        for (sibling, outcome) in settled {
            sibling.reportedOutcome = outcome.key
            // One still running in the background reports by itself once that ends.
            sibling.owesReport = outcome.background
            sibling.groupReportedEarly = false
        }
        for member in started + siblings {
            member.groupSettled = true
            persist(member)
        }
        guard let parent = entries[parentID], parent.snapshot.status != .closed, !parent.resetting else { return true }
        let text = Self.groupReportText(group: group, members: settled)
        let prompt = reportPrompt(text, for: parent)
        do {
            try mutateInbox(parent) { try $0.reportGroup(prompt, group: group) }
        } catch {
            parent.snapshot.items.append(AgentChatItem(kind: .notice, text:
                "Thread group \"\(group)\" settled. Its report couldn't be queued: \(error.localizedDescription)"))
            touch(parent)
            persist(parent)
            return true
        }
        if parent.snapshot.status == .idle { drainInbox(parent) }
        return true
    }

    private func reportPrompt(_ text: String, for parent: Entry) -> AgentPrompt {
        AgentPrompt(text: text, model: parent.snapshot.model,
                    effort: parent.snapshot.reasoningEffort, provider: parent.snapshot.provider,
                    providerID: parent.snapshot.providerID, planMode: parent.snapshot.planMode == true)
    }

    /// Queues `text` for `parent` as the report on `child`, an agent or job it started.
    func deliverReport(_ text: String, on child: SessionId, headline: String, to parent: Entry) {
        let prompt = reportPrompt(text, for: parent)
        do {
            try mutateInbox(parent) { try $0.report(prompt, on: child) }
        } catch {
            parent.snapshot.items.append(AgentChatItem(kind: .notice, text:
                "Agent \(SessionName.of(child)) \(headline) Its report couldn't be queued: \(error.localizedDescription)"))
            touch(parent)
            persist(parent)
            return
        }
        // An idle parent takes it now. One that failed, or stopped with the server, waits
        // for the user to carry on, as its notice says; the report waits in its queue.
        if parent.snapshot.status == .idle { drainInbox(parent) }
    }

    /// Whether agents or jobs `entry` started still work for it, or their reports wait in its queue.
    /// Call on `queue`.
    func awaitsAgents(_ entry: Entry) -> Bool {
        let id = entry.snapshot.session
        if !jobs(of: id).isEmpty || queuedThreads?.awaits(id) == true { return true }
        if entry.inbox.records.contains(where: { ($0.report != nil || $0.reportGroup != nil) && $0.prompt != nil }) { return true }
        guard parents.contains(id) else { return false }
        return entries.values.contains { $0.snapshot.parent == id && $0.owesReport && $0.snapshot.status != .closed }
    }

    /// The parent collected `entry` after its work ended, so a report on it still queued
    /// is news it already has. Call on `queue`.
    func withdrawReport(_ entry: Entry, readBy caller: SessionId?) {
        guard let caller, entry.snapshot.parent == caller, entry.snapshot.status != .working,
              let parent = entries[caller], parent.inbox.records.contains(where: { $0.report == entry.snapshot.session }) else { return }
        try? mutateInbox(parent) { _ = $0.withdrawReport(on: entry.snapshot.session) }
    }
}

extension AgentPermissionLevel {
    /// Its place from Ask, the least, to Full access, the most.
    var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    /// Whether this lets a conversation do more without asking than `other` does.
    func exceeds(_ other: AgentPermissionLevel) -> Bool { rank > other.rank }

    /// The most of `provider`'s levels that doesn't exceed this one.
    func highest(for provider: AgentChatProvider) -> AgentPermissionLevel {
        Self.levels(for: provider).last { !$0.exceeds(self) } ?? .ask
    }
}
