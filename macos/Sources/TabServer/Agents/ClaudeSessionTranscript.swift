import Foundation

/// What Tab reads from Claude Code's saved session (`<configDir>/projects/<project>/<session>.jsonl`)
/// before resuming it: where an interrupted turn really ended, and whether a terminal
/// `claude --resume` added messages the running process never saw.
///
/// Behavioral reference: the provider source's `claudeResumeSessionAt`,
/// `claudeMessagesBeforeTrailingAborts` and `claudeTranscriptHasUnseenMessages` in ClaudeAdapterV2.ts.
enum ClaudeSessionTranscript {
    struct Message: Equatable {
        var type: String
        var uuid: String
        var queued = false
        /// The CLI's placeholder reply for a request that failed.
        var synthetic = false
        /// The text of each text block, or nil for another block; one entry for string content.
        var texts: [String?] = []
        /// Each block is a `tool_result` the person refused.
        var rejectedToolResults = false
    }

    static let interrupted = "[Request interrupted by user]"
    static let interruptedForTool = "[Request interrupted by user for tool use]"
    static let rejectedPrefix = "The user doesn't want to proceed with this tool use."
    /// Transcript lines can pass 100 KB; the tail only has to reach the process's last message.
    static let tailBytes = 2 << 20

    static func file(configDirectory: URL, directory: String, session: String) -> URL? {
        guard !session.isEmpty, !session.contains("/"), session.utf8.count <= 256 else { return nil }
        return configDirectory.appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(AgentHistory.claudeFolderName(directory), isDirectory: true)
            .appendingPathComponent(session + ".jsonl")
    }

    /// The last `bytes` of `file` as whole lines.
    static func tailLines(_ file: URL, bytes: Int = tailBytes) -> [String]? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(bytes) ? size - UInt64(bytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        if start > 0, !lines.isEmpty { lines.removeFirst() }
        return lines
    }

    /// The conversation's messages in order, without agents' sidechains, meta rows and summaries.
    static func messages(_ lines: [String]) -> [Message] {
        lines.compactMap { line -> Message? in
            guard let entry = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return nil }
            return message(entry)
        }
    }

    private static func message(_ entry: [String: Any]) -> Message? {
        guard let type = entry["type"] as? String, type == "user" || type == "assistant",
              let uuid = entry["uuid"] as? String, let body = entry["message"] as? [String: Any],
              entry["isSidechain"] as? Bool != true, entry["isMeta"] as? Bool != true,
              entry["isCompactSummary"] as? Bool != true else { return nil }
        var message = Message(type: type, uuid: uuid, queued: entry["isQueuedCommand"] as? Bool == true,
                              synthetic: type == "assistant" && body["model"] as? String == "<synthetic>")
        if let text = body["content"] as? String {
            message.texts = [text]
        } else if let blocks = body["content"] as? [[String: Any]] {
            message.texts = blocks.map { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            message.rejectedToolResults = !blocks.isEmpty && blocks.allSatisfy {
                $0["type"] as? String == "tool_result" && $0["is_error"] as? Bool == true
                    && ($0["content"] as? String)?.hasPrefix(rejectedPrefix) == true
            }
        }
        return message
    }

    /// How many messages remain once the trailing `[Request interrupted by user]` rows, and the
    /// refused tool results an interrupted tool call left, are set aside.
    static func endBeforeTrailingAborts(_ messages: [Message]) -> Int {
        var end = messages.count
        var toolInterrupted = false
        while end > 0 {
            let message = messages[end - 1]
            guard message.type == "user", !message.texts.isEmpty || message.rejectedToolResults else { break }
            if !message.texts.isEmpty, message.texts.allSatisfy({ $0 == interrupted || $0 == interruptedForTool }) {
                toolInterrupted = toolInterrupted || message.texts.contains(interruptedForTool)
                end -= 1
                continue
            }
            if toolInterrupted, message.rejectedToolResults { end -= 1; continue }
            break
        }
        return end
    }

    /// The message to resume at so the interrupted turn's abort rows are left out, or nil when
    /// the session doesn't end on one. A follow-up taken mid-turn is saved only as a queued
    /// command, where the CLI can't resume, so those are passed over too.
    static func resumeAt(_ messages: [Message]) -> String? {
        var end = endBeforeTrailingAborts(messages)
        guard end < messages.count else { return nil }
        while end > 0, messages[end - 1].queued { end -= 1 }
        return end > 0 ? messages[end - 1].uuid : nil
    }

    /// Whether the session ends on a request that failed, which the CLI retries by itself.
    static func endsOnFailedRequest(_ messages: [Message]) -> Bool {
        messages.last?.synthetic == true
    }

    /// What a resume adds: where to resume, and the variables that make Claude carry on the
    /// interrupted turn rather than start it again.
    struct ResumePlan: Equatable {
        var resumeAt: String?
        var environment: [String: String] = [:]
    }

    static func resumePlan(_ messages: [Message], environment: [String: String]) -> ResumePlan {
        var plan = ResumePlan(resumeAt: resumeAt(messages))
        if !endsOnFailedRequest(messages), plan.resumeAt != nil {
            plan.environment["CLAUDE_CODE_RESUME_INTERRUPTED_TURN"] = "1"
            plan.environment["CLAUDE_CODE_RESUME_REASON"] = "user_resume"
        }
        // A resumed session's MCP tools must be there for its first turn.
        if environment["MCP_CONNECTION_NONBLOCKING"] == nil { plan.environment["MCP_CONNECTION_NONBLOCKING"] = "0" }
        return plan
    }

    /// Whether the session gained messages after the last one the running process wrote, as
    /// when it was resumed in a terminal meanwhile. Nil when none of `emitted` is in the lines,
    /// which proves nothing: they could all predate the process.
    static func hasUnseenMessages(_ lines: [String], emitted: Set<String>) -> Bool? {
        var anchored = false
        var unseen: [Message] = []
        for line in lines {
            guard let entry = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let type = entry["type"] as? String, type == "user" || type == "assistant",
                  let uuid = entry["uuid"] as? String, entry["message"] is [String: Any] else { continue }
            if emitted.contains(uuid) {
                anchored = true
                unseen.removeAll()
                continue
            }
            if let message = message(entry) { unseen.append(message) }
        }
        return anchored ? endBeforeTrailingAborts(unseen) > 0 : nil
    }
}
