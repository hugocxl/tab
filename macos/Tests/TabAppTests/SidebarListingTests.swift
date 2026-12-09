import XCTest
import TabClient
import TabCore
import TabProtocol
@testable import TabApp

@MainActor
final class SidebarListingTests: XCTestCase {
    private var dirs: TabDirs!
    private var model: AppModel!
    private var server: ModelFakeServer!

    override func setUp() async throws {
        dirs = try ModelFixtures.profile()
        let identity = ServerId()
        let home = RepositoryDescriptor.home(directory: ServerPath(NSHomeDirectory()))
        server = ModelFakeServer(identity: identity, catalog: CatalogPage(server: identity, home: home.id, revision: 1, repositories: [home]))
        model = ModelFixtures.model(dirs, server: server)
        model.start()
        _ = await ModelFixtures.wait { self.model.state.serverIdentity(.local) != nil }
    }

    override func tearDown() async throws {
        model.connection(.local)?.disconnect()
    }

    /// Adds `parent` with a worktree child `child` the server knows about.
    private func repository(_ parent: String, worktree child: String) async throws -> (RepositoryId, RepositoryId) {
        let parentId = try XCTUnwrap(model.addRepository(try ModelFixtures.folder(parent)))
        _ = await ModelFixtures.wait { self.model.state.repositoryIntents(.local).isEmpty }
        let folder = try ModelFixtures.folder(child)
        try Data("gitdir: /tmp/x".utf8).write(to: URL(fileURLWithPath: folder + "/.git"))
        let worktree = RepositoryDescriptor(directory: ServerPath(folder), name: child, kind: .worktree, parentId: parentId)
        var page = server.catalogPage
        page.repositories.append(worktree)
        page.revision += 1
        server.catalogPage = page
        model.applyCatalog(.local, page)
        return (parentId, worktree.id)
    }

    func testNewWorktreeAsksForAFreshRepositoryNotItsParent() async throws {
        let parent = try XCTUnwrap(model.addRepository(try ModelFixtures.folder("app")))
        _ = await ModelFixtures.wait { self.model.state.repositoryIntents(.local).isEmpty }
        _ = await model.createWorktree(parent: parent, name: "feature", branch: "feature", base: "main",
                                       directory: "/tmp/worktrees/feature")
        let request = try XCTUnwrap(server.gitRequests.last)
        guard case .worktree(let intent) = request.action,
              case .create(let repository, _, _, _) = intent.action else { return XCTFail("Expected a worktree creation") }
        XCTAssertEqual(request.repository, parent)
        XCTAssertNotEqual(repository, parent)
        XCTAssertEqual(intent.options?.runCommands, true, "the server runs the open commands of a dialog's worktree")
    }

    /// A quick worktree goes where the settings say, and leaves their open
    /// commands to its first terminal instead of the server.
    func testQuickWorktreeGoesWhereTheSettingsSayAndRunsTheirCommandsInItsTerminal() async throws {
        let folder = try ModelFixtures.folder("app")
        let parent = try XCTUnwrap(model.addRepository(folder))
        _ = await ModelFixtures.wait { self.model.state.repositoryIntents(.local).isEmpty }
        server.gitReply = { request in
            switch request.action {
            case .branchSettings:
                return .branchSettings(BranchSettings(
                    worktreeLocation: "../{base-dir}.{branch}",
                    worktreeCommands: BranchCommands(open: [BranchCommand(command: "npm ci", repository: true)])))
            case .branches:
                return .branches([GitBranch(name: "main", current: true, checkedOut: true, isDefault: true)])
            default:
                return .summary(nil)
            }
        }
        model.quickWorktree(parent: parent, name: "login", opening: .terminal)
        func creation() -> WorktreeIntent? {
            for request in self.server.gitRequests {
                if case .worktree(let intent) = request.action { return intent }
            }
            return nil
        }
        _ = await ModelFixtures.wait { creation() != nil }
        let intent = try XCTUnwrap(creation())
        guard case .create(_, let directory, let branch, let base) = intent.action else { return XCTFail("creation") }
        XCTAssertEqual(directory.rawValue, (folder as NSString).deletingLastPathComponent + "/" + (folder as NSString).lastPathComponent + ".login")
        XCTAssertEqual(branch, "login")
        XCTAssertEqual(base, "main")
        XCTAssertNil(intent.options?.runCommands)
        XCTAssertNil(intent.options?.hooks)
    }

    func testQuickWorktreeNavigatesImmediatelyAndClearsSelectionWhenSwitchingAway() async throws {
        let parent = try XCTUnwrap(model.addRepository(try ModelFixtures.folder("app")))
        _ = await ModelFixtures.wait { self.model.state.repositoryIntents(.local).isEmpty }
        model.newTerminal(in: parent)
        XCTAssertEqual(model.currentRepository.id, parent)

        model.quickWorktree(parent: parent, name: "feature-login", base: "main", opening: .terminal)

        // Immediately selected before any server round-trip finishes.
        let creation = try XCTUnwrap(model.activeWorktreeCreation)
        XCTAssertEqual(creation.parent, parent)
        XCTAssertEqual(creation.name, "feature-login")
        XCTAssertEqual(creation.base, "main")
        XCTAssertTrue(model.visiblePanes.isEmpty, "hidden tab panes detach while the loading view shows")

        // Sidebar snapshot marks the creating card selected and unselects regular cards.
        let snapshot = SidebarSnapshot(model: model)
        let group = try XCTUnwrap(snapshot.hosts.first?.groups.first(where: { $0.repository == parent }))
        XCTAssertEqual(group.creating.count, 1)
        XCTAssertEqual(group.creating.first?.selected, true)
        XCTAssertTrue(group.cards.allSatisfy { !$0.data.selected })

        // Switching back to the parent clears the pending selection even though currentRepository didn't change.
        model.selectRepository(parent)
        XCTAssertNil(model.activeWorktreeCreation)
        XCTAssertFalse(model.visiblePanes.isEmpty)

        // Clicking the creating card selects it again.
        model.selectWorktreeCreation(creation.id)
        XCTAssertEqual(model.activeWorktreeCreation?.id, creation.id)

        // Once the server finishes (or fails), the pending creation is removed cleanly.
        _ = await ModelFixtures.wait { self.model.worktreeCreations.isEmpty }
        XCTAssertNil(model.activeWorktreeCreation)
    }

    /// The Open Tabs layout drops repositories with nothing open and orders the
    /// rest by when their tab opened; Cmd-1–9 must select what it shows.
    func testOpenTabsListsOpenTabsOldestFirstAndTheNumberKeysFollow() async throws {
        let (app, feature) = try await repository("app", worktree: "feature")
        _ = try XCTUnwrap(model.addRepository(try ModelFixtures.folder("lib")))
        model.newTerminal(in: feature)
        model.newHomeTerminal()
        model.newTerminal(in: app)
        model.updateAppearance { $0.sidebarLayout = .tabs }
        let home = try XCTUnwrap(model.state.home.tabs.first?.id)

        XCTAssertEqual(model.sidebarListing.targets, [.repository(feature), .tab(home), .repository(app)])
        model.selectCard(0)
        XCTAssertEqual(model.currentRepository.id, feature)
        model.selectCard(2)
        XCTAssertEqual(model.currentRepository.id, app)

        model.updateAppearance { $0.sidebarLayout = .repositories }
        XCTAssertEqual(model.sidebarListing.targets.first, .tab(home))
    }

    /// Grouping by repository shows the same open tabs as Open Tabs, under
    /// their repositories: no empty checkout or worktree, and no repository
    /// without a tab. Cmd-1–9 must select what it shows.
    func testRepositoriesLayoutShowsOnlyOpenTabsUnderTheirRepositories() async throws {
        let (app, feature) = try await repository("app", worktree: "feature")
        let lib = try XCTUnwrap(model.addRepository(try ModelFixtures.folder("lib")))
        model.newTerminal(in: feature)
        model.newHomeTerminal()
        model.newTerminal(in: app)
        let home = try XCTUnwrap(model.state.home.tabs.first?.id)

        let listing = model.sidebarListing
        XCTAssertEqual(listing.repositories, [app, lib], "project shortcuts still know every project")
        XCTAssertEqual(listing.targets, [.tab(home), .repository(feature), .repository(app)])
        model.selectCard(1)
        XCTAssertEqual(model.currentRepository.id, feature)

        let snapshot = SidebarSnapshot(model: model)
        XCTAssertEqual(snapshot.hosts.first?.groups.map(\.repository), [app])
        XCTAssertEqual(snapshot.hosts.first?.groups.first?.cards.map(\.target), [.repository(feature), .repository(app)])

        model.newTerminal(in: lib)
        XCTAssertEqual(SidebarSnapshot(model: model).hosts.first?.groups.map(\.repository), [app, lib])
    }

    func testRepositoriesListInOrderWithTheirWorktreesAndHomeTerminalsFirst() async throws {
        let (app, feature) = try await repository("app", worktree: "feature")
        let lib = try XCTUnwrap(model.addRepository(try ModelFixtures.folder("lib")))
        model.newHomeTerminal()
        let listing = model.sidebarListing
        XCTAssertEqual(listing.terminals.count, 1)
        XCTAssertEqual(listing.repositories, [app, lib])
        XCTAssertEqual(listing.groups[0].cards.map(\.repository), [app, feature], "worktrees are always expanded")
        XCTAssertEqual(listing.targets.first, .tab(listing.terminals[0].tab), "Home terminals come first")
        model.moveRepository(lib, before: app)
        XCTAssertEqual(model.sidebarListing.repositories, [lib, app], "manual order follows dragging")
    }

    /// The name filter keeps a worktree's parent header and only matching
    /// rows; Escape (an empty filter) shows everything again.
    func testNameFilterKeepsParentsOfMatchingWorktrees() async throws {
        let (app, feature) = try await repository("app", worktree: "login-fix")
        _ = model.addRepository(try ModelFixtures.folder("docs"))
        model.nameFilter = "login"
        var listing = model.sidebarListing
        XCTAssertEqual(listing.repositories, [app])
        XCTAssertEqual(listing.groups[0].cards.map(\.repository), [feature])
        model.nameFilter = "APP"
        listing = model.sidebarListing
        XCTAssertEqual(listing.groups[0].cards.map(\.repository), [app, feature], "a matching parent shows all its rows")
        model.nameFilter = ""
        XCTAssertEqual(model.sidebarListing.repositories.count, 2)
    }

    func testWorkspaceFilterListsWorktrees() async throws {
        let (app, _) = try await repository("app", worktree: "feature")
        let lib = try XCTUnwrap(model.addRepository(try ModelFixtures.folder("lib")))
        let workspace = try XCTUnwrap(model.createWorkspace("Work", adding: lib))
        model.selectWorkspace(workspace)
        XCTAssertEqual(model.sidebarListing.repositories, [lib])
        model.selectWorkspace(nil)
        XCTAssertEqual(model.sidebarListing.groups.first { $0.repository == app }?.cards.count, 2)
    }

    func testCyclingFromHomeStartsAtTheFirstRepositoryInEitherDirection() async throws {
        let first = try XCTUnwrap(model.addRepository(try ModelFixtures.folder("first")))
        _ = model.addRepository(try ModelFixtures.folder("second"))
        let last = try XCTUnwrap(model.addRepository(try ModelFixtures.folder("last")))
        model.newTerminal(in: first)
        model.newTerminal(in: last)
        model.selectRepository(model.state.home.id)
        model.cycleRepository(forward: false)
        XCTAssertEqual(model.currentRepository.id, first)
        model.cycleRepository(forward: false)
        XCTAssertEqual(model.currentRepository.id, last, "previous wraps after reaching a listed project")
        model.selectRepository(model.state.home.id)
        model.cycleRepository(forward: true)
        XCTAssertEqual(model.currentRepository.id, first)
        model.selectRepository(model.state.home.id)
        model.cycleCard(forward: false)
        XCTAssertEqual(model.currentRepository.id, last, "previous card starts at the end when Home has no terminal")
    }

    func testCardHeadlinesReadTerminalTitles() {
        XCTAssertEqual(ActivityCardData.idleDirectory("hugo@mac:~/repos/workspace"), "workspace")
        XCTAssertEqual(ActivityCardData.idleDirectory("(mini) ~/repos/vitruve"), "vitruve")
        XCTAssertNil(ActivityCardData.idleDirectory("cargo test"))
        XCTAssertEqual(ActivityCardData.withoutHost("(mini) cargo test"), "cargo test")
        XCTAssertEqual(ActivityCardData.taskTitle("✳ Fix the merge errors", provider: .claude), "Fix the merge errors")
        XCTAssertNil(ActivityCardData.taskTitle("⠂ Claude Code", provider: .claude))
        XCTAssertEqual(ActivityCardData.command("htop — ~/repos"), "htop")
        XCTAssertEqual(ActivityCardData.command("npm run dev — build"), "npm run dev — build", "only a folder suffix goes")
    }

    func testTerminalRowAndLeadIconFollowProcessWithAnUnchangedTitle() async throws {
        model.newHomeTerminal()
        let pane = try XCTUnwrap(model.activePane)
        let bound = await ModelFixtures.wait { self.model.state.pane(pane)?.content.session != nil }
        XCTAssertTrue(bound)
        let controller = try XCTUnwrap(model.controller(for: pane) as? TerminalPane)
        let session = try XCTUnwrap(controller.session)
        var settings = model.terminalSettings
        settings.preferGeneratedTitles = false
        controller.apply(settings: settings)
        session.handle(.metadata(.title("Pinned title")))

        // Drain the title notification before testing process-only changes.
        let initial = expectation(description: "initial title notification")
        var subscription = model.changes.sink { _ in initial.fulfill() }
        model.notify(.state)
        await fulfillment(of: [initial], timeout: 2)
        subscription.cancel()

        func card() throws -> ActivityCardData {
            try XCTUnwrap(SidebarSnapshot(model: model).hosts.first?.terminals.first?.data)
        }
        var previous = try card()
        XCTAssertEqual(previous.panes.first?.icon, .command(.bash))
        for (name, isShell, expected) in [("node", false, AppIcon.node), ("python3.12", false, .python),
                                          ("custom-program", false, .terminal), ("zsh", true, .bash)] {
            let refreshed = expectation(description: "sidebar notification for \(name)")
            subscription = model.changes.sink { changes in
                if changes.contains(.state) { refreshed.fulfill() }
            }
            session.handle(.metadata(.foregroundProcess(ForegroundProcess(name: name, isShell: isShell))))
            await fulfillment(of: [refreshed], timeout: 2)
            subscription.cancel()
            let current = try card()
            XCTAssertEqual(model.state.pane(pane)?.title, "Pinned title")
            XCTAssertEqual(current.panes.first?.icon, .command(expected))
            XCTAssertEqual(current.lead?.icon, .command(expected))
            XCTAssertNotEqual(current, previous, "the sidebar's equality check must see process-only changes")
            previous = current
        }

        let connection = try XCTUnwrap(model.connection(.local))
        connection.activity.agents = [AgentActivity(session: session.session, repository: model.state.home.id,
                                                   provider: .claude, state: .idle)]
        session.handle(.metadata(.foregroundProcess(ForegroundProcess(name: "node", isShell: false))))
        let agent = try card()
        XCTAssertEqual(agent.panes.first?.icon, .agent(.claude))
        XCTAssertEqual(agent.lead?.icon, .agent(.claude))
    }

    func testTerminalRunningACommandShowsAsRunningWithItsStart() async throws {
        model.newHomeTerminal()
        let pane = try XCTUnwrap(model.activePane)
        let bound = await ModelFixtures.wait { self.model.state.pane(pane)?.content.session != nil }
        XCTAssertTrue(bound)
        let session = try XCTUnwrap(model.state.pane(pane)?.content.session)
        let connection = try XCTUnwrap(model.connection(.local))
        func row(_ name: String, isShell: Bool = false) throws -> ActivityCardData.PaneRow {
            connection.metadata[session] = SessionMetadata(title: "", directory: ServerPath("/tmp"),
                                                           process: ForegroundProcess(name: name, isShell: isShell),
                                                           processSince: 1_700_000_000_000)
            return try XCTUnwrap(SidebarSnapshot(model: model).hosts.first?.terminals.first?.data.panes.first)
        }

        let script = try row("bash")
        XCTAssertEqual(script.status, .running)
        XCTAssertEqual(script.workingSince, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(try row("zsh", isShell: true).status, .idle)
        XCTAssertEqual(try row("nvim").status, .idle, "an editor waits for typing")

        connection.activity.agents = [AgentActivity(session: session, repository: model.state.home.id, provider: .claude, state: .idle)]
        XCTAssertEqual(try row("node").status, .idle, "an idle agent isn't a running command")
    }

    func testChatOpenersBecomeTitles() {
        XCTAssertEqual(ActivityCardData.chatTopic("can you write a lorem ipsum? thanks"), "Write a lorem ipsum")
        XCTAssertEqual(ActivityCardData.chatTopic("Hey, please fix README.md formatting"), "Fix README.md formatting")
        XCTAssertNil(ActivityCardData.chatTopic("hi"))
    }

    func testSubtasksListAFewThenCountTheRest() {
        func pane(_ count: Int) -> ActivityCardData.PaneRow {
            var row = ActivityCardData.PaneRow(id: PaneId(), icon: .agent(.claude), title: "Agent", detail: nil,
                                               status: .working, workingSince: nil, active: true, topic: nil)
            row.subtasks = (0..<count).map { .init(id: "\($0)", icon: .agent(.claude), title: "Task \($0)", shell: false, since: nil) }
            return row
        }
        XCTAssertEqual(SubtaskRowView.rows(for: pane(4)).count, 4, "a count row only when it saves a line")
        let rows = SubtaskRowView.rows(for: pane(6))
        XCTAssertEqual(rows.count, SubtaskRowView.maxShown + 1)
        XCTAssertEqual(rows.last?.toolTip, "3 more running")
        XCTAssertNil(rows.last?.since)
    }

    func testCardTitleFollowsTheLeadAgentWhicheverPaneIsFocused() {
        func row(_ topic: ActivityCardData.PaneRow.Topic?, _ status: ActivityCardData.PaneRow.Status = .idle,
                 active: Bool = false) -> ActivityCardData.PaneRow {
            ActivityCardData.PaneRow(id: PaneId(), icon: .kind(.terminal), title: topic?.text ?? "", detail: nil,
                                     status: status, workingSince: nil, active: active, topic: topic)
        }
        let rows = [row(.folder("repos"), active: true), row(.task("Fix the login bug")), row(.task("Ship it"), .blocked)]
        XCTAssertEqual(ActivityCardData.title(rows: rows, customTitle: nil, branch: nil), "Ship it", "the agent waiting for you leads")
        XCTAssertEqual(ActivityCardData.title(rows: rows, customTitle: "Release", branch: nil), "Release")
        XCTAssertEqual(ActivityCardData.title(rows: [row(.folder("repos")), row(.command("htop"))], customTitle: nil, branch: "feature/x"),
                       "feature/x")
        XCTAssertEqual(ActivityCardData.title(rows: [row(.folder("repos")), row(.command("htop"))], customTitle: nil, branch: nil), "htop")
    }

    func testHostGroupsKeepTerminalsRepositoriesAndShortcutsTogether() async throws {
        let local = try XCTUnwrap(model.addRepository(try ModelFixtures.folder("local")))
        model.newTerminal(in: local)
        model.newHomeTerminal()
        XCTAssertFalse(SidebarSnapshot(model: model).showsHostHeaders)

        let first = ServerEntry(name: "Build Mac", ssh: "build")
        let second = ServerEntry(name: "Dev Mac", ssh: "dev")
        var settings = model.settings
        settings.servers = [first, second]
        model.apply(settings: settings)
        var remoteRepositories: [RepositoryId] = []
        var remoteTabs: [TabId] = []
        // Catalogs arrive out of order; headings still follow the server list.
        for entry in [second, first] {
            let identity = ServerId()
            let home = RepositoryDescriptor.home(directory: "/remote/home")
            let repository = RepositoryDescriptor(directory: "/remote/repo", name: "repo")
            model.applyCatalog(entry.id, CatalogPage(server: identity, home: home.id, revision: 1, repositories: [home, repository]))
            model.edit { state in remoteTabs.append(try state.openTerminalTab(home.id)) }
            remoteRepositories.append(repository.id)
        }

        let listing = model.sidebarListing
        XCTAssertEqual(listing.hosts.map(\.server), [.local, first.id, second.id])
        XCTAssertEqual(listing.hosts[0].groups.map(\.repository), [local])
        XCTAssertEqual(listing.hosts[1].groups.last?.repository, remoteRepositories[1])
        XCTAssertEqual(listing.hosts[2].groups.last?.repository, remoteRepositories[0])
        XCTAssertEqual(listing.targets, listing.hosts.flatMap(\.targets))
        XCTAssertLessThan(try XCTUnwrap(listing.targets.firstIndex(of: .repository(local))),
                          try XCTUnwrap(listing.targets.firstIndex(of: .tab(remoteTabs[1]))))

        let snapshot = SidebarSnapshot(model: model)
        XCTAssertTrue(snapshot.showsHostHeaders)
        XCTAssertEqual(snapshot.hosts.map(\.title), ["This Mac", "Build Mac", "Dev Mac"])
        model.nameFilter = "local"
        XCTAssertEqual(model.sidebarListing.hosts.map(\.server), [.local], "empty host groups are omitted")
        model.nameFilter = "dev"
        let named = model.sidebarListing.hosts
        XCTAssertEqual(named.map(\.server), [second.id], "a filter naming a host keeps all of its rows")
        XCTAssertEqual(named.first?.groups.last?.repository, remoteRepositories[0])
        XCTAssertEqual(named.first?.terminals.map(\.tab), [remoteTabs[0]])
    }

    /// Open Tabs hides a computer whose repositories have no tab open, and its
    /// heading with it, so one computer's tabs show without headings.
    func testOpenTabsHeadingsCountOnlyComputersWithOpenTabs() async throws {
        let local = try XCTUnwrap(model.addRepository(try ModelFixtures.folder("local")))
        let remote = ServerEntry(name: "Mac Mini", ssh: "mini")
        var settings = model.settings
        settings.servers = [remote]
        model.apply(settings: settings)
        let home = RepositoryDescriptor.home(directory: "/remote/home")
        let repository = RepositoryDescriptor(directory: "/remote/repo", name: "repo")
        model.applyCatalog(remote.id, CatalogPage(server: ServerId(), home: home.id, revision: 1, repositories: [home, repository]))
        model.newTerminal(in: repository.id)
        model.updateAppearance { $0.sidebarLayout = .tabs }

        let single = SidebarSnapshot(model: model)
        XCTAssertEqual(single.hosts.map(\.server), [remote.id])
        XCTAssertFalse(single.showsHostHeaders)

        model.newTerminal(in: local)
        let both = SidebarSnapshot(model: model)
        XCTAssertEqual(both.hosts.map(\.server), [.local, remote.id])
        XCTAssertTrue(both.showsHostHeaders)
    }
}
