import AppKit
import TabCore
import TabProtocol

/// Checks GitHub Releases for a new Tab and keeps it current with as little
/// interruption as possible:
///
/// - Checks hourly, after waking and when Tab comes forward if a check is
///   overdue; downloads and verifies in the background, retrying failures
///   that can pass and continuing downloads cut short.
/// - Installs a ready release when Tab quits, and relaunches into it while
///   the person is away or Tab is put away, as it was.
/// - Restarts an outdated local server on this app's build while the person
///   is away and no program or agent works; terminals reopen in their panes.
/// - Says only what needs the person: a release that can't install by
///   itself for a long while, a failure that persists, or a question before
///   anything running stops.
///
/// Everything the updater is doing lives in `phase`, each operation with its
/// own task and identity, so a result that arrives late can't overwrite
/// what came after it.
@MainActor
public final class UpdaterController {
    /// Background checks run at launch and then this often.
    public static let checkInterval: TimeInterval = 60 * 60
    /// How long a server restart may take before it counts as failed.
    static let serverRestartTimeout: TimeInterval = 30
    /// How long a ready release that installs by itself stays unmentioned.
    static let readyReminderDelay: TimeInterval = 12 * 60 * 60
    /// Waits between asking a busy server again whether it can restart.
    nonisolated static let idleRestartDelays: [TimeInterval] = [50, 2 * 60, 5 * 60, 10 * 60]
    /// Waits before retrying a failed background download.
    static let downloadRetryDelays: [TimeInterval] = [2 * 60, 10 * 60, 30 * 60, 60 * 60]
    /// Background download failures in a row before the person hears of them.
    static let downloadFailuresBeforeNotice = 3
    /// How long background checks may fail while online before the person hears of it.
    static let checkFailureNoticeDelay: TimeInterval = 24 * 60 * 60
    /// How long quitting may wait for an update to install.
    public static let quitInstallTimeout: TimeInterval = 15

    // MARK: State

    /// What the updater is doing.
    private enum Phase {
        case idle
        /// This build can't update itself, and why.
        case unavailable(String)
        case checking(Check)
        case downloading(Download)
        case installing(Install)
        case installed(Installed)
        case restartingServer(ServerRestart)
    }

    private struct Check {
        let id = UUID()
        /// The person asked, so the result is said either way.
        var manual: Bool
        var task: Task<Void, Never>?
    }

    private struct Download {
        let id = UUID()
        let version: String
        var progress: Double?
        /// Checking the download's signature and contents.
        var verifying = false
        /// Started by itself and not shown; failures retry without a word.
        var background: Bool
        var task: Task<Void, Never>?
    }

    private struct Install {
        let version: String
        /// Started in the background, such as while away or quitting.
        let quiet: Bool
    }

    private struct Installed {
        let version: String
        /// Installed in the background; nothing to say while Tab quits.
        var quiet: Bool
    }

    private struct ServerRestart {
        let id = UUID()
        /// Started in the background, so it goes unmentioned unless it fails.
        let quiet: Bool
        /// The server process being replaced; a new one finishes the restart.
        let replacing: UInt64?
        var task: Task<Void, Never>?
        var timer: Timer?
    }

    /// Releases and servers the person closed the chip on.
    private struct Dismissed {
        var available: String?
        var ready: String?
        var download: String?
        var server: String?
    }

    /// How background work has been failing.
    private struct Failures {
        /// Background download failures in a row of the available release.
        var downloads = 0
        /// A release whose download can't succeed as published; it isn't
        /// downloaded by itself again until the person asks.
        var brokenRelease: String?
        /// The release whose failing downloads the person was told about.
        var reportedDownload: String?
        /// When background checks began to fail while online.
        var checksSince: Date?
        var reportedCheck = false
    }

    /// Background restarts the server refused in a row, to ask less often.
    private struct IdleRestartBackoff {
        var refusals = 0
        var lastAttempt: Date?

        func waits(now: Date = Date()) -> Bool {
            guard refusals > 0, let lastAttempt else { return false }
            let delay = UpdaterController.idleRestartDelays[min(refusals - 1, UpdaterController.idleRestartDelays.count - 1)]
            return now.timeIntervalSince(lastAttempt) < delay
        }
    }

    private var phase: Phase = .idle {
        didSet { publish() }
    }

    public private(set) var status: UpdaterStatus = .idle {
        didSet { if status != oldValue { host?.updaterDidChange() } }
    }

    /// The downloaded release waiting to install.
    public private(set) var prepared: PreparedUpdate? {
        didSet { publish() }
    }
    /// A release newer than `prepared`, not downloaded yet.
    public private(set) var available: UpdateManifest? {
        didSet { publish() }
    }
    /// The last time an update check completed.
    public private(set) var lastCheckDate: Date?
    /// Why an automatic background download is paused, if it is.
    public private(set) var downloadHold: UpdateDownloadHold?
    /// Whether the person asked to install the ready update once Tab is put away.
    public private(set) var relaunchWhenIdle = false
    /// What kept the outdated server from restarting by itself last time.
    public private(set) var serverWork: ServerWork?
    /// A newer release this Mac's macOS is too old for, said in words.
    public private(set) var systemNote: String?
    /// How the app starts again once this process exits, after an installed
    /// update asked to quit. Cleared when the quit is cancelled.
    private(set) var pendingRelaunch: PreparedUpdate.Relaunch?

    private weak var host: UpdaterHost?
    private let files: UpdaterFiles
    private let quietRelaunch: Bool
    /// The time now, which tests choose.
    private let clock: () -> Date
    /// This app's version, which tests choose.
    private let appVersion: String
    private var downloader: UpdateDownloader
    private var installation: Installation?
    private var settings: UpdateSettings
    private var operations: UpdaterOperations
    private var networkState = UpdateNetworkState.unconstrained
    private var networkMonitor: UpdateNetworkMonitor?
    private var automaticInstaller: AutomaticUpdateInstaller?
    private var startTask: Task<Void, Never>?
    private var checkTimer: Timer?
    private var noticeTimer: Timer?
    private var downloadRetryTimer: Timer?
    /// A check the person asked for before the installation was found.
    private var manualCheckPending = false
    /// A background check failed while offline; coming back online retries it.
    private var needsOnlineCheck = false
    /// An idle outdated server is being stopped.
    private var stoppingOutdatedServer = false
    private var backoff = IdleRestartBackoff()
    private var failures = Failures()
    private var dismissed = Dismissed()
    /// When the downloaded release became ready.
    private var readySince: Date?
    /// A ready release the person asked about, by checking or downloading
    /// it, so the chip says it is ready even when it installs by itself.
    private var announcedReady: String?
    /// The version a quiet relaunch installed, announced once Tab comes forward.
    private var pendingUpdatedNotice: String?
    /// The sample chip on show in debug builds, which never update.
    private var previewIndex: Int?

    private var notice: UpdateNotice? {
        didSet {
            guard notice != oldValue else { return }
            scheduleNoticeExpiry()
            host?.updaterDidChange()
        }
    }

    // MARK: Life cycle

    /// - Parameters:
    ///   - dirs: the profile, which keeps the pending update record.
    ///   - settings: automatic download and idle install preferences.
    ///   - configuration: the session configuration for downloads, carrying
    ///     the app's proxy when it is used for the whole app.
    ///   - quietRelaunch: this launch is a relaunch into an update the
    ///     person didn't start, so its announcement waits for them.
    public convenience init(
        host: UpdaterHost,
        dirs: TabDirs,
        settings: UpdateSettings = UpdateSettings(),
        configuration: URLSessionConfiguration = .ephemeral,
        quietRelaunch: Bool = false
    ) {
        self.init(host: host, dirs: dirs, settings: settings, operations: UpdaterOperations(),
                  downloader: UpdateDownloader(configuration: configuration), quietRelaunch: quietRelaunch)
    }

    init(
        host: UpdaterHost,
        dirs: TabDirs,
        prepared: PreparedUpdate? = nil,
        installation: Installation? = nil,
        settings: UpdateSettings = UpdateSettings(),
        settleDelay: TimeInterval = AutomaticUpdateInstaller.defaultSettleDelay,
        appVersion: String = Release.version,
        operations: UpdaterOperations,
        downloader: UpdateDownloader = UpdateDownloader(),
        quietRelaunch: Bool = false,
        clock: @escaping () -> Date = Date.init
    ) {
        self.host = host
        self.clock = clock
        self.settings = settings
        self.appVersion = appVersion
        self.operations = operations
        self.downloader = downloader
        self.quietRelaunch = quietRelaunch
        files = UpdaterFiles(dirs)
        lastCheckDate = UpdateCheckState.load(from: files.checkState)
        self.installation = installation ?? prepared?.installation
        self.prepared = prepared
        if prepared != nil { readySince = Date() }
        configureAutomation(settleDelay: settleDelay)
        publish()
    }

    private func configureAutomation(settleDelay: TimeInterval) {
        let installer = AutomaticUpdateInstaller(
            settleDelay: settleDelay,
            evaluate: { [weak self] in
                guard let self else { return .noUpdateReady }
                return self.quietWorkObstacle()
            },
            onTrigger: { [weak self] in self?.runQuietWork() }
        )
        installer.onWake = { [weak self] in self?.cameForward() }
        automaticInstaller = installer
    }

    /// Finds the installation, restores a pending update, checks now and
    /// every hour. Debug builds and apps not signed with a Developer ID
    /// never check.
    public func start() {
        guard installation == nil, startTask == nil else { return }
        let files = files
        startTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { () -> Result<Startup, UpdateError> in
                do {
                    let installation = try Installation.detect(owner: files.root.path)
                    let pending = PendingUpdateRecord.restore(files.record, installation: installation)
                    installation.cleanUp(keeping: pending?.update.staging)
                    return .success(Startup(installation: installation, pending: pending,
                                            updated: UpdatedMarker.take(files.updated)))
                } catch let error as UpdateError {
                    return .failure(error)
                } catch {
                    return .failure(.unavailable(error.localizedDescription))
                }
            }.value
            guard let self, !Task.isCancelled else { return }
            self.startTask = nil
            self.started(result)
        }
    }

    private struct Startup: Sendable {
        var installation: Installation
        var pending: PendingUpdateRecord.Restored?
        var updated: String?
    }

    private func started(_ result: Result<Startup, UpdateError>) {
        switch result {
        case .failure(let error):
            phase = .unavailable(error.description)
            Log.updates.info("updates unavailable: \(error.description, privacy: .public)")
            if manualCheckPending {
                manualCheckPending = false
                notice = .unavailable(error.description)
            }
        case .success(let startup):
            installation = startup.installation
            prepared = startup.pending?.update
            if let pending = startup.pending { readySince = pending.preparedAt ?? Date() }
            if let updated = startup.updated { announceUpdate(updated) }
            startMonitors()
            let manual = manualCheckPending
            manualCheckPending = false
            check(manual: manual)
            let timer = Timer.scheduledTimer(withTimeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.check() }
            }
            timer.tolerance = 600
            checkTimer = timer
            reconcile()
        }
    }

    /// Says which version was installed: now, or once a quiet relaunch's
    /// Tab comes forward, so the note isn't gone before the person sees it.
    private func announceUpdate(_ version: String) {
        if quietRelaunch, host?.automaticInstallEnvironment.isAppActive != true {
            pendingUpdatedNotice = version
        } else {
            notice = .updated(version: version)
        }
    }

    private func startMonitors() {
        if networkMonitor == nil {
            let monitor = UpdateNetworkMonitor { [weak self] state in
                self?.networkStateDidChange(state)
            }
            networkMonitor = monitor
            monitor.start()
        }
        automaticInstaller?.startObserving()
        automaticInstaller?.reevaluate()
    }

    /// Stops background checks, transfers and observers.
    public func stop() {
        startTask?.cancel()
        startTask = nil
        for timer in [checkTimer, noticeTimer, downloadRetryTimer] { timer?.invalidate() }
        checkTimer = nil
        noticeTimer = nil
        downloadRetryTimer = nil
        switch phase {
        case .checking(let check):
            check.task?.cancel()
            phase = .idle
        case .downloading(let download):
            download.task?.cancel()
            phase = .idle
        case .restartingServer(let restart):
            restart.timer?.invalidate()
        default:
            break
        }
        networkMonitor?.stop()
        networkMonitor = nil
        automaticInstaller?.stop()
    }

    /// Applies updated automation preferences from Settings.
    public func setSettings(_ newSettings: UpdateSettings) {
        guard newSettings != settings else { return }
        settings = newSettings
        maybeStartAutomaticDownload()
        automaticInstaller?.reevaluate()
        host?.updaterDidChange()
    }

    /// Uses a new session configuration, such as after the proxy changed.
    public func setSessionConfiguration(_ configuration: URLSessionConfiguration) {
        downloader.invalidate()
        downloader = UpdateDownloader(configuration: configuration)
    }

    // MARK: What the person sees

    /// App termination must not cancel a bundle replacement in progress.
    var isInstalling: Bool {
        if case .installing = phase { return true }
        return false
    }

    /// Server controls wait while an update is being installed or downloaded.
    var canRestartServer: Bool { !isBusy }

    /// Whether the window should mention a restart of the server: one the
    /// person started, not one running in the background.
    public var mentionsServerRestart: Bool {
        if case .restartingServer(let restart) = phase { return !restart.quiet }
        return false
    }

    var serverRestartFailure: String? {
        guard case .serverRestartFailed(let reason) = notice else { return nil }
        return "Couldn’t restart the server. \(UpdateChip.sentence(reason))"
    }

    /// Whether the current ready update can be scheduled for quiet idle relaunch.
    public var canRelaunchWhenIdle: Bool {
        guard prepared != nil, host?.localServerBuild != nil else { return false }
        return installServerReady
    }

    /// The window's update chip, if it has something to say.
    public var chip: UpdateChip? {
        if let previewIndex { return UpdateChip.previews[previewIndex] }
        guard let host else { return nil }
        let server = host.localServerBuild
        let ready = prepared.flatMap { prepared -> UpdateChip.Ready? in
            guard prepared.version != dismissed.ready, let server else { return nil }
            return UpdateChip.Ready(version: prepared.version, compatible: UpdateDecision.isCompatible(prepared.manifest, with: server))
        }
        var outdatedServer: String?
        if let version = server?.version, version != dismissed.server,
           UpdateDecision.isOutdated(serverVersion: version, appVersion: appVersion) {
            outdatedServer = version
        }
        let offered = available.map(\.version).flatMap { $0 == dismissed.available ? nil : $0 }
        var showsDownload = true
        var quietInstall = false
        var quietRestart = false
        switch phase {
        case .downloading(let download): showsDownload = !download.background && download.version != dismissed.download
        case .installing(let install): quietInstall = install.quiet
        case .installed(let installed): quietInstall = installed.quiet
        case .restartingServer(let restart): quietRestart = restart.quiet
        default: break
        }
        let readyQuiet = readyInstallsItself && (prepared?.version).map { $0 != announcedReady } ?? true
        let quiet = UpdateChip.Quiet(ready: readyQuiet, server: serverRestartsItself,
                                     serverRestart: quietRestart, install: quietInstall)
        // Only a release that really installs by itself is said to.
        let installsWhileAway = (relaunchWhenIdle || settings.automaticInstall) && installServerReady
        return UpdateChip.make(status: status, notice: notice, checking: showsManualCheck, showsDownload: showsDownload,
                               available: downloadingVersion == nil ? offered : nil, downloadHold: downloadHold,
                               ready: ready, relaunchWhenIdle: installsWhileAway,
                               outdatedServer: outdatedServer, sessions: host.runningSessionCount, agents: host.runningAgentCount,
                               waitingForServer: server == nil && prepared?.version != dismissed.ready ? prepared?.version : nil,
                               keepsTerminals: host.localServerKeepsTerminals, quiet: quiet)
    }

    /// Status and primary action for Settings → General → Updates.
    public var summary: UpdaterSummary {
        let app = Release.appName
        let current = "\(app) \(Release.version)"
        let idleReady = canRelaunchWhenIdle
        let idleArmed = relaunchWhenIdle || settings.automaticInstall
        switch status {
        case .unavailable(let reason):
            return UpdaterSummary(detail: "\(current) · \(reason)", buttonTitle: "Check for Updates", buttonEnabled: false)
        case .checking:
            return UpdaterSummary(detail: "\(current) · Checking for updates…", buttonTitle: "Checking…", buttonEnabled: false)
        case let .downloading(version, progress):
            let percent = progress.map { " \(Int(($0 * 100).rounded(.down)))%" } ?? ""
            return UpdaterSummary(detail: "Downloading \(app) \(version)…\(percent)", buttonTitle: "Downloading…", buttonEnabled: false)
        case .preparing(let version):
            return UpdaterSummary(detail: "Verifying \(app) \(version)…", buttonTitle: "Verifying…", buttonEnabled: false)
        case .installing(let version):
            return UpdaterSummary(detail: "Installing \(app) \(version)…", buttonTitle: "Installing…", buttonEnabled: false)
        case .installed(let version):
            return UpdaterSummary(detail: "\(app) \(version) is installed. Restart to open it.",
                                  buttonTitle: "Restart", buttonEnabled: true, action: .install)
        case .restartingServer:
            return UpdaterSummary(detail: "Restarting the local server…", buttonTitle: "Restarting…", buttonEnabled: false)
        case .ready(let version):
            let note: String
            if idleReady && idleArmed {
                note = "\(app) \(version) is ready. It installs while you’re away or \(app) is hidden, or when it quits."
            } else if installsAtQuit {
                note = "\(app) \(version) is ready. It installs when \(app) quits."
            } else {
                note = "\(app) \(version) is ready. Restart \(app) to install it."
            }
            return UpdaterSummary(detail: note, buttonTitle: "Restart to Update", buttonEnabled: host?.localServerBuild != nil,
                                  action: .install, canRelaunchWhenIdle: idleReady, relaunchWhenIdle: idleArmed)
        case .available(let version):
            let note: String
            switch downloadHold {
            case .lowDataMode?: note = "\(app) \(version) is available. Download paused in Low Data Mode."
            case .hotspot?: note = "\(app) \(version) is available. Download paused on hotspot."
            case nil: note = "\(app) \(version) is available."
            }
            return UpdaterSummary(detail: note, buttonTitle: "Download", buttonEnabled: true, action: .download)
        case .idle:
            var detail = current
            if let lastCheckDate {
                let formatted = Self.relativeDateFormatter.localizedString(for: lastCheckDate, relativeTo: Date())
                detail += " · Last checked \(formatted)."
            }
            if let systemNote { detail += " \(systemNote)" }
            return UpdaterSummary(detail: detail)
        }
    }

    /// What Settings → Server says about an outdated server, when it is.
    public var serverUpdateDetail: String? {
        guard let version = host?.localServerBuild?.version,
              UpdateDecision.isOutdated(serverVersion: version, appVersion: appVersion) else { return nil }
        guard serverRestartsItself else { return UpdateChip.serverUpdateMessage(version: version) }
        let app = Release.appName
        if let serverWork, !serverWork.isIdle {
            return "The server still runs \(app) \(version). It restarts on \(appVersion) once \(UpdateChip.waiting(for: serverWork)) finish, while you’re away. Terminals reopen where they were."
        }
        return "The server still runs \(app) \(version). It restarts on \(appVersion) while you’re away and nothing is working. Terminals reopen where they were."
    }

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    /// Derives `status` from what the updater does and holds.
    private func publish() {
        switch phase {
        case .idle:
            if let available {
                status = .available(version: available.version)
            } else {
                status = prepared.map { .ready(version: $0.version) } ?? .idle
            }
        case .unavailable(let reason): status = .unavailable(reason)
        case .checking: status = .checking
        case .downloading(let download):
            status = download.verifying ? .preparing(version: download.version)
                : .downloading(version: download.version, progress: download.progress)
        case .installing(let install): status = .installing(version: install.version)
        case .installed(let installed): status = .installed(version: installed.version)
        case .restartingServer: status = .restartingServer
        }
    }

    private var isBusy: Bool {
        switch phase {
        case .idle, .unavailable: return false
        default: return true
        }
    }

    private var downloadingVersion: String? {
        if case .downloading(let download) = phase { return download.version }
        return nil
    }

    /// A check the person asked for runs, or waits for the updater to start.
    private var showsManualCheck: Bool {
        if case .checking(let check) = phase { return check.manual }
        return manualCheckPending && installation == nil
    }

    private func scheduleNoticeExpiry() {
        noticeTimer?.invalidate()
        noticeTimer = nil
        guard let notice, let lifetime = notice.lifetime else { return }
        noticeTimer = Timer.scheduledTimer(withTimeInterval: lifetime, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.notice == notice else { return }
                self.notice = nil
            }
        }
    }

    // MARK: The person's actions

    /// Check for Updates…: checks now and reports on the chip, bringing
    /// back whatever it had hidden, and retries a release that failed.
    public func checkForUpdates() {
        dismissed = Dismissed()
        failures.brokenRelease = nil
        switch phase {
        case .installing, .installed, .restartingServer:
            host?.updaterDidChange()
            return
        case .downloading(var download):
            download.background = false
            phase = .downloading(download)
            host?.updaterDidChange()
            return
        case .checking(var check):
            check.manual = true
            phase = .checking(check)
            host?.updaterDidChange()
            return
        case .unavailable(let reason):
            notice = .unavailable(reason)
            host?.updaterDidChange()
            return
        case .idle:
            break
        }
        notice = nil
        guard installation != nil else {
            manualCheckPending = true
            host?.updaterDidChange()
            return
        }
        check(manual: true)
    }

    /// Closes the chip: a confirmation goes back to what it asked about, a
    /// download carries on out of view, and an available or ready release or
    /// an outdated server stays hidden until something newer or a check the person asks for.
    public func dismissChip() {
        if previewIndex != nil {
            previewIndex = nil
            host?.updaterDidChange()
            return
        }
        guard let dismissal = chip?.dismissal else { return }
        switch dismissal {
        case .notice: notice = nil
        case .download(let version): dismissed.download = version
        case .available(let version): dismissed.available = version
        case .ready(let version): dismissed.ready = version
        case .server(let version): dismissed.server = version
        }
        host?.updaterDidChange()
    }

    /// Runs the chip's button.
    public func handle(_ action: UpdateChip.Action) {
        if previewIndex != nil {
            previewNextChip()
            return
        }
        if case .checking(let check) = phase {
            switch action {
            case .download, .update, .restartServer, .endTerminalsAndUpdate, .endTerminalsAndRestartServer,
                 .updateStoppingWork, .restartServerStoppingWork:
                check.task?.cancel()
                phase = .idle
            default: break
            }
        }
        switch action {
        case .download:
            download(background: false)
        case .update:
            update()
        case .endTerminalsAndUpdate:
            install(.endTerminals)
        case .updateStoppingWork:
            install(.restartServer(onlyWhenIdle: false))
        case .restartServer:
            guard !isBusy else { return }
            dismissed.server = nil
            if host?.localServerKeepsTerminals == true {
                restartServer(keepingTerminals: true, onlyWhenIdle: true)
            } else {
                notice = .confirmServerRestart
            }
        case .endTerminalsAndRestartServer:
            restartServer(keepingTerminals: false, onlyWhenIdle: false)
        case .restartServerStoppingWork:
            restartServer(keepingTerminals: true, onlyWhenIdle: false)
        case .checkAgain:
            checkForUpdates()
        case .showChangelog:
            notice = nil
        }
    }

    /// Arms a one-shot quiet relaunch for the ready update once Tab is put away.
    public func scheduleRelaunchWhenIdle() {
        guard canRelaunchWhenIdle, !isBusy else { return }
        relaunchWhenIdle = true
        automaticInstaller?.startObserving()
        automaticInstaller?.reevaluate()
        host?.updaterDidChange()
    }

    /// Shows the next sample of every chip state, for debug builds: a
    /// chip's button steps on, and closing it ends the preview.
    public func previewNextChip() {
        previewIndex = ((previewIndex ?? -1) + 1) % UpdateChip.previews.count
        host?.updaterDidChange()
    }

    // MARK: Events

    /// Reacts to network changes: resumes paused background downloads once the
    /// network is unconstrained, and retries a failed offline check when online.
    func networkStateDidChange(_ state: UpdateNetworkState) {
        let wasOnline = networkState.isOnline
        guard state != networkState else { return }
        networkState = state
        if state.isOnline, !wasOnline, needsOnlineCheck, !isBusy, installation != nil {
            needsOnlineCheck = false
            check()
            return
        }
        maybeStartAutomaticDownload()
    }

    /// Re-evaluates whether an armed quiet relaunch can start now.
    func reevaluateAutomaticInstall() {
        automaticInstaller?.reevaluate()
    }

    /// Tab came forward or the Mac woke: an overdue check runs, a Tab.app
    /// replaced meanwhile is noticed, and a deferred announcement shows.
    func cameForward() {
        if let version = pendingUpdatedNotice, host?.automaticInstallEnvironment.isAppActive == true {
            pendingUpdatedNotice = nil
            notice = .updated(version: version)
        }
        guard let installation, !isBusy else { return }
        if let onDisk = Self.versionOnDisk(installation), ReleaseVersion.isNewer(onDisk, than: appVersion) {
            phase = .installed(Installed(version: onDisk, quiet: false))
            return
        }
        if lastCheckDate.map({ Date().timeIntervalSince($0) >= Self.checkInterval }) ?? true { check() }
    }

    /// The version of the app at the installation's path, which may be newer
    /// than this process if someone replaced it.
    nonisolated static func versionOnDisk(_ installation: Installation) -> String? {
        guard let info = NSDictionary(contentsOf: installation.bundle.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
        else { return nil }
        return Release.version(ofBundle: info)
    }

    /// Call when the local server connects, or its sessions or activity
    /// change: a server restart finishes once the new build answers, and an
    /// older server left running by an earlier update is replaced once idle.
    public func reconcile() {
        guard let host else { return }
        if case .restartingServer(let restart) = phase {
            guard let instance = host.localServerInstance, instance != restart.replacing,
                  let build = host.localServerBuild,
                  !UpdateDecision.isOutdated(serverVersion: build.version, appVersion: appVersion) else { return }
            restart.timer?.invalidate()
            phase = .idle
            serverWork = nil
            backoff = IdleRestartBackoff()
            if !restart.quiet { notice = .serverRestarted(version: build.version) }
            automaticInstaller?.reevaluate()
            return
        }
        // An outdated server nothing needs is replaced at once.
        guard !isBusy, host.localServerBuild != nil, !stoppingOutdatedServer,
              host.runningAgentCount == 0,
              UpdateDecision.shouldReplaceServer(serverVersion: host.localServerBuild?.version, appVersion: appVersion,
                                                 sessions: host.runningSessionCount)
        else {
            automaticInstaller?.reevaluate()
            return
        }
        stoppingOutdatedServer = true
        Task { [weak self] in
            _ = await host.stopLocalServerIfIdle()
            self?.stoppingOutdatedServer = false
        }
    }

    // MARK: Checking

    /// Asks the feed for a newer release; downloading waits for the person
    /// unless automatic downloads are on.
    private func check(manual: Bool = false) {
        guard !isBusy, installation != nil else { return }
        let downloader = downloader
        let operations = operations
        var check = Check(manual: manual)
        let id = check.id
        check.task = Task { [weak self] in
            let result: Result<UpdateManifest?, Error>
            do {
                result = .success(try await operations.latest(downloader))
            } catch {
                result = .failure(error)
            }
            self?.finishCheck(result, id: id)
        }
        phase = .checking(check)
    }

    /// The feed's release when it replaces the downloaded one, if any. A
    /// stale feed must not move a download back.
    nonisolated static func newerRelease(_ latest: UpdateManifest?, than downloaded: String?) -> UpdateManifest? {
        guard let latest else { return nil }
        guard let downloaded else { return latest }
        return ReleaseVersion.isNewer(latest.version, than: downloaded) ? latest : nil
    }

    private func finishCheck(_ result: Result<UpdateManifest?, Error>, id: UUID) {
        guard case .checking(let check) = phase, check.id == id else { return }
        let manual = check.manual
        phase = .idle
        switch result {
        case .failure(UpdateError.systemTooOld(let version, let minimum)):
            // Not a failure: this Mac stays on the release it can run.
            checkSucceeded()
            systemNote = UpdateError.systemTooOld(version: version, minimum: minimum).description
            if manual { notice = .unavailable(systemNote ?? "") }
        case .failure(let error):
            Log.updates.error("update check failed: \(String(describing: error), privacy: .public)")
            let offline = !networkState.isOnline || Self.isOfflineError(error)
            if offline { needsOnlineCheck = true }
            if manual {
                notice = .checkFailed(UpdateChip.reason(error))
            } else if !offline {
                backgroundCheckFailed(error)
            }
        case .success(let latest):
            checkSucceeded()
            systemNote = nil
            if case .checkFailed = notice { notice = nil }
            let next = Self.newerRelease(latest, than: prepared?.version)
            if next?.version != available?.version {
                // A new release doesn't wait out the last one's retries.
                failures.downloads = 0
                failures.reportedDownload = nil
                downloadRetryTimer?.invalidate()
                downloadRetryTimer = nil
            }
            available = next
            if available != nil {
                maybeStartAutomaticDownload()
                // The person asked: the download they started shows, rather
                // than the chip going away while it runs out of view.
                if manual, case .downloading(var download) = phase {
                    download.background = false
                    phase = .downloading(download)
                }
            } else if manual {
                if let prepared {
                    announcedReady = prepared.version
                } else {
                    notice = .upToDate(version: appVersion)
                }
            }
        }
        host?.updaterDidChange()
        reconcile()
    }

    private func checkSucceeded() {
        needsOnlineCheck = false
        failures.checksSince = nil
        failures.reportedCheck = false
        let now = Date()
        lastCheckDate = now
        UpdateCheckState.save(now, to: files.checkState)
    }

    /// Background checks that keep failing while online are said once a
    /// day has passed, so a Mac never stays behind without a word.
    private func backgroundCheckFailed(_ error: Error) {
        let since = failures.checksSince ?? clock()
        failures.checksSince = since
        guard !failures.reportedCheck, clock().timeIntervalSince(since) >= Self.checkFailureNoticeDelay else { return }
        failures.reportedCheck = true
        notice = .checkFailed(UpdateChip.reason(error))
    }

    private static func isOfflineError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed: return true
        default: return false
        }
    }

    // MARK: Downloading

    private var wantsAutomaticDownload: Bool {
        settings.automaticDownloads || settings.automaticInstall
    }

    /// Starts downloading `available` in the background when enabled and the
    /// network is neither in Low Data Mode nor on a hotspot; records the hold
    /// otherwise. A release whose download can't succeed waits for the person.
    private func maybeStartAutomaticDownload() {
        let wanted = wantsAutomaticDownload && available != nil && available?.version != failures.brokenRelease
        guard wanted, installation != nil, !isBusy else {
            if !wanted, downloadHold != nil {
                downloadHold = nil
                host?.updaterDidChange()
            }
            return
        }
        if let hold = networkState.hold {
            if downloadHold != hold {
                downloadHold = hold
                host?.updaterDidChange()
            }
            return
        }
        guard networkState.isOnline, downloadRetryTimer == nil else { return }
        download(background: true)
    }

    /// Downloads and verifies the available release. Downloads the person
    /// starts show progress and bypass Low Data Mode and hotspot holds;
    /// background ones stay quiet until ready.
    private func download(background: Bool) {
        guard let manifest = available, let installation, !isBusy else { return }
        if !background {
            downloadRetryTimer?.invalidate()
            downloadRetryTimer = nil
            failures.brokenRelease = nil
            notice = nil
        }
        let downloader = downloader
        let operations = operations
        downloadHold = nil
        var download = Download(version: manifest.version, progress: manifest.size == nil ? nil : 0, background: background)
        let id = download.id
        download.task = Task { [weak self] in
            let result: Result<PreparedUpdate, Error>
            do {
                result = .success(try await operations.downloadAndPrepare(
                    downloader, manifest, installation,
                    { fraction in Task { @MainActor in self?.downloadProgressed(id, fraction) } },
                    { Task { @MainActor in self?.downloadVerifying(id) } }
                ))
            } catch {
                result = .failure(error)
            }
            guard let self, self.isDownloading(id) else {
                // Cancelled or replaced: nothing will install this one.
                if case .success(let update) = result { Task.detached(priority: .utility) { update.discard() } }
                return
            }
            self.finishDownload(result)
        }
        phase = .downloading(download)
    }

    private func isDownloading(_ id: UUID) -> Bool {
        if case .downloading(let download) = phase { return download.id == id }
        return false
    }

    private func downloadProgressed(_ id: UUID, _ fraction: Double) {
        guard case .downloading(var download) = phase, download.id == id, !download.verifying else { return }
        download.progress = fraction
        phase = .downloading(download)
    }

    private func downloadVerifying(_ id: UUID) {
        guard case .downloading(var download) = phase, download.id == id else { return }
        download.verifying = true
        phase = .downloading(download)
    }

    private func finishDownload(_ result: Result<PreparedUpdate, Error>) {
        guard case .downloading(let download) = phase else { return }
        phase = .idle
        switch result {
        case .failure(let error):
            Log.updates.error("update download failed: \(String(describing: error), privacy: .public)")
            downloadFailed(download.version, error, shown: !download.background)
        case .success(let update):
            if let previous = prepared, previous.staging != update.staging {
                Task.detached(priority: .utility) { previous.discard() }
            }
            prepared = update
            readySince = Date()
            if !download.background { announcedReady = update.version }
            failures.downloads = 0
            failures.reportedDownload = nil
            if available?.version == update.version { available = nil }
            dismissed.ready = nil
            PendingUpdateRecord.save(update, to: files.record)
            automaticInstaller?.reevaluate()
        }
        host?.updaterDidChange()
        reconcile()
    }

    /// A download that failed tries again later by itself, waiting longer
    /// each time. A release that can't succeed as published isn't tried
    /// again by itself. A download on show is said at once; one out of view
    /// once its failure persists.
    private func downloadFailed(_ version: String, _ error: Error, shown: Bool) {
        failures.downloads += 1
        let reason = UpdateChip.reason(error)
        if Self.isPermanent(error) {
            failures.brokenRelease = version
            notice = .downloadFailed(version: version, reason: reason)
            return
        }
        if shown {
            failures.reportedDownload = version
            notice = .downloadFailed(version: version, reason: reason)
            scheduleDownloadRetry()
            return
        }
        let needsPerson: Bool
        if case UpdateError.notEnoughSpace = error { needsPerson = true } else { needsPerson = false }
        if failures.reportedDownload != version, needsPerson || failures.downloads >= Self.downloadFailuresBeforeNotice {
            failures.reportedDownload = version
            notice = .downloadFailed(version: version, reason: reason)
        }
        scheduleDownloadRetry()
    }

    /// Failures that fail again however often they are retried: the
    /// release as published doesn't verify.
    nonisolated static func isPermanent(_ error: Error) -> Bool {
        switch error as? UpdateError {
        case .invalidBundle?, .invalidFeed?, .checksumMismatch?: return true
        default: return false
        }
    }

    private func scheduleDownloadRetry() {
        let delay = Self.downloadRetryDelays[min(max(failures.downloads - 1, 0), Self.downloadRetryDelays.count - 1)]
        downloadRetryTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.downloadRetryTimer = nil
                self?.maybeStartAutomaticDownload()
            }
        }
        timer.tolerance = delay / 10
        downloadRetryTimer = timer
    }

    // MARK: Quiet work

    /// Whether the ready release can install without asking anyone: the
    /// running server stays, or restarts keeping its terminals when allowed to.
    private var installServerReady: Bool {
        guard let prepared, let host else { return false }
        if UpdateDecision.isCompatible(prepared.manifest, with: host.localServerBuild) { return true }
        return host.localServerBuild != nil && host.localServerKeepsTerminals && settings.automaticServerRestart
    }

    /// Whether quitting installs the ready release, as Settings says.
    private var installsAtQuit: Bool {
        guard prepared != nil, let host, host.localServerBuild != nil,
              settings.automaticInstall || relaunchWhenIdle else { return false }
        switch installMode() {
        case .keepServer: return true
        case .restartServer: return settings.automaticServerRestart
        case .stopIdleServer: return host.runningSessionCount == 0 && host.runningAgentCount == 0
        case .endTerminals: return false
        }
    }

    /// The ready release installs by itself, so it goes unmentioned for a while.
    private var readyInstallsItself: Bool {
        guard settings.automaticInstall || relaunchWhenIdle, installServerReady else { return false }
        return Date().timeIntervalSince(readySince ?? Date()) < Self.readyReminderDelay
    }

    /// The outdated server restarts by itself once nothing works, so it goes unmentioned.
    private var serverRestartsItself: Bool {
        settings.automaticServerRestart && host?.localServerKeepsTerminals == true
    }

    private func installObstacle() -> AutomaticInstallObstacle? {
        guard !isBusy, let host else { return .noUpdateReady }
        let environment = host.automaticInstallEnvironment
        if let obstacle = AutomaticUpdateInstaller.obstacle(
            enabled: settings.automaticInstall || relaunchWhenIdle,
            hasReadyUpdate: prepared != nil && host.localServerBuild != nil,
            serverCompatible: installServerReady,
            environment: environment
        ) { return obstacle }
        // Installing restarts the server too: the same care as restarting it alone.
        if let prepared, !UpdateDecision.isCompatible(prepared.manifest, with: host.localServerBuild) {
            return serverQuietObstacle(environment)
        }
        return nil
    }

    /// What keeps a background server restart from going unnoticed: terminals
    /// reopen with new shells, so the person must be away or have Tab put
    /// away, not just covered; agents at work and a server that just said it
    /// was busy hold it off too.
    private func serverQuietObstacle(_ environment: AutomaticInstallEnvironment) -> AutomaticInstallObstacle? {
        guard environment.isPersonAway || !environment.hasOpenWindow else { return .windowVisible }
        guard (host?.workingAgentCount ?? 0) == 0 else { return .workRunning }
        return backoff.waits() ? .workRunning : nil
    }

    /// The server said what work keeps it from restarting; ask again later.
    private func serverRefusedRestart(_ work: ServerWork) {
        backoff.lastAttempt = Date()
        backoff.refusals += 1
        serverWork = work
        Log.updates.info("server restart waits for \(UpdateChip.waiting(for: work), privacy: .public)")
        host?.updaterDidChange()
    }

    /// What keeps an outdated server from restarting in the background now.
    private func serverRestartObstacle() -> AutomaticInstallObstacle? {
        guard settings.automaticServerRestart else { return .automationOff }
        guard !isBusy, !stoppingOutdatedServer, let host, host.localServerKeepsTerminals,
              let version = host.localServerBuild?.version,
              UpdateDecision.isOutdated(serverVersion: version, appVersion: appVersion) else { return .noUpdateReady }
        return serverQuietObstacle(host.automaticInstallEnvironment)
    }

    private func quietWorkObstacle() -> AutomaticInstallObstacle? {
        guard let install = installObstacle() else { return nil }
        guard let server = serverRestartObstacle() else { return nil }
        // An obstacle the person can clear keeps the idle-time watch going.
        switch install {
        case .automationOff, .noUpdateReady, .incompatibleServer: return server
        default: return install
        }
    }

    private func runQuietWork() {
        if installObstacle() == nil {
            install(installMode(), quiet: true)
        } else if serverRestartObstacle() == nil {
            restartServerQuietly()
        }
    }

    // MARK: Installing

    private enum InstallMode: Equatable {
        /// The running server keeps its terminals until it restarts by itself.
        case keepServer
        /// Stops the server only if no terminal started meanwhile.
        case stopIdleServer
        /// Ends every terminal; the person agreed.
        case endTerminals
        /// Restarts the server keeping its terminals; with `onlyWhenIdle`,
        /// only if no work runs.
        case restartServer(onlyWhenIdle: Bool)
    }

    /// How the ready release installs without asking anyone.
    private func installMode() -> InstallMode {
        guard let prepared, let host, !UpdateDecision.isCompatible(prepared.manifest, with: host.localServerBuild)
        else { return .keepServer }
        return host.localServerKeepsTerminals ? .restartServer(onlyWhenIdle: true) : .stopIdleServer
    }

    private func update() {
        if case .installed = phase {
            // Installed already, by this app or by someone replacing Tab.app.
            pendingRelaunch = .open
            host?.quitForUpdate()
            return
        }
        guard let prepared, let host, let server = host.localServerBuild else { return }
        let compatible = UpdateDecision.isCompatible(prepared.manifest, with: server)
        switch UpdateDecision.step(compatible: compatible, keepsTerminals: host.localServerKeepsTerminals,
                                   sessions: host.runningSessionCount, agents: host.runningAgentCount) {
        case .install: install(.keepServer)
        case .installStoppingIdleServer: install(.stopIdleServer)
        case .installRestartingServer: install(.restartServer(onlyWhenIdle: true))
        case .confirmEndingTerminals: notice = .confirmUpdate
        }
    }

    /// Installs the ready release as Tab quits, without relaunching it: the
    /// next launch opens the new version. Restarts an outdated server that
    /// keeps its terminals too, when nothing works on it. Returns once done.
    public func prepareForQuit() async {
        guard !isInstalling, let host else { return }
        switch phase {
        case .checking(let check):
            check.task?.cancel()
            phase = .idle
        case .downloading(let download):
            // Its staged copy, if verifying finishes, is discarded.
            download.task?.cancel()
            phase = .idle
        default:
            break
        }
        if !isBusy, installsAtQuit {
            await installNow(installMode(), relaunch: .none)
            return
        }
        guard serverRestartsItself, !isBusy, let version = host.localServerBuild?.version,
              UpdateDecision.isOutdated(serverVersion: version, appVersion: appVersion),
              host.workingAgentCount == 0 else { return }
        do {
            if try await host.restartLocalServerKeepingTerminals(onlyWhenIdle: true) == nil {
                // Agents and paired devices keep a server while Tab is closed.
                host.startLocalServer()
            }
        } catch {
            Log.updates.error("server restart at quit failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Starts the app again as the installed update asked, now that this
    /// process is about to exit. Call only once quitting is certain.
    public func relaunchOnTermination() {
        guard let relaunch = pendingRelaunch, let bundle = installation?.bundle else { return }
        pendingRelaunch = nil
        if case .quietly(let presentation) = relaunch { QuietRelaunchMarker.save(presentation, to: files.quietRelaunch) }
        do {
            try operations.relaunch(bundle, relaunch)
        } catch {
            try? FileManager.default.removeItem(at: files.quietRelaunch)
            Log.updates.error("could not schedule the relaunch: \(String(describing: error), privacy: .public)")
        }
    }

    /// Quitting for an installed update was cancelled, such as by unsaved
    /// work: nothing relaunches later, and the chip offers the restart.
    public func terminationCancelled() {
        pendingRelaunch = nil
        if case .installed(var installed) = phase, installed.quiet {
            installed.quiet = false
            phase = .installed(installed)
        }
    }

    /// Replaces the app and relaunches.
    private func install(_ mode: InstallMode, quiet: Bool = false) {
        let presentation = host?.automaticInstallEnvironment.presentation ?? .hidden
        let relaunch: PreparedUpdate.Relaunch = quiet ? .quietly(presentation) : .open
        guard beginInstall(quiet: quiet) else { return }
        Task { [weak self] in await self?.performInstall(mode, relaunch: relaunch) }
    }

    /// Installs now and returns once done, such as while quitting.
    private func installNow(_ mode: InstallMode, relaunch: PreparedUpdate.Relaunch) async {
        guard beginInstall(quiet: relaunch != .open) else { return }
        await performInstall(mode, relaunch: relaunch)
    }

    /// Shows the install as started, unless one can't start now.
    private func beginInstall(quiet: Bool) -> Bool {
        guard let prepared, let host, !isBusy, host.localServerBuild != nil else { return false }
        automaticInstaller?.cancelSettle()
        notice = nil
        phase = .installing(Install(version: prepared.version, quiet: quiet))
        return true
    }

    private func performInstall(_ mode: InstallMode, relaunch: PreparedUpdate.Relaunch) async {
        guard let prepared, let host else {
            phase = .idle
            return
        }
        let quiet = relaunch != .open
        let files = files
        let operations = operations
        do {
            guard try await host.prepareToQuitForUpdate() else {
                phase = .idle
                if !quiet { notice = .unsavedEditors }
                return
            }
            try Task.checkCancellation()
            let lease = try await Task.detached(priority: .userInitiated) {
                try FileLock.tryLock(files.serverStartupLock)
            }.value
            defer { lease.unlock() }
            do {
                try await Task.detached(priority: .userInitiated) { try operations.validate(prepared) }.value
            } catch {
                self.prepared = nil
                if available == nil { available = prepared.manifest }
                try? FileManager.default.removeItem(at: files.record)
                Task.detached(priority: .utility) { prepared.discard() }
                throw error
            }
            try Task.checkCancellation()
            var restartedServer = false
            switch mode {
            case .keepServer:
                // The server may have been replaced by an older one since the person chose.
                guard UpdateDecision.isCompatible(prepared.manifest, with: host.localServerBuild) else {
                    phase = .idle
                    // Decide again for the server that runs now.
                    if !quiet { update() }
                    return
                }
            case .stopIdleServer:
                // A terminal started meanwhile: the chip asks again.
                guard await host.stopLocalServerIfIdle() else {
                    phase = .idle
                    if !quiet {
                        notice = .installFailed("The server is busy with terminals or agents, or could not be reached. Try again once it is idle.")
                    }
                    return
                }
            case .endTerminals:
                if !UpdateDecision.isCompatible(prepared.manifest, with: host.localServerBuild) {
                    try await host.endAllSessions()
                }
            case .restartServer(let onlyWhenIdle):
                if !UpdateDecision.isCompatible(prepared.manifest, with: host.localServerBuild) {
                    if let work = try await host.restartLocalServerKeepingTerminals(onlyWhenIdle: onlyWhenIdle) {
                        phase = .idle
                        if quiet {
                            serverRefusedRestart(work)
                        } else {
                            serverWork = work
                            notice = .confirmUpdateStopping(work)
                        }
                        return
                    }
                    restartedServer = true
                }
            }
            try await Task.detached(priority: .userInitiated) {
                try operations.install(prepared)
                try? FileManager.default.removeItem(at: files.record)
                UpdatedMarker.save(prepared.version, to: files.updated)
            }.value
            phase = .installed(Installed(version: prepared.version, quiet: quiet))
            self.prepared = nil
            available = nil
            relaunchWhenIdle = false
            pendingRelaunch = relaunch == .none ? nil : relaunch
            // Without a relaunch, nothing would bring the new server up for
            // agents and paired devices while Tab is closed.
            if restartedServer, relaunch == .none { host.startLocalServer() }
            if relaunch != .none { host.quitForUpdate() }
        } catch {
            phase = .idle
            Log.updates.error("could not install the update: \(String(describing: error), privacy: .public)")
            if !quiet {
                notice = .installFailed(UpdateChip.reason(error))
            }
        }
    }

    // MARK: Server

    /// Restarts the outdated local server on this app's build. Keeping its
    /// terminals, a restart that would stop work asks first; otherwise the
    /// person already agreed to end them. The chip shows the restart until
    /// the new build answers.
    private func restartServer(keepingTerminals: Bool, onlyWhenIdle: Bool) {
        guard let host, !isBusy else { return }
        notice = nil
        beginServerRestart(quiet: false) { [weak self] id in
            do {
                if keepingTerminals {
                    if let work = try await host.restartLocalServerKeepingTerminals(onlyWhenIdle: onlyWhenIdle) {
                        guard let self, self.cancelServerRestart(id) else { return }
                        self.serverWork = work
                        self.notice = .confirmServerRestartStopping(work)
                    }
                } else {
                    try await host.restartLocalServer()
                }
            } catch {
                self?.serverRestartFailed(UpdateChip.reason(error), id: id)
            }
        }
    }

    /// Asks the outdated server to restart if no work runs; it says what
    /// does otherwise, and the next quiet moment asks again.
    private func restartServerQuietly() {
        guard let host, !isBusy else { return }
        backoff.lastAttempt = Date()
        beginServerRestart(quiet: true) { [weak self] id in
            do {
                guard let work = try await host.restartLocalServerKeepingTerminals(onlyWhenIdle: true) else { return }
                guard let self, self.cancelServerRestart(id) else { return }
                self.serverRefusedRestart(work)
            } catch {
                guard let self, self.cancelServerRestart(id) else { return }
                Log.updates.error("background server restart failed: \(String(describing: error), privacy: .public)")
                // Asked again later, waiting longer each time, as when busy.
                self.backoff.refusals += 1
                self.backoff.lastAttempt = Date()
            }
        }
    }

    /// Shows the restart until the new build answers, or fails it after a while.
    private func beginServerRestart(quiet: Bool, _ work: @escaping @MainActor (UUID) async -> Void) {
        var restart = ServerRestart(quiet: quiet, replacing: host?.localServerInstance)
        let id = restart.id
        restart.timer = Timer.scheduledTimer(withTimeInterval: Self.serverRestartTimeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.serverRestartFailed("The server didn’t come back in time.", id: id)
            }
        }
        restart.task = Task { await work(id) }
        phase = .restartingServer(restart)
        // A restart quicker than the connection noticed is caught here too.
        reconcile()
    }

    /// Ends restart `id` without a word, if it still runs; returns whether it did.
    @discardableResult
    private func cancelServerRestart(_ id: UUID) -> Bool {
        guard case .restartingServer(let restart) = phase, restart.id == id else { return false }
        restart.timer?.invalidate()
        phase = .idle
        return true
    }

    private func serverRestartFailed(_ reason: String, id: UUID) {
        guard case .restartingServer(let restart) = phase, restart.id == id else { return }
        restart.timer?.invalidate()
        restart.task?.cancel()
        phase = .idle
        notice = .serverRestartFailed(restart.quiet ? "It was restarting on \(Release.appName) \(appVersion). \(reason)" : reason)
    }
}
