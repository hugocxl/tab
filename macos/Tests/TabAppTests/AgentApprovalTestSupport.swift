import TabProtocol

extension AgentApprovalRequest {
    /// A request as the transcript tests write one: what it asks for as `Label: value`
    /// lines, and how far an allowance reaches as a `Scope` field.
    init(summary: String? = nil, scope: String? = nil, requested: [String]? = nil, decisions: [AgentApprovalDecision],
         origin: AgentRequestOrigin? = nil, toolItemID: String? = nil, fileChanges: [AgentToolActivity.FileChange]? = nil) {
        var fields = (requested ?? []).map { line -> Field in
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.count == 2 ? Field(label: parts[0], value: parts[1]) : Field(label: "Asks for", value: line)
        }
        if let scope { fields.insert(Field(label: "Scope", value: scope), at: 0) }
        self.init(kind: "tool", summary: summary, requested: fields, decisions: decisions, origin: origin,
                  toolItemID: toolItemID, fileChanges: fileChanges)
    }
}
