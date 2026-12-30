import Foundation
import TabProtocol

// Contracts between the server core (catalog, sessions, connections) and the
// services it dispatches to (Git, files, search, agent detection, mobile
// access). The core implements the first group; the services implement the
// second. Extend these; don't change existing signatures without updating
// every implementation.

// MARK: - Provided by the server core

/// Resolves repositories for services that run Git and file operations.
public protocol RepositoryLocator: AnyObject, Sendable {
    /// The repository's folder. Throws `ErrorCode.unknownRepository` for unknown ids.
    func repositoryPath(_ id: RepositoryId) throws -> String
    /// This server's Home repository.
    var homeRepository: RepositoryId { get }
}

/// Where services report events the connection layer forwards to clients.
public protocol ServiceEvents: AnyObject, Sendable {
    /// Broadcast an event to every connected client (for example
    /// `.gitChanged(repository:)` or `.filesChanged(repository:changes:)`).
    func broadcast(_ event: EventBody)
    /// Send an event only to the client that asked for a watch.
    func send(_ event: EventBody, to client: ClientId)
}

/// Lets the mobile listener hand accepted connections to the server core.
public protocol ConnectionAcceptor: AnyObject, Sendable {
    /// Serve a client over `stream`. `origin` restricts what phones may do.
    func accept(stream: ByteStream, origin: ConnectionOrigin)
}

public enum ConnectionOrigin: Sendable, Equatable {
    /// The local Unix socket or `tab stdio` over SSH: full access.
    case local
    /// A paired phone: no server management, no exec, no remote-access changes.
    case mobile(DeviceId)
}

/// The catalog operations Git worktree actions need. The core implements it
/// next to `RepositoryLocator`.
public protocol WorktreeCatalog: RepositoryLocator {
    /// The repository's descriptor. Throws `ErrorCode.unknownRepository` for unknown ids.
    func repository(_ id: RepositoryId) throws -> RepositoryDescriptor
    /// The worktree repositories whose `parentId` is `parent`.
    func children(of parent: RepositoryId) -> [RepositoryDescriptor]
    /// Adds a worktree repository (`kind == .worktree`, `parentId` set) made or
    /// registered by a worktree action, and announces the catalog change.
    func addWorktreeRepository(_ repository: RepositoryDescriptor) throws
    /// Ends `repository`'s sessions, and any other session whose folder is
    /// inside `directory`, before the worktree's files are removed.
    func endSessions(repository: RepositoryId, directory: String) throws
    /// Removes a worktree repository after its files were removed, and announces
    /// the catalog change.
    func removeWorktreeRepository(_ repository: RepositoryId) throws
}

// MARK: - Provided by the services

/// Lets the core refuse changes that would race a worktree action in progress.
public protocol WorktreeOperationGuard: AnyObject, Sendable {
    /// Throws while a worktree action involves any of `repositories`, so the
    /// catalog doesn't rename, delete or prune them meanwhile.
    func checkMutation(of repositories: [RepositoryId]) throws
    /// Throws when `directory` is inside a worktree being removed, so no new
    /// session starts there.
    func checkSession(directory: String) throws
}

/// Git operations for a repository, run with the `git` and `gh` executables.
public protocol GitServiceProtocol: AnyObject, Sendable {
    /// Handles one request. Throws `ErrorCode` for protocol errors or
    /// `ServiceError` with a message for Git failures.
    func handle(_ request: GitRequest, client: ClientId) async throws -> GitReply
    /// Stops watches held by a client that disconnected.
    func clientDisconnected(_ client: ClientId)
    /// Runs a repository's default-branch `open` commands from `settings.json`
    /// in the background after it is added, or its `close` commands after it
    /// is removed, broadcasting `branchCommandsFailed` when one fails.
    func runDefaultBranchCommands(_ repository: RepositoryDescriptor, closing: Bool)
    /// Fills a worktree of `repository` at `base` (nil for its current branch) in the background,
    /// for the next one made to claim. Does nothing when one waits already or it can't.
    /// `home` is what `~` stands for in the location worktrees go.
    func prepareWorktree(of repository: RepositoryId, base: String?, home: String)
    /// Removes, in the background, worktrees a server that has stopped prepared and never used.
    func removeAbandonedWorktrees(in repositories: [RepositoryDescriptor])
}

/// File operations and search for a repository.
public protocol FilesServiceProtocol: AnyObject, Sendable {
    /// Handles one request inside its repository; a request's `root` is refused.
    func handle(_ request: FilesRequest, client: ClientId) async throws -> FilesReply
    /// `allowCustomRoot` is the connection's say that the client may browse any folder:
    /// only the person's desktop app on this Mac, never an agent or a paired phone.
    func handle(_ request: FilesRequest, client: ClientId, allowCustomRoot: Bool) async throws -> FilesReply
    func clientDisconnected(_ client: ClientId)
}

/// What a session shows, for agent detection.
public struct DetectionInput: Sendable {
    /// The visible screen as text, rows joined by `\n`.
    public var screen: String
    /// The current OSC title.
    public var title: String
    /// The latest OSC 9;4 progress report, `"state;value"`, or empty.
    public var progress: String
    /// The foreground program's name, lowercased, or empty.
    public var program: String

    public init(screen: String, title: String, progress: String, program: String) {
        self.screen = screen
        self.title = title
        self.progress = progress
        self.program = program
    }
}

public struct DetectionResult: Sendable, Equatable {
    public var provider: AgentProvider
    public var state: AgentState
    /// The rule asked to keep the previous state (for example a transcript
    /// viewer is open).
    public var keepsPreviousState: Bool

    public init(provider: AgentProvider, state: AgentState, keepsPreviousState: Bool = false) {
        self.provider = provider
        self.state = state
        self.keepsPreviousState = keepsPreviousState
    }
}

/// Recognizes AI coding agents from a session's program and screen.
public protocol AgentDetectorProtocol: AnyObject, Sendable {
    /// `nil` when no supported agent is recognized.
    func detect(_ input: DetectionInput, previous: DetectionResult?) -> DetectionResult?
}

/// Mobile access: the TLS listener, pairing, and paired devices.
public protocol RemoteAccessProtocol: AnyObject, Sendable {
    func state() -> RemoteAccessState
    func write(_ settings: RemoteAccessSettings) throws
    func startPairing(hosts: [String]) throws -> PairingOffer
    func cancelPairing()
    /// Cancels the code only if it is still the one offered.
    func cancelPairing(code: Data)
    func pair(_ request: PairRequest) throws -> Paired
    func authenticate(_ credential: DeviceCredential) throws -> DeviceId
    func revoke(_ device: DeviceId) throws
    /// Saves where a paired phone receives push notifications; `nil` stops them.
    func registerPush(_ registration: PushRegistration?, for device: DeviceId) throws
    /// Every paired phone's push registration while mobile access is on.
    func pushRegistrations() -> [PushRegistration]
    /// Forgets a token APNs no longer accepts.
    func dropPush(token: Data)
    /// Starts the listener when enabled; `acceptor` serves each connection.
    func start(acceptor: ConnectionAcceptor)
    func stop()
}

/// A service failure with a message for the user.
public struct ServiceError: Error, Sendable, CustomStringConvertible {
    public var code: ErrorCode
    public var message: String

    public init(_ code: ErrorCode = .badRequest, _ message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { message }
}
