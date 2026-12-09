import XCTest
import TabCore
@testable import TabApp
@testable import TabSnapshotPlugin

@MainActor
final class SnapshotPluginTests: XCTestCase {
    func testConfigPersistsInSettingsAndToleratesUnknownValues() throws {
        let dirs = try ModelFixtures.profile()
        addTeardownBlock { try? FileManager.default.removeItem(at: dirs.root) }

        var settings = Settings()
        settings.plugins.markInstalled(.snapshot)
        let config = SnapshotConfig(
            trigger: .shortcut, shortcut: try KeyChord("ctrl-alt-cmd-s"),
            destination: .temporary, clipboard: .image, playsSound: false, showsPreview: false
        )
        try settings.plugins.encodeConfig(config, for: .snapshot)
        try settings.savePlugins(to: dirs.settings)

        let reloaded = try Settings.load(dirs.settings)
        XCTAssertEqual(reloaded.plugins.installed, [.snapshot])
        XCTAssertEqual(SnapshotConfig.current(in: reloaded), config)

        // A newer or hand-edited file: unknown keys, an unknown choice and a bad chord.
        let edited = Data(#"""
        {"plugins":{"installed":["snapshot"],"config":{"snapshot":
          {"trigger":"tripleTap","shortcut":"not a chord","destination":"temporary","future":[1,{"a":null}]}}}}
        """#.utf8)
        let decoded = SnapshotConfig.current(in: try Settings.decode(edited))
        XCTAssertEqual(decoded.trigger, .commandKeys)
        XCTAssertNil(decoded.shortcut)
        XCTAssertEqual(decoded.destination, .temporary)
        XCTAssertEqual(decoded.clipboard, .path)
        XCTAssertTrue(decoded.playsSound)

        // Older files have no config at all.
        XCTAssertEqual(SnapshotConfig.current(in: Settings()), SnapshotConfig())
    }

    func testOtherPluginsConfigSurvivesSavingSnapshotConfig() throws {
        var plugins = PluginSettings()
        plugins.config["other"] = .object(["keep": .array([.int(1), .string("x"), .bool(true), .null])])
        try plugins.encodeConfig(SnapshotConfig(), for: .snapshot)
        let data = try JSONEncoder().encode(plugins)
        let decoded = try JSONDecoder().decode(PluginSettings.self, from: data)
        XCTAssertEqual(decoded.config["other"], plugins.config["other"])
        XCTAssertNotNil(decoded.decodeConfig(SnapshotConfig.self, for: .snapshot))
    }

    func testExpiredCaptureCleanupOnlyRemovesOldSnapshotPNGs() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("qs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let now = Date()
        let old = now.addingTimeInterval(-25 * 60 * 60)
        func make(_ name: String, modified: Date) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try Data("x".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            return url
        }
        let expired = try make("Snapshot-old.png", modified: old)
        let fresh = try make("Snapshot-new.png", modified: now)
        let foreign = try make("Notes.png", modified: old)
        let otherType = try make("Snapshot-old.txt", modified: old)
        let link = folder.appendingPathComponent("Snapshot-link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: foreign)

        try SnapshotCapture.removeExpiredCaptures(in: folder, now: now)

        let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        XCTAssertFalse(exists(expired))
        XCTAssertTrue(exists(fresh))
        XCTAssertTrue(exists(foreign))
        XCTAssertTrue(exists(otherType))
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path))
    }

    func testCommandChordFiresOncePerPressAndIgnoresOtherModifiers() {
        var detector = CommandChordDetector()
        XCTAssertFalse(detector.update(leftDown: true, rightDown: false, otherModifierDown: false))
        XCTAssertTrue(detector.update(leftDown: true, rightDown: true, otherModifierDown: false))
        XCTAssertFalse(detector.update(leftDown: true, rightDown: true, otherModifierDown: false), "Holding must not repeat")
        XCTAssertFalse(detector.update(leftDown: false, rightDown: false, otherModifierDown: false))

        // Shift held during the chord, or ⌘ used to type a key, cancels it until release.
        XCTAssertFalse(detector.update(leftDown: true, rightDown: false, otherModifierDown: true))
        XCTAssertFalse(detector.update(leftDown: true, rightDown: true, otherModifierDown: false))
        _ = detector.update(leftDown: false, rightDown: false, otherModifierDown: false)
        _ = detector.update(leftDown: true, rightDown: false, otherModifierDown: false)
        detector.cancel()
        XCTAssertFalse(detector.update(leftDown: true, rightDown: true, otherModifierDown: false))

        // Keys already held when the listener reconnects don't count as a press.
        detector.resynchronize(leftDown: true, rightDown: true)
        XCTAssertFalse(detector.update(leftDown: true, rightDown: true, otherModifierDown: false))
    }

    func testShortcutRulesRejectTypingKeysAndTabShortcuts() throws {
        let keymap = Keymap()
        XCTAssertNotNil(SnapshotShortcutRules.problem(with: try KeyChord("shift-s"), keymap: keymap))
        XCTAssertNotNil(SnapshotShortcutRules.problem(with: try KeyChord("s"), keymap: keymap))
        XCTAssertNotNil(SnapshotShortcutRules.problem(with: try KeyChord("fn-cmd-s"), keymap: keymap))
        let taken = try XCTUnwrap(keymap.chord(.newTab))
        XCTAssertNotNil(SnapshotShortcutRules.problem(with: taken, keymap: keymap))
        XCTAssertNil(SnapshotShortcutRules.problem(with: try KeyChord("ctrl-alt-cmd-s"), keymap: keymap))
        XCTAssertNil(SnapshotShortcutRules.problem(with: try KeyChord("ctrl-alt-cmd-f5"), keymap: keymap))
    }

    func testActivationRegistersConfigurationPageAndUninstallRemovesIt() throws {
        let dirs = try ModelFixtures.profile()
        let model = AppModel(dirs: dirs, theme: AppTheme(systemIsDark: true)) { _, _ in nil }
        addTeardownBlock { try? FileManager.default.removeItem(at: dirs.root) }
        XCTAssertFalse(model.plugins.hasSettingsView(for: .snapshot))

        let plugin = SnapshotPlugin()
        model.plugins.activate(plugin: plugin)
        XCTAssertTrue(model.plugins.hasSettingsView(for: .snapshot))
        XCTAssertTrue(model.rightSidebarPanels.isEmpty, "Snapshot adds no sidebar panel")

        // A settings change reaches the plugin without reloading it.
        var settings = model.settings
        let config = SnapshotConfig(trigger: .shortcut, shortcut: nil, destination: .temporary)
        try settings.plugins.encodeConfig(config, for: .snapshot)
        model.apply(settings: settings)
        XCTAssertEqual(plugin.config, config)
        XCTAssertEqual(plugin.status.trigger, .unavailable("Record a shortcut"))

        model.plugins.deactivate(.snapshot)
        XCTAssertFalse(model.plugins.hasSettingsView(for: .snapshot))
    }
}
