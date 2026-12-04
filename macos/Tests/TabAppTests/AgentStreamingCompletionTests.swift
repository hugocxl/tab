import AppKit
import XCTest
@testable import TabApp

@MainActor
final class AgentStreamingCompletionTests: XCTestCase {
    private let theme = AppTheme(systemIsDark: false)

    private func complete(_ text: String) -> String { AgentStreamingCompletion.complete(text) }

    private func rendered(_ text: String) -> NSAttributedString {
        AgentMarkdown.inline(complete(text), theme: theme)
    }

    private func weight(of word: String, in text: NSAttributedString) -> CGFloat {
        let range = (text.string as NSString).range(of: word)
        guard range.location != NSNotFound, let font = text.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont else { return -1 }
        let traits = font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]
        return (traits?[.weight] as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
    }

    private func isItalic(_ word: String, in text: NSAttributedString) -> Bool {
        let range = (text.string as NSString).range(of: word)
        guard range.location != NSNotFound, let font = text.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont else { return false }
        return font.fontDescriptor.symbolicTraits.contains(.italic)
    }

    // MARK: Ambiguous tails

    /// `Here are the steps:\n-` rendered the sentence as a heading until the next character.
    func testAStructurallyAmbiguousLastLineWaitsForTheNextText() {
        let hold = AgentStreamingCompletion.holdingBackAmbiguousTail
        XCTAssertEqual(hold("Here are the steps:\n-"), "Here are the steps:\n")
        XCTAssertEqual(hold("Title\n=="), "Title\n")
        XCTAssertEqual(hold("Intro\n##"), "Intro\n")
        XCTAssertEqual(hold("Intro\n>"), "Intro\n")
        XCTAssertEqual(hold("Steps:\n12."), "Steps:\n")
        XCTAssertEqual(hold("Code:\n``"), "Code:\n")
        XCTAssertEqual(hold("Here are the steps:\n- first"), "Here are the steps:\n- first", "Once it reads as a list item it shows")
        XCTAssertEqual(hold("Title\n---\n"), "Title\n---\n", "A finished line has decided")
        XCTAssertEqual(hold("```swift\nlet a = 1\n-"), "```swift\nlet a = 1\n-", "Code is never structure")
        // A table shows once its separator row arrives.
        XCTAssertEqual(hold("Results:\n| Name | Value |"), "Results:\n")
        XCTAssertEqual(hold("Results:\n| Name | Value |\n| --- "), "Results:\n")
        XCTAssertEqual(hold("Results:\n| Name | Value |\n| --- | --- |\n| a"), "Results:\n| Name | Value |\n| --- | --- |\n| a")
        let response = AgentResponseView(frame: .zero)
        response.isStreaming = true
        response.setContent("Here are the steps:\n-", theme: theme)
        XCTAssertFalse(response.sectionViews.contains { view in
            (view as? AgentResponseProse)?.text.textStorage?.attribute(.agentMarkdownHeading, at: 0, effectiveRange: nil) != nil
        }, "No flash of a heading")
    }

    /// A streaming repair inside a quote stayed after the message finished.
    func testAFinishedMessageRendersNestedContentAsWritten() {
        let response = AgentResponseView(frame: .zero)
        response.isStreaming = true
        let source = "> quoted *emphasis"
        response.setContent(source, theme: theme)
        response.isStreaming = false
        response.setContent(source, theme: theme)
        let texts = response.textViews.map(\.string).joined()
        let fresh = AgentResponseView(frame: .zero)
        fresh.setContent(source, theme: theme)
        XCTAssertEqual(texts, fresh.textViews.map(\.string).joined(), "The finished message renders as if it never streamed")
        XCTAssertEqual(response.textViews.first?.textStorage?.isEqual(to: try! XCTUnwrap(fresh.textViews.first?.textStorage)), true)
    }

    // MARK: Each marker

    func testUnclosedStrongStarRendersBold() {
        XCTAssertEqual(complete("Some **bold"), "Some **bold**")
        let text = rendered("Some **bold")
        XCTAssertEqual(text.string, "Some bold")
        XCTAssertGreaterThan(weight(of: "bold", in: text), weight(of: "Some", in: text))
    }

    func testUnclosedStrongUnderscoreRendersBold() {
        XCTAssertEqual(complete("Some __bold"), "Some __bold__")
        XCTAssertEqual(rendered("Some __bold").string, "Some bold")
    }

    func testUnclosedStarRendersItalic() {
        XCTAssertEqual(complete("an *italic"), "an *italic*")
        let text = rendered("an *italic")
        XCTAssertEqual(text.string, "an italic")
        XCTAssertTrue(isItalic("italic", in: text))
    }

    func testUnclosedUnderscoreRendersItalic() {
        XCTAssertEqual(complete("an _italic"), "an _italic_")
        XCTAssertTrue(isItalic("italic", in: rendered("an _italic")))
    }

    func testUnclosedStrikethroughRendersStruck() {
        XCTAssertEqual(complete("~~gone"), "~~gone~~")
        let text = rendered("now ~~gone")
        XCTAssertEqual(text.string, "now gone")
        let range = (text.string as NSString).range(of: "gone")
        XCTAssertNotNil(text.attribute(.strikethroughStyle, at: range.location, effectiveRange: nil))
    }

    func testUnclosedCodeSpanRendersAsCode() {
        XCTAssertEqual(complete("run `swift build"), "run `swift build`")
        let text = rendered("run `swift build")
        XCTAssertEqual(text.string, "run swift build")
        let range = (text.string as NSString).range(of: "swift")
        XCTAssertNotNil(text.attribute(.agentInlineCodeBackground, at: range.location, effectiveRange: nil))
    }

    func testUnclosedLinkDestinationShowsLabelOnly() {
        XCTAssertEqual(complete("Read [the guide]("), "Read the guide")
        XCTAssertEqual(complete("Read [the guide](https://"), "Read the guide")
        XCTAssertEqual(complete("Read [the guide](docs/gu"), "Read the guide")
        XCTAssertEqual(rendered("Read [the guide](https://exa").string, "Read the guide")
    }

    /// The link icon's room arrived with the closing parenthesis and wrapped the line again.
    func testAWebLinkBeingWrittenKeepsItsIconRoomFromItsHost() {
        XCTAssertEqual(complete("Read [the guide](https://exa"), "Read [the guide](<https://exa>)")
        let partial = AgentMarkdown.inline(complete("Read [the guide](https://exa"), theme: theme)
        let finished = AgentMarkdown.inline("Read [the guide](https://example.com/guide)", theme: theme)
        let location = (partial.string as NSString).range(of: "the").location
        XCTAssertNotNil(partial.attribute(.agentExternalLinkGroup, at: location, effectiveRange: nil))
        XCTAssertEqual(partial.size().width + AgentExternalLinkLayout.additionalWidth(partial),
                       finished.size().width + AgentExternalLinkLayout.additionalWidth(finished), accuracy: 0.5)
    }

    func testUnclosedImageIsHidden() {
        XCTAssertEqual(complete("Look ![a chart](https://x.test/c"), "Look ")
        XCTAssertEqual(complete("Look ![a cha"), "Look ")
    }

    func testUnclosedLinkLabelDropsBracket() {
        XCTAssertEqual(complete("See [the gui"), "See the gui")
    }

    func testDanglingMarkersAreRemoved() {
        XCTAssertEqual(complete("Next **"), "Next ")
        XCTAssertEqual(complete("Next `"), "Next ")
        XCTAssertEqual(complete("Next **  "), "Next **  ", "A marker followed by spaces is literal text")
        XCTAssertEqual(complete("Next *"), "Next ")
    }

    // MARK: Nesting

    func testNestedEmphasisClosesInnermostFirst() {
        XCTAssertEqual(complete("**bold *and italic"), "**bold *and italic***")
        let text = rendered("**bold *and italic")
        XCTAssertEqual(text.string, "bold and italic")
        XCTAssertGreaterThan(weight(of: "italic", in: text), 0)
        XCTAssertTrue(isItalic("italic", in: text))
        XCTAssertFalse(isItalic("bold", in: text))
    }

    func testCodeInsideUnclosedBoldClosesBoth() {
        XCTAssertEqual(complete("**use `make"), "**use `make`**")
    }

    func testEmphasisInsideUnfinishedLinkLabel() {
        XCTAssertEqual(complete("[**bo](http"), "**bo**")
    }

    func testTrailingSpaceBeforeCloserIsTrimmed() {
        XCTAssertEqual(complete("**bold "), "**bold**")
    }

    // MARK: Untouched syntax

    func testClosedSyntaxIsUnchanged() {
        for source in ["**done** and *done* and `done` and [x](https://a.b) and ~~done~~", "plain text", "a_b_c snake_case"] {
            XCTAssertEqual(complete(source), source)
        }
    }

    func testMarkersInsideCodeSpansAreUntouched() {
        XCTAssertEqual(complete("`**not bold` then"), "`**not bold` then")
        XCTAssertEqual(complete("`a * b` and `_x`"), "`a * b` and `_x`")
    }

    func testURLsAndMathAreUntouched() {
        XCTAssertEqual(complete("see https://x.test/_private/a*b"), "see https://x.test/_private/a*b")
        XCTAssertEqual(complete("math $a*b$ done"), "math $a*b$ done")
    }

    func testEscapedMarkersAreLiteral() {
        XCTAssertEqual(complete("\\*not italic"), "\\*not italic")
    }

    func testIntrawordUnderscoreDoesNotOpen() {
        XCTAssertEqual(complete("call my_func"), "call my_func")
    }

    // MARK: Scope

    func testOnlyTheLastBlockIsRepaired() {
        let blocks: [AgentMarkdown.Block] = [.paragraph("first **open"), .code("", "**x\n"), .paragraph("last *open")]
        let repaired = AgentStreamingCompletion.completingLastBlock(blocks)
        XCTAssertEqual(repaired[0], .paragraph("first **open"))
        XCTAssertEqual(repaired[1], .code("", "**x\n"))
        XCTAssertEqual(repaired[2], .paragraph("last *open*"))
        XCTAssertEqual(AgentStreamingCompletion.completingLastBlock([.code("", "`a")]), [.code("", "`a")])
        XCTAssertEqual(AgentStreamingCompletion.completingLastBlock([.heading(2, "A **b")]), [.heading(2, "A **b**")])
    }

    func testStreamingResponseRepairsAndCompletedMessageIsUnchanged() {
        _ = NSApplication.shared
        let source = "Intro paragraph.\n\nNow **bold and [link](https://ex"
        let response = AgentResponseView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        response.isStreaming = true
        response.setContent(source, theme: theme)
        XCTAssertEqual(response.textViews.first?.string, "Intro paragraph.\nNow bold and link")
        // The message completes with the same text: it renders exactly as written.
        response.isStreaming = false
        response.setContent(source, theme: theme)
        XCTAssertEqual(response.textViews.first?.string, "Intro paragraph.\nNow **bold and [link](https://ex")
    }

    func testCompletedMessageNeverTakesRepairPath() {
        _ = NSApplication.shared
        let response = AgentResponseView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        response.setContent("Literal **stars", theme: theme)
        XCTAssertEqual(response.textViews.first?.string, "Literal **stars")
    }

    // MARK: Fences in the streaming tail

    /// A tilde fence's `| a | b |` line was held back as a table header, and a ```` fence
    /// holding a ``` line flipped the fence parity, so code lines vanished mid-stream.
    func testStreamedFencesKeepEveryCodeLineVisibleAndFinishLikeANonstreamedResponse() throws {
        _ = NSApplication.shared
        let source = """
        Table-like code:

        ~~~text
        | a | b |
        | --- |
        ```
        -
        ~~~

        Nested fences:

        ````markdown
        ```swift
        let x = 1
        ```
        | pipe |
        ``
        ````

        - item
          ~~~
          | in a list |
          ~~~

        Done.
        """
        let codeLines = ["| a | b |", "| --- |", "```", "-", "```swift", "let x = 1", "| pipe |", "``", "| in a list |"]
        var prefix = ""
        for character in source {
            prefix.append(character)
            let held = AgentStreamingCompletion.holdingBackAmbiguousTail(prefix)
            let shown = Self.codeText(AgentStreamingCompletion.completingLastBlock(AgentResponseParser.parse(held)))
            // Every code line that has fully arrived is visible as code.
            let arrived = prefix.components(separatedBy: "\n").dropLast().map { $0.trimmingCharacters(in: .whitespaces) }
            for line in codeLines where arrived.contains(line) {
                XCTAssertTrue(shown.contains(line), "“\(line)” disappeared after \(prefix.count) characters:\n\(held)")
            }
        }
        XCTAssertEqual(AgentMarkdownFence.openFence(after: ["~~~", "```", "```"]), AgentMarkdownFence.opening("~~~"),
                       "A backtick run never closes a tilde fence")
        XCTAssertNil(AgentMarkdownFence.openFence(after: ["````", "```", "`````"]), "A longer run closes it")
        XCTAssertNotNil(AgentMarkdownFence.openFence(after: ["````", "``` swift"]), "A run with text after it is code")

        let streamed = AgentResponseView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        streamed.isStreaming = true
        prefix = ""
        for character in source { prefix.append(character); streamed.setContent(prefix, theme: theme) }
        streamed.isStreaming = false
        streamed.setContent(source, theme: theme)
        let fresh = AgentResponseView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        fresh.setContent(source, theme: theme)
        XCTAssertEqual(streamed.textViews.map(\.string), fresh.textViews.map(\.string))
        XCTAssertEqual(streamed.sectionViews.map { String(describing: type(of: $0)) },
                       fresh.sectionViews.map { String(describing: type(of: $0)) })
        XCTAssertEqual(AgentResponseParser.parse(source).filter { if case .code = $0 { return true }; return false }.count, 2,
                       "The two top-level fences parse as code")
    }

    private static func codeText(_ blocks: [AgentMarkdown.Block]) -> String {
        blocks.map { block -> String in
            switch block {
            case .code(_, let text, _): return text
            case .list(_, let text, _, _), .listBlock(_, let text, _, _): return codeText(AgentResponseParser.parse(text))
            default: return ""
            }
        }.joined(separator: "\n")
    }
    // MARK: Flicker

    func testIntrawordStarIsArithmeticNotEmphasis() {
        XCTAssertEqual(complete("so 2*x"), "so 2*x", "No italic x that the finished text lacks")
        XCTAssertEqual(complete("a *word"), "a *word*", "A star before a word still opens")
        XCTAssertEqual(complete("**bold"), "**bold**")
    }

    func testOnlyARecentBracketOnTheLastLineCanBeALink() {
        XCTAssertEqual(complete("Ranges are half-open, [0, n), so the last index is n - 1 and the first index is zero, which is common in many languages"),
                       "Ranges are half-open, [0, n), so the last index is n - 1 and the first index is zero, which is common in many languages")
        XCTAssertEqual(complete("Read [the guide"), "Read the guide", "A label being written still hides its bracket")
        XCTAssertEqual(complete("x [a\nmore text"), "x [a\nmore text", "A bracket on an earlier line was not a link")
    }

    func testATagStillArrivingIsHidden() {
        XCTAssertEqual(complete("Press <b"), "Press ")
        XCTAssertEqual(complete("Text </summ"), "Text ")
        XCTAssertEqual(complete("Link <a href=\"https://exa"), "Link ")
        XCTAssertEqual(complete("if a <b then"), "if a <b then", "A comparison is text")
        XCTAssertEqual(complete("**bold <b"), "**bold**")
    }

    func testDigitsAloneAndFenceOpenersWaitForTheirLine() {
        let hold = AgentStreamingCompletion.holdingBackAmbiguousTail
        XCTAssertEqual(hold("Steps:\n12"), "Steps:\n", "A list number before its `.` arrives")
        XCTAssertEqual(hold("Steps:\n12 apples"), "Steps:\n12 apples")
        XCTAssertEqual(hold("Code:\n```py"), "Code:\n", "The language may still grow: py, pyt, python")
        XCTAssertEqual(hold("Code:\n```python\n"), "Code:\n```python\n")
        XCTAssertEqual(hold("```swift\nlet a = 1\n```"), "```swift\nlet a = 1\n```", "A closing fence is not held")
        XCTAssertEqual(hold("<details>\n<summary>Mo"), "<details>\n", "The summary waits for its closing tag")
        XCTAssertEqual(hold("<details><summary>More</summary>\nBody"), "<details><summary>More</summary>\nBody")
        XCTAssertEqual(hold("Use the <summary> element"), "Use the <summary> element")
    }

    func testStreamingFenceLanguageNeverShowsAPartialName() throws {
        _ = NSApplication.shared
        let response = AgentResponseView(frame: .zero)
        response.isStreaming = true
        var languages: [String] = []
        for prefix in ["Intro\n\n```p", "Intro\n\n```py", "Intro\n\n```pyth", "Intro\n\n```python", "Intro\n\n```python\n", "Intro\n\n```python\nprint(1)"] {
            response.setContent(prefix, theme: theme)
            if let code = response.sectionViews.compactMap({ $0 as? AgentResponseCode }).first { languages.append(code.language == .plain ? "plain" : "\(code.language)") }
        }
        XCTAssertEqual(Set(languages).count, 1, "The block appears once with its whole language: \(languages)")
    }

    // MARK: Nested and tabular repair

    func testLastRichListItemAndTableCellAreRepairedWhileStreaming() throws {
        _ = NSApplication.shared
        let response = AgentResponseView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        response.isStreaming = true
        let step = "1. Install the tool:\n\n   ```sh\n   brew install x\n   ```\n\n   Then **run `x init"
        response.setContent(step, theme: theme)
        let text = response.textViews.map(\.string).joined(separator: "|")
        XCTAssertFalse(text.contains("**"), text)
        XCTAssertFalse(text.contains("`"), text)
        response.isStreaming = false
        response.setContent(step, theme: theme)
        XCTAssertTrue(response.textViews.map(\.string).joined().contains("**run"), "The finished message renders as written")

        let table = AgentStreamingCompletion.completingLastBlock([.table(["A", "B"], [["one", "**tw"], ["thr", ""]], [.left, .left])])
        XCTAssertEqual(table, [.table(["A", "B"], [["one", "**tw"], ["thr", ""]], [.left, .left])], "Only the last row's cell is being written")
        let streamingCell = AgentStreamingCompletion.completingLastBlock([.table(["A", "B"], [["one", "`co"]], [.left, .left])])
        XCTAssertEqual(streamingCell, [.table(["A", "B"], [["one", "`co`"]], [.left, .left])])
    }

    func testRichListItemsAreParsedOncePerChange() {
        _ = NSApplication.shared
        let steps = (1...20).map { "\($0). Step \($0):\n\n    ```sh\n    run \($0)\n    ```\n" }.joined(separator: "\n")
        let response = AgentResponseView(frame: .zero)
        response.isStreaming = true
        response.setContent(steps, theme: theme)
        let initial = response.nestedParses.parseCount
        XCTAssertEqual(initial, 20)
        for token in 1...10 {
            response.setContent(steps + "\nTail" + String(repeating: " more", count: token), theme: theme)
        }
        XCTAssertEqual(response.nestedParses.parseCount, initial, "Unchanged steps are not parsed again on each token")
    }

    // MARK: Tildes

    func testSingleTildeNeverStrikesThrough() {
        for source in ["approx~2x faster vs~3x", "takes ~5 min~ or so", "~/path and ~user~"] {
            let text = AgentMarkdown.inline(source, theme: theme)
            XCTAssertEqual(text.string, source)
            var struck = false
            text.enumerateAttribute(.strikethroughStyle, in: NSRange(location: 0, length: text.length)) { value, _, _ in if value != nil { struck = true } }
            XCTAssertFalse(struck, source)
        }
        let double = AgentMarkdown.inline("a ~~gone~~ b", theme: theme)
        XCTAssertEqual(double.string, "a gone b")
        XCTAssertNotNil(double.attribute(.strikethroughStyle, at: 2, effectiveRange: nil))
        XCTAssertEqual(AgentMarkdown.inline("`a~b` and [x](https://e.com/~u) and <https://e.com/~v>", theme: theme).string,
                       "a~b and x and https://e.com/~v")
    }
}
