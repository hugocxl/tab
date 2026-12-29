import Foundation

/// A JSON message on the control channel (channel 0).
public enum Message: Hashable, Codable, Sendable {
    /// Every request gets exactly one reply with the same id.
    case request(RequestId, RequestBody)
    case reply(RequestId, ReplyBody)
    case event(EventBody)
    case unknown(String)

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(decoder)
        switch c.type {
        case "request":
            let id: RequestId = try c("id")
            self = .request(id, (try? c("body")) ?? .unknown(Self.bodyType(c)))
        case "reply":
            let id: RequestId = try c("id")
            self = .reply(id, (try? c("body")) ?? .unknown(Self.bodyType(c)))
        case "event":
            self = .event((try? c("body")) ?? .unknown(Self.bodyType(c)))
        default:
            self = .unknown(c.type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .request(let id, let body):
            var c = try TaggedEncoding(encoder, "request")
            try c(id, "id")
            try c(body, "body")
        case .reply(let id, let body):
            var c = try TaggedEncoding(encoder, "reply")
            try c(id, "id")
            try c(body, "body")
        case .event(let body):
            var c = try TaggedEncoding(encoder, "event")
            try c(body, "body")
        case .unknown(let type):
            try TaggedEncoding(encoder, type)
        }
    }

    /// The `type` of a body this build can't read, so it can still answer.
    private static func bodyType(_ c: TaggedDecoding) -> String {
        let body = try? c.container.nestedContainer(keyedBy: TagKey.self, forKey: "body")
        return (try? body?.decode(String.self, forKey: "type")) ?? ""
    }
}

// MARK: - Handshake

/// The first request on a connection.
public struct Hello: Hashable, Codable, Sendable {
    public var versions: [ProtocolVersion]
    public var client: ClientKind
    public var clientId: ClientId?
    public var build: BuildInfo?

    public init(versions: [ProtocolVersion] = ProtocolVersion.supported, client: ClientKind,
                clientId: ClientId? = nil, build: BuildInfo? = nil) {
        self.versions = versions
        self.client = client
        self.clientId = clientId
        self.build = build
    }
}

public struct HelloReply: Hashable, Codable, Sendable {
    /// The version both sides speak from now on.
    public var version: ProtocolVersion
    public var server: ServerInfo

    public init(version: ProtocolVersion, server: ServerInfo) {
        self.version = version
        self.server = server
    }
}

// MARK: - Payloads

public struct CreateSession: Hashable, Codable, Sendable {
    public var repository: RepositoryId
    /// Makes retrying safe and lets the client cancel a slow start.
    public var operation: OperationId
    public var directory: ServerPath
    public var size: Size
    /// Run instead of an interactive shell, through the user's shell.
    public var command: String?
    /// More environment for the program, such as a proxy.
    public var environment: [String: String]
    /// The tab pane the session is for. The server shows the session there
    /// once it starts, and doesn't start it if the pane is gone.
    public var pane: PaneId?
    /// Typed into the shell once it starts, only by the request that starts it.
    public var input: String?
    /// Tells the agent asking how `command` ends, as its next message; nil for any other terminal.
    public var report: SessionReport?

    public init(repository: RepositoryId, operation: OperationId = OperationId(), directory: ServerPath, size: Size,
                command: String? = nil, environment: [String: String] = [:], pane: PaneId? = nil,
                input: String? = nil, report: SessionReport? = nil) {
        self.repository = repository
        self.operation = operation
        self.directory = directory
        self.size = size
        self.command = command
        self.environment = environment
        self.pane = pane
        self.input = input
        self.report = report
    }
}

/// How the server runs a command whose end it reports to the agent that started it.
public struct SessionReport: Hashable, Codable, Sendable {
    public static let defaultTimeout = 7200
    public static let maxTimeout = 86_400

    /// Seconds after which the server ends the command, its wait in `queue` included.
    public var timeout: Int
    /// Commands naming the same queue run one at a time.
    public var queue: String?

    public init(timeout: Int = defaultTimeout, queue: String? = nil) {
        self.timeout = timeout
        self.queue = queue
    }

    public func validate() throws {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        guard (1 ... Self.maxTimeout).contains(timeout),
              queue.map({ (1 ... 64).contains($0.utf8.count) && $0.unicodeScalars.allSatisfy(allowed.contains) }) ?? true
        else { throw ErrorCode.badRequest }
    }
}

/// A color as `#rrggbb` in JSON.
public struct RGB: Hashable, Codable, Sendable {
    public var red: UInt8
    public var green: UInt8
    public var blue: UInt8

    public init(_ red: UInt8, _ green: UInt8, _ blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public var hex: String { "#" + Data([red, green, blue]).hexString }

    public init?(hex: String) {
        guard hex.hasPrefix("#"), let bytes = Data(hex: String(hex.dropFirst())), bytes.count == 3 else {
            return nil
        }
        self.init(bytes[bytes.startIndex], bytes[bytes.startIndex + 1], bytes[bytes.startIndex + 2])
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let color = RGB(hex: text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a #rrggbb color: \(text)")
        }
        self = color
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hex)
    }
}

/// The app's theme colors for a session's terminal.
public struct TerminalColors: Hashable, Codable, Sendable {
    public var foreground: RGB
    public var background: RGB
    public var cursor: RGB
    /// The 16 ANSI colors.
    public var ansi: [RGB]
    /// Overrides of the 256-color palette by index.
    public var palette: [Int: RGB]
    public var cursorStyle: CursorShape?
    public var cursorBlink: Bool?

    public init(foreground: RGB, background: RGB, cursor: RGB, ansi: [RGB], palette: [Int: RGB] = [:],
                cursorStyle: CursorShape? = nil, cursorBlink: Bool? = nil) {
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
        self.ansi = ansi
        self.palette = palette
        self.cursorStyle = cursorStyle
        self.cursorBlink = cursorBlink
    }
}

/// Server-owned settings, kept in `server.json`.
public struct ServerSettingsDoc: Hashable, Codable, Sendable {
    /// What new terminals run: an executable and its arguments. Empty runs
    /// the user's login shell.
    public var startupCommand: [String]
    public var historyBudgetBytes: UInt64
    public var shellIntegration: Bool

    public static let defaultHistoryBudget: UInt64 = 16 * 1024 * 1024

    public init(startupCommand: [String] = [], historyBudgetBytes: UInt64 = defaultHistoryBudget,
                shellIntegration: Bool = true) {
        self.startupCommand = startupCommand
        self.historyBudgetBytes = historyBudgetBytes
        self.shellIntegration = shellIntegration
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        startupCommand = try container.decodeIfPresent([String].self, forKey: .startupCommand) ?? []
        historyBudgetBytes = try container.decodeIfPresent(UInt64.self, forKey: .historyBudgetBytes)
            ?? Self.defaultHistoryBudget
        shellIntegration = try container.decodeIfPresent(Bool.self, forKey: .shellIntegration) ?? true
    }
}

/// What a `changed` event tells clients to read again.
public enum Topic: OpenEnum {
    case catalog
    case sessions
    case activity
    case remoteAccess
    /// A simulator booted or stopped, or simulators were added or removed.
    case simulators
    /// A tab, pane or layout changed.
    case tabs
    /// The server's coding agents changed, or what its checks found of them did, as when a
    /// sign-in or an install finished; read `readAgentProviders` again.
    case agentProviders
    /// A project's settings, memory, files or threads changed; read them again.
    case projects
    case unknown(String)

    public static let knownCases: [Topic] = [.catalog, .sessions, .activity, .remoteAccess, .simulators, .tabs, .agentProviders,
                                             .projects]

    public var rawValue: String {
        switch self {
        case .catalog: "catalog"
        case .sessions: "sessions"
        case .activity: "activity"
        case .remoteAccess: "remoteAccess"
        case .simulators: "simulators"
        case .tabs: "tabs"
        case .agentProviders: "agentProviders"
        case .projects: "projects"
        case .unknown(let value): value
        }
    }
}

// MARK: - Requests

public enum RequestBody: Hashable, Codable, Sendable {
    case agentModelCatalog(AgentModelCatalogRequest)
    /// The signed-in agents' subscription limits; replies `agentUsageLimits`.
    case agentUsageLimits(AgentUsageLimitsRequest)
    case agentAttachment(AgentAttachmentRequest)
    case agentCheckpoint(AgentCheckpointRequest)
    case agentChat(AgentChatRequest)
    /// Replies `agentConversation`; see `AgentConversationRequest`.
    case agentConversation(AgentConversationRequest)
    case agentComposerContext(AgentComposerContextRequest)
    /// Conversations the provider CLIs saved for a repository outside Tab.
    case agentHistory(AgentHistoryRequest)
    /// Continues one of them in Tab; replies `agentChat`.
    case importAgentHistory(AgentHistoryImport)
    case hello(Hello)
    case ping

    // Sessions
    case listSessions
    case createSession(CreateSession)
    case attach(session: SessionId, size: Size)
    /// Attaches without changing the session's size, e.g. for the CLI.
    case attachWithoutResize(SessionId)
    case detach(ChannelId)
    case endSession(SessionId)
    /// Ends a session unless another client shows it; safe to retry.
    case closeSession(session: SessionId, operation: OperationId)
    /// Forgets an ended session and its saved output.
    case discardSession(SessionId)
    case readSavedScreen(SessionId)
    /// History rows before `before` (newest first when `nil`) of an attached session.
    case historyPage(channel: ChannelId, before: HistoryCursor?, maxRows: UInt16)
    /// The same for a session's saved output.
    case savedHistoryPage(session: SessionId, before: HistoryCursor?, maxRows: UInt16)
    case searchHistory(source: SearchSource, query: String, ignoreCase: Bool, before: HistoryCursor?,
                       maxResults: UInt16)
    case clearScreen(ChannelId)
    case setTerminalColors(TerminalColors)
    /// The sessions this client shows, so closing the last pane ends them.
    case syncSessionReferences(owner: OperationId?, revision: UInt64, sessions: [SessionId])
    case identifyClient(ClientKind)
    case cancelCreation(OperationId)
    /// Writes bytes to a session's terminal (CLI `send`).
    case writeInput(session: SessionId, bytes: Data)
    /// An agent's own hook says what it is doing.
    case reportAgentState(AgentStateReport)

    // Catalog
    case readCatalog(after: RepositoryId?, revision: UInt64?)
    case mutateRepository(RepositoryIntent)
    case listRepositorySessions(repository: RepositoryId, after: SessionId?, revision: UInt64?)
    /// The folders directly inside an absolute path, for remote repository pickers.
    case listFolders(ServerPath)

    // Tabs
    case readTabs
    case mutateTabs(TabIntent)

    // Server
    case readServerSettings
    case writeServerSettings(ServerSettingsDoc)
    /// The user's computers, which the server keeps for its agents; replies
    /// `infrastructureDescribed`.
    case describeInfrastructure(Infrastructure)
    /// The server's coding agents and their last checks; replies `agentProviders`.
    case readAgentProviders
    /// Replaces the server's coding agents; replies `agentProviders`.
    case writeAgentProviders(AgentProviderSettings)
    /// Checks every provider's CLI now; replies `agentProviders` once done.
    case checkAgentProviders
    /// Starts installing or updating a provider's CLI; replies `agentProviders` at once,
    /// with the run in `maintenance`, which later reads follow until it finishes.
    case maintainAgentProvider(id: String, action: AgentProviderMaintenance.Action)
    /// Checks a provider that may not be saved yet, such as one the Add Provider dialog is
    /// filling in, without changing anything; replies `agentProviderHealth`.
    case probeAgentProvider(AgentProviderConfig)
    /// Refused with `serverBusy` while terminals run, unless `force`.
    case stopServer(force: Bool)
    case stopServerIfIdle
    case restartServer
    /// Restarts the server, reopening every terminal in its pane on the next
    /// server, in its folder with its output. With `onlyWhenIdle` it replies
    /// `serverWorking` instead while programs or agents work; otherwise
    /// running programs stop. Replies `serverRestarting`.
    case restartServerKeepingTerminals(onlyWhenIdle: Bool)

    // Git, files, exec, uploads
    case git(GitRequest)
    case files(FilesRequest)
    case exec(ExecRequest)
    case cancelExec(job: UInt64)
    case upload(UploadChunk)

    // Activity
    case readActivity
    case acknowledgeActivity([UInt64])
    /// This client delivers notifications for these events.
    case claimActivity([UInt64])

    // Mobile access
    case authenticate(DeviceCredential)
    case pair(PairRequest)
    case readRemoteAccess
    case writeRemoteAccess(RemoteAccessSettings)
    /// Empty `hosts` uses the server's own addresses.
    case startPairing(hosts: [String])
    case cancelPairing
    case revokeDevice(DeviceId)
    /// A paired phone tells where to push its notifications; `nil` stops
    /// them. Only paired phones may send it.
    case registerPush(PushRegistration?)

    // Automations
    /// Lists or changes the prompts the server sends to new agents on a schedule.
    case automation(AgentAutomationRequest)

    // Projects
    /// Creates, reads and changes projects, their files and threads.
    case project(ProjectRequest)

    // Tunnels
    /// Connects to `host:port` from the server; `host` resolves there.
    case openTunnel(host: String, port: UInt16)
    /// Frees a tunnel's channel at once, closing its connection.
    case closeTunnel(ChannelId)

    // Simulators
    case listSimulators
    case simulatorAction(simulator: SimulatorRef, action: SimulatorAction)
    case attachSimulator(AttachSimulator)
    case detachSimulator(ChannelId)
    /// The simulator's screen as a PNG.
    case simulatorScreenshot(SimulatorRef)
    /// Runs steps on a simulator and reads it back, for agents.
    case simulatorDrive(simulator: SimulatorRef, drive: SimulatorDrive)

    /// A request from a newer build; answer with an `unsupported` error.
    case unknown(String)

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(decoder)
        switch c.type {
        case "hello": self = .hello(try c("hello"))
        case "agentModelCatalog": self = .agentModelCatalog(try c("request"))
        case "agentUsageLimits": self = .agentUsageLimits(try c("request"))
        case "agentAttachment": self = .agentAttachment(try c("request"))
        case "agentCheckpoint": self = .agentCheckpoint(try c("request"))
        case "agentChat": self = .agentChat(try c("request"))
        case "agentConversation": self = .agentConversation(try c("request"))
        case "agentComposerContext": self = .agentComposerContext(try c("request"))
        case "agentHistory": self = .agentHistory(try c("request"))
        case "importAgentHistory": self = .importAgentHistory(try c("request"))
        case "ping": self = .ping
        case "listSessions": self = .listSessions
        case "createSession": self = .createSession(try c("session"))
        case "attach": self = .attach(session: try c("session"), size: try c("size"))
        case "attachWithoutResize": self = .attachWithoutResize(try c("session"))
        case "detach": self = .detach(try c("channel"))
        case "endSession": self = .endSession(try c("session"))
        case "closeSession": self = .closeSession(session: try c("session"), operation: try c("operation"))
        case "discardSession": self = .discardSession(try c("session"))
        case "readSavedScreen": self = .readSavedScreen(try c("session"))
        case "historyPage":
            self = .historyPage(channel: try c("channel"), before: try c("before"), maxRows: try c("maxRows"))
        case "savedHistoryPage":
            self = .savedHistoryPage(session: try c("session"), before: try c("before"), maxRows: try c("maxRows"))
        case "searchHistory":
            self = .searchHistory(source: try c("source"), query: try c("query"), ignoreCase: try c("ignoreCase"),
                                  before: try c("before"), maxResults: try c("maxResults"))
        case "clearScreen": self = .clearScreen(try c("channel"))
        case "setTerminalColors": self = .setTerminalColors(try c("colors"))
        case "syncSessionReferences":
            self = .syncSessionReferences(owner: try c("owner"), revision: try c("revision"),
                                          sessions: try c("sessions"))
        case "identifyClient": self = .identifyClient(try c("kind"))
        case "cancelCreation": self = .cancelCreation(try c("operation"))
        case "writeInput": self = .writeInput(session: try c("session"), bytes: try c("bytes"))
        case "reportAgentState": self = .reportAgentState(try c("report"))
        case "readCatalog": self = .readCatalog(after: try c("after"), revision: try c("revision"))
        case "mutateRepository": self = .mutateRepository(try c("intent"))
        case "listRepositorySessions":
            self = .listRepositorySessions(repository: try c("repository"), after: try c("after"), revision: try c("revision"))
        case "listFolders": self = .listFolders(try c("path"))
        case "readTabs": self = .readTabs
        case "mutateTabs": self = .mutateTabs(try c("intent"))
        case "readServerSettings": self = .readServerSettings
        case "writeServerSettings": self = .writeServerSettings(try c("settings"))
        case "describeInfrastructure": self = .describeInfrastructure(try c("infrastructure"))
        case "readAgentProviders": self = .readAgentProviders
        case "writeAgentProviders": self = .writeAgentProviders(try c("settings"))
        case "checkAgentProviders": self = .checkAgentProviders
        case "maintainAgentProvider": self = .maintainAgentProvider(id: try c("id"), action: try c("action"))
        case "probeAgentProvider": self = .probeAgentProvider(try c("provider"))
        case "stopServer": self = .stopServer(force: try c("force"))
        case "stopServerIfIdle": self = .stopServerIfIdle
        case "restartServer": self = .restartServer
        case "restartServerKeepingTerminals": self = .restartServerKeepingTerminals(onlyWhenIdle: try c("onlyWhenIdle"))
        case "git": self = .git(try c("request"))
        case "files": self = .files(try c("request"))
        case "exec": self = .exec(try c("request"))
        case "cancelExec": self = .cancelExec(job: try c("job"))
        case "upload": self = .upload(try c("chunk"))
        case "readActivity": self = .readActivity
        case "acknowledgeActivity": self = .acknowledgeActivity(try c("events"))
        case "claimActivity": self = .claimActivity(try c("events"))
        case "authenticate": self = .authenticate(try c("credential"))
        case "pair": self = .pair(try c("request"))
        case "readRemoteAccess": self = .readRemoteAccess
        case "registerPush": self = .registerPush(try? c("registration"))
        case "automation": self = .automation(try c("request"))
        case "project": self = .project(try c("request"))
        case "writeRemoteAccess": self = .writeRemoteAccess(try c("settings"))
        case "startPairing": self = .startPairing(hosts: try c("hosts"))
        case "cancelPairing": self = .cancelPairing
        case "revokeDevice": self = .revokeDevice(try c("device"))
        case "openTunnel": self = .openTunnel(host: try c("host"), port: try c("port"))
        case "closeTunnel": self = .closeTunnel(try c("channel"))
        case "listSimulators": self = .listSimulators
        case "simulatorAction": self = .simulatorAction(simulator: try c("simulator"), action: try c("action"))
        case "attachSimulator": self = .attachSimulator(try c("request"))
        case "detachSimulator": self = .detachSimulator(try c("channel"))
        case "simulatorScreenshot": self = .simulatorScreenshot(try c("simulator"))
        case "simulatorDrive": self = .simulatorDrive(simulator: try c("simulator"), drive: try c("drive"))
        default: self = .unknown(c.type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .hello(let hello):
            var c = try TaggedEncoding(encoder, "hello")
            try c(hello, "hello")
        case .agentModelCatalog(let request):
            var c = try TaggedEncoding(encoder, "agentModelCatalog")
            try c(request, "request")
        case .agentUsageLimits(let request):
            var c = try TaggedEncoding(encoder, "agentUsageLimits")
            try c(request, "request")
        case .agentAttachment(let request):
            var c = try TaggedEncoding(encoder, "agentAttachment")
            try c(request, "request")
        case .agentCheckpoint(let request):
            var c = try TaggedEncoding(encoder, "agentCheckpoint")
            try c(request, "request")
        case .agentChat(let request):
            var c = try TaggedEncoding(encoder, "agentChat")
            try c(request, "request")
        case .agentConversation(let request):
            var c = try TaggedEncoding(encoder, "agentConversation")
            try c(request, "request")
        case .agentComposerContext(let request):
            var c = try TaggedEncoding(encoder, "agentComposerContext")
            try c(request, "request")
        case .agentHistory(let request):
            var c = try TaggedEncoding(encoder, "agentHistory")
            try c(request, "request")
        case .importAgentHistory(let request):
            var c = try TaggedEncoding(encoder, "importAgentHistory")
            try c(request, "request")
        case .ping: try TaggedEncoding(encoder, "ping")
        case .listSessions: try TaggedEncoding(encoder, "listSessions")
        case .createSession(let session):
            var c = try TaggedEncoding(encoder, "createSession")
            try c(session, "session")
        case .attach(let session, let size):
            var c = try TaggedEncoding(encoder, "attach")
            try c(session, "session")
            try c(size, "size")
        case .attachWithoutResize(let session):
            var c = try TaggedEncoding(encoder, "attachWithoutResize")
            try c(session, "session")
        case .detach(let channel):
            var c = try TaggedEncoding(encoder, "detach")
            try c(channel, "channel")
        case .endSession(let session):
            var c = try TaggedEncoding(encoder, "endSession")
            try c(session, "session")
        case .closeSession(let session, let operation):
            var c = try TaggedEncoding(encoder, "closeSession")
            try c(session, "session")
            try c(operation, "operation")
        case .discardSession(let session):
            var c = try TaggedEncoding(encoder, "discardSession")
            try c(session, "session")
        case .readSavedScreen(let session):
            var c = try TaggedEncoding(encoder, "readSavedScreen")
            try c(session, "session")
        case .historyPage(let channel, let before, let maxRows):
            var c = try TaggedEncoding(encoder, "historyPage")
            try c(channel, "channel")
            try c(before, "before")
            try c(maxRows, "maxRows")
        case .savedHistoryPage(let session, let before, let maxRows):
            var c = try TaggedEncoding(encoder, "savedHistoryPage")
            try c(session, "session")
            try c(before, "before")
            try c(maxRows, "maxRows")
        case .searchHistory(let source, let query, let ignoreCase, let before, let maxResults):
            var c = try TaggedEncoding(encoder, "searchHistory")
            try c(source, "source")
            try c(query, "query")
            try c(ignoreCase, "ignoreCase")
            try c(before, "before")
            try c(maxResults, "maxResults")
        case .clearScreen(let channel):
            var c = try TaggedEncoding(encoder, "clearScreen")
            try c(channel, "channel")
        case .setTerminalColors(let colors):
            var c = try TaggedEncoding(encoder, "setTerminalColors")
            try c(colors, "colors")
        case .syncSessionReferences(let owner, let revision, let sessions):
            var c = try TaggedEncoding(encoder, "syncSessionReferences")
            try c(owner, "owner")
            try c(revision, "revision")
            try c(sessions, "sessions")
        case .identifyClient(let kind):
            var c = try TaggedEncoding(encoder, "identifyClient")
            try c(kind, "kind")
        case .cancelCreation(let operation):
            var c = try TaggedEncoding(encoder, "cancelCreation")
            try c(operation, "operation")
        case .writeInput(let session, let bytes):
            var c = try TaggedEncoding(encoder, "writeInput")
            try c(session, "session")
            try c(bytes, "bytes")
        case .reportAgentState(let report):
            var c = try TaggedEncoding(encoder, "reportAgentState")
            try c(report, "report")
        case .readCatalog(let after, let revision):
            var c = try TaggedEncoding(encoder, "readCatalog")
            try c(after, "after")
            try c(revision, "revision")
        case .mutateRepository(let intent):
            var c = try TaggedEncoding(encoder, "mutateRepository")
            try c(intent, "intent")
        case .readTabs:
            try TaggedEncoding(encoder, "readTabs")
        case .mutateTabs(let intent):
            var c = try TaggedEncoding(encoder, "mutateTabs")
            try c(intent, "intent")
        case .listRepositorySessions(let repository, let after, let revision):
            var c = try TaggedEncoding(encoder, "listRepositorySessions")
            try c(repository, "repository")
            try c(after, "after")
            try c(revision, "revision")
        case .listFolders(let path):
            var c = try TaggedEncoding(encoder, "listFolders")
            try c(path, "path")
        case .readServerSettings: try TaggedEncoding(encoder, "readServerSettings")
        case .writeServerSettings(let settings):
            var c = try TaggedEncoding(encoder, "writeServerSettings")
            try c(settings, "settings")
        case .describeInfrastructure(let infrastructure):
            var c = try TaggedEncoding(encoder, "describeInfrastructure")
            try c(infrastructure, "infrastructure")
        case .readAgentProviders: try TaggedEncoding(encoder, "readAgentProviders")
        case .writeAgentProviders(let settings):
            var c = try TaggedEncoding(encoder, "writeAgentProviders")
            try c(settings, "settings")
        case .checkAgentProviders: try TaggedEncoding(encoder, "checkAgentProviders")
        case let .maintainAgentProvider(id, action):
            var c = try TaggedEncoding(encoder, "maintainAgentProvider")
            try c(id, "id")
            try c(action, "action")
        case .probeAgentProvider(let provider):
            var c = try TaggedEncoding(encoder, "probeAgentProvider")
            try c(provider, "provider")
        case .stopServer(let force):
            var c = try TaggedEncoding(encoder, "stopServer")
            try c(force, "force")
        case .stopServerIfIdle: try TaggedEncoding(encoder, "stopServerIfIdle")
        case .restartServer: try TaggedEncoding(encoder, "restartServer")
        case .restartServerKeepingTerminals(let onlyWhenIdle):
            var c = try TaggedEncoding(encoder, "restartServerKeepingTerminals")
            try c(onlyWhenIdle, "onlyWhenIdle")
        case .git(let request):
            var c = try TaggedEncoding(encoder, "git")
            try c(request, "request")
        case .files(let request):
            var c = try TaggedEncoding(encoder, "files")
            try c(request, "request")
        case .exec(let request):
            var c = try TaggedEncoding(encoder, "exec")
            try c(request, "request")
        case .cancelExec(let job):
            var c = try TaggedEncoding(encoder, "cancelExec")
            try c(job, "job")
        case .upload(let chunk):
            var c = try TaggedEncoding(encoder, "upload")
            try c(chunk, "chunk")
        case .readActivity: try TaggedEncoding(encoder, "readActivity")
        case .acknowledgeActivity(let events):
            var c = try TaggedEncoding(encoder, "acknowledgeActivity")
            try c(events, "events")
        case .claimActivity(let events):
            var c = try TaggedEncoding(encoder, "claimActivity")
            try c(events, "events")
        case .authenticate(let credential):
            var c = try TaggedEncoding(encoder, "authenticate")
            try c(credential, "credential")
        case .pair(let request):
            var c = try TaggedEncoding(encoder, "pair")
            try c(request, "request")
        case .readRemoteAccess: try TaggedEncoding(encoder, "readRemoteAccess")
        case .registerPush(let registration):
            var c = try TaggedEncoding(encoder, "registerPush")
            if let registration { try c(registration, "registration") }
        case .automation(let request):
            var c = try TaggedEncoding(encoder, "automation")
            try c(request, "request")
        case .project(let request):
            var c = try TaggedEncoding(encoder, "project")
            try c(request, "request")
        case .writeRemoteAccess(let settings):
            var c = try TaggedEncoding(encoder, "writeRemoteAccess")
            try c(settings, "settings")
        case .startPairing(let hosts):
            var c = try TaggedEncoding(encoder, "startPairing")
            try c(hosts, "hosts")
        case .cancelPairing: try TaggedEncoding(encoder, "cancelPairing")
        case .revokeDevice(let device):
            var c = try TaggedEncoding(encoder, "revokeDevice")
            try c(device, "device")
        case .openTunnel(let host, let port):
            var c = try TaggedEncoding(encoder, "openTunnel")
            try c(host, "host")
            try c(port, "port")
        case .closeTunnel(let channel):
            var c = try TaggedEncoding(encoder, "closeTunnel")
            try c(channel, "channel")
        case .listSimulators: try TaggedEncoding(encoder, "listSimulators")
        case .simulatorAction(let simulator, let action):
            var c = try TaggedEncoding(encoder, "simulatorAction")
            try c(simulator, "simulator")
            try c(action, "action")
        case .attachSimulator(let request):
            var c = try TaggedEncoding(encoder, "attachSimulator")
            try c(request, "request")
        case .detachSimulator(let channel):
            var c = try TaggedEncoding(encoder, "detachSimulator")
            try c(channel, "channel")
        case .simulatorScreenshot(let simulator):
            var c = try TaggedEncoding(encoder, "simulatorScreenshot")
            try c(simulator, "simulator")
        case .simulatorDrive(let simulator, let drive):
            var c = try TaggedEncoding(encoder, "simulatorDrive")
            try c(simulator, "simulator")
            try c(drive, "drive")
        case .unknown(let type): try TaggedEncoding(encoder, type)
        }
    }
}

// MARK: - Replies

public enum ReplyBody: Hashable, Codable, Sendable {
    case agentModelCatalog(AgentModelCatalogReply)
    case agentUsageLimits(AgentUsageLimitsReply)
    case agentAttachment(AgentAttachmentReply)
    case agentCheckpoint(AgentCheckpointReply)
    case agentChat(AgentChatSnapshot)
    case agentConversation(AgentConversationReply)
    case agentComposerContext(AgentComposerContextReply)
    case agentHistory(AgentHistoryReply)
    case hello(HelloReply)
    /// The peer shares no protocol version with this server.
    case versionUnsupported(supported: [ProtocolVersion])
    case pong
    case error(ErrorReply)

    // Sessions
    case sessions([SessionInfo])
    case sessionCreated(SessionInfo)
    case attached(snapshot: AttachSnapshot, process: ForegroundProcess?)
    case detached
    case sessionEnded
    case sessionClosed
    case sessionDiscarded
    case creationCancelled
    case savedScreen(SavedScreen)
    case historyPage(HistoryPage)
    case searchPage(SearchPage)
    case screenCleared
    case terminalColorsSet
    case sessionReferencesSynced
    case clientIdentified(SessionClient)
    case inputWritten
    case agentStateReported

    // Catalog
    case catalog(CatalogPage)
    case repositoryMutated(revision: UInt64)
    case tabs(TabsSnapshot)
    case tabsMutated(revision: UInt64)
    case repositorySessions(RepositorySessions)
    /// Folder names, sorted ignoring case.
    case folders([ServerPath])

    // Server
    case serverSettings(ServerSettingsDoc)
    case serverSettingsWritten
    case infrastructureDescribed
    case agentProviders(AgentProvidersState)
    /// What a `probeAgentProvider` found.
    case agentProviderHealth(AgentProviderHealth)
    case serverStopping
    /// Terminals are running, so the server didn't stop.
    case serverBusy
    case serverRestarting
    /// The server didn't restart because of this work.
    case serverWorking(ServerWork)

    // Git, files, exec, uploads
    case git(GitReply)
    case files(FilesReply)
    case exec(ExecResult)
    case execCancelled
    /// A chunk arrived; after the last one, the file's absolute path.
    case uploaded(ServerPath?)

    // Activity
    case activity(ActivitySnapshot)
    case activityAcknowledged
    /// The phone's push registration was saved or removed.
    case pushRegistered
    case automation(AgentAutomationReply)
    case project(ProjectReply)
    /// The events this client now delivers notifications for.
    case activityClaimed([UInt64])

    // Mobile access
    case authenticated
    case paired(Paired)
    case remoteAccess(RemoteAccessState)
    case pairing(PairingOffer)

    // Tunnels
    case tunnelOpened(channel: ChannelId)
    case tunnelFailed(TunnelFailure)
    case tunnelClosed

    // Simulators
    case simulators([SimulatorInfo])
    case simulatorSettings(SimulatorSettings)
    case simulatorAttached(SimulatorStream)
    case simulatorDetached
    case simulatorScreenshot(png: Data)
    case simulatorDriven(SimulatorDriveResult)

    /// A reply from a newer build.
    case unknown(String)

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(decoder)
        switch c.type {
        case "hello": self = .hello(try c("hello"))
        case "versionUnsupported": self = .versionUnsupported(supported: try c("supported"))
        case "agentModelCatalog": self = .agentModelCatalog(try c("catalog"))
        case "agentUsageLimits": self = .agentUsageLimits(try c("limits"))
        case "agentAttachment": self = .agentAttachment(try c("attachment"))
        case "agentCheckpoint": self = .agentCheckpoint(try c("checkpoint"))
        case "agentChat": self = .agentChat(try c("snapshot"))
        case "agentConversation": self = .agentConversation(try c("reply"))
        case "agentComposerContext": self = .agentComposerContext(try c("context"))
        case "agentHistory": self = .agentHistory(try c("history"))
        case "pong": self = .pong
        case "error": self = .error(try c("error"))
        case "sessions": self = .sessions(try c("sessions"))
        case "sessionCreated": self = .sessionCreated(try c("session"))
        case "attached": self = .attached(snapshot: try c("snapshot"), process: try c("process"))
        case "detached": self = .detached
        case "sessionEnded": self = .sessionEnded
        case "sessionClosed": self = .sessionClosed
        case "sessionDiscarded": self = .sessionDiscarded
        case "creationCancelled": self = .creationCancelled
        case "savedScreen": self = .savedScreen(try c("screen"))
        case "historyPage": self = .historyPage(try c("page"))
        case "searchPage": self = .searchPage(try c("page"))
        case "screenCleared": self = .screenCleared
        case "terminalColorsSet": self = .terminalColorsSet
        case "sessionReferencesSynced": self = .sessionReferencesSynced
        case "clientIdentified": self = .clientIdentified(try c("client"))
        case "inputWritten": self = .inputWritten
        case "agentStateReported": self = .agentStateReported
        case "catalog": self = .catalog(try c("page"))
        case "repositoryMutated": self = .repositoryMutated(revision: try c("revision"))
        case "tabs": self = .tabs(try c("tabs"))
        case "tabsMutated": self = .tabsMutated(revision: try c("revision"))
        case "repositorySessions": self = .repositorySessions(try c("page"))
        case "folders": self = .folders(try c("names"))
        case "serverSettings": self = .serverSettings(try c("settings"))
        case "serverSettingsWritten": self = .serverSettingsWritten
        case "infrastructureDescribed": self = .infrastructureDescribed
        case "agentProviders": self = .agentProviders(try c("state"))
        case "agentProviderHealth": self = .agentProviderHealth(try c("health"))
        case "serverStopping": self = .serverStopping
        case "serverBusy": self = .serverBusy
        case "serverRestarting": self = .serverRestarting
        case "serverWorking": self = .serverWorking(try c("work"))
        case "git": self = .git(try c("reply"))
        case "files": self = .files(try c("reply"))
        case "exec": self = .exec(try c("result"))
        case "execCancelled": self = .execCancelled
        case "uploaded": self = .uploaded(try c("path"))
        case "activity": self = .activity(try c("snapshot"))
        case "activityAcknowledged": self = .activityAcknowledged
        case "pushRegistered": self = .pushRegistered
        case "automation": self = .automation(try c("reply"))
        case "project": self = .project(try c("reply"))
        case "activityClaimed": self = .activityClaimed(try c("events"))
        case "authenticated": self = .authenticated
        case "paired": self = .paired(try c("paired"))
        case "remoteAccess": self = .remoteAccess(try c("state"))
        case "pairing": self = .pairing(try c("offer"))
        case "tunnelOpened": self = .tunnelOpened(channel: try c("channel"))
        case "tunnelFailed": self = .tunnelFailed(try c("failure"))
        case "tunnelClosed": self = .tunnelClosed
        case "simulators": self = .simulators(try c("simulators"))
        case "simulatorSettings": self = .simulatorSettings(try c("settings"))
        case "simulatorAttached": self = .simulatorAttached(try c("stream"))
        case "simulatorDetached": self = .simulatorDetached
        case "simulatorScreenshot": self = .simulatorScreenshot(png: try c("png"))
        case "simulatorDriven": self = .simulatorDriven(try c("result"))
        default: self = .unknown(c.type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .hello(let hello):
            var c = try TaggedEncoding(encoder, "hello")
            try c(hello, "hello")
        case .versionUnsupported(let supported):
            var c = try TaggedEncoding(encoder, "versionUnsupported")
            try c(supported, "supported")
        case .agentModelCatalog(let catalog):
            var c = try TaggedEncoding(encoder, "agentModelCatalog")
            try c(catalog, "catalog")
        case .agentUsageLimits(let limits):
            var c = try TaggedEncoding(encoder, "agentUsageLimits")
            try c(limits, "limits")
        case .agentAttachment(let attachment):
            var c = try TaggedEncoding(encoder, "agentAttachment")
            try c(attachment, "attachment")
        case .agentCheckpoint(let checkpoint):
            var c = try TaggedEncoding(encoder, "agentCheckpoint")
            try c(checkpoint, "checkpoint")
        case .agentChat(let snapshot):
            var c = try TaggedEncoding(encoder, "agentChat")
            try c(snapshot, "snapshot")
        case .agentConversation(let reply):
            var c = try TaggedEncoding(encoder, "agentConversation")
            try c(reply, "reply")
        case .agentComposerContext(let context):
            var c = try TaggedEncoding(encoder, "agentComposerContext")
            try c(context, "context")
        case .agentHistory(let history):
            var c = try TaggedEncoding(encoder, "agentHistory")
            try c(history, "history")
        case .pong: try TaggedEncoding(encoder, "pong")
        case .error(let error):
            var c = try TaggedEncoding(encoder, "error")
            try c(error, "error")
        case .sessions(let sessions):
            var c = try TaggedEncoding(encoder, "sessions")
            try c(sessions, "sessions")
        case .sessionCreated(let session):
            var c = try TaggedEncoding(encoder, "sessionCreated")
            try c(session, "session")
        case .attached(let snapshot, let process):
            var c = try TaggedEncoding(encoder, "attached")
            try c(snapshot, "snapshot")
            try c(process, "process")
        case .detached: try TaggedEncoding(encoder, "detached")
        case .sessionEnded: try TaggedEncoding(encoder, "sessionEnded")
        case .sessionClosed: try TaggedEncoding(encoder, "sessionClosed")
        case .sessionDiscarded: try TaggedEncoding(encoder, "sessionDiscarded")
        case .creationCancelled: try TaggedEncoding(encoder, "creationCancelled")
        case .savedScreen(let screen):
            var c = try TaggedEncoding(encoder, "savedScreen")
            try c(screen, "screen")
        case .historyPage(let page):
            var c = try TaggedEncoding(encoder, "historyPage")
            try c(page, "page")
        case .searchPage(let page):
            var c = try TaggedEncoding(encoder, "searchPage")
            try c(page, "page")
        case .screenCleared: try TaggedEncoding(encoder, "screenCleared")
        case .terminalColorsSet: try TaggedEncoding(encoder, "terminalColorsSet")
        case .sessionReferencesSynced: try TaggedEncoding(encoder, "sessionReferencesSynced")
        case .clientIdentified(let client):
            var c = try TaggedEncoding(encoder, "clientIdentified")
            try c(client, "client")
        case .inputWritten: try TaggedEncoding(encoder, "inputWritten")
        case .agentStateReported: try TaggedEncoding(encoder, "agentStateReported")
        case .catalog(let page):
            var c = try TaggedEncoding(encoder, "catalog")
            try c(page, "page")
        case .repositoryMutated(let revision):
            var c = try TaggedEncoding(encoder, "repositoryMutated")
            try c(revision, "revision")
        case .tabs(let tabs):
            var c = try TaggedEncoding(encoder, "tabs")
            try c(tabs, "tabs")
        case .tabsMutated(let revision):
            var c = try TaggedEncoding(encoder, "tabsMutated")
            try c(revision, "revision")
        case .repositorySessions(let page):
            var c = try TaggedEncoding(encoder, "repositorySessions")
            try c(page, "page")
        case .folders(let names):
            var c = try TaggedEncoding(encoder, "folders")
            try c(names, "names")
        case .serverSettings(let settings):
            var c = try TaggedEncoding(encoder, "serverSettings")
            try c(settings, "settings")
        case .serverSettingsWritten: try TaggedEncoding(encoder, "serverSettingsWritten")
        case .infrastructureDescribed: try TaggedEncoding(encoder, "infrastructureDescribed")
        case .agentProviders(let state):
            var c = try TaggedEncoding(encoder, "agentProviders")
            try c(state, "state")
        case .agentProviderHealth(let health):
            var c = try TaggedEncoding(encoder, "agentProviderHealth")
            try c(health, "health")
        case .serverStopping: try TaggedEncoding(encoder, "serverStopping")
        case .serverBusy: try TaggedEncoding(encoder, "serverBusy")
        case .serverRestarting: try TaggedEncoding(encoder, "serverRestarting")
        case .serverWorking(let work):
            var c = try TaggedEncoding(encoder, "serverWorking")
            try c(work, "work")
        case .git(let reply):
            var c = try TaggedEncoding(encoder, "git")
            try c(reply, "reply")
        case .files(let reply):
            var c = try TaggedEncoding(encoder, "files")
            try c(reply, "reply")
        case .exec(let result):
            var c = try TaggedEncoding(encoder, "exec")
            try c(result, "result")
        case .execCancelled: try TaggedEncoding(encoder, "execCancelled")
        case .uploaded(let path):
            var c = try TaggedEncoding(encoder, "uploaded")
            try c(path, "path")
        case .activity(let snapshot):
            var c = try TaggedEncoding(encoder, "activity")
            try c(snapshot, "snapshot")
        case .activityAcknowledged: try TaggedEncoding(encoder, "activityAcknowledged")
        case .pushRegistered: try TaggedEncoding(encoder, "pushRegistered")
        case .automation(let reply):
            var c = try TaggedEncoding(encoder, "automation")
            try c(reply, "reply")
        case .project(let reply):
            var c = try TaggedEncoding(encoder, "project")
            try c(reply, "reply")
        case .activityClaimed(let events):
            var c = try TaggedEncoding(encoder, "activityClaimed")
            try c(events, "events")
        case .authenticated: try TaggedEncoding(encoder, "authenticated")
        case .paired(let paired):
            var c = try TaggedEncoding(encoder, "paired")
            try c(paired, "paired")
        case .remoteAccess(let state):
            var c = try TaggedEncoding(encoder, "remoteAccess")
            try c(state, "state")
        case .pairing(let offer):
            var c = try TaggedEncoding(encoder, "pairing")
            try c(offer, "offer")
        case .tunnelOpened(let channel):
            var c = try TaggedEncoding(encoder, "tunnelOpened")
            try c(channel, "channel")
        case .tunnelFailed(let failure):
            var c = try TaggedEncoding(encoder, "tunnelFailed")
            try c(failure, "failure")
        case .tunnelClosed: try TaggedEncoding(encoder, "tunnelClosed")
        case .simulators(let simulators):
            var c = try TaggedEncoding(encoder, "simulators")
            try c(simulators, "simulators")
        case .simulatorSettings(let settings):
            var c = try TaggedEncoding(encoder, "simulatorSettings")
            try c(settings, "settings")
        case .simulatorAttached(let stream):
            var c = try TaggedEncoding(encoder, "simulatorAttached")
            try c(stream, "stream")
        case .simulatorDetached: try TaggedEncoding(encoder, "simulatorDetached")
        case .simulatorScreenshot(let png):
            var c = try TaggedEncoding(encoder, "simulatorScreenshot")
            try c(png, "png")
        case .simulatorDriven(let result):
            var c = try TaggedEncoding(encoder, "simulatorDriven")
            try c(result, "result")
        case .unknown(let type): try TaggedEncoding(encoder, type)
        }
    }
}

// MARK: - Events

/// Something the server tells every client on the control channel.
public enum EventBody: Hashable, Codable, Sendable {
    case agentChatChanged(session: SessionId, revision: UInt64)
    /// Shared state reached `revision`; read it again.
    case changed(topic: Topic, revision: UInt64)
    case sessionMetadata(session: SessionId, metadata: SessionMetadata)
    case progress(session: SessionId, progress: SessionProgress)
    case sessionEnded(session: SessionId, reason: ExitReason)
    case gitChanged(repository: RepositoryId)
    /// A repository's default-branch `open` or `close` commands failed; the
    /// message names the repository and says what failed.
    case branchCommandsFailed(repository: RepositoryId, message: String)
    case filesChanged(repository: RepositoryId, changes: FileChanges)
    /// The server is about to restart; reconnect.
    case serverRestarting
    /// The connection is closing because of this error.
    case fatal(ErrorReply)
    case unknown(String)

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(decoder)
        switch c.type {
        case "changed": self = .changed(topic: try c("topic"), revision: try c("revision"))
        case "agentChatChanged": self = .agentChatChanged(session: try c("session"), revision: try c("revision"))
        case "sessionMetadata": self = .sessionMetadata(session: try c("session"), metadata: try c("metadata"))
        case "progress": self = .progress(session: try c("session"), progress: try c("progress"))
        case "sessionEnded": self = .sessionEnded(session: try c("session"), reason: try c("reason"))
        case "gitChanged": self = .gitChanged(repository: try c("repository"))
        case "branchCommandsFailed": self = .branchCommandsFailed(repository: try c("repository"), message: try c("message"))
        case "filesChanged": self = .filesChanged(repository: try c("repository"), changes: try c("changes"))
        case "serverRestarting": self = .serverRestarting
        case "fatal": self = .fatal(try c("error"))
        default: self = .unknown(c.type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .changed(let topic, let revision):
            var c = try TaggedEncoding(encoder, "changed")
            try c(topic, "topic")
            try c(revision, "revision")
        case .agentChatChanged(let session, let revision):
            var c = try TaggedEncoding(encoder, "agentChatChanged")
            try c(session, "session")
            try c(revision, "revision")
        case .sessionMetadata(let session, let metadata):
            var c = try TaggedEncoding(encoder, "sessionMetadata")
            try c(session, "session")
            try c(metadata, "metadata")
        case .progress(let session, let progress):
            var c = try TaggedEncoding(encoder, "progress")
            try c(session, "session")
            try c(progress, "progress")
        case .sessionEnded(let session, let reason):
            var c = try TaggedEncoding(encoder, "sessionEnded")
            try c(session, "session")
            try c(reason, "reason")
        case .gitChanged(let repository):
            var c = try TaggedEncoding(encoder, "gitChanged")
            try c(repository, "repository")
        case .branchCommandsFailed(let repository, let message):
            var c = try TaggedEncoding(encoder, "branchCommandsFailed")
            try c(repository, "repository")
            try c(message, "message")
        case .filesChanged(let repository, let changes):
            var c = try TaggedEncoding(encoder, "filesChanged")
            try c(repository, "repository")
            try c(changes, "changes")
        case .serverRestarting: try TaggedEncoding(encoder, "serverRestarting")
        case .fatal(let error):
            var c = try TaggedEncoding(encoder, "fatal")
            try c(error, "error")
        case .unknown(let type): try TaggedEncoding(encoder, type)
        }
    }
}
