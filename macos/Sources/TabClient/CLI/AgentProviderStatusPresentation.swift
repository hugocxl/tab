import Foundation
import TabProtocol

/// One provider's state as Settings shows it: whether it can be used, in a word or two, a
/// line that says why, and the one action that fixes it. Every provider row and page reads
/// this, so Ready, Checking, Needs sign-in, Not installed and Can't start look and act the
/// same everywhere.
public struct AgentProviderStatusPresentation: Equatable, Sendable {
    /// How usable the provider is, which settles the status's tone.
    public enum Level: String, Sendable {
        /// It can run conversations.
        case ready
        /// It runs, but something wants attention, such as an update.
        case attention
        /// It can't run until the action is taken.
        case blocked
        /// Its state isn't known yet, or it is busy installing or checking.
        case pending
        /// Turned off by the user.
        case off
    }

    /// The one action that moves the provider on.
    public enum Action: String, Sendable {
        case signIn, install, update, checkAgain, turnOn

        /// The button's title.
        public var title: String {
            switch self {
            case .signIn: "Sign In…"
            case .install: "Install"
            case .update: "Update"
            case .checkAgain: "Check Again"
            case .turnOn: "Turn On"
            }
        }
    }

    public var level: Level
    /// A word or two, such as "Ready" or "Needs sign-in".
    public var title: String
    /// One sentence that says why and what to do; empty when the title says it all.
    public var detail: String
    /// The action beside the status; nil when there is nothing to do here.
    public var action: Action?
    /// Whether something runs now, such as a check or an install.
    public var isBusy: Bool

    public init(level: Level, title: String, detail: String, action: Action? = nil, isBusy: Bool = false) {
        self.level = level
        self.title = title
        self.detail = detail
        self.action = action
        self.isBusy = isBusy
    }

    /// The status and its reason on one line, such as "Needs sign-in · Claude Code isn't signed in here."
    public var line: String { detail.isEmpty ? title : title + " · " + detail }

    /// The provider's state with its next action: `checking` while a check of every provider runs.
    public static func make(_ provider: AgentProviderConfig, health: AgentProviderHealth?,
                            run: AgentProviderMaintenance? = nil, checking: Bool = false) -> AgentProviderStatusPresentation {
        let name = provider.kind == .acp ? provider.title : provider.kind.name
        guard provider.enabled else {
            return .init(level: .off, title: "Off", detail: "Not offered in the model menu. Turn it on to use it again.", action: .turnOn)
        }
        if let run, run.isRunning {
            return .init(level: .pending, title: run.action == .install ? "Installing…" : "Updating…", detail: "Running \(run.command)", isBusy: true)
        }
        guard let health else {
            return .init(level: .pending, title: "Checking…", detail: "Looking for \(name) and its sign-in.", isBusy: true)
        }
        if checking {
            return .init(level: .pending, title: "Checking…", detail: "Looking for \(name) and its sign-in.", isBusy: true)
        }
        if let run, run.status == .failed {
            return .init(level: .blocked, title: run.action == .install ? "Install failed" : "Update failed",
                         detail: run.message ?? "`\(run.command)` didn't finish.",
                         action: health.installed ? .checkAgain : (health.canInstall ? .install : .checkAgain))
        }
        guard health.installed else {
            let how = health.installCommand.map { health.canInstall ? "" : " Install it with `\($0)`, then check again." } ?? ""
            let message = health.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let found = !message.isEmpty ? message
                : provider.executable == nil ? "\(name) wasn't found on this computer." : "`\(provider.executable ?? "")` wasn't found."
            return .init(level: .blocked, title: "Not installed", detail: found + how, action: health.canInstall ? .install : .checkAgain)
        }
        if let advisory = health.versionAdvisory, advisory.status == .unsupported {
            let minimum = advisory.minimumVersion.map { "\(name) \($0) or later" } ?? "a newer \(name)"
            let how = advisory.canUpdate ? "" : advisory.updateCommand.map { " Update it with `\($0)`." } ?? ""
            return .init(level: .blocked, title: "Update needed", detail: "Conversations need \(minimum).\(how)",
                         action: advisory.canUpdate ? .update : .checkAgain)
        }
        if health.auth == .signedOut {
            let how = health.signInCommand == nil ? " Sign in with \(name) in a terminal, then check again." : ""
            let detail = (health.message?.isEmpty == false ? health.message ?? "" : "\(name) isn't signed in here.") + how
            return .init(level: .blocked, title: "Needs sign-in", detail: detail, action: health.signInCommand == nil ? .checkAgain : .signIn)
        }
        if health.status == .error {
            let message = health.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .init(level: .blocked, title: "Can't start", detail: message.isEmpty ? "\(name) didn't run. Check its command and variables." : message,
                         action: .checkAgain)
        }
        let who = [health.email, health.account].compactMap { $0 }.joined(separator: " · ")
        if let advisory = health.versionAdvisory, advisory.status == .behindLatest {
            let latest = advisory.latestVersion.map { "\(name) \($0) is available" } ?? "An update is available"
            return .init(level: .attention, title: "Update available", detail: who.isEmpty ? latest + "." : "\(who) · \(latest)",
                         action: advisory.canUpdate ? .update : nil)
        }
        if health.auth == .unknown {
            return .init(level: .ready, title: "Ready", detail: provider.kind == .acp
                ? "Tab can't tell whether this agent is signed in. A conversation says so when it isn't."
                : "Tab couldn't tell whether \(provider.title) is signed in.")
        }
        return .init(level: .ready, title: "Ready", detail: who.isEmpty ? "Signed in" : "Signed in as \(who)")
    }

    /// When the providers were last checked, such as "Checked 5 minutes ago".
    public static func lastChecked(_ state: AgentProvidersState?, now: Date = Date()) -> String {
        guard let latest = state?.health.map(\.checkedAt).max() else { return "Not checked yet" }
        if now.timeIntervalSince(latest) < 60 { return "Checked just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "Checked \(formatter.localizedString(for: latest, relativeTo: now))"
    }

    /// What removing `provider` deletes and what stays, as the confirmation says it.
    public static func removalConsequence(_ provider: AgentProviderConfig) -> String {
        let variables = provider.environment.isEmpty ? ""
            : ", including its \(provider.environment.count == 1 ? "variable" : "\(provider.environment.count) variables")"
        let folder = provider.signInFolder.map { " Its sign-in in \($0) stays on disk." } ?? ""
        return "Its settings are deleted\(variables).\(folder) Conversations that use it stay in their panes but can't continue until a provider with the ID “\(provider.id)” is added again."
    }
}
