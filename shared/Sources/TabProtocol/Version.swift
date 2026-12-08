import Foundation

/// The protocol's version. It changes only for a breaking change; additive
/// fields and cases keep it.
public struct ProtocolVersion: RawRepresentable, Hashable, Comparable, Codable, Sendable, CustomStringConvertible {
    public var rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }
    public init(_ value: UInt16) { self.rawValue = value }
    public var description: String { String(rawValue) }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public static let v1 = ProtocolVersion(1)
    /// The version this build speaks.
    public static let current = v1
    /// Every version this build speaks.
    public static let supported: [ProtocolVersion] = [current]

    /// The newest version both sides speak, if any.
    public static func negotiate(_ peer: [ProtocolVersion]) -> ProtocolVersion? {
        supported.filter(peer.contains).max()
    }
}

/// Something a server can do that a client checks before offering it. Add
/// one only when a client must change its UI for servers without it; names
/// are permanent.
public struct Feature: RawRepresentable, Hashable, Codable, Sendable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// Server-side key encoding, paste framing, focus reports and screen clearing.
    public static let terminalInput = Feature(rawValue: "terminalInput")
    /// New sessions start with the environment their request names.
    public static let sessionEnvironment = Feature(rawValue: "sessionEnvironment")
    /// File list and content search on the server.
    public static let fileSearch = Feature(rawValue: "fileSearch")

    /// Bounded, revision-checked file chunks for conversation audio/video.
    public static let fileByteRanges = Feature(rawValue: "fileByteRanges")

    /// Read-only metadata for an in-message GitHub pull-request card.
    public static let pullRequestPreview = Feature(rawValue: "pullRequestPreview")

    /// Existing file writes may safely create missing workspace parent directories.
    public static let fileWriteParents = Feature(rawValue: "fileWriteParents")

    /// Agents' hooks report their state with `reportAgentState`.
    public static let agentStateReports = Feature(rawValue: "agentStateReports")

    /// TCP tunnels to the server's network, for remote browser panes.
    public static let tunnels = Feature(rawValue: "tunnels")

    /// The server lists, controls and streams its simulators and emulators.
    public static let simulators = Feature(rawValue: "simulators")

    /// File requests and watches may name an absolute `root` folder.
    public static let fileRoots = Feature(rawValue: "fileRoots")

    /// Tab changes may place a pane along a whole tab edge with `positionPane`.
    public static let panePositioning = Feature(rawValue: "panePositioning")

    /// Git requests may ask for `graph`: every branch's commits in date order.
    public static let gitGraph = Feature(rawValue: "gitGraph")

    /// Agent conversations record the agent that started them (`AgentChatSnapshot.parent`
    /// and `AgentActivity.parent`), never get more access than it, take `AgentStartOptions`,
    /// stop with their parent (`AgentChatRequest.stop`), and report back to it.
    public static let agentLineage = Feature(rawValue: "agentLineage")

    /// `restartServerKeepingTerminals`: the server restarts only when no work runs, if asked,
    /// and the next server reopens every terminal in its pane, in its folder with its output.
    public static let restartKeepingTerminals = Feature(rawValue: "restartKeepingTerminals")

    /// Paired phones may `registerPush`, and the server pushes their notifications
    /// through APNs when it has push credentials.
    public static let mobilePush = Feature(rawValue: "mobilePush")

    /// Git requests may ask the server's coding agent to `draftCommitMessage` and `draftPullRequest`.
    public static let gitDrafts = Feature(rawValue: "gitDrafts")

    /// `automation` requests: prompts the server sends to new agents on a schedule.
    public static let automations = Feature(rawValue: "automations")

    /// Conversations take `setNativePermissionMode`: a provider's own permission mode,
    /// such as Claude Code's Accept edits, beside the access mode.
    public static let agentNativePermissionModes = Feature(rawValue: "agentNativePermissionModes")

    /// Conversations take `stopTask`, which stops one background task or agent.
    public static let agentTaskStop = Feature(rawValue: "agentTaskStop")

    /// The server sends `changed(topic: .agentProviders)` when its coding agents or their
    /// checks change, so clients read them again instead of asking on a timer.
    public static let agentProviderEvents = Feature(rawValue: "agentProviderEvents")

    /// The server keeps coordinated projects (`ProjectKind.coordinated`), answers
    /// `RequestBody.coordinatedProject` and sends `changed(topic: .coordinatedProjects)`.
    public static let coordinatedProjects = Feature(rawValue: "coordinatedProjects")

    /// Features this build's server supports.
    public static let all: [Feature] = [.terminalInput, .sessionEnvironment, .fileSearch, .fileByteRanges, .pullRequestPreview,
                                        .fileWriteParents, .agentStateReports, .tunnels, .simulators, .fileRoots,
                                        .panePositioning, .gitGraph, .agentLineage, .restartKeepingTerminals,
                                        .mobilePush, .gitDrafts, .automations, .agentNativePermissionModes, .agentTaskStop,
                                        .agentProviderEvents, .coordinatedProjects]
}

/// What kind of program a client is.
public enum ClientKind: OpenEnum {
    case desktop
    case cli
    case mobile
    case unknown(String)

    public static let knownCases: [ClientKind] = [.desktop, .cli, .mobile]

    public var rawValue: String {
        switch self {
        case .desktop: "desktop"
        case .cli: "cli"
        case .mobile: "mobile"
        case .unknown(let value): value
        }
    }

    /// A label for people, such as in a session's owner.
    public var displayName: String {
        switch self {
        case .desktop: "Desktop"
        case .cli: "CLI"
        case .mobile: "Mobile"
        case .unknown: "Other"
        }
    }
}

/// Size limits shared by both sides. Validation rejects anything larger.
public enum Limits {
    /// The largest frame payload, unless a connection sets a smaller one.
    public static let maxFrame = 16 * 1024 * 1024
    public static let maxCols: UInt16 = 4096
    public static let maxRows: UInt16 = 1024
    public static let maxLinkSpans = 1024
    public static let maxLinkURI = 2048
    /// The most an OSC 52 clipboard write carries.
    public static let maxClipboardText = 1024 * 1024
    /// The most one input write carries.
    public static let maxInput = 1024 * 1024
    public static let maxPathBytes = 4096
    public static let maxGraphicsBytes = 8 * 1024 * 1024
    public static let maxGraphicsPlacements = 1024
    public static let catalogPageSize = 128
    public static let maxProjects = 4096
    /// The most tabs a server keeps, across its projects.
    public static let maxTabs = 1024
    public static let maxPanesPerTab = 64
    public static let maxHistoryPage = 500
    public static let maxAttachHistory = 200
    public static let maxSearchQuery = 256
    public static let maxSearchScannedRows: UInt64 = 2000
    public static let maxSessionReferences = 16_384
    public static let activityHistoryLimit = 200
    /// The most a terminal notification's title or text keeps, in bytes.
    public static let maxNotificationText = 1024
    public static let maxFileBytes = 5 * 1024 * 1024
    public static let maxFileEntries = 16_384
    public static let maxFilePathBytes = 2 * 1024 * 1024
    public static let maxFileChanges = 256
    public static let maxFileSearchResults = 100_000
    /// Content search matches kept per file.
    public static let maxMatchesPerFile = 200
    public static let maxExecOutput = 4 * 1024 * 1024
    public static let maxExecTimeoutMs: UInt32 = 300_000
    public static let maxUploadChunk = 1024 * 1024
    public static let maxUploadBytes: UInt64 = 100 * 1024 * 1024
    public static let maxUploadName = 1024
    public static let maxEnvironmentVariables = 128
    public static let maxEnvironmentBytes = 64 * 1024
    public static let maxDevices = 64
    /// The most tunnels one connection keeps open.
    public static let maxTunnelsPerConnection = 256
    /// The most one `stream` frame carries.
    public static let maxStreamChunk = 64 * 1024
    /// The bytes each direction of a tunnel may send before the reader grants credit.
    public static let tunnelWindow: UInt32 = 512 * 1024
    public static let maxTunnelHost = 255
    /// The most input one simulator message carries.
    public static let maxSimulatorInput = 1024
    /// The most simulators a listing returns.
    public static let maxSimulatorList = 1024
    public static let maxDeviceName = 64
    public static let maxPairingHosts = 8
    public static let defaultRemotePort: UInt16 = 7419
    public static let maxHistoryBudgetBytes: UInt64 = 64 * 1024 * 1024 * 1024
}

/// Update metadata, stable across protocol versions.
public struct BuildInfo: Hashable, Codable, Sendable {
    /// Frozen metadata for updaters predating protocol negotiation.
    public static let compatibility: UInt64 = 21
    /// The app version, e.g. `1.4.0`.
    public var version: String
    /// Protocol versions this build speaks.
    public var protocolVersions: [ProtocolVersion]

    public init(version: String, protocolVersions: [ProtocolVersion] = ProtocolVersion.supported) {
        self.version = version
        self.protocolVersions = protocolVersions
    }

    private enum CodingKeys: String, CodingKey {
        case version, compatibility, `protocol`, protocolVersions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(String.self, forKey: .version)
        protocolVersions = try container.decodeIfPresent([ProtocolVersion].self, forKey: .protocol)
            ?? container.decodeIfPresent([ProtocolVersion].self, forKey: .protocolVersions) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(Self.compatibility, forKey: .compatibility)
        try container.encode(protocolVersions, forKey: .protocol)
    }

    /// Whether this build and `other` share a protocol version, so they can talk.
    public func sharesProtocol(with other: BuildInfo) -> Bool {
        protocolVersions.contains(where: other.protocolVersions.contains)
    }
}

/// Identifies the running server process, rather than the binary installed on disk.
public struct ServerInfo: Hashable, Codable, Sendable {
    public var build: BuildInfo
    /// Differs for every start of the server.
    public var instance: UInt64
    public var server: ServerId
    /// The previous server of this profile stopped without ending its
    /// sessions, such as in a crash; older servers leave it out.
    public var previousStopUnclean: Bool?
    /// The computer the server runs on; older servers leave it out.
    public var machine: MachineInfo?

    public init(build: BuildInfo, instance: UInt64, server: ServerId, previousStopUnclean: Bool? = nil,
                machine: MachineInfo? = nil) {
        self.build = build
        self.instance = instance
        self.server = server
        self.previousStopUnclean = previousStopUnclean
        self.machine = machine
    }
}
