import Foundation
import TabProtocol
import XCTest
@testable import TabServer

/// Folders were called projects before they were called repositories, and the files the
/// server keeps still say so: a file from any version must load.
final class SavedNamesTests: XCTestCase {
    private var root: URL!
    private let home = "01000000-0000-4000-8000-000000000001"
    private let worktree = "02000000-0000-4000-8000-000000000002"
    private let parent = "03000000-0000-4000-8000-000000000003"
    private let session = "04000000-0000-4000-8000-000000000004"

    override func setUpWithError() throws {
        root = try makeShortTemporaryFolder()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    /// `catalog.json` and `tabs.json` with `key` for a repository and `keys` for several.
    private func write(key: String, keys: String) throws {
        let path = root.path
        let catalog = """
        {"version":1,"server":"05000000-0000-4000-8000-000000000005","home":"\(home)","revision":7,
         "\(keys)":[{"directory":"\(path)","home":true,"id":"\(home)","name":"Home"},
                     {"directory":"\(path)/app","home":false,"id":"\(parent)","name":"app"},
                     {"directory":"\(path)/app-fix","home":false,"id":"\(worktree)","kind":"worktree","name":"fix","parentId":"\(parent)"}],
         "sessions":[{"endedAt":1796735197,"info":{"directory":"\(path)/app","id":"\(session)","\(key)":"\(parent)"},"status":"ended"}],
         "receipts":[{"mutation":{"\(key)":"\(worktree)","type":"delete"},"operation":"06000000-0000-4000-8000-000000000006","revision":4}],
         "creations":[{"info":{"directory":"\(path)/app","id":"\(session)","\(key)":"\(parent)"},"operation":"07000000-0000-4000-8000-000000000007"}]}
        """
        let tabs = """
        {"version":1,"revision":3,"\(keys)":[{"\(key)":"\(parent)","tabs":[]}],"receipts":[]}
        """
        try Data(catalog.utf8).write(to: root.appendingPathComponent("catalog.json"))
        try Data(tabs.utf8).write(to: root.appendingPathComponent("tabs.json"))
    }

    private func assertLoads(_ message: String) throws {
        let catalog = try Catalog(directory: root, homeDirectory: root.path, hasSavedScreen: { _ in true })
        XCTAssertEqual(catalog.homeId.description.lowercased(), home, message)
        XCTAssertEqual(try catalog.repository(RepositoryId(parent)!).name, "app", message)
        XCTAssertEqual(try catalog.repository(RepositoryId(worktree)!).kind, .worktree, message)
        XCTAssertNoThrow(try TabStore(directory: root, home: catalog.homeId, isKnownRepository: { _ in true },
                                      isLive: { _ in true }), message)
    }

    func testFilesFromBeforeTheRenameLoad() throws {
        try write(key: "project", keys: "projects")
        try assertLoads("files saved by 0.199 and earlier")
    }

    func testFilesFromTheVersionsThatRenamedThemLoad() throws {
        try write(key: "repository", keys: "repositories")
        try assertLoads("files saved by 0.200 to 0.204")
    }

    func testFilesAreSavedUnderTheNamesOlderVersionsRead() throws {
        try write(key: "project", keys: "projects")
        try assertLoads("opening saves the catalog again")
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("catalog.json"))) as? [String: Any]
        XCTAssertEqual((saved?["projects"] as? [Any])?.count, 3)
        XCTAssertNil(saved?["repositories"])
    }
}
