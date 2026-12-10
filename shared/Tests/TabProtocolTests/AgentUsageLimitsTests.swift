import Foundation
import TabProtocol
import XCTest

final class AgentUsageLimitsTests: XCTestCase {
    func testUsageLimitsMessagesRoundTrip() throws {
        let request = Message.request(RequestId(1), .agentUsageLimits(.init(forceRefresh: true)))
        let limits = AgentUsageLimitsReply(providers: [
            .init(provider: .claude, windows: [
                .init(id: "five_hour", kind: .session, label: "Session", usedPercent: 7, windowDurationMinutes: 300,
                      resetsAt: Date(timeIntervalSince1970: 1_795_000_000)),
                .init(id: "seven_day_fable", kind: .weekly, label: "Weekly · Fable", usedPercent: 32),
            ], checkedAt: Date(timeIntervalSince1970: 1_794_990_000)),
            .init(provider: .codex, failure: "Codex CLI is not authenticated.", checkedAt: Date(timeIntervalSince1970: 1_794_990_000)),
        ])
        let reply = Message.reply(RequestId(1), .agentUsageLimits(limits))
        for message in [request, reply] {
            try message.validate()
            XCTAssertEqual(try WireJSON.decode(Message.self, from: WireJSON.encode(message)), message)
        }
    }

    func testValidationRejectsDuplicateAndOutOfRangeWindows() {
        let window = AgentUsageWindow(id: "a", kind: .session, label: "Session", usedPercent: 10)
        XCTAssertThrowsError(try AgentUsageLimitsReply(providers: [.init(provider: .claude, windows: [window, window])]).validate())
        var wild = window
        wild.usedPercent = 140
        XCTAssertThrowsError(try AgentUsageLimitsReply(providers: [.init(provider: .claude, windows: [wild])]).validate())
    }
}
