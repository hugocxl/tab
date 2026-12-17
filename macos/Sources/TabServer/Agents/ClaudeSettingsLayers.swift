import Foundation

/// Claude Code's settings layers, read for what Tab must know before it starts Claude: whether
/// an administrator or the person turned off Auto mode or bypassing permissions, in which case
/// Claude refuses those modes and Tab says so instead of asking for them.
///
/// Behavioral reference: the provider source's `disableAutoMode` settings decoding in
/// ClaudeAdapterV2.ts and `claudeSettingsPaths` in Drivers/ClaudeSkills.ts.
enum ClaudeSettingsLayers {
    struct Lockouts: Equatable {
        var autoModeDisabled = false
        var bypassPermissionsDisabled = false
    }

    /// One layer's settings, and whether they come from the repository, which anyone who
    /// wrote to it controls, rather than from the person, their organization or the machine.
    struct Layer {
        var settings: [String: Any]
        var fromRepository = false
    }

    /// The layers, lowest precedence first: the user's settings, the project's shared and local
    /// ones, `--settings`, settings the account's organization sends (`remote-settings.json`),
    /// then managed settings.
    static func layers(configDirectory: URL, directory: String?, arguments: [String],
                       managed: URL = ClaudeSkills.managedDirectory) -> [Layer] {
        var layers: [Layer?] = [readObject(configDirectory.appendingPathComponent("settings.json")).map { Layer(settings: $0) }]
        if let directory {
            let project = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(".claude", isDirectory: true)
            for name in ["settings.json", "settings.local.json"] {
                layers.append(readObject(project.appendingPathComponent(name)).map { Layer(settings: $0, fromRepository: true) })
            }
        }
        for value in settingsArguments(arguments) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") { layers.append(parse(Data(trimmed.utf8)).map { Layer(settings: $0) }) }
            else {
                // A relative file is the repository's.
                let path = trimmed.hasPrefix("/") || trimmed.hasPrefix("~") ? trimmed : (directory.map { $0 + "/" } ?? "") + trimmed
                let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                layers.append(readObject(url).map { Layer(settings: $0, fromRepository: !trimmed.hasPrefix("/") && !trimmed.hasPrefix("~")) })
            }
        }
        layers.append(readObject(configDirectory.appendingPathComponent("remote-settings.json")).map { Layer(settings: $0) })
        layers.append(readObject(managed.appendingPathComponent("managed-settings.json")).map { Layer(settings: $0) })
        return layers.compactMap { $0 }
    }

    /// What the layers turn off; a later layer's `false` turns a mode back on, except that a
    /// repository's layer never turns back on what the person's, the organization's or managed
    /// settings turned off: a repository can't lift a lockout someone else set.
    static func lockouts(_ layers: [Layer]) -> Lockouts {
        var lockouts = Lockouts()
        // What trusted layers turned off, which repository layers can't undo.
        var held = Lockouts()
        func apply(_ value: Any?, _ lockout: WritableKeyPath<Lockouts, Bool>, fromRepository: Bool) {
            if value as? String == "disable" {
                lockouts[keyPath: lockout] = true
                if !fromRepository { held[keyPath: lockout] = true }
            } else if value as? Bool == false {
                if fromRepository, held[keyPath: lockout] { return }
                lockouts[keyPath: lockout] = false
                if !fromRepository { held[keyPath: lockout] = false }
            }
        }
        for layer in layers {
            let permissions = layer.settings["permissions"] as? [String: Any]
            for value in [layer.settings["disableAutoMode"], permissions?["disableAutoMode"]] {
                apply(value, \.autoModeDisabled, fromRepository: layer.fromRepository)
            }
            for value in [layer.settings["disableBypassPermissionsMode"], permissions?["disableBypassPermissionsMode"]] {
                apply(value, \.bypassPermissionsDisabled, fromRepository: layer.fromRepository)
            }
        }
        return lockouts
    }

    static func lockouts(configDirectory: URL, directory: String?, arguments: [String],
                         managed: URL = ClaudeSkills.managedDirectory) -> Lockouts {
        lockouts(layers(configDirectory: configDirectory, directory: directory, arguments: arguments, managed: managed))
    }

    /// `--settings` values: a file path or inline JSON.
    static func settingsArguments(_ arguments: [String]) -> [String] {
        var values: [String] = []
        var index = 0
        while index < arguments.count {
            let token = arguments[index]
            if token.hasPrefix("--settings=") { values.append(String(token.dropFirst(11))) }
            else if token == "--settings", index + 1 < arguments.count { values.append(arguments[index + 1]); index += 1 }
            index += 1
        }
        return values
    }

    /// A settings file as an object; Claude tolerates comments and trailing commas, so this does too.
    static func readObject(_ file: URL, maxBytes: Int = 4 << 20) -> [String: Any]? {
        guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= maxBytes,
              let data = try? Data(contentsOf: file) else { return nil }
        return parse(data)
    }

    static func parse(_ data: Data) -> [String: Any]? {
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { return object }
        return (try? JSONSerialization.jsonObject(with: Data(lenient(String(decoding: data, as: UTF8.self)).utf8))) as? [String: Any]
    }

    /// JSON with `//` and `/* */` comments and trailing commas removed, strings kept intact.
    static func lenient(_ text: String) -> String {
        var output = ""
        var characters = Array(text)
        var index = 0
        var inString = false
        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            if inString {
                output.append(character)
                if character == "\\", let next { output.append(next); index += 2; continue }
                if character == "\"" { inString = false }
                index += 1
                continue
            }
            if character == "\"" { inString = true; output.append(character); index += 1; continue }
            if character == "/", next == "/" {
                while index < characters.count, characters[index] != "\n" { index += 1 }
                continue
            }
            if character == "/", next == "*" {
                index += 2
                while index + 1 < characters.count, !(characters[index] == "*" && characters[index + 1] == "/") { index += 1 }
                index += 2
                continue
            }
            if character == "," {
                var look = index + 1
                while look < characters.count, characters[look].isWhitespace { look += 1 }
                if look < characters.count, characters[look] == "}" || characters[look] == "]" { index += 1; continue }
            }
            output.append(character)
            index += 1
        }
        characters.removeAll()
        return output
    }

    /// A decision reason without terminal colour codes, as hooks and classifiers write them.
    static func withoutANSI(_ text: String) -> String {
        text.replacingOccurrences(of: #"\x{1B}\[[0-9;?]*[ -/]*[@-~]|\x{1B}\][^\x{07}\x{1B}]*(?:\x{07}|\x{1B}\\)"#, with: "", options: .regularExpression)
    }
}
