import CryptoKit
import Foundation
import TabCore
import TabProtocol

/// A release from the schema-1 `update.json` format, selecting the
/// `macos-aarch64` platform asset. Pending-update records keep the earlier
/// flat format, which feeds from the network may no longer use.
public struct UpdateManifest: Codable, Equatable, Sendable {
    public var version: String
    /// The signed app as a `.zip` (or `.dmg`) in the release's own assets.
    public var url: URL
    /// The SHA-256 of the download, lowercase hex.
    public var sha256: String
    /// The download's size in bytes, when the feed states it.
    public var size: Int64?
    /// The oldest macOS the release runs on, such as `27.0`.
    public var minimumSystemVersion: String?
    /// The verified bundle's protocol versions, filled after preparing it.
    /// Feed hints alone never authorize preserving a running server.
    public var protocolVersions: [ProtocolVersion]
    /// The release key's Ed25519 signature of `signedMessage`, base64.
    public var signature: String?

    public init(
        version: String,
        url: URL,
        sha256: String,
        size: Int64? = nil,
        minimumSystemVersion: String? = nil,
        protocolVersions: [ProtocolVersion] = [],
        signature: String? = nil
    ) {
        self.version = version
        self.url = url
        self.sha256 = sha256
        self.size = size
        self.minimumSystemVersion = minimumSystemVersion
        self.protocolVersions = protocolVersions
        self.signature = signature
    }

    /// What the feed signature covers: everything that decides what is
    /// downloaded and whether it may install.
    public var signedMessage: Data {
        let fields = ["tab-update-1", version, url.absoluteString, sha256, size.map(String.init) ?? "",
                      minimumSystemVersion ?? ""]
        return Data(fields.joined(separator: "\n").utf8)
    }

    enum CodingKeys: String, CodingKey {
        case version, url, sha256, size, minimumSystemVersion, protocolVersions, protocolVersion, schema, platforms
        case signature
    }

    private struct Asset: Decodable {
        var url: URL
        var size: Int64
        var sha256: String?
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(String.self, forKey: .version)
        let isFeed = decoder.userInfo[Self.feedKey] as? Bool == true
        if isFeed || container.contains(.schema) || container.contains(.platforms) {
            guard try container.decode(Int.self, forKey: .schema) == 1 else {
                throw UpdateError.invalidFeed("Unsupported update feed")
            }
            let platforms = try container.decode([String: Asset].self, forKey: .platforms)
            guard let asset = platforms["macos-aarch64"] else {
                throw UpdateError.invalidFeed("No update for this platform")
            }
            url = asset.url
            guard let checksum = asset.sha256 else { throw UpdateError.invalidFeed("Invalid update checksum") }
            sha256 = checksum.lowercased()
            size = asset.size
            guard url.absoluteString == "\(UpdateFeed.releases)/v\(version)/Tab-\(version)-arm64.dmg" else {
                throw UpdateError.invalidFeed("Unexpected update download location")
            }
        } else {
            url = try container.decode(URL.self, forKey: .url)
            sha256 = try container.decode(String.self, forKey: .sha256).lowercased()
            size = try container.decodeIfPresent(Int64.self, forKey: .size)
        }
        minimumSystemVersion = try container.decodeIfPresent(String.self, forKey: .minimumSystemVersion)
        if let versions = try container.decodeIfPresent([ProtocolVersion].self, forKey: .protocolVersions) {
            protocolVersions = versions
        } else if let version = try container.decodeIfPresent(ProtocolVersion.self, forKey: .protocolVersion) {
            protocolVersions = [version]
        } else {
            protocolVersions = []
        }
        signature = try container.decodeIfPresent(String.self, forKey: .signature)
    }

    /// Set in a decoder's `userInfo` for feeds from the network, which must
    /// use schema 1.
    static let feedKey = CodingUserInfoKey(rawValue: "TabUpdateFeed")!

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(url, forKey: .url)
        try container.encode(sha256, forKey: .sha256)
        try container.encodeIfPresent(size, forKey: .size)
        try container.encodeIfPresent(minimumSystemVersion, forKey: .minimumSystemVersion)
        try container.encode(protocolVersions, forKey: .protocolVersions)
        try container.encodeIfPresent(signature, forKey: .signature)
    }
}

/// Where updates come from and what a feed may contain.
public enum UpdateFeed {
    /// The feeds this build updates from: a beta also follows the stable
    /// releases that replace it.
    public static var urls: [URL] { urls(channel: Release.channel) }

    static func urls(channel: ReleaseChannel) -> [URL] {
        channel == .beta ? [url(channel: .beta), url(channel: .stable)] : [url(channel: .stable)]
    }

    static func url(channel: ReleaseChannel) -> URL {
        let path = channel == .beta ? "download/beta" : "latest/download"
        return URL(string: "https://github.com/hugocxl/tab/releases/\(path)/update.json")!
    }
    /// Every download must come from the release's own assets.
    public static let releases = "https://github.com/hugocxl/tab/releases/download"
    /// The public half of the release key that signs every feed.
    /// Its raw Ed25519 public key.
    public static let signingKey = Data(base64Encoded: "8WVjBhNEwftAdmvlgzdEwLfMm+iKxMYWGNGkilHPDGA=") ?? Data()
    /// The largest feed read.
    public static let maximumFeedSize = 65_536
    /// The largest download accepted.
    public static let maximumDownloadSize: Int64 = 2 * 1024 * 1024 * 1024

    /// The release that replaces `current`, or `nil` when the feed's release
    /// doesn't replace it. Throws when the feed is broken, isn't a schema-1
    /// feed signed by `signingKey`, or points anywhere but the release's own
    /// assets.
    public static func parse(
        _ data: Data,
        current: String,
        systemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        signedBy signingKey: Data
    ) throws -> UpdateManifest? {
        guard data.count <= maximumFeedSize else { throw UpdateError.invalidFeed("The update feed is too large") }
        let manifest: UpdateManifest
        do {
            let decoder = JSONDecoder()
            decoder.userInfo[UpdateManifest.feedKey] = true
            manifest = try decoder.decode(UpdateManifest.self, from: data)
        } catch let error as UpdateError {
            throw error
        } catch {
            throw UpdateError.invalidFeed("The update feed can't be read")
        }
        guard let next = ReleaseVersion(manifest.version) else {
            throw UpdateError.invalidFeed("The update feed names an invalid version")
        }
        guard let installed = ReleaseVersion(current) else {
            throw UpdateError.notARelease
        }
        guard next.isNewer(than: installed) else { return nil }
        try verifySignature(manifest, key: signingKey)
        try validate(manifest)
        if let minimum = manifest.minimumSystemVersion {
            guard let required = parseSystemVersion(minimum) else {
                throw UpdateError.invalidFeed("The update feed names an invalid macOS version")
            }
            guard isAtLeast(systemVersion, required) else {
                throw UpdateError.systemTooOld(version: manifest.version, minimum: minimum)
            }
        }
        return manifest
    }

    static func verifySignature(_ manifest: UpdateManifest, key: Data) throws {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              let text = manifest.signature, let signature = Data(base64Encoded: text),
              key.isValidSignature(signature, for: manifest.signedMessage)
        else {
            throw UpdateError.invalidFeed("The update feed isn't signed with \(Release.appName)'s release key")
        }
    }

    static func validate(_ manifest: UpdateManifest) throws {
        let prefix = "\(releases)/v\(manifest.version)/"
        let path = manifest.url.absoluteString
        let name = String(path.dropFirst(prefix.count))
        guard manifest.url.scheme == "https", path.hasPrefix(prefix), !name.isEmpty,
              !name.contains("/"), !name.contains(".."),
              ["zip", "dmg"].contains(manifest.url.pathExtension.lowercased())
        else {
            throw UpdateError.invalidFeed("Unexpected update download location")
        }
        guard isChecksum(manifest.sha256) else { throw UpdateError.invalidFeed("Invalid update checksum") }
        if let size = manifest.size, size <= 0 || size > maximumDownloadSize {
            throw UpdateError.invalidFeed("Invalid update download size")
        }
    }

    /// Whether `text` is a SHA-256 in lowercase hex.
    static func isChecksum(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func parseSystemVersion(_ text: String) -> OperatingSystemVersion? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        let numbers = parts.compactMap { part in part.allSatisfy(\.isNumber) ? Int(part) : nil }
        guard numbers.count == parts.count else { return nil }
        return OperatingSystemVersion(
            majorVersion: numbers[0],
            minorVersion: numbers.count > 1 ? numbers[1] : 0,
            patchVersion: numbers.count > 2 ? numbers[2] : 0
        )
    }

    static func isAtLeast(_ system: OperatingSystemVersion, _ required: OperatingSystemVersion) -> Bool {
        [system.majorVersion, system.minorVersion, system.patchVersion]
            .lexicographicallyPrecedes([required.majorVersion, required.minorVersion, required.patchVersion]) == false
    }
}

/// The plugin zips a release's `update.json` lists under `"plugins"`, as
/// `scripts/release-metadata.swift` writes them, with `"pluginsSignature"`
/// signing every entry with the release key.
public struct PluginReleaseManifest: Equatable, Sendable {
    /// One plugin zip in the release's own assets.
    public struct Entry: Equatable, Sendable, Decodable {
        public var url: URL
        public var sha256: String
        public var size: Int64

        public init(url: URL, sha256: String, size: Int64) {
            self.url = url
            self.sha256 = sha256
            self.size = size
        }
    }

    public var version: String
    public var plugins: [String: Entry]
    /// The release key's Ed25519 signature of `signedMessage`, base64.
    public var signature: String?

    public init(version: String, plugins: [String: Entry], signature: String? = nil) {
        self.version = version
        self.plugins = plugins
        self.signature = signature
    }

    /// The largest plugin zip a release lists.
    public static let maximumSize: Int64 = 512 * 1024 * 1024

    /// What `pluginsSignature` covers: `tab-plugins-1`, the version, then one
    /// `id<TAB>url<TAB>sha256<TAB>size` line per plugin, sorted.
    public var signedMessage: Data {
        let lines = plugins.map { id, entry in
            [id, entry.url.absoluteString, entry.sha256, String(entry.size)].joined(separator: "\t")
        }
        return Data(("tab-plugins-1\n\(version)\n" + lines.sorted().joined(separator: "\n")).utf8)
    }

    /// The download location `id`'s zip must have in `version`'s release.
    public static func expectedURL(for id: PluginId, version: String) -> URL? {
        URL(string: "\(UpdateFeed.releases)/v\(version)/TabPlugin-\(id.rawValue)-\(version)-arm64.zip")
    }

    /// Where `version`'s own `update.json` is published.
    public static func feedURL(version: String) -> URL? {
        URL(string: "\(UpdateFeed.releases)/v\(version)/update.json")
    }

    private struct Document: Decodable {
        var version: String
        var plugins: [String: Entry]?
        var pluginsSignature: String?
    }

    /// The plugin entries of `version`'s `update.json`. Throws unless the
    /// feed is for exactly `version`, its plugin list is signed by
    /// `signingKey`, and every entry points at that release's own assets.
    public static func parse(_ data: Data, version: String, signedBy signingKey: Data) throws -> PluginReleaseManifest {
        guard data.count <= UpdateFeed.maximumFeedSize else { throw UpdateError.invalidFeed("The update feed is too large") }
        guard let document = try? JSONDecoder().decode(Document.self, from: data) else {
            throw UpdateError.invalidFeed("The update feed can't be read")
        }
        guard document.version == version else {
            throw UpdateError.invalidFeed("The update feed is for \(document.version), not \(version)")
        }
        guard let plugins = document.plugins, !plugins.isEmpty else {
            throw UpdateError.invalidFeed("The release lists no plugins")
        }
        let manifest = PluginReleaseManifest(version: version, plugins: plugins, signature: document.pluginsSignature)
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: signingKey),
              let text = manifest.signature, let signature = Data(base64Encoded: text),
              key.isValidSignature(signature, for: manifest.signedMessage)
        else {
            throw UpdateError.invalidFeed("The release's plugin list isn't signed with \(Release.appName)'s release key")
        }
        for (id, entry) in plugins {
            guard PluginId.isSafe(id),
                  entry.url.scheme == "https",
                  entry.url == expectedURL(for: PluginId(id), version: version)
            else {
                throw UpdateError.invalidFeed("Unexpected plugin download location")
            }
            guard UpdateFeed.isChecksum(entry.sha256) else { throw UpdateError.invalidFeed("Invalid plugin checksum") }
            guard entry.size > 0, entry.size <= maximumSize else { throw UpdateError.invalidFeed("Invalid plugin download size") }
        }
        return manifest
    }

    /// The signed entry for `id`.
    public func entry(for id: PluginId) -> Entry? {
        plugins[id.rawValue]
    }
}

/// Why checking for, downloading or installing an update failed.
public enum UpdateError: Error, Equatable, Sendable, CustomStringConvertible {
    case notARelease
    case unavailable(String)
    case invalidFeed(String)
    case systemTooOld(version: String, minimum: String)
    case download(String)
    case checksumMismatch
    case sizeMismatch
    case invalidBundle(String)
    case install(String)
    /// GitHub turned the request away for now; checking later works.
    case rateLimited
    /// The update needs about `needed` bytes free next to the app.
    case notEnoughSpace(needed: Int64)

    public var description: String {
        switch self {
        case .notARelease:
            return "Automatic updates are available in installed releases of \(Release.appName)."
        case .unavailable(let reason), .invalidFeed(let reason), .invalidBundle(let reason), .install(let reason):
            return reason
        case let .systemTooOld(version, minimum):
            return "\(Release.appName) \(version) needs macOS \(minimum) or later."
        case .download(let reason):
            return "Could not download the update: \(reason)"
        case .checksumMismatch:
            return "The update download doesn't match its checksum."
        case .sizeMismatch:
            return "The update download is incomplete or has an unexpected size."
        case .rateLimited:
            return "GitHub is limiting requests for now. \(Release.appName) will try again later."
        case .notEnoughSpace(let needed):
            let size = ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)
            return "There isn't enough free disk space. The update needs about \(size)."
        }
    }
}

extension UpdateError: LocalizedError {
    public var errorDescription: String? { description }
}
