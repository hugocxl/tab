import CryptoKit
import Foundation
import TabCore
import TabProtocol

/// `agent-providers.json`: the coding agents this server runs, what the last check of
/// each one's CLI found, and the installs and updates it ran. A file this build can't
/// read leaves the defaults in memory and the file untouched until the user saves.
final class AgentProviderStore: @unchecked Sendable {
    let url: URL
    private let baseEnvironment: @Sendable () -> [String: String]
    private let now: @Sendable () -> Date
    private let latestVersions: AgentProviderLatestVersions
    private let lock = NSLock()
    private var current: AgentProviderSettings
    private var health: [String: AgentProviderHealth] = [:]
    private var maintenance: [String: AgentProviderMaintenance] = [:]
    private var running: Task<Void, Never>?
    /// The last install or update started, which the next one waits for, so two never
    /// change the same package store at once.
    private var maintenanceChain: Task<Void, Never>?
    /// Runs after the providers change, so cached model lists are dropped.
    var onChange: (@Sendable () -> Void)?
    /// Refreshes the compatibility manifest from the web, at most hourly; the server sets it,
    /// so tests never reach the network.
    var refreshManifest: (@Sendable () -> Void)?
    /// Called when the providers, or what their checks found, change, so the server tells its clients.
    var onStateChange: (@Sendable (UInt64) -> Void)?
    private var stateRevision: UInt64 = 0
    /// What is watched for a sign-in or an install to finish, touched only on `watchQueue`.
    private var watcher: AgentPathWatcher?
    private var watchedProviders: [String: Set<String>] = [:]
    private let watchQueue = DispatchQueue(label: "tab.agents.providers.watch", qos: .utility)

    /// How long an install or update may run. Package managers can take minutes to
    /// resolve and build, and the output streams meanwhile, so it is generous.
    static let maintenanceTimeout: TimeInterval = 30 * 60
    /// How long an update waits for running conversations of its CLI to finish.
    static let drainTimeout: TimeInterval = 2 * 60
    /// How long a provider that was ready keeps that status after one failed check, which
    /// is checked again then: a CLI that failed once, as while it updated itself or the
    /// network dropped, doesn't flip to an error.
    static let transientFailureGrace: TimeInterval = 30

    /// `--version` results kept across restarts.
    private let probeCache: AgentBinaryProbeCache?
    /// Where the last checks are kept, so a restarted server shows them at once.
    let statusCacheURL: URL?
    /// Updates and runs of the same CLI wait for each other through it.
    private let gate: AgentInstallationGate
    /// Where `AgentUpdateLock` keeps its files.
    private let updateLockDirectory: URL
    /// Providers that were ready and failed a check, since when.
    private var pendingFailures: [String: Date] = [:]
    /// Checks `id` again after `delay`; tests run it at once.
    var scheduleRecheck: @Sendable (_ delay: TimeInterval, _ check: @escaping @Sendable () -> Void) -> Void = { delay, check in
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: check)
    }

    init(url: URL, environment: @escaping @Sendable () -> [String: String] = { AgentProcess.environment() },
         now: @escaping @Sendable () -> Date = { Date() },
         latestVersions: AgentProviderLatestVersions = AgentProviderLatestVersions(),
         probeCache: AgentBinaryProbeCache? = nil, statusCacheURL: URL? = nil,
         gate: AgentInstallationGate = .shared, updateLockDirectory: URL = AgentUpdateLock.defaultDirectory) {
        self.url = url
        baseEnvironment = environment
        self.now = now
        self.latestVersions = latestVersions
        let folder = url.deletingLastPathComponent()
        self.probeCache = probeCache ?? AgentBinaryProbeCache(url: folder.appendingPathComponent("agent-binary-probes.json"))
        self.statusCacheURL = statusCacheURL ?? folder.appendingPathComponent("provider-status-cache.json")
        self.gate = gate
        self.updateLockDirectory = updateLockDirectory
        current = AgentProviderSettings()
        // The settings may hold API keys; the cache, the person's CLIs and accounts.
        Self.restrictPermissions(url)
        Self.restrictPermissions(self.statusCacheURL)
        DispatchQueue.global(qos: .utility).async { AgentProviderLaunch.sweepScratch() }
        defer { hydrate() }
        guard let data = try? Data(contentsOf: url) else { return }
        do {
            let settings = try JSONDecoder().decode(AgentProviderSettings.self, from: data)
            try settings.validate()
            current = settings
        } catch {
            ServerLog.error("\(url.lastPathComponent) is unreadable; using the default agents: \(error)")
        }
    }

    // MARK: Cached checks

    /// One provider's last check, with the CLI it checked.
    private struct CachedStatus: Codable {
        var cli: String
        var health: AgentProviderHealth
    }

    /// What decides which CLI a provider runs, so a cached check of another one is ignored:
    /// a SHA-256 digest of it, since its variables may hold API keys that the cache, unlike
    /// the settings, has no business keeping.
    static func cliIdentity(_ provider: AgentProviderConfig) -> String {
        struct Identity: Encodable {
            var kind: String, executable: String?, home: String?, shadowHome: String?, arguments: [String], environment: [AgentProviderVariable]
        }
        let identity = Identity(kind: provider.kind.rawValue, executable: provider.executable, home: provider.home,
                                shadowHome: provider.shadowHome.map { "\($0)" }, arguments: provider.arguments,
                                environment: provider.environment)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = (try? encoder.encode(identity)) ?? Data(provider.id.utf8)
        return "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Makes an existing file readable by its owner alone, as one an older build wrote may not be.
    private static func restrictPermissions(_ url: URL?) {
        guard let url else { return }
        var status = stat()
        guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_mode & 0o077 != 0 else { return }
        chmod(url.path, 0o600)
    }

    /// Shows the checks the last server kept until this one's own finish. Call from `init`.
    private func hydrate() {
        guard let statusCacheURL, let data = try? Data(contentsOf: statusCacheURL),
              let cached = try? JSONDecoder().decode([String: CachedStatus].self, from: data) else { return }
        lock.withLock {
            for provider in current.providers where provider.enabled {
                guard let entry = cached[provider.id], entry.cli == Self.cliIdentity(provider) else { continue }
                health[provider.id] = entry.health
            }
        }
    }

    /// Keeps the current checks for the next server, atomically.
    private func persistStatus() {
        guard let statusCacheURL else { return }
        let data: Data? = lock.withLock {
            var cached: [String: CachedStatus] = [:]
            for provider in current.providers {
                if let health = health[provider.id] { cached[provider.id] = CachedStatus(cli: Self.cliIdentity(provider), health: health) }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return try? encoder.encode(cached)
        }
        guard let data else { return }
        try? AtomicFile.write(data, to: statusCacheURL)
    }

    var settings: AgentProviderSettings { lock.withLock { current } }

    /// The environment `provider`'s CLI runs in: the server's, with its home folder and variables.
    func launchEnvironment(_ provider: AgentProviderConfig) -> [String: String] {
        AgentProviderLaunch.environment(provider, base: baseEnvironment())
    }

    func state() -> AgentProvidersState {
        lock.withLock {
            AgentProvidersState(settings: current, health: current.providers.compactMap { health[$0.id] },
                                maintenance: current.providers.compactMap { maintenance[$0.id] })
        }
    }

    /// The provider a conversation of `kind` runs, given the ID it chose.
    func provider(_ id: String?, kind: AgentChatProvider) -> AgentProviderConfig {
        settings.provider(id, kind: kind)
    }

    /// Validates, saves, then uses `settings` for conversations that start from now on.
    func write(_ settings: AgentProviderSettings) throws -> AgentProvidersState {
        do {
            try settings.validate()
        } catch {
            throw ServiceError(.badRequest, "The agent providers are invalid")
        }
        let cliChanged = try lock.withLock { () throws -> Bool in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            do {
                try AtomicFile.write(try encoder.encode(settings), to: url)
            } catch {
                throw ServiceError(.persistenceFailed, "Could not save the agent providers: \(error.localizedDescription)")
            }
            return adopt(settings)
        }
        if cliChanged { onChange?() }
        publish()
        return state()
    }

    /// Makes `settings` current; true when a provider's CLI or account may now differ. Call with `lock` held.
    private func adopt(_ settings: AgentProviderSettings) -> Bool {
        let changed = Dictionary(uniqueKeysWithValues: current.providers.map { ($0.id, $0) })
        current = settings
        // A provider whose CLI or account may differ is checked again.
        health = health.filter { id, _ in
            guard let next = settings.provider(id), let previous = changed[id] else { return false }
            return next.enabled && Self.runsTheSameCLI(previous, next)
        }
        maintenance = maintenance.filter { id, run in run.isRunning || settings.provider(id) != nil }
        return settings.providers.contains { next in
            changed[next.id].map { !Self.runsTheSameCLI($0, next) } ?? true
        }
    }

    /// Reads the file again after something outside this store changed it, such as another
    /// app sharing it; this store's own saves read back the same and change nothing.
    func reloadFromDisk() {
        guard let data = try? Data(contentsOf: url),
              let settings = try? JSONDecoder().decode(AgentProviderSettings.self, from: data),
              (try? settings.validate()) != nil else { return }
        let outcome: (different: Bool, cliChanged: Bool) = lock.withLock {
            guard settings != current else { return (false, false) }
            return (true, adopt(settings))
        }
        guard outcome.different else { return }
        if outcome.cliChanged { onChange?() }
        publish()
        // A provider added there is checked as one added here would be.
        _ = refreshingState()
    }

    /// The state, starting a check in the background when a provider was never checked
    /// or its last check is older than the interval, so every reader sees fresh states.
    /// Nothing checks on a timer: a sign-in or install is noticed in the provider's folders,
    /// and this re-check on reading catches the rest, such as a new release, the next time
    /// settings or a conversation look.
    func refreshingState() -> AgentProvidersState {
        let state = state()
        let interval = TimeInterval(state.settings.healthCheckInterval)
        let stale = state.settings.providers.contains { provider in
            guard provider.enabled else { return false }
            guard let checked = state.health(provider.id)?.checkedAt else { return true }
            return interval > 0 && now().timeIntervalSince(checked) > interval
        }
        if stale, lock.withLock({ running == nil }) { Task { _ = await check() } }
        return state
    }

    /// Checks every enabled provider's CLI, joining a check already running.
    func check() async -> AgentProvidersState {
        let task: Task<Void, Never> = lock.withLock {
            if let running { return running }
            let providers = current.providers.filter(\.enabled)
            let task = Task.detached { [weak self] in
                await self?.checkAndRecord(providers)
                self?.lock.withLock { self?.running = nil }
            }
            running = task
            return task
        }
        await task.value
        return state()
    }

    /// Checks only the enabled providers with these IDs, as when a change in one's folders
    /// suggests it was just signed in or installed.
    func check(_ ids: Set<String>) async -> AgentProvidersState {
        let providers = lock.withLock { current.providers.filter { $0.enabled && ids.contains($0.id) } }
        if !providers.isEmpty { await checkAndRecord(providers) }
        return state()
    }

    /// Checks `providers` side by side, keeps what each check found, and tells followers once.
    private func checkAndRecord(_ providers: [AgentProviderConfig]) async {
        var moved = false
        await withTaskGroup(of: AgentProviderHealth.self) { group in
            for provider in providers {
                group.addTask { await self.checked(provider) }
            }
            for await result in group { moved = record(result, periodic: true) || moved }
        }
        persistStatus()
        // A provider now signed in or installed lists other models than before.
        if moved { onChange?() }
        publish()
    }

    // MARK: Following changes

    /// Tells the server's clients the state changed, and watches what the new state calls for.
    private func publish() {
        let revision = lock.withLock { () -> UInt64 in stateRevision += 1; return stateRevision }
        onStateChange?(revision)
        rewatch()
    }

    private func rewatch() {
        watchQueue.async { [weak self] in self?.updateWatcher() }
    }

    /// What is watched now, for tests.
    var watchedPaths: [String: Set<String>] { watchQueue.sync { watchedProviders } }

    /// Runs on `watchQueue`.
    private func updateWatcher() {
        let state = lock.withLock {
            AgentProvidersState(settings: current, health: current.providers.compactMap { health[$0.id] })
        }
        let targets = Self.watchTargets(state, environment: baseEnvironment())
        watchedProviders = targets
        guard watcher?.paths != targets.keys.sorted() else { return }
        watcher?.cancel()
        watcher = targets.isEmpty ? nil : AgentPathWatcher(paths: Array(targets.keys)) { [weak self] changed in
            self?.watchQueue.async { self?.pathsChanged(changed) }
        }
    }

    /// Runs on `watchQueue`.
    private func pathsChanged(_ paths: Set<String>) {
        let ids = paths.reduce(into: Set<String>()) { $0.formUnion(watchedProviders[$1] ?? []) }
        guard !ids.isEmpty else { return }
        Task.detached { [weak self] in _ = await self?.check(ids) }
    }

    /// The paths to watch, each with the providers it concerns: where one that needs signing
    /// in keeps its sign-in, and the folders on PATH for one not installed. A signed-in
    /// provider isn't watched, as its CLI rewrites those files whenever it runs; a sign-out
    /// shows at its next check, or when a conversation says so. Codex is the exception: its
    /// `auth.json` changes only when it signs in, out or refreshes its sign-in, so it stays
    /// watched and `codex logout` or a switch of account elsewhere shows at once. A Codex home
    /// that doesn't exist yet is waited for.
    static func watchTargets(_ state: AgentProvidersState, environment: [String: String]) -> [String: Set<String>] {
        var targets: [String: Set<String>] = [:]
        for provider in state.settings.providers where provider.enabled {
            guard let health = state.health(provider.id) else { continue }
            let paths: [String]
            if !health.installed {
                let launch = AgentProviderLaunch.environment(provider, base: environment)
                let explicit = provider.executable.map(AgentProviderLaunch.expand).flatMap { $0.contains("/") ? [$0] : nil } ?? []
                paths = explicit + (launch["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
            } else if health.auth == .signedOut {
                paths = AgentProviderLaunch.signInLocations(provider, environment: environment)
            } else if provider.kind == .codex {
                paths = AgentProviderLaunch.signInLocations(provider, environment: environment).filter { $0.hasSuffix("/auth.json") }
            } else {
                continue
            }
            for path in paths { targets[(path as NSString).standardizingPath, default: []].insert(provider.id) }
        }
        return targets
    }
    /// Checks `provider` as `check` would, saved or not, changing nothing: the Add Provider
    /// dialog's view of what it is filling in.
    func probe(_ provider: AgentProviderConfig) async -> AgentProviderHealth {
        await checked(provider, prepare: false)
    }

    /// `provider`'s CLI, sign-in and version against its latest release.
    private func checked(_ provider: AgentProviderConfig, freshLatest: Bool = false, prepare: Bool = true) async -> AgentProviderHealth {
        let environment = baseEnvironment()
        let at = now()
        let probes = probeCache
        var health = (try? await runBlocking { Self.check(provider, environment: environment, now: at, prepare: prepare, probes: probes) })
            ?? AgentProviderHealth(provider: provider.id, installed: false, checkedAt: at)
        await advise(&health, provider: provider, environment: environment, freshLatest: freshLatest)
        return health
    }

    /// Keeps a check's result; true when the provider was installed, signed in or out, or changed version since.
    /// A `periodic` check that finds a ready provider failing is kept back for
    /// `transientFailureGrace` and made again then; only a second failure shows.
    @discardableResult
    private func record(_ result: AgentProviderHealth, periodic: Bool = false) -> Bool {
        let outcome: (moved: Bool, recheck: Bool) = lock.withLock {
            guard current.provider(result.provider) != nil else { return (false, false) }
            let before = health[result.provider]
            if periodic, var kept = before, kept.status == .ready, result.status == .error {
                if let since = pendingFailures[result.provider] {
                    if now().timeIntervalSince(since) < Self.transientFailureGrace { return (false, false) }
                } else {
                    pendingFailures[result.provider] = now()
                    kept.checkedAt = result.checkedAt
                    health[result.provider] = kept
                    return (false, true)
                }
            }
            pendingFailures[result.provider] = nil
            health[result.provider] = result
            guard let before else { return (false, false) }
            return (before.installed != result.installed || before.auth != result.auth || before.email != result.email
                || before.version != result.version, false)
        }
        if outcome.recheck {
            let id = result.provider
            scheduleRecheck(Self.transientFailureGrace) { [weak self] in
                Task.detached { _ = await self?.check([id]); self?.persistStatus() }
            }
        }
        return outcome.moved
    }

    private static func runsTheSameCLI(_ a: AgentProviderConfig, _ b: AgentProviderConfig) -> Bool {
        a.executable == b.executable && a.home == b.home && a.shadowHome == b.shadowHome && a.environment == b.environment
            && a.arguments == b.arguments
    }

    // MARK: Versions and updates

    /// Adds how the CLI compares with its latest release and the oldest Tab supports.
    private func advise(_ health: inout AgentProviderHealth, provider: AgentProviderConfig,
                        environment base: [String: String], freshLatest: Bool) async {
        let spec = provider.kind.spec
        let environment = AgentProviderLaunch.environment(provider, base: base)
        guard health.installed, let path = health.executablePath else {
            if let install = AgentProviderInstallation.install(spec, environment: environment) {
                health.installCommand = install.line
                health.canInstall = true
            } else {
                health.installCommand = spec.installCommand
            }
            health.status = health.derivedStatus
            return
        }
        let version = health.version
        let installation = (try? await runBlocking {
            AgentProviderInstallation.detect(URL(fileURLWithPath: path), spec: spec, environment: environment, version: version)
        }) ?? .manual
        let latest: String?
        if let source = installation.latestSource(spec, version: version) {
            latest = await latestVersions.latest(source, fresh: freshLatest)
        } else {
            latest = nil
        }
        let update = installation.updateStep(spec)
        health.versionAdvisory = Self.advisory(version: health.version, latest: latest, minimum: spec.minimumVersion,
            installedBy: installation.label,
            updateCommand: installation.update.map { AgentProviderInstallation.commandLine($0.executable, $0.arguments) }
                ?? installation.manualCommand ?? spec.installCommand,
            canUpdate: update != nil, checkedAt: now())
        if health.versionAdvisory?.status == .unsupported, let minimum = spec.minimumVersion {
            let fix = update == nil ? "Update it" : "Update it from Settings › Agents"
            health.message = [health.message, "\(provider.title) \(health.version ?? "") is older than \(minimum), the oldest version Tab works with. \(fix)."]
                .compactMap { $0 }.joined(separator: " ")
        }
        refreshManifest?()
        Self.applyManifest(&health, provider: provider, manifest: .shared)
        health.status = health.derivedStatus
    }

    /// What the compatibility manifest says about the installed CLI and its latest release: a
    /// known-broken or unsupported install counts as unsupported, and Tab offers no one-click
    /// update to a known-broken release.
    static func applyManifest(_ health: inout AgentProviderHealth, provider: AgentProviderConfig, manifest: AgentModelManifest) {
        guard health.installed, var advisory = health.versionAdvisory else { return }
        let assessment = manifest.assess(provider.kind, name: provider.title, installed: health.version, latest: advisory.latestVersion)
        if assessment.installed == .broken || assessment.installed == .unsupported { advisory.status = .unsupported }
        if assessment.updateRefusal != nil { advisory.canUpdate = false }
        health.versionAdvisory = advisory
        guard let note = assessment.note, health.message?.contains(note) != true else { return }
        // The minimum-version sentence already says what an unsupported install means.
        if assessment.installed == .unsupported, assessment.updateRefusal == nil, health.message != nil { return }
        health.message = [health.message, note].compactMap { $0 }.joined(separator: " ")
    }

    /// Why a conversation of `id` can't start: its CLI is a release known not to work with Tab.
    func launchRefusal(_ id: String) -> String? {
        let (version, kind, title): (String?, AgentChatProvider?, String?) = lock.withLock {
            let provider = current.provider(id)
            return (health[id]?.version, provider?.kind, provider?.title)
        }
        guard let kind, let version else { return nil }
        return AgentModelManifest.shared.assess(kind, name: title, installed: version, latest: nil).launchRefusal
    }

    static func advisory(version: String?, latest: String?, minimum: String?, installedBy: String?, updateCommand: String?,
                         canUpdate: Bool, checkedAt: Date) -> AgentProviderVersionAdvisory {
        let status: AgentProviderVersionAdvisory.Status
        if let version, let minimum, AgentProviderVersion.isOlder(version, than: minimum) {
            status = .unsupported
        } else if let version, let latest {
            status = AgentProviderVersion.isOlder(version, than: latest) ? .behindLatest : .current
        } else {
            status = .unknown
        }
        return AgentProviderVersionAdvisory(status: status, latestVersion: latest, minimumVersion: minimum,
                                            installedBy: installedBy, updateCommand: updateCommand,
                                            canUpdate: canUpdate, checkedAt: checkedAt)
    }

    /// Starts installing or updating `id`'s CLI after any install or update already started.
    func maintain(_ id: String, action: AgentProviderMaintenance.Action) throws -> AgentProvidersState {
        guard let provider = settings.provider(id) else { throw ServiceError(.badRequest, "No provider \(id)") }
        let spec = provider.kind.spec
        var environment = AgentProviderLaunch.environment(provider, base: baseEnvironment())
        let command: AgentProviderMaintenanceStep
        let lockKey: String
        var gateKeys: Set<String> = []
        switch action {
        case .install:
            guard let install = AgentProviderInstallation.install(spec, environment: environment) else {
                throw ServiceError(.badRequest, "Tab can't install \(provider.title) here."
                    + (spec.installCommand.map { " Run `\($0)` in a terminal." } ?? ""))
            }
            command = install
            lockKey = "install:" + install.line
        case .update:
            guard let executable = try? AgentProviderLaunch.executable(provider, environment: environment) else {
                throw ServiceError(.badRequest, "\(provider.title) isn't installed.")
            }
            let installation = AgentProviderInstallation.detect(executable, spec: spec, environment: environment,
                                                                version: lock.withLock { health[id]?.version })
            guard let update = installation.updateStep(spec) else {
                if let manual = installation.manualCommand {
                    throw ServiceError(.badRequest, "\(provider.title) was installed by \(installation.label ?? "another tool"), "
                        + "which Tab can't update. Run `\(manual)` in a terminal.")
                }
                throw ServiceError(.badRequest, "Tab can't tell how \(provider.title) was installed, so it can't update it."
                    + (spec.installCommand.map { " Reinstall it with `\($0)`." } ?? ""))
            }
            let latest = lock.withLock { health[id]?.versionAdvisory?.latestVersion }
            if let refusal = AgentModelManifest.shared.assess(provider.kind, name: provider.title, installed: nil, latest: latest).updateRefusal {
                throw ServiceError(.badRequest, refusal)
            }
            command = update
            lockKey = installation.lockKey
            environment.merge(installation.updateEnvironment) { _, new in new }
            gateKeys = siblingKeys(of: executable, kind: provider.kind)
            // The switch that keeps a conversation's CLI from updating itself would stop `agy update` too.
            if provider.kind == .antigravity { environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = nil }
        }
        let previous = lock.withLock { health[id] }
        let started = now()
        let line = command.line
        let task: Task<Void, Never>? = try lock.withLock {
            if maintenance[id]?.isRunning == true {
                throw ServiceError(.badRequest, "\(provider.title) is already being \(maintenance[id]?.action == .install ? "installed" : "updated").")
            }
            let waiting = maintenanceChain != nil
            maintenance[id] = AgentProviderMaintenance(provider: id, action: action, command: line, status: .running,
                startedAt: started, message: waiting ? "Waiting for another install or update to finish" : "Running \(line)")
            let before = maintenanceChain
            let task = Task.detached { [weak self] in
                await before?.value
                await self?.run(provider, action: action, command: command, line: line, previous: previous,
                                environment: environment, lockKey: lockKey, gateKeys: gateKeys)
            }
            maintenanceChain = task
            return task
        }
        _ = task
        publish()
        return state()
    }

    /// The keys of `executable` and of every provider of `kind` that runs the same file, so
    /// an update waits for all of their conversations.
    private func siblingKeys(of executable: URL, kind: AgentChatProvider) -> Set<String> {
        var keys = AgentInstallationGate.keys(executable)
        let real = executable.resolvingSymlinksInPath().path
        let base = baseEnvironment()
        for sibling in settings.providers where sibling.kind == kind && sibling.enabled {
            let environment = AgentProviderLaunch.environment(sibling, base: base)
            guard let other = try? AgentProviderLaunch.executable(sibling, environment: environment),
                  other.resolvingSymlinksInPath().path == real else { continue }
            keys.formUnion(AgentInstallationGate.keys(other))
        }
        return keys
    }

    private func run(_ provider: AgentProviderConfig, action: AgentProviderMaintenance.Action,
                     command: AgentProviderMaintenanceStep, line: String,
                     previous: AgentProviderHealth?, environment: [String: String],
                     lockKey: String, gateKeys: Set<String>) async {
        let id = provider.id
        let timeout = Self.maintenanceTimeout
        let lockDirectory = updateLockDirectory
        let progress = MaintenanceProgress { [weak self] text in self?.update(id) { $0.output = Self.tail(text) } }
        let result: Result<ProcessOutput, Error>
        do {
            result = .success(try await gate.update(gateKeys, drainTimeout: Self.drainTimeout, waiting: { [weak self] count in
                self?.update(id) {
                    $0.message = "Waiting for \(count) running \(count == 1 ? "conversation" : "conversations") of \(provider.title) to finish"
                }
            }) { [weak self] in
                self?.update(id) { $0.message = "Waiting for another Tab to finish updating" }
                let held = try await runBlocking { try AgentUpdateLock.acquire(lockKey, directory: lockDirectory, timeout: timeout) }
                defer { held.release() }
                self?.update(id) { $0.message = "Running \(line)" }
                switch command {
                case let .command(executable, arguments):
                    return try await runBlocking {
                        try ProcessRunner.run(executable, arguments, directory: NSHomeDirectory(), environment: environment,
                                              timeout: timeout, onOutput: { progress.append($0) })
                    }
                case .release(let spec):
                    let log = try await AgentProviderRelease.install(spec)
                    return ProcessOutput(stdout: Data(log.utf8), stderr: Data(), status: 0, truncated: false)
                }
            })
        } catch {
            result = .failure(error)
        }
        update(provider.id) { $0.message = "Checking the installed version" }
        let checked = await checked(provider, freshLatest: true)
        record(checked)
        onChange?()
        update(provider.id) { run in
            run.finishedAt = now()
            switch result {
            case .failure(let error):
                run.status = .failed
                run.message = "\(line) failed: " + ((error as? LocalizedError)?.errorDescription ?? "\(error)")
                run.output = Self.tail(progress.text)
            case .success(let output) where !output.succeeded:
                run.status = .failed
                run.message = "\(line) exited with status \(output.status)."
                run.output = Self.tail(output.stdoutText + output.stderrText)
            case .success(let output):
                run.output = Self.tail(output.stdoutText + output.stderrText)
                (run.status, run.message) = Self.outcome(action, provider: provider.title, before: previous, after: checked)
            }
        }
    }

    /// Whether an install or update that exited cleanly did what it should.
    static func outcome(_ action: AgentProviderMaintenance.Action, provider: String, before: AgentProviderHealth?,
                        after: AgentProviderHealth) -> (AgentProviderMaintenance.Status, String) {
        guard after.installed else {
            return (.failed, "\(provider) still isn't found. Check that the folder it was installed to is on PATH.")
        }
        let version = after.version.map { " \($0)" } ?? ""
        if action == .install { return (.succeeded, "Installed \(provider)\(version).") }
        if let old = before?.version, let new = after.version, old != new {
            return (.succeeded, "Updated \(provider) from \(old) to \(new).")
        }
        if after.versionAdvisory?.status == .current { return (.succeeded, "\(provider)\(version) is up to date.") }
        return (.unchanged, "\(provider) is still\(version.isEmpty ? " the same version" : version). The update may need to be run in a terminal.")
    }

    /// Changes a run's progress and tells followers, so settings show each step as it happens.
    private func update(_ id: String, _ change: (inout AgentProviderMaintenance) -> Void) {
        lock.withLock {
            guard var run = maintenance[id] else { return }
            change(&run)
            maintenance[id] = run
        }
        publish()
    }

    /// The end of a command's output that fits the reply.
    static func tail(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.utf8.count > AgentProviderMaintenance.maxOutputBytes else { return trimmed }
        var bytes = trimmed.utf8.suffix(AgentProviderMaintenance.maxOutputBytes - 4)
        while let first = bytes.first, first & 0xC0 == 0x80 { bytes = bytes.dropFirst() }
        return "…\n" + String(decoding: bytes, as: UTF8.self)
    }

    // MARK: Checking a CLI

    /// Runs `provider`'s CLI for its version and sign-in. Blocks for up to about 20 seconds.
    /// Without `prepare`, a Codex account folder isn't linked, and a config folder that
    /// doesn't exist yet counts as signed out rather than being made by the CLI.
    static func check(_ provider: AgentProviderConfig, environment base: [String: String], now: Date,
                      prepare: Bool = true, probes: AgentBinaryProbeCache? = nil) -> AgentProviderHealth {
        let environment = AgentProviderLaunch.environment(provider, base: base)
        let executable: URL
        do {
            executable = try AgentProviderLaunch.executable(provider, environment: environment)
        } catch {
            return AgentProviderHealth(provider: provider.id, installed: false, message: error.localizedDescription, checkedAt: now)
        }
        let probe = { try? ProcessRunner.run(executable.path, ["--version"], environment: environment, timeout: 10) }
        let versionRun = probes.map { $0.output(executable, probe: probe) } ?? probe()
        let version = versionRun.flatMap { $0.succeeded ? AgentProviderVersion.find(in: $0.stdoutText + "\n" + $0.stderrText) : nil }
        // A custom ACP agent may not take `--version`; finding it is enough.
        guard versionRun?.succeeded == true || provider.kind == .acp else {
            return AgentProviderHealth(provider: provider.id, installed: false,
                message: "\(executable.path) did not run. Check that it is \(provider.kind.name) and that macOS allows it to open.",
                checkedAt: now, executablePath: executable.path)
        }
        var health = AgentProviderHealth(provider: provider.id, installed: true, version: version, checkedAt: now,
                                         executablePath: executable.path,
                                         signInCommand: AgentProviderLaunch.signInCommand(provider, executable: provider.executable.map { _ in executable.path }))
        if !prepare, let home = AgentProviderLaunch.effectiveHome(provider),
           !FileManager.default.fileExists(atPath: home), provider.environment.allSatisfy({ !provider.kind.spec.apiKeyVariables.contains($0.name) }) {
            health.auth = .signedOut
            health.message = "\(home) doesn't exist yet, so nothing is signed in there."
            health.status = health.derivedStatus
            return health
        }
        do {
            if prepare { try AgentProviderLaunch.prepareShadowHome(provider) }
        } catch {
            health.message = error.localizedDescription
            health.status = .error
            return health
        }
        func run(_ arguments: [String]) -> ProcessOutput? {
            try? ProcessRunner.run(executable.path, arguments, environment: environment, timeout: 10)
        }
        switch provider.kind {
        case .claude:
            (health.auth, health.account, health.email) = claudeAuth(run(["auth", "status", "--json"])?.stdout ?? Data())
        case .codex:
            // Codex's own `account/read` names the account, its plan and a custom provider
            // that needs no sign-in; a Codex without it is asked `codex login status`. An
            // unprepared check, as the Add Provider dialog's, doesn't start the app server.
            if prepare, let reading = CodexAccountProbe.read(executable: executable, arguments: AgentProviderLaunch.homeArguments(provider),
                                                    environment: environment) {
                (health.auth, health.account, health.email) = (reading.auth, reading.account, reading.email)
            } else {
                let status = run(["login", "status"])
                (health.auth, health.account) = codexAuth(status.map { $0.stdoutText + "\n" + $0.stderrText } ?? "",
                                                          succeeded: status?.succeeded == true)
            }
        case .antigravity:
            switch AcpAuthentication.antigravityMethod(environment: environment) {
            case "gemini-api-key": (health.auth, health.account) = (.signedIn, "Gemini API key")
            case "agent-platform": (health.auth, health.account) = (.signedIn, "Agent Platform API key")
            default:
                let status = run(["models"])
                (health.auth, health.account) = antigravityAuth(status.map { $0.stdoutText + "\n" + $0.stderrText } ?? "",
                                                                succeeded: status?.succeeded == true)
            }
        case .gemini:
            (health.auth, health.account, health.email) = geminiAuth(environment: environment)
        case .openCode:
            let status = run(["auth", "list"])
            (health.auth, health.account) = openCodeAuth(status?.stdoutText ?? "", succeeded: status?.succeeded == true)
        case .grok:
            if environment["XAI_API_KEY"]?.isEmpty == false {
                (health.auth, health.account) = (.signedIn, "xAI API key")
            } else {
                let status = run(["models"])
                health.auth = grokAuth(status.map { $0.stdoutText + "\n" + $0.stderrText } ?? "")
            }
        case .kiro:
            if environment["KIRO_API_KEY"]?.isEmpty == false {
                (health.auth, health.account) = (.signedIn, "Kiro API key")
            } else {
                let status = run(["whoami", "--format", "json"])
                (health.auth, health.account, health.email) = kiroAuth(status?.stdout ?? Data(), succeeded: status?.succeeded == true)
            }
        case .pi:
            if let key = provider.kind.spec.apiKeyVariables.first(where: { environment[$0]?.isEmpty == false }) {
                (health.auth, health.account) = (.signedIn, key)
            } else {
                let home = environment["PI_CODING_AGENT_DIR"].flatMap { $0.isEmpty ? nil : expand($0) } ?? expand("~/.pi/agent")
                let chosen = Self.argumentValue("--provider", in: provider.arguments) ?? PiRpc.defaultProvider(home: home) ?? "anthropic"
                let status = run(["auth", "check", "--provider", chosen, "--json", "--no-refresh"])
                health.auth = PiRpc.auth(status?.stdout ?? Data(), succeeded: status?.succeeded == true)
                if health.auth == .signedIn { health.account = chosen }
            }
        case .acp:
            break
        }
        if health.auth == .signedOut {
            health.message = signInMessage(provider)
            // A key the user's shell sets is held back; say so, or they'd think it was used.
            if provider.kind == .claude, environment["ANTHROPIC_API_KEY"]?.isEmpty != false,
               let name = AgentLaunchEnvironment.withheldCredentials(AgentLoginEnvironment.shared.inherited()).first {
                health.message = (health.message ?? "") + " \(name) from your shell isn't used, so it can't bill the API in place of a subscription; add it under Variables to use it."
            }
            if provider.kind == .antigravity,
               let name = AgentLaunchEnvironment.withheldAntigravityCredentials(base).first(where: { environment[$0] == nil }) {
                health.message = (health.message ?? "") + " \(name) from your shell isn't used, so it can't bill Google in place of your Google sign-in; add it under Variables to use it."
            }
        }
        health.status = health.derivedStatus
        return health
    }

    /// The first version number in `text`, such as `2.1.311` in "2.1.311 (Claude Code)".
    static func version(in text: String) -> String? { AgentProviderVersion.find(in: text) }

    /// The value of `flag` in `arguments`, given as `--flag value` or `--flag=value`.
    static func argumentValue(_ flag: String, in arguments: [String]) -> String? {
        for (index, argument) in arguments.enumerated() {
            if argument == flag, index + 1 < arguments.count { return arguments[index + 1] }
            if argument.hasPrefix(flag + "=") { return String(argument.dropFirst(flag.count + 1)) }
        }
        return nil
    }

    private static func expand(_ path: String) -> String { AgentProviderLaunch.expand(path) }

    /// What to run to sign in, with the provider's config folder when it has its own.
    static func signInMessage(_ provider: AgentProviderConfig) -> String {
        let spec = provider.kind.spec
        let home = AgentProviderLaunch.effectiveHome(provider)
        var with = ""
        if let variable = provider.homeVariable, let home { with = " with \(variable)=\(home)" }
        let keys = spec.apiKeyVariables.isEmpty ? "" : ", or add \(spec.apiKeyVariables[0]) under Variables"
        switch provider.kind {
        case .antigravity:
            return "Run `agy` in a terminal and sign in with Google, or choose an API key as its sign-in method in Settings › Agents."
        case .gemini:
            return "Run `gemini` in a terminal\(with) and sign in with your Gemini Code Assist account\(keys). Personal Google accounts use Antigravity CLI."
        default:
            guard let command = spec.signInCommand else { return "Sign in to \(provider.title)\(keys)." }
            return "Run `\(command)` in a terminal\(with) to sign in\(keys)."
        }
    }

    /// Reads `claude auth status --json`.
    static func claudeAuth(_ data: Data) -> (AgentProviderHealth.Auth, String?, String?) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let loggedIn = json["loggedIn"] as? Bool else { return (.unknown, nil, nil) }
        guard loggedIn else { return (.signedOut, nil, nil) }
        let email = (json["email"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(256)) }
        switch json["apiProvider"] as? String {
        case "bedrock": return (.signedIn, "Amazon Bedrock", email)
        case "vertex": return (.signedIn, "Google Vertex AI", email)
        case "foundry": return (.signedIn, "Microsoft Foundry", email)
        default: break
        }
        if let plan = json["subscriptionType"] as? String, !plan.isEmpty {
            let names = ["pro": "Pro", "max": "Max", "team": "Team", "enterprise": "Enterprise", "free": "Free"]
            let name = names[plan.lowercased()] ?? plan.prefix(1).uppercased() + plan.dropFirst().prefix(31)
            return (.signedIn, "Claude \(name) subscription", email)
        }
        let method = (json["authMethod"] as? String)?.lowercased() ?? ""
        return (.signedIn, method.contains("key") || method.contains("console") ? "Anthropic API key" : nil, email)
    }

    /// Reads `codex login status`, which prints "Logged in using ChatGPT" or "Not logged in".
    static func codexAuth(_ text: String, succeeded: Bool) -> (AgentProviderHealth.Auth, String?) {
        let lower = text.lowercased()
        if lower.contains("not logged in") { return (.signedOut, nil) }
        guard succeeded, lower.contains("logged in") else { return (.unknown, nil) }
        if lower.contains("chatgpt") { return (.signedIn, "ChatGPT") }
        if lower.contains("api key") { return (.signedIn, "OpenAI API key") }
        return (.signedIn, nil)
    }

    /// Gemini CLI signs in with an API key in its environment, Vertex AI, or a Google
    /// account whose credentials it keeps in `~/.gemini`, below `GEMINI_CLI_HOME` when set.
    /// The method chosen last is `security.auth.selectedType` in its settings.
    static func geminiAuth(environment: [String: String]) -> (AgentProviderHealth.Auth, String?, String?) {
        let root = URL(fileURLWithPath: environment["GEMINI_CLI_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory())
            .appendingPathComponent(".gemini", isDirectory: true)
        let settings = (try? Data(contentsOf: root.appendingPathComponent("settings.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let selected = ((settings?["security"] as? [String: Any])?["auth"] as? [String: Any])?["selectedType"] as? String
            ?? settings?["selectedAuthType"] as? String
        let hasKey = ["GEMINI_API_KEY", "GOOGLE_API_KEY"].contains { environment[$0]?.isEmpty == false }
        let vertex = environment["GOOGLE_GENAI_USE_VERTEXAI"]?.lowercased() == "true"
        switch selected {
        case "vertex-ai":
            return (vertex || hasKey || environment["GOOGLE_CLOUD_PROJECT"] != nil ? .signedIn : .signedOut, "Vertex AI", nil)
        case "gemini-api-key":
            return (hasKey ? .signedIn : .signedOut, "Gemini API key", nil)
        case "gateway":
            return (.unknown, "AI API gateway", nil)
        default:
            break
        }
        if vertex { return (.signedIn, "Vertex AI", nil) }
        if hasKey { return (.signedIn, "Gemini API key", nil) }
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("oauth_creds.json").path) else {
            return (.signedOut, nil, nil)
        }
        let accounts = (try? Data(contentsOf: root.appendingPathComponent("google_accounts.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let email = (accounts?["active"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(256)) }
        return (.signedIn, "Google account", email)
    }

    /// Reads `agy models`, which lists the account's models, or says to sign in first.
    static func antigravityAuth(_ text: String, succeeded: Bool) -> (AgentProviderHealth.Auth, String?) {
        let lower = text.lowercased()
        if lower.contains("sign in") || lower.contains("not signed") || lower.contains("not logged") { return (.signedOut, nil) }
        return succeeded ? (.signedIn, "Google account") : (.unknown, nil)
    }

    /// Reads `opencode auth list`: one line per model provider with saved or environment
    /// credentials. OpenCode also has free models, so none signed in is not signed out.
    static func openCodeAuth(_ text: String, succeeded: Bool) -> (AgentProviderHealth.Auth, String?) {
        guard succeeded else { return (.unknown, nil) }
        let names = text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let columns = line.split(whereSeparator: \.isWhitespace)
            guard let state = columns.last?.lowercased(), ["stored", "env", "oauth", "api"].contains(state),
                  let name = columns.first else { return nil }
            return String(name)
        }
        guard !names.isEmpty else { return (.unknown, "Free models only") }
        return (.signedIn, Array(names.prefix(4)).joined(separator: ", "))
    }

    /// Reads `grok models`, which exits 0 either way and says whether it is logged in.
    static func grokAuth(_ text: String) -> AgentProviderHealth.Auth {
        let lower = text.lowercased()
        if lower.contains("not authenticated") || lower.contains("not logged in") { return .signedOut }
        if lower.contains("you are logged in") { return .signedIn }
        return .unknown
    }

    /// Reads `kiro-cli whoami --format json`, which fails with a null account when signed out.
    /// An Identity Center sign-in prints a `Profile:` block after the JSON line; see `KiroAcp.whoami`.
    static func kiroAuth(_ data: Data, succeeded: Bool) -> (AgentProviderHealth.Auth, String?, String?) {
        KiroAcp.whoami(data, succeeded: succeeded)
    }
}

/// How a provider's settings change the CLI Tab starts.
enum AgentProviderLaunch {
    /// `~` and `~/…` as paths in the user's home folder.
    static func expand(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == "~" || trimmed.hasPrefix("~/") else { return trimmed }
        return NSHomeDirectory() + trimmed.dropFirst()
    }

    /// The folder the kind's home variable names: a Codex account's shadow home, else the
    /// provider's home; nil leaves the CLI's own default.
    static func effectiveHome(_ provider: AgentProviderConfig) -> String? {
        guard provider.homeVariable != nil else { return nil }
        if provider.supportsShadowHome, let shadow = provider.shadowHome.map(expand), !shadow.isEmpty { return shadow }
        return provider.home.map(expand).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The home a shadow home shares everything but its sign-in with.
    static func sharedHome(_ provider: AgentProviderConfig) -> String {
        let home = provider.home.map(expand) ?? ""
        return home.isEmpty ? expand(provider.kind.spec.defaultHome ?? "~") : home
    }

    /// Links a Codex account's shadow home to its shared home before the CLI runs in it.
    static func prepareShadowHome(_ provider: AgentProviderConfig) throws {
        guard provider.supportsShadowHome, let shadow = provider.shadowHome.map(expand), !shadow.isEmpty else { return }
        do {
            try CodexShadowHome.prepare(shared: URL(fileURLWithPath: sharedHome(provider), isDirectory: true),
                                        shadow: URL(fileURLWithPath: shadow, isDirectory: true))
        } catch {
            throw AgentRuntimeError("\(provider.title) can't start: \(error)")
        }
    }

    /// Arguments Tab adds before the provider's own: a shadow home's bundled plugins.
    static func homeArguments(_ provider: AgentProviderConfig) -> [String] {
        guard provider.supportsShadowHome, let shadow = provider.shadowHome.map(expand), !shadow.isEmpty else { return [] }
        return CodexShadowHome.arguments(shadow: URL(fileURLWithPath: shadow, isDirectory: true))
    }

    /// The files and folders `provider`'s CLI writes when it signs in, where Tab knows
    /// them; empty for a CLI that keeps its sign-in only where Tab can't watch.
    static func signInLocations(_ provider: AgentProviderConfig, environment base: [String: String]) -> [String] {
        let home = NSHomeDirectory()
        switch provider.kind {
        case .claude:
            // Claude Code keeps its account in `.claude.json`, beside its folder unless
            // CLAUDE_CONFIG_DIR moves it inside, and its token in the keychain or `.credentials.json`.
            let folder = effectiveHome(provider)
            let config = folder ?? expand("~/.claude")
            return [config, config + "/.credentials.json", folder.map { $0 + "/.claude.json" } ?? home + "/.claude.json"]
        case .codex:
            let folder = effectiveHome(provider) ?? expand("~/.codex")
            return [folder, folder + "/auth.json"]
        case .gemini:
            let launch = environment(provider, base: base)
            let root = (launch["GEMINI_CLI_HOME"].flatMap { $0.isEmpty ? nil : expand($0) } ?? home) + "/.gemini"
            return [root, root + "/oauth_creds.json", root + "/google_accounts.json", root + "/settings.json"]
        case .openCode:
            let data = base["XDG_DATA_HOME"].flatMap { $0.isEmpty ? nil : expand($0) } ?? home + "/.local/share"
            return [data + "/opencode", data + "/opencode/auth.json"]
        case .grok:
            return [effectiveHome(provider) ?? expand("~/.grok")]
        case .antigravity:
            // A sign-in kept in a file rather than the keychain lands here. Only the file: every
            // `agy` run, the check included, relinks its log in the folder.
            if let profile = antigravityProfile(provider) {
                return [AntigravityAppData.profileRoot(profile).appendingPathComponent(AntigravityAppData.tokenName).path]
            }
            guard !AntigravityAppData.movesAppData(provider.arguments) else { return [] }
            return [AntigravityAppData.root(home: URL(fileURLWithPath: home)).appendingPathComponent(AntigravityAppData.tokenName).path]
        case .pi:
            let folder = effectiveHome(provider) ?? expand("~/.pi/agent")
            return [folder, folder + "/auth.json"]
        case .kiro, .acp:
            return []
        }
    }

    /// The command line that signs `provider` in, in its own home folder.
    static func signInCommand(_ provider: AgentProviderConfig, executable: String?) -> String? {
        let spec = provider.kind.spec
        guard var words = spec.signInCommand.map({ $0.split(separator: " ").map(String.init) }), !words.isEmpty else { return nil }
        if let executable { words[0] = executable }
        var line = Executable.commandLine(words)
        if let variable = provider.homeVariable, let home = effectiveHome(provider) {
            line = "\(variable)=\(Executable.commandLine([home])) " + line
        }
        return line
    }

    /// `base` with the provider's home folder, auto-compact window and variables set.
    static func environment(_ provider: AgentProviderConfig, base: [String: String]) -> [String: String] {
        // An inherited Google key would sign Antigravity in to billed API access instead of the
        // Google account; the provider's own variables below still set one.
        var environment = provider.kind == .antigravity ? AgentLaunchEnvironment.withoutAntigravityCredentials(base) : base
        if let variable = provider.homeVariable, let home = effectiveHome(provider) {
            environment[variable] = home
        }
        if provider.kind == .claude, let tokens = provider.autoCompactTokens {
            environment["CLAUDE_CODE_AUTO_COMPACT_WINDOW"] = String(tokens)
        }
        // An update a CLI starts by itself would replace it under a running conversation;
        // Tab updates it from Settings instead.
        if provider.kind == .grok { environment["GROK_DISABLE_AUTOUPDATER"] = "1" }
        // Pipe-spawned CLIs run without a TTY; unbuffered Python stdio avoids 8 KiB
        // block-buffering on Python-based ACP agents such as agy, Vibe, Kimi, or custom ones.
        environment["PYTHONUNBUFFERED"] = "1"
        if provider.kind == .antigravity {
            // agy's docs give "true"; with "1" the interactive CLI keeps updating itself.
            environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
            if let profile = antigravityProfile(provider) {
                // An account of its own: its sign-in stays in a file in its own folder. The 1.5
                // CLI keeps a Google sign-in in one keychain entry for every folder unless it
                // believes it runs over SSH.
                environment["GEMINI_HOME"] = profile.path
                environment["AGY_ACP_FORCE_FILE_STORAGE"] = "1"
                let own = Dictionary(provider.environment.map { ($0.name, $0.value) }, uniquingKeysWith: { _, last in last })
                if AcpAuthentication.antigravityMethod(environment: environment.merging(own) { _, mine in mine })
                    == AcpAuthentication.antigravityGoogle, environment["SSH_CONNECTION"]?.isEmpty != false {
                    environment["SSH_CONNECTION"] = "127.0.0.1 0 127.0.0.1 0"
                }
            }
        }
        var own: [String: String] = [:]
        for variable in provider.environment where !variable.name.isEmpty { own[variable.name] = variable.value }
        // `keychain:<key>` values come from the keychain, read once for all of them; one that
        // can't be read is left out rather than sent as the literal reference.
        if own.values.contains(where: { AgentSecrets.reference($0) != nil }) {
            own = AgentSecrets.resolve(own, store: AgentSecrets.current).environment
            for variable in provider.environment where !variable.name.isEmpty && own[variable.name] == nil {
                environment[variable.name] = nil
            }
        }
        environment.merge(own) { _, mine in mine }
        return environment
    }

    /// The CLI to run: the provider's path, or its command found on `PATH`.
    static func executable(_ provider: AgentProviderConfig, environment: [String: String]) throws -> URL {
        let chosen = provider.executable.map(expand) ?? ""
        let name = chosen.isEmpty ? provider.defaultExecutable : chosen
        guard !name.isEmpty else {
            throw AgentRuntimeError("\(provider.title) has no command to run. Set its executable in Settings › Agents.")
        }
        guard name.contains("/") else { return try AgentProcess.resolve(name, environment: environment) }
        guard FileManager.default.isExecutableFile(atPath: name) else {
            throw AgentRuntimeError("\(provider.title) can't start: \(name) is not an executable file. Fix its path in Settings › Agents.")
        }
        return URL(fileURLWithPath: name)
    }

    /// Antigravity unpacks its runtime into `TMPDIR` each time it starts, about a gigabyte,
    /// so each of its processes gets a folder of its own that Tab removes once it exits,
    /// even when it was stopped before it could clean up. Nil for other kinds.
    static func scratchDirectory(_ provider: AgentProviderConfig) -> URL? {
        guard provider.kind == .antigravity else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(scratchPrefix + UUID().uuidString.prefix(8).lowercased(), isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        return url
    }

    static let scratchPrefix = "tab-agy-"

    /// Removes a scratch folder off the caller's queue.
    static func removeScratch(_ url: URL?, after delay: TimeInterval = 0) {
        guard let url else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Removes scratch folders a server that ended without cleaning up left behind. A day's
    /// grace leaves those of other servers running now, such as another worktree's.
    static func sweepScratch(in directory: URL = FileManager.default.temporaryDirectory, olderThan age: TimeInterval = 86_400,
                             now: Date = Date()) {
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for entry in entries where entry.lastPathComponent.hasPrefix(scratchPrefix) {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified) > age { try? FileManager.default.removeItem(at: entry) }
        }
    }

    /// The arguments that start a conversation: the kind's own, an Antigravity account's
    /// folders, then the provider's.
    static func sessionArguments(_ provider: AgentProviderConfig) -> [String] {
        var arguments = provider.kind.spec.sessionArguments
        if let profile = antigravityProfile(provider) {
            arguments += ["--gemini-dir", profile.path, "--app-data-dir", AntigravityAppData.defaultAppDataDirectory]
        }
        return arguments + provider.arguments
    }

    /// The Gemini folder of an Antigravity provider that keeps an account of its own, which
    /// its home names; nil for one that shares `~/.gemini`, or whose arguments place it.
    static func antigravityProfile(_ provider: AgentProviderConfig) -> URL? {
        guard provider.kind == .antigravity, !AntigravityAppData.movesAppData(provider.arguments),
              let home = provider.home.map(expand), !home.isEmpty, home.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: home, isDirectory: true)
        // The shared folder itself is no account of its own.
        guard url.standardizedFileURL.path != URL(fileURLWithPath: expand("~/.gemini")).standardizedFileURL.path else { return nil }
        return url
    }

    /// Links what every Antigravity account shares from `~/.gemini` into an account's own
    /// folder: skills, rules and MCP servers. Its sign-in and hooks stay its own.
    static func prepareAntigravityProfile(_ provider: AgentProviderConfig, userGemini: URL? = nil) {
        guard let profile = antigravityProfile(provider) else { return }
        AntigravityAppData.linkSharedConfig(profile: profile,
                                            userGemini: userGemini ?? URL(fileURLWithPath: expand("~/.gemini"), isDirectory: true))
    }
}

/// Output of an install or update as it arrives, shown at most twice a second.
private final class MaintenanceProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var shown = Date.distantPast
    private let show: @Sendable (String) -> Void

    init(show: @escaping @Sendable (String) -> Void) { self.show = show }

    var text: String { lock.withLock { String(decoding: buffer, as: UTF8.self) } }

    func append(_ chunk: Data) {
        let due: String? = lock.withLock {
            buffer.append(chunk)
            if buffer.count > 64 * 1024 { buffer.removeFirst(buffer.count - 64 * 1024) }
            guard Date().timeIntervalSince(shown) >= 0.5 else { return nil }
            shown = Date()
            return String(decoding: buffer, as: UTF8.self)
        }
        if let due { show(due) }
    }
}

extension AgentProviderSettings {
    /// The settings as an agent may see them: every variable's value and every argument that
    /// may carry a secret replaced with `AgentRedaction.placeholder`, so an agent asking which
    /// providers exist never reads the person's API keys.
    func redactedForAgent() -> AgentProviderSettings {
        var settings = self
        settings.providers = providers.map { $0.redactedForAgent() }
        return settings
    }
}

extension AgentProviderConfig {
    /// This provider as an agent may see it; see `AgentProviderSettings.redactedForAgent()`.
    func redactedForAgent() -> AgentProviderConfig {
        var provider = self
        provider.environment = environment.map { AgentProviderVariable(name: $0.name, value: AgentRedaction.placeholder) }
        provider.arguments = Self.redactedArguments(arguments)
        return provider
    }

    /// `arguments` with the value of every option whose name says it holds a secret, as in
    /// `--api-key x` or `--token=x`, and anything that looks like one, redacted.
    static func redactedArguments(_ arguments: [String]) -> [String] {
        let secret = try? NSRegularExpression(pattern: #"(?i)(key|token|secret|password|passwd|credential|auth|header|cookie)"#)
        func namesSecret(_ option: String) -> Bool {
            secret?.firstMatch(in: option, range: NSRange(option.startIndex..., in: option)) != nil
        }
        var result: [String] = []
        var redactNext = false
        for argument in arguments {
            if redactNext {
                result.append(AgentRedaction.placeholder)
                redactNext = false
                continue
            }
            if argument.hasPrefix("-"), let equals = argument.firstIndex(of: "=") {
                let option = String(argument[..<equals])
                result.append(namesSecret(option) ? option + "=" + AgentRedaction.placeholder : AgentRedaction.redact(argument))
            } else if argument.hasPrefix("-") {
                result.append(argument)
                redactNext = namesSecret(argument)
            } else {
                result.append(AgentRedaction.redact(argument))
            }
        }
        return result
    }
}
