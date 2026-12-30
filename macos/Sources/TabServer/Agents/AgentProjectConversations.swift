import Foundation
import TabCore
import TabProtocol

/// A conversation the server starts itself for a project: its coordinator, or
/// one of the threads under it.
struct AgentProjectStart: Sendable {
    var session = SessionId()
    var project: ProjectId
    /// The repositories and worktrees the thread works in; it starts in the first one's
    /// worktree, else in the project's folder.
    var lanes: [ProjectLane] = []
    var provider: AgentChatProvider
    /// One of the server's `AgentProviderConfig`s of `provider`'s kind; nil for its built-in one.
    var providerID: String?
    var model: String?
    var effort: AgentReasoningEffort?
    var accessMode: AgentAccessMode = .fullAccess
    /// The conversation it reports to and stops with; it may start no more than that one has.
    var parent: SessionId?
    /// The agent asking for it, whose access it may not exceed; nil for the user.
    var caller: SessionId?
    /// Continue by itself once a usage limit resets.
    var autoResume = false
    /// The title it shows until its provider names it.
    var title: String?
    /// Optional task profile that produced this thread's route.
    var profile: ProjectModelProfile?
    /// Human-readable reason the router picked this provider/model.
    var routingReason: String?
    /// Optional fan-in group shared across parallel threads.
    var group: String?
    /// Expected total number of threads in `group`, so the barrier waits for siblings not started yet.
    var groupSize: Int?
    /// When the group reports back to its parent.
    var notify: ProjectThreadNotify?
    /// What Tab does once its agent finishes.
    var flow: ThreadFlow?
}

/// Server-held metadata for one project thread alongside its `AgentChatSnapshot`.
struct AgentProjectThreadMeta: Sendable {
    var project: ProjectId
    var archived: Bool
    var profile: ProjectModelProfile?
    var routingReason: String?
    var group: String?
    var lanes: [ProjectLane]
    /// The command it waits on, when Tab runs one for it.
    var job: String?
    /// Since when it has said nothing, once that is long enough to matter.
    var stalledSince: Date?
    /// What Tab does with its finished work now.
    var phase: ProjectThreadPhase?
}

extension AgentSessions {
    /// Starts a conversation in a project, idle until its first message.
    func start(_ start: AgentProjectStart) async throws -> AgentChatSnapshot {
        let access = try queue.sync { () throws -> AgentAccessMode in
            var ceiling: AgentPermissionLevel?
            var access = start.accessMode
            if let caller = start.caller {
                guard let entry = entries[caller],
                      entry.projectId == start.project || entry.snapshot.repository == start.project else {
                    throw ServiceError(.unauthorized, "Only the project's own agents can start its threads.")
                }
                ceiling = level(of: caller)
                if access.exceeds(self.access(of: caller)) { access = self.access(of: caller) }
            }
            if let parent = start.parent, entries[parent].map({ $0.snapshot.status != .closed }) == true {
                // Checks concurrent active threads and depth under the parent, and caps access.
                if let limit = try admitChild(of: parent, projectThread: true) {
                    ceiling = ceiling.map { $0.exceeds(limit) ? limit : $0 } ?? limit
                }
            }
            // Compared as levels, as the thread's provider reads its access.
            guard let ceiling else { return access }
            return Self.capped(access: access, native: nil, provider: start.provider, at: ceiling).access ?? .standard
        }
        let targetRepository = start.lanes.first?.worktree ?? start.project
        let options = AgentStartOptions(model: start.model, reasoningEffort: start.effort, accessMode: access)
        _ = try await handle(.create(session: start.session, repository: targetRepository, provider: start.provider, options: options))
        var snapshot = try queue.sync { () throws -> AgentChatSnapshot in
            guard let entry = entries[start.session] else { throw ServiceError.unknownSession(start.session) }
            entry.projectId = start.project
            projectIndexLock.withLock {
                sessionProjects[start.session] = start.project
                if !start.lanes.isEmpty { sessionLanes[start.session] = start.lanes }
            }
            entry.threadProfile = start.profile
            entry.threadRoutingReason = start.routingReason
            entry.threadGroup = start.group
            entry.threadGroupSize = start.group == nil ? nil : start.groupSize
            entry.threadNotify = start.notify
            entry.threadLanes = start.lanes
            entry.threadFlow = start.flow
            if let parent = start.parent, entries[parent].map({ $0.snapshot.status != .closed }) == true {
                entry.snapshot.parent = parent
                parents.insert(parent)
            }
            entry.snapshot.providerID = Self.sameProvider(start.providerID, nil, kind: start.provider) ? nil : start.providerID
            if let title = start.title {
                entry.snapshot.providerTitle = title
                titles?.record(title, for: entry.snapshot)
            }
            touch(entry)
            persist(entry)
            return entry.snapshot
        }
        if start.autoResume {
            snapshot = try await handle(.setAutoResume(session: start.session, enabled: true))
        }
        return snapshot
    }

    /// Every conversation belonging to `project`, open or closed (including worktree threads).
    /// The history a Clear or Rewind keeps isn't a thread of its own, so it isn't listed.
    func snapshots(project: ProjectId) -> [AgentChatSnapshot] {
        queue.sync {
            entries.values.filter { !$0.archived && ($0.projectId == project || $0.snapshot.repository == project) }.map(\.snapshot)
        }
    }

    /// Every conversation belonging to `project` with its project thread metadata.
    func projectThreads(project: ProjectId) -> [(snapshot: AgentChatSnapshot, meta: AgentProjectThreadMeta)] {
        projectThreads(projects: [project])[project] ?? []
    }

    /// The same for each of `projects`, in one pass over the conversations.
    func projectThreads(projects: Set<ProjectId>) -> [ProjectId: [(snapshot: AgentChatSnapshot, meta: AgentProjectThreadMeta)]] {
        queue.sync {
            var found: [ProjectId: [(snapshot: AgentChatSnapshot, meta: AgentProjectThreadMeta)]] = [:]
            for entry in entries.values where !entry.archived {
                for project in Set([entry.projectId, entry.snapshot.repository].compactMap { $0 }) where projects.contains(project) {
                    let meta = AgentProjectThreadMeta(
                        project: project, archived: entry.threadArchived, profile: entry.threadProfile,
                        routingReason: entry.threadRoutingReason, group: entry.threadGroup, lanes: entry.threadLanes,
                        job: jobs(of: entry.snapshot.session).first?.title, stalledSince: entry.stalledSince,
                        phase: entry.snapshot.status == .idle ? entry.phase : nil)
                    found[project, default: []].append((entry.snapshot, meta))
                }
            }
            return found
        }
    }

    /// The project `session` belongs to, if any (even when running in a separate worktree).
    /// Safe to call from any thread, including while already on `queue`.
    func projectId(of session: SessionId) -> ProjectId? {
        projectIndexLock.withLock { sessionProjects[session] }
    }

    /// The lanes of `session`, a project thread. Safe to call from any thread, as `projectId(of:)`.
    func lanes(of session: SessionId) -> [ProjectLane] {
        projectIndexLock.withLock { sessionLanes[session] ?? [] }
    }

    /// The lanes of `session`, a thread of `project`.
    func threadLanes(_ session: SessionId, in project: ProjectId) throws -> [ProjectLane] {
        try queue.sync {
            guard let entry = entries[session], entry.projectId == project || entry.snapshot.repository == project else {
                throw ServiceError.unknownSession(session)
            }
            return entry.threadLanes
        }
    }

    /// The lanes of every conversation of `project`, open or closed.
    func allThreadLanes(project: ProjectId) -> [(session: SessionId, lanes: [ProjectLane])] {
        queue.sync {
            entries.values.compactMap { entry in
                guard entry.projectId == project, !entry.threadLanes.isEmpty else { return nil }
                return (entry.snapshot.session, entry.threadLanes)
            }
        }
    }

    /// Other non-archived, non-closed threads in `project` whose lane still uses `worktree`.
    func otherOpenThreads(using worktree: RepositoryId, excluding thread: SessionId,
                          in project: ProjectId) -> [SessionId] {
        queue.sync {
            entries.values.compactMap { entry in
                guard !entry.archived, !entry.threadArchived, entry.projectId == project,
                      entry.snapshot.session != thread, entry.snapshot.status != .closed,
                      entry.threadLanes.contains(where: { $0.worktree == worktree }) else { return nil }
                return entry.snapshot.session
            }
        }
    }

    /// Moves ownership of `worktree` from one thread to another so removing or cleaning the
    /// first leaves the worktree intact for the surviving thread to clean up later.
    func transferLaneOwnership(worktree: RepositoryId, from: SessionId, to: SessionId, in project: ProjectId) {
        queue.sync {
            guard let donor = entries[from], donor.projectId == project,
                  let recipient = entries[to], recipient.projectId == project else { return }
            var donorChanged = false
            for index in donor.threadLanes.indices where donor.threadLanes[index].worktree == worktree && donor.threadLanes[index].owned {
                donor.threadLanes[index].owned = false
                donorChanged = true
            }
            var recipientChanged = false
            for index in recipient.threadLanes.indices where recipient.threadLanes[index].worktree == worktree && !recipient.threadLanes[index].owned {
                recipient.threadLanes[index].owned = true
                recipientChanged = true
            }
            projectIndexLock.withLock {
                if donorChanged { sessionLanes[from] = donor.threadLanes }
                if recipientChanged { sessionLanes[to] = recipient.threadLanes }
            }
            if donorChanged {
                touch(donor)
                persist(donor)
            }
            if recipientChanged {
                touch(recipient)
                persist(recipient)
            }
        }
    }

    /// Marks a project thread archived or unarchived.
    func setThreadArchived(_ session: SessionId, in project: ProjectId, archived: Bool) throws {
        try queue.sync {
            guard let entry = entries[session],
                  entry.projectId == project || entry.snapshot.repository == project else {
                throw ServiceError.unknownSession(session)
            }
            guard entry.threadArchived != archived else { return }
            entry.threadArchived = archived
            touch(entry)
            persist(entry)
        }
    }

    /// Updates a coordinator's default provider/model/effort when Project Settings change.
    /// When the provider changes on an idle runtime, retires the runtime so the next turn uses the new provider.
    func applyCoordinatorDefaults(_ session: SessionId, provider: AgentChatProvider?, providerID: String?,
                                  model: String?, effort: AgentReasoningEffort?) {
        queue.sync {
            guard let entry = entries[session], entry.snapshot.status != .closed else { return }
            let targetProvider = provider ?? entry.snapshot.provider
            let targetProviderID = Self.sameProvider(providerID, nil, kind: targetProvider) ? nil : providerID
            let providerChanged = targetProvider != entry.snapshot.provider
                || !Self.sameProvider(targetProviderID, entry.snapshot.providerID, kind: targetProvider)
            if providerChanged && entry.snapshot.status == .idle {
                if entry.runtime != nil { retireRuntime(entry, reason: "project settings changed") }
                if entry.snapshot.providerSession != nil || entry.hasSuccessfulTurn {
                    let oldTitle = providers(entry.snapshot.providerID, entry.snapshot.provider).title
                    entry.handoffFrom = entry.handoffFrom ?? oldTitle
                    entry.snapshot.providerSession = nil
                    entry.forkSource = nil
                    entry.forkPoint = nil
                    entry.lastProviderMessage = nil
                    entry.turnForkPoints.removeAll()
                }
                entry.snapshot.provider = targetProvider
                entry.snapshot.providerID = targetProviderID
            } else if !entry.hasSuccessfulTurn && entry.snapshot.providerSession == nil {
                entry.snapshot.provider = targetProvider
                entry.snapshot.providerID = targetProviderID
            }
            entry.snapshot.model = model
            entry.snapshot.reasoningEffort = effort
            touch(entry)
            persist(entry)
        }
    }

    /// The conversation's latest snapshot, if the server has it.
    func snapshot(_ session: SessionId) -> AgentChatSnapshot? {
        queue.sync { entries[session]?.snapshot }
    }

    /// Moves open threads in `project` whose parent was `oldParent` under `newParent`.
    /// Reports still owed go to `newParent`, and any already due are delivered to it now, as are
    /// reports `oldParent` had queued but not read, and its jobs.
    func reparentThreads(in project: ProjectId, from oldParent: SessionId, to newParent: SessionId) {
        queue.sync {
            guard oldParent != newParent, let successor = entries[newParent] else { return }
            moveJobs(from: oldParent, to: newParent)
            if let old = entries[oldParent] { moveQueuedReports(from: old, to: successor) }
            let moving = entries.values.filter { entry in
                !entry.archived && entry.projectId == project && entry.snapshot.parent == oldParent
                    && (entry.snapshot.status != .closed || entry.owesReport || entry.groupReportedEarly
                        || (entry.threadGroup != nil && !entry.groupSettled))
            }
            guard !moving.isEmpty else { return }
            parents.insert(newParent)
            for entry in moving {
                entry.snapshot.parent = newParent
                entry.shownToParent = nil
                touch(entry)
                persist(entry)
            }
            for entry in moving where entry.owesReport { reportIfDue(entry) }
        }
    }

    /// Moves reports waiting in `old`'s queue to `new`'s, ahead of the old conversation closing,
    /// which empties it. Call on `queue`.
    private func moveQueuedReports(from old: Entry, to new: Entry) {
        for record in old.inbox.records where record.display?.state == .queued {
            guard let prompt = record.prompt, record.report != nil || record.reportGroup != nil else { continue }
            do {
                try mutateInbox(new) { inbox in
                    if let child = record.report { try inbox.report(prompt, on: child) }
                    if let group = record.reportGroup { try inbox.reportGroup(prompt, group: group) }
                }
                try mutateInbox(old) { $0.records.removeAll { $0.id == record.id } }
            } catch {
                new.snapshot.items.append(AgentChatItem(kind: .notice, text:
                    "A report for the previous coordinator couldn't be carried over: \(error.localizedDescription)"))
            }
        }
        touch(new)
    }

    /// Delivers reports waiting in an idle conversation's queue.
    func deliverQueuedReports(_ session: SessionId) {
        queue.sync {
            guard let entry = entries[session], entry.snapshot.status == .idle, !entry.submitting else { return }
            drainInbox(entry)
        }
    }

    /// Count of currently active (`.working` or `.waiting`) project threads keyed by provider config ID.
    func activeThreadCounts() -> [String: Int] {
        queue.sync {
            var counts: [String: Int] = [:]
            for entry in entries.values where entry.projectId != nil
                && (entry.snapshot.status == .working || entry.snapshot.status == .waiting) {
                counts[providers(entry.snapshot.providerID, entry.snapshot.provider).id, default: 0] += 1
            }
            return counts
        }
    }

    /// Stops/closes `session` if needed, clears project indices, and deletes its conversation files.
    func closeAndDelete(_ session: SessionId) async throws {
        let (open, group) = try queue.sync { () throws -> (Bool, [SessionId]) in
            guard let entry = entries[session] else { throw ServiceError.unknownSession(session) }
            // Its group no longer waits for it.
            var group: [SessionId] = []
            if let name = entry.threadGroup, !entry.groupSettled {
                for sibling in entries.values where sibling !== entry && sibling.threadGroup == name && !sibling.groupSettled
                    && sibling.snapshot.parent == entry.snapshot.parent {
                    sibling.threadGroupSize = sibling.threadGroupSize.map { max(1, $0 - 1) }
                    persist(sibling)
                    group.append(sibling.snapshot.session)
                }
                entry.owesReport = false
                entry.groupReportedEarly = false
                entry.groupSettled = true
            }
            return (entry.snapshot.status != .closed, group)
        }
        if open { _ = try await handle(.close(session: session)) }
        _ = try await delete(session)
        queue.sync { for sibling in group { if let entry = entries[sibling] { reportIfDue(entry) } } }
    }

    // MARK: Automatic coordinator rollover

    /// Checks whether an idle project coordinator crossed its auto-reset context threshold.
    /// First runs a single flush turn so it writes active state to `MEMORY.md`, then notifies
    /// `onCoordinatorRollover` once that turn settles cleanly with no queued prompts.
    /// Call on `queue`.
    func maybeRolloverCoordinator(_ entry: Entry) {
        guard !stopping, !entry.archived, !entry.resetting,
              entry.snapshot.status == .idle, !entry.submitting, entry.deliveryID == nil,
              entry.inbox.visible.isEmpty,
              let project = entry.projectId else { return }
        let session = entry.snapshot.session
        guard let threshold = coordinatorAutoResetThreshold?(project, session) else {
            if entry.coordinatorRolloverPhase != .none { entry.coordinatorRolloverPhase = .none }
            return
        }
        switch entry.coordinatorRolloverPhase {
        case .rotating:
            return
        case .flushing(let triggeredTokens):
            if entry.snapshot.turns?.last?.outcome == .interrupted {
                entry.coordinatorRolloverPhase = .none
                return
            }
            let used = max(triggeredTokens, entry.snapshot.contextUsage?.usedTokens ?? triggeredTokens)
            entry.coordinatorRolloverPhase = .rotating
            let callback = onCoordinatorRollover
            Task.detached { callback?(project, session, used) }
        case .none:
            guard let used = entry.snapshot.contextUsage?.usedTokens else { return }
            if used < threshold {
                // Compaction brought the session back under the limit, so it may roll over later.
                entry.coordinatorRolloverAttempted = false
                return
            }
            guard !entry.coordinatorRolloverAttempted,
                  entry.snapshot.turns?.last?.outcome == .completed else { return }
            entry.coordinatorRolloverAttempted = true
            entry.coordinatorRolloverPhase = .flushing(usedTokens: used)
            let usedText = Self.formatTokenCount(used)
            let limitText = Self.formatTokenCount(threshold)
            entry.snapshot.items.append(AgentChatItem(
                kind: .notice,
                text: "Coordinator context reached \(usedText) tokens (auto-reset limit: \(limitText)). Saving active state to MEMORY.md before starting a fresh session."))
            let snapshot = entry.snapshot
            let prompt = AgentPrompt(
                text: Self.flushPromptOpening + " \(usedText) tokens (the project's \(limitText) auto-reset limit). "
                    + "Before Tab starts a fresh coordinator session, save what only you know with `tab project memory`: "
                    + "decisions, open questions and next steps, in the notes this project keeps for them or else in MEMORY.md "
                    + "(concise, under 12 KB). Tab itself hands over the open threads, their lanes and any reports still to come, "
                    + "so don't list those. Then reply with a short handoff summary.",
                model: snapshot.model, effort: snapshot.reasoningEffort,
                provider: snapshot.provider, providerID: snapshot.providerID,
                planMode: snapshot.planMode == true)
            do {
                _ = try handleInbox(.submit(session: session, prompt: prompt), entry: entry, byParent: false)
            } catch {
                entry.coordinatorRolloverPhase = .none
                entry.snapshot.items.append(AgentChatItem(
                    kind: .notice,
                    text: "Automatic coordinator reset couldn't start: \(error.localizedDescription)"))
                touch(entry)
            }
        }
    }

    static let flushPromptOpening = "Your context reached"

    /// Whether `session` is still idle with an empty inbox and waiting to complete its automatic rollover.
    func canCompleteCoordinatorRollover(_ session: SessionId) -> Bool {
        queue.sync {
            guard !stopping, let entry = entries[session],
                  entry.coordinatorRolloverPhase == .rotating,
                  entry.snapshot.status == .idle, !entry.submitting, entry.deliveryID == nil,
                  entry.inbox.visible.isEmpty else { return false }
            return true
        }
    }

    /// Cancels an in-flight rollover phase if rotation failed or was superseded.
    func clearCoordinatorRollover(_ session: SessionId, notice: String? = nil) {
        queue.sync {
            guard let entry = entries[session] else { return }
            entry.coordinatorRolloverPhase = .none
            if let notice {
                entry.snapshot.items.append(AgentChatItem(kind: .notice, text: notice))
                touch(entry)
                persist(entry)
            }
        }
    }

    /// Appends a visible notice item to `session`.
    func appendNotice(_ session: SessionId, text: String) {
        queue.sync {
            guard let entry = entries[session], entry.snapshot.status != .closed else { return }
            entry.snapshot.items.append(AgentChatItem(kind: .notice, text: text))
            touch(entry)
            persist(entry)
        }
    }

    static func formatTokenCount(_ tokens: Int) -> String {
        if tokens >= 1_000_000 {
            let millions = Double(tokens) / 1_000_000
            return millions.rounded() == millions ? "\(Int(millions))M" : String(format: "%.1fM", millions)
        }
        return "\(max(1, (tokens + 500) / 1_000))k"
    }
}
