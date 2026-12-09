import Foundation
import TabClient
import TabCore
import TabProtocol

/// `tab mcp`: Tab's agents as tools of a Model Context Protocol server on stdin and
/// stdout, for assistants outside Tab, such as Claude Desktop or another agent CLI.
/// Messages are JSON-RPC 2.0, one per line. Nothing else may write to stdout.
enum MCPServer {
    static let protocolVersion = "2025-06-18"

    static func serve(client: ServerClient, target: Target) async throws {
        while let line = readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            guard let data = line.data(using: .utf8),
                  let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
                continue
            }
            // Notifications have no id and get no answer.
            guard let id = message["id"] else { continue }
            let method = message["method"] as? String ?? ""
            let params = message["params"] as? [String: Any] ?? [:]
            switch method {
            case "initialize":
                let version = params["protocolVersion"] as? String ?? protocolVersion
                send(["jsonrpc": "2.0", "id": id, "result": [
                    "protocolVersion": version,
                    "capabilities": ["tools": [String: Any]()],
                    "serverInfo": ["name": "tab", "version": Release.version],
                    "instructions": "Start, read, message and stop the agents in Tab's agent panes on this Mac.",
                ] as [String: Any]])
            case "ping":
                send(["jsonrpc": "2.0", "id": id, "result": [String: Any]()])
            case "tools/list":
                send(["jsonrpc": "2.0", "id": id, "result": ["tools": tools]])
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                do {
                    let text = try await call(name, arguments, client: client, target: target)
                    send(["jsonrpc": "2.0", "id": id, "result": ["content": [["type": "text", "text": text]], "isError": false]])
                } catch {
                    send(["jsonrpc": "2.0", "id": id, "result": [
                        "content": [["type": "text", "text": CLI.message(error)]], "isError": true,
                    ] as [String: Any]])
                }
            default:
                send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
            }
        }
    }

    private static func send(_ message: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else { return }
        data.append(0x0A)
        FileHandle.standardOutput.write(data)
    }

    private static func string(_ name: String, _ description: String) -> [String: Any] {
        ["type": "string", "description": description]
    }

    static let tools: [[String: Any]] = [
        ["name": "list_repositories", "description": "The repositories and worktrees Tab works in.",
         "inputSchema": ["type": "object", "properties": [String: Any]()]],
        ["name": "list_agents", "description": "Tab's open agent conversations: id, name, state, repository, title and status.",
         "inputSchema": ["type": "object", "properties": [String: Any]()]],
        ["name": "start_agent",
         "description": "Start a coding agent in a new pane of a Tab repository, send it a message, and return its id. It works on its own; use wait_agent to get its answer.",
         "inputSchema": ["type": "object", "required": ["message"], "properties": [
             "message": string("message", "What the agent should do."),
             "repository": string("repository", "A repository's name, ID or folder; Home when left out."),
             "provider": string("provider", "A provider ID from Tab's Settings › Agents, or claude or codex."),
         ] as [String: Any]] as [String: Any]],
        ["name": "read_agent", "description": "An agent's latest reply, or with all its whole conversation.",
         "inputSchema": ["type": "object", "required": ["agent"], "properties": [
             "agent": string("agent", "The agent's id, a unique start of it, or its name."),
             "all": ["type": "boolean", "description": "The whole conversation instead of the latest reply."],
         ] as [String: Any]] as [String: Any]],
        ["name": "send_agent", "description": "Send an agent a message, as the user would in its pane.",
         "inputSchema": ["type": "object", "required": ["agent", "text"], "properties": [
             "agent": string("agent", "The agent's id, a unique start of it, or its name."),
             "text": string("text", "The message."),
         ] as [String: Any]] as [String: Any]],
        ["name": "wait_agent", "description": "Wait until an agent stops working, then return its latest reply.",
         "inputSchema": ["type": "object", "required": ["agent"], "properties": [
             "agent": string("agent", "The agent's id, a unique start of it, or its name."),
             "timeout": ["type": "number", "description": "Seconds to wait, at most 3600; 600 when left out."],
         ] as [String: Any]] as [String: Any]],
        ["name": "stop_agent", "description": "Stop an agent's work, and that of the agents it started.",
         "inputSchema": ["type": "object", "required": ["agent"], "properties": [
             "agent": string("agent", "The agent's id, a unique start of it, or its name."),
         ] as [String: Any]] as [String: Any]],
    ]

    static func call(_ name: String, _ arguments: [String: Any], client: ServerClient, target: Target) async throws -> String {
        func text(_ key: String) throws -> String {
            guard let value = arguments[key] as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CLIError("\(key) is required")
            }
            return value
        }
        switch name {
        case "list_repositories":
            let repositories = try await client.catalog().repositories
            return Repositories.ordered(repositories).map { repository in
                "\(repository.name)\t\(repository.id)\t\(repository.directory.rawValue)\(repository.parentId == nil ? "" : "\tworktree")"
            }.joined(separator: "\n")
        case "list_agents":
            let repositories = try await client.catalog().repositories
            let agents = try await Agents.conversations(client: client)
            guard !agents.isEmpty else { return "No agents are open." }
            return agents.map { agent in
                let repository = repositories.first { $0.id == agent.repository }?.name ?? agent.repository.description
                return [agent.session.description, SessionName.of(agent.session), agent.state.rawValue, repository,
                        agent.title ?? "", agent.note.map { "status: \($0)" } ?? ""].filter { !$0.isEmpty }.joined(separator: "\t")
            }.joined(separator: "\n")
        case "start_agent":
            let message = try text("message")
            let (provider, providerID) = try await Agents.provider(arguments["provider"] as? String, sending: true, client: client)
            let repository: RepositoryDescriptor = if let selector = arguments["repository"] as? String, !selector.isEmpty {
                try await Repositories.resolve(selector, client: client, target: target)
            } else {
                try await client.catalog().repositories.first { $0.home }
                    ?? { throw CLIError("the server has no Home repository") }()
            }
            let snapshot = try await client.agentChat(.create(session: SessionId(), repository: repository.id, provider: provider))
            if !target.isRemote {
                let shown = AppPane(kind: .agent, session: snapshot.session, repository: snapshot.repository,
                                    provider: snapshot.provider, beside: nil, placement: .pane, edge: nil, anchor: nil)
                _ = try? App.call(.show(shown), timeout: try App.replyTime(), startApp: true)
            }
            _ = try await client.agentChat(.send(session: snapshot.session, text: message, model: snapshot.model,
                                                 reasoningEffort: snapshot.reasoningEffort,
                                                 provider: providerID == nil ? nil : snapshot.provider, providerID: providerID))
            return "Started agent \(snapshot.session) (\(SessionName.of(snapshot.session))) in \(repository.name)."
        case "read_agent":
            let snapshot = try await Agents.read(try await Agents.resolve(try text("agent"), client: client), client: client, collect: true)
            guard arguments["all"] as? Bool == true else { return Agents.reply(snapshot) }
            return snapshot.items.filter { $0.kind == .user || $0.kind == .assistant }
                .map { "\($0.kind.rawValue):\n\($0.text)" }.joined(separator: "\n\n")
        case "send_agent":
            let snapshot = try await Agents.read(try await Agents.resolve(try text("agent"), client: client), client: client)
            _ = try await client.agentChat(.send(session: snapshot.session, text: try text("text"), model: snapshot.model,
                                                 reasoningEffort: snapshot.reasoningEffort))
            return "Sent."
        case "wait_agent":
            let agent = try await Agents.resolve(try text("agent"), client: client)
            let seconds = min(max((arguments["timeout"] as? Double) ?? 600, 1), 3600)
            return Agents.reply(try await Agents.wait(agent, timeout: seconds, client: client))
        case "stop_agent":
            let agent = try await Agents.resolve(try text("agent"), client: client)
            _ = try await client.agentChat(.stop(session: agent, descendants: true))
            return "Stopped."
        default:
            throw CLIError("unknown tool \(name)")
        }
    }
}
