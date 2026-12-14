import TabConnection
import TabProtocol
import XCTest
@testable import TabMobileKit

/// Selecting terminal text: words, handles moving either end, and the rows
/// the last command printed.
final class TerminalSelectionTests: XCTestCase {
    private func point(_ row: Int, _ column: Int) -> TerminalPoint { TerminalPoint(row: row, column: column) }

    func testWordStopsAtSpacesAndBrackets() {
        let characters = Array("ls (src/main.swift) x")
        let word = TerminalSelection.word(in: characters, at: point(0, 6))
        XCTAssertEqual(word.start, point(0, 4))
        XCTAssertEqual(word.end, point(0, 17))
        let space = TerminalSelection.word(in: characters, at: point(0, 2))
        XCTAssertEqual(space.start, space.end)
    }

    func testColumnsRunToTheRowEndBetweenTheEnds() {
        let selection = TerminalSelection(anchor: point(3, 4), head: point(1, 2))
        XCTAssertNil(selection.columns(row: 0))
        XCTAssertEqual(selection.columns(row: 1), 2..<Int.max)
        XCTAssertEqual(selection.columns(row: 2), 0..<Int.max)
        XCTAssertEqual(selection.columns(row: 3), 0..<5)
        XCTAssertNil(selection.columns(row: 4))
    }

    func testMovingAHandleKeepsTheOtherEnd() {
        let selection = TerminalSelection(anchor: point(2, 5), head: point(2, 9))
        let earlier = selection.moving(.start, to: point(1, 0))
        XCTAssertEqual(earlier.start, point(1, 0))
        XCTAssertEqual(earlier.end, point(2, 9))
        let later = selection.moving(.end, to: point(4, 3))
        XCTAssertEqual(later.start, point(2, 5))
        XCTAssertEqual(later.end, point(4, 3))
        // Dragged past the other end, the ends swap.
        let crossed = selection.moving(.start, to: point(3, 0))
        XCTAssertEqual(crossed.start, point(2, 9))
        XCTAssertEqual(crossed.end, point(3, 0))
    }

    func testTextTrimsEachLineAndJoinsRows() {
        let rows: [[Character]] = [Array("hello world   "), Array("second line "), Array("third")]
        let selection = TerminalSelection(anchor: point(0, 6), head: point(2, 2))
        XCTAssertEqual(selection.text { rows[$0] }, "world\nsecond line\nthi")
    }

    func testWholeRows() {
        let all = TerminalSelection.rows(0...4, columns: 80)
        XCTAssertEqual(all.start, point(0, 0))
        XCTAssertEqual(all.end, point(4, 79))
    }

    func testWideCharactersFillTheirColumns() {
        let runs = [Run(text: "ab", width: 2), Run(text: "漢", width: 2), Run(text: "c", width: 1)]
        XCTAssertEqual(TerminalText.characters(runs), ["a", "b", "漢", " ", "c"])
        XCTAssertEqual(TerminalText.line([Run(text: "hi  ", width: 4)]), "hi")
    }

    func testLastOutputIsBetweenTheLastTwoPromptsWhileIdle() {
        XCTAssertEqual(TerminalText.lastOutput(prompts: [2, 7], cursorRow: 7), 3...6)
        // A command that printed nothing.
        XCTAssertNil(TerminalText.lastOutput(prompts: [6, 7], cursorRow: 7))
        XCTAssertNil(TerminalText.lastOutput(prompts: [7], cursorRow: 7))
        XCTAssertNil(TerminalText.lastOutput(prompts: [], cursorRow: 7))
    }

    func testLastOutputRunsToTheCursorWhileACommandRuns() {
        XCTAssertEqual(TerminalText.lastOutput(prompts: [2, 5], cursorRow: 9), 6...9)
        // Prompts below the cursor belong to output that was cleared.
        XCTAssertEqual(TerminalText.lastOutput(prompts: [2, 12], cursorRow: 4), 3...4)
    }

    func testGridTextOfTheLastOutput() {
        let rows = ["$ ls", "a.txt", "b.txt", "$ "].enumerated().map { index, text in
            Row(index: UInt16(index), runs: [Run(text: text, width: UInt16(text.count))])
        }
        let snapshot = AttachSnapshot(channel: ChannelId(1), size: Size(cols: 20, rows: 4), rows: rows,
                                      cursor: Cursor(row: 3, col: 2), directory: "/tmp", prompts: [0, 3])
        let grid = RunGrid(snapshot: snapshot)
        XCTAssertEqual(grid.cursorContentRow, 3)
        XCTAssertEqual(grid.lastOutputText, "a.txt\nb.txt")
        XCTAssertEqual(grid.text(rows: 0...3), "$ ls\na.txt\nb.txt\n$")
    }
}

/// Sliding over the cursor key sends arrows along the axis the drag starts on.
final class TerminalCursorDragTests: XCTestCase {
    func testSidewaysDragSendsLeftAndRight() {
        var drag = TerminalCursorDrag(horizontalStep: 10, verticalStep: 20, lockDistance: 5)
        XCTAssertEqual(drag.move(dx: 3, dy: 0), [])
        XCTAssertEqual(drag.move(dx: 22, dy: 0), [.right, .right])
        XCTAssertEqual(drag.move(dx: 6, dy: 0), [.right])
        XCTAssertEqual(drag.move(dx: -31, dy: 0), [.left, .left, .left])
    }

    func testAWobbleNeverSendsUpOrDown() {
        var drag = TerminalCursorDrag(horizontalStep: 10, verticalStep: 20, lockDistance: 5)
        XCTAssertEqual(drag.move(dx: 12, dy: 2), [.right])
        XCTAssertEqual(drag.move(dx: 0, dy: 45), [])
        XCTAssertEqual(drag.move(dx: 10, dy: -45), [.right])
    }

    func testVerticalDragSendsUpAndDownAfterEnding() {
        var drag = TerminalCursorDrag(horizontalStep: 10, verticalStep: 20, lockDistance: 5)
        _ = drag.move(dx: 15, dy: 0)
        drag.end()
        XCTAssertEqual(drag.move(dx: 1, dy: -41), [.up, .up])
        XCTAssertEqual(drag.move(dx: 30, dy: 25), [.down])
    }

    func testAFlickIsCapped() {
        var drag = TerminalCursorDrag(horizontalStep: 1, verticalStep: 1, lockDistance: 1, maxKeys: 5)
        XCTAssertEqual(drag.move(dx: 500, dy: 0).count, 5)
    }

    func testArrowsUseTheServerKeyNames() {
        XCTAssertEqual(TerminalCursorDrag.Arrow.allCases.map(\.key), ["arrow_left", "arrow_right", "arrow_up", "arrow_down"])
    }
}
