import TabProtocol
import XCTest
@testable import TabServer

final class ProjectThreadLatestTests: XCTestCase {
    private func item(_ kind: AgentChatItem.Kind, _ text: String, tool: AgentToolActivity? = nil, complete: Bool = true) -> AgentChatItem {
        AgentChatItem(id: UUID().uuidString, kind: kind, text: text, isComplete: complete, tool: tool)
    }

    private func latest(_ status: AgentChatStatus, _ items: [AgentChatItem]) -> String? {
        var snapshot = AgentChatSnapshot(session: SessionId(), repository: RepositoryId(), provider: .claude)
        snapshot.status = status
        snapshot.items = items
        return Server.thread(snapshot).latest
    }

    func testLatestIsTheStepWhileWorkingAndTheReplyAtRest() {
        let read = AgentToolActivity(name: "Read", category: .read, input: #"{"file_path":"/repo/Sources/Pane.swift"}"#)
        let test = AgentToolActivity(name: "Bash", category: .command, input: #"{"command":"swift test"}"#)
        let prompt = item(.user, "Fix it")
        XCTAssertEqual(latest(.working, [prompt, item(.tool, "Read", tool: read, complete: false)]), "Reading Pane.swift")
        XCTAssertEqual(latest(.working, [prompt, item(.tool, "Bash", tool: test, complete: false), item(.tool, "Read", tool: read)]),
                       "Running swift test", "a step still running outranks a newer finished one")
        XCTAssertEqual(latest(.working, [prompt, item(.tool, "Read", tool: read), item(.assistant, "Now the **tests**.")]), "Now the tests.")
        XCTAssertNil(latest(.working, [item(.assistant, "Old reply"), prompt]), "an earlier turn's reply isn't what it does now")
        XCTAssertEqual(latest(.idle, [prompt, item(.assistant, "\n## Fixed the pane\nDetails")]), "Fixed the pane")
    }
}
