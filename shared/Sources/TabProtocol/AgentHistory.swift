import Foundation

/// Lists conversations Claude Code and Codex saved for a repository's folder
/// outside Tab, so a conversation can continue one.
public struct AgentHistoryRequest: Hashable, Codable, Sendable {
    /// The repository whose folder the provider conversations were saved for.
    public var repository: RepositoryId

    /// A request for `repository`'s history.
    public init(repository: RepositoryId) {
        self.repository = repository
    }

    /// The wire keeps the names this field was first sent with.
    private enum CodingKeys: String, CodingKey {
        case repository = "project"
    }
}

/// One conversation a provider CLI saved on the server.
public struct AgentHistoryEntry: Hashable, Codable, Sendable, Identifiable {
    /// The kind of agent that saved it.
    public var provider: AgentChatProvider
    /// The provider's own session ID, which resumes it.
    public var providerSession: String
    /// The conversation's title as the provider recorded it.
    public var title: String
    /// When it last changed.
    public var updatedAt: Date
    /// The provider, such as `claude-work`, whose folder saved it, which continues it.
    /// Nil from servers that read only each kind's default folder.
    public var providerID: String?

    /// A key unique across providers, from the provider's ID and session.
    public var id: String { (providerID ?? provider.rawValue) + ":" + providerSession }

    /// An entry; `providerID` is nil for a kind's own folder.
    public init(provider: AgentChatProvider, providerSession: String, title: String, updatedAt: Date, providerID: String? = nil) {
        self.provider = provider
        self.providerSession = providerSession
        self.title = title
        self.updatedAt = updatedAt
        self.providerID = providerID
    }

    /// Provider session IDs name files on the server, so only plain identifiers pass.
    public static func validate(providerSession: String) throws(ErrorCode) {
        guard !providerSession.isEmpty, providerSession.utf8.count <= 128,
              providerSession.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") })
        else { throw .badRequest }
    }
}

/// The provider conversations kept for a repository's folder that no open conversation continues.
public struct AgentHistoryReply: Hashable, Codable, Sendable {
    /// The most entries one reply lists.
    public static let maxEntries = 200
    /// The longest a title may be, in bytes.
    public static let maxTitleBytes = 512
    /// The entries the server lists.
    public var entries: [AgentHistoryEntry]
    /// Older conversations were left out.
    public var truncated: Bool
    /// Tab's own conversations for the repository that no pane shows, newest first.
    /// Absent from servers that predate reopening them.
    public var conversations: [AgentSavedConversation]?

    public init(entries: [AgentHistoryEntry], truncated: Bool = false, conversations: [AgentSavedConversation]? = nil) {
        self.entries = entries
        self.truncated = truncated
        self.conversations = conversations
    }

    /// Throws `.badRequest` when there are too many entries, a session ID isn't a plain identifier, or a title or provider ID is too long.
    public func validate() throws(ErrorCode) {
        guard entries.count <= Self.maxEntries else { throw .badRequest }
        for entry in entries {
            try AgentHistoryEntry.validate(providerSession: entry.providerSession)
            guard entry.title.utf8.count <= Self.maxTitleBytes, (entry.providerID?.utf8.count ?? 0) <= 64 else { throw .badRequest }
        }
        guard (conversations?.count ?? 0) <= Self.maxEntries else { throw .badRequest }
        for conversation in conversations ?? [] {
            guard conversation.title.utf8.count <= Self.maxTitleBytes else { throw .badRequest }
            try conversation.retention.validate()
        }
    }
}

/// Idempotent: makes `session` an Tab conversation that continues the provider's
/// `providerSession`, with its transcript so far. `session` may be an unused
/// conversation, which takes it over. When another open conversation already
/// continues it, the reply is that conversation.
public struct AgentHistoryImport: Hashable, Codable, Sendable {
    /// The conversation that takes the provider's conversation over; an unused one is reused.
    public var session: SessionId
    /// The repository it belongs to.
    public var repository: RepositoryId
    /// The kind of agent that saved the conversation.
    public var provider: AgentChatProvider
    /// The provider's own session ID, as `AgentHistoryEntry.providerSession` gave it.
    public var providerSession: String
    /// The entry's `providerID`: the provider whose folder saved it, and that continues it.
    public var providerID: String?

    /// An import; `providerID` is nil for a kind's own folder.
    public init(session: SessionId, repository: RepositoryId, provider: AgentChatProvider, providerSession: String,
                providerID: String? = nil) {
        self.session = session
        self.repository = repository
        self.provider = provider
        self.providerSession = providerSession
        self.providerID = providerID
    }

    /// Throws `.badRequest` when the provider session isn't a plain identifier or the provider ID is invalid.
    public func validate() throws(ErrorCode) {
        try AgentHistoryEntry.validate(providerSession: providerSession)
        // It names a provider that exists, which may predate the ASCII rule for new IDs.
        if let providerID, !AgentProviderConfig.isSavedID(providerID) { throw .badRequest }
    }

    /// The wire keeps the names this field was first sent with.
    private enum CodingKeys: String, CodingKey {
        case session, repository = "project", provider, providerSession, providerID
    }
}
