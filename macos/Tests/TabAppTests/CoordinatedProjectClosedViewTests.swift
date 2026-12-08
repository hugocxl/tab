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

/// A coordinated project shows one coordinator pane and at most one thread
/// beside it, and its right sidebar offers only its own tabs and AI Usage.
@MainActor
final class CoordinatedProjectClosedViewTests: XCTestCase {
    private var model: AppModel!
    private var coordinated: ProjectDescriptor!
    private var regular: ProjectDescriptor!

    override func setUp() async throws {
        let root = URL(fileURLWithPath: try ModelFixtures.folder("coordinated")).resolvingSymlinksInPath().path
        coordinated = ProjectDescriptor(directory: ServerPath(root + "/launch"), name: "Launch", kind: .coordinated)
        regular = ProjectDescriptor(directory: ServerPath(root + "/repo"), name: "repo")
        for project in [coordinated, regular] {
            try FileManager.default.createDirectory(atPath: try XCTUnwrap(project).directory.rawValue,
                                                    withIntermediateDirectories: true)
        }
        let identity = ServerId()
        let home = ProjectDescriptor.home(directory: ServerPath(NSHomeDirectory()))
        let server = ModelFakeServer(identity: identity, catalog: CatalogPage(
            server: identity, home: home.id, revision: 1, projects: [home, try XCTUnwrap(coordinated), try XCTUnwrap(regular)]
        ))
        let model = ModelFixtures.model(try ModelFixtures.profile(), server: server)
        model.start()
        let ready = await ModelFixtures.wait { model.state.serverIdentity(.local) != nil }
        XCTAssertTrue(ready)
        self.model = model
    }

    override func tearDown() async throws {
        model?.connection(.local)?.disconnect()
        model = nil
    }

    /// Selects the coordinated project and opens its coordinator pane.
    private func openCoordinator() throws -> PaneId {
        model.selectProject(coordinated.id)
        let coordinator = try XCTUnwrap(model.newAgent(in: coordinated.id))
        XCTAssertEqual(model.coordinatorPane(in: coordinated.id), coordinator)
        XCTAssertTrue(model.isCoordinatorPane(coordinator))
        return coordinator
    }

    private var projectPanes: [PaneId] {
        model.state.project(coordinated.id)?.tabs.flatMap(\.panes).map(\.id) ?? []
    }

    func testClosedViewRefusesEveryOtherPane() throws {
        let coordinator = try openCoordinator()
        XCTAssertTrue(model.isCoordinatedProject(coordinated.id))
        XCTAssertFalse(model.isCoordinatedProject(regular.id))

        model.newTerminal(in: coordinated.id)
        model.split(.right)
        model.split(.down)
        XCTAssertNil(model.newAgent(in: coordinated.id), "the coordinator is the project's only agent pane")
        XCTAssertNil(model.newPane(.browser, in: coordinated.id))
        XCTAssertNil(model.newPane(.terminal, in: coordinated.id))
        XCTAssertNil(model.openEditor(project: coordinated.id, path: "notes.md"))
        XCTAssertNil(model.openDiff(project: coordinated.id, path: "notes.md", staged: false))
        XCTAssertNil(model.openBrowser(url: "about:blank", project: coordinated.id))
        XCTAssertNil(model.openSimulator(project: coordinated.id))
        XCTAssertNil(model.show(AppPane(kind: .terminal, session: SessionId(), project: coordinated.id)))
        XCTAssertEqual(projectPanes, [coordinator])
    }

    func testCoordinatorPaneAndTabDoNotClose() async throws {
        let coordinator = try openCoordinator()
        model.closePane(coordinator)
        model.closeTab()
        model.close(.project(coordinated.id))
        if let tab = model.state.project(coordinated.id)?.tabs.first { model.close(.tab(tab.id)) }
        // Closing runs in tasks; give them the chance to run.
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(projectPanes, [coordinator])
        XCTAssertEqual(model.activePane, coordinator)
    }

    func testThreadsReplaceEachOtherBesideTheCoordinatorAndCloseBackToIt() async throws {
        let coordinator = try openCoordinator()
        let first = SessionId()
        let second = SessionId()

        let firstPane = try XCTUnwrap(model.openProjectThread(session: first, provider: .claude, in: coordinated.id))
        XCTAssertEqual(projectPanes, [coordinator, firstPane])
        XCTAssertEqual(model.activeProjectThread(in: coordinated.id), first)
        XCTAssertEqual(model.activePane, firstPane)
        XCTAssertFalse(model.isCoordinatorPane(firstPane))
        XCTAssertEqual(model.state.neighbor(of: coordinator, .right), firstPane, "the thread opens right of the coordinator")

        XCTAssertEqual(model.openProjectThread(session: first, provider: .claude, in: coordinated.id), firstPane,
                       "an open thread is focused, not opened again")

        let secondPane = try XCTUnwrap(model.openProjectThread(session: second, provider: .codex, in: coordinated.id))
        XCTAssertEqual(projectPanes, [coordinator, secondPane], "never more than one thread beside the coordinator")
        XCTAssertEqual(model.activeProjectThread(in: coordinated.id), second)

        model.closeProjectThread(in: coordinated.id)
        XCTAssertEqual(projectPanes, [coordinator])
        XCTAssertNil(model.activeProjectThread(in: coordinated.id))
        XCTAssertEqual(model.activePane, coordinator)

        // Closing a thread pane the ordinary way returns to the coordinator too.
        let third = try XCTUnwrap(model.openProjectThread(session: SessionId(), provider: .claude, in: coordinated.id))
        model.closePane(third)
        XCTAssertEqual(projectPanes, [coordinator])
    }

    func testCoordinatedProjectOffersOnlyItsOwnTabsAndAIUsage() throws {
        model.plugins.activate(plugin: ExplorerPlugin())
        model.plugins.activate(plugin: DiffPlugin())
        model.plugins.activate(plugin: GitGraphPlugin())
        model.selectProject(coordinated.id)
        let ids = model.rightSidebarPanels.map(\.id)
        XCTAssertEqual(ids, [ProjectRightPanelId.threads, ProjectRightPanelId.context, ProjectRightPanelId.settings])
        for excluded in ["files", "sourceControl", "gitGraph"] { XCTAssertFalse(ids.contains(excluded)) }

        model.plugins.activate(plugin: UsagePlugin())
        let withUsage = model.rightSidebarPanels.map(\.id)
        XCTAssertTrue(withUsage.contains("usage"))
        XCTAssertEqual(Set(withUsage), ProjectRightPanelId.all.union(["usage"]))
        XCTAssertEqual(model.rightSidebarPanels.map(\.order), model.rightSidebarPanels.map(\.order).sorted())

        model.selectRightPanel("files")
        XCTAssertNotEqual(model.rightPanel, "files", "Files isn't a coordinated project's tab")
        model.selectRightPanel("usage")
        XCTAssertEqual(model.rightPanel, "usage")
    }

    func testRightSidebarSwitchesBetweenRegularAndCoordinatedTabs() throws {
        model.plugins.activate(plugin: ExplorerPlugin())
        model.plugins.activate(plugin: DiffPlugin())
        model.selectProject(regular.id)
        model.selectRightPanel("files")
        XCTAssertEqual(model.rightPanel, "files")

        model.selectProject(coordinated.id)
        XCTAssertEqual(model.rightPanel, ProjectRightPanelId.threads)
        model.selectRightPanel(ProjectRightPanelId.context)
        XCTAssertEqual(model.rightPanel, ProjectRightPanelId.context)
        XCTAssertEqual(model.appearance.lastSidePanel, .files, "the regular tab stays remembered")

        model.selectProject(regular.id)
        XCTAssertEqual(model.rightPanel, "files")
        XCTAssertFalse(model.rightSidebarPanels.contains { ProjectRightPanelId.all.contains($0.id) })

        model.selectProject(coordinated.id)
        XCTAssertEqual(model.rightPanel, ProjectRightPanelId.context, "the coordinated project's tab is remembered too")

        model.toggleRightSidebar()
        XCTAssertNil(model.rightPanel)
        model.toggleRightSidebar()
        XCTAssertEqual(model.rightPanel, ProjectRightPanelId.context)
    }
}
