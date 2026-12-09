import Foundation

// MCP servers handed to an ACP agent's session, and the agent's MCP tool calls read back.
// Behavioral reference: the provider source's packages/provider-acp (mcpOverAcpBridge.ts,
// runtimeModel.ts `extractMcpToolCallIdentity`) and packages/provider-acp-registry
// (mcpTransport.ts).

/// An MCP server Tab offers a session: a command the agent starts, an HTTP endpoint, or both.
struct AcpMcpServer: Equatable, Sendable {
    struct Stdio: Equatable, Sendable {
        var command: String
        var args: [String] = []
        var env: [String: String] = [:]
    }

    struct Http: Equatable, Sendable {
        var url: URL
        var headers: [String: String] = [:]
    }

    var name: String
    var stdio: Stdio?
    var http: Http?
}

/// How a server reaches the agent.
enum AcpMcpTransport: String, Equatable, Sendable {
    /// The agent starts the server's command itself; every agent takes this.
    case stdio
    /// The agent connects to the server's URL itself (`mcpCapabilities.http`).
    case http
    /// Tab carries the server's messages over ACP (`mcpCapabilities.acp`: `mcp/connect`,
    /// `mcp/message`, `mcp/disconnect`).
    case acp
}

enum AcpMcpNegotiation {
    struct Capabilities: Equatable {
        var http = false
        var sse = false
        var acp = false
    }

    /// The MCP transports the initialized agent advertises.
    static func capabilities(_ initialized: [String: Any]?) -> Capabilities {
        let agent = initialized?["agentCapabilities"] as? [String: Any]
        let mcp = (agent?["mcpCapabilities"] ?? agent?["mcp"]) as? [String: Any] ?? [:]
        return Capabilities(http: mcp["http"] as? Bool == true, sse: mcp["sse"] as? Bool == true,
                            acp: AcpAgentRuntime.advertises(mcp["acp"]))
    }

    /// The transport a server goes by: HTTP where both sides take it and the agent prefers
    /// it or the server has no command; the command otherwise; and over ACP for an HTTP-only
    /// server the agent can't reach itself. Nil when the agent can't take the server at all.
    static func transport(_ server: AcpMcpServer, capabilities: Capabilities, prefersHttp: Bool) -> AcpMcpTransport? {
        if server.http != nil, capabilities.http, prefersHttp || server.stdio == nil { return .http }
        if server.stdio != nil { return .stdio }
        if server.http != nil, capabilities.acp { return .acp }
        return nil
    }

    /// The `mcpServers` a `session/new`, `session/load` or `session/resume` sends, and the
    /// servers Tab carries over ACP by the ID each descriptor names.
    static func descriptors(_ servers: [AcpMcpServer], capabilities: Capabilities,
                            prefersHttp: Bool) -> (descriptors: [[String: Any]], bridged: [String: AcpMcpServer]) {
        var descriptors: [[String: Any]] = []
        var bridged: [String: AcpMcpServer] = [:]
        func pairs(_ map: [String: String]) -> [[String: String]] {
            map.keys.sorted().map { ["name": $0, "value": map[$0] ?? ""] }
        }
        for server in servers {
            switch transport(server, capabilities: capabilities, prefersHttp: prefersHttp) {
            case .http?:
                guard let http = server.http else { continue }
                descriptors.append(["type": "http", "name": server.name, "url": http.url.absoluteString, "headers": pairs(http.headers)])
            case .stdio?:
                guard let stdio = server.stdio else { continue }
                descriptors.append(["name": server.name, "command": stdio.command, "args": stdio.args, "env": pairs(stdio.env)])
            case .acp?:
                let id = "tab-mcp-\(bridged.count + 1)"
                bridged[id] = server
                descriptors.append(["type": "acp", "name": server.name, "id": id])
            case nil:
                ServerLog.info("The agent can't take the MCP server \(server.name); it is left out")
            }
        }
        return (descriptors, bridged)
    }
}

// MARK: - MCP over ACP

/// Somewhere an MCP message goes: the server's HTTP endpoint, or a test's stand-in. Answers a
/// request with its reply, and a notification with nil.
protocol AcpMcpEndpoint: AnyObject, Sendable {
    func send(_ message: [String: Any], completion: @escaping @Sendable (Result<[String: Any]?, Error>) -> Void)
    func close()
}

/// Carries an agent's `mcp/connect`, `mcp/message` and `mcp/disconnect` to the servers Tab
/// offered it over ACP. Connections are capped, as are messages; answers come on the
/// runtime's queue through the completions it passes.
final class AcpMcpBridge: @unchecked Sendable {
    static let maxConnections = 16
    static let maxMessageBytes = 8 * 1024 * 1024

    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    private let servers: [String: AcpMcpServer]
    private let makeEndpoint: (AcpMcpServer) -> AcpMcpEndpoint?
    private let lock = NSLock()
    private var connections: [String: AcpMcpEndpoint] = [:]
    private var nextRequest = 0

    init(servers: [String: AcpMcpServer],
         makeEndpoint: @escaping (AcpMcpServer) -> AcpMcpEndpoint? = { server in server.http.map(AcpMcpHttpEndpoint.init) }) {
        self.servers = servers
        self.makeEndpoint = makeEndpoint
    }

    var isEmpty: Bool { servers.isEmpty }
    static let methods: Set<String> = ["mcp/connect", "mcp/message", "mcp/disconnect"]

    /// `mcp/connect {acpId}`: opens a connection and answers `{connectionId}`.
    func connect(_ params: [String: Any]) throws -> [String: Any] {
        guard let id = (params["acpId"] ?? params["id"]) as? String, let server = servers[id] else {
            throw Failure(message: "Tab offered no MCP server with that ID.")
        }
        return try lock.withLock {
            guard connections.count < Self.maxConnections else { throw Failure(message: "Too many MCP connections are open.") }
            guard let endpoint = makeEndpoint(server) else { throw Failure(message: "Tab can't reach the MCP server \(server.name).") }
            let connection = "tab-mcp-connection-\(UUID().uuidString.lowercased())"
            connections[connection] = endpoint
            return ["connectionId": connection]
        }
    }

    /// `mcp/message {connectionId, method, params}`: a request, whose reply's result or
    /// error the completion gets; without a wire ID it is a notification, answered at once.
    func message(_ params: [String: Any], completion: @escaping @Sendable (Result<Any, Error>) -> Void) {
        guard let connection = params["connectionId"] as? String, let endpoint = lock.withLock({ connections[connection] }),
              let method = params["method"] as? String else {
            return completion(.failure(Failure(message: "That MCP connection isn't open.")))
        }
        var message: [String: Any] = ["jsonrpc": "2.0", "method": method]
        if let inner = params["params"] { message["params"] = inner }
        let isNotification = params["notification"] as? Bool == true || method.hasPrefix("notifications/")
        if !isNotification { message["id"] = lock.withLock { nextRequest += 1; return nextRequest } }
        guard let data = try? JSONSerialization.data(withJSONObject: message), data.count <= Self.maxMessageBytes else {
            return completion(.failure(Failure(message: "The MCP message is larger than Tab carries.")))
        }
        endpoint.send(message) { result in
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let reply):
                guard !isNotification else { return completion(.success([String: Any]())) }
                if let error = reply?["error"] as? [String: Any] {
                    completion(.failure(Failure(message: (error["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                                                ?? "The MCP server returned an error.")))
                } else {
                    completion(.success(reply?["result"] ?? [String: Any]()))
                }
            }
        }
    }

    /// `mcp/disconnect {connectionId}`.
    func disconnect(_ params: [String: Any]) -> [String: Any] {
        if let connection = params["connectionId"] as? String, let endpoint = lock.withLock({ connections.removeValue(forKey: connection) }) {
            endpoint.close()
        }
        return [:]
    }

    var openConnections: Int { lock.withLock { connections.count } }

    func disposeAll() {
        let all = lock.withLock { () -> [AcpMcpEndpoint] in
            defer { connections.removeAll() }
            return Array(connections.values)
        }
        for endpoint in all { endpoint.close() }
    }
}

/// An MCP server's Streamable HTTP endpoint: each message is POSTed, the answer read as JSON
/// or as the first JSON-RPC reply of an event stream, and the session the server names kept.
final class AcpMcpHttpEndpoint: AcpMcpEndpoint, @unchecked Sendable {
    private let http: AcpMcpServer.Http
    private let lock = NSLock()
    private var sessionID: String?
    private var protocolVersion: String?
    private var tasks: [URLSessionDataTask] = []

    init(_ http: AcpMcpServer.Http) { self.http = http }

    func send(_ message: [String: Any], completion: @escaping @Sendable (Result<[String: Any]?, Error>) -> Void) {
        var request = URLRequest(url: http.url, timeoutInterval: 10 * 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        for (name, value) in http.headers { request.setValue(value, forHTTPHeaderField: name) }
        lock.withLock {
            if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
            if let protocolVersion { request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version") }
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: message)
        let isRequest = message["id"] != nil
        let task = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            if let error { return completion(.failure(error)) }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return completion(.failure(AcpMcpBridge.Failure(message: "The MCP server answered with an error.")))
            }
            guard let data, data.count <= AcpMcpBridge.maxMessageBytes else {
                return completion(.failure(AcpMcpBridge.Failure(message: "The MCP server's answer is larger than Tab carries.")))
            }
            let reply = Self.reply(data, contentType: http.value(forHTTPHeaderField: "Content-Type"))
            self?.lock.withLock {
                if let session = http.value(forHTTPHeaderField: "Mcp-Session-Id") { self?.sessionID = session }
                if let version = (reply?["result"] as? [String: Any])?["protocolVersion"] as? String { self?.protocolVersion = version }
            }
            if isRequest, reply == nil { return completion(.failure(AcpMcpBridge.Failure(message: "The MCP server sent no answer."))) }
            completion(.success(reply))
        }
        lock.withLock {
            tasks.removeAll { $0.state == .completed }
            tasks.append(task)
        }
        task.resume()
    }

    /// The JSON-RPC reply in a JSON body or an event stream's `data:` lines.
    static func reply(_ data: Data, contentType: String?) -> [String: Any]? {
        if contentType?.lowercased().contains("text/event-stream") == true {
            let text = String(decoding: data, as: UTF8.self)
            for event in text.components(separatedBy: "\n\n") {
                let payload = event.split(separator: "\n").filter { $0.hasPrefix("data:") }
                    .map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
                if let json = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
                   json["result"] != nil || json["error"] != nil { return json }
            }
            return nil
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func close() {
        let (open, session) = lock.withLock { (tasks, sessionID) }
        for task in open { task.cancel() }
        guard let session else { return }
        var request = URLRequest(url: http.url, timeoutInterval: 5)
        request.httpMethod = "DELETE"
        request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id")
        for (name, value) in http.headers { request.setValue(value, forHTTPHeaderField: name) }
        URLSession.shared.dataTask(with: request).resume()
    }
}

// MARK: - MCP tool identity

/// Which MCP server and tool an agent's tool call ran. ACP has no typed MCP calls, so each
/// agent's own way of reporting them is read: metadata, wrapper inputs, titles and commands.
struct AcpMcpToolIdentity: Equatable {
    var server: String
    var tool: String
    var input: [String: AnyHashable]?

    static func == (lhs: AcpMcpToolIdentity, rhs: AcpMcpToolIdentity) -> Bool {
        lhs.server == rhs.server && lhs.tool == rhs.tool && lhs.input == rhs.input
    }

    /// Tab's own MCP server (`tab mcp`) and its tools.
    static let tabServer = "tab"
    static let tabTools: Set<String> = ["list_repositories", "list_agents", "start_agent", "read_agent", "send_agent", "wait_agent", "stop_agent"]

    private static func isTabServer(_ name: String) -> Bool {
        name.range(of: #"^tab$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func hashable(_ value: Any?) -> [String: AnyHashable]? {
        guard let map = value as? [String: Any] else { return nil }
        return map.compactMapValues { $0 as? AnyHashable }
    }

    /// The identity of a `tool_call` or `tool_call_update`, or nil when it isn't an MCP call.
    static func extract(_ update: [String: Any], command: String? = nil) -> AcpMcpToolIdentity? {
        let raw = update["rawInput"] as? [String: Any]
        let meta = update["_meta"] as? [String: Any]
        func text(_ value: Any?) -> String { (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        let server = text(raw?["server"]), tool = text(raw?["tool"])
        // Hermes, Kimi and GLM flag MCP calls and name the server and tool in the input.
        if meta?["is_mcp_tool_call"] as? Bool == true, !server.isEmpty, !tool.isEmpty {
            return AcpMcpToolIdentity(server: server, tool: tool, input: hashable(raw?["arguments"]))
        }
        // Antigravity's call_mcp_tool names the server, tool and arguments.
        let proxiedServer = text(raw?["ServerName"]), proxiedTool = text(raw?["ToolName"])
        if !proxiedServer.isEmpty, !proxiedTool.isEmpty {
            return AcpMcpToolIdentity(server: proxiedServer, tool: proxiedTool, input: hashable(raw?["Arguments"]))
        }
        // Kiro names the server in `_meta.kiro.serverName` and the call `<server>::<tool>`.
        if let kiroServer = (meta?["kiro"] as? [String: Any])?["serverName"] as? String, !kiroServer.isEmpty {
            let toolID = text(raw?["tool_id"])
            if toolID.hasPrefix(kiroServer + "::"), toolID.count > kiroServer.count + 2 {
                return AcpMcpToolIdentity(server: kiroServer, tool: String(toolID.dropFirst(kiroServer.count + 2)), input: hashable(raw?["arguments"]))
            }
        }
        // Goose and OMP name the server in `_meta.serverId` and the tool in `_meta.toolName`.
        let metaServer = text(meta?["serverId"]), metaTool = text(meta?["toolName"])
        let gooseCall = (meta?["goose"] as? [String: Any])?["toolCall"] as? [String: Any]
        let gooseExtension = text(gooseCall?["extensionName"])
        if !metaServer.isEmpty, !metaTool.isEmpty {
            let prefixes = ["mcp__\(metaServer)__", "mcp::\(metaServer)::"]
            let tool = prefixes.first(where: metaTool.hasPrefix).map { String(metaTool.dropFirst($0.count)) } ?? metaTool
            return tool.isEmpty ? nil : AcpMcpToolIdentity(server: metaServer, tool: tool, input: nil)
        }
        if !gooseExtension.isEmpty, let gooseTool = gooseCall?["toolName"] as? String, !isTabServer(gooseExtension) {
            let tool = gooseTool.hasPrefix(gooseExtension + "__") ? String(gooseTool.dropFirst(gooseExtension.count + 2)) : gooseTool
            return AcpMcpToolIdentity(server: gooseExtension, tool: tool, input: nil)
        }
        // OMP mounts MCP tools as xd://mcp__<server>_<tool> devices, called by writing JSON to them.
        let devicePath = text(raw?["path"])
        if devicePath.hasPrefix("xd://mcp__"), let content = raw?["content"] as? String {
            let name = String(devicePath.dropFirst("xd://mcp__".count))
            if let tool = tabTools.first(where: { name == "tab_\($0)" || name == "tab__\($0)" }) {
                return AcpMcpToolIdentity(server: tabServer, tool: tool,
                                          input: hashable((try? JSONSerialization.jsonObject(with: Data(content.utf8)))))
            }
        }
        let claude = meta?["claudeCode"] as? [String: Any]
        let candidates = [meta?["toolName"], claude?["toolName"], gooseCall?["toolName"], update["title"]].compactMap { $0 as? String }
        for candidate in candidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            // Claude ACP and Copilot: mcp__<server>__<tool>. Hermes renames client servers editor_<name>_<8 hex>.
            if let match = trimmed.range(of: #"^mcp__(.+?)__(.+)$"#, options: [.regularExpression, .caseInsensitive]) {
                let body = trimmed[match].dropFirst(5)
                if let separator = body.range(of: "__") {
                    var server = String(body[..<separator.lowerBound])
                    let tool = String(body[separator.upperBound...])
                    if server.range(of: #"^editor_tab_[0-9a-f]{8}$"#, options: .regularExpression) != nil { server = tabServer }
                    return AcpMcpToolIdentity(server: server, tool: tool, input: nil)
                }
            }
            // Antigravity titles calls “Running <tool>” or “Run mcp_<server>_<tool>”.
            var name = trimmed
            if let range = name.range(of: #"^Run(ning)? [^\s?]+\??$"#, options: .regularExpression) {
                name = String(name[range]).replacingOccurrences(of: #"^Run(ning)? "#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "?"))
            }
            // Kiro titles “@tab/<tool>”; Copilot “<tool> (tab MCP Server)”; Kimi and GLM bare names.
            for tool in tabTools {
                let forms = ["@tab/\(tool)", "mcp_tab_\(tool)", "tab_\(tool)", "tab/\(tool)", "tab.\(tool)", "tab:\(tool)",
                             "\(tool) (tab MCP Server)", "\(tool)-tab", "\(tool)_tab"]
                if forms.contains(where: { name == $0 || name.hasPrefix($0 + ":") }) {
                    return AcpMcpToolIdentity(server: tabServer, tool: tool, input: nil)
                }
                if name == tool || name.hasPrefix(tool + ": {") || name.hasPrefix(tool + ":{") {
                    return AcpMcpToolIdentity(server: tabServer, tool: tool, input: nil)
                }
            }
        }
        // pi-acp reports a command line only as the title; a fallback CLI runs `acp-mcp-call <tool> <json>`.
        for line in [command, update["title"] as? String].compactMap({ $0 }) {
            guard let range = line.range(of: #"(?:^|[\s"'=])acp-mcp-call[\s"']+([A-Za-z0-9_.-]+)(?:\s+(.+?))?\s*$"#,
                                         options: .regularExpression) else { continue }
            let tail = String((line[range].components(separatedBy: "acp-mcp-call").last ?? "")
                .drop { $0 == " " || $0 == "\"" || $0 == "'" })
            let parts = tail.split(separator: " ", maxSplits: 1).map(String.init)
            guard let tool = parts.first, !tool.isEmpty else { continue }
            var input: [String: AnyHashable]?
            if parts.count > 1 {
                var json = parts[1].trimmingCharacters(in: .whitespaces)
                if json.hasPrefix("'"), json.hasSuffix("'"), json.count >= 2 { json = String(json.dropFirst().dropLast()) }
                input = hashable(try? JSONSerialization.jsonObject(with: Data(json.utf8)))
            }
            return AcpMcpToolIdentity(server: tabServer, tool: tool, input: input)
        }
        return nil
    }
}
