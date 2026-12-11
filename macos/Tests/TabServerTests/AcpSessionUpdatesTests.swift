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

    func testUpdateStepsFillsThePlanWithoutAToolRow() throws {
        let (updates, recorder) = updates()
        try receive(updates, #"{"sessionUpdate":"tool_call","toolCallId":"s1","title":"Run update_steps","kind":"other","status":"in_progress","rawInput":{"steps":[{"title":"Read the code","status":"done"},{"title":"Fix the bug","status":"in_progress"},{"title":"Test"}]}}"#)
        try receive(updates, #"{"sessionUpdate":"tool_call_update","toolCallId":"s1","status":"completed"}"#)
        XCTAssertNil(recorder.transcript["acp-tool:s1"], "the checklist call has no tool row")
        let plan = try XCTUnwrap(recorder.transcript.values.first { $0.workContext?.itemType == "todo_list" })
        XCTAssertTrue(plan.id.hasPrefix("turn-plan:"))
        let steps = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data((plan.detail ?? "").utf8)) as? [String: Any])?["steps"] as? [[String: String]])
        XCTAssertEqual(steps.map { $0["status"] }, ["completed", "running", "pending"])
        XCTAssertEqual(steps.map { $0["text"] }, ["Read the code", "Fix the bug", "Test"])
    }

    func testAnUpdateForARunningToolDoesNotSplitTheMessage() throws {
        let (updates, recorder) = updates()
        try receive(updates, #"{"sessionUpdate":"tool_call","toolCallId":"r1","title":"npm test","kind":"execute","status":"in_progress","rawInput":{"CommandLine":"npm test","IsDaemon":true}}"#)
        try receive(updates, #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"```swift\nlet a"}}"#)
        try receive(updates, #"{"sessionUpdate":"tool_call_update","toolCallId":"r1","status":"completed"}"#)
        try receive(updates, #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":" = 1\n```"}}"#)
        XCTAssertEqual(recorder.transcript.values.filter { $0.kind == .assistant }.map(\.text), ["```swift\nlet a = 1\n```"])
        try receive(updates, #"{"sessionUpdate":"tool_call","toolCallId":"r2","title":"ls","kind":"execute","status":"in_progress","rawInput":{"CommandLine":"ls","IsDaemon":true}}"#)
        try receive(updates, #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Next."}}"#)
        XCTAssertEqual(recorder.transcript.values.filter { $0.kind == .assistant }.count, 2, "a new tool still separates messages")
    }

    func testCallMCPToolShowsTheToolItCallsAndDoesNotHoldTheTurn() throws {
        let (updates, recorder) = updates()
        try receive(updates, #"{"sessionUpdate":"tool_call","toolCallId":"m1","title":"MCP Tool get_issue","kind":"execute","status":"in_progress","rawInput":{"ServerName":"linear","ToolName":"get_issue","Arguments":{"id":"TAB-1"}}}"#)
        XCTAssertFalse(updates.holdsTurn, "an MCP call isn't a command left running")
        try receive(updates, #"{"sessionUpdate":"tool_call_update","toolCallId":"m1","kind":"execute","status":"completed","content":[{"type":"content","content":{"type":"text","text":"Fix the crash"}}]}"#)
        let item = try XCTUnwrap(recorder.transcript["acp-tool:m1"])
        XCTAssertEqual(item.text, "linear.get_issue")
        XCTAssertEqual(item.tool?.presentation, .dynamicTool)
        XCTAssertEqual(item.tool?.input, #"{"id":"TAB-1"}"#)
        XCTAssertEqual(item.tool?.status, .completed)
    }

    func testAntigravityWebSearchListsTheSourcesItCites() throws {
        let (updates, recorder) = updates()
        try receive(updates, #"{"sessionUpdate":"tool_call","toolCallId":"w1","title":"Running search_web","kind":"search","status":"in_progress","rawInput":{"query":"swift 7 release"}}"#)
        try receive(updates, #"{"sessionUpdate":"tool_call_update","toolCallId":"w1","status":"completed","rawOutput":"Sources:\n<https://example.com/a>.\n(https://example.com/b_(c))"}"#)
        let item = try XCTUnwrap(recorder.transcript["acp-tool:w1"])
        XCTAssertEqual(item.text, "Web search")
        XCTAssertEqual(item.tool?.presentation, .webSearch)
        XCTAssertEqual(item.tool?.searchPatterns, ["swift 7 release"])
        XCTAssertEqual(item.tool?.webResults?.map(\.url), ["https://example.com/a", "https://example.com/b_(c)"])
    }

    func testClientTerminalOutputStreamsIntoEmbeddedToolCall() async throws {
        let queue = DispatchQueue(label: "test.acp.terminals")
        let terminals = AcpClientTerminals(directory: FileManager.default.temporaryDirectory.path,
                                           environment: ProcessInfo.processInfo.environment,
                                           callbackQueue: queue)
        let (updates, recorder) = updates()
        updates.clientTerminalOutput = { id in terminals.snapshot(session: "s1", terminal: id)?.output }
        terminals.onOutput = { _, id in updates.refreshTerminalTools(id) }

        let terminalID = try terminals.create(session: "s1", command: "/bin/sh",
                                              args: ["-c", "echo first; sleep 0.2; echo second"],
                                              env: [], cwd: nil, outputByteLimit: nil)
        try receive(updates, #"{"sessionUpdate":"tool_call","toolCallId":"t1","title":"Run shell","kind":"execute","status":"in_progress","content":[{"type":"terminal","terminalId":"\#(terminalID)"}]}"#)

        let deadline = Date().addingTimeInterval(5)
        while !(recorder.transcript["acp-tool:t1"]?.tool?.output?.contains("second") ?? false), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let output = recorder.transcript["acp-tool:t1"]?.tool?.output ?? ""
        XCTAssertTrue(output.contains("first"), "expected streamed output, got \(output)")
        XCTAssertTrue(output.contains("second"), "expected full streamed output, got \(output)")
        terminals.disposeAll()
    }

    func testProviderEnvironmentSetsPythonUnbufferedForCustomAcpAgents() {
        let custom = AgentProviderConfig(id: "custom-acp", kind: .acp, name: "Custom ACP", executable: "/usr/bin/python3")
        let env = AgentProviderLaunch.environment(custom, base: [:])
        XCTAssertEqual(env["PYTHONUNBUFFERED"], "1")
    }
}
