import CryptoKit
import Darwin
import XCTest
import TabCore
import TabProtocol
@testable import TabApp

/// Plugins load code into the app, so nothing but a catalog plugin whose
/// bundle checks out may ever be resolved, installed or loaded.
@MainActor
final class PluginSecurityTests: XCTestCase {
    private struct Refused: Error, LocalizedError {
        var errorDescription: String? { "signature refused for test" }
    }

    nonisolated private static let version = "0.200.0"

    private func makeProfile() throws -> TabDirs {
        let dirs = try ModelFixtures.profile()
        addTeardownBlock { try? FileManager.default.removeItem(at: dirs.root) }
        return dirs
    }

    // MARK: Identifiers

    func testCraftedSettingsCannotNameAPluginOutsideThePluginsFolder() throws {
        let json = #"{"plugins":{"installed":["../../../tmp/evil","explorer","/etc/x","unknown-plugin","explorer",".."]}}"#
        let settings = try Settings.decode(Data(json.utf8))
        XCTAssertEqual(settings.plugins.installed, [.explorer])

        XCTAssertThrowsError(try JSONDecoder().decode([PluginId].self, from: Data(#"["../../../tmp/evil"]"#.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode([PluginId].self, from: Data(#"["Explorer"]"#.utf8)))
        XCTAssertEqual(try JSONDecoder().decode([PluginId].self, from: Data(#"["git-graph"]"#.utf8)), [.gitGraph])

        for raw in ["../../../tmp/evil", "..", "a/b", "", "-x", "A", "explorer\u{0}", String(repeating: "a", count: 65)] {
            XCTAssertFalse(PluginId.isSafe(raw), raw)
        }
        let dirs = try makeProfile()
        XCTAssertNil(dirs.pluginBundle(PluginId("../../../tmp/evil")))
        XCTAssertNil(dirs.pluginBundle(PluginId("unknown-plugin")))
        XCTAssertNil(PluginCatalog.descriptor(for: PluginId("../explorer")))
        for descriptor in PluginCatalog.all {
            let url = try XCTUnwrap(dirs.pluginBundle(descriptor.id))
            XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, dirs.plugins.standardizedFileURL)
        }
    }

    func testLoadInstalledIgnoresIdentifiersOutsideTheCatalog() throws {
        let dirs = try makeProfile()
        let model = AppModel(dirs: dirs, theme: AppTheme(systemIsDark: true)) { _, _ in nil }
        let evil = PluginId("../../../tmp/evil")
        model.settings.plugins.installed = [evil]
        model.plugins.loadInstalled()
        XCTAssertFalse(model.plugins.isActive(evil))
        guard case .failed = model.plugins.state(of: evil) else {
            return XCTFail("Expected an unknown plugin to fail, got \(model.plugins.state(of: evil))")
        }
        let installer = PluginInstaller(dirs: dirs, verifySignature: { _, _ in })
        XCTAssertThrowsError(try installer.remove(evil))
        XCTAssertFalse(installer.isBundlePresent(evil))
    }

    // MARK: Bundle checks

    func testInstallRequiresTheCatalogsPluginIdPrincipalClassAndIdentifier() async throws {
        let dirs = try makeProfile()
        let source = dirs.root.appendingPathComponent("source-plugins", isDirectory: true)
        let cases: [(String, [String: Any?])] = [
            ("missing TabPluginId", ["TabPluginId": nil]),
            ("wrong TabPluginId", ["TabPluginId": "diff"]),
            ("missing NSPrincipalClass", ["NSPrincipalClass": nil]),
            ("wrong NSPrincipalClass", ["NSPrincipalClass": "EvilFactory"]),
            ("wrong CFBundleIdentifier", ["CFBundleIdentifier": "com.evil.plugin"]),
            ("wrong executable", ["CFBundleExecutable": "Evil"]),
        ]
        for (name, overrides) in cases {
            try? FileManager.default.removeItem(at: source)
            try Self.writeFakeBundle(.explorer, version: Release.version, into: source, overrides: overrides)
            let installer = PluginInstaller(dirs: dirs, isDebugBuild: true, localSearchDirectories: [source],
                                            verifySignature: { _, _ in })
            do {
                _ = try await installer.install(PluginCatalog.explorer)
                XCTFail("Installed a bundle with \(name)")
            } catch let error as PluginError {
                guard case .invalidBundle = error else { return XCTFail("\(name): \(error)") }
            }
            XCTAssertFalse(installer.isBundlePresent(.explorer), name)
        }
    }

    func testInstallChecksTheSignatureOfLocalBundlesToo() async throws {
        let dirs = try makeProfile()
        let source = dirs.root.appendingPathComponent("source-plugins", isDirectory: true)
        try Self.writeFakeBundle(.explorer, version: Release.version, into: source)
        let installer = PluginInstaller(dirs: dirs, isDebugBuild: true, localSearchDirectories: [source],
                                        verifySignature: { _, _ in throw Refused() })
        do {
            _ = try await installer.install(PluginCatalog.explorer)
            XCTFail("Installed a local bundle whose signature was refused")
        } catch is Refused {}
        XCTAssertFalse(installer.isBundlePresent(.explorer))
    }

    func testReleaseBuildsNeverInstallLocalBundles() async throws {
        let dirs = try makeProfile()
        let source = dirs.root.appendingPathComponent("source-plugins", isDirectory: true)
        try Self.writeFakeBundle(.explorer, version: Self.version, into: source)
        let requested = Requests()
        let installer = PluginInstaller(
            dirs: dirs, version: Self.version, isDebugBuild: false, localSearchDirectories: [source],
            download: { url in
                requested.add(url)
                throw PluginError.downloadFailed("offline")
            },
            verifySignature: { _, _ in })
        XCTAssertEqual(installer.localSearchDirectories, [])
        do {
            _ = try await installer.install(PluginCatalog.explorer)
            XCTFail("A release build installed a local bundle")
        } catch PluginError.downloadFailed {}
        XCTAssertEqual(requested.urls, [try XCTUnwrap(PluginReleaseManifest.feedURL(version: Self.version))])
        XCTAssertFalse(installer.isBundlePresent(.explorer))
    }

    func testLoadingChecksTheInstalledBundleRightBeforeLoadingIt() throws {
        let dirs = try makeProfile()
        var settings = Settings()
        settings.plugins.markInstalled(.explorer)
        try settings.savePlugins(to: dirs.settings)
        // A matching bundle someone else put in Plugins/ after installing.
        try Self.writeFakeBundle(.explorer, version: Self.version, into: dirs.plugins)

        let checked = Requests()
        let model = AppModel(dirs: dirs, theme: AppTheme(systemIsDark: true)) { _, _ in nil }
        model.plugins.installer = PluginInstaller(
            dirs: dirs, version: Self.version, isDebugBuild: false, localSearchDirectories: [],
            download: { _ in throw PluginError.downloadFailed("offline") },
            verifySignature: { url, _ in
                checked.add(url)
                throw Refused()
            })
        model.plugins.loadInstalled()
        XCTAssertFalse(model.plugins.isActive(.explorer))
        guard case .failed(let message) = model.plugins.state(of: .explorer) else {
            return XCTFail("Expected the tampered bundle to be refused, got \(model.plugins.state(of: .explorer))")
        }
        XCTAssertTrue(message.contains("signature refused"), message)
        XCTAssertEqual(checked.urls.map(\.standardizedFileURL), [try XCTUnwrap(dirs.pluginBundle(.explorer)).standardizedFileURL])
    }

    func testLoadingRefusesTamperedMetadataAndLinkedBundles() throws {
        let dirs = try makeProfile()
        let installer = PluginInstaller(dirs: dirs, version: Self.version, isDebugBuild: false,
                                        verifySignature: { _, _ in })
        try Self.writeFakeBundle(.explorer, version: Self.version, into: dirs.plugins,
                                 overrides: ["NSPrincipalClass": "EvilFactory"])
        XCTAssertThrowsError(try installer.verifyInstalledBundle(.explorer))

        let bundle = try XCTUnwrap(dirs.pluginBundle(.explorer))
        try FileManager.default.removeItem(at: bundle)
        let elsewhere = dirs.root.appendingPathComponent("elsewhere", isDirectory: true)
        try Self.writeFakeBundle(.explorer, version: Self.version, into: elsewhere)
        try FileManager.default.createSymbolicLink(at: bundle, withDestinationURL: elsewhere.appendingPathComponent("explorer.bundle"))
        XCTAssertThrowsError(try installer.verifyInstalledBundle(.explorer)) { error in
            XCTAssertTrue("\(error)".contains("isn't a plugin folder"), "\(error)")
        }

        try FileManager.default.removeItem(at: bundle)
        try Self.writeFakeBundle(.explorer, version: Self.version, into: dirs.plugins)
        XCTAssertEqual(try installer.verifyInstalledBundle(.explorer).standardizedFileURL, bundle.standardizedFileURL)
    }

    func testSignatureCheckRefusesUnsignedBundlesAndForeignIdentifiers() throws {
        let dirs = try makeProfile()
        // An app folder with no signature has no team, the most lenient case.
        let app = dirs.root.appendingPathComponent("Unsigned.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)

        let unsigned = dirs.root.appendingPathComponent("unsigned", isDirectory: true)
        try Self.writeFakeBundle(.explorer, version: Self.version, into: unsigned)
        XCTAssertThrowsError(try PluginInstaller.verifyCodeSignature(
            unsigned.appendingPathComponent("explorer.bundle"), descriptor: PluginCatalog.explorer, isDebugBuild: true, app: app))

        let signed = dirs.root.appendingPathComponent("signed", isDirectory: true)
        try Self.writeFakeBundle(.explorer, version: Self.version, into: signed, machO: true)
        let bundle = signed.appendingPathComponent("explorer.bundle")
        try Self.codesign(bundle, identifier: PluginCatalog.explorer.bundleIdentifier)
        XCTAssertNoThrow(try PluginInstaller.verifyCodeSignature(
            bundle, descriptor: PluginCatalog.explorer, isDebugBuild: true, app: app))
        XCTAssertThrowsError(try PluginInstaller.verifyCodeSignature(
            bundle, descriptor: PluginCatalog.diff, isDebugBuild: true, app: app))

        try Self.codesign(bundle, identifier: "com.evil.plugin")
        XCTAssertThrowsError(try PluginInstaller.verifyCodeSignature(
            bundle, descriptor: PluginCatalog.explorer, isDebugBuild: true, app: app))

        // Changing the signed executable breaks the signature.
        let executable = bundle.appendingPathComponent("Contents/MacOS/\(PluginCatalog.explorer.bundleName)")
        try Self.codesign(bundle, identifier: PluginCatalog.explorer.bundleIdentifier)
        let handle = try FileHandle(forWritingTo: executable)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        XCTAssertThrowsError(try PluginInstaller.verifyCodeSignature(
            bundle, descriptor: PluginCatalog.explorer, isDebugBuild: true, app: app))
    }

    func testReleaseRequirementIsDeveloperIDNotarizedAndPinsTheIdentifier() {
        // The running test host stands in for the app; whatever it is, the
        // requirement compiles and pins the plugin's identifier.
        for isDebugBuild in [true, false] {
            let requirement = PluginInstaller.signatureRequirement(
                for: PluginCatalog.diff, isDebugBuild: isDebugBuild, app: Bundle.main.bundleURL)
            XCTAssertTrue(CodeSignature.compiles(requirement), requirement)
            XCTAssertTrue(requirement.contains("identifier \"com.hugocorta.tab.plugin.diff\""), requirement)
        }
        let release = CodeSignature.developerID(team: "TESTTEAM00", notarized: true)
            + " and identifier \"\(PluginCatalog.diff.bundleIdentifier)\""
        XCTAssertTrue(CodeSignature.compiles(release))
        XCTAssertTrue(release.contains("notarized"))
        XCTAssertTrue(release.contains("certificate leaf[subject.OU] = \"TESTTEAM00\""))
    }

    // MARK: Signed plugin manifest

    func testOnlyPluginListsSignedWithTheReleaseKeyAreTrusted() throws {
        let key = Curve25519.Signing.PrivateKey()
        let entry = try entry(sha256: String(repeating: "a", count: 64), size: 1234)
        let feed = try Self.feed(version: Self.version, plugins: ["explorer": entry], key: key)

        let manifest = try PluginReleaseManifest.parse(feed, version: Self.version, signedBy: key.publicKey.rawRepresentation)
        XCTAssertEqual(manifest.entry(for: .explorer), entry)
        XCTAssertNil(manifest.entry(for: .diff))
        XCTAssertEqual(
            String(decoding: manifest.signedMessage, as: UTF8.self),
            "tab-plugins-1\n\(Self.version)\nexplorer\t\(entry.url.absoluteString)\t\(entry.sha256)\t1234")

        // Another key, another version, or an edited entry.
        XCTAssertThrowsError(try PluginReleaseManifest.parse(
            feed, version: Self.version, signedBy: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation))
        XCTAssertThrowsError(try PluginReleaseManifest.parse(feed, version: "0.201.0", signedBy: key.publicKey.rawRepresentation))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: feed) as? [String: Any])
        var plugins = try XCTUnwrap(object["plugins"] as? [String: [String: Any]])
        plugins["explorer"]?["sha256"] = String(repeating: "b", count: 64)
        object["plugins"] = plugins
        let tampered = try JSONSerialization.data(withJSONObject: object)
        XCTAssertThrowsError(try PluginReleaseManifest.parse(tampered, version: Self.version, signedBy: key.publicKey.rawRepresentation))
        object.removeValue(forKey: "pluginsSignature")
        XCTAssertThrowsError(try PluginReleaseManifest.parse(
            try JSONSerialization.data(withJSONObject: object), version: Self.version, signedBy: key.publicKey.rawRepresentation))

        // Even signed, an entry must point at its own release asset.
        let foreign = PluginReleaseManifest.Entry(
            url: URL(string: "https://example.com/TabPlugin-explorer-\(Self.version)-arm64.zip")!,
            sha256: entry.sha256, size: 1234)
        let traversal = PluginReleaseManifest.Entry(
            url: URL(string: "\(UpdateFeed.releases)/v\(Self.version)/TabPlugin-..-\(Self.version)-arm64.zip")!,
            sha256: entry.sha256, size: 1234)
        for (id, bad) in [("explorer", foreign), ("..", traversal), ("explorer", try self.entry(sha256: "XYZ", size: 1)),
                          ("explorer", try self.entry(sha256: entry.sha256, size: 0))] {
            let signed = try Self.feed(version: Self.version, plugins: [id: bad], key: key)
            XCTAssertThrowsError(try PluginReleaseManifest.parse(signed, version: Self.version, signedBy: key.publicKey.rawRepresentation), id)
        }
    }

    func testRemoteInstallVerifiesSizeAndDigestBeforeUnpacking() async throws {
        let dirs = try makeProfile()
        let source = dirs.root.appendingPathComponent("built", isDirectory: true)
        try Self.writeFakeBundle(.explorer, version: Self.version, into: source)
        let zip = dirs.root.appendingPathComponent("explorer.zip")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--keepParent", source.appendingPathComponent("explorer.bundle").path, zip.path]
        try ditto.run()
        ditto.waitUntilExit()
        XCTAssertEqual(ditto.terminationStatus, 0)
        let archive = try Data(contentsOf: zip)
        let digest = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()

        let key = Curve25519.Signing.PrivateKey()
        func install(listing entry: PluginReleaseManifest.Entry, serving data: Data) async throws -> URL {
            let feed = try Self.feed(version: Self.version, plugins: ["explorer": entry], key: key)
            let feedURL = PluginReleaseManifest.feedURL(version: Self.version)
            let installer = PluginInstaller(
                dirs: dirs, version: Self.version, isDebugBuild: false,
                signingKey: key.publicKey.rawRepresentation,
                download: { url in url == feedURL ? feed : data },
                verifySignature: { _, _ in })
            return try await installer.install(PluginCatalog.explorer)
        }

        let good = try entry(sha256: digest, size: Int64(archive.count))
        var corrupted = archive
        corrupted[corrupted.count / 2] ^= 0xFF
        await XCTAssertThrowsAsync(try await install(listing: good, serving: corrupted))
        await XCTAssertThrowsAsync(try await install(listing: good, serving: archive + Data([0])))
        await XCTAssertThrowsAsync(try await install(listing: try entry(sha256: String(repeating: "0", count: 64), size: Int64(archive.count)),
                                                     serving: archive))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(dirs.pluginBundle(.explorer)).path))
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: dirs.plugins.path)) ?? []
        XCTAssertEqual(leftovers, [], "A refused download left files behind")

        let installed = try await install(listing: good, serving: archive)
        XCTAssertEqual(installed.standardizedFileURL, try XCTUnwrap(dirs.pluginBundle(.explorer)).standardizedFileURL)
        XCTAssertEqual(PluginInstaller(dirs: dirs, version: Self.version, isDebugBuild: false).installedBundleVersion(.explorer),
                       Self.version)
    }

    func testRemoteInstallRefusesAReleaseThatDoesNotListThePlugin() async throws {
        let dirs = try makeProfile()
        let key = Curve25519.Signing.PrivateKey()
        let other = try entry(id: .diff, sha256: String(repeating: "a", count: 64), size: 10)
        let feed = try Self.feed(version: Self.version, plugins: ["diff": other], key: key)
        let installer = PluginInstaller(
            dirs: dirs, version: Self.version, isDebugBuild: false, signingKey: key.publicKey.rawRepresentation,
            download: { url in
                guard url == PluginReleaseManifest.feedURL(version: Self.version) else {
                    XCTFail("Downloaded \(url) without a signed entry")
                    return Data()
                }
                return feed
            },
            verifySignature: { _, _ in })
        await XCTAssertThrowsAsync(try await installer.install(PluginCatalog.explorer))
    }

    // MARK: Helpers

    private func entry(id: PluginId = .explorer, sha256: String, size: Int64) throws -> PluginReleaseManifest.Entry {
        PluginReleaseManifest.Entry(
            url: try XCTUnwrap(PluginReleaseManifest.expectedURL(for: id, version: Self.version)), sha256: sha256, size: size)
    }

    /// An `update.json` as `scripts/release-metadata.swift` writes it.
    static func feed(version: String, plugins: [String: PluginReleaseManifest.Entry], key: Curve25519.Signing.PrivateKey) throws -> Data {
        let lines = plugins.map { id, entry in
            [id, entry.url.absoluteString, entry.sha256, String(entry.size)].joined(separator: "\t")
        }
        let message = "tab-plugins-1\n\(version)\n" + lines.sorted().joined(separator: "\n")
        let signature = try key.signature(for: Data(message.utf8)).base64EncodedString()
        let object: [String: Any] = [
            "schema": 1,
            "version": version,
            "platforms": [:] as [String: Any],
            "plugins": plugins.mapValues { ["url": $0.url.absoluteString, "sha256": $0.sha256, "size": $0.size] },
            "pluginsSignature": signature,
        ]
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func writeFakeBundle(
        _ id: PluginId,
        version: String,
        into directory: URL,
        overrides: [String: Any?] = [:],
        machO: Bool = false
    ) throws {
        let descriptor = try XCTUnwrap(PluginCatalog.descriptor(for: id))
        let bundle = directory.appendingPathComponent("\(id.rawValue).bundle", isDirectory: true)
        let macOS = bundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        var plist: [String: Any] = [
            "CFBundleExecutable": descriptor.bundleName,
            "CFBundleIdentifier": descriptor.bundleIdentifier,
            "CFBundlePackageType": "BNDL",
            "NSPrincipalClass": descriptor.principalClass,
            "TabPluginId": id.rawValue,
            "TabPluginVersion": version,
        ]
        for (key, value) in overrides { plist[key] = value }
        let executable = macOS.appendingPathComponent(plist["CFBundleExecutable"] as? String ?? descriptor.bundleName)
        if machO {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        } else {
            try Data("#!/bin/sh\n".utf8).write(to: executable)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: bundle.appendingPathComponent("Contents/Info.plist"))
    }

    private static func codesign(_ bundle: URL, identifier: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--force", "--sign", "-", "--timestamp=none", "--identifier", identifier, bundle.path]
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "codesign failed")
    }
}

private final class Requests: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URL] = []
    var urls: [URL] { lock.withLock { recorded } }
    func add(_ url: URL) { lock.withLock { recorded.append(url) } }
}

private func XCTAssertThrowsAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected an error", file: file, line: line)
    } catch {}
}
