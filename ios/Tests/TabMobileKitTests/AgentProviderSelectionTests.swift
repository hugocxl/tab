import TabProtocol
import XCTest
@testable import TabMobileKit

/// The model picker's agents: the Mac's own providers, each account apart.
@MainActor
final class AgentProviderSelectionTests: XCTestCase {
    private let session = SessionId()
    private let personal = AgentProviderConfig(id: "claude-personal", kind: .claude, name: "Personal", accentColor: "#1F6FEB")
    private let work = AgentProviderConfig(id: "claude-work", kind: .claude, name: "Work", accentColor: "#E5484D")
    private let codex = AgentProviderConfig(id: "codex", kind: .codex)

    private func state(_ providers: [AgentProviderConfig], health: [AgentProviderHealth] = []) -> AgentProvidersState {
        AgentProvidersState(settings: AgentProviderSettings(providers: providers), health: health)
    }

    private func controller(_ providers: AgentProvidersState?) -> AgentChatController {
        AgentChatController(session: session, repository: RepositoryId(), provider: .claude, server: nil, drafts: nil,
                            providers: providers)
    }

    private func snapshot(providerID: String? = nil, started: Bool = false, revision: UInt64 = 1) -> AgentChatSnapshot {
        var snapshot = AgentChatSnapshot(session: session, repository: RepositoryId(), provider: .claude, status: .idle,
                                         revision: revision, items: [])
        snapshot.providerID = providerID
        snapshot.providerSession = started ? "abc" : nil
        return snapshot
    }

    func testANewConversationStartsOnAnAccountTheUserAdded() {
        var off = work
        off.enabled = false
        let chat = controller(state([off, personal, codex]))
        chat.accept(snapshot())
        XCTAssertEqual(chat.providers.map(\.id), ["claude-personal", "codex"], "a provider turned off isn't offered")
        XCTAssertEqual(chat.selection.providerID, "claude-personal", "the built-in Claude isn't one of the Mac's providers")
        XCTAssertEqual(chat.selectedProvider.accentColor, "#1F6FEB")
    }

    func testAMessageGoesToTheChosenAccount() throws {
        let chat = controller(state([personal, work]))
        chat.accept(snapshot())
        chat.select(provider: work, model: "opus")
        chat.draftChanged(text: "Hello")
        chat.send()
        let prompt = try XCTUnwrap(chat.draft.submission)
        XCTAssertEqual(prompt.providerID, "claude-work")
        XCTAssertEqual(prompt.model, "opus")
    }

    func testAStartedConversationStaysWithItsAccount() {
        var off = work
        off.enabled = false
        let chat = controller(state([personal, off]))
        chat.accept(snapshot(providerID: "claude-work", started: true))
        XCTAssertEqual(chat.providers.map(\.id), ["claude-personal", "claude-work"], "its own provider stays listed when off")
        XCTAssertFalse(chat.canSelect(personal))
        chat.select(provider: personal, model: nil)
        XCTAssertEqual(chat.selection.providerID, "claude-work")
    }

    func testProvidersReadLaterMoveAnUnstartedConversation() {
        let chat = controller(nil)
        chat.accept(snapshot())
        XCTAssertEqual(chat.providers.count, AgentChatProvider.allCases.count, "before the Mac lists them, every kind is offered")
        XCTAssertNil(chat.selection.providerID)
        chat.providersChanged(state([work]))
        XCTAssertEqual(chat.selection.providerID, "claude-work")
    }

    func testASignedOutAccountSaysSo() {
        let health = AgentProviderHealth(provider: "claude-work", installed: true, auth: .signedOut, checkedAt: Date())
        let ready = AgentProviderHealth(provider: "claude-personal", installed: true, auth: .signedIn,
                                        account: "Claude Max subscription", checkedAt: Date())
        let chat = controller(state([personal, work], health: [health, ready]))
        XCTAssertEqual(chat.unavailability(work)?.badge, "Signed out")
        XCTAssertNil(chat.unavailability(personal))
        XCTAssertEqual(chat.account(personal), "Claude Max subscription")
    }
}
