import XCTest
import TabClient
import TabCore
import TabProtocol
@testable import TabApp

@MainActor
final class ModelRestoreTests: XCTestCase {
    private func homeCatalog(_ identity: ServerId) -> CatalogPage {
        let home = RepositoryDescriptor.home(directory: ServerPath(NSHomeDirectory()))
        return CatalogPage(server: identity, home: home.id, revision: 1, repositories: [home])
    }

    /// A repository with two terminals, saved; after a restart one session is
    /// gone and its server dropped its pane: the app shows what the server
    /// keeps, attaches the live one and saves that.
    func testRestoreShowsTheServersPanesKeepsLiveOnesAndPersists() async throws {
        let dirs = try ModelFixtures.profile()
        let folder = try ModelFixtures.folder("app")
        let identity = ServerId()
        let server = ModelFakeServer(identity: identity, catalog: homeCatalog(identity))

        let first = ModelFixtures.model(dirs, server: server)
        first.start()
        let ready = await ModelFixtures.wait { first.connectionState(.local) == .ready && first.state.serverIdentity(.local) != nil }
        XCTAssertTrue(ready)
        let repository = try XCTUnwrap(first.addRepository(folder))
        let created = await ModelFixtures.wait { first.state.repositoryIntents(.local).isEmpty }
        XCTAssertTrue(created, "the project edit reaches the server")
        first.newTerminal(in: repository)
        first.split(.right)
        let started = await ModelFixtures.wait {
            let panes = first.state.repository(repository)?.tabs.flatMap(\.panes) ?? []
            return panes.count == 2 && panes.allSatisfy { $0.content.session != nil }
        }
        XCTAssertTrue(started, "both terminals get sessions")
        let sessions = first.state.repository(repository)!.tabs.flatMap(\.panes).compactMap(\.content.session)
        first.saveNow()

        // The second terminal ended while the app was away.
        first.connection(.local)?.disconnect()
        let restarted = ModelFakeServer(identity: identity, catalog: server.catalogPage)
        restarted.live = server.live.filter { $0.id == sessions[0] }
        var kept = TabBoard(home: server.catalogPage.home, repositories: server.tabSnapshot.repositories)
        XCTAssertTrue(TabReducer.removePanes(showing: sessions[1], in: &kept))
        restarted.tabSnapshot = TabsSnapshot(revision: server.tabSnapshot.revision + 1, repositories: kept.repositories)
        let second = ModelFixtures.model(dirs, server: restarted)
        XCTAssertEqual(second.state.repository(repository)?.tabs.flatMap(\.panes).count, 2, "state.json shows both panes at once")
        second.start()
        let restored = await ModelFixtures.wait { second.state.repository(repository)?.tabs.flatMap(\.panes).count == 1 }
        XCTAssertTrue(restored, "the pane the server dropped closes")
        XCTAssertTrue(restarted.created.isEmpty, "no terminal starts for a pane the server dropped")
        XCTAssertEqual(second.state.repository(repository)?.tabs.flatMap(\.panes).first?.content.session, sessions[0])
        let synced = await ModelFixtures.wait { restarted.references.last == [sessions[0]] }
        XCTAssertTrue(synced, "the server learns which sessions this app shows")
        second.saveNow()
        let saved = try AppStateStore.load(dirs.state)
        XCTAssertEqual(saved.repository(repository)?.tabs.flatMap(\.panes).count, 1)
    }

    /// A dropped connection keeps the repositories and marks the server offline.
    func testOfflineServerKeepsRepositories() async throws {
        let dirs = try ModelFixtures.profile()
        let folder = try ModelFixtures.folder("lib")
        let identity = ServerId()
        let server = ModelFakeServer(identity: identity, catalog: homeCatalog(identity))
        let model = ModelFixtures.model(dirs, server: server)
        model.start()
        _ = await ModelFixtures.wait { model.connectionState(.local) == .ready && model.state.serverIdentity(.local) != nil }
        let repository = try XCTUnwrap(model.addRepository(folder))
        _ = await ModelFixtures.wait { model.state.repositoryIntents(.local).isEmpty }
        server.send(.disconnected(.disconnected))
        let offline = await ModelFixtures.wait { model.connectionState(.local).isOffline }
        XCTAssertTrue(offline)
        XCTAssertEqual(model.state.repository(repository)?.status, .available)
        model.connection(.local)?.disconnect()
    }
}

@MainActor
final class ModelRestoreShellStateTests: XCTestCase {
    func testBackupReplacesPopulatedLayoutAndRemapsWorkspaceMembers() throws {
        let folder = try ModelFixtures.folder("restore-layout")
        var current = try AppState.bootstrap()
        let existing = try current.addRepository(server: .local, directory: folder)
        _ = try current.openTerminalTab(existing)
        var imported = try AppState.bootstrap()
        let original = try imported.addRepository(server: .local, directory: folder)
        _ = try imported.openTerminalTab(original)
        let workspace = try imported.createWorkspace("Saved")
        try imported.setWorkspaceMember(workspace, repository: original, member: true)
        let savedPane = try XCTUnwrap(imported.repository(original)?.tabs.first?.panes.first?.id)
        try imported.setPaneTitle(savedPane, "Imported terminal")
        let merged = try AppStateStore.decode(BackupStateMerge.merge(
            imported: BackupStateMerge.backup(imported), current: AppStateStore.encode(current)
        ))
        let restored = try XCTUnwrap(merged.repository(existing)?.tabs.first?.panes.first)
        XCTAssertNotEqual(restored.id, savedPane, "a restore must use a fresh session creation token")
        XCTAssertEqual(restored.title, "Imported terminal")
        XCTAssertTrue(merged.repository(existing)?.tabs.first?.layout.contains(restored.id) == true)
        XCTAssertEqual(merged.workspace(workspace)?.repositories, [existing])
        XCTAssertNil(merged.repository(original))
    }

    func testFontOverridesPersistPerPaneAndPruneClosedPanes() throws {
        let dirs = try ModelFixtures.profile()
        let model = AppModel(dirs: dirs)
        model.newHomeTerminal()
        let pane = try XCTUnwrap(model.activePane)
        model.terminalFontSizes[pane.description] = 21
        model.terminalFontSizes[PaneId().description] = 99
        model.saveNow()
        let restored = AppModel(dirs: dirs)
        XCTAssertEqual(restored.terminalFontSizes, [pane.description: 21])
    }
}

@MainActor
final class ModelRestoreActivationTests: XCTestCase {
    func testReturningToAppRefreshesMissingFolders() async throws {
        let dirs = try ModelFixtures.profile()
        let model = AppModel(dirs: dirs)
        let folder = try ModelFixtures.folder("moved")
        let repository = try XCTUnwrap(model.addRepository(folder))
        try FileManager.default.moveItem(atPath: folder, toPath: folder + "-away")
        model.windowDidChangeActive(true)
        let missing = await ModelFixtures.wait { model.state.repository(repository)?.status == .missing }
        XCTAssertTrue(missing)
        XCTAssertTrue(model.sidebarListing.groups.first(where: { $0.repository == repository })?.cards.isEmpty == true)
        try FileManager.default.moveItem(atPath: folder + "-away", toPath: folder)
        model.windowDidChangeActive(true)
        let restored = await ModelFixtures.wait { model.state.repository(repository)?.status == .available }
        XCTAssertTrue(restored)
    }

    func testMobileChangedEventRefreshesTheSettingsStore() async throws {
        let dirs = try ModelFixtures.profile()
        let identity = ServerId()
        let home = RepositoryDescriptor.home(directory: ServerPath(NSHomeDirectory()))
        let server = ModelFakeServer(identity: identity, catalog: CatalogPage(server: identity, home: home.id, revision: 1, repositories: [home]))
        let model = ModelFixtures.model(dirs, server: server)
        model.start()
        defer { model.connection(.local)?.disconnect() }
        let ready = await ModelFixtures.wait { model.connectionState(.local).isReady }
        XCTAssertTrue(ready)
        let host = SettingsHostImpl(model: model)
        let store = SettingsStore(dirs: dirs, configFile: dirs.root.appendingPathComponent("user-settings.json"), host: host, theme: model.theme)
        host.store = store
        XCTAssertNil(store.remoteAccess)
        server.send(.changed(topic: .remoteAccess, revision: 1))
        let refreshed = await ModelFixtures.wait { store.remoteAccess != nil }
        XCTAssertTrue(refreshed)
    }
}

@MainActor
final class ModelRestorePortableLayoutTests: XCTestCase {
    func testImportedRepositoriesRemainQueuedUntilTheServerRegistersThem() throws {
        var state = try AppState.bootstrap()
        let repository = try state.addRepository(server: .local, directory: ModelFixtures.folder("imported"))
        let data = try BackupStateMerge.merge(imported: BackupStateMerge.backup(state), current: nil)
        let restored = try AppStateStore.decode(data)
        XCTAssertTrue(restored.repositoryCreationPending(repository))
        XCTAssertEqual(restored.repositoryIntents(.local).count, 1)
    }

    func testFreshProfileRestoresHomeWithNewPaneIDsAndItsFontSize() throws {
        var state = try AppState.bootstrap()
        _ = try state.openTerminalTab(state.home.id)
        let pane = try XCTUnwrap(state.home.tabs.first?.panes.first?.id)
        let exported = try BackupStateMerge.backup(state, terminalFontSizes: [pane.description: 22])
        let data = try BackupStateMerge.merge(imported: exported, current: nil)
        let restored = try AppStateStore.decode(data)
        let replacement = try XCTUnwrap(restored.home.tabs.first?.panes.first?.id)
        XCTAssertNotEqual(pane, replacement)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(root["terminalFontSizes"] as? [String: Double], [replacement.description: 22])
    }
}
