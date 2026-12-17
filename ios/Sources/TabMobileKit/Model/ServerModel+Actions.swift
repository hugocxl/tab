import Foundation
import TabConnection
import TabProtocol

extension AgentChatItem {
    /// An approval that waits for a yes or no: unanswered, and not a question.
    public var isPendingApproval: Bool { kind == .approval && !isComplete && questionnaire == nil }
}

/// Answering an agent from outside its pane, as a notification's actions do.
extension ServerModel {
    /// Allows or denies the approval `requestId` names, the one the
    /// notification showed. Throws, answering nothing, when that request no
    /// longer waits, so a yes never lands on a newer request the person never
    /// saw. Without a request id only a denial goes through.
    public func answerApproval(session: SessionId, requestId: String?, allow: Bool, event: UInt64?) async throws {
        let client = try await liveClient()
        let snapshot = try await client.agentChat(.read(session: session))
        let request = try Self.approvalToAnswer(in: snapshot, requestId: requestId, allow: allow)
        _ = try await client.agentChat(.approve(session: session, request: request.id, allow: allow))
        if let event { try? await client.acknowledgeActivity([event]) }
    }

    /// Sends `text` to `session`'s agent, with the model and settings its
    /// conversation uses now; while it works the Mac queues it.
    public func reply(session: SessionId, text: String, event: UInt64?) async throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let client = try await liveClient()
        let snapshot = try await client.agentChat(.read(session: session))
        let prompt = AgentPrompt(text: text, model: snapshot.model, effort: snapshot.reasoningEffort, provider: snapshot.provider,
                                 providerID: snapshot.providerID, planMode: snapshot.planMode ?? false)
        _ = try await client.agentChat(.submit(session: session, prompt: prompt))
        if let event { try? await client.acknowledgeActivity([event]) }
    }

    /// The approval the agent waits on, the one its pane's panel answers:
    /// the first unanswered one that isn't a question.
    static func pendingApproval(in snapshot: AgentChatSnapshot) -> AgentChatItem? {
        snapshot.items.first(where: \.isPendingApproval)
    }

    /// The approval a notification's answer goes to. With `requestId`, only
    /// that request, still waiting; without one, only a denial of the pending
    /// approval, never an allow. Fails closed otherwise.
    static func approvalToAnswer(in snapshot: AgentChatSnapshot, requestId: String?, allow: Bool) throws -> AgentChatItem {
        if let requestId {
            guard let item = snapshot.items.first(where: { $0.id == requestId && $0.isPendingApproval }) else {
                throw ConnectError.failed("This approval is no longer waiting.")
            }
            return item
        }
        guard !allow else { throw ConnectError.failed("Open the agent to approve this request.") }
        guard let item = pendingApproval(in: snapshot) else { throw ConnectError.failed("This approval is no longer waiting.") }
        return item
    }

    private func liveClient() async throws -> ServerClient {
        guard let client = await connection(within: .seconds(20)) else {
            throw ConnectError.failed("Couldn't reach \(server.name).")
        }
        return client
    }
}

/// Repositories as the Mac's sidebar manages them: added from a folder,
/// renamed, removed, and worktrees whose folder is gone pruned.
extension ServerModel {
    /// The folders directly inside `path` on the Mac.
    public func listFolders(_ path: ServerPath) async throws -> [ServerPath] {
        try await liveClient().listFolders(path)
    }

    /// Adds `directory` as a repository; one already listed is returned instead.
    @discardableResult
    public func addRepository(_ directory: ServerPath) async throws -> RepositoryId {
        if let existing = repositories.first(where: { $0.directory == directory }) { return existing.id }
        let repository = RepositoryDescriptor.new(directory: directory)
        try await mutate(.create(repository))
        return repository.id
    }

    public func renameRepository(_ repository: RepositoryId, to name: String) async throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        try await mutate(.rename(repository: repository, name: name))
    }

    /// Removes a repository and its worktrees from Tab; their folders stay
    /// and the Mac ends their terminals.
    public func removeRepository(_ repository: RepositoryId) async throws {
        for child in repositories where child.parentId == repository { try await mutate(.delete(child.id)) }
        try await mutate(.delete(repository))
    }

    /// Forgets a worktree whose folder was deleted outside Tab.
    public func pruneWorktree(_ repository: RepositoryId) async throws {
        try await mutate(.pruneWorktree(repository))
    }

    private func mutate(_ mutation: RepositoryMutation) async throws {
        _ = try await liveClient().mutateRepository(RepositoryIntent(mutation: mutation))
        try? await readCatalog()
    }

    /// The folder above `path`, nil at the root.
    public static func parentFolder(of path: ServerPath) -> ServerPath? {
        var text = Substring(path.rawValue)
        guard text != "/" else { return nil }
        while text.count > 1, text.hasSuffix("/") { text = text.dropLast() }
        guard let slash = text.lastIndex(of: "/") else { return nil }
        let parent = text[..<slash]
        return ServerPath(parent.isEmpty ? "/" : String(parent))
    }
}

/// Terminals still running that no tab shows, as the Mac's sidebar offers
/// them again.
extension ServerModel {
    /// `repository`'s live terminals that no pane shows.
    public func detachedTerminals(in repository: RepositoryId) async throws -> [RepositorySession] {
        let shown = Set((board?.repositories ?? []).flatMap(\.tabs).flatMap(\.panes).compactMap(\.content.session))
        return try await liveClient().availableRepositorySessions(repository).filter { !shown.contains($0.info.id) }
    }

    /// Shows `session` again in a pane of `repository`'s one tab, or a new
    /// tab; Home, which holds many, gets a new one.
    @discardableResult
    public func reattach(_ session: SessionId, in repository: RepositoryId) throws -> TabId {
        let pane = Pane(content: .terminal(session: session))
        let tabs = board?.repositories.first { $0.repository == repository }?.tabs ?? []
        if repository != home, let tab = tabs.first(where: { !$0.panes.isEmpty }), let anchor = tab.panes.last?.id {
            try perform(.insertPane(pane, anchor: anchor, edge: .down))
            return tab.id
        }
        let tab = Tab(pane: pane)
        try perform(.createTab(repository: repository, tab: tab, after: tabs.last?.id))
        return tab.id
    }
}
