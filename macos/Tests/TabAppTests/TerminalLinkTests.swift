import XCTest
import TabProtocol
@testable import TabCore
@testable import TabApp

final class TerminalLinkTests: XCTestCase {
    func testDetectionTrimsPunctuationAndKeepsBalancedBrackets() throws {
        for (text, expected) in [
            ("https://example.com/a?b=1.", "https://example.com/a?b=1"),
            ("(https://example.com/a_(b)).", "https://example.com/a_(b)"),
            ("'https://example.com',", "https://example.com"),
            ("url=https://example.com/a,", "https://example.com/a"),
            ("/etc/hosts", "/etc/hosts"),
            ("src/main.rs:12:3", "src/main.rs:12:3"),
            ("\"/tmp/my file.rs\"", "/tmp/my file.rs"),
        ] {
            let start = try XCTUnwrap(text.range(of: expected)).lowerBound
            let offset = text.distance(from: text.startIndex, to: start)
            let candidate = try XCTUnwrap(TerminalLinkDetector.detect(
                runs: [TerminalFixtures.run(text)], row: -1, column: UInt16(offset + 2)), text)
            XCTAssertEqual(candidate.text, expected, text)
            XCTAssertEqual(candidate.columns, UInt16(offset)..<UInt16(offset + expected.count), text)
            XCTAssertEqual(candidate.row, -1)
        }
    }

    func testDetectionUsesServerCellWidthsAndPrefersHyperlinks() throws {
        let runs = [TerminalFixtures.run("界", width: 2), TerminalFixtures.run("e\u{301}", width: 1),
                    TerminalFixtures.run(" https://example.com")]
        XCTAssertEqual(TerminalLinkDetector.detect(runs: runs, row: 0, column: 5)?.columns, 4..<23)
        let osc = [LinkSpan(start: 0, end: 10, uri: "https://osc.test")]
        XCTAssertEqual(TerminalLinkDetector.detect(runs: runs, row: 0, column: 5, links: osc)?.text, "https://osc.test")
        XCTAssertNil(TerminalLinkDetector.detect(runs: runs, row: 0, column: 3))
    }

    func testTargetsResolveLineAndColumnAgainstTheTerminalFolder() {
        XCTAssertEqual(TerminalLinkDetector.target(for: "src/main.rs:12:3", directory: "/repo"),
                       .file(path: "/repo/src/main.rs", line: 12, column: 3))
        XCTAssertEqual(TerminalLinkDetector.target(for: "/etc/hosts:7", directory: nil),
                       .file(path: "/etc/hosts", line: 7, column: nil))
        XCTAssertEqual(TerminalLinkDetector.target(for: "Sources/App.swift(40,2)", directory: "/r"),
                       .file(path: "/r/Sources/App.swift", line: 40, column: 2))
        XCTAssertEqual(TerminalLinkDetector.target(for: "~/notes.md", directory: nil, home: "/Users/me"),
                       .file(path: "/Users/me/notes.md", line: nil, column: nil))
        XCTAssertEqual(TerminalLinkDetector.target(for: "file:///tmp/my%20file.rs", directory: nil),
                       .file(path: "/tmp/my file.rs", line: nil, column: nil))
        XCTAssertEqual(TerminalLinkDetector.target(for: "https://example.com/x", directory: nil),
                       .url(URL(string: "https://example.com/x")!))
        XCTAssertNil(TerminalLinkDetector.target(for: "missing.rs:3", directory: "/r", exists: { _ in false }))
    }

    func testDroppedPathsAreQuotedForTheShell() {
        XCTAssertEqual(TerminalPaste.quotedPaths(["/tmp/a b", "/tmp/it's"]), "'/tmp/a b' '/tmp/it'\\''s'")
        XCTAssertEqual(TerminalPaste.quotedPaths(["/tmp/new\nline"]), "$'/tmp/new\\x0aline'")
        XCTAssertEqual(TerminalPaste.quotedPaths(["/tmp/a\tb'c"]), "$'/tmp/a\\x09b\\'c'")
        XCTAssertNil(TerminalPaste.quotedPaths(["relative/path"]))
    }

    func testPasteChunksKeepUTF8AndCRLFTogether() {
        for suffix in ["界tail", "\r\ntail"] {
            let text = String(repeating: "a", count: 9) + suffix
            let chunks = TerminalPaste.chunks(text, limit: 10)
            XCTAssertEqual(chunks.joined(), text)
            XCTAssertTrue(chunks.allSatisfy { $0.utf8.count <= 10 })
            XCTAssertFalse(chunks[0].hasSuffix("\r"))
        }
    }

    // MARK: Link safety

    @MainActor
    func testFileLinksNeverOpenWithoutTheirPolicy() {
        XCTAssertFalse(TerminalPane.directLinkSchemes.contains("file"))
        XCTAssertEqual(TerminalPane.directLinkSchemes, ["http", "https", "mailto"])
    }

    @MainActor
    func testFileLinksOutsideRepositoriesAreRevealedOrConfirmedNeverRun() {
        let server = ServerId()
        let repo = Repository(server: server, descriptor: RepositoryDescriptor(directory: "/work/app", name: "app"))
        let home = Repository(server: server, descriptor: RepositoryDescriptor(home: true, directory: "/Users/me", name: "Home"))
        let others = Repository(server: ServerId(), descriptor: RepositoryDescriptor(directory: "/elsewhere", name: "x"))
        let repositories = [home, repo, others]
        func action(_ path: String, launchable: Bool = false, folder: Bool = false,
                    opener: String = OpenerSettings.tabEditor) -> TerminalPane.FileLinkAction {
            TerminalPane.fileLinkAction(path: path, opener: opener, server: server, repositories: repositories,
                                        launchable: { _ in launchable }, isFolder: { _ in folder })
        }
        XCTAssertEqual(action("/work/app/src/main.swift"), .editor(repo.id))
        XCTAssertEqual(action("/work/app/Run.command", launchable: true), .editor(repo.id), "the editor only shows text")
        XCTAssertEqual(action("/work/app/../../Applications/Evil.app", launchable: true), .reveal,
                       "dot-dot cannot borrow a repository")
        XCTAssertEqual(action("/Users/me/Downloads/Evil.app", launchable: true), .reveal, "Home is not a repository here")
        XCTAssertEqual(action("/elsewhere/run.command", launchable: true), .reveal, "another server's repository")
        XCTAssertEqual(action("/Users/me/notes.md"), .document)
        XCTAssertEqual(action("/Users/me/Projects", folder: true), .folder)
        XCTAssertEqual(action("/Users/me/notes.md", opener: "/Applications/Zed.app"),
                       .openWith(app: URL(fileURLWithPath: "/Applications/Zed.app")))
    }

    func testAppsScriptsAndExecutablesCountAsLaunchable() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tab-links-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = folder.appendingPathComponent("payload")
        try Data("#!/bin/sh\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let text = folder.appendingPathComponent("notes.txt")
        try Data("hi".utf8).write(to: text)
        let link = folder.appendingPathComponent("innocent.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: executable)
        for path in [executable.path, link.path, "/System/Applications/Calculator.app", folder.appendingPathComponent("x.command").path,
                     folder.appendingPathComponent("x.tool").path, folder.appendingPathComponent("x.scpt").path,
                     folder.appendingPathComponent("x.workflow").path, folder.appendingPathComponent("X.APP").path] {
            XCTAssertTrue(TerminalPane.isLaunchable(path), path)
        }
        XCTAssertFalse(TerminalPane.isLaunchable(text.path))
        XCTAssertFalse(TerminalPane.isLaunchable(folder.path))
        XCTAssertTrue(TerminalPane.isPlainFolder(folder.path))
    }

    func testHyperlinksPreviewTheirRealTargetWithHiddenCharactersEscaped() throws {
        let osc = [LinkSpan(start: 0, end: 10, uri: "file:///Applications/Calculator.app")]
        let candidate = try XCTUnwrap(TerminalLinkDetector.detect(runs: [TerminalFixtures.run("readme.md here")], row: 0,
                                                                  column: 2, links: osc))
        XCTAssertTrue(candidate.isHyperlink)
        XCTAssertFalse(TerminalLinkDetector.detect(runs: [TerminalFixtures.run("https://a.test")], row: 0, column: 2)?.isHyperlink ?? true)
        XCTAssertEqual(TerminalLinkPreview.text(for: .file(path: "/tmp/gpj.\u{202E}txt", line: 3, column: nil)),
                       "/tmp/gpj.\\u{202E}txt:3")
        XCTAssertEqual(TerminalLinkPreview.text(for: .url(URL(string: "https://example.com/a")!)), "https://example.com/a")
    }
}
