import XCTest
import TabProtocol
@testable import TabCommon

final class ThemeTests: XCTestCase {
    func testThemeFilesParseColorsAndSkipWhatTheyDoNotUnderstand() {
        let scheme = ColorScheme.parse("""
        # a comment
        palette = 0=#262427
        palette = 15 = #FCFCFA
        palette = 300=#ffffff
        palette = 2=nonsense
        background = #111111
        foreground=d5cec7
        cursor-color = cell-foreground
        cursor-text = #000000
        selection-background = red
        unknown-key = 1
        """)
        XCTAssertEqual(scheme.palette, [0: RGBColor(0x262427), 15: RGBColor(0xFCFCFA)])
        XCTAssertEqual(scheme.background, RGBColor(0x111111))
        XCTAssertEqual(scheme.foreground, RGBColor(0xD5CEC7))
        XCTAssertEqual(scheme.cursorColor, .cellForeground)
        XCTAssertEqual(scheme.cursorText, .rgb(RGBColor(0)))
        XCTAssertNil(scheme.selectionBackground, "theme files take hex colors only")
    }

    func testTheBundledCatalogStartsWithTabsOwnThemes() throws {
        let catalog = ThemeCatalog.load(customDirectory: nil)
        XCTAssertGreaterThan(catalog.entries.count, 400)
        XCTAssertEqual(catalog.entries.prefix(2).map(\.name), ["Tab", "Tab Light"])
        XCTAssertTrue(catalog.errors.isEmpty, "\(catalog.errors)")
        let tab = try XCTUnwrap(catalog.find("Tab"))
        XCTAssertEqual(tab.scheme.background, RGBColor(0x232721))
        XCTAssertEqual(tab.scheme.foreground, RGBColor(0xCED0C6))
        XCTAssertEqual(tab.scheme.swatches.count, 16)
        let rest = catalog.entries.dropFirst(2).map { $0.name.lowercased() }
        XCTAssertEqual(rest, rest.sorted())
    }

    func testCustomThemesReplaceBundledOnesAndInvalidOnesAreReported() throws {
        let directory = try TemporaryDirectory()
        try directory.write("Dracula.conf", "background = #000000\nforeground = #ffffff\npalette = 4=#0000ff\n")
        try directory.write("Broken", "background = #000000\n")
        try directory.write(".hidden", "background = nonsense")
        let catalog = ThemeCatalog.load(customDirectory: directory.url)
        XCTAssertEqual(catalog.find("Dracula")?.scheme.background, RGBColor(0))
        XCTAssertEqual(catalog.find("Dracula.conf")?.name, "Dracula")
        XCTAssertEqual(catalog.errors, ["Theme Broken needs valid background and foreground colors"])
        XCTAssertEqual(catalog.selected(darkTheme: "Dracula", lightTheme: "Missing", dark: true)?.name, "Dracula")
        XCTAssertEqual(catalog.selected(darkTheme: "Dracula", lightTheme: "Missing", dark: false)?.name, "Tab Light")
    }

    func testLoadingOnlyTheChosenThemesResolvesLikeTheWholeCatalog() throws {
        let directory = try TemporaryDirectory()
        try directory.write("Dracula.conf", "background = #000000\nforeground = #ffffff\n")
        let full = ThemeCatalog.load(customDirectory: directory.url)
        let chosen = ThemeCatalog.load(customDirectory: directory.url, only: ["Dracula", "iTerm2 Solarized Light"])
        XCTAssertEqual(Set(chosen.entries.map(\.name)), ["Dracula", "iTerm2 Solarized Light", "Tab", "Tab Light"])
        for (dark, light) in [("Dracula", "iTerm2 Solarized Light"), ("Missing", "Missing")] {
            for isDark in [true, false] {
                XCTAssertEqual(
                    chosen.resolve(darkTheme: dark, lightTheme: light, dark: isDark).1,
                    full.resolve(darkTheme: dark, lightTheme: light, dark: isDark).1
                )
            }
        }
    }

    func testTheChromePaletteFollowsTheTheme() {
        let dark = ChromePalette(scheme: ColorScheme.parse("background = #111111\nforeground = #d5cec7\npalette = 4=#C370D3\npalette = 1=#EC4899\n"))
        XCTAssertFalse(dark.isLight)
        XCTAssertEqual(dark.bg, ChromeColor(RGBColor(0x111111)))
        XCTAssertEqual(dark.fgMuted.alpha, 0.65)
        XCTAssertEqual(dark.border.alpha, 1)
        XCTAssertEqual(dark.border.red, 0.12 * RGBColor(0xD5CEC7).red + 0.88 * RGBColor(0x111111).red, accuracy: 1e-9)
        XCTAssertEqual(dark.accent, ChromeColor(RGBColor(0xC370D3)))
        XCTAssertEqual(dark.accentForeground, ChromeColor(red: 1, green: 1, blue: 1))
        XCTAssertEqual(dark.diffRemove, dark.danger)
        XCTAssertEqual(dark.diffHunk, dark.accent, "no palette 6 falls back to the accent")
        let light = ChromePalette(scheme: ColorScheme.parse("background = #f0f0f5\nforeground = #1e1e2e\npalette = 4=#ffff00\n"))
        XCTAssertTrue(light.isLight)
        XCTAssertEqual(light.accentForeground, ChromeColor(red: 0, green: 0, blue: 0))
        XCTAssertEqual(ChromePalette(scheme: ColorScheme()).bg, ChromeColor(RGBColor(0x232721)))
    }

    func testColorsCodeAsHexStrings() throws {
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(RGBColor(0xABCDEF)), as: UTF8.self), ##""#abcdef""##)
        XCTAssertEqual(try JSONDecoder().decode(RGBColor.self, from: Data(#""grey""#.utf8)), RGBColor(0xBEBEBE))
        XCTAssertThrowsError(try JSONDecoder().decode(RGBColor.self, from: Data(##""#12345""##.utf8)))
        XCTAssertEqual(try roundTrip([CellColor.cellBackground, .rgb(RGBColor(1))]), [.cellBackground, .rgb(RGBColor(1))])
    }

    /// Both apps derive their chrome from these tokens, so a change here shows on both.
    func testChromeTokensDeriveCardsAndChromeFromTheTheme() {
        let dark = ChromePalette(scheme: ColorScheme()).tokens
        XCTAssertFalse(dark.isLight)
        // 2.5% of #ced0c6 over #232721 is #272b25.
        func hex(_ color: ChromeColor) -> UInt32 {
            [color.red, color.green, color.blue].reduce(0) { $0 << 8 | UInt32(($1 * 255).rounded()) }
        }
        // Panes draw the theme's background, darker than the window and sidebars around them.
        XCTAssertEqual(hex(dark.chrome), 0x272B25)
        XCTAssertEqual(dark.card, dark.bg)
        XCTAssertLessThan(dark.card.lightness, dark.chrome.lightness)
        XCTAssertEqual(dark.success, dark.diffAdd)
        XCTAssertEqual(dark.separator, dark.fg.withAlpha(0.10))
        XCTAssertEqual(dark.selection, dark.fg.withAlpha(0.10))
        XCTAssertEqual(dark.icon(.gray), RGBColor(0xadadb1))

        let light = ChromePalette(scheme: ColorScheme(background: RGBColor(0xFAFAFA), foreground: RGBColor(0x222222))).tokens
        XCTAssertTrue(light.isLight)
        XCTAssertEqual(light.card, light.bg)
        // Cards must stand above the sidebar and window, not sink below them.
        XCTAssertLessThan(light.chrome.lightness, light.card.lightness)
        XCTAssertEqual(light.icon(.gray), RGBColor(0x6c6c71))
    }
}
