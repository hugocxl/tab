import CryptoKit
import Foundation
import TabCore
import TabProtocol
import XCTest
@testable import TabApp

final class UpdaterTests: XCTestCase {
    @MainActor
    func testAutomaticUpdateChecksFollowHourlySchedule() {
        XCTAssertEqual(UpdaterController.checkInterval, 3600)
    }

    private static let key = Curve25519.Signing.PrivateKey()

    /// A schema-1 feed signed with the test release key; `asset` changes
    /// the platform download and `extra` the feed itself.
    private func feed(_ version: String, asset: [String: Any] = [:], extra: [String: Any] = [:], url: String? = nil) -> Data {
        var download: [String: Any] = [
            "url": url ?? "https://github.com/hugocxl/tab/releases/download/v\(version)/Tab-\(version)-arm64.dmg",
            "sha256": String(repeating: "a", count: 64),
            "size": 123,
        ]
        download.merge(asset) { _, new in new }
        var object: [String: Any] = ["schema": 1, "version": version, "platforms": ["macos-aarch64": download]]
        object.merge(extra) { _, new in new }
        if let unsigned = try? JSONSerialization.data(withJSONObject: object),
           let manifest = try? JSONDecoder().decode(UpdateManifest.self, from: unsigned) {
            object["signature"] = try! Self.key.signature(for: manifest.signedMessage).base64EncodedString()
        }
        return try! JSONSerialization.data(withJSONObject: object)
    }

    private func parse(_ data: Data, current: String = "1.0.0") throws -> UpdateManifest? {
        try UpdateFeed.parse(data, current: current, systemVersion: sonoma, signedBy: Self.key.publicKey.rawRepresentation)
    }

    private let sonoma = OperatingSystemVersion(majorVersion: 14, minorVersion: 2, patchVersion: 0)

    /// A check offers the feed's release unless it doesn't replace the
    /// download waiting to install: a stale feed must not move it back.
    func testChecksOfferOnlyReleasesNewerThanTheDownload() {
        let newest = pendingUpdate("0.10.0").manifest
        XCTAssertEqual(UpdaterController.newerRelease(newest, than: "0.8.0"), newest)
        XCTAssertEqual(UpdaterController.newerRelease(newest, than: nil), newest)
        XCTAssertNil(UpdaterController.newerRelease(nil, than: nil))
        XCTAssertNil(UpdaterController.newerRelease(nil, than: "0.9.0"))
        XCTAssertNil(UpdaterController.newerRelease(pendingUpdate("0.9.0").manifest, than: "0.9.0"))
        XCTAssertNil(UpdaterController.newerRelease(pendingUpdate("0.8.0").manifest, than: "0.9.0"))
    }

    private func pendingUpdate(_ version: String) -> PreparedUpdate {
        let bundle = URL(fileURLWithPath: "/Applications/Tab.app")
        return PreparedUpdate(
            manifest: UpdateManifest(version: version,
                                     url: URL(string: "\(UpdateFeed.releases)/v\(version)/Tab-\(version)-arm64.dmg")!,
                                     sha256: String(repeating: "a", count: 64), protocolVersions: [ProtocolVersion(1)]),
            installation: Installation(bundle: bundle, team: "TESTTEAM00"),
            staging: bundle.deletingLastPathComponent().appendingPathComponent(".tab-update-\(version)"))
    }

    func testBetasUpdateToNewerBetasAndTheirStableReleaseButStableNeverToBetas() throws {
        for version in ["2.0.0-beta.10", "2.1.0-beta.10", "2.0.0", "3.0.0"] {
            XCTAssertNotNil(try parse(feed(version), current: "2.0.0-beta.9"), version)
        }
        for version in ["2.0.0-beta.8", "2.0.0-beta.9", "1.9.9"] {
            XCTAssertNil(try parse(feed(version), current: "2.0.0-beta.9"), version)
        }
        XCTAssertNotNil(try parse(feed("2.0.1"), current: "2.0.0"))
        XCTAssertNotNil(try parse(feed("2.10.0"), current: "2.9.9"))
        for version in ["2.0.0", "1.9.9", "2.0.1-beta.10"] {
            XCTAssertNil(try parse(feed(version), current: "2.0.0"), version)
        }
        XCTAssertThrowsError(try parse(feed("2.0.1"), current: "0.1.0-dev")) { error in
            XCTAssertEqual(error as? UpdateError, .notARelease)
        }
        for version in ["2.0.0-alpha.99", "2.0-beta.99", "2.x.0-beta.99", "2.0.0-beta.0", "2.0.0-beta.01"] {
            XCTAssertThrowsError(try parse(feed(version), current: "2.0.0-beta.9"), version)
        }
    }

    func testOnlyFeedsSignedWithTheReleaseKeyAreTrusted() throws {
        let key = Curve25519.Signing.PrivateKey()
        let other = Curve25519.Signing.PrivateKey()
        let release = UpdateManifest(
            version: "1.1.0", url: URL(string: "https://github.com/hugocxl/tab/releases/download/v1.1.0/Tab-1.1.0-arm64.dmg")!,
            sha256: String(repeating: "a", count: 64), size: 123, minimumSystemVersion: "14.0")
        func signed(_ manifest: UpdateManifest, by signer: Curve25519.Signing.PrivateKey) throws -> UpdateManifest {
            var manifest = manifest
            manifest.signature = try signer.signature(for: manifest.signedMessage).base64EncodedString()
            return manifest
        }
        func encode(_ manifest: UpdateManifest) throws -> Data {
            var object: [String: Any] = [
                "schema": 1, "version": manifest.version,
                "platforms": ["macos-aarch64": ["url": manifest.url.absoluteString, "sha256": manifest.sha256, "size": manifest.size ?? 0]],
            ]
            object["minimumSystemVersion"] = manifest.minimumSystemVersion
            object["signature"] = manifest.signature
            return try JSONSerialization.data(withJSONObject: object)
        }
        func parse(_ manifest: UpdateManifest) throws -> UpdateManifest? {
            try UpdateFeed.parse(encode(manifest), current: "1.0.0", systemVersion: sonoma,
                                 signedBy: key.publicKey.rawRepresentation)
        }
        XCTAssertEqual(try parse(signed(release, by: key))?.version, "1.1.0")
        XCTAssertThrowsError(try parse(release))
        XCTAssertThrowsError(try parse(signed(release, by: other)))
        var garbled = try signed(release, by: key)
        garbled.signature = "not base64"
        XCTAssertThrowsError(try parse(garbled))
        // Changing anything that decides what installs breaks the signature.
        let tampered: [(inout UpdateManifest) -> Void] = [
            { $0.sha256 = String(repeating: "b", count: 64) },
            { $0.size = 124 },
            { $0.minimumSystemVersion = "13.0" },
        ]
        for change in tampered {
            var manifest = try signed(release, by: key)
            change(&manifest)
            XCTAssertThrowsError(try parse(manifest)) { error in
                XCTAssertEqual(error as? UpdateError, .invalidFeed("The update feed isn't signed with \(Release.appName)'s release key"))
            }
        }
        var renamed = try signed(release, by: key)
        renamed.version = "1.2.0"
        XCTAssertThrowsError(try parse(renamed))
        XCTAssertEqual(UpdateFeed.signingKey.count, 32)
        XCTAssertThrowsError(try UpdateFeed.parse(encode(signed(release, by: key)), current: "1.0.0",
                                                  systemVersion: sonoma, signedBy: Data()))
        // Pending records keep the flat format; feeds from the network may not use it.
        XCTAssertThrowsError(try UpdateFeed.parse(JSONEncoder().encode(signed(release, by: key)), current: "1.0.0",
                                                  systemVersion: sonoma, signedBy: key.publicKey.rawRepresentation)) { error in
            XCTAssertEqual(error as? UpdateError, .invalidFeed("The update feed can't be read"))
        }
    }

    func testDecodingToleratesUnknownAndMissingOptionalKeys() throws {
        let data = feed("1.1.0", asset: ["sha256": String(repeating: "AB", count: 32), "mirror": "x"],
                        extra: ["protocolVersion": 1, "notes": "faster"])
        let manifest = try XCTUnwrap(parse(data))
        XCTAssertEqual(manifest.protocolVersions, [ProtocolVersion(1)])
        XCTAssertEqual(manifest.sha256, String(repeating: "ab", count: 32))
        XCTAssertNil(manifest.minimumSystemVersion)

        let list = try XCTUnwrap(parse(feed("1.1.0", extra: ["protocolVersions": [1, 2], "protocolVersion": 9])))
        XCTAssertEqual(list.protocolVersions, [ProtocolVersion(1), ProtocolVersion(2)])

        let minimal = try XCTUnwrap(parse(feed("1.1.0")))
        XCTAssertEqual(minimal.protocolVersions, [])
        XCTAssertEqual(minimal.size, 123)

        let roundTrip = try JSONDecoder().decode(UpdateManifest.self, from: JSONEncoder().encode(list))
        XCTAssertEqual(roundTrip, list)
    }

    func testRejectsForeignLocationsBadChecksumsSizesAndOldSystems() throws {
        for url in [
            "http://github.com/hugocxl/tab/releases/download/v1.1.0/Tab-1.1.0-arm64.dmg",
            "https://example.com/Tab-1.1.0-arm64.dmg",
            "https://github.com/foreign/tab/releases/download/v1.1.0/Tab-1.1.0-arm64.dmg",
            "https://github.com/hugocxl/tab/releases/download/v1.0.9/Tab-1.1.0-arm64.dmg",
            "https://github.com/hugocxl/tab/releases/download/v1.1.0/../v1.0.0/Tab-1.1.0-arm64.dmg",
            "https://github.com/hugocxl/tab/releases/download/v1.1.0/Tab-1.1.0-arm64.pkg",
        ] {
            XCTAssertThrowsError(try parse(feed("1.1.0", url: url)), url)
        }
        for checksum in ["abcd", String(repeating: "z", count: 64), ""] {
            XCTAssertThrowsError(try parse(feed("1.1.0", asset: ["sha256": checksum])), checksum)
        }
        var unhashed = try JSONSerialization.jsonObject(with: feed("1.1.0")) as! [String: Any]
        unhashed["platforms"] = ["macos-aarch64": ["url": "https://github.com/hugocxl/tab/releases/download/v1.1.0/Tab-1.1.0-arm64.dmg", "size": 123]]
        XCTAssertThrowsError(try parse(JSONSerialization.data(withJSONObject: unhashed)), "every feed states its checksum")
        for size in [0, Int64(3) * 1024 * 1024 * 1024] {
            XCTAssertThrowsError(try parse(feed("1.1.0", asset: ["size": size])))
        }
        XCTAssertThrowsError(try parse(Data("{\"version\":\"1.1.0\"}".utf8)))
        XCTAssertThrowsError(try parse(feed("1.1.0", extra: ["minimumSystemVersion": "15.1"]))) { error in
            XCTAssertEqual(error as? UpdateError, .systemTooOld(version: "1.1.0", minimum: "15.1"))
        }
        XCTAssertNoThrow(try parse(feed("1.1.0", extra: ["minimumSystemVersion": "14.2"])))
    }

    func testInstallDecisionTable() {
        let manifest = UpdateManifest(version: "1.1.0", url: URL(string: "https://example.com")!, sha256: "",
                                      protocolVersions: [ProtocolVersion(1), ProtocolVersion(2)])
        XCTAssertTrue(UpdateDecision.isCompatible(manifest, with: BuildInfo(version: "1.0.0", protocolVersions: [ProtocolVersion(2)])))
        XCTAssertFalse(UpdateDecision.isCompatible(manifest, with: BuildInfo(version: "1.0.0", protocolVersions: [ProtocolVersion(3)])))
        XCTAssertFalse(UpdateDecision.isCompatible(manifest, with: nil))
        var unknown = manifest
        unknown.protocolVersions = []
        XCTAssertFalse(UpdateDecision.isCompatible(unknown, with: BuildInfo(version: "1.0.0")))

        XCTAssertEqual(UpdateDecision.step(compatible: true, sessions: 4), .install)
        XCTAssertEqual(UpdateDecision.step(compatible: false, sessions: 0), .installStoppingIdleServer)
        XCTAssertEqual(UpdateDecision.step(compatible: false, sessions: 4), .confirmEndingTerminals)

        XCTAssertTrue(UpdateDecision.isOutdated(serverVersion: "1.0.0", appVersion: "1.1.0"))
        XCTAssertFalse(UpdateDecision.isOutdated(serverVersion: "1.2.0", appVersion: "1.1.0"))
        XCTAssertFalse(UpdateDecision.isOutdated(serverVersion: nil, appVersion: "1.1.0"))
        XCTAssertTrue(UpdateDecision.shouldReplaceServer(serverVersion: "1.0.0", appVersion: "1.1.0", sessions: 0))
        XCTAssertFalse(UpdateDecision.shouldReplaceServer(serverVersion: "1.0.0", appVersion: "1.1.0", sessions: 1))
        XCTAssertFalse(UpdateDecision.shouldReplaceServer(serverVersion: "1.1.0", appVersion: "1.1.0", sessions: 0))
        XCTAssertFalse(UpdateDecision.shouldReplaceServer(serverVersion: nil, appVersion: "1.1.0", sessions: 0))
    }

    private func chip(
        _ status: UpdaterStatus = .idle, notice: UpdateNotice? = nil, checking: Bool = false, showsDownload: Bool = true,
        available: String? = nil, ready: UpdateChip.Ready? = nil, outdatedServer: String? = nil, sessions: Int = 0
    ) -> UpdateChip? {
        UpdateChip.make(status: status, notice: notice, checking: checking, showsDownload: showsDownload,
                        available: available, ready: ready, outdatedServer: outdatedServer, sessions: sessions)
    }

    /// Only a button the person pressed after a warning that names the
    /// running terminals ends them.
    func testUpdateChipNeverEndsTerminalsWithoutConfirming() throws {
        let compatible = UpdateChip.Ready(version: "1.1.0", compatible: true)
        let incompatible = UpdateChip.Ready(version: "1.1.0", compatible: false)
        XCTAssertEqual(chip(ready: compatible, sessions: 3)?.button?.action, .update)
        XCTAssertEqual(chip(ready: incompatible, sessions: 0)?.button?.action, .update)
        XCTAssertEqual(chip(ready: incompatible, sessions: 2)?.button?.action, .update)

        let confirm = try XCTUnwrap(chip(.ready(version: "1.1.0"), notice: .confirmUpdate, ready: incompatible, sessions: 2))
        XCTAssertEqual(confirm.button?.action, .endTerminalsAndUpdate)
        XCTAssertEqual(confirm.tone, .warning)
        XCTAssertTrue(confirm.message.contains("2 running terminals"))
        // Terminals ended meanwhile: nothing is left to warn about.
        XCTAssertEqual(chip(.ready(version: "1.1.0"), notice: .confirmUpdate, ready: incompatible, sessions: 0)?.button?.title, "Restart")
        XCTAssertEqual(chip(.ready(version: "1.1.0"), notice: .confirmUpdate, ready: compatible, sessions: 2)?.button?.title, "Restart")

        let server = try XCTUnwrap(chip(outdatedServer: "1.0.0", sessions: 1))
        XCTAssertEqual(server.tone, .info)
        XCTAssertEqual(server.button?.action, .restartServer)
        XCTAssertEqual(chip(notice: .confirmServerRestart, outdatedServer: "1.0.0", sessions: 1)?.button?.action,
                       .endTerminalsAndRestartServer)
        XCTAssertNil(chip(notice: .confirmServerRestart, sessions: 1))

        let installing = try XCTUnwrap(chip(.installing(version: "1.1.0"), notice: .confirmUpdate, ready: incompatible, sessions: 2))
        XCTAssertNil(installing.button)
        XCTAssertNil(installing.dismissal)
    }

    /// Background checks stay quiet; checks the person asks for always answer.
    func testUpdateChipReportsChecksThePersonAskedFor() throws {
        XCTAssertNil(chip(.checking))
        XCTAssertNil(chip(.idle))
        let checking = try XCTUnwrap(chip(.checking, checking: true))
        XCTAssertEqual(checking.tone, .neutral)
        XCTAssertEqual(checking.icon, .spinner)
        XCTAssertNil(checking.dismissal)
        XCTAssertEqual(chip(notice: .upToDate(version: "1.0.0"))?.tone, .success)
        let available = try XCTUnwrap(chip(.available(version: "1.1.0"), available: "1.1.0"))
        XCTAssertEqual(available.button?.action, .download)
        XCTAssertEqual(available.dismissal, .available("1.1.0"))
        XCTAssertEqual(chip(notice: .checkFailed("You’re offline."))?.button?.action, .checkAgain)
        XCTAssertEqual(chip(notice: .downloadFailed(version: "1.1.0", reason: "x"))?.button?.action, .checkAgain)
        XCTAssertEqual(chip(notice: .unavailable("Debug builds don't update themselves."))?.tone, .warning)

        let downloading = try XCTUnwrap(chip(.downloading(version: "1.1.0", progress: 0.426)))
        XCTAssertEqual(downloading.message, "Downloading \(Release.appName) 1.1.0… 42%")
        XCTAssertEqual(downloading.icon, .progress(0.426))
        XCTAssertEqual(downloading.dismissal, .download("1.1.0"))
        XCTAssertEqual(chip(.downloading(version: "1.1.0", progress: nil))?.icon, .spinner)
        XCTAssertNil(chip(.downloading(version: "1.1.0", progress: 0.5), showsDownload: false))
        XCTAssertEqual(chip(.preparing(version: "1.1.0"))?.icon, .spinner)

        XCTAssertEqual(chip(notice: .updated(version: "1.1.0"))?.button?.action, .showChangelog)
        XCTAssertEqual(chip(notice: .updated(version: "1.1.0"))?.tone, .success)
        XCTAssertEqual(UpdateChip.sentence("the server answered 404"), "The server answered 404.")
        XCTAssertEqual(UpdateChip.sentence("You’re offline."), "You’re offline.")
    }

    func testErrorsAndManualChecksAreNotHiddenByUpdateOffers() {
        let ready = UpdateChip.Ready(version: "1.1.0", compatible: true)
        let failed = chip(.available(version: "1.2.0"), notice: .downloadFailed(version: "1.2.0", reason: "offline"),
                          available: "1.2.0", ready: ready, outdatedServer: "1.0.0")
        XCTAssertEqual(failed?.tone, .danger)
        XCTAssertEqual(failed?.button?.action, .download)
        XCTAssertEqual(chip(notice: .checkFailed("offline"), available: "1.2.0", ready: ready)?.tone, .danger)
        XCTAssertEqual(chip(.checking, checking: true, available: "1.2.0", ready: ready)?.message, "Checking for updates…")
        XCTAssertNil(chip(.checking, checking: true, ready: ready)?.button)
    }

    func testAppUpdateTakesPriorityOverAnOlderCompatibleServer() {
        let ready = UpdateChip.Ready(version: "1.1.0", compatible: true)
        XCTAssertEqual(chip(ready: ready, outdatedServer: "1.0.0", sessions: 2)?.button?.action, .update)
        XCTAssertEqual(chip(available: "1.2.0", outdatedServer: "1.0.0", sessions: 2)?.button?.action, .download)
        XCTAssertNil(chip(.downloading(version: "1.2.0", progress: 0.5), showsDownload: false,
                          ready: ready, outdatedServer: "1.0.0", sessions: 2))
        XCTAssertEqual(chip(.installed(version: "1.1.0"), ready: nil, outdatedServer: "1.0.0")?.button?.action, .update)
    }

    func testRestartWarningsIncludeAgentsEvenWithoutTerminals() {
        let confirmation = chip(notice: .confirmServerRestart, outdatedServer: "1.0.0", sessions: 0)
        XCTAssertEqual(confirmation?.button?.action, .endTerminalsAndRestartServer)
        XCTAssertTrue(confirmation?.message.contains("agents") == true)
    }

    /// Every sample in the debug preview still produces its chip.
    func testUpdateChipPreviewCoversEveryState() {
        XCTAssertEqual(UpdateChip.previews.count, 26)
        XCTAssertEqual(Set(UpdateChip.previews.map(\.message)).count, 26)
    }

    func testDownloadHoldAndRelaunchWhenIdleChipStates() throws {
        let lowData = try XCTUnwrap(UpdateChip.make(
            status: .available(version: "1.2.0"), notice: nil, checking: false, showsDownload: true,
            available: "1.2.0", downloadHold: .lowDataMode, ready: nil, outdatedServer: nil, sessions: 0))
        XCTAssertTrue(lowData.message.contains("Low Data Mode"))
        XCTAssertEqual(lowData.button?.title, "Download")
        XCTAssertEqual(lowData.button?.action, .download)

        let hotspot = try XCTUnwrap(UpdateChip.make(
            status: .available(version: "1.2.0"), notice: nil, checking: false, showsDownload: true,
            available: "1.2.0", downloadHold: .hotspot, ready: nil, outdatedServer: nil, sessions: 0))
        XCTAssertTrue(hotspot.message.contains("hotspot"))
        XCTAssertEqual(hotspot.button?.title, "Download")

        let idleReady = try XCTUnwrap(UpdateChip.make(
            status: .ready(version: "1.2.0"), notice: nil, checking: false, showsDownload: true,
            ready: .init(version: "1.2.0", compatible: true), relaunchWhenIdle: true, outdatedServer: nil, sessions: 2))
        XCTAssertTrue(idleReady.message.contains("while you’re away"))
        XCTAssertTrue(idleReady.message.contains("terminals and agents keep running"))
        XCTAssertEqual(idleReady.button?.title, "Restart Now")
        XCTAssertEqual(idleReady.button?.action, .update)
    }

    func testQuietRelaunchMarkerIsConsumedOnce() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-relaunch-\(UUID().uuidString)")
        XCTAssertNil(QuietRelaunchMarker.take(url))
        QuietRelaunchMarker.save(.background, to: url)
        XCTAssertEqual(QuietRelaunchMarker.take(url), .background)
        XCTAssertNil(QuietRelaunchMarker.take(url))
        try? Data("1".utf8).write(to: url)
        XCTAssertEqual(QuietRelaunchMarker.take(url), .hidden, "a marker from an older build means hidden")
        QuietRelaunchMarker.save(.hidden, to: url)
        XCTAssertNil(QuietRelaunchMarker.take(url, now: Date().addingTimeInterval(QuietRelaunchMarker.maximumAge)),
                     "a relaunch that never happened doesn't hide a launch the person started")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAutomaticInstallObstacles() {
        let hidden = AutomaticInstallEnvironment(isWindowVisible: false)
        XCTAssertEqual(AutomaticUpdateInstaller.obstacle(enabled: false, hasReadyUpdate: true, serverCompatible: true, environment: hidden), .automationOff)
        XCTAssertEqual(AutomaticUpdateInstaller.obstacle(enabled: true, hasReadyUpdate: false, serverCompatible: true, environment: hidden), .noUpdateReady)
        XCTAssertEqual(AutomaticUpdateInstaller.obstacle(enabled: true, hasReadyUpdate: true, serverCompatible: false, environment: hidden), .incompatibleServer)
        XCTAssertEqual(AutomaticUpdateInstaller.obstacle(enabled: true, hasReadyUpdate: true, serverCompatible: true,
                                                         environment: .init(isWindowVisible: false, hasFullScreenWindow: true)), .fullScreen)
        XCTAssertEqual(AutomaticUpdateInstaller.obstacle(enabled: true, hasReadyUpdate: true, serverCompatible: true,
                                                         environment: .init(isWindowVisible: false, hasModalOrSheet: true)), .modalPresented)
        XCTAssertEqual(AutomaticUpdateInstaller.obstacle(enabled: true, hasReadyUpdate: true, serverCompatible: true,
                                                         environment: .init(isWindowVisible: false, hasUnsavedEditors: true)), .unsavedWork)
        XCTAssertEqual(AutomaticUpdateInstaller.obstacle(enabled: true, hasReadyUpdate: true, serverCompatible: true,
                                                         environment: .init(isWindowVisible: true)), .windowVisible)
        XCTAssertNil(AutomaticUpdateInstaller.obstacle(enabled: true, hasReadyUpdate: true, serverCompatible: true, environment: hidden))
    }

    func testUpdateSettingsDecodesMissingAndUnknownKeys() throws {
        let empty = try Settings.decode(Data("{}".utf8))
        XCTAssertTrue(empty.updates.automaticDownloads)
        XCTAssertTrue(empty.updates.automaticInstall, "updates install by themselves unless turned off")
        XCTAssertTrue(empty.updates.automaticServerRestart)
        let custom = try Settings.decode(Data(#"{"updates":{"automaticDownloads":false,"automaticInstall":true,"futureKey":1}}"#.utf8))
        XCTAssertFalse(custom.updates.automaticDownloads)
        XCTAssertTrue(custom.updates.automaticInstall)
    }

    func testUpdatedMarkerAnnouncesOnlyTheInstalledBuildOnce() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("updated-to-\(UUID().uuidString)")
        UpdatedMarker.save("1.1.0", to: url)
        XCTAssertNil(UpdatedMarker.take(url, current: "1.0.0"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        UpdatedMarker.save("1.1.0", to: url)
        XCTAssertEqual(UpdatedMarker.take(url, current: "1.1.0"), "1.1.0")
        XCTAssertNil(UpdatedMarker.take(url, current: "1.1.0"))
    }

    /// Older builds require `scheduled`; this build writes it and reads records without it.
    func testPendingUpdateRecordStaysReadableByOlderBuilds() throws {
        let manifest = UpdateManifest(version: "1.1.0", url: URL(string: "https://example.com/Tab.zip")!, sha256: "")
        let data = try JSONEncoder().encode(PendingUpdateRecord.Stored(manifest: manifest, staging: "/tmp/x", scheduled: false))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["scheduled"] as? Bool, false)
        let withoutScheduled = try JSONSerialization.data(withJSONObject: object.filter { $0.key != "scheduled" })
        XCTAssertNoThrow(try JSONDecoder().decode(PendingUpdateRecord.Stored.self, from: withoutScheduled))
    }

    func testDownloadVerificationRejectsChecksumAndSizeMismatches() throws {
        let folder = try temporaryFolder()
        let file = folder.appendingPathComponent("update.zip")
        let contents = Data("signed app".utf8)
        try contents.write(to: file)
        let hash = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        XCTAssertNoThrow(try UpdateDownloader.verify(file, sha256: hash.uppercased(), size: Int64(contents.count)))
        XCTAssertNoThrow(try UpdateDownloader.verify(file, sha256: hash, size: nil))
        XCTAssertThrowsError(try UpdateDownloader.verify(file, sha256: String(repeating: "0", count: 64), size: Int64(contents.count))) { error in
            XCTAssertEqual(error as? UpdateError, .checksumMismatch)
        }
        XCTAssertThrowsError(try UpdateDownloader.verify(file, sha256: hash, size: Int64(contents.count) + 1)) { error in
            XCTAssertEqual(error as? UpdateError, .sizeMismatch)
        }
    }

    func testReplacementKeepsTheOldBundleAndRollsBackOnFailure() throws {
        let folder = try temporaryFolder()
        let current = folder.appendingPathComponent("Tab.app")
        let next = folder.appendingPathComponent("next.app")
        let backup = folder.appendingPathComponent("previous.app")
        for (bundle, version) in [(current, "old"), (next, "new")] {
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            try Data(version.utf8).write(to: bundle.appendingPathComponent("tabd"))
        }
        struct RelaunchFailed: Error {}
        XCTAssertThrowsError(try BundleReplacement.replace(current: current, next: next, backup: backup) { throw RelaunchFailed() })
        XCTAssertEqual(try String(contentsOf: current.appendingPathComponent("tabd"), encoding: .utf8), "old")
        XCTAssertEqual(try String(contentsOf: next.appendingPathComponent("tabd"), encoding: .utf8), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))

        XCTAssertThrowsError(try BundleReplacement.replace(current: current, next: folder.appendingPathComponent("missing.app"), backup: backup))
        XCTAssertEqual(try String(contentsOf: current.appendingPathComponent("tabd"), encoding: .utf8), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))

        try BundleReplacement.replace(current: current, next: next, backup: backup)
        XCTAssertEqual(try String(contentsOf: current.appendingPathComponent("tabd"), encoding: .utf8), "new")
        XCTAssertEqual(try String(contentsOf: backup.appendingPathComponent("tabd"), encoding: .utf8), "old")
    }

    func testReplacementRefusesToOverwriteAnExistingBackup() throws {
        let root = try temporaryFolder()
        let current = root.appendingPathComponent("current.app")
        let next = root.appendingPathComponent("next.app")
        let backup = root.appendingPathComponent("previous.app")
        for (path, text) in [(current, "current"), (next, "next"), (backup, "previous")] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: path.appendingPathComponent("marker"))
        }
        XCTAssertThrowsError(try BundleReplacement.replace(current: current, next: next, backup: backup))
        for (path, text) in [(current, "current"), (next, "next"), (backup, "previous")] {
            XCTAssertEqual(try String(contentsOf: path.appendingPathComponent("marker"), encoding: .utf8), text)
        }
    }

    func testInstallationsThisAccountCannotChangeAreRefusedBeforeDownloading() throws {
        let root = try temporaryFolder()
        let current = root.appendingPathComponent("Tab.app")
        let staging = root.appendingPathComponent(".tab-update-test")
        let next = staging.appendingPathComponent("Tab.app")
        for folder in [current, next] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        XCTAssertTrue(Installation.canReplace(current))
        // An app an administrator installed: its folder, or the bundle itself,
        // is read-only to this account, and the swap fails exactly then.
        for locked in [root, current] {
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
            XCTAssertFalse(Installation.canReplace(current), locked.lastPathComponent)
            XCTAssertThrowsError(try BundleReplacement.replace(
                current: current, next: next, backup: staging.appendingPathComponent("previous.app")))
            XCTAssertTrue(FileManager.default.fileExists(atPath: current.path))
        }
    }

    func testCleanupPreservesAnotherProfilesStagedDownload() throws {
        let root = try temporaryFolder()
        let installation = Installation(bundle: root.appendingPathComponent("Tab.app"), team: "TESTTEAM00")
        let staging = root.appendingPathComponent(".tab-update-another-profile")
        let candidate = staging.appendingPathComponent("Tab.app")
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        installation.cleanUp()
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidate.path))
    }

    func testCleanupRemovesDownloadsNothingClaimsAndKeepsOtherProfiles() throws {
        let root = try temporaryFolder()
        let profile = root.appendingPathComponent("profile").path
        let otherProfile = root.appendingPathComponent("other-profile")
        try FileManager.default.createDirectory(at: otherProfile, withIntermediateDirectories: true)
        let installation = Installation(bundle: root.appendingPathComponent("Tab.app"), team: "TESTTEAM00", owner: profile)
        func stage(_ name: String, owner: String?, created: Date = Date(), app: Bool = true) throws -> URL {
            let staging = root.appendingPathComponent(".tab-update-" + name)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            if app { try FileManager.default.createDirectory(at: staging.appendingPathComponent("Tab.app"), withIntermediateDirectories: true) }
            StagingStamp(profile: owner, created: created).save(in: staging)
            return staging
        }
        let pending = try stage("pending", owner: profile)
        let orphan = try stage("orphan", owner: profile)
        let partial = try stage("partial", owner: nil, app: false)
        let another = try stage("another", owner: otherProfile.path)
        let removedProfile = try stage("removed-profile", owner: root.appendingPathComponent("gone").path)
        let abandoned = try stage("abandoned", owner: otherProfile.path, created: Date().addingTimeInterval(-Installation.abandonedStagingAge))
        installation.cleanUp(keeping: pending)
        let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        XCTAssertTrue(exists(pending))
        XCTAssertTrue(exists(another), "another profile's download waits for that profile")
        XCTAssertFalse(exists(orphan), "this profile's download no record claims")
        XCTAssertFalse(exists(partial), "an extraction cut short")
        XCTAssertFalse(exists(removedProfile))
        XCTAssertFalse(exists(abandoned))
    }

    func testRelaunchHelperOpensTheAppOnlyOnceThisProcessIsGone() throws {
        let root = try temporaryFolder()
        let opened = root.appendingPathComponent("opened")
        let opener = root.appendingPathComponent("open")
        try "#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(opened.path)'\n".write(to: opener, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: opener.path)
        let bundle = root.appendingPathComponent("Tab.app")
        // A process that already exited stands in for this one.
        let gone = Process()
        gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        let descriptor = try XCTUnwrap(RelaunchHelper.schedule(bundle, .quietly(.hidden), after: gone.processIdentifier, opener: opener.path))
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: opened.path), "it waits while this process lives")
        RelaunchHelper.release(descriptor)
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: opened.path) { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(try String(contentsOf: opened, encoding: .utf8), "-g\n-j\n-a\n\(bundle.path)\n")
        XCTAssertNil(try RelaunchHelper.schedule(bundle, .none))
    }

    func testUpdatesMustBeDeveloperIDSignedAndNotarized() {
        let requirement = CodeSignature.developerID(team: "ABCDE12345")
        XCTAssertTrue(CodeSignature.compiles(requirement))
        XCTAssertTrue(CodeSignature.compiles(requirement + " and identifier \"\(Release.bundleIdentifier)\""))
        XCTAssertTrue(requirement.contains("notarized"))
        XCTAssertTrue(requirement.contains("1.2.840.113635.100.6.2.6"), "a Developer ID intermediate, not a development certificate")
    }

    func testCleanupKeepsBundlesWhoseServerStillRuns() throws {
        try assertCleanupKeepsRunningBundle(named: "previous.app")
        try assertCleanupKeepsRunningBundle(named: "Tab.app")
    }

    private func assertCleanupKeepsRunningBundle(named name: String) throws {
        let folder = try temporaryFolder()
        let installation = Installation(bundle: folder.appendingPathComponent("Tab.app"), team: "TESTTEAM00")
        let busy = folder.appendingPathComponent(".tab-update-busy/" + name)
        let idle = folder.appendingPathComponent(".tab-update-idle/previous.app")
        let kept = folder.appendingPathComponent(".tab-update-pending")
        for path in [installation.bundle, busy.deletingLastPathComponent(), idle, kept] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        }
        let server = installation.bundle.appendingPathComponent("Contents/MacOS/sleeper")
        try FileManager.default.createDirectory(at: server.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: server)
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", server.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        let process = Process()
        process.executableURL = server
        process.arguments = ["30"]
        try process.run()
        defer { process.terminate() }
        Thread.sleep(forTimeInterval: 0.2)
        try FileManager.default.moveItem(at: installation.bundle, to: busy)
        try FileManager.default.createDirectory(at: installation.bundle, withIntermediateDirectories: true)

        installation.cleanUp(keeping: kept)
        XCTAssertTrue(FileManager.default.fileExists(atPath: busy.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: idle.deletingLastPathComponent().path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tab-updater-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.resolvingSymlinksInPath()
    }
}
