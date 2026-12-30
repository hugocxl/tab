import Foundation

/// Answers about two commits, which never change once known: how far apart they are, which files
/// differ and how. A lane is asked about far more often than it or its base moves.
final class GitFacts: @unchecked Sendable {
    static let shared = GitFacts()

    /// What is remembered at most, counting bytes: a few hundred lanes with their diffs.
    static let limit = 32 * 1024 * 1024

    private let lock = NSLock()
    private var known: [String: Data] = [:]
    /// Oldest first.
    private var order: [String] = []
    private var bytes = 0

    /// The answer to `question` in the repository `common`, from memory or from `ask`. A failure isn't kept.
    func answer(_ common: String, _ question: String, _ ask: () -> Data?) -> Data? {
        let key = common + "\0" + question
        if let answer = lock.withLock({ known[key] }) { return answer }
        guard let answer = ask() else { return nil }
        lock.withLock {
            guard known[key] == nil else { return }
            known[key] = answer
            order.append(key)
            bytes += answer.count + key.utf8.count
            var dropped = 0
            while bytes > Self.limit, dropped < order.count {
                let oldest = order[dropped]
                bytes -= (known.removeValue(forKey: oldest)?.count ?? 0) + oldest.utf8.count
                dropped += 1
            }
            order.removeFirst(dropped)
        }
        return answer
    }
}
