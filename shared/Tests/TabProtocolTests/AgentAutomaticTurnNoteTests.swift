import XCTest
@testable import TabProtocol

final class AgentAutomaticTurnNoteTests: XCTestCase {
    private let id = "01c8ce75-8b5f-4199-92df-ab08fb808769"

    private func report(_ text: String) -> AgentChatItem {
        AgentChatItem(kind: .user, text: text, workContext: .init(itemType: AgentChatItem.agentReportType))
    }

    func testAgentReportShowsTheReplyWithoutTheInstructionsForTheAgent() throws {
        let text = "Agent ancient-planet (\(id)), which you started, finished.\n\nIts reply:\n\nDone: the preview is stopped.\n\n- Both worktrees removed."
            + "\n\nRead all of it with `tab agent read \(id) --all`; give it more work with `tab agent send \(id) \"…\"`."
        let note = try XCTUnwrap(AgentAutomaticTurnNote(report(text)))
        XCTAssertEqual(note.title, "Agent ancient-planet finished")
        XCTAssertEqual(note.outcome, .finished)
        XCTAssertEqual(note.body, "Done: the preview is stopped.\n\n- Both worktrees removed.")
        XCTAssertFalse(note.bodyCutShort)
    }

    func testFailedAndWaitingReportsKeepTheReasonButNotTheAdvice() throws {
        let failed = try XCTUnwrap(AgentAutomaticTurnNote(report("Agent calm-river (\(id)), which you started, failed: Usage limit reached\n\nIts reply, cut short:\n\nHalf")))
        XCTAssertEqual(failed.title, "Agent calm-river failed")
        XCTAssertEqual(failed.outcome, .failed)
        XCTAssertEqual(failed.body, "- Usage limit reached\n\nHalf")
        XCTAssertTrue(failed.bodyCutShort)
        let waiting = try XCTUnwrap(AgentAutomaticTurnNote(report("Agent calm-river (\(id)), which you started, is waiting for the user to approve rm -rf build in its pane. You can't answer that for it; tell the user if it holds you up.")))
        XCTAssertEqual(waiting.title, "Agent calm-river is waiting for the user to approve rm -rf build")
        XCTAssertEqual(waiting.outcome, .waiting)
        XCTAssertNil(waiting.body)
    }

    func testThreadReportSplitsDetailsFromFactsAndReply() throws {
        let text = """
        Thread "Docs" (calm-river, \(id)) was stopped before it finished.
        Details: codex/gpt-6 · 1m 4s
        Status note: halfway
        Changed files (2): a.swift, b.swift

        Reply (cut short):

        Wrote the intro.

        Read all of it with `tab agent read \(id) --all`; follow up with `tab agent send \(id) "…"`.
        """
        let note = try XCTUnwrap(AgentAutomaticTurnNote(report(text)))
        XCTAssertEqual(note.title, "Thread “Docs” was stopped before it finished")
        XCTAssertEqual(note.outcome, .stopped)
        XCTAssertEqual(note.details, "codex/gpt-6 · 1m 4s")
        XCTAssertEqual(note.body, "- Status note: halfway\n- Changed files (2): a.swift, b.swift\n\nWrote the intro.")
        XCTAssertTrue(note.bodyCutShort)
    }

    func testGroupReportAndOtherAutomaticTurns() throws {
        let group = try XCTUnwrap(AgentAutomaticTurnNote(report("Thread group \"web\" settled (1/2 finished):\n\n### A (x, \(id)) — codex — finished.\n\nOK")))
        XCTAssertEqual(group.title, "Thread group “web” settled · 1 of 2 finished")
        XCTAssertEqual(group.body, "### A (x, \(id)) — codex — finished.\n\nOK")
        let background = try XCTUnwrap(AgentAutomaticTurnNote(AgentChatItem(kind: .user, text: "Background agent “Wait for tests” finished",
                                                                            workContext: .init(itemType: AgentChatItem.providerTurnType))))
        XCTAssertEqual(background.outcome, .finished)
        XCTAssertNil(background.body)
        let resume = try XCTUnwrap(AgentAutomaticTurnNote(AgentChatItem(kind: .user, text: "Tab's server restarted.",
                                                                        workContext: .init(itemType: AgentChatItem.restartResumeType))))
        XCTAssertEqual(resume.outcome, .resumed)
        XCTAssertNil(AgentAutomaticTurnNote(AgentChatItem(kind: .user, text: "Hi")))
        // Text the parser doesn't know still reads, first line as the title.
        let unknown = try XCTUnwrap(AgentAutomaticTurnNote(report("Something new.\n\nMore")))
        XCTAssertEqual(unknown.title, "Something new")
        XCTAssertEqual(unknown.body, "More")
    }
}
