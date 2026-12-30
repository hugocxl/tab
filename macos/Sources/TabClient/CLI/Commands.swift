import Foundation
import TabProtocol

/// One `tab` command: its words, what it accepts, its help, and what it
/// parses to. The parser, the usage errors and the help all come from these.
struct CLICommandSpec: Sendable {
    enum Place: Sendable {
        /// Uses a server, this computer's or the one `--host` names.
        case server
        /// Uses the app on this computer.
        case app
        /// Works on this computer only.
        case local

        func refusesHost(_ name: String) -> String {
            switch self {
            case .server: ""
            case .app: "tab \(name) works in the app on this Mac, so it can't take --host"
            case .local: "tab \(name) works on this Mac only, so it can't take --host"
            }
        }
    }

    /// The words that name it, such as `session new` or `browser storage get`.
    var path: [String]
    /// What follows the name; several forms are shown as separate lines.
    var usage: [String]
    var summary: String
    /// How many words, other than options, it takes.
    var words: ClosedRange<Int>
    /// Options that take a value.
    var values: [String]
    /// Options that take a value and may be repeated.
    var lists: [String]
    var flags: [String]
    /// It prints data and takes `--json`.
    var json: Bool
    /// Words after `--` are kept apart, as a command to run.
    var literal: Bool
    var place: Place
    var build: @Sendable (CLIArguments) throws -> CLICommand

    var name: String { path.joined(separator: " ") }

    init(_ path: String, _ usage: [String], _ summary: String, words: ClosedRange<Int> = 0 ... 0,
         values: [String] = [], lists: [String] = [], flags: [String] = [], json: Bool = false,
         literal: Bool = false, place: Place = .server, build: @escaping @Sendable (CLIArguments) throws -> CLICommand) {
        self.path = path.split(separator: " ").map(String.init)
        self.usage = usage
        self.summary = summary
        self.words = words
        self.values = values
        self.lists = lists
        self.flags = flags
        self.json = json
        self.literal = literal
        self.place = place
        self.build = build
    }
}

/// The commands under one name, such as `session`, and what they share.
struct CLIGroup: Sendable {
    enum Section: Sendable {
        case server, app, local
    }

    var name: String
    var summary: String
    var section: Section
    var commands: [CLICommandSpec]
    /// What every command of the group shares, printed after their list.
    var notes: String
    /// Run by Tab itself, not people; left out of `tab --help`.
    var hidden = false

    /// The command `words` start with, and how many words name it; else the
    /// most words that start some command's name.
    func command(for words: [String]) -> (CLICommandSpec?, Int) {
        var best = 0
        var found: CLICommandSpec?
        for spec in commands {
            let tail = Array(spec.path.dropFirst())
            if Array(words.prefix(tail.count)) == tail, found.map({ $0.path.count < spec.path.count }) ?? true {
                found = spec
            }
            let common = zip(tail, words).prefix { $0 == $1 }.count
            best = max(best, common)
        }
        if let found { return (found, found.path.count - 1) }
        return (nil, best)
    }
}

enum CLICommands {
    static func group(_ name: String) -> CLIGroup? {
        groups.first { $0.name == name }
    }

    static let groups: [CLIGroup] = [
        session, agent, thread, project, automation, mcp, repository, worktree, exec, git, files, activity, settings, mobile, server, simulator, forward,
        pane, tab, browser, host, integrations, stdio,
    ]

    private static func manage(_ arguments: CLIArguments, _ action: ManageAction) -> CLICommand {
        .manage(ManageInvocation(json: arguments.json, action: action))
    }

    // MARK: Server

    static let session = CLIGroup(
        name: "session", summary: "Terminals that keep running, with or without the app", section: .server,
        commands: [
            CLICommandSpec("session new", ["[--repo REPO] [--directory DIR] [--cols N] [--rows N] [-- COMMAND...]",
                                             "--notify [--queue NAME] [--timeout SECONDS] [--repo REPO] [--directory DIR] -- COMMAND..."],
                           "Start a terminal and print its ID; COMMAND is typed into it, then Return",
                           values: ["--repo", "--directory", "--cols", "--rows", "--queue", "--timeout"], flags: ["--notify"],
                           json: true, literal: true) { a in
                let command = a.literal?.joined(separator: " ")
                if let command, command.trimmingCharacters(in: .whitespaces).isEmpty {
                    throw CLIError("missing command after --")
                }
                var report: SessionReport?
                if a.flag("--notify") {
                    guard command != nil else { throw CLIError("--notify needs the command to run after --") }
                    let made = SessionReport(timeout: try a.number("--timeout", default: SessionReport.defaultTimeout,
                                                                   1 ... SessionReport.maxTimeout),
                                             queue: a.value("--queue"))
                    guard (try? made.validate()) != nil else {
                        throw CLIError("--queue takes a short name of letters, digits, - and _")
                    }
                    report = made
                } else if a.value("--queue") != nil || a.value("--timeout") != nil {
                    throw CLIError("--queue and --timeout go with --notify")
                }
                // A reported command's last screen is what its agent is shown, so it gets a larger one.
                let size = Size(cols: try a.number("--cols", default: report == nil ? 80 : 160, 1 ... Limits.maxCols),
                                rows: try a.number("--rows", default: report == nil ? 24 : 50, 1 ... Limits.maxRows))
                return manage(a, .session(.new(repository: a.value("--repo"), directory: a.value("--directory"),
                                               size: size, command: command, report: report)))
            },
            CLICommandSpec("session list", ["[--repo REPO] [--all]"],
                           "Running terminals; --all adds ended ones", values: ["--repo"], flags: ["--all"],
                           json: true) { a in
                manage(a, .session(.list(repository: a.value("--repo"), all: a.flag("--all"))))
            },
            CLICommandSpec("session send", ["[SESSION] TEXT"], "Type text, without pressing Return",
                           words: 1 ... 2) { a in
                manage(a, .session(.send(session: try a.session(before: 1), text: a.trailing(0, after: 1))))
            },
            CLICommandSpec("session press", ["[SESSION] KEY"],
                           "Press a key, such as Enter, Up, Shift+Tab or Ctrl+C", words: 1 ... 2) { a in
                manage(a, .session(.press(session: try a.session(before: 1), key: try key(a.trailing(0, after: 1)))))
            },
            CLICommandSpec("session read", ["[SESSION] [--lines N] [--saved]"],
                           "Print the last N visible rows (50 by default)", words: 0 ... 1, values: ["--lines"],
                           flags: ["--saved"], json: true) { a in
                manage(a, .session(.read(session: try a.session(before: 0),
                                         lines: try a.number("--lines", default: 50, 1 ... Int(Limits.maxRows)),
                                         saved: a.flag("--saved"))))
            },
            CLICommandSpec("session history", ["[SESSION] [--before CURSOR] [--limit N] [--saved]"],
                           "Print a page of scrollback as JSON", words: 0 ... 1, values: ["--before", "--limit"],
                           flags: ["--saved"]) { a in
                manage(a, .session(.history(session: try a.session(before: 0),
                                            before: try a.number("--before", default: 0, 0 ... UInt64.max),
                                            limit: try a.number("--limit", default: 200, 1 ... 500),
                                            saved: a.flag("--saved"))))
            },
            CLICommandSpec("session search", ["[SESSION] TEXT [--ignore-case] [--before CURSOR] [--limit N] [--saved]"],
                           "Find text in the scrollback; prints a page of matches as JSON", words: 1 ... 2,
                           values: ["--before", "--limit"], flags: ["--ignore-case", "--saved"]) { a in
                let query = a.trailing(0, after: 1)
                let limit: UInt16 = try a.number("--limit", default: 100, 1 ... 500)
                do {
                    try Validation.search(query: query, maxResults: limit)
                } catch {
                    throw CLIError("the text to search for must have 1 to \(Limits.maxSearchQuery) bytes")
                }
                return manage(a, .session(.search(session: try a.session(before: 1), query: query,
                                                  before: try a.number("--before", default: 0, 0 ... UInt64.max),
                                                  limit: limit, ignoreCase: a.flag("--ignore-case"),
                                                  saved: a.flag("--saved"))))
            },
            CLICommandSpec("session wait", ["[SESSION] --text TEXT [--ignore-case] [--timeout SECONDS]",
                                            "[SESSION] --exit [--timeout SECONDS]"],
                           "Wait until TEXT shows on screen, printing its line, or until the terminal ends",
                           words: 0 ... 1, values: ["--text", "--timeout"], flags: ["--exit", "--ignore-case"],
                           json: true) { a in
                let until: CLIWaitUntil
                switch (a.value("--text"), a.flag("--exit")) {
                case (let text?, false): until = .text(text, ignoreCase: a.flag("--ignore-case"))
                case (nil, true) where !a.flag("--ignore-case"): until = .exit
                default: throw a.usage
                }
                return manage(a, .session(.wait(session: try a.session(before: 0), until: until,
                                                timeoutMs: try a.timeout(default: 30, maximum: 3600))))
            },
            CLICommandSpec("session events", ["[SESSION]"],
                           "Print what happens to terminals and agents, one line each, until interrupted",
                           words: 0 ... 1, json: true) { a in
                manage(a, .session(.events(session: try a.session(before: 0))))
            },
            CLICommandSpec("session stop", ["[SESSION] --yes"], "End the terminal; --saved still reads its output",
                           words: 0 ... 1, flags: ["--yes"]) { a in
                try a.confirm()
                return manage(a, .session(.stop(session: try a.session(before: 0))))
            },
            CLICommandSpec("session remove", ["[SESSION] --yes"], "End the terminal and delete its saved output",
                           words: 0 ... 1, flags: ["--yes"]) { a in
                try a.confirm()
                return manage(a, .session(.remove(session: try a.session(before: 0))))
            },
        ],
        notes: """
        A session is a terminal on the server. It keeps running after this command
        returns, whether or not the app is open, and the app lists it under Detached
        Terminals. To show one in the app, run tab pane new terminal SESSION.

        SESSION is an ID, a unique start of one (at least 4 characters), or a name
        such as wispy-cedar. Inside a Tab terminal it defaults to that terminal, and
        REPO to its repository; elsewhere REPO defaults to Home.

        The words of COMMAND are joined with spaces, without shell quoting; quote the
        whole command to keep its quotes and pipes. Start it with exec when wait --exit
        should wait for that program rather than the shell.

        --notify is for agents: COMMAND runs by itself, and when it ends Tab sends
        the agent that ran this its exit code and last screen as its next message,
        so end your turn instead of waiting. It runs in the current folder, and
        your own report to the agent that started you waits for it. Commands with
        the same --queue run one at a time on that computer; --timeout ends it
        after that long, waiting included: 7200 seconds by default, at most 86400.

        read and wait look at the visible screen, not the scrollback. --saved reads
        the last saved screen instead, which also works after the terminal ended.
        history and search print one page; pass its next as --before for the next.
        wait gives up after --timeout seconds: 30 by default, at most 3600.
        events prints started, ended, agent (working, blocked or idle), attention,
        completed and notification.
        Ended terminals and their output are removed after 7 days.
        list prints the columns id, repositoryId, status, attached, directory and name.
        """)

    static let repository = CLIGroup(
        name: "repo", summary: "The folders Tab works in", section: .server,
        commands: [
            CLICommandSpec("repo list", [""], "Home first, then each repository followed by its worktrees",
                           json: true) { a in
                manage(a, .repository(.list))
            },
            CLICommandSpec("repo new", ["DIRECTORY [--name NAME] [--create] [--reuse]"],
                           "Add a folder as a repository and print its ID", words: 1 ... 1, values: ["--name"],
                           flags: ["--create", "--reuse"], json: true) { a in
                let name = try a.value("--name").map(repositoryName)
                return manage(a, .repository(.new(directory: a.word(0), name: name, create: a.flag("--create"),
                                                  reuse: a.flag("--reuse"))))
            },
            CLICommandSpec("repo rename", ["REPO NAME"], "Rename a repository", words: 2 ... 2) { a in
                manage(a, .repository(.rename(repository: a.word(0), name: try repositoryName(a.word(1)))))
            },
            CLICommandSpec("repo remove", ["REPO --yes"],
                           "Remove a repository and its worktrees, ending their terminals", words: 1 ... 1,
                           flags: ["--yes"]) { a in
                try a.confirm()
                return manage(a, .repository(.remove(repository: a.word(0))))
            },
        ],
        notes: """
        A repository is named by its ID, its name (ignoring case) when no other has it,
        or its folder.
        new adds a second repository even when the folder already is one; --reuse prints
        the existing one instead, and --create makes the folder first.
        remove leaves the files and worktree folders on disk.
        list prints the columns id, name and directory.
        """)

    static let worktree = CLIGroup(
        name: "worktree", summary: "Git worktrees, each a repository of its own", section: .server,
        commands: [
            CLICommandSpec("worktree list", ["REPO"], "The repository's Git worktrees", words: 1 ... 1,
                           json: true) { a in
                manage(a, .worktree(.list(repository: a.word(0))))
            },
            CLICommandSpec("worktree new", ["REPO NAME [--branch NAME] [--base REF | --existing] [--directory DIR]",
                                            "REPO --pr NUMBER [NAME] [--directory DIR]"],
                           "Create a worktree on a new branch or a pull request's, and add it to Tab",
                           words: 1 ... 2, values: ["--branch", "--base", "--directory", "--pr"],
                           flags: ["--existing"], json: true) { a in
                let name = try a.optional(1).map(repositoryName)
                guard let number = a.value("--pr") else {
                    guard let name else { throw a.usage }
                    if a.flag("--existing"), a.value("--base") != nil {
                        throw CLIError("--base and --existing can't be combined")
                    }
                    let base: CLIWorktreeBase = a.flag("--existing") ? .existing
                        : a.value("--base").map(CLIWorktreeBase.ref) ?? .defaultBranch
                    return manage(a, .worktree(.new(repository: a.word(0), name: name,
                                                    branch: a.value("--branch") ?? name, base: base,
                                                    directory: a.value("--directory"))))
                }
                guard a.value("--branch") == nil, a.value("--base") == nil, !a.flag("--existing") else {
                    throw CLIError("--pr checks out the pull request's branch; leave out --branch, --base and --existing")
                }
                var digits = Substring(number)
                while digits.first == "#" { digits = digits.dropFirst() }
                guard let parsed = UInt64(digits), parsed > 0 else {
                    throw CLIError("--pr must be a pull request number")
                }
                return manage(a, .worktree(.pullRequest(repository: a.word(0), number: parsed, name: name,
                                                        directory: a.value("--directory"))))
            },
            CLICommandSpec("worktree register", ["REPO DIRECTORY"],
                           "Add a worktree that already exists on disk to Tab", words: 2 ... 2,
                           json: true) { a in
                manage(a, .worktree(.register(repository: a.word(0), directory: a.word(1))))
            },
            CLICommandSpec("worktree remove", ["WORKTREE --yes [--force]"],
                           "Delete the worktree's folder and remove it from Tab, ending its terminals", words: 1 ... 1,
                           flags: ["--yes", "--force"]) { a in
                try a.confirm()
                return manage(a, .worktree(.remove(worktree: a.word(0), force: a.flag("--force"))))
            },
            CLICommandSpec("worktree prune", ["REPO [--older-than DAYS] [--yes]"],
                           "Remove worktrees whose work is merged, or untouched for DAYS; lists them without --yes",
                           words: 1 ... 1, values: ["--older-than"], flags: ["--yes"], json: true) { a in
                var days: Int?
                if let value = a.value("--older-than") {
                    guard let parsed = Int(value), (1...3650).contains(parsed) else {
                        throw CLIError("--older-than is a number of days")
                    }
                    days = parsed
                }
                return manage(a, .worktree(.prune(repository: a.word(0), olderThanDays: days, apply: a.flag("--yes"))))
            },
        ],
        notes: """
        new branches from --base, else the default branch the repository's settings
        name, else HEAD, under the worktree's name or --branch; --existing checks
        out a branch that exists instead. --pr checks out a pull request, named
        pr-NUMBER unless a name is given. The folder is --directory, else the
        settings' worktrees.location, else ~/.tab/worktrees/REPO/BRANCH.
        Settings come from the repository's .config/tab/settings.json over
        ~/.config/tab/settings.json. new runs the worktrees.open commands and
        remove the worktrees.close commands they list.
        remove and prune keep a worktree whose removal would lose work: uncommitted
        changes, files Git ignores beyond build folders, or commits off any branch;
        remove deletes it anyway with --force. A worktree whose folder is already
        gone, as git worktree remove or rm leave it, is only forgotten. Prefer
        these, or tab tab close, to git worktree remove: Tab then ends the
        worktree's terminals and drops its tab too.
        list prints the columns repositoryId, branch and directory.
        """)

    static let exec = CLIGroup(
        name: "exec", summary: "Run a program in a repository's folder", section: .server,
        commands: [
            CLICommandSpec("exec", ["REPO [--timeout SECONDS] -- PROGRAM [ARG...]"],
                           "Run a program, without a shell, and print what it prints", words: 1 ... 1,
                           values: ["--timeout"], json: true, literal: true) { a in
                guard let argv = a.literal, !argv.isEmpty else { throw a.usage }
                return manage(a, .exec(repository: a.word(0), argv: argv,
                                       timeoutMs: try a.timeout(default: 30, maximum: 300)))
            },
        ],
        notes: """
        For shell syntax, run /bin/sh -c '...'. The program gets --timeout seconds:
        30 by default, at most 300. A program that fails, times out or prints too
        much makes exec fail. --json prints the whole result.
        """)

    static let git = CLIGroup(
        name: "git", summary: "Run a Git action, given as JSON", section: .server,
        commands: [
            CLICommandSpec("git", ["REPO ACTION-JSON"], "Run the action and print the reply as JSON",
                           words: 2 ... 2) { a in
                manage(a, .git(repository: a.word(0), action: a.word(1)))
            },
        ],
        notes: """
        The action is the protocol's GitAction, such as '{"type":"summary"}' or
        '{"type":"log","maxCount":20,"skip":0}'. Actions can change the repository.
        """)

    static let files = CLIGroup(
        name: "files", summary: "Run a file action, given as JSON", section: .server,
        commands: [
            CLICommandSpec("files", ["REPO ACTION-JSON"], "Run the action and print the reply as JSON",
                           words: 2 ... 2) { a in
                manage(a, .files(repository: a.word(0), action: a.word(1)))
            },
        ],
        notes: """
        The action is the protocol's FilesAction, such as '{"type":"list","path":""}'
        or '{"type":"read","path":"README.md"}'. Paths are relative to the repository.
        Actions can write and delete files.
        """)

    static let automation = CLIGroup(
        name: "automation", summary: "Prompts sent to a new agent on a schedule", section: .server,
        commands: [
            CLICommandSpec("automation list", [""], "The automations, when each runs next and its last run", json: true) { a in
                manage(a, .automation(.list))
            },
            CLICommandSpec("automation add",
                           ["NAME PROMPT --every hourly|daily|weekdays|weekly [--at HH:MM] [--day DAY] [--repo REPO] [--provider claude|codex] [--disabled]"],
                           "Send PROMPT to a new agent in the repository on a schedule", words: 2 ... 2,
                           values: ["--every", "--at", "--day", "--repo", "--provider"], flags: ["--disabled"], json: true) { a in
                let schedule = try automationSchedule(every: a.value("--every"), at: a.value("--at"), day: a.value("--day"))
                let provider: AgentChatProvider
                switch a.value("--provider")?.lowercased() ?? "claude" {
                case "claude": provider = .claude
                case "codex": provider = .codex
                default: throw CLIError("--provider is claude or codex")
                }
                return manage(a, .automation(.add(name: a.word(0), prompt: a.word(1), schedule: schedule,
                                                   repository: a.value("--repo"), provider: provider,
                                                   enabled: !a.flag("--disabled"))))
            },
            CLICommandSpec("automation remove", ["ID"], "Delete an automation", words: 1 ... 1) { a in
                manage(a, .automation(.remove(id: a.word(0))))
            },
            CLICommandSpec("automation enable", ["ID"], "Run an automation on its schedule again", words: 1 ... 1) { a in
                manage(a, .automation(.setEnabled(id: a.word(0), enabled: true)))
            },
            CLICommandSpec("automation disable", ["ID"], "Stop an automation running until it's enabled", words: 1 ... 1) { a in
                manage(a, .automation(.setEnabled(id: a.word(0), enabled: false)))
            },
            CLICommandSpec("automation run", ["ID"], "Run an automation now and print its agent's ID", words: 1 ... 1, json: true) { a in
                manage(a, .automation(.run(id: a.word(0))))
            },
        ],
        notes: """
        Each run starts a new agent conversation in the automation's repository and
        opens it as a pane there, so it shows in the sidebar, in Needs You and on
        a paired phone when it finishes. Times are the server's local time. A run
        missed while the server was stopped is skipped. --day takes mon to sun,
        for --every weekly. Only the user adds, changes or runs automations;
        agents can list them.
        """
    )

    /// The schedule `--every`, `--at` and `--day` describe.
    static func automationSchedule(every: String?, at: String?, day: String?) throws -> AgentSchedule {
        guard let frequency = every.flatMap({ AgentSchedule.Frequency(rawValue: $0.lowercased()) }) else {
            throw CLIError("--every is hourly, daily, weekdays or weekly")
        }
        var hour = 9, minute = 0
        if let at {
            let parts = at.split(separator: ":").map { Int($0) }
            if frequency == .hourly, parts.count == 1, let only = parts[0] {
                minute = only
            } else {
                guard parts.count == 2, let h = parts[0], let m = parts[1] else { throw CLIError("--at is HH:MM") }
                hour = h
                minute = m
            }
        } else if frequency == .hourly {
            hour = 0
        }
        var weekday: Int?
        if frequency == .weekly {
            let names = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
            guard let day, let index = names.firstIndex(of: String(day.lowercased().prefix(3))) else {
                throw CLIError("--every weekly needs --day, mon to sun")
            }
            weekday = index + 1
        } else if day != nil {
            throw CLIError("--day goes with --every weekly")
        }
        let schedule = AgentSchedule(frequency: frequency, hour: hour, minute: minute, weekday: weekday)
        do {
            try schedule.validate()
        } catch {
            throw CLIError("--at is a time from 00:00 to 23:59")
        }
        return schedule
    }

    static let mcp = CLIGroup(
        name: "mcp", summary: "Let assistants outside Tab use its agents, over MCP", section: .server,
        commands: [
            CLICommandSpec("mcp", [""], "Serve Tab's agents as Model Context Protocol tools on stdin and stdout") { a in
                manage(a, .mcp)
            },
        ],
        notes: """
        Add it to an assistant as a stdio MCP server, such as with
        claude mcp add tab -- tab mcp, or in Claude Desktop's settings. Its tools
        list repositories and agents, start an agent in a new pane of a repository, read
        it, message it, wait for it and stop it. They act as you do in the app,
        so add it only to assistants you trust with your agents.
        """
    )

    static let agent = CLIGroup(
        name: "agent", summary: "Tab's agent conversations: read, wait for and message them", section: .server,
        commands: [
            CLICommandSpec("agent read", ["AGENT [--all]"],
                           "Print the agent's latest reply; --all prints the whole conversation", words: 1 ... 1,
                           flags: ["--all"], json: true) { a in
                manage(a, .agent(.read(agent: a.word(0), all: a.flag("--all"))))
            },
            CLICommandSpec("agent wait", ["AGENT [--timeout SECONDS]"],
                           "Wait until the agent stops working, then print its latest reply", words: 1 ... 1,
                           values: ["--timeout"], json: true) { a in
                manage(a, .agent(.wait(agent: a.word(0), timeoutMs: try a.timeout(default: 600, maximum: 3600))))
            },
            CLICommandSpec("agent send", ["AGENT TEXT [--provider PROVIDER] [--model MODEL] [--effort EFFORT]"],
                           "Send the agent a message, optionally switching provider, model or effort",
                           words: 2 ... 2, values: ["--provider", "--model", "--effort"]) { a in
                let text = a.word(1)
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw CLIError("the message can't be empty")
                }
                let provider = a.value("--provider")
                if let provider, !AgentProviderConfig.isValidID(provider) {
                    throw CLIError("--provider is a provider's ID from tab agent providers, such as claude-work, or a kind such as claude or codex")
                }
                let start = try agentStart(a, worktree: false)
                return manage(a, .agent(.send(agent: a.word(0), text: text, provider: provider,
                                              model: start.model, effort: start.effort)))
            },
            CLICommandSpec("agent list", ["[--children]"],
                           "The open agent conversations and the agent that started each; --children, only yours; --json adds why one wants the user",
                           flags: ["--children"], json: true) { a in
                manage(a, .agent(.list(children: a.flag("--children"))))
            },
            CLICommandSpec("agent stop", ["AGENT [--only]"],
                           "Stop the agent and every agent it started, as Stop does; --only stops just AGENT",
                           words: 1 ... 1, flags: ["--only"]) { a in
                manage(a, .agent(.stop(agent: a.word(0), only: a.flag("--only"))))
            },
            CLICommandSpec("agent status", ["TEXT [--agent AGENT]", "--clear [--agent AGENT]"],
                           "Show a one-line status of your work beside your title in the sidebar",
                           words: 0 ... 1, values: ["--agent"], flags: ["--clear"]) { a in
                let clear = a.flag("--clear")
                let text = a.words.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if clear != text.isEmpty { throw CLIError("give the status TEXT, or --clear") }
                guard text.count <= AgentChatSnapshot.maxStatusNote else {
                    throw CLIError("the status is at most \(AgentChatSnapshot.maxStatusNote) characters")
                }
                return manage(a, .agent(.status(agent: a.value("--agent"), text: clear ? nil : text)))
            },
            CLICommandSpec("agent providers", [""],
                           "The providers an agent can start on, with their sign-in, usage and models",
                           json: true) { a in
                manage(a, .agent(.providers))
            },
        ],
        notes: """
        status posts what you are doing for the user to see beside your title in
        the sidebar and on their phone, such as "tests pass; opening the PR".
        Post it at milestones and when you hit a blocker, and --clear it when done.
        An agent is a conversation in one of Tab's agent panes, such as one that
        tab pane new agent started or forked. AGENT is the ID that command prints,
        a unique start of one (at least 4 characters), or a name such as
        wispy-cedar.
        read prints the last message of the agent's latest reply. wait returns
        once the agent is idle; it fails when the agent waits for the user to
        approve something, fails, or closes, or after --timeout seconds: 600 by
        default, at most 3600. send starts a new turn, or joins the running one.
        --json prints the agent's id, repository, provider, status, parent and reply,
        and with read --all its messages.

        An agent you start from a Tab agent pane is yours: its parent is you, and
        Tab knows it from your process, not from anything you pass. It gets at
        most your access, and you can't give work to an agent with more access
        than you, nor approve anything for any agent; the user does that in its
        pane. When work you sent it ends, fails, or waits for the user, Tab queues
        a report to you, delivered once you are idle, so end your turn instead of
        waiting; read or wait on the agent first and the report is withdrawn.
        stop stops the whole tree below AGENT unless --only, without reports to
        you. Short of Full access, an agent types only into terminals it or its
        agents started.
        list prints the columns id, name, state, parent, provider, repository and
        title.

        providers prints one line per provider the server has: id, kind, name,
        status, account, usage and models. Pass its id to tab pane new agent
        --provider and a model to --model, such as a second Claude account or
        Antigravity. status is ready, off, signed out, not installed, needs
        update, unchecked, error, or limit reached until the time its usage
        resets; tab pane new agent with a message refuses a provider that is
        off, signed out, missing or out of usage. usage lists each subscription
        window as the percent used and when it resets. --json adds the signed-in
        email, each window and every model with its reasoning efforts.
        """)

    static let thread = CLIGroup(
        name: "thread", summary: "Threads of a project, each an agent with one task", section: .server,
        commands: [
            CLICommandSpec("thread new", ["[--project PROJECT] [--title TITLE] [--profile PROFILE] [--provider PROVIDER] [--model MODEL] [--effort EFFORT] [--exclude-provider LIST] [--group GROUP] [--group-size N] [--notify each|all|failure] [--repo REPO]... [--worktree NAME] [--allow-stale-base] [--after THREAD]... [--check COMMAND] [--merge] [--open] [--compare P1,P2] -- PROMPT..."],
                           "Start a thread in the project and send it PROMPT; prints its ID",
                           values: ["--project", "--title", "--profile", "--provider", "--model", "--effort",
                                    "--exclude-provider", "--group", "--group-size", "--notify", "--worktree",
                                    "--compare", "--check"],
                           lists: ["--repo", "--after"], flags: ["--open", "--allow-stale-base", "--merge"], json: true, literal: true) { a in
                var title: String?
                if let given = a.value("--title") {
                    let trimmed = given.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, trimmed.count <= ProjectConfig.maxName else {
                        throw CLIError("--title needs 1 to \(ProjectConfig.maxName) characters")
                    }
                    title = trimmed
                }
                let profile = try threadProfile(a)
                let provider = try threadProvider(a)
                let excludeProviders = try excludedProviders(a)
                var groupSize: Int?
                if a.value("--group-size") != nil {
                    guard a.value("--group") != nil else { throw CLIError("--group-size needs --group") }
                    groupSize = try a.number("--group-size", default: 1, 1 ... ProjectThreadCreate.maxGroupSize)
                }
                var compare: [String] = []
                if let raw = a.value("--compare") {
                    let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    guard (2...6).contains(parts.count), Set(parts).count == parts.count,
                          parts.allSatisfy(AgentProviderConfig.isValidID) else {
                        throw CLIError("--compare takes two to six different providers, such as claude,codex")
                    }
                    guard provider == nil, profile == nil else {
                        throw CLIError("--compare can't be combined with --provider or --profile")
                    }
                    compare = parts
                }
                var notify: ProjectThreadNotify?
                if let raw = a.value("--notify") {
                    switch raw.lowercased() {
                    case "each", "oneach": notify = .onEach
                    case "all", "onalldone": notify = .onAllDone
                    case "failure", "onfailureoralldone": notify = .onFailureOrAllDone
                    default: throw CLIError("--notify must be each, all or failure")
                    }
                }
                let start = try agentStart(a, worktree: true)
                let repositories = a.list("--repo")
                guard Set(repositories).count == repositories.count else { throw CLIError("--repo names a repository twice") }
                if let worktree = start.worktree, (try? ProjectLane.validateBranch(worktree)) == nil {
                    throw CLIError("--worktree is the lane's branch name, such as invoice-export, without spaces")
                }
                let openLane = a.flag("--open")
                if openLane {
                    guard compare.isEmpty else { throw CLIError("--open can't be combined with --compare") }
                    guard start.worktree != nil || !repositories.isEmpty else {
                        throw CLIError("--open needs --worktree or --repo so the thread has a tab to open")
                    }
                }
                if a.flag("--allow-stale-base"), start.worktree == nil { throw CLIError("--allow-stale-base needs --worktree") }
                let after = a.list("--after")
                guard Set(after).count == after.count else { throw CLIError("--after names a thread twice") }
                guard after.count <= ProjectThreadCreate.maxAfter else {
                    throw CLIError("a thread follows at most \(ProjectThreadCreate.maxAfter) others")
                }
                let check = a.value("--check")?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let check, check.isEmpty || check.utf8.count > ProjectThreadCreate.maxCheck {
                    throw CLIError("--check needs a command of at most \(ProjectThreadCreate.maxCheck) bytes")
                }
                let merges = a.flag("--merge")
                if merges, start.worktree == nil, repositories.isEmpty, after.count != 1 {
                    throw CLIError("--merge needs a lane: give --worktree")
                }
                if !compare.isEmpty, !after.isEmpty || check != nil || merges {
                    throw CLIError("--compare can't be combined with --after, --check or --merge")
                }
                guard let prompt = try message(a) else { throw CLIError("give the thread its task after --") }
                return .thread(.new(project: a.value("--project"), title: title, provider: provider, model: start.model,
                                    effort: start.effort, profile: profile, excludeProviders: excludeProviders,
                                    group: a.value("--group"), groupSize: groupSize, notify: notify,
                                    repositories: repositories,
                                    worktree: start.worktree, openLane: openLane, compare: compare,
                                    allowStaleBase: a.flag("--allow-stale-base"), after: after, check: check,
                                    merges: merges, prompt: prompt), json: a.json)
            },
            CLICommandSpec("thread start", ["THREAD [--project PROJECT]"],
                           "Start a queued thread now, before the ones it follows are done",
                           words: 1 ... 1, values: ["--project"], json: true) { a in
                .thread(.start(project: a.value("--project"), thread: a.word(0)), json: a.json)
            },
            CLICommandSpec("thread list", ["[--project PROJECT] [--archived]"], "The project's threads, newest first",
                           values: ["--project"], flags: ["--archived"], json: true) { a in
                .thread(.list(project: a.value("--project"), includeArchived: a.flag("--archived")), json: a.json)
            },
            CLICommandSpec("thread open", ["THREAD [--project PROJECT]"],
                           "Open a lane thread in its worktree's sidebar tab",
                           words: 1 ... 1, values: ["--project"], json: true) { a in
                .thread(.open(project: a.value("--project"), thread: a.word(0)), json: a.json)
            },
            CLICommandSpec("thread archive", ["THREAD [--project PROJECT] [--undo]"],
                           "Put a finished thread away, closing its conversation, or bring it back",
                           words: 1 ... 1, values: ["--project"], flags: ["--undo"], json: true) { a in
                .thread(.archive(project: a.value("--project"), thread: a.word(0), archived: !a.flag("--undo")), json: a.json)
            },
            CLICommandSpec("thread status", ["THREAD [--project PROJECT]"],
                           "Where each checkout of the thread's lane stands against its base",
                           words: 1 ... 1, values: ["--project"], json: true) { a in
                .thread(.status(project: a.value("--project"), thread: a.word(0)), json: a.json)
            },
            CLICommandSpec("thread merge", ["THREAD [--project PROJECT] [--clean]"],
                           "Merge the thread's lane into each repository's base branch",
                           words: 1 ... 1, values: ["--project"], flags: ["--clean"], json: true) { a in
                .thread(.merge(project: a.value("--project"), thread: a.word(0), clean: a.flag("--clean")), json: a.json)
            },
            CLICommandSpec("thread clean", ["THREAD [--project PROJECT] [--force]"],
                           "Close a finished thread and remove the worktrees the project made for it",
                           words: 1 ... 1, values: ["--project"], flags: ["--force"], json: true) { a in
                .thread(.clean(project: a.value("--project"), thread: a.word(0), force: a.flag("--force")), json: a.json)
            },
            CLICommandSpec("thread diff", ["THREAD [--project PROJECT]"],
                           "What each checkout of the thread's lane changes against its base",
                           words: 1 ... 1, values: ["--project"], json: true) { a in
                .thread(.diff(project: a.value("--project"), thread: a.word(0)), json: a.json)
            },
            CLICommandSpec("thread send", ["THREAD [--project PROJECT] [--profile PROFILE] [--provider PROVIDER] [--model MODEL] [--effort EFFORT] [--exclude-provider LIST] -- MESSAGE..."],
                           "Send the thread a follow-up, rerouting it first with a profile or provider",
                           words: 1 ... 1, values: ["--project", "--profile", "--provider", "--model", "--effort",
                                                    "--exclude-provider"], json: true, literal: true) { a in
                let start = try agentStart(a, worktree: false)
                guard let text = try message(a) else { throw CLIError("give the thread its message after --") }
                return .thread(.send(project: a.value("--project"), thread: a.word(0), text: text,
                                     profile: try threadProfile(a), provider: try threadProvider(a), model: start.model,
                                     effort: start.effort, excludeProviders: try excludedProviders(a)), json: a.json)
            },
            CLICommandSpec("thread delete", ["THREAD [--project PROJECT] [--force]"],
                           "Stop the thread, remove its worktrees and delete its conversation",
                           words: 1 ... 1, values: ["--project"], flags: ["--force"], json: true) { a in
                .thread(.delete(project: a.value("--project"), thread: a.word(0), force: a.flag("--force")), json: a.json)
            },
        ],
        notes: """
        A project is one conversation with its coordinator, plus the
        threads it starts. Each thread is an agent with one task; it sees only
        that task and the project's instructions, memory and files, so make the
        task self-contained. When a thread or group finishes, fails or waits, Tab
        sends its report to the coordinator; it also tells it once when a working
        thread has said nothing for 15 minutes, or 30 while a tool runs.

        PROJECT defaults to the project this command runs in. Pass --profile
        fast|balanced|deep|review to let the server pick across the project's
        provider pool using live usage headroom, or --provider and --model from
        tab agent providers to pick explicitly. --compare P1,P2 runs parallel
        threads across providers in one fan-in group. --group NAME with
        --notify all|failure delivers one combined digest when the group settles;
        --group-size N names how many threads the group holds in all, so it
        waits for siblings not started yet.
        --worktree NAME gives the thread a lane: a Git worktree on branch NAME
        in each repository --repo names (repeat --repo for a change across
        repositories), or in the project's one linked repository when no --repo
        is given. An agent is refused a lane whose base is more than 20 commits
        behind its remote branch; update the base first, or pass
        --allow-stale-base. --repo without --worktree works in a repository or existing
        worktree as it is.
        --after THREAD queues the thread behind another; repeat it to wait for
        several. It starts by itself once they are done and is given their
        reports; following a single one, it goes on in the same lane unless it
        gets its own. When one of them doesn't finish it is held: start starts
        it anyway, delete drops it. --check COMMAND runs in the lane each time
        the thread finishes; when it fails, the thread gets the output and goes
        on, up to 3 times. --merge then merges the lane into its base and
        removes its worktrees; conflicts and uncommitted changes go back to the
        thread. The thread's report comes after all that. --open also opens the thread in its worktree's
        sidebar tab so the user can interact with it directly; leave it out for
        normal background threads. open promotes an existing lane thread into
        its worktree's sidebar tab. status shows each checkout's commits ahead and behind
        its base, its uncommitted files, and as basebehind the commits its base
        lacks from its remote, as last fetched. merge brings each base into the
        lane, then fast-forwards every base, all or none; on a conflict nothing
        merges. --clean, and clean, remove the worktrees the project made once
        their work is merged; clean --force removes them anyway and keeps an
        unmerged branch. diff prints each checkout's diff against its base.
        send messages a thread; --profile, --provider or --exclude-provider
        reroutes it first, and --model and --effort alone keep its provider.
        delete stops a thread, removes the worktrees the project made for it and
        deletes its conversation; without --force it refuses while the thread
        works or a worktree holds work not on its base.
        Read and stop a thread with tab agent, using the ID new prints.
        list prints the columns id, name, status, provider, model, profile,
        group, lane, title and note.
        """)

    static let project = CLIGroup(
        name: "project", summary: "A project's settings, memory and files", section: .server,
        commands: [
            CLICommandSpec("project list", [""], "The server's projects", json: true) { a in
                .project(.list, json: a.json)
            },
            CLICommandSpec("project info", ["[PROJECT]", "[--project PROJECT]"],
                           "The project's goal, routing, linked repositories and files",
                           words: 0 ... 1, values: ["--project"], json: true) { a in
                guard a.optional(0) == nil || a.value("--project") == nil else {
                    throw CLIError("give the project once, as a word or with --project")
                }
                return .project(.info(project: a.optional(0) ?? a.value("--project")), json: a.json)
            },
            CLICommandSpec("project memory read", ["[--file NAME] [--project PROJECT]"],
                           "Print MEMORY.md, or a note in memory/", values: ["--file", "--project"], json: true) { a in
                .project(.memoryRead(project: a.value("--project"), file: try memoryFile(a)), json: a.json)
            },
            CLICommandSpec("project memory write", ["[--file NAME] [--project PROJECT] -- TEXT..."],
                           "Replace MEMORY.md, or a note in memory/, with TEXT",
                           values: ["--file", "--project"], json: true, literal: true) { a in
                guard let text = try message(a) else { throw CLIError("give the memory's text after --") }
                return .project(.memoryWrite(project: a.value("--project"), file: try memoryFile(a), text: text),
                                json: a.json)
            },
            CLICommandSpec("project memory append", ["[--file NAME] [--project PROJECT] -- TEXT..."],
                           "Append TEXT to MEMORY.md, or to a note in memory/",
                           values: ["--file", "--project"], json: true, literal: true) { a in
                guard let text = try message(a) else { throw CLIError("give the note after --") }
                return .project(.memoryAppend(project: a.value("--project"), file: try memoryFile(a), text: text),
                                json: a.json)
            },
            CLICommandSpec("project files", ["[--project PROJECT]"], "The files in memory/ and files/",
                           values: ["--project"], json: true) { a in
                .project(.files(project: a.value("--project")), json: a.json)
            },
        ],
        notes: """
        PROJECT defaults to the project this command runs in, including from a
        thread's worktree. memory append adds a note atomically, so threads
        writing at once don't overwrite each other; prefer it to editing
        MEMORY.md directly. --file NAME reads or writes a note in memory/
        instead of MEMORY.md. list prints the columns id, name, mode,
        repositories and goal; files prints kind, name and size.
        """)

    static let activity = CLIGroup(
        name: "activity", summary: "Agent states and unread events", section: .server,
        commands: [
            CLICommandSpec("activity list", [""], "One line per terminal with an agent or an unread event",
                           json: true) { a in
                manage(a, .activityList)
            },
            CLICommandSpec("activity ack", ["EVENT..."], "Mark events as read", words: 1 ... 1000) { a in
                manage(a, .activityAck(try a.words.map { word in
                    guard let id = UInt64(word) else { throw CLIError("event IDs are whole numbers") }
                    return id
                }))
            },
        ],
        notes: """
        list prints the columns session, repository, provider, state, event and kind;
        --json prints the server's whole activity.
        """)

    static let settings = CLIGroup(
        name: "settings", summary: "Server settings", section: .server,
        commands: [
            CLICommandSpec("settings get", [""], "Print the settings as JSON") { a in
                manage(a, .settingsGet)
            },
            CLICommandSpec("settings set", ["KEY VALUE"], "Change a setting", words: 2 ... 2) { a in
                manage(a, .settingsSet(key: a.word(0), value: a.word(1)))
            },
        ],
        notes: """
        Keys: startup-command (a command line, or default), history-budget-bytes
        (a whole number) and shell-integration (true or false).
        """)

    static let mobile = CLIGroup(
        name: "mobile", summary: "Let phones connect, and pair them", section: .server,
        commands: [
            CLICommandSpec("mobile status", [""], "Whether phones can connect, and the paired ones") { a in
                manage(a, .mobile(.status))
            },
            CLICommandSpec("mobile enable", ["[--port N]"], "Let phones connect, on port 7419 or N",
                           values: ["--port"]) { a in
                let port: UInt16? = a.value("--port") == nil ? nil : try a.number("--port", default: 0, 1024 ... .max)
                return manage(a, .mobile(.enable(port: port)))
            },
            CLICommandSpec("mobile disable", [""], "Stop phones from connecting") { a in
                manage(a, .mobile(.disable))
            },
            CLICommandSpec("mobile pair", ["[--address HOST]..."], "Show a pairing code and wait for the phone",
                           lists: ["--address"]) { a in
                let addresses = a.list("--address")
                for address in addresses {
                    do {
                        try Validation.pairingHosts([address])
                    } catch {
                        throw CLIError("--address \(address): use a DNS name or an IPv4 address, without a port")
                    }
                }
                guard addresses.count <= Limits.maxPairingHosts else {
                    throw CLIError("a pairing code holds at most \(Limits.maxPairingHosts) addresses")
                }
                return manage(a, .mobile(.pair(addresses: addresses)))
            },
            CLICommandSpec("mobile revoke", ["DEVICE"], "Unpair a device by the start of its ID",
                           words: 1 ... 1) { a in
                manage(a, .mobile(.revoke(device: a.word(0))))
            },
        ],
        notes: """
        A pairing code lists the server's own addresses. --address puts a DNS name or
        IPv4 address first, for a server phones reach by another name, such as a
        cloud server's public one; repeat it for more, up to 8 in all.
        """)

    static let server = CLIGroup(
        name: "server", summary: "Start, check, restart or stop the server", section: .server,
        commands: [
            CLICommandSpec("server start", [""], "Start the server unless it runs, and print its version as JSON") { a in
                manage(a, .server(.start))
            },
            CLICommandSpec("server status", [""], "Print the running server's version as JSON") { a in
                manage(a, .server(.status))
            },
            CLICommandSpec("server stop", ["[--force --yes]"],
                           "Stop the server when no terminal runs; --force ends them", flags: ["--force", "--yes"]) { a in
                if a.flag("--force") { try a.confirm() }
                return manage(a, .server(.stop(force: a.flag("--force"))))
            },
            CLICommandSpec("server restart", ["[--force --yes]"],
                           "Restart the server when no program or agent works, keeping terminals in their panes; --force stops running programs",
                           flags: ["--force", "--yes"]) { a in
                if a.flag("--force") { try a.confirm() }
                return manage(a, .server(.restart(force: a.flag("--force"))))
            },
        ],
        notes: """
        Every other command starts the server when it isn't running; status and stop
        never do. A restart reopens every terminal in its pane, in its folder with its
        output above a new shell, and working agents pick up where they left off.
        """)

    static let simulator = CLIGroup(
        name: "simulator", summary: "Drive the server's iOS simulators and Android emulators", section: .server,
        commands: [
            CLICommandSpec("simulator list", [""], "One line per simulator: its ID, platform, name, OS and state", json: true) { a in
                manage(a, .simulator(.list))
            },
            CLICommandSpec("simulator boot", ["SIMULATOR"], "Start a simulator", words: 1 ... 1) { a in
                manage(a, .simulator(.boot(simulator: a.word(0))))
            },
            CLICommandSpec("simulator shutdown", ["[--simulator SIMULATOR]"], "Shut a simulator down", values: ["--simulator"]) { a in
                manage(a, .simulator(.shutDown(simulator: a.value("--simulator"))))
            },
            CLICommandSpec("simulator snapshot", ["[-i] [--frames] [--simulator SIMULATOR]"],
                           "Print the screen's elements with refs such as @e3; -i keeps only those to act on",
                           values: ["--simulator"], flags: ["-i", "--frames"], json: true) { a in
                a.drive(SimulatorDrive(snapshot: SimulatorSnapshotOptions(interactiveOnly: a.flag("-i"))),
                        output: CLISimulatorOutput(frames: a.flag("--frames")))
            },
            CLICommandSpec("simulator screenshot", ["[--output FILE] [--format png|jpeg] [--quality N] [--full] [--simulator SIMULATOR]"],
                           "Save the upright screen, one pixel per point unless --full, or write it to stdout",
                           values: ["--simulator", "--output", "--format", "--quality"], flags: ["--full"]) { a in
                guard let format = SimulatorImageFormat(rawValue: a.value("--format") ?? "png") else {
                    throw CLIError("--format is png or jpeg")
                }
                let options = SimulatorScreenshotOptions(format: format, quality: try a.number("--quality", default: 80, 1 ... 100),
                                                         fullResolution: a.flag("--full"))
                return a.drive(SimulatorDrive(screenshot: options), output: CLISimulatorOutput(file: a.value("--output")))
            },
            step("tap", ["@REF|X Y|--label TEXT|--id ID [--count N] [--hold SECONDS]"],
                 "Tap an element or a point in points; --hold long-presses", words: 0 ... 2),
            step("swipe", ["X1 Y1 X2 Y2 [--duration SECONDS]"], "Drag one finger between two points", words: 4 ... 4),
            step("scroll", ["up|down|left|right [@REF|--label TEXT|--id ID] [--distance FRACTION]"],
                 "Scroll the screen, or an element, to show what is that way", words: 1 ... 2),
            step("type", ["TEXT"], "Type into the focused field", words: 1 ... 1),
            step("fill", ["@REF|--label TEXT|--id ID TEXT"], "Tap a field, select what it holds and type over it", words: 1 ... 2),
            step("key", ["NAME"], "Press a key or chord, such as return, backspace, tab, up or cmd+a", words: 1 ... 1),
            step("press", ["home|back|recents|lock"], "Press a button", words: 1 ... 1),
            step("wait-for", ["@REF|--label TEXT|--id ID [--gone] [--timeout SECONDS]"],
                 "Wait for an element to appear, or with --gone to go", words: 0 ... 1),
            step("open", ["URL"], "Open a URL, such as an app's deep link", words: 1 ... 1),
            step("launch", ["APP"], "Start an app by bundle ID or package, restarting it if it runs", words: 1 ... 1),
            step("terminate", ["APP"], "Stop an app", words: 1 ... 1),
            step("location", ["LATITUDE LONGITUDE"], "Set the simulated location", words: 2 ... 2),
            CLICommandSpec("simulator batch", ["STEP... [--settle] [--snapshot] [--simulator SIMULATOR]"],
                           "Run several steps in one call, such as \"tap @e3\" \"type hi\" \"key return\"",
                           words: 1 ... SimulatorDrive.maxSteps, values: ["--simulator"], flags: ["--settle", "--snapshot"], json: true) { a in
                let steps = try a.words.map { try SimulatorSteps.parse($0) }
                return a.drive(SimulatorDrive(steps: steps, settle: a.flag("--settle"),
                                              snapshot: a.flag("--snapshot") ? SimulatorSnapshotOptions() : nil))
            },
            CLICommandSpec("simulator install", ["PATH [--simulator SIMULATOR]"], "Install an .app or .apk from the server's disk",
                           words: 1 ... 1, values: ["--simulator"]) { a in
                a.drive([.install(path: a.word(0))])
            },
            CLICommandSpec("simulator uninstall", ["APP [--simulator SIMULATOR]"], "Remove an app", words: 1 ... 1,
                           values: ["--simulator"]) { a in
                a.drive([.uninstall(app: a.word(0))])
            },
            CLICommandSpec("simulator apps", ["[--simulator SIMULATOR]"], "List the installed apps, yours first",
                           values: ["--simulator"], json: true) { a in
                a.drive(SimulatorDrive(apps: true))
            },
            CLICommandSpec("simulator logs", ["[--app APP] [--since SECONDS] [--lines N] [--simulator SIMULATOR]"],
                           "Print recent log lines, of one app with --app", values: ["--simulator", "--app", "--since", "--lines"]) { a in
                guard let since = Double(a.value("--since") ?? "60"), since > 0, since <= 86_400 else {
                    throw CLIError("--since is seconds, up to a day")
                }
                return a.drive(SimulatorDrive(logs: SimulatorLogOptions(app: a.value("--app"), seconds: since,
                                                                        lines: try a.number("--lines", default: 200, 1 ... 10_000))))
            },
            CLICommandSpec("simulator appearance", ["dark|light [--simulator SIMULATOR]"], "Switch dark or light mode",
                           words: 1 ... 1, values: ["--simulator"]) { a in
                manage(a, .simulator(.action(simulator: a.simulator, action: .setDark(try a.choice(0, ["dark", "light"]) == "dark"))))
            },
            CLICommandSpec("simulator rotate", ["left|right [--simulator SIMULATOR]"], "Turn the simulator a quarter",
                           words: 1 ... 1, values: ["--simulator"]) { a in
                manage(a, .simulator(.action(simulator: a.simulator, action: .rotate(turns: try a.choice(0, ["left", "right"]) == "left" ? 1 : -1))))
            },
        ],
        notes: """
        Simulators belong to the server, so an agent in a terminal of another computer
        sees that computer's simulators. SIMULATOR is an ID or a name from list; without
        --simulator, commands use the only running simulator.

        snapshot prints one line per element, such as @e3 [button] "General", from the
        screen's accessibility tree. Act on refs: tap @e3, fill @e5 "Ada". A ref stays
        while its element is on screen. --settle on a step waits for the screen to stop
        changing, then prints what changed: + new, - gone, ~ changed. Points (X Y) are
        the screen's points from its top left, as in snapshot --frames and screenshots.
        iOS simulators have the home and lock buttons; Android emulators also have back
        and recents. APP is a bundle ID or an Android package.
        """)

    /// A command that runs one step, with `--settle` and `--simulator`.
    private static func step(_ verb: String, _ usage: [String], _ summary: String, words: ClosedRange<Int>) -> CLICommandSpec {
        CLICommandSpec("simulator \(verb)", usage.map { "\($0) [--settle] [--simulator SIMULATOR]" }, summary, words: words,
                       values: ["--simulator"] + SimulatorSteps.values, flags: ["--settle"] + SimulatorSteps.flags, json: true) { a in
            a.drive([try SimulatorSteps.step(verb, a.stepInput)])
        }
    }

    static let forward = CLIGroup(
        name: "forward", summary: "Reach a server's port from this computer", section: .server,
        commands: [
            CLICommandSpec("forward", ["PORT [--local-port N]"],
                           "Forward 127.0.0.1:PORT here to the server's localhost:PORT until interrupted",
                           words: 1 ... 1, values: ["--local-port"]) { a in
                guard let remote = UInt16(a.word(0)), remote > 0 else { throw CLIError("PORT is a TCP port, 1 to 65535") }
                let local: UInt16? = a.value("--local-port") == nil ? nil : try a.number("--local-port", default: 0, 1 ... .max)
                return manage(a, .forward(remote: remote, local: local ?? remote))
            },
        ],
        notes: """
        With --host, a physical phone or a Mac app on this computer reaches a server
        on another one, such as its Metro bundler. Browser and simulator panes in a
        remote tab use the server's network already.
        """)

    // MARK: App

    static let pane = CLIGroup(
        name: "pane", summary: "Add, list, focus, close, move and resize panes beside yours", section: .app,
        commands: [
            CLICommandSpec("pane new terminal", ["[SESSION] [--repo REPO] [--directory DIR] [--edge EDGE] [--beside PANE] [--share PERCENT] [--dock] [-- COMMAND...]"],
                           "Show SESSION, or start a terminal, in a new pane; prints the session ID",
                           words: 0 ... 1, values: ["--repo", "--directory"] + placementOptions,
                           flags: placementFlags, json: true,
                           literal: true, place: .app) { a in
                .pane(try placed(a, CLIPane(placement: .pane, repository: a.value("--repo"), content: try terminal(a))),
                      json: a.json)
            },
            CLICommandSpec("pane new agent", ["[--repo REPO] [--worktree NAME] [--provider PROVIDER] [--model MODEL] [--effort EFFORT] [--access ask|auto|full] [--edge EDGE] [--beside PANE] [--share PERCENT] [--dock] [-- MESSAGE...]",
                                              "--compare PROVIDER,PROVIDER... --worktree NAME [--repo REPO] [--access ask|auto|full] -- MESSAGE...",
                                              "--fork [AGENT] [--repo REPO] [--worktree NAME] [--access ask|auto|full] [--edge EDGE] [--beside PANE] [--share PERCENT] [--dock] [-- MESSAGE...]"],
                           "Start an agent conversation in a new pane, or copy one with --fork; prints its ID",
                           words: 0 ... 1, values: ["--repo", "--provider", "--worktree", "--compare"] + startOptions + placementOptions,
                           flags: ["--fork"] + placementFlags, json: true, literal: true, place: .app) { a in
                let start = try agentStart(a, worktree: true)
                if let compare = a.value("--compare") {
                    let providers = compare.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    guard providers.count >= 2, providers.count <= 6, Set(providers).count == providers.count else {
                        throw CLIError("--compare takes two to six different providers, such as claude,codex")
                    }
                    guard providers.allSatisfy(AgentProviderConfig.isValidID) else {
                        throw CLIError("--compare takes provider IDs from Settings › Agents or kinds such as claude or codex")
                    }
                    guard start.worktree != nil else { throw CLIError("--compare gives each agent a worktree; name them with --worktree") }
                    guard !a.flag("--fork"), a.value("--provider") == nil, a.value("--model") == nil, a.value("--effort") == nil,
                          a.words.isEmpty else {
                        throw CLIError("--compare chooses each agent's provider; leave out --fork, --provider, --model and --effort")
                    }
                    guard let text = try message(a) else { throw CLIError("--compare needs the message after --") }
                    var pane = try placed(a, CLIPane(placement: .pane, repository: a.value("--repo"),
                                                     content: .agent(provider: nil, message: text), start: start))
                    pane.compare = providers
                    return .pane(pane, json: a.json)
                }
                guard a.flag("--fork") else {
                    guard a.words.isEmpty else { throw a.usage }
                    return .pane(try placed(a, CLIPane(placement: .pane, repository: a.value("--repo"),
                                                       content: try agent(a), start: start)), json: a.json)
                }
                guard a.value("--provider") == nil, a.value("--model") == nil, a.value("--effort") == nil else {
                    throw CLIError("a fork keeps its provider, model and effort; leave out --provider, --model and --effort")
                }
                if let agent = a.optional(0), SessionId(string: agent) == nil { throw CLIError("an agent is named by its ID") }
                return .pane(try placed(a, CLIPane(placement: .pane, repository: a.value("--repo"),
                                                   content: .fork(agent: a.optional(0), repository: a.value("--repo"),
                                                                  message: try message(a)), start: start)), json: a.json)
            },
            CLICommandSpec("pane new browser", ["[URL] [--repo REPO] [--profile PROFILE] [--edge EDGE] [--beside PANE] [--share PERCENT] [--dock]"],
                           "Open a page in a new pane; prints the browser's ID", words: 0 ... 1,
                           values: ["--repo", "--profile"] + placementOptions, flags: placementFlags,
                           json: true, place: .app) { a in
                .pane(try placed(a, CLIPane(placement: .pane, repository: a.value("--repo"),
                                            content: .browser(url: a.optional(0), profile: a.value("--profile")))),
                      json: a.json)
            },
            CLICommandSpec("pane new simulator", ["[SIMULATOR] [--repo REPO] [--edge EDGE] [--beside PANE] [--share PERCENT] [--dock]"],
                           "Show a simulator or emulator in a new pane", words: 0 ... 1,
                           values: ["--repo"] + placementOptions, flags: placementFlags, place: .app) { a in
                .pane(try placed(a, CLIPane(placement: .pane, repository: a.value("--repo"),
                                            content: .simulator(simulator: a.optional(0)))), json: a.json)
            },
            CLICommandSpec("pane new editor", ["FILE [--line N] [--repo REPO] [--edge EDGE] [--beside PANE] [--share PERCENT] [--dock]"],
                           "Open a file in an editor pane", words: 1 ... 1,
                           values: ["--line", "--repo"] + placementOptions, flags: placementFlags, place: .app) { a in
                let line: Int? = a.value("--line") == nil ? nil : try a.number("--line", default: 1, 1 ... Int(Int32.max))
                return .pane(try placed(a, CLIPane(placement: .pane, repository: a.value("--repo"),
                                                   content: .editor(path: a.word(0), line: line))), json: a.json)
            },
            CLICommandSpec("pane new diff", ["FILE [--staged] [--repo REPO] [--edge EDGE] [--beside PANE] [--share PERCENT] [--dock]"],
                           "Show a file's uncommitted changes in a diff pane", words: 1 ... 1,
                           values: ["--repo"] + placementOptions, flags: ["--staged"] + placementFlags, place: .app) { a in
                .pane(try placed(a, CLIPane(placement: .pane, repository: a.value("--repo"),
                                            content: .diff(path: a.word(0), staged: a.flag("--staged")))), json: a.json)
            },
            CLICommandSpec("pane list", ["[--all] [--host HOST]"],
                           "The panes of your tab, or of every tab: id, kind, position, flags, title, session, repository, tab, host",
                           values: ["--host"], flags: ["--all"], json: true, place: .server) { a in
                let host = try a.value("--host").map(HostResolver.validateSelector)
                return .paneControl(AppPaneControl(.list, all: a.flag("--all"), host: host), json: a.json)
            },
            CLICommandSpec("pane focus", ["PANE"], "Show a pane and give it the keyboard", words: 1 ... 1,
                           place: .app) { a in
                .paneControl(AppPaneControl(.focus, pane: a.word(0)), json: false)
            },
            CLICommandSpec("pane close", ["PANE"], "Close a pane, as Close Pane does", words: 1 ... 1,
                           place: .app) { a in
                .paneControl(AppPaneControl(.close, pane: a.word(0)), json: false)
            },
            CLICommandSpec("pane zoom", ["[PANE] [--off]"], "Show a pane alone in its tab; --off shows the whole tab",
                           words: 0 ... 1, flags: ["--off"], place: .app) { a in
                .paneControl(AppPaneControl(.zoom, pane: a.optional(0), zoomed: !a.flag("--off")), json: false)
            },
            CLICommandSpec("pane move", ["PANE EDGE [--beside PANE]"],
                           "Move a pane to the EDGE side of yours, or of the --beside pane", words: 2 ... 2,
                           values: ["--beside"], place: .app) { a in
                .paneControl(AppPaneControl(.move, pane: a.word(0), other: a.value("--beside"),
                                            edge: try edge(a.word(1))), json: false)
            },
            CLICommandSpec("pane position", ["PANE EDGE [--share PERCENT]"],
                           "Dock a pane along a whole tab edge with a percentage share (15-85)", words: 2 ... 2,
                           values: ["--share"], place: .app) { a in
                let percent = try a.number("--share", default: 50, 15 ... 85)
                return .paneControl(AppPaneControl(.position, pane: a.word(0), edge: try edge(a.word(1)),
                                                   percent: percent), json: false)
            },
            CLICommandSpec("pane swap", ["PANE OTHER"], "Exchange the places of two panes of a tab", words: 2 ... 2,
                           place: .app) { a in
                .paneControl(AppPaneControl(.swap, pane: a.word(0), other: a.word(1)), json: false)
            },
            CLICommandSpec("pane resize", ["PANE --width PERCENT", "PANE --height PERCENT"],
                           "Give a pane a share of its tab's width or height", words: 1 ... 1,
                           values: ["--width", "--height"], place: .app) { a in
                let width = a.value("--width") != nil
                guard width != (a.value("--height") != nil) else { throw CLIError("give --width or --height") }
                let percent = try a.number(width ? "--width" : "--height", default: 50, 1 ... 100)
                return .paneControl(AppPaneControl(.resize, pane: a.word(0), percent: percent,
                                                   axis: width ? .horizontal : .vertical), json: false)
            },
            CLICommandSpec("pane equalize", ["[PANE]"], "Give every row and column of a tab equal shares",
                           words: 0 ... 1, place: .app) { a in
                .paneControl(AppPaneControl(.equalize, pane: a.optional(0)), json: false)
            },
        ],
        notes: """
        Panes open in the app on this Mac, which starts if it isn't running. A new
        pane goes beside the Tab terminal or agent this command runs in, working in
        REPO's folder when given. Elsewhere it goes into the tab of REPO, by
        default Home, where it becomes a new tab. To add a tab of its own, use
        tab tab new. EDGE is left, right (the default), up or down: the side of
        your pane, or of the --beside pane, the new one opens on.

        A project has no panes: there, pane new agent -- MESSAGE
        starts a thread instead, as tab thread new does, and other panes are
        refused.

        PANE names a pane the app shows: an ID or a unique start of one (at least
        4 characters) from pane list, the ID or name of the terminal or agent it
        shows, its exact title, or one of these words:
          self      the pane this command runs in
          focused   the pane the user last focused
          left, right, up, down   the pane on that side of yours
        A missing PANE means yours. A browser's ID is its pane's ID.

        pane list prints one line per pane of the tab this command runs in (else
        the tab on screen); --all lists every tab across this Mac and connected
        remote hosts. --host HOST filters to one host (a name or ID from
        tab host list, an SSH alias, or local), or tab --host HOST pane list
        queries that server directly. position is where the pane sits in its
        tab, such as left, top right or whole; flags are self, focused, zoomed
        and hidden (its tab isn't on screen). --json adds each pane's tab, host,
        repository folder and its share of the tab (x, y, width and height, 0 to 100).

        pane close asks the user first when a program still runs in the pane, as
        closing it ends the program. A terminal ends unless Settings detaches
        closed terminals. Closing the pane you run in (self) asks no one and
        happens just after the command returns, ending you. move and swap work
        within one tab.

        SESSION is a terminal started earlier, such as with tab session new.

        A fork keeps the conversation's transcript, provider, model, effort and
        access, and then goes on by itself; AGENT defaults to the agent this command
        runs in. It works in its source's folder, or with --repo in that
        repository's, such as a worktree, so branches don't change the same files.
        MESSAGE is the new agent's first message, such as the part of the work a
        fork takes on; without it, the agent waits for the user. Read its replies
        with tab agent.

        --worktree NAME first makes a Git worktree of the repository, on a new branch
        NAME from its HEAD, and starts the agent there. --model and --effort choose
        the new agent's model and reasoning effort (low, medium, high, xhigh, max
        or ultra, as its provider offers). --access is ask (ask every time), auto
        or full; an agent started from an agent pane gets that agent's access, and
        never more. Started by the user, a new agent has auto, which asks before
        edits and commands, unless --access says otherwise.

        SIMULATOR is an ID or a name from tab simulator list; without it, the pane shows
        the only running simulator, else the simulator picker. FILE is absolute or
        relative to the current folder, and inside the repository; --staged shows the
        changes staged for the next commit.

        Use the printed browser ID with tab browser.
        """)

    static let tab = CLIGroup(
        name: "tab", summary: "List sidebar tabs, add one to Home, or close a tab", section: .app,
        commands: [
            CLICommandSpec("tab list", ["[--host HOST]"],
                           "Sidebar tabs across this Mac and connected remote hosts: id, host, kind, repository, shown, title, sessions",
                           values: ["--host"], json: true, place: .server) { a in
                let host = try a.value("--host").map(HostResolver.validateSelector)
                return .tabList(host: host, json: a.json)
            },
            CLICommandSpec("tab new terminal", ["[--directory DIR] [-- COMMAND...]"],
                           "Start a terminal in a new tab; prints the session ID", values: ["--directory"],
                           json: true, literal: true, place: .app) { a in
                .pane(CLIPane(placement: .tab, repository: nil, content: try terminal(a)), json: a.json)
            },
            CLICommandSpec("tab new agent", ["[--provider PROVIDER] [--model MODEL] [--effort EFFORT] [--access ask|auto|full] [-- MESSAGE...]"],
                           "Start an agent conversation in a new tab; prints its ID", values: ["--provider"] + startOptions,
                           json: true, literal: true, place: .app) { a in
                .pane(CLIPane(placement: .tab, repository: nil, content: try agent(a), start: try agentStart(a, worktree: false)),
                      json: a.json)
            },
            CLICommandSpec("tab new browser", ["[URL] [--profile PROFILE]"],
                           "Open a page in a new tab; prints the browser's ID", words: 0 ... 1,
                           values: ["--profile"], json: true, place: .app) { a in
                .pane(CLIPane(placement: .tab, repository: nil,
                              content: .browser(url: a.optional(0), profile: a.value("--profile"))), json: a.json)
            },
            CLICommandSpec("tab new simulator", ["[SIMULATOR]"], "Show a simulator or emulator in a new tab",
                           words: 0 ... 1, place: .app) { a in
                .pane(CLIPane(placement: .tab, repository: nil, content: .simulator(simulator: a.optional(0))), json: a.json)
            },
            CLICommandSpec("tab close", ["TAB [--force]"], "Close a tab and its panes, as Close Tab does", words: 1 ... 1,
                           flags: ["--force"], place: .app) { a in
                .paneControl(AppPaneControl(.closeTab, pane: a.word(0), force: a.flag("--force") ? true : nil), json: false)
            },
        ],
        notes: """
        A tab is a card in the sidebar. tab list prints every tab the app shows,
        including tabs on connected remote hosts, with its tab ID, host,
        repository and session/agent IDs; --host HOST filters to one host, or
        tab --host HOST tab list queries that server directly. Tabs open in Home
        in the app on this Mac, which starts if it isn't running. To add a pane
        to an existing tab, use tab pane new.

        TAB is a tab's ID or a unique start of one from tab tab list or
        tab pane list --all, or any PANE in it as tab pane names panes, such as
        self for the tab you run in. Its panes ask the user first as tab pane close
        does, except your own.
        Closing a worktree's tab removes the worktree; its branch stays. When
        that would lose anything, such as uncommitted changes or files Git
        ignores, the command fails and says what; with the user's yes, run it
        again with --force. Agents can't force it: the user closes the card in
        Tab instead. A worktree whose folder is already gone is only forgotten. Closing your own tab happens just after the command
        returns, ending you.
        """)

    /// The options that place a new pane.
    private static let placementOptions = ["--edge", "--beside", "--share"]
    private static let placementFlags = ["--dock"]

    /// The options that choose how a new agent's conversation starts.
    private static let startOptions = ["--model", "--effort", "--access"]

    /// The reasoning efforts `--effort` takes; each provider offers some of them.
    static let efforts: [AgentReasoningEffort] = [.low, .medium, .high, .xhigh, .max, .ultra]

    /// `--model`, `--effort`, `--access` and, where a worktree may be made, `--worktree`.
    private static func agentStart(_ a: CLIArguments, worktree: Bool) throws -> CLIAgentStart {
        var start = CLIAgentStart()
        if let model = a.value("--model") {
            let trimmed = model.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, trimmed.utf8.count <= 256 else { throw CLIError("--model needs a model name") }
            start.model = trimmed
        }
        if let name = a.value("--effort") {
            guard let effort = efforts.first(where: { $0.rawValue == name.lowercased() }) else {
                throw CLIError("--effort must be \(efforts.map(\.rawValue).joined(separator: ", "))")
            }
            start.effort = effort
        }
        if let name = a.value("--access") {
            start.access = try access(name)
        }
        if worktree, let name = a.value("--worktree") {
            start.worktree = try repositoryName(name)
        }
        return start
    }

    /// An access mode as people name it: ask, auto or full.
    static func access(_ name: String) throws -> AgentAccessMode {
        switch name.lowercased() {
        case "ask": return .ask
        case "auto": return .standard
        case "full": return .fullAccess
        default: throw CLIError("--access must be ask (ask every time), auto or full (full access)")
        }
    }

    /// `pane` with the `--edge`, `--beside`, `--share` and `--dock` it was given.
    private static func placed(_ a: CLIArguments, _ pane: CLIPane) throws -> CLIPane {
        var pane = pane
        pane.edge = try a.value("--edge").map(edge)
        pane.beside = a.value("--beside")
        if a.value("--share") != nil {
            pane.share = try a.number("--share", default: 50, 15 ... 85)
        }
        pane.dock = a.flag("--dock")
        return pane
    }

    /// A side of a pane: left, right, up or down.
    static func edge(_ word: String) throws -> Direction {
        guard let edge = Direction(rawValue: word.lowercased()) else {
            throw CLIError("\(word) isn't a side of a pane; use left, right, up or down")
        }
        return edge
    }

    private static func terminal(_ a: CLIArguments) throws -> CLIPane.Content {
        let session = try a.session(before: 0)
        let command = a.literal?.joined(separator: " ")
        if let command, command.trimmingCharacters(in: .whitespaces).isEmpty {
            throw CLIError("missing command after --")
        }
        if session != nil, command != nil || a.value("--directory") != nil || a.value("--repo") != nil {
            throw CLIError("SESSION is already running; leave out --repo, --directory and the command")
        }
        return .terminal(session: session, directory: a.value("--directory"), command: command)
    }

    private static func agent(_ a: CLIArguments) throws -> CLIPane.Content {
        let provider = a.value("--provider")
        if let provider, !AgentProviderConfig.isValidID(provider) {
            throw CLIError("--provider is a provider's ID from Settings › Agents, such as claude-work, or a kind such as claude or codex")
        }
        return .agent(provider: provider, message: try message(a))
    }

    /// The first message for a new agent: the words after `--`.
    private static func threadProfile(_ a: CLIArguments) throws -> ProjectModelProfile? {
        guard let given = a.value("--profile") else { return nil }
        guard let parsed = ProjectModelProfile(rawValue: given.lowercased()) else {
            throw CLIError("--profile must be fast, balanced, deep or review")
        }
        return parsed
    }

    private static func threadProvider(_ a: CLIArguments) throws -> String? {
        let provider = a.value("--provider")
        if let provider, !AgentProviderConfig.isValidID(provider) {
            throw CLIError("--provider is a provider's ID from tab agent providers, such as claude-work, or a kind such as claude or codex")
        }
        return provider
    }

    private static func excludedProviders(_ a: CLIArguments) throws -> [String] {
        guard let raw = a.value("--exclude-provider") else { return [] }
        let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !parts.isEmpty, parts.allSatisfy(AgentProviderConfig.isValidID) else {
            throw CLIError("--exclude-provider takes one or more provider IDs or kinds, comma-separated")
        }
        return parts
    }

    /// `--file NAME`, else `MEMORY.md`.
    private static func memoryFile(_ a: CLIArguments) throws -> String {
        guard let name = a.value("--file") else { return ProjectFile.mainMemory }
        guard (try? ProjectFile.validateName(name)) != nil else {
            throw CLIError("--file is a file name in memory/, such as decisions.md")
        }
        return name
    }

    private static func message(_ a: CLIArguments) throws -> String? {
        guard let message = a.literal?.joined(separator: " ") else { return nil }
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CLIError("missing message after --")
        }
        return message
    }

    // MARK: This Mac

    static let integrations = CLIGroup(
        name: "integrations", summary: "Teach coding agents on this Mac to use tab", section: .local,
        commands: [
            CLICommandSpec("integrations status", [""], "What is installed for each coding agent", json: true,
                           place: .local) { a in
                .integrations(.status, json: a.json)
            },
            CLICommandSpec("integrations install", ["[--dir DIR]..."],
                           "Install the tab-cli skill and the hooks; --dir adds a skills folder", lists: ["--dir"],
                           json: true, place: .local) { a in
                .integrations(.install(directories: a.list("--dir")), json: a.json)
            },
            CLICommandSpec("integrations remove", [""], "Take the skill and the hooks out again", json: true,
                           place: .local) { a in
                .integrations(.remove, json: a.json)
            },
            CLICommandSpec("integrations context", [""],
                           "Print what an agent starting in a Tab terminal or agent pane is told (run by the hooks)",
                           place: .local) { _ in
                .integrations(.context, json: false)
            },
            CLICommandSpec("integrations report", ["AGENT working|blocked|idle|ended"],
                           "Tell Tab what this terminal's agent does (run by the hooks)", words: 2 ... 2,
                           place: .local) { a in
                guard let agent = CodingAgent(rawValue: a.word(0)) else { throw a.usage }
                let state: AgentState? = switch try a.choice(1, ["working", "blocked", "idle", "ended"]) {
                case "working": .working
                case "blocked": .blocked
                case "idle": .idle
                default: nil
                }
                let provider: AgentProvider = switch agent {
                case .claude: .claude
                case .codex: .codex
                case .opencode: .openCode
                case .pi: .pi
                }
                return .integrations(.report(provider: provider, state: state), json: false)
            },
        ],
        notes: """
        Coding agents are Claude Code, Codex, OpenCode and Pi. install writes the
        tab-cli skill into each one found, and into Claude Code and Codex hooks that
        run tab integrations context when a session starts and tab integrations report
        as the agent works. Codex runs a new hook only after you approve it with
        /hooks. remove keeps every other skill, hook and setting. report prints
        nothing and never fails, so a missing server doesn't disturb the agent.
        status prints the columns agent, found, skill and hook.
        """)

    static let host = CLIGroup(
        name: "host", summary: "This Mac and the remote computers Tab knows", section: .local,
        commands: [
            CLICommandSpec("host list", [""],
                           "Configured computers, their --host value, live connection state and hardware",
                           json: true, place: .local) { a in
                .host(.list, json: a.json)
            },
        ],
        notes: """
        list prints one line per computer: id, name, kind (local, tab or ssh),
        host, state and specs. Pass a Tab server's host, name or ID to
        tab --host HOST <command>. ssh hosts don't run Tab; reach them with the
        ssh command shown by --json.
        """)

    static let stdio = CLIGroup(
        name: "stdio", summary: "Join stdin and stdout to the server", section: .local,
        commands: [
            CLICommandSpec("stdio", ["[--no-start]"], "Run over SSH by Tab on another computer",
                           flags: ["--no-start"], place: .local) { a in
                .stdio(a.flag("--no-start") ? .never : .ifNeeded)
            },
        ],
        notes: "--no-start uses only a running server.",
        hidden: true)

    // MARK: Helpers

    /// Keys `session press` names: a letter, a digit or one of `namedKeys`,
    /// after any of Ctrl+, Alt+ and Shift+.
    static func key(_ name: String) throws -> KeyEvent {
        var words = name.lowercased().components(separatedBy: "+")
        let base = words.removeLast()
        var modifiers: KeyModifiers = []
        for word in words {
            switch word {
            case "ctrl", "control": modifiers.insert(.control)
            case "alt", "option": modifiers.insert(.alt)
            case "shift": modifiers.insert(.shift)
            default: throw keyUsage(name)
            }
        }
        // Keys that type something carry their text, as a keyboard's do.
        let types = modifiers.isDisjoint(with: [.control, .alt])
        if let named = namedKeys[base] {
            let space = named == "space"
            return KeyEvent(key: named, modifiers: modifiers, text: space && types ? " " : "",
                            unshiftedCodepoint: space ? 0x20 : 0)
        }
        guard base.count == 1, let scalar = base.unicodeScalars.first,
              ("a" ... "z").contains(scalar) || ("0" ... "9").contains(scalar) else { throw keyUsage(name) }
        let shiftedDigit = modifiers.contains(.shift) && ("0" ... "9").contains(scalar)
        let text = !types || shiftedDigit ? "" : modifiers.contains(.shift) ? base.uppercased() : base
        return KeyEvent(key: base, modifiers: modifiers, text: text, unshiftedCodepoint: scalar.value)
    }

    private static let namedKeys: [String: String] = [
        "enter": "enter", "return": "enter", "tab": "tab", "escape": "escape", "esc": "escape",
        "backspace": "backspace", "delete": "delete", "insert": "insert", "space": "space",
        "home": "home", "end": "end", "pageup": "page_up", "pagedown": "page_down",
        "up": "arrow_up", "down": "arrow_down", "left": "arrow_left", "right": "arrow_right",
    ].merging((1 ... 12).map { ("f\($0)", "f\($0)") }, uniquingKeysWith: { first, _ in first })

    private static func keyUsage(_ name: String) -> CLIError {
        CLIError("unknown key \(name); use a letter, a digit, Enter, Tab, Escape, Backspace, Delete, Space, Up, "
            + "Down, Left, Right, Home, End, PageUp, PageDown or F1 to F12, after any of Ctrl+, Alt+ and Shift+")
    }

    static func repositoryName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw CLIError("a name can't be empty") }
        return trimmed
    }
}
