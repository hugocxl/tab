import Foundation
import TabProtocol

/// Codex's MCP servers as a conversation sees them: which are still starting, which failed
/// and why (once each, until it starts), and the stdio servers a loaded thread holds, which
/// a fresh load must drop when the config no longer has them.
///
/// Behavioral reference: orchestration-v2/Adapters/CodexAdapterV2.ts
/// (`mcpServer/startupStatus/updated`, `codexMcpStartupNeedsSignIn`, `pinnedStdioMcpServers`).
struct CodexMcpServers {
    struct Failure: Equatable {
        var server: String
        var message: String
        /// The server needs the person to sign in to it, with `mcpServer/oauth/login`.
        var needsSignIn: Bool
    }

    /// Servers still starting, by thread.
    private(set) var starting: [String: Set<String>] = [:]
    /// Failures already shown, by server, so a server that keeps failing says so once.
    private var shownFailures: Set<String> = []
    /// The stdio servers each loaded thread holds, from the config it loaded with.
    private(set) var pinned: [String: Set<String>] = [:]

    /// What a `mcpServer/startupStatus/updated` notification changes: the activity to show
    /// while servers start (nil when none is starting), and a failure to tell once.
    struct Update: Equatable {
        var activity: String?
        var failure: Failure?
    }

    mutating func startupStatus(_ params: [String: Any]) -> Update? {
        guard let name = (params["name"] as? String).flatMap({ $0.isEmpty ? nil : String($0.prefix(128)) }),
              let status = params["status"] as? String else { return nil }
        let thread = params["threadId"] as? String ?? ""
        var names = starting[thread] ?? []
        if status == "starting" { names.insert(name) } else { names.remove(name) }
        starting[thread] = names.isEmpty ? nil : names
        var failure: Failure?
        switch status {
        case "failed":
            if !shownFailures.contains(name), shownFailures.count < 256 {
                shownFailures.insert(name)
                let error = (params["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                failure = Failure(server: name, message: error.flatMap { $0.isEmpty ? nil : String($0.prefix(1024)) }
                                    ?? "MCP server \(name) failed to start.",
                                  needsSignIn: Self.needsSignIn(params))
            }
        case "ready": shownFailures.remove(name)
        default: break
        }
        return Update(activity: activity, failure: failure)
    }

    /// What the conversation says while servers start.
    var activity: String? {
        let names = starting.values.reduce(into: Set<String>()) { $0.formUnion($1) }.sorted()
        guard !names.isEmpty else { return nil }
        let shown = names.prefix(3).joined(separator: ", ")
        return names.count > 3 ? "Starting MCP servers: \(shown) and \(names.count - 3) more" : "Starting MCP servers: \(shown)"
    }

    /// The transcript notice for a server that failed to start.
    static func notice(_ failure: Failure) -> AgentChatItem {
        let text = failure.needsSignIn
            ? "MCP server \(failure.server) needs you to sign in to it before Codex can use it."
            : "MCP server \(failure.server) didn't start, so Codex works without it."
        return AgentChatItem(id: "codex-mcp-startup-" + failure.server, kind: .notice, text: text, detail: failure.message,
                             workContext: .init(itemType: "mcp_startup", sourceStatus: "failed"))
    }

    static func needsSignIn(_ params: [String: Any]) -> Bool {
        params["failureReason"] as? String == "reauthenticationRequired"
            || (params["error"] as? String ?? "").contains("mcp login")
    }

    /// The names of the stdio servers a `config/read` config defines: those with a `command`.
    static func stdioServers(_ config: [String: Any]) -> Set<String>? {
        guard let servers = config["mcp_servers"] as? [String: Any] else { return config["mcp_servers"] == nil ? [] : nil }
        return Set(servers.compactMap { name, value in
            guard let server = value as? [String: Any], server["command"] is String,
                  server["enabled"] as? Bool != false else { return nil }
            return name
        })
    }

    /// Notes the stdio servers `thread` loaded with.
    mutating func pin(thread: String, config: [String: Any]) {
        guard let names = Self.stdioServers(config) else { return }
        if pinned.count >= 64, pinned[thread] == nil { pinned.removeAll() }
        pinned[thread] = names
    }

    /// Whether `thread` holds a stdio server `config` no longer has: only unsubscribing and
    /// loading it afresh drops it. Pins the new set when it does.
    mutating func needsFreshLoad(thread: String, config: [String: Any]) -> Bool {
        guard let names = Self.stdioServers(config), let held = pinned[thread] else { return false }
        let gone = !held.subtracting(names).isEmpty
        pinned[thread] = names
        return gone
    }

    mutating func forget(thread: String) {
        pinned[thread] = nil
        starting[thread] = nil
    }

    /// A server's status from `mcpServerStatus/list`.
    struct Status: Equatable {
        var name: String
        var state: String?
        var authenticated: Bool?
        var tools: Int
    }

    static func statuses(_ response: [String: Any]) -> (statuses: [Status], next: String?) {
        let rows = (response["data"] as? [[String: Any]] ?? []).prefix(256).compactMap { row -> Status? in
            guard let name = row["name"] as? String, !name.isEmpty else { return nil }
            let auth = row["authStatus"] as? String
            let tools = (row["tools"] as? [String: Any])?.count ?? (row["tools"] as? [Any])?.count ?? 0
            return Status(name: String(name.prefix(128)), state: row["status"] as? String,
                          authenticated: auth.map { $0 != "notLoggedIn" }, tools: tools)
        }
        return (rows, (response["nextCursor"] as? String).flatMap { $0.isEmpty ? nil : $0 })
    }
}
