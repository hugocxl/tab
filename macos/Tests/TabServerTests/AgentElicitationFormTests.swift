import Foundation
import TabProtocol
import XCTest
@testable import TabServer

final class AgentElicitationFormTests: XCTestCase {
    /// Antigravity's ask_question: choice `qN` and its "Other" text field `qN_other`.
    private func askQuestion(_ count: Int, multipleAt: Set<Int> = []) -> [String: Any] {
        var properties: [String: Any] = [:]
        for index in 1...count {
            properties["q\(index)"] = multipleAt.contains(index)
                ? ["type": "array", "title": "Question \(index)?", "items": ["type": "string", "enum": ["A", "B"]]]
                : ["type": "string", "title": "Question \(index)?", "enum": ["A", "B"]]
            properties["q\(index)_other"] = ["type": "string", "title": "Other"]
        }
        return ["type": "object", "properties": properties]
    }

    func testAskQuestionKeepsNumericOrderFoldsOtherAndAllowsTwelveQuestions() throws {
        let (form, fields) = try AgentProviderRequests.elicitationForm(askQuestion(12, multipleAt: [3]), message: "12 questions")
        XCTAssertEqual(form.questions.map(\.id), (1...12).map { "q\($0)" })
        XCTAssertTrue(form.questions.allSatisfy { $0.allowsCustomAnswer == true })
        XCTAssertEqual(fields["q1"]?.other, "q1_other")
        XCTAssertEqual(fields["q3"]?.other, "q3_other")
        XCTAssertNil(fields["q1_other"])
        XCTAssertThrowsError(try AgentProviderRequests.elicitationForm(askQuestion(13), message: "13 questions"))
    }

    func testWrittenAnswersGoToTheOtherField() throws {
        let (_, fields) = try AgentProviderRequests.elicitationForm(askQuestion(3, multipleAt: [2, 3]), message: "")
        let content = try AgentProviderRequests.elicitationContent(
            ["q1": ["Something else"], "q2": ["A", "Mine", "Also"], "q3": ["Only mine"]], fields: fields)
        XCTAssertEqual(content["q1_other"] as? String, "Something else")
        XCTAssertNil(content["q1"])
        XCTAssertEqual(content["q2"] as? [String], ["A"])
        XCTAssertEqual(content["q2_other"] as? String, "Mine\nAlso")
        XCTAssertNil(content["q3"])
        XCTAssertEqual(content["q3_other"] as? String, "Only mine")
        let chosen = try AgentProviderRequests.elicitationContent(["q1": ["B"], "q2": ["A", "B"]], fields: fields)
        XCTAssertEqual(chosen["q1"] as? String, "B")
        XCTAssertEqual(chosen["q2"] as? [String], ["A", "B"])
        XCTAssertNil(chosen["q1_other"])
    }

    func testGenericCompanionFoldsOnlyBesideAnOptionalChoice() throws {
        let schema: [String: Any] = ["type": "object", "required": ["strict", "strict_other"], "properties": [
            "color": ["type": "string", "enum": ["Red", "Blue"]],
            "color__other": ["type": "string"],
            "strict": ["type": "string", "enum": ["Yes", "No"]],
            "strict_other": ["type": "string"],
            "flag": ["type": "boolean"],
        ]]
        let (form, fields) = try AgentProviderRequests.elicitationForm(schema, message: "")
        XCTAssertEqual(form.questions.map(\.id), ["color", "flag", "strict", "strict_other"])
        XCTAssertEqual(form.questions.first?.allowsCustomAnswer, true)
        XCTAssertEqual(form.questions.first { $0.id == "strict" }?.allowsCustomAnswer, false)
        XCTAssertEqual(form.questions.first { $0.id == "flag" }?.takesWrittenAnswer, false)
        XCTAssertEqual(try AgentProviderRequests.elicitationContent(["color": ["Green"]], fields: fields)["color__other"] as? String, "Green")
        XCTAssertThrowsError(try AgentProviderRequests.elicitationContent(["strict": ["Maybe"]], fields: fields))
    }

    func testOtherKeysKeepTextOrder() throws {
        let schema: [String: Any] = ["type": "object", "properties": [
            "q10": ["type": "string"], "q2": ["type": "string"], "name": ["type": "string"],
        ]]
        XCTAssertEqual(try AgentProviderRequests.elicitationForm(schema, message: "").0.questions.map(\.id), ["name", "q10", "q2"])
    }
}
