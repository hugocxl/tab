import AppKit
import Combine
import TabClient
import TabCore
import TabProtocol

/// Answers every palette page from the model: commands, files, Find in
/// Files, branches, changes, worktrees, terminals, repositories, workspaces,
/// themes and Open Repository. Lists that come from a server load once per
/// opening and refresh the page when they arrive.
@MainActor
final class PaletteSource: PaletteDataSource {
    unowned let model: AppModel
    weak var palette: PaletteController?
    weak var actions: WindowActions?
    /// Runs a shortcut's action as its key would.
    var perform: ((ShortcutId) -> Void)?

    private var files: [RepositoryId: Loadable<[String]>] = [:]
    private var branches: [RepositoryId: Loadable<[GitBranch]>] = [:]
    private var changes: [RepositoryId: Loadable<[GitFile]>] = [:]
    private var sessions: [RepositoryId: Loadable<[RepositorySession]>] = [:]
    private var find = FindState()
    private let folders = FolderSearch()
    private var subscription: AnyCancellable?
    private var waitingForFolders: Set<ServerId> = []

    enum Loadable<Value> {
        case loading
        case loaded(Value)
        case failed(String)

        var value: Value? {
            if case .loaded(let value) = self { return value }
            return nil
        }
    }

    struct FindState {
        var caseSensitive = false
        var regex = false
        var query = ""
        var result: Loadable<ContentSearchResult>?
        var task: Task<Void, Never>?
    }

    init(model: AppModel) {
        self.model = model
        folders.onChange = { [weak self] in self?.palette?.refresh(.addRepository(.local)) }
        subscription = model.changes.sink { [weak self] _ in
            guard let self else { return }
            for server in self.waitingForFolders where self.model.connectionState(server).isReady {
                let path = self.remoteFolders[server]?.path
                self.loadRemoteFolders(server, path: path?.isEmpty == false ? path : nil)
            }
        }
    }

    private var current: Repository { model.currentRepository }

    /// Fuzzy ranking for a query; the list's own order without one.
    private func rankKeepingOrder<Item>(_ items: [Item], key: (Item) -> String, query: String, limit: Int) -> [Fuzzy.Ranked<Item>] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else {
            let ordered = Array(items.enumerated())
            let ranked = Fuzzy.rank(ordered, key: { String(format: "%08d", $0.offset) }, query: "", limit: limit)
            return ranked.map { entry in
                var copy = Fuzzy.rank([entry.item.element], key: { _ in "" }, query: "", limit: 1)[0]
                copy.ranges = []
                return copy
            }
        }
        return Fuzzy.rank(items, key: key, query: query, limit: limit)
    }

    // MARK: Specs

    func spec(for page: PalettePage) -> PageSpec {
        switch page {
        case .root: return PageSpec(.root, placeholder: "Search for commands, files, branches…")
        case .files: return PageSpec(.files, placeholder: "Go to file…", breadcrumb: "Go to File")
        case .find:
            var spec = PageSpec(.find, placeholder: "Find in files…", breadcrumb: "Find in Files")
            spec.accessories = [
                .toggle(id: "case", label: "Aa", active: find.caseSensitive),
                .toggle(id: "regex", label: ".*", active: find.regex),
            ]
            spec.emptyMessage = "Type to search the repository's files"
            return spec
        case .branches: return PageSpec(page, placeholder: "Switch to branch…", breadcrumb: "Switch Branch")
        case .newBranch:
            var spec = PageSpec(page, placeholder: "New branch name…", breadcrumb: "New Branch")
            spec.emptyMessage = "Type the new branch's name"
            return spec
        case .changes: return PageSpec(page, placeholder: "Filter changes…", breadcrumb: "Changes")
        case .worktrees: return PageSpec(page, placeholder: "Switch to worktree…", breadcrumb: "Switch Worktree")
        case .terminals:
            var spec = PageSpec(page, placeholder: "Search terminals…", breadcrumb: "Detached Terminals")
            spec.emptyMessage = "Every terminal of this repository is in a tab"
            return spec
        case .repositories: return PageSpec(page, placeholder: "Switch to repository…", breadcrumb: "Switch Repository")
        case .workspaces: return PageSpec(page, placeholder: "Switch to workspace…", breadcrumb: "Switch Workspace")
        case .worktreeBase:
            return PageSpec(page, placeholder: "Start the new worktree from…", breadcrumb: "Base Branch")
        case .newInRepository(let kind):
            let opens = kind == .agent ? "an agent" : "a terminal"
            var spec = PageSpec(page, placeholder: newTerminalInWorktree ? "Name the new worktree…" : "Open \(opens) in…",
                                breadcrumb: kind == .agent ? "New Agent in Repository" : "New Terminal in Repository")
            let tab = try? KeyChord("tab")
            if newTerminalInWorktree {
                spec.accessories = [.mode(id: "worktree", label: "New worktree", icon: .gitBranch, key: tab)]
                if let repository = selectedWorktreeParent, Self.pullRequestNumber(palette?.currentQuery ?? "") == nil {
                    let base = startLabel(of: repository).map { "from \($0)" } ?? "from default branch"
                    spec.accessories.append(.mode(id: "base", label: base, icon: .gitBranch, key: try? KeyChord("shift-tab")))
                    spec.shiftTabSwitches = "base"
                }
            } else {
                spec.accessories = [.mode(id: "worktree", label: "Current checkout", icon: .folder, key: tab)]
            }
            spec.tabSwitches = "worktree"
            spec.followsSelection = true
            spec.emptyMessage = newTerminalInWorktree ? "No Git repositories" : "No results"
            return spec
        case .themes: return PageSpec(page, placeholder: "Search themes…", breadcrumb: "Change Theme")
        case .addRepository(let server):
            var spec = PageSpec(page, placeholder: "Search folders or enter a path…",
                                breadcrumb: server.isLocal ? "Open Repository" : "Add Repository on \(model.serverName(server) ?? "Server")")
            spec.completesOnTab = true
            return spec
        }
    }

    // MARK: Opening

    func opened(_ page: PalettePage) {
        switch page {
        case .newInRepository:
            worktreeBases = [:]
            worktreeFromLocal = []
        case .worktreeBase(let repository): loadBranches(repository, force: true)
        case .root:
            if !current.home { loadFiles(current.id) }
            if model.git[current.id]?.isRepository ?? false { loadBranches(current.id) }
        case .files: loadFiles(current.id, force: true)
        case .branches(let repository), .newBranch(let repository): loadBranches(repository, force: true)
        case .changes(let repository): loadChanges(repository)
        case .terminals(let repository): loadSessions(repository)
        case .addRepository(let server):
            if server.isLocal { folders.start(root: searchRoot) } else { loadRemoteFolders(server, path: nil) }
        default: break
        }
    }

    func closed() {
        waitingForFolders.removeAll()
        find.task?.cancel()
        files = [:]
        changes = [:]
        sessions = [:]
        model.acknowledgeFocusedActivity()
        model.focusActiveContent()
    }

    func ran(_ page: PalettePage, item: String) {
        guard page == .root, !item.contains("/") else { return }
        model.updateAppearance { appearance in
            appearance.paletteRecent.removeAll { $0 == item }
            appearance.paletteRecent.insert(item, at: 0)
            appearance.paletteRecent = Array(appearance.paletteRecent.prefix(RootRanking.recentLimit))
        }
    }

    func toggled(_ page: PalettePage, accessory: String, active: Bool) {
        if case .newInRepository = page, accessory == "worktree" { _ = model.edit { $0.setNewTerminalInWorktree(!newTerminalInWorktree) } }
        if case .newInRepository = page, accessory == "base", let repository = selectedWorktreeParent { palette?.push(.worktreeBase(repository)) }
        guard page == .find else { return }
        if accessory == "case" { find.caseSensitive = active }
        if accessory == "regex" { find.regex = active }
        find.query = ""
    }

    // MARK: Content

    func content(for page: PalettePage, query: String) -> PageContent {
        let query = query.trimmingCharacters(in: .whitespaces)
        switch page {
        case .root: return rootContent(query)
        case .files: return filesContent(query)
        case .find: return findContent(query)
        case .branches(let repository): return branchesContent(repository, query)
        case .newBranch(let repository): return newBranchContent(repository, query)
        case .changes(let repository): return changesContent(repository, query)
        case .worktrees(let parent): return .items(worktreeItems(parent, query, limit: .max))
        case .terminals(let repository): return terminalsContent(repository, query)
        case .repositories: return .items(repositoryItems(query, limit: .max))
        case .workspaces: return .items(workspaceItems(query))
        case .newInRepository(let kind): return .items(newInRepositoryItems(kind, query))
        case .worktreeBase(let repository): return worktreeBaseContent(repository, query)
        case .themes: return .items(themeItems(query))
        case .addRepository(let server): return addRepositoryContent(server, query)
        }
    }

    // MARK: Root

    func rootCommands() -> [RootCommand] {
        var commands: [RootCommand] = []
        let keymap = model.settings.keymap
        func command(_ id: ShortcutId, _ title: String, _ category: PaletteCategory, keywords: String = "", disabled: Bool = false) {
            commands.append(RootCommand(id: id.rawValue, title: title, keywords: keywords, category: category,
                                        shortcut: keymap.chord(id), disabled: disabled,
                                        target: .run { [weak self] in self?.perform?(id) }))
        }
        func page(_ id: String, _ title: String, _ category: PaletteCategory, _ page: PalettePage, shortcut: ShortcutId? = nil,
                  keywords: String = "", disabled: Bool = false) {
            commands.append(RootCommand(id: id, title: title, keywords: keywords, category: category,
                                        shortcut: shortcut.flatMap { keymap.chord($0) }, disabled: disabled, target: .page(page)))
        }
        let terminalPane = model.activePane.flatMap { model.state.pane($0) }?.content.isTerminal ?? false
        let agentPane = model.activePane.flatMap { model.controller(for: $0) } is AgentPaneController
        for (id, title) in [(ShortcutId.agentPromptOutline, "Agent: Conversation Prompts…"),
                            (.agentPreviousPrompt, "Agent: Previous Prompt"), (.agentNextPrompt, "Agent: Next Prompt"),
                            (.agentNextFailure, "Agent: Next Failed Tool"),
                            (.agentHistory, "Agent: Continue Conversation…")] {
            command(id, title, .panes, disabled: !agentPane)
        }
        let repository = current.id
        let paneCount = model.activeTab?.panes.count ?? 0
        let missing = current.status == .missing
        command(.newTab, "New Terminal", .terminal)
        command(.newAgent, "New Agent", .panes, disabled: missing)
        command(.newHomeTab, "New Home Terminal", .terminal)
        page(ShortcutId.newTabInRepository.rawValue, "New Terminal in Repository…", .terminal, .newInRepository(.terminal), shortcut: .newTabInRepository)
        page(ShortcutId.newAgentInRepository.rawValue, "New Agent in Repository…", .panes, .newInRepository(.agent), shortcut: .newAgentInRepository)
        page(ShortcutId.existingTerminals.rawValue, "Detached Terminals…", .terminal, .terminals(repository), shortcut: .existingTerminals)
        command(.closeTab, "Close Tab", .terminal, disabled: model.activeTab == nil)
        let single = model.sidebarListing.targets.count < 2
        command(.nextTab, "Next Tab", .terminal, disabled: single)
        command(.previousTab, "Previous Tab", .terminal, disabled: single)
        for (id, title) in [(ShortcutId.find, "Find…"), (.findNext, "Find Next"), (.findPrevious, "Find Previous"),
                            (.previousPrompt, "Previous Prompt"), (.nextPrompt, "Next Prompt"),
                            (.selectCommandOutput, "Select Command Output"), (.scrollToBottom, "Scroll to Bottom"),
                            (.increaseFontSize, "Increase Font Size"), (.decreaseFontSize, "Decrease Font Size"),
                            (.detachTerminal, "Detach Terminal")] {
            command(id, title, .terminal, disabled: !terminalPane)
        }
        for (id, title) in [(ShortcutId.splitRight, "Split Right"), (.splitDown, "Split Down"), (.closePane, "Close Pane"),
                            (.toggleZoomPane, "Toggle Pane Zoom")] {
            command(id, title, .panes, disabled: missing || model.activePane == nil)
        }
        for (id, title) in [(ShortcutId.equalizeSplits, "Equalize Splits"), (.focusPaneLeft, "Focus Pane Left"),
                            (.focusPaneRight, "Focus Pane Right"), (.focusPaneUp, "Focus Pane Up"), (.focusPaneDown, "Focus Pane Down")] {
            command(id, title, .panes, disabled: missing || paneCount < 2)
        }
        // Older servers reject the change, so only a connected one that offers it is checked.
        let positioningUnsupported = model.client(for: repository).map { !$0.supports(.panePositioning) } ?? false
        let positioningOff = missing || paneCount < 2 || positioningUnsupported || !model.state.canEditTabs(current.serverId)
        for (edge, label) in [(Direction.left, "Left"), (.right, "Right"), (.up, "Top"), (.down, "Bottom")] {
            for (name, fraction, share) in [("Third", "1/3", 1.0 / 3), ("Half", "1/2", 0.5), ("Two Thirds", "2/3", 2.0 / 3)] {
                let pane = model.activePane
                commands.append(RootCommand(
                    id: "pane_\(edge.rawValue)_\(name.lowercased().replacingOccurrences(of: " ", with: "_"))",
                    title: "Pane \(label) \(name)", keywords: "resize move size window management \(fraction)",
                    category: .panes, disabled: positioningOff || pane == nil,
                    target: .run { [weak self] in
                        guard let pane else { return }
                        self?.model.positionPane(pane, edge: edge, share: share)
                    }))
            }
        }
        let browserOff = missing || !model.settings.browser.enabled
        let simulatorKeywords = "simulator emulator ios android iphone ipad"
        command(.newAgentPane, "New Agent Pane", .panes, disabled: missing)
        command(.newAgentPaneBelow, "New Agent Pane Below", .panes, disabled: missing)
        command(.newBrowserPane, "New Browser Pane", .panes, disabled: browserOff)
        command(.newBrowserPaneBelow, "New Browser Pane Below", .panes, disabled: browserOff)
        command(.newSimulatorPane, "New Simulator Pane", .panes, keywords: simulatorKeywords, disabled: missing)
        command(.newSimulatorPaneBelow, "New Simulator Pane Below", .panes, keywords: simulatorKeywords, disabled: missing)
        page(ShortcutId.goToFile.rawValue, "Go to File…", .files, .files, shortcut: .goToFile, keywords: "quick open file")
        page(ShortcutId.findInFiles.rawValue, "Find in Files…", .files, .find, shortcut: .findInFiles, keywords: "search grep")
        command(.toggleFiles, "Toggle Files", .files, keywords: "explorer tree folder")
        let isGitRepository = model.git[repository]?.isRepository ?? false
        page("switch_branch", "Switch Branch…", .git, .branches(repository), keywords: "git checkout", disabled: !isGitRepository)
        page("git_changes", "Changes…", .git, .changes(repository), keywords: "git status stage diff", disabled: !isGitRepository)
        page("new_branch", "New Branch…", .git, .newBranch(repository), keywords: "git create", disabled: !isGitRepository)
        command(.toggleSourceControl, "Toggle Source Control", .git, keywords: "git changes stage commit")
        command(.newWorktree, "New Worktree…", .worktrees, disabled: model.newWorktreeTarget == nil)
        if let parent = worktreeSwitcherRepository {
            page(ShortcutId.switchWorktree.rawValue, "Switch Worktree…", .worktrees, .worktrees(parent), shortcut: .switchWorktree)
        } else {
            command(.switchWorktree, "Switch Worktree…", .worktrees, disabled: true)
        }
        let singleRepository = model.navigationRepositories.count < 2
        command(.nextRepository, "Next Repository", .repositories, disabled: singleRepository)
        command(.previousRepository, "Previous Repository", .repositories, disabled: singleRepository)
        page("switch_repository", "Switch Repository…", .repositories, .repositories)
        if !model.state.workspaces.isEmpty || model.offersRemoteServersWorkspace {
            page("switch_workspace", "Switch Workspace…", .repositories, .workspaces)
        }
        page(ShortcutId.addRepository.rawValue, "Open Repository…", .repositories, .addRepository(.local), shortcut: .addRepository,
             keywords: "add repository folder")
        for server in model.settings.servers {
            if server.isTabServer {
                page("add_repository_on:\(server.id)", "Add Repository on \(server.name)…", .repositories, .addRepository(server.id),
                     keywords: server.destination)
            } else {
                commands.append(RootCommand(id: "ssh_terminal:\(server.id)", title: "Open SSH Terminal on \(server.name)",
                                            keywords: server.destination, category: .remote,
                                            target: .run { [weak self] in self?.model.openRemoteHome(on: server.id) }))
            }
        }
        command(.toggleSidebar, "Toggle Sidebar", .view)
        page(ShortcutId.toggleThemePicker.rawValue, "Change Theme…", .view, .themes, shortcut: .toggleThemePicker,
             keywords: "appearance colors")
        command(.toggleFullScreen, "Toggle Full Screen", .window)
        command(.minimize, "Minimize Window", .window)
        command(.zoom, "Zoom Window", .window, keywords: "Maximize Restore")
        command(.quit, "Quit \(Release.appName)", .window, keywords: "Quit exit")
        command(.endAllSessionsAndQuit, "End All Sessions and Quit", .window)
        command(.installCommandLineTool, "Install Command Line Tool…", .window)
        commands.append(RootCommand(id: "check_for_updates", title: "Check for Updates…", category: .window,
                                    target: .run { [weak self] in self?.model.updater.checkForUpdates() }))
        if let available = model.updater.available, model.updater.prepared == nil {
            commands.append(RootCommand(id: "download_update", title: "Download \(Release.appName) \(available.version)",
                                        keywords: "update download release", category: .window,
                                        target: .run { [weak self] in self?.model.updater.handle(.download) }))
        }
        if let prepared = model.updater.prepared {
            commands.append(RootCommand(id: "install_update", title: "Restart to Update to \(prepared.version)",
                                        keywords: "update restart install relaunch", category: .window,
                                        target: .run { [weak self] in self?.model.updater.handle(.update) }))
            if model.updater.canRelaunchWhenIdle && !model.updater.relaunchWhenIdle && !model.settings.updates.automaticInstall {
                commands.append(RootCommand(id: "relaunch_when_idle", title: "Relaunch when Idle",
                                            keywords: "update install background hidden automatic", category: .window,
                                            target: .run { [weak self] in self?.model.updater.scheduleRelaunchWhenIdle() }))
            }
        }
        if Release.isDebugBuild {
            commands.append(RootCommand(id: "preview_update_chips", title: "Preview Update Chips", category: .window,
                                        target: .run { [weak self] in self?.model.updater.previewNextChip() }))
        }
        commands.append(RootCommand(id: "remote_servers", title: "Remote Servers…", category: .remote,
                                    target: .run { [weak self] in self?.model.showRemoteServersSettings() }))
        command(.openSettings, "Open Settings", .settings)
        if current.isProject {
            // A project's closed view: no other panes, files, Git or worktrees.
            let git: Set<String> = ["switch_branch", "git_changes", "new_branch"]
            commands.removeAll { command in
                ShortcutId(rawValue: command.id).map(Actions.closedViewBlocked.contains) == true
                    || git.contains(command.id) || command.id.hasPrefix("pane_")
            }
        }
        return commands
    }

    /// Panes waiting on you, as `AppModel.needsYou` orders them; with a
    /// query, only those whose title or repository matches.
    private func needsYouItems(_ query: String) -> [PaletteItem] {
        let normalized = Fuzzy.normalize(query)
        return model.needsYou.compactMap { entry in
            var highlights: [Range<Int>] = []
            if !query.isEmpty {
                if let match = Fuzzy.match(entry.title, normalized) {
                    highlights = match.ranges
                } else if Fuzzy.match(entry.repository, normalized) == nil {
                    return nil
                }
            }
            var item = PaletteItem(id: "needs_you:\(entry.pane)", title: entry.title,
                                   target: .run { [weak self] in self?.model.openNeedsYou(entry) })
            item.highlights = highlights
            item.subtitle = entry.repository
            item.kind = entry.statusLabel
            item.location = entry.server.isLocal ? nil : model.serverName(entry.server)
            switch entry.status {
            case .blocked: item.tile = .icon(.hand, .amber)
            case .error: item.tile = .icon(.circleAlert, .red)
            default: item.tile = .icon(.circleCheck, .green)
            }
            if entry.pane == model.activePane { item.current = true }
            return item
        }
    }

    private var worktreeSwitcherRepository: RepositoryId? {
        let root = current.parentId ?? current.id
        guard let repository = model.state.repository(root), !repository.home,
              model.listingBuilder().hasWorktrees(repository) else { return nil }
        return root
    }

    private func rootContent(_ query: String) -> PageContent {
        let commands = rootCommands()
        let waiting = needsYouItems(query)
        guard !query.isEmpty else {
            var sections = RootRanking.sections(commands, recent: model.appearance.paletteRecent)
            if !waiting.isEmpty { sections.insert(PaletteSection("Needs You", waiting), at: 0) }
            return PageContent(sections: sections)
        }
        var sections: [PaletteSection] = []
        if !waiting.isEmpty { sections.append(PaletteSection("Needs You", waiting)) }
        let ranked = RootRanking.ranked(commands, query: query)
        if !ranked.isEmpty { sections.append(PaletteSection("Commands", ranked)) }
        let limit = RootRanking.hitLimit
        if query.count >= 2, !current.home {
            let (items, more) = fileItems(query, limit: limit)
            push(&sections, "Files", items, more: more, page: .files, query: query)
        }
        let (branchHits, moreBranches) = branchItems(current.id, query, limit: limit)
        push(&sections, "Branches", branchHits, more: moreBranches, page: .branches(current.id), query: query)
        if let parent = worktreeSwitcherRepository {
            let items = worktreeItems(parent, query, limit: limit + 1)
            push(&sections, "Worktrees", Array(items.prefix(limit)), more: items.count > limit, page: .worktrees(parent), query: query)
        }
        let repositories = repositoryItems(query, limit: limit + 1)
        push(&sections, "Repositories", Array(repositories.prefix(limit)), more: repositories.count > limit, page: .repositories, query: query)
        let terminals = openTerminalItems(query, limit: limit)
        push(&sections, "Terminals", terminals, more: false, page: .terminals(current.id), query: query)
        if sections.isEmpty { return .empty("No results for “\(query)”") }
        return PageContent(sections: sections)
    }

    private func push(_ sections: inout [PaletteSection], _ title: String, _ items: [PaletteItem], more: Bool,
                      page: PalettePage, query: String) {
        guard !items.isEmpty else { return }
        var items = items.map { item -> PaletteItem in
            var item = item
            item.id = "\(title.lowercased())/\(item.id)"
            return item
        }
        if more {
            var seeAll = PaletteItem(id: "see-all:\(title)", title: "See all in \(title)", target: .apply { [weak self] in
                self?.palette?.push(page, query: query)
            })
            seeAll.tile = .none
            items.append(seeAll)
        }
        sections.append(PaletteSection(title, items))
    }

    // MARK: Files

    private func loadFiles(_ repository: RepositoryId, force: Bool = false) {
        if !force, files[repository] != nil { return }
        guard let side = model.sideClient(for: repository) else {
            files[repository] = .failed("The repository's server is not connected.")
            return
        }
        if files[repository]?.value == nil { files[repository] = .loading }
        Task {
            do {
                let list = try await side.searchFiles(repository)
                files[repository] = .loaded(list.paths)
            } catch {
                files[repository] = .failed(error.message)
            }
            palette?.refresh()
        }
    }

    private func fileItems(_ query: String, limit: Int) -> ([PaletteItem], Bool) {
        guard let paths = files[current.id]?.value else { return ([], false) }
        let ranked: [(String, [Range<Int>])]
        if query.isEmpty {
            ranked = paths.sorted { left, right in
                let leftDepth = left.split(separator: "/").count
                let rightDepth = right.split(separator: "/").count
                return leftDepth != rightDepth ? leftDepth < rightDepth : left.localizedStandardCompare(right) == .orderedAscending
            }.prefix(limit + 1).map { ($0, []) }
        } else {
            ranked = rankKeepingOrder(paths, key: { $0 }, query: query, limit: limit + 1).map { ($0.item, $0.ranges) }
        }
        let repository = current.id
        let items = ranked.prefix(limit).map { path, ranges -> PaletteItem in
            let name = (path as NSString).lastPathComponent
            let directory = (path as NSString).deletingLastPathComponent
            let offset = (path as NSString).length - (name as NSString).length
            var item = PaletteItem(id: path, title: name, target: .run { [weak self] in
                self?.model.openEditor(repository: repository, path: path)
            })
            item.highlights = ranges.compactMap { range in
                range.lowerBound >= offset ? (range.lowerBound - offset)..<(range.upperBound - offset) : nil
            }
            item.subtitle = directory.isEmpty ? nil : directory + "/"
            item.kind = PaletteKind.file.rawValue
            item.tile = PaletteTile(.file(path: path, isDirectory: false), .none)
            item.actions = fileActions(repository)
            return item
        }
        return (items, ranked.count > limit)
    }

    private func fileActions(_ repository: RepositoryId) -> [PaletteItemAction] {
        var actions = [PaletteItemAction("open", "Open File")]
        if model.state.repository(repository)?.serverId.isLocal == true {
            actions.append(PaletteItemAction("reveal", "Reveal in Finder"))
        }
        actions.append(PaletteItemAction("copy", "Copy Path"))
        actions.append(PaletteItemAction("copy-relative", "Copy Relative Path"))
        return actions
    }

    private func filesContent(_ query: String) -> PageContent {
        switch files[current.id] {
        case .loading?, nil: return .loading("Loading files…")
        case .failed(let message)?: return .error(message)
        case .loaded?:
            let (items, _) = fileItems(query, limit: 200)
            return items.isEmpty ? .empty(query.isEmpty ? "No files" : "No files match “\(query)”") : .items(items)
        }
    }

    // MARK: Find in Files

    private func findContent(_ query: String) -> PageContent {
        guard !query.isEmpty else { return PageContent() }
        if query != find.query { startFind(query) }
        switch find.result {
        case .loading?, nil: return .loading("Searching…")
        case .failed(let message)?: return .error(message)
        case .loaded(let result)?:
            let repository = current.id
            let sections = result.files.map { file -> PaletteSection in
                let items = file.matches.map { match -> PaletteItem in
                    var item = PaletteItem(id: "\(file.path):\(match.line):\(match.column)",
                                           title: match.preview.trimmingCharacters(in: .whitespaces), target: .run { [weak self] in
                        self?.model.openEditor(repository: repository, path: file.path, line: Int(match.line), column: Int(match.column))
                    })
                    item.subtitle = "line \(match.line)"
                    item.tile = PaletteTile(.file(path: file.path, isDirectory: false), .none)
                    item.kind = PaletteKind.file.rawValue
                    return item
                }
                return PaletteSection(file.path, items)
            }
            if sections.isEmpty { return .empty("No matches for “\(query)”") }
            return PageContent(sections: sections)
        }
    }

    private func startFind(_ query: String) {
        find.query = query
        find.task?.cancel()
        guard let side = model.sideClient(for: current.id) else {
            find.result = .failed("The repository's server is not connected.")
            return
        }
        find.result = .loading
        let repository = current.id
        let search = ContentSearchQuery(query: query, caseSensitive: find.caseSensitive, regex: find.regex)
        find.task = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            do {
                let result = try await side.searchContent(repository, search)
                guard !Task.isCancelled, find.query == query else { return }
                find.result = .loaded(result)
            } catch {
                guard !Task.isCancelled else { return }
                find.result = .failed(error.message)
            }
            palette?.refresh(.find)
        }
    }

    // MARK: Git

    private func loadBranches(_ repository: RepositoryId, force: Bool = false) {
        if !force, branches[repository] != nil { return }
        guard let side = model.sideClient(for: repository) else { return }
        if branches[repository]?.value == nil { branches[repository] = .loading }
        Task {
            do {
                branches[repository] = .loaded(try await side.gitBranches(repository))
            } catch {
                branches[repository] = .failed(error.message)
            }
            palette?.refresh()
        }
    }

    private func branchItems(_ repository: RepositoryId, _ query: String, limit: Int) -> ([PaletteItem], Bool) {
        guard let list = branches[repository]?.value else { return ([], false) }
        let ranked: [(GitBranch, [Range<Int>])] = query.isEmpty
            ? list.map { ($0, []) }
            : rankKeepingOrder(list, key: \.name, query: query, limit: .max).map { ($0.item, $0.ranges) }
        let items = ranked.prefix(limit).map { entry -> PaletteItem in
            let branch = entry.0
            var item = PaletteItem(id: branch.name, title: branch.name, target: .run { [weak self] in
                self?.switchBranch(repository, branch.name)
            })
            item.highlights = entry.1
            item.current = branch.current
            item.disabled = branch.checkedOut && !branch.current
            item.badge = branch.isDefault ? "default" : (branch.checkedOut && !branch.current ? "in a worktree" : nil)
            item.kind = PaletteKind.branch.rawValue
            item.tile = PaletteKind.branch.tile
            item.actions = [PaletteItemAction("switch", "Switch Branch"),
                            PaletteItemAction("delete", "Delete Branch…", destructive: true)]
            return item
        }
        return (items, ranked.count > limit)
    }

    private func branchesContent(_ repository: RepositoryId, _ query: String) -> PageContent {
        switch branches[repository] {
        case .loading?, nil: return .loading("Loading branches…")
        case .failed(let message)?: return .error(message)
        case .loaded?:
            let (items, _) = branchItems(repository, query, limit: .max)
            return items.isEmpty ? .empty("No branches match “\(query)”") : .items(items)
        }
    }

    private func switchBranch(_ repository: RepositoryId, _ name: String) {
        runGit(repository, .switchBranch(name), done: "Switched to \(name)")
    }

    private func newBranchContent(_ repository: RepositoryId, _ query: String) -> PageContent {
        guard !query.isEmpty else { return PageContent() }
        let base = model.git[repository]?.summary?.branch
        var item = PaletteItem(id: "create", title: "Create branch “\(query)”", target: .run { [weak self] in
            self?.runGit(repository, .createBranch(query), done: "Created and switched to \(query)")
        })
        item.subtitle = base.map { "from \($0)" }
        item.tile = PaletteKind.branch.tile
        item.kind = PaletteKind.branch.rawValue
        return .items([item])
    }

    private func runGit(_ repository: RepositoryId, _ action: GitAction, done: String) {
        guard let side = model.sideClient(for: repository) else { return }
        Task {
            do {
                _ = try await side.git(GitRequest(repository: repository, action: action))
                model.presenter?.showToast(done, error: false)
                model.gitChanged(repository)
            } catch {
                model.report(error.message)
            }
        }
    }

    private func loadChanges(_ repository: RepositoryId) {
        guard let side = model.sideClient(for: repository) else {
            changes[repository] = .failed("The repository's server is not connected.")
            return
        }
        if changes[repository]?.value == nil { changes[repository] = .loading }
        Task {
            do {
                changes[repository] = .loaded(try await side.gitChanges(repository))
            } catch {
                changes[repository] = .failed(error.message)
            }
            palette?.refresh()
        }
    }

    private func changesContent(_ repository: RepositoryId, _ query: String) -> PageContent {
        switch changes[repository] {
        case .loading?, nil: return .loading("Loading changes…")
        case .failed(let message)?: return .error(message)
        case .loaded(let files)?:
            let groups: [(String, (GitFile) -> Bool, Bool)] = [
                ("Conflicts", { $0.isConflicted }, false),
                ("Staged", { !$0.isConflicted && !$0.isUntracked && $0.index != .unmodified }, true),
                ("Changes", { !$0.isConflicted && !$0.isUntracked && $0.worktree != .unmodified }, false),
                ("Untracked", { $0.isUntracked }, false),
            ]
            let needle = Fuzzy.normalize(query)
            let sections = groups.map { title, belongs, staged in
                PaletteSection(title, files.filter(belongs).compactMap { file -> PaletteItem? in
                    let path = file.path.rawValue
                    guard let match = Fuzzy.match(path, needle) else { return nil }
                    var item = PaletteItem(id: "\(title):\(path)", title: (path as NSString).lastPathComponent, target: .run { [weak self] in
                        self?.model.openDiff(repository: repository, path: path, staged: staged)
                    })
                    let directory = (path as NSString).deletingLastPathComponent
                    item.subtitle = directory.isEmpty ? nil : directory + "/"
                    item.highlights = query.isEmpty ? [] : match.ranges.compactMap { range in
                        let offset = (path as NSString).length - (item.title as NSString).length
                        return range.lowerBound >= offset ? (range.lowerBound - offset)..<(range.upperBound - offset) : nil
                    }
                    item.kind = PaletteKind.change.rawValue
                    item.tile = PaletteTile(.file(path: path, isDirectory: false), .none)
                    item.actions = [PaletteItemAction("diff", "Open Diff"),
                                    staged ? PaletteItemAction("unstage", "Unstage", keepOpen: true)
                                        : PaletteItemAction("stage", "Stage", keepOpen: true),
                                    PaletteItemAction("discard", "Discard Changes", destructive: true)]
                    return item
                })
            }
            let content = PageContent(sections: sections)
            return content.sections.allSatisfy(\.items.isEmpty) ? .empty("No changes") : content
        }
    }

    // MARK: Worktrees

    private func worktreeItems(_ parent: RepositoryId, _ query: String, limit: Int) -> [PaletteItem] {
        guard let root = model.state.repository(parent) else { return [] }
        let recent = model.appearance.worktreeRecent
        var repositories = ([root] + model.state.repositories.filter { $0.parentId == parent }).enumerated().sorted { left, right in
            let leftRank = recent.firstIndex(of: left.element.id) ?? Int.max
            let rightRank = recent.firstIndex(of: right.element.id) ?? Int.max
            return leftRank != rightRank ? leftRank < rightRank : left.offset < right.offset
        }.map(\.element)
        if let index = repositories.firstIndex(where: { $0.id == current.id }) {
            repositories.insert(repositories.remove(at: index), at: 0)
        }
        let needle = Fuzzy.normalize(query)
        var items: [PaletteItem] = []
        for repository in repositories {
            guard let match = Fuzzy.match(repository.name, needle) else { continue }
            var item = PaletteItem(id: repository.id.description, title: repository.name, target: .run { [weak self] in
                self?.model.selectRepository(repository.id)
            })
            item.highlights = match.ranges
            item.subtitle = model.git[repository.id]?.summary?.branch
            item.current = repository.id == current.id
            item.badge = repository.id == parent ? "primary" : nil
            item.disabled = repository.status != .available
            item.kind = PaletteKind.worktree.rawValue
            item.tile = PaletteKind.worktree.tile
            var actions = [PaletteItemAction("open", "Switch to Worktree")]
            if repository.parentId != nil {
                actions.append(PaletteItemAction("rename", "Rename Worktree…"))
                actions.append(PaletteItemAction("remove", "Remove Worktree and Files…", destructive: true))
            }
            item.actions = actions
            items.append(item)
            if items.count >= limit { break }
        }
        if limit == .max {
            var create = PaletteItem(id: "new-worktree", title: "New Worktree…", target: .run { [weak self] in
                self?.actions?.newWorktree(parent: parent)
            })
            create.tile = .icon(.plus, .purple)
            items.append(create)
        }
        return items
    }

    // MARK: Terminals

    private func loadSessions(_ repository: RepositoryId) {
        guard let main = model.client(for: repository) else {
            sessions[repository] = .failed("The repository's server is not connected.")
            return
        }
        sessions[repository] = .loading
        Task {
            do {
                let shown = Set(model.state.sessionReferences(model.state.repositoryServer(repository) ?? .local))
                let available = try await main.availableRepositorySessions(repository).filter { !shown.contains($0.info.id) }
                sessions[repository] = .loaded(available)
            } catch {
                sessions[repository] = .failed(error.message)
            }
            palette?.refresh()
        }
    }

    private func terminalsContent(_ repository: RepositoryId, _ query: String) -> PageContent {
        switch sessions[repository] {
        case .loading?, nil: return .loading("Loading terminals…")
        case .failed(let message)?: return .error(message)
        case .loaded(let list)?:
            let needle = Fuzzy.normalize(query)
            let items = list.compactMap { session -> PaletteItem? in
                let title = TerminalSessionController.abbreviate(session.info.directory.rawValue)
                guard let match = Fuzzy.match(title, needle) else { return nil }
                var item = PaletteItem(id: session.info.id.description, title: title, target: .run { [weak self] in
                    self?.model.openExistingSession(session.info.id, in: repository)
                })
                item.highlights = match.ranges
                item.badge = session.status == .starting ? "starting" : nil
                item.kind = PaletteKind.terminal.rawValue
                item.tile = PaletteKind.terminal.tile
                return item
            }
            return items.isEmpty ? .empty(query.isEmpty ? "Every terminal of this repository is in a tab" : "No terminals match") : .items(items)
        }
    }

    /// Open terminal panes, for the root search.
    private func openTerminalItems(_ query: String, limit: Int) -> [PaletteItem] {
        guard !query.isEmpty else { return [] }
        var candidates: [(Pane, Repository)] = []
        for repository in model.state.repositories where model.state.isListed(repository) || repository.home {
            for pane in repository.tabs.flatMap(\.panes) where pane.content.isTerminal { candidates.append((pane, repository)) }
        }
        return rankKeepingOrder(candidates, key: { $0.0.title }, query: query, limit: limit).map { entry in
            let (pane, repository) = entry.item
            var item = PaletteItem(id: pane.id.description, title: pane.title, target: .run { [weak self] in
                self?.model.focusPane(pane.id)
            })
            item.highlights = entry.ranges
            item.subtitle = model.title(of: repository)
            item.kind = PaletteKind.terminal.rawValue
            item.tile = PaletteKind.terminal.tile
            return item
        }
    }

    // MARK: Repositories and workspaces

    private func repositoryItems(_ query: String, limit: Int) -> [PaletteItem] {
        let builder = model.listingBuilder()
        let repositories = builder.listedParents()
        return rankKeepingOrder(repositories, key: { builder.title($0) }, query: query, limit: limit).map { entry in
            let repository = entry.item
            var item = PaletteItem(id: repository.id.description, title: builder.title(repository), target: .run { [weak self] in
                guard let self else { return }
                self.model.selectRepository(self.model.preferredWorktree(repository.id))
            })
            item.highlights = entry.ranges
            item.subtitle = displayPath(repository)
            item.location = location(repository)
            item.current = repository.id == current.id || repository.id == current.parentId
            item.disabled = repository.status != .available
            item.kind = PaletteKind.repository.rawValue
            item.tile = model.repositoryIcon(repository.id).map { PaletteTile(.image($0), .none) } ?? PaletteKind.repository.tile
            return item
        }
    }

    func displayPath(_ repository: Repository) -> String {
        let path = repository.directory.rawValue
        if repository.serverId.isLocal { return TabDirs.abbreviateHome(path, home: NSHomeDirectory()) ?? path }
        return path
    }

    /// The computer a repository's row names at its right edge: another
    /// computer's name, nil for this Mac.
    func location(_ repository: Repository) -> String? {
        repository.serverId.isLocal ? nil : model.serverName(repository.serverId) ?? "Remote"
    }

    private func workspaceItems(_ query: String) -> [PaletteItem] {
        let active = model.state.activeWorkspace?.id
        var entries: [(String, String, Bool, @MainActor () -> Void)] = [
            ("all", "All Repositories", active == nil && !model.state.remoteServersSelected, { [weak self] in self?.model.selectWorkspace(nil) }),
        ]
        for workspace in model.state.workspaces {
            entries.append((workspace.id.description, workspace.name, workspace.id == active, { [weak self] in
                self?.model.selectWorkspace(workspace.id)
            }))
        }
        if model.offersRemoteServersWorkspace {
            entries.append(("remote", "Remote Servers", model.state.remoteServersSelected, { [weak self] in
                self?.model.selectRemoteServersWorkspace()
            }))
        }
        var items = rankKeepingOrder(entries, key: { $0.1 }, query: query, limit: .max).map { entry in
            var item = PaletteItem(id: entry.item.0, title: entry.item.1, target: .run(entry.item.3))
            item.highlights = entry.ranges
            item.current = entry.item.2
            item.kind = PaletteKind.workspace.rawValue
            item.tile = PaletteKind.workspace.tile
            return item
        }
        var create = PaletteItem(id: "new-workspace", title: "New Workspace…", target: .run { [weak self] in
            self?.actions?.newWorkspace(adding: nil, anchor: nil)
        })
        create.tile = .icon(.plus, .indigo)
        items.append(create)
        return items
    }

    /// Each repository and its worktrees, the current repository's first, then
    /// Home and other computers' Homes. In New worktree mode, the Git
    /// repositories instead, unfiltered: the query names the worktree.
    private func newInRepositoryItems(_ kind: PaneKind, _ query: String) -> [PaletteItem] {
        let builder = model.listingBuilder()
        let currentRoot = current.parentId ?? current.id
        var parents = builder.listedParents(everyHost: true).filter { !$0.home }
        if let index = parents.firstIndex(where: { $0.id == currentRoot }) {
            parents.insert(parents.remove(at: index), at: 0)
        }
        if newTerminalInWorktree {
            let name = AppModel.quickBranchName(query)
            let pullRequest = Self.pullRequestNumber(query)
            return parents.filter { worktreeParent(of: $0) != nil }.map { repository in
                var item = PaletteItem(id: repository.id.description, title: builder.title(repository), target: .run { [weak self] in
                    self?.createWorktree(in: repository.id, query: query, opening: kind)
                })
                if let pullRequest {
                    item.subtitle = "Check out pull request #\(pullRequest)"
                    item.actions = [PaletteItemAction("create", "Check Out Pull Request"),
                                    PaletteItemAction("checkout", "Use Current Checkout", shortcut: try? KeyChord("tab"))]
                } else {
                    item.actions = [
                        PaletteItemAction("create", "Create Worktree"),
                        PaletteItemAction("base", "Choose Base Branch…", shortcut: try? KeyChord("shift-tab")),
                        PaletteItemAction("checkout", "Use Current Checkout", shortcut: try? KeyChord("tab")),
                    ]
                    item.actions.append(worktreeFromLocal.contains(repository.id)
                        ? PaletteItemAction("remote", "Start From the Remote Branch")
                        : PaletteItemAction("local", "Start From the Local Branch"))
                    let base = startLabel(of: repository.id, load: false).map { " from \($0)" } ?? ""
                    item.subtitle = (name.isEmpty ? "New branch" : "New worktree “\(name)”") + base
                }
                item.location = location(repository)
                item.current = repository.id == currentRoot
                item.kind = PaletteKind.repository.rawValue
                item.tile = .icon(.gitBranch, .purple)
                return item
            }
        }
        var repositories: [Repository] = []
        for parent in parents {
            repositories.append(parent)
            repositories += builder.children(of: parent.id)
        }
        repositories += [model.state.home] + model.state.repositories.filter { $0.isRemoteHome }
        return rankKeepingOrder(repositories, key: { builder.title($0) }, query: query, limit: .max).map { entry in
            let repository = entry.item
            var item = PaletteItem(id: repository.id.description, title: builder.title(repository), target: .run { [weak self] in
                guard let self else { return }
                self.model.connectOnDemand(repository.serverId)
                self.open(kind, in: repository.id)
            })
            item.highlights = entry.ranges
            item.subtitle = displayPath(repository)
            item.location = location(repository)
            item.disabled = repository.status != .available
            item.current = repository.id == current.id
            item.kind = repository.parentId == nil ? PaletteKind.repository.rawValue : PaletteKind.worktree.rawValue
            item.tile = repository.parentId == nil ? PaletteKind.repository.tile : PaletteKind.worktree.tile
            item.actions = [PaletteItemAction("open", kind == .agent ? "Open Agent" : "Open Terminal"),
                            PaletteItemAction("worktree", "Use New Worktree", shortcut: try? KeyChord("tab"))]
            return item
        }
    }

    /// The repository of the selected New worktree row.
    private var selectedWorktreeParent: RepositoryId? {
        guard let id = palette?.selectedItemId.flatMap(UUID.init(uuidString:)).map({ RepositoryId(uuid: $0) }),
              let repository = model.state.repository(id) else { return nil }
        return worktreeParent(of: repository)
    }

    /// The branch a new worktree of `repository` starts from: the one chosen, else
    /// the default branch once branches load.
    /// Loads the repository's branches when `load` and they aren't yet; rows
    /// pass false so one page doesn't ask every repository at once.
    private func worktreeBase(of repository: RepositoryId, load: Bool = true) -> String? {
        if let chosen = worktreeBases[repository] { return chosen }
        if load { loadBranches(repository) }
        let list = branches[repository]?.value
        return list?.first(where: \.isDefault)?.name ?? list?.first(where: \.current)?.name
    }

    /// The remote a repository's checkout tracks, read from its branch's
    /// upstream, for naming the start point; the server finds the base's own
    /// remote. Nil when the checkout tracks none.
    private func remoteName(of repository: RepositoryId) -> String? {
        guard let upstream = model.git[repository]?.summary?.upstream, let slash = upstream.firstIndex(of: "/") else { return nil }
        return String(upstream[..<slash])
    }

    /// What a new worktree of `repository` starts from, as the chip and rows
    /// name it: the base, on its remote unless the user chose the local branch.
    private func startLabel(of repository: RepositoryId, load: Bool = true) -> String? {
        guard let base = worktreeBase(of: repository, load: load) else { return nil }
        guard !worktreeFromLocal.contains(repository), let remote = remoteName(of: repository) else { return base }
        return "\(remote)/\(base)"
    }

    /// `#482` as a pull request number.
    static func pullRequestNumber(_ query: String) -> UInt64? {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("#"), let number = UInt64(trimmed.dropFirst()), number > 0 else { return nil }
        return number
    }

    /// Return on a New worktree row: a pull request's worktree for `#482`,
    /// else a new worktree named after the query.
    private func createWorktree(in repository: RepositoryId, query: String, opening kind: PaneKind) {
        if let number = Self.pullRequestNumber(query) {
            return model.pullRequestWorktree(parent: repository, number: number, opening: kind)
        }
        model.quickWorktree(parent: repository, name: query, base: worktreeBases[repository],
                            fetchBase: !worktreeFromLocal.contains(repository), opening: kind)
    }

    /// Opens the New in Repository page's pane: an agent, else a terminal.
    private func open(_ kind: PaneKind, in repository: RepositoryId) {
        if kind == .agent { model.newAgent(in: repository) } else { model.newTerminal(in: repository) }
    }

    private func worktreeBaseContent(_ repository: RepositoryId, _ query: String) -> PageContent {
        switch branches[repository] {
        case .loading?, nil: return .loading("Loading branches…")
        case .failed(let message)?: return .error(message)
        case .loaded?:
            let chosen = worktreeBase(of: repository)
            let (items, _) = branchItems(repository, query, limit: .max)
            return items.isEmpty ? .empty("No branches match “\(query)”") : .items(items.map { branch in
                var item = branch
                let name = branch.id
                item.target = .apply { [weak self] in
                    self?.worktreeBases[repository] = name
                    self?.palette?.pop()
                }
                item.actions = []
                // A branch checked out elsewhere is still a fine start point.
                item.disabled = false
                item.current = name == chosen
                return item
            })
        }
    }

    /// The repository a new worktree from `repository`'s row belongs to.
    private func worktreeParent(of repository: Repository) -> RepositoryId? {
        guard !repository.home, repository.status == .available else { return nil }
        let root = repository.parentId ?? repository.id
        return model.git[root]?.isRepository == true ? root : nil
    }

    // MARK: Themes

    private func themeItems(_ query: String) -> [PaletteItem] {
        let entries = model.theme.catalog.entries
        let currentName = model.theme.currentThemeName
        return rankKeepingOrder(entries, key: \.name, query: query, limit: .max).map { entry in
            let theme = entry.item
            var item = PaletteItem(id: theme.name, title: theme.name, target: .apply { [weak self] in
                self?.model.setTheme(theme.name)
            })
            item.highlights = entry.ranges
            item.current = theme.name == currentName
            item.kind = PaletteKind.theme.rawValue
            let scheme = theme.scheme
            let colors = [scheme.background, scheme.palette[1], scheme.palette[2], scheme.palette[3]].compactMap { $0?.nsColor }
            item.tile = PaletteTile(.swatches(colors), .none)
            return item
        }
    }

    // MARK: Open Repository

    var searchRoot: String {
        TabDirs.expandHome(model.settings.repositories.searchRoot ?? "~")
    }

    /// Repositories whose new worktrees start from the local base branch rather
    /// than its remote copy, chosen since the New Terminal page opened.
    private var worktreeFromLocal: Set<RepositoryId> = []
    /// Base branches chosen on the New Terminal page since it opened.
    private var worktreeBases: [RepositoryId: String] = [:]

    /// The New Terminal page makes a worktree rather than opening a checkout.
    private var newTerminalInWorktree: Bool { model.state.window.newTerminalInWorktree }

    private var remoteFolders: [ServerId: (path: String, folders: Loadable<[ServerPath]>)] = [:]

    private func loadRemoteFolders(_ server: ServerId, path: String?) {
        model.connectOnDemand(server)
        guard let connection = model.connections[server], let main = connection.main else {
            waitingForFolders.insert(server)
            remoteFolders[server] = (path ?? "", .loading)
            return
        }
        waitingForFolders.remove(server)
        let home = model.state.serverHome(server)?.directory.rawValue ?? "/"
        let target = path ?? home
        remoteFolders[server] = (target, .loading)
        Task {
            do {
                let list = try await main.listFolders(ServerPath(target))
                guard connection.main === main, remoteFolders[server]?.path == target else { return }
                remoteFolders[server] = (target, .loaded(list))
            } catch {
                guard connection.main === main, remoteFolders[server]?.path == target else { return }
                remoteFolders[server] = (target, .failed(error.message))
            }
            palette?.refresh()
        }
    }

    private func addRepositoryContent(_ server: ServerId, _ query: String) -> PageContent {
        if !server.isLocal { return remoteAddRepositoryContent(server, query) }
        var sections: [PaletteSection] = []
        let typedPath = query.hasPrefix("/") || query.hasPrefix("~")
        var folderItems: [PaletteItem] = []
        if typedPath {
            folderItems = FolderBrowse.items(query).map { folderItem($0, ranges: []) }
        } else if !query.isEmpty {
            folderItems = rankKeepingOrder(folders.found, key: { ($0 as NSString).lastPathComponent }, query: query, limit: 100)
                .map { entry in
                    folderItem(entry.item, ranges: entry.ranges)
                }
        }
        if folderItems.isEmpty {
            let hint = query.isEmpty ? "Type to search folders, or enter a path"
                : (folders.searching && !typedPath ? "Searching…" : "No folders match “\(query)”")
            var placeholder = PaletteItem(id: "hint", title: hint, target: .apply {})
            placeholder.disabled = true
            folderItems = [placeholder]
        }
        sections.append(PaletteSection("Folders", folderItems))
        var choose = PaletteItem(id: "choose", title: "Choose in Finder…", target: .run { [weak self] in self?.chooseInFinder() })
        choose.tile = .icon(.folder, .gray)
        var location = PaletteItem(id: "location", title: "Change Search Location…", target: .run { [weak self] in
            self?.changeSearchLocation()
        })
        location.subtitle = (TabDirs.abbreviateHome(searchRoot, home: NSHomeDirectory()) ?? searchRoot) + "/"
        location.tile = .icon(.search, .gray)
        sections.append(PaletteSection("More", [choose, location]))
        return PageContent(sections: sections)
    }

    private func folderItem(_ path: String, ranges: [Range<Int>]) -> PaletteItem {
        let name = (path as NSString).lastPathComponent
        var item = PaletteItem(id: path, title: name, target: .run { [weak self] in self?.model.addRepository(path) })
        item.highlights = ranges
        item.subtitle = TabDirs.abbreviateHome((path as NSString).deletingLastPathComponent, home: NSHomeDirectory())
        item.kind = PaletteKind.folder.rawValue
        item.tile = PaletteTile(.file(path: path, isDirectory: true), .none)
        item.actions = [
            PaletteItemAction("open", "Open Repository"),
            PaletteItemAction("add", "Add Repository"),
            PaletteItemAction("reveal", "Reveal in Finder"),
            PaletteItemAction("copy", "Copy Path"),
            PaletteItemAction("parent", "Go to Parent Folder", keepOpen: true),
        ]
        return item
    }

    private func remoteAddRepositoryContent(_ server: ServerId, _ query: String) -> PageContent {
        guard let entry = remoteFolders[server] else { return .loading("Connecting…") }
        switch entry.folders {
        case .loading: return .loading("Loading folders…")
        case .failed(let message): return .error(message)
        case .loaded(let list):
            let needle = Fuzzy.normalize(query)
            var items: [PaletteItem] = []
            var here = PaletteItem(id: entry.path, title: "Add “\((entry.path as NSString).lastPathComponent)”", target: .run { [weak self] in
                self?.model.addRepository(entry.path, server: server)
            })
            here.subtitle = entry.path
            here.tile = .icon(.plus, .pink)
            items.append(here)
            if entry.path != "/" {
                var up = PaletteItem(id: "..", title: "..", target: .apply { [weak self] in
                    self?.loadRemoteFolders(server, path: (entry.path as NSString).deletingLastPathComponent)
                })
                up.tile = PaletteTile(.file(path: "..", isDirectory: true), .none)
                items.append(up)
            }
            for folder in list {
                let name = folder.lastComponent
                guard let match = Fuzzy.match(name, needle) else { continue }
                let path = folder.isAbsolute ? folder.rawValue : (entry.path as NSString).appendingPathComponent(folder.rawValue)
                var item = PaletteItem(id: path, title: name, target: .apply { [weak self] in
                    self?.loadRemoteFolders(server, path: path)
                    self?.palette?.setQuery("")
                })
                item.highlights = match.ranges
                item.kind = PaletteKind.folder.rawValue
                item.tile = PaletteTile(.file(path: path, isDirectory: true), .none)
                item.actions = [PaletteItemAction("browse", "Open Folder"), PaletteItemAction("add", "Add Repository")]
                items.append(item)
            }
            return PageContent(sections: [PaletteSection(entry.path, items)])
        }
    }

    func complete(_ page: PalettePage, query: String, item: String?) -> String? {
        guard case .addRepository(let server) = page, server.isLocal else { return nil }
        if let item, item.hasPrefix("/") {
            return (TabDirs.abbreviateHome(item, home: NSHomeDirectory()) ?? item) + "/"
        }
        return FolderBrowse.complete(query)
    }

    private func chooseInFinder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.directoryURL = URL(fileURLWithPath: searchRoot)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.addRepository(url.path)
    }

    private func changeSearchLocation() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Search Here"
        panel.directoryURL = URL(fileURLWithPath: searchRoot)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var settings = model.settings
        do {
            try settings.setRepositorySearchRoot(TabDirs.abbreviateHome(url.path, home: NSHomeDirectory()) ?? url.path, in: model.dirs.settings)
            model.apply(settings: settings)
        } catch {
            model.report(error)
        }
        palette?.push(.addRepository(.local))
    }

    // MARK: Actions

    func perform(_ page: PalettePage, item raw: String, action: String) {
        let item = raw.split(separator: "/", maxSplits: 1).count == 2 && page == .root
            ? String(raw.split(separator: "/", maxSplits: 1)[1]) : raw
        let tag = raw.split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
        let target: PalettePage = page == .root
            ? (tag == "files" ? .files : tag == "branches" ? .branches(current.id) : tag == "worktrees" ? .worktrees(current.parentId ?? current.id) : page)
            : page
        switch target {
        case .files: fileAction(item, action)
        case .branches(let repository):
            if action == "switch" { switchBranch(repository, item) }
            if action == "delete" { runGit(repository, .deleteLocalBranch(name: item, force: false), done: "Deleted \(item)") }
            branches[repository] = nil
            loadBranches(repository)
        case .changes(let repository): changeAction(repository, item, action)
        case .worktrees:
            guard let id = UUID(uuidString: item).map({ RepositoryId(uuid: $0) }) else { return }
            switch action {
            case "open": model.selectRepository(id); palette?.close()
            case "rename": palette?.close(); actions?.rename(repository: id, anchor: nil)
            case "remove": palette?.close(); model.confirmRemoveWorktree(id)
            default: break
            }
        case .newInRepository(let kind):
            guard let id = UUID(uuidString: item).map({ RepositoryId(uuid: $0) }), let repository = model.state.repository(id) else { return }
            switch action {
            case "open":
                palette?.close()
                model.connectOnDemand(repository.serverId)
                open(kind, in: id)
            case "create":
                palette?.close()
                createWorktree(in: id, query: palette?.currentQuery ?? "", opening: kind)
            case "local":
                worktreeFromLocal.insert(id)
            case "remote":
                worktreeFromLocal.remove(id)
            case "base":
                palette?.push(.worktreeBase(id))
            case "worktree", "checkout":
                _ = model.edit { $0.setNewTerminalInWorktree(action == "worktree") }
            default: break
            }
        case .addRepository(let server):
            if server.isLocal { folderAction(item, action) } else if action == "add" {
                model.addRepository(item, server: server)
                palette?.close()
            } else {
                loadRemoteFolders(server, path: item)
            }
        default:
            break
        }
    }

    private func fileAction(_ path: String, _ action: String) {
        let repository = current
        let absolute = (repository.directory.rawValue as NSString).appendingPathComponent(path)
        switch action {
        case "open":
            palette?.close()
            model.openEditor(repository: repository.id, path: path)
        case "reveal": NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: absolute)])
        case "copy": copy(absolute)
        case "copy-relative": copy(path)
        default: break
        }
    }

    private func changeAction(_ repository: RepositoryId, _ item: String, _ action: String) {
        let parts = item.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { return }
        let path = String(parts[1])
        let staged = parts[0] == "Staged"
        let request: GitAction
        switch action {
        case "diff":
            palette?.close()
            model.openDiff(repository: repository, path: path, staged: staged)
            return
        case "stage": request = .stage([ServerPath(path)])
        case "unstage": request = .unstage([ServerPath(path)])
        case "discard": request = .discard([ServerPath(path)])
        default: return
        }
        guard let side = model.sideClient(for: repository) else { return }
        Task {
            do {
                _ = try await side.git(GitRequest(repository: repository, action: request))
                model.gitChanged(repository)
            } catch {
                model.report(error.message)
            }
            loadChanges(repository)
        }
    }

    private func folderAction(_ path: String, _ action: String) {
        switch action {
        case "open":
            palette?.close()
            model.addRepository(path)
        case "add":
            let shown = model.currentRepository.id
            if model.addRepository(path) != nil, model.state.repository(shown) != nil { model.selectRepository(shown) }
            palette?.close()
        case "reveal": NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        case "copy": copy(path)
        case "parent":
            let parent = (path as NSString).deletingLastPathComponent
            palette?.setQuery((TabDirs.abbreviateHome(parent, home: NSHomeDirectory()) ?? parent) + "/")
        default: break
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        model.presenter?.showToast("Copied", style: .success)
    }
}
