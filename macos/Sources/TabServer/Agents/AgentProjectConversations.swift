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
    /// When the group reports back to its parent.
    var notify: ProjectThreadNotify?
}

/// Server-held metadata for one project thread alongside its `AgentChatSnapshot`.
struct AgentProjectThreadMeta: Sendable {
    var project: ProjectId
    var archived: Bool
    var profile: ProjectModelProfile?
    var routingReason: String?
    var group: String?
    var lanes: [ProjectLane]
}

extension AgentSessions {
    /// Starts a conversation in a project, idle until its first message.
    func start(_ start: AgentProjectStart) async throws -> AgentChatSnapshot {
        let access = try queue.sync { () throws -> AgentAccessMode in
            var access = start.accessMode
            if let caller = start.caller {
                guard let entry = entries[caller],
                      entry.projectId == start.project || entry.snapshot.repository == start.project else {
                    throw ServiceError(.unauthorized, "Only the project's own agents can start its threads.")
                }
                access = Self.lower(access, self.access(of: caller))
            }
            if let parent = start.parent, entries[parent].map({ $0.snapshot.status != .closed }) == true {
                // Checks concurrent active threads and depth under the parent, and caps access.
                if let ceiling = try admitChild(of: parent, projectThread: true) { access = Self.lower(access, ceiling) }
            }
            return access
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
            entry.threadNotify = start.notify
            entry.threadLanes = start.lanes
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
    func snapshots(project: ProjectId) -> [AgentChatSnapshot] {
        queue.sync {
            entries.values.filter { $0.projectId == project || $0.snapshot.repository == project }.map(\.snapshot)
        }
    }

    /// Every conversation belonging to `project` with its project thread metadata.
    func projectThreads(project: ProjectId) -> [(snapshot: AgentChatSnapshot, meta: AgentProjectThreadMeta)] {
        queue.sync {
            entries.values.compactMap { entry in
                guard entry.projectId == project || entry.snapshot.repository == project else { return nil }
                let meta = AgentProjectThreadMeta(
                    project: project, archived: entry.threadArchived, profile: entry.threadProfile,
                    routingReason: entry.threadRoutingReason, group: entry.threadGroup, lanes: entry.threadLanes)
                return (entry.snapshot, meta)
            }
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

    private static func lower(_ a: AgentAccessMode, _ b: AgentAccessMode) -> AgentAccessMode {
        a.exceeds(b) ? b : a
    }
}
