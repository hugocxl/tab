import TabProtocol
import XCTest
@testable import TabMobileKit

final class FileBrowsingTests: XCTestCase {
    func testFoldersComeFirstInFinderOrder() {
        let entries = [
            FileEntry(name: "b.txt", path: "b.txt", isDirectory: false),
            FileEntry(name: "src", path: "src", isDirectory: true),
            FileEntry(name: "a10.txt", path: "a10.txt", isDirectory: false),
            FileEntry(name: "a9.txt", path: "a9.txt", isDirectory: false),
            FileEntry(name: "Docs", path: "Docs", isDirectory: true),
        ]
        XCTAssertEqual(FileBrowsing.sorted(entries).map(\.name.rawValue), ["Docs", "src", "a9.txt", "a10.txt", "b.txt"])
    }

    func testJoin() {
        XCTAssertEqual(FileBrowsing.join("", "a.txt"), "a.txt")
        XCTAssertEqual(FileBrowsing.join("src", "a.txt"), "src/a.txt")
        XCTAssertEqual(FileBrowsing.join("/Users/h/repo/", "a.txt"), "/Users/h/repo/a.txt")
        XCTAssertEqual(FileBrowsing.join("src", ""), "src")
    }

    func testLanguageFromName() {
        XCTAssertEqual(FileBrowsing.language(forPath: "Sources/App.swift"), "swift")
        XCTAssertEqual(FileBrowsing.language(forPath: "Makefile"), "make")
        XCTAssertEqual(FileBrowsing.language(forPath: "docker/Dockerfile"), "dockerfile")
        XCTAssertNil(FileBrowsing.language(forPath: "LICENSE"))
    }

    /// Exact names beat name prefixes, which beat names containing the query,
    /// then paths containing it, then paths with its letters in order.
    func testNameSearchRanking() {
        let paths = ["src/view/Button.swift", "Button.swift", "docs/buttons.md", "src/button/Icon.swift",
                     "src/abut.swift", "src/b/u/t.txt", "README.md"]
        XCTAssertEqual(FileBrowsing.rank(paths, query: "button.swift", limit: 10),
                       ["Button.swift", "src/view/Button.swift", "src/button/Icon.swift"])
        XCTAssertEqual(FileBrowsing.rank(paths, query: "but", limit: 10),
                       ["Button.swift", "docs/buttons.md", "src/view/Button.swift", "src/abut.swift", "src/button/Icon.swift", "src/b/u/t.txt"])
        XCTAssertEqual(FileBrowsing.rank(paths, query: "but", limit: 2), ["Button.swift", "docs/buttons.md"])
        XCTAssertEqual(FileBrowsing.rank(paths, query: "  ", limit: 10), [])
        XCTAssertEqual(FileBrowsing.rank(paths, query: "zzz", limit: 10), [])
    }

    func testRangeOfLine() {
        let text = "one\ntwo\n\nfour"
        XCTAssertEqual(FileBrowsing.range(ofLine: 1, in: text), NSRange(location: 0, length: 3))
        XCTAssertEqual(FileBrowsing.range(ofLine: 2, in: text), NSRange(location: 4, length: 3))
        XCTAssertEqual(FileBrowsing.range(ofLine: 3, in: text), NSRange(location: 8, length: 0))
        XCTAssertEqual(FileBrowsing.range(ofLine: 4, in: text), NSRange(location: 9, length: 4))
        XCTAssertNil(FileBrowsing.range(ofLine: 5, in: text))
        XCTAssertNil(FileBrowsing.range(ofLine: 0, in: text))
    }

    /// Indentation is trimmed and match ranges shift with it, counted in UTF-16.
    func testMatchPreviewTrimsIndentAndShiftsRanges() {
        let match = ContentMatch(line: 3, column: 7, preview: "    let 🙂 = foo",
                                 ranges: [MatchRange(start: 12, end: 15), MatchRange(start: 1, end: 2)])
        let (text, ranges) = FileBrowsing.preview(match)
        XCTAssertEqual(text, "let 🙂 = foo")
        // "let 🙂 = " is 9 UTF-16 units, the emoji counting two.
        XCTAssertEqual(ranges, [NSRange(location: 9, length: 3)])
        XCTAssertEqual((text as NSString).substring(with: ranges[0]), "foo")
    }
}
