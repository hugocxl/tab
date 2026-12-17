import CryptoKit
import Darwin
import Foundation
import TabCore

/// Downloads or copies plugin `.bundle`s into `TAB_DIR/Plugins/` and removes
/// them on uninstall.
public struct PluginInstaller: Sendable {
    public typealias Downloader = @Sendable (URL) async throws -> Data
    /// Checks a plugin bundle's code signature before it is installed or loaded.
    public typealias SignatureCheck = @Sendable (_ bundle: URL, _ descriptor: PluginDescriptor) throws -> Void

    public let dirs: TabDirs
    public let version: String
    public let isDebugBuild: Bool
    public let localSearchDirectories: [URL]
    /// The public key whose signature the release's plugin list must carry.
    public let signingKey: Data
    private let download: Downloader
    private let signatureCheck: SignatureCheck

    public init(
        dirs: TabDirs,
        version: String = Release.version,
        isDebugBuild: Bool = Release.isDebugBuild,
        localSearchDirectories: [URL]? = nil,
        signingKey: Data = UpdateFeed.signingKey,
        download: @escaping Downloader = { try await PluginInstaller.defaultDownload($0) },
        verifySignature: SignatureCheck? = nil
    ) {
        self.dirs = dirs
        self.version = version
        self.isDebugBuild = isDebugBuild
        // Release builds never take bundles from beside the app or the environment.
        self.localSearchDirectories = isDebugBuild ? (localSearchDirectories ?? Self.defaultLocalDirectories()) : []
        self.signingKey = signingKey
        self.download = download
        self.signatureCheck = verifySignature ?? { bundle, descriptor in
            try PluginInstaller.verifyCodeSignature(bundle, descriptor: descriptor, isDebugBuild: isDebugBuild)
        }
    }

    /// Whether the plugin's `.bundle` is present on disk in `dirs.plugins`.
    public func isBundlePresent(_ id: PluginId) -> Bool {
        guard let url = dirs.pluginBundle(id) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// The `TabPluginVersion` recorded in an installed bundle's `Info.plist`, if any.
    public func installedBundleVersion(_ id: PluginId) -> String? {
        dirs.pluginBundle(id).flatMap(bundleVersion(at:))
    }

    /// Whether the installed bundle for `id` was built for this exact Tab version
    /// (and, in debug builds, is at least as fresh as any local build output).
    /// Plugin bundles dynamically link against `TabDesktop`'s Swift ABI without
    /// library evolution, so a bundle from another build must be refreshed before loading.
    public func isBundleCompatible(_ id: PluginId) -> Bool {
        guard isBundlePresent(id), let installed = dirs.pluginBundle(id) else { return false }
        if version != Release.sourceVersion, installedBundleVersion(id) != version {
            return false
        }
        if isDebugBuild,
           let descriptor = PluginCatalog.descriptor(for: id),
           let local = findLocalBundle(for: descriptor),
           let localDate = executableModificationDate(of: local),
           let installedDate = executableModificationDate(of: installed),
           localDate > installedDate {
            return false
        }
        return true
    }

    /// Installs `descriptor`'s `.bundle` into `dirs.pluginBundle(descriptor.id)`.
    /// Debug builds check local plugin build folders first; otherwise the zip
    /// comes from the release's GitHub assets, and must match the size and
    /// SHA-256 that release's signed `update.json` lists for it.
    @discardableResult
    public func install(_ descriptor: PluginDescriptor) async throws -> URL {
        guard PluginCatalog.descriptor(for: descriptor.id) == descriptor,
              let destination = dirs.pluginBundle(descriptor.id)
        else {
            throw PluginError.unknownPlugin(descriptor.id)
        }
        try FileManager.default.createDirectory(
            at: dirs.plugins,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        if isDebugBuild, let local = findLocalBundle(for: descriptor) {
            try verifyBundle(at: local, descriptor: descriptor)
            try replaceBundle(at: destination, with: local)
            return destination
        }

        if isDebugBuild && version == Release.sourceVersion {
            throw PluginError.bundleNotFound(
                "Plugin “\(descriptor.name)” wasn't found locally. Run scripts/build-plugins.sh debug first."
            )
        }

        let entry = try await signedReleaseEntry(for: descriptor)
        let archiveData: Data
        do {
            archiveData = try await download(entry.url)
        } catch let error as PluginError {
            throw error
        } catch {
            throw PluginError.downloadFailed(error.localizedDescription)
        }
        try Self.verifyArchive(archiveData, matches: entry)

        let staging = dirs.plugins.appendingPathComponent(".install-\(descriptor.id.rawValue)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }

        let zipFile = staging.appendingPathComponent("\(descriptor.id.rawValue).zip")
        try archiveData.write(to: zipFile, options: .atomic)

        let extracted = staging.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try unzip(zipFile, into: extracted)

        guard let bundleURL = locateExtractedBundle(in: extracted, descriptor: descriptor) else {
            throw PluginError.invalidBundle("Archive didn't contain \(descriptor.id.rawValue).bundle.")
        }
        try verifyBundle(at: bundleURL, descriptor: descriptor)
        try replaceBundle(at: destination, with: bundleURL)
        return destination
    }

    /// Checks the installed bundle for `id` again right before it is loaded
    /// into the app: its metadata, that it is a real folder, and its code
    /// signature, so a bundle changed in `Plugins/` since installing is refused.
    public func verifyInstalledBundle(_ id: PluginId) throws -> URL {
        guard let descriptor = PluginCatalog.descriptor(for: id), let url = dirs.pluginBundle(id) else {
            throw PluginError.unknownPlugin(id)
        }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw PluginError.invalidBundle("\(url.lastPathComponent) isn't a plugin folder.")
        }
        try verifyBundle(at: url, descriptor: descriptor)
        return url
    }

    /// Removes `id`'s `.bundle` from `dirs.plugins`.
    public func remove(_ id: PluginId) throws {
        guard let url = dirs.pluginBundle(id) else { throw PluginError.unknownPlugin(id) }
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw PluginError.installFailed("Could not remove \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// The GitHub Releases zip URL for `descriptor` matching this build's version.
    public func releaseAssetURL(for descriptor: PluginDescriptor) -> URL {
        let filename = "\(descriptor.releaseAssetPrefix)-\(version)-arm64.zip"
        return URL(string: "\(UpdateFeed.releases)/v\(version)/\(filename)")!
    }

    /// The size and SHA-256 this release's signed `update.json` lists for
    /// `descriptor`'s zip.
    func signedReleaseEntry(for descriptor: PluginDescriptor) async throws -> PluginReleaseManifest.Entry {
        guard let feedURL = PluginReleaseManifest.feedURL(version: version) else {
            throw PluginError.downloadFailed("No release feed for \(version).")
        }
        let feed: Data
        do {
            feed = try await download(feedURL)
        } catch let error as PluginError {
            throw error
        } catch {
            throw PluginError.downloadFailed(error.localizedDescription)
        }
        let manifest: PluginReleaseManifest
        do {
            manifest = try PluginReleaseManifest.parse(feed, version: version, signedBy: signingKey)
        } catch {
            throw PluginError.invalidBundle(error.localizedDescription)
        }
        guard let entry = manifest.entry(for: descriptor.id), entry.url == releaseAssetURL(for: descriptor) else {
            throw PluginError.invalidBundle("Tab \(version) doesn't list plugin “\(descriptor.name)”.")
        }
        return entry
    }

    /// Refuses a download whose size or SHA-256 differs from its signed entry,
    /// before anything unpacks it.
    static func verifyArchive(_ data: Data, matches entry: PluginReleaseManifest.Entry) throws {
        guard Int64(data.count) == entry.size else {
            throw PluginError.downloadFailed("The plugin download is incomplete or has an unexpected size.")
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == entry.sha256 else {
            throw PluginError.downloadFailed("The plugin download doesn't match its checksum.")
        }
    }

    private func findLocalBundle(for descriptor: PluginDescriptor) -> URL? {
        let names = ["\(descriptor.id.rawValue).bundle", "\(descriptor.bundleName).bundle"]
        for dir in localSearchDirectories {
            for name in names {
                let candidate = dir.appendingPathComponent(name, isDirectory: true)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }

    private func locateExtractedBundle(in folder: URL, descriptor: PluginDescriptor) -> URL? {
        let names = ["\(descriptor.id.rawValue).bundle", "\(descriptor.bundleName).bundle"]
        for name in names {
            let direct = folder.appendingPathComponent(name, isDirectory: true)
            var info = stat()
            if lstat(direct.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR {
                return direct
            }
        }
        return nil
    }

    /// The bundle's metadata, then its code signature.
    private func verifyBundle(at url: URL, descriptor: PluginDescriptor) throws {
        try validateBundle(at: url, descriptor: descriptor)
        try signatureCheck(url, descriptor)
    }

    /// Every field that decides what loads must be exactly what the catalog
    /// says: identifier, executable, principal class, plugin id and version.
    func validateBundle(at url: URL, descriptor: PluginDescriptor) throws {
        let plistURL = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else {
            throw PluginError.invalidBundle("Missing Contents/Info.plist.")
        }
        guard let declaredId = plist["TabPluginId"] as? String, declaredId == descriptor.id.rawValue else {
            throw PluginError.invalidBundle("Expected plugin “\(descriptor.id.rawValue)”, found “\(plist["TabPluginId"] as? String ?? "none")”.")
        }
        guard plist["CFBundleIdentifier"] as? String == descriptor.bundleIdentifier else {
            throw PluginError.invalidBundle("Expected bundle identifier \(descriptor.bundleIdentifier).")
        }
        guard let executable = plist["CFBundleExecutable"] as? String, executable == descriptor.bundleName else {
            throw PluginError.invalidBundle("Expected executable \(descriptor.bundleName).")
        }
        let binary = url.appendingPathComponent("Contents/MacOS/\(executable)")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw PluginError.invalidBundle("Missing executable \(executable).")
        }
        guard plist["NSPrincipalClass"] as? String == descriptor.principalClass else {
            throw PluginError.invalidBundle("Expected principal class \(descriptor.principalClass).")
        }
        if version != Release.sourceVersion {
            let bundleVersion = plist["TabPluginVersion"] as? String
            guard bundleVersion == version else {
                throw PluginError.invalidBundle(
                    "Plugin “\(descriptor.name)” (\(bundleVersion ?? "unknown")) does not match Tab \(version)."
                )
            }
        }
    }

    private func bundleVersion(at url: URL) -> String? {
        let plistURL = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist["TabPluginVersion"] as? String
    }

    private func executableModificationDate(of bundleURL: URL) -> Date? {
        let plistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let executable = plist["CFBundleExecutable"] as? String,
              !executable.isEmpty
        else { return nil }
        let binary = bundleURL.appendingPathComponent("Contents/MacOS/\(executable)")
        return (try? FileManager.default.attributesOfItem(atPath: binary.path))?[.modificationDate] as? Date
    }

    /// The code signing requirement a plugin must meet to load into `app`.
    /// A Developer ID signed app takes only plugins its own team signed with
    /// Developer ID, notarized in release builds, never ad hoc; an app
    /// without a team (a local unsigned build) takes any intact signature.
    /// Every plugin must carry the catalog's signing identifier.
    static func signatureRequirement(for descriptor: PluginDescriptor, isDebugBuild: Bool, app: URL) -> String {
        let identifier = " and identifier \"\(descriptor.bundleIdentifier)\""
        guard let team = CodeSignature.teamIdentifier(of: app) else {
            return "identifier \"\(descriptor.bundleIdentifier)\""
        }
        if isDebugBuild {
            return "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\"" + identifier
        }
        return CodeSignature.developerID(team: team, notarized: true) + identifier
    }

    /// Plugins load into the app, so every one must have an intact signature
    /// meeting `signatureRequirement`.
    public static func verifyCodeSignature(
        _ bundleURL: URL,
        descriptor: PluginDescriptor,
        isDebugBuild: Bool,
        app: URL = Bundle.main.bundleURL
    ) throws {
        let requirement = signatureRequirement(for: descriptor, isDebugBuild: isDebugBuild, app: app)
        guard CodeSignature.isValid(bundleURL, requirement: requirement) else {
            throw PluginError.invalidBundle("The plugin isn't signed by the same developer as \(Release.appName).")
        }
    }

    private func unzip(_ zipURL: URL, into destination: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", zipURL.path, destination.path]
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let output = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "ditto failed"
            throw PluginError.invalidBundle("Could not extract archive: \(output)")
        }
    }

    private func replaceBundle(at destination: URL, with source: URL) throws {
        let fm = FileManager.default
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        do {
            try fm.copyItem(at: source, to: staging)
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: staging, to: destination)
        } catch {
            throw PluginError.installFailed(error.localizedDescription)
        }
    }

    public static func defaultLocalDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleURL: URL = Bundle.main.bundleURL,
        executableURL: URL? = Bundle.main.executableURL
    ) -> [URL] {
        #if DEBUG
        var dirs: [URL] = []
        if let override = environment["TAB_PLUGINS_SOURCE_DIR"], !override.isEmpty {
            dirs.append(URL(fileURLWithPath: override, isDirectory: true))
        }
        // Beside the .app bundle: build/debug/plugins/ when running build/debug/Tab Dev.app.
        dirs.append(bundleURL.deletingLastPathComponent().appendingPathComponent("plugins", isDirectory: true))
        if let execDir = executableURL?.deletingLastPathComponent() {
            dirs.append(execDir.appendingPathComponent("plugins", isDirectory: true))
        }
        return dirs
        #else
        // Release builds install only signed, digest-checked release assets.
        return []
        #endif
    }

    /// The largest plugin archive downloaded.
    public static let maximumDownloadSize = 256 * 1024 * 1024

    public static func defaultDownload(_ url: URL) async throws -> Data {
        let (bytes, response) = try await URLSession.shared.bytes(from: url)
        defer { bytes.task.cancel() }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw PluginError.downloadFailed("HTTP \(http.statusCode) from \(url.lastPathComponent).")
        }
        let tooLarge = PluginError.downloadFailed("\(url.lastPathComponent) is larger than a plugin can be.")
        guard response.expectedContentLength <= Int64(maximumDownloadSize) else { throw tooLarge }
        var data = Data()
        if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
        var chunk = [UInt8]()
        chunk.reserveCapacity(65_536)
        for try await byte in bytes {
            chunk.append(byte)
            if chunk.count == 65_536 {
                data.append(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
                guard data.count <= maximumDownloadSize else { throw tooLarge }
            }
        }
        data.append(contentsOf: chunk)
        guard data.count <= maximumDownloadSize else { throw tooLarge }
        return data
    }
}
