import Darwin
import Foundation
import TabProtocol

/// NDJSON transport over a process group. Event-driven `DispatchSourceRead` drains both pipes
/// without per-process OS threads; stdout EOF precedes exit delivery.
///
/// The provider runs as the leader of its own process group, and every way it ends (stop,
/// restart, idle retirement, failure, deinit, or exiting by itself) ends the whole group, so
/// the shells, dev servers and MCP servers it started don't outlive it.
internal final class AgentProcess: @unchecked Sendable {
    // Eight 10 MiB tool images expand to about 107 MiB of base64, plus metadata.
    static let maxLineBytes = 128 * 1024 * 1024
    /// How long a stopped provider, and what it started, has before it is killed; tests stretch it.
    nonisolated(unsafe) static var stopGrace: TimeInterval = 1
    struct Launch: Sendable {
        var executable: URL
        var arguments: [String]
        var environment: [String: String]
        /// A provider server several conversations share, such as `opencode serve`: it has no
        /// `TAB_AGENT_ID`, and is registered as `AgentCallers.sharedAgentServer` instead, so
        /// what it runs calls Tab as an agent with the least access, never as the user.
        var sharedAgentServer = false
    }

    private let ioQueue = DispatchQueue(label: "tab.agent-process.io", qos: .userInitiated)
    private var stdinFD: Int32
    private var stdoutSource: DispatchSourceRead?
    private var stderrSource: DispatchSourceRead?
    private var exitSource: DispatchSourceProcess?
    private var stopped = false
    private let exitState: ProcessExitState
    private let lock = NSLock()
    /// Where the frames of a conversation's provider are logged, with the conversation.
    private let protocolLog: (AgentProtocolLogger, String)?

    /// The environment a provider CLI starts from: `inherited`, by default the server's
    /// completed by the user's login shell, without what would change the agent's identity or
    /// billing (see `AgentLaunchEnvironment`), and with the agent PATH. A provider's own
    /// variables from Settings › Agents are applied on top of it.
    static func environment(inherited: [String: String]? = nil) -> [String: String] {
        var environment = AgentLaunchEnvironment.sanitized(inherited ?? AgentLoginEnvironment.shared.inherited())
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
        paths += ["\(home)/.local/bin", "\(home)/.claude/local", "\(home)/Library/pnpm", "\(home)/.npm-global/bin",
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
            // A folder with the execute bit, such as one named after the CLI, isn't it.
            var info = stat()
            if FileManager.default.isExecutableFile(atPath: path.path), stat(path.path, &info) == 0,
               (info.st_mode & S_IFMT) == S_IFREG { return path }
        }
        let kind = AgentChatProvider.allCases.first { $0.spec.executable == name }
        let install = " Install \(kind?.name ?? name)" + (kind?.spec.installCommand.map { " with `\($0)`," } ?? ",")
        throw AgentRuntimeError("\(name) was not found.\(install) sign in, and make sure it is on PATH (for example ~/.local/bin or /opt/homebrew/bin), or set its full path in Settings › Agents.")
    }

    init(launch: Launch, directory: String, maxLineBytes: Int = AgentProcess.maxLineBytes, ledger: AgentProcessLedger? = nil,
         onLine: @escaping @Sendable (Data) -> Void, onExit: @escaping @Sendable (Int32, String) -> Void) throws {
        // Held until the provider exits, so an update of its CLI waits for it and it never
        // starts while one runs.
        let installationRun = try AgentInstallationGate.shared.beginRun(AgentInstallationGate.keys(launch.executable))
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
        processIdentifier = childPID
        // Read right after launch, while the child can't yet have been reaped.
        let group = AgentProcessGroup(leader: childPID)
        let exitState = ProcessExitState(group: group, ledger: ledger, installationRun: installationRun)
        self.exitState = exitState
        // Kept until the group is gone, so a server that crashes meanwhile ends it on its next start.
        ledger?.launched(group)

        // A conversation's provider: what it runs calls Tab as that conversation.
        let conversation = launch.environment["TAB_AGENT_ID"].flatMap(SessionId.init(string:))
        let agent = launch.sharedAgentServer ? AgentCallers.sharedAgentServer : conversation
        if let agent { AgentCallers.shared.register(childPID, agent: agent) }
        // A conversation's frames go to its wire log.
        let protocolLog = conversation.flatMap { agent in AgentProtocolLogger.shared.map { ($0, agent.description) } }
        self.protocolLog = protocolLog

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
                        // Failure text built from stderr is shown, kept and logged.
                        onExit(status, AgentRedaction.redact(stderr.text))
                    }
                    stderrWaitTimer = timer
                    timer.resume()
                }
                return
            }
            stderrWaitTimer?.cancel()
            stderrWaitTimer = nil
            deliveredExit = true
            onExit(status, AgentRedaction.redact(stderr.text))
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
                        if length > maxLineBytes {
                            oversized = true
                            exitState.end(byItself: true)
                            outSource.cancel()
                            return
                        }
                        let line = Data(buffer[..<newline])
                        buffer.removeSubrange(...newline)
                        searchedThrough = 0
                        if !line.isEmpty {
                            protocolLog?.0.native(session: protocolLog?.1 ?? "", direction: "in", line: line)
                            onLine(line)
                        }
                    }
                    searchedThrough = buffer.count
                    if buffer.count > maxLineBytes {
                        oversized = true
                        exitState.end(byItself: true)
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
        if let (logger, session) = protocolLog { logger.native(session: session, sent: message) }
        var data = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys, .withoutEscapingSlashes])
        guard data.count < Limits.maxFrame else {
            throw AgentRuntimeError("Agent input exceeds the maximum frame size. Remove attachments or use smaller files.")
        }
        data.append(10)
        try write(line: data)
    }

    /// Writes `text` and a line end as they are, such as a code a sign-in asks for.
    func write(text: String) throws {
        var data = Data(text.utf8)
        data.append(10)
        try write(line: data)
    }

    private func write(line data: Data) throws {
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

    /// Closes the provider's input, an end of file a CLI may exit on by itself once it read
    /// what came before, such as a request to close its session. `stop()` still ends it.
    func closeInput() {
        lock.withLock {
            guard !stopped, stdinFD >= 0 else { return }
            Darwin.close(stdinFD)
            stdinFD = -1
        }
    }

    func stop() { stop(keepingInput: false) }

    /// Stops the process group. With `keepingInput`, its input stays open until it has exited:
    /// a CLI such as Pi quits at end of input without running its own cleanup, which the
    /// signal that follows would then interrupt.
    func stop(keepingInput: Bool) {
        let (shouldSignal, input) = lock.withLock { () -> (Bool, Int32) in
            guard !stopped else { return (false, -1) }
            stopped = true
            let input = stdinFD
            stdinFD = -1
            if !keepingInput, input >= 0 { Darwin.close(input) }
            return (true, keepingInput ? input : -1)
        }
        // One that already exited had its group ended then.
        if shouldSignal { exitState.end(byItself: false) }
        if input >= 0 {
            let exitState = exitState
            DispatchQueue.global(qos: .utility).async {
                exitState.wait(timeout: AgentProcess.stopGrace + 1)
                Darwin.close(input)
            }
        }
    }

    /// Stops the process group and waits up to `timeout` for the provider and everything it
    /// started to exit, killing what is left before returning, so nothing of it outlives a
    /// server about to exit and take the scheduled escalation with it.
    func stopAndWait(timeout: TimeInterval = 1.5) {
        stop()
        exitState.wait(timeout: timeout)
    }

    /// Its process's identifier.
    let processIdentifier: Int32

    /// Whether it was asked to stop, by its runtime or by itself, while it may still run:
    /// until it has exited it may still change files.
    var isStopping: Bool { exitState.isStopping }

    /// Whether the provider, or anything left in its group, still runs.
    var isAlive: Bool { exitState.isAlive }

    /// Whether the provider itself still runs.
    var isRunning: Bool { exitState.leaderRunning }

    /// Waits until the stopped provider and its group have exited, killing them once `grace` passes.
    func waitForExit(grace: TimeInterval = 1) { exitState.wait(timeout: grace) }

    deinit { stop() }
}

/// How a provider's process group ends: asked first, killed once `AgentProcess.stopGrace`
/// has passed, the leader and then whatever it left behind.
private final class ProcessExitState: @unchecked Sendable {
    private let group: AgentProcessGroup
    private let ledger: AgentProcessLedger?
    private let lock = NSLock()
    private let exitGroup = DispatchGroup()
    private var exited = false
    private var ending = false

    private let installationRun: AgentInstallationGate.Run?

    init(group: AgentProcessGroup, ledger: AgentProcessLedger?, installationRun: AgentInstallationGate.Run? = nil) {
        self.group = group
        self.ledger = ledger
        self.installationRun = installationRun
        exitGroup.enter()
    }

    private var hasExited: Bool { lock.withLock { exited } }
    var isStopping: Bool { lock.withLock { ending && !exited } }
    var isAlive: Bool { !hasExited || group.hasMembers }
    var leaderRunning: Bool { !hasExited }

    /// The leader was reaped: what it left running in its group is ended too, so a descendant
    /// holding its output can't keep running after the provider it worked for.
    func markExited() {
        let first = lock.withLock { () -> Bool in
            guard !exited else { return false }
            exited = true
            return true
        }
        guard first else { return }
        installationRun?.end()
        group.leaderExited()
        exitGroup.leave()
        endRemainder()
    }

    /// The ledger forgets the group once nothing of it is left.
    private func endRemainder() {
        guard group.hasMembers else { ledger?.ended(group); return }
        group.send(SIGTERM, leaderRunning: false)
        DispatchQueue.global().asyncAfter(deadline: .now() + AgentProcess.stopGrace) { [group, ledger] in
            if group.hasMembers { group.send(SIGKILL, leaderRunning: false) }
            // Killed, or out of reach: either way no longer this provider's to end.
            ledger?.ended(group)
        }
    }

    /// Asks the provider and its group to end, and kills them once the grace has passed if
    /// they took no notice. `byItself`: the transport ended it, as for a line past the limit.
    func end(byItself: Bool) {
        let running = lock.withLock { () -> Bool in
            guard !exited else { return false }
            ending = true
            return true
        }
        guard running else { return }
        group.send(SIGTERM, leaderRunning: true)
        DispatchQueue.global().asyncAfter(deadline: .now() + AgentProcess.stopGrace) { [self] in
            let leaderRunning = !hasExited
            if leaderRunning || group.hasMembers { group.send(SIGKILL, leaderRunning: leaderRunning) }
        }
    }

    func wait(timeout: TimeInterval) {
        if exitGroup.wait(timeout: .now() + timeout) == .timedOut {
            group.send(SIGKILL, leaderRunning: !hasExited)
            _ = exitGroup.wait(timeout: .now() + 0.5)
        }
        // What the provider started gets the same bounded wait, then the kill.
        let deadline = Date().addingTimeInterval(min(timeout, AgentProcess.stopGrace))
        while group.hasMembers, Date() < deadline { usleep(10_000) }
        guard group.hasMembers else { return }
        group.send(SIGKILL, leaderRunning: false)
        let reaped = Date().addingTimeInterval(0.5)
        while group.hasMembers, Date() < reaped { usleep(10_000) }
    }
}

/// The tail of a provider's stderr.
final class AgentProcessStderr: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var data = Data()
    private var cut = false

    init(limit: Int = 8_192) { self.limit = limit }

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
        if data.count > limit {
            data = Data(data.suffix(limit))
            cut = true
        }
    }

    /// The lines kept, without a first one cut short, which may hold a broken character or
    /// the tail of a secret whose recognisable start was dropped.
    var text: String {
        lock.lock()
        defer { lock.unlock() }
        var kept = data[...]
        if cut, let newline = kept.firstIndex(of: 10) { kept = kept[kept.index(after: newline)...] }
        return String(decoding: kept, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
