import TabCore
import TabProtocol
import AppKit
import XCTest
@testable import TabApp

/// The model menu always names a model it lists, and a model starts at its own effort.
@MainActor
final class AgentModelSelectionTests: XCTestCase {
    private let personal = AgentProviderConfig(id: "claude-personal", kind: .claude, name: "Personal")
    private let work = AgentProviderConfig(id: "claude-work", kind: .claude, name: "Work")
    private let codex = AgentProviderConfig(id: "codex", kind: .codex)

    private func pane(_ snapshot: AgentChatSnapshot) -> AgentPaneController {
        let pane = AgentPaneController(session: snapshot.session, repository: snapshot.repository, provider: snapshot.provider) { _ in snapshot }
        let providers = [personal, work, codex]
        pane.loadProviders = { AgentProvidersState(settings: AgentProviderSettings(providers: providers)) }
        pane.loadModelCatalog = { config, _ in
            if config.kind == .codex {
                return .init(models: [
                    .init(id: "gpt-sol", title: "Sol", reasoningEfforts: [.low, .medium, .high], defaultReasoningEffort: .high, isDefault: true),
                    .init(id: "gpt-mini", title: "Mini", reasoningEfforts: [.low, .medium], defaultReasoningEffort: .low),
                ])
            }
            return .init(models: [
                .init(id: "opus", title: "Opus 5.5", reasoningEfforts: [.low, .medium, .high], resolvedModel: "claude-opus-5-5", isDefault: true),
                .init(id: "sonnet", title: "Sonnet 5.5", reasoningEfforts: [.low, .medium, .high], resolvedModel: "claude-sonnet-5-5"),
            ])
        }
        return pane
    }

    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { return XCTFail("The pane never got there", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// The reported bug: a new pane on the server's built-in Claude, which isn't one of the
    /// user's accounts, showed the raw alias "opus" with no efforts, as no catalog was read for it.
    func testANewConversationOnAnUnconfiguredProviderMovesToAConfiguredAccount() async throws {
        var snapshot = AgentChatSnapshot(session: SessionId(), repository: RepositoryId(), provider: .claude, status: .idle, revision: 3)
        snapshot.model = "opus"
        let pane = pane(snapshot)
        defer { pane.dispose() }
        pane.restorePreferences(defaults: nil, draft: AgentComposerPreferences(provider: .claude, providerID: nil, model: "opus", effort: .medium, permission: nil)) { _ in }
        pane.refresh()
        try await wait { pane.snapshot != nil && pane.surface.model.labelText == "Opus 5.5" }
        XCTAssertEqual(pane.selection.providerKey, "claude-personal")
        XCTAssertEqual(pane.selection.model, "opus")
        XCTAssertEqual(pane.reasoningEffort, .medium, "the same kind of provider keeps the chosen effort")
    }

    func testChangingTheModelSelectsItsDefaultEffort() async throws {
        var snapshot = AgentChatSnapshot(session: SessionId(), repository: RepositoryId(), provider: .codex, status: .idle, revision: 3)
        snapshot.model = "gpt-sol"
        let pane = pane(snapshot)
        defer { pane.dispose() }
        pane.refresh()
        try await wait { pane.snapshot != nil && pane.surface.model.labelText == "Sol" }
        pane.selectEffort(.medium)
        XCTAssertEqual(pane.reasoningEffort, .medium)
        pane.selectModel(provider: .codex, providerID: "codex", model: "gpt-sol")
        XCTAssertEqual(pane.reasoningEffort, .medium, "choosing the current model keeps its effort")
        pane.selectModel(provider: .codex, providerID: "codex", model: "gpt-mini")
        XCTAssertEqual(pane.reasoningEffort, .low)
        pane.selectModel(provider: .codex, providerID: "codex", model: "gpt-sol")
        XCTAssertEqual(pane.reasoningEffort, .high)
        // Claude doesn't report a default effort, so its models start at Auto.
        pane.selectModel(provider: .claude, providerID: "claude-work", model: "sonnet")
        XCTAssertNil(pane.reasoningEffort)
    }
}
