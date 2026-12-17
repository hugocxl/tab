import Darwin
import Foundation

/// Files inside a repository folder reached one component at a time with
/// `openat` and `O_NOFOLLOW`, so a folder swapped for a symbolic link between
/// a check and the use can't send a read or a delete outside the repository.
enum NoFollowFiles {
    /// An open folder, closed when it goes away.
    final class Folder {
        let fd: Int32

        init(fd: Int32) { self.fd = fd }
        deinit { close(fd) }
    }

    /// The folder holding `relative` inside `root`, and the last component's name.
    /// `root` itself may be reached through links; nothing below it may.
    static func parent(of relative: String, in root: String) throws -> (Folder, String) {
        let components = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let name = components.last, !relative.isEmpty, !relative.hasPrefix("/"),
              !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("\0") }) else {
            throw gitError("Invalid repository-relative path")
        }
        let top = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard top >= 0 else { throw gitError("Couldn't open the repository: \(String(cString: strerror(errno)))") }
        var folder = Folder(fd: top)
        for component in components.dropLast() {
            let next = openat(folder.fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else {
                if errno == ELOOP || errno == ENOTDIR { throw gitError("Path traverses a symbolic link") }
                throw gitError("Couldn't open \(component): \(String(cString: strerror(errno)))")
            }
            folder = Folder(fd: next)
        }
        return (folder, name)
    }

    /// The `lstat` of `relative` inside `root`, through no link.
    static func info(_ relative: String, in root: String) throws -> stat {
        let (folder, name) = try parent(of: relative, in: root)
        var info = stat()
        guard fstatat(folder.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw gitError("Couldn't read \(relative): \(String(cString: strerror(errno)))")
        }
        return info
    }

    /// Deletes the file (or the link itself) `relative` inside `root`; never a folder.
    static func unlinkFile(_ relative: String, in root: String) throws {
        let (folder, name) = try parent(of: relative, in: root)
        var info = stat()
        guard fstatat(folder.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw gitError("Couldn't delete \(relative): \(String(cString: strerror(errno)))")
        }
        if (info.st_mode & S_IFMT) == S_IFDIR { throw gitError("Refusing to recursively discard a directory") }
        guard unlinkat(folder.fd, name, 0) == 0 else {
            throw gitError("Couldn't delete \(relative): \(String(cString: strerror(errno)))")
        }
    }

    /// The first `limit` bytes of the regular file `relative` inside `root`, or nil
    /// when it is missing, a link, not a regular file, or (with `whole`) larger than `limit`.
    static func read(_ relative: String, in root: String, limit: Int, whole: Bool) -> Data? {
        guard let (folder, name) = try? parent(of: relative, in: root) else { return nil }
        // Non-blocking, so a FIFO can't hold the request; it fails the regular-file check anyway.
        let fd = openat(folder.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        if whole, info.st_size > off_t(limit) { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count <= limit {
            let wanted = min(buffer.count, limit + 1 - data.count)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, wanted) }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            data.append(contentsOf: buffer[0 ..< count])
        }
        if data.count > limit {
            if whole { return nil }
            data = data.prefix(limit)
        }
        return data
    }
}
