import Foundation
import TabProtocol
import XCTest
@testable import TabServer

/// Antigravity's records under its app data root, as agy 1.5 writes them, in a temporary folder.
final class AntigravityChildWorkTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-brain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    static func line(_ index: Int, _ type: String, model: String? = nil, extra: [String: Any] = [:]) -> String {
        var object: [String: Any] = ["step_index": index, "source": type == "USER_INPUT" ? "USER_EXPLICIT" : "MODEL", "type": type,
                                     "status": "DONE", "created_at": "2026-12-02T03:10:20Z"]
        if let model { object["model"] = model }
        object.merge(extra) { _, new in new }
        return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    static func writeTranscript(_ lines: [String], root: URL, conversation: String) throws {
        let logs = root.appendingPathComponent("brain/\(conversation)/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(to: logs.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
    }

    func testTheExecutedModelIsTheLatestReplysSinceTheUsersPrompt() throws {
        try Self.writeTranscript([Self.line(0, "USER_INPUT"), Self.line(1, "PLANNER_RESPONSE", model: "gemini-old"),
                                  Self.line(2, "USER_INPUT"), Self.line(3, "PLANNER_RESPONSE", model: "claude-sonnet"),
                                  Self.line(4, "GENERIC"), Self.line(5, "PLANNER_RESPONSE", model: "gemini-4-neon-high")],
                                 root: root, conversation: "c-1")
        XCTAssertEqual(AntigravityTranscript.executedModel(root: root, conversation: "c-1"), "gemini-4-neon-high")
        try Self.writeTranscript([Self.line(0, "PLANNER_RESPONSE", model: "gemini-old"), Self.line(1, "USER_INPUT")], root: root, conversation: "c-2")
        XCTAssertNil(AntigravityTranscript.executedModel(root: root, conversation: "c-2"), "no reply yet to the latest prompt")
    }

    func testRecordsBehindALinkOrABadIDAreNotRead() throws {
        try Self.writeTranscript([Self.line(0, "PLANNER_RESPONSE", model: "m")], root: root, conversation: "real")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("brain/linked"),
                                                   withDestinationURL: root.appendingPathComponent("brain/real"))
        XCTAssertEqual(AntigravityTranscript.executedModel(root: root, conversation: "real"), "m")
        XCTAssertNil(AntigravityTranscript.executedModel(root: root, conversation: "linked"))
        XCTAssertNil(AntigravityTranscript.executedModel(root: root, conversation: "../real"))
    }

    func testATranscriptTailSkipsItsCutFirstLine() throws {
        let lines = (0..<400).map { Self.line($0, "PLANNER_RESPONSE", model: "m\($0)", extra: ["content": String(repeating: "x", count: 900)]) }
        try Self.writeTranscript(lines, root: root, conversation: "long")
        let steps = AntigravityTranscript.steps(root: root, conversation: "long")
        XCTAssertLessThan(steps.count, 400)
        XCTAssertEqual(steps.last?.model, "m399")
        XCTAssertEqual(steps.map(\.index), Array((400 - steps.count)..<400), "every line read is whole")
    }

    // MARK: Children

    static func write(_ object: Any, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    static func system(_ root: URL, _ conversation: String) -> URL {
        root.appendingPathComponent("brain/\(conversation)/.system_generated", isDirectory: true)
    }

    /// The records agy 1.5 writes when `root` starts `child` with the call `callID`.
    static func spawn(_ child: String, of session: String, call callID: String, root: URL, role: String = "Reviewer",
                      tool: String = "invoke_subagent", arguments: [String: Any] = ["Role": "Reviewer", "Prompt": "Review the diff"]) throws {
        try write(["conversationId": child, "subagentDescriptor": ["typeName": "general", "role": role],
                   "state": "SUBAGENT_STATE_ALIVE", "spawnStepIndex": 4],
                  to: system(root, session).appendingPathComponent("subagents/\(child).json"))
        let args = String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)
        try write(["id": "m-launch-\(child)", "sender": session, "recipient": child, "priority": "MESSAGE_PRIORITY_HIGH",
                   "timestamp": "2026-12-08T10:00:00.123456Z", "content": "Review the diff",
                   "sourceMetadata": ["tool": ["conversationId": session, "toolCall": ["id": callID, "name": tool, "argumentsJson": args]],
                                      "conversationId": session]],
                  to: system(root, child).appendingPathComponent("messages/m-launch-\(child).json"))
        try write(["m-launch-\(child)": true], to: system(root, child).appendingPathComponent("messages/read.json"))
    }

    /// `from` writes to `to`'s inbox at `time`.
    static func message(from: String, to: String, root: URL, time: String, about: String? = nil) throws {
        let id = UUID().uuidString.lowercased()
        var source: [String: Any] = [:]
        if let about { source["conversationId"] = about }
        try write(["id": id, "sender": from, "recipient": to, "priority": "MESSAGE_PRIORITY_HIGH", "timestamp": time,
                   "content": "Done.", "sourceMetadata": source],
                  to: system(root, to).appendingPathComponent("messages/\(id).json"))
    }

    private func launch(_ children: AntigravityChildren, call: String = "call_1", title: String = "Running invoke_subagent",
                        input: [String: Any] = ["Role": "Reviewer", "Prompt": "Review the diff"]) {
        XCTAssertTrue(children.note(["sessionUpdate": "tool_call", "toolCallId": call, "title": title, "kind": "other",
                                     "status": "completed", "rawInput": input], itemID: "acp-tool:" + call))
    }

    /// After a restart the runtime never saw the launch calls: children still at work are
    /// adopted from their records, under their launch call's tool item; finished ones aren't.
    func testChildrenStillAtWorkAreAdoptedAfterARestart() throws {
        try Self.spawn("child-1", of: "root-1", call: "call_1", root: root)
        try Self.spawn("child-2", of: "root-1", call: "call_2", root: root, role: "Tester",
                       arguments: ["Role": "Tester", "Prompt": "Test it"])
        try Self.message(from: "system", to: "root-1", root: root, time: "2026-12-08T10:05:00Z", about: "child-2")
        let children = AntigravityChildren()
        XCTAssertTrue(children.adoptDetached(root: root, session: "root-1"))
        let adopted = children.subagents()
        XCTAssertEqual(adopted.map(\.id), ["child-1"], "child-2 reported and wasn't told more since")
        XCTAssertEqual(adopted.first?.toolUseID, "acp-tool:call_1")
        XCTAssertEqual(adopted.first?.description, "Reviewer")
        XCTAssertTrue(children.needsPolling())
        XCTAssertFalse(children.adoptDetached(root: root, session: "root-1"), "adopted once")
    }

    func testAChildWorksUntilItReportsAndAgainOnceTheRootWritesToIt() throws {
        let children = AntigravityChildren()
        launch(children)
        XCTAssertTrue(children.needsPolling(), "a launch waits for its child")
        try Self.spawn("child-1", of: "root-1", call: "call_1", root: root)
        try Self.writeTranscript([Self.line(0, "SYSTEM_MESSAGE", extra: ["content": "Review the diff"]),
                                  Self.line(1, "PLANNER_RESPONSE", model: "gemini-4-neon-high",
                                            extra: ["thinking": "Look at it", "tool_calls": [["name": "run_command", "args": ["CommandLine": "\"git diff\""]]]]),
                                  Self.line(2, "GENERIC", extra: ["content": "Created At: now\n+ a line"])],
                                 root: root, conversation: "child-1")
        var result = children.refresh(root: root, session: "root-1")
        XCTAssertTrue(result.listChanged)
        XCTAssertEqual(result.steps, ["acp-tool:call_1"])
        var agent = try XCTUnwrap(children.subagents().first)
        XCTAssertEqual(agent.id, "child-1")
        XCTAssertEqual(agent.toolUseID, "acp-tool:call_1")
        XCTAssertEqual(agent.description, "Reviewer")
        XCTAssertEqual(agent.agentType, "general · gemini-4-neon-high")
        XCTAssertEqual(agent.status, .running)
        XCTAssertEqual(agent.toolUses, 1)
        let items = try XCTUnwrap(children.items(toolUseID: "acp-tool:call_1"))
        XCTAssertEqual(items.map(\.kind), [.tool, .tool], "its thinking and its command; the launch prompt isn't repeated")
        XCTAssertEqual(items.last?.tool?.input, "git diff")
        XCTAssertEqual(items.last?.tool?.output, "+ a line")
        XCTAssertEqual(items.last?.tool?.status, .completed)

        // The system's idle notice about the child, in the root's inbox, says it is done.
        try Self.message(from: "system", to: "root-1", root: root, time: "2026-12-08T10:05:00Z", about: "child-1")
        result = children.refresh(root: root, session: "root-1")
        agent = try XCTUnwrap(children.subagents().first)
        XCTAssertEqual(agent.status, .completed)
        XCTAssertFalse(children.working)
        XCTAssertFalse(children.needsPolling())

        // The root writes to it after that: it works again.
        try Self.message(from: "root-1", to: "child-1", root: root, time: "2026-12-08T10:06:00Z")
        _ = children.refresh(root: root, session: "root-1")
        XCTAssertEqual(children.subagents().first?.status, .running)

        // A killed child never reports.
        try Self.write(["conversationId": "child-1", "state": "SUBAGENT_STATE_KILLED"],
                       to: Self.system(root, "root-1").appendingPathComponent("subagents/child-1.json"))
        _ = children.refresh(root: root, session: "root-1")
        XCTAssertEqual(children.subagents().first?.status, .stopped)
        XCTAssertTrue(children.clearFinished())
        XCTAssertTrue(children.subagents().isEmpty)
    }

    func testAChildOfAnotherCallOrBehindALinkIsNotTaken() throws {
        let children = AntigravityChildren()
        launch(children)
        try Self.spawn("other", of: "root-1", call: "call_9", root: root)
        _ = children.refresh(root: root, session: "root-1")
        XCTAssertTrue(children.subagents().isEmpty, "a child of a call this runtime never saw")
        XCTAssertFalse(children.note(["toolCallId": "m1", "title": "Running invoke_subagent", "_meta": ["is_mcp_tool_call": true]], itemID: "x"))
        XCTAssertFalse(children.note(["toolCallId": "s1", "title": "Running swarm", "rawInput": ["action": "status"]], itemID: "x"),
                       "only the swarm's add starts workers")
    }

    func testSwarmWorkersFollowTheRoster() throws {
        let children = AntigravityChildren()
        launch(children, call: "call_s", title: "Running swarm", input: ["action": "add", "name": "fixer", "n": 2, "brief": "Fix", "tasks": ["a", "b"]])
        for (index, id) in ["w-1", "w-2"].enumerated() {
            try Self.spawn(id, of: "root-1", call: "call_s", root: root, role: "Swarm Worker (fixer-\(index + 1))", tool: "swarm",
                           arguments: ["action": "add", "name": "fixer", "n": 2])
        }
        try Self.write(["members": ["fixer-1": ["conversation_id": "w-1", "role": "worker", "wake_mode": "mentions"],
                                    "fixer-2": ["conversation_id": "w-2", "role": "worker", "phase": "RUNNING"],
                                    "lead": ["conversation_id": "c-0", "role": "coordinator"]]],
                       to: Self.system(root, "root-1").appendingPathComponent("swarm/members.json"))
        _ = children.refresh(root: root, session: "root-1")
        let agents = children.subagents()
        XCTAssertEqual(agents.map(\.description), ["@fixer-1", "@fixer-2"])
        XCTAssertEqual(agents.map(\.status), [.completed, .running], "a worker waiting to be mentioned is parked")
        XCTAssertEqual(agents.map(\.toolUseID), ["acp-tool:call_s", "acp-tool:call_s#w-2"])
        XCTAssertEqual(agents.first?.agentType, "general")
    }

    func testAMessageAnotherAgentSentShowsAsTheirMessage() {
        XCTAssertEqual(AntigravityChildren.deliveredMessage("<SYSTEM_MESSAGE>\n[Message] from=root priority=HIGH content=Check the tests</SYSTEM_MESSAGE>"),
                       "Check the tests")
        XCTAssertNil(AntigravityChildren.deliveredMessage("<SYSTEM_MESSAGE>[Message] content=inline</SYSTEM_MESSAGE>"))
    }
}
