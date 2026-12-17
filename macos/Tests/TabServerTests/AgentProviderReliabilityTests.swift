import Darwin
import Foundation
import TabCore
import TabProtocol
import XCTest
@testable import TabServer

/// Handoff budgets, update safety, cached checks, wire logs, macOS privacy failures and
/// document text: the cross-cutting provider reliability pieces.
final class AgentProviderReliabilityTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tab-rel-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.resolvingSymlinksInPath()
    }

    @discardableResult
    private func file(_ url: URL, _ text: String = "#!/bin/sh\n", mode: Int = 0o755) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    private func link(_ url: URL, to target: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        return url
    }

    // MARK: Handoff

    func testTheHandoffBudgetFollowsTheNewModelsWindow() throws {
        XCTAssertEqual(try AgentHandoff.budget(message: "hi", contextWindow: nil, autoCompactThreshold: nil), AgentHandoff.budgetBytes,
                       "an unknown window gets the ceiling")
        XCTAssertEqual(try AgentHandoff.budget(message: "hi", contextWindow: 1_000_000, autoCompactThreshold: nil), AgentHandoff.budgetBytes,
                       "a large window is capped")
        let image = AgentChatAttachmentDescriptor(id: "a", name: "a.png", mimeType: "image/png", byteCount: 10)
        let budget = try AgentHandoff.budget(message: String(repeating: "x", count: 4000), contextWindow: 200_000,
                                             autoCompactThreshold: 20_000, occupancy: 5_000, attachments: [image])
        XCTAssertEqual(budget, 20_000 - 5_000 - 1_000 - 8_192, "the smaller of window and compaction threshold, less what is in it")
        XCTAssertThrowsError(try AgentHandoff.budget(message: String(repeating: "x", count: 40_000), contextWindow: 8_000,
                                                     autoCompactThreshold: nil)) { error in
            XCTAssertTrue(error is AgentHandoff.TooLong)
            XCTAssertFalse(error.localizedDescription.contains("!"))
        }
    }

    func testAHandoffKeepsConversationBeforeToolsAndNamesWhatItLeftOut() {
        var items = [AgentChatItem(kind: .user, text: "Build the importer")]
        for index in 0..<30 {
            items.append(AgentChatItem(id: "tool-\(index)", kind: .tool, text: "Bash",
                                       tool: AgentToolActivity(name: "Bash", input: "make \(index)",
                                                               output: String(repeating: "o", count: 1_900), status: .completed)))
            items.append(AgentChatItem(kind: .assistant, text: "Reply \(index)"))
        }
        items.append(AgentChatItem(id: "tool-last", kind: .tool, text: "Bash",
                                   tool: AgentToolActivity(name: "Bash", input: "make test", output: "All 12 passed", status: .completed)))
        items.append(AgentChatItem(kind: .user, text: "Newest request"))
        let prompt = AgentHandoff.prompt(for: "Go", previousProvider: "Codex", items: items, budget: 16 * 1024)
        XCTAssertTrue(prompt.contains("Build the importer"), "the first request stays")
        XCTAssertTrue(prompt.contains("Newest request"), "the latest user message stays")
        XCTAssertTrue(prompt.contains("Reply 29"), "the latest assistant message stays")
        XCTAssertTrue(prompt.contains("All 12 passed"), "the latest tool activity stays")
        XCTAssertTrue(prompt.contains("Reply 0\n") && prompt.contains("Reply 15\n"), "every turn comes before older tool activity")
        XCTAssertTrue(prompt.contains("make 29"), "newer tool activity fills what is left")
        XCTAssertFalse(prompt.contains("make 0\n"), "old tool activity gives way")
        XCTAssertTrue(prompt.contains("Left-out item IDs, newest last:"))
        XCTAssertTrue(prompt.contains("tool-24") || prompt.contains("tool-23"), "the newest left-out IDs are named")
        XCTAssertTrue(prompt.contains("not listed."), "older ones past the list are counted")
        XCTAssertTrue(prompt.contains("left out]"))
    }

    func testAHandoffKeepsTheEndOfACommandsOutput() {
        let output = "HEAD-OF-OUTPUT\n" + String(repeating: "é", count: 10_000) + "\nFAILED: 3 tests\nTraceback: boom"
        let items = [AgentChatItem(kind: .user, text: "Run the tests"),
                     AgentChatItem(kind: .tool, text: "Bash", tool: AgentToolActivity(name: "Bash", input: "swift test", output: output, status: .failed))]
        let prompt = AgentHandoff.prompt(for: "Fix it", previousProvider: "Claude Code", items: items)
        XCTAssertTrue(prompt.contains("FAILED: 3 tests\nTraceback: boom"), "the verdict at the end stays")
        XCTAssertFalse(prompt.contains("HEAD-OF-OUTPUT"), "the head goes")
        XCTAssertTrue(prompt.contains("[…earlier output cut]"))
        XCTAssertEqual(AgentHandoff.tail(output).count, AgentHandoff.toolOutputTailCharacters + "[…earlier output cut]\n".count)
        // The fence and slash-command quoting still hold.
        let quoted = AgentHandoff.prompt(for: "go", previousProvider: "Codex", items: [AgentChatItem(kind: .user, text: "Run /compact")],
                                         quotesSlashCommands: true)
        XCTAssertTrue(quoted.contains("/\u{2060}compact"))
        XCTAssertTrue(quoted.contains("<conversation_history_"))
    }

    // MARK: Installation gate and update lock

    func testAnUpdateWaitsForRunsAndHoldsNewOnesBack() async throws {
        let gate = AgentInstallationGate()
        let keys: Set<String> = ["/opt/homebrew/bin/claude"]
        let sibling: Set<String> = ["/opt/homebrew/bin/claude", "/Users/x/.claude-work/bin/claude"]
        let run = try gate.beginRun(keys)
        XCTAssertEqual(gate.activeRuns(sibling), 1, "instances sharing the CLI count together")
        final class Flag: @unchecked Sendable { var started = false }
        let flag = Flag()
        let update = Task {
            try await gate.update(sibling, drainTimeout: 10) { flag.started = true; return 1 }
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(flag.started, "the update waits for the running conversation")
        XCTAssertTrue(gate.isUpdating(keys))
        XCTAssertThrowsError(try gate.beginRun(keys, wait: 0.05), "no run starts while an update waits") { error in
            XCTAssertTrue(error is AgentInstallationGate.Updating)
        }
        run.end()
        _ = try await update.value
        XCTAssertTrue(flag.started)
        XCTAssertFalse(gate.isUpdating(keys))
        let after = try gate.beginRun(keys, wait: 0)
        after.end()
        XCTAssertEqual(gate.activeRuns(keys), 0)
    }

    func testAnUpdateLockExcludesOtherProcesses() throws {
        let directory = try root().appendingPathComponent("locks")
        let held = try AgentUpdateLock.acquire("npm:/opt/homebrew", directory: directory, timeout: 1)
        XCTAssertTrue(AgentUpdateLock.isHeld("npm:/opt/homebrew", directory: directory))
        XCTAssertFalse(AgentUpdateLock.isHeld("brew", directory: directory))
        XCTAssertThrowsError(try AgentUpdateLock.acquire("npm:/opt/homebrew", directory: directory, timeout: 0.1))
        // Another process sees it held: lockf(1) takes the same flock.
        let path = AgentUpdateLock.url("npm:/opt/homebrew", directory: directory).path
        let busy = try ProcessRunner.run("/usr/bin/lockf", ["-t", "0", path, "/usr/bin/true"], timeout: 5)
        XCTAssertNotEqual(busy.status, 0)
        held.release()
        let free = try ProcessRunner.run("/usr/bin/lockf", ["-t", "0", path, "/usr/bin/true"], timeout: 5)
        XCTAssertEqual(free.status, 0)
    }

    func testUpdateLocksStayInAPrivateFolderAndNeverFollowLinks() throws {
        XCTAssertFalse(AgentUpdateLock.defaultDirectory.path.hasPrefix("/tmp/"))
        XCTAssertFalse(AgentUpdateLock.defaultDirectory.path.hasPrefix("/private/tmp/"))

        let directory = try root().appendingPathComponent("locks")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o777])
        let target = try root().appendingPathComponent("elsewhere")
        try Data().write(to: target)
        try FileManager.default.createSymbolicLink(at: AgentUpdateLock.url("brew", directory: directory),
                                                   withDestinationURL: target)
        XCTAssertThrowsError(try AgentUpdateLock.acquire("brew", directory: directory, timeout: 0.1))
        XCTAssertFalse(AgentUpdateLock.isHeld("brew", directory: directory))

        let held = try AgentUpdateLock.acquire("npm", directory: directory, timeout: 1)
        defer { held.release() }
        let folder = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((folder[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let lock = try FileManager.default.attributesOfItem(atPath: held.url.path)
        let mode = try XCTUnwrap((lock[.posixPermissions] as? NSNumber)?.intValue)
        XCTAssertEqual(mode & 0o077, 0)
    }

    // MARK: Installations

    func testMiseVoltaYarnAndMacPortsInstallsAreRecognised() throws {
        let home = try root()
        let claude = AgentChatProvider.claude.spec
        // mise: an install under its data folder, proven by its listing.
        let miseBin = home.appendingPathComponent("tools/bin")
        let install = home.appendingPathComponent("mise/installs/npm-anthropic-ai-claude-code/2.1.0")
        let executable = try file(install.appendingPathComponent("bin/claude"))
        let mise = try file(miseBin.appendingPathComponent("mise"), """
        #!/bin/sh
        if [ "$1" = ls ]; then echo '{"npm:@anthropic-ai/claude-code":[{"version":"2.1.0","install_path":"\(install.path)"}]}'; fi
        """)
        let environment = ["PATH": miseBin.path + ":/usr/bin:/bin"]
        let viaMise = AgentProviderInstallation.detect(executable, spec: claude, environment: environment, home: home)
        XCTAssertEqual(viaMise, .mise(tool: "npm:@anthropic-ai/claude-code", mise: mise.path))
        XCTAssertEqual(viaMise.update?.arguments, ["upgrade", "npm:@anthropic-ai/claude-code"])
        XCTAssertEqual(viaMise.latestSource(claude), .mise(tool: "npm:@anthropic-ai/claude-code", mise: mise.path))
        XCTAssertEqual(viaMise.lockKey, "mise")

        // Volta: a link to volta-shim, with the package's image in Volta's home.
        let volta = home.appendingPathComponent("volta")
        let shim = try file(volta.appendingPathComponent("bin/volta-shim"))
        let voltaTool = try file(volta.appendingPathComponent("bin/volta"))
        try FileManager.default.createDirectory(at: volta.appendingPathComponent("tools/image/packages/@anthropic-ai/claude-code"),
                                                withIntermediateDirectories: true)
        let viaVolta = AgentProviderInstallation.detect(try link(volta.appendingPathComponent("bin/claude"), to: shim), spec: claude,
                                                        environment: ["PATH": "/usr/bin:/bin"], home: home)
        XCTAssertEqual(viaVolta, .volta(package: "@anthropic-ai/claude-code", volta: voltaTool.path))
        XCTAssertEqual(viaVolta.update?.arguments, ["install", "@anthropic-ai/claude-code@latest"])

        // Yarn's global folder.
        let yarnBin = home.appendingPathComponent("yarn-bin")
        let yarn = try file(yarnBin.appendingPathComponent("yarn"))
        let gemini = try file(home.appendingPathComponent(".config/yarn/global/node_modules/@google/gemini-cli/bin/gemini"))
        let viaYarn = AgentProviderInstallation.detect(gemini, spec: AgentChatProvider.gemini.spec,
                                                       environment: ["PATH": yarnBin.path + ":/usr/bin:/bin"], home: home)
        XCTAssertEqual(viaYarn, .yarn(package: "@google/gemini-cli", yarn: yarn.path))
        XCTAssertEqual(viaYarn.update?.arguments, ["global", "add", "@google/gemini-cli@latest"])

        // MacPorts: manual only, with the port named.
        let ports = home.appendingPathComponent("macports")
        let ported = try file(ports.appendingPathComponent("bin/claude"))
        try file(ports.appendingPathComponent("bin/port"), "#!/bin/sh\necho \"$2 is provided by: claude-code\"\n")
        let viaPorts = AgentProviderInstallation.detect(ported, spec: claude, environment: ["PATH": "/usr/bin:/bin"], home: home)
        XCTAssertEqual(viaPorts, .macPorts(port: "claude-code"))
        XCTAssertNil(viaPorts.update)
        XCTAssertEqual(viaPorts.manualCommand, "sudo port upgrade claude-code")
        XCTAssertEqual(viaPorts.label, "MacPorts")
    }

    func testHomebrewOwnsOnlyKegsUnderItsOwnPrefix() throws {
        let home = try root()
        let prefix = home.appendingPathComponent("homebrew")
        let brew = try file(prefix.appendingPathComponent("bin/brew"), "#!/bin/sh\n[ \"$1\" = --prefix ] && echo '\(prefix.path)'\n")
        let gemini = AgentChatProvider.gemini.spec
        let environment = ["PATH": prefix.appendingPathComponent("bin").path + ":/usr/bin:/bin"]
        let keg = try file(prefix.appendingPathComponent("Cellar/gemini-cli/0.9.0/bin/gemini"))
        XCTAssertEqual(AgentProviderInstallation.detect(keg, spec: gemini, environment: environment, home: home),
                       .homebrew(name: "gemini-cli", cask: false, brew: brew.path))
        let elsewhere = try file(home.appendingPathComponent("other/Cellar/gemini-cli/0.9.0/bin/gemini"))
        XCTAssertEqual(AgentProviderInstallation.detect(elsewhere, spec: gemini, environment: environment, home: home), .manual,
                       "another prefix's keg isn't this Homebrew's to upgrade")
    }

    func testVendorInstallersUpdateThemselvesAndOpenCodeStaysInItsGeneration() throws {
        let home = try root()
        // Claude Code's native build, on the channel its settings choose.
        let version = try file(home.appendingPathComponent(".local/share/claude/versions/2.1.300"))
        let launcher = try link(home.appendingPathComponent(".local/bin/claude"), to: version)
        try file(home.appendingPathComponent(".claude/settings.json"), #"{"autoUpdatesChannel":"stable"}"#, mode: 0o644)
        let claude = AgentProviderInstallation.detect(launcher, spec: AgentChatProvider.claude.spec, environment: ["PATH": "/usr/bin:/bin"], home: home)
        XCTAssertEqual(claude.update?.arguments, ["update"])
        XCTAssertEqual(claude.latestSource(AgentChatProvider.claude.spec),
                       .claudeNative(URL(string: "https://downloads.claude.ai/claude-code-releases/stable")!))

        // Codex's standalone build updates through its own CODEX_HOME.
        let codexHome = home.appendingPathComponent(".codex")
        let codex = try file(codexHome.appendingPathComponent("packages/standalone/releases/0.130.0/codex"))
        let standalone = AgentProviderInstallation.detect(codex, spec: AgentChatProvider.codex.spec, environment: ["PATH": "/usr/bin:/bin"], home: home)
        XCTAssertEqual(standalone, .native(executable: codex.path, arguments: ["update"], environment: ["CODEX_HOME": codexHome.path],
                                           latest: .codexNative))
        XCTAssertEqual(standalone.updateEnvironment, ["CODEX_HOME": codexHome.path])
        XCTAssertEqual(AgentProviderLatestVersions.codexChannelVersion(["tag_name": "rust-v0.131.2"]), "0.131.2")
        XCTAssertNil(AgentProviderLatestVersions.codexChannelVersion(["tag_name": "nightly"]))

        // OpenCode: 1.x is `opencode-ai`, 2.x `@opencode/cli`; its curl install upgrades itself.
        let spec = AgentChatProvider.openCode.spec
        XCTAssertEqual(AgentProviderInstallation.packageName(spec, version: "1.4.2"), "opencode-ai")
        XCTAssertEqual(AgentProviderInstallation.packageName(spec, version: "2.3.0"), "@opencode/cli")
        XCTAssertEqual(AgentProviderInstallation.manual.latestSource(spec, version: "1.4.2"), .npm("opencode-ai"))
        let curl = try file(home.appendingPathComponent(".opencode/bin/opencode"))
        XCTAssertEqual(AgentProviderInstallation.detect(curl, spec: spec, environment: ["PATH": "/usr/bin:/bin"], home: home),
                       .native(executable: curl.path, arguments: ["upgrade", "--method", "curl"], environment: ["HOME": home.path], latest: nil))
    }

    func testALatestVersionSurvivesAFailedLookup() async {
        final class Clock: @unchecked Sendable { var now = Date(); var answer: String? = "1.0.0" }
        let clock = Clock()
        let versions = AgentProviderLatestVersions(now: { clock.now }, lookup: { _ in clock.answer })
        let first = await versions.latest(.npm("pkg"))
        XCTAssertEqual(first, "1.0.0")
        clock.answer = nil
        clock.now += 3601
        let blip = await versions.latest(.npm("pkg"))
        XCTAssertEqual(blip, "1.0.0", "a network blip keeps the last version found")
        XCTAssertEqual(AgentProviderLatestVersions.pnpmOutdated(Data(#"{"pkg":{"current":"1.0.0","latest":"1.2.0"}}"#.utf8), package: "pkg"), "1.2.0")
        XCTAssertEqual(AgentProviderLatestVersions.pnpmInstalled(Data(#"[{"dependencies":{"pkg":{"version":"1.1.0"}}}]"#.utf8), package: "pkg"), "1.1.0")
    }

    // MARK: Probe and status caches

    func testVersionProbesAreCachedByTheFileTheyRanButNeverForShims() throws {
        let directory = try root()
        let binary = directory.appendingPathComponent("tool")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: binary)
        let cacheURL = directory.appendingPathComponent("probes.json")
        let cache = AgentBinaryProbeCache(url: cacheURL)
        var probes = 0
        let answer = { () -> ProcessOutput? in probes += 1; return ProcessOutput(stdout: Data("1.2.3".utf8), stderr: Data(), status: 0, truncated: false) }
        XCTAssertNotNil(AgentBinaryProbeCache.fingerprint(binary))
        XCTAssertEqual(cache.output(binary, probe: answer)?.stdoutText, "1.2.3")
        XCTAssertEqual(cache.output(binary, probe: answer)?.stdoutText, "1.2.3")
        XCTAssertEqual(probes, 1, "the second probe is a hit")
        XCTAssertEqual(AgentBinaryProbeCache(url: cacheURL).output(binary, probe: answer)?.stdoutText, "1.2.3")
        XCTAssertEqual(probes, 1, "and so is one after a restart")
        // A changed file is a miss.
        let handle = try FileHandle(forWritingTo: binary)
        try handle.seekToEnd(); try handle.write(contentsOf: Data([0])); try handle.close()
        _ = cache.output(binary, probe: answer)
        XCTAssertEqual(probes, 2)
        // Scripts and shims run whatever they find, so they're probed every time.
        let script = try file(directory.appendingPathComponent("script"))
        XCTAssertNil(AgentBinaryProbeCache.fingerprint(script))
        let shim = try link(directory.appendingPathComponent("bin/claude"), to: try file(directory.appendingPathComponent("volta/volta-shim"), "binary"))
        XCTAssertNil(AgentBinaryProbeCache.fingerprint(shim))
        _ = cache.output(script, probe: answer); _ = cache.output(script, probe: answer)
        XCTAssertEqual(probes, 4)
        // A failed probe isn't kept.
        let failing = { () -> ProcessOutput? in probes += 1; return ProcessOutput(stdout: Data(), stderr: Data(), status: 1, truncated: false) }
        let other = directory.appendingPathComponent("other")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/false"), to: other)
        _ = cache.output(other, probe: failing); _ = cache.output(other, probe: failing)
        XCTAssertEqual(probes, 6)
    }

    @discardableResult
    private func grok(in directory: URL, failing: Bool) throws -> URL {
        try file(directory.appendingPathComponent("grok"), """
        #!/bin/sh
        \(failing ? "exit 1" : "")
        case "$1" in
          --version) echo "grok 1.1.0" ;;
          models) echo "You are logged in." ;;
        esac
        """)
    }

    func testChecksAreKeptAcrossRestartsAndOneFailureIsGivenThirtySeconds() async throws {
        let directory = try root()
        final class Clock: @unchecked Sendable { var now = Date(); var rechecks: [TimeInterval] = [] }
        let clock = Clock()
        let cli = try grok(in: directory, failing: false)
        func store() -> AgentProviderStore {
            let store = AgentProviderStore(url: directory.appendingPathComponent("agent-providers.json"), environment: { ["PATH": "/usr/bin:/bin"] },
                                           now: { clock.now }, latestVersions: AgentProviderLatestVersions(lookup: { _ in nil }))
            store.scheduleRecheck = { delay, _ in clock.rechecks.append(delay) }
            return store
        }
        let first = store()
        var config = AgentProviderConfig.builtIn(.grok)
        config.executable = cli.path
        _ = try first.write(AgentProviderSettings(providers: [config]))
        let checked = await first.check()
        XCTAssertEqual(checked.health(config.id)?.status, .ready)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("provider-status-cache.json").path))

        // A restarted server shows the last check before its own.
        let second = store()
        XCTAssertEqual(second.state().health(config.id)?.status, .ready)
        XCTAssertEqual(second.state().health(config.id)?.version, "1.1.0")

        // One failure keeps it ready and checks again in 30 seconds.
        try grok(in: directory, failing: true)
        clock.now += 5
        let once = await second.check()
        XCTAssertEqual(once.health(config.id)?.status, .ready, "a single failure is held back")
        XCTAssertEqual(clock.rechecks, [AgentProviderStore.transientFailureGrace])
        clock.now += 10
        let soon = await second.check()
        XCTAssertEqual(soon.health(config.id)?.status, .ready, "still within the grace")
        clock.now += 25
        let later = await second.check()
        XCTAssertEqual(later.health(config.id)?.status, .error, "a failure that lasts shows")

        // A recovery clears it, so the next single failure is held back again.
        try grok(in: directory, failing: false)
        _ = await second.check()
        try grok(in: directory, failing: true)
        let again = await second.check()
        XCTAssertEqual(again.health(config.id)?.status, .ready)

        // A cached check of another CLI isn't shown.
        config.executable = directory.appendingPathComponent("elsewhere").path
        try JSONEncoder().encode(AgentProviderSettings(providers: [config])).write(to: directory.appendingPathComponent("agent-providers.json"))
        XCTAssertNil(store().state().health(config.id))
    }

    // MARK: Protocol log

    func testTheProtocolLogKeepsControlFramesRedactedAndBounded() throws {
        let directory = try root()
        var limits = AgentProtocolLogger.Limits()
        limits.maxPayloadBytes = 4 * 1024
        limits.maxDepth = 4
        let logger = AgentProtocolLogger(directory: directory, limits: limits)
        let session = SessionId().description
        func frame(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }
        logger.native(session: session, direction: "in", line: frame(["method": "item/agentMessage/delta", "params": ["delta": "streamed"]]))
        logger.native(session: session, direction: "in", line: frame(["method": "session/update",
                                                                       "params": ["update": ["sessionUpdate": "agent_thought_chunk"]]]))
        logger.native(session: session, direction: "in", line: frame(["type": "stream_event",
                                                                       "event": ["type": "content_block_delta", "delta": ["type": "text_delta"]]]))
        logger.native(session: session, direction: "in", line: frame(["method": "item/started", "params": ["tool": "Bash",
                                                                       "env": "ANTHROPIC_API_KEY=sk-ant-abcdefghijklmnopqrstuvwxyz0123"]]))
        logger.native(session: session, sent: ["method": "turn/start", "params": ["text": String(repeating: "x", count: 20_000)]])
        logger.native(session: session, direction: "in", line: frame(["a": ["b": ["c": ["d": ["e": ["f": 1]]]]]]))
        logger.log(session: session, stream: .canonical, payload: ["event": "textDelta"])
        logger.log(session: session, stream: .canonical, payload: ["event": "turnFailed", "failure": ["kind": "network"]])
        logger.log(session: session, stream: .orchestration, payload: ["request": "send"])
        logger.flush()
        let text = try String(contentsOf: logger.url(session), encoding: .utf8)
        let lines = text.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 5, text)
        XCTAssertFalse(text.contains("streamed"))
        XCTAssertFalse(text.contains("agent_thought_chunk"))
        XCTAssertFalse(text.contains("text_delta"))
        XCTAssertTrue(text.contains("item/started"))
        XCTAssertFalse(text.contains("sk-ant-abcdef"), "secrets are redacted")
        XCTAssertTrue(text.contains("[REDACTED]"))
        XCTAssertTrue(text.contains(#""stream":"NTIVE""#) && text.contains(#""stream":"CANON""#) && text.contains(#""stream":"ORCH""#))
        XCTAssertTrue(text.contains("nested too deep"))
        for line in lines { XCTAssertLessThan(line.utf8.count, limits.maxPayloadBytes + 512, "every record is bounded") }
        XCTAssertNil(AgentProtocolLogger.canonical(.textDelta(id: "a", text: "b")))
        let reading = SessionId()
        let record = AgentProtocolLogger.orchestration(.read(session: reading))
        XCTAssertEqual(record?.session, reading.description)
        XCTAssertEqual(record?.payload["request"] as? String, "read")
    }

    func testTheProtocolLogRotatesAndPrunes() throws {
        let directory = try root()
        final class Clock: @unchecked Sendable { var now = Date() }
        let clock = Clock()
        var limits = AgentProtocolLogger.Limits()
        limits.maxFileBytes = 2_000
        limits.maxFiles = 3
        limits.maxTotalBytes = 100_000
        limits.pruneInterval = 0
        let logger = AgentProtocolLogger(directory: directory, limits: limits, now: { clock.now })
        for index in 0..<60 { logger.log(session: "rotating", stream: .orchestration, payload: ["request": "send", "n": index, "pad": String(repeating: "p", count: 200)]) }
        logger.flush()
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        XCTAssertTrue(names.isSuperset(of: ["rotating.ndjson", "rotating.1.ndjson", "rotating.2.ndjson"]), "\(names)")
        XCTAssertFalse(names.contains("rotating.3.ndjson"), "only maxFiles are kept")
        for name in names {
            let size = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path)[.size] as? Int ?? 0
            XCTAssertLessThanOrEqual(size, limits.maxFileBytes)
        }
        // Logs past the age limit go, then the oldest past the total.
        let old = directory.appendingPathComponent("old.ndjson")
        try Data("{}\n".utf8).write(to: old)
        try FileManager.default.setAttributes([.modificationDate: clock.now.addingTimeInterval(-15 * 24 * 3600)], ofItemAtPath: old.path)
        logger.prune()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        let big = directory.appendingPathComponent("big.ndjson")
        try Data(count: 200_000).write(to: big)
        try FileManager.default.setAttributes([.modificationDate: clock.now.addingTimeInterval(-3600)], ofItemAtPath: big.path)
        logger.prune()
        XCTAssertFalse(FileManager.default.fileExists(atPath: big.path), "the oldest go past the total")
        XCTAssertTrue(FileManager.default.fileExists(atPath: logger.url("rotating").path))
        XCTAssertTrue(logger.url("../escape").lastPathComponent.hasPrefix("session-"), "a session name never picks a path")
        XCTAssertTrue(AgentProtocolLogger.disabled(by: ["TAB_AGENT_PROTOCOL_LOG": "0"]))
        XCTAssertFalse(AgentProtocolLogger.disabled(by: [:]))
    }

    // MARK: macOS privacy

    func testAMacOSPrivacyRefusalSaysWhereToAllowIt() {
        let text = "Error: EPERM: operation not permitted, scandir '/Users/me/Desktop/project'"
        XCTAssertTrue(AgentFailureClassifier.deniedByMacOSPrivacy(text))
        XCTAssertTrue(AgentFailureClassifier.deniedByMacOSPrivacy("ls: .: Operation not permitted"))
        XCTAssertFalse(AgentFailureClassifier.deniedByMacOSPrivacy("Permission granted"))
        let failure = AgentFailureClassifier.classify(text, provider: "Codex")
        XCTAssertTrue(failure.message.contains("System Settings › Privacy & Security › Files and Folders"), failure.message)
        XCTAssertEqual(failure.recovery, .retry)
        XCTAssertFalse(failure.message.contains("!"))
        let exit = AgentRuntime.exitFailure(provider: "Claude Code", code: 1, stderr: text)
        XCTAssertEqual(exit.kind, .processCrashed)
        XCTAssertTrue(exit.message.contains("Files and Folders"), exit.message)
        XCTAssertTrue(AgentFailureClassifier.processExitGuidance("boom").contains("Settings › Agents"))
        // A network error that mentions EPERM stays a network error.
        XCTAssertEqual(AgentFailureClassifier.classify("connect ECONNREFUSED", provider: "Codex").kind, .network)
        let start = Date()
        XCTAssertEqual(AgentFailureClassifier.providerRetryBudget, 600)
        XCTAssertFalse(AgentFailureClassifier.retryBudgetExhausted(since: start, now: start + 599))
        XCTAssertTrue(AgentFailureClassifier.retryBudgetExhausted(since: start, now: start + 600))
    }

    // MARK: Document text

    private func zip(_ files: [String: String], to url: URL) throws {
        let folder = url.deletingLastPathComponent().appendingPathComponent("zip-\(UUID().uuidString.prefix(6))")
        for (name, text) in files { try file(folder.appendingPathComponent(name), text, mode: 0o644) }
        let output = try ProcessRunner.run("/usr/bin/zip", ["-q", "-r", url.path] + files.keys.sorted(), directory: folder.path, timeout: 20)
        XCTAssertTrue(output.succeeded, output.stderrText)
    }

    func testDocumentTextComesFromNotebooksRTFAndOfficeArchives() throws {
        let directory = try root()
        let notebook = directory.appendingPathComponent("analysis.ipynb")
        try file(notebook, #"""
        {"cells":[{"cell_type":"markdown","source":["# Results\n","All good"]},
                  {"cell_type":"code","source":"print(1+1)","outputs":[{"output_type":"stream","text":["2\n"]},
                   {"output_type":"error","ename":"ValueError","evalue":"bad"}]}],"nbformat":4}
        """#, mode: 0o644)
        let sidecar = try XCTUnwrap(AgentDocumentText.ensure(notebook))
        XCTAssertEqual(sidecar.path, notebook.path + ".txt")
        let notes = try String(contentsOf: sidecar, encoding: .utf8)
        XCTAssertTrue(notes.contains("# Results\nAll good"))
        XCTAssertTrue(notes.contains("print(1+1)"))
        XCTAssertTrue(notes.contains("# Out:\n2"))
        XCTAssertTrue(notes.contains("ValueError: bad"))

        let rtf = directory.appendingPathComponent("letter.rtf")
        try file(rtf, #"{\rtf1\ansi{\fonttbl\f0\fswiss Helvetica;}{\colortbl;\red0\green0\blue0;}\f0\pard Dear team,\par Caf\'e9 \u8364? price\tab ok\par{\*\generator Hidden}}"#, mode: 0o644)
        let letter = try AgentDocumentText.extract(rtf)
        XCTAssertEqual(letter, "Dear team,\nCafé € price\tok")

        let docx = directory.appendingPathComponent("spec.docx")
        try zip(["[Content_Types].xml": "<Types/>",
                 "word/document.xml": #"<w:document xmlns:w="w"><w:body><w:p><w:r><w:t>Hello</w:t></w:r><w:r><w:tab/><w:t xml:space="preserve"> world</w:t></w:r></w:p><w:p><w:r><w:t>Second &amp; last</w:t></w:r></w:p></w:body></w:document>"#],
                to: docx)
        XCTAssertEqual(try AgentDocumentText.extract(docx), "Hello\t world\nSecond & last")

        let xlsx = directory.appendingPathComponent("data.xlsx")
        try zip(["xl/sharedStrings.xml": #"<sst><si><t>Name</t></si><si><r><t>Al</t></r><r><t>ice</t></r></si></sst>"#,
                 "xl/worksheets/sheet1.xml": #"<worksheet><sheetData><row><c t="s"><v>0</v></c><c><v>42</v></c></row><row><c t="s"><v>1</v></c><c t="inlineStr"><is><t>x</t></is></c></row></sheetData></worksheet>"#],
                to: xlsx)
        XCTAssertEqual(try AgentDocumentText.extract(xlsx), "Sheet 1\nName\t42\nAlice\tx")

        let epub = directory.appendingPathComponent("book.epub")
        try zip(["META-INF/container.xml": #"<container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>"#,
                 "OEBPS/content.opf": #"<package><manifest><item id="c2" href="two.xhtml"/><item id="c1" href="one.xhtml"/></manifest><spine><itemref idref="c1"/><itemref idref="c2"/></spine></package>"#,
                 "OEBPS/one.xhtml": #"<html><head><title>T</title><style>p{}</style></head><body><h1>Chapter one</h1><p>It began.</p></body></html>"#,
                 "OEBPS/two.xhtml": "<html><body><p>It ended&nbsp;well.</p></body></html>"],
                to: epub)
        let book = try AgentDocumentText.extract(epub)
        XCTAssertEqual(book, "Chapter one\nIt began.\n\nIt ended well.")

        let odt = directory.appendingPathComponent("notes.odt")
        try zip(["content.xml": #"<office:document-content xmlns:office="o" xmlns:text="t"><office:body><office:text><text:h>Title</text:h><text:p>One<text:s text:c="2"/>two</text:p></office:text></office:body></office:document-content>"#],
                to: odt)
        XCTAssertEqual(try AgentDocumentText.extract(odt), "Title\nOne  two")

        // Too large, or not a document this reads.
        let huge = directory.appendingPathComponent("huge.docx")
        FileManager.default.createFile(atPath: huge.path, contents: nil)
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: UInt64(AgentDocumentText.maxInputBytes + 1))
        try handle.close()
        XCTAssertThrowsError(try AgentDocumentText.extract(huge))
        XCTAssertNil(AgentDocumentText.ensure(huge))
        XCTAssertFalse(FileManager.default.fileExists(atPath: huge.path + ".txt"))
        XCTAssertNil(AgentDocumentText.ensure(directory.appendingPathComponent("photo.png")))
        let long = String(repeating: "é", count: AgentDocumentText.maxOutputBytes)
        XCTAssertLessThanOrEqual(AgentDocumentText.bounded(long).utf8.count, AgentDocumentText.maxOutputBytes)
    }

    func testAnAttachedDocumentIsSentWithItsText() async throws {
        let root = try root()
        let notebook = AgentChatAttachment(name: "run.ipynb", mimeType: "application/x-ipynb+json",
                                           data: Data(#"{"cells":[{"cell_type":"code","source":"x = 1"}]}"#.utf8))
        let image = AgentChatAttachment(name: "a.txt", mimeType: "text/plain", data: Data("plain".utf8))
        let staged = try await AgentAttachments.stageOffQueue([notebook, image], root: root)
        let sidecar = AgentDocumentText.sidecar(staged[0].url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertTrue(try String(contentsOf: sidecar, encoding: .utf8).contains("x = 1"))
        let prompt = AgentAttachments.prompt(text: "Look", attachments: staged)
        XCTAssertTrue(prompt.contains(sidecar.path), prompt)
        XCTAssertTrue(prompt.contains("extracted text"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged[1].url.path + ".txt"))
        let plain = AgentAttachments.prompt(text: "Look", attachments: [staged[1]])
        XCTAssertFalse(plain.contains("extracted text"), "the note appears only with a document")
    }
}

// MARK: Secrets at rest

extension AgentProviderReliabilityTests {
    func testTheStatusCacheKeepsNoVariableValuesAndBothFilesAreTheOwners() async throws {
        let directory = try root()
        let cli = try grok(in: directory, failing: false)
        let settingsURL = directory.appendingPathComponent("agent-providers.json")
        let cacheURL = directory.appendingPathComponent("provider-status-cache.json")
        // A cache an older build left readable by others is narrowed on the next start.
        try file(cacheURL, "{}", mode: 0o644)
        func store() -> AgentProviderStore {
            AgentProviderStore(url: settingsURL, environment: { ["PATH": "/usr/bin:/bin"] },
                               latestVersions: AgentProviderLatestVersions(lookup: { _ in nil }))
        }
        let first = store()
        var config = AgentProviderConfig.builtIn(.grok)
        config.executable = cli.path
        config.environment = [AgentProviderVariable(name: "XAI_API_KEY", value: "xai-PLAINTEXTSECRET0123456789")]
        _ = try first.write(AgentProviderSettings(providers: [config]))
        _ = await first.check()
        let cache = try String(contentsOf: cacheURL, encoding: .utf8)
        XCTAssertFalse(cache.contains("PLAINTEXTSECRET"), "the cache names the CLI by a digest, not its variables")
        XCTAssertFalse(cache.contains("XAI_API_KEY"))
        for url in [settingsURL, cacheURL] {
            let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600, url.lastPathComponent)
        }
        XCTAssertEqual(store().state().health(config.id)?.status, .ready, "a restarted server still finds its checks")
    }
}
