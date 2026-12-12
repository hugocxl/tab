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
        let (command, json) = try thread(["thread", "new", "--title", "Research", "--profile", "deep",
                                          "--provider", "claude-personal", "--model", "opus", "--effort", "medium",
                                          "--exclude-provider", "codex,gemini", "--group", "batch-1", "--notify", "all",
                                          "--repo", "api", "--repo", "web", "--worktree", "fix-auth", "--", "Do", "X"])
        XCTAssertEqual(command, .new(project: nil, title: "Research", provider: "claude-personal", model: "opus",
                                     effort: .medium, profile: .deep, excludeProviders: ["codex", "gemini"],
                                     group: "batch-1", notify: .onAllDone, repositories: ["api", "web"], worktree: "fix-auth",
                                     compare: [], prompt: "Do X"))
        XCTAssertFalse(json)
    }

    func testCompareAndArchiveCommands() throws {
        let (cmp, cmpJSON) = try thread(["thread", "new", "--compare", "claude,codex", "--group", "cmp-1", "--json", "--", "Review auth"])
        XCTAssertEqual(cmp, .new(project: nil, title: nil, provider: nil, model: nil, effort: nil, profile: nil,
                                 excludeProviders: [], group: "cmp-1", notify: nil, repositories: [], worktree: nil,
                                 compare: ["claude", "codex"], prompt: "Review auth"))
        XCTAssertTrue(cmpJSON)

        let (archive, _) = try thread(["thread", "archive", "wispy-cedar", "--project", "foo"])
        XCTAssertEqual(archive, .archive(project: "foo", thread: "wispy-cedar", archived: true))

        let (unarchive, _) = try thread(["thread", "archive", "wispy-cedar", "--undo"])
        XCTAssertEqual(unarchive, .archive(project: nil, thread: "wispy-cedar", archived: false))

        let (listed, _) = try thread(["thread", "list", "--archived"])
        XCTAssertEqual(listed, .list(project: nil, includeArchived: true))

        // A lane without --repo is the project's one linked repository's.
        let (lane, _) = try thread(["thread", "new", "--worktree", "invoice-export", "--", "Do X"])
        XCTAssertEqual(lane, .new(project: nil, title: nil, provider: nil, model: nil, effort: nil,
                                  worktree: "invoice-export", prompt: "Do X"))
        let (status, statusJSON) = try thread(["thread", "status", "wispy-cedar", "--json"])
        XCTAssertEqual(status, .status(project: nil, thread: "wispy-cedar"))
        XCTAssertTrue(statusJSON)
        let (merge, _) = try thread(["thread", "merge", "wispy-cedar", "--clean", "--project", "foo"])
        XCTAssertEqual(merge, .merge(project: "foo", thread: "wispy-cedar", clean: true))
        let (clean, _) = try thread(["thread", "clean", "wispy-cedar", "--force"])
        XCTAssertEqual(clean, .clean(project: nil, thread: "wispy-cedar", force: true))

        // `agent send` accepts dynamic provider/model/effort switching flags.
        let sendInvocation = try CLIParser.parse(["agent", "send", "wispy-cedar", "Try again",
                                                  "--provider", "codex", "--model", "o3-pro", "--effort", "high"])
        XCTAssertEqual(sendInvocation.command, .manage(ManageInvocation(json: false, action: .agent(.send(
            agent: "wispy-cedar", text: "Try again", provider: "codex", model: "o3-pro", effort: .high)))))
    }

    func testGroupSizeDiffSendAndDelete() throws {
        let (sized, _) = try thread(["thread", "new", "--group", "batch", "--group-size", "3", "--notify", "all",
                                     "--profile", "fast", "--", "Part 1"])
        XCTAssertEqual(sized, .new(project: nil, title: nil, provider: nil, model: nil, effort: nil, profile: .fast,
                                   group: "batch", groupSize: 3, notify: .onAllDone, prompt: "Part 1"))
        assertRefused(["thread", "new", "--group", "batch", "--group-size", "65", "--", "X"],
                      "--group-size must be a whole number from 1 to 64")
        assertRefused(["thread", "new", "--group", "batch", "--group-size", "0", "--", "X"],
                      "--group-size must be a whole number from 1 to 64")
        assertRefused(["thread", "new", "--group-size", "2", "--", "X"], "--group-size needs --group")

        let (diff, diffJSON) = try thread(["thread", "diff", "wispy-cedar", "--project", "foo", "--json"])
        XCTAssertEqual(diff, .diff(project: "foo", thread: "wispy-cedar"))
        XCTAssertTrue(diffJSON)

        let (send, _) = try thread(["thread", "send", "wispy-cedar", "--profile", "review", "--exclude-provider",
                                    "claude", "--effort", "high", "--", "Review", "--all"])
        XCTAssertEqual(send, .send(project: nil, thread: "wispy-cedar", text: "Review --all", profile: .review,
                                   effort: .high, excludeProviders: ["claude"]))
        let (plain, _) = try thread(["thread", "send", "wispy-cedar", "--project", "foo", "--provider", "codex",
                                     "--model", "gpt-5", "--", "Go on"])
        XCTAssertEqual(plain, .send(project: "foo", thread: "wispy-cedar", text: "Go on", provider: "codex",
                                    model: "gpt-5"))
        assertRefused(["thread", "send", "wispy-cedar"], "give the thread its message after --")
        assertRefused(["thread", "send", "--", "Go on"])
        assertRefused(["thread", "send", "wispy-cedar", "--profile", "turbo", "--", "Go"],
                      "--profile must be fast, balanced, deep or review")

        let (delete, _) = try thread(["thread", "delete", "wispy-cedar", "--force"])
        XCTAssertEqual(delete, .delete(project: nil, thread: "wispy-cedar", force: true))
        let (gentle, _) = try thread(["thread", "delete", "wispy-cedar", "--project", "foo"])
        XCTAssertEqual(gentle, .delete(project: "foo", thread: "wispy-cedar", force: false))
    }

    private func project(_ words: [String]) throws -> (CLIProject, Bool) {
        guard case .project(let project, let json) = try CLIParser.parse(words).command else {
            throw CLIError("\(words) is not a project command")
        }
        return (project, json)
    }

    func testProjectCommands() throws {
        XCTAssertEqual(try project(["project", "list", "--json"]).0, .list)
        XCTAssertTrue(try project(["project", "list", "--json"]).1)
        XCTAssertEqual(try project(["project", "info"]).0, .info(project: nil))
        XCTAssertEqual(try project(["project", "info", "beta"]).0, .info(project: "beta"))
        XCTAssertEqual(try project(["project", "info", "--project", "beta"]).0, .info(project: "beta"))
        assertRefused(["project", "info", "beta", "--project", "gamma"], "give the project once, as a word or with --project")

        XCTAssertEqual(try project(["project", "memory", "read"]).0, .memoryRead(project: nil, file: "MEMORY.md"))
        XCTAssertEqual(try project(["project", "memory", "read", "--file", "risks.md", "--project", "beta"]).0,
                       .memoryRead(project: "beta", file: "risks.md"))
        XCTAssertEqual(try project(["project", "memory", "write", "--", "Fresh", "start"]).0,
                       .memoryWrite(project: nil, file: "MEMORY.md", text: "Fresh start"))
        XCTAssertEqual(try project(["project", "memory", "append", "--file", "log.md", "--", "- Decided", "--x"]).0,
                       .memoryAppend(project: nil, file: "log.md", text: "- Decided --x"))
        assertRefused(["project", "memory", "append"], "give the note after --")
        assertRefused(["project", "memory", "write"], "give the memory's text after --")
        assertRefused(["project", "memory", "read", "--file", "../project.json"],
                      "--file is a file name in memory/, such as decisions.md")
        XCTAssertEqual(try project(["project", "files", "--project", "beta"]).0, .files(project: "beta"))

        let remote = try CLIParser.parse(["--host", "dev@box", "project", "memory", "read"])
        XCTAssertEqual(remote.host?.destination, "dev@box")
        XCTAssertTrue(CLIHelp.root.contains("  project "))
        XCTAssertTrue(CLIHelp.group(CLICommands.project).contains("project memory append"))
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
        assertRefused(["thread", "new", "--profile", "turbo", "--", "Do X"],
                      "--profile must be fast, balanced, deep or review")
        assertRefused(["thread", "new", "--notify", "never", "--", "Do X"],
                      "--notify must be each, all or failure")
        assertRefused(["thread", "new", "--repo", "api", "--repo", "api", "--", "Do X"], "--repo names a repository twice")
        assertRefused(["thread", "clean", "a", "b"])
        assertRefused(["thread", "new", "--compare", "claude", "--", "Do X"],
                      "--compare takes two to six different providers, such as claude,codex")
        assertRefused(["thread", "new", "--compare", "claude,codex", "--provider", "claude", "--", "Do X"],
                      "--compare can't be combined with --provider or --profile")
        assertRefused(["thread", "new", "Do X"])
        assertRefused(["thread", "list", "extra"])
    }

    func testHelp() throws {
        XCTAssertEqual(try CLIParser.parse(["thread", "--help"]).command, .help(CLIHelp.group(CLICommands.thread)))
        XCTAssertTrue(CLIHelp.root.contains("  thread "))
        XCTAssertTrue(CLIHelp.group(CLICommands.thread).contains("thread new"))
        XCTAssertTrue(CLIHelp.group(CLICommands.thread).contains("--profile PROFILE"))
        XCTAssertTrue(CLIHelp.group(CLICommands.thread).contains("thread archive"))
        XCTAssertTrue(CLIHelp.group(CLICommands.thread).contains("thread merge"))
        for command in ["thread diff", "thread send", "thread delete", "--group-size N"] {
            XCTAssertTrue(CLIHelp.group(CLICommands.thread).contains(command), command)
        }
    }
}
