import Foundation
import TabClient
import TabCore
import TabProtocol
import XCTest
@testable import TabApp

@MainActor
final class AppSocketOwnershipTests: XCTestCase {
    func testFailedSecondListenerAndCloseLeaveTheRunningSocketReachable() async throws {
        let dirs = try ModelFixtures.profile()
        let model = AppModel(dirs: dirs)
        let first = AppSocketHandler(model: model)
        try first.listen()
        defer { first.close() }
        try first.listen()
        let second = AppSocketHandler(model: model)
        XCTAssertThrowsError(try second.listen())
        second.close()
        let reply = await Task.detached {
            try AppSocket.call(socket: dirs.appSocket, .unknown("probe"), timeout: 1)
        }.result
        switch reply {
        case .success: XCTFail("an unknown command must fail")
        case .failure(let error): XCTAssertEqual(error as? AppSocketError, .failed("unknown command probe"))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirs.appSocket.path))
    }

    func testClosingAnOldListenerDoesNotUnlinkItsReplacement() throws {
        let dirs = try ModelFixtures.profile()
        let model = AppModel(dirs: dirs)
        let first = AppSocketHandler(model: model)
        try first.listen()
        try FileManager.default.removeItem(at: dirs.appSocket)
        let replacement = AppSocketHandler(model: model)
        try replacement.listen()
        defer { replacement.close() }
        first.close()
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirs.appSocket.path))
    }

    func testLockedProfileWithoutAnAnswerFailsAfterBoundedStartupRetries() async throws {
        let dirs = try ModelFixtures.profile()
        var instance = try SingleInstance.claim(folder: nil, dirs: dirs)
        XCTAssertNotNil(instance)
        let started = ProcessInfo.processInfo.systemUptime
        let result = await Task.detached {
            Result { try SingleInstance.claim(folder: nil, dirs: dirs, patience: 0.1) }
        }.value
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - started, 0.1)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 2)
        switch result {
        case .success: XCTFail("an unanswered lock owner must prevent startup")
        case .failure(let error):
            XCTAssertTrue(error.localizedDescription.hasPrefix("Tab is already running but did not answer: "))
        }
        instance = nil
        let replacement = try SingleInstance.claim(folder: nil, dirs: dirs)
        XCTAssertNotNil(replacement)
        withExtendedLifetime(replacement) {}
    }

    func testSecondLaunchRetriesUntilTheOwnersSocketStarts() async throws {
        let dirs = try ModelFixtures.profile()
        let instance = try XCTUnwrap(SingleInstance.claim(folder: nil, dirs: dirs))
        defer { withExtendedLifetime(instance) {} }
        let second = Task.detached { try SingleInstance.claim(folder: nil, dirs: dirs, patience: 1) == nil }
        try await Task.sleep(for: .milliseconds(60))
        let model = AppModel(dirs: dirs)
        let handler = AppSocketHandler(model: model)
        try handler.listen()
        defer { handler.close() }
        let handed = try await second.value
        XCTAssertTrue(handed)
    }

    func testAnOwnerThatAcceptsButDoesNotAnswerFailsTheHandoff() async throws {
        let dirs = try ModelFixtures.profile()
        let instance = try XCTUnwrap(SingleInstance.claim(folder: nil, dirs: dirs))
        defer { withExtendedLifetime(instance) {} }
        let server = try AppSocketServer(socket: dirs.appSocket) { _ in
            try? await Task.sleep(for: .milliseconds(250))
            return .ok(.bool(true))
        }
        defer { server.close() }
        let result = await Task.detached {
            Result { try SingleInstance.claim(folder: nil, dirs: dirs, patience: 0.05) }
        }.value
        switch result {
        case .success: XCTFail("an app that accepts but stalls must prevent startup")
        case .failure(let error):
            XCTAssertTrue(error.localizedDescription.hasPrefix("Tab is already running but did not answer: "))
        }
    }

    func testUnexpectedHandoffReplyFailsInsteadOfStartingAnotherInstance() async throws {
        let dirs = try ModelFixtures.profile()
        let instance = try XCTUnwrap(SingleInstance.claim(folder: nil, dirs: dirs))
        defer { withExtendedLifetime(instance) {} }
        let server = try AppSocketServer(socket: dirs.appSocket) { _ in .ok(.null) }
        defer { server.close() }
        let result = await Task.detached {
            Result { try SingleInstance.claim(folder: nil, dirs: dirs, patience: 0.1) }
        }.value
        switch result {
        case .success: XCTFail("an unexpected reply must prevent startup")
        case .failure(let error):
            XCTAssertEqual(error.localizedDescription, "Tab is already running but did not answer: unexpected reply")
        }
    }

    func testReleasedProfileCanBeClaimedAgainWithAStaleSocket() throws {
        let dirs = try ModelFixtures.profile()
        var instance = try SingleInstance.claim(folder: nil, dirs: dirs)
        XCTAssertNotNil(instance)
        instance = nil
        var stale: UnixSocketListener? = try UnixSocketListener(path: dirs.appSocket.path)
        XCTAssertNotNil(stale)
        stale = nil
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirs.appSocket.path))
        let next = try XCTUnwrap(SingleInstance.claim(folder: nil, dirs: dirs))
        defer { withExtendedLifetime(next) {} }
        let model = AppModel(dirs: dirs)
        let handler = AppSocketHandler(model: model)
        try handler.listen()
        handler.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: dirs.appSocket.path))
    }
}

@MainActor
final class AppSocketCallerTests: XCTestCase {
    func testAgentsAreFoundFromTheProcessTreeHoweverTheCallerDressesUp() {
        typealias P = AppSocketCaller.Process
        func resolve(_ pid: pid_t?, _ tree: [pid_t: P]) -> AppSocketCaller {
            AppSocketCaller.resolve(pid: pid, process: { tree[$0] })
        }
        // launchd ← 10 tabd ← 20 agent CLI (pipes) ← 30 sh ← 40 script (new pty) ← 50 tab.
        let agentTree: [pid_t: P] = [
            10: P(parent: 1, name: "tabd", hasTerminal: false),
            20: P(parent: 10, name: "claude", hasTerminal: false),
            30: P(parent: 20, name: "sh", hasTerminal: false),
            40: P(parent: 30, name: "script", hasTerminal: false),
            50: P(parent: 40, name: "tab", hasTerminal: true),
        ]
        XCTAssertEqual(resolve(50, agentTree).kind, .agent(20), "a pseudo-terminal of its own does not make it the user")
        // An agent that starts its own "tabd" to look like a terminal is still below the real one.
        var fake = agentTree
        fake[45] = P(parent: 40, name: "tabd", hasTerminal: false)
        fake[46] = P(parent: 45, name: "zsh", hasTerminal: true)
        fake[50] = P(parent: 46, name: "tab", hasTerminal: true)
        XCTAssertEqual(resolve(50, fake).kind, .agent(20))
        // The user's shell in a Tab terminal: tabd ← zsh on a pty ← tab.
        let terminal: [pid_t: P] = [
            10: P(parent: 1, name: "tabd", hasTerminal: false),
            20: P(parent: 10, name: "zsh", hasTerminal: true),
            30: P(parent: 20, name: "tab", hasTerminal: true),
        ]
        XCTAssertEqual(resolve(30, terminal), .user)
        // Another terminal app, and a process without a terminal outside Tab.
        let outside: [pid_t: P] = [
            10: P(parent: 1, name: "iTerm2", hasTerminal: false),
            20: P(parent: 10, name: "zsh", hasTerminal: true),
            30: P(parent: 20, name: "tab", hasTerminal: true),
            40: P(parent: 1, name: "tab", hasTerminal: false),
        ]
        XCTAssertEqual(resolve(30, outside), .user)
        XCTAssertEqual(resolve(40, outside).kind, .unverified, "a daemonized process is not trusted")
        XCTAssertEqual(resolve(nil, outside).kind, .unverified)
        XCTAssertEqual(resolve(30, [30: P(parent: 20, name: "tab", hasTerminal: true)]).kind, .unverified,
                       "a walk cut short could hide an agent")
        XCTAssertEqual(resolve(5, [5: P(parent: 5, name: "x", hasTerminal: true)]).kind, .unverified, "a loop ends")
    }

    func testTheKernelReportsParentsNamesAndTerminals() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["5"]
        process.standardInput = Pipe()
        process.standardOutput = Pipe()
        try process.run()
        defer { process.terminate() }
        let child = try XCTUnwrap(ProcessTree.process(process.processIdentifier))
        XCTAssertEqual(child.parent, getpid())
        XCTAssertEqual(child.name, "sleep")
        XCTAssertNotNil(ProcessTree.process(getpid()))
        XCTAssertNil(ProcessTree.process(pid_t(Int32.max)))
    }

    func testTheServerHandsTheKernelPeerToTheHandler() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp/tab-peer-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let socket = folder.appendingPathComponent("app.sock")
        let server = try AppSocketServer(socket: socket, peerHandler: { _, peer in
            .ok(.int(Int64(peer.pid ?? -1)))
        })
        defer { server.close() }
        let reply = try await Task.detached { try AppSocket.call(socket: socket, .hosts, timeout: 5) }.value
        XCTAssertEqual(reply, .int(Int64(getpid())))
    }

    func testAgentsNeedTheUserForCookiesAndStateAndCannotForceTabsClosed() async throws {
        let model = AppModel(dirs: try ModelFixtures.profile())
        let presenter = ModelTestPresenter()
        presenter.confirms = false
        model.presenter = presenter
        let handler = AppSocketHandler(model: model)
        let agent = AppSocketCaller(.agent(4242))
        for command in ["cookies.get", "state.save"] {
            let reply = await handler.handle(.browser(command: command, args: [:]), caller: agent)
            XCTAssertEqual(reply, .failed("The user did not let this agent run browser \(command)"))
        }
        XCTAssertEqual(presenter.confirmations.count, 2)
        _ = await handler.handle(.browser(command: "cookies.get", args: [:]), caller: .user)
        XCTAssertEqual(presenter.confirmations.count, 2, "the user's own shell is not asked")
        _ = await handler.handle(.browser(command: "cookies.get", args: [:]),
                                 caller: AppSocketCaller(.unverified))
        XCTAssertEqual(presenter.confirmations.count, 3, "an unverified caller is asked")

        presenter.confirms = true
        _ = await handler.handle(.browser(command: "cookies.get", args: [:]), caller: agent)
        _ = await handler.handle(.browser(command: "cookies.get", args: [:]), caller: agent)
        XCTAssertEqual(presenter.confirmations.count, 4, "a yes holds for that agent")

        let forced = AppPaneControl(.closeTab, pane: "x", force: true)
        XCTAssertEqual(AppSocketHandler.limit(forced, for: agent).force, false)
        XCTAssertEqual(AppSocketHandler.limit(forced, for: .user).force, true)
        XCTAssertEqual(AppSocketHandler.limit(AppPaneControl(.close, force: true), for: agent).force, true)
    }
}
