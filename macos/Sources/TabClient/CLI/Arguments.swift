import Foundation
import TabProtocol

/// A usage mistake, reported as `tab: <message>`.
public struct CLIError: Error, Hashable, Sendable, CustomStringConvertible {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

extension CLIError: LocalizedError {
    public var errorDescription: String? { message }
}

/// A parsed `tab` command line.
public struct CLIInvocation: Hashable, Sendable {
    /// The other computer whose server the command uses, from a leading `--host`:
    /// a Tab host name or ID, an SSH alias, or `user@host`.
    public var host: String?
    public var command: CLICommand
}

public enum CLICommand: Hashable, Sendable {
    /// Usage text, which needs no server.
    case help(String)
    case version
    /// This build's version and protocol versions, as JSON.
    case buildInfo
    /// Opens a folder in the app.
    case open(String)
    /// A command for a server: this computer's, or the one `--host` names.
    case manage(ManageInvocation)
    /// Adds a pane or a tab in the app on this computer.
    case pane(CLIPane, json: Bool)
    /// Lists, focuses, closes, zooms, moves or resizes panes in the app on this computer.
    case paneControl(AppPaneControl, json: Bool)
    /// Lists sidebar tabs across this Mac and connected remote hosts (or one host).
    case tabList(host: String?, json: Bool)
    /// Lists this Mac and configured remote hosts.
    case host(CLIHost, json: Bool)
    case browser(BrowserInvocation)
    /// `tab browser batch`.
    case browserBatch(BrowserBatch)
    /// The skill and hooks of the coding agents on this computer.
    case integrations(CLIIntegrations, json: Bool)
    /// Threads of a project on a server: this computer's, or the one `--host` names.
    case thread(CLIThread, json: Bool)
    /// A project's settings, memory and files on a server: this computer's, or the one `--host` names.
    case project(CLIProject, json: Bool)
    /// Joins stdin and stdout to the server, for clients on other computers.
    case stdio(BridgeStart)
    /// Answers an ssh prompt for the running app.
    case askpass(String)
}

public enum CLIHost: Hashable, Sendable {
    case list
}

/// A command for a server.
public struct ManageInvocation: Hashable, Sendable {
    public var json: Bool
    public var action: ManageAction
}

public enum ManageAction: Hashable, Sendable {
    case server(CLIServer)
    case repository(CLIRepository)
    case session(CLISession)
    case worktree(CLIWorktree)
    case mobile(CLIMobile)
    case settingsGet
    case settingsSet(key: String, value: String)
    case activityList
    case activityAck([UInt64])
    case git(repository: String, action: String)
    case files(repository: String, action: String)
    case exec(repository: String, argv: [String], timeoutMs: UInt32)
    case simulator(CLISimulator)
    case agent(CLIAgent)
    case automation(CLIAutomation)
    /// Serves Tab's agents as Model Context Protocol tools on stdin and stdout.
    case mcp
    /// Exposes the server's `localhost:remote` on this computer until interrupted.
    case forward(remote: UInt16, local: UInt16?)
}

/// Tab's agent conversations on the server, named by ID, a unique start of
/// one, or a name.
public enum CLIAgent: Hashable, Sendable {
    /// The agent's state and latest reply, or with `all` its whole conversation.
    case read(agent: String, all: Bool)
    /// Waits until the agent stops working, then prints its latest reply.
    case wait(agent: String, timeoutMs: UInt32)
    /// Sends a message, as the user would in its pane, optionally switching provider, model or effort.
    case send(agent: String, text: String, provider: String? = nil, model: String? = nil, effort: AgentReasoningEffort? = nil)
    /// The open conversations, with the agent that started each; with `children`, only
    /// those the agent this command runs in started.
    case list(children: Bool)
    /// Stops the agent's turn and holds its queue, and unless `only`, those of every
    /// agent below it.
    case stop(agent: String, only: Bool)
    /// The server's providers: sign-in, subscription usage and models, for `--provider`.
    case providers
    /// Posts a one-line status about the work of the agent this command runs in, or of
    /// `agent`, an agent it started; nil text clears it.
    case status(agent: String?, text: String?)
}

/// The threads of a project: agents that each work on one task under its
/// coordinator. A missing project is the one this command runs in.
public enum CLIThread: Hashable, Sendable {
    /// Starts a thread (or parallel comparison threads when `compare` is non-empty) with `prompt` as its task.
    case new(project: String?, title: String?, provider: String?, model: String?, effort: AgentReasoningEffort?,
             profile: ProjectModelProfile? = nil, excludeProviders: [String] = [], group: String? = nil,
             groupSize: Int? = nil, notify: ProjectThreadNotify? = nil, repositories: [String] = [],
             worktree: String? = nil, openLane: Bool = false, compare: [String] = [], allowStaleBase: Bool = false,
             after: [String] = [], check: String? = nil, merges: Bool = false, prompt: String)
    /// Starts a queued thread now.
    case start(project: String?, thread: String)
    case list(project: String?, includeArchived: Bool = false)
    case archive(project: String?, thread: String, archived: Bool)
    /// Opens an existing lane thread in its worktree's sidebar tab.
    case open(project: String?, thread: String)
    /// Where each checkout of the thread's lane stands against its base.
    case status(project: String?, thread: String)
    /// Merges the thread's lane into each repository's base; `clean` then removes its worktrees.
    case merge(project: String?, thread: String, clean: Bool)
    /// Archives the thread and removes the worktrees the project made for it.
    case clean(project: String?, thread: String, force: Bool)
    /// What each checkout of the thread's lane changes against its base.
    case diff(project: String?, thread: String)
    /// Sends the thread a follow-up; a profile, provider or exclusion reroutes it first.
    case send(project: String?, thread: String, text: String, profile: ProjectModelProfile? = nil,
              provider: String? = nil, model: String? = nil, effort: AgentReasoningEffort? = nil,
              excludeProviders: [String] = [])
    /// Stops the thread, removes the worktrees the project made for it and deletes its conversation.
    case delete(project: String?, thread: String, force: Bool)
}

/// A project's settings, memory and files. A missing project is the one this command runs in.
public enum CLIProject: Hashable, Sendable {
    case list
    /// Its settings, goal, linked repositories and file counts.
    case info(project: String?)
    /// `MEMORY.md`, or a note in `memory/`.
    case memoryRead(project: String?, file: String)
    /// Replaces `MEMORY.md`, or a note in `memory/`.
    case memoryWrite(project: String?, file: String, text: String)
    /// Appends a note to `MEMORY.md`, or to a note in `memory/`, without racing other writers.
    case memoryAppend(project: String?, file: String, text: String)
    /// The files in `memory/` and `files/`.
    case files(project: String?)
}

/// Prompts the server sends to a new agent on a schedule.
public enum CLIAutomation: Hashable, Sendable {
    case list
    /// `repository` nil is the repository this command runs in.
    case add(name: String, prompt: String, schedule: AgentSchedule, repository: String?, provider: AgentChatProvider, enabled: Bool)
    case remove(id: String)
    case setEnabled(id: String, enabled: Bool)
    case run(id: String)
}

/// The server's simulators and emulators. A missing simulator means the only
/// running one.
public enum CLISimulator: Hashable, Sendable {
    case list
    case boot(simulator: String)
    case shutDown(simulator: String?)
    /// Changes a setting, such as its appearance or which way it is held.
    case action(simulator: String?, action: SimulatorAction)
    /// Runs steps and prints what it reads back: a snapshot, what changed,
    /// a screenshot, apps or logs.
    case drive(simulator: String?, drive: SimulatorDrive, output: CLISimulatorOutput)
}

/// How `tab simulator` prints what a drive read back.
public struct CLISimulatorOutput: Hashable, Sendable {
    /// Where a screenshot goes; stdout when `nil`.
    public var file: String?
    /// Adds each element's frame to snapshot lines.
    public var frames: Bool

    public init(file: String? = nil, frames: Bool = false) {
        self.file = file
        self.frames = frames
    }
}

public enum CLIServer: Hashable, Sendable {
    case start
    case status
    case stop(force: Bool)
    /// Restarts on this `tab`'s build keeping terminals in their panes; only
    /// when no program or agent works, unless `force`.
    case restart(force: Bool)
}

public enum CLIRepository: Hashable, Sendable {
    case list
    case new(directory: String, name: String?, create: Bool, reuse: Bool)
    case rename(repository: String, name: String)
    case remove(repository: String)
}

/// Terminals on the server. A missing session means the terminal this
/// command runs in; a missing repository, its repository, else Home.
public enum CLISession: Hashable, Sendable {
    /// `command` is typed into the new terminal, followed by Return; with `report`, it runs by
    /// itself and the agent asking hears how it ends.
    case new(repository: String?, directory: String?, size: Size, command: String?, report: SessionReport? = nil)
    case list(repository: String?, all: Bool)
    case send(session: String?, text: String)
    /// A key, encoded by the server for the program's keyboard modes.
    case press(session: String?, key: KeyEvent)
    case read(session: String?, lines: Int, saved: Bool)
    /// `before` 0 starts at the newest rows.
    case history(session: String?, before: UInt64, limit: UInt16, saved: Bool)
    case search(session: String?, query: String, before: UInt64, limit: UInt16, ignoreCase: Bool, saved: Bool)
    case wait(session: String?, until: CLIWaitUntil, timeoutMs: UInt32)
    /// Follows sessions starting and ending, agent states and notifications;
    /// `nil` follows every session.
    case events(session: String?)
    /// Ends the terminal, keeping its saved output.
    case stop(session: String?)
    /// Ends the terminal and deletes its saved output.
    case remove(session: String?)
}

public enum CLIWaitUntil: Hashable, Sendable {
    case text(String, ignoreCase: Bool)
    case exit
}

/// A new pane beside the caller's, or a new tab in Home.
public struct CLIPane: Hashable, Sendable {
    public enum Content: Hashable, Sendable {
        /// Shows `session`, or starts a terminal in `directory` and types `command`.
        case terminal(session: String?, directory: String?, command: String?)
        /// A new conversation with `provider`, an added provider's ID or a kind of agent, or else
        /// the first one added, sent `message` first when there is one.
        case agent(provider: String?, message: String?)
        /// A copy of the conversation `agent`, or of the caller's, working in
        /// `repository` or else in its source's, sent `message` first when there is one.
        case fork(agent: String?, repository: String?, message: String?)
        case browser(url: String?, profile: String?)
        /// A simulator or emulator by ID or name; `nil`, the only running one,
        /// else the simulator picker.
        case simulator(simulator: String?)
        /// A file in an editor, at a 1-based `line`.
        case editor(path: String, line: Int?)
        /// A file's working tree changes, or its staged ones.
        case diff(path: String, staged: Bool)
    }

    public var placement: AppPane.Placement
    /// `nil`: the caller's repository, else Home. Tabs always go to Home.
    public var repository: String?
    public var content: Content
    /// Which side of its neighbor a new pane opens on; chosen from content when missing.
    public var edge: Direction?
    /// The pane a new pane opens beside, as `tab pane` names one; the
    /// caller's when missing.
    public var beside: String?
    /// Share of the tab (15 to 85 percent) along the split axis.
    public var share: Int?
    /// Dock along the whole tab edge rather than splitting only the anchor pane.
    public var dock: Bool
    /// How a new or forked agent's conversation starts.
    public var start: CLIAgentStart
    /// Providers that each get the same new agent, in a worktree of its own named after
    /// `start.worktree` and the provider, so their work can be compared.
    public var compare: [String] = []

    public init(placement: AppPane.Placement, repository: String?, content: Content, edge: Direction? = nil,
                beside: String? = nil, share: Int? = nil, dock: Bool = false,
                start: CLIAgentStart = CLIAgentStart()) {
        self.placement = placement
        self.repository = repository
        self.content = content
        self.edge = edge
        self.beside = beside
        self.share = share
        self.dock = dock
        self.start = start
    }
}

extension AgentAccessMode {
    /// How `--access` names it: ask, auto or full.
    public var cliName: String {
        switch self {
        case .ask: "ask"
        case .standard: "auto"
        case .fullAccess: "full"
        }
    }
}

/// What a new agent pane's conversation starts with beyond its provider: its model,
/// effort and access, and a Git worktree of its own.
public struct CLIAgentStart: Hashable, Sendable {
    public var model: String?
    public var effort: AgentReasoningEffort?
    /// At most the access of the agent this command runs in; the server refuses more.
    public var access: AgentAccessMode?
    /// A new worktree, on a branch of this name, of the repository the agent would work in.
    public var worktree: String?

    public init(model: String? = nil, effort: AgentReasoningEffort? = nil, access: AgentAccessMode? = nil,
                worktree: String? = nil) {
        self.model = model; self.effort = effort; self.access = access; self.worktree = worktree
    }

    /// Options for the server's new conversation, nil when there are none.
    public var options: AgentStartOptions? {
        model == nil && effort == nil && access == nil
            ? nil : AgentStartOptions(model: model, reasoningEffort: effort, accessMode: access)
    }
}

public enum CLIWorktree: Hashable, Sendable {
    case list(repository: String)
    case new(repository: String, name: String, branch: String, base: CLIWorktreeBase, directory: String?)
    case pullRequest(repository: String, number: UInt64, name: String?, directory: String?)
    case register(repository: String, directory: String)
    case remove(worktree: String, force: Bool)
    /// Removes the repository's worktrees that are merged, or untouched for `olderThanDays`,
    /// unless they have uncommitted changes or open tabs; lists them unless `apply`.
    case prune(repository: String, olderThanDays: Int?, apply: Bool)
}

/// What a new worktree's branch starts from.
public enum CLIWorktreeBase: Hashable, Sendable {
    /// The default branch the repository's settings name, else HEAD.
    case defaultBranch
    case ref(String)
    /// The branch exists already; check it out.
    case existing
}

public enum CLIMobile: Hashable, Sendable {
    case status
    case enable(port: UInt16?)
    case disable
    case pair(addresses: [String])
    case revoke(device: String)
}

public enum CLIIntegrations: Hashable, Sendable {
    case status
    /// Also writes the skill into each of `directories`.
    case install(directories: [String])
    case remove
    /// Prints what Tab tells an agent starting in one of its terminals.
    case context
    /// An agent's hook reports its state for the terminal it runs in.
    case report(provider: AgentProvider, state: AgentState?)
}

/// Reads `tab`'s arguments (without the program name).
public enum CLIParser {
    public static func parse(_ arguments: [String]) throws -> CLIInvocation {
        guard arguments.first == "--host" else {
            return CLIInvocation(host: nil, command: try command(arguments, remote: false))
        }
        guard arguments.count >= 2 else { throw CLIError("usage: tab --host DESTINATION COMMAND") }
        let rest = Array(arguments.dropFirst(2))
        if rest.first == "--host" { throw CLIError("--host given twice") }
        let host = try HostResolver.validateSelector(arguments[1])
        let parsed = try command(rest, remote: true)
        switch parsed {
        case .paneControl(let control, _) where control.host != nil:
            throw CLIError("--host given twice")
        case .tabList(let filter, _) where filter != nil:
            throw CLIError("--host given twice")
        default:
            break
        }
        return CLIInvocation(host: host, command: parsed)
    }

    static func command(_ arguments: [String], remote: Bool) throws -> CLICommand {
        guard let first = arguments.first else {
            if remote { throw CLIError("usage: tab --host DESTINATION COMMAND") }
            return .help(CLIHelp.root)
        }
        if first == "--askpass", !remote { return .askpass(arguments.dropFirst().joined(separator: " ")) }
        if arguments.count == 1, !remote {
            switch first {
            case "--help", "-h": return .help(CLIHelp.root)
            case "--version", "-V": return .version
            case "--build-info": return .buildInfo
            default: break
            }
        }
        if first == "help", !remote { return .help(try CLIHelp.topic(Array(arguments.dropFirst()))) }
        guard let group = CLICommands.group(first) else {
            if arguments.count == 1, !remote, namesFolder(first) { return .open(first) }
            if remote, namesFolder(first) { throw CLIError("--host can't open a folder; leave it out") }
            throw CLIError("unknown command \(first); run tab --help")
        }
        let rest = Array(arguments.dropFirst())
        let beforeLiteral = rest.prefix { $0 != "--" }
        let (found, consumed) = group.command(for: rest)
        guard let spec = found else {
            let given = rest.prefix { !$0.hasPrefix("-") }.prefix(consumed + 1)
            if given.count <= consumed || beforeLiteral.contains("--help") || beforeLiteral.contains("-h") {
                return .help(CLIHelp.group(group))
            }
            throw CLIError("unknown command tab \(([group.name] + given).joined(separator: " ")); run tab \(group.name) --help")
        }
        if beforeLiteral.contains("--help") || beforeLiteral.contains("-h")
            || (rest.count == consumed && spec.words.lowerBound > 0) {
            return .help(CLIHelp.command(spec, in: group))
        }
        if remote, spec.place != .server { throw CLIError(spec.place.refusesHost(spec.name)) }
        return try spec.build(try CLIArguments(Array(rest.dropFirst(consumed)), spec: spec))
    }

    /// A word that isn't an option or a command name opens as a folder.
    static func namesFolder(_ word: String) -> Bool {
        !word.isEmpty && !word.hasPrefix("-") && CLICommands.group(word) == nil && word != "help"
    }
}

/// The words, options and flags given to one command. Words starting with a
/// dash are options; `--` ends them, so the words after it are taken as given.
struct CLIArguments {
    let spec: CLICommandSpec
    var words: [String] = []
    /// The words after `--`, for a command that keeps them apart.
    var literal: [String]?
    var values: [String: String] = [:]
    var lists: [String: [String]] = [:]
    var flags: Set<String> = []

    init(_ arguments: [String], spec: CLICommandSpec) throws {
        self.spec = spec
        var iterator = arguments.makeIterator()
        while let word = iterator.next() {
            if word == "--" {
                var after: [String] = []
                while let rest = iterator.next() { after.append(rest) }
                if spec.literal { literal = after } else { words += after }
                break
            }
            if spec.values.contains(word) || spec.lists.contains(word) {
                guard let value = iterator.next() else { throw CLIError("missing value for \(word)") }
                if spec.lists.contains(word) {
                    lists[word, default: []].append(value)
                } else if values.updateValue(value, forKey: word) != nil {
                    throw CLIError("\(word) given twice")
                }
            } else if spec.flags.contains(word) || (spec.json && word == "--json") {
                guard flags.insert(word).inserted else { throw CLIError("\(word) given twice") }
            } else if word.hasPrefix("-"), word.count > 1, Double(word) == nil {
                throw CLIError("unknown option \(word) for tab \(spec.name); put -- before words that start with a dash")
            } else {
                words.append(word)
            }
        }
        guard spec.words.contains(words.count) else { throw usage }
    }

    var usage: CLIError { CLIError("usage: " + spec.usage.map { "tab \(spec.name) \($0)" }.joined(separator: "\n   or: ")) }
    var json: Bool { flags.contains("--json") }

    func word(_ index: Int) -> String { words[index] }
    func optional(_ index: Int) -> String? { index < words.count ? words[index] : nil }
    func value(_ name: String) -> String? { values[name] }
    func list(_ name: String) -> [String] { lists[name] ?? [] }
    func flag(_ name: String) -> Bool { flags.contains(name) }

    /// The first word when the command was given one more than `rest`, as
    /// with an optional leading session.
    func leading(before rest: Int) -> String? {
        words.count > rest ? words[0] : nil
    }

    func trailing(_ index: Int, after rest: Int) -> String {
        words[words.count - rest + index]
    }

    func choice(_ index: Int, _ choices: [String]) throws -> String {
        guard choices.contains(words[index]) else { throw usage }
        return words[index]
    }

    func confirm() throws {
        guard flag("--yes") else { throw CLIError("tab \(spec.name) ends terminals or deletes data; pass --yes to confirm") }
    }

    func number<T: FixedWidthInteger>(_ name: String, default value: T, _ range: ClosedRange<T>) throws -> T {
        guard let text = values[name] else { return value }
        guard let number = T(text), range.contains(number) else {
            throw CLIError("\(name) must be a whole number from \(range.lowerBound) to \(range.upperBound)")
        }
        return number
    }

    /// `--timeout SECONDS` in milliseconds; fractions are allowed.
    func timeout(default seconds: Double, maximum: Double) throws -> UInt32 {
        guard let text = values["--timeout"] else { return UInt32(seconds * 1000) }
        guard let value = Double(text), value.isFinite, value > 0, value <= maximum else {
            throw CLIError("--timeout must be a number of seconds, more than 0 and at most \(Int(maximum))")
        }
        return max(1, UInt32((value * 1000).rounded()))
    }

    /// The session given as the first word, checked to look like one.
    func session(before rest: Int) throws -> String? {
        guard let session = leading(before: rest) else { return nil }
        guard SessionSelector.isValid(session) else { throw CLIError(SessionSelector.invalid) }
        return session
    }
}

/// Session IDs on the command line: a whole UUID, a unique start of one, or a name.
public enum SessionSelector {
    static let invalid = "a session is an ID, a start of one with at least 4 characters, or a name such as wispy-cedar"

    public static func isValid(_ text: String) -> Bool {
        if UUID(uuidString: text) != nil || SessionName.isName(text) { return true }
        return text.count >= 4 && text.count < 36
            && text.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdefABCDEF-").contains($0) }
    }

    /// The one session whose ID is or starts with `text`, or whose name it is.
    public static func resolve(_ text: String, among sessions: [SessionId]) throws -> SessionId {
        if let id = SessionId(string: text) { return id }
        if SessionName.isName(text) {
            let named = Set(sessions.filter { SessionName.of($0) == text })
            guard let first = named.first else { throw CLIError("no session is named \(text)") }
            guard named.count == 1 else { throw CLIError("more than one session is named \(text); use its ID") }
            return first
        }
        let prefix = text.lowercased()
        let matches = Set(sessions.filter { $0.description.hasPrefix(prefix) })
        guard let first = matches.first else { throw CLIError("no session starts with \(text)") }
        guard matches.count == 1 else { throw CLIError("more than one session starts with \(text); use more characters") }
        return first
    }
}
