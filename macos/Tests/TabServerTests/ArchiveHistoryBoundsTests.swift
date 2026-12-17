import Foundation
import TabProtocol
import XCTest
@testable import TabServer

/// A damaged or hostile `history.bin` is refused, never trapped on or read without bound.
final class ArchiveHistoryBoundsTests: XCTestCase {
    private var root: URL!
    private let session = SessionId()
    private let generation: UInt64 = 7

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hist-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: ArchiveFiles.folder(root, session), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(count: UInt64, offsets: [UInt64], payload: Data = Data()) throws {
        var data = ArchiveFiles.historyMagic
        for value in [count, generation] + offsets { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(payload)
        try data.write(to: ArchiveFiles.historyURL(root, session))
    }

    private func reader() -> ArchiveFiles.HistoryReader? {
        ArchiveFiles.HistoryReader(root: root, session: session, generation: generation)
    }

    func testACountThatWouldOverflowTheTableIsRefused() throws {
        try write(count: UInt64.max, offsets: [0])
        XCTAssertNil(reader(), "the count is checked before the table size is computed")
        try write(count: UInt64.max / 8, offsets: [0])
        XCTAssertNil(reader())
    }

    func testOffsetsThatRunBackwardsAreDamage() throws {
        try write(count: 2, offsets: [0, 8, 4], payload: Data(count: 8))
        let history = try XCTUnwrap(reader())
        XCTAssertThrowsError(try history.rows(0..<2))
    }

    func testOffsetsPastTheEndOrNearOverflowAreDamage() throws {
        try write(count: 1, offsets: [0, UInt64.max - 4])
        let history = try XCTUnwrap(reader())
        XCTAssertThrowsError(try history.rows(0..<1), "dataStart + last would overflow")
        try write(count: 1, offsets: [0, ArchiveFiles.HistoryReader.maxReadBytes + 1])
        XCTAssertThrowsError(try XCTUnwrap(reader()).rows(0..<1), "a span past the read cap is refused")
    }
}
