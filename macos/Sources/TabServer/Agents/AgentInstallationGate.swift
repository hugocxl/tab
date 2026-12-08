import CryptoKit
import Darwin
import Foundation

/// Keeps a provider CLI's update and its runs apart: an update first stops new runs of the
/// installation from starting, then waits for those running to finish, and only then
/// changes it; runs start again once it is done. Runs are counted by the installation's
/// keys (its executable's path and real path), so provider instances that share one CLI,
/// such as two Claude Code accounts, drain together.
///
/// It covers this server only; `AgentUpdateLock` keeps another server on this Mac, such
/// as another worktree's, from updating the same installation at once.
final class AgentInstallationGate: @unchecked Sendable {
    static let shared = AgentInstallationGate()

    /// How long a new run waits for an update before it gives up.
    static let runWait: TimeInterval = 10

    private let condition = NSCondition()
    private var runs: [String: Int] = [:]
    private var updating: [String: Int] = [:]

    /// The keys of a CLI at `executable`: its path and real path.
    static func keys(_ executable: URL) -> Set<String> {
        [executable.standardizedFileURL.path, executable.resolvingSymlinksInPath().standardizedFileURL.path]
    }

    /// A run that holds its installation until `end()`.
    final class Run: @unchecked Sendable {
        private weak var gate: AgentInstallationGate?
        private let keys: Set<String>
        private let lock = NSLock()
        private var ended = false

        fileprivate init(gate: AgentInstallationGate, keys: Set<String>) {
            self.gate = gate
            self.keys = keys
        }

        func end() {
            let first = lock.withLock { () -> Bool in
                defer { ended = true }
                return !ended
            }
            if first { gate?.finish(keys) }
        }

        deinit { end() }
    }

    struct Updating: LocalizedError {
        var errorDescription: String? {
            "The agent's command line tool is being updated. Send your message again when the update finishes."
        }
    }

    /// Starts a run of the CLI with `keys`, waiting up to `wait` for an update of it to finish.
    func beginRun(_ keys: Set<String>, wait: TimeInterval = runWait) throws -> Run {
        let deadline = Date().addingTimeInterval(wait)
        condition.lock()
        defer { condition.unlock() }
        while keys.contains(where: { updating[$0, default: 0] > 0 }) {
            guard condition.wait(until: deadline) else { throw Updating() }
        }
        for key in keys { runs[key, default: 0] += 1 }
        return Run(gate: self, keys: keys)
    }

    private func finish(_ keys: Set<String>) {
        condition.lock()
        for key in keys {
            runs[key, default: 0] -= 1
            if runs[key, default: 0] <= 0 { runs[key] = nil }
        }
        condition.broadcast()
        condition.unlock()
    }

    /// How many runs hold any of `keys`.
    func activeRuns(_ keys: Set<String>) -> Int {
        condition.withLock { keys.map { runs[$0, default: 0] }.max() ?? 0 }
    }

    /// Whether an update of any of `keys` is running or waiting.
    func isUpdating(_ keys: Set<String>) -> Bool {
        condition.withLock { keys.contains { updating[$0, default: 0] > 0 } }
    }

    /// Runs `work` once the runs of `keys` have finished, or `drainTimeout` has passed, with
    /// new runs held back until it returns. `waiting` hears how many runs it waits for.
    func update<T: Sendable>(_ keys: Set<String>, drainTimeout: TimeInterval,
                             waiting: (@Sendable (Int) -> Void)? = nil,
                             _ work: @Sendable () async throws -> T) async throws -> T {
        condition.withLock { for key in keys { updating[key, default: 0] += 1 } }
        defer {
            condition.withLock {
                for key in keys {
                    updating[key, default: 0] -= 1
                    if updating[key, default: 0] <= 0 { updating[key] = nil }
                }
                condition.broadcast()
            }
        }
        let deadline = Date().addingTimeInterval(drainTimeout)
        var reported = -1
        while true {
            let active = activeRuns(keys)
            if active == 0 || Date() >= deadline { break }
            if active != reported { reported = active; waiting?(active) }
            try await Task.sleep(for: .milliseconds(100))
        }
        return try await work()
    }
}

/// An exclusive `flock` on `/tmp/tab-provider-updates/<hash>.lock`, one per installation, so
/// servers of several worktrees or profiles never update the same npm prefix, Homebrew or
/// native install at once. The kernel drops it when its holder exits, crashed or not.
final class AgentUpdateLock: @unchecked Sendable {
    static let defaultDirectory = URL(fileURLWithPath: "/tmp/tab-provider-updates", isDirectory: true)

    private var descriptor: Int32
    let url: URL

    private init(descriptor: Int32, url: URL) {
        self.descriptor = descriptor
        self.url = url
    }

    struct Busy: LocalizedError {
        var errorDescription: String? { "Another Tab is updating the same installation. Try again when it finishes." }
    }

    /// The lock file of `key`.
    static func url(_ key: String, directory: URL = defaultDirectory) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(String(digest.prefix(32)) + ".lock")
    }

    /// Takes the lock of `key`, waiting up to `timeout` for another holder; blocks.
    static func acquire(_ key: String, directory: URL = defaultDirectory, timeout: TimeInterval) throws -> AgentUpdateLock {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o777])
        let file = url(key, directory: directory)
        let descriptor = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o666)
        guard descriptor >= 0 else {
            throw AgentRuntimeError("Couldn't open the update lock: \(String(cString: strerror(errno)))")
        }
        let deadline = Date().addingTimeInterval(timeout)
        var pause: useconds_t = 20_000
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline else {
                close(descriptor)
                throw Busy()
            }
            usleep(pause)
            pause = min(pause * 2, 500_000)
        }
        return AgentUpdateLock(descriptor: descriptor, url: file)
    }

    /// Whether some process holds the lock of `key`.
    static func isHeld(_ key: String, directory: URL = defaultDirectory) -> Bool {
        let descriptor = open(url(key, directory: directory).path, O_RDWR | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return true }
        flock(descriptor, LOCK_UN)
        return false
    }

    func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit { release() }
}
