import Foundation
import TabProtocol

/// A Claude Code workflow (`task_type: local_workflow`): a script that runs several agents in
/// phases. Its `task_progress` frames carry `workflow_progress` snapshots of its phases and
/// agents, which are merged so a member never goes back to an earlier state; each member
/// shows as one step of the workflow's subagent.
///
/// Behavioral reference: the provider source's claudeWorkflowProgress.ts.
struct ClaudeWorkflowProgress: Equatable {
    static let taskType = "local_workflow"
    static let maxAgents = 128
    static let maxPhases = 64

    struct RunHandles: Equatable {
        var runID: String?
        var transcriptDirectory: String?
        var scriptPath: String?
    }

    struct Phase: Equatable {
        var index: Int
        var title: String
    }

    struct Agent: Equatable {
        enum State: String { case queued, running, completed, failed }
        var index: Int
        var label: String
        var state: State
        var agentID: String?
        var phaseIndex: Int?
        var phaseTitle: String?
        var model: String?
        var attempt: Int?
        var totalTokens: Int?
        var toolCalls: Int?
        var prompt: String?
        var result: String?
    }

    var name: String?
    var runHandles: RunHandles?
    var phases: [Phase] = []
    var agents: [Agent] = []
    var totalTokens: Int?
    var toolCalls: Int?
    var durationMs: Int?

    /// The run's folders, from the tool result that launched the workflow in the background.
    static func runHandles(_ toolUseResult: Any?) -> RunHandles? {
        guard let result = toolUseResult as? [String: Any], result["taskType"] as? String == taskType else { return nil }
        let handles = RunHandles(runID: text(result["runId"]), transcriptDirectory: text(result["transcriptDir"]),
                                 scriptPath: text(result["scriptPath"]))
        return handles == RunHandles() ? nil : handles
    }

    static func hasSnapshot(_ message: [String: Any]) -> Bool {
        (message["workflow_progress"] as? [Any])?.isEmpty == false
    }

    /// `previous` with `message`'s snapshot merged in; nil without any sign of a workflow, as
    /// progress frames don't repeat `task_type` and ordinary agents report usage too.
    static func merge(_ previous: ClaudeWorkflowProgress?, name: String? = nil, runHandles: RunHandles? = nil,
                      message: [String: Any]) -> ClaudeWorkflowProgress? {
        var phases: [Phase] = []
        var agents: [Agent] = []
        for entry in (message["workflow_progress"] as? [Any] ?? []).prefix(maxAgents + maxPhases) {
            guard let entry = entry as? [String: Any] else { continue }
            switch entry["type"] as? String {
            case "workflow_phase":
                if let index = count(entry["index"]), let title = text(entry["title"]) { phases.append(Phase(index: index, title: title)) }
            case "workflow_agent":
                if let agent = parseAgent(entry) { agents.append(agent) }
            default: continue
            }
        }
        guard previous != nil || name != nil || runHandles != nil || !phases.isEmpty || !agents.isEmpty else { return nil }
        var merged = previous ?? ClaudeWorkflowProgress()
        merged.name = name ?? merged.name
        if let runHandles {
            var handles = merged.runHandles ?? RunHandles()
            handles.runID = runHandles.runID ?? handles.runID
            handles.transcriptDirectory = runHandles.transcriptDirectory ?? handles.transcriptDirectory
            handles.scriptPath = runHandles.scriptPath ?? handles.scriptPath
            merged.runHandles = handles
        }
        for phase in phases {
            if let index = merged.phases.firstIndex(where: { $0.index == phase.index }) { merged.phases[index] = phase }
            else if merged.phases.count < maxPhases { merged.phases.append(phase) }
        }
        for agent in agents {
            guard let index = merged.agents.firstIndex(where: { $0.index == agent.index }) else {
                if merged.agents.count < maxAgents { merged.agents.append(agent) }
                continue
            }
            let prior = merged.agents[index]
            let attempt = agent.attempt ?? prior.attempt ?? 1
            let priorAttempt = prior.attempt ?? 1
            if attempt < priorAttempt { continue }
            let restarted = attempt > priorAttempt
            let finished = prior.state == .completed || prior.state == .failed
            let regressed = !restarted && ((finished && agent.state != prior.state) || (prior.state == .running && agent.state == .queued))
            if regressed { continue }
            var next = restarted ? Agent(index: agent.index, label: agent.label, state: agent.state,
                                         phaseIndex: prior.phaseIndex, phaseTitle: prior.phaseTitle) : prior
            next.label = agent.label
            next.state = agent.state
            next.agentID = agent.agentID ?? next.agentID
            next.phaseIndex = agent.phaseIndex ?? next.phaseIndex
            next.phaseTitle = agent.phaseTitle ?? next.phaseTitle
            next.model = agent.model ?? next.model
            next.attempt = agent.attempt ?? next.attempt
            next.totalTokens = agent.totalTokens ?? next.totalTokens
            next.toolCalls = agent.toolCalls ?? next.toolCalls
            next.prompt = agent.prompt ?? next.prompt
            next.result = agent.result ?? next.result
            merged.agents[index] = next
        }
        merged.phases.sort { $0.index < $1.index }
        merged.agents.sort { $0.index < $1.index }
        let usage = message["usage"] as? [String: Any]
        merged.totalTokens = count(usage?["total_tokens"]) ?? merged.totalTokens
        merged.toolCalls = count(usage?["tool_uses"]) ?? merged.toolCalls
        merged.durationMs = count(usage?["duration_ms"]) ?? merged.durationMs
        return merged
    }

    /// A one-line summary for the workflow's subagent row, such as `Review: 2 of 5 agents done`.
    var activity: String? {
        guard !agents.isEmpty else { return nil }
        let done = agents.filter { $0.state == .completed || $0.state == .failed }.count
        let phase = agents.last(where: { $0.state == .running })?.phaseTitle ?? phases.last?.title
        return (phase.map { $0 + ": " } ?? "") + "\(done) of \(agents.count) agents done"
    }

    /// Each member as a step of the workflow's subagent.
    func steps(toolUseID: String) -> [AgentChatItem] {
        agents.map { agent in
            let status: AgentToolActivity.Status
            switch agent.state {
            case .queued, .running: status = .running
            case .completed: status = .completed
            case .failed: status = .failed
            }
            var activity = AgentToolActivity(name: "Agent", category: AgentToolActivity.category(for: "Agent"), status: status, startedAt: nil)
            activity.input = agent.prompt
            activity.output = agent.result
            var detail: [String] = []
            if let phase = agent.phaseTitle { detail.append("Phase: " + phase) }
            if agent.state == .queued { detail.append("Queued") }
            if let model = agent.model { detail.append("Model: " + model) }
            if let attempt = agent.attempt, attempt > 1 { detail.append("Attempt \(attempt)") }
            if let tokens = agent.totalTokens { detail.append("\(tokens) tokens") }
            if let result = agent.result { detail.append(result) }
            return AgentChatItem(id: "\(toolUseID):workflow-agent:\(agent.index)", kind: .tool, text: agent.label,
                                 detail: detail.isEmpty ? nil : detail.joined(separator: "\n"),
                                 isComplete: agent.state == .completed || agent.state == .failed, tool: activity)
        }
    }

    private static func parseAgent(_ entry: [String: Any]) -> Agent? {
        guard let index = count(entry["index"]), let label = text(entry["label"]) else { return nil }
        let reported = entry["state"] as? String ?? ""
        let started = count(entry["startedAt"]) != nil
        let state: Agent.State
        switch reported {
        // Claude marks members `start` when scheduled; they run once a slot sets `startedAt`.
        case "start": state = started ? .running : .queued
        case "queued": state = .queued
        case "done": state = .completed
        case "error": state = .failed
        default: state = .running
        }
        return Agent(index: index, label: label, state: state, agentID: text(entry["agentId"]), phaseIndex: count(entry["phaseIndex"]),
                     phaseTitle: text(entry["phaseTitle"]), model: text(entry["model"]), attempt: count(entry["attempt"]),
                     totalTokens: count(entry["tokens"]), toolCalls: count(entry["toolCalls"]),
                     prompt: preview(entry["promptPreview"]), result: preview(entry["resultPreview"]))
    }

    private static func count(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double >= 0, double <= 9_007_199_254_740_991, double.rounded() == double else { return nil }
        return Int(double)
    }

    private static func text(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return String(text.prefix(1024))
    }

    private static func preview(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return String(text.prefix(4000))
    }
}
