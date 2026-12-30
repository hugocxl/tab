import Foundation

/// Blocking work shared out by index between the caller and helper threads. The caller takes
/// part itself, so it only ever waits for work already running: calls may nest, and a busy
/// thread pool makes them slower but never stuck.
private final class SharedWork<Value>: @unchecked Sendable {
    private let state = NSCondition()
    private let count: Int
    private let body: (Int) -> Value
    private var next = 0
    private var finished = 0
    private var values: [Value?]

    init(_ count: Int, _ body: @escaping (Int) -> Value) {
        self.count = count
        self.body = body
        values = Array(repeating: nil, count: count)
    }

    func help() {
        while let index = state.withLock({ () -> Int? in
            guard next < count else { return nil }
            defer { next += 1 }
            return next
        }) {
            let value = body(index)
            state.withLock {
                values[index] = value
                finished += 1
                if finished == count { state.broadcast() }
            }
        }
    }

    func results() -> [Value] {
        for _ in 1..<count { DispatchQueue.global(qos: .userInitiated).async { self.help() } }
        help()
        return state.withLock {
            while finished < count { state.wait() }
            return values.map { $0! }
        }
    }
}

/// Runs blocking `body` on every item at once and returns the results in order. Most of what
/// Tab asks Git takes less time than starting the process does, so independent questions are
/// asked together rather than one after another. `body` is escaping only because a helper that
/// starts late may hold it a moment longer; it is never called after this returns. `GitCommand` bounds how many processes run.
func concurrently<Item: Sendable, Value>(_ items: [Item], _ body: @escaping @Sendable (Item) -> Value) -> [Value] {
    guard items.count > 1 else { return items.map(body) }
    return SharedWork(items.count) { body(items[$0]) }.results()
}

/// `concurrently` for a `body` that may fail: every item runs to its end, then the first
/// failure in order is thrown.
func concurrentlyTrying<Item: Sendable, Value>(_ items: [Item], _ body: @escaping @Sendable (Item) throws -> Value) throws -> [Value] {
    try concurrently(items) { item in Result { try body(item) } }.map { try $0.get() }
}

private enum Either<First, Second> { case first(First), second(Second) }

/// Runs two blocking reads at once and returns both answers.
func both<First, Second>(_ first: @escaping @Sendable () -> First, _ second: @escaping @Sendable () -> Second) -> (First, Second) {
    let answers = concurrently([true, false]) { $0 ? Either<First, Second>.first(first()) : .second(second()) }
    guard case .first(let one) = answers[0], case .second(let two) = answers[1] else { preconditionFailure("answers in order") }
    return (one, two)
}
