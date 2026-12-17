import Foundation
import TabProtocol

/// A tool call an agent asks permission for, in one shape for every provider: what kind of
/// action it is, and the command, files and web host it touches when the provider names
/// them. Anything the provider left out is nil or empty: unknown, not harmless.
struct AgentPermissionRequest: Sendable, Hashable {
    enum Kind: Sendable, Hashable { case read, edit, command, network, other }

    var provider: AgentChatProvider
    /// The tool by the provider's own name, such as `Bash` or Codex's `commandExecution`.
    var tool: String
    var kind: Kind
    var command: String?
    /// The files or folders it names, absolute where the provider gave them so.
    var paths: [String] = []
    /// The web host it reaches, when `AgentWebOrigin` reads its address unambiguously.
    var domain: String?
    var workingDirectory: String
}

/// Reads each provider's own approval request for what the approval boundary needs to know.
enum AgentPermissionRequests {
    /// A Claude `can_use_tool` request.
    static func claude(tool: String, input: [String: Any], directory: String) -> AgentPermissionRequest {
        let kind: AgentPermissionRequest.Kind
        switch tool {
        case "Read", "Glob", "Grep", "LS", "NotebookRead": kind = .read
        case "Edit", "Write", "MultiEdit", "NotebookEdit": kind = .edit
        case "Bash", "BashOutput", "KillShell", "KillBash": kind = .command
        case "WebFetch", "WebSearch": kind = .network
        default: kind = .other
        }
        let paths = ["file_path", "notebook_path", "path"].compactMap { input[$0] as? String }.filter { !$0.isEmpty }
        return AgentPermissionRequest(provider: .claude, tool: tool, kind: kind,
                                      command: kind == .command ? input["command"] as? String : nil,
                                      paths: Array(paths.prefix(64)), domain: domain(input["url"]), workingDirectory: directory)
    }

    /// A Codex approval: a command, a file change, or more permissions.
    static func codex(method: String, params: [String: Any], directory: String) -> AgentPermissionRequest {
        let network = (params["networkApprovalContext"] as? [String: Any])?["host"] as? String
        let kind: AgentPermissionRequest.Kind
        let tool: String
        switch method {
        case "item/commandExecution/requestApproval":
            kind = network != nil ? .network : .command
            tool = "commandExecution"
        case "item/fileChange/requestApproval":
            kind = .edit
            tool = "fileChange"
        default:
            kind = .other
            tool = "permissions"
        }
        let command = params["command"] as? String ?? (params["command"] as? [String])?.joined(separator: " ")
        let paths = ((params["grantRoot"] as? String).map { [$0] } ?? [])
            + ((params["changes"] as? [[String: Any]]) ?? []).compactMap { $0["path"] as? String }
        return AgentPermissionRequest(provider: .codex, tool: tool, kind: kind, command: command, paths: Array(paths.prefix(64)),
                                      domain: network.flatMap(AgentWebOrigin.host), workingDirectory: params["cwd"] as? String ?? directory)
    }

    /// An ACP `session/request_permission`'s tool call.
    static func acp(provider: AgentChatProvider, tool: [String: Any], directory: String) -> AgentPermissionRequest {
        let raw = tool["rawInput"] as? [String: Any] ?? [:]
        let kind: AgentPermissionRequest.Kind
        switch tool["kind"] as? String {
        case "read", "search": kind = .read
        case "edit", "delete", "move": kind = .edit
        case "execute": kind = .command
        case "fetch": kind = .network
        default: kind = .other
        }
        var paths = ["path", "file_path", "filePath"].compactMap { raw[$0] as? String }
        for location in (tool["locations"] as? [[String: Any]] ?? []).prefix(64) {
            if let path = location["path"] as? String, !paths.contains(path) { paths.append(path) }
        }
        let title = (tool["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Tool"
        return AgentPermissionRequest(provider: provider, tool: title, kind: kind,
                                      command: raw["command"] as? String ?? (raw["command"] as? [String])?.joined(separator: " "),
                                      paths: Array(paths.filter { !$0.isEmpty }.prefix(64)), domain: domain(raw["url"]),
                                      workingDirectory: directory)
    }

    /// Whether an edit of `path`, relative to `repository` or absolute, may touch a path
    /// `protected` protects: as named, as standardized, with its folder's links resolved, or
    /// with the file's own link followed. It fails closed: a path with a `.` or `..` component,
    /// one whose place can't be read, a symbolic link (dangling or not) and a file with another
    /// hard link all count as protected, since the write may land anywhere, so the user is asked.
    static func editsProtectedPath(_ path: String, in repository: String, protecting protected: AgentProtectedPaths) -> Bool {
        guard !path.isEmpty else { return false }
        guard !path.utf8.contains(0) else { return true }
        let absolute = path.hasPrefix("/") ? path : repository + "/" + path
        let standard = URL(fileURLWithPath: absolute).standardizedFileURL.path
        if protected.protects(absolute, in: repository) || protected.protects(standard, in: repository) { return true }
        if AgentApprovalGrant.hasDotComponent(absolute) { return true }
        if isLinkOrSharedFile(standard) { return true }
        guard let placed = AgentApprovalGrant.placed(absolute) else { return true }
        let root = URL(fileURLWithPath: repository).resolvingSymlinksInPath().path
        if protected.protects(placed, in: root) { return true }
        // The file's own link, should one appear between the checks above and this one.
        let target = URL(fileURLWithPath: standard).resolvingSymlinksInPath().path
        return target != placed && protected.protects(target, in: root)
    }

    /// Whether `path` is a symbolic link, or a file with more than one hard link: where a
    /// write to either lands isn't where its name says.
    private static func isLinkOrSharedFile(_ path: String) -> Bool {
        var status = stat()
        guard lstat(path, &status) == 0 else { return errno != ENOENT && errno != ENOTDIR }
        let type = status.st_mode & S_IFMT
        return type == S_IFLNK || (type != S_IFDIR && status.st_nlink > 1)
    }

    /// Whether `request` edits a protected path, so that only the user may allow it.
    static func editsProtectedPath(_ request: AgentPermissionRequest, protecting protected: AgentProtectedPaths) -> Bool {
        request.kind == .edit && request.paths.contains { editsProtectedPath($0, in: request.workingDirectory, protecting: protected) }
    }

    /// The host of a fetched address, read as strictly as grants read it.
    private static func domain(_ url: Any?) -> String? {
        (url as? String).flatMap(AgentWebOrigin.init)?.host
    }
}
