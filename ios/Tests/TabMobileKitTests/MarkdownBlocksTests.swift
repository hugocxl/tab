import XCTest
@testable import TabMobileKit

final class MarkdownBlocksTests: XCTestCase {
    func testSplitsFencedCodeFromText() {
        let blocks = MarkdownBlock.parse("Run this:\n\n```swift\nlet a = 1\n```\n\nDone.")
        XCTAssertEqual(blocks, [.text("Run this:"), .code(language: "swift", code: "let a = 1", closed: true), .text("Done.")])
    }

    func testUnclosedFenceRunsToTheEndWhileStreaming() {
        XCTAssertEqual(MarkdownBlock.parse("```\nnpm test\nmore"), [.code(language: nil, code: "npm test\nmore", closed: false)])
    }

    func testIndentedFenceInAListLosesItsIndent() {
        let blocks = MarkdownBlock.parse("1. Step\n   ```sh\n   make\n     nested\n   ```")
        XCTAssertEqual(blocks, [.text("1. Step"), .code(language: "sh", code: "make\n  nested", closed: true)])
    }

    func testTablesKeepAlignmentsAndPadShortRows() {
        let blocks = MarkdownBlock.parse("| Name | Size |\n| :--- | ---: |\n| a | 1 |\n| `x|y` \\| z |\n\nAfter")
        XCTAssertEqual(blocks, [
            .table(MarkdownTable(header: ["Name", "Size"], alignments: [.leading, .trailing],
                                 rows: [["a", "1"], ["`x|y` | z", ""]])),
            .text("After"),
        ])
    }

    func testPipesInProseAreNotATable() {
        XCTAssertEqual(MarkdownBlock.parse("a | b\nnext line"), [.text("a | b\nnext line")])
    }

    func testRulesButNotHeadingUnderlines() {
        XCTAssertEqual(MarkdownBlock.parse("One\n\n---\n\nTwo"), [.text("One"), .rule, .text("Two")])
        XCTAssertEqual(MarkdownBlock.parse("Title\n---"), [.text("Title\n---")])
        XCTAssertEqual(MarkdownBlock.parse("Text\n***"), [.text("Text"), .rule])
    }

    func testQuotesKeepTheirMarkdownWithoutMarkers() {
        XCTAssertEqual(MarkdownBlock.parse("> **Note**\n> second\n\nAfter"), [.quote("**Note**\nsecond"), .text("After")])
    }

    func testDetailsFoldHasSummaryAndBody() {
        let blocks = MarkdownBlock.parse("<details open>\n<summary>Logs</summary>\n\n```\nok\n```\n</details>\nEnd")
        XCTAssertEqual(blocks, [.details(summary: "Logs", body: "```\nok\n```", open: true), .text("End")])
    }

    func testHighlighterFindsCommentsStringsAndKeywords() {
        let code = "let name = \"tab\" // greet"
        let tokens = CodeHighlighter.spans(code, language: "swift").map { ((code as NSString).substring(with: NSRange(location: $0.location, length: $0.length)), $0.token) }
        XCTAssertEqual(tokens.map(\.0), ["let", "\"tab\"", "// greet"])
        XCTAssertEqual(tokens.map(\.1), [.keyword, .string, .comment])
    }

    func testHighlighterTintsDiffLinesButNotFileHeaders() {
        let tokens = CodeHighlighter.spans("--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n same", language: "diff").map(\.token)
        XCTAssertEqual(tokens, [.hunk, .removed, .added])
    }
}
