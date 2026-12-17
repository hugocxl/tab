import TabClient
import TabCore
import TabProtocol
import AppKit

/// What the conversation may do without asking, chosen under Permissions in the composer's
/// model menu. The menu offers `AgentPermissionLevel`s, the same for every provider; each is
/// sent as the access mode and native mode its provider maps it to.
extension AgentPaneController {
    /// The levels the selected provider honors; none before there is a conversation to set.
    var permissionLevels: [AgentPermissionLevel] {
        guard snapshot != nil, snapshot?.status != .closed else { return [] }
        return AgentPermissionLevel.levels(for: selection.provider)
    }

    /// The level shown: the one chosen and not yet confirmed by the server, else the
    /// conversation's own for the selected provider, else the default.
    var permissionLevel: AgentPermissionLevel {
        if let chosenPermission { return chosenPermission }
        guard let snapshot, snapshot.provider == selection.provider else { return .default }
        return AgentPermissionLevel(provider: snapshot.provider, access: snapshot.accessMode,
                                    native: snapshot.nativePermissionMode)
    }

    /// Whether a choice can be sent now: not while one is under way, nor while reconnecting.
    private var canSendPermission: Bool {
        !disposed && created && !needsAuthoritativeSnapshot && nativeModeTask == nil && commandTask == nil
    }

    /// Chooses `level` for the conversation and as the next one's default. It applies from the
    /// next message; Tab's own answers to waiting requests follow at once.
    func choosePermission(_ level: AgentPermissionLevel) {
        chosenPermission = level
        persistSelection()
        syncPermission()
        updateControls()
    }

    /// Sends what `chosenPermission` maps to, when it differs from the conversation's. The
    /// access mode goes at once; a native mode waits until the conversation runs the selected
    /// provider, since another provider would refuse it.
    func syncPermission() {
        guard let level = chosenPermission, canSendPermission, let snapshot, snapshot.status != .closed else { return }
        let wanted = level.settings(for: selection.provider)
        let sameProvider = snapshot.provider == selection.provider
        let access = wanted.access != (snapshot.accessMode ?? .standard) ? wanted.access : nil
        let native: AgentNativePermissionMode?? = sameProvider && wanted.native != snapshot.nativePermissionMode ? .some(wanted.native)
            : !sameProvider && snapshot.nativePermissionMode != nil ? .some(nil) : nil
        guard access != nil || native != nil else {
            if sameProvider { chosenPermission = nil }
            return
        }
        let generation = connectionGeneration
        nativeModeTask = Task { @MainActor [weak self] in
            do {
                guard let self else { return }
                if let native {
                    guard let conversationRequest = self.conversationRequest else {
                        throw ModelError("This server can't change the agent's permission mode.")
                    }
                    let reply = try await conversationRequest(.setNativePermissionMode(session: self.session, mode: native))
                    if case .snapshot(let result) = reply, !self.disposed { self.accept(result, generation: generation) }
                }
                if let access, !self.disposed {
                    let result = try await self.request(.setAccess(session: self.session, mode: access))
                    self.accept(result, generation: generation)
                }
                self.nativeModeTask = nil
            } catch {
                guard let self, !self.disposed else { return }
                self.nativeModeTask = nil
                // The backend refused: show what the conversation really has, and say why.
                self.chosenPermission = nil
                var message = ""
                if case .server(let reply)? = error as? ClientError { message = reply.message }
                if (error as? ClientError)?.serverCode == .unsupported, !message.isEmpty {
                    self.showNotice(message, kind: .warning)
                } else {
                    self.showError(error)
                }
            }
            guard let self else { return }
            if self.chosenPermission == level {
                // The server's answer is now the truth, as when an agent's own access caps it;
                // only a native mode waiting for the provider to change stays chosen.
                if sameProvider { self.chosenPermission = nil }
            } else if self.chosenPermission != nil {
                // A choice made while this one was on its way.
                self.syncPermission()
            }
            self.updateControls()
        }
    }

    /// The model menu's Permissions entry: each level the selected provider honors, with what
    /// it lets the provider do, and the reason beside any the backend would refuse.
    func permissionMenuItem(theme: AppTheme) -> NSMenuItem? {
        let levels = permissionLevels
        guard !levels.isEmpty else { return nil }
        let provider = selection.provider
        let current = permissionLevel
        let heading = NSMenuItem(title: "Permissions", action: nil, keyEquivalent: "")
        heading.image = AppIcon.shield.image(size: 16, color: theme.fgMuted)
        heading.preferredImageVisibility = .visible
        heading.badge = NSMenuItemBadge(string: current.title)
        heading.setAccessibilityLabel("Permissions, \(current.title)")
        let submenu = NSMenu(title: "Permissions")
        submenu.autoenablesItems = false
        let note = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        note.attributedTitle = NSAttributedString(
            string: "What \(provider.name) may do without asking.\nApplies from your next message.",
            attributes: [.font: AppFont.small, .foregroundColor: NSColor.secondaryLabelColor])
        note.isEnabled = false
        submenu.addItem(note)
        let enabled = canEditSelection && nativeModeTask == nil
        for level in levels {
            let reason = level.settings(for: provider).native.flatMap { nativePermissionModeUnavailable?($0) }
            let item = AgentPermissionMenuItem(level: level, title: level.title, subtitle: reason ?? level.summary(for: provider),
                                               help: [level.help(for: provider), reason].compactMap { $0 }.joined(separator: " ")) { [weak self] in
                self?.choosePermission(level)
            }
            item.state = current == level ? .on : .off
            // A level already on stays choosable away from, never into.
            item.isEnabled = enabled && reason == nil
            submenu.addItem(item)
        }
        heading.submenu = submenu
        return heading
    }
}

/// A menu item that runs a closure, with a short second line where macOS shows one and its
/// help as its tooltip, so a disabled choice still says why.
@MainActor
final class AgentPermissionMenuItem: NSMenuItem {
    let level: AgentPermissionLevel
    private let choose: () -> Void

    init(level: AgentPermissionLevel, title: String, subtitle: String, help: String, choose: @escaping () -> Void) {
        self.level = level
        self.choose = choose
        super.init(title: title, action: #selector(chosen), keyEquivalent: "")
        target = self
        toolTip = help
        // A short second line keeps the menu narrow; the help holds the whole of it.
        self.subtitle = subtitle
        setAccessibilityHelp(help)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func chosen() { choose() }
}
