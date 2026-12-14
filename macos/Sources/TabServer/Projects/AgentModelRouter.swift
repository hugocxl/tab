import Foundation
import TabCore
import TabProtocol

/// What `AgentModelRouter` needs to pick a provider, model and reasoning effort for a project thread or failover.
struct ModelRouteRequest: Sendable {
    var project: ProjectId
    var config: ProjectConfig
    var profile: ProjectModelProfile?
    var provider: AgentChatProvider?
    var providerID: String?
    var model: String?
    var effort: AgentReasoningEffort?
    /// Provider IDs or kinds to exclude (e.g. author's provider for review).
    var excludeProviders: [String] = []
    /// Provider configs whose signed-in accounts must not be picked (used for rate-limit failover).
    var excludeAccountsOf: [AgentProviderConfig] = []
    /// Prefer a different provider kind than this one (used for `.review` profile).
    var preferDifferentKindFrom: AgentChatProvider?
}

/// The resolved provider, model and effort for a thread or failover, with a plain explanation.
struct ModelRouteDecision: Sendable, Equatable {
    var provider: AgentChatProvider
    var providerID: String?
    var model: String?
    var effort: AgentReasoningEffort?
    var profile: ProjectModelProfile?
    var reason: String
}

/// Picks providers, models and efforts across all configured accounts using live health,
/// subscription quota headroom and model manifest capability tiers.
struct AgentModelRouter: Sendable {
    var providersState: @Sendable () -> AgentProvidersState
    var usageLimits: @Sendable () async -> [AgentUsageLimits]
    var models: @Sendable (RepositoryId, AgentProviderConfig) async -> [AgentModelDescriptor]
    var activeThreadCounts: @Sendable () -> [String: Int]
    var manifest: AgentModelManifest
    var now: @Sendable () -> Date

    init(providersState: @escaping @Sendable () -> AgentProvidersState,
         usageLimits: @escaping @Sendable () async -> [AgentUsageLimits],
         models: @escaping @Sendable (RepositoryId, AgentProviderConfig) async -> [AgentModelDescriptor],
         activeThreadCounts: @escaping @Sendable () -> [String: Int] = { [:] },
         manifest: AgentModelManifest = .shared,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.providersState = providersState
        self.usageLimits = usageLimits
        self.models = models
        self.activeThreadCounts = activeThreadCounts
        self.manifest = manifest
        self.now = now
    }

    /// Resolves a route for a new thread, throwing a user-facing `ServiceError` if no eligible provider can run it.
    func route(_ request: ModelRouteRequest) async throws -> ModelRouteDecision {
        let state = providersState()
        let configs = state.settings.providers
        let limits = await usageLimits()
        let timestamp = now()

        // 1. Explicit provider or providerID request.
        if request.provider != nil || request.providerID != nil {
            return try await routeExplicit(request, state: state, configs: configs, limits: limits, now: timestamp)
        }

        // 2. Dynamic / profile routing when a profile is named or the project runs in dynamic mode.
        if request.profile != nil || request.config.routing.mode == .dynamic {
            let profile = request.profile ?? request.config.routing.defaultProfile
            return try await routeDynamic(request, profile: profile, state: state, configs: configs, limits: limits, now: timestamp)
        }

        // 3. Fixed mode: use project's thread defaults, validating health/usage and falling back on limit if enabled.
        return try await routeFixed(request, state: state, configs: configs, limits: limits, now: timestamp)
    }

    /// Picks a failover provider/model after `current` hit a usage limit, strictly avoiding any
    /// provider sharing sign-in with `failedConfigs`. Returns nil when no healthy candidate has room.
    func failover(project: ProjectId, config: ProjectConfig, current: AgentProviderConfig,
                  currentModel: String?, currentEffort: AgentReasoningEffort?,
                  profile: ProjectModelProfile?, failedConfigs: [AgentProviderConfig]) async -> ModelRouteDecision? {
        let excludedAccounts = failedConfigs.contains(where: { $0.id == current.id })
            ? failedConfigs : failedConfigs + [current]
        let state = providersState()
        let configs = state.settings.providers
        let limits = await usageLimits()
        let timestamp = now()
        let targetProfile = profile ?? inferredProfile(from: currentModel, kind: current.kind) ?? config.routing.defaultProfile
        let pool = eligiblePool(for: config, configs: configs, excludeProviders: [], excludeAccountsOf: excludedAccounts)
        let request = ModelRouteRequest(
            project: project, config: config, profile: targetProfile,
            model: nil, effort: currentEffort, excludeAccountsOf: excludedAccounts)
        if let decision = await pickBestCandidate(
            for: request, profile: targetProfile, pool: pool,
            state: state, configs: configs, limits: limits, now: timestamp,
            prefix: "failover from \(current.title)") {
            return decision
        }
        return nil
    }

    // MARK: Explicit

    private func routeExplicit(_ request: ModelRouteRequest, state: AgentProvidersState,
                               configs: [AgentProviderConfig], limits: [AgentUsageLimits],
                               now: Date) async throws -> ModelRouteDecision {
        // When a specific provider ID is named, honor it strictly.
        if let id = request.providerID {
            guard let config = configs.first(where: { $0.id == id && (request.provider == nil || $0.kind == request.provider) }) else {
                // Fall back to the requested kind if no server providers are configured yet (e.g., minimal test servers).
                if configs.isEmpty, let kind = request.provider {
                    return ModelRouteDecision(provider: kind, providerID: nil, model: request.model,
                                              effort: request.effort, profile: request.profile,
                                              reason: "explicit · \(kind.name)")
                }
                throw ServiceError(.badRequest, "Provider \(id) is not configured on this server.")
            }
            if let refusal = refusal(config, health: state.health(config.id),
                                     usage: Self.usage(for: config, in: limits, providers: configs),
                                     model: request.model, now: now) {
                throw ServiceError(.badRequest, refusal)
            }
            let model = request.model
            let effort = request.effort
            return ModelRouteDecision(
                provider: config.kind, providerID: config.isBuiltIn ? nil : config.id,
                model: model, effort: effort, profile: request.profile,
                reason: Self.describe("explicit", config: config, model: model, usage: Self.usage(for: config, in: limits, providers: configs), now: now))
        }

        // Only a provider kind was named: pick the first ready account of that kind with headroom.
        guard let kind = request.provider else {
            throw ServiceError(.badRequest, "No provider was specified.")
        }
        let matching = configs.filter { $0.kind == kind && $0.enabled }
        if matching.isEmpty {
            // Minimal test servers may have an empty provider store; preserve direct kind launch.
            if configs.isEmpty {
                return ModelRouteDecision(provider: kind, providerID: nil, model: request.model,
                                          effort: request.effort, profile: request.profile,
                                          reason: "explicit · \(kind.name)")
            }
            throw ServiceError(.badRequest, "\(kind.name) is not enabled on this server.")
        }
        var firstRefusal: String?
        var candidates: [(config: AgentProviderConfig, used: Double, index: Int)] = []
        for (index, config) in matching.enumerated() {
            let usage = Self.usage(for: config, in: limits, providers: configs)
            if let reason = refusal(config, health: state.health(config.id), usage: usage, model: request.model, now: now) {
                firstRefusal = firstRefusal ?? reason
                continue
            }
            let used = Self.maxUsedPercent(usage, model: request.model, now: now) ?? 0
            candidates.append((config, used, index))
        }
        guard let best = candidates.min(by: { a, b in
            let aHot = a.used >= Double(request.config.routing.softUsageThreshold)
            let bHot = b.used >= Double(request.config.routing.softUsageThreshold)
            if aHot != bHot { return !aHot }
            return a.index < b.index
        }) else {
            throw ServiceError(.badRequest, firstRefusal ?? "\(kind.name) cannot start a thread right now.")
        }
        return ModelRouteDecision(
            provider: best.config.kind, providerID: best.config.isBuiltIn ? nil : best.config.id,
            model: request.model, effort: request.effort, profile: request.profile,
            reason: Self.describe("explicit", config: best.config, model: request.model,
                                  usage: Self.usage(for: best.config, in: limits, providers: configs), now: now))
    }

    // MARK: Dynamic

    private func routeDynamic(_ request: ModelRouteRequest, profile: ProjectModelProfile,
                              state: AgentProvidersState, configs: [AgentProviderConfig],
                              limits: [AgentUsageLimits], now: Date) async throws -> ModelRouteDecision {
        // Minimal server without configured providers falls back to Claude built-in.
        if configs.isEmpty {
            return ModelRouteDecision(provider: request.config.threadProvider ?? .claude,
                                      providerID: request.config.threadProviderID,
                                      model: request.model ?? request.config.threadModel,
                                      effort: request.effort ?? request.config.threadEffort,
                                      profile: profile, reason: "\(profile.rawValue) · default")
        }
        let pool = eligiblePool(for: request.config, configs: configs,
                                excludeProviders: request.excludeProviders,
                                excludeAccountsOf: request.excludeAccountsOf)
        if let decision = await pickBestCandidate(
            for: request, profile: profile, pool: pool,
            state: state, configs: configs, limits: limits, now: now,
            prefix: profile.rawValue) {
            return decision
        }
        // If exclusions left nothing (e.g. review excluded the only available provider), relax kind exclusion once.
        if !request.excludeProviders.isEmpty {
            let relaxed = eligiblePool(for: request.config, configs: configs,
                                       excludeProviders: [], excludeAccountsOf: request.excludeAccountsOf)
            if let decision = await pickBestCandidate(
                for: request, profile: profile, pool: relaxed,
                state: state, configs: configs, limits: limits, now: now,
                prefix: "\(profile.rawValue) (relaxed exclusion)") {
                return decision
            }
        }
        let reasons = pool.compactMap { config in
            refusal(config, health: state.health(config.id),
                    usage: Self.usage(for: config, in: limits, providers: configs),
                    model: request.model, now: now)
        }
        throw ServiceError(.badRequest, reasons.first ?? "No enabled provider in this project's pool can run a thread right now.")
    }

    // MARK: Fixed

    private func routeFixed(_ request: ModelRouteRequest, state: AgentProvidersState,
                            configs: [AgentProviderConfig], limits: [AgentUsageLimits],
                            now: Date) async throws -> ModelRouteDecision {
        let defaultProvider = request.config.threadProvider
        let defaultID = request.config.threadProviderID
        let defaultModel = request.model ?? request.config.threadModel
        let defaultEffort = request.effort ?? request.config.threadEffort

        let primary: AgentProviderConfig?
        if let defaultID, let found = configs.first(where: { $0.id == defaultID && (defaultProvider == nil || $0.kind == defaultProvider) }) {
            primary = found
        } else if let defaultProvider, let found = configs.first(where: { $0.kind == defaultProvider && $0.enabled }) {
            primary = found
        } else {
            primary = configs.first(where: \.enabled)
        }

        guard let primary else {
            let kind = defaultProvider ?? .claude
            if configs.isEmpty {
                return ModelRouteDecision(provider: kind, providerID: defaultID, model: defaultModel,
                                          effort: defaultEffort, profile: nil, reason: "default · \(kind.name)")
            }
            throw ServiceError(.badRequest, "No provider is enabled on this server.")
        }

        let primaryUsage = Self.usage(for: primary, in: limits, providers: configs)
        if let refusal = refusal(primary, health: state.health(primary.id), usage: primaryUsage, model: defaultModel, now: now) {
            // In fixed mode with failover enabled, automatically fail over to another eligible provider in the pool.
            if request.config.routing.rateLimitPolicy == .failoverThenWait,
               let fallback = await failover(project: request.project, config: request.config,
                                             current: primary, currentModel: defaultModel,
                                             currentEffort: defaultEffort, profile: nil, failedConfigs: [primary]) {
                return fallback
            }
            throw ServiceError(.badRequest, refusal)
        }

        return ModelRouteDecision(
            provider: primary.kind, providerID: primary.isBuiltIn ? nil : primary.id,
            model: defaultModel, effort: defaultEffort, profile: nil,
            reason: Self.describe("default", config: primary, model: defaultModel, usage: primaryUsage, now: now))
    }

    // MARK: Candidate scoring

    private func eligiblePool(for config: ProjectConfig, configs: [AgentProviderConfig],
                              excludeProviders: [String],
                              excludeAccountsOf: [AgentProviderConfig]) -> [AgentProviderConfig] {
        let excluded = Set(excludeProviders.map { $0.lowercased() })
        let ordered: [AgentProviderConfig]
        if let allowed = config.routing.allowedProviders, !allowed.isEmpty {
            ordered = allowed.compactMap { id in configs.first { $0.id == id && $0.enabled } }
        } else {
            ordered = configs.filter(\.enabled)
        }
        return ordered.filter { candidate in
            if excluded.contains(candidate.id.lowercased()) || excluded.contains(candidate.kind.rawValue.lowercased()) {
                return false
            }
            if excludeAccountsOf.contains(where: { candidate.id == $0.id || candidate.sharesSignIn(with: $0) }) {
                return false
            }
            return true
        }
    }

    private struct ScoredCandidate {
        var config: AgentProviderConfig
        var model: String?
        var effort: AgentReasoningEffort?
        var usage: AgentUsageLimits?
        var isExplicitTarget: Bool
        var matchesDesiredTier: Bool
        var isDifferentKind: Bool
        var underThreshold: Bool
        var usedPercent: Double
        /// Profile-weighted quota pressure (0–100): penalizes short `.session` windows for long
        /// `.deep`/`.review` tasks so heavy runs prefer accounts with weekly headroom.
        var loadPercent: Double
        var activeCount: Int
        var orderIndex: Int

        /// Usage band (each 20% of weighted pressure) plus the threads already running on the account:
        /// lower wins, so parallel threads spread across healthy accounts instead of piling onto the first.
        var effectiveLoad: Int { Int(max(0, loadPercent) / 20) + activeCount }
    }

    /// Strict weak ordering of candidates: compares one fixed key lexicographically, so the order
    /// is transitive whatever the usage levels.
    private static func ranksBefore(_ a: ScoredCandidate, _ b: ScoredCandidate, profile: ProjectModelProfile) -> Bool {
        // 1. A candidate under the soft usage threshold beats a hot one.
        if a.underThreshold != b.underThreshold { return a.underThreshold }
        // 2. Explicit profile targets beat automatic pool picks.
        if a.isExplicitTarget != b.isExplicitTarget { return a.isExplicitTarget }
        // 3. For the review profile, a different provider family.
        if profile == .review, a.isDifferentKind != b.isDifferentKind { return a.isDifferentKind }
        // 4. A model matching the desired tier.
        if a.matchesDesiredTier != b.matchesDesiredTier { return a.matchesDesiredTier }
        if a.underThreshold {
            // 5. Healthy: the lighter load (usage band plus running threads).
            if a.effectiveLoad != b.effectiveLoad { return a.effectiveLoad < b.effectiveLoad }
        } else {
            // 6. Hot: the most headroom, then the fewest running threads.
            if a.usedPercent != b.usedPercent { return a.usedPercent < b.usedPercent }
            if a.activeCount != b.activeCount { return a.activeCount < b.activeCount }
        }
        return a.orderIndex < b.orderIndex
    }

    /// Threads running on `config`'s account: its own and those of configs sharing its sign-in.
    private static func activeCount(_ config: AgentProviderConfig, counts: [String: Int],
                                    configs: [AgentProviderConfig]) -> Int {
        guard !counts.isEmpty else { return 0 }
        let sharing = configs.filter { $0.id != config.id && $0.sharesSignIn(with: config) }.map(\.id)
        return ([config.id] + sharing).reduce(0) { $0 + (counts[$1] ?? 0) }
    }

    private func pickBestCandidate(for request: ModelRouteRequest, profile: ProjectModelProfile,
                                   pool: [AgentProviderConfig], state: AgentProvidersState,
                                   configs: [AgentProviderConfig], limits: [AgentUsageLimits],
                                   now: Date, prefix: String) async -> ModelRouteDecision? {
        let threshold = Double(request.config.routing.softUsageThreshold)
        let excluded = Set(request.excludeProviders.map { $0.lowercased() })
        let counts = activeThreadCounts()
        var scored: [ScoredCandidate] = []

        // A. Explicit targets configured for this profile win first (in configured order) when healthy and under threshold.
        if let targets = request.config.routing.profiles[profile.rawValue], !targets.isEmpty {
            for (index, target) in targets.enumerated() {
                guard let config = resolveConfig(provider: target.provider, providerID: target.providerID, in: configs),
                      config.enabled else { continue }
                if excluded.contains(config.id.lowercased()) || excluded.contains(config.kind.rawValue.lowercased()) { continue }
                if request.excludeAccountsOf.contains(where: { config.id == $0.id || config.sharesSignIn(with: $0) }) { continue }
                let chosenModel = request.model ?? target.model
                let usage = Self.usage(for: config, in: limits, providers: configs)
                if refusal(config, health: state.health(config.id), usage: usage, model: chosenModel, now: now) != nil { continue }
                let used = Self.maxUsedPercent(usage, model: chosenModel, now: now) ?? 0
                let load = Self.routingLoadPercent(usage, model: chosenModel, profile: profile, now: now) ?? used
                scored.append(ScoredCandidate(
                    config: config, model: chosenModel, effort: request.effort ?? target.effort, usage: usage,
                    isExplicitTarget: true, matchesDesiredTier: true,
                    isDifferentKind: request.preferDifferentKindFrom.map { $0 != config.kind } ?? false,
                    underThreshold: used < threshold, usedPercent: used, loadPercent: load,
                    activeCount: Self.activeCount(config, counts: counts, configs: configs), orderIndex: index))
            }
        }

        // B. Pool candidates scored using live catalogs + manifest tiers + usage headroom.
        let desiredTier = Self.desiredTier(for: profile)
        // Provider-level availability first (enabled, installed, signed in, not broken, account not spent).
        let ready: [(index: Int, config: AgentProviderConfig, usage: AgentUsageLimits?)] = pool.enumerated().compactMap { index, config in
            let usage = Self.usage(for: config, in: limits, providers: configs)
            guard refusal(config, health: state.health(config.id), usage: usage, model: nil, now: now) == nil else { return nil }
            return (index, config, usage)
        }
        // Fetch every ready account's catalog at once, then score in pool order.
        let project = request.project
        let fetch = models
        let catalogs = await withTaskGroup(of: (Int, [AgentModelDescriptor]).self) { group in
            for candidate in ready {
                let config = candidate.config
                let index = candidate.index
                group.addTask { (index, await fetch(project, config)) }
            }
            var catalogs: [Int: [AgentModelDescriptor]] = [:]
            for await (index, models) in group { catalogs[index] = models }
            return catalogs
        }
        for (index, config, usage) in ready {
            let health = state.health(config.id)
            let availableModels = catalogs[index] ?? []
            let pick = pickModel(for: profile, desiredTier: desiredTier, requestedModel: request.model,
                                 requestedEffort: request.effort, in: availableModels, config: config,
                                 usage: usage, now: now)
            // Without a catalog no model is picked, so model-scoped windows (Antigravity's Gemini and
            // Claude/GPT buckets) don't apply; an account whose every window is spent can't run anything.
            if availableModels.isEmpty, pick.model == nil, let usage, Self.everyWindowSpent(usage, now: now) { continue }
            // Verify the chosen model isn't blocked by a model-scoped window.
            if refusal(config, health: health, usage: usage, model: pick.model, now: now) != nil { continue }
            let used = Self.maxUsedPercent(usage, model: pick.model, now: now) ?? 0
            let load = Self.routingLoadPercent(usage, model: pick.model, profile: profile, now: now) ?? used
            scored.append(ScoredCandidate(
                config: config, model: pick.model, effort: pick.effort, usage: usage,
                isExplicitTarget: false, matchesDesiredTier: pick.matchedTier,
                isDifferentKind: request.preferDifferentKindFrom.map { $0 != config.kind } ?? false,
                underThreshold: used < threshold, usedPercent: used, loadPercent: load,
                activeCount: Self.activeCount(config, counts: counts, configs: configs), orderIndex: index))
        }

        guard let best = scored.min(by: { Self.ranksBefore($0, $1, profile: profile) }) else { return nil }

        return ModelRouteDecision(
            provider: best.config.kind, providerID: best.config.isBuiltIn ? nil : best.config.id,
            model: best.model, effort: best.effort, profile: profile,
            reason: Self.describe(prefix, config: best.config, model: best.model, usage: best.usage, now: now))
    }

    private func pickModel(for profile: ProjectModelProfile, desiredTier: AgentModelTier,
                           requestedModel: String?, requestedEffort: AgentReasoningEffort?,
                           in available: [AgentModelDescriptor], config: AgentProviderConfig,
                           usage: AgentUsageLimits?, now: Date) -> (model: String?, effort: AgentReasoningEffort?, matchedTier: Bool) {
        if let requestedModel {
            let descriptor = available.first { $0.id == requestedModel }
            let effort = requestedEffort ?? Self.effort(for: profile, in: descriptor)
            return (requestedModel, effort, true)
        }
        guard !available.isEmpty else {
            return (nil, requestedEffort, false)
        }
        // Filter out models whose own scoped quota bucket is exhausted.
        let unspent = available.filter { model in
            usage.flatMap { Self.spentWindow($0, model: model.id, now: now) } == nil
        }
        let candidates = unspent.isEmpty ? available : unspent
        let enriched = manifest.enrich(candidates, kind: config.kind)
        // Match desired tier, preferring favorites/provider order, then fallback to default or first model.
        if let exact = enriched.first(where: { $0.tier == desiredTier }) {
            return (exact.id, requestedEffort ?? Self.effort(for: profile, in: exact), true)
        }
        // For `.review` (which wants `.frontier`), accept `.balanced` before `.fast`.
        if profile == .review, let balanced = enriched.first(where: { $0.tier == .balanced }) {
            return (balanced.id, requestedEffort ?? Self.effort(for: profile, in: balanced), false)
        }
        let fallback = enriched.first(where: \.isDefault) ?? enriched.first
        return (fallback?.id, requestedEffort ?? Self.effort(for: profile, in: fallback), false)
    }

    private func resolveConfig(provider: AgentChatProvider, providerID: String?,
                               in configs: [AgentProviderConfig]) -> AgentProviderConfig? {
        if let providerID, let found = configs.first(where: { $0.id == providerID && $0.kind == provider }) {
            return found
        }
        return configs.first { $0.kind == provider && $0.enabled }
    }

    private func inferredProfile(from model: String?, kind: AgentChatProvider) -> ProjectModelProfile? {
        guard let model else { return nil }
        switch manifest.modelTier(kind, model) {
        case .fast: return .fast
        case .balanced: return .balanced
        case .frontier: return .deep
        }
    }

    static func desiredTier(for profile: ProjectModelProfile) -> AgentModelTier {
        switch profile {
        case .fast: .fast
        case .balanced: .balanced
        case .deep, .review: .frontier
        }
    }

    static func effort(for profile: ProjectModelProfile, in descriptor: AgentModelDescriptor?) -> AgentReasoningEffort? {
        guard let efforts = descriptor?.reasoningEfforts, !efforts.isEmpty else { return nil }
        let preferred: [AgentReasoningEffort] = switch profile {
        case .fast: [.low, .medium]
        case .balanced: [.medium, .high]
        case .deep: [.high, .xhigh, .max, .medium]
        case .review: [.high, .medium]
        }
        return preferred.first(where: efforts.contains) ?? descriptor?.defaultReasoningEffort
    }

    // MARK: Health & Usage Rules

    /// Why `config` cannot start `model` right now; nil when ready.
    func refusal(_ config: AgentProviderConfig, health: AgentProviderHealth?,
                 usage: AgentUsageLimits?, model: String?, now: Date = Date()) -> String? {
        let name = "\(config.title) (\(config.id))"
        guard config.enabled else { return "\(name) is off; turn it on in Settings › Agents" }
        if let health {
            if !health.installed { return "\(name) isn't installed on this server; install it in Settings › Agents" }
            if health.auth == .signedOut {
                let command = health.signInCommand.map { ": `\($0)`" } ?? " in Settings › Agents"
                return "\(name) is signed out; sign it in\(command)"
            }
            if health.versionAdvisory?.status == .unsupported {
                return "\(name) needs an update in Settings › Agents"
            }
            if manifest.tier(config.kind, version: health.version) == .broken {
                return "\(name) \(health.version ?? "") is known not to work with Tab; update it in Settings › Agents"
            }
        }
        if let usage, let window = Self.spentWindow(usage, model: model, now: now) {
            return "\(name) has used its \(window.label) limit"
        }
        return nil
    }

    /// Matching usage reading for `config` (its own, or one sharing the same sign-in).
    static func usage(for config: AgentProviderConfig, in limits: [AgentUsageLimits],
                      providers: [AgentProviderConfig]) -> AgentUsageLimits? {
        if let own = limits.first(where: { $0.providerId == config.id }) { return own }
        let sharing = Set(providers.filter { $0.id != config.id && $0.sharesSignIn(with: config) }.map(\.id))
        if let shared = limits.first(where: { $0.providerId.map(sharing.contains) ?? false }) { return shared }
        return limits.first { $0.providerId == nil && $0.provider == config.kind && config.isBuiltIn }
    }

    /// The highest active usage percentage applicable to `model` (excluding spend caps).
    static func maxUsedPercent(_ usage: AgentUsageLimits?, model: String?, now: Date = Date()) -> Double? {
        guard let usage, usage.failure == nil else { return nil }
        let active = usage.windows.filter { window in
            guard window.kind != .monthly || !window.id.contains("spend"),
                  window.resetsAt.map({ $0 > now }) ?? true else { return false }
            return applies(window, provider: usage.provider, model: model)
        }
        return active.map(\.usedPercent).max()
    }

    /// Profile-weighted usage pressure for candidate ranking: long-running `.deep` and `.review`
    /// threads weight short `.session` windows (e.g. 5-hour caps) higher than weekly windows so
    /// heavy runs prefer accounts with weekly headroom instead of tripping a short burst limit.
    static func routingLoadPercent(_ usage: AgentUsageLimits?, model: String?,
                                   profile: ProjectModelProfile, now: Date = Date()) -> Double? {
        guard let usage, usage.failure == nil else { return nil }
        let sessionMultiplier = (profile == .deep || profile == .review) ? 1.25 : 1.0
        let active = usage.windows.filter { window in
            guard window.kind != .monthly || !window.id.contains("spend"),
                  window.resetsAt.map({ $0 > now }) ?? true else { return false }
            return applies(window, provider: usage.provider, model: model)
        }
        return active.map { window in
            window.kind == .session ? min(100, window.usedPercent * sessionMultiplier) : window.usedPercent
        }.max()
    }

    /// The exhausted window blocking `model`, if any.
    static func spentWindow(_ usage: AgentUsageLimits, model: String?, now: Date = Date()) -> AgentUsageWindow? {
        usage.windows.filter { window in
            guard window.usedPercent >= 100, window.kind != .monthly || !window.id.contains("spend"),
                  window.resetsAt.map({ $0 > now }) ?? true else { return false }
            return applies(window, provider: usage.provider, model: model)
        }.max { ($0.resetsAt ?? .distantFuture) < ($1.resetsAt ?? .distantFuture) }
    }

    /// Whether `usage` has active quota windows (spend caps aside) and every one is used up.
    static func everyWindowSpent(_ usage: AgentUsageLimits, now: Date = Date()) -> Bool {
        guard usage.failure == nil else { return false }
        let active = usage.windows.filter { window in
            (window.kind != .monthly || !window.id.contains("spend")) && (window.resetsAt.map { $0 > now } ?? true)
        }
        return !active.isEmpty && active.allSatisfy { $0.usedPercent >= 100 }
    }

    private static func applies(_ window: AgentUsageWindow, provider: AgentChatProvider, model: String?) -> Bool {
        if provider == .antigravity {
            if window.id.hasPrefix("gemini-") {
                guard let model = model?.lowercased() else { return false }
                return model.hasPrefix("gemini")
            }
            if window.id.hasPrefix("3p-") {
                guard let model = model?.lowercased() else { return false }
                return model.hasPrefix("claude") || model.hasPrefix("gpt")
            }
        }
        if let range = window.label.range(of: " · ") {
            let scope = token(String(window.label[range.upperBound...]))
            if !scope.isEmpty {
                guard let model else { return false }
                return token(model).contains(scope)
            }
        }
        return true
    }

    private static func token(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func describe(_ prefix: String, config: AgentProviderConfig, model: String?,
                                 usage: AgentUsageLimits?, now: Date) -> String {
        var parts = [prefix, config.title]
        if let model, !model.isEmpty { parts.append(model) }
        if let used = maxUsedPercent(usage, model: model, now: now) {
            parts.append("\(Int(used.rounded()))% used")
        }
        return parts.joined(separator: " · ")
    }
}
