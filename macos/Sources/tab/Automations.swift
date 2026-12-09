import Foundation
import TabClient
import TabCore
import TabProtocol

/// `automation`: prompts the server sends to a new agent on a schedule.
enum Automations {
    static func run(_ command: CLIAutomation, client: ServerClient, target: Target, json: Bool) async throws {
        guard client.supports(.automations) else { throw CLIError("this server can't run automations; update Tab on it") }
        switch command {
        case .list:
            try await list(try await client.automation(.list), client: client, json: json)
        case .add(let name, let prompt, let schedule, let repository, let provider, let enabled):
            let descriptor = if let repository {
                try await Repositories.resolve(repository, client: client, target: target)
            } else {
                try await Sessions.ownRepository(client: client)
            }
            let automation = AgentAutomation(id: identifier(name), name: name, repository: descriptor.id, prompt: prompt,
                                             provider: provider, schedule: schedule, enabled: enabled)
            guard case .automations(let all) = try await client.automation(.add(automation)) else { return }
            try await list(all.filter { $0.id == automation.id }, client: client, json: json)
        case .remove(let id):
            _ = try await client.automation(.remove(id: id))
            Output.ok(json: json)
        case .setEnabled(let id, let enabled):
            _ = try await client.automation(.setEnabled(id: id, enabled: enabled))
            Output.ok(json: json)
        case .run(let id):
            guard case .started(let session) = try await client.automation(.run(id: id)) else { return }
            if json {
                Output.json(.object(["id": .string(session.description), "name": .string(SessionName.of(session))]))
            } else {
                print(session.description)
            }
        }
    }

    /// A short, readable ID from the name, such as `weekday-triage`.
    static func identifier(_ name: String) -> String {
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }.prefix(6)
        let slug = words.joined(separator: "-")
        return String((slug.isEmpty ? "automation" : slug).prefix(48))
    }

    private static func list(_ reply: AgentAutomationReply, client: ServerClient, json: Bool) async throws {
        guard case .automations(let all) = reply else { return }
        try await list(all, client: client, json: json)
    }

    private static func list(_ automations: [AgentAutomation], client: ServerClient, json: Bool) async throws {
        let repositories = try await client.catalog().repositories
        let formatter = ISO8601DateFormatter()
        let rows: [JSONValue] = automations.map { automation in
            .object([
                "id": .string(automation.id),
                "name": .string(automation.name),
                "schedule": .string(automation.schedule.summary),
                "enabled": .bool(automation.enabled),
                "next": automation.nextRun.map { .string(formatter.string(from: $0)) } ?? .null,
                "repository": .string(repositories.first { $0.id == automation.repository }?.name ?? automation.repository.description),
                "provider": .string(automation.provider.rawValue),
                "lastRun": automation.lastRun.map { .string(formatter.string(from: $0)) } ?? .null,
                "lastAgent": automation.lastSession.map { .string($0.description) } ?? .null,
                "prompt": .string(automation.prompt),
            ])
        }
        Output.list(rows, columns: ["id", "schedule", "enabled", "next", "repository", "provider", "name"], json: json)
    }
}
