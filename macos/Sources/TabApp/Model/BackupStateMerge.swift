import Foundation
import TabCore

/// How a backup's `state.json` meets the current one: the backup holds this
/// computer's repositories with their layouts but no sessions. Existing repositories
/// stay; a backed-up repository whose folder is already one gets the backup's
/// panes; the rest are added. The layouts go to this computer's server the
/// next time the app connects, as tabs kept from before servers kept them.
enum BackupStateMerge {
    static func merge(imported: Data, current: Data?) throws -> Data {
        let current = try current ?? AppStateStore.encode(AppState.bootstrap())
        guard var target = try JSONSerialization.jsonObject(with: current) as? [String: Any],
              let source = try JSONSerialization.jsonObject(with: imported) as? [String: Any]
        else { return current }
        var repositories = target["repositories"] as? [[String: Any]] ?? []
        let incoming = source["repositories"] as? [[String: Any]] ?? []
        let local = ServerId.local.description
        var repositoryIds: [String: String] = [:]
        var added = Set<String>()
        var fontSizes = target["terminalFontSizes"] as? [String: Double] ?? [:]
        let importedSizes = source["terminalFontSizes"] as? [String: Double] ?? [:]
        for var repository in incoming where (repository["serverId"] as? String) == local {
            repository["tabs"] = restoredTabs(repository["tabs"] as? [[String: Any]] ?? [], sizes: importedSizes, into: &fontSizes)
            let directory = repository["directory"] as? String
            if let index = repositories.firstIndex(where: {
                guard ($0["serverId"] as? String) == local else { return false }
                if (repository["home"] as? Bool) == true { return ($0["home"] as? Bool) == true }
                return ($0["home"] as? Bool) != true && ($0["directory"] as? String) == directory
            }) {
                if let old = repository["id"] as? String, let matched = repositories[index]["id"] as? String {
                    repositoryIds[old] = matched
                }
                if let imported = repository["tabs"] { repositories[index]["tabs"] = imported }
                continue
            }
            let id = repository["id"] as? String
            guard !repositories.contains(where: { ($0["id"] as? String) == id }) else { continue }
            repositories.append(repository)
            if let id {
                repositoryIds[id] = id
                added.insert(id)
            }
        }
        for index in repositories.indices {
            guard let id = repositories[index]["id"] as? String, repositoryIds[id] == id,
                  let parent = repositories[index]["parentId"] as? String, let mapped = repositoryIds[parent] else { continue }
            repositories[index]["parentId"] = mapped
        }
        var servers = target["servers"] as? [String: Any] ?? [:]
        var server = servers[local] as? [String: Any] ?? [:]
        var intents = server["repositoryIntents"] as? [[String: Any]] ?? []
        for repository in repositories where (repository["id"] as? String).map(added.contains) == true {
            let descriptor = try JSONDecoder().decode(RepositoryDescriptor.self, from: JSONSerialization.data(withJSONObject: repository))
            let intent = RepositoryIntent(mutation: .create(descriptor))
            let encoded = try JSONEncoder().encode(intent)
            if let value = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] { intents.append(value) }
        }
        guard intents.count <= AppState.maximumRepositoryIntents else {
            throw AppError.invalidState("too many restored repositories; reconnect before importing more repositories")
        }
        server["repositoryIntents"] = intents
        servers[local] = server
        target["servers"] = servers
        target["repositories"] = repositories
        target["terminalFontSizes"] = fontSizes
        var workspaces = target["workspaces"] as? [[String: Any]] ?? []
        for var workspace in source["workspaces"] as? [[String: Any]] ?? [] {
            let members = workspace["repositories"] as? [String] ?? []
            workspace["repositories"] = members.compactMap { repositoryIds[$0] }
            let id = workspace["id"] as? String
            if let index = workspaces.firstIndex(where: { ($0["id"] as? String) == id }) {
                let remoteIds = Set(repositories.filter { ($0["serverId"] as? String) != local }.compactMap { $0["id"] as? String })
                let remote = (workspaces[index]["repositories"] as? [String] ?? []).filter(remoteIds.contains)
                workspace["repositories"] = (workspace["repositories"] as? [String] ?? []) + remote
                workspaces[index] = workspace
            } else {
                workspaces.append(workspace)
            }
        }
        if !workspaces.isEmpty { target["workspaces"] = workspaces }
        let data = try JSONSerialization.data(withJSONObject: target, options: [.sortedKeys])
        _ = try AppStateStore.decode(data)
        return data
    }

    /// Restored terminals get new creation tokens, so the server cannot replay
    /// an old creation receipt and bring a live session into a backup layout.
    private static func restoredTabs(_ tabs: [[String: Any]], sizes: [String: Double],
                                     into restoredSizes: inout [String: Double]) -> [[String: Any]] {
        tabs.map { original in
            var tab = original
            tab["id"] = TabId().description
            var ids: [String: String] = [:]
            tab["panes"] = (original["panes"] as? [[String: Any]] ?? []).map { original in
                var pane = original
                if let id = pane["id"] as? String {
                    let replacement = PaneId().description
                    ids[id] = replacement
                    pane["id"] = replacement
                    if let size = sizes[id] { restoredSizes[replacement] = size }
                }
                if var content = pane["content"] as? [String: Any] {
                    content["session"] = nil
                    pane["content"] = content
                }
                pane["proxy"] = nil
                return pane
            }
            if let layout = tab["layout"] as? [String: Any] { tab["layout"] = remapLayout(layout, ids: ids) }
            if let zoomed = tab["zoomed"] as? String { tab["zoomed"] = ids[zoomed] }
            return tab
        }
    }

    private static func remapLayout(_ original: [String: Any], ids: [String: String]) -> [String: Any] {
        var layout = original
        if let leaf = layout["leaf"] as? String { layout["leaf"] = ids[leaf] ?? leaf }
        if var split = layout["split"] as? [String: Any] {
            for branch in ["first", "second"] {
                if let child = split[branch] as? [String: Any] { split[branch] = remapLayout(child, ids: ids) }
            }
            layout["split"] = split
        }
        return layout
    }

    /// This computer's repositories with their layouts and the workspaces, as a
    /// backup keeps them: no sessions, no remote repositories, no pending work.
    static func backup(_ state: AppState, terminalFontSizes: [String: Double] = [:]) throws -> Data {
        let encoded = try AppStateStore.encode(state)
        guard var root = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else { return encoded }
        let local = ServerId.local.description
        var repositories = (root["repositories"] as? [[String: Any]] ?? []).filter { ($0["serverId"] as? String) == local }
        for index in repositories.indices {
            guard let id = (repositories[index]["id"] as? String).flatMap(RepositoryId.init(string:)),
                  let shown = state.repository(id)?.tabs,
                  var tabs = try JSONSerialization.jsonObject(with: JSONEncoder().encode(shown)) as? [[String: Any]]
            else { continue }
            for tab in tabs.indices {
                guard var panes = tabs[tab]["panes"] as? [[String: Any]] else { continue }
                tabs[tab]["zoomed"] = shown[tab].zoomed?.description
                for pane in panes.indices {
                    panes[pane]["title"] = shown[tab].panes[pane].title
                    panes[pane]["proxy"] = nil
                    guard var content = panes[pane]["content"] as? [String: Any] else { continue }
                    content["session"] = nil
                    panes[pane]["content"] = content
                }
                tabs[tab]["panes"] = panes
            }
            repositories[index]["tabs"] = tabs
        }
        root["repositories"] = repositories
        let panes = Set(repositories.flatMap { $0["tabs"] as? [[String: Any]] ?? [] }.flatMap { $0["panes"] as? [[String: Any]] ?? [] }.compactMap { $0["id"] as? String })
        root["terminalFontSizes"] = terminalFontSizes.filter { panes.contains($0.key) }
        root["servers"] = [String: Any]()
        root["paneTitles"] = nil
        var window = root["window"] as? [String: Any] ?? [:]
        window["currentRepository"] = state.home.id.description
        window["activePane"] = nil
        window["focusHistory"] = [Any]()
        window["selectedTab"] = [String: Any]()
        window["zoomed"] = [String: Any]()
        window["remoteServers"] = false
        root["window"] = window
        let ids = Set(repositories.compactMap { $0["id"] as? String })
        if var workspaces = root["workspaces"] as? [[String: Any]] {
            for index in workspaces.indices {
                let members = workspaces[index]["repositories"] as? [String] ?? []
                workspaces[index]["repositories"] = members.filter(ids.contains)
            }
            root["workspaces"] = workspaces
        }
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .prettyPrinted])
    }
}
