/// Why a provider can't start a conversation, as its last check found: its CLI is
/// missing, too old or signed out. The model menu shows it on the provider, and the
/// composer warns when it is the chosen one.
public struct AgentProviderUnavailability: Equatable, Sendable {
    /// A word or two beside the provider in the menu, such as "Signed out".
    public var badge: String
    /// The short line atop the provider's models.
    public var reason: String
    /// The whole explanation, such as "Codex: Unavailable. Run `codex login` in a terminal to sign in."
    public var detail: String
    /// The command line that signs it in, when signing in is the fix.
    public var signInCommand: String?

    /// What the model menu offers to fix it in Settings, such as "Install in Settings…".
    public var setUpTitle = "Open in Settings…"

    /// Nil when the provider can run, or hasn't been checked. `computer` names the remote
    /// computer the pane runs on; nil on this Mac.
    public init?(_ provider: AgentProviderConfig, health: AgentProviderHealth?, computer: String? = nil) {
        guard provider.enabled, let health, health.status == .error else { return nil }
        if !health.installed {
            (badge, reason) = ("Not installed", "\(provider.kind.name) wasn't found on \(computer ?? "this Mac")")
            setUpTitle = "Install in Settings…"
        } else if health.versionAdvisory?.status == .unsupported {
            badge = "Update needed"
            setUpTitle = "Update in Settings…"
            reason = health.versionAdvisory?.minimumVersion.map { "Needs \(provider.kind.name) \($0) or later" } ?? "This version is too old"
        } else if health.auth == .signedOut {
            (badge, reason) = ("Signed out", "Not signed in")
            signInCommand = health.signInCommand
        } else {
            (badge, reason) = ("Unavailable", "It can't run now")
        }
        let message = health.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        detail = "\(provider.title): Unavailable. " + (message.isEmpty ? "\(reason)." : message)
    }
}
