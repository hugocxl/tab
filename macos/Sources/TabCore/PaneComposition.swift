import Foundation

/// Content-aware layout composition when adding panes to a tab.
///
/// Desktop workflows fit best in vertical columns (agents, editors, diffs,
/// phone simulators), while wide websites need horizontal breadth on compact
/// laptop displays. Auxiliary terminals tuck neatly beside or below the caller
/// instead of splitting a tab into equal narrow slivers or stealing half the
/// height from a preview pane.
public enum PaneComposition {
    /// Tab canvas dimensions in points, when known from an open window.
    public struct Viewport: Equatable, Sendable {
        public var width: Double
        public var height: Double

        public init(width: Double, height: Double) {
            self.width = width
            self.height = height
        }
    }

    /// How a new pane should be inserted and sized in an existing tab.
    public struct Plan: Equatable, Sendable {
        /// Optional re-dock of a 2-pane `[Agent, Terminal]` remainder before a
        /// hero pane claims a whole edge, keeping the workspace order-independent.
        public struct PreDock: Equatable, Sendable {
            public var pane: PaneId
            public var anchor: PaneId
            public var edge: Direction
            public var firstRatio: Double?

            public init(pane: PaneId, anchor: PaneId, edge: Direction, firstRatio: Double? = nil) {
                self.pane = pane
                self.anchor = anchor
                self.edge = edge
                self.firstRatio = firstRatio
            }
        }

        public var anchor: PaneId
        public var edge: Direction
        /// Promote the new pane to the whole-tab `edge` via `positionPane`.
        public var wholeEdge: Bool
        /// Target share (0.15...0.85) of the tab along `edge.axis`.
        public var share: Double?
        public var preDock: PreDock?

        public init(anchor: PaneId, edge: Direction, wholeEdge: Bool = false, share: Double? = nil,
                    preDock: PreDock? = nil) {
            self.anchor = anchor
            self.edge = edge
            self.wholeEdge = wholeEdge
            self.share = share
            self.preDock = preDock
        }
    }

    /// Below this canvas width (points), a 62% side column falls below typical
    /// desktop web breakpoints (~790pt), so unplaced browsers default to a
    /// full-width top strip.
    public static let wideBrowserThreshold: Double = 1280

    /// Clamps a 1...100 percentage to Tab's valid split share range (0.15...0.85).
    public static func share(fromPercent percent: Int) -> Double {
        min(max(Double(percent) / 100.0, Layout<PaneId>.minimumRatio), Layout<PaneId>.maximumRatio)
    }

    /// Computes how `newKind` should join `tab`.
    ///
    /// Explicit `--edge` / `--beside` (without `--dock`) are respected verbatim.
    /// Explicit `--dock` promotes the pane to a whole tab edge. With no explicit
    /// placement, orientation and share follow the pane kind, existing panes and
    /// viewport geometry.
    public static func plan(
        for newKind: PaneKind,
        simulatorName: String? = nil,
        in tab: Tab,
        caller: PaneId? = nil,
        explicitEdge: Direction? = nil,
        explicitAnchor: PaneId? = nil,
        explicitSharePercent: Int? = nil,
        dock: Bool = false,
        viewport: Viewport? = nil
    ) -> Plan? {
        let inTabAnchor = explicitAnchor.flatMap { tab.layout.contains($0) ? $0 : nil }
        let inTabCaller = caller.flatMap { tab.layout.contains($0) ? $0 : nil }
        guard let fallbackAnchor = inTabAnchor ?? inTabCaller ?? tab.layout.leaves.last else { return nil }
        let explicitShare = explicitSharePercent.map(share(fromPercent:))

        if dock {
            let edge = explicitEdge ?? defaultHeroEdge(for: newKind, viewport: viewport)
            let share = explicitShare ?? defaultShare(for: newKind, edge: edge, simulatorName: simulatorName)
            let preDock = remainderPreDock(in: tab, heroEdge: edge)
            return Plan(anchor: fallbackAnchor, edge: edge, wholeEdge: true, share: share, preDock: preDock)
        }

        if explicitEdge != nil || inTabAnchor != nil {
            return Plan(anchor: fallbackAnchor, edge: explicitEdge ?? .right, wholeEdge: false, share: explicitShare)
        }

        switch newKind {
        case .simulator:
            let share = explicitShare ?? defaultShare(for: .simulator, edge: .right, simulatorName: simulatorName)
            let preDock = remainderPreDock(in: tab, heroEdge: .right)
            return Plan(anchor: fallbackAnchor, edge: .right, wholeEdge: true, share: share, preDock: preDock)

        case .browser:
            let edge = defaultHeroEdge(for: .browser, viewport: viewport)
            let share = explicitShare ?? defaultShare(for: .browser, edge: edge, simulatorName: nil)
            let preDock = remainderPreDock(in: tab, heroEdge: edge)
            return Plan(anchor: fallbackAnchor, edge: edge, wholeEdge: true, share: share, preDock: preDock)

        case .editor, .diff:
            let share = explicitShare ?? defaultShare(for: newKind, edge: .right, simulatorName: nil)
            let preDock = remainderPreDock(in: tab, heroEdge: .right)
            return Plan(anchor: fallbackAnchor, edge: .right, wholeEdge: true, share: share, preDock: preDock)

        case .terminal:
            let hasHero = tab.panes.contains { isPrimaryVisual(PaneKind($0.content)) }
            if hasHero, let inTabCaller,
               let callerRect = tab.layout.rects.first(where: { $0.0 == inTabCaller })?.1 {
                if callerRect.height >= 0.75 {
                    return Plan(anchor: inTabCaller, edge: .down, wholeEdge: false, share: explicitShare ?? 0.30)
                }
                return Plan(anchor: inTabCaller, edge: .right, wholeEdge: false, share: explicitShare ?? 0.38)
            }
            return Plan(anchor: fallbackAnchor, edge: .right, wholeEdge: false, share: explicitShare ?? 0.45)

        case .agent:
            return Plan(anchor: fallbackAnchor, edge: .right, wholeEdge: false, share: explicitShare)
        }
    }

    private static func isPrimaryVisual(_ kind: PaneKind) -> Bool {
        switch kind {
        case .browser, .simulator, .editor, .diff: true
        case .terminal, .agent: false
        }
    }

    private static func defaultHeroEdge(for kind: PaneKind, viewport: Viewport?) -> Direction {
        if kind == .browser, let viewport, viewport.width > 0, viewport.width < wideBrowserThreshold {
            return .up
        }
        return .right
    }

    private static func defaultShare(for kind: PaneKind, edge: Direction, simulatorName: String?) -> Double {
        switch kind {
        case .simulator:
            let isTablet = simulatorName?.localizedCaseInsensitiveContains("ipad") == true
                || simulatorName?.localizedCaseInsensitiveContains("tablet") == true
            return isTablet ? 0.42 : 0.32
        case .browser:
            return 0.62
        case .editor, .diff:
            return 0.60
        case .terminal:
            return edge.axis == .vertical ? 0.30 : 0.42
        case .agent:
            return 0.50
        }
    }

    /// When a tab currently holds one agent and one terminal whose split axis
    /// matches `heroEdge.axis`, re-orient them perpendicular to the hero pane
    /// so neither collapses into a narrow sliver once the hero takes its edge.
    private static func remainderPreDock(in tab: Tab, heroEdge: Direction) -> Plan.PreDock? {
        guard tab.panes.count == 2,
              case .split(let axis, _, _, _) = tab.layout,
              axis == heroEdge.axis,
              let agent = tab.panes.first(where: { PaneKind($0.content) == .agent }),
              let terminal = tab.panes.first(where: { PaneKind($0.content) == .terminal })
        else { return nil }
        switch heroEdge.axis {
        case .horizontal:
            return Plan.PreDock(pane: terminal.id, anchor: agent.id, edge: .down, firstRatio: 0.70)
        case .vertical:
            return Plan.PreDock(pane: terminal.id, anchor: agent.id, edge: .right, firstRatio: 0.60)
        }
    }
}
