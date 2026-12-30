import Foundation

// Projects: a managed folder on the server with shared instructions, memory and
// context files, a coordinator agent conversation, and the threads it (or the person) starts.

/// What kind of task a project thread runs, so the server can pick a fitting provider, model and effort.
public enum ProjectModelProfile: String, Codable, Hashable, Sendable, CaseIterable {
    /// Quick lookups, triage and formatting.
    case fast
    /// General implementation and analysis.
    case balanced
    /// Complex reasoning, architecture and hard debugging.
    case deep
    /// Second opinion and verification, preferring another provider family when possible.
    case review

    public var title: String {
        switch self {
        case .fast: "Fast"
        case .balanced: "Balanced"
        case .deep: "Deep"
        case .review: "Review"
        }
    }
}

/// One provider, model and reasoning choice in a project routing list.
public struct ProjectModelTarget: Codable, Hashable, Sendable {
    public var provider: AgentChatProvider
    /// The server's `AgentProviderConfig` ID, when not its kind's built-in one.
    public var providerID: String?
    public var model: String?
    public var effort: AgentReasoningEffort?

    public init(provider: AgentChatProvider, providerID: String? = nil, model: String? = nil,
                effort: AgentReasoningEffort? = nil) {
        self.provider = provider
        self.providerID = providerID
        self.model = model
        self.effort = effort
    }

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(fields: decoder)
        provider = try c("provider")
        providerID = try c("providerID")
        model = try c("model")
        effort = try c("effort")
    }

    public func validate() throws(ErrorCode) {
        if let providerID {
            guard AgentProviderConfig.isValidID(providerID) else { throw .badRequest }
        }
        try ProjectConfig.validateToken(model)
        if let effort { try effort.validate() }
    }
}

/// How a project picks providers and models for threads and reacts to usage limits.
public struct ProjectModelRouting: Codable, Hashable, Sendable {
    public enum Mode: String, Codable, Hashable, Sendable, CaseIterable {
        /// New threads use the project's single default provider and model unless overridden.
        case fixed
        /// The server picks per thread from the project's provider pool, task profiles and live quota.
        case dynamic

        public var title: String {
            switch self {
            case .fixed: "Fixed"
            case .dynamic: "Dynamic"
            }
        }
    }

    public enum RateLimitPolicy: String, Codable, Hashable, Sendable, CaseIterable {
        /// Stop and wait for the user.
        case stop
        /// Schedule continuation once the usage window resets.
        case waitForReset
        /// Hand off immediately to another eligible provider/account; wait for reset only if all are exhausted.
        case failoverThenWait

        public var title: String {
            switch self {
            case .stop: "Stop"
            case .waitForReset: "Wait for reset"
            case .failoverThenWait: "Fail over, then wait"
            }
        }
    }

    public var mode: Mode
    /// Provider IDs this project may route to, in preference order; nil allows any enabled healthy provider.
    public var allowedProviders: [String]?
    /// Per-profile ordered target overrides, keyed by `ProjectModelProfile.rawValue`.
    public var profiles: [String: [ProjectModelTarget]]
    /// Profile used when `mode == .dynamic` and a thread names neither a profile nor a provider.
    public var defaultProfile: ProjectModelProfile
    /// Skip a provider whose active window usage is at or above this percentage (1...100) when another has room.
    public var softUsageThreshold: Int
    /// What happens when the coordinator or a thread hits a usage limit.
    public var rateLimitPolicy: RateLimitPolicy

    public static let defaultSoftUsageThreshold = 90

    public init(mode: Mode = .fixed, allowedProviders: [String]? = nil,
                profiles: [String: [ProjectModelTarget]] = [:],
                defaultProfile: ProjectModelProfile = .balanced,
                softUsageThreshold: Int = defaultSoftUsageThreshold,
                rateLimitPolicy: RateLimitPolicy = .stop) {
        self.mode = mode
        self.allowedProviders = allowedProviders
        self.profiles = profiles
        self.defaultProfile = defaultProfile
        self.softUsageThreshold = softUsageThreshold
        self.rateLimitPolicy = rateLimitPolicy
    }

    /// The default routing for newly created projects: dynamic selection across providers with automatic failover.
    public static let dynamicDefault = ProjectModelRouting(
        mode: .dynamic, allowedProviders: nil, profiles: [:], defaultProfile: .balanced,
        softUsageThreshold: defaultSoftUsageThreshold, rateLimitPolicy: .failoverThenWait)

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(fields: decoder)
        let rawMode: Mode? = try? c("mode")
        mode = rawMode ?? .fixed
        allowedProviders = try c("allowedProviders")
        profiles = (try? c("profiles")) ?? [:]
        let rawProfile: ProjectModelProfile? = try? c("defaultProfile")
        defaultProfile = rawProfile ?? .balanced
        let rawThreshold: Int? = try c("softUsageThreshold")
        softUsageThreshold = rawThreshold ?? Self.defaultSoftUsageThreshold
        let rawPolicy: RateLimitPolicy? = try? c("rateLimitPolicy")
        rateLimitPolicy = rawPolicy ?? .stop
    }

    public func validate() throws(ErrorCode) {
        if let allowedProviders {
            guard allowedProviders.count <= 64,
                  allowedProviders.allSatisfy(AgentProviderConfig.isValidID) else { throw .badRequest }
        }
        guard profiles.count <= 16 else { throw .badRequest }
        for (key, targets) in profiles {
            try ProjectConfig.validateToken(key)
            guard !key.isEmpty, targets.count <= 16 else { throw .badRequest }
            for target in targets { try target.validate() }
        }
        guard (1...100).contains(softUsageThreshold) else { throw .badRequest }
    }
}

/// When a project thread group notifies its parent.
public enum ProjectThreadNotify: String, Codable, Hashable, Sendable, CaseIterable {
    /// Report as each thread finishes (coalesced when multiple reports wait in the inbox).
    case onEach
    /// Hold completion reports for the group until every thread in it settles, then send one digest.
    case onAllDone
    /// Hold completions until all settle, but wake early if any thread fails or needs user input.
    case onFailureOrAllDone
}

/// A repository a project works in. The link is a reference: unlinking it or deleting the
/// project leaves the repository alone, and one repository may be linked to several projects.
public struct ProjectRepositoryLink: Codable, Hashable, Sendable {
    public var repository: RepositoryId
    /// What the repository is for in this project, told to the coordinator and threads.
    public var note: String?
    /// The branch lanes start from and merge into; nil for the branch the repository has checked out.
    public var baseBranch: String?

    public init(repository: RepositoryId, note: String? = nil, baseBranch: String? = nil) {
        self.repository = repository
        self.note = note
        self.baseBranch = baseBranch
    }

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(fields: decoder)
        repository = try c("repository")
        note = try c("note")
        baseBranch = try c("baseBranch")
    }

    /// Longest note, in UTF-8 bytes.
    public static let maxNote = 2_000

    public func validate() throws(ErrorCode) {
        if let note { try ProjectConfig.validateText(note, limit: Self.maxNote) }
        if let baseBranch { try ProjectLane.validateBranch(baseBranch) }
    }

    /// Throws `.badRequest` for too many links or one repository linked twice.
    static func validate(_ links: [ProjectRepositoryLink]) throws(ErrorCode) {
        guard links.count <= ProjectConfig.maxRepositories,
              Set(links.map(\.repository)).count == links.count else { throw .badRequest }
        for link in links { try link.validate() }
    }
}

/// One repository a thread works in: a Git worktree the project made for it, or a
/// repository or worktree the thread was pointed at as it is. A thread's lane is the set of
/// these, one per repository, all on the same branch name when the project made them.
public struct ProjectLane: Codable, Hashable, Sendable {
    /// The repository the worktree belongs to; for a thread working in place, the repository itself.
    public var repository: RepositoryId
    /// The catalog entry the thread works in: the worktree, or `repository` when in place.
    public var worktree: RepositoryId
    /// The worktree's name as the sidebar shows it.
    public var name: String
    public var directory: String
    /// The branch the thread commits to.
    public var branch: String?
    /// The branch it merges into.
    public var base: String?
    /// The project made this worktree, so it may remove it once its work is merged.
    public var owned: Bool

    public init(repository: RepositoryId, worktree: RepositoryId, name: String, directory: String,
                branch: String? = nil, base: String? = nil, owned: Bool = false) {
        self.repository = repository
        self.worktree = worktree
        self.name = name
        self.directory = directory
        self.branch = branch
        self.base = base
        self.owned = owned
    }

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(fields: decoder)
        repository = try c("repository")
        worktree = try c("worktree")
        name = try c("name")
        directory = try c("directory")
        branch = try c("branch")
        base = try c("base")
        owned = try c("owned")
    }

    /// Throws `.badRequest` unless `branch` could be a Git branch name: no spaces, control
    /// characters, `..`, leading dash or the characters Git refuses.
    public static func validateBranch(_ branch: String) throws(ErrorCode) {
        let refused: Set<Character> = [" ", "~", "^", ":", "?", "*", "[", "\\"]
        guard !branch.isEmpty, branch.utf8.count <= ProjectConfig.maxToken, !branch.hasPrefix("-"),
              !branch.hasPrefix("/"), !branch.hasSuffix("/"), !branch.hasSuffix(".lock"), !branch.contains(".."),
              !branch.contains("@{"), !branch.contains("//"), !Validation.hasControl(branch),
              !branch.contains(where: refused.contains) else { throw .badRequest }
    }
}

/// Where a lane's worktree stands against its base branch.
public struct ProjectLaneStatus: Codable, Hashable, Sendable {
    public var lane: ProjectLane
    /// The worktree's folder is still there.
    public var exists: Bool
    /// Commits on the lane's branch that its base doesn't have.
    public var ahead: Int
    /// Commits on the base that the lane's branch doesn't have.
    public var behind: Int
    /// Files the lane's commits change against the base.
    public var changedFiles: Int
    /// Files changed in the worktree and not committed.
    public var uncommitted: Int
    /// Everything the lane's branch holds is on its base.
    public var merged: Bool
    /// Commits the base lacks from the remote branch it follows, as last fetched.
    public var baseBehind: Int

    public init(lane: ProjectLane, exists: Bool, ahead: Int = 0, behind: Int = 0, changedFiles: Int = 0,
                uncommitted: Int = 0, merged: Bool = false, baseBehind: Int = 0) {
        self.lane = lane
        self.exists = exists
        self.ahead = ahead
        self.behind = behind
        self.changedFiles = changedFiles
        self.uncommitted = uncommitted
        self.merged = merged
        self.baseBehind = baseBehind
    }

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(fields: decoder)
        lane = try c("lane")
        exists = try c("exists")
        ahead = try c("ahead")
        behind = try c("behind")
        changedFiles = try c("changedFiles")
        uncommitted = try c("uncommitted")
        merged = try c("merged")
        baseBehind = try c("baseBehind")
    }
}

/// What merging one repository of a thread's lane did.
public struct ProjectMergeOutcome: Codable, Hashable, Sendable {
    public enum Result: String, Codable, Hashable, Sendable {
        /// The base now holds the lane's work.
        case merged
        /// The base already held everything; nothing changed.
        case upToDate
        /// Bringing the base into the lane conflicts in `files`; nothing was merged anywhere.
        case conflicts
        /// The merge didn't start, for the reason in `message`.
        case blocked
    }

    public var repository: RepositoryId
    public var name: String
    public var branch: String?
    public var base: String?
    public var result: Result
    /// The conflicting files, for `conflicts`.
    public var files: [String]
    public var message: String?

    public init(repository: RepositoryId, name: String, branch: String? = nil, base: String? = nil,
                result: Result, files: [String] = [], message: String? = nil) {
        self.repository = repository
        self.name = name
        self.branch = branch
        self.base = base
        self.result = result
        self.files = files
        self.message = message
    }

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(fields: decoder)
        repository = try c("repository")
        name = try c("name")
        branch = try c("branch")
        base = try c("base")
        result = try c("result")
        files = try c("files")
        message = try c("message")
    }
}

/// What one repository of a thread's lane changes against its base branch.
public struct ProjectLaneDiff: Codable, Hashable, Sendable {
    public var repository: RepositoryId
    public var name: String
    public var branch: String?
    public var base: String?
    /// `git diff --stat` of the lane against its base.
    public var stat: String
    /// The unified diff of the lane against its base, cut short when `truncated`.
    public var diff: String
    /// The server cut `diff` short to keep the reply in bounds.
    public var truncated: Bool

    public init(repository: RepositoryId, name: String, branch: String? = nil, base: String? = nil,
                stat: String = "", diff: String = "", truncated: Bool = false) {
        self.repository = repository
        self.name = name
        self.branch = branch
        self.base = base
        self.stat = stat
        self.diff = diff
        self.truncated = truncated
    }

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(fields: decoder)
        repository = try c("repository")
        name = try c("name")
        branch = try c("branch")
        base = try c("base")
        stat = try c("stat")
        diff = try c("diff")
        truncated = try c("truncated")
    }
}

/// A project's settings, as the server keeps them in its `project.json`.
public struct ProjectConfig: Codable, Hashable, Sendable {
    public var project: ProjectId
    public var name: String
    /// An SF Symbol name or emoji the clients show beside the name.
    public var icon: String?
    /// What the project is for, in a few sentences.
    public var description: String
    /// Instructions every agent in the project follows; the server keeps them in `INSTRUCTIONS.md`.
    public var instructions: String
    /// The coordinator's agent conversation; nil until the server starts it.
    public var coordinatorSession: SessionId?
    public var coordinatorProvider: AgentChatProvider?
    /// The server's `AgentProviderConfig` the coordinator runs, when not its kind's built-in one.
    public var coordinatorProviderID: String?
    public var coordinatorModel: String?
    public var coordinatorEffort: AgentReasoningEffort?
    /// Automatically flush memory and start a fresh coordinator once its context reaches this many tokens; nil turns it off.
    public var coordinatorAutoResetTokens: Int?
    /// What new threads run when a request names none in fixed mode.
    public var threadProvider: AgentChatProvider?
    public var threadProviderID: String?
    public var threadModel: String?
    public var threadEffort: AgentReasoningEffort?
    /// Multi-provider routing, task profiles and rate-limit failover policy: the one place the
    /// project keeps how threads pick models and what a usage limit does.
    public var routing: ProjectModelRouting
    /// The server picks each new thread's provider, model and effort for its task; the thread
    /// defaults above apply only in fixed mode or when a request names one.
    public var threadAuto: Bool { routing.mode == .dynamic }
    /// The coordinator and threads continue by themselves once a usage limit resets.
    public var autoContinueOnReset: Bool { routing.rateLimitPolicy != .stop }
    /// The repositories the project works in, in the order the coordinator is told of them.
    public var repositories: [ProjectRepositoryLink]
    /// Threads may work only in linked repositories and their worktrees.
    public var onlyLinkedRepositories: Bool
    public var archived: Bool
    public var createdAt: Date?
    public var updatedAt: Date?

    public init(project: ProjectId, name: String, icon: String? = nil, description: String = "", instructions: String = "",
                coordinatorSession: SessionId? = nil, coordinatorProvider: AgentChatProvider? = nil,
                coordinatorProviderID: String? = nil, coordinatorModel: String? = nil,
                coordinatorEffort: AgentReasoningEffort? = nil, coordinatorAutoResetTokens: Int? = nil,
                threadProvider: AgentChatProvider? = nil, threadProviderID: String? = nil, threadModel: String? = nil,
                threadEffort: AgentReasoningEffort? = nil, routing: ProjectModelRouting = ProjectModelRouting(),
                repositories: [ProjectRepositoryLink] = [], onlyLinkedRepositories: Bool = false,
                archived: Bool = false, createdAt: Date? = nil, updatedAt: Date? = nil) {
        self.project = project
        self.name = name
        self.icon = icon
        self.description = description
        self.instructions = instructions
        self.coordinatorSession = coordinatorSession
        self.coordinatorProvider = coordinatorProvider
        self.coordinatorProviderID = coordinatorProviderID
        self.coordinatorModel = coordinatorModel
        self.coordinatorEffort = coordinatorEffort
        self.coordinatorAutoResetTokens = coordinatorAutoResetTokens
        self.threadProvider = threadProvider
        self.threadProviderID = threadProviderID
        self.threadModel = threadModel
        self.threadEffort = threadEffort
        self.routing = routing
        self.repositories = repositories
        self.onlyLinkedRepositories = onlyLinkedRepositories
        self.archived = archived
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Missing fields read as their empty value, and a provider from a newer build reads as nil,
    /// so `project.json` files from other builds load.
    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(fields: decoder)
        project = try c("project")
        name = try c("name")
        icon = try c("icon")
        description = try c("description")
        instructions = try c("instructions")
        coordinatorSession = try c("coordinatorSession")
        coordinatorProvider = (try? c("coordinatorProvider")) ?? nil
        coordinatorProviderID = try c("coordinatorProviderID")
        coordinatorModel = try c("coordinatorModel")
        coordinatorEffort = try c("coordinatorEffort")
        coordinatorAutoResetTokens = try c("coordinatorAutoResetTokens")
        threadProvider = (try? c("threadProvider")) ?? nil
        threadProviderID = try c("threadProviderID")
        threadModel = try c("threadModel")
        threadEffort = try c("threadEffort")
        routing = try c("routing", default: ProjectModelRouting())
        repositories = try c("repositories")
        onlyLinkedRepositories = try c("onlyLinkedRepositories")
        archived = try c("archived")
        createdAt = try c("createdAt")
        updatedAt = try c("updatedAt")
    }

    /// Longest name, in characters.
    public static let maxName = 120
    /// Longest description, in UTF-8 bytes.
    public static let maxDescription = 8_000
    /// Longest instructions, in UTF-8 bytes.
    public static let maxInstructions = 16_000
    /// Longest memory file, in UTF-8 bytes.
    public static let maxMemory = 512_000
    /// Longest icon, model or provider ID, in UTF-8 bytes.
    public static let maxToken = 256
    /// Most repositories one project links.
    public static let maxRepositories = 32
    /// Valid range for `coordinatorAutoResetTokens`, in tokens.
    public static let coordinatorAutoResetRange = 50_000 ... 1_000_000
    /// Default auto-reset threshold for newly created projects, in tokens.
    public static let defaultCoordinatorAutoResetTokens = 200_000

    /// Throws `.badRequest` unless the name, description, instructions and routing are in bounds.
    public func validate() throws(ErrorCode) {
        try Self.validateName(name)
        try Self.validateText(description, limit: Self.maxDescription)
        try Self.validateText(instructions, limit: Self.maxInstructions)
        try Self.validateToken(icon)
        try Self.validateToken(coordinatorProviderID)
        try Self.validateToken(coordinatorModel)
        try Self.validateCoordinatorAutoResetTokens(coordinatorAutoResetTokens)
        try Self.validateToken(threadProviderID)
        try Self.validateToken(threadModel)
        try routing.validate()
        try ProjectRepositoryLink.validate(repositories)
    }

    static func validateCoordinatorAutoResetTokens(_ tokens: Int?) throws(ErrorCode) {
        guard let tokens else { return }
        guard coordinatorAutoResetRange.contains(tokens) else { throw .badRequest }
    }

    /// The link for `repository`, if the project links it.
    public func link(_ repository: RepositoryId) -> ProjectRepositoryLink? {
        repositories.first { $0.repository == repository }
    }

    static func validateName(_ name: String) throws(ErrorCode) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...maxName).contains(trimmed.count), !Validation.hasControl(name) else { throw .badRequest }
    }

    static func validateText(_ text: String, limit: Int) throws(ErrorCode) {
        guard text.utf8.count <= limit, !Validation.hasNul(text) else { throw .badRequest }
    }

    static func validateToken(_ token: String?) throws(ErrorCode) {
        guard let token else { return }
        guard token.utf8.count <= maxToken, !Validation.hasControl(token) else { throw .badRequest }
    }
}

/// A new project.
public struct ProjectCreate: Codable, Hashable, Sendable {
    public var name: String
    public var icon: String?
    public var description: String
    public var instructions: String
    public var coordinatorProvider: AgentChatProvider?
    public var coordinatorProviderID: String?
    public var coordinatorModel: String?
    public var coordinatorEffort: AgentReasoningEffort?
    public var coordinatorAutoResetTokens: Int?
    public var threadProvider: AgentChatProvider?
    public var threadProviderID: String?
    public var threadModel: String?
    public var threadEffort: AgentReasoningEffort?
    public var routing: ProjectModelRouting
    public var repositories: [ProjectRepositoryLink]
    public var onlyLinkedRepositories: Bool

    public init(name: String, icon: String? = nil, description: String = "", instructions: String = "",
                coordinatorProvider: AgentChatProvider? = nil, coordinatorProviderID: String? = nil,
                coordinatorModel: String? = nil, coordinatorEffort: AgentReasoningEffort? = nil,
                coordinatorAutoResetTokens: Int? = nil, threadProvider: AgentChatProvider? = nil,
                threadProviderID: String? = nil, threadModel: String? = nil, threadEffort: AgentReasoningEffort? = nil,
                routing: ProjectModelRouting = ProjectModelRouting(), repositories: [ProjectRepositoryLink] = [],
                onlyLinkedRepositories: Bool = false) {
        self.name = name
        self.icon = icon
        self.description = description
        self.instructions = instructions
        self.coordinatorProvider = coordinatorProvider
        self.coordinatorProviderID = coordinatorProviderID
        self.coordinatorModel = coordinatorModel
        self.coordinatorEffort = coordinatorEffort
        self.coordinatorAutoResetTokens = coordinatorAutoResetTokens
        self.threadProvider = threadProvider
        self.threadProviderID = threadProviderID
        self.threadModel = threadModel
        self.threadEffort = threadEffort
        self.routing = routing
        self.repositories = repositories
        self.onlyLinkedRepositories = onlyLinkedRepositories
    }

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(fields: decoder)
        name = try c("name")
        icon = try c("icon")
        description = try c("description")
        instructions = try c("instructions")
        coordinatorProvider = try c("coordinatorProvider")
        coordinatorProviderID = try c("coordinatorProviderID")
        coordinatorModel = try c("coordinatorModel")
        coordinatorEffort = try c("coordinatorEffort")
        coordinatorAutoResetTokens = try c("coordinatorAutoResetTokens")
        threadProvider = try c("threadProvider")
        threadProviderID = try c("threadProviderID")
        threadModel = try c("threadModel")
        threadEffort = try c("threadEffort")
        routing = try c("routing", default: ProjectModelRouting())
        repositories = try c("repositories")
        onlyLinkedRepositories = try c("onlyLinkedRepositories")
    }

    public func validate() throws(ErrorCode) {
        try ProjectConfig.validateName(name)
        try ProjectConfig.validateText(description, limit: ProjectConfig.maxDescription)
        try ProjectConfig.validateText(instructions, limit: ProjectConfig.maxInstructions)
        for token in [icon, coordinatorProviderID, coordinatorModel, threadProviderID, threadModel] {
            try ProjectConfig.validateToken(token)
        }
        try ProjectConfig.validateCoordinatorAutoResetTokens(coordinatorAutoResetTokens)
        try routing.validate()
        try ProjectRepositoryLink.validate(repositories)
    }
}

/// A change to a project; nil fields stay as they are.
public struct ProjectUpdate: Codable, Hashable, Sendable {
    public var project: ProjectId
    public var name: String?
    public var icon: String?
    /// Removes the icon; wins over `icon`.
    public var clearIcon: Bool
    public var description: String?
    public var instructions: String?
    public var coordinatorProvider: AgentChatProvider?
    public var coordinatorProviderID: String?
    /// Returns the coordinator to the server's default provider, model and effort; wins over provider/model fields.
    public var clearCoordinatorProvider: Bool
    public var coordinatorModel: String?
    public var coordinatorEffort: AgentReasoningEffort?
    /// Returns the coordinator to its provider's default model and effort; wins over `coordinatorModel`.
    public var clearCoordinatorModel: Bool
    public var coordinatorAutoResetTokens: Int?
    /// Turns off automatic coordinator context rollover; wins over `coordinatorAutoResetTokens`.
    public var clearCoordinatorAutoResetTokens: Bool
    public var threadProvider: AgentChatProvider?
    public var threadProviderID: String?
    /// Returns new threads to the default provider, model and effort; wins over thread provider/model fields.
    public var clearThreadProvider: Bool
    public var threadModel: String?
    public var threadEffort: AgentReasoningEffort?
    /// Returns new threads to their provider's default model and effort; wins over `threadModel`.
    public var clearThreadModel: Bool
    /// Replaces the project's routing: how threads pick models and what a usage limit does.
    public var routing: ProjectModelRouting?
    /// Replaces the linked repositories.
    public var repositories: [ProjectRepositoryLink]?
    public var onlyLinkedRepositories: Bool?
    public var archived: Bool?

    public init(project: ProjectId, name: String? = nil, icon: String? = nil, clearIcon: Bool = false,
                description: String? = nil, instructions: String? = nil, coordinatorProvider: AgentChatProvider? = nil,
                coordinatorProviderID: String? = nil, clearCoordinatorProvider: Bool = false,
                coordinatorModel: String? = nil, coordinatorEffort: AgentReasoningEffort? = nil,
                clearCoordinatorModel: Bool = false, coordinatorAutoResetTokens: Int? = nil,
                clearCoordinatorAutoResetTokens: Bool = false, threadProvider: AgentChatProvider? = nil,
                threadProviderID: String? = nil, clearThreadProvider: Bool = false,
                threadModel: String? = nil, threadEffort: AgentReasoningEffort? = nil,
                clearThreadModel: Bool = false,
                routing: ProjectModelRouting? = nil, repositories: [ProjectRepositoryLink]? = nil,
                onlyLinkedRepositories: Bool? = nil, archived: Bool? = nil) {
        self.project = project
        self.name = name
        self.icon = icon
        self.clearIcon = clearIcon
        self.description = description
        self.instructions = instructions
        self.coordinatorProvider = coordinatorProvider
        self.coordinatorProviderID = coordinatorProviderID
        self.clearCoordinatorProvider = clearCoordinatorProvider
        self.coordinatorModel = coordinatorModel
        self.coordinatorEffort = coordinatorEffort
        self.clearCoordinatorModel = clearCoordinatorModel
        self.coordinatorAutoResetTokens = coordinatorAutoResetTokens
        self.clearCoordinatorAutoResetTokens = clearCoordinatorAutoResetTokens
        self.threadProvider = threadProvider
        self.threadProviderID = threadProviderID
        self.clearThreadProvider = clearThreadProvider
        self.threadModel = threadModel
        self.threadEffort = threadEffort
        self.clearThreadModel = clearThreadModel
        self.routing = routing
        self.repositories = repositories
        self.onlyLinkedRepositories = onlyLinkedRepositories
        self.archived = archived
    }

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(fields: decoder)
        project = try c("project")
        name = try c("name")
        icon = try c("icon")
        clearIcon = try c("clearIcon")
        description = try c("description")
        instructions = try c("instructions")
        coordinatorProvider = try c("coordinatorProvider")
        coordinatorProviderID = try c("coordinatorProviderID")
        clearCoordinatorProvider = try c("clearCoordinatorProvider")
        coordinatorModel = try c("coordinatorModel")
        coordinatorEffort = try c("coordinatorEffort")
        clearCoordinatorModel = try c("clearCoordinatorModel")
        coordinatorAutoResetTokens = try c("coordinatorAutoResetTokens")
        clearCoordinatorAutoResetTokens = try c("clearCoordinatorAutoResetTokens")
        threadProvider = try c("threadProvider")
        threadProviderID = try c("threadProviderID")
        clearThreadProvider = try c("clearThreadProvider")
        threadModel = try c("threadModel")
        threadEffort = try c("threadEffort")
        clearThreadModel = try c("clearThreadModel")
        routing = try c("routing")
        repositories = try c("repositories")
        onlyLinkedRepositories = try c("onlyLinkedRepositories")
        archived = try c("archived")
    }

    public func validate() throws(ErrorCode) {
        if let name { try ProjectConfig.validateName(name) }
        if let description {
            try ProjectConfig.validateText(description, limit: ProjectConfig.maxDescription)
        }
        if let instructions {
            try ProjectConfig.validateText(instructions, limit: ProjectConfig.maxInstructions)
        }
        for token in [icon, coordinatorProviderID, coordinatorModel, threadProviderID, threadModel] {
            try ProjectConfig.validateToken(token)
        }
        try ProjectConfig.validateCoordinatorAutoResetTokens(coordinatorAutoResetTokens)
        if let routing { try routing.validate() }
        if let repositories { try ProjectRepositoryLink.validate(repositories) }
    }
}

/// A file in a project's folder: shared context in `files/`, or memory, which is
/// `MEMORY.md` itself or a file in `memory/`.
public struct ProjectFile: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Hashable, Sendable {
        /// A file in `files/` every agent in the project may read.
        case contextFile
        /// `MEMORY.md`, or a file in `memory/`.
        case memory
    }

    /// The file's name, unique within its kind.
    public var id: String
    public var name: String
    public var size: UInt64
    public var modifiedAt: Date?
    public var kind: Kind

    public init(name: String, size: UInt64, modifiedAt: Date? = nil, kind: Kind) {
        self.id = name
        self.name = name
        self.size = size
        self.modifiedAt = modifiedAt
        self.kind = kind
    }

    /// The memory name that means the project's `MEMORY.md` rather than a file in `memory/`.
    public static let mainMemory = "MEMORY.md"
    /// Longest file name, in UTF-8 bytes.
    public static let maxName = 255

    /// Throws `.badPath` unless `name` is one plain file name: not empty, at most 255 bytes,
    /// without separators, `..`, a leading dot, NUL or control characters.
    public static func validateName(_ name: String) throws(ErrorCode) {
        guard !name.isEmpty, name.utf8.count <= maxName, !name.hasPrefix("."), !name.contains("/"),
              !name.contains("\\"), !name.contains(".."), !Validation.hasNul(name), !Validation.hasControl(name),
              name.trimmingCharacters(in: .whitespaces) == name else { throw .badPath }
    }
}

/// What a client shows of a project.
public struct ProjectSnapshot: Codable, Hashable, Sendable {
    /// The server's projects revision when it read this.
    public var revision: UInt64
    public var config: ProjectConfig
    /// `MEMORY.md`.
    public var memory: String
    /// The files in `memory/`, by name.
    public var memoryFiles: [ProjectFile]
    /// The files in `files/`, by name.
    public var contextFiles: [ProjectFile]
    /// The size of every file the project keeps.
    public var totalBytes: UInt64

    public init(revision: UInt64, config: ProjectConfig, memory: String = "",
                memoryFiles: [ProjectFile] = [], contextFiles: [ProjectFile] = [],
                totalBytes: UInt64 = 0) {
        self.revision = revision
        self.config = config
        self.memory = memory
        self.memoryFiles = memoryFiles
        self.contextFiles = contextFiles
        self.totalBytes = totalBytes
    }

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(fields: decoder)
        revision = try c("revision")
        config = try c("config")
        memory = try c("memory")
        memoryFiles = try c("memoryFiles")
        contextFiles = try c("contextFiles")
        totalBytes = try c("totalBytes")
    }
}

/// What Tab itself does with a thread before its agent starts or after it finishes.
public enum ProjectThreadPhase: String, Codable, Hashable, Sendable, CaseIterable {
    /// Its agent starts once the threads it follows are done.
    case queued
    /// Tab runs the thread's check on its finished work.
    case checking
    /// Tab merges the thread's lane.
    case merging
}

/// One agent conversation working in a project, other than its coordinator.
public struct ProjectThread: Codable, Hashable, Sendable, Identifiable {
    public var id: SessionId
    public var title: String
    public var provider: AgentChatProvider
    public var providerID: String?
    public var model: String?
    public var status: AgentChatStatus
    public var attention: AgentAttention.Reason?
    /// The agent's last status note, from `tab agent status`.
    public var note: String?
    /// When its latest turn started.
    public var startedAt: Date?
    /// When its latest turn ended, or the latest started when none ended.
    public var updatedAt: Date?
    /// When its first turn started.
    public var createdAt: Date?
    public var turnCount: Int
    /// Hidden from the main threads list while kept readable in history.
    public var archived: Bool
    /// The task profile used to route this thread, if any.
    public var profile: ProjectModelProfile?
    /// Why the server chose this thread's provider and model.
    public var routingReason: String?
    /// Optional fan-in group shared with sibling threads.
    public var group: String?
    /// The repositories and worktrees the thread works in, its first where it starts;
    /// empty when it works in the project's folder.
    public var lanes: [ProjectLane]
    /// The conversation that started this thread (usually the coordinator, or a parent thread).
    public var parent: SessionId?
    /// The model the provider actually runs, when `model` is nil or an alias such as `opus`.
    public var resolvedModel: String?
    /// While it works, the step it is on, such as `Editing Pane.swift`; at rest, how its last
    /// reply starts. One line.
    public var latest: String?
    /// While it works, since when its agent has said nothing, once that is long enough that it may be stuck.
    public var stalledSince: Date?
    /// What Tab does with it now, when that isn't its agent's work.
    public var phase: ProjectThreadPhase?

    public init(id: SessionId, title: String, provider: AgentChatProvider, providerID: String? = nil, model: String? = nil,
                status: AgentChatStatus, attention: AgentAttention.Reason? = nil, note: String? = nil,
                startedAt: Date? = nil, updatedAt: Date? = nil, createdAt: Date? = nil, turnCount: Int = 0,
                archived: Bool = false, profile: ProjectModelProfile? = nil, routingReason: String? = nil,
                group: String? = nil, lanes: [ProjectLane] = [], parent: SessionId? = nil,
                resolvedModel: String? = nil, latest: String? = nil, stalledSince: Date? = nil,
                phase: ProjectThreadPhase? = nil) {
        self.id = id
        self.title = title
        self.provider = provider
        self.providerID = providerID
        self.model = model
        self.status = status
        self.attention = attention
        self.note = note
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.createdAt = createdAt
        self.turnCount = turnCount
        self.archived = archived
        self.profile = profile
        self.routingReason = routingReason
        self.group = group
        self.lanes = lanes
        self.parent = parent
        self.resolvedModel = resolvedModel
        self.latest = latest
        self.stalledSince = stalledSince
        self.phase = phase
    }

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(fields: decoder)
        id = try c("id")
        title = try c("title")
        provider = try c("provider")
        providerID = try c("providerID")
        model = try c("model")
        status = try c("status")
        attention = try c("attention")
        note = try c("note")
        startedAt = try c("startedAt")
        updatedAt = try c("updatedAt")
        createdAt = try c("createdAt")
        turnCount = try c("turnCount")
        archived = try c("archived")
        profile = try? c("profile")
        routingReason = try c("routingReason")
        group = try c("group")
        lanes = try c("lanes")
        parent = try c("parent")
        resolvedModel = try c("resolvedModel")
        latest = try c("latest")
        stalledSince = try c("stalledSince")
        phase = try c("phase")
    }
}

extension ProjectThread {
    /// Its model by name, such as `Opus 5.6`: the one that runs, else the one chosen.
    public var modelTitle: String? { (resolvedModel ?? model).map(AgentModelName.title) }

    /// The thread as its agent is now. The server's activity is newer than the thread list, and
    /// counts an agent whose background agents still run as working.
    public func live(_ agent: AgentActivity?) -> ProjectThread {
        guard let agent else { return self }
        var thread = self
        if agent.condition == .failed {
            thread.status = .failed
        } else {
            switch agent.state {
            case .working: thread.status = .working
            case .blocked: thread.status = .waiting
            case .idle, .unknown: thread.status = .idle
            }
        }
        thread.attention = agent.attention
        if let note = agent.note, !note.isEmpty { thread.note = note }
        if let since = agent.workingSince { thread.startedAt = Date(timeIntervalSince1970: TimeInterval(since) / 1000) }
        return thread
    }
}

/// A new thread in a project; nil fields take the project's routing or thread defaults.
public struct ProjectThreadCreate: Codable, Hashable, Sendable {
    public var project: ProjectId
    public var title: String?
    /// The thread's task, its first message.
    public var prompt: String
    public var provider: AgentChatProvider?
    public var providerID: String?
    public var model: String?
    public var effort: AgentReasoningEffort?
    /// Optional task profile (`fast`, `balanced`, `deep`, `review`) for dynamic routing.
    public var profile: ProjectModelProfile?
    /// Provider IDs or kinds to exclude from dynamic selection (e.g., for cross-provider review).
    public var excludeProviders: [String]?
    /// Fan-in group name shared across parallel threads.
    public var group: String?
    /// How many threads `group` holds in all, so its barrier waits for siblings not started yet.
    public var groupSize: Int?
    /// When the group reports back to its parent.
    public var notify: ProjectThreadNotify?
    /// Repositories the thread works in, its first where it starts. With `worktree`, the server
    /// makes a worktree of each; without, the thread works in them as they are. Empty with
    /// `worktree` means the project's one linked repository.
    public var repositories: [RepositoryId]
    /// The lane's name: the branch and worktree the server makes in each repository.
    public var worktree: String?
    /// Open the thread's first lane in its own sidebar tab on the server so the user can interact with it directly.
    public var openLane: Bool
    /// Whether this thread reports its outcome back to its parent/coordinator; defaults to true.
    public var reportToCoordinator: Bool?
    /// Start from a base that is far behind its remote, which an agent is otherwise refused.
    public var allowStaleBase: Bool
    /// Threads that have to be done first. The thread starts by itself then, is told what they
    /// reported and, following a single one without a lane or repository of its own, works in its lane.
    public var after: [SessionId]
    /// A shell command Tab runs in the thread's folder each time its agent finishes. When it
    /// fails, the agent gets its output and goes on, a few times at most.
    public var check: String?
    /// Merge the lane once the agent finishes and the check passes, then remove its worktrees.
    public var mergesWhenDone: Bool

    public init(project: ProjectId, title: String? = nil, prompt: String, provider: AgentChatProvider? = nil,
                providerID: String? = nil, model: String? = nil, effort: AgentReasoningEffort? = nil,
                profile: ProjectModelProfile? = nil, excludeProviders: [String]? = nil,
                group: String? = nil, groupSize: Int? = nil, notify: ProjectThreadNotify? = nil,
                repositories: [RepositoryId] = [], worktree: String? = nil, openLane: Bool = false,
                reportToCoordinator: Bool? = nil, allowStaleBase: Bool = false,
                after: [SessionId] = [], check: String? = nil, mergesWhenDone: Bool = false) {
        self.project = project
        self.title = title
        self.prompt = prompt
        self.provider = provider
        self.providerID = providerID
        self.model = model
        self.effort = effort
        self.profile = profile
        self.excludeProviders = excludeProviders
        self.group = group
        self.groupSize = groupSize
        self.notify = notify
        self.repositories = repositories
        self.worktree = worktree
        self.openLane = openLane
        self.reportToCoordinator = reportToCoordinator
        self.allowStaleBase = allowStaleBase
        self.after = after
        self.check = check
        self.mergesWhenDone = mergesWhenDone
    }

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(fields: decoder)
        project = try c("project")
        title = try c("title")
        prompt = try c("prompt")
        provider = try c("provider")
        providerID = try c("providerID")
        model = try c("model")
        effort = try c("effort")
        profile = try? c("profile")
        excludeProviders = try c("excludeProviders")
        group = try c("group")
        groupSize = try c("groupSize")
        notify = try? c("notify")
        repositories = try c("repositories")
        worktree = try c("worktree")
        openLane = try c("openLane", default: false)
        reportToCoordinator = try c("reportToCoordinator")
        allowStaleBase = try c("allowStaleBase", default: false)
        after = try c("after", default: [])
        check = try c("check")
        mergesWhenDone = try c("mergesWhenDone", default: false)
    }

    public func validate() throws(ErrorCode) {
        if let title { try ProjectConfig.validateName(title) }
        try Validation.message(prompt, limit: Limits.maxInput)
        for token in [providerID, model, group] { try ProjectConfig.validateToken(token) }
        if let effort { try effort.validate() }
        if let groupSize {
            guard (1...Self.maxGroupSize).contains(groupSize) else { throw .badRequest }
        }
        try ProjectThreadCreate.validateLane(repositories: repositories, worktree: worktree)
        try ProjectThreadCreate.validateExcluded(excludeProviders)
        guard after.count <= Self.maxAfter, Set(after).count == after.count else { throw .badRequest }
        if let check { try Validation.message(check, limit: Self.maxCheck) }
        // Merging needs a branch: its own lane's, or the one of the thread it follows.
        guard !mergesWhenDone || worktree != nil || !repositories.isEmpty || after.count == 1 else { throw .badRequest }
    }

    /// Most threads one can follow.
    public static let maxAfter = 16
    /// Most bytes of a check command.
    public static let maxCheck = 4096
    /// Most threads one fan-in group holds.
    public static let maxGroupSize = 64

    static func validateExcluded(_ excludeProviders: [String]?) throws(ErrorCode) {
        guard let excludeProviders else { return }
        guard excludeProviders.count <= 32,
              excludeProviders.allSatisfy(AgentProviderConfig.isValidID) else { throw .badRequest }
    }

    static func validateLane(repositories: [RepositoryId], worktree: String?) throws(ErrorCode) {
        guard repositories.count <= ProjectConfig.maxRepositories,
              Set(repositories).count == repositories.count else { throw .badRequest }
        if let worktree { try ProjectLane.validateBranch(worktree) }
    }
}

/// Creates, reads and changes projects, their files and their threads.
public enum ProjectRequest: Codable, Hashable, Sendable {
    /// Replies `created`.
    case create(ProjectCreate)
    /// Replies `list`.
    case list
    /// Everything that changed since `cursor`, the last one the client was sent, in the projects
    /// and all their threads; replies `sync`.
    case sync(cursor: String?)
    /// Replies `snapshot`.
    case read(project: ProjectId)
    /// Replies `snapshot`.
    case update(ProjectUpdate)
    /// Stops the project's agents, closes its tabs and deletes its folder; replies `deleted`.
    case delete(project: ProjectId)
    /// Replies `threads`, newest first.
    case listThreads(project: ProjectId)
    /// Starts a thread under the caller or coordinator and sends it its task; replies `thread`.
    case createThread(ProjectThreadCreate)
    /// Starts parallel comparison threads across 2 to 6 providers in one fan-in group; replies `threads`.
    /// With `worktree`, each thread gets its own lane, named `<worktree>-<provider>`.
    case compareThreads(project: ProjectId, title: String?, prompt: String, providers: [String],
                        model: String?, effort: AgentReasoningEffort?, group: String?,
                        notify: ProjectThreadNotify?, repositories: [RepositoryId], worktree: String?,
                        allowStaleBase: Bool = false)
    /// Starts a queued thread now instead of once the threads it follows are done; replies `thread`.
    case startThread(project: ProjectId, thread: SessionId)
    /// Stops a thread, removes the worktrees the project made for it and forgets it; a queued one never starts. Without
    /// `force`, refuses while it runs or a worktree holds uncommitted or unmerged work. Replies `threads`.
    case deleteThread(project: ProjectId, thread: SessionId, force: Bool)
    /// What each of a thread's lanes changes against its base; replies `diff`.
    case threadDiff(project: ProjectId, thread: SessionId)
    /// Sends a follow-up to a thread, optionally moving it to another provider, model or effort
    /// first (a profile reroutes it, skipping `excludeProviders`); replies `thread`.
    case sendThread(project: ProjectId, thread: SessionId, prompt: String, profile: ProjectModelProfile?,
                    provider: AgentChatProvider?, providerID: String?, model: String?,
                    effort: AgentReasoningEffort?, excludeProviders: [String]?)
    /// Archives or unarchives a finished thread; replies `threads`.
    case archiveThread(project: ProjectId, thread: SessionId, archived: Bool)
    /// Where each of a thread's lanes stands against its base; replies `lanes`.
    case laneStatus(project: ProjectId, thread: SessionId)
    /// Merges a thread's lane into each repository's base branch, all or none started; with
    /// `clean`, then archives the thread and removes the worktrees the project made. Replies `merged`.
    case mergeThread(project: ProjectId, thread: SessionId, clean: Bool)
    /// Archives a thread and removes the worktrees the project made for it. Without `force`,
    /// refuses while one holds uncommitted or unmerged work. Replies `threads`.
    case cleanThread(project: ProjectId, thread: SessionId, force: Bool)
    /// Opens an existing lane thread in its worktree's sidebar tab on the server; replies `thread`.
    case openThread(project: ProjectId, thread: SessionId)
    /// Starts a fresh coordinator session for the project, optionally carrying a summary; replies `snapshot`.
    case resetCoordinator(project: ProjectId, carrySummary: Bool)
    /// Replies `fileContent`.
    case readFile(project: ProjectId, kind: ProjectFile.Kind, name: String)
    /// Writes `MEMORY.md` (`ProjectFile.mainMemory`) or a file in `memory/`; replies `snapshot`.
    case writeMemory(project: ProjectId, name: String, content: String)
    /// Atomically appends a note to `MEMORY.md` or a file in `memory/`; replies `snapshot`.
    case appendMemory(project: ProjectId, name: String, content: String)
    /// Replies `snapshot`.
    case deleteFile(project: ProjectId, kind: ProjectFile.Kind, name: String)
    /// Adds a context file of at most `Limits.maxFileBytes`; replies `snapshot`.
    case uploadContextFile(project: ProjectId, name: String, data: Data)
    /// Moves a finished `upload` into the project's context files; replies `snapshot`.
    case importContextUpload(project: ProjectId, uploadPath: ServerPath, name: String)

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(decoder)
        switch c.type {
        case "create": self = .create(try c("create"))
        case "list": self = .list
        case "sync": self = .sync(cursor: try c("cursor"))
        case "read": self = .read(project: try c("project"))
        case "update": self = .update(try c("update"))
        case "delete": self = .delete(project: try c("project"))
        case "listThreads": self = .listThreads(project: try c("project"))
        case "createThread": self = .createThread(try c("thread"))
        case "compareThreads":
            self = .compareThreads(project: try c("project"), title: try c("title"), prompt: try c("prompt"),
                                   providers: try c("providers"), model: try c("model"), effort: try c("effort"),
                                   group: try c("group"), notify: try c("notify"),
                                   repositories: try c("repositories"), worktree: try c("worktree"),
                                   allowStaleBase: try c("allowStaleBase", default: false))
        case "startThread": self = .startThread(project: try c("project"), thread: try c("thread"))
        case "deleteThread": self = .deleteThread(project: try c("project"), thread: try c("thread"), force: try c("force"))
        case "threadDiff": self = .threadDiff(project: try c("project"), thread: try c("thread"))
        case "sendThread":
            self = .sendThread(project: try c("project"), thread: try c("thread"), prompt: try c("prompt"),
                               profile: try c("profile"), provider: try c("provider"),
                               providerID: try c("providerID"), model: try c("model"), effort: try c("effort"),
                               excludeProviders: try c("excludeProviders"))
        case "archiveThread":
            self = .archiveThread(project: try c("project"), thread: try c("thread"), archived: try c("archived"))
        case "laneStatus": self = .laneStatus(project: try c("project"), thread: try c("thread"))
        case "mergeThread": self = .mergeThread(project: try c("project"), thread: try c("thread"), clean: try c("clean"))
        case "cleanThread": self = .cleanThread(project: try c("project"), thread: try c("thread"), force: try c("force"))
        case "openThread": self = .openThread(project: try c("project"), thread: try c("thread"))
        case "resetCoordinator":
            self = .resetCoordinator(project: try c("project"), carrySummary: try c("carrySummary"))
        case "readFile": self = .readFile(project: try c("project"), kind: try c("kind"), name: try c("name"))
        case "writeMemory": self = .writeMemory(project: try c("project"), name: try c("name"), content: try c("content"))
        case "appendMemory": self = .appendMemory(project: try c("project"), name: try c("name"), content: try c("content"))
        case "deleteFile": self = .deleteFile(project: try c("project"), kind: try c("kind"), name: try c("name"))
        case "uploadContextFile":
            self = .uploadContextFile(project: try c("project"), name: try c("name"), data: try c("data"))
        case "importContextUpload":
            self = .importContextUpload(project: try c("project"), uploadPath: try c("uploadPath"), name: try c("name"))
        default: throw unknownCase(c.type, decoder)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .create(let create):
            var c = try TaggedEncoding(encoder, "create")
            try c(create, "create")
        case .list: try TaggedEncoding(encoder, "list")
        case .sync(let cursor):
            var c = try TaggedEncoding(encoder, "sync")
            try c(cursor, "cursor")
        case .read(let project):
            var c = try TaggedEncoding(encoder, "read")
            try c(project, "project")
        case .update(let update):
            var c = try TaggedEncoding(encoder, "update")
            try c(update, "update")
        case .delete(let project):
            var c = try TaggedEncoding(encoder, "delete")
            try c(project, "project")
        case .listThreads(let project):
            var c = try TaggedEncoding(encoder, "listThreads")
            try c(project, "project")
        case .createThread(let thread):
            var c = try TaggedEncoding(encoder, "createThread")
            try c(thread, "thread")
        case .compareThreads(let project, let title, let prompt, let providers, let model, let effort, let group,
                             let notify, let repositories, let worktree, let allowStaleBase):
            var c = try TaggedEncoding(encoder, "compareThreads")
            try c(project, "project")
            try c(title, "title")
            try c(prompt, "prompt")
            try c(providers, "providers")
            try c(model, "model")
            try c(effort, "effort")
            try c(group, "group")
            try c(notify, "notify")
            try c(repositories, "repositories")
            try c(worktree, "worktree")
            try c(allowStaleBase, "allowStaleBase")
        case .startThread(let project, let thread):
            var c = try TaggedEncoding(encoder, "startThread")
            try c(project, "project")
            try c(thread, "thread")
        case .deleteThread(let project, let thread, let force):
            var c = try TaggedEncoding(encoder, "deleteThread")
            try c(project, "project")
            try c(thread, "thread")
            try c(force, "force")
        case .threadDiff(let project, let thread):
            var c = try TaggedEncoding(encoder, "threadDiff")
            try c(project, "project")
            try c(thread, "thread")
        case .sendThread(let project, let thread, let prompt, let profile, let provider, let providerID, let model,
                         let effort, let excludeProviders):
            var c = try TaggedEncoding(encoder, "sendThread")
            try c(project, "project")
            try c(thread, "thread")
            try c(prompt, "prompt")
            try c(profile, "profile")
            try c(provider, "provider")
            try c(providerID, "providerID")
            try c(model, "model")
            try c(effort, "effort")
            try c(excludeProviders, "excludeProviders")
        case .archiveThread(let project, let thread, let archived):
            var c = try TaggedEncoding(encoder, "archiveThread")
            try c(project, "project")
            try c(thread, "thread")
            try c(archived, "archived")
        case .laneStatus(let project, let thread):
            var c = try TaggedEncoding(encoder, "laneStatus")
            try c(project, "project")
            try c(thread, "thread")
        case .mergeThread(let project, let thread, let clean):
            var c = try TaggedEncoding(encoder, "mergeThread")
            try c(project, "project")
            try c(thread, "thread")
            try c(clean, "clean")
        case .cleanThread(let project, let thread, let force):
            var c = try TaggedEncoding(encoder, "cleanThread")
            try c(project, "project")
            try c(thread, "thread")
            try c(force, "force")
        case .openThread(let project, let thread):
            var c = try TaggedEncoding(encoder, "openThread")
            try c(project, "project")
            try c(thread, "thread")
        case .resetCoordinator(let project, let carrySummary):
            var c = try TaggedEncoding(encoder, "resetCoordinator")
            try c(project, "project")
            try c(carrySummary, "carrySummary")
        case .readFile(let project, let kind, let name):
            var c = try TaggedEncoding(encoder, "readFile")
            try c(project, "project")
            try c(kind, "kind")
            try c(name, "name")
        case .writeMemory(let project, let name, let content):
            var c = try TaggedEncoding(encoder, "writeMemory")
            try c(project, "project")
            try c(name, "name")
            try c(content, "content")
        case .appendMemory(let project, let name, let content):
            var c = try TaggedEncoding(encoder, "appendMemory")
            try c(project, "project")
            try c(name, "name")
            try c(content, "content")
        case .deleteFile(let project, let kind, let name):
            var c = try TaggedEncoding(encoder, "deleteFile")
            try c(project, "project")
            try c(kind, "kind")
            try c(name, "name")
        case .uploadContextFile(let project, let name, let data):
            var c = try TaggedEncoding(encoder, "uploadContextFile")
            try c(project, "project")
            try c(name, "name")
            try c(data, "data")
        case .importContextUpload(let project, let uploadPath, let name):
            var c = try TaggedEncoding(encoder, "importContextUpload")
            try c(project, "project")
            try c(uploadPath, "uploadPath")
            try c(name, "name")
        }
    }

    /// Throws `.badRequest` for text out of bounds and `.badPath` for unsafe file names.
    public func validate() throws(ErrorCode) {
        switch self {
        case .list, .read, .delete, .listThreads, .startThread, .archiveThread, .resetCoordinator, .laneStatus, .mergeThread,
             .cleanThread, .openThread, .deleteThread, .threadDiff: break
        case .sync(let cursor):
            guard (cursor?.utf8.count ?? 0) <= ProjectSync.maxCursor else { throw .badRequest }
        case .create(let create): try create.validate()
        case .update(let update): try update.validate()
        case .createThread(let thread): try thread.validate()
        case .compareThreads(_, let title, let prompt, let providers, let model, let effort, let group, _,
                             let repositories, let worktree, _):
            if let title { try ProjectConfig.validateName(title) }
            try Validation.message(prompt, limit: Limits.maxInput)
            try ProjectConfig.validateToken(model)
            if let effort { try effort.validate() }
            try ProjectConfig.validateToken(group)
            try ProjectThreadCreate.validateLane(repositories: repositories, worktree: worktree)
            guard (2...6).contains(providers.count), Set(providers).count == providers.count,
                  providers.allSatisfy(AgentProviderConfig.isValidID) else { throw .badRequest }
        case .sendThread(_, _, let prompt, _, _, let providerID, let model, let effort, let excludeProviders):
            try Validation.message(prompt, limit: Limits.maxInput)
            for token in [providerID, model] { try ProjectConfig.validateToken(token) }
            if let effort { try effort.validate() }
            try ProjectThreadCreate.validateExcluded(excludeProviders)
        case .readFile(_, _, let name), .deleteFile(_, _, let name):
            try ProjectFile.validateName(name)
        case .writeMemory(_, let name, let content), .appendMemory(_, let name, let content):
            try ProjectFile.validateName(name)
            try ProjectConfig.validateText(content, limit: ProjectConfig.maxMemory)
        case .uploadContextFile(_, let name, let data):
            try ProjectFile.validateName(name)
            guard data.count <= Limits.maxFileBytes else { throw .badRequest }
        case .importContextUpload(_, let uploadPath, let name):
            try ProjectFile.validateName(name)
            try uploadPath.validateAbsolute()
        }
    }
}

public enum ProjectReply: Codable, Hashable, Sendable {
    /// The new project's catalog entry and its first snapshot.
    case created(project: RepositoryDescriptor, snapshot: ProjectSnapshot)
    case list([ProjectSnapshot])
    case sync(ProjectSync)
    case snapshot(ProjectSnapshot)
    case deleted(ProjectId)
    case threads([ProjectThread])
    /// The thread `createThread` started.
    case thread(AgentChatSnapshot)
    case fileContent(name: String, data: Data)
    case lanes([ProjectLaneStatus])
    /// What `mergeThread` did in each repository, and the project's threads after it.
    case merged(outcomes: [ProjectMergeOutcome], threads: [ProjectThread])
    /// What `threadDiff` found in each repository of the thread's lane.
    case diff([ProjectLaneDiff])

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(decoder)
        switch c.type {
        case "created": self = .created(project: try c("project"), snapshot: try c("snapshot"))
        case "lanes": self = .lanes(try c("lanes"))
        case "diff": self = .diff(try c("diffs"))
        case "merged": self = .merged(outcomes: try c("outcomes"), threads: try c("threads"))
        case "list": self = .list(try c("projects"))
        case "sync": self = .sync(try c("sync"))
        case "snapshot": self = .snapshot(try c("snapshot"))
        case "deleted": self = .deleted(try c("project"))
        case "threads": self = .threads(try c("threads"))
        case "thread": self = .thread(try c("snapshot"))
        case "fileContent": self = .fileContent(name: try c("name"), data: try c("data"))
        default: throw unknownCase(c.type, decoder)
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .created(let project, let snapshot):
            var c = try TaggedEncoding(encoder, "created")
            try c(project, "project")
            try c(snapshot, "snapshot")
        case .list(let projects):
            var c = try TaggedEncoding(encoder, "list")
            try c(projects, "projects")
        case .sync(let sync):
            var c = try TaggedEncoding(encoder, "sync")
            try c(sync, "sync")
        case .snapshot(let snapshot):
            var c = try TaggedEncoding(encoder, "snapshot")
            try c(snapshot, "snapshot")
        case .deleted(let project):
            var c = try TaggedEncoding(encoder, "deleted")
            try c(project, "project")
        case .threads(let threads):
            var c = try TaggedEncoding(encoder, "threads")
            try c(threads, "threads")
        case .thread(let snapshot):
            var c = try TaggedEncoding(encoder, "thread")
            try c(snapshot, "snapshot")
        case .fileContent(let name, let data):
            var c = try TaggedEncoding(encoder, "fileContent")
            try c(name, "name")
            try c(data, "data")
        case .lanes(let lanes):
            var c = try TaggedEncoding(encoder, "lanes")
            try c(lanes, "lanes")
        case .merged(let outcomes, let threads):
            var c = try TaggedEncoding(encoder, "merged")
            try c(outcomes, "outcomes")
            try c(threads, "threads")
        case .diff(let diffs):
            var c = try TaggedEncoding(encoder, "diff")
            try c(diffs, "diffs")
        }
    }

    /// Throws `.badRequest` for lists or file content larger than a server sends.
    public func validate() throws(ErrorCode) {
        switch self {
        case .created, .snapshot, .deleted, .thread: break
        case .sync(let sync): try sync.validate()
        case .list(let projects):
            guard projects.count <= Limits.maxRepositories else { throw .badRequest }
        case .threads(let threads):
            guard threads.count <= Limits.maxSessionReferences else { throw .badRequest }
        case .lanes(let lanes):
            guard lanes.count <= ProjectConfig.maxRepositories else { throw .badRequest }
        case .merged(let outcomes, let threads):
            guard outcomes.count <= ProjectConfig.maxRepositories,
                  threads.count <= Limits.maxSessionReferences else { throw .badRequest }
        case .diff(let diffs):
            let bytes = diffs.reduce(0) { $0 + $1.diff.utf8.count + $1.stat.utf8.count }
            guard diffs.count <= ProjectConfig.maxRepositories, bytes <= Limits.maxFileBytes else { throw .badRequest }
        case .fileContent(let name, let data):
            try ProjectFile.validateName(name)
            guard data.count <= Limits.maxFileBytes else { throw .badRequest }
        }
    }
}
