import XCTest
import TabClient
import TabCore
import TabProtocol
@testable import TabApp

/// Renders the main window offscreen to PNGs for visual review. Runs only
/// with `TAB_SNAPSHOT_DIR` set.
@MainActor
final class AppSnapshotTests: XCTestCase {
    func testRenderProjectThreadsPane() async throws {
        guard let output = ProcessInfo.processInfo.environment["TAB_SNAPSHOT_DIR"] else {
            throw XCTSkip("set TAB_SNAPSHOT_DIR to render snapshots")
        }
        _ = NSApplication.shared
        let identity = ServerId()
        let home = RepositoryDescriptor.home(directory: ServerPath(NSHomeDirectory()))
        let project = RepositoryDescriptor(directory: ServerPath(try ModelFixtures.folder("launch")), name: "Launch", kind: .project)
        let server = ModelFakeServer(identity: identity, catalog: CatalogPage(server: identity, home: home.id, revision: 1,
                                                                              repositories: [home, project]))
        let theme = AppTheme(catalog: ThemeCatalog.load(customDirectory: nil), systemIsDark: true)
        let model = AppModel(dirs: try ModelFixtures.profile(), theme: theme) { id, _ in id.isLocal ? FakeConnector(server: server) : nil }
        model.start()
        _ = await ModelFixtures.wait { model.state.serverIdentity(.local) != nil }
        model.selectRepository(project.id)
        _ = try XCTUnwrap(model.newAgent(in: project.id))
        let controller = MainWindowController(model: model)
        let window = try XCTUnwrap(controller.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 1400, height: 800), display: false)
        controller.showWindow(nil)
        try? await Task.sleep(nanoseconds: 500_000_000)
        let threads = [ProjectThread(id: SessionId(), title: "Fix the login bug", provider: .claude, status: .working),
                       ProjectThread(id: SessionId(), title: "Write release notes", provider: .codex, status: .idle, turnCount: 2)]
        let busy = ProjectThread(id: SessionId(), title: "Port the parser", provider: .claude, status: .idle, note: "Porting the parser to Swift",
                                 turnCount: 1, resolvedModel: "claude-opus-5-6[1m]", latest: "Editing Parser.swift")
        model.projectThreads[project.id] = threads + [busy]
        model.connection(.local)?.activity.agents = [
            AgentActivity(session: busy.id, repository: project.id, provider: .claude, state: .working,
                          workingSince: UInt64(Date().timeIntervalSince1970 * 1000) - 90_000, subtasks: [
                              AgentSubtask(id: "1", title: "Review the parser", startedAt: UInt64(Date().timeIntervalSince1970 * 1000) - 60_000),
                              AgentSubtask(id: "2", title: "swift test", shell: true, command: "swift test")]),
        ]
        model.notify(.activity)
        try? await Task.sleep(nanoseconds: 300_000_000)
        try render(window.contentView, to: output + "/project.png")
        XCTAssertTrue(Actions(model: model).perform(.toggleFiles))
        try? await Task.sleep(nanoseconds: 500_000_000)
        try render(window.contentView, to: output + "/project-sidebar.png")
        model.toggleRightSidebar()
        model.openProjectThread(session: threads[0].id, provider: .claude, in: project.id)
        try? await Task.sleep(nanoseconds: 500_000_000)
        try render(window.contentView, to: output + "/project-thread.png")
        window.setFrame(NSRect(x: 0, y: 0, width: 900, height: 700), display: false)
        model.toggleRightSidebar()
        try? await Task.sleep(nanoseconds: 500_000_000)
        try render(window.contentView, to: output + "/project-narrow.png")
    }

    func testRenderMainWindowAndPalette() async throws {
        guard let output = ProcessInfo.processInfo.environment["TAB_SNAPSHOT_DIR"] else {
            throw XCTSkip("set TAB_SNAPSHOT_DIR to render snapshots")
        }
        _ = NSApplication.shared
        let dirs = try ModelFixtures.profile()
        let identity = ServerId()
        let home = RepositoryDescriptor.home(directory: ServerPath(NSHomeDirectory()))
        let server = ModelFakeServer(identity: identity, catalog: CatalogPage(server: identity, home: home.id, revision: 1, repositories: [home]))
        let theme = AppTheme(catalog: ThemeCatalog.load(customDirectory: nil), systemIsDark: true)
        let model = AppModel(dirs: dirs, theme: theme) { id, _ in id.isLocal ? FakeConnector(server: server) : nil }
        model.start()
        _ = await ModelFixtures.wait { model.state.serverIdentity(.local) != nil }
        let workspace = try XCTUnwrap(model.addRepository(try ModelFixtures.folder("workspace")))
        _ = await ModelFixtures.wait { model.state.repositoryIntents(.local).isEmpty }
        let worktree = try ModelFixtures.folder("cmd-palette")
        try Data("gitdir: /tmp/x".utf8).write(to: URL(fileURLWithPath: worktree + "/.git"))
        var page = server.catalogPage
        page.repositories.append(RepositoryDescriptor(directory: ServerPath(worktree), name: "cmd-palette", kind: .worktree, parentId: workspace))
        page.revision += 1
        model.applyCatalog(.local, page)
        model.git[workspace] = GitInfo(summary: GitSummary(branch: "main"), pullRequest: 616)
        model.newHomeTerminal()
        model.selectRepository(workspace)
        model.newTerminal(in: workspace)
        model.split(.right)
        _ = await ModelFixtures.wait { (model.activeTab?.panes.count ?? 0) == 2 }
        let controller = MainWindowController(model: model)
        let window = try XCTUnwrap(controller.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)
        controller.showWindow(nil)
        try? await Task.sleep(nanoseconds: 300_000_000)
        try render(window.contentView, to: output + "/window.png")
        model.selectRightPanel("sourceControl")
        try? await Task.sleep(nanoseconds: 200_000_000)
        try render(window.contentView, to: output + "/right-sidebar.png")
        model.toggleZoom()
        try? await Task.sleep(nanoseconds: 200_000_000)
        try render(window.contentView, to: output + "/expanded-pane.png")
        model.toggleZoom()
        try? await Task.sleep(nanoseconds: 200_000_000)
        try render(window.contentView, to: output + "/restored-pane.png")
        model.toggleRightSidebar()
        model.toggleSidebar()
        try? await Task.sleep(nanoseconds: 200_000_000)
        try render(window.contentView, to: output + "/collapsed.png")
        model.toggleSidebar()
        controller.openPalette(.root)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(window.contentView?.subviews.contains { $0 is PaletteRootView } == true)
        try render(window.contentView, to: output + "/palette.png")
        controller.openPalette(.themes)
        try? await Task.sleep(nanoseconds: 200_000_000)
        try render(window.contentView, to: output + "/themes.png")
        model.connection(.local)?.disconnect()
    }

    private func render(_ view: NSView?, to path: String) throws {
        let view = try XCTUnwrap(view)
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }
}
