import Darwin
import Foundation

/// The files an ACP agent reads and writes through Tab, `fs/read_text_file` and
/// `fs/write_text_file`, kept to the conversation's folder and its attachments. Every path is
/// resolved through its links before it is checked, including a missing file's nearest
/// existing folder, so a link can't lead outside. From the provider source's
/// AntigravityClientFiles.ts and clientPolicy.ts.
enum AcpClientFiles {
    /// The largest file read or written.
    static let maxBytes = 8 * 1024 * 1024

    /// A request Tab refuses, with the JSON-RPC error code it answers.
    struct Failure: Error, Equatable {
        var code: Int
        var message: String
        static func invalid(_ message: String) -> Failure { Failure(code: -32602, message: message) }
        static func notFound(_ message: String) -> Failure { Failure(code: -32002, message: message) }
        static func internalError(_ message: String) -> Failure { Failure(code: -32603, message: message) }
        var rpc: [String: Any] { ["code": code, "message": message] }
    }

    /// `path` as the file it names once every link is followed, when it lies in one of `roots`.
    /// A relative path is taken from `cwd`. A missing file is placed by its nearest existing
    /// folder; a dangling or unreadable link on the way refuses it.
    static func resolve(_ path: String, cwd: String, roots: [String]) throws -> String {
        let outside = Failure.invalid("Path '\(path)' is outside the conversation's folder.")
        guard !path.isEmpty, !path.contains("\0") else { throw outside }
        let absolute = path.hasPrefix("/") ? path : (cwd as NSString).appendingPathComponent(path)
        var candidate = (absolute as NSString).standardizingPath
        var missing: [String] = []
        var real: String?
        while real == nil {
            if let resolved = realPath(candidate) {
                real = missing.isEmpty ? resolved : (resolved as NSString).appendingPathComponent(missing.joined(separator: "/"))
                break
            }
            // Only a missing entry is walked past, never a link that leads nowhere.
            var info = stat()
            if lstat(candidate, &info) == 0 || errno != ENOENT { throw outside }
            let parent = (candidate as NSString).deletingLastPathComponent
            guard parent != candidate, !parent.isEmpty else { throw outside }
            missing.insert((candidate as NSString).lastPathComponent, at: 0)
            candidate = parent
        }
        guard let real, !missing.contains(".."), !missing.contains(".") else { throw outside }
        let canonicalRoots = roots.compactMap { root -> String? in
            guard !root.isEmpty else { return nil }
            return realPath(root) ?? (root as NSString).standardizingPath
        }
        guard canonicalRoots.contains(where: { contains(root: $0, real) }) else { throw outside }
        return real
    }

    static func contains(root: String, _ path: String) -> Bool {
        let root = root.hasSuffix("/") && root.count > 1 ? String(root.dropLast()) : root
        return path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// `fs/read_text_file`: the file's text, or `limit` lines of it from the 1-indexed `line`.
    static func read(path: String, line: Int?, limit: Int?, cwd: String, roots: [String]) throws -> String {
        let real = try resolve(path, cwd: cwd, roots: roots)
        var info = stat()
        guard stat(real, &info) == 0 else { throw Failure.notFound("File '\(path)' not found.") }
        guard info.st_mode & S_IFMT == S_IFREG, Int(info.st_size) <= maxBytes else {
            throw Failure.invalid("File '\(path)' is not a readable text file under \(maxBytes) bytes.")
        }
        guard let handle = FileHandle(forReadingAtPath: real),
              let data = try? handle.read(upToCount: maxBytes + 1) else {
            throw Failure.internalError("Couldn't read '\(path)'.")
        }
        try? handle.close()
        guard data.count <= maxBytes else {
            throw Failure.invalid("File '\(path)' is not a readable text file under \(maxBytes) bytes.")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw Failure.invalid("File '\(path)' is not a UTF-8 text file.")
        }
        guard !data.contains(0) else { throw Failure.invalid("File '\(path)' contains binary data.") }
        if let line, line < 1 { throw Failure.invalid("Line numbers start at 1.") }
        if let limit, limit < 0 { throw Failure.invalid("A line limit can't be negative.") }
        guard line != nil || limit != nil else { return text }
        let lines = text.components(separatedBy: "\n")
        let start = min(lines.count, max(0, (line ?? 1) - 1))
        let end = limit.map { min(lines.count, start + $0) } ?? lines.count
        return lines[start..<end].joined(separator: "\n")
    }

    /// `fs/write_text_file`: writes `content` whole, creating the file and its missing folders.
    static func write(path: String, content: String, cwd: String, roots: [String]) throws {
        let real = try resolve(path, cwd: cwd, roots: roots)
        let data = Data(content.utf8)
        guard data.count <= maxBytes else { throw Failure.invalid("Content for '\(path)' is larger than \(maxBytes) bytes.") }
        var info = stat()
        if stat(real, &info) == 0, info.st_mode & S_IFMT != S_IFREG {
            throw Failure.invalid("'\(path)' is not a regular file.")
        }
        do {
            try FileManager.default.createDirectory(atPath: (real as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: real), options: .atomic)
        } catch {
            throw Failure.internalError("Couldn't write '\(path)'.")
        }
    }
}
