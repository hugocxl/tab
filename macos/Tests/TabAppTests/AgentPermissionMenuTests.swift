import AppKit
import TabClient
import TabCore
import TabProtocol
import XCTest
@testable import TabApp

/// What a conversation may do without asking, chosen under Permissions in the composer's
/// model menu: one list of levels, sent as each provider's access and native modes.
@MainActor
final class AgentPermissionMenuTests: XCTestCase {
    /// A backend that keeps the conversation's access and native modes and refuses Auto, as one
    /// with a host permission policy does.
    private final class Backend: @unchecked Sendable {
        let session = SessionId(), repository = RepositoryId()
        private let lock = NSLock()
        private var _snapshot: AgentChatSnapshot
        private var _asked: [String] = []
        var policyIsOn = true

        init(provider: AgentChatProvider) {
            _snapshot = AgentChatSnapshot(session: session, repository: repository, provider: provider, status: .idle, revision: 1)
            _snapshot.accessMode = .standard
        }
        var snapshot: AgentChatSnapshot { lock.withLock { _snapshot } }
        var asked: [String] { lock.withLock { _asked } }

        /// A pane on this backend.
        @MainActor
        func controller() -> AgentPaneController {
            let pane = AgentPaneController(session: session, repository: repository, provider: snapshot.provider) { [self] request in
                lock.withLock {
                    if case .setAccess(_, let mode) = request {
                        _asked.append("access \(mode.rawValue)")
                        _snapshot.accessMode = mode
                        _snapshot.revision += 1
                    }
                    return _snapshot
                }
            }
            pane.conversationRequest = { [self] request in
                if case .readSince = request { return .notADelta }
                guard case .setNativePermissionMode(_, let mode) = request else { throw ModelError("unexpected") }
                lock.withLock { _asked.append("native \(mode?.rawValue ?? "none")") }
                if mode == .auto, policyIsOn {
                    throw ClientError.server(ErrorReply(code: .unsupported, message: "Not available while the app's permission policy is on."))
                }
                return lock.withLock {
                    _snapshot.nativePermissionMode = mode
                    _snapshot.revision += 1
                    return .snapshot(_snapshot)
                }
            }
            pane.nativePermissionModeUnavailable = { [self] mode in
                mode == .auto && policyIsOn ? "Not available while the app's permission policy is on." : nil
            }
            return pane
        }
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "The pane did not settle")
    }

    private func choose(_ title: String, in item: NSMenuItem) throws {
        let choice = try XCTUnwrap(item.submenu?.items.first { $0.title == title })
        XCTAssertTrue(choice.isEnabled, "\(title) can be chosen")
        _ = try XCTUnwrap(choice.target).perform(try XCTUnwrap(choice.action), with: choice)
    }

    private func settled(_ pane: AgentPaneController) -> Bool {
        pane.nativeModeTask == nil && pane.chosenPermission == nil
    }

    func testClaudeStartsAtAskAndEachLevelSendsItsModes() async throws {
        let backend = Backend(provider: .claude)
        let pane = backend.controller()
        defer { pane.dispose() }
        pane.refresh()
        try await wait { pane.snapshot != nil && settled(pane) }
        XCTAssertEqual(backend.asked, [], "Ask is Claude's default mode, which the server already has")
        let theme = AppTheme(systemIsDark: false)
        let item = try XCTUnwrap(pane.permissionMenuItem(theme: theme))
        XCTAssertEqual(item.title, "Permissions")
        XCTAssertEqual(item.badge?.stringValue, "Ask")
        let choices = try XCTUnwrap(item.submenu?.items.compactMap { $0 as? AgentPermissionMenuItem })
        XCTAssertEqual(choices.map(\.title), ["Ask", "Accept edits", "Auto", "Full access"])
        XCTAssertEqual(choices.map(\.state), [.on, .off, .off, .off])
        XCTAssertEqual(choices.map(\.isEnabled), [true, true, false, true], "Auto is off while the app's policy is on")
        XCTAssertTrue(choices[2].toolTip?.contains("Not available while the app's permission policy is on.") == true, "And says why")

        try choose("Accept edits", in: item)
        try await wait { pane.snapshot?.nativePermissionMode == .acceptEdits && settled(pane) }
        XCTAssertEqual(backend.asked, ["native acceptEdits"])
        XCTAssertEqual(pane.surface.modelPicker.permissionsTitle, "Accept edits")

        try choose("Full access", in: try XCTUnwrap(pane.permissionMenuItem(theme: theme)))
        try await wait { pane.snapshot?.accessMode == .fullAccess && settled(pane) }
        XCTAssertEqual(backend.asked, ["native acceptEdits", "native none", "access fullAccess"])
        XCTAssertEqual(pane.permissionMenuItem(theme: theme)?.badge?.stringValue, "Full access")
        // The chip shows the model and effort only.
        XCTAssertFalse(pane.surface.modelPicker.labelText.contains("Full access"))
    }

    func testCodexStartsReadOnlyAndAnotherProviderStartsAtAskAgain() async throws {
        let backend = Backend(provider: .codex)
        let pane = backend.controller()
        defer { pane.dispose() }
        var saved: AgentComposerPreferences?
        pane.restorePreferences(defaults: nil, draft: nil) { saved = $0 }
        pane.refresh()
        try await wait { pane.snapshot?.accessMode == .ask && settled(pane) }
        XCTAssertEqual(backend.asked, ["access ask"], "Codex's Ask is its read-only sandbox")
        let theme = AppTheme(systemIsDark: false)
        XCTAssertEqual(pane.permissionMenuItem(theme: theme)?.submenu?.items.compactMap { ($0 as? AgentPermissionMenuItem)?.title },
                       ["Ask", "Accept edits", "Auto", "Full access"])
        try choose("Full access", in: try XCTUnwrap(pane.permissionMenuItem(theme: theme)))
        try await wait { pane.snapshot?.accessMode == .fullAccess && settled(pane) }
        XCTAssertEqual(saved?.permission, .fullAccess, "The choice is kept for the next conversation")

        pane.selectModel(provider: .antigravity, providerID: nil, model: nil)
        // The access mode goes at once; the level stays chosen until the conversation runs Antigravity.
        try await wait { pane.snapshot?.accessMode == .ask && pane.nativeModeTask == nil }
        XCTAssertEqual(pane.chosenPermission, .ask)
        XCTAssertEqual(pane.permissionLevel, .ask)
        XCTAssertEqual(saved?.permission, .ask)
        XCTAssertEqual(pane.permissionMenuItem(theme: theme)?.submenu?.items.compactMap { ($0 as? AgentPermissionMenuItem)?.title },
                       ["Ask", "Auto", "Full access"])
    }

    func testANewConversationStartsAtTheLevelLastChosenForItsProvider() async throws {
        let backend = Backend(provider: .claude)
        let pane = backend.controller()
        defer { pane.dispose() }
        pane.restorePreferences(defaults: .init(provider: .claude, model: nil, effort: nil, permission: .fullAccess), draft: nil) { _ in }
        pane.refresh()
        try await wait { pane.snapshot?.accessMode == .fullAccess && settled(pane) }
        XCTAssertEqual(pane.permissionLevel, .fullAccess)
    }
}
