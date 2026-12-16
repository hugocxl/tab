import Foundation
import TabCommon
import TabProtocol

/// What a card's tab is doing, in the desktop sidebar's order of precedence.
public enum CardStatus: Hashable, Sendable {
    case idle
    case working
    /// An agent waits for an answer, or something unread happened.
    case attention
    case error
    case paused
    /// Idle, with shells an agent left running in the background.
    case background
    /// A terminal runs a command.
    case running
}

/// One pane in a card's list, as the desktop sidebar lists it: what it is,
/// its title and what it is doing.
public struct CardPane: Hashable, Sendable {
    public enum Status: Hashable, Sendable {
        case idle
        case working
        /// A terminal's progress report, 0...100.
        case progress(Int)
        /// Waiting for you.
        case blocked
        /// Finished with an unread event.
        case done
        case error
        case paused
        /// Idle, with shells the agent left running in the background.
        case background
        /// A terminal runs a command, such as a script or a server.
        case running

        /// How much the status asks for the user's eye, for the card's title
        /// row to show the most pressing of its panes'.
        var urgency: Int {
            switch self {
            case .idle: 0
            case .background: 1
            case .running: 2
            case .done: 3
            case .paused: 4
            case .working, .progress: 5
            case .error: 6
            case .blocked: 7
            }
        }
    }

    /// What a pane says its tab is about, for the card's title, in the order
    /// the title prefers them.
    public enum Topic: Hashable, Sendable {
        case task(String)
        case command(String)
        case page(String)
        case simulator(String)
        case file(String)
        case folder(String)

        var rank: Int {
            switch self {
            case .task: 0
            case .command: 1
            case .page: 2
            case .simulator: 3
            case .file: 4
            case .folder: 5
            }
        }
    }

    /// A pane's mark, as the desktop sidebar's rows choose it.
    public enum Icon: Hashable, Sendable {
        /// The kind's own glyph, such as a browser's or a simulator's.
        case kind(PaneKind)
        /// The agent's logo.
        case agent(AgentProvider)
        /// A terminal's foreground command: a brand's mark or a tool's glyph.
        case command(AppIcon)
        /// An editor's or diff's file, drawn with its file type's icon.
        case file(String)
        /// A UI glyph, such as a project's icon.
        case symbol(AppIcon)

        /// The icon drawn.
        public var mark: AppIcon {
            switch self {
            case .kind(let kind): kind.glyph
            case .agent(let provider): provider.mark
            case .command(let icon): icon
            case .file(let name): FileTypeIcon.resolve(name).icon
            case .symbol(let icon): icon
            }
        }

        /// The mark's color; a command's tool glyph takes the terminal's green.
        public var hue: IconHue {
            switch self {
            case .command(let icon): icon.signatureHue ?? .green
            case .file(let name): FileTypeIcon.resolve(name).hue
            case .kind, .agent, .symbol: mark.signatureHue ?? .gray
            }
        }

        /// Where the artwork comes from: logos and file types from
        /// @hugocxl/icons, every other glyph from SF Symbols.
        public var artwork: AppIcon.Artwork {
            switch self {
            case .agent, .file: .mark
            case .kind, .command, .symbol: .stroke
            }
        }
    }

    public var id: PaneId
    /// The pane's mark: its kind's, its agent's, its terminal's command's
    /// or its file's.
    public var icon: Icon
    /// The mark's color.
    public var hue: IconHue { icon.hue }
    public var title: String
    /// The muted text after the title: an idle shell's folder, as `~/repos/tab`.
    public var detail: String?
    public var status: Status
    /// When the pane's agent started its turn, while it works, waits or is
    /// held up, or when its terminal's command started.
    public var workingSince: Date?
    public var topic: Topic?

    /// The topic as a card title; a folder reads as its shell, which the
    /// folder follows.
    var topicText: String {
        switch topic {
        case .task(let text)?, .command(let text)?, .page(let text)?, .simulator(let text)?, .file(let text)?: text
        case .folder?, nil: title
        }
    }
}

/// One card of the tab list, as the desktop sidebar's Open Tabs layout shows
/// it: what the tab is about, every pane and what it is doing, then the
/// folder or branch and the repository.
public struct TabCard: Identifiable, Hashable, Sendable {
    public var id: TabId { tab.id }
    public var server: ServerId
    public var repository: RepositoryDescriptor
    public var tab: Tab
    /// What the tab is about, whichever pane is focused.
    public var title: String
    /// Every pane, in reading order.
    public var rows: [CardPane]
    /// The location row's first word: the repository or worktree name. Nil for
    /// a Home tab, whose shells show their folders after their names.
    public var location: String?
    public var branch: String?
    public var base: String?
    public var baseAhead: UInt64?
    /// A repository's own checkout, beside its worktrees.
    public var primary: Bool
    public var status: CardStatus
    /// The repository row: the root repository's name; nil for Home.
    public var repositoryName: String?
    /// Whose icon the repository row shows.
    public var iconRepository: RepositoryId?
    public var panes: [PaneSummary]
    /// The card's Mac isn't connected: the card shows dimmed until it is.
    public var offline: Bool = false
    /// A project's threads at work, waiting or failed, as the desktop's project card lists
    /// them under its name: those waiting on you first. Tapping one opens the project.
    public var threads: [CardPane] = []

    /// The pane the card's title row stands for: a lone pane, else the most
    /// pressing one, else the one the title names, else the first. Several
    /// panes list their own folders and running times, so the title row
    /// leaves them out.
    public var lead: CardPane? { Self.lead(rows: rows, title: title) }

    static func lead(rows: [CardPane], title: String) -> CardPane? {
        guard rows.count > 1 else { return rows.first }
        let pressing = rows.filter { $0.status != .idle }.max { $0.status.urgency < $1.status.urgency }
        guard var lead = pressing ?? rows.first(where: { $0.topicText == title }) ?? rows.first else { return nil }
        lead.detail = nil
        lead.workingSince = nil
        return lead
    }
}

/// One repository's open tabs, as the desktop sidebar's Repositories layout groups
/// them under the repository's header, its worktrees' tabs included.
public struct TabGroup: Hashable, Sendable {
    /// Nil for Home, whose tabs lead the list without a header.
    public var repository: RepositoryDescriptor?
    public var cards: [TabCard]

    public init(repository: RepositoryDescriptor?, cards: [TabCard]) {
        self.repository = repository
        self.cards = cards
    }
}

/// A pane as a tab view lists it.
public struct PaneSummary: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case terminal
        case agent(AgentChatProvider)
        case simulator
        /// Browser, editor or diff: shown on the Mac only.
        case other
    }

    public var id: PaneId
    public var kind: Kind
    public var title: String
}

extension ServerModel {
    /// Every open tab, oldest first, as the desktop's Open Tabs sidebar lists
    /// them: Home's tabs and each repository or worktree with a tab. Tabs saved
    /// before Tab recorded when they opened come first, in grouped order.
    public var cards: [TabCard] {
        guard let board, let home else { return [] }
        let tabsByRepository = Dictionary(board.repositories.map { ($0.repository, $0.tabs) }, uniquingKeysWith: { first, _ in first })
        var ordered: [(TabCard, Date?)] = []
        if let homeRepository = repository(home) {
            for tab in tabsByRepository[home] ?? [] where !tab.panes.isEmpty {
                ordered.append((card(tab, in: homeRepository, root: homeRepository), tab.createdAt))
            }
        }
        let known = Set(repositories.map(\.id))
        let parents = repositories.filter { !$0.home && ($0.parentId.map { !known.contains($0) } ?? true) }
        for parent in parents {
            for repository in [parent] + repositories.filter({ $0.parentId == parent.id }) {
                let tabs = (tabsByRepository[repository.id] ?? []).filter { !$0.panes.isEmpty }
                guard let tab = tabs.first else { continue }
                let opened = tabs.contains { $0.createdAt == nil } ? nil : tabs.compactMap(\.createdAt).min()
                ordered.append((card(tab, in: repository, root: parent), opened))
            }
        }
        return ordered.enumerated().sorted { left, right in
            switch (left.element.1, right.element.1) {
            case let (l?, r?) where l != r: return l < r
            case (nil, _?): return true
            case (_?, nil): return false
            default: return left.offset < right.offset
            }
        }.map(\.element.0)
    }

    /// The open tabs of Home, repositories and worktrees: `cards` without
    /// the projects'.
    public var repositoryCards: [TabCard] {
        cards.filter { !$0.repository.isProject }
    }

    /// Each project's tab not archived, oldest first, as the desktop's
    /// Projects section lists them.
    public var projectCards: [TabCard] {
        Self.projectCards(cards, projects: projects)
    }

    static func projectCards(_ cards: [TabCard], projects: [ProjectId: ProjectConfig]) -> [TabCard] {
        cards.filter { $0.repository.isProject && projects[$0.repository.id]?.archived != true }
    }

    /// `cards` grouped by repository, as the desktop's Repositories layout groups
    /// them: Home's first, then each repository in the server's order with its
    /// worktrees', each group keeping the Open Tabs order. A repository with no
    /// card listed is left out.
    public func groups(_ cards: [TabCard]) -> [TabGroup] {
        Self.groups(cards, repositories: repositories)
    }

    static func groups(_ cards: [TabCard], repositories: [RepositoryDescriptor]) -> [TabGroup] {
        var home: [TabCard] = []
        var byRoot: [RepositoryId: [TabCard]] = [:]
        for card in cards {
            guard let root = card.iconRepository else {
                home.append(card)
                continue
            }
            byRoot[root, default: []].append(card)
        }
        var groups = home.isEmpty ? [] : [TabGroup(repository: nil, cards: home)]
        for repository in repositories {
            guard let cards = byRoot[repository.id] else { continue }
            groups.append(TabGroup(repository: repository, cards: cards))
        }
        return groups
    }

    private func card(_ tab: Tab, in repository: RepositoryDescriptor, root: RepositoryDescriptor) -> TabCard {
        let git = repository.home ? nil : gitSummaries[repository.id] ?? nil
        let branch = git?.branch.flatMap { $0 == repository.name ? nil : $0 }
        // A repository's own checkout, as the desktop marks it.
        let primary = !repository.home && repository.parentId == nil && git != nil
        let rows = tab.layout.leaves.compactMap { tab.pane($0).map(row) }
        if repository.isProject {
            // A project's card is one row named for the project and led by its icon, as the
            // desktop's is, with no folder or repository row.
            let row = projectRow(repository, panes: rows)
            return TabCard(
                server: id, repository: repository, tab: tab, title: row.title,
                rows: [row], location: nil, branch: nil, base: nil, baseAhead: nil, primary: false,
                status: status(of: [row]), repositoryName: nil, iconRepository: nil,
                panes: tab.panes.map { summary(of: $0) }, offline: !isConnected,
                threads: threadRows(repository.id)
            )
        }
        return TabCard(
            server: id, repository: repository, tab: tab,
            // A worktree's branch usually names the feature it is for.
            title: Self.title(rows: rows, customTitle: tab.customTitle, branch: repository.home || primary ? nil : branch),
            rows: rows,
            // A Home tab's folder follows its shell's name in the title or pane rows.
            location: repository.home ? nil : repository.name,
            branch: branch, base: git?.base, baseAhead: git?.baseAhead, primary: primary,
            status: status(of: rows),
            repositoryName: repository.home ? nil : root.name, iconRepository: repository.home ? nil : root.id,
            panes: tab.panes.map { summary(of: $0) },
            offline: !isConnected
        )
    }

    /// `tab`'s panes in reading order, as its card lists them, for a tab
    /// view's pane switcher to show the same icons and statuses.
    public func rows(of tab: Tab) -> [CardPane] {
        tab.layout.leaves.compactMap { tab.pane($0).map(row) }
    }

    private func row(_ pane: Pane) -> CardPane {
        let session = pane.content.activitySession
        let agent = session.flatMap(agentActivity)
        var icon = CardPane.Icon.kind(.terminal)
        var title: String
        var detail: String?
        var topic: CardPane.Topic?
        switch pane.content {
        case .agent(let session, let seed):
            // As on the desktop: the agent this pane chose for its next message, else the one it started with.
            let provider = (agentController(session)?.selection.provider ?? seed).activityProvider
            icon = .agent(provider)
            // A chat's task is its opening message, so tidy it into a title.
            let task = agent?.title.flatMap { $0 == "Agent" ? nil : Self.chatTopic($0) }
            title = task ?? provider.displayName
            topic = task.map { .task($0) }
            // What the agent says it is doing, as the desktop shows it.
            detail = agent?.note
        case .editor(let path), .diff(let path, _):
            let file = Self.basename(path)
            icon = .file(file)
            title = pane.content.nativeTitle ?? file
            topic = .file(title)
        case .browser:
            icon = .kind(.browser)
            title = pane.content.defaultTitle
        case .simulator:
            icon = .kind(.simulator)
            title = pane.content.defaultTitle
            topic = .simulator(title)
        case .terminal(let session):
            let value = session.flatMap { metadata[$0] }
            let text = value?.title.trimmingCharacters(in: .whitespaces) ?? ""
            let shell = value?.process.flatMap { $0.isShell ? $0.name : nil } ?? "shell"
            icon = .command(TerminalCommandIcon.icon(for: value?.process))
            if let agent {
                icon = .agent(agent.provider)
                // A terminal agent titles its terminal with a summary of its task.
                let task = agent.title.flatMap { Self.taskTitle($0, provider: agent.provider) } ?? Self.taskTitle(text, provider: agent.provider)
                title = task ?? agent.provider.displayName
                topic = task.map { .task($0) }
            } else if let directory = Self.idleDirectory(text) {
                title = shell
                detail = Self.idlePath(text)
                topic = .folder(directory)
            } else if text.isEmpty {
                title = value == nil ? "Terminal" : shell
            } else {
                title = Self.command(text)
                topic = .command(title)
            }
        }
        let status = paneStatus(session: session, agent: agent)
        let started: UInt64? = switch status {
        case .working, .blocked, .paused: agent?.workingSince
        case .running: session.flatMap { metadata[$0]?.processSince }
        default: nil
        }
        let since = started.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
        return CardPane(id: pane.id, icon: icon, title: title, detail: detail, status: status, workingSince: since, topic: topic)
    }

    /// What a tab is about, the same whichever pane is focused: its custom
    /// title, else the task of its lead agent (the one waiting for you, else
    /// working, else the first), its worktree's branch, then the first
    /// command, page, simulator, file or folder its panes show.
    static func title(rows: [CardPane], customTitle: String?, branch: String?) -> String {
        if let customTitle = customTitle?.trimmingCharacters(in: .whitespaces), !customTitle.isEmpty { return customTitle }
        let agents = rows.filter { if case .task = $0.topic { true } else { false } }
        let lead = agents.first { $0.status == .blocked || $0.status == .error } ?? agents.first { $0.status == .working } ?? agents.first
        if let lead { return lead.topicText }
        if let branch { return branch }
        let best = rows.filter { $0.topic != nil }.min { ($0.topic?.rank ?? 0) < ($1.topic?.rank ?? 0) }
        return best?.topicText ?? rows.first?.title ?? "Empty tab"
    }

    /// What one pane is doing, by the desktop's rules: a failed turn is an
    /// error rather than a wait for you, a message on its way already counts
    /// as work, and a usage limit or a paused queue holds an agent up.
    private func paneStatus(session: SessionId?, agent: AgentActivity?) -> CardPane.Status {
        guard let session else { return .idle }
        if agentController(session)?.submitting == true { return .working }
        if agent?.condition == .failed { return .error }
        if agent?.state == .blocked { return .blocked }
        if let report = progress[session]?.progress {
            switch report.state {
            case .error: return .error
            case .paused: return .paused
            default: return report.percent.map { .progress(Int($0)) } ?? .working
            }
        }
        if agent?.condition == .paused { return .paused }
        if agent?.state == .working { return .working }
        // An agent's own program is the agent, idle or not.
        if agent == nil, Self.runsCommand(metadata[session]?.process) { return .running }
        switch activity.events.first(where: { !$0.read && $0.session == session })?.kind {
        case .attention?: return .blocked
        case .failed?: return .error
        case .some: return .done
        case nil: break
        }
        if agent?.condition == .background { return .background }
        return .idle
    }

    /// Whether a terminal runs a program in front of its shell that works on
    /// its own, such as a script, a build or a server, rather than one that
    /// waits for typing, such as an editor, a pager or a remote shell.
    static func runsCommand(_ process: ForegroundProcess?) -> Bool {
        guard let process, !process.isShell else { return false }
        var name = String(process.name.split(separator: "/").last ?? "").lowercased()
        if name.hasPrefix("-") { name.removeFirst() }
        return !name.isEmpty && !interactivePrograms.contains(name)
    }

    private static let interactivePrograms: Set<String> = [
        "vim", "nvim", "vi", "view", "nano", "micro", "emacs", "hx", "helix", "kak",
        "less", "more", "most", "man", "top", "htop", "btop", "atop", "glances", "watch",
        "ssh", "mosh", "mosh-client", "telnet", "tmux", "screen", "zellij",
        "lazygit", "lazydocker", "tig", "ranger", "nnn", "yazi", "lf", "mc", "fzf", "k9s",
        "psql", "mysql", "sqlite3", "redis-cli", "mongosh",
        "claude", "codex", "opencode", "cursor-agent", "copilot", "droid", "gemini", "aider", "amp", "kiro-cli",
    ]

    /// A project's card row: its icon and name, the most pressing of what its coordinator,
    /// its panes and its threads are doing, and what its coordinator says, else how
    /// many threads work or wait. As on the desktop, only work, waits and failures in
    /// threads lift the card: the coordinator owns the project's unread reply.
    private func projectRow(_ repository: RepositoryDescriptor, panes: [CardPane]) -> CardPane {
        let config = projects[repository.id]
        let coordinator = config?.coordinatorSession
        let agent = coordinator.flatMap(agentActivity)
        var statuses = panes.map(\.status)
        if let coordinator { statuses.append(paneStatus(session: coordinator, agent: agent)) }
        let threads = (projectThreads[repository.id] ?? []).filter { !$0.archived }.map { threadStatus($0) }
        let lifted = Self.liftingThreads(threads)
        statuses += lifted
        let lead = statuses.max { $0.urgency < $1.urgency } ?? .idle
        let since: Date? = switch lead {
        case .working, .blocked, .paused: agent?.workingSince.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
        default: nil
        }
        // The threads at work list under the name, so only the coordinator's note shows here.
        let note = agent?.note.flatMap { $0.isEmpty ? nil : $0 }
        return CardPane(id: PaneId(uuid: repository.id.uuid), icon: .symbol(ProjectIconCatalog.icon(for: config?.icon)),
                        title: config?.name ?? repository.name, detail: note, status: lead, workingSince: since, topic: nil)
    }

    /// A project's threads that work, wait or failed, as rows: waiting ones first, each
    /// group in the thread list's order.
    func threadRows(_ project: ProjectId) -> [CardPane] {
        let rows = (projectThreads[project] ?? []).filter { !$0.archived }.compactMap { thread -> CardPane? in
            let status = threadStatus(thread)
            guard !Self.liftingThreads([status]).isEmpty else { return nil }
            let since = agentActivity(thread.id)?.workingSince.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
            return CardPane(id: PaneId(uuid: thread.id.uuid), icon: .agent(thread.provider.activityProvider),
                            title: thread.title.isEmpty ? "Untitled thread" : thread.title, detail: nil, status: status,
                            workingSince: status == .working ? since : nil, topic: nil)
        }
        let waiting = rows.filter { $0.status == .blocked || $0.status == .error }
        return waiting + rows.filter { $0.status != .blocked && $0.status != .error }
    }

    /// What a project's thread is doing: its live activity once the server reports
    /// it, else what the project's thread list said.
    func threadStatus(_ thread: ProjectThread) -> CardPane.Status {
        if let agent = agentActivity(thread.id) { return paneStatus(session: thread.id, agent: agent) }
        return Self.listedStatus(thread)
    }

    /// A thread's status from the thread list alone.
    static func listedStatus(_ thread: ProjectThread) -> CardPane.Status {
        switch thread.status {
        case .working: return .working
        case .waiting: return .blocked
        case .failed: return .error
        case .idle, .closed: break
        }
        switch thread.attention {
        case .needsApproval?, .needsInput?: return .blocked
        case .failed?: return .error
        case .finished?: return .done
        default: return .idle
        }
    }

    /// The thread statuses that lift a project's card: work, waits and failures.
    static func liftingThreads(_ statuses: [CardPane.Status]) -> [CardPane.Status] {
        statuses.filter {
            switch $0 {
            case .blocked, .error, .working, .progress, .paused: true
            default: false
            }
        }
    }

    public func summary(of pane: Pane) -> PaneSummary {
        switch pane.content {
        case .terminal(let session):
            return PaneSummary(id: pane.id, kind: .terminal, title: session.map(terminalTitle) ?? "Terminal")
        case .agent(let session, let provider):
            let task = agentActivity(session)?.title ?? ""
            return PaneSummary(id: pane.id, kind: .agent(provider), title: task.isEmpty || task == "Agent" ? "Agent" : task)
        case .simulator:
            return PaneSummary(id: pane.id, kind: .simulator, title: pane.content.defaultTitle)
        default:
            return PaneSummary(id: pane.id, kind: .other, title: pane.content.defaultTitle)
        }
    }

    private func terminalTitle(_ session: SessionId) -> String {
        guard let value = metadata[session] else { return "Terminal" }
        if !value.title.isEmpty { return Self.withoutHost(value.title) }
        if let process = value.process, !process.isShell { return process.name }
        return Self.abbreviate(value.directory)
    }

    /// The most pressing of the tab's panes' statuses, as the desktop sidebar
    /// ranks them.
    private func status(of rows: [CardPane]) -> CardStatus {
        switch rows.map(\.status).max(by: { $0.urgency < $1.urgency }) ?? .idle {
        case .blocked, .done: .attention
        case .error: .error
        case .working, .progress: .working
        case .paused: .paused
        case .background: .background
        case .running: .running
        case .idle: .idle
        }
    }

    // MARK: Titles, read as the desktop reads them

    /// `~/code/tab` for a folder in the server's home.
    public static func abbreviate(_ path: ServerPath) -> String {
        let value = path.rawValue
        if let range = value.range(of: #"^/Users/[^/]+"#, options: .regularExpression) {
            return "~" + value[range.upperBound...]
        }
        return value
    }

    /// Drops the `(host) ` prefix some prompts put before the folder or command.
    static func withoutHost(_ title: String) -> String {
        guard title.hasPrefix("("), let close = title.range(of: ") ") else { return title }
        let host = title[title.index(after: title.startIndex)..<close.lowerBound]
        guard !host.isEmpty, !host.contains(where: \.isWhitespace) else { return title }
        return String(title[close.upperBound...]).trimmingCharacters(in: .whitespaces)
    }

    /// An idle shell titles its terminal with its folder, as `user@host:dir`,
    /// `(host) dir` or a bare path; returns the folder's last component.
    static func idleDirectory(_ title: String) -> String? {
        guard let path = idlePath(title) else { return nil }
        if path == "/" { return "/" }
        if let slash = path.lastIndex(of: "/"), path.index(after: slash) < path.endIndex {
            return String(path[path.index(after: slash)...])
        }
        return path
    }

    /// An idle shell's folder as its title gives it, such as `~/repos/tab`.
    static func idlePath(_ title: String) -> String? {
        let title = withoutHost(title.trimmingCharacters(in: .whitespaces))
        var directory: Substring
        if title.hasPrefix("~") || title.hasPrefix("/") {
            if title.contains(where: \.isWhitespace) { return nil }
            directory = Substring(title)
        } else {
            guard let at = title.firstIndex(of: "@") else { return nil }
            let user = title[..<at]
            let rest = title[title.index(after: at)...]
            guard let colon = rest.firstIndex(of: ":") else { return nil }
            let host = rest[..<colon]
            directory = rest[rest.index(after: colon)...]
            if user.isEmpty || host.isEmpty || user.contains(where: \.isWhitespace) || host.contains(where: \.isWhitespace) {
                return nil
            }
        }
        guard !directory.isEmpty else { return nil }
        while directory.count > 1, directory.hasSuffix("/") { directory = directory.dropLast() }
        return String(directory)
    }

    /// The agent's task from its terminal title, without spinner glyphs; nil
    /// when the title only names the agent.
    static func taskTitle(_ title: String, provider: AgentProvider) -> String? {
        let task = title.drop { !$0.isLetter && !$0.isNumber }.trimmingCharacters(in: .whitespaces)
        guard !task.isEmpty, task.caseInsensitiveCompare(provider.displayName) != .orderedSame,
              task.caseInsensitiveCompare(provider.rawValue) != .orderedSame, task != "Claude Code"
        else { return nil }
        return task
    }

    private static let leadIns = [
        "hey", "hi", "hello", "ok", "okay", "so", "now", "also", "please", "pls",
        "can you", "could you", "would you", "will you", "can we", "could we", "do you know",
        "i want you to", "i want to", "i need you to", "i need to", "i'd like you to", "i would like you to",
        "i'd like to", "let's", "lets", "help me",
    ]

    /// A chat's opening message as a title: its first sentence without the
    /// greeting or request around it, capitalized. "can you write a lorem
    /// ipsum? thanks" reads "Write a lorem ipsum". Nil when nothing is left,
    /// as from "hi".
    static func chatTopic(_ message: String) -> String? {
        var text = message.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        // The first sentence ends at punctuation followed by a space or the end.
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            if ".?!".contains(text[index]), next == text.endIndex || text[next] == " ", text.distance(from: text.startIndex, to: index) >= 8 {
                text = String(text[..<index])
                break
            }
            index = next
        }
        let trim = CharacterSet(charactersIn: " ,.?!:;").union(.whitespaces)
        text = text.trimmingCharacters(in: trim)
        var stripped = true
        while stripped {
            stripped = false
            let lower = text.lowercased()
            for lead in leadIns where lower == lead || lower.hasPrefix(lead + " ") || lower.hasPrefix(lead + ",") {
                text = String(text.dropFirst(lead.count)).trimmingCharacters(in: trim)
                stripped = true
                break
            }
        }
        guard text.count >= 3 else { return nil }
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// A running command's terminal title without the host before it or the
    /// folder some shells append: "htop — ~/repos" reads "htop".
    static func command(_ title: String) -> String {
        let command = withoutHost(title)
        guard let dash = command.range(of: " — ", options: .backwards) else { return command }
        let folder = command[dash.upperBound...]
        guard folder.hasPrefix("~") || folder.hasPrefix("/") else { return command }
        return String(command[..<dash.lowerBound]).trimmingCharacters(in: .whitespaces)
    }

    static func basename(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    /// How long a turn has run: `43s` under a minute, `3m` under an hour, then `1h 3m`.
    public static func elapsedText(_ seconds: TimeInterval) -> String {
        let total = Int(max(seconds, 0))
        if total < 60 { return "\(total)s" }
        let minutes = total / 60
        if minutes < 60 { return "\(minutes)m" }
        return "\(minutes / 60)h \(minutes % 60)m"
    }

    /// Seconds until `elapsedText` changes.
    public static func secondsUntilElapsedChanges(_ seconds: TimeInterval) -> TimeInterval {
        let seconds = max(seconds, 0)
        let step: TimeInterval = seconds < 60 ? 1 : 60
        return step - seconds.truncatingRemainder(dividingBy: step)
    }
}
