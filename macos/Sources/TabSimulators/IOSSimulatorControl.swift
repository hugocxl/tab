import Foundation
import TabCore
import TabProtocol

/// One iOS, iPadOS, watchOS, tvOS or visionOS simulator on this Mac.
public struct IOSSimulator: Hashable, Sendable {
    public enum State: String, Sendable {
        case shutdown = "Shutdown"
        case booting = "Booting"
        case booted = "Booted"
        case shuttingDown = "Shutting Down"
        case unknown
    }

    public var udid: String
    public var name: String
    /// The OS it runs, such as "iOS 27.0".
    public var runtime: String
    public var state: State
    /// When it last ran, if ever.
    public var lastUsed: Date?

    public var isBooted: Bool { state == .booted }
}

/// Lists, boots and configures simulators with `xcrun simctl` and
/// `devicectl`, off the main thread.
public enum IOSSimulatorControl {
    /// The selected Xcode's Developer folder.
    public static func developerDirectory() throws -> String {
        if let path = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !path.isEmpty {
            guard let developer = canonicalDeveloperDirectory(path) else {
                throw IOSSimulatorError.unavailable("DEVELOPER_DIR must be the absolute path of an Xcode Developer folder")
            }
            return developer
        }
        let output = try runSync("/usr/bin/xcode-select", ["-p"], timeout: 10)
        let path = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
            throw IOSSimulatorError.unavailable("Xcode is not installed")
        }
        guard let developer = canonicalDeveloperDirectory(path) else {
            throw IOSSimulatorError.unavailable("Simulators need Xcode, not only the Command Line Tools")
        }
        return developer
    }

    /// `path` with its links resolved, when it is absolute and holds
    /// `usr/bin/simctl`; the frameworks Tab loads come from it.
    static func canonicalDeveloperDirectory(_ path: String) -> String? {
        guard path.hasPrefix("/"), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        let canonical = String(cString: resolved)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonical, isDirectory: &isDirectory), isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: canonical + "/usr/bin/simctl") else { return nil }
        return canonical
    }

    /// The available simulators, booted first, then the most recently used.
    public static func simulators() async throws -> [IOSSimulator] {
        let output = try await simctl(["list", "devices", "available", "--json"])
        return try parse(Data(output.utf8))
    }

    public static func boot(_ udid: String) async throws {
        do {
            _ = try await simctl(["boot", try SimulatorArguments.udid(udid)], timeout: slowToolTimeout)
        } catch IOSSimulatorError.unavailable(let message) where message.contains("current state: Booted") {
            return
        }
    }

    public static func shutdown(_ udid: String) async throws {
        _ = try await simctl(["shutdown", try SimulatorArguments.udid(udid)])
    }

    /// Whether the simulator shows its dark appearance.
    public static func isDark(_ udid: String) async throws -> Bool {
        try await simctl(["ui", try SimulatorArguments.udid(udid), "appearance"]).trimmingCharacters(in: .whitespacesAndNewlines) == "dark"
    }

    public static func setDark(_ udid: String, _ dark: Bool) async throws {
        _ = try await simctl(["ui", try SimulatorArguments.udid(udid), "appearance", dark ? "dark" : "light"])
    }

    public static func openURL(_ udid: String, _ url: String) async throws {
        _ = try await simctl(["openurl", try SimulatorArguments.udid(udid), try SimulatorArguments.url(url)])
    }

    /// The way the simulator is held; lying flat reads as the last upright
    /// orientation.
    public static func orientation(_ udid: String) async throws -> SimulatorOrientation {
        try parseOrientation(Data(try await devicectl(["device", "orientation", "get", "--device", try SimulatorArguments.udid(udid)]).utf8))
    }

    /// Turns the simulator, returning how it is held now.
    public static func setOrientation(_ udid: String, _ orientation: SimulatorOrientation) async throws -> SimulatorOrientation {
        let output = try await devicectl(["device", "orientation", "set", "--device", try SimulatorArguments.udid(udid), orientation.rawValue])
        return try parseOrientation(Data(output.utf8))
    }

    // MARK: Apps

    public static func launch(_ udid: String, _ app: String) async throws {
        _ = try await simctl(["launch", "--terminate-running-process", try SimulatorArguments.udid(udid),
                                     try SimulatorArguments.bundleID(app)])
    }

    public static func terminate(_ udid: String, _ app: String) async throws {
        do {
            _ = try await simctl(["terminate", try SimulatorArguments.udid(udid), try SimulatorArguments.bundleID(app)])
        } catch IOSSimulatorError.unavailable(let message) where message.contains("found nothing to terminate") {
            return
        }
    }

    public static func install(_ udid: String, _ path: String) async throws {
        _ = try await simctl(["install", try SimulatorArguments.udid(udid), try SimulatorArguments.path(path)], timeout: slowToolTimeout)
    }

    public static func uninstall(_ udid: String, _ app: String) async throws {
        _ = try await simctl(["uninstall", try SimulatorArguments.udid(udid), try SimulatorArguments.bundleID(app)])
    }

    /// The installed apps, user apps first.
    public static func apps(_ udid: String) async throws -> [SimulatorApp] {
        let output = try await simctl(["listapps", try SimulatorArguments.udid(udid)])
        return parseApps(Data(output.utf8))
    }

    static func parseApps(_ data: Data) -> [SimulatorApp] {
        guard let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return [] }
        let apps = list.map { id, value -> (SimulatorApp, Bool) in
            let info = value as? [String: Any] ?? [:]
            let name = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String
            return (SimulatorApp(id: id, name: name), info["ApplicationType"] as? String == "User")
        }
        return apps.sorted { a, b in
            if a.1 != b.1 { return a.1 }
            return a.0.id < b.0.id
        }.map(\.0)
    }

    /// Recent log lines, of one app when `options.app` names its bundle.
    public static func logs(_ udid: String, _ options: SimulatorLogOptions) async throws -> String {
        var arguments = ["spawn", try SimulatorArguments.udid(udid), "log", "show", "--style", "compact", "--last", "\(max(1, Int(options.seconds.rounded(.up))))s"]
        if let app = try options.app.map(SimulatorArguments.bundleID) {
            var predicate = "subsystem == \"\(app.predicateEscaped)\""
            if let executable = try? await executable(udid, app) {
                predicate += " OR process == \"\(executable.predicateEscaped)\""
            }
            arguments += ["--predicate", predicate]
        }
        // Logs can run long: their tail is what is kept, so all of it is read.
        let output = try await simctl(arguments, timeout: slowToolTimeout, outputLimit: 64 * 1024 * 1024)
        return lastLines(output, options.lines)
    }

    /// The executable an app's bundle runs.
    private static func executable(_ udid: String, _ app: String) async throws -> String? {
        let path = try await simctl(["get_app_container", try SimulatorArguments.udid(udid),
                                         try SimulatorArguments.bundleID(app), "app"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let info = NSDictionary(contentsOfFile: path + "/Info.plist")
        return info?["CFBundleExecutable"] as? String
    }

    static func lastLines(_ text: String, _ count: Int) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let kept = lines.suffix(count + (lines.last?.isEmpty == true ? 1 : 0))
        return kept.joined(separator: "\n")
    }

    public static func setLocation(_ udid: String, latitude: Double, longitude: Double) async throws {
        _ = try await simctl(["location", try SimulatorArguments.udid(udid), "set", "\(latitude),\(longitude)"])
    }

    public static func setPasteboard(_ udid: String, _ text: String) async throws {
        let udid = try SimulatorArguments.udid(udid)
        try await runBlocking {
            _ = try developerDirectory()
            // pbcopy reads stdin in the user's text encoding, which isn't always UTF-8.
            _ = try runSync("/usr/bin/xcrun", ["simctl", "pbcopy", udid], input: Data(text.utf8),
                            environment: ["__CF_USER_TEXT_ENCODING": "0x\(String(getuid(), radix: 16)):0x8000100:0x8000100",
                                          "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"])
        }
    }

    // MARK: Parsing

    private struct OrientationResult: Decodable {
        struct Result: Decodable {
            var deviceOrientationNonFlat: String?
            var deviceOrientation: String?
        }
        var result: Result
    }

    /// The orientation in `devicectl device orientation` JSON output.
    static func parseOrientation(_ data: Data) throws -> SimulatorOrientation {
        let result = try JSONDecoder().decode(OrientationResult.self, from: data).result
        let name = result.deviceOrientationNonFlat ?? result.deviceOrientation ?? ""
        return SimulatorOrientation(rawValue: name) ?? .portrait
    }

    private struct DeviceList: Decodable {
        var devices: [String: [Entry]]
    }

    private struct Entry: Decodable {
        var udid: String
        var name: String
        var state: String
        var isAvailable: Bool?
        var lastUsedAt: String?
    }

    /// The simulators in `simctl list devices --json` output.
    static func parse(_ data: Data) throws -> [IOSSimulator] {
        let list = try JSONDecoder().decode(DeviceList.self, from: data)
        let dates = ISO8601DateFormatter()
        let simulators = list.devices.flatMap { runtime, entries in
            entries.filter { $0.isAvailable ?? true }.map { entry in
                IOSSimulator(
                    udid: entry.udid, name: entry.name, runtime: runtimeName(runtime),
                    state: IOSSimulator.State(rawValue: entry.state) ?? .unknown,
                    lastUsed: entry.lastUsedAt.flatMap { dates.date(from: $0) }
                )
            }
        }
        return simulators.sorted { a, b in
            if a.isBooted != b.isBooted { return a.isBooted }
            if a.lastUsed != b.lastUsed { return (a.lastUsed ?? .distantPast) > (b.lastUsed ?? .distantPast) }
            if a.runtime != b.runtime { return a.runtime.compare(b.runtime, options: .numeric) == .orderedDescending }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// "com.apple.CoreSimulator.SimRuntime.iOS-27-0" reads "iOS 27.0".
    static func runtimeName(_ identifier: String) -> String {
        guard let range = identifier.range(of: "SimRuntime.") else { return identifier }
        let parts = identifier[range.upperBound...].split(separator: "-")
        guard let platform = parts.first else { return identifier }
        let version = parts.dropFirst().joined(separator: ".")
        return version.isEmpty ? String(platform) : "\(platform) \(version)"
    }

    // MARK: Running

    /// How long one `simctl` or `devicectl` call may take before it is killed. Booting
    /// and installing take longer than the rest.
    static let toolTimeout: TimeInterval = 60
    static let slowToolTimeout: TimeInterval = 300

    private static func simctl(_ arguments: [String], timeout: TimeInterval = toolTimeout,
                               outputLimit: Int = ProcessRunner.defaultOutputLimit) async throws -> String {
        // Off the cooperative pool: a tool that hangs must not take a thread every Swift
        // task in the process needs, and its deadline kills it rather than waiting forever.
        try await runBlocking {
            _ = try developerDirectory()
            return try runSync("/usr/bin/xcrun", ["simctl"] + arguments, timeout: timeout, outputLimit: outputLimit)
        }
    }

    /// Runs `devicectl` with JSON output on stdout, which Apple keeps stable.
    private static func devicectl(_ arguments: [String]) async throws -> String {
        try await runBlocking {
            _ = try developerDirectory()
            return try runSync("/usr/bin/xcrun", ["devicectl"] + arguments + ["--quiet", "--json-output", "-"])
        }
    }

    /// Runs a tool to completion within `timeout`, returning its output or throwing its
    /// error output. Blocks: call it off the main thread and off Swift's cooperative pool.
    private static func runSync(_ tool: String, _ arguments: [String], input: Data? = nil,
                                environment: [String: String] = [:], timeout: TimeInterval = toolTimeout,
                                outputLimit: Int = ProcessRunner.defaultOutputLimit) throws -> String {
        let output: ProcessOutput
        do {
            output = try ProcessRunner.run(tool, arguments,
                                           environment: ProcessInfo.processInfo.environment.merging(environment) { $1 },
                                           input: input, timeout: timeout, outputLimit: outputLimit)
        } catch let failure as ProcessFailure {
            Log.simulators.error("\(tool, privacy: .public) \(arguments.joined(separator: " "), privacy: .public) failed: \(failure.description, privacy: .public)")
            throw IOSSimulatorError.unavailable(failure.description)
        }
        guard output.succeeded else {
            let message = output.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            Log.simulators.error("\(tool, privacy: .public) \(arguments.joined(separator: " "), privacy: .public) failed: \(message, privacy: .public)")
            throw IOSSimulatorError.unavailable(message.isEmpty ? "\(tool) exited with \(output.status)" : message)
        }
        return output.stdoutText
    }
}

extension String {
    /// Quoted for a string in an `NSPredicate`.
    var predicateEscaped: String {
        replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
