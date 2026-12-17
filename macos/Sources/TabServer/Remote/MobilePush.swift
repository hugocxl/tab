import CryptoKit
import Foundation
import TabCore
import TabProtocol

/// How the server reaches Apple's push service, from `push.json` in the
/// profile folder: directly with an APNs auth key (`keyId`, `teamId`,
/// `keyPath`), or through a relay that holds one (`relayURL`, optional
/// `relayToken`). Without the file, phones get no pushes.
struct PushCredentials: Codable, Equatable, Sendable {
    var keyId: String?
    var teamId: String?
    /// The `.p8` APNs auth key; `~` expands.
    var keyPath: String?
    var relayURL: URL?
    var relayToken: String?

    static func load(_ url: URL) -> PushCredentials? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let credentials = try? JSONDecoder().decode(PushCredentials.self, from: data) else {
            ServerLog.error("push.json has invalid contents; phones get no push notifications")
            return nil
        }
        return credentials
    }

    /// The transport these credentials describe, if they describe one.
    func transport() -> PushTransport? {
        if let relayURL { return RelayPushTransport(url: relayURL, token: relayToken) }
        guard let keyId, let teamId, let keyPath else { return nil }
        let path = TabDirs.expandHome(keyPath)
        guard let pem = try? String(contentsOfFile: path, encoding: .utf8),
              let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) else {
            ServerLog.error("push.json names an APNs key that can't be read: \(path)")
            return nil
        }
        return APNsPushTransport(keyId: keyId, teamId: teamId, key: key)
    }
}

/// What a push notification says, and which pane a tap opens.
struct PushMessage: Hashable, Sendable {
    var title: String
    var subtitle: String?
    var body: String
    var server: ServerId
    var session: SessionId
    var event: UInt64
    /// The phone's notification category, which offers its actions: Allow and
    /// Deny on `agent.approval`, Reply on `agent.finished`.
    var category: String?
    /// The approval an `agent.approval` push asks about, so the phone's Allow answers
    /// that request only and never one that arrived after it.
    var request: String?

    /// The APNs payload: an alert grouped and replaced per session, with the
    /// pane a tap opens.
    func payload() -> [String: Any] {
        var alert: [String: Any] = ["title": title, "body": body]
        if let subtitle { alert["subtitle"] = subtitle }
        var aps: [String: Any] = ["alert": alert, "sound": "default", "thread-id": session.description]
        if let category { aps["category"] = category }
        var payload: [String: Any] = [
            "aps": aps,
            "server": server.description,
            "session": session.description,
            "event": String(event),
        ]
        if let request, !request.isEmpty { payload["request"] = request }
        return payload
    }
}

enum PushOutcome: Equatable, Sendable {
    case delivered
    /// APNs no longer accepts the token: the app was removed or the token changed.
    case invalidToken
    case failed(String)
}

protocol PushTransport: Sendable {
    func send(_ message: PushMessage, to registration: PushRegistration) async -> PushOutcome
}

/// Sends straight to APNs over HTTP/2 with a token signed by the APNs auth key.
final class APNsPushTransport: PushTransport, @unchecked Sendable {
    private let keyId: String
    private let teamId: String
    private let key: P256.Signing.PrivateKey
    private let session: URLSession
    private let lock = NSLock()
    private var cached: (token: String, issued: Date)?
    /// APNs refuses tokens older than an hour and throttles ones renewed more
    /// often than every 20 minutes.
    static let tokenLifetime: TimeInterval = 40 * 60

    init(keyId: String, teamId: String, key: P256.Signing.PrivateKey, session: URLSession = .shared) {
        self.keyId = keyId
        self.teamId = teamId
        self.key = key
        self.session = session
    }

    func send(_ message: PushMessage, to registration: PushRegistration) async -> PushOutcome {
        let host = registration.sandbox ? "api.sandbox.push.apple.com" : "api.push.apple.com"
        guard let url = URL(string: "https://\(host)/3/device/\(registration.token.hexString)"),
              let body = try? JSONSerialization.data(withJSONObject: message.payload()) else {
            return .failed("couldn't build the request")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("bearer \(providerToken())", forHTTPHeaderField: "authorization")
        request.setValue(registration.topic, forHTTPHeaderField: "apns-topic")
        request.setValue("alert", forHTTPHeaderField: "apns-push-type")
        request.setValue("10", forHTTPHeaderField: "apns-priority")
        request.setValue(String(message.session.description.prefix(64)), forHTTPHeaderField: "apns-collapse-id")
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 { return .delivered }
            let reason = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["reason"] as? String ?? "HTTP \(status)"
            if status == 410 || ["BadDeviceToken", "Unregistered", "DeviceTokenNotForTopic"].contains(reason) { return .invalidToken }
            return .failed(reason)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// The ES256 provider token, reused while it is fresh.
    func providerToken(now: Date = Date()) -> String {
        lock.withLock {
            if let cached, now.timeIntervalSince(cached.issued) < Self.tokenLifetime { return cached.token }
            let header = Self.base64URL(Data(#"{"alg":"ES256","kid":"\#(keyId)"}"#.utf8))
            let claims = Self.base64URL(Data(#"{"iss":"\#(teamId)","iat":\#(Int(now.timeIntervalSince1970))}"#.utf8))
            let signingInput = "\(header).\(claims)"
            let signature = (try? key.signature(for: Data(signingInput.utf8)).rawRepresentation) ?? Data()
            let token = "\(signingInput).\(Self.base64URL(signature))"
            cached = (token, now)
            return token
        }
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Posts each push to a relay that holds the APNs key, as JSON:
/// `{token, topic, sandbox, payload}`, with `relayToken` as a bearer token.
/// The relay answers 410 for a token APNs no longer accepts.
final class RelayPushTransport: PushTransport, @unchecked Sendable {
    private let url: URL
    private let token: String?
    private let session: URLSession

    init(url: URL, token: String?, session: URLSession = .shared) {
        self.url = url
        self.token = token
        self.session = session
    }

    func send(_ message: PushMessage, to registration: PushRegistration) async -> PushOutcome {
        let document: [String: Any] = ["token": registration.token.hexString, "topic": registration.topic,
                                       "sandbox": registration.sandbox, "payload": message.payload()]
        guard let body = try? JSONSerialization.data(withJSONObject: document) else { return .failed("couldn't build the request") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "authorization") }
        do {
            let (_, response) = try await session.data(for: request)
            switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200..<300: return .delivered
            case 410: return .invalidToken
            case let status: return .failed("relay answered HTTP \(status)")
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

/// Pushes agent events to paired phones once they have gone unread for
/// `delay`, so someone at the Mac who reads them at once isn't buzzed too.
final class MobilePush: @unchecked Sendable {
    struct Hooks: Sendable {
        /// The phones to push to.
        var registrations: @Sendable () -> [PushRegistration]
        /// Forgets a token APNs no longer accepts.
        var drop: @Sendable (Data) -> Void
        /// Whether the event is still there and unread.
        var unread: @Sendable (UInt64) -> Bool
        /// What to say about the event, or `nil` to say nothing.
        var describe: @Sendable (AgentEvent) -> PushMessage?
    }

    let delay: TimeInterval
    private let transport: @Sendable () -> PushTransport?
    private let hooks: Hooks
    private let queue = DispatchQueue(label: "tab.push")
    private var newest: UInt64?

    init(delay: TimeInterval = 20, transport: @escaping @Sendable () -> PushTransport?, hooks: Hooks) {
        self.delay = delay
        self.transport = transport
        self.hooks = hooks
    }

    /// Schedules a push for each event newer than the last call saw. The
    /// first call only notes where events stand, so a restart pushes nothing old.
    func activityChanged(_ events: [AgentEvent]) {
        queue.async { [self] in
            let top = events.map(\.id).max()
            guard let previous = newest else {
                newest = top ?? 0
                return
            }
            let fresh = events.filter { $0.id > previous && !$0.read && Self.pushes($0.kind) }
            if let top, top > previous { newest = top }
            for event in fresh {
                queue.asyncAfter(deadline: .now() + delay) { [self] in deliver(event) }
            }
        }
    }

    static func pushes(_ kind: EventKind) -> Bool {
        switch kind {
        case .attention, .failed, .completed, .notification: return true
        case .unknown: return false
        }
    }

    private func deliver(_ event: AgentEvent) {
        guard hooks.unread(event.id) else { return }
        let registrations = hooks.registrations()
        guard !registrations.isEmpty, let transport = transport(), let message = hooks.describe(event) else { return }
        let drop = hooks.drop
        Task {
            for registration in registrations {
                switch await transport.send(message, to: registration) {
                case .delivered: break
                case .invalidToken: drop(registration.token)
                case .failed(let reason): ServerLog.error("push not delivered: \(reason)")
                }
            }
        }
    }
}
