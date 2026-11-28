import AppKit
import Icons
import TabProtocol
import XCTest
@testable import TabApp
import TabCore

/// UI glyphs are SF Symbols; provider logos and file-type icons come from
/// @hugocxl/icons. A misspelled or missing name would silently draw nothing.
@MainActor
final class IconSourceTests: XCTestCase {
    func testEveryAppIconIsAnSFSymbol() {
        let missing = AppIcon.allCases.filter { NSImage(systemSymbolName: $0.symbolName, accessibilityDescription: nil) == nil }
        XCTAssertEqual(missing, [], "AppIcon cases without an SF Symbol")
    }

    func testEveryChromeIconIsAnSFSymbol() {
        let missing = ChromeIcon.allCases.filter { NSImage(systemSymbolName: $0.symbolName, accessibilityDescription: nil) == nil }
        XCTAssertEqual(missing, [], "ChromeIcon cases without an SF Symbol")
    }

    /// Every file-type icon draws from the library, in both the stroke set
    /// used across the app and the two-tone set of the Explorer.
    func testEveryFileTypeIconHasLibraryArtwork() {
        let icons = FileTypeIcon.icons
        for artwork in [AppIcon.Artwork.mark, .duotone] {
            let missing = icons.filter { $0.image(size: 14, artwork: artwork) == nil }.map(\.rawValue).sorted()
            XCTAssertEqual(missing, [], "File-type icons without \(artwork) artwork")
        }
    }

    func testEveryProviderLogoComesFromTheLibrary() {
        let providers = AgentProvider.knownCases + [.unknown("future-provider")]
        let missing = providers.filter {
            let mark = AgentLogo.mark($0)
            return StrokeIcon(rawValue: mark.strokeName) == nil && Icon(rawValue: mark.duotoneName) == nil
        }
        XCTAssertEqual(missing.map(\.rawValue), [], "Providers without an @hugocxl/icons logo")
    }
}
