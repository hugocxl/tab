import Foundation
import TabProtocol

/// Each conversation's wire log, `<TAB_DIR>/agent-logs/<session>.ndjson`: one JSON line per
/// frame its provider sent or was sent (`NTIVE`), per event Tab made of them (`CANON`), and
/// per request the conversation took (`ORCH`), for working out what went wrong after the fact.
///
/// The log stays small and safe to share: streamed text, thinking and command output deltas
/// are left out while lifecycle, tool, approval, error and control frames stay; secrets are
/// redacted with `AgentRedaction`; a payload past `maxPayloadBytes` or `maxDepth` is
/// summarised; a file past `maxFileBytes` rotates, keeping `maxFiles`; and logs past
/// `maxAge`, or the oldest past `maxTotalBytes` in all, are deleted. Writing happens on a
/// queue of its own and drops frames rather than queue more than `maxPendingBytes`.
final class AgentProtocolLogger: @unchecked Sendable {
    enum Stream: String, Sendable {
        case native = "NTIVE"
        case canonical = "CANON"
        case orchestration = "ORCH"
    }

    struct Limits: Sendable {
        var maxFileBytes = 10 * 1024 * 1024
        var maxFiles = 10
        var maxTotalBytes = 512 * 1024 * 1024
        var maxAge: TimeInterval = 14 * 24 * 3600
        var maxPayloadBytes = 64 * 1024
        var maxDepth = 16
        var maxFields = 1_024
        var maxPendingBytes = 4 * 1024 * 1024
        /// How often, at most, old logs are looked for.
        var pruneInterval: TimeInterval = 5 * 60
    }

    let directory: URL
    let limits: Limits
    private let queue = DispatchQueue(label: "tab.agents.protocol-log", qos: .utility)
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var pendingBytes = 0
    /// Touched only on `queue`.
    private var lastPrune: Date?

    init(directory: URL, limits: Limits = Limits(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.limits = limits
        self.now = now
    }

    // MARK: The server's logger

    private static let sharedLock = NSLock()
    nonisolated(unsafe) private static var sharedLogger: AgentProtocolLogger?

    /// The logger the server's conversations write to; nil writes nothing.
    static var shared: AgentProtocolLogger? {
        get { sharedLock.withLock { sharedLogger } }
        set { sharedLock.withLock { sharedLogger = newValue } }
    }

    /// Whether `environment` turns the log off, with `TAB_AGENT_PROTOCOL_LOG=0`.
    static func disabled(by environment: [String: String]) -> Bool {
        ["0", "false", "off", "no"].contains(environment["TAB_AGENT_PROTOCOL_LOG"]?.lowercased() ?? "")
    }

    // MARK: Writing

    /// A frame of the provider's protocol, as read or written; deltas are left out.
    func native(session: String, direction: String, line: Data) {
        guard reserve(line.count) else { return }
        queue.async { [self] in
            defer { release(line.count) }
            guard let payload = try? JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed]) else {
                write(session: session, stream: .native, payload: ["direction": direction, "text": String(decoding: line.prefix(limits.maxPayloadBytes), as: UTF8.self)])
                return
            }
            guard !Self.isTransient(payload) else { return }
            write(session: session, stream: .native, payload: ["direction": direction, "frame": payload])
        }
    }

    /// A frame written to the provider.
    func native(session: String, sent message: [String: Any]) {
        guard !Self.isTransient(message),
              let data = try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys]) else { return }
        native(session: session, direction: "out", line: data)
    }

    /// One record of `stream`; `payload` must be a JSON value.
    func log(session: String, stream: Stream, payload: [String: Any]) {
        guard !Self.isTransient(payload) else { return }
        // Only plain values cross to the queue.
        guard let data = try? JSONSerialization.data(withJSONObject: Self.bounded(payload, limits: limits)) else { return }
        guard reserve(data.count) else { return }
        queue.async { [self] in
            defer { release(data.count) }
            guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            write(session: session, stream: stream, payload: value)
        }
    }

    /// Waits until everything logged so far is written, for tests and shutdown.
    func flush() { queue.sync {} }

    private func reserve(_ bytes: Int) -> Bool {
        lock.withLock {
            guard pendingBytes + bytes <= limits.maxPendingBytes else { return false }
            pendingBytes += bytes
            return true
        }
    }

    private func release(_ bytes: Int) { lock.withLock { pendingBytes -= bytes } }

    /// Runs on `queue`.
    private func write(session: String, stream: Stream, payload: [String: Any]) {
        let record: [String: Any] = ["at": Self.timestamp(now()), "stream": stream.rawValue,
                                     "payload": Self.bounded(payload, limits: limits)]
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        let line = Data((AgentRedaction.redact(String(decoding: data, as: UTF8.self)) + "\n").utf8)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let file = url(session)
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
            if size > 0, size + line.count > limits.maxFileBytes { rotate(session) }
            if !FileManager.default.fileExists(atPath: file.path) {
                FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } catch {
            return
        }
        if lastPrune.map({ now().timeIntervalSince($0) >= limits.pruneInterval }) ?? true {
            lastPrune = now()
            prune()
        }
    }

    // MARK: Files

    /// The live log of `session`; a name that isn't a plain identifier is hashed.
    func url(_ session: String, rotation: Int = 0) -> URL {
        let safe = session.utf8.count <= 128 && session.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        // FNV-1a, which stays the same from one run to the next.
        let hash = session.utf8.reduce(UInt64(0xcbf2_9ce4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01b3 }
        let name = safe && !session.isEmpty ? session : "session-" + String(hash, radix: 16)
        return directory.appendingPathComponent(rotation == 0 ? "\(name).ndjson" : "\(name).\(rotation).ndjson")
    }

    /// `<session>.ndjson` becomes `.1`, `.1` becomes `.2`, and so on, the oldest past `maxFiles` deleted.
    private func rotate(_ session: String) {
        let manager = FileManager.default
        let last = max(1, limits.maxFiles - 1)
        try? manager.removeItem(at: url(session, rotation: last))
        if last > 1 {
            for index in stride(from: last - 1, through: 1, by: -1) {
                try? manager.moveItem(at: url(session, rotation: index), to: url(session, rotation: index + 1))
            }
        }
        try? manager.moveItem(at: url(session), to: url(session, rotation: 1))
    }

    /// Deletes logs older than `maxAge`, then the oldest until all of them fit `maxTotalBytes`.
    func prune() {
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        var logs = files.filter { $0.pathExtension == "ndjson" }.compactMap { file -> (url: URL, date: Date, size: Int)? in
            guard let values = try? file.resourceValues(forKeys: Set(keys)) else { return nil }
            return (file, values.contentModificationDate ?? .distantPast, values.fileSize ?? 0)
        }
        let cutoff = now().addingTimeInterval(-limits.maxAge)
        for log in logs where log.date < cutoff { try? manager.removeItem(at: log.url) }
        logs.removeAll { $0.date < cutoff }
        var total = logs.reduce(0) { $0 + $1.size }
        for log in logs.sorted(by: { $0.date < $1.date }) where total > limits.maxTotalBytes {
            try? manager.removeItem(at: log.url)
            total -= log.size
        }
    }

    // MARK: What is kept

    /// Codex app-server notifications that stream text or output.
    static let transientMethods: Set<String> = [
        "item/agentMessage/delta", "item/commandExecution/outputDelta", "item/fileChange/outputDelta", "item/plan/delta",
        "item/reasoning/summaryTextDelta", "item/reasoning/textDelta", "item/reasoning/summaryPartAdded",
        "thread/realtime/outputAudio/delta", "thread/realtime/transcript/delta", "turn/diff/updated",
        "codex/event/agent_message_delta", "codex/event/agent_reasoning_delta", "codex/event/exec_command_output_delta",
    ]
    /// ACP `session/update` kinds that stream text.
    static let transientACPUpdates: Set<String> = ["agent_message_chunk", "agent_thought_chunk", "user_message_chunk"]
    /// Claude stream events that stream text, thinking or tool input.
    static let transientClaudeDeltas: Set<String> = ["text_delta", "thinking_delta", "input_json_delta", "signature_delta",
                                                     "citations_delta"]
    /// Tab's own events that stream text.
    static let transientEvents: Set<String> = ["textDelta", "activity", "subagentSteps", "content.delta", "tool.progress"]

    /// Whether `payload` is a streamed delta, which the log leaves out.
    static func isTransient(_ payload: Any) -> Bool {
        guard let object = payload as? [String: Any] else { return false }
        if let method = object["method"] as? String {
            if transientMethods.contains(method) { return true }
            if method == "session/update",
               let update = (object["params"] as? [String: Any])?["update"] as? [String: Any],
               let kind = update["sessionUpdate"] as? String {
                return transientACPUpdates.contains(kind)
            }
        }
        if let event = object["event"] as? String, transientEvents.contains(event) { return true }
        if object["type"] as? String == "stream_event", let event = object["event"] as? [String: Any] {
            let type = event["type"] as? String
            if type == "content_block_delta" { return true }
            if let delta = event["delta"] as? [String: Any], let kind = delta["type"] as? String {
                return transientClaudeDeltas.contains(kind)
            }
        }
        return false
    }

    /// `value` as a JSON value no deeper than `maxDepth`, with strings, arrays and objects
    /// cut to their limits, summarised when it is still larger than `maxPayloadBytes`.
    static func bounded(_ value: Any, limits: Limits) -> Any {
        let shaped = shape(value, depth: 0, limits: limits)
        guard let data = try? JSONSerialization.data(withJSONObject: ["v": shaped], options: [.fragmentsAllowed]),
              data.count > limits.maxPayloadBytes else { return shaped }
        var summary: [String: Any] = ["omitted": "payload of \(data.count) bytes"]
        if let object = value as? [String: Any] {
            summary["keys"] = Array(object.keys.sorted().prefix(32))
            for key in ["type", "method", "id", "subtype", "event"] {
                if let field = object[key], field is String || field is NSNumber { summary[key] = field }
            }
        }
        return summary
    }

    private static func shape(_ value: Any, depth: Int, limits: Limits) -> Any {
        guard depth < limits.maxDepth else { return "[nested too deep]" }
        switch value {
        case let text as String:
            guard text.utf8.count > limits.maxPayloadBytes / 4 else { return text }
            return AgentSessions.utf8Prefix(text, bytes: limits.maxPayloadBytes / 4) + "…[\(text.utf8.count) bytes]"
        case let number as NSNumber: return number
        case is NSNull: return NSNull()
        case let array as [Any]:
            var shaped = array.prefix(limits.maxFields).map { shape($0, depth: depth + 1, limits: limits) }
            if array.count > limits.maxFields { shaped.append("[\(array.count - limits.maxFields) more]") }
            return shaped
        case let object as [String: Any]:
            var shaped: [String: Any] = [:]
            for key in object.keys.sorted().prefix(limits.maxFields) {
                shaped[key] = shape(object[key] as Any, depth: depth + 1, limits: limits)
            }
            if object.count > limits.maxFields { shaped["…"] = "\(object.count - limits.maxFields) more fields" }
            return shaped
        case let date as Date: return timestamp(date)
        case let bool as Bool: return bool
        case let int as Int: return int
        case let double as Double: return double.isFinite ? double : String(describing: double)
        default: return String(describing: value)
        }
    }

    private static func timestamp(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted))
    }
}

extension AgentProtocolLogger {
    /// What a runtime event is, for the log: its kind and what identifies it, never streamed text.
    static func canonical(_ event: AgentRuntimeEvent) -> [String: Any]? {
        func item(_ item: AgentChatItem) -> [String: Any] {
            var fields: [String: Any] = ["id": item.id, "kind": item.kind.rawValue]
            if let tool = item.tool {
                fields["tool"] = tool.name
                if let status = tool.status { fields["status"] = status.rawValue }
            }
            return fields
        }
        func failure(_ failure: AgentTurnFailure) -> [String: Any] {
            var fields: [String: Any] = ["kind": failure.kind.rawValue, "message": failure.message]
            if let code = failure.code { fields["code"] = code }
            if let detail = failure.detail { fields["detail"] = detail }
            return fields
        }
        switch event {
        case .textDelta, .activity, .subagentSteps: return nil
        case .item(let value): return ["event": "item", "item": item(value)]
        case .itemUpdate(let value): return ["event": "itemUpdate", "item": item(value)]
        case .toolItem(let value, let images): return ["event": "toolItem", "item": item(value), "images": images.count]
        case .status(let status): return ["event": "status", "status": status.rawValue]
        case .providerSession(let id): return ["event": "providerSession", "id": id]
        case .providerMessage(let id): return ["event": "providerMessage", "id": id]
        case .contextUsage(let usage):
            return ["event": "contextUsage", "usedTokens": usage.usedTokens, "contextWindow": usage.contextWindow ?? NSNull()]
        case .subagents(let list): return ["event": "subagents", "count": list.count]
        case .providerTurn(let reason): return ["event": "providerTurn", "reason": reason]
        case .turnUsage: return ["event": "turnUsage"]
        case .resolvedModel(let model): return ["event": "resolvedModel", "model": model]
        case .commands(let list): return ["event": "commands", "count": list.count]
        case .commandDescriptors(let list): return ["event": "commandDescriptors", "count": list.count]
        case .planMode(let on): return ["event": "planMode", "on": on]
        case .failure(let message): return ["event": "failure", "message": message]
        case .sessionTitle: return ["event": "sessionTitle"]
        case .turnFailed(let value): return ["event": "turnFailed", "failure": failure(value)]
        case .runtimeFailed(let value): return ["event": "runtimeFailed", "failure": failure(value)]
        case .providerSessionLost: return ["event": "providerSessionLost"]
        case .approvalGrant: return ["event": "approvalGrant"]
        case .nativePermissionMode(let mode): return ["event": "nativePermissionMode", "mode": mode.map { String(describing: $0) } ?? NSNull()]
        case .claudeRateLimit: return ["event": "claudeRateLimit"]
        case .removeItem(let id): return ["event": "removeItem", "id": id]
        case .usageLimits(let limits): return ["event": "usageLimits", "windows": limits.windows.count]
        }
    }

    /// Which request a conversation took, by its kind alone: never the message or its files.
    static func orchestration(_ request: AgentChatRequest) -> (session: String, payload: [String: Any])? {
        guard let child = Mirror(reflecting: request).children.first, let kind = child.label else { return nil }
        let values = Mirror(reflecting: child.value).children.map(\.value) + [child.value]
        guard let session = values.lazy.compactMap({ $0 as? SessionId }).first else { return nil }
        return (session.description, ["request": kind])
    }
}
