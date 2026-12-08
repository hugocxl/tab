import Foundation
import SQLite3
import TabProtocol

/// How a prompt `agy acp` answered as though it went well really ended, read from the
/// session's own step log: Antigravity reports an upstream API failure as a chat message and
/// `end_turn`, and its quota as `refusal`.
internal struct AntigravityTurnFailure: Equatable, Sendable {
    /// What the next message can do with the session.
    enum Disposition: Equatable, Sendable {
        /// The session carries on, and the next message goes to it.
        case reusable
        /// The session's saved history can no longer be sent: the next message starts a fresh one.
        case broken
    }

    var failure: AgentTurnFailure
    /// When the usage limit that stopped it resets, when the error says.
    var resetsAt: Date?
    var disposition: Disposition = .reusable
    /// A prompt that carries the turn on instead of failing it, for a passing error.
    var resumeWith: String?
    var verificationURL: String?

    var isRateLimit: Bool { failure.kind == .usageLimit }
}

/// The last step a prompt added to the session's step log.
internal struct AntigravityStep: Equatable, Sendable {
    var type: Int
    var status: Int?
    /// The head of its payload, where the harness puts an error's text.
    var payload: String
    /// Whether the model answered at any point since the turn began.
    var reachedModel: Bool

    /// The model's reply, which finished.
    var isFinishedReply: Bool { type == AntigravityTurnOutcome.plannerResponseStepType && status == AntigravityTurnOutcome.doneStepStatus }
    var isError: Bool { type == AntigravityTurnOutcome.errorStepType }
}

/// Where `agy` keeps a session's own files: `<home>/<gemini dir>/<app data dir>`, by default
/// `~/.gemini/antigravity-cli` (`agy help acp`), with `conversations/<session>.db`, its step log,
/// and `brain/<session>/`, its transcript, subagents and inbox. Arguments the provider's
/// settings add, `--gemini-dir` and `--app-data-dir`, move it as they move `agy`'s.
internal enum AntigravityAppData {
    static let defaultGeminiDirectory = ".gemini"
    static let defaultAppDataDirectory = "antigravity-cli"

    /// The app data root `agy` started with `arguments` and `environment` writes to.
    static func root(arguments: [String], environment: [String: String]) -> URL {
        let appData = value(of: ["--app-data-dir", "--app_data_dir"], in: arguments) ?? defaultAppDataDirectory
        return resolve(appData, against: geminiDirectory(arguments: arguments, environment: environment))
    }

    /// `agy`'s Gemini folder, `~/.gemini` by default, which holds its `config/`.
    static func geminiDirectory(arguments: [String], environment: [String: String]) -> URL {
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        let gemini = value(of: ["--gemini-dir", "--gemini_dir"], in: arguments) ?? defaultGeminiDirectory
        return resolve(gemini, against: URL(fileURLWithPath: home, isDirectory: true))
    }

    /// Whether `arguments` already name the log file `agy acp` writes.
    static func namesLogFile(_ arguments: [String]) -> Bool {
        value(of: ["--log-file", "--cli_log_file"], in: arguments) != nil
    }

    static func conversations(_ root: URL) -> URL { root.appendingPathComponent("conversations", isDirectory: true) }
    static func brain(_ root: URL) -> URL { root.appendingPathComponent("brain", isDirectory: true) }

    /// The last value a flag takes, as `--flag value` or `--flag=value`.
    private static func value(of names: [String], in arguments: [String]) -> String? {
        var found: String?
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            if names.contains(argument), index + 1 < arguments.endIndex {
                found = arguments[index + 1]
                index += 2
                continue
            }
            for name in names where argument.hasPrefix(name + "=") { found = String(argument.dropFirst(name.count + 1)) }
            index += 1
        }
        return found.flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func resolve(_ path: String, against base: URL) -> URL {
        let expanded = AgentProviderLaunch.expand(path)
        return expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded, isDirectory: true)
            : base.appendingPathComponent(expanded, isDirectory: true)
    }
}

internal enum AntigravityTurnOutcome {
    /// CORTEX_STEP_TYPE_ERROR_MESSAGE in the native trajectory.
    static let errorStepType = 17
    /// CORTEX_STEP_TYPE_PLANNER_RESPONSE: the model answered.
    static let plannerResponseStepType = 15
    /// CORTEX_STEP_STATUS_DONE.
    static let doneStepStatus = 3
    /// The harness's error text leads the payload; a Go stack trace follows it.
    private static let maxPayloadBytes = 16_384

    static func databaseURL(sessionID: String, in directory: URL) -> URL? {
        guard !sessionID.isEmpty,
              sessionID.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
            return nil
        }
        let url = directory.appendingPathComponent("\(sessionID).db", isDirectory: false)
        // Never follow symlinks to foreign files.
        if let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
            return nil
        }
        return url
    }

    /// The highest `idx` in `steps` before a prompt begins, or `-1` if the log doesn't exist yet.
    static func lastStepIndex(sessionID: String, in directory: URL) -> Int? {
        guard let url = databaseURL(sessionID: sessionID, in: directory) else { return nil }
        guard FileManager.default.fileExists(atPath: url.path) else { return -1 }
        return withReadOnlyDatabase(at: url) { db in
            guard hasStepsTable(db) else { return -1 }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT max(idx) FROM steps", -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
            return sqlite3_column_type(stmt, 0) == SQLITE_NULL ? -1 : Int(sqlite3_column_int64(stmt, 0))
        }
    }

    /// The last step added after `index`, and whether the model answered since `turnStart`,
    /// the step the turn began after; nil when the prompt added none or the log can't be read.
    static func lastStep(sessionID: String, after index: Int, turnStart: Int? = nil, in directory: URL) -> AntigravityStep? {
        guard let url = databaseURL(sessionID: sessionID, in: directory),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return withReadOnlyDatabase(at: url) { db -> AntigravityStep? in
            guard hasStepsTable(db) else { return nil }
            let status = hasColumn(db, table: "steps", column: "status") ? "status" : "NULL"
            var stmt: OpaquePointer?
            let sql = "SELECT step_type, \(status), substr(step_payload, 1, ?) FROM steps WHERE idx > ? ORDER BY idx DESC LIMIT 1"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(maxPayloadBytes))
            sqlite3_bind_int64(stmt, 2, Int64(index))
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            let type = Int(sqlite3_column_int(stmt, 0))
            let stepStatus = sqlite3_column_type(stmt, 1) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 1))
            let text: String
            if let bytes = sqlite3_column_blob(stmt, 2) {
                let count = Int(sqlite3_column_bytes(stmt, 2))
                text = String(decoding: UnsafeRawBufferPointer(start: bytes, count: count), as: UTF8.self)
            } else {
                text = ""
            }
            return AntigravityStep(type: type, status: stepStatus, payload: text,
                                   reachedModel: hasPlannerResponse(db, after: min(turnStart ?? index, index)))
        }
    }

    /// How the prompt really ended, for a prompt `agy` answered with `stopReason` and whose
    /// last step is `step`; nil when it went well. `now` anchors a relative reset time; nil
    /// when the error is too old for one, as after a long silence.
    static func failure(stopReason: String, step: AntigravityStep?, now: Date?) -> AntigravityTurnFailure? {
        let errorText = step?.isError == true ? step?.payload : nil
        // The agent maps only the SDK's QUOTA_EXHAUSTED stop reason to `refusal`.
        guard errorText != nil || stopReason == "refusal" else { return nil }
        let text = errorText ?? ""
        let detail = AgentFailureClassifier.diagnostic(readableError(text))
        let api = apiError(text)
        if stopReason == "refusal" || matches(#"\breason"?\s*:\s*"?QUOTA_EXHAUSTED\b"#, text) {
            return AntigravityTurnFailure(
                failure: AgentTurnFailure(kind: .usageLimit, message: "You have reached your Antigravity quota for this period.",
                                          detail: detail, recovery: .waitForReset, code: api?.status ?? "QUOTA_EXHAUSTED"),
                resetsAt: resetsAt(text, now: now))
        }
        if matches(#"\bmessages\.\d+\.content\.\d+(?:\.thinking\.signature: Field required|: Invalid `signature` in `thinking` block)"#, text) {
            return AntigravityTurnFailure(
                failure: AgentTurnFailure(kind: .unknown, message: "Antigravity's saved conversation can no longer be sent to the model. "
                                            + "The next message starts a fresh Antigravity session with this thread's context.",
                                          detail: detail, recovery: .retry, code: "INVALID_THINKING_SIGNATURE"),
                disposition: .broken)
        }
        if let url = verificationURL(text) {
            return AntigravityTurnFailure(
                failure: AgentTurnFailure(kind: .authenticationRequired,
                                          message: "Verify your Google account at \(url), then send your message again.",
                                          detail: detail, recovery: .retry, code: "VALIDATION_REQUIRED"),
                verificationURL: url)
        }
        guard let api else {
            return AntigravityTurnFailure(failure: AgentTurnFailure(kind: .unknown, message: "Antigravity stopped this turn because of an error.",
                                                                    detail: detail, recovery: .retry))
        }
        let rateLimited = api.code == 429 || api.status == "RESOURCE_EXHAUSTED"
        // A 404 before the model answered is a model it doesn't know or offer; after, a passing edge error.
        let passingNotFound = api.code == 404 && step?.reachedModel == true
        let code = api.status ?? String(api.code)
        let failure: AgentTurnFailure
        if api.code == 404, !passingNotFound {
            failure = AgentTurnFailure(kind: .unknown, message: "Antigravity can't use the chosen model. Choose another model, then send your message again.",
                                       detail: detail, recovery: .chooseModel, code: code)
        } else {
            let kind: AgentTurnFailure.Kind = rateLimited ? .usageLimit : api.code >= 500 ? .overloaded
                : AgentFailureClassifier.kind(of: api.message, status: api.code)
            failure = AgentFailureClassifier.failure(kind, provider: "Antigravity", detail: AgentFailureClassifier.diagnostic(api.message) ?? detail, code: code)
        }
        return AntigravityTurnFailure(failure: failure, resetsAt: rateLimited ? resetsAt(text, now: now) : nil,
                                      resumeWith: passingNotFound ? "continue" : nil)
    }

    /// The Go harness's rendering of a Google API error: `Error 503, Message: …, Status: …`,
    /// or, from Antigravity 1.5 with a Google account, `STATUS (code 429): message`.
    static func apiError(_ text: String) -> (code: Int, message: String, status: String?)? {
        if let match = matchGroups(#"Error (\d{3}), Message: ((?:(?!, Status: |Error \d{3}, Message: ).)+), Status: ([A-Z_]+|\d{3}[^,\n]*)"#,
                                   in: text, options: [.dotMatchesLineSeparators]), match.count >= 4, let code = Int(match[1]) {
            return (code, match[2].trimmingCharacters(in: .whitespacesAndNewlines), match[3].trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if let match = matchGroups(#"(?<![A-Z_])([A-Z_]+) \(code (\d{3})\): ([^\p{Cc}]+)"#, in: text), match.count >= 4, let code = Int(match[2]) {
            return (code, match[3].trimmingCharacters(in: .whitespacesAndNewlines), match[1])
        }
        return nil
    }

    /// When a usage limit resets: the error's timestamp, else its delay after `now`.
    static func resetsAt(_ text: String, now: Date?) -> Date? {
        if let stamp = matchGroups(#"\bquotaResetTimeStamp"?\s*:\s*"?([^\s\]",}]+)"#, in: text)?[1] {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = iso.date(from: stamp) { return date }
            iso.formatOptions = [.withInternetDateTime]
            if let date = iso.date(from: stamp) { return date }
        }
        let duration = #"((?:\d+(?:\.\d+)?(?:ns|us|µs|μs|ms|h|m|s))+)"#
        let delay = matchGroups(#"\bquotaResetDelay"?\s*:\s*"?"# + duration + #"(?=[\s\]",}])"#, in: text)?[1]
            ?? matchGroups(#"\bretryDelay"?\s*:\s*"?"# + duration + #"(?=[\s\]",}])"#, in: text)?[1]
            ?? matchGroups(#"\bResets in "# + duration + #"(?!\w|\.\d)"#, in: text)?[1]
        guard let now, let delay, let seconds = goDuration(delay), seconds > 0 else { return nil }
        return now.addingTimeInterval(seconds)
    }

    /// A Go duration such as `1h11m54.4s`, in seconds.
    static func goDuration(_ text: String) -> TimeInterval? {
        guard let regex = try? NSRegularExpression(pattern: #"(\d+(?:\.\d+)?)(ns|us|µs|μs|ms|h|m|s)"#) else { return nil }
        let units: [String: Double] = ["ns": 1e-9, "us": 1e-6, "µs": 1e-6, "μs": 1e-6, "ms": 1e-3, "s": 1, "m": 60, "h": 3600]
        let ns = text as NSString
        var total = 0.0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            total += (Double(ns.substring(with: match.range(at: 1))) ?? 0) * (units[ns.substring(with: match.range(at: 2))] ?? 0)
        }
        return total > 0 ? total : nil
    }

    /// The link Google asks the account to be verified at, from a VALIDATION_REQUIRED error:
    /// the HTTP JSON body newer builds attach, or the Go map older ones print.
    static func verificationURL(_ text: String) -> String? {
        guard text.contains("VALIDATION_REQUIRED") else { return nil }
        var search = text.startIndex
        while let start = text.range(of: #"\{\s*"error"\s*:"#, options: .regularExpression, range: search ..< text.endIndex) {
            search = start.upperBound
            guard let json = balancedObject(text, from: start.lowerBound),
                  let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  let error = object["error"] as? [String: Any] else { continue }
            for case let detail as [String: Any] in error["details"] as? [Any] ?? [] where detail["reason"] as? String == "VALIDATION_REQUIRED" {
                if let url = (detail["metadata"] as? [String: Any])?["validation_url"] as? String, url.hasPrefix("https://") { return url }
            }
        }
        return matchGroups(#"validation_url["\s:=]+(https://[^\s"\\}\]]+)"#, in: text)?[1]
    }

    /// The error's own words: the payload's printable runs, without the protobuf framing.
    private static func readableError(_ text: String) -> String {
        if let api = matchGroups(#"(?<![A-Z_])[A-Z_]+ \(code \d{3}\): [^\p{Cc}]+|Error \d{3}, Message: [^\n]+"#, in: text)?[0] { return api }
        return text.unicodeScalars.split { $0.properties.generalCategory == .control && $0 != "\n" }
            .map { String(String.UnicodeScalarView($0)) }.filter { $0.count >= 8 }.prefix(8).joined(separator: "\n")
    }

    /// The JSON object that starts at `start`, by its balanced braces outside strings.
    private static func balancedObject(_ text: String, from start: String.Index) -> String? {
        var depth = 0, inString = false, escaped = false
        var index = start
        while index < text.endIndex {
            let character = text[index]
            if inString {
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
            } else if character == "\"" {
                inString = true
            } else if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 { return String(text[start ... index]) }
            }
            index = text.index(after: index)
        }
        return nil
    }

    // MARK: SQLite helpers

    private static func withReadOnlyDatabase<T>(at url: URL, _ body: (OpaquePointer) -> T?) -> T? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)
        return body(db)
    }

    private static func hasStepsTable(_ db: OpaquePointer) -> Bool {
        exists(db, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'steps'")
    }

    private static func hasColumn(_ db: OpaquePointer, table: String, column: String) -> Bool {
        exists(db, "SELECT 1 FROM pragma_table_info('\(table)') WHERE name = '\(column)'")
    }

    private static func hasPlannerResponse(_ db: OpaquePointer, after index: Int) -> Bool {
        exists(db, "SELECT 1 FROM steps WHERE idx > \(index) AND step_type = \(plannerResponseStepType) LIMIT 1")
    }

    private static func exists(_ db: OpaquePointer, _ sql: String) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func matchGroups(_ pattern: String, in text: String, options: NSRegularExpression.Options = []) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0 ..< match.numberOfRanges).map { index in
            let range = match.range(at: index)
            return range.location == NSNotFound ? "" : ns.substring(with: range)
        }
    }
}
