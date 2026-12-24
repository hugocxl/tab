import TabCore
import TabProtocol
import XCTest

final class PaneCompositionTests: XCTestCase {
    private func agentTab() -> (Tab, PaneId) {
        let agent = Pane(content: .agent(session: SessionId(), provider: .claude))
        return (Tab(pane: agent), agent.id)
    }

    func testSimulatorDefaultsToNarrowRightColumnAndIPadIsWider() {
        let (tab, agent) = agentTab()
        let phone = PaneComposition.plan(for: .simulator, simulatorName: "iPhone 17 Pro", in: tab, caller: agent)
        XCTAssertEqual(phone, PaneComposition.Plan(anchor: agent, edge: .right, wholeEdge: true, share: 0.32))

        let tablet = PaneComposition.plan(for: .simulator, simulatorName: "iPad Pro 13-inch", in: tab, caller: agent)
        XCTAssertEqual(tablet, PaneComposition.Plan(anchor: agent, edge: .right, wholeEdge: true, share: 0.42))
    }

    func testBrowserAdaptsToCompactLaptopVersusWideDisplay() {
        let (tab, agent) = agentTab()
        let laptop = PaneComposition.plan(for: .browser, in: tab, caller: agent,
                                          viewport: PaneComposition.Viewport(width: 1120, height: 820))
        XCTAssertEqual(laptop, PaneComposition.Plan(anchor: agent, edge: .up, wholeEdge: true, share: 0.62))

        let wide = PaneComposition.plan(for: .browser, in: tab, caller: agent,
                                        viewport: PaneComposition.Viewport(width: 1680, height: 1000))
        XCTAssertEqual(wide, PaneComposition.Plan(anchor: agent, edge: .right, wholeEdge: true, share: 0.62))
    }

    func testTerminalTucksUnderAgentWhenHeroPaneExistsAndReorientsOrderIndependently() {
        let agent = Pane(content: .agent(session: SessionId(), provider: .claude))
        let browser = Pane(content: .browser(BrowserPane(url: "http://localhost:4321")))
        let sideBySide = Tab(panes: [agent, browser],
                             layout: .split(axis: .horizontal, ratio: 0.38, first: .leaf(agent.id), second: .leaf(browser.id)))
        let terminalUnder = PaneComposition.plan(for: .terminal, in: sideBySide, caller: agent.id)
        XCTAssertEqual(terminalUnder, PaneComposition.Plan(anchor: agent.id, edge: .down, wholeEdge: false, share: 0.30))

        // Reverse order: Agent + Terminal side-by-side, then Browser opens on a wide display ->
        // pre-docks Terminal under Agent (70/30) before Browser takes the right 62% whole edge.
        let terminal = Pane(content: .terminal(session: SessionId()))
        let agentAndTerm = Tab(panes: [agent, terminal],
                               layout: .split(axis: .horizontal, ratio: 0.55, first: .leaf(agent.id), second: .leaf(terminal.id)))
        let browserAfter = PaneComposition.plan(for: .browser, in: agentAndTerm, caller: agent.id,
                                                viewport: PaneComposition.Viewport(width: 1680, height: 1000))
        XCTAssertEqual(browserAfter?.edge, .right)
        XCTAssertEqual(browserAfter?.wholeEdge, true)
        XCTAssertEqual(browserAfter?.share, 0.62)
        XCTAssertEqual(browserAfter?.preDock,
                       PaneComposition.Plan.PreDock(pane: terminal.id, anchor: agent.id, edge: .down, firstRatio: 0.70))
    }

    func testExplicitEdgeOrAnchorOverridesAutomaticComposition() {
        let (tab, agent) = agentTab()
        let explicit = PaneComposition.plan(for: .browser, in: tab, caller: agent,
                                            explicitEdge: .left, explicitSharePercent: 40,
                                            viewport: PaneComposition.Viewport(width: 1120, height: 820))
        XCTAssertEqual(explicit, PaneComposition.Plan(anchor: agent, edge: .left, wholeEdge: false, share: 0.40))
    }
}
