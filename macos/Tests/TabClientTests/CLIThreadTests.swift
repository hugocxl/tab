import TabProtocol
import XCTest
@testable import TabClient

final class CLIThreadTests: XCTestCase {
    private func thread(_ words: [String]) throws -> (CLIThread, Bool) {
        guard case .thread(let thread, let json) = try CLIParser.parse(words).command else {
            throw CLIError("\(words) is not a thread command")
        }
        return (thread, json)
    }

    private func assertRefused(_ words: [String], _ message: String? = nil, file: StaticString = #filePath,
                               line: UInt = #line) {
        XCTAssertThrowsError(try CLIParser.parse(words), "\(words)", file: file, line: line) { error in
            guard let error = error as? CLIError else { return XCTFail("\(words): \(error)", file: file, line: line) }
            if let message { XCTAssertEqual(error.message, message, file: file, line: line) }
        }
    }

    func testNewWithEveryOption() throws {
        let (command, json) = try thread(["thread", "new", "--title", "Research", "--provider", "claude-personal",
                                          "--model", "opus", "--effort", "medium", "--", "Do", "X"])
        XCTAssertEqual(command, .new(project: nil, title: "Research", provider: "claude-personal", model: "opus",
                                     effort: .medium, prompt: "Do X"))
        XCTAssertFalse(json)
    }

    func testNewLeavesDefaultsToTheProject() throws {
        let (command, json) = try thread(["thread", "new", "--", "Do Y"])
        XCTAssertEqual(command, .new(project: nil, title: nil, provider: nil, model: nil, effort: nil, prompt: "Do Y"))
        XCTAssertFalse(json)
        // Words after -- are the task as given, options included.
        let (literal, withJSON) = try thread(["thread", "new", "--project", "foo", "--json", "--", "run", "--all"])
        XCTAssertEqual(literal, .new(project: "foo", title: nil, provider: nil, model: nil, effort: nil, prompt: "run --all"))
        XCTAssertTrue(withJSON)
    }

    func testList() throws {
        let (plain, plainJSON) = try thread(["thread", "list"])
        XCTAssertEqual(plain, .list(project: nil))
        XCTAssertFalse(plainJSON)
        let (named, json) = try thread(["thread", "list", "--project", "foo", "--json"])
        XCTAssertEqual(named, .list(project: "foo"))
        XCTAssertTrue(json)
    }

    func testWorksOverHost() throws {
        let invocation = try CLIParser.parse(["--host", "dev@box", "thread", "new", "--", "Do Z"])
        XCTAssertEqual(invocation.host?.destination, "dev@box")
        XCTAssertEqual(invocation.command, .thread(.new(project: nil, title: nil, provider: nil, model: nil, effort: nil,
                                                        prompt: "Do Z"), json: false))
    }

    func testRefusesMistakes() {
        assertRefused(["thread", "new"], "give the thread its task after --")
        assertRefused(["thread", "new", "--title", "Research"], "give the thread its task after --")
        assertRefused(["thread", "new", "--", "  "], "missing message after --")
        assertRefused(["thread", "new", "--effort", "extreme", "--", "Do X"],
                      "--effort must be low, medium, high, xhigh, max, ultra")
        assertRefused(["thread", "new", "--access", "full", "--", "Do X"],
                      "unknown option --access for tab thread new; put -- before words that start with a dash")
        assertRefused(["thread", "list", "--all"],
                      "unknown option --all for tab thread list; put -- before words that start with a dash")
        assertRefused(["thread", "new", "--title", "  ", "--", "Do X"])
        assertRefused(["thread", "new", "--provider", "not a provider", "--", "Do X"])
        assertRefused(["thread", "new", "Do X"])
        assertRefused(["thread", "list", "extra"])
    }

    func testHelp() throws {
        XCTAssertEqual(try CLIParser.parse(["thread", "--help"]).command, .help(CLIHelp.group(CLICommands.thread)))
        XCTAssertTrue(CLIHelp.root.contains("  thread "))
        XCTAssertTrue(CLIHelp.group(CLICommands.thread).contains(
            "thread new [--project PROJECT] [--title TITLE] [--provider PROVIDER] [--model MODEL] [--effort EFFORT] [--json] -- PROMPT..."))
    }
}
