import Foundation
import XCTest
@testable import TabSimulators

/// What clients name never reaches simctl, adb or the emulator as an option,
/// a local file or another app's data.
final class SimulatorArgumentValidationTests: XCTestCase {
    func testUDIDsMustBeUUIDs() throws {
        XCTAssertEqual(try SimulatorArguments.udid("0C1E7C2A-6E0B-4D5A-9C66-1F2E3D4C5B6A"), "0C1E7C2A-6E0B-4D5A-9C66-1F2E3D4C5B6A")
        for bad in ["", "--set", "booted", "all", "0C1E7C2A 6E0B"] {
            XCTAssertThrowsError(try SimulatorArguments.udid(bad), bad)
        }
    }

    func testBundleIdentifiersRefuseOptionsAndOddCharacters() throws {
        XCTAssertNoThrow(try SimulatorArguments.bundleID("com.example.App-Dev_2"))
        for bad in ["", "-com.example", "--console", "com.example app", "com/example", "com.example\n"] {
            XCTAssertThrowsError(try SimulatorArguments.bundleID(bad), bad)
        }
    }

    func testAndroidPackagesAreStrictJavaNames() throws {
        XCTAssertNoThrow(try SimulatorArguments.androidPackage("com.example.app_2"))
        for bad in ["", "app", "-p.x", "com..example", "com.1example", "com.example;reboot", "com.example'x", ".com.x", "com.x."] {
            XCTAssertThrowsError(try SimulatorArguments.androidPackage(bad), bad)
        }
    }

    func testAVDNamesRefuseOptions() throws {
        XCTAssertNoThrow(try SimulatorArguments.avdName("Pixel_8_API_35"))
        for bad in ["", "-wipe-data", "Pixel 8", "../x"] {
            XCTAssertThrowsError(try SimulatorArguments.avdName(bad), bad)
        }
    }

    func testPathsCantReadAsOptions() throws {
        XCTAssertEqual(try SimulatorArguments.path("/tmp/App.app"), "/tmp/App.app")
        XCTAssertEqual(try SimulatorArguments.path("~/App.apk"), NSHomeDirectory() + "/App.apk")
        for bad in ["", "-r", "--help", "/tmp/a\nb"] {
            XCTAssertThrowsError(try SimulatorArguments.path(bad), bad)
        }
    }

    func testURLsNeedASafeScheme() throws {
        for good in ["https://example.com", "myapp://open?x=1", "tel:123"] {
            XCTAssertNoThrow(try SimulatorArguments.url(good), good)
        }
        for bad in ["", "-d", "--user 0", "example.com", "file:///etc/passwd", "FILE:///etc/passwd",
                    "content://com.android.contacts/contacts", "intent://scan/#Intent;scheme=zxing;end",
                    "https://example.com\n--ei"] {
            XCTAssertThrowsError(try SimulatorArguments.url(bad), bad)
        }
    }

    func testTheDeveloperFolderMustBeAbsoluteHoldSimctlAndIsResolved() throws {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dev-\(UUID().uuidString.prefix(8))")
        defer { try? fm.removeItem(at: base) }
        let developer = base.appendingPathComponent("Xcode.app/Contents/Developer")
        try fm.createDirectory(at: developer.appendingPathComponent("usr/bin"), withIntermediateDirectories: true)
        let simctl = developer.appendingPathComponent("usr/bin/simctl")
        try Data("#!/bin/sh\n".utf8).write(to: simctl)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: simctl.path)
        let link = base.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: developer)
        let empty = base.appendingPathComponent("empty")
        try fm.createDirectory(at: empty, withIntermediateDirectories: true)

        let canonical = try XCTUnwrap(IOSSimulatorControl.canonicalDeveloperDirectory(link.path))
        XCTAssertEqual(canonical, try XCTUnwrap(IOSSimulatorControl.canonicalDeveloperDirectory(developer.path)))
        XCTAssertFalse(canonical.hasSuffix("/link"), "links are resolved before frameworks load from it")
        XCTAssertNil(IOSSimulatorControl.canonicalDeveloperDirectory("Xcode.app/Contents/Developer"), "relative")
        XCTAssertNil(IOSSimulatorControl.canonicalDeveloperDirectory(empty.path), "no simctl")
        XCTAssertNil(IOSSimulatorControl.canonicalDeveloperDirectory(base.appendingPathComponent("missing").path))
    }

    func testFrameworksLoadOnlyFromInsideTheirFolder() throws {
        XCTAssertNil(IOSSimulatorBridge.framework("/bin/sh", within: ["/Library/Developer/"]))
        XCTAssertEqual(IOSSimulatorBridge.framework("/bin/../bin/sh", within: ["/bin/"]), "/bin/sh")
    }

    func testOversizedOrOverflowingFramesAreRefused() {
        func frame(width: UInt64, height: UInt64) -> Data {
            var format = ProtobufWriter()
            format.varint(3, width)
            format.varint(4, height)
            var image = ProtobufWriter()
            image.message(1, format)
            var message = image.data
            message.append(Data([0x22, 4, 0, 0, 0, 0]))
            return message
        }
        XCTAssertNil(AndroidFrame(frame(width: 1 << 62, height: 4)), "width * height * 4 would overflow")
        XCTAssertNil(AndroidFrame(frame(width: 16_385, height: 1)))
        XCTAssertNotNil(AndroidFrame(frame(width: 1, height: 1)))
    }
}
