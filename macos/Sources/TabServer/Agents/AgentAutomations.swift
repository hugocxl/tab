import Foundation
import TabCore
import TabProtocol

/// Prompts the server sends to a new agent on a schedule, kept in
/// `automations.json`. A timer on the wall clock wakes for the next one, so
/// Mac sleep never pushes a run hours late; a run missed while the server was
/// stopped is skipped, not made up.
final class AgentAutomations: @unchecked Sendable {
    private let url: URL
    private let queue = DispatchQueue(label: "tab.automations")
    private let calendar: Calendar
    private let now: @Sendable () -> Date
    private var automations: [AgentAutomation] = []
    private var timer: DispatchSourceTimer?
    /// Starts a run: a new agent conversation with the automation's prompt. Returns it.
    var start: (@Sendable (AgentAutomation) throws -> SessionId)?

    init(url: URL, calendar: Calendar = .current, now: @escaping @Sendable () -> Date = { Date() }) {
        self.url = url
        self.calendar = calendar
        self.now = now
        if let data = try? Data(contentsOf: url) {
            do {
                automations = try JSONDecoder().decode([AgentAutomation].self, from: data)
                    .filter { (try? $0.validate()) != nil }
            } catch {
                ServerLog.error("automations.json has invalid contents: \(error)")
            }
        }
        queue.sync { schedule() }
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
    }

    func handle(_ request: AgentAutomationRequest) throws -> AgentAutomationReply {
        try request.validate()
        if case .run(let id) = request {
            guard let automation = queue.sync(execute: { automations.first { $0.id == id } }) else {
                throw ServiceError(.badRequest, "No automation \(id)")
            }
            return .started(try run(automation))
        }
        return .automations(try queue.sync { () throws -> [AgentAutomation] in
            var next = automations
            switch request {
            case .list, .run: break
            case .add(var automation):
                automation.lastRun = nil
                automation.lastSession = nil
                automation.nextRun = nil
                if let index = next.firstIndex(where: { $0.id == automation.id }) {
                    next[index] = automation
                } else {
                    guard next.count < AgentAutomation.maxCount else {
                        throw ServiceError(.badRequest, "At most \(AgentAutomation.maxCount) automations")
                    }
                    next.append(automation)
                }
            case .remove(let id):
                guard next.contains(where: { $0.id == id }) else { throw ServiceError(.badRequest, "No automation \(id)") }
                next.removeAll { $0.id == id }
            case .setEnabled(let id, let enabled):
                guard let index = next.firstIndex(where: { $0.id == id }) else { throw ServiceError(.badRequest, "No automation \(id)") }
                next[index].enabled = enabled
            }
            if next != automations {
                try save(next)
                automations = next
                schedule()
            }
            return listed()
        })
    }

    /// Every automation with when it runs next.
    private func listed() -> [AgentAutomation] {
        let date = now()
        return automations.map { automation in
            var automation = automation
            automation.nextRun = automation.enabled ? automation.schedule.next(after: date, calendar: calendar) : nil
            return automation
        }
    }

    /// Call on `queue`. Arms the timer for the soonest enabled automation.
    private func schedule() {
        timer?.cancel()
        timer = nil
        let date = now()
        guard let soonest = automations.filter(\.enabled).compactMap({ $0.schedule.next(after: date, calendar: calendar) }).min() else {
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(wallDeadline: .now() + max(0, soonest.timeIntervalSince(date)) + 0.5)
        timer.setEventHandler { [weak self] in self?.fire(since: date) }
        self.timer = timer
        timer.resume()
    }

    /// Call on `queue`. Runs every enabled automation due since `since`, then re-arms.
    private func fire(since: Date) {
        let date = now()
        let due = automations.filter { automation in
            guard automation.enabled, let next = automation.schedule.next(after: since, calendar: calendar) else { return false }
            return next <= date
        }
        for automation in due {
            DispatchQueue.global(qos: .utility).async { [self] in
                do {
                    _ = try run(automation)
                } catch {
                    ServerLog.error("automation \(automation.name) didn't start: \(error)")
                }
            }
        }
        schedule()
    }

    private func run(_ automation: AgentAutomation) throws -> SessionId {
        guard let start else { throw ServiceError(.unsupported, "Automations can't start agents on this server") }
        let session = try start(automation)
        queue.sync {
            guard let index = automations.firstIndex(where: { $0.id == automation.id }) else { return }
            automations[index].lastRun = now()
            automations[index].lastSession = session
            try? save(automations)
        }
        return session
    }

    private func save(_ automations: [AgentAutomation]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try AtomicFile.write(try encoder.encode(automations), to: url)
        } catch {
            throw ServiceError(.persistenceFailed, "Couldn't save the automations: \(error.localizedDescription)")
        }
    }
}
