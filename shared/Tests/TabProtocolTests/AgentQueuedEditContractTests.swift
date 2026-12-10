import Foundation
import XCTest
@testable import TabProtocol

final class AgentQueuedEditContractTests: XCTestCase {
    func testWholePromptEditRoundTripsAndValidates() throws {
        let session = SessionId(), id = UUID().uuidString
        let added = AgentChatAttachment(name: "Shot.png", mimeType: "image/png", data: Data([1, 2, 3]))
        let request = AgentChatRequest.editQueuedPrompt(session: session, id: id, expectedRevision: 3, edit: .init(
            text: "", settings: .init(model: "m", effort: .high, planMode: true), keptAttachments: ["a"], addedAttachments: [added]))
        try request.validate()
        XCTAssertEqual(try WireJSON.decode(AgentChatRequest.self, from: WireJSON.encode(request)), request)
        // Nothing left to send, a repeated attachment, or a kept ID that collides with an added one.
        for edit in [AgentQueuedEdit(text: "  "), .init(text: "x", keptAttachments: ["a", "a"]),
                     .init(text: "x", keptAttachments: [added.id], addedAttachments: [added]),
                     .init(text: String(repeating: "x", count: 64 * 1024 + 1))] {
            XCTAssertThrowsError(try AgentChatRequest.editQueuedPrompt(session: session, id: id, expectedRevision: 0, edit: edit).validate())
        }
        XCTAssertThrowsError(try AgentChatRequest.editQueuedPrompt(session: session, id: "not-a-uuid", expectedRevision: 0,
                                                                  edit: .init(text: "x")).validate())
    }
}
