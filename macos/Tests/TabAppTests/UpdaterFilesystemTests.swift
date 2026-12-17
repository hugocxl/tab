import Darwin
import XCTest
import TabCore
@testable import TabApp

/// Updates and the command line link stage files in folders others mustn't
/// reach into, and never swap out something put in the app's place.
final class UpdaterFilesystemTests: XCTestCase {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tab-upd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func writeApp(at app: URL, identifier: String = Release.bundleIdentifier) throws {
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": identifier], format: .xml, options: 0)
        try plist.write(to: app.appendingPathComponent("Contents/Info.plist"))
    }

    func testInstalledAppMustBeARealFolderNotALink() throws {
        let root = try makeRoot()
        let real = root.appendingPathComponent("Tab.app", isDirectory: true)
        try writeApp(at: real)
        XCTAssertNoThrow(try Installation(bundle: real, team: "TESTTEAM00").checkInstalledApp())

        // A link at the installed path, even to a genuine copy, is refused.
        let elsewhere = root.appendingPathComponent("elsewhere/Tab.app", isDirectory: true)
        try writeApp(at: elsewhere)
        let linked = root.appendingPathComponent("Linked.app", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try Installation(bundle: linked, team: "TESTTEAM00").checkInstalledApp())

        let other = root.appendingPathComponent("Other.app", isDirectory: true)
        try writeApp(at: other, identifier: "com.example.other")
        XCTAssertThrowsError(try Installation(bundle: other, team: "TESTTEAM00").checkInstalledApp())
        XCTAssertThrowsError(try Installation(bundle: root.appendingPathComponent("Missing.app"), team: "TESTTEAM00").checkInstalledApp())
    }

    func testStagingFoldersAreOwnerOnlyWhateverTheUmask() throws {
        let root = try makeRoot()
        let previous = umask(0)
        defer { umask(previous) }
        for (name, intermediates) in [("single", false), ("nested/deeper", true)] {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try Installation.makePrivateFolder(folder, intermediates: intermediates)
            var info = stat()
            XCTAssertEqual(lstat(folder.path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o777, 0o700, name)
        }
        XCTAssertEqual(Installation.privateFolderPermissions, 0o700)
    }
}
