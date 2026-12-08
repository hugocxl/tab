import XCTest
import TabClient
import TabCore
import TabProtocol
@testable import TabApp

/// Coordinated projects list once, at the sidebar's root, whichever computer keeps them.
@MainActor
final class CoordinatedProjectSidebarTests: XCTestCase {
    private var dirs: TabDirs!
    private var model: AppModel!
    private var server: ModelFakeServer!

    override func setUp() async throws {
        dirs = try ModelFixtures.profile()
        let identity = ServerId()
        let home = ProjectDescriptor.home(directory: ServerPath(NSHomeDirectory()))
        server = ModelFakeServer(identity: identity, catalog: CatalogPage(server: identity, home: home.id, revision: 1, projects: [home]))
        model = ModelFixtures.model(dirs, server: server)
        model.start()
        _ = await ModelFixtures.wait { self.model.state.serverIdentity(.local) != nil }
    }

    override func tearDown() async throws {
        model.connection(.local)?.disconnect()
    }

    /// Adds a coordinated project to this Mac's catalog.
    private func localProject(_ name: String) throws -> ProjectId {
        let project = ProjectDescriptor(directory: ServerPath(try ModelFixtures.folder(name)), name: name, kind: .coordinated)
        var page = server.catalogPage
        page.projects.append(project)
        page.revision += 1
        server.catalogPage = page
        model.applyCatalog(.local, page)
        return project.id
    }

    /// Adds a server named `name` keeping a regular project and a coordinated one.
    private func remoteHost(_ name: String, project: String) -> (entry: ServerEntry, regular: ProjectId, coordinated: ProjectId) {
        let entry = ServerEntry(name: name, ssh: name.lowercased())
        var settings = model.settings
        settings.servers.append(entry)
        model.apply(settings: settings)
        let home = ProjectDescriptor.home(directory: "/remote/home")
        let regular = ProjectDescriptor(directory: "/remote/repo", name: "repo")
        let coordinated = ProjectDescriptor(directory: ServerPath("/remote/projects/\(project)"), name: project, kind: .coordinated)
        model.applyCatalog(entry.id, CatalogPage(server: ServerId(), home: home.id, revision: 1, projects: [home, regular, coordinated]))
        return (entry, regular.id, coordinated.id)
    }

    private func snapshot(_ project: ProjectId, name: String, archived: Bool = false) -> CoordinatedProjectSnapshot {
        CoordinatedProjectSnapshot(revision: 1, config: CoordinatedProjectConfig(project: project, name: name, archived: archived))
    }

    func testCoordinatedProjectsListAtTheRootAcrossHostsAndNowhereElse() async throws {
        let local = try localProject("Research")
        let regular = try XCTUnwrap(model.addProject(try ModelFixtures.folder("app")))
        let remote = remoteHost("Build Mac", project: "Launch")

        let listing = model.sidebarListing
        XCTAssertEqual(Set(listing.coordinatedProjects), [local, remote.coordinated])
        let grouped = Set(listing.groups.flatMap { [$0.project] + $0.cards.map(\.project) })
        XCTAssertFalse(grouped.contains(local), "a coordinated project has no host group")
        XCTAssertFalse(grouped.contains(remote.coordinated))
        XCTAssertTrue(grouped.contains(regular))
        XCTAssertTrue(grouped.contains(remote.regular))
        XCTAssertEqual(Array(listing.targets.prefix(2)), listing.coordinatedProjects.map { .project($0) },
                       "the number shortcuts count the projects first, as they show")

        model.newTerminal(in: local)
        model.updateAppearance { $0.sidebarLayout = .tabs }
        let open = model.sidebarListing
        let openTabs = open.hosts.compactMap(\.openTabs).flatMap { $0 }
        XCTAssertFalse(openTabs.contains(.project(local)), "an open project still lists only at the root")
        XCTAssertEqual(open.targets.filter { $0 == .project(local) }.count, 1)

        let shown = SidebarSnapshot(model: model)
        XCTAssertTrue(shown.showsProjects)
        XCTAssertEqual(Set(shown.projects.map(\.target)), [.project(local), .project(remote.coordinated)])
        XCTAssertFalse(shown.hosts.flatMap { ($0.openTabs ?? []) + $0.groups.flatMap(\.cards) }.contains { $0.target == .project(local) })
    }

    func testNameFilterMatchesProjectNamesAndTheirComputers() async throws {
        let local = try localProject("Research")
        let remote = remoteHost("Build Mac", project: "Launch")
        model.coordinatedProjects[remote.coordinated] = snapshot(remote.coordinated, name: "Launch plan")

        model.nameFilter = "resea"
        XCTAssertEqual(model.sidebarListing.coordinatedProjects, [local])
        model.nameFilter = "plan"
        XCTAssertEqual(model.sidebarListing.coordinatedProjects, [remote.coordinated], "the name from its settings counts")
        model.nameFilter = "build"
        XCTAssertEqual(model.sidebarListing.coordinatedProjects, [remote.coordinated], "naming the computer keeps its projects")
        model.nameFilter = "nothing"
        XCTAssertTrue(model.sidebarListing.coordinatedProjects.isEmpty)
        XCTAssertFalse(SidebarSnapshot(model: model).showsProjects, "a filter matching nothing hides the section")
    }

    func testArchivedProjectsLeaveTheSidebarButUnreadOnesStay() async throws {
        let kept = try localProject("Research")
        let archived = try localProject("Old")
        XCTAssertEqual(Set(model.sidebarListing.coordinatedProjects), [kept, archived],
                       "a project whose settings aren't read yet stays listed")
        model.coordinatedProjects[archived] = snapshot(archived, name: "Old", archived: true)
        XCTAssertEqual(model.sidebarListing.coordinatedProjects, [kept])
    }

    func testCardsNameTheirComputerOnlyWhenThereIsAChoice() async throws {
        let local = try localProject("Research")
        model.coordinatedProjects[local] = snapshot(local, name: "Research")
        XCTAssertFalse(model.hasMultipleHostsConfigured)
        let single = try XCTUnwrap(SidebarSnapshot(model: model).projects.first)
        XCTAssertNil(single.data.host)
        XCTAssertEqual(single.data.title, "Research")

        let remote = remoteHost("Build Mac", project: "Launch")
        XCTAssertTrue(model.hasMultipleHostsConfigured)
        let cards = Dictionary(uniqueKeysWithValues: SidebarSnapshot(model: model).projects.map { ($0.target, $0.data) })
        XCTAssertEqual(cards[.project(local)]?.host, ActivityCardData.Host(name: "This Mac", remote: false))
        XCTAssertEqual(cards[.project(remote.coordinated)]?.host, ActivityCardData.Host(name: "Build Mac", remote: true))
    }
}
