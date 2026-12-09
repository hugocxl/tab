import AppKit
import TabCore

/// The pages the command palette can open on.
public enum PalettePage: Hashable, Sendable {
    case root
    /// Go to File.
    case files
    /// Find in Files.
    case find
    case branches(RepositoryId)
    case newBranch(RepositoryId)
    case changes(RepositoryId)
    case worktrees(RepositoryId)
    /// Detached Terminals of a repository: running terminals no tab shows.
    case terminals(RepositoryId)
    case repositories
    case workspaces
    /// New Terminal in Repository, or New Agent in Repository for `.agent`.
    case newInRepository(PaneKind)
    /// The branch New Terminal in Repository's new worktrees of a repository start from.
    case worktreeBase(RepositoryId)
    case themes
    /// Open Repository on this computer or another one.
    case addRepository(ServerId)
}

/// UI the sidebar, menus and palette open in the main window.
@MainActor
public protocol WindowActions: AnyObject {
    func openPalette(_ page: PalettePage)
    /// The New Worktree dialog for a repository.
    func newWorktree(parent: RepositoryId)
    /// Renames a repository or worktree in a small editor near `anchor`.
    func rename(repository: RepositoryId, anchor: NSView?)
    func newWorkspace(adding repository: RepositoryId?, anchor: NSView?)
    func renameWorkspace(_ id: WorkspaceId, anchor: NSView?)
    /// Add Repository: the Open Repository page, or a Local/Remote choice.
    func addRepository(anchor: NSView?)
    /// The New Project sheet.
    func newProject(anchor: NSView?)
    func showSettings()
}
