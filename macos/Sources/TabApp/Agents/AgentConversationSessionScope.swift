import TabProtocol

/// Bootstrap Home can be remapped before the first authoritative snapshot.
/// Afterwards body actions remain attached to that session's observed repository.
struct AgentConversationSessionScope {
    let session: SessionId
    private(set) var repository: RepositoryId?
    init(session: SessionId) { self.session = session }

    mutating func bind(snapshotSession: SessionId, snapshotRepository: RepositoryId, containerRepository: RepositoryId?) -> Bool {
        guard snapshotSession == session else { return false }
        if let repository { return repository == snapshotRepository }
        guard containerRepository == snapshotRepository else { return false }
        repository = snapshotRepository
        return true
    }
}
