import Foundation
import TabCore
import TabProtocol
import XCTest
@testable import TabServer

/// Projects that link repositories, and threads that work in lanes of worktrees the
/// project makes, merges and removes.
final class ProjectLaneTests: XCTestCase {
    // MARK: Linking

    func testAProjectLinksRepositoriesButNotHomeProjectsOrWorktrees() throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        guard case .created(let project, let created) = try fixture.request(.create(ProjectCreate(
            name: "Vitruve", repositories: [ProjectRepositoryLink(repository: api.id, note: " Backend ", baseBranch: "main")])))
        else { return XCTFail() }
        XCTAssertEqual(created.config.repositories, [ProjectRepositoryLink(repository: api.id, note: "Backend", baseBranch: "main")])

        let web = try fixture.repository("web")
        guard case .snapshot(let updated) = try fixture.request(.update(ProjectUpdate(
            project: project.id, repositories: created.config.repositories + [ProjectRepositoryLink(repository: web.id)],
            onlyLinkedRepositories: true)))
        else { return XCTFail() }
        XCTAssertEqual(updated.config.repositories.map(\.repository), [api.id, web.id])
        XCTAssertTrue(updated.config.onlyLinkedRepositories)

        let home = try fixture.client.home()
        for refused in [home, project.id] {
            XCTAssertEqual(try fixture.errorCode(.update(ProjectUpdate(
                project: project.id, repositories: [ProjectRepositoryLink(repository: refused)]))), .badRequest)
        }
        let worktree = try fixture.server.server.makeLanes(project: project.id, config: updated.config,
                                                            repositories: [api.id], worktree: "probe")[0]
        XCTAssertEqual(try fixture.errorCode(.update(ProjectUpdate(
            project: project.id, repositories: [ProjectRepositoryLink(repository: worktree.worktree)]))), .badRequest)
        // Unlinking leaves the repository in the catalog.
        _ = try fixture.request(.update(ProjectUpdate(project: project.id, repositories: [])))
        XCTAssertNoThrow(try fixture.server.server.catalog.repository(api.id))
    }

    func testAgentsAreToldOfLinkedRepositoriesAndTheirLane() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let web = try fixture.repository("web")
        let (project, config) = try fixture.project(links: [
            ProjectRepositoryLink(repository: api.id, note: "Backend"), ProjectRepositoryLink(repository: web.id),
        ])
        let lanes = try fixture.server.server.makeLanes(project: project.id, config: config,
                                                         repositories: [api.id, web.id], worktree: "invoice-export")
        let thread = try await fixture.start(project: project.id, config: config, lanes: lanes)

        let coordinatorContext = try XCTUnwrap(fixture.server.server.agents.repositoryContext(
            project.id, try XCTUnwrap(config.coordinatorSession)))
        let coordinator = AgentContext(place: .agentPane(agent: "c"), repository: coordinatorContext).text
        XCTAssertTrue(coordinator.contains("## Linked repositories"))
        XCTAssertTrue(coordinator.contains("api (`\(api.directory.rawValue)`): Backend"))
        XCTAssertTrue(coordinator.contains("web (`\(web.directory.rawValue)`)"))
        XCTAssertTrue(coordinator.contains("tab thread merge"))

        let threadContext = try XCTUnwrap(fixture.server.server.agents.repositoryContext(lanes[0].worktree, thread))
        let text = AgentContext(place: .agentPane(agent: "t"), repository: threadContext).text
        XCTAssertTrue(text.contains("thread of the project Vitruve"))
        XCTAssertTrue(text.contains("starting in `\(lanes[0].directory)`"))
        XCTAssertTrue(text.contains("`\(lanes[1].directory)`: web, on branch `invoice-export`, from `main`"))
    }

    // MARK: Lanes

    func testALaneMakesAWorktreePerRepositoryOnOneBranch() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let web = try fixture.repository("web")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id),
                                                            ProjectRepositoryLink(repository: web.id)])
        let lanes = try fixture.server.server.makeLanes(project: project.id, config: config,
                                                         repositories: [api.id, web.id], worktree: "invoice-export")
        XCTAssertEqual(lanes.map(\.repository), [api.id, web.id])
        XCTAssertEqual(lanes.map(\.branch), ["invoice-export", "invoice-export"])
        XCTAssertEqual(lanes.map(\.base), ["main", "main"])
        XCTAssertTrue(lanes.allSatisfy(\.owned))
        for lane in lanes {
            XCTAssertEqual(try fixture.server.server.catalog.repository(lane.worktree).parentId, lane.repository)
            XCTAssertEqual(try GitTestRepo.git(lane.directory, "branch", "--show-current"), "invoice-export\n")
        }
        let thread = try await fixture.start(project: project.id, config: config, lanes: lanes)
        XCTAssertEqual(fixture.server.server.agents.snapshot(thread)?.repository, lanes[0].worktree,
                       "the thread starts in its first checkout")
        guard case .threads(let threads) = try fixture.request(.listThreads(project: project.id)) else { return XCTFail() }
        XCTAssertEqual(threads.first { $0.id == thread }?.lanes, lanes)

        // Several linked repositories need naming; one doesn't.
        XCTAssertThrowsError(try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [],
                                                                  worktree: "other"))
        let (single, singleConfig) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id, baseBranch: "main")])
        let defaulted = try fixture.server.server.makeLanes(project: single.id, config: singleConfig, repositories: [],
                                                             worktree: "defaulted")
        XCTAssertEqual(defaulted.map(\.repository), [api.id])
    }

    func testAFailedLaneLeavesNoWorktreesBehind() throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let web = try fixture.repository("web")
        try GitTestRepo.git(web.directory.rawValue, "branch", "taken")
        let (project, config) = try fixture.project(links: [])
        XCTAssertThrowsError(try fixture.server.server.makeLanes(project: project.id, config: config,
                                                                  repositories: [api.id, web.id], worktree: "taken"))
        XCTAssertEqual(fixture.server.server.catalog.repositories().filter { $0.kind == .worktree }, [])
        XCTAssertEqual(try GitTestRepo.git(api.directory.rawValue, "branch", "--list", "taken"), "",
                       "the branch made for the removed worktree goes too")
    }

    func testOnlyLinkedRepositoriesKeepsThreadsInside() throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let other = try fixture.repository("other")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id)], only: true)
        XCTAssertThrowsError(try fixture.server.server.makeLanes(project: project.id, config: config,
                                                                  repositories: [other.id], worktree: nil)) { error in
            XCTAssertEqual((error as? ServiceError)?.code, .unauthorized)
        }
        let inside = try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [api.id],
                                                          worktree: "inside")
        // A worktree of a linked repository is inside too, used as it is.
        let reused = try fixture.server.server.makeLanes(project: project.id, config: config,
                                                          repositories: [inside[0].worktree], worktree: nil)
        XCTAssertEqual(reused.first?.worktree, inside[0].worktree)
        XCTAssertEqual(reused.first?.branch, "inside")
        XCTAssertEqual(reused.first?.base, "main")
        XCTAssertEqual(reused.first?.owned, false)
    }

    // MARK: Merging and cleaning up

    func testMergingALaneMovesEveryBaseAndCleaningRemovesItsWorktrees() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let web = try fixture.repository("web")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id),
                                                            ProjectRepositoryLink(repository: web.id)])
        let lanes = try fixture.server.server.makeLanes(project: project.id, config: config,
                                                         repositories: [api.id, web.id], worktree: "invoice-export")
        let thread = try await fixture.start(project: project.id, config: config, lanes: lanes)
        try fixture.commit(in: lanes[0].directory, file: "invoice.swift", "struct Invoice {}\n")
        try fixture.commit(in: lanes[1].directory, file: "invoice.ts", "export {}\n")
        // The base moves on meanwhile, in a file the lane doesn't touch.
        try fixture.commit(in: api.directory.rawValue, file: "other.swift", "let other = 1\n")

        guard case .lanes(let before) = try fixture.request(.laneStatus(project: project.id, thread: thread))
        else { return XCTFail() }
        XCTAssertEqual(before.map(\.ahead), [1, 1])
        XCTAssertEqual(before.map(\.behind), [1, 0])
        XCTAssertEqual(before.map(\.merged), [false, false])

        // Cleaning refuses while the work isn't merged.
        XCTAssertEqual(try fixture.errorCode(.cleanThread(project: project.id, thread: thread, force: false)), .badRequest)
        XCTAssertTrue(FileManager.default.fileExists(atPath: lanes[0].directory))

        guard case .merged(let outcomes, let threads) = try fixture.request(.mergeThread(project: project.id, thread: thread,
                                                                                         clean: true))
        else { return XCTFail() }
        XCTAssertEqual(outcomes.map(\.result), [.merged, .merged])
        XCTAssertEqual(try GitTestRepo.git(api.directory.rawValue, "show", "main:invoice.swift"), "struct Invoice {}\n")
        XCTAssertEqual(try GitTestRepo.git(web.directory.rawValue, "show", "main:invoice.ts"), "export {}\n")
        XCTAssertEqual(try GitTestRepo.git(api.directory.rawValue, "status", "--porcelain"), "",
                       "the checked-out base moves with its files")
        XCTAssertTrue(threads.first { $0.id == thread }?.archived == true)
        for lane in lanes {
            XCTAssertFalse(FileManager.default.fileExists(atPath: lane.directory), "merged worktrees are removed")
            XCTAssertThrowsError(try fixture.server.server.catalog.repository(lane.worktree))
        }
        XCTAssertEqual(try GitTestRepo.git(api.directory.rawValue, "branch", "--list", "invoice-export"), "",
                       "a merged branch goes with its worktree")
    }

    func testAConflictMergesNothing() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let web = try fixture.repository("web")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id),
                                                            ProjectRepositoryLink(repository: web.id)])
        let lanes = try fixture.server.server.makeLanes(project: project.id, config: config,
                                                         repositories: [api.id, web.id], worktree: "rename")
        let thread = try await fixture.start(project: project.id, config: config, lanes: lanes)
        try fixture.commit(in: lanes[0].directory, file: "README.md", "lane\n")
        try fixture.commit(in: lanes[1].directory, file: "web.txt", "lane\n")
        try fixture.commit(in: api.directory.rawValue, file: "README.md", "base\nchanged\n")
        let apiMain = try GitTestRepo.git(api.directory.rawValue, "rev-parse", "main")
        let webMain = try GitTestRepo.git(web.directory.rawValue, "rev-parse", "main")

        guard case .merged(let outcomes, _) = try fixture.request(.mergeThread(project: project.id, thread: thread, clean: true))
        else { return XCTFail() }
        XCTAssertEqual(outcomes.map(\.result), [.conflicts, .blocked])
        XCTAssertEqual(outcomes[0].files, ["README.md"])
        XCTAssertEqual(try GitTestRepo.git(api.directory.rawValue, "rev-parse", "main"), apiMain)
        XCTAssertEqual(try GitTestRepo.git(web.directory.rawValue, "rev-parse", "main"), webMain)
        XCTAssertEqual(try GitTestRepo.git(lanes[0].directory, "status", "--porcelain"), "", "the merge was undone")
        XCTAssertTrue(FileManager.default.fileExists(atPath: lanes[0].directory), "nothing was cleaned up")
    }

    func testUncommittedWorkBlocksTheMergeAndAForcedCleanKeepsTheBranch() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id)])
        let lanes = try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [],
                                                         worktree: "draft")
        let thread = try await fixture.start(project: project.id, config: config, lanes: lanes)
        try fixture.commit(in: lanes[0].directory, file: "kept.txt", "kept\n")
        try "unsaved\n".write(toFile: lanes[0].directory + "/loose.txt", atomically: true, encoding: .utf8)

        guard case .merged(let outcomes, _) = try fixture.request(.mergeThread(project: project.id, thread: thread, clean: false))
        else { return XCTFail() }
        XCTAssertEqual(outcomes.map(\.result), [.blocked])
        XCTAssertTrue(outcomes[0].message?.contains("uncommitted") == true)

        XCTAssertEqual(try fixture.errorCode(.cleanThread(project: project.id, thread: thread, force: false)), .badRequest)
        guard case .threads = try fixture.request(.cleanThread(project: project.id, thread: thread, force: true))
        else { return XCTFail() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: lanes[0].directory))
        XCTAssertEqual(try GitTestRepo.git(api.directory.rawValue, "show", "draft:kept.txt"), "kept\n",
                       "the unmerged branch keeps its commits")
    }

    func testCleanMergeOnUnownedWorktreeExplainsWhyItWasKept() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id)])
        let made = try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [api.id],
                                                       worktree: "external")
        // Reusing an existing worktree via `--repo` creates an unowned lane.
        let unowned = try fixture.server.server.makeLanes(project: project.id, config: config,
                                                          repositories: [made[0].worktree], worktree: nil)
        XCTAssertEqual(unowned.first?.owned, false)
        let thread = try await fixture.start(project: project.id, config: config, lanes: unowned)
        try fixture.commit(in: unowned[0].directory, file: "kept.txt", "from external\n")

        guard case .merged(let outcomes, _) = try fixture.request(.mergeThread(project: project.id, thread: thread, clean: true))
        else { return XCTFail() }
        XCTAssertEqual(outcomes.map(\.result), [.merged])
        XCTAssertTrue(outcomes[0].message?.contains("tab worktree remove") == true, outcomes[0].message ?? "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unowned[0].directory), "unowned worktree stays on disk")
    }

    func testAThreadAtWorkIsNotMerged() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id)])
        let lanes = try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [],
                                                         worktree: "busy")
        let thread = try await fixture.start(project: project.id, config: config, lanes: lanes)
        try fixture.commit(in: lanes[0].directory, file: "work.txt", "work\n")
        let main = try GitTestRepo.git(api.directory.rawValue, "rev-parse", "main")

        for status in [AgentChatStatus.working, .waiting] {
            fixture.setStatus(thread, status)
            XCTAssertThrowsError(try fixture.server.server.mergeThread(project: project.id, thread: thread, clean: false,
                                                                        caller: nil)) { error in
                XCTAssertEqual((error as? ServiceError)?.message, "The thread is still at work; stop it first.")
            }
            XCTAssertEqual(try GitTestRepo.git(api.directory.rawValue, "rev-parse", "main"), main)
        }
        fixture.setStatus(thread, .idle)
        guard case .merged(let outcomes, _) = try fixture.request(.mergeThread(project: project.id, thread: thread, clean: false))
        else { return XCTFail() }
        XCTAssertEqual(outcomes.map(\.result), [.merged])
    }

    func testAnUntrackedFileInABaseCheckoutBlocksEveryRepositoryBeforeAnyMerges() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let web = try fixture.repository("web")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id),
                                                            ProjectRepositoryLink(repository: web.id)])
        let lanes = try fixture.server.server.makeLanes(project: project.id, config: config,
                                                         repositories: [api.id, web.id], worktree: "feature")
        let thread = try await fixture.start(project: project.id, config: config, lanes: lanes)
        try fixture.commit(in: lanes[0].directory, file: "api.txt", "lane\n")
        try fixture.commit(in: lanes[1].directory, file: "page.html", "lane\n")
        // The second base checkout has the lane's new file lying around untracked: its
        // fast-forward would fail after the first base had moved.
        try "local\n".write(toFile: web.directory.rawValue + "/page.html", atomically: true, encoding: .utf8)
        let apiMain = try GitTestRepo.git(api.directory.rawValue, "rev-parse", "main")
        let webMain = try GitTestRepo.git(web.directory.rawValue, "rev-parse", "main")
        let heads = try lanes.map { try GitTestRepo.git($0.directory, "rev-parse", "HEAD") }

        guard case .merged(let outcomes, _) = try fixture.request(.mergeThread(project: project.id, thread: thread, clean: true))
        else { return XCTFail() }
        XCTAssertEqual(outcomes.map(\.result), [.blocked, .blocked])
        XCTAssertTrue(outcomes[1].message?.contains("main checked out with uncommitted changes") == true)
        XCTAssertTrue(outcomes[1].message?.contains("page.html") == true)
        XCTAssertTrue(outcomes[0].message?.contains("another repository") == true)
        XCTAssertEqual(try GitTestRepo.git(api.directory.rawValue, "rev-parse", "main"), apiMain, "no base moved")
        XCTAssertEqual(try GitTestRepo.git(web.directory.rawValue, "rev-parse", "main"), webMain)
        XCTAssertEqual(try lanes.map { try GitTestRepo.git($0.directory, "rev-parse", "HEAD") }, heads, "no lane took its base")
        XCTAssertTrue(lanes.allSatisfy { FileManager.default.fileExists(atPath: $0.directory) })
    }

    func testEditsToOtherFilesInTheBaseCheckoutStayAndDontBlockTheMerge() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let folder = api.directory.rawValue
        try fixture.commit(in: folder, file: "staged.txt", "old\n")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id)])
        let lanes = try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [], worktree: "feature")
        let thread = try await fixture.start(project: project.id, config: config, lanes: lanes)
        try fixture.commit(in: lanes[0].directory, file: "work.txt", "lane\n")
        try "mine\n".write(toFile: folder + "/README.md", atomically: true, encoding: .utf8)
        try "mine\n".write(toFile: folder + "/new.txt", atomically: true, encoding: .utf8)
        try "mine\n".write(toFile: folder + "/staged.txt", atomically: true, encoding: .utf8)
        try GitTestRepo.git(folder, "add", "staged.txt")
        let before = try GitTestRepo.git(folder, "status", "--porcelain")

        guard case .merged(let outcomes, _) = try fixture.request(.mergeThread(project: project.id, thread: thread, clean: false))
        else { return XCTFail() }
        XCTAssertEqual(outcomes.map(\.result), [.merged], outcomes[0].message ?? "")
        XCTAssertEqual(try String(contentsOfFile: folder + "/work.txt", encoding: .utf8), "lane\n")
        XCTAssertEqual(try GitTestRepo.git(folder, "status", "--porcelain"), before, "the user's edits are as they were")

        // An edit to a file the lane changes, or one where it puts a folder, blocks it.
        try fixture.commit(in: lanes[0].directory, file: "work.txt", "lane again\n")
        try "mine\n".write(toFile: folder + "/work.txt", atomically: true, encoding: .utf8)
        let main = try GitTestRepo.git(folder, "rev-parse", "main")
        guard case .merged(let blocked, _) = try fixture.request(.mergeThread(project: project.id, thread: thread, clean: false))
        else { return XCTFail() }
        XCTAssertEqual(blocked.map(\.result), [.blocked])
        XCTAssertTrue(blocked[0].message?.contains("(work.txt)") == true, blocked[0].message ?? "")
        XCTAssertEqual(try GitTestRepo.git(folder, "rev-parse", "main"), main)
        XCTAssertEqual(try String(contentsOfFile: folder + "/work.txt", encoding: .utf8), "mine\n")
    }

    func testAFinishedThreadClosesWithItsWorktreeAndOneWithoutALaneOpensAgain() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id)])
        let lanes = try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [], worktree: "done")
        let agents = fixture.server.server.agents
        let laned = try await fixture.start(project: project.id, config: config, lanes: lanes)
        let plain = try await fixture.start(project: project.id, config: config, lanes: [])
        guard case .threads = try fixture.request(.cleanThread(project: project.id, thread: laned, force: false)),
              case .threads = try fixture.request(.archiveThread(project: project.id, thread: plain, archived: true))
        else { return XCTFail() }
        for thread in [laned, plain] { XCTAssertEqual(agents.snapshot(thread)?.status, .closed) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: lanes[0].directory))

        // Its folder is gone, so it can only be read; the other goes on.
        guard case .threads(let threads) = try fixture.request(.archiveThread(project: project.id, thread: laned, archived: false)),
              case .threads = try fixture.request(.archiveThread(project: project.id, thread: plain, archived: false))
        else { return XCTFail() }
        XCTAssertEqual(threads.first { $0.id == laned }?.archived, false)
        XCTAssertEqual(agents.snapshot(laned)?.status, .closed)
        XCTAssertEqual(agents.snapshot(plain)?.status, .idle)
        XCTAssertThrowsError(try fixture.request(.sendThread(project: project.id, thread: laned, prompt: "More", profile: nil,
                                                             provider: nil, providerID: nil, model: nil, effort: nil,
                                                             excludeProviders: nil)))
        XCTAssertEqual(agents.snapshot(laned)?.status, .closed)
    }

    func testACommandAnAgentIsToldOfRunsAsItsJob() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let (project, config) = try fixture.project(links: [])
        let server = fixture.server.server
        let thread = try await fixture.start(project: project.id, config: config, lanes: [])
        // The user's own client has no agent to tell.
        XCTAssertThrowsError(try server.createSession(CreateSession(
            repository: api.id, directory: api.directory, size: Size(cols: 80, rows: 24), command: "true",
            report: SessionReport()), requester: nil))

        let tab = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent(Executable.cli)
        let marker = fixture.server.root.appendingPathComponent("it's order.txt").path
        /// Runs `tab session new --notify` as a process of the agent's.
        func run(_ command: String) throws {
            let process = Process(), start = Pipe(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "read go; exec \"$0\" \"$@\"", tab.path, "session", "new", "--notify", "--queue", "q", "--timeout", "60", "--", command]
            process.currentDirectoryURL = URL(fileURLWithPath: api.directory.rawValue)
            process.environment = ProcessInfo.processInfo.environment.merging(["TAB_DIR": fixture.server.root.path]) { $1 }
            process.standardInput = start
            process.standardOutput = output
            process.standardError = output
            try process.run()
            AgentCallers.shared.register(process.processIdentifier, agent: thread)
            defer { AgentCallers.shared.unregister(process.processIdentifier, agent: thread) }
            try start.fileHandleForWriting.write(contentsOf: Data("go\n".utf8))
            let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, printed)
        }
        let deadline = Date().addingTimeInterval(20)
        try run("echo start-1 >> \"\(marker)\"; sleep 0.4; echo end-1 >> \"\(marker)\"")
        while !FileManager.default.fileExists(atPath: marker), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try run("echo start-2 >> \"\(marker)\"; echo 'last line'; exit 3")
        XCTAssertThrowsError(try fixture.request(.cleanThread(project: project.id, thread: thread, force: false)),
                             "a thread that waits on its command stays")
        while server.agents.hasJobs(thread), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(try String(contentsOfFile: marker, encoding: .utf8), "start-1\nend-1\nstart-2\n", "one at a time")
        let told = server.agents.queue.sync { () -> String in
            guard let entry = server.agents.entries[thread] else { return "" }
            return (entry.inbox.records.compactMap { $0.prompt?.text } + entry.snapshot.items.map(\.text)).joined(separator: "\n")
        }
        XCTAssertTrue(told.contains("failed (exit 3)"), told)
        XCTAssertTrue(told.contains("last line"), told)
    }

    func testAConflictInOneRepositoryUndoesTheBaseMergedIntoAnother() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let web = try fixture.repository("web")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id),
                                                            ProjectRepositoryLink(repository: web.id)])
        let lanes = try fixture.server.server.makeLanes(project: project.id, config: config,
                                                         repositories: [api.id, web.id], worktree: "rename")
        let thread = try await fixture.start(project: project.id, config: config, lanes: lanes)
        try fixture.commit(in: lanes[0].directory, file: "api.txt", "lane\n")
        try fixture.commit(in: lanes[1].directory, file: "README.md", "lane\n")
        // api's base moves on cleanly, so its lane takes a merge commit; web's conflicts.
        try fixture.commit(in: api.directory.rawValue, file: "other.txt", "base\n")
        try fixture.commit(in: web.directory.rawValue, file: "README.md", "base\nchanged\n")
        let mains = try [api, web].map { try GitTestRepo.git($0.directory.rawValue, "rev-parse", "main") }
        let heads = try lanes.map { try GitTestRepo.git($0.directory, "rev-parse", "HEAD") }

        guard case .merged(let outcomes, _) = try fixture.request(.mergeThread(project: project.id, thread: thread, clean: true))
        else { return XCTFail() }
        XCTAssertEqual(outcomes.map(\.result), [.blocked, .conflicts])
        XCTAssertEqual(outcomes[1].files, ["README.md"])
        XCTAssertEqual(try [api, web].map { try GitTestRepo.git($0.directory.rawValue, "rev-parse", "main") }, mains)
        XCTAssertEqual(try lanes.map { try GitTestRepo.git($0.directory, "rev-parse", "HEAD") }, heads,
                       "api's lane is back on its own commit, without the base merged in")
        for lane in lanes {
            XCTAssertEqual(try GitTestRepo.git(lane.directory, "status", "--porcelain"), "")
        }
    }

    func testAThreadInTheRepositoryOnItsBaseBranchHasNothingToMerge() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id, baseBranch: "main")])
        let lanes = try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [api.id],
                                                         worktree: nil)
        XCTAssertEqual(lanes.map(\.branch), ["main"])
        XCTAssertEqual(lanes.map(\.base), [nil], "the base branch itself isn't a lane to merge")
        let thread = try await fixture.start(project: project.id, config: config, lanes: lanes)
        XCTAssertEqual(try fixture.errorCode(.mergeThread(project: project.id, thread: thread, clean: true)), .badRequest)

        // On another branch of the repository, the configured base is still the one to merge into.
        try GitTestRepo.git(api.directory.rawValue, "switch", "-q", "-c", "topic")
        let topic = try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [api.id],
                                                         worktree: nil)
        XCTAssertEqual(topic.map(\.branch), ["topic"])
        XCTAssertEqual(topic.map(\.base), ["main"])
    }

    func testAThreadsDiffShowsItsLaneAgainstItsBase() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id)])
        let lanes = try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [],
                                                         worktree: "invoice")
        let thread = try await fixture.start(project: project.id, config: config, lanes: lanes)
        try fixture.commit(in: lanes[0].directory, file: "invoice.swift", "struct Invoice {}\n")
        try fixture.commit(in: api.directory.rawValue, file: "base-only.txt", "base\n")
        try "draft\n".write(toFile: lanes[0].directory + "/README.md", atomically: true, encoding: .utf8)

        let diffs = try fixture.server.server.threadDiff(project: project.id, thread: thread, caller: nil)
        XCTAssertEqual(diffs.count, 1)
        let diff = try XCTUnwrap(diffs.first)
        XCTAssertEqual(diff.branch, "invoice")
        XCTAssertEqual(diff.base, "main")
        XCTAssertTrue(diff.stat.contains("invoice.swift"))
        XCTAssertFalse(diff.stat.contains("base-only.txt"), "only the lane's side of the base")
        XCTAssertTrue(diff.stat.contains("Uncommitted changes:\n M README.md"))
        XCTAssertTrue(diff.diff.contains("+struct Invoice {}"))
        XCTAssertTrue(diff.diff.contains("Uncommitted changes:\n"))
        XCTAssertTrue(diff.diff.contains("+draft"))
        XCTAssertFalse(diff.truncated)

        // Cut to the budget on a scalar boundary.
        try fixture.commit(in: lanes[0].directory, file: "notes.txt", String(repeating: "é", count: 4_000) + "\n")
        let cut = fixture.server.server.laneGit.diff(lanes[0], maxBytes: 1_001)
        XCTAssertTrue(cut.truncated)
        XCTAssertLessThanOrEqual(cut.diff.utf8.count, 1_001)
        XCTAssertFalse(cut.diff.contains("\u{FFFD}"))
        XCTAssertTrue(cut.stat.contains("notes.txt"), "the stat stays whole")

        // A gone lane has nothing to show.
        var gone = lanes[0]
        gone.directory += "-gone"
        XCTAssertEqual(fixture.server.server.laneGit.diff(gone, maxBytes: 1_000).diff, "")
    }

    func testDeletingAProjectRemovesOnlyItsMergedWorktrees() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id)])
        let clean = try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [], worktree: "clean")
        let busy = try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [], worktree: "busy")
        _ = try await fixture.start(project: project.id, config: config, lanes: clean)
        _ = try await fixture.start(project: project.id, config: config, lanes: busy)
        try fixture.commit(in: busy[0].directory, file: "work.txt", "work\n")

        guard case .deleted = try fixture.request(.delete(project: project.id)) else { return XCTFail() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: clean[0].directory))
        XCTAssertTrue(FileManager.default.fileExists(atPath: busy[0].directory), "unmerged work stays as a worktree")
        XCTAssertNoThrow(try fixture.server.server.catalog.repository(busy[0].worktree))
        XCTAssertNoThrow(try fixture.server.server.catalog.repository(api.id), "the linked repository stays")
    }

    func testOpeningALaneTabIsOptInAndPromotesExistingThreads() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id)])
        let lanes = try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [],
                                                         worktree: "readiness-review")
        let thread = try await fixture.start(project: project.id, config: config, lanes: lanes)

        // Default worktree threads stay inside the project with no sidebar tab of their own.
        XCTAssertTrue(fixture.server.server.tabs.snapshot().tabs(lanes[0].worktree).isEmpty)

        // Opening a thread without a lane is refused.
        let folderThread = try await fixture.start(project: project.id, config: config, lanes: [])
        XCTAssertEqual(try fixture.errorCode(.openThread(project: project.id, thread: folderThread)), .badRequest)

        // Requesting openLane on createThread without a worktree or repository is refused before starting.
        XCTAssertEqual(try fixture.errorCode(.createThread(ProjectThreadCreate(
            project: project.id, prompt: "Inspect", openLane: true))), .badRequest)

        // If the thread was open beside the coordinator in the project's tab, openThread moves it out.
        let projectTab = try XCTUnwrap(fixture.server.server.tabs.snapshot().tabs(project.id).first)
        let coordinatorPane = try XCTUnwrap(projectTab.panes.first)
        _ = try fixture.server.server.mutateTabs(TabIntent(mutation: .insertPane(
            Pane(content: .agent(session: thread, provider: .claude)), anchor: coordinatorPane.id, edge: .right)))

        guard case .thread(let opened) = try fixture.request(.openThread(project: project.id, thread: thread))
        else { return XCTFail() }
        XCTAssertEqual(opened.session, thread)
        let worktreeTabs = fixture.server.server.tabs.snapshot().tabs(lanes[0].worktree)
        XCTAssertEqual(worktreeTabs.count, 1)
        XCTAssertEqual(worktreeTabs[0].panes.map(\.content.agentSession), [thread])
        let projectPanesAfter = fixture.server.server.tabs.snapshot().tabs(project.id).flatMap(\.panes)
        XCTAssertFalse(projectPanesAfter.contains { $0.content.agentSession == thread },
                       "the conversation shows in one place, leaving the coordinator's side")

        // Calling openThread again is idempotent and does not duplicate the pane.
        guard case .thread = try fixture.request(.openThread(project: project.id, thread: thread)) else { return XCTFail() }
        XCTAssertEqual(fixture.server.server.tabs.snapshot().tabs(lanes[0].worktree).flatMap(\.panes).count, 1)

        // Coordinator and lane thread instructions explain opt-in worktree tabs without Home workarounds.
        let coordinatorContext = try XCTUnwrap(fixture.server.server.agents.repositoryContext(
            project.id, try XCTUnwrap(config.coordinatorSession)))
        let coordinatorText = AgentContext(place: .agentPane(agent: "c"), repository: coordinatorContext).text
        XCTAssertTrue(coordinatorText.contains("--open"))
        XCTAssertTrue(coordinatorText.contains("tab thread open"))
        let threadContext = try XCTUnwrap(fixture.server.server.agents.repositoryContext(lanes[0].worktree, thread))
        let threadText = AgentContext(place: .agentPane(agent: "t"), repository: threadContext).text
        XCTAssertTrue(threadText.contains("tab pane new simulator"))
    }

    func testDeletingAThreadPreservesAWorktreeSharedWithAnotherOpenThread() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id)])
        let ownedLane = try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [],
                                                            worktree: "readiness-review")
        let ownerThread = try await fixture.start(project: project.id, config: config, lanes: ownedLane)
        let sharedLane = try fixture.server.server.makeLanes(project: project.id, config: config,
                                                             repositories: [ownedLane[0].worktree], worktree: nil)
        XCTAssertFalse(sharedLane[0].owned)
        let survivingThread = try await fixture.start(project: project.id, config: config, lanes: sharedLane)

        // Force-deleting the duplicate owner thread must keep the worktree and surviving thread alive,
        // transferring worktree ownership to the surviving thread.
        guard case .threads = try fixture.request(.deleteThread(project: project.id, thread: ownerThread, force: true))
        else { return XCTFail() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ownedLane[0].directory))
        XCTAssertNoThrow(try fixture.server.server.catalog.repository(ownedLane[0].worktree))
        XCTAssertEqual(fixture.server.server.agents.snapshot(survivingThread)?.status, .idle)
        XCTAssertEqual(fixture.server.server.agents.lanes(of: survivingThread).first?.owned, true)

        // Once the surviving thread is deleted, the worktree is removed cleanly.
        guard case .threads = try fixture.request(.deleteThread(project: project.id, thread: survivingThread, force: true))
        else { return XCTFail() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownedLane[0].directory))
    }

    // MARK: Prepared worktrees

    func testAPreparedWorktreeBecomesTheNextLane() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id)])
        func lane(_ name: String) throws -> ProjectLane {
            try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [api.id], worktree: name)[0]
        }
        _ = try lane("first")
        try await fixture.waitForPrepared(PreparedWorktrees.perRepository)
        // The base moves on after its files were prepared.
        try fixture.commit(in: api.directory.rawValue, file: "later.txt", "later\n")
        let hidden = try GitTestRepo.git(api.directory.rawValue, "worktree", "list")
        XCTAssertTrue(hidden.contains(PreparedWorktrees.prefix))
        guard case .worktrees(let listed) = try fixture.git.perform(GitRequest(repository: api.id, action: .worktrees), client: ClientId())
        else { return XCTFail() }
        XCTAssertFalse(listed.contains { PreparedWorktrees.isPrepared($0.directory.rawValue) }, "Tab lists only real worktrees")

        let inodes = try fixture.preparedFolders(api).compactMap { GitService.identity($0)?.inode }
        XCTAssertEqual(inodes.count, PreparedWorktrees.perRepository)
        let second = try lane("feature/second")
        XCTAssertTrue(inodes.contains(try XCTUnwrap(GitService.identity(second.directory)).inode), "a prepared folder itself moved into place")
        XCTAssertEqual(try GitTestRepo.git(second.directory, "branch", "--show-current"), "feature/second\n")
        XCTAssertEqual(try GitTestRepo.git(second.directory, "rev-parse", "HEAD"), try GitTestRepo.git(api.directory.rawValue, "rev-parse", "main"))
        XCTAssertEqual(try String(contentsOfFile: second.directory + "/later.txt", encoding: .utf8), "later\n")
        XCTAssertEqual(try GitTestRepo.git(second.directory, "status", "--porcelain"), "")
        XCTAssertEqual(try GitTestRepo.git(second.directory, "config", GitRepository.baseKey("feature/second")), "main\n")

        // It merges and goes like any other.
        try fixture.commit(in: second.directory, file: "work.txt", "work\n")
        let thread = try await fixture.start(project: project.id, config: config, lanes: [second])
        guard case .merged(let outcomes, _) = try fixture.request(.mergeThread(project: project.id, thread: thread, clean: true))
        else { return XCTFail() }
        XCTAssertEqual(outcomes.map(\.result), [.merged])
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.directory))
        XCTAssertTrue(FileManager.default.fileExists(atPath: api.directory.rawValue + "/work.txt"))
    }

    func testABrokenPreparedWorktreeFallsBackAndKeepsAnExistingBranch() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id)])
        func lane(_ name: String) throws -> ProjectLane {
            try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [api.id], worktree: name)[0]
        }
        _ = try lane("first")
        try await fixture.waitForPrepared(PreparedWorktrees.perRepository)
        for folder in try fixture.preparedFolders(api) { try FileManager.default.removeItem(atPath: folder) }
        let second = try lane("second")
        XCTAssertEqual(try GitTestRepo.git(second.directory, "branch", "--show-current"), "second\n")
        XCTAssertEqual(try GitTestRepo.git(second.directory, "status", "--porcelain"), "")

        // A branch made behind Tab's back survives the claim that trips over it.
        try await fixture.waitForPrepared(PreparedWorktrees.perRepository)
        try GitTestRepo.git(api.directory.rawValue, "branch", "theirs")
        let empty = fixture.server.root.appendingPathComponent("claim").path
        try FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: false)
        let head = try GitTestRepo.git(api.directory.rawValue, "rev-parse", "main").trimmingCharacters(in: .newlines)
        XCTAssertFalse(fixture.git.prepared.claim(repository: api.directory.rawValue, branch: "theirs", base: "main", commit: head, target: empty))
        XCTAssertEqual(try GitTestRepo.git(api.directory.rawValue, "branch", "--list", "theirs"), "  theirs\n")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: empty), [])
    }

    func testARepositoryWithACheckoutHookIsNeverPrepared() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let hook = api.directory.rawValue + "/.git/hooks/post-checkout"
        try FileManager.default.createDirectory(atPath: (hook as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "#!/bin/sh\npwd > \"$PWD/.hooked\"\n".write(toFile: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id)])
        for name in ["first", "second"] {
            let lane = try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [api.id], worktree: name)[0]
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(fixture.git.prepared.waiting, 0)
            XCTAssertTrue(try String(contentsOfFile: lane.directory + "/.hooked", encoding: .utf8).contains("/\(name)"),
                          "the hook ran in the lane's own folder")
        }
    }

    func testWorktreesAStoppedServerPreparedAreRemovedButClaimedOnesStay() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let root = fixture.server.root.path
        // A process that is gone, and this one.
        let dead = try ProcessRunner.run("/bin/sh", ["-c", "echo $$"]).stdoutText.trimmingCharacters(in: .newlines)
        let (abandoned, claimed) = ("\(root)/\(PreparedWorktrees.prefix)\(dead)-aaaa", "\(root)/\(PreparedWorktrees.prefix)\(dead)-bbbb")
        let ours = "\(root)/\(PreparedWorktrees.prefix)\(getpid())-cccc"
        for path in [abandoned, claimed, ours] { try GitTestRepo.git(api.directory.rawValue, "worktree", "add", "--detach", path) }
        try GitTestRepo.git(api.directory.rawValue, "worktree", "move", claimed, root + "/lane")
        fixture.git.prepared.removeAbandoned(in: api.directory.rawValue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root + "/lane/README.md"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ours))
    }

    // MARK: Bases that move

    func testAnAgentIsRefusedALaneFromABaseFarBehindItsRemote() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let directory = api.directory.rawValue
        let remote = fixture.server.root.appendingPathComponent("remote.git").path
        try GitTestRepo.git(directory, "clone", "-q", "--bare", directory, remote)
        try GitTestRepo.git(directory, "remote", "add", "origin", remote)
        for number in 0...ProjectLaneGit.staleAfter {
            try GitTestRepo.git(directory, "commit", "-q", "--allow-empty", "-m", "Change \(number)")
        }
        try GitTestRepo.git(directory, "push", "-q", "-u", "origin", "main")
        try GitTestRepo.git(directory, "reset", "-q", "--hard", "HEAD~\(ProjectLaneGit.staleAfter)")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id)])
        func lane(_ name: String, refuses: Bool = true) throws -> ProjectLane {
            try fixture.server.server.makeLanes(project: project.id, config: config, repositories: [api.id],
                                                worktree: name, refusesStaleBase: refuses)[0]
        }
        XCTAssertNoThrow(try lane("recent"), "twenty commits behind is close enough")

        try GitTestRepo.git(directory, "reset", "-q", "--hard", "HEAD~1")
        XCTAssertThrowsError(try lane("old")) { error in
            let message = (error as? ServiceError)?.message ?? ""
            XCTAssertTrue(message.contains("21 commits behind origin/main") && message.contains("pull --ff-only"), message)
        }
        XCTAssertFalse(try GitTestRepo.git(directory, "branch", "--list", "old").contains("old"), "nothing was made")
        let old = try lane("old", refuses: false)
        XCTAssertEqual(fixture.server.server.laneGit.status(old).baseBehind, 21)
        // Following the advice is enough.
        try GitTestRepo.git(directory, "pull", "-q", "--ff-only")
        XCTAssertNoThrow(try lane("new"))
    }

    func testTheRemoteBranchIsFetchedInTheBackgroundWithoutTouchingTheBase() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let directory = api.directory.rawValue
        let remote = fixture.server.root.appendingPathComponent("remote.git").path
        try GitTestRepo.git(directory, "clone", "-q", "--bare", directory, remote)
        try GitTestRepo.git(directory, "remote", "add", "origin", remote)
        try GitTestRepo.git(directory, "push", "-q", "-u", "origin", "main")
        let other = fixture.server.root.appendingPathComponent("other").path
        try GitTestRepo.git(directory, "clone", "-q", remote, other)
        try GitTestRepo.git(other, "-c", "user.name=T", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "Theirs")
        try GitTestRepo.git(other, "push", "-q", "origin", "main")
        let base = try GitTestRepo.git(directory, "rev-parse", "main")
        let theirs = try GitTestRepo.git(other, "rev-parse", "main")

        fixture.server.server.refreshUpstream(of: api.id, base: "main")
        var fetched = ""
        for _ in 0..<300 where fetched != theirs {
            try await Task.sleep(for: .milliseconds(20))
            fetched = try GitTestRepo.git(directory, "rev-parse", "origin/main")
        }
        XCTAssertEqual(fetched, theirs)
        XCTAssertEqual(try GitTestRepo.git(directory, "rev-parse", "main"), base)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory + "/.git/FETCH_HEAD"))

        let fetches = UpstreamFetches()
        let now = Date()
        XCTAssertTrue(fetches.isDue("key", common: remote, now: now))
        XCTAssertFalse(fetches.isDue("key", common: remote, now: now + UpstreamFetches.interval - 1))
        XCTAssertTrue(fetches.isDue("key", common: remote, now: now + UpstreamFetches.interval))
    }

    func testAThreadHearsOnceOfBaseChangesToItsOwnFiles() async throws {
        let fixture = try Fixture()
        let api = try fixture.repository("api")
        let (project, config) = try fixture.project(links: [ProjectRepositoryLink(repository: api.id)])
        let server = fixture.server.server
        let lanes = try server.makeLanes(project: project.id, config: config, repositories: [api.id], worktree: "feature")
        let thread = try await fixture.start(project: project.id, config: config, lanes: lanes)
        func note() -> String? {
            server.noteLaneDrift(thread)
            return server.laneDriftNotes.take(thread)
        }
        try fixture.commit(in: lanes[0].directory, file: "README.md", "mine\n")
        try fixture.commit(in: api.directory.rawValue, file: "other.txt", "unrelated\n")
        XCTAssertNil(note(), "a change elsewhere isn't worth a word")
        try fixture.commit(in: api.directory.rawValue, file: "README.md", "theirs\n")
        let told = try XCTUnwrap(note())
        XCTAssertTrue(told.contains("`README.md`") && told.contains("2 new commits") && !told.contains("other.txt"), told)
        XCTAssertNil(note(), "told once for each time the base moves")
        try fixture.commit(in: api.directory.rawValue, file: "README.md", "theirs again\n")
        XCTAssertNotNil(note())
    }

    // MARK: Following projects

    func testAClientIsSentOnlyTheThreadsThatChanged() async throws {
        let fixture = try Fixture()
        let (project, config) = try fixture.project(links: [])
        _ = try fixture.project(links: [])
        let first = try await fixture.start(project: project.id, config: config, lanes: [])
        let second = try await fixture.start(project: project.id, config: config, lanes: [])
        func sync(_ cursor: String?) throws -> ProjectSync {
            guard case .sync(let sync) = try fixture.request(.sync(cursor: cursor)) else { throw CoreTestError.unexpected("no sync") }
            return sync
        }
        var client = ProjectSyncState()
        let everything = try sync(nil)
        XCTAssertTrue(everything.full)
        XCTAssertEqual(everything.projects.count, 2)
        client.apply(everything)
        XCTAssertEqual(Set(client.threads[project.id]?.map(\.id) ?? []), [first, second])
        XCTAssertTrue(try sync(client.cursor).isEmpty)

        fixture.setStatus(first, .working)
        let changed = try sync(client.cursor)
        XCTAssertEqual(changed.threads.map(\.project), [project.id])
        XCTAssertEqual(changed.threads.first?.changed.map(\.id), [first])
        XCTAssertTrue(changed.projects.isEmpty)

        // Edits agents make to the project's files count too, and a client left behind catches up in one go.
        try fixture.server.server.projectStore.writeMemory(project.id, name: ProjectFile.mainMemory, content: "Decided")
        _ = try sync(changed.cursor)
        _ = try fixture.request(.deleteThread(project: project.id, thread: second, force: true))
        let caughtUp = try sync(client.cursor)
        XCTAssertFalse(caughtUp.full)
        client.apply(caughtUp)
        XCTAssertEqual(client.projects[project.id]?.memory, "Decided")
        XCTAssertEqual(client.threads[project.id]?.map(\.id), [first])
        XCTAssertEqual(client.threads[project.id]?.first?.status, .working)
        XCTAssertTrue(try sync("another-server-1").full, "a cursor the server doesn't know gets everything")
    }
}

/// A server with Git, a desktop client and Git repositories in its temporary profile.
private final class Fixture {
    let server: CoreTestServer
    let client: CoreTestClient
    let git: GitService

    init() throws {
        server = try CoreTestServer()
        // The user's own settings could put worktrees anywhere; these stay in the profile.
        git = GitService(repositories: server.server, events: server.server, lookup: .system,
                             commands: BranchCommandRunner(userFile: server.root.appendingPathComponent("user-settings.json")))
        server.server.install(ServerServices(git: git, worktreeGuard: git.operationGuard))
        client = try server.connect()
    }

    /// Waits until `count` worktrees are ready to be claimed.
    func waitForPrepared(_ count: Int) async throws {
        for _ in 0..<500 where git.prepared.waiting != count { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(git.prepared.waiting, count)
    }

    func preparedFolders(_ repository: RepositoryDescriptor) throws -> [String] {
        try GitTestRepo.git(repository.directory.rawValue, "worktree", "list", "--porcelain").split(separator: "\n")
            .filter { $0.hasPrefix("worktree ") && $0.contains(PreparedWorktrees.prefix) }.map { String($0.dropFirst(9)) }
    }

    /// A repository on `main` with one commit, in the catalog.
    func repository(_ name: String) throws -> RepositoryDescriptor {
        let directory = server.root.appendingPathComponent("repos/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try GitTestRepo.initialize(directory.path)
        try commit(in: directory.path, file: "README.md", "base\n")
        let descriptor = RepositoryDescriptor(directory: ServerPath(directory.path), name: name)
        _ = try server.server.mutateRepository(RepositoryIntent(mutation: .create(descriptor)))
        return try server.server.catalog.repository(descriptor.id)
    }

    func project(links: [ProjectRepositoryLink], only: Bool = false) throws -> (RepositoryDescriptor, ProjectConfig) {
        guard case .created(let project, let snapshot) = try request(.create(ProjectCreate(
            name: "Vitruve", repositories: links, onlyLinkedRepositories: only)))
        else { throw CoreTestError.unexpected("no project") }
        return (project, snapshot.config)
    }

    /// Starts a thread working in `lanes` under the coordinator, idle until a message.
    func start(project: ProjectId, config: ProjectConfig, lanes: [ProjectLane]) async throws -> SessionId {
        try await server.server.agents.start(AgentProjectStart(project: project, lanes: lanes, provider: .claude,
                                                               parent: config.coordinatorSession, title: "Lane")).session
    }

    func setStatus(_ session: SessionId, _ status: AgentChatStatus) {
        let agents = server.server.agents
        agents.queue.sync { agents.entries[session]?.snapshot.status = status }
    }

    func commit(in directory: String, file: String, _ content: String) throws {
        try content.write(toFile: directory + "/" + file, atomically: true, encoding: .utf8)
        try GitTestRepo.git(directory, "add", "-A")
        try GitTestRepo.git(directory, "commit", "-q", "-m", "Change \(file)")
    }

    func request(_ request: ProjectRequest) throws -> ProjectReply {
        let reply = try client.request(.project(request))
        guard case .project(let result) = reply else { throw CoreTestError.unexpected("\(reply)") }
        return result
    }

    func errorCode(_ request: ProjectRequest) throws -> ErrorCode? {
        let reply = try client.request(.project(request))
        guard case .error(let error) = reply else { return nil }
        return error.code
    }
}
