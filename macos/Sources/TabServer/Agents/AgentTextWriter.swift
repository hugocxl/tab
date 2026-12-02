import Foundation
import TabProtocol

/// Writes short text, such as commit messages and pull request descriptions,
/// with the person's own coding agent: one non-interactive run of the first
/// enabled Claude Code provider, else Codex, in the project's folder.
struct AgentTextWriter: Sendable {
    let providers: AgentProviderStore
    var timeout: TimeInterval = 120

    /// What the agent reads beside the instructions is cut to this many bytes.
    static let inputLimit = 96 * 1024

    /// Runs `instructions` over `input` and returns the agent's answer.
    func write(instructions: String, input: String, directory: String) throws -> String {
        let settings = providers.settings
        let candidates = [AgentChatProvider.claude, .codex].flatMap { kind in
            settings.providers.filter { $0.enabled && $0.kind == kind }
        }
        guard !candidates.isEmpty else {
            throw ServiceError(.unsupported, "Drafting needs Claude Code or Codex. Turn one on in Settings › Agents.")
        }
        let clipped = Self.clip(input)
        var failure: String?
        for provider in candidates {
            let environment = providers.launchEnvironment(provider)
            guard let executable = try? AgentProviderLaunch.executable(provider, environment: environment) else { continue }
            do {
                let text = try run(provider, executable: executable.path, environment: environment,
                                   instructions: instructions, input: clipped, directory: directory)
                if !text.isEmpty { return text }
                failure = "\(provider.title) wrote nothing"
            } catch {
                failure = "\(provider.title): \(error)"
            }
        }
        throw ServiceError(.badRequest, failure.map { "Couldn't draft it. \($0)" } ?? "Claude Code or Codex isn't installed.")
    }

    private func run(_ provider: AgentProviderConfig, executable: String, environment: [String: String],
                     instructions: String, input: String, directory: String) throws -> String {
        switch provider.kind {
        case .codex:
            try AgentProviderLaunch.prepareShadowHome(provider)
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("tab-draft-\(UUID().uuidString).txt")
            defer { try? FileManager.default.removeItem(at: output) }
            let arguments = AgentProviderLaunch.homeArguments(provider)
                + ["exec", "--skip-git-repo-check", "--sandbox", "read-only", "--output-last-message", output.path, "-"]
            let result = try ProcessRunner.run(executable, arguments, directory: directory, environment: environment,
                                               input: Data("\(instructions)\n\n\(input)".utf8), timeout: timeout)
            guard result.succeeded else { throw ServiceError(.badRequest, Self.reason(result)) }
            return ((try? String(contentsOf: output, encoding: .utf8)) ?? result.stdoutText)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        default:
            // A small, fast model first; an account without it falls back to the default.
            for model in [["--model", "haiku"], []] {
                let result = try ProcessRunner.run(executable, ["-p", instructions, "--output-format", "text"] + model,
                                                   directory: directory, environment: environment,
                                                   input: Data(input.utf8), timeout: timeout)
                if result.succeeded { return result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) }
                if model.isEmpty { throw ServiceError(.badRequest, Self.reason(result)) }
            }
            return ""
        }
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
