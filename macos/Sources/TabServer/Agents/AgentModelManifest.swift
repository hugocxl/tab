import Foundation
import TabProtocol

/// How well Tab works with a release of a provider's CLI.
enum AgentCompatibilityTier: String, Codable, Sendable, Comparable {
    /// Works fully.
    case supported
    /// Works, with features missing or degraded.
    case graceful
    /// Older or newer than Tab's integration; conversations may fail.
    case unsupported
    /// Known not to work: Tab won't start it or update to it.
    case broken
    /// No policy names the release.
    case unknown

    private var rank: Int {
        switch self {
        case .supported: 0
        case .unknown: 1
        case .graceful: 2
        case .unsupported: 3
        case .broken: 4
        }
    }

    static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }
}

/// A version range in the npm style Tab's manifest uses: comparators separated by spaces must
/// all hold (`>=1.2.0 <2.0.0`), and alternatives are separated by `||`.
struct AgentVersionRange: Sendable, Equatable {
    private struct Comparator: Sendable, Equatable {
        var operation: String
        var version: String
    }

    private var alternatives: [[Comparator]]

    /// Nil for a range that doesn't parse, which a manifest then fails validation for.
    init?(_ text: String) {
        var alternatives: [[Comparator]] = []
        for part in text.components(separatedBy: "||") {
            var comparators: [Comparator] = []
            for token in part.split(whereSeparator: \.isWhitespace) {
                let token = String(token)
                if token == "*" { continue }
                let operation = ["<=", ">=", "<", ">", "="].first { token.hasPrefix($0) } ?? "="
                let version = String(token.dropFirst(operation == "=" && !token.hasPrefix("=") ? 0 : operation.count))
                guard AgentProviderVersion.find(in: version) == version else { return nil }
                comparators.append(Comparator(operation: operation, version: version))
            }
            alternatives.append(comparators)
        }
        guard !alternatives.isEmpty else { return nil }
        self.alternatives = alternatives
    }

    func contains(_ version: String) -> Bool {
        alternatives.contains { comparators in
            comparators.allSatisfy { comparator in
                let order = AgentProviderVersion.compare(version, comparator.version)
                switch comparator.operation {
                case "<": return order == .orderedAscending
                case "<=": return order != .orderedDescending
                case ">": return order == .orderedDescending
                case ">=": return order != .orderedAscending
                default: return order == .orderedSame
                }
            }
        }
    }
}

/// The models Tab knows about and the provider releases it works with, as one JSON document.
struct AgentModelManifestData: Codable, Sendable, Equatable {
    struct Range: Codable, Sendable, Equatable {
        var range: String
        var status: AgentCompatibilityTier
    }

    /// The releases of one provider kind that one range of Tab versions works with.
    struct Policy: Codable, Sendable, Equatable {
        /// The provider kind's raw value, such as `pi`.
        var provider: String
        /// The Tab versions the policy is for; nil for every one.
        var tabRange: String?
        /// The releases Tab recommends.
        var recommendedRange: String?
        /// The first range that holds a release decides its tier.
        var ranges: [Range]
    }

    enum ModelStatus: String, Codable, Sendable {
        case current, legacy
    }

    struct Model: Codable, Sendable, Equatable {
        var slug: String
        var name: String
        var shortName: String?
        var aliases: [String]?
        var status: ModelStatus
        /// When the model came out, as an ISO 8601 date or timestamp.
        var releasedAt: String?
        var contextWindow: Int?
        var tier: AgentModelTier?
        var strengths: [String]?
    }

    struct Catalog: Codable, Sendable, Equatable {
        /// The model a new conversation of the kind uses.
        var defaultModel: String?
        /// The context window of a model that doesn't name its own.
        var defaultContextWindow: Int?
        var models: [Model]
    }

    var version: Int
    /// When the manifest was written. A cache older than the bundled manifest is never used.
    var updatedAt: Date?
    var compatibility: [Policy]
    var providers: [String: Catalog]

    struct Invalid: LocalizedError {
        var reason: String
        var errorDescription: String? { "The model manifest is invalid: \(reason)." }
    }

    /// Throws unless the manifest is version 1, its ranges parse, no catalog repeats a slug or
    /// alias, and each default names one of its models.
    func validate() throws {
        guard version == 1 else { throw Invalid(reason: "version \(version) isn't 1") }
        for policy in compatibility {
            guard !policy.provider.isEmpty, !policy.ranges.isEmpty else { throw Invalid(reason: "a policy has no provider or ranges") }
            for range in policy.ranges where AgentVersionRange(range.range) == nil {
                throw Invalid(reason: "\(range.range) isn't a version range")
            }
            for text in [policy.tabRange, policy.recommendedRange].compactMap({ $0 }) where AgentVersionRange(text) == nil {
                throw Invalid(reason: "\(text) isn't a version range")
            }
        }
        for (provider, catalog) in providers {
            var names = Set<String>()
            for model in catalog.models {
                guard !model.slug.trimmingCharacters(in: .whitespaces).isEmpty,
                      !model.name.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw Invalid(reason: "a \(provider) model has no slug or name")
                }
                for name in [model.slug] + (model.aliases ?? []) where !names.insert(name).inserted {
                    throw Invalid(reason: "\(provider) names \(name) twice")
                }
            }
            if let chosen = catalog.defaultModel, !catalog.models.contains(where: { $0.slug == chosen }) {
                throw Invalid(reason: "\(provider)'s default \(chosen) isn't one of its models")
            }
        }
    }

    static func decode(_ data: Data) throws -> AgentModelManifestData {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(AgentModelManifestData.self, from: data)
        try manifest.validate()
        return manifest
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// The policy for `kind` that holds for Tab `appVersion` (every policy when nil).
    func policy(_ kind: AgentChatProvider, appVersion: String?) -> Policy? {
        compatibility.first { policy in
            guard policy.provider == kind.rawValue else { return false }
            guard let appVersion, let range = policy.tabRange.flatMap(AgentVersionRange.init) else { return true }
            return range.contains(appVersion)
        }
    }

    func tier(_ kind: AgentChatProvider, version: String, appVersion: String?) -> AgentCompatibilityTier? {
        guard let policy = policy(kind, appVersion: appVersion) else { return nil }
        return policy.ranges.first { AgentVersionRange($0.range)?.contains(version) == true }?.status ?? .unknown
    }
}

/// What the manifest says about a provider's installed CLI and its latest release.
struct AgentCompatibilityAssessment: Sendable, Equatable {
    var installed: AgentCompatibilityTier
    var latest: AgentCompatibilityTier?
    /// Why Tab won't start the installed CLI; nil when it will.
    var launchRefusal: String?
    /// Why Tab won't update to the latest release; nil when it will.
    var updateRefusal: String?
    /// A sentence for the provider's status, when there is something to say.
    var note: String?
}

/// The bundled model manifest, refreshed from the web at most hourly (five minutes after a
/// failed try) and cached on disk. A refreshed or cached manifest replaces the bundled one only
/// when it is at least as new, so a stale cache never takes back what a newer Tab ships.
final class AgentModelManifest: @unchecked Sendable {
    static let remoteURL = URL(string: "https://hugocxl.github.io/tab/agents/model-manifest.json")!
    static let refreshInterval: TimeInterval = 60 * 60
    static let retryInterval: TimeInterval = 5 * 60
    /// How long a model counts as new.
    static let newModelPeriod: TimeInterval = 7 * 24 * 60 * 60
    static let maxBytes = 1 << 20

    static let shared = AgentModelManifest(cacheURL: AgentModelManifest.defaultCacheURL,
                                           fetch: { try await AgentModelManifest.download() })

    private let lock = NSLock()
    private let bundled: AgentModelManifestData
    private var current: AgentModelManifestData
    private let cacheURL: URL?
    private let fetch: (@Sendable () async throws -> Data)?
    private let now: @Sendable () -> Date
    private let appVersion: String?
    private var lastAttempt: Date?
    private var lastSuccess: Date?
    private var refreshing = false

    init(bundled: AgentModelManifestData = AgentModelManifest.bundledManifest, cacheURL: URL?,
         fetch: (@Sendable () async throws -> Data)?, appVersion: String? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.bundled = bundled
        self.cacheURL = cacheURL
        self.fetch = fetch
        self.now = now
        self.appVersion = appVersion
        current = bundled
        if let cacheURL, let data = try? Data(contentsOf: cacheURL), data.count <= Self.maxBytes,
           let cached = try? AgentModelManifestData.decode(data), Self.isAtLeastAsNew(cached, bundled) {
            current = cached
        }
    }

    static var defaultCacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Tab", isDirectory: true).appendingPathComponent("model-manifest.json")
    }

    /// The manifest in use.
    var manifest: AgentModelManifestData { lock.withLock { current } }

    static func isAtLeastAsNew(_ candidate: AgentModelManifestData, _ baseline: AgentModelManifestData) -> Bool {
        guard let baselineDate = baseline.updatedAt else { return true }
        guard let candidateDate = candidate.updatedAt else { return false }
        return candidateDate >= baselineDate
    }

    // MARK: Refreshing

    /// Fetches the manifest unless it was fetched within the hour, or tried within five minutes.
    /// Returns whether a newer manifest is now in use.
    @discardableResult
    func refresh(force: Bool = false) async -> Bool {
        guard let fetch else { return false }
        let due: Bool = lock.withLock {
            let time = now()
            if refreshing { return false }
            if !force {
                if let lastSuccess, time.timeIntervalSince(lastSuccess) < Self.refreshInterval { return false }
                if let lastAttempt, time.timeIntervalSince(lastAttempt) < Self.retryInterval { return false }
            }
            refreshing = true
            lastAttempt = time
            return true
        }
        guard due else { return false }
        let data = try? await fetch()
        return lock.withLock {
            refreshing = false
            guard let data, data.count <= Self.maxBytes, let fetched = try? AgentModelManifestData.decode(data) else { return false }
            lastSuccess = now()
            guard Self.isAtLeastAsNew(fetched, current), fetched != current else { return false }
            current = fetched
            if let cacheURL {
                try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fetched.encoded().write(to: cacheURL, options: .atomic)
            }
            return true
        }
    }

    static func download() async throws -> Data {
        var request = URLRequest(url: remoteURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    // MARK: Compatibility

    /// The tier of `version`: the current manifest's policy, else the bundled one's.
    func tier(_ kind: AgentChatProvider, version: String?) -> AgentCompatibilityTier {
        guard let version else { return .unknown }
        let manifest = manifest
        return manifest.tier(kind, version: version, appVersion: appVersion)
            ?? bundled.tier(kind, version: version, appVersion: appVersion) ?? .unknown
    }

    /// What Tab does with the installed CLI and the latest release of `kind`.
    func assess(_ kind: AgentChatProvider, name: String? = nil, installed: String?, latest: String?) -> AgentCompatibilityAssessment {
        let title = name ?? kind.name
        let installedTier = tier(kind, version: installed)
        let latestTier = latest.map { tier(kind, version: $0) }
        var assessment = AgentCompatibilityAssessment(installed: installedTier, latest: latestTier)
        var notes: [String] = []
        let version = installed ?? ""
        switch installedTier {
        case .broken:
            assessment.launchRefusal = "\(title) \(version) is known not to work with Tab. Update it from Settings › Agents, or install another version."
            notes.append(assessment.launchRefusal ?? "")
        case .unsupported:
            notes.append("\(title) \(version) isn't supported by this version of Tab. Conversations may fail until it is updated.")
        case .graceful:
            notes.append("\(title) \(version) works with Tab, but some features need a newer version.")
        case .supported, .unknown:
            break
        }
        if let latest, latestTier == .broken {
            assessment.updateRefusal = "\(title) \(latest) is known not to work with Tab, so Tab won't update to it. Wait for a later release."
            notes.append(assessment.updateRefusal ?? "")
        }
        assessment.note = notes.isEmpty ? nil : notes.joined(separator: " ")
        return assessment
    }

    // MARK: Models

    /// What the manifest knows about `model`, by slug or alias.
    func model(_ kind: AgentChatProvider, _ slug: String) -> AgentModelManifestData.Model? {
        let catalog = manifest.providers[kind.rawValue] ?? bundled.providers[kind.rawValue]
        return catalog?.models.first { $0.slug == slug || ($0.aliases ?? []).contains(slug) }
    }

    /// Whether `model` came out in the last seven days.
    func isNew(_ model: AgentModelManifestData.Model) -> Bool {
        guard let releasedAt = model.releasedAt, let date = Self.date(releasedAt) else { return false }
        let age = now().timeIntervalSince(date)
        return age >= 0 && age < Self.newModelPeriod
    }

    /// The context window of `slug`: its own, else its kind's default.
    func contextWindow(_ kind: AgentChatProvider, _ slug: String) -> Int? {
        model(kind, slug)?.contextWindow ?? (manifest.providers[kind.rawValue] ?? bundled.providers[kind.rawValue])?.defaultContextWindow
    }

    /// The model a new conversation of `kind` uses, when the manifest names one.
    func defaultModel(_ kind: AgentChatProvider) -> String? {
        (manifest.providers[kind.rawValue] ?? bundled.providers[kind.rawValue])?.defaultModel
    }

    /// Capability tier of `slug`: from the manifest, else inferred from its name.
    func modelTier(_ kind: AgentChatProvider, _ slug: String) -> AgentModelTier {
        if let tier = model(kind, slug)?.tier { return tier }
        return Self.inferredTier(slug)
    }

    /// Strengths of `slug`, from the manifest when listed.
    func modelStrengths(_ kind: AgentChatProvider, _ slug: String) -> [String] {
        model(kind, slug)?.strengths ?? []
    }

    /// Heuristic tier for models not listed in the manifest.
    static func inferredTier(_ slug: String) -> AgentModelTier {
        let lower = slug.lowercased()
        let fastTokens = ["haiku", "mini", "flash", "lite", "nano", "fast", "small", "spark"]
        if fastTokens.contains(where: { lower.contains($0) }) { return .fast }
        let frontierTokens = ["opus", "fable", "pro", "heavy", "max", "ultra", "o3", "o4", "deep", "reasoner", "r1", "neon"]
        if frontierTokens.contains(where: { lower.contains($0) }) { return .frontier }
        return .balanced
    }

    /// Fills `tier`, `strengths` and `contextWindow` on each descriptor without changing its order or title.
    func enrich(_ models: [AgentModelDescriptor], kind: AgentChatProvider) -> [AgentModelDescriptor] {
        models.map { descriptor in
            var descriptor = descriptor
            let lookup = descriptor.resolvedModel ?? descriptor.id
            if descriptor.tier == nil {
                descriptor.tier = model(kind, descriptor.id)?.tier
                    ?? model(kind, lookup)?.tier
                    ?? Self.inferredTier(lookup)
            }
            if descriptor.strengths == nil {
                let strengths = model(kind, descriptor.id)?.strengths ?? model(kind, lookup)?.strengths
                if let strengths, !strengths.isEmpty { descriptor.strengths = strengths }
            }
            if descriptor.contextWindow == nil {
                descriptor.contextWindow = contextWindow(kind, descriptor.id) ?? contextWindow(kind, lookup)
            }
            return descriptor
        }
    }

    /// `models` named as the manifest names them, current ones before legacy ones (in their
    /// own order otherwise), with "New" after a model that came out this week.
    func decorate(_ models: [AgentModelDescriptor], kind: AgentChatProvider) -> [AgentModelDescriptor] {
        var current: [AgentModelDescriptor] = []
        var legacy: [AgentModelDescriptor] = []
        for var descriptor in models {
            guard let known = model(kind, descriptor.id) else { current.append(descriptor); continue }
            if descriptor.title == descriptor.id || descriptor.title.isEmpty { descriptor.title = known.name }
            if isNew(known), !descriptor.title.hasSuffix(" (New)") { descriptor.title += " (New)" }
            if known.status == .legacy { legacy.append(descriptor) } else { current.append(descriptor) }
        }
        return enrich(current + legacy, kind: kind)
    }

    static func date(_ text: String) -> Date? {
        let full = ISO8601DateFormatter()
        if let date = full.date(from: text) { return date }
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        return day.date(from: text)
    }

    // MARK: Bundled

    static let bundledManifest: AgentModelManifestData = {
        do { return try AgentModelManifestData.decode(Data(bundledJSON.utf8)) } catch {
            preconditionFailure("The bundled model manifest is invalid: \(error)")
        }
    }()

    static let bundledJSON = #"""
    {
      "version": 1,
      "updatedAt": "2026-12-08T00:00:00Z",
      "compatibility": [
        { "provider": "claude", "recommendedRange": ">=2.1.301",
          "ranges": [ { "range": ">=2.1.280", "status": "supported" },
                      { "range": ">=2.1.111 <2.1.280", "status": "graceful" },
                      { "range": "<2.1.111", "status": "unsupported" } ] },
        { "provider": "codex", "recommendedRange": ">=0.159.0",
          "ranges": [ { "range": ">=0.156.0", "status": "supported" },
                      { "range": ">=0.149.0 <0.156.0", "status": "graceful" },
                      { "range": "<0.149.0", "status": "unsupported" } ] },
        { "provider": "opencode", "recommendedRange": ">=1.14.19",
          "ranges": [ { "range": ">=1.0.0", "status": "supported" },
                      { "range": "<1.0.0", "status": "unsupported" } ] },
        { "provider": "antigravity", "recommendedRange": ">=1.5.1",
          "ranges": [ { "range": ">=1.5.1", "status": "supported" },
                      { "range": "<1.5.1", "status": "unsupported" } ] },
        { "provider": "gemini",
          "ranges": [ { "range": ">=0.36.0", "status": "supported" },
                      { "range": "<0.36.0", "status": "unsupported" } ] },
        { "provider": "grok",
          "ranges": [ { "range": ">=1.0.13", "status": "supported" },
                      { "range": "<1.0.13", "status": "unsupported" } ] },
        { "provider": "kiro",
          "ranges": [ { "range": ">=2.27.0", "status": "supported" },
                      { "range": "<2.27.0", "status": "unsupported" } ] },
        { "provider": "pi", "recommendedRange": ">=1.0.0",
          "ranges": [ { "range": ">=0.84.3", "status": "supported" },
                      { "range": "<0.84.3", "status": "broken" } ] }
      ],
      "providers": {
        "claude": {
          "defaultModel": "claude-opus-5-5",
          "defaultContextWindow": 200000,
          "models": [
            { "slug": "claude-fable-5-2", "name": "Claude Fable 5.2", "shortName": "Fable 5.2",
              "aliases": ["fable"], "status": "current", "tier": "frontier", "strengths": ["reasoning", "coding", "review"] },
            { "slug": "claude-opus-5-5", "name": "Claude Opus 5.5", "shortName": "Opus 5.5",
              "aliases": ["opus", "opus-5.5", "claude-opus-5.5"], "status": "current", "tier": "frontier", "strengths": ["reasoning", "coding", "review"] },
            { "slug": "claude-sonnet-5-5", "name": "Claude Sonnet 5.5", "shortName": "Sonnet 5.5",
              "aliases": ["sonnet", "sonnet-5.5", "claude-sonnet-5.5"], "status": "current", "tier": "balanced", "strengths": ["coding", "research"] },
            { "slug": "claude-haiku-5-5", "name": "Claude Haiku 5.5", "shortName": "Haiku 5.5",
              "aliases": ["haiku", "haiku-5.5", "claude-haiku-5.5"], "status": "current", "tier": "fast", "strengths": ["fast", "triage"] }
          ]
        },
        "codex": {
          "defaultContextWindow": 272000,
          "models": [
            { "slug": "gpt-5.5", "name": "GPT-5.5", "status": "legacy", "tier": "balanced", "strengths": ["coding", "reasoning"] },
            { "slug": "gpt-5.4-mini", "name": "GPT-5.4 Mini", "status": "legacy", "tier": "fast", "strengths": ["fast", "coding"] }
          ]
        },
        "pi": {
          "defaultContextWindow": 128000,
          "models": []
        }
      }
    }
    """#
}
