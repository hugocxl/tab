import XCTest
import TabClient
import TabCore
import TabProtocol
@testable import TabApp

/// Projects list once, at the sidebar's root, whichever computer keeps them.
@MainActor
final class ProjectSidebarTests: XCTestCase {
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

    /// Adds a project to this Mac's catalog.
    private func localProject(_ name: String) throws -> RepositoryId {
        let project = RepositoryDescriptor(directory: ServerPath(try ModelFixtures.folder(name)), name: name, kind: .project)
        var page = server.catalogPage
        page.repositories.append(project)
        page.revision += 1
        server.catalogPage = page
        model.applyCatalog(.local, page)
        return project.id
    }

    /// Adds a server named `name` keeping a repository and a project.
    private func remoteHost(_ name: String, project: String) -> (entry: ServerEntry, regular: RepositoryId, project: ProjectId) {
        let entry = ServerEntry(name: name, ssh: name.lowercased())
        var settings = model.settings
        settings.servers.append(entry)
        model.apply(settings: settings)
        let home = RepositoryDescriptor.home(directory: "/remote/home")
        let regular = RepositoryDescriptor(directory: "/remote/repo", name: "repo")
        let projectEntry = RepositoryDescriptor(directory: ServerPath("/remote/projects/\(project)"), name: project, kind: .project)
        model.applyCatalog(entry.id, CatalogPage(server: ServerId(), home: home.id, revision: 1, repositories: [home, regular, projectEntry]))
        return (entry, regular.id, projectEntry.id)
    }

    private func snapshot(_ project: ProjectId, name: String, archived: Bool = false) -> ProjectSnapshot {
        ProjectSnapshot(revision: 1, config: ProjectConfig(project: project, name: name, archived: archived))
    }

    func testProjectsListAtTheRootAcrossHostsAndNowhereElse() async throws {
        let local = try localProject("Research")
        let regular = try XCTUnwrap(model.addRepository(try ModelFixtures.folder("app")))
        let remote = remoteHost("Build Mac", project: "Launch")

        let listing = model.sidebarListing
        XCTAssertEqual(Set(listing.projects), [local, remote.project])
        let grouped = Set(listing.groups.flatMap { [$0.repository] + $0.cards.map(\.repository) })
        XCTAssertFalse(grouped.contains(local), "a project has no host group")
        XCTAssertFalse(grouped.contains(remote.project))
        XCTAssertTrue(grouped.contains(regular))
        XCTAssertTrue(grouped.contains(remote.regular))
        XCTAssertEqual(Array(listing.targets.prefix(2)), listing.projects.map { .repository($0) },
                       "the number shortcuts count the projects first, as they show")

        model.newTerminal(in: local)
        model.updateAppearance { $0.sidebarLayout = .tabs }
        let open = model.sidebarListing
        let openTabs = open.hosts.compactMap(\.openTabs).flatMap { $0 }
        XCTAssertFalse(openTabs.contains(.repository(local)), "an open project still lists only at the root")
        XCTAssertEqual(open.targets.filter { $0 == .repository(local) }.count, 1)

        let shown = SidebarSnapshot(model: model)
        XCTAssertTrue(shown.showsProjects)
        XCTAssertEqual(Set(shown.projects.map(\.target)), [.repository(local), .repository(remote.project)])
        XCTAssertFalse(shown.hosts.flatMap { ($0.openTabs ?? []) + $0.groups.flatMap(\.cards) }.contains { $0.target == .repository(local) })
    }

    func testNameFilterMatchesProjectNamesAndTheirComputers() async throws {
        let local = try localProject("Research")
        let remote = remoteHost("Build Mac", project: "Launch")
        model.projects[remote.project] = snapshot(remote.project, name: "Launch plan")

        model.nameFilter = "resea"
        XCTAssertEqual(model.sidebarListing.projects, [local])
        model.nameFilter = "plan"
        XCTAssertEqual(model.sidebarListing.projects, [remote.project], "the name from its settings counts")
        model.nameFilter = "build"
        XCTAssertEqual(model.sidebarListing.projects, [remote.project], "naming the computer keeps its projects")
        model.nameFilter = "nothing"
        XCTAssertTrue(model.sidebarListing.projects.isEmpty)
        XCTAssertFalse(SidebarSnapshot(model: model).showsProjects, "a filter matching nothing hides the section")
    }

    func testTheProjectsHeaderShowsOnlyOnceThereIsAProject() async throws {
        XCTAssertFalse(SidebarSnapshot(model: model).showsProjects, "no project, no Projects header")
        _ = try localProject("Research")
        XCTAssertTrue(SidebarSnapshot(model: model).showsProjects)
    }

    func testArchivedProjectsLeaveTheSidebarButUnreadOnesStay() async throws {
        let kept = try localProject("Research")
        let archived = try localProject("Old")
        XCTAssertEqual(Set(model.sidebarListing.projects), [kept, archived],
                       "a project whose settings aren't read yet stays listed")
        model.projects[archived] = snapshot(archived, name: "Old", archived: true)
        XCTAssertEqual(model.sidebarListing.projects, [kept])
    }

    func testCardsNameTheirComputerOnlyWhenThereIsAChoice() async throws {
        let local = try localProject("Research")
        model.projects[local] = snapshot(local, name: "Research")
        XCTAssertFalse(model.hasMultipleHostsConfigured)
        let single = try XCTUnwrap(SidebarSnapshot(model: model).projects.first)
        XCTAssertNil(single.data.host)
        XCTAssertEqual(single.data.title, "Research")

        let remote = remoteHost("Build Mac", project: "Launch")
        XCTAssertTrue(model.hasMultipleHostsConfigured)
        let cards = Dictionary(uniqueKeysWithValues: SidebarSnapshot(model: model).projects.map { ($0.target, $0.data) })
        XCTAssertEqual(cards[.repository(local)]?.host, ActivityCardData.Host(name: "This Mac", remote: false))
        XCTAssertEqual(cards[.repository(remote.project)]?.host, ActivityCardData.Host(name: "Build Mac", remote: true))
    }

    func testProjectCardsListTheirThreadsAtWorkOrWaitingAndOpenThem() async throws {
        let project = try localProject("Research")
        let coordinator = SessionId()
        model.projects[project] = ProjectSnapshot(revision: 1, config: ProjectConfig(project: project, name: "Research",
                                                                                     coordinatorSession: coordinator))
        let working = ProjectThread(id: SessionId(), title: "Survey the field", provider: .codex, status: .working)
        let waiting = ProjectThread(id: SessionId(), title: "Pick a dataset", provider: .claude, status: .waiting)
        let idle = ProjectThread(id: SessionId(), title: "Done already", provider: .claude, status: .idle)
        model.projectThreads[project] = [working, idle, waiting]
        // Started by the coordinator after the thread list was read; only the server's activity knows it yet.
        let started = SessionId()
        let connection = try XCTUnwrap(model.connection(.local))
        connection.activity.agents = [
            AgentActivity(session: started, repository: project, provider: .claude, state: .working, title: "Draft the summary",
                          parent: coordinator),
            AgentActivity(session: SessionId(), repository: project, provider: .claude, state: .working, title: "Not a thread"),
        ]

        func rows() throws -> [ActivityCardData.PaneRow.Subtask] {
            try XCTUnwrap(SidebarSnapshot(model: model).projects.first?.data.panes.first?.subtasks)
        }
        let listed = try rows()
        XCTAssertEqual(listed.map(\.title), ["Pick a dataset", "Survey the field", "Draft the summary"],
                       "the thread waiting for you first, then those at work; idle threads and other agents stay out")
        XCTAssertEqual(listed.map(\.status), [.blocked, .working, .working])
        XCTAssertEqual(listed.map(\.thread), [
            .init(session: waiting.id, provider: .claude), .init(session: working.id, provider: .codex),
            .init(session: started, provider: .claude),
        ])

        connection.activity.agents = [AgentActivity(session: working.id, repository: project, provider: .codex, state: .idle,
                                                    parent: coordinator)]
        XCTAssertEqual(try rows().map(\.title), ["Pick a dataset"], "live activity outranks the list's last read")

        let views = SubtaskRowView.rows(for: try XCTUnwrap(SidebarSnapshot(model: model).projects.first?.data.panes.first))
        XCTAssertEqual(views.first?.thread?.session, waiting.id, "a thread's row opens that thread")
        XCTAssertFalse(views.first?.opensPane ?? true)
    }

    func testLaneThreadsGroupByRepositoryAndTheirRepositoriesNameTheProject() async throws {
        let project = try localProject("Vitruve")
        let api = try XCTUnwrap(model.addRepository(try ModelFixtures.folder("api")))
        let web = try XCTUnwrap(model.addRepository(try ModelFixtures.folder("web")))
        let worktree = RepositoryId()
        model.projects[project] = ProjectSnapshot(revision: 1, config: ProjectConfig(project: project, name: "Vitruve",
                                                                                     coordinatorSession: SessionId()))
        func lane(_ repository: RepositoryId, _ name: String) -> ProjectLane {
            ProjectLane(repository: repository, worktree: worktree, name: name, directory: "/w/\(name)", branch: name,
                        base: "main", owned: true)
        }
        let webThread = ProjectThread(id: SessionId(), title: "Invoice page", provider: .claude, status: .working,
                                      lanes: [lane(web, "invoice-page")])
        let folderThread = ProjectThread(id: SessionId(), title: "Survey", provider: .claude, status: .working)
        let apiThread = ProjectThread(id: SessionId(), title: "Invoice API", provider: .codex, status: .working,
                                      lanes: [lane(api, "invoice-api")])
        let finished = ProjectThread(id: SessionId(), title: "Old", provider: .claude, status: .idle, archived: true,
                                     lanes: [lane(api, "old")])
        model.projectThreads[project] = [webThread, folderThread, apiThread, finished]

        let rows = try XCTUnwrap(SidebarSnapshot(model: model).projects.first?.data.panes.first?.subtasks)
        XCTAssertEqual(rows.map(\.title), ["Survey", "api · Invoice API", "web · Invoice page"],
                       "threads in the project's folder, then lanes by repository")
        XCTAssertEqual(rows.map(\.thread?.lane?.branch), [nil, "invoice-api", "invoice-page"])

        XCTAssertEqual(ActivityCardData.lanedProjects(api, model: model), ["Vitruve"])
        XCTAssertEqual(ActivityCardData.lanedProjects(worktree, model: model), ["Vitruve"])
        model.projectThreads[project] = [folderThread, finished]
        XCTAssertEqual(ActivityCardData.lanedProjects(api, model: model), [], "an archived thread's lane is done")
    }

    func testArchivedAndFinishedThreadsLeaveAnIdleProjectCardCalm() async throws {
        let project = try localProject("Research")
        model.projects[project] = ProjectSnapshot(revision: 1, config: ProjectConfig(project: project, name: "Research",
                                                                                     coordinatorSession: SessionId()))
        func card() throws -> ActivityCardData { try XCTUnwrap(SidebarSnapshot(model: model).projects.first?.data) }

        model.projectThreads[project] = [
            ProjectThread(id: SessionId(), title: "Old failure", provider: .claude, status: .failed, attention: .failed,
                          turnCount: 1, archived: true),
            ProjectThread(id: SessionId(), title: "Old question", provider: .claude, status: .idle, attention: .needsInput,
                          turnCount: 1, archived: true),
        ]
        XCTAssertEqual(try card().status, .idle, "archived threads never color the card")
        XCTAssertEqual(try card().panes.first?.subtasks, [])

        model.projectThreads[project] = [
            ProjectThread(id: SessionId(), title: "Wrote the notes", provider: .claude, status: .idle, attention: .finished,
                          turnCount: 2),
        ]
        XCTAssertEqual(try card().status, .idle, "a thread's finished reply doesn't ask for the whole project")

        model.projectThreads[project] = [
            ProjectThread(id: SessionId(), title: "Broke", provider: .claude, status: .failed, turnCount: 1),
        ]
        XCTAssertEqual(try card().status, .error, "a live failure still shows")
    }

    func testAThreadCountRowSelectsTheProjectRatherThanAPane() {
        var row = ActivityCardData.PaneRow(id: PaneId(), icon: .symbol(.layers), title: "Research", detail: nil,
                                           status: .working, workingSince: nil, active: true, topic: nil)
        row.subtasks = (0..<6).map {
            .init(id: "\($0)", icon: .agent(.claude), title: "Thread \($0)", shell: false, since: nil, status: .working,
                  thread: .init(session: SessionId(), provider: .claude))
        }
        let views = SubtaskRowView.rows(for: row)
        XCTAssertEqual(views.count, SubtaskRowView.maxShown + 1)
        XCTAssertEqual(views.last?.toolTip, "3 more threads")
        XCTAssertNil(views.last?.thread)
        XCTAssertFalse(views.last?.opensPane ?? true)
    }
}
