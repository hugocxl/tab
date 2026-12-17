import Foundation
import TabCore
import TabProtocol

/// Pi's RPC mode, `pi --mode rpc`: one JSON object per LF-terminated line each way. Tab sends
/// commands with an `id` of its own (`tab-<n>`); Pi answers each with a `response` record that
/// carries the same `id`, and streams everything else as events.
enum PiRpc {
    /// A request's ID: `tab-0`, `tab-1`, and so on.
    static func requestID(_ serial: Int) -> String { "tab-\(serial)" }

    /// Splits Pi's output into records. Lines end at LF; a trailing CR is dropped, and U+2028 and
    /// U+2029 stay inside a line (a line reader that splits on them would cut a record in two).
    struct Framer {
        private var buffer = Data()
        /// The longest record kept; a longer one is dropped whole.
        var limit = AgentProcess.maxLineBytes
        private var dropping = false

        init(limit: Int = AgentProcess.maxLineBytes) { self.limit = limit }

        /// The complete lines in `chunk` and what came before it, without their line ends.
        mutating func append(_ chunk: Data) -> [Data] {
            var lines: [Data] = []
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let newline = chunk[start...].firstIndex(of: 10)
                let end = newline ?? chunk.endIndex
                if !dropping {
                    if buffer.count + (end - start) > limit {
                        buffer.removeAll()
                        dropping = true
                    } else {
                        buffer.append(chunk[start ..< end])
                    }
                }
                guard let newline else { break }
                if !dropping, !buffer.isEmpty { lines.append(PiRpc.trimCR(buffer)) }
                buffer.removeAll(keepingCapacity: true)
                dropping = false
                start = chunk.index(after: newline)
            }
            return lines
        }

        /// What is left once the output ends, as a last line.
        mutating func finish() -> [Data] {
            defer { buffer.removeAll(); dropping = false }
            return dropping || buffer.isEmpty ? [] : [PiRpc.trimCR(buffer)]
        }
    }

    static func trimCR(_ line: Data) -> Data {
        line.last == 13 ? Data(line.dropLast()) : line
    }

    /// One line as a record; nil for anything that isn't a JSON object.
    static func record(_ line: Data) -> [String: Any]? {
        let trimmed = trimCR(line)
        guard !trimmed.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: trimmed)) as? [String: Any]
    }

    /// The line Tab writes for `record`, LF-terminated.
    static func line(_ record: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes])
        data.append(10)
        return data
    }

    /// A failed response's error, cut to a sentence's length: Pi's own text can be long.
    static func errorText(_ record: [String: Any]) -> String {
        let raw: String
        if let text = record["error"] as? String {
            raw = text
        } else if let object = record["error"], JSONSerialization.isValidJSONObject(object),
                  let data = try? JSONSerialization.data(withJSONObject: object) {
            raw = String(decoding: data, as: UTF8.self)
        } else {
            raw = "unknown error"
        }
        return raw.count > 200 ? String(raw.prefix(200)) + "…" : raw
    }

    // MARK: Models

    /// Pi's reasoning levels, lowest first.
    static let thinkingLevels = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]

    /// The levels `model` takes: none unless it reasons; `xhigh` and `max` only where its
    /// `thinkingLevelMap` names them, and none its map sets to null.
    static func thinkingLevels(_ model: [String: Any]) -> [AgentReasoningEffort] {
        guard model["reasoning"] as? Bool == true else { return [] }
        let map = model["thinkingLevelMap"] as? [String: Any]
        return thinkingLevels.filter { level in
            let mapped = map?[level]
            if mapped is NSNull { return false }
            if level == "xhigh" || level == "max" { return mapped != nil }
            return true
        }.map(AgentReasoningEffort.init(rawValue:))
    }

    /// The models `get_available_models` lists, as `provider/id`, with the active model of
    /// `get_state` first and its thinking level as the default. Nil when the answer is malformed.
    static func models(_ data: Any?, state: Any? = nil) -> [AgentModelDescriptor]? {
        guard let rows = (data as? [String: Any])?["models"] as? [[String: Any]] else { return nil }
        let active = (state as? [String: Any])?["model"] as? [String: Any]
        let activeSlug = (active?["provider"] as? String).flatMap { provider in (active?["id"] as? String).map { "\(provider)/\($0)" } }
        let activeThinking = (state as? [String: Any])?["thinkingLevel"] as? String
        var seen = Set<String>()
        var models: [AgentModelDescriptor] = []
        for row in rows {
            guard let provider = (row["provider"] as? String)?.trimmingCharacters(in: .whitespaces), !provider.isEmpty,
                  let id = (row["id"] as? String)?.trimmingCharacters(in: .whitespaces), !id.isEmpty else { return nil }
            let slug = "\(provider)/\(id)"
            guard seen.insert(slug).inserted else { continue }
            let levels = thinkingLevels(row)
            let isActive = slug == activeSlug
            let fallback = levels.first { $0.rawValue == "medium" } ?? levels.first
            let chosen = isActive ? activeThinking.flatMap { level in levels.first { $0.rawValue == level } } ?? fallback : fallback
            let name = (row["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? slug
            models.append(AgentModelDescriptor(id: slug, title: name, reasoningEfforts: levels,
                                               defaultReasoningEffort: chosen, isDefault: isActive))
        }
        if let index = models.firstIndex(where: \.isDefault), index > 0 { models.insert(models.remove(at: index), at: 0) }
        return models
    }

    /// Splits a `provider/id` slug. Both halves may hold `/`, so the pairs Pi reported decide
    /// first; otherwise the first `/` does.
    static func resolveModel(_ slug: String, reported: [[String: Any]]) -> (provider: String, modelId: String)? {
        for row in reported {
            if let provider = row["provider"] as? String, let id = row["id"] as? String, "\(provider)/\(id)" == slug {
                return (provider, id)
            }
        }
        guard let slash = slug.firstIndex(of: "/"), slash != slug.startIndex, slug.index(after: slash) != slug.endIndex else { return nil }
        return (String(slug[..<slash]), String(slug[slug.index(after: slash)...]))
    }

    // MARK: Commands

    /// `/compact`, which Pi's RPC list leaves out though `compact` runs it.
    static let compactCommand = AgentCommandDescriptor(name: "compact", description: "Summarize the conversation to free up context",
                                                       argumentHint: "Optional instructions")

    /// The commands and skills `get_commands` lists, `/compact` first. Skills keep their
    /// bare names, as `$name` chips expand them.
    static func commands(_ data: Any?) -> [AgentCommandDescriptor] {
        var result = [compactCommand]
        var seen: Set<String> = ["compact"]
        for row in ((data as? [String: Any])?["commands"] as? [[String: Any]]) ?? [] {
            guard var name = (row["name"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { continue }
            let skill = row["source"] as? String == "skill"
            if skill, name.hasPrefix("skill:") { name.removeFirst("skill:".count) }
            guard !name.isEmpty, seen.insert(name).inserted else { continue }
            let description = (row["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let descriptor = AgentCommandDescriptor(name: name, description: description, isSkill: skill ? true : nil)
            guard descriptor.isValid else { continue }
            result.append(descriptor)
        }
        return result
    }

    /// `/compact` or `/compact <instructions>` as Pi's `compact` command; nil for any other text.
    static func compact(_ text: String) -> [String: Any]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/compact") else { return nil }
        let rest = trimmed.dropFirst("/compact".count)
        guard rest.isEmpty || rest.first?.isWhitespace == true else { return nil }
        let instructions = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        return instructions.isEmpty ? ["type": "compact"] : ["type": "compact", "customInstructions": instructions]
    }

    // MARK: Sign-in

    /// Reads `pi auth check --provider <p> --json --no-refresh`, which never prints a credential.
    static func auth(_ data: Data, succeeded: Bool) -> AgentProviderHealth.Auth {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let reason = json?["reason"] as? String {
            return reason == "credentials_not_configured" || reason == "expired" ? .signedOut : .unknown
        }
        for key in ["configured", "authenticated", "ok", "valid"] {
            if let value = json?[key] as? Bool { return value ? .signedIn : .signedOut }
        }
        return succeeded && json != nil ? .signedIn : .unknown
    }

    /// The provider Pi uses by default, from `settings.json` in its agent folder.
    static func defaultProvider(home: String) -> String? {
        let url = URL(fileURLWithPath: home).appendingPathComponent("settings.json")
        guard let data = try? Data(contentsOf: url), data.count < 1 << 20,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return (json["defaultProvider"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Arguments Tab chooses itself, which a provider's own arguments must not repeat.
    static let reservedArguments: Set<String> = ["--mode", "--session", "--no-session", "--continue", "-c", "--resume", "-r",
                                                 "--print", "-p", "--fork", "--session-id", "--export", "--help", "-h",
                                                 "--version", "-v", "--list-models"]

    /// The provider's arguments without those Tab sets, keeping each flag's value with it.
    static func userArguments(_ arguments: [String]) -> [String] {
        var kept: [String] = []
        var skipValue = false
        for argument in arguments {
            if skipValue { skipValue = false; continue }
            let flag = argument.split(separator: "=", maxSplits: 1).first.map(String.init) ?? argument
            if reservedArguments.contains(flag) {
                skipValue = !argument.contains("=") && ["--mode", "--session", "--resume", "-r", "--fork", "--session-id", "--export"].contains(flag)
                continue
            }
            kept.append(argument)
        }
        return kept
    }

    /// The command line of a conversation's Pi: RPC mode, its session file when it resumes one,
    /// the provider's arguments, then Tab's extension.
    static func sessionArguments(provider: [String], session: String?, extensionPath: String?, ephemeral: Bool = false,
                                 disableTools: Bool = false, noApprove: Bool = false) -> [String] {
        var arguments = ["--mode", "rpc"]
        if ephemeral { arguments.append("--no-session") } else if let session { arguments += ["--session", session] }
        let own = userArguments(provider)
        arguments += own
        if noApprove, !own.contains(where: { ["--approve", "-a", "--no-approve", "-na"].contains($0) }) { arguments.append("--no-approve") }
        if disableTools { arguments += ["--no-extensions", "--no-tools"] }
        if let extensionPath, !disableTools { arguments += ["--extension", extensionPath] }
        return arguments
    }

    // MARK: Async agents

    /// What the subagent extension's `subagent-async` widget lines say about its runs.
    static let asyncPrefix = "PI_SUBAGENT_ASYNC_JSON:"

    static func asyncSubagents(_ lines: Any?) -> [AgentSubagent] {
        var result: [AgentSubagent] = []
        for line in (lines as? [Any]) ?? [] {
            guard let line = line as? String, line.hasPrefix(asyncPrefix),
                  let snapshot = record(Data(line.dropFirst(asyncPrefix.count).utf8)),
                  let runs = snapshot["runs"] as? [[String: Any]] else { continue }
            for run in runs {
                guard let id = run["id"] as? String else { continue }
                let status: AgentSubagent.Status
                switch run["state"] as? String {
                case "complete", "completed", "partial": status = .completed
                case "failed", "rejected": status = .failed
                case "stopped", "cancelled": status = .stopped
                default: status = .running
                }
                let description = (run["task"] as? String) ?? (run["agent"] as? String) ?? "Pi agent"
                result.append(AgentSubagent(id: "pi-async:\(id)", description: String(description.prefix(200)),
                                            agentType: run["agent"] as? String, background: true, status: status,
                                            activity: run["activity"] as? String, provider: .pi))
            }
        }
        return result
    }
}

// MARK: - Discovery

/// Lists Pi's models, reasoning levels and commands without starting a conversation: one
/// short-lived `pi --mode rpc --no-session`. A project dialog at start (an MCP adapter asking
/// to approve a project server) can't be answered over RPC and makes Pi exit, so a Pi that
/// exits before answering is asked once more with `--no-approve`.
final class PiDiscovery: @unchecked Sendable {
    struct Inventory: Sendable {
        var models: [AgentModelDescriptor]
        var commands: [AgentCommandDescriptor]
        var activeModel: String?
    }

    private let queue = DispatchQueue(label: "tab.pi-discovery")
    private var process: AgentProcess?
    private var serial = 0
    private var state: Any?
    private var modelsData: Any?
    private var commandsData: Any?
    private var answered = false
    private var continuation: CheckedContinuation<Inventory?, Never>?

    /// Runs `launch` (its arguments come first) for the inventory, retrying with `--no-approve`
    /// when Pi exits before it answers and the arguments don't choose project trust themselves.
    static func discover(launch: AgentProcess.Launch, directory: String, timeout: TimeInterval) async -> Inventory? {
        if let inventory = await PiDiscovery().run(launch: launch, directory: directory, timeout: timeout) { return inventory }
        let trust: Set<String> = ["--approve", "-a", "--no-approve", "-na"]
        guard !launch.arguments.contains(where: trust.contains) else { return nil }
        var retry = launch
        retry.arguments.append("--no-approve")
        return await PiDiscovery().run(launch: retry, directory: directory, timeout: timeout)
    }

    private func run(launch: AgentProcess.Launch, directory: String, timeout: TimeInterval) async -> Inventory? {
        await withCheckedContinuation { continuation in
            queue.async {
                self.continuation = continuation
                self.queue.asyncAfter(deadline: .now() + timeout) { self.finish() }
                do {
                    self.process = try AgentProcess(launch: launch, directory: directory, onLine: { line in
                        self.queue.async { self.receive(line) }
                    }, onExit: { _, _ in
                        self.queue.async { self.finish() }
                    })
                    try self.send("get_state")
                } catch { self.finish() }
            }
        }
    }

    private func send(_ type: String) throws {
        try process?.write(["type": type, "id": PiRpc.requestID(serial)])
        serial += 1
    }

    private func receive(_ line: Data) {
        guard continuation != nil, let record = PiRpc.record(line), record["type"] as? String == "response",
              let id = record["id"] as? String else { return }
        let ok = record["success"] as? Bool == true
        do {
            switch id {
            case PiRpc.requestID(0):
                guard ok else { return finish() }
                state = record["data"]
                try send("get_available_models")
            case PiRpc.requestID(1):
                guard ok else { return finish() }
                modelsData = record["data"]
                answered = true
                try send("get_commands")
            case PiRpc.requestID(2):
                if ok { commandsData = record["data"] }
                finish()
            default: break
            }
        } catch { finish() }
    }

    private func finish() {
        guard let continuation else { return }
        self.continuation = nil
        // Pi quits without its cleanup on end of input, so it is signalled with its input open.
        process?.stop(keepingInput: true)
        process = nil
        guard answered, let models = PiRpc.models(modelsData, state: state) else { return continuation.resume(returning: nil) }
        let active = models.first(where: \.isDefault)?.id
        continuation.resume(returning: Inventory(models: models, commands: PiRpc.commands(commandsData), activeModel: active))
    }
}

// MARK: - Runtime

/// A conversation with Pi over its RPC mode.
///
/// Pi stays running between turns. Model and thinking level change in place (`set_model`,
/// `set_thinking_level`); a message sent while Pi works steers the running turn; the extension
/// Tab installs asks before tools run, through Pi's own confirm dialog, which arrives here as
/// an `extension_ui_request` and goes back as an `extension_ui_response`. Pi quits without its
/// cleanup when its input ends, so Tab keeps its input open and signals it to stop.
final class PiAgentRuntime: AgentSessionRuntime, @unchecked Sendable {
    private let queue = DispatchQueue(label: "tab.pi-runtime")
    private let provider: AgentChatProvider
    private let directory: String
    private var resumeSession: String?
    private let onEvent: @Sendable (AgentRuntimeEvent) -> Void
    private let launchOverride: AgentProcess.Launch?
    private let requestTimeout: TimeInterval
    private let extensionDirectory: URL

    private var launch = AgentLaunch()
    private var process: AgentProcess?
    private var processGeneration = 0
    private var serial = 0
    private var pending: [String: (Result<Any?, Error>) -> Void] = [:]
    private var closed = false
    private var failed = false
    private var busy = false
    private var interruptRequested = false
    private var started = false
    /// Pi's session file, the conversation's provider session.
    private(set) var sessionFile: String?
    private var reportedModels: [[String: Any]] = []
    private var appliedModel: String?
    private var appliedThinking: String?
    private var contextWindow: Int?
    private var accessMode: AgentAccessMode = .standard
    /// The access mode Pi was started with; the extension reads it once per process.
    private var launchedAccess: AgentAccessMode?
    private var turnSerial = 0
    private var messageOrdinal = 0
    /// Steers sent to the running turn that Pi hasn't taken in yet.
    private var unreadSteers = 0
    /// The open text and reasoning rows of the message streaming now, by content index.
    private var streams: [Int: AgentChatItem] = [:]
    private var tools: [String: AgentChatItem] = [:]
    private var toolArguments: [String: Any] = [:]
    /// Questions and approvals waiting on the user, by item ID: Pi's request ID and its method.
    private var requests: [String: (nativeID: String, method: String, key: String, protected: Bool)] = [:]
    /// Confirm titles and inputs the user allowed for the rest of the conversation.
    private var sessionApprovals: Set<String> = []
    private var subagents: [String: AgentSubagent] = [:]
    private var turnUsage = AgentTurnUsage()
    private var turnError: String?

    init(provider: AgentChatProvider = .pi, directory: String, resumeSession: String?,
         onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.provider = provider
        self.directory = directory
        self.resumeSession = resumeSession
        self.onEvent = onEvent
        launchOverride = nil
        requestTimeout = 30
        extensionDirectory = PiExtensionSource.defaultDirectory
    }

    /// Test seam: a local fake Pi, never a real provider or account.
    init(directory: String, resumeSession: String?, launch: AgentProcess.Launch, requestTimeout: TimeInterval = 10,
         extensionDirectory: URL, onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        provider = .pi
        self.directory = directory
        self.resumeSession = resumeSession
        self.onEvent = onEvent
        launchOverride = launch
        self.requestTimeout = requestTimeout
        self.extensionDirectory = extensionDirectory
    }

    private var name: String { (launch.provider ?? .builtIn(provider)).title }

    func prepare(_ launch: AgentLaunch) { queue.sync { self.launch = launch } }

    // MARK: Sending

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {
        try await send(text: text, model: model, reasoningEffort: reasoningEffort, attachments: [])
    }

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?,
              attachments: [StagedAgentAttachment]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.closed, !self.failed else {
                    return continuation.resume(throwing: AgentRuntimeError("Agent is closed or failed; open a new agent pane to resume."))
                }
                guard !self.busy else {
                    return continuation.resume(throwing: AgentRuntimeError("Wait for the current turn or interrupt it first."))
                }
                self.beginTurn()
                self.ensureStarted { result in
                    do {
                        try result.get()
                        self.select(model: model, effort: reasoningEffort) { result in
                            do {
                                try result.get()
                                try self.prompt(text: text, attachments: attachments, steering: false)
                                continuation.resume()
                            } catch {
                                self.endTurn(failure: error.localizedDescription)
                                continuation.resume(throwing: error)
                            }
                        }
                    } catch {
                        self.fail(error.localizedDescription)
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    /// A message sent while Pi works joins the running turn: Pi reads it at its next step.
    func steer(text: String, attachments: [StagedAgentAttachment]) async throws {
        try await perform {
            guard self.busy, self.process != nil else {
                throw AgentRuntimeError("\(self.name) isn't working on a response. Send the message instead.")
            }
            try self.prompt(text: text, attachments: attachments, steering: true)
        }
    }

    private func beginTurn() {
        busy = true
        interruptRequested = false
        turnSerial += 1
        messageOrdinal = 0
        streams.removeAll()
        turnUsage = AgentTurnUsage()
        turnError = nil
        if subagents.values.contains(where: { $0.status != .running }) {
            subagents = subagents.filter { $0.value.status == .running }
            onEvent(.subagents(Array(subagents.values)))
        }
        onEvent(.status(.working))
    }

    private func prompt(text: String, attachments: [StagedAgentAttachment], steering: Bool) throws {
        if !steering, attachments.isEmpty, let compact = PiRpc.compact(text) {
            request(compact, timeout: 0) { [weak self] result in
                guard let self else { return }
                if case .failure(let error) = result { self.endTurn(failure: error.localizedDescription) } else { self.endTurn() }
            }
            return
        }
        var images: [[String: Any]] = []
        var paths: [StagedAgentAttachment] = []
        for staged in attachments {
            let data = staged.attachment.data
            // A picture goes as what its bytes are, whatever its name says.
            if let mime = AcpAttachmentContent.imageType(data) {
                images.append(["type": "image", "data": data.base64EncodedString(), "mimeType": mime])
            } else {
                paths.append(staged)
            }
        }
        var message = AgentAttachments.prompt(text: text, attachments: paths)
        if !started, resumeSession == nil, let instructions = launch.instructions {
            message = "<system-reminder>\n\(instructions)\n</system-reminder>\n\n" + message
        }
        started = true
        var record: [String: Any] = ["type": "prompt", "message": message]
        if !images.isEmpty { record["images"] = images }
        if steering {
            record["streamingBehavior"] = "steer"
            unreadSteers += 1
        }
        request(record, timeout: 0) { [weak self] result in
            guard let self, case .failure(let error) = result else { return }
            if steering {
                self.unreadSteers = max(0, self.unreadSteers - 1)
                self.onEvent(.item(AgentChatItem(kind: .notice, text: "\(self.name) didn't take the message: \(error.localizedDescription)")))
            } else {
                self.endTurn(failure: error.localizedDescription)
            }
        }
    }

    // MARK: Model and thinking

    private func select(model: String?, effort: AgentReasoningEffort?, completion: @escaping (Result<Void, Error>) -> Void) {
        let applyThinking = {
            guard let effort, effort.rawValue != self.appliedThinking, PiRpc.thinkingLevels.contains(effort.rawValue) else {
                return completion(.success(()))
            }
            self.request(["type": "set_thinking_level", "level": effort.rawValue]) { result in
                // A level the model doesn't take falls back to Pi's own rather than failing the turn.
                if case .success = result { self.appliedThinking = effort.rawValue }
                completion(.success(()))
            }
        }
        guard let model, !model.isEmpty, model != "default", model != appliedModel else { return applyThinking() }
        let choose = {
            guard let parsed = PiRpc.resolveModel(model, reported: self.reportedModels) else {
                return completion(.failure(AgentRuntimeError("Pi models are named provider/model, such as anthropic/claude-sonnet-4-5.")))
            }
            self.request(["type": "set_model", "provider": parsed.provider, "modelId": parsed.modelId]) { result in
                switch result {
                case .success(let data):
                    self.appliedModel = model
                    // Pi resets thinking to the new model's default.
                    self.appliedThinking = nil
                    if let window = (data as? [String: Any])?["contextWindow"] as? Int { self.contextWindow = window }
                    self.onEvent(.resolvedModel(model))
                    applyThinking()
                case .failure(let error):
                    completion(.failure(AgentRuntimeError("Pi couldn't switch to \(model): \(error.localizedDescription)")))
                }
            }
        }
        if PiRpc.resolveModel(model, reported: reportedModels) != nil, reportedModels.contains(where: {
            "\($0["provider"] as? String ?? "")/\($0["id"] as? String ?? "")" == model
        }) { return choose() }
        // Extensions and models.json edits can add providers after the first listing.
        request(["type": "get_available_models"]) { result in
            if case .success(let data) = result, let rows = (data as? [String: Any])?["models"] as? [[String: Any]] {
                self.reportedModels = rows
            }
            choose()
        }
    }

    // MARK: Process

    private func ensureStarted(_ completion: @escaping (Result<Void, Error>) -> Void) {
        if process != nil, !(launchedAccess?.exceeds(accessMode) ?? false) {
            return completion(.success(()))
        }
        if process != nil {
            // The extension reads the access mode as Pi starts, so a stricter one needs a new Pi.
            stopProcess()
            resumeSession = sessionFile ?? resumeSession
        }
        do { try startProcess() } catch { return completion(.failure(error)) }
        request(["type": "get_state"]) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let data):
                self.adoptState(data)
                if let source = self.launch.forkSource, self.resumeSession == source {
                    self.fork(at: self.launch.forkPoint, source: source, completion: completion)
                    return
                }
                self.afterStart()
                completion(.success(()))
            }
        }
    }

    private func afterStart() {
        request(["type": "get_commands"]) { result in
            if case .success(let data) = result { self.onEvent(.commandDescriptors(PiRpc.commands(data))) }
        }
        request(["type": "get_available_models"]) { result in
            if case .success(let data) = result, let rows = (data as? [String: Any])?["models"] as? [[String: Any]] {
                self.reportedModels = rows
            }
        }
    }

    private func adoptState(_ data: Any?) {
        guard let state = data as? [String: Any] else { return }
        if let file = state["sessionFile"] as? String, !file.isEmpty, file != sessionFile {
            sessionFile = file
            onEvent(.providerSession(file))
        }
        if let model = state["model"] as? [String: Any], let provider = model["provider"] as? String, let id = model["id"] as? String {
            appliedModel = appliedModel ?? "\(provider)/\(id)"
            if let window = model["contextWindow"] as? Int { contextWindow = window }
        }
        if let thinking = state["thinkingLevel"] as? String { appliedThinking = thinking }
    }

    /// Forks the session Pi opened at `entry` (its latest when nil) into a new session file.
    private func fork(at entry: String?, source: String, completion: @escaping (Result<Void, Error>) -> Void) {
        let forkAt: (String) -> Void = { entryID in
            self.request(["type": "fork", "entryId": entryID]) { result in
                if case .failure(let error) = result { return completion(.failure(error)) }
                if (try? result.get()).flatMap({ ($0 as? [String: Any])?["cancelled"] as? Bool }) == true {
                    return completion(.failure(AgentRuntimeError("A Pi extension cancelled the fork.")))
                }
                self.request(["type": "get_state"]) { state in
                    let file = ((try? state.get()) as? [String: Any])?["sessionFile"] as? String
                    guard let file, file != source else {
                        return completion(.failure(AgentRuntimeError("Pi didn't make a separate session for the fork.")))
                    }
                    self.adoptState(try? state.get())
                    self.afterStart()
                    completion(.success(()))
                }
            }
        }
        if let entry { return forkAt(entry) }
        request(["type": "get_entries"]) { result in
            guard let entry = PiAgentRuntime.lastEntryID((try? result.get()) ?? nil) else {
                self.afterStart()
                return completion(.success(()))
            }
            forkAt(entry)
        }
    }

    /// Rolls the conversation back to before `entry`, a user message: Pi forks the session
    /// there and goes on in the fork, so the original stays as it was.
    func rollback(beforeEntry entry: String) async throws {
        let source: String? = queue.sync { sessionFile }
        guard let source else { throw AgentRuntimeError("\(name) has no session to roll back.") }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.busy, self.process != nil else {
                    return continuation.resume(throwing: AgentRuntimeError("Stop the response before rolling back."))
                }
                self.fork(at: entry, source: source) { continuation.resume(with: $0) }
            }
        }
    }

    static func lastEntryID(_ data: Any?) -> String? {
        let entries = (data as? [String: Any])?["entries"] as? [[String: Any]] ?? (data as? [[String: Any]]) ?? []
        return entries.last.flatMap { $0["id"] as? String }
    }

    private func startProcess() throws {
        let config = launch.provider ?? .builtIn(provider)
        var environment = AgentProviderLaunch.environment(config, base: AgentProcess.environment())
        environment.merge(launch.environment) { _, tab in tab }
        if let path = launch.path { environment["PATH"] = [path, environment["PATH"]].compactMap { $0 }.joined(separator: ":") }
        let extensionURL = try PiExtensionSource.install(in: extensionDirectory)
        environment[PiExtensionSource.accessModeVariable] = PiExtensionSource.accessMode(accessMode)
        environment[PiExtensionSource.pathVariable] = extensionURL.path
        let arguments = PiRpc.sessionArguments(provider: config.arguments, session: resumeSession, extensionPath: extensionURL.path)
        var spawn = try launchOverride ?? AgentProcess.Launch(executable: AgentProviderLaunch.executable(config, environment: environment),
                                                              arguments: arguments, environment: environment)
        if launchOverride != nil {
            spawn.environment[PiExtensionSource.accessModeVariable] = PiExtensionSource.accessMode(accessMode)
            spawn.arguments += arguments
        }
        processGeneration += 1
        let generation = processGeneration
        launchedAccess = accessMode
        process = try AgentProcess(launch: spawn, directory: directory, ledger: launch.ledger, onLine: { [weak self] line in
            self?.queue.async { [weak self] in
                guard let self, self.processGeneration == generation else { return }
                self.receive(line)
            }
        }, onExit: { [weak self] code, stderr in
            self?.queue.async { [weak self] in
                guard let self, self.processGeneration == generation, !self.closed else { return }
                self.process = nil
                self.resolvePending(AgentRuntimeError("Pi exited."))
                let detail = String(stderr.trimmingCharacters(in: .whitespacesAndNewlines).suffix(4000))
                self.failed = true
                self.busy = false
                self.onEvent(.runtimeFailed(AgentRuntime.exitFailure(provider: self.name, code: code, stderr: detail)))
                self.onEvent(.status(.failed))
            }
        })
    }

    private func stopProcess() {
        processGeneration += 1
        resolvePending(AgentRuntimeError("Pi stopped."))
        process?.stop(keepingInput: true)
        process = nil
    }

    // MARK: Requests

    private func request(_ record: [String: Any], timeout: TimeInterval? = nil,
                         completion: @escaping (Result<Any?, Error>) -> Void) {
        guard let process else { return completion(.failure(AgentRuntimeError("\(name) isn't running."))) }
        let id = PiRpc.requestID(serial)
        serial += 1
        var record = record
        record["id"] = id
        pending[id] = completion
        do { try process.write(record) } catch {
            pending[id] = nil
            return completion(.failure(error))
        }
        let limit = timeout ?? requestTimeout
        guard limit > 0 else { return }
        let command = record["type"] as? String ?? "request"
        queue.asyncAfter(deadline: .now() + limit) { [weak self] in
            guard let self, let waiting = self.pending.removeValue(forKey: id) else { return }
            waiting(.failure(AgentRuntimeError("Pi didn't answer \(command) within \(Int(limit)) seconds.")))
        }
    }

    private func write(_ record: [String: Any]) {
        try? process?.write(record)
    }

    private func resolvePending(_ error: Error) {
        let waiting = pending
        pending.removeAll()
        for (_, completion) in waiting { completion(.failure(error)) }
    }

    private func perform(_ action: @escaping () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do { try action(); continuation.resume() } catch { continuation.resume(throwing: error) }
            }
        }
    }

    // MARK: Events

    private func receive(_ line: Data) {
        guard let record = PiRpc.record(line), let type = record["type"] as? String else { return }
        if type == "response", let id = record["id"] as? String, let completion = pending.removeValue(forKey: id) {
            if record["success"] as? Bool == true {
                completion(.success(record["data"]))
            } else {
                completion(.failure(AgentRuntimeError(PiRpc.errorText(record))))
            }
            return
        }
        switch type {
        case "agent_start":
            if !busy {
                // Pi began a turn nobody sent, such as an extension answering a finished agent.
                // Emit `.providerTurn` while the session is still idle so `AgentSessions` records it.
                onEvent(.providerTurn(reason: "Pi started a response on its own."))
                beginTurn()
            }
        case "message_start":
            let message = record["message"] as? [String: Any]
            switch message?["role"] as? String {
            case "assistant":
                messageOrdinal += 1
                streams.removeAll()
            case "user" where unreadSteers > 0:
                unreadSteers -= 1
            default: break
            }
        case "message_update":
            guard busy else { return }
            onEvent(.activity(nil))
            stream(record["assistantMessageEvent"] as? [String: Any] ?? [:])
        case "message_end":
            guard let message = record["message"] as? [String: Any], message["role"] as? String == "assistant" else { return }
            if streams.isEmpty, let content = message["content"] as? [[String: Any]] {
                for (index, block) in content.enumerated() {
                    let kind = block["type"] as? String
                    let id = "pi:\(turnSerial):\(messageOrdinal):\(index)"
                    if kind == "thinking", let text = (block["thinking"] as? String) ?? (block["text"] as? String), !text.isEmpty {
                        let item = AgentChatItem(id: id, kind: .tool, text: "Thinking", detail: text, isComplete: true,
                                                 workContext: .init(itemType: "reasoning", sourceStatus: "completed"))
                        streams[index] = item
                        onEvent(.item(item))
                    } else if kind == "text", let text = block["text"] as? String, !text.isEmpty {
                        let item = AgentChatItem(id: id, kind: .assistant, text: text, isComplete: true)
                        streams[index] = item
                        onEvent(.item(item))
                    }
                }
            }
            completeStreams()
            if let provider = message["provider"] as? String, let model = message["model"] as? String {
                turnUsage.model = "\(provider)/\(model)"
            }
            noteUsage(message["usage"] as? [String: Any])
            if message["stopReason"] as? String == "error" {
                turnError = (message["errorMessage"] as? String).map(Self.safeError) ?? "Pi reported a model error."
            } else {
                turnError = nil
            }
        case "tool_execution_start", "tool_execution_update", "tool_execution_end":
            tool(record, phase: type)
        case "auto_retry_start":
            let attempt = record["attempt"] as? Int ?? 1
            let delay = (record["delayMs"] as? Double ?? 0) / 1000
            onEvent(.activity(AgentChatActivity(kind: .retrying, attempt: attempt, resumesAt: Date().addingTimeInterval(delay),
                                                message: (record["errorMessage"] as? String).map(Self.safeError),
                                                maxAttempts: record["maxAttempts"] as? Int)))
        case "auto_retry_end":
            onEvent(.activity(nil))
        case "compaction_start":
            onEvent(.item(AgentChatItem(id: "pi-compaction:\(turnSerial)", kind: .notice, text: "Compacting the conversation",
                                        isComplete: false, workContext: .init(itemType: "compaction"))))
        case "compaction_end":
            onEvent(.item(AgentChatItem(id: "pi-compaction:\(turnSerial)", kind: .notice, text: "Compacted the conversation",
                                        workContext: .init(itemType: "compaction"))))
        case "extension_ui_request":
            uiRequest(record)
        case "extension_error":
            let message = (record["error"] as? String) ?? "A Pi extension failed."
            onEvent(.item(AgentChatItem(kind: .notice, text: Self.safeError(message))))
        case "agent_end", "agent_settled":
            guard busy, unreadSteers == 0 else { return }
            if type == "agent_end", record["willSettle"] as? Bool == true { return }
            endTurn(failure: interruptRequested ? nil : turnError)
        default:
            break
        }
    }

    /// Only a leading HTTP status of a provider's error: its body can echo credentials.
    static func safeError(_ message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: #"^[45]\d\d\b"#, options: .regularExpression) {
            return "The model provider returned HTTP \(trimmed[range])."
        }
        return trimmed.count > 300 ? String(trimmed.prefix(300)) + "…" : trimmed
    }

    private func stream(_ delta: [String: Any]) {
        guard let kind = delta["type"] as? String else { return }
        let index = delta["contentIndex"] as? Int ?? 0
        let reasoning = kind.hasPrefix("thinking")
        let id = "pi:\(turnSerial):\(messageOrdinal):\(index)"
        switch kind {
        case "text_start", "thinking_start":
            // A provider that reconnects starts the block again; its earlier text is dropped.
            if var item = streams[index], !item.isComplete {
                if reasoning { item.detail = "" } else { item.text = "" }
                streams[index] = item
                onEvent(.item(item))
            }
        case "text_delta", "thinking_delta":
            let text = delta["delta"] as? String ?? ""
            if var item = streams[index] {
                if reasoning {
                    item.detail = (item.detail ?? "") + text
                    streams[index] = item
                    onEvent(.item(item))
                } else {
                    item.text += text
                    streams[index] = item
                    onEvent(.textDelta(id: id, text: text))
                }
            } else {
                let item = reasoning
                    ? AgentChatItem(id: id, kind: .tool, text: "Thinking", detail: text, isComplete: false,
                                    workContext: .init(itemType: "reasoning", sourceStatus: "running"))
                    : AgentChatItem(id: id, kind: .assistant, text: text, isComplete: false)
                streams[index] = item
                onEvent(.item(item))
            }
        case "text_end", "thinking_end":
            var item = streams[index] ?? (reasoning
                ? AgentChatItem(id: id, kind: .tool, text: "Thinking", detail: "", workContext: .init(itemType: "reasoning"))
                : AgentChatItem(id: id, kind: .assistant, text: ""))
            if reasoning, let full = delta["content"] as? String ?? delta["thinking"] as? String { item.detail = full }
            if !reasoning, let full = delta["content"] as? String { item.text = full }
            item.isComplete = true
            if reasoning { item.workContext?.sourceStatus = "completed" }
            streams[index] = item
            onEvent(.item(item))
        case "toolcall_start", "toolcall_delta", "toolcall_end":
            let content = (delta["partial"] as? [String: Any])?["content"] as? [[String: Any]]
            let block = (delta["toolCall"] as? [String: Any])
                ?? (content.flatMap { $0.indices.contains(index) ? $0[index] : nil })
            guard let block, let callID = block["id"] as? String, !callID.isEmpty else { return }
            let toolName = block["name"] as? String ?? "tool"
            let arguments = block["arguments"]
            if let arguments { toolArguments[callID] = arguments }
            let id = "pi-tool:\(callID)"
            var item = tools[id] ?? AgentChatItem(id: id, kind: .tool, text: Self.toolTitle(toolName, arguments), isComplete: false,
                                                  tool: AgentToolActivity(name: toolName, category: Self.category(toolName),
                                                                          input: Self.inputText(arguments), status: .running,
                                                                          startedAt: Date()))
            item.text = Self.toolTitle(toolName, arguments)
            if let input = Self.inputText(arguments) { item.tool?.input = input }
            if let path = (arguments as? [String: Any])?["path"] as? String { item.tool?.filePaths = [path] }
            tools[id] = item
            onEvent(.item(item))
        default:
            break
        }
    }

    private func completeStreams() {
        for (index, var item) in streams where !item.isComplete {
            item.isComplete = true
            if item.workContext?.itemType == "reasoning" { item.workContext?.sourceStatus = "completed" }
            streams[index] = item
            onEvent(.item(item))
        }
    }

    private func noteUsage(_ usage: [String: Any]?) {
        guard let usage else { return }
        let input = (usage["input"] as? Int ?? 0) + (usage["cacheRead"] as? Int ?? 0) + (usage["cacheWrite"] as? Int ?? 0)
        let output = usage["output"] as? Int ?? 0
        turnUsage.inputTokens = (turnUsage.inputTokens ?? 0) + input
        turnUsage.outputTokens = (turnUsage.outputTokens ?? 0) + output
        if let cost = (usage["cost"] as? [String: Any])?["total"] as? Double { turnUsage.costUSD = (turnUsage.costUSD ?? 0) + cost }
        let total = usage["totalTokens"] as? Int ?? (input + output)
        onEvent(.contextUsage(AgentContextUsage(usedTokens: total, contextWindow: contextWindow)))
    }

    private func tool(_ record: [String: Any], phase: String) {
        guard let callID = record["toolCallId"] as? String else { return }
        let toolName = record["toolName"] as? String ?? "tool"
        if let arguments = record["args"] { toolArguments[callID] = arguments }
        let arguments = record["args"] ?? toolArguments[callID]
        let finished = phase == "tool_execution_end"
        let result = (finished ? record["result"] : record["partialResult"]) as? [String: Any]
        let output = Self.contentText(result?["content"])
        let failedCall = finished && record["isError"] as? Bool == true
        let id = "pi-tool:\(callID)"
        var item = tools[id] ?? AgentChatItem(id: id, kind: .tool, text: Self.toolTitle(toolName, arguments), isComplete: false,
                                              tool: AgentToolActivity(name: toolName, category: Self.category(toolName),
                                                                      input: Self.inputText(arguments), status: .running,
                                                                      startedAt: Date()))
        if arguments != nil {
            item.text = Self.toolTitle(toolName, arguments)
            if let input = Self.inputText(arguments) { item.tool?.input = input }
        }
        if let output, !output.isEmpty { item.tool?.output = String(output.suffix(64 * 1024)) }
        if let path = (arguments as? [String: Any])?["path"] as? String { item.tool?.filePaths = [path] }
        if finished {
            item.isComplete = true
            item.tool?.status = failedCall ? (interruptRequested ? .interrupted : .failed) : .completed
            item.tool?.completedAt = Date()
            tools[id] = nil
            toolArguments[callID] = nil
        } else {
            tools[id] = item
        }
        if toolName == "subagent", let task = (arguments as? [String: Any])?["task"] as? String {
            var agent = subagents[callID] ?? AgentSubagent(id: "pi:\(callID)", toolUseID: id, description: String(task.prefix(200)),
                                                           agentType: (arguments as? [String: Any])?["agent"] as? String,
                                                           startedAt: Date(), provider: .pi)
            if finished { agent.status = failedCall ? .failed : .completed; agent.finishedAt = Date() }
            subagents[callID] = agent
            onEvent(.subagents(Array(subagents.values)))
        }
        onEvent(.item(item))
    }

    static func contentText(_ content: Any?) -> String? {
        if let text = content as? String { return text }
        guard let blocks = content as? [[String: Any]] else { return nil }
        let texts = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }

    static func category(_ tool: String) -> AgentToolActivity.Category {
        switch tool {
        case "bash": .command
        case "read", "ls": .read
        case "grep", "find", "tool_search": .search
        case "edit", "write": .edit
        case "subagent": .subagent
        case "web_search", "web_fetch", "fetch": .web
        default: .other
        }
    }

    static func toolTitle(_ tool: String, _ arguments: Any?) -> String {
        let arguments = arguments as? [String: Any] ?? [:]
        switch tool {
        case "bash": return (arguments["command"] as? String).map { "Ran \($0.prefix(120))" } ?? "Ran a command"
        case "read": return (arguments["path"] as? String).map { "Read \($0)" } ?? "Read a file"
        case "edit": return (arguments["path"] as? String).map { "Edited \($0)" } ?? "Edited a file"
        case "write": return (arguments["path"] as? String).map { "Wrote \($0)" } ?? "Wrote a file"
        case "grep", "find": return (arguments["pattern"] as? String).map { "Searched for \($0.prefix(80))" } ?? "Searched"
        case "ls": return (arguments["path"] as? String).map { "Listed \($0)" } ?? "Listed files"
        default: return tool
        }
    }

    static func inputText(_ arguments: Any?) -> String? {
        guard let arguments, JSONSerialization.isValidJSONObject(arguments),
              let data = try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys, .prettyPrinted]) else {
            return arguments as? String
        }
        return String(String(decoding: data, as: UTF8.self).prefix(16 * 1024))
    }

    // MARK: Questions and approvals

    private func uiRequest(_ record: [String: Any]) {
        guard let method = record["method"] as? String else { return }
        switch method {
        case "notify":
            guard busy, let message = record["message"] as? String, !message.isEmpty else { return }
            onEvent(.item(AgentChatItem(kind: .notice, text: message)))
            return
        case "setWidget":
            guard record["widgetKey"] as? String == "subagent-async" else { return }
            for agent in PiRpc.asyncSubagents(record["widgetLines"]) { subagents[agent.id] = agent }
            onEvent(.subagents(Array(subagents.values)))
            return
        case "select", "confirm", "input", "editor":
            break
        default:
            return
        }
        guard let nativeID = record["id"] as? String else { return }
        let title = record["title"] as? String ?? "Pi asks"
        let message = record["message"] as? String
        let key = "\(title)\n\(message ?? "")"
        let itemID = "pi-request:\(nativeID)"
        if method == "confirm" {
            let tool = Self.confirmedTool(title)
            // Settings of agents, git and the shell are the user's to change, every time.
            let protected = Self.confirmTouchesProtectedPath(title: title, message: message, directory: directory)
            if !protected, accessMode == .fullAccess || sessionApprovals.contains(key) {
                write(["type": "extension_ui_response", "id": nativeID, "confirmed": true])
                return
            }
            requests[itemID] = (nativeID, method, key, protected)
            var requested = [AgentApprovalRequest.Field(label: "Tool", value: tool)]
            if let message, !message.isEmpty { requested.append(.init(label: "Input", value: String(message.prefix(4000)))) }
            var decisions = [
                AgentApprovalDecision(id: "allow", kind: .allowOnce, title: "Allow once", consequence: "Pi runs this tool this time."),
                AgentApprovalDecision(id: "session", kind: .allowForSession, title: "Allow in this conversation",
                                      consequence: "Pi runs the same request without asking until the conversation ends."),
                AgentApprovalDecision(id: "decline", kind: .decline, title: "Decline", consequence: "Pi skips this tool and carries on."),
            ]
            if protected { decisions.removeAll { $0.kind == .allowForSession } }
            let approval = AgentApprovalRequest(kind: tool == "bash" ? "command" : "tool", summary: title, requested: requested,
                                                decisions: decisions, origin: .init(providerRequestID: nativeID))
            onEvent(.item(AgentChatItem(id: itemID, kind: .approval, text: title, detail: message, isComplete: false,
                                        workContext: .init(requestKind: tool == "bash" ? "command" : "tool"), approval: approval)))
            onEvent(.status(.waiting))
            return
        }
        requests[itemID] = (nativeID, method, key, false)
        let options = (record["options"] as? [Any] ?? []).compactMap { option -> AgentQuestionnaire.Option? in
            if let text = option as? String { return .init(label: text) }
            if let row = option as? [String: Any], let label = (row["label"] as? String) ?? (row["value"] as? String) {
                return .init(label: label, description: row["description"] as? String)
            }
            return nil
        }
        let question = AgentQuestionnaire.Question(id: "answer", title: message.map { "\(title)\n\n\($0)" } ?? title,
                                                   options: method == "select" ? options : [], allowsCustomAnswer: method == "select" ? false : nil)
        let form = AgentQuestionnaire(questions: [question])
        let approval = AgentApprovalRequest(kind: "elicitation", summary: title, decisions: [
            AgentApprovalDecision(id: "submit", kind: .submit, title: "Send"),
            AgentApprovalDecision(id: "cancel", kind: .decline, title: "Skip", consequence: "Pi goes on without an answer."),
        ], origin: .init(providerRequestID: nativeID))
        onEvent(.item(AgentChatItem(id: itemID, kind: .approval, text: title, isComplete: false,
                                    workContext: .init(requestKind: "user_input"), questionnaire: form, approval: approval)))
        onEvent(.status(.waiting))
    }

    /// The tool a confirm titled `Allow <tool>?` asks about.
    static func confirmedTool(_ title: String) -> String {
        guard title.hasPrefix("Allow ") else { return title }
        let rest = title.dropFirst("Allow ".count)
        let name = rest.prefix { $0 != "?" && $0 != " " }
        return name.isEmpty ? title : String(name)
    }

    /// Whether a confirm from Tab's extension asks to edit a protected path, or run a command
    /// that names one: as the extension marks it, or as its input reads here. An edit or
    /// command whose input can't be read whole counts as one.
    static func confirmTouchesProtectedPath(title: String, message: String?, directory: String) -> Bool {
        if title.contains(PiExtensionSource.protectedMarker) { return true }
        let tool = confirmedTool(title)
        let input = message.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        switch tool {
        case "edit", "write":
            // A long write's input is cut short, but its path comes first.
            guard let path = input?["path"] as? String ?? message.flatMap({ leadingString("path", in: $0) }) else { return true }
            let place = path.hasPrefix("@") ? String(path.dropFirst()) : path
            let absolute = place.hasPrefix("~/") ? NSString(string: place).expandingTildeInPath : place
            return AgentPermissionRequests.editsProtectedPath(absolute, in: directory, protecting: .standard)
        case "bash":
            guard let command = input?["command"] as? String else { return true }
            return AgentProtectedPaths.standard.named(inCommand: command)
        default:
            return message.map { AgentProtectedPaths.standard.named(inCommand: $0) } ?? false
        }
    }

    /// The string value of `key` in JSON `text` that may be cut short after it, when it is
    /// the first key.
    static func leadingString(_ key: String, in text: String) -> String? {
        let pattern = #"^\s*\{\s*"\#(key)"\s*:\s*("(?:[^"\\]|\\.)*")"#
        guard let match = text.range(of: pattern, options: .regularExpression),
              let quoted = text[match].range(of: #""(?:[^"\\]|\\.)*"$"#, options: .regularExpression) else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text[match][quoted].utf8), options: .fragmentsAllowed) as? String
    }

    func approve(request: String, allow: Bool) async throws {
        try await decide(request: request, decision: allow ? "allow" : "decline", answers: nil)
    }

    func approve(request: String, allow: Bool, always: Bool, reason: String?) async throws {
        try await decide(request: request, decision: allow ? (always ? "session" : "allow") : "decline", answers: nil)
    }

    func answer(request: String, answers: [String: [String]], cancelled: Bool) async throws {
        try await decide(request: request, decision: cancelled ? "cancel" : "submit", answers: answers)
    }

    func decide(request id: String, decision: String, answers: [String: [String]]?) async throws {
        try await perform {
            guard let pending = self.requests[id] else {
                throw AgentRuntimeError("This request is no longer pending.")
            }
            if pending.method == "confirm", pending.protected, decision == "session" {
                throw AgentRuntimeError("This request can only be allowed once.")
            }
            self.requests[id] = nil
            var response: [String: Any] = ["type": "extension_ui_response", "id": pending.nativeID]
            let outcome: AgentApprovalRequest.Outcome
            switch (pending.method, decision) {
            case ("confirm", "allow"), ("confirm", "session"):
                if decision == "session" { self.sessionApprovals.insert(pending.key) }
                response["confirmed"] = true
                outcome = .init(decision: decision, kind: decision == "session" ? .allowForSession : .allowOnce,
                                title: decision == "session" ? "Allowed in this conversation" : "Allowed", source: .user)
            case ("confirm", _):
                response["confirmed"] = false
                outcome = .init(decision: "decline", kind: .decline, title: "Declined", source: .user)
            case (_, "submit"):
                let value = answers?["answer"]?.first ?? answers?.values.first?.first ?? ""
                response["value"] = value
                outcome = .init(decision: "submit", kind: .submit, title: value.isEmpty ? "Answered" : value, source: .user)
            default:
                response["cancelled"] = true
                outcome = .init(decision: "cancel", kind: .decline, title: "Skipped", source: .user)
            }
            self.write(response)
            self.settle(id, outcome: outcome)
        }
    }

    private func settle(_ id: String, outcome: AgentApprovalRequest.Outcome) {
        var item = AgentChatItem(id: id, kind: .approval, text: outcome.title)
        item.approval = AgentApprovalRequest(kind: "tool", decisions: [], outcome: outcome)
        onEvent(.itemUpdate(item))
        if requests.isEmpty, busy { onEvent(.status(.working)) }
    }

    private func cancelRequests(reason: String) {
        for (id, pending) in requests {
            write(["type": "extension_ui_response", "id": pending.nativeID, "cancelled": true])
            settle(id, outcome: .init(title: reason, source: .expired))
        }
        requests.removeAll()
    }

    // MARK: Ending

    private func endTurn(failure: String? = nil) {
        guard busy else { return }
        completeStreams()
        cancelRequests(reason: "The response ended")
        busy = false
        unreadSteers = 0
        if let failure, !interruptRequested {
            onEvent(.turnFailed(AgentTurnFailure(kind: .unknown, message: failure)))
        }
        if turnUsage.inputTokens != nil || turnUsage.outputTokens != nil {
            turnUsage.stopReason = interruptRequested ? "interrupted" : (failure == nil ? "end_turn" : "error")
            onEvent(.turnUsage(turnUsage))
        }
        interruptRequested = false
        let entries = process != nil
        onEvent(.status(.idle))
        guard entries else { return }
        request(["type": "get_entries"], timeout: 5) { [weak self] result in
            if let entry = PiAgentRuntime.lastEntryID((try? result.get()) ?? nil) { self?.onEvent(.providerMessage(entry)) }
        }
    }

    func setAccess(_ mode: AgentAccessMode) async throws {
        try await perform {
            // Less access ends what was allowed for the rest of the conversation.
            if self.accessMode.exceeds(mode) { self.sessionApprovals.removeAll() }
            self.accessMode = mode
            // Full access answers waiting confirms at once, short of protected paths'; a stricter
            // mode restarts Pi before the next message.
            guard mode == .fullAccess else { return }
            for (id, pending) in self.requests where pending.method == "confirm" && !pending.protected {
                self.requests[id] = nil
                self.write(["type": "extension_ui_response", "id": pending.nativeID, "confirmed": true])
                self.settle(id, outcome: .init(decision: "allow", kind: .allowOnce, title: "Allowed", source: .automatic))
            }
        }
    }

    func interrupt() async throws {
        try await perform {
            guard self.busy else { return }
            self.interruptRequested = true
            self.cancelRequests(reason: "The response was stopped")
            self.request(["type": "abort"], timeout: 5) { result in
                // Pi that can't abort ends the turn here; one that can ends it with agent_end.
                if case .failure = result { self.endTurn() }
            }
        }
    }

    func stop() {
        queue.async { self.close() }
    }

    func stopAndWait(timeout: TimeInterval) {
        let running: AgentProcess? = queue.sync {
            let running = process
            close()
            return running
        }
        running?.stopAndWait(timeout: timeout)
    }

    private func close() {
        guard !closed else { return }
        closed = true
        cancelRequests(reason: "The agent stopped")
        stopProcess()
        busy = false
        onEvent(.status(.closed))
    }

    var canResumeSession: Bool { true }

    var runsOtherProcesses: Bool {
        let leader: Int32? = queue.sync { process.flatMap { $0.isRunning ? $0.processIdentifier : nil } }
        return leader.map(AgentProcessGroup.hasOtherMembers(leader:)) ?? false
    }

    private func fail(_ message: String) {
        guard !failed else { return }
        failed = true
        busy = false
        stopProcess()
        onEvent(.runtimeFailed(AgentTurnFailure(kind: .unknown, message: message)))
        onEvent(.status(.failed))
    }
}
