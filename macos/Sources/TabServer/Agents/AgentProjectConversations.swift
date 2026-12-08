import Foundation
import TabCore
import TabProtocol

/// A conversation the server starts itself for a coordinated project: its coordinator, or
/// one of the threads under it.
struct AgentProjectStart: Sendable {
    var session = SessionId()
    var project: ProjectId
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
}

extension AgentSessions {
    /// Starts a conversation in a coordinated project, idle until its first message.
    func start(_ start: AgentProjectStart) async throws -> AgentChatSnapshot {
        let access = try queue.sync { () throws -> AgentAccessMode in
            var access = start.accessMode
            if let caller = start.caller {
                guard let entry = entries[caller], entry.snapshot.project == start.project else {
                    throw ServiceError(.unauthorized, "Only the project's own agents can start its threads.")
                }
                access = Self.lower(access, self.access(of: caller))
            }
            if let parent = start.parent, entries[parent].map({ $0.snapshot.status != .closed }) == true {
                // Checks the tree may grow under the parent, and caps the thread at its access.
                if let ceiling = try admitChild(of: parent) { access = Self.lower(access, ceiling) }
            }
            return access
        }
        let options = AgentStartOptions(model: start.model, reasoningEffort: start.effort, accessMode: access)
        _ = try await handle(.create(session: start.session, project: start.project, provider: start.provider, options: options))
        var snapshot = try queue.sync { () throws -> AgentChatSnapshot in
            guard let entry = entries[start.session] else { throw ServiceError.unknownSession(start.session) }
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

    /// Every conversation in `project`, open or closed.
    func snapshots(project: ProjectId) -> [AgentChatSnapshot] {
        queue.sync { entries.values.filter { $0.snapshot.project == project }.map(\.snapshot) }
    }

    /// The conversation's latest snapshot, if the server has it.
    func snapshot(_ session: SessionId) -> AgentChatSnapshot? {
        queue.sync { entries[session]?.snapshot }
    }

    private static func lower(_ a: AgentAccessMode, _ b: AgentAccessMode) -> AgentAccessMode {
        a.exceeds(b) ? b : a
    }
}
