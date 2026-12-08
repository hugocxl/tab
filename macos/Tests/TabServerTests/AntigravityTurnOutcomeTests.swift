import Foundation
import TabProtocol
import XCTest
@testable import TabServer

/// Antigravity's errors as its step log holds them: protobuf framing around the harness's text.
final class AntigravityTurnOutcomeTests: XCTestCase {
    private func step(_ payload: String, reachedModel: Bool = false) -> AntigravityStep {
        AntigravityStep(type: AntigravityTurnOutcome.errorStepType, status: 3, payload: "\u{8}\u{11} \u{3}*\u{c}\u{8}" + payload, reachedModel: reachedModel)
    }

    func testQuotaReadsItsResetTimestampFirst() throws {
        let text = #"RESOURCE_EXHAUSTED (code 429): Individual quota reached. Resets in 1h11m54s. "reason": "QUOTA_EXHAUSTED", "quotaResetDelay": "1h11m54.418805326s", "quotaResetTimeStamp": "2026-11-23T21:11:12Z""#
        let outcome = try XCTUnwrap(AntigravityTurnOutcome.failure(stopReason: "end_turn", step: step(text), now: Date()))
        XCTAssertEqual(outcome.failure.kind, .usageLimit)
        XCTAssertEqual(outcome.failure.code, "RESOURCE_EXHAUSTED")
        XCTAssertEqual(outcome.resetsAt, ISO8601DateFormatter().date(from: "2026-11-23T21:11:12Z"))
    }

    func testResetDelaysAreGoDurationsAfterTheCheck() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(AntigravityTurnOutcome.resetsAt("Individual quota reached. Resets in 4m42s.", now: now), now.addingTimeInterval(282))
        XCTAssertEqual(AntigravityTurnOutcome.resetsAt(#"retryDelay:"1.5s"]"#, now: now), now.addingTimeInterval(1.5))
        XCTAssertNil(AntigravityTurnOutcome.resetsAt("Resets in 4m42s.", now: nil), "a stale error has no anchor for a delay")
        XCTAssertNil(AntigravityTurnOutcome.resetsAt("Resets in 4m42sx", now: now))
    }

    func testRateLimitWithoutQuotaKeepsTheServiceWords() throws {
        let outcome = try XCTUnwrap(AntigravityTurnOutcome.failure(
            stopReason: "end_turn", step: step("Error 429, Message: Too many requests, Status: RESOURCE_EXHAUSTED retryDelay: 30s\n"), now: Date()))
        XCTAssertEqual(outcome.failure.kind, .usageLimit)
        XCTAssertNotNil(outcome.resetsAt)
    }

    func testServerErrorsAreRetryableAndUnknownModelsAskForAnother() throws {
        let busy = try XCTUnwrap(AntigravityTurnOutcome.failure(
            stopReason: "end_turn", step: step("Error 502, Message: upstream connect error, Status: 502 Bad Gateway"), now: Date()))
        XCTAssertEqual(busy.failure.kind, .overloaded)
        XCTAssertEqual(busy.failure.recovery, .retry)
        let missing = try XCTUnwrap(AntigravityTurnOutcome.failure(
            stopReason: "end_turn", step: step("NOT_FOUND (code 404): Requested entity was not found."), now: Date()))
        XCTAssertEqual(missing.failure.recovery, .chooseModel)
        XCTAssertNil(missing.resumeWith)
        let passing = try XCTUnwrap(AntigravityTurnOutcome.failure(
            stopReason: "end_turn", step: step("NOT_FOUND (code 404): Requested entity was not found.", reachedModel: true), now: Date()))
        XCTAssertEqual(passing.resumeWith, "continue")
    }

    func testBrokenThinkingSignatureBreaksTheSession() throws {
        for text in ["messages.12.content.0.thinking.signature: Field required",
                     "messages.3.content.1: Invalid `signature` in `thinking` block"] {
            let outcome = try XCTUnwrap(AntigravityTurnOutcome.failure(stopReason: "end_turn", step: step("INVALID_ARGUMENT (code 400): " + text), now: Date()))
            XCTAssertEqual(outcome.disposition, .broken, text)
            XCTAssertTrue(outcome.failure.message.hasPrefix("Antigravity's saved conversation can no longer be sent to the model."))
        }
    }

    func testVerificationLinksComeFromTheJSONBodyOrTheGoMap() throws {
        let json = #"PERMISSION_DENIED (code 403): verify {"error":{"code":403,"status":"PERMISSION_DENIED","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"VALIDATION_REQUIRED","domain":"cloudcode-pa.googleapis.com","metadata":{"validation_url":"https://accounts.google.com/verify?x=1"}}]}}"#
        let outcome = try XCTUnwrap(AntigravityTurnOutcome.failure(stopReason: "end_turn", step: step(json), now: Date()))
        XCTAssertEqual(outcome.verificationURL, "https://accounts.google.com/verify?x=1")
        XCTAssertTrue(outcome.failure.message.contains("https://accounts.google.com/verify?x=1"))
        XCTAssertEqual(AntigravityTurnOutcome.verificationURL("reason:VALIDATION_REQUIRED metadata:map[validation_url:https://g.co/v]"), "https://g.co/v")
    }

    func testACleanStepOrAnUnreadLogIsNoFailure() {
        XCTAssertNil(AntigravityTurnOutcome.failure(stopReason: "end_turn", step: nil, now: Date()))
        XCTAssertNil(AntigravityTurnOutcome.failure(
            stopReason: "end_turn", step: AntigravityStep(type: 15, status: 3, payload: "", reachedModel: true), now: Date()))
    }
}
