import Foundation
import TabClient
import TabCore
import TabProtocol

/// The server requests the app makes, as `ServerClient` provides them. The
/// model talks to this protocol so tests can stand in a fake server.
public protocol ServerAPI: AnyObject, Sendable {
    /// The server build and identity from the handshake.
    var server: ServerInfo { get }
    /// Control-channel events; finishes after `disconnected`.
    var events: AsyncStream<ClientEvent> { get }
    /// Terminal panes attach through this.
    var terminalBackend: TerminalBackend { get }
    func close()
    func answers(within timeout: TimeInterval) async -> Bool

    func sessions() async throws -> [SessionInfo]
    func agentAttachment(_ request: AgentAttachmentRequest) async throws -> AgentAttachmentReply
    func agentCheckpoint(_ request: AgentCheckpointRequest) async throws -> AgentCheckpointReply
    func agentChat(_ request: AgentChatRequest) async throws -> AgentChatSnapshot
    func agentConversation(_ request: AgentConversationRequest) async throws -> AgentConversationReply
    func agentComposerContext(_ request: AgentComposerContextRequest) async throws -> AgentComposerContextReply
    func agentModelCatalog(_ request: AgentModelCatalogRequest) async throws -> AgentModelCatalogReply
    func agentUsageLimits(_ request: AgentUsageLimitsRequest) async throws -> AgentUsageLimitsReply
    func agentProviders() async throws -> AgentProvidersState
    func writeAgentProviders(_ settings: AgentProviderSettings) async throws -> AgentProvidersState
    func checkAgentProviders() async throws -> AgentProvidersState
    func maintainAgentProvider(_ id: String, action: AgentProviderMaintenance.Action) async throws -> AgentProvidersState
    func probeAgentProvider(_ provider: AgentProviderConfig) async throws -> AgentProviderHealth
    func agentHistory(_ request: AgentHistoryRequest) async throws -> AgentHistoryReply
    func importAgentHistory(_ request: AgentHistoryImport) async throws -> AgentChatSnapshot
    func createSession(_ session: CreateSession) async throws -> SessionInfo
    func closeSession(_ session: SessionId, operation: OperationId) async throws
    func endSession(_ session: SessionId) async throws
    func cancelCreation(_ operation: OperationId) async throws
    func writeInput(session: SessionId, bytes: Data) async throws
    func syncSessionReferences(owner: OperationId?, revision: UInt64, sessions: [SessionId]) async throws
    func availableRepositorySessions(_ repository: RepositoryId) async throws -> [RepositorySession]

    func catalog() async throws -> CatalogPage
    func mutateRepository(_ intent: RepositoryIntent) async throws -> UInt64
    func tabs() async throws -> TabsSnapshot
    func mutateTabs(_ intent: TabIntent) async throws -> UInt64
    func listFolders(_ path: ServerPath) async throws -> [ServerPath]
    /// Creates, reads or changes a project.
    func project(_ request: ProjectRequest) async throws -> ProjectReply
    /// Sends `bytes` as a file kept with `session` on the server, and returns its path there.
    func upload(session: SessionId, name: String, bytes: Data) async throws -> ServerPath

    func activity() async throws -> ActivitySnapshot
    func acknowledgeActivity(_ events: [UInt64]) async throws
    func claimActivity(_ events: [UInt64]) async throws -> [UInt64]

    func git(_ request: GitRequest) async throws -> GitReply
    func files(_ request: FilesRequest) async throws -> FilesReply

    func serverSettings() async throws -> ServerSettingsDoc
    func writeServerSettings(_ settings: ServerSettingsDoc) async throws
    func describeInfrastructure(_ infrastructure: Infrastructure) async throws
    func stopServer(force: Bool) async throws -> Bool
    func stopServerIfIdle() async throws -> Bool
    func restartServer() async throws
    /// Restarts keeping every terminal in its pane; with `onlyWhenIdle`,
    /// returns the work that keeps it running instead. See `ServerClient`.
    func restartServerKeepingTerminals(onlyWhenIdle: Bool) async throws -> ServerWork?
    func remoteAccess() async throws -> RemoteAccessState
    func writeRemoteAccess(_ settings: RemoteAccessSettings) async throws -> RemoteAccessState
    func startPairing(hosts: [String]) async throws -> PairingOffer
    func cancelPairing() async throws -> RemoteAccessState
    func revokeDevice(_ device: DeviceId) async throws -> RemoteAccessState

    /// Connects to `host:port` on the server's network.
    func openTunnel(host: String, port: UInt16) async throws -> Tunnel
    func listSimulators() async throws -> [SimulatorInfo]
    func simulatorAction(_ action: SimulatorAction, on simulator: SimulatorRef) async throws -> SimulatorSettings
    func simulatorScreenshot(_ simulator: SimulatorRef) async throws -> Data
    func attachSimulator(_ request: AttachSimulator) async throws -> SimulatorAttachment
    func detachSimulator(channel: ChannelId) async throws
    func sendSimulatorInput(channel: ChannelId, _ input: [SimulatorInput]) throws
    func requestKeyframe(channel: ChannelId) throws
    /// Acknowledges a drawn frame on a terminal or simulator channel.
    func ack(channel: ChannelId, seq: UInt64) throws
}

extension ServerClient: ServerAPI {
    public var terminalBackend: TerminalBackend { self }
}

extension ServerAPI {
    public func answers(within timeout: TimeInterval) async -> Bool { true }
    public func describeInfrastructure(_ infrastructure: Infrastructure) async throws {}

    public func agentAttachment(_ request: AgentAttachmentRequest) async throws -> AgentAttachmentReply {
        throw ModelError("Conversation attachment previews are unsupported by this server.")
    }

    public func agentCheckpoint(_ request: AgentCheckpointRequest) async throws -> AgentCheckpointReply {
        throw ModelError("Turn diffs are unsupported by this server.")
    }

    public func agentConversation(_ request: AgentConversationRequest) async throws -> AgentConversationReply {
        throw ClientError.server(ErrorReply(code: .unsupported, message: "This server doesn't answer this request."))
    }

    public func agentModelCatalog(_ request: AgentModelCatalogRequest) async throws -> AgentModelCatalogReply {
        throw ModelError("Model discovery is unsupported by this server.")
    }

    public func agentUsageLimits(_ request: AgentUsageLimitsRequest) async throws -> AgentUsageLimitsReply {
        throw ClientError.server(ErrorReply(code: .unsupported, message: "This server doesn't report usage limits."))
    }

    public func agentProviders() async throws -> AgentProvidersState {
        throw ClientError.server(ErrorReply(code: .unsupported, message: "This server keeps no agent providers."))
    }

    public func writeAgentProviders(_ settings: AgentProviderSettings) async throws -> AgentProvidersState {
        try await agentProviders()
    }

    public func checkAgentProviders() async throws -> AgentProvidersState {
        try await agentProviders()
    }

    public func maintainAgentProvider(_ id: String, action: AgentProviderMaintenance.Action) async throws -> AgentProvidersState {
        try await agentProviders()
    }

    public func probeAgentProvider(_ provider: AgentProviderConfig) async throws -> AgentProviderHealth {
        throw ClientError.server(ErrorReply(code: .unsupported, message: "This server doesn't check providers."))
    }

    public func agentComposerContext(_ request: AgentComposerContextRequest) async throws -> AgentComposerContextReply {
        throw ModelError("Composer skill discovery is unsupported by this server.")
    }

    public func agentChat(_ request: AgentChatRequest) async throws -> AgentChatSnapshot {
        throw ModelError("Agent chat is unsupported by this server.")
    }

    public func agentHistory(_ request: AgentHistoryRequest) async throws -> AgentHistoryReply {
        throw ModelError("Past conversations are unsupported by this server.")
    }

    public func importAgentHistory(_ request: AgentHistoryImport) async throws -> AgentChatSnapshot {
        throw ModelError("Past conversations are unsupported by this server.")
    }

    public func project(_ request: ProjectRequest) async throws -> ProjectReply {
        throw ClientError.server(ErrorReply(code: .unsupported, message: "This server keeps no projects."))
    }

    public func upload(session: SessionId, name: String, bytes: Data) async throws -> ServerPath {
        throw ClientError.server(ErrorReply(code: .unsupported, message: "This server can't take uploads."))
    }

    public func openTunnel(host: String, port: UInt16) async throws -> Tunnel {
        throw ModelError("This server can't open connections for the browser.")
    }

    public func listSimulators() async throws -> [SimulatorInfo] { [] }

    public func simulatorAction(_ action: SimulatorAction, on simulator: SimulatorRef) async throws -> SimulatorSettings {
        throw ModelError("This server doesn't show simulators.")
    }

    public func simulatorScreenshot(_ simulator: SimulatorRef) async throws -> Data {
        throw ModelError("This server doesn't show simulators.")
    }

    public func attachSimulator(_ request: AttachSimulator) async throws -> SimulatorAttachment {
        throw ModelError("This server doesn't show simulators.")
    }

    public func detachSimulator(channel: ChannelId) async throws {}
    public func sendSimulatorInput(channel: ChannelId, _ input: [SimulatorInput]) throws {}
    public func requestKeyframe(channel: ChannelId) throws {}
    public func ack(channel: ChannelId, seq: UInt64) throws {}

    /// Fetches one bounded revision-checked chunk for conversation audio/video.
    public func readFileRange(_ repository: RepositoryId, path: ServerPath, offset: UInt64, length: UInt32,
                              expectedRevision: String? = nil) async throws -> FileByteRange {
        let reply = try await files(FilesRequest(repository: repository, action: .readRange(path: path, offset: offset, length: length, expectedRevision: expectedRevision)))
        guard case .byteRange(let range) = reply else { throw ModelError("The server returned an invalid media byte range.") }
        return range
    }

    /// Every file of `repository`, for Go to File and the root search.
    public func searchFiles(_ repository: RepositoryId, limit: UInt32 = 50_000) async throws -> FileList {
        let reply = try await files(FilesRequest(repository: repository, action: .searchFiles(limit: limit)))
        guard case .fileList(let list) = reply else { throw ClientError.unexpectedReply("files") }
        return list
    }

    /// Find in Files.
    public func searchContent(_ repository: RepositoryId, _ query: ContentSearchQuery) async throws -> ContentSearchResult {
        let reply = try await files(FilesRequest(repository: repository, action: .searchContent(query)))
        guard case .searchResults(let result) = reply else { throw ClientError.unexpectedReply("files") }
        return result
    }

    public func gitSummary(_ repository: RepositoryId) async throws -> GitSummary? {
        let reply = try await git(GitRequest(repository: repository, action: .summary))
        guard case .summary(let summary) = reply else { throw ClientError.unexpectedReply("git") }
        return summary
    }

    public func gitBranches(_ repository: RepositoryId) async throws -> [GitBranch] {
        let reply = try await git(GitRequest(repository: repository, action: .branches))
        guard case .branches(let branches) = reply else { throw ClientError.unexpectedReply("git") }
        return branches
    }

    public func gitChanges(_ repository: RepositoryId) async throws -> [GitFile] {
        let reply = try await git(GitRequest(repository: repository, action: .changes))
        guard case .changes(let files) = reply else { throw ClientError.unexpectedReply("git") }
        return files
    }

    public func pullRequestNumber(_ repository: RepositoryId) async throws -> UInt64? {
        let reply = try await git(GitRequest(repository: repository, action: .pullRequest(.number)))
        guard case .pullRequestNumber(let number) = reply else { return nil }
        return number
    }
}

/// A failure the model reports, with its message.
public struct ModelError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

extension Error {
    /// The error as the app shows it.
    var message: String {
        if let error = self as? ClientError { return error.description }
        return (self as? LocalizedError)?.errorDescription ?? "\(self)"
    }

    /// The error as a client error, for retry decisions.
    var clientError: ClientError {
        if let error = self as? ClientError { return error }
        if self is CancellationError { return .disconnected }
        return .transport(message)
    }
}
