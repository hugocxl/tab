import Foundation
import TabCore
import TabProtocol
import XCTest
@testable import TabServer

/// The project folder on disk: agents edit it directly, and the store must hear those edits
/// and read them back as valid settings.
final class ProjectStoreTests: XCTestCase {
    func testAnAgentsMemoryEditRightAfterASettingsChangeIsHeard() throws {
        let store = try makeStore()
        let project = RepositoryId()
        let revisions = LockedBox<[UInt64]>([])
        store.onChange = { revision in revisions.set(revisions.get() + [revision]) }
        try store.create(ProjectConfig(project: project, name: "Live", instructions: "Rule v1"))
        // The watcher arms its paths asynchronously.
        Thread.sleep(forTimeInterval: 0.3)

        _ = try store.update(project) { $0.instructions = "Rule v2" }
        let afterUpdate = store.revision
        // An agent writes MEMORY.md straight away, inside the window the store's own write covers.
        try Data("Agent fact\n".utf8).write(to: store.folder(project).appendingPathComponent(ProjectFile.mainMemory))

        let deadline = Date().addingTimeInterval(5)
        while store.revision <= afterUpdate, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertGreaterThan(store.revision, afterUpdate, "the agent's edit raises the revision")
        XCTAssertTrue(revisions.get().contains { $0 > afterUpdate }, "and is reported to clients")
        XCTAssertEqual(try store.snapshot(project).memory, "Agent fact\n")
    }

    func testAnOversizedInstructionsFileIsCutToFitTheSettings() throws {
        let store = try makeStore()
        let project = RepositoryId()
        try store.create(ProjectConfig(project: project, name: "Big"))
        let file = store.folder(project).appendingPathComponent(ProjectStore.instructionsName)

        // Past the limit, with a four-byte scalar straddling the cut.
        try Data(("a" + String(repeating: "😀", count: 5_000)).utf8).write(to: file)
        let cut = try store.config(project)
        XCTAssertEqual(cut.instructions.utf8.count, 1 + 3_999 * 4)
        XCTAssertFalse(cut.instructions.contains("\u{FFFD}"))
        XCTAssertNoThrow(try cut.validate())

        // Far past even the bytes read: still read, never falling back to project.json's copy.
        try Data(String(repeating: "é", count: 40_000).utf8).write(to: file)
        let huge = try store.config(project)
        XCTAssertEqual(huge.instructions.utf8.count, ProjectConfig.maxInstructions)
        XCTAssertTrue(huge.instructions.allSatisfy { $0 == "é" })
        XCTAssertNoThrow(try huge.validate())
        XCTAssertNoThrow(try store.snapshot(project).config.validate())

        // Settings changes keep working, and write back what fits.
        let updated = try store.update(project) { $0.name = "Bigger" }
        XCTAssertEqual(updated.instructions.utf8.count, ProjectConfig.maxInstructions)
    }

    func testALinkedMemoryOrFilesFolderNeverLeadsOutsideTheProject() throws {
        for folderName in [ProjectStore.memoryFolder, ProjectStore.filesFolder] {
            let store = try makeStore()
            let project = RepositoryId()
            let folder = try store.create(ProjectConfig(project: project, name: "Linked"))
            let outside = store.root.deletingLastPathComponent().appendingPathComponent("outside-" + folderName)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            let secret = outside.appendingPathComponent("note.md")
            try Data("secret".utf8).write(to: secret)
            // An agent swaps the folder for a link to a folder outside the project.
            let linked = folder.appendingPathComponent(folderName, isDirectory: true)
            try FileManager.default.removeItem(at: linked)
            try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: outside)

            let kind: ProjectFile.Kind = folderName == ProjectStore.memoryFolder ? .memory : .contextFile
            XCTAssertThrowsError(try store.read(project, kind: kind, name: "note.md"), folderName)
            XCTAssertThrowsError(try store.delete(project, kind: kind, name: "note.md"), folderName)
            if kind == .memory {
                XCTAssertThrowsError(try store.writeMemory(project, name: "note.md", content: "x"))
                XCTAssertThrowsError(try store.appendMemory(project, name: "note.md", content: "x"))
                XCTAssertThrowsError(try store.writeMemory(project, name: "new.md", content: "x"))
            } else {
                XCTAssertThrowsError(try store.addContextFile(project, name: "note.md", data: Data("x".utf8)))
                XCTAssertThrowsError(try store.addContextFile(project, name: "new.md", data: Data("x".utf8)))
                let upload = store.root.deletingLastPathComponent().appendingPathComponent("upload-" + UUID().uuidString)
                try Data("u".utf8).write(to: upload)
                XCTAssertThrowsError(try store.importContextFile(project, from: upload, name: "new.md"))
            }
            XCTAssertEqual(try String(contentsOf: secret, encoding: .utf8), "secret", folderName)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["note.md"], folderName)
            let snapshot = try store.snapshot(project)
            XCTAssertEqual(snapshot.memoryFiles + snapshot.contextFiles, [], "files behind a link aren't listed")
        }
    }

    func testALinkedMainMemoryIsNeitherReadNorWrittenThrough() throws {
        let store = try makeStore()
        let project = RepositoryId()
        let folder = try store.create(ProjectConfig(project: project, name: "Main"))
        let secret = store.root.deletingLastPathComponent().appendingPathComponent("secret.md")
        try Data("secret".utf8).write(to: secret)
        let memory = folder.appendingPathComponent(ProjectFile.mainMemory)
        try FileManager.default.removeItem(at: memory)
        try FileManager.default.createSymbolicLink(at: memory, withDestinationURL: secret)

        XCTAssertThrowsError(try store.read(project, kind: .memory, name: ProjectFile.mainMemory))
        XCTAssertThrowsError(try store.writeMemory(project, name: ProjectFile.mainMemory, content: "x"))
        XCTAssertThrowsError(try store.appendMemory(project, name: ProjectFile.mainMemory, content: "x"))
        XCTAssertThrowsError(try store.delete(project, kind: .memory, name: ProjectFile.mainMemory))
        XCTAssertEqual(try store.snapshot(project).memory, "", "the link isn't read into the snapshot")
        XCTAssertEqual(try String(contentsOf: secret, encoding: .utf8), "secret")
    }

    func testMemoryWritesAppendsAndDeletesStayDurableAndInPlace() throws {
        let store = try makeStore()
        let project = RepositoryId()
        let folder = try store.create(ProjectConfig(project: project, name: "Plain"))
        try store.writeMemory(project, name: "a.md", content: "one")
        try store.appendMemory(project, name: "a.md", content: "two")
        XCTAssertEqual(try store.read(project, kind: .memory, name: "a.md"), Data("one\ntwo".utf8))
        XCTAssertEqual(try store.snapshot(project).memoryFiles.map(\.name), ["a.md"])
        try store.delete(project, kind: .memory, name: "a.md")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("memory").path), [],
                       "no temporary files are left behind")
    }

    private func makeStore() throws -> ProjectStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pstore-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return ProjectStore(root: root.appendingPathComponent("projects", isDirectory: true))
    }
}
