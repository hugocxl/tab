import Foundation
import WebKit

/// Content rules for a remote tab's pages. WebKit never sends loopback
/// through a proxy, so a subresource naming `localhost` would reach this Mac
/// instead of the server: those are blocked. And only a page that is itself
/// on the server's loopback may load from it, so a public page can't pivot
/// into the server's local services through its reserved names. Top-level
/// and frame navigations are checked in the pane's navigation policy.
@MainActor
enum RemoteLoopbackRules {
    static let identifier = "tab-remote-loopback-v1"

    /// Every subresource type but documents, which the navigation policy decides.
    private static let subresources = ["image", "style-sheet", "script", "font", "raw", "svg-document", "media",
                                       "popup", "ping", "fetch", "websocket", "other"]
    /// The start of a URL up to its host, with any user info.
    private static let authority = "^[a-z][-a-z0-9+.]*://([^/@]*@)?"

    /// Hosts that name this Mac, as WebKit writes them in a URL.
    static let loopbackHosts = [
        "localhost[.]?[:/]", "[^/]*[.]localhost[.]?[:/]", "ip6-localhost[.]?[:/]",
        "127[.]", "0[.]", "\\[::1?\\]", "\\[::ffff:7f", "\\[::ffff:0:", "\\[::ffff:127[.]", "\\[::ffff:0[.]",
        "\\[::7f", "\\[::127[.]",
    ]

    /// The reserved names, which only a page on the server's loopback may load from.
    static let reservedHosts = ["localhost[.]tab-remote[.]?[:/]", "127[.]0[.]0[.]1[.]tab-remote[.]?[:/]",
                                "ip6-localhost[.]tab-remote[.]?[:/]"]

    /// The rule list's JSON.
    static var json: String {
        var rules: [[String: Any]] = []
        for host in loopbackHosts {
            rules.append(["trigger": ["url-filter": authority + host, "resource-type": subresources],
                          "action": ["type": "block"]])
        }
        let reservedTops = reservedHosts.map { authority + $0 }
        for host in reservedHosts {
            rules.append(["trigger": ["url-filter": authority + host, "resource-type": subresources,
                                      "unless-top-url": reservedTops],
                          "action": ["type": "block"]])
        }
        let data = (try? JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys])) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    private static var compiled: WKContentRuleList?
    private static var waiting: [(WKContentRuleList?) -> Void] = []

    /// The compiled rules, compiling them once per launch.
    static func load(_ completion: @escaping (WKContentRuleList?) -> Void) {
        if let compiled { return completion(compiled) }
        waiting.append(completion)
        guard waiting.count == 1 else { return }
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { list, error in
            MainActor.assumeIsolated {
                if let error { NSLog("Tab: remote loopback rules failed to compile: \(error)") }
                compiled = list
                let callbacks = waiting
                waiting = []
                for callback in callbacks { callback(list) }
            }
        }
    }

    /// Whether a frame navigation to `url` from a page at `top` (both as
    /// loaded, with reserved names) must be cancelled in a remote tab.
    nonisolated static func blocksFrameNavigation(to url: URL, top: URL?) -> Bool {
        guard let host = url.host else { return false }
        if RemoteLoopback.isLoopbackHost(host) { return true }
        guard RemoteLoopback.isReserved(host) else { return false }
        return !(top?.host.map(RemoteLoopback.isReserved) ?? false)
    }
}
