import AppKit
import XCTest
import TabProtocol
@testable import TabApp
@testable import TabDiffPlugin

final class DiffDocumentTests: XCTestCase {
    private func rows(_ kinds: [GitDiffKind]) -> [GitDiffRow] {
        kinds.map { GitDiffRow(kind: $0, text: "") }
    }

    func testContextAndAdditionPaintSourceSegmentsInBothModes() {
        let cases: [(GitDiffKind, String, String?, String?)] = [
            (.context, " context", "context", "context"),
            (.addition, "+added", nil, "added"),
        ]
        for (kind, text, oldText, newText) in cases {
            let row = GitDiffRow(kind: kind, oldLineNumber: oldText.map { _ in 59 }, newLineNumber: 60,
                                 oldText: oldText, newText: newText, text: text)
            for unified in [true, false] {
                let source = DiffDocument.segments(row, old: false, unified: unified, numberColumns: 3).last!
                XCTAssertEqual(source.text, newText)
                XCTAssertEqual(source.column, unified ? 8 : 5)
            }
            var fallback = row
            fallback.oldText = nil
            fallback.newText = nil
            XCTAssertEqual(DiffDocument.segments(fallback, old: false, unified: true, numberColumns: 3).last?.text, newText)
        }
    }

    func testLineNumbersAreRightAlignedAndDim() {
        let row = GitDiffRow(kind: .deletion, oldLineNumber: 7, newLineNumber: nil, oldText: "gone", text: "-gone")
        let segments = DiffDocument.segments(row, old: true, unified: true, numberColumns: 3)
        XCTAssertEqual(segments[0], DiffDocument.Segment(column: 1, text: "7", dim: true))
        XCTAssertEqual(segments[1], DiffDocument.Segment(column: 5, text: "", dim: true))
        XCTAssertEqual(segments[2], DiffDocument.Segment(column: 6, text: "-", dim: false))
        XCTAssertEqual(segments[3].text, "gone")
    }

    func testOnlyVisibleColumnsAreDrawn() {
        let segment = DiffDocument.Segment(column: 10, text: "abcdefghij", dim: false)
        XCTAssertNil(DiffDocument.visible(segment, first: 0, last: 10))
        XCTAssertEqual(DiffDocument.visible(segment, first: 12, last: 15).map { "\($0.column):\($0.text)" }, "12:cde")
        XCTAssertNil(DiffDocument.visible(segment, first: 25, last: 30))
    }

    func testSplitPairsDeletionsWithAdditions() {
        let layout = DiffDocument.splitRows(rows([.hunk, .context, .deletion, .deletion, .addition, .context, .addition]))
        XCTAssertEqual(layout, [
            .init(left: 0, right: 0), .init(left: 1, right: 1),
            .init(left: 2, right: 4), .init(left: 3, right: nil),
            .init(left: 5, right: 5), .init(left: nil, right: 6),
        ])
    }

    func testSingleHunkHeaderIsHiddenButSeveralStay() {
        XCTAssertEqual(DiffDocument(GitDiff(rows: rows([.hunk, .context, .addition]))).rows.count, 2)
        XCTAssertEqual(DiffDocument(GitDiff(rows: rows([.hunk, .context, .hunk, .addition]))).rows.count, 4)
    }

    func testNumberColumnsFitTheLargestLineNumber() {
        let diff = GitDiff(rows: [
            GitDiffRow(kind: .context, oldLineNumber: 998, newLineNumber: 1002, oldText: "a\tb", newText: "a\tb", text: " a\tb"),
        ])
        let document = DiffDocument(diff)
        XCTAssertEqual(document.numberColumns, 5)
        XCTAssertEqual(document.maxColumns, 6)
        XCTAssertEqual(document.totalColumns(split: false), 6 + 10 + 2)
    }

    func testEachSideIsHighlightedAsItsOwnFile() {
        let rows = [
            GitDiffRow(kind: .context, oldLineNumber: 1, newLineNumber: 1, oldText: "let a = 1", newText: "let a = 1", text: " let a = 1"),
            GitDiffRow(kind: .deletion, oldLineNumber: 2, oldText: "/* open", text: "-/* open"),
            GitDiffRow(kind: .addition, newLineNumber: 2, newText: "let b = 2", text: "+let b = 2"),
            GitDiffRow(kind: .context, oldLineNumber: 3, newLineNumber: 3, oldText: "x */ var", newText: "x */ var", text: " x */ var"),
        ]
        let document = DiffDocument(GitDiff(rows: rows), language: .swift)
        XCTAssertEqual(document.runs(0, old: false).first, DiffDocument.Run(length: 3, kind: .keyword))
        XCTAssertEqual(document.runs(1, old: false), [])
        XCTAssertEqual(document.runs(2, old: true), [])
        // The old side's comment spans into the next line; the new side has none.
        XCTAssertEqual(document.runs(3, old: true).first, DiffDocument.Run(length: 4, kind: .comment))
        XCTAssertNotEqual(document.runs(3, old: false).first?.kind, .comment)
        XCTAssertEqual(DiffDocument(GitDiff(rows: rows)).runs(0, old: false), [])
    }

    func testRunsCountTabsAsFourSpacesAndSplitVisibleText() {
        let runs = DiffDocument.runs("\tlet x", tokens: [TokenRange(location: 1, length: 3, kind: .keyword)])
        XCTAssertEqual(runs, [DiffDocument.Run(length: 4, kind: nil), DiffDocument.Run(length: 3, kind: .keyword),
                              DiffDocument.Run(length: 2, kind: nil)])
        let pieces = DiffDocument.colored("  let", skip: 2, runs: runs)
        XCTAssertEqual(pieces.map { String($0.text) }, ["  ", "let"])
        XCTAssertEqual(pieces.map(\.kind), [nil, .keyword])
        XCTAssertEqual(DiffDocument.colored("et x", skip: 5, runs: runs).map { String($0.text) }, ["et", " x"])
    }

    @MainActor
    func testPaneShowsTruncationAndRefreshesOnlyWhenVisible() async {
        let host = StubNativeHost()
        let transport = host.transport!
        transport.gitHandler = { _ in .diff(GitDiff(rows: [GitDiffRow(kind: .addition, newLineNumber: 1, newText: "x", text: "+x")], additions: 1, truncated: true)) }
        let pane = DiffPaneController(host: host, path: "a.swift", staged: true)
        pane.loadView()
        pane.refresh()
        await settle { pane.document != nil }
        XCTAssertEqual(pane.document?.diff.truncated, true)
        guard case .diff(let request) = transport.gitRequests.first else { return XCTFail("no diff request") }
        XCTAssertEqual(request, GitDiffRequest(path: "a.swift", staged: true, lineLimit: DiffPaneController.lineLimit, context: 1_000_000))
        pane.gitChanged()
        XCTAssertEqual(transport.gitRequests.count, 1, "a hidden diff waits until it is shown")
        pane.didShow()
        await settle { transport.gitRequests.count == 3 }
        XCTAssertEqual(transport.gitRequests.filter { if case .diff = $0 { return true } else { return false } }.count, 2,
                       "a diff that changed while hidden reads again when shown")
        XCTAssertTrue(transport.gitRequests.contains(.watch), "a shown diff watches its repository")
        XCTAssertTrue(DiffPaneController.existing(repository: host.nativeRepository.id, path: "a.swift", staged: true) === pane)
        XCTAssertNil(DiffPaneController.existing(repository: host.nativeRepository.id, path: "a.swift", staged: false))
    }

    func testPullRequestURLsOpenOnlyWebPages() {
        XCTAssertEqual(SourceControlController.pullRequestURL("https://github.com/o/r/pull/7")?.host, "github.com")
        XCTAssertNotNil(SourceControlController.pullRequestURL("HTTP://git.example.com/pr/1"))
        for url in ["file:///Applications/Calculator.app", "smb://attacker.example/share", "javascript:alert(1)",
                    "https:///no-host", "vnc://host", "x-apple.systempreferences:", "", "github.com/o/r/pull/7"] {
            XCTAssertNil(SourceControlController.pullRequestURL(url), url)
        }
    }
}
