import Foundation
import TabCore
import TabProtocol

/// Signs a provider in or out from inside Tab, without a terminal.
///
/// Claude Code: `claude auth login` runs unchanged, with `BROWSER` set to a small script that
/// writes the link it would open to a file instead. Tab shows the link; the person signs in
/// on claude.ai and pastes the code it shows, which goes to the CLI's input. Only an `https`
/// link to claude.ai, claude.com or anthropic.com counts.
///
/// Antigravity: `agy acp --login` prints a Google link. When the link redirects to a loopback
/// address, the person pastes the address the browser ended on and Tab checks it belongs to
/// this sign-in before passing it on; otherwise they paste the code the Antigravity page shows.
///
/// Each flow belongs to the client that started it: only that client sees, answers or cancels it,
/// and a provider has one flow at a time.
final class AgentAuthFlow: @unchecked Sendable {
    enum State: Equatable, Sendable {
        case starting
        /// Waiting for the person: open `url`, then paste a code or the redirect address.
        case awaitingBrowser(url: String, accepts: Answer)
        case verifying
        case signedIn
        case failed(String)
        case cancelled

        var isFinished: Bool {
            switch self {
            case .signedIn, .failed, .cancelled: true
            default: false
            }
        }
    }

    /// What the person pastes back.
    enum Answer: Equatable, Sendable {
        case code
        case callbackURL
    }

    struct Snapshot: Equatable, Sendable {
        var id: String
        var provider: String
        var state: State
    }

    struct FlowError: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    static let maxURLLength = 16_384
    static let maxCodeLength = 4_096
    static let claudeHosts = ["claude.ai", "claude.com", "anthropic.com"]

    private final class Flow: @unchecked Sendable {
        let id = UUID().uuidString
        let owner: String
        let provider: AgentProviderConfig
        var state: State = .starting
        var process: AgentProcess?
        var watcher: DispatchSourceFileSystemObject?
        var scratch: URL?
        var submitted = false
        var pendingCallback: (redirect: URL, state: String)?
        init(owner: String, provider: AgentProviderConfig) { self.owner = owner; self.provider = provider }
    }

    private let queue = DispatchQueue(label: "tab.agent-auth")
    private var flows: [String: Flow] = [:]
    /// Checks whether a provider is signed in once its CLI exits; the store's own check by default.
    private let verify: @Sendable (AgentProviderConfig) -> Bool
    /// Hears every change of a flow, with the client it belongs to.
    var onChange: (@Sendable (String, Snapshot) -> Void)?
    /// Sends a validated loopback callback to the CLI waiting for it.
    var forwardCallback: @Sendable (URL) async throws -> Void = { url in
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        _ = try await URLSession(configuration: .ephemeral).data(for: request)
    }

    init(verify: @escaping @Sendable (AgentProviderConfig) -> Bool) {
        self.verify = verify
    }

    // MARK: Pure checks

    /// `text` when it is an `https` link to a Claude sign-in host, without credentials or spaces.
    static func claudeSignInURL(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= maxURLLength, !trimmed.contains(where: \.isWhitespace),
              let components = URLComponents(string: trimmed), components.scheme == "https",
              components.user == nil, components.password == nil,
              let host = components.host?.lowercased(), isClaudeHost(host) else { return nil }
        return trimmed
    }

    static func isClaudeHost(_ host: String) -> Bool {
        claudeHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// The `BROWSER` script: writes the link it is given to `capture`, renaming a finished file into
    /// place so Tab never reads half a link.
    static func browserScript(capture: URL) -> String {
        let partial = Self.quote(capture.path + ".partial")
        return "#!/bin/sh\nprintf '%s\\n' \"$1\" > \(partial) && mv \(partial) \(Self.quote(capture.path))\n"
    }

    static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }

    /// A code as pasted: trimmed, without spaces, and of a sane length.
    static func validCode(_ text: String) -> String? {
        let code = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, code.utf8.count <= maxCodeLength, !code.contains(where: \.isWhitespace) else { return nil }
        return code
    }

    /// The Google link `agy` printed, and where it redirects: its loopback redirect and state
    /// when the browser ends on this Mac, nil when the page shows a code to paste instead.
    static func antigravityLink(_ line: String) -> (url: String, callback: (redirect: URL, state: String)?)? {
        guard let start = line.range(of: "https://") else { return nil }
        let text = String(line[start.lowerBound...].prefix { !$0.isWhitespace })
        guard text.utf8.count <= maxURLLength, let components = URLComponents(string: text),
              let host = components.host?.lowercased(), host == "accounts.google.com" || host.hasSuffix(".google.com") else { return nil }
        let items = components.queryItems ?? []
        guard let redirect = items.first(where: { $0.name == "redirect_uri" })?.value.flatMap(URL.init(string:)),
              redirect.scheme == "http", redirect.host == "127.0.0.1" || redirect.host == "localhost",
              let state = items.first(where: { $0.name == "state" })?.value, !state.isEmpty else {
            return (text, nil)
        }
        return (text, (redirect, state))
    }

    /// Checks a pasted redirect address belongs to this sign-in: the loopback origin and path
    /// it was sent to, its one state, and exactly one code or one error.
    static func validateCallback(_ text: String, redirect: URL, state: String) throws -> URL {
        let invalid = FlowError(message: "This address doesn't belong to the current sign-in. Paste the address the browser ended on.")
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= maxURLLength, let callback = URLComponents(string: trimmed),
              let expected = URLComponents(url: redirect, resolvingAgainstBaseURL: false) else { throw invalid }
        guard callback.scheme == "http", callback.host == expected.host, callback.port == expected.port,
              callback.path == expected.path, callback.user == nil, callback.password == nil, callback.fragment == nil else { throw invalid }
        let items = callback.queryItems ?? []
        let states = items.filter { $0.name == "state" }.compactMap(\.value)
        guard states == [state] else { throw invalid }
        let codes = items.filter { $0.name == "code" }.compactMap(\.value).filter { !$0.isEmpty }
        let errors = items.filter { $0.name == "error" }.compactMap(\.value).filter { !$0.isEmpty }
        guard (codes.count == 1 && errors.isEmpty) || (errors.count == 1 && codes.isEmpty) else {
            throw FlowError(message: "The address must hold one Google sign-in response.")
        }
        let issuers = items.filter { $0.name == "iss" }.compactMap(\.value)
        guard issuers.isEmpty || issuers == ["https://accounts.google.com"] else {
            throw FlowError(message: "The address isn't a Google sign-in response.")
        }
        guard let url = callback.url else { throw invalid }
        return url
    }

    /// The arguments that sign `kind` in, and those that sign it out; nil where Tab can't.
    static func signInArguments(_ kind: AgentChatProvider) -> [String]? {
        switch kind {
        case .claude: ["auth", "login", "--claudeai"]
        case .antigravity: ["acp", "--login"]
        default: nil
        }
    }

    static func signOutArguments(_ kind: AgentChatProvider) -> [String]? {
        switch kind {
        case .claude: ["auth", "logout"]
        case .codex: ["logout"]
        case .antigravity: ["logout"]
        case .openCode: ["auth", "logout"]
        case .grok, .kiro: ["logout"]
        case .gemini, .pi, .acp: nil
        }
    }

    // MARK: Flows

    /// Starts signing `provider` in for `owner`, replacing a flow of the same owner; another
    /// client's flow for the provider must finish or be cancelled first.
    @discardableResult
    func start(_ provider: AgentProviderConfig, owner: String, executable: URL, environment: [String: String],
               arguments: [String]? = nil, directory: String = NSHomeDirectory()) throws -> Snapshot {
        guard let arguments = arguments ?? Self.signInArguments(provider.kind) else {
            throw FlowError(message: "Tab can't sign \(provider.title) in. Run `\(provider.kind.spec.signInCommand ?? provider.kind.name)` in a terminal.")
        }
        return try queue.sync {
            if let existing = flows.values.first(where: { $0.provider.id == provider.id && !$0.state.isFinished }) {
                guard existing.owner == owner else {
                    throw FlowError(message: "\(provider.title) is already signing in from another device. Finish or cancel it there first.")
                }
                end(existing, .cancelled)
            }
            let flow = Flow(owner: owner, provider: provider)
            flows[flow.id] = flow
            var environment = environment
            if provider.kind == .claude {
                let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("tab-login-\(UUID().uuidString.prefix(8))")
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                flow.scratch = scratch
                let capture = scratch.appendingPathComponent("url")
                let script = scratch.appendingPathComponent("browser")
                try Data(Self.browserScript(capture: capture).utf8).write(to: script)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
                environment["BROWSER"] = script.path
                watch(flow, capture: capture)
            }
            do {
                flow.process = try AgentProcess(launch: .init(executable: executable, arguments: arguments, environment: environment),
                                                directory: directory, maxLineBytes: Self.maxURLLength * 4, onLine: { [weak self] line in
                    self?.queue.async { self?.receive(String(decoding: line, as: UTF8.self), flow: flow) }
                }, onExit: { [weak self] code, _ in
                    self?.queue.async { self?.exited(flow, code: code) }
                })
            } catch {
                end(flow, .failed("\(provider.title) sign-in couldn't start: \(error.localizedDescription)"))
                throw error
            }
            return snapshot(flow)
        }
    }

    /// Pastes the person's answer: a code, or for a loopback sign-in, the redirect address.
    func submit(_ id: String, owner: String, answer text: String) async throws {
        enum Step { case code(AgentProcess, String), callback(URL) }
        let step: Step = try queue.sync {
            guard let flow = flows[id], flow.owner == owner else { throw FlowError(message: "This sign-in isn't pending.") }
            guard case .awaitingBrowser(_, let accepts) = flow.state else { throw FlowError(message: "This sign-in isn't waiting for an answer.") }
            guard !flow.submitted else { throw FlowError(message: "An answer was already sent. Start signing in again to retry.") }
            switch accepts {
            case .code:
                guard let code = Self.validCode(text), let process = flow.process else {
                    throw FlowError(message: "Paste the code the sign-in page shows, then try again.")
                }
                flow.submitted = true
                set(flow, .verifying)
                return .code(process, code)
            case .callbackURL:
                guard let pending = flow.pendingCallback else { throw FlowError(message: "This sign-in isn't waiting for an address.") }
                let url = try Self.validateCallback(text, redirect: pending.redirect, state: pending.state)
                flow.submitted = true
                set(flow, .verifying)
                return .callback(url)
            }
        }
        switch step {
        case .code(let process, let code): try process.write(text: code)
        case .callback(let url): try await forwardCallback(url)
        }
    }

    /// Cancels `owner`'s flow, stopping its CLI.
    func cancel(_ id: String, owner: String) {
        queue.sync {
            guard let flow = flows[id], flow.owner == owner, !flow.state.isFinished else { return }
            end(flow, .cancelled)
        }
    }

    /// Cancels every flow `owner` started, as when its client disconnects.
    func cancelAll(owner: String) {
        queue.sync {
            for flow in flows.values where flow.owner == owner && !flow.state.isFinished { end(flow, .cancelled) }
        }
    }

    /// The flow `id`, when it belongs to `owner`.
    func snapshot(_ id: String, owner: String) -> Snapshot? {
        queue.sync { flows[id].flatMap { $0.owner == owner ? snapshot($0) : nil } }
    }

    /// The flows `owner` started.
    func snapshots(owner: String) -> [Snapshot] {
        queue.sync { flows.values.filter { $0.owner == owner }.map(snapshot).sorted { $0.provider < $1.provider } }
    }

    /// Signs `provider` out with its own CLI.
    func signOut(_ provider: AgentProviderConfig, executable: URL, environment: [String: String],
                 arguments: [String]? = nil) throws {
        guard let arguments = arguments ?? Self.signOutArguments(provider.kind) else {
            throw FlowError(message: "Tab can't sign \(provider.title) out. Sign out in a terminal.")
        }
        let result = try ProcessRunner.run(executable.path, arguments, environment: environment, timeout: 30)
        guard result.succeeded else {
            throw FlowError(message: "\(provider.title) couldn't sign out. It exited with status \(result.status).")
        }
    }

    // MARK: Events

    private func watch(_ flow: Flow, capture: URL) {
        let descriptor = open(capture.deletingLastPathComponent().path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename], queue: queue)
        source.setEventHandler { [weak self] in
            guard let data = try? Data(contentsOf: capture), let url = Self.claudeSignInURL(String(decoding: data, as: UTF8.self)) else { return }
            self?.offer(url, accepts: .code, flow: flow)
        }
        source.setCancelHandler { close(descriptor) }
        flow.watcher = source
        source.resume()
    }

    private func receive(_ line: String, flow: Flow) {
        guard !flow.state.isFinished else { return }
        switch flow.provider.kind {
        case .antigravity:
            guard let link = Self.antigravityLink(line) else { return }
            flow.pendingCallback = link.callback
            offer(link.url, accepts: link.callback == nil ? .code : .callbackURL, flow: flow)
        default:
            // A CLI that doesn't open the browser prints the link.
            guard let url = Self.claudeSignInURL(line) else { return }
            offer(url, accepts: .code, flow: flow)
        }
    }

    private func offer(_ url: String, accepts: Answer, flow: Flow) {
        guard case .starting = flow.state else { return }
        set(flow, .awaitingBrowser(url: url, accepts: accepts))
    }

    private func exited(_ flow: Flow, code: Int32) {
        guard !flow.state.isFinished else { return }
        flow.process = nil
        let provider = flow.provider
        guard code == 0 else {
            end(flow, .failed("\(provider.title) couldn't finish signing in. Start again."))
            return
        }
        set(flow, .verifying)
        let verify = verify
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let signedIn = verify(provider)
            self?.queue.async {
                guard let self, !flow.state.isFinished else { return }
                self.end(flow, signedIn ? .signedIn : .failed("\(provider.title) still isn't signed in. Start again."))
            }
        }
    }

    private func set(_ flow: Flow, _ state: State) {
        flow.state = state
        onChange?(flow.owner, snapshot(flow))
    }

    private func end(_ flow: Flow, _ state: State) {
        flow.watcher?.cancel()
        flow.watcher = nil
        flow.process?.stop()
        flow.process = nil
        if let scratch = flow.scratch { try? FileManager.default.removeItem(at: scratch) }
        flow.scratch = nil
        set(flow, state)
        // Finished flows are kept briefly for their client to read, then forgotten.
        let id = flow.id
        queue.asyncAfter(deadline: .now() + 300) { [weak self] in
            if self?.flows[id]?.state.isFinished == true { self?.flows[id] = nil }
        }
    }

    private func snapshot(_ flow: Flow) -> Snapshot {
        Snapshot(id: flow.id, provider: flow.provider.id, state: flow.state)
    }
}
