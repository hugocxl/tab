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
}
