import TabProtocol
import XCTest
@testable import TabMobileKit

final class AgentTranscriptTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    private func snapshot(_ items: [AgentChatItem], turns: [AgentChatTurn], status: AgentChatStatus = .idle) -> AgentChatSnapshot {
        var snapshot = AgentChatSnapshot(session: SessionId(), repository: RepositoryId(), provider: .claude, status: status,
                                         revision: 1, items: items)
        snapshot.turns = turns
        return snapshot
    }

    func testFinishedTurnFoldsItsWorkAndKeepsItsAnswer() {
        let user = AgentChatItem(id: "u", kind: .user, text: "fix it")
        let items = [user, AgentChatItem(id: "t1", kind: .tool, text: "Bash"),
                     AgentChatItem(id: "a", kind: .assistant, text: "Looking"),
                     AgentChatItem(id: "t2", kind: .tool, text: "Edit"),
                     AgentChatItem(id: "done", kind: .assistant, text: "Fixed")]
        let turn = AgentChatTurn(userItemID: "u", startedAt: start, completedAt: start.addingTimeInterval(72), status: .idle)
        let rows = AgentTranscript.rows(snapshot(items, turns: [turn]), expanded: [])
        XCTAssertEqual(rows.map(\.id), ["u", "work-u", "done", "end-u"], "what it said between steps folds with them")
        XCTAssertEqual(rows[1], .work(turn: "u", duration: 72, expanded: false))
        XCTAssertEqual(rows.last, .turnEnd(turn: "u", completedAt: start.addingTimeInterval(72), reply: "Fixed"))
    }

    /// A turn stopped mid-step still shows the last thing the agent said.
    func testTurnThatEndsOnAStepKeepsItsLastReply() {
        let items = [AgentChatItem(id: "u", kind: .user, text: "go"), AgentChatItem(id: "a", kind: .assistant, text: "On it"),
                     AgentChatItem(id: "t", kind: .tool, text: "Bash")]
        let turn = AgentChatTurn(userItemID: "u", startedAt: start, completedAt: start.addingTimeInterval(3), status: .idle)
        XCTAssertEqual(AgentTranscript.rows(snapshot(items, turns: [turn]), expanded: []).map(\.id), ["u", "a", "work-u", "end-u"])
    }

    /// Steps in a row read as one line that opens; a lone step needs none.
    func testStepsInARowGatherIntoOneLine() {
        func tool(_ id: String, _ category: AgentToolActivity.Category, running: Bool = false) -> AgentChatItem {
            AgentChatItem(id: id, kind: .tool, text: id, isComplete: !running,
                          tool: AgentToolActivity(name: id, category: category, status: running ? .running : .completed))
        }
        let items = [AgentChatItem(id: "u", kind: .user, text: "go"), tool("r", .read), tool("c", .command),
                     AgentChatItem(id: "a", kind: .assistant, text: "Found it"), tool("e", .edit)]
        let turn = AgentChatTurn(userItemID: "u", startedAt: start)
        let running = snapshot(items, turns: [turn], status: .working)
        let rows = AgentTranscript.rows(running, expanded: [])
        XCTAssertEqual(rows.map(\.id), ["u", "steps-r", "a", "e", "working"])
        guard case .steps(let group) = rows[1] else { return XCTFail("expected a group") }
        XCTAssertEqual(group.title, "Ran 1 command, read 1 file")
        XCTAssertEqual(AgentTranscript.rows(running, expanded: ["steps-r"]).map(\.id), ["u", "steps-r", "r", "c", "a", "e", "working"])
        XCTAssertEqual(AgentTranscript.folds(holding: "c", in: running), ["u", "steps-r"])

        let live = snapshot(items + [tool("swift build", .command, running: true)], turns: [turn], status: .working)
        guard case .steps(let newest) = AgentTranscript.rows(live, expanded: [])[3] else { return XCTFail("expected a group") }
        XCTAssertEqual(newest.title, "Running swift build", "the group the agent works on says what it does now")
    }

    /// A message sent while the agent works joins its turn, which ends once.
    func testMessageThatJoinsATurnFoldsWithIt() {
        let items = [AgentChatItem(id: "u", kind: .user, text: "go"), AgentChatItem(id: "t1", kind: .tool, text: "Bash"),
                     AgentChatItem(id: "u2", kind: .user, text: "also this"), AgentChatItem(id: "t2", kind: .tool, text: "Bash"),
                     AgentChatItem(id: "a", kind: .assistant, text: "Done")]
        let turn = AgentChatTurn(userItemID: "u", startedAt: start, completedAt: start.addingTimeInterval(9), status: .idle)
        let rows = AgentTranscript.rows(snapshot(items, turns: [turn]), expanded: [])
        XCTAssertEqual(rows.map(\.id), ["u", "work-u", "u2", "work-u2", "a", "end-u"])
        XCTAssertEqual(rows[3], .work(turn: "u2", duration: nil, expanded: false), "only the turn's own fold has its time")
    }

    func testFinishedReplyEndsWithItsTimeAndTextToCopy() {
        let items = [AgentChatItem(id: "u", kind: .user, text: "go"), AgentChatItem(id: "a", kind: .assistant, text: "One"),
                     AgentChatItem(id: "b", kind: .assistant, text: "Two"), AgentChatItem(id: "u2", kind: .user, text: "more")]
        let done = start.addingTimeInterval(9)
        let finished = AgentChatTurn(userItemID: "u", startedAt: start, completedAt: done, status: .idle)
        let running = AgentChatTurn(userItemID: "u2", startedAt: done)
        let rows = AgentTranscript.rows(snapshot(items, turns: [finished, running], status: .working), expanded: [])
        XCTAssertEqual(rows.map(\.id), ["u", "a", "b", "end-u", "u2", "working"], "only a finished turn that replied ends")
        XCTAssertEqual(rows[3], .turnEnd(turn: "u", completedAt: done, reply: "One\n\nTwo"))
    }

    func testExpandedTurnShowsItsStepsUnderTheFold() {
        let items = [AgentChatItem(id: "u", kind: .user, text: "go"), AgentChatItem(id: "t1", kind: .tool, text: "Bash")]
        let turn = AgentChatTurn(userItemID: "u", startedAt: start, completedAt: start.addingTimeInterval(5), status: .idle)
        let rows = AgentTranscript.rows(snapshot(items, turns: [turn]), expanded: ["u"])
        XCTAssertEqual(rows.map(\.id), ["u", "work-u", "t1"])
        XCTAssertEqual(rows[1], .work(turn: "u", duration: 5, expanded: true))
    }

    func testRunningTurnStaysOpenAndShowsWorking() {
        let items = [AgentChatItem(id: "u", kind: .user, text: "go"),
                     AgentChatItem(id: "t1", kind: .tool, text: "Bash", isComplete: false)]
        let turn = AgentChatTurn(userItemID: "u", startedAt: start)
        let rows = AgentTranscript.rows(snapshot(items, turns: [turn], status: .working), expanded: [])
        XCTAssertEqual(rows.map(\.id), ["u", "t1", "working"])
        XCTAssertEqual(rows.last, .working(turn: turn))
    }

    /// Time spent waiting for an answer counts neither while waiting nor once
    /// the turn finishes.
    func testWorkingTimeLeavesOutWaitsForTheUser() {
        var turn = AgentChatTurn(userItemID: "u", startedAt: start)
        turn.observe(.waiting, at: start.addingTimeInterval(10))
        XCTAssertEqual(turn.workingTime(at: start.addingTimeInterval(100)), 10)
        turn.observe(.working, at: start.addingTimeInterval(70))
        XCTAssertEqual(turn.workingTime(at: start.addingTimeInterval(75)), 15)
        turn.completedAt = start.addingTimeInterval(80)
        let items = [AgentChatItem(id: "u", kind: .user, text: "go"), AgentChatItem(id: "t1", kind: .tool, text: "Bash")]
        let rows = AgentTranscript.rows(snapshot(items, turns: [turn]), expanded: [])
        XCTAssertEqual(rows[1], .work(turn: "u", duration: 20, expanded: false))
    }

    /// While the agent waits for an answer the working row stays, standing still.
    func testWaitingTurnKeepsItsWorkingRow() {
        var turn = AgentChatTurn(userItemID: "u", startedAt: start)
        turn.observe(.waiting, at: start.addingTimeInterval(5))
        let items = [AgentChatItem(id: "u", kind: .user, text: "go")]
        let rows = AgentTranscript.rows(snapshot(items, turns: [turn], status: .waiting), expanded: [])
        XCTAssertEqual(rows.last, .working(turn: turn))
    }

    func testFinishedTurnEndsWithItsChangedFiles() {
        let checkpoint = AgentTurnCheckpoint(id: UUID().uuidString, files: [.init(path: "a.swift", additions: 3, deletions: 1)],
                                             totalFiles: 1, additions: 3, deletions: 1)
        var first = AgentChatTurn(userItemID: "u1", startedAt: start, completedAt: start.addingTimeInterval(3), status: .idle)
        first.checkpoint = checkpoint
        let second = AgentChatTurn(userItemID: "u2", startedAt: start.addingTimeInterval(5))
        let items = [AgentChatItem(id: "u1", kind: .user, text: "edit"), AgentChatItem(id: "a1", kind: .assistant, text: "Done"),
                     AgentChatItem(id: "u2", kind: .user, text: "more")]
        let rows = AgentTranscript.rows(snapshot(items, turns: [first, second], status: .working), expanded: [])
        XCTAssertEqual(rows.map(\.id), ["u1", "a1", "changes-u1", "end-u1", "u2", "working"])
    }

    func testTurnHoldingAStepIsItsPrompt() {
        let items = [AgentChatItem(id: "u1", kind: .user, text: "a"), AgentChatItem(id: "t1", kind: .tool, text: "Bash"),
                     AgentChatItem(id: "u2", kind: .user, text: "b"), AgentChatItem(id: "t2", kind: .tool, text: "Edit")]
        let snapshot = snapshot(items, turns: [])
        XCTAssertEqual(AgentTranscript.turn(holding: "t2", in: snapshot), "u2")
        XCTAssertEqual(AgentTranscript.turn(holding: "t1", in: snapshot), "u1")
        XCTAssertNil(AgentTranscript.turn(holding: "u1", in: snapshot))
    }

    /// Answered approvals, "Automatically approved" ones above all, would
    /// otherwise fill the transcript between messages.
    func testAnsweredApprovalLeavesTheTranscript() {
        let pending = AgentChatItem(id: "p", kind: .approval, text: "Bash", isComplete: false)
        var answered = pending
        answered.isComplete = true
        answered.text = "Automatically approved"
        let reply = AgentChatItem(id: "a", kind: .assistant, text: "Done")
        XCTAssertEqual(AgentTranscript.rows(snapshot([pending], turns: []), expanded: []).map(\.id), [])
        XCTAssertEqual(AgentTranscript.rows(snapshot([answered, reply], turns: []), expanded: []).map(\.id), ["a"])
    }

    func testErrorsAreNeverFolded() {
        var error = AgentChatItem(id: "e", kind: .tool, text: "Failed")
        error.workContext = AgentChatWorkContext(itemType: "error")
        let items = [AgentChatItem(id: "u", kind: .user, text: "go"), error]
        let turn = AgentChatTurn(userItemID: "u", startedAt: start, completedAt: start, status: .failed)
        let rows = AgentTranscript.rows(snapshot(items, turns: [turn]), expanded: [])
        XCTAssertEqual(rows, [.user(items[0]), .notice(error, isError: true)])
    }

    func testTurnsNobodyTypedShowAsCardsNotTheUsersMessages() throws {
        let report = AgentChatItem(id: "r", kind: .user, text: "Agent calm-river (01c8ce75-8b5f-4199-92df-ab08fb808769), which you started, finished.",
                                   workContext: .init(itemType: AgentChatItem.agentReportType))
        let items = [AgentChatItem(id: "u", kind: .user, text: "go"), report]
        let rows = AgentTranscript.rows(snapshot(items, turns: []), expanded: [])
        XCTAssertEqual(rows.first, .user(items[0]))
        guard case .automaticTurn(_, let note) = try XCTUnwrap(rows.last) else { return XCTFail("Expected a card, got \(rows)") }
        XCTAssertEqual(note.title, "Agent calm-river finished")
    }

    func testPlansShowAsPlanCards() {
        var plan = AgentChatItem(id: "p", kind: .tool, text: "Plan")
        plan.detail = "# Ship it"
        plan.workContext = AgentChatWorkContext(itemType: "proposed_plan", planStatus: "active")
        let items = [AgentChatItem(id: "u", kind: .user, text: "plan"), plan]
        let turn = AgentChatTurn(userItemID: "u", startedAt: start, completedAt: start, status: .idle)
        XCTAssertEqual(AgentTranscript.rows(snapshot(items, turns: [turn]), expanded: []), [.user(items[0]), .plan(plan)])
    }

    func testOnlyEachTurnsLatestTodoListShows() throws {
        func todo(_ id: String, done: Bool) -> AgentChatItem {
            var item = AgentChatItem(id: id, kind: .tool, text: "Todo")
            item.detail = #"{"steps":[{"id":"1","text":"Build","status":"\#(done ? "completed" : "running")"}]}"#
            item.workContext = AgentChatWorkContext(itemType: "todo_list")
            return item
        }
        let items = [AgentChatItem(id: "u1", kind: .user, text: "a"), todo("t1", done: false), todo("t2", done: true),
                     AgentChatItem(id: "u2", kind: .user, text: "b"), todo("t3", done: false)]
        let rows = AgentTranscript.rows(snapshot(items, turns: []), expanded: [])
        XCTAssertEqual(rows.map(\.id), ["u1", "t2", "u2", "t3"])
        guard case .todo(_, let list) = rows[1] else { return XCTFail("expected a todo card") }
        XCTAssertEqual(list.progress, "1 of 1 done")
    }

    func testTodoListThatDoesNotDecodeStaysAToolStep() {
        var broken = AgentChatItem(id: "t", kind: .tool, text: "Todo")
        broken.detail = "not json"
        broken.workContext = AgentChatWorkContext(itemType: "todo_list")
        let rows = AgentTranscript.rows(snapshot([AgentChatItem(id: "u", kind: .user, text: "a"), broken], turns: []), expanded: [])
        XCTAssertEqual(rows.map(\.kind), [0, 2])
    }
}
