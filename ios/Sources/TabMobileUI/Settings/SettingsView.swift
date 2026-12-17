import SwiftUI
import TabMobileKit
import TabProtocol
import UserNotifications

/// Settings: paired Macs, notifications, the terminal's text and themes, and versions.
struct SettingsView: View {
    let app: AppModel
    @Bindable var preferences: Preferences
    var onPair: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var forgetting: ServerModel?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(app.servers) { server in
                        NavigationLink {
                            MacSettingsView(app: app, server: server)
                        } label: {
                            ServerRow(server: server)
                        }
                        .swipeActions {
                            Button("Forget", role: .destructive) { forgetting = server }
                        }
                    }
                    Button {
                        dismiss()
                        onPair()
                    } label: {
                        Label("Pair Another Mac", systemImage: "qrcode.viewfinder")
                    }
                } header: {
                    Text("Macs")
                } footer: {
                    Text("To stop a device on the Mac, revoke it in Tab's Mobile settings.")
                }

                NotificationsSection()

                Section("Appearance") {
                    Picker("Appearance", selection: $preferences.appearance) {
                        ForEach(Preferences.Appearance.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                Section("Tabs") {
                    Toggle("Group by Repository", isOn: $preferences.groupsByRepository)
                }

                Section("Terminal") {
                    LabeledContent("Text Size") {
                        Stepper(value: $preferences.fontSize, in: 8...28, step: 1) {
                            Text("\(Int(preferences.fontSize)) pt").monospacedDigit()
                        }
                    }
                    Picker("Keys", selection: $preferences.keyboardLayout) {
                        ForEach(Preferences.KeyboardLayout.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    ThemePicker(title: "Dark Theme", selection: $preferences.darkTheme)
                    ThemePicker(title: "Light Theme", selection: $preferences.lightTheme)
                    TerminalSample(preferences: preferences)
                        .listRowInsets(EdgeInsets())
                }

                Section {
                    Toggle("Allow Programs to Copy", isOn: $preferences.terminalClipboardWrite)
                } footer: {
                    Text("Lets a terminal program set this device's clipboard (OSC 52). What it copies stays on this device.")
                }

                Section("About") {
                    LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "–")
                    LabeledContent("Speaks Tab", value: "Protocol \(ProtocolVersion.supported.map { String($0.rawValue) }.joined(separator: ", "))")
                }
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .navigationTitle("Settings")
            .toolbar {
                // Close leads, as on every sheet in the app.
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) { dismiss() }
                }
            }
            .forgetDialog(app: app, server: $forgetting)
        }
    }
}

private extension View {
    /// Asks before forgetting `server`, which needs a new pairing code to undo.
    func forgetDialog(app: AppModel, server: Binding<ServerModel?>, onForget: @escaping () -> Void = {}) -> some View {
        confirmationDialog("Forget \(server.wrappedValue?.server.name ?? "this Mac")?", isPresented: .init(
            get: { server.wrappedValue != nil }, set: { if !$0 { server.wrappedValue = nil } }
        ), titleVisibility: .visible) {
            Button("Forget", role: .destructive) {
                if let forgotten = server.wrappedValue {
                    app.forget(forgotten.id)
                    onForget()
                }
            }
        } message: {
            Text("You'll need a new pairing code to connect again.")
        }
    }
}

private struct ServerRow: View {
    let server: ServerModel

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "laptopcomputer")
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(minWidth: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(server.server.name).font(.body.weight(.semibold))
                Text(server.server.lastHost ?? server.server.hosts.first ?? "")
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                Text(TabListViewController.describe(server.status))
                    .font(.footnote)
                    .foregroundStyle(server.status == .connected ? .green : .secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// One paired Mac: whether it is connected, where, its coding agents, and forgetting it.
private struct MacSettingsView: View {
    let app: AppModel
    let server: ServerModel
    @Environment(\.dismiss) private var dismiss
    @State private var forgetting: ServerModel?

    var body: some View {
        Form {
            Section {
                LabeledContent("Status") {
                    Text(Self.status(server.status))
                        .foregroundStyle(server.status == .connected ? .green : .secondary)
                }
                LabeledContent("Address") {
                    Text(server.server.lastHost ?? server.server.hosts.first ?? "–")
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                }
                let others = server.server.hosts.filter { $0 != (server.server.lastHost ?? server.server.hosts.first) }
                if !others.isEmpty {
                    LabeledContent("Also Tries") {
                        Text(others.joined(separator: "\n"))
                            .font(.footnote.monospaced())
                            .multilineTextAlignment(.trailing)
                    }
                }
                LabeledContent("Port", value: String(server.server.port))
                LabeledContent("Paired", value: server.server.pairedAt.formatted(date: .abbreviated, time: .shortened))
            }

            AgentsSection(server: server)

            Section {
                Button("Forget This Mac", role: .destructive) { forgetting = server }
            } footer: {
                Text("This iPhone stops connecting to \(server.server.name). To stop it on the Mac too, revoke it in Tab's Mobile settings.")
            }
        }
        .navigationTitle(server.server.name)
        .navigationBarTitleDisplayMode(.inline)
        .forgetDialog(app: app, server: $forgetting) { dismiss() }
    }

    /// The status with its reason, which the list row leaves out.
    private static func status(_ status: ServerModel.Status) -> String {
        switch status {
        case .offline(let reason) where !reason.isEmpty: "Offline · \(reason)"
        case .needsPairing(let reason) where !reason.isEmpty: "Not paired · \(reason)"
        default: TabListViewController.describe(status)
        }
    }
}

/// A Mac's coding agents, as Settings › Agents shows them on the Mac: each
/// provider's version, sign-in and status, with the one action that fixes it.
private struct AgentsSection: View {
    let server: ServerModel
    @State private var checking = false
    @State private var error: String?

    var body: some View {
        Section {
            if let state = server.agentProviders {
                if state.settings.providers.isEmpty {
                    Text("No agents yet. Add them in Tab's settings on the Mac.")
                        .foregroundStyle(.secondary)
                }
                ForEach(state.settings.providers) { provider in
                    ProviderRow(provider: provider, state: state, checking: checking, server: server) { problem in
                        error = problem
                    }
                }
                Button {
                    check()
                } label: {
                    HStack {
                        Text(checking ? "Checking…" : "Check Now")
                        if checking {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(checking || state.settings.providers.isEmpty || server.status != .connected)
            } else {
                Text(server.status == .connected ? "Loading agents…" : "Agents show here once the Mac is connected.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Agents")
        } footer: {
            if let error {
                Text(error).foregroundStyle(.red)
            } else if let state = server.agentProviders, let checked = state.health.map(\.checkedAt).max() {
                Text("Checked \(checked.formatted(.relative(presentation: .named))).")
            }
        }
    }

    private func check() {
        checking = true
        error = nil
        Task {
            defer { checking = false }
            do {
                _ = try await server.checkAgentProviders()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct ProviderRow: View {
    let provider: AgentProviderConfig
    let state: AgentProvidersState
    let checking: Bool
    let server: ServerModel
    var onError: (String?) -> Void
    @State private var running = false
    @ScaledMetric(relativeTo: .body) private var logoSide: CGFloat = 28

    var body: some View {
        let summary = AgentProviderSummary(provider, in: state, checking: checking)
        let health = state.health(provider.id)
        HStack(alignment: .top, spacing: 12) {
            if let logo = AgentLogo.image(provider, side: 28) {
                Image(uiImage: logo)
                    .resizable()
                    .frame(width: logoSide, height: logoSide)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(provider.title).font(.body.weight(.semibold))
                    Spacer(minLength: 8)
                    Text(summary.title)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Self.color(summary.level))
                }
                if let version = health?.version {
                    Text("Version \(version)").font(.footnote).foregroundStyle(.secondary)
                }
                if !summary.detail.isEmpty {
                    Text(summary.detail).font(.footnote).foregroundStyle(.secondary)
                }
                if let action = summary.action {
                    Button(action.title) { perform(action) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(running || checking || server.status != .connected)
                        .padding(.top, 4)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
    }

    private static func color(_ level: AgentProviderSummary.Level) -> SwiftUI.Color {
        switch level {
        case .ready: .green
        case .attention: .orange
        case .blocked: .red
        case .pending, .off: .secondary
        }
    }

    private func perform(_ action: AgentProviderSummary.Action) {
        running = true
        onError(nil)
        Task {
            defer { running = false }
            do {
                switch action {
                case .install: _ = try await server.maintainAgentProvider(provider.id, action: .install)
                case .update: _ = try await server.maintainAgentProvider(provider.id, action: .update)
                case .checkAgain: _ = try await server.checkAgentProviders()
                }
            } catch {
                onError(error.localizedDescription)
            }
        }
    }
}

/// Whether Tab may notify, with a way to change it in iOS Settings, where
/// only the person can.
private struct NotificationsSection: View {
    @State private var status: UNAuthorizationStatus?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Section {
            LabeledContent("Notifications", value: Self.describe(status))
            if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                Button("Open iOS Settings") { openURL(url) }
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text("Tab tells you when an agent finishes or needs you while the app is closed.")
        }
        .task { await refresh() }
        .onChange(of: scenePhase) { _, phase in
            // Back from iOS Settings, the choice may have changed.
            if phase == .active { Task { await refresh() } }
        }
    }

    private func refresh() async {
        status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    private static func describe(_ status: UNAuthorizationStatus?) -> String {
        switch status {
        case .authorized: "Allowed"
        case .provisional: "Delivered Quietly"
        case .ephemeral: "Allowed for Now"
        case .denied: "Off"
        case .notDetermined: "Not Asked Yet"
        case nil: "…"
        @unknown default: "Unknown"
        }
    }
}

private struct ThemePicker: View {
    let title: String
    @Binding var selection: String
    @State private var query = ""

    var body: some View {
        NavigationLink {
            List(Preferences.themeNames.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) },
                 id: \.self) { name in
                Button {
                    selection = name
                } label: {
                    HStack {
                        Text(name).foregroundStyle(.primary)
                        Spacer()
                        if name == selection { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                }
                .accessibilityAddTraits(name == selection ? .isSelected : [])
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .searchable(text: $query)
            .navigationTitle(title)
        } label: {
            LabeledContent(title, value: selection)
        }
    }
}

/// A few lines in the chosen theme and size.
private struct TerminalSample: View {
    let preferences: Preferences
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = TerminalPalette(scheme: preferences.scheme(dark: colorScheme == .dark), dark: colorScheme == .dark)
        let font = Font.system(size: preferences.fontSize, design: .monospaced)
        VStack(alignment: .leading, spacing: 2) {
            let path = Text("~/code/tab").foregroundStyle(color(palette, 4))
            let branch = Text("main").foregroundStyle(color(palette, 5))
            Text("\(path) \(branch) ❯ swift test").foregroundStyle(SwiftUI.Color(palette.uiColor(palette.foreground)))
            Text("✔ Executed 412 tests, with 0 failures").foregroundStyle(color(palette, 2))
        }
        .font(font)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SwiftUI.Color(palette.uiColor(palette.background)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sample of the terminal's text size and theme")
    }

    private func color(_ palette: TerminalPalette, _ index: UInt8) -> SwiftUI.Color {
        SwiftUI.Color(palette.uiColor(palette.rgb(.indexed(index)) ?? palette.foreground))
    }
}
