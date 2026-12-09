import Foundation
import TabProtocol
import XCTest
@testable import TabServer

final class AntigravitySkillsTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-skills-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("project"), withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func skill(_ path: String, name: String? = nil, body: String = "Body") throws {
        try write(path, "---\n" + (name.map { "name: \($0)\n" } ?? "") + "description: \(path)\n---\n\(body)")
    }

    private func link(_ path: String, to target: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: root.appendingPathComponent(target).path)
    }

    private func discover(_ cwd: String = "project") -> AntigravitySkills.Result {
        AntigravitySkills.discover(cwd: root.appendingPathComponent(cwd), home: root.appendingPathComponent("home"),
                                   byteLimit: AgentComposerContextReply.maxInstructionBytes)
    }

    private func names(_ result: AntigravitySkills.Result) -> Set<String> { Set(result.skills.map(\.name)) }

    private func source(_ result: AntigravitySkills.Result, _ name: String) -> String? {
        result.skills.first { $0.name == name }?.path.replacingOccurrences(of: root.path + "/", with: "")
    }

    func testRootsAreOneLevelDeepAndFollowAgyPrecedence() throws {
        try skill("home/.gemini/config/skills/shared/SKILL.md", name: "shared")
        try skill("project/.gemini/skills/shared/SKILL.md", name: "shared")
        try skill("project/.gemini/skills/second/SKILL.md", name: "second")
        try skill("home/.gemini/antigravity-cli/skills/second/SKILL.md", name: "second")
        try skill("home/.gemini/antigravity-cli/skills/third/SKILL.md", name: "third")
        try skill("project/.agents/skills/third/SKILL.md", name: "third")
        try skill("project/.agents/skills/fourth/SKILL.md", name: "fourth")
        try skill("project/.agent/skills/fourth/SKILL.md", name: "fourth")
        try skill("project/.agent/skills/fifth/SKILL.md", name: "fifth")
        // Nested two levels and parent folders are not agy's.
        try skill("project/.gemini/skills/group/deep/SKILL.md", name: "deep")
        try skill(".gemini/skills/parent/SKILL.md", name: "parent")
        try skill(".agents/skills/parent-agents/SKILL.md", name: "parent-agents")
        let result = discover()
        XCTAssertEqual(names(result), ["shared", "second", "third", "fourth", "fifth"])
        XCTAssertEqual(source(result, "shared"), "home/.gemini/config/skills/shared/SKILL.md")
        XCTAssertEqual(source(result, "second"), "project/.gemini/skills/second/SKILL.md")
        XCTAssertEqual(source(result, "third"), "home/.gemini/antigravity-cli/skills/third/SKILL.md")
        XCTAssertEqual(source(result, "fourth"), "project/.agents/skills/fourth/SKILL.md")
        XCTAssertFalse(result.truncated)
    }

    func testRootWithSkillFileIsTheSkillExceptForAgentCollections() throws {
        try skill("project/.gemini/skills/SKILL.md", name: "root")
        try skill("project/.gemini/skills/hidden/SKILL.md", name: "hidden")
        try skill("project/.agents/skills/SKILL.md", name: "ignored")
        try skill("project/.agents/skills/child/SKILL.md", name: "child")
        XCTAssertEqual(names(discover()), ["root", "child"])
    }

    func testSkillFileNameMatchesInAnyCaseButNeedsALowercaseExtension() throws {
        try skill("project/.agents/skills/lower/skill.md", name: "lower")
        try skill("project/.agents/skills/mixed/Skill.md", name: "mixed")
        try skill("project/.agents/skills/upper/SKILL.MD", name: "upper")
        // A folder whose skill file agy cannot read is still taken as a skill, so its children stay hidden.
        try skill("home/.gemini/config/skills/SKILL.MD", name: "upper-root")
        try skill("home/.gemini/config/skills/child/SKILL.md", name: "child")
        XCTAssertEqual(names(discover()), ["lower", "mixed"])
    }

    func testNameFallsBackToTheFileNameAndFrontmatterIsRequired() throws {
        try write("project/.agents/skills/plain/SKILL.md", "No frontmatter")
        try write("project/.agents/skills/unnamed/SKILL.md", "---\ndescription: Unnamed\n---\nBody")
        let result = discover()
        XCTAssertEqual(result.skills.map(\.name), ["SKILL"])
        XCTAssertEqual(result.skills.first?.description, "Unnamed")
    }

    func testSymlinksAreFollowedAndLoopsAreSkipped() throws {
        try skill("outside/linked/SKILL.md", name: "linked-child")
        try skill("shared-root/rooted/SKILL.md", name: "linked-root")
        try link("project/.agents/skills/linked", to: "outside/linked")
        try link("project/.gemini/skills", to: "shared-root")
        try link("project/.agent/skills/loop", to: "project/.agent/skills/loop")
        try skill("project/.agent/skills/fine/SKILL.md", name: "fine")
        XCTAssertEqual(names(discover()), ["linked-child", "linked-root", "fine"])
    }

    func testOversizeSkillKeepsItsNameButLeavesTheMenu() throws {
        try skill("home/.gemini/config/skills/big/SKILL.md", name: "big",
                  body: String(repeating: "x", count: AgentComposerContextReply.maxInstructionBytes))
        try skill("project/.agents/skills/big/SKILL.md", name: "big")
        let result = discover()
        XCTAssertEqual(result.skills.map(\.name), ["big"])
        XCTAssertNil(result.skills.first?.text)
        XCTAssertTrue(result.truncated)
    }

    func testSkillsJSONEntriesFiltersInheritanceAndPaths() throws {
        try skill("lib/alpha/SKILL.md", name: "alpha")
        try skill("lib/beta/SKILL.md", name: "beta")
        try skill("lib/gamma/SKILL.md", name: "gamma")
        try skill("single/one/SKILL.md", name: "one")
        try skill("project/~/tilde/SKILL.md", name: "tilde")
        // Project skills.json paths are relative to the folder, not .agents.
        try write("project/.agents/skills.json", """
        {"entries": [{"path": "../lib", "include_only": ["alpha", "beta"], "exclude": ["beta"]},
                     {"path": "../single/one/SKILL.md"}, {"path": "~/tilde"}],
         "inherits": [{"path": "../shared/base.json", "exclude": ["delta"]}]}
        """)
        try skill("shared/more/delta/SKILL.md", name: "delta")
        try skill("shared/more/epsilon/SKILL.md", name: "epsilon")
        // Inherited paths are relative to the inherited file; a cycle stops.
        try write("shared/base.json", """
        {"entries": [{"path": "more"}], "inherits": [{"path": "base.json"}, {"path": "../project/.agents/skills.json"}]}
        """)
        // A skills.json that does not decode adds nothing.
        try skill("ignored/zeta/SKILL.md", name: "zeta")
        try write("project/.agent/skills.json", #"{"entries": [{"path": 3}, {"path": "../ignored"}]}"#)
        XCTAssertEqual(names(discover()), ["alpha", "one", "tilde", "epsilon"])
    }

    func testSkillsJSONFiltersMatchTheSkillFolderNameAndUserConfig() throws {
        try skill("home/.gemini/config/picked/SKILL.md", name: "picked")
        try skill("home/.gemini/config/dropped/SKILL.md", name: "dropped")
        try write("home/.gemini/config/skills.json", """
        {"entries": [{"path": "picked", "include_only": ["picked"]}, {"path": "dropped", "exclude": ["dropped"]}]}
        """)
        XCTAssertEqual(names(discover()), ["picked"])
    }

    func testSkillsJSONInheritanceStopsAtItsDepthLimit() throws {
        for index in 0...12 {
            try skill("chain/\(index)/s\(index)/SKILL.md", name: "s\(index)")
            try write("chain/\(index).json", #"{"entries": [{"path": "\#(index)"}], "inherits": [{"path": "\#(index + 1).json"}]}"#)
        }
        try write("project/.agents/skills.json", #"{"inherits": [{"path": "../chain/0.json"}]}"#)
        XCTAssertEqual(names(discover()), Set((0...9).map { "s\($0)" }))
    }

    func testPluginSkillsHonourManifestsAndPreferences() throws {
        let plugins = "home/.gemini/config/plugins"
        try skill("\(plugins)/kit/skills/build/SKILL.md", name: "build")
        try skill("\(plugins)/kit/extra/ship/SKILL.md", name: "ship")
        try write("\(plugins)/kit/.gemini-plugin/plugin.json", "\u{FEFF}{\"skills\": \"extra\"}")
        try write("\(plugins)/kit/plugin.json", #"{"skills": ["nowhere"]}"#)
        try skill("\(plugins)/off/skills/off/SKILL.md", name: "off")
        try write("\(plugins)/off/plugin.json", "{}")
        try skill("\(plugins)/broken/skills/broken/SKILL.md", name: "broken")
        try write("\(plugins)/broken/plugin.json", "{")
        try skill("\(plugins)/spec/skills/spec/SKILL.md", name: "spec")
        try skill("\(plugins)/spec/more/hidden/SKILL.md", name: "hidden")
        try write("\(plugins)/spec/.antigravity-plugin/plugin.json",
                  #"{"$schema": "https://agent-plugins.org/schemas/plugin.json", "skills": ["more"]}"#)
        try skill("\(plugins)/bare/skills/bare/SKILL.md", name: "bare")
        try write("home/.gemini/config/config.json", #"{"plugins": {"off": {"enabled": false}, "kit": {"enabled": true}}}"#)
        try skill("project/.agents/skills/build/SKILL.md", name: "build")
        let result = discover()
        XCTAssertEqual(names(result), ["build", "kit:ship", "spec:spec"])
        XCTAssertEqual(source(result, "build"), "project/.agents/skills/build/SKILL.md")
    }

    func testComposerCatalogUsesAgyRulesOnlyForAntigravity() async throws {
        try skill("project/.agents/skills/group/nested/SKILL.md", name: "nested")
        try skill("home/.gemini/config/plugins/kit/skills/build/SKILL.md", name: "build")
        try write("home/.gemini/config/plugins/kit/plugin.json", "{}")
        let project = root.appendingPathComponent("project")
        let service = AgentComposerContextService(home: root.appendingPathComponent("home"), environment: [:]) { _ in project }
        let antigravity = try await service.handle(.init(repository: RepositoryId(), provider: .antigravity))
        XCTAssertEqual(antigravity.skills.map(\.name), ["kit:build"])
        XCTAssertTrue(antigravity.skills.first?.instructions.contains("name: build") == true)
        let codex = try await service.handle(.init(repository: RepositoryId(), provider: .codex))
        XCTAssertEqual(codex.skills.map(\.name), ["nested"])
    }

    func testChildOrderUsesEscapedPaths() {
        XCTAssertTrue(AntigravitySkills.sortKey("a b").lexicographicallyPrecedes(AntigravitySkills.sortKey("a-b")))
        XCTAssertEqual(String(decoding: AntigravitySkills.sortKey("x(1)"), as: UTF8.self), "x%281%29")
    }
}
