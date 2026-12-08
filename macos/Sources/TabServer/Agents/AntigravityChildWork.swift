import Darwin
import Foundation
import SQLite3
import TabProtocol

// What Antigravity keeps under its app data root's `brain/<conversation>/.system_generated`,
// read-only: a conversation's `logs/transcript.jsonl`, one step a line, the subagents it
// started, their inboxes and its swarm. agy reports these only on disk, not over ACP.
// Shapes are from agy 1.5 and the provider source's AntigravityChildWork.ts.

/// A conversation's step log, `transcript.jsonl`.
internal enum AntigravityTranscript {
    /// The most of a transcript's end that is read.
    static let tailBytes = 256 * 1024

    /// One step: `{step_index, source, type, status, created_at, model, content, thinking, error, tool_calls}`.
    struct Step {
        struct ToolCall {
            var name: String
            /// Its arguments, each value of which agy records as JSON text, decoded.
            var arguments: [String: Any]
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
                var arguments: [String: Any] = [:]
                for (key, value) in call["args"] as? [String: Any] ?? [:] {
                    if let text = value as? String, let data = text.data(using: .utf8),
                       let decoded = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                        arguments[key] = decoded
                    } else {
                        arguments[key] = value
                    }
                }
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

    /// An RFC 3339 time, with or without fractions of a second, which agy writes to the microsecond.
    static func date(_ text: String) -> Date? {
        let text = text.replacingOccurrences(of: #"(\.\d{3})\d+"#, with: "$1", options: .regularExpression)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}

/// A message in a conversation's inbox, `.system_generated/messages/<id>.json`.
internal struct AntigravityInboxMessage {
    var id: String?
    var sender: String
    var priority: String?
    var timestamp: Date?
    var content: String?
    /// The conversation whose tool call wrote it, and that call: a launch names its
    /// `invoke_subagent` or `swarm` call, whose ID is the ACP `toolCallId`.
    var toolConversation: String?
    var toolCallID: String?
    var toolName: String?
    var toolArguments: String?
    /// The conversation a system notice, such as "has gone idle", is about.
    var aboutConversation: String?

    init(sender: String) { self.sender = sender }

    init?(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sender = object["sender"] as? String else { return nil }
        self.sender = sender
        id = object["id"] as? String
        priority = object["priority"] as? String
        timestamp = (object["timestamp"] as? String).flatMap(AntigravityChildWork.date)
        content = object["content"] as? String
        let source = object["sourceMetadata"] as? [String: Any]
        aboutConversation = source?["conversationId"] as? String
        let tool = source?["tool"] as? [String: Any]
        toolConversation = tool?["conversationId"] as? String
        let call = tool?["toolCall"] as? [String: Any]
        toolCallID = call?["id"] as? String
        toolName = call?["name"] as? String
        toolArguments = call?["argumentsJson"] as? String
    }
}

/// The subagents and swarm workers an Antigravity session started, followed in its records.
///
/// In agy 1.5 `invoke_subagent` returns at once while the child works on in a conversation
/// of its own, and nothing over ACP says when it ends, so the turn would end under it. Each
/// launch call is noted from the session's updates; its child is the one whose inbox holds
/// the root's message naming that call. A child is done once the root's inbox holds its
/// message, or the system's idle notice about it, or its record says it was killed, and works
/// again once the root writes to it after that. Swarm workers follow the swarm's roster. Every
/// read is bounded and fails closed: what can't be read proves nothing.
internal final class AntigravityChildren {
    static let maxMessageFiles = 8_192
    static let maxInboxEntries = 16_384
    static let maxChildren = 1_024
    /// How long a launch waits to find its child before it is given up.
    static let linkWindow: TimeInterval = 120

    /// The titles Antigravity gives a subagent launch: running, asking, and auto-approved.
    static let launchTitles: Set<String> = ["Running start_subagent", "Run start_subagent?", "Running invoke_subagent",
                                            "Run invoke_subagent?", "Run invoke_subagent"]
    static let swarmTitles: Set<String> = ["Running swarm", "Run swarm?", "Run swarm"]

    struct Launch {
        var callID: String
        var itemID: String
        var swarm: Bool
        /// Each child it starts: its role and prompt, once the input arrived.
        var roles: [(role: String, prompt: String)] = []
        var notedAt: Date
        var linked = 0
    }

    struct Child {
        var id: String
        var callID: String
        var toolUseID: String
        var role: String
        var prompt: String
        var typeName: String?
        var swarm: Bool
        var status: AgentSubagent.Status = .running
        var startedAt: Date
        var finishedAt: Date?
        var model: String?
        var toolUses = 0
        var activity: String?
        var items: [AgentChatItem] = []
        var transcriptStamp: [Int64] = []
    }

    private(set) var launches: [String: Launch] = [:]
    private var children: [String: Child] = [:]
    private var order: [String] = []
    /// Children whose launch belongs to a call this runtime never saw.
    private var foreign: Set<String> = []
    /// Inboxes read, by conversation, with the folder's stamp they were read at.
    private var inboxes: [String: (stamp: [Int64], messages: [AntigravityInboxMessage])] = [:]

    /// Whether a child this session started still works.
    var working: Bool { children.values.contains { $0.status == .running } }
    var isEmpty: Bool { children.isEmpty && launches.isEmpty }

    /// Whether the records are worth reading again: a child works, or a launch waits for its child.
    func needsPolling(now: Date = Date()) -> Bool {
        working || launches.values.contains { $0.linked < max(1, $0.roles.count) && now.timeIntervalSince($0.notedAt) < Self.linkWindow }
    }

    /// Whether a tool call starts subagents: `invoke_subagent`, or the swarm's `add`.
    static func isLaunch(_ update: [String: Any], title: String?) -> Bool {
        let meta = update["_meta"] as? [String: Any]
        guard meta?["is_mcp_tool_call"] as? Bool != true, let title else { return false }
        return launchTitles.contains(title.trimmingCharacters(in: .whitespaces))
    }

    /// Notes a tool call update that may start children; returns whether it does.
    @discardableResult
    func note(_ update: [String: Any], itemID: String) -> Bool {
        guard let callID = update["toolCallId"] as? String, !callID.isEmpty, callID.utf8.count <= 1000 else { return false }
        let meta = update["_meta"] as? [String: Any]
        guard meta?["is_mcp_tool_call"] as? Bool != true else { return false }
        let title = (update["title"] as? String)?.trimmingCharacters(in: .whitespaces)
        let swarmMeta = (meta?["antigravity"] as? [String: Any])?["swarm"] as? [String: Any]
        let kind = update["kind"] as? String
        let swarm = (swarmMeta?["tool"] as? String == "swarm" || title.map(Self.swarmTitles.contains) == true)
            && (kind == nil || kind == "other")
        if launches[callID] == nil {
            guard swarm || title.map(Self.launchTitles.contains) == true, launches.count < Self.maxChildren else { return false }
            launches[callID] = Launch(callID: callID, itemID: itemID, swarm: swarm, notedAt: Date())
            // A child passed over before may belong to this launch.
            foreign.removeAll()
        }
        guard var launch = launches[callID] else { return false }
        if let raw = update["rawInput"] as? [String: Any], !raw.isEmpty {
            if launch.swarm {
                let action = (swarmMeta?["action"] as? String) ?? (raw["action"] as? String)
                guard action?.trimmingCharacters(in: .whitespaces).lowercased() == "add" else {
                    launches.removeValue(forKey: callID)
                    return false
                }
            }
            if let roles = Self.roles(raw), !roles.isEmpty { launch.roles = roles }
        }
        launches[callID] = launch
        return true
    }

    /// The children a launch's input asks for: `{Role, Prompt}`, an older `{Subagents: [...]}`,
    /// or the swarm's `add` with `name`, `role`, `brief`, `n` and `tasks`.
    static func roles(_ raw: [String: Any]) -> [(role: String, prompt: String)]? {
        if let role = raw["Role"] as? String, let prompt = raw["Prompt"] as? String { return [(role, prompt)] }
        if let batch = raw["Subagents"] as? [[String: Any]], !batch.isEmpty {
            let roles = batch.prefix(64).compactMap { entry -> (String, String)? in
                guard let role = entry["Role"] as? String, let prompt = entry["Prompt"] as? String else { return nil }
                return (role, prompt)
            }
            return roles.count == min(batch.count, 64) ? roles : nil
        }
        guard (raw["action"] as? String)?.trimmingCharacters(in: .whitespaces).lowercased() == "add" else { return nil }
        let name = (raw["name"] as? String ?? "").trimmingCharacters(in: .whitespaces).replacingOccurrences(of: #"^@"#, with: "", options: .regularExpression)
        let brief = (raw["brief"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let tasks = (raw["tasks"] as? [Any] ?? []).compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
        let requested = (raw["n"] as? NSNumber).map { Int(truncating: $0) } ?? 0
        let count = min(max(tasks.count, requested, 1), 64)
        let role = (raw["role"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let suffix = role.isEmpty || role == "worker" ? "" : " (\(role))"
        return (0..<count).map { index in
            let task = index < tasks.count ? tasks[index] : ""
            let prompt = !brief.isEmpty && !task.isEmpty ? brief + "\n\n" + task : brief.isEmpty ? task : brief
            if count == 1 { return (name.isEmpty ? "Swarm worker" + suffix : "@" + name + suffix, prompt) }
            return (name.isEmpty ? "Swarm worker \(index + 1)" + suffix : "@\(name)-\(index + 1)" + suffix, prompt)
        }
    }

    /// Takes on the children of an earlier run of the session that still work: agy resumes
    /// them after a restart, but this runtime never saw the calls that started them. Each is
    /// adopted under its launch call's tool item. Returns whether any was.
    @discardableResult
    func adoptDetached(root: URL, session: String, now: Date = Date()) -> Bool {
        guard AntigravityChildWork.validID(session), let ids = Self.recordIDs(root: root, session: session) else { return false }
        var adopted = false
        var reported: [String: Date]?
        for id in ids.prefix(Self.maxChildren) where children[id] == nil {
            guard let record = Self.record(root: root, session: session, child: id),
                  record["state"] as? String != "SUBAGENT_STATE_KILLED",
                  let messages = inbox(root: root, conversation: id),
                  let launchMessage = Self.launchMessage(messages, session: session), launchMessage.toolName == "invoke_subagent",
                  let callID = launchMessage.toolCallID, callID.utf8.count <= 1000 else { continue }
            if reported == nil {
                guard let rootInbox = inbox(root: root, conversation: session) else { return adopted }
                var times: [String: Date] = [:]
                for message in rootInbox {
                    guard let child = message.sender == "system" ? message.aboutConversation : message.sender else { continue }
                    times[child] = max(times[child] ?? .distantPast, message.timestamp ?? .distantFuture)
                }
                reported = times
            }
            // Only a child still at work: never reported, or told more since it last did.
            if let last = reported?[id], !messages.contains(where: { $0.sender == session && ($0.timestamp ?? .distantPast) > last }) {
                continue
            }
            if launches[callID] == nil, launches.count < Self.maxChildren {
                var roles: [(role: String, prompt: String)] = []
                if let json = launchMessage.toolArguments?.data(using: .utf8),
                   let raw = try? JSONSerialization.jsonObject(with: json) as? [String: Any] {
                    roles = Self.roles(raw) ?? []
                }
                launches[callID] = Launch(callID: callID, itemID: "acp-tool:" + callID, swarm: false, roles: roles, notedAt: now)
            }
            foreign.remove(id)
            let before = children.count
            link(id, root: root, session: session, now: now)
            if children.count > before { adopted = true }
        }
        return adopted
    }

    /// The user's prompt: finished children have been seen.
    func clearFinished() -> Bool {
        let finished = children.values.filter { $0.status != .running }.map(\.id)
        guard !finished.isEmpty else { return false }
        for id in finished { children.removeValue(forKey: id) }
        order.removeAll { children[$0] == nil }
        return true
    }

    // MARK: Reading the records

    /// Reads the records again. Returns whether the list of children changed, and the
    /// tool IDs whose steps did.
    func refresh(root: URL, session: String, now: Date = Date()) -> (listChanged: Bool, steps: [String]) {
        guard AntigravityChildWork.validID(session) else { return (false, []) }
        let before = children.mapValues { [$0.status.rawValue, $0.activity ?? "", $0.model ?? "", String($0.toolUses)] }
        let roster = Self.roster(root: root, session: session)
        var ids = Self.recordIDs(root: root, session: session) ?? []
        for id in roster.keys where !ids.contains(id) { ids.append(id) }
        for id in ids.prefix(Self.maxChildren) where children[id] == nil && !foreign.contains(id) {
            link(id, root: root, session: session, now: now)
        }
        // The root's inbox: each child's latest report, an undated one counting as the latest.
        var reported: [String: Date] = [:]
        let rootInbox = inbox(root: root, conversation: session)
        for message in rootInbox ?? [] {
            let child = message.sender == "system" ? message.aboutConversation : message.sender
            guard let child else { continue }
            reported[child] = max(reported[child] ?? .distantPast, message.timestamp ?? .distantFuture)
        }
        var changedSteps: [String] = []
        for id in order {
            guard var child = children[id] else { continue }
            let status = self.status(of: child, roster: roster[id], record: Self.record(root: root, session: session, child: id),
                                     reported: rootInbox == nil ? nil : reported, root: root, session: session)
            if status != child.status {
                child.status = status
                child.finishedAt = status == .running ? nil : now
            }
            if let url = AntigravityTranscript.url(root: root, conversation: id) {
                let stamp = Self.stamp(url)
                if stamp != child.transcriptStamp || before[id]?.first != child.status.rawValue {
                    child.transcriptStamp = stamp
                    let steps = AntigravityTranscript.steps(root: root, conversation: id)
                    child.model = steps.reversed().first { $0.type == "PLANNER_RESPONSE" && $0.model?.isEmpty == false }?.model ?? child.model
                    child.toolUses = steps.reduce(0) { $0 + $1.toolCalls.count }
                    let items = Self.items(steps, child: child, finished: child.status != .running)
                    child.activity = Self.activity(items, finished: child.status != .running) ?? child.activity
                    if items != child.items {
                        child.items = items
                        changedSteps.append(child.toolUseID)
                    }
                }
            }
            children[id] = child
        }
        let after = children.mapValues { [$0.status.rawValue, $0.activity ?? "", $0.model ?? "", String($0.toolUses)] }
        return (after != before, changedSteps)
    }

    /// The message in a child's inbox the root's launch call wrote, naming that call.
    private static func launchMessage(_ messages: [AntigravityInboxMessage], session: String) -> AntigravityInboxMessage? {
        messages.first { message in
            message.sender == session && (message.toolConversation == nil || message.toolConversation == session)
                && (message.toolName == "invoke_subagent" || message.toolName == "swarm") && message.toolCallID != nil
        }
    }

    /// Links a child to the launch its inbox names, when this runtime noted it; else to the
    /// one the session's own step log records as starting it.
    private func link(_ id: String, root: URL, session: String, now: Date) {
        guard let messages = inbox(root: root, conversation: id) else { return }
        var launchMessage = Self.launchMessage(messages, session: session)
        if launchMessage == nil, let record = AntigravityInvokeRecords.find(child: id, root: root, session: session),
           let callID = record.callID {
            // No message links it: the session's `INVOKE_SUBAGENT` step names the call.
            var message = AntigravityInboxMessage(sender: session)
            message.toolCallID = callID
            message.toolName = "invoke_subagent"
            if launches[callID]?.roles.isEmpty == true, !record.roles.isEmpty { launches[callID]?.roles = record.roles }
            launchMessage = message
        }
        guard let launchMessage, let callID = launchMessage.toolCallID else { return }
        guard var launch = launches[callID] else {
            foreign.insert(id)
            return
        }
        let record = Self.record(root: root, session: session, child: id)
        let descriptorRole = record?["role"] as? String
        // A swarm worker's record names it "Swarm Worker (<name>)".
        let swarmLabel = descriptorRole.flatMap { role -> String? in
            guard role.hasPrefix("Swarm Worker ("), role.hasSuffix(")") else { return nil }
            return "@" + role.dropFirst("Swarm Worker (".count).dropLast().trimmingCharacters(in: .whitespaces)
        }
        var roles = launch.roles
        if roles.isEmpty, let json = launchMessage.toolArguments?.data(using: .utf8),
           let raw = try? JSONSerialization.jsonObject(with: json) as? [String: Any] {
            roles = Self.roles(raw) ?? []
        }
        let matched = swarmLabel.flatMap { label in roles.first { $0.role.hasPrefix(label) } }
            ?? (launch.linked < roles.count ? roles[launch.linked] : roles.first)
        let toolUseID = launch.linked == 0 ? launch.itemID : launch.itemID + "#" + id
        launch.linked += 1
        launches[callID] = launch
        guard order.count < Self.maxChildren else { return }
        children[id] = Child(id: id, callID: callID, toolUseID: toolUseID,
                             role: swarmLabel ?? matched?.role ?? descriptorRole ?? "",
                             prompt: matched?.prompt ?? launchMessage.content ?? "",
                             typeName: (record?["typeName"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                             swarm: launch.swarm, startedAt: launchMessage.timestamp ?? now)
        order.append(id)
    }

    private func status(of child: Child, roster member: SwarmMember?, record: [String: Any]?,
                        reported: [String: Date]?, root: URL, session: String) -> AgentSubagent.Status {
        if let member {
            if member.killed || member.stopped { return .stopped }
            if member.parked { return .completed }
        }
        // `manage_subagents` kill only marks the record: a killed child never reports.
        if record?["state"] as? String == "SUBAGENT_STATE_KILLED" { return .stopped }
        // The swarm's roster says how its workers are, over notices they leave in the inbox.
        if member != nil { return .running }
        // An inbox that can't be read proves nothing: the child keeps its status.
        guard let reported else { return child.status }
        guard let last = reported[child.id] else { return .running }
        guard let messages = inbox(root: root, conversation: child.id) else { return child.status }
        let instructed = messages.contains { $0.sender == session && ($0.timestamp ?? .distantPast) > last }
        return instructed ? .running : .completed
    }

    /// A conversation's inbox, read again only when its folder changed; nil past a bound or
    /// when a message can't be read, so nothing is proven from part of it.
    private func inbox(root: URL, conversation: String) -> [AntigravityInboxMessage]? {
        guard let folder = AntigravityChildWork.managedDirectory(root: root, conversation: conversation, ".system_generated", "messages") else {
            return []
        }
        let stamp = Self.stamp(folder)
        if let cached = inboxes[conversation], cached.stamp == stamp { return cached.messages }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
              names.count <= Self.maxInboxEntries else { return nil }
        let files = names.filter { $0.hasSuffix(".json") && $0 != "read.json" }
        guard files.count <= Self.maxMessageFiles else { return nil }
        var messages: [AntigravityInboxMessage] = []
        for name in files {
            guard let data = AntigravityChildWork.read(folder.appendingPathComponent(name)),
                  let message = AntigravityInboxMessage(data) else { return nil }
            messages.append(message)
        }
        if inboxes.count > 2 * Self.maxChildren { inboxes.removeAll() }
        inboxes[conversation] = (stamp, messages)
        return messages
    }

    /// Whether the root has a reply coming it hasn't begun to write: a high-priority message
    /// in its inbox it hasn't read, or a message it took in last with no reply after it.
    func rootReplyPending(root: URL, session: String) -> Bool {
        if let folder = AntigravityChildWork.managedDirectory(root: root, conversation: session, ".system_generated", "messages") {
            let receipts = AntigravityChildWork.read(folder.appendingPathComponent("read.json"))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            if inbox(root: root, conversation: session)?.contains(where: {
                $0.priority == "MESSAGE_PRIORITY_HIGH" && $0.id.map { receipts[$0] as? Bool != true } ?? true
            }) == true { return true }
        }
        guard let last = AntigravityTranscript.steps(root: root, conversation: session, bytes: 64 * 1024).last,
              last.type == "SYSTEM_MESSAGE" else { return false }
        let content = last.content ?? ""
        return content.contains("priority=MESSAGE_PRIORITY_HIGH") || !content.contains("priority=MESSAGE_PRIORITY_LOW")
    }

    // MARK: Records

    struct SwarmMember {
        var killed: Bool
        var stopped: Bool
        var parked: Bool
    }

    /// The swarm's roster, `swarm/members.json`, by worker conversation; its coordinator left out.
    static func roster(root: URL, session: String) -> [String: SwarmMember] {
        guard let url = AntigravityChildWork.managedFile(root: root, conversation: session, ".system_generated", "swarm", "members.json"),
              let data = AntigravityChildWork.read(url),
              let members = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["members"] as? [String: Any] else { return [:] }
        var roster: [String: SwarmMember] = [:]
        for case let member as [String: Any] in members.values {
            guard let id = member["conversation_id"] as? String, AntigravityChildWork.validID(id),
                  member["role"] as? String != "coordinator" else { continue }
            let desired = member["desired_state"] as? String, phase = member["phase"] as? String
            roster[id] = SwarmMember(killed: member["killed"] as? Bool == true || desired == "KILLED" || phase == "KILLED",
                                     stopped: desired == "STOPPED" || phase == "STOPPED",
                                     parked: ["mentions", "anything"].contains(member["wake_mode"] as? String ?? ""))
            if roster.count >= maxChildren { break }
        }
        return roster
    }

    /// The children the session's records list, `subagents/<child>.json`; nil past the bound.
    static func recordIDs(root: URL, session: String) -> [String]? {
        guard let folder = AntigravityChildWork.managedDirectory(root: root, conversation: session, ".system_generated", "subagents"),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        let ids = names.compactMap { name -> String? in
            guard name.hasSuffix(".json") else { return nil }
            let id = String(name.dropLast(5))
            return AntigravityChildWork.validID(id) ? id : nil
        }
        return ids.count > maxChildren ? nil : ids.sorted()
    }

    /// A child's record: `{conversationId, subagentDescriptor: {typeName, role}, state, …}`,
    /// flattened to its state, role and type; nil when it names another conversation.
    static func record(root: URL, session: String, child: String) -> [String: Any]? {
        guard let url = AntigravityChildWork.managedFile(root: root, conversation: session, ".system_generated", "subagents", child + ".json"),
              let data = AntigravityChildWork.read(url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let named = object["conversationId"] as? String, named != child { return nil }
        let descriptor = object["subagentDescriptor"] as? [String: Any]
        var record: [String: Any] = [:]
        record["state"] = object["state"]
        record["role"] = descriptor?["role"]
        record["typeName"] = descriptor?["typeName"]
        return record
    }

    /// A file's or folder's size and modification time, which change when it does.
    static func stamp(_ url: URL) -> [Int64] {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return [] }
        return [Int64(info.st_size), Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec), Int64(info.st_ino)]
    }

    // MARK: Publishing

    /// The children, as the conversation's subagents list shows them.
    func subagents() -> [AgentSubagent] {
        order.compactMap { children[$0] }.prefix(AgentSubagent.maxCount).map { child in
            let firstLine = child.prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let description = child.role.isEmpty ? (firstLine.isEmpty ? "Subagent" : firstLine) : child.role
            let type = child.typeName ?? (child.swarm ? "Swarm worker" : nil)
            let agentType = [type, child.model].compactMap { $0 }.joined(separator: " · ")
            return AgentSubagent(id: child.id, toolUseID: child.toolUseID, description: String(description.prefix(512)),
                                 agentType: agentType.isEmpty ? nil : String(agentType.prefix(256)), background: true,
                                 status: child.status, activity: child.activity.map { String($0.prefix(512)) },
                                 toolUses: child.toolUses, startedAt: child.startedAt, finishedAt: child.finishedAt)
        }
    }

    /// A child's own steps, by its tool ID.
    func items(toolUseID: String) -> [AgentChatItem]? {
        children.values.first { $0.toolUseID == toolUseID }?.items
    }

    // MARK: Steps

    private static let resultlessTypes: Set<String> = ["PLANNER_RESPONSE", "SYSTEM_MESSAGE", "USER_INPUT", "CHECKPOINT", "ERROR_MESSAGE"]
    private static let readTools: Set<String> = ["read_file", "view_file", "view_file_outline", "view_code_item", "list_dir"]
    private static let editTools: Set<String> = ["edit_file", "write_file", "write_to_file", "replace_file_content", "multi_replace_file_content"]
    private static let commandTools: Set<String> = ["run_command", "bash", "shell"]
    private static let searchTools: Set<String> = ["grep_search", "find_by_name", "glob", "ripgrep"]
    private static let webSearchTools: Set<String> = ["search_web", "web_search"]
    private static let fetchTools: Set<String> = ["read_url_content", "fetch_url"]

    /// A child's transcript as steps the subagent window shows: its thinking, replies, tool
    /// calls paired with their results, the messages it was sent, and its errors. `finished`
    /// settles anything left running.
    static func items(_ steps: [AntigravityTranscript.Step], child: Child, finished: Bool) -> [AgentChatItem] {
        let prefix = "agy-child:\(child.id):"
        let prompt = child.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var items: [AgentChatItem] = []
        var index = 0
        while index < steps.count {
            let step = steps[index]
            index += 1
            let id = prefix + "step:\(step.index)"
            switch step.type {
            case "CHECKPOINT":
                continue
            case "SYSTEM_MESSAGE":
                if step.index == 0, prompt.isEmpty || step.content?.contains(prompt) == true { continue }
                if let text = deliveredMessage(step.content) {
                    items.append(AgentChatItem(id: id + ":user", kind: .user, text: clip(text), createdAt: step.createdAt))
                }
            case "USER_INPUT":
                if let text = step.content?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    items.append(AgentChatItem(id: id + ":user", kind: .user, text: clip(text), createdAt: step.createdAt))
                }
            case "ERROR_MESSAGE":
                if let text = (step.error ?? step.content)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    items.append(AgentChatItem(id: id + ":error", kind: .notice, text: clip(text, 4000), createdAt: step.createdAt,
                                               workContext: .init(itemType: "error", sourceStatus: "error")))
                }
            case "PLANNER_RESPONSE":
                let running = !finished && ["RUNNING", "PENDING", "IN_PROGRESS"].contains(step.status?.uppercased() ?? "")
                if let thinking = step.thinking?.trimmingCharacters(in: .whitespacesAndNewlines), !thinking.isEmpty {
                    items.append(AgentChatItem(id: id + ":thinking", kind: .tool, text: "Thinking", detail: clip(thinking),
                                               isComplete: !running, createdAt: step.createdAt,
                                               workContext: .init(itemType: "reasoning", sourceStatus: running ? "running" : "completed")))
                }
                if let content = step.content?.trimmingCharacters(in: .whitespacesAndNewlines), !content.isEmpty {
                    items.append(AgentChatItem(id: id + ":assistant", kind: .assistant, text: clip(content), createdAt: step.createdAt))
                }
                // Each call pairs with the steps after it, one result each, up to the next turn.
                var results: [AntigravityTranscript.Step] = []
                while index < steps.count, results.count < step.toolCalls.count {
                    let candidate = steps[index]
                    if candidate.type == "CHECKPOINT" { index += 1; continue }
                    if resultlessTypes.contains(candidate.type) { break }
                    results.append(candidate)
                    index += 1
                }
                for (number, call) in step.toolCalls.enumerated() {
                    let result = number < results.count ? results[number] : nil
                    items.append(tool(call, result: result, id: id + ":tool:\(number)", finished: finished,
                                      createdAt: result?.createdAt ?? step.createdAt))
                }
            default:
                if step.status?.uppercased() == "ERROR",
                   let text = (step.error ?? cleaned(step.content))?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    items.append(AgentChatItem(id: id + ":error", kind: .notice, text: clip(text, 4000), createdAt: step.createdAt,
                                               workContext: .init(itemType: "error", sourceStatus: "error")))
                }
            }
        }
        if items.count > AgentSubagentTranscript.maxItems { items.removeFirst(items.count - AgentSubagentTranscript.maxItems) }
        var bytes = items.reduce(0) { $0 + $1.transcriptByteCount }
        while bytes > AgentSubagentTranscript.maxBytes, items.count > 1 { bytes -= items.removeFirst().transcriptByteCount }
        return items
    }

    private static func tool(_ call: AntigravityTranscript.Step.ToolCall, result: AntigravityTranscript.Step?, id: String,
                             finished: Bool, createdAt: Date?) -> AgentChatItem {
        let name = call.name.trimmingCharacters(in: .whitespaces)
        let lower = name.lowercased()
        let input = call.arguments.filter { $0.key != "toolSummary" }
        func field(_ keys: String...) -> String? {
            keys.lazy.compactMap { (input[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        }
        let summary = (call.arguments["toolSummary"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let status: AgentToolActivity.Status
        switch result?.status?.uppercased() {
        case nil: status = finished ? .interrupted : .running
        case "ERROR", "FAILED", "CANCELED", "CANCELLED": status = .failed
        case "RUNNING", "PENDING", "IN_PROGRESS": status = finished ? .interrupted : .running
        default: status = .completed
        }
        let errorText = result?.error?.trimmingCharacters(in: .whitespacesAndNewlines)
        let content = cleaned(result?.content)
        let output = status == .failed ? (errorText?.isEmpty == false ? errorText : content) : (content ?? errorText)
        var activity = AgentToolActivity(name: name, status: status)
        activity.input = agentRuntimeJSON(input).map { clip($0, 4000) }
        activity.output = output.map { AcpSessionUpdates.boundOutput($0) }
        var title = summary ?? name
        if readTools.contains(lower) {
            activity.category = .read
            if let path = field("Path", "AbsolutePath", "File", "DirectoryPath", "path", "file_path", "filePath") { activity.filePaths = [path] }
        } else if editTools.contains(lower) {
            activity.category = .edit
            if let path = field("Path", "TargetFile", "AbsolutePath", "path", "file_path", "filePath") { activity.filePaths = [path] }
        } else if commandTools.contains(lower) {
            activity.category = .command
            activity.presentation = .command
            let command = field("CommandLine", "command_line", "commandLine", "command")
            if let command { activity.input = AcpSessionUpdates.boundCommandLine(command) }
            title = summary ?? command ?? name
        } else if searchTools.contains(lower) {
            activity.category = .search
            if let query = field("Query", "Pattern", "query", "pattern") { activity.searchPatterns = [query] }
        } else if webSearchTools.contains(lower) {
            activity.category = .web
            activity.presentation = .webSearch
            title = "Web search"
            if let query = field("query", "Query", "search_query", "q") { activity.searchPatterns = [query] }
            if let output { activity.webResults = AcpSessionUpdates.citedURLs(output).map { .init(url: $0) } }
        } else if fetchTools.contains(lower) {
            activity.category = .web
            if let url = field("Url", "url", "URL") { activity.urls = [url] }
        } else {
            activity.category = AgentToolActivity.category(for: name)
            activity.presentation = .dynamicTool
            if name.hasPrefix("mcp_") { title = "Run " + name }
        }
        let done = status != .running
        if done { activity.completedAt = result?.createdAt }
        var item = AgentChatItem(id: id, kind: .tool, text: String(title.prefix(512)), isComplete: done, tool: activity,
                                 createdAt: createdAt, updatedAt: createdAt,
                                 workContext: .init(sourceStatus: status == .running ? "running" : status == .failed ? "failed"
                                                    : status == .interrupted ? "interrupted" : "completed"))
        item.detail = activity.presentation == .command ? nil : activity.output
        return item
    }

    /// What the child does now, or said last once it finished.
    static func activity(_ items: [AgentChatItem], finished: Bool) -> String? {
        if finished, let reply = items.last(where: { $0.kind == .assistant }) {
            return reply.text.split(whereSeparator: \.isNewline).first.map { String($0.prefix(200)) }
        }
        guard let last = items.last(where: { $0.kind == .tool || $0.kind == .assistant }) else { return nil }
        return last.kind == .assistant ? "Writing" : last.text
    }

    /// The body of a message another agent sent: `<SYSTEM_MESSAGE>[Message] … content=…</SYSTEM_MESSAGE>`.
    static func deliveredMessage(_ content: String?) -> String? {
        guard let content else { return nil }
        var inner: Substring?
        if let open = content.range(of: "<SYSTEM_MESSAGE>") {
            let rest = content[open.upperBound...]
            let trimmed = rest.drop { $0.isWhitespace }
            if rest.prefix(rest.count - trimmed.count).contains("\n"), trimmed.hasPrefix("[Message]") {
                inner = trimmed.range(of: "</SYSTEM_MESSAGE>").map { trimmed[..<$0.lowerBound] } ?? trimmed
            }
        } else if content.drop(while: { $0.isWhitespace }).hasPrefix("[Message]") {
            inner = Substring(content)
        }
        guard let inner, let marker = inner.range(of: " content=") else { return nil }
        let text = inner[marker.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// A tool's output without the `Created At:` and `Completed At:` lines agy leads it with.
    static func cleaned(_ content: String?) -> String? {
        guard let content else { return nil }
        let lines = content.components(separatedBy: "\n")
        let start = lines.firstIndex { !$0.hasPrefix("Created At:") && !$0.hasPrefix("Completed At:") } ?? lines.count
        let text = lines[start...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func clip(_ text: String, _ limit: Int = 16_000) -> String {
        text.count <= limit ? text : String(text.prefix(limit)) + "…"
    }
}

/// Antigravity never completes a subagent's `client_view_file` call, then fails every call
/// still open with the next unrelated step's error. Reads Tab served are reported completed
/// instead. From the provider source's AntigravityProtocol.ts.
internal struct AntigravityReadRepair {
    static let titles: Set<String> = ["Running client_view_file", "Run client_view_file?"]

    private enum Outcome { case served, refused }
    private var open: [(callID: String, path: String, outcome: Outcome?)] = []
    /// The agent runs a client tool in the background, so its request can come before the call.
    private var early: [(path: String, outcome: Outcome)] = []

    /// The file a `client_view_file` call reads.
    static func path(_ update: [String: Any]) -> String? {
        guard let title = update["title"] as? String, titles.contains(title) else { return nil }
        let target = ((update["locations"] as? [[String: Any]])?.first?["path"] as? String)
            ?? (update["rawInput"] as? [String: Any])?["absolute_path"] as? String
        return target.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// An `fs/read_text_file` answers the oldest open read of its path. Returns the call a
    /// served read completes.
    mutating func attempted(path: String, served: Bool) -> String? {
        let outcome: Outcome = served ? .served : .refused
        if let index = open.firstIndex(where: { $0.path == path && $0.outcome == nil }) {
            open[index].outcome = outcome
            return served ? open[index].callID : nil
        }
        if early.count >= 64 { early.removeFirst() }
        early.append((path, outcome))
        return nil
    }

    /// A tool call update as it should read: a served read completes, and its later failure,
    /// which is another step's error, is taken back.
    mutating func repair(_ update: [String: Any]) -> [String: Any] {
        guard let callID = update["toolCallId"] as? String else { return update }
        if let path = Self.path(update), !open.contains(where: { $0.callID == callID }) {
            var outcome: Outcome?
            if let index = early.firstIndex(where: { $0.path == path }) { outcome = early.remove(at: index).outcome }
            if open.count >= 256 { open.removeFirst() }
            open.append((callID, path, outcome))
        }
        guard let index = open.firstIndex(where: { $0.callID == callID }) else { return update }
        let read = open[index]
        var repaired = update
        switch update["status"] as? String {
        case "pending", "in_progress":
            if read.outcome == .served { repaired["status"] = "completed" }
        case "completed":
            open.remove(at: index)
        case "failed":
            open.remove(at: index)
            if read.outcome == .served {
                repaired["status"] = "completed"
                repaired.removeValue(forKey: "rawOutput")
            }
        default:
            break
        }
        return repaired
    }
}

/// The `INVOKE_SUBAGENT` steps (type 127) of a session's step log, `conversations/<id>.db`,
/// which say which call started which children when no inbox message links them. Payloads
/// are the runtime's trajectory protobufs; only the length-delimited fields read are decoded.
/// From the provider source's AntigravityChildWork.ts.
internal enum AntigravityInvokeRecords {
    static let stepType = 127
    // Field numbers from exa.cortex_pb.
    static let stepMetadata = 5
    static let metadataToolCall = 4
    static let stepInvokeSubagent = 143
    static let invokeSpecs = 9
    static let invokeResults = 10
    static let maxStepBytes = 1024 * 1024
    static let maxRows = 200
    static let maxScanBytes = 8 * 1024 * 1024

    struct Record: Equatable {
        var callID: String?
        var roles: [(role: String, prompt: String)]
        var children: [String]
        static func == (a: Record, b: Record) -> Bool {
            a.callID == b.callID && a.children == b.children && a.roles.map(\.role) == b.roles.map(\.role)
                && a.roles.map(\.prompt) == b.roles.map(\.prompt)
        }
    }

    /// The length-delimited fields of a protobuf message, in order; nil for one that doesn't parse.
    static func fields(_ bytes: [UInt8]) -> [(Int, ArraySlice<UInt8>)]? {
        var fields: [(Int, ArraySlice<UInt8>)] = []
        var offset = 0
        func varint() -> UInt64? {
            var value: UInt64 = 0
            for shift in stride(from: 0, to: 64, by: 7) {
                guard offset < bytes.count else { return nil }
                let byte = bytes[offset]
                offset += 1
                value |= UInt64(byte & 0x7F) << UInt64(shift)
                if byte < 0x80 { return value }
            }
            return nil
        }
        while offset < bytes.count {
            guard let key = varint() else { return nil }
            let number = Int(key >> 3)
            switch key & 7 {
            case 0: guard varint() != nil else { return nil }
            case 1: offset += 8
            case 5: offset += 4
            case 2:
                guard let length = varint(), length <= UInt64(bytes.count - offset) else { return nil }
                fields.append((number, bytes[offset..<(offset + Int(length))]))
                offset += Int(length)
            default: return nil
            }
            guard offset <= bytes.count else { return nil }
        }
        return fields
    }

    private static func messages(_ bytes: ArraySlice<UInt8>?, _ field: Int) -> [ArraySlice<UInt8>]? {
        guard let bytes else { return nil }
        return fields(Array(bytes))?.filter { $0.0 == field }.map(\.1)
    }

    private static func message(_ bytes: ArraySlice<UInt8>?, _ field: Int) -> ArraySlice<UInt8>? {
        messages(bytes, field)?.first
    }

    private static func text(_ bytes: ArraySlice<UInt8>?, _ field: Int) -> String? {
        message(bytes, field).flatMap { String(bytes: $0, encoding: .utf8) }
    }

    /// An `INVOKE_SUBAGENT` step's call, the roles it asked for and the children it started.
    static func decode(_ payload: [UInt8]) -> Record? {
        let whole = payload[...]
        guard let invoke = message(whole, stepInvokeSubagent), let results = messages(invoke, invokeResults),
              let specs = messages(invoke, invokeSpecs) else { return nil }
        let children = results.map { text($0, 1) ?? "" }
        guard children.allSatisfy(AntigravityChildWork.validID) else { return nil }
        let callID = text(message(message(whole, stepMetadata), metadataToolCall), 1)
        return Record(callID: callID, roles: specs.map { (text($0, 2) ?? "", text($0, 3) ?? "") }, children: children)
    }

    /// The record that started `child`, when exactly one does.
    static func find(child: String, root: URL, session: String) -> Record? {
        guard AntigravityChildWork.validID(session), AntigravityChildWork.validID(child) else { return nil }
        let url = AntigravityAppData.conversations(root).appendingPathComponent(session + ".db")
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)
        var statement: OpaquePointer?
        let sql = "SELECT length(step_payload), CASE WHEN length(step_payload) <= ? THEN step_payload END FROM steps "
            + "WHERE step_type = ? AND step_format = 0 ORDER BY idx"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(maxStepBytes))
        sqlite3_bind_int(statement, 2, Int32(stepType))
        var rows = 0, bytes = 0
        var found: Record?
        while sqlite3_step(statement) == SQLITE_ROW {
            rows += 1
            let size = Int(sqlite3_column_int64(statement, 0))
            bytes += size
            // Past a bound, what wasn't read could name the child too.
            guard rows <= maxRows, size <= maxStepBytes, bytes <= maxScanBytes else { return nil }
            guard let blob = sqlite3_column_blob(statement, 1) else { continue }
            let payload = [UInt8](UnsafeRawBufferPointer(start: blob, count: Int(sqlite3_column_bytes(statement, 1))))
            guard let record = decode(payload), record.children.contains(child) else { continue }
            guard found == nil else { return nil }
            found = record
        }
        return found
    }
}
