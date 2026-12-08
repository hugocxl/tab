import CryptoKit
import Foundation
import TabProtocol

// An ACP agent advertises reasoning levels and other per-model options only for the model a
// session runs, so the model menu would show levels for that one model alone. Discovery
// switches a probe session through the other models, a few at a time and favorites first,
// to learn theirs; live sessions correct them as they run. Behavioral reference: the
// provider source's packages/provider-acp-registry (learnedModelOptions.ts).

enum AcpLearnedModelOptions {
    /// One option a model has, as its session reported it.
    struct Option: Codable, Equatable, Sendable {
        var id: String
        var name: String?
        var category: String?
        var current: String?
        var choices: [String]
    }

    /// How many models one discovery learns, so a menu isn't held up by a long list.
    static let batchSize = 4

    /// The lowercase hex SHA-256 of the parts, each ended by a unit separator.
    static func hash(_ parts: [String]) -> String {
        let joined = parts.map { $0 + "\u{1f}" }.joined()
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The categories an agent reports for one model only.
    static let modelCategories: Set<String> = ["thought_level", "thinking", "model_config"]

    /// The options the session reports for its current model, or nil when it reports none:
    /// an empty list without a model select is a placeholder, not a statement about the model.
    static func current(_ options: AcpSessionOptions) -> (model: String, options: [Option])? {
        guard let model = options.model, !model.isEmpty else { return nil }
        guard !options.configOptions.isEmpty || options.option("model") != nil else { return nil }
        let effortID = options.effortOption?.id
        let reported = options.configOptions.filter { option in
            option.type == "select" && (option.id == effortID || modelCategories.contains(option.category ?? ""))
        }
        return (model, reported.map { Option(id: $0.id, name: $0.name, category: $0.category, current: $0.current,
                                             choices: $0.choices.map(\.id)) })
    }

    /// Visible models nothing has reported options for: favorites first, then the agent's
    /// order. The session's own model and the default entry are left out: the levels a
    /// session lists are its current model's, which the menu otherwise shows for every model.
    static func modelsToDiscover(_ models: [AgentModelDescriptor], favorites: [String] = [], hidden: Set<String> = [],
                                 learned: [String: [Option]], current: String?) -> [String] {
        func rank(_ list: [String]) -> [String: Int] {
            Dictionary(list.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        }
        let favorite = rank(favorites)
        let catalog = rank(models.map(\.id))
        return models
            .filter { $0.id != current && !$0.isDefault && !hidden.contains($0.id) && learned[$0.id] == nil }
            .map(\.id)
            .sorted { (favorite[$0] ?? .max, catalog[$0] ?? .max) < (favorite[$1] ?? .max, catalog[$1] ?? .max) }
    }

    /// The models to learn now, at most `batchSize`.
    static func batch(_ models: [String]) -> [String] { Array(models.prefix(batchSize)) }

    /// Descriptors with each model's own learned levels in place of the session's: a model
    /// learned to have none offers none.
    static func apply(_ learned: [String: [Option]], to models: [AgentModelDescriptor]) -> [AgentModelDescriptor] {
        guard !learned.isEmpty else { return models }
        return models.map { model in
            guard let options = learned[model.id] else { return model }
            let effort = options.first(where: { $0.category == "thought_level" || $0.category == "thinking" })
                ?? options.first(where: { $0.id == KiroAcp.effortConfigID })
            let levels = (effort?.choices ?? []).filter { $0 != "default" && $0 != "auto" }
                .map(AgentReasoningEffort.init(rawValue:)).filter { (try? $0.validate()) != nil }
            var updated = model
            updated.reasoningEfforts = levels
            updated.defaultReasoningEffort = effort?.current.flatMap { $0 == "default" ? nil : AgentReasoningEffort(rawValue: $0) }
                .flatMap { levels.contains($0) ? $0 : nil }
            return (try? AgentModelCatalogReply(models: [updated]).validate()) == nil ? model : updated
        }
    }
}

/// Per-model options on disk, trusted only for the agent version they were read from and the
/// settings it ran with: the file is named for a hash of the settings, and holds the version.
/// A live session replaces a model's entry; discovery only fills models nothing reported yet.
final class AcpLearnedModelOptionsStore: @unchecked Sendable {
    enum Source { case live, discovered }

    private struct Stored: Codable {
        var binding: String
        var version: String?
        var models: [String: [AcpLearnedModelOptions.Option]]
    }

    let url: URL
    private let binding: String
    private let lock = NSLock()
    private var version: String?
    private var models: [String: [AcpLearnedModelOptions.Option]] = [:]
    /// What the file held, used once the agent's version is known to match it.
    private var saved: Stored?

    /// - Parameter settings: What identifies the agent as run: its provider ID, executable and arguments.
    init(directory: URL, settings: [String]) {
        binding = AcpLearnedModelOptions.hash(settings)
        url = directory.appendingPathComponent("acp-model-options-\(binding.prefix(32)).json")
        if let data = try? Data(contentsOf: url), data.count <= 4 * 1024 * 1024,
           let stored = try? JSONDecoder().decode(Stored.self, from: data), stored.binding == binding {
            saved = stored
        }
    }

    /// The options learned so far, by model.
    var learned: [String: [AcpLearnedModelOptions.Option]] { lock.withLock { models } }

    /// Sets the agent's version: what the file kept for that version comes back; what was
    /// learned before the version was known came from this same binary and stays.
    func setVersion(_ newVersion: String?) {
        guard let newVersion else { return }
        let changed: Stored? = lock.withLock {
            guard newVersion != version else { return nil }
            let learnedThisRun = version == nil ? models : [:]
            let stored = saved?.version == newVersion ? saved?.models ?? [:] : [:]
            models = stored.merging(learnedThisRun) { _, new in new }
            version = newVersion
            saved = nil
            return Stored(binding: binding, version: version, models: models)
        }
        if let changed { persist(changed) }
    }

    /// Notes a model's options. Says whether anything changed.
    @discardableResult
    func learn(model: String, options: [AcpLearnedModelOptions.Option], source: Source) -> Bool {
        let changed: Stored? = lock.withLock {
            if let existing = models[model], source == .discovered || existing == options { return nil }
            models[model] = options
            if models.count > 512, let first = models.keys.sorted().first(where: { $0 != model }) { models.removeValue(forKey: first) }
            return Stored(binding: binding, version: version, models: models)
        }
        if let changed { persist(changed) }
        return changed != nil
    }

    func clear() {
        lock.withLock {
            models = [:]
            saved = nil
        }
        try? FileManager.default.removeItem(at: url)
    }

    private func persist(_ stored: Stored) {
        guard let data = try? JSONEncoder().encode(stored) else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            ServerLog.info("Couldn't save ACP model options: \(error.localizedDescription)")
        }
    }
}
