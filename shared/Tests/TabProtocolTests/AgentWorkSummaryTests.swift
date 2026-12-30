import XCTest
@testable import TabProtocol

final class AgentWorkSummaryTests: XCTestCase {
    func testActionsCountFilesOnceAndLeadWithEdits() {
        var edit = AgentToolActivity(name: "Edit", category: .edit)
        edit.filePaths = ["a.swift"]
        let actions = AgentWorkSummary.actions([AgentToolActivity(name: "Read", category: .read), edit, edit,
                                                AgentToolActivity(name: "Bash", category: .command)])
        XCTAssertEqual(actions.map(\.category), [.edit, .command, .read])
        XCTAssertEqual(actions.map(\.count), [1, 1, 1], "two edits of one file are one file")
    }

    func testSentenceNamesTheFirstKindsAndCountsTheRest() {
        XCTAssertEqual(AgentWorkSummary.sentence([(.edit, 2), (.command, 1)], naming: 2), "Edited 2 files, ran 1 command")
        XCTAssertEqual(AgentWorkSummary.sentence([(.edit, 2), (.command, 3), (.read, 4), (.search, 1)], naming: 2),
                       "Edited 2 files, ran 3 commands and 5 more")
        XCTAssertEqual(AgentWorkSummary.sentence([(.search, 1)], naming: 2), "Searched once")
        XCTAssertEqual(AgentWorkSummary.sentence([], naming: 2), "")
    }
}
