import Foundation
import TabProtocol

/// The repositories new tabs opened in last, newest first, so the New Tab
/// sheet lists them first and a Home Screen quick action starts an agent in
/// the last one.
public struct RecentRepositories {
    /// One place a tab opened, on its Mac.
    public struct Entry: Codable, Hashable, Sendable {
        public var server: ServerId
        public var repository: RepositoryId
    }

    private let defaults: UserDefaults
    private static let key = "newTab.recentRepositories"
    /// How many it keeps across every Mac.
    static let limit = 12

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Every entry, newest first.
    public var entries: [Entry] {
        guard let data = defaults.data(forKey: Self.key) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    /// The repository a tab opened in last, on any Mac.
    public var last: Entry? { entries.first }

    /// `repository` on `server`'s Mac, newest first.
    public func recent(on server: ServerId) -> [RepositoryId] {
        entries.filter { $0.server == server }.map(\.repository)
    }

    /// A tab opened in `repository`: it moves to the front.
    public func note(_ repository: RepositoryId, on server: ServerId) {
        let entry = Entry(server: server, repository: repository)
        let next = Array(([entry] + entries.filter { $0 != entry }).prefix(Self.limit))
        guard let data = try? JSONEncoder().encode(next) else { return }
        defaults.set(data, forKey: Self.key)
    }

    /// `locations` with the `recent` ones first, newest first, and the rest
    /// in their own order. Home stays where it is.
    public static func ordered(_ locations: [RepositoryDescriptor], recent: [RepositoryId]) -> [RepositoryDescriptor] {
        let byId = Dictionary(locations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let front = recent.compactMap { byId[$0] }.filter { !$0.home }
        let ids = Set(front.map(\.id))
        return front + locations.filter { !ids.contains($0.id) }
    }
}
