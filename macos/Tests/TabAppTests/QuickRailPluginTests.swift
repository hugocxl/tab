import AppKit
import TabCore
import TabProtocol
import XCTest
@testable import TabQuickRailPlugin
@testable import TabApp

@MainActor
final class QuickRailPluginTests: XCTestCase {
    private final class ProbePlugin: TabPlugin {
        let id: PluginId
        var context: PluginContext?
        var updates: [[PluginCardSummary]] = []
        init(_ id: PluginId) { self.id = id }
        func activate(context: PluginContext) {
            self.context = context
            context.onCardsChanged { [weak self] in self?.updates.append($0) }
        }
        func deactivate() { context = nil }
    }

    private func modelWithAgent(state: AgentState = .working) throws -> (AppModel, PaneId, ServerConnection) {
        let model = AppModel(dirs: try ModelFixtures.profile(), connectorFactory: { _, _ in nil })
        addTeardownBlock { try? FileManager.default.removeItem(at: model.dirs.root) }
        let pane = try XCTUnwrap(model.newAgent(provider: .codex))
        guard case .agent(let session, _) = model.state.pane(pane)?.content else {
            throw XCTSkip("Expected an agent pane")
        }
        let connection = ServerConnection(id: .local, connector: RailIdleConnector())
        model.connections[.local] = connection
        connection.activity = ActivitySnapshot(agents: [
            .init(session: session, repository: model.currentRepository.id, provider: .codex, state: state, title: "Fix the sidebar"),
        ])
        return (model, pane, connection)
    }

    func testCardsMirrorTheSidebarWithEveryKindOfPane() throws {
        let (model, pane, connection) = try modelWithAgent(state: .blocked)
        let terminal = try XCTUnwrap(model.newTab(.terminal))
        let cards = model.pluginCards
        let agentCard = try XCTUnwrap(cards.first { $0.panes.map(\.pane) == [pane] })
        XCTAssertEqual(agentCard.status, .blocked)
        XCTAssertEqual(agentCard.title, "Fix the sidebar")
        XCTAssertEqual(QuickRailStyle.agent(of: agentCard)?.pane, pane, "A screenshot goes to the card's agent")
        XCTAssertEqual(agentCard.layout?.leaves, [pane], "The preview lays out the card's tab")
        let terminalCard = try XCTUnwrap(cards.first { $0.panes.map(\.pane) == [terminal] })
        XCTAssertFalse(terminalCard.panes[0].isNativeAgent)
        XCTAssertFalse(terminalCard.panes[0].isAgent)
        XCTAssertNil(QuickRailStyle.agent(of: terminalCard), "Only native agents take screenshots")
        XCTAssertEqual(QuickRailPreviewView.panes(of: terminalCard), [terminal])
        XCTAssertEqual(cards.count, model.sidebarListing.hosts.flatMap(\.terminals).count)

        // The sidebar's name filter hides cards from the sidebar, never from the rail.
        model.nameFilter = "nothing matches this"
        XCTAssertEqual(model.pluginCards.count, cards.count)

        connection.activity.agents[0].state = .working
        XCTAssertEqual(model.pluginCards.first { $0.target == agentCard.target }?.status, .working)
    }

    func testFloatingLeaseBorrowsThePaneUntilItEnds() throws {
        let (model, pane, _) = try modelWithAgent()
        let rail = ProbePlugin("quick-rail")
        let other = ProbePlugin("other")
        model.plugins.activate(plugin: rail)
        model.plugins.activate(plugin: other)
        XCTAssertEqual(rail.updates.first?.flatMap(\.panes).map(\.pane), [pane], "The handler runs once right away")

        let lease = try XCTUnwrap(rail.context?.floatPane(pane))
        XCTAssertTrue(model.isPaneFloating(pane))
        XCTAssertTrue(lease.view === model.controller(for: pane)?.view)
        XCTAssertTrue(rail.context?.floatPane(pane) === lease, "The same plugin gets its lease back")
        XCTAssertNil(other.context?.floatPane(pane), "Only one plugin floats a pane at a time")

        var ended = 0
        lease.onEnd = { ended += 1 }
        lease.end()
        lease.end()
        XCTAssertEqual(ended, 1)
        XCTAssertFalse(model.isPaneFloating(pane))

        // Removing the plugin hands its panes back.
        let second = try XCTUnwrap(rail.context?.floatPane(pane))
        var secondEnded = false
        second.onEnd = { secondEnded = true }
        model.plugins.deactivate(rail.id)
        XCTAssertTrue(secondEnded)
        XCTAssertFalse(model.isPaneFloating(pane))
    }

    func testAFloatingPaneOfAHiddenTabCountsAsOnScreen() throws {
        let (model, agent, _) = try modelWithAgent()
        let rail = ProbePlugin("quick-rail")
        model.plugins.activate(plugin: rail)
        let terminal = try XCTUnwrap(model.newTab(.terminal))
        let split = try XCTUnwrap(model.newTab(.terminal))
        XCTAssertFalse(model.shownPanes.contains(terminal), "Another tab is shown")
        XCTAssertTrue(model.shownPanes.contains(split))

        // Any kind of pane floats, and stays attached while shown elsewhere.
        let lease = try XCTUnwrap(rail.context?.floatPane(terminal))
        XCTAssertTrue(model.shownPanes.contains(terminal))
        XCTAssertTrue(lease.view.superview == nil, "The card gives up the view")
        lease.end()
        XCTAssertFalse(model.shownPanes.contains(terminal))

        // The card's layout never takes back a view it lent.
        let container = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        let borrowed = try XCTUnwrap(rail.context?.floatPane(agent))
        container.addSubview(borrowed.view)
        borrowed.view.frame = container.bounds
        let card = PaneCardView(pane: agent, model: model)
        card.frame = CGRect(x: 0, y: 0, width: 1200, height: 900)
        card.layoutSubtreeIfNeeded()
        XCTAssertEqual(borrowed.view.frame, container.bounds)
        XCTAssertTrue(borrowed.view.superview === container)
        borrowed.end()
    }

    func testConfigToleratesUnknownValuesAndKeepsClearedShortcutsOff() throws {
        var plugins = PluginSettings()
        let config = QuickRailConfig(edge: .left, showsIdle: false, listShortcut: nil, captureShortcut: try KeyChord("cmd-alt-k"))
        try plugins.encodeConfig(config, for: .quickRail)
        var settings = Settings()
        settings.plugins = plugins
        XCTAssertEqual(QuickRailConfig.current(in: settings), config)

        let edited = Data(#"{"plugins":{"installed":["quick-rail"],"config":{"quick-rail":{"edge":"top","future":true}}}}"#.utf8)
        let decoded = QuickRailConfig.current(in: try Settings.decode(edited))
        XCTAssertEqual(decoded.edge, .right)
        XCTAssertTrue(decoded.showsIdle)
        XCTAssertEqual(decoded.listShortcut, QuickRailConfig.defaultListShortcut)
        XCTAssertNotNil(QuickRailConfig.defaultListShortcut)
        XCTAssertNotNil(QuickRailConfig.defaultCaptureShortcut)
        XCTAssertEqual(QuickRailConfig.current(in: Settings()), QuickRailConfig())
    }

    func testGroupsKeepTheSidebarsOrder() throws {
        let (model, _, _) = try modelWithAgent()
        _ = try XCTUnwrap(model.newTab(.terminal))
        let cards = model.pluginCards
        let groups = QuickRailStyle.groups(cards)
        XCTAssertEqual(groups.flatMap(\.cards), cards)
        XCTAssertEqual(groups.map(\.name), ["Home"])
    }

    func testRegionBecomesADisplaySourceRectFromTheTopLeft() {
        let screen = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let rect = CGRect(x: 1540, y: 980, width: 200, height: 50)
        XCTAssertEqual(QuickRailCapture.sourceRect(rect, in: screen), CGRect(x: 100, y: 50, width: 200, height: 50))
        // An area dragged past the screen's edge is clipped to it.
        XCTAssertEqual(QuickRailCapture.sourceRect(CGRect(x: 1400, y: -10, width: 100, height: 30), in: screen),
                       CGRect(x: 0, y: 1060, width: 60, height: 20))
    }

    func testCatalogKnowsQuickRail() {
        XCTAssertTrue(PluginId.quickRail.isKnown)
        XCTAssertEqual(PluginCatalog.descriptor(for: .quickRail)?.principalClass, "TabQuickRailPluginFactory")
        XCTAssertNotNil(AppIcon(rawValue: PluginCatalog.quickRail.iconName))
    }
}

private struct RailIdleConnector: ServerConnector {
    func connect() async throws -> ServerAPI { throw CancellationError() }
}
