import TabCommon
import TabProtocol
import XCTest
@testable import TabMobileKit

final class PaneSwitcherTests: XCTestCase {
    private func row(_ id: PaneId, _ status: CardPane.Status = .idle) -> CardPane {
        CardPane(id: id, icon: .kind(.terminal), title: "zsh", detail: nil, status: status, workingSince: nil, topic: nil)
    }

    /// A project's coordinator leads the switcher wherever it sits in the
    /// layout; other tabs keep reading order.
    func testCoordinatorComesFirst() {
        let coordinator = SessionId()
        let shell = Pane(content: .terminal(session: nil))
        let thread = Pane(content: .agent(session: SessionId(), provider: .codex))
        let lead = Pane(content: .agent(session: coordinator, provider: .claude))
        var tab = Tab(pane: shell)
        tab.panes += [thread, lead]
        let rows = [row(shell.id), row(thread.id), row(lead.id)]

        XCTAssertEqual(PaneSwitcher.ordered(rows, in: tab, coordinator: coordinator).map(\.id), [lead.id, shell.id, thread.id])
        XCTAssertEqual(PaneSwitcher.ordered(rows, in: tab, coordinator: nil).map(\.id), rows.map(\.id))
        XCTAssertEqual(PaneSwitcher.ordered(rows, in: tab, coordinator: SessionId()).map(\.id), rows.map(\.id))
    }

    /// Swipes stop at the ends; the keyboard's next and previous go round.
    func testNeighbors() {
        let ids = [PaneId(), PaneId(), PaneId()]
        XCTAssertEqual(PaneSwitcher.neighbor(of: ids[0], in: ids, offset: 1, wraps: false), ids[1])
        XCTAssertNil(PaneSwitcher.neighbor(of: ids[0], in: ids, offset: -1, wraps: false))
        XCTAssertNil(PaneSwitcher.neighbor(of: ids[2], in: ids, offset: 1, wraps: false))
        XCTAssertEqual(PaneSwitcher.neighbor(of: ids[2], in: ids, offset: 1, wraps: true), ids[0])
        XCTAssertEqual(PaneSwitcher.neighbor(of: ids[0], in: ids, offset: -1, wraps: true), ids[2])
        XCTAssertNil(PaneSwitcher.neighbor(of: ids[0], in: [ids[0]], offset: 1, wraps: false))
        XCTAssertNil(PaneSwitcher.neighbor(of: nil, in: [], offset: 1, wraps: true))
    }

    /// The switcher's and menus' words for each status; idle says nothing.
    func testStatusNames() {
        XCTAssertNil(CardPane.Status.idle.spokenName)
        XCTAssertEqual(CardPane.Status.working.spokenName, "Working")
        XCTAssertEqual(CardPane.Status.progress(40).spokenName, "Working, 40%")
        XCTAssertEqual(CardPane.Status.blocked.spokenName, "Waiting for you")
        XCTAssertEqual(CardPane.Status.done.spokenName, "Done")
        XCTAssertEqual(CardPane.Status.error.spokenName, "Error")
    }
}

final class PaneViewersTests: XCTestCase {
    /// A Mac's own pages are told apart from the web's, and reach the Mac
    /// through its name on the network.
    func testBrowserAddresses() throws {
        let local = try XCTUnwrap(BrowserAddress("http://localhost:5173/app?x=1"))
        XCTAssertTrue(local.isOnMac)
        XCTAssertEqual(local.port, 5173)
        XCTAssertEqual(local.onHost("mac-mini.local")?.absoluteString, "http://mac-mini.local:5173/app?x=1")
        XCTAssertEqual(local.display, "localhost:5173/app?x=1")

        XCTAssertTrue(try XCTUnwrap(BrowserAddress("127.0.0.1:3000")).isOnMac)
        XCTAssertTrue(try XCTUnwrap(BrowserAddress("http://app.localhost")).isOnMac)

        let web = try XCTUnwrap(BrowserAddress("https://example.com/"))
        XCTAssertFalse(web.isOnMac)
        XCTAssertEqual(web.port, 443)
        XCTAssertEqual(web.display, "example.com")
        XCTAssertEqual(try XCTUnwrap(BrowserAddress("example.com")).url.absoluteString, "http://example.com")

        XCTAssertNil(BrowserAddress(nil))
        XCTAssertNil(BrowserAddress("  "))
    }

    func testLanguages() {
        XCTAssertEqual(PaneViewers.language(forPath: "Sources/App.Swift"), "swift")
        XCTAssertEqual(PaneViewers.language(forPath: "Makefile"), "makefile")
        XCTAssertEqual(PaneViewers.language(forPath: "docker/Dockerfile"), "dockerfile")
        XCTAssertNil(PaneViewers.language(forPath: "LICENSE"))
    }
}
