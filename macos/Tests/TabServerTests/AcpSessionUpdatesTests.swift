import Foundation
import TabProtocol
import XCTest
@testable import TabServer

/// ACP `session/update`s as Antigravity sends them, turned into transcript items.
final class AcpSessionUpdatesTests: XCTestCase {
    private func updates() -> (AcpSessionUpdates, AgentRuntimeRecorder) {
        let recorder = AgentRuntimeRecorder()
        let updates = AcpSessionUpdates(onEvent: { recorder.receive($0) })
        updates.beginTurn()
        return (updates, recorder)
    }

    private func receive(_ updates: AcpSessionUpdates, _ json: String) throws {
        let update = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        updates.receive(update)
    }

    func testAFailedEditShowsItsErrorRatherThanThePreviewedDiff() throws {
        let (updates, recorder) = updates()
        try receive(updates, #"{"sessionUpdate":"tool_call","toolCallId":"e1","title":"replace_file_content","kind":"edit","status":"in_progress","rawInput":{"TargetFile":"/tmp/a.swift","TargetContent":"a","ReplacementContent":"b"}}"#)
        XCTAssertEqual(recorder.transcript["acp-tool:e1"]?.tool?.presentation, .fileChange)
        try receive(updates, #"{"sessionUpdate":"tool_call_update","toolCallId":"e1","status":"failed","content":[{"type":"content","content":{"type":"text","text":"target content not found in file"}}]}"#)
        let item = try XCTUnwrap(recorder.transcript["acp-tool:e1"])
        XCTAssertEqual(item.tool?.status, .failed)
        XCTAssertNil(item.tool?.fileChanges)
        XCTAssertNotEqual(item.tool?.presentation, .fileChange)
        XCTAssertEqual(item.detail, "target content not found in file")
    }
}
