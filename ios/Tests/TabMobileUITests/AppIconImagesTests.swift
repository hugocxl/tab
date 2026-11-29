import Icons
import TabCommon
import TabProtocol
import UIKit
import XCTest
@testable import TabMobileUI

/// UI glyphs are SF Symbols; provider logos and file-type icons come from
/// @hugocxl/icons. A misspelled or missing name would silently draw nothing.
@MainActor
final class AppIconImagesTests: XCTestCase {
    func testEveryAppIconAndChromeIconIsAnSFSymbol() {
        XCTAssertEqual(AppIcon.allCases.filter { UIImage(systemName: $0.symbolName) == nil }, [], "AppIcon cases without an SF Symbol")
        XCTAssertEqual(ChromeIcon.allCases.filter { UIImage(systemName: $0.symbolName) == nil }, [], "ChromeIcon cases without an SF Symbol")
    }

    func testEveryProviderLogoComesFromTheLibrary() {
        let providers = AgentProvider.knownCases + [.unknown("future-provider")]
        let missing = providers.filter { $0.mark.template(.mark) == nil }
        XCTAssertEqual(missing.map(\.rawValue), [], "Providers without an @hugocxl/icons logo")
        for provider in AgentChatProvider.allCases {
            XCTAssertNotNil(AgentLogo.image(provider, side: 20), provider.rawValue)
        }
        var config = AgentProviderConfig.builtIn(.claude)
        config.accentColor = "#ff0000"
        XCTAssertNotNil(AgentLogo.image(config, side: 20))
    }

    /// Every file-type icon draws from the library, in both the stroke set
    /// used across the app and the two-tone set of an Explorer.
    func testEveryFileTypeIconHasLibraryArtwork() {
        for artwork in [AppIcon.Artwork.mark, .duotone] {
            let missing = FileTypeIcon.icons.filter { $0.template(artwork) == nil }.map(\.rawValue).sorted()
            XCTAssertEqual(missing, [], "File-type icons without \(artwork) artwork")
        }
        XCTAssertNotNil(FileIcon.image(for: "Sources/main.swift"))
        XCTAssertNotNil(FileIcon.image(for: "Sources", isDirectory: true))
    }

    func testImagesAreSquareAndOnlySignatureMarksKeepTheirColor() throws {
        let glyph = try XCTUnwrap(AppIcon.gitBranch.image(side: 18))
        XCTAssertEqual(glyph.size, CGSize(width: 18, height: 18))
        XCTAssertEqual(glyph.renderingMode, .alwaysTemplate)
        let mark = try XCTUnwrap(AppIcon.claude.image(side: 18, artwork: .mark))
        XCTAssertEqual(mark.size, CGSize(width: 18, height: 18))
        XCTAssertNotEqual(mark.renderingMode, .alwaysTemplate)
    }

    func testThemeTokensFollowTheChosenThemes() {
        let dark = UITraitCollection { traits in
            traits.userInterfaceStyle = .dark
            traits[TabTheme.ThemesTrait.self] = TabTheme.Themes()
        }
        let tokens = TabTheme.tokens(for: dark)
        XCTAssertFalse(tokens.isLight)
        XCTAssertEqual(TabTheme.accent.resolvedColor(with: dark), UIColor(tokens.accent))
        XCTAssertTrue(TabTheme.tokens(themes: TabTheme.Themes(), dark: false).isLight)
    }

    func testApplyThemeToFreshViewSetsTraitOverride() {
        let view = UIView()
        TabTheme.apply(darkTheme: "Tab", lightTheme: "Tab Light", to: view)
        XCTAssertEqual(view.traitOverrides[TabTheme.ThemesTrait.self], TabTheme.Themes(dark: "Tab", light: "Tab Light"))
        TabTheme.apply(darkTheme: "Tab", lightTheme: "Tab Light", to: view)
        TabTheme.apply(darkTheme: "Dracula", lightTheme: "Tab Light", to: view)
        XCTAssertEqual(view.traitOverrides[TabTheme.ThemesTrait.self], TabTheme.Themes(dark: "Dracula", light: "Tab Light"))
    }
}
