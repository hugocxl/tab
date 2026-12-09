import AppKit
import TabCore

/// `tab://new?prompt=…&repository=…&provider=…` links, such as one-click fixes in a pull
/// request comment: a new agent pane with the prompt as an unsent draft. A link never
/// sends anything, nor changes access, branch or worktree.
extension AppModel {
    struct PromptLink: Equatable {
        var prompt: String
        /// A repository's name or folder; nil is the current repository.
        var repository: String?
        var provider: AgentChatProvider
        /// Characters people can't see were taken out of the prompt.
        var strippedInvisible: Bool

        static let maxPromptCharacters = 8000

        init?(_ url: URL) {
            guard url.scheme == "tab", url.host == "new",
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
            func value(_ name: String) -> String? {
                items.first { $0.name == name }?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard let raw = value("prompt"), !raw.isEmpty else { return nil }
            let (clean, stripped) = Self.visible(raw)
            guard !clean.isEmpty else { return nil }
            prompt = String(clean.prefix(Self.maxPromptCharacters))
            // Links made before folders were called repositories say `project`.
            repository = (value("repository") ?? value("project")).flatMap { $0.isEmpty ? nil : $0 }
            provider = value("provider")?.lowercased() == "codex" ? .codex : .claude
            strippedInvisible = stripped
        }

        /// `text` without zero-width, direction and tag characters, which could hide
        /// instructions from the person reading the draft.
        static func visible(_ text: String) -> (String, Bool) {
            var stripped = false
            let scalars = text.unicodeScalars.filter { scalar in
                let hidden = (0x200B...0x200F).contains(scalar.value) || (0x202A...0x202E).contains(scalar.value)
                    || (0x2060...0x2064).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
                    || scalar.value == 0xFEFF || (0xE0000...0xE007F).contains(scalar.value)
                if hidden { stripped = true }
                return !hidden
            }
            return (String(String.UnicodeScalarView(scalars)), stripped)
        }
    }

    /// Opens `url`'s prompt as a draft in a new agent pane; false when it isn't a prompt link.
    @discardableResult
    func openPromptLink(_ url: URL) -> Bool {
        guard let link = PromptLink(url) else { return false }
        var target: RepositoryId?
        if let wanted = link.repository {
            let expanded = TabDirs.expandHome(wanted)
            target = state.repositories.first { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }?.id
                ?? state.repositories.first { $0.directory.rawValue == expanded }?.id
            if target == nil { presenter?.showToast("No repository named \(wanted); the draft opened in the current repository.", style: .info) }
        }
        guard let pane = newAgent(in: target, provider: link.provider) else { return true }
        presenter?.bringToFront()
        let fill = { [weak self] () -> Bool in
            guard let agent = self?.controller(for: pane) as? AgentPaneController else { return false }
            agent.prefill(link.prompt)
            return true
        }
        if !fill() { DispatchQueue.main.async { _ = fill() } }
        if link.strippedInvisible {
            presenter?.showToast("Hidden characters were removed from the linked prompt. Read it before sending.", style: .info)
        }
        return true
    }
}
