import Foundation
import TabProtocol

/// A session the catalog keeps: live, starting, or ended with saved output.
struct SessionRecord: Codable, Equatable {
    var info: SessionInfo
    var status: SessionStatus
    /// Unix seconds; ended sessions are removed a week after.
    var endedAt: UInt64?
}

/// The outcome of a repository mutation, so a retry gets the same answer.
struct RepositoryReceipt: Codable, Equatable {
    var operation: OperationId
    var mutation: RepositoryMutation
    var error: ErrorReply?
    var revision: UInt64
}

/// A session creation, so a retry returns the same session.
struct CreationReceipt: Codable, Equatable {
    var operation: OperationId
    var info: SessionInfo
    var error: ErrorReply?
}

/// A close request, so a retry neither ends nor keeps a session by mistake.
struct CloseReceipt: Codable, Equatable {
    var operation: OperationId
    var session: SessionId
    var discard: Bool
}

/// Everything in `sessions/catalog.json`. Decoding tolerates missing keys.
struct CatalogState: Codable {
    static let receiptLimit = 256

    var version = 1
    var server: ServerId
    var home: RepositoryId
    var revision: UInt64 = 0
    var repositories: [RepositoryId: RepositoryDescriptor] = [:]
    var sessions: [SessionId: SessionRecord] = [:]
    /// Repositories being deleted: their sessions are discarded first.
    var deleting: Set<RepositoryId> = []
    /// Sessions whose saved output is being removed.
    var discarding: Set<SessionId> = []
    var cancelled: [OperationId] = []
    var receipts: [RepositoryReceipt] = []
    var creations: [CreationReceipt] = []
    var closes: [CloseReceipt] = []

    init(homeDirectory: String) {
        let home = RepositoryDescriptor.home(directory: ServerPath(homeDirectory))
        server = ServerId()
        self.home = home.id
        repositories = [home.id: home]
    }

    private enum CodingKeys: String, CodingKey {
        // Saved under the name from before folders were called repositories.
        case version, server, home, revision, sessions, deleting, discarding, cancelled, receipts, repositories = "projects"
        case creations, closes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        server = try c.decode(ServerId.self, forKey: .server)
        home = try c.decode(RepositoryId.self, forKey: .home)
        revision = try c.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
        let repositories = try c.decodeIfPresent([RepositoryDescriptor].self, forKey: .repositories) ?? []
        self.repositories = Dictionary(repositories.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sessions = try c.decodeIfPresent([SessionRecord].self, forKey: .sessions) ?? []
        self.sessions = Dictionary(sessions.map { ($0.info.id, $0) }, uniquingKeysWith: { first, _ in first })
        deleting = Set(try c.decodeIfPresent([RepositoryId].self, forKey: .deleting) ?? [])
        discarding = Set(try c.decodeIfPresent([SessionId].self, forKey: .discarding) ?? [])
        cancelled = try c.decodeIfPresent([OperationId].self, forKey: .cancelled) ?? []
        receipts = try c.decodeIfPresent([RepositoryReceipt].self, forKey: .receipts) ?? []
        creations = try c.decodeIfPresent([CreationReceipt].self, forKey: .creations) ?? []
        closes = try c.decodeIfPresent([CloseReceipt].self, forKey: .closes) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(server, forKey: .server)
        try c.encode(home, forKey: .home)
        try c.encode(revision, forKey: .revision)
        try c.encode(repositories.values.sorted { $0.id < $1.id }, forKey: .repositories)
        try c.encode(sessions.values.sorted { $0.info.id < $1.info.id }, forKey: .sessions)
        try c.encode(deleting.sorted(), forKey: .deleting)
        try c.encode(discarding.sorted(), forKey: .discarding)
        try c.encode(cancelled, forKey: .cancelled)
        try c.encode(receipts, forKey: .receipts)
        try c.encode(creations, forKey: .creations)
        try c.encode(closes, forKey: .closes)
    }

    /// Home exists exactly once, every repository is valid, worktrees have a
    /// valid parent, and every session belongs to a repository.
    func validate() throws {
        guard version == 1, repositories.count <= Limits.maxRepositories, repositories.values.filter(\.home).count == 1,
              repositories[home]?.home == true, !deleting.contains(home)
        else { throw ServiceError(.persistenceFailed, "The repository catalog is damaged") }
        for repository in repositories.values {
            do {
                try repository.validate()
                try validateParent(repository)
            } catch {
                throw ServiceError(.persistenceFailed, "The repository catalog has an invalid repository \(repository.id)")
            }
        }
        for record in sessions.values where repositories[record.info.repository] == nil {
            throw ServiceError(.persistenceFailed, "Session \(record.info.id) has no repository")
        }
    }

    func validateParent(_ repository: RepositoryDescriptor) throws {
        guard let parentId = repository.parentId else { return }
        guard let parent = repositories[parentId], !parent.home, parent.parentId == nil, parent.kind == nil else {
            throw ServiceError(.badRequest, "A worktree's parent must be a repository that is not Home or a worktree")
        }
    }

    mutating func remember<T>(_ item: T, in list: WritableKeyPath<CatalogState, [T]>) {
        self[keyPath: list].append(item)
        if self[keyPath: list].count > Self.receiptLimit {
            self[keyPath: list].removeFirst(self[keyPath: list].count - Self.receiptLimit)
        }
    }
}
