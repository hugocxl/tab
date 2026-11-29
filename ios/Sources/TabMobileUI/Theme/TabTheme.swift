import Synchronization
import TabCommon
import UIKit

extension UIColor {
    /// The color in sRGB.
    public convenience init(_ color: ChromeColor) {
        self.init(red: color.red, green: color.green, blue: color.blue, alpha: color.alpha)
    }

    /// The color in sRGB, opaque.
    public convenience init(_ color: RGBColor) {
        self.init(red: color.red, green: color.green, blue: color.blue, alpha: 1)
    }
}

/// The app's chrome colors, as the Mac's `AppTheme` derives them: the shared
/// `ChromeTokens` of the terminal theme chosen for light or dark appearance.
/// Every color is dynamic: it follows the window's light or dark style and the
/// chosen themes, which `apply(darkTheme:lightTheme:to:)` puts in the window's traits.
public enum TabTheme {
    /// The terminal themes chosen for each appearance, carried as a trait.
    public struct Themes: Hashable, Sendable {
        public var dark: String
        public var light: String

        public init(dark: String = ThemeCatalog.defaultDark, light: String = ThemeCatalog.defaultLight) {
            self.dark = dark
            self.light = light
        }
    }

    /// The trait that carries the chosen `Themes` down the view hierarchy, so
    /// dynamic colors redraw when a theme changes as they do for dark mode.
    public struct ThemesTrait: UITraitDefinition {
        public static let defaultValue = Themes()
        public static let affectsColorAppearance = true
        public static let name = "TabThemes"
    }

    /// Puts `darkTheme` and `lightTheme` in `view`'s traits (typically the
    /// window) and tints it with the theme's accent.
    @MainActor
    public static func apply(darkTheme: String, lightTheme: String, to view: UIView) {
        let themes = Themes(dark: darkTheme, light: lightTheme)
        if !view.traitOverrides.contains(ThemesTrait.self) || view.traitOverrides[ThemesTrait.self] != themes {
            view.traitOverrides[ThemesTrait.self] = themes
        }
        if view.tintColor !== accent { view.tintColor = accent }
    }

    /// The tokens for `traits`: its themes and its light or dark style.
    public static func tokens(for traits: UITraitCollection) -> ChromeTokens {
        tokens(themes: traits[ThemesTrait.self], dark: traits.userInterfaceStyle == .dark)
    }

    /// The tokens of the theme `themes` chooses for the dark or light appearance.
    public static func tokens(themes: Themes, dark: Bool) -> ChromeTokens {
        let name = dark ? themes.dark : themes.light
        if let cached = cache.withLock({ $0[name] }) { return cached }
        let fallback = dark ? ThemeCatalog.defaultDark : ThemeCatalog.defaultLight
        let scheme = scheme(named: name) ?? scheme(named: fallback) ?? ColorScheme()
        let tokens = ChromePalette(scheme: scheme).tokens
        cache.withLock { $0[name] = tokens }
        return tokens
    }

    /// A bundled theme's colors by name.
    public static func scheme(named name: String) -> ColorScheme? {
        guard let directory = ThemeCatalog.bundledDirectory,
              let source = try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8) else {
            return nil
        }
        return ColorScheme.parse(source)
    }

    private static let cache = Mutex<[String: ChromeTokens]>([:])

    /// A dynamic color picking `token` from the tokens of the traits it draws with.
    public static func color(_ token: @escaping @Sendable (ChromeTokens) -> ChromeColor) -> UIColor {
        UIColor { traits in UIColor(token(tokens(for: traits))) }
    }

    // MARK: Tokens

    /// The theme's own background, behind terminals.
    public static let bg = color(\.bg)
    public static let fg = color(\.fg)
    /// Secondary text.
    public static let fgMuted = color(\.fgMuted)
    /// Tertiary text, placeholders and idle status glyphs.
    public static let fgDim = color(\.fgDim)
    /// Pills and chips at rest.
    public static let surface = color(\.surface)
    /// Controls under the pointer or pressed.
    public static let hover = color(\.hover)
    public static let border = color(\.border)
    public static let accent = color(\.accent)
    public static let accentSoft = color(\.accentSoft)
    /// Text on the accent.
    public static let accentForeground = color(\.accentForeground)
    public static let success = color(\.success)
    public static let warning = color(\.warning)
    public static let danger = color(\.danger)
    public static let diffAdd = color(\.diffAdd)
    public static let diffRemove = color(\.diffRemove)
    /// Pane cards.
    public static let card = color(\.card)
    /// The window background behind the pane cards, shared by the sidebar.
    public static let chrome = color(\.chrome)
    public static let cardBorder = color(\.cardBorder)
    /// Raised surfaces such as popovers.
    public static let raised = color(\.raised)
    /// Surfaces floating over the window, such as a palette.
    public static let floating = color(\.floating)
    /// Lines between rows.
    public static let separator = color(\.separator)
    /// A selected list or sidebar row.
    public static let selection = color(\.selection)
    /// The selected sidebar card's fill.
    public static let sidebarSelection = color(\.sidebarSelection)
    /// Button fill.
    public static let button = color(\.button)

    /// The foreground at `alpha`.
    public static func fg(alpha: Double) -> UIColor { color { $0.fg(alpha: alpha) } }
}

extension IconHue {
    /// The hue as Tab's themes draw icons: shade 600 on light themes, 400 on
    /// dark ones, with gray at 800 on light.
    public var uiColor: UIColor {
        UIColor { traits in UIColor(color(light: TabTheme.tokens(for: traits).isLight)) }
    }
}
