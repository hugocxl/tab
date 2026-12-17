import Foundation

// The official Agent Client Protocol registry: the agents anyone can install, with how each
// is distributed. Behavioral reference: the provider source's packages/provider-acp-registry
// (AcpRegistrySupport.ts). Everything that reads the index is pure; `AcpRegistryService`
// only fetches and caches it.

/// One agent in the registry, validated: IDs and versions are safe as folder names, URLs are
/// HTTPS without credentials, and npx and uvx packages are pinned to an exact version.
struct AcpRegistryAgent: Equatable, Sendable {
    struct BinaryTarget: Equatable, Sendable {
        var archive: URL
        /// The command inside the archive, relative to where it unpacks.
        var cmd: String
        /// The archive's SHA-256, lowercase hex, when the registry gives one. Tab installs
        /// no binary without it.
        var sha256: String?
        var args: [String]
        var env: [String: String]
    }

    struct Package: Equatable, Sendable {
        /// The package with its exact version, such as `@scope/agent@1.2.3` or `agent==1.2.3`.
        var spec: String
        var name: String
        var version: String
        var args: [String]
        var env: [String: String]
    }

    var id: String
    var name: String
    var version: String
    var description: String
    var authors: [String]
    var license: String?
    var website: URL?
    var repository: URL?
    var icon: URL?
    /// Binary targets by platform, such as `darwin-aarch64`.
    var binary: [String: BinaryTarget]
    var npx: Package?
    var uvx: Package?
}

/// The ways an agent can be installed.
enum AcpRegistryDistributionKind: String, Codable, Sendable, CaseIterable {
    case binary, npx, uvx
}

enum AcpRegistry {
    static let url = URL(string: "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json")!
    /// The largest index Tab reads.
    static let maxResponseBytes = 1024 * 1024
    /// The most agents an index may list.
    static let maxAgents = 1024
    /// How long a fetched index is used before it is fetched again.
    static let cacheLifetime: TimeInterval = 5 * 60
    /// The only platform Tab runs on: Apple silicon Macs.
    static let platform = "darwin-aarch64"
    static let defaultSearchLimit = 20

    struct Index: Equatable, Sendable {
        var version: String
        var agents: [AcpRegistryAgent]
    }

    struct Invalid: LocalizedError, Equatable {
        var reason: String
        var errorDescription: String? { reason }
    }

    // MARK: Validation

    /// `[a-z0-9][a-z0-9._-]*`, at most 128 characters.
    static func isValidID(_ id: String) -> Bool {
        id.utf8.count <= 128 && id.range(of: #"^[a-z0-9][a-z0-9._-]*$"#, options: .regularExpression) != nil
    }

    /// Versions become folder names, so `.` and `..` never pass.
    static func isValidVersion(_ version: String) -> Bool {
        version.utf8.count <= 128 && version.range(of: #"^[A-Za-z0-9][A-Za-z0-9._+-]*$"#, options: .regularExpression) != nil
    }

    /// An absolute HTTPS URL without a user name or password.
    static func httpsURL(_ value: Any?) -> URL? {
        guard let text = value as? String, text.utf8.count <= 2048, let components = URLComponents(string: text),
              components.scheme?.lowercased() == "https", components.host?.isEmpty == false,
              components.user == nil, components.password == nil else { return nil }
        return components.url
    }

    private static let exactVersion = #"v?[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?"#

    /// `name@1.2.3` or `@scope/name@1.2.3`: npx runs only an exact version.
    static func npxPackage(_ spec: String) -> (name: String, version: String)? {
        let pattern = #"^(?:@[^/@\s]+/[^@\s]+|[a-z0-9][a-z0-9._-]*)@"# + exactVersion + "$"
        guard spec.utf8.count <= 256, spec.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil,
              let at = spec.lastIndex(of: "@") else { return nil }
        return (String(spec[..<at]), stripV(String(spec[spec.index(after: at)...])))
    }

    /// `name==1.2.3` or `name@1.2.3`: uvx runs only an exact version.
    static func uvxPackage(_ spec: String) -> (name: String, version: String)? {
        let pattern = #"^[a-z0-9][a-z0-9._-]*(?:@|==)"# + exactVersion + "$"
        guard spec.utf8.count <= 256, spec.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        if let range = spec.range(of: "==", options: .backwards) {
            return (String(spec[..<range.lowerBound]), stripV(String(spec[range.upperBound...])))
        }
        guard let at = spec.lastIndex(of: "@") else { return nil }
        return (String(spec[..<at]), stripV(String(spec[spec.index(after: at)...])))
    }

    private static func stripV(_ version: String) -> String {
        version.first == "v" || version.first == "V" ? String(version.dropFirst()) : version
    }

    private static func arguments(_ value: Any?) -> [String]? {
        guard let value else { return [] }
        guard let list = value as? [Any], list.count <= 64 else { return nil }
        let strings = list.compactMap { $0 as? String }
        guard strings.count == list.count, strings.allSatisfy({ $0.utf8.count <= 1024 }) else { return nil }
        return strings
    }

    private static func environment(_ value: Any?) -> [String: String]? {
        guard let value else { return [:] }
        guard let map = value as? [String: Any] else { return nil }
        var result: [String: String] = [:]
        for (key, value) in map {
            guard let value = value as? String, key.utf8.count <= 256, value.utf8.count <= 1024 else { return nil }
            result[key] = value
        }
        return result
    }

    private static func package(_ value: Any?, parse: (String) -> (name: String, version: String)?) -> AcpRegistryAgent.Package?? {
        guard let value else { return .some(nil) }
        guard let row = value as? [String: Any], let spec = row["package"] as? String, let parsed = parse(spec),
              let args = arguments(row["args"]), let env = environment(row["env"]) else { return nil }
        return .some(.init(spec: spec, name: parsed.name, version: parsed.version, args: args, env: env))
    }

    /// One agent of the index, or nil when any of it fails validation.
    static func agent(_ row: [String: Any]) -> AcpRegistryAgent? {
        func trimmed(_ key: String, max: Int) -> String? {
            guard let text = (row[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, text.utf8.count <= max else { return nil }
            return text
        }
        guard let id = row["id"] as? String, isValidID(id),
              let name = trimmed("name", max: 160),
              let version = trimmed("version", max: 128), isValidVersion(version),
              let description = row["description"] as? String, description.utf8.count <= 1024,
              let distribution = row["distribution"] as? [String: Any] else { return nil }
        var authors: [String] = []
        if let value = row["authors"] {
            guard let list = value as? [Any], list.count <= 16 else { return nil }
            authors = list.compactMap { $0 as? String }
            guard authors.count == list.count, authors.allSatisfy({ $0.utf8.count <= 256 }) else { return nil }
        }
        if row["license"] != nil, (row["license"] as? String).map({ $0.utf8.count <= 128 }) != true { return nil }
        var links: [String: URL] = [:]
        for key in ["website", "repository", "icon"] where row[key] != nil {
            guard let url = httpsURL(row[key]) else { return nil }
            links[key] = url
        }
        var binary: [String: AcpRegistryAgent.BinaryTarget] = [:]
        if let value = distribution["binary"] {
            guard let targets = value as? [String: Any] else { return nil }
            for (platform, value) in targets {
                guard let target = value as? [String: Any], let archive = httpsURL(target["archive"]),
                      let cmd = target["cmd"] as? String, cmd.utf8.count <= 1024,
                      let args = arguments(target["args"]), let env = environment(target["env"]) else { return nil }
                var sha: String?
                if let value = target["sha256"] {
                    guard let text = value as? String, text.range(of: "^[a-fA-F0-9]{64}$", options: .regularExpression) != nil else { return nil }
                    sha = text.lowercased()
                }
                binary[platform] = .init(archive: archive, cmd: cmd, sha256: sha, args: args, env: env)
            }
        }
        guard let npx = package(distribution["npx"], parse: npxPackage),
              let uvx = package(distribution["uvx"], parse: uvxPackage) else { return nil }
        return AcpRegistryAgent(id: id, name: name, version: version, description: description, authors: authors,
                                license: row["license"] as? String, website: links["website"], repository: links["repository"],
                                icon: links["icon"], binary: binary, npx: npx, uvx: uvx)
    }

    /// The index: its envelope must be valid; an agent that isn't is left out, so one bad
    /// entry doesn't hide the rest. Repeated IDs keep their first entry.
    static func decode(_ data: Data) throws -> Index {
        guard data.count <= maxResponseBytes else { throw Invalid(reason: "The ACP registry is larger than Tab reads.") }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let version = (json["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), isValidVersion(version),
              let rows = json["agents"] as? [Any] else {
            throw Invalid(reason: "The ACP registry isn't in a form Tab reads.")
        }
        guard rows.count <= maxAgents else { throw Invalid(reason: "The ACP registry lists more agents than Tab reads.") }
        var seen = Set<String>()
        let agents = rows.compactMap { ($0 as? [String: Any]).flatMap(agent) }.filter { seen.insert($0.id).inserted }
        return Index(version: version, agents: agents)
    }

    // MARK: Search

    /// How well an agent matches `query`, lower first; nil when it doesn't. An empty query
    /// matches everything equally.
    static func searchRank(_ agent: AcpRegistryAgent, query: String) -> Int? {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.isEmpty { return 100 }
        let id = agent.id.lowercased()
        let name = agent.name.lowercased()
        let authors = agent.authors.joined(separator: " ").lowercased()
        let description = agent.description.lowercased()
        let terms = normalized.split(whereSeparator: \.isWhitespace).map(String.init)
        if id == normalized || name == normalized { return 0 }
        if id.hasPrefix(normalized) || name.hasPrefix(normalized) { return 10 }
        let tokens = "\(id) \(name)".split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init)
        if terms.allSatisfy({ term in tokens.contains { $0.hasPrefix(term) } }) { return 20 }
        if terms.allSatisfy({ id.contains($0) || name.contains($0) }) { return 30 }
        if terms.allSatisfy({ authors.contains($0) }) { return 40 }
        let all = "\(id) \(name) \(authors) \(description)"
        if terms.allSatisfy({ all.contains($0) }) { return 50 }
        return nil
    }

    /// The agents matching `query`, best first, then by name and ID; only those Tab can
    /// install on this Mac unless `installableOnly` is off.
    static func search(_ index: Index, query: String, limit: Int = defaultSearchLimit, installableOnly: Bool = true) -> [AcpRegistryAgent] {
        index.agents
            // A binary without a SHA-256 still shows, so installing it can say why it won't.
            .filter { !installableOnly || !distributions($0).isEmpty || $0.binary[platform] != nil }
            .compactMap { agent in searchRank(agent, query: query).map { (agent, $0) } }
            .sorted { ($0.1, $0.0.name.lowercased(), $0.0.id) < ($1.1, $1.0.name.lowercased(), $1.0.id) }
            .prefix(max(0, limit)).map(\.0)
    }

    // MARK: Distributions

    /// The ways the agent installs on this Mac, in the order Tab prefers them.
    static func distributions(_ agent: AcpRegistryAgent, platform: String = platform) -> [AcpRegistryDistributionKind] {
        var kinds: [AcpRegistryDistributionKind] = []
        // An unchecked download would run whatever the archive's host serves.
        if agent.binary[platform]?.sha256 != nil { kinds.append(.binary) }
        if agent.npx != nil { kinds.append(.npx) }
        if agent.uvx != nil { kinds.append(.uvx) }
        return kinds
    }

    /// A registry command path relative to where the archive unpacks, as its segments; nil
    /// for an absolute path, a drive letter, or one with `.` or `..`.
    static func commandSegments(_ command: String) -> [String]? {
        var normalized = command.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        if normalized.hasPrefix("./") { normalized.removeFirst(2) }
        let segments = normalized.split(separator: "/").map(String.init)
        guard !segments.isEmpty, !normalized.hasPrefix("/"),
              normalized.range(of: "^[A-Za-z]:", options: .regularExpression) == nil,
              !segments.contains("."), !segments.contains(".."), !normalized.contains("\0") else { return nil }
        return segments
    }
}

/// Fetches the registry index and keeps it for five minutes. The fetch is a seam: tests
/// pass their own, and the default reads over HTTPS with a 1 MiB cap.
actor AcpRegistryService {
    typealias Fetch = @Sendable (URL) async throws -> Data
    private let fetch: Fetch
    private let now: @Sendable () -> Date
    private let url: URL
    private var cached: (at: Date, index: AcpRegistry.Index)?
    private var pending: Task<AcpRegistry.Index, Error>?

    init(url: URL = AcpRegistry.url, fetch: Fetch? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.url = url
        self.fetch = fetch ?? { try await AcpRegistryService.download($0, limit: AcpRegistry.maxResponseBytes) }
        self.now = now
    }

    /// The index, fetched again once the cached one is older than five minutes or when `refresh`.
    func index(refresh: Bool = false) async throws -> AcpRegistry.Index {
        if !refresh, let cached, now().timeIntervalSince(cached.at) < AcpRegistry.cacheLifetime { return cached.index }
        if let pending { return try await pending.value }
        let fetch = fetch
        let url = url
        let task = Task { try AcpRegistry.decode(try await fetch(url)) }
        pending = task
        defer { pending = nil }
        let index = try await task.value
        cached = (now(), index)
        return index
    }

    func search(_ query: String, limit: Int = AcpRegistry.defaultSearchLimit) async throws -> [AcpRegistryAgent] {
        AcpRegistry.search(try await index(), query: query, limit: limit)
    }

    func agent(_ id: String) async throws -> AcpRegistryAgent? {
        try await index().agents.first { $0.id == id }
    }

    /// Reads `url` over HTTPS, at most `limit` bytes.
    static func download(_ url: URL, limit: Int) async throws -> Data {
        guard url.scheme == "https" else { throw AcpRegistry.Invalid(reason: "The ACP registry is read only over HTTPS.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw AcpRegistry.Invalid(reason: "The ACP registry couldn't be read.")
        }
        if http.expectedContentLength > Int64(limit) { throw AcpRegistry.Invalid(reason: "The ACP registry is larger than Tab reads.") }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > limit { throw AcpRegistry.Invalid(reason: "The ACP registry is larger than Tab reads.") }
        }
        return data
    }
}
