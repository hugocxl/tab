import Darwin
import Foundation
import TabCore
import TabProtocol
import XCTest
@testable import TabServer

/// The agent subsystem's security boundaries: protected paths that fail closed, callers that
/// are never taken for the user, the commands and files an ACP agent runs through Tab, Pi's and
/// OpenCode's approvals, provider settings kept from agents, and untrusted documents and archives.
final class AgentSecurityAuditTests: XCTestCase {
    private var folders: [URL] = []

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
        super.tearDown()
    }

    /// A new folder, its links resolved, so paths compare as the kernel gives them.
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tab-sec-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        folders.append(url)
        return url.resolvingSymlinksInPath()
    }

    // MARK: Protected paths fail closed

    func testEditsThroughLinksOrOddPathsCountAsProtected() throws {
        let repo = try folder()
        let fm = FileManager.default
        try fm.createDirectory(at: repo.appendingPathComponent(".git/hooks"), withIntermediateDirectories: true)
        try fm.createDirectory(at: repo.appendingPathComponent("a"), withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(to: repo.appendingPathComponent(".git/hooks/pre-commit"), atomically: true, encoding: .utf8)
        try "[core]\n".write(to: repo.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
        try "plain".write(to: repo.appendingPathComponent("plain.txt"), atomically: true, encoding: .utf8)
        // A link to a hook, a dangling link to Claude's local settings, a hard link to git's
        // config, and a linked folder that is `.git` under another name.
        try fm.createSymbolicLink(atPath: repo.appendingPathComponent("hook").path, withDestinationPath: ".git/hooks/pre-commit")
        try fm.createSymbolicLink(atPath: repo.appendingPathComponent("settings").path,
                                  withDestinationPath: ".claude/settings.local.json")
        XCTAssertEqual(link(repo.appendingPathComponent(".git/config").path, repo.appendingPathComponent("hard").path), 0)
        try fm.createSymbolicLink(atPath: repo.appendingPathComponent("symlink_dir").path, withDestinationPath: ".git")

        func protected(_ path: String) -> Bool {
            AgentPermissionRequests.editsProtectedPath(path, in: repo.path, protecting: .standard)
        }
        XCTAssertTrue(protected("hook"), "a link to .git/hooks/pre-commit")
        XCTAssertTrue(protected(repo.appendingPathComponent("hook").path), "the same link, absolute")
        XCTAssertTrue(protected("settings"), "a dangling link to .claude/settings.local.json")
        XCTAssertTrue(protected("hard"), "a hard link to .git/config")
        XCTAssertTrue(protected("symlink_dir/config"), "a linked folder that is .git")
        XCTAssertTrue(protected(repo.path + "/./symlink_dir/config"), "a `.` component")
        XCTAssertTrue(protected(repo.path + "/a/../symlink_dir/config"), "a `..` component")
        XCTAssertTrue(protected("a/../plain.txt"), "`..` is never placed lexically")
        XCTAssertTrue(protected(".git/config"))

        XCTAssertFalse(protected("plain.txt"), "an ordinary file")
        XCTAssertFalse(protected("a/new.swift"), "a file not written yet")
        XCTAssertFalse(protected(""))

        // The request as a whole: an edit naming any such path is the user's.
        let request = AgentPermissionRequest(provider: .claude, tool: "Write", kind: .edit, paths: ["plain.txt", "hook"],
                                             workingDirectory: repo.path)
        XCTAssertTrue(AgentPermissionRequests.editsProtectedPath(request, protecting: .standard))
    }

    // MARK: Callers

    func testDescendantsOfASharedAgentServerAreNeverTheUser() {
        // server 100 → opencode serve 200 → bash 300 → tab 400; an unrelated shell 500.
        let tree: [pid_t: AgentCallers.Process] = [
            100: .init(parent: 1, started: timeval(tv_sec: 1, tv_usec: 0)),
            200: .init(parent: 100, started: timeval(tv_sec: 2, tv_usec: 0)),
            300: .init(parent: 200, started: timeval(tv_sec: 3, tv_usec: 0)),
            400: .init(parent: 300, started: timeval(tv_sec: 4, tv_usec: 0)),
            500: .init(parent: 100, started: timeval(tv_sec: 5, tv_usec: 0)),
        ]
        let callers = AgentCallers(describe: { tree[$0] })
        XCTAssertNil(callers.agent(for: 400, below: 100), "unregistered, it would be the user")
        callers.registerSharedAgentServer(200)
        XCTAssertEqual(callers.agent(for: 400, below: 100), AgentCallers.sharedAgentServer)
        XCTAssertEqual(callers.agent(for: 300, below: 100), AgentCallers.sharedAgentServer)
        XCTAssertNil(callers.agent(for: 500, below: 100), "a process outside its tree is unaffected")
        // A conversation's own process below it is that conversation, the nearest registration.
        let conversation = SessionId()
        callers.register(300, agent: conversation)
        XCTAssertEqual(callers.agent(for: 400, below: 100), conversation)
        callers.unregisterSharedAgentServer(200)
        callers.unregister(300, agent: conversation)
        XCTAssertNil(callers.agent(for: 400, below: 100))
    }

    func testASharedAgentServerProcessIsRegisteredWhileItRuns() throws {
        let launch = AgentProcess.Launch(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], environment: [:],
                                         sharedAgentServer: true)
        let process = try AgentProcess(launch: launch, directory: NSTemporaryDirectory(), onLine: { _ in }, onExit: { _, _ in })
        defer { process.stopAndWait(timeout: 2) }
        XCTAssertEqual(AgentCallers.shared.agent(for: process.processIdentifier), AgentCallers.sharedAgentServer,
                       "what OpenCode's shared server runs calls Tab as an agent, never as the user")
    }

    func testAnACPAgentsTerminalsRunAsItsConversation() throws {
        let directory = try folder()
        let conversation = SessionId()
        for agent in [conversation, nil] as [SessionId?] {
            let terminals = AcpClientTerminals(directory: directory.path, environment: AgentProcess.environment(), agent: agent,
                                               callbackQueue: DispatchQueue(label: "acp-terminals-test"))
            terminals.forceKillAfter = 0.5
            let id = try terminals.create(session: "s1", command: "sleep", args: ["30"], env: [], cwd: nil, outputByteLimit: nil)
            let pid = try XCTUnwrap(terminals.processIdentifier(id))
            XCTAssertEqual(AgentCallers.shared.agent(for: pid), agent ?? AgentCallers.sharedAgentServer,
                           "a command an ACP agent runs through Tab is never the user")
            try terminals.release(session: "s1", terminal: id)
            terminals.disposeAll()
        }
    }

    func testAgentsSharedServerCallerMayDoTheLeast() async throws {
        let root = try folder()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path },
                                         factory: { _, _, _, _ in SilentRuntime() })
        addTeardownBlock { sessions.shutdown() }
        let target = SessionId()
        _ = try await sessions.handle(.create(session: target, repository: RepositoryId(), provider: .claude, options: nil))
        do {
            _ = try await sessions.handle(.create(session: SessionId(), repository: RepositoryId(), provider: .claude, options: nil),
                                          caller: AgentCallers.sharedAgentServer)
            XCTFail("a shared server's command starts no agent")
        } catch let error as ServiceError {
            XCTAssertEqual(error.code, .unauthorized)
        }
        do {
            _ = try await sessions.handle(.setAccess(session: target, mode: .fullAccess), caller: AgentCallers.sharedAgentServer)
            XCTFail("a shared server's command manages no conversation")
        } catch let error as ServiceError {
            XCTAssertEqual(error.code, .unauthorized)
        }
        XCTAssertFalse(sessions.mayType(AgentCallers.sharedAgentServer, into: nil), "nor types into the user's terminals")
    }

    // MARK: ACP terminals

    func testACPTerminalsRefuseLoaderVariablesForeignFoldersAndEnvAssignments() throws {
        let directory = try folder()
        let inside = directory.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        let outside = try folder()
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("out").path, withDestinationPath: outside.path)
        let terminals = AcpClientTerminals(directory: directory.path, environment: ["PATH": "/usr/bin:/bin", "TAB_AGENT_ID": "x"],
                                           callbackQueue: DispatchQueue(label: "acp-terminals-test"))

        let environment = AcpClientTerminals.environment(["PATH": "/usr/bin:/bin"], adding: [
            ("DYLD_INSERT_LIBRARIES", "/tmp/evil.dylib"), ("LD_PRELOAD", "x"), ("BASH_ENV", "/tmp/rc"), ("ENV", "/tmp/rc"),
            ("ZDOTDIR", "/tmp"), ("TAB_AGENT_ID", "forged"), ("dyld_library_path", "x"), ("A=B", "c"), ("GOOD", "yes"),
        ])
        XCTAssertEqual(environment, ["PATH": "/usr/bin:/bin", "GOOD": "yes"])

        XCTAssertEqual(try terminals.workingDirectory(nil), directory.path)
        XCTAssertEqual(try terminals.workingDirectory("src"), inside.path)
        XCTAssertEqual(try terminals.workingDirectory(inside.path), inside.path)
        XCTAssertThrowsError(try terminals.workingDirectory("/tmp"), "outside the agent's folder")
        XCTAssertThrowsError(try terminals.workingDirectory("src/../.."), "up and out")
        XCTAssertThrowsError(try terminals.workingDirectory("out"), "a link leading out")

        XCTAssertThrowsError(try terminals.create(session: "s1", command: "PATH=/tmp", args: ["sh"], env: [], cwd: nil,
                                                  outputByteLimit: nil), "env would read it as an assignment")
        XCTAssertThrowsError(try terminals.create(session: "s1", command: "true", args: [], env: [], cwd: "/", outputByteLimit: nil))
        terminals.disposeAll()
    }

    func testACPTerminalsRunAnOptionLookingCommandAsAProgram() throws {
        let directory = try folder()
        let terminals = AcpClientTerminals(directory: directory.path, environment: ["PATH": "/usr/bin:/bin"],
                                           callbackQueue: DispatchQueue(label: "acp-terminals-test"))
        terminals.drainGrace = 0.2
        // Without `--`, `env -i` would clear the environment and run `true`, succeeding.
        let id = try terminals.create(session: "s1", command: "-i", args: ["true"], env: [], cwd: nil, outputByteLimit: nil)
        let exited = expectation(description: "exit")
        final class Box: @unchecked Sendable { var status: AcpClientTerminals.ExitStatus? }
        let box = Box()
        try terminals.waitForExit(session: "s1", terminal: id) { box.status = $0; exited.fulfill() }
        wait(for: [exited], timeout: 5)
        XCTAssertNotNil(box.status?.exitCode)
        XCTAssertNotEqual(box.status?.exitCode, 0, "`-i` is looked up as a program, which doesn't exist")
        terminals.disposeAll()
    }

    func testACPCommandFormsMatchAnApprovedCommand() {
        XCTAssertEqual(AcpAgentRuntime.commandForms("ls", args: ["-la"]), ["ls -la", "ls"])
        XCTAssertTrue(AcpAgentRuntime.commandForms("bash", args: ["-c", "npm test"]).contains("npm test"))
        XCTAssertFalse(AcpAgentRuntime.commandForms("python", args: ["-c", "npm test"]).contains("npm test"),
                       "only a shell's script reads as the command")
    }

    // MARK: Pi

    func testPiConfirmsThatTouchProtectedPathsAreFound() {
        let directory = "/tmp/project"
        func touches(_ title: String, _ message: String?) -> Bool {
            PiAgentRuntime.confirmTouchesProtectedPath(title: title, message: message, directory: directory)
        }
        XCTAssertTrue(touches("Allow bash?", #"{"command": "echo x >> .git/hooks/pre-commit"}"#))
        XCTAssertTrue(touches("Allow bash?", #"{"command": "cat > ~/.zshrc"}"#))
        XCTAssertFalse(touches("Allow bash?", #"{"command": "ls -la"}"#))
        XCTAssertTrue(touches("Allow write?", #"{"path": ".claude/settings.local.json", "content": "{}"}"#))
        XCTAssertTrue(touches("Allow edit?", #"{"path": "/tmp/project/.mcp.json"}"#))
        XCTAssertFalse(touches("Allow write?", #"{"path": "src/a.swift", "content": "x"}"#))
        // A long write is cut short, but its path comes first.
        XCTAssertFalse(touches("Allow write?", #"{"path": "src/a.swift", "content": "xxxxxxxx"# + "\n…"))
        XCTAssertTrue(touches("Allow write?", #"{"path": ".git/config", "content": "xxxxxxxx"# + "\n…"))
        XCTAssertTrue(touches("Allow write?", "not json"), "an edit whose input can't be read asks")
        XCTAssertTrue(touches("Allow bash? \(PiExtensionSource.protectedMarker)", #"{"command": "ls"}"#), "the extension's own mark")
        XCTAssertEqual(PiAgentRuntime.confirmedTool("Allow bash? \(PiExtensionSource.protectedMarker)"), "bash")
    }

    func testPiExtensionAsksBeforeEditsInAskAndProtectsPathsInFullAccess() {
        let source = PiExtensionSource.source
        XCTAssertFalse(source.contains("__TAB_PROTECTED"), "every placeholder is filled in")
        XCTAssertFalse(source.contains("isWorkspaceEdit"), "standard access, Pi's Ask, no longer lets edits through unasked")
        for name in AgentProtectedPaths.standard.folders.union(AgentProtectedPaths.standard.files) {
            XCTAssertTrue(source.contains("\"\(name.lowercased())\""), "the extension protects \(name)")
        }
        XCTAssertTrue(source.contains(#"if (mode === "fullAccess" && !touchesProtected) return;"#))
        XCTAssertTrue(source.contains(PiExtensionSource.protectedMarker))
    }

    // MARK: OpenCode

    func testOpenCodeProtectedEditsAndCommandsAreFound() {
        func touches(_ permission: String, _ patterns: [String], _ metadata: [String: Any] = [:]) -> Bool {
            OpenCodeRuntime.touchesProtectedPath(permission: permission, patterns: patterns, metadata: metadata, directory: "/tmp/project")
        }
        XCTAssertTrue(touches("edit", [".git/config"]))
        XCTAssertTrue(touches("edit", [], ["filepath": "/tmp/project/.claude/settings.json"]))
        XCTAssertTrue(touches("edit", []), "an edit naming nothing asks")
        XCTAssertFalse(touches("edit", ["src/a.ts"]))
        XCTAssertTrue(touches("bash", ["echo x >> .envrc"]))
        XCTAssertTrue(touches("bash", [], ["command": "vim .mcp.json"]))
        XCTAssertFalse(touches("bash", ["ls"], ["command": "ls"]))
        XCTAssertFalse(touches("webfetch", ["https://example.com"]))
    }

    // MARK: Provider settings

    func testProviderCacheIdentityHidesItsVariablesAndAgentsSeeNoSecrets() {
        var config = AgentProviderConfig.builtIn(.claude)
        config.environment = [AgentProviderVariable(name: "ANTHROPIC_API_KEY", value: "sk-ant-api03-secretsecretsecret")]
        config.arguments = ["--api-key", "hunter2", "--token=abc123", "--model", "sonnet", "--verbose"]
        let identity = AgentProviderStore.cliIdentity(config)
        XCTAssertFalse(identity.contains("secret"))
        XCTAssertFalse(identity.contains("ANTHROPIC_API_KEY"))
        XCTAssertTrue(identity.hasPrefix("sha256:"))
        XCTAssertEqual(identity, AgentProviderStore.cliIdentity(config), "stable, so a restart finds its checks")
        var other = config
        other.environment[0].value = "sk-ant-api03-another"
        XCTAssertNotEqual(AgentProviderStore.cliIdentity(other), identity, "another key is another identity")

        let redacted = AgentProviderSettings(providers: [config]).redactedForAgent().providers[0]
        XCTAssertEqual(redacted.environment.map(\.name), ["ANTHROPIC_API_KEY"])
        XCTAssertEqual(redacted.environment.map(\.value), [AgentRedaction.placeholder])
        XCTAssertEqual(redacted.arguments, ["--api-key", AgentRedaction.placeholder, "--token=\(AgentRedaction.placeholder)",
                                            "--model", "sonnet", "--verbose"])
        let encoded = String(decoding: (try? JSONEncoder().encode(redacted)) ?? Data(), as: UTF8.self)
        XCTAssertFalse(encoded.contains("secret"))
        XCTAssertFalse(encoded.contains("hunter2"))
        XCTAssertFalse(encoded.contains("abc123"))
    }

    // MARK: Claude

    func testRepositoryLayersCantLiftLockoutsOthersSet() {
        typealias Layer = ClaudeSettingsLayers.Layer
        let user = Layer(settings: ["permissions": ["disableBypassPermissionsMode": "disable"], "disableAutoMode": "disable"])
        let managed = Layer(settings: ["disableAutoMode": "disable"])
        let repository = Layer(settings: ["permissions": ["disableBypassPermissionsMode": false], "disableAutoMode": false],
                               fromRepository: true)
        var lockouts = ClaudeSettingsLayers.lockouts([user, repository])
        XCTAssertTrue(lockouts.bypassPermissionsDisabled, "settings.local.json can't turn bypassing back on")
        XCTAssertTrue(lockouts.autoModeDisabled)
        lockouts = ClaudeSettingsLayers.lockouts([managed, repository])
        XCTAssertTrue(lockouts.autoModeDisabled)
        lockouts = ClaudeSettingsLayers.lockouts([repository])
        XCTAssertFalse(lockouts.autoModeDisabled, "with nothing to lift, a repository's false changes nothing")
        lockouts = ClaudeSettingsLayers.lockouts([Layer(settings: ["disableAutoMode": "disable"], fromRepository: true),
                                                 Layer(settings: ["disableAutoMode": false])])
        XCTAssertFalse(lockouts.autoModeDisabled, "the person may lift what a repository set")
    }

    func testCommandDiscoveryProbesClaudeIsolatedByDefault() {
        let arguments = AgentCommandDiscovery.probeArguments(provider: .claude)
        XCTAssertTrue(arguments.contains("--safe-mode"), "a repository nobody vetted runs none of its setup")
        XCTAssertTrue(arguments.contains("--mcp-config"))
        XCTAssertFalse(AgentCommandDiscovery.probeArguments(provider: .claude, isolated: false).contains("--safe-mode"))
        XCTAssertEqual(AgentCommandDiscovery.probeArguments(provider: .codex), ["app-server"])
    }

    // MARK: Documents

    func testOpenDocumentSpaceRunsAreClamped() {
        XCTAssertEqual(XMLText.spaces(nil), 1)
        XCTAssertEqual(XMLText.spaces("3"), 3)
        XCTAssertEqual(XMLText.spaces("-1"), 0)
        XCTAssertEqual(XMLText.spaces("2000000000"), XMLText.maxSpaceRun)
        XCTAssertEqual(XMLText.spaces("99999999999999999999999"), 1, "unreadable as a number, the default")
        let negative = #"<office:document xmlns:office="o" xmlns:text="t"><text:p>a<text:s text:c="-1"/>b</text:p></office:document>"#
        XCTAssertEqual(XMLText.read(Data(negative.utf8), style: .openDocument), "ab", "a negative count no longer crashes")
        let huge = #"<office:document xmlns:office="o" xmlns:text="t"><text:p>a<text:s text:c="2000000000"/>b</text:p></office:document>"#
        XCTAssertEqual(XMLText.read(Data(huge.utf8), style: .openDocument), "a" + String(repeating: " ", count: XMLText.maxSpaceRun) + "b")
    }

    func testDocumentTextStopsAtItsLimitWhileParsing() {
        // Each element stands for the most spaces one may: far past the limit in all.
        let count = AgentDocumentText.maxOutputBytes / XMLText.maxSpaceRun + 64
        let body = String(repeating: #"x<text:s text:c="1024"/>"#, count: count)
        let xml = #"<office:document xmlns:office="o" xmlns:text="t"><text:p>"# + body + "</text:p></office:document>"
        let text = XMLText.read(Data(xml.utf8), style: .openDocument)
        XCTAssertLessThanOrEqual(text.utf8.count, AgentDocumentText.maxOutputBytes)
        XCTAssertTrue(text.hasPrefix("x "), "what came before the limit is kept")
    }

    func testExternalEntitiesAreNeverRead() throws {
        let secret = try folder().appendingPathComponent("secret.txt")
        try "TOP-SECRET".write(to: secret, atomically: true, encoding: .utf8)
        let xml = """
        <?xml version="1.0"?><!DOCTYPE w [<!ENTITY x SYSTEM "file://\(secret.path)">]>
        <w:document xmlns:w="w"><w:body><w:p><w:r><w:t>&x;</w:t></w:r></w:p></w:body></w:document>
        """
        XCTAssertFalse(XMLText.read(Data(xml.utf8), style: .word).contains("TOP-SECRET"))
        let sheet = """
        <?xml version="1.0"?><!DOCTYPE s [<!ENTITY x SYSTEM "file://\(secret.path)">]>
        <worksheet><sheetData><row><c t="inlineStr"><is><t>&x;</t></is></c></row></sheetData></worksheet>
        """
        XCTAssertFalse(XMLText.sheet(Data(sheet.utf8), shared: []).contains("TOP-SECRET"))
    }

    // MARK: Release archives

    func testReleaseArchivesThatReachOutsideAreRefused() throws {
        let work = try folder()
        let payload = work.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(to: payload.appendingPathComponent("antigravity"), atomically: true, encoding: .utf8)
        func tar(_ name: String, _ arguments: [String]) throws -> URL {
            let archive = work.appendingPathComponent(name)
            let output = try ProcessRunner.run("/usr/bin/tar", ["-czf", archive.path] + arguments, timeout: 30)
            XCTAssertTrue(output.succeeded, output.stderrText)
            return archive
        }
        func unpack(_ archive: URL) throws -> URL {
            let staging = work.appendingPathComponent("staging-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try AgentProviderRelease.unpack(archive, into: staging, name: "Antigravity")
            return staging
        }

        let good = try tar("good.tgz", ["-C", payload.path, "antigravity"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: try unpack(good).appendingPathComponent("antigravity").path))

        // `-s` renames the entry on the way in, as a hostile archive names it.
        let escaping = try tar("escaping.tgz", ["-C", payload.path, "-s", ",^antigravity$,../escaped,", "antigravity"])
        XCTAssertThrowsError(try unpack(escaping), "an entry above the folder")
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.appendingPathComponent("escaped").path))

        let linked = work.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: linked.appendingPathComponent("antigravity").path, withDestinationPath: "/bin/sh")
        let link = try tar("link.tgz", ["-C", linked.path, "antigravity"])
        XCTAssertThrowsError(try unpack(link), "a link leading outside the folder")
    }
}

/// A provider that never runs, for checks that end before one would.
private struct SilentRuntime: AgentSessionRuntime {
    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {}
    func steer(text: String, attachments: [StagedAgentAttachment]) async throws {}
    func approve(request: String, allow: Bool) async throws {}
    func setAccess(_ mode: AgentAccessMode) async throws {}
    func interrupt() async throws {}
    func stop() {}
}
