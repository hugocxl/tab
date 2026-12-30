import Foundation
import TabCommon
import TabProtocol

/// Which threads the Threads list shows, as the desktop's Threads panel filters them.
public enum ProjectThreadFilter: String, CaseIterable, Sendable {
    case all, active, needsYou, archived

    public var title: String {
        switch self {
        case .all: "All"
        case .active: "Active"
        case .needsYou: "Needs You"
        case .archived: "Archived"
        }
    }

    /// Whether `thread` belongs under this filter.
    public func includes(_ thread: ProjectThread) -> Bool {
        switch self {
        case .all: !thread.archived
        case .active: !thread.archived && ProjectThreadPresentation.running(thread)
        case .needsYou: !thread.archived && ProjectThreadPresentation.needsYou(thread)
        case .archived: thread.archived
        }
    }
}

/// A thread row's status mark, as the desktop's Threads panel draws it.
public enum ProjectThreadMark: Hashable, Sendable {
    case none, working, attention, failed, done
}

/// What a thread row shows and which actions it offers, kept apart from the
/// views so it can be tested. The rules are the desktop Threads panel's.
public enum ProjectThreadPresentation {
    /// The threads matching `filter` whose title, note, model, group, profile, route
    /// or lane contains `query`, in order.
    public static func filter(_ threads: [ProjectThread], filter: ProjectThreadFilter, query: String) -> [ProjectThread] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return threads.filter { thread in
            guard filter.includes(thread) else { return false }
            guard !query.isEmpty else { return true }
            let lanes = thread.lanes.flatMap { [$0.name, $0.branch] }
            return ([thread.title, thread.note, thread.model, thread.modelTitle, thread.latest, thread.group, thread.profile?.rawValue, thread.routingReason] + lanes)
                .contains { $0?.localizedCaseInsensitiveContains(query) == true }
        }
    }

    /// Whether the thread's agent is at work or waits on the person.
    public static func running(_ thread: ProjectThread) -> Bool {
        thread.status == .working || thread.status == .waiting || thread.phase != nil
    }

    /// Whether the thread waits on the person: a question, an approval or a failure.
    /// A finished reply nobody read doesn't count; it shows as done.
    public static func needsYou(_ thread: ProjectThread) -> Bool {
        thread.status == .waiting || thread.status == .failed
            || thread.attention == .needsApproval || thread.attention == .needsInput || thread.attention == .failed
    }

    public static func mark(_ thread: ProjectThread) -> ProjectThreadMark {
        if thread.status == .failed || thread.attention == .failed { return .failed }
        if thread.status == .working || thread.phase == .checking || thread.phase == .merging { return .working }
        if thread.phase == .queued { return .none }
        if thread.status == .waiting || thread.attention == .needsApproval || thread.attention == .needsInput { return .attention }
        if thread.status == .idle && thread.turnCount > 0 { return .done }
        return .none
    }

    /// The lane's branch and the repositories it spans, such as "invoice-export in api, web";
    /// nil for a thread in the project's folder.
    public static func lane(_ thread: ProjectThread, repositoryName: (RepositoryId) -> String?) -> String? {
        guard let first = thread.lanes.first else { return nil }
        let names = thread.lanes.map { repositoryName($0.repository) ?? $0.name }
        return "\(first.branch ?? first.name) in \(names.joined(separator: ", "))"
    }

    /// Whether the thread has work on a branch the project can merge, while its agent rests.
    public static func mergeable(_ thread: ProjectThread) -> Bool {
        !running(thread) && thread.lanes.contains { $0.branch != nil && $0.base != nil }
    }

    /// Whether the project made worktrees for the thread that it can remove, while its agent rests.
    public static func cleanable(_ thread: ProjectThread) -> Bool {
        !running(thread) && thread.lanes.contains(where: \.owned)
    }

    /// What merging did, in one sentence, and whether nothing merged.
    public static func mergeSummary(_ outcomes: [ProjectMergeOutcome]) -> (text: String, failed: Bool) {
        if let conflict = outcomes.first(where: { $0.result == .conflicts }) {
            let files = conflict.files.prefix(3).joined(separator: ", ") + (conflict.files.count > 3 ? "…" : "")
            return ("Nothing merged: \(conflict.name) conflicts in \(files).", true)
        }
        if let blocked = outcomes.first(where: { $0.result == .blocked }) {
            return ("Nothing merged: \(blocked.message ?? "\(blocked.name) can't merge").", true)
        }
        let merged = outcomes.filter { $0.result == .merged }
        guard !merged.isEmpty else { return ("Everything in the lane is already merged.", false) }
        let into = merged.map { "\($0.name) into \($0.base ?? "its base")" }.joined(separator: ", ")
        return ("Merged \(into).", false)
    }

    /// The muted line under the title: why it waits, else its note, else its profile,
    /// model, group and age.
    public static func detail(_ thread: ProjectThread, now: Date = Date()) -> String {
        switch thread.attention {
        case .needsApproval?: return "Waiting for approval"
        case .needsInput?: return "Waiting for answer"
        case .failed?: return "Failed"
        default: break
        }
        if thread.status == .failed { return "Failed" }
        if thread.status == .waiting { return "Waiting for you" }
        switch thread.phase {
        case .queued?: return ["Queued", thread.latest].compactMap(\.self).joined(separator: " · ")
        case .checking?: return "Checking its work"
        case .merging?: return "Merging its lane"
        case nil: break
        }
        if thread.status == .working, let since = thread.stalledSince {
            return "No activity since \(since.formatted(date: .omitted, time: .shortened))"
        }
        if let note = thread.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty { return note }
        if thread.status == .working, let latest = thread.latest { return latest }
        let parts = [thread.profile?.title, thread.modelTitle, thread.group.map { "#\($0)" },
                     (thread.updatedAt ?? thread.createdAt).map { relative($0, now: now) }]
        let line = parts.compactMap(\.self).joined(separator: " · ")
        return line.isEmpty ? (thread.status == .working ? "Working" : "Not started") : line
    }

    /// `just now`, `5 min. ago`.
    public static func relative(_ date: Date, now: Date = Date()) -> String {
        if now.timeIntervalSince(date) < 60 { return "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
    }

    public static func count(_ count: Int) -> String {
        count == 1 ? "1 thread" : "\(count) threads"
    }

    /// A thread's title, or what an untitled one reads.
    public static func title(_ thread: ProjectThread) -> String {
        let title = thread.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "Untitled thread" : title
    }

    /// A short title from a task's first line.
    public static func title(from prompt: String) -> String {
        let line = prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? prompt
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 60 ? String(trimmed.prefix(59)) + "…" : trimmed
    }
}

/// What a lane's review says about one repository.
public enum ProjectLanePresentation {
    /// `3 ahead · 1 behind · 4 files changed · 2 uncommitted`, or that it is merged or gone.
    public static func summary(_ status: ProjectLaneStatus) -> String {
        guard status.exists else { return "Worktree removed" }
        var parts: [String] = []
        if status.merged { parts.append("Merged") }
        if status.ahead > 0 { parts.append("\(status.ahead) ahead") }
        if status.behind > 0 { parts.append("\(status.behind) behind") }
        if status.changedFiles > 0 { parts.append(status.changedFiles == 1 ? "1 file changed" : "\(status.changedFiles) files changed") }
        if status.uncommitted > 0 { parts.append("\(status.uncommitted) uncommitted") }
        if status.baseBehind > 0 { parts.append("base \(status.baseBehind) behind its remote") }
        return parts.isEmpty ? "No changes" : parts.joined(separator: " · ")
    }

    /// `feature → main`, the lane's branch and the base it merges into.
    public static func branches(branch: String?, base: String?) -> String? {
        switch (branch, base) {
        case let (branch?, base?): "\(branch) → \(base)"
        case let (branch?, nil): branch
        case let (nil, base?): "on \(base)"
        case (nil, nil): nil
        }
    }
}

/// One file of a lane's diff.
public struct LaneDiffFile: Hashable, Sendable {
    /// The file's path in the repository, as git names it.
    public var path: String
    public var diff: GitDiff

    /// `diff` split at each `diff --git` header into its files, each parsed into rows.
    /// Text before the first header, as a diff without headers has, reads as one file.
    public static func files(_ diff: String) -> [LaneDiffFile] {
        var chunks: [(path: String, lines: [Substring])] = []
        for line in UnifiedDiff.lines(diff) {
            if line.hasPrefix("diff --git ") {
                chunks.append((path(header: line), [line]))
            } else if chunks.isEmpty {
                if line.isEmpty { continue }
                chunks.append(("", [line]))
            } else {
                chunks[chunks.count - 1].lines.append(line)
            }
        }
        return chunks.map { chunk in
            LaneDiffFile(path: chunk.path, diff: UnifiedDiff.parse(chunk.lines.joined(separator: "\n")))
        }
    }

    /// `b/src/app.swift` of `diff --git a/src/app.swift b/src/app.swift`, without its prefix.
    static func path(header: Substring) -> String {
        if let range = header.range(of: " b/", options: .backwards) { return String(header[range.upperBound...]) }
        return String(header.dropFirst("diff --git ".count))
    }
}

/// A project tab's panes: the coordinator's, and the thread shown beside it.
public struct ProjectPanes: Equatable, Sendable {
    public var coordinator: PaneId?
    /// The thread panes beside the coordinator; at most one by design.
    public var threads: [PaneId]

    /// The pane showing the coordinator's conversation, else the first agent pane, as on the desktop.
    public init(_ tab: Tab, coordinator session: SessionId?) {
        let panes = tab.panes
        let matched = session.flatMap { session in panes.first { $0.content.agentSession == session } }
        let coordinator = (matched ?? panes.first { $0.content.agentSession != nil })?.id
        self.coordinator = coordinator
        threads = panes.map(\.id).filter { $0 != coordinator }
    }
}

/// The icons a project can have, as the desktop offers them; the first is the default.
public enum ProjectIconCatalog {
    public static let choices: [(icon: AppIcon, label: String)] = [
        (.layers, "Layers"), (.sparkles, "Sparkles"), (.brain, "Brain"), (.lightbulb, "Light bulb"), (.star, "Star"),
        (.globe, "Globe"), (.code, "Code"), (.cpu, "Chip"), (.database, "Database"), (.listTodo, "To-do list"),
        (.folder, "Folder"), (.terminal, "Terminal"),
    ]

    /// The icon `name` stands for; layers when it names none of the choices.
    public static func icon(for name: String?) -> AppIcon {
        guard let name, let icon = AppIcon(rawValue: name), choices.contains(where: { $0.icon == icon }) else { return .layers }
        return icon
    }
}

/// Which agents a model choice is for.
public enum ProjectAgentRole: Sendable {
    case coordinator, threads
}

/// One provider the server runs, by its ID and kind.
public struct ProjectProviderChoice: Hashable, Sendable {
    public let id: String
    public let kind: AgentChatProvider
    public let title: String

    public init(id: String, kind: AgentChatProvider, title: String) {
        self.id = id
        self.kind = kind
        self.title = title
    }
}

/// The rules behind a project's model choices, as the desktop's Settings panel has them.
public enum ProjectModelRules {
    /// The enabled providers, in the server's order.
    public static func providers(_ state: AgentProvidersState?) -> [ProjectProviderChoice] {
        (state?.settings.providers ?? []).filter(\.enabled).map {
            ProjectProviderChoice(id: $0.id, kind: $0.kind, title: $0.title)
        }
    }

    /// The choice a provider and provider ID stand for: the matching ID, else the first of the kind.
    public static func selected(_ choices: [ProjectProviderChoice], kind: AgentChatProvider?, id: String?) -> ProjectProviderChoice? {
        guard let kind else { return nil }
        if let id, let match = choices.first(where: { $0.id == id }) { return match }
        return choices.first { $0.kind == kind }
    }

    /// The efforts to offer: the chosen model's, else the provider's default model's.
    public static func efforts(_ models: [AgentModelDescriptor], model: String?) -> [AgentReasoningEffort] {
        let descriptor = model.flatMap { id in models.first { $0.id == id } } ?? models.first(where: \.isDefault)
        return descriptor?.reasoningEfforts ?? []
    }

    /// The change that picks `choice` for `role`, or clears the provider back to the default with nil.
    public static func providerUpdate(_ project: ProjectId, role: ProjectAgentRole, choice: ProjectProviderChoice?) -> ProjectUpdate {
        switch (role, choice) {
        case (.coordinator, let choice?):
            ProjectUpdate(project: project, coordinatorProvider: choice.kind, coordinatorProviderID: choice.id, clearCoordinatorModel: true)
        case (.coordinator, nil):
            ProjectUpdate(project: project, clearCoordinatorProvider: true)
        case (.threads, let choice?):
            ProjectUpdate(project: project, threadProvider: choice.kind, threadProviderID: choice.id, clearThreadModel: true)
        case (.threads, nil):
            ProjectUpdate(project: project, clearThreadProvider: true)
        }
    }

    /// The change that picks `model`, or returns to the default with nil.
    public static func modelUpdate(_ project: ProjectId, role: ProjectAgentRole, model: String?) -> ProjectUpdate {
        switch (role, model) {
        case (.coordinator, let model?): ProjectUpdate(project: project, coordinatorModel: model)
        case (.coordinator, nil): ProjectUpdate(project: project, clearCoordinatorModel: true)
        case (.threads, let model?): ProjectUpdate(project: project, threadModel: model)
        case (.threads, nil): ProjectUpdate(project: project, clearThreadModel: true)
        }
    }

    /// The changes that pick `effort` with `model`. Returning to the default effort clears both
    /// and then sets the model again, since the protocol clears them together.
    public static func effortUpdates(_ project: ProjectId, role: ProjectAgentRole, model: String?,
                                     effort: AgentReasoningEffort?) -> [ProjectUpdate] {
        if let effort {
            switch role {
            case .coordinator: return [ProjectUpdate(project: project, coordinatorEffort: effort)]
            case .threads: return [ProjectUpdate(project: project, threadEffort: effort)]
            }
        }
        var updates = [modelUpdate(project, role: role, model: nil)]
        if let model { updates.append(modelUpdate(project, role: role, model: model)) }
        return updates
    }
}

/// What the New Thread sheet holds, turned into a request by `request(project:)`.
public struct ProjectThreadDraft: Equatable, Sendable {
    /// Which agent the thread runs: the project's routing, a profile of it, or one provider.
    public enum Route: Hashable, Sendable {
        case projectDefault
        case profile(ProjectModelProfile)
        case provider(ProjectProviderChoice)
    }

    public var title = ""
    public var prompt = ""
    public var route: Route = .projectDefault
    /// The linked repository the thread works in; nil for the project's folder.
    public var repository: RepositoryId?
    /// The branch of a new worktree lane in `repository`; empty to work in it as it is.
    public var branch = ""
    public var reportToCoordinator = false

    public init() {}

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The branch typed, when it applies.
    public var lane: String? {
        guard repository != nil else { return nil }
        let branch = Self.trimmed(branch)
        return branch.isEmpty ? nil : branch
    }

    /// Whether the branch typed is one Git takes; true without one.
    public var branchIsValid: Bool {
        guard let lane else { return true }
        return (try? ProjectLane.validateBranch(lane)) != nil
    }

    /// A task, and a branch Git would take when one is typed.
    public var canStart: Bool { !Self.trimmed(prompt).isEmpty && branchIsValid }

    /// Whether anything was typed, so closing the sheet asks first.
    public var hasText: Bool { !Self.trimmed(prompt).isEmpty || !Self.trimmed(title).isEmpty || !Self.trimmed(branch).isEmpty }

    public func request(project: ProjectId) throws(ErrorCode) -> ProjectThreadCreate {
        let title = Self.trimmed(title)
        let prompt = Self.trimmed(prompt)
        var request = ProjectThreadCreate(project: project, title: title.isEmpty ? nil : title, prompt: prompt)
        switch route {
        case .projectDefault: break
        case .profile(let profile): request.profile = profile
        case .provider(let choice):
            request.provider = choice.kind
            request.providerID = choice.id
        }
        if let repository {
            request.repositories = [repository]
            request.worktree = lane
        }
        request.reportToCoordinator = reportToCoordinator
        try request.validate()
        return request
    }
}
