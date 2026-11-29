import Darwin
import Foundation
import TabProtocol

/// NDJSON transport over a process group. Event-driven `DispatchSourceRead` drains both pipes
/// without per-process OS threads; stdout EOF precedes exit delivery.
internal final class AgentProcess: @unchecked Sendable {
    // Eight 10 MiB tool images expand to about 107 MiB of base64, plus metadata.
    static let maxLineBytes = 128 * 1024 * 1024
    struct Launch: Sendable {
        var executable: URL
        var arguments: [String]
        var environment: [String: String]
    }

    private let ioQueue = DispatchQueue(label: "tab.agent-process.io", qos: .userInitiated)
    private var stdinFD: Int32
    private var stdoutSource: DispatchSourceRead?
    private var stderrSource: DispatchSourceRead?
    private var exitSource: DispatchSourceProcess?
    private var stopped = false
    private let exitState: ProcessExitState
    private let lock = NSLock()

    static func environment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = path(inherited: environment["PATH"] ?? "", home: NSHomeDirectory())
        return environment
    }

    /// macOS's own tool directories, which hold stale tools such as Python 3.9.
    static let systemPaths: Set<String> = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]

    /// Builds the agent PATH. System directories go last so Homebrew and version-manager tools
    /// win over macOS's own (`python3` must not resolve to `/usr/bin/python3` in git hooks).
    static func path(inherited: String, home: String) -> String {
        let entries = inherited.split(separator: ":").map(String.init)
        var paths = entries.filter { !systemPaths.contains($0) }
        paths += ["\(home)/.local/bin", "\(home)/.npm-global/bin",
                  "\(home)/.cargo/bin", "\(home)/.volta/bin", "\(home)/.bun/bin",
                  "\(home)/.asdf/shims", "\(home)/.local/share/mise/shims", "\(home)/.yarn/bin",
                  "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"]
        // GUI-launched servers often lack the Node version manager's shell PATH.
        for (root, suffix) in [("\(home)/.nvm/versions/node", "bin"),
                               ("\(home)/.local/share/fnm/node-versions", "installation/bin")] {
            let versions = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
            paths += versions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                .map { "\(root)/\($0)/\(suffix)" }
        }
        paths += entries.filter { systemPaths.contains($0) } + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        return paths.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
    }

    static func resolve(_ name: String, environment: [String: String]) throws -> URL {
        for directory in (environment["PATH"] ?? "").split(separator: ":") {
            let path = URL(fileURLWithPath: String(directory)).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: path.path) { return path }
        }
        let kind = AgentChatProvider.allCases.first { $0.spec.executable == name }
        let install = " Install \(kind?.name ?? name)" + (kind?.spec.installCommand.map { " with `\($0)`," } ?? ",")
        throw AgentRuntimeError("\(name) was not found.\(install) sign in, and make sure it is on PATH (for example ~/.local/bin or /opt/homebrew/bin), or set its full path in Settings › Agents.")
    }

    init(launch: Launch, directory: String, onLine: @escaping @Sendable (Data) -> Void,
         onExit: @escaping @Sendable (Int32, String) -> Void) throws {
        var stdinPipe: [Int32] = [-1, -1]
        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        guard pipe(&stdinPipe) == 0 else {
            throw AgentRuntimeError("Could not create agent stdin pipe: \(String(cString: strerror(errno)))")
        }
        guard pipe(&stdoutPipe) == 0 else {
            let code = errno
            Self.closeAll(stdinPipe)
            throw AgentRuntimeError("Could not create agent stdout pipe: \(String(cString: strerror(code)))")
        }
        guard pipe(&stderrPipe) == 0 else {
            let code = errno
            Self.closeAll(stdinPipe + stdoutPipe)
            throw AgentRuntimeError("Could not create agent stderr pipe: \(String(cString: strerror(code)))")
        }

        _ = fcntl(stdinPipe[1], F_SETNOSIGPIPE, 1)
        guard Self.setNonBlocking(stdinPipe[1]),
              Self.setNonBlocking(stdoutPipe[0]),
              Self.setNonBlocking(stderrPipe[0]) else {
            let code = errno
            Self.closeAll(stdinPipe + stdoutPipe + stderrPipe)
            throw AgentRuntimeError("Could not configure nonblocking agent pipes: \(String(cString: strerror(code)))")
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, stdinPipe[0], STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addchdir(&actions, directory)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attributes, 0)
        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        posix_spawnattr_setsigdefault(&attributes, &defaultSignals)
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attributes, &emptyMask)

        let executable = launch.executable.path
        let argv = ([executable] + launch.arguments).map { strdup($0) } + [nil]
        let envp = launch.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var childPID: pid_t = 0
        let spawned = posix_spawn(&childPID, executable, &actions, &attributes, argv, envp)
        // Parent copies must not keep the child's pipe ends alive.
        Darwin.close(stdinPipe[0])
        Darwin.close(stdoutPipe[1])
        Darwin.close(stderrPipe[1])
        guard spawned == 0 else {
            Darwin.close(stdinPipe[1])
            Darwin.close(stdoutPipe[0])
            Darwin.close(stderrPipe[0])
            throw AgentRuntimeError("Could not start \(launch.executable.lastPathComponent): \(String(cString: strerror(spawned)))")
        }

        self.stdinFD = stdinPipe[1]
        let exitState = ProcessExitState(pid: childPID)
        self.exitState = exitState

        // A conversation's provider: what it runs calls Tab as that conversation.
        let agent = launch.environment["TAB_AGENT_ID"].flatMap(SessionId.init(string:))
        if let agent { AgentCallers.shared.register(childPID, agent: agent) }

        let stderr = AgentProcessStderr()
        let stdoutFD = stdoutPipe[0]
        let stderrFD = stderrPipe[0]
        let ioQueue = self.ioQueue

        // State confined to `ioQueue`: stdout EOF and process exit must both finish before `onExit`.
        var stdoutClosed = false
        var stderrClosed = false
        var reapedStatus: Int32?
        var deliveredExit = false
        var stderrWaitTimer: DispatchSourceTimer?

        let finishIfReady: () -> Void = {
            guard !deliveredExit, stdoutClosed, let status = reapedStatus else { return }
            if !stderrClosed {
                // Do not wait for descendants that inherited stderr indefinitely.
                if stderrWaitTimer == nil {
                    let timer = DispatchSource.makeTimerSource(queue: ioQueue)
                    timer.schedule(deadline: .now() + 0.5)
                    timer.setEventHandler {
                        stderrWaitTimer?.cancel()
                        stderrWaitTimer = nil
                        guard !deliveredExit else { return }
                        deliveredExit = true
                        onExit(status, stderr.text)
                    }
                    stderrWaitTimer = timer
                    timer.resume()
                }
                return
            }
            stderrWaitTimer?.cancel()
            stderrWaitTimer = nil
            deliveredExit = true
            onExit(status, stderr.text)
        }

        // Stderr reader.
        let errSource = DispatchSource.makeReadSource(fileDescriptor: stderrFD, queue: ioQueue)
        errSource.setEventHandler {
            while true {
                var bytes = [UInt8](repeating: 0, count: 16_384)
                let count = Darwin.read(stderrFD, &bytes, bytes.count)
                if count > 0 {
                    stderr.append(Data(bytes.prefix(count)))
                    continue
                }
                if count < 0, errno == EINTR { continue }
                if count < 0, errno == EAGAIN || errno == EWOULDBLOCK { return }
                // EOF or fatal error.
                errSource.cancel()
                return
            }
        }
        errSource.setCancelHandler {
            Darwin.close(stderrFD)
            stderrClosed = true
            finishIfReady()
        }
        self.stderrSource = errSource

        // Stdout NDJSON reader.
        var buffer = Data()
        var searchedThrough = 0
        var oversized = false
        let outSource = DispatchSource.makeReadSource(fileDescriptor: stdoutFD, queue: ioQueue)
        outSource.setEventHandler {
            while true {
                var bytes = [UInt8](repeating: 0, count: 16_384)
                let count = Darwin.read(stdoutFD, &bytes, bytes.count)
                if count > 0 {
                    buffer.append(contentsOf: bytes.prefix(count))
                    while let newline = buffer[buffer.index(buffer.startIndex, offsetBy: searchedThrough)...].firstIndex(of: 10) {
                        let length = buffer.distance(from: buffer.startIndex, to: newline)
                        if length > Self.maxLineBytes {
                            oversized = true
                            exitState.terminateProcessGroup()
                            outSource.cancel()
                            return
                        }
                        let line = Data(buffer[..<newline])
                        buffer.removeSubrange(...newline)
                        searchedThrough = 0
                        if !line.isEmpty { onLine(line) }
                    }
                    searchedThrough = buffer.count
                    if buffer.count > Self.maxLineBytes {
                        oversized = true
                        exitState.terminateProcessGroup()
                        outSource.cancel()
                        return
                    }
                    continue
                }
                if count < 0, errno == EINTR { continue }
                if count < 0, errno == EAGAIN || errno == EWOULDBLOCK { return }
                // EOF or fatal error.
                if !oversized && !buffer.isEmpty {
                    onLine(buffer)
                    buffer.removeAll(keepingCapacity: false)
                }
                outSource.cancel()
                return
            }
        }
        outSource.setCancelHandler {
            Darwin.close(stdoutFD)
            stdoutClosed = true
            finishIfReady()
        }
        self.stdoutSource = outSource

        // Process exit monitor + waitpid reaping.
        let reap: () -> Void = {
            guard reapedStatus == nil else { return }
            var rawStatus: Int32 = 0
            while true {
                let result = waitpid(childPID, &rawStatus, WNOHANG)
                if result == childPID {
                    let code: Int32
                    if (rawStatus & 0x7f) == 0 {
                        code = (rawStatus >> 8) & 0xff
                    } else {
                        code = 128 + (rawStatus & 0x7f)
                    }
                    reapedStatus = code
                    if let agent { AgentCallers.shared.unregister(childPID, agent: agent) }
                    exitState.markExited()
                    finishIfReady()
                    return
                }
                if result < 0, errno == EINTR { continue }
                return
            }
        }

        let procSource = DispatchSource.makeProcessSource(identifier: childPID, eventMask: .exit, queue: ioQueue)
        procSource.setEventHandler {
            reap()
            if reapedStatus != nil { procSource.cancel() }
        }
        self.exitSource = procSource

        errSource.resume()
        outSource.resume()
        procSource.resume()
        // Handle the race where the child exited before `procSource` was resumed.
        ioQueue.async {
            reap()
            if reapedStatus != nil { procSource.cancel() }
        }
    }

    private static func setNonBlocking(_ descriptor: Int32) -> Bool {
        let flags = fcntl(descriptor, F_GETFL)
        return flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0
    }

    private static func closeAll(_ descriptors: [Int32]) {
        for fd in descriptors where fd >= 0 { Darwin.close(fd) }
    }

    func write(_ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys, .withoutEscapingSlashes])
        guard data.count < Limits.maxFrame else {
            throw AgentRuntimeError("Agent input exceeds the maximum frame size. Remove attachments or use smaller files.")
        }
        data.append(10)
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, stdinFD >= 0 else { throw AgentRuntimeError("Agent process is closed.") }
        let descriptor = stdinFD
        // A CLI can remain alive while no longer reading stdin. Never let its pipe
        // block the runtime queue (and therefore stop/interrupt/timeouts) indefinitely.
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                guard DispatchTime.now().uptimeNanoseconds < deadline else {
                    throw AgentRuntimeError("Agent stopped reading input; submission timed out. Reopen the agent pane to resume.")
                }
                let count = Darwin.write(descriptor, base.advanced(by: offset), min(bytes.count - offset, 16_384))
                if count > 0 { offset += count; continue }
                if count < 0, errno == EINTR { continue }
                guard count < 0, errno == EAGAIN || errno == EWOULDBLOCK else {
                    throw AgentRuntimeError("Could not write agent input: \(String(cString: strerror(errno)))")
                }
                var readiness = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                let result = Darwin.poll(&readiness, 1, 50)
                if result < 0, errno != EINTR {
                    throw AgentRuntimeError("Could not wait for agent input: \(String(cString: strerror(errno)))")
                }
                if readiness.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 {
                    throw AgentRuntimeError("Agent closed its input pipe.")
                }
            }
        }
    }

    func stop() {
        let shouldSignal = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            if stdinFD >= 0 {
                Darwin.close(stdinFD)
                stdinFD = -1
            }
            return true
        }
        if shouldSignal {
            exitState.stop(queue: ioQueue)
        }
    }

    /// Stops the process group and waits up to `timeout` for it to exit, escalating to SIGKILL
    /// before returning if the timeout expires first.
    func stopAndWait(timeout: TimeInterval = 1.5) {
        stop()
        exitState.wait(timeout: timeout)
    }

    deinit { stop() }
}

private final class ProcessExitState: @unchecked Sendable {
    private let pid: pid_t
    private let lock = NSLock()
    private let exitGroup = DispatchGroup()
    private var exited = false
    private var killTimer: DispatchSourceTimer?

    init(pid: pid_t) {
        self.pid = pid
        exitGroup.enter()
    }

    func markExited() {
        let shouldLeave = lock.withLock { () -> Bool in
            guard !exited else { return false }
            exited = true
            killTimer?.cancel()
            killTimer = nil
            return true
        }
        if shouldLeave { exitGroup.leave() }
    }

    func terminateProcessGroup() {
        _ = Darwin.kill(-pid, SIGTERM)
        _ = Darwin.kill(pid, SIGTERM)
    }

    func killProcessGroup() {
        _ = Darwin.kill(-pid, SIGKILL)
        _ = Darwin.kill(pid, SIGKILL)
    }

    func stop(queue: DispatchQueue) {
        let shouldSignal = lock.withLock { () -> Bool in
            guard !exited else { return false }
            if killTimer == nil {
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + 1.0)
                timer.setEventHandler { [self] in
                    let stillAlive = lock.withLock { !exited }
                    if stillAlive { killProcessGroup() }
                }
                killTimer = timer
                timer.resume()
            }
            return true
        }
        if shouldSignal { terminateProcessGroup() }
    }

    func wait(timeout: TimeInterval) {
        if exitGroup.wait(timeout: .now() + timeout) == .timedOut {
            let stillAlive = lock.withLock { !exited }
            if stillAlive {
                killProcessGroup()
                _ = exitGroup.wait(timeout: .now() + 0.5)
            }
        }
    }
}

private final class AgentProcessStderr: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
        if data.count > 8_192 { data = Data(data.suffix(8_192)) }
    }
    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
