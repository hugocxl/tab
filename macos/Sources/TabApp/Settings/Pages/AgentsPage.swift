import AppKit
import TabClient
import TabCore
import TabProtocol

extension SettingsModel {
    func buildAgents(_ b: SettingsPageBuilder) {
        let state = store.agentProviders
        let settings = state?.settings ?? AgentProviderSettings()
        let light = AppTheme.shared.palette.isLight
        let remote = !store.agentComputer.isLocal
        buildComputer(b)

        if state == nil {
            b.row("agent-providers", .label(store.errors["agent-providers"] == nil ? "Loading providers…" : "Providers unavailable", .secondary))
        } else if settings.providers.isEmpty {
            b.row("agent-providers", .label("No providers yet", .secondary),
                  description: remote
                    ? "Add the coding agents to run on \(store.agentComputerName), or copy this Mac's. Agent panes there offer only these."
                    : "Add the coding agents you use. Agent panes, the model menu and AI usage offer only the ones added here.")
        }
        for provider in settings.providers where state != nil {
            let health = state?.health(provider.id)
            let run = state?.maintenance(provider.id)
            let open = SettingControl.disclosure { [weak self] in self?.openProvider(provider.id) }
            let actions = SettingControl.actions("\(provider.title) Actions", [
                ButtonSpec(title: "Show Settings") { [weak self] in self?.openProvider(provider.id) },
                ButtonSpec(title: provider.enabled ? "Turn Off" : "Turn On") { [store] in
                    store.updateAgentProvider(provider.id, row: "agent-provider-enabled") { $0.enabled = !provider.enabled }
                },
                ButtonSpec(title: "Remove…", style: .destructive) { [weak self] in
                    self?.confirmRemoveProvider(provider, goBackAfter: false)
                },
            ])
            // One status, and the one action that moves the provider on, beside it.
            let status = providerStatus(provider, health: health, run: run)
            var trailing: [SettingControl] = [.status(status.title, Self.tone(status.level))]
            if let action = statusAction(b, status, provider: provider, health: health) { trailing.append(action) }
            trailing.append(actions)
            trailing.append(open)
            b.item("agent-providers", key: provider.id, label: provider.title,
                   description: status.detail.isEmpty ? nil : status.detail,
                   icon: AgentLogo.image(for: provider, lightBackground: light),
                   .row(trailing))
        }
        if let error = store.errors["agent-providers"] { b.note("agent-providers", error, error: true) }
        if state != nil {
            let checking = store.checkingAgentProviders
            b.row("agent-check-providers", b.button(checking ? "Checking…" : "Check Now", enabled: !checking && !settings.providers.isEmpty,
                                                    help: "Looks for each provider's CLI and sign-in again") { [store] in
                store.checkAgentProviders()
            }, description: checking ? "Checking providers…" : AgentProviderStatusPresentation.lastChecked(state))
        }
        b.row("agent-add-provider", b.button("Add Provider…", enabled: state != nil) { [weak self] in self?.showAddProvider() })
        buildCopyProviders(b)

        if b.subpage == .agentProvider && !b.isSearching { buildProvider(b, state: state) }
    }

    /// Which computer's providers the page shows, when there are remote servers.
    private func buildComputer(_ b: SettingsPageBuilder) {
        let computers = store.agentComputers
        guard computers.count > 1 else { return }
        let choices = computers.map { Choice(id: $0.id.description, title: $0.connected ? $0.name : "\($0.name) (not connected)") }
        b.row("agent-computer", b.popUp("agent-computer", choices, selected: store.agentComputer.description) { [weak self] id in
            guard let server = computers.first(where: { $0.id.description == id })?.id else { return }
            self?.showAgents(on: server)
        })
    }

    /// Adds this Mac's providers that another computer lacks, one or all at once.
    private func buildCopyProviders(_ b: SettingsPageBuilder) {
        let copyable = store.copyableAgentProviders
        guard !copyable.isEmpty else { return }
        var choices = copyable.map { Choice(id: $0.id, title: $0.title) }
        if copyable.count > 1 { choices.append(Choice(id: "", title: "All \(copyable.count) Providers", separatorBefore: true)) }
        b.row("agent-copy-providers", b.menu("agent-copy-providers", "Copy from This Mac", choices) { [store] id in
            store.copyAgentProviders(id.isEmpty ? copyable.map(\.id) : [id])
        }, description: "Adds them with the same settings, folders and variables. Tab then checks each CLI on \(store.agentComputerName).")
    }

    private func confirmRemoveProvider(_ provider: AgentProviderConfig, goBackAfter: Bool) {
        confirm("Remove “\(provider.title)”?", AgentProviderStatusPresentation.removalConsequence(provider),
                "Remove") { [weak self] in
            self?.store.removeAgentProvider(provider.id)
            if goBackAfter { self?.goBack() }
        }
    }

    /// The Add Provider dialog, which opens the new provider's page.
    func showAddProvider() {
        guard window?.attachedSheet == nil, let state = store.agentProviders, store.canAddAgentProvider() else { return }
        let computer = store.agentComputer.isLocal ? nil : store.agentComputerName
        let sheet = AddProviderSheet(state: state, probe: { [store] in await store.probeAgentProvider($0) },
                                     computer: computer) { [store] config, integrate in
            store.addAgentProvider(config, integrate: integrate) != nil
        }
        sheet.addError = { [store] in store.errors["agent-providers"] }
        sheet.status = { [weak self] provider in
            guard let self, let state = store.agentProviders else { return nil }
            // Until Settings has checked it or follows its sign-in, the form's own check says more.
            guard state.health(provider.id) != nil || store.agentSignIns[provider.id] != nil else { return nil }
            return providerStatus(provider, health: state.health(provider.id), run: state.maintenance(provider.id))
        }
        sheet.signIn = { [store] provider, command in store.signInAgentProvider(provider.id, command: command) }
        sheet.finished = { [weak self] provider in self?.openProvider(provider.id) }
        addProviderSheet = sheet
        sheet.present(on: window)
    }

    // MARK: A provider's page

    private func buildProvider(_ b: SettingsPageBuilder, state: AgentProvidersState?) {
        guard let provider = shownProvider else { return }
        let id = provider.id
        let health = state?.health(id)
        let light = AppTheme.shared.palette.isLight
        func update(_ row: String, _ change: @escaping (inout AgentProviderConfig) -> Void) {
            store.updateAgentProvider(id, row: row, change)
        }

        b.row("agent-provider-enabled", b.toggle("agent-provider-enabled", provider.enabled) { on in
            update("agent-provider-enabled") { $0.enabled = on }
        }, label: provider.title, description: Self.detail(provider, health: health),
           icon: AgentLogo.image(for: provider, lightBackground: light), iconSide: 28)
        buildStatus(b, provider: provider, health: health, run: state?.maintenance(id))
        if let warning = Self.sharedAccountWarning(provider, state: state) {
            b.note("agent-provider-sign-in", warning, error: true)
        }
        if provider.kind == .antigravity { buildAntigravitySignIn(b, provider: provider, update: update) }

        // General
        b.row("agent-provider-name", b.field("agent-provider-name", provider.name ?? "", placeholder: provider.kind.name) { text in
            let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
            update("agent-provider-name") { $0.name = name.isEmpty ? nil : name }
        })
        b.row("agent-provider-id", .label(id, .monospaced))
        let accent = SettingControl.color(ColorSpec(color: provider.accentColor.flatMap(RGBColor.init(hex:)), label: "Accent color") { color in
            update("agent-provider-accent") { $0.accentColor = color.hex.uppercased() }
        })
        b.row("agent-provider-accent", provider.accentColor == nil ? accent : .row([accent, b.button("Remove", icon: .trash) {
            update("agent-provider-accent") { $0.accentColor = nil }
        }]))

        // Runtime
        let spec = provider.kind.spec
        b.row("agent-provider-executable", b.field("agent-provider-executable", provider.executable ?? "",
                                                   placeholder: spec.executable ?? "e.g. qwen", monospaced: true) { text in
            let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
            update("agent-provider-executable") { $0.executable = path.isEmpty ? nil : path }
        }, description: spec.executable == nil ? "The agent to run: a command on PATH, or a full path. Required." : nil)
        if let variable = provider.homeVariable {
            b.row("agent-provider-home", b.field("agent-provider-home", provider.home ?? "",
                                                 placeholder: spec.defaultHome ?? "", monospaced: true) { [store] text in
                let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
                update("agent-provider-home") { $0.home = path.isEmpty ? nil : path }
                var updated = provider
                updated.home = path.isEmpty ? nil : path
                store.loadAgentProviderIntegration(updated)
            }, label: "\(variable) folder", description: provider.supportsShadowHome
                ? "The shared Codex folder, with its settings and conversations." : nil)
        }
        if provider.supportsShadowHome {
            b.row("agent-provider-shadow-home", b.field("agent-provider-shadow-home", provider.shadowHome ?? "",
                                                        placeholder: "e.g. ~/.codex-tab/personal", monospaced: true) { text in
                let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
                update("agent-provider-shadow-home") { $0.shadowHome = path.isEmpty ? nil : path }
            })
        }
        b.row("agent-provider-arguments", b.field("agent-provider-arguments", Executable.commandLine(provider.arguments),
                                                  placeholder: spec.argumentsExample ?? "", monospaced: true) { [store] text in
            do {
                let arguments = try Executable.commandArguments(text)
                update("agent-provider-arguments") { $0.arguments = arguments }
            } catch {
                store.setError("agent-provider-arguments", SettingsStore.message(error))
            }
        }, description: Self.argumentsDescription(provider.kind))
        if provider.kind == .claude {
            b.row("agent-provider-auto-compact", b.field("agent-provider-auto-compact", provider.autoCompactTokens.map(String.init) ?? "",
                                                         placeholder: "e.g. 300000") { [store] text in
                let digits = text.filter { !$0.isWhitespace && $0 != "," && $0 != "_" && $0 != "." }
                guard !digits.isEmpty else { return update("agent-provider-auto-compact") { $0.autoCompactTokens = nil } }
                guard let tokens = Int(digits), AgentProviderConfig.autoCompactRange.contains(tokens) else {
                    return store.setError("agent-provider-auto-compact", "Enter a number from 100,000 to 1,000,000.")
                }
                update("agent-provider-auto-compact") { $0.autoCompactTokens = tokens }
            })
        }

        buildVariables(b, provider: provider, update: update)
        buildModels(b, provider: provider)
        buildProviderIntegration(b, provider: provider)

        b.row("agent-provider-remove", b.button("Remove…", style: .destructive) { [weak self] in
            self?.confirmRemoveProvider(provider, goBackAfter: true)
        })
    }

    private func buildProviderIntegration(_ b: SettingsPageBuilder, provider: AgentProviderConfig) {
        // Tab installs its skill and hooks from this Mac, so only into this Mac's config folders.
        guard store.agentComputer.isLocal, CodingAgent(provider: provider.kind) != nil else { return }
        let status = store.providerIntegrations[provider.id]
        let busy = store.providerIntegrationBusy.contains(provider.id)
        let enabled = status?.isIntegrated ?? false
        let detail = busy ? "Updating…" : status.map(Self.integrationSummary) ?? "Checking…"
        b.row("agent-provider-integration", b.toggle("agent-provider-integration", enabled, enabled: !busy) { [store] on in
            store.setAgentProviderIntegration(provider, enabled: on)
        }, description: detail)
        if status?.agent == .codex && status?.hook == .installed {
            b.note("agent-provider-integration", "Codex runs a new or changed hook only after you approve it: type /hooks in Codex.")
        }
    }

    /// Antigravity's sign-in methods Tab offers, each chosen by the variable that holds its key;
    /// the Google account has none.
    static let antigravitySignIns: [(variable: String?, title: String)] = [
        (nil, "Google account"), ("GEMINI_API_KEY", "Gemini API key"), ("GOOGLE_API_KEY", "Agent Platform API key"),
    ]

    /// The key variable `provider`'s sign-in method uses, the first it sets; nil for the Google account.
    static func antigravityKeyVariable(_ provider: AgentProviderConfig) -> String? {
        antigravitySignIns.compactMap(\.variable).first { name in provider.environment.contains { $0.name == name } }
    }

    /// The sign-in method, and only the chosen method's key field.
    private func buildAntigravitySignIn(_ b: SettingsPageBuilder, provider: AgentProviderConfig,
                                        update: @escaping (String, @escaping (inout AgentProviderConfig) -> Void) -> Void) {
        let chosen = Self.antigravityKeyVariable(provider)
        let choices = Self.antigravitySignIns.map { Choice(id: $0.variable ?? "account", title: $0.title) }
        b.row("agent-provider-sign-in-method", b.popUp("agent-provider-sign-in-method", choices, selected: chosen ?? "account") { id in
            let variable = id == "account" ? nil : id
            guard variable != chosen else { return }
            update("agent-provider-sign-in-method") { config in
                let keys = Set(Self.antigravitySignIns.compactMap(\.variable))
                config.environment.removeAll { keys.contains($0.name) }
                if let variable { config.environment.append(AgentProviderVariable(name: variable, value: "")) }
            }
        })
        guard let chosen else { return }
        let value = provider.environment.first { $0.name == chosen }?.value ?? ""
        b.row("agent-provider-sign-in-key", b.field("agent-provider-sign-in-key", value, placeholder: chosen, monospaced: true,
                                                    secret: true) { text in
            update("agent-provider-sign-in-key") { config in
                guard let index = config.environment.firstIndex(where: { $0.name == chosen }) else { return }
                config.environment[index].value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }, description: "Saved as \(chosen) under the provider's variables, in plain text on this Mac.")
    }

    private func buildVariables(_ b: SettingsPageBuilder, provider: AgentProviderConfig,
                                update: @escaping (String, @escaping (inout AgentProviderConfig) -> Void) -> Void) {
        let signInKey = provider.kind == .antigravity ? Self.antigravityKeyVariable(provider) : nil
        for (index, variable) in provider.environment.enumerated() where variable.name != signInKey {
            let value = b.field("agent-provider-variables/\(index)", variable.value, placeholder: "Value", label: "\(variable.name) value",
                                monospaced: true, secret: Self.isSecretVariable(variable.name)) { text in
                update("agent-provider-variables") { config in
                    guard config.environment.indices.contains(index) else { return }
                    config.environment[index].value = text
                }
            }
            let remove = b.button("Remove \(variable.name)", icon: .trash) {
                update("agent-provider-variables") { config in
                    guard config.environment.indices.contains(index) else { return }
                    config.environment.remove(at: index)
                }
            }
            b.item("agent-provider-variables", key: "\(index)", label: variable.name, .row([value, remove]))
        }
        let name = b.field("agent-provider-variables", variableName, placeholder: "NAME", width: 140, label: "Variable name",
                           monospaced: true) { [weak self] text in
            self?.draft(\.variableName, text)
        } commit: { [weak self] in self?.variableName = $0 }
        let value = b.field("agent-provider-variable-value", variableValue, placeholder: "Value", width: 160, label: "Variable value",
                            monospaced: true, secret: Self.isSecretVariable(variableName),
                            change: { [weak self] in self?.variableValue = $0 }) { [weak self] in self?.variableValue = $0 }
        let trimmed = variableName.trimmingCharacters(in: .whitespaces)
        let add = b.button("Add", enabled: !trimmed.isEmpty) { [weak self] in
            guard let self else { return }
            let name = variableName.trimmingCharacters(in: .whitespaces)
            guard name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil else {
                return store.setError("agent-provider-variables", "A name has letters, digits and underscores, and doesn't start with a digit.")
            }
            let entry = AgentProviderVariable(name: name, value: variableValue)
            update("agent-provider-variables") { config in
                if let existing = config.environment.firstIndex(where: { $0.name == name }) {
                    config.environment[existing] = entry
                } else {
                    config.environment.append(entry)
                }
            }
            variableName = ""
            variableValue = ""
            reload()
        }
        b.row("agent-provider-variables", .row([name, value, add]),
              label: provider.environment.isEmpty ? "Variables" : "Add variable")
    }

    private func buildModels(_ b: SettingsPageBuilder, provider: AgentProviderConfig) {
        let id = provider.id
        let models = store.agentModels[id]
        let preferences = provider.models
        let hidden = Set(preferences.hidden)
        let favorites = Set(preferences.favorites)
        let custom = Set(preferences.custom.map(\.id))
        let summary: String
        if let models {
            let shown = models.filter { !hidden.contains($0.id) }.count
            summary = models.isEmpty ? "The CLI reported no models." : "\(shown) of \(models.count) shown in the model menu."
        } else {
            summary = store.agentModelsUnavailable.contains(id)
                ? "Couldn't list the models. Check that the CLI is installed and signed in." : "Loading models…"
        }
        b.row("agent-provider-models", b.button("Refresh models", icon: .refresh) { [store] in
            store.loadAgentModels(id, refresh: true)
        }, description: summary)

        func setModels(removing removed: String? = nil, _ change: @escaping (inout AgentProviderModels) -> Void) {
            store.updateAgentProvider(id, row: "agent-provider-models") { change(&$0.models) }
            store.rearrangeAgentModels(id, removing: removed)
        }
        let list = models ?? []
        for (index, model) in list.enumerated() {
            let isFavorite = favorites.contains(model.id)
            let isHidden = hidden.contains(model.id)
            // Favorites stay above the rest, so a model moves only among its own group.
            let canMoveUp = index > 0 && favorites.contains(list[index - 1].id) == isFavorite
            let canMoveDown = index + 1 < list.count && favorites.contains(list[index + 1].id) == isFavorite
            var controls: [SettingControl] = [
                b.button(isFavorite ? "Remove \(model.title) from favorites" : "Add \(model.title) to favorites",
                         icon: .star, isOn: isFavorite) {
                    setModels { models in
                        if isFavorite { models.favorites.removeAll { $0 == model.id } } else { models.favorites.append(model.id) }
                    }
                },
                b.button("Move \(model.title) up", enabled: canMoveUp, icon: .arrowUp) {
                    setModels { $0.order = Self.moving(list.map(\.id), from: index, to: index - 1) }
                },
                b.button("Move \(model.title) down", enabled: canMoveDown, icon: .arrowDown) {
                    setModels { $0.order = Self.moving(list.map(\.id), from: index, to: index + 1) }
                },
                .toggle(ToggleSpec(isOn: !isHidden, label: "Show \(model.title) in the model menu") { shown in
                    setModels { models in
                        models.hidden.removeAll { $0 == model.id }
                        if !shown { models.hidden.append(model.id) }
                    }
                }),
            ]
            if custom.contains(model.id) {
                controls.append(.actions("\(model.title) Actions", [ButtonSpec(title: "Remove", style: .destructive) {
                    setModels(removing: model.id) { models in
                        models.custom.removeAll { $0.id == model.id }
                        models.favorites.removeAll { $0 == model.id }
                        models.hidden.removeAll { $0 == model.id }
                        models.order.removeAll { $0 == model.id }
                    }
                }]))
            }
            let detail = custom.contains(model.id) ? "\(model.id) · Added by you" : Self.modelDetail(model)
            b.item("agent-provider-models", key: model.id, label: model.title, description: detail, .row(controls))
        }

        let field = b.field("agent-provider-custom-model", customModelID, placeholder: "Model ID",
                            monospaced: true) { [weak self] text in
            self?.draft(\.customModelID, text)
        } commit: { [weak self] in self?.customModelID = $0 }
        let modelID = customModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let add = b.button("Add", enabled: !modelID.isEmpty) { [weak self] in
            guard let self else { return }
            guard !list.contains(where: { $0.id == modelID }) else {
                return store.setError("agent-provider-custom-model", "\(modelID) is already listed.")
            }
            setModels { $0.custom.append(AgentCustomModel(id: modelID)) }
            customModelID = ""
            reload()
        }
        b.row("agent-provider-custom-model", .row([field, add]))
    }

    /// Keeps a text field's draft, rebuilding the page when it turns empty or not, so its Add button follows.
    private func draft(_ key: ReferenceWritableKeyPath<SettingsModel, String>, _ text: String) {
        let wasEmpty = self[keyPath: key].trimmingCharacters(in: .whitespaces).isEmpty
        self[keyPath: key] = text
        if wasEmpty != text.trimmingCharacters(in: .whitespaces).isEmpty { reload() }
    }

    static func moving(_ ids: [String], from: Int, to: Int) -> [String] {
        guard ids.indices.contains(from), ids.indices.contains(to) else { return ids }
        var ids = ids
        ids.swapAt(from, to)
        return ids
    }

    /// The real model ID under each row: aliases like "opus" say nothing, and a
    /// "[1m]" suffix means the 1M-token context variant.
    static func modelDetail(_ model: AgentModelDescriptor) -> String? {
        var id = model.id
        var notes: [String] = []
        if id.hasSuffix("[1m]") {
            id.removeLast(4)
            notes.append("1M context")
        }
        if let resolved = model.resolvedModel, !resolved.isEmpty { id = resolved }
        let detail = ([id] + notes).joined(separator: " · ")
        return detail == model.title ? nil : detail
    }

    // MARK: Status

    /// How a status reads in a row: ready, wanting attention, blocked, or neither yet.
    static func tone(_ level: AgentProviderStatusPresentation.Level) -> SettingControl.StatusTone {
        switch level {
        case .ready: .success
        case .attention: .warning
        case .blocked: .danger
        case .pending, .off: .neutral
        }
    }

    /// The button for a status's one action; nil when there is nothing to do, or it can't be done here.
    private func statusAction(_ b: SettingsPageBuilder, _ status: AgentProviderStatusPresentation, provider: AgentProviderConfig,
                              health: AgentProviderHealth?) -> SettingControl? {
        let id = provider.id
        switch status.action {
        case .signIn?:
            return health.flatMap { signInButton(b, $0) }
        case .install?:
            return b.button("Install") { [store] in store.maintainAgentProvider(id, action: .install) }
        case .update?:
            let title = health?.versionAdvisory?.latestVersion.map { "Update to \($0)" } ?? "Update"
            return b.button(title) { [store] in store.maintainAgentProvider(id, action: .update) }
        case .checkAgain?:
            return b.button("Check Again", enabled: !store.checkingAgentProviders) { [store] in store.checkAgentProviders() }
        case .turnOn?:
            return b.button("Turn On") { [store] in
                store.updateAgentProvider(id, row: "agent-provider-enabled") { $0.enabled = true }
            }
        case nil:
            return nil
        }
    }

    /// The provider's state with its next action; a sign-in under way in a terminal comes first.
    func providerStatus(_ provider: AgentProviderConfig, health: AgentProviderHealth?,
                        run: AgentProviderMaintenance?) -> AgentProviderStatusPresentation {
        if run?.isRunning != true, let signIn = store.agentSignIns[provider.id] {
            return signIn.presentation(provider, follows: store.followsAgentSignIns)
        }
        return AgentProviderStatusPresentation.make(provider, health: health, run: run, checking: store.checkingAgentProviders)
    }

    /// The provider's one status with its action, then the version, sign-in and the latest
    /// install or update in detail.
    private func buildStatus(_ b: SettingsPageBuilder, provider: AgentProviderConfig, health: AgentProviderHealth?,
                             run: AgentProviderMaintenance?) {
        let id = provider.id
        let running = run?.isRunning == true
        let status = providerStatus(provider, health: health, run: run)
        var controls: [SettingControl] = [.status(status.title, Self.tone(status.level))]
        if let action = statusAction(b, status, provider: provider, health: health) { controls.append(action) }
        // Sign-in happens in a terminal the page can't watch closely, so checking again is always at hand.
        if status.action == .signIn || store.agentSignIns[id] != nil {
            controls.append(b.button("Check Again", enabled: !store.checkingAgentProviders) { [store] in store.checkAgentProviders() })
        }
        if store.agentSignIns[id] != nil {
            controls.append(b.button("Stop Waiting") { [store] in store.cancelAgentSignIn(id) })
        }
        b.row("agent-provider-status", .row(controls), description: status.detail.isEmpty ? nil : status.detail)
        guard provider.enabled, let health else {
            b.row("agent-provider-version", nil, description: provider.enabled ? "Not checked yet" : "Off")
            b.row("agent-provider-sign-in", nil, description: provider.enabled ? "Not checked yet" : "Off")
            return
        }
        let advisory = health.versionAdvisory
        var control: SettingControl?
        if !health.installed {
            control = b.button(running ? "Installing…" : "Install", enabled: health.canInstall && !running) { [store] in
                store.maintainAgentProvider(id, action: .install)
            }
        } else if let advisory, advisory.status == .behindLatest || advisory.status == .unsupported {
            let title = advisory.latestVersion.map { "Update to \($0)" } ?? "Update"
            control = b.button(running ? "Updating…" : title, enabled: advisory.canUpdate && !running) { [store] in
                store.maintainAgentProvider(id, action: .update)
            }
        } else if advisory?.canUpdate == true {
            control = b.button(running ? "Updating…" : "Update", enabled: !running) { [store] in
                store.maintainAgentProvider(id, action: .update)
            }
        }
        b.row("agent-provider-version", control, description: Self.versionDetail(provider, health: health))
        if let message = health.message {
            b.note("agent-provider-version", message, error: health.status == .error)
        }
        switch health.auth {
        case _ where !health.installed:
            b.row("agent-provider-sign-in", nil, description: "Install \(provider.kind.name) first.")
        case .signedIn:
            b.row("agent-provider-sign-in", .label("Signed in", .secondary),
                  description: [health.email, health.account].compactMap { $0 }.joined(separator: " · "))
        case .signedOut:
            b.row("agent-provider-sign-in", signInButton(b, health) ?? .label("Signed out", .badge),
                  description: health.message ?? health.signInCommand.map { "Sign in with `\($0)`." })
        case .unknown:
            b.row("agent-provider-sign-in", signInButton(b, health).map { .row([.label("Unknown", .badge), $0]) } ?? .label("Unknown", .badge),
                  description: Self.unknownSignIn(provider))
        }
        if let run {
            b.note("agent-provider-version", Self.maintenanceText(run), error: run.status == .failed)
            if let output = run.output, !running {
                b.below("agent-provider-version", .label(output, .monospaced))
            }
        }
    }

    /// Opens a terminal running the provider's sign-in in its own config folder.
    private func signInButton(_ b: SettingsPageBuilder, _ health: AgentProviderHealth) -> SettingControl? {
        guard let command = health.signInCommand else { return nil }
        let id = health.provider
        return b.button("Sign In…", help: "Runs \(command) in a new terminal tab") { [weak self] in
            guard let self else { return }
            // The store waits for it, so the status is right when Settings is opened again.
            store.signInAgentProvider(id, command: command)
            window?.close()
        }
    }

    /// Whether a variable holds a credential, which the page masks until revealed.
    nonisolated static func isSecretVariable(_ name: String) -> Bool {
        let upper = name.uppercased()
        return ["KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "CREDENTIAL", "AUTH"].contains { upper.contains($0) }
    }

    static func argumentsDescription(_ kind: AgentChatProvider) -> String {
        switch kind.spec.wire {
        case .claudeStream: "Added to Claude Code's command line when a conversation starts."
        case .codexAppServer: "Added after codex app-server when a conversation starts."
        case .acp where kind == .acp: "The arguments that start the agent's Agent Client Protocol server, such as --acp."
        case .acp: "Added after \(([kind.spec.executable ?? ""] + kind.spec.sessionArguments).joined(separator: " ")) when a conversation starts."
        case .piRpc: "Added after pi --mode rpc when a conversation starts, such as --provider or --approve."
        }
    }

    static func unknownSignIn(_ provider: AgentProviderConfig) -> String {
        switch provider.kind {
        case .acp: "Tab can't tell whether this agent is signed in. A conversation says so when it isn't."
        case .openCode: "OpenCode has no saved model provider credentials, so only its free models may work. Run `opencode auth login` to add one."
        case .pi: "Tab couldn't tell whether Pi has credentials for its model provider. Run `pi` in a terminal and use /login, or add an API key under Variables."
        default: "Tab couldn't tell whether \(provider.title) is signed in."
        }
    }

    /// The version line: installed, latest and oldest supported, and how it updates.
    static func versionDetail(_ provider: AgentProviderConfig, health: AgentProviderHealth) -> String {
        guard health.installed else {
            return health.installCommand.map { "Not installed. Install it with `\($0)`." } ?? "Not installed."
        }
        var parts = [health.version.map { "Version \($0)" } ?? "Version unknown"]
        if let advisory = health.versionAdvisory {
            switch advisory.status {
            case .current: parts.append("Up to date")
            case .behindLatest: parts.append(advisory.latestVersion.map { "\($0) is available" } ?? "An update is available")
            case .unsupported: parts.append(advisory.minimumVersion.map { "Tab needs \($0) or later" } ?? "Too old for Tab")
            case .unknown: break
            }
            if let installedBy = advisory.installedBy { parts.append("Installed with \(installedBy)") }
            if !advisory.canUpdate, advisory.status != .current, let command = advisory.updateCommand {
                parts.append("Update it with `\(command)`")
            }
        }
        if let path = health.executablePath { parts.append(path) }
        return parts.joined(separator: " · ")
    }

    static func maintenanceText(_ run: AgentProviderMaintenance) -> String {
        let doing = run.action == .install ? "Installing" : "Updating"
        switch run.status {
        case .running: return "\(doing)… \(run.message ?? run.command)"
        case .succeeded, .unchanged, .failed: return run.message ?? "\(run.command) finished."
        }
    }

    /// A word beside a provider in the list when it needs attention.
    static func badge(_ provider: AgentProviderConfig, health: AgentProviderHealth?, run: AgentProviderMaintenance?) -> String? {
        guard provider.enabled else { return nil }
        if run?.isRunning == true { return run?.action == .install ? "Installing" : "Updating" }
        guard let health else { return nil }
        if !health.installed { return "Not installed" }
        if health.versionAdvisory?.status == .unsupported { return "Too old" }
        if health.auth == .signedOut { return "Signed out" }
        if health.versionAdvisory?.status == .behindLatest { return "Update" }
        return nil
    }

    static func listTitle(_ provider: AgentProviderConfig, health: AgentProviderHealth?) -> String {
        guard let version = health?.version, provider.enabled else { return provider.title }
        return "\(provider.title) \(version)"
    }

    /// One line under a provider in the list.
    static func status(_ provider: AgentProviderConfig, health: AgentProviderHealth?, run: AgentProviderMaintenance? = nil) -> String {
        guard provider.enabled else { return "Off" }
        if let run, run.isRunning { return maintenanceText(run) }
        guard let health else { return "Not checked yet" }
        guard health.installed else { return "Not found" }
        var parts: [String]
        switch health.auth {
        case .signedIn: parts = [health.email.map { "Signed in as \($0)" } ?? "Signed in", health.account].compactMap { $0 }
        case .signedOut: parts = ["Not signed in"]
        case .unknown: parts = ["Installed"]
        }
        if let advisory = health.versionAdvisory {
            if advisory.status == .behindLatest, let latest = advisory.latestVersion { parts.append("\(latest) available") }
            if advisory.status == .unsupported, let minimum = advisory.minimumVersion { parts.append("needs \(minimum)") }
        }
        return parts.joined(separator: " · ")
    }

    /// The line under a provider's name on its page.
    static func detail(_ provider: AgentProviderConfig, health: AgentProviderHealth?) -> String {
        guard provider.enabled else { return "Off. Agent panes don't offer it, and its conversations can't start." }
        guard let health else { return "Not checked yet" }
        guard health.installed else { return "Not found" }
        var parts = health.version.map { ["Version \($0)"] } ?? []
        switch health.auth {
        case .signedIn: parts.append(health.email.map { "Signed in as \($0)" } ?? "Signed in")
        case .signedOut: parts.append("Not signed in")
        case .unknown: break
        }
        if let account = health.account { parts.append(account) }
        return parts.joined(separator: " · ")
    }

    /// Why `provider` is the same account as another one, or nil: they sign in from the same
    /// place, or their checks found the same signed-in address.
    static func sharedAccountWarning(_ provider: AgentProviderConfig, state: AgentProvidersState?) -> String? {
        guard let state else { return nil }
        let others = state.settings.providers.filter { $0.id != provider.id && $0.kind == provider.kind }
        if let other = others.first(where: provider.sharesSignIn) {
            if provider.apiKey != nil { return "“\(other.title)” uses the same API key, so both are one account." }
            guard let folder = provider.signInFolder else {
                return "\(provider.kind.name) keeps one account sign-in per Mac, so this is the same account as “\(other.title)”. "
                    + (provider.kind == .antigravity ? "Choose an API key as its sign-in method to use another account."
                        : "Add an API key under Variables to use another account.")
            }
            return "“\(other.title)” also signs in from \(folder), so both are one account. "
                + "Set a folder of its own above, then sign in, to use another account."
        }
        guard let health = state.health(provider.id), health.auth == .signedIn, let email = health.email?.lowercased(),
              let other = others.first(where: { state.health($0.id)?.auth == .signedIn && state.health($0.id)?.email?.lowercased() == email })
        else { return nil }
        return "Signed in as \(email), the same account as “\(other.title)”. Sign in to another account to tell them apart."
    }

    static func lastChecked(_ state: AgentProvidersState?, now: Date = Date()) -> String {
        guard let latest = state?.health.map(\.checkedAt).max() else { return "Not checked yet" }
        if now.timeIntervalSince(latest) < 60 { return "Checked just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "Checked \(formatter.localizedString(for: latest, relativeTo: now))"
    }
}
