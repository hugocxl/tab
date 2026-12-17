import CryptoKit
import Darwin
import Foundation
import TabCore

/// What a managed install left, written once the install is complete, so an agent whose
/// receipt reads back is ready to run.
struct AcpRegistryReceipt: Codable, Equatable, Sendable {
    var agentId: String
    var agentVersion: String
    var distribution: AcpRegistryDistributionKind
    var executablePath: String
    var arguments: [String]
    var environment: [String: String]
    /// The SHA-256 of the archive a binary came in.
    var archiveSHA256: String?
    /// An npx or uvx package's exact spec, its manager and where its commands are.
    var packageSpec: String?
    var managerPath: String?
    var binDirectory: String?
    var packageRoot: String?
    var packageVersion: String?
    var installedAt: Date
}

/// Installs, inspects and removes registry agents under a folder of Tab's, one folder per
/// agent. A binary is downloaded, checked against its SHA-256 and unpacked with nothing let
/// out of its folder; an npx or uvx package is installed at its pinned version with its own
/// manager into a prefix of its own. Installs of one agent wait on each other, across
/// processes too, with a lock file.
final class AcpRegistryInstaller: @unchecked Sendable {
    typealias Download = @Sendable (_ url: URL, _ destination: URL, _ limit: Int64) async throws -> Void
    typealias Run = @Sendable (_ executable: String, _ arguments: [String], _ directory: String,
                               _ environment: [String: String]) throws -> ProcessOutput

    struct Failure: LocalizedError, Equatable {
        var message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    /// The largest archive Tab downloads.
    static let maxArchiveBytes: Int64 = 1024 * 1024 * 1024
    static let receiptName = "receipt.json"
    static let unpackPrefix = ".unpack-"
    /// How long an install lock is honored before it counts as left by a crash.
    static let staleLock: TimeInterval = 5 * 60
    static let installTimeout: TimeInterval = 20 * 60

    let root: URL
    private let download: Download
    private let run: Run
    private let environment: [String: String]
    private let platform: String
    /// How many times, 100 ms apart, an install waits for another install of the agent.
    var lockRetries = 300

    init(root: URL, environment: [String: String] = ProcessInfo.processInfo.environment,
         platform: String = AcpRegistry.platform, download: Download? = nil, run: Run? = nil) {
        self.root = root
        self.environment = environment
        self.platform = platform
        self.download = download ?? AcpRegistryInstaller.downloadOverHTTPS
        self.run = run ?? { executable, arguments, directory, environment in
            try ProcessRunner.run(executable, arguments, directory: directory, environment: environment,
                                  timeout: AcpRegistryInstaller.installTimeout)
        }
    }

    // MARK: Folders

    func agentDirectory(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    private func receiptURL(_ id: String) -> URL { agentDirectory(id).appendingPathComponent(Self.receiptName) }
    private func lockURL(_ id: String) -> URL { root.appendingPathComponent(".\(id).lock") }

    /// Removes unpack folders an install left when Tab quit or crashed during it, and stale locks.
    func cleanupLeftovers() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        for name in names {
            let url = root.appendingPathComponent(name)
            if name.hasPrefix(Self.unpackPrefix) {
                try? fm.removeItem(at: url)
            } else if name.hasSuffix(".lock"), let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                      Date().timeIntervalSince(modified) > Self.staleLock {
                try? fm.removeItem(at: url)
            }
        }
    }

    // MARK: Inspect and uninstall

    /// The agent's receipt, when its install is complete and its command still runs.
    func inspect(_ id: String) -> AcpRegistryReceipt? {
        guard AcpRegistry.isValidID(id), let data = try? Data(contentsOf: receiptURL(id)),
              let receipt = try? Self.decoder.decode(AcpRegistryReceipt.self, from: data),
              receipt.agentId == id, FileManager.default.isExecutableFile(atPath: receipt.executablePath),
              receipt.executablePath.hasPrefix(agentDirectory(id).path + "/") else { return nil }
        return receipt
    }

    /// Whether the installed agent is the registry's current version.
    func isCurrent(_ agent: AcpRegistryAgent) -> Bool { inspect(agent.id)?.agentVersion == agent.version }

    func uninstall(_ id: String) async throws {
        guard AcpRegistry.isValidID(id) else { throw Failure("That isn't an ACP registry agent ID.") }
        try await withLock(id) {
            let directory = self.agentDirectory(id)
            guard FileManager.default.fileExists(atPath: directory.path) else { return }
            // The receipt goes first, so a removal cut short never reads as installed.
            try? FileManager.default.removeItem(at: self.receiptURL(id))
            try FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: Install

    /// Installs `agent`, by `kind` or the first way it installs on this Mac.
    @discardableResult
    func install(_ agent: AcpRegistryAgent, kind: AcpRegistryDistributionKind? = nil) async throws -> AcpRegistryReceipt {
        guard AcpRegistry.isValidID(agent.id), AcpRegistry.isValidVersion(agent.version) else {
            throw Failure("The ACP registry entry for \(agent.name) isn't valid.")
        }
        let available = AcpRegistry.distributions(agent, platform: platform)
        if (kind ?? available.first ?? .binary) == .binary, let target = agent.binary[platform], target.sha256 == nil {
            throw Self.unchecked(agent)
        }
        guard let kind = kind ?? available.first else {
            throw Failure("\(agent.name) has no build for Apple silicon Macs in the ACP registry.")
        }
        guard available.contains(kind) else { throw Failure("\(agent.name) isn't offered as \(kind.rawValue) for this Mac.") }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return try await withLock(agent.id) {
            if kind == .binary { return try await self.installBinary(agent) }
            return try self.installPackage(agent, kind: kind)
        }
    }

    static func unchecked(_ agent: AcpRegistryAgent) -> Failure {
        Failure("The ACP registry gives no SHA-256 for \(agent.name)'s download, so Tab can't check it and won't install it.")
    }

    private func installBinary(_ agent: AcpRegistryAgent) async throws -> AcpRegistryReceipt {
        guard let target = agent.binary[platform] else { throw Failure("\(agent.name) has no build for this Mac.") }
        guard let expected = target.sha256 else { throw Self.unchecked(agent) }
        guard let segments = AcpRegistry.commandSegments(target.cmd) else {
            throw Failure("The ACP registry names a command for \(agent.name) outside its folder.")
        }
        let fm = FileManager.default
        let unpack = root.appendingPathComponent(Self.unpackPrefix + UUID().uuidString.lowercased(), isDirectory: true)
        try fm.createDirectory(at: unpack, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: unpack) }
        let kind = Self.archiveKind(target.archive)
        let archive = unpack.appendingPathComponent("agent" + kind.suffix)
        try await download(target.archive, archive, Self.maxArchiveBytes)
        let size = ((try? fm.attributesOfItem(atPath: archive.path))?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0, size <= Self.maxArchiveBytes else { throw Failure("The download of \(agent.name) is empty or too large.") }
        let digest = try Self.sha256(of: archive)
        guard expected == digest else {
            throw Failure("The download of \(agent.name) doesn't match its SHA-256 in the ACP registry, so it wasn't installed.")
        }
        let payload = unpack.appendingPathComponent("payload", isDirectory: true)
        try fm.createDirectory(at: payload, withIntermediateDirectories: true)
        if kind == .raw {
            let command = segments.reduce(payload) { $0.appendingPathComponent($1) }
            try fm.createDirectory(at: command.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: archive, to: command)
        } else {
            try unpackArchive(archive, into: payload, name: agent.name)
        }
        try Self.checkContained(payload)
        let command = segments.reduce(payload) { $0.appendingPathComponent($1) }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: command.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw Failure("\(agent.name)'s download has no \(target.cmd).")
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.resolvingSymlinksInPath().path)
        let final = agentDirectory(agent.id).appendingPathComponent("\(agent.version)-binary", isDirectory: true)
        try replace(final, with: payload)
        let executable = segments.reduce(final) { $0.appendingPathComponent($1) }
        let receipt = AcpRegistryReceipt(agentId: agent.id, agentVersion: agent.version, distribution: .binary,
                                         executablePath: executable.path, arguments: target.args, environment: target.env,
                                         archiveSHA256: digest, installedAt: Date())
        try writeReceipt(receipt, keeping: final)
        return receipt
    }

    private func unpackArchive(_ archive: URL, into payload: URL, name: String) throws {
        // bsdtar reads gzip, bzip2 and zip archives alike; every entry is checked before any is written.
        let listing = try run("/usr/bin/tar", ["-tf", archive.path], payload.path, environment)
        guard listing.succeeded, Self.entriesStayInside(listing.stdoutText) else {
            throw Failure("\(name)'s archive has entries outside its folder, so it wasn't installed.")
        }
        let extract = try run("/usr/bin/tar", ["-xf", archive.path, "-C", payload.path], payload.path, environment)
        guard extract.succeeded else { throw Failure("\(name)'s archive couldn't be unpacked.") }
    }

    private func installPackage(_ agent: AcpRegistryAgent, kind: AcpRegistryDistributionKind) throws -> AcpRegistryReceipt {
        guard let package = kind == .npx ? agent.npx : agent.uvx else { throw Failure("\(agent.name) isn't offered as \(kind.rawValue).") }
        let managerName = kind == .npx ? "npm" : "uv"
        guard let manager = Self.locate(managerName, environment: environment) else {
            throw Failure("Installing \(agent.name) needs \(managerName), which isn't on this Mac's PATH.")
        }
        let fm = FileManager.default
        // A package manager writes absolute paths into what it installs, so it installs in place.
        let final = agentDirectory(agent.id).appendingPathComponent("\(agent.version)-\(kind.rawValue)", isDirectory: true)
        try? fm.removeItem(at: final)
        try fm.createDirectory(at: final, withIntermediateDirectories: true)
        var succeeded = false
        defer { if !succeeded { try? fm.removeItem(at: final) } }
        var environment = environment
        let binDirectory: URL
        let packageRoot: URL?
        let output: ProcessOutput
        if kind == .npx {
            binDirectory = final.appendingPathComponent("node_modules/.bin", isDirectory: true)
            packageRoot = final.appendingPathComponent("node_modules/\(package.name)", isDirectory: true)
            output = try run(manager, ["install", "--prefix", final.path, "--no-audit", "--no-fund", "--no-save",
                                       "--omit=dev", "\(package.name)@\(package.version)"], final.path, environment)
        } else {
            binDirectory = final.appendingPathComponent("bin", isDirectory: true)
            packageRoot = nil
            environment["UV_TOOL_DIR"] = final.appendingPathComponent("tools").path
            environment["UV_TOOL_BIN_DIR"] = binDirectory.path
            environment["UV_NO_MODIFY_PATH"] = "1"
            output = try run(manager, ["tool", "install", "--force", "\(package.name)==\(package.version)"], final.path, environment)
        }
        guard output.succeeded else {
            let detail = String(output.stderrText.trimmingCharacters(in: .whitespacesAndNewlines).suffix(1000))
            throw Failure("\(managerName) couldn't install \(agent.name)." + (detail.isEmpty ? "" : " \(detail)"))
        }
        var installedVersion: String?
        var command: String?
        if let packageRoot {
            guard let manifest = Self.npmManifest(packageRoot.appendingPathComponent("package.json")) else {
                throw Failure("npm installed \(agent.name) without its package manifest.")
            }
            guard manifest.version == package.version else {
                throw Failure("npm installed \(agent.name) \(manifest.version), not the pinned \(package.version).")
            }
            installedVersion = manifest.version
            command = Self.packageCommand(manifest.bin, package: package.name, agentID: agent.id)
        } else {
            installedVersion = package.version
            let names = (try? fm.contentsOfDirectory(atPath: binDirectory.path)) ?? []
            command = Self.commandCandidates(package: package.name, agentID: agent.id).first(where: names.contains)
                ?? (names.count == 1 ? names[0] : nil)
        }
        guard let command, Self.isCommandName(command) else { throw Failure("\(agent.name)'s package has no command Tab can run.") }
        let executable = binDirectory.appendingPathComponent(command)
        guard fm.isExecutableFile(atPath: executable.path) else { throw Failure("\(agent.name)'s command \(command) wasn't installed.") }
        let receipt = AcpRegistryReceipt(agentId: agent.id, agentVersion: agent.version, distribution: kind,
                                         executablePath: executable.path, arguments: package.args, environment: package.env,
                                         packageSpec: package.spec, managerPath: manager, binDirectory: binDirectory.path,
                                         packageRoot: packageRoot?.path, packageVersion: installedVersion, installedAt: Date())
        try writeReceipt(receipt, keeping: final)
        succeeded = true
        return receipt
    }

    // MARK: Receipts and folders

    /// Moves `payload` into place as `final`, replacing an install of the same version.
    private func replace(_ final: URL, with payload: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: final.path) {
            try? fm.removeItem(at: receiptURL(final.deletingLastPathComponent().lastPathComponent))
            try fm.removeItem(at: final)
        }
        try fm.moveItem(at: payload, to: final)
    }

    /// Writes the receipt in one step, then removes other versions' folders.
    private func writeReceipt(_ receipt: AcpRegistryReceipt, keeping final: URL) throws {
        let data = try Self.encoder.encode(receipt)
        try data.write(to: receiptURL(receipt.agentId), options: .atomic)
        let directory = agentDirectory(receipt.agentId)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where name != Self.receiptName && name != final.lastPathComponent {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    // MARK: Locks

    /// Runs `body` holding the agent's install lock: an exclusive file, retried while another
    /// install holds it, and taken over once it is older than `staleLock`.
    private func withLock<T>(_ id: String, _ body: () async throws -> T) async throws -> T {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = lockURL(id)
        var attempts = 0
        while true {
            let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
            if fd >= 0 {
                let pid = "\(getpid())\n"
                _ = pid.withCString { write(fd, $0, strlen($0)) }
                close(fd)
                break
            }
            guard errno == EEXIST else { throw Failure("Tab couldn't lock the install of \(id).") }
            if let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
               Date().timeIntervalSince(modified) > Self.staleLock {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            attempts += 1
            guard attempts <= lockRetries else { throw Failure("Another install of \(id) is still running.") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        defer { try? FileManager.default.removeItem(at: url) }
        return try await body()
    }

    // MARK: Helpers

    enum ArchiveKind: Equatable {
        case raw, tarGz, tarBz2, zip
        var suffix: String {
            switch self {
            case .raw: ".bin"
            case .tarGz: ".tar.gz"
            case .tarBz2: ".tar.bz2"
            case .zip: ".zip"
            }
        }
    }

    static func archiveKind(_ url: URL) -> ArchiveKind {
        let path = url.path.lowercased()
        if path.hasSuffix(".tar.gz") || path.hasSuffix(".tgz") { return .tarGz }
        if path.hasSuffix(".tar.bz2") || path.hasSuffix(".tbz2") { return .tarBz2 }
        if path.hasSuffix(".zip") { return .zip }
        return .raw
    }

    /// Whether every entry of an archive listing stays inside the folder it unpacks to.
    static func entriesStayInside(_ listing: String) -> Bool {
        listing.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .allSatisfy { $0 == "./" || $0 == "." || AcpRegistry.commandSegments($0) != nil }
    }

    /// Throws when anything unpacked under `folder` is a symbolic link leading out of it.
    static func checkContained(_ folder: URL) throws {
        let fm = FileManager.default
        let base = folder.resolvingSymlinksInPath().standardizedFileURL.path
        guard let enumerator = fm.enumerator(atPath: folder.path) else { return }
        for case let relative as String in enumerator {
            let url = folder.appendingPathComponent(relative)
            guard let type = (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType,
                  type == .typeSymbolicLink else { continue }
            let destination = try fm.destinationOfSymbolicLink(atPath: url.path)
            let target = destination.hasPrefix("/") ? URL(fileURLWithPath: destination)
                : url.deletingLastPathComponent().appendingPathComponent(destination)
            let resolved = target.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolved == base || resolved.hasPrefix(base + "/") else {
                throw Failure("The archive has a link leading outside its folder, so it wasn't installed.")
            }
        }
    }

    /// The file's SHA-256 as lowercase hex, read a megabyte at a time.
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func isCommandName(_ name: String) -> Bool {
        name.utf8.count <= 128 && name.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]*$", options: .regularExpression) != nil
    }

    /// Names a package's command may have, most likely first.
    static func commandCandidates(package: String, agentID: String) -> [String] {
        let unscoped = package.split(separator: "/").last.map(String.init) ?? package
        var names = [unscoped, agentID]
        for suffix in ["-acp", "_acp"] where unscoped.hasSuffix(suffix) { names.append(String(unscoped.dropLast(suffix.count))) }
        return names.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }

    /// The command an npm package's `bin` names: its only one, or the one named for the package.
    static func packageCommand(_ bin: Any?, package: String, agentID: String) -> String? {
        let unscoped = package.split(separator: "/").last.map(String.init) ?? package
        if bin is String { return unscoped }
        guard let map = bin as? [String: Any], !map.isEmpty else { return nil }
        let names = map.keys.filter(isCommandName).sorted()
        if names.count == 1 { return names[0] }
        return commandCandidates(package: package, agentID: agentID).first(where: names.contains)
            ?? names.first { $0.contains("acp") }
    }

    static func npmManifest(_ url: URL) -> (version: String, bin: Any?)? {
        guard let data = try? Data(contentsOf: url), data.count <= 1024 * 1024,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let version = json["version"] as? String else { return nil }
        return (version, json["bin"])
    }

    static func locate(_ name: String, environment: [String: String]) -> String? {
        let fm = FileManager.default
        let entries = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", NSHomeDirectory() + "/.local/bin", NSHomeDirectory() + "/.cargo/bin", "/usr/local/bin"]
        return entries.map { ($0 as NSString).appendingPathComponent(name) }.first(where: fm.isExecutableFile(atPath:))
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        return decoder
    }()

    /// Downloads `url` over HTTPS to `destination`, refusing more than `limit` bytes.
    static let downloadOverHTTPS: Download = { url, destination, limit in
        guard url.scheme == "https" else { throw Failure("Agents are downloaded only over HTTPS.") }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20 * 60)
        let (file, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw Failure("The agent's download failed.")
        }
        let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
        guard http.expectedContentLength <= limit, size <= limit else { throw Failure("The agent's download is larger than Tab installs.") }
        try FileManager.default.moveItem(at: file, to: destination)
    }
}
