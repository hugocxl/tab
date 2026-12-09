import Foundation
import TabClient
import TabCore
import TabProtocol

/// The commands that use a server: `session`, `repository`, `worktree`, `exec`,
/// `agent`, `git`, `files`, `activity`, `settings`, `mobile`, `server`, `device` and `forward`.
enum Manage {
    static func run(_ invocation: ManageInvocation, host: SSHTarget?) async throws {
        let target = Target(host: host)
        let json = invocation.json
        if case .server(let command) = invocation.action, host == nil {
            return try await localServer(command, json: json)
        }
        var start = true
        if case .server(let command) = invocation.action, command != .start { start = false }
        let client = try await target.connect(start: start)
        defer { client.close() }
        try await target.explaining {
            _ = try await client.identify(.cli)
            try await execute(invocation.action, client: client, target: target, json: json)
        }
    }

    /// This computer's server: `status` and `stop` never start it.
    static func localServer(_ command: CLIServer, json: Bool) async throws {
        let server = try LocalServer.profile()
        switch command {
        case .start:
            let client = try await server.connect(kind: .cli)
            defer { client.close() }
            Output.json(serverRecord(client.hello))
        case .status:
            switch await server.status() {
            case .running(let hello): Output.json(serverRecord(hello))
            case .notRunning: throw CLIError("the server isn't running")
            case .incompatible(let versions):
                throw CLIError("the running server speaks protocol \(versions.map(\.description).joined(separator: ", ")), "
                    + "this tab speaks \(ProtocolVersion.supported.map(\.description).joined(separator: ", "))")
            }
        case .stop(let force):
            let client: ServerClient
            do {
                client = try await server.connect(kind: .cli, start: false)
            } catch LocalServerError.notRunning {
                throw CLIError("the server isn't running")
            }
            defer { client.close() }
            try await stop(client, force: force, json: json)
        case .restart(let force):
            let client: ServerClient
            do {
                client = try await server.connect(kind: .cli, start: false)
            } catch LocalServerError.notRunning {
                throw CLIError("the server isn't running")
            }
            defer { client.close() }
            try await restart(client, force: force)
            let next = try await server.connect(kind: .cli)
            defer { next.close() }
            Output.json(serverRecord(next.hello))
        }
    }

    /// Asks `client`'s server to restart keeping its terminals, and waits for it to go.
    static func restart(_ client: ServerClient, force: Bool) async throws {
        guard client.supports(.restartKeepingTerminals) else {
            throw CLIError("this server can't keep its terminals through a restart; update Tab on it, or use tab server stop")
        }
        if let work = try await client.restartServerKeepingTerminals(onlyWhenIdle: !force) {
            throw CLIError("the server is working (\(describe(work))); use --force to stop it")
        }
        guard await client.waitUntilClosed(timeout: 20) else {
            throw CLIError("the server is still stopping; try again in a moment")
        }
    }

    static func describe(_ work: ServerWork) -> String {
        var parts = work.programs.map(\.name)
        if !work.agents.isEmpty { parts.append(work.agents.count == 1 ? "1 agent" : "\(work.agents.count) agents") }
        if work.jobs > 0 { parts.append(work.jobs == 1 ? "1 command" : "\(work.jobs) commands") }
        return parts.joined(separator: ", ")
    }

    static func stop(_ client: ServerClient, force: Bool, json: Bool) async throws {
        let stopped = force ? try await client.stopServer(force: true) : try await client.stopServerIfIdle()
        guard stopped else { throw CLIError("server has running terminals; use --force to end them") }
        guard await client.waitUntilClosed(timeout: 20) else {
            throw CLIError("the server is still stopping; its terminals haven't ended yet")
        }
        Output.ok(json: json)
    }

    static func serverRecord(_ hello: HelloReply) -> JSONValue {
        .object([
            "version": .string(hello.server.build.version),
            "protocol": .int(Int64(hello.version.rawValue)),
            "server": .string(hello.server.server.description),
            "instance": .string(String(hello.server.instance)),
            "features": .array(hello.features.map { .string($0.rawValue) }),
        ])
    }

    static func execute(_ action: ManageAction, client: ServerClient, target: Target, json: Bool) async throws {
        switch action {
        case .server(let command):
            switch command {
            case .start, .status: Output.json(serverRecord(client.hello))
            case .stop(let force): try await stop(client, force: force, json: json)
            case .restart(let force):
                try await restart(client, force: force)
                let next = try await target.connect(start: true)
                defer { next.close() }
                Output.json(serverRecord(next.hello))
            }
        case .repository(let command):
            try await Repositories.run(command, client: client, target: target, json: json)
        case .worktree(let command):
            try await Repositories.worktree(command, client: client, target: target, json: json)
        case .session(let command):
            try await Sessions.run(command, client: client, target: target, json: json)
        case .mobile(let command):
            try await Mobile.run(command, client: client)
        case .settingsGet:
            let settings = try await client.serverSettings()
            Output.json(.object([
                "startupCommand": .array(settings.startupCommand.map { .string($0) }),
                "historyBudgetBytes": .int(Int64(clamping: settings.historyBudgetBytes)),
                "shellIntegration": .bool(settings.shellIntegration),
            ]))
        case .settingsSet(let key, let value):
            var settings = try await client.serverSettings()
            switch key {
            case "startup-command":
                if value == "default" || value.isEmpty {
                    settings.startupCommand = []
                } else {
                    do {
                        settings.startupCommand = try Executable.commandArguments(value)
                    } catch {
                        throw CLIError("startup-command: \(error)")
                    }
                }
            case "history-budget-bytes":
                guard let bytes = UInt64(value) else { throw CLIError("history-budget-bytes must be an integer") }
                settings.historyBudgetBytes = bytes
            case "shell-integration":
                guard let enabled = Bool(value) else { throw CLIError("shell-integration must be true or false") }
                settings.shellIntegration = enabled
            default:
                throw CLIError("unknown setting \(key); run tab settings --help")
            }
            do {
                try settings.validate()
            } catch {
                throw CLIError("invalid setting: \(error.rawValue)")
            }
            try await client.writeServerSettings(settings)
            Output.ok(json: json)
        case .activityList:
            let snapshot = try await client.activity()
            if json {
                try Output.wire(snapshot)
            } else {
                Output.list(activityRows(snapshot), columns: ["session", "repository", "provider", "state", "event", "kind"],
                            json: false)
            }
        case .activityAck(let events):
            try await client.acknowledgeActivity(events)
            Output.ok(json: json)
        case .git(let repository, let actionJSON):
            let action: GitAction
            do {
                action = try WireJSON.decode(GitAction.self, from: Data(actionJSON.utf8))
            } catch {
                throw CLIError("the action isn't a Git action as JSON; run tab git --help")
            }
            if action == .watch || action == .unwatch { throw CLIError("watching needs a client that stays connected") }
            let id = try await Repositories.resolve(repository, client: client, target: target).id
            try Output.wire(try await client.git(GitRequest(repository: id, action: action)))
        case .files(let repository, let actionJSON):
            let action: FilesAction
            do {
                action = try WireJSON.decode(FilesAction.self, from: Data(actionJSON.utf8))
            } catch {
                throw CLIError("the action isn't a files action as JSON; run tab files --help")
            }
            if action == .watch || action == .unwatch { throw CLIError("watching needs a client that stays connected") }
            let id = try await Repositories.resolve(repository, client: client, target: target).id
            try Output.wire(try await client.files(FilesRequest(repository: id, action: action)))
        case .exec(let repository, let argv, let timeoutMs):
            let id = try await Repositories.resolve(repository, client: client, target: target).id
            let result = try await client.exec(ExecRequest(job: 1, repository: id, argv: argv, timeoutMs: timeoutMs))
            if json {
                try Output.wire(result)
            } else {
                FileHandle.standardOutput.write(Data(result.stdout.utf8))
                FileHandle.standardError.write(Data(result.stderr.utf8))
            }
            if result.exitCode != 0 || result.timedOut || result.cancelled || result.truncated {
                throw CLIError("exec failed: exit=\(result.exitCode), timedOut=\(result.timedOut), "
                    + "cancelled=\(result.cancelled), truncated=\(result.truncated)")
            }
        case .simulator(let command):
            try await Simulators.run(command, client: client, json: json)
        case .agent(let command):
            try await Agents.run(command, client: client, json: json)
        case .automation(let command):
            try await Automations.run(command, client: client, target: target, json: json)
        case .mcp:
            try await MCPServer.serve(client: client, target: target)
        case .forward(let remote, let local):
            try await Simulators.forward(remote: remote, local: local, client: client, target: target)
        }
    }

    /// One row per session with an agent or an unread event: the agent's
    /// state and the session's latest unread event.
    static func activityRows(_ snapshot: ActivitySnapshot) -> [JSONValue] {
        var rows: [[String: JSONValue]] = snapshot.agents.map { agent in
            ["session": .string(agent.session.description), "repository": .string(agent.repository.description),
             "provider": .string(agent.provider.rawValue), "state": .string(agent.state.rawValue)]
        }
        for event in snapshot.events where !event.read {
            let session = JSONValue.string(event.session.description)
            let index = rows.firstIndex { $0["session"] == session } ?? {
                rows.append(["session": session, "repository": .string(event.repository.description),
                             "provider": .string(event.provider.rawValue)])
                return rows.count - 1
            }()
            rows[index]["event"] = .string(String(event.id))
            rows[index]["kind"] = .string(event.kind.rawValue)
        }
        return rows.map(JSONValue.object)
    }
}
