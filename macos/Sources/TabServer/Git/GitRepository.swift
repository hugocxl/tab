import Darwin
import Foundation
import TabProtocol

/// Reads and changes one repository working tree.
struct GitRepository: Sendable {
    let path: String
    let git: GitCommand

    init(path: String, git: GitCommand) {
        self.path = path
        self.git = git
    }

    // MARK: - Probing

    func isRepository() throws -> Bool {
        do {
            return try git.text(path, ["rev-parse", "--is-inside-work-tree"]) == "true"
        } catch let error as ServiceError where error.message.contains("not a git repository") {
            return false
        }
    }

    /// The working tree's top folder and the canonical shared `.git` folder
    /// from one `rev-parse`, or `nil` outside a working tree.
    func locate() throws -> (topLevel: String, common: String)? {
        if let refs = GitRefs(path) { return (refs.topLevel, refs.common) }
        if let output = git.optionalText(path, [
            "rev-parse", "--is-inside-work-tree", "--show-toplevel", "--path-format=absolute", "--git-common-dir",
        ]) {
            let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count == 3, lines[0] == "true" { return (String(lines[1]), canonical(String(lines[2]))) }
        }
        // Outside a repository, or paths with line breaks: probe one at a time.
        guard try isRepository() else { return nil }
        return (try topLevel(), try commonDirectory())
    }

    /// The working tree's top folder.
    func topLevel() throws -> String {
        try git.text(path, ["rev-parse", "--show-toplevel"])
    }

    /// An absolute path from `rev-parse --path-format=absolute <flag>`.
    func absolute(_ flag: String) throws -> String {
        try git.text(path, ["rev-parse", "--path-format=absolute", flag])
    }

    /// The canonical shared `.git` folder, which keys repository locks.
    func commonDirectory() throws -> String {
        if let refs = GitRefs(path) { return refs.common }
        return canonical(try absolute("--git-common-dir"))
    }

    /// `rev-parse --git-path <name>` as an absolute path.
    func gitPath(_ name: String) throws -> String {
        let value = try git.text(path, ["rev-parse", "--git-path", name])
        return value.hasPrefix("/") ? value : (path as NSString).appendingPathComponent(value)
    }

    func config(_ key: String) -> String? {
        guard let value = git.optionalText(path, ["config", "--get", key]), !value.isEmpty else { return nil }
        return value
    }

    func validateBranch(_ branch: String) throws {
        if branch.hasPrefix("-") || (branch.contains("@") && branch.contains("{")) {
            throw gitError("Invalid branch name")
        }
        if Self.isPlainBranch(branch) { return }
        try git.run(path, ["check-ref-format", "--branch", branch])
    }

    /// Whether every rule Git has for a branch's name is met at a glance, as by `feature/login-2`.
    static func isPlainBranch(_ name: String) -> Bool {
        name != "HEAD" && name.utf8.count <= 200 && name.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
            guard let first = part.utf8.first, first != UInt8(ascii: "-"), !part.hasSuffix(".lock") else { return false }
            return part.utf8.allSatisfy {
                (0x30...0x39).contains($0) || (0x41...0x5a).contains($0) || (0x61...0x7a).contains($0)
                    || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_")
            }
        }
    }

    // MARK: - Status

    func statusOutput() throws -> Data {
        try git.run(path, ["status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all"])
    }

    func status() throws -> GitParsing.Status {
        try GitParsing.status(try statusOutput())
    }

    func files() throws -> [GitFile] {
        try status().files
    }

    func summary() throws -> GitSummary {
        try summary(of: try status())
    }

    func summary(of status: GitParsing.Status) throws -> GitSummary {
        var summary = GitSummary(branch: status.branch.head, head: status.branch.oid,
                                 upstream: status.branch.tracked ? status.branch.upstream : nil)
        if status.branch.tracked {
            summary.ahead = status.branch.ahead
            summary.behind = status.branch.behind
        }
        if let head = summary.head {
            let commit = try git.text(path, ["log", "-1", "--format=%ct%n%s", head, "--"])
            if let newline = commit.firstIndex(of: "\n") {
                summary.commitTimestamp = UInt64(commit[..<newline])
                summary.commitSubject = String(commit[commit.index(after: newline)...])
            }
        }
        // Tab records a base only for the worktrees it creates, so the main
        // checkout skips the lookup.
        if let branch = summary.branch, isLinkedWorktree,
           let base = git.optionalText(path, ["config", "--get", Self.baseKey(branch)]),
           !base.isEmpty, !base.hasPrefix("-") {
            summary.base = base
            let counts = git.optionalText(path, ["rev-list", "--left-right", "--count", "\(base)...HEAD", "--"])?
                .split(whereSeparator: \.isWhitespace).compactMap { UInt64($0) }
            if let counts, counts.count == 2 {
                summary.baseBehind = counts[0]
                summary.baseAhead = counts[1]
            }
        }
        for file in status.files {
            summary.changed += 1
            if file.isStaged { summary.staged += 1 }
            if file.isUnstaged { summary.unstaged += 1 }
            if file.isUntracked { summary.untracked += 1 }
            if file.isConflicted { summary.conflicted += 1 }
        }
        return summary
    }

    /// A linked worktree has a `.git` file pointing at its repository.
    private var isLinkedWorktree: Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path + "/.git", isDirectory: &directory) && !directory.boolValue
    }

    /// The Git config key recording the branch `branch` started from.
    static func baseKey(_ branch: String) -> String { "branch.\(branch).tabBase" }

    /// The local branches; `isDefault` marks `configured`, else the one
    /// `origin/HEAD` names, else `main` or `master`.
    func branches(defaultBranch configured: String? = nil) throws -> [GitBranch] {
        let defaultBranch = configured ?? git.optionalText(path, ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"])
            .flatMap { $0.hasPrefix("origin/") ? String($0.dropFirst(7)) : nil }
        let output = try git.text(path, ["for-each-ref", "--format=%(refname:short)%00%(HEAD)", "refs/heads/"])
        // A worktree deleted outside Git no longer holds its branch: the next worktree action prunes it.
        let checkedOut = Set(try worktrees().filter { !$0.prunable }.compactMap(\.branch))
        var result: [GitBranch] = []
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: "\0", omittingEmptySubsequences: false)
            guard parts.count == 2 else { throw gitError("Invalid Git branch record") }
            let name = String(parts[0])
            let isDefault = defaultBranch.map { $0 == name } ?? (name == "main" || name == "master")
            result.append(GitBranch(name: name, current: parts[1] == "*", checkedOut: checkedOut.contains(name),
                                    isDefault: isDefault))
        }
        return result
    }

    func lineStats(staged: Bool) throws -> [String: (UInt64?, UInt64?)] {
        var arguments = ["diff", "--numstat", "-z", "-M", "--no-ext-diff", "--no-textconv"]
        if staged { arguments.append("--cached") }
        arguments.append("--")
        return try GitParsing.numstat(try git.run(path, arguments))
    }

    /// Changed files with added and removed line counts.
    func changes() throws -> [GitFile] {
        changes(try files(), staged: try lineStats(staged: true), unstaged: try lineStats(staged: false))
    }

    private func changes(_ files: [GitFile], staged: [String: (UInt64?, UInt64?)],
                         unstaged: [String: (UInt64?, UInt64?)]) -> [GitFile] {
        var files = files
        for index in files.indices {
            let key = files[index].path.rawValue
            if files[index].isUntracked {
                if let lines = Self.untrackedLines(files[index].path, in: path) {
                    files[index].added = lines
                    files[index].removed = 0
                }
                continue
            }
            let first = staged[key] ?? (0, 0)
            let second = unstaged[key] ?? (0, 0)
            files[index].added = Self.sum(first.0, second.0)
            files[index].removed = Self.sum(first.1, second.1)
        }
        return files
    }

    func fileStatus() throws -> [GitFileStatus] {
        try fileStatus(of: try files())
    }

    /// Staged and unstaged line counts for `files` from a status already read.
    func fileStatus(of files: [GitFile]) throws -> [GitFileStatus] {
        let staged = try lineStats(staged: true)
        let unstaged = try lineStats(staged: false)
        func stat(_ value: (UInt64?, UInt64?)?) -> GitLineStat {
            let (additions, deletions) = value ?? (0, 0)
            return GitLineStat(additions: additions, deletions: deletions, binary: additions == nil && deletions == nil)
        }
        return changes(files, staged: staged, unstaged: unstaged).map { file in
            let unstagedStat = file.isUntracked
                ? GitLineStat(additions: file.added, deletions: file.removed,
                              binary: Self.untrackedBinary(file.path, in: path))
                : stat(unstaged[file.path.rawValue])
            return GitFileStatus(file: file, staged: stat(staged[file.path.rawValue]), unstaged: unstagedStat)
        }
    }

    func worktrees() throws -> [GitWorktree] {
        GitParsing.worktrees(try git.run(path, ["worktree", "list", "--porcelain", "-z"]))
    }

    private static func sum(_ first: UInt64?, _ second: UInt64?) -> UInt64? {
        guard let first, let second else { return nil }
        let (value, overflow) = first.addingReportingOverflow(second)
        return overflow ? nil : value
    }

    static let untrackedLineLimit = 1024 * 1024

    /// Lines in a small text file inside `root`; `nil` for folders, links,
    /// binaries and big files. Read without following links on the way.
    static func untrackedLines(_ relative: ServerPath, in root: String) -> UInt64? {
        guard let data = NoFollowFiles.read(relative.rawValue, in: root, limit: untrackedLineLimit, whole: true),
              !data.contains(0) else { return nil }
        var lines = UInt64(data.reduce(0) { $1 == 0x0a ? $0 + 1 : $0 })
        if let last = data.last, last != 0x0a { lines += 1 }
        return lines
    }

    static func untrackedBinary(_ relative: ServerPath, in root: String) -> Bool {
        NoFollowFiles.read(relative.rawValue, in: root, limit: 8000, whole: false)?.contains(0) ?? false
    }

    // MARK: - Details

    func repoInfo() throws -> GitRepoInfo {
        let gitDirectory = try absolute("--git-dir")
        let common = try absolute("--git-common-dir")
        return GitRepoInfo(root: ServerPath(path), gitDir: ServerPath(gitDirectory),
                           isWorktree: canonical(gitDirectory) != canonical(common),
                           currentBranch: try summary().branch, originURL: Self.sanitizedOriginURL(config("remote.origin.url")))
    }

    /// Repository matching never forwards URL credentials or query tokens to the renderer.
    static func sanitizedOriginURL(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw.utf8.count <= 4096, !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        if var value = URLComponents(string: raw), let scheme = value.scheme?.lowercased(), ["http", "https", "ssh", "git"].contains(scheme), value.host != nil {
            value.user = nil; value.password = nil; value.query = nil; value.fragment = nil
            return value.string
        }
        guard let expression = try? NSRegularExpression(pattern: #"^(?:[^@/:\s]+@)?([^@/:\s]+):([^\s]+/[^\s]+)$"#),
              let match = expression.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              let host = Range(match.range(at: 1), in: raw), let path = Range(match.range(at: 2), in: raw) else { return nil }
        var value = URLComponents()
        value.scheme = "ssh"; value.host = String(raw[host]); value.path = "/" + String(raw[path])
        return value.string
    }

    func remoteBranches() throws -> [String] {
        let output = Self.textOf(try git.network(path, ["ls-remote", "--heads", "origin"]))
        var branches: [String] = []
        for line in output.split(separator: "\n") {
            guard let tab = line.firstIndex(of: "\t") else { throw gitError("Invalid remote branch") }
            let reference = line[line.index(after: tab)...]
            guard reference.hasPrefix("refs/heads/") else { throw gitError("Invalid remote branch") }
            branches.append(String(reference.dropFirst(11)))
        }
        return branches.sorted()
    }

    /// The remote's default branch, else the local `origin/HEAD`.
    func remoteDefaultBranch() -> String? {
        if let data = try? git.network(path, ["ls-remote", "--symref", "origin", "HEAD"]) {
            for line in Self.textOf(data).split(separator: "\n") where line.hasPrefix("ref: refs/heads/") {
                let rest = line.dropFirst("ref: refs/heads/".count)
                if rest.hasSuffix("\tHEAD") { return String(rest.dropLast(5)) }
            }
        }
        return localDefaultBranch()
    }

    /// The default branch the local `origin/HEAD` names, without asking the remote.
    func localDefaultBranch() -> String? {
        guard let local = git.optionalText(path, ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"]),
              local.hasPrefix("origin/") else { return nil }
        let branch = String(local.dropFirst(7))
        return branch.isEmpty || branch.hasPrefix("-") ? nil : branch
    }

    /// HEAD's history, or with `everyBranch` the history of every local
    /// branch, remote branch and tag in date order, children first.
    func log(maxCount: UInt32, skip: UInt32, everyBranch: Bool = false) throws -> [GitCommit] {
        if maxCount == 0 { return [] }
        // Only HEAD's commit is needed, not a whole `git status`; it is
        // missing on an unborn branch.
        let head = git.optionalText(path, ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"])
        if head == nil, !everyBranch { return [] }
        let revisions = everyBranch
            ? ["--date-order", "--branches", "--remotes", "--tags"] + (head == nil ? [] : ["HEAD"])
            : []
        let output = try git.run(path, [
            "log", "--no-show-signature", "--no-notes", "-z", "--format=%H%x00%h%x00%s%x00%an%x00%aI%x00%P",
            "--max-count=\(maxCount)", "--skip=\(skip)",
        ] + revisions + ["--"])
        if output.isEmpty { return [] }
        var text = Self.textOf(output)
        if text.hasSuffix("\0") { text.removeLast() }
        let fields = text.split(separator: "\0", omittingEmptySubsequences: false)
        guard fields.count % 6 == 0 else { throw gitError("Invalid Git log") }
        let references = try git.text(path, [
            "for-each-ref", "--format=%(objectname)%00%(*objectname)%00%(refname)",
            "refs/heads/", "refs/remotes/", "refs/tags/",
        ])
        var refs: [String: [GitRef]] = [:]
        for record in references.split(separator: "\n") {
            let parts = record.split(separator: "\0", omittingEmptySubsequences: false)
            guard parts.count == 3 else { throw gitError("Invalid Git ref") }
            let reference = parts[2]
            let name: Substring
            let kind: GitRefKind
            if reference.hasPrefix("refs/heads/") {
                (name, kind) = (reference.dropFirst(11), .localBranch)
            } else if reference.hasPrefix("refs/remotes/") {
                (name, kind) = (reference.dropFirst(13), .remoteBranch)
            } else if reference.hasPrefix("refs/tags/") {
                (name, kind) = (reference.dropFirst(10), .tag)
            } else {
                continue
            }
            let hash = String(parts[1].isEmpty ? parts[0] : parts[1])
            refs[hash, default: []].append(GitRef(name: String(name), kind: kind))
        }
        if let head {
            refs[head, default: []].append(GitRef(name: "HEAD", kind: .head))
        }
        return stride(from: 0, to: fields.count, by: 6).map { start in
            let hash = String(fields[start])
            return GitCommit(hash: hash, shortHash: String(fields[start + 1]), subject: String(fields[start + 2]),
                             authorName: String(fields[start + 3]), authorDate: String(fields[start + 4]),
                             parentHashes: fields[start + 5].split(separator: " ").map(String.init),
                             refs: refs[hash] ?? [])
        }
    }

    static func textOf(_ data: Data) -> String {
        GitCommand.trimmed(data)
    }

    // MARK: - Paths

    /// An absolute path for a repository-relative one that stays inside the
    /// working tree: no `..`, no `.git`, and no symbolic links on the way.
    func safePath(_ relative: ServerPath) throws -> String {
        let components = relative.rawValue.split(separator: "/", omittingEmptySubsequences: false)
        if relative.rawValue.isEmpty || relative.isAbsolute
            || components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0 == ".git" }) {
            throw gitError("Invalid repository-relative path")
        }
        var current = path
        for component in components.dropLast() {
            current = (current as NSString).appendingPathComponent(String(component))
            var info = stat()
            if lstat(current, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK {
                throw gitError("Path traverses a symbolic link")
            }
        }
        return (path as NSString).appendingPathComponent(relative.rawValue)
    }
}

/// The path with symbolic links resolved, or itself when it doesn't exist.
func canonical(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}
