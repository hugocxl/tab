import XCTest
@testable import TabCore

final class AgentPaneStateTests: XCTestCase {
    func testUnsentComposerChoicesSurviveStateRoundTrip() throws {
        var state = try AppState.bootstrap()
        let pane = try state.openAgent(state.home.id)
        let prefs = AgentComposerPreferences(provider: .codex, model: "chosen-model", effort: .high, permission: .fullAccess)
        state.setAgentComposerDraft(prefs, for: pane)
        let restored = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(restored.agentComposerDrafts[pane], prefs)
        XCTAssertEqual(restored.agentComposerDefaults, prefs)
    }

    func testRepositoryAgentsShareTerminalLayoutAndPersistIdentityWithoutTerminalSemantics() throws {
        var state = try AppState.bootstrap()
        let repository = try state.addRepository(server: .local, directory: FileManager.default.currentDirectoryPath)
        try state.openTerminalTab(repository)
        let terminal = try XCTUnwrap(state.window.activePane)
        let agent = try state.openAgent(repository, provider: .codex)
        guard case let .agent(session, provider) = state.pane(agent)?.content else {
            return XCTFail("Expected agent content")
        }
        XCTAssertEqual(provider, .codex)
        XCTAssertEqual(state.pane(agent)?.title, "Agent")
        XCTAssertEqual(state.pane(agent)?.content.nativeTitle, "Agent")
        XCTAssertFalse(try XCTUnwrap(state.pane(agent)).content.isTerminal)
        XCTAssertNil(state.pane(agent)?.content.session)
        XCTAssertEqual(state.repository(repository)?.tabs.count, 1)
        XCTAssertEqual(state.repository(repository)?.tabs.first?.layout.leaves, [terminal, agent])
        XCTAssertEqual(state.neighbor(of: terminal, .right), agent)
        XCTAssertEqual(state.window.activePane, agent)
        XCTAssertTrue(state.sessionReferences(.local).isEmpty)
        try state.toggleZoom(agent)
        let restored = try AppStateStore.decode(AppStateStore.encode(state))
        XCTAssertEqual(restored, state)
        XCTAssertEqual(restored.pane(agent)?.content, .agent(session: session, provider: .codex))
        try state.closePane(agent)
        XCTAssertEqual(state.repository(repository)?.tabs.first?.layout, .leaf(terminal))
    }

    func testSavedConversationLinkOpensAndReusesItsExistingSessionIdentity() throws {
        var state = try AppState.bootstrap()
        let repository = try state.addRepository(server: .local, directory: FileManager.default.currentDirectoryPath)
        let savedSession = SessionId()
        let first = try state.openAgent(repository, session: savedSession, provider: .codex)
        XCTAssertEqual(state.pane(first)?.content, .agent(session: savedSession, provider: .codex))
        let other = try state.openAgent(repository)
        XCTAssertEqual(state.window.activePane, other)
        let second = try state.openAgent(repository, session: savedSession, provider: .codex)
        XCTAssertEqual(second, first)
        XCTAssertEqual(state.window.activePane, first)
        XCTAssertEqual(state.repository(repository)?.tabs.flatMap(\.panes).count, 2)
        XCTAssertEqual(try AppStateStore.decode(AppStateStore.encode(state)).pane(first)?.content, .agent(session: savedSession, provider: .codex))
    }

    func testHomeAgentsOpenStandaloneAndCanSplitWithTerminals() throws {
        var state = try AppState.bootstrap()
        try state.openTerminalTab(state.home.id)
        let original = try XCTUnwrap(state.window.activePane)
        let claude = try state.openAgent(state.home.id)
        let codex = try state.openAgent(state.home.id, provider: .codex)
        XCTAssertEqual(state.home.tabs.count, 3)
        XCTAssertEqual(state.pane(claude)?.title, "Agent")
        XCTAssertEqual(state.pane(codex)?.title, "Agent")
        XCTAssertEqual(state.home.tabs.map(\.layout.leaves), [[original], [claude], [codex]])
        let terminal = try state.splitPane(codex, edge: .down)
        XCTAssertEqual(state.home.tabs.last?.layout.leaves, [codex, terminal])
        XCTAssertEqual(try AppStateStore.decode(AppStateStore.encode(state)), state)
        XCTAssertNotEqual(state.pane(claude)?.content, state.pane(codex)?.content)
    }

    func testAgentPersistenceRequiresSessionAndProvider() throws {
        let session = SessionId()
        let valid = "{\"type\":\"agent\",\"session\":\"\(session)\",\"provider\":\"claude\",\"future\":true}"
        XCTAssertEqual(try JSONDecoder().decode(PaneContent.self, from: Data(valid.utf8)),
                       .agent(session: session, provider: .claude))
        for json in ["{\"type\":\"agent\",\"provider\":\"claude\"}",
                     "{\"type\":\"agent\",\"session\":\"\(session)\"}"] {
            XCTAssertThrowsError(try JSONDecoder().decode(PaneContent.self, from: Data(json.utf8)))
        }
    }

    func testLegacyProviderTitlesRestoreAsGenericAgentsWithoutChangingIdentityOrCustomTabTitle() throws {
        var state = try AppState.bootstrap()
        let pane = try state.openAgent(state.home.id, provider: .codex)
        let content = try XCTUnwrap(state.pane(pane)?.content)
        try state.setPaneTitle(pane, "Codex")
        var legacy = try state.legacyJSON()
        var repositories = try XCTUnwrap(legacy["repositories"] as? [[String: Any]])
        var tabs = try XCTUnwrap(repositories[0]["tabs"] as? [[String: Any]])
        tabs[0]["customTitle"] = "My task"
        repositories[0]["tabs"] = tabs
        legacy["repositories"] = repositories
        let restored = try decodeState(legacy)
        XCTAssertEqual(restored.pane(pane)?.title, "Agent")
        XCTAssertEqual(restored.pane(pane)?.content, content)
        XCTAssertEqual(restored.home.tabs.first?.customTitle, "My task")
    }
}
