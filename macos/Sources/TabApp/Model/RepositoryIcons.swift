import AppKit
import TabCore
import TabProtocol

extension AppModel {
    /// The repository's icon: the one remembered from the last launch at once,
    /// then the one found now. Local folders are searched on disk, others
    /// through the side connection.
    public func repositoryIcon(_ repository: RepositoryId) -> NSImage? {
        guard let target = state.repository(repository), !target.home else { return nil }
        if target.serverId.isLocal {
            let key = target.directory.rawValue
            guard target.status == .available else { return iconCache.knownIcon(for: key) }
            return iconCache.icon(for: key)
        }
        let key = repository.description
        guard target.status == .available, sideClient(for: repository) != nil else { return remoteIconCache.knownIcon(for: key) }
        return remoteIconCache.icon(for: key)
    }

    /// The key each listed repository's icon goes by.
    func repositoryIconKeys() -> (local: Set<String>, remote: Set<String>) {
        var local: Set<String> = []
        var remote: Set<String> = []
        for repository in state.repositories where !repository.home {
            if repository.serverId.isLocal {
                local.insert(repository.directory.rawValue)
            } else {
                remote.insert(repository.id.description)
            }
        }
        return (local, remote)
    }

    /// Looks up `server`'s repository icons again once it reconnects.
    func refreshRepositoryIcons(server: ServerId) {
        guard !server.isLocal else { return }
        for repository in state.repositories where repository.serverId == server && !repository.home {
            remoteIconCache.invalidate(repository.id.description)
        }
    }

    /// Searches a remote repository's files for its icon.
    nonisolated static func findRemoteIcon(side: ServerAPI, repository: RepositoryId) async -> RepositoryIconLookup {
        var failed = false
        let icon = await RepositoryIconFinder.find(
            list: { directory in
                do {
                    let reply = try await side.files(FilesRequest(repository: repository, action: .list(ServerPath(directory))))
                    guard case .entries(let entries) = reply else { return [] }
                    return entries.map {
                        RepositoryIconEntry(name: $0.name.rawValue, path: $0.path.rawValue, isDirectory: $0.isDirectory, isIgnored: $0.isIgnored)
                    }
                } catch {
                    failed = true
                    return []
                }
            },
            read: { path in
                let reply = try? await side.files(FilesRequest(repository: repository, action: .readBytes(ServerPath(path))))
                guard case .bytes(let file)? = reply else { return nil }
                return file.bytes
            }
        )
        if let icon { return .found(icon) }
        return failed ? .unavailable : .none
    }
}
