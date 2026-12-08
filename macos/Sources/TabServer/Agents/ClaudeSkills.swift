import Foundation

/// The skills Claude Code loads, found the way it finds them: managed skills, the user's, the
/// project's and `--add-dir` folders', claude.ai skills synced to this Mac, then those of
/// `--plugin-dir` plugins and of installed and synced plugins. `skillOverrides` in Claude's
/// settings turn a skill off or keep it for the person alone.
///
/// Behavioral reference: the provider source's Drivers/ClaudeSkills.ts and ClaudeSkillDispatch.ts.
enum ClaudeSkills {
    struct Skill: Equatable {
        var name: String
        var path: String
        var description: String?
        /// False when a `skillOverrides` entry turns it off.
        var enabled = true
        var scope: Scope
        /// Only the person may run it (`disable-model-invocation`, or the `user-invocable-only`
        /// override): Claude's Skill tool refuses it.
        var userInvocationOnly = false
        /// False when its frontmatter hides it from the person's `/` menu.
        var userInvocable = true
    }

    enum Scope: String { case user, project }

    enum Override: String {
        case on, nameOnly = "name-only", userInvocableOnly = "user-invocable-only", off
        var enabled: Bool { self != .off }
        var userInvocationOnly: Bool { self == .userInvocableOnly }
    }

    struct Settings: Equatable {
        var overrides: [String: Override] = [:]
        var enabledPlugins: [String: Bool] = [:]
        var syncedPluginsHidden = false
        var syncedSkillsHidden = false
    }

    struct Root: Equatable {
        var directory: URL
        var scope: Scope
        var prefix: String?
        var synced = false
    }

    static let managedDirectory = URL(fileURLWithPath: "/Library/Application Support/ClaudeCode", isDirectory: true)
    static let syncedSkillPrefix = "anthropic-skills"
    private static let maxSkills = 1024
    private static let maxFileBytes = 512 * 1024

    // MARK: Settings

    /// Claude's settings files, lowest precedence first.
    static func settingsFiles(configDirectory: URL, directory: String?, managed: URL = managedDirectory) -> [URL] {
        var files = [configDirectory.appendingPathComponent("settings.json")]
        if let directory {
            let project = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(".claude", isDirectory: true)
            files += [project.appendingPathComponent("settings.json"), project.appendingPathComponent("settings.local.json")]
        }
        files.append(managed.appendingPathComponent("managed-settings.json"))
        return files
    }

    static func readSettings(configDirectory: URL, directory: String?, managed: URL = managedDirectory) -> Settings {
        var settings = Settings()
        let project = directory.map { URL(fileURLWithPath: $0).appendingPathComponent(".claude/settings.json").standardizedFileURL }
        for file in settingsFiles(configDirectory: configDirectory, directory: directory, managed: managed) {
            guard let object = ClaudeSettingsLayers.readObject(file) else { continue }
            for (name, value) in (object["skillOverrides"] as? [String: Any] ?? [:]).prefix(1024) {
                if let override = (value as? String).flatMap(Override.init(rawValue:)) { settings.overrides[name] = override }
            }
            for (key, value) in (object["enabledPlugins"] as? [String: Any] ?? [:]).prefix(1024) {
                if let enabled = value as? Bool { settings.enabledPlugins[key] = enabled } else { settings.enabledPlugins.removeValue(forKey: key) }
            }
            // Claude ignores these switches in shared project settings, and honours only false.
            let shared = file.standardizedFileURL == project
            if !shared, object["syncClaudeAiPlugins"] as? Bool == false { settings.syncedPluginsHidden = true }
            if !shared, object["syncClaudeAiSkills"] as? Bool == false { settings.syncedSkillsHidden = true }
        }
        return settings
    }

    // MARK: Launch arguments

    /// `--add-dir` folders, repeatable and variadic: every value up to the next flag.
    static func addDirectories(_ arguments: [String]) -> [String] {
        var directories: [String] = []
        var collecting = false
        for token in arguments {
            if token == "--add-dir" { collecting = true; continue }
            if token.hasPrefix("--add-dir=") { directories.append(String(token.dropFirst(10))); collecting = false; continue }
            if token.hasPrefix("-") { collecting = false; continue }
            if collecting { directories.append(token) }
        }
        return directories.filter { !$0.isEmpty }
    }

    /// `--plugin-dir` folders, repeatable.
    static func pluginDirectories(_ arguments: [String]) -> [String] {
        var directories: [String] = []
        var index = 0
        while index < arguments.count {
            let token = arguments[index]
            if token.hasPrefix("--plugin-dir=") { directories.append(String(token.dropFirst(13))) }
            else if token == "--plugin-dir", index + 1 < arguments.count { directories.append(arguments[index + 1]); index += 1 }
            index += 1
        }
        return directories.filter { !$0.isEmpty }
    }

    // MARK: Roots

    /// Every skill folder in Claude's order; the first skill of a name wins.
    static func roots(configDirectory: URL, directory: String?, arguments: [String], environment: [String: String],
                      settings: Settings, home: String = NSHomeDirectory(), managed: URL = managedDirectory) -> [Root] {
        var roots = [Root(directory: managed.appendingPathComponent(".claude/skills", isDirectory: true), scope: .user),
                     Root(directory: configDirectory.appendingPathComponent("skills", isDirectory: true), scope: .user)]
        let cwd = directory.map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let cwd { roots.append(Root(directory: cwd.appendingPathComponent(".claude/skills", isDirectory: true), scope: .project)) }
        for added in addDirectories(arguments) {
            guard let folder = resolve(added, cwd: cwd, home: home, expandsTilde: true) else { continue }
            roots.append(Root(directory: folder.appendingPathComponent(".claude/skills", isDirectory: true), scope: .project))
        }
        // Ahead of plugins: Claude reserves `anthropic-skills:` names for synced skills.
        if !settings.syncedSkillsHidden, let bucket = syncedBucket(configDirectory: configDirectory, environment: environment, home: home) {
            let synced = configDirectory.appendingPathComponent("skills/synced", isDirectory: true)
            if FileManager.default.fileExists(atPath: synced.appendingPathComponent(".bucket-" + bucket).path) {
                roots.append(Root(directory: synced.appendingPathComponent(bucket, isDirectory: true), scope: .user,
                                  prefix: syncedSkillPrefix, synced: true))
            }
        }
        var claimed: Set<String> = []
        let inline = (pluginDirectories(arguments) + (environment["CLAUDE_CODE_PLUGIN_DIRS"] ?? "").split(separator: ":").map(String.init))
            .compactMap { resolve($0, cwd: cwd, home: home, expandsTilde: false) }
        for folder in inline.prefix(64) {
            for plugin in expandInlinePlugin(folder) {
                let prefix = manifest(plugin)?["name"] as? String ?? plugin.lastPathComponent
                guard settings.enabledPlugins[prefix] != false, claimed.insert(prefix.lowercased()).inserted else { continue }
                roots += pluginRoots(plugin, scope: .user, prefix: prefix)
            }
        }
        roots += installedPluginRoots(configDirectory: configDirectory, directory: directory, environment: environment,
                                      settings: settings, home: home, claimed: &claimed)
        if !settings.syncedPluginsHidden, let bucket = syncedBucket(configDirectory: configDirectory, environment: environment, home: home) {
            roots += syncedPluginRoots(configDirectory: configDirectory, bucket: bucket, settings: settings, claimed: &claimed)
        }
        return roots
    }

    private static func resolve(_ path: String, cwd: URL?, home: String, expandsTilde: Bool) -> URL? {
        var path = path.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return nil }
        if expandsTilde, path == "~" || path.hasPrefix("~/") { path = home + path.dropFirst() }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL }
        return cwd?.appendingPathComponent(path, isDirectory: true).standardizedFileURL
    }

    private static func manifest(_ plugin: URL) -> [String: Any]? {
        ClaudeSettingsLayers.readObject(plugin.appendingPathComponent(".claude-plugin/plugin.json"))
    }

    /// A plugin folder itself, or the plugins directly inside it.
    private static func expandInlinePlugin(_ folder: URL) -> [URL] {
        let manager = FileManager.default
        for component in [".claude-plugin/plugin.json", "skills", "SKILL.md"] where manager.fileExists(atPath: folder.appendingPathComponent(component).path) {
            return [folder]
        }
        return ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).sorted().prefix(256)
            .map { folder.appendingPathComponent($0, isDirectory: true) }
            .filter { manager.fileExists(atPath: $0.appendingPathComponent(".claude-plugin/plugin.json").path) }
    }

    /// A plugin's skill folders: a marketplace entry's own list, else `skills/`, a root
    /// `SKILL.md`, and what its manifest declares, each inside the plugin.
    static func pluginRoots(_ plugin: URL, scope: Scope, prefix: String, entrySkills: [String]? = nil) -> [Root] {
        let manager = FileManager.default
        let contained = { (relative: [String]) -> [URL] in
            let base = plugin.resolvingSymlinksInPath().standardizedFileURL.path
            return relative.prefix(64).compactMap { item in
                let folder = plugin.appendingPathComponent(item, isDirectory: true).standardizedFileURL
                let real = folder.resolvingSymlinksInPath().path
                guard real == base || real.hasPrefix(base + "/"), manager.fileExists(atPath: folder.path) else { return nil }
                return folder
            }
        }
        let defaultFolder = plugin.appendingPathComponent("skills", isDirectory: true)
        if let entrySkills, case let folders = contained(entrySkills), !folders.isEmpty {
            return folders.map { Root(directory: $0.path == plugin.standardizedFileURL.path ? defaultFolder : $0, scope: scope, prefix: prefix) }
        }
        var roots: [Root] = []
        let hasDefault = manager.fileExists(atPath: defaultFolder.path)
        if hasDefault { roots.append(Root(directory: defaultFolder, scope: scope, prefix: prefix)) }
        let declared = manifest(plugin)?["skills"]
        if declared == nil, !hasDefault, manager.fileExists(atPath: plugin.appendingPathComponent("SKILL.md").path) {
            roots.append(Root(directory: plugin, scope: scope, prefix: prefix))
        }
        let list = (declared as? String).map { [$0] } ?? (declared as? [Any])?.compactMap { $0 as? String } ?? []
        roots += contained(list).map { Root(directory: $0, scope: scope, prefix: prefix) }
        return roots
    }

    private static func installedPluginRoots(configDirectory: URL, directory: String?, environment: [String: String],
                                             settings: Settings, home: String, claimed: inout Set<String>) -> [Root] {
        let cwd = directory.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let plugins = environment["CLAUDE_CODE_PLUGIN_CACHE_DIR"].flatMap { resolve($0, cwd: cwd, home: home, expandsTilde: true) }
            ?? configDirectory.appendingPathComponent("plugins", isDirectory: true)
        guard let installed = ClaudeSettingsLayers.readObject(plugins.appendingPathComponent("installed_plugins.json"))?["plugins"] as? [String: Any] else { return [] }
        let marketplaces = ClaudeSettingsLayers.readObject(plugins.appendingPathComponent("known_marketplaces.json")) ?? [:]
        let workspace = cwd?.resolvingSymlinksInPath().standardizedFileURL.path
        var roots: [Root] = []
        for key in installed.keys.sorted().prefix(512) where settings.enabledPlugins[key] == true {
            let records = (installed[key] as? [Any] ?? []).compactMap { $0 as? [String: Any] }.filter { record in
                let scope = record["scope"] as? String
                if scope == "user" || scope == "managed" { return true }
                guard let project = record["projectPath"] as? String, let workspace else { return false }
                return URL(fileURLWithPath: project).standardizedFileURL.path == workspace
            }
            guard let install = records.first(where: { ($0["installPath"] as? String).map { FileManager.default.fileExists(atPath: $0) } ?? false })
                    ?? records.first, let path = install["installPath"] as? String,
                  let folder = resolve(path, cwd: cwd, home: home, expandsTilde: false) else { continue }
            let scope: Scope = ["user", "managed"].contains(install["scope"] as? String ?? "") ? .user : .project
            let prefix = manifest(folder)?["name"] as? String ?? String(key.split(separator: "@").first ?? "")
            guard !prefix.isEmpty, !claimed.contains(prefix.lowercased()) else { continue }
            if FileManager.default.fileExists(atPath: folder.path) { claimed.insert(prefix.lowercased()) }
            var entrySkills: [String]?
            if let at = key.lastIndex(of: "@"), at > key.startIndex {
                entrySkills = marketplaceEntrySkills(marketplaces, marketplace: String(key[key.index(after: at)...]), plugin: String(key[..<at]))
            }
            roots += pluginRoots(folder, scope: scope, prefix: prefix, entrySkills: entrySkills)
        }
        return roots
    }

    /// A marketplace entry's `skills`, which Claude applies only when the entry's source is the marketplace root.
    static func marketplaceEntrySkills(_ marketplaces: [String: Any], marketplace: String, plugin: String) -> [String]? {
        guard let location = (marketplaces[marketplace] as? [String: Any])?["installLocation"] as? String, !location.isEmpty,
              let manifest = ClaudeSettingsLayers.readObject(URL(fileURLWithPath: location).appendingPathComponent(".claude-plugin/marketplace.json")),
              let entry = (manifest["plugins"] as? [Any])?.compactMap({ $0 as? [String: Any] }).first(where: { $0["name"] as? String == plugin }),
              let source = entry["source"] as? String,
              source.split(whereSeparator: { $0 == "/" || $0 == "\\" }).allSatisfy({ $0 == "." }) else { return nil }
        if let skills = entry["skills"] as? String { return [skills] }
        return (entry["skills"] as? [Any])?.compactMap { $0 as? String }
    }

    private static func syncedPluginRoots(configDirectory: URL, bucket: String, settings: Settings, claimed: inout Set<String>) -> [Root] {
        let synced = configDirectory.appendingPathComponent("plugins/synced", isDirectory: true)
        guard FileManager.default.fileExists(atPath: synced.appendingPathComponent(".bucket-" + bucket).path),
              let rows = ClaudeSettingsLayers.readObject(synced.appendingPathComponent(bucket).appendingPathComponent("manifest.json"))?["plugins"] as? [Any] else { return [] }
        let disabled = Set(settings.enabledPlugins.compactMap { key, enabled in
            !enabled && key.hasSuffix("@synced") ? String(key.dropLast(7)).lowercased() : nil
        })
        var roots: [Root] = []
        for row in rows.prefix(256) {
            guard let row = row as? [String: Any], let name = row["name"] as? String else { continue }
            let folderName = syncedFolderName(name)
            guard !folderName.isEmpty, !folderName.hasPrefix(".") else { continue }
            let generation = (row["generation"] as? NSNumber)?.intValue ?? 0
            let folder = synced.appendingPathComponent(bucket, isDirectory: true)
                .appendingPathComponent(generation >= 2 ? "\(folderName)~g\(generation)" : folderName, isDirectory: true)
            let prefix = manifest(folder)?["name"] as? String ?? folderName
            guard !disabled.contains(prefix.lowercased()), claimed.insert(prefix.lowercased()).inserted else { continue }
            roots += pluginRoots(folder, scope: .user, prefix: prefix)
        }
        return roots
    }

    /// Claude's folder for a synced plugin: reserved characters become `_`, trailing dots and spaces go.
    static func syncedFolderName(_ name: String) -> String {
        var folder = String(name.map { "<>:\"|?*\\/".contains($0) ? "_" : $0 })
        while let last = folder.last, last == "." || last == " " { folder.removeLast() }
        return folder
    }

    /// The `<org>_<account>` folder Claude syncs the signed-in account's claude.ai skills and plugins into.
    static func syncedBucket(configDirectory: URL, environment: [String: String], home: String = NSHomeDirectory()) -> String? {
        let accountFile = (environment["CLAUDE_CONFIG_DIR"]?.isEmpty == false ? configDirectory : URL(fileURLWithPath: home))
            .appendingPathComponent(".claude.json")
        let account = ClaudeSettingsLayers.readObject(accountFile, maxBytes: 16 << 20)?["oauthAccount"] as? [String: Any]
        let organization = environment["CLAUDE_CODE_ORGANIZATION_UUID"] ?? account?["organizationUuid"] as? String
        let accountID: String?
        if let account, environment["CLAUDE_CODE_OAUTH_TOKEN"] == nil {
            accountID = account["accountUuid"] as? String
        } else if let configured = environment["CLAUDE_CODE_ACCOUNT_UUID"], isUUID(configured) {
            accountID = configured
        } else { accountID = "unbound" }
        guard let organization, let accountID, isUUID(organization), accountID == "unbound" || isUUID(accountID) else { return nil }
        return organization.lowercased() + "_" + accountID.lowercased()
    }

    private static func isUUID(_ value: String) -> Bool {
        value.range(of: #"^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$"#, options: .regularExpression) != nil
    }

    // MARK: Skills

    /// The skills of `roots`, first name first, sorted by name.
    static func skills(roots: [Root], settings: Settings) -> [Skill] {
        let manager = FileManager.default
        var found: [String: Skill] = [:]
        for root in roots {
            let single = root.prefix != nil && manager.fileExists(atPath: root.directory.appendingPathComponent("SKILL.md").path)
            let entries = single ? [root.directory.lastPathComponent]
                : ((try? manager.contentsOfDirectory(atPath: root.directory.path)) ?? []).sorted()
            for entry in entries.prefix(512) {
                guard found.count < maxSkills else { break }
                let file = single ? root.directory.appendingPathComponent("SKILL.md")
                    : root.directory.appendingPathComponent(entry, isDirectory: true).appendingPathComponent("SKILL.md")
                guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= maxFileBytes,
                      let data = try? Data(contentsOf: file) else { continue }
                let metadata = AgentComposerContextService.frontmatter(String(decoding: data, as: UTF8.self))
                let folder = entry.trimmingCharacters(in: .whitespaces)
                guard !folder.isEmpty else { continue }
                var name = folder
                if let prefix = root.prefix {
                    let declared = single ? metadata["name"] ?? "" : ""
                    let bare = declared.hasPrefix(prefix + ":") ? String(declared.dropFirst(prefix.count + 1)) : declared
                    let local = root.synced ? entry : String((bare.isEmpty ? entry : bare).map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" ? $0 : "-" })
                    name = prefix + ":" + local
                    guard validName(name) else { continue }
                } else {
                    // Claude refuses local skills that claim the synced namespace.
                    let reserved = [folder, metadata["name"]].contains { candidate in
                        guard let candidate = candidate?.lowercased() else { return false }
                        return candidate == syncedSkillPrefix || candidate.hasPrefix(syncedSkillPrefix + ":")
                    }
                    if reserved { continue }
                }
                guard found[name] == nil else { continue }
                // Plugin skills ignore skillOverrides; synced ones honour their full or bare name.
                let override = root.prefix == nil ? settings.overrides[name] : root.synced ? settings.overrides[name] ?? settings.overrides[folder] : nil
                let disabledModel = ["true", "yes", "on", "1"].contains(metadata["disable-model-invocation"]?.lowercased() ?? "")
                let invocable = !["false", "no", "off", "0"].contains(metadata["user-invocable"]?.lowercased() ?? "")
                found[name] = Skill(name: name, path: file.path, description: metadata["description"].map { String($0.prefix(512)) },
                                    enabled: override?.enabled ?? true, scope: root.scope,
                                    userInvocationOnly: disabledModel || override?.userInvocationOnly == true, userInvocable: invocable)
            }
        }
        return found.values.sorted { $0.name < $1.name }
    }

    /// Everything Claude Code would load for a launch in `directory`.
    static func discover(configDirectory: URL, directory: String?, arguments: [String], environment: [String: String],
                         home: String = NSHomeDirectory(), managed: URL = managedDirectory) -> [Skill] {
        let settings = readSettings(configDirectory: configDirectory, directory: directory, managed: managed)
        let roots = roots(configDirectory: configDirectory, directory: directory, arguments: arguments, environment: environment,
                          settings: settings, home: home, managed: managed)
        return skills(roots: roots, settings: settings)
    }

    static func validName(_ name: String) -> Bool {
        name.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9:_-]*$"#, options: .regularExpression) != nil && name.contains(where: \.isLetter)
            && name.utf8.count <= 128
    }

    // MARK: Native dispatch (#87113)

    /// How a prompt that names skills is sent. Claude expands one skill per message, and only
    /// when `/name` starts its text block; everything after the name becomes the skill's
    /// arguments. https://github.com/anthropics/claude-code/issues/87113
    struct Dispatch: Equatable {
        /// The whole prompt with mentions as `/name`, or nil when the last mention opens it.
        var leadingText: String?
        /// `/name` and what follows it, to be the message's last text block, after attachments.
        var commandText: String
    }

    /// Plans `$name` mentions of `skills` in `prompt`. Only the last skill expands natively;
    /// an earlier one Claude's Skill tool would refuse points at its file instead. Mentions
    /// before `mentionsFrom`, such as an inlined handoff, stay plain text.
    static func dispatch(_ prompt: String, skills: [String: Skill], mentionsFrom: Int = 0) -> Dispatch? {
        guard let pattern = try? NSRegularExpression(pattern: #"(^|\s)\$([a-zA-Z0-9][a-zA-Z0-9:_-]*)(?=\s|$)"#) else { return nil }
        let text = prompt as NSString
        struct Mention { var name: String; var skill: Skill; var start: Int; var end: Int }
        let mentions = pattern.matches(in: prompt, range: NSRange(location: 0, length: text.length)).compactMap { match -> Mention? in
            let name = text.substring(with: match.range(at: 2))
            guard name.contains(where: \.isLetter), let skill = skills[name] else { return nil }
            let start = match.range(at: 0).location + match.range(at: 1).length
            guard start >= mentionsFrom else { return nil }
            return Mention(name: name, skill: skill, start: start, end: match.range.location + match.range.length)
        }
        guard let last = mentions.last else { return nil }
        var annotated: Set<String> = [last.name]
        var inline = ""
        var cursor = 0
        for mention in mentions {
            inline += text.substring(with: NSRange(location: cursor, length: mention.start - cursor)) + "/" + mention.name
            if mention.skill.userInvocationOnly, annotated.insert(mention.name).inserted {
                inline += " [The user invoked this skill. Follow the instructions at: \(mention.skill.path)]"
            }
            cursor = mention.end
        }
        inline += text.substring(from: cursor)
        let before = text.substring(to: last.start).trimmingCharacters(in: .whitespacesAndNewlines)
        let command = "/" + last.name + text.substring(from: last.end)
        return Dispatch(leadingText: before.isEmpty ? nil : trimmingTrailing(inline), commandText: trimmingTrailing(command))
    }

    /// Claude content for `/name args` with attachments: their references first, the files,
    /// then the command as the last text block, so Claude expands the skill natively.
    static func dispatchContent(leading: String?, command: String, attachmentBlocks: [[String: Any]]) -> [[String: Any]] {
        var content: [[String: Any]] = []
        if let leading, !leading.isEmpty { content.append(["type": "text", "text": leading]) }
        content += attachmentBlocks
        content.append(["type": "text", "text": command])
        return content
    }

    private static func trimmingTrailing(_ text: String) -> String {
        var text = text
        while let last = text.last, last.isWhitespace { text.removeLast() }
        return text
    }
}
