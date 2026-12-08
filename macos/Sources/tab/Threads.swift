import Foundation
import TabClient
import TabCore
import TabProtocol

/// `thread`: the threads of a coordinated project, started and listed on the server
/// this computer's, or the one `--host` names.
enum Threads {
    static func run(_ command: CLIThread, json: Bool, host: SSHTarget?) async throws {
        let target = Target(host: host)
        let client = try await target.connect(start: true)
        defer { client.close() }
        try await target.explaining {
            _ = try await client.identify(.cli)
            try requireSupport(client)
            switch command {
            case .new(let selector, let title, let provider, let model, let effort, let prompt):
                let project = try await coordinatedProject(selector, client: client, target: target)
                let snapshot = try await create(in: project, title: title, prompt: prompt, provider: provider,
                                                model: model, effort: effort, client: client)
                Output.record(Panes.agentRecord(snapshot), columns: ["id"], json: json)
            case .list(let selector):
                let project = try await coordinatedProject(selector, client: client, target: target)
                let reply = try await client.coordinatedProject(.listThreads(project: project.id))
                guard case .threads(let threads) = reply else { throw CLIError("invalid reply from the server") }
                Output.list(threads.map(record), columns: ["id", "name", "status", "provider", "model", "title"], json: json)
            }
        }
    }

    /// Refuses a server that predates coordinated projects.
    static func requireSupport(_ client: ServerClient) throws {
        guard client.supports(.coordinatedProjects) else {
            throw CLIError("this Tab server has no coordinated projects; update Tab")
        }
    }

    /// The project `selector` names, else the one this command runs in, checked to be coordinated.
    static func coordinatedProject(_ selector: String?, client: ServerClient,
                                   target: Target) async throws -> ProjectDescriptor {
        let project = try await Sessions.project(selector, client: client, target: target)
        guard project.isCoordinated else {
            throw CLIError(selector == nil
                ? "this command doesn't run in a coordinated project; give one with --project"
                : "\(project.name) isn't a coordinated project; start an agent there with tab pane new agent")
        }
        return project
    }

    /// Starts a thread in `project` with `prompt` as its task. A named provider is checked to
    /// be able to run it; without one, the server uses the project's thread defaults.
    static func create(in project: ProjectDescriptor, title: String?, prompt: String, provider name: String?,
                       model: String?, effort: AgentReasoningEffort?, client: ServerClient) async throws -> AgentChatSnapshot {
        var provider: AgentChatProvider?
        var providerID: String?
        if let name {
            (provider, providerID) = try await Agents.provider(name, sending: true, model: model, client: client)
        }
        let thread = CoordinatedProjectThreadCreate(project: project.id, title: title, prompt: prompt, provider: provider,
                                                    providerID: providerID, model: model, effort: effort)
        do {
            try thread.validate()
        } catch {
            throw CLIError("the thread's title or task is too long, or holds characters a thread can't take")
        }
        let reply = try await client.coordinatedProject(.createThread(thread))
        guard case .thread(let snapshot) = reply else { throw CLIError("invalid reply from the server") }
        return snapshot
    }

    static func record(_ thread: CoordinatedProjectThread) -> JSONValue {
        .object([
            "id": .string(thread.id.description),
            "name": .string(SessionName.of(thread.id)),
            "status": .string(thread.status.rawValue),
            "provider": .string(thread.providerID ?? thread.provider.rawValue),
            "model": thread.model.map(JSONValue.string) ?? .null,
            "title": .string(thread.title),
            "note": thread.note.map(JSONValue.string) ?? .null,
            "attention": thread.attention.map { .string($0.rawValue) } ?? .null,
            "turns": .int(Int64(thread.turnCount)),
        ])
    }
}
