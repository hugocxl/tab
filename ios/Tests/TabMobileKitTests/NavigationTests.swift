import TabProtocol
import XCTest
@testable import TabMobileKit

/// The lists' badges and accessory, the agent quick adds start, the New Tab
/// sheet's recent repositories, Home Screen quick actions and notification answers.
@MainActor
final class NavigationTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        suite = "NavigationTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func pane(_ status: CardPane.Status, agent: Bool = true, since: Date? = nil) -> CardPane {
        CardPane(id: PaneId(), icon: agent ? .agent(.claude) : .kind(.terminal), title: agent ? "Claude Code" : "zsh",
                 status: status, workingSince: since)
    }

    private func card(_ status: CardStatus, rows: [CardPane] = []) -> TabCard {
        let repository = RepositoryDescriptor(directory: ServerPath("/app"), name: "app")
        return TabCard(server: ServerId(), repository: repository, tab: Tab(pane: Pane(content: .terminal(session: nil))),
                       title: "app", rows: rows, primary: false, status: status, panes: [])
    }

    // MARK: Attention

    func testAttentionCountsWaitingAndFailedTabs() {
        let cards = [card(.attention), card(.error), card(.working), card(.idle), card(.background)]
        XCTAssertEqual(ServerModel.attentionCount(cards), 2)
        XCTAssertEqual(ServerModel.attentionCount([]), 0)
    }

    /// An agent waiting for you beats one that failed, which beats one that
    /// finished; among equals the one waiting longest; terminals never count.
    func testMostUrgentAgentPrefersBlockedThenLongestWaiting() {
        let now = Date()
        let done = pane(.done)
        let failed = pane(.error)
        let newer = pane(.blocked, since: now)
        let older = pane(.blocked, since: now.addingTimeInterval(-60))
        let terminal = pane(.blocked, agent: false, since: now.addingTimeInterval(-600))
        let cards = [card(.attention, rows: [done, terminal]), card(.error, rows: [failed]), card(.attention, rows: [newer, older])]
        XCTAssertEqual(ServerModel.mostUrgent(cards)?.pane.id, older.id)
        XCTAssertEqual(ServerModel.mostUrgent(Array(cards.prefix(2)))?.pane.id, failed.id)
        XCTAssertEqual(ServerModel.mostUrgent([cards[0]])?.pane.id, done.id)
        XCTAssertNil(ServerModel.mostUrgent([card(.working, rows: [pane(.working), pane(.idle)])]))
    }

    // MARK: Agent choice

    func testAgentChoicesAreTheMacsEnabledProviders() {
        let custom = AgentProviderConfig(id: "work", kind: .claude, name: "Claude (Work)")
        let off = AgentProviderConfig(id: "codex", kind: .codex, enabled: false)
        let state = AgentProvidersState(settings: AgentProviderSettings(providers: [.builtIn(.claude), custom, off]))
        XCTAssertEqual(ServerModel.agentChoices(state).map(\.id), ["claude", "work"])
        // Before the Mac answers: its built-in kinds that start turned on.
        let unknown = ServerModel.agentChoices(nil)
        XCTAssertFalse(unknown.isEmpty)
        XCTAssertTrue(unknown.allSatisfy { $0.isBuiltIn && $0.enabled })
    }

    func testAgentChoiceRemembersTheLastProvider() {
        let memory = AgentChoiceMemory(defaults: defaults)
        let claude = AgentProviderConfig.builtIn(.claude)
        let work = AgentProviderConfig(id: "work", kind: .claude, name: "Work")
        let codex = AgentProviderConfig.builtIn(.codex)
        XCTAssertEqual(memory.choice(from: [codex, claude])?.id, "codex")
        XCTAssertNil(memory.kind)
        memory.remember(work)
        XCTAssertEqual(memory.choice(from: [codex, claude, work])?.id, "work")
        XCTAssertEqual(memory.kind, .claude)
        // The account is gone: another of its kind.
        XCTAssertEqual(memory.choice(from: [codex, claude])?.id, "claude")
        XCTAssertNil(memory.choice(from: []))
        // A sheet's agent of another kind starts on that kind's first.
        XCTAssertEqual(memory.choice(from: [codex, claude, work], kind: .agent(.codex))?.id, "codex")
        XCTAssertEqual(memory.choice(from: [codex, claude, work], kind: .agent(.claude))?.id, "work")
        XCTAssertNil(memory.choice(from: [codex, claude, work], kind: .terminal))
    }

    // MARK: Recent repositories

    func testRecentRepositoriesMoveToTheFrontPerMac() {
        let recent = RecentRepositories(defaults: defaults)
        let mac = ServerId(), other = ServerId()
        let app = RepositoryId(), site = RepositoryId(), docs = RepositoryId()
        recent.note(app, on: mac)
        recent.note(docs, on: other)
        recent.note(site, on: mac)
        recent.note(app, on: mac)
        XCTAssertEqual(recent.recent(on: mac), [app, site])
        XCTAssertEqual(recent.recent(on: other), [docs])
        XCTAssertEqual(recent.last, RecentRepositories.Entry(server: mac, repository: app))
        for _ in 0..<RecentRepositories.limit { recent.note(RepositoryId(), on: other) }
        XCTAssertEqual(recent.entries.count, RecentRepositories.limit)
        XCTAssertTrue(recent.recent(on: mac).isEmpty)
    }

    func testRecentRepositoriesListFirstAndHomeStays() {
        let home = RepositoryDescriptor(home: true, directory: ServerPath("/Users/me"), name: "Home")
        let app = RepositoryDescriptor(directory: ServerPath("/app"), name: "app")
        let site = RepositoryDescriptor(directory: ServerPath("/site"), name: "site")
        let ordered = RecentRepositories.ordered([app, site, home], recent: [site.id, RepositoryId(), home.id])
        XCTAssertEqual(ordered.map(\.name), ["site", "app", "Home"])
    }

    // MARK: Repositories

    func testParentFolders() {
        XCTAssertEqual(ServerModel.parentFolder(of: ServerPath("/Users/me/repos/")), ServerPath("/Users/me"))
        XCTAssertEqual(ServerModel.parentFolder(of: ServerPath("/Users")), ServerPath("/"))
        XCTAssertNil(ServerModel.parentFolder(of: ServerPath("/")))
    }

    // MARK: Notifications

    func testOnlyAnUnansweredApprovalIsAnsweredFromANotification() {
        func snapshot(_ items: [AgentChatItem]) -> AgentChatSnapshot {
            AgentChatSnapshot(session: SessionId(), repository: RepositoryId(), provider: .claude, status: .waiting, revision: 1,
                              items: items)
        }
        let answered = AgentChatItem(id: "old", kind: .approval, text: "Bash", isComplete: true)
        let pending = AgentChatItem(id: "new", kind: .approval, text: "Edit", isComplete: false)
        let question = AgentChatItem(id: "q", kind: .approval, text: "AskUserQuestion", isComplete: false,
                                     questionnaire: AgentQuestionnaire(questions: [.init(id: "a", title: "Which?")]))
        XCTAssertEqual(ServerModel.pendingApproval(in: snapshot([answered, pending]))?.id, "new")
        XCTAssertNil(ServerModel.pendingApproval(in: snapshot([answered])))
        XCTAssertNil(ServerModel.pendingApproval(in: snapshot([question])))
    }

    func testNotificationAnswersOnlyTheRequestItNames() throws {
        func snapshot(_ items: [AgentChatItem]) -> AgentChatSnapshot {
            AgentChatSnapshot(session: SessionId(), repository: RepositoryId(), provider: .claude, status: .waiting, revision: 1,
                              items: items)
        }
        let stale = AgentChatItem(id: "seen", kind: .approval, text: "ls", isComplete: true)
        let newer = AgentChatItem(id: "newer", kind: .approval, text: "rm -rf ~", isComplete: false)
        let question = AgentChatItem(id: "q", kind: .approval, text: "Which?", isComplete: false,
                                     questionnaire: AgentQuestionnaire(questions: [.init(id: "a", title: "Which?")]))
        // The request the notification showed was answered; a newer one waits: nothing is allowed.
        for allow in [true, false] {
            XCTAssertThrowsError(try ServerModel.approvalToAnswer(in: snapshot([stale, newer]), requestId: "seen", allow: allow))
            XCTAssertThrowsError(try ServerModel.approvalToAnswer(in: snapshot([newer]), requestId: "unknown", allow: allow))
            XCTAssertThrowsError(try ServerModel.approvalToAnswer(in: snapshot([question]), requestId: "q", allow: allow))
        }
        // Allow without a request id never picks the latest approval.
        XCTAssertThrowsError(try ServerModel.approvalToAnswer(in: snapshot([newer]), requestId: nil, allow: true))
        // The request it names, still waiting, is the one answered.
        XCTAssertEqual(try ServerModel.approvalToAnswer(in: snapshot([stale, newer]), requestId: "newer", allow: true).id, "newer")
        // A denial without one may still stop the waiting agent.
        XCTAssertEqual(try ServerModel.approvalToAnswer(in: snapshot([stale, newer]), requestId: nil, allow: false).id, "newer")
        XCTAssertThrowsError(try ServerModel.approvalToAnswer(in: snapshot([stale]), requestId: nil, allow: false))
    }

    func testNotificationReadsItsRequest() {
        let server = UUID().uuidString, session = UUID().uuidString
        XCTAssertEqual(PendingOpen(userInfo: ["server": server, "session": session, "request": "toolu_1"])?.request, "toolu_1")
        XCTAssertNil(PendingOpen(userInfo: ["server": server, "session": session])?.request)
        XCTAssertNil(PendingOpen(userInfo: ["server": server, "session": session, "request": ""])?.request)
    }

    func testNotificationAnswers() {
        func answer(_ action: String, _ text: String? = nil) -> NotificationAnswer? {
            NotificationAnswer(action: action, text: text, defaultAction: "default", dismissAction: "dismiss")
        }
        XCTAssertEqual(answer(NotificationAnswer.allowAction), .allow)
        XCTAssertEqual(answer(NotificationAnswer.denyAction), .deny)
        XCTAssertEqual(answer(NotificationAnswer.replyAction, "  ship it \n"), .reply("ship it"))
        XCTAssertNil(answer(NotificationAnswer.replyAction, "   "))
        XCTAssertEqual(answer("default"), .open)
        XCTAssertNil(answer("dismiss"))
        let info: [AnyHashable: Any] = ["server": UUID().uuidString, "session": UUID().uuidString, "event": "42"]
        XCTAssertEqual(PendingOpen.event(in: info), 42)
        XCTAssertNotNil(PendingOpen(userInfo: info))
    }

    // MARK: Quick actions

    func testQuickActionsReadBack() {
        let actions: [QuickAction] = [
            .newTerminal,
            .newAgent(provider: "work"),
            .newAgent(provider: nil),
            .newAgentIn(server: ServerId(), repository: RepositoryId(), provider: "claude"),
        ]
        for action in actions {
            XCTAssertEqual(QuickAction(type: "com.hugocxl.tab.\(action.type)", userInfo: action.userInfo), action)
            XCTAssertEqual(QuickAction(type: action.type, userInfo: action.userInfo), action)
        }
        XCTAssertNil(QuickAction(type: "newAgentIn", userInfo: [:]))
        XCTAssertNil(QuickAction(type: "unknown", userInfo: nil))
    }

    func testNoQuickActionsBeforeAMacListsRepositories() {
        let model = AppModel(store: PairedServerStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString), tokens: MemoryVault()), defaults: defaults)
        XCTAssertTrue(model.quickActions(recent: RecentRepositories(defaults: defaults),
                                         memory: AgentChoiceMemory(defaults: defaults)).isEmpty)
    }
}
