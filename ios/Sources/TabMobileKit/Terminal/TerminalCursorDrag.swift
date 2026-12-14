import Foundation

/// Turns a finger sliding over the accessory bar's cursor key into arrow
/// keys, as the space bar moves the cursor on the system keyboard. A drag
/// sticks to the axis it starts along, so a sideways swipe that wobbles
/// never sends Up or Down, which would page through the shell's history.
public struct TerminalCursorDrag: Sendable {
    public enum Arrow: String, Sendable, CaseIterable {
        case left = "arrow_left"
        case right = "arrow_right"
        case up = "arrow_up"
        case down = "arrow_down"

        /// The key name the server encodes.
        public var key: String { rawValue }
    }

    enum Axis {
        case horizontal
        case vertical
    }

    /// Points of travel per arrow along each axis.
    public var horizontalStep: Double
    public var verticalStep: Double
    /// How far the finger moves before the drag picks an axis.
    public var lockDistance: Double
    /// The most keys one movement sends, so a flick can't flood the terminal.
    public var maxKeys: Int

    private var axis: Axis?
    private var x: Double = 0
    private var y: Double = 0

    public init(horizontalStep: Double = 10, verticalStep: Double = 22, lockDistance: Double = 6, maxKeys: Int = 40) {
        self.horizontalStep = horizontalStep
        self.verticalStep = verticalStep
        self.lockDistance = lockDistance
        self.maxKeys = maxKeys
    }

    /// Takes the finger's movement since the last call and returns the
    /// arrows to send for it; leftover travel carries over.
    public mutating func move(dx: Double, dy: Double) -> [Arrow] {
        x += dx
        y += dy
        if axis == nil {
            guard max(abs(x), abs(y)) >= lockDistance else { return [] }
            axis = abs(x) >= abs(y) ? .horizontal : .vertical
        }
        switch axis {
        case .horizontal:
            y = 0
            return take(&x, step: horizontalStep, negative: .left, positive: .right)
        case .vertical:
            x = 0
            return take(&y, step: verticalStep, negative: .up, positive: .down)
        case nil:
            return []
        }
    }

    /// Forgets the axis and leftover travel, for the next drag.
    public mutating func end() {
        axis = nil
        x = 0
        y = 0
    }

    private func take(_ distance: inout Double, step: Double, negative: Arrow, positive: Arrow) -> [Arrow] {
        guard step > 0 else { return [] }
        let count = Int(distance / step)
        guard count != 0 else { return [] }
        distance -= Double(count) * step
        return Array(repeating: count < 0 ? negative : positive, count: min(abs(count), maxKeys))
    }
}
