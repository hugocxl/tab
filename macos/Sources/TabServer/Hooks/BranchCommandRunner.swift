import Foundation
import TabCore
import TabProtocol

/// Reads a repository's branch settings, its `.config/tab/settings.json` over
/// the user's `~/.config/tab/settings.json` (see `TabConfig`), and runs their
/// `open` and `close` commands. The user's own commands run without asking: being
/// in their file is their say-so. The repository's run only once the person turned
/// them on for it (`RepositoryDescriptor.runsSettingsCommands`): its file comes
/// with whatever was cloned, and adding a folder must never run someone else's code.
struct BranchCommandRunner: Sendable {
    /// How long one event's commands may take together.
    static let limit: TimeInterval = 300

    /// The user's file.
    let userFile: URL

    init(userFile: URL = TabConfig.userFile()) {
        self.userFile = userFile
    }

    /// The settings of `root`, a repository the person added, with only the commands
    /// that may run: the repository's own drop out until it is trusted with them.
    func settings(of root: RepositoryDescriptor) throws -> BranchSettings {
        Self.runnable(try settings(repositoryDirectory: root.directory.rawValue), trusted: root.runsSettingsCommands == true)
    }

    /// `settings` without the repository's own commands unless `trusted`.
    static func runnable(_ settings: BranchSettings, trusted: Bool) -> BranchSettings {
        guard !trusted else { return settings }
        var settings = settings
        for keyPath in [\BranchSettings.defaultBranchCommands, \BranchSettings.worktreeCommands] {
            settings[keyPath: keyPath].open.removeAll(where: \.repository)
            settings[keyPath: keyPath].close.removeAll(where: \.repository)
        }
        return settings
    }

    /// Every setting of the repository whose folder is `directory`, commands included:
    /// for its names, paths and clones, never for running.
    func settings(repositoryDirectory directory: String) throws -> BranchSettings {
        do {
            return try TabConfig.branchSettings(repositoryDirectory: directory, userFile: userFile)
        } catch let error as SettingsError {
            throw gitError("Invalid \(error.description)")
        }
    }

    /// The variables every command gets. `repository` is the repository's own
    /// folder; `directory` the branch's folder, where commands run.
    static func variables(repository: String, directory: String, branch: String,
                          worktree: RepositoryDescriptor? = nil) -> [String: String] {
        var variables = ["TAB_REPOSITORY_PATH": repository, "TAB_BRANCH": branch, "TAB_BRANCH_PATH": directory]
        if let worktree {
            variables["TAB_WORKTREE_ID"] = worktree.id.description
            variables["TAB_WORKTREE_NAME"] = worktree.name
        }
        return variables
    }

    /// Runs `commands` in order in `directory`, all within one five-minute
    /// limit. Stops at the first failure with its output.
    func run(_ commands: [BranchCommand], in directory: String, variables: [String: String],
             limit: TimeInterval = BranchCommandRunner.limit) throws {
        guard !commands.isEmpty else { return }
        let deadline = Date().addingTimeInterval(limit)
        let shell = Self.shell()
        var environment = Self.environment()
        environment.merge(variables) { _, new in new }
        for command in commands {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw gitError("“\(command.label)” didn't start: the commands took over five minutes") }
            let output: ProcessOutput
            do {
                output = try ProcessRunner.run(shell, ["-c", command.command], directory: directory,
                                               environment: environment, timeout: remaining)
            } catch let failure as ProcessFailure {
                if case .timedOut = failure { throw gitError("“\(command.label)” timed out") }
                throw gitError("“\(command.label)” failed: \(failure)")
            }
            guard output.succeeded else {
                throw gitError("“\(command.label)” failed: \(GitCommand.failure(output).message)")
            }
        }
    }

    /// The server's environment as a command the user wrote expects it, with their shell's `PATH`.
    static func environment() -> [String: String] {
        var environment = GitCommand.environment()
        for key in ["LC_ALL", "GIT_EDITOR", "GIT_MERGE_AUTOEDIT", "GIT_OPTIONAL_LOCKS"] { environment.removeValue(forKey: key) }
        if let path = LoginPath.value { environment["PATH"] = path }
        return environment
    }

    /// The user's shell when it is an absolute path to a file, else `/bin/sh`.
    static func shell() -> String {
        guard let shell = ProcessInfo.processInfo.environment["SHELL"], shell.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: shell) else { return "/bin/sh" }
        return shell
    }
}

/// The `PATH` a login shell sets up, so commands find tools installed by
/// the user's shell profile even when the server started from the app.
enum LoginPath {
    static let value: String? = {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/bin/zsh"
        guard let output = try? ProcessRunner.run(shell, ["-lc", "printf '\\0%s\\0' \"$PATH\""], directory: "/",
                                                  timeout: 3),
            output.succeeded else { return nil }
        let parts = output.stdoutText.split(separator: "\0", omittingEmptySubsequences: false)
        guard parts.count >= 2, !parts[1].isEmpty else { return nil }
        return String(parts[1])
    }()
}
