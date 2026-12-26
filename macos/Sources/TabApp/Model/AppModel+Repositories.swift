import AppKit
import TabClient
import TabCore
import TabProtocol

extension AppModel {
    // MARK: Repositories

    /// Adds a folder as a repository of `server` and shows it; a folder that
    /// already is one is selected instead.
    @discardableResult
    public func addRepository(_ directory: String, server: ServerId = .local) -> RepositoryId? {
        let path = server.isLocal ? URL(fileURLWithPath: directory).standardizedFileURL.path : directory
        let canonical = server.isLocal ? URL(fileURLWithPath: path).resolvingSymlinksInPath().path : path
        if let existing = state.repositories.first(where: {
            guard $0.serverId == server else { return false }
            let saved = $0.directory.rawValue
            return saved == path || (server.isLocal && URL(fileURLWithPath: saved).resolvingSymlinksInPath().path == canonical)
        }) {
            edit { state in
                state.refreshRepositoryStatuses()
                state.joinActiveWorkspace(existing.id)
            }
            selectRepository(existing.id)
            return existing.id
        }
        if server.isLocal, path == state.home.directory.rawValue {
            selectRepository(state.home.id)
            return state.home.id
        }
        var added: RepositoryId?
        guard edit({ added = try $0.addRepository(server: server, directory: path) }) else { return nil }
        if let added {
            noteRecent(added)
            refreshGit(added)
        }
        return added
    }

    /// Renames a repository; empty names are refused.
    public func renameRepository(_ repository: RepositoryId, to name: String) {
        edit { try $0.renameRepository(repository, to: name) }
    }

    /// Lets the repository's own `.config/tab/settings.json` commands run, or stops them.
    public func setRunsSettingsCommands(_ repository: RepositoryId, _ enabled: Bool) {
        edit { try $0.setRunsSettingsCommands(repository, enabled) }
    }

    /// Moves a repository before `target` in the sidebar, among its own
    /// server's repositories.
    public func moveRepository(_ repository: RepositoryId, before target: RepositoryId) {
        guard repository != target, let destination = state.repositories.firstIndex(where: { $0.id == target }),
              let source = state.repositories.firstIndex(where: { $0.id == repository }),
              state.repository(repository)?.serverId.isLocal == state.repository(target)?.serverId.isLocal
        else { return }
        let index = source < destination ? destination : destination
        edit { try $0.moveRepository(repository, to: index) }
    }

    /// Removes a repository after confirmation, ending its terminals.
    public func confirmRemoveRepository(_ repository: RepositoryId) {
        guard let target = state.repository(repository), !target.home else { return }
        Task {
            let confirmed = await presenter?.confirm(
                title: "Remove “\(title(of: target))”?",
                message: "Its terminals end and it leaves the sidebar. Its folder and files stay where they are.",
                confirm: "Remove Repository",
                destructive: true
            ) ?? true
            guard confirmed else { return }
            removeRepository(repository)
        }
    }

    /// Removes a repository; its server ends its terminals when it removes it.
    public func removeRepository(_ repository: RepositoryId) {
        guard state.repository(repository) != nil else { return }
        let children = state.repositories.filter { $0.parentId == repository }.map(\.id)
        edit { state in
            for child in children { _ = try state.removeRepository(child) }
            _ = try state.removeRepository(repository)
        }
    }

    /// Ends `sessions` on a server that is connected.
    func endSessions(_ sessions: [SessionId], on server: ServerId) {
        guard !sessions.isEmpty, let main = connections[server]?.main else { return }
        Task {
            for session in sessions { try? await main.endSession(session) }
        }
    }

    // MARK: Workspaces

    @discardableResult
    public func createWorkspace(_ name: String, adding repository: RepositoryId? = nil) -> WorkspaceId? {
        var created: WorkspaceId?
        guard edit({ state in
            created = try state.createWorkspace(name)
            if let repository, let created { try state.setWorkspaceMember(created, repository: repository, member: true) }
        }) else { return nil }
        return created
    }

    public func renameWorkspace(_ id: WorkspaceId, to name: String) {
        edit { try $0.renameWorkspace(id, to: name) }
    }

    public func deleteWorkspace(_ id: WorkspaceId) {
        edit { try $0.deleteWorkspace(id) }
    }

    /// Filters the sidebar to a workspace; `nil` lists every repository.
    public func selectWorkspace(_ id: WorkspaceId?) {
        edit { state in
            try state.selectWorkspace(id)
            if !state.showsTabs(of: state.currentRepository) { try state.selectRepository(state.home.id) }
        }
    }

    public func selectRemoteServersWorkspace() {
        edit { $0.selectRemoteServers() }
    }

    public func setWorkspaceMember(_ id: WorkspaceId, repository: RepositoryId, member: Bool) {
        edit { try $0.setWorkspaceMember(id, repository: repository, member: member) }
    }

    /// Whether the fixed Remote Servers workspace is offered.
    public var offersRemoteServersWorkspace: Bool {
        state.repositories.contains(where: \.isRemoteHome)
    }

    // MARK: Sidebar

    /// Whether the left sidebar is visible in the current tab.
    public var sidebarExpanded: Bool {
        activeTab?.zoomed == nil && appearance.sidebarExpanded
    }

    public func toggleSidebar() {
        let expanded = !sidebarExpanded
        if activeTab?.zoomed != nil { toggleZoom() }
        updateAppearance { $0.sidebarExpanded = expanded }
    }

    public func setSidebarWidth(_ width: CGFloat) {
        let clamped = min(max(width, Metrics.sidebarMinimumWidth), Metrics.sidebarMaximumWidth)
        updateAppearance { $0.sidebarExpandedWidth = Double(clamped) }
    }

    public var sidebarWidth: CGFloat {
        let width = appearance.sidebarExpandedWidth.map { CGFloat($0) } ?? Metrics.sidebarExpandedWidth
        return min(max(width, Metrics.sidebarMinimumWidth), Metrics.sidebarMaximumWidth)
    }

    public func setSidebarHost(_ host: SidebarHost) {
        updateAppearance { $0.sidebarHost = host }
        if !host.matches(currentRepository.serverId) {
            edit { try $0.selectRepository($0.home.id) }
        }
    }

    // MARK: Worktrees

    /// The repository new worktrees go under: the current repository.
    public var newWorktreeTarget: RepositoryId? {
        let current = currentRepository
        let root = current.parentId ?? current.id
        guard let repository = state.repository(root), !repository.home, repository.status == .available,
              git[root]?.isRepository ?? false else { return nil }
        return root
    }

    /// Creates a worktree of `parent` and opens it, the server running its
    /// `open` commands. `base` nil checks out an existing branch.
    public func createWorktree(parent: RepositoryId, name: String, branch: String, base: String?,
                               directory: String) async -> String? {
        guard sideClient(for: parent) != nil else { return "Connect to the server to create a worktree." }
        let creationId = beginWorktreeCreation(WorktreeCreation(
            parent: parent, name: name, branch: branch, base: base,
            status: "Creating worktree…"
        ))
        defer { endWorktreeCreation(creationId) }
        let intent = WorktreeIntent(
            action: .create(repository: RepositoryId(), directory: ServerPath(directory), branch: branch, base: base),
            options: WorktreeOptions(name: name, runCommands: true)
        )
        return await runWorktreeCreation(creationId: creationId, parent: parent, intent: intent, opening: nil, setup: nil)
    }

    @discardableResult
    private func beginWorktreeCreation(_ creation: WorktreeCreation) -> UUID {
        worktreeCreations.append(creation)
        selectedWorktreeCreation = creation.id
        syncVisible()
        notify(.state)
        return creation.id
    }

    private func updateWorktreeCreation(_ id: UUID, _ change: (inout WorktreeCreation) -> Void) {
        guard let index = worktreeCreations.firstIndex(where: { $0.id == id }) else { return }
        var updated = worktreeCreations[index]
        change(&updated)
        guard updated != worktreeCreations[index] else { return }
        worktreeCreations[index] = updated
        notify(.state)
    }

    private func endWorktreeCreation(_ id: UUID) {
        let removed = worktreeCreations.contains { $0.id == id }
        worktreeCreations.removeAll { $0.id == id }
        if selectedWorktreeCreation == id {
            selectedWorktreeCreation = nil
            syncVisible()
            notify(.state)
        } else if removed {
            notify(.state)
        }
    }

    /// Sends a worktree creation and opens what it made: the repository, or
    /// with `opening` a new pane of that kind in it. `setup` runs in a new
    /// terminal where the user can watch, beside an agent pane.
    private func runWorktreeCreation(creationId: UUID, parent: RepositoryId, intent: WorktreeIntent,
                                     opening: PaneKind?, setup: [BranchCommand]?) async -> String? {
        guard let side = sideClient(for: parent) else { return "Connect to the server to create a worktree." }
        do {
            let reply = try await side.git(GitRequest(repository: parent, action: .worktree(intent)))
            let created: RepositoryDescriptor?
            switch reply {
            case .repository(let descriptor): created = descriptor
            case .worktreeSetupFailed(let descriptor, let message):
                report("Worktree created, but its open commands failed: \(message)")
                created = descriptor
            default: created = nil
            }
            if let server = state.repositoryServer(parent) { await applyLatestCatalog(server) }
            guard let created else { return nil }
            guard state.repository(created.id) != nil else {
                report("“\(created.name)” was created, but Tab couldn't load it yet; it appears once the server reconnects.")
                return nil
            }
            // Only a repository with a remote had something to fetch.
            if intent.options?.fetchBase == true, case .create(_, _, _, let base?) = intent.action,
               git[parent]?.summary?.upstream != nil,
               case .summary(let summary?)? = try? await side.git(GitRequest(repository: created.id, action: .summary)),
               summary.base == base {
                presenter?.showToast("Couldn't fetch the latest \(base), so “\(created.name)” starts from your local copy.", error: false)
            }
            // Remove the placeholder right as the real worktree opens so the
            // coalesced state notification swaps them in one frame.
            endWorktreeCreation(creationId)
            if let opening {
                let command = setup.flatMap { $0.isEmpty ? nil : $0 }.map {
                    Self.setupCommand($0, worktree: created, repository: state.repository(parent)?.directory.rawValue ?? "",
                                      branch: git[created.id]?.summary?.branch ?? created.name)
                }
                if opening == .agent, command == nil {
                    newAgent(in: created.id)
                } else {
                    newTerminal(in: created.id, command: command, directory: created.directory)
                    if opening == .agent { newPane(.agent, in: created.id) }
                }
            } else {
                selectRepository(created.id)
            }
            refreshGit(created.id)
            return nil
        } catch {
            return error.message
        }
    }

    /// Creates a worktree of `parent` in one step and opens an `opening`
    /// pane in it: branch `name` from `base` (the default branch when nil),
    /// fetched from its remote first when `fetchBase`, where the settings put
    /// worktrees. An existing branch is checked out instead, or its worktree
    /// opened when one already has it. An empty `name` gets a short random
    /// one. The settings' `open` commands run in its first terminal, where
    /// the user can watch them.
    public func quickWorktree(parent: RepositoryId, name: String, base chosen: String? = nil, fetchBase: Bool = false,
                              opening: PaneKind = .terminal) {
        guard let side = sideClient(for: parent) else { return report("Connect to the server to create a worktree.") }
        let typed = Self.quickBranchName(name)
        let creationId = beginWorktreeCreation(WorktreeCreation(
            parent: parent,
            name: typed.isEmpty ? WorktreeCreation.placeholderName : typed,
            branch: typed.isEmpty ? nil : typed,
            base: chosen,
            opening: opening,
            status: "Preparing worktree…"
        ))
        Task {
            defer { endWorktreeCreation(creationId) }
            let branches: [GitBranch]
            do {
                branches = try await side.gitBranches(parent)
            } catch {
                return report(error.message)
            }
            var worktreeName = typed
            while worktreeName.isEmpty || (typed.isEmpty && branches.contains { $0.name == worktreeName }) {
                worktreeName = "wt-" + UUID().uuidString.prefix(4).lowercased()
            }
            var base: String?
            if let existing = branches.first(where: { $0.name == worktreeName }) {
                if existing.checkedOut {
                    endWorktreeCreation(creationId)
                    return await openWorktree(of: parent, branch: worktreeName, opening: opening)
                }
            } else {
                base = chosen ?? branches.first(where: \.isDefault)?.name ?? branches.first(where: \.current)?.name
            }
            updateWorktreeCreation(creationId) { creation in
                creation.name = worktreeName
                creation.branch = worktreeName
                creation.base = base
                creation.status = base != nil && fetchBase
                    ? "Fetching latest \(base!) and creating worktree…"
                    : "Creating worktree…"
            }
            let settings = await branchSettings(parent: parent)
            guard let directory = quickWorktreeDirectory(parent: parent, branch: worktreeName, settings: settings) else { return }
            let intent = WorktreeIntent(
                action: .create(repository: RepositoryId(), directory: ServerPath(directory), branch: worktreeName, base: base),
                options: WorktreeOptions(name: worktreeName, fetchBase: base != nil && fetchBase ? true : nil)
            )
            if let message = await runWorktreeCreation(creationId: creationId, parent: parent, intent: intent,
                                                       opening: opening, setup: settings?.worktreeCommands.open) {
                report(message)
            }
        }
    }

    /// What a typed name becomes as a branch: trimmed, with spaces as `-`.
    /// Slashes stay, so `feat/login` names that branch; its folder is made
    /// safe separately.
    static func quickBranchName(_ typed: String) -> String {
        typed.split(whereSeparator: \.isWhitespace).joined(separator: "-")
    }

    /// Checks out pull request `number` of `parent` into a new worktree and
    /// opens a pane of `opening` in it, as `quickWorktree` does.
    public func pullRequestWorktree(parent: RepositoryId, number: UInt64, opening: PaneKind = .terminal) {
        guard sideClient(for: parent) != nil else { return report("Connect to the server to create a worktree.") }
        let name = "pr-\(number)"
        let creationId = beginWorktreeCreation(WorktreeCreation(
            parent: parent, name: name, branch: name, pullRequest: number,
            opening: opening, status: "Checking out pull request #\(number)…"
        ))
        Task {
            defer { endWorktreeCreation(creationId) }
            let settings = await branchSettings(parent: parent)
            guard let directory = quickWorktreeDirectory(parent: parent, branch: name, settings: settings) else { return }
            let intent = WorktreeIntent(action: .checkoutPullRequest(repository: RepositoryId(), directory: ServerPath(directory), number: number))
            if let message = await runWorktreeCreation(creationId: creationId, parent: parent, intent: intent,
                                                       opening: opening, setup: settings?.worktreeCommands.open) {
                report(message)
            }
        }
    }

    /// Opens the worktree that has `branch` checked out, adding it to the
    /// sidebar when Tab doesn't show it yet.
    private func openWorktree(of parent: RepositoryId, branch: String, opening: PaneKind) async {
        guard let side = sideClient(for: parent) else { return }
        do {
            guard case .worktrees(let worktrees) = try await side.git(GitRequest(repository: parent, action: .worktrees)),
                  let found = worktrees.first(where: { $0.branch == branch }) else {
                return report("Branch “\(branch)” is checked out somewhere Tab can't find.")
            }
            if found.primary { return selectRepository(parent) }
            if let registered = found.registered { return open(worktree: registered, opening: opening) }
            let intent = WorktreeIntent(action: .register(repository: RepositoryId(), directory: found.directory))
            guard case .repository(let added) = try await side.git(GitRequest(repository: parent, action: .worktree(intent))) else { return }
            if let server = state.repositoryServer(parent) { await applyLatestCatalog(server) }
            open(worktree: added.id, opening: opening)
        } catch {
            report(error.message)
        }
    }

    /// Shows a worktree, with an `opening` pane when nothing in it is open.
    private func open(worktree: RepositoryId, opening: PaneKind) {
        guard let repository = state.repository(worktree) else { return }
        if repository.tabs.contains(where: { !$0.panes.isEmpty }) {
            selectRepository(worktree)
        } else if opening == .agent {
            newAgent(in: worktree)
        } else {
            newTerminal(in: worktree, directory: repository.directory)
        }
    }

    /// Where a quick worktree on `branch` goes; nil, after saying why, when
    /// the settings' location is invalid.
    private func quickWorktreeDirectory(parent: RepositoryId, branch: String, settings: BranchSettings?) -> String? {
        do {
            return try worktreeDirectory(parent: parent, location: settings?.worktreeLocation, branch: branch)
        } catch {
            report(error.message)
            return nil
        }
    }

    /// One line, typed into whatever shell the terminal runs, that runs
    /// `commands` in order as the server would: each in the user's shell
    /// with the variables server commands get, stopping at the first
    /// failure. The script travels as base64 for `/bin/sh` to decode, so
    /// neither the login shell's quoting (fish, nu) nor its line editor
    /// (tabs, newlines) touches it, and the commands keep the terminal as
    /// their input.
    static func setupCommand(_ commands: [BranchCommand], worktree: RepositoryDescriptor, repository: String, branch: String) -> String {
        let variables = [
            "TAB_REPOSITORY_PATH=\(repository)", "TAB_BRANCH=\(branch)", "TAB_BRANCH_PATH=\(worktree.directory.rawValue)",
            "TAB_WORKTREE_ID=\(worktree.id.description)", "TAB_WORKTREE_NAME=\(worktree.name)",
        ]
        let script = commands.map { "\"${SHELL:-/bin/sh}\" -c " + Executable.commandLine([$0.command]) }.joined(separator: " && ")
        let decode = #"eval "$(printf %s "$1" | base64 -D)""#
        return Executable.commandLine(["env"] + variables + ["/bin/sh", "-c", decode, "tab-open", Data(script.utf8).base64EncodedString()])
    }

    /// Re-reads `server`'s repositories after a worktree change.
    private func applyLatestCatalog(_ server: ServerId) async {
        guard let main = connections[server]?.main, let catalog = try? await main.catalog() else { return }
        applyCatalog(server, catalog)
    }

    /// The branch settings of `parent`'s repository, from its server; nil,
    /// after saying why, when they can't be read, and empty from a server
    /// too old to read them.
    public func branchSettings(parent: RepositoryId) async -> BranchSettings? {
        switch await loadBranchSettings(parent: parent) {
        case .success(let settings): return settings
        case .failure(let error):
            report(error.message)
            return nil
        }
    }

    public func loadBranchSettings(parent: RepositoryId) async -> Result<BranchSettings, ModelError> {
        guard let side = sideClient(for: parent) else { return .failure(ModelError("The server is not connected.")) }
        do {
            guard case .branchSettings(let settings) = try await side.git(GitRequest(repository: parent, action: .branchSettings))
            else { return .failure(ModelError("The server gave an unexpected reply.")) }
            return .success(settings)
        } catch {
            return .failure(ModelError(error.message))
        }
    }

    /// Removes a worktree and its files after confirmation, warning about
    /// uncommitted changes; the server runs its `close` commands.
    public func confirmRemoveWorktree(_ repository: RepositoryId) {
        guard pendingWorktreeRemovals.insert(repository).inserted else { return }
        Task {
            defer { pendingWorktreeRemovals.remove(repository) }
            if worktreeFolderIsGone(repository) {
                await forgetGoneWorktree(repository)
            } else if case .gone = await removeWorktree(repository, closing: nil) {
                await forgetGoneWorktree(repository)
            }
        }
    }

    /// Closes a worktree's tab by removing the worktree and its files; its
    /// branch stays. Each pane is asked first, as closing it would, and the
    /// user too unless Tab made the worktree and nothing would be lost: no
    /// changes, no ignored files, a branch. When the
    /// worktree can't be removed, its panes still close. Panes in `approved`
    /// already agreed to close. Closing the last pane requires confirmation
    /// even for a clean worktree, and keeps it open if inspection fails. A
    /// worktree whose folder is already gone has nothing left to lose, so
    /// Tab forgets it without asking.
    public func closeWorktree(_ repository: RepositoryId, approved: Set<PaneId> = [], requiresConfirmation: Bool = false) {
        guard let target = state.repository(repository), target.kind == .worktree,
              pendingWorktreeRemovals.insert(repository).inserted else { return }
        let panes = target.tabs.flatMap(\.panes).map(\.id)
        Task {
            defer { pendingWorktreeRemovals.remove(repository) }
            guard await panesWillClose(panes.filter { !approved.contains($0) }) else { return }
            guard sideClient(for: repository) != nil else {
                if requiresConfirmation {
                    report("The worktree cannot be closed while its server is unavailable.")
                } else {
                    await commitClose(panes)
                }
                return
            }
            if worktreeFolderIsGone(repository) {
                await forgetGoneWorktree(repository, approved: panes)
                return
            }
            switch await removeWorktree(repository, closing: panes, requiresConfirmation: requiresConfirmation) {
            case .gone:
                await forgetGoneWorktree(repository, approved: panes)
            case .failed(let message):
                report("The worktree stays on disk: \(message)")
                if !requiresConfirmation {
                    await commitClose(state.repository(repository)?.tabs.flatMap(\.panes).map(\.id) ?? [])
                }
            case .removed, .cancelled:
                break
            }
        }
    }

    /// Closes a worktree's tab for `tab tab close`, whose user may be at
    /// another computer and never see a question here. Anything closing
    /// would lose fails the command, saying what, unless `force` says the
    /// user agreed. The panes close and the worktree goes after the reply,
    /// which the caller couldn't hear once its pane closes. Panes in
    /// `approved` already agreed to close. A caller that can't `mayForce`,
    /// an agent, is sent to the user, whom closing the card in Tab asks.
    func closeWorktreeOnRequest(_ repository: RepositoryId, approved: Set<PaneId>, force: Bool,
                                mayForce: Bool = true) async throws {
        guard let target = state.repository(repository), target.kind == .worktree else {
            throw ModelError("that tab isn't a worktree's")
        }
        guard sideClient(for: repository) != nil else {
            throw ModelError("the worktree's server isn't connected; try again once Tab reconnects to it")
        }
        guard pendingWorktreeRemovals.insert(repository).inserted else { throw ModelError("the worktree is already closing") }
        var closing = false
        defer { if !closing { pendingWorktreeRemovals.remove(repository) } }
        // Nil when the folder is already gone: closing then only forgets the worktree.
        var inspection: RemovalInspection?
        if !worktreeFolderIsGone(repository) {
            do {
                inspection = try await inspectRemoval(repository)
            } catch is WorktreeFolderGone {
                inspection = nil
            }
        }
        if let inspection, !force {
            let losses = Self.losses(inspection)
            if !losses.isEmpty {
                let next = mayForce
                    ? "Ask the user, and with their yes run tab tab close --force"
                    : "Agents can't force this: ask the user to close its card in Tab, which asks them first"
                throw ModelError("closing \(target.name) removes the worktree and deletes its folder, and "
                    + losses.joined(separator: "; ") + ". Its branch stays. " + next)
            }
        }
        let panes = target.tabs.flatMap(\.panes).map(\.id)
        guard await panesWillClose(panes.filter { !approved.contains($0) }) else {
            throw ModelError("the user kept the tab open")
        }
        closing = true
        Task {
            defer { pendingWorktreeRemovals.remove(repository) }
            guard let inspection else {
                await forgetGoneWorktree(repository, approved: panes)
                return
            }
            guard case .failed(let message) = await performRemoval(repository, inspection.removal, closing: panes) else {
                return
            }
            report("The worktree stays on disk: \(message)")
            await commitClose(state.repository(repository)?.tabs.flatMap(\.panes).map(\.id) ?? [])
        }
    }

    /// `gone`: the folder was already deleted, so there is nothing to remove.
    private enum RemovalOutcome { case removed, cancelled, gone, failed(String) }

    /// What removing a worktree would do: Git's view of it.
    struct RemovalInspection {
        var removal: WorktreeRemoval
    }

    /// The server found the worktree's folder deleted, or no longer a worktree.
    private struct WorktreeFolderGone: Error {}

    /// Whether `repository`'s folder is gone as this computer sees it now, for
    /// one deleted since the window last became active. Another computer's
    /// server says so when the worktree is inspected.
    private func worktreeFolderIsGone(_ repository: RepositoryId) -> Bool {
        guard state.repository(repository)?.serverId.isLocal == true else { return false }
        edit { $0.refreshRepositoryStatuses() }
        return state.repository(repository)?.status == .missing
    }

    /// Forgets a worktree whose folder is gone, as `git worktree remove` or
    /// `rm` outside Tab leaves it: its panes close and the server drops it
    /// with its terminals and saved output. No files are touched. Panes not
    /// in `approved` are asked first, as closing them would.
    private func forgetGoneWorktree(_ repository: RepositoryId, approved: [PaneId] = []) async {
        let panes = state.repository(repository)?.tabs.flatMap(\.panes).map(\.id) ?? []
        guard await panesWillClose(panes.filter { !approved.contains($0) }), await commitClose(panes) else { return }
        edit { try $0.pruneWorktree(repository) }
    }

    private func inspectRemoval(_ repository: RepositoryId) async throws -> RemovalInspection {
        guard let side = sideClient(for: repository) else { throw ModelError("The server is not connected.") }
        let reply: GitReply
        do {
            reply = try await side.git(GitRequest(repository: repository, action: .inspectRemoval))
        } catch let error as ClientError where error.serverCode == .badPath {
            throw WorktreeFolderGone()
        } catch {
            throw ModelError(error.message)
        }
        guard case .removal(let removal) = reply else { throw ModelError("The server gave an unexpected reply.") }
        return RemovalInspection(removal: removal)
    }

    /// What removing a worktree loses beyond what a build makes again, or
    /// can't be told, each as a clause; empty when nothing is.
    static func losses(_ inspection: RemovalInspection) -> [String] { inspection.removal.losses }

    /// Removes a worktree after inspecting it. `closing` holds the panes of
    /// a tab being closed, closed just before the files go; nil is Remove
    /// Worktree, which always asks.
    private func removeWorktree(_ repository: RepositoryId, closing: [PaneId]?, requiresConfirmation: Bool = false) async -> RemovalOutcome {
        guard let target = state.repository(repository), target.kind == .worktree else {
            return .failed("The server is not connected.")
        }
        let inspection: RemovalInspection
        do {
            inspection = try await inspectRemoval(repository)
        } catch is WorktreeFolderGone {
            return .gone
        } catch {
            if closing == nil { report(error.message) }
            return .failed(error.message)
        }
        let removal = inspection.removal
        let kept = removal.branch.map { " Its branch “\($0)” is kept." } ?? ""
        var message: String
        if closing != nil {
            message = removal.dirty
                ? "“\(target.name)” has uncommitted changes. Closing it removes the worktree, discards them and deletes its files.\(kept)"
                : "Closing “\(target.name)” removes the worktree and deletes its files.\(kept)"
        } else {
            message = removal.dirty
                ? "Remove worktree “\(target.name)” and permanently discard its uncommitted changes? Its terminals end and its files are deleted."
                : "Remove worktree “\(target.name)” and delete its files? Its terminals end."
        }
        // Closing removes silently only what Tab made and can tell is safe:
        // a worktree on its own branch, with no changes, and nothing Git
        // ignores beyond folders a build makes again.
        let lost = (removal.ignoredPaths ?? []).filter { !Self.isRebuildable($0) }
        if !lost.isEmpty {
            message += "\n\nFiles Git ignores are deleted too: " + lost.prefix(5).joined(separator: ", ")
                + (lost.count > 5 ? " and more." : ".")
        }
        if removal.branch == nil { message += "\n\nIt isn't on a branch, so commits made in it may be lost." }
        let mustAsk = requiresConfirmation || closing == nil || !Self.losses(inspection).isEmpty
            || git[repository]?.summary?.base == nil
        if mustAsk {
            let confirmed = await presenter?.confirm(
                title: closing != nil ? "Close Worktree?" : "Remove Worktree and Files?", message: message,
                confirm: closing != nil ? "Close and Remove" : "Remove", destructive: true
            ) ?? false
            guard confirmed else { return .cancelled }
        }
        return await performRemoval(repository, removal, closing: closing)
    }

    /// Closes `closing`, the worktree's panes, then removes the worktree as
    /// `removal` found it, the server running its `close` commands first.
    private func performRemoval(_ repository: RepositoryId, _ removal: WorktreeRemoval,
                                closing: [PaneId]?) async -> RemovalOutcome {
        guard let target = state.repository(repository), let side = sideClient(for: repository) else {
            return .failed("The server is not connected.")
        }
        worktreeRemovals.insert(repository)
        notify(.state)
        defer {
            worktreeRemovals.remove(repository)
            notify(.state)
        }
        if let closing {
            // Panes opened while the question was up get asked too.
            let current = state.repository(repository)?.tabs.flatMap(\.panes).map(\.id) ?? []
            guard await panesWillClose(current.filter { !closing.contains($0) }), await commitClose(current) else {
                return .cancelled
            }
        }
        let sessions = target.tabs.flatMap(\.panes).compactMap(\.content.session)
        let intent = WorktreeIntent(action: .remove(expected: removal), options: WorktreeOptions(runCommands: true))
        do {
            let reply = try await side.git(GitRequest(repository: repository, action: .worktree(intent)))
            if case .commandsFailed(let message) = reply {
                report("“\(target.name)” was removed, but its close commands failed: \(message)")
            }
            endSessions(sessions, on: target.serverId)
            await applyLatestCatalog(target.serverId)
            return .removed
        } catch {
            if closing == nil { report(error.message) }
            return .failed(error.message)
        }
    }

    static func isRebuildable(_ path: String) -> Bool { WorktreeRemoval.isRebuildable(path) }

    /// Where a worktree of `parent` on `branch` goes for `location`, a
    /// settings path template; nil is the default.
    public func worktreeDirectory(parent: RepositoryId, location: String?, branch: String) throws -> String {
        guard let repository = state.repository(parent) else { throw AppError.unknownRepository(parent) }
        return try TabConfig.worktreeDirectory(
            location: location, repositoryName: repository.name, repositoryDirectory: repository.directory.rawValue, branch: branch,
            home: repository.serverId.isLocal ? nil : state.serverHome(repository.serverId)?.directory.rawValue
        )
    }

    /// `path`, a folder typed for one worktree of `parent`, as an absolute
    /// path on the repository's computer.
    public func worktreeFolder(parent: RepositoryId, path: String) throws -> String {
        guard let repository = state.repository(parent) else { throw AppError.unknownRepository(parent) }
        return TabConfig.resolve(repository.directory.rawValue, path,
                                 home: repository.serverId.isLocal ? nil : state.serverHome(repository.serverId)?.directory.rawValue)
    }

    // MARK: Theme

    /// Uses `name` for the appearance on screen: the system's, or the light
    /// or dark one chosen in Settings.
    public func setTheme(_ name: String) {
        updateAppearance { appearance in
            if theme.interfaceIsDark {
                appearance.darkTheme = name
            } else {
                appearance.lightTheme = name
            }
        }
    }
}
