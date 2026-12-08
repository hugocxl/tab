import Foundation

/// A 24-bit color, written `#rrggbb` in JSON and theme files.
public struct RGBColor: Hashable, Codable, Sendable, CustomStringConvertible {
    /// `0xRRGGBB`.
    public let value: UInt32

    public init(_ value: UInt32) {
        self.value = value & 0xFF_FFFF
    }

    /// Parses `#rrggbb` or `rrggbb`.
    public init?(hex: String) {
        var text = Substring(hex.trimmingCharacters(in: .whitespaces))
        if text.hasPrefix("#") { text = text.dropFirst() }
        guard text.count == 6, text.allSatisfy(\.isHexDigit), let value = UInt32(text, radix: 16) else { return nil }
        self.init(value)
    }

    /// Parses a color as Ghostty's config does: hex, or a basic color name.
    public init?(terminalValue value: String) {
        if let color = RGBColor(hex: value) {
            self = color
            return
        }
        let names: [String: UInt32] = [
            "black": 0, "white": 0xFF_FFFF, "red": 0xFF_0000, "green": 0x00_FF00, "blue": 0x00_00FF,
            "yellow": 0xFF_FF00, "magenta": 0xFF_00FF, "cyan": 0x00_FFFF, "gray": 0xBE_BEBE, "grey": 0xBE_BEBE,
        ]
        guard let named = names[value.lowercased()] else { return nil }
        self.init(named)
    }

    public var red: Double { Double((value >> 16) & 0xFF) / 255 }
    public var green: Double { Double((value >> 8) & 0xFF) / 255 }
    public var blue: Double { Double(value & 0xFF) / 255 }

    /// `#rrggbb`.
    public var hex: String { "#" + String(format: "%06x", value) }
    public var description: String { hex }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let color = RGBColor(terminalValue: text) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "expected #RRGGBB or a basic color name, not \(text)"
            )
        }
        self = color
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hex)
    }
}

/// A color that can follow the cell under it, as cursor and selection colors
/// can in Ghostty.
public enum CellColor: Hashable, Codable, Sendable, CustomStringConvertible {
    case rgb(RGBColor)
    case cellForeground
    case cellBackground

    public init?(_ value: String) {
        switch value {
        case "cell-foreground": self = .cellForeground
        case "cell-background": self = .cellBackground
        default:
            guard let color = RGBColor(terminalValue: value) else { return nil }
            self = .rgb(color)
        }
    }

    /// The color for a cell with these colors.
    public func resolve(foreground: RGBColor, background: RGBColor) -> RGBColor {
        switch self {
        case .rgb(let color): return color
        case .cellForeground: return foreground
        case .cellBackground: return background
        }
    }

    public var description: String {
        switch self {
        case .rgb(let color): return color.hex
        case .cellForeground: return "cell-foreground"
        case .cellBackground: return "cell-background"
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let color = CellColor(text) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "expected #RRGGBB, cell-foreground or cell-background, not \(text)"
            )
        }
        self = color
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// The colors of a Ghostty theme file (`key = value` lines).
public struct ColorScheme: Equatable, Sendable {
    public var background: RGBColor?
    public var foreground: RGBColor?
    public var cursorColor: CellColor?
    public var cursorText: CellColor?
    public var selectionForeground: CellColor?
    public var selectionBackground: CellColor?
    /// ANSI and 256-color palette entries by index.
    public var palette: [Int: RGBColor]

    public init(
        background: RGBColor? = nil,
        foreground: RGBColor? = nil,
        cursorColor: CellColor? = nil,
        cursorText: CellColor? = nil,
        selectionForeground: CellColor? = nil,
        selectionBackground: CellColor? = nil,
        palette: [Int: RGBColor] = [:]
    ) {
        self.background = background
        self.foreground = foreground
        self.cursorColor = cursorColor
        self.cursorText = cursorText
        self.selectionForeground = selectionForeground
        self.selectionBackground = selectionBackground
        self.palette = palette
    }

    /// Reads a theme, skipping lines and values it does not understand.
    public static func parse(_ source: String) -> ColorScheme {
        var scheme = ColorScheme()
        for line in source.split(whereSeparator: \.isNewline) {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "background": scheme.background = RGBColor(hex: value)
            case "foreground": scheme.foreground = RGBColor(hex: value)
            case "cursor-color": scheme.cursorColor = CellColor(themeValue: value)
            case "cursor-text": scheme.cursorText = CellColor(themeValue: value)
            case "selection-foreground": scheme.selectionForeground = CellColor(themeValue: value)
            case "selection-background": scheme.selectionBackground = CellColor(themeValue: value)
            case "palette":
                guard let split = value.firstIndex(of: "="),
                      let index = Int(value[..<split].trimmingCharacters(in: .whitespaces)),
                      (0...255).contains(index),
                      let color = RGBColor(hex: String(value[value.index(after: split)...]))
                else { continue }
                scheme.palette[index] = color
            default:
                continue
            }
        }
        return scheme
    }

    public func paletteColor(_ index: Int) -> RGBColor? { palette[index] }

    /// The 16 ANSI colors a theme picker shows, as far as the theme sets them.
    public var swatches: [RGBColor] { (0..<16).compactMap { palette[$0] } }
}

private extension CellColor {
    /// Theme files take only hex colors, unlike the terminal config.
    init?(themeValue value: String) {
        switch value {
        case "cell-foreground": self = .cellForeground
        case "cell-background": self = .cellBackground
        default:
            guard let color = RGBColor(hex: value) else { return nil }
            self = .rgb(color)
        }
    }
}

/// A color with transparency for the app's chrome, components from 0 to 1.
public struct ChromeColor: Equatable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public init(_ color: RGBColor, alpha: Double = 1) {
        self.init(red: color.red, green: color.green, blue: color.blue, alpha: alpha)
    }

    public func withAlpha(_ alpha: Double) -> ChromeColor {
        ChromeColor(red: red, green: green, blue: blue, alpha: alpha)
    }

    /// HSL lightness, from 0 to 1.
    public var lightness: Double { (max(red, green, blue) + min(red, green, blue)) / 2 }

    /// Relative luminance as the theme uses it to pick text on an accent.
    public var luminance: Double { 0.2126 * red + 0.7152 * green + 0.0722 * blue }

    /// The opaque color `amount` of the way from `background` to `self`.
    public func blended(over background: ChromeColor, amount: Double) -> ChromeColor {
        func mix(_ top: Double, _ bottom: Double) -> Double { top * amount + bottom * (1 - amount) }
        return ChromeColor(
            red: mix(red, background.red),
            green: mix(green, background.green),
            blue: mix(blue, background.blue)
        )
    }
}

/// The app chrome's colors, derived from a terminal theme: background, text,
/// borders, surfaces and accents all follow the chosen theme.
public struct ChromePalette: Equatable, Sendable {
    public var bg: ChromeColor
    public var fg: ChromeColor
    public var fgMuted: ChromeColor
    public var fgDim: ChromeColor
    public var surface: ChromeColor
    public var border: ChromeColor
    public var hover: ChromeColor
    public var accent: ChromeColor
    public var accentSoft: ChromeColor
    public var accentForeground: ChromeColor
    public var warning: ChromeColor
    public var danger: ChromeColor
    public var diffAdd: ChromeColor
    public var diffRemove: ChromeColor
    public var diffHunk: ChromeColor

    private static let fallbackBackground = RGBColor(0x23_27_21)
    private static let fallbackForeground = RGBColor(0xCE_D0_C6)
    private static let fallbackAccent = RGBColor(0xCD_A7_6B)

    public init(scheme: ColorScheme) {
        let background = ChromeColor(scheme.background ?? Self.fallbackBackground)
        let foreground = ChromeColor(scheme.foreground ?? Self.fallbackForeground)
        let accent = ChromeColor(scheme.paletteColor(4) ?? Self.fallbackAccent)
        let danger = ChromeColor(scheme.paletteColor(1) ?? RGBColor(0xEC_7B_79))
        bg = background
        fg = foreground
        fgMuted = foreground.withAlpha(0.65)
        fgDim = foreground.withAlpha(0.4)
        surface = foreground.withAlpha(0.08)
        border = foreground.blended(over: background, amount: 0.12)
        hover = foreground.withAlpha(0.06)
        self.accent = accent
        accentSoft = accent.withAlpha(0.1)
        accentForeground = accent.luminance > 0.6 ? ChromeColor(red: 0, green: 0, blue: 0) : ChromeColor(red: 1, green: 1, blue: 1)
        warning = ChromeColor(scheme.paletteColor(3) ?? RGBColor(0xE3_D1_70))
        self.danger = danger
        diffAdd = ChromeColor(scheme.paletteColor(2) ?? RGBColor(0x9A_BE_87))
        diffRemove = danger
        diffHunk = scheme.paletteColor(6).map { ChromeColor($0) } ?? accent
    }

    /// Whether the background is light, so dark-on-light assets apply.
    public var isLight: Bool { bg.lightness >= 0.5 }

    /// The muted text color, as an alias the views name for secondary text.
    public var muted: ChromeColor { fgMuted }

    /// A surface drawn opaque over the background, for raised cards.
    public var raised: ChromeColor { surface.blended(over: bg, amount: surface.alpha) }

    /// The tokens the app chrome draws with, derived from this palette.
    public var tokens: ChromeTokens { ChromeTokens(self) }
}

/// The colors both apps draw their chrome with, derived from a `ChromePalette`
/// the same way on the Mac and on iPhone and iPad. Glass and transparency
/// settings are the apps' own and apply on top.
public struct ChromeTokens: Equatable, Sendable {
    public let palette: ChromePalette

    public init(_ palette: ChromePalette) {
        self.palette = palette
    }

    /// Whether the theme is light: its background is lighter than its text.
    /// Light themes darken the window behind lighter pane cards; dark ones
    /// lighten the cards instead.
    public var isLight: Bool { palette.bg.lightness > palette.fg.lightness }

    public var bg: ChromeColor { palette.bg }
    public var fg: ChromeColor { palette.fg }
    /// Secondary text: 65% foreground.
    public var fgMuted: ChromeColor { palette.fgMuted }
    /// Tertiary text and placeholders: 40% foreground.
    public var fgDim: ChromeColor { palette.fgDim }
    /// Pills, chips and selected cards: 8% foreground.
    public var surface: ChromeColor { palette.surface }
    public var border: ChromeColor { palette.border }
    /// Controls under the pointer: 6% foreground.
    public var hover: ChromeColor { palette.hover }
    /// The theme's blue (ANSI 4).
    public var accent: ChromeColor { palette.accent }
    public var accentSoft: ChromeColor { palette.accentSoft }
    /// Text on the accent: black or white by the accent's luminance.
    public var accentForeground: ChromeColor { palette.accentForeground }
    /// The theme's yellow (ANSI 3).
    public var warning: ChromeColor { palette.warning }
    /// The theme's red (ANSI 1).
    public var danger: ChromeColor { palette.danger }
    /// Something finished well: the theme's green (ANSI 2).
    public var success: ChromeColor { palette.diffAdd }
    public var diffAdd: ChromeColor { palette.diffAdd }
    public var diffRemove: ChromeColor { palette.diffRemove }
    public var diffHunk: ChromeColor { palette.diffHunk }

    /// The foreground at `alpha`.
    public func fg(alpha: Double) -> ChromeColor { palette.fg.withAlpha(alpha) }

    /// 2.5% foreground over the background (about `#161616` in the default theme).
    public var tint: ChromeColor { palette.fg.blended(over: palette.bg, amount: 0.025) }
    /// Pane cards: lighter than the window in dark themes, and the theme's own
    /// background in light ones, where the window darkens instead.
    public var card: ChromeColor { isLight ? palette.bg : tint }
    /// The window background behind the pane cards, shared by the sidebar.
    public var chrome: ChromeColor { isLight ? tint : palette.bg }
    /// Card borders: 95% border over the background (about `#282827`).
    public var cardBorder: ChromeColor { palette.border.blended(over: palette.bg, amount: 0.95) }
    /// Raised surfaces such as settings sidebars and popovers.
    public var raised: ChromeColor { palette.raised }
    /// Surfaces floating over the window, such as the command palette: a
    /// faint tint of the background in light themes, raised in dark ones.
    public var floating: ChromeColor { isLight ? tint : palette.raised }
    /// The selected sidebar card's fill.
    public var sidebarSelection: ChromeColor { palette.surface }
    /// The fill of rows in an inset settings card.
    public var rowFill: ChromeColor { fg(alpha: 0.065) }
    /// The edge of an inset settings card.
    public var rowBorder: ChromeColor { fg(alpha: 0.06) }
    /// Lines between rows of an inset card.
    public var separator: ChromeColor { fg(alpha: 0.10) }
    /// A selected list or sidebar row.
    public var selection: ChromeColor { fg(alpha: 0.10) }
    /// The off track of a switch and a selected segment.
    public var control: ChromeColor { fg(alpha: 0.18) }
    /// Button fill.
    public var button: ChromeColor { fg(alpha: 0.16) }

    /// `hue` as an icon color for this theme's brightness.
    public func icon(_ hue: IconHue) -> RGBColor { hue.color(light: isLight) }
}

/// A theme by name with its colors.
public struct ThemeEntry: Equatable, Sendable {
    public let name: String
    public let scheme: ColorScheme

    public init(name: String, scheme: ColorScheme) {
        self.name = name
        self.scheme = scheme
    }
}

/// The bundled Ghostty themes plus the custom ones in the profile's
/// `themes/` folder, which replace bundled themes of the same name.
public struct ThemeCatalog: Sendable {
    public static let defaultDark = "Tab"
    public static let defaultLight = "Tab Light"

    /// Sorted with Tab's own themes first, then by name.
    public let entries: [ThemeEntry]
    /// Problems with custom themes, to show in Settings.
    public let errors: [String]

    public init(entries: [ThemeEntry], errors: [String] = []) {
        self.entries = entries
        self.errors = errors
    }

    /// Reads the bundled themes and those in `customDirectory`. Reads every
    /// file, so call it off the main thread.
    public static func load(customDirectory: URL?, includeBundled: Bool = true) -> ThemeCatalog {
        var schemes: [String: ColorScheme] = [:]
        var errors: [String] = []
        if includeBundled, let bundled = bundledDirectory {
            for (name, source) in readFiles(in: bundled, errors: &errors) {
                schemes[name] = ColorScheme.parse(source)
            }
        }
        if let customDirectory {
            try? FileManager.default.createDirectory(at: customDirectory, withIntermediateDirectories: true)
            for (file, source) in readFiles(in: customDirectory, errors: &errors) {
                let scheme = ColorScheme.parse(source)
                guard scheme.background != nil, scheme.foreground != nil else {
                    errors.append("Theme \(file) needs valid background and foreground colors")
                    continue
                }
                schemes[themeName(file)] = scheme
            }
        }
        let entries = schemes.map { ThemeEntry(name: $0.key, scheme: $0.value) }.sorted { left, right in
            let leftOwn = left.name == defaultDark || left.name == defaultLight
            let rightOwn = right.name == defaultDark || right.name == defaultLight
            if leftOwn != rightOwn { return leftOwn }
            let leftKey = left.name.lowercased()
            let rightKey = right.name.lowercased()
            if leftKey != rightKey { return leftKey < rightKey }
            return left.name < right.name
        }
        return ThemeCatalog(entries: entries, errors: errors)
    }

    /// Reads only the themes named in `names` (and Tab's own, the fallback),
    /// so the first window can draw in the chosen theme before the whole
    /// catalog loads. Custom themes replace bundled ones of the same name.
    public static func load(customDirectory: URL?, only names: [String]) -> ThemeCatalog {
        var wanted = Set(names.map(themeName))
        wanted.formUnion([defaultDark, defaultLight])
        var schemes: [String: ColorScheme] = [:]
        for name in wanted {
            if let url = bundledDirectory?.appendingPathComponent(name),
               let source = try? String(contentsOf: url, encoding: .utf8) {
                schemes[name] = ColorScheme.parse(source)
            }
            guard let customDirectory else { continue }
            for file in [name, name + ".conf", name + ".theme"] {
                guard let source = try? String(contentsOf: customDirectory.appendingPathComponent(file), encoding: .utf8) else { continue }
                let scheme = ColorScheme.parse(source)
                if scheme.background != nil, scheme.foreground != nil { schemes[name] = scheme }
            }
        }
        return ThemeCatalog(entries: schemes.map { ThemeEntry(name: $0.key, scheme: $0.value) })
    }

    /// The folder of bundled themes.
    public static var bundledDirectory: URL? {
        Bundle.module.resourceURL?.appendingPathComponent("Themes", isDirectory: true)
    }

    private static func readFiles(in directory: URL, errors: inout [String]) -> [(String, String)] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        } catch {
            errors.append("Could not load themes from \(directory.path): \(error.localizedDescription)")
            return []
        }
        var files: [(String, String)] = []
        for name in names where !name.hasPrefix(".") {
            let url = directory.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                continue
            }
            do {
                files.append((name, try String(contentsOf: url, encoding: .utf8)))
            } catch {
                errors.append("Could not read theme \(name): \(error.localizedDescription)")
            }
        }
        return files
    }

    /// A theme by name, or by its file name such as `Dracula.conf`.
    public func find(_ name: String) -> ThemeEntry? {
        for candidate in [name, Self.themeName(name)] {
            if let entry = entries.first(where: { $0.name == candidate }) { return entry }
        }
        return nil
    }

    /// The theme for the light or dark appearance, falling back to Tab's own.
    public func selected(darkTheme: String, lightTheme: String, dark: Bool) -> ThemeEntry? {
        find(dark ? darkTheme : lightTheme) ?? find(dark ? Self.defaultDark : Self.defaultLight)
    }

    /// The colors and chrome palette for the appearance.
    public func resolve(darkTheme: String, lightTheme: String, dark: Bool) -> (ColorScheme, ChromePalette) {
        let scheme = selected(darkTheme: darkTheme, lightTheme: lightTheme, dark: dark)?.scheme ?? ColorScheme()
        return (scheme, ChromePalette(scheme: scheme))
    }

    static func themeName(_ file: String) -> String {
        for suffix in [".conf", ".theme"] where file.hasSuffix(suffix) {
            return String(file.dropLast(suffix.count))
        }
        return file
    }
}
