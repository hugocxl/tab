import CryptoKit
import Foundation
import TabCore
import TabProtocol
import XCTest
@testable import TabServer

/// The ACP registry and its managed installs, the habits of particular ACP agents, Vercel's
/// fx and MCP servers over ACP: pure readers against recorded shapes, installs against
/// stand-in downloads and package managers, and the runtime against scripted agents. Never a
/// real registry, account or package manager.
final class AcpRegistryAndQuirksTests: XCTestCase {
    private var temporary: [URL] = []
    private var fixture: AgentRuntimeFixture?

    override func tearDown() {
        for url in temporary { try? FileManager.default.removeItem(at: url) }
        temporary = []
        fixture?.remove()
        fixture = nil
        super.tearDown()
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tab-acp-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        temporary.append(url)
        return url
    }

    private func json(_ value: Any) -> Data { try! JSONSerialization.data(withJSONObject: value) }

    // MARK: - Registry index

    private static let agentRows: [[String: Any]] = [
        ["id": "gemini", "name": "Gemini CLI", "version": "0.20.0", "description": "Google's agent", "authors": ["Google"],
         "distribution": ["npx": ["package": "@google/gemini-cli@0.20.0", "args": ["--experimental-acp"]]]],
        ["id": "goose", "name": "Goose", "version": "1.9.0", "description": "Block's agent", "authors": ["Block"],
         "website": "https://block.github.io/goose",
         "distribution": ["binary": ["darwin-aarch64": ["archive": "https://example.com/goose.tar.gz", "cmd": "./goose",
                                                        "args": ["acp"], "sha256": String(repeating: "a", count: 64)]]]],
        ["id": "fast-agent", "name": "fast-agent", "version": "0.3.1", "description": "Python agent",
         "distribution": ["uvx": ["package": "fast-agent-acp==0.3.1"]]],
        ["id": "linux-only", "name": "Linux only", "version": "1.0.0", "description": "x",
         "distribution": ["binary": ["linux-x86_64": ["archive": "https://example.com/a.zip", "cmd": "a"]]]],
        // Invalid ones: an unpinned package, a plain HTTP link, an ID with capitals, a version of "..".
        ["id": "loose", "name": "Loose", "version": "1.0.0", "description": "x", "distribution": ["npx": ["package": "loose@latest"]]],
        ["id": "plain", "name": "Plain", "version": "1.0.0", "description": "x", "website": "http://example.com", "distribution": [:]],
        ["id": "Caps", "name": "Caps", "version": "1.0.0", "description": "x", "distribution": [:]],
        ["id": "dots", "name": "Dots", "version": "..", "description": "x", "distribution": [:]],
        ["id": "gemini", "name": "Gemini again", "version": "9.9.9", "description": "repeat", "distribution": [:]],
    ]

    func testTheIndexKeepsValidAgentsAndLeavesOutUnsafeOnes() throws {
        let index = try AcpRegistry.decode(json(["version": "1.0.0", "agents": Self.agentRows]))
        XCTAssertEqual(index.agents.map(\.id), ["gemini", "goose", "fast-agent", "linux-only"])
        let gemini = try XCTUnwrap(index.agents.first)
        XCTAssertEqual(gemini.npx?.name, "@google/gemini-cli")
        XCTAssertEqual(gemini.npx?.version, "0.20.0")
        XCTAssertEqual(gemini.npx?.args, ["--experimental-acp"])
        XCTAssertEqual(index.agents[1].binary["darwin-aarch64"]?.sha256, String(repeating: "a", count: 64))
        XCTAssertEqual(index.agents[2].uvx?.name, "fast-agent-acp")
        XCTAssertEqual(AcpRegistry.distributions(index.agents[3]), [])
    }

    func testAnIndexOfTheWrongShapeOrSizeIsRefused() {
        XCTAssertThrowsError(try AcpRegistry.decode(Data("[]".utf8)))
        XCTAssertThrowsError(try AcpRegistry.decode(json(["version": "../x", "agents": []])))
        XCTAssertThrowsError(try AcpRegistry.decode(Data(count: AcpRegistry.maxResponseBytes + 1)))
        XCTAssertThrowsError(try AcpRegistry.decode(json(["version": "1", "agents": Array(repeating: [String: Any](), count: AcpRegistry.maxAgents + 1)])))
    }

    func testPackagesMustBePinnedAndCommandsStayInTheirFolder() {
        XCTAssertEqual(AcpRegistry.npxPackage("@scope/agent@v1.2.3-beta.1")?.version, "1.2.3-beta.1")
        XCTAssertEqual(AcpRegistry.npxPackage("@scope/agent@1.2.3")?.name, "@scope/agent")
        XCTAssertNil(AcpRegistry.npxPackage("agent@^1.2.3"))
        XCTAssertNil(AcpRegistry.npxPackage("agent"))
        XCTAssertEqual(AcpRegistry.uvxPackage("agent==2.0.0")?.name, "agent")
        XCTAssertEqual(AcpRegistry.uvxPackage("agent@2.0.0")?.version, "2.0.0")
        XCTAssertNil(AcpRegistry.uvxPackage("agent>=2.0.0"))
        XCTAssertNil(AcpRegistry.httpsURL("https://user:pass@example.com/a"))
        XCTAssertNil(AcpRegistry.httpsURL("http://example.com/a"))
        XCTAssertEqual(AcpRegistry.commandSegments("./bin/agent"), ["bin", "agent"])
        XCTAssertNil(AcpRegistry.commandSegments("../agent"))
        XCTAssertNil(AcpRegistry.commandSegments("/usr/bin/agent"))
        XCTAssertNil(AcpRegistry.commandSegments("C:\\agent.exe"))
        XCTAssertNil(AcpRegistry.commandSegments("bin/./agent"))
    }

    func testSearchRanksExactThenPrefixThenTokensThenAuthorsThenDescription() throws {
        let index = try AcpRegistry.decode(json(["version": "1", "agents": Self.agentRows]))
        XCTAssertEqual(AcpRegistry.search(index, query: "goose").map(\.id), ["goose"])
        XCTAssertEqual(AcpRegistry.search(index, query: "gem").map(\.id), ["gemini"])
        XCTAssertEqual(AcpRegistry.search(index, query: "agent").map(\.id), ["fast-agent", "gemini", "goose"])
        XCTAssertEqual(AcpRegistry.search(index, query: "block").map(\.id), ["goose"])
        XCTAssertEqual(AcpRegistry.search(index, query: "python").map(\.id), ["fast-agent"])
        XCTAssertEqual(AcpRegistry.search(index, query: "").map(\.id), ["fast-agent", "gemini", "goose"], "only what installs here")
        XCTAssertEqual(AcpRegistry.search(index, query: "", installableOnly: false).count, 4)
        XCTAssertEqual(AcpRegistry.search(index, query: "", limit: 1).count, 1)
        XCTAssertNil(AcpRegistry.searchRank(index.agents[0], query: "nothing-like-it"))
    }

    func testTheServiceKeepsTheIndexForFiveMinutes() async throws {
        final class Counter: @unchecked Sendable { var fetches = 0; var now = Date(timeIntervalSince1970: 0) }
        let counter = Counter()
        let body = json(["version": "1", "agents": Self.agentRows])
        let service = AcpRegistryService(fetch: { _ in counter.fetches += 1; return body }, now: { counter.now })
        _ = try await service.index()
        _ = try await service.search("goose")
        XCTAssertEqual(counter.fetches, 1)
        counter.now = counter.now.addingTimeInterval(299)
        _ = try await service.index()
        XCTAssertEqual(counter.fetches, 1)
        counter.now = counter.now.addingTimeInterval(2)
        let goose = try await service.agent("goose")
        XCTAssertEqual(goose?.name, "Goose")
        XCTAssertEqual(counter.fetches, 2)
        _ = try await service.index(refresh: true)
        XCTAssertEqual(counter.fetches, 3)
    }

    // MARK: - Installs

    private func agent(_ id: String = "demo", binary: AcpRegistryAgent.BinaryTarget? = nil, npx: AcpRegistryAgent.Package? = nil,
                       uvx: AcpRegistryAgent.Package? = nil) -> AcpRegistryAgent {
        AcpRegistryAgent(id: id, name: "Demo", version: "1.0.0", description: "", authors: [], license: nil, website: nil,
                         repository: nil, icon: nil, binary: binary.map { ["darwin-aarch64": $0] } ?? [:], npx: npx, uvx: uvx)
    }

    private static func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    func testARawBinaryInstallsWhenItsDigestMatchesAndUninstallsCleanly() async throws {
        let root = try folder()
        let payload = Data("#!/bin/sh\necho agent\n".utf8)
        let installer = AcpRegistryInstaller(root: root, download: { _, destination, _ in try payload.write(to: destination) })
        let target = AcpRegistryAgent.BinaryTarget(archive: URL(string: "https://example.com/demo")!, cmd: "bin/demo",
                                                   sha256: Self.sha(payload), args: ["acp"], env: ["DEMO": "1"])
        let receipt = try await installer.install(agent(binary: target))
        XCTAssertEqual(receipt.distribution, .binary)
        XCTAssertEqual(receipt.archiveSHA256, Self.sha(payload))
        XCTAssertEqual(receipt.arguments, ["acp"])
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: receipt.executablePath))
        XCTAssertTrue(receipt.executablePath.hasSuffix("/demo/1.0.0-binary/bin/demo"))
        XCTAssertEqual(installer.inspect("demo"), receipt)
        XCTAssertTrue(installer.isCurrent(agent(binary: target)))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".") }
        XCTAssertEqual(leftovers, [], "no unpack folder or lock stays behind")
        try await installer.uninstall("demo")
        XCTAssertNil(installer.inspect("demo"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("demo").path))
    }

    func testADownloadThatDoesNotMatchItsDigestIsNotInstalled() async throws {
        let root = try folder()
        let installer = AcpRegistryInstaller(root: root, download: { _, destination, _ in try Data("tampered".utf8).write(to: destination) })
        let target = AcpRegistryAgent.BinaryTarget(archive: URL(string: "https://example.com/demo")!, cmd: "demo",
                                                   sha256: String(repeating: "0", count: 64), args: [], env: [:])
        do {
            try await installer.install(agent(binary: target))
            XCTFail("installed a tampered download")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("SHA-256"), error.localizedDescription)
        }
        XCTAssertNil(installer.inspect("demo"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    private func tarball(_ build: (URL) throws -> Void, arguments: [String]) throws -> Data {
        let work = try folder()
        try build(work)
        let archive = work.appendingPathComponent("out.tar.gz")
        let output = try ProcessRunner.run("/usr/bin/tar", ["-czf", archive.path] + arguments, directory: work.path)
        XCTAssertTrue(output.succeeded, output.stderrText)
        return try Data(contentsOf: archive)
    }

    func testAnArchiveUnpacksAndItsCommandRuns() async throws {
        let data = try tarball({ work in
            try FileManager.default.createDirectory(at: work.appendingPathComponent("pkg/bin"), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: work.appendingPathComponent("pkg/bin/agent"))
        }, arguments: ["pkg"])
        let root = try folder()
        let installer = AcpRegistryInstaller(root: root, download: { _, destination, _ in try data.write(to: destination) })
        let target = AcpRegistryAgent.BinaryTarget(archive: URL(string: "https://example.com/agent.tar.gz")!, cmd: "./pkg/bin/agent",
                                                   sha256: Self.sha(data), args: [], env: [:])
        let receipt = try await installer.install(agent(binary: target))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: receipt.executablePath))
    }

    func testAnArchiveWithAnEntryOutsideItsFolderIsRefused() async throws {
        let data = try tarball({ work in
            try Data("x".utf8).write(to: work.appendingPathComponent("evil"))
        }, arguments: ["-s", ",^evil,../evil,", "evil"])
        let root = try folder()
        let installer = AcpRegistryInstaller(root: root, download: { _, destination, _ in try data.write(to: destination) })
        let target = AcpRegistryAgent.BinaryTarget(archive: URL(string: "https://example.com/agent.tgz")!, cmd: "evil",
                                                   sha256: Self.sha(data), args: [], env: [:])
        do {
            try await installer.install(agent(binary: target))
            XCTFail("unpacked an entry outside its folder")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("outside"), error.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.deletingLastPathComponent().appendingPathComponent("evil").path))
        XCTAssertTrue(AcpRegistryInstaller.entriesStayInside("./\npkg/\npkg/bin/agent\n"))
        XCTAssertFalse(AcpRegistryInstaller.entriesStayInside("pkg/\n../escape\n"))
        XCTAssertFalse(AcpRegistryInstaller.entriesStayInside("/etc/passwd\n"))
    }

    func testASymbolicLinkLeadingOutOfTheFolderIsRefused() async throws {
        let data = try tarball({ work in
            try FileManager.default.createSymbolicLink(atPath: work.appendingPathComponent("agent").path, withDestinationPath: "/bin/sh")
        }, arguments: ["agent"])
        let root = try folder()
        let installer = AcpRegistryInstaller(root: root, download: { _, destination, _ in try data.write(to: destination) })
        let target = AcpRegistryAgent.BinaryTarget(archive: URL(string: "https://example.com/agent.tar.gz")!, cmd: "agent",
                                                   sha256: Self.sha(data), args: [], env: [:])
        do {
            try await installer.install(agent(binary: target))
            XCTFail("installed a link out of its folder")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("link"), error.localizedDescription)
        }
        let inside = try folder()
        try Data().write(to: inside.appendingPathComponent("real"))
        try FileManager.default.createSymbolicLink(atPath: inside.appendingPathComponent("alias").path, withDestinationPath: "real")
        XCTAssertNoThrow(try AcpRegistryInstaller.checkContained(inside))
    }

    /// A folder holding stand-ins named `npm` and `uv`, found on PATH; the installer's runner
    /// does what each would.
    private func managers() throws -> [String: String] {
        let bin = try folder()
        for name in ["npm", "uv"] {
            let url = bin.appendingPathComponent(name)
            try Data("#!/bin/sh\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        return ["PATH": bin.path]
    }

    private static func executable(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    func testAnNpxPackageInstallsAtItsPinnedVersionIntoItsOwnPrefix() async throws {
        let root = try folder()
        final class Calls: @unchecked Sendable { var arguments: [[String]] = [] }
        let calls = Calls()
        let installer = AcpRegistryInstaller(root: root, environment: try managers(), run: { executable, arguments, directory, _ in
            calls.arguments.append(arguments)
            let prefix = URL(fileURLWithPath: directory)
            let package = prefix.appendingPathComponent("node_modules/@acme/demo-acp")
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["name": "@acme/demo-acp", "version": "1.2.3", "bin": ["demo-acp": "cli.js"]])
                .write(to: package.appendingPathComponent("package.json"))
            try Self.executable(prefix.appendingPathComponent("node_modules/.bin/demo-acp"))
            return ProcessOutput(stdout: Data(), stderr: Data(), status: 0, truncated: false)
        })
        let package = AcpRegistryAgent.Package(spec: "@acme/demo-acp@1.2.3", name: "@acme/demo-acp", version: "1.2.3", args: ["--acp"], env: [:])
        let receipt = try await installer.install(agent(npx: package))
        XCTAssertEqual(receipt.distribution, .npx)
        XCTAssertEqual(receipt.packageVersion, "1.2.3")
        XCTAssertEqual(receipt.packageSpec, "@acme/demo-acp@1.2.3")
        XCTAssertTrue(receipt.executablePath.hasSuffix("/1.0.0-npx/node_modules/.bin/demo-acp"))
        XCTAssertEqual(receipt.arguments, ["--acp"])
        let install = try XCTUnwrap(calls.arguments.first)
        XCTAssertEqual(install.first, "install")
        XCTAssertTrue(install.contains("--prefix"))
        XCTAssertEqual(install.last, "@acme/demo-acp@1.2.3")
        XCTAssertEqual(installer.inspect("demo")?.executablePath, receipt.executablePath)
    }

    func testAnNpxPackageAtAnotherVersionIsRemovedAndRefused() async throws {
        let root = try folder()
        let installer = AcpRegistryInstaller(root: root, environment: try managers(), run: { _, _, directory, _ in
            let package = URL(fileURLWithPath: directory).appendingPathComponent("node_modules/demo")
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["name": "demo", "version": "9.9.9", "bin": "cli.js"])
                .write(to: package.appendingPathComponent("package.json"))
            return ProcessOutput(stdout: Data(), stderr: Data(), status: 0, truncated: false)
        })
        let package = AcpRegistryAgent.Package(spec: "demo@1.0.0", name: "demo", version: "1.0.0", args: [], env: [:])
        do {
            try await installer.install(agent(npx: package))
            XCTFail("kept a package at the wrong version")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("9.9.9"), error.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("demo/1.0.0-npx").path))
        XCTAssertNil(installer.inspect("demo"))
    }

    func testAUvxPackageInstallsWithUvIntoItsOwnToolFolders() async throws {
        let root = try folder()
        final class Seen: @unchecked Sendable { var environment: [String: String] = [:]; var arguments: [String] = [] }
        let seen = Seen()
        let installer = AcpRegistryInstaller(root: root, environment: try managers(), run: { _, arguments, _, environment in
            seen.environment = environment
            seen.arguments = arguments
            try Self.executable(URL(fileURLWithPath: environment["UV_TOOL_BIN_DIR"]!).appendingPathComponent("fast-agent-acp"))
            return ProcessOutput(stdout: Data(), stderr: Data(), status: 0, truncated: false)
        })
        let package = AcpRegistryAgent.Package(spec: "fast-agent-acp==0.3.1", name: "fast-agent-acp", version: "0.3.1", args: [], env: [:])
        let receipt = try await installer.install(agent("fast-agent", uvx: package))
        XCTAssertEqual(seen.arguments, ["tool", "install", "--force", "fast-agent-acp==0.3.1"])
        XCTAssertTrue(seen.environment["UV_TOOL_DIR"]?.hasPrefix(root.path) == true)
        XCTAssertEqual(receipt.distribution, .uvx)
        XCTAssertTrue(receipt.executablePath.hasSuffix("/fast-agent/0.3.1-uvx/bin/fast-agent-acp") == false)
        XCTAssertTrue(receipt.executablePath.hasSuffix("/fast-agent/1.0.0-uvx/bin/fast-agent-acp"))
        XCTAssertNotNil(installer.inspect("fast-agent"))
    }

    func testInstallsOfOneAgentWaitOnEachOtherAndLeftoversGoOnStart() async throws {
        let root = try folder()
        final class Overlap: @unchecked Sendable {
            let lock = NSLock(); var running = 0; var most = 0
        }
        let overlap = Overlap()
        let payload = Data("#!/bin/sh\n".utf8)
        let installer = AcpRegistryInstaller(root: root, download: { _, destination, _ in
            overlap.lock.withLock { overlap.running += 1; overlap.most = max(overlap.most, overlap.running) }
            try await Task.sleep(for: .milliseconds(150))
            overlap.lock.withLock { overlap.running -= 1 }
            try payload.write(to: destination)
        })
        let target = AcpRegistryAgent.BinaryTarget(archive: URL(string: "https://example.com/demo")!, cmd: "demo", sha256: Self.sha(payload),
                                                   args: [], env: [:])
        async let first = installer.install(agent(binary: target))
        async let second = installer.install(agent(binary: target))
        _ = try await (first, second)
        XCTAssertEqual(overlap.most, 1)
        XCTAssertNotNil(installer.inspect("demo"))

        let leftover = root.appendingPathComponent(".unpack-left")
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        installer.cleanupLeftovers()
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
        XCTAssertNotNil(installer.inspect("demo"))
    }

    func testABinaryWithoutASHA256IsNeverDownloaded() async throws {
        final class Downloads: @unchecked Sendable {
            let lock = NSLock(); var count = 0
        }
        let downloads = Downloads()
        let installer = AcpRegistryInstaller(root: try folder(), download: { _, destination, _ in
            downloads.lock.withLock { downloads.count += 1 }
            try Data("#!/bin/sh\n".utf8).write(to: destination)
        })
        let target = AcpRegistryAgent.BinaryTarget(archive: URL(string: "https://example.com/demo")!, cmd: "demo",
                                                   sha256: nil, args: [], env: [:])
        let unchecked = agent(binary: target)
        XCTAssertEqual(AcpRegistry.distributions(unchecked), [])
        XCTAssertEqual(AcpRegistry.search(AcpRegistry.Index(version: "1.0.0", agents: [unchecked]), query: "demo").map(\.id),
                       ["demo"], "it still shows, so installing it can say why it won't")
        for kind: AcpRegistryDistributionKind? in [nil, .binary] {
            do {
                try await installer.install(unchecked, kind: kind)
                XCTFail("installed a binary it couldn't check")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("SHA-256"), error.localizedDescription)
            }
        }
        XCTAssertEqual(downloads.lock.withLock { downloads.count }, 0)
        XCTAssertNil(installer.inspect("demo"))
    }

    func testAnAgentWithoutABuildForThisMacSaysSo() async throws {
        let installer = AcpRegistryInstaller(root: try folder())
        do {
            try await installer.install(agent())
            XCTFail("installed nothing")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Apple silicon"), error.localizedDescription)
        }
    }

    // MARK: - Learned per-model options

    private func sessionOptions(model: String, levels: [String], current: String?) -> AcpSessionOptions {
        AcpSessionOptions(["configOptions": [
            ["id": "model", "category": "model", "type": "select", "currentValue": model,
             "options": ["a", "b", "c", "d", "e", "f"].map { ["value": $0, "name": $0.uppercased()] }],
            ["id": "effort", "category": "thought_level", "type": "select", "currentValue": current as Any,
             "options": levels.map { ["value": $0, "name": $0] }],
            ["id": "mode", "category": "mode", "type": "select", "currentValue": "build", "options": [["value": "build"]]],
        ]])
    }

    func testTheCurrentModelsOptionsAreItsReasoningAndModelConfigOnly() throws {
        let current = try XCTUnwrap(AcpLearnedModelOptions.current(sessionOptions(model: "b", levels: ["low", "high"], current: "high")))
        XCTAssertEqual(current.model, "b")
        XCTAssertEqual(current.options.map(\.id), ["effort"])
        XCTAssertEqual(current.options.first?.choices, ["low", "high"])
        XCTAssertNil(AcpLearnedModelOptions.current(AcpSessionOptions()))
    }

    func testModelsAreLearnedFavoritesFirstAFewAtATime() {
        let models = ["a", "b", "c", "d", "e", "f", "g"].map {
            AgentModelDescriptor(id: $0, title: $0, reasoningEfforts: $0 == "g" ? [.high] : [], isDefault: $0 == "a")
        }
        let order = AcpLearnedModelOptions.modelsToDiscover(models, favorites: ["f", "e"], hidden: ["c"],
                                                            learned: ["d": []], current: "b")
        XCTAssertEqual(order, ["f", "e", "g"], "levels a model shows are the session's, so it is learned too")
        let wide = AcpLearnedModelOptions.modelsToDiscover(models + ["h", "i", "j"].map { AgentModelDescriptor(id: $0, title: $0, reasoningEfforts: []) },
                                                           learned: [:], current: nil)
        XCTAssertEqual(AcpLearnedModelOptions.batch(wide), ["b", "c", "d", "e"])
    }

    func testLearnedLevelsReplaceTheSessionsLevelsPerModel() {
        let learned = ["b": [AcpLearnedModelOptions.Option(id: "effort", name: nil, category: "thought_level", current: "high",
                                                            choices: ["default", "low", "high"])],
                       "c": []]
        let models = [AgentModelDescriptor(id: "a", title: "A", reasoningEfforts: [.medium]),
                      AgentModelDescriptor(id: "b", title: "B", reasoningEfforts: [.medium]),
                      AgentModelDescriptor(id: "c", title: "C", reasoningEfforts: [.medium], defaultReasoningEffort: .medium)]
        let applied = AcpLearnedModelOptions.apply(learned, to: models)
        XCTAssertEqual(applied[0].reasoningEfforts, [.medium], "nothing learned leaves it as listed")
        XCTAssertEqual(applied[1].reasoningEfforts, [.low, .high])
        XCTAssertEqual(applied[1].defaultReasoningEffort, .high)
        XCTAssertEqual(applied[2].reasoningEfforts, [], "a model learned to have no levels offers none")
        XCTAssertNil(applied[2].defaultReasoningEffort)
    }

    func testLearnedOptionsAreKeptPerVersionAndSettingsAndLiveOnesWin() throws {
        let directory = try folder()
        let settings = ["my-agent", "/usr/local/bin/agent", "--acp"]
        let option = AcpLearnedModelOptions.Option(id: "effort", name: nil, category: "thought_level", current: "low", choices: ["low", "high"])
        let store = AcpLearnedModelOptionsStore(directory: directory, settings: settings)
        store.setVersion("1.0.0")
        XCTAssertTrue(store.learn(model: "b", options: [option], source: .discovered))
        var changed = option
        changed.current = "high"
        XCTAssertFalse(store.learn(model: "b", options: [changed], source: .discovered), "discovery doesn't replace")
        XCTAssertTrue(store.learn(model: "b", options: [changed], source: .live))

        let reopened = AcpLearnedModelOptionsStore(directory: directory, settings: settings)
        reopened.setVersion("1.0.0")
        XCTAssertEqual(reopened.learned["b"], [changed])

        let upgraded = AcpLearnedModelOptionsStore(directory: directory, settings: settings)
        upgraded.setVersion("2.0.0")
        XCTAssertTrue(upgraded.learned.isEmpty, "another version's options aren't trusted")

        let otherSettings = AcpLearnedModelOptionsStore(directory: directory, settings: settings + ["--other"])
        XCTAssertNotEqual(otherSettings.url, store.url)
    }

    // MARK: - Flavors

    func testAgentsAreKnownByRegistryIDNameOrExecutable() {
        XCTAssertEqual(AcpAgentFlavor.match(agentID: "github-copilot"), .copilot)
        XCTAssertEqual(AcpAgentFlavor.match(agentName: "Kimi Code"), .kimi)
        XCTAssertEqual(AcpAgentFlavor.match(executable: "/opt/homebrew/bin/droid"), .droid)
        XCTAssertEqual(AcpAgentFlavor.match(executable: "/usr/local/bin/hermes-agent"), .hermes)
        XCTAssertEqual(AcpAgentFlavor.match(agentID: "my-agent", agentName: "glm-acp-agent"), .glm)
        XCTAssertEqual(AcpAgentFlavor.match(executable: "/bin/sh"), .generic)
        let copilot = AcpQuirks.match(agentID: "copilot")
        XCTAssertTrue(copilot.alwaysSetModel && copilot.prefersHttpMcp && copilot.restartsOnLostSession && copilot.continuesAfterSettle)
        XCTAssertTrue(AcpQuirks.match(executable: "devin").shellCommands)
        XCTAssertEqual(AcpQuirks.match(agentID: "claude-acp").environment, ["CLAUDE_AGENT_ACP_EXPERIMENTAL_V2": "1"])
        XCTAssertTrue(AcpQuirks.match(agentID: "kimi").preservesProbedModelsOnLoad)
        XCTAssertTrue(AcpQuirks.match(agentID: "hermes-agent").continuesAfterSettle)
        XCTAssertTrue(AcpQuirks.match(agentID: "glm-acp-agent").reportsPerTurnPromptUsage)
        XCTAssertEqual(AcpQuirks.match(agentID: "opencode").elicitationFold, .openCode)
    }

    func testCopilotOptsInToItsEventsAndLosesSessionsOnlyToItsMarkers() throws {
        let params = AcpAgentRuntime.initializeParams(provider: .acp, meta: AcpQuirks.match(agentID: "copilot").clientCapabilitiesMeta)
        let meta = try XCTUnwrap((params["clientCapabilities"] as? [String: Any])?["_meta"] as? [String: Any])
        let events = try XCTUnwrap((meta["github.com/copilot"] as? [String: Any])?["events"] as? [String])
        XCTAssertTrue(events.contains("subagent.started"))
        XCTAssertTrue(AcpCopilot.isLostSession(AcpError(code: -32603, message: "Internal error: session event delivery failed: session not found: s1")))
        XCTAssertFalse(AcpCopilot.isLostSession(AcpError(code: -32603, message: "Internal error")))
        XCTAssertFalse(AcpCopilot.isLostSession(AcpError(code: -32000, message: "session event delivery failed: session not found: s1")))
        XCTAssertEqual(AcpCopilot.subagentID(["_meta": ["github.com/copilot": ["parentToolCallId": "task-1"]]]), "task-1")
        XCTAssertEqual(AcpCopilot.subagentID(["_meta": ["github.com/copilot": ["agentId": "explore-2"]]]), "explore-2")
        XCTAssertNil(AcpCopilot.subagentID(["_meta": ["github.com/copilot": ["agentId": "main"]]]))
        XCTAssertEqual(AcpSubagentTracker.copilotChange(["type": "subagent.started", "agentId": "a1",
                                                         "data": ["toolCallId": "task-1", "agentName": "explore", "agentDescription": "Look around"]]),
                       .started(id: "task-1", toolCallID: "task-1", description: "Look around", agentType: "explore"))
        XCTAssertEqual(AcpSubagentTracker.copilotChange(["type": "subagent.failed", "data": ["toolCallId": "task-1"]]),
                       .finished(id: "task-1", status: .failed))
    }

    func testDevinRoutesSubagentUpdatesAndNeverOffersPlanBypass() {
        let child: [String: Any] = ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "x"],
                                    "_meta": ["cognition.ai/subagent_context": ["parentAgentId": "agent-7"], "cognition.ai/streamingMessageId": "m9"]]
        let normalized = AcpDevin.normalize(child)
        XCTAssertEqual(normalized.subagent, "agent-7")
        XCTAssertEqual(normalized.update["messageId"] as? String, "m9")
        XCTAssertNil(AcpDevin.normalize(["sessionUpdate": "plan", "_meta": ["cognition.ai/subagent_context": ["parentAgentId": "root"]]]).subagent)
        let tool = AcpDevin.normalize(["sessionUpdate": "tool_call", "title": "Tool", "_meta": ["cognition.ai/inferenceToolName": "grep"]])
        XCTAssertEqual(tool.update["title"] as? String, "grep")
        XCTAssertEqual(AcpDevin.subagentChange(["toolCallId": "c1", "_meta": ["cognition.ai/subagent_started": ["agentId": "agent-7", "title": "Fix tests"]]]),
                       .started(id: "agent-7", toolCallID: "c1", description: "Fix tests", agentType: nil))
        XCTAssertEqual(AcpDevin.subagentChange(["_meta": ["cognition.ai/subagent_completed": ["agentId": "agent-7", "success": false]]]),
                       .finished(id: "agent-7", status: .failed))
        let options: [[String: Any]] = [["optionId": "allow_once"], ["optionId": "plan_bypass"], ["optionId": "reject_once"]]
        XCTAssertEqual(AcpQuirks.match(agentID: "devin").answerableOptions(options).compactMap { $0["optionId"] as? String },
                       ["allow_once", "reject_once"])
        XCTAssertEqual(AcpQuirks().answerableOptions(options).count, 3)
    }

    func testClaudeAcpSubagentsFollowTheirTaskCalls() {
        let tracker = AcpSubagentTracker()
        let start: [String: Any] = ["toolCallId": "t1", "status": "in_progress", "rawInput": ["description": "Search", "subagent_type": "Explore"],
                                    "_meta": ["claudeCode": ["toolName": "Task"]]]
        XCTAssertTrue(tracker.apply(AcpClaudeAcp.subagentChange(start)!, itemID: "item-1"))
        XCTAssertTrue(tracker.noteActivity("t1", update: ["sessionUpdate": "tool_call", "title": "grep"]))
        XCTAssertEqual(AcpClaudeAcp.parentToolUseID(["_meta": ["claudeCode": ["parentToolUseId": "t1"]]]), "t1")
        XCTAssertTrue(tracker.hasRunning)
        var done = start
        done["status"] = "completed"
        XCTAssertTrue(tracker.apply(AcpClaudeAcp.subagentChange(done)!))
        let listed = tracker.subagents()
        XCTAssertEqual(listed.first?.status, .completed)
        XCTAssertEqual(listed.first?.agentType, "Explore")
        XCTAssertEqual(listed.first?.toolUses, 1)
        XCTAssertEqual(listed.first?.toolUseID, "item-1")
        XCTAssertTrue(tracker.clearFinished())
        XCTAssertTrue(tracker.isEmpty)
        XCTAssertNil(AcpClaudeAcp.subagentChange(["toolCallId": "t2", "_meta": ["claudeCode": ["toolName": "Bash"]]]))
    }

    func testKimiReadsTheTurnsRealOutcomeFromItsLog() throws {
        let sessions = try folder()
        let file = sessions.appendingPathComponent("ws-1/ses-9/agents/main/wire.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"type":"turn.ended","agentId":"main","reason":"failed","error":{"code":"provider.rate_limit"}}"#.utf8 + [0x0A]).write(to: file)
        var watch = AcpKimi.Watch(sessions: sessions, session: "ses-9")
        XCTAssertEqual(watch.url?.path, file.path)
        XCTAssertFalse(watch.outcome().ended, "what was there before the prompt is not this turn's")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"type":"turn.ended","agentId":"sub","reason":"failed"}"#.utf8 + [0x0A]))
        try handle.write(contentsOf: Data(#"{"type":"turn.ended","agentId":"main","reason":"failed","error":{"code":"provider.connection_error","message":"Connection reset","retryable":true}}"#.utf8 + [0x0A]))
        try handle.write(contentsOf: Data(#"{"type":"turn.ended","agentId":"main""#.utf8))
        try handle.close()
        let outcome = watch.outcome()
        XCTAssertTrue(outcome.ended)
        XCTAssertEqual(outcome.failure?.kind, .network)
        XCTAssertEqual(outcome.failure?.message, "Connection reset")
        XCTAssertEqual(outcome.failure?.recovery, .retry)
        watch.url = nil
        XCTAssertEqual(watch.outcome().failure?.kind, .network, "a log the prompt started is read whole")
        XCTAssertNil(AcpKimi.failure(["reason": "completed"]))
        XCTAssertEqual(AcpKimi.failure(["reason": "failed", "error": ["code": "provider.rate_limit"]])?.kind, .usageLimit)
        XCTAssertNil(AcpKimi.wireFile(session: "../escape", in: sessions))
        XCTAssertEqual(AcpKimi.sessionsDirectory(environment: ["KIMI_CODE_HOME": "/k"]).path, "/k/sessions")
    }

    func testMistralVibeRetriesShowAndItsUsageLimitCodeReadsAsALimit() {
        let activity = AcpMistralVibe.retrying(["attempt": 2, "maxAttempts": 5, "delayMs": 1000, "reason": "Rate limited"])
        XCTAssertEqual(activity.kind, .retrying)
        XCTAssertEqual(activity.attempt, 2)
        XCTAssertEqual(activity.maxAttempts, 5)
        XCTAssertEqual(activity.message, "Rate limited")
        XCTAssertEqual(AcpMistralVibe.usageLimit(AcpError(code: -31001, message: "quota"))?.kind, .usageLimit)
        XCTAssertNil(AcpMistralVibe.usageLimit(AcpError(code: -32603, message: "quota")))
    }

    // MARK: - Question forms

    func testDroidFormsFoldTheirOtherChoiceAndAnswerIt() throws {
        let params: [String: Any] = ["mode": "form", "message": "Questions", "requestedSchema": [
            "type": "object", "required": ["question_1"],
            "properties": [
                "question_1": ["type": "string", "title": "Database", "description": "Which one?",
                               "oneOf": [["const": "option_1", "title": "Postgres"], ["const": "other", "title": "Other"]]],
                "question_1_other": ["type": "string"],
            ]]]
        let (folded, fold) = try XCTUnwrap(AcpElicitationFold.fold(params, style: .droid))
        let schema = try XCTUnwrap(folded["requestedSchema"] as? [String: Any])
        let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
        XCTAssertEqual(Set(properties.keys), ["question_1", "question_1__other"])
        XCTAssertEqual(((properties["question_1"] as? [String: Any])?["oneOf"] as? [[String: Any]])?.count, 1)
        // Tab's own form reads the folded schema, with the written answer asked beside the choice.
        let form = try AgentProviderRequests.elicitationForm(schema, message: "")
        XCTAssertEqual(form.0.questions.count, 1)
        XCTAssertEqual(form.0.questions[0].allowsCustomAnswer, true)
        XCTAssertEqual(fold.respond(["question_1": "option_1"]) as NSDictionary?, ["question_1": "option_1"])
        XCTAssertEqual(fold.respond(["question_1__other": "SQLite"]) as NSDictionary?, ["question_1": "other", "question_1_other": "SQLite"])
        XCTAssertNil(fold.respond([:]), "Droid needs every question answered")
        XCTAssertNil(AcpElicitationFold.fold(["requestedSchema": ["properties": ["question_1": ["type": "string"]]]], style: .droid))
    }

    func testOmpAndOpenCodeFormsMapWrittenAnswersBack() throws {
        let omp: [String: Any] = ["requestedSchema": ["type": "object", "properties": [
            "q1": ["type": "string", "title": "Which?", "oneOf": [["const": "a", "title": "A"]]],
            "q1__other": ["type": "string", "title": "Other (type your own)"],
        ]]]
        let (_, ompFold) = try XCTUnwrap(AcpElicitationFold.fold(omp, style: .omp))
        XCTAssertEqual(ompFold.respond(["q1__other": "mine"]) as NSDictionary?, ["q1__other": "mine"])
        XCTAssertEqual(ompFold.respond(["q1": "a"]) as NSDictionary?, ["q1": "a"])

        let openCode: [String: Any] = ["mode": "form", "requestedSchema": ["type": "object", "properties": [
            "q1": ["type": "string", "title": "Pick", "oneOf": [["const": "x", "title": "X"]]],
            "q1_custom": ["type": "string", "description": "Type your own answer"],
            "q2": ["type": "string", "title": "Name"],
        ]]]
        let (folded, openCodeFold) = try XCTUnwrap(AcpElicitationFold.fold(openCode, style: .openCode))
        let properties = try XCTUnwrap((folded["requestedSchema"] as? [String: Any])?["properties"] as? [String: Any])
        XCTAssertEqual(Set(properties.keys), ["q1", "q1__other", "q2"])
        XCTAssertEqual(openCodeFold.respond(["q1__other": "Y", "q2": "Ada"]) as NSDictionary?, ["q1_custom": "Y", "q2": "Ada"])
        XCTAssertNil(openCodeFold.respond(["q1__other": "  "]))
        XCTAssertNil(AcpElicitationFold.fold(["requestedSchema": ["properties": ["q1": ["type": "string"]]]], style: .openCode),
                     "a form without choices isn't OpenCode's question form")
    }

    // MARK: - Session pages and sign-in

    func testSessionListsPageAt256AndKeepTheRestBehindACursor() throws {
        var now = Date(timeIntervalSince1970: 0)
        let pages = AcpSessionPages(now: { now })
        let sessions = (0..<600).map { ["sessionId": "s\($0)"] as [String: Any] }
        var fetches = 0
        let first = try pages.list(cwd: "/p", cursor: nil) { cursor in
            fetches += 1
            XCTAssertNil(cursor)
            return .init(sessions: sessions, nextCursor: "agent-cursor")
        }
        XCTAssertEqual(first.sessions.count, 256)
        let token = try XCTUnwrap(first.nextCursor)
        XCTAssertTrue(token.hasPrefix(AcpSessionPages.prefix))
        pages.forget(session: "s300")
        let second = try pages.list(cwd: "/p", cursor: token) { _ in XCTFail("asked the agent again"); return .init(sessions: []) }
        XCTAssertEqual(second.sessions.count, 256)
        XCTAssertFalse(second.sessions.contains { $0["sessionId"] as? String == "s300" })
        let third = try pages.list(cwd: "/p", cursor: second.nextCursor) { _ in .init(sessions: []) }
        XCTAssertEqual(third.sessions.count, 87)
        XCTAssertEqual(third.nextCursor, "agent-cursor", "the agent's own cursor comes back at the end")
        XCTAssertEqual(fetches, 1)
        XCTAssertThrowsError(try pages.list(cwd: "/other", cursor: token) { _ in .init(sessions: []) })
        now = now.addingTimeInterval(AcpSessionPages.lifetime + 1)
        XCTAssertThrowsError(try pages.list(cwd: "/p", cursor: token) { _ in .init(sessions: []) })
        let passed = try pages.list(cwd: "/p", cursor: "agent-cursor") { cursor in .init(sessions: [["sessionId": cursor ?? ""]]) }
        XCTAssertEqual(passed.sessions.first?["sessionId"] as? String, "agent-cursor")
    }

    func testSignInMethodsSayWhatToDoAndTheConfirmedOneIsKeptPerSettings() throws {
        let methods = AcpAuthMethod.parse([
            ["id": "oauth", "name": "Browser", "type": "agent"],
            ["id": "tty", "name": "Terminal login", "type": "terminal", "args": ["--login"], "env": ["A": "1"]],
            ["id": "key", "name": "API key", "type": "env_var", "vars": [["name": "DEMO_API_KEY"]], "link": "https://example.com/keys"],
            ["name": "no id"],
        ])
        XCTAssertEqual(methods.map(\.id), ["oauth", "tty", "key"])
        XCTAssertEqual(methods[1], .terminal(id: "tty", name: "Terminal login", args: ["--login"], env: ["A": "1"]))
        XCTAssertEqual(AcpAuthMethod.hint(methods, agent: "Demo"), "Set DEMO_API_KEY in Settings › Agents for Demo (https://example.com/keys).")
        XCTAssertEqual(AcpAuthMethod.hint([methods[1]], agent: "Demo"), "Sign Demo in from a terminal with --login (Terminal login).")
        XCTAssertNil(AcpAuthMethod.hint([methods[0]], agent: "Demo"))
        XCTAssertEqual(AcpAuthMethod.loginURL(["_meta": ["verificationUri": "https://example.com/device"]])?.host, "example.com")
        XCTAssertNil(AcpAuthMethod.loginURL(["url": "http://example.com"]))

        let cache = AcpConfirmedAuthCache(url: try folder().appendingPathComponent("auth.json"))
        let binding = AcpConfirmedAuthCache.binding(executable: "demo", arguments: ["--acp"], environment: ["B": "2", "A": "1"])
        XCTAssertEqual(binding, AcpConfirmedAuthCache.binding(executable: "demo", arguments: ["--acp"], environment: ["A": "1", "B": "2"]))
        XCTAssertNotEqual(binding, AcpConfirmedAuthCache.binding(executable: "demo", arguments: [], environment: ["A": "1", "B": "2"]))
        XCTAssertEqual(binding.count, 64)
        cache.confirm("oauth", binding: binding)
        XCTAssertEqual(cache.method(binding: binding), "oauth")
        cache.forget(binding: binding)
        XCTAssertNil(cache.method(binding: binding))
    }

    // MARK: - fx

    private func fxOptions(backend: String = "gateway", model: String = "gpt-5", mode: String = "ask") -> AcpSessionOptions {
        AcpSessionOptions(["configOptions": [
            ["id": "provider", "type": "select", "currentValue": backend,
             "options": [["value": "gateway"], ["value": "codex"], ["value": "grok"]]],
            ["id": "model", "category": "model", "type": "select", "currentValue": model, "options": [["value": "gpt-5"], ["value": "o4"]]],
            ["id": "effort", "category": "thought_level", "type": "select", "currentValue": "auto",
             "options": ["auto", "low", "medium", "high"].map { ["value": $0] }],
            ["id": "mode", "category": "mode", "type": "select", "currentValue": mode,
             "options": [["value": "ask"], ["value": "code"], ["value": "full-access"]]],
        ]])
    }

    func testFxIsRecognizedByItsCommandAndName() {
        XCTAssertTrue(FxAcp.isFx(AgentProviderConfig(id: "fx", kind: .acp, executable: "/opt/homebrew/bin/fx", arguments: ["acp"])))
        XCTAssertFalse(FxAcp.isFx(AgentProviderConfig(id: "fx", kind: .acp, executable: "fx", arguments: ["json"])))
        XCTAssertFalse(FxAcp.isFx(AgentProviderConfig(id: "gem", kind: .gemini, executable: "fx")))
        XCTAssertTrue(FxAcp.isFx(executable: nil, agentName: "fx"))
        XCTAssertEqual(AcpAgentFlavor.match(executable: "/usr/local/bin/fx"), .fx)
    }

    func testFxSwitchesBackendBeforeModelAndRollsBackBoth() {
        let plan = FxAcp.selectionPlan("codex:o4", options: fxOptions(), defaultChoice: nil)
        XCTAssertEqual(plan.writes, [.init(id: "provider", value: "codex"), .init(id: "model", value: "o4")])
        XCTAssertEqual(plan.rollback, [.init(id: "provider", value: "gateway"), .init(id: "model", value: "gpt-5")])
        let same = FxAcp.selectionPlan("gateway:o4", options: fxOptions(), defaultChoice: nil)
        XCTAssertEqual(same.writes, [.init(id: "model", value: "o4")])
        XCTAssertEqual(same.rollback, [])
        XCTAssertEqual(FxAcp.selectionPlan("gateway:gpt-5", options: fxOptions(), defaultChoice: nil).writes, [])
        XCTAssertEqual(FxAcp.selectionPlan("o4", options: fxOptions(), defaultChoice: nil).writes, [.init(id: "model", value: "o4")],
                       "a model without a known backend runs on the current one")
        XCTAssertEqual(FxAcp.selectionPlan("default", options: fxOptions(), defaultChoice: nil).writes, [])
        XCTAssertEqual(FxAcp.selectionPlan(nil, options: fxOptions(), defaultChoice: ("grok", "grok-5")).writes,
                       [.init(id: "provider", value: "grok"), .init(id: "model", value: "grok-5")])
        XCTAssertEqual(FxAcp.parse("my-endpoint:model:v2", backends: ["my-endpoint"]).model, "model:v2")
    }

    func testFxModesEffortAndSteering() {
        XCTAssertEqual(FxAcp.mode(for: .ask), "ask")
        XCTAssertEqual(FxAcp.mode(for: .standard), "auto")
        XCTAssertEqual(FxAcp.mode(for: .fullAccess), "full-access")
        XCTAssertEqual(FxAcp.modeID("auto", advertised: ["ask", "code"]), "code", "fx 0.0.13 calls automatic review code")
        XCTAssertEqual(FxAcp.modeID("auto", advertised: ["ask", "auto"]), "auto")
        XCTAssertNil(FxAcp.modeID("full-access", advertised: ["ask", "code"]))
        XCTAssertTrue(FxAcp.needsModeWrite(target: "ask", current: "ask", firstWrite: true), "fx 0.0.13 enforces its saved mode until written")
        XCTAssertFalse(FxAcp.needsModeWrite(target: "ask", current: "ask", firstWrite: false))
        XCTAssertEqual(FxAcp.effortDefault(requested: nil, options: fxOptions()), "medium")
        XCTAssertNil(FxAcp.effortDefault(requested: "high", options: fxOptions()))
        XCTAssertTrue(FxAcp.steers(["agentCapabilities": ["_meta": ["fx": ["steering": true]]]]))
        XCTAssertFalse(FxAcp.steers(["agentCapabilities": [:]]))
        XCTAssertEqual((FxAcp.steerMeta["fx"] as? [String: Bool])?["steer"], true)
        XCTAssertEqual((FxAcp.sessionMeta["fx"] as? [String: Bool])?["profileMcpServers"], true)
    }

    func testFxSubagentRepliesClippedAt199BytesKeepWhatIsReadable() throws {
        let whole = try XCTUnwrap(FxAcp.subagentOutcome(#"{"ok":true,"result":"Done."}"#))
        XCTAssertTrue(whole.ok)
        XCTAssertEqual(whole.result, "Done.")
        let long = #"{"ok":true,"result":""# + String(repeating: "word ", count: 60)
        let clipped = String(long.utf8.prefix(199))!
        let outcome = try XCTUnwrap(FxAcp.subagentOutcome(clipped))
        XCTAssertTrue(outcome.ok)
        XCTAssertTrue(outcome.result?.hasSuffix("…") == true)
        XCTAssertTrue(outcome.result?.hasPrefix("word word") == true)
        let escaped = try XCTUnwrap(FxAcp.subagentOutcome(#"{"ok":false,"result":"line\nnext \u00"#))
        XCTAssertFalse(escaped.ok)
        XCTAssertEqual(escaped.result, "line\nnext …")
        XCTAssertNil(FxAcp.subagentOutcome("plain text"))
        XCTAssertEqual(FxAcp.subagentTask(["request": ["action": "run", "task": "Find it"]]), "Find it")
        XCTAssertEqual(FxAcp.subagentTask(["action": "message", "agent": "a", "message": "More"]), "More")
    }

    func testFxCancelledToolsAreToldApartFromFailures() {
        func update(_ text: String?, result: [String: Any]? = nil) -> [String: Any] {
            var update: [String: Any] = [:]
            if let text { update["content"] = [["type": "content", "content": ["type": "text", "text": text]]] }
            if let result { update["command_result"] = result }
            return update
        }
        XCTAssertTrue(FxAcp.toolCallWasCancelled(update("Cancelled.")))
        XCTAssertTrue(FxAcp.toolCallWasCancelled(update(#"{"error":{"code":"Cancelled"}}"#)))
        XCTAssertTrue(FxAcp.toolCallWasCancelled(update(#"{"error":{"details":{"error":"Cancelled"}}}"#)))
        let indeterminate: [String: Any] = ["exit_code": NSNull(), "signal": NSNull(), "timed_out": false, "termination_indeterminate": true]
        XCTAssertTrue(FxAcp.toolCallWasCancelled(update("partial output", result: indeterminate)))
        XCTAssertFalse(FxAcp.toolCallWasCancelled(update(#"{"error":{"message":"disk full"#, result: indeterminate)))
        XCTAssertFalse(FxAcp.toolCallWasCancelled(update("exit 1")))
    }

    func testFxProbesEveryBackendWithoutAnAcpSession() throws {
        let home = try folder()
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".fx"), withIntermediateDirectories: true)
        try json(["providers": ["local-llm": [:], "Codex": [:], "9bad": [:]]]).write(to: home.appendingPathComponent(".fx/settings.json"))
        var calls: [String] = []
        let probe = try XCTUnwrap(FxAcp.probe(environment: ["HOME": home.path]) { arguments, environment in
            let backend = environment["FX_PROVIDER"] ?? "-"
            calls.append("\(backend) \(arguments.joined(separator: " "))")
            XCTAssertFalse(arguments.contains("acp"))
            if backend != "-" { XCTAssertEqual(environment["FX_MODEL"], "default") }
            switch (backend, arguments.first) {
            case ("-", "status"): return Data(#"{"auth":"oidc","model":"gpt-5","model_source":"Codex subscription","modes":[{"id":"ask"},{"id":"full-access"}]}"#.utf8)
            case ("grok", "status"): return Data(#"{"auth":"missing"}"#.utf8)
            case (_, "status"): return Data(#"{"auth":"oidc"}"#.utf8)
            case ("gateway", "models"): return Data(#"{"ids":["gpt-5","o4"]}"#.utf8)
            case ("local-llm", "models"): return Data(#"{"ids":["qwen"]}"#.utf8)
            default: return nil
            }
        })
        XCTAssertEqual(probe.defaultBackend, "codex")
        XCTAssertEqual(probe.defaultModel, "gpt-5")
        XCTAssertTrue(probe.fullAccess)
        XCTAssertEqual(probe.backends.map(\.backend.id), ["gateway", "codex", "grok", "local-llm"])
        XCTAssertFalse(calls.contains("grok models --json"), "a signed-out backend isn't listed")
        XCTAssertEqual(probe.backends[2].signInHint, "Signed out. Run fx login grok on this Mac.")
        let models = FxAcp.descriptors(probe)
        XCTAssertEqual(models.map(\.id), ["default", "gateway:gpt-5", "gateway:o4", "local-llm:qwen"])
        XCTAssertEqual(models[0].title, "Default (gpt-5)")
        XCTAssertEqual(models[1].defaultReasoningEffort?.rawValue, "medium")
        XCTAssertNil(FxAcp.probe(environment: [:]) { _, _ in nil })
    }

    func testFxUpdatesThroughItsReleaseOrHomebrewsFxAgent() {
        XCTAssertEqual(FxAcp.latestVersion("v0.0.18\n"), "0.0.18")
        XCTAssertEqual(FxAcp.latestVersion("0.1.0"), "0.1.0")
        XCTAssertNil(FxAcp.latestVersion("<html>"))
        XCTAssertNil(FxAcp.installation(path: "/opt/homebrew/bin/fx", resolved: "/opt/homebrew/Cellar/fx-agent/0.0.18/bin/fx"))
        XCTAssertEqual(FxAcp.installation(path: "/opt/homebrew/bin/fx", resolved: "/opt/homebrew/Cellar/fx/35/bin/fx"), .manual)
        XCTAssertEqual(FxAcp.installation(path: "/Users/me/.fx/bin/fx", resolved: "/Users/me/.fx/bin/fx"),
                       .native(executable: "/Users/me/.fx/bin/fx", arguments: ["upgrade"], environment: [:], latest: .fxRelease))
        XCTAssertEqual(AgentProviderLatestSource.fxRelease.cacheKey, "fx-release")
    }

    func testFxSkillsAreReadAsFxReadsThem() throws {
        XCTAssertEqual(FxSkills.parse("---\nname: deploy\ndescription: \"Ship it\"\n---\nbody", folder: "x")?.name, "deploy")
        XCTAssertEqual(FxSkills.parse("---\nname: deploy\ndescription: \"Ship it\"\n---\nbody", folder: "x")?.description, "Ship it")
        XCTAssertEqual(FxSkills.parse("No frontmatter", folder: "folder-name")?.name, "folder-name")
        XCTAssertNil(FxSkills.parse("---\nname: a\nname: b\n---\n", folder: "x"), "a repeated name")
        XCTAssertNil(FxSkills.parse("---\nname: a\n", folder: "x"), "no closing line")
        XCTAssertNil(FxSkills.parse("---\nname: a\n  continued\n---\n", folder: "x"), "a continued value")
        XCTAssertNil(FxSkills.parse("---\nname: a/b\n---\n", folder: "x"))
        let folded = FxSkills.parse("---\nname: a\ndescription: >\n  first\n  second\n\n  third\n---\n", folder: "x")
        XCTAssertEqual(folded?.description, "first second\n\nthird", "a blank line in a folded block is a paragraph break, as fx reads it")
        let literal = FxSkills.parse("---\nname: a\ndescription: |\n  first\n  second\n---\n", folder: "x")
        XCTAssertEqual(literal?.description, "first\nsecond")

        let home = try folder()
        let project = home.appendingPathComponent("work/app", isDirectory: true)
        func skill(_ path: String, _ name: String) throws {
            let url = path.hasPrefix("~") ? home.appendingPathComponent(String(path.dropFirst(2))) : project.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("---\nname: \(name)\n---\n".utf8).write(to: url.appendingPathComponent("SKILL.md"))
        }
        try skill(".claude/skills/review", "review")
        try skill(".fx/skills/deploy", "deploy")
        try skill("~/.fx/skills/managed", "managed")
        try skill("~/.claude/skills/review-again", "review")
        let found = FxSkills.discover(cwd: project, home: home)
        XCTAssertEqual(found.map(\.name), ["managed", "deploy", "review"])
        XCTAssertEqual(found.map(\.scope), ["user", "project", "project"])
    }

    // MARK: - MCP

    func testMcpServersGoByTheTransportEachAgentTakes() throws {
        let both = AcpMcpServer(name: "tab", stdio: .init(command: "/usr/local/bin/tab", args: ["mcp"]),
                                http: .init(url: URL(string: "https://localhost:9/mcp")!, headers: ["Authorization": "Bearer x"]))
        let httpOnly = AcpMcpServer(name: "remote", http: .init(url: URL(string: "https://example.com/mcp")!))
        let none = AcpMcpNegotiation.Capabilities()
        let http = AcpMcpNegotiation.Capabilities(http: true)
        let acp = AcpMcpNegotiation.Capabilities(acp: true)
        XCTAssertEqual(AcpMcpNegotiation.transport(both, capabilities: http, prefersHttp: false), .stdio)
        XCTAssertEqual(AcpMcpNegotiation.transport(both, capabilities: http, prefersHttp: true), .http)
        XCTAssertEqual(AcpMcpNegotiation.transport(httpOnly, capabilities: http, prefersHttp: false), .http)
        XCTAssertEqual(AcpMcpNegotiation.transport(httpOnly, capabilities: acp, prefersHttp: false), .acp)
        XCTAssertNil(AcpMcpNegotiation.transport(httpOnly, capabilities: none, prefersHttp: true))
        XCTAssertEqual(AcpMcpNegotiation.capabilities(["agentCapabilities": ["mcpCapabilities": ["http": true, "acp": [:]]]]),
                       .init(http: true, sse: false, acp: true))

        let negotiated = AcpMcpNegotiation.descriptors([both, httpOnly], capabilities: acp, prefersHttp: true)
        XCTAssertEqual(negotiated.descriptors.count, 2)
        XCTAssertEqual(negotiated.descriptors[0]["command"] as? String, "/usr/local/bin/tab")
        XCTAssertEqual(negotiated.descriptors[1]["type"] as? String, "acp")
        let id = try XCTUnwrap(negotiated.descriptors[1]["id"] as? String)
        XCTAssertEqual(negotiated.bridged[id], httpOnly)
        let httpDescriptor = AcpMcpNegotiation.descriptors([both], capabilities: http, prefersHttp: true).descriptors[0]
        XCTAssertEqual(httpDescriptor["type"] as? String, "http")
        XCTAssertEqual(httpDescriptor["headers"] as? [[String: String]], [["name": "Authorization", "value": "Bearer x"]])
    }

    private final class FakeEndpoint: AcpMcpEndpoint, @unchecked Sendable {
        var sent: [[String: Any]] = []
        var closed = false
        func send(_ message: [String: Any], completion: @escaping @Sendable (Result<[String: Any]?, Error>) -> Void) {
            sent.append(message)
            if message["id"] == nil { return completion(.success(nil)) }
            if message["method"] as? String == "tools/call" {
                return completion(.success(["jsonrpc": "2.0", "id": message["id"]!, "error": ["code": -1, "message": "No such tool"]]))
            }
            completion(.success(["jsonrpc": "2.0", "id": message["id"]!, "result": ["tools": [["name": "list_agents"]]]]))
        }
        func close() { closed = true }
    }

    func testMcpOverAcpCarriesMessagesForTheConnectionsTabOpened() throws {
        let endpoint = FakeEndpoint()
        let bridge = AcpMcpBridge(servers: ["tab-mcp-1": AcpMcpServer(name: "remote", http: .init(url: URL(string: "https://e.com")!))],
                                  makeEndpoint: { _ in endpoint })
        XCTAssertThrowsError(try bridge.connect(["acpId": "unknown"]))
        let connection = try XCTUnwrap(try bridge.connect(["acpId": "tab-mcp-1"])["connectionId"] as? String)
        let replies = Replies()
        bridge.message(["connectionId": connection, "method": "tools/list", "params": [:]]) { replies.append($0) }
        bridge.message(["connectionId": connection, "method": "tools/call", "params": ["name": "x"]]) { replies.append($0) }
        bridge.message(["connectionId": connection, "method": "notifications/initialized"]) { replies.append($0) }
        bridge.message(["connectionId": "nope", "method": "tools/list"]) { replies.append($0) }
        XCTAssertEqual(replies.items.count, 4)
        XCTAssertNotNil((try? replies.items[0].get()) as? [String: Any])
        XCTAssertEqual((replies.items[1].failure as? AcpMcpBridge.Failure)?.message, "No such tool")
        XCTAssertNotNil(try? replies.items[2].get())
        XCTAssertNotNil(replies.items[3].failure)
        XCTAssertEqual(endpoint.sent.map { $0["id"] != nil }, [true, true, false])
        XCTAssertEqual(bridge.disconnect(["connectionId": connection]).count, 0)
        XCTAssertTrue(endpoint.closed)
        XCTAssertEqual(bridge.openConnections, 0)
        for _ in 0..<AcpMcpBridge.maxConnections { _ = try bridge.connect(["acpId": "tab-mcp-1"]) }
        XCTAssertThrowsError(try bridge.connect(["acpId": "tab-mcp-1"]), "connections are capped")
        bridge.disposeAll()
        XCTAssertEqual(bridge.openConnections, 0)
    }

    private final class Replies: @unchecked Sendable {
        var items: [Result<Any, Error>] = []
        func append(_ result: Result<Any, Error>) { items.append(result) }
    }

    func testAnHttpEndpointsEventStreamAnswerIsRead() {
        let stream = "event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\nevent: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n\n"
        let reply = AcpMcpHttpEndpoint.reply(Data(stream.utf8), contentType: "text/event-stream")
        XCTAssertEqual((reply?["result"] as? [String: Bool])?["ok"], true)
        XCTAssertEqual(AcpMcpHttpEndpoint.reply(Data(#"{"id":1,"result":{}}"#.utf8), contentType: "application/json")?["id"] as? Int, 1)
    }

    func testMcpToolCallsAreRecognizedAcrossAgents() {
        func identity(_ update: [String: Any], command: String? = nil) -> String? {
            AcpMcpToolIdentity.extract(update, command: command).map { "\($0.server)/\($0.tool)" }
        }
        // Antigravity's call_mcp_tool.
        XCTAssertEqual(identity(["title": "MCP Tool list_agents", "rawInput": ["ServerName": "tab", "ToolName": "list_agents", "Arguments": ["all": true]]]),
                       "tab/list_agents")
        XCTAssertEqual(identity(["title": "Running list_agents"]), "tab/list_agents")
        XCTAssertEqual(identity(["title": "Run mcp_tab_read_agent"]), "tab/read_agent")
        // Kiro.
        XCTAssertEqual(identity(["rawInput": ["tool_id": "github::search"], "_meta": ["kiro": ["serverName": "github"]]]), "github/search")
        XCTAssertEqual(identity(["title": "@tab/start_agent"]), "tab/start_agent")
        // Claude ACP and Copilot.
        XCTAssertEqual(identity(["title": "Tool", "_meta": ["claudeCode": ["toolName": "mcp__linear__create_issue"]]]), "linear/create_issue")
        XCTAssertEqual(identity(["title": "send_agent (tab MCP Server)"]), "tab/send_agent")
        // Goose and OMP.
        XCTAssertEqual(identity(["_meta": ["goose": ["toolCall": ["extensionName": "github", "toolName": "github__list_prs"]]]]), "github/list_prs")
        XCTAssertEqual(identity(["_meta": ["serverId": "fs", "toolName": "mcp__fs__read"]]), "fs/read")
        XCTAssertEqual(identity(["rawInput": ["path": "xd://mcp__tab_wait_agent", "content": #"{"id":"a1"}"#]]), "tab/wait_agent")
        // Hermes, Kimi and GLM.
        XCTAssertEqual(identity(["rawInput": ["server": "notion", "tool": "search"], "_meta": ["is_mcp_tool_call": true]]), "notion/search")
        XCTAssertEqual(identity(["title": "mcp__editor_tab_0a1b2c3d__stop_agent"]), "tab/stop_agent")
        XCTAssertEqual(identity(["title": #"list_repositories: {"all""#]), "tab/list_repositories")
        XCTAssertEqual(identity(["title": "list_agents"]), "tab/list_agents")
        // pi-acp's command line.
        let pi = AcpMcpToolIdentity.extract(["title": #"acp-mcp-call read_agent '{"id":"a2"}'"#])
        XCTAssertEqual(pi?.tool, "read_agent")
        XCTAssertEqual(pi?.input?["id"], "a2" as AnyHashable)
        // Built-ins are not MCP calls.
        XCTAssertNil(identity(["title": "read_file: src/main.swift", "kind": "read"]))
        XCTAssertNil(identity(["title": "Bash", "_meta": ["claudeCode": ["toolName": "Bash"]]]))
    }

    // MARK: - The runtime with each agent's habits

    private func runtime(_ body: String, config: AgentProviderConfig, recorder: AgentRuntimeRecorder,
                         state: URL? = nil, mcp: [AcpMcpServer] = []) throws -> (AcpAgentRuntime, AgentRuntimeFixture) {
        let fixture = try AgentRuntimeFixture(body)
        self.fixture = fixture
        let launch = AgentProcess.Launch(executable: URL(fileURLWithPath: "/bin/sh"),
                                         arguments: [fixture.script.path, fixture.log.path], environment: AgentProcess.environment())
        let runtime = AcpAgentRuntime(provider: .acp, directory: fixture.directory.path, resumeSession: nil,
                                      launch: launch, requestTimeout: 5, onEvent: { recorder.receive($0) })
        runtime.prepare(AgentLaunch(provider: config, mcpServers: mcp, stateDirectory: state))
        return (runtime, fixture)
    }

    private func wait(for recorder: AgentRuntimeRecorder, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out; statuses \(recorder.statuses), failures \(recorder.failures)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static let initialize = #"emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"mcpCapabilities":{"acp":{}}},"agentInfo":{"name":"demo","version":"1.0.0"}}}'"#
    private static let options = #"[{"id":"model","category":"model","type":"select","currentValue":"m1","options":[{"value":"m1"},{"value":"m2"}]},{"id":"effort","category":"thought_level","type":"select","currentValue":"low","options":[{"value":"low"},{"value":"high"}]}]"#

    func testCopilotHearsItsModelEveryTimeAndOptsInToItsEvents() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1","configOptions":\(Self.options)}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","method":"github.com/copilot/sessionEvent","params":{"sessionId":"s1","type":"subagent.started","data":{"toolCallId":"task-1","agentName":"explore"}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"child"},"_meta":{"github.com/copilot":{"parentToolCallId":"task-1"}}}}}'
        emit '{"jsonrpc":"2.0","method":"github.com/copilot/sessionEvent","params":{"sessionId":"s1","type":"subagent.completed","data":{"toolCallId":"task-1"}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"main"}}}}'
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, config: AgentProviderConfig(id: "copilot", kind: .acp, executable: "copilot", arguments: ["--acp"]), recorder: recorder)
        runtime.quietAfterSettle = 0.05
        try await runtime.send(text: "Hi", model: "m1", reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["initialize", "session/new", "session/set_config_option", "session/prompt"],
                       "the model is written though the session reports it")
        let meta = ((sent[0]["params"] as? [String: Any])?["clientCapabilities"] as? [String: Any])?["_meta"] as? [String: Any]
        XCTAssertNotNil(meta?["github.com/copilot"])
        XCTAssertEqual(recorder.subagentLists.last?.first?.status, .completed)
        let texts = recorder.transcript.values.filter { $0.kind == .assistant }.map(\.text)
        XCTAssertEqual(texts, ["main"], "a subagent's words stay out of the main reply")
        XCTAssertEqual(runtime.quirks.flavor, .copilot)
    }

    func testCopilotLosingItsSessionRestartsTheRuntime() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, _) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"error":{"code":-32603,"message":"Internal error","data":{"details":"session event delivery failed: session not found: s1"}}}'
        hold
        """, config: AgentProviderConfig(id: "copilot", kind: .acp, executable: "copilot"), recorder: recorder)
        try await runtime.send(text: "Hi", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .failed }
        XCTAssertEqual(recorder.runtimeFailures.first?.kind, .processCrashed)
        XCTAssertEqual(recorder.runtimeFailures.first?.recovery, .retry)
    }

    func testDevinsPlanBypassIsNeverOffered() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}'
        take
        emit '{"jsonrpc":"2.0","id":"perm-1","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"c1","title":"Edit","kind":"edit"},"options":[{"optionId":"allow_once","name":"Allow","kind":"allow_once"},{"optionId":"plan_bypass","name":"Skip plan","kind":"allow_always"},{"optionId":"reject_once","name":"Reject","kind":"reject_once"}]}}'
        hold
        """, config: AgentProviderConfig(id: "devin", kind: .acp, executable: "devin"), recorder: recorder)
        runtime.prepare(AgentLaunch(provider: AgentProviderConfig(id: "devin", kind: .acp, executable: "devin")))
        try await runtime.send(text: "Hi", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.transcript.values.contains { $0.approval != nil } }
        let approval = try XCTUnwrap(recorder.transcript.values.first { $0.approval != nil }?.approval)
        XCTAssertFalse(approval.decisions.contains { $0.id == "plan_bypass" })
        XCTAssertTrue(approval.decisions.contains { $0.id == "allow_once" })
        let meta = (((try fixture.messages()).first?["params"] as? [String: Any])?["clientCapabilities"] as? [String: Any])?["_meta"] as? [String: Any]
        XCTAssertEqual(meta?["cognition.ai/subagentSupport"] as? Bool, true)
    }

    func testFxOpensWithItsProfileServersWritesItsModeOnceAndDefaultsToMediumEffort() async throws {
        let recorder = AgentRuntimeRecorder()
        let fxOptions = #"[{"id":"provider","type":"select","currentValue":"gateway","options":[{"value":"gateway"},{"value":"codex"}]},{"id":"model","category":"model","type":"select","currentValue":"gpt-5","options":[{"value":"gpt-5"}]},{"id":"effort","category":"thought_level","type":"select","currentValue":"auto","options":[{"value":"auto"},{"value":"medium"},{"value":"high"}]},{"id":"mode","category":"mode","type":"select","currentValue":"ask","options":[{"value":"ask"},{"value":"code"}]}]"#
        let (runtime, fixture) = try runtime("""
        take
        emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"_meta":{"fx":{"steering":true}}},"agentInfo":{"name":"fx","version":"0.0.18"}}}'
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1","configOptions":\(fxOptions)}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":5,"result":{"stopReason":"end_turn"}}'
        take
        emit '{"jsonrpc":"2.0","id":6,"result":{"stopReason":"end_turn"}}'
        hold
        """, config: AgentProviderConfig(id: "fx", kind: .acp, executable: "fx", arguments: ["acp"]), recorder: recorder)
        try await runtime.setAccess(.ask)
        try await runtime.send(text: "Hi", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        try await runtime.send(text: "Again", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.filter { $0 == .idle }.count >= 2 }
        let sent = try fixture.messages()
        XCTAssertEqual(sent.map { $0["method"] as? String },
                       ["initialize", "session/new", "session/set_config_option", "session/set_config_option", "session/prompt", "session/prompt"])
        let new = try XCTUnwrap(sent[1]["params"] as? [String: Any])
        XCTAssertEqual(((new["_meta"] as? [String: Any])?["fx"] as? [String: Any])?["profileMcpServers"] as? Bool, true)
        XCTAssertEqual((sent[2]["params"] as? [String: Any])?["configId"] as? String, "effort")
        XCTAssertEqual((sent[2]["params"] as? [String: Any])?["value"] as? String, "medium")
        XCTAssertEqual((sent[3]["params"] as? [String: Any])?["configId"] as? String, "mode")
        XCTAssertEqual((sent[3]["params"] as? [String: Any])?["value"] as? String, "ask", "written though fx reports it")
        XCTAssertTrue(runtime.runsFx)
    }

    func testGlmReportsContextFromItsPromptAndVibesLimitEndsTheTurn() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, _) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn","usage":{"inputTokens":4200,"outputTokens":10}}}'
        hold
        """, config: AgentProviderConfig(id: "glm", kind: .acp, executable: "glm-acp-agent"), recorder: recorder)
        try await runtime.send(text: "Hi", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        XCTAssertEqual(recorder.contextUsage.last?.usedTokens, 4200)
        runtime.stop()

        let vibe = AgentRuntimeRecorder()
        let (vibeRuntime, _) = try self.runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}'
        take
        emit '{"jsonrpc":"2.0","method":"_session/retrying","params":{"sessionId":"s1","attempt":1,"maxAttempts":3,"reason":"Busy"}}'
        emit '{"jsonrpc":"2.0","id":3,"error":{"code":-31001,"message":"Usage limit"}}'
        hold
        """, config: AgentProviderConfig(id: "vibe", kind: .acp, executable: "vibe-acp"), recorder: vibe)
        try await vibeRuntime.send(text: "Hi", model: nil, reasoningEffort: nil)
        try await wait(for: vibe) { vibe.statuses.last == .idle }
        XCTAssertEqual(vibe.turnFailures.first?.kind, .usageLimit)
        XCTAssertTrue(vibe.activities.contains { $0?.kind == .retrying })
        XCTAssertTrue(vibe.runtimeFailures.isEmpty, "the agent keeps running for the next message")
    }

    func testKimiTurnsThatEndedInFailureAreReportedAsFailed() async throws {
        let recorder = AgentRuntimeRecorder()
        let home = try folder()
        let wire = home.appendingPathComponent("sessions/ws/s1/agents/main/wire.jsonl")
        try FileManager.default.createDirectory(at: wire.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: wire)
        let line = #"{"type":"turn.ended","agentId":"main","reason":"failed","error":{"code":"provider.rate_limit","message":"Kimi is rate limited."}}"#
        let (runtime, _) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}'
        take
        printf '%s\\n' '\(line)' >> '\(wire.path)'
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, config: AgentProviderConfig(id: "kimi", kind: .acp, executable: "kimi",
                                          environment: [AgentProviderVariable(name: "KIMI_CODE_HOME", value: home.path)]), recorder: recorder)
        try await runtime.send(text: "Hi", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        XCTAssertEqual(recorder.turnFailures.first?.kind, .usageLimit)
        XCTAssertEqual(recorder.turnFailures.first?.message, "Kimi is rate limited.")
    }

    func testMcpServersAreOfferedAndCarriedOverAcpAndLiveOptionsAreLearned() async throws {
        let recorder = AgentRuntimeRecorder()
        let state = try folder()
        let server = AcpMcpServer(name: "remote", http: .init(url: URL(string: "https://127.0.0.1:1/mcp")!))
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1","configOptions":\(Self.options)}}'
        emit '{"jsonrpc":"2.0","id":"c1","method":"mcp/connect","params":{"acpId":"missing"}}'
        take
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"config_option_update","configOptions":[{"id":"model","category":"model","type":"select","currentValue":"m2","options":[{"value":"m1"},{"value":"m2"}]},{"id":"effort","category":"thought_level","type":"select","currentValue":"max","options":[{"value":"max"}]}]}}}'
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, config: AgentProviderConfig(id: "demo", kind: .acp, executable: "demo-agent"), recorder: recorder, state: state, mcp: [server])
        try await runtime.send(text: "Hi", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        let new = try XCTUnwrap(sent[1]["params"] as? [String: Any])
        let servers = try XCTUnwrap(new["mcpServers"] as? [[String: Any]])
        XCTAssertEqual(servers.first?["type"] as? String, "acp")
        XCTAssertEqual(servers.first?["name"] as? String, "remote")
        let refusal = try XCTUnwrap(sent.first { $0["id"] as? String == "c1" })
        XCTAssertNotNil(refusal["error"], "an unknown server is refused, not left waiting")
        let store = AcpLearnedModelOptionsStore(directory: state, settings: ["demo", "demo-agent"])
        store.setVersion("1.0.0")
        XCTAssertEqual(store.learned["m2"]?.first?.choices, ["max"])
        XCTAssertEqual(store.learned["m1"]?.first?.choices, ["low", "high"])
    }

    func testDiscoverySwitchesThroughModelsToLearnTheirLevelsThenPutsItsOwnBack() async throws {
        let home = try folder()
        let cache = try folder()
        let options = #"[{"id":"model","category":"model","type":"select","currentValue":"m1","options":[{"value":"m1"},{"value":"m2"},{"value":"m3"}]},{"id":"effort","category":"thought_level","type":"select","currentValue":"low","options":[{"value":"low"},{"value":"high"}]}]"#
        let m3 = #"[{"id":"model","category":"model","type":"select","currentValue":"m3","options":[{"value":"m1"},{"value":"m2"},{"value":"m3"}]},{"id":"effort","category":"thought_level","type":"select","currentValue":"medium","options":[{"value":"medium"}]}]"#
        let fixture = try AgentRuntimeFixture("""
        take
        emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{},"agentInfo":{"name":"demo","version":"2.0.0"}}}'
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"probe","configOptions":\(options)}}'
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"probe","update":{"sessionUpdate":"config_option_update","configOptions":[{"id":"model","category":"model","type":"select","currentValue":"m2","options":[{"value":"m1"},{"value":"m2"},{"value":"m3"}]},{"id":"effort","category":"thought_level","type":"select","currentValue":"max","options":[{"value":"max"}]}]}}}'
        emit '{"jsonrpc":"2.0","id":99,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":99,"result":{"configOptions":\(m3)}}'
        take
        emit '{"jsonrpc":"2.0","id":98,"result":{}}'
        hold
        """)
        self.fixture = fixture
        let launch = AgentProcess.Launch(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [fixture.script.path, fixture.log.path],
                                         environment: AgentProcess.environment())
        let config = AgentProviderConfig(id: "demo", kind: .acp, executable: "demo-agent")
        let service = AgentModelCatalogService(home: home, environment: [:], launch: launch, cacheDirectory: cache,
                                               providers: { _, _ in config }, repositoryDirectory: { _ in home })
        let reply = try await service.handle(.init(repository: RepositoryId(), provider: .acp))
        XCTAssertEqual(reply.models.map(\.id), ["m1", "m2", "m3"])
        XCTAssertEqual(reply.models.map { $0.reasoningEfforts.map(\.rawValue) }, [["low", "high"], ["max"], ["medium"]])
        let sent = try fixture.messages()
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["initialize", "session/new", "session/set_config_option",
                                                               "session/set_config_option", "session/set_config_option"])
        XCTAssertEqual(sent.dropFirst(2).compactMap { ($0["params"] as? [String: Any])?["value"] as? String }, ["m2", "m3", "m1"],
                       "the session's own model goes back last")
        let store = AcpLearnedModelOptionsStore(directory: cache, settings: ["demo", "demo-agent"])
        store.setVersion("2.0.0")
        XCTAssertEqual(Set(store.learned.keys), ["m1", "m2", "m3"])
    }

    func testKimiKeepsTheModelsItListedWhenALoadAnswersWithoutThem() {
        let probed = AcpSessionOptions(["models": ["availableModels": [["modelId": "k2"], ["modelId": "k3"]], "currentModelId": "k3"]])
        let kept = AcpAgentRuntime.keepingModels(probed, loaded: AcpSessionOptions(["modes": ["availableModes": [["id": "default"]]]]))
        XCTAssertEqual(kept.modelChoices.map(\.id), ["k2", "k3"])
        XCTAssertEqual(kept.model, "k3")
        XCTAssertEqual(kept.modeChoices.map(\.id), ["default"])
        let fresh = AcpSessionOptions(["models": ["availableModels": [["modelId": "k4"]], "currentModelId": "k4"]])
        XCTAssertEqual(AcpAgentRuntime.keepingModels(probed, loaded: fresh).modelChoices.map(\.id), ["k4"])
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
