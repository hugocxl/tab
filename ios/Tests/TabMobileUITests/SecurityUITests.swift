import UIKit
import XCTest
@testable import TabMobileUI

@MainActor
final class SecurityUITests: XCTestCase {
    func testAgentRepliesLinkOnlyWebMailAndConversations() {
        let text = MarkdownRenderer.render("[a](shortcuts://run) [b](tel://1) [c](file:///etc/hosts) [d](tab://pair?v=1) "
            + "[e](https://example.com) [f](mailto:me@example.com)")
        var links: [String] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            if let url = value as? URL { links.append(url.absoluteString) } else if let string = value as? String { links.append(string) }
        }
        XCTAssertEqual(links, ["https://example.com", "mailto:me@example.com"])
    }

    func testDeepMarkdownNestingStopsAtItsDepth() {
        let view = MarkdownView()
        view.show(String(repeating: ">", count: 50) + " deep\n\n" + String(repeating: "<details open>\n", count: 50) + "x")
        func depth(_ view: UIView) -> Int {
            let own = view is QuoteBlockView || view is DetailsBlockView ? 1 : 0
            return own + (view.subviews.map(depth).max() ?? 0)
        }
        XCTAssertLessThanOrEqual(depth(view), 4)
    }

    func testTerminalClipboardWritesOnlyWhenAllowedAndStayLocal() throws {
        let pasteboard = try XCTUnwrap(UIPasteboard(name: UIPasteboard.Name(UUID().uuidString), create: true))
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        pasteboard.string = "mine"
        XCTAssertFalse(TerminalClipboard.write("evil", allowed: false, to: pasteboard))
        XCTAssertEqual(pasteboard.string, "mine")
        XCTAssertTrue(TerminalClipboard.write("copied", allowed: true, to: pasteboard))
        XCTAssertEqual(pasteboard.string, "copied")
    }

    func testTerminalClipboardIsOffUntilAllowed() throws {
        let suite = "SecurityUITests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(Preferences(defaults: defaults).terminalClipboardWrite)
        Preferences(defaults: defaults).terminalClipboardWrite = true
        XCTAssertTrue(Preferences(defaults: defaults).terminalClipboardWrite)
    }

    func testPrivacyCurtainCoversTheWindowOnce() {
        let window = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 600))
        PrivacyCurtain.cover(window)
        PrivacyCurtain.cover(window)
        XCTAssertEqual(window.subviews.filter { $0.tag == PrivacyCurtain.tag }.count, 1)
        XCTAssertEqual(PrivacyCurtain.curtain(in: window)?.frame, window.bounds)
        PrivacyCurtain.uncover(window)
        XCTAssertNil(PrivacyCurtain.curtain(in: window))
    }
}
