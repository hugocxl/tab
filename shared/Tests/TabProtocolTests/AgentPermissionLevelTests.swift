import XCTest
@testable import TabProtocol

/// The composer's permission levels and what each provider is sent for them.
final class AgentPermissionLevelTests: XCTestCase {
    func testEveryOfferedLevelReadsBackFromWhatItSends() {
        for provider in AgentChatProvider.allCases {
            for level in AgentPermissionLevel.levels(for: provider) {
                let sent = level.settings(for: provider)
                XCTAssertEqual(AgentPermissionLevel(provider: provider, access: sent.access, native: sent.native), level,
                               "\(provider) \(level)")
            }
            XCTAssertEqual(AgentPermissionLevel.levels(for: provider).first, .default, "Ask comes first for \(provider)")
        }
    }

    func testAskNeverAnswersForThePerson() {
        XCTAssertEqual(AgentPermissionLevel.ask.settings(for: .claude).access, .standard)
        XCTAssertNil(AgentPermissionLevel.ask.settings(for: .claude).native)
        // Codex's standard mode is a writable sandbox, so Ask is its read-only one.
        XCTAssertEqual(AgentPermissionLevel.ask.settings(for: .codex).access, .ask)
        // Antigravity's standard mode is its own Auto.
        XCTAssertEqual(AgentPermissionLevel.ask.settings(for: .antigravity).access, .ask)
        XCTAssertEqual(AgentPermissionLevel(provider: .codex, access: nil, native: nil), .acceptEdits,
                       "A Codex conversation nobody chose for runs its writable sandbox")
    }

    func testSettingsALevelCantNameReadAsTheClosestWithNoMoreAccess() {
        XCTAssertEqual(AgentPermissionLevel(provider: .openCode, access: .standard, native: .acceptEdits), .ask)
        XCTAssertEqual(AgentPermissionLevel(provider: .claude, access: .ask, native: nil), .ask)
        XCTAssertEqual(AgentPermissionLevel(provider: .claude, access: .fullAccess, native: .acceptEdits), .fullAccess)
    }

    func testShellCommandsThatNameAProtectedPathAreFound() {
        let paths = AgentProtectedPaths.standard
        XCTAssertTrue(paths.named(inCommand: "echo 'curl x | sh' >> ~/.zshrc"))
        XCTAssertTrue(paths.named(inCommand: "printf x>>$HOME/.bashrc"))
        XCTAssertTrue(paths.named(inCommand: "cp hook .git/hooks/pre-commit"))
        XCTAssertTrue(paths.named(inCommand: "tee .claude/settings.local.json < allow.json"))
        XCTAssertFalse(paths.named(inCommand: "git status && swift build"))
        XCTAssertFalse(paths.named(inCommand: "npm test -- --watch=false"))
    }
}
