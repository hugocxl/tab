import Foundation

/// Undoes Claude Code's auto-memory writes when a conversation rewinds. Claude writes its
/// memory notes under `<configDir>/projects/<project>/memory/` with ordinary `Write` and `Edit`
/// calls, and its transcript records each write's earlier content, so the turns a rewind
/// removes can have their notes put back.
///
/// Behavioral reference: the provider source's claudeAutoMemoryRollback.ts.
enum ClaudeAutoMemoryRollback {
    struct Restore: Equatable {
        var path: String
        /// What the newest removed write left; anything else on disk means someone wrote since.
        var expected: String
        /// The content before the oldest removed write, or nil when that write made the file.
        var restore: String?
    }

    struct Outcome: Equatable {
        var restored: [String] = []
        var deleted: [String] = []
        /// Notes changed since the removed write, left as they are.
        var skipped: [String] = []
    }

    private struct Write {
        var path: String
        var before: String?
        var after: String
    }

    /// The memory folder of `directory`'s Claude project.
    static func memoryDirectory(configDirectory: URL, directory: String) -> URL {
        configDirectory.appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(AgentHistory.claudeFolderName(directory), isDirectory: true)
            .appendingPathComponent("memory", isDirectory: true)
    }

    /// Whether `path` is a note inside `memory`, never the folder itself or outside it.
    static func isMemoryPath(_ path: String, memory: URL) -> Bool {
        let file = URL(fileURLWithPath: path).standardizedFileURL.path
        let folder = memory.standardizedFileURL.path
        return file.hasPrefix(folder + "/") && !file.dropFirst(folder.count + 1).split(separator: "/").contains("..")
    }

    /// Walks the active branch from `head` (the last entry when nil) back to `cursor`, exclusive
    /// (nil walks to the start), and returns how to undo the memory writes on it. Sidechains are
    /// agents' own and stay out. When the walk can't reach `cursor` it can't tell removed turns
    /// from kept ones, and nothing is undone.
    static func restores(lines: [String], head: String?, cursor: String?, isMemoryPath: (String) -> Bool) -> [Restore] {
        var entries: [String: [String: Any]] = [:]
        var last: String?
        for line in lines {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let uuid = object["uuid"] as? String, object["isSidechain"] as? Bool != true else { continue }
            entries[uuid] = object
            last = uuid
        }
        var removed: [Write] = []
        var visited: Set<String> = []
        var uuid = head ?? last
        while let current = uuid, current != cursor, visited.insert(current).inserted {
            guard let entry = entries[current] else { break }
            if let write = fileWrite(entry["toolUseResult"]), isMemoryPath(write.path) { removed.append(write) }
            uuid = entry["parentUuid"] as? String ?? entry["logicalParentUuid"] as? String
        }
        if cursor != nil, uuid != cursor { return [] }

        var restores: [String: Restore] = [:]
        var order: [String] = []
        // Another session wrote between two removed writes: only the removed writes after it are undone.
        var interleaved: Set<String> = []
        for write in removed where !interleaved.contains(write.path) {
            let newer = restores[write.path]
            if let newer, newer.restore.map({ withoutModifiedStamp($0) != withoutModifiedStamp(write.after) }) ?? true {
                interleaved.insert(write.path)
                continue
            }
            if newer == nil { order.append(write.path) }
            restores[write.path] = Restore(path: write.path, expected: newer?.expected ?? write.after, restore: write.before)
        }
        return order.compactMap { restores[$0] }
    }

    /// Puts each note back, or removes one the removed turns made, when it still holds what they
    /// left; a note changed since is kept.
    static func apply(_ restores: [Restore], memory: URL) -> Outcome {
        var outcome = Outcome()
        for restore in restores where isMemoryPath(restore.path, memory: memory) {
            let url = URL(fileURLWithPath: restore.path)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let data = try? Data(contentsOf: url), data.count <= 8 << 20 else {
                outcome.skipped.append(restore.path)
                continue
            }
            let current = String(decoding: data, as: UTF8.self)
            guard unchanged(current, since: restore) else {
                outcome.skipped.append(restore.path)
                continue
            }
            do {
                if let content = restore.restore {
                    try Data(content.utf8).write(to: url, options: .atomic)
                    outcome.restored.append(restore.path)
                } else {
                    try FileManager.default.removeItem(at: url)
                    outcome.deleted.append(restore.path)
                }
            } catch { outcome.skipped.append(restore.path) }
        }
        return outcome
    }

    static func unchanged(_ current: String?, since restore: Restore) -> Bool {
        guard let current else { return false }
        return withoutModifiedStamp(current) == withoutModifiedStamp(restore.expected)
    }

    /// Claude stamps a note's frontmatter `modified:` line on each write, after the content its
    /// transcript records, so the line is left out when comparing.
    static func withoutModifiedStamp(_ content: String) -> String {
        guard content.hasPrefix("---\n") else { return content }
        let body = content.dropFirst(3)
        guard let end = body.range(of: "\n---") else { return content }
        let frontmatter = content[..<end.lowerBound]
        let kept = frontmatter.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
            line.drop { $0 == " " || $0 == "\t" }.hasPrefix("modified:") ? "" : line
        }.joined(separator: "\n")
        return kept + content[end.lowerBound...]
    }

    private static func fileWrite(_ result: Any?) -> Write? {
        guard let result = result as? [String: Any], let path = result["filePath"] as? String else { return nil }
        let original = result["originalFile"]
        let before: String?? = original is NSNull ? .some(nil) : (original as? String).map { .some($0) }
        if let written = result["content"] as? String, let before { return Write(path: path, before: before, after: written) }
        guard let previous = before ?? nil, let old = result["oldString"] as? String, let new = result["newString"] as? String,
              !old.isEmpty else { return nil }
        let after: String
        if result["replaceAll"] as? Bool == true {
            after = previous.replacingOccurrences(of: old, with: new)
        } else if let range = previous.range(of: old) {
            after = previous.replacingCharacters(in: range, with: new)
        } else { after = previous }
        return Write(path: path, before: previous, after: after)
    }

    /// Claude's transcript of `session` for `directory`, as lines; nil when unreadable or too large.
    static func transcriptLines(configDirectory: URL, directory: String, session: String, maxBytes: Int = 64 << 20) -> [String]? {
        guard !session.contains("/"), !session.isEmpty else { return nil }
        let file = configDirectory.appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(AgentHistory.claudeFolderName(directory), isDirectory: true)
            .appendingPathComponent(session + ".jsonl")
        guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= maxBytes,
              let data = try? Data(contentsOf: file) else { return nil }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    /// Rolls back the memory writes of the turns after `cursor` in `session`; best effort.
    @discardableResult
    static func rollback(configDirectory: URL, directory: String, session: String, head: String?, cursor: String?) -> Outcome {
        guard let lines = transcriptLines(configDirectory: configDirectory, directory: directory, session: session) else { return Outcome() }
        let memory = memoryDirectory(configDirectory: configDirectory, directory: directory)
        let found = restores(lines: lines, head: head, cursor: cursor) { isMemoryPath($0, memory: memory) }
        return apply(found, memory: memory)
    }
}
