import Darwin
import Foundation
import XCTest
@testable import TabCore

/// The profile folder and the folders of Tab's sockets are this user's alone: a link,
/// a file or a folder others may write to is never used for them.
final class OwnedFolderTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        var template = Array("/tmp/tabownXXXXXX".utf8CString)
        guard let path = mkdtemp(&template) else { throw POSIXError(.EIO) }
        base = URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    private func mode(_ url: URL) -> mode_t {
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        return info.st_mode & 0o777
    }

    func testAMissingFolderIsMadePrivate() throws {
        let folder = base.appendingPathComponent("profile")
        try TabDirs.ownFolder(folder)
        XCTAssertEqual(mode(folder), 0o700)
        // Already there: checked again, unchanged.
        try TabDirs.ownFolder(folder)
    }

    func testALaxFolderIsTightened() throws {
        let folder = base.appendingPathComponent("lax")
        XCTAssertEqual(mkdir(folder.path, 0o777), 0)
        XCTAssertEqual(chmod(folder.path, 0o777), 0)
        try TabDirs.ownFolder(folder)
        XCTAssertEqual(mode(folder), 0o700)
    }

    func testLinksAndFilesAreRefused() throws {
        let real = base.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        XCTAssertThrowsError(try TabDirs.ownFolder(link)) { error in
            guard case DirsError.notPrivate = error else { return XCTFail("\(error)") }
        }
        let file = base.appendingPathComponent("file")
        try Data().write(to: file)
        XCTAssertThrowsError(try TabDirs.ownFolder(file))
        // Another user's folder: root owns /usr.
        XCTAssertThrowsError(try TabDirs.ownFolder(URL(fileURLWithPath: "/usr")))
    }

    func testTheProfileFolderIsChecked() throws {
        let profile = base.appendingPathComponent("Tab Dev")
        let dirs = try TabDirs.profile(environment: ["TAB_DIR": profile.path])
        XCTAssertEqual(dirs.root.path, profile.path)
        XCTAssertEqual(mode(profile), 0o700)

        let real = base.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let planted = base.appendingPathComponent("planted")
        try FileManager.default.createSymbolicLink(at: planted, withDestinationURL: real)
        XCTAssertThrowsError(try TabDirs.profile(environment: ["TAB_DIR": planted.path]))
    }

    func testSocketsAreMadePrivateOrFail() throws {
        let path = base.appendingPathComponent("s").path
        let descriptor = open(path, O_CREAT | O_WRONLY, 0o666)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        close(descriptor)
        XCTAssertEqual(chmod(path, 0o666), 0)
        try TabDirs.ownSocket(path)
        XCTAssertEqual(mode(URL(fileURLWithPath: path)), 0o600)
        XCTAssertThrowsError(try TabDirs.ownSocket(base.appendingPathComponent("missing").path), "a failed chmod is an error")
    }
}
