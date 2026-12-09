import XCTest
import TabCore
@testable import TabApp

final class PromptLinkTests: XCTestCase {
    func testALinkCarriesItsPromptRepositoryAndProviderWithoutHiddenCharacters() throws {
        let link = try XCTUnwrap(AppModel.PromptLink(URL(string: "tab://new?prompt=Fix%20the%20build&repository=api&provider=Codex")!))
        XCTAssertEqual(link.prompt, "Fix the build")
        XCTAssertEqual(link.repository, "api")
        XCTAssertEqual(link.provider, .codex)
        XCTAssertFalse(link.strippedInvisible)

        let hidden = try XCTUnwrap(AppModel.PromptLink(URL(string: "tab://new?prompt=Fix%E2%80%8B%20it%F3%A0%81%81")!))
        XCTAssertEqual(hidden.prompt, "Fix it")
        XCTAssertTrue(hidden.strippedInvisible)
        XCTAssertEqual(hidden.provider, .claude)
        XCTAssertNil(hidden.repository)

        let long = String(repeating: "a", count: 9000)
        XCTAssertEqual(AppModel.PromptLink(URL(string: "tab://new?prompt=\(long)")!)?.prompt.count, 8000)
        XCTAssertNil(AppModel.PromptLink(URL(string: "tab://new?repository=api")!), "a link needs a prompt")
        XCTAssertNil(AppModel.PromptLink(URL(string: "tab://pair?prompt=x")!))
    }
}
