import Darwin
import Foundation
import TabProtocol
import XCTest
@testable import TabServer

/// Tunnels reach only what they should, within server-wide limits, and a connect
/// interrupted by a signal still waits for its answer.
final class TunnelTableTests: XCTestCase {
    private func ipv4(_ text: String) -> UInt32 {
        var address = in_addr()
        XCTAssertEqual(inet_pton(AF_INET, text, &address), 1, text)
        return UInt32(bigEndian: address.s_addr)
    }

    private func ipv6(_ text: String) -> [UInt8] {
        var address = in6_addr()
        XCTAssertEqual(inet_pton(AF_INET6, text, &address), 1, text)
        return withUnsafeBytes(of: address) { Array($0) }
    }

    func testMetadataAndLinkLocalAddressesAreRefusedAfterTheLookup() {
        for refused in ["169.254.169.254", "169.254.0.1", "169.254.255.255"] {
            XCTAssertTrue(TunnelTable.isRefusedIPv4(ipv4(refused)), refused)
        }
        for allowed in ["127.0.0.1", "10.0.0.4", "192.168.1.20", "169.253.255.255", "169.255.0.1", "8.8.8.8"] {
            XCTAssertFalse(TunnelTable.isRefusedIPv4(ipv4(allowed)), allowed)
        }
        for refused in ["fe80::1", "febf::1", "fd00:ec2::254", "::ffff:169.254.169.254", "::169.254.169.254",
                        "64:ff9b::169.254.169.254"] {
            XCTAssertTrue(TunnelTable.isRefusedIPv6(ipv6(refused)), refused)
        }
        for allowed in ["::1", "fd00:ec2::253", "fec0::1", "2001:db8::1", "::ffff:127.0.0.1", "64:ff9b::808:808"] {
            XCTAssertFalse(TunnelTable.isRefusedIPv6(ipv6(allowed)), allowed)
        }
    }

    func testANameThatResolvesToTheMetadataServiceIsRefused() {
        // A literal resolves locally, exactly like a rebinding name would.
        let started = Date()
        XCTAssertEqual(TunnelTable.connect(host: "169.254.169.254", port: 80, timeout: 5), .failure(.unreachable))
        XCTAssertEqual(TunnelTable.connect(host: "::ffff:169.254.169.254", port: 80, timeout: 5), .failure(.unreachable))
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "refused before any connect is tried")
    }

    func testLoopbackStillConnects() throws {
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                                  sin_port: 0, sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(Darwin.listen(listener, 1), 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        let port = UInt16(bigEndian: address.sin_port)
        guard case .success(let descriptor) = TunnelTable.connect(host: "127.0.0.1", port: port, timeout: 5) else {
            return XCTFail("loopback must connect")
        }
        close(descriptor)
    }

    func testAnInterruptedWaitRetriesAndAFailedPollIsAFailure() {
        var calls = 0
        let retried = TunnelTable.waitForConnect(-1, timeout: 5) { poller, _ in
            calls += 1
            if calls == 1 {
                errno = EINTR
                return -1
            }
            return 0
        }
        XCTAssertEqual(calls, 2, "EINTR waits again")
        XCTAssertEqual(retried, ETIMEDOUT)

        let failed = TunnelTable.waitForConnect(-1, timeout: 5) { _, _ in
            errno = EBADF
            return -1
        }
        XCTAssertEqual(failed, EBADF, "a failed poll never reads as connected")
        XCTAssertNotEqual(failed, 0)
    }

    func testTheServerWideBudgetRefusesTunnelsPastIt() {
        let budget = TunnelTable.Budget(limit: 1)
        let outbox = Outbox()
        let table = TunnelTable(number: 1, outbox: outbox, budget: budget) { _ in }
        defer { table.closeAll() }
        XCTAssertTrue(budget.take(), "another connection holds the server's only tunnel")
        let replied = expectation(description: "refused")
        table.open(host: "127.0.0.1", port: 9, channel: { ChannelId(1) }) { reply in
            XCTAssertEqual(reply, .tunnelFailed(.tooMany))
            replied.fulfill()
        }
        wait(for: [replied], timeout: 2)
        budget.give()

        // A failed connect gives its place back.
        let failed = expectation(description: "failed")
        table.open(host: "169.254.169.254", port: 80, channel: { ChannelId(2) }) { reply in
            XCTAssertEqual(reply, .tunnelFailed(.unreachable))
            failed.fulfill()
        }
        wait(for: [failed], timeout: 5)
        XCTAssertEqual(budget.inUse, 0)
        XCTAssertEqual(TunnelTable.maxOpening, 16)
    }
}
