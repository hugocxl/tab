import Foundation
import TabProtocol

/// The answers a push notification offers without opening the app. The Mac
/// names the category in its payload; the app registers what each offers.
public enum NotificationAnswer: Equatable, Sendable {
    /// The notification itself, tapped: its pane opens.
    case open
    case allow
    case deny
    case reply(String)

    /// An agent waiting for an approval: Allow and Deny.
    public static let approvalCategory = "agent.approval"
    /// An agent that finished or failed: Reply.
    public static let finishedCategory = "agent.finished"

    public static let allowAction = "agent.allow"
    public static let denyAction = "agent.deny"
    public static let replyAction = "agent.reply"

    /// What the person chose; nil for a dismissal, which answers nothing.
    public init?(action: String, text: String?, defaultAction: String, dismissAction: String) {
        switch action {
        case Self.allowAction: self = .allow
        case Self.denyAction: self = .deny
        case Self.replyAction:
            let text = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty else { return nil }
            self = .reply(text)
        case defaultAction: self = .open
        case dismissAction: return nil
        default: self = .open
        }
    }
}

extension PendingOpen {
    /// The activity event a push names, marked read once it is answered.
    public static func event(in userInfo: [AnyHashable: Any]) -> UInt64? {
        (userInfo["event"] as? String).flatMap(UInt64.init)
    }

    /// The approval request a push names, so Allow and Deny answer only that one.
    public static func request(in userInfo: [AnyHashable: Any]) -> String? {
        (userInfo["request"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
}

extension AppModel {
    /// Answers a notification's agent from outside its pane; nil when the
    /// answer went through, else what went wrong.
    public func answer(_ answer: NotificationAnswer, to target: PendingOpen, event: UInt64?) async -> String? {
        guard let server = server(target.server) else { return "That Mac is no longer paired." }
        do {
            switch answer {
            case .open: pendingOpen = target
            case .allow: try await server.answerApproval(session: target.session, requestId: target.request, allow: true, event: event)
            case .deny: try await server.answerApproval(session: target.session, requestId: target.request, allow: false, event: event)
            case .reply(let text): try await server.reply(session: target.session, text: text, event: event)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
