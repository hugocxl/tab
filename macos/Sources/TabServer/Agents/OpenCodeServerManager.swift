import Darwin
import Foundation
import TabProtocol
import os

/// A started `opencode serve`, or a fake one in tests.
struct OpenCodeSpawnedServer: Sendable {
    var endpoint: OpenCodeEndpoint
    var info: OpenCodeServerInfo
    var isRunning: @Sendable () -> Bool
    var stop: @Sendable () -> Void
    /// Called once when the server exits by itself; the manager sets it to forget the server.
    var onExit: @Sendable (@escaping @Sendable () -> Void) -> Void
}

/// Why a shared server couldn't start.
struct OpenCodeServeError: LocalizedError, Equatable {
    enum Kind: Equatable {
        /// This CLI has no `serve`, or it exits before listening: the conversation runs over ACP.
        case unavailable
        /// Another OpenCode holds its database (`SQLITE_BUSY`).
        case databaseLocked
        /// It started but never said it listens, or never answered.
        case timedOut
        /// The configured external server refused or isn't OpenCode.
        case external
    }
    var kind: Kind
    var message: String
    init(_ kind: Kind, _ message: String) { self.kind = kind; self.message = message }
    var errorDescription: String? { message }

    static func startupExit(stderr: String) -> OpenCodeServeError {
        if stderr.range(of: #"SQLITE_BUSY|database is locked"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return OpenCodeServeError(.databaseLocked,
                "OpenCode couldn't open its database because another OpenCode process holds it. Close that process and try again.")
        }
        let tail = stderr.trimmingCharacters(in: .whitespacesAndNewlines).suffix(600)
        return OpenCodeServeError(.unavailable, tail.isEmpty ? "OpenCode's server exited before it started."
            : "OpenCode's server exited before it started: \(tail)")
    }
}

/// A server a conversation borrowed: the shared one, until released, or an external one.
final class OpenCodeServerLease: @unchecked Sendable {
    let endpoint: OpenCodeEndpoint
    let info: OpenCodeServerInfo
    let external: Bool
    let client: OpenCodeHTTPClient
    private let released = OSAllocatedUnfairLock(initialState: false)
    private let onRelease: @Sendable () -> Void
    private let running: @Sendable () -> Bool

    init(endpoint: OpenCodeEndpoint, info: OpenCodeServerInfo, external: Bool,
         running: @escaping @Sendable () -> Bool = { true }, onRelease: @escaping @Sendable () -> Void) {
        self.endpoint = endpoint
        self.info = info
        self.external = external
        self.running = running
        self.onRelease = onRelease
        client = OpenCodeHTTPClient(endpoint: endpoint, generation: info.generation)
    }

    var isRunning: Bool { running() }

    /// Returns the server; the last borrower's release starts its idle countdown. Idempotent.
    func release() {
        let first = released.withLock { done -> Bool in
            defer { done = true }
            return !done
        }
        if first { onRelease() }
    }

    deinit { release() }
}

/// One shared `opencode serve` per CLI and config folder, lent to every OpenCode
/// conversation that uses them. It starts on the first borrow and stops 30 seconds after
/// the last borrower returns it, so a conversation reopened soon after finds it warm. As
/// the provider source's `OpenCodeServerOwner` does. A configured external server
/// (`OPENCODE_SERVER_URL`) is used as is and never started or stopped.
actor OpenCodeServerManager {
    static let shared = OpenCodeServerManager()
    /// How long the server outlives its last borrower.
    static let idleTTL: TimeInterval = 30

    struct Key: Hashable, Sendable {
        var executable: String
        var configDirectory: String?
    }

    typealias Spawner = @Sendable (_ key: Key, _ generation: OpenCodeGeneration, _ arguments: [String],
                                   _ environment: [String: String], _ ledger: AgentProcessLedger?) async throws -> OpenCodeSpawnedServer
    typealias VersionProbe = @Sendable (_ executable: String, _ environment: [String: String]) async -> OpenCodeServerInfo?

    private struct Slot {
        var server: OpenCodeSpawnedServer?
        var starting: Task<OpenCodeSpawnedServer, Error>?
        var borrowers = 0
        var idle: Task<Void, Never>?
        var serial = 0
    }

    private var slots: [Key: Slot] = [:]
    private var versions: [String: OpenCodeServerInfo] = [:]
    private let idleTTL: TimeInterval
    private let spawner: Spawner
    private let versionProbe: VersionProbe
    /// Spawns and stops, for tests.
    private(set) var started = 0
    private(set) var stopped = 0

    init(idleTTL: TimeInterval = OpenCodeServerManager.idleTTL,
         spawner: @escaping Spawner = OpenCodeServerProcess.start,
         versionProbe: @escaping VersionProbe = OpenCodeServerManager.probeCLI) {
        self.idleTTL = idleTTL
        self.spawner = spawner
        self.versionProbe = versionProbe
    }

    /// The external server a provider names, from its variables or the environment it runs with.
    static func externalEndpoint(_ environment: [String: String]) -> OpenCodeEndpoint? {
        OpenCodeEndpoint.parse(environment["OPENCODE_SERVER_URL"],
                               password: environment["OPENCODE_SERVER_PASSWORD"] ?? environment["OPENCODE_PASSWORD"])
    }

    /// `opencode --version`, off the caller's thread.
    static let probeCLI: VersionProbe = { executable, environment in
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let output = AgentProviderInstallation.run(executable, ["--version"], environment: environment, timeout: 10)
                continuation.resume(returning: output.flatMap(OpenCodeVersionProbe.classifyCLI))
            }
        }
    }

    /// Which generation the CLI is. Only 2.x is cached, by path: 1.x can be updated in place
    /// to 2.x while Tab runs, and 2.x converts OpenCode's database, so it never goes back.
    func generation(executable: String, environment: [String: String]) async -> OpenCodeServerInfo? {
        if let known = versions[executable] { return known }
        guard let info = await versionProbe(executable, environment) else { return nil }
        if info.generation == .v2 { versions[executable] = info }
        return info
    }

    func forgetVersion(_ executable: String) { versions[executable] = nil }

    /// Where servers are noted when their borrower names no ledger, so a crash ends them on the next start.
    private var defaultLedger: AgentProcessLedger?
    func setDefaultLedger(_ ledger: AgentProcessLedger?) { defaultLedger = ledger }

    /// A server for a conversation of `config`: the configured external one, else the shared
    /// one of its CLI and config folder, started if it isn't running.
    func lease(executable: String, configDirectory: String?, arguments: [String], environment: [String: String],
               ledger: AgentProcessLedger?) async throws -> OpenCodeServerLease {
        if let endpoint = Self.externalEndpoint(environment) {
            let info: OpenCodeServerInfo
            do {
                info = try await OpenCodeVersionProbe.probe(endpoint)
            } catch {
                throw OpenCodeServeError(.external, (error as? LocalizedError)?.errorDescription ?? "Could not reach the OpenCode server.")
            }
            return OpenCodeServerLease(endpoint: endpoint, info: info, external: true, onRelease: {})
        }
        guard let info = await generation(executable: executable, environment: environment) else {
            throw OpenCodeServeError(.unavailable, "Tab couldn't read this OpenCode's version.")
        }
        let key = Key(executable: executable, configDirectory: configDirectory)
        let server: OpenCodeSpawnedServer
        do {
            server = try await acquire(key, generation: info.generation, arguments: arguments,
                                       environment: environment, ledger: ledger ?? defaultLedger)
        } catch {
            // The CLI may have changed under its path; the next start reads its version again.
            forgetVersion(executable)
            throw error
        }
        return OpenCodeServerLease(endpoint: server.endpoint, info: server.info, external: false,
                                   running: server.isRunning) { [weak self] in
            guard let self else { return }
            Task { await self.release(key) }
        }
    }

    /// The running shared server of a key, if any, without borrowing it.
    func running(_ key: Key) -> OpenCodeSpawnedServer? {
        guard let server = slots[key]?.server, server.isRunning() else { return nil }
        return server
    }

    /// How many conversations borrow a key's server now; for tests.
    func borrowers(_ key: Key) -> Int { slots[key]?.borrowers ?? 0 }

    func acquire(_ key: Key, generation: OpenCodeGeneration, arguments: [String], environment: [String: String],
                 ledger: AgentProcessLedger?) async throws -> OpenCodeSpawnedServer {
        var slot = slots[key] ?? Slot()
        slot.idle?.cancel()
        slot.idle = nil
        if let server = slot.server {
            if server.isRunning(), server.info.generation == generation {
                slot.borrowers += 1
                slots[key] = slot
                return server
            }
            server.stop()
            stopped += 1
            slot.server = nil
        }
        slot.borrowers += 1
        let task: Task<OpenCodeSpawnedServer, Error>
        if let starting = slot.starting {
            task = starting
        } else {
            let spawner = spawner
            task = Task { try await spawner(key, generation, arguments, environment, ledger) }
            slot.starting = task
            slot.serial += 1
            started += 1
        }
        let serial = slot.serial
        slots[key] = slot
        do {
            let server = try await task.value
            guard var current = slots[key], current.serial == serial else { return server }
            if current.server == nil {
                current.server = server
                current.starting = nil
                slots[key] = current
                server.onExit { [weak self] in
                    guard let self else { return }
                    Task { await self.exited(key, serial: serial) }
                }
            }
            return server
        } catch {
            if var current = slots[key], current.serial == serial {
                current.borrowers = max(0, current.borrowers - 1)
                current.starting = nil
                slots[key] = current.borrowers == 0 && current.server == nil ? nil : current
            }
            throw error
        }
    }

    func release(_ key: Key) {
        guard var slot = slots[key] else { return }
        slot.borrowers = max(0, slot.borrowers - 1)
        guard slot.borrowers == 0 else { slots[key] = slot; return }
        slot.idle?.cancel()
        let ttl = idleTTL
        let serial = slot.serial
        slot.idle = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(ttl * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.closeIdle(key, serial: serial)
        }
        slots[key] = slot
    }

    private func closeIdle(_ key: Key, serial: Int) {
        guard let slot = slots[key], slot.serial == serial, slot.borrowers == 0 else { return }
        slots[key] = nil
        if let server = slot.server {
            server.stop()
            stopped += 1
        }
    }

    private func exited(_ key: Key, serial: Int) {
        guard var slot = slots[key], slot.serial == serial, slot.server != nil else { return }
        slot.server = nil
        slot.idle?.cancel()
        slot.idle = nil
        slots[key] = slot.borrowers == 0 ? nil : slot
    }

    /// Stops every shared server now, as the host quits.
    func stopAll() {
        for (_, slot) in slots {
            slot.idle?.cancel()
            slot.starting?.cancel()
            if let server = slot.server { server.stop(); stopped += 1 }
        }
        slots = [:]
    }
}

/// Starts `opencode serve` on a free loopback port with a password of its own, and waits
/// until it answers as OpenCode.
enum OpenCodeServerProcess {
    /// How long a cold server may take to answer.
    static let startupTimeout: TimeInterval = 30

    static let start: OpenCodeServerManager.Spawner = { key, generation, arguments, environment, ledger in
        let password = randomPassword()
        var environment = environment
        // 2.x reads `OPENCODE_PASSWORD` over `OPENCODE_SERVER_PASSWORD`; drop the inherited one.
        environment["OPENCODE_SERVER_PASSWORD"] = nil
        environment["OPENCODE_PASSWORD"] = nil
        environment["OPENCODE_SERVER_URL"] = nil
        environment[generation.passwordVariable] = password
        // A conversation's marker would tie the shared server to whichever opened it first.
        environment["TAB_AGENT_ID"] = nil
        let port = try freePort()
        // Shared, so registered as no conversation's: what it runs is never taken for the user.
        let launch = AgentProcess.Launch(executable: URL(fileURLWithPath: key.executable),
                                         arguments: ["serve", "--hostname=127.0.0.1", "--port=\(port)"] + arguments,
                                         environment: environment, sharedAgentServer: true)
        let state = StartupState()
        let process: AgentProcess
        do {
            process = try AgentProcess(launch: launch, directory: NSHomeDirectory(), ledger: ledger, onLine: { line in
                let text = String(decoding: line, as: UTF8.self)
                if let url = listeningURL(text) { state.listening(url) }
            }, onExit: { status, stderr in
                state.exited(status: status, stderr: stderr)
            })
        } catch {
            throw OpenCodeServeError(.unavailable, "OpenCode's server couldn't start: \(error.localizedDescription)")
        }
        let fallback = URL(string: "http://127.0.0.1:\(port)")!
        let deadline = Date().addingTimeInterval(startupTimeout)
        while Date() < deadline {
            if let exit = state.exit {
                throw OpenCodeServeError.startupExit(stderr: exit.stderr)
            }
            let endpoint = OpenCodeEndpoint(baseURL: state.url ?? fallback, password: password)
            if let info = try? await OpenCodeVersionProbe.probe(endpoint, timeout: 2) {
                return OpenCodeSpawnedServer(endpoint: endpoint, info: info,
                                             isRunning: { state.exit == nil && process.isRunning },
                                             stop: { process.stopAndWait(timeout: 2) },
                                             onExit: { handler in state.onExit(handler) })
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        process.stopAndWait(timeout: 2)
        throw OpenCodeServeError(.timedOut, "OpenCode's server didn't answer within \(Int(startupTimeout)) seconds.")
    }

    /// The URL in OpenCode's `opencode server listening on http://127.0.0.1:4096` line.
    static func listeningURL(_ line: String) -> URL? {
        guard let range = line.range(of: #"listening on\s+(https?://\S+)"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let match = line[range]
        guard let start = match.range(of: "http") else { return nil }
        return URL(string: String(match[start.lowerBound...]))
    }

    /// 32 random bytes, base64url.
    static func randomPassword() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        arc4random_buf(&bytes, bytes.count)
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// A loopback port nothing listens on now.
    static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw OpenCodeServeError(.unavailable, "Tab couldn't find a free port for OpenCode's server.") }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw OpenCodeServeError(.unavailable, "Tab couldn't find a free port for OpenCode's server.") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard named == 0 else { throw OpenCodeServeError(.unavailable, "Tab couldn't find a free port for OpenCode's server.") }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    /// What the starting server said, read from its readers' queue.
    private final class StartupState: @unchecked Sendable {
        private let lock = NSLock()
        private var listened: URL?
        private var exited: (status: Int32, stderr: String)?
        private var handlers: [@Sendable () -> Void] = []

        var url: URL? { lock.withLock { listened } }
        var exit: (status: Int32, stderr: String)? { lock.withLock { exited } }

        func listening(_ url: URL) { lock.withLock { if listened == nil { listened = url } } }

        func exited(status: Int32, stderr: String) {
            let waiting: [@Sendable () -> Void] = lock.withLock {
                exited = (status, stderr)
                defer { handlers = [] }
                return handlers
            }
            for handler in waiting { handler() }
        }

        func onExit(_ handler: @escaping @Sendable () -> Void) {
            let now: Bool = lock.withLock {
                if exited != nil { return true }
                handlers.append(handler)
                return false
            }
            if now { handler() }
        }
    }
}
