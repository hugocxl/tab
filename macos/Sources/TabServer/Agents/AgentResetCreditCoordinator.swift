import Foundation

/// The rate-limit reset credits a Codex account holds, from `account/rateLimits/read`'s
/// `rateLimitResetCredits`.
struct CodexResetCredits: Equatable, Sendable {
    var availableCount: Int
    /// When the first available credit expires, when Codex lists them.
    var nextExpiresAt: Date?

    init(availableCount: Int, nextExpiresAt: Date? = nil) {
        self.availableCount = availableCount; self.nextExpiresAt = nextExpiresAt
    }

    /// Nil when the reading names no credits.
    init?(_ result: [String: Any]) {
        guard let summary = result["rateLimitResetCredits"] as? [String: Any],
              let count = (summary["availableCount"] as? NSNumber)?.intValue else { return nil }
        availableCount = max(0, count)
        let expiries = (summary["credits"] as? [[String: Any]] ?? []).compactMap { credit -> Double? in
            guard (credit["status"] as? String ?? "available") == "available" else { return nil }
            return (credit["expiresAt"] as? NSNumber)?.doubleValue
        }
        nextExpiresAt = expiries.min().map { Date(timeIntervalSince1970: $0) }
    }
}

/// Redeems Codex rate-limit reset credits, which spend the account's credit once each.
///
/// Providers that share a Codex home share an account, so redemptions are serialized per
/// account. Each redemption carries an idempotency key that is kept, and sent again, until
/// Codex answers with an outcome or an error that settles it: a timeout or a lost connection
/// may have spent the credit already, and the same key makes the retry harmless.
///
/// Behavioral reference: apps/server/src/provider/resetCreditCoordinator.ts.
actor AgentResetCreditCoordinator {
    enum Outcome: String, Sendable, Equatable {
        case reset, nothingToReset, noCredit, alreadyRedeemed

        /// What the person reads after redeeming.
        var message: String {
            switch self {
            case .reset: "The usage limit was reset."
            case .nothingToReset: "Nothing needed resetting, so no credit was used."
            case .noCredit: "This account has no reset credits left."
            case .alreadyRedeemed: "This reset was already applied."
            }
        }
    }

    static let shared = AgentResetCreditCoordinator()

    private let makeKey: @Sendable () -> String
    private var held: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var pendingKeys: [String: String] = [:]
    private var credits: [String: CodexResetCredits] = [:]

    init(makeKey: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() }) {
        self.makeKey = makeKey
    }

    /// The idempotency key a redemption for `account` will reuse, if one is unsettled.
    func pendingKey(account: String) -> String? { pendingKeys[account] }

    /// The credits `account` last reported.
    func credits(account: String) -> CodexResetCredits? { credits[account] }

    func record(_ reading: CodexResetCredits?, account: String) {
        if credits.count >= 64, credits[account] == nil { credits.removeAll() }
        credits[account] = reading
    }

    /// Redeems one credit for `account` with `consume`, which gets the idempotency key. An
    /// error `isSettled` accepts, such as Codex refusing the request, ends the key; any other
    /// keeps it for the next try.
    func redeem(account: String,
                consume: @escaping @Sendable (String) async throws -> Outcome,
                isSettled: @escaping @Sendable (Error) -> Bool = { $0 is CodexRequestError }) async throws -> Outcome {
        await acquire(account)
        defer { release(account) }
        let key = pendingKeys[account] ?? makeKey()
        pendingKeys[account] = key
        do {
            let outcome = try await consume(key)
            pendingKeys[account] = nil
            if outcome == .reset || outcome == .alreadyRedeemed, var known = credits[account] {
                known.availableCount = max(0, known.availableCount - (outcome == .reset ? 1 : 0))
                credits[account] = known
            }
            if outcome == .noCredit { credits[account] = CodexResetCredits(availableCount: 0) }
            return outcome
        } catch {
            if isSettled(error) { pendingKeys[account] = nil }
            throw error
        }
    }

    private func acquire(_ account: String) async {
        guard held.contains(account) else {
            held.insert(account)
            return
        }
        await withCheckedContinuation { waiters[account, default: []].append($0) }
    }

    private func release(_ account: String) {
        if var queue = waiters[account], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[account] = queue.isEmpty ? nil : queue
            next.resume() // The account stays held, by the next redemption.
        } else {
            held.remove(account)
        }
    }

    /// Delays between confirmation reads after a reset: three retries, from one second, doubling.
    static let confirmationDelays: [TimeInterval] = [1, 2, 4]

    /// Reads the limits again after a redemption until a reading newer than `before` shows
    /// them, trying again after each of `delays`: a failed read would leave the limits from
    /// before the reset, which are known to be stale. True once confirmed; an outcome other
    /// than a reset needs no confirming.
    static func confirm(_ outcome: Outcome, before: Date?, delays: [TimeInterval] = confirmationDelays,
                        sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
                        refresh: @escaping @Sendable () async -> AgentUsageLimitsReading?) async -> Bool {
        guard outcome == .reset else { return true }
        func confirmed(_ reading: AgentUsageLimitsReading?) -> Bool {
            guard let reading, reading.failed == false else { return false }
            return before.map { reading.checkedAt > $0 } ?? true
        }
        if confirmed(await refresh()) { return true }
        for delay in delays {
            await sleep(delay)
            if confirmed(await refresh()) { return true }
        }
        return false
    }
}

/// What a confirmation read needs of a usage reading.
struct AgentUsageLimitsReading: Sendable, Equatable {
    var checkedAt: Date
    var failed: Bool
}
