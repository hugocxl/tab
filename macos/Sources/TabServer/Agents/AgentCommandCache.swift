import Foundation
import TabProtocol

/// The slash commands an ACP agent last reported for a folder, kept across restarts so a new
/// pane offers them before its first turn. ACP agents list their commands only inside a session
/// (`available_commands_update`), so there is nothing to ask before one runs.
final class AgentCommandCache: @unchecked Sendable {
    struct Entry: Codable {
        var provider: AgentChatProvider
        var directory: String
        var commands: [AgentCommandDescriptor]
        var updatedAt: Date
    }
    private struct File: Codable { var entries: [Entry] }

    static let maxEntries = 256
    private let url: URL?
    private let lock = NSLock()
    private var entries: [Entry]
    private let writes = DispatchQueue(label: "tab.agent-command-cache", qos: .utility)

    /// A cache saved in `url`, or kept only in memory when it is nil.
    init(url: URL?) {
        self.url = url
        entries = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(File.self, from: $0).entries } ?? []
    }

    /// Whether `provider` reports its commands only in a session, and alone under its kind,
    /// so the commands of one folder can stand for the next pane there.
    static func caches(_ provider: AgentChatProvider) -> Bool { provider.spec.wire == .acp && provider != .acp }

    /// The commands `provider` last reported in `directory`, or nil when it never has.
    func commands(_ provider: AgentChatProvider, directory: String) -> [AgentCommandDescriptor]? {
        let directory = Self.normalized(directory)
        return lock.withLock { entries.first { $0.provider == provider && $0.directory == directory }?.commands }
    }

    /// Remembers what `provider` reported in `directory` and saves it.
    func record(_ provider: AgentChatProvider, directory: String, commands: [AgentCommandDescriptor]) {
        guard Self.caches(provider) else { return }
        let directory = Self.normalized(directory)
        let commands = Array(commands.filter(\.isValid).prefix(256))
        let snapshot: File? = lock.withLock {
            if let index = entries.firstIndex(where: { $0.provider == provider && $0.directory == directory }) {
                guard entries[index].commands != commands else { return nil }
                entries.remove(at: index)
            }
            entries.insert(Entry(provider: provider, directory: directory, commands: commands, updatedAt: Date()), at: 0)
            if entries.count > Self.maxEntries { entries.removeLast(entries.count - Self.maxEntries) }
            return File(entries: entries)
        }
        guard let snapshot, let url else { return }
        writes.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Waits for saves already started, for tests.
    func flush() { writes.sync {} }

    private static func normalized(_ directory: String) -> String {
        URL(fileURLWithPath: directory).standardizedFileURL.resolvingSymlinksInPath().path
    }
}
