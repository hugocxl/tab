import Foundation
import SQLite3
import TabProtocol

/// OpenCode's usage limits without starting a CLI where a server can answer: 2.x's
/// `GET /api/experimental/usage/limits` on its running shared server or configured external
/// one, and for 1.x, which has no such route, the OpenCode Go plan's windows read from
/// `opencode.ai` with the Go key it keeps. As the provider source's `v2/usageLimits.ts`
/// and `usageLimits.ts` do.
enum OpenCodeUsageLimits {
    enum Outcome: Equatable {
        case limits(AgentUsageLimits)
        /// The account has no plan limits, so OpenCode is left out.
        case leaveOut
        /// Nothing here could answer: ask the CLI's standalone server.
        case useCLI
    }

    static let goUsageURL = URL(string: "https://opencode.ai/zen/go/v1/usage")!
    static let serverFailure = "OpenCode could not read workspace usage."
    static let goFailure = "OpenCode Go could not read usage."

    static func read(_ config: AgentProviderConfig, environment: [String: String],
                     manager: OpenCodeServerManager = .shared) async -> Outcome {
        if let endpoint = OpenCodeServerManager.externalEndpoint(environment) {
            guard let info = try? await OpenCodeVersionProbe.probe(endpoint) else {
                return .limits(AgentUsageLimits(provider: .openCode, failure: "Could not reach the OpenCode server."))
            }
            // An external 1.x server keeps its own credentials, which this computer's aren't.
            guard info.generation == .v2 else { return .leaveOut }
            return await server(OpenCodeHTTPClient(endpoint: endpoint, generation: .v2), directory: nil) ?? .leaveOut
        }
        guard let executable = try? AgentProviderLaunch.executable(config, environment: environment),
              let info = await manager.generation(executable: executable.path, environment: environment) else { return .useCLI }
        if info.generation == .v1 { return await go(environment: environment) }
        let key = OpenCodeServerManager.Key(executable: executable.path, configDirectory: environment["OPENCODE_CONFIG_DIR"])
        if let running = await manager.running(key),
           let outcome = await server(OpenCodeHTTPClient(endpoint: running.endpoint, generation: .v2), directory: nil) {
            return outcome
        }
        return .useCLI
    }

    /// 2.x's own reading; nil where the route is missing, so the caller asks elsewhere.
    static func server(_ client: OpenCodeHTTPClient, directory: String?, now: Date = Date()) async -> Outcome? {
        guard let response = try? await client.send("GET", "/api/experimental/usage/limits",
                                                    query: client.location(directory), timeout: 5) else {
            return .limits(AgentUsageLimits(provider: .openCode, failure: serverFailure, checkedAt: now))
        }
        if response.status == 404 || response.status == 405 || (response.ok && !response.isJSON) { return nil }
        guard response.ok else {
            let message = ((response.json as? [String: Any])?["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .limits(AgentUsageLimits(provider: .openCode, failure: message.flatMap { $0.isEmpty ? nil : String($0.prefix(300)) }
                                            ?? serverFailure, checkedAt: now))
        }
        // No Console workspace, or one with neither a Go plan nor budgets: nothing to show.
        guard let object = response.json as? [String: Any],
              let limits = AgentUsageLimitsService.openCodeLimits(object, checkedAt: now) else { return .leaveOut }
        return .limits(limits)
    }

    // MARK: OpenCode Go, for 1.x

    static func go(environment: [String: String], home: String = NSHomeDirectory(), url: URL = goUsageURL,
                   now: Date = Date()) async -> Outcome {
        let keys = goKeys(environment: environment, home: home)
        guard !keys.isEmpty else { return .leaveOut }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        do {
            var reply: (Data, Int)?
            for key in keys {
                var request = URLRequest(url: url)
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                let (data, response) = try await session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                reply = (data, status)
                if status != 401, status != 403 { break }
            }
            guard let (data, status) = reply else { return .leaveOut }
            // A valid Zen key can be without a Go subscription.
            if status == 403 { return .leaveOut }
            guard (200..<300).contains(status), let limits = goLimits(data, checkedAt: now) else {
                return .limits(AgentUsageLimits(provider: .openCode, failure: goFailure, checkedAt: now))
            }
            return .limits(limits)
        } catch {
            return .limits(AgentUsageLimits(provider: .openCode, failure: goFailure, checkedAt: now))
        }
    }

    /// `{usage: {rolling, weekly, monthly: {percent, resetsAt}}}`.
    static func goLimits(_ data: Data, checkedAt: Date) -> AgentUsageLimits? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let usage = object["usage"] as? [String: Any] else { return nil }
        var windows: [AgentUsageWindow] = []
        for (id, kind, label, minutes) in [("rolling", AgentUsageWindow.Kind.session, "Session", Int?.some(5 * 60)),
                                           ("weekly", .weekly, "Weekly", 7 * 24 * 60),
                                           ("monthly", .monthly, "Monthly", nil)] {
            guard let window = usage[id] as? [String: Any], let percent = (window["percent"] as? NSNumber)?.doubleValue,
                  percent.isFinite else { return nil }
            windows.append(.init(id: id, kind: kind, label: label, usedPercent: percent, windowDurationMinutes: minutes,
                                 resetsAt: date(window["resetsAt"])))
        }
        return AgentUsageLimits(provider: .openCode, plan: "Go", windows: windows, checkedAt: checkedAt)
    }

    /// The keys that may read Go usage, best first: those OpenCode keeps in its database
    /// for its Console, then `auth.json`'s Go key or `OPENCODE_API_KEY`.
    static func goKeys(environment: [String: String], home: String) -> [String] {
        let dataHome = environment["XDG_DATA_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? (home as NSString).appendingPathComponent(".local/share")
        let folder = (dataHome as NSString).appendingPathComponent("opencode")
        let inline = environment["OPENCODE_AUTH_CONTENT"].flatMap { $0.isEmpty ? nil : $0 }
        let authText = inline ?? (try? String(contentsOfFile: (folder as NSString).appendingPathComponent("auth.json"), encoding: .utf8)) ?? "{}"
        let auth = (try? JSONSerialization.jsonObject(with: Data(authText.utf8)) as? [String: Any]) ?? [:]
        let goAuth = auth["opencode-go"] as? [String: Any]
        let goKey = (goAuth?["type"] as? String == "api" ? goAuth?["key"] as? String : nil) ?? environment["OPENCODE_API_KEY"]
        let database = environment["OPENCODE_DB"] ?? "opencode.db"
        var keys: [String] = []
        if inline == nil, database != ":memory:" {
            let path = database.hasPrefix("/") ? database : (folder as NSString).appendingPathComponent(database)
            keys += ["opencode", "opencode-go"].compactMap { storedKey(databasePath: path, integration: $0) }
        }
        if let goKey { keys.append(goKey) }
        var seen = Set<String>()
        return keys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// The active key OpenCode 2's database keeps for an integration, read only, when it is
    /// the OpenCode Console's: a self-hosted server's key would read another account.
    static func storedKey(databasePath: String, integration: String) -> String? {
        guard FileManager.default.fileExists(atPath: databasePath) else { return nil }
        var database: OpaquePointer?
        guard sqlite3_open_v2(databasePath, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else {
            sqlite3_close(database)
            return nil
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 100)
        let sql = """
            SELECT value FROM credential WHERE integration_id = ? AND active IS NOT 0
            ORDER BY active DESC, time_created DESC, id DESC LIMIT 1
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, integration, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        let value = String(cString: text)
        guard let stored = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any],
              stored["type"] as? String == "key", let key = stored["key"] as? String else { return nil }
        if let server = (stored["metadata"] as? [String: Any])?["server"] as? String {
            guard let url = URL(string: server), let scheme = url.scheme, let host = url.host else { return nil }
            var path = url.path
            while path.hasSuffix("/") { path.removeLast() }
            guard "\(scheme)://\(host)\(url.port.map { ":\($0)" } ?? "")\(path)" == "https://opencode.ai/console" else { return nil }
        }
        return key
    }

    private static func date(_ value: Any?) -> Date? {
        if let text = value as? String {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
        }
        guard let number = (value as? NSNumber)?.doubleValue, number > 0 else { return nil }
        return Date(timeIntervalSince1970: number > 100_000_000_000 ? number / 1000 : number)
    }
}
