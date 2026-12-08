import Foundation
import TabProtocol

/// Claude Code's task list: the `TaskCreate`, `TaskUpdate` and `TaskList` tools that replace
/// `TodoWrite` in newer models. Claude keeps the list on disk under
/// `<configDir>/tasks/<listId>/<taskId>.json`; Tab names the list after its conversation with
/// `CLAUDE_CODE_TASK_LIST_ID`, so a `/clear` or a new provider session keeps it.
///
/// Behavioral reference: the provider source's `applyClaudeTaskTool`, `claudeTaskListDirectory`
/// and `claudeCreatedTaskFromText` in ClaudeAdapterV2.ts.
struct ClaudeTaskList: Equatable {
    struct Task: Equatable {
        var id: String
        var text: String
        /// `pending`, `running` or `completed`, as Tab's plan steps say them.
        var status: String
    }

    static let toolNames: Set<String> = ["TaskCreate", "TaskUpdate", "TaskList"]
    static let environmentKey = "CLAUDE_CODE_TASK_LIST_ID"
    static let maxTasks = 256
    private static let maxText = 1024

    private(set) var tasks: [Task] = []

    init(tasks: [Task] = []) { self.tasks = Array(tasks.prefix(Self.maxTasks)) }

    var isEmpty: Bool { tasks.isEmpty }

    /// Applies one task tool's result; true when the list changed.
    @discardableResult
    mutating func apply(tool: String, input: Any?, result: Any?) -> Bool {
        let input = input as? [String: Any] ?? [:]
        switch tool {
        case "TaskList":
            guard let listed = (result as? [String: Any])?["tasks"] as? [Any] else { return false }
            let next = listed.prefix(Self.maxTasks).compactMap { raw -> Task? in
                guard let task = raw as? [String: Any], let id = Self.string(task["id"]), let text = Self.string(task["subject"]),
                      let status = Self.status(task["status"]) else { return nil }
                return Task(id: id, text: text, status: status)
            }
            guard next != tasks else { return false }
            tasks = next
            return true
        case "TaskCreate":
            let created = (result as? [String: Any])?["task"] as? [String: Any]
            let fromText = Self.createdFromText(result)
            guard let id = Self.string(created?["id"]) ?? fromText?.id,
                  let text = Self.string(created?["subject"]) ?? fromText?.subject ?? Self.string(input["subject"]) else { return false }
            return upsert(Task(id: id, text: text, status: "pending"))
        case "TaskUpdate":
            if (result as? [String: Any])?["success"] as? Bool == false { return false }
            if let text = result as? String, !text.hasPrefix("Updated task #") { return false }
            guard let id = Self.string(input["taskId"]) ?? Self.string((result as? [String: Any])?["taskId"]),
                  let index = tasks.firstIndex(where: { $0.id == id }) else { return false }
            if input["status"] as? String == "deleted" {
                tasks.remove(at: index)
                return true
            }
            var task = tasks[index]
            task.text = Self.string(input["subject"]) ?? task.text
            task.status = Self.status(input["status"]) ?? task.status
            guard task != tasks[index] else { return false }
            tasks[index] = task
            return true
        default: return false
        }
    }

    /// A subagent's `TaskCreate` result is only the text `Task #3 created successfully: <subject>`.
    @discardableResult
    mutating func applyCreatedText(_ text: String) -> Bool {
        guard let created = Self.createdFromText(text) else { return false }
        return upsert(Task(id: created.id, text: created.subject, status: "pending"))
    }

    private mutating func upsert(_ task: Task) -> Bool {
        if let index = tasks.firstIndex(where: { $0.id == task.id }) {
            guard tasks[index] != task else { return false }
            tasks[index] = task
            return true
        }
        guard tasks.count < Self.maxTasks else { return false }
        tasks.append(task)
        return true
    }

    /// The live plan row for this list, which updates in place as tasks change.
    func planItem(listID: String) -> AgentChatItem {
        let steps = tasks.map { ["id": "task-" + $0.id, "text": $0.text, "status": $0.status] }
        let done = !tasks.isEmpty && tasks.allSatisfy { $0.status == "completed" }
        return AgentChatItem(id: "claude-task-list:" + listID, kind: .tool, text: "Updated plan",
            detail: agentRuntimeJSON(["steps": steps]),
            workContext: .init(itemType: "todo_list", sourceStatus: "completed", planStatus: done ? "completed" : "active"))
    }

    // MARK: On disk

    /// The list ID for a Tab conversation, kept to the characters Claude Code uses in its folder name.
    static func listID(conversation: String) -> String {
        String(conversation.unicodeScalars.prefix(128).map {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-") ? Character($0) : "-"
        })
    }

    /// Claude Code's configuration folder: `CLAUDE_CONFIG_DIR`, relative to `directory` when relative,
    /// else `~/.claude`.
    static func configDirectory(environment: [String: String], directory: String?, home: String = NSHomeDirectory()) -> URL {
        if let configured = environment["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespaces), !configured.isEmpty {
            let expanded = (configured as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL }
            return URL(fileURLWithPath: directory ?? FileManager.default.currentDirectoryPath, isDirectory: true)
                .appendingPathComponent(expanded, isDirectory: true).standardizedFileURL
        }
        return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".claude", isDirectory: true)
    }

    static func directory(configDirectory: URL, listID: String) -> URL {
        configDirectory.appendingPathComponent("tasks", isDirectory: true)
            .appendingPathComponent(Self.listID(conversation: listID), isDirectory: true)
    }

    /// The list as Claude last saved it, ordered by task number; files that don't parse are skipped.
    static func read(directory: URL) -> ClaudeTaskList {
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }.prefix(maxTasks * 2)
        var tasks: [Task] = []
        for file in files {
            guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 256 * 1024,
                  let data = try? Data(contentsOf: file),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let id = string(object["id"]), let text = string(object["subject"]),
                  let status = status(object["status"]) else { continue }
            tasks.append(Task(id: id, text: text, status: status))
        }
        tasks.sort { left, right in
            switch (Int(left.id), Int(right.id)) {
            case let (l?, r?): return l < r
            default: return left.id < right.id
            }
        }
        return ClaudeTaskList(tasks: tasks)
    }

    /// A session started before Tab named its list keeps its tasks under the session's ID;
    /// they move to the conversation's list the first time it resumes.
    static func adoptSessionList(configDirectory: URL, listID: String, session: String) {
        let target = directory(configDirectory: configDirectory, listID: listID)
        let source = directory(configDirectory: configDirectory, listID: session)
        let manager = FileManager.default
        guard source != target, !manager.fileExists(atPath: target.path), manager.fileExists(atPath: source.path) else { return }
        try? manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? manager.copyItem(at: source, to: target)
    }

    // MARK: Fields

    static func createdFromText(_ value: Any?) -> (id: String, subject: String)? {
        guard let text = value as? String, text.hasPrefix("Task #"),
              let range = text.range(of: " created successfully: ") else { return nil }
        let id = String(text[text.index(text.startIndex, offsetBy: 6)..<range.lowerBound])
        let subject = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !id.contains(where: \.isWhitespace), id.count <= 64, !subject.isEmpty else { return nil }
        return (id, String(subject.prefix(maxText)))
    }

    private static func string(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return (value as? NSNumber).map { $0.stringValue }
        }
        return String(text.prefix(maxText))
    }

    private static func status(_ value: Any?) -> String? {
        switch value as? String {
        case "pending": "pending"
        case "in_progress": "running"
        case "completed": "completed"
        default: nil
        }
    }
}
