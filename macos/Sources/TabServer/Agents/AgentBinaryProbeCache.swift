import Darwin
import Foundation
import TabCore

/// What `<cli> --version` printed, kept on disk by the file it ran, so a restarted server
/// doesn't start every provider's CLI again to learn what it already knew.
///
/// An entry is keyed by the executable's real path, size, modification time and inode, so
/// an update or reinstall is a miss. Launchers whose target can change without them
/// changing (Volta's and mise's shims, and scripts starting with `#!`) are never cached.
final class AgentBinaryProbeCache: @unchecked Sendable {
    struct Entry: Codable, Equatable {
        var stdout: String
        var stderr: String
        var status: Int32
    }

    /// Entries kept at most, the least recently written dropped first.
    static let maxEntries = 64

    let url: URL
    private let lock = NSLock()
    private var entries: [String: Entry]
    private var order: [String]

    init(url: URL) {
        self.url = url
        let saved = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        entries = saved?.entries ?? [:]
        order = saved?.order.filter { saved?.entries[$0] != nil } ?? []
    }

    private struct Saved: Codable {
        var entries: [String: Entry]
        var order: [String]
    }

    /// The identity of the file `executable` runs, or nil for a launcher that mustn't be cached.
    static func fingerprint(_ executable: URL) -> String? {
        let real = executable.resolvingSymlinksInPath().path
        let name = (real as NSString).lastPathComponent
        if ["volta-shim", "mise"].contains(name) || executable.path.contains("/mise/shims/") || real.contains("/mise/shims/") {
            return nil
        }
        var info = stat()
        guard stat(real, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        // A script runs whatever its interpreter finds, which may change under it.
        if let handle = FileHandle(forReadingAtPath: real) {
            defer { try? handle.close() }
            if handle.readData(ofLength: 2) == Data("#!".utf8) { return nil }
        }
        let modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        return "\(real)|\(info.st_size)|\(modified)|\(info.st_ino)"
    }

    /// The cached output of `executable`'s probe, or what `probe` gives when there is none,
    /// kept when it succeeded.
    func output(_ executable: URL, probe: () -> ProcessOutput?) -> ProcessOutput? {
        guard let key = Self.fingerprint(executable) else { return probe() }
        if let entry = lock.withLock({ entries[key] }) {
            return ProcessOutput(stdout: Data(entry.stdout.utf8), stderr: Data(entry.stderr.utf8), status: entry.status, truncated: false)
        }
        guard let output = probe() else { return nil }
        guard output.succeeded else { return output }
        store(key, Entry(stdout: String(output.stdoutText.prefix(4096)), stderr: String(output.stderrText.prefix(4096)),
                         status: output.status))
        return output
    }

    /// Whether `executable` has an entry.
    func contains(_ executable: URL) -> Bool {
        guard let key = Self.fingerprint(executable) else { return false }
        return lock.withLock { entries[key] != nil }
    }

    private func store(_ key: String, _ entry: Entry) {
        let data: Data? = lock.withLock {
            entries[key] = entry
            order.removeAll { $0 == key }
            order.append(key)
            while order.count > Self.maxEntries { entries[order.removeFirst()] = nil }
            return try? JSONEncoder().encode(Saved(entries: entries, order: order))
        }
        guard let data else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
