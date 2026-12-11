import Foundation

/// Asks for the models and reasoning efforts a provider offers in a repository.
public struct AgentModelCatalogRequest: Hashable, Codable, Sendable {
    /// The repository whose folder the provider runs in.
    public var repository: RepositoryId
    /// The kind of provider to ask.
    public var provider: AgentChatProvider
    /// Asks the provider again instead of answering from what it last said.
    public var forceRefresh: Bool
    /// One of the server's providers of `provider`'s kind; nil is the kind's built-in one.
    /// The reply lists its models in the user's order with custom ones added.
    public var providerID: String?
    /// Also lists the models the user hid from the menu, as Settings does.
    public var includeHidden: Bool

    /// A request; every part but `repository` and `provider` is optional.
    public init(repository: RepositoryId, provider: AgentChatProvider, forceRefresh: Bool = false,
                providerID: String? = nil, includeHidden: Bool = false) {
        self.repository = repository
        self.provider = provider
        self.forceRefresh = forceRefresh
        self.providerID = providerID
        self.includeHidden = includeHidden
    }
}

/// Capability tier of a model, for routing and display.
public enum AgentModelTier: String, Codable, Hashable, Sendable, CaseIterable {
    case fast, balanced, frontier
}

/// A model a provider offers, with the reasoning efforts it takes.
public struct AgentModelDescriptor: Hashable, Codable, Sendable, Identifiable {
    /// The ID the provider takes for the model, as `AgentChatSnapshot.model` carries it.
    public var id: String
    /// The label the model menu shows.
    public var title: String
    /// The concrete model an alias stands for, when the provider says.
    public var resolvedModel: String?
    /// Whether the provider uses it when none is chosen.
    public var isDefault: Bool
    /// The reasoning efforts it takes; empty when it has none to choose.
    public var reasoningEfforts: [AgentReasoningEffort]
    /// The effort the provider uses when none is chosen.
    public var defaultReasoningEffort: AgentReasoningEffort?
    /// Capability tier from Tab's manifest or heuristics, when known.
    public var tier: AgentModelTier?
    /// Capability tags such as `coding`, `reasoning`, `longContext`, `research`, `review`.
    public var strengths: [String]?
    /// Context window in tokens, when known.
    public var contextWindow: Int?

    /// A model; only `id`, `title` and `reasoningEfforts` are required.
    public init(id: String, title: String, reasoningEfforts: [AgentReasoningEffort],
                defaultReasoningEffort: AgentReasoningEffort? = nil, resolvedModel: String? = nil,
                isDefault: Bool = false, tier: AgentModelTier? = nil, strengths: [String]? = nil,
                contextWindow: Int? = nil) {
        self.id = id
        self.title = title
        self.resolvedModel = resolvedModel
        self.isDefault = isDefault
        self.reasoningEfforts = reasoningEfforts
        self.defaultReasoningEffort = defaultReasoningEffort
        self.tier = tier
        self.strengths = strengths
        self.contextWindow = contextWindow
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, resolvedModel, isDefault, reasoningEfforts, defaultReasoningEffort, tier, strengths, contextWindow
    }

    /// Reads a model; `isDefault` defaults to false when missing.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        resolvedModel = try container.decodeIfPresent(String.self, forKey: .resolvedModel)
        isDefault = try container.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        reasoningEfforts = try container.decode([AgentReasoningEffort].self, forKey: .reasoningEfforts)
        defaultReasoningEffort = try container.decodeIfPresent(AgentReasoningEffort.self, forKey: .defaultReasoningEffort)
        tier = try container.decodeIfPresent(AgentModelTier.self, forKey: .tier)
        strengths = try container.decodeIfPresent([String].self, forKey: .strengths)
        contextWindow = try container.decodeIfPresent(Int.self, forKey: .contextWindow)
    }
}

/// The models a provider offers, in its order.
public struct AgentModelCatalogReply: Hashable, Codable, Sendable {
    /// The most models a reply may list.
    public static let maxModels = 256
    /// The models, in the order the menu shows them.
    public var models: [AgentModelDescriptor]
    /// Discovery mechanism only; never contains account identity or filesystem paths.
    public var source: String?

    /// A reply of `models`; `source` names how they were found.
    public init(models: [AgentModelDescriptor], source: String? = nil) {
        self.models = models
        self.source = source
    }

    /// Throws `.badRequest` when there are too many models, an ID or title is empty, oversized or repeats, or an effort is invalid or repeats.
    public func validate() throws(ErrorCode) {
        guard models.count <= Self.maxModels, (source?.utf8.count ?? 0) <= 64 else { throw .badRequest }
        var ids = Set<String>()
        for model in models {
            guard !model.id.isEmpty, model.id.utf8.count <= 256, !model.id.utf8.contains(0),
                  !model.title.isEmpty, model.title.utf8.count <= 512, !model.title.utf8.contains(0),
                  (model.resolvedModel?.utf8.count ?? 0) <= 256,
                  model.resolvedModel?.utf8.contains(0) != true,
                  model.reasoningEfforts.count <= 32,
                  Set(model.reasoningEfforts).count == model.reasoningEfforts.count,
                  ids.insert(model.id).inserted else { throw .badRequest }
            for effort in model.reasoningEfforts { try effort.validate() }
            try model.defaultReasoningEffort?.validate()
        }
    }
}
