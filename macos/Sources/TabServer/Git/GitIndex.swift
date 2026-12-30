import CryptoKit
import Darwin
import Foundation

/// Git's index of a checkout: the files it has and what each looked like when Git last read or
/// wrote it. Reads versions 2 and 3 with SHA-1 and only entries that are as committed; anything
/// else (a conflict, a submodule, a sparse or split index) is nil, and callers ask Git.
struct GitIndex {
    private let bytes: Data
    /// Where each entry starts, in path order.
    private let entries: [Int]
    /// The tree the whole index was last written as or read from; nil once anything was staged since.
    let tree: String?
    /// The commits of every `.gitignore`, which with the folders' names decide what is ignored.
    let ignoreFiles: String

    private static let fixed = 62
    private static let hash = 20

    init?(_ data: Data) {
        let data = data.startIndex == 0 ? data : Data(data)
        var entries: [Int] = []
        var tree: String?
        var ignoreFiles = ""
        let isRead = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress, raw.count >= 12 + Self.hash, memcmp(base, "DIRC", 4) == 0 else { return false }
            let version = Self.long(base, 4), end = raw.count - Self.hash
            guard version == 2 || version == 3 else { return false }
            let count = Int(Self.long(base, 8))
            guard count <= raw.count / Self.fixed else { return false }
            entries.reserveCapacity(count)
            var at = 12
            for _ in 0..<count {
                guard at + Self.fixed < end else { return false }
                let type = Self.long(base, at + 24) & 0o170000
                // Only files and links as committed: no conflict or submodule, nor one Git was told not to check.
                guard type == 0o100000 || type == 0o120000, base.load(fromByteOffset: at + 60, as: UInt8.self) & 0xf0 == 0,
                      let stop = memchr(base + at + Self.fixed, 0, end - at - Self.fixed) else { return false }
                let length = UnsafeRawPointer(stop) - (base + at)
                entries.append(at)
                let name = ".gitignore".utf8.count
                if length >= Self.fixed + name, memcmp(base + at + length - name, ".gitignore", name) == 0 {
                    ignoreFiles += String(cString: (base + at + Self.fixed).assumingMemoryBound(to: CChar.self)) + " "
                        + Self.hex(base + at + 40) + "\n"
                }
                at += (length + 8) & ~7
            }
            while at < end {
                guard at + 8 <= end else { return false }
                let name = String(decoding: UnsafeRawBufferPointer(start: base + at, count: 4), as: UTF8.self)
                let size = Int(Self.long(base, at + 4))
                // These point at another index, or let Git skip looking at files.
                guard at + 8 + size <= end, !["link", "FSMN", "sdir", "UNTR"].contains(name) else { return false }
                if name == "TREE" { tree = Self.root(base + at + 8, size) }
                at += 8 + size
            }
            return at == end
        }
        guard isRead else { return nil }
        (bytes, self.entries, self.tree, self.ignoreFiles) = (data, entries, tree, ignoreFiles)
    }

    /// The root of the cached trees: an empty name, `<entries> <subtrees>\n`, then its hash unless it is stale.
    private static func root(_ start: UnsafeRawPointer, _ size: Int) -> String? {
        guard size > 2, start.load(as: UInt8.self) == 0, start.load(fromByteOffset: 1, as: UInt8.self) != UInt8(ascii: "-"),
              let line = memchr(start, 0x0a, size) else { return nil }
        let hash = UnsafeRawPointer(line) + 1
        return hash - start + Self.hash <= size ? hex(hash) : nil
    }

    // MARK: Moving to a copy

    /// This index for `copy`, a copy of the checkout at `original`: Git knows a file by its inode and
    /// times, which a copy doesn't share, so without this the copy's first status would read every
    /// file again. Nil when a file of the original isn't as Git left it, or the copy lacks one.
    /// Adapted from T3 Code's worktree checkout cache; see `THIRD_PARTY_NOTICES.md`.
    func moved(from original: String, to copy: String) -> Data? {
        let (from, to) = (open(original, O_RDONLY | O_DIRECTORY | O_CLOEXEC), open(copy, O_RDONLY | O_DIRECTORY | O_CLOEXEC))
        defer {
            if from >= 0 { close(from) }
            if to >= 0 { close(to) }
        }
        guard from >= 0, to >= 0 else { return nil }
        var result = bytes
        let isMoved = result.withUnsafeMutableBytes { raw -> Bool in
            let base = raw.baseAddress!
            for entry in entries {
                let path = UnsafePointer((base + entry + Self.fixed).assumingMemoryBound(to: CChar.self))
                var before = stat(), after = stat()
                guard fstatat(from, path, &before, AT_SYMLINK_NOFOLLOW) == 0, Self.isUnchanged(UnsafeRawPointer(base) + entry, before),
                      fstatat(to, path, &after, AT_SYMLINK_NOFOLLOW) == 0,
                      before.st_size == after.st_size, before.st_mode == after.st_mode else { return false }
                Self.store(after.st_ctimespec.tv_sec, base, entry)
                Self.store(after.st_ctimespec.tv_nsec, base, entry + 4)
                Self.store(after.st_mtimespec.tv_sec, base, entry + 8)
                Self.store(after.st_mtimespec.tv_nsec, base, entry + 12)
                Self.store(after.st_dev, base, entry + 16)
                Self.store(after.st_ino, base, entry + 20)
            }
            return true
        }
        guard isMoved else { return nil }
        let end = result.count - Self.hash
        result.replaceSubrange(end..., with: Data(Insecure.SHA1.hash(data: result[..<end])))
        return result
    }

    // MARK: Comparing with the files

    /// What is in the checkout's folders that the index doesn't have: paths, a folder ending in `/`.
    /// Nil when any file isn't surely as the index has it, by what Git itself goes by. `written` is
    /// when the index was: a file changed since, or in the same instant, may differ unseen.
    func untracked(in checkout: String, written: timespec) -> [String]? {
        let root = open(checkout, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard root >= 0 else { return nil }
        defer { close(root) }
        // Each folder with files of the index, and how many files and folders it should hold.
        var folders: [(path: String, length: Int, first: Int, count: Int)] = [("", 0, 0, 1)]
        let isSame = bytes.withUnsafeBytes { raw -> Bool in
            let base = raw.baseAddress!
            // The folders the entry before is in, outermost first.
            var inside = [0]
            for entry in entries {
                let path = base + entry + Self.fixed
                var info = stat()
                guard fstatat(root, path.assumingMemoryBound(to: CChar.self), &info, AT_SYMLINK_NOFOLLOW) == 0,
                      Self.isUnchanged(base + entry, info),
                      (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec) < (written.tv_sec, written.tv_nsec) else { return false }
                while let last = inside.last, inside.count > 1 {
                    let folder = folders[last]
                    if memcmp(base + folder.first, path, folder.length) == 0 { break }
                    inside.removeLast()
                }
                var start = folders[inside.last!].length
                while let slash = memchr(path + start, Int32(UInt8(ascii: "/")), strlen((path + start).assumingMemoryBound(to: CChar.self))) {
                    let length = UnsafeRawPointer(slash) - path + 1
                    folders[inside.last!].count += 1
                    inside.append(folders.count)
                    folders.append((String(decoding: UnsafeRawBufferPointer(start: path, count: length), as: UTF8.self), length,
                                    entry + Self.fixed, 0))
                    start = length
                }
                folders[inside.last!].count += 1
            }
            return true
        }
        guard isSame else { return nil }
        var extra: [String] = []
        var known: Set<String>?
        for folder in folders {
            // Never through a link: Git doesn't follow one that stands where a folder was.
            let file = folder.path.isEmpty ? dup(root) : openat(root, folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard file >= 0, let stream = fdopendir(file) else {
                if file >= 0 { close(file) }
                return nil
            }
            defer { closedir(stream) }
            rewinddir(stream)
            var names: [(String, Bool)] = []
            var count = 0
            while let item = readdir(stream) {
                let isDots = withUnsafeBytes(of: &item.pointee.d_name) { name in
                    name[0] == UInt8(ascii: ".") && (name[1] == 0 || name[1] == UInt8(ascii: ".") && name[2] == 0)
                }
                if isDots { continue }
                count += 1
            }
            if count == folder.count { continue }
            guard count > folder.count else { return nil }
            rewinddir(stream)
            while let item = readdir(stream) {
                let name = withUnsafeBytes(of: &item.pointee.d_name) {
                    String(decoding: $0.prefix(Int(item.pointee.d_namlen)), as: UTF8.self)
                }
                if name != ".", name != "..", folder.path + name != ".git" { names.append((name, item.pointee.d_type == DT_DIR)) }
            }
            let tracked = known ?? Set(paths() + folders.map(\.path))
            known = tracked
            let found = names.map { folder.path + $0.0 + ($0.1 ? "/" : "") }.filter { !tracked.contains($0) }
            // A name spelled otherwise on disk than in the index leaves the numbers unexplained.
            guard found.count == count - folder.count else { return nil }
            extra += found
            guard extra.count <= 256 else { return nil }
        }
        return extra
    }

    private func paths() -> [String] {
        bytes.withUnsafeBytes { raw in
            entries.map { String(cString: (raw.baseAddress! + $0 + Self.fixed).assumingMemoryBound(to: CChar.self)) }
        }
    }

    /// Whether `info` is what the entry at `entry` records. Not its device, whose number may change with a restart.
    private static func isUnchanged(_ entry: UnsafeRawPointer, _ info: stat) -> Bool {
        let mode = long(entry, 24)
        return long(entry, 0) == cut(info.st_ctimespec.tv_sec) && long(entry, 4) == cut(info.st_ctimespec.tv_nsec)
            && long(entry, 8) == cut(info.st_mtimespec.tv_sec) && long(entry, 12) == cut(info.st_mtimespec.tv_nsec)
            && long(entry, 20) == cut(info.st_ino) && long(entry, 36) == cut(info.st_size)
            && mode & 0o170000 == UInt32(info.st_mode & S_IFMT)
            && (mode & 0o170000 == 0o120000 || (mode & 0o100 != 0) == (info.st_mode & 0o100 != 0))
    }

    private static func cut<Value: BinaryInteger>(_ value: Value) -> UInt32 { UInt32(truncatingIfNeeded: value) }

    private static func long(_ base: UnsafeRawPointer, _ at: Int) -> UInt32 {
        UInt32(bigEndian: base.loadUnaligned(fromByteOffset: at, as: UInt32.self))
    }

    private static func store<Value: BinaryInteger>(_ value: Value, _ base: UnsafeMutableRawPointer, _ at: Int) {
        base.storeBytes(of: cut(value).bigEndian, toByteOffset: at, as: UInt32.self)
    }

    private static func hex(_ hash: UnsafeRawPointer) -> String {
        UnsafeRawBufferPointer(start: hash, count: Self.hash).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }
}
