import Foundation
import XCTest
@testable import TabServer
import TabProtocol

/// A request's `root` stands in for its repository's folder only for Home, and
/// only when the connection says the client is the desktop app on this Mac.
final class FilesRootTests: XCTestCase {
    private func assertUnauthorized(_ body: () async throws -> FilesReply, _ message: String,
                                    file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await body()
            XCTFail("Expected a refusal: \(message)", file: file, line: line)
        } catch let error as ServiceError {
            XCTAssertEqual(error.code, .unauthorized, message, file: file, line: line)
        } catch {
            XCTFail("Unexpected \(error): \(message)", file: file, line: line)
        }
    }

    func testCustomRootsFailClosed() async throws {
        let workspace = try FilesWorkspace()
        let home = workspace.repositories.homeRepository
        workspace.repositories.paths[home] = workspace.path
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("tab-root-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try "secret".write(to: outside.appendingPathComponent("key"), atomically: true, encoding: .utf8)
        let root = ServerPath(outside.path)

        // Through the protocol (every caller until the connection opts in), never.
        await assertUnauthorized({
            try await workspace.service.handle(FilesRequest(repository: home, root: root, action: .read(ServerPath("key"))),
                                               client: workspace.client)
        }, "default")
        await assertUnauthorized({
            try await workspace.service.handle(FilesRequest(repository: home, root: root, action: .read(ServerPath("key"))),
                                               client: workspace.client, allowCustomRoot: false)
        }, "not allowed")
        await assertUnauthorized({
            try await workspace.service.handle(FilesRequest(repository: workspace.repository, root: root,
                                                            action: .write(path: ServerPath("planted"), content: "x")),
                                               client: workspace.client, allowCustomRoot: true)
        }, "not Home")
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("planted").path))
        do {
            _ = try await workspace.service.handle(FilesRequest(repository: RepositoryId(), root: root, action: .list("")),
                                                   client: workspace.client, allowCustomRoot: true)
            XCTFail("an unknown repository opened a root")
        } catch let error as ErrorCode {
            XCTAssertEqual(error, .unknownRepository)
        }

        // The desktop app's Home Files panel still browses the folder.
        let reply = try await workspace.service.handle(FilesRequest(repository: home, root: root, action: .read(ServerPath("key"))),
                                                       client: workspace.client, allowCustomRoot: true)
        guard case .content(let content) = reply else { return XCTFail("\(reply)") }
        XCTAssertEqual(content.content, "secret")
    }
}
