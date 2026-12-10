import AppKit
import TabCore
import TabProtocol

/// What the updater needs from the app shell.
@MainActor
public protocol UpdaterHost: AnyObject {
    /// The connected local server's build (version and protocol versions);
    /// `nil` while disconnected.
    var localServerBuild: BuildInfo? { get }
    /// Changes each time the local server process starts.
    var localServerInstance: UInt64? { get }
    /// Terminals on the local server, including idle and detached ones.
    var runningSessionCount: Int { get }
    /// Open agent sessions, including chats waiting for input.
    var runningAgentCount: Int { get }
    /// Agents on the local server working or waiting for an answer now.
    var workingAgentCount: Int { get }
    /// Whether the local server keeps its terminals in their panes through a restart: it
    /// does whenever the app is connected to it, as only a server of this protocol connects.
    var localServerKeepsTerminals: Bool { get }
    /// Stops the local server, ending every terminal on it.
    func endAllSessions() async throws
    /// Stops the local server only when no terminal runs; returns whether it stops.
    func stopLocalServerIfIdle() async -> Bool
    /// Restarts the local server on this app's build, ending every terminal on it.
    func restartLocalServer() async throws
    /// Restarts the local server on this app's build, keeping its terminals in
    /// their panes. With `onlyWhenIdle` it returns the work that keeps it
    /// running instead; `nil` means it restarts.
    func restartLocalServerKeepingTerminals(onlyWhenIdle: Bool) async throws -> ServerWork?
    /// Starts this app's build of the local server in the background once the
    /// old one is gone, such as when Tab quits right after restarting it.
    func startLocalServer()
    /// Saves state and settles unsaved editors before quitting for an
    /// update; `false` cancels the install.
    func prepareToQuitForUpdate() async throws -> Bool
    /// Quits the app. The new version is already in place and starts once
    /// this process exits.
    func quitForUpdate()
    /// Whether Tab's UI is in a state that allows a quiet idle relaunch.
    var automaticInstallEnvironment: AutomaticInstallEnvironment { get }
    /// The updater's status or chip changed.
    func updaterDidChange()
}

public extension UpdaterHost {
    var automaticInstallEnvironment: AutomaticInstallEnvironment {
        AutomaticInstallEnvironment(isWindowVisible: true)
    }
    var workingAgentCount: Int { runningAgentCount }
    var localServerKeepsTerminals: Bool { false }
    func restartLocalServerKeepingTerminals(onlyWhenIdle: Bool) async throws -> ServerWork? {
        throw UpdateError.unavailable("This server can't restart while keeping its terminals.")
    }
    func startLocalServer() {}
}

/// Snapshot of the updater's state for Settings and the Command Palette.
public struct UpdaterSummary: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case check
        case download
        case install
    }

    public var detail: String
    public var buttonTitle: String
    public var buttonEnabled: Bool
    public var action: Action
    public var canRelaunchWhenIdle: Bool
    public var relaunchWhenIdle: Bool

    public init(
        detail: String,
        buttonTitle: String = "Check for Updates",
        buttonEnabled: Bool = true,
        action: Action = .check,
        canRelaunchWhenIdle: Bool = false,
        relaunchWhenIdle: Bool = false
    ) {
        self.detail = detail
        self.buttonTitle = buttonTitle
        self.buttonEnabled = buttonEnabled
        self.action = action
        self.canRelaunchWhenIdle = canRelaunchWhenIdle
        self.relaunchWhenIdle = relaunchWhenIdle
    }
}

/// Where the updater is.
public enum UpdaterStatus: Equatable, Sendable {
    case idle
    /// This build can't update itself, and why.
    case unavailable(String)
    case checking
    /// A newer release is out, waiting for the person to download it.
    case available(version: String)
    /// `progress` runs from 0 to 1 once the download's size is known.
    case downloading(version: String, progress: Double?)
    /// Checking the download's signature and contents.
    case preparing(version: String)
    /// Downloaded and verified, waiting for the person.
    case ready(version: String)
    case installing(version: String)
    /// The bundle was replaced; quitting may still be cancelled by unsaved work.
    case installed(version: String)
    /// Restarting the outdated local server on this app's build.
    case restartingServer
}
