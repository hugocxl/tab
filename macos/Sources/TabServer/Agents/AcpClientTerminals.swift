import Darwin
import Foundation
import TabProtocol

/// The commands an ACP agent runs through Tab: `terminal/create`, `output`, `wait_for_exit`,
/// `kill` and `release`. Bounded in how many run and are kept, and in the output each keeps,
/// which is cut from its start at a character boundary, as the protocol asks. Output stays
/// readable after release for a tool call that embeds the terminal. From the provider
/// source's packages/provider-acp clientTerminals.ts.
final class AcpClientTerminals: @unchecked Sendable {
    static let maxLive = 16
    static let maxUnreleased = 64
    static let maxRetained = 32
    static let defaultOutputLimit = 4 * 1024 * 1024
    static let maxOutputLimit = 8 * 1024 * 1024
    static let maxTotalOutput = 16 * 1024 * 1024
    /// How long a command that ignores SIGTERM gets before SIGKILL.
    var forceKillAfter: TimeInterval = 5
    /// How long output may still drain after the command exits, for children that hold its pipes.
    var drainGrace: TimeInterval = 1

    struct ExitStatus: Equatable {
        var exitCode: Int?
        var signal: String?
        var json: [String: Any] {
            ["exitCode": exitCode.map { $0 as Any } ?? NSNull(), "signal": signal.map { $0 as Any } ?? NSNull()]
        }
    }

    struct Snapshot: Equatable {
        var output: String
        var truncated: Bool
        var exitStatus: ExitStatus?
    }

    private final class Terminal {
        let id: String
        let session: String
        let commandLine: String
        let limit: Int
        let process: Process
        var chunks = Data()
        var truncated = false
        var exitStatus: ExitStatus?
        var released = false
        var openPipes = 2
        var terminated: ExitStatus?
        var waiters: [(ExitStatus) -> Void] = []
        var outputNotifying = false
        init(id: String, session: String, commandLine: String, limit: Int, process: Process) {
            self.id = id; self.session = session; self.commandLine = commandLine; self.limit = limit; self.process = process
        }
    }

    private let lock = NSLock()
    private var terminals: [String: Terminal] = [:]
    private var order: [String] = []
    private var next = 1
    private let directory: String
    /// The conversation the commands run for, registered with `AgentCallers` while each runs
    /// so a `tab` it starts is that agent, never the user.
    private let agent: SessionId
    private let shellCommands: Bool
    private let environment: [String: String]
    /// Where `wait_for_exit` answers and output notifications are delivered.
    private let callbackQueue: DispatchQueue
    /// Called on `callbackQueue` when a terminal appends new output: `(session, terminalID)`.
    var onOutput: ((String, String) -> Void)?

    /// `shellCommands`: the agent sends shell source as the command, as Devin does, rather than
    /// a program and its arguments.
    /// `agent`: the conversation, or nil for none known, in which case the commands run as
    /// `AgentCallers.sharedAgentServer`, an agent with the least access.
    init(directory: String, environment: [String: String], agent: SessionId? = nil, shellCommands: Bool = false,
         callbackQueue: DispatchQueue) {
        self.directory = directory
        self.agent = agent ?? AgentCallers.sharedAgentServer
        self.environment = environment
        self.shellCommands = shellCommands
        self.callbackQueue = callbackQueue
    }

    deinit { disposeAll() }

    /// Whether a provider's agent sends shell source: Devin's, a custom ACP agent run as `devin`.
    static func sendsShellSource(_ provider: AgentProviderConfig) -> Bool {
        guard provider.kind == .acp else { return false }
        let executable = (provider.executable ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (executable as NSString).lastPathComponent.lowercased().hasPrefix("devin")
    }

    typealias Failure = AcpClientFiles.Failure

    // MARK: Requests

    /// Starts a command; returns its terminal's ID.
    func create(session: String, command: String, args: [String], env: [(String, String)], cwd: String?,
                outputByteLimit: Int?) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        let unreleased = terminals.values.filter { !$0.released }
        guard unreleased.count < Self.maxUnreleased else {
            throw Failure.internalError("Tab keeps at most \(Self.maxUnreleased) unreleased terminals for an agent.")
        }
        guard unreleased.filter({ $0.exitStatus == nil }).count < Self.maxLive else {
            throw Failure.internalError("Tab runs at most \(Self.maxLive) terminals at once for an agent.")
        }
        guard !command.isEmpty, !command.contains("\0"), !args.contains(where: { $0.contains("\0") }) else {
            throw Failure.invalid("The terminal has no command.")
        }
        let process = Process()
        if shellCommands, args.isEmpty {
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
        } else if command.contains("/") {
            process.executableURL = URL(fileURLWithPath: command)
            process.arguments = args
        } else {
            // `env` would read `NAME=value` as a variable to set, and a leading `-` as its own option.
            guard !command.contains("=") else { throw Failure.invalid("The terminal's command can't contain '='.") }
            // `env` finds the program on the terminal's PATH.
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["--", command] + args
        }
        process.environment = Self.environment(self.environment, adding: env)
        process.currentDirectoryURL = URL(fileURLWithPath: try workingDirectory(cwd), isDirectory: true)
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let id = "tab-term-\(next)"
        let limit = min(max(0, outputByteLimit ?? Self.defaultOutputLimit), Self.maxOutputLimit)
        let terminal = Terminal(id: id, session: session, commandLine: ([command] + args).joined(separator: " "),
                                limit: limit, process: process)
        for pipe in [stdout, stderr] {
            pipe.fileHandleForReading.readabilityHandler = { [weak self, weak terminal] handle in
                let data = handle.availableData
                // A closed pipe stays readable: without clearing the handler at its end, or once
                // nobody keeps its output, it would run again at once, forever, holding a thread.
                guard let self, let terminal else {
                    handle.readabilityHandler = nil
                    return
                }
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    self.pipeClosed(terminal)
                } else {
                    self.append(data, to: terminal)
                }
            }
        }
        let agent = self.agent
        process.terminationHandler = { [weak self, weak terminal] process in
            AgentCallers.shared.unregister(process.processIdentifier, agent: agent)
            guard let self, let terminal else { return }
            let status = process.terminationReason == .uncaughtSignal
                ? ExitStatus(exitCode: nil, signal: Self.signalName(process.terminationStatus))
                : ExitStatus(exitCode: Int(process.terminationStatus), signal: nil)
            self.terminated(terminal, status: status)
        }
        do {
            try process.run()
        } catch {
            for pipe in [stdout, stderr] { pipe.fileHandleForReading.readabilityHandler = nil }
            throw Failure.internalError("Couldn't start '\(command)'.")
        }
        // Registered as soon as it runs, so what it runs calls Tab as this agent; a `tab` that
        // says hello first is looked up again on its next request (`ClientConnection.agent`).
        // One that has already exited is forgotten again, as its termination handler may have run.
        AgentCallers.shared.register(process.processIdentifier, agent: agent)
        if !process.isRunning { AgentCallers.shared.unregister(process.processIdentifier, agent: agent) }
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()
        next += 1
        terminals[id] = terminal
        order.append(id)
        return id
    }

    /// Variable names an agent may not set on a command: the loaders' and shells' own, which
    /// run code before the command does, and Tab's, which say who the command is.
    static func refusesVariable(_ name: String) -> Bool {
        let upper = name.uppercased()
        return name.isEmpty || name.contains("=") || name.contains("\0")
            || upper.hasPrefix("DYLD_") || upper.hasPrefix("LD_") || upper.hasPrefix("TAB_")
            || ["BASH_ENV", "ENV", "ZDOTDIR", "PS4", "PROMPT_COMMAND", "SHELLOPTS", "BASHOPTS"].contains(upper)
    }

    /// The command's environment: the agent's, with the variables `added` that it may set.
    static func environment(_ base: [String: String], adding added: [(String, String)]) -> [String: String] {
        var environment = base
        for (name, value) in added where !refusesVariable(name) && !value.contains("\0") { environment[name] = value }
        return environment
    }

    /// Where the command runs: `cwd`, relative to the agent's folder or absolute, which must
    /// lie inside that folder once every link is resolved; the folder itself by default.
    func workingDirectory(_ cwd: String?) throws -> String {
        guard let cwd, !cwd.isEmpty else { return directory }
        guard !cwd.contains("\0") else { throw Failure.invalid("The terminal's folder isn't valid.") }
        let root = URL(fileURLWithPath: directory).resolvingSymlinksInPath().standardizedFileURL.path
        let named = cwd.hasPrefix("/") ? cwd : directory + "/" + cwd
        let resolved = URL(fileURLWithPath: named).standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved == root || resolved.hasPrefix(root == "/" ? "/" : root + "/") else {
            throw Failure.invalid("The terminal's folder, \(cwd), is outside the agent's working folder.")
        }
        return resolved
    }

    func output(session: String, terminal id: String) throws -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        let terminal = try live(session: session, id: id, operation: "terminal/output")
        return snapshot(terminal)
    }

    /// Calls `completion` on the callback queue once the command has exited.
    func waitForExit(session: String, terminal id: String, completion: @escaping (ExitStatus) -> Void) throws {
        lock.lock()
        let terminal: Terminal
        do { terminal = try live(session: session, id: id, operation: "terminal/wait_for_exit") } catch {
            lock.unlock()
            throw error
        }
        if let status = terminal.exitStatus {
            lock.unlock()
            callbackQueue.async { completion(status) }
            return
        }
        terminal.waiters.append(completion)
        lock.unlock()
    }

    func kill(session: String, terminal id: String) throws {
        lock.lock()
        let terminal: Terminal
        do { terminal = try live(session: session, id: id, operation: "terminal/kill") } catch {
            lock.unlock()
            throw error
        }
        lock.unlock()
        stop(terminal)
    }

    /// Kills the command if it still runs and forgets the terminal; its output stays for
    /// tool calls that embed it, within the retention bounds.
    func release(session: String, terminal id: String) throws {
        lock.lock()
        let terminal: Terminal
        do { terminal = try live(session: session, id: id, operation: "terminal/release") } catch {
            lock.unlock()
            throw error
        }
        terminal.released = true
        let running = terminal.exitStatus == nil
        pruneReleased()
        lock.unlock()
        if running { stop(terminal) }
    }

    /// Output of a terminal a tool call embeds, released or not.
    func snapshot(session: String, terminal id: String) -> Snapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard let terminal = terminals[id], terminal.session == session else { return nil }
        return snapshot(terminal)
    }

    /// The process of terminal `id`, while Tab keeps it.
    func processIdentifier(_ id: String) -> pid_t? {
        lock.lock()
        defer { lock.unlock() }
        return terminals[id]?.process.processIdentifier
    }

    func commandLine(_ id: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return terminals[id]?.commandLine
    }

    /// Stops every command, as when the agent stops.
    func disposeAll() {
        lock.lock()
        let running = terminals.values.filter { $0.exitStatus == nil }
        for terminal in terminals.values { terminal.released = true }
        lock.unlock()
        for terminal in running { stop(terminal) }
    }

    // MARK: Output

    private func live(session: String, id: String, operation: String) throws -> Terminal {
        guard let terminal = terminals[id], terminal.session == session, !terminal.released else {
            throw Failure.internalError("\(operation) named an unknown terminal, '\(id)'.")
        }
        return terminal
    }

    private func append(_ data: Data, to terminal: Terminal) {
        lock.lock()
        terminal.chunks.append(data)
        if terminal.chunks.count > terminal.limit { trim(terminal, by: terminal.chunks.count - terminal.limit) }
        var excess = terminals.values.reduce(0) { $0 + $1.chunks.count } - Self.maxTotalOutput
        if excess > 0 {
            for id in order {
                guard excess > 0, let other = terminals[id] else { continue }
                let before = other.chunks.count
                trim(other, by: min(excess, before))
                excess -= before - other.chunks.count
            }
        }
        let notify: ((String, String) -> Void)?
        if !terminal.outputNotifying, let handler = onOutput {
            terminal.outputNotifying = true
            notify = handler
        } else {
            notify = nil
        }
        lock.unlock()
        if let notify {
            callbackQueue.async { [weak self, weak terminal] in
                guard let self, let terminal else { return }
                self.lock.lock()
                terminal.outputNotifying = false
                let session = terminal.session
                let id = terminal.id
                self.lock.unlock()
                notify(session, id)
            }
        }
    }

    /// Cuts `count` bytes from the start of a terminal's output.
    private func trim(_ terminal: Terminal, by count: Int) {
        guard count > 0 else { return }
        terminal.chunks = Data(terminal.chunks.dropFirst(count))
        terminal.truncated = true
    }

    private func snapshot(_ terminal: Terminal) -> Snapshot {
        var bytes = terminal.chunks
        if terminal.truncated {
            // Cut at a character boundary: continuation bytes left at the start are dropped.
            let skip = bytes.prefix(4).prefix { $0 & 0b1100_0000 == 0b1000_0000 }.count
            bytes = Data(bytes.dropFirst(skip))
        }
        // A character still being written at the end waits for its last bytes.
        let pending = terminal.exitStatus == nil ? AcpWire.incompleteUTF8Suffix(bytes) : 0
        if pending > 0 { bytes = Data(bytes.dropLast(pending)) }
        return Snapshot(output: String(decoding: bytes, as: UTF8.self), truncated: terminal.truncated, exitStatus: terminal.exitStatus)
    }

    /// Drops the oldest released terminals past the retention bounds.
    private func pruneReleased() {
        var released = order.compactMap { terminals[$0] }.filter { $0.released && $0.exitStatus != nil }
        var bytes = released.reduce(0) { $0 + $1.chunks.count }
        while !released.isEmpty, released.count > Self.maxRetained || bytes > Self.maxTotalOutput {
            let oldest = released.removeFirst()
            bytes -= oldest.chunks.count
            terminals.removeValue(forKey: oldest.id)
            order.removeAll { $0 == oldest.id }
        }
    }

    // MARK: Exit

    private func pipeClosed(_ terminal: Terminal) {
        lock.lock()
        terminal.openPipes -= 1
        let status = terminal.openPipes <= 0 ? terminal.terminated : nil
        lock.unlock()
        if let status { finish(terminal, status: status) }
    }

    private func terminated(_ terminal: Terminal, status: ExitStatus) {
        lock.lock()
        terminal.terminated = status
        let drained = terminal.openPipes <= 0
        lock.unlock()
        if drained { return finish(terminal, status: status) }
        // A background child can hold the pipes open; the exit is reported regardless.
        DispatchQueue.global().asyncAfter(deadline: .now() + drainGrace) { [weak self, weak terminal] in
            guard let self, let terminal else { return }
            self.finish(terminal, status: status)
        }
    }

    private func finish(_ terminal: Terminal, status: ExitStatus) {
        lock.lock()
        guard terminal.exitStatus == nil else { return lock.unlock() }
        terminal.exitStatus = status
        let waiters = terminal.waiters
        terminal.waiters = []
        if terminal.released { pruneReleased() }
        lock.unlock()
        for waiter in waiters { callbackQueue.async { waiter(status) } }
    }

    private func stop(_ terminal: Terminal) {
        let process = terminal.process
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + forceKillAfter) {
            if process.isRunning { Darwin.kill(pid, SIGKILL) }
        }
    }

    static func signalName(_ signal: Int32) -> String {
        switch signal {
        case SIGTERM: "SIGTERM"
        case SIGKILL: "SIGKILL"
        case SIGINT: "SIGINT"
        case SIGHUP: "SIGHUP"
        case SIGQUIT: "SIGQUIT"
        case SIGPIPE: "SIGPIPE"
        case SIGABRT: "SIGABRT"
        case SIGSEGV: "SIGSEGV"
        default: "SIG\(signal)"
        }
    }
}
