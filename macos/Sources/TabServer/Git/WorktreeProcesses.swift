import Darwin
import Foundation
import TabCore

/// Stops processes still working inside a worktree before its files are
/// removed: SIGTERM, then SIGKILL, never touching a process that was replaced
/// by another with the same pid.
enum WorktreeProcesses {
    static func stop(in directory: String, timeout: TimeInterval = 3) throws {
        let directory = canonical(directory)
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let inside = try workingDirectories().filter { Self.isInside($0.1, directory) }
            if inside.isEmpty { return }
            if inside.contains(where: { $0.0 <= 1 || $0.0 == getpid() }) {
                throw gitError("The server is running from this worktree; files were preserved")
            }
            if Date() >= deadline {
                throw gitError("Processes are still using this worktree; files were preserved")
            }
            for (pid, _) in inside {
                guard let before = identity(pid) else { continue }
                for signal in [SIGTERM, SIGKILL] {
                    let stillHere = try workingDirectories().contains { $0.0 == pid && Self.isInside($0.1, directory) }
                    if !stillHere || identity(pid) != before { break }
                    if kill(pid, signal) != 0, errno != ESRCH, identity(pid) == before {
                        throw gitError("Couldn't stop process \(pid): \(String(cString: strerror(errno)))")
                    }
                    usleep(100_000)
                }
            }
        }
    }

    static func isInside(_ path: String, _ directory: String) -> Bool {
        path == directory || path.hasPrefix(directory.hasSuffix("/") ? directory : directory + "/")
    }

    /// The working directory of every process of this user, asked of the kernel, which takes a
    /// few milliseconds where `lsof` takes a good part of a second. Other users' can't be read.
    static func workingDirectories() throws -> [(pid_t, String)] {
        var pids: [pid_t] = []
        var count = proc_listallpids(nil, 0)
        // Processes start between asking how many there are and listing them.
        repeat {
            guard count > 0 else { throw gitError("Couldn't list processes: \(String(cString: strerror(errno)))") }
            pids = [pid_t](repeating: 0, count: Int(count) + 64)
            count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        } while Int(count) >= pids.count
        guard count > 0 else { throw gitError("Couldn't list processes: \(String(cString: strerror(errno)))") }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        return pids.prefix(Int(count)).compactMap { pid in
            guard pid > 0, proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
            let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            return path.isEmpty ? nil : (pid, path)
        }
    }

    /// The process's start time, which tells a reused pid apart.
    static func identity(_ pid: pid_t) -> String? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return "\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)"
    }
}
