import Foundation
import TabClient
import TabCore
import TabProtocol

/// `project`: a project's settings, memory and files on the server this computer's, or the
/// one `--host` names. Memory goes through the server so threads writing at once don't race.
enum Projects {
    static func run(_ command: CLIProject, json: Bool, host: SSHTarget?) async throws {
        let target = Target(host: host)
        let client = try await target.connect(start: true)
        defer { client.close() }
        try await target.explaining {
            _ = try await client.identify(.cli)
            switch command {
            case .list:
                guard case .list(let snapshots) = try await client.project(.list)
                else { throw CLIError("invalid reply from the server") }
                let repositories = try await client.catalog().repositories
                Output.list(snapshots.map { record($0, repositories: repositories) },
                            columns: ["id", "name", "mode", "repositories", "goal"], json: json)
            case .info(let selector):
                let project = try await Threads.project(selector, client: client, target: target)
                let snapshot = try await snapshot(project.id, client: client)
                let repositories = try await client.catalog().repositories
                guard case .object(var fields) = record(snapshot, repositories: repositories) else { return }
                fields["directory"] = .string(project.directory.rawValue)
                if json { return Output.json(.object(fields)) }
                printInfo(snapshot, directory: project.directory.rawValue, repositories: repositories)
            case let .memoryRead(selector, file):
                let project = try await Threads.project(selector, client: client, target: target)
                guard case .fileContent(let name, let data) = try await client.project(
                    .readFile(project: project.id, kind: .memory, name: file))
                else { throw CLIError("invalid reply from the server") }
                let text = String(decoding: data, as: UTF8.self)
                if json {
                    Output.json(.object(["name": .string(name), "content": .string(text)]))
                } else if !text.isEmpty {
                    Output.line(text.hasSuffix("\n") ? String(text.dropLast()) : text)
                }
            case let .memoryWrite(selector, file, text):
                let project = try await Threads.project(selector, client: client, target: target)
                try await change(.writeMemory(project: project.id, name: file, content: text), client: client)
                Output.ok(json: json)
            case let .memoryAppend(selector, file, text):
                let project = try await Threads.project(selector, client: client, target: target)
                try await change(.appendMemory(project: project.id, name: file, content: text), client: client)
                Output.ok(json: json)
            case .files(let selector):
                let project = try await Threads.project(selector, client: client, target: target)
                let snapshot = try await snapshot(project.id, client: client)
                Output.list((snapshot.memoryFiles + snapshot.contextFiles).map(record),
                            columns: ["kind", "name", "size"], json: json)
            }
        }
    }

    private static func snapshot(_ project: ProjectId, client: ServerClient) async throws -> ProjectSnapshot {
        guard case .snapshot(let snapshot) = try await client.project(.read(project: project))
        else { throw CLIError("invalid reply from the server") }
        return snapshot
    }

    private static func change(_ request: ProjectRequest, client: ServerClient) async throws {
        do { try request.validate() } catch {
            throw CLIError("the memory is too long, or its file name isn't a plain name such as decisions.md")
        }
        guard case .snapshot = try await client.project(request) else { throw CLIError("invalid reply from the server") }
    }

    static func record(_ snapshot: ProjectSnapshot, repositories: [RepositoryDescriptor]) -> JSONValue {
        let config = snapshot.config
        let linked = config.repositories.map { link in
            repositories.first { $0.id == link.repository }?.name ?? link.repository.description
        }
        return .object([
            "id": .string(config.project.description),
            "name": .string(config.name),
            "goal": .string(config.description),
            "instructions": .string(config.instructions),
            "mode": .string(config.routing.mode.rawValue),
            "defaultProfile": .string(config.routing.defaultProfile.rawValue),
            "coordinator": config.coordinatorSession.map { .string($0.description) } ?? .null,
            "repositories": .string(linked.joined(separator: ",")),
            "onlyLinkedRepositories": .bool(config.onlyLinkedRepositories),
            "memoryFiles": .array(snapshot.memoryFiles.map { .string($0.name) }),
            "contextFiles": .array(snapshot.contextFiles.map { .string($0.name) }),
            "memoryBytes": .int(Int64(snapshot.memory.utf8.count)),
            "archived": .bool(config.archived),
        ])
    }

    static func record(_ file: ProjectFile) -> JSONValue {
        .object([
            "kind": .string(file.kind == .memory ? "memory" : "file"),
            "name": .string(file.name),
            "size": .int(Int64(file.size)),
            "modifiedAt": file.modifiedAt.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null,
        ])
    }

    private static func printInfo(_ snapshot: ProjectSnapshot, directory: String, repositories: [RepositoryDescriptor]) {
        let config = snapshot.config
        var lines = ["\(config.name) (\(config.project))", "directory: \(directory)"]
        let goal = config.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !goal.isEmpty { lines.append("goal: \(goal)") }
        lines.append("routing: \(config.routing.mode.rawValue)"
            + (config.threadAuto ? ", \(config.routing.defaultProfile.rawValue) by default" : ""))
        for link in config.repositories {
            let name = repositories.first { $0.id == link.repository }?.name ?? link.repository.description
            lines.append("repository: \(name)" + (link.baseBranch.map { " (base \($0))" } ?? "")
                + (link.note.map { ": \($0)" } ?? ""))
        }
        lines.append("memory: MEMORY.md \(snapshot.memory.utf8.count) bytes, \(snapshot.memoryFiles.count) notes in memory/")
        lines.append("files: \(snapshot.contextFiles.count) in files/")
        lines.forEach(Output.line)
    }
}
