import XCTest
@testable import TabProtocol

final class BuildInfoTests: XCTestCase {
    func testBuildMetadataFields() throws {
        let build = BuildInfo(version: "1.2.3")
        let data = try WireJSON.encode(build)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["version", "compatibility", "protocol"])
        XCTAssertEqual(object["compatibility"] as? Int, 21)
        XCTAssertEqual(object["protocol"] as? [Int], [3])
        XCTAssertEqual(try WireJSON.decode(BuildInfo.self, from: data), build)
        let previous = try WireJSON.decode(BuildInfo.self, from: Data(#"{"version":"1.2.3","compatibility":21,"protocol":[2]}"#.utf8))
        XCTAssertFalse(previous.sharesProtocol(with: build), "A build on protocol 2 can't talk to this one")
    }
}
