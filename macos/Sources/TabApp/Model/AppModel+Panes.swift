import AppKit
import TabClient
import TabCore
import TabProtocol

extension AppModel {
    // MARK: Opening terminals

    /// A new terminal (Cmd+T): a pane in the current repository's tab, or a
    /// new tab when Home shows. It starts in the focused terminal's folder
    /// when there is one.
    public func newTerminal() {
        newTerminal(in: currentRepository.id)
    }

    /// A new terminal in `repository`, switching to it.
    public func newTerminal(in repository: RepositoryId, command: String? = nil, directory: ServerPath? = nil) {
        guard let target = state.repository(repository), !target.isProject else { return }
        clearSelectedWorktreeCreation()
        let launch = Self.launch(in: target, directory: directory ?? newPaneDirectory(in: target), command: command)
        edit { state in
            _ = try state.openTerminal(repository, launch: launch)
            state.revealCurrentRepository()
        }
        connectOnDemand(target.serverId)
        focusActiveContent()
    }

    /// How a new terminal in `repository` starts: `nil` for a shell in its folder.
    static func launch(in repository: Repository, directory: ServerPath, command: String? = nil) -> TerminalLaunch? {
        let command = command.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        let directory = directory == repository.directory ? nil : directory
        return directory == nil && command == nil ? nil : TerminalLaunch(directory: directory, command: command)
    }

    /// A new Home terminal (Cmd+N).
    public func newHomeTerminal() {
        newTerminal(in: state.home.id)
    }

    /// Where a new terminal in `repository` starts: the focused terminal's
    /// folder when it is in the same repository (or anywhere on the same server,
    /// for Home), else the repository's.
    public func newPaneDirectory(in repository: Repository) -> ServerPath {
        guard let pane = activePane,
              state.paneServer(pane) == repository.serverId,
              repository.home || state.paneRepository(pane) == repository.id,
              let directory = (panes.controller(for: pane) as? TerminalPane)?.directory
        else { return repository.directory }
        return directory
    }

    /// Splits the active pane with a new terminal on `edge` (Cmd+D, Cmd+Shift+D).
    public func split(_ edge: Direction) {
        guard let pane = activePane, let repositoryId = state.paneRepository(pane), let repository = state.repository(repositoryId) else {
            newTerminal()
            return
        }
        guard !repository.isProject else { return }
        let launch = Self.launch(in: repository, directory: newPaneDirectory(in: repository))
        edit { state in _ = try state.splitPane(pane, edge: edge, launch: launch) }
        focusActiveContent()
    }

    /// Opens a running session of `repository` that no tab shows.
    public func openExistingSession(_ session: SessionId, in repository: RepositoryId) {
        guard !isProject(repository) else { return }
        clearSelectedWorktreeCreation()
        edit { state in
            guard state.repository(repository) != nil else { return }
            try state.openPane(repository, Pane(content: .terminal(session: session)))
        }
        focusActiveContent()
    }

    // MARK: New tabs and panes

    /// Opens a new tab (a new sidebar card) showing one `kind` pane. Only
    /// Home holds several tabs, so the tab goes in the Home shown now, or
    /// this Mac's.
    @discardableResult
    public func newTab(_ kind: PaneKind) -> PaneId? {
        let home = currentRepository.home ? currentRepository.id : state.home.id
        switch kind {
        case .terminal:
            newTerminal(in: home)
            return activePane
        case .agent: return newAgent(in: home)
        case .browser: return openBrowser(repository: home)
        case .simulator: return openSimulator(repository: home)
        case .editor, .diff: return nil
        }
    }

    /// Adds a `kind` pane to an existing tab, on `edge` of the pane it
    /// shows: the Home tab `tab`, or `repository`'s tab. A repository with no tab
    /// yet gets one holding the pane.
    @discardableResult
    public func newPane(_ kind: PaneKind, in repository: RepositoryId, tab: TabId? = nil, edge: Direction = .right) -> PaneId? {
        guard let target = state.repository(repository), !target.isProject else { return nil }
        clearSelectedWorktreeCreation()
        let shown = tab.flatMap { id in target.tabs.first { $0.id == id } } ?? (target.home ? nil : target.tabs.first)
        let anchor = shown.flatMap { tab in
            activePane.flatMap { tab.layout.contains($0) ? $0 : nil } ?? state.shownPane(tab) ?? tab.layout.leaves.last
        }
        guard let anchor else {
            switch kind {
            case .terminal:
                newTerminal(in: repository)
                return activePane
            case .agent: return newAgent(in: repository)
            case .browser: return openBrowser(repository: repository)
            case .simulator: return openSimulator(repository: repository)
            case .editor, .diff: return nil
            }
        }
        let content: PaneContent
        switch kind {
        case .terminal: content = .terminal(session: nil)
        case .agent: content = .agent(session: SessionId(), provider: .claude)
        case .simulator: content = .simulator(SimulatorPane())
        case .browser:
            do {
                content = .browser(try newBrowserState(url: nil, profile: nil))
            } catch {
                report(error)
                return nil
            }
        case .editor, .diff: return nil
        }
        let launch = kind == .terminal ? Self.launch(in: target, directory: newPaneDirectory(in: target)) : nil
        let pane = Pane(content: content, launch: launch)
        guard edit({ state in
            try state.insertSplitPane(after: anchor, pane, edge: edge)
            try state.focusPane(pane.id)
            state.revealCurrentRepository()
        }) else { return nil }
        if kind == .terminal || kind == .agent { connectOnDemand(target.serverId) }
        focusActiveContent()
        return pane.id
    }

    // MARK: Other pane kinds

    /// Opens an agent pane in a repository's tab, or a new tab in Home; its initial
    /// provider is an internal seed for the composer.
    @discardableResult
    public func newAgent(in repository: RepositoryId? = nil, provider: TabCore.AgentChatProvider = .claude) -> PaneId? {
        let target = repository ?? currentRepository.id
        guard let repository = state.repository(target) else { return nil }
        // A project shows its coordinator alone; threads open through `openProjectThread`.
        guard !repository.isProject || projectAcceptsCoordinator(repository) else { return nil }
        clearSelectedWorktreeCreation()
        var opened: PaneId?
        guard edit({ opened = try $0.openAgent(target, provider: provider) }) else { return nil }
        connectOnDemand(repository.serverId)
        focusActiveContent()
        return opened
    }

    /// Shows a running terminal or agent conversation for `tab pane new` and
    /// `tab tab new`: focuses the pane already showing it, else opens one as a
    /// new tab of Home, or beside the pane showing `beside` on the same
    /// server, else in its repository.
    @discardableResult
    public func show(_ request: AppPane) -> PaneId? {
        if let shown = state.paneShowing(request.session) {
            focusPane(shown)
            return shown
        }
        guard let repository = state.repository(request.repository) else { return nil }
        // A project splits in nothing; only its coordinator opens, into its empty tab.
        if repository.isProject {
            guard request.kind == .agent, projectAcceptsCoordinator(repository) else { return nil }
        }
        let provider = request.provider ?? .claude
        let content: PaneContent = request.kind == .agent
            ? .agent(session: request.session, provider: provider) : .terminal(session: request.session)
        let anchor = try? newPaneAnchor(request.anchor, beside: request.beside, in: repository)
        let caller = request.beside.flatMap(state.paneShowing)
        var opened: PaneId?
        if request.placement == .tab, repository.home {
            let pane = Pane(content: content)
            guard edit({ _ = try $0.openTab(repository.id, pane) }) else { return nil }
            opened = pane.id
        } else if let anchor {
            let pane = Pane(content: content)
            let plan = tab(holding: anchor).flatMap {
                PaneComposition.plan(
                    for: PaneKind(content),
                    in: $0,
                    caller: caller,
                    explicitEdge: request.edge,
                    explicitAnchor: request.anchor != nil ? anchor : nil,
                    explicitSharePercent: request.share,
                    dock: request.dock == true,
                    viewport: paneViewport
                )
            } ?? PaneComposition.Plan(anchor: anchor, edge: request.edge ?? .right)
            guard edit({ state in
                try state.insertComposedPane(pane, plan: plan, focus: true)
                state.revealCurrentRepository()
            }) else { return nil }
            opened = pane.id
        } else if request.kind == .agent {
            guard edit({ opened = try $0.openAgent(repository.id, session: request.session, provider: provider) }) else { return nil }
        } else {
            openExistingSession(request.session, in: repository.id)
            opened = state.paneShowing(request.session)
        }
        connectOnDemand(repository.serverId)
        focusActiveContent()
        return opened
    }

    /// Opens a simulator, editor or diff pane for `tab pane new` and `tab tab new`:
    /// focuses the editor or diff already showing its file, else opens one as a
    /// new tab of Home, or beside the pane showing `beside` on the same server,
    /// else in its repository.
    @discardableResult
    public func add(_ request: AppNewPane) -> PaneId? {
        guard let repository = state.repository(request.repository), !repository.isProject else { return nil }
        let content: PaneContent
        var line: Int?
        do {
            switch request.content {
            case .simulator(let simulator): content = .simulator(simulator)
            case .editor(let path, let at):
                content = .editor(path: try PaneContent.relativePath(Self.relative(path, in: repository)))
                line = at
            case .diff(let path, let staged):
                content = .diff(path: try PaneContent.relativePath(Self.relative(path, in: repository)), staged: staged)
            }
        } catch {
            return nil
        }
        let isFile = if case .simulator = content { false } else { true }
        var opened = isFile ? repository.tabs.flatMap(\.panes).first { $0.content == content }?.id : nil
        if let opened {
            focusPane(opened)
        } else {
            let pane = Pane(content: content)
            let anchor = try? newPaneAnchor(request.anchor, beside: request.beside, in: repository)
            let caller = request.beside.flatMap(state.paneShowing)
            if request.placement == .tab, repository.home {
                guard edit({ _ = try $0.openTab(repository.id, pane) }) else { return nil }
            } else if let anchor {
                let simulatorName: String? = if case .simulator(let sim) = content { sim.name } else { nil }
                let plan = tab(holding: anchor).flatMap {
                    PaneComposition.plan(
                        for: PaneKind(content),
                        simulatorName: simulatorName,
                        in: $0,
                        caller: caller,
                        explicitEdge: request.edge,
                        explicitAnchor: request.anchor != nil ? anchor : nil,
                        explicitSharePercent: request.share,
                        dock: request.dock == true,
                        viewport: paneViewport
                    )
                } ?? PaneComposition.Plan(anchor: anchor, edge: request.edge ?? .right)
                guard edit({ state in
                    try state.insertComposedPane(pane, plan: plan, focus: true)
                    state.revealCurrentRepository()
                }) else { return nil }
            } else {
                guard edit({ try $0.openPane(repository.id, pane) }) else { return nil }
            }
            opened = pane.id
        }
        guard let opened else { return nil }
        if let line {
            editorLocations[opened] = (line, 1)
            (controller(for: opened) as? EditorLocationReceiver)?.reveal(line: line, column: 1)
        }
        focusActiveContent()
        return opened
    }

    /// The pane a pane from the command line opens beside: the one `anchor`
    /// names, else the pane showing `beside`, the terminal or agent that asked.
    /// Either must be in a non-project tab of `repository`'s server, which runs the new pane.
    func newPaneAnchor(_ anchor: String?, beside: SessionId?, in repository: Repository) throws -> PaneId? {
        let caller = beside.flatMap(state.paneShowing)
        guard let anchor else {
            return caller.flatMap { pane in
                state.paneServer(pane) == repository.serverId && project(of: pane) == nil ? pane : nil
            }
        }
        let named = try paneSelector(caller: caller).resolve(anchor)
        guard state.paneServer(named) == repository.serverId else {
            throw ModelError("that pane is in a tab of another computer, so the new pane can't open beside it")
        }
        guard project(of: named) == nil else {
            throw ModelError("that pane is in a project, which can't split; open panes in a repository or worktree tab instead")
        }
        return named
    }

    /// Opens the existing server-owned conversation targeted by a body citation/link.
    @discardableResult
    func openExistingAgent(_ snapshot: AgentChatSnapshot) -> PaneId? {
        guard let repository = state.repository(snapshot.repository) else { return nil }
        if repository.isProject {
            return openProjectThread(session: snapshot.session, provider: snapshot.provider, in: repository.id)
        }
        var opened: PaneId?
        guard edit({ opened = try $0.openAgent(repository.id, session: snapshot.session, provider: snapshot.provider) }) else { return nil }
        connectOnDemand(repository.serverId)
        focusActiveContent()
        return opened
    }

    /// Opens a file in an editor pane beside the focused pane, or focuses
    /// the repository's editor for it. `line` and `column` are 1-based.
    @discardableResult
    public func openEditor(repository: RepositoryId, path: String, line: Int? = nil, column: Int? = nil) -> PaneId? {
        guard !isProject(repository) else { return nil }
        var opened: PaneId?
        guard edit({ opened = try $0.openEditorPane(repository, path: RemoteFileCopy.reference(for: path) ?? Self.relative(path, in: $0.repository(repository))) }),
              let pane = opened else { return nil }
        if let line { editorLocations[pane] = (line, column ?? 1) }
        (controller(for: pane) as? EditorLocationReceiver)?.reveal(line: line, column: column)
        focusActiveContent()
        return pane
    }

    /// Opens a file's working tree or staged diff, or focuses the open one.
    @discardableResult
    public func openDiff(repository: RepositoryId, path: String, staged: Bool) -> PaneId? {
        guard !isProject(repository) else { return nil }
        var opened: PaneId?
        guard edit({ opened = try $0.openDiffPane(repository, path: Self.relative(path, in: $0.repository(repository)), staged: staged) })
        else { return nil }
        focusActiveContent()
        return opened
    }

    /// Opens a browser pane in `repository` (the current one by default).
    @discardableResult
    public func openBrowser(url: String? = nil, repository: RepositoryId? = nil, profile: String? = nil, select: Bool = true) -> PaneId? {
        guard !isProject(repository ?? currentRepository.id) else { return nil }
        let browser: BrowserPane
        do {
            browser = try newBrowserState(url: url, profile: profile == "" ? nil : profile)
        } catch {
            report(error)
            return nil
        }
        let target = repository ?? currentRepository.id
        var opened: PaneId?
        guard edit({ opened = try $0.openBrowser(target, browser, select: select).1 })
        else { return nil }
        if select { focusActiveContent() }
        return opened
    }

    /// Opens a simulator pane in `repository` (the current one by default),
    /// showing the simulator picker.
    @discardableResult
    public func openSimulator(repository: RepositoryId? = nil, select: Bool = true) -> PaneId? {
        let target = repository ?? currentRepository.id
        guard !isProject(target) else { return nil }
        var opened: PaneId?
        guard edit({ opened = try $0.openSimulator(target, SimulatorPane(), select: select).1 }) else { return nil }
        if select { focusActiveContent() }
        return opened
    }

    /// The line and column an editor pane was opened at, taken once.
    public func takeEditorLocation(_ pane: PaneId) -> (line: Int, column: Int)? {
        editorLocations.removeValue(forKey: pane)
    }

    static func relative(_ path: String, in repository: Repository?) -> String {
        guard path.hasPrefix("/"), let root = repository?.directory.rawValue else { return path }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    // MARK: Focus

    /// Focuses `pane`, selecting its repository and tab.
    public func focusPane(_ pane: PaneId) {
        guard state.window.activePane != pane || state.currentRepository.id != state.paneRepository(pane) else {
            controller(for: pane)?.focusContent()
            return
        }
        clearSelectedWorktreeCreation()
        edit { try $0.focusPane(pane) }
        controller(for: pane)?.focusContent()
    }

    /// Makes `pane` the active one when a click lands in it, leaving the
    /// keyboard to whatever the click gives it, as a terminal gaining focus
    /// does for itself.
    public func activatePane(_ pane: PaneId) {
        guard state.window.activePane != pane || state.currentRepository.id != state.paneRepository(pane) else { return }
        edit { try $0.focusPane(pane) }
    }

    /// Gives the keyboard to the active pane's content.
    public func focusActiveContent() {
        guard activeWorktreeCreation == nil, let pane = activePane else { return }
        Task { [weak self] in
            for attempt in 0..<100 {
                guard let self, self.activePane == pane, let controller = self.controller(for: pane) else { return }
                if attempt > 0 {
                    guard let window = self.presenter?.window, window.isKeyWindow,
                          window.firstResponder == nil || window.firstResponder === window else { return }
                }
                controller.focusContent()
                guard controller is EditorPaneContent, !controller.hasFocus else { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// Gives the keyboard to the active pane when nothing in the window has
    /// it, such as when the window first becomes key after launch.
    public func focusActiveContentIfIdle() {
        guard let window = presenter?.window, window.firstResponder == nil || window.firstResponder === window else { return }
        focusActiveContent()
    }

    /// Focuses the pane on `direction` of the active one (Cmd+Opt+Arrows).
    public func focus(_ direction: Direction) {
        guard let pane = activePane, let neighbor = state.neighbor(of: pane, direction) else { return }
        focusPane(neighbor)
    }

    public func toggleZoom(_ pane: PaneId? = nil) {
        guard let pane = pane ?? activePane else { return }
        edit { try $0.toggleZoom(pane) }
        focusActiveContent()
    }

    public func positionPane(_ pane: PaneId, edge: Direction, share: Double) {
        edit { try $0.positionPane(pane, edge: edge, share: share) }
        focusActiveContent()
    }

    public func equalizeSplits() {
        guard let pane = activePane else { return }
        edit { try $0.equalizeSplits(pane) }
    }

    /// Sets a split's ratio while its gutter is dragged.
    public func setRatio(tab: TabId, path: [Branch], ratio: Double) {
        edit { try $0.setRatio(tab, path: path, ratio: ratio) }
    }

    /// Drops `pane` on `target`: on an edge, or swapping places.
    public func drop(_ pane: PaneId, on target: DropTarget) {
        edit { state in
            switch target {
            case .swap(let other): try state.movePane(pane, onto: other, edge: nil)
            case let .dock(anchor, edge, level): try state.dockPane(pane, beside: anchor, edge: edge, level: level)
            }
        }
    }

    // MARK: Closing

    /// Closes `pane` after its content agrees, such as a confirmation that a
    /// program is running. A terminal ends unless another pane shows it, or
    /// detaches when Settings closes terminals that way.
    public func closePane(_ pane: PaneId? = nil) {
        guard let pane = pane ?? activePane else { return }
        if let project = project(of: pane) {
            // The coordinator stays; a thread closes back to it, its conversation kept.
            if !isCoordinatorPane(pane) { closeProjectThread(in: project.id) }
            return
        }
        Task {
            guard await controller(for: pane)?.willClose() ?? true else { return }
            if let repository = worktreeClosingLastPane(pane) {
                closeWorktree(repository, approved: [pane], requiresConfirmation: true)
                return
            }
            guard await controller(for: pane)?.commitClose() ?? true else { return }
            remove(pane)
            focusActiveContent()
        }
    }

    /// Closing the last pane must use the worktree removal flow.
    func worktreeClosingLastPane(_ pane: PaneId) -> RepositoryId? {
        guard let id = state.paneRepository(pane), let repository = state.repository(id),
              repository.kind == .worktree, repository.tabs.flatMap(\.panes).count == 1 else { return nil }
        return id
    }

    func remove(_ pane: PaneId, remembered: Bool = true) {
        guard let found = state.pane(pane) else { return }
        if state.browser(pane) != nil { BrowserAnnotationStore.delete(root: browserProfiles.root, pane: pane.description) }
        if remembered { rememberClosedBrowser(pane) }
        if found.content.isTerminal {
            if settings.window.closeBehavior == .detach {
                edit { try $0.detachPane(pane) }
            } else {
                edit { try $0.closePane(pane) }
            }
        } else {
            edit { try $0.closePane(pane) }
        }
        panes.remove(pane)
    }

    /// Closes every pane of the current repository, or the current Home
    /// terminal (Cmd+Shift+W). Closing a worktree's tab removes the worktree.
    public func closeTab() {
        let repository = currentRepository
        guard !repository.isProject else { return }
        if repository.kind == .worktree { return closeWorktree(repository.id) }
        guard let tab = activeTab else { return }
        closePanes(tab.panes.map(\.id))
    }

    /// Closes a sidebar card: its tab's panes, or the whole worktree.
    public func close(_ target: SidebarListing.Target) {
        switch target {
        case .tab(let id):
            guard let tab = state.repositories.lazy.flatMap(\.tabs).first(where: { $0.id == id }),
                  !state.repositories.contains(where: { $0.isProject && $0.tabs.contains { $0.id == id } }) else { return }
            closePanes(tab.panes.map(\.id))
        case .repository(let id):
            guard let repository = state.repository(id), !repository.isProject else { return }
            if repository.kind == .worktree { return closeWorktree(id) }
            let selected = state.window.selectedTab[id]
            guard let tab = repository.tabs.first(where: { $0.id == selected }) ?? repository.tabs.first else { return }
            closePanes(tab.panes.map(\.id))
        }
    }

    private func closePanes(_ ids: [PaneId]) {
        Task {
            guard await panesWillClose(ids) else { return }
            await commitClose(ids)
        }
    }

    /// Asks each pane whether it may close, such as a running program's
    /// confirmation; false when one refuses.
    func panesWillClose(_ ids: [PaneId]) async -> Bool {
        for id in ids {
            guard await controller(for: id)?.willClose() ?? true else { return false }
        }
        return true
    }

    /// Closes panes that agreed to close; false when one stays open.
    @discardableResult
    func commitClose(_ ids: [PaneId]) async -> Bool {
        defer { focusActiveContent() }
        for id in ids {
            guard await controller(for: id)?.commitClose() ?? true else { return false }
            remove(id)
        }
        return true
    }

    /// Closes the pane but leaves its terminal running.
    public func detachTerminal(_ pane: PaneId? = nil) {
        guard let pane = pane ?? activePane, state.pane(pane)?.content.isTerminal == true else { return }
        edit { try $0.detachPane(pane) }
        panes.remove(pane)
        focusActiveContent()
    }

    // MARK: Repositories and tabs

    /// Shows `repository`, connecting its server when needed.
    public func selectRepository(_ repository: RepositoryId) {
        guard let target = state.repository(repository), target.status == .available else { return }
        clearSelectedWorktreeCreation()
        edit { state in
            try state.selectRepository(repository)
            state.revealCurrentRepository()
        }
        noteRecent(repository)
        connectOnDemand(target.serverId)
        focusActiveContent()
    }

    /// Shows a Home terminal.
    public func selectTab(_ tab: TabId) {
        guard let repository = state.repositories.first(where: { $0.tabs.contains { $0.id == tab } }) else { return }
        clearSelectedWorktreeCreation()
        edit { try $0.selectTab(repository.id, tab) }
        connectOnDemand(repository.serverId)
        focusActiveContent()
    }

    /// Selects a sidebar card.
    public func select(_ target: SidebarListing.Target) {
        switch target {
        case .tab(let tab): selectTab(tab)
        case .repository(let repository): selectRepository(repository)
        }
    }

    /// A click on a pane row of `target`'s sidebar card, or on a subtask
    /// under one, focuses that pane. A project's card row stands for the
    /// project, not a pane, and a pane closed since the card drew is gone,
    /// so either selects the card instead.
    public func selectCardPane(_ pane: PaneId, of target: SidebarListing.Target) {
        guard state.pane(pane) != nil else { return select(target) }
        focusPane(pane)
    }

    /// Readies a card's tab while hidden, such as when the pointer comes
    /// onto the card, so selecting it shows it at once.
    public func prepare(_ target: SidebarListing.Target) {
        let tab: TabId?
        switch target {
        case .tab(let id): tab = id
        case .repository(let id):
            guard let repository = state.repository(id), repository.status == .available else { return }
            connectOnDemand(repository.serverId)
            let selected = state.window.selectedTab[id]
            tab = (repository.tabs.first { $0.id == selected } ?? repository.tabs.first)?.id
        }
        if let tab { prepareTabAction?(tab) }
    }

    /// Cmd+1–9: the sidebar's nth card.
    public func selectCard(_ index: Int) {
        let targets = sidebarListing.targets
        guard targets.indices.contains(index) else { return }
        select(targets[index])
    }

    /// Ctrl+1–9: the sidebar's nth repository.
    public func selectRepository(at index: Int) {
        let repositories = navigationRepositories
        guard repositories.indices.contains(index) else { return }
        selectRepository(preferredWorktree(repositories[index]))
    }

    /// Next or previous card (Cmd+] / Cmd+[).
    public func cycleCard(forward: Bool) {
        let targets = sidebarListing.targets
        guard !targets.isEmpty else { return }
        let current: SidebarListing.Target = currentRepository.home
            ? activeTab.map { .tab($0.id) } ?? .repository(currentRepository.id)
            : .repository(currentRepository.id)
        let next = targets.firstIndex(of: current).map { index in
            forward ? (index + 1) % targets.count : (index - 1 + targets.count) % targets.count
        } ?? (forward ? 0 : targets.count - 1)
        select(targets[next])
    }

    /// Next or previous repository (Ctrl+] / Ctrl+[).
    public func cycleRepository(forward: Bool) {
        let repositories = navigationRepositories
        guard !repositories.isEmpty else { return }
        let current = currentRepository.parentId ?? currentRepository.id
        let next = repositories.firstIndex(of: current).map { index in
            forward ? (index + 1) % repositories.count : (index - 1 + repositories.count) % repositories.count
        } ?? 0
        selectRepository(preferredWorktree(repositories[next]))
    }

    /// Listed top-level repositories whose folders are there.
    public var navigationRepositories: [RepositoryId] {
        listingBuilder().listedParents().filter { $0.status == .available }.map(\.id)
    }

    /// The worktree of `parent` to show: the current one, else the most
    /// recently used, else the parent.
    public func preferredWorktree(_ parent: RepositoryId) -> RepositoryId {
        let current = currentRepository
        if (current.id == parent || current.parentId == parent) && current.status == .available { return current.id }
        return appearance.worktreeRecent.first { id in
            guard let candidate = state.repository(id) else { return false }
            return (candidate.id == parent || candidate.parentId == parent) && candidate.status == .available
        } ?? parent
    }

    /// Puts `repository` first among the recent ones. Switching repositories only
    /// reorders the sidebar, so the change is written shortly after, once for
    /// a run of switches, rather than on every switch.
    func noteRecent(_ repository: RepositoryId) {
        guard appearance.repositoryRecent.first != repository || appearance.worktreeRecent.first != repository else { return }
        settings.appearance.repositoryRecent.removeAll { $0 == repository }
        settings.appearance.repositoryRecent.insert(repository, at: 0)
        settings.appearance.repositoryRecent = Array(settings.appearance.repositoryRecent.prefix(50))
        settings.appearance.worktreeRecent.removeAll { $0 == repository }
        settings.appearance.worktreeRecent.insert(repository, at: 0)
        settings.appearance.worktreeRecent = Array(settings.appearance.worktreeRecent.prefix(50))
        notify(.state)
        scheduleAppearanceSave()
    }
}

/// An editor pane that can jump to a line once open.
@MainActor
public protocol EditorLocationReceiver: AnyObject {
    func reveal(line: Int?, column: Int?)
}

/// Where a dragged pane lands.
public enum DropTarget: Equatable, Sendable {
    case swap(PaneId)
    /// Beside `pane`, or beside the enclosing row or column `level` picks.
    case dock(pane: PaneId, edge: Direction, level: Int)
}
