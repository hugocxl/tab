import CoreGraphics
import Foundation
import TabProtocol
import XCTest
@testable import TabServer

final class ClaudeDeepFeaturesTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("tab-claude-deep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    // MARK: 1. Task list

    func testTaskToolsBuildTheListAndKeepItsOrder() {
        var list = ClaudeTaskList()
        XCTAssertTrue(list.apply(tool: "TaskCreate", input: ["subject": "Draft"], result: ["task": ["id": "1", "subject": "Write tests"]]))
        XCTAssertTrue(list.apply(tool: "TaskCreate", input: ["subject": "Review"], result: "Task #2 created successfully: Review the diff"))
        XCTAssertEqual(list.tasks.map(\.text), ["Write tests", "Review the diff"])
        XCTAssertTrue(list.apply(tool: "TaskUpdate", input: ["taskId": "1", "status": "in_progress"], result: ["success": true]))
        XCTAssertEqual(list.tasks.first?.status, "running")
        XCTAssertFalse(list.apply(tool: "TaskUpdate", input: ["taskId": "1", "status": "completed"], result: ["success": false]),
                       "a refused update changes nothing")
        XCTAssertFalse(list.apply(tool: "TaskUpdate", input: ["taskId": "9", "status": "completed"], result: "Updated task #9"))
        XCTAssertTrue(list.apply(tool: "TaskUpdate", input: ["taskId": "2", "status": "deleted"], result: "Updated task #2 status"))
        XCTAssertEqual(list.tasks.map(\.id), ["1"])
        XCTAssertTrue(list.apply(tool: "TaskList", input: nil, result: ["tasks": [
            ["id": "3", "subject": "Ship", "status": "completed"], ["id": "4", "subject": "Bad", "status": "unknown"]]]))
        XCTAssertEqual(list.tasks, [.init(id: "3", text: "Ship", status: "completed")], "an unknown status is left out")
        let item = list.planItem(listID: "conversation")
        XCTAssertEqual(item.id, "claude-task-list:conversation")
        XCTAssertEqual(item.workContext?.itemType, "todo_list")
        XCTAssertEqual(item.workContext?.planStatus, "completed")
    }

    func testRuntimeProjectsTaskToolsAndAgentCreationsIntoOneLivePlan() throws {
        let recorder = AgentRuntimeRecorder()
        let runtime = ClaudeAgentRuntime { recorder.receive($0) }
        runtime.taskListID = "conversation"
        runtime.receive(["type": "assistant", "message": ["id": "m1", "content": [
            ["type": "tool_use", "id": "t1", "name": "TaskCreate", "input": ["subject": "Write tests", "description": "All areas"]]]]])
        runtime.receive(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "t1", "content": "Task #1 created successfully: Write tests"]]],
                         "tool_use_result": ["task": ["id": "1", "subject": "Write tests"]]])
        // An agent's own TaskCreate result is only text.
        runtime.receive(["type": "user", "parent_tool_use_id": "agent", "message": ["content": [
            ["type": "tool_result", "tool_use_id": "c1", "content": "Task #2 created successfully: Check the build"]]]])
        let plan = try XCTUnwrap(recorder.transcript["claude-task-list:conversation"])
        let steps = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(XCTUnwrap(plan.detail).utf8)) as? [String: Any])["steps"] as? [[String: String]]
        XCTAssertEqual(steps?.map { $0["text"] ?? "" }, ["Write tests", "Check the build"])
        XCTAssertEqual(steps?.map { $0["status"] ?? "" }, ["pending", "pending"])
    }

    func testTaskListIsReadFromItsFolderAndAdoptedFromAnOlderSession() throws {
        let config = scratch.appendingPathComponent("claude", isDirectory: true)
        let old = ClaudeTaskList.directory(configDirectory: config, listID: "session-1")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        for (id, subject, status) in [("10", "Later", "pending"), ("2", "First", "in_progress")] {
            try JSONSerialization.data(withJSONObject: ["id": id, "subject": subject, "status": status])
                .write(to: old.appendingPathComponent(id + ".json"))
        }
        try Data("not json".utf8).write(to: old.appendingPathComponent("broken.json"))
        ClaudeTaskList.adoptSessionList(configDirectory: config, listID: "conv/1", session: "session-1")
        let list = ClaudeTaskList.read(directory: ClaudeTaskList.directory(configDirectory: config, listID: "conv/1"))
        XCTAssertEqual(list.tasks.map(\.text), ["First", "Later"], "numbered tasks sort by number")
        XCTAssertEqual(ClaudeTaskList.listID(conversation: "A b/c"), "A-b-c")
        XCTAssertEqual(ClaudeTaskList.configDirectory(environment: ["CLAUDE_CONFIG_DIR": "conf"], directory: "/work").path, "/work/conf")
        XCTAssertEqual(ClaudeTaskList.configDirectory(environment: [:], directory: nil, home: "/Users/me").path, "/Users/me/.claude")
    }

    // MARK: 2. Live bash output

    func testOutputRootFollowsClaudesMacOSTempFolder() {
        XCTAssertEqual(ClaudeTaskOutputTail.outputRoot(environment: ["TMPDIR": "/var/folders/x"], directory: "/work", uid: 501).path,
                       "/tmp/claude-501", "TMPDIR is ignored on macOS")
        XCTAssertEqual(ClaudeTaskOutputTail.outputRoot(environment: ["CLAUDE_CODE_TMPDIR": "/scratch"], directory: "/work", uid: 501).path,
                       "/scratch/claude-501")
        XCTAssertEqual(ClaudeTaskOutputTail.outputRoot(environment: ["CLAUDE_CODE_TMPDIR": "tmp"], directory: "/work", uid: 7).path,
                       "/work/tmp/claude-7")
    }

    func testReaderKeepsCharactersWholeAcrossReadsSkipsAheadAndRestartsAfterTruncation() throws {
        let file = scratch.appendingPathComponent("task.output")
        let bytes = Array("aé€😀".utf8)
        try Data(bytes.prefix(2)).write(to: file) // "a" and half of "é"
        var reader = ClaudeTaskOutputTail.Reader()
        XCTAssertEqual(reader.read(file), "a")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(bytes.dropFirst(2).prefix(5))) // rest of "é", "€", first byte of "😀"
        XCTAssertEqual(reader.read(file), "é€")
        try handle.write(contentsOf: Data(bytes.suffix(3)))
        try handle.close()
        XCTAssertEqual(reader.read(file), "😀")
        XCTAssertNil(reader.read(file), "nothing new")

        // A writer faster than the reader: only the last 256 KB is read, on a fresh line.
        var big = Data(repeating: UInt8(ascii: "x"), count: 300 * 1024)
        big.append(contentsOf: Array("€end".utf8))
        let cut = big.count - ClaudeTaskOutputTail.maxReadBytes
        big.replaceSubrange(cut - 1..<cut + 2, with: Array("€".utf8)) // the cut lands inside "€"
        try big.write(to: file)
        var fast = ClaudeTaskOutputTail.Reader()
        let text = try XCTUnwrap(fast.read(file))
        XCTAssertTrue(text.hasPrefix("\nx"), "the split character is dropped, not shown as garbage")
        XCTAssertTrue(text.hasSuffix("€end"))
        XCTAssertFalse(text.contains("\u{FFFD}"))

        try Data("new".utf8).write(to: file)
        XCTAssertEqual(fast.read(file), "new", "a truncated file is read from its start")
    }

    func testTailFindsTheTaskFileStreamsAndDrainsOnStop() throws {
        let root = scratch.appendingPathComponent("claude-501", isDirectory: true)
        let tasks = root.appendingPathComponent("-work/session/tasks", isDirectory: true)
        try FileManager.default.createDirectory(at: tasks, withIntermediateDirectories: true)
        let file = tasks.appendingPathComponent("task-1.output")
        try Data("line 1\n".utf8).write(to: file)
        XCTAssertEqual(ClaudeTaskOutputTail.locate(root: root, session: "session", task: "task-1")?.lastPathComponent, "task-1.output")
        XCTAssertNil(ClaudeTaskOutputTail.locate(root: root, session: "../x", task: "task-1"))
        let queue = DispatchQueue(label: "tail-test")
        let collected = Collected()
        let shown = expectation(description: "first output")
        let tail = queue.sync {
            ClaudeTaskOutputTail(root: root, session: "session", task: "task-1", queue: queue) { text in
                collected.append(text)
                if collected.text == "line 1\n" { shown.fulfill() }
            }
        }
        wait(for: [shown], timeout: 3)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("line 2\n".utf8))
        try handle.close()
        queue.sync { tail.stop() }
        XCTAssertEqual(collected.text, "line 1\nline 2\n", "the final drain reads what came after the last poll")
    }

    func testForegroundShellReportsItsTaskAndShowsLiveOutputUntilItsResult() throws {
        let recorder = AgentRuntimeRecorder()
        let runtime = ClaudeAgentRuntime { recorder.receive($0) }
        var started: [String] = []
        var settled: [String] = []
        runtime.onForegroundShell = { task, tool in started.append(task + ":" + tool) }
        runtime.onToolSettled = { settled.append($0) }
        runtime.receive(["type": "assistant", "message": ["id": "m1", "content": [
            ["type": "tool_use", "id": "bash", "name": "Bash", "input": ["command": "make"]]]]])
        runtime.receive(["type": "system", "subtype": "task_started", "task_id": "b1", "task_type": "local_bash", "tool_use_id": "bash"])
        runtime.receive(["type": "system", "subtype": "task_started", "task_id": "b2", "task_type": "local_bash", "tool_use_id": "bg", "is_backgrounded": true])
        XCTAssertEqual(started, ["b1:bash"], "a background shell has its own file and notification")
        runtime.appendLiveOutput(toolUseID: "bash", text: "compiling\n")
        XCTAssertEqual(recorder.transcript["bash"]?.tool?.output, "compiling\n")
        runtime.receive(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "bash", "content": "done"]]]])
        XCTAssertEqual(settled, ["bash"])
        XCTAssertEqual(recorder.transcript["bash"]?.tool?.output, "done")
        runtime.appendLiveOutput(toolUseID: "bash", text: "late")
        XCTAssertEqual(recorder.transcript["bash"]?.tool?.output, "done", "output after the result is ignored")
    }

    // MARK: 3. Auto-memory rollback

    private func entry(_ uuid: String, parent: String?, result: [String: Any]? = nil, sidechain: Bool = false) throws -> String {
        var object: [String: Any] = ["uuid": uuid, "type": "user", "message": ["content": "x"]]
        object["parentUuid"] = parent ?? NSNull()
        if let result { object["toolUseResult"] = result }
        if sidechain { object["isSidechain"] = true }
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    func testRewindRestoresEditedNotesAndRemovesCreatedOnesButKeepsChangedOnes() throws {
        let config = scratch.appendingPathComponent("claude", isDirectory: true)
        let project = "/work/app"
        let memory = ClaudeAutoMemoryRollback.memoryDirectory(configDirectory: config, directory: project)
        try FileManager.default.createDirectory(at: memory, withIntermediateDirectories: true)
        let edited = memory.appendingPathComponent("prefs.md").path
        let created = memory.appendingPathComponent("new.md").path
        let changed = memory.appendingPathComponent("other.md").path
        let outside = config.appendingPathComponent("elsewhere.md").path
        let lines = [
            try entry("a", parent: nil),
            try entry("b", parent: "a", result: ["filePath": edited, "originalFile": "---\nmodified: 1\n---\nold", "content": "---\nmodified: 2\n---\nmid"]),
            try entry("c", parent: "b", result: ["filePath": edited, "originalFile": "---\nmodified: 2\n---\nmid",
                                                  "oldString": "mid", "newString": "new"]),
            try entry("side", parent: "c", result: ["filePath": changed, "originalFile": NSNull(), "content": "agent"], sidechain: true),
            try entry("d", parent: "c", result: ["filePath": created, "originalFile": NSNull(), "content": "made"]),
            try entry("e", parent: "d", result: ["filePath": changed, "originalFile": "before", "content": "after"]),
            try entry("f", parent: "e", result: ["filePath": outside, "originalFile": "x", "content": "y"]),
        ]
        let isMemory = { ClaudeAutoMemoryRollback.isMemoryPath($0, memory: memory) }
        let restores = ClaudeAutoMemoryRollback.restores(lines: lines, head: nil, cursor: "a", isMemoryPath: isMemory)
        XCTAssertEqual(Set(restores.map(\.path)), [edited, created, changed])
        XCTAssertEqual(restores.first { $0.path == edited }?.restore, "---\nmodified: 1\n---\nold", "the oldest removed write's original")
        XCTAssertNil(restores.first { $0.path == created }?.restore)

        // Claude stamped a new `modified:` after its write; someone else changed the other note.
        try "---\nmodified: 3\n---\nnew".write(toFile: edited, atomically: true, encoding: .utf8)
        try "made".write(toFile: created, atomically: true, encoding: .utf8)
        try "edited by hand".write(toFile: changed, atomically: true, encoding: .utf8)
        let outcome = ClaudeAutoMemoryRollback.apply(restores, memory: memory)
        XCTAssertEqual(outcome.restored, [edited])
        XCTAssertEqual(outcome.deleted, [created])
        XCTAssertEqual(outcome.skipped, [changed])
        XCTAssertEqual(try String(contentsOfFile: edited, encoding: .utf8), "---\nmodified: 1\n---\nold")
        XCTAssertFalse(FileManager.default.fileExists(atPath: created))
        XCTAssertEqual(try String(contentsOfFile: changed, encoding: .utf8), "edited by hand")
    }

    func testRewindUndoesNothingWhenItCantReachTheRewindPointOrAnotherSessionInterleaved() throws {
        let memory = scratch.appendingPathComponent("memory", isDirectory: true)
        let note = memory.appendingPathComponent("n.md").path
        let lines = [
            try entry("a", parent: nil),
            try entry("b", parent: "a", result: ["filePath": note, "originalFile": "v1", "content": "v2"]),
            try entry("c", parent: "b", result: ["filePath": note, "originalFile": "v2-elsewhere", "content": "v3"]),
        ]
        let isMemory = { ClaudeAutoMemoryRollback.isMemoryPath($0, memory: memory) }
        XCTAssertTrue(ClaudeAutoMemoryRollback.restores(lines: lines, head: "c", cursor: "missing", isMemoryPath: isMemory).isEmpty)
        let restores = ClaudeAutoMemoryRollback.restores(lines: lines, head: "c", cursor: "a", isMemoryPath: isMemory)
        XCTAssertEqual(restores, [.init(path: note, expected: "v3", restore: "v2-elsewhere")],
                       "only the writes after another session's are undone")
        XCTAssertFalse(ClaudeAutoMemoryRollback.isMemoryPath(memory.path, memory: memory))
        XCTAssertFalse(ClaudeAutoMemoryRollback.isMemoryPath(memory.path + "/../x.md", memory: memory))
        XCTAssertEqual(ClaudeAutoMemoryRollback.withoutModifiedStamp("---\nname: a\n  modified: 5\n---\nbody modified: 6"),
                       "---\nname: a\n\n---\nbody modified: 6")
    }

    // MARK: 4. Monitors, wakeups, crons and agents

    func testHoldsKeepTheProcessForMonitorsWakeupsAndCrons() {
        var holds = ClaudeBackgroundHolds()
        holds.toolUse(id: "m", name: "Monitor", input: nil)
        XCTAssertTrue(holds.taskStarted(taskID: "task-m", toolUseID: "m"))
        XCTAssertFalse(holds.taskStarted(taskID: "task-x", toolUseID: "other"))
        XCTAssertTrue(holds.holds())
        holds.backgroundTasks(["unrelated"])
        XCTAssertFalse(holds.holds(), "a monitor missing from Claude's task list has ended")

        let now = Date(timeIntervalSince1970: 1_000_000)
        holds.toolUse(id: "w", name: "ScheduleWakeup", input: nil)
        holds.toolResult(id: "w", result: ["scheduledFor": (now.timeIntervalSince1970 + 600) * 1000], failed: false)
        XCTAssertTrue(holds.holds(now: now))
        XCTAssertTrue(holds.holds(now: now.addingTimeInterval(700)), "slack after the due time")
        XCTAssertFalse(holds.holds(now: now.addingTimeInterval(800)))
        holds.turnStarted(now: now.addingTimeInterval(100))
        XCTAssertNotNil(holds.wakeupAt, "a turn well before the wakeup is something else")
        holds.turnStarted(now: now.addingTimeInterval(500))
        XCTAssertNil(holds.wakeupAt, "Claude fires a wakeup up to two minutes early")
        holds.toolUse(id: "w2", name: "ScheduleWakeup", input: nil)
        holds.toolResult(id: "w2", result: ["scheduledFor": 0], failed: false)
        XCTAssertNil(holds.wakeupAt, "stop: true reports 0")

        holds.toolUse(id: "c", name: "CronCreate", input: nil)
        holds.toolResult(id: "c", result: ["id": "cron-1"], failed: false)
        XCTAssertTrue(holds.holds(now: now))
        holds.toolUse(id: "d", name: "CronDelete", input: ["id": "cron-1"])
        XCTAssertFalse(holds.holds(now: now))
        holds.sessionCrons([["id": "cron-2"]])
        XCTAssertEqual(holds.crons, ["cron-2"])
    }

    func testNestedAgentsForkedSkillsAndResumedAgentsGoToTheRightRows() throws {
        let recorder = AgentRuntimeRecorder()
        let runtime = ClaudeAgentRuntime { recorder.receive($0) }
        runtime.receive(["type": "system", "subtype": "task_started", "task_id": "agent-1", "task_type": "local_agent", "tool_use_id": "launch",
                         "description": "Research", "spawn_depth": 1])
        runtime.receive(["type": "system", "subtype": "task_started", "task_id": "inner", "task_type": "local_agent", "tool_use_id": "inner-call",
                         "description": "Inner", "spawn_depth": 2])
        XCTAssertEqual(recorder.subagentLists.last?.map(\.id), ["agent-1"], "an agent's own agent isn't the conversation's")
        runtime.receive(["type": "system", "subtype": "task_notification", "task_id": "inner", "status": "completed", "summary": "x"])
        XCTAssertEqual(recorder.subagentLists.last?.first?.status, .running, "its end retires nothing at the top")
        XCTAssertEqual(runtime.foregroundAgentTools, ["launch"])

        runtime.receive(["type": "system", "subtype": "task_started", "task_id": "skill", "task_type": "local_agent", "description": "/review"])
        XCTAssertEqual(recorder.subagentLists.last?.first { $0.id == "skill" }?.toolUseID, "forked-command-review")
        runtime.receive(["type": "assistant", "parent_tool_use_id": "forked-command-review", "message": ["id": "s1", "content": [
            ["type": "text", "text": "Reviewing"]]]])
        XCTAssertTrue(recorder.snapshot.contains { if case .subagentSteps("forked-command-review", let items) = $0 { return !items.isEmpty }; return false })

        runtime.receive(["type": "system", "subtype": "task_notification", "task_id": "agent-1", "status": "completed", "summary": "done"])
        runtime.receive(["type": "assistant", "message": ["id": "m2", "content": [
            ["type": "tool_use", "id": "send", "name": "SendMessage", "input": ["to": "agent-1", "message": "More"]]]]])
        runtime.receive(["type": "system", "subtype": "task_started", "task_id": "agent-1", "task_type": "local_agent", "tool_use_id": "send", "description": "More"])
        XCTAssertEqual(recorder.subagentLists.last?.first { $0.id == "agent-1" }?.toolUseID, "launch", "a resumed agent keeps its launch row")
        runtime.receive(["type": "assistant", "parent_tool_use_id": "send", "message": ["id": "r1", "content": [["type": "text", "text": "Resumed"]]]])
        let steps = recorder.snapshot.compactMap { event -> String? in if case .subagentSteps(let id, _) = event { return id }; return nil }
        XCTAssertEqual(steps.last, "launch")
        XCTAssertEqual(ClaudeAgentRuntime.launchedAgentID("Report\nagentId: a1b2 (use SendMessage with to: 'a1b2' to continue)"), "a1b2")
        XCTAssertNil(ClaudeAgentRuntime.launchedAgentID("agentId: a1b2"))
    }

    func testSteeringMovesAForegroundAgentToTheBackgroundFirst() async throws {
        let recorder = AgentRuntimeRecorder()
        let fixture = try AgentRuntimeFixture("""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"system","subtype":"task_started","task_id":"a1","task_type":"local_agent","tool_use_id":"toolu_agent","description":"Explore"}'
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"2","response":{}}}'
        take
        emit '{"type":"result","subtype":"success","is_error":false,"result":"ok"}'
        hold
        """)
        defer { fixture.remove() }
        let runtime = fixture.runtime(.claude, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.send(text: "Explore", model: nil)
        try await waitUntil { recorder.subagentLists.last?.isEmpty == false }
        try await runtime.steer(text: "Also check tests", attachments: [])
        try await waitUntil { ((try? fixture.messages()) ?? []).count >= 4 }
        let sent = try fixture.messages()
        guard sent.count == 4 else { return XCTFail("sent \(sent.count) messages") }
        let background = try XCTUnwrap(sent[2]["request"] as? [String: Any])
        XCTAssertEqual(background["subtype"] as? String, "background_tasks")
        XCTAssertEqual(background["tool_use_id"] as? String, "toolu_agent")
        XCTAssertEqual(sent[3]["type"] as? String, "user")
        XCTAssertEqual(sent[3]["priority"] as? String, "next")
    }

    // MARK: 5. Workflows

    func testWorkflowProgressMergesWithoutGoingBackwards() {
        let start: [String: Any] = ["workflow_progress": [
            ["type": "workflow_phase", "index": 0, "title": "Review"],
            ["type": "workflow_agent", "index": 0, "label": "bugs", "state": "start", "startedAt": 10, "phaseTitle": "Review"],
            ["type": "workflow_agent", "index": 1, "label": "perf", "state": "start"],
        ], "usage": ["total_tokens": 100, "tool_uses": 3]]
        var workflow = ClaudeWorkflowProgress.merge(nil, name: "review-changes", message: start)
        XCTAssertEqual(workflow?.agents.map(\.state), [.running, .queued], "scheduled without a slot is queued")
        workflow = ClaudeWorkflowProgress.merge(workflow, message: ["workflow_progress": [
            ["type": "workflow_agent", "index": 0, "label": "bugs", "state": "done", "resultPreview": "2 findings"]]])
        workflow = ClaudeWorkflowProgress.merge(workflow, message: ["workflow_progress": [
            ["type": "workflow_agent", "index": 0, "label": "bugs", "state": "start", "startedAt": 11]]])
        XCTAssertEqual(workflow?.agents.first?.state, .completed, "a stale snapshot doesn't reopen a finished agent")
        workflow = ClaudeWorkflowProgress.merge(workflow, message: ["workflow_progress": [
            ["type": "workflow_agent", "index": 0, "label": "bugs", "state": "start", "startedAt": 12, "attempt": 2]]])
        XCTAssertEqual(workflow?.agents.first?.state, .running, "a retry starts the agent again")
        XCTAssertEqual(workflow?.agents.first?.phaseTitle, "Review", "and keeps its phase")
        XCTAssertNil(workflow?.agents.first?.result)
        XCTAssertEqual(workflow?.name, "review-changes")
        XCTAssertEqual(workflow?.totalTokens, 100)
        XCTAssertNil(ClaudeWorkflowProgress.merge(nil, message: ["usage": ["total_tokens": 5]]), "usage alone is no workflow")
        XCTAssertEqual(ClaudeWorkflowProgress.runHandles(["taskType": "local_workflow", "runId": "r1", "transcriptDir": "/t", "scriptPath": "/s.js"]),
                       .init(runID: "r1", transcriptDirectory: "/t", scriptPath: "/s.js"))
        XCTAssertNil(ClaudeWorkflowProgress.runHandles(["taskType": "local_agent", "runId": "r1"]))
    }

    func testWorkflowTaskShowsItsMembersAsSteps() throws {
        let recorder = AgentRuntimeRecorder()
        let runtime = ClaudeAgentRuntime { recorder.receive($0) }
        runtime.receive(["type": "system", "subtype": "task_started", "task_id": "wf", "task_type": "local_workflow",
                         "tool_use_id": "launch-wf", "workflow_name": "review-changes", "description": "Workflow"])
        let agent = try XCTUnwrap(recorder.subagentLists.last?.first)
        XCTAssertEqual(agent.description, "review-changes")
        XCTAssertEqual(agent.agentType, "Workflow")
        runtime.receive(["type": "system", "subtype": "task_progress", "task_id": "wf", "workflow_progress": [
            ["type": "workflow_agent", "index": 0, "label": "bugs", "state": "done", "phaseTitle": "Review"],
            ["type": "workflow_agent", "index": 1, "label": "perf", "state": "start", "startedAt": 5, "phaseTitle": "Review"]]])
        let steps = recorder.snapshot.compactMap { event -> [AgentChatItem]? in
            if case .subagentSteps("launch-wf", let items) = event { return items }; return nil
        }.last
        XCTAssertEqual(steps?.map(\.text), ["bugs", "perf"])
        XCTAssertEqual(steps?.map(\.isComplete), [true, false])
        XCTAssertEqual(recorder.subagentLists.last?.first?.activity, "Review: 1 of 2 agents done")
    }

    // MARK: 6. Resume, dialogs, permissions and titles

    private func transcriptLine(_ type: String, _ uuid: String, content: Any, extra: [String: Any] = [:]) throws -> String {
        var object: [String: Any] = ["type": type, "uuid": uuid, "message": ["content": content]]
        object.merge(extra) { _, new in new }
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    func testResumeLeavesOutAnInterruptedTurnsAbortRows() throws {
        let lines = [
            try transcriptLine("user", "u1", content: "Do it"),
            try transcriptLine("assistant", "a1", content: [["type": "tool_use", "id": "t", "name": "Bash"]]),
            try transcriptLine("user", "q1", content: "steer", extra: ["isQueuedCommand": true]),
            try transcriptLine("user", "r1", content: [["type": "tool_result", "tool_use_id": "t", "is_error": true,
                                                        "content": "The user doesn't want to proceed with this tool use. Stop."]]),
            try transcriptLine("user", "i1", content: [["type": "text", "text": "[Request interrupted by user for tool use]"]]),
        ]
        let messages = ClaudeSessionTranscript.messages(lines)
        XCTAssertEqual(ClaudeSessionTranscript.resumeAt(messages), "a1", "queued commands are passed over")
        let plan = ClaudeSessionTranscript.resumePlan(messages, environment: [:])
        XCTAssertEqual(plan.environment["CLAUDE_CODE_RESUME_INTERRUPTED_TURN"], "1")
        XCTAssertEqual(plan.environment["CLAUDE_CODE_RESUME_REASON"], "user_resume")
        XCTAssertEqual(plan.environment["MCP_CONNECTION_NONBLOCKING"], "0")
        XCTAssertNil(ClaudeSessionTranscript.resumePlan(messages, environment: ["MCP_CONNECTION_NONBLOCKING": "1"]).environment["MCP_CONNECTION_NONBLOCKING"])
        let whole = Array(lines.prefix(2))
        XCTAssertNil(ClaudeSessionTranscript.resumeAt(ClaudeSessionTranscript.messages(whole)))
        XCTAssertNil(ClaudeSessionTranscript.resumePlan(ClaudeSessionTranscript.messages(whole), environment: [:]).environment["CLAUDE_CODE_RESUME_INTERRUPTED_TURN"])
        let failed = whole + [try transcriptLine("assistant", "s1", content: "API Error", extra: ["message": ["model": "<synthetic>", "content": "x"]])]
        XCTAssertTrue(ClaudeSessionTranscript.endsOnFailedRequest(ClaudeSessionTranscript.messages(failed)))
    }

    func testUnseenMessagesNeedAnAnchorAndIgnoreAbortRows() throws {
        let lines = [
            try transcriptLine("user", "u1", content: "Hi"),
            try transcriptLine("assistant", "a1", content: "Hello"),
        ]
        XCTAssertNil(ClaudeSessionTranscript.hasUnseenMessages(lines, emitted: ["other"]))
        XCTAssertEqual(ClaudeSessionTranscript.hasUnseenMessages(lines, emitted: ["a1"]), false)
        XCTAssertEqual(ClaudeSessionTranscript.hasUnseenMessages(lines + [try transcriptLine("user", "i", content: "[Request interrupted by user]")],
                                                                 emitted: ["a1"]), false)
        XCTAssertEqual(ClaudeSessionTranscript.hasUnseenMessages(lines + [try transcriptLine("user", "t1", content: "From the terminal")],
                                                                 emitted: ["a1"]), true)
    }

    func testResumingAnInterruptedSessionResumesBeforeItsAbortRows() async throws {
        let config = scratch.appendingPathComponent("config", isDirectory: true)
        let recorder = AgentRuntimeRecorder()
        let fixture = try AgentRuntimeFixture("""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"result","subtype":"success","is_error":false,"result":"ok"}'
        hold
        """)
        defer { fixture.remove() }
        let file = try XCTUnwrap(ClaudeSessionTranscript.file(configDirectory: config, directory: fixture.directory.path, session: "sess"))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try [try transcriptLine("user", "u1", content: "Go"), try transcriptLine("assistant", "a1", content: "Working"),
             try transcriptLine("user", "i1", content: "[Request interrupted by user]")].joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        let runtime = fixture.runtime(.claude, recorder: recorder, resume: "sess")
        defer { runtime.stop() }
        runtime.prepare(AgentLaunch(environment: ["CLAUDE_CONFIG_DIR": config.path, "TAB_AGENT_ID": "conversation-1"]))
        try await runtime.send(text: "Continue", model: nil)
        let arguments = try XCTUnwrap(fixture.launches().first).split(separator: "\n").map(String.init)
        let at = try XCTUnwrap(arguments.firstIndex(of: "--resume-session-at"))
        XCTAssertEqual(arguments[at + 1], "a1")
        let initialize = try XCTUnwrap(try fixture.messages().first?["request"] as? [String: Any])
        XCTAssertEqual(initialize["supportedDialogKinds"] as? [String], ["resume_return"])
    }

    func testResumeCompactionDialogIsAnsweredAndTitlesArrive() async throws {
        XCTAssertEqual(AgentRuntime.claudeDialogResponse(["dialog_kind": "resume_return", "payload": [:]])?["result"] as? String, "continue")
        XCTAssertNil(AgentRuntime.claudeDialogResponse(["dialog_kind": "refusal_fallback_prompt"]), "an undeclared kind is never answered")
        let recorder = AgentRuntimeRecorder()
        let fixture = try AgentRuntimeFixture("""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"system","subtype":"session_title_changed","title":"Fix the build"}'
        emit '{"type":"control_request","request_id":"d1","request":{"subtype":"request_user_dialog","dialog_kind":"resume_return","payload":{"sessionAgeMinutes":90}}}'
        take
        emit '{"type":"result","subtype":"success","is_error":false,"result":"ok"}'
        hold
        """)
        defer { fixture.remove() }
        let runtime = fixture.runtime(.claude, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.send(text: "Go", model: nil)
        try await waitUntil { recorder.statuses.last == .idle }
        let answer = try XCTUnwrap(try fixture.messages().last?["response"] as? [String: Any])
        XCTAssertEqual(answer["request_id"] as? String, "d1")
        XCTAssertEqual((answer["response"] as? [String: Any])?["behavior"] as? String, "completed")
        XCTAssertTrue(recorder.snapshot.contains { if case .sessionTitle("Fix the build") = $0 { return true }; return false })
    }

    func testSettingsLayersTurnModesOffWithLaterLayersWinning() throws {
        let config = scratch.appendingPathComponent("config", isDirectory: true)
        let project = scratch.appendingPathComponent("project", isDirectory: true)
        let managed = scratch.appendingPathComponent("managed", isDirectory: true)
        for folder in [config, project.appendingPathComponent(".claude"), managed] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try "{ // user settings\n \"disableAutoMode\": \"disable\", }".write(to: config.appendingPathComponent("settings.json"),
                                                                              atomically: true, encoding: .utf8)
        try #"{"disableAutoMode": false}"#.write(to: project.appendingPathComponent(".claude/settings.local.json"), atomically: true, encoding: .utf8)
        var lockouts = ClaudeSettingsLayers.lockouts(configDirectory: config, directory: project.path, arguments: [], managed: managed)
        XCTAssertTrue(lockouts.autoModeDisabled, "a repository's layer can't lift the person's lockout")
        try #"{"disableAutoMode": false}"#.write(to: config.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        try #"{"disableBypassPermissionsMode": "disable"}"#.write(to: project.appendingPathComponent(".claude/settings.json"),
                                                                     atomically: true, encoding: .utf8)
        lockouts = ClaudeSettingsLayers.lockouts(configDirectory: config, directory: project.path, arguments: [], managed: managed)
        XCTAssertFalse(lockouts.autoModeDisabled, "the person's own layer turns it back on")
        XCTAssertTrue(lockouts.bypassPermissionsDisabled, "a repository may still turn a mode off")
        try FileManager.default.removeItem(at: project.appendingPathComponent(".claude/settings.json"))
        lockouts = ClaudeSettingsLayers.lockouts(configDirectory: config, directory: project.path,
            arguments: ["--settings", #"{"permissions":{"disableBypassPermissionsMode":"disable"}}"#], managed: managed)
        XCTAssertTrue(lockouts.bypassPermissionsDisabled)
        try #"{"permissions": {"disableAutoMode": "disable"}}"#.write(to: config.appendingPathComponent("remote-settings.json"), atomically: true, encoding: .utf8)
        XCTAssertTrue(ClaudeSettingsLayers.lockouts(configDirectory: config, directory: project.path, arguments: [], managed: managed).autoModeDisabled,
                      "the organization's settings come after the person's")
        XCTAssertEqual(ClaudeSettingsLayers.lenient(#"{"a": "http://x", /* c */ "b": [1,2,],}"#), #"{"a": "http://x",  "b": [1,2]}"#)
        XCTAssertEqual(ClaudeSettingsLayers.withoutANSI("\u{1B}[31mBlocked\u{1B}[0m by hook"), "Blocked by hook")
    }

    func testApprovalsHonourSuppressedRulesAndCleanReasons() {
        let origin = AgentRequestOrigin(providerRequestID: "r")
        let request: [String: Any] = ["tool_name": "Bash", "input": ["command": "git status"], "decision_reason": "\u{1B}[1mHook\u{1B}[0m asked",
                                      "suppress_always_allow_rule": true]
        let presented = AgentProviderRequests.claude(request, origin: origin)
        XCTAssertFalse(presented.request.decisions.contains { $0.kind == .allowAlways })
        XCTAssertEqual(presented.request.summary, "Hook asked")
    }

    // MARK: 7. Skills

    func testSkillDiscoveryFindsManagedProjectPluginAndSyncedSkillsAndHonoursOverrides() throws {
        let home = scratch.appendingPathComponent("home", isDirectory: true)
        let config = home.appendingPathComponent(".claude", isDirectory: true)
        let project = scratch.appendingPathComponent("project", isDirectory: true)
        let managed = scratch.appendingPathComponent("managed", isDirectory: true)
        func skill(_ folder: URL, _ text: String = "---\ndescription: d\n---\nBody") throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try text.write(to: folder.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        }
        try skill(managed.appendingPathComponent(".claude/skills/policy"))
        try skill(config.appendingPathComponent("skills/mine"))
        try skill(config.appendingPathComponent("skills/hidden"))
        try skill(config.appendingPathComponent("skills/private"), "---\ndisable-model-invocation: true\n---\nBody")
        try skill(project.appendingPathComponent(".claude/skills/mine"), "---\ndescription: shadowed\n---\n")
        try skill(project.appendingPathComponent("extra/.claude/skills/added"))
        // An installed plugin from a marketplace whose entry lists its skills.
        let plugin = scratch.appendingPathComponent("plugin", isDirectory: true)
        try skill(plugin.appendingPathComponent("tools/lint"))
        try skill(plugin.appendingPathComponent("skills/unused"))
        try FileManager.default.createDirectory(at: plugin.appendingPathComponent(".claude-plugin"), withIntermediateDirectories: true)
        try #"{"name":"devkit"}"#.write(to: plugin.appendingPathComponent(".claude-plugin/plugin.json"), atomically: true, encoding: .utf8)
        let market = scratch.appendingPathComponent("market", isDirectory: true)
        try FileManager.default.createDirectory(at: market.appendingPathComponent(".claude-plugin"), withIntermediateDirectories: true)
        try #"{"plugins":[{"name":"devkit","source":"./","skills":["tools"]}]}"#.write(to: market.appendingPathComponent(".claude-plugin/marketplace.json"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: config.appendingPathComponent("plugins"), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["plugins": ["devkit@market": [["scope": "user", "installPath": plugin.path]]]])
            .write(to: config.appendingPathComponent("plugins/installed_plugins.json"))
        try JSONSerialization.data(withJSONObject: ["market": ["installLocation": market.path]])
            .write(to: config.appendingPathComponent("plugins/known_marketplaces.json"))
        try JSONSerialization.data(withJSONObject: ["enabledPlugins": ["devkit@market": true],
                                                    "skillOverrides": ["hidden": "off", "mine": "user-invocable-only"]])
            .write(to: config.appendingPathComponent("settings.json"))
        // claude.ai skills synced for the signed-in account.
        let org = "11111111-2222-3333-4444-555555555555", account = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        try JSONSerialization.data(withJSONObject: ["oauthAccount": ["organizationUuid": org, "accountUuid": account]])
            .write(to: home.appendingPathComponent(".claude.json"))
        let bucket = org + "_" + account
        try skill(config.appendingPathComponent("skills/synced/\(bucket)/pdf"))
        try Data().write(to: config.appendingPathComponent("skills/synced/.bucket-\(bucket)"))

        let skills = ClaudeSkills.discover(configDirectory: config, directory: project.path, arguments: ["--add-dir", "extra", "--verbose"],
                                           environment: [:], home: home.path, managed: managed)
        let byName = Dictionary(uniqueKeysWithValues: skills.map { ($0.name, $0) })
        XCTAssertEqual(Set(byName.keys), ["policy", "mine", "hidden", "private", "added", "devkit:lint", "anthropic-skills:pdf"])
        XCTAssertEqual(byName["mine"]?.scope, .user, "the user's skill wins over the project's of the same name")
        XCTAssertEqual(byName["mine"]?.userInvocationOnly, true)
        XCTAssertEqual(byName["hidden"]?.enabled, false)
        XCTAssertEqual(byName["private"]?.userInvocationOnly, true)
        XCTAssertNil(byName["devkit:unused"], "a marketplace entry's skills list replaces the default folder")
        XCTAssertEqual(ClaudeSkills.addDirectories(["--add-dir", "a", "b", "--model", "x", "--add-dir=c"]), ["a", "b", "c"])
        XCTAssertEqual(ClaudeSkills.pluginDirectories(["--plugin-dir", "p", "--plugin-dir=q"]), ["p", "q"])
        XCTAssertEqual(ClaudeSkills.syncedFolderName("My: plugin. "), "My_ plugin")
    }

    func testNativeSkillDispatchPutsTheLastSkillAtTheStartOfTheLastTextBlock() {
        let skills: [String: ClaudeSkills.Skill] = [
            "plan": .init(name: "plan", path: "/s/plan/SKILL.md", scope: .user, userInvocationOnly: true),
            "review": .init(name: "review", path: "/s/review/SKILL.md", scope: .user),
        ]
        let dispatch = ClaudeSkills.dispatch("Use $plan then $review the diff\n", skills: skills)
        XCTAssertEqual(dispatch?.commandText, "/review the diff")
        XCTAssertEqual(dispatch?.leadingText,
                       "Use /plan [The user invoked this skill. Follow the instructions at: /s/plan/SKILL.md] then /review the diff")
        XCTAssertNil(ClaudeSkills.dispatch("$review now", skills: skills)?.leadingText, "a mention that opens the prompt needs nothing before it")
        XCTAssertNil(ClaudeSkills.dispatch("costs $5 and $unknown", skills: skills))
        XCTAssertNil(ClaudeSkills.dispatch("history $review\nnew", skills: skills, mentionsFrom: 12))

        let image = StagedAgentAttachment(attachment: AgentChatAttachment(id: "i", name: "shot.png", mimeType: "image/png", data: Data([1, 2, 3])),
                                          url: URL(fileURLWithPath: "/tmp/shot.png"))
        let content = AgentAttachments.claudeContent(text: "/review focus on tests", attachments: [image]) as? [[String: Any]]
        XCTAssertEqual(content?.map { $0["type"] as? String ?? "" }, ["text", "image", "text"])
        XCTAssertEqual(content?.last?["text"] as? String, "/review focus on tests")
        XCTAssertTrue((content?.first?["text"] as? String)?.contains("shot.png") == true)
        let plain = AgentAttachments.claudeContent(text: "Look at this", attachments: [image]) as? [[String: Any]]
        XCTAssertEqual(plain?.map { $0["type"] as? String ?? "" }, ["text", "image"])
    }

    // MARK: 8. Elicitations, server tools, routes and attachment budgets

    func testElicitationIsShownAsAFormAndAnsweredWithItsContent() async throws {
        let params = AgentRuntime.claudeElicitationParams(["mcp_server_name": "linear", "display_name": "Linear", "message": "Pick a team",
                                                           "requested_schema": ["type": "object"]])
        XCTAssertEqual(params["serverName"] as? String, "Linear")
        XCTAssertEqual(params["mode"] as? String, "form")
        let recorder = AgentRuntimeRecorder()
        let fixture = try AgentRuntimeFixture("""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"control_request","request_id":"e1","request":{"subtype":"elicitation","mcp_server_name":"linear","message":"Pick a team","mode":"form","requested_schema":{"type":"object","properties":{"team":{"type":"string","enum":["core","web"]}},"required":["team"]}}}'
        take
        emit '{"type":"result","subtype":"success","is_error":false,"result":"ok"}'
        hold
        """)
        defer { fixture.remove() }
        let runtime = fixture.runtime(.claude, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.send(text: "File it", model: nil)
        try await waitUntil { recorder.transcript["e1"]?.questionnaire != nil }
        let form = try XCTUnwrap(recorder.transcript["e1"]?.questionnaire)
        let question = try XCTUnwrap(form.questions.first)
        try await runtime.decide(request: "e1", decision: "accept", answers: [question.id: ["core"]])
        try await waitUntil { recorder.statuses.last == .idle }
        let answer = try XCTUnwrap(try fixture.messages().last?["response"] as? [String: Any])
        XCTAssertEqual(answer["request_id"] as? String, "e1")
        let response = try XCTUnwrap(answer["response"] as? [String: Any])
        XCTAssertEqual(response["action"] as? String, "accept")
        XCTAssertEqual((response["content"] as? [String: Any])?["team"] as? String, "core")
        XCTAssertEqual(recorder.transcript["e1"]?.isComplete, true)
    }

    func testServerToolResultsCompleteTheirRowsAndToolMetaNamesThem() throws {
        let recorder = AgentRuntimeRecorder()
        let runtime = ClaudeAgentRuntime { recorder.receive($0) }
        runtime.receive(["type": "assistant", "message": ["id": "m1", "content": [
            ["type": "server_tool_use", "id": "srv", "name": "web_search", "input": ["query": "swift"]],
            ["type": "web_search_tool_result", "tool_use_id": "srv", "content": [
                ["type": "web_search_result", "title": "Swift.org", "url": "https://swift.org"]]],
            ["type": "server_tool_use", "id": "fetch", "name": "web_fetch", "input": ["url": "https://x"]],
            ["type": "web_fetch_tool_result", "tool_use_id": "fetch", "content": ["type": "web_fetch_tool_error", "error_code": "url_not_accessible"]],
            ["type": "tool_use", "id": "mcp", "name": "mcp__linear__create_issue", "input": [:]],
        ]], "tool_use_meta": [["id": "mcp", "display_name": "Create issue", "server_display_name": "Linear"]]])
        let search = try XCTUnwrap(recorder.transcript["srv"])
        XCTAssertTrue(search.isComplete)
        XCTAssertEqual(search.tool?.status, .completed)
        XCTAssertEqual(search.tool?.webResults?.first?.url, "https://swift.org")
        XCTAssertEqual(recorder.transcript["fetch"]?.tool?.status, .failed)
        XCTAssertEqual(recorder.transcript["fetch"]?.tool?.output, "Failed: url not accessible")
        XCTAssertEqual(recorder.transcript["mcp"]?.text, "Linear: Create issue")
        XCTAssertEqual(recorder.transcript["mcp"]?.tool?.name, "mcp__linear__create_issue", "the tool keeps its own name")
    }

    func testCloudRoutesToolSearchAndGatewayWait() {
        let routes = ClaudeCodeModelRoutes.routes(catalog: ["claude-opus-5-5", "claude-sonnet-5-5"], reported: [
            .init(value: "default", resolvedModel: "us.anthropic.claude-opus-5-5-v1:0"),
            .init(value: "opus[1m]", resolvedModel: "us.anthropic.claude-opus-5-5-v1:0[1m]"),
            .init(value: "claude-sonnet-5-5@20261001", resolvedModel: nil),
            .init(value: "claude-haiku-5-5", resolvedModel: nil),
        ])
        XCTAssertEqual(routes, ["claude-opus-5-5": "opus", "claude-sonnet-5-5": "claude-sonnet-5-5@20261001"])
        XCTAssertEqual(ClaudeCodeModelRoutes.route("claude-opus-5-5[1m]", routes: routes), "opus[1m]")
        XCTAssertEqual(ClaudeCodeModelRoutes.route("claude-haiku-5-5", routes: routes), "claude-haiku-5-5")
        XCTAssertEqual(ClaudeCodeModelRoutes.firstParty("anthropic.claude-fable-5-2-v2"), "claude-fable-5-2")
        XCTAssertEqual(ClaudeCodeModelRoutes.toolSearchOverride("auto", model: "claude-opus-5-5[1m]"), "true")
        XCTAssertEqual(ClaudeCodeModelRoutes.toolSearchOverride("auto:10", model: "opus[1M]"), "true")
        XCTAssertNil(ClaudeCodeModelRoutes.toolSearchOverride("auto:100", model: "opus[1m]"))
        XCTAssertNil(ClaudeCodeModelRoutes.toolSearchOverride("auto", model: "claude-opus-5-5"), "a 200K window reaches the threshold")
        XCTAssertNil(ClaudeCodeModelRoutes.toolSearchOverride("false", model: "opus[1m]"))
        XCTAssertEqual(ClaudeCodeModelRoutes.gatewayDiscoveryWait(environment: [:]), 0)
        XCTAssertEqual(ClaudeCodeModelRoutes.gatewayDiscoveryWait(environment: ["CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY": "1",
                                                                                "ANTHROPIC_BASE_URL": "https://gw"]), 3)
        XCTAssertEqual(ClaudeCodeModelRoutes.gatewayDiscoveryWait(environment: ["CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY": "true",
            "ANTHROPIC_BASE_URL": "https://gw", "CLAUDE_CODE_GATEWAY_MODEL_DISCOVERY_TIMEOUT_MS": "8000"]), 8)
    }

    func testAttachmentBudgetCountsPagesAndBytesUntilCompaction() throws {
        let pdf = try makePDF(pages: 60)
        XCTAssertEqual(ClaudeAttachmentBudget.pdfPages(pdf), 60)
        let attachment = AgentChatAttachment(id: "p", name: "doc.pdf", mimeType: "application/pdf", data: pdf)
        var budget = ClaudeAttachmentBudget()
        let cost = ClaudeAttachmentBudget.cost([attachment])
        XCTAssertEqual(cost.pages, 60)
        XCTAssertEqual(cost.bytes, (pdf.count + 2) / 3 * 4)
        XCTAssertNil(budget.refusal(cost))
        budget.commit(cost)
        let refusal = try XCTUnwrap(budget.refusal(cost), "120 pages passes the limit")
        XCTAssertTrue(refusal.contains("100 PDF pages"))
        XCTAssertFalse(refusal.contains("!"))
        XCTAssertNil(budget.refusal(.init(pages: 0, bytes: 10)), "an image without pages still fits")
        XCTAssertNotNil(budget.refusal(.init(pages: 0, bytes: ClaudeAttachmentBudget.maxBytes)))
        XCTAssertEqual(ClaudeAttachmentBudget.cost([AgentChatAttachment(id: "t", name: "a.txt", mimeType: "text/plain", data: Data(count: 99))]),
                       .init(), "files read by path cost nothing inline")

        let runtime = ClaudeAgentRuntime { _ in }
        var compacted = false
        runtime.onCompacted = { compacted = true }
        runtime.receive(["type": "system", "subtype": "compact_boundary", "uuid": "c1", "compact_metadata": ["pre_tokens": 1000, "post_tokens": 100]])
        XCTAssertTrue(compacted, "compaction frees the budget")
    }

    // MARK: Helpers

    private func makePDF(pages: Int) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 100, height: 100)
        let consumer = try XCTUnwrap(CGDataConsumer(data: data as CFMutableData))
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        for _ in 0..<pages {
            context.beginPDFPage(nil)
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [String] = []
    func append(_ text: String) { lock.lock(); chunks.append(text); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return chunks.joined() }
}
