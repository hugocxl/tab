import Foundation
import TabCore
import TabProtocol

/// Reads the subscription limits of the agents signed in on this server by asking
/// each CLI the way its own `/usage` does: Claude Code's `get_usage` control request,
/// Codex's `account/rateLimits/read`, Antigravity's `agy usage`, OpenCode's usage limits
/// and Grok's `x.ai/billing`. Nothing starts a conversation.
actor AgentUsageLimitsService {
    /// The providers whose CLIs report limits.
    static let providers = AgentUsageLimits.reportingKinds
    /// How long a reading answers requests before the CLIs are asked again.
    static let freshness: TimeInterval = 60

    typealias Probe = @Sendable (AgentProviderConfig) async -> AgentUsageLimits?

    private let configs: @Sendable () -> [AgentProviderConfig]
    private let probe: Probe
    private let now: @Sendable () -> Date
    private var cached: (Date, AgentUsageLimitsReply)?
    private var pending: Task<AgentUsageLimitsReply, Never>?
    /// Each account's last successful reading, shown again when a later read times out.
    private var lastRead: [String: AgentUsageLimits] = [:]
    /// When each Antigravity account was last read: each read starts the whole CLI, so even
    /// a forced refresh reuses a reading younger than `antigravityInterval`.
    private var antigravityReadAt: [String: Date] = [:]
    static let antigravityInterval: TimeInterval = 5 * 60

    private let coordinator: AgentResetCreditCoordinator
    private let consumer: ResetCreditConsumer
    private let confirmationDelays: [TimeInterval]
    private let sleep: @Sendable (TimeInterval) async -> Void

    init(providers: @escaping @Sendable () -> [AgentProviderConfig],
         now: @escaping @Sendable () -> Date = { Date() },
         probe: Probe? = nil,
         coordinator: AgentResetCreditCoordinator = .shared,
         consumer: ResetCreditConsumer? = nil,
         confirmationDelays: [TimeInterval] = AgentResetCreditCoordinator.confirmationDelays,
         sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        self.configs = providers
        self.now = now
        self.probe = probe ?? { config in await AgentUsageLimitsProbe.read(config) }
        self.coordinator = coordinator
        self.consumer = consumer ?? { config, key in try await AgentUsageLimitsService.consumeResetCredit(config, idempotencyKey: key) }
        self.confirmationDelays = confirmationDelays
        self.sleep = sleep
    }

    // MARK: Reset credits

    /// Redeems one rate-limit reset credit for `consume`'s account, the way
    /// `account/rateLimitResetCredit/consume` does; tests stand in for it.
    typealias ResetCreditConsumer = @Sendable (AgentProviderConfig, String) async throws -> AgentResetCreditCoordinator.Outcome

    /// The account a Codex provider's reset credits belong to: providers sharing a Codex home
    /// share its sign-in, and so its credits.
    static func resetCreditAccount(_ config: AgentProviderConfig) -> String {
        AgentProviderLaunch.sharedHome(config)
    }

    /// The reset credits the Codex provider `providerID` last reported.
    func resetCredits(providerID: String?) async -> CodexResetCredits? {
        guard let config = codexConfig(providerID) else { return nil }
        return await coordinator.credits(account: Self.resetCreditAccount(config))
    }

    /// Redeems one of the Codex account's reset credits, then reads its limits again until
    /// they show the reset. Throws when the reset applied but the new limits couldn't be read.
    func redeemResetCredit(providerID: String?) async throws -> AgentResetCreditCoordinator.Outcome {
        guard let config = codexConfig(providerID) else {
            throw ServiceError(.badRequest, "Reset credits are only for Codex accounts.")
        }
        let consume = consumer
        let outcome = try await coordinator.redeem(account: Self.resetCreditAccount(config)) { key in
            try await consume(config, key)
        }
        let id = config.id
        let before = lastRead[id]?.checkedAt ?? cached?.1.providers.first { $0.providerId == id }?.checkedAt
        let confirmed = await AgentResetCreditCoordinator.confirm(outcome, before: before, delays: confirmationDelays,
                                                                  sleep: sleep) { [weak self] in
            guard let self else { return nil }
            let reply = await self.handle(AgentUsageLimitsRequest(forceRefresh: true))
            return reply.providers.first { $0.providerId == id || ($0.providerId == nil && $0.provider == .codex) }
                .map { AgentUsageLimitsReading(checkedAt: $0.checkedAt, failed: $0.failure != nil) }
        }
        guard confirmed else {
            throw AgentRuntimeError("The reset was applied, but Codex could not confirm the new limits. Refresh to check.")
        }
        return outcome
    }

    private func codexConfig(_ providerID: String?) -> AgentProviderConfig? {
        configs().first { $0.kind == .codex && ($0.id == providerID || (providerID == nil && $0.id == AgentChatProvider.codex.rawValue)) }
    }

    /// Asks a short-lived `codex app-server` to redeem one credit with `idempotencyKey`.
    static func consumeResetCredit(_ config: AgentProviderConfig, idempotencyKey: String) async throws -> AgentResetCreditCoordinator.Outcome {
        let client = try await CodexAppServerClient.open(config)
        defer { client.close() }
        let response = try await client.request("account/rateLimitResetCredit/consume",
                                                params: CodexJSON(object: ["idempotencyKey": idempotencyKey]), timeout: 20)
        guard let outcome = (response.object["outcome"] as? String).flatMap(AgentResetCreditCoordinator.Outcome.init(rawValue:)) else {
            throw AgentRuntimeError("Codex returned an unexpected reset credit answer.")
        }
        return outcome
    }

    /// Forgets the cached reading, as after configured providers change.
    func invalidate() {
        cached = nil
        lastRead = [:]
        antigravityReadAt = [:]
    }

    /// Returns cached limits if fresh or last-known, else triggers a refresh bounded by `maxWait`
    /// so routing never stalls behind a slow CLI probe.
    func snapshot(maxWait: TimeInterval = 2) async -> [AgentUsageLimits] {
        if let cached, now().timeIntervalSince(cached.0) < Self.freshness { return cached.1.providers }
        if !lastRead.isEmpty {
            Task { _ = await self.handle(.init()) }
            return Array(lastRead.values)
        }
        guard maxWait > 0 else { return [] }
        let limits = await withTaskGroup(of: [AgentUsageLimits]?.self) { group in
            group.addTask { await self.handle(.init()).providers }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(maxWait * 1_000_000_000))
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
        return limits ?? Array(lastRead.values)
    }

    func handle(_ request: AgentUsageLimitsRequest) async -> AgentUsageLimitsReply {
        if !request.forceRefresh, let cached, now().timeIntervalSince(cached.0) < Self.freshness { return cached.1 }
        if let pending { return await pending.value }
        let accounts = Self.accounts(configs())
        guard !accounts.isEmpty else {
            let reply = AgentUsageLimitsReply(providers: [])
            cached = (now(), reply)
            return reply
        }
        let probe = probe
        var reused: [Int: AgentUsageLimits] = [:]
        for (index, config) in accounts.enumerated() where config.kind == .antigravity {
            let key = config.id
            if let at = antigravityReadAt[key], now().timeIntervalSince(at) < Self.antigravityInterval, let last = lastRead[key] {
                reused[index] = last
            } else {
                antigravityReadAt[key] = now()
            }
        }
        let task = Task.detached { [reused] () -> AgentUsageLimitsReply in
            await withTaskGroup(of: (Int, AgentUsageLimits?).self) { group in
                for (index, config) in accounts.enumerated() {
                    group.addTask {
                        if let last = reused[index] { return (index, last) }
                        guard var limits = await probe(config) else { return (index, nil) }
                        limits.providerId = config.id
                        limits.providerName = config.name.flatMap { $0.isEmpty ? nil : $0 }
                        return (index, limits)
                    }
                }
                var results: [(Int, AgentUsageLimits)] = []
                for await (index, limits) in group {
                    if let limits { results.append((index, limits)) }
                }
                return AgentUsageLimitsReply(providers: results.sorted { $0.0 < $1.0 }.map(\.1))
            }
        }
        pending = task
        let reply = keepingLastRead(await task.value)
        pending = nil
        cached = (now(), reply)
        return reply
    }

    /// Applies a usage window Claude reported during a turn to the cached reading of the
    /// provider `providerID`, so the limits shown move with the conversation rather than
    /// waiting for the next read. Nothing changes without a reading to update.
    func apply(_ update: ClaudeRateLimitUpdate, providerID: String?) {
        func matches(_ limits: AgentUsageLimits) -> Bool {
            limits.provider == .claude && (limits.providerId ?? AgentChatProvider.claude.rawValue) == (providerID ?? AgentChatProvider.claude.rawValue)
        }
        if var reply = cached?.1, let index = reply.providers.firstIndex(where: matches),
           let merged = Self.merging(reply.providers[index], update) {
            reply.providers[index] = merged
            cached = (cached?.0 ?? now(), reply)
        }
        let key = providerID ?? AgentChatProvider.claude.rawValue
        if let last = lastRead[key], let merged = Self.merging(last, update) { lastRead[key] = merged }
    }

    /// `limits` with `update`'s window moved; nil when the update names no window it has.
    /// Its utilization is 0–1. A model-scoped window keeps its name; the overage-included
    /// bucket is the first scoped window, the one the CLI's overage allowlist names.
    static func merging(_ limits: AgentUsageLimits, _ update: ClaudeRateLimitUpdate) -> AgentUsageLimits? {
        guard limits.failure == nil, let utilization = update.utilization else { return nil }
        let index: Int?
        switch update.type {
        case "five_hour", "seven_day": index = limits.windows.firstIndex { $0.id == update.type }
        case "seven_day_overage_included": index = limits.windows.firstIndex { $0.id.hasPrefix("seven_day_") }
        default: index = limits.windows.firstIndex { $0.id == update.type }
        }
        guard let index else { return nil }
        var limits = limits
        limits.windows[index].usedPercent = max(0, min(100, utilization * 100))
        if let resetsAt = update.resetsAt { limits.windows[index].resetsAt = resetsAt }
        return limits
    }

    /// A CLI that is only slow to answer keeps its last reading instead of showing an error.
    private func keepingLastRead(_ reply: AgentUsageLimitsReply) -> AgentUsageLimitsReply {
        var reply = reply
        reply.providers = reply.providers.map { limits in
            let key = limits.providerId ?? limits.provider.rawValue
            if limits.failure == nil {
                lastRead[key] = limits
                return limits
            }
            if limits.failure == AgentUsageLimitsProbe.timeoutFailure(limits.provider), let last = lastRead[key] { return last }
            return limits
        }
        return reply
    }

    /// The enabled providers to read, by kind, each signed-in account once: providers
    /// that share a sign-in folder, such as two Antigravity providers, are one account.
    static func accounts(_ configs: [AgentProviderConfig]) -> [AgentProviderConfig] {
        var seen = Set<String>()
        return providers.flatMap { kind in configs.filter { $0.kind == kind && $0.enabled } }.filter { config in
            seen.insert("\(config.kind.rawValue)\n\(AgentProviderLaunch.effectiveHome(config) ?? "")").inserted
        }
    }

    // MARK: Parsing

    private static let sessionMinutes = 5 * 60
    private static let weekMinutes = 7 * 24 * 60
    private static let monthMinutes = 30 * 24 * 60

    /// Claude Code's `get_usage` reply: percentages are 0–100 and resets ISO 8601.
    static func claudeLimits(_ response: [String: Any], checkedAt: Date) -> AgentUsageLimits {
        guard response["rate_limits_available"] as? Bool == true,
              let limits = response["rate_limits"] as? [String: Any] else {
            return AgentUsageLimits(provider: .claude, failure: response["rate_limits_available"] as? Bool == false
                ? "Claude Code has no subscription limits. Sign in with a Claude plan using `claude /login`."
                : "Claude Code did not report its limits.", checkedAt: checkedAt)
        }
        var windows: [AgentUsageWindow] = []
        for (id, kind, label, minutes) in [("five_hour", AgentUsageWindow.Kind.session, "Session", sessionMinutes),
                                           ("seven_day", .weekly, "Weekly", weekMinutes)] {
            guard let window = limits[id] as? [String: Any], let used = number(window["utilization"]) else { continue }
            windows.append(.init(id: id, kind: kind, label: label, usedPercent: used, windowDurationMinutes: minutes,
                                 resetsAt: isoDate(window["resets_at"])))
        }
        for scoped in limits["model_scoped"] as? [[String: Any]] ?? [] {
            guard let name = scoped["display_name"] as? String, !name.isEmpty,
                  let used = number(scoped["utilization"]) else { continue }
            let token = name.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
            let id = "seven_day_" + token
            guard !windows.contains(where: { $0.id == id }) else { continue }
            windows.append(.init(id: id, kind: .weekly, label: "Weekly · \(name)", usedPercent: used,
                                 windowDurationMinutes: weekMinutes, resetsAt: isoDate(scoped["resets_at"])))
        }
        // A zero spending cap turns extra usage off; its spend has nothing to measure against.
        if !claudeZeroSpendCap(limits), let spend = spendPercent(limits) {
            windows.append(.init(id: "monthly_spend", kind: .monthly, label: "Monthly spend", usedPercent: spend))
        }
        return AgentUsageLimits(provider: .claude, plan: planName(response["subscription_type"]),
                                windows: Array(windows.prefix(AgentUsageLimitsReply.maxWindows)), checkedAt: checkedAt)
    }

    /// Extra usage is on with a monthly limit of zero, so none can be spent.
    static func claudeZeroSpendCap(_ limits: [String: Any]) -> Bool {
        guard let extra = limits["extra_usage"] as? [String: Any], extra["is_enabled"] as? Bool == true else { return false }
        return number(extra["monthly_limit"]) == 0
    }

    private static func spendPercent(_ limits: [String: Any]) -> Double? {
        if let spend = limits["spend"] as? [String: Any], spend["enabled"] as? Bool == true,
           let used = spend["used"] as? [String: Any], let limit = spend["limit"] as? [String: Any],
           used["currency"] as? String == limit["currency"] as? String,
           number(used["exponent"]) == number(limit["exponent"]),
           let usedAmount = number(used["amount_minor"]), let limitAmount = number(limit["amount_minor"]), limitAmount > 0 {
            return usedAmount / limitAmount * 100
        }
        guard let extra = limits["extra_usage"] as? [String: Any], extra["is_enabled"] as? Bool == true else { return nil }
        if let used = number(extra["used_credits"]), let limit = number(extra["monthly_limit"]), limit > 0 {
            return used / limit * 100
        }
        return number(extra["utilization"])
    }

    /// Codex's `account/rateLimits/read` result: `primary` and `secondary` are positions,
    /// with resets in epoch seconds. Model-specific buckets stay out of the main rows.
    static func codexLimits(_ result: [String: Any], checkedAt: Date) -> AgentUsageLimits {
        var snapshot = ((result["rateLimitsByLimitId"] as? [String: Any])?["codex"] as? [String: Any])
            ?? (result["rateLimits"] as? [String: Any]) ?? [:]
        // A model's own bucket isn't the account's allowance; an older CLI names none.
        if let limit = snapshot["limitId"] as? String, limit != "codex" { snapshot = [:] }
        let plan = snapshot["planType"] as? String
        let monthlyPlan = plan == "free" || plan == "go"
        var windows: [AgentUsageWindow] = []
        for (id, fallback) in [("primary", monthlyPlan ? monthMinutes : sessionMinutes), ("secondary", weekMinutes)] {
            guard let window = snapshot[id] as? [String: Any], let used = number(window["usedPercent"]) else { continue }
            let minutes = number(window["windowDurationMins"]).map { Int($0) }.flatMap { $0 > 0 ? $0 : nil } ?? fallback
            let kind: AgentUsageWindow.Kind = minutes >= monthMinutes ? .monthly : minutes >= weekMinutes ? .weekly : .session
            let label = kind == .session ? "Session" : kind == .weekly ? "Weekly" : "Monthly"
            windows.append(.init(id: id, kind: kind, label: label, usedPercent: used, windowDurationMinutes: minutes,
                                 resetsAt: epochDate(window["resetsAt"])))
        }
        if let individual = snapshot["individualLimit"] as? [String: Any], let remaining = number(individual["remainingPercent"]) {
            windows.append(.init(id: "individual", kind: .monthly, label: "Monthly credit limit", usedPercent: 100 - remaining,
                                 resetsAt: epochDate(individual["resetsAt"])))
        }
        guard !windows.isEmpty else {
            return AgentUsageLimits(provider: .codex, failure: "Codex did not report its limits.", checkedAt: checkedAt)
        }
        return AgentUsageLimits(provider: .codex, plan: codexPlanName(plan), windows: windows, checkedAt: checkedAt)
    }

    /// An OpenAI plan code as ChatGPT names the plan: `pro` is Pro 200 and `prolite` Pro 100.
    /// Nil for `unknown` and codes this build doesn't know, so another reading's plan stands.
    static func codexPlanName(_ value: Any?) -> String? {
        guard let code = (value as? String)?.trimmingCharacters(in: .whitespaces).lowercased(), !code.isEmpty else { return nil }
        switch code {
        case "free": return "Free"
        case "go": return "Go"
        case "plus": return "Plus"
        case "pro": return "Pro 200"
        case "prolite": return "Pro 100"
        case "promax": return "Pro 500"
        case "self_serve_business_prolite": return "Business Premium"
        case "team", "business": return "Business"
        case "ent26": return "Enterprise"
        case "unknown": return nil
        default:
            if code.hasPrefix("self_serve_business") { return "Business" }
            if code.hasPrefix("enterprise") { return "Enterprise" }
            if code.hasPrefix("edu") { return "Edu" }
            return nil
        }
    }

    /// Whether Codex's `config/read` config sends model requests somewhere other than
    /// OpenAI, as a custom `model_provider` or base URL does: its usage there isn't the
    /// account's, so the account's limits aren't read. A route Tab can't read is custom.
    static func codexUsesCustomEndpoint(_ config: [String: Any]) -> Bool {
        let provider = (config["model_provider"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "openai"
        let base: String?
        if provider == "openai" {
            base = (config["openai_base_url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        } else {
            guard let entry = (config["model_providers"] as? [String: Any])?[provider] as? [String: Any] else { return true }
            base = (entry["base_url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let base else { return false }
        guard let url = URL(string: base), url.scheme == "https", let host = url.host?.lowercased() else { return true }
        return host != "api.openai.com" && host != "chatgpt.com"
    }

    /// Codex's `account/rateLimits/updated` from a running conversation, merged into the
    /// limits `previous` holds: a notification is partial, so what it leaves out stands. Nil
    /// for a model's own bucket, which isn't the account's allowance.
    static func mergeCodexRateLimits(_ previous: [String: Any]?, update: [String: Any]) -> [String: Any]? {
        if let limit = update["limitId"] as? String, limit != "codex" { return nil }
        var merged = previous ?? [:]
        for key in ["limitId", "planType", "rateLimitReachedType", "primary", "secondary", "individualLimit"] {
            guard let value = update[key] else { continue }
            if value is NSNull { merged.removeValue(forKey: key) } else { merged[key] = value }
        }
        return merged
    }

    /// When every exhausted window of a merged Codex snapshot resets; nil when none is
    /// exhausted or one gives no reset.
    static func codexResetAt(_ snapshot: [String: Any]) -> Date? {
        let exhausted = ["primary", "secondary"].compactMap { snapshot[$0] as? [String: Any] }
            .filter { (number($0["usedPercent"]) ?? 0) >= 100 }
        guard !exhausted.isEmpty else { return nil }
        let resets = exhausted.map { epochDate($0["resetsAt"]) }
        guard resets.allSatisfy({ $0 != nil }) else { return nil }
        return resets.compactMap { $0 }.max()
    }

    /// Takes limits a running conversation reported for the account `providerID`, so the next
    /// request shows them without asking the CLI again. A reading's plan and account stand
    /// when the update has none.
    func observe(_ limits: AgentUsageLimits, providerID: String?) {
        guard limits.failure == nil, !limits.windows.isEmpty else { return }
        let key = providerID ?? limits.provider.rawValue
        var observed = limits
        observed.providerId = observed.providerId ?? providerID
        if let last = lastRead[key] {
            observed.plan = observed.plan ?? last.plan
            observed.account = observed.account ?? last.account
            observed.providerName = observed.providerName ?? last.providerName
        }
        lastRead[key] = observed
        guard var reply = cached?.1 else { return }
        if let index = reply.providers.firstIndex(where: { ($0.providerId ?? $0.provider.rawValue) == key }) {
            observed.plan = observed.plan ?? reply.providers[index].plan
            observed.account = observed.account ?? reply.providers[index].account
            observed.providerName = observed.providerName ?? reply.providers[index].providerName
            reply.providers[index] = observed
            lastRead[key] = observed
            cached = (now(), reply)
        }
    }

    /// `agy usage --json` (1.5.22 and later): each model group has a five-hour and a weekly
    /// bucket, with the remaining share as a 0–1 fraction and resets in ISO 8601.
    static func antigravityLimits(_ output: [String: Any], checkedAt: Date) -> AgentUsageLimits {
        guard output["status"] as? String == "SUCCESS" else {
            return AgentUsageLimits(provider: .antigravity, failure: "Antigravity could not read its limits.", checkedAt: checkedAt)
        }
        let data = (output["command"] as? [String: Any])?["data"] as? [String: Any]
        var windows: [AgentUsageWindow] = []
        for group in data?["groups"] as? [[String: Any]] ?? [] {
            let name = (group["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            var buckets: [AgentUsageWindow] = []
            for bucket in group["buckets"] as? [[String: Any]] ?? [] {
                guard let id = bucket["id"] as? String, !id.isEmpty,
                      let remaining = number(bucket["remaining_fraction"]) else { continue }
                let (kind, minutes): (AgentUsageWindow.Kind, Int?) = switch bucket["window"] as? String {
                case "5h": (.session, sessionMinutes)
                case "weekly": (.weekly, weekMinutes)
                case "monthly": (.monthly, monthMinutes)
                default: (.unknown, nil)
                }
                let label = switch kind {
                case .session: "Session"
                case .weekly: "Weekly"
                case .monthly: "Monthly"
                case .unknown: bucket["name"] as? String ?? id
                }
                buckets.append(.init(id: id, kind: kind, label: name.map { "\(label) · \($0)" } ?? label,
                                     usedPercent: (1 - remaining) * 100, windowDurationMinutes: minutes,
                                     // A window not started yet resets at the Unix epoch.
                                     resetsAt: isoDate(bucket["reset_time"]).flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }))
            }
            windows += buckets.sorted { order($0.kind) < order($1.kind) }
        }
        guard !windows.isEmpty else {
            return AgentUsageLimits(provider: .antigravity, failure: "Antigravity did not report its limits.", checkedAt: checkedAt)
        }
        return AgentUsageLimits(provider: .antigravity, windows: Array(windows.prefix(AgentUsageLimitsReply.maxWindows)),
                                checkedAt: checkedAt)
    }

    /// `opencode api experimental.usage.limits`: the OpenCode Go plan's rolling, weekly and
    /// monthly windows as used percentages, and the Console workspace's spend budgets.
    /// Nil when OpenCode isn't signed in to an OpenCode Console workspace, which has no plan.
    static func openCodeLimits(_ output: [String: Any], checkedAt: Date) -> AgentUsageLimits? {
        guard let data = output["data"] as? [String: Any] else { return nil }
        var windows: [AgentUsageWindow] = []
        let go = data["go"] as? [String: Any] ?? [:]
        for (id, kind, label, minutes) in [("rolling", AgentUsageWindow.Kind.session, "Session", Int?.none),
                                           ("weekly", .weekly, "Weekly", weekMinutes),
                                           ("monthly", .monthly, "Monthly", monthMinutes)] {
            guard let window = go[id] as? [String: Any], let used = number(window["percent"]) else { continue }
            windows.append(.init(id: id, kind: kind, label: label, usedPercent: window["limited"] as? Bool == true ? 100 : used,
                                 windowDurationMinutes: minutes, resetsAt: anyDate(window["resetsAt"])))
        }
        for budget in data["budgets"] as? [[String: Any]] ?? [] {
            guard let id = budget["id"] as? String, !id.isEmpty, let limit = number(budget["limit"]), limit > 0,
                  let spent = number(budget["spent"]) else { continue }
            let per = budget["per"] as? String
            let kind: AgentUsageWindow.Kind = per == "month" ? .monthly : per == "week" ? .weekly : .unknown
            windows.append(.init(id: "budget_" + id, kind: kind, label: per.map { "Spend limit · per \($0)" } ?? "Spend limit",
                                 usedPercent: spent / limit * 100, resetsAt: anyDate(budget["resetsAt"])))
        }
        guard !windows.isEmpty else { return nil }
        let workspace = data["workspace"] as? [String: Any]
        return AgentUsageLimits(provider: .openCode, plan: go.isEmpty ? nil : "Go",
                                account: (workspace?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                windows: Array(windows.prefix(AgentUsageLimitsReply.maxWindows)), checkedAt: checkedAt)
    }

    /// Grok's `x.ai/billing` reply: the credits used in the current weekly or monthly
    /// period as a percentage, plus on-demand spend against its cap in cents.
    static func grokLimits(_ result: [String: Any], checkedAt: Date) -> AgentUsageLimits {
        let config = result["config"] as? [String: Any] ?? [:]
        let period = config["currentPeriod"] as? [String: Any]
        var windows: [AgentUsageWindow] = []
        let weekly = (period?["type"] as? String)?.hasSuffix("WEEKLY") == true
        if let used = number(config["creditUsagePercent"]) {
            let start = isoDate(period?["start"]), end = isoDate(period?["end"])
            let minutes = start.flatMap { start in end.map { Int($0.timeIntervalSince(start) / 60) } }.flatMap { $0 > 0 ? $0 : nil }
            windows.append(.init(id: "credits", kind: weekly ? .weekly : .monthly, label: weekly ? "Weekly" : "Monthly",
                                 usedPercent: used, windowDurationMinutes: minutes ?? (weekly ? weekMinutes : monthMinutes),
                                 resetsAt: end))
        } else if let used = cents(config["used"]), let limit = cents(config["monthlyLimit"]), limit > 0 {
            windows.append(.init(id: "credits", kind: .monthly, label: "Monthly", usedPercent: used / limit * 100,
                                 windowDurationMinutes: monthMinutes, resetsAt: isoDate(config["billingPeriodEnd"])))
        }
        if result["on_demand_enabled"] as? Bool != false, let cap = cents(config["onDemandCap"]), cap > 0 {
            windows.append(.init(id: "on_demand", kind: .monthly, label: "On-demand spend",
                                 usedPercent: (cents(config["onDemandUsed"]) ?? 0) / cap * 100))
        }
        guard !windows.isEmpty else {
            return AgentUsageLimits(provider: .grok, failure: "Grok did not report its limits.", checkedAt: checkedAt)
        }
        return AgentUsageLimits(provider: .grok, plan: planName(result["subscription_tier"]), windows: windows,
                                checkedAt: checkedAt)
    }

    /// A plan as people say it: `team` and "Claude Team" read "Team"; "SuperGrok Heavy" stays.
    static func planName(_ value: Any?) -> String? {
        guard var name = (value as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
        if name.hasPrefix("Claude ") { name.removeFirst("Claude ".count) }
        guard name == name.lowercased() else { return String(name.prefix(64)) }
        return String(name.replacingOccurrences(of: "_", with: " ").capitalized.prefix(64))
    }

    private static func cents(_ value: Any?) -> Double? {
        number((value as? [String: Any])?["val"])
    }

    private static func order(_ kind: AgentUsageWindow.Kind) -> Int {
        switch kind {
        case .session: 0
        case .weekly: 1
        case .monthly: 2
        case .unknown: 3
        }
    }

    /// The oldest Antigravity CLI with `agy usage`.
    static let antigravityUsageMinimumVersion = "1.5.22"

    /// What a failed `agy usage` means, from what it printed; nil for anything else.
    static func antigravityFailure(_ stderr: String) -> String? {
        if stderr.range(of: "please sign in", options: .caseInsensitive) != nil {
            return "Sign in with Google to see Antigravity limits."
        }
        if stderr.contains("unexpected argument \"usage\"") {
            return "Update Antigravity to \(antigravityUsageMinimumVersion) or newer to see its limits."
        }
        return nil
    }

    /// A short reason for a failed Codex read, with sign-in problems said plainly.
    static func codexFailure(_ message: String) -> String {
        let lower = message.lowercased()
        if lower.contains("401") || lower.contains("unauthorized") || lower.contains("token_expired")
            || lower.contains("not logged in") || lower.contains("requires openai auth") || lower.contains("authentication") {
            return "Codex CLI is not authenticated. Run `codex login` and try again."
        }
        return "Codex could not read usage: \(String(message.prefix(300)))"
    }

    private static func number(_ value: Any?) -> Double? {
        // `is Bool` also matches the numbers 0 and 1, so ask Core Foundation which it is.
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    private static func isoDate(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        return ISO8601DateFormatter().date(from: text)
    }

    private static func epochDate(_ value: Any?) -> Date? {
        guard let seconds = number(value), seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    /// An ISO 8601 string, or epoch seconds or milliseconds.
    private static func anyDate(_ value: Any?) -> Date? {
        if let date = isoDate(value) { return date }
        guard let number = number(value), number > 0 else { return nil }
        return Date(timeIntervalSince1970: number > 100_000_000_000 ? number / 1000 : number)
    }
}

/// One bounded, short-lived CLI that answers a single limits request. All mutable
/// state lives on its queue.
final class AgentUsageLimitsProbe: @unchecked Sendable {
    /// Claude Code can take more than 20 seconds to send a usage reply it already has.
    static let timeout: TimeInterval = 45
    private static let maxBytes = 4 * 1024 * 1024

    private let queue = DispatchQueue(label: "tab.agent-usage-limits")
    private let provider: AgentChatProvider
    private var process: AgentProcess?
    private var continuation: CheckedContinuation<AgentUsageLimits?, Never>?
    private var bytes = 0

    /// How a CLI is asked for its limits.
    private enum Request {
        /// Claude Code's stream-json `get_usage` control request.
        case claudeControl
        /// Codex's `app-server` JSON-RPC `account/rateLimits/read`.
        case codexRPC
        /// An Agent Client Protocol extension method, called after `initialize` without a session.
        case acpExtension(String, parse: @Sendable ([String: Any]) -> AgentUsageLimits)
        /// A command that prints one JSON reply and exits. `parse` returns nil when
        /// the account has no plan limits, so the provider is left out.
        case command([String], parse: @Sendable ([String: Any]) -> AgentUsageLimits?)
    }

    private static func request(_ provider: AgentChatProvider) -> Request? {
        switch provider {
        case .claude: .claudeControl
        case .codex: .codexRPC
        case .antigravity:
            // `--print /usage` would start a conversation in the user's history each time.
            .command(["usage", "--json"]) { output in
                AgentUsageLimitsService.antigravityLimits(output, checkedAt: Date())
            }
        case .openCode:
            // A private server, so reading limits doesn't leave OpenCode's background service running.
            .command(["--standalone", "api", "experimental.usage.limits"]) { output in
                AgentUsageLimitsService.openCodeLimits(output, checkedAt: Date())
            }
        case .grok:
            .acpExtension("_x.ai/billing") { result in
                AgentUsageLimitsService.grokLimits(result, checkedAt: Date())
            }
        // Gemini CLI and Kiro report their quota only as text in an interactive session; Pi
        // bills each model provider's own account and keeps no plan limits of its own.
        case .gemini, .kiro, .acp, .pi: nil
        }
    }

    private let request: Request
    private var output = Data()
    /// Removes what the run left behind, given the conversation ID it reported. Runs once, at the end.
    private var cleanup: (@Sendable (String?) -> Void)?
    /// The conversation Antigravity says the command recorded.
    private var conversationID: String?
    /// Who is signed in and on which plan, from Claude Code's `initialize` or Codex's `account/read`.
    private var identity: (account: String?, plan: String?)?
    /// Codex's limits, held until `account/read` answers too.
    private var heldLimits: AgentUsageLimits?
    /// The account a Codex reading's reset credits are kept under.
    private var creditsAccount: String?

    private init(provider: AgentChatProvider, request: Request) {
        self.provider = provider
        self.request = request
    }

    /// Nil when the CLI reports no plan limits, so the provider is left out. A CLI that
    /// isn't installed reads as a failure, so an added provider doesn't vanish from AI usage
    /// on a computer that lacks it.
    static func read(_ config: AgentProviderConfig, userHome: URL = URL(fileURLWithPath: NSHomeDirectory())) async -> AgentUsageLimits? {
        let provider = config.kind
        guard let request = request(provider) else { return nil }
        var environment = AgentLaunchEnvironment.withoutSessionMarkers(AgentProviderLaunch.environment(config, base: AgentProcess.environment()))
        if provider == .claude { environment = ClaudeProbe.environment(environment) }
        if provider == .codex { try? AgentProviderLaunch.prepareShadowHome(config) }
        if provider == .openCode {
            // A running or external server answers itself, and 1.x reads OpenCode Go's.
            switch await OpenCodeUsageLimits.read(config, environment: environment) {
            case .limits(let limits): return limits
            case .leaveOut: return nil
            case .useCLI: break
            }
        }
        guard let executable = try? AgentProviderLaunch.executable(config, environment: environment) else {
            return AgentUsageLimits(provider: provider, failure: "\(provider.name) isn't installed on this computer.")
        }
        var directory = NSHomeDirectory()
        var cleanup: (@Sendable (String?) -> Void)?
        if provider == .antigravity {
            // An API key has no account quota.
            if AcpAuthentication.antigravityMethod(environment: environment) != AcpAuthentication.antigravityGoogle { return nil }
            let started = Date()
            // An account of its own keeps its sign-in in its own folder.
            let profile = AgentProviderLaunch.antigravityProfile(config)
            if let home = AntigravityAppData.usageHome(userHome: userHome, tokenRoot: profile.map(AntigravityAppData.profileRoot)) {
                environment = AntigravityAppData.usageEnvironment(environment, home: home)
                directory = home.path
                cleanup = { _ in AgentProviderLaunch.removeScratch(home, after: 2) }
            } else if profile != nil {
                return AgentUsageLimits(provider: provider, failure: "Sign in with Google to see Antigravity limits.")
            } else if !AntigravityAppData.movesAppData(config.arguments) {
                // A keychain sign-in can't be copied, so the command runs at home and its
                // conversation, and only that one, is removed once it has exited.
                let root = AntigravityAppData.root(home: userHome)
                cleanup = { id in
                    guard let id else { return }
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                        AntigravityAppData.removeConversation(id, root: root, createdAfter: started)
                    }
                }
            }
        }
        let arguments: [String] = switch request {
        case .claudeControl: ClaudeProbe.arguments(isolated: true)
        case .codexRPC: ["app-server"] + AgentProviderLaunch.homeArguments(config)
        case .acpExtension: provider.spec.sessionArguments
        case .command(let arguments, _): arguments
        }
        let launch = AgentProcess.Launch(executable: executable, arguments: arguments, environment: environment)
        let probe = AgentUsageLimitsProbe(provider: provider, request: request)
        probe.cleanup = cleanup
        if provider == .codex { probe.creditsAccount = AgentUsageLimitsService.resetCreditAccount(config) }
        return await withCheckedContinuation { continuation in
            probe.queue.async { probe.start(launch, directory: directory, continuation: continuation) }
        }
    }

    /// Claude Code's `get_usage` request. Only the limits are read, so the scan of local
    /// transcripts behind its `behaviors` is skipped: with gigabytes of them it outlasts the timeout.
    static var claudeUsageRequest: [String: Any] { ["subtype": "get_usage", "skipBehaviors": true] }

    static func timeoutFailure(_ provider: AgentChatProvider) -> String {
        "\(provider.name) did not answer the usage request."
    }

    private func start(_ launch: AgentProcess.Launch, directory: String, continuation: CheckedContinuation<AgentUsageLimits?, Never>) {
        self.continuation = continuation
        queue.asyncAfter(deadline: .now() + Self.timeout) { [self] in
            fail(Self.timeoutFailure(provider))
        }
        do {
            process = try AgentProcess(launch: launch, directory: directory, onLine: { [self] data in
                queue.async { self.receive(data) }
            }, onExit: { [self] status, stderr in
                queue.async { self.exited(status: status, stderr: stderr) }
            })
            switch request {
            case .claudeControl:
                try process?.write(["type": "control_request", "request_id": "initialize",
                                    "request": ["subtype": "initialize"]])
            case .codexRPC:
                try process?.write(["id": 1, "method": "initialize", "params": [
                    "clientInfo": ["name": "tab", "version": Release.version]]])
            case .acpExtension:
                try process?.write(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
                    "protocolVersion": 1, "clientCapabilities": [String: Any](),
                    "clientInfo": ["name": "tab", "title": "Tab", "version": Release.version]]])
            case .command:
                break
            }
        } catch {
            fail("\(provider.name) could not be started to read usage.")
        }
    }

    private func exited(status: Int32, stderr: String) {
        guard continuation != nil else { return }
        if let heldLimits { return finish(heldLimits) }
        let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        switch request {
        case .codexRPC where !detail.isEmpty:
            fail(AgentUsageLimitsService.codexFailure(detail))
        case .command(_, let parse):
            let reply = try? JSONSerialization.jsonObject(with: output) as? [String: Any]
            conversationID = reply?["conversation_id"] as? String
            guard status == 0, let reply else {
                if provider == .antigravity {
                    // Antigravity exits 2 for an API key, which has no account quota.
                    if status == 2 { return finish(nil) }
                    if let reason = AgentUsageLimitsService.antigravityFailure(detail) { return fail(reason) }
                }
                return fail(detail.isEmpty ? "\(provider.name) exited before it reported usage."
                            : "\(provider.name) could not read usage: \(String(detail.prefix(300)))")
            }
            finish(parse(reply))
        default:
            fail("\(provider.name) exited before it reported usage.")
        }
    }

    private func receive(_ data: Data) {
        guard continuation != nil else { return }
        bytes += data.count
        guard bytes <= Self.maxBytes else { fail("\(provider.name) sent too much while reading usage."); return }
        if case .command = request {
            output.append(data)
            output.append(10)
            return
        }
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if case .claudeControl = request {
            guard message["type"] as? String == "control_response",
                  let response = message["response"] as? [String: Any] else { return }
            if response["request_id"] as? String == "initialize" {
                let account = (response["response"] as? [String: Any])?["account"] as? [String: Any]
                identity = (account?["email"] as? String, AgentUsageLimitsService.planName(account?["subscriptionType"]))
                do {
                    try process?.write(["type": "control_request", "request_id": "usage", "request": Self.claudeUsageRequest])
                } catch { fail("Claude Code stopped before it reported usage.") }
                return
            }
            guard response["request_id"] as? String == "usage" else { return }
            guard response["subtype"] as? String == "success", let body = response["response"] as? [String: Any] else {
                fail("Claude Code could not read usage: \(response["error"] as? String ?? "unknown error")")
                return
            }
            finish(AgentUsageLimitsService.claudeLimits(body, checkedAt: Date()))
            return
        }
        guard let id = message["id"] as? Int else { return }
        if case .acpExtension(let method, let parse) = request {
            if let error = message["error"] as? [String: Any] { return acpFailed(error) }
            guard let result = message["result"] as? [String: Any] else { return }
            if id == 1 {
                do { try process?.write(["jsonrpc": "2.0", "id": 2, "method": method, "params": [String: Any]()]) }
                catch { fail("\(provider.name) stopped before it reported usage.") }
            } else if id == 2 {
                finish(parse(result))
            }
            return
        }
        if id == 3 {
            // An older Codex without `account/read` still reports its limits.
            let account = (message["result"] as? [String: Any])?["account"] as? [String: Any]
            identity = (account?["email"] as? String, AgentUsageLimitsService.codexPlanName(account?["planType"]))
            if let heldLimits { finish(heldLimits) }
            return
        }
        if id == 4 {
            // A conversation routed to another endpoint spends nothing of the account's limits.
            // A Codex that can't read its config is asked for them anyway.
            let config = (message["result"] as? [String: Any])?["config"] as? [String: Any]
            if let config, AgentUsageLimitsService.codexUsesCustomEndpoint(config) { return finish(nil) }
            do {
                try process?.write(["id": 2, "method": "account/rateLimits/read"])
                try process?.write(["id": 3, "method": "account/read", "params": [String: Any]()])
            } catch { fail("Codex stopped before it reported usage.") }
            return
        }
        if let error = message["error"] as? [String: Any] {
            fail(AgentUsageLimitsService.codexFailure(error["message"] as? String ?? "unknown error"))
            return
        }
        guard let result = message["result"] as? [String: Any] else { return }
        if id == 1 {
            do {
                try process?.write(["method": "initialized"])
                try process?.write(["id": 4, "method": "config/read", "params": ["includeLayers": false]])
            } catch { fail("Codex stopped before it reported usage.") }
        } else if id == 2 {
            if let account = creditsAccount {
                let credits = CodexResetCredits(result)
                Task { await AgentResetCreditCoordinator.shared.record(credits, account: account) }
            }
            let limits = AgentUsageLimitsService.codexLimits(result, checkedAt: Date())
            if identity != nil { finish(limits) } else { heldLimits = limits }
        }
    }

    /// Grok answers `auth_required` both when signed out and when signed in with an
    /// API key, which has no plan; the key is left out.
    private func acpFailed(_ error: [String: Any]) {
        let detail = error["data"] as? String ?? error["message"] as? String ?? "unknown error"
        if detail.contains("requires auth with grok.com") { return finish(nil) }
        if (error["code"] as? Int) == -32000, let signIn = provider.spec.signInCommand {
            return fail("\(provider.name) is not signed in. Run `\(signIn)` and try again.")
        }
        fail("\(provider.name) could not read usage: \(String(detail.prefix(300)))")
    }

    private func fail(_ reason: String) {
        finish(AgentUsageLimits(provider: provider, failure: reason))
    }

    private func finish(_ limits: AgentUsageLimits?) {
        guard let continuation else { return }
        var limits = limits
        if let identity, var known = limits {
            known.account = known.account ?? identity.account.flatMap { $0.isEmpty ? nil : String($0.prefix(256)) }
            // Codex's usage read asks its service for the plan; `account/read` reads the
            // sign-in it cached, which can be older.
            known.plan = provider == .codex ? known.plan ?? identity.plan : identity.plan ?? known.plan
            limits = known
        }
        self.continuation = nil
        process?.stop()
        process = nil
        cleanup?(conversationID)
        cleanup = nil
        continuation.resume(returning: limits)
    }
}

/// A usage window Claude Code reported during a turn, from its `rate_limit_event` or a
/// blocked message's `api_error_params.rate_limit_info`.
struct ClaudeRateLimitUpdate: Equatable, Sendable {
    /// The window, such as `five_hour`, `seven_day` or `seven_day_overage_included`.
    var type: String?
    /// `allowed`, `allowed_warning` or `rejected`.
    var status: String?
    /// How much of the window is used, 0–1.
    var utilization: Double?
    var resetsAt: Date?
    /// The account carries on past the limit on extra usage, so a rejected window doesn't block it.
    var usingOverage = false

    init(type: String? = nil, status: String? = nil, utilization: Double? = nil, resetsAt: Date? = nil, usingOverage: Bool = false) {
        self.type = type; self.status = status; self.utilization = utilization; self.resetsAt = resetsAt; self.usingOverage = usingOverage
    }

    init(_ info: [String: Any]) {
        type = (info["rateLimitType"] as? String).flatMap { $0.utf8.count <= 64 ? $0 : nil }
        status = (info["status"] as? String).flatMap { $0.utf8.count <= 64 ? $0 : nil }
        if let number = info["utilization"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite {
            utilization = number.doubleValue
        }
        if let seconds = (info["resetsAt"] as? NSNumber)?.doubleValue, seconds.isFinite, seconds > 0, seconds < 8.64e12 {
            resetsAt = Date(timeIntervalSince1970: seconds)
        }
        let overage = info["overageStatus"] as? String
        usingOverage = overage == "allowed" || overage == "allowed_warning"
            || info["isUsingOverage"] as? Bool == true || info["overageInUse"] as? Bool == true
    }

    /// The window is at its limit and no extra usage carries the account past it.
    var blocks: Bool { status == "rejected" && !usingOverage }
}
