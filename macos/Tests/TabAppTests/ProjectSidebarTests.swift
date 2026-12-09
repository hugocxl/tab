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
}
