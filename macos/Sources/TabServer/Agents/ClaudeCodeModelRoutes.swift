import Foundation

/// The model IDs Claude Code takes on Bedrock, Vertex and gateways. There it doesn't accept a
/// first-party slug such as `claude-opus-5-5`: it sends it as is, or runs its default model when
/// `availableModels` leaves the slug out. Its own model list names the ID that works, often a
/// family alias that `ANTHROPIC_DEFAULT_*_MODEL` points at a backend ID.
///
/// Behavioral reference: the provider source's ClaudeCodeModelRoutes.ts and
/// `withClaudeCodeModelRoutes` in ClaudeModelCatalog.ts.
enum ClaudeCodeModelRoutes {
    /// One model as Claude Code's `initialize` or model list reports it.
    struct Reported: Equatable {
        var value: String
        var resolvedModel: String?
    }

    /// `claude-opus-5-5[1m]` without its context-window suffix.
    static func withoutContextWindow(_ model: String) -> String {
        guard model.hasSuffix("]"), let open = model.lastIndex(of: "[") else { return model.trimmingCharacters(in: .whitespaces) }
        return String(model[..<open]).trimmingCharacters(in: .whitespaces)
    }

    /// A backend ID as its first-party slug: `us.anthropic.claude-opus-5-5-v1:0` and
    /// `claude-opus-5-5@20261001` both become `claude-opus-5-5`.
    static func firstParty(_ wireModel: String) -> String {
        var model = wireModel
        if let range = model.range(of: #"^(?:[a-z-]+\.)?anthropic\."#, options: .regularExpression) { model.removeSubrange(range) }
        if let range = model.range(of: #"-v\d+(?::\d+)?$"#, options: .regularExpression) { model.removeSubrange(range) }
        if let at = model.lastIndex(of: "@") { model.removeSubrange(at...) }
        return model
    }

    /// For each catalog slug a backend serves under another ID, the ID Claude Code takes.
    /// Empty on the first-party API, where every slug works as it is.
    static func routes(catalog: [String], reported: [Reported]) -> [String: String] {
        let known = Dictionary(catalog.map { (withoutContextWindow($0).lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        var routes: [String: String] = [:]
        for model in reported.prefix(256) where model.value != "default" {
            let wire = withoutContextWindow(model.resolvedModel ?? model.value)
            let plain = firstParty(wire)
            guard plain != wire, let slug = known[plain.lowercased()] ?? known[plain.replacingOccurrences(of: #"-\d{8}$"#, with: "", options: .regularExpression).lowercased()],
                  routes[slug] == nil else { continue }
            routes[slug] = withoutContextWindow(model.value)
        }
        return routes
    }

    /// The ID to send for `model`, keeping its `[1m]` suffix; `model` itself without a route.
    static func route(_ model: String, routes: [String: String]) -> String {
        let plain = withoutContextWindow(model)
        guard let routed = routes[plain] ?? routes.first(where: { $0.key.lowercased() == plain.lowercased() })?.value else { return model }
        let suffix = model.hasSuffix("]") ? model.lastIndex(of: "[").map { String(model[$0...]) } ?? "" : ""
        return routed + suffix
    }

    /// Variables that change how Claude Code resolves model IDs: when a launch sets any of them
    /// differently from the probe, the probe's routes don't hold for it.
    static func modelSettingsKey(_ environment: [String: String]) -> String {
        let prefixes = ["ANTHROPIC_", "CLAUDE_CODE_USE_", "AWS_", "CLOUD_ML_", "VERTEX_"]
        return environment.filter { key, _ in prefixes.contains { key.hasPrefix($0) } && !key.contains("KEY") && !key.contains("TOKEN") && !key.contains("SECRET") }
            .sorted { $0.key < $1.key }.map { $0.key + "=" + $0.value }.joined(separator: "\n")
    }

    /// With gateway model discovery on, Claude Code refreshes its model list in the background
    /// after `initialize`, so a catalog probe waits this long for it before reading the list.
    static func gatewayDiscoveryWait(environment: [String: String]) -> TimeInterval {
        let enabled = (environment["CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        guard !enabled.isEmpty, enabled != "0", enabled != "false",
              !(environment["ANTHROPIC_BASE_URL"] ?? "").trimmingCharacters(in: .whitespaces).isEmpty else { return 0 }
        guard let configured = Double(environment["CLAUDE_CODE_GATEWAY_MODEL_DISCOVERY_TIMEOUT_MS"] ?? ""),
              configured.isFinite, configured > 0 else { return 3 }
        return min(configured, 120_000) / 1000
    }

    /// `ENABLE_TOOL_SEARCH` for a launch of `model`. Claude Code's `auto` defers MCP tools once
    /// they take a share of the context window, which a 1M window never reaches, so on a
    /// long-context model `auto` and `auto:N` become `true`. Nil leaves the variable as it is.
    static func toolSearchOverride(_ configured: String?, model: String?) -> String? {
        guard let model, model.lowercased().hasSuffix("[1m]"), let value = configured?.trimmingCharacters(in: .whitespaces) else { return nil }
        if value == "auto" { return "true" }
        guard value.hasPrefix("auto:") else { return nil }
        guard let percent = Int(value.dropFirst(5).trimmingCharacters(in: .whitespaces)) else { return "true" }
        let clamped = min(100, max(0, percent))
        return clamped > 0 && clamped < 100 ? "true" : nil
    }
}
