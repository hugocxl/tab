import TabProtocol
import Foundation

/// Turns what a provider reported about a failure into an `AgentTurnFailure`: structured
/// fields first (an HTTP status, a provider error code), then the provider's words.
///
/// The user-facing message is always Tab's own sentence; what the provider said goes,
/// redacted and bounded, into the diagnostic, so raw stderr and JSON never become the
/// transcript's headline.
///
/// A session the provider no longer has (`.sessionNotFound`) is never read from words alone:
/// the conversation then drops its provider session for good, and words can come from
/// anywhere, such as a tool's output an error result quotes. Only the answer to resuming
/// one says so: Claude's own sentence from a resumed process before its session started,
/// Codex's answer to `thread/resume`, and an ACP agent's `resource_not_found` (-32002) to
/// `session/load` or `session/resume`.
enum AgentFailureClassifier {
    /// Claude's prefix when `--resume` names a session its config folder no longer has.
    static let claudeMissingSession = "No conversation found with session ID"

    /// Whether a line of `text` starts with Claude's sentence for a resumed session it lacks;
    /// read only from a process resuming one that hasn't started its session yet.
    static func claudeResumeFoundNothing(_ text: String) -> Bool {
        text.split(whereSeparator: \.isNewline).prefix(64).contains {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix(claudeMissingSession)
        }
    }

    /// Whether Codex's answer to `thread/resume` says it has no such thread; read only from
    /// that answer, never from a turn's error.
    static func codexResumeFoundNothing(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["no rollout found", "thread not found", "session not found", "no such session", "unknown session"].contains(where: lower.contains)
    }

    /// A failure from text alone, such as a process's stderr or an error's description.
    static func classify(_ text: String, provider: String, status: Int? = nil, code: String? = nil,
                         kind known: AgentTurnFailure.Kind? = nil) -> AgentTurnFailure {
        let detail = diagnostic(text)
        let kind = known ?? self.kind(of: text, status: status, code: code)
        if kind == .unknown, deniedByMacOSPrivacy(text) {
            return privacyDenied(provider: provider, detail: detail, code: code ?? status.map(String.init))
        }
        return failure(kind, provider: provider, detail: detail, code: code ?? status.map(String.init))
    }

    // MARK: macOS privacy and retries

    /// How long a provider's own retries of a failing request may go on before the turn is
    /// taken to have failed: Codex counts its whole retry window, Claude the silence since
    /// its latest attempt.
    static let providerRetryBudget: TimeInterval = 10 * 60

    /// Whether retries that began at `start` have used up `providerRetryBudget` by `now`.
    static func retryBudgetExhausted(since start: Date, now: Date = Date()) -> Bool {
        now.timeIntervalSince(start) >= providerRetryBudget
    }

    /// What to do when macOS privacy protection refused the CLI a file or folder.
    static let macOSPrivacyGuidance = "Allow Tab under System Settings › Privacy & Security › Files and Folders, "
        + "or move the repository out of Desktop, Documents or Downloads, then send your message again."

    /// Whether `text` says macOS refused a file or folder (`EPERM`), as privacy protection
    /// does for a CLI reading a protected folder Tab wasn't allowed into.
    static func deniedByMacOSPrivacy(_ text: String) -> Bool {
        text.range(of: #"\bEPERM\b|Operation not permitted"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// What to do after a provider CLI exited by itself, from what it printed; the output
    /// itself stays out of the sentence.
    static func processExitGuidance(_ output: String) -> String {
        deniedByMacOSPrivacy(output) ? "It was denied access to a file or folder. " + macOSPrivacyGuidance
            : "Check that it is installed, signed in and up to date in Settings › Agents, then send your message again."
    }

    /// A provider refused a file or folder by macOS.
    static func privacyDenied(provider: String, detail: String?, code: String?) -> AgentTurnFailure {
        AgentTurnFailure(kind: .unknown, message: "\(provider) was denied access to a file or folder. " + macOSPrivacyGuidance,
                         detail: detail, recovery: .retry, code: code)
    }

    /// A Claude `result` frame with `is_error`. `resuming` says the process was started to
    /// resume a session and hasn't started it: only then can the result mean it is gone.
    /// `rateLimited`: the turn met a usage limit, from a `rate_limit_event` or a blocked
    /// assistant message, which tells a `blocking_limit` stop from a full context.
    static func claudeResult(_ message: [String: Any], provider: String = AgentChatProvider.claude.name,
                             resuming: Bool = false, rateLimited: Bool = false) -> AgentTurnFailure {
        let errors = claudeErrors(message)
        let text = ([message["result"] as? String] + errors.map { Optional($0) }).compactMap { $0 }
            .filter { !$0.isEmpty }.joined(separator: "\n")
        let status = (message["api_error_status"] as? NSNumber)?.intValue
        let subtype = message["subtype"] as? String
        if resuming, claudeResumeFoundNothing(text) {
            return failure(.sessionNotFound, provider: provider, detail: diagnostic(text), code: subtype)
        }
        if let stop = claudeTerminalFailure(message, provider: provider, detail: text, rateLimited: rateLimited) { return stop }
        if status == 403 {
            // Claude Code labels a refusal `authentication_failed` too, but signing in again
            // can't grant access, so its own words say what was refused.
            let line = diagnostic(text).flatMap(headline)
            return AgentTurnFailure(kind: .unknown, message: line.map { "\(provider) was refused access: \($0)" }
                                        ?? "\(provider) was refused access to this request.",
                                    detail: diagnostic(text), recovery: nil, code: "403")
        }
        if subtype == "error_max_turns" || subtype == "error_max_budget_usd" {
            let what = subtype == "error_max_turns" ? "the most turns it may take" : "its spending limit"
            return AgentTurnFailure(kind: .unknown, message: "\(provider) stopped after \(what) for one message.",
                                    detail: diagnostic(text), recovery: .retry, code: subtype)
        }
        return classify(text.isEmpty ? (subtype ?? "The turn failed.") : text, provider: provider, status: status,
                        code: (message["error"] as? String) ?? subtype)
    }

    /// A Claude result's `errors`, without the CLI's internal `[ede_diagnostic]` lines.
    static func claudeErrors(_ message: [String: Any]) -> [String] {
        ((message["errors"] as? [Any])?.compactMap { $0 as? String } ?? []).filter { !$0.hasPrefix("[ede_diagnostic]") }
    }

    /// Whether a Claude result ended its turn failed: an error result, and one Claude calls a
    /// success while its `terminal_reason` or API status says it stopped short.
    static func claudeResultFailed(_ message: [String: Any]) -> Bool {
        if message["is_error"] as? Bool == true { return true }
        let reason = message["terminal_reason"] as? String
        if reason == "aborted_tools" || reason == "aborted_streaming" { return false }
        if let reason, claudeTerminalReasons.contains(reason) { return true }
        let status = (message["api_error_status"] as? NSNumber)?.intValue
        return message["subtype"] as? String == "success" && (status == 429 || status == 529)
    }

    /// The `terminal_reason` values that end a turn short of its answer.
    static let claudeTerminalReasons: Set<String> = [
        "blocking_limit", "rapid_refill_breaker", "prompt_too_long", "malformed_tool_use_exhausted", "budget_exhausted",
        "structured_output_retry_exhausted", "tool_deferred_unavailable", "turn_setup_failed", "image_error", "model_error",
    ]

    /// The failure a Claude result's `terminal_reason` names, whatever its `subtype`; nil for
    /// a reason that isn't a failure, or `api_error`, whose words say more.
    static func claudeTerminalFailure(_ message: [String: Any], provider: String, detail: String,
                                      rateLimited: Bool = false) -> AgentTurnFailure? {
        guard let reason = message["terminal_reason"] as? String, claudeTerminalReasons.contains(reason) else { return nil }
        let detail = diagnostic(detail)
        let stopped: (String, AgentTurnFailure.Recovery?) -> AgentTurnFailure = { sentence, recovery in
            AgentTurnFailure(kind: .unknown, message: "\(provider) stopped: \(sentence)", detail: detail, recovery: recovery, code: reason)
        }
        switch reason {
        case "blocking_limit":
            // It also means a full context; only a usage limit the turn met says otherwise.
            return failure(rateLimited ? .usageLimit : .contextTooLong, provider: provider, detail: detail, code: reason)
        case "prompt_too_long": return failure(.contextTooLong, provider: provider, detail: detail, code: reason)
        case "rapid_refill_breaker":
            return AgentTurnFailure(kind: .contextTooLong, message: "\(provider) stopped: the context filled again too quickly after compacting.",
                                    detail: detail, recovery: .compact, code: reason)
        case "malformed_tool_use_exhausted": return stopped("it gave up after repeated malformed tool calls.", .retry)
        case "budget_exhausted": return stopped("the turn's token budget ran out.", .retry)
        case "structured_output_retry_exhausted": return stopped("it couldn't produce the requested structured output.", .retry)
        case "tool_deferred_unavailable": return stopped("a deferred tool call couldn't resume because the tool is no longer available.", .retry)
        case "turn_setup_failed": return stopped("it couldn't start the turn.", .retry)
        case "image_error": return stopped("an image in the conversation couldn't be processed.", nil)
        case "model_error": return stopped("the model returned an error.", .retry)
        default: return nil
        }
    }

    /// When a gateway's cooldown ends, from Claude's result for a request it refused with
    /// `(reset after 1h 2m 3s)`; nil when it gives none.
    static func claudeGatewayCooldown(_ text: String, now: Date = Date()) -> Date? {
        guard text.utf8.count <= 64 * 1024, text.contains("429") || text.contains("rate_limit") || text.contains("cooling down"),
              let regex = try? NSRegularExpression(pattern: #"\(reset after (?:(\d{1,6})h ?)?(?:(\d{1,6})m ?)?(?:(\d{1,6})s)?\)"#),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        func part(_ index: Int) -> Int { Range(match.range(at: index), in: text).flatMap { Int(text[$0]) } ?? 0 }
        let seconds = part(1) * 3_600 + part(2) * 60 + part(3)
        return seconds > 0 ? now.addingTimeInterval(TimeInterval(seconds)) : nil
    }

    /// A Codex `turn/completed` or `error` notification's error object.
    static func codexError(_ error: [String: Any]?) -> AgentTurnFailure {
        let text = error?["message"] as? String ?? "Codex turn failed."
        let info = error?["codexErrorInfo"]
        let code = (info as? String) ?? (info as? [String: Any])?.keys.sorted().first
        let kind: AgentTurnFailure.Kind?
        switch code {
        case "usageLimitExceeded", "rateLimitExceeded": kind = .usageLimit
        case "contextWindowExceeded": kind = .contextTooLong
        case "unauthorized": kind = .authenticationRequired
        case "serverOverloaded", "internalServerError", "responseStreamDisconnected", "responseStreamConnectionFailed",
             "responseTooManyFailedAttempts": kind = .overloaded
        case "httpConnectionFailed": kind = .network
        default: kind = nil
        }
        let status = codexHTTPStatus(error)
        // Codex gives up after retrying a 429 as `responseTooManyFailedAttempts`: a usage limit.
        if status == 429, kind == nil || code == "responseTooManyFailedAttempts" { return classify(text, provider: "Codex", status: status, code: code, kind: .usageLimit) }
        return classify(text, provider: "Codex", status: status, code: code, kind: kind)
    }

    /// The HTTP status a Codex error's `codexErrorInfo` carries, as `{"kind":{"httpStatusCode":429}}`.
    static func codexHTTPStatus(_ error: [String: Any]?) -> Int? {
        ((error?["codexErrorInfo"] as? [String: Any]).flatMap { $0.values.first as? [String: Any] }?["httpStatusCode"] as? NSNumber)?.intValue
    }

    /// Codex's answer when another client, such as the Codex app or an IDE, holds the
    /// conversation's writer lock: JSON-RPC -32600 "… already has an active writer".
    static func codexActiveWriter(code: Int?, message: String) -> Bool {
        (code == nil || code == -32600) && message.contains("already has an active writer")
    }

    /// What Tab says when another Codex client has the conversation open.
    static let codexThreadInUse = "This conversation is open in another Codex client, such as the Codex app, the Codex CLI or an IDE extension. Codex lets one client write to a conversation at a time. Quit that client, then send your message again."

    /// Codex refuses to resume or fork a conversation archived elsewhere until it is unarchived.
    static func codexArchived(_ message: String) -> Bool {
        let lower = message.lowercased()
        guard lower.contains("codex unarchive") else {
            guard let range = lower.range(of: "session ") else { return false }
            return lower[range.upperBound...].split(separator: " ", maxSplits: 3).dropFirst().starts(with: ["is", "archived"])
        }
        return true
    }

    /// The reset Codex wrote into a usage limit's error text, in its own local time zone:
    /// "Try again at 3:37 PM." for today, else "try again at Nov 11th, 2026 3:37 PM.". It is
    /// the only reset left when a proxy strips the rate-limit snapshot. Codex drops the
    /// seconds, so the minute after is the first one past the reset; nil when that has passed.
    static func codexMessageResetAt(_ message: String, failedAt: Date, timeZone: TimeZone = .current) -> Date? {
        let pattern = #"[Tt]ry again at (?:([A-Z][a-z]{2}) (\d{1,2})(?:st|nd|rd|th), (\d{4}) )?(\d{1,2}):(\d{2}) ([AP]M)\."#
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)) else { return nil }
        func group(_ index: Int) -> String? {
            Range(match.range(at: index), in: message).map { String(message[$0]) }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var parts = calendar.dateComponents([.year, .month, .day], from: failedAt)
        if let month = group(1) {
            let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
            guard let index = months.firstIndex(of: month), let day = group(2).flatMap(Int.init),
                  let year = group(3).flatMap(Int.init) else { return nil }
            parts.year = year; parts.month = index + 1; parts.day = day
        }
        guard let hour = group(4).flatMap(Int.init), let minute = group(5).flatMap(Int.init), hour <= 12, minute < 60 else { return nil }
        parts.hour = hour % 12 + (group(6) == "PM" ? 12 : 0)
        parts.minute = minute
        parts.timeZone = timeZone
        // The repeated hour at a fall-back takes its later instant, so a resume never comes early.
        guard let midnight = calendar.date(from: DateComponents(year: parts.year, month: parts.month, day: parts.day)),
              let reset = calendar.nextDate(after: midnight.addingTimeInterval(-1),
                                            matching: DateComponents(hour: parts.hour, minute: parts.minute),
                                            matchingPolicy: .nextTime, repeatedTimePolicy: .last, direction: .forward),
              calendar.component(.day, from: reset) == parts.day else { return nil }
        let after = reset.addingTimeInterval(60)
        return after > failedAt ? after : nil
    }

    /// An error an ACP agent answered with, by its code first: `auth_required` (-32000).
    /// `resource_not_found` (-32002) means a lost session only as the answer to loading or
    /// resuming one; see `acpSessionLoad`.
    static func acp(_ error: Error, provider: String) -> AgentTurnFailure {
        guard let acp = error as? AcpError else {
            if let typed = error as? AgentFailureError { return typed.failure }
            return classify(error.localizedDescription, provider: provider)
        }
        let kind: AgentTurnFailure.Kind? = acp.isAuthRequired ? .authenticationRequired : acp.isRateLimit ? .usageLimit : nil
        return classify(acp.message, provider: provider, code: String(acp.code), kind: kind)
    }

    /// An ACP agent's answer to `session/load` or `session/resume`: `resource_not_found`
    /// (-32002) says the session is gone; nil for any other error.
    static func acpSessionLoad(_ error: Error, provider: String) -> AgentTurnFailure? {
        guard let acp = error as? AcpError, acp.code == -32002 else { return nil }
        return failure(.sessionNotFound, provider: provider, detail: diagnostic(acp.message), code: String(acp.code))
    }

    /// What kind of failure `text` describes.
    static func kind(of text: String, status: Int? = nil, code: String? = nil) -> AgentTurnFailure.Kind {
        let lower = text.lowercased()
        let code = code?.lowercased() ?? ""
        func has(_ needles: String...) -> Bool { needles.contains { lower.contains($0) || code == $0 } }
        if has("was not found. install", "is not an executable file", "has no command to run", "command not found",
               "no such file or directory (os error 2)") { return .missingCLI }
        if status == 401 || status == 403 || has("authentication_error", "authentication_failed", "invalid api key", "please run /login",
               "not logged in", "oauth token has expired", "isn't signed in", "not signed in", "unauthorized", "invalid x-api-key",
               "credit balance is too low", "login required", "codex login", "please log in", "please sign in", "sign in with")
        { return .authenticationRequired }
        if status == 413 || has("prompt is too long", "prompt_too_long", "context_length_exceeded", "context window",
               "maximum context length", "input is too long", "exceed context limit", "model_context_window_exceeded") { return .contextTooLong }
        if has("usage limit", "rate_limit", "rate limit", "quota", "resource_exhausted", "too many requests", "limit reached")
            || status == 429 { return .usageLimit }
        if let status, [500, 502, 503, 504, 529].contains(status) { return .overloaded }
        if has("overloaded", "overloaded_error", "api_error", "internal server error", "service unavailable", "bad gateway",
               "server_error", "temporarily unavailable", "experiencing high demand") { return .overloaded }
        if has("stream disconnected before completion", "econnreset", "enotfound", "etimedout", "econnrefused", "eai_again", "fetch failed", "socket hang up",
               "getaddrinfo", "network error", "connection error", "unable to connect", "network is unreachable",
               "connection refused", "certificate has expired", "self signed certificate", "unable to get local issuer certificate") {
            return .network
        }
        return .unknown
    }

    /// The failure of `kind`, with Tab's sentence and recovery for it.
    static func failure(_ kind: AgentTurnFailure.Kind, provider: String, detail: String?, code: String? = nil) -> AgentTurnFailure {
        let message: String, recovery: AgentTurnFailure.Recovery?
        switch kind {
        case .authenticationRequired: (message, recovery) = ("\(provider) isn't signed in, or its sign-in expired.", .signIn)
        case .usageLimit: (message, recovery) = ("\(provider) reached its usage limit.", .waitForReset)
        case .overloaded: (message, recovery) = ("\(provider)'s service is overloaded or unavailable right now.", .retry)
        case .contextTooLong: (message, recovery) = ("The conversation is too long for the model's context window.", .compact)
        case .network: (message, recovery) = ("\(provider) couldn't reach its service.", .retry)
        case .missingCLI: (message, recovery) = ("\(provider) isn't installed, or its command can't be found.", .installCLI)
        case .sessionNotFound: (message, recovery) = ("\(provider) couldn't find its earlier session.", .retry)
        case .cancelled: (message, recovery) = ("The response was cancelled.", nil)
        case .processCrashed: (message, recovery) = ("\(provider) stopped unexpectedly.", .retry)
        default:
            // Unknown failures keep the provider's own first line, since nothing else says what happened.
            let line = detail.flatMap(headline)
            (message, recovery) = (line.map { "\(provider) couldn't finish this response: \($0)" }
                                   ?? "\(provider) couldn't finish this response.", .retry)
        }
        return AgentTurnFailure(kind: kind, message: message, detail: detail, recovery: recovery, code: code)
    }

    /// The provider's words for a disclosure: a JSON error's own message when it wraps one,
    /// redacted, bounded, and nil when it says nothing.
    static func diagnostic(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let bounded = trimmed.utf8.count > 16 * 1024 ? String(decoding: Array(trimmed.utf8.prefix(16 * 1024)), as: UTF8.self) : trimmed
        return AgentRedaction.redact(bounded)
    }

    /// A one-line, human sentence from `detail`: a nested JSON error's message, or its first
    /// line when that reads as prose rather than data.
    static func headline(_ detail: String) -> String? {
        if let message = nestedMessage(detail) { return clipped(message) }
        guard let line = detail.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces), !line.isEmpty,
              !line.hasPrefix("{"), !line.hasPrefix("["), !line.hasPrefix("at "), !line.contains("Error: {") else { return nil }
        return clipped(line)
    }

    /// The innermost `message` of a JSON error inside `text`, such as Claude's
    /// `API Error: 400 {"type":"error","error":{"message":"…"}}`.
    static func nestedMessage(_ text: String) -> String? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end,
              let object = try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)) as? [String: Any] else { return nil }
        var current: [String: Any]? = object
        var found: String?
        while let value = current {
            if let message = value["message"] as? String, !message.isEmpty { found = message }
            current = value["error"] as? [String: Any]
        }
        return found
    }

    private static func clipped(_ text: String) -> String {
        let line = text.replacingOccurrences(of: "\n", with: " ")
        return line.count > 200 ? String(line.prefix(199)) + "…" : line
    }
}

/// An error that stands for a typed failure, such as one a provider's start or a resume ended with.
struct AgentFailureError: LocalizedError {
    var failure: AgentTurnFailure
    var errorDescription: String? { failure.message }
}
