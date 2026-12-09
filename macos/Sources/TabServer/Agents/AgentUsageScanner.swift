import Foundation
import SQLite3

/// Tokens and cost, by kind of token.
struct AgentUsageTotals: Codable, Sendable, Equatable {
    /// Input read at full price.
    var uncachedInput = 0
    /// Input read from the prompt cache.
    var cachedInput = 0
    /// Input written to a cache that lasts five minutes.
    var cacheCreation5m = 0
    /// Input written to a cache that lasts an hour.
    var cacheCreation1h = 0
    /// Output, reasoning included.
    var output = 0
    /// The part of `output` spent reasoning, where the provider says.
    var reasoning = 0
    /// What the provider said the requests cost, where it said.
    var costUSD = 0.0

    var tokens: Int { uncachedInput + cachedInput + cacheCreation5m + cacheCreation1h + output }
    var isEmpty: Bool { tokens == 0 && costUSD == 0 }

    static func += (a: inout Self, b: Self) {
        a.uncachedInput += b.uncachedInput; a.cachedInput += b.cachedInput
        a.cacheCreation5m += b.cacheCreation5m; a.cacheCreation1h += b.cacheCreation1h
        a.output += b.output; a.reasoning += b.reasoning; a.costUSD += b.costUSD
    }

    /// Each kind of token at its larger value: a record repeated as it streamed counts once, whole.
    func merged(_ other: Self) -> Self {
        Self(uncachedInput: max(uncachedInput, other.uncachedInput), cachedInput: max(cachedInput, other.cachedInput),
             cacheCreation5m: max(cacheCreation5m, other.cacheCreation5m), cacheCreation1h: max(cacheCreation1h, other.cacheCreation1h),
             output: max(output, other.output), reasoning: max(reasoning, other.reasoning), costUSD: max(costUSD, other.costUSD))
    }
}

/// One request's usage, as a provider's local history recorded it.
struct AgentUsageRecord: Codable, Sendable, Equatable {
    var provider: String
    var model: String
    var session: String
    var timestamp: Date
    var totals: AgentUsageTotals
    /// Records with the same key are one request, counted once.
    var key: String?
}

/// Usage added up by provider and model.
struct AgentUsageSummary: Sendable, Equatable {
    /// Totals by provider, then by model.
    var providers: [String: [String: AgentUsageTotals]] = [:]

    func total(_ provider: String) -> AgentUsageTotals {
        var sum = AgentUsageTotals()
        for totals in (providers[provider] ?? [:]).values { sum += totals }
        return sum
    }

    var total: AgentUsageTotals {
        var sum = AgentUsageTotals()
        for provider in providers.keys { sum += total(provider) }
        return sum
    }
}

/// Reads what local coding-agent CLIs recorded about their token use and cost, without changing
/// anything: Claude Code's and Codex's transcripts, Pi's sessions, and the SQLite stores of
/// OpenCode and Antigravity.
///
/// Scans are incremental. A transcript that only grew is read from where the last scan stopped;
/// one that shrank or was replaced is read again. A database is read again only when it or its
/// write-ahead log changed. The cursors and what each file held persist to `cacheURL`, so a
/// new server picks up where the last one stopped.
final class AgentUsageScanner: @unchecked Sendable {
    struct Roots: Sendable, Equatable {
        /// Claude Code's `projects` folders.
        var claude: [URL] = []
        /// Codex's `sessions` folders.
        var codex: [URL] = []
        /// Pi's `sessions` folders.
        var pi: [URL] = []
        /// Folders holding OpenCode's `opencode*.db`.
        var openCode: [URL] = []
        /// Antigravity's `conversations` folders of `.db` files.
        var antigravity: [URL] = []
    }

    /// Where each provider keeps its history, by default.
    static func defaultRoots(environment: [String: String], home: URL = URL(fileURLWithPath: NSHomeDirectory())) -> Roots {
        func folder(_ variable: String, _ fallback: String) -> URL {
            environment[variable].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: AgentProviderLaunch.expand($0)) }
                ?? home.appendingPathComponent(fallback)
        }
        var claude = [home.appendingPathComponent(".claude/projects")]
        if let configured = environment["CLAUDE_CONFIG_DIR"], !configured.isEmpty {
            for path in configured.split(separator: ",") {
                claude.append(URL(fileURLWithPath: AgentProviderLaunch.expand(String(path))).appendingPathComponent("projects"))
            }
        }
        let data = folder("XDG_DATA_HOME", ".local/share")
        return Roots(claude: claude,
                     codex: [folder("CODEX_HOME", ".codex").appendingPathComponent("sessions")],
                     pi: [folder("PI_CODING_AGENT_DIR", ".pi/agent").appendingPathComponent("sessions")],
                     openCode: [data.appendingPathComponent("opencode")],
                     antigravity: [home.appendingPathComponent(".gemini/antigravity/conversations"),
                                   home.appendingPathComponent(".antigravity/conversations")])
    }

    /// A transcript's or database's state at the last scan.
    struct Cursor: Codable, Sendable, Equatable {
        var provider: String
        /// The file's size, modification time and inode, and for a database its log's too.
        var fingerprint: String
        /// How far a transcript has been read: past its last complete line.
        var offset: UInt64 = 0
        var inode: UInt64 = 0
        var codex: CodexState?
        var piSession: String?
        var records: [AgentUsageRecord] = []
    }

    struct CodexState: Codable, Sendable, Equatable {
        var session = ""
        var model = ""
        var sawMeta = false
        var suppressingForkCopies = false
        var forkAnchor: Date?
        var ledgerActive = false
        var lastCumulative: [String: Int]?
        var lastSignature: String?
    }

    private struct Cache: Codable {
        var version = 1
        var files: [String: Cursor] = [:]
    }

    private let roots: Roots
    private let cacheURL: URL?
    private let lock = NSLock()
    private var cache = Cache()
    /// Transcripts larger than this are skipped: no real session is that large.
    static let maxFileBytes: UInt64 = 2 << 30
    /// How much of a transcript one read takes in.
    static let chunkBytes = 4 << 20

    init(roots: Roots, cacheURL: URL? = nil) {
        self.roots = roots
        self.cacheURL = cacheURL
        if let cacheURL, let data = try? Data(contentsOf: cacheURL), let saved = try? JSONDecoder.usage.decode(Cache.self, from: data),
           saved.version == 1 {
            cache = saved
        }
    }

    /// Scans what changed since the last scan and returns everything since `since` (all time when nil).
    @discardableResult
    func scan(since: Date? = nil) -> AgentUsageSummary {
        lock.withLock {
            var seen = Set<String>()
            for (provider, folders, suffix) in [("claude", roots.claude, ".jsonl"), ("codex", roots.codex, ".jsonl"), ("pi", roots.pi, ".jsonl")] {
                for file in Self.files(in: folders, suffix: suffix) {
                    seen.insert(file.path)
                    scanTranscript(file, provider: provider)
                }
            }
            for folder in roots.openCode {
                for file in Self.files(in: [folder], suffix: ".db", depth: 1)
                where file.lastPathComponent.range(of: #"^opencode(-[A-Za-z0-9_-]+)?\.db$"#, options: .regularExpression) != nil {
                    seen.insert(file.path)
                    scanDatabase(file, provider: "opencode", read: Self.openCodeRecords)
                }
            }
            for file in Self.files(in: roots.antigravity, suffix: ".db") {
                seen.insert(file.path)
                scanDatabase(file, provider: "antigravity", read: Self.antigravityRecords)
            }
            // A file that is gone takes its usage with it.
            cache.files = cache.files.filter { seen.contains($0.key) }
            persist()
            return Self.summarize(cache.files.values.flatMap(\.records), since: since)
        }
    }

    /// Adds up `records`, counting each key once with each kind of token at its largest.
    static func summarize(_ records: [AgentUsageRecord], since: Date? = nil) -> AgentUsageSummary {
        var keyed: [String: AgentUsageRecord] = [:]
        var loose: [AgentUsageRecord] = []
        for record in records where since.map({ record.timestamp >= $0 }) ?? true {
            guard let key = record.key else { loose.append(record); continue }
            if var existing = keyed[key] {
                existing.totals = existing.totals.merged(record.totals)
                keyed[key] = existing
            } else {
                keyed[key] = record
            }
        }
        var summary = AgentUsageSummary()
        for record in loose + keyed.values {
            summary.providers[record.provider, default: [:]][record.model, default: AgentUsageTotals()] += record.totals
        }
        return summary
    }

    private func persist() {
        guard let cacheURL, let data = try? JSONEncoder.usage.encode(cache) else { return }
        try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: cacheURL, options: .atomic)
    }

    // MARK: Files

    static func files(in folders: [URL], suffix: String, depth: Int = 8) -> [URL] {
        var result: [URL] = []
        for folder in folders {
            guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                                  options: [.skipsHiddenFiles]) else { continue }
            while let url = enumerator.nextObject() as? URL {
                if enumerator.level > depth { enumerator.skipDescendants(); continue }
                guard url.lastPathComponent.hasSuffix(suffix),
                      (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                result.append(url)
            }
        }
        return result.sorted { $0.path < $1.path }
    }

    private static func fileInfo(_ url: URL) -> (size: UInt64, modified: Double, inode: UInt64)? {
        var info = Darwin.stat()
        guard Darwin.lstat(url.path, &info) == 0 else { return nil }
        let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        return (UInt64(info.st_size), modified, UInt64(info.st_ino))
    }

    // MARK: Transcripts

    private func scanTranscript(_ url: URL, provider: String) {
        guard let info = Self.fileInfo(url), info.size <= Self.maxFileBytes else { return }
        let fingerprint = "\(info.size):\(info.modified):\(info.inode)"
        var cursor = cache.files[url.path] ?? Cursor(provider: provider, fingerprint: "")
        if cursor.fingerprint == fingerprint { return }
        // Replaced or cut short: read from the start.
        if cursor.inode != info.inode || info.size < cursor.offset {
            cursor = Cursor(provider: provider, fingerprint: "", inode: info.inode)
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: cursor.offset)
            var pending = Data()
            while true {
                let chunk = try handle.read(upToCount: Self.chunkBytes) ?? Data()
                if chunk.isEmpty { break }
                pending.append(chunk)
                guard let last = pending.lastIndex(of: 10) else { continue }
                let complete = pending[pending.startIndex ... last]
                for line in complete.split(separator: 10, omittingEmptySubsequences: true) {
                    cursor.records += parse(Data(line), provider: provider, cursor: &cursor)
                }
                cursor.offset += UInt64(complete.count)
                pending = Data(pending[pending.index(after: last)...])
            }
        } catch { return }
        cursor.fingerprint = fingerprint
        cursor.inode = info.inode
        cache.files[url.path] = cursor
    }

    private func parse(_ line: Data, provider: String, cursor: inout Cursor) -> [AgentUsageRecord] {
        // Most lines carry no usage; only those that mention it are decoded.
        guard line.range(of: Data("usage".utf8)) != nil || line.range(of: Data("token_count".utf8)) != nil
                || line.range(of: Data("session".utf8)) != nil || line.range(of: Data("turn_context".utf8)) != nil,
              let record = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return [] }
        switch provider {
        case "claude": return Self.claudeRecords(record)
        case "codex":
            var state = cursor.codex ?? CodexState()
            defer { cursor.codex = state }
            return Self.codexRecords(record, state: &state)
        default:
            var session = cursor.piSession ?? ""
            defer { cursor.piSession = session }
            return Self.piRecords(record, session: &session)
        }
    }

    static func count(_ value: Any?) -> Int {
        if let number = value as? NSNumber, number.doubleValue.isFinite { return max(0, number.intValue) }
        return 0
    }

    static func date(_ value: Any?) -> Date? {
        if let text = value as? String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
        }
        if let number = value as? NSNumber {
            let seconds = number.doubleValue > 1e11 ? number.doubleValue / 1000 : number.doubleValue
            return Date(timeIntervalSince1970: seconds)
        }
        return nil
    }

    // MARK: Claude Code

    static let claudeSyntheticModel = "<synthetic>"

    /// An assistant line's usage: its own, under `${message.id}:${requestId}`, and each advisor
    /// iteration's, on its own model.
    static func claudeRecords(_ record: [String: Any]) -> [AgentUsageRecord] {
        guard record["type"] as? String == "assistant", let message = record["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any], let timestamp = date(record["timestamp"]),
              let model = message["model"] as? String, !model.isEmpty, model != claudeSyntheticModel else { return [] }
        let messageID = message["id"] as? String
        let requestID = record["requestId"] as? String
        let key = messageID == nil && requestID == nil ? nil : "claude:\(messageID ?? ""):\(requestID ?? "")"
        let session = record["sessionId"] as? String ?? ""
        func totals(_ usage: [String: Any], cost: Any?) -> AgentUsageTotals {
            let hour = count((usage["cache_creation"] as? [String: Any])?["ephemeral_1h_input_tokens"])
            let creation = count(usage["cache_creation_input_tokens"])
            return AgentUsageTotals(uncachedInput: count(usage["input_tokens"]), cachedInput: count(usage["cache_read_input_tokens"]),
                                    cacheCreation5m: max(0, creation - hour), cacheCreation1h: hour,
                                    output: count(usage["output_tokens"]), reasoning: 0,
                                    costUSD: (cost as? NSNumber)?.doubleValue ?? 0)
        }
        var records = [AgentUsageRecord(provider: "claude", model: model, session: session, timestamp: timestamp,
                                        totals: totals(usage, cost: record["costUSD"]), key: key)]
        for (index, iteration) in ((usage["iterations"] as? [[String: Any]]) ?? []).enumerated()
        where iteration["type"] as? String == "advisor_message" {
            guard let advisor = iteration["model"] as? String, !advisor.isEmpty, advisor != claudeSyntheticModel else { continue }
            records.append(AgentUsageRecord(provider: "claude", model: advisor, session: session, timestamp: timestamp,
                                            totals: totals(iteration, cost: nil), key: key.map { "\($0):advisor:\(index)" }))
        }
        return records.filter { !$0.totals.isEmpty }
    }

    // MARK: Codex

    static let codexFields = ["input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens", "total_tokens"]
    /// Forks copy their parent's history in a burst; usage within a second of the last copy is a copy.
    static let forkCopyGap: TimeInterval = 1

    static func codexUsage(_ value: Any?) -> [String: Int]? {
        guard let raw = value as? [String: Any], raw["input_tokens"] != nil, raw["output_tokens"] != nil else { return nil }
        var usage: [String: Int] = [:]
        for field in codexFields { usage[field] = count(raw[field]) }
        if raw["total_tokens"] == nil { usage["total_tokens"] = usage["input_tokens"]! + usage["output_tokens"]! }
        guard usage["cached_input_tokens"]! <= usage["input_tokens"]!, usage["reasoning_output_tokens"]! <= usage["output_tokens"]! else { return nil }
        return usage
    }

    static func codexTotals(_ usage: [String: Int]) -> AgentUsageTotals {
        let cached = usage["cached_input_tokens"] ?? 0
        return AgentUsageTotals(uncachedInput: max(0, (usage["input_tokens"] ?? 0) - cached), cachedInput: cached,
                                output: usage["output_tokens"] ?? 0, reasoning: usage["reasoning_output_tokens"] ?? 0)
    }

    private static func isForkCopy(_ state: inout CodexState, at time: Date) -> Bool {
        guard state.suppressingForkCopies, let anchor = state.forkAnchor else { return false }
        if time.timeIntervalSince(anchor) < forkCopyGap {
            state.forkAnchor = time
            return true
        }
        state.suppressingForkCopies = false
        state.lastSignature = nil
        return false
    }

    /// A Codex rollout line: `token_usage_record`s are each one request, keyed by response; the
    /// older `token_count` events count their `last_token_usage` once per change of the running
    /// total. What a fork copied from its parent counts in the parent.
    static func codexRecords(_ record: [String: Any], state: inout CodexState) -> [AgentUsageRecord] {
        let payload = record["payload"] as? [String: Any] ?? [:]
        switch record["type"] as? String {
        case "session_meta":
            guard !state.sawMeta else { return [] }
            state.sawMeta = true
            state.session = payload["id"] as? String ?? payload["session_id"] as? String ?? state.session
            let spawned = ((payload["source"] as? [String: Any])?["subagent"] as? [String: Any])?["thread_spawn"] as? [String: Any]
            if payload["forked_from_id"] is String || spawned?["parent_thread_id"] is String, let time = date(record["timestamp"]) {
                state.suppressingForkCopies = true
                state.forkAnchor = time
            }
            return []
        case "turn_context":
            state.ledgerActive = false
            if let model = payload["model"] as? String, !model.isEmpty { state.model = model }
            return []
        case "token_usage_record":
            guard let time = date(record["timestamp"]), let usage = codexUsage(payload["usage"]), !state.model.isEmpty,
                  !isForkCopy(&state, at: time) else { return [] }
            state.ledgerActive = true
            let response = payload["response_id"] as? String
            return [AgentUsageRecord(provider: "codex", model: state.model, session: state.session, timestamp: time,
                                     totals: codexTotals(usage), key: response.map { "codex:\(state.session):\($0)" })]
        default:
            break
        }
        guard payload["type"] as? String == "token_count", let info = payload["info"] as? [String: Any],
              let time = date(record["timestamp"]), !state.model.isEmpty else { return [] }
        let last = codexUsage(info["last_token_usage"])
        let cumulative = codexUsage(info["total_token_usage"])
        if isForkCopy(&state, at: time) {
            if let cumulative { state.lastCumulative = cumulative }
            return []
        }
        // Identified requests already counted what this snapshot covers.
        if state.ledgerActive {
            if let cumulative { state.lastCumulative = cumulative }
            return []
        }
        guard let last, (last["input_tokens"] ?? 0) + (last["output_tokens"] ?? 0) > 0 else { return [] }
        if let cumulative {
            defer { state.lastCumulative = cumulative }
            if cumulative == state.lastCumulative { return [] }
        } else {
            let signature = codexFields.map { "\(last[$0] ?? 0)" }.joined(separator: ",")
            if signature == state.lastSignature { return [] }
            state.lastSignature = signature
        }
        return [AgentUsageRecord(provider: "codex", model: state.model, session: state.session, timestamp: time,
                                 totals: codexTotals(last), key: nil)]
    }

    // MARK: Pi

    /// A Pi session line: an assistant message's usage on `provider/model`, a usage entry's, or a
    /// compaction's or summary's on "Tools and summaries". Keyed by entry, time and model, as
    /// forks keep their parent's entry IDs.
    static func piRecords(_ record: [String: Any], session: inout String) -> [AgentUsageRecord] {
        let type = record["type"] as? String
        if type == "session" {
            session = record["id"] as? String ?? session
            return []
        }
        guard let id = record["id"] as? String, let timestampText = record["timestamp"], let time = date(timestampText) else { return [] }
        let source: [String: Any]
        switch type {
        case "message":
            guard let message = record["message"] as? [String: Any],
                  ["assistant", "toolResult"].contains(message["role"] as? String ?? "") else { return [] }
            source = message
        case "usage", "compaction", "branch_summary":
            source = record
        default:
            return []
        }
        guard let usage = source["usage"] as? [String: Any] else { return [] }
        let model: String
        if let provider = source["provider"] as? String, let name = (source["responseModel"] as? String) ?? (source["model"] as? String) {
            model = "\(provider)/\(name)"
        } else {
            model = "Tools and summaries"
        }
        let output = count(usage["output"])
        let cost = ((usage["cost"] as? [String: Any])?["total"] as? NSNumber)?.doubleValue ?? 0
        let totals = AgentUsageTotals(uncachedInput: count(usage["input"]), cachedInput: count(usage["cacheRead"]),
                                      cacheCreation5m: count(usage["cacheWrite"]), output: output,
                                      reasoning: min(output, count(usage["reasoning"])), costUSD: max(0, cost))
        guard !totals.isEmpty else { return [] }
        let stamp = timestampText as? String ?? "\(timestampText)"
        return [AgentUsageRecord(provider: "pi", model: model, session: session, timestamp: time, totals: totals,
                                 key: "pi:\(id):\(stamp):\(model)")]
    }

    // MARK: Databases

    private func scanDatabase(_ url: URL, provider: String, read: (OpaquePointer, String) -> [AgentUsageRecord]?) {
        guard let main = Self.fileInfo(url) else { return }
        let wal = Self.fileInfo(URL(fileURLWithPath: url.path + "-wal"))
        let fingerprint = "\(main.size):\(main.modified)/" + (wal.map { "\($0.size):\($0.modified)" } ?? "-")
        if cache.files[url.path]?.fingerprint == fingerprint { return }
        guard let records = Self.withReadOnly(url, { read($0, url.deletingPathExtension().lastPathComponent) }) else { return }
        cache.files[url.path] = Cursor(provider: provider, fingerprint: fingerprint, inode: main.inode, records: records)
    }

    /// Opens `url` read-only, waits at most 100 ms on a writer, and reads it in one transaction.
    static func withReadOnly<T>(_ url: URL, _ body: (OpaquePointer) -> T?) -> T? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)
        sqlite3_exec(db, "BEGIN", nil, nil, nil)
        defer { sqlite3_exec(db, "COMMIT", nil, nil, nil) }
        return body(db)
    }

    static func tables(_ db: OpaquePointer) -> Set<String> {
        Set(rows(db, "SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0.first as? String })
    }

    static func columns(_ db: OpaquePointer, _ table: String) -> Set<String> {
        Set(rows(db, "PRAGMA table_info(\(table))").compactMap { $0.count > 1 ? $0[1] as? String : nil })
    }

    /// Each row as its columns' values: text, integers, doubles, blobs as `Data`, null as `NSNull`.
    static func rows(_ db: OpaquePointer, _ sql: String) -> [[Any]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return [] }
        defer { sqlite3_finalize(statement) }
        var result: [[Any]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            var row: [Any] = []
            for index in 0 ..< sqlite3_column_count(statement) {
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER: row.append(Int(sqlite3_column_int64(statement, index)))
                case SQLITE_FLOAT: row.append(sqlite3_column_double(statement, index))
                case SQLITE_TEXT: row.append(String(cString: sqlite3_column_text(statement, index)))
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, index))
                    row.append(count == 0 ? Data() : Data(bytes: sqlite3_column_blob(statement, index), count: count))
                default: row.append(NSNull())
                }
            }
            result.append(row)
        }
        return result
    }

    // MARK: OpenCode

    /// OpenCode's assistant messages, from `message` or the newer `session_message`.
    static func openCodeRecords(_ db: OpaquePointer, _ name: String) -> [AgentUsageRecord]? {
        let tables = tables(db)
        guard tables.contains("message") || tables.contains("session_message") else { return nil }
        var records: [AgentUsageRecord] = []
        for table in ["message", "session_message"] where tables.contains(table) {
            let columns = columns(db, table)
            guard columns.contains("data") else { continue }
            let session = columns.contains("session_id") ? "session_id" : "NULL"
            let created = columns.contains("time_created") ? "time_created" : "NULL"
            for row in rows(db, "SELECT id, \(session), \(created), data FROM \(table)") {
                guard row.count == 4, let text = row[3] as? String,
                      let message = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { continue }
                if let role = message["role"] as? String, role != "assistant" { continue }
                let tokens = message["tokens"] as? [String: Any] ?? [:]
                let cache = tokens["cache"] as? [String: Any] ?? [:]
                let reference = message["model"] as? [String: Any]
                let model = (reference?["id"] as? String) ?? (reference?["modelID"] as? String) ?? (message["modelID"] as? String) ?? ""
                let time = date((message["time"] as? [String: Any])?["created"]) ?? date(row[2])
                guard !model.isEmpty, let time else { continue }
                let reasoning = count(tokens["reasoning"])
                let totals = AgentUsageTotals(uncachedInput: count(tokens["input"]), cachedInput: count(cache["read"]),
                                              cacheCreation5m: count(cache["write"]), output: count(tokens["output"]) + reasoning,
                                              reasoning: reasoning, costUSD: max(0, (message["cost"] as? NSNumber)?.doubleValue ?? 0))
                guard !totals.isEmpty else { continue }
                let id = (row[0] as? String) ?? (message["id"] as? String)
                records.append(AgentUsageRecord(provider: "opencode", model: model,
                                                session: (row[1] as? String) ?? (message["sessionID"] as? String) ?? "",
                                                timestamp: time, totals: totals, key: id.map { "opencode:\($0)" }))
            }
        }
        return records
    }

    // MARK: Antigravity

    /// Model names for the numeric IDs older records carry without a name.
    static let antigravityModels: [Int: String] = [
        246: "gemini-2.5-pro", 312: "gemini-2.5-flash", 333: "claude-sonnet-4-5", 340: "claude-haiku-4-5",
        1016: "gemini-3.1-pro", 1018: "gemini-3-flash-preview", 1402: "claude-opus-5-5", 1417: "gemini-4-argon",
        1427: "gemini-4-carbon", 1525: "gemini-4-hydrogen", 1532: "gemini-4-neon",
    ]

    /// Antigravity's generations: protobuf rows in `gen_metadata`, each with its usage.
    static func antigravityRecords(_ db: OpaquePointer, _ session: String) -> [AgentUsageRecord]? {
        guard tables(db).contains("gen_metadata") else { return [] }
        var records: [AgentUsageRecord] = []
        for (index, row) in rows(db, "SELECT data FROM gen_metadata ORDER BY rowid").enumerated() {
            guard let blob = row.first as? Data, let root = Protobuf.fields(blob), let data = root[1]?.first?.bytes.flatMap(Protobuf.fields),
                  let usageBytes = data[4]?.first?.bytes, let usage = Protobuf.fields(usageBytes) else { continue }
            let names = [data[19]?.first?.text, data[21]?.first?.text].compactMap { $0 }.map(antigravityModelName)
            let modelID = usage[1]?.first?.varint ?? data[3]?.first?.varint ?? 0
            let model = names.first { $0.hasPrefix("gemini-") || $0.hasPrefix("claude-") || $0.hasPrefix("gpt-") }
                ?? names.first { !$0.isEmpty } ?? antigravityModels[Int(modelID)] ?? "unknown"
            let stamp = data[9]?.first?.bytes.flatMap(Protobuf.fields)?[4]?.first?.bytes.flatMap(Protobuf.fields)
            let seconds = stamp?[1]?.first?.varint ?? 0
            let time = seconds > 0 ? Date(timeIntervalSince1970: Double(seconds) + Double(stamp?[2]?.first?.varint ?? 0) / 1e9) : Date(timeIntervalSince1970: 0)
            func value(_ field: Int) -> Int { Int(usage[field]?.first?.varint ?? 0) }
            let output = max(value(3), value(9) + value(10))
            let totals = AgentUsageTotals(uncachedInput: value(2), cachedInput: value(5), cacheCreation5m: value(4),
                                          output: output, reasoning: min(output, value(9)))
            guard !totals.isEmpty else { continue }
            let id = [11, 12, 7].lazy.compactMap { usage[$0]?.first?.text }.first { !$0.isEmpty }
            records.append(AgentUsageRecord(provider: "antigravity", model: model, session: session, timestamp: time, totals: totals,
                                            key: id.map { "antigravity:\($0)" } ?? "antigravity:\(session):\(index)"))
        }
        return records
    }

    static func antigravityModelName(_ name: String) -> String {
        var normalized = name.lowercased().trimmingCharacters(in: .whitespaces)
        if let open = normalized.lastIndex(of: "("), normalized.hasSuffix(")") {
            normalized = normalized[..<open].trimmingCharacters(in: .whitespaces) + "-" + normalized[normalized.index(after: open) ..< normalized.index(before: normalized.endIndex)]
        }
        return normalized.replacingOccurrences(of: " ", with: "-")
    }
}

/// Just enough protobuf to read Antigravity's usage: varints and length-delimited fields.
enum Protobuf {
    struct Value {
        var varint: UInt64?
        var bytes: Data?
        var text: String? { bytes.flatMap { String(data: $0, encoding: .utf8) } }
    }

    /// Fields by number; nil when the bytes aren't a well-formed message.
    static func fields(_ data: Data) -> [Int: [Value]]? {
        let bytes = [UInt8](data)
        var index = 0
        var result: [Int: [Value]] = [:]
        func varint() -> UInt64? {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while index < bytes.count, shift < 64 {
                let byte = bytes[index]
                index += 1
                value |= UInt64(byte & 0x7f) << shift
                if byte & 0x80 == 0 { return value }
                shift += 7
            }
            return nil
        }
        while index < bytes.count {
            guard let key = varint() else { return nil }
            let field = Int(key >> 3)
            guard field > 0 else { return nil }
            switch key & 7 {
            case 0:
                guard let value = varint() else { return nil }
                result[field, default: []].append(Value(varint: value))
            case 1:
                guard index + 8 <= bytes.count else { return nil }
                index += 8
            case 2:
                guard let length = varint(), length <= UInt64(bytes.count - index) else { return nil }
                result[field, default: []].append(Value(bytes: Data(bytes[index ..< index + Int(length)])))
                index += Int(length)
            case 5:
                guard index + 4 <= bytes.count else { return nil }
                index += 4
            default:
                return nil
            }
        }
        return result
    }
}

private extension JSONEncoder {
    static var usage: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }
}

private extension JSONDecoder {
    static var usage: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}
