import Foundation
import TabConnection
import TabProtocol

/// Settings' view of a Mac's coding agents: checking them again, and
/// installing or updating a CLI, which the Mac runs. Every reply carries the
/// whole state, which replaces what the model holds; the Mac also announces
/// changes, such as an update finishing, and the model reads them then.
extension ServerModel {
    /// A request needs the Mac, and it isn't connected.
    public struct NotConnected: LocalizedError {
        public var errorDescription: String? { "Not connected to the Mac" }
    }

    /// Asks the Mac to look for each provider's CLI and sign-in again.
    public func checkAgentProviders() async throws -> AgentProvidersState {
        guard let client else { throw ServerModel.NotConnected() }
        let state = try await client.checkAgentProviders()
        if self.client === client { agentProviders = state }
        return state
    }

    /// Asks the Mac to install or update a provider's CLI; the reply shows it running.
    public func maintainAgentProvider(_ id: String, action: AgentProviderMaintenance.Action) async throws
        -> AgentProvidersState {
        guard let client else { throw ServerModel.NotConnected() }
        let state = try await client.maintainAgentProvider(id, action: action)
        if self.client === client { agentProviders = state }
        return state
    }
}

/// One provider's state in a word or two, a line that says why, and the one
/// action Settings on the phone can take for it.
public struct AgentProviderSummary: Equatable, Sendable {
    public enum Level: Sendable {
        case ready
        case attention
        case blocked
        case pending
        case off
    }

    public enum Action: Equatable, Sendable {
        case install
        /// Updates the CLI, to the latest version when it is known.
        case update(latest: String?)
        case checkAgain

        public var title: String {
            switch self {
            case .install: "Install"
            case .update(let latest?): "Update to \(latest)"
            case .update(nil): "Update"
            case .checkAgain: "Check Again"
            }
        }
    }

    public var level: Level
    public var title: String
    public var detail: String
    public var action: Action?

    public init(level: Level, title: String, detail: String = "", action: Action? = nil) {
        self.level = level
        self.title = title
        self.detail = detail
        self.action = action
    }

    /// What `provider` shows, from its last check and any install or update.
    /// Sign-in happens in a terminal on the Mac, so a signed-out provider
    /// says so and offers to check again.
    public init(_ provider: AgentProviderConfig, in state: AgentProvidersState, checking: Bool = false) {
        let name = provider.title
        let health = state.health(provider.id)
        let run = state.maintenance(provider.id)
        guard provider.enabled else {
            self.init(level: .off, title: "Off", detail: "Turned off on the Mac.")
            return
        }
        if let run, run.isRunning {
            self.init(level: .pending, title: run.action == .install ? "Installing…" : "Updating…",
                      detail: "Running \(run.command)")
            return
        }
        guard let health, !checking else {
            self.init(level: .pending, title: "Checking…", detail: "Looking for \(name) and its sign-in.")
            return
        }
        if let run, run.status == .failed {
            self.init(level: .blocked, title: run.action == .install ? "Install failed" : "Update failed",
                      detail: run.message ?? "\(run.command) didn't finish.",
                      action: !health.installed && health.canInstall ? .install : .checkAgain)
            return
        }
        guard health.installed else {
            let message = health.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.init(level: .blocked, title: "Not installed",
                      detail: message.isEmpty ? "\(name) wasn't found on the Mac." : message,
                      action: health.canInstall ? .install : .checkAgain)
            return
        }
        let advisory = health.versionAdvisory
        if let advisory, advisory.status == .unsupported {
            let minimum = advisory.minimumVersion.map { "\(name) \($0) or later" } ?? "a newer \(name)"
            self.init(level: .blocked, title: "Update needed", detail: "Conversations need \(minimum).",
                      action: advisory.canUpdate ? .update(latest: advisory.latestVersion) : .checkAgain)
            return
        }
        if health.auth == .signedOut {
            let message = health.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.init(level: .blocked, title: "Needs sign-in",
                      detail: message.isEmpty ? "Sign in to \(name) in a terminal on the Mac, then check again." : message,
                      action: .checkAgain)
            return
        }
        if health.status == .error {
            let message = health.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.init(level: .blocked, title: "Can't start",
                      detail: message.isEmpty ? "\(name) didn't run. Check it in Tab's settings on the Mac." : message,
                      action: .checkAgain)
            return
        }
        let account = [health.email, health.account].compactMap { $0 }.joined(separator: " · ")
        if let advisory, advisory.status == .behindLatest {
            let latest = advisory.latestVersion.map { "\(name) \($0) is available." } ?? "An update is available."
            self.init(level: .attention, title: "Update available", detail: account.isEmpty ? latest : "\(account) · \(latest)",
                      action: advisory.canUpdate ? .update(latest: advisory.latestVersion) : nil)
            return
        }
        if health.auth == .unknown {
            self.init(level: .ready, title: "Ready", detail: "Tab can't tell whether \(name) is signed in.")
            return
        }
        self.init(level: .ready, title: "Ready", detail: account.isEmpty ? "Signed in" : "Signed in as \(account)")
    }
}
