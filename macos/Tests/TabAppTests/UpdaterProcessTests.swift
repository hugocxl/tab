import Foundation
import CryptoKit
import TabCore
import TabProtocol
import XCTest
@testable import TabApp

final class UpdaterProcessTests: XCTestCase {
    func testInstallerCommandTimeoutAndErrorsAreRecoverable() throws {
        let started = Date()
        XCTAssertThrowsError(try Installation.run("/bin/sh", ["-c", "sleep 30"], timeout: 0.1)) { error in
            XCTAssertTrue(UpdateChip.reason(error).contains("timed out"))
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertThrowsError(try Installation.run("/bin/sh", ["-c", "echo disk-full >&2; exit 1"])) { error in
            XCTAssertTrue(UpdateChip.reason(error).contains("disk-full"))
        }
        XCTAssertEqual(try Installation.run("/bin/sh", ["-c", "printf done"]), "done")
    }

    func testPlatformManifestAndChannelFeed() throws {
        let asset: [String: Any] = [
            "url": "https://github.com/hugocxl/tab/releases/download/v1.1.0/Tab-1.1.0-arm64.dmg",
            "size": 123,
            "sha256": String(repeating: "a", count: 64),
        ]
        let key = Curve25519.Signing.PrivateKey()
        var feed: [String: Any] = ["schema": 1, "version": "1.1.0", "platforms": ["macos-aarch64": asset]]
        let unsigned = try JSONDecoder().decode(UpdateManifest.self, from: JSONSerialization.data(withJSONObject: feed))
        feed["signature"] = try key.signature(for: unsigned.signedMessage).base64EncodedString()
        func parse(_ feed: [String: Any]) throws -> UpdateManifest? {
            try UpdateFeed.parse(JSONSerialization.data(withJSONObject: feed), current: "1.0.0", signedBy: key.publicKey.rawRepresentation)
        }
        let manifest = try XCTUnwrap(parse(feed))
        XCTAssertEqual(manifest.size, 123)
        XCTAssertEqual(manifest.protocolVersions, [])
        XCTAssertEqual(UpdateFeed.urls(channel: .beta).map(\.path), [
            "/hugocxl/tab/releases/download/beta/update.json", "/hugocxl/tab/releases/latest/download/update.json",
        ])
        XCTAssertEqual(UpdateFeed.urls(channel: .stable).map(\.path), ["/hugocxl/tab/releases/latest/download/update.json"])
        feed["schema"] = 2
        XCTAssertThrowsError(try parse(feed))
        feed["schema"] = 1
        feed["platforms"] = ["macos-x86_64": asset]
        XCTAssertThrowsError(try parse(feed))
    }

    func testLegacyServerMetadataFallsBackToVersionAndMismatchesStillFail() throws {
        let root = URL(fileURLWithPath: "/tmp/tab-build-info-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = BuildInfo(version: "1.1.0", protocolVersions: [ProtocolVersion(2)])
        let json = String(decoding: try JSONEncoder().encode(expected), as: UTF8.self)
        let cli = root.appendingPathComponent("tab")
        try "#!/bin/sh\nprintf '%s' '\(json)'\n".write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        let server = root.appendingPathComponent("tabd")
        try "#!/bin/sh\nif [ \"$1\" = --version ]; then printf 'tabd 1.1.0'; else exit 2; fi\n".write(to: server, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
        XCTAssertEqual(try BundledBuild.check(in: root, version: "1.1.0"), expected)
        let mismatch = String(decoding: try JSONEncoder().encode(BuildInfo(version: "1.1.0", protocolVersions: [ProtocolVersion(3)])), as: UTF8.self)
        try "#!/bin/sh\nif [ \"$1\" = --build-info ]; then printf '%s' '\(mismatch)'; else printf 'tabd 1.1.0'; fi\n".write(to: server, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try BundledBuild.check(in: root, version: "1.1.0"))
        try "#!/bin/sh\nprintf 'tabd 1.0.0'\n".write(to: server, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try BundledBuild.check(in: root, version: "1.1.0"))
    }

    private func fixture() throws -> (root: URL, archive: URL, manifest: UpdateManifest) {
        let root = URL(fileURLWithPath: "/tmp/tab-update-test").appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source/Tab.app")
        let macOS = source.appendingPathComponent("Contents/MacOS")
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        let build = BuildInfo(version: "1.1.0", protocolVersions: [ProtocolVersion(2)])
        let json = String(decoding: try JSONEncoder().encode(build), as: UTF8.self)
        for name in [DesktopExecutable.name, Executable.cli, Executable.server] {
            let binary = macOS.appendingPathComponent(name)
            try "#!/bin/sh\nprintf '%s' '\(json)'\n".write(to: binary, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        }
        let info: [String: Any] = [
            "CFBundleIdentifier": Release.bundleIdentifier,
            "CFBundleExecutable": DesktopExecutable.name,
            "CFBundleShortVersionString": "1.1.0",
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: source.appendingPathComponent("Contents/Info.plist"))
        let archive = root.appendingPathComponent("release.zip")
        try Installation.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", source.path, archive.path])
        let hash = try UpdateDownloader.sha256(of: archive)
        let size = (try fm.attributesOfItem(atPath: archive.path)[.size] as! NSNumber).int64Value
        let manifest = UpdateManifest(version: "1.1.0", url: URL(string: "https://github.com/hugocxl/tab/releases/download/v1.1.0/Tab.zip")!,
                                      sha256: hash, size: size)
        return (root, archive, manifest)
    }

    func testLocalHTTPDownloadRejectsCorruptionAndBoundsBothResponses() async throws {
        let (root, archive, release) = try fixture()
        let fm = FileManager.default
        let hash = release.sha256
        let size = try XCTUnwrap(release.size)
        let key = Curve25519.Signing.PrivateKey()
        func publish(_ version: String, as name: String, signedBy signer: Curve25519.Signing.PrivateKey? = nil) throws {
            let url = "https://github.com/hugocxl/tab/releases/download/v\(version)/Tab-\(version)-arm64.dmg"
            var feed: [String: Any] = ["schema": 1, "version": version, "platforms": ["macos-aarch64": [
                "url": url, "size": size, "sha256": hash,
            ]]]
            let release = UpdateManifest(version: version, url: URL(string: url)!, sha256: hash, size: size)
            feed["signature"] = try (signer ?? key).signature(for: release.signedMessage).base64EncodedString()
            try JSONSerialization.data(withJSONObject: feed).write(to: root.appendingPathComponent(name))
        }
        try publish("1.1.0", as: "update.json")
        try publish("1.1.0-beta.40", as: "beta.json")
        try publish("1.2.0", as: "forged.json", signedBy: Curve25519.Signing.PrivateKey())
        try Data(repeating: 32, count: UpdateFeed.maximumFeedSize + 1).write(to: root.appendingPathComponent("oversize.json"))
        let server = try startHTTP(in: root)
        defer { Self.stop(server.process) }
        let downloads = root.appendingPathComponent("downloads")
        try fm.createDirectory(at: downloads, withIntermediateDirectories: true)
        var manifest = UpdateManifest(version: "1.1.0", url: server.url.appendingPathComponent("release.zip"), sha256: hash, size: size)
        let downloader = UpdateDownloader()
        func latest(_ current: String, _ names: [String]) async throws -> String? {
            try await downloader.latest(current: current, feedURLs: names.map { server.url.appendingPathComponent($0) },
                                        signingKey: key.publicKey.rawRepresentation)?.version
        }
        let stable = try await latest("1.0.0", ["update.json"])
        XCTAssertEqual(stable, "1.1.0")
        // A beta follows both feeds and takes the newest release: a newer
        // beta, or the stable release of its version.
        let newerBeta = try await latest("1.1.0-beta.30", ["beta.json", "update.json"])
        XCTAssertEqual(newerBeta, "1.1.0")
        let olderLine = try await latest("1.0.0-beta.30", ["beta.json", "missing.json"])
        XCTAssertEqual(olderLine, "1.1.0-beta.40")
        let current = try await latest("1.1.0-beta.40", ["beta.json", "missing.json"])
        XCTAssertNil(current)
        // A forged feed is never chosen, and fails the check only when no feed can be trusted.
        let trusted = try await latest("1.0.0", ["forged.json", "update.json"])
        XCTAssertEqual(trusted, "1.1.0")
        for names in [["forged.json"], ["missing.json", "forged.json"]] {
            do {
                _ = try await latest("1.0.0", names)
                XCTFail("trusted a feed signed with another key")
            } catch {
                XCTAssertEqual(error as? UpdateError, .invalidFeed("The update feed isn't signed with \(Release.appName)'s release key"))
            }
        }
        do {
            _ = try await latest("1.0.0", ["oversize.json"])
            XCTFail("accepted an oversized feed")
        } catch {
            XCTAssertEqual(error as? UpdateError, .invalidFeed("The update feed is too large"))
        }
        let fractions = ProgressLog()
        let download = try await downloader.download(manifest, into: downloads) { fractions.append($0) }
        XCTAssertEqual(try Data(contentsOf: download), try Data(contentsOf: archive))
        XCTAssertEqual(fractions.values.last, 1, "progress over HTTP")
        manifest.sha256 = String(repeating: "0", count: 64)
        do {
            _ = try await downloader.download(manifest, into: downloads)
            XCTFail("accepted a corrupt download")
        } catch {
            XCTAssertEqual(error as? UpdateError, .checksumMismatch)
        }
        XCTAssertFalse(fm.fileExists(atPath: download.path))
        manifest.sha256 = hash
        manifest.size = size - 1
        do {
            _ = try await downloader.download(manifest, into: downloads)
            XCTFail("accepted an oversized download")
        } catch {
            XCTAssertEqual(error as? UpdateError, .sizeMismatch)
        }
        XCTAssertFalse(fm.fileExists(atPath: download.path))
        manifest.size = size
        _ = try await downloader.download(manifest, into: downloads)
    }

    func testLocalArchiveExtractionSignatureRejectionSwapAndRollback() throws {
        let (root, verified, manifest) = try fixture()
        let fm = FileManager.default
        try UpdateDownloader.verify(verified, sha256: manifest.sha256, size: manifest.size)
        let candidate = root.appendingPathComponent(".tab-update-fixture/Tab.app")
        try fm.createDirectory(at: candidate.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Installation.extract(verified, appName: "Tab.app", to: candidate)
        try Installation.checkContents(candidate, version: "1.1.0")
        XCTAssertEqual(try BundledBuild.check(in: candidate.appendingPathComponent("Contents/MacOS"), version: "1.1.0"),
                       BuildInfo(version: "1.1.0", protocolVersions: [ProtocolVersion(2)]))
        let current = root.appendingPathComponent("Tab.app")
        try fm.createDirectory(at: current, withIntermediateDirectories: true)
        try Data("old bundle".utf8).write(to: current.appendingPathComponent("marker"))
        let installation = Installation(bundle: current, team: "TESTTEAM00")
        XCTAssertThrowsError(try installation.verifyApp(candidate, version: "1.1.0"))
        XCTAssertThrowsError(try installation.prepare(archive: verified, manifest: manifest))
        let unsignedImage = root.appendingPathComponent("unsigned.dmg")
        try fm.copyItem(at: verified, to: unsignedImage)
        XCTAssertThrowsError(try installation.prepare(archive: unsignedImage, manifest: manifest)) { error in
            XCTAssertEqual(error as? UpdateError, .invalidBundle("The update disk image isn't signed by the same developer as this app."))
        }
        XCTAssertEqual(try String(contentsOf: current.appendingPathComponent("marker"), encoding: .utf8), "old bundle")
        let backup = candidate.deletingLastPathComponent().appendingPathComponent("previous.app")
        struct RelaunchFailure: Error {}
        XCTAssertThrowsError(try BundleReplacement.replace(current: current, next: candidate, backup: backup) { throw RelaunchFailure() })
        XCTAssertTrue(fm.fileExists(atPath: current.appendingPathComponent("marker").path))
        try BundleReplacement.replace(current: current, next: candidate, backup: backup)
        try Installation.checkContents(current, version: "1.1.0")
        XCTAssertTrue(fm.fileExists(atPath: backup.appendingPathComponent("marker").path))
    }

    func testStreamingDownloadVerificationAndRemovalWithoutASocket() async throws {
        let (root, _, _) = try fixture()
        let data = UpdateHTTPFixture.payload
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UpdateHTTPFixture.self]
        let downloader = UpdateDownloader(configuration: configuration)
        var manifest = UpdateManifest(version: "1.1.0", url: URL(string: "https://updates.test/release.zip")!,
                                      sha256: hash, size: Int64(data.count))
        let fractions = ProgressLog()
        let downloaded = try await downloader.download(manifest, into: root) { fractions.append($0) }
        XCTAssertEqual(try Data(contentsOf: downloaded), data)
        XCTAssertEqual(fractions.values.last, 1, "progress reaches the whole download")
        XCTAssertEqual(fractions.values, fractions.values.sorted(), "progress only moves forward")
        manifest.sha256 = String(repeating: "0", count: 64)
        do {
            _ = try await downloader.download(manifest, into: root)
            XCTFail("accepted a corrupt response")
        } catch {
            XCTAssertEqual(error as? UpdateError, .checksumMismatch)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloaded.path))
        manifest.sha256 = hash
        manifest.size = Int64(data.count - 1)
        do {
            _ = try await downloader.download(manifest, into: root)
            XCTFail("accepted an oversized response")
        } catch {
            XCTAssertEqual(error as? UpdateError, .sizeMismatch)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloaded.path))
    }

    /// Runs the install path's checks on a published release:
    /// `TAB_UPDATE_DMG=/path/Tab-X.Y.Z-arm64.dmg swift test --filter testAPublishedReleaseVerifies`.
    func testAPublishedReleaseVerifies() throws {
        guard let path = ProcessInfo.processInfo.environment["TAB_UPDATE_DMG"] else {
            throw XCTSkip("Set TAB_UPDATE_DMG to a published release disk image")
        }
        let image = URL(fileURLWithPath: path)
        let team = try XCTUnwrap(ProcessInfo.processInfo.environment["TAB_UPDATE_TEAM"] ?? "JFMWLVS6WR")
        XCTAssertTrue(CodeSignature.isValid(image, requirement: CodeSignature.developerID(team: team), nested: false))
        XCTAssertFalse(CodeSignature.isValid(image, requirement: CodeSignature.developerID(team: "ABCDE12345"), nested: false))
        let root = URL(fileURLWithPath: "/tmp/tab-published-\(UUID().uuidString)")
        let staging = root.appendingPathComponent(".tab-update-published")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let candidate = staging.appendingPathComponent("Tab.app")
        try Installation.extract(image, appName: "Tab.app", to: candidate)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.appendingPathComponent("unpacked").path))
        let release = CodeSignature.developerID(team: team) + " and identifier \"com.hugocorta.tab\""
        XCTAssertTrue(CodeSignature.isValid(candidate, requirement: release), "signed, notarized and intact once copied out")
        let info = try XCTUnwrap(NSDictionary(contentsOf: candidate.appendingPathComponent("Contents/Info.plist")) as? [String: Any])
        let version = try XCTUnwrap(Release.version(ofBundle: info))
        XCTAssertFalse(try BundledBuild.check(in: candidate.appendingPathComponent("Contents/MacOS"), version: version).protocolVersions.isEmpty)
    }

    /// Ends a helper process. `waitUntilExit()` waits on the calling thread's run loop,
    /// which no one runs on a Swift concurrency thread, so an async test could hang there.
    private static func stop(_ process: Process) {
        process.terminate()
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline { usleep(10_000) }
    }

    private func startHTTP(in directory: URL) throws -> (process: Process, url: URL) {
        let script = #"""
        import http.server, os, pathlib, sys
        os.chdir(sys.argv[1])
        class Handler(http.server.SimpleHTTPRequestHandler):
            def log_message(self, *args): pass
        server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
        pathlib.Path('port').write_text(str(server.server_port))
        server.serve_forever()
        """#
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-u", "-c", script, directory.path]
        process.standardInput = FileHandle.nullDevice
        let error = Pipe()
        process.standardError = error
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let portFile = directory.appendingPathComponent("port")
        for _ in 0..<100 {
            if let port = try? String(contentsOf: portFile, encoding: .utf8), let url = URL(string: "http://127.0.0.1:\(port)") {
                return (process, url)
            }
            if !process.isRunning {
                let reason = String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                if reason.contains("Operation not permitted") || reason.contains("Permission denied") {
                    throw XCTSkip("Sandbox refused the local HTTP listener: \(reason)")
                }
                XCTFail(reason)
                throw UpdateError.download("HTTP fixture did not start")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        process.terminate()
        process.waitUntilExit()
        throw UpdateError.download("HTTP fixture timed out")
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var fractions: [Double] = []
    var values: [Double] { lock.withLock { fractions } }
    func append(_ value: Double) { lock.withLock { fractions.append(value) } }
}

/// Exercises the HTTP stream without requiring a sandbox listener entitlement.
private final class UpdateHTTPFixture: URLProtocol, @unchecked Sendable {
    static let payload = Data(repeating: 65, count: 130_000)

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "updates.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                                   headerFields: ["Content-Length": String(Self.payload.count)]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for offset in stride(from: 0, to: Self.payload.count, by: 8192) {
            client?.urlProtocol(self, didLoad: Self.payload.subdata(in: offset..<min(offset + 8192, Self.payload.count)))
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
