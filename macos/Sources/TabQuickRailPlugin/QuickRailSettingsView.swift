import AppKit
import SwiftUI
import TabApp
import TabCore

/// What the configuration page shows live.
@MainActor
final class QuickRailStatus: ObservableObject {
    @Published var screenRecordingAllowed = CGPreflightScreenCaptureAccess()
    @Published var listShortcutProblem: String?
    @Published var captureShortcutProblem: String?

    func refreshPermissions() {
        let allowed = CGPreflightScreenCaptureAccess()
        if allowed != screenRecordingAllowed { screenRecordingAllowed = allowed }
    }
}

/// Settings → Plugins → Quick Rail.
struct QuickRailSettingsView: View {
    let store: SettingsStore
    let config: QuickRailConfig
    @ObservedObject var status: QuickRailStatus
    @Environment(\.settingsTheme) private var theme
    @State private var recordError: String?

    var body: some View {
        Form {
            Section {
                Picker("Screen edge", selection: binding(\.edge)) {
                    Text("Right").tag(QuickRailConfig.Edge.right)
                    Text("Left").tag(QuickRailConfig.Edge.left)
                }
                .listRowBackground(theme?.card)
                Toggle("Show idle tabs", isOn: binding(\.showsIdle))
                    .listRowBackground(theme?.card)
            } header: {
                header("Rail", detail: "Your tabs on the edge of every screen while you use another app, over any Space and full-screen app. Rest the pointer on it to see your tabs as the sidebar shows them, and on a tab to see its panes live beside it: click a pane to type in it, click a card to open it in Tab. It steps aside while Tab is active. Drag it to move it along the edge.")
            }

            Section {
                shortcutRow("Show tabs", chord: config.listShortcut, problem: status.listShortcutProblem, keyPath: \.listShortcut)
                shortcutRow("Screenshot to an agent", chord: config.captureShortcut, problem: status.captureShortcutProblem,
                            keyPath: \.captureShortcut)
            } header: {
                header("Shortcuts", detail: "Work from any other app and need no extra permission. Use ↑ ↓ to preview tabs, Return to open one in Tab and Esc to close.")
            } footer: {
                if let recordError {
                    Text(recordError).foregroundStyle(theme?.danger ?? .red)
                }
            }

            Section {
                LabeledContent("Screen Recording") {
                    HStack(spacing: 8) {
                        Text(status.screenRecordingAllowed ? "Allowed" : "Not allowed")
                            .foregroundStyle(status.screenRecordingAllowed ? (theme?.secondaryText ?? .secondary) : (theme?.danger ?? .red))
                        if !status.screenRecordingAllowed {
                            Button("Allow…") {
                                if !CGRequestScreenCaptureAccess() { PrivacyPermission.openSettings("Privacy_ScreenCapture") }
                                status.refreshPermissions()
                            }
                        }
                    }
                }
                .listRowBackground(theme?.card)
            } header: {
                header("Permissions", detail: "Screenshots for agents need Screen Recording. The rail and its windows are left out of them.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background { theme?.background.ignoresSafeArea() }
        .onAppear { status.refreshPermissions() }
    }

    private func shortcutRow(_ title: String, chord: KeyChord?, problem: String?,
                             keyPath: WritableKeyPath<QuickRailConfig, KeyChord?>) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                if let problem {
                    Text(problem).foregroundStyle(theme?.danger ?? .red)
                }
                ShortcutRecorderField(
                    chord: chord,
                    placeholder: "Click to record",
                    label: title,
                    onRecord: { record($0, keyPath: keyPath) },
                    onError: { recordError = $0 }
                )
                .fixedSize()
                if chord != nil {
                    Button("Clear") {
                        var next = config
                        next[keyPath: keyPath] = nil
                        save(next)
                    }
                }
            }
        }
        .listRowBackground(theme?.card)
    }

    private func record(_ chord: KeyChord, keyPath: WritableKeyPath<QuickRailConfig, KeyChord?>) -> String? {
        if let problem = QuickRailShortcutRules.problem(with: chord, keymap: store.settings.keymap) { return problem }
        var next = config
        next[keyPath: keyPath] = chord
        if next.listShortcut != nil, next.listShortcut == next.captureShortcut {
            return "\(chord.display) is already the other Quick Rail shortcut."
        }
        save(next)
        recordError = nil
        return nil
    }

    private func header(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail)
                .font(.subheadline)
                .fontWeight(.regular)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<QuickRailConfig, Value>) -> Binding<Value> {
        Binding(
            get: { config[keyPath: keyPath] },
            set: { value in
                var next = config
                next[keyPath: keyPath] = value
                save(next)
            }
        )
    }

    private func save(_ next: QuickRailConfig) {
        guard next != config else { return }
        store.updatePluginConfig(.quickRail, next)
    }
}

/// Which recorded chords can be Quick Rail shortcuts.
enum QuickRailShortcutRules {
    static func problem(with chord: KeyChord, keymap: Keymap) -> String? {
        guard !chord.modifiers.intersection([.command, .control, .option]).isEmpty else {
            return "Use ⌘, ⌃ or ⌥ so the shortcut doesn't block typing."
        }
        guard !chord.modifiers.contains(.function) else {
            return "Shortcuts with fn can't be used system-wide."
        }
        guard KeyCodes.virtualKeyCode(for: chord.key) != nil else {
            return "Quick Rail can't listen for \(chord.display)."
        }
        if keymap.action(for: chord) != nil {
            return "Tab already uses \(chord.display)."
        }
        return nil
    }
}
