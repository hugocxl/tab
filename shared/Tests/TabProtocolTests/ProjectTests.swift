import Foundation
import XCTest
@testable import TabProtocol

final class ProjectTests: XCTestCase {
    private func roundTrip<T: Codable & Equatable>(_ value: T, file: StaticString = #filePath, line: UInt = #line) {
        do {
            let data = try WireJSON.encode(value)
            XCTAssertEqual(try WireJSON.decode(T.self, from: data), value, file: file, line: line)
        } catch {
            XCTFail("\(error)", file: file, line: line)
        }
    }

    private let project = RepositoryId()

    private var config: ProjectConfig {
        ProjectConfig(project: project, name: "Beta", icon: "flag", description: "Ship it", instructions: "Be brief.",
                      coordinatorSession: SessionId(), coordinatorProvider: .claude, coordinatorModel: "opus",
                      coordinatorEffort: .high, coordinatorAutoResetTokens: 200_000, threadProvider: .codex,
                      threadProviderID: "work", threadModel: "gpt-5", routing: .dynamicDefault,
                      repositories: [ProjectRepositoryLink(repository: RepositoryId(), note: "Backend", baseBranch: "main")],
                      onlyLinkedRepositories: true, createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 2))
    }

    func testProjectsOfTheNewKindRoundTripAndOlderBuildsKeepThem() throws {
        let descriptor = RepositoryDescriptor(directory: "/p/beta", name: "Beta", kind: .project)
        roundTrip(descriptor)
        XCTAssertTrue(descriptor.isProject)
        XCTAssertFalse(RepositoryDescriptor(directory: "/p/x", name: "X", kind: .worktree).isProject)
        XCTAssertEqual(RepositoryKind(rawValue: "project"), .project)
        XCTAssertTrue(RepositoryKind.project.isKnown)
        XCTAssertNoThrow(try RepositoryMutation.create(descriptor).validate())
        XCTAssertEqual(Topic(rawValue: "projects"), .projects)
        roundTrip(EventBody.changed(topic: .projects, revision: 7))
    }

    func testRequestsAndRepliesRoundTrip() {
        let file = ProjectFile(name: "spec.pdf", size: 3, modifiedAt: Date(timeIntervalSince1970: 3), kind: .contextFile)
        let snapshot = ProjectSnapshot(revision: 4, config: config, memory: "Remember", memoryFiles: [],
                                       contextFiles: [file], totalBytes: 11)
        let routing = ProjectModelRouting(
            mode: .dynamic, allowedProviders: ["claude-work", "codex"],
            profiles: ["deep": [ProjectModelTarget(provider: .claude, providerID: "claude-work", model: "opus", effort: .high)]],
            defaultProfile: .balanced, softUsageThreshold: 85, rateLimitPolicy: .failoverThenWait)
        let requests: [ProjectRequest] = [
            .create(ProjectCreate(name: "Beta", description: "Ship it", threadProvider: .codex, routing: routing)),
            .list,
            .sync(cursor: nil),
            .sync(cursor: "1f-3"),
            .read(project: project),
            .update(ProjectUpdate(project: project, name: "Gamma", clearIcon: true, clearCoordinatorProvider: true,
                                  coordinatorAutoResetTokens: 250_000, clearThreadProvider: true, routing: routing, archived: true)),
            .update(ProjectUpdate(project: project, clearCoordinatorAutoResetTokens: true)),
            .update(ProjectUpdate(project: project, routing: ProjectModelRouting(mode: .fixed))),
            .update(ProjectUpdate(project: project, repositories: [ProjectRepositoryLink(repository: RepositoryId())],
                                  onlyLinkedRepositories: false)),
            .delete(project: project),
            .listThreads(project: project),
            .createThread(ProjectThreadCreate(project: project, title: "Survey", prompt: "Read the code",
                                              provider: .claude, effort: .low, profile: .deep,
                                              excludeProviders: ["claude-personal"], group: "batch-1",
                                              groupSize: 3, notify: .onAllDone, repositories: [RepositoryId(), RepositoryId()],
                                              worktree: "invoice-export", openLane: true, reportToCoordinator: true, allowStaleBase: true,
                                              after: [SessionId()], check: "swift test", mergesWhenDone: true)),
            .startThread(project: project, thread: SessionId()),
            .compareThreads(project: project, title: "Compare", prompt: "Review auth",
                            providers: ["claude", "codex"], model: "gpt-5", effort: .high, group: "cmp-1",
                            notify: .onFailureOrAllDone, repositories: [], worktree: "auth", allowStaleBase: true),
            .compareThreads(project: project, title: nil, prompt: "Review auth", providers: ["claude", "codex"],
                            model: nil, effort: nil, group: nil, notify: nil, repositories: [], worktree: nil),
            .deleteThread(project: project, thread: SessionId(), force: true),
            .threadDiff(project: project, thread: SessionId()),
            .sendThread(project: project, thread: SessionId(), prompt: "Now add tests", profile: .review,
                        provider: .codex, providerID: "codex-work", model: "gpt-5", effort: .medium,
                        excludeProviders: ["claude-personal"]),
            .sendThread(project: project, thread: SessionId(), prompt: "Carry on", profile: nil, provider: nil,
                        providerID: nil, model: nil, effort: nil, excludeProviders: nil),
            .archiveThread(project: project, thread: SessionId(), archived: true),
            .laneStatus(project: project, thread: SessionId()),
            .mergeThread(project: project, thread: SessionId(), clean: true),
            .cleanThread(project: project, thread: SessionId(), force: false),
            .openThread(project: project, thread: SessionId()),
            .resetCoordinator(project: project, carrySummary: true),
            .readFile(project: project, kind: .memory, name: "MEMORY.md"),
            .writeMemory(project: project, name: "risks.md", content: "None yet"),
            .appendMemory(project: project, name: "MEMORY.md", content: "- Decision 1"),
            .deleteFile(project: project, kind: .contextFile, name: "spec.pdf"),
            .uploadContextFile(project: project, name: "spec.pdf", data: Data([1, 2, 3])),
            .importContextUpload(project: project, uploadPath: "/tmp/uploads/spec.pdf", name: "spec.pdf"),
        ]
        for request in requests {
            roundTrip(request)
            roundTrip(RequestBody.project(request))
            XCTAssertNoThrow(try request.validate(), "\(request)")
        }
        let lane = ProjectLane(repository: RepositoryId(), worktree: RepositoryId(), name: "invoice-export",
                               directory: "/tmp/wt", branch: "invoice-export", base: "main", owned: true)
        let thread = ProjectThread(id: SessionId(), title: "Survey", provider: .codex, status: .working,
                                   attention: .finished, note: "Halfway", turnCount: 2, archived: true,
                                   profile: .review, routingReason: "review · codex", group: "batch-1",
                                   lanes: [lane], parent: SessionId(), phase: .checking)
        let replies: [ProjectReply] = [
            .created(project: RepositoryDescriptor(id: project, directory: "/p/beta", name: "Beta", kind: .project),
                     snapshot: snapshot),
            .list([snapshot]),
            .sync(ProjectSync(cursor: "1f-4", full: false, projects: [snapshot], removed: [ProjectId()],
                              threads: [.init(project: project, changed: [thread], removed: [SessionId()])])),
            .snapshot(snapshot),
            .deleted(project),
            .threads([thread]),
            .thread(AgentChatSnapshot(session: SessionId(), repository: project, provider: .claude)),
            .fileContent(name: "MEMORY.md", data: Data("Remember".utf8)),
            .lanes([ProjectLaneStatus(lane: lane, exists: true, ahead: 2, behind: 1, changedFiles: 3, uncommitted: 0)]),
            .merged(outcomes: [ProjectMergeOutcome(repository: lane.repository, name: "api", branch: "invoice-export",
                                                   base: "main", result: .conflicts, files: ["a.swift"])],
                    threads: [thread]),
            .diff([ProjectLaneDiff(repository: lane.repository, name: "api", branch: "invoice-export", base: "main",
                                   stat: " a.swift | 2 +-", diff: "@@ -1 +1 @@\n-a\n+b\n", truncated: true)]),
            .diff([]),
        ]
        for reply in replies {
            roundTrip(reply)
            roundTrip(ReplyBody.project(reply))
            XCTAssertNoThrow(try reply.validate(), "\(reply)")
        }
    }

    func testSettingsFromOtherBuildsLoad() throws {
        // An older build's file, without most fields.
        let minimal = try WireJSON.decode(ProjectConfig.self, from: Data(#"{"project":"\#(project)","name":"Old"}"#.utf8))
        XCTAssertEqual(minimal.name, "Old")
        XCTAssertEqual(minimal.description, "")
        XCTAssertEqual(minimal.routing, ProjectModelRouting())
        XCTAssertFalse(minimal.autoContinueOnReset)
        XCTAssertFalse(minimal.threadAuto)
        XCTAssertFalse(minimal.archived)
        XCTAssertEqual(minimal.repositories, [])
        XCTAssertFalse(minimal.onlyLinkedRepositories)
        XCTAssertNil(minimal.coordinatorSession)
        // The same through a plain decoder, as the server reads its own files.
        XCTAssertEqual(try JSONDecoder().decode(ProjectConfig.self,
                                                from: Data(#"{"project":"\#(project)","name":"Old"}"#.utf8)), minimal)
        // A newer build's provider and fields don't stop it loading.
        let newer = try JSONDecoder().decode(ProjectConfig.self, from: Data(
            #"{"project":"\#(project)","name":"New","coordinatorProvider":"future","threadProvider":"codex","later":1}"#.utf8))
        XCTAssertNil(newer.coordinatorProvider)
        XCTAssertEqual(newer.threadProvider, .codex)
        let create = try JSONDecoder().decode(ProjectCreate.self, from: Data(#"{"name":"Plain"}"#.utf8))
        XCTAssertEqual(create, ProjectCreate(name: "Plain"))
        let update = try JSONDecoder().decode(ProjectUpdate.self, from: Data(#"{"project":"\#(project)"}"#.utf8))
        XCTAssertEqual(update, ProjectUpdate(project: project))
        XCTAssertNil(update.routing)
    }

    func testRoutingIsTheOneSourceOfAutoAndContinueSettings() throws {
        var config = config
        XCTAssertTrue(config.threadAuto)
        XCTAssertTrue(config.autoContinueOnReset)
        config.routing.mode = .fixed
        config.routing.rateLimitPolicy = .stop
        XCTAssertFalse(config.threadAuto)
        XCTAssertFalse(config.autoContinueOnReset)
        config.routing.rateLimitPolicy = .waitForReset
        XCTAssertTrue(config.autoContinueOnReset)
        // Only `routing` is written: the derived settings never reach the file or the wire.
        let json = try XCTUnwrap(String(data: try WireJSON.encode(config), encoding: .utf8))
        XCTAssertFalse(json.contains("threadAuto"))
        XCTAssertFalse(json.contains("autoContinueOnReset"))
        XCTAssertTrue(json.contains("routing"))
        roundTrip(config)
        // A create without routing takes the fixed default.
        XCTAssertEqual(ProjectCreate(name: "Plain").routing, ProjectModelRouting())
    }

    func testValidationBoundsTextAndRefusesUnsafeNames() {
        func refused(_ request: ProjectRequest, _ code: ErrorCode = .badRequest, line: UInt = #line) {
            XCTAssertThrowsError(try request.validate(), line: line) { XCTAssertEqual($0 as? ErrorCode, code, line: line) }
        }
        refused(.create(ProjectCreate(name: "")))
        refused(.create(ProjectCreate(name: "   ")))
        refused(.create(ProjectCreate(name: String(repeating: "a", count: 121))))
        XCTAssertNoThrow(try ProjectRequest.create(ProjectCreate(name: String(repeating: "a", count: 120))).validate())
        refused(.create(ProjectCreate(name: "Line\nbreak")))
        refused(.create(ProjectCreate(name: "Ok", description: String(repeating: "a", count: 8_001))))
        refused(.create(ProjectCreate(name: "Ok", instructions: String(repeating: "a", count: 16_001))))
        refused(.update(ProjectUpdate(project: project, name: "")))
        refused(.createThread(ProjectThreadCreate(project: project, prompt: " ")))
        refused(.createThread(ProjectThreadCreate(project: project, prompt: "ok", excludeProviders: ["bad id"])))
        func compare(providers: [String] = ["claude", "codex"], model: String? = nil,
                     effort: AgentReasoningEffort? = nil) -> ProjectRequest {
            .compareThreads(project: project, title: nil, prompt: "ok", providers: providers, model: model,
                            effort: effort, group: nil, notify: nil, repositories: [], worktree: nil)
        }
        refused(compare(providers: ["claude"]))
        refused(compare(providers: ["claude", "claude"]))
        refused(compare(model: String(repeating: "m", count: ProjectConfig.maxToken + 1)))
        refused(compare(model: "bad\nmodel"))
        refused(compare(effort: AgentReasoningEffort(rawValue: "")))
        XCTAssertNoThrow(try compare(model: "opus", effort: .high).validate())
        for size in [0, -1, ProjectThreadCreate.maxGroupSize + 1] {
            refused(.createThread(ProjectThreadCreate(project: project, prompt: "ok", group: "g", groupSize: size)))
        }
        XCTAssertNoThrow(try ProjectThreadCreate(project: project, prompt: "ok", group: "g", groupSize: 1).validate())
        XCTAssertNoThrow(try ProjectThreadCreate(project: project, prompt: "ok", group: "g",
                                                 groupSize: ProjectThreadCreate.maxGroupSize).validate())
        func send(prompt: String = "ok", providerID: String? = nil, model: String? = nil,
                  effort: AgentReasoningEffort? = nil, excluding: [String]? = nil) -> ProjectRequest {
            .sendThread(project: project, thread: SessionId(), prompt: prompt, profile: nil, provider: nil,
                        providerID: providerID, model: model, effort: effort, excludeProviders: excluding)
        }
        refused(send(prompt: " "))
        refused(send(prompt: String(repeating: "a", count: Limits.maxInput + 1)))
        refused(send(providerID: "bad\nid"))
        refused(send(model: String(repeating: "m", count: ProjectConfig.maxToken + 1)))
        refused(send(effort: AgentReasoningEffort(rawValue: "")))
        refused(send(excluding: ["bad id"]))
        refused(send(excluding: (0...32).map { "p\($0)" }))
        XCTAssertNoThrow(try send(providerID: "codex-work", model: "gpt-5", effort: .low, excluding: ["claude"]).validate())
        let repo = RepositoryId()
        refused(.createThread(ProjectThreadCreate(project: project, prompt: "ok", repositories: [repo, repo])))
        for branch in ["", "-x", "a b", "a..b", "a~1", "x.lock", "/a", "a/", "a//b", "a@{1}", "a:b"] {
            refused(.createThread(ProjectThreadCreate(project: project, prompt: "ok", worktree: branch)))
        }
        XCTAssertNoThrow(try ProjectThreadCreate(project: project, prompt: "ok", worktree: "feat/invoice-2").validate())
        refused(.update(ProjectUpdate(project: project, repositories: [ProjectRepositoryLink(repository: repo),
                                                                       ProjectRepositoryLink(repository: repo)])))
        refused(.update(ProjectUpdate(project: project, repositories: (0...ProjectConfig.maxRepositories).map { _ in
            ProjectRepositoryLink(repository: RepositoryId())
        })))
        refused(.update(ProjectUpdate(project: project, repositories: [ProjectRepositoryLink(repository: repo, baseBranch: "a b")])))
        refused(.update(ProjectUpdate(project: project, routing: ProjectModelRouting(softUsageThreshold: 0))))
        refused(.create(ProjectCreate(name: "Ok", coordinatorAutoResetTokens: 49_999)))
        refused(.create(ProjectCreate(name: "Ok", coordinatorAutoResetTokens: 1_000_001)))
        refused(.update(ProjectUpdate(project: project, coordinatorAutoResetTokens: 10_000)))
        XCTAssertNoThrow(try ProjectRequest.update(ProjectUpdate(project: project, coordinatorAutoResetTokens: 50_000)).validate())
        XCTAssertNoThrow(try ProjectRequest.update(ProjectUpdate(project: project, coordinatorAutoResetTokens: 1_000_000)).validate())
        refused(.writeMemory(project: project, name: "big.md", content: String(repeating: "a", count: 512_001)))
        refused(.appendMemory(project: project, name: "../escape.md", content: "hi"), .badPath)
        refused(.uploadContextFile(project: project, name: "big.bin", data: Data(count: Limits.maxFileBytes + 1)))
        refused(.importContextUpload(project: project, uploadPath: "relative/path", name: "ok.txt"), .badPath)
        for name in ["", "..", ".", "../x", "a/b", "a\\b", "x..y", ".hidden", "nul\u{0}", "tab\t", " lead",
                     String(repeating: "a", count: 256)] {
            refused(.readFile(project: project, kind: .contextFile, name: name), .badPath)
            refused(.writeMemory(project: project, name: name, content: ""), .badPath)
            refused(.deleteFile(project: project, kind: .memory, name: name), .badPath)
            refused(.uploadContextFile(project: project, name: name, data: Data()), .badPath)
        }
        XCTAssertNoThrow(try ProjectFile.validateName(String(repeating: "a", count: 255)))
        XCTAssertNoThrow(try ProjectFile.validateName("Résumé 2026.pdf"))
        XCTAssertThrowsError(try ProjectReply.fileContent(name: "x", data: Data(count: Limits.maxFileBytes + 1)).validate())
        func laneDiff(stat: String = "", diff: String = "") -> ProjectLaneDiff {
            ProjectLaneDiff(repository: repo, name: "api", stat: stat, diff: diff)
        }
        // The byte bound covers every repository's stat and diff together.
        let half = Limits.maxFileBytes / 2
        XCTAssertNoThrow(try ProjectReply.diff([laneDiff(diff: String(repeating: "a", count: half)),
                                                laneDiff(diff: String(repeating: "a", count: half))]).validate())
        XCTAssertThrowsError(try ProjectReply.diff([laneDiff(stat: "s", diff: String(repeating: "a", count: half)),
                                                    laneDiff(diff: String(repeating: "a", count: half))]).validate())
        XCTAssertThrowsError(try ProjectReply.diff((0...ProjectConfig.maxRepositories).map { _ in laneDiff() }).validate())
    }
}
