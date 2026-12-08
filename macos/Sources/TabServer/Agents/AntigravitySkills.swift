import Darwin
import Foundation

/// The skills `agy` itself loads for a folder, found by its own rules rather than Tab's general
/// skill walk: symlinks are followed, each root is a skill or a folder of skills one level deep,
/// project skills come from the folder only (never its parents), and `skills.json` files and
/// plugins add more. The first skill of a name wins, in agy's root order.
enum AntigravitySkills {
    struct Skill: Equatable {
        /// What the composer shows and the person types: agy's name, `<plugin>:<name>` for a plugin's.
        var name: String
        var description: String
        var path: String
        /// The file's text, or nil when it is larger than `byteLimit` (agy still loads it).
        var text: String?
    }

    struct Result: Equatable {
        var skills: [Skill] = []
        /// The scan stopped at its entry limit or a file was too large to include.
        var truncated = false
    }

    static let maxEntries = 10_000
    static let maxInheritDepth = 10
    /// The most bytes of skill files one scan reads, all files together.
    static let maxScanBytes = 8_000_000

    /// The skills agy loads in `cwd`, with `home` the user's home folder (agy reads `~/.gemini`).
    static func discover(cwd: URL, home: URL, byteLimit: Int) -> Result {
        var scan = Scan(byteLimit: byteLimit)
        let gemini = home.appendingPathComponent(".gemini").path
        let cwd = cwd.standardizedFileURL.path
        let roots: [(String, Scan.Mode)] = [
            ((gemini as NSString).appendingPathComponent("config/skills"), .directory),
            ((cwd as NSString).appendingPathComponent(".gemini/skills"), .directory),
            ((gemini as NSString).appendingPathComponent("antigravity-cli/skills"), .directory),
            // agy treats these two as collections: a SKILL.md at their top is ignored.
            ((cwd as NSString).appendingPathComponent(".agents/skills"), .agentRoot),
            ((cwd as NSString).appendingPathComponent(".agent/skills"), .agentRoot),
        ]
        for (root, mode) in roots { scan.directory(root, mode: mode) }
        let config = (gemini as NSString).appendingPathComponent("config")
        for (file, base) in [((cwd as NSString).appendingPathComponent(".agents/skills.json"), cwd),
                             ((cwd as NSString).appendingPathComponent(".agent/skills.json"), cwd),
                             ((config as NSString).appendingPathComponent("skills.json"), config)] {
            scan.config(file, base: base, filter: .init(), visited: [], depth: 0)
        }
        scan.plugins(in: (config as NSString).appendingPathComponent("plugins"),
                     preferences: (config as NSString).appendingPathComponent("config.json"))
        var result = Result(skills: scan.found, truncated: scan.truncated)
        result.skills.sort { $0.name.lowercased() < $1.name.lowercased() }
        return result
    }

    /// `skills.json`: the folders and skill files to load, and the files whose entries it takes on.
    struct Config: Decodable {
        struct Entry: Decodable {
            var path: String
            var include_only: [String]?
            var exclude: [String]?
        }
        var inherits: [Entry]?
        var entries: [Entry]?
    }

    /// Names a skills.json entry admits: every include list (literal names) and no exclude.
    struct Filter {
        var includeGroups: [[String]] = []
        var excluded: [String] = []
        func admits(_ name: String) -> Bool { includeGroups.allSatisfy { $0.contains(name) } && !excluded.contains(name) }
        func narrowed(by entry: Config.Entry) -> Filter {
            var filter = self
            if let include = entry.include_only, !include.isEmpty { filter.includeGroups.append(include) }
            if let exclude = entry.exclude { filter.excluded += exclude }
            return filter
        }
    }

    /// agy orders a folder's children by their URL-escaped spelling (Go's `URL.EscapedPath`).
    static func sortKey(_ name: String) -> [UInt8] {
        let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789;,/:@&=+$-_.~".utf8)
        let hex = Array("0123456789ABCDEF".utf8)
        return name.utf8.flatMap { byte in unreserved.contains(byte) ? [byte] : [UInt8(ascii: "%"), hex[Int(byte >> 4)], hex[Int(byte & 15)]] }
    }

    /// The name and description in a skill's frontmatter: the text between its first two `---`.
    static func frontmatter(_ text: String) -> [String: String]? {
        guard let start = text.range(of: "---"), let end = text.range(of: "---", range: start.upperBound..<text.endIndex) else { return nil }
        let block = text[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return AgentComposerContextService.frontmatter("---\n" + block + "\n---")
    }

    struct Scan {
        enum Mode { case directory, agentRoot, child, manifest }
        let byteLimit: Int
        var found: [Skill] = []
        var names = Set<String>()
        var entries = 0
        var truncated = false
        /// Bytes of skill files read so far, against `maxScanBytes`.
        var scanned = 0

        init(byteLimit: Int) { self.byteLimit = byteLimit }

        /// Follows symlinks, like agy; a dangling link or a link loop is no entry at all.
        static func kind(_ path: String) -> (mode_t, off_t)? {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            return (info.st_mode & S_IFMT, info.st_size)
        }

        mutating func directory(_ path: String, mode: Mode, filter: Filter = .init(), plugin: String? = nil) {
            guard !truncated, let (kind, _) = Self.kind(path) else { return }
            if kind == S_IFREG, mode == .manifest {
                guard entries < AntigravitySkills.maxEntries else { truncated = true; return }
                entries += 1
                let folder = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
                if filter.admits(folder) { add(path, plugin: plugin) }
                return
            }
            guard kind == S_IFDIR, let children = try? FileManager.default.contentsOfDirectory(atPath: path) else { return }
            guard entries + children.count <= AntigravitySkills.maxEntries else { truncated = true; return }
            entries += children.count
            let sorted = children.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            if mode != .agentRoot, let file = sorted.first(where: { $0.lowercased() == "skill.md" }) {
                if filter.admits((path as NSString).lastPathComponent) { add((path as NSString).appendingPathComponent(file), plugin: plugin) }
                return
            }
            guard mode != .child else { return }
            let ordered = sorted.filter(filter.admits).map { ($0, AntigravitySkills.sortKey($0)) }
                .sorted { $0.1.lexicographicallyPrecedes($1.1) }
            for (child, _) in ordered {
                directory((path as NSString).appendingPathComponent(child), mode: .child, plugin: plugin)
            }
        }

        mutating func add(_ path: String, plugin: String?) {
            let file = (path as NSString).lastPathComponent
            // agy matches the name in any case but needs the `.md` extension in lowercase.
            guard file.lowercased() == "skill.md", file.hasSuffix(".md") else { return }
            let budget = AntigravitySkills.maxScanBytes - scanned
            guard budget > 0 else { truncated = true; return }
            // A file too large to include is read only through its frontmatter.
            guard let (data, complete) = Self.read(path, limit: byteLimit, budget: budget) else { return }
            scanned += data.count
            guard let metadata = AntigravitySkills.frontmatter(String(decoding: data.prefix(byteLimit), as: UTF8.self)) else { return }
            let name = metadata["name"] ?? String(file.dropLast(3))
            guard !name.isEmpty, name == name.trimmingCharacters(in: .whitespacesAndNewlines), names.insert(name).inserted else { return }
            let whole = complete && data.count <= byteLimit ? String(data: data, encoding: .utf8) : nil
            if whole == nil { truncated = true }
            found.append(Skill(name: plugin.map { "\($0):\(name)" } ?? name,
                               description: metadata["description"] ?? "", path: path, text: whole))
        }

        /// Reads a regular file, following symlinks: up to `limit + 1` bytes when it fits in
        /// `limit`, else only through its frontmatter's closing `---`, and never past `budget`.
        /// `complete` says the whole file was read.
        static func read(_ path: String, limit: Int, budget: Int) -> (data: Data, complete: Bool)? {
            let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            let frontmatterOnly = Int(info.st_size) > limit
            let cap = min(limit + 1, budget)
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while data.count < cap {
                let count = Darwin.read(fd, &buffer, min(buffer.count, cap - data.count))
                if count == 0 { return (data, true) }
                if count < 0 { if errno == EINTR { continue }; return nil }
                data.append(contentsOf: buffer.prefix(count))
                if frontmatterOnly, frontmatterEnd(data) != nil { return (data, false) }
            }
            return (data, false)
        }

        /// Where the second `---` of a frontmatter ends, as `frontmatter(_:)` finds them.
        static func frontmatterEnd(_ data: Data) -> Int? {
            let marker = Data("---".utf8)
            guard let first = data.range(of: marker),
                  let second = data.range(of: marker, in: first.upperBound..<data.endIndex) else { return nil }
            return second.upperBound
        }

        /// A `skills.json`. Paths are relative to `base`; agy does not expand `~`.
        mutating func config(_ path: String, base: String, filter: Filter, visited: Set<String>, depth: Int) {
            let path = (path as NSString).standardizingPath
            guard depth <= AntigravitySkills.maxInheritDepth, !visited.contains(path),
                  let (kind, size) = Self.kind(path), kind == S_IFREG else { return }
            guard size <= 1_000_000 else { truncated = true; return }
            guard let data = FileManager.default.contents(atPath: path),
                  let config = try? JSONDecoder().decode(Config.self, from: data) else { return }
            let visited = visited.union([path])
            for inherited in config.inherits ?? [] {
                let file = Self.resolve(inherited.path, base: base)
                self.config(file, base: (file as NSString).deletingLastPathComponent, filter: filter.narrowed(by: inherited),
                            visited: visited, depth: depth + 1)
            }
            for entry in config.entries ?? [] {
                directory(Self.resolve(entry.path, base: base), mode: .manifest, filter: filter.narrowed(by: entry))
            }
        }

        static func resolve(_ path: String, base: String) -> String {
            let joined = path.hasPrefix("/") ? path : (base as NSString).appendingPathComponent(path)
            return (joined as NSString).standardizingPath
        }

        /// Plugins in `~/.gemini/config/plugins`, unless `config.json` turned them off.
        mutating func plugins(in folder: String, preferences: String) {
            guard let plugins = try? FileManager.default.contentsOfDirectory(atPath: folder), !plugins.isEmpty else { return }
            struct Preferences: Decodable {
                struct Plugin: Decodable { var enabled: Bool? }
                var plugins: [String: Plugin]?
            }
            var disabled = Set<String>()
            if let (kind, size) = Self.kind(preferences), kind == S_IFREG, size <= 1_000_000,
               let data = FileManager.default.contents(atPath: preferences),
               let decoded = try? JSONDecoder().decode(Preferences.self, from: data) {
                disabled = Set((decoded.plugins ?? [:]).filter { $0.value.enabled == false }.keys)
            }
            for plugin in plugins.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) where !disabled.contains(plugin) {
                let directory = (folder as NSString).appendingPathComponent(plugin)
                guard let (kind, _) = Self.kind(directory), kind == S_IFDIR,
                      let extra = Self.manifestSkillPaths(directory) else { continue }
                self.directory((directory as NSString).appendingPathComponent("skills"), mode: .directory, plugin: plugin)
                for path in extra { self.directory(path, mode: .manifest, plugin: plugin) }
            }
        }

        /// The skill paths a plugin's manifest adds, or nil when agy skips the plugin: the first
        /// manifest present decides, and one that does not parse turns the plugin off.
        static func manifestSkillPaths(_ plugin: String) -> [String]? {
            for relative in [".antigravity-plugin/plugin.json", ".gemini-plugin/plugin.json", "plugin.json"] {
                let file = (plugin as NSString).appendingPathComponent(relative)
                guard let (kind, size) = kind(file), kind == S_IFREG else { continue }
                guard size <= 1_000_000, var data = FileManager.default.contents(atPath: file) else { return nil }
                if data.starts(with: [0xEF, 0xBB, 0xBF]) { data.removeFirst(3) }
                guard let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
                // An Agent Plugins manifest's `skills` is not agy's.
                if let schema = manifest["$schema"] as? String, schema.hasPrefix("https://agent-plugins.org/schemas/") { return [] }
                let paths: [String]
                switch manifest["skills"] {
                case nil, is NSNull: paths = []
                case let one as String: paths = [one]
                case let many as [Any]:
                    guard let strings = many as? [String], strings.count == many.count else { return nil }
                    paths = strings
                default: return nil
                }
                return paths.map { resolve($0, base: plugin) }
            }
            return nil
        }
    }
}
