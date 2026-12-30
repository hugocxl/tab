import Darwin
import Foundation

/// Where a checkout's branches point, read from the files Git keeps them in rather than by
/// starting `git`, which takes longer than everything it is asked here. Nil wherever those files
/// don't say it plainly (reftable storage, a bare repository, a submodule, a folder inside a
/// checkout), and callers ask Git instead.
struct GitRefs: Sendable {
    enum Head: Equatable, Sendable {
        case branch(String)
        case detached(String)
    }

    /// The checkout's folder, with links resolved as Git prints it.
    let topLevel: String
    /// The checkout's own Git folder: `.git`, or its folder in `.git/worktrees`.
    let directory: String
    /// The `.git` folder every checkout of the repository shares.
    let common: String

    init?(_ checkout: String) {
        let dotGit = checkout + "/.git"
        var info = stat()
        guard lstat(dotGit, &info) == 0 else { return nil }
        let own: String
        switch info.st_mode & S_IFMT {
        case S_IFDIR: own = dotGit
        case S_IFREG:
            guard let link = Self.line(dotGit), link.hasPrefix("gitdir: ") else { return nil }
            own = Self.path(String(link.dropFirst("gitdir: ".count)), from: checkout)
        default: return nil
        }
        directory = canonical(own)
        if (info.st_mode & S_IFMT) == S_IFDIR {
            common = directory
        } else {
            guard let link = Self.line(directory + "/commondir") else { return nil }
            common = canonical(Self.path(link, from: directory))
        }
        topLevel = canonical(checkout)
        guard (common as NSString).lastPathComponent == ".git", Self.exists(common + "/objects"),
              !Self.exists(common + "/reftable"), Self.isPlain(common + "/config") else { return nil }
    }

    /// What the checkout has out.
    var head: Head? { Self.head(directory) }

    var branch: String? {
        guard case .branch(let name)? = head else { return nil }
        return name
    }

    /// The commit the checkout is on.
    var commit: String? {
        switch head {
        case .branch(let name)?: tip(name)
        case .detached(let commit)?: commit
        case nil: nil
        }
    }

    /// The commit the local branch `name` points at. Nil when there is none, or when only Git can tell.
    func tip(_ name: String) -> String? { Self.isPlainName(name) ? resolve("refs/heads/" + name) : nil }

    /// The commit the full ref `name` points at, such as `refs/remotes/origin/main`.
    func commit(_ name: String) -> String? { Self.isPlainName(name) && name.hasPrefix("refs/") ? resolve(name) : nil }

    /// The remote and the branch on it that the local branch `name` follows, from the repository's config.
    func upstream(of name: String) -> (remote: String, branch: String)? {
        guard let data = Self.read(common + "/config", limit: 1024 * 1024) else { return nil }
        var isInside = false
        var found: [String: String] = [:]
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                isInside = line == "[branch \"\(name)\"]"
            } else if isInside, let equals = line.firstIndex(of: "=") {
                found[line[..<equals].trimmingCharacters(in: .whitespaces).lowercased()] =
                    line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            }
        }
        guard let remote = found["remote"], let merge = found["merge"], merge.hasPrefix("refs/heads/") else { return nil }
        return (remote, String(merge.dropFirst("refs/heads/".count)))
    }

    /// The folder that has `branch` checked out. Nil when none has.
    func checkout(of branch: String) -> String? {
        if Self.head(common) == .branch(branch) { return (common as NSString).deletingLastPathComponent }
        let folder = common + "/worktrees"
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
            let own = folder + "/" + name
            guard Self.head(own) == .branch(branch), let link = Self.line(own + "/gitdir") else { continue }
            return (Self.path(link, from: own) as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// Whether this is a worktree of the repository `other` is a checkout of, as `git worktree list` has it.
    func isWorktree(of other: GitRefs) -> Bool {
        guard common == other.common, directory != common, let link = Self.line(directory + "/gitdir") else { return false }
        return canonical((Self.path(link, from: directory) as NSString).deletingLastPathComponent) == topLevel
    }

    /// Whether a merge, cherry-pick or revert waits to be finished in the checkout.
    var isMidOperation: Bool {
        ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD"].contains { Self.exists(directory + "/" + $0) }
    }

    // MARK: Reading

    private func resolve(_ ref: String) -> String? {
        // In Git's own order: packing writes the packed file before it deletes the loose one.
        if let loose = Self.line(common + "/" + ref) { return Self.isCommit(loose) ? loose : nil }
        guard let packed = Self.read(common + "/packed-refs", limit: 64 * 1024 * 1024) else { return nil }
        let wanted = Data((" " + ref + "\n").utf8)
        guard let found = packed.range(of: wanted) else { return nil }
        let start = packed[..<found.lowerBound].lastIndex(of: 0x0a).map { $0 + 1 } ?? packed.startIndex
        let commit = String(decoding: packed[start..<found.lowerBound], as: UTF8.self)
        return Self.isCommit(commit) ? commit : nil
    }

    private static func head(_ directory: String) -> Head? {
        guard let line = line(directory + "/HEAD") else { return nil }
        let prefix = "ref: refs/heads/"
        if line.hasPrefix(prefix) { return .branch(String(line.dropFirst(prefix.count))) }
        return isCommit(line) ? .detached(line) : nil
    }

    static func isCommit(_ text: String) -> Bool {
        (text.utf8.count == 40 || text.utf8.count == 64) && text.utf8.allSatisfy {
            (0x30...0x39).contains($0) || (0x61...0x66).contains($0)
        }
    }

    /// A branch name whose file is where its name says, inside `refs/heads`.
    private static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("\0") && !name.contains("\n")
            && name.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") }
    }

    /// Whether the config leaves the checkout beside its `.git`, and the branches in its files.
    private static func isPlain(_ config: String) -> Bool {
        guard let data = read(config, limit: 1024 * 1024) else { return false }
        for line in String(decoding: data, as: UTF8.self).lowercased().split(whereSeparator: \.isNewline) {
            let setting = line.filter { !$0.isWhitespace }
            if setting.hasPrefix("bare=") && setting != "bare=false" || setting == "bare" || setting.hasPrefix("worktree=")
                || setting.hasPrefix("refstorage=") && setting != "refstorage=files" || setting.hasPrefix("[include") {
                return false
            }
        }
        return true
    }

    private static func path(_ link: String, from folder: String) -> String {
        link.hasPrefix("/") ? link : (folder as NSString).appendingPathComponent(link)
    }

    private static func exists(_ path: String) -> Bool { access(path, F_OK) == 0 }

    /// The first line of a small file.
    private static func line(_ path: String) -> String? {
        guard let data = read(path, limit: 64 * 1024) else { return nil }
        return String(decoding: data.prefix { $0 != 0x0a && $0 != 0x0d }, as: UTF8.self)
    }

    private static func read(_ path: String, limit: Int) -> Data? {
        let file = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= limit else { return nil }
        var data = Data(count: Int(info.st_size))
        let size = data.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
        guard size >= 0 else { return nil }
        return data.prefix(size)
    }
}
