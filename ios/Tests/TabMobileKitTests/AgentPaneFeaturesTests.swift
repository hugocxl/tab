import TabProtocol
import XCTest
@testable import TabMobileKit

final class AgentPaneFeaturesTests: XCTestCase {
    private let session = SessionId()

    private func item(_ id: String, _ kind: AgentChatItem.Kind = .assistant) -> AgentChatItem {
        AgentChatItem(id: id, kind: kind, text: id)
    }

    private func snapshot(_ ids: [String], omitted: Int, revision: UInt64 = 1) -> AgentChatSnapshot {
        var snapshot = AgentChatSnapshot(session: session, repository: RepositoryId(), provider: .claude, revision: revision,
                                         items: ids.map { item($0) })
        snapshot.omittedItems = omitted
        return snapshot
    }

    // MARK: Earlier messages

    func testEarlierPagesLoadAboveTheRetainedWindow() {
        var timeline = AgentEarlierTimeline()
        let first = timeline.observe(snapshot(["c", "d"], omitted: 2))
        XCTAssertEqual(first.items.map(\.id), ["c", "d"])
        XCTAssertEqual(timeline.hidden, 2)
        XCTAssertTrue(timeline.accept(AgentEarlierItems(items: [item("b")], start: 1, total: 2), before: nil, resetID: nil))
        XCTAssertEqual(timeline.hidden, 1)
        XCTAssertEqual(timeline.observe(snapshot(["c", "d"], omitted: 2, revision: 2)).items.map(\.id), ["b", "c", "d"])
        // A page for another cursor doesn't continue what's loaded.
        XCTAssertFalse(timeline.accept(AgentEarlierItems(items: [item("x")], start: 0, total: 2), before: nil, resetID: nil))
        XCTAssertTrue(timeline.accept(AgentEarlierItems(items: [item("a")], start: 0, total: 2), before: 1, resetID: nil))
        XCTAssertFalse(timeline.canLoadMore)
    }

    /// Messages the server trims after the reader loaded earlier ones stay where they were.
    func testTrimmedMessagesStayOnceEarlierOnesLoaded() {
        var timeline = AgentEarlierTimeline()
        _ = timeline.observe(snapshot(["b", "c"], omitted: 1))
        timeline.accept(AgentEarlierItems(items: [item("a")], start: 0, total: 1), before: nil, resetID: nil)
        let next = timeline.observe(snapshot(["c", "d"], omitted: 2, revision: 2))
        XCTAssertEqual(next.items.map(\.id), ["a", "b", "c", "d"])
    }

    /// More trimmed than the timeline saw leaves a hole: the loaded pages go.
    func testAGapDropsTheLoadedPages() {
        var timeline = AgentEarlierTimeline()
        _ = timeline.observe(snapshot(["b", "c"], omitted: 1))
        timeline.accept(AgentEarlierItems(items: [item("a")], start: 0, total: 1), before: nil, resetID: nil)
        let next = timeline.observe(snapshot(["f", "g"], omitted: 5, revision: 2))
        XCTAssertEqual(next.items.map(\.id), ["f", "g"])
        XCTAssertEqual(timeline.hidden, 5)
    }

    func testTranscriptOffersEarlierMessagesFirst() {
        let rows = AgentTranscript.rows(snapshot(["a"], omitted: 3), expanded: [], earlierHidden: 3)
        XCTAssertEqual(rows.map(\.id), ["earlier", "a"])
    }

    // MARK: Thread links

    func testThreadLinksParseWithOrWithoutTheirRepository() throws {
        let other = SessionId(), repository = RepositoryId()
        let full = try XCTUnwrap(AgentThreadLink("tab-thread://\(repository)/\(other)"))
        XCTAssertEqual(full, AgentThreadLink(session: other, repository: repository))
        XCTAssertEqual(AgentThreadLink("tab-thread://\(other)")?.session, other)
        XCTAssertNil(AgentThreadLink("https://example.com"))
        XCTAssertNil(AgentThreadLink("tab-thread://\(other)?x=1"))
        XCTAssertEqual(full.chipTitle(label: "@Fix the build"), "Fix the build")
        XCTAssertTrue(full.chipTitle(label: nil).hasPrefix("Conversation "))
        XCTAssertEqual(full.markdown(title: "a_b"), "[@a\\_b](\(full.href))")
    }

    // MARK: Composer suggestions

    func testTriggersAreTheTokenBeforeTheCaret() {
        let text = "look at @Sour"
        let trigger = AgentComposerTrigger.parse(text: text, selection: NSRange(location: (text as NSString).length, length: 0))
        XCTAssertEqual(trigger?.kind, .mention)
        XCTAssertEqual(trigger?.query, "Sour")
        XCTAssertEqual(trigger?.range, NSRange(location: 8, length: 5))
        // A command only opens the message, and code isn't searched.
        XCTAssertNil(AgentComposerTrigger.parse(text: "run /help", selection: NSRange(location: 9, length: 0)))
        XCTAssertEqual(AgentComposerTrigger.parse(text: "/he", selection: NSRange(location: 3, length: 0))?.kind, .command)
        XCTAssertNil(AgentComposerTrigger.parse(text: "`@x", selection: NSRange(location: 3, length: 0)))
    }

    func testCommandsMatchByPrefixFirstAndLeaveOutUnavailableOnes() {
        let descriptors = [AgentCommandDescriptor(name: "review", description: "Review"),
                           AgentCommandDescriptor(name: "compact", description: "Compact"),
                           AgentCommandDescriptor(name: "vim", description: "Vim")]
        let found = AgentComposerSuggestions.commands("c", descriptors: descriptors, names: ["clear-cache"], skills: [])
        XCTAssertEqual(found.map(\.insertion), ["/compact ", "/clear-cache "])
        XCTAssertFalse(AgentComposerSuggestions.commands("", descriptors: descriptors, names: [], skills: [])
            .contains { $0.id == "/vim" })
    }

    func testFilesMatchByNameBeforePath() {
        let found = AgentComposerSuggestions.files("view", paths: ["Sources/ViewModel.swift", "docs/overview/readme.md", "a b/View.swift"])
        XCTAssertEqual(found.map(\.insertion), ["@\"a b/View.swift\" ", "@Sources/ViewModel.swift ", "@docs/overview/readme.md "])
    }

    // MARK: Context and rewind

    func testContextMeterSaysNoPercentageWithoutACapacity() {
        XCTAssertEqual(AgentContextMeter(AgentContextUsage(usedTokens: 50_000, contextWindow: 200_000))?.shortLabel, "25%")
        XCTAssertNil(AgentContextMeter(AgentContextUsage(usedTokens: 5_000))?.fraction)
        XCTAssertEqual(AgentContextMeter(AgentContextUsage(usedTokens: 5_000))?.shortLabel, "5k")
        XCTAssertNil(AgentContextMeter(nil))
    }

    func testEditFromHereNeedsARewindableTurnAndAFreeAgent() {
        let message = AgentChatItem(id: "u", kind: .user, text: "go")
        var turn = AgentChatTurn(userItemID: "u", startedAt: Date(), completedAt: Date(), status: .idle, outcome: .completed)
        var conversation = AgentChatSnapshot(session: session, repository: RepositoryId(), provider: .claude, revision: 1,
                                             items: [message])
        conversation.turns = [turn]
        XCTAssertNotNil(AgentRewindAvailability.reason(conversation, item: message))
        turn.rewindable = true
        conversation.turns = [turn]
        XCTAssertNil(AgentRewindAvailability.reason(conversation, item: message))
        conversation.status = .working
        XCTAssertNotNil(AgentRewindAvailability.reason(conversation, item: message))
        XCTAssertFalse(AgentRewindAvailability.canRestoreFiles([turn]))
    }

    // MARK: Approvals

    func testAlwaysAllowIsOfferedOnlyWhereClaudeCanGrantIt() {
        var pending = AgentChatItem(id: "a", kind: .approval, text: "Bash", isComplete: false)
        XCTAssertNil(AgentApprovalAlways.title(pending, provider: .claude))
        pending.grant = .command("npm test")
        XCTAssertEqual(AgentApprovalAlways.title(pending, provider: .claude), "Always Allow the command “npm test”")
        XCTAssertNil(AgentApprovalAlways.title(pending, provider: .codex))
        pending.isComplete = true
        XCTAssertNil(AgentApprovalAlways.title(pending, provider: .claude))
    }
}
