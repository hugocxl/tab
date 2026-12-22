import Foundation
import TabProtocol
import os

/// A conversation with OpenCode over its own HTTP server and event stream: one shared
/// `opencode serve` per CLI and config folder (`OpenCodeServerManager`), or a configured
/// external one. Each conversation is an OpenCode session on it, so it steers mid-turn,
/// forks at any turn, runs subagents in child sessions and answers their approvals.
///
/// A CLI without `opencode serve` runs over the Agent Client Protocol instead, as before:
/// the runtime then hands every call to an `AcpAgentRuntime` of its own.
///
/// Event and request shapes follow the provider source's `adapter.ts` (1.x) and
/// `v2/adapter.ts` (2.x). All state is confined to `queue`; network calls run off it.
internal final class OpenCodeRuntime: AgentSessionRuntime, @unchecked Sendable {
    typealias LeaseProvider = @Sendable (AgentLaunch) async throws -> OpenCodeServerLease
    typealias Fallback = @Sendable (AgentChatProvider, String, String?,
                                    @escaping @Sendable (AgentRuntimeEvent) -> Void) -> any AgentSessionRuntime

    private let queue = DispatchQueue(label: "tab.opencode-runtime")
    private let provider: AgentChatProvider
    private let directory: String
    private var resumeSession: String?
    private let onEvent: @Sendable (AgentRuntimeEvent) -> Void
    private let leaseProvider: LeaseProvider
    private let fallback: Fallback

    /// How long the event stream may stay silent; tests shorten it.
    var streamSilence: TimeInterval = OpenCodeEventStream.silenceTimeout
    /// How long a stopped turn waits for OpenCode to say it ended before it ends here.
    var interruptGrace: TimeInterval = 5
    /// How long the event stream may take to subscribe before the first prompt.
    var connectTimeout: TimeInterval = 10

    private enum Backend {
        case native(OpenCodeHTTPClient)
        case acp(any AgentSessionRuntime)
    }

    private var launch = AgentLaunch()
    private var lease: OpenCodeServerLease?
    private var acp: (any AgentSessionRuntime)?
    private var connecting: Task<Backend, Error>?
    private var stream: OpenCodeEventStream?
    private var streamConnected = false
    private var connectWaiters: [CheckedContinuation<Void, Never>] = []
    private var closed = false
    private var generation: OpenCodeGeneration = .v1

    private var sessionID: String?
    private var sentInstructions = false
    private var accessMode: AgentAccessMode = .standard
    private var planMode = false
    private var alwaysAllowed: Set<String> = []
    private var approvalGrants: [AgentApprovalGrant] = []
    /// Approvals given "for this conversation", which Tab keeps itself: on 1.x OpenCode's own
    /// `always` would allow them for the whole project, from every client.
    private var sessionGrants: Set<String> = []
    private var model: String?
    private var variant: String?

    // The turn under way.
    private var busy = false
    private var turnID = UUID().uuidString
    private var interruptRequested = false
    private var turnFailure: AgentTurnFailure?
    private var usage = (input: 0, output: 0, cost: 0.0)
    private var countedMessages: Set<String> = []
    private var lastAssistantMessage: String?
    private var resolvedModel: String?

    // What the transcript shows, by OpenCode's IDs.
    private struct Part {
        enum Kind { case text, reasoning, tool }
        var kind: Kind
        var item: AgentChatItem
    }
    private var parts: [String: Part] = [:]
    /// Remembers a text/reasoning part's kind even when its first `message.part.updated`
    /// arrives empty, so subsequent `message.part.delta` chunks stream immediately.
    private var partKinds: [String: Part.Kind] = [:]
    private var userMessages: Set<String> = []
    private var contextWindows: [String: Int] = [:]
    private var readingWindow: Set<String> = []

    private struct Pending {
        var row: AgentChatItem
        var requestID: String
        var sessionID: String
        var grantKey: String?
        var questions: [String] = []
        var isQuestion: Bool
    }
    private var pending: [String: Pending] = [:]

    private struct Child {
        var sessionID: String
        var toolItemID: String?
        var description: String
        var agentType: String?
        var status: AgentSubagent.Status = .running
        var startedAt = Date()
        var finishedAt: Date?
        var steps: [AgentChatItem] = []
        var toolUses = 0
    }
    private var children: [String: Child] = [:]
    /// Background shells 2.x runs past their tool call, by shell ID, with their tool row.
    private var shells: [String: String] = [:]

    private var name: String { (launch.provider ?? .builtIn(provider)).title }

    init(provider: AgentChatProvider = .openCode, directory: String, resumeSession: String?,
         leaseProvider: LeaseProvider? = nil, fallback: Fallback? = nil,
         onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.provider = provider
        self.directory = directory
        self.resumeSession = resumeSession
        self.onEvent = onEvent
        self.leaseProvider = leaseProvider ?? Self.sharedLease(provider: provider)
        self.fallback = fallback ?? { provider, directory, resume, onEvent in
            AcpAgentRuntime(provider: provider, directory: directory, resumeSession: resume, onEvent: onEvent)
        }
    }

    /// The shared server of the conversation's CLI and config folder, or its external one.
    static func sharedLease(provider: AgentChatProvider, manager: OpenCodeServerManager = .shared) -> LeaseProvider {
        { launch in
            let config = launch.provider ?? .builtIn(provider)
            var environment = AgentProviderLaunch.environment(config, base: AgentProcess.environment())
            for (key, value) in launch.environment where key != "TAB_AGENT_ID" { environment[key] = value }
            if let path = launch.path { environment["PATH"] = [path, environment["PATH"]].compactMap { $0 }.joined(separator: ":") }
            // An external server needs no CLI here.
            let executable = OpenCodeServerManager.externalEndpoint(environment) != nil ? ""
                : try AgentProviderLaunch.executable(config, environment: environment).path
            return try await manager.lease(executable: executable, configDirectory: environment["OPENCODE_CONFIG_DIR"],
                                           arguments: config.arguments, environment: environment, ledger: launch.ledger)
        }
    }

    func prepare(_ launch: AgentLaunch) {
        let acp: (any AgentSessionRuntime)? = queue.sync {
            self.launch = launch
            return self.acp
        }
        acp?.prepare(launch)
    }

    // MARK: Backend

    /// Connects once: borrows the server and subscribes to its events, or starts the ACP
    /// fallback when this CLI has no server.
    private func backend() async throws -> Backend {
        let task: Task<Backend, Error> = queue.sync {
            if let connecting { return connecting }
            let task = Task { try await self.connect() }
            connecting = task
            return task
        }
        do {
            return try await task.value
        } catch {
            queue.sync { connecting = nil }
            throw error
        }
    }

    private func connect() async throws -> Backend {
        let launch = queue.sync { self.launch }
        let lease: OpenCodeServerLease
        do {
            lease = try await leaseProvider(launch)
        } catch let error as OpenCodeServeError where error.kind == .unavailable {
            return startFallback(launch)
        }
        let silence = streamSilence
        let stream = OpenCodeEventStream(client: lease.client, directory: directory, silence: silence, onEvent: { [weak self] event in
            self?.queue.async { self?.receive(event) }
        }, onState: { [weak self] state in
            self?.queue.async { self?.streamState(state) }
        })
        let stopped: Bool = queue.sync {
            guard !closed else { return true }
            self.lease = lease
            self.generation = lease.info.generation
            self.stream = stream
            return false
        }
        if stopped {
            lease.release()
            throw AgentRuntimeError("\(name) stopped.")
        }
        stream.start()
        // The stream is volatile: a prompt sent before it subscribes could finish unheard.
        let timeout = connectTimeout
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [self] in
                await withCheckedContinuation { continuation in
                    queue.async {
                        if self.streamConnected || self.closed { continuation.resume() } else { self.connectWaiters.append(continuation) }
                    }
                }
            }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) }
            await group.next()
            group.cancelAll()
        }
        let connected = queue.sync {
            if !streamConnected {
                let waiting = connectWaiters
                connectWaiters = []
                for waiter in waiting { waiter.resume() }
            }
            return streamConnected
        }
        guard connected else { throw AgentRuntimeError("\(name)'s server didn't open its event stream.") }
        return .native(lease.client)
    }

    private func startFallback(_ launch: AgentLaunch) -> Backend {
        let (resume, access, plan, tools, grants) = queue.sync { (resumeSession, accessMode, planMode, alwaysAllowed, approvalGrants) }
        let runtime = fallback(provider, directory, resume, onEvent)
        runtime.prepare(launch)
        queue.sync { acp = runtime }
        Task {
            try? await runtime.setAccess(access)
            if plan { try? await runtime.setPlan(true) }
            if !tools.isEmpty { try? await runtime.setAlwaysAllowed(tools) }
            if !grants.isEmpty { try? await runtime.setApprovalGrants(grants) }
        }
        return .acp(runtime)
    }

    private func streamState(_ state: OpenCodeEventStream.State) {
        switch state {
        case .connected:
            streamConnected = true
            let waiting = connectWaiters
            connectWaiters = []
            for waiter in waiting { waiter.resume() }
        case .reconnecting:
            // Events sent while the stream was down are lost; a turn that ended meanwhile
            // would never end here, so its end is read from the session's status.
            if busy, let session = sessionID { checkIdle(session) }
        case .failed(let message):
            guard !closed else { return }
            onEvent(.runtimeFailed(AgentFailureClassifier.classify(message, provider: name, kind: .authenticationRequired)))
            onEvent(.status(.failed))
        }
    }

    private var currentClient: OpenCodeHTTPClient? { lease?.client }

    // MARK: Paths

    private static func escape(_ id: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove("/")
        return id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
    }

    private func path(_ generation: OpenCodeGeneration, session: String? = nil, _ rest: String = "") -> String {
        let root = generation == .v2 ? "/api/session" : "/session"
        guard let session else { return root + rest }
        return root + "/" + Self.escape(session) + rest
    }

    // MARK: Sessions

    /// The session the next prompt goes to: the one open, else a fork of the one asked for,
    /// the one to resume, or a new one.
    private func session(_ client: OpenCodeHTTPClient) async throws -> String {
        if let id = queue.sync(execute: { sessionID }) { return id }
        let (forkSource, forkPoint, resume) = queue.sync { (launch.forkSource, launch.forkPoint, resumeSession) }
        let generation = client.generation
        let location = client.location(directory)
        var id: String
        var fresh = false
        if let source = forkSource {
            id = try await fork(client, source: source, after: forkPoint)
        } else if let resume {
            let response = try await client.send("GET", path(generation, session: resume), query: location)
            if response.status == 404 {
                id = try await create(client)
                fresh = true
                onEvent(.item(AgentChatItem(kind: .notice, text: "\(name) no longer has this conversation's session, so it continues in a new one.")))
            } else if !response.ok {
                throw OpenCodeHTTPClient.failure(response)
            } else {
                id = resume
            }
        } else {
            id = try await create(client)
            fresh = true
        }
        queue.sync {
            sessionID = id
            resumeSession = id
            launch.forkSource = nil
            launch.forkPoint = nil
            sentInstructions = !fresh
        }
        onEvent(.providerSession(id))
        return id
    }

    private func create(_ client: OpenCodeHTTPClient) async throws -> String {
        let reply = try await client.json("POST", path(client.generation), query: client.location(directory), body: [String: Any]())
        guard let id = Self.sessionID(reply) else { throw AgentRuntimeError("\(name) didn't open a session.") }
        return id
    }

    private static func sessionID(_ reply: Any?) -> String? {
        let object = reply as? [String: Any]
        let session = (object?["data"] as? [String: Any]) ?? (object?["info"] as? [String: Any]) ?? object
        return (session?["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Forks `source` so the new session ends with message `after`, or holds all of it.
    /// OpenCode forks before a message, so the boundary is the message that follows it.
    private func fork(_ client: OpenCodeHTTPClient, source: String, after: String?) async throws -> String {
        let generation = client.generation
        let location = client.location(directory)
        var body: [String: Any] = [:]
        if let after {
            let reply = try await client.json("GET", path(generation, session: source, "/message"), query: location)
            let ids = Self.messageIDs(reply)
            if let index = ids.firstIndex(of: after), index + 1 < ids.count {
                body[generation == .v2 ? "before" : "messageID"] = ids[index + 1]
            }
        }
        let reply = try await client.json("POST", path(generation, session: source, "/fork"), query: location, body: body)
        guard let id = Self.sessionID(reply) else { throw AgentRuntimeError("\(name) didn't fork the session.") }
        return id
    }

    /// The IDs of a session's messages, oldest first: 1.x's `[{info, parts}]`, 2.x's `{data: [...]}`.
    static func messageIDs(_ reply: Any?) -> [String] {
        let rows = ((reply as? [String: Any])?["data"] as? [[String: Any]]) ?? (reply as? [[String: Any]]) ?? []
        return rows.compactMap { row in ((row["info"] as? [String: Any])?["id"] as? String) ?? row["id"] as? String }
    }

    // MARK: Sending

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {
        try await send(text: text, model: model, reasoningEffort: reasoningEffort, attachments: [])
    }

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?,
              attachments: [StagedAgentAttachment]) async throws {
        let client: OpenCodeHTTPClient
        switch try await backend() {
        case .acp(let runtime):
            return try await runtime.send(text: text, model: model, reasoningEffort: reasoningEffort, attachments: attachments)
        case .native(let native): client = native
        }
        let session = try await self.session(client)
        let (instructions, plan) = queue.sync { () -> (String?, Bool) in
            busy = true
            turnID = UUID().uuidString
            interruptRequested = false
            turnFailure = nil
            usage = (0, 0, 0)
            self.model = model
            self.variant = reasoningEffort?.rawValue
            let instructions = sentInstructions ? nil : launch.instructions
            sentInstructions = true
            return (instructions, planMode)
        }
        onEvent(.status(.working))
        do {
            try await prompt(client, session: session, text: text, model: model, variant: reasoningEffort?.rawValue,
                             attachments: attachments, instructions: instructions, plan: plan, steer: false)
        } catch {
            queue.sync { busy = false }
            onEvent(.status(.idle))
            throw error
        }
    }

    /// A message while the response runs: OpenCode reads it at its next step.
    func steer(text: String, attachments: [StagedAgentAttachment]) async throws {
        let client: OpenCodeHTTPClient
        switch try await backend() {
        case .acp(let runtime): return try await runtime.steer(text: text, attachments: attachments)
        case .native(let native): client = native
        }
        let (session, running, model, variant, plan) = queue.sync { (sessionID, busy, self.model, self.variant, planMode) }
        guard let session, running else { throw AgentTurnFinishedError() }
        try await prompt(client, session: session, text: text, model: model, variant: variant,
                         attachments: attachments, instructions: nil, plan: plan, steer: true)
    }

    /// The body of a prompt, in either generation's shape.
    static func promptBody(_ generation: OpenCodeGeneration, text: String, model: String?, variant: String?,
                           attachments: [StagedAgentAttachment], instructions: String?, plan: Bool, steer: Bool) -> [String: Any] {
        let files: [[String: Any]] = attachments.map {
            ["type": "file", "mime": $0.attachment.mimeType, "filename": $0.attachment.name, "url": $0.url.absoluteString]
        }
        switch generation {
        case .v1:
            var body: [String: Any] = ["parts": [["type": "text", "text": text]] + files]
            if let (providerID, modelID) = OpenCodeCatalog.split(model) { body["model"] = ["providerID": providerID, "modelID": modelID] }
            if let variant { body["variant"] = variant }
            if let instructions, !instructions.isEmpty { body["system"] = instructions }
            body["agent"] = plan ? "plan" : "build"
            return body
        case .v2:
            let prefix = instructions.flatMap { $0.isEmpty ? nil : "<system-reminder>\n\($0)\n</system-reminder>\n\n" } ?? ""
            var body: [String: Any] = ["text": prefix + text]
            if !files.isEmpty { body["files"] = files.map { ["mime": $0["mime"]!, "filename": $0["filename"]!, "url": $0["url"]!] } }
            if steer { body["delivery"] = "steer" }
            return body
        }
    }

    private func prompt(_ client: OpenCodeHTTPClient, session: String, text: String, model: String?, variant: String?,
                        attachments: [StagedAgentAttachment], instructions: String?, plan: Bool, steer: Bool) async throws {
        let generation = client.generation
        let location = client.location(directory)
        if generation == .v2, !steer {
            // 2.x keeps the session's model and agent, set before the prompt.
            if let (providerID, modelID) = OpenCodeCatalog.split(model) {
                var selection: [String: Any] = ["providerID": providerID, "modelID": modelID]
                if let variant { selection["variant"] = variant }
                try await client.json("POST", path(generation, session: session, "/model"), query: location, body: selection)
            }
            try await client.json("POST", path(generation, session: session, "/agent"), query: location,
                                  body: ["agent": plan ? "plan" : "build"])
        }
        let body = Self.promptBody(generation, text: text, model: model, variant: variant, attachments: attachments,
                                   instructions: instructions, plan: plan, steer: steer)
        let route = generation == .v2 ? "/prompt" : "/prompt_async"
        try await client.json("POST", path(generation, session: session, route), query: location, body: body)
    }

    // MARK: Stopping

    func interrupt() async throws {
        let acp = queue.sync { self.acp }
        if let acp { return try await acp.interrupt() }
        guard let client = queue.sync(execute: { currentClient }) else { return }
        let session: String? = queue.sync {
            guard busy, let sessionID else { return nil }
            interruptRequested = true
            expirePending(reason: "The response was stopped")
            return sessionID
        }
        guard let session else { return }
        let route = client.generation == .v2 ? "/interrupt" : "/abort"
        try await client.json("POST", path(client.generation, session: session, route), query: client.location(directory))
        // A stop OpenCode never confirms still ends the turn.
        queue.asyncAfter(deadline: .now() + interruptGrace) { [weak self] in
            guard let self, self.busy, self.interruptRequested else { return }
            self.finishTurn(interrupted: true)
        }
    }

    func stop() {
        let acp: (any AgentSessionRuntime)? = queue.sync { self.acp }
        if let acp { return acp.stop() }
        queue.async { self.close() }
    }

    func stopAndWait(timeout: TimeInterval) {
        let acp: (any AgentSessionRuntime)? = queue.sync { self.acp }
        if let acp { return acp.stopAndWait(timeout: timeout) }
        queue.sync { close() }
    }

    private func close() {
        guard !closed else { return }
        closed = true
        expirePending(reason: "The agent stopped")
        if busy, let client = currentClient, let session = sessionID {
            let route = client.generation == .v2 ? "/interrupt" : "/abort"
            let path = path(client.generation, session: session, route)
            let location = client.location(directory)
            Task { _ = try? await client.send("POST", path, query: location, timeout: 5) }
        }
        busy = false
        stream?.stop()
        stream = nil
        lease?.release()
        lease = nil
        let waiting = connectWaiters
        connectWaiters = []
        for waiter in waiting { waiter.resume() }
        onEvent(.status(.closed))
    }

    func leaveSession() -> Bool {
        let acp: (any AgentSessionRuntime)? = queue.sync { self.acp }
        if let acp { return acp.leaveSession() }
        return queue.sync {
            guard !closed, !busy, lease != nil, sessionID != nil else { return false }
            sessionID = nil
            resumeSession = nil
            sentInstructions = false
            children = [:]
            return true
        }
    }

    var canResumeSession: Bool {
        let acp: (any AgentSessionRuntime)? = queue.sync { self.acp }
        return acp?.canResumeSession ?? true
    }

    var runsOtherProcesses: Bool {
        let acp: (any AgentSessionRuntime)? = queue.sync { self.acp }
        return acp?.runsOtherProcesses ?? false
    }

    deinit { lease?.release(); stream?.stop() }

    // MARK: Settings

    func setPlan(_ enabled: Bool) async throws {
        let acp: (any AgentSessionRuntime)? = queue.sync { planMode = enabled; return self.acp }
        if let acp { try await acp.setPlan(enabled) }
        onEvent(.planMode(enabled))
    }

    func setAccess(_ mode: AgentAccessMode) async throws {
        let (acp, client, toApprove): ((any AgentSessionRuntime)?, OpenCodeHTTPClient?, [(String, Pending)]) = queue.sync {
            // Less access ends what was allowed for the rest of the conversation.
            if accessMode.exceeds(mode) {
                sessionGrants.removeAll()
                alwaysAllowed.removeAll()
            }
            accessMode = mode
            let pendingApprovals = mode == .fullAccess
                ? pending.filter { !$0.value.isQuestion }.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
                : []
            return (self.acp, currentClient, pendingApprovals)
        }
        if let acp { try await acp.setAccess(mode) }
        if let client {
            for (key, entry) in toApprove {
                do {
                    try await send(entry, decision: "once", answers: nil, reason: nil, client: client)
                    queue.sync { settle(key, decision: "once", source: .automatic) }
                } catch {}
            }
        }
    }

    func setAlwaysAllowed(_ tools: Set<String>) async throws {
        let acp: (any AgentSessionRuntime)? = queue.sync { alwaysAllowed = tools; return self.acp }
        if let acp { try await acp.setAlwaysAllowed(tools) }
    }

    func setApprovalGrants(_ grants: [AgentApprovalGrant]) async throws {
        let acp: (any AgentSessionRuntime)? = queue.sync {
            approvalGrants = grants
            alwaysAllowed = Set(grants.filter { $0.rule == nil }.map(\.tool))
            return self.acp
        }
        if let acp { try await acp.setApprovalGrants(grants) }
    }

    func stopTask(_ id: String) async throws {
        let acp: (any AgentSessionRuntime)? = queue.sync { self.acp }
        if let acp { return try await acp.stopTask(id) }
        guard let client = queue.sync(execute: { currentClient }), queue.sync(execute: { children[id] != nil }) else {
            throw ServiceError(.unsupported, "This agent can't stop one background task. Stop the response instead.")
        }
        let route = client.generation == .v2 ? "/interrupt" : "/abort"
        try await client.json("POST", path(client.generation, session: id, route), query: client.location(directory))
    }

    // MARK: Approvals and questions

    /// The approval decisions offered. OpenCode's own `always` would allow the request beyond
    /// Tab's reach (1.x for the whole project), so "for this conversation" is Tab's own grant
    /// answered `once`.
    static func decisions(_ generation: OpenCodeGeneration, name: String) -> [AgentApprovalDecision] {
        [.init(id: "once", kind: .allowOnce, title: "Allow once"),
         .init(id: "session", kind: .allowForSession, title: "Allow for this conversation",
               consequence: "\(name) runs matching requests without asking until the conversation ends."),
         .init(id: "reject", kind: .decline, title: "Decline", consequence: "\(name) skips this request and carries on.")]
    }

    /// What a decision sends: "for this conversation" is answered `once` in every generation,
    /// Tab keeping the grant, so that lowering the conversation's access can end it; OpenCode's
    /// own `always` would stay out of Tab's reach.
    static func reply(for decision: String, generation: OpenCodeGeneration) -> String {
        switch decision {
        case "session", "once", "always": "once"
        default: "reject"
        }
    }

    /// Whether an OpenCode permission edits a protected path or runs a command naming one:
    /// see `AgentProtectedPaths`. An edit or command that names nothing counts as one.
    static func touchesProtectedPath(permission: String, patterns: [String], metadata: [String: Any], directory: String) -> Bool {
        let protected = AgentProtectedPaths.standard
        switch permission {
        case "edit", "write", "patch", "multiedit", "apply_patch":
            var paths = patterns
            for key in ["filepath", "filePath", "path", "file"] { if let path = metadata[key] as? String { paths.append(path) } }
            if let files = metadata["files"] as? [String] { paths += files }
            guard !paths.isEmpty else { return true }
            return paths.contains { path in
                // A glob such as `src/**` still names its folders.
                protected.named(inCommand: path)
                    || AgentPermissionRequests.editsProtectedPath(path, in: directory, protecting: protected)
            }
        case "bash", "shell":
            let commands = patterns + [metadata["command"] as? String].compactMap { $0 }
            guard !commands.isEmpty else { return true }
            return commands.contains { protected.named(inCommand: $0) }
        default:
            return false
        }
    }

    /// The answers of a question form, in its questions' order, as OpenCode takes them.
    static func questionAnswers(_ answers: [String: [String]], questions: [String]) -> [[String]] {
        questions.map { answers[$0] ?? [] }
    }

    func approve(request: String, allow: Bool) async throws {
        try await approve(request: request, allow: allow, always: false, reason: nil)
    }

    func approve(request: String, allow: Bool, always: Bool, reason: String?) async throws {
        let acp: (any AgentSessionRuntime)? = queue.sync { self.acp }
        if let acp { return try await acp.approve(request: request, allow: allow, always: always, reason: reason) }
        try await decide(request: request, decision: allow ? (always ? "session" : "once") : "reject", answers: nil, reason: reason)
    }

    func decide(request: String, decision: String, answers: [String: [String]]?) async throws {
        let acp: (any AgentSessionRuntime)? = queue.sync { self.acp }
        if let acp { return try await acp.decide(request: request, decision: decision, answers: answers) }
        try await decide(request: request, decision: decision, answers: answers, reason: nil)
    }

    func answer(request: String, answers: [String: [String]], cancelled: Bool) async throws {
        let acp: (any AgentSessionRuntime)? = queue.sync { self.acp }
        if let acp { return try await acp.answer(request: request, answers: answers, cancelled: cancelled) }
        try await decide(request: request, decision: cancelled ? "cancel" : "submit", answers: answers, reason: nil)
    }

    private func decide(request id: String, decision: String, answers: [String: [String]]?, reason: String?) async throws {
        let (entry, client) = queue.sync { (pending[id], currentClient) }
        guard let entry, let client else { throw AgentRuntimeError("This request is no longer pending.") }
        guard entry.row.approval?.decision(decision) != nil else { throw AgentRuntimeError("That option isn't offered for this request.") }
        try await send(entry, decision: decision, answers: answers, reason: reason, client: client)
        queue.sync {
            if decision == "session", let key = entry.grantKey { sessionGrants.insert(key) }
            settle(id, decision: decision, source: .user)
        }
    }

    private func send(_ entry: Pending, decision: String, answers: [String: [String]]?, reason: String?,
                      client: OpenCodeHTTPClient) async throws {
        let generation = client.generation
        let location = client.location(directory)
        let request = Self.escape(entry.requestID)
        if entry.isQuestion {
            let submit = decision == "submit"
            let values = Self.questionAnswers(answers ?? [:], questions: entry.questions)
            if generation == .v2 {
                if submit {
                    let route = path(generation, session: entry.sessionID, "/form/\(request)/reply")
                    try await client.json("POST", route, query: location, body: ["answer": values])
                } else {
                    let route = path(generation, session: entry.sessionID, "/form/\(request)")
                    let response = try await client.send("DELETE", route, query: location)
                    guard response.ok else { throw OpenCodeHTTPClient.failure(response) }
                }
            } else {
                try await client.json("POST", "/question/\(request)" + (submit ? "/reply" : "/reject"), query: location,
                                      body: submit ? ["answers": values] : [String: Any]())
            }
            return
        }
        let reply = Self.reply(for: decision, generation: generation)
        if generation == .v2 {
            var body: [String: Any] = ["decision": reply]
            if let reason, reply == "reject" { body["message"] = reason }
            try await client.json("POST", path(generation, session: entry.sessionID, "/permission/\(request)/reply"),
                                  query: location, body: body)
            return
        }
        var body: [String: Any] = ["reply": reply]
        if let reason, reply == "reject" { body["message"] = reason }
        let response = try await client.send("POST", "/permission/\(request)/reply", query: location, body: body)
        if response.status == 404 {
            // OpenCode before 1.1 answers on the session's own route.
            try await client.json("POST", path(.v1, session: entry.sessionID, "/permissions/\(request)"), query: location,
                                  body: ["response": reply])
        } else if !response.ok {
            throw OpenCodeHTTPClient.failure(response)
        }
    }

    private func settle(_ id: String, decision: String?, source: AgentApprovalRequest.Outcome.Source, title: String? = nil) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        var row = entry.row
        let choice = decision.flatMap { row.approval?.decision($0) }
        row.isComplete = true
        if let choice {
            row.text = AgentProviderRequests.outcomeText(choice.kind, title: choice.title)
            row.approval?.outcome = .init(decision: choice.id, kind: choice.kind, title: choice.title, source: source)
        } else {
            row.approval?.outcome = .init(title: title ?? "Answered elsewhere", source: source)
        }
        onEvent(.item(row))
        onEvent(.status(pending.isEmpty ? (busy ? .working : .idle) : .waiting))
    }

    private func expirePending(reason: String) {
        for id in Array(pending.keys) {
            guard var row = pending.removeValue(forKey: id)?.row else { continue }
            row.isComplete = true
            row.approval?.outcome = .init(title: reason, source: .expired)
            onEvent(.item(row))
        }
    }

    // MARK: Events

    private func receive(_ event: OpenCodeEvent) {
        guard !closed else { return }
        if ["skill.updated", "provider.updated", "model.updated", "catalog.updated", "config.updated"].contains(event.type) {
            OpenCodeCatalogInvalidation.bump()
            return
        }
        if event.type == "session.created" || event.type == "session.updated" {
            return sessionInfo(event.properties)
        }
        if event.type.hasPrefix("shell.") { return shell(event) }
        guard let session = event.sessionID, session == sessionID || children[session] != nil else { return }
        let child = session == sessionID ? nil : session
        if child == nil, !busy, Self.startsWork(event) { beginProviderTurn() }
        switch event.type {
        // 1.x
        case "message.updated": message(event.properties["info"] as? [String: Any] ?? [:], child: child)
        case "message.part.updated":
            guard let part = event.properties["part"] as? [String: Any] else { return }
            self.part(part, delta: event.properties["delta"] as? String, child: child)
        case "message.part.delta": partDelta(event.properties, child: child)
        case "todo.updated": todos(event.properties["todos"] as? [[String: Any]] ?? [], session: session, child: child)
        case "session.status":
            let status = (event.properties["status"] as? [String: Any])?["type"] as? String
            if status == "idle" { idle(session) }
        case "session.idle": idle(session)
        case "session.error": sessionError(event.properties, child: child)
        case "permission.asked", "permission.updated": permission(event.properties, session: session, child: child)
        case "permission.replied":
            let id = (event.properties["requestID"] ?? event.properties["permissionID"] ?? event.properties["id"]) as? String
            if let id { settle(Self.requestItemID(id), decision: nil, source: .provider) }
        case "question.asked": question(event.properties, session: session, child: child)
        case "question.replied", "question.rejected":
            let id = (event.properties["requestID"] ?? event.properties["id"]) as? String
            if let id { settle(Self.requestItemID(id), decision: nil, source: .provider) }
        // 2.x
        case "session.text.started", "session.text.delta", "session.text.ended",
             "session.reasoning.started", "session.reasoning.delta", "session.reasoning.ended":
            streamText(event, child: child)
        case "session.tool.input.started", "session.tool.called", "session.tool.progress",
             "session.tool.success", "session.tool.failed":
            tool2(event, child: child)
        case "session.step.started":
            if child == nil, let model = event.properties["model"] as? [String: Any],
               let provider = model["providerID"] as? String, let id = model["id"] as? String {
                resolvedModel = provider + "/" + id
            }
        case "session.step.ended", "session.step.failed":
            if child == nil { step(event.properties) }
        case "session.execution.succeeded", "session.execution.interrupted", "session.execution.failed":
            execution(event, child: child)
        case "form.created": question(event.properties["form"] as? [String: Any] ?? event.properties, session: session, child: child)
        case "form.replied", "form.cancelled":
            let form = event.properties["form"] as? [String: Any]
            if let id = (form?["id"] ?? event.properties["formID"]) as? String {
                settle(Self.requestItemID(id), decision: nil, source: .provider)
            }
        default:
            // Event types this build doesn't know are skipped, so a newer OpenCode still runs.
            break
        }
    }

    /// Whether an event shows the session working, so one nobody here prompted starts a turn.
    private static func startsWork(_ event: OpenCodeEvent) -> Bool {
        switch event.type {
        case "session.status":
            let status = (event.properties["status"] as? [String: Any])?["type"] as? String
            return status == "busy" || status == "retry"
        case "session.execution.started": return true
        default: return false
        }
    }

    private func beginProviderTurn() {
        busy = true
        turnID = UUID().uuidString
        interruptRequested = false
        turnFailure = nil
        usage = (0, 0, 0)
        onEvent(.providerTurn(reason: "\(name) continued on its own"))
        onEvent(.status(.working))
    }

    private func checkIdle(_ session: String) {
        guard let client = currentClient else { return }
        let generation = client.generation
        let location = client.location(directory)
        let route = generation == .v2 ? path(.v2, session: session) : "/session/status"
        Task { [weak self] in
            guard let reply = try? await client.json("GET", route, query: location) as? [String: Any] else { return }
            let idle: Bool
            if generation == .v2 {
                let info = (reply["data"] as? [String: Any]) ?? reply
                idle = (info["status"] as? String).map { $0 == "idle" } ?? false
            } else {
                // 1.x lists only sessions that aren't idle.
                idle = reply[session] == nil
            }
            if idle { self?.queue.async { self?.idle(session) } }
        }
    }

    private func sessionInfo(_ properties: [String: Any]) {
        guard let info = (properties["info"] as? [String: Any]) ?? (properties["session"] as? [String: Any]),
              let id = info["id"] as? String, let parent = info["parentID"] as? String,
              parent == sessionID || children[parent] != nil, children[id] == nil else { return }
        children[id] = Child(sessionID: id, description: (info["title"] as? String) ?? "Subagent")
        publishSubagents()
    }

    // MARK: 1.x messages and parts

    private func message(_ info: [String: Any], child: String?) {
        guard let id = info["id"] as? String else { return }
        if info["role"] as? String == "user" {
            userMessages.insert(id)
            return
        }
        guard child == nil else { return }
        lastAssistantMessage = id
        if let provider = info["providerID"] as? String, let model = info["modelID"] as? String {
            resolvedModel = provider + "/" + model
        }
        if let error = info["error"] as? [String: Any], error["name"] as? String != "MessageAbortedError" {
            let data = error["data"] as? [String: Any]
            let message = (data?["message"] as? String) ?? (error["message"] as? String) ?? (error["name"] as? String) ?? "\(name) failed."
            turnFailure = AgentFailureClassifier.classify(message, provider: name, status: (data?["statusCode"] as? NSNumber)?.intValue)
        }
        guard let tokens = info["tokens"] as? [String: Any] else { return }
        let completed = (info["time"] as? [String: Any])?["completed"] != nil
        tokenUsage(tokens, cost: (info["cost"] as? NSNumber)?.doubleValue, counted: completed ? id : nil)
    }

    /// Adds a finished request's tokens to the turn's and says how full the context is.
    private func tokenUsage(_ tokens: [String: Any], cost: Double?, counted: String?) {
        let cache = tokens["cache"] as? [String: Any] ?? [:]
        let input = (agentTokenCount(tokens["input"]) ?? 0) + (agentTokenCount(cache["read"]) ?? 0) + (agentTokenCount(cache["write"]) ?? 0)
        let output = (agentTokenCount(tokens["output"]) ?? 0) + (agentTokenCount(tokens["reasoning"]) ?? 0)
        guard input + output > 0 else { return }
        if let counted, countedMessages.insert(counted).inserted || counted.isEmpty {
            usage.input += input
            usage.output += output
            usage.cost += cost ?? 0
        }
        let model = resolvedModel ?? self.model
        onEvent(.contextUsage(AgentContextUsage(usedTokens: input + output, contextWindow: model.flatMap { contextWindows[$0] })))
        if let model, contextWindows[model] == nil { readContextWindow(model, used: input + output) }
    }

    private func readContextWindow(_ model: String, used: Int) {
        guard let client = currentClient, readingWindow.insert(model).inserted else { return }
        let directory = directory
        Task { [weak self] in
            guard let window = await OpenCodeCatalog.contextWindow(client, model: model, directory: directory) else { return }
            self?.queue.async {
                guard let self else { return }
                self.contextWindows[model] = window
                self.onEvent(.contextUsage(AgentContextUsage(usedTokens: used, contextWindow: window)))
            }
        }
    }

    private func part(_ part: [String: Any], delta: String?, child: String?) {
        guard let id = part["id"] as? String, let type = part["type"] as? String else { return }
        if let message = part["messageID"] as? String, userMessages.contains(message) { return }
        if part["synthetic"] as? Bool == true || part["ignored"] as? Bool == true { return }
        let ended = (part["time"] as? [String: Any])?["end"] != nil
        switch type {
        case "text":
            if partKinds.count >= 2048, partKinds[id] == nil { partKinds.removeAll(keepingCapacity: true) }
            partKinds[id] = .text
            text(key: id, kind: .text, whole: part["text"] as? String, delta: delta, ended: ended, child: child)
        case "reasoning":
            if partKinds.count >= 2048, partKinds[id] == nil { partKinds.removeAll(keepingCapacity: true) }
            partKinds[id] = .reasoning
            text(key: id, kind: .reasoning, whole: part["text"] as? String, delta: delta, ended: ended, child: child)
        case "tool":
            tool(part, child: child)
        case "step-finish":
            if child == nil, let tokens = part["tokens"] as? [String: Any], parts[id] == nil {
                // Counted with its message; here only the context is refreshed.
                tokenUsage(tokens, cost: nil, counted: nil)
            }
        default:
            break
        }
    }

    private func partDelta(_ properties: [String: Any], child: String?) {
        if let message = properties["messageID"] as? String, userMessages.contains(message) { return }
        guard let id = properties["partID"] as? String, let delta = properties["delta"] as? String,
              (properties["field"] as? String ?? "text") == "text",
              let kind = parts[id]?.kind ?? partKinds[id] else { return }
        text(key: id, kind: kind, whole: nil, delta: delta, ended: false, child: child)
    }

    /// A reply or reasoning block: created on first sight, then streamed or replaced.
    private func text(key: String, kind: Part.Kind, whole: String?, delta: String?, ended: Bool, child: String?) {
        let itemID = (kind == .reasoning ? "opencode-reasoning:" : "opencode-text:") + key
        let now = Date()
        if var known = parts[key] {
            var item = known.item
            let current = kind == .reasoning ? (item.detail ?? "") : item.text
            var next = current
            var appended: String?
            if let delta, !delta.isEmpty {
                next = current + delta
                appended = delta
            } else if let whole {
                if whole.hasPrefix(current) {
                    let rest = String(whole.dropFirst(current.count))
                    if !rest.isEmpty { appended = rest }
                }
                next = whole
            }
            guard next != current || (ended && !item.isComplete) else { return }
            if kind == .reasoning { item.detail = next } else { item.text = next }
            item.updatedAt = now
            if ended {
                item.isComplete = true
                item.workContext?.sourceStatus = "completed"
            }
            known.item = item
            parts[key] = known
            if let child { return step(item, child: child) }
            if kind == .text, let appended, appended.count == next.count - current.count, !ended {
                onEvent(.textDelta(id: itemID, text: appended))
            } else {
                onEvent(.itemUpdate(item))
            }
            return
        }
        // OpenCode 1.x `message.part.updated` includes `part.text` as the full text so far
        // alongside `delta`; use `whole` when non-empty so the first chunk isn't doubled.
        let content = (whole?.isEmpty == false ? whole : nil) ?? (delta ?? "")
        // A block shows once it says something.
        guard !content.isEmpty else { return }
        let item: AgentChatItem = kind == .reasoning
            ? AgentChatItem(id: itemID, kind: .tool, text: "Thinking", detail: content, isComplete: ended,
                            createdAt: now, updatedAt: now,
                            workContext: .init(providerTurnID: turnID, itemType: "reasoning", sourceStatus: ended ? "completed" : "running"))
            : AgentChatItem(id: itemID, kind: .assistant, text: content, isComplete: ended, createdAt: now, updatedAt: now,
                            workContext: .init(providerTurnID: turnID))
        parts[key] = Part(kind: kind, item: item)
        if let child { return step(item, child: child) }
        onEvent(.item(item))
    }

    /// A tool call, in 1.x's `{tool, callID, state: {status, input, output, title, metadata, error}}`.
    private func tool(_ part: [String: Any], child: String?) {
        guard let tool = part["tool"] as? String else { return }
        let callID = (part["callID"] as? String) ?? (part["id"] as? String) ?? UUID().uuidString
        let state = part["state"] as? [String: Any] ?? [:]
        let status = state["status"] as? String ?? "pending"
        let input = state["input"] as? [String: Any] ?? [:]
        let metadata = state["metadata"] as? [String: Any] ?? [:]
        // While running, OpenCode 1.x reports incremental command output in `state.metadata.output`.
        let output = (state["output"] as? String) ?? (metadata["output"] as? String) ?? (state["error"] as? String)
        update(tool: tool, callID: callID, status: status, input: input, output: output, title: state["title"] as? String,
               metadata: metadata, error: state["error"] as? String, child: child)
    }

    /// Shows a tool call of either generation, with the tools Tab presents its own way.
    private func update(tool: String, callID: String, status: String, input: [String: Any], output: String?, title: String?,
                        metadata: [String: Any], error: String?, child: String?) {
        let itemID = Self.toolItemID(callID)
        switch tool {
        case "question":
            // Asked as `question.asked`, which the person answers.
            return
        case "todowrite", "todoread":
            if let todos = input["todos"] as? [[String: Any]] { self.todos(todos, session: child ?? sessionID ?? "", child: child) }
            return
        case "task", "subagent":
            subagentCall(callID: callID, itemID: itemID, status: status, input: input, metadata: metadata, output: output, child: child)
        default:
            break
        }
        let now = Date()
        let toolStatus: AgentToolActivity.Status = switch status {
        case "completed": .completed
        case "error":
            (interruptRequested || (error ?? "").localizedCaseInsensitiveContains("abort")) ? .interrupted : .failed
        case "interrupted": .interrupted
        default: .running
        }
        let previous = parts[callID]?.item
        var activity = previous?.tool ?? AgentToolActivity(name: tool, category: tool == "task" || tool == "subagent"
                                                           ? .subagent : AgentToolActivity.category(for: tool), startedAt: now)
        if !input.isEmpty { activity.input = agentRuntimeJSON(input) }
        if let output { activity.output = String(output.prefix(256 * 1024)) }
        activity.status = toolStatus
        if toolStatus != .running { activity.completedAt = now }
        if let path = (input["filePath"] ?? input["path"]) as? String { activity.filePaths = [path] }
        if let exit = (metadata["exit"] as? NSNumber)?.intValue { activity.exitCode = exit }
        if activity.category == .command { activity.presentation = .command }
        let label = title.flatMap { $0.isEmpty ? nil : $0 } ?? (input["description"] as? String) ?? (input["command"] as? String) ?? tool
        let item = AgentChatItem(id: itemID, kind: .tool, text: String(label.prefix(2000)), isComplete: toolStatus != .running,
                                 tool: activity, createdAt: previous?.createdAt ?? now, updatedAt: now,
                                 workContext: .init(providerTurnID: turnID, itemType: tool,
                                                    sourceStatus: toolStatus == .running ? "running" : toolStatus.rawValue))
        parts[callID] = Part(kind: .tool, item: item)
        if let child { return step(item, child: child) }
        onEvent(previous == nil ? .item(item) : .itemUpdate(item))
        if toolStatus == .completed { codeModeOutput(tool: tool, callID: callID, input: input, metadata: metadata) }
    }

    static func toolItemID(_ callID: String) -> String { "opencode-tool:" + callID }
    static func requestItemID(_ requestID: String) -> String { "opencode-request:" + requestID }

    /// What a Code Mode call shows the person: its `send_to_user` messages and its
    /// `html_render` pages, whether called alone or nested in the code it ran.
    static func codeModeMessages(tool: String, input: [String: Any], metadata: [String: Any]) -> [String] {
        func message(_ tool: String, _ input: [String: Any]) -> String? {
            switch tool {
            case "send_to_user":
                return ((input["message"] ?? input["text"] ?? input["content"]) as? String).flatMap { $0.isEmpty ? nil : $0 }
            case "html_render":
                guard let html = (input["html"] ?? input["content"]) as? String, !html.isEmpty else { return nil }
                return "```html\n" + html + "\n```"
            default: return nil
            }
        }
        if let own = message(tool, input) { return [own] }
        let calls = (metadata["calls"] as? [[String: Any]]) ?? (metadata["nested"] as? [[String: Any]]) ?? []
        return calls.compactMap { call in
            guard let name = (call["tool"] ?? call["name"]) as? String else { return nil }
            return message(name, (call["input"] ?? call["args"]) as? [String: Any] ?? [:])
        }
    }

    private func codeModeOutput(tool: String, callID: String, input: [String: Any], metadata: [String: Any]) {
        for (index, text) in Self.codeModeMessages(tool: tool, input: input, metadata: metadata).enumerated() {
            let id = "opencode-message:\(callID):\(index)"
            guard parts[id] == nil else { continue }
            let item = AgentChatItem(id: id, kind: .assistant, text: String(text.prefix(512 * 1024)),
                                     createdAt: Date(), updatedAt: Date(), workContext: .init(providerTurnID: turnID))
            parts[id] = Part(kind: .text, item: item)
            onEvent(.item(item))
        }
    }

    private func todos(_ todos: [[String: Any]], session: String, child: String?) {
        guard child == nil else { return }
        let steps = todos.prefix(64).enumerated().map { index, todo -> [String: String] in
            let text = (todo["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let status = todo["status"] as? String
            var step = ["id": (todo["id"] as? String) ?? "step-\(index + 1)",
                        "text": text.isEmpty ? "Step \(index + 1)" : String(text.prefix(2000)),
                        "status": status == "in_progress" ? "running" : status == "completed" ? "completed" : "pending"]
            if let priority = todo["priority"] as? String, ["high", "medium", "low"].contains(priority) { step["priority"] = priority }
            return step
        }
        let id = "opencode-todo:" + session
        let done = !steps.isEmpty && steps.allSatisfy { $0["status"] == "completed" }
        let previous = parts[id]?.item
        let item = AgentChatItem(id: id, kind: .tool, text: "Updated plan", detail: agentRuntimeJSON(["steps": steps]),
                                 isComplete: done, createdAt: previous?.createdAt ?? Date(), updatedAt: Date(),
                                 workContext: .init(providerTurnID: turnID, itemType: "todo_list",
                                                    sourceStatus: done ? "completed" : "running", planStatus: done ? "completed" : "active"))
        parts[id] = Part(kind: .tool, item: item)
        onEvent(previous == nil ? .item(item) : .itemUpdate(item))
    }

    // MARK: Subagents

    private func subagentCall(callID: String, itemID: String, status: String, input: [String: Any], metadata: [String: Any],
                              output: String?, child: String?) {
        guard child == nil else { return }
        guard let childID = (metadata["sessionId"] ?? metadata["sessionID"]) as? String else { return }
        var entry = children[childID] ?? Child(sessionID: childID, description: "Subagent")
        entry.toolItemID = itemID
        if let description = input["description"] as? String, !description.isEmpty { entry.description = description }
        entry.agentType = (input["subagent_type"] ?? input["agent"]) as? String ?? entry.agentType
        switch status {
        case "completed":
            // A background call returns at launch; its report settles it later.
            if metadata["status"] as? String != "running" {
                entry.status = .completed
                entry.finishedAt = Date()
            }
        case "error":
            entry.status = interruptRequested ? .stopped : .failed
            entry.finishedAt = Date()
        default: break
        }
        children[childID] = entry
        publishSubagents()
        if !entry.steps.isEmpty { onEvent(.subagentSteps(toolUseID: itemID, items: entry.steps)) }
    }

    /// A child session's own step, kept with its agent.
    private func step(_ item: AgentChatItem, child: String) {
        guard var entry = children[child] else { return }
        if let index = entry.steps.firstIndex(where: { $0.id == item.id }) {
            entry.steps[index] = item
        } else {
            entry.steps.append(item)
            if item.kind == .tool { entry.toolUses += 1 }
            if entry.steps.count > 200 { entry.steps.removeFirst(entry.steps.count - 200) }
        }
        children[child] = entry
        if let tool = entry.toolItemID { onEvent(.subagentSteps(toolUseID: tool, items: entry.steps)) }
    }

    private func publishSubagents() {
        let list = children.values.sorted { $0.startedAt < $1.startedAt }.map { entry in
            AgentSubagent(id: entry.sessionID, toolUseID: entry.toolItemID, description: entry.description, agentType: entry.agentType,
                          status: entry.status, toolUses: entry.toolUses, startedAt: entry.startedAt, finishedAt: entry.finishedAt,
                          steps: entry.steps.count)
        }
        onEvent(.subagents(list))
    }

    // MARK: Requests

    /// A permission request, from the conversation's session or one of its subagents:
    /// 1.x's `{id, permission, patterns, metadata, tool: {callID}}` (or the older
    /// `{id, type, pattern, title}`), or 2.x's `{request: {...}}`.
    private func permission(_ properties: [String: Any], session: String, child: String?) {
        let request = (properties["request"] as? [String: Any]) ?? properties
        guard let requestID = request["id"] as? String else { return }
        let key = Self.requestItemID(requestID)
        guard pending[key] == nil else { return }
        let permission = (request["permission"] ?? request["type"] ?? request["action"]) as? String ?? "tool"
        var patterns = (request["patterns"] as? [String]) ?? (request["resources"] as? [String]) ?? []
        if patterns.isEmpty, let pattern = request["pattern"] as? String { patterns = [pattern] }
        if patterns.isEmpty, let pattern = request["pattern"] as? [String] { patterns = pattern }
        let metadata = request["metadata"] as? [String: Any] ?? [:]
        let callID = ((request["tool"] as? [String: Any])?["callID"] as? String) ?? request["callID"] as? String
        let grantKey = permission + "\u{0}" + patterns.sorted().joined(separator: "\u{0}")
        let generation = self.generation
        let protected = Self.touchesProtectedPath(permission: permission, patterns: patterns, metadata: metadata,
                                                  directory: directory)
        let automatic = accessMode == .fullAccess
            || (!protected && (sessionGrants.contains(grantKey) || alwaysAllowed.contains(permission)))
        var requested: [AgentApprovalRequest.Field] = [.init(label: "Permission", value: permission)]
        if let command = metadata["command"] as? String { requested.append(.init(label: "Command", value: command)) }
        for pattern in patterns.prefix(16) { requested.append(.init(label: "Pattern", value: pattern)) }
        let entry = children[session]
        let origin = AgentRequestOrigin(providerRequestID: requestID, threadID: session, childAgentID: child,
                                        childToolUseID: entry?.toolItemID, childTitle: child == nil ? nil : entry?.description)
        let title = (request["title"] as? String) ?? (metadata["command"] as? String).map { "Run \($0)" }
            ?? (patterns.isEmpty ? "Allow \(permission)" : "Allow \(permission): \(patterns.prefix(3).joined(separator: ", "))")
        var decisions = Self.decisions(generation, name: name)
        if protected { decisions.removeAll { $0.kind == .allowForSession } }
        let approval = AgentApprovalRequest(kind: permission == "bash" ? "command" : permission == "edit" ? "file-change" : "tool",
                                            summary: String(title.prefix(2000)), requested: requested,
                                            decisions: decisions, origin: origin,
                                            toolItemID: callID.map(Self.toolItemID))
        let row = AgentChatItem(id: key, kind: .approval, text: String(title.prefix(2000)), detail: agentRuntimeJSON(metadata),
                                isComplete: false,
                                workContext: .init(providerTurnID: turnID, requestKind: approval.kind), approval: approval)
        let entryState = Pending(row: row, requestID: requestID, sessionID: session, grantKey: grantKey, isQuestion: false)
        pending[key] = entryState
        if automatic, let client = currentClient {
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.send(entryState, decision: "once", answers: nil, reason: nil, client: client)
                    self.queue.async { self.settle(key, decision: "once", source: .automatic) }
                } catch {
                    self.queue.async { self.show(key) }
                }
            }
            return
        }
        show(key)
    }

    private func show(_ key: String) {
        guard let entry = pending[key] else { return }
        onEvent(.item(entry.row))
        onEvent(.status(.waiting))
    }

    /// Questions for the person: 1.x's `question.asked` `{id, questions: [{question, header,
    /// options, multiple, custom}]}`, or a 2.x form.
    private func question(_ properties: [String: Any], session: String, child: String?) {
        guard let requestID = properties["id"] as? String else { return }
        let key = Self.requestItemID(requestID)
        guard pending[key] == nil else { return }
        let raw = (properties["questions"] as? [[String: Any]]) ?? (properties["fields"] as? [[String: Any]]) ?? []
        var questions: [AgentQuestionnaire.Question] = []
        for (index, question) in raw.prefix(12).enumerated() {
            guard let title = (question["question"] ?? question["title"] ?? question["label"]) as? String, !title.isEmpty else { continue }
            var seen = Set<String>()
            let options = (question["options"] as? [[String: Any]] ?? []).compactMap { option -> AgentQuestionnaire.Option? in
                guard let label = option["label"] as? String, seen.insert(label).inserted else { return nil }
                return .init(label: label, description: option["description"] as? String)
            }
            let id = (question["id"] as? String) ?? String(index)
            questions.append(.init(id: id, title: String(title.prefix(8000)), options: Array(options.prefix(32)),
                                   multiple: question["multiple"] as? Bool ?? false,
                                   header: (question["header"] as? String).flatMap { $0.isEmpty || $0.utf8.count > 256 ? nil : $0 },
                                   allowsCustomAnswer: question["custom"] as? Bool))
        }
        let form = AgentQuestionnaire(questions: questions)
        guard (try? form.validate()) != nil else {
            onEvent(.item(AgentChatItem(kind: .notice, text: "\(name) asked questions Tab can't show, so they were dismissed.")))
            if let client = currentClient {
                let entry = Pending(row: AgentChatItem(kind: .approval, text: ""), requestID: requestID, sessionID: session,
                                    isQuestion: true)
                Task { try? await self.send(entry, decision: "cancel", answers: nil, reason: nil, client: client) }
            }
            return
        }
        let entry = children[session]
        let approval = AgentApprovalRequest(kind: "elicitation", summary: "Questions for you", decisions: [
            .init(id: "submit", kind: .submit, title: "Submit"),
            .init(id: "cancel", kind: .cancel, title: "Dismiss", consequence: "\(name) carries on without your answers."),
        ], origin: AgentRequestOrigin(providerRequestID: requestID, threadID: session, childAgentID: child,
                                      childToolUseID: entry?.toolItemID, childTitle: child == nil ? nil : entry?.description))
        let row = AgentChatItem(id: key, kind: .approval, text: "Questions for you", isComplete: false,
                                workContext: .init(providerTurnID: turnID, requestKind: "elicitation"),
                                questionnaire: form, approval: approval)
        pending[key] = Pending(row: row, requestID: requestID, sessionID: session, questions: questions.map(\.id), isQuestion: true)
        show(key)
    }

    // MARK: Turn ends

    private func idle(_ session: String) {
        if session == sessionID {
            finishTurn(interrupted: interruptRequested)
        } else if var entry = children[session], entry.status == .running, entry.toolItemID == nil {
            // A child no call tracks ends when its session goes idle.
            entry.status = .completed
            entry.finishedAt = Date()
            children[session] = entry
            publishSubagents()
        }
    }

    private func sessionError(_ properties: [String: Any], child: String?) {
        guard child == nil, let error = properties["error"] as? [String: Any] else { return }
        let kind = error["name"] as? String
        if kind == "MessageAbortedError" { return }
        let data = error["data"] as? [String: Any]
        let message = (data?["message"] as? String) ?? (error["message"] as? String) ?? kind ?? "\(name) failed."
        turnFailure = AgentFailureClassifier.classify(message, provider: name, status: (data?["statusCode"] as? NSNumber)?.intValue,
                                                      code: kind)
    }

    private func finishTurn(interrupted: Bool) {
        guard busy else { return }
        let background = Set(shells.values)
        for (key, part) in parts where !part.item.isComplete && !background.contains(key) {
            var item = part.item
            item.isComplete = true
            item.updatedAt = Date()
            if item.tool?.status == .running {
                item.tool?.status = interrupted ? .interrupted : .completed
                item.tool?.completedAt = Date()
                item.workContext?.sourceStatus = interrupted ? "interrupted" : "completed"
            }
            parts[key]?.item = item
            onEvent(.itemUpdate(item))
        }
        for (id, entry) in children where entry.status == .running && interrupted {
            children[id]?.status = .stopped
            children[id]?.finishedAt = Date()
        }
        if interrupted, !children.isEmpty { publishSubagents() }
        expirePending(reason: "The response ended")
        if let failure = turnFailure, !interrupted { onEvent(.turnFailed(failure)) }
        if let message = lastAssistantMessage { onEvent(.providerMessage(message)) }
        if let model = resolvedModel, model != self.model { onEvent(.resolvedModel(model)) }
        onEvent(.turnUsage(AgentTurnUsage(inputTokens: usage.input > 0 ? usage.input : nil,
                                          outputTokens: usage.output > 0 ? usage.output : nil,
                                          costUSD: usage.cost > 0 ? usage.cost : nil,
                                          model: resolvedModel ?? model,
                                          stopReason: interrupted ? "cancelled" : turnFailure == nil ? "end_turn" : "error")))
        busy = false
        interruptRequested = false
        turnFailure = nil
        parts = parts.filter { !$0.value.item.isComplete }
        onEvent(.status(.idle))
    }

    // MARK: 2.x stream

    private func streamText(_ event: OpenCodeEvent, child: String?) {
        let data = event.properties
        guard let message = (data["assistantMessageID"] ?? data["messageID"]) as? String else { return }
        let ordinal = (data["ordinal"] as? NSNumber)?.intValue ?? 0
        let kind: Part.Kind = event.type.hasPrefix("session.text.") ? .text : .reasoning
        if child == nil { lastAssistantMessage = message }
        let key = "\(message):\(kind == .text ? "text" : "reasoning"):\(ordinal)"
        let ended = event.type.hasSuffix(".ended")
        text(key: key, kind: kind, whole: ended ? data["text"] as? String : nil, delta: data["delta"] as? String,
             ended: ended, child: child)
    }

    private var tools2: [String: (name: String, input: [String: Any])] = [:]

    private func tool2(_ event: OpenCodeEvent, child: String?) {
        let data = event.properties
        guard let id = data["id"] as? String else { return }
        let metadata = data["metadata"] as? [String: Any] ?? [:]
        switch event.type {
        case "session.tool.input.started":
            let name = data["name"] as? String ?? "tool"
            tools2[id] = (name, [:])
            update(tool: name, callID: id, status: "running", input: [:], output: nil, title: nil, metadata: [:], error: nil, child: child)
        case "session.tool.called":
            let input = data["input"] as? [String: Any] ?? [:]
            let name = tools2[id]?.name ?? data["name"] as? String ?? "tool"
            tools2[id] = (name, input)
            update(tool: name, callID: id, status: "running", input: input, output: nil, title: nil, metadata: [:], error: nil, child: child)
        case "session.tool.progress":
            guard let known = tools2[id] else { return }
            let output = (data["output"] as? String) ?? (metadata["output"] as? String)
                ?? (data["content"] as? [[String: Any]]).map { blocks in
                    blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
                }.flatMap { $0.isEmpty ? nil : $0 }
            update(tool: known.name, callID: id, status: "running", input: known.input, output: output, title: nil,
                   metadata: metadata, error: nil, child: child)
        case "session.tool.success":
            guard let known = tools2[id] else { return }
            let output = (data["content"] as? [[String: Any]] ?? []).compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                .joined(separator: "\n")
            if let shell = metadata["shellID"] as? String, known.name == "shell", metadata["exit"] == nil, metadata["signal"] == nil {
                // Still running in the background; `shell.exited` ends it.
                shells[shell] = id
                update(tool: known.name, callID: id, status: "running", input: known.input, output: output, title: nil,
                       metadata: metadata, error: nil, child: child)
                return
            }
            tools2[id] = nil
            update(tool: known.name, callID: id, status: "completed", input: known.input, output: output, title: nil,
                   metadata: metadata, error: nil, child: child)
        case "session.tool.failed":
            let known = tools2.removeValue(forKey: id) ?? ("tool", [:])
            let error = data["error"] as? [String: Any]
            let aborted = error?["type"] as? String == "aborted"
            update(tool: known.name, callID: id, status: aborted ? "interrupted" : "error", input: known.input,
                   output: error?["message"] as? String, title: nil, metadata: metadata, error: error?["message"] as? String, child: child)
        default: break
        }
    }

    private func shell(_ event: OpenCodeEvent) {
        guard event.type == "shell.exited" || event.type == "shell.deleted",
              let shell = event.properties["shellID"] as? String, let callID = shells.removeValue(forKey: shell),
              var item = parts[callID]?.item else { return }
        let exit = (event.properties["exit"] as? NSNumber)?.intValue
        item.tool?.status = event.type == "shell.deleted" ? .interrupted : exit == 0 ? .completed : .failed
        item.tool?.exitCode = exit
        item.tool?.completedAt = Date()
        item.isComplete = true
        item.updatedAt = Date()
        parts[callID]?.item = item
        tools2[callID] = nil
        onEvent(.itemUpdate(item))
    }

    private func step(_ data: [String: Any]) {
        guard let tokens = data["tokens"] as? [String: Any] else { return }
        tokenUsage(tokens, cost: (data["cost"] as? NSNumber)?.doubleValue, counted: "")
    }

    private func execution(_ event: OpenCodeEvent, child: String?) {
        if let child {
            guard var entry = children[child] else { return }
            entry.status = event.type.hasSuffix("succeeded") ? .completed : event.type.hasSuffix("failed") ? .failed : .stopped
            entry.finishedAt = Date()
            children[child] = entry
            publishSubagents()
            return
        }
        switch event.type {
        case "session.execution.failed":
            let error = event.properties["error"] as? [String: Any]
            let message = (error?["message"] as? String) ?? "\(name) failed."
            turnFailure = AgentFailureClassifier.classify(message, provider: name, status: (error?["status"] as? NSNumber)?.intValue,
                                                          code: error?["type"] as? String)
            finishTurn(interrupted: false)
        case "session.execution.interrupted": finishTurn(interrupted: true)
        default: finishTurn(interrupted: interruptRequested)
        }
    }
}

/// Counts changes to OpenCode's catalog its servers announced, such as `skill.updated`, so
/// a model list read before one is read again.
enum OpenCodeCatalogInvalidation {
    private static let counter = OSAllocatedUnfairLock(initialState: 0)
    static var stamp: Int { counter.withLock { $0 } }
    static func bump() { counter.withLock { $0 += 1 } }
}
