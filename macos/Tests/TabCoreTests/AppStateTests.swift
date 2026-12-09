import XCTest
@testable import TabCore

final class AppStateTests: XCTestCase {
    private var currentDirectory: String { FileManager.default.currentDirectoryPath }

    private func active(_ state: AppState) throws -> PaneId { try XCTUnwrap(state.activePane) }

    // MARK: Splits and focus

    func testNestedSplitsFocusZoomAndCollapseSurviveRoundTrip() throws {
        var state = try AppState.bootstrap()
        let tab = try state.openTerminalTab(state.home.id)
        let left = state.home.tabs[0].panes[0].id
        let right = try state.splitPane(left, edge: .right)
        let bottom = try state.splitPane(right, edge: .down)
        XCTAssertEqual(state.home.tabs[0].layout.leaves, [left, right, bottom])
        XCTAssertEqual(state.neighbor(of: left, .right), right)
        XCTAssertEqual(state.neighbor(of: right, .down), bottom)
        XCTAssertEqual(state.neighbor(of: bottom, .up), right)
        XCTAssertEqual(state.neighbor(of: bottom, .left), left)
        XCTAssertNil(state.neighbor(of: left, .left))
        try state.setRatio(tab, path: [], ratio: 0.6)
        try state.setRatio(tab, path: [.second], ratio: 0.3)
        try state.focusPane(right)
        try state.setPaneTitle(right, "editor")
        XCTAssertEqual(state.home.tabs[0].title(active: state.activePane), "editor")
        try state.toggleZoom(right)
        XCTAssertEqual(state.home.tabs[0].visiblePanes, [right])
        XCTAssertEqual(try roundTrip(state), state)
        try state.focusPane(bottom)
        XCTAssertEqual(state.home.tabs[0].visiblePanes, [bottom])
        try state.toggleZoom(bottom)
        XCTAssertEqual(state.home.tabs[0].visiblePanes, [left, right, bottom])
        try state.closePane(right)
        XCTAssertEqual(state.home.tabs[0].layout.leaves, [left, bottom])
        for (_, rect) in state.home.tabs[0].layout.rects { assertClose(rect.width, 0.5) }
        XCTAssertEqual(state.activePane, bottom)
        try state.toggleZoom(bottom)
        try state.closePane(bottom)
        XCTAssertEqual(state.home.tabs[0].layout, .leaf(left))
        XCTAssertEqual(state.activePane, left)
        XCTAssertNil(state.home.tabs[0].zoomed)
        try state.closePane(left)
        XCTAssertTrue(state.home.tabs.isEmpty)
        XCTAssertTrue(state.window.selectedTab.isEmpty)
    }

    func testMissingAndMalformedLayoutsAreRejected() throws {
        var state = try AppState.bootstrap()
        try state.openTerminalTab(state.home.id)
        let first = state.home.tabs[0].panes[0].id
        try state.splitPane(first, edge: .right)
        let valid = try state.legacyJSON()
        func mutateTab(_ change: (inout [String: Any]) -> Void) throws -> [String: Any] {
            var object = valid
            var repositories = try XCTUnwrap(object["repositories"] as? [[String: Any]])
            var tabs = try XCTUnwrap(repositories[0]["tabs"] as? [[String: Any]])
            change(&tabs[0])
            repositories[0]["tabs"] = tabs
            object["repositories"] = repositories
            return object
        }
        let stray = PaneId().description
        let variants: [(inout [String: Any]) -> Void] = [
            { $0["layout"] = nil },
            { $0["zoomed"] = stray },
            { $0["panes"] = [] },
            { $0["layout"] = ["leaf": stray] },
            { tab in
                var layout = tab["layout"] as? [String: Any] ?? [:]
                var split = layout["split"] as? [String: Any] ?? [:]
                split["ratio"] = 1.5
                layout["split"] = split
                tab["layout"] = layout
            },
            { $0["color"] = "blue" },
            { tab in
                var panes = tab["panes"] as? [[String: Any]] ?? []
                panes[0]["content"] = ["type": "unknown"]
                tab["panes"] = panes
            },
        ]
        for (index, variant) in variants.enumerated() {
            XCTAssertThrowsError(try decodeState(mutateTab(variant)), "variant \(index)")
        }
        XCTAssertEqual(try decodeState(valid).home.tabs, state.home.tabs)
    }

    func testWindowOwnsFocusAndClosingChoosesNeighborsWithoutStealingFocus() throws {
        var state = try AppState.bootstrap()
        let home = state.home.id
        let container = try state.openTerminalTab(home)
        let first = try active(state)
        let middle = try state.splitPane(first, edge: .right)
        let last = try state.splitPane(middle, edge: .right)
        try state.closePane(last)
        XCTAssertEqual(state.activePane, middle)
        let added = try state.splitPane(middle, edge: .right)
        let right = try state.splitPane(added, edge: .right)
        try state.focusPane(middle)
        try state.closePane(first)
        XCTAssertEqual(state.activePane, middle)
        let other = try state.addRepository(server: .local, directory: currentDirectory)
        try state.openTerminalTab(other)
        let otherPane = state.activePane
        try state.closePane(right)
        XCTAssertEqual(state.activePane, otherPane)
        try state.closeTab(home, container)
        XCTAssertEqual(state.activePane, otherPane)
        XCTAssertTrue(state.home.tabs.isEmpty)
    }

    func testPaneMovesNeverChangePaneIdentityOrContent() throws {
        var state = try AppState.bootstrap()
        try state.openTerminalTab(state.home.id)
        let repository = try state.addRepository(server: .local, directory: currentDirectory)
        try state.openTerminalTab(repository)
        try state.selectTab(state.home.id, state.home.tabs[0].id)
        let first = try active(state)
        let second = try state.splitPane(first, edge: .right)
        let third = try state.splitPane(first, edge: .down)
        let before = state.home.tabs[0].panes
        for edge in [Direction.left, .right, .up, .down, nil] {
            try state.movePane(third, onto: second, edge: edge)
            XCTAssertEqual(state.home.tabs[0].panes, before)
            XCTAssertEqual(state.activePane, third)
            XCTAssertEqual(state.home.tabs[0].layout.leaves.count, 3)
            XCTAssertEqual(try roundTrip(state), state)
        }
        let unchanged = state
        XCTAssertThrowsError(try state.movePane(first, onto: first, edge: nil))
        XCTAssertThrowsError(try state.movePane(first, onto: state.repositories[1].tabs[0].panes[0].id, edge: .left))
        XCTAssertEqual(state, unchanged)
    }

    func testStateDockingIsAtomicAndPreservesRecords() throws {
        var state = try AppState.bootstrap()
        try state.openTerminalTab(state.home.id)
        let a = try active(state)
        let b = try state.splitPane(a, edge: .right)
        let c = try state.splitPane(b, edge: .down)
        let records = state.home.tabs[0].panes
        try state.dockPane(a, beside: b, edge: .up, level: 1)
        XCTAssertEqual(state.home.tabs[0].layout.leaves, [a, b, c])
        XCTAssertEqual(state.activePane, a)
        XCTAssertEqual(state.home.tabs[0].panes, records)
        XCTAssertEqual(try roundTrip(state), state)
        let before = state
        XCTAssertThrowsError(try state.dockPane(a, beside: a, edge: .left, level: 0))
        XCTAssertThrowsError(try state.dockPane(a, beside: b, edge: .left, level: 9))
        XCTAssertEqual(state, before)
    }

    func testRestartingATerminalKeepsItsPlaceTitleZoomAndFocus() throws {
        var state = try AppState.bootstrap()
        try state.openTerminalTab(state.home.id)
        let first = try active(state)
        let second = try state.splitPane(first, edge: .right)
        try state.setPaneTitle(second, "Build")
        try state.setPaneSession(second, SessionId(), proxy: true)
        try state.toggleZoom(second)
        let before = state.home.tabs[0].layout.rects.map(\.1)
        let restarted = try state.restartTerminal(second)
        let tab = state.home.tabs[0]
        XCTAssertNotEqual(restarted, second)
        XCTAssertEqual(tab.panes[1].id, restarted)
        XCTAssertEqual(tab.panes[1].title, "Build")
        XCTAssertFalse(tab.panes[1].proxy)
        XCTAssertEqual(tab.panes[1].content, .terminal(session: nil))
        XCTAssertEqual(tab.layout.leaves, [first, restarted])
        XCTAssertEqual(tab.layout.rects.map(\.1), before)
        XCTAssertEqual(tab.zoomed, restarted)
        XCTAssertEqual(state.activePane, restarted)
        XCTAssertEqual(try roundTrip(state), state)
    }

    func testOnlyProxiedPanesSaveTheProxyFlag() throws {
        var state = try AppState.bootstrap()
        try state.openTerminalTab(state.home.id)
        let pane = try active(state)
        let saved = try AppStateStore.encode(state)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("\"proxy\""))
        try state.setPaneSession(pane, SessionId(), proxy: true)
        XCTAssertTrue(try roundTrip(state).home.tabs[0].panes[0].proxy)
        XCTAssertFalse(try AppStateStore.decode(saved).home.tabs[0].panes[0].proxy)
    }

    // MARK: Single tab per repository

    func testTerminalCreationSplitsTheFocusedLeaf() throws {
        var state = try AppState.bootstrap()
        let repository = try state.addRepository(server: .local, directory: currentDirectory)
        try state.selectRepository(repository)
        let tab = try state.openTerminalTab(repository)
        let first = try active(state)
        XCTAssertEqual(try state.openTerminalTab(repository), tab)
        let second = try active(state)
        XCTAssertNotEqual(first, second)
        try state.focusPane(first)
        var expected = [first]
        for _ in 0..<2 {
            XCTAssertEqual(try state.openTerminalTab(repository), tab)
            expected.append(try active(state))
        }
        expected.append(second)
        let container = try XCTUnwrap(state.repository(repository)).tabs
        XCTAssertEqual(container.count, 1)
        XCTAssertEqual(container[0].layout.leaves, expected)
        for ((pane, rect), (expectedPane, x)) in zip(container[0].layout.rects, zip(expected, [0, 0.25, 0.5, 0.75])) {
            XCTAssertEqual(pane, expectedPane)
            assertClose(rect.x, x)
            assertClose(rect.width, 0.25)
        }
    }

    func testBrowserBackgroundOpensPreserveFocusAndForegroundOpensFocusTheNewPane() throws {
        var state = try AppState.bootstrap()
        let repository = try state.addRepository(server: .local, directory: currentDirectory)
        try state.selectRepository(repository)
        let tab = try state.openTerminalTab(repository)
        let first = try active(state)
        let (backgroundTab, background) = try state.openBrowser(repository, BrowserPane(), select: false)
        XCTAssertEqual(backgroundTab, tab)
        XCTAssertEqual(try active(state), first)
        let (foregroundTab, foreground) = try state.openBrowser(repository, BrowserPane(), select: true)
        XCTAssertEqual(foregroundTab, tab)
        XCTAssertEqual(try active(state), foreground)
        XCTAssertNotEqual(background, foreground)
        let other = try state.addRepository(server: .local, directory: currentDirectory)
        try state.openTerminalTab(other)
        let window = state.window
        try state.openBrowser(repository, BrowserPane(), select: false)
        XCTAssertEqual(state.window, window)
        XCTAssertEqual(state.repository(repository)?.tabs.count, 1)
    }

    func testSimulatorPanesSaveTheirSimulatorAndTitleAcrossRestarts() throws {
        var state = try AppState.bootstrap()
        let repository = try state.addRepository(server: .local, directory: currentDirectory)
        try state.selectRepository(repository)
        try state.openTerminalTab(repository)
        let (_, picker) = try state.openSimulator(repository, SimulatorPane(), select: true)
        XCTAssertEqual(try active(state), picker)
        XCTAssertEqual(state.pane(picker)?.title, "Simulator")
        let chosen = SimulatorPane(udid: "523622D8-52CD-4648-843C-A2CB04007365", name: "iPhone 18 Pro")
        XCTAssertTrue(try state.setSimulator(picker, chosen))
        XCTAssertFalse(try state.setSimulator(picker, chosen))
        XCTAssertEqual(state.pane(picker)?.title, "iPhone 18 Pro")
        let restored = try roundTrip(state)
        XCTAssertEqual(restored.simulator(picker), chosen)
        XCTAssertEqual(restored.pane(picker)?.title, "iPhone 18 Pro")
        var typingOnScreen = chosen
        typingOnScreen.hardwareKeyboard = false
        XCTAssertTrue(try state.setSimulator(picker, typingOnScreen))
        XCTAssertEqual(try roundTrip(state).simulator(picker)?.simulatesHardwareKeyboard, false)
        let terminal = try XCTUnwrap(state.repository(repository)?.tabs[0].panes.first { $0.content.isTerminal }?.id)
        XCTAssertThrowsError(try state.setSimulator(terminal, chosen))
    }

    func testLoadMergesSubtreesPreservingSessionsOrderAndSelectedPane() throws {
        var state = try AppState.bootstrap()
        let repository = try state.addRepository(server: .local, directory: currentDirectory)
        try state.selectRepository(repository)
        let first = try state.openTerminalTab(repository)
        let template = try XCTUnwrap(state.repository(repository)).tabs[0]
        func newTab() -> Tab { Tab(pane: Pane(title: "Terminal", content: .terminal(session: nil))) }
        var tabs = [template, newTab(), newTab()]
        let extra = Pane(title: "nested", content: .terminal(session: SessionId()))
        tabs[1].layout.split(tabs[1].panes[0].id, new: extra.id, edge: .down)
        tabs[1].panes.append(extra)
        let expected = tabs.flatMap(\.panes)
        let focused = tabs[2].panes[0].id
        tabs[2].zoomed = focused
        let subtrees = tabs.map(\.layout)
        var stored = try state.legacyJSON()
        var repositories = try XCTUnwrap(stored["repositories"] as? [[String: Any]])
        repositories[1]["tabs"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(tabs))
        stored["repositories"] = repositories
        var window = try XCTUnwrap(stored["window"] as? [String: Any])
        var selected = try XCTUnwrap(window["selectedTab"] as? [String: Any])
        selected[repository.description] = tabs[2].id.description
        window["selectedTab"] = selected
        window["activePane"] = focused.description
        stored["window"] = window
        let loaded = try decodeState(stored)
        let tab = try XCTUnwrap(loaded.repository(repository)?.tabs.first)
        XCTAssertEqual(loaded.repository(repository)?.tabs.count, 1)
        XCTAssertEqual(tab.id, first)
        XCTAssertEqual(tab.panes, expected)
        XCTAssertEqual(tab.layout.leaves, expected.map(\.id))
        XCTAssertEqual(tab.layout, .split(
            axis: .horizontal,
            ratio: 0.5,
            first: .split(axis: .horizontal, ratio: 0.5, first: subtrees[0], second: subtrees[1]),
            second: subtrees[2]
        ))
        XCTAssertEqual(loaded.window.selectedTab[repository], first)
        XCTAssertEqual(loaded.activePane, focused)
        XCTAssertNil(tab.zoomed)
        var confirmed = loaded
        try confirmed.confirmTabs()
        XCTAssertEqual(confirmed.repository(repository)?.tabs, loaded.repository(repository)?.tabs)
        XCTAssertTrue(confirmed.legacyTabIntents(.local).isEmpty)
    }

    func testClosingLastPaneLeavesAnEmptyRepositoryAndANewTerminalRecreatesIt() throws {
        var state = try AppState.bootstrap()
        let repository = try state.addRepository(server: .local, directory: currentDirectory)
        try state.selectRepository(repository)
        let old = try state.openTerminalTab(repository)
        let first = try active(state)
        try state.openTerminalTab(repository)
        try state.closePane(first)
        try state.closePane(active(state))
        XCTAssertEqual(state.repository(repository)?.tabs.isEmpty, true)
        XCTAssertNil(state.activePane)
        let new = try state.openTerminalTab(repository)
        XCTAssertNotEqual(old, new)
        XCTAssertEqual(state.repository(repository)?.tabs.first?.panes.count, 1)
    }

    func testLoadingRetiredServersPanePreservesOtherPanesAndRepairsFocus() throws {
        for mixed in [false, true] {
            var state = try AppState.bootstrap()
            let repository = state.home.id
            _ = try state.openTerminalTab(repository)
            let retired = try active(state)
            let survivor = mixed ? try state.splitPane(retired, edge: .right) : nil
            try state.focusPane(retired)
            var json = try state.legacyJSON()
            var repositories = try XCTUnwrap(json["repositories"] as? [[String: Any]])
            for p in repositories.indices {
                var tabs = try XCTUnwrap(repositories[p]["tabs"] as? [[String: Any]])
                for t in tabs.indices {
                    var panes = try XCTUnwrap(tabs[t]["panes"] as? [[String: Any]])
                    for i in panes.indices where panes[i]["id"] as? String == retired.description {
                        panes[i]["content"] = ["type": "servers"]
                    }
                    tabs[t]["panes"] = panes
                    tabs[t]["zoomed"] = retired.description
                }
                repositories[p]["tabs"] = tabs
            }
            json["repositories"] = repositories
            let restored = try JSONDecoder().decode(AppState.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertNil(restored.pane(retired))
            if let survivor {
                XCTAssertNotNil(restored.pane(survivor))
                XCTAssertEqual(restored.window.activePane, survivor)
                XCTAssertEqual(restored.home.tabs.first?.layout.leaves, [survivor])
                XCTAssertNil(restored.home.tabs.first?.zoomed)
            } else {
                XCTAssertTrue(restored.home.tabs.isEmpty)
                XCTAssertNil(restored.window.activePane)
            }
            XCTAssertEqual(try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(restored)), restored)
        }
    }

    func testEditorAndDiffPanesReuseAnExistingPane() throws {
        var state = try AppState.bootstrap()
        let repository = try state.addRepository(server: .local, directory: currentDirectory)
        try state.openTerminalTab(repository)
        let editor = try state.openEditorPane(repository, path: "./Sources/main.swift")
        XCTAssertEqual(state.pane(editor)?.title, "main.swift")
        let diff = try state.openDiffPane(repository, path: "Sources/main.swift", staged: true)
        XCTAssertEqual(state.pane(diff)?.title, "main.swift (staged)")
        try state.focusPane(state.repository(repository)!.tabs[0].panes[0].id)
        XCTAssertEqual(try state.openEditorPane(repository, path: "Sources/main.swift/"), editor)
        XCTAssertEqual(try active(state), editor)
        XCTAssertEqual(state.repository(repository)?.tabs.first?.panes.count, 3)
        XCTAssertThrowsError(try state.openEditorPane(repository, path: "../outside"))
        XCTAssertThrowsError(try state.openEditorPane(repository, path: "/etc/passwd"))
    }

    func testWorktreeRepositoriesObeyTheSamePolicy() throws {
        var state = try AppState.bootstrap()
        let parent = try state.addRepository(server: .local, directory: currentDirectory)
        let child = try state.addRepository(server: .local, directory: currentDirectory + "/Sources")
        var stored = try jsonObject(state)
        var repositories = try XCTUnwrap(stored["repositories"] as? [[String: Any]])
        repositories[2]["parentId"] = parent.description
        stored["repositories"] = repositories
        state = try decodeState(stored)
        let tab = try state.openTerminalTab(child)
        XCTAssertEqual(try state.openTerminalTab(child), tab)
        XCTAssertEqual(state.repository(child)?.parentId, parent)
        XCTAssertEqual(state.repository(child)?.tabs.count, 1)
        XCTAssertEqual(state.repository(child)?.tabs.first?.panes.count, 2)
        XCTAssertEqual(state.repository(parent)?.tabs.isEmpty, true)
    }

    func testHomeTabsKeepTheirLayoutsSessionsAndSelectionThroughSaveAndLoad() throws {
        let directory = try TemporaryDirectory()
        var state = try AppState.bootstrap()
        let home = state.home.id
        let first = try state.openTerminalTab(home)
        let pane = try active(state)
        try state.setPaneSession(pane, SessionId())
        try state.splitPane(pane, edge: .down)
        let second = try state.openTerminalTab(home)
        let focused = try active(state)
        let path = directory.file("state.json")
        try AppStateStore.save(state, to: path)
        let loaded = try AppStateStore.load(path)
        XCTAssertEqual(loaded, state)
        XCTAssertEqual(loaded.home.tabs.map(\.id), [first, second])
        XCTAssertEqual(loaded.window.selectedTab[home], second)
        XCTAssertEqual(loaded.activePane, focused)
    }

    func testClosingAStandaloneTerminalReturnsToTheRecentRepositoryAndKeepsHome() throws {
        var state = try AppState.bootstrap()
        let home = state.home.id
        let first = try state.openTerminalTab(home)
        let repository = try state.addRepository(server: .local, directory: currentDirectory)
        let repositoryTab = try state.openTerminalTab(repository)
        let recent = try active(state)
        let last = try state.openTerminalTab(home)
        try state.closePane(active(state))
        XCTAssertEqual(state.window.currentRepository, repository)
        XCTAssertEqual(try active(state), recent)
        XCTAssertEqual(state.window.selectedTab[repository], repositoryTab)
        XCTAssertEqual(state.home.tabs.count, 1)
        XCTAssertFalse(state.home.tabs.contains { $0.id == last })
        try state.selectTab(home, first)
        try state.closePane(active(state))
        XCTAssertTrue(state.home.tabs.isEmpty)
        XCTAssertEqual(state.window.currentRepository, repository)
    }

    // MARK: Repositories

    func testMissingRepositoriesPreserveTabsAndOnlyAllowRemoval() throws {
        let directory = try TemporaryDirectory()
        let folder = directory.file("project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var state = try AppState.bootstrap()
        let home = state.home.id
        let repository = try state.addRepository(server: .local, directory: folder.path)
        let tab = try state.openTerminalTab(repository)
        let session = SessionId()
        try state.setPaneSession(state.currentRepository.tabs[0].panes[0].id, session)
        try FileManager.default.moveItem(at: folder, to: directory.file("moved"))
        state.refreshRepositoryStatuses()
        XCTAssertEqual(state.currentRepository.status, .missing)
        XCTAssertThrowsError(try state.openTerminalTab(repository))
        XCTAssertThrowsError(try state.selectRepository(repository))
        XCTAssertThrowsError(try state.selectTab(repository, tab))
        XCTAssertThrowsError(try state.renameRepository(repository, to: "Gone"))
        XCTAssertThrowsError(try state.moveRepository(repository, to: 1))
        let json = try jsonObject(state)
        XCTAssertNil((json["repositories"] as? [[String: Any]])?[1]["status"])
        var loaded = try decodeState(json)
        XCTAssertEqual(loaded.currentRepository.status, .missing)
        XCTAssertEqual(try loaded.removeRepository(repository), [session])
        XCTAssertEqual(loaded.currentRepository.id, home)
        XCTAssertNil(loaded.window.selectedTab[repository])
    }

    func testClosingTabsInAMissingRepositoryKeepsSavedStateLoadable() throws {
        let directory = try TemporaryDirectory()
        let folder = directory.file("project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var state = try AppState.bootstrap()
        let repository = try state.addRepository(server: .local, directory: folder.path)
        let container = try state.openTerminalTab(repository)
        XCTAssertEqual(try state.openTerminalTab(repository), container)
        try FileManager.default.removeItem(at: folder)
        state.refreshRepositoryStatuses()
        try state.closeTab(repository, container)
        XCTAssertEqual(try roundTrip(state), state)
        XCTAssertEqual(state.repository(repository)?.tabs.isEmpty, true)
        XCTAssertNil(state.activePane)
    }

    func testRepositoriesKeepHomeFirstAndQueueEditsForTheirServer() throws {
        var state = try AppState.bootstrap()
        let first = try state.addRepository(server: .local, directory: currentDirectory)
        let second = try state.addRepository(server: .local, directory: currentDirectory)
        XCTAssertThrowsError(try state.moveRepository(first, to: 0))
        XCTAssertThrowsError(try state.moveRepository(state.home.id, to: 2))
        try state.moveRepository(second, to: 1)
        XCTAssertEqual(state.repositories.map(\.id), [state.home.id, second, first])
        try state.renameRepository(first, to: "  Renamed  ")
        XCTAssertEqual(state.repository(first)?.name, "Renamed")
        XCTAssertThrowsError(try state.renameRepository(first, to: "   "))
        XCTAssertThrowsError(try state.removeRepository(state.home.id))
        XCTAssertThrowsError(try state.addRepository(server: .local, directory: "relative"))
        XCTAssertThrowsError(try state.addRepository(server: ServerId(), directory: "/srv/app"))
        let intents = state.repositoryIntents(.local)
        XCTAssertEqual(intents.count, 3)
        XCTAssertTrue(state.repositoryCreationPending(first))
        XCTAssertThrowsError(try state.completeRepositoryIntent(.local, intents[1].operation))
        try state.completeRepositoryIntent(.local, intents[0].operation)
        XCTAssertEqual(state.repositoryIntents(.local).count, 2)
    }

    // MARK: Servers and catalogs

    private func remoteCatalog(home: RepositoryId, identity: ServerId, repositories: [(RepositoryId, String)]) -> CatalogPage {
        CatalogPage(
            server: identity,
            home: home,
            revision: 1,
            repositories: [RepositoryDescriptor(id: home, home: true, directory: "/home/dev", name: "Home")]
                + repositories.map { RepositoryDescriptor(id: $0.0, directory: ServerPath($0.1), name: ($0.1 as NSString).lastPathComponent) }
        )
    }

    func testCatalogsFromTwoServersKeepEachOthersRepositoriesAndHomes() throws {
        var state = try AppState.bootstrap()
        let local = try state.addRepository(server: .local, directory: currentDirectory)
        let server = ServerId()
        let home = RepositoryId()
        let api = RepositoryId()
        try state.applyCatalog(server, remoteCatalog(home: home, identity: ServerId(), repositories: [(api, "/srv/api")]))
        XCTAssertEqual(state.repositories.map(\.id), [state.home.id, local, home, api])
        XCTAssertTrue(state.repository(home)?.isRemoteHome ?? false)
        XCTAssertEqual(state.repository(api)?.serverId, server)
        XCTAssertEqual(state.serverHome(server)?.id, home)
        let other = ServerId()
        let otherHome = RepositoryId()
        try state.applyCatalog(other, remoteCatalog(home: otherHome, identity: ServerId(), repositories: []))
        XCTAssertNotNil(state.repository(api))
        try state.applyCatalog(server, remoteCatalog(home: home, identity: state.serverIdentity(server)!, repositories: []))
        XCTAssertNil(state.repository(api))
        XCTAssertNotNil(state.repository(local))
        XCTAssertNotNil(state.repository(otherHome))
    }

    func testAChangedOrDuplicateIdentityIsRefusedWithoutChangingState() throws {
        var state = try AppState.bootstrap()
        let server = ServerId()
        let identity = ServerId()
        try state.applyCatalog(server, remoteCatalog(home: RepositoryId(), identity: identity, repositories: []))
        let before = state
        XCTAssertThrowsError(try state.applyCatalog(server, remoteCatalog(home: RepositoryId(), identity: ServerId(), repositories: []))) { error in
            guard case AppError.serverChanged(server) = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try state.applyCatalog(ServerId(), remoteCatalog(home: RepositoryId(), identity: identity, repositories: []))) { error in
            guard case AppError.duplicateServer = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(state, before)
    }

    func testPendingEditsOverlayTheCatalogAndAHomeRemapKeepsItsTabs() throws {
        var state = try AppState.bootstrap()
        let server = ServerId()
        let identity = ServerId()
        let home = RepositoryId()
        let api = RepositoryId()
        try state.applyCatalog(server, remoteCatalog(home: home, identity: identity, repositories: [(api, "/srv/api")]))
        try state.renameRepository(api, to: "Backend")
        let tab = try state.openTerminalTab(home)
        let newHome = RepositoryId()
        try state.applyCatalog(server, remoteCatalog(home: newHome, identity: identity, repositories: [(api, "/srv/api")]))
        XCTAssertEqual(state.repository(api)?.name, "Backend")
        XCTAssertNil(state.repository(home))
        XCTAssertEqual(state.repository(newHome)?.tabs.map(\.id), [tab])
        XCTAssertEqual(state.window.currentRepository, newHome)
    }

    func testForgettingAServerRemovesOnlyWhatBelongsToIt() throws {
        var state = try AppState.bootstrap()
        let local = try state.addRepository(server: .local, directory: currentDirectory)
        let workspace = try state.createWorkspace("Work")
        try state.setWorkspaceMember(workspace, repository: local, member: true)
        let server = ServerId()
        let home = RepositoryId()
        let api = RepositoryId()
        try state.applyCatalog(server, remoteCatalog(home: home, identity: ServerId(), repositories: [(api, "/srv/api")]))
        try state.setWorkspaceMember(workspace, repository: api, member: true)
        try state.openTerminalTab(api)
        state.selectRemoteServers()
        XCTAssertTrue(state.remoteServersSelected)
        XCTAssertTrue(state.isListed(state.repository(home)!))
        XCTAssertFalse(state.isListed(state.repository(local)!))
        XCTAssertThrowsError(try state.forgetServer(.local))
        try state.forgetServer(server)
        XCTAssertNil(state.repository(api))
        XCTAssertNil(state.repository(home))
        XCTAssertEqual(state.workspace(workspace)?.repositories, [local])
        XCTAssertEqual(state.window.currentRepository, state.home.id)
        XCTAssertFalse(state.remoteServersSelected)
        XCTAssertNil(state.serverIdentity(server))
    }

    func testRemoteHomeTerminalKeepsTheSidebarFilter() throws {
        var state = try AppState.bootstrap()
        let local = try state.addRepository(server: .local, directory: currentDirectory)
        let workspace = try state.createWorkspace("Work")
        try state.setWorkspaceMember(workspace, repository: local, member: true)
        try state.selectWorkspace(workspace)
        let home = RepositoryId()
        try state.applyCatalog(ServerId(), remoteCatalog(home: home, identity: ServerId(), repositories: []))
        try state.openTerminalTab(home)
        state.revealCurrentRepository()
        XCTAssertEqual(state.window.currentRepository, home)
        XCTAssertEqual(state.window.workspace, workspace)
        XCTAssertFalse(state.remoteServersSelected)
    }

    func testEqualSessionIdsOnTwoServersNeverMix() throws {
        var state = try AppState.bootstrap()
        let server = ServerId()
        let home = RepositoryId()
        try state.applyCatalog(server, remoteCatalog(home: home, identity: ServerId(), repositories: []))
        let session = SessionId()
        try state.openTerminalTab(state.home.id)
        try state.setPaneSession(try active(state), session)
        try state.openTerminalTab(home)
        let remote = try active(state)
        try state.setPaneSession(remote, session)
        XCTAssertEqual(state.sessionReferences(.local), [session])
        XCTAssertEqual(state.sessionReferences(server), [session])
        try state.closePane(remote)
        XCTAssertEqual(state.nextTabIntent(server)?.mutation, .removePane(remote, keepSession: false))
        XCTAssertNil(state.nextTabIntent(.local))
        XCTAssertEqual(state.sessionReferences(.local), [session])
        let plan = RestorePlan.plan(state, server: .local, sessions: [LiveSession(repository: state.home.id, session: session)])
        XCTAssertEqual(plan.attach.map(\.session), [session])
    }

    func testRemoteRepositoriesNeverTouchThisComputersDisk() throws {
        var state = try AppState.bootstrap()
        let server = ServerId()
        let home = RepositoryId()
        let api = RepositoryId()
        try state.applyCatalog(server, remoteCatalog(home: home, identity: ServerId(), repositories: [(api, "/definitely/not/here")]))
        XCTAssertEqual(state.repository(api)?.status, .available)
        try state.setRemoteRepositoryStatus(api, .missing)
        XCTAssertEqual(state.repository(api)?.status, .missing)
        state.refreshRepositoryStatuses()
        XCTAssertEqual(state.repository(api)?.status, .missing)
        state.forgetRemoteStatuses(server)
        XCTAssertEqual(state.repository(api)?.status, .available)
        XCTAssertThrowsError(try state.setRemoteRepositoryStatus(state.home.id, .missing))
    }

    func testPruningAWorktreeWaitsForItsPanesAndPendingEdits() throws {
        var state = try AppState.bootstrap()
        let server = ServerId()
        let home = RepositoryId()
        let parent = RepositoryId()
        let worktree = RepositoryId()
        var catalog = remoteCatalog(home: home, identity: ServerId(), repositories: [(parent, "/srv/app")])
        catalog.repositories.append(RepositoryDescriptor(id: worktree, directory: "/srv/app-feature", name: "feature", kind: .worktree, parentId: parent))
        try state.applyCatalog(server, catalog)
        try state.openTerminalTab(worktree)
        try state.pruneWorktree(worktree)
        XCTAssertNotNil(state.repository(worktree))
        try state.closeTab(worktree, state.repository(worktree)!.tabs[0].id)
        try state.pruneWorktree(worktree)
        XCTAssertNil(state.repository(worktree))
        XCTAssertEqual(state.repositoryIntents(server).last?.mutation, .pruneWorktree(worktree))
    }

    // MARK: Restore, discards and store

    func testRestoreAccountsForEachLeafEvenWhenZoomed() throws {
        var state = try AppState.bootstrap()
        try state.openTerminalTab(state.home.id)
        let first = state.home.tabs[0].panes[0].id
        let second = try state.splitPane(first, edge: .right)
        let third = try state.splitPane(second, edge: .down)
        let live = SessionId()
        let ended = SessionId()
        try state.setPaneSession(first, live)
        try state.setPaneSession(second, ended)
        try state.toggleZoom(third)
        let before = state
        let plan = RestorePlan.plan(state, server: .local, sessions: [LiveSession(repository: state.home.id, session: live)])
        XCTAssertEqual(plan.attach, [PaneSession(first, live)])
        XCTAssertEqual(plan.create, [third])
        XCTAssertEqual(state, before)
        let allMissing = RestorePlan.plan(state, server: .local, sessions: [])
        XCTAssertTrue(allMissing.attach.isEmpty)
        XCTAssertEqual(allMissing.create, [third])
    }

    func testTabChangesTheServerHasNotTakenSurviveARelaunch() throws {
        let directory = try TemporaryDirectory()
        let path = directory.file("state.json")
        var state = try AppState.bootstrap()
        let tab = try state.openTerminalTab(state.home.id)
        try state.setPaneSession(state.home.tabs[0].panes[0].id, SessionId())
        try state.closeTab(state.home.id, tab)
        let kept = try state.openTerminal(state.home.id, launch: TerminalLaunch(directory: "/tmp", command: "make test"))
        try AppStateStore.save(state, to: path)
        var loaded = try AppStateStore.load(path)
        XCTAssertEqual(loaded, state)
        XCTAssertEqual(loaded.home.tabs.flatMap(\.panes).map(\.id), [kept])
        XCTAssertEqual(loaded.pane(kept)?.launch, TerminalLaunch(directory: "/tmp", command: "make test"))
        XCTAssertEqual(loaded.nextTabIntent(.local)?.mutation, .closeTab(tab, keepSessions: false))
        try loaded.confirmTabs()
        XCTAssertFalse(loaded.hasPendingTabs(.local))
        XCTAssertEqual(loaded.home.tabs.flatMap(\.panes).map(\.id), [kept])
    }

    func testTabsShowTheServersAnswerWithChangesStillOnTheirWayOnTop() throws {
        var state = try AppState.bootstrap()
        let tab = try state.openTerminalTab(state.home.id)
        let first = try active(state)
        try state.confirmTabs()
        let second = try state.splitPane(first, edge: .right)
        var newer = try XCTUnwrap(state.servers[.local]?.tabs)
        newer.revision += 1
        state.applyTabs(.local, newer)
        XCTAssertEqual(state.home.tabs.first?.layout.leaves, [first, second])
        XCTAssertEqual(state.activePane, second)
        try state.confirmTabs { board in
            _ = try? TabReducer.apply(.closeTab(tab, keepSessions: false), to: &board) { _ in true }
        }
        XCTAssertTrue(state.home.tabs.isEmpty)
        XCTAssertNil(state.activePane)
        XCTAssertFalse(state.hasPendingTabs(.local))
    }

    func testAnotherAppClosingTheFocusedPaneMovesFocusToItsNeighbor() throws {
        var state = try AppState.bootstrap()
        try state.openTerminalTab(state.home.id)
        let left = try active(state)
        let middle = try state.splitPane(left, edge: .right)
        let right = try state.splitPane(middle, edge: .right)
        try state.focusPane(middle)
        try state.toggleZoom(middle)
        try state.confirmTabs { board in
            _ = try? TabReducer.apply(.removePane(middle, keepSession: false), to: &board) { _ in true }
        }
        XCTAssertEqual(state.home.tabs.first?.layout.leaves, [left, right])
        XCTAssertEqual(state.activePane, right)
        XCTAssertNil(state.home.tabs.first?.zoomed)
        XCTAssertFalse(state.window.focusHistory.contains(middle))
    }

    func testAnOfflineServersTabsAreReadOnly() throws {
        var state = try AppState.bootstrap()
        let server = ServerId()
        let home = RepositoryId()
        try state.applyCatalog(server, remoteCatalog(home: home, identity: ServerId(), repositories: []))
        let tab = try state.openTerminalTab(home)
        state.setTabsReadOnly(server, true)
        let before = state
        XCTAssertThrowsError(try state.openTerminalTab(home))
        XCTAssertThrowsError(try state.closeTab(home, tab))
        XCTAssertEqual(state, before)
        try state.openTerminalTab(state.home.id)
        state.setTabsReadOnly(server, false)
        try state.closeTab(home, tab)
        XCTAssertEqual(state.repository(home)?.tabs.isEmpty, true)
    }

    func testMissingFileBootstrapsAndCorruptOrInvalidFilesAreErrorsLeftInPlace() throws {
        let directory = try TemporaryDirectory()
        let path = directory.file("state.json")
        XCTAssertEqual(try AppStateStore.load(path).repositories.count, 1)
        try Data("{ broken json".utf8).write(to: path)
        XCTAssertThrowsError(try AppStateStore.load(path)) { error in
            guard case AppError.json(let errorPath, _) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(errorPath, path.path)
        }
        XCTAssertEqual(try directory.read("state.json"), "{ broken json")

        var state = try AppState.bootstrap()
        let first = try state.openTerminalTab(state.home.id)
        try state.openTerminalTab(state.home.id)
        try state.selectTab(state.home.id, first)
        try state.setPaneTitle(state.home.tabs[0].panes[0].id, "日本語 — editor")
        try state.setWindowBounds(WindowBounds(x: -1400, y: 40, width: 1200, height: 900))
        XCTAssertThrowsError(try state.setWindowBounds(WindowBounds(x: 0, y: 0, width: -1, height: 10)))
        let valid = try jsonObject(state)
        var invalid: [[String: Any]] = []
        for version in [0, 2] {
            var object = valid
            object["version"] = version
            invalid.append(object)
        }
        var foreignFocus = valid
        var window = valid["window"] as? [String: Any] ?? [:]
        let stray = PaneId()
        window["activePane"] = stray.description
        foreignFocus["window"] = window
        XCTAssertEqual(try decodeState(foreignFocus).activePane, state.home.tabs[0].panes[0].id,
                       "focus on a pane the server no longer keeps moves to the selected tab")
        var mismatchedTab = try state.legacyJSON()
        var repositories = mismatchedTab["repositories"] as? [[String: Any]] ?? []
        var tabs = repositories[0]["tabs"] as? [[String: Any]] ?? []
        tabs[0]["layout"] = ["leaf": PaneId().description]
        repositories[0]["tabs"] = tabs
        mismatchedTab["repositories"] = repositories
        invalid.append(mismatchedTab)
        var badId = valid
        repositories = valid["repositories"] as? [[String: Any]] ?? []
        repositories[0]["id"] = "invalid"
        badId["repositories"] = repositories
        invalid.append(badId)
        for object in invalid {
            let data = try JSONSerialization.data(withJSONObject: object)
            try data.write(to: path)
            XCTAssertThrowsError(try AppStateStore.load(path))
            XCTAssertEqual(try Data(contentsOf: path), data)
        }
        try AppStateStore.save(state, to: path)
        XCTAssertEqual(try AppStateStore.load(path), state)
    }

    func testUnknownKeysAreIgnoredAndOptionalKeysMayBeMissing() throws {
        var state = try AppState.bootstrap()
        try state.openTerminalTab(state.home.id)
        var object = try jsonObject(state)
        object["futureFeature"] = ["anything": true]
        object["workspaces"] = nil
        object["paneTitles"] = nil
        var window = try XCTUnwrap(object["window"] as? [String: Any])
        window["focusHistory"] = nil
        window["newWindowField"] = 3
        object["window"] = window
        let loaded = try decodeState(object)
        XCTAssertEqual(loaded.home.tabs, state.home.tabs)
        XCTAssertEqual(loaded.activePane, state.activePane)
    }

    // MARK: Workspaces and titles

    func testWorkspacesPersistAndStaleMembersAreDropped() throws {
        let directory = try TemporaryDirectory()
        let path = directory.file("state.json")
        var state = try AppState.bootstrap()
        let untouched = try jsonObject(state)
        XCTAssertNil(untouched["workspaces"])
        let repository = try state.addRepository(server: .local, directory: NSTemporaryDirectory())
        let work = try state.createWorkspace("Work")
        XCTAssertThrowsError(try state.createWorkspace("   "))
        XCTAssertThrowsError(try state.setWorkspaceMember(work, repository: state.home.id, member: true))
        try state.setWorkspaceMember(work, repository: repository, member: true)
        try state.selectWorkspace(work)
        try AppStateStore.save(state, to: path)
        XCTAssertEqual(try AppStateStore.load(path), state)

        var dangling = try jsonObject(state)
        var workspaces = try XCTUnwrap(dangling["workspaces"] as? [[String: Any]])
        workspaces[0]["repositories"] = [repository.description, state.home.id.description, RepositoryId().description]
        dangling["workspaces"] = workspaces
        var window = try XCTUnwrap(dangling["window"] as? [String: Any])
        window["workspace"] = WorkspaceId().description
        dangling["window"] = window
        let loaded = try decodeState(dangling)
        XCTAssertEqual(loaded.workspaces[0].repositories, [repository])
        XCTAssertNil(loaded.activeWorkspace)
    }

    func testTerminalTitlesDropDecorationsButKeepText() {
        for (input, expected) in [
            ("◐ Working", "Working"),
            ("◑◒◓⠋⠙✻✶✽ Build", "Build"),
            ("before🚀after", "beforeafter"),
            ("👩🏽‍💻 Develop 🏳️‍🌈", "Develop"),
            ("🇬🇧 Deploy", "Deploy"),
            ("1️⃣#️⃣*️⃣ Tests", "Tests"),
            ("☀︎☀️™️〰️〽️↔️‼️⁉️ Status", "Status"),
            ("\u{e0b0}\u{f120} Prompt", "Prompt"),
        ] {
            XCTAssertEqual(TerminalTitle.derive(input, directory: "/tmp/project"), expected, input)
        }
        for text in [
            "日本語 — café — cafe\u{301} — Ελληνικά — العربية — हिन्दी",
            "~/src/my-project: vim [main] (2) #3 $HOME + tests * 50% @host!",
            "価格 €20 £5 ±2 ×3 ↔ ‼ ⁉",
        ] {
            XCTAssertEqual(TerminalTitle.derive(text, directory: "/tmp/project"), text)
            XCTAssertEqual(TerminalTitle.derive("🚀 \(text) ◐", directory: "/tmp/project"), text)
        }
        XCTAssertEqual(TerminalTitle.derive("π ◐ Inspect files", processName: "oh-my-pi", processIsShell: false, directory: "/tmp"), "Inspect files")
        XCTAssertEqual(TerminalTitle.derive("π = 3.14", directory: "/tmp"), "π = 3.14")
        XCTAssertEqual(TerminalTitle.derive("◐ 🚀", processName: "◐ editor", processIsShell: false, directory: "/tmp/🚀 project"), "editor")
        XCTAssertEqual(TerminalTitle.derive("◐", processName: "zsh", processIsShell: true, directory: "/tmp/🚀 project"), "project")
        XCTAssertEqual(TerminalTitle.derive("◐", directory: "/tmp/🚀"), "Terminal")
    }
}
