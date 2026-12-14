import Foundation
import TabConnection
import TabProtocol
import XCTest
@testable import TabMobileKit

/// Finding in a terminal's history: paging, stepping and where matches show.
final class TerminalSearchTests: XCTestCase {
    private func match(_ row: UInt64, _ start: UInt16, _ end: UInt16) -> SearchMatch {
        SearchMatch(row: row, start: start, end: end)
    }

    func testEmptyQuerySearchesNothing() {
        var search = TerminalSearch()
        XCTAssertNil(search.restart())
        XCTAssertEqual(search.counter, "")
    }

    func testPagesUntilTheServerHasNoMore() throws {
        var search = TerminalSearch()
        search.query = "error"
        let first = try XCTUnwrap(search.restart())
        XCTAssertNil(first.before)
        XCTAssertEqual(search.counter, "Searching…")
        let page = SearchPage(matches: [match(40, 0, 5)], next: HistoryCursor(30), totalRows: 50, scannedRows: 20)
        let second = try XCTUnwrap(search.receive(first, .success(page)))
        XCTAssertEqual(second.before, HistoryCursor(30))
        XCTAssertEqual(search.counter, "1 of 1…")
        XCTAssertNil(search.receive(second, .success(SearchPage(matches: [match(3, 2, 7)], totalRows: 50, scannedRows: 30))))
        XCTAssertEqual(search.matches.count, 2)
        XCTAssertEqual(search.counter, "1 of 2")
    }

    func testRepliesForAnOlderQueryAreDropped() throws {
        var search = TerminalSearch()
        search.query = "a"
        let old = try XCTUnwrap(search.restart())
        search.query = "ab"
        _ = search.restart()
        XCTAssertNil(search.receive(old, .success(SearchPage(matches: [match(1, 0, 1)], totalRows: 5, scannedRows: 5))))
        XCTAssertTrue(search.matches.isEmpty)
    }

    func testHistoryMovingOnBetweenPagesStartsOverOnce() throws {
        var search = TerminalSearch()
        search.query = "x"
        let first = try XCTUnwrap(search.restart())
        let second = try XCTUnwrap(search.receive(first, .success(
            SearchPage(matches: [match(9, 0, 1)], next: HistoryCursor(5), totalRows: 10, scannedRows: 5))))
        let again = try XCTUnwrap(search.receive(second, .success(SearchPage(matches: [], totalRows: 12, scannedRows: 5))))
        XCTAssertNil(again.before)
        XCTAssertTrue(search.matches.isEmpty)
    }

    func testSteppingWrapsBothWays() throws {
        var search = TerminalSearch()
        search.query = "x"
        let request = try XCTUnwrap(search.restart())
        _ = search.receive(request, .success(SearchPage(matches: [match(9, 0, 1), match(5, 0, 1), match(1, 0, 1)],
                                                        totalRows: 10, scannedRows: 10)))
        XCTAssertEqual(search.currentMatch?.row, 9)
        search.step(older: true)
        XCTAssertEqual(search.currentMatch?.row, 5)
        search.step(older: false)
        search.step(older: false)
        XCTAssertEqual(search.currentMatch?.row, 1)
        search.step(older: true)
        XCTAssertEqual(search.currentMatch?.row, 9)
    }

    func testMarksLandOnTheFetchedRowsOnly() throws {
        var search = TerminalSearch()
        search.query = "ab"
        let request = try XCTUnwrap(search.restart())
        _ = search.receive(request, .success(SearchPage(matches: [match(101, 2, 4), match(101, 6, 8), match(10, 0, 2)],
                                                        totalRows: 100, scannedRows: 100)))
        let history = (0..<5).map { Row(index: 0, runs: [Run(text: "h\($0)", width: 2)]) }
        let snapshot = AttachSnapshot(channel: ChannelId(1), size: Size(cols: 10, rows: 3), rows: [],
                                      cursor: Cursor(), directory: "/tmp", history: history, historyTotal: 100)
        let grid = RunGrid(snapshot: snapshot)
        // Row 101 counts the whole history: the fetched five start at 95, so it is the screen's second row.
        let marks = search.marks(in: grid, contentRow: 6)
        XCTAssertEqual(marks.map(\.columns), [2..<4, 6..<8])
        XCTAssertEqual(marks.map(\.current), [true, false])
        XCTAssertTrue(search.marks(in: grid, contentRow: 0).isEmpty)
    }
}
