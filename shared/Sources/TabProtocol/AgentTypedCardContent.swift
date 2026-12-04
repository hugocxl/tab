import Foundation

/// A todo list decoded from `{ "steps": [{ "id", "text", "status" }], "explanation"? }`.
/// One invalid step invalidates the list, so the item falls back to generic tool output.
public struct AgentTodoList: Hashable, Sendable {
    public enum Status: String, Sendable { case pending, running, completed }

    public struct Step: Hashable, Sendable {
        public var id: String
        public var text: String
        public var status: Status
        /// ACP's `high`, `medium` or `low`, when the agent ranks its steps.
        public var priority: String?

        public init(id: String, text: String, status: Status, priority: String? = nil) {
            self.id = id
            self.text = text
            self.status = status
            self.priority = priority
        }
    }

    public var steps: [Step]
    public var explanation: String?

    public init?(detail: String?) {
        guard let data = detail?.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawSteps = object["steps"] as? [Any] else { return nil }
        var steps: [Step] = []
        for raw in rawSteps {
            guard let step = raw as? [String: Any],
                  let id = step["id"] as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let text = step["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let status = (step["status"] as? String).flatMap(Status.init(rawValue:)) else { return nil }
            steps.append(Step(id: id, text: text, status: status, priority: step["priority"] as? String))
        }
        self.steps = steps
        let explanation = (object["explanation"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.explanation = explanation?.isEmpty == false ? explanation : nil
    }

    public var completedCount: Int { steps.filter { $0.status == .completed }.count }

    /// The header's progress, such as "2 of 5 done".
    public var progress: String { "\(completedCount) of \(steps.count) done" }
}

/// The presentation state of a proposed plan; an absent or unknown status is a proposal.
public enum AgentPlanStatus: String, Equatable, Sendable {
    case proposed, active, completed, superseded

    public init(_ raw: String?) {
        self = raw.flatMap(AgentPlanStatus.init(rawValue:)) ?? .proposed
    }

    public var title: String { rawValue.capitalized }
}
