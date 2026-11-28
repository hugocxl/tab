import XCTest
import TabCore
@testable import TabClient

final class DesktopSessionTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/tab-session-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    /// Outside the desktop session, such as over ssh, nothing starts the server:
    /// it waits for one, then says to open Tab, and never spawns the program.
    func testOutsideTheDesktopNeverStartsTheServer() throws {
        let marker = root.appendingPathComponent("started")
        let program = root.appendingPathComponent("fake-tabd")
        try "#!/bin/sh\ntouch '\(marker.path)'\n".write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)

        var server = LocalServer(dirs: TabDirs(root: root), executable: program)
        server.canLaunch = false
        server.startTimeout = 0.3
        XCTAssertThrowsError(try server.listeningStream()) { error in
            XCTAssertEqual(error as? LocalServerError, .needsDesktop)
        }
        XCTAssertThrowsError(try server.launch()) { error in
            XCTAssertEqual(error as? LocalServerError, .needsDesktop)
        }
        usleep(200_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testTheOverrideAllowsAnySession() {
        XCTAssertTrue(DesktopSession.canStartServer(environment: [DesktopSession.anySessionVariable: "1"]))
    }

    /// Tests run from a login at the screen, which reaches the window server.
    func testThisSessionHasGraphicAccess() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["SSH_CONNECTION"] == nil, environment["CI"] == nil else {
            throw XCTSkip("not a login at the screen")
        }
        XCTAssertTrue(DesktopSession.hasGraphicAccess())
    }
}
