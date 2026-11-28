import TabProtocol
import XCTest
@testable import TabCommon

/// The icon rules both apps draw by: a regression here changes what the Mac
/// sidebar and the iPhone tab list show for the same pane or file.
final class IconTests: XCTestCase {
    func testFileResolutionExamples() {
        let cases: [(String, String)] = [
            ("main.swift", "swift"),
            ("src/Widget.test.tsx", "react"),
            ("types/window.d.ts", "typescript"),
            (".gitignore", "git"),
            ("Dockerfile", "docker"),
            ("AGENTS.md", "agents"),
            ("package.json", "npm"),
            ("PNPM-LOCK.YAML", "pnpm"),
            ("run.ps1", "powershell"),
            ("unknown.xyz", "file"),
            ("notes.txt", "file-text"),
            ("schema.xml", "xml"),
            ("value.toml", "toml"),
            ("report.csv", "file-table"),
        ]
        for (path, expected) in cases { XCTAssertEqual(FileTypeIcon.name(for: path), expected, path) }
        XCTAssertEqual(FileTypeIcon.syntheticFileName(language: "TYPESCRIPT"), "file.ts")
        XCTAssertEqual(FileTypeIcon.syntheticFileName(language: "dockerfile"), "Dockerfile")
        XCTAssertTrue(FileTypeIcon.hasSpecificIcon(for: FileTypeIcon.syntheticFileName(language: "plaintext")))
        XCTAssertFalse(FileTypeIcon.hasSpecificIcon(for: FileTypeIcon.syntheticFileName(language: "unknown")))
    }

    func testMimeFallbackOnlyReplacesUnknownFilenameIcons() {
        XCTAssertEqual(FileTypeIcon.name(for: "download", mimeType: "application/pdf"), "pdf")
        XCTAssertEqual(FileTypeIcon.name(for: "unknown.xyz", mimeType: "image/png"), "image")
        XCTAssertEqual(FileTypeIcon.name(for: "main.swift", mimeType: "application/pdf"), "swift")
        XCTAssertEqual(FileTypeIcon.name(for: "download", mimeType: "APPLICATION/PDF"), "file")
        XCTAssertEqual(FileTypeIcon.name(for: "download", mimeType: "text/javascript; charset=utf-8"), "file")
    }

    func testExactNamesOverridesAndLongestSuffixes() {
        let cases: [(String, AppIcon, IconHue)] = [
            (".prettierrc.toml", .prettier, .teal),
            ("package.json", .npm, .red),
            ("tsconfig.json", .typescript, .blue),
            ("PNPM-LOCK.YAML", .pnpm, .orange),
            ("types/window.d.ts", .typescript, .blue),
            ("src/Widget.test.ts", .typescript, .blue),
            ("src/Widget.test.tsx", .react, .cyan),
            ("content.mdx.tsx", .markdown, .gray),
            ("archive.env.local", .fileText, .gray),
            ("run.ps1", .powershell, .blue),
            ("implementation.mm", .objc, .vermilion),
            ("report.xlsx", .fileTable, .gray),
            ("document.rtf", .fileText, .gray),
        ]
        for (path, icon, hue) in cases {
            let resolved = FileTypeIcon.resolve(path)
            XCTAssertEqual(resolved.icon, icon, path)
            XCTAssertEqual(resolved.hue, hue, path)
        }
        XCTAssertEqual(FileTypeIcon.folder().icon, .folder)
        XCTAssertEqual(FileTypeIcon.folder(expanded: true).icon, .folderOpen)
    }

    func testEveryFileRuleIconHasASignatureHueAndLanguagesRoundTrip() {
        for icon in FileTypeIcon.icons {
            XCTAssertNotNil(icon.signatureHue, icon.rawValue)
        }
        for (language, icon) in FileTypeIcon.languages {
            XCTAssertEqual(FileTypeIcon.resolve(FileTypeIcon.syntheticFileName(language: language)).icon, icon, language)
        }
    }

    func testEveryProviderHasItsOwnSignatureMark() {
        for provider in AgentProvider.knownCases + [.unknown("future-provider")] {
            XCTAssertNotNil(provider.mark.signatureHue, provider.rawValue)
        }
        XCTAssertEqual(AgentProvider.gemini.mark, .brain)
        XCTAssertEqual(AgentProvider.unknown("future-provider").mark, .brain)
        // Each built-in chat kind other than Gemini shows its own logo, never another provider's.
        let marks = AgentChatProvider.builtIn.filter { $0 != .gemini }.map(\.mark)
        XCTAssertEqual(Set(marks).count, marks.count)
        XCTAssertEqual(AgentChatProvider.claude.mark, .claude)
        XCTAssertEqual(AgentChatProvider.openCode.mark, .opencode)
        XCTAssertEqual(AgentChatProvider.acp.mark, .brain)
    }

    func testCommandAndPaneKindMarks() {
        for icon in TerminalCommandIcon.icons {
            XCTAssertEqual(AppIcon(rawValue: icon.rawValue), icon)
        }
        XCTAssertEqual(PaneKind(.agent(session: SessionId(), provider: .codex)).glyph, .codeBlock)
        XCTAssertEqual(PaneKind.terminal.glyph, .bash)
        XCTAssertEqual(PaneKind.simulator.symbol, .phone)
    }

    func testUIGlyphsAreOutlinesWithoutAHue() {
        XCTAssertEqual(AppIcon.allCases.filter { "\($0)".hasSuffix("Fill") }, [], "Icons are outlines; name them without Fill")
        for icon in [AppIcon.chevronDown, .close, .copy, .wrench, .globe, .terminal, .circle, .gitBranch] {
            XCTAssertNil(icon.signatureHue, icon.rawValue)
        }
        XCTAssertEqual(AppIcon.terminal.symbolName, "apple.terminal")
        XCTAssertEqual(AppIcon.cpu.duotoneName, "cpu")
        XCTAssertEqual(AppIcon.cpu.strokeName, "microchip")
    }

    func testIconHuesForLightAndDarkThemes() {
        XCTAssertEqual(IconHue.gray.hex(light: true), "#6c6c71")
        XCTAssertEqual(IconHue.gray.hex(light: false), "#adadb1")
        XCTAssertEqual(IconHue.orange.color(light: false), RGBColor(0xffa359))
    }
}
