import Foundation
import TabCore
import TabProtocol

/// Who Codex says is signed in, from its `account/read`.
struct CodexAccountReading: Equatable, Sendable {
    enum Kind: String, Sendable {
        case chatgpt, apiKey, amazonBedrock, gcp
        /// A custom model provider that needs no OpenAI sign-in (`requiresOpenaiAuth` false).
        case custom
        /// Nobody is signed in and the provider needs it.
        case none
    }

    var kind: Kind
    var email: String?
    var planType: String?
    var requiresOpenaiAuth: Bool

    /// Nil when the response isn't an `account/read` answer.
    init?(_ response: [String: Any]) {
        guard response["account"] != nil || response["requiresOpenaiAuth"] != nil else { return nil }
        requiresOpenaiAuth = response["requiresOpenaiAuth"] as? Bool ?? true
        let account = response["account"] as? [String: Any]
        email = (account?["email"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(256)) }
        planType = (account?["planType"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(64)) }
        switch account?["type"] as? String {
        case "chatgpt": kind = .chatgpt
        case "apiKey": kind = .apiKey
        case "amazonBedrock": kind = .amazonBedrock
        case "gcp", "vertex", "googleCloud": kind = .gcp
        case .some: kind = .chatgpt
        case nil: kind = requiresOpenaiAuth ? .none : .custom
        }
    }

    init(kind: Kind, email: String? = nil, planType: String? = nil, requiresOpenaiAuth: Bool = true) {
        self.kind = kind; self.email = email; self.planType = planType; self.requiresOpenaiAuth = requiresOpenaiAuth
    }

    var auth: AgentProviderHealth.Auth { kind == .none ? .signedOut : .signedIn }

    /// How Settings names the sign-in.
    var account: String? {
        switch kind {
        case .chatgpt: AgentUsageLimitsService.codexPlanName(planType).map { "ChatGPT \($0)" } ?? "ChatGPT"
        case .apiKey: "OpenAI API key"
        case .amazonBedrock: "Amazon Bedrock"
        case .gcp: "Google Cloud"
        case .custom: "Custom model provider"
        case .none: nil
        }
    }
}

/// A JSON object handed across tasks; it is never changed once made.
struct CodexJSON: @unchecked Sendable {
    var object: [String: Any]
}

/// A Codex `app-server` Tab talks to outside a conversation: to sign in, sign out, read the
/// account or redeem a reset credit. Tests stand in for it.
protocol CodexAppServerConnection: AnyObject, Sendable {
    func request(_ method: String, params: CodexJSON, timeout: TimeInterval) async throws -> CodexJSON
    /// The first notification `method` whose parameters `matching` accepts, including one
    /// that came before this was called.
    func notification(_ method: String, timeout: TimeInterval,
                      matching: @escaping @Sendable ([String: Any]) -> Bool) async throws -> CodexJSON
    func close()
}

/// A short-lived `codex app-server` in a provider's home, spoken to over JSON-RPC.
final class CodexAppServerClient: CodexAppServerConnection, @unchecked Sendable {
    private let queue = DispatchQueue(label: "tab.codex-app-server-client")
    private var process: AgentProcess?
    private var sequence = 0
    private var pending: [Int: CheckedContinuation<CodexJSON, Error>] = [:]
    private var waiters: [UUID: (method: String, matching: @Sendable ([String: Any]) -> Bool,
                                 continuation: CheckedContinuation<CodexJSON, Error>)] = [:]
    private var buffered: [(method: String, params: CodexJSON)] = []
    private var exited: Error?

    /// Starts Codex for `provider` and completes its handshake.
    static func open(_ provider: AgentProviderConfig) async throws -> CodexAppServerClient {
        let environment = AgentLaunchEnvironment.withoutSessionMarkers(AgentProviderLaunch.environment(provider, base: AgentProcess.environment()))
        try? AgentProviderLaunch.prepareShadowHome(provider)
        let executable: URL
        do { executable = try AgentProviderLaunch.executable(provider, environment: environment) } catch {
            throw ServiceError(.spawnFailed, "Codex is not installed. Install Codex, then sign in.")
        }
        let launch = AgentProcess.Launch(executable: executable, arguments: ["app-server"] + AgentProviderLaunch.homeArguments(provider),
                                         environment: environment)
        let client = CodexAppServerClient()
        try client.start(launch)
        _ = try await client.request("initialize", params: CodexJSON(object: AgentRuntime.codexInitializeParams()), timeout: 20)
        try client.queue.sync { try client.process?.write(["method": "initialized"]) }
        return client
    }

    private func start(_ launch: AgentProcess.Launch) throws {
        do {
            process = try AgentProcess(launch: launch, directory: NSHomeDirectory(), onLine: { [weak self] line in
                self?.queue.async { self?.receive(line) }
            }, onExit: { [weak self] _, _ in
                self?.queue.async { self?.end(AgentRuntimeError("Codex stopped before it answered. Try again.")) }
            })
        } catch {
            throw AgentRuntimeError("Could not start Codex. Try again.")
        }
    }

    func request(_ method: String, params: CodexJSON, timeout: TimeInterval) async throws -> CodexJSON {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                if let exited { return continuation.resume(throwing: exited) }
                sequence += 1
                let id = sequence
                do { try process?.write(["id": id, "method": method, "params": params.object]) } catch {
                    return continuation.resume(throwing: error)
                }
                pending[id] = continuation
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.pending.removeValue(forKey: id)?.resume(throwing: AgentRuntimeError("Codex did not answer \(method) in time."))
                }
            }
        }
    }

    func notification(_ method: String, timeout: TimeInterval,
                      matching: @escaping @Sendable ([String: Any]) -> Bool) async throws -> CodexJSON {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                if let index = buffered.firstIndex(where: { $0.method == method && matching($0.params.object) }) {
                    return continuation.resume(returning: buffered.remove(at: index).params)
                }
                if let exited { return continuation.resume(throwing: exited) }
                let id = UUID()
                waiters[id] = (method, matching, continuation)
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.waiters.removeValue(forKey: id)?.continuation.resume(throwing: AgentRuntimeError("Codex did not finish in time."))
                }
            }
        }
    }

    func close() {
        queue.async { [self] in
            end(AgentRuntimeError("Codex was closed."))
            process?.stop()
            process = nil
        }
    }

    private func receive(_ line: Data) {
        guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        if message["method"] == nil, let id = (message["id"] as? NSNumber)?.intValue, let continuation = pending.removeValue(forKey: id) {
            if let error = message["error"] as? [String: Any] {
                continuation.resume(throwing: CodexRequestError(code: (error["code"] as? NSNumber)?.intValue,
                                                                message: error["message"] as? String ?? "Codex request failed."))
            } else {
                continuation.resume(returning: CodexJSON(object: message["result"] as? [String: Any] ?? [:]))
            }
            return
        }
        guard message["id"] == nil, let method = message["method"] as? String else { return }
        let params = message["params"] as? [String: Any] ?? [:]
        if let (id, waiter) = waiters.first(where: { $0.value.method == method && $0.value.matching(params) }) {
            waiters[id] = nil
            waiter.continuation.resume(returning: CodexJSON(object: params))
            return
        }
        buffered.append((method, CodexJSON(object: params)))
        if buffered.count > 64 { buffered.removeFirst() }
    }

    private func end(_ error: Error) {
        guard exited == nil else { return }
        exited = error
        for continuation in pending.values { continuation.resume(throwing: error) }
        pending.removeAll()
        for waiter in waiters.values { waiter.continuation.resume(throwing: error) }
        waiters.removeAll()
    }
}

/// Signs Codex in and out with its own `account/login/*`, so the CLI keeps owning its
/// `auth.json`: ChatGPT in the browser on this Mac, a device code for a Mac reached remotely,
/// or an OpenAI API key.
///
/// Behavioral reference: apps/server/src/provider/CodexCliAuth.ts.
final class CodexCliAuthService: @unchecked Sendable {
    enum Method: Equatable, Sendable {
        case chatgpt
        case chatgptDeviceCode
        case apiKey(String)
    }

    /// What the person does next to finish signing in.
    enum Challenge: Equatable, Sendable {
        /// Open `url` in a browser on this Mac; Codex listens for its callback.
        case browser(url: URL, loginID: String)
        /// Open `url` anywhere and enter `userCode`.
        case deviceCode(url: URL, userCode: String, loginID: String)
        /// Signed in already, as with an API key.
        case signedIn(CodexAccountReading)
    }

    typealias Connect = @Sendable () async throws -> CodexAppServerConnection

    /// How long a sign-in waits for the person.
    static let loginTimeout: TimeInterval = 15 * 60
    static let requestTimeout: TimeInterval = 30
    static let deviceCodeDisabled = "ChatGPT refused device code sign-in. Turn on device code sign-in for Codex in ChatGPT security settings, or use an API key."

    private let connect: Connect
    private let onChanged: @Sendable () async -> Void
    private let lock = NSLock()
    private var signIns: [String: CodexAppServerConnection] = [:]

    init(connect: @escaping Connect, onChanged: @escaping @Sendable () async -> Void = {}) {
        self.connect = connect
        self.onChanged = onChanged
    }

    convenience init(provider: AgentProviderConfig, onChanged: @escaping @Sendable () async -> Void = {}) {
        self.init(connect: { try await CodexAppServerClient.open(provider) }, onChanged: onChanged)
    }

    /// The ChatGPT sign-in for a Mac the person is at, or a device code for one reached
    /// remotely: only a browser on this Mac reaches the CLI's callback on localhost.
    static func chatgptMethod(remote: Bool) -> Method { remote ? .chatgptDeviceCode : .chatgpt }

    /// Whether Codex's error says the account or server refuses device-code sign-in.
    static func isDeviceCodeDisabled(_ message: String) -> Bool {
        let lower = message.lowercased()
        return message.contains("DEVICE_CODE_DISABLED") || lower.contains("device code login is not enabled")
            || lower.contains("device code request failed with status 403") || lower.contains("device code request failed with status 404")
    }

    static func loginFailure(_ message: String?) -> ServiceError {
        if let message, isDeviceCodeDisabled(message) { return ServiceError(.badRequest, deviceCodeDisabled) }
        return ServiceError(.badRequest, "Codex could not finish ChatGPT sign-in. Start again.")
    }

    /// Starts signing in with `method`. A ChatGPT sign-in returns where the person goes next
    /// and finishes with `waitForCompletion(loginID:)`; an API key signs in at once.
    func start(_ method: Method) async throws -> Challenge {
        let client = try await connect()
        if case .apiKey(let key) = method {
            defer { client.close() }
            let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { throw ServiceError(.badRequest, "Enter an OpenAI API key.") }
            do {
                _ = try await client.request("account/login/start", params: CodexJSON(object: ["type": "apiKey", "apiKey": key]),
                                             timeout: Self.requestTimeout)
            } catch {
                // The key is in the request, so nothing of Codex's error is kept.
                throw ServiceError(.badRequest, "Codex did not accept the API key.")
            }
            let reading = try await confirm(client)
            await onChanged()
            return .signedIn(reading)
        }
        let type = method == .chatgptDeviceCode ? "chatgptDeviceCode" : "chatgpt"
        let started: [String: Any]
        do {
            started = try await client.request("account/login/start", params: CodexJSON(object: ["type": type]),
                                               timeout: Self.requestTimeout).object
        } catch {
            client.close()
            throw Self.loginFailure((error as? CodexRequestError)?.message ?? error.localizedDescription)
        }
        guard let loginID = started["loginId"] as? String, !loginID.isEmpty, loginID.utf8.count <= 256 else {
            client.close()
            throw AgentRuntimeError("Codex returned an unexpected sign-in response.")
        }
        let link = (started["authUrl"] ?? started["verificationUrl"] ?? started["verificationUri"]) as? String
        guard let link, let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            client.close()
            throw AgentRuntimeError("Codex returned an invalid sign-in link.")
        }
        let challenge: Challenge
        if started["type"] as? String == "chatgptDeviceCode" || method == .chatgptDeviceCode {
            let code = (started["userCode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !code.isEmpty, code.utf8.count <= 256 else {
                client.close()
                throw AgentRuntimeError("Codex returned an invalid device code.")
            }
            challenge = .deviceCode(url: url, userCode: code, loginID: loginID)
        } else {
            challenge = .browser(url: url, loginID: loginID)
        }
        let replaced = lock.withLock { () -> CodexAppServerConnection? in
            let previous = signIns[loginID]
            signIns[loginID] = client
            return previous
        }
        replaced?.close()
        return challenge
    }

    /// Waits for the sign-in `loginID` to finish, then confirms it with `account/read`.
    func waitForCompletion(loginID: String, timeout: TimeInterval = loginTimeout) async throws -> CodexAccountReading {
        guard let client = lock.withLock({ signIns[loginID] }) else {
            throw AgentRuntimeError("That sign-in is no longer running. Start again.")
        }
        defer {
            lock.withLock { signIns[loginID] = nil }
            client.close()
        }
        let completed: [String: Any]
        do {
            completed = try await client.notification("account/login/completed", timeout: timeout) { params in
                (params["loginId"] as? String).map { $0 == loginID } ?? true
            }.object
        } catch {
            try? await cancelRequest(client, loginID: loginID)
            throw AgentRuntimeError("Sign-in didn't finish in time. Start again.")
        }
        guard completed["success"] as? Bool == true else { throw Self.loginFailure(completed["error"] as? String) }
        let reading = try await confirm(client)
        await onChanged()
        return reading
    }

    /// Cancels the sign-in `loginID`.
    func cancel(loginID: String) async {
        guard let client = lock.withLock({ signIns.removeValue(forKey: loginID) }) else { return }
        try? await cancelRequest(client, loginID: loginID)
        client.close()
    }

    /// Signs Codex out of its account.
    func logout() async throws {
        let client = try await connect()
        defer { client.close() }
        do { _ = try await client.request("account/logout", params: CodexJSON(object: [:]), timeout: Self.requestTimeout) }
        catch { throw AgentRuntimeError("Codex could not sign out. Try again.") }
        await onChanged()
    }

    /// Who is signed in now.
    func readAccount() async throws -> CodexAccountReading {
        let client = try await connect()
        defer { client.close() }
        let response = try await client.request("account/read", params: CodexJSON(object: ["refreshToken": false]), timeout: Self.requestTimeout)
        guard let reading = CodexAccountReading(response.object) else {
            throw AgentRuntimeError("Codex did not report its account.")
        }
        return reading
    }

    private func cancelRequest(_ client: CodexAppServerConnection, loginID: String) async throws {
        _ = try await client.request("account/login/cancel", params: CodexJSON(object: ["loginId": loginID]), timeout: 5)
    }

    private func confirm(_ client: CodexAppServerConnection) async throws -> CodexAccountReading {
        let response: CodexJSON
        do { response = try await client.request("account/read", params: CodexJSON(object: ["refreshToken": false]), timeout: Self.requestTimeout) }
        catch { throw AgentRuntimeError("Codex could not confirm the sign-in. Try again.") }
        guard let reading = CodexAccountReading(response.object), reading.kind != .none else {
            throw AgentRuntimeError("Codex did not report a signed-in account. Start again.")
        }
        return reading
    }
}

/// Codex's `account/read`, asked of a short-lived `app-server` while Settings checks a
/// provider: who is signed in, on which plan. Nil when this Codex can't say, so `codex login
/// status` is asked instead.
enum CodexAccountProbe {
    static func read(executable: URL, arguments: [String], environment: [String: String],
                     timeout: TimeInterval = 8) -> CodexAccountReading? {
        final class State: @unchecked Sendable {
            let lock = NSLock()
            var reading: CodexAccountReading?
            var done = false
            let finished = DispatchSemaphore(value: 0)
            func finish(_ value: CodexAccountReading?) {
                let first = lock.withLock { () -> Bool in
                    guard !done else { return false }
                    done = true
                    reading = value
                    return true
                }
                if first { finished.signal() }
            }
        }
        let state = State()
        let launch = AgentProcess.Launch(executable: executable, arguments: ["app-server"] + arguments, environment: environment)
        let processBox = CodexProcessBox<AgentProcess?>(nil)
        let process: AgentProcess
        do {
            process = try AgentProcess(launch: launch, directory: NSHomeDirectory(), onLine: { line in
                guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let id = (message["id"] as? NSNumber)?.intValue, message["method"] == nil else { return }
                if message["error"] != nil { return state.finish(nil) }
                if id == 1 {
                    try? processBox.value?.write(["method": "initialized"])
                    try? processBox.value?.write(["id": 2, "method": "account/read", "params": ["refreshToken": false]])
                } else if id == 2 {
                    state.finish(CodexAccountReading(message["result"] as? [String: Any] ?? [:]))
                }
            }, onExit: { _, _ in state.finish(nil) })
        } catch { return nil }
        processBox.value = process
        try? process.write(["id": 1, "method": "initialize", "params": AgentRuntime.codexInitializeParams()])
        _ = state.finished.wait(timeout: .now() + timeout)
        process.stop()
        return state.lock.withLock { state.reading }
    }
}

/// A value guarded by a lock, for one that isn't `Sendable`.
final class CodexProcessBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
