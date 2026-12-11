import Foundation
import TabCore
import TabProtocol

/// Writes short text, such as commit messages, pull requests, branch names and conversation
/// titles, with the person's own coding agent: one non-interactive run in the repository's folder
/// of the first enabled provider that can do it, Claude Code first.
///
/// Each kind of text has a JSON shape (`{subject, body, branch?}` for a commit, `{title, body}`
/// for a pull request). Claude Code and Codex are held to it by their own schema options; Pi,
/// OpenCode and Agent Client Protocol agents are asked for it, and an answer that isn't JSON is
/// read as plain text instead.
struct AgentTextWriter: Sendable {
    let providers: AgentProviderStore
    var timeout: TimeInterval = 120
    /// How commit messages are written.
    var commitPolicy: CommitPolicy = .repoConventions

    /// What the agent reads beside the instructions is cut to this many bytes.
    static let inputLimit = 96 * 1024

    /// The kinds of text Tab drafts.
    enum Kind: String, Sendable, CaseIterable {
        case commitMessage, pullRequest, branchName, threadTitle
    }

    /// How a commit message is written.
    enum CommitPolicy: Sendable, Equatable {
        /// A plain imperative subject and an optional body.
        case `default`
        /// `type(scope): subject`, as Conventional Commits has it.
        case conventionalCommits
        /// Whatever the repository's recent commits show.
        case repoConventions
        /// The person's own instructions.
        case custom(String)
    }

    /// What the agent drafted.
    struct Draft: Sendable, Equatable {
        /// A commit's subject, a pull request's title, a branch name or a conversation title.
        var title: String
        var body: String
        /// The branch a commit suggests, when it suggests one.
        var branch: String?

        var gitDraft: GitDraft { GitDraft(title: title, body: body) }
    }

    // MARK: Instructions and schemas

    static func instructions(_ kind: Kind, policy: CommitPolicy = .repoConventions, template: String? = nil) -> String {
        let json = "Answer with only a JSON object matching this schema, without code fences: \(schemaText(kind))."
        switch kind {
        case .commitMessage:
            let style: String
            switch policy {
            case .default:
                style = "Write the subject in the imperative mood."
            case .conventionalCommits:
                style = "Follow Conventional Commits: the subject is `type(optional scope): description`, with a type such as feat, fix, docs, refactor, test or chore."
            case .repoConventions:
                style = "Follow the conventions the repository's recent commits show; if they show none, write the subject in the imperative mood."
            case .custom(let text):
                style = "Follow these instructions: \(text.trimmingCharacters(in: .whitespacesAndNewlines))"
            }
            return """
                Write a git commit message for the diff on standard input. \(style) The subject is at most 72 \
                characters. The body explains the change when it needs explaining, wrapped at 72 characters, and is \
                empty otherwise. `branch` is a short kebab-case branch name for the change. \(json)
                """
        case .pullRequest:
            var text = """
                Write a GitHub pull request for the branch whose commits and diff are on standard input. The title is \
                at most 72 characters. The body is concise Markdown: what changed and why, with a short list of notable \
                changes.
                """
            if let template, !template.isEmpty {
                text += " Fill in the repository's pull request template for the body:\n\n\(template)\n\n"
            }
            return text + " " + json
        case .branchName:
            return "Name a git branch for the work described on standard input: lowercase, kebab-case, at most 48 characters, with no prefix. \(json)"
        case .threadTitle:
            return "Title the conversation whose first message is on standard input in at most 6 words, in sentence case, with no punctuation at the end. \(json)"
        }
    }

    static func schema(_ kind: Kind) -> [String: Any] {
        func string(_ description: String) -> [String: Any] { ["type": "string", "description": description] }
        let properties: [String: Any]
        let required: [String]
        switch kind {
        case .commitMessage:
            properties = ["subject": string("The subject line"), "body": string("The body, or an empty string"),
                          "branch": string("A kebab-case branch name")]
            required = ["subject", "body", "branch"]
        case .pullRequest:
            properties = ["title": string("The title"), "body": string("The Markdown description")]
            required = ["title", "body"]
        case .branchName:
            properties = ["branch": string("The branch name")]
            required = ["branch"]
        case .threadTitle:
            properties = ["title": string("The title")]
            required = ["title"]
        }
        return ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
    }

    static func schemaText(_ kind: Kind) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: schema(kind), options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// The repository's pull request template, from the places GitHub looks, cut to 8 KB.
    static func pullRequestTemplate(directory: String) -> String? {
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        let candidates = [".github/pull_request_template.md", ".github/PULL_REQUEST_TEMPLATE.md", "pull_request_template.md",
                          "PULL_REQUEST_TEMPLATE.md", "docs/pull_request_template.md", "docs/PULL_REQUEST_TEMPLATE.md"]
        for path in candidates {
            let url = root.appendingPathComponent(path)
            // A template that links out of the repository isn't the repository's.
            guard url.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/"),
                  let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            let text = String(decoding: data.prefix(8 * 1024), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return nil
    }

    // MARK: Parsing

    struct ParseError: LocalizedError {
        var errorDescription: String? { "The agent's answer had no title." }
    }

    /// Reads an answer: the JSON object the schema asks for, even inside a code fence or after
    /// a sentence, else plain text, its first line the title and the rest the body.
    static func parse(_ text: String, kind: Kind) throws -> Draft {
        if let object = jsonObject(in: text) {
            let title: String?
            switch kind {
            case .commitMessage: title = object["subject"] as? String ?? object["title"] as? String
            case .pullRequest, .threadTitle: title = object["title"] as? String ?? object["subject"] as? String
            case .branchName: title = object["branch"] as? String
            }
            if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                var draft = Draft(title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                                  body: (object["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                                  branch: (object["branch"] as? String).flatMap(branchName))
                return finish(&draft, kind: kind)
            }
        }
        let plain = GitDraft(parsing: text)
        guard !plain.title.isEmpty else { throw ParseError() }
        var draft = Draft(title: plain.title, body: plain.body, branch: nil)
        return finish(&draft, kind: kind)
    }

    private static func finish(_ draft: inout Draft, kind: Kind) -> Draft {
        switch kind {
        case .branchName:
            draft.title = branchName(draft.title) ?? draft.title
            draft.body = ""
        case .threadTitle:
            draft.title = String(draft.title.split(whereSeparator: \.isNewline).first ?? "").trimmingCharacters(in: .whitespaces)
            while let last = draft.title.last, ".!?".contains(last) { draft.title.removeLast() }
            draft.body = ""
        case .commitMessage, .pullRequest:
            break
        }
        draft.title = String(draft.title.prefix(GitDraft.maxTitleBytes))
        draft.body = String(draft.body.prefix(GitDraft.maxBodyBytes))
        return draft
    }

    /// The first JSON object in `text`.
    static func jsonObject(in text: String) -> [String: Any]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let object = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] { return object }
        guard let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}"), start < end else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(trimmed[start ... end].utf8))) as? [String: Any]
    }

    /// `name` as a git branch name: lowercase kebab-case, at most 48 characters, slashes kept.
    static func branchName(_ name: String) -> String? {
        var result = ""
        for scalar in name.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII {
                result.unicodeScalars.append(scalar)
            } else if scalar == "/" {
                while result.last == "-" { result.removeLast() }
                if !result.isEmpty, result.last != "/" { result.append("/") }
            } else if !result.isEmpty, result.last != "-", result.last != "/" {
                result.append("-")
            }
        }
        result = String(result.prefix(48))
        while let last = result.last, last == "-" || last == "/" { result.removeLast() }
        return result.isEmpty ? nil : result
    }

    // MARK: Writing

    /// The kinds Tab drafts with, in the order it tries them.
    static let order: [AgentChatProvider] = [.claude, .codex, .pi, .openCode, .antigravity, .gemini, .grok, .kiro, .acp]

    /// Drafts `kind` of text over `input` with the first provider that answers.
    func generate(_ kind: Kind, input: String, directory: String, policy: CommitPolicy? = nil) throws -> Draft {
        let template = kind == .pullRequest ? Self.pullRequestTemplate(directory: directory) : nil
        let instructions = Self.instructions(kind, policy: policy ?? commitPolicy, template: template)
        let settings = providers.settings
        let candidates = Self.order.flatMap { kind in settings.providers.filter { $0.enabled && $0.kind == kind } }
        guard !candidates.isEmpty else {
            throw ServiceError(.unsupported, "Drafting needs a coding agent. Turn one on in Settings › Agents.")
        }
        let clipped = Self.clip(input)
        var failure: String?
        for provider in candidates {
            let environment = providers.launchEnvironment(provider)
            guard let executable = try? AgentProviderLaunch.executable(provider, environment: environment) else { continue }
            do {
                let text = try run(provider, kind: kind, executable: executable.path, environment: environment,
                                   instructions: instructions, input: clipped, directory: directory)
                if !text.isEmpty { return try Self.parse(text, kind: kind) }
                failure = "\(provider.title) wrote nothing"
            } catch {
                failure = "\(provider.title): \(error.localizedDescription)"
            }
        }
        throw ServiceError(.badRequest, failure.map { "Couldn't draft it. \($0)" } ?? "No coding agent that's turned on is installed.")
    }

    /// Runs `instructions` over `input` and returns the answer as text: a commit message or a
    /// pull request as its title, a blank line and its body, as `GitDraft(parsing:)` reads it.
    func write(instructions: String, input: String, directory: String) throws -> String {
        let kind: Kind? = instructions == Self.commitInstructions ? .commitMessage
            : instructions == Self.pullRequestInstructions ? .pullRequest : nil
        if let kind { return try generate(kind, input: input, directory: directory).gitDraft.message }
        let settings = providers.settings
        let candidates = Self.order.flatMap { kind in settings.providers.filter { $0.enabled && $0.kind == kind } }
        var failure: String?
        for provider in candidates {
            let environment = providers.launchEnvironment(provider)
            guard let executable = try? AgentProviderLaunch.executable(provider, environment: environment) else { continue }
            do {
                let text = try run(provider, kind: nil, executable: executable.path, environment: environment,
                                   instructions: instructions, input: Self.clip(input), directory: directory)
                if !text.isEmpty { return text }
            } catch { failure = "\(provider.title): \(error.localizedDescription)" }
        }
        throw ServiceError(.badRequest, failure.map { "Couldn't draft it. \($0)" } ?? "No coding agent that's turned on is installed.")
    }

    private func run(_ provider: AgentProviderConfig, kind: Kind?, executable: String, environment: [String: String],
                     instructions: String, input: String, directory: String) throws -> String {
        switch provider.kind {
        case .claude:
            // A small, fast model first; an account without it falls back to the default.
            for model in [["--model", "haiku"], []] {
                var arguments = ["-p", instructions]
                if let kind { arguments += ["--output-format", "json", "--json-schema", Self.schemaText(kind)] } else {
                    arguments += ["--output-format", "text"]
                }
                let result = try ProcessRunner.run(executable, arguments + model, directory: directory, environment: environment,
                                                   input: Data(input.utf8), timeout: timeout)
                if result.succeeded { return kind == nil ? result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
                                                         : Self.claudeAnswer(result.stdout) }
                if model.isEmpty { throw ServiceError(.badRequest, Self.reason(result)) }
            }
            return ""
        case .codex:
            try AgentProviderLaunch.prepareShadowHome(provider)
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("tab-draft-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: scratch) }
            let output = scratch.appendingPathComponent("answer.txt")
            var arguments = AgentProviderLaunch.homeArguments(provider)
                + ["exec", "--skip-git-repo-check", "--sandbox", "read-only", "--output-last-message", output.path]
            if let kind {
                let schema = scratch.appendingPathComponent("schema.json")
                try Data(Self.schemaText(kind).utf8).write(to: schema)
                arguments += ["--output-schema", schema.path]
            }
            let result = try ProcessRunner.run(executable, arguments + ["-"], directory: directory, environment: environment,
                                               input: Data("\(instructions)\n\n\(input)".utf8), timeout: timeout)
            guard result.succeeded else { throw ServiceError(.badRequest, Self.reason(result)) }
            return ((try? String(contentsOf: output, encoding: .utf8)) ?? result.stdoutText)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        case .pi:
            let arguments = PiRpc.sessionArguments(provider: provider.arguments, session: nil, extensionPath: nil,
                                                   ephemeral: true, disableTools: true) + ["--offline"]
            let launch = AgentProcess.Launch(executable: URL(fileURLWithPath: executable), arguments: arguments, environment: environment)
            return try AgentOneShot.pi(launch: launch, prompt: "\(instructions)\n\n\(input)", directory: directory, timeout: timeout)
        case .openCode:
            let result = try ProcessRunner.run(executable, ["run", "\(instructions)\n\n\(input)"], directory: directory,
                                               environment: environment, timeout: timeout)
            guard result.succeeded else { throw ServiceError(.badRequest, Self.reason(result)) }
            return result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        case .antigravity, .gemini, .grok, .kiro, .acp:
            let launch = AgentProcess.Launch(executable: URL(fileURLWithPath: executable),
                                             arguments: AgentProviderLaunch.sessionArguments(provider), environment: environment)
            return try AgentOneShot.acp(launch: launch, provider: provider.kind, prompt: "\(instructions)\n\n\(input)",
                                        directory: directory, timeout: timeout)
        }
    }

    /// The structured answer of `claude -p --output-format json`, else its text.
    static func claudeAnswer(_ data: Data) -> String {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let structured = json["structured_output"], JSONSerialization.isValidJSONObject(structured),
           let encoded = try? JSONSerialization.data(withJSONObject: structured) {
            return String(decoding: encoded, as: UTF8.self)
        }
        return (json["result"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func clip(_ input: String) -> String {
        guard input.utf8.count > inputLimit else { return input }
        let head = String(decoding: Data(input.utf8.prefix(inputLimit)), as: UTF8.self)
        return head + "\n… (the rest of the diff is cut)"
    }

    private static func reason(_ result: ProcessOutput) -> String {
        let text = (result.stderrText.isEmpty ? result.stdoutText : result.stderrText).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(text.suffix(300)).isEmpty ? "it exited with status \(result.status)" : String(text.suffix(300))
    }

    static let commitInstructions = """
        Write a git commit message for the diff on standard input. Follow the repository's conventions if \
        the diff shows them. Answer with only the message: a subject line of at most 72 characters in the \
        imperative mood, then, if the change needs explaining, a blank line and a short body wrapped at 72 \
        characters. No code fences, no quotes, no preamble.
        """

    static let pullRequestInstructions = """
        Write a GitHub pull request for the branch whose commits and diff are on standard input. Answer with \
        only: a title of at most 72 characters on the first line, a blank line, then a concise Markdown \
        description of what changed and why, with a short list of notable changes. No code fences around \
        the answer, no preamble.
        """
}

/// One prompt to a CLI that keeps a session over stdio, answered as text: Pi's RPC mode, or an
/// Agent Client Protocol agent. Nothing the agent asks to do is allowed.
final class AgentOneShot: @unchecked Sendable {
    private let queue = DispatchQueue(label: "tab.agent-one-shot")
    private var process: AgentProcess?
    private var text = ""
    private var result: Result<String, Error>?
    private let done = DispatchSemaphore(value: 0)
    private var sessionID: String?
    private var receive: ((AgentOneShot, [String: Any]) throws -> Void)?

    private func start(launch: AgentProcess.Launch, directory: String, first: [String: Any],
                       receive: @escaping (AgentOneShot, [String: Any]) throws -> Void) {
        self.receive = receive
        queue.async {
            do {
                self.process = try AgentProcess(launch: launch, directory: directory, onLine: { line in
                    self.queue.async {
                        guard self.result == nil, let record = PiRpc.record(line) else { return }
                        do { try self.receive?(self, record) } catch { self.finish(.failure(error)) }
                    }
                }, onExit: { _, stderr in
                    self.queue.async {
                        let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                        self.finish(self.text.isEmpty ? .failure(AgentRuntimeError(detail.isEmpty ? "It exited without answering." : String(detail.suffix(300))))
                                                      : .success(self.text))
                    }
                })
                try self.process?.write(first)
            } catch { self.finish(.failure(error)) }
        }
    }

    private func finish(_ outcome: Result<String, Error>) {
        guard result == nil else { return }
        result = outcome
        process?.stop(keepingInput: true)
        process = nil
        receive = nil
        done.signal()
    }

    private func wait(timeout: TimeInterval) throws -> String {
        if done.wait(timeout: .now() + timeout) == .timedOut {
            queue.sync { finish(.failure(AgentRuntimeError("It didn't answer within \(Int(timeout)) seconds."))) }
        }
        return try queue.sync { try (result ?? .failure(AgentRuntimeError("It didn't answer."))).get() }
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Pi with no session, tools or extensions: `prompt`, then its last answer once it settles.
    static func pi(launch: AgentProcess.Launch, prompt: String, directory: String, timeout: TimeInterval) throws -> String {
        let shot = AgentOneShot()
        var failure: String?
        shot.start(launch: launch, directory: directory, first: ["type": "prompt", "message": prompt, "id": PiRpc.requestID(0)]) { shot, record in
            switch record["type"] as? String {
            case "response":
                if record["success"] as? Bool != true {
                    throw AgentRuntimeError("Pi refused the prompt: \(PiRpc.errorText(record))")
                }
                if record["id"] as? String == PiRpc.requestID(1) {
                    let answer = ((record["data"] as? [String: Any])?["text"] as? String) ?? shot.text
                    shot.finish(.success(answer))
                }
            case "message_update":
                let event = record["assistantMessageEvent"] as? [String: Any]
                if event?["type"] as? String == "text_delta" { shot.text += event?["delta"] as? String ?? "" }
            case "message_end":
                let message = record["message"] as? [String: Any]
                if message?["role"] as? String == "assistant" {
                    failure = message?["stopReason"] as? String == "error"
                        ? PiAgentRuntime.safeError(message?["errorMessage"] as? String ?? "The model provider reported an error.") : nil
                }
            case "agent_settled", "agent_end":
                if let failure { throw AgentRuntimeError(failure) }
                try shot.process?.write(["type": "get_last_assistant_text", "id": PiRpc.requestID(1)])
            default:
                break
            }
        }
        return try shot.wait(timeout: timeout)
    }

    /// An ACP agent: `initialize`, `session/new`, then `prompt` in it, answered by the text
    /// it streams until the prompt's response.
    static func acp(launch: AgentProcess.Launch, provider: AgentChatProvider, prompt: String, directory: String,
                    timeout: TimeInterval) throws -> String {
        let shot = AgentOneShot()
        let initialize: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                         "params": AcpAgentRuntime.initializeParams(provider: provider, writes: false)]
        shot.start(launch: launch, directory: directory, first: initialize) { shot, record in
            if let method = record["method"] as? String {
                if method == "session/update", let update = (record["params"] as? [String: Any])?["update"] as? [String: Any],
                   update["sessionUpdate"] as? String == "agent_message_chunk",
                   let content = update["content"] as? [String: Any], let text = content["text"] as? String {
                    shot.text += text
                } else if let id = record["id"] {
                    // Nothing it asks to do runs: a draft only reads.
                    let reply: [String: Any] = method == "session/request_permission"
                        ? ["jsonrpc": "2.0", "id": id, "result": ["outcome": ["outcome": "cancelled"]]]
                        : ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Not supported while drafting."]]
                    try shot.process?.write(reply)
                }
                return
            }
            if let error = record["error"] as? [String: Any] {
                throw AgentRuntimeError(error["message"] as? String ?? "The agent refused the request.")
            }
            let result = record["result"] as? [String: Any] ?? [:]
            switch (record["id"] as? NSNumber)?.intValue {
            case 1:
                try shot.process?.write(["jsonrpc": "2.0", "id": 2, "method": "session/new",
                                         "params": ["cwd": directory, "mcpServers": [Any]()]])
            case 2:
                guard let session = result["sessionId"] as? String else { throw AgentRuntimeError("The agent opened no session.") }
                shot.sessionID = session
                try shot.process?.write(["jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                                         "params": ["sessionId": session, "prompt": [["type": "text", "text": prompt]]]])
            case 3:
                shot.finish(.success(shot.text))
            default:
                break
            }
        }
        return try shot.wait(timeout: timeout)
    }
}
