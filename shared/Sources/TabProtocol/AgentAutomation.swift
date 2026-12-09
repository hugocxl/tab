import Foundation

/// When an automation runs, in the server's time zone.
public struct AgentSchedule: Codable, Hashable, Sendable {
    public enum Frequency: String, Codable, Hashable, Sendable, CaseIterable {
        /// Every hour at `minute`.
        case hourly
        case daily
        /// Monday to Friday.
        case weekdays
        /// On `weekday`.
        case weekly
    }

    public var frequency: Frequency
    public var hour: Int
    public var minute: Int
    /// 1 is Sunday through 7, Saturday, as `Calendar` counts; only weekly schedules have it.
    public var weekday: Int?

    public init(frequency: Frequency, hour: Int = 0, minute: Int = 0, weekday: Int? = nil) {
        self.frequency = frequency
        self.hour = hour
        self.minute = minute
        self.weekday = weekday
    }

    public func validate() throws(ErrorCode) {
        guard (0...23).contains(hour), (0...59).contains(minute) else { throw .badRequest }
        switch frequency {
        case .weekly: guard let weekday, (1...7).contains(weekday) else { throw .badRequest }
        default: guard weekday == nil else { throw .badRequest }
        }
    }

    /// The first time after `date` this schedule runs.
    public func next(after date: Date, calendar: Calendar = .current) -> Date? {
        func next(_ components: DateComponents) -> Date? {
            calendar.nextDate(after: date, matching: components, matchingPolicy: .nextTime)
        }
        switch frequency {
        case .hourly: return next(DateComponents(minute: minute, second: 0))
        case .daily: return next(DateComponents(hour: hour, minute: minute, second: 0))
        case .weekly: return next(DateComponents(hour: hour, minute: minute, second: 0, weekday: weekday))
        case .weekdays:
            return (2...6).compactMap { next(DateComponents(hour: hour, minute: minute, second: 0, weekday: $0)) }.min()
        }
    }

    /// Such as "weekdays at 09:00".
    public var summary: String {
        let time = String(format: "%02d:%02d", hour, minute)
        switch frequency {
        case .hourly: return "hourly at :\(String(format: "%02d", minute))"
        case .daily: return "daily at \(time)"
        case .weekdays: return "weekdays at \(time)"
        case .weekly:
            let names = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
            return "\(weekday.map { names[($0 - 1) % 7] } ?? "weekly") at \(time)"
        }
    }
}

/// A prompt the server sends to a new agent in a repository on a schedule.
public struct AgentAutomation: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var repository: RepositoryId
    public var prompt: String
    public var provider: AgentChatProvider
    public var schedule: AgentSchedule
    public var enabled: Bool
    /// When it last started, and the conversation it started.
    public var lastRun: Date?
    public var lastSession: SessionId?
    /// When it runs next; the server fills it in.
    public var nextRun: Date?

    public init(id: String, name: String, repository: RepositoryId, prompt: String, provider: AgentChatProvider,
                schedule: AgentSchedule, enabled: Bool = true) {
        self.id = id
        self.name = name
        self.repository = repository
        self.prompt = prompt
        self.provider = provider
        self.schedule = schedule
        self.enabled = enabled
    }

    public static let maxCount = 64
    public static let maxPromptBytes = 64 * 1024

    public func validate() throws(ErrorCode) {
        guard !id.isEmpty, id.utf8.count <= 64, !name.trimmingCharacters(in: .whitespaces).isEmpty, name.utf8.count <= 256,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, prompt.utf8.count <= Self.maxPromptBytes else {
            throw .badRequest
        }
        try schedule.validate()
    }

    /// The wire keeps the names this field was first sent with.
    private enum CodingKeys: String, CodingKey {
        case id, name, repository = "project", prompt, provider, schedule, enabled, lastRun, lastSession, nextRun
    }
}

/// Lists and changes the server's automations. Servers without `Feature.automations`
/// reply `unsupported`.
public enum AgentAutomationRequest: Codable, Hashable, Sendable {
    case list
    case add(AgentAutomation)
    case remove(id: String)
    case setEnabled(id: String, enabled: Bool)
    /// Runs it now, whatever its schedule; replies `started`.
    case run(id: String)

    public func validate() throws(ErrorCode) {
        switch self {
        case .list: break
        case .add(let automation): try automation.validate()
        case .remove(let id), .setEnabled(let id, _), .run(let id):
            guard !id.isEmpty, id.utf8.count <= 64 else { throw .badRequest }
        }
    }
}

public enum AgentAutomationReply: Codable, Hashable, Sendable {
    case automations([AgentAutomation])
    /// The agent conversation a run started.
    case started(SessionId)
}
