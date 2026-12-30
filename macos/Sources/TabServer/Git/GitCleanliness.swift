import Darwin
import Foundation

/// Whether a checkout holds nothing uncommitted, found without starting `git status`: Git goes by
/// its index and the files' times, and so does this, in a tenth of the time. It only ever proves a
/// checkout clean. Anything it can't settle (a changed or just written file, something staged, an
/// untracked file not known to be ignored) is left to Git.
final class GitCleanliness: @unchecked Sendable {
    static let shared = GitCleanliness()

    private let lock = NSLock()
    /// What Git said is ignored in each checkout, while `rules` hold.
    private var ignored: [String: (rules: String, paths: Set<String>)] = [:]

    /// Whether `checkout` surely has no change, staged or not, and no untracked file Git would
    /// report. With `strict` it holds no ignored file either.
    func isClean(_ checkout: String, git: GitCommand, strict: Bool = false) -> Bool {
        guard let (index, extra) = look(checkout, git: git) else { return false }
        if extra.isEmpty { return true }
        guard !strict, let known = lock.withLock({ ignored[checkout] }) else { return false }
        return known.paths.isSuperset(of: extra) && known.rules == rules(checkout, index, git: git)
    }

    /// Git just found `checkout` clean: remembers what it ignores there, so next time that needs no asking.
    func foundClean(_ checkout: String, git: GitCommand) {
        guard let (index, extra) = look(checkout, git: git), !extra.isEmpty,
              let rules = rules(checkout, index, git: git),
              // Only what a rule names itself: a folder with nothing but ignored files may gain another.
              let output = try? git.run(checkout, ["--no-literal-pathspecs", "check-ignore", "-z", "--stdin"],
                                        input: Data(extra.joined(separator: "\0").utf8) + [0]) else { return }
        let paths = Set(output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
        guard paths.isSuperset(of: extra) else { return }
        lock.withLock {
            if ignored.count >= 256 { ignored.removeAll() }
            ignored[checkout] = (rules, paths)
        }
    }

    /// The checkout's index, when every file is as it says and it is what is committed, and what else is there.
    private func look(_ checkout: String, git: GitCommand) -> (GitIndex, [String])? {
        guard let refs = GitRefs(checkout), let commit = refs.commit else { return nil }
        let path = refs.directory + "/index"
        var before = stat(), after = stat()
        guard lstat(path, &before) == 0, before.st_size < 64 * 1024 * 1024, let data = FileManager.default.contents(atPath: path),
              let index = GitIndex(data), let tree = index.tree,
              let extra = index.untracked(in: checkout, written: before.st_mtimespec),
              lstat(path, &after) == 0, before.st_ino == after.st_ino, before.st_size == after.st_size else { return nil }
        let committed = GitFacts.shared.answer(refs.common, "tree \(commit)") {
            try? git.run(checkout, ["rev-parse", "--verify", "\(commit)^{tree}"])
        }
        return committed.map(GitCommand.trimmed) == tree && refs.commit == commit ? (index, extra) : nil
    }

    /// Everything that decides what is ignored in `checkout`, short enough to compare. Nil when unknown.
    private func rules(_ checkout: String, _ index: GitIndex, git: GitCommand) -> String? {
        guard let common = GitRefs(checkout)?.common else { return nil }
        let home = NSHomeDirectory()
        let settings = Self.stamps([common + "/config", common + "/config.worktree", home + "/.gitconfig", home + "/.config/git/config"])
        // Where the user keeps ignore rules of their own, as long as the settings are the same.
        let own = GitFacts.shared.answer(common, "excludes \(settings)") {
            Data((git.optionalText(checkout, ["config", "--type=path", "--get", "core.excludesFile"]) ?? home + "/.config/git/ignore").utf8)
        }
        guard let own else { return nil }
        return settings + Self.stamps([common + "/info/exclude", String(decoding: own, as: UTF8.self)]) + index.ignoreFiles
    }

    private static func stamps(_ paths: [String]) -> String {
        paths.map { path in
            var info = stat()
            guard stat(path, &info) == 0 else { return "-" }
            return "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
        }.joined(separator: " ") + "\n"
    }
}
