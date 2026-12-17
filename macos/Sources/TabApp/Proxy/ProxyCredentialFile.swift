import AppKit
import Darwin
import Foundation
import TabCore

/// Where ssh's proxy command reads the whole-app proxy, credentials
/// included: `proxy.json` in a folder only this user can open (0700), the
/// file itself 0600, so the password is never in any process's environment.
/// One per app run; the path stays the same while the proxy changes, so ssh
/// connections set up earlier read the current proxy. It is removed when
/// the proxy stops applying to the whole app and when the app quits, and
/// folders left by runs that ended without quitting are swept at launch.
@MainActor
public final class ProxyCredentialFile {
    nonisolated static let prefix = "tab-proxy-"

    /// The folder holding the file, made on first use.
    public let directory: URL
    /// The file, while it exists.
    public private(set) var file: URL?
    nonisolated(unsafe) private var quitObserver: NSObjectProtocol?

    nonisolated public init(parent: URL = FileManager.default.temporaryDirectory) {
        directory = parent.appendingPathComponent("\(Self.prefix)\(getpid())-\(UUID().uuidString)", isDirectory: true)
        Self.sweep(parent)
        quitObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                              object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.remove() }
        }
    }

    deinit {
        if let quitObserver { NotificationCenter.default.removeObserver(quitObserver) }
        try? FileManager.default.removeItem(at: directory)
    }

    /// Writes `proxy` to the file, replacing what it held, and returns its path.
    @discardableResult
    public func write(_ proxy: ProxySettings) throws -> URL {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(proxy)
        try makeDirectory()
        let target = directory.appendingPathComponent("proxy.json")
        let temporary = directory.appendingPathComponent(".proxy-\(UUID().uuidString)")
        let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw TunnelError("could not write the proxy file: \(String(cString: strerror(errno)))") }
        var failure: String?
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else {
                    failure = String(cString: strerror(errno))
                    return
                }
                offset += written
            }
        }
        fchmod(descriptor, 0o600)
        close(descriptor)
        guard failure == nil, rename(temporary.path, target.path) == 0 else {
            unlink(temporary.path)
            throw TunnelError("could not write the proxy file: \(failure ?? String(cString: strerror(errno)))")
        }
        file = target
        return target
    }

    /// Removes the file and its folder.
    public func remove() {
        file = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeDirectory() throws {
        var info = stat()
        if lstat(directory.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
                throw TunnelError("the proxy folder is not private")
            }
            chmod(directory.path, 0o700)
            return
        }
        guard mkdir(directory.path, 0o700) == 0 else {
            throw TunnelError("could not make the proxy folder: \(String(cString: strerror(errno)))")
        }
        chmod(directory.path, 0o700)
    }

    /// Removes the folders of app runs that are no longer running.
    nonisolated static func sweep(_ parent: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        for name in names where name.hasPrefix(prefix) {
            let pid = name.dropFirst(prefix.count).prefix { $0.isNumber }
            guard let pid = pid_t(pid), pid != getpid(), kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: parent.appendingPathComponent(name))
        }
    }
}
