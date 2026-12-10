import AppKit

/// Chromium's positive CSS layout values are stored in 1/64-pixel units.
/// Preserve those fractions between native sections instead of rounding each block.
enum AgentMarkdownLayout {
    static func units(_ value: CGFloat) -> CGFloat { floor(value * 64) / 64 }
    static let blockGap = units(10.4)
    static let compactListGap = units(5.6)
    /// The line height of conversation text, before `AgentTextScale`: the composer's, so a
    /// draft reads as it will once sent. Tests whose browser oracle was measured with the
    /// older, airier line set `oracleLineHeight` for their duration.
    nonisolated(unsafe) static var bodyLineHeight: CGFloat = composerLineHeight
    /// The natural line height of the composer's 14-point text.
    static let composerLineHeight = ceil(NSLayoutManager().defaultLineHeight(for: AppFont.system(14)))
    /// The line height the browser oracles in the tests were measured with.
    static let oracleLineHeight: CGFloat = 22.75
}
