import Darwin
import Foundation

/// Live output of a foreground `local_bash` task. Claude Code sends a Bash call's output only
/// in its tool result, but writes it as it runs to
/// `<root>/<project>/<sessionId>/tasks/<taskId>.output`; this reads that file every 250 ms
/// until the call settles, then once more. Claude's layout is private, so any failure only
/// means no live output: the tool result still brings it all.
///
/// Behavioral reference: the provider source's ClaudeTaskOutputTail.ts.
final class ClaudeTaskOutputTail {
    static let pollInterval: TimeInterval = 0.25
    /// Discovery gives up when Claude never writes the file.
    static let maxLocateAttempts = 40
    /// Only the tail is shown, so a fast writer is skipped ahead to this much.
    static let maxReadBytes = 256 * 1024

    /// Claude Code's per-user temp root. Its macOS build ignores the `TMPDIR` launchd always
    /// sets and uses `/tmp`, unless `CLAUDE_CODE_TMPDIR` names another; a relative one is
    /// relative to Claude's working directory.
    static func outputRoot(environment: [String: String], directory: String?, uid: uid_t = getuid()) -> URL {
        let configured = environment["CLAUDE_CODE_TMPDIR"]?.trimmingCharacters(in: .whitespaces) ?? ""
        let base = configured.isEmpty ? "/tmp" : (configured as NSString).expandingTildeInPath
        let resolved = base.hasPrefix("/") ? URL(fileURLWithPath: base, isDirectory: true)
            : URL(fileURLWithPath: directory ?? "/", isDirectory: true).appendingPathComponent(base, isDirectory: true)
        return resolved.appendingPathComponent("claude-\(uid)", isDirectory: true).standardizedFileURL
    }

    /// The task's output file under any project folder of `root`, once Claude has made it.
    static func locate(root: URL, session: String, task: String) -> URL? {
        guard Self.safeComponent(session), Self.safeComponent(task) else { return nil }
        let projects = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for project in projects.prefix(4096) {
            let candidate = root.appendingPathComponent(project, isDirectory: true)
                .appendingPathComponent(session, isDirectory: true)
                .appendingPathComponent("tasks", isDirectory: true)
                .appendingPathComponent(task + ".output")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    private static func safeComponent(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && !value.contains("/") && value != "." && value != ".."
    }

    /// Reads what a file gained since the last read, decoding UTF-8 across reads: a character
    /// split between two reads waits for its end, and one cut by a skip ahead is dropped.
    struct Reader {
        private(set) var offset: UInt64 = 0
        private var carry = Data()

        /// New text in `file`, or nil when nothing new could be read.
        mutating func read(_ file: URL) -> String? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let size = (attributes[.size] as? NSNumber)?.uint64Value else { return nil }
            if size < offset {
                // Truncated: start over.
                offset = 0
                carry.removeAll()
            }
            guard size > offset, let handle = try? FileHandle(forReadingFrom: file) else { return nil }
            defer { try? handle.close() }
            let skipped = size - offset > UInt64(ClaudeTaskOutputTail.maxReadBytes)
            let start = skipped ? size - UInt64(ClaudeTaskOutputTail.maxReadBytes) : offset
            guard (try? handle.seek(toOffset: start)) != nil,
                  var bytes = try? handle.read(upToCount: Int(size - start)) else { return nil }
            offset = start + UInt64(bytes.count)
            if skipped {
                carry.removeAll()
                // Skip the rest of a character the cut landed inside.
                let continuation = bytes.prefix { $0 & 0xC0 == 0x80 }.count
                bytes.removeFirst(continuation)
            }
            let text = decode(carry + bytes)
            return skipped ? "\n" + text : text
        }

        /// Whatever undecodable bytes remain at the end, as replacement characters.
        mutating func drain() -> String? {
            guard !carry.isEmpty else { return nil }
            defer { carry.removeAll() }
            return String(decoding: carry, as: UTF8.self)
        }

        private mutating func decode(_ data: Data) -> String {
            // Holds back an incomplete sequence at the end for the next read.
            var end = data.count
            var lead = end - 1
            var back = 0
            while lead >= 0, back < 4, data[data.startIndex + lead] & 0xC0 == 0x80 { lead -= 1; back += 1 }
            if lead >= 0 {
                let byte = data[data.startIndex + lead]
                let length = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
                if length > 1, data.count - lead < length { end = lead }
            }
            carry = Data(data[(data.startIndex + end)...])
            return String(decoding: data[data.startIndex..<(data.startIndex + end)], as: UTF8.self)
        }
    }

    private let root: URL
    private let session: String
    private let task: String
    private let queue: DispatchQueue
    private let onChunk: (String) -> Void
    private var timer: DispatchSourceTimer?
    private var file: URL?
    private var reader = Reader()
    private var attempts = 0
    private(set) var stopped = false

    /// Starts polling on `queue`; `onChunk` is called there.
    init(root: URL, session: String, task: String, queue: DispatchQueue, onChunk: @escaping (String) -> Void) {
        self.root = root
        self.session = session
        self.task = task
        self.queue = queue
        self.onChunk = onChunk
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.pollInterval, repeating: Self.pollInterval, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.poll() }
        self.timer = timer
        timer.resume()
    }

    deinit { timer?.cancel() }

    /// Reads once more and stops: the tool call settled or the turn ended. Call on `queue`.
    func stop() {
        guard !stopped else { return }
        stopped = true
        timer?.cancel()
        timer = nil
        poll(final: true)
    }

    private func poll(final: Bool = false) {
        if file == nil {
            file = Self.locate(root: root, session: session, task: task)
            attempts += 1
            if file == nil {
                if attempts >= Self.maxLocateAttempts { timer?.cancel(); timer = nil }
                return
            }
        }
        guard let file else { return }
        if let text = reader.read(file), !text.isEmpty { onChunk(text) }
        if final, let rest = reader.drain() { onChunk(rest) }
    }
}
