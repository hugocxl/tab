import TabCommon
import TabProtocol
import XCTest
@testable import TabMobileKit

/// A pane's mark follows the desktop sidebar's rules: its agent's logo, its
/// command's brand or tool, its file's type, else its kind's glyph.
final class CardPaneIconTests: XCTestCase {
    func testMarksHuesAndArtworkMatchTheDesktop() {
        XCTAssertEqual(CardPane.Icon.kind(.terminal).mark, .bash)
        XCTAssertEqual(CardPane.Icon.kind(.browser).hue, .blue)
        XCTAssertEqual(CardPane.Icon.kind(.simulator).artwork, .stroke)

        XCTAssertEqual(CardPane.Icon.agent(.claude).mark, .claude)
        XCTAssertEqual(CardPane.Icon.agent(.claude).hue, .orange)
        XCTAssertEqual(CardPane.Icon.agent(.openCode).mark, .opencode)
        XCTAssertEqual(CardPane.Icon.agent(.unknown("new")).mark, .brain)
        XCTAssertEqual(CardPane.Icon.agent(.codex).artwork, .mark)

        // A brand keeps its hue; a tool's glyph takes the terminal's green.
        XCTAssertEqual(CardPane.Icon.command(.node).hue, .green)
        XCTAssertEqual(CardPane.Icon.command(.python).hue, .blue)
        XCTAssertEqual(CardPane.Icon.command(.wrench).hue, .green)
        XCTAssertEqual(CardPane.Icon.command(.terminal).artwork, .stroke)

        XCTAssertEqual(CardPane.Icon.file("Sources/App.swift").mark, .swift)
        XCTAssertEqual(CardPane.Icon.file("README").mark, .file)
        XCTAssertEqual(CardPane.Icon.file("README").hue, .gray)
        XCTAssertEqual(CardPane.Icon.file("package.json").artwork, .mark)
    }
}
