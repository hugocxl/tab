import Foundation

// Projects: a managed folder on the server with shared instructions, memory and
// context files, a coordinator agent conversation, and the threads it (or the person) starts.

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
    /// What new threads run when a request names none.
    public var threadProvider: AgentChatProvider?
    public var threadProviderID: String?
    public var threadModel: String?
    public var threadEffort: AgentReasoningEffort?
    /// The coordinator picks each new thread's provider, model and effort for its task, from the
    /// providers the server runs; the thread defaults above apply only when it names none.
    public var threadAuto: Bool
    /// The coordinator and threads continue by themselves once a usage limit resets.
    public var autoContinueOnReset: Bool
    public var archived: Bool
    public var createdAt: Date?
    public var updatedAt: Date?

    public init(project: ProjectId, name: String, icon: String? = nil, description: String = "", instructions: String = "",
                coordinatorSession: SessionId? = nil, coordinatorProvider: AgentChatProvider? = nil,
                coordinatorProviderID: String? = nil, coordinatorModel: String? = nil,
                coordinatorEffort: AgentReasoningEffort? = nil, threadProvider: AgentChatProvider? = nil,
                threadProviderID: String? = nil, threadModel: String? = nil, threadEffort: AgentReasoningEffort? = nil,
                threadAuto: Bool = false, autoContinueOnReset: Bool = false, archived: Bool = false,
                createdAt: Date? = nil, updatedAt: Date? = nil) {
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
        self.threadProvider = threadProvider
        self.threadProviderID = threadProviderID
        self.threadModel = threadModel
        self.threadEffort = threadEffort
        self.threadAuto = threadAuto
        self.autoContinueOnReset = autoContinueOnReset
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
        threadProvider = (try? c("threadProvider")) ?? nil
        threadProviderID = try c("threadProviderID")
        threadModel = try c("threadModel")
        threadEffort = try c("threadEffort")
        threadAuto = try c("threadAuto")
        autoContinueOnReset = try c("autoContinueOnReset")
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

    /// Throws `.badRequest` unless the name, description and instructions are in bounds.
    public func validate() throws(ErrorCode) {
        try Self.validateName(name)
        try Self.validateText(description, limit: Self.maxDescription)
        try Self.validateText(instructions, limit: Self.maxInstructions)
        try Self.validateToken(icon)
        try Self.validateToken(coordinatorProviderID)
        try Self.validateToken(coordinatorModel)
        try Self.validateToken(threadProviderID)
        try Self.validateToken(threadModel)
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
    public var threadProvider: AgentChatProvider?
    public var threadProviderID: String?
    public var threadModel: String?
    public var threadEffort: AgentReasoningEffort?
    public var autoContinueOnReset: Bool

    public init(name: String, icon: String? = nil, description: String = "", instructions: String = "",
                coordinatorProvider: AgentChatProvider? = nil, coordinatorProviderID: String? = nil,
                coordinatorModel: String? = nil, coordinatorEffort: AgentReasoningEffort? = nil,
                threadProvider: AgentChatProvider? = nil, threadProviderID: String? = nil, threadModel: String? = nil,
                threadEffort: AgentReasoningEffort? = nil, autoContinueOnReset: Bool = false) {
        self.name = name
        self.icon = icon
        self.description = description
        self.instructions = instructions
        self.coordinatorProvider = coordinatorProvider
        self.coordinatorProviderID = coordinatorProviderID
        self.coordinatorModel = coordinatorModel
        self.coordinatorEffort = coordinatorEffort
        self.threadProvider = threadProvider
        self.threadProviderID = threadProviderID
        self.threadModel = threadModel
        self.threadEffort = threadEffort
        self.autoContinueOnReset = autoContinueOnReset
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
        threadProvider = try c("threadProvider")
        threadProviderID = try c("threadProviderID")
        threadModel = try c("threadModel")
        threadEffort = try c("threadEffort")
        autoContinueOnReset = try c("autoContinueOnReset")
    }

    public func validate() throws(ErrorCode) {
        try ProjectConfig.validateName(name)
        try ProjectConfig.validateText(description, limit: ProjectConfig.maxDescription)
        try ProjectConfig.validateText(instructions, limit: ProjectConfig.maxInstructions)
        for token in [icon, coordinatorProviderID, coordinatorModel, threadProviderID, threadModel] {
            try ProjectConfig.validateToken(token)
        }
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
    public var coordinatorModel: String?
    public var coordinatorEffort: AgentReasoningEffort?
    /// Returns the coordinator to its provider's default model and effort; wins over `coordinatorModel`.
    public var clearCoordinatorModel: Bool
    public var threadProvider: AgentChatProvider?
    public var threadProviderID: String?
    public var threadModel: String?
    public var threadEffort: AgentReasoningEffort?
    /// Returns new threads to their provider's default model and effort; wins over `threadModel`.
    public var clearThreadModel: Bool
    /// Turns the coordinator's choice of each thread's provider and model on or off.
    public var threadAuto: Bool?
    public var autoContinueOnReset: Bool?
    public var archived: Bool?

    public init(project: ProjectId, name: String? = nil, icon: String? = nil, clearIcon: Bool = false,
                description: String? = nil, instructions: String? = nil, coordinatorProvider: AgentChatProvider? = nil,
                coordinatorProviderID: String? = nil, coordinatorModel: String? = nil,
                coordinatorEffort: AgentReasoningEffort? = nil, clearCoordinatorModel: Bool = false,
                threadProvider: AgentChatProvider? = nil, threadProviderID: String? = nil, threadModel: String? = nil,
                threadEffort: AgentReasoningEffort? = nil, clearThreadModel: Bool = false, threadAuto: Bool? = nil,
                autoContinueOnReset: Bool? = nil, archived: Bool? = nil) {
        self.project = project
        self.name = name
        self.icon = icon
        self.clearIcon = clearIcon
        self.description = description
        self.instructions = instructions
        self.coordinatorProvider = coordinatorProvider
        self.coordinatorProviderID = coordinatorProviderID
        self.coordinatorModel = coordinatorModel
        self.coordinatorEffort = coordinatorEffort
        self.clearCoordinatorModel = clearCoordinatorModel
        self.threadProvider = threadProvider
        self.threadProviderID = threadProviderID
        self.threadModel = threadModel
        self.threadEffort = threadEffort
        self.clearThreadModel = clearThreadModel
        self.threadAuto = threadAuto
        self.autoContinueOnReset = autoContinueOnReset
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
        coordinatorModel = try c("coordinatorModel")
        coordinatorEffort = try c("coordinatorEffort")
        clearCoordinatorModel = try c("clearCoordinatorModel")
        threadProvider = try c("threadProvider")
        threadProviderID = try c("threadProviderID")
        threadModel = try c("threadModel")
        threadEffort = try c("threadEffort")
        clearThreadModel = try c("clearThreadModel")
        threadAuto = try c("threadAuto")
        autoContinueOnReset = try c("autoContinueOnReset")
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

    public init(id: SessionId, title: String, provider: AgentChatProvider, providerID: String? = nil, model: String? = nil,
                status: AgentChatStatus, attention: AgentAttention.Reason? = nil, note: String? = nil,
                startedAt: Date? = nil, updatedAt: Date? = nil, createdAt: Date? = nil, turnCount: Int = 0) {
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
    }
}

/// A new thread in a project; nil fields take the project's thread defaults.
public struct ProjectThreadCreate: Codable, Hashable, Sendable {
    public var project: ProjectId
    public var title: String?
    /// The thread's task, its first message.
    public var prompt: String
    public var provider: AgentChatProvider?
    public var providerID: String?
    public var model: String?
    public var effort: AgentReasoningEffort?

    public init(project: ProjectId, title: String? = nil, prompt: String, provider: AgentChatProvider? = nil,
                providerID: String? = nil, model: String? = nil, effort: AgentReasoningEffort? = nil) {
        self.project = project
        self.title = title
        self.prompt = prompt
        self.provider = provider
        self.providerID = providerID
        self.model = model
        self.effort = effort
    }

    public func validate() throws(ErrorCode) {
        if let title { try ProjectConfig.validateName(title) }
        try Validation.message(prompt, limit: Limits.maxInput)
        for token in [providerID, model] { try ProjectConfig.validateToken(token) }
    }
}

/// Creates, reads and changes projects, their files and their threads.
public enum ProjectRequest: Codable, Hashable, Sendable {
    /// Replies `created`.
    case create(ProjectCreate)
    /// Replies `list`.
    case list
    /// Replies `snapshot`.
    case read(project: ProjectId)
    /// Replies `snapshot`.
    case update(ProjectUpdate)
    /// Stops the project's agents, closes its tabs and deletes its folder; replies `deleted`.
    case delete(project: ProjectId)
    /// Replies `threads`, newest first.
    case listThreads(project: ProjectId)
    /// Starts a thread under the coordinator and sends it its task; replies `thread`.
    case createThread(ProjectThreadCreate)
    /// Replies `fileContent`.
    case readFile(project: ProjectId, kind: ProjectFile.Kind, name: String)
    /// Writes `MEMORY.md` (`ProjectFile.mainMemory`) or a file in `memory/`; replies `snapshot`.
    case writeMemory(project: ProjectId, name: String, content: String)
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
        case "read": self = .read(project: try c("project"))
        case "update": self = .update(try c("update"))
        case "delete": self = .delete(project: try c("project"))
        case "listThreads": self = .listThreads(project: try c("project"))
        case "createThread": self = .createThread(try c("thread"))
        case "readFile": self = .readFile(project: try c("project"), kind: try c("kind"), name: try c("name"))
        case "writeMemory": self = .writeMemory(project: try c("project"), name: try c("name"), content: try c("content"))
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
        case .list, .read, .delete, .listThreads: break
        case .create(let create): try create.validate()
        case .update(let update): try update.validate()
        case .createThread(let thread): try thread.validate()
        case .readFile(_, _, let name), .deleteFile(_, _, let name):
            try ProjectFile.validateName(name)
        case .writeMemory(_, let name, let content):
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
    case snapshot(ProjectSnapshot)
    case deleted(ProjectId)
    case threads([ProjectThread])
    /// The thread `createThread` started.
    case thread(AgentChatSnapshot)
    case fileContent(name: String, data: Data)

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(decoder)
        switch c.type {
        case "created": self = .created(project: try c("project"), snapshot: try c("snapshot"))
        case "list": self = .list(try c("projects"))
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
        }
    }

    /// Throws `.badRequest` for lists or file content larger than a server sends.
    public func validate() throws(ErrorCode) {
        switch self {
        case .created, .snapshot, .deleted, .thread: break
        case .list(let projects):
            guard projects.count <= Limits.maxRepositories else { throw .badRequest }
        case .threads(let threads):
            guard threads.count <= Limits.maxSessionReferences else { throw .badRequest }
        case .fileContent(let name, let data):
            try ProjectFile.validateName(name)
            guard data.count <= Limits.maxFileBytes else { throw .badRequest }
        }
    }
}
