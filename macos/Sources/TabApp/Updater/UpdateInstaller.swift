import Darwin
import Foundation
import Security
import TabCore
import TabProtocol

/// The installed app that updates replace: a signed `Tab.app` outside a
/// disk image and App Translocation.
public struct Installation: Equatable, Sendable {
    public let bundle: URL
    /// The Developer ID team that signed the running app; updates must be
    /// signed by the same team.
    public let team: String
    /// The profile folder whose downloads this installation stages, so
    /// cleaning up never removes another profile's.
    public let owner: String?

    public init(bundle: URL, team: String, owner: String? = nil) {
        self.bundle = bundle
        self.team = team
        self.owner = owner
    }

    /// The running app, when it can update itself. Debug builds, unsigned or
    /// ad-hoc signed apps, and apps run from a disk image can't. An installed
    /// app that is damaged can still be replaced: only the update must verify.
    public static func detect(bundle: URL = Bundle.main.bundleURL, owner: String? = nil) throws -> Installation {
        guard !Release.isDebugBuild else { throw UpdateError.unavailable("Debug builds don't update themselves.") }
        guard ReleaseVersion(Release.version) != nil else { throw UpdateError.notARelease }
        let bundle = bundle.standardizedFileURL
        guard bundle.pathExtension == "app" else {
            throw UpdateError.unavailable("Automatic updates require an installed \(Release.appName).app.")
        }
        if bundle.path.hasPrefix("/Volumes/") || bundle.pathComponents.contains("AppTranslocation") {
            throw UpdateError.unavailable("Move \(Release.appName).app to Applications and reopen it before updating.")
        }
        guard let team = CodeSignature.teamIdentifier(of: bundle) else {
            throw UpdateError.unavailable("Automatic updates require a Developer ID signed app.")
        }
        guard canReplace(bundle) else {
            throw UpdateError.unavailable(
                "\(Release.appName) can't update itself because this account can't change \(bundle.path). "
                    + "Ask an administrator to install the update, or keep \(Release.appName).app in a folder you own.")
        }
        return Installation(bundle: bundle, team: team, owner: owner)
    }

    /// Whether this process may move `bundle` aside and put another in its
    /// place: the swap renames the bundle within its folder and stages the
    /// update beside it, so both must be writable.
    static func canReplace(_ bundle: URL) -> Bool {
        access(bundle.deletingLastPathComponent().path, W_OK) == 0 && access(bundle.path, W_OK) == 0
    }

    var directory: URL { bundle.deletingLastPathComponent() }
    static let stagingPrefix = ".tab-update-"
    /// Downloads, staging and mount folders are the owner's alone.
    static let privateFolderPermissions = 0o700

    /// Creates `url` readable and writable by this user only.
    static func makePrivateFolder(_ url: URL, intermediates: Bool) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: intermediates, attributes: [.posixPermissions: privateFolderPermissions])
    }
    /// How long another profile's staged download is kept when nothing
    /// claims it anymore.
    static let abandonedStagingAge: TimeInterval = 14 * 24 * 60 * 60

    /// Unpacks a verified download next to the installed app and checks the
    /// app inside: same team, same bundle identifier, the expected version.
    public func prepare(archive: URL, manifest: UpdateManifest) throws -> PreparedUpdate {
        let lock = try replacementLock()
        defer { lock.unlock() }
        try UpdateDownloader.verify(archive, sha256: manifest.sha256, size: manifest.size)
        if archive.pathExtension.lowercased() == "dmg" {
            guard CodeSignature.isValid(archive, requirement: CodeSignature.developerID(team: team), nested: false) else {
                throw UpdateError.invalidBundle("The update disk image isn't signed by the same developer as this app.")
            }
        }
        let staging = directory.appendingPathComponent(Self.stagingPrefix + UUID().uuidString, isDirectory: true)
        do {
            try Self.makePrivateFolder(staging, intermediates: false)
        } catch {
            throw UpdateError.install("Can't write next to \(bundle.lastPathComponent): \(error.localizedDescription)")
        }
        do {
            StagingStamp(profile: owner, created: Date()).save(in: staging)
            let candidate = staging.appendingPathComponent(bundle.lastPathComponent, isDirectory: true)
            try Self.extract(archive, appName: bundle.lastPathComponent, to: candidate)
            var verified = manifest
            verified.protocolVersions = try verifyApp(candidate, version: manifest.version).protocolVersions
            return PreparedUpdate(manifest: verified, installation: self, staging: staging)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    /// Extracts the app from a `.zip` with `ditto`, or copies it out of a
    /// mounted `.dmg`. The app appears at `candidate` only once complete, so
    /// an interrupted extraction never leaves something that looks staged.
    static func extract(_ archive: URL, appName: String, to candidate: URL) throws {
        let unpacked = candidate.deletingLastPathComponent().appendingPathComponent("unpacked", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: unpacked) }
        if archive.pathExtension.lowercased() == "dmg" {
            let mount = FileManager.default.temporaryDirectory.appendingPathComponent("tab-update-\(UUID().uuidString)")
            try makePrivateFolder(mount, intermediates: true)
            defer { try? FileManager.default.removeItem(at: mount) }
            try DiskImage.attach(archive, at: mount)
            defer { DiskImage.detach(mount) }
            try run("/usr/bin/ditto", [mount.appendingPathComponent(appName).path, unpacked.appendingPathComponent(appName).path])
        } else {
            try run("/usr/bin/ditto", ["-x", "-k", archive.path, unpacked.path])
        }
        let found = unpacked.appendingPathComponent(appName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: found.path) else {
            throw UpdateError.invalidBundle("The update doesn't contain \(appName).")
        }
        try FileManager.default.moveItem(at: found, to: candidate)
    }

    /// Checks an app's signature, identifier, version and executables, and
    /// returns the release its bundled client and server describe.
    @discardableResult
    func verifyApp(_ app: URL, version: String) throws -> BuildInfo {
        let requirement = CodeSignature.developerID(team: team) + " and identifier \"\(Release.bundleIdentifier)\""
        guard CodeSignature.isValid(app, requirement: requirement) else {
            throw UpdateError.invalidBundle("The update isn't signed and notarized by the same developer as this app.")
        }
        for name in [try DesktopExecutable.name(in: app), Executable.cli, Executable.server] {
            try Self.run("/usr/bin/lipo", [app.appendingPathComponent("Contents/MacOS/" + name).path, "-verify_arch", "arm64"])
        }
        try Self.checkContents(app, version: version)
        return try BundledBuild.check(in: app.appendingPathComponent("Contents/MacOS"), version: version)
    }

    /// The parts of a bundle the signature doesn't vouch for by itself.
    static func checkContents(_ app: URL, version: String) throws {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] else {
            throw UpdateError.invalidBundle("The update has no Info.plist.")
        }
        guard info["CFBundleIdentifier"] as? String == Release.bundleIdentifier else {
            throw UpdateError.invalidBundle("The update has an unexpected bundle identifier.")
        }
        guard Release.version(ofBundle: info) == version else {
            throw UpdateError.invalidBundle("The update's version doesn't match the update feed.")
        }
        let appExecutable = try DesktopExecutable.name(in: app)
        let executables = app.appendingPathComponent("Contents/MacOS")
        for name in [appExecutable, Executable.server, Executable.cli]
            where !Executable.isExecutableFile(executables.appendingPathComponent(name))
        {
            throw UpdateError.invalidBundle("The update is missing \(name).")
        }
    }

    /// Whether the bundle at the installed path is still this app, so an
    /// install never swaps out something else put there meanwhile.
    func checkInstalledApp() throws {
        // A link put in the app's place could point the swap at anything.
        var status = stat()
        guard lstat(bundle.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else {
            throw UpdateError.install("\(bundle.path) is no longer \(Release.appName). Check for updates again.")
        }
        let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
        guard info?["CFBundleIdentifier"] as? String == Release.bundleIdentifier else {
            throw UpdateError.install("\(bundle.path) is no longer \(Release.appName). Check for updates again.")
        }
    }

    func replacementLock() throws -> FileLock {
        do {
            return try FileLock.tryLock(directory.appendingPathComponent(".tab-bundle-update.lock"))
        } catch FileLock.Failure.held {
            throw UpdateError.install("Another \(Release.appName) is updating this app right now. Try again in a moment.")
        }
    }

    /// Whether `url` is one of this installation's staging folders.
    func owns(_ url: URL) -> Bool {
        var info = stat()
        return url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path
            && url.lastPathComponent.hasPrefix(Self.stagingPrefix)
            && lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// Removes old bundles kept for servers that have since exited, and
    /// downloads no pending update claims, except `keeping`. Another
    /// profile's download stays while its profile exists, for two weeks.
    public func cleanUp(keeping: URL? = nil, now: Date = Date()) {
        guard let lock = try? replacementLock() else { return }
        defer { lock.unlock() }
        guard let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])
        else { return }
        for entry in entries where owns(entry) && entry.standardizedFileURL != keeping?.standardizedFileURL {
            // A crash after the atomic exchange can leave the old running
            // bundle at the candidate path instead of previous.app.
            if RunningProcesses.anyRunning(inside: entry) { continue }
            if isAbandoned(entry, now: now) { try? FileManager.default.removeItem(at: entry) }
        }
    }

    private func isAbandoned(_ staging: URL, now: Date) -> Bool {
        let candidate = staging.appendingPathComponent(bundle.lastPathComponent)
        // Only an old bundle or a partial extraction: nothing to install.
        guard FileManager.default.fileExists(atPath: candidate.path) else { return true }
        let stamp = StagingStamp.load(from: staging)
        if let owner, stamp?.profile == owner { return true }
        if let profile = stamp?.profile, !FileManager.default.fileExists(atPath: profile) { return true }
        let created = stamp?.created ?? (try? staging.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? now
        return now.timeIntervalSince(created) >= Self.abandonedStagingAge
    }

    @discardableResult
    static func run(_ program: String, _ arguments: [String], timeout: TimeInterval = 120) throws -> String {
        do {
            let output = try BoundedProcess.run(
                program: program, arguments: arguments, environment: ProcessInfo.processInfo.environment,
                directory: "/", timeout: timeout, limit: 1_048_576)
            return String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch BoundedProcess.Failure.timedOut {
            throw UpdateError.install("\((program as NSString).lastPathComponent) timed out. Try the update again.")
        } catch BoundedProcess.Failure.exited(let reason), BoundedProcess.Failure.io(let reason) {
            throw UpdateError.install("\((program as NSString).lastPathComponent) failed: \(reason)")
        } catch {
            throw UpdateError.install("\((program as NSString).lastPathComponent) failed: \(String(describing: error))")
        }
    }
}

/// `.owner` in a staging folder: which profile downloaded it, and when.
struct StagingStamp: Codable, Equatable {
    static let name = ".owner"
    var profile: String?
    var created: Date

    func save(in staging: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? AtomicFile.write(data, to: staging.appendingPathComponent(Self.name))
    }

    static func load(from staging: URL) -> StagingStamp? {
        guard let data = try? Data(contentsOf: staging.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(StagingStamp.self, from: data)
    }
}

/// Mounts release disk images read-only and out of sight.
enum DiskImage {
    static func attach(_ image: URL, at mount: URL) throws {
        do {
            try Installation.run("/usr/sbin/diskutil", ["image", "attach", "--readOnly", "--nobrowse", "--mountPoint", mount.path, image.path])
        } catch {
            // `hdiutil` is deprecated but still mounts where `diskutil image` can't.
            try Installation.run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image.path])
        }
    }

    static func detach(_ mount: URL) {
        if (try? Installation.run("/usr/sbin/diskutil", ["eject", "force", mount.path])) == nil {
            _ = try? Installation.run("/usr/bin/hdiutil", ["detach", "-force", mount.path])
        }
    }
}

/// A downloaded and verified release waiting in a staging folder next to
/// the installed app.
public struct PreparedUpdate: Equatable, Sendable {
    static let previousName = "previous.app"
    public let manifest: UpdateManifest
    public let installation: Installation
    public let staging: URL

    public var version: String { manifest.version }
    var candidate: URL { staging.appendingPathComponent(installation.bundle.lastPathComponent, isDirectory: true) }
    var backup: URL { staging.appendingPathComponent(Self.previousName, isDirectory: true) }

    /// Checks the staged app again right before installing it.
    func validate() throws {
        guard installation.owns(staging) else { throw UpdateError.install("The staged update moved. Check for updates again.") }
        let build = try installation.verifyApp(candidate, version: version)
        guard build.protocolVersions == manifest.protocolVersions else {
            throw UpdateError.invalidBundle("The staged update metadata changed. Check for updates again.")
        }
        try installation.checkInstalledApp()
    }

    /// How the app starts again once an update replaced it.
    public enum Relaunch: Equatable, Sendable {
        /// In front, as after the person clicked Restart.
        case open
        /// As it was before, without taking focus from another app.
        case quietly(RelaunchPresentation)
        /// Not at all: the app was quitting anyway.
        case none
    }

    /// Swaps the staged app in, keeping the old one in the staging folder
    /// until its server exits. On failure the installed app is left as it was.
    public func install() throws {
        let lock = try installation.replacementLock()
        defer { lock.unlock() }
        try validate()
        try BundleReplacement.replace(current: installation.bundle, next: candidate, backup: backup)
    }

    /// Removes the download unless an old bundle waits there for its server.
    public func discard() {
        guard let lock = try? installation.replacementLock() else { return }
        defer { lock.unlock() }
        guard installation.owns(staging), !FileManager.default.fileExists(atPath: backup.path),
              !RunningProcesses.anyRunning(inside: staging) else { return }
        try? FileManager.default.removeItem(at: staging)
    }
}

/// Starts the app again once this process has exited.
///
/// A helper in its own session waits on a pipe this process holds open:
/// the pipe closes only when the process is gone, however it ends, so no
/// process ID is polled that could be reused. It is started only once
/// quitting is certain.
enum RelaunchHelper {
    /// The `open` options that bring the app back as `relaunch` says.
    static func openOptions(_ relaunch: PreparedUpdate.Relaunch) -> [String]? {
        switch relaunch {
        case .open, .quietly(.active): return []
        case .quietly(.background): return ["-g"]
        case .quietly(.hidden): return ["-g", "-j"]
        case .none: return nil
        }
    }

    /// Write ends of helpers' pipes, held until this process exits.
    nonisolated(unsafe) private static var held: [Int32] = []
    private static let lock = NSLock()

    /// Schedules `bundle` to open once this process exits. Returns the pipe's
    /// write end, which closing also starts it, for tests.
    @discardableResult
    static func schedule(_ bundle: URL, _ relaunch: PreparedUpdate.Relaunch, after pid: pid_t = getpid(),
                         opener: String = "/usr/bin/open") throws -> Int32? {
        guard let options = openOptions(relaunch) else { return nil }
        var pipe: [Int32] = [0, 0]
        guard Darwin.pipe(&pipe) == 0 else { throw relaunchError(errno) }
        // Programs this process starts later must not keep the pipe open.
        _ = fcntl(pipe[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(pipe[1], F_SETFD, FD_CLOEXEC)
        // Waits for the pipe to close, then briefly for the process to be gone.
        let script = """
        /bin/cat > /dev/null
        i=0
        while /bin/kill -0 "$1" 2>/dev/null && [ "$i" -lt 100 ]; do /bin/sleep 0.1; i=$((i + 1)); done
        shift
        exec "$@"
        """
        let arguments = ["/bin/sh", "-c", script, "tab-relaunch", String(pid), opener] + options + ["-a", bundle.path]
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, pipe[0], 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Signals the app ignores or blocks must not carry over to the helper.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGHUP, SIGINT, SIGPIPE, SIGTERM, SIGCHLD] { sigaddset(&defaults, signal) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                        | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        let argv = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var child: pid_t = 0
        let result = posix_spawn(&child, "/bin/sh", &actions, &attributes, argv, environ)
        close(pipe[0])
        guard result == 0 else {
            close(pipe[1])
            throw relaunchError(result)
        }
        lock.withLock { held.append(pipe[1]) }
        return pipe[1]
    }

    /// Starts a helper scheduled by `schedule` now, for tests.
    static func release(_ descriptor: Int32) {
        lock.withLock { held.removeAll { $0 == descriptor } }
        close(descriptor)
    }

    private static func relaunchError(_ code: Int32) -> UpdateError {
        UpdateError.install("Could not schedule the relaunch: \(String(cString: strerror(code)))")
    }
}

/// Exchanges app bundles atomically, with a rollback at every subsequent step.
public enum BundleReplacement {
    /// Exchanges `current` and `next`, keeps the old bundle at `backup`, then
    /// runs `then`. The installed path remains present even if the process exits.
    public static func replace(current: URL, next: URL, backup: URL, then: () throws -> Void = {}) throws {
        try exchange(current, next)
        do {
            try move(next, to: backup, failure: "Could not keep the previous app")
        } catch {
            do {
                try exchange(current, next)
            } catch {
                throw UpdateError.install("Could not restore the previous app. It is at \(next.path).")
            }
            throw error
        }
        do {
            try then()
        } catch {
            do {
                try exchange(current, backup)
                try move(backup, to: next, failure: "Could not restore the staged update")
            } catch {
                throw UpdateError.install("Could not finish rolling back the update. Check \(current.path) and \(backup.path).")
            }
            throw error
        }
    }

    private static func exchange(_ first: URL, _ second: URL) throws {
        guard renamex_np(first.path, second.path, UInt32(RENAME_SWAP)) == 0 else {
            throw UpdateError.install("Could not exchange the app bundles: \(String(cString: strerror(errno)))")
        }
    }

    private static func move(_ source: URL, to destination: URL, failure: String) throws {
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw UpdateError.install("\(failure): \(String(cString: strerror(errno)))")
        }
    }
}

/// Code signature checks through the Security framework.
enum CodeSignature {
    /// Code signed with `team`'s Developer ID certificate, and notarized by
    /// Apple when `notarized`: what releases are, and what development
    /// certificates aren't. Bundles inside a notarized archive carry no
    /// ticket of their own, so they are checked without it.
    static func developerID(team: String, notarized: Bool = true) -> String {
        "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and certificate leaf[subject.OU] = \"\(team)\"" + (notarized ? " and notarized" : "")
    }

    /// The team identifier of a signed app; `nil` when unsigned or ad hoc.
    static func teamIdentifier(of bundle: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let info = information as? [String: Any],
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              team.count == 10, team.allSatisfy({ ($0.isUppercase || $0.isNumber) && $0.isASCII })
        else { return nil }
        return team
    }

    /// Whether `text` is a requirement the Security framework accepts.
    static func compiles(_ text: String) -> Bool {
        var requirement: SecRequirement?
        return SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess
    }

    /// Whether every piece of `bundle`'s code is intact and meets `requirement`.
    static func isValid(_ bundle: URL, requirement text: String, nested: Bool = true) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement
        else { return false }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | (nested ? kSecCSCheckAllArchitectures | kSecCSCheckNestedCode : 0))
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }
}

/// Which processes run executables from a folder, such as a server still
/// running from the bundle an update replaced.
enum RunningProcesses {
    static func anyRunning(inside folder: URL) -> Bool {
        guard let resolved = realpath(folder.path, nil) else { return false }
        defer { free(resolved) }
        let prefix = String(cString: resolved) + "/"
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return true }
        var pids = [pid_t](repeating: 0, count: Int(count) * 2)
        let filled = pids.withUnsafeMutableBytes { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count))
        }
        guard filled > 0 else { return true }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for pid in pids.prefix(Int(filled)) where pid > 0 {
            let length = proc_pidpath(pid, &path, UInt32(path.count))
            guard length > 0 else { continue }
            let executable = String(decoding: path.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if executable.hasPrefix(prefix) { return true }
        }
        return false
    }
}
