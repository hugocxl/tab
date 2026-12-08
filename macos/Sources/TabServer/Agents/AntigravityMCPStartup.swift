import Foundation

/// Antigravity starts the MCP servers in `<gemini dir>/config/mcp_config.json` in the
/// background, so a prompt sent at once can run before their tools exist. Its language
/// server, whose port `agy` logs, knows which have settled: the first prompt of a process
/// waits, briefly, until each server the config turns on is ready or failed. From the
/// provider source's AntigravityAcpSupport.ts.
internal enum AntigravityMCPStartup {
    /// The longest the first prompt waits, and how often it asks.
    static let limit: TimeInterval = 10
    static let interval: TimeInterval = 0.25

    static let settledStatuses: Set<String> = ["MCP_SERVER_STATUS_READY", "MCP_SERVER_STATUS_ERROR",
                                               "MCP_SERVER_STATUS_DISABLED_BY_ADMIN"]

    /// The MCP servers `config/mcp_config.json` turns on, and those of each enabled plugin's
    /// `config/plugins/<plugin>/mcp_config.json`, which agy reports as `<plugin>_<server>`.
    static func serverNames(geminiDirectory: URL) -> [String] {
        let config = geminiDirectory.appendingPathComponent("config", isDirectory: true)
        var names = enabledServers(config.appendingPathComponent("mcp_config.json"))
        let plugins = config.appendingPathComponent("plugins", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: plugins.path), !entries.isEmpty else { return names }
        var disabled = Set<String>()
        if let data = try? Data(contentsOf: config.appendingPathComponent("config.json")), data.count <= 1024 * 1024,
           let preferences = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["plugins"] as? [String: Any] {
            disabled = Set(preferences.compactMap { name, value in (value as? [String: Any])?["enabled"] as? Bool == false ? name : nil })
        }
        for plugin in entries.sorted().prefix(256) where !disabled.contains(plugin) && !plugin.hasPrefix(".") {
            names += enabledServers(plugins.appendingPathComponent(plugin).appendingPathComponent("mcp_config.json")).map { plugin + "_" + $0 }
        }
        return names
    }

    /// The servers an `mcp_config.json` turns on, `{mcpServers: {name: {disabled?}}}`; none for
    /// a file that is missing, empty or unreadable, as agy writes it empty.
    static func enabledServers(_ url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= 1024 * 1024,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = object["mcpServers"] as? [String: Any] else { return [] }
        return servers.compactMap { name, value in
            guard let server = value as? [String: Any] else { return nil }
            return server["disabled"] as? Bool == true ? nil : name
        }.sorted()
    }

    /// The port of the language server's plain HTTP listener, from `agy`'s log.
    static func port(log: String) -> Int? {
        guard let regex = try? NSRegularExpression(
            pattern: #"^I.* server\.go:\d+\] Language server listening on random port at (\d+) for HTTP\r?$"#,
            options: [.anchorsMatchLines]) else { return nil }
        let ns = log as NSString
        guard let match = regex.firstMatch(in: log, range: NSRange(location: 0, length: ns.length)),
              let port = Int(ns.substring(with: match.range(at: 1))), (1...65_535).contains(port) else { return nil }
        return port
    }

    /// Whether every server in `names` settled, by `GetMcpServerStates`'s answer:
    /// `{states: [{spec: {serverName}, status}]}`.
    static func settled(_ names: [String], states body: Data) -> Bool? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        let states = object["states"] as? [[String: Any]] ?? []
        let done = Set(states.compactMap { state -> String? in
            guard let status = state["status"] as? String, settledStatuses.contains(status) else { return nil }
            return (state["spec"] as? [String: Any])?["serverName"] as? String
        })
        return names.allSatisfy(done.contains)
    }

    static func statesRequest(port: Int) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/GetMcpServerStates")!)
        request.httpMethod = "POST"
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        request.timeoutInterval = 2
        return request
    }

    /// A session for the language server on this Mac: no cache, no cookies, no proxies.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 2
        configuration.timeoutIntervalForResource = 3
        return URLSession(configuration: configuration)
    }()
}
