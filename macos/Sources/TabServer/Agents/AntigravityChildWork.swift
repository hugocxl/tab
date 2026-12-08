import Darwin
import Foundation

// What Antigravity keeps under its app data root's `brain/<conversation>/.system_generated`,
// read-only: a conversation's `logs/transcript.jsonl`, one step a line, the subagents it
// started, their inboxes and its swarm. agy reports these only on disk, not over ACP.
// Shapes are from agy 1.5 and the provider source's AntigravityChildWork.ts.

/// A conversation's step log, `transcript.jsonl`.
internal enum AntigravityTranscript {
    /// The most of a transcript's end that is read.
    static let tailBytes = 256 * 1024

    /// One step: `{step_index, source, type, status, created_at, model, content, thinking, error, tool_calls}`.
    struct Step: Equatable {
        struct ToolCall: Equatable {
            var name: String
            var arguments: String?
        }

        var index: Int
        var source: String?
        var type: String
        var status: String?
        var createdAt: Date?
        var model: String?
        var content: String?
        var thinking: String?
        var error: String?
        var toolCalls: [ToolCall]

        init?(_ line: Substring) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let index = (object["step_index"] as? NSNumber)?.intValue, index >= 0,
                  let type = object["type"] as? String else { return nil }
            self.index = index
            self.type = type
            source = object["source"] as? String
            status = object["status"] as? String
            createdAt = (object["created_at"] as? String).flatMap(AntigravityChildWork.date)
            model = (object["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            content = object["content"] as? String
            thinking = object["thinking"] as? String
            error = object["error"] as? String
            toolCalls = (object["tool_calls"] as? [[String: Any]] ?? []).prefix(64).compactMap { call in
                guard let name = call["name"] as? String else { return nil }
                let arguments = call["args"].flatMap { $0 as? String ?? agentRuntimeJSON($0) }
                return ToolCall(name: name, arguments: arguments)
            }
        }
    }

    static func url(root: URL, conversation: String) -> URL? {
        AntigravityChildWork.managedFile(root: root, conversation: conversation, ".system_generated", "logs", "transcript.jsonl")
    }

    /// The steps at the end of a conversation's transcript, oldest first.
    static func steps(root: URL, conversation: String, bytes: Int = tailBytes) -> [Step] {
        guard let url = url(root: root, conversation: conversation),
              let (data, complete) = AntigravityChildWork.tail(of: url, bytes: bytes) else { return [] }
        var lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        // A tail that starts mid-file starts mid-line.
        if !complete, !lines.isEmpty { lines.removeFirst() }
        return lines.compactMap(Step.init)
    }

    /// The model the latest reply since the user's last prompt ran on: agy names it only
    /// in the transcript, and an Orchestrator model runs others.
    static func executedModel(root: URL, conversation: String) -> String? {
        executedModel(steps(root: root, conversation: conversation))
    }

    static func executedModel(_ steps: [Step]) -> String? {
        for step in steps.reversed() {
            if step.type == "USER_INPUT" { return nil }
            if step.type == "PLANNER_RESPONSE", let model = step.model, !model.isEmpty { return String(model.prefix(256)) }
        }
        return nil
    }
}

/// Reading Antigravity's own records safely: every path component must be what it should
/// be, never a link, which could point at another conversation's or another app's files.
internal enum AntigravityChildWork {
    /// A conversation ID agy names a folder by.
    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    /// `root/brain/<conversation>/<segments>` when every component exists as a folder, the
    /// last as a file, and none is a link.
    static func managedFile(root: URL, conversation: String, _ segments: String...) -> URL? {
        managed(root: root, ["brain", conversation] + segments, file: true)
    }

    static func managedDirectory(root: URL, conversation: String, _ segments: String...) -> URL? {
        managed(root: root, ["brain", conversation] + segments, file: false)
    }

    private static func managed(root: URL, _ segments: [String], file: Bool) -> URL? {
        guard segments.count >= 2, validID(segments[1]) else { return nil }
        var url = root
        for (index, segment) in segments.enumerated() {
            guard !segment.isEmpty, segment != ".", segment != "..", !segment.contains("/") else { return nil }
            url.appendPathComponent(segment)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            let kind = info.st_mode & S_IFMT
            let expected = file && index == segments.count - 1 ? S_IFREG : S_IFDIR
            guard kind == expected else { return nil }
        }
        return url
    }

    /// The last `bytes` of a file, opened without following a link, and whether that is all of it.
    static func tail(of url: URL, bytes: Int) -> (Data, complete: Bool)? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let size = UInt64(max(0, info.st_size))
        let start = size > UInt64(bytes) ? size - UInt64(bytes) : 0
        do {
            try handle.seek(toOffset: start)
            return (try handle.read(upToCount: Int(size - start)) ?? Data(), start == 0)
        } catch { return nil }
    }

    /// A whole small file, opened without following a link; nil past `limit` bytes.
    static func read(_ url: URL, limit: Int = 1024 * 1024) -> Data? {
        guard let (data, complete) = tail(of: url, bytes: limit), complete else { return nil }
        return data
    }

    /// An RFC 3339 time, with or without fractions of a second.
    static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
