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

/// An exclusive `flock` on `<per-user temporary folder>/tab-provider-updates/<hash>.lock`,
/// one per installation, so servers of several worktrees or profiles never update the same
/// npm prefix, Homebrew or native install at once. The kernel drops it when its holder
/// exits, crashed or not.
///
/// The folder is the user's own (`_CS_DARWIN_USER_TEMP_DIR`, mode 0700), not a shared one
/// in `/tmp`, so another account can't plant lock files or links that block or redirect an
/// update; the folder and every lock file are still checked to be this user's, since their
/// names are predictable.
final class AgentUpdateLock: @unchecked Sendable {
    static let defaultDirectory: URL = {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        let base = length > 0 && length <= buffer.count
            ? URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
            : FileManager.default.temporaryDirectory
        return base.appendingPathComponent("tab-provider-updates", isDirectory: true)
    }()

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
        try prepare(directory)
        let file = url(key, directory: directory)
        let descriptor = try openOwned(file, flags: O_CREAT)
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

    /// Makes `directory` if needed, and refuses one that isn't a private folder of this user.
    static func prepare(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST {
            throw AgentRuntimeError("Couldn't make the update lock folder: \(String(cString: strerror(errno)))")
        }
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
            throw AgentRuntimeError("The update lock folder \(directory.path) doesn't belong to you")
        }
        if info.st_mode & 0o077 != 0, chmod(directory.path, 0o700) != 0 {
            throw AgentRuntimeError("Couldn't make the update lock folder private: \(String(cString: strerror(errno)))")
        }
    }

    /// Opens the lock file at `file` without following a link, and only if this user owns it.
    private static func openOwned(_ file: URL, flags: Int32) throws -> Int32 {
        let descriptor = open(file.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC | flags, 0o600)
        guard descriptor >= 0 else {
            throw AgentRuntimeError("Couldn't open the update lock: \(String(cString: strerror(errno)))")
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
            close(descriptor)
            throw AgentRuntimeError("The update lock \(file.path) doesn't belong to you")
        }
        return descriptor
    }

    /// Whether some process holds the lock of `key`.
    static func isHeld(_ key: String, directory: URL = defaultDirectory) -> Bool {
        guard let descriptor = try? openOwned(url(key, directory: directory), flags: 0) else { return false }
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
