import Foundation

/// Model IDs as people read them.
public enum AgentModelName {
    /// `claude-opus-5-6[1m]` as `Opus 5.6 (1M)`, `gpt-6.1-sol` as `GPT-6.1 Sol` and `gemini-4-neon`
    /// as `Gemini 4 Neon`. A name already written for people stays as it is.
    public static func title(_ id: String) -> String {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" "), trimmed == trimmed.lowercased() else { return trimmed }
        var name = trimmed
        var suffix = ""
        if name.hasSuffix("]"), let open = name.lastIndex(of: "[") {
            suffix = " (" + name[name.index(after: open)...].dropLast().uppercased() + ")"
            name = String(name[..<open])
        }
        // The gateway or vendor before the model: `anthropic/claude-…`, `us.anthropic.claude-…`.
        if let slash = name.lastIndex(of: "/") { name = String(name[name.index(after: slash)...]) }
        if let vendor = name.range(of: "anthropic.") { name = String(name[vendor.upperBound...]) }
        var parts = name.split(separator: "-").map(String.init)
        // A release date tells builds of one model apart, not models.
        if parts.count > 1, let last = parts.last, last.count == 8, isNumber(last) { parts.removeLast() }
        guard let first = parts.first else { return trimmed }
        if first == "claude", parts.count > 1 {
            let words = parts.dropFirst().filter { !isNumber($0) }.map(word)
            let version = parts.dropFirst().filter(isNumber).joined(separator: ".")
            return ((words.isEmpty ? ["Claude"] : words) + (version.isEmpty ? [] : [version])).joined(separator: " ") + suffix
        }
        if first == "gpt", parts.count > 1 {
            return (["GPT-" + parts[1]] + parts.dropFirst(2).map(word)).joined(separator: " ") + suffix
        }
        return parts.map(word).joined(separator: " ") + suffix
    }

    private static func isNumber(_ part: String) -> Bool {
        !part.isEmpty && part.allSatisfy { $0.isASCII && ($0.isNumber || $0 == ".") }
    }

    /// `neon` as `Neon`; `o3` and `4o` keep their case, since that is how they are written.
    private static func word(_ part: String) -> String {
        if part == "gpt" { return "GPT" }
        if part.count <= 3, part.contains(where: \.isNumber) { return part }
        return part.prefix(1).uppercased() + part.dropFirst()
    }
}
