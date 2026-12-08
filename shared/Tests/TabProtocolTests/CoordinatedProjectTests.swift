import Foundation
import XCTest
@testable import TabProtocol

final class CoordinatedProjectTests: XCTestCase {
    private func roundTrip<T: Codable & Equatable>(_ value: T, file: StaticString = #filePath, line: UInt = #line) {
        do {
            let data = try WireJSON.encode(value)
            XCTAssertEqual(try WireJSON.decode(T.self, from: data), value, file: file, line: line)
        } catch {
            XCTFail("\(error)", file: file, line: line)
        }
    }

    private let project = ProjectId()

    private var config: CoordinatedProjectConfig {
        CoordinatedProjectConfig(project: project, name: "Beta", icon: "flag", description: "Ship it", instructions: "Be brief.",
                                 coordinatorSession: SessionId(), coordinatorProvider: .claude, coordinatorModel: "opus",
                                 coordinatorEffort: .high, threadProvider: .codex, threadProviderID: "work",
                                 threadModel: "gpt-5", autoContinueOnReset: true,
                                 createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 2))
    }

    func testProjectsOfTheNewKindRoundTripAndOlderBuildsKeepThem() throws {
        let descriptor = ProjectDescriptor(directory: "/p/beta", name: "Beta", kind: .coordinated)
        roundTrip(descriptor)
        XCTAssertTrue(descriptor.isCoordinated)
        XCTAssertFalse(ProjectDescriptor(directory: "/p/x", name: "X", kind: .worktree).isCoordinated)
        XCTAssertEqual(ProjectKind(rawValue: "coordinated"), .coordinated)
        XCTAssertTrue(ProjectKind.coordinated.isKnown)
        XCTAssertNoThrow(try ProjectMutation.create(descriptor).validate())
        XCTAssertTrue(Feature.all.contains(.coordinatedProjects))
        XCTAssertEqual(Topic(rawValue: "coordinatedProjects"), .coordinatedProjects)
        roundTrip(EventBody.changed(topic: .coordinatedProjects, revision: 7))
    }

    func testRequestsAndRepliesRoundTrip() {
        let file = CoordinatedProjectFile(name: "spec.pdf", size: 3, modifiedAt: Date(timeIntervalSince1970: 3), kind: .contextFile)
        let snapshot = CoordinatedProjectSnapshot(revision: 4, config: config, memory: "Remember", memoryFiles: [],
                                                  contextFiles: [file], totalBytes: 11)
        let requests: [CoordinatedProjectRequest] = [
            .create(CoordinatedProjectCreate(name: "Beta", description: "Ship it", threadProvider: .codex, autoContinueOnReset: true)),
            .list,
            .read(project: project),
            .update(CoordinatedProjectUpdate(project: project, name: "Gamma", clearIcon: true, archived: true)),
            .delete(project: project),
            .listThreads(project: project),
            .createThread(CoordinatedProjectThreadCreate(project: project, title: "Survey", prompt: "Read the code",
                                                         provider: .claude, effort: .low)),
            .readFile(project: project, kind: .memory, name: "MEMORY.md"),
            .writeMemory(project: project, name: "risks.md", content: "None yet"),
            .deleteFile(project: project, kind: .contextFile, name: "spec.pdf"),
            .uploadContextFile(project: project, name: "spec.pdf", data: Data([1, 2, 3])),
            .importContextUpload(project: project, uploadPath: "/tmp/uploads/spec.pdf", name: "spec.pdf"),
        ]
        for request in requests {
            roundTrip(request)
            roundTrip(RequestBody.coordinatedProject(request))
            XCTAssertNoThrow(try request.validate(), "\(request)")
        }
        let thread = CoordinatedProjectThread(id: SessionId(), title: "Survey", provider: .codex, status: .working,
                                              attention: .finished, note: "Halfway", turnCount: 2)
        let replies: [CoordinatedProjectReply] = [
            .created(project: ProjectDescriptor(id: project, directory: "/p/beta", name: "Beta", kind: .coordinated),
                     snapshot: snapshot),
            .list([snapshot]),
            .snapshot(snapshot),
            .deleted(project),
            .threads([thread]),
            .thread(AgentChatSnapshot(session: SessionId(), project: project, provider: .claude)),
            .fileContent(name: "MEMORY.md", data: Data("Remember".utf8)),
        ]
        for reply in replies {
            roundTrip(reply)
            roundTrip(ReplyBody.coordinatedProject(reply))
            XCTAssertNoThrow(try reply.validate(), "\(reply)")
        }
    }

    func testSettingsFromOtherBuildsLoad() throws {
        // An older build's file, without most fields.
        let minimal = try WireJSON.decode(CoordinatedProjectConfig.self, from: Data(#"{"project":"\#(project)","name":"Old"}"#.utf8))
        XCTAssertEqual(minimal.name, "Old")
        XCTAssertEqual(minimal.description, "")
        XCTAssertFalse(minimal.autoContinueOnReset)
        XCTAssertFalse(minimal.archived)
        XCTAssertNil(minimal.coordinatorSession)
        // The same through a plain decoder, as the server reads its own files.
        XCTAssertEqual(try JSONDecoder().decode(CoordinatedProjectConfig.self,
                                                from: Data(#"{"project":"\#(project)","name":"Old"}"#.utf8)), minimal)
        // A newer build's provider and fields don't stop it loading.
        let newer = try JSONDecoder().decode(CoordinatedProjectConfig.self, from: Data(
            #"{"project":"\#(project)","name":"New","coordinatorProvider":"future","threadProvider":"codex","later":1}"#.utf8))
        XCTAssertNil(newer.coordinatorProvider)
        XCTAssertEqual(newer.threadProvider, .codex)
        let create = try JSONDecoder().decode(CoordinatedProjectCreate.self, from: Data(#"{"name":"Plain"}"#.utf8))
        XCTAssertEqual(create, CoordinatedProjectCreate(name: "Plain"))
        let update = try JSONDecoder().decode(CoordinatedProjectUpdate.self, from: Data(#"{"project":"\#(project)"}"#.utf8))
        XCTAssertEqual(update, CoordinatedProjectUpdate(project: project))
    }

    func testValidationBoundsTextAndRefusesUnsafeNames() {
        func refused(_ request: CoordinatedProjectRequest, _ code: ErrorCode = .badRequest, line: UInt = #line) {
            XCTAssertThrowsError(try request.validate(), line: line) { XCTAssertEqual($0 as? ErrorCode, code, line: line) }
        }
        refused(.create(CoordinatedProjectCreate(name: "")))
        refused(.create(CoordinatedProjectCreate(name: "   ")))
        refused(.create(CoordinatedProjectCreate(name: String(repeating: "a", count: 121))))
        XCTAssertNoThrow(try CoordinatedProjectRequest.create(CoordinatedProjectCreate(name: String(repeating: "a", count: 120))).validate())
        refused(.create(CoordinatedProjectCreate(name: "Line\nbreak")))
        refused(.create(CoordinatedProjectCreate(name: "Ok", description: String(repeating: "a", count: 8_001))))
        refused(.create(CoordinatedProjectCreate(name: "Ok", instructions: String(repeating: "a", count: 16_001))))
        refused(.update(CoordinatedProjectUpdate(project: project, name: "")))
        refused(.createThread(CoordinatedProjectThreadCreate(project: project, prompt: " ")))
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
        XCTAssertNoThrow(try CoordinatedProjectFile.validateName(String(repeating: "a", count: 255)))
        XCTAssertNoThrow(try CoordinatedProjectFile.validateName("Résumé 2026.pdf"))
        XCTAssertThrowsError(try CoordinatedProjectReply.fileContent(name: "x", data: Data(count: Limits.maxFileBytes + 1)).validate())
    }
}
