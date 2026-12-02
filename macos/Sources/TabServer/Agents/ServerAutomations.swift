import Foundation
import TabCore
import TabProtocol

extension Server {
    /// Starts one run of `automation`: a new agent conversation in its project,
    /// shown as a pane beside the project's others (or a new tab in Home), with
    /// the automation's prompt sent.
    func startAutomation(_ automation: AgentAutomation) throws -> SessionId {
        let project = try catalog.project(automation.project)
        guard project.directory.isDirectory else { throw ServiceError(.badPath, "\(project.name)'s folder is unavailable") }
        let session = SessionId()
        let agents = self.agents
        try Self.wait {
            _ = try await agents.handle(.create(session: session, project: project.id, provider: automation.provider))
        }
        let pane = Pane(title: automation.name, content: .agent(session: session, provider: automation.provider))
        let existing = tabs.snapshot().projects.first { $0.project == project.id }?.tabs.first
        let mutation: TabMutation
        if !project.home, let existing, let anchor = existing.layout.leaves.last {
            mutation = .insertPane(pane, anchor: anchor, edge: .right)
        } else {
            mutation = .createTab(project: project.id, tab: Tab(pane: pane), after: nil)
        }
        _ = try mutateTabs(TabIntent(mutation: mutation))
        let prompt = automation.prompt
        try Self.wait {
            _ = try await agents.handle(.send(session: session, text: prompt, model: nil))
        }
        ServerLog.info("automation \(automation.name) started \(session)")
        return session
    }

    /// Runs `body` to the end from a thread that may block.
    static func wait(_ body: @escaping @Sendable () async throws -> Void) throws {
        let done = DispatchSemaphore(value: 0)
        let result = LockedBox<Result<Void, Error>>(.success(()))
        Task {
            do { try await body() } catch { result.set(.failure(error)) }
            done.signal()
        }
        done.wait()
        try result.get().get()
    }
}

/// A value shared across threads under a lock.
final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func set(_ value: Value) { lock.withLock { self.value = value } }
    func get() -> Value { lock.withLock { value } }
}
