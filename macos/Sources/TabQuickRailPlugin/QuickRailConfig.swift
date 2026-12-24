import Foundation
import TabCore

/// Quick Rail's saved configuration in `settings.json`.
public struct QuickRailConfig: Codable, Equatable, Sendable {
    /// The screen edge the rail sits on.
    public enum Edge: String, Codable, CaseIterable, Sendable {
        case right
        case left
    }

    public var edge: Edge
    /// Whether idle tabs show on the rail too, not only those busy or waiting.
    public var showsIdle: Bool
    /// Opens or closes the list of tabs from any other app.
    public var listShortcut: KeyChord?
    /// Takes a screenshot to send to an agent from any app.
    public var captureShortcut: KeyChord?

    public static let defaultListShortcut = try? KeyChord("ctrl-alt-a")
    public static let defaultCaptureShortcut = try? KeyChord("ctrl-alt-s")

    public init(
        edge: Edge = .right,
        showsIdle: Bool = true,
        listShortcut: KeyChord? = QuickRailConfig.defaultListShortcut,
        captureShortcut: KeyChord? = QuickRailConfig.defaultCaptureShortcut
    ) {
        self.edge = edge
        self.showsIdle = showsIdle
        self.listShortcut = listShortcut
        self.captureShortcut = captureShortcut
    }

    private enum CodingKeys: String, CodingKey {
        case edge, showsIdle, listShortcut, captureShortcut
    }

    /// Missing keys and unknown choices fall back to the defaults, so newer or
    /// hand-edited files still load. A shortcut saved as `null` stays off.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = QuickRailConfig()
        edge = (try? container.decodeIfPresent(Edge.self, forKey: .edge)) ?? defaults.edge
        showsIdle = (try? container.decodeIfPresent(Bool.self, forKey: .showsIdle)) ?? defaults.showsIdle
        listShortcut = container.contains(.listShortcut)
            ? (try? container.decodeIfPresent(KeyChord.self, forKey: .listShortcut)) ?? nil : defaults.listShortcut
        captureShortcut = container.contains(.captureShortcut)
            ? (try? container.decodeIfPresent(KeyChord.self, forKey: .captureShortcut)) ?? nil : defaults.captureShortcut
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(edge, forKey: .edge)
        try container.encode(showsIdle, forKey: .showsIdle)
        try container.encode(listShortcut, forKey: .listShortcut)
        try container.encode(captureShortcut, forKey: .captureShortcut)
    }

    /// The saved configuration in `settings`, or the defaults.
    public static func current(in settings: Settings) -> QuickRailConfig {
        settings.plugins.decodeConfig(QuickRailConfig.self, for: .quickRail) ?? QuickRailConfig()
    }
}
