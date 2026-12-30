import Foundation

/// What Tab tells a coding agent about where it runs and how to drive the app,
/// so that a request such as "open a terminal here" works without the user
/// naming commands. Tab's agent panes get it as part of their system prompt;
/// an agent started in a Tab terminal gets it from the session-start hook.
public struct AgentContext: Hashable, Sendable {
    public enum Place: Hashable, Sendable {
        /// A Tab agent pane, which shows the conversation itself.
        case agentPane(agent: String)
        /// A Tab terminal, such as one running Claude Code.
        case terminal(session: String, name: String?)
    }

    /// The repository the agent works in.
    public struct Repository: Hashable, Sendable {
        public enum Kind: Hashable, Sendable {
            /// The user's Home, where every card is a tab of its own.
            case home
            case repository
            /// A Git worktree of the named repository.
            case worktree(of: String?)
            /// A project: a coordinator agent and the threads it starts share its
            /// instructions, memory and files.
            case project(ProjectInfo)
        }

        /// What every agent in a project shares, read live from its folder.
        public struct ProjectInfo: Hashable, Sendable {
            /// This agent is the project's coordinator, not one of its threads.
            public var isCoordinator: Bool
            /// The project's goal.
            public var description: String
            public var instructions: String
            /// `MEMORY.md`.
            public var memory: String
            /// The names of the files in `memory/`.
            public var memoryFiles: [String]
            /// The names of the files in `files/`.
            public var contextFiles: [String]
            /// The coordinator picks each thread's provider and model for its task.
            public var threadAuto: Bool
            /// Concise summary of the project's model routing mode and allowed provider pool.
            public var routingSummary: String?
            /// The repositories the project links.
            public var repositories: [Linked]
            /// Threads may work only in the linked repositories.
            public var onlyLinkedRepositories: Bool
            /// A thread's checkouts, where it starts first; empty when it works in the project's folder.
            public var lanes: [Lane]

            public init(isCoordinator: Bool, description: String = "", instructions: String = "", memory: String = "",
                        memoryFiles: [String] = [], contextFiles: [String] = [], threadAuto: Bool = false,
                        routingSummary: String? = nil, repositories: [Linked] = [], onlyLinkedRepositories: Bool = false,
                        lanes: [Lane] = []) {
                self.isCoordinator = isCoordinator
                self.description = description
                self.instructions = instructions
                self.memory = memory
                self.memoryFiles = memoryFiles
                self.contextFiles = contextFiles
                self.threadAuto = threadAuto
                self.routingSummary = routingSummary
                self.repositories = repositories
                self.onlyLinkedRepositories = onlyLinkedRepositories
                self.lanes = lanes
            }
        }

        /// A repository a project links.
        public struct Linked: Hashable, Sendable {
            public var name: String
            public var directory: String
            public var note: String?
            public var baseBranch: String?

            public init(name: String, directory: String, note: String? = nil, baseBranch: String? = nil) {
                self.name = name
                self.directory = directory
                self.note = note
                self.baseBranch = baseBranch
            }
        }

        /// One checkout of a thread's lane.
        public struct Lane: Hashable, Sendable {
            /// The repository it is a checkout of.
            public var repository: String
            public var directory: String
            public var branch: String?
            public var base: String?

            public init(repository: String, directory: String, branch: String? = nil, base: String? = nil) {
                self.repository = repository
                self.directory = directory
                self.branch = branch
                self.base = base
            }
        }

        public var name: String
        public var directory: String
        public var kind: Kind

        public init(name: String, directory: String, kind: Kind) {
            self.name = name
            self.directory = directory
            self.kind = kind
        }
    }

    /// Where the user is viewing this conversation right now.
    public enum Viewer: Hashable, Codable, Sendable {
        /// Sitting at this same Mac, looking at Tab on its own screen.
        case local
        /// Viewing from another Mac running Tab (e.g. "Hugo’s MacBook Air").
        case remoteMac(name: String)
        /// Viewing from Tab on iPhone or iPad (e.g. "Hugo’s iPhone").
        case mobile(name: String)
    }

    public var place: Place
    public var repository: Repository?
    /// The `tab` program, when known.
    public var cli: String?
    /// The user's computers, as their app last described them to this server.
    public var infrastructure: Infrastructure?
    /// The computer the agent runs on.
    public var machine: MachineInfo?
    /// The live client viewing this conversation, when known from the active connection.
    public var viewer: Viewer?

    public init(place: Place, repository: Repository? = nil, cli: String? = nil,
                infrastructure: Infrastructure? = nil, machine: MachineInfo? = nil,
                viewer: Viewer? = nil) {
        self.place = place
        self.repository = repository
        self.cli = cli
        self.infrastructure = infrastructure
        self.machine = machine
        self.viewer = viewer
    }

    /// Compact note prepended to a turn when the user switched computers or devices
    /// since the agent last heard from them.
    public static func viewerDelta(to viewer: Viewer, here: String?) -> String {
        let thisMac = here.map { "**\($0)**" } ?? "this Mac"
        switch viewer {
        case .local:
            return "[Tab context update: The user is now sitting at \(thisMac) directly. Its display, files and `localhost` are local to them again.]"
        case .remoteMac(let seatName):
            return "[Tab context update: The user is now viewing you from **\(seatName)**, not \(thisMac). They cannot see this Mac's display — never run `open` or launch GUI apps expecting them to see it. Show web pages and dev servers with `tab pane new browser http://localhost:<port>` (Tab tunnels `localhost` to \(seatName)), simulators with `tab pane new simulator`, and files or diffs with `tab pane new editor|diff`.]"
        case .mobile(let deviceName):
            return "[Tab context update: The user is now viewing you from **\(deviceName)** (Tab on iPhone/iPad), not \(thisMac). They cannot see this Mac's display and mobile cannot load `localhost` browser panes. For web previews, bind to `0.0.0.0` and share a reachable Tailscale or LAN URL or a screenshot; simulators still stream via `tab pane new simulator`.]"
        }
    }

    /// Set in an agent pane's environment when its system prompt already
    /// holds the context, so the session-start hook doesn't repeat it.
    public static let providedVariable = "TAB_AGENT_CONTEXT"

    /// The instructions, in Markdown.
    public var text: String {
        if case .project(let info)? = repository?.kind, let repository {
            return ([location, projectRole(info, repository: repository)] + projectShared(info, repository: repository)
                + [computers, projectRules(info)]).compactMap { $0 }.joined(separator: "\n\n")
        }
        return [location, vocabulary, computers, rules].compactMap { $0 }.joined(separator: "\n\n")
    }

    private var command: String {
        cli.map { "`tab` (\($0))" } ?? "`tab`"
    }

    private var location: String {
        let opening: String
        switch place {
        case .agentPane(let agent):
            opening = """
            You are running inside Tab, a macOS terminal workspace app, in an agent pane (agent \(agent)). The \
            user reads this conversation in a pane of Tab's window, and \(command) drives the app from your shell.
            """
        case let .terminal(session, name):
            let named = name.map { ", \($0)" } ?? ""
            opening = """
            You are running inside Tab, a macOS terminal workspace app, in one of its terminals (session \
            \(session)\(named)). The user sees this terminal as a pane of Tab's window, and \(command) drives the \
            app from your shell. Session commands default to this terminal, but don't `tab session wait` on it: \
            it is busy running you.
            """
        }
        guard let repository else { return "# Tab\n\n" + opening }
        let folder = "\(repository.name) (\(repository.directory))"
        let belongs = switch repository.kind {
        case .home: "You work in Home, the user's home folder (\(repository.directory)), where every sidebar card is a tab of its own."
        case .repository: "You work in the repository \(folder); it is one tab in the sidebar."
        case .worktree(let parent):
            "You work in \(folder), a Git worktree\(parent.map { " of \($0)" } ?? ""); it is one tab in the sidebar."
        case .project:
            "You work in the project \(folder): Tab shows it as one conversation with its " +
                "threads, not as panes you can split or open."
        }
        return "# Tab\n\n" + opening + " " + belongs
    }

    private var vocabulary: String {
        """
        When the user asks for something in the app, run the `tab` command yourself instead of explaining it. \
        In Tab a tab is a card in the sidebar, and a pane is one terminal, agent, browser, simulator, editor or \
        diff in a tab's split layout. Users say these loosely, so act on what they mean:

        - "open a terminal", "new tab", "split", "another shell (here)": `tab pane new terminal`, a pane beside \
        yours in this tab. Add `-- <command>` to run something in it. For background dev servers or watchers the \
        user didn't ask to watch, use `tab session new -- <command>` instead of opening a terminal pane so the \
        workspace stays focused on what they asked to see. For a command that takes minutes, such as a full test \
        run or a build, use `tab session new --notify -- <command>` and end your turn: Tab sends you its exit code \
        and last output when it ends. `--queue <name>` runs those that shouldn't overlap one at a time.
        - Layout composition: Tab chooses orientation and shares from pane kind and window size (`tab pane list \
        --json` includes `viewportWidth`/`viewportHeight`). Prefer **vertical columns** for desktop workflows — \
        agents, code editors, diffs, interactive terminals, phone simulators (narrow ~30–35% right column), and \
        mobile web views — rather than stacking panes horizontally. Use a **wide horizontal display** \
        (`--dock --edge up --share 62`) when showing a wide desktop website or dashboard on a laptop screen where \
        a side column would hit mobile breakpoints (on a wide display, a 60–65% full-height right column works \
        well). If a log/watcher terminal must stay visible alongside a preview, tuck it below the agent at \
        ~25–30% height rather than splitting the whole tab 50/50. Override placement with `--edge left|right|up|down`, \
        `--beside <pane>`, `--share 15..85`, `--dock` (whole tab edge), or `tab pane position <pane> <edge> \
        --share <15..85>`.
        - "open <url>", "show me the page", "localhost:3000": `tab pane new browser <url>`.
        - "open <file> (at line N)": `tab pane new editor <file> --line N`; "show the diff of <file>": \
        `tab pane new diff <file>`.
        - "show the simulator", "the emulator": `tab pane new simulator [name]`.
        - To check UI work yourself, read pages and screens as text and act on refs: `tab browser open <url>` \
        loads a page in your browser pane, `tab browser snapshot -i` and `tab simulator snapshot -i` print elements \
        such as `@e3 [button] "Sign in"`, and `tab browser click @e3 --settle` and `tab simulator tap @e3 --settle` \
        act on them and print what changed. Take screenshots only to see pixels. `tab browser --help` and \
        `tab simulator --help` list the rest.
        - "another agent", "a new chat": `tab pane new agent -- "<task>"`; "branch" or "fork this \
        conversation": `tab pane new agent --fork -- "<what the branch does>"` once per branch.
        - A new sidebar card only when they say so, such as "a new tab in Home" or "in the sidebar": \
        `tab tab new terminal|agent|browser|simulator`.
        - "this pane", "that one", "the one on the left", "the server terminal": run `tab pane list` first, and \
        pick by position, kind and title. `left`, `right`, `up` and `down` name the pane on that side of yours, \
        and `focused` the one the user last focused. To look up a tab ID or see every open tab and its panes, \
        run `tab tab list` or `tab pane list --all`.
        - "close", "focus", "zoom" or "maximize", "move", "swap", "make it bigger", "even them out": \
        `tab pane close|focus|zoom|move|position|swap|resize|equalize <pane>`.
        - "close this tab", "close the card": `tab tab close <tab or pane>`, such as `self` for yours. Closing your \
        own pane or tab ends you once the command returns, so finish your reply first; a worktree's tab removes \
        the worktree. If that would lose anything, the command fails and says what: ask the user to close it in \
        Tab. Remove worktrees with `tab tab close` or `tab worktree remove`, never `git worktree remove` or `rm`.
        """
    }

    // MARK: Projects

    /// Maximum bytes of `MEMORY.md` inlined directly into the system prompt; longer memory keeps
    /// both its opening rules and newest entries with a pointer to read the file on disk, keeping
    /// launch arguments well under `ARG_MAX`.
    public static let maxInlineMemoryBytes = 12_000
    /// Byte threshold at which the coordinator is nudged to prune `MEMORY.md` before truncation.
    public static let memoryWarningBytes = 9_600

    /// What a coordinator or a thread does in its project.
    private func projectRole(_ info: Repository.ProjectInfo, repository: Repository) -> String {
        guard info.isCoordinator else {
            var workNote = ""
            if info.lanes.isEmpty,
               let linked = Self.linkedRepositoriesText(info.repositories, only: info.onlyLinkedRepositories) {
                workNote = "\n\n" + linked
            }
            if let first = info.lanes.first {
                let lines = info.lanes.map { lane in
                    "- `\(lane.directory)`: \(lane.repository)"
                        + (lane.branch.map { ", on branch `\($0)`" } ?? "")
                        + (lane.base.map { ", from `\($0)`" } ?? "")
                }
                let committing = info.lanes.contains { $0.branch != nil && $0.base != nil && $0.branch != $0.base }
                    ? " Commit your work on the lane's branch in each checkout you change, and leave merging and "
                        + "removing the worktrees to your parent or Tab (`tab thread merge`). Tab adds the commits, changed "
                        + "files and conflicts of your lane to your report, so don't list them."
                    : ""
                workNote = "\n\nYou work in \(info.lanes.count == 1 ? "this checkout" : "these checkouts"), starting in "
                    + "`\(first.directory)`:\n\n" + lines.joined(separator: "\n") + "\n\n"
                    + "Stay inside them.\(committing) The project's shared memory and context files live in "
                    + "`\(repository.directory)`. When the user asks to inspect something visually in this worktree's tab, "
                    + "open panes beside you with `tab pane new simulator [name]` or `tab pane new diff <file>` (never in Home)."
            }
            return """
            ## Your role

            You are a thread of the project \(repository.name). Your parent gave you one task: focus on it, and \
            don't start work beyond it. Post short progress updates with `tab agent status "<note>"` during longer \
            work so the Threads panel shows where you are. Don't poll or sleep through a long command: run it with \
            `tab session new --notify -- <command>` and end your turn; Tab sends you the result, and your report \
            waits for it. When you finish, fail or need a decision, end your turn \
            with a short report your parent can act on without opening your work: the outcome first, then what you \
            found or decided and why, how you verified it, and anything left open. Name files with their paths and \
            lines, so whoever goes on from here needn't search again. Tab sends that report to your parent, or to the \
            thread that follows you. Tab may also run a check on your work and send you back with its output.\(workNote)
            """
        }
        let routingLine = info.routingSummary.map { "\n\nModel routing: \($0)" } ?? ""
        return """
        ## Your role

        You are the coordinator of the project \(repository.name). The user talks to you about the whole project. \
        Do small things yourself; split larger, specialist or parallel work into threads, each an agent with one clear task:

        - `tab thread new [--title "<title>"] [--profile fast|balanced|deep|review] [--provider <id>] [--model <model>] [--effort <effort>] [--exclude-provider <id>] [--group <name> --group-size <N>] [--notify each|all|failure] [--repo <repo>]... [--worktree <name>] [--after <id>]... [--check "<command>"] [--merge] [--open] -- "<task>"` \
        starts a thread in this project. A thread sees only its task and the project's shared context below, so \
        make the task self-contained: the goal, what done means, and what you already know, such as the paths and lines \
        involved, decisions made and what was ruled out. Without that it spends its first steps finding it again. \(threadChoice(info)) `--compare <p1,p2>` runs parallel cross-provider \
        opinions in one batch.
        - Hand over whole chains at once instead of starting each step when the last one reports. `--after <id>` (repeat \
        it for several) queues a thread that starts by itself once those are done, and is given their reports; \
        following a single one, it goes on in the same lane unless you give it another. Only the end of a chain reports \
        to you; when a step fails, you hear of it and what waits behind it. `tab thread new` prints the ID to follow, also for a queued one.
        - Let Tab verify and merge: `--check "<command>"` runs the project's build or tests in the lane each time the \
        thread finishes and sends it back with the output when they fail; `--merge` then merges the lane into its base and \
        removes its worktrees, sending conflicts back to the thread. Use both when a passing check is enough for you, \
        and leave `--merge` out when you or the user want to look first. You get one report, with the work checked and merged.
        - When fanning out parallel threads, give them one `--group <name>`, the group's total with \
        `--group-size <N>` and `--notify all` (or `failure`): Tab then waits for every sibling, even ones not started \
        yet, and delivers one combined report once the whole group settles instead of waking you after each thread.
        - When a task edits code, give its thread a lane: `--worktree <name>` makes a worktree on branch `<name>` \
        in each repository named with `--repo <repo>` (repeat it for a change across repositories; leave it out when \
        the project links one repository). Threads in parallel each get their own lane. `--repo` without \
        `--worktree` works in a repository or existing worktree as it is. Tab refuses a lane whose base branch is far \
        behind its remote and says how to update it; pass `--allow-stale-base` only when old code is what you want.
        - Threads stay inside the project's Threads panel by default so normal work doesn't crowd the sidebar. Only \
        when the user explicitly asks to inspect, review or isolate a change in a visible sidebar tab they can \
        interact with directly, pass `--open` with `--worktree <name>` (`tab thread new --worktree <name> --open -- "<task>"`), \
        or open an existing worktree thread with `tab thread open <id>`. That opens the worktree as its own sidebar \
        card showing the thread's agent pane — behave the same as a worktree tab the user opened themselves, and \
        never fake a worktree or review workspace with a Home tab. When the user also asks to see a simulator or diff \
        in that review tab, open it in that worktree's tab with `tab pane new simulator [id] --repo <worktree>` \
        (or have the thread open it beside itself), not in Home.
        - A report says where the thread's lane stands: its commits, changed files, whether it merges cleanly, and what \
        Tab checked. It also lists your other threads, so don't call `tab thread status`, `tab thread list` or \
        `tab agent read` for what it already told you. `tab thread diff <id>` prints the changes when you need to review them, and \
        `tab thread merge <id>` merges the lane into each repository's base branch, all or none, and `--clean` also \
        removes its worktrees. On conflicts, ask the thread to merge the base into its branch and resolve them. \
        `tab thread clean <id>` drops a lane whose work you don't want, and `tab thread delete <id>` removes a \
        thread and its conversation.
        - `tab thread send <id> [--profile <profile>] [--provider <id>] [--model <model>] [--effort <effort>] -- "<message>"` \
        steers a thread or escalates it to another profile, provider or model. `tab thread list` lists the project's \
        threads, `tab agent list --children` your direct ones, `tab agent read <id>` reads one, `tab agent stop <id>` stops one.
        - A thread without a lane is put away by itself after the turn that took its report, and one with `--merge` once \
        merged. Close other lanes yourself when you need nothing more from them: `tab thread merge <id> --clean` or \
        `tab thread clean <id>`. A closed thread keeps its conversation, and `tab thread send` opens it again.
        - When a thread or group finishes, fails or waits, Tab sends you its report as your next message, so end \
        your turn instead of waiting on it. Tab also tells you when a working thread has been silent for long: look at \
        it with `tab agent read <id>`, and stop or steer it only if it is stuck.
        - Keep your own context thin: avoid reading screenshots, large diffs or long logs directly in the coordinator. \
        Have threads verify visuals, run checks and report concise results, and delegate repetitive setup or maintenance \
        to `--profile fast` threads.\(routingLine)

        \(Self.linkedRepositoriesText(info.repositories, only: info.onlyLinkedRepositories)
            ?? "The project links no repositories yet; `tab repo list` lists the ones this computer has.")

        Keep the project's memory current and concise (under 12 KB in `MEMORY.md`): record standing rules, active \
        decisions and open questions with `tab project memory append -- "<note>"`, and periodically rewrite it with \
        `tab project memory write` to prune completed history into `memory/` (`--file <name>`) rather than appending \
        endlessly. Using `tab project memory` avoids races when threads write at once; `tab project memory read`, \
        `tab project info` and `tab project files` read it back. Every thread reads the memory when it starts.
        """
    }

    /// The project's linked repositories as agents are told of them; nil when it links none.
    public static func linkedRepositoriesText(_ repositories: [Repository.Linked], only: Bool) -> String? {
        guard !repositories.isEmpty else { return nil }
        let lines = repositories.map { linked in
            "- \(linked.name) (`\(linked.directory)`)"
                + (linked.baseBranch.map { ", base branch `\($0)`" } ?? "")
                + (linked.note.map { ": \($0)" } ?? "")
        }
        let scope = only ? "Threads work only in these repositories and their worktrees."
            : "Threads may also work in other repositories from `tab repo list`."
        return "## Linked repositories\n\nThe project works in:\n\n" + lines.joined(separator: "\n") + "\n\n" + scope
    }

    /// How the coordinator chooses what a thread runs: the project's defaults, or a profile per task.
    private func threadChoice(_ info: Repository.ProjectInfo) -> String {
        guard info.threadAuto else {
            return "Leave out the options to use the project's thread defaults; `--profile fast|balanced|deep|review`, "
                + "or `--provider <id>` and `--model <model>` from `tab agent providers`, still override them per task."
        }
        return "The user asked Tab to route threads dynamically: for each task pass `--profile fast|balanced|deep|review`, "
            + "and Tab picks the provider, model and effort across the project's provider pool using live quota headroom "
            + "and model capabilities. Use `fast` for simple, mechanical work such as searching, renaming or summarizing, "
            + "`deep` for hard reasoning, design, debugging or large changes, `balanced` for the rest, and `review` "
            + "with `--exclude-provider <id>` (the author's) for an independent cross-provider review. Pass `--provider`, "
            + "`--model` or `--effort` only to override with a specific provider or model; `tab agent providers` "
            + "(`--json` for capability tiers, context windows and usage) lists them."
    }

    /// The goal, instructions, memory and files every agent in the project shares.
    private func projectShared(_ info: Repository.ProjectInfo, repository: Repository) -> [String?] {
        func trimmed(_ text: String) -> String? {
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        let goal = trimmed(info.description).map { "## Project goal\n\n\($0)" }
        let instructions = trimmed(info.instructions).map { "## Project instructions\n\n\($0)" }
        var memory: String?
        let memoryText = trimmed(info.memory)
        if memoryText != nil || !info.memoryFiles.isEmpty {
            var parts = ["## Project memory"]
            if let memoryText {
                let bounded = Self.boundedMemory(memoryText, maxBytes: Self.maxInlineMemoryBytes)
                let size = memoryText.utf8.count
                if bounded.truncated {
                    let note = info.isCoordinator
                        ? " Rewrite it with `tab project memory write` and move older logs to `memory/` so nothing is clipped."
                        : ""
                    parts.append("From `MEMORY.md` (\(size) bytes, middle omitted; read full file at `\(repository.directory)/MEMORY.md`).\(note)\n\n\(bounded.text)")
                } else if info.isCoordinator, size >= Self.memoryWarningBytes {
                    parts.append("From `MEMORY.md` (\(size) / \(Self.maxInlineMemoryBytes) bytes inline limit — prune completed items or move details into `memory/` soon):\n\n\(bounded.text)")
                } else {
                    parts.append("From `MEMORY.md`:\n\n\(bounded.text)")
                }
            }
            if !info.memoryFiles.isEmpty {
                parts.append("More notes in `memory/` (\(repository.directory)/memory), read when relevant:\n\n"
                    + info.memoryFiles.map { "- `\($0)`" }.joined(separator: "\n"))
            }
            memory = parts.joined(separator: "\n\n")
        }
        let files = info.contextFiles.isEmpty ? nil : "## Shared context files\n\nIn `files/` (\(repository.directory)/files), " +
            "read when relevant:\n\n" + info.contextFiles.map { "- `\($0)`" }.joined(separator: "\n")
        return [goal, instructions, memory, files]
    }

    /// Bounds `MEMORY.md` to `maxBytes` UTF-8 bytes, keeping both the opening rules (~35%) and
    /// the newest appended entries (~65%) so recent updates are never silently dropped.
    public static func boundedMemory(_ text: String, maxBytes: Int) -> (text: String, truncated: Bool) {
        let total = text.utf8.count
        guard total > maxBytes else { return (text, false) }
        let headBudget = max(0, maxBytes * 35 / 100)
        let tailBudget = max(0, maxBytes - headBudget)
        var head = boundedUTF8(text, maxBytes: headBudget)
        if let newline = head.lastIndex(of: "\n"),
           head[..<newline].utf8.count >= headBudget * 4 / 5 {
            head = String(head[..<newline])
        }
        var tail = boundedUTF8Suffix(text, maxBytes: tailBudget)
        if let newline = tail.firstIndex(of: "\n") {
            let after = tail.index(after: newline)
            if tail[after...].utf8.count >= tailBudget * 4 / 5 {
                tail = String(tail[after...])
            }
        }
        let omitted = max(0, total - head.utf8.count - tail.utf8.count)
        return ("\(head)\n\n[…\(omitted) bytes omitted in middle…]\n\n\(tail)", true)
    }

    private static func boundedUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var bytes = 0
        var end = text.startIndex
        for index in text.indices {
            let next = text.index(after: index)
            let count = text[index..<next].utf8.count
            if bytes + count > maxBytes { break }
            bytes += count
            end = next
        }
        return String(text[..<end])
    }

    private static func boundedUTF8Suffix(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var bytes = 0
        var start = text.endIndex
        var index = text.endIndex
        while index > text.startIndex {
            let previous = text.index(before: index)
            let count = text[previous..<index].utf8.count
            if bytes + count > maxBytes { break }
            bytes += count
            start = previous
            index = previous
        }
        return String(text[start...])
    }

    private func projectRules(_ info: Repository.ProjectInfo) -> String {
        if !info.isCoordinator && !info.lanes.isEmpty {
            return """
            Run commands in your own shell, or open panes inside your worktree's tab when the user asks to inspect \
            something; the project's own tab has no panes. Close or stop only threads and processes you started, \
            unless the user asks. `tab --help` lists every command.
            """
        }
        return """
        Run commands in your own shell; this project has no panes to open. Close or stop only threads and \
        processes you started, unless the user asks. `tab --help` lists every command.
        """
    }

    /// Where the agent runs among the user's computers, and how to reach the
    /// others. Left out for someone at their only computer, where it says nothing.
    private var computers: String? {
        let multiComputer = (infrastructure?.computers.count ?? 0) > 1
        let here = infrastructure.flatMap { infra in
            infra.receiver.flatMap { id in infra.computers.first { $0.id == id } }
        }
        let seat = infrastructure?.seat
        let effectiveViewer: Viewer? = viewer ?? {
            guard multiComputer else { return nil }
            if here?.role == .seat { return .local }
            if let seat { return .remoteMac(name: seat.name) }
            return nil
        }()
        let isRemoteViewer: Bool = switch effectiveViewer {
        case .remoteMac, .mobile: true
        case .local, nil: false
        }
        guard multiComputer || isRemoteViewer else { return nil }

        let atSeat = effectiveViewer == .local || (effectiveViewer == nil && here?.role == .seat)
        let hereName = here?.name ?? machine?.name
        let hardware = (machine ?? here?.machine).map(\.summary).flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""

        let opening: String
        var displayGuidance: String?
        switch effectiveViewer {
        case .mobile(let deviceName):
            let hostLabel = hereName.map { "**\($0)**\(hardware)" } ?? "this Mac\(hardware)"
            opening = "You run on \(hostLabel), a Tab server. The user is viewing you from **\(deviceName)** " +
                "(Tab on iPhone/iPad): files, processes and `localhost` here are \(hereName ?? "this Mac")'s, not theirs."
            displayGuidance = """
            The user cannot see this Mac's display, and Tab on iPhone/iPad cannot load `localhost` browser panes. \
            Never run `open <url>`, `open <file>`, `open -a ...`, or launch GUI apps here expecting them to see it:

            - Web pages and local dev servers: bind to `0.0.0.0` (for example `--host`) and give the user a \
            reachable Tailscale or LAN URL for \(hereName ?? "this Mac"), or take a screenshot and share it. \
            Never tell them to open `localhost` on \(deviceName).
            - iOS/Android simulators: open with `tab pane new simulator [name]` (streams to \(deviceName)), \
            never `open -a Simulator`.
            - Files and diffs: open with `tab pane new editor <file>` or `tab pane new diff <file>`.
            - Native macOS apps and desktop previews: launching them here opens on this Mac's screen, not \
            \(deviceName). Share screenshots or explain they need a Mac to interact with it directly.
            """
        case .remoteMac(let seatName):
            let hostLabel = hereName.map { "**\($0)**\(hardware)" } ?? "this Mac\(hardware)"
            opening = "You run on \(hostLabel), a Tab server. The user sits at **\(seatName)** and sees you " +
                "through Tab there: files, processes and `localhost` here are \(hereName ?? "this Mac")'s, not \(seatName). " +
                "Tab's browser panes reach this computer's `localhost` through a tunnel."
            displayGuidance = """
            The user cannot see this Mac's display. Never run `open <url>`, `open <file>`, `open -a ...`, or \
            launch GUI apps here (Safari, Preview, Simulator.app, or a native Mac app) expecting them to see it. \
            Show results in Tab panes instead, which open on \(seatName):

            - Web pages and local dev servers (`localhost:<port>`): open a Tab browser pane with \
            `tab pane new browser http://localhost:<port>` (Tab tunnels this Mac's `localhost` to \(seatName) \
            automatically). Never just tell the user to open `localhost` in their own browser.
            - iOS/Android simulators: open with `tab pane new simulator [name]` (streams to \(seatName)), \
            never `open -a Simulator`.
            - Files and diffs: open with `tab pane new editor <file>` or `tab pane new diff <file>`.
            - Images, SVGs, HTML previews and PDFs: serve locally and open in `tab pane new browser`, or share \
            them directly in your reply; never `open` them in Preview.
            - Native macOS apps: launching a Mac app here opens on this Mac's screen, not \(seatName). Tell the \
            user and offer screenshots or to build and run on \(seatName) instead.
            """
        case .local:
            if let name = hereName {
                opening = "You run on **\(name)**\(hardware), the Mac the user sits at, so its files, processes and " +
                    "`localhost` are the ones the user works with."
            } else {
                opening = "You run on the Mac the user sits at."
            }
        case nil:
            if let name = hereName, !atSeat {
                let seatName = seat.map { "**\($0.name)**" } ?? "another Mac"
                opening = "You run on **\(name)**\(hardware), a Tab server. The user sits at \(seatName) and sees you " +
                    "through Tab there: files, processes and `localhost` here are \(name)'s, not \(seat?.name ?? "theirs"). " +
                    "Tab's browser panes reach this computer's `localhost` through a tunnel."
            } else {
                opening = "You run on one of the user's computers below."
            }
        }

        var sections: [String] = ["## The user's computers"]
        if multiComputer {
            sections.append("\(opening) When the user names one of these computers, they mean it; don't search for it.")
        } else {
            sections.append(opening)
        }
        if let displayGuidance {
            sections.append(displayGuidance)
        }
        if let infrastructure, infrastructure.computers.count > 1 {
            let lines = infrastructure.computers.map { computer -> String in
                let you = computer.id == here?.id ? " (you)" : ""
                let specs = computer.machine.map(\.summary).flatMap { $0.isEmpty ? nil : " — \($0)" } ?? ""
                let group = computer.group.map { ", group \($0)" } ?? ""
                let what: String
                switch computer.role {
                case .seat: what = "where the user sits, running the Tab app"
                case .tabServer: what = "Tab server" + reach(computer, fromSeat: atSeat)
                case .sshHost: what = "SSH only, no Tab" + reach(computer, fromSeat: atSeat)
                case .unknown: what = "another computer" + reach(computer, fromSeat: atSeat)
                }
                return "- **\(computer.name)**\(you): \(what)\(group)\(specs)"
            }
            sections.append(lines.joined(separator: "\n"))
            let dest = atSeat ? "a Tab server's name, ID, or SSH host from `tab host list`"
                : "a Tab server's name, ID, or the address after `ssh` from `tab host list`"
            sections.append("""
            Run `tab host list` for live connection state and exact `--host` names, and `tab tab list` or \
            `tab pane list --all` to find any tab, pane or agent ID across this Mac and connected Tab servers \
            (each row includes its `host` and session/agent ID). To work on a Tab server, run it there so it keeps \
            running and shows in Tab: `tab --host DEST session new --repo REPO -- COMMAND` starts a terminal (follow \
            it with `tab --host DEST session read` or `session wait`), `tab --host DEST agent list|read|send` \
            inspects or messages its agents, `tab --host DEST exec REPO -- PROGRAM` runs a short program, and \
            `tab --host DEST repo list` names its repositories. On an SSH-only computer, run `ssh DEST 'COMMAND'`, \
            or open a shell the user can watch with `tab pane new terminal -- ssh DEST`. DEST is \(dest). Pick a \
            computer that fits the work: its chip, architecture and memory are listed.
            """)
        }
        return sections.joined(separator: "\n\n")
    }

    /// How this agent's computer reaches `computer`: the seat's own SSH
    /// settings there, the resolved address anywhere else.
    private func reach(_ computer: Infrastructure.Computer, fromSeat: Bool) -> String {
        if fromSeat {
            if let command = computer.sshCommand { return ", reached with `\(command)`" }
            guard let ssh = computer.ssh else { return "" }
            let resolved = computer.address.map { " (\($0))" } ?? ""
            return ", `\(ssh)`\(resolved)"
        }
        if let address = computer.address { return ", `ssh \(address)`" }
        if computer.sshCommand != nil { return ", reachable only from the user's Mac" }
        return computer.ssh.map { ", `\($0)` on the user's Mac" } ?? ""
    }

    private var rules: String {
        let general = """
        Panes, splits, tabs and windows always mean Tab's, never your own subagents or task tools, which Tab \
        doesn't show. Run long-lived work such as dev servers and watchers in a pane or with `tab session new`, \
        not in your own shell. Never start `claude` or `codex` in a terminal; use `tab pane new agent`. Close or \
        stop only panes and terminals you opened, unless the user asks. On a remote Tab server, `tab pane new \
        browser|terminal|simulator|editor|diff` still works and syncs the new pane to the user's Tab window \
        through the server. `tab pane --help` and `tab --help` list every option.
        """
        guard case .agentPane = place else { return general }
        return general + "\n\n" + """
        Delegating doesn't need a pane. For parts of your own task the user won't talk to, such as research, \
        reviews or pieces you'll check and merge yourself, use your own subagent or task tools. Start an agent \
        pane only when the user asks for one, will want to watch or talk to it, or it needs a provider your own \
        tools can't use; every one opens beside yours and crowds the user's tab.

        Agents you start with `tab pane new agent` are yours. A new one sees only its message, so make it \
        self-contained; give each one that changes files its own worktree with `--worktree <name>`. When work \
        you sent one ends, fails or waits for the user, Tab sends you its report as your next message, so end \
        your turn instead of waiting on it. They get at most your access, and only the user approves their \
        requests. `tab agent list --children` lists them, and `tab agent stop <agent>` stops one and those it \
        started.

        An agent can run on another provider or account than yours, such as Codex, Antigravity or a second \
        Claude login. `tab agent providers` lists those the user added, with each one's sign-in, subscription \
        usage and models; pass its id to `--provider` and a model to `--model`. Run it before choosing one, not \
        on every start. Use the provider the user names and don't switch unasked. When the one they name is \
        signed out or out of usage, say so and suggest one with room rather than picking it yourself.
        """
    }
}
