import TabProtocol
import XCTest
@testable import TabClient

final class ArgumentTests: XCTestCase {
    private func parse(_ words: [String]) throws -> CLIInvocation {
        try CLIParser.parse(words)
    }

    private func command(_ words: [String]) throws -> CLICommand {
        try parse(words).command
    }

    private func manage(_ words: [String]) throws -> ManageInvocation {
        guard case .manage(let invocation) = try command(words) else {
            throw XCTSkip("\(words) is not a management command")
        }
        return invocation
    }

    private func action(_ words: [String]) throws -> ManageAction {
        try manage(words).action
    }

    private func assertRefused(_ words: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try parse(words), "\(words)", file: file, line: line) { error in
            XCTAssertTrue(error is CLIError, "\(words): \(error)", file: file, line: line)
        }
    }

    func testTopLevelCommands() throws {
        XCTAssertEqual(try command([]), .help(CLIHelp.root))
        XCTAssertEqual(try command(["--help"]), .help(CLIHelp.root))
        XCTAssertEqual(try command(["-h"]), .help(CLIHelp.root))
        XCTAssertEqual(try command(["help"]), .help(CLIHelp.root))
        XCTAssertEqual(try command(["help", "session"]), .help(CLIHelp.group(CLICommands.session)))
        XCTAssertEqual(try command(["--version"]), .version)
        XCTAssertEqual(try command(["--build-info"]), .buildInfo)
        XCTAssertEqual(try command(["stdio"]), .stdio(.ifNeeded))
        XCTAssertEqual(try command(["stdio", "--no-start"]), .stdio(.never))
        XCTAssertEqual(try command(["~/code/app"]), .open("~/code/app"))
        XCTAssertEqual(try command(["./server"]), .open("./server"))
        XCTAssertEqual(try command(["--askpass", "dev@box's", "password:"]), .askpass("dev@box's password:"))
        for words in [["help", "nothing"], ["help", "session", "attach"], ["stdio", "--start"], ["--version", "extra"],
                      ["-x"], ["frobnicate", "it"]] {
            assertRefused(words)
        }
    }

    func testHelpComesFromEveryCommandAndGroup() throws {
        for group in CLICommands.groups {
            let help = CLIHelp.group(group)
            XCTAssertEqual(try command([group.name, "--help"]), .help(help), group.name)
            XCTAssertEqual(try command(["help", group.name]), .help(help), group.name)
            for spec in group.commands {
                let text = CLIHelp.command(spec, in: group)
                XCTAssertEqual(try command(spec.path + ["--help"]), .help(text), spec.name)
                XCTAssertEqual(try command(spec.path + ["-h", "--yes"]), .help(text), spec.name)
                XCTAssertEqual(try command(["help"] + spec.path), .help(text), spec.name)
                XCTAssertTrue(help.contains("  \(spec.name)"), spec.name)
            }
            if !group.hidden { XCTAssertTrue(CLIHelp.root.contains("  \(group.name) "), group.name) }
        }
        // A group, or a command missing its words, prints help rather than failing.
        XCTAssertEqual(try command(["session"]), .help(CLIHelp.group(CLICommands.session)))
        XCTAssertEqual(try command(["pane", "new"]), .help(CLIHelp.group(CLICommands.pane)))
        XCTAssertEqual(try command(["git"]), .help(CLIHelp.command(CLICommands.git.commands[0], in: CLICommands.git)))
        XCTAssertFalse(CLIHelp.root.contains("stdio"))
    }

    func testErrorsNameTheCommand() {
        for (words, message) in [
            (["session", "frob"], "unknown command tab session frob; run tab session --help"),
            (["pane", "new", "window"], "unknown command tab pane new window; run tab pane --help"),
            (["session", "send", "1a2b", "two", "three"], "usage: tab session send [SESSION] TEXT"),
            (["session", "list", "--json", "--json"], "--json given twice"),
            (["session", "list", "--verbose"],
             "unknown option --verbose for tab session list; put -- before words that start with a dash"),
            (["session", "send", "--json", "hi"],
             "unknown option --json for tab session send; put -- before words that start with a dash"),
            (["repo", "remove", "App"], "tab repo remove ends terminals or deletes data; pass --yes to confirm"),
        ] {
            XCTAssertThrowsError(try parse(words), "\(words)") { error in
                XCTAssertEqual((error as? CLIError)?.message, message)
            }
        }
    }

    func testHostComesFirstAndOnlyWithServerCommands() throws {
        let invocation = try parse(["--host", "dev@box", "session", "list"])
        XCTAssertEqual(invocation.host, "dev@box")
        XCTAssertEqual(invocation.command, .manage(ManageInvocation(json: false, action: .session(.list(repository: nil,
                                                                                                         all: false)))))
        XCTAssertEqual(try parse(["--host", "ssh://dev@box:2222", "mobile", "status"]).command,
                       .manage(ManageInvocation(json: false, action: .mobile(.status))))
        XCTAssertEqual(try parse(["--host", "box", "server", "status"]).host, "box")
        // Configured host display names may contain spaces; HostResolver rejects unknown names with spaces.
        XCTAssertEqual(try parse(["--host", "MacBook Air M2", "agent", "list"]).host, "MacBook Air M2")
        // Read-only listing commands accept leading or trailing --host, but not both.
        XCTAssertEqual(try parse(["--host", "box", "pane", "list", "--all"]).command,
                       .paneControl(AppPaneControl(.list, all: true), json: false))
        XCTAssertEqual(try parse(["pane", "list", "--all", "--host", "MacBook Air M2", "--json"]).command,
                       .paneControl(AppPaneControl(.list, all: true, host: "MacBook Air M2"), json: true))
        XCTAssertEqual(try parse(["tab", "list", "--host", "box", "--json"]).command,
                       .tabList(host: "box", json: true))
        XCTAssertEqual(try parse(["--host", "box", "tab", "list"]).command,
                       .tabList(host: nil, json: false))
        XCTAssertEqual(try parse(["host", "list", "--json"]).command, .host(.list, json: true))
        for words in [
            ["--host"], ["--host", "box"], ["--host", "box", "--host", "other", "repo", "list"],
            ["--host", "box", "pane", "list", "--host", "other"],
            ["--host", "box", "tab", "list", "--host", "other"],
            ["--host", "box", "host", "list"],
            ["--host", "box", "browser", "list"], ["--host", "box", "pane", "new", "terminal"],
            ["--host", "box", "tab", "new", "agent"], ["--host", "box", "integrations", "install"],
            ["--host", "box", "stdio"], ["--host", "box", "--help"], ["--host", "box", "/tmp"],
            ["--host", "-oProxyCommand=evil", "repo", "list"], ["--host", "   ", "repo", "list"],
            ["repo", "list", "--host", "box"],
        ] {
            assertRefused(words)
        }
        XCTAssertThrowsError(try parse(["--host", "box", "pane", "new", "agent"])) { error in
            XCTAssertEqual((error as? CLIError)?.message, "tab pane new agent works in the app on this Mac, so it can't take --host")
        }
    }

    func testOptionsGoAnywhereAndJSONOnlyWherePrinted() throws {
        XCTAssertEqual(try manage(["repo", "list", "--json"]), ManageInvocation(json: true, action: .repository(.list)))
        XCTAssertEqual(try manage(["repo", "remove", "--yes", "App"]),
                       ManageInvocation(json: false, action: .repository(.remove(repository: "App"))))
        XCTAssertEqual(try manage(["exec", "--json", "App", "--timeout", "1", "--", "ls", "--all"]),
                       ManageInvocation(json: true, action: .exec(repository: "App", argv: ["ls", "--all"], timeoutMs: 1000)))
        XCTAssertEqual(try action(["session", "stop", "--yes"]), .session(.stop(session: nil)))
        for words in [
            ["repo", "rename", "App", "Web", "--json"], ["session", "remove"], ["worktree", "remove", "feature"],
            ["server", "stop", "--force"], ["settings", "get", "--json", "--json"],
        ] {
            assertRefused(words)
        }
    }

    func testServerRepositorySettingsActivityGitFilesExec() throws {
        XCTAssertEqual(try action(["server", "start"]), .server(.start))
        XCTAssertEqual(try action(["server", "status"]), .server(.status))
        XCTAssertEqual(try action(["server", "stop"]), .server(.stop(force: false)))
        XCTAssertEqual(try action(["server", "stop", "--force", "--yes"]), .server(.stop(force: true)))
        XCTAssertEqual(try action(["server", "restart"]), .server(.restart(force: false)))
        XCTAssertEqual(try action(["server", "restart", "--force", "--yes"]), .server(.restart(force: true)))
        XCTAssertEqual(try action(["repo", "new", ".", "--create", "--reuse"]),
                       .repository(.new(directory: ".", name: nil, create: true, reuse: true)))
        XCTAssertEqual(try action(["repo", "new", "/srv/app", "--name", " App "]),
                       .repository(.new(directory: "/srv/app", name: "App", create: false, reuse: false)))
        XCTAssertEqual(try action(["repo", "rename", "App", "Web"]), .repository(.rename(repository: "App", name: "Web")))
        XCTAssertEqual(try action(["settings", "get"]), .settingsGet)
        XCTAssertEqual(try action(["settings", "set", "shell-integration", "false"]),
                       .settingsSet(key: "shell-integration", value: "false"))
        XCTAssertEqual(try action(["activity", "list"]), .activityList)
        XCTAssertEqual(try action(["activity", "ack", "3", "18446744073709551614"]),
                       .activityAck([3, 18_446_744_073_709_551_614]))
        XCTAssertEqual(try action(["git", "Home", ##"{"type":"summary"}"##]),
                       .git(repository: "Home", action: ##"{"type":"summary"}"##))
        XCTAssertEqual(try action(["files", "App", ##"{"type":"list","path":""}"##]),
                       .files(repository: "App", action: ##"{"type":"list","path":""}"##))
        XCTAssertEqual(try action(["exec", "App", "--timeout", "0.5", "--", "ls", "-la"]),
                       .exec(repository: "App", argv: ["ls", "-la"], timeoutMs: 500))
        XCTAssertEqual(try action(["exec", "App", "--", "true"]), .exec(repository: "App", argv: ["true"], timeoutMs: 30000))
        for words in [
            ["server", "restart", "now"], ["server", "stop", "now"], ["repo", "new", "a", "b"], ["repo", "new", ".", "--name"],
            ["repo", "rename", "App", " "], ["settings", "set", "x"], ["activity", "ack", "one"], ["git", "Home"],
            ["exec", "App", "ls"], ["exec", "App", "--"], ["exec", "App", "--timeout", "301", "--", "ls"],
        ] {
            assertRefused(words)
        }
    }

    func testAgentCommandsReadWaitForAndMessageAnAgent() throws {
        XCTAssertEqual(try action(["agent", "read", "wispy-cedar"]), .agent(.read(agent: "wispy-cedar", all: false)))
        XCTAssertEqual(try action(["agent", "read", "abcd", "--all", "--json"]), .agent(.read(agent: "abcd", all: true)))
        XCTAssertEqual(try action(["agent", "wait", "abcd"]), .agent(.wait(agent: "abcd", timeoutMs: 600_000)))
        XCTAssertEqual(try action(["agent", "wait", "abcd", "--timeout", "5"]), .agent(.wait(agent: "abcd", timeoutMs: 5000)))
        XCTAssertEqual(try action(["--host", "me@mini", "agent", "send", "abcd", "Clean the links"]),
                       .agent(.send(agent: "abcd", text: "Clean the links")))
        for words in [
            ["agent", "read", "a", "b"], ["agent", "send", "abcd", " "],
            ["agent", "wait", "abcd", "--timeout", "3601"], ["agent", "list", "abcd"],
            ["agent", "stop", "a", "b"],
        ] {
            assertRefused(words)
        }
    }

    func testAgentCommandsListAndStopTheAgentsAnAgentStarted() throws {
        XCTAssertEqual(try action(["agent", "list"]), .agent(.list(children: false)))
        XCTAssertEqual(try action(["agent", "list", "--children", "--json"]), .agent(.list(children: true)))
        // Stopping reaches the agents it started unless --only says otherwise.
        XCTAssertEqual(try action(["agent", "stop", "wispy-cedar"]), .agent(.stop(agent: "wispy-cedar", only: false)))
        XCTAssertEqual(try action(["agent", "stop", "abcd", "--only"]), .agent(.stop(agent: "abcd", only: true)))
        XCTAssertEqual(try action(["agent", "providers", "--json"]), .agent(.providers))
        assertRefused(["agent", "providers", "claude"])
    }

    func testNewAgentsChooseTheirModelEffortAccessAndWorktree() throws {
        func pane(_ words: [String]) throws -> CLIPane {
            guard case .pane(let pane, _) = try command(words) else { throw CLIError("\(words) is not a pane") }
            return pane
        }
        XCTAssertEqual(try pane(["pane", "new", "agent", "--worktree", "api-cache", "--model", "sonnet", "--effort", "HIGH",
                                 "--access", "auto", "--", "Cache", "the", "query"]),
                       CLIPane(placement: .pane, repository: nil, content: .agent(provider: nil, message: "Cache the query"),
                               start: CLIAgentStart(model: "sonnet", effort: .high, access: .standard, worktree: "api-cache")))
        XCTAssertEqual(try pane(["pane", "new", "agent", "--fork", "--worktree", "try-it", "--access", "ask"]),
                       CLIPane(placement: .pane, repository: nil, content: .fork(agent: nil, repository: nil, message: nil),
                               start: CLIAgentStart(access: .ask, worktree: "try-it")))
        XCTAssertEqual(try pane(["tab", "new", "agent", "--access", "full", "--effort", "low"]),
                       CLIPane(placement: .tab, repository: nil, content: .agent(provider: nil, message: nil),
                               start: CLIAgentStart(effort: .low, access: .fullAccess)))
        XCTAssertNil(CLIAgentStart(worktree: "only-a-folder").options, "A worktree alone asks the server for nothing new")
        XCTAssertEqual(CLIAgentStart(model: "m", access: .ask).options, AgentStartOptions(model: "m", accessMode: .ask))
        for words in [
            ["pane", "new", "agent", "--access", "everything"], ["pane", "new", "agent", "--effort", "extreme"],
            ["pane", "new", "agent", "--model", " "], ["pane", "new", "agent", "--worktree", " "],
            // A fork keeps its model and effort.
            ["pane", "new", "agent", "--fork", "--model", "other"], ["pane", "new", "agent", "--fork", "--effort", "low"],
            // A tab opens in Home, which has no worktrees.
            ["tab", "new", "agent", "--worktree", "x"],
        ] {
            assertRefused(words)
        }
        XCTAssertEqual(AgentAccessMode.allCases.map(\.cliName), ["auto", "ask", "full"])

        // One prompt to several providers, each in a worktree of its own.
        let compared = try pane(["pane", "new", "agent", "--compare", "claude, codex", "--worktree", "cache", "--", "Cache", "it"])
        XCTAssertEqual(compared.compare, ["claude", "codex"])
        XCTAssertEqual(compared.content, .agent(provider: nil, message: "Cache it"))
        XCTAssertEqual(compared.start.worktree, "cache")
        for words in [
            ["pane", "new", "agent", "--compare", "claude", "--worktree", "w", "--", "go"],
            ["pane", "new", "agent", "--compare", "claude,claude", "--worktree", "w", "--", "go"],
            ["pane", "new", "agent", "--compare", "claude,codex", "--", "go"],
            ["pane", "new", "agent", "--compare", "claude,codex", "--worktree", "w"],
            ["pane", "new", "agent", "--compare", "claude,codex", "--worktree", "w", "--model", "x", "--", "go"],
        ] {
            assertRefused(words)
        }
    }

    func testSessionCommandsDefaultToTheCallingTerminal() throws {
        let id = SessionId().description
        XCTAssertEqual(try action(["session", "send", "hello"]), .session(.send(session: nil, text: "hello")))
        XCTAssertEqual(try action(["session", "send", id, "hello"]), .session(.send(session: id, text: "hello")))
        XCTAssertEqual(try action(["session", "send", "1a2b", "--", "--literal"]),
                       .session(.send(session: "1a2b", text: "--literal")))
        XCTAssertEqual(try action(["session", "press", "Ctrl+C"]),
                       .session(.press(session: nil, key: KeyEvent(key: "c", modifiers: .control,
                                                                    unshiftedCodepoint: 0x63))))
        XCTAssertEqual(try action(["session", "press", id, "enter"]),
                       .session(.press(session: id, key: KeyEvent(key: "enter"))))
        // Keys for menus and editors: arrows, modified keys, and keys that type.
        XCTAssertEqual(try CLICommands.key("Up"), KeyEvent(key: "arrow_up"))
        XCTAssertEqual(try CLICommands.key("Shift+Tab"), KeyEvent(key: "tab", modifiers: .shift))
        XCTAssertEqual(try CLICommands.key("PageDown"), KeyEvent(key: "page_down"))
        XCTAssertEqual(try CLICommands.key("F5"), KeyEvent(key: "f5"))
        XCTAssertEqual(try CLICommands.key("Space"), KeyEvent(key: "space", text: " ", unshiftedCodepoint: 0x20))
        XCTAssertEqual(try CLICommands.key("y"), KeyEvent(key: "y", text: "y", unshiftedCodepoint: 0x79))
        XCTAssertEqual(try CLICommands.key("Shift+Y"), KeyEvent(key: "y", modifiers: .shift, text: "Y",
                                                                unshiftedCodepoint: 0x79))
        XCTAssertEqual(try CLICommands.key("Ctrl+Alt+R"), KeyEvent(key: "r", modifiers: [.control, .alt],
                                                                   unshiftedCodepoint: 0x72))
        for key in ["F99", "Hyper+A", "ab", "Ctrl+", "+"] { XCTAssertThrowsError(try CLICommands.key(key), key) }
        XCTAssertEqual(try action(["session", "read", "--lines", "10", "--saved"]),
                       .session(.read(session: nil, lines: 10, saved: true)))
        XCTAssertEqual(try action(["session", "read", id]), .session(.read(session: id, lines: 50, saved: false)))
        XCTAssertEqual(try action(["session", "history", id, "--before", "18446744073709551615", "--limit", "500"]),
                       .session(.history(session: id, before: .max, limit: 500, saved: false)))
        XCTAssertEqual(try action(["session", "search", id, "error"]),
                       try action(["session", "search", id, "error", "--limit", "100"]))
        XCTAssertEqual(try action(["session", "search", "error", "--ignore-case", "--saved"]),
                       .session(.search(session: nil, query: "error", before: 0, limit: 100, ignoreCase: true,
                                        saved: true)))
        XCTAssertEqual(try action(["session", "wait", id, "--text", "ready", "--ignore-case"]),
                       .session(.wait(session: id, until: .text("ready", ignoreCase: true), timeoutMs: 30000)))
        XCTAssertEqual(try action(["session", "wait", "--text", "--done"]),
                       .session(.wait(session: nil, until: .text("--done", ignoreCase: false), timeoutMs: 30000)))
        XCTAssertEqual(try action(["session", "wait", "--exit", "--timeout", "2.5"]),
                       .session(.wait(session: nil, until: .exit, timeoutMs: 2500)))
        XCTAssertEqual(try action(["session", "list", "--all", "--repo", "App"]),
                       .session(.list(repository: "App", all: true)))
        XCTAssertEqual(try action(["session", "events", "wispy-cedar"]), .session(.events(session: "wispy-cedar")))
        XCTAssertEqual(try action(["session", "remove", id, "--yes"]), .session(.remove(session: id)))
    }

    func testSessionNewTypesTheWordsAfterTheSeparator() throws {
        XCTAssertEqual(try action(["session", "new", "--rows", "30", "--", "npm", "run", "dev --watch"]),
                       .session(.new(repository: nil, directory: nil, size: Size(cols: 80, rows: 30),
                                     command: "npm run dev --watch")))
        XCTAssertEqual(try action(["session", "new", "--repo", "Home"]),
                       .session(.new(repository: "Home", directory: nil, size: Size(cols: 80, rows: 24), command: nil)))
        XCTAssertEqual(try action(["session", "new", "--repo", "App", "--directory", "./api", "--cols", "120"]),
                       .session(.new(repository: "App", directory: "./api", size: Size(cols: 120, rows: 24), command: nil)))
        XCTAssertEqual(try action(["session", "new", "--notify", "--queue", "tests", "--timeout", "60", "--", "make"]),
                       .session(.new(repository: nil, directory: nil, size: Size(cols: 160, rows: 50), command: "make",
                                     report: SessionReport(timeout: 60, queue: "tests"))))
        for words in [
            ["session", "new", "--notify"], ["session", "new", "--queue", "a", "--", "make"],
            ["session", "new", "--timeout", "9", "--", "make"], ["session", "new", "--notify", "--timeout", "0", "--", "make"],
            ["session", "new", "Home"], ["session", "new", "--"], ["session", "new", "--cols", "0"],
            ["session", "new", "--rows", "1025"],
        ] {
            assertRefused(words)
        }
    }

    func testInvalidSessionArgumentsAreRefused() {
        for words in [
            ["session", "send", "0", "text"], ["session", "send", "1", "two", "three"],
            ["session", "read", "abcd", "--lines", "no"], ["session", "read", "--lines", "0"],
            ["session", "press", "abcd", "F99"], ["session", "history", "abcd", "--limit", "501"],
            ["session", "wait", "abcd"], ["session", "wait", "--text", "a", "--exit"],
            ["session", "wait", "--exit", "--ignore-case"], ["session", "wait", "--exit", "--timeout", "3601"],
            ["session", "wait", "--exit", "--timeout", "0"], ["session", "wait", "--exit", "--timeout-ms", "5"],
            ["session", "search", "abcd", String(repeating: "x", count: 257)], ["session", "search", "abcd", ""],
            ["session", "attach"], ["session", "send", "not-hex!", "x"], ["session", "events", "a", "b"],
        ] {
            assertRefused(words)
        }
    }

    func testPanesAndTabsShowWhatTheyStart() throws {
        let id = SessionId().description
        func pane(_ words: [String]) throws -> CLIPane {
            guard case .pane(let pane, _) = try command(words) else { throw CLIError("\(words) is not a pane") }
            return pane
        }
        XCTAssertEqual(try pane(["pane", "new", "terminal", "--", "npm", "run", "dev"]),
                       CLIPane(placement: .pane, repository: nil,
                               content: .terminal(session: nil, directory: nil, command: "npm run dev")))
        XCTAssertEqual(try pane(["pane", "new", "terminal", "wispy-cedar"]),
                       CLIPane(placement: .pane, repository: nil,
                               content: .terminal(session: "wispy-cedar", directory: nil, command: nil)))
        XCTAssertEqual(try pane(["pane", "new", "terminal", "--repo", "App", "--directory", "api"]),
                       CLIPane(placement: .pane, repository: "App",
                               content: .terminal(session: nil, directory: "api", command: nil)))
        XCTAssertEqual(try pane(["pane", "new", "agent"]),
                       CLIPane(placement: .pane, repository: nil, content: .agent(provider: nil, message: nil)))
        XCTAssertEqual(try pane(["pane", "new", "agent", "--repo", "App", "--provider", "codex"]),
                       CLIPane(placement: .pane, repository: "App", content: .agent(provider: "codex", message: nil)))
        XCTAssertEqual(try pane(["pane", "new", "agent", "--fork"]),
                       CLIPane(placement: .pane, repository: nil, content: .fork(agent: nil, repository: nil, message: nil)))
        XCTAssertEqual(try pane(["pane", "new", "agent", "--fork", id]),
                       CLIPane(placement: .pane, repository: nil, content: .fork(agent: id, repository: nil, message: nil)))
        // Branches start on their own part of the work.
        XCTAssertEqual(try pane(["pane", "new", "agent", "--fork", "--", "Show", "the", "first", "draft"]),
                       CLIPane(placement: .pane, repository: nil, content: .fork(agent: nil, repository: nil, message: "Show the first draft")))
        XCTAssertEqual(try pane(["pane", "new", "agent", "--fork", id, "--", "Go on"]),
                       CLIPane(placement: .pane, repository: nil, content: .fork(agent: id, repository: nil, message: "Go on")))
        // A branch that changes files works in a worktree of its own.
        XCTAssertEqual(try pane(["pane", "new", "agent", "--fork", "--repo", "app-login", "--", "Try it"]),
                       CLIPane(placement: .pane, repository: "app-login",
                               content: .fork(agent: nil, repository: "app-login", message: "Try it")))
        XCTAssertEqual(try pane(["pane", "new", "simulator", "iPhone 17"]),
                       CLIPane(placement: .pane, repository: nil, content: .simulator(simulator: "iPhone 17")))
        XCTAssertEqual(try pane(["tab", "new", "simulator"]),
                       CLIPane(placement: .tab, repository: nil, content: .simulator(simulator: nil)))
        XCTAssertEqual(try pane(["pane", "new", "editor", "Sources/a.swift", "--line", "42"]),
                       CLIPane(placement: .pane, repository: nil, content: .editor(path: "Sources/a.swift", line: 42)))
        XCTAssertEqual(try pane(["pane", "new", "diff", "README.md", "--staged", "--repo", "App"]),
                       CLIPane(placement: .pane, repository: "App", content: .diff(path: "README.md", staged: true)))
        XCTAssertEqual(try pane(["pane", "new", "agent", "--", "Review the PR"]),
                       CLIPane(placement: .pane, repository: nil, content: .agent(provider: nil, message: "Review the PR")))
        XCTAssertEqual(try pane(["tab", "new", "agent", "--", "Plan the release"]),
                       CLIPane(placement: .tab, repository: nil, content: .agent(provider: nil, message: "Plan the release")))
        XCTAssertEqual(try pane(["pane", "new", "browser", "a.test", "--repo", "App", "--profile", "Work"]),
                       CLIPane(placement: .pane, repository: "App", content: .browser(url: "a.test", profile: "Work")))
        XCTAssertEqual(try pane(["tab", "new", "terminal", "--directory", "/tmp"]),
                       CLIPane(placement: .tab, repository: nil, content: .terminal(session: nil, directory: "/tmp",
                                                                                    command: nil)))
        XCTAssertEqual(try pane(["tab", "new", "agent", "--provider", "codex"]),
                       CLIPane(placement: .tab, repository: nil, content: .agent(provider: "codex", message: nil)))
        XCTAssertEqual(try pane(["tab", "new", "browser"]),
                       CLIPane(placement: .tab, repository: nil, content: .browser(url: nil, profile: nil)))
        XCTAssertEqual(try command(["pane", "new", "agent", "--json"]),
                       .pane(CLIPane(placement: .pane, repository: nil, content: .agent(provider: nil, message: nil)), json: true))
        for words in [
            ["pane", "new", "agent", "--provider", "work account"], ["pane", "new", "agent", "--provider", ""], ["pane", "new", "agent", "App"],
            ["pane", "new", "agent", "--fork", "wispy-cedar"], ["pane", "new", "agent", "--fork", "--provider", "codex"],
            ["pane", "new", "editor", "a", "--line", "0"], ["pane", "new", "diff", "a", "b"],
            ["tab", "new", "editor", "a"], ["pane", "new", "simulator", "a", "b"],
            ["pane", "new", "terminal", "a", "b"], ["pane", "new", "terminal", id, "--", "ls"],
            ["pane", "new", "browser", "a.test", "b.test"], ["tab", "new", "terminal", id],
            ["tab", "new", "agent", "--fork"], ["tab", "new", "browser", "--repo", "App"],
            ["pane", "new", "agent", "--fork", "--", " "], ["pane", "new", "agent", "--"],
        ] {
            assertRefused(words)
        }
    }

    /// "Put the tests below" and "close the one on the right" are commands of
    /// their own, with panes named however the app reads them.
    func testPanesOpenOnAnEdgeAndArePlacedListedAndClosed() throws {
        func pane(_ words: [String]) throws -> CLIPane {
            guard case .pane(let pane, _) = try command(words) else { throw CLIError("\(words) is not a pane") }
            return pane
        }
        func control(_ words: [String]) throws -> AppPaneControl {
            guard case .paneControl(let control, _) = try command(words) else { throw CLIError("\(words) is not a control") }
            return control
        }
        XCTAssertEqual(try pane(["pane", "new", "terminal", "--edge", "down", "--", "npm", "test"]),
                       CLIPane(placement: .pane, repository: nil,
                               content: .terminal(session: nil, directory: nil, command: "npm test"), edge: .down))
        XCTAssertEqual(try pane(["pane", "new", "browser", "a.test", "--beside", "9a2e", "--edge", "Up"]),
                       CLIPane(placement: .pane, repository: nil, content: .browser(url: "a.test", profile: nil),
                               edge: .up, beside: "9a2e"))
        XCTAssertEqual(try pane(["pane", "new", "agent", "--fork", "--edge", "left", "--", "Try"]).edge, .left)
        XCTAssertEqual(try pane(["pane", "new", "editor", "a.swift", "--beside", "left"]).beside, "left")
        XCTAssertEqual(try pane(["pane", "new", "simulator", "--edge", "right"]).edge, .right)
        XCTAssertEqual(try pane(["pane", "new", "diff", "a.swift", "--edge", "down"]).edge, .down)
        let dockedBrowser = try pane(["pane", "new", "browser", "http://localhost:4321", "--edge", "up", "--share", "62", "--dock"])
        XCTAssertEqual(dockedBrowser.edge, .up)
        XCTAssertEqual(dockedBrowser.share, 62)
        XCTAssertTrue(dockedBrowser.dock)

        XCTAssertEqual(try command(["pane", "list", "--all", "--json"]),
                       .paneControl(AppPaneControl(.list, all: true), json: true))
        XCTAssertEqual(try control(["pane", "list"]), AppPaneControl(.list, all: false))
        XCTAssertEqual(try control(["pane", "focus", "right"]), AppPaneControl(.focus, pane: "right"))
        XCTAssertEqual(try control(["pane", "close", "wispy-cedar"]), AppPaneControl(.close, pane: "wispy-cedar"))
        XCTAssertEqual(try control(["tab", "close", "self"]), AppPaneControl(.closeTab, pane: "self"))
        XCTAssertEqual(try control(["tab", "close", "self", "--force"]), AppPaneControl(.closeTab, pane: "self", force: true))
        XCTAssertEqual(try control(["pane", "zoom"]), AppPaneControl(.zoom, zoomed: true))
        XCTAssertEqual(try control(["pane", "zoom", "9a2e", "--off"]), AppPaneControl(.zoom, pane: "9a2e", zoomed: false))
        XCTAssertEqual(try control(["pane", "move", "9a2e", "down", "--beside", "self"]),
                       AppPaneControl(.move, pane: "9a2e", other: "self", edge: .down))
        XCTAssertEqual(try control(["pane", "position", "9a2e", "up", "--share", "65"]),
                       AppPaneControl(.position, pane: "9a2e", edge: .up, percent: 65))
        XCTAssertEqual(try control(["pane", "swap", "left", "right"]), AppPaneControl(.swap, pane: "left", other: "right"))
        XCTAssertEqual(try control(["pane", "resize", "self", "--width", "60"]),
                       AppPaneControl(.resize, pane: "self", percent: 60, axis: .horizontal))
        XCTAssertEqual(try control(["pane", "resize", "9a2e", "--height", "30"]),
                       AppPaneControl(.resize, pane: "9a2e", percent: 30, axis: .vertical))
        XCTAssertEqual(try control(["pane", "equalize"]), AppPaneControl(.equalize))
        for words in [
            ["pane", "new", "terminal", "--edge", "below"], ["tab", "new", "terminal", "--edge", "down"],
            ["pane", "focus", "a", "b"], ["pane", "move", "a"], ["pane", "move", "a", "sideways"],
            ["pane", "swap", "a"], ["pane", "resize", "a"], ["pane", "resize", "a", "--width", "50", "--height", "50"],
            ["pane", "resize", "a", "--width", "0"], ["pane", "resize", "a", "--width", "101"],
            ["pane", "zoom", "a", "b"], ["pane", "close", "a", "--json"],
        ] {
            assertRefused(words)
        }
        XCTAssertThrowsError(try parse(["--host", "box", "pane", "focus", "right"]))
        XCTAssertEqual(try parse(["--host", "box", "pane", "list"]).command,
                       .paneControl(AppPaneControl(.list, all: false), json: false))
    }

    func testWorktreeCommands() throws {
        XCTAssertEqual(try action(["worktree", "new", "App", "login"]),
                       .worktree(.new(repository: "App", name: "login", branch: "login", base: .defaultBranch, directory: nil)))
        XCTAssertEqual(try action(["worktree", "new", "App", "login", "--base", "main"]),
                       .worktree(.new(repository: "App", name: "login", branch: "login", base: .ref("main"), directory: nil)))
        XCTAssertEqual(try action(["worktree", "new", "App", "fix", "--branch", "fix/x", "--existing",
                                   "--directory", "/tmp/fix"]),
                       .worktree(.new(repository: "App", name: "fix", branch: "fix/x", base: .existing, directory: "/tmp/fix")))
        XCTAssertEqual(try action(["worktree", "new", "App", "--pr", "#12"]),
                       .worktree(.pullRequest(repository: "App", number: 12, name: nil, directory: nil)))
        XCTAssertEqual(try action(["worktree", "new", "App", "review", "--pr", "12"]),
                       .worktree(.pullRequest(repository: "App", number: 12, name: "review", directory: nil)))
        XCTAssertEqual(try action(["worktree", "remove", "login", "--yes", "--force"]),
                       .worktree(.remove(worktree: "login", force: true)))
        XCTAssertEqual(try action(["worktree", "list", "App"]), .worktree(.list(repository: "App")))
        XCTAssertEqual(try action(["worktree", "register", "App", "/srv/w"]),
                       .worktree(.register(repository: "App", directory: "/srv/w")))
        for words in [
            ["worktree", "new", "Home", "w", "--branch", "x", "--base", "main", "--existing"],
            ["worktree", "new", "Home", " "], ["worktree", "new", "Home"], ["worktree", "new", "Home", "--pr", "0"],
            ["worktree", "new", "Home", "--pr", "twelve"], ["worktree", "new", "Home", "--pr", "1", "--base", "main"],
            ["worktree", "new", "Home", "w", "--hooks"], ["worktree", "remove", "w", "--yes", "--hooks"],
        ] {
            assertRefused(words)
        }
    }

    func testMobileCommands() throws {
        XCTAssertEqual(try action(["mobile", "status"]), .mobile(.status))
        XCTAssertEqual(try action(["mobile", "enable"]), .mobile(.enable(port: nil)))
        XCTAssertEqual(try action(["mobile", "enable", "--port", "8000"]), .mobile(.enable(port: 8000)))
        XCTAssertEqual(try action(["mobile", "disable"]), .mobile(.disable))
        XCTAssertEqual(try action(["mobile", "pair"]), .mobile(.pair(addresses: [])))
        XCTAssertEqual(try action(["mobile", "pair", "--address", "box.example.com", "--address", "10.0.0.4"]),
                       .mobile(.pair(addresses: ["box.example.com", "10.0.0.4"])))
        XCTAssertEqual(try action(["mobile", "revoke", "1a2b"]), .mobile(.revoke(device: "1a2b")))
        var tooMany = ["mobile", "pair"]
        for index in 0 ... Limits.maxPairingHosts { tooMany += ["--address", "h\(index).example"] }
        for words in [
            ["mobile", "enable", "--port", "80"], ["mobile", "enable", "--port", "x"], ["mobile", "pair", "--address"],
            ["mobile", "pair", "--address", "box:22"], ["mobile", "sleep"], tooMany,
        ] {
            assertRefused(words)
        }
    }

    func testIntegrationsCommands() throws {
        XCTAssertEqual(try command(["integrations", "status"]), .integrations(.status, json: false))
        XCTAssertEqual(try command(["integrations", "install", "--json"]), .integrations(.install(directories: []), json: true))
        XCTAssertEqual(try command(["integrations", "install", "--dir", "a", "--dir", "b"]),
                       .integrations(.install(directories: ["a", "b"]), json: false))
        XCTAssertEqual(try command(["integrations", "context"]), .integrations(.context, json: false))
        XCTAssertEqual(try command(["integrations", "report", "claude", "blocked"]),
                       .integrations(.report(provider: .claude, state: .blocked), json: false))
        XCTAssertEqual(try command(["integrations", "report", "opencode", "ended"]),
                       .integrations(.report(provider: .openCode, state: nil), json: false))
        for words in [["integrations", "install", "--dir"], ["integrations", "report", "claude", "sleeping"],
                      ["integrations", "report", "gemini", "idle"], ["integrations", "context", "--json"]] {
            assertRefused(words)
        }
    }

    // MARK: Browser

    /// The browser ID tables write as `T`: a real one is a pane's UUID.
    static let browserId = "3F2504E0-4F89-41D3-9A0C-0305E82C3301"

    /// `T` in a table, as the UUID a browser's ID is.
    private func withBrowserId(_ text: String) -> String {
        text.replacingOccurrences(of: "\"T\"", with: "\"\(Self.browserId)\"")
    }

    /// Every action as a command line split at spaces, with the request it sends.
    private let browserActions: [(String, BrowserCommand, String)] = [
        ("open", .open, ##"{"reuse":true}"##),
        ("annotations", .annotations, ##"{}"##),
        ("annotations T --json", .annotations, ##"{"tabId":"T"}"##),
        ("open a.test", .open, ##"{"url":"a.test","reuse":true}"##),
        ("open T a.test", .open, ##"{"tabId":"T","url":"a.test","reuse":true}"##),
        ("open a.test --new --profile Work", .open, ##"{"url":"a.test","profile":"Work"}"##),
        ("click @e3", .click, ##"{"selector":"@e3"}"##),
        ("click T #go --double --right", .click, ##"{"tabId":"T","selector":"#go","double":true,"right":true}"##),
        ("snapshot -i", .snapshot, ##"{"refs":true,"interactive":true}"##),
        ("snapshot form", .snapshot, ##"{"refs":true,"selector":"form"}"##),
        ("snapshot T --settle", .snapshot, ##"{"tabId":"T","refs":true,"settle":true}"##),
        ("upload T @e1 /tmp/a.png /tmp/b.png", .upload, ##"{"tabId":"T","selector":"@e1","files":["/tmp/a.png","/tmp/b.png"]}"##),
        ("upload #file /tmp/a.png", .upload, ##"{"selector":"#file","files":["/tmp/a.png"]}"##),
        ("scroll down", .scroll, ##"{"x":0,"y":500}"##),
        ("scroll T left 40 --selector #list", .scroll, ##"{"tabId":"T","x":-40,"y":0,"selector":"#list"}"##),
        ("get-box T h1", .getBox, ##"{"tabId":"T","selector":"h1"}"##),
        ("downloads --clear", .downloads, ##"{"clear":true}"##),
        ("wait-for-download T --timeout 3", .waitForDownload, ##"{"tabId":"T","timeoutMs":3000}"##),
        ("state save T /tmp/state.json", .stateSave, ##"{"tabId":"T"}"##),
        ("state load /tmp/state.json", .stateLoad, "{}"),
        ("network request 3", .network, ##"{"id":3}"##),
        ("network T --method POST --status 4xx --type fetch", .network,
         ##"{"tabId":"T","method":"POST","status":"4xx","type":"fetch"}"##),
        ("wait --load networkidle --selector @e3", .wait, ##"{"load":"networkidle","selector":"@e3"}"##),
        ("navigate T a.test", .navigate, ##"{"tabId":"T","url":"a.test"}"##),
        ("list", .list, "{}"),
        ("list --repo App --json", .list, ##"{"repository":"App"}"##),
        ("read T", .read, ##"{"tabId":"T"}"##),
        ("close T", .close, ##"{"tabId":"T"}"##),
        ("eval T 1+1", .evaluate, ##"{"tabId":"T","script":"1+1"}"##),
        ("click T #go", .click, ##"{"tabId":"T","selector":"#go"}"##),
        ("type T #q rust", .type, ##"{"tabId":"T","selector":"#q","text":"rust","submit":false}"##),
        ("type T #q rust --submit", .type, ##"{"tabId":"T","selector":"#q","text":"rust","submit":true}"##),
        ("fill T #q rust", .fill, ##"{"tabId":"T","selector":"#q","text":"rust"}"##),
        ("press T Enter", .press, ##"{"tabId":"T","key":"Enter"}"##),
        ("press T Enter #q", .press, ##"{"tabId":"T","key":"Enter","selector":"#q"}"##),
        ("select T #s L", .select, ##"{"tabId":"T","selector":"#s","value":"L"}"##),
        ("hover T #m", .hover, ##"{"tabId":"T","selector":"#m"}"##),
        ("scroll-into-view T #m", .scrollIntoView, ##"{"tabId":"T","selector":"#m"}"##),
        ("check T #ok", .setChecked, ##"{"tabId":"T","selector":"#ok","checked":true}"##),
        ("uncheck T #ok", .setChecked, ##"{"tabId":"T","selector":"#ok","checked":false}"##),
        ("is T visible #ok", .is, ##"{"tabId":"T","property":"visible","selector":"#ok"}"##),
        ("wait T", .wait, ##"{"tabId":"T"}"##),
        ("wait T --selector #a --text Done --url-contains /done --function ready --timeout 0.25", .wait,
         ##"{"tabId":"T","selector":"#a","text":"Done","urlContains":"/done","function":"ready","timeoutMs":250}"##),
        ("wait-for T #a", .waitFor, ##"{"tabId":"T","selector":"#a"}"##),
        ("wait-for T #a --timeout 0.8", .waitFor, ##"{"tabId":"T","selector":"#a","timeoutMs":800}"##),
        ("wait-for-navigation T", .waitForNavigation, ##"{"tabId":"T"}"##),
        ("wait-for-navigation T --timeout 0.7", .waitForNavigation, ##"{"tabId":"T","timeoutMs":700}"##),
        ("get-text T h1", .getText, ##"{"tabId":"T","selector":"h1"}"##),
        ("get-html T", .getHTML, ##"{"tabId":"T"}"##),
        ("get-html T main", .getHTML, ##"{"tabId":"T","selector":"main"}"##),
        ("get-value T #q", .getValue, ##"{"tabId":"T","selector":"#q"}"##),
        ("get-attribute T a href", .getAttribute, ##"{"tabId":"T","selector":"a","attribute":"href"}"##),
        ("get-count T li", .getCount, ##"{"tabId":"T","selector":"li"}"##),
        ("find T role button", .find, ##"{"tabId":"T","kind":"role","value":"button"}"##),
        ("snapshot T", .snapshot, ##"{"tabId":"T","refs":true}"##),
        ("snapshot T form", .snapshot, ##"{"tabId":"T","refs":true,"selector":"form"}"##),
        ("snapshot T -i -c -d 2 -s main -u --delta", .snapshot,
         ##"{"tabId":"T","refs":true,"interactive":true,"compact":true,"depth":2,"selector":"main","urls":true,"delta":true}"##),
        ("snapshot T --interactive --depth 0 --selector nav", .snapshot,
         ##"{"tabId":"T","refs":true,"interactive":true,"depth":0,"selector":"nav"}"##),
        ("click T @e3 --settle", .click, ##"{"tabId":"T","selector":"@e3","settle":true}"##),
        ("type T @e7 Ada --submit --settle", .type, ##"{"tabId":"T","selector":"@e7","text":"Ada","submit":true,"settle":true}"##),
        ("reload T", .reload, ##"{"tabId":"T"}"##),
        ("back T", .back, ##"{"tabId":"T"}"##),
        ("forward T", .forward, ##"{"tabId":"T"}"##),
        ("screenshot T", .screenshot, ##"{"tabId":"T"}"##),
        ("screenshot T @e2 --format jpg --quality 60 --max-width 800 --full --annotate", .screenshot,
         ##"{"tabId":"T","selector":"@e2","format":"jpeg","quality":60,"maxWidth":800,"full":true,"annotate":true}"##),
        ("dialog T", .dialog, ##"{"tabId":"T","action":"status"}"##),
        ("dialog T accept Ada", .dialog, ##"{"tabId":"T","action":"accept","text":"Ada"}"##),
        ("dialog T dismiss", .dialog, ##"{"tabId":"T","action":"dismiss"}"##),
        ("console T", .console, ##"{"tabId":"T"}"##),
        ("console T --clear", .console, ##"{"tabId":"T","clear":true}"##),
        ("errors T --clear --json", .errors, ##"{"tabId":"T","clear":true}"##),
        ("network T --filter /api", .network, ##"{"tabId":"T","filter":"/api"}"##),
        ("set viewport T 390 844", .setViewport, ##"{"tabId":"T","width":390,"height":844}"##),
        ("set viewport T reset", .setViewport, ##"{"tabId":"T","reset":true}"##),
        ("set device T pixel", .setDevice, ##"{"tabId":"T","device":"pixel"}"##),
        ("set media T dark", .setMedia, ##"{"tabId":"T","media":"dark"}"##),
        ("storage get T k", .storageGet, ##"{"tabId":"T","key":"k","kind":"local"}"##),
        ("storage set T k v session", .storageSet, ##"{"tabId":"T","key":"k","value":"v","kind":"session"}"##),
        ("storage clear T", .storageClear, ##"{"tabId":"T","kind":"local"}"##),
        ("cookies get T", .cookiesGet, ##"{"tabId":"T"}"##),
        ("cookies get T a.test", .cookiesGet, ##"{"tabId":"T","url":"a.test"}"##),
        ("cookies set T id 1 a.test", .cookiesSet, ##"{"tabId":"T","name":"id","value":"1","domain":"a.test"}"##),
        ("cookies set T id 1 a.test --path /app --secure --http-only --expires 1767225600", .cookiesSet,
         ##"{"tabId":"T","name":"id","value":"1","domain":"a.test","path":"/app","secure":true,"httpOnly":true,"expires":1767225600}"##),
        ("cookies delete T id", .cookiesDelete, ##"{"tabId":"T","name":"id"}"##),
        ("cookies delete T id a.test", .cookiesDelete, ##"{"tabId":"T","name":"id","domain":"a.test"}"##),
        ("cookies clear T", .cookiesClear, ##"{"tabId":"T"}"##),
    ]

    private func browser(_ words: [String]) throws -> BrowserInvocation {
        guard case .browser(let invocation) = try command(["browser"] + words.map { $0 == "T" ? Self.browserId : $0 }) else {
            throw CLIError("\(words) is not a browser request")
        }
        return invocation
    }

    func testEveryBrowserActionSendsItsCommandAndArguments() throws {
        for (line, expected, json) in browserActions {
            let invocation = try browser(line.split(separator: " ").map(String.init))
            XCTAssertEqual(invocation.command, expected, line)
            let args = try JSONDecoder().decode([String: JSONValue].self, from: Data(withBrowserId(json).utf8))
            XCTAssertEqual(invocation.args, args, line)
            XCTAssertEqual(invocation.request, .browser(command: expected.rawValue, args: args), line)
        }
        XCTAssertEqual(Set(browserActions.map(\.1)), Set(BrowserCommand.allCases), "every command is reachable")
        let beside = SessionId()
        XCTAssertEqual(BrowserInvocation.open(url: "a.test", profile: "Work", repository: "App", beside: beside,
                                              placement: .pane).args,
                       ["url": .string("a.test"), "profile": .string("Work"), "repository": .string("App"),
                        "beside": .string(beside.description), "tab": .bool(false)])
        XCTAssertEqual(BrowserInvocation.open(url: nil, profile: nil, repository: nil, beside: nil, placement: .tab).args,
                       ["tab": .bool(true)])
    }

    func testBrowserRepliesPrintByActionAndWaitsGetTheirTime() throws {
        for (words, output) in [(["list"], BrowserOutput.list), (["list", "--json"], .json), (["read", "T"], .page),
                                (["read", "T", "--json"], .json), (["navigate", "T", "a"], .ok), (["close", "T"], .ok),
                                (["reload", "T"], .ok), (["cookies", "clear", "T"], .ok), (["eval", "T", "1"], .json),
                                (["screenshot", "T"], .screenshot), (["snapshot", "T"], .snapshot),
                                (["snapshot", "T", "--json"], .json), (["click", "T", "#a"], .action),
                                (["console", "T"], .console), (["network", "T", "--json"], .json),
                                (["dialog", "T"], .dialog), (["set", "media", "T", "auto"], .ok)] {
            XCTAssertEqual(try browser(words).output, output, "\(words)")
        }
        let file = try browser(["screenshot", "T", "--output", "shot.png"])
        XCTAssertEqual(file.output, .screenshotFile(FileManager.default.currentDirectoryPath + "/shot.png"))
        XCTAssertNil(file.args["output"], "the CLI writes the file, so the app never sees its path")
        for (words, time) in [(["click", "T", "#a", "--settle"], 8.0), (["click", "T", "#a"], 0.0), (["screenshot", "T"], 20), (["wait", "T"], 5),
                              (["wait", "T", "--timeout", "0.1"], 0.1), (["wait-for", "T", "#a"], 5),
                              (["wait-for", "T", "#a", "--timeout", "60"], 60), (["wait-for-navigation", "T"], 10)] {
            XCTAssertEqual(try browser(words).extraTime, time, accuracy: 0.0001, "\(words)")
        }
    }

    func testBrowserOptionsGoAnywhereAndOnlyKnownOnesCount() throws {
        XCTAssertEqual(try browser(["wait", "--timeout", "1", "T", "--selector", "#a"]),
                       try browser(["wait", "T", "--selector", "#a", "--timeout", "1"]))
        XCTAssertEqual(try browser(["type", "--submit", "T", "#q", "rust"]),
                       try browser(["type", "T", "#q", "rust", "--submit"]))
        XCTAssertEqual(try browser(["eval", "T", "-1"]).args, ["tabId": .string(Self.browserId), "script": .string("-1")])
        XCTAssertEqual(try browser(["eval", "T", "--", "--help"]).args,
                       ["tabId": .string(Self.browserId), "script": .string("--help")])
        XCTAssertEqual(try browser(["wait", "T", "--text", "--selector"]).args,
                       ["tabId": .string(Self.browserId), "text": .string("--selector")])
        XCTAssertEqual(try command(["browser"]), .help(CLIHelp.group(CLICommands.browser)))
        XCTAssertEqual(try command(["browser", "storage"]), .help(CLIHelp.group(CLICommands.browser)))
    }

    func testABrowserIsNamedByItsIDOrLeftToTheCaller() throws {
        // A word that could be a target is the browser only when it is an ID, or every word is given.
        XCTAssertEqual(try browser(["snapshot", Self.browserId]).browser, Self.browserId)
        XCTAssertNil(try browser(["snapshot", "main"]).browser)
        XCTAssertEqual(try browser(["snapshot", "main"]).args["selector"], .string("main"))
        XCTAssertEqual(try browser(["get-html", "custom", "main"]).browser, "custom")
        XCTAssertNil(try browser(["press", "Enter"]).browser)
        XCTAssertEqual(try browser(["press", "Enter", "#q"]).args, ["key": .string("Enter"), "selector": .string("#q")])
        XCTAssertEqual(try browser(["press", "T", "Enter"]).args, ["tabId": .string(Self.browserId), "key": .string("Enter")])
        XCTAssertNil(try browser(["dialog", "accept", "Ada"]).browser)
        XCTAssertEqual(try browser(["dialog", "accept", "Ada"]).args["text"], .string("Ada"))
        XCTAssertEqual(try browser(["open", "--new"]).args, [:])
    }

    func testBatchStepsAreBrowserCommandsForOneBrowser() throws {
        guard case .browserBatch(let batch) = try command(["browser", "batch", Self.browserId, "click @e1",
                                                           "fill @e2 'Ada Lovelace'", "press Enter", "--settle"]) else {
            return XCTFail("not a batch")
        }
        XCTAssertEqual(batch.browser, Self.browserId)
        XCTAssertTrue(batch.settle)
        XCTAssertEqual(batch.texts, ["click @e1", "fill @e2 'Ada Lovelace'", "press Enter"])
        XCTAssertEqual(batch.steps.map(\.command), [.click, .fill, .press])
        XCTAssertEqual(batch.steps[1].args, ["tabId": .string(Self.browserId), "selector": .string("@e2"),
                                             "text": .string("Ada Lovelace")])
        guard case .browserBatch(let mine) = try command(["browser", "batch", "click @e1"]) else { return XCTFail("not a batch") }
        XCTAssertNil(mine.browser)
        XCTAssertEqual(mine.steps.first?.args, ["selector": .string("@e1")])
        XCTAssertThrowsError(try command(["browser", "batch", "fill @e2"])) { error in
            XCTAssertTrue((error as? CLIError)?.message.hasPrefix("in step \"fill @e2\": usage:") == true, "\(error)")
        }
    }

    func testBrowserUnsignedNumbersKeepTheirExactWireValue() throws {
        let maximum = "18446744073709551615"
        let cookie = try browser(["cookies", "set", "T", "id", "1", "a.test", "--expires", maximum])
        XCTAssertEqual(cookie.args["expires"], .uint(UInt64.max))
        let data = try AppSocket.encode(cookie.request)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(maximum))
        XCTAssertEqual(try JSONDecoder().decode(AppRequest.self, from: data), cookie.request)
    }

    func testWrongBrowserArgumentsNameTheUsage() {
        XCTAssertThrowsError(try command(["browser", "click", "T", "#a", "extra"])) { error in
            XCTAssertEqual((error as? CLIError)?.message,
                           "usage: tab browser click [BROWSER] TARGET [--double] [--right] [--settle]")
        }
        for words in [
            ["frobnicate", "T"], ["cookies", "eat", "T"], ["evaluate", "T", "1"], ["navigate", "T", "a.test", "b.test"],
            ["open", Self.browserId, "a.test", "--profile", "Work"], ["scroll", "sideways"], ["scroll", "down", "-5"],
            ["upload", "@e1"], ["network", "request", "first"], ["network", "--status", "bad"], ["network", "--type", "ws"],
            ["wait", "--load", "idle"], ["batch", "frobnicate @e1"], ["batch", "click"], ["batch", "list"],
            ["state", "save", "T", "a.json", "b.json"],
            ["list", "T"], ["navigate", "T", "a.test", "--json"], ["is", "T", "shiny", "#a"], ["find", "T", "css", "#a"],
            ["storage", "get", "T", "k", "disk"], ["wait-for", "T", "#a", "800"], ["wait", "T", "--timeout", "-5"],
            ["wait", "T", "--timeout", "61"], ["wait", "T", "--text", "a", "--text", "b"],
            ["wait-for-navigation", "T", "100"], ["type", "T", "#q", "a", "--submit", "--submit"],
            ["cookies", "set", "T", "id"], ["cookies", "set", "T", "id", "1", "a.test", "--expires", "soon"],
            ["snapshot", "T", "-d", "deep"], ["snapshot", "T", "-s", "a", "--selector", "b"], ["snapshot", "T", "-x"],
            ["screenshot", "T", "--format", "gif"], ["screenshot", "T", "--quality", "0"], ["screenshot", "T", "--max-width", "8"],
            ["dialog", "T", "dismiss", "text"], ["dialog", "T", "close"], ["set", "viewport", "T", "390"],
            ["set", "viewport", "T", "50", "50"], ["set", "device", "T", "nokia"], ["set", "media", "T", "sepia"],
            ["navigate", "T", "a.test", "--settle"],
        ] {
            assertRefused(["browser"] + words)
        }
    }

    // MARK: Skill

    /// Splits a shell line into words, keeping quoted text together and
    /// standing in a session ID for each `$VARIABLE`.
    private func words(_ line: String) -> [String] {
        var words: [String] = []
        var word = ""
        var quoted = false
        for character in line {
            switch character {
            case "\"": quoted.toggle()
            case " " where !quoted:
                if !word.isEmpty { words.append(word) }
                word = ""
            default: word.append(character)
            }
        }
        words.append(word)
        return words.filter { !$0.isEmpty }.map { $0.hasPrefix("$") ? "1a2b3c4d" : $0 }
    }

    func testEveryCommandInTheSkillParses() throws {
        XCTAssertTrue(AgentSkill.text.hasPrefix("---\nname: tab-cli\n"))
        let commands = AgentSkill.text.split(separator: "\n").compactMap { line -> String? in
            guard let range = line.range(of: "tab ") else { return nil }
            let command = line[range.upperBound...]
            guard !command.hasPrefix("<command>"), !command.hasPrefix("--help"), !command.contains("`") else {
                return nil
            }
            // A shell pipe after the command isn't part of it.
            let trimmed = command.components(separatedBy: "  #")[0].components(separatedBy: " | ")[0]
                .trimmingCharacters(in: .whitespaces)
            return trimmed.hasSuffix(")") ? String(trimmed.dropLast()) : trimmed
        }
        XCTAssertGreaterThan(commands.count, 15, "\(commands)")
        for command in commands {
            XCTAssertNoThrow(try parse(words(command)), "tab \(command)")
        }
    }

    func testSkillInstallsIntoChosenFolders() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let written = try AgentSkill.install(directories: ["chosen", home.appendingPathComponent("only").path],
                                             currentDirectory: home.path)
        XCTAssertEqual(written.map(\.path), [
            home.appendingPathComponent("chosen/tab-cli/SKILL.md").path,
            home.appendingPathComponent("only/tab-cli/SKILL.md").path,
        ])
        XCTAssertEqual(try String(contentsOf: written[0], encoding: .utf8), AgentSkill.text)
    }

    func testSessionSelectorsResolveUniquePrefixes() throws {
        let a = try XCTUnwrap(SessionId(string: "1a2b3c4d-0000-4000-8000-000000000001"))
        let b = try XCTUnwrap(SessionId(string: "1a2b9999-0000-4000-8000-000000000002"))
        XCTAssertEqual(try SessionSelector.resolve("1a2b3", among: [a, b]), a)
        XCTAssertEqual(try SessionSelector.resolve("1A2B9", among: [a, b]), b)
        XCTAssertThrowsError(try SessionSelector.resolve("1a2b", among: [a, b]))
        XCTAssertThrowsError(try SessionSelector.resolve("ffff", among: [a, b]))
        XCTAssertEqual(try SessionSelector.resolve(a.description, among: []), a)
    }
}

final class WorktreePruneTests: XCTestCase {
    func testMergedOrStaleWorktreesGoAndWorkInProgressStays() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let fresh = UInt64(now.timeIntervalSince1970 - 86_400)
        let old = UInt64(now.timeIntervalSince1970 - 40 * 86_400)
        var working = GitSummary(branch: "feature")
        working.base = "main"
        working.baseAhead = 3
        working.commitTimestamp = fresh
        XCTAssertNil(WorktreePrune.reason(working, pullRequest: nil, olderThanDays: 30, now: now))
        var merged = working
        merged.baseAhead = 0
        XCTAssertEqual(WorktreePrune.reason(merged, pullRequest: nil, olderThanDays: nil, now: now), "no commits beyond main")
        var stale = working
        stale.commitTimestamp = old
        XCTAssertNil(WorktreePrune.reason(stale, pullRequest: nil, olderThanDays: nil, now: now), "age counts only when asked")
        XCTAssertEqual(WorktreePrune.reason(stale, pullRequest: nil, olderThanDays: 30, now: now), "untouched for 40 days")
        let squashed = GitPullRequest(number: 7, url: "https://github.com/o/r/pull/7", title: "t", author: "a", headBranch: "feature",
                                      headOid: "abc", baseBranch: "main", state: "MERGED", draft: false)
        XCTAssertEqual(WorktreePrune.reason(working, pullRequest: squashed, olderThanDays: nil, now: now), "pull request #7 merged")
        XCTAssertEqual(try CLIParser.parse(["worktree", "prune", "api", "--older-than", "30", "--yes"]).command,
                       .manage(ManageInvocation(json: false, action: .worktree(.prune(repository: "api", olderThanDays: 30, apply: true)))))
    }
}

final class MCPCommandTests: XCTestCase {
    func testMCPServesOverStdioWithNoArguments() throws {
        XCTAssertEqual(try CLIParser.parse(["mcp"]).command, .manage(ManageInvocation(json: false, action: .mcp)))
        XCTAssertThrowsError(try CLIParser.parse(["mcp", "extra"]))
    }

    func testThreadOpenFlagAndOpenSubcommand() throws {
        let opened = try CLIParser.parse(["thread", "new", "--worktree", "readiness-review", "--open", "--", "Review it"]).command
        XCTAssertEqual(opened, .thread(.new(project: nil, title: nil, provider: nil, model: nil, effort: nil,
                                            worktree: "readiness-review", openLane: true, prompt: "Review it"), json: false))

        let plain = try CLIParser.parse(["thread", "new", "--worktree", "readiness-review", "--", "Work in background"]).command
        XCTAssertEqual(plain, .thread(.new(project: nil, title: nil, provider: nil, model: nil, effort: nil,
                                           worktree: "readiness-review", openLane: false, prompt: "Work in background"), json: false))

        let old = try CLIParser.parse(["thread", "new", "--worktree", "fix", "--allow-stale-base", "--", "Fix 1.0"]).command
        XCTAssertEqual(old, .thread(.new(project: nil, title: nil, provider: nil, model: nil, effort: nil, worktree: "fix",
                                         allowStaleBase: true, prompt: "Fix 1.0"), json: false))
        XCTAssertThrowsError(try CLIParser.parse(["thread", "new", "--allow-stale-base", "--", "Fix 1.0"]))
        let flow = try CLIParser.parse(["thread", "new", "--worktree", "ship", "--after", "wispy-cedar", "--after", "calm-river",
                                        "--check", "swift test", "--merge", "--", "Ship it"]).command
        XCTAssertEqual(flow, .thread(.new(project: nil, title: nil, provider: nil, model: nil, effort: nil, worktree: "ship",
                                          after: ["wispy-cedar", "calm-river"], check: "swift test", merges: true, prompt: "Ship it"), json: false))
        XCTAssertEqual(try CLIParser.parse(["thread", "start", "wispy-cedar"]).command, .thread(.start(project: nil, thread: "wispy-cedar"), json: false))
        for refused in [["--merge"], ["--after", "a-b", "--after", "a-b"], ["--check", " "], ["--compare", "claude,codex", "--worktree", "x", "--merge"]] {
            XCTAssertThrowsError(try CLIParser.parse(["thread", "new"] + refused + ["--", "Work"]), "\(refused)")
        }

        let promote = try CLIParser.parse(["thread", "open", "spry-bison", "--project", "Vitruve", "--json"]).command
        XCTAssertEqual(promote, .thread(.open(project: "Vitruve", thread: "spry-bison"), json: true))

        XCTAssertThrowsError(try CLIParser.parse(["thread", "new", "--open", "--", "No lane"]))
        XCTAssertThrowsError(try CLIParser.parse(["thread", "new", "--worktree", "feat", "--open", "--compare", "claude,codex", "--", "Both"]))
    }
}
