import XCTest
import TabCore
@testable import TabApp

final class NeedsYouTests: XCTestCase {
    private func entry(_ title: String, _ status: ActivityCardData.PaneRow.Status, since: TimeInterval?) -> NeedsYouEntry {
        NeedsYouEntry(pane: PaneId(), server: .local, session: SessionId(), status: status, icon: .kind(.terminal),
                      title: title, repository: "tab", since: since.map { Date(timeIntervalSince1970: $0) })
    }

    func testBlockedComeFirstThenErrorsThenFinishedLongestWaitingFirst() {
        let ordered = NeedsYouEntry.ordered([
            entry("done-old", .done, since: 1),
            entry("error", .error, since: 50),
            entry("blocked-new", .blocked, since: 20),
            entry("blocked-unknown", .blocked, since: nil),
            entry("blocked-old", .blocked, since: 10),
        ])
        XCTAssertEqual(ordered.map(\.title), ["blocked-old", "blocked-new", "blocked-unknown", "error", "done-old"])
    }
}
