import Foundation

/// A barrier for replaying a provider's stream deterministically: the producer calls
/// `beforeEmit(_:)` before each event it sends, and a test holds the stream at a named point,
/// waits until the producer has reached it, checks what was seen so far, then releases it.
/// Every wait is on a condition variable, never a sleep, so a test is as fast as the code
/// under test and never races it.
final class AgentReplayGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var held: Set<String>
    private var reached: [String: Int] = [:]
    private var releasedAll = false
    /// How long a held producer waits before going on by itself, so a test that forgot to
    /// release can't hang the suite.
    let safetyTimeout: TimeInterval

    init(holding points: Set<String> = [], safetyTimeout: TimeInterval = 30) {
        held = points
        self.safetyTimeout = safetyTimeout
    }

    /// Holds the producer the next time it reaches `point`.
    func hold(_ point: String) {
        condition.withLock {
            held.insert(point)
            releasedAll = false
        }
    }

    /// Called by the producer before it emits `point`: notes it reached it, then waits while
    /// the point is held.
    func beforeEmit(_ point: String) {
        condition.lock()
        defer { condition.unlock() }
        reached[point, default: 0] += 1
        condition.broadcast()
        let deadline = Date().addingTimeInterval(safetyTimeout)
        while held.contains(point), !releasedAll {
            if !condition.wait(until: deadline) { break }
        }
    }

    /// Waits until the producer has reached `point` `count` times; false on timeout.
    @discardableResult
    func waitForReached(_ point: String, count: Int = 1, timeout: TimeInterval = 10) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while reached[point, default: 0] < count {
            if !condition.wait(until: deadline) { return reached[point, default: 0] >= count }
        }
        return true
    }

    /// How many times the producer reached `point`.
    func count(_ point: String) -> Int { condition.withLock { reached[point, default: 0] } }

    /// Lets a producer held at `point` go on, and later ones pass it.
    func release(_ point: String) {
        condition.withLock {
            held.remove(point)
            condition.broadcast()
        }
    }

    /// Lets every held producer go on, and holds nothing from now on.
    func releaseAll() {
        condition.withLock {
            held.removeAll()
            releasedAll = true
            condition.broadcast()
        }
    }
}
