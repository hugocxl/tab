import Foundation

/// Codex's service tiers, such as Fast and Ultrafast: which a model offers, from its
/// `model/list` entry, and which one a turn asks for. A tier goes with `turn/start`, and a
/// running thread changes it with `thread/settings/update`, which also holds for the
/// follow-ups steered into its turn.
///
/// Behavioral reference: orchestration-v2/Adapters/CodexAdapterV2.ts (`serviceTier` on
/// turn/start, `thread/settings/update` before `turn/steer`).
struct CodexServiceTier: Equatable, Sendable {
    var id: String
    var name: String
    var description: String?

    /// The tiers a `model/list` entry offers: `serviceTiers`, or the older
    /// `additionalSpeedTiers` names.
    static func tiers(_ model: [String: Any]) -> [CodexServiceTier] {
        if let tiers = model["serviceTiers"] as? [Any] {
            return tiers.prefix(16).compactMap { tier in
                if let id = tier as? String { return clean(id).map { CodexServiceTier(id: $0, name: displayName($0)) } }
                guard let tier = tier as? [String: Any], let id = clean(tier["id"] as? String) else { return nil }
                return CodexServiceTier(id: id, name: clean(tier["name"] as? String) ?? displayName(id),
                                        description: (tier["description"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(512)) })
            }
        }
        return (model["additionalSpeedTiers"] as? [String] ?? []).prefix(16).compactMap { id in
            clean(id).map { CodexServiceTier(id: $0, name: displayName($0)) }
        }
    }

    /// The tier a `model/list` entry uses when none is asked for.
    static func defaultTier(_ model: [String: Any]) -> String? {
        clean(model["defaultServiceTier"] as? String)
    }

    /// The tier the person's Codex config chooses, `service_tier`.
    static func configured(_ config: [String: Any]) -> String? {
        clean(config["service_tier"] as? String)
    }

    /// The tier a turn asks for: the one chosen, else the config's. A model whose entry lists
    /// its tiers only gets one of them; an entry that lists none, or a model Tab hasn't read,
    /// gets the choice as is, so Codex refuses it visibly if it must.
    static func resolve(chosen: String?, configured: String?, model: [String: Any]?) -> String? {
        guard let tier = clean(chosen) ?? clean(configured) else { return nil }
        guard let model else { return tier }
        let offered = tiers(model)
        if offered.isEmpty || offered.contains(where: { $0.id == tier }) { return tier }
        return defaultTier(model) == tier ? tier : nil
    }

    /// `thread/settings/update`'s parameters for `tier`; nil clears it back to Codex's default.
    static func settingsUpdate(threadID: String, tier: String?) -> [String: Any] {
        ["threadId": threadID, "serviceTier": tier.map { $0 as Any } ?? NSNull()]
    }

    /// The tier in a `thread/settings/updated` notification, when it says one.
    static func updated(_ params: [String: Any]) -> String?? {
        let settings = params["threadSettings"] as? [String: Any] ?? params
        guard settings.keys.contains("serviceTier") else { return nil }
        return .some(clean(settings["serviceTier"] as? String))
    }

    private static func clean(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty, value.utf8.count <= 64 else { return nil }
        return value
    }

    private static func displayName(_ id: String) -> String {
        id.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}
