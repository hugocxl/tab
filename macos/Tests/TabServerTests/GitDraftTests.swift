import Foundation
import XCTest
@testable import TabServer
import TabProtocol

final class GitDraftTests: XCTestCase {
    private final class Writer: @unchecked Sendable {
        let lock = NSLock()
        var calls: [(instructions: String, input: String, directory: String)] = []
        var answer = "Add the greeting\n\nSays hello in the readme."
    }

    private func repo(_ writer: Writer) throws -> GitTestRepo {
        let repo = try GitTestRepo(commit: true)
        repo.service.writeText = { [writer] instructions, input, directory in
            writer.lock.withLock { writer.calls.append((instructions, input, directory)) }
            return writer.answer
        }
        return repo
    }

    func testACommitMessageDescribesTheStagedChangesElseEveryChange() throws {
        let writer = Writer()
        let repo = try repo(writer)
        try repo.write("README", "hello\n")
        guard case .draft(let draft) = try repo.git(.draftCommitMessage) else { return XCTFail("expected a draft") }
        XCTAssertEqual(draft, GitDraft(title: "Add the greeting", body: "Says hello in the readme."))
        XCTAssertEqual(writer.calls.last?.instructions, AgentTextWriter.commitInstructions)
        XCTAssertTrue(writer.calls.last?.input.contains("+hello") == true, "unstaged changes stand in when nothing is staged")
        XCTAssertTrue(writer.calls.last?.input.contains("initial") == true, "recent subjects show the style")

        try repo.write("staged", "only this\n")
        try repo.run("add", "staged")
        _ = try repo.git(.draftCommitMessage)
        let input = try XCTUnwrap(writer.calls.last?.input)
        XCTAssertTrue(input.contains("+only this"))
        XCTAssertFalse(input.contains("+hello"), "staged changes alone when something is staged")
    }

    func testNothingToDescribeAndNoTitleAreRefused() throws {
        let writer = Writer()
        let repo = try repo(writer)
        XCTAssertThrowsError(try repo.git(.draftCommitMessage))
        XCTAssertTrue(writer.calls.isEmpty, "the agent isn't asked about an empty diff")
        try repo.write("README", "hello\n")
        writer.answer = "```\n```"
        XCTAssertThrowsError(try repo.git(.draftCommitMessage))
    }

    func testWithoutAWriterDraftsAreUnsupported() throws {
        let repo = try GitTestRepo(commit: true)
        try repo.write("README", "hello\n")
        XCTAssertThrowsError(try repo.git(.draftCommitMessage)) { error in
            XCTAssertEqual((error as? ServiceError)?.code, .unsupported)
        }
    }
}
