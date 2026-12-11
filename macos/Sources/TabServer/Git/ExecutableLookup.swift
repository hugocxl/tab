import Foundation

/// Finds programs such as `git`, `gh` and `rg` for a server that may have
/// been started from the app with a minimal `PATH`.
struct ExecutableLookup: Sendable {
    /// Folders searched after `PATH`.
    static let fallbackFolders = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]

    private let find: @Sendable (String) -> String?

    init(_ find: @escaping @Sendable (String) -> String?) {
        self.find = find
    }

    /// `PATH`, then Homebrew's and the system's folders.
    static let system = ExecutableLookup { name in
        locate(name, path: ProcessInfo.processInfo.environment["PATH"] ?? "")
    }

    func callAsFunction(_ name: String) -> String? { find(name) }

    static func locate(_ name: String, path: String) -> String? {
        let folders = path.split(separator: ":").map(String.init) + fallbackFolders
        for folder in folders where folder.hasPrefix("/") {
            let candidate = (folder as NSString).appendingPathComponent(name)
            var info = stat()
            guard stat(candidate, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, (info.st_mode & 0o111) != 0 else {
                continue
            }
            return candidate
        }
        return nil
    }
}
