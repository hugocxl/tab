import XCTest
@testable import TabProtocol

final class AgentModelNameTests: XCTestCase {
    func testModelIDsReadAsNames() {
        let names = [
            "claude-opus-5-6": "Opus 5.6", "claude-opus-5-6[1m]": "Opus 5.6 (1M)", "opus": "Opus",
            "claude-sonnet-4-5-20250929": "Sonnet 4.5", "claude-3-5-sonnet-20241022": "Sonnet 3.5",
            "us.anthropic.claude-haiku-5-5": "Haiku 5.5", "anthropic/claude-sonnet-4.6": "Sonnet 4.6",
            "gpt-6.1-sol": "GPT-6.1 Sol", "gpt-5": "GPT-5", "gpt-4o": "GPT-4o", "o3": "o3",
            "gemini-4-neon": "Gemini 4 Neon", "GPT-6-Luna": "GPT-6-Luna", "My model": "My model", "": "",
        ]
        for (id, name) in names { XCTAssertEqual(AgentModelName.title(id), name, id) }
    }
}
