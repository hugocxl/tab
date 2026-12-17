import Network
import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// A Mac's browser pane: the page's address, to open in Safari or copy. A
/// page on the Mac itself, such as a dev server on `localhost`, opens
/// through the Mac's name on the network, offered only once the phone can
/// reach it there.
final class BrowserPaneViewController: UIViewController {
    let server: ServerModel
    let pane: BrowserPane
    private let address: BrowserAddress?
    private var reachable: URL?
    private var probing = false
    private var probe: Task<Void, Never>?

    init(server: ServerModel, pane: BrowserPane) {
        self.server = server
        self.pane = pane
        address = BrowserAddress(pane.url)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    deinit { probe?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .secondarySystemBackground
        update()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        checkMacAddress()
    }

    /// Asks once each time the pane shows whether the Mac's page answers
    /// over the network, as a server may have started or stopped meanwhile.
    private func checkMacAddress() {
        guard let address, address.isOnMac, !probing,
              let host = server.server.orderedHosts.first, let url = address.onHost(host) else { return }
        probing = true
        update()
        probe = Task { [weak self] in
            let open = await Self.answers(host: host, port: address.port)
            guard let self, !Task.isCancelled else { return }
            probing = false
            reachable = open ? url : nil
            update()
        }
    }

    private func update() {
        var configuration = UIContentUnavailableConfiguration.empty()
        configuration.image = AppIcon.globe.systemImage
        guard let address else {
            configuration.text = "New Browser"
            configuration.secondaryText = "This browser pane shows its start page on the Mac."
            contentUnavailableConfiguration = configuration
            return
        }
        configuration.text = address.url.host() ?? address.display
        configuration.secondaryText = address.display
        configuration.secondaryTextProperties.font = .preferredFont(forTextStyle: .footnote)
        var open = UIButton.Configuration.prominentGlass()
        open.image = AppIcon.externalLink.systemImage
        open.imagePadding = 6
        var copy = UIButton.Configuration.glass()
        copy.image = AppIcon.copy.systemImage
        copy.imagePadding = 6
        copy.title = "Copy Link"
        let copied = address.isOnMac ? (reachable ?? address.url) : address.url
        configuration.secondaryButton = copy
        configuration.secondaryButtonProperties.primaryAction = UIAction(title: "Copy Link") { _ in
            UIPasteboard.general.url = copied
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        if address.isOnMac {
            if let reachable {
                configuration.secondaryText = "\(address.display)\nOn your Mac, reached at \(reachable.host() ?? "")."
                open.title = "Open in Safari"
                configuration.button = open
                configuration.buttonProperties.primaryAction = UIAction(title: "Open in Safari") { _ in
                    guard LinkPolicy.isWeb(reachable) else { return }
                    UIApplication.shared.open(reachable)
                }
            } else {
                configuration.secondaryText = probing
                    ? "\(address.display)\nThis page is on your Mac. Checking whether this device can reach it…"
                    : "\(address.display)\nThis page is on your Mac, and this device can't reach it. "
                        + "Serve it on all addresses, not only localhost, to open it here."
            }
        } else {
            open.title = "Open in Safari"
            configuration.button = open
            configuration.buttonProperties.primaryAction = UIAction(title: "Open in Safari") { _ in
                guard LinkPolicy.isWeb(address.url) else { return }
                UIApplication.shared.open(address.url)
            }
        }
        contentUnavailableConfiguration = configuration
    }

    /// Whether something accepts connections on `host` at `port`, within a
    /// few seconds.
    private static func answers(host: String, port: UInt16) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: port) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let once = Once(continuation)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: once.resume(true)
                    case .failed, .cancelled, .waiting: once.resume(false)
                    default: break
                    }
                }
                connection.start(queue: .global(qos: .userInitiated))
                DispatchQueue.global().asyncAfter(deadline: .now() + 4) { once.resume(false) }
            }
        } onCancel: {
            connection.cancel()
        }
        connection.cancel()
        return result
    }
}

/// Resumes a continuation the first time only, whichever of a connection's
/// states or its time limit comes first.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Bool) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}
