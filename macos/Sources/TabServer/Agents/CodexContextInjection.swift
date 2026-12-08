import Foundation

/// Context Tab gives a Codex thread beside the person's messages: its runtime and workspace
/// instructions as `turn/start`'s `additionalContext`, restored with `thread/inject_items`
/// after an older Codex compacts them away, and a handed-off conversation's history.
///
/// Behavioral reference: apps/server/src/provider/CodexDeveloperInstructions.ts
/// (`CODEX_ADDITIONAL_CONTEXT_VALUE_MAX_BYTES`, numbered keys) and
/// orchestration-v2/Adapters/CodexAdapterV2.ts (`restoreAdditionalContext`).
enum CodexContextInjection {
    /// Codex silently truncates an `additionalContext` value over 1,000 tokens, which it counts
    /// as UTF-8 bytes / 4. Every value Tab sends stays strictly under it.
    static let valueMaxBytes = 4000
    /// Most parts one entry is split into; keys are numbered with two digits so Codex, which
    /// sends them in key order, keeps them in order.
    static let maxParts = 99
    /// The first Codex whose compaction keeps `additionalContext`; older ones drop it.
    static let compactionKeepsContextVersion = (major: 0, minor: 171)

    /// Who wrote an entry: Tab's own instructions are `application`, developer context; text
    /// another program wrote, such as an MCP server, is `untrusted` and reaches the model as
    /// quoted user input.
    enum Kind: String, Sendable, Equatable {
        case application, untrusted
    }

    struct Entry: Sendable, Equatable {
        var key: String
        var kind: Kind
        var value: String
        init(key: String, kind: Kind = .application, value: String) {
            self.key = key; self.kind = kind; self.value = value
        }
    }

    /// A message of a conversation handed to Codex from another provider.
    struct HistoryMessage: Sendable, Equatable {
        enum Role: String, Sendable { case user, assistant }
        var role: Role
        var text: String
    }

    /// `value` in parts each strictly under `valueMaxBytes`, split at a line break where one
    /// is near, never inside a character.
    static func chunks(_ value: String, limit: Int = valueMaxBytes) -> [String] {
        let budget = max(limit - 1, 4)
        var parts: [String] = []
        var rest = Substring(value)
        while rest.utf8.count > budget {
            var end = rest.utf8.index(rest.utf8.startIndex, offsetBy: budget)
            // Back off to a character boundary.
            while end > rest.startIndex, rest.utf8[end] & 0xC0 == 0x80 { end = rest.utf8.index(before: end) }
            var cut = String.Index(end, within: rest) ?? end
            // Prefer the last line break in the second half of the part.
            let window = rest[rest.startIndex..<cut]
            if let newline = window.lastIndex(of: "\n"),
               window.utf8.distance(from: window.startIndex, to: newline) >= budget / 2 {
                cut = window.index(after: newline)
            }
            guard cut > rest.startIndex else { break }
            parts.append(String(rest[rest.startIndex..<cut]))
            rest = rest[cut...]
        }
        if !rest.isEmpty || parts.isEmpty { parts.append(String(rest)) }
        return parts
    }

    /// `turn/start`'s `additionalContext` for `entries`: each value split into parts under the
    /// cap, a split one under numbered keys (`tab_runtime_01`, `tab_runtime_02`). Empty
    /// values are left out; nil when nothing is left.
    static func additionalContext(_ entries: [Entry]) -> [String: Any]? {
        var context: [String: Any] = [:]
        for entry in entries {
            let value = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, let key = sanitizedKey(entry.key) else { continue }
            let parts = Array(chunks(value).prefix(maxParts))
            if parts.count == 1 {
                context[key] = ["kind": entry.kind.rawValue, "value": parts[0]]
            } else {
                for (index, part) in parts.enumerated() {
                    context[key + "_" + String(format: "%02d", index + 1)] = ["kind": entry.kind.rawValue, "value": part]
                }
            }
        }
        return context.isEmpty ? nil : context
    }

    /// The items `thread/inject_items` restores `context` with, in key order: developer
    /// messages for Tab's own entries, quoted user messages for untrusted ones.
    static func injectItems(_ context: [String: Any]) -> [[String: Any]] {
        context.keys.sorted().compactMap { key in
            guard let entry = context[key] as? [String: Any], let value = entry["value"] as? String else { return nil }
            if entry["kind"] as? String == Kind.untrusted.rawValue {
                return message(role: "user", text: "<external_\(key)>\(value)</external_\(key)>")
            }
            return message(role: "developer", text: "<\(key)>\(value)</\(key)>")
        }
    }

    /// The items `thread/inject_items` gives a new thread for a conversation handed over from
    /// another provider, so Codex reads it as its own history rather than as one long prompt.
    /// Keeps the newest messages within `maxBytes`.
    static func historyItems(_ history: [HistoryMessage], maxBytes: Int = 512 * 1024) -> [[String: Any]] {
        var kept: [HistoryMessage] = []
        var bytes = 0
        for message in history.reversed() {
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            guard bytes + text.utf8.count <= maxBytes else { break }
            bytes += text.utf8.count
            kept.append(HistoryMessage(role: message.role, text: text))
        }
        return kept.reversed().map { message in
            message.role == .user
                ? Self.message(role: "user", text: message.text)
                : ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": message.text]]]
        }
    }

    /// Whether a Codex of `version` drops `additionalContext` when it compacts a thread, so
    /// Tab restores it after. An unknown version is taken to drop it.
    static func compactionDropsContext(version: String?) -> Bool {
        guard let version, let (major, minor) = majorMinor(version) else { return true }
        let keeps = compactionKeepsContextVersion
        return major < keeps.major || (major == keeps.major && minor < keeps.minor)
    }

    /// The version in Codex's `initialize` `userAgent`, such as `0.171.0` in
    /// `tab/0.171.0 (Mac OS 27.0; arm64)`.
    static func version(userAgent: String?) -> String? {
        guard let userAgent, let slash = userAgent.firstIndex(of: "/") else { return nil }
        let rest = userAgent[userAgent.index(after: slash)...]
        let version = rest.prefix { !$0.isWhitespace }
        return version.isEmpty ? nil : String(version.prefix(64))
    }

    private static func majorMinor(_ version: String) -> (Int, Int)? {
        let parts = version.split(separator: ".")
        guard parts.count >= 2, let major = Int(parts[0]),
              let minor = Int(parts[1].prefix { $0.isNumber }) else { return nil }
        return (major, minor)
    }

    private static func message(role: String, text: String) -> [String: Any] {
        ["type": "message", "role": role, "content": [["type": "input_text", "text": text]]]
    }

    /// Keys are lowercase words, so the tags they become are well formed.
    private static func sanitizedKey(_ key: String) -> String? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789_")
        let cleaned = String(key.lowercased().map { allowed.contains($0) ? $0 : "_" }.prefix(64))
        return cleaned.isEmpty ? nil : cleaned
    }
}
