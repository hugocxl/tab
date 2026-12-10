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
                      coordinatorEffort: .high, threadProvider: .codex, threadProviderID: "work",
                      threadModel: "gpt-5", threadAuto: true, autoContinueOnReset: true,
                      createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 2))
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
        let requests: [ProjectRequest] = [
            .create(ProjectCreate(name: "Beta", description: "Ship it", threadProvider: .codex, autoContinueOnReset: true)),
            .list,
            .read(project: project),
            .update(ProjectUpdate(project: project, name: "Gamma", clearIcon: true, archived: true)),
            .update(ProjectUpdate(project: project, threadAuto: false)),
            .delete(project: project),
            .listThreads(project: project),
            .createThread(ProjectThreadCreate(project: project, title: "Survey", prompt: "Read the code",
                                              provider: .claude, effort: .low)),
            .readFile(project: project, kind: .memory, name: "MEMORY.md"),
            .writeMemory(project: project, name: "risks.md", content: "None yet"),
            .deleteFile(project: project, kind: .contextFile, name: "spec.pdf"),
            .uploadContextFile(project: project, name: "spec.pdf", data: Data([1, 2, 3])),
            .importContextUpload(project: project, uploadPath: "/tmp/uploads/spec.pdf", name: "spec.pdf"),
        ]
        for request in requests {
            roundTrip(request)
            roundTrip(RequestBody.project(request))
            XCTAssertNoThrow(try request.validate(), "\(request)")
        }
        let thread = ProjectThread(id: SessionId(), title: "Survey", provider: .codex, status: .working,
                                   attention: .finished, note: "Halfway", turnCount: 2)
        let replies: [ProjectReply] = [
            .created(project: RepositoryDescriptor(id: project, directory: "/p/beta", name: "Beta", kind: .project),
                     snapshot: snapshot),
            .list([snapshot]),
            .snapshot(snapshot),
            .deleted(project),
            .threads([thread]),
            .thread(AgentChatSnapshot(session: SessionId(), repository: project, provider: .claude)),
            .fileContent(name: "MEMORY.md", data: Data("Remember".utf8)),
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
        XCTAssertFalse(minimal.autoContinueOnReset)
        XCTAssertFalse(minimal.threadAuto)
        XCTAssertFalse(minimal.archived)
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
        refused(.writeMemory(project: project, name: "big.md", content: String(repeating: "a", count: 512_001)))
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
    }
}
