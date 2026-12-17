import Foundation
import TabProtocol

/// What a pairing link or code would connect to, shown for the person to
/// confirm before the phone pairs: the Mac's addresses, its port, the start
/// of its certificate's fingerprint, and which addresses are on the open
/// internet rather than the local network or a tailnet.
public struct PairingPreview: Equatable, Sendable {
    public let invite: PairingInvite

    /// Reads `link`; throws for anything that isn't a valid `tab://pair` link.
    public init(link: String) throws {
        do {
            invite = try PairingInvite(link: link.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            throw ConnectError.failed("That isn't a Tab pairing code.")
        }
        guard invite.fingerprint.count == 32, invite.port != 0, !invite.hosts.isEmpty else {
            throw ConnectError.failed("That isn't a Tab pairing code.")
        }
    }

    public var hosts: [String] { invite.hosts }
    public var port: UInt16 { invite.port }

    /// The fingerprint's first 8 bytes, as `AB:CD:…`.
    public var fingerprint: String {
        invite.fingerprint.prefix(8).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// The addresses outside the local network and Tailscale.
    public var publicHosts: [String] { hosts.filter { !Self.isPrivate(host: $0) } }

    /// The confirmation's text: where the phone would connect, and a warning
    /// for an address on the open internet.
    public var summary: String {
        var lines = ["Host: \(hosts.joined(separator: ", "))", "Port: \(port)", "Fingerprint: \(fingerprint)"]
        if !publicHosts.isEmpty {
            lines.append("")
            lines.append("Warning: \(publicHosts.joined(separator: ", ")) is not on your local network or Tailscale. "
                + "Pair only if you trust this link and the fingerprint matches the one on your Mac.")
        }
        return lines.joined(separator: "\n")
    }

    /// Whether `host` is on the local network, the device itself, or a tailnet.
    public static func isPrivate(host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if let octets = ipv4(host) {
            switch (octets[0], octets[1]) {
            case (10, _), (127, _), (192, 168), (169, 254): return true
            case (172, 16...31): return true
            case (100, 64...127): return true // Tailscale's CGNAT range
            default: return false
            }
        }
        if host.contains(":") {
            return host == "::1" || host.hasPrefix("fd") || host.hasPrefix("fc") || host.hasPrefix("fe8")
                || host.hasPrefix("fe9") || host.hasPrefix("fea") || host.hasPrefix("feb")
        }
        if !host.contains(".") { return !host.isEmpty }
        let privateSuffixes = [".local", ".ts.net", ".localhost", ".lan", ".home.arpa", ".internal"]
        return privateSuffixes.contains { host.hasSuffix($0) }
    }

    private static func ipv4(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let octets = parts.compactMap { Int($0) }.filter { (0...255).contains($0) }
        return octets.count == 4 ? octets : nil
    }
}
