import Foundation

// The two generations of the Agent Client Protocol on the wire, and how Tab speaks both from
// one handshake. Behavioral reference: the provider source's packages/effect-acp compat.ts,
// client.ts and rpc.ts. `initialize` carries both generations' fields; the answer's shape, not
// its `protocolVersion`, says which one the agent speaks: Antigravity reports version 2 with
// the v1 shape. Everything past the handshake is read and written in the v1 shape here, and
// translated at the edge for a v2 agent.
enum AcpWire {
    enum Generation: Int, Sendable {
        case v1 = 1
        case v2 = 2
    }

    /// The protocol version Tab offers; an agent answers with the one it speaks.
    static let offeredVersion = 2

    /// Which generation an `initialize` answer is: v2 answers name the agent as `info`.
    static func generation(_ response: [String: Any]) -> Generation {
        response["info"] != nil ? .v2 : .v1
    }

    /// The v1 `initialize` answer a v2 one means, so the rest of the runtime reads one shape:
    /// `info` as `agentInfo`, `capabilities.session` as `loadSession` and the session
    /// capabilities, and auth methods by `id`.
    static func normalizeInitialize(_ response: [String: Any]) -> [String: Any] {
        guard generation(response) == .v2 else { return response }
        let capabilities = response["capabilities"] as? [String: Any] ?? [:]
        let session = capabilities["session"] as? [String: Any]
        let prompt = session?["prompt"] as? [String: Any]
        let mcp = session?["mcp"] as? [String: Any]
        func has(_ value: Any?) -> Bool { value != nil && !(value is NSNull) }
        var agent: [String: Any] = [
            "loadSession": session != nil,
            "promptCapabilities": ["image": has(prompt?["image"]), "audio": has(prompt?["audio"]),
                                   "embeddedContext": has(prompt?["embeddedContext"])],
            "mcpCapabilities": ["stdio": has(mcp?["stdio"]), "http": has(mcp?["http"]), "acp": has(mcp?["acp"])],
        ]
        if let session {
            var sessions: [String: Any] = ["list": [String: Any](), "resume": [String: Any](), "close": [String: Any]()]
            for key in ["delete", "fork", "additionalDirectories", "systemPrompt"] where has(session[key]) {
                sessions[key] = [String: Any]()
            }
            agent["sessionCapabilities"] = sessions
        }
        if let meta = capabilities["_meta"] as? [String: Any] { agent["_meta"] = meta }
        var normalized: [String: Any] = ["protocolVersion": response["protocolVersion"] ?? offeredVersion, "agentCapabilities": agent]
        if let info = response["info"] as? [String: Any] { normalized["agentInfo"] = info }
        if let methods = response["authMethods"] as? [[String: Any]] {
            normalized["authMethods"] = methods.compactMap { method -> [String: Any]? in
                guard let id = (method["methodId"] ?? method["id"]) as? String else { return nil }
                var copy = method
                copy["id"] = id
                return copy
            }
            if !methods.isEmpty { agent["auth"] = ["logout": [String: Any]()] }
        }
        if let meta = response["_meta"] { normalized["_meta"] = meta }
        return normalized
    }

    /// A request Tab would send a v1 agent, as `generation` takes it: v2 signs in with
    /// `auth/login`, loads a session by resuming it from the start, and names each config
    /// option's value type. Both take a boolean option with its type.
    static func request(_ method: String, params: [String: Any], generation: Generation) -> (method: String, params: [String: Any]) {
        var params = params
        if method == "session/set_config_option" {
            if params["value"] is Bool {
                params["type"] = "boolean"
            } else if generation == .v2 {
                params["type"] = "id"
            }
        }
        guard generation == .v2 else { return (method, params) }
        switch method {
        case "authenticate": return ("auth/login", params)
        case "logout": return ("auth/logout", params)
        case "session/load":
            params["replayFrom"] = ["type": "start"]
            return ("session/resume", params)
        default: return (method, params)
        }
    }

    /// Whether a v2 agent's session can be deleted: only when it advertises it.
    static func deletes(_ initialized: [String: Any]?) -> Bool {
        let sessions = (initialized?["agentCapabilities"] as? [String: Any])?["sessionCapabilities"] as? [String: Any]
        return sessions?["delete"] is [String: Any] || sessions?["delete"] as? Bool == true
    }

    /// A session's setup or option answer with v2's `configId` read as `id`.
    static func normalizeSessionSetup(_ response: [String: Any]) -> [String: Any] {
        guard let options = response["configOptions"] as? [[String: Any]] else { return response }
        var copy = response
        copy["configOptions"] = normalizeConfigOptions(options)
        return copy
    }

    static func normalizeConfigOptions(_ options: [[String: Any]]) -> [[String: Any]] {
        options.map { option in
            guard option["id"] == nil, let id = option["configId"] as? String else { return option }
            var copy = option
            copy["id"] = id
            return copy
        }
    }

    /// A `session/update`'s `update` in the shape the runtime reads: v2 config options by
    /// `id`. v1's `null` tool name means unchanged, so it is dropped; v2's clears it.
    static func normalizeUpdate(_ update: [String: Any], generation: Generation) -> [String: Any] {
        var update = update
        let kind = update["sessionUpdate"] as? String
        if kind == "config_option_update", let options = update["configOptions"] as? [[String: Any]] {
            update["configOptions"] = normalizeConfigOptions(options)
        }
        if generation == .v1, kind == "tool_call" || kind == "tool_call_update" {
            for key in ["name", "title", "kind", "status", "content", "locations", "rawInput", "rawOutput"] where update[key] is NSNull {
                update.removeValue(forKey: key)
            }
        }
        return update
    }

    /// A `session/request_permission` in the v1 shape: a v2 request names what it asks about
    /// as its `subject`, a tool call or a command, rather than a `toolCall`.
    static func normalizePermission(_ params: [String: Any], requestID: String) -> [String: Any] {
        guard params["toolCall"] == nil, let subject = params["subject"] as? [String: Any] else { return params }
        var copy = params
        if subject["type"] as? String == "tool_call", let tool = subject["toolCall"] as? [String: Any] {
            copy["toolCall"] = tool
        } else {
            var tool: [String: Any] = [
                "toolCallId": (subject["type"] as? String == "command" ? subject["toolCallId"] as? String : nil) ?? requestID,
                "kind": subject["type"] as? String == "command" ? "execute" : "other",
            ]
            if let title = params["title"] as? String { tool["title"] = title }
            if let command = subject["command"] as? String {
                var raw: [String: Any] = ["command": command]
                if let cwd = subject["cwd"] as? String { raw["cwd"] = cwd }
                tool["rawInput"] = raw
                if tool["title"] == nil { tool["title"] = command }
            }
            copy["toolCall"] = tool
        }
        return copy
    }

    /// The methods that ask the person something with a form or a link.
    static let elicitationMethods: Set<String> = ["elicitation/create", "session/elicitation", "_session/elicitation"]

    /// An elicitation's answer as the method expects it: `session/elicitation` and its older
    /// `_session/elicitation` take the answer nested under `action`, `{action: {action, content}}`.
    static func elicitationResult(method: String, _ result: [String: Any]) -> [String: Any] {
        guard method == "session/elicitation" || method == "_session/elicitation" else { return result }
        var action = result
        let meta = action.removeValue(forKey: "_meta")
        var nested: [String: Any] = ["action": action]
        if let meta { nested["_meta"] = meta }
        return nested
    }

    // MARK: Agent-owned terminals

    /// Bytes of base64 terminal output decoded as UTF-8, with a character split between chunks
    /// held over in `carry` for the next one rather than decoded as a replacement character.
    static func decodeTerminalChunk(_ base64: String, carry: inout Data) -> String {
        guard let bytes = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else { return "" }
        var data = carry + bytes
        carry = Data()
        let tail = incompleteUTF8Suffix(data)
        if tail > 0 {
            carry = data.suffix(tail)
            data.removeLast(tail)
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// How many bytes at the end of `data` begin a UTF-8 character that isn't finished.
    static func incompleteUTF8Suffix(_ data: Data) -> Int {
        let bytes = [UInt8](data.suffix(4))
        for back in 1...max(1, bytes.count) where back <= bytes.count {
            let byte = bytes[bytes.count - back]
            if byte & 0b1100_0000 == 0b1000_0000 { continue }
            let length = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
            return length > back ? back : 0
        }
        return 0
    }
}
