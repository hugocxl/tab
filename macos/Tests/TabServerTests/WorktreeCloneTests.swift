import Foundation
import TabCore
import TabProtocol
import XCTest
@testable import TabServer

final class WorktreeCloneTests: XCTestCase {
    func testCloneEntriesMustStayInsideTheProject() throws {
        let config = try TabConfig.parse(Data(#"{"worktrees": {"clone": ["node_modules", "./.env", "apps/web/.next/", "node_modules"]}}"#.utf8),
                                         project: true)
        XCTAssertEqual(config.worktrees.clone, ["node_modules", ".env", "apps/web/.next"])
        for bad in [#"["../secrets"]"#, #"["/etc"]"#, #"["~/.ssh"]"#, #"["a/../../b"]"#, #"[" "]"#] {
            XCTAssertThrowsError(try TabConfig.parse(Data(#"{"worktrees": {"clone": \#(bad)}}"#.utf8), project: true), bad)
        }
        let merged = TabConfig.merge(user: TabConfig(worktrees: .init(clone: ["node_modules"])),
                                     project: TabConfig(worktrees: .init(clone: [".env", "node_modules"])))
        XCTAssertEqual(merged.worktreeClones, ["node_modules", ".env"])
    }

    func testClonesCopyFoldersAndFilesButNeverOverwriteOrFollowLinksOut() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tab-clone-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let project = root + "/project", worktree = root + "/worktree", outside = root + "/outside"
        for folder in [project + "/node_modules/left-pad", worktree, outside] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try "module.exports = 1".write(toFile: project + "/node_modules/left-pad/index.js", atomically: true, encoding: .utf8)
        try "SECRET=project".write(toFile: project + "/.env", atomically: true, encoding: .utf8)
        try "SECRET=worktree".write(toFile: worktree + "/.env", atomically: true, encoding: .utf8)
        try "private".write(toFile: outside + "/key", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: project + "/linked", withDestinationPath: outside)

        let failed = GitService.clone(["node_modules", ".env", "missing", "linked/key"], from: project, into: worktree)

        XCTAssertEqual(try String(contentsOfFile: worktree + "/node_modules/left-pad/index.js", encoding: .utf8), "module.exports = 1")
        XCTAssertEqual(try String(contentsOfFile: worktree + "/.env", encoding: .utf8), "SECRET=worktree", "an existing file stays")
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree + "/missing"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree + "/linked/key"), "a link out of the project isn't followed")
        XCTAssertEqual(failed, ["linked/key"])
    }
}
