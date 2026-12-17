import AppKit
import TabCore

extension SettingsModel {
    /// One switch per repository the person added: whether its own settings commands run.
    func buildRepositories(_ b: SettingsPageBuilder) {
        let repositories = store.settingsRepositories
        if repositories.isEmpty {
            b.row("repository-commands", .label("No repositories added", .secondary))
            return
        }
        for repository in repositories {
            let place = repository.computer.map { "\($0) · " } ?? ""
            b.item("repository-commands", key: repository.id.description, label: repository.name,
                   description: place + repository.directory,
                   .toggle(ToggleSpec(isOn: repository.runsSettingsCommands, label: "Run \(repository.name)'s commands", enabled: true) { [store] in
                       store.setRunsSettingsCommands(repository.id, $0)
                   }))
        }
        b.below("repository-commands", .label(
            "A repository's .config/tab/settings.json can list open and close commands, which run when you add or remove it and when you create or remove its worktrees. "
                + "They come with the repository, so they run only for those turned on here; your own commands in ~/.config/tab/settings.json always run.",
            .secondary))
    }
}
