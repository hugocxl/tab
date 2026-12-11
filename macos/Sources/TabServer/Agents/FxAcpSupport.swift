import Foundation
import TabCore
import TabProtocol

// Vercel's fx (`fx acp`), run as an ACP agent. Behavioral reference: the provider source's
// packages/provider-fx (acpSupport, adapter, status, skills, maintenance), checked against
// fx 0.0.13 to 0.0.18. Everything here is pure apart from the probes, which run fx's own
// commands and never `fx acp`: every fx session is saved under `~/.fx` and ACP gives no way
// to delete one.

enum FxAcp {
    static let providerConfigID = "provider"
    static let modelConfigID = "model"
    static let modeConfigID = "mode"
    static let effortConfigID = "effort"
    static let defaultEffort = "medium"
    /// Tab's model ID for what fx would start a session on by itself.
    static let defaultModelSlug = "default"
    /// fx 0.0.14+; fx 0.0.13 has no such mode.
    static let fullAccessMode = "full-access"
    /// fx inherits the user's `~/.fx/mcp.json` servers only when session setup asks for them.
    static let sessionMeta: [String: Any] = ["fx": ["profileMcpServers": true]]
    /// Marks a `session/prompt` that joins the running turn, on fx 0.0.18+.
    static let steerMeta: [String: Any] = ["fx": ["steer": true]]
    static let latestReleaseURL = URL(string: "https://releases.fx.sh/latest.txt")!
    static let homebrewFormula = "fx-agent"
    static let effortLevels = ["low", "medium", "high", "xhigh", "max"]

    struct Backend: Equatable, Sendable {
        var id: String
        var name: String
        var login: String?
    }

    /// fx's built-in backends, in the order its `provider` option lists them.
    static let builtInBackends = [
        Backend(id: "gateway", name: "Vercel AI Gateway", login: "fx login"),
        Backend(id: "codex", name: "Codex subscription", login: "fx login codex"),
        Backend(id: "grok", name: "Grok subscription", login: "fx login grok"),
    ]

    // MARK: Recognizing fx

    /// Whether the executable is fx: `fx`, run with `acp`, or a path ending in it.
    static func isFx(executable: String?, arguments: [String] = [], agentName: String? = nil) -> Bool {
        if agentName?.lowercased() == "fx" { return true }
        guard let executable, !executable.isEmpty else { return false }
        let name = (executable as NSString).lastPathComponent.lowercased()
        return name == "fx" && (arguments.isEmpty || arguments.first == "acp")
    }

    static func isFx(_ config: AgentProviderConfig) -> Bool {
        config.kind == .acp && isFx(executable: config.executable, arguments: config.arguments)
    }

    // MARK: Modes

    /// fx's mode for an access mode: Supervised asks, Standard runs fx's automatic review,
    /// Full access its `full-access`.
    static func mode(for access: AgentAccessMode) -> String {
        switch access {
        case .ask: "ask"
        case .standard: "auto"
        case .fullAccess: fullAccessMode
        }
    }

    /// fx's ID for a requested mode, the first advertised match: fx 0.0.13 calls automatic
    /// review `code`, later fx `auto`. Nil when fx doesn't advertise it.
    static func modeID(_ requested: String, advertised: [String]) -> String? {
        let candidates = requested == "auto" || requested == "code" ? ["auto", "code"] : [requested]
        return candidates.first(where: advertised.contains)
    }

    /// Whether the mode must be written: fx 0.0.13 reports `ask` on a new or loaded session
    /// but enforces its saved default until a client writes the mode, so the first write
    /// after a session opens goes out even when it matches.
    static func needsModeWrite(target: String, current: String?, firstWrite: Bool) -> Bool {
        firstWrite || target != current
    }

    // MARK: Models

    /// fx backend IDs never contain `:`, so the first one ends the backend.
    static func slug(backend: String, model: String) -> String { "\(backend):\(model)" }

    /// A model slug's backend and model; a slug without a known backend is a model of the
    /// session's current backend.
    static func parse(_ slug: String, backends: [String]) -> (backend: String?, model: String) {
        guard let colon = slug.firstIndex(of: ":"), colon > slug.startIndex else { return (nil, slug) }
        let backend = String(slug[..<colon])
        return backends.contains(backend) ? (backend, String(slug[slug.index(after: colon)...])) : (nil, slug)
    }

    /// The writes that select `requested`, in order: the backend first, since fx's model
    /// list changes with it, then the model. `rollback` restores the backend and model the
    /// session had, for a model write that fails after the backend changed.
    struct SelectionPlan: Equatable {
        var writes: [Write]
        var rollback: [Write]
        struct Write: Equatable {
            var id: String
            var value: String
        }
    }

    static func selectionPlan(_ requested: String?, options: AcpSessionOptions,
                              defaultChoice: (backend: String?, model: String)?) -> SelectionPlan {
        let backendOption = options.option(providerConfigID)
        let backends = backendOption?.choices.map(\.id) ?? []
        let trimmed = requested?.trimmingCharacters(in: .whitespaces) ?? ""
        let isDefault = trimmed.isEmpty || trimmed == defaultModelSlug
        guard let target = isDefault ? defaultChoice : parse(trimmed, backends: backends) else { return SelectionPlan(writes: [], rollback: []) }
        var writes: [SelectionPlan.Write] = []
        var rollback: [SelectionPlan.Write] = []
        let canSelectBackend = target.backend == nil || target.backend == backendOption?.current
            || backends.contains(target.backend ?? "")
        if let backend = target.backend, canSelectBackend, let option = backendOption, backend != option.current {
            writes.append(.init(id: providerConfigID, value: backend))
            if let original = option.current { rollback.append(.init(id: providerConfigID, value: original)) }
            if let model = options.option(modelConfigID)?.current { rollback.append(.init(id: modelConfigID, value: model)) }
        }
        if isDefault && !canSelectBackend { return SelectionPlan(writes: writes, rollback: rollback) }
        if target.model != options.option(modelConfigID)?.current || !writes.isEmpty {
            writes.append(.init(id: modelConfigID, value: target.model))
        }
        return SelectionPlan(writes: writes, rollback: rollback)
    }

    /// The effort to write when the person chose none: fx's `medium`, where offered.
    static func effortDefault(requested: String?, options: AcpSessionOptions) -> String? {
        guard requested == nil, let option = options.configOptions.first(where: { $0.id == effortConfigID && $0.type == "select" }),
              option.current != defaultEffort, option.choices.contains(where: { $0.id == defaultEffort }) else { return nil }
        return defaultEffort
    }

    // MARK: Steering

    /// fx 0.0.18+ advertises `agentCapabilities._meta.fx.steering`; a prompt marked
    /// `fx.steer` then joins the running turn. Text only: fx restarts a turn steered with files.
    static func steers(_ initialized: [String: Any]?) -> Bool {
        let meta = (initialized?["agentCapabilities"] as? [String: Any])?["_meta"] as? [String: Any]
        return (meta?["fx"] as? [String: Any])?["steering"] as? Bool == true
    }

    // MARK: Subagents and cancellation

    /// A `subagent` call's outcome. fx clips every tool result to 199 bytes, so a long reply
    /// arrives as cut-off `{"ok":…,"result":"…` JSON: the readable part is kept and the cut marked.
    static func subagentOutcome(_ text: String) -> (ok: Bool, result: String?)? {
        if let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any], let ok = json["ok"] as? Bool {
            return (ok, json["result"] as? String)
        }
        guard let match = text.range(of: #"^\{"ok":(true|false),"result":"((?:[^"\\]|\\.)*)"#, options: .regularExpression) else { return nil }
        let head = String(text[match])
        let ok = head.hasPrefix(#"{"ok":true"#)
        let fragmentStart = head.range(of: #","result":""#)!.upperBound
        var fragment = String(head[fragmentStart...])
        let cut = match.upperBound == text.endIndex || text[match.upperBound] != "\""
        func decode(_ value: String) -> String? {
            (try? JSONSerialization.jsonObject(with: Data("\"\(value)\"".utf8), options: [.fragmentsAllowed])) as? String
        }
        var decoded = decode(fragment)
        if decoded == nil {
            // A cut inside an escape: drop the partial escape and try again.
            if let range = fragment.range(of: #"\\u[0-9a-fA-F]{0,3}$|\\$"#, options: .regularExpression) {
                fragment.removeSubrange(range)
                decoded = decode(fragment)
            }
        }
        return (ok, decoded.map { cut ? $0 + "…" : $0 })
    }

    /// The `subagent` call's task, flat or under `request`, as fx 0.0.14 wrapped it.
    static func subagentTask(_ rawInput: Any?) -> String? {
        guard var input = rawInput as? [String: Any] else { return nil }
        if let request = input["request"] as? [String: Any] { input = request }
        switch input["action"] as? String {
        case "run": return input["task"] as? String
        case "message": return input["message"] as? String
        default: return nil
        }
    }

    /// Whether a tool call update is fx saying the call was cancelled, rather than that it
    /// failed: its first text is `Cancelled` or a `Cancelled` error, or the command ended
    /// with no exit code, signal or timeout and `termination_indeterminate`, without an error.
    static func toolCallWasCancelled(_ update: [String: Any]) -> Bool {
        let texts = (update["content"] as? [[String: Any]] ?? []).map { ($0["content"] as? [String: Any])?["text"] as? String }
        if let first = texts.first ?? nil {
            if first.range(of: #"^Cancelled\.?$"#, options: .regularExpression) != nil { return true }
            if let json = (try? JSONSerialization.jsonObject(with: Data(first.utf8))) as? [String: Any],
               let error = json["error"] as? [String: Any],
               error["code"] as? String == "Cancelled" || (error["details"] as? [String: Any])?["error"] as? String == "Cancelled" {
                return true
            }
        }
        guard let result = (update["command_result"] ?? (update["rawOutput"] as? [String: Any])?["command_result"]) as? [String: Any],
              result["exit_code"] is NSNull, result["signal"] is NSNull,
              result["timed_out"] as? Bool == false, result["termination_indeterminate"] as? Bool == true else { return false }
        // fx also says indeterminate for a real failure, whose error JSON can be clipped.
        return texts.allSatisfy { $0.map { $0.range(of: #"^\s*\{\s*"error"\s*:"#, options: .regularExpression) == nil } ?? true }
    }

    // MARK: Status and models

    /// `fx status --json`: `auth` names the login method, `missing` when signed out;
    /// `model_source` names a backend other than the gateway.
    struct Status: Equatable {
        var auth: String?
        var authHelp: String?
        var model: String?
        var modelSource: String?
        /// The ACP session modes, from fx 0.0.14; nil from 0.0.13.
        var modes: [String]?

        /// Signed in, signed out, or unknown (nil).
        var signedIn: Bool? {
            guard let auth = auth?.trimmingCharacters(in: .whitespaces), !auth.isEmpty else { return nil }
            return auth != "missing"
        }
    }

    static func status(_ data: Data) -> Status? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return Status(auth: json["auth"] as? String, authHelp: json["auth_help"] as? String, model: json["model"] as? String,
                      modelSource: json["model_source"] as? String,
                      modes: (json["modes"] as? [[String: Any]])?.compactMap { $0["id"] as? String })
    }

    /// `fx models --json`: `{"ids": [...]}`.
    static func models(_ data: Data) -> [String]? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let ids = json["ids"] as? [Any] else { return nil }
        return ids.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The backend `model_source` names: a built-in one by its label, a configured endpoint by its ID.
    static func backendID(modelSource: String?) -> String {
        guard let source = modelSource?.trimmingCharacters(in: .whitespaces), !source.isEmpty else { return "gateway" }
        return builtInBackends.first { $0.name == source }?.id ?? source
    }

    /// fx's profile: `FX_HOME`, else `~/.fx`.
    static func profileDirectory(environment: [String: String]) -> URL? {
        if let home = environment["FX_HOME"]?.trimmingCharacters(in: .whitespaces), !home.isEmpty { return URL(fileURLWithPath: home) }
        guard let home = environment["HOME"]?.trimmingCharacters(in: .whitespaces), !home.isEmpty else { return nil }
        return URL(fileURLWithPath: home).appendingPathComponent(".fx")
    }

    /// Configured endpoints: the `providers` keys of the profile's `settings.json`, by fx's
    /// own ID rule, without the built-in names.
    static func configuredBackends(settings data: Data) -> [String] {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let providers = json["providers"] as? [String: Any] else { return [] }
        let reserved = Set(builtInBackends.map(\.id))
        return providers.keys.filter { $0.range(of: #"^[A-Za-z][\w-]*$"#, options: .regularExpression) != nil && !reserved.contains($0.lowercased()) }
            .sorted()
    }

    /// What probing fx found: the default model and each backend's sign-in and models.
    struct Probe: Equatable {
        struct BackendProbe: Equatable {
            var backend: Backend
            var signedIn: Bool?
            var signInHint: String
            var models: [String]?
        }
        var defaultModel: String?
        var defaultBackend: String
        var backends: [BackendProbe]
        var fullAccess: Bool
    }

    typealias Runner = (_ arguments: [String], _ environment: [String: String]) -> Data?

    /// Probes fx: `fx status --json` for the default, then, for each built-in and configured
    /// backend, `FX_PROVIDER=<id> FX_MODEL=default fx status --json` and `fx models --json`.
    static func probe(environment: [String: String], run: Runner) -> Probe? {
        guard let statusData = run(["status", "--json"], environment), let status = status(statusData) else { return nil }
        var backends = builtInBackends
        if let profile = profileDirectory(environment: environment),
           let data = try? Data(contentsOf: profile.appendingPathComponent("settings.json")) {
            backends += configuredBackends(settings: data).map { Backend(id: $0, name: $0, login: nil) }
        }
        let probes = backends.map { backend -> Probe.BackendProbe in
            var env = environment
            env["FX_PROVIDER"] = backend.id
            env["FX_MODEL"] = defaultModelSlug
            let backendStatus = run(["status", "--json"], env).flatMap(FxAcp.status)
            let signedIn = backendStatus?.signedIn
            let models = signedIn == false ? nil : run(["models", "--json"], env).flatMap(FxAcp.models)
            let hint = backend.login.map { "Signed out. Run \($0) on this Mac." }
                ?? backendStatus?.authHelp.flatMap { $0.isEmpty ? nil : $0 } ?? "fx has no credential for this backend."
            return .init(backend: backend, signedIn: signedIn, signInHint: hint, models: models)
        }
        return Probe(defaultModel: status.model.flatMap { $0.isEmpty ? nil : $0 },
                     defaultBackend: backendID(modelSource: status.modelSource), backends: probes,
                     fullAccess: status.modes?.contains(fullAccessMode) ?? false)
    }

    /// The model menu: Default, then every signed-in backend's models as `backend:model`,
    /// each with fx's effort levels, `medium` by default.
    static func descriptors(_ probe: Probe) -> [AgentModelDescriptor] {
        let efforts = effortLevels.map(AgentReasoningEffort.init(rawValue:))
        let medium = AgentReasoningEffort(rawValue: defaultEffort)
        var result = [AgentModelDescriptor(id: defaultModelSlug, title: probe.defaultModel.map { "Default (\($0))" } ?? "Default",
                                           reasoningEfforts: efforts, defaultReasoningEffort: medium, isDefault: true)]
        var seen: Set<String> = [defaultModelSlug]
        for backend in probe.backends where backend.signedIn != false {
            for model in backend.models ?? [] {
                let id = slug(backend: backend.backend.id, model: model)
                guard seen.insert(id).inserted else { continue }
                let descriptor = AgentModelDescriptor(id: id, title: "\(model) (\(backend.backend.name))", reasoningEfforts: efforts,
                                                      defaultReasoningEffort: medium, isDefault: false)
                guard (try? AgentModelCatalogReply(models: [descriptor]).validate()) != nil else { continue }
                result.append(descriptor)
                if result.count == AgentModelCatalogReply.maxModels { return result }
            }
        }
        return result
    }

    /// The model catalog from fx's own commands. Empty when fx can't be read.
    static func discoverModels(executable: String, prefix: [String], directory: String,
                               environment: [String: String], timeout: TimeInterval) async -> AgentModelCatalogReply {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let probe = FxAcp.probe(environment: environment) { arguments, environment in
                    guard let output = try? ProcessRunner.run(executable, prefix + arguments, directory: directory,
                                                              environment: environment, timeout: timeout),
                          output.succeeded else { return nil }
                    return output.stdout
                }
                guard let probe else { return continuation.resume(returning: .init(models: [])) }
                continuation.resume(returning: .init(models: descriptors(probe), source: "live"))
            }
        }
    }

    // MARK: Updates

    /// fx's stable version from `latest.txt`: `0.0.18` or `v0.0.18`.
    static func latestVersion(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: #"^v?(\d+\.\d+\.\d+)$"#, options: .regularExpression) else { return nil }
        let value = String(trimmed[range])
        return value.hasPrefix("v") ? String(value.dropFirst()) : value
    }

    /// How fx updates: Homebrew's `fx-agent` formula through Homebrew (nil, so the generic
    /// detection finds it), another formula or a Nix or mise install by hand, and fx's own
    /// installer with `fx upgrade`, checked against `latest.txt`.
    static func installation(path: String, resolved: String) -> AgentProviderInstallation? {
        let paths = [path, resolved]
        if paths.contains(where: { $0.hasPrefix("/nix/store/") || $0.contains("/mise/installs/") }) { return .manual }
        if let range = resolved.range(of: #"/Cellar/[^/]+/"#, options: .regularExpression) {
            let formula = resolved[range].split(separator: "/").last.map(String.init)
            return formula == homebrewFormula ? nil : .manual
        }
        return .native(executable: path, arguments: ["upgrade"], environment: [:], latest: .fxRelease)
    }
}

// MARK: - Skills

/// fx's skills, found the way fx 0.0.13 finds them (`src/builtins/skills.zig`): each
/// directory from the workspace up to, not including, the home folder, then fx's managed
/// root, then the home roots. No `fx acp` session starts for a composer menu.
enum FxSkills {
    struct Skill: Equatable {
        var name: String
        var description: String?
        var path: String
        var scope: String
    }

    private struct Root {
        var relative: String
        var rank: Int
        var followsLinks = true
    }

    private static let workspaceRoots = [
        Root(relative: ".fx/skills", rank: 1), Root(relative: "skills", rank: 1),
        Root(relative: ".opencode/skills", rank: 2), Root(relative: ".codex/skills", rank: 2),
        Root(relative: ".claude/skills", rank: 2), Root(relative: ".agents/skills", rank: 2), Root(relative: ".claw/skills", rank: 2),
    ]
    private static let homeRoots = [
        Root(relative: ".fx/skills", rank: 0, followsLinks: false),
        Root(relative: ".config/opencode/skills", rank: 2), Root(relative: ".codex/skills", rank: 2),
        Root(relative: ".claude/skills", rank: 2), Root(relative: ".agents/skills", rank: 2), Root(relative: ".claw/skills", rank: 2),
    ]
    static let maxFrontmatterBytes = 64 * 1024
    static let maxNameBytes = 256

    /// The skills fx offers in `cwd`, each name once, in fx's menu order.
    static func discover(cwd: URL, home: URL) -> [Skill] {
        var roots: [(directory: URL, scope: String, rank: Int, followsLinks: Bool)] = []
        var current = cwd.standardizedFileURL
        let homePath = home.standardizedFileURL.path
        while current.path != homePath, current.path != "/" {
            for root in workspaceRoots {
                roots.append((current.appendingPathComponent(root.relative), "project", root.rank, root.followsLinks))
            }
            current = current.deletingLastPathComponent().standardizedFileURL
        }
        for root in homeRoots { roots.append((home.appendingPathComponent(root.relative), "user", root.rank, root.followsLinks)) }
        let ordered = roots.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element)
        var seen = Set<String>()
        var skills: [Skill] = []
        let fm = FileManager.default
        for root in ordered {
            guard let names = try? fm.contentsOfDirectory(atPath: root.directory.path) else { continue }
            for folder in names.sorted(by: { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }) where !folder.hasPrefix(".") {
                let url = root.directory.appendingPathComponent(folder)
                let attributes = try? fm.attributesOfItem(atPath: url.path)
                if attributes?[.type] as? FileAttributeType == .typeSymbolicLink, !root.followsLinks { continue }
                let file = url.appendingPathComponent("SKILL.md")
                guard let data = try? Data(contentsOf: file),
                      let metadata = parse(decode(data), folder: folder), seen.insert(metadata.name).inserted else { continue }
                skills.append(Skill(name: metadata.name, description: metadata.description, path: file.path, scope: root.scope))
            }
        }
        return skills
    }

    /// fx reads bytes: invalid UTF-8 in a line makes it end in a NUL, which the parser refuses.
    static func decode(_ data: Data) -> String {
        data.split(separator: 0x0A, omittingEmptySubsequences: false).map { line in
            String(data: Data(line), encoding: .utf8) ?? String(decoding: line, as: UTF8.self) + "\0"
        }.joined(separator: "\n")
    }

    private static func trimSpaceTab(_ value: Substring) -> String {
        String(value.drop { $0 == " " || $0 == "\t" }.reversed().drop { $0 == " " || $0 == "\t" }.reversed())
    }

    private static func hasControlByte(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// fx's `parseRecognizedValue`: one quoted or bare scalar, no YAML.
    private static func recognized(_ raw: String) -> String? {
        if raw.hasPrefix("|") || raw.hasPrefix(">") { return nil }
        let quoted = raw.hasPrefix("'") || raw.hasPrefix("\"") || raw.hasSuffix("'") || raw.hasSuffix("\"")
        guard quoted else { return raw }
        guard raw.count >= 2, raw.first == raw.last else { return nil }
        return String(raw.dropFirst().dropLast())
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= maxNameBytes && !hasControlByte(name) && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\\")
    }

    /// Reads a SKILL.md as fx 0.0.13 does: a line-based header, not YAML. No frontmatter names
    /// the skill by its folder; unreadable frontmatter skips it.
    static func parse(_ contents: String, folder: String) -> (name: String, description: String?)? {
        guard contents.hasPrefix("---\n") || contents.hasPrefix("---\r\n") || contents == "---" else {
            return validName(folder) ? (folder, nil) : nil
        }
        let openingLength = contents.hasPrefix("---\r\n") ? 5 : contents == "---" ? 3 : 4
        let lines = String(contents.dropFirst(openingLength)).components(separatedBy: "\n")
        func unterminated(_ index: Int) -> Bool { index == lines.count - 1 }
        guard let closing = lines.indices.first(where: { index in
            (unterminated(index) ? lines[index] : (lines[index].hasSuffix("\r") ? String(lines[index].dropLast()) : lines[index])) == "---"
        }) else { return nil }
        let headerBytes = openingLength + lines[...closing].joined(separator: "\n").utf8.count + (unterminated(closing) ? 0 : 1)
        guard headerBytes <= maxFrontmatterBytes else { return nil }
        let header = lines[..<closing].map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        var name: String?
        var description: String?
        var sawName = false, sawDescription = false, previousRecognized = false
        var index = 0
        while index < header.count {
            defer { index += 1 }
            let line = header[index]
            let trimmed = trimSpaceTab(Substring(line))
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if previousRecognized, line.first == " " || line.first == "\t" { return nil }
            previousRecognized = false
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimSpaceTab(trimmed[..<colon])
            let raw = trimSpaceTab(trimmed[trimmed.index(after: colon)...])
            if key == "name" {
                if sawName { return nil }
                sawName = true
                guard let value = recognized(raw) else { return nil }
                name = value
                previousRecognized = true
            } else if key == "description" {
                if sawDescription { return nil }
                sawDescription = true
                if [">", ">-", "|"].contains(raw) {
                    var block: [String?] = []
                    var baseIndent: Int?
                    while index + 1 < header.count {
                        let next = header[index + 1]
                        if trimSpaceTab(Substring(next)).isEmpty { block.append(nil); index += 1; continue }
                        let indent = next.prefix { $0 == " " }.count
                        if next.dropFirst(indent).first == "\t" { return nil }
                        if indent == 0 { break }
                        if let base = baseIndent, indent < base { return nil }
                        baseIndent = baseIndent ?? indent
                        let content = String(next.dropFirst(baseIndent ?? indent))
                        if hasControlByte(content) { return nil }
                        block.append(content)
                        index += 1
                    }
                    description = blockDescription(block, style: raw)
                } else {
                    guard let value = recognized(raw), !hasControlByte(value) else { return nil }
                    description = value
                    previousRecognized = true
                }
            }
        }
        guard let name, validName(name) else { return nil }
        return (name, description.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// `|` keeps line breaks; `>` and `>-` join neighbouring lines with a space and turn a blank line into a break.
    private static func blockDescription(_ lines: [String?], style: String) -> String {
        guard let last = lines.lastIndex(where: { $0 != nil }) else { return "" }
        var text = ""
        for index in 0...last {
            let line = lines[index]
            if index > 0 { text += style != "|" && lines[index - 1] != nil && line != nil ? " " : "\n" }
            text += line ?? ""
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
