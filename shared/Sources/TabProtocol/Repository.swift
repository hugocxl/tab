import Foundation

public enum RepositoryKind: OpenEnum {
    /// A Git worktree of its parent repository.
    case worktree
    /// A project: a managed folder of shared instructions, memory and files,
    /// with a coordinator agent that delegates work to threads.
    case project
    case unknown(String)

    public static let knownCases: [RepositoryKind] = [.worktree, .project]

    public var rawValue: String {
        switch self {
        case .worktree: "worktree"
        case .project: "project"
        case .unknown(let value): value
        }
    }
}

/// A repository as the server keeps it.
public struct RepositoryDescriptor: Hashable, Codable, Sendable {
    public var id: RepositoryId
    /// The server's Home: always first, can't be deleted.
    public var home: Bool
    public var directory: ServerPath
    public var name: String
    public var kind: RepositoryKind?
    /// The repository a worktree belongs to.
    public var parentId: RepositoryId?
    /// Whether the `open` and `close` commands in the repository's own
    /// `.config/tab/settings.json` run. Off until the person turns it on: a cloned
    /// repository's file is someone else's code, which must not run on adding it.
    /// A worktree follows its parent's. The server ignores it on `.create`.
    public var runsSettingsCommands: Bool?

    public init(id: RepositoryId = RepositoryId(), home: Bool = false, directory: ServerPath, name: String,
                kind: RepositoryKind? = nil, parentId: RepositoryId? = nil, runsSettingsCommands: Bool? = nil) {
        self.id = id
        self.home = home
        self.directory = directory
        self.name = name
        self.kind = kind
        self.parentId = parentId
        self.runsSettingsCommands = runsSettingsCommands
    }

    /// Whether this is a project; see `RepositoryKind.project`.
    public var isProject: Bool { kind == .project }

    /// A new repository, named after its folder.
    public static func new(directory: ServerPath) -> RepositoryDescriptor {
        RepositoryDescriptor(directory: directory, name: directory.lastComponent)
    }

    /// A server's Home, in the user's home folder.
    public static func home(directory: ServerPath) -> RepositoryDescriptor {
        RepositoryDescriptor(home: true, directory: directory, name: "Home")
    }
}

/// A change to the catalog.
public enum RepositoryMutation: Hashable, Codable, Sendable {
    case create(RepositoryDescriptor)
    case rename(repository: RepositoryId, name: String)
    case delete(RepositoryId)
    /// Removes a worktree repository whose folder was deleted outside Tab.
    case pruneWorktree(RepositoryId)
    /// Turns the repository's own settings commands on or off; see
    /// `RepositoryDescriptor.runsSettingsCommands`.
    case setRunsSettingsCommands(repository: RepositoryId, enabled: Bool)

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(decoder)
        switch c.type {
        case "create": self = .create(try c("repository"))
        case "rename": self = .rename(repository: try c("repository"), name: try c("name"))
        case "delete": self = .delete(try c("repository"))
        case "pruneWorktree": self = .pruneWorktree(try c("repository"))
        case "setRunsSettingsCommands":
            self = .setRunsSettingsCommands(repository: try c("repository"), enabled: try c("enabled"))
        default: throw unknownCase(c.type, decoder)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .create(let repository):
            var c = try TaggedEncoding(encoder, "create")
            try c(repository, "repository")
        case .rename(let repository, let name):
            var c = try TaggedEncoding(encoder, "rename")
            try c(repository, "repository")
            try c(name, "name")
        case .delete(let repository):
            var c = try TaggedEncoding(encoder, "delete")
            try c(repository, "repository")
        case .pruneWorktree(let repository):
            var c = try TaggedEncoding(encoder, "pruneWorktree")
            try c(repository, "repository")
        case .setRunsSettingsCommands(let repository, let enabled):
            var c = try TaggedEncoding(encoder, "setRunsSettingsCommands")
            try c(repository, "repository")
            try c(enabled, "enabled")
        }
    }
}

/// A catalog change with the operation id that makes retrying it safe.
public struct RepositoryIntent: Hashable, Codable, Sendable {
    public var operation: OperationId
    public var mutation: RepositoryMutation

    public init(operation: OperationId = OperationId(), mutation: RepositoryMutation) {
        self.operation = operation
        self.mutation = mutation
    }
}

/// One page of the server's repositories, ordered by id.
public struct CatalogPage: Hashable, Codable, Sendable {
    public var server: ServerId
    public var home: RepositoryId
    public var revision: UInt64
    public var repositories: [RepositoryDescriptor]
    /// Pass as `after` to read the next page.
    public var next: RepositoryId?

    public init(server: ServerId, home: RepositoryId, revision: UInt64, repositories: [RepositoryDescriptor],
                next: RepositoryId? = nil) {
        self.server = server
        self.home = home
        self.revision = revision
        self.repositories = repositories
        self.next = next
    }
}

public struct RepositorySession: Hashable, Codable, Sendable {
    public var info: SessionInfo
    public var status: SessionStatus
    public var owner: SessionClient?
    /// Some client is attached now.
    public var attached: Bool

    public init(info: SessionInfo, status: SessionStatus, owner: SessionClient? = nil, attached: Bool = false) {
        self.info = info
        self.status = status
        self.owner = owner
        self.attached = attached
    }
}

/// One page of a repository's sessions, ordered by id.
public struct RepositorySessions: Hashable, Codable, Sendable {
    public var revision: UInt64
    public var sessions: [RepositorySession]
    public var next: SessionId?

    public init(revision: UInt64, sessions: [RepositorySession], next: SessionId? = nil) {
        self.revision = revision
        self.sessions = sessions
        self.next = next
    }
}

func unknownCase(_ type: String, _ decoder: Decoder) -> DecodingError {
    DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown type \(type)"))
}
