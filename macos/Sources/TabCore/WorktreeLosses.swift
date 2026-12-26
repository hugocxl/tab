import Foundation

/// What removing a worktree loses, one rule for the app's question and the
/// command line's refusal, so neither deletes what the other would ask about.
extension WorktreeRemoval {
    /// What removing the worktree loses beyond what a build makes again, or
    /// can't be told, each as a clause; empty when nothing is.
    public var losses: [String] {
        var losses: [String] = []
        if dirty { losses.append("its uncommitted changes are discarded") }
        if branch == nil { losses.append("it isn't on a branch, so commits made in it may be lost") }
        let ignored = ignoredPaths ?? []
        let lost = ignored.filter { !Self.isRebuildable($0) }
        if !lost.isEmpty {
            losses.append("files Git ignores are deleted: " + lost.prefix(5).joined(separator: ", ")
                + (lost.count > 5 ? " and more" : ""))
        } else if ignoredPaths == nil || ignored.count >= 50 {
            // The server lists at most 50 ignored paths, so a full list may hide more.
            losses.append("files Git ignores may be deleted")
        }
        return losses
    }

    /// Folders that dependency managers and builds fill and fill again,
    /// which closing a worktree may delete without asking.
    public static let rebuildableFolders: Set<String> = [
        "node_modules", ".build", "dist", "target", ".next", ".nuxt", ".turbo", ".cache",
        ".parcel-cache", "DerivedData", ".gradle", "Pods", ".venv", "venv", "__pycache__",
        ".pytest_cache", ".mypy_cache", ".swiftpm", ".dart_tool",
    ]

    /// An ignored path as `git status` lists it: a whole folder ends in `/`.
    public static func isRebuildable(_ path: String) -> Bool {
        guard path.hasSuffix("/") else { return false }
        return rebuildableFolders.contains(String(path.dropLast().split(separator: "/").last ?? ""))
    }
}
