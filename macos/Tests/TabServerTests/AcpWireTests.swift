import Foundation
import SQLite3
import TabProtocol
import XCTest
@testable import TabServer

/// The ACP wire's two generations, the files and commands an agent asks Tab for, and the
/// Antigravity readings built on them, without an agent process.
final class AcpWireTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("acp-wire-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folder = URL(fileURLWithPath: AcpClientFiles.realPath(folder.path) ?? folder.path, isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: Negotiation

    func testOneHandshakeCarriesBothGenerationsAndTheAnswersShapeDecides() throws {
        let params = AcpAgentRuntime.initializeParams()
        XCTAssertEqual(params["protocolVersion"] as? Int, 2)
        XCTAssertNotNil(params["clientCapabilities"] as? [String: Any], "v1 agents read clientCapabilities")
        XCTAssertNotNil(params["clientInfo"] as? [String: Any])
        XCTAssertNotNil(params["info"] as? [String: Any], "v2 agents read info and capabilities")
        XCTAssertNotNil(params["capabilities"] as? [String: Any])
        let fs = try XCTUnwrap((params["clientCapabilities"] as? [String: Any])?["fs"] as? [String: Bool])
        XCTAssertEqual(fs["readTextFile"], true)
        XCTAssertEqual(fs["writeTextFile"], true)
        XCTAssertEqual((AcpAgentRuntime.initializeParams(writes: false)["clientCapabilities"] as? [String: Any])
            .flatMap { $0["fs"] as? [String: Bool] }?["writeTextFile"], false, "Ask mode doesn't offer writes")

        // Antigravity says version 2 in v1's shape: it is v1 on the wire.
        let agy: [String: Any] = ["protocolVersion": 2, "agentInfo": ["name": "agy"], "agentCapabilities": ["loadSession": true]]
        XCTAssertEqual(AcpWire.generation(agy), .v1)
        XCTAssertEqual((AcpWire.normalizeInitialize(agy)["agentInfo"] as? [String: Any])?["name"] as? String, "agy")

        let v2: [String: Any] = ["protocolVersion": 2, "info": ["name": "claude", "version": "2.0"],
                                 "capabilities": ["session": ["prompt": ["image": [String: Any]()], "delete": [String: Any]()]],
                                 "authMethods": [["methodId": "login", "name": "Log in"]]]
        XCTAssertEqual(AcpWire.generation(v2), .v2)
        let normalized = AcpWire.normalizeInitialize(v2)
        let capabilities = try XCTUnwrap(normalized["agentCapabilities"] as? [String: Any])
        XCTAssertEqual(capabilities["loadSession"] as? Bool, true)
        XCTAssertEqual((capabilities["promptCapabilities"] as? [String: Bool])?["image"], true)
        XCTAssertEqual((capabilities["promptCapabilities"] as? [String: Bool])?["audio"], false)
        let sessions = try XCTUnwrap(capabilities["sessionCapabilities"] as? [String: Any])
        XCTAssertNotNil(sessions["resume"])
        XCTAssertNotNil(sessions["delete"])
        XCTAssertNil(sessions["fork"])
        XCTAssertTrue(AcpWire.deletes(normalized))
        XCTAssertEqual((normalized["agentInfo"] as? [String: Any])?["name"] as? String, "claude")
        XCTAssertEqual((normalized["authMethods"] as? [[String: Any]])?.first?["id"] as? String, "login")
    }

    func testRequestsAreTranslatedForAV2Agent() {
        let login = AcpWire.request("authenticate", params: ["methodId": "x"], generation: .v2)
        XCTAssertEqual(login.method, "auth/login")
        XCTAssertEqual(AcpWire.request("authenticate", params: [:], generation: .v1).method, "authenticate")
        XCTAssertEqual(AcpWire.request("logout", params: [:], generation: .v2).method, "auth/logout")
        let load = AcpWire.request("session/load", params: ["sessionId": "s"], generation: .v2)
        XCTAssertEqual(load.method, "session/resume")
        XCTAssertEqual((load.params["replayFrom"] as? [String: String])?["type"], "start")
        XCTAssertEqual(AcpWire.request("session/load", params: [:], generation: .v1).method, "session/load")
        XCTAssertEqual(AcpWire.request("session/set_config_option", params: ["value": "x"], generation: .v2).params["type"] as? String, "id")
        XCTAssertNil(AcpWire.request("session/set_config_option", params: ["value": "x"], generation: .v1).params["type"])
        XCTAssertEqual(AcpWire.request("session/set_config_option", params: ["value": true], generation: .v1).params["type"] as? String,
                       "boolean")
        for method in ["session/new", "session/prompt", "session/delete", "session/fork", "session/list"] {
            XCTAssertEqual(AcpWire.request(method, params: [:], generation: .v2).method, method)
        }
    }

    func testV2OptionsUpdatesAndPermissionsReadAsV1() throws {
        let setup = AcpWire.normalizeSessionSetup(["configOptions": [
            ["configId": "model", "category": "model", "type": "select", "currentValue": "a", "options": [["value": "a", "name": "A"]]],
            ["configId": "web", "type": "boolean", "currentValue": true, "name": "Web search"],
        ]])
        let options = AcpSessionOptions(setup)
        XCTAssertEqual(options.model, "a")
        XCTAssertEqual(options.booleanOptions.map(\.id), ["web"])
        XCTAssertEqual(options.booleanOptions.first?.current, "true")

        // v1's null means unchanged and is dropped; v2's clears and is kept.
        let update: [String: Any] = ["sessionUpdate": "tool_call_update", "toolCallId": "t", "title": NSNull()]
        XCTAssertNil(AcpWire.normalizeUpdate(update, generation: .v1)["title"])
        XCTAssertTrue(AcpWire.normalizeUpdate(update, generation: .v2)["title"] is NSNull)

        let command = AcpWire.normalizePermission(["title": "Run tests", "subject": ["type": "command", "command": "swift test",
                                                                                      "cwd": "/w", "toolCallId": "t9"]],
                                                  requestID: "r1")
        let tool = try XCTUnwrap(command["toolCall"] as? [String: Any])
        XCTAssertEqual(tool["toolCallId"] as? String, "t9")
        XCTAssertEqual(tool["kind"] as? String, "execute")
        XCTAssertEqual((tool["rawInput"] as? [String: Any])?["command"] as? String, "swift test")
        let wrapped = AcpWire.normalizePermission(["subject": ["type": "tool_call", "toolCall": ["toolCallId": "t1", "title": "Edit"]]],
                                                  requestID: "r2")
        XCTAssertEqual((wrapped["toolCall"] as? [String: Any])?["title"] as? String, "Edit")
        XCTAssertEqual(((AcpWire.normalizePermission(["subject": ["type": "other"]], requestID: "r3")["toolCall"]) as? [String: Any])?["toolCallId"]
                        as? String, "r3")
    }

    func testLegacyElicitationsTakeTheirAnswerNested() throws {
        let answer: [String: Any] = ["action": "accept", "content": ["q1": "yes"], "_meta": ["k": 1]]
        for method in ["session/elicitation", "_session/elicitation"] {
            let nested = AcpWire.elicitationResult(method: method, answer)
            let action = try XCTUnwrap(nested["action"] as? [String: Any])
            XCTAssertEqual(action["action"] as? String, "accept")
            XCTAssertEqual((action["content"] as? [String: String])?["q1"], "yes")
            XCTAssertNotNil(nested["_meta"], "meta stays beside the nested answer")
        }
        XCTAssertEqual(AcpWire.elicitationResult(method: "elicitation/create", answer)["action"] as? String, "accept")
        XCTAssertTrue(AcpWire.elicitationMethods.contains("_session/elicitation"))
    }

    func testTerminalChunksDecodeACharacterSplitBetweenThem() {
        let bytes = Array("é漢😀".utf8)
        var carry = Data()
        var text = ""
        // One byte at a time: every multi-byte character is split.
        for byte in bytes { text += AcpWire.decodeTerminalChunk(Data([byte]).base64EncodedString(), carry: &carry) }
        XCTAssertEqual(text, "é漢😀")
        XCTAssertTrue(carry.isEmpty)
        XCTAssertEqual(AcpWire.incompleteUTF8Suffix(Data([0x61, 0xE6, 0xBC])), 2)
        XCTAssertEqual(AcpWire.incompleteUTF8Suffix(Data("abc".utf8)), 0)
        XCTAssertEqual(AcpWire.incompleteUTF8Suffix(Data()), 0)
    }

    // MARK: Options

    func testPlanModesThinkingLevelsAndBooleanOptionsAreRecognized() {
        var options = AcpSessionOptions(["modes": ["currentModeId": "agent", "availableModes": [
            ["id": "agent", "name": "Agent"], ["id": "https://agentclientprotocol.com/protocol/session-modes#plan", "name": "Planner"]]]])
        XCTAssertEqual(options.planMode, "https://agentclientprotocol.com/protocol/session-modes#plan")
        options = AcpSessionOptions(["modes": ["currentModeId": "code", "availableModes": [["id": "code", "name": "Code"],
                                                                                         ["id": "architect", "name": "Architect"]]]])
        XCTAssertEqual(options.planMode, "architect")
        XCTAssertTrue(AcpSessionOptions.isPlanMode("PLAN"))
        XCTAssertFalse(AcpSessionOptions.isPlanMode("planner"))

        // Mistral Vibe's reasoning level comes under `thinking`.
        options = AcpSessionOptions(["configOptions": [["id": "think", "category": "thinking", "type": "select", "currentValue": "low",
                                                        "options": [["value": "low", "name": "Low"], ["value": "high", "name": "High"]]],
                                                       ["id": "fast", "category": "thinking", "type": "boolean", "currentValue": false]]])
        XCTAssertEqual(options.effortChoices.map(\.id), ["low", "high"])
        XCTAssertEqual(options.option("thought_level")?.id, "think")
        XCTAssertEqual(options.booleanOptions.map(\.id), ["fast"], "every option stays readable, booleans too")
    }

    // MARK: Client files

    func testFilesResolveThroughLinksAndStayInTheirFolders() throws {
        let workspace = folder.appendingPathComponent("work", isDirectory: true)
        let outside = folder.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace.appendingPathComponent("src"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "secret".write(to: outside.appendingPathComponent("key.txt"), atomically: true, encoding: .utf8)
        try "one\ntwo\nthree\nfour".write(to: workspace.appendingPathComponent("src/a.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("escape"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("dangling"),
                                                   withDestinationURL: folder.appendingPathComponent("nowhere/at/all"))
        let roots = [workspace.path]

        XCTAssertEqual(try AcpClientFiles.read(path: "src/a.txt", line: nil, limit: nil, cwd: workspace.path, roots: roots),
                       "one\ntwo\nthree\nfour")
        XCTAssertEqual(try AcpClientFiles.read(path: workspace.path + "/src/a.txt", line: 2, limit: 2, cwd: "/", roots: roots), "two\nthree")
        XCTAssertEqual(try AcpClientFiles.read(path: "src/a.txt", line: 4, limit: 10, cwd: workspace.path, roots: roots), "four")
        XCTAssertThrowsError(try AcpClientFiles.read(path: "src/a.txt", line: 0, limit: nil, cwd: workspace.path, roots: roots))

        for path in ["escape/key.txt", "../outside/key.txt", outside.path + "/key.txt", "escape/new/file.txt", "dangling/new.txt"] {
            XCTAssertThrowsError(try AcpClientFiles.read(path: path, line: nil, limit: nil, cwd: workspace.path, roots: roots), path) { error in
                XCTAssertEqual((error as? AcpClientFiles.Failure)?.code, -32602, path)
            }
            XCTAssertThrowsError(try AcpClientFiles.write(path: path, content: "x", cwd: workspace.path, roots: roots), path)
        }
        XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("key.txt"), encoding: .utf8), "secret")
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("new").path))

        // A missing file is placed by its nearest folder that exists.
        try AcpClientFiles.write(path: "made/deep/new.txt", content: "hello", cwd: workspace.path, roots: roots)
        XCTAssertEqual(try String(contentsOf: workspace.appendingPathComponent("made/deep/new.txt"), encoding: .utf8), "hello")
        // A link inside the folder to a file inside the folder is fine.
        try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("alias.txt"),
                                                   withDestinationURL: workspace.appendingPathComponent("src/a.txt"))
        XCTAssertEqual(try AcpClientFiles.read(path: "alias.txt", line: 1, limit: 1, cwd: workspace.path, roots: roots), "one")
        // An attachment's folder is a root of its own.
        XCTAssertEqual(try AcpClientFiles.read(path: outside.path + "/key.txt", line: nil, limit: nil, cwd: workspace.path,
                                               roots: roots + [outside.path]), "secret")
    }

    func testBinaryInvalidAndLargeFilesAreRefused() throws {
        let roots = [folder.path]
        try Data([0x61, 0x00, 0x62]).write(to: folder.appendingPathComponent("nul.bin"))
        try Data([0xFF, 0xFE, 0x41]).write(to: folder.appendingPathComponent("bad.txt"))
        let big = FileHandle(forWritingAtPath: { () -> String in
            let path = folder.appendingPathComponent("big.txt").path
            FileManager.default.createFile(atPath: path, contents: nil)
            return path
        }())
        try big?.truncate(atOffset: UInt64(AcpClientFiles.maxBytes + 1))
        try big?.close()
        for name in ["nul.bin", "bad.txt", "big.txt"] {
            XCTAssertThrowsError(try AcpClientFiles.read(path: name, line: nil, limit: nil, cwd: folder.path, roots: roots), name)
        }
        XCTAssertThrowsError(try AcpClientFiles.read(path: "missing.txt", line: nil, limit: nil, cwd: folder.path, roots: roots)) {
            XCTAssertEqual(($0 as? AcpClientFiles.Failure)?.code, -32002)
        }
        XCTAssertThrowsError(try AcpClientFiles.write(path: "huge.txt", content: String(repeating: "x", count: AcpClientFiles.maxBytes + 1),
                                                      cwd: folder.path, roots: roots))
    }

    // MARK: Client terminals

    private func terminals(shell: Bool = false) -> AcpClientTerminals {
        let terminals = AcpClientTerminals(directory: folder.path, environment: AgentProcess.environment(), shellCommands: shell,
                                           callbackQueue: DispatchQueue(label: "acp-terminals-test"))
        terminals.drainGrace = 0.2
        terminals.forceKillAfter = 0.5
        return terminals
    }

    private func exit(_ terminals: AcpClientTerminals, _ id: String, session: String = "s") throws -> AcpClientTerminals.ExitStatus {
        let done = expectation(description: "exit")
        var status: AcpClientTerminals.ExitStatus?
        try terminals.waitForExit(session: session, terminal: id) { status = $0; done.fulfill() }
        wait(for: [done], timeout: 10)
        return try XCTUnwrap(status)
    }

    func testATerminalRunsReportsItsOutputAndExitAndOutlivesRelease() throws {
        let terminals = terminals()
        let id = try terminals.create(session: "s", command: "printf", args: ["héllo\\n"], env: [], cwd: nil, outputByteLimit: nil)
        XCTAssertEqual(try exit(terminals, id).exitCode, 0)
        let output = try terminals.output(session: "s", terminal: id)
        XCTAssertEqual(output.output, "héllo\n")
        XCTAssertFalse(output.truncated)
        XCTAssertThrowsError(try terminals.output(session: "other", terminal: id), "another session's terminal is unknown to it")

        let failing = try terminals.create(session: "s", command: "/bin/sh", args: ["-c", "echo $GREETING; exit 3"],
                                           env: [("GREETING", "hi")], cwd: folder.path, outputByteLimit: nil)
        XCTAssertEqual(try exit(terminals, failing).exitCode, 3)
        XCTAssertEqual(try terminals.output(session: "s", terminal: failing).output, "hi\n")

        try terminals.release(session: "s", terminal: id)
        XCTAssertThrowsError(try terminals.output(session: "s", terminal: id), "released terminals take no more requests")
        XCTAssertEqual(terminals.snapshot(session: "s", terminal: id)?.output, "héllo\n", "a tool call can still embed it")
    }

    func testAKilledTerminalReportsItsSignalAndShellSourceRunsWhenAsked() throws {
        let terminals = terminals(shell: true)
        let id = try terminals.create(session: "s", command: "sleep 30", args: [], env: [], cwd: nil, outputByteLimit: nil)
        try terminals.kill(session: "s", terminal: id)
        let status = try exit(terminals, id)
        XCTAssertNil(status.exitCode)
        XCTAssertEqual(status.signal, "SIGTERM")
        let echo = try terminals.create(session: "s", command: "echo one && echo two", args: [], env: [], cwd: nil, outputByteLimit: nil)
        _ = try exit(terminals, echo)
        XCTAssertEqual(try terminals.output(session: "s", terminal: echo).output, "one\ntwo\n")
    }

    func testOutputIsCutFromItsStartAtACharacterBoundary() throws {
        let terminals = terminals()
        // 300 three-byte characters, kept to 100 bytes: the cut can't land on a whole character.
        let id = try terminals.create(session: "s", command: "/bin/sh", args: ["-c", "printf '%.0s漢' $(seq 1 300); printf END"],
                                      env: [], cwd: nil, outputByteLimit: 100)
        _ = try exit(terminals, id)
        let output = try terminals.output(session: "s", terminal: id)
        XCTAssertTrue(output.truncated)
        XCTAssertTrue(output.output.hasSuffix("END"), "the end is what is kept")
        XCTAssertFalse(output.output.contains("\u{FFFD}"), "no half character is left at the cut")
        XCTAssertLessThanOrEqual(output.output.utf8.count, 100)
    }

    func testLiveTerminalsAreBounded() throws {
        let terminals = terminals()
        var ids: [String] = []
        for _ in 0..<AcpClientTerminals.maxLive {
            ids.append(try terminals.create(session: "s", command: "sleep", args: ["30"], env: [], cwd: nil, outputByteLimit: nil))
        }
        XCTAssertThrowsError(try terminals.create(session: "s", command: "sleep", args: ["30"], env: [], cwd: nil, outputByteLimit: nil)) {
            XCTAssertTrue(($0 as? AcpClientFiles.Failure)?.message.contains("at most 16") == true)
        }
        for id in ids { try terminals.release(session: "s", terminal: id) }
        let id = try terminals.create(session: "s", command: "true", args: [], env: [], cwd: nil, outputByteLimit: nil)
        XCTAssertEqual(try exit(terminals, id).exitCode, 0)
        XCTAssertTrue(AcpClientTerminals.sendsShellSource(AgentProviderConfig(id: "d", kind: .acp, name: "Devin", executable: "/opt/bin/devin")))
        XCTAssertFalse(AcpClientTerminals.sendsShellSource(AgentProviderConfig(id: "o", kind: .openCode, name: "OpenCode")))
    }

    // MARK: Antigravity's edits

    func testMyersHunksKeepContextAndStayWithinTheBudget() throws {
        let hunks = try XCTUnwrap(AntigravityEditLocation.hunks(["a", "b", "c", "d", "e", "f", "g", "h", "i", "j"],
                                                                ["a", "b", "c", "d", "E", "f", "g", "h", "i", "j"], maxEdits: 10))
        XCTAssertEqual(hunks.count, 1)
        XCTAssertEqual(hunks[0].text(), "@@ -2,7 +2,7 @@\n b\n c\n d\n-e\n+E\n f\n g\n h")
        XCTAssertNil(AntigravityEditLocation.hunks((0..<50).map(String.init), (50..<100).map(String.init), maxEdits: 20),
                     "past the budget the diff isn't worked out")
        XCTAssertEqual(AntigravityEditLocation.hunks(["x"], ["x"], maxEdits: 0), [])
        let insert = try XCTUnwrap(AntigravityEditLocation.hunks([], ["new"], maxEdits: 5))
        XCTAssertEqual(insert.first?.text(), "@@ -0,0 +1,1 @@\n+new")
    }

    func testAnEditIsPlacedAtItsOnlyWholeLineMatchWithOffsetsAcrossChunks() throws {
        let file = (1...20).map { "line \($0)" }.joined(separator: "\n") + "\n"
        let chunks = try XCTUnwrap(AntigravityEditLocation.chunks(["ReplacementChunks": [
            ["TargetContent": "line 15\n", "ReplacementContent": "line fifteen\n", "StartLine": 10],
            ["TargetContent": "line 3\n", "ReplacementContent": "line 3\nline 3b\n", "StartLine": 1, "EndLine": 5],
        ]]))
        guard case .placed(let patch) = try XCTUnwrap(AntigravityEditLocation.preview(chunks, file: file)) else {
            return XCTFail("both chunks match one whole line each")
        }
        let headers = patch.split(separator: "\n").filter { $0.hasPrefix("@@") }
        XCTAssertEqual(headers, ["@@ -3,1 +3,2 @@", "@@ -15,1 +16,1 @@"], "the second hunk moves down by the line the first added")
        XCTAssertTrue(patch.contains("-line 15\n+line fifteen"))

        // Without the file the line is unknown, and says so.
        guard case .snippet(let snippet) = try XCTUnwrap(AntigravityEditLocation.preview(chunks, file: nil)) else {
            return XCTFail("unplaced chunks are snippets")
        }
        XCTAssertTrue(snippet.contains("@@ -1,1 +1,1 @@" + AntigravityEditLocation.snippetLabel))

        // Two matches in range place nothing; one placed beside one not is omitted.
        let twice = "x\ny\nx\n"
        XCTAssertNil(AntigravityEditLocation.uniqueStartLine(twice, snippet: "x\n"))
        XCTAssertEqual(AntigravityEditLocation.uniqueStartLine(twice, snippet: "x\n", from: 2), 3)
        XCTAssertNil(AntigravityEditLocation.uniqueStartLine("a xy\n", snippet: "xy"), "a match inside a line isn't a whole line")
        let mixed = [AntigravityEditLocation.Chunk(target: "line 2\n", replacement: "two\n"),
                     AntigravityEditLocation.Chunk(target: "not there\n", replacement: "gone\n")]
        XCTAssertEqual(AntigravityEditLocation.preview(mixed, file: file), .omitted)
        // A changed last line break is uncertain; too much text isn't diffed.
        XCTAssertEqual(AntigravityEditLocation.preview([.init(target: "line 2\n", replacement: "two")], file: file), .omitted)
        let huge = String(repeating: "y", count: AntigravityEditLocation.editTextBudget)
        XCTAssertEqual(AntigravityEditLocation.preview([.init(target: "line 2", replacement: huge)], file: file), .omitted)
    }

    func testAnEditPreviewNeverInventsLineOne() throws {
        let raw: [String: Any] = ["TargetFile": "/w/a.swift", "TargetContent": "let a = 1", "ReplacementContent": "let a = 2"]
        let placed = AcpSessionUpdates.antigravityEditChange(raw: raw, locations: [],
                                                             preview: AntigravityEditLocation.preview(AntigravityEditLocation.chunks(raw)!,
                                                                                                      file: "import X\nlet a = 1\n"))
        XCTAssertEqual(placed?.diff, "@@ -2,1 +2,1 @@\n-let a = 1\n+let a = 2")
        let unplaced = AcpSessionUpdates.antigravityEditChange(raw: raw, locations: [])
        XCTAssertTrue(unplaced?.diff?.hasSuffix("") == true && unplaced?.diff?.contains(AntigravityEditLocation.snippetLabel) == true)
        let omitted = AcpSessionUpdates.antigravityEditChange(raw: raw, locations: [], preview: .omitted)
        XCTAssertEqual(omitted?.path, "/w/a.swift")
        XCTAssertNil(omitted?.diff, "an omitted preview shows no made-up hunk")
        XCTAssertNil(AcpSessionUpdates.antigravityEditChange(raw: ["command": "ls"], locations: []))
    }

    // MARK: Session updates

    private func updates() -> (AcpSessionUpdates, AgentRuntimeRecorder) {
        let recorder = AgentRuntimeRecorder()
        let updates = AcpSessionUpdates { recorder.receive($0) }
        updates.beginTurn()
        return (updates, recorder)
    }

    func testCombinedOutputIsReadFromAntigravitysRawOutput() {
        let (updates, recorder) = updates()
        updates.receive(["sessionUpdate": "tool_call", "toolCallId": "c1", "title": "Running command", "kind": "execute", "status": "pending",
                         "rawInput": ["CommandLine": "make", "IsDaemon": true]])
        updates.receive(["sessionUpdate": "tool_call_update", "toolCallId": "c1", "status": "completed",
                         "rawOutput": ["combinedOutput": "built ok", "exitCode": 0]])
        XCTAssertEqual(recorder.transcript["acp-tool:c1"]?.tool?.output, "built ok")
        updates.receive(["sessionUpdate": "tool_call", "toolCallId": "c2", "title": "Running command", "kind": "execute", "status": "pending",
                         "rawInput": ["CommandLine": "make", "IsDaemon": true]])
        updates.receive(["sessionUpdate": "tool_call_update", "toolCallId": "c2", "status": "completed",
                         "rawOutput": ["combined_output": "snake", "exit_code": 0]])
        XCTAssertEqual(recorder.transcript["acp-tool:c2"]?.tool?.output, "snake")
    }

    func testV2MessagesContentChunksTerminalsAndClears() throws {
        let (updates, recorder) = updates()
        updates.nullClears = true
        updates.receive(["sessionUpdate": "agent_message_chunk", "messageId": "m1", "content": ["type": "text", "text": "Hel"]])
        updates.receive(["sessionUpdate": "agent_message", "messageId": "m1", "content": [["type": "text", "text": "Hello there"]]])
        let message = try XCTUnwrap(recorder.transcript.values.first { $0.kind == .assistant })
        XCTAssertEqual(message.text, "Hello there", "the whole message extends what its chunks said")

        updates.receive(["sessionUpdate": "tool_call", "toolCallId": "t1", "title": "Run", "kind": "execute", "status": "in_progress",
                         "rawInput": ["command": "ls"], "locations": [["path": "/w"]]])
        updates.receive(["sessionUpdate": "tool_call_content_chunk", "toolCallId": "t1", "content": ["type": "content", "content": ["type": "text", "text": "a"]]])
        updates.receive(["sessionUpdate": "tool_call_content_chunk", "toolCallId": "t1", "content": ["type": "content", "content": ["type": "text", "text": "b"]]])
        XCTAssertEqual(recorder.transcript["acp-tool:t1"]?.tool?.output, "a\nb")

        updates.receive(["sessionUpdate": "tool_call_content_chunk", "toolCallId": "t1", "content": ["type": "terminal", "terminalId": "term-1"]])
        let split = Array("ok ✓".utf8)
        updates.receive(["sessionUpdate": "terminal_output_chunk", "terminalId": "term-1", "data": Data(split.prefix(4)).base64EncodedString()])
        updates.receive(["sessionUpdate": "terminal_output_chunk", "terminalId": "term-1", "data": Data(split.dropFirst(4)).base64EncodedString()])
        XCTAssertEqual(recorder.transcript["acp-tool:t1"]?.tool?.output, "a\nb\nok ✓", "the embedded terminal shows as its output grows")

        updates.receive(["sessionUpdate": "tool_call_update", "toolCallId": "t1", "title": NSNull(), "locations": NSNull()])
        let cleared = try XCTUnwrap(recorder.transcript["acp-tool:t1"])
        XCTAssertEqual(cleared.text, "execute", "v2's null title clears it back to the kind")
        XCTAssertNil(cleared.tool?.filePaths)
    }

    func testStructuredV2DiffsListEachFile() {
        let patch = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\ndiff --git a/y b/y\n--- a/y\n+++ b/y\n@@ -1 +1 @@\n-c\n+d"
        let changes = AcpSessionUpdates.diffChanges(["content": [["type": "diff", "changes": [
            ["operation": "modify", "path": "/w/x"], ["operation": "add", "path": "/w/y"], ["operation": "move", "oldPath": "/w/z", "path": "/w/q"]],
            "patch": ["format": "git_patch", "text": patch]]]])
        XCTAssertEqual(changes.map(\.path), ["/w/x", "/w/y", "/w/q"])
        XCTAssertEqual(changes.map(\.kind), ["update", "add", "move"])
        XCTAssertEqual(changes[0].diff?.contains("-a\n+b"), true)
        XCTAssertEqual(changes[1].diff?.contains("-c\n+d"), true)
        XCTAssertFalse(changes[0].diff?.contains("-c") ?? true, "each file gets its own section of the patch")
    }

    func testPermissionsAreBackfilledAndUnreadableToolCallsAreFlagged() {
        let (updates, _) = updates()
        updates.receive(["sessionUpdate": "tool_call", "toolCallId": "t1", "title": "rm -rf build", "kind": "execute",
                         "rawInput": ["command": "rm -rf build"], "locations": [["path": "/w/build"]]])
        let filled = updates.backfill(["toolCallId": "t1"])
        XCTAssertEqual(filled["title"] as? String, "rm -rf build")
        XCTAssertEqual(filled["kind"] as? String, "execute")
        XCTAssertEqual((filled["rawInput"] as? [String: Any])?["command"] as? String, "rm -rf build")
        XCTAssertEqual((filled["locations"] as? [[String: Any]])?.first?["path"] as? String, "/w/build")
        XCTAssertEqual(updates.backfill(["toolCallId": "t1", "title": "Own"])["title"] as? String, "Own", "what the request says wins")
        XCTAssertEqual(updates.backfill(["toolCallId": "unknown"]).count, 1)

        XCTAssertTrue(AcpSessionUpdates.decodes(["sessionUpdate": "tool_call", "toolCallId": "a", "title": "x", "locations": [["path": "/a"]]]))
        XCTAssertFalse(AcpSessionUpdates.decodes(["sessionUpdate": "tool_call", "title": "x"]))
        XCTAssertFalse(AcpSessionUpdates.decodes(["sessionUpdate": "tool_call", "toolCallId": "a", "title": 3]))
        XCTAssertFalse(AcpSessionUpdates.decodes(["sessionUpdate": "tool_call", "toolCallId": "a", "locations": [["line": 1]]]))
        XCTAssertFalse(AcpSessionUpdates.decodes(["sessionUpdate": "tool_call_content_chunk", "toolCallId": "a", "content": "x"]))
    }

    func testAToolTheStopCutShortIsInterruptedNotFailed() {
        let (updates, recorder) = updates()
        updates.receive(["sessionUpdate": "tool_call", "toolCallId": "t1", "title": "Read", "kind": "read", "status": "in_progress"])
        updates.interrupting = true
        updates.receive(["sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "failed", "rawOutput": ["error": "cancelled"]])
        XCTAssertEqual(recorder.transcript["acp-tool:t1"]?.tool?.status, .interrupted)
        XCTAssertEqual(recorder.transcript["acp-tool:t1"]?.workContext?.sourceStatus, "interrupted")
        updates.beginTurn()
        XCTAssertFalse(updates.interrupting)
    }

    func testSwarmToolsAreNamedForWhatTheyDoAndProxiedArgumentsLoseTheirSummary() {
        func title(_ input: [String: Any], _ name: String = "Running swarm", kind: String? = nil) -> String? {
            var update: [String: Any] = ["title": name, "rawInput": input]
            if let kind { update["kind"] = kind }
            return AcpSessionUpdates.swarmPresentation(update, state: nil)?.title
        }
        XCTAssertEqual(title(["action": "add", "name": "@rev", "n": 3]), "Add 3 swarm workers (@rev-1..3)")
        XCTAssertEqual(title(["action": "add", "name": "rev"]), "Add swarm worker @rev")
        XCTAssertEqual(title(["action": "kill", "name": "rev"]), "Stop swarm worker @rev")
        XCTAssertEqual(title(["action": "status"]), "Check swarm status")
        XCTAssertEqual(title(["action": "models"]), "List swarm models")
        XCTAssertEqual(title(["action": "model", "name": "rev", "model": "gemini"]), "Switch @rev model to gemini")
        XCTAssertEqual(title(["action": "title", "title": "Fix bugs"]), "Set swarm title \"Fix bugs\"")
        XCTAssertEqual(title(["channel": "#ops"], "Run post_message"), "Post to #ops")
        XCTAssertEqual(title([:], "Run read_board?"), "Read swarm board")
        XCTAssertEqual(AcpSessionUpdates.swarmPresentation(["title": "Running swarm_wait"], state: nil)?.kind, "think")
        XCTAssertNil(title(["action": "add"], kind: "execute"), "a tool of another kind under the name isn't the swarm's")
        XCTAssertNil(AcpSessionUpdates.swarmPresentation(["title": "Running swarm", "_meta": ["is_mcp_tool_call": true]], state: nil))

        let stripped = AcpSessionUpdates.stripToolSummary(["toolSummary": "x", "ServerName": "s", "ToolName": "t",
                                                           "Arguments": ["toolSummary": "y", "name": "n", "arguments": ["toolSummary": "z", "q": 1]]])
        XCTAssertNil(stripped["toolSummary"])
        let arguments = stripped["Arguments"] as? [String: Any]
        XCTAssertNil(arguments?["toolSummary"])
        XCTAssertNil((arguments?["arguments"] as? [String: Any])?["toolSummary"])
        XCTAssertEqual((arguments?["arguments"] as? [String: Any])?["q"] as? Int, 1)
    }

    // MARK: Antigravity

    func testSecurityWarningsAreReadFromTheAllowAlwaysOption() {
        XCTAssertEqual(AcpAgentRuntime.securityWarning(["_meta": ["agy.security.warning": ["title": "T", "message": " Runs anything. "]]]),
                       "Runs anything.")
        XCTAssertEqual(AcpAgentRuntime.securityWarning(["_meta": ["agy.security.warning": ["title": "Only a title"]]]), "Only a title")
        XCTAssertEqual(AcpAgentRuntime.securityWarning(["_meta": ["agy.security.warning": ["message": String(repeating: "w", count: 600)]]])?.count, 512)
        XCTAssertNil(AcpAgentRuntime.securityWarning(["kind": "allow_always"]))
    }

    func testPluginMCPServersAreWaitedForUnderTheirReportedNames() throws {
        let gemini = folder.appendingPathComponent("gemini", isDirectory: true)
        func write(_ object: Any, _ relative: String) throws {
            let url = gemini.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: object).write(to: url)
        }
        try write(["mcpServers": ["github": [:], "off": ["disabled": true]]], "config/mcp_config.json")
        try write(["mcpServers": ["search": [:], "idle": ["disabled": true]]], "config/plugins/web/mcp_config.json")
        try write(["mcpServers": ["db": [:]]], "config/plugins/data/mcp_config.json")
        try write(["mcpServers": ["x": [:]]], "config/plugins/muted/mcp_config.json")
        try write(["plugins": ["muted": ["enabled": false]]], "config/config.json")
        XCTAssertEqual(AntigravityMCPStartup.serverNames(geminiDirectory: gemini), ["github", "data_db", "web_search"])
        let states = try JSONSerialization.data(withJSONObject: ["states": [
            ["spec": ["serverName": "github"], "status": "MCP_SERVER_STATUS_READY"],
            ["spec": ["serverName": "web_search"], "status": "MCP_SERVER_STATUS_ERROR"]]])
        XCTAssertEqual(AntigravityMCPStartup.settled(["github", "data_db", "web_search"], states: states), false)
    }

    func testAServedClientReadIsNotFailedByAnotherStepsError() {
        var repair = AntigravityReadRepair()
        let pending: [String: Any] = ["toolCallId": "r1", "title": "Running client_view_file", "status": "pending",
                                      "locations": [["path": "/w/a.txt"]]]
        XCTAssertEqual(repair.repair(pending)["status"] as? String, "pending")
        XCTAssertEqual(repair.attempted(path: "/w/a.txt", served: true), "r1")
        let failed = repair.repair(["toolCallId": "r1", "status": "failed", "rawOutput": ["error": "other step failed"]])
        XCTAssertEqual(failed["status"] as? String, "completed")
        XCTAssertNil(failed["rawOutput"])

        // A read whose request came first, then refused: its failure stands.
        XCTAssertNil(repair.attempted(path: "/w/b.txt", served: false))
        _ = repair.repair(["toolCallId": "r2", "title": "Run client_view_file?", "status": "pending", "rawInput": ["absolute_path": "/w/b.txt"]])
        XCTAssertEqual(repair.repair(["toolCallId": "r2", "status": "failed"])["status"] as? String, "failed")
        // Another tool is left alone.
        XCTAssertEqual(repair.repair(["toolCallId": "x", "title": "Run", "status": "failed"])["status"] as? String, "failed")
    }

    func testAttachmentsAreSentAsWhatTheirBytesAre() {
        XCTAssertEqual(AcpAttachmentContent.imageType(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0])), "image/png")
        XCTAssertEqual(AcpAttachmentContent.imageType(Data([0xFF, 0xD8, 0xFF, 0xE0])), "image/jpeg")
        XCTAssertEqual(AcpAttachmentContent.imageType(Data("GIF89a..".utf8)), "image/gif")
        XCTAssertEqual(AcpAttachmentContent.imageType(Data("RIFF\0\0\0\0WEBPVP8".utf8)), "image/webp")
        XCTAssertNil(AcpAttachmentContent.imageType(Data("%PDF-1.7".utf8)))
        XCTAssertEqual(AcpAttachmentContent.text(Data([0xFF, 0xFE]) + "héllo".data(using: .utf16LittleEndian)!), "héllo")
        XCTAssertEqual(AcpAttachmentContent.text(Data([0xFE, 0xFF]) + "héllo".data(using: .utf16BigEndian)!), "héllo")
        XCTAssertEqual(AcpAttachmentContent.text(Data([0xEF, 0xBB, 0xBF]) + Data("hi".utf8)), "hi")
        XCTAssertNil(AcpAttachmentContent.text(Data([0xC3])))
    }

    func testInvokeSubagentStepsAreDecodedFromTheStepLog() throws {
        func varint(_ value: Int) -> [UInt8] {
            var value = UInt64(value), bytes: [UInt8] = []
            repeat { var byte = UInt8(value & 0x7F); value >>= 7; if value != 0 { byte |= 0x80 }; bytes.append(byte) } while value != 0
            return bytes
        }
        func field(_ number: Int, _ payload: [UInt8]) -> [UInt8] { varint(number << 3 | 2) + varint(payload.count) + payload }
        func text(_ number: Int, _ value: String) -> [UInt8] { field(number, Array(value.utf8)) }
        let invoke = field(AntigravityInvokeRecords.invokeSpecs, text(2, "Reviewer") + text(3, "Review it"))
            + field(AntigravityInvokeRecords.invokeResults, text(1, "child-1") + text(2, "file:///log"))
            + varint(1 << 3) + varint(300)
        let payload = field(AntigravityInvokeRecords.stepMetadata, field(AntigravityInvokeRecords.metadataToolCall, text(1, "call-7")))
            + field(AntigravityInvokeRecords.stepInvokeSubagent, invoke)
        let record = try XCTUnwrap(AntigravityInvokeRecords.decode(payload))
        XCTAssertEqual(record.callID, "call-7")
        XCTAssertEqual(record.children, ["child-1"])
        XCTAssertEqual(record.roles.first?.role, "Reviewer")
        XCTAssertNil(AntigravityInvokeRecords.decode(Array(payload.dropLast(3))), "a cut payload proves nothing")

        // In the session's database, and found by the child it started.
        let root = folder.appendingPathComponent("agy", isDirectory: true)
        let conversations = AntigravityAppData.conversations(root)
        try FileManager.default.createDirectory(at: conversations, withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(conversations.appendingPathComponent("root-1.db").path, &db), SQLITE_OK)
        sqlite3_exec(db, "CREATE TABLE steps (idx INTEGER, step_type INTEGER, step_format INTEGER, step_payload BLOB)", nil, nil, nil)
        var statement: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT INTO steps VALUES (4, 127, 0, ?)", -1, &statement, nil)
        _ = payload.withUnsafeBytes { sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32(payload.count), nil) }
        sqlite3_step(statement)
        sqlite3_finalize(statement)
        sqlite3_close(db)
        XCTAssertEqual(AntigravityInvokeRecords.find(child: "child-1", root: root, session: "root-1")?.callID, "call-7")
        XCTAssertNil(AntigravityInvokeRecords.find(child: "child-2", root: root, session: "root-1"))
        XCTAssertNil(AntigravityInvokeRecords.find(child: "child-1", root: root, session: "../root-1"))
    }

    func testAHugeSkillIsReadOnlyThroughItsFrontmatter() throws {
        let home = folder.appendingPathComponent("home", isDirectory: true)
        let skill = home.appendingPathComponent(".gemini/config/skills/huge", isDirectory: true)
        try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
        let body = String(repeating: "body text\n", count: 300_000)
        try ("---\nname: huge\ndescription: Big one\n---\n" + body).write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let read = try XCTUnwrap(AntigravitySkills.Scan.read(skill.appendingPathComponent("SKILL.md").path, limit: 4096, budget: 8_000_000))
        XCTAssertFalse(read.complete)
        XCTAssertLessThan(read.data.count, 8192, "only the frontmatter's chunk is read")
        let result = AntigravitySkills.discover(cwd: folder, home: home, byteLimit: 4096)
        XCTAssertEqual(result.skills.map(\.name), ["huge"])
        XCTAssertEqual(result.skills.first?.description, "Big one")
        XCTAssertNil(result.skills.first?.text)
        XCTAssertTrue(result.truncated)
    }

    func testAnAntigravityAccountOfItsOwnGetsItsFoldersSignInAndSharedConfig() throws {
        let profile = folder.appendingPathComponent("work-account", isDirectory: true)
        var config = AgentProviderConfig(id: "agy-work", kind: .antigravity, name: "Antigravity (work)")
        XCTAssertNil(AgentProviderLaunch.antigravityProfile(config), "no home: the shared ~/.gemini")
        config.home = profile.path
        XCTAssertEqual(AgentProviderLaunch.antigravityProfile(config)?.path, profile.path)
        let arguments = AgentProviderLaunch.sessionArguments(config)
        XCTAssertEqual(Array(arguments.suffix(4)), ["--gemini-dir", profile.path, "--app-data-dir", "antigravity-cli"])
        XCTAssertEqual(AntigravityAppData.root(arguments: arguments, environment: [:]).path, profile.path + "/antigravity-cli")
        let environment = AgentProviderLaunch.environment(config, base: ["HOME": "/Users/x"])
        XCTAssertEqual(environment["GEMINI_HOME"], profile.path)
        XCTAssertEqual(environment["AGY_ACP_FORCE_FILE_STORAGE"], "1")
        XCTAssertEqual(environment["SSH_CONNECTION"], "127.0.0.1 0 127.0.0.1 0")
        var keyed = config
        keyed.environment = [.init(name: "GEMINI_API_KEY", value: "k")]
        XCTAssertNil(AgentProviderLaunch.environment(keyed, base: [:])["SSH_CONNECTION"], "an API key needs no file sign-in")
        var placed = config
        placed.arguments = ["--gemini-dir", "/elsewhere"]
        XCTAssertNil(AgentProviderLaunch.antigravityProfile(placed), "the provider's own arguments win")

        let shared = folder.appendingPathComponent("user-gemini", isDirectory: true)
        try FileManager.default.createDirectory(at: shared.appendingPathComponent("config/skills/s1"), withIntermediateDirectories: true)
        try "rules".write(to: shared.appendingPathComponent("GEMINI.md"), atomically: true, encoding: .utf8)
        try "{}".write(to: shared.appendingPathComponent("config/mcp_config.json"), atomically: true, encoding: .utf8)
        // agy's empty placeholder is replaced; the account's own file stays.
        try FileManager.default.createDirectory(at: profile.appendingPathComponent("config"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: profile.appendingPathComponent("config/mcp_config.json").path, contents: Data())
        try "mine".write(to: profile.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try "theirs".write(to: shared.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        AgentProviderLaunch.prepareAntigravityProfile(config, userGemini: shared)
        let manager = FileManager.default
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: profile.appendingPathComponent("config/skills").path),
                       shared.appendingPathComponent("config/skills").path)
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: profile.appendingPathComponent("GEMINI.md").path),
                       shared.appendingPathComponent("GEMINI.md").path)
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: profile.appendingPathComponent("config/mcp_config.json").path),
                       shared.appendingPathComponent("config/mcp_config.json").path)
        XCTAssertEqual(try String(contentsOf: profile.appendingPathComponent("AGENTS.md"), encoding: .utf8), "mine")
        XCTAssertFalse(manager.fileExists(atPath: profile.appendingPathComponent("antigravity-cli/skills").path),
                       "nothing is linked to what isn't there")
        XCTAssertEqual(AgentProviderLaunch.signInLocations(config, environment: [:]),
                       [profile.path + "/antigravity-cli/antigravity-oauth-token"])

        // `agy usage` reads the account's own file sign-in, copied into a throwaway home.
        let token = AntigravityAppData.profileRoot(profile).appendingPathComponent(AntigravityAppData.tokenName)
        try FileManager.default.createDirectory(at: token.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "token".write(to: token, atomically: true, encoding: .utf8)
        let usageHome = try XCTUnwrap(AntigravityAppData.usageHome(userHome: folder.appendingPathComponent("nobody"),
                                                                   tokenRoot: AntigravityAppData.profileRoot(profile), temporary: folder))
        XCTAssertEqual(try String(contentsOf: AntigravityAppData.root(home: usageHome).appendingPathComponent(AntigravityAppData.tokenName),
                                  encoding: .utf8), "token")
    }
}
