import Darwin
import Foundation
import Security
import TabCore
import TabProtocol

/// Whether the local server runs, without starting it.
public enum ServerStatus: Hashable, Sendable {
    case notRunning
    case running(HelloReply)
    /// A server runs but shares no protocol version with this build.
    case incompatible(server: [ProtocolVersion])
}

/// The server in this computer's profile folder, started from `tabd` beside
/// this program when nothing listens on its socket.
public struct LocalServer: Sendable {
    public let dirs: TabDirs
    /// The server program; `nil` finds `TAB_SERVER_BIN` or `tabd` beside this program.
    public var executable: URL?
    /// The app passes its own executable so the server keeps the app's
    /// privacy permissions; see `ServerHost`.
    public var hostApp: URL?
    /// How long a started server has to listen.
    public var startTimeout: TimeInterval = 10
    /// Whether this process may start the server; see `DesktopSession`.
    public var canLaunch: Bool = DesktopSession.canStartServer()

    public init(dirs: TabDirs, executable: URL? = nil) {
        self.dirs = dirs
        self.executable = executable
    }

    /// The server of the profile folder this build and `TAB_DIR` select.
    public static func profile() throws -> LocalServer {
        LocalServer(dirs: try TabDirs.profile())
    }

    public var socket: URL { dirs.serverSocket }

    /// Connects and shakes hands, first starting the server if `start`.
    public func connect(kind: ClientKind, start: Bool = true, clientId: ClientId? = nil,
                        timeout: TimeInterval = 5) async throws -> ServerClient {
        let stream = try await blocking { [self] in try start ? listeningStream() : runningStream() }
        return try await ServerClient.connect(stream: stream, kind: kind, clientId: clientId, timeout: timeout)
    }

    /// The server's state, without starting it.
    public func status(timeout: TimeInterval = 5) async -> ServerStatus {
        do {
            let client = try await connect(kind: .cli, start: false, timeout: timeout)
            defer { client.close() }
            return .running(client.hello)
        } catch ClientError.versionUnsupported(let versions) {
            return .incompatible(server: versions)
        } catch {
            return .notRunning
        }
    }

    /// A connected socket to a running server; `notRunning` when none listens.
    public func runningStream() throws -> FileDescriptorStream {
        do {
            return try FileDescriptorStream.connect(unixSocket: socket.path)
        } catch let error as TransportError where Self.unavailable(error) {
            throw LocalServerError.notRunning
        } catch {
            throw ClientError(error)
        }
    }

    /// A connected socket, starting the server when nothing listens, such as
    /// when its socket is missing or left behind by a crash. Blocks until it
    /// listens or `startTimeout` passes. One process starts it at a time.
    /// Outside the desktop session, such as over ssh, it only waits for the
    /// app to start it, since a server started there can't use the keychain.
    public func listeningStream() throws -> FileDescriptorStream {
        guard canLaunch else { return try awaitedStream() }
        let lock = try StartupLock(dirs.root.appendingPathComponent("server.startup-lock"), wait: startTimeout)
        defer { lock.release() }
        if let stream = try connectIfListening() { return stream }
        try launch()
        let deadline = Date().addingTimeInterval(startTimeout)
        while Date() < deadline {
            if let stream = try connectIfListening() { return stream }
            usleep(25_000)
        }
        throw LocalServerError.didNotStart(log: dirs.serverLog.path)
    }

    /// A running server's socket, waiting up to `startTimeout` for one, such as
    /// while the app restarts it after an update.
    private func awaitedStream() throws -> FileDescriptorStream {
        let deadline = Date().addingTimeInterval(startTimeout)
        repeat {
            if let stream = try connectIfListening() { return stream }
            usleep(100_000)
        } while Date() < deadline
        throw LocalServerError.needsDesktop
    }

    private func connectIfListening() throws -> FileDescriptorStream? {
        do {
            return try FileDescriptorStream.connect(unixSocket: socket.path)
        } catch let error as TransportError where Self.unavailable(error) {
            return nil
        } catch {
            throw ClientError(error)
        }
    }

    /// Starts the server detached, with its output appended to `server.log`.
    public func launch() throws {
        guard canLaunch else { throw LocalServerError.needsDesktop }
        let server = try executable ?? Executable.serverURL()
        guard Executable.isExecutableFile(server) else { throw ExecutableError.notFound(server.path) }
        var environment = ProcessInfo.processInfo.environment
        environment["TAB_DIR"] = dirs.root.path
        let arguments = Self.serverArguments(dirs)
        if let app = hostApp ?? ServerHost.app(for: server) {
            try DetachedProcess.spawn(app, arguments: [ServerHost.flag] + arguments, environment: environment,
                                      log: dirs.serverLog, disclaim: true)
        } else {
            try DetachedProcess.spawn(server, arguments: arguments, environment: environment, log: dirs.serverLog)
        }
    }

    /// The server's command line for a profile folder.
    public static func serverArguments(_ dirs: TabDirs) -> [String] {
        ["--socket", dirs.serverSocket.path, "--settings", dirs.serverSettings.path, "--log", dirs.serverLog.path]
    }

    /// Nothing listens: the socket is missing, or a crashed server left it.
    static func unavailable(_ error: TransportError) -> Bool {
        if case .system(_, let code) = error { return code == ECONNREFUSED || code == ENOENT }
        return false
    }
}

public enum LocalServerError: Error, Hashable, Sendable, CustomStringConvertible {
    case notRunning
    case didNotStart(log: String)
    case busy
    /// Nothing listens, and this process is outside the desktop session.
    case needsDesktop

    public var description: String {
        switch self {
        case .notRunning: "the server isn't running"
        case .didNotStart(let log): "the server didn't start; see \(log)"
        case .busy: "another program is starting the server"
        case .needsDesktop:
            "the server isn't running, and it only starts from this Mac's desktop, where it can use the keychain "
                + "that agents sign in with; open Tab on this Mac"
        }
    }
}

extension LocalServerError: LocalizedError {
    public var errorDescription: String? { description }
}

/// Where the server may start: only a process in the desktop (Aqua) session, the
/// one the user logged in to at the screen. A server started from an ssh login
/// or a daemon inherits a session without the login keychain, so every agent CLI
/// that keeps its sign-in there, such as Claude Code, looks signed out, and so do
/// the terminals it runs.
public enum DesktopSession {
    /// Set to 1 to start the server from any session, such as on a headless Mac.
    public static let anySessionVariable = "TAB_SERVER_ANY_SESSION"

    public static func canStartServer(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment[anySessionVariable] == "1" || hasGraphicAccess()
    }

    /// Whether this process's security session reaches the window server, which
    /// a login at the screen has and an ssh login doesn't.
    public static func hasGraphicAccess() -> Bool {
        var session = SecuritySessionId()
        var attributes = SessionAttributeBits()
        guard SessionGetInfo(callerSecuritySession, &session, &attributes) == errSecSuccess else { return true }
        return attributes.contains(.sessionHasGraphicAccess)
    }
}

/// An exclusive `flock` on a file, so only one process starts the server.
struct StartupLock {
    private let descriptor: Int32

    init(_ url: URL, wait: TimeInterval) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try TabDirs.ownFolder(folder)
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw ClientError.transport("open \(url.path): \(String(cString: strerror(errno)))") }
        let deadline = Date().addingTimeInterval(wait)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline else {
                close(descriptor)
                throw LocalServerError.busy
            }
            usleep(25_000)
        }
        self.descriptor = descriptor
    }

    func release() {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

/// Runs blocking work, such as connecting or waiting for a process, off the
/// cooperative thread pool.
func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(with: Result { try work() })
        }
    }
}
