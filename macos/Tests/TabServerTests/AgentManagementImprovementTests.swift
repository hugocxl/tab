import Darwin
import Foundation
import TabCore
import TabProtocol
import XCTest
@testable import TabServer

private final class StubRuntime: AgentSessionRuntime, @unchecked Sendable {
    let resumed: String?
    let canResumeSession: Bool
    let callback: @Sendable (AgentRuntimeEvent) -> Void
    private let lock = NSLock()
    private var sent: [String] = []
    private var stoppedCount = 0
    var texts: [String] { lock.withLock { sent } }
    var stops: Int { lock.withLock { stoppedCount } }

    init(resumed: String?, canResume: Bool = true, _ callback: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.resumed = resumed
        self.canResumeSession = canResume
        self.callback = callback
    }

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {
        lock.withLock { sent.append(text) }
        callback(.providerSession(resumed ?? "stub-session"))
        callback(.item(AgentChatItem(kind: .assistant, text: "Done: \(text)")))
        callback(.status(.idle))
    }

    func approve(request: String, allow: Bool) async throws {}
    func setAccess(_ mode: AgentAccessMode) async throws {}
    func interrupt() async throws {}
    func stop() { lock.withLock { stoppedCount += 1 } }
}

private final class StubRuntimes: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [StubRuntime] = []
    var canResume = true
    var all: [StubRuntime] { lock.withLock { made } }

    func make(_ resume: String?, _ callback: @escaping @Sendable (AgentRuntimeEvent) -> Void) -> any AgentSessionRuntime {
        let runtime = StubRuntime(resumed: resume, canResume: canResume, callback)
        lock.withLock { made.append(runtime) }
        return runtime
    }
}

final class AgentManagementImprovementTests: XCTestCase {
    func testScheduledPromptReArmsAfterServerRestart() async throws {
        let root = try temporaryRoot()
        let first = StubRuntimes()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path },
                                         idleRuntimeTimeout: 0,
                                         factory: { _, _, resume, callback in first.make(resume, callback) })
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude, options: nil))
        let due = Date().addingTimeInterval(0.35)
        let prompt = AgentPrompt(text: "Retry after reset", model: nil, effort: nil, provider: .claude, planMode: false)
        _ = try await sessions.handle(.schedule(session: id, prompt: prompt, at: due))
        sessions.shutdown()
        XCTAssertTrue(first.all.isEmpty, "Scheduled prompt must not fire before its due time")

        let second = StubRuntimes()
        let restarted = try AgentSessions(root: root, repositoryDirectory: { _ in root.path },
                                          idleRuntimeTimeout: 0,
                                          factory: { _, _, resume, callback in second.make(resume, callback) })
        defer { restarted.shutdown() }
        restarted.resumeWorkEndedByRestart()
        try await eventually { second.all.first?.texts == ["Retry after reset"] }
    }

    func testIdleRuntimeReapsAndResumesLazilyOnNextPrompt() async throws {
        let root = try temporaryRoot()
        let runtimes = StubRuntimes()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path },
                                         idleRuntimeTimeout: 0.15,
                                         factory: { _, _, resume, callback in runtimes.make(resume, callback) })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude, options: nil))
        _ = try await sessions.handle(.send(session: id, text: "First", model: nil))
        try await eventually { runtimes.all.first?.stops == 1 }

        let idle = try await sessions.handle(.read(session: id))
        XCTAssertEqual(idle.status, .idle)
        XCTAssertEqual(idle.providerSession, "stub-session")

        _ = try await sessions.handle(.send(session: id, text: "Second", model: nil))
        try await eventually { runtimes.all.count == 2 }
        XCTAssertEqual(runtimes.all.last?.resumed, "stub-session")
        XCTAssertEqual(runtimes.all.last?.texts, ["Second"])
    }

    func testNonResumableIdleRuntimeIsNotReaped() async throws {
        let root = try temporaryRoot()
        let runtimes = StubRuntimes()
        runtimes.canResume = false
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path },
                                         idleRuntimeTimeout: 0.1,
                                         factory: { _, _, resume, callback in runtimes.make(resume, callback) })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude, options: nil))
        _ = try await sessions.handle(.send(session: id, text: "First", model: nil))
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(runtimes.all.first?.stops, 0)
    }

    func testActiveWorkChangedTracksWorkingAndShutdown() async throws {
        let root = try temporaryRoot()
        let tracker = ActiveWorkTracker()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path },
                                         idleRuntimeTimeout: 0,
                                         factory: { _, _, _, callback in
                                             WorkingRuntime(callback)
                                         })
        sessions.activeWorkChanged = { active in tracker.record(active) }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude, options: nil))
        _ = try await sessions.handle(.send(session: id, text: "Work", model: nil))
        try await eventually { tracker.values.last == true }
        sessions.shutdown()
        try await eventually { tracker.values == [true, false] }
    }

    func testAgentProcessStopKillsProcessGroup() throws {
        let root = try temporaryRoot()
        let childPidFile = root.appendingPathComponent("grandchild.pid")
        let script = """
        sleep 60 &
        echo $! > "\(childPidFile.path)"
        echo ready
        wait
        """
        let ready = expectation(description: "child printed ready")
        let process = try AgentProcess(
            launch: AgentProcess.Launch(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", script],
                environment: AgentProcess.environment()
            ),
            directory: root.path,
            onLine: { line in
                if String(decoding: line, as: UTF8.self) == "ready" { ready.fulfill() }
            },
            onExit: { _, _ in }
        )
        wait(for: [ready], timeout: 5)
        let grandchildPID = pid_t(try String(contentsOf: childPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
        XCTAssertEqual(Darwin.kill(grandchildPID, 0), 0, "Grandchild should be alive before stop")

        process.stopAndWait(timeout: 2.0)
        // Give the kernel a brief moment to clean up the signalled grandchild.
        var alive = true
        for _ in 0..<40 {
            if Darwin.kill(grandchildPID, 0) != 0 { alive = false; break }
            Thread.sleep(forTimeInterval: 0.025)
        }
        XCTAssertFalse(alive, "Grandchild in the agent process group should be terminated on stop")
    }

    func testAcpErrorParsesRateLimitAndResetTimestamp() {
        let reset = Date(timeIntervalSince1970: 1_900_000_000)
        let error = AcpError([
            "code": 429,
            "message": "RESOURCE_EXHAUSTED",
            "data": ["details": "Quota exceeded", "resetsAt": reset.timeIntervalSince1970],
        ])
        XCTAssertTrue(error.isRateLimit)
        XCTAssertEqual(error.resetsAt?.timeIntervalSince1970 ?? 0, reset.timeIntervalSince1970, accuracy: 0.5)

        let isoError = AcpError([
            "code": -32001,
            "message": "Usage limit reached",
            "data": ["reset_at": "2030-01-01T12:00:00Z"],
        ])
        XCTAssertTrue(isoError.isRateLimit)
        XCTAssertNotNil(isoError.resetsAt)
    }

    // MARK: Helpers

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tab-agent-mgmt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func eventually(timeout: TimeInterval = 5, _ predicate: @escaping @Sendable () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for condition")
    }
}

private final class ActiveWorkTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Bool] = []
    var values: [Bool] { lock.withLock { recorded } }
    func record(_ active: Bool) { lock.withLock { recorded.append(active) } }
}

private final class WorkingRuntime: AgentSessionRuntime, @unchecked Sendable {
    let callback: @Sendable (AgentRuntimeEvent) -> Void
    init(_ callback: @escaping @Sendable (AgentRuntimeEvent) -> Void) { self.callback = callback }
    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {
        callback(.providerSession("working-session"))
        callback(.status(.working))
    }
    func approve(request: String, allow: Bool) async throws {}
    func setAccess(_ mode: AgentAccessMode) async throws {}
    func interrupt() async throws {}
    func stop() {}
}
