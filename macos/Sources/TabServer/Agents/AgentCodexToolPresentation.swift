import Foundation

/// Mirrors CodexAdapterV2's dynamic-tool projection before display formatting.
/// Keep content blocks intact so text, images and resource links can coexist.
internal func agentCodexDynamicToolName(_ item: [String: Any]) -> String {
    let tool = item["tool"] as? String ?? "Tool"
    if item["type"] as? String == "mcpToolCall" {
        return (item["server"] as? String).map { $0 + "." + tool } ?? tool
    }
    let namespace = (item["namespace"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    return [namespace, tool].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ".")
}

internal func agentCodexDynamicToolOutput(_ item: [String: Any]) -> Any? {
    if item["type"] as? String == "dynamicToolCall" {
        if let content = item["contentItems"], !(content is NSNull) { return content }
        return item["success"] as? Bool == false ? ["success": false] : nil
    }
    let result = item["result"] as? [String: Any]
    let structured = result?["structuredContent"]
    let output = structured != nil && !(structured is NSNull) ? structured : result?["content"]
    guard let error = item["error"], !(error is NSNull) else { return output }
    var value: [String: Any] = [:]
    if let message = (error as? [String: Any])?["message"] { value["error"] = message }
    if let output { value["result"] = output }
    return value
}

/// Mirrors the result projection without serializing provider dictionaries again.
/// Image extraction supplies exact subtree replacements, preserving adjacent keys.
internal func agentCodexDynamicToolOutputJSON(_ item: [String: Any], source: AgentProviderJSON?, replacements: [AgentProviderJSON.Replacement] = []) -> String? {
    guard let source else { return nil }
    let root: [AgentProviderJSON.Component] = [.key("params"), .key("item")]
    if item["type"] as? String == "dynamicToolCall" {
        guard let content = item["contentItems"], !(content is NSNull) else { return nil }
        return source.value(at: root + [.key("contentItems")], replacing: replacements)
    }
    let result = item["result"] as? [String: Any]
    let structured = result?["structuredContent"]
    let key = structured != nil && !(structured is NSNull) ? "structuredContent" : "content"
    let output = source.value(at: root + [.key("result"), .key(key)], replacing: replacements)
    guard let error = item["error"], !(error is NSNull) else { return output }
    var fields: [String] = []
    if let message = source.value(at: root + [.key("error"), .key("message")]) { fields.append("\"error\":" + message) }
    if let output { fields.append("\"result\":" + output) }
    return "{" + fields.joined(separator: ",") + "}"
}

// MARK: File changes

/// A path for a patch header, quoted as Git quotes one when it holds anything but plain
/// printable ASCII, and always quoted when it holds a space so it stays one token.
private func agentCodexPatchPath(_ path: String) -> String {
    let needsEscape = path.utf8.contains(where: { $0 < 32 || $0 > 126 || $0 == 34 || $0 == 92 })
    guard needsEscape || path.contains(" ") else { return path }
    let escapes: [UInt8: String] = [7: "\\a", 8: "\\b", 9: "\\t", 10: "\\n", 11: "\\v", 12: "\\f", 13: "\\r", 34: "\\\"", 92: "\\\\"]
    return "\"" + path.utf8.map { byte in
        escapes[byte] ?? ((32...126).contains(byte) ? String(UnicodeScalar(byte)) : String(format: "\\%03o", byte))
    }.joined() + "\""
}

/// One file of a Codex `fileChange` as a Git patch with its own `diff --git` header, so a
/// multi-file patch splits where each file begins. Codex records an added or deleted file
/// as its raw contents, which become a hunk adding or removing every line.
internal func agentCodexFileChangePatch(path: String, kind: String, movePath: String?, diff: String) -> String {
    let newPath = kind == "update" ? movePath ?? path : path
    let git = "diff --git \(agentCodexPatchPath("a/" + path)) \(agentCodexPatchPath("b/" + newPath))\n"
    var section: String
    if kind == "update", diff.hasPrefix("diff --git ") {
        section = diff
    } else if kind == "update", diff.hasPrefix("--- ") {
        section = git + diff
    } else {
        var hunks = diff
        if kind != "update", !diff.isEmpty {
            var lines = diff.components(separatedBy: "\n")
            let finalNewline = diff.hasSuffix("\n")
            if finalNewline { lines.removeLast() }
            let added = kind == "add"
            let range = "1,\(lines.count)"
            hunks = "@@ -\(added ? "0,0" : range) +\(added ? range : "0,0") @@\n"
                + lines.map { (added ? "+" : "-") + $0 }.joined(separator: "\n") + "\n"
                + (finalNewline ? "" : "\\ No newline at end of file\n")
        }
        let before = kind == "add" ? "/dev/null" : agentCodexPatchPath("a/" + path)
        let after = kind == "delete" ? "/dev/null" : agentCodexPatchPath("b/" + newPath)
        section = git + "--- \(before)\n+++ \(after)\n" + hunks
    }
    return section.hasSuffix("\n") ? section : section + "\n"
}

/// The change's kind (`add`, `delete` or `update`) and the path an update moves the file to.
internal func agentCodexFileChangeKind(_ change: [String: Any]) -> (kind: String, movePath: String?) {
    let kind = change["kind"] as? [String: Any]
    let type = kind?["type"] as? String ?? change["kind"] as? String ?? "update"
    let move = type == "update" ? (kind?["move_path"] ?? kind?["movePath"]) as? String : nil
    return (type, move.flatMap { $0.isEmpty ? nil : $0 })
}

/// Every file of a Codex `fileChange` item as one patch.
internal func agentCodexFileChangesPatch(_ changes: [[String: Any]]) -> String {
    changes.compactMap { change -> String? in
        guard let path = change["path"] as? String else { return nil }
        let (kind, move) = agentCodexFileChangeKind(change)
        return agentCodexFileChangePatch(path: path, kind: kind, movePath: move, diff: change["diff"] as? String ?? "")
    }.joined()
}

// MARK: Tool surfaces

/// What a Codex tool call shows of where it acts: the browser and page of a Browser Use call,
/// the app of a Computer Use call, or the connector and action of an app's call.
internal struct AgentCodexToolSurface: Equatable {
    /// What the row calls the call, such as "Chrome · navigate".
    var title: String?
    /// The page the call acted on.
    var urls: [String] = []
    /// Whether it acted in a browser.
    var isBrowser = false
}

private func agentCodexDisplayName(_ value: Any?) -> String? {
    guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
    return String(text.prefix(80))
}

private func agentCodexBrowserName(_ value: Any?) -> String? {
    guard let name = agentCodexDisplayName(value) else { return nil }
    let lower = name.lowercased()
    if lower.contains("chrome") || lower == "chromium" { return "Chrome" }
    if lower.contains("edge") { return "Microsoft Edge" }
    if lower.contains("firefox") { return "Firefox" }
    if lower.contains("safari") { return "Safari" }
    if lower == "iab" || lower.contains("in-app") { return "Browser" }
    return name
}

private func agentCodexWebURL(_ value: Any?) -> String? {
    guard let text = value as? String, let url = URL(string: text), url.scheme == "https" || url.scheme == "http",
          url.host != nil, text.utf8.count <= 4096 else { return nil }
    return text
}

internal func agentCodexToolSurface(_ item: [String: Any]) -> AgentCodexToolSurface? {
    let tool = agentCodexDisplayName(item["tool"])
    let meta = (item["result"] as? [String: Any])?["_meta"] as? [String: Any]
    let surface = meta?["codex/toolSurface"] as? [String: Any]
    let app = item["appContext"] as? [String: Any]
    func titled(_ name: String) -> String { tool.map { name + " · " + $0 } ?? name }
    switch surface?["kind"] as? String {
    case "browserUse":
        let screenshot = surface?["screenshot"] as? [String: Any]
        let browserUse = meta?["browser_use"] as? [String: Any]
        let tabs = (surface?["openTabs"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        let page = agentCodexWebURL(screenshot?["pageUrl"]) ?? agentCodexWebURL(browserUse?["url"])
            ?? tabs.reversed().lazy.compactMap { agentCodexWebURL($0["url"]) }.first
        let name = agentCodexBrowserName(app?["appName"]) ?? agentCodexBrowserName(surface?["browserFamily"])
            ?? agentCodexBrowserName(surface?["backend"]) ?? "Browser"
        return .init(title: titled(name), urls: page.map { [$0] } ?? [], isBrowser: true)
    case "computerUse":
        let arguments = item["arguments"] as? [String: Any]
        let target = surface?["app"] as? [String: Any]
        let name = agentCodexDisplayName(app?["appName"]) ?? agentCodexDisplayName(arguments?["appName"])
            ?? agentCodexDisplayName(arguments?["application"]) ?? agentCodexDisplayName(arguments?["app"])
            ?? agentCodexDisplayName(target?["displayName"]) ?? agentCodexDisplayName(target?["appId"]) ?? "Computer Use"
        return .init(title: titled(name))
    default:
        guard let app else { return nil }
        let name = agentCodexDisplayName(app["appName"]) ?? agentCodexDisplayName(app["connectorId"])
        guard let name else { return nil }
        let action = agentCodexDisplayName(app["actionName"]) ?? tool
        return .init(title: action.map { name + " · " + $0 } ?? name)
    }
}

// MARK: Hooks

/// A Codex `hook/completed` run as a transcript notice: its warnings, or why it stopped the
/// turn. Nil when the hook said nothing worth showing.
internal func agentCodexHookNotice(_ params: [String: Any]) -> (text: String, detail: String, stopped: Bool)? {
    guard let run = params["run"] as? [String: Any] else { return nil }
    let entries = (run["entries"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
    func text(_ kind: String) -> String {
        entries.filter { $0["kind"] as? String == kind }
            .compactMap { ($0["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }
    let event = agentCodexDisplayName(run["eventName"]) ?? "Codex"
    let label = event + " hook" + (agentCodexDisplayName(run["source"]).map { " (\($0))" } ?? "")
    let stopped = run["status"] as? String == "stopped"
    let reason = stopped ? text("stop") : ""
    let warning = text("warning")
    if !reason.isEmpty { return ("The \(label) stopped the response.", String(reason.prefix(4096)), true) }
    guard !warning.isEmpty else { return nil }
    return ("The \(label) reported a warning.", String(warning.prefix(4096)), false)
}
