import Foundation
import XCTest
import TabClient
import TabCore
import TabProtocol
@testable import TabApp
@testable import TabExplorerPlugin
@testable import TabDiffPlugin
@testable import TabGitGraphPlugin
@testable import TabUsagePlugin

/// A project shows one coordinator pane and at most one thread
/// beside it, and its right sidebar offers only its own tabs and AI Usage.
@MainActor
final class ProjectClosedViewTests: XCTestCase {
    private var model: AppModel!
    private var project: RepositoryDescriptor!
    private var repository: RepositoryDescriptor!
    private var presenter: ModelTestPresenter!

    override func setUp() async throws {
        let root = URL(fileURLWithPath: try ModelFixtures.folder("projects")).resolvingSymlinksInPath().path
        project = RepositoryDescriptor(directory: ServerPath(root + "/launch"), name: "Launch", kind: .project)
        repository = RepositoryDescriptor(directory: ServerPath(root + "/repo"), name: "repo")
        for entry in [project, repository] {
            try FileManager.default.createDirectory(atPath: try XCTUnwrap(entry).directory.rawValue,
                                                    withIntermediateDirectories: true)
        }
        let identity = ServerId()
        let home = RepositoryDescriptor.home(directory: ServerPath(NSHomeDirectory()))
        let server = ModelFakeServer(identity: identity, catalog: CatalogPage(
            server: identity, home: home.id, revision: 1, repositories: [home, try XCTUnwrap(project), try XCTUnwrap(repository)]
        ))
        let model = ModelFixtures.model(try ModelFixtures.profile(), server: server)
        let presenter = ModelTestPresenter()
        model.presenter = presenter
        self.presenter = presenter
        model.start()
        let ready = await ModelFixtures.wait { model.state.serverIdentity(.local) != nil }
        XCTAssertTrue(ready)
        self.model = model
    }

    override func tearDown() async throws {
        model?.connection(.local)?.disconnect()
        model = nil
    }

    /// Selects the project and opens its coordinator pane.
    private func openCoordinator() throws -> PaneId {
        model.selectRepository(project.id)
        let coordinator = try XCTUnwrap(model.newAgent(in: project.id))
        XCTAssertEqual(model.coordinatorPane(in: project.id), coordinator)
        XCTAssertTrue(model.isCoordinatorPane(coordinator))
        return coordinator
    }

    private var projectPanes: [PaneId] {
        model.state.repository(project.id)?.tabs.flatMap(\.panes).map(\.id) ?? []
    }

    func testClosedViewRefusesEveryOtherPane() throws {
        let coordinator = try openCoordinator()
        XCTAssertTrue(model.isProject(project.id))
        XCTAssertFalse(model.isProject(repository.id))

        model.newTerminal(in: project.id)
        model.split(.right)
        model.split(.down)
        XCTAssertNil(model.newAgent(in: project.id), "the coordinator is the project's only agent pane")
        XCTAssertNil(model.newPane(.browser, in: project.id))
        XCTAssertNil(model.newPane(.terminal, in: project.id))
        XCTAssertNil(model.openEditor(repository: project.id, path: "notes.md"))
        XCTAssertNil(model.openDiff(repository: project.id, path: "notes.md", staged: false))
        XCTAssertNil(model.openBrowser(url: "about:blank", repository: project.id))
        XCTAssertNil(model.openSimulator(repository: project.id))
        XCTAssertNil(model.show(AppPane(kind: .terminal, session: SessionId(), repository: project.id)))
        XCTAssertEqual(projectPanes, [coordinator])
    }

    func testRepositoryShortcutsFromAProjectRunInHome() throws {
        let coordinator = try openCoordinator()
        let actions = Actions(model: model)
        let home = model.state.home.id
        XCTAssertTrue(actions.perform(.newTab))
        XCTAssertEqual(model.currentRepository.id, home)
        XCTAssertEqual(model.state.repository(home)?.tabs.count, 1)
        model.selectRepository(project.id)
        XCTAssertTrue(actions.perform(.splitRight))
        XCTAssertEqual(model.currentRepository.id, home)
        XCTAssertEqual(projectPanes, [coordinator])
        model.selectRepository(project.id)
        XCTAssertTrue(actions.perform(.closeTab), "Close Tab closes a thread, never the project")
        XCTAssertEqual(model.currentRepository.id, project.id)
        XCTAssertEqual(projectPanes, [coordinator])
    }

    func testCardsCopyTheIDThatNamesThem() throws {
        _ = try openCoordinator()
        let sidebar = SidebarViewController(model: model)
        let project = try XCTUnwrap(sidebar.copyID(.repository(self.project.id)))
        XCTAssertEqual(project.title, "Copy Project ID")
        XCTAssertEqual(project.id, self.project.id.description)
        model.newTerminal(in: model.state.home.id)
        let tab = try XCTUnwrap(model.activeTab)
        let copy = try XCTUnwrap(sidebar.copyID(.tab(tab.id)))
        XCTAssertEqual(copy.title, "Copy Tab ID")
        XCTAssertEqual(copy.id, tab.id.description)
        XCTAssertNil(sidebar.copyID(.repository(repository.id)), "a repository with no tab has no tab to name")
    }

    func testCoordinatorPaneAndTabDoNotClose() async throws {
        let coordinator = try openCoordinator()
        model.closePane(coordinator)
        model.closeTab()
        model.close(.repository(project.id))
        if let tab = model.state.repository(project.id)?.tabs.first { model.close(.tab(tab.id)) }
        // Closing runs in tasks; give them the chance to run.
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(projectPanes, [coordinator])
        XCTAssertEqual(model.activePane, coordinator)
    }

    func testThreadsReplaceEachOtherBesideTheCoordinatorAndCloseBackToIt() async throws {
        let coordinator = try openCoordinator()
        let first = SessionId()
        let second = SessionId()

        let firstPane = try XCTUnwrap(model.openProjectThread(session: first, provider: .claude, in: project.id))
        XCTAssertEqual(projectPanes, [coordinator, firstPane])
        XCTAssertEqual(model.activeProjectThread(in: project.id), first)
        XCTAssertEqual(model.activePane, firstPane)
        XCTAssertFalse(model.isCoordinatorPane(firstPane))
        XCTAssertEqual(model.state.neighbor(of: coordinator, .right), firstPane, "the thread opens right of the coordinator")

        XCTAssertEqual(model.openProjectThread(session: first, provider: .claude, in: project.id), firstPane,
                       "an open thread is focused, not opened again")
        // It shows in the Threads pane; the workspace lays out the coordinator alone.
        let tab = try XCTUnwrap(model.state.repository(project.id)?.tabs.first)
        XCTAssertEqual(model.laidOutLayout(of: tab), .leaf(coordinator))
        XCTAssertEqual(model.activeProjectThreadPane(in: project.id), firstPane)
        XCTAssertTrue(model.threadsPaneVisible)
        XCTAssertNil(model.rightPanel, "opening a thread leaves the right sidebar closed")

        let secondPane = try XCTUnwrap(model.openProjectThread(session: second, provider: .codex, in: project.id))
        XCTAssertEqual(projectPanes, [coordinator, secondPane], "never more than one thread beside the coordinator")
        XCTAssertEqual(model.activeProjectThread(in: project.id), second)

        model.closeProjectThread(in: project.id)
        XCTAssertEqual(projectPanes, [coordinator])
        XCTAssertNil(model.activeProjectThread(in: project.id))
        XCTAssertEqual(model.activePane, coordinator)

        // Closing a thread pane the ordinary way returns to the coordinator too.
        let third = try XCTUnwrap(model.openProjectThread(session: SessionId(), provider: .claude, in: project.id))
        model.closePane(third)
        XCTAssertEqual(projectPanes, [coordinator])
    }

    /// A project's sidebar card lists its working threads under one row that
    /// stands for the project, not a pane; clicking them once reported
    /// "pane <project> does not exist".
    func testClickingAProjectCardsThreadRowSelectsTheProject() throws {
        let coordinator = try openCoordinator()
        model.projectThreads[project.id] = [ProjectThread(id: SessionId(), title: "Research", provider: .claude, status: .working)]
        let card = ActivityCardData.project(repository: try XCTUnwrap(model.state.repository(project.id)), showsHost: false, model: model)
        let row = try XCTUnwrap(card.panes.first)
        XCTAssertNil(model.state.pane(row.id), "the card's row is the project, not a pane")
        XCTAssertFalse(row.subtasks.isEmpty, "the working thread is listed under the row")

        model.selectRepository(repository.id)
        model.selectCardPane(row.id, of: .repository(project.id))
        XCTAssertEqual(presenter.messages, [])
        XCTAssertEqual(model.currentRepository.id, project.id)
        XCTAssertEqual(model.activePane, coordinator)
    }

    func testProjectOffersOnlyItsOwnTabsAndAIUsage() throws {
        model.plugins.activate(plugin: ExplorerPlugin())
        model.plugins.activate(plugin: DiffPlugin())
        model.plugins.activate(plugin: GitGraphPlugin())
        model.selectRepository(project.id)
        let ids = model.rightSidebarPanels.map(\.id)
        XCTAssertEqual(ids, [ProjectRightPanelId.settings], "threads have their own pane")
        for excluded in ["files", "sourceControl", "gitGraph"] { XCTAssertFalse(ids.contains(excluded)) }

        model.plugins.activate(plugin: UsagePlugin())
        let withUsage = model.rightSidebarPanels.map(\.id)
        XCTAssertTrue(withUsage.contains("usage"))
        XCTAssertEqual(Set(withUsage), [ProjectRightPanelId.settings, "usage"])
        XCTAssertEqual(model.rightSidebarPanels.map(\.order), model.rightSidebarPanels.map(\.order).sorted())

        model.selectRightPanel("files")
        XCTAssertNotEqual(model.rightPanel, "files", "Files isn't a project's tab")
        model.selectRightPanel("usage")
        XCTAssertEqual(model.rightPanel, "usage")
    }

    func testRightSidebarSwitchesBetweenRegularAndProjectTabs() throws {
        model.plugins.activate(plugin: ExplorerPlugin())
        model.plugins.activate(plugin: DiffPlugin())
        model.selectRepository(repository.id)
        model.selectRightPanel("files")
        XCTAssertEqual(model.rightPanel, "files")

        model.selectRepository(project.id)
        XCTAssertNil(model.rightPanel, "a project's sidebar opens apart from other repositories'")
        model.selectRightPanel(ProjectRightPanelId.settings)
        XCTAssertEqual(model.rightPanel, ProjectRightPanelId.settings)
        XCTAssertEqual(model.appearance.lastSidePanel, .files, "the repository tab stays remembered")

        model.selectRepository(repository.id)
        XCTAssertEqual(model.rightPanel, "files")
        XCTAssertFalse(model.rightSidebarPanels.contains { ProjectRightPanelId.all.contains($0.id) })

        model.selectRepository(project.id)
        XCTAssertEqual(model.rightPanel, ProjectRightPanelId.settings, "the project's tab is remembered too")

        model.toggleRightSidebar()
        XCTAssertNil(model.rightPanel)
        XCTAssertEqual(model.appearance.sidePanel, .files, "closing it in a project leaves it open elsewhere")
        model.toggleRightSidebar()
        XCTAssertEqual(model.rightPanel, ProjectRightPanelId.settings)
    }

    /// ⌘E toggles Files, which a project doesn't have; it once went Home to
    /// show them, so the project seemed to close.
    func testFilesAndSourceControlKeysStayInTheProject() throws {
        let coordinator = try openCoordinator()
        let actions = Actions(model: model)
        for id in [ShortcutId.toggleFiles, .toggleSourceControl] {
            XCTAssertTrue(actions.perform(id))
            XCTAssertEqual(model.currentRepository.id, project.id)
            XCTAssertEqual(model.rightPanel, ProjectRightPanelId.settings)
            XCTAssertTrue(model.threadsPaneVisible)
            XCTAssertTrue(actions.perform(id))
            XCTAssertEqual(model.currentRepository.id, project.id)
            XCTAssertNil(model.rightPanel)
            XCTAssertTrue(model.threadsPaneVisible, "threads stay open whatever the sidebar does")
        }
        XCTAssertEqual(projectPanes, [coordinator])
    }

    func testThreadsPaneShowsOnlyInProjectsAndReturnsForAThread() throws {
        let coordinator = try openCoordinator()
        XCTAssertTrue(model.threadsPaneVisible)
        let thread = SessionId()
        let pane = try XCTUnwrap(model.openProjectThread(session: thread, provider: .claude, in: project.id))
        model.toggleZoom(coordinator)
        XCTAssertFalse(model.threadsPaneVisible, "a zoomed coordinator fills the window")
        XCTAssertEqual(model.openProjectThread(session: thread, provider: .claude, in: project.id), pane)
        XCTAssertTrue(model.threadsPaneVisible, "opening a thread ends the zoom that hid it")
        model.selectRepository(repository.id)
        XCTAssertFalse(model.threadsPaneVisible)
    }

    /// Opening a pane targeting a repository or worktree from a project coordinator must open
    /// inside that target's tab instead of anchoring onto the project's coordinator pane.
    func testPaneOpenedForAnotherRepositoryFromAProjectNeverSplitsTheProject() throws {
        let coordinator = try openCoordinator()
        let coordinatorSession = try XCTUnwrap(model.state.pane(coordinator)?.content.agentSession)

        let simulatorPane = try XCTUnwrap(model.add(AppNewPane(
            content: .simulator(SimulatorPane(udid: "SIM-1", name: "iPhone 18 Pro")),
            repository: repository.id, beside: coordinatorSession, placement: .pane, edge: .right)))
        XCTAssertEqual(projectPanes, [coordinator], "the project tab stays untouched")
        XCTAssertEqual(model.state.paneRepository(simulatorPane), repository.id,
                       "the simulator opens inside the target repository's tab")
    }

    /// Leaving a project for an ordinary repository can clear the threads panel's
    /// target before the workspace hides it; returning to the same project must
    /// show its threads again instead of "No project open".
    func testReturningToTheSameProjectFromARepositoryShowsItsThreads() async throws {
        _ = NSApplication.shared
        let workspace = WorkspaceView(model: model, sidebar: SidebarViewController(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = workspace
        defer { window.orderOut(nil) }
        let thread = ProjectThread(id: SessionId(), title: "Check logs", provider: .claude, status: .working)
        model.projectThreads[project.id] = [thread]

        func flush() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            workspace.layoutSubtreeIfNeeded()
        }

        model.selectRepository(project.id)
        await flush()
        let panel = try XCTUnwrap(model.rightPanelContent(ProjectRightPanelId.threads) as? ProjectThreadsPanelContent)
        XCTAssertEqual(panel.target?.id, project.id)
        XCTAssertEqual(panel.threads, [thread])
        XCTAssertEqual(panel.messageText, "")

        // Simulate the threads panel observing the repository change before WorkspaceView hides it.
        panel.currentRepositoryDidChange(model.state.repository(repository.id))
        XCTAssertNil(panel.target)
        model.selectRepository(repository.id)
        await flush()

        model.selectRepository(project.id)
        await flush()
        XCTAssertEqual(panel.target?.id, project.id)
        XCTAssertEqual(panel.threads, [thread])
        XCTAssertEqual(panel.messageText, "")
        XCTAssertEqual(panel.rows.count, 1)
    }
}
