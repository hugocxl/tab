import Darwin
import Foundation
import TabCore
import TabProtocol

/// Discovery never starts a thread or conversation, and reads only the active model cache.
actor AgentModelCatalogService {
    private let home: URL
    /// The providers' environment, read at each use: the login shell's variables may arrive after this opens.
    private let environment: @Sendable () -> [String: String]
    private let repositoryDirectory: @Sendable (RepositoryId) throws -> URL
    private let launch: AgentProcess.Launch?
    private let timeout: TimeInterval
    private let cacheDirectory: URL?
    private let now: @Sendable () -> Date
    private let providers: @Sendable (String?, AgentChatProvider) -> AgentProviderConfig
    private struct Key: Hashable, Sendable {
        var repository: RepositoryId
        /// The provider's ID; a built-in provider's is its kind's name.
        var provider: String
        var filename: String { "\(repository.description)-\(provider).json" }
    }
    private struct Refresh: Sendable {
        var id = UUID()
        var task: Task<AgentModelCatalogReply, Never>
    }
    private var cached: [Key: (Date, AgentModelCatalogReply)] = [:]
    private var pending: [Key: Refresh] = [:]
    /// The OpenCode catalog changes its servers had announced when each catalog was read.
    private var openCodeStamps: [Key: Int] = [:]

    init(home: URL, environment: @escaping @Sendable @autoclosure () -> [String: String] = AgentProcess.environment(),
         launch: AgentProcess.Launch? = nil, timeout: TimeInterval = AgentModelCatalogService.defaultTimeout,
         cacheDirectory: URL? = nil,
         now: @escaping @Sendable () -> Date = { Date() },
         providers: @escaping @Sendable (String?, AgentChatProvider) -> AgentProviderConfig = { _, kind in .builtIn(kind) },
         repositoryDirectory: @escaping @Sendable (RepositoryId) throws -> URL) {
        self.home = home
        self.environment = environment
        self.launch = launch
        self.timeout = timeout
        self.cacheDirectory = cacheDirectory
        self.now = now
        self.providers = providers
        self.repositoryDirectory = repositoryDirectory
    }

    /// How long a discovery holds before the next request starts the CLI again: a found
    /// catalog changes rarely, so every pane's menu reuses it for ten minutes; an empty one
    /// is retried sooner.
    static func freshness(_ reply: AgentModelCatalogReply) -> TimeInterval { reply.models.isEmpty ? 30 : 600 }

    /// Forgets every discovered catalog, as after the providers' settings change.
    func invalidate() {
        cached = [:]
    }

    /// The provider's models, arranged as the user chose in Settings: custom
    /// ones added, favorites first, hidden ones left out unless asked for.
    func handle(_ request: AgentModelCatalogRequest) async throws -> AgentModelCatalogReply {
        let config = providers(request.providerID, request.provider)
        guard config.enabled else { return AgentModelCatalogReply(models: [], source: "disabled") }
        var reply = try await discover(request, config: config)
        let arranged = request.includeHidden ? config.models.arrange(reply.models) : config.models.visible(reply.models)
        reply.models = Array(AgentModelManifest.shared.enrich(arranged, kind: request.provider)
            .prefix(AgentModelCatalogReply.maxModels))
        return reply
    }

    private func discover(_ request: AgentModelCatalogRequest, config: AgentProviderConfig) async throws -> AgentModelCatalogReply {
        let directory = try repositoryDirectory(request.repository)
        let provider = request.provider
        let key = Key(repository: request.repository, provider: config.id)
        // An OpenCode server that announced a changed catalog, such as a new skill, is read again.
        let announced = provider == .openCode && openCodeStamps[key].map { $0 != OpenCodeCatalogInvalidation.stamp } == true
        if !request.forceRefresh, !announced, let cached = cached[key], now().timeIntervalSince(cached.0) < Self.freshness(cached.1) { return cached.1 }
        if let pending = pending[key] {
            if !request.forceRefresh, let cached = cached[key], !cached.1.models.isEmpty { return cached.1 }
            return await completeRefresh(pending, key: key)
        }
        let environment = AgentProviderLaunch.environment(config, base: await Self.current(self.environment))
        // Another request may have started the same discovery while this read the environment.
        if let pending = pending[key] { return await completeRefresh(pending, key: key) }
        // Even an older CLI cache is more useful than blocking the menu on a stuck executable.
        let memory = cached[key]?.1
        let disk = memory.flatMap { $0.models.isEmpty ? nil : $0 }
            ?? (provider == .codex ? Self.readCache(home: home, environment: environment) : nil)
            ?? readPersisted(key: key)
        if let disk, !disk.models.isEmpty {
            if memory?.models.isEmpty != false { cached[key] = (now(), disk) }
            // A saved catalog may be another repository's, so only fresher sources are written back.
            if disk.source != "saved" { persist(disk, key: key) }
            let modified = try? Self.cacheURL(home: home, environment: environment)
                .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if !request.forceRefresh, memory == nil, provider == .codex, disk.source == "cache", let modified,
               Date().timeIntervalSince(modified) < 300 { return disk }
        }
        let launchEnvironment = AgentLaunchEnvironment.withoutSessionMarkers(environment)
        let override = launch
        let timeout = timeout
        // Antigravity keeps every session, even one never prompted, and can't delete one.
        let appData = provider == .antigravity && !AntigravityAppData.movesAppData(config.arguments)
            ? AntigravityAppData.root(home: home) : nil
        let home = home
        // What an ACP agent's sessions reported per model, which discovery adds to.
        let learned = provider.spec.wire == .acp && provider != .antigravity && provider != .kiro
            ? cacheDirectory.map { AcpLearnedModelOptionsStore(directory: $0, settings: [config.id, config.executable ?? ""] + config.arguments) }
            : nil
        let favorites = config.models.favorites
        let hidden = Set(config.models.hidden)
        if provider == .openCode { openCodeStamps[key] = OpenCodeCatalogInvalidation.stamp }
        let task = Task.detached { [launchEnvironment] () -> AgentModelCatalogReply in
            do {
                // OpenCode lists its models, with their variants, from its own server; a CLI
                // without one is asked over ACP below.
                if provider == .openCode, override == nil,
                   let models = await OpenCodeModelDiscovery.discover(config, environment: launchEnvironment, directory: directory.path) {
                    return .init(models: models, source: "opencode-server")
                }
                let arguments: [String]
                switch provider.spec.wire {
                case .codexAppServer:
                    try AgentProviderLaunch.prepareShadowHome(config)
                    arguments = ["app-server"] + AgentProviderLaunch.homeArguments(config)
                case .acp: arguments = AgentProviderLaunch.sessionArguments(config)
                case .claudeStream: arguments = ClaudeProbe.arguments(isolated: true)
                case .piRpc: arguments = PiRpc.sessionArguments(provider: config.arguments, session: nil, extensionPath: nil,
                                                                ephemeral: true)
                }
                var environment = provider == .claude ? ClaudeProbe.environment(launchEnvironment) : launchEnvironment
                if provider == .codex, environment[AgentRuntime.codexOriginatorVariable] == nil {
                    // As conversations run it, so Codex lists, and caches, the models it offers Tab.
                    environment[AgentRuntime.codexOriginatorVariable] = AgentRuntime.codexOriginator
                }
                let scratch = AgentProviderLaunch.scratchDirectory(config)
                if let scratch { environment["TMPDIR"] = scratch.path }
                defer { AgentProviderLaunch.removeScratch(scratch, after: 5) }
                let launch = try override ?? AgentProcess.Launch(
                    executable: AgentProviderLaunch.executable(config, environment: environment),
                    arguments: arguments, environment: environment)
                if provider == .kiro {
                    // Kiro lists its models without a session; signed out, its list opens a
                    // browser sign-in, so it runs only once `whoami` says signed in.
                    return await KiroAcp.discoverModels(executable: launch.executable.path,
                                                        prefix: override?.arguments ?? [], directory: directory.path,
                                                        environment: environment, timeout: timeout)
                }
                if provider == .acp, FxAcp.isFx(config) {
                    // fx saves every `fx acp` session and can't delete one, so its own commands list its models.
                    return await FxAcp.discoverModels(executable: launch.executable.path, prefix: override?.arguments ?? [],
                                                      directory: directory.path, environment: environment, timeout: timeout)
                }
                if provider.spec.wire == .piRpc {
                    // One short-lived Pi lists its models, thinking levels and commands.
                    let inventory = await PiDiscovery.discover(launch: launch, directory: directory.path, timeout: max(timeout, Self.acpTimeout))
                    let models = Array((inventory?.models ?? []).prefix(AgentModelCatalogReply.maxModels))
                    return .init(models: AgentModelManifest.shared.decorate(models, kind: provider), source: models.isEmpty ? nil : "live")
                }
                if provider.spec.wire == .acp {
                    // Node CLIs such as Gemini load their settings before they answer.
                    return await AcpModelDiscovery.discover(launch: launch, directory: directory.path,
                                                            timeout: max(timeout, Self.acpTimeout), provider: provider,
                                                            environment: environment,
                                                            appData: appData, learned: learned,
                                                            favorites: favorites, hidden: hidden)
                }
                return await AgentModelCatalogDiscovery.discover(provider: provider, launch: launch,
                    directory: directory.path, timeout: timeout,
                    modelsCache: provider == .codex ? Self.cacheURL(home: home, environment: environment) : nil)
            } catch { return .init(models: []) }
        }
        let refresh = Refresh(task: task)
        pending[key] = refresh
        if !request.forceRefresh, let disk, !disk.models.isEmpty {
            Task { _ = await completeRefresh(refresh, key: key) }
            return disk
        }
        return await completeRefresh(refresh, key: key)
    }

    /// `environment()` read on a dispatch worker: the first read may wait for the login shell,
    /// which must hold up neither this actor nor one of Swift's cooperative threads.
    static func current(_ environment: @escaping @Sendable () -> [String: String]) async -> [String: String] {
        await withCheckedContinuation { result in
            DispatchQueue.global(qos: .userInitiated).async { result.resume(returning: environment()) }
        }
    }

    private func completeRefresh(_ refresh: Refresh, key: Key) async -> AgentModelCatalogReply {
        let result = await refresh.task.value
        guard pending[key]?.id == refresh.id else { return cached[key]?.1 ?? result }
        pending[key] = nil
        let chosen = result.models.isEmpty ? cached[key]?.1 ?? result : result
        cached[key] = (now(), chosen)
        if !result.models.isEmpty { persist(result, key: key) }
        return chosen
    }

    private func persist(_ reply: AgentModelCatalogReply, key: Key) {
        guard !reply.models.isEmpty, let cacheDirectory,
              let data = try? WireJSON.encode(reply), data.count <= Self.maxCacheBytes else { return }
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try? data.write(to: cacheDirectory.appendingPathComponent(key.filename), options: .atomic)
    }

    /// The repository's saved catalog or, for a repository that has none yet (a new worktree), the
    /// provider's most recent one from another repository: the live refresh that follows
    /// replaces it, so the menu never waits on a first discovery with nothing to show.
    private func readPersisted(key: Key) -> AgentModelCatalogReply? {
        guard let cacheDirectory else { return nil }
        if let reply = Self.readSaved(cacheDirectory.appendingPathComponent(key.filename)) { return reply }
        let suffix = "-\(key.provider).json"
        let files = (try? FileManager.default.contentsOfDirectory(at: cacheDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let others = files.filter {
            let name = $0.lastPathComponent
            return name.hasSuffix(suffix) && UUID(uuidString: String(name.dropLast(suffix.count))) != nil
        }.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        for file in others.prefix(8) { if let reply = Self.readSaved(file) { return reply } }
        return nil
    }

    private static func readSaved(_ url: URL) -> AgentModelCatalogReply? {
        guard let data = readBoundedFile(url),
              var reply = try? WireJSON.decode(AgentModelCatalogReply.self, from: data),
              (try? reply.validate()) != nil, !reply.models.isEmpty else { return nil }
        reply.source = "saved"
        return reply
    }

    static let maxCacheBytes = 4 * 1024 * 1024
    /// How long Claude Code or Codex may take to answer. They usually do in under a second,
    /// but not when many start at once, as when the app opens with several agent panes.
    static let defaultTimeout: TimeInterval = 15
    /// How long an ACP agent may take to start and open the session its models come from.
    static let acpTimeout: TimeInterval = 25

    /// When Codex last fetched the catalog in `models_cache.json`; nil when it can't be read.
    static func cacheFetchedAt(_ url: URL) -> Date? {
        guard let data = readBoundedFile(url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stamp = json["fetched_at"] as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: stamp) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: stamp)
    }

    static func cacheURL(home: URL, environment: [String: String]) -> URL {
        let root = environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".codex", isDirectory: true)
        return root.appendingPathComponent("models_cache.json")
    }

    static func readCache(home: URL, environment: [String: String]) -> AgentModelCatalogReply? {
        let url = cacheURL(home: home, environment: environment)
        guard let data = readBoundedFile(url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else { return nil }
        let sorted = models.enumerated().filter { $0.element["visibility"] as? String == "list" }
            .sorted {
                let a = $0.element["priority"] as? Int ?? Int.max
                let b = $1.element["priority"] as? Int ?? Int.max
                return a == b ? $0.offset < $1.offset : a < b
            }.map(\.element)
        return .init(models: descriptors(sorted, cache: true), source: "cache")
    }

    private static func readBoundedFile(_ url: URL) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= maxCacheBytes else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while data.count <= maxCacheBytes {
            let count = Darwin.read(fd, &buffer, min(buffer.count, maxCacheBytes + 1 - data.count))
            if count == 0 { break }
            if count < 0 { if errno == EINTR { continue }; return nil }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data.count <= maxCacheBytes ? data : nil
    }

    static func descriptors(_ rows: [[String: Any]], cache: Bool) -> [AgentModelDescriptor] {
        var seen = Set<String>()
        var result: [AgentModelDescriptor] = []
        for row in rows {
            if !cache, row["hidden"] as? Bool == true { continue }
            guard let id = (cache ? row["slug"] : row["model"] ?? row["id"]) as? String else { continue }
            let levels = row[cache ? "supported_reasoning_levels" : "supportedReasoningEfforts"] as? [[String: Any]] ?? []
            var efforts: [AgentReasoningEffort] = []
            for level in levels {
                if let raw = (level["effort"] ?? level["reasoningEffort"]) as? String {
                    let effort = AgentReasoningEffort(rawValue: raw)
                    if (try? effort.validate()) != nil, !efforts.contains(effort) { efforts.append(effort) }
                }
            }
            let defaultRaw = row[cache ? "default_reasoning_level" : "defaultReasoningEffort"] as? String
            let model = AgentModelDescriptor(id: id,
                title: row[cache ? "display_name" : "displayName"] as? String ?? id,
                reasoningEfforts: efforts, defaultReasoningEffort: defaultRaw.map(AgentReasoningEffort.init(rawValue:)),
                isDefault: row[cache ? "is_default" : "isDefault"] as? Bool ?? false)
            guard (try? AgentModelCatalogReply(models: [model]).validate()) != nil,
                  seen.insert(id).inserted else { continue }
            result.append(model)
            if result.count == AgentModelCatalogReply.maxModels { break }
        }
        return result
    }

    /// Claude Code initialize response (2.1.308): models[].value is the selectable
    /// alias; supportedEffortLevels are capabilities, not a bundled model table.
    static func claudeDescriptors(_ rows: [[String: Any]]) -> [AgentModelDescriptor] {
        var result: [AgentModelDescriptor] = []
        var seen = Set<String>()
        let defaultModel = rows.first { $0["value"] as? String == "default" }?["resolvedModel"] as? String
        for row in rows {
            guard let id = row["value"] as? String, id != "default" else { continue }
            let rawEfforts = row["supportedEffortLevels"] as? [String] ?? []
            var efforts: [AgentReasoningEffort] = []
            if row["supportsEffort"] as? Bool != false {
                for raw in rawEfforts {
                    let effort = AgentReasoningEffort(rawValue: raw)
                    if (try? effort.validate()) != nil, !efforts.contains(effort) { efforts.append(effort) }
                }
            }
            let model = AgentModelDescriptor(id: id,
                title: claudeTitle(row["displayName"] as? String ?? id, resolvedModel: row["resolvedModel"] as? String),
                reasoningEfforts: efforts,
                defaultReasoningEffort: (row["defaultEffort"] as? String).map(AgentReasoningEffort.init(rawValue:)),
                resolvedModel: row["resolvedModel"] as? String,
                isDefault: row["isDefault"] as? Bool == true
                    || (defaultModel != nil && row["resolvedModel"] as? String == defaultModel))
            guard (try? AgentModelCatalogReply(models: [model]).validate()) != nil,
                  seen.insert(id).inserted else { continue }
            result.append(model)
            if result.count == AgentModelCatalogReply.maxModels { break }
        }
        return result
    }

    /// Claude Code names aliases by family only ("Opus"); add the version from the
    /// resolved ID ("claude-opus-5-5" → "Opus 5.5") so the menu says which model it is.
    static func claudeTitle(_ title: String, resolvedModel: String?) -> String {
        guard let resolvedModel else { return title }
        let parts = resolvedModel.split(separator: "-")
        guard parts.count >= 4, parts[0] == "claude", parts[1].lowercased() == title.lowercased(),
              parts[2].allSatisfy(\.isNumber), parts[3].allSatisfy(\.isNumber),
              parts[3].count <= 2 else { return title }
        return "\(title) \(parts[2]).\(parts[3])"
    }

    /// Claude Code's effort levels, lowest first.
    static let claudeEffortOrder: [AgentReasoningEffort] = [.low, .medium, .high, .xhigh, .max]

    /// One settings source's effort caps: `maxEffortLevel`, and `modelSettings[key].maxEffortLevel`
    /// by the key as the user wrote it.
    struct ClaudeEffortCap: Equatable, Sendable {
        var maxEffortLevel: AgentReasoningEffort?
        var models: [String: AgentReasoningEffort] = [:]
    }

    /// The caps in Claude Code's `get_settings` reply: each source's own settings, or the
    /// merged `effective` settings from a CLI that reports only those.
    static func claudeEffortCaps(_ reply: [String: Any]) -> [ClaudeEffortCap] {
        func level(_ value: Any?) -> AgentReasoningEffort? {
            (value as? String).map(AgentReasoningEffort.init(rawValue:)).flatMap { claudeEffortOrder.contains($0) ? $0 : nil }
        }
        func cap(_ settings: Any?) -> ClaudeEffortCap? {
            guard let settings = settings as? [String: Any] else { return nil }
            var cap = ClaudeEffortCap(maxEffortLevel: level(settings["maxEffortLevel"]))
            for (key, value) in (settings["modelSettings"] as? [String: Any] ?? [:]).prefix(256) {
                if let found = level((value as? [String: Any])?["maxEffortLevel"]) { cap.models[key] = found }
            }
            return cap.maxEffortLevel == nil && cap.models.isEmpty ? nil : cap
        }
        if let sources = reply["sources"] as? [Any] {
            return sources.prefix(64).compactMap { cap(($0 as? [String: Any])?["settings"]) }
        }
        return cap(reply["effective"]).map { [$0] } ?? []
    }

    /// Whether a `modelSettings` key names `model`: a family alias names the alias itself,
    /// any other key the model it contains. `[1m]` is the same model with a larger window.
    static func claudeSettingsKey(_ key: String, names model: AgentModelDescriptor) -> Bool {
        let families: Set<String> = ["opus", "sonnet", "haiku", "fable"]
        let key = claudeWithoutLongContext(key.trimmingCharacters(in: .whitespaces).lowercased())
        let id = claudeWithoutLongContext(model.id)
        if families.contains(key) { return id == key }
        // A full ID, such as a Bedrock one, names the model it contains.
        let named = model.resolvedModel.map(claudeWithoutLongContext) ?? (families.contains(id) ? nil : id)
        guard let named, !named.isEmpty else { return false }
        return key.contains(named)
    }

    /// `model` without Claude Code's `[1m]` long-context suffix.
    static func claudeWithoutLongContext(_ model: String) -> String {
        model.lowercased().hasSuffix("[1m]") ? String(model.dropLast(4)) : model
    }

    /// Claude Code lowers any effort above a `maxEffortLevel` to the highest one under it, so
    /// those levels leave the menu. A model's own cap replaces its source's; `max` caps
    /// nothing; across sources the lowest wins.
    static func capClaudeEfforts(_ models: [AgentModelDescriptor], caps: [ClaudeEffortCap]) -> [AgentModelDescriptor] {
        guard !caps.isEmpty else { return models }
        return models.map { model in
            let limits = caps.compactMap { cap in
                cap.models.first { claudeSettingsKey($0.key, names: model) }?.value ?? cap.maxEffortLevel
            }.filter { $0 != .max }
            guard let limit = limits.min(by: { rank($0) < rank($1) }) else { return model }
            var model = model
            let allowed = model.reasoningEfforts.filter { rank($0) <= rank(limit) }
            // A level this build doesn't rank stays: Claude Code decides what it means.
            model.reasoningEfforts = model.reasoningEfforts.filter { rank($0) < 0 || rank($0) <= rank(limit) }
            if let effort = model.defaultReasoningEffort, rank(effort) > rank(limit) {
                model.defaultReasoningEffort = allowed.last
            }
            return model
        }
    }

    private static func rank(_ effort: AgentReasoningEffort) -> Int {
        claudeEffortOrder.firstIndex(of: effort) ?? -1
    }
}

/// One bounded, short-lived provider handshake. All mutable state lives on its queue.
private final class AgentModelCatalogDiscovery: @unchecked Sendable {
    private let queue = DispatchQueue(label: "tab.agent-model-catalog")
    private var process: AgentProcess?
    private var continuation: CheckedContinuation<AgentModelCatalogReply, Never>?
    private var requestID = 1
    private var rows: [[String: Any]] = []
    private var cursors = Set<String>()
    private var bytes = 0
    private var provider: AgentChatProvider = .codex
    /// Claude Code's `maxEffortLevel` caps from its settings.
    private var caps: [AgentModelCatalogService.ClaudeEffortCap] = []
    /// Claude Code answered `initialize` with its models; only its settings may be missing.
    private var claudeModelsRead = false
    /// With gateway model discovery on, Claude Code refreshes its model list after `initialize`,
    /// so it is left running this long for the next probe to find a fresh list.
    private var gatewayDiscoveryWait: TimeInterval = 0
    /// How long Claude Code may take to answer `get_settings` after its models.
    static let settingsTimeout: TimeInterval = 3
    /// Codex's catalog file, and when this Codex started: its catalog is listed once Codex
    /// has fetched a fresh one, for this client, since then.
    private var modelsCache: URL?
    private let spawnedAt = Date()
    /// How long Codex may take to fetch its catalog before the cached one is listed.
    static let catalogRefreshWait: TimeInterval = 3
    /// How long a finished Codex may keep fetching its plugin marketplaces with `git` before it is stopped.
    static let startupWorkGrace: TimeInterval = 20

    static func discover(provider: AgentChatProvider, launch: AgentProcess.Launch, directory: String,
                         timeout: TimeInterval, modelsCache: URL? = nil) async -> AgentModelCatalogReply {
        let discovery = AgentModelCatalogDiscovery()
        discovery.provider = provider
        discovery.modelsCache = modelsCache
        if provider == .claude { discovery.gatewayDiscoveryWait = ClaudeCodeModelRoutes.gatewayDiscoveryWait(environment: launch.environment) }
        return await withCheckedContinuation { continuation in
            discovery.queue.async {
                discovery.continuation = continuation
                discovery.queue.asyncAfter(deadline: .now() + timeout) { discovery.finish(success: discovery.claudeModelsRead) }
                do {
                    discovery.process = try AgentProcess(launch: launch, directory: directory, onLine: { data in
                        discovery.queue.async { discovery.receive(data) }
                    }, onExit: { _, _ in
                        // Claude's models count once read, even if it exits before its settings.
                        discovery.queue.async { discovery.finish(success: discovery.claudeModelsRead) }
                    })
                    if provider == .codex {
                        try discovery.process?.write(["id": 1, "method": "initialize", "params": [
                            "clientInfo": ["name": "tab", "version": Release.version]]])
                    } else {
                        try discovery.process?.write(["type": "control_request", "request_id": "1",
                            "request": ["subtype": "initialize", "hooks": [:]]])
                    }
                } catch { discovery.finish(success: false) }
            }
        }
    }

    private func receive(_ data: Data) {
        guard continuation != nil else { return }
        bytes += data.count
        guard bytes <= AgentModelCatalogService.maxCacheBytes else { finish(success: false); return }
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if provider == .claude {
            guard message["type"] as? String == "control_response",
                  let response = message["response"] as? [String: Any],
                  let id = response["request_id"] as? String else { return }
            if id == "settings" {
                // An older CLI without `get_settings` answers with an error; its models stay uncapped.
                if response["subtype"] as? String == "success", let body = response["response"] as? [String: Any] {
                    caps = AgentModelCatalogService.claudeEffortCaps(body)
                }
                finish(success: true)
                return
            }
            guard id == "1" else { return }
            guard response["subtype"] as? String == "success",
                  let body = response["response"] as? [String: Any],
                  let models = body["models"] as? [[String: Any]] else { finish(success: false); return }
            rows = models
            claudeModelsRead = true
            // The settings' effort caps, read once the models are in hand: a CLI that never
            // answers holds the menu only briefly.
            do {
                try process?.write(["type": "control_request", "request_id": "settings", "request": ["subtype": "get_settings"]])
                queue.asyncAfter(deadline: .now() + Self.settingsTimeout) { self.finish(success: true) }
            } catch { finish(success: true) }
            return
        }
        guard
              let id = message["id"] as? Int, id == requestID else { return }
        guard let result = message["result"] as? [String: Any] else { finish(success: false); return }
        do {
            if id == 1 {
                try process?.write(["method": "initialized"])
                waitForCatalog(until: Date().addingTimeInterval(Self.catalogRefreshWait))
            } else {
                guard let page = result["data"] as? [[String: Any]] else { finish(success: false); return }
                rows += page
                guard rows.count <= 4096 else { finish(success: false); return }
                if let cursor = result["nextCursor"] as? String, !cursor.isEmpty {
                    guard cursors.count < 32, cursors.insert(cursor).inserted else { finish(success: false); return }
                    try list(cursor: cursor)
                } else { finish(success: true) }
            }
        } catch { finish(success: false) }
    }

    /// Codex fetches its catalog for this client as it starts and every Codex on the computer
    /// shares the file, so the list waits, briefly, for a fetch newer than this process.
    private func waitForCatalog(until deadline: Date) {
        guard continuation != nil else { return }
        let fresh = modelsCache.flatMap(AgentModelCatalogService.cacheFetchedAt).map { $0 >= spawnedAt.addingTimeInterval(-1) } ?? false
        guard modelsCache != nil, !fresh, Date() < deadline else {
            do { try list(cursor: nil) } catch { finish(success: false) }
            return
        }
        queue.asyncAfter(deadline: .now() + 0.1) { self.waitForCatalog(until: deadline) }
    }

    private func list(cursor: String?) throws {
        requestID += 1
        var params: [String: Any] = ["includeHidden": false, "limit": 100]
        if let cursor { params["cursor"] = cursor }
        try process?.write(["id": requestID, "method": "model/list", "params": params])
    }

    private func finish(success: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        if provider == .codex, let process { stopAfterStartupWork(process, until: Date().addingTimeInterval(Self.startupWorkGrace)) }
        else if provider == .claude, success, gatewayDiscoveryWait > 0, let process {
            queue.asyncAfter(deadline: .now() + gatewayDiscoveryWait) { process.stop() }
        } else { process?.stop() }
        process = nil
        let models = provider == .claude
            ? AgentModelCatalogService.capClaudeEfforts(AgentModelCatalogService.claudeDescriptors(rows), caps: caps)
            : AgentModelCatalogService.descriptors(rows, cache: false)
        continuation.resume(returning: .init(models: success ? models : [],
                                             source: success ? "live" : nil))
    }
}

extension AgentModelCatalogDiscovery {
    /// Codex runs `git`, and `ssh` for an ssh URL, to fetch plugin marketplaces as it starts,
    /// and doesn't wait for them: stopped mid-fetch, `ssh` can be left waiting on the SSH
    /// agent. So a Codex done listing is stopped once its process group holds only itself.
    fileprivate func stopAfterStartupWork(_ process: AgentProcess, until deadline: Date) {
        let leader = process.isRunning ? process.processIdentifier : 0
        guard leader > 0, Date() < deadline, AgentProcessGroup.hasOtherMembers(leader: leader) else { return process.stop() }
        queue.asyncAfter(deadline: .now() + 0.5) { self.stopAfterStartupWork(process, until: deadline) }
    }
}

/// An ACP agent lists its models only for a session: this opens one in the repository with no
/// MCP servers and nothing sent, reads its model and reasoning options, and deletes it
/// again where the agent can, so it never shows among the agent's own conversations. Where
/// it can't, as with Antigravity, the files of that one session are removed once it exits.
private final class AcpModelDiscovery: @unchecked Sendable {
    private let queue = DispatchQueue(label: "tab.acp-model-catalog")
    private var process: AgentProcess?
    private var continuation: CheckedContinuation<AgentModelCatalogReply, Never>?
    private var capabilities: [String: Any] = [:]
    /// The protocol generation the agent answered `initialize` in.
    private var generation = AcpWire.Generation.v1
    private var directory = ""
    private var bytes = 0
    private var models: [AgentModelDescriptor] = []
    private var provider: AgentChatProvider = .acp
    private var environment: [String: String] = [:]
    private var authenticated = false
    private var methods: [[String: Any]] = []
    /// Where Antigravity keeps its sessions, so this one's files can be removed; nil for other agents.
    private var appData: URL?
    /// The session this opened, and when, so only a session made after the start is removed.
    private var sessionID: String?
    private let started = Date()
    /// Per-model options: those learned so far, and the models this discovery switches
    /// through to learn more before it puts the session's own model back.
    private var learned: AcpLearnedModelOptionsStore?
    private var favorites: [String] = []
    private var hidden: Set<String> = []
    private var sessionOptions = AcpSessionOptions()
    private var toLearn: [String] = []
    private var learning: String?
    private var originalModel: String?
    private static let learnRequest = 99
    private static let restoreRequest = 98

    static func discover(launch: AgentProcess.Launch, directory: String, timeout: TimeInterval,
                         provider: AgentChatProvider, environment: [String: String], appData: URL? = nil,
                         learned: AcpLearnedModelOptionsStore? = nil, favorites: [String] = [],
                         hidden: Set<String> = []) async -> AgentModelCatalogReply {
        let discovery = AcpModelDiscovery()
        discovery.directory = directory
        discovery.learned = learned
        discovery.favorites = favorites
        discovery.hidden = hidden
        discovery.provider = provider
        discovery.environment = environment
        discovery.appData = appData
        return await withCheckedContinuation { continuation in
            discovery.queue.async {
                discovery.continuation = continuation
                discovery.queue.asyncAfter(deadline: .now() + timeout) { discovery.finish() }
                do {
                    discovery.process = try AgentProcess(launch: launch, directory: directory, onLine: { data in
                        discovery.queue.async { discovery.receive(data) }
                    }, onExit: { _, _ in
                        discovery.queue.async { discovery.finish() }
                    })
                    // The same advertisement as a conversation's, so the agent offers the
                    // models it would there.
                    try discovery.write(1, "initialize", AcpAgentRuntime.initializeParams(provider: provider))
                } catch { discovery.finish() }
            }
        }
    }

    private func write(_ id: Int, _ method: String, _ params: [String: Any]) throws {
        try process?.write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    private func receive(_ data: Data) {
        guard continuation != nil else { return }
        bytes += data.count
        guard bytes <= AgentModelCatalogService.maxCacheBytes else { finish(); return }
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // A browser sign-in can't happen here; the agent is signed out.
            if AcpAuthentication.asksForBrowser(data) { finish() }
            return
        }
        if message["method"] as? String == "session/update", message["id"] == nil,
           let update = (message["params"] as? [String: Any])?["update"] as? [String: Any],
           update["sessionUpdate"] as? String == "config_option_update" {
            // A model switch's options can come as an update rather than in its answer.
            sessionOptions.update(["configOptions": update["configOptions"] ?? []])
            return
        }
        if message["method"] != nil {
            // Refuse anything the agent asks; this session never runs a prompt.
            if let id = message["id"] {
                try? process?.write(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Not supported while listing models."]])
            }
            return
        }
        let error = message["error"] as? [String: Any]
        if let id = message["id"] as? Int, id == Self.learnRequest || id == Self.restoreRequest {
            // A model the agent won't switch to is skipped; the rest go on.
            if let result = message["result"] as? [String: Any], result["configOptions"] != nil || result["models"] != nil {
                sessionOptions.update(AcpWire.normalizeSessionSetup(result))
            }
            if id == Self.learnRequest, error == nil { learnCurrent(expecting: learning) }
            if id == Self.learnRequest { learnNext() } else { closeSession() }
            return
        }
        if message["id"] as? Int == 2, let error, !authenticated, (error["code"] as? NSNumber)?.intValue == -32000,
           let method = AcpAuthentication.method(methods, provider: provider, environment: environment) {
            // Signed in as the runtime would be, then asked again.
            authenticated = true
            let login = AcpWire.request("authenticate", params: ["methodId": method], generation: generation)
            try? write(3, login.method, login.params)
            return
        }
        guard let id = message["id"] as? Int, let result = message["result"] as? [String: Any] else {
            if message["id"] != nil { finish() }
            return
        }
        do {
            switch id {
            case 1:
                generation = AcpWire.generation(result)
                let result = AcpWire.normalizeInitialize(result)
                learned?.setVersion((result["agentInfo"] as? [String: Any])?["version"] as? String)
                capabilities = result["agentCapabilities"] as? [String: Any] ?? [:]
                methods = result["authMethods"] as? [[String: Any]] ?? []
                try write(2, "session/new", ["cwd": directory, "mcpServers": [Any]()])
            case 3:
                try write(2, "session/new", ["cwd": directory, "mcpServers": [Any]()])
            case 2:
                sessionOptions = AcpSessionOptions(AcpWire.normalizeSessionSetup(result))
                models = sessionOptions.descriptors()
                sessionID = result["sessionId"] as? String
                learnCurrent(expecting: nil)
                if let learned, sessionID != nil, sessionOptions.option("model") != nil || !sessionOptions.models.isEmpty {
                    // Favorites first, a few at a time: each switch is a request the menu waits on.
                    toLearn = AcpLearnedModelOptions.batch(AcpLearnedModelOptions.modelsToDiscover(
                        models, favorites: favorites, hidden: hidden, learned: learned.learned, current: sessionOptions.model))
                    originalModel = sessionOptions.model
                }
                learnNext()
            default:
                finish()
            }
        } catch { finish() }
    }

    /// Notes the options the session reports for its model, once it runs the one asked for.
    private func learnCurrent(expecting model: String?) {
        guard let learned, let current = AcpLearnedModelOptions.current(sessionOptions),
              model == nil || current.model == model else { return }
        learned.learn(model: current.model, options: current.options, source: .discovered)
    }

    /// Switches the session to the next model to learn, or, with none left, back to its own.
    private func learnNext() {
        guard let sessionID else { return closeSession() }
        if toLearn.isEmpty {
            learning = nil
            guard let originalModel, sessionOptions.model != originalModel else { return closeSession() }
            self.originalModel = nil
            return (try? writeModel(originalModel, id: Self.restoreRequest, session: sessionID)) ?? closeSession()
        }
        let model = toLearn.removeFirst()
        learning = model
        do { try writeModel(model, id: Self.learnRequest, session: sessionID) } catch { closeSession() }
    }

    private func writeModel(_ model: String, id: Int, session: String) throws {
        if let option = sessionOptions.option("model") {
            try write(id, "session/set_config_option", ["sessionId": session, "configId": option.id, "value": model])
        } else {
            try write(id, "session/set_model", ["sessionId": session, "modelId": model])
        }
        // The answer may not say the model changed; the switch it asked for did.
        if let index = sessionOptions.configOptions.firstIndex(where: { $0.id == sessionOptions.option("model")?.id }) {
            sessionOptions.configOptions[index].current = model
        } else {
            sessionOptions.currentModel = model
        }
    }

    /// Deletes or closes the session where the agent can, then finishes.
    private func closeSession() {
        let session = (capabilities["sessionCapabilities"] as? [String: Any]) ?? [:]
        if let sessionID, session["delete"] != nil || session["close"] != nil {
            if (try? write(4, session["delete"] != nil ? "session/delete" : "session/close", ["sessionId": sessionID])) == nil { finish() }
        } else {
            finish()
        }
    }

    private func finish() {
        guard let continuation else { return }
        if let learned { models = AcpLearnedModelOptions.apply(learned.learned, to: models) }
        self.continuation = nil
        process?.stop()
        process = nil
        if let appData, let sessionID {
            // Once the agent has exited and can't write the session again.
            let started = started
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
                AntigravityAppData.removeConversation(sessionID, root: appData, createdAfter: started)
            }
        }
        let listed = Array(models.prefix(AgentModelCatalogReply.maxModels))
        continuation.resume(returning: .init(models: listed, source: listed.isEmpty ? nil : "live"))
    }
}

/// OpenCode's models from its server: the configured external one, or the shared one of
/// its CLI, which stays up a short while for the conversation likely to follow.
enum OpenCodeModelDiscovery {
    /// Nil when this OpenCode has no server to ask, so the caller asks over ACP.
    static func discover(_ config: AgentProviderConfig, environment: [String: String], directory: String,
                         manager: OpenCodeServerManager = .shared) async -> [AgentModelDescriptor]? {
        do {
            let executable = OpenCodeServerManager.externalEndpoint(environment) != nil ? ""
                : try AgentProviderLaunch.executable(config, environment: environment).path
            let lease = try await manager.lease(executable: executable, configDirectory: environment["OPENCODE_CONFIG_DIR"],
                                                arguments: config.arguments, environment: environment, ledger: nil)
            defer { lease.release() }
            let models = try await OpenCodeCatalog.read(lease.client, directory: directory)
            return models.isEmpty ? nil : models
        } catch {
            return nil
        }
    }
}
