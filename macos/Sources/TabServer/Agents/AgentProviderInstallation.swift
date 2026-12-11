import Foundation
import TabCore
import TabProtocol

/// How a provider's CLI was installed, which decides how it updates: Homebrew, mise and the
/// JavaScript package managers update their own copy, and some CLIs update themselves.
/// Mirrors the provider source's maintenance resolver, which reads ownership from the
/// executable's real path and proves it with the owner's own tool where it can.
enum AgentProviderInstallation: Equatable, Sendable {
    case homebrew(name: String, cask: Bool, brew: String)
    /// A global npm package in `prefix`, which the npm there updates.
    case npm(package: String, npm: String, prefix: String)
    case bun(package: String, bun: String)
    /// `allowBuild`: pnpm 10.4 or later, which runs the package's install script only when allowed.
    case pnpm(package: String, pnpm: String, allowBuild: Bool)
    case yarn(package: String, yarn: String)
    case volta(package: String, volta: String)
    /// Vite+'s global packages, installed by `vp`.
    case vitePlus(package: String, vp: String)
    /// A mise tool, by the name mise lists it under.
    case mise(tool: String, mise: String)
    /// A port of MacPorts, whose root-owned prefix only `sudo port` changes; nil when its
    /// registry couldn't say which port.
    case macPorts(port: String?)
    /// A vendor's own installer, which updates with these arguments and variables, and
    /// publishes its latest release at `latest`.
    case native(executable: String, arguments: [String], environment: [String: String], latest: AgentProviderLatestSource?)
    /// The CLI updates itself with these arguments.
    case selfUpdating(executable: String, arguments: [String])
    /// A vendor release Tab installed itself, which Tab updates the same way.
    case tabRelease
    /// Read-only, such as the Nix store, or installed some other way.
    case manual

    /// Who installed it, as the app names it.
    var label: String? {
        switch self {
        case .homebrew: "Homebrew"
        case .npm: "npm"
        case .bun: "Bun"
        case .pnpm: "pnpm"
        case .yarn: "Yarn"
        case .volta: "Volta"
        case .vitePlus: "Vite+"
        case .mise: "mise"
        case .macPorts: "MacPorts"
        case .native, .selfUpdating: "its own installer"
        case .tabRelease: "Tab"
        case .manual: nil
        }
    }

    /// The program and arguments that update it.
    var update: (executable: String, arguments: [String])? {
        switch self {
        case let .homebrew(name, cask, brew): (brew, ["upgrade"] + (cask ? ["--cask"] : []) + [name])
        // npm 12 runs an install script only when allowed; older npm only warns about the flag.
        case let .npm(package, npm, prefix): (npm, ["install", "-g", "--prefix", prefix, "--allow-scripts=\(package)", package + "@latest"])
        case let .bun(package, bun): (bun, ["add", "-g", package + "@latest"])
        case let .pnpm(package, pnpm, allowBuild): (pnpm, ["add", "-g"] + (allowBuild ? ["--allow-build=\(package)"] : []) + [package + "@latest"])
        case let .yarn(package, yarn): (yarn, ["global", "add", package + "@latest"])
        case let .volta(package, volta): (volta, ["install", package + "@latest"])
        case let .vitePlus(package, vp): (vp, ["i", "-g", package])
        case let .mise(tool, mise): (mise, ["upgrade", tool])
        case let .native(executable, arguments, _, _): (executable, arguments)
        case let .selfUpdating(executable, arguments): (executable, arguments)
        case .macPorts, .tabRelease, .manual: nil
        }
    }

    /// Variables the update runs with on top of the provider's, such as the home a vendor's
    /// installer finds its install through.
    var updateEnvironment: [String: String] {
        if case let .native(_, _, environment, _) = self { return environment }
        return [:]
    }

    /// What to run by hand when Tab can't run the update.
    var manualCommand: String? {
        if case .macPorts(let port) = self { return "sudo port upgrade \(port ?? "<port>")" }
        return nil
    }

    /// What updates it: its command, or Tab's release installer for a release Tab installed.
    func updateStep(_ spec: AgentProviderSpec) -> AgentProviderMaintenanceStep? {
        if case .tabRelease = self { return spec.releaseManifest == nil ? nil : .release(spec) }
        return update.map { .command($0.executable, $0.arguments) }
    }

    /// Updates of tools that share a package store wait for each other, here and in other
    /// servers on this Mac (see `AgentUpdateLock`).
    var lockKey: String {
        switch self {
        case .homebrew: "brew"
        case let .npm(_, _, prefix): "npm:" + prefix
        case .bun: "bun"
        case .pnpm: "pnpm"
        case .yarn: "yarn"
        case .volta: "volta"
        case .vitePlus: "vite-plus"
        case .mise: "mise"
        case .macPorts: "macports"
        case let .native(executable, _, _, _): "native:" + executable
        case let .selfUpdating(executable, _): "self:" + executable
        case .tabRelease: "release"
        case .manual: "manual"
        }
    }

    /// Where the latest release is looked up: the package manager's own answer where it
    /// has one, which follows its registry and release-age settings.
    func latestSource(_ spec: AgentProviderSpec, version: String? = nil) -> AgentProviderLatestSource? {
        switch self {
        case let .homebrew(name, cask, brew): .homebrew(name: name, cask: cask, brew: brew)
        case let .npm(package, npm, prefix): .npmView(package: package, npm: npm, prefix: prefix)
        case let .pnpm(package, pnpm, _): .pnpm(package: package, pnpm: pnpm)
        case let .bun(package, _), let .yarn(package, _), let .volta(package, _), let .vitePlus(package, _): .npm(package)
        case let .mise(tool, mise): .mise(tool: tool, mise: mise)
        case let .native(_, _, _, latest): latest ?? Self.packageName(spec, version: version).map(AgentProviderLatestSource.npm)
        case .macPorts, .selfUpdating, .tabRelease, .manual:
            spec.releaseManifest.flatMap(AgentProviderRelease.manifestURL).map(AgentProviderLatestSource.manifest)
                ?? Self.packageName(spec, version: version).map(AgentProviderLatestSource.npm)
        }
    }

    /// The npm package of `spec`'s CLI: OpenCode 1.x is `opencode-ai` and 2.x `@opencode/cli`,
    /// and an update stays within the generation installed, since 2.x converts the shared
    /// database in place.
    static func packageName(_ spec: AgentProviderSpec, version: String?) -> String? {
        guard spec.executable == "opencode" else { return spec.npmPackage }
        return openCodeGeneration(version) == 1 ? "opencode-ai" : "@opencode/cli"
    }

    /// OpenCode's major version, 2 when unknown.
    static func openCodeGeneration(_ version: String?) -> Int {
        guard let major = version?.split(separator: ".").first.flatMap({ Int($0.filter(\.isNumber)) }) else { return 2 }
        return major < 2 ? 1 : major
    }

    /// Who owns `executable`, from its path and real path, in the provider source's order:
    /// the Nix store and mise, MacPorts, the vendor's own installer, Vite+, Bun, pnpm, Yarn,
    /// Volta, npm, then Homebrew (whose Node's npm globals still belong to npm).
    static func detect(_ executable: URL, spec: AgentProviderSpec, environment: [String: String],
                       home: URL = URL(fileURLWithPath: NSHomeDirectory()), version: String? = nil) -> AgentProviderInstallation {
        let path = executable.standardizedFileURL.path
        let resolved = executable.resolvingSymlinksInPath().path
        let paths = [path, resolved]
        if paths.contains(where: { $0.hasPrefix("/nix/store/") }) { return .manual }
        // Vercel's fx, run as a custom ACP agent, updates itself unless Homebrew's `fx-agent` owns it.
        if spec.wire == .acp, FxAcp.isFx(executable: path), let fx = FxAcp.installation(path: path, resolved: resolved) { return fx }
        if let mise = miseOwner(path: path, resolved: resolved, spec: spec, environment: environment, home: home, version: version) {
            return mise
        }
        if let port = macPortsOwner(paths, environment: environment) { return port }
        let package = nodePackage(resolved)
        if package == nil, let native = nativeInstaller(path: path, resolved: resolved, spec: spec, environment: environment, home: home) {
            return native
        }
        let wanted = package ?? packageName(spec, version: version)
        if let wanted, paths.contains(where: isVitePlus),
           let vp = locate("vp", environment: environment, fallback: [home.path + "/.vite-plus/bin/vp"]) {
            return .vitePlus(package: wanted, vp: vp)
        }
        if let package {
            if resolved.contains("/.bun/install/global/node_modules/"),
               let bun = locate("bun", environment: environment, fallback: [home.path + "/.bun/bin/bun"]) {
                return .bun(package: package, bun: bun)
            }
            if resolved.contains("/pnpm/global/") || resolved.contains("/Library/pnpm/"),
               let pnpm = locate("pnpm", environment: environment, fallback: []) {
                let version = run(pnpm, ["--version"], environment: environment).flatMap(AgentProviderVersion.find)
                return .pnpm(package: package, pnpm: pnpm, allowBuild: version.map { !AgentProviderVersion.isOlder($0, than: "10.4.0") } ?? false)
            }
            if resolved.range(of: #"/yarn/(data/)?global/node_modules/"#, options: .regularExpression) != nil,
               let yarn = locate("yarn", environment: environment, fallback: []) {
                return .yarn(package: package, yarn: yarn)
            }
        }
        if let wanted, let volta = voltaOwner(path: path, resolved: resolved, package: wanted, environment: environment, home: home) {
            return volta
        }
        if let package, let prefix = resolved.range(of: "/lib/node_modules/").map({ String(resolved[..<$0.lowerBound]) }) {
            // The npm next to the package's own Node owns its prefix; another npm is told the prefix.
            let own = prefix + "/bin/npm"
            if FileManager.default.isExecutableFile(atPath: own) { return .npm(package: package, npm: own, prefix: prefix) }
            if let npm = locate("npm", environment: environment, fallback: []) { return .npm(package: package, npm: npm, prefix: prefix) }
        }
        if let range = resolved.range(of: #"/(Cellar|Caskroom)/[^/]+/"#, options: .regularExpression),
           let brew = locate("brew", environment: environment, fallback: ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]) {
            let match = resolved[range].split(separator: "/")
            // Only the Homebrew whose prefix holds the keg can upgrade it.
            let kegRoot = String(resolved[..<range.lowerBound])
            if match.count == 2, homebrewPrefix(brew, environment: environment).map({ owns($0, kegRoot) }) ?? false {
                return .homebrew(name: String(match[1]), cask: match[0] == "Caskroom", brew: brew)
            }
        }
        if spec.releaseManifest != nil { return vendorRelease(resolved, spec: spec, home: home) }
        if let arguments = spec.selfUpdateArguments { return .selfUpdating(executable: executable.path, arguments: arguments) }
        return .manual
    }

    // MARK: Owners

    private static func owns(_ prefix: String, _ path: String) -> Bool {
        let a = URL(fileURLWithPath: prefix).resolvingSymlinksInPath().standardizedFileURL.path
        let b = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        return a == b
    }

    /// `brew --prefix`, asked of that Homebrew.
    static func homebrewPrefix(_ brew: String, environment: [String: String]) -> String? {
        var environment = environment
        environment["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        return run(brew, ["--prefix"], environment: environment)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    }

    /// Vite+'s shims live in `<VP_HOME>/bin`: `~/.vite-plus` or `~/.local/share/vite-plus`.
    static func isVitePlus(_ path: String) -> Bool {
        path.range(of: #"/(\.vite-plus|\.local/share/vite-plus)/bin/"#, options: .regularExpression) != nil
    }

    /// Volta's shims are links to `volta-shim`; the package's image in Volta's home proves it owns it.
    static func voltaOwner(path: String, resolved: String, package: String, environment: [String: String],
                           home: URL) -> AgentProviderInstallation? {
        guard (resolved as NSString).lastPathComponent == "volta-shim" else { return nil }
        let voltaHome = ((path as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        let image = ([voltaHome, "tools", "image", "packages"] + package.split(separator: "/").map(String.init))
            .joined(separator: "/")
        guard FileManager.default.fileExists(atPath: image),
              let volta = locate("volta", environment: environment, fallback: [voltaHome + "/bin/volta", home.path + "/.volta/bin/volta"])
        else { return nil }
        return .volta(package: package, volta: volta)
    }

    /// Whether mise owns the CLI: a shim or command wrapper (a link to `mise` itself), or an
    /// install under mise's data folder, proven by `mise ls --json --installed`, which also
    /// gives the name mise upgrades it by. npm globals under mise's own Node belong to npm.
    static func miseOwner(path: String, resolved: String, spec: AgentProviderSpec, environment: [String: String],
                          home: URL, version: String?) -> AgentProviderInstallation? {
        let dataDir = environment["MISE_DATA_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        let isShim = (resolved as NSString).lastPathComponent == "mise" || path.contains("/mise/shims/")
            || dataDir.map { path.hasPrefix($0 + "/shims/") } == true
        let isInstall = (resolved.contains("/mise/installs/") && !resolved.contains("/mise/installs/node/"))
            || dataDir.map { resolved.hasPrefix($0 + "/installs/") && !resolved.hasPrefix($0 + "/installs/node/") } == true
        guard isShim || isInstall,
              let mise = locate("mise", environment: environment, fallback: [home.path + "/.local/bin/mise", "/opt/homebrew/bin/mise"])
        else { return nil }
        let command = (path as NSString).lastPathComponent
        var target = resolved
        if isShim {
            // A shim runs whatever mise resolves for its name.
            guard let which = run(mise, ["which", command], environment: environment)?
                .trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty else { return .manual }
            target = URL(fileURLWithPath: which).resolvingSymlinksInPath().path
        }
        guard let listing = run(mise, ["ls", "--json", "--installed"], environment: environment),
              let tool = miseTool(listing: Data(listing.utf8), owning: target) else { return .manual }
        // mise's `opencode` follows releases into 2.x, so it would take a 1.x install across that line.
        if spec.executable == "opencode", openCodeGeneration(version) == 1 { return .manual }
        return .mise(tool: tool, mise: mise)
    }

    /// The tool in a `mise ls --json --installed` listing whose install holds `path`.
    static func miseTool(listing: Data, owning path: String) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: listing) as? [String: Any] else { return nil }
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        for tool in json.keys.sorted() {
            for install in json[tool] as? [[String: Any]] ?? [] {
                guard let folder = install["install_path"] as? String else { continue }
                let root = URL(fileURLWithPath: folder).resolvingSymlinksInPath().path
                if real.hasPrefix(root + "/") || path.hasPrefix(folder + "/") { return tool }
            }
        }
        return nil
    }

    /// MacPorts owns a CLI under a prefix holding `bin/port`; `port provides` names the port.
    static func macPortsOwner(_ paths: [String], environment: [String: String]) -> AgentProviderInstallation? {
        var candidates: [String] = []
        for path in paths {
            var folder = (path as NSString).deletingLastPathComponent
            while folder != "/" && !folder.isEmpty {
                candidates.append(folder + "/bin/port")
                folder = (folder as NSString).deletingLastPathComponent
            }
        }
        for port in candidates where FileManager.default.isExecutableFile(atPath: port) {
            let prefix = ((port as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent + "/"
            let owned = Array(Set(paths.filter { $0.hasPrefix(prefix) })).sorted()
            guard !owned.isEmpty else { continue }
            // A registry that can't be read is no proof the files are free to update.
            guard let output = run(port, ["provides"] + owned, environment: environment) else { return .macPorts(port: nil) }
            guard let range = output.range(of: #"is provided by: (\S+)"#, options: .regularExpression) else { return nil }
            let name = String(output[range].split(separator: " ").last ?? "")
            return .macPorts(port: name.range(of: #"^[\w.+-]+$"#, options: .regularExpression) != nil ? name : nil)
        }
        return nil
    }

    /// A vendor's own installer: Claude Code's native build (`~/.local/share/claude/versions`),
    /// Codex's standalone build (`<CODEX_HOME>/packages/standalone`), and OpenCode's curl
    /// install (`<home>/.opencode/bin/opencode`).
    static func nativeInstaller(path: String, resolved: String, spec: AgentProviderSpec, environment: [String: String],
                                home: URL) -> AgentProviderInstallation? {
        switch spec.executable {
        case "claude":
            guard [path, resolved].contains(where: { $0.contains("/.local/share/claude/") || $0.contains("/claude/versions/") })
            else { return nil }
            let channel = claudeUpdateChannel(environment: environment, home: home)
            return .native(executable: path, arguments: ["update"], environment: [:],
                           latest: URL(string: "https://downloads.claude.ai/claude-code-releases/\(channel)").map(AgentProviderLatestSource.claudeNative))
        case "codex":
            guard let codexHome = [resolved, path].lazy.compactMap(codexStandaloneHome).first else { return nil }
            return .native(executable: path, arguments: ["update"], environment: ["CODEX_HOME": codexHome], latest: .codexNative)
        case "opencode":
            guard let openCodeHome = [resolved, path].lazy.compactMap(openCodeNativeHome).first else { return nil }
            return .native(executable: path, arguments: ["upgrade", "--method", "curl"], environment: ["HOME": openCodeHome], latest: nil)
        default:
            return nil
        }
    }

    /// The `CODEX_HOME` a standalone Codex build lives in.
    static func codexStandaloneHome(_ path: String) -> String? {
        guard let range = path.range(of: "/packages/standalone/") else { return nil }
        let home = String(path[..<range.lowerBound])
        return home.isEmpty ? "/" : home
    }

    /// The home OpenCode's curl installer wrote `.opencode/bin/opencode` into.
    static func openCodeNativeHome(_ path: String) -> String? {
        guard path.hasSuffix("/.opencode/bin/opencode") else { return nil }
        let home = String(path.dropLast("/.opencode/bin/opencode".count))
        return home.isEmpty ? "/" : home
    }

    /// Claude Code's `autoUpdatesChannel`, `latest` or `stable`: its own settings, then the
    /// managed settings and their drop-ins, the last that says winning.
    static func claudeUpdateChannel(environment: [String: String], home: URL,
                                    managed: String = "/Library/Application Support/ClaudeCode") -> String {
        let config = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? home.path + "/.claude"
        let dropIns = ((try? FileManager.default.contentsOfDirectory(atPath: managed + "/managed-settings.d")) ?? [])
            .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted().map { managed + "/managed-settings.d/" + $0 }
        let channels = ([config + "/settings.json", managed + "/managed-settings.json"] + dropIns).compactMap { file -> String? in
            guard let data = FileManager.default.contents(atPath: file),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let channel = json["autoUpdatesChannel"] as? String, ["latest", "stable"].contains(channel) else { return nil }
            return channel
        }
        return channels.last ?? "latest"
    }

    /// What a short probe of `executable` printed, nil when it failed.
    static func run(_ executable: String, _ arguments: [String], environment: [String: String], timeout: TimeInterval = 8) -> String? {
        guard let output = try? ProcessRunner.run(executable, arguments, directory: NSHomeDirectory(), environment: environment,
                                                  timeout: timeout, outputLimit: 4 * 1024 * 1024),
              output.succeeded else { return nil }
        return output.stdoutText
    }

    /// A CLI its vendor publishes as a release, such as Antigravity's: one Tab installed in its
    /// versions folder updates through Tab; the vendor's own standalone install, a writable
    /// file at `~/.local/bin/<command>`, updates itself; a wrapper, a read-only copy or one
    /// anywhere else is updated by hand.
    static func vendorRelease(_ resolved: String, spec: AgentProviderSpec, home: URL) -> AgentProviderInstallation {
        let homes = [home.path, home.resolvingSymlinksInPath().path]
        let versions = AgentProviderRelease.versionsDirectory(spec, home: home)
        for folder in [versions.path, versions.resolvingSymlinksInPath().path] where resolved.hasPrefix(folder + "/") {
            return .tabRelease
        }
        let standalone = homes.map { URL(fileURLWithPath: $0).appendingPathComponent(".local/bin/\(spec.executable ?? "")").path }
        let manager = FileManager.default
        guard standalone.contains(resolved), let arguments = spec.selfUpdateArguments,
              (try? manager.attributesOfItem(atPath: resolved))?[.type] as? FileAttributeType == .typeRegular,
              manager.isWritableFile(atPath: resolved),
              manager.isWritableFile(atPath: (resolved as NSString).deletingLastPathComponent) else { return .manual }
        return .selfUpdating(executable: resolved, arguments: arguments)
    }

    /// The package `path` runs from inside a `node_modules` folder, scoped or not.
    static func nodePackage(_ path: String) -> String? {
        guard let range = path.range(of: "/node_modules/", options: .backwards) else { return nil }
        let parts = path[range.upperBound...].split(separator: "/")
        guard let first = parts.first else { return nil }
        if first.hasPrefix("@") {
            guard parts.count > 1 else { return nil }
            return "\(first)/\(parts[1])"
        }
        return String(first)
    }

    /// How Tab would install a missing CLI of `spec`: its vendor's verified release, else
    /// Homebrew, else npm.
    static func install(_ spec: AgentProviderSpec, environment: [String: String]) -> AgentProviderMaintenanceStep? {
        if spec.releaseManifest != nil { return .release(spec) }
        if let name = spec.homebrew,
           let brew = locate("brew", environment: environment, fallback: ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]) {
            return .command(brew, ["install"] + (spec.homebrewIsCask ? ["--cask"] : []) + [name])
        }
        if let package = packageName(spec, version: nil), let npm = locate("npm", environment: environment, fallback: []) {
            return .command(npm, ["install", "-g", package])
        }
        return nil
    }

    static func locate(_ name: String, environment: [String: String], fallback: [String]) -> String? {
        if let found = try? AgentProcess.resolve(name, environment: environment) { return found.path }
        return fallback.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// A command line as a user would type it.
    static func commandLine(_ executable: String, _ arguments: [String]) -> String {
        ([(executable as NSString).lastPathComponent] + arguments).map { argument in
            argument.allSatisfy({ $0.isLetter || $0.isNumber || "-_./@=:".contains($0) }) ? argument : "'\(argument)'"
        }.joined(separator: " ")
    }
}

/// One install or update: a command to run, or a vendor release Tab downloads and checks itself.
enum AgentProviderMaintenanceStep: Sendable {
    case command(String, [String])
    case release(AgentProviderSpec)

    /// What the app shows the step as.
    var line: String {
        switch self {
        case let .command(executable, arguments): AgentProviderInstallation.commandLine(executable, arguments)
        case .release(let spec): "Download \(spec.name) from \(spec.vendor ?? "its vendor") and check its SHA-512"
        }
    }
}

/// Where a provider's latest release is published.
enum AgentProviderLatestSource: Hashable, Sendable {
    /// The public npm registry, for a package whose manager has no lookup of its own.
    case npm(String)
    /// `npm view`, which follows the user's registry and `.npmrc`.
    case npmView(package: String, npm: String, prefix: String)
    /// `pnpm outdated -g`, which unlike the registry's latest tag honours `minimumReleaseAge`.
    case pnpm(package: String, pnpm: String)
    case homebrew(name: String, cask: Bool, brew: String)
    /// `mise latest`, which honours mise's own settings.
    case mise(tool: String, mise: String)
    /// Claude Code's native release channel, which holds the version as plain text.
    case claudeNative(URL)
    /// Codex's standalone release channel, which `codex update` installs.
    case codexNative
    /// A vendor manifest, `{version, url, sha512}`.
    case manifest(URL)
    /// fx's stable release, `latest.txt` at releases.fx.sh, which `fx upgrade` installs.
    case fxRelease

    static let codexChannel = URL(string: "https://releases.openai.com/codex/channels/latest")!

    var cacheKey: String {
        switch self {
        case .npm(let package): "npm:" + package
        case let .npmView(package, npm, prefix): "npm-view:\(npm):\(prefix):\(package)"
        case let .pnpm(package, pnpm): "pnpm:\(pnpm):\(package)"
        case let .homebrew(name, cask, _): (cask ? "cask:" : "brew:") + name
        case let .mise(tool, mise): "mise:\(mise):\(tool)"
        case .claudeNative(let url): "claude-native:" + url.absoluteString
        case .codexNative: "codex-native"
        case .manifest(let url): "manifest:" + url.absoluteString
        case .fxRelease: "fx-release"
        }
    }
}

/// Latest releases, looked up at most hourly per package and retried a minute after one
/// couldn't be found, as the provider source's ProviderLatestVersions does. A lookup that
/// fails after one succeeded answers with the last version found, so a network blip never
/// makes an update notice come and go.
actor AgentProviderLatestVersions {
    static let foundLifetime: TimeInterval = 3600
    static let missingLifetime: TimeInterval = 60

    private var entries: [String: (expires: Date, version: String?)] = [:]
    private var lastKnown: [String: String] = [:]
    private var running: [String: Task<String?, Never>] = [:]
    private let now: @Sendable () -> Date
    private let lookup: @Sendable (AgentProviderLatestSource) async -> String?
    private let environment: @Sendable () -> [String: String]

    init(now: @escaping @Sendable () -> Date = { Date() },
         environment: @escaping @Sendable () -> [String: String] = { AgentProcess.environment() },
         lookup: (@Sendable (AgentProviderLatestSource) async -> String?)? = nil) {
        self.now = now
        self.environment = environment
        self.lookup = lookup ?? { await AgentProviderLatestVersions.fetch($0, environment: environment()) }
    }

    func latest(_ source: AgentProviderLatestSource, fresh: Bool = false) async -> String? {
        let key = source.cacheKey
        if !fresh, let entry = entries[key], entry.expires > now() { return entry.version }
        if let task = running[key] { return await task.value }
        let lookup = lookup
        let task = Task { await lookup(source) }
        running[key] = task
        let found = await task.value
        running[key] = nil
        if let found { lastKnown[key] = found }
        let version = found ?? lastKnown[key]
        entries[key] = (now().addingTimeInterval(found == nil ? Self.missingLifetime : Self.foundLifetime), version)
        return version
    }

    func invalidate() { entries = [:] }

    static func fetch(_ source: AgentProviderLatestSource, environment: [String: String]) async -> String? {
        switch source {
        case .npm(let package):
            let name = package.replacingOccurrences(of: "/", with: "%2F")
            guard let url = URL(string: "https://registry.npmjs.org/\(name)/latest") else { return nil }
            guard let json = await getJSON(url) as? [String: Any], let version = json["version"] as? String else { return nil }
            return AgentProviderVersion.find(in: version)
        case let .npmView(package, npm, prefix):
            return await probe(npm, ["view", "--prefix", prefix, package + "@latest", "version"], environment: environment)
                .flatMap(AgentProviderVersion.find)
        case let .pnpm(package, pnpm):
            guard let output = await probe(pnpm, ["outdated", "-g", "--format", "json", package], environment: environment,
                                           acceptFailure: true) else { return nil }
            if let version = pnpmOutdated(Data(output.utf8), package: package) { return version }
            // Nothing newer it would install: the installed one is the latest.
            return await probe(pnpm, ["list", "-g", "--json", package], environment: environment)
                .flatMap { pnpmInstalled(Data($0.utf8), package: package) }
        case let .homebrew(name, cask, brew):
            // Homebrew's own metadata says what `brew upgrade` would install.
            var environment = environment
            environment["HOMEBREW_NO_AUTO_UPDATE"] = "1"
            let arguments = ["info", "--json=v2"] + (cask ? ["--cask"] : []) + [name]
            return await probe(brew, arguments, environment: environment).flatMap { homebrewVersion(Data($0.utf8), cask: cask) }
        case let .mise(tool, mise):
            return await probe(mise, ["latest", tool], environment: environment).flatMap(AgentProviderVersion.find)
        case .claudeNative(let url):
            guard let text = await get(url).map({ String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }),
                  text.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil else { return nil }
            return text
        case .codexNative:
            guard let json = await getJSON(AgentProviderLatestSource.codexChannel) as? [String: Any] else { return nil }
            return codexChannelVersion(json)
        case .manifest(let url):
            return try? await AgentProviderRelease.manifest(url).version
        case .fxRelease:
            return await get(FxAcp.latestReleaseURL).flatMap { FxAcp.latestVersion(String(decoding: $0, as: UTF8.self)) }
        }
    }

    /// A probe of a package manager that may go to the network: a minute at most, without
    /// prompts, in the provider's environment.
    private static func probe(_ executable: String, _ arguments: [String], environment: [String: String],
                              acceptFailure: Bool = false) async -> String? {
        var adjusted = environment
        adjusted["CI"] = "1"
        adjusted["NO_COLOR"] = "1"
        let environment = adjusted
        guard let output = try? await runBlocking({
            try ProcessRunner.run(executable, arguments, directory: NSHomeDirectory(), environment: environment, timeout: 60)
        }), output.succeeded || acceptFailure else { return nil }
        return output.stdoutText
    }

    private static func get(_ url: URL) async -> Data? {
        var request = URLRequest(url: url, timeoutInterval: 4)
        request.setValue("application/json, text/plain", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    private static func getJSON(_ url: URL) async -> Any? {
        await get(url).flatMap { try? JSONSerialization.jsonObject(with: $0) }
    }

    /// `rust-v0.130.0` from Codex's release channel.
    static func codexChannelVersion(_ json: [String: Any]) -> String? {
        guard let tag = json["tag_name"] as? String, let range = tag.range(of: #"^rust-v(\d+\.\d+\.\d+)$"#, options: .regularExpression)
        else { return nil }
        return String(tag[range].dropFirst("rust-v".count))
    }

    /// The version `pnpm outdated -g --format json` would update `package` to.
    static func pnpmOutdated(_ data: Data, package: String) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entry = json[package] as? [String: Any] else { return nil }
        return ((entry["latest"] ?? entry["wanted"]) as? String).flatMap(AgentProviderVersion.find)
    }

    /// The version of `package` `pnpm list -g --json` reports.
    static func pnpmInstalled(_ data: Data, package: String) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let roots = (json as? [[String: Any]]) ?? [(json as? [String: Any]) ?? [:]]
        for root in roots {
            let dependencies = root["dependencies"] as? [String: Any]
            if let version = (dependencies?[package] as? [String: Any])?["version"] as? String { return AgentProviderVersion.find(in: version) }
        }
        return nil
    }

    static func homebrewVersion(_ data: Data, cask: Bool) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if cask {
            return ((json["casks"] as? [[String: Any]])?.first?["version"] as? String).flatMap(AgentProviderVersion.find)
        }
        let versions = (json["formulae"] as? [[String: Any]])?.first?["versions"] as? [String: Any]
        return (versions?["stable"] as? String).flatMap(AgentProviderVersion.find)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
