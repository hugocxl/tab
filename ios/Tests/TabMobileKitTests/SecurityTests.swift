import CoreGraphics
import ImageIO
import TabProtocol
import UniformTypeIdentifiers
import XCTest
@testable import TabMobileKit

/// What a Mac, an agent or a link can't make the phone do: open other apps'
/// links, pair silently, decode huge images, nest views without end, or
/// leave its data behind once forgotten.
@MainActor
final class SecurityTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        suite = "SecurityTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private let hostile = ["shortcuts://run-shortcut?name=x", "tel://5551234", "file:///etc/passwd", "javascript:alert(1)",
                           "tab://pair?v=1&h=evil.example&p=7419", "sms://123", "x-apple-health://"]

    // MARK: Links

    func testBrowserPanesOpenOnlyWebPages() throws {
        for link in hostile {
            if let address = BrowserAddress(link) {
                // One without `://` reads as a host name, so it can only ever be a web page.
                XCTAssertTrue(["http", "https"].contains(address.url.scheme), link)
            }
        }
        for link in hostile where link.contains("://") { XCTAssertNil(BrowserAddress(link), link) }
        XCTAssertEqual(try XCTUnwrap(BrowserAddress("https://example.com/a")).url.scheme, "https")
        XCTAssertEqual(try XCTUnwrap(BrowserAddress("localhost:3000")).url.scheme, "http")
    }

    func testTerminalLinksAreOnlyWebPages() {
        for link in hostile { XCTAssertNil(LinkPolicy.terminalLink(link), link) }
        XCTAssertNil(LinkPolicy.terminalLink("https://"))
        XCTAssertNil(LinkPolicy.terminalLink("https://example.com/" + String(repeating: "a", count: 5000)))
        XCTAssertEqual(LinkPolicy.terminalLink("https://example.com/x")?.host(), "example.com")
        XCTAssertNotNil(LinkPolicy.terminalLink("http://localhost:8080"))
    }

    func testTranscriptLinksAreWebMailAndConversationsOnly() throws {
        for link in hostile { XCTAssertFalse(LinkPolicy.isTranscriptLink(try XCTUnwrap(URL(string: link))), link) }
        for link in ["https://example.com", "http://a.b/c", "mailto:me@example.com", "tab-thread://\(SessionId())"] {
            XCTAssertTrue(LinkPolicy.isTranscriptLink(try XCTUnwrap(URL(string: link))), link)
        }
    }

    // MARK: Pairing

    private func invite(hosts: [String], port: UInt16 = 7419) -> String {
        PairingInvite(hosts: hosts, port: port, fingerprint: Data((0..<32).map(UInt8.init)), code: Data(count: 16)).link
    }

    func testPairingPreviewShowsWhereItConnects() throws {
        let preview = try PairingPreview(link: invite(hosts: ["mac.local", "100.101.102.103"]))
        XCTAssertEqual(preview.hosts, ["mac.local", "100.101.102.103"])
        XCTAssertEqual(preview.port, 7419)
        XCTAssertEqual(preview.fingerprint, "00:01:02:03:04:05:06:07")
        XCTAssertTrue(preview.publicHosts.isEmpty)
        XCTAssertTrue(preview.summary.contains("mac.local"))
        XCTAssertTrue(preview.summary.contains("7419"))
        XCTAssertFalse(preview.summary.contains("Warning"))
    }

    func testPairingPreviewWarnsAboutPublicHosts() throws {
        let preview = try PairingPreview(link: invite(hosts: ["evil.example.com", "8.8.8.8", "192.168.1.2", "mac.tail1.ts.net"]))
        XCTAssertEqual(preview.publicHosts, ["evil.example.com", "8.8.8.8"])
        XCTAssertTrue(preview.summary.contains("Warning"))
        for host in ["10.0.0.1", "172.20.1.1", "192.168.0.10", "100.64.0.1", "127.0.0.1", "169.254.1.1", "fd7a:115c:a1e0::1",
                     "fe80::1", "mac", "mac.local", "box.home.arpa"] {
            XCTAssertTrue(PairingPreview.isPrivate(host: host), host)
        }
        for host in ["8.8.8.8", "172.32.0.1", "100.128.0.1", "example.com", "2001:db8::1"] {
            XCTAssertFalse(PairingPreview.isPrivate(host: host), host)
        }
    }

    func testMalformedPairingLinksAreRefusedBeforeConfirming() {
        XCTAssertThrowsError(try PairingPreview(link: "tab://pair?v=1"))
        XCTAssertThrowsError(try PairingPreview(link: "https://example.com"))
        XCTAssertThrowsError(try PairingPreview(link: invite(hosts: ["mac.local"], port: 0)))
    }

    // MARK: Images

    private func png(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func testOversizedImagesAreRejectedBeforeDecoding() throws {
        let tall = try png(width: 1, height: SafeImage.maxDimension + 1)
        XCTAssertFalse(SafeImage.isAcceptable(tall))
        XCTAssertNil(SafeImage.thumbnail(tall, maxPixelSize: 96))
        XCTAssertFalse(SafeImage.accepts(width: 8_200, height: 8_200))
        XCTAssertFalse(SafeImage.accepts(width: Int.max, height: 2))
        XCTAssertFalse(SafeImage.isAcceptable(Data("not an image".utf8)))
    }

    func testImagesDecodeOnlyAsLargeAsShown() throws {
        let image = try XCTUnwrap(SafeImage.thumbnail(try png(width: 400, height: 200), maxPixelSize: SafeImage.iconPixelSize))
        XCTAssertEqual(image.width, 96)
        XCTAssertEqual(image.height, 48)
    }

    // MARK: Markdown

    /// How deep quotes and folds turn into blocks, following the first nested one.
    private func nesting(_ blocks: [MarkdownBlock], depth: Int = 0) -> Int {
        for block in blocks {
            switch block {
            case .quote(let body): return 1 + nesting(MarkdownBlock.parse(body, depth: depth + 1), depth: depth + 1)
            case .details(_, let body, _): return 1 + nesting(MarkdownBlock.parse(body, depth: depth + 1), depth: depth + 1)
            default: continue
            }
        }
        return 0
    }

    func testDeeplyNestedQuotesStopNesting() {
        let quotes = String(repeating: ">", count: 50) + " deep"
        XCTAssertEqual(nesting(MarkdownBlock.parse(quotes)), MarkdownBlock.maxDepth)
        XCTAssertEqual(MarkdownBlock.parse(quotes, depth: MarkdownBlock.maxDepth), [.text(quotes)])
    }

    func testDeeplyNestedDetailsStopNesting() {
        let details = String(repeating: "<details>\n", count: 50) + "deep\n" + String(repeating: "</details>\n", count: 50)
        XCTAssertEqual(nesting(MarkdownBlock.parse(details)), MarkdownBlock.maxDepth)
        XCTAssertTrue(MarkdownBlock.parse(details, depth: MarkdownBlock.maxDepth).allSatisfy {
            if case .text = $0 { true } else { false }
        })
    }

    // MARK: Storage

    private func server(_ id: ServerId = ServerId(), device: DeviceId = DeviceId()) -> PairedServer {
        PairedServer(id: id, name: "Mac", hosts: ["mac.local"], port: 7419, fingerprint: Data(count: 32), device: device)
    }

    func testAppStateIsExcludedFromBackup() throws {
        let store = PairedServerStore(directory: directory, tokens: MemoryVault())
        try store.save(server(), token: Data([1]))
        XCTAssertTrue(BackupExclusion.isExcluded(directory))
        XCTAssertTrue(BackupExclusion.isExcluded(directory.appendingPathComponent("servers.json")))
    }

    func testDraftsAreExcludedFromBackupAndKeptPerMac() async throws {
        let drafts = directory.appendingPathComponent("Drafts", isDirectory: true)
        let mine = drafts.appendingPathComponent(ServerId().description, isDirectory: true)
        let store = AgentDraftStore(directory: mine, legacyDirectory: drafts)
        let session = SessionId()
        try await store.write(AgentDraft(text: "hi"), session: session, revision: 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mine.appendingPathComponent("\(session).json").path))
        XCTAssertTrue(BackupExclusion.isExcluded(drafts))
        XCTAssertTrue(BackupExclusion.isExcluded(mine))
    }

    func testLegacyDraftsMoveIntoTheirMacsFolder() async throws {
        let drafts = directory.appendingPathComponent("Drafts", isDirectory: true)
        let mine = drafts.appendingPathComponent(ServerId().description, isDirectory: true)
        let session = SessionId()
        try FileManager.default.createDirectory(at: drafts, withIntermediateDirectories: true)
        let legacy = drafts.appendingPathComponent("\(session).json")
        try JSONEncoder().encode(AgentDraft(text: "old")).write(to: legacy)
        let read = await AgentDraftStore(directory: mine, legacyDirectory: drafts).read(session)
        XCTAssertEqual(read?.text, "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mine.appendingPathComponent("\(session).json").path))
    }

    func testStaleDraftsOfClosedPanesArePruned() async throws {
        let mine = directory.appendingPathComponent("Drafts/mac", isDirectory: true)
        let store = AgentDraftStore(directory: mine)
        let open = SessionId(), closed = SessionId()
        try await store.write(AgentDraft(text: "open"), session: open, revision: 1)
        try await store.write(AgentDraft(text: "closed"), session: closed, revision: 1)
        await store.prune(keeping: [open], savedBefore: Date().addingTimeInterval(-60))
        let recent = await store.read(closed)
        XCTAssertNotNil(recent, "a recent draft stays")
        await store.prune(keeping: [open], savedBefore: Date().addingTimeInterval(60))
        let pruned = await store.read(closed), kept = await store.read(open)
        XCTAssertNil(pruned)
        XCTAssertEqual(kept?.text, "open")
    }

    func testForgettingAMacDeletesItsDraftsAndIcons() throws {
        let paired = server()
        let caches = directory.appendingPathComponent("Caches", isDirectory: true)
        let store = PairedServerStore(directory: directory, tokens: MemoryVault())
        let model = ServerModel(server: paired, store: store, clientId: ClientId(), cacheDirectory: caches)
        let drafts = directory.appendingPathComponent("Drafts/\(paired.id)", isDirectory: true)
        let icons = caches.appendingPathComponent("RepositoryIcons/\(paired.id)", isDirectory: true)
        let other = caches.appendingPathComponent("RepositoryIcons/\(ServerId())", isDirectory: true)
        for folder in [drafts, icons, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: folder.appendingPathComponent("file"))
        }
        model.forgetCache()
        XCTAssertFalse(FileManager.default.fileExists(atPath: drafts.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: icons.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "another Mac's icons stay")
    }

    // MARK: Tokens

    func testTokensAreKeptPerMacAndDevice() throws {
        let vault = MemoryVault()
        let store = PairedServerStore(directory: directory, tokens: vault)
        let first = server()
        try store.save(first, token: Data([1]))
        XCTAssertEqual(vault.accounts, ["\(first.id):\(first.device)"])
        XCTAssertEqual(store.token(for: first), Data([1]))
        // Pairing the same Mac again replaces its token.
        let again = server(first.id)
        try store.save(again, token: Data([2]))
        XCTAssertEqual(vault.accounts, ["\(again.id):\(again.device)"])
        XCTAssertNil(store.token(for: first))
        store.remove(again.id)
        XCTAssertTrue(vault.accounts.isEmpty)
    }

    func testLegacyTokensMoveToTheirMacsAccount() throws {
        let vault = MemoryVault()
        let store = PairedServerStore(directory: directory, tokens: vault)
        let paired = server()
        try vault.write(Data([7]), account: paired.device.description)
        XCTAssertEqual(store.token(for: paired), Data([7]))
        XCTAssertEqual(vault.accounts, ["\(paired.id):\(paired.device)"])
        XCTAssertEqual(store.token(for: paired), Data([7]))
    }

    // MARK: Setup commands

    func testSetupApprovalsKeepOnlyADigestPerMac() {
        let approvals = SetupApprovals(defaults: defaults)
        let mac = ServerId(), other = ServerId(), repository = RepositoryId()
        let commands = ["npm ci", "cp ~/.secret-token .env"]
        XCTAssertFalse(approvals.isApproved(commands, server: mac, repository: repository))
        approvals.approve(commands, server: mac, repository: repository)
        XCTAssertTrue(approvals.isApproved(commands, server: mac, repository: repository))
        XCTAssertFalse(approvals.isApproved(commands + ["rm -rf /"], server: mac, repository: repository))
        XCTAssertFalse(approvals.isApproved(commands, server: other, repository: repository))
        XCTAssertFalse(approvals.isApproved(["npm ci", "cp ~/.secret-token", ".env"], server: mac, repository: repository))
        let stored = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix(SetupApprovals.prefix) }
        XCTAssertFalse(stored.values.contains { "\($0)".contains("secret-token") })
        approvals.forget(server: mac)
        XCTAssertFalse(approvals.isApproved(commands, server: mac, repository: repository))
    }

    func testLegacyPlaintextApprovalsBecomeDigests() {
        let approvals = SetupApprovals(defaults: defaults)
        let mac = ServerId(), repository = RepositoryId()
        defaults.set(["make setup"], forKey: "\(SetupApprovals.prefix)\(repository)")
        XCTAssertTrue(approvals.isApproved(["make setup"], server: mac, repository: repository))
        XCTAssertNil(defaults.object(forKey: "\(SetupApprovals.prefix)\(repository)"))
        XCTAssertTrue(approvals.isApproved(["make setup"], server: mac, repository: repository))
    }

    func testForgettingAMacForgetsItsSetupApprovals() {
        let store = PairedServerStore(directory: directory, tokens: MemoryVault())
        let paired = server()
        try? store.save(paired, token: Data([1]))
        let model = AppModel(store: store, defaults: defaults)
        let repository = RepositoryId()
        SetupApprovals(defaults: defaults).approve(["make"], server: paired.id, repository: repository)
        model.forget(paired.id)
        XCTAssertFalse(SetupApprovals(defaults: defaults).isApproved(["make"], server: paired.id, repository: repository))
    }

    // MARK: Shared files and TLS

    func testSharedFilesStayInTheirFolder() throws {
        XCTAssertEqual(SharedFiles.safeName("../../etc/passwd"), "passwd")
        XCTAssertEqual(SharedFiles.safeName("src/.env"), "env")
        XCTAssertEqual(SharedFiles.safeName("a\u{0}b\nc.txt"), "abc.txt")
        XCTAssertEqual(SharedFiles.safeName(".."), "File")
        XCTAssertEqual(SharedFiles.safeName("/"), "File")
        let root = directory.appendingPathComponent("Share", isDirectory: true)
        let (folder, file) = try SharedFiles.write(Data("x".utf8), path: "dir/../../notes.md", root: root)
        XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL, folder.standardizedFileURL)
        XCTAssertTrue(folder.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path))
        XCTAssertEqual(file.lastPathComponent, "notes.md")
        SharedFiles.sweep(root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testTLSRefusesAMissingPortOrABadFingerprint() {
        XCTAssertThrowsError(try TLSStream.validated(port: 0, fingerprint: Data(count: 32)))
        XCTAssertThrowsError(try TLSStream.validated(port: 7419, fingerprint: Data(count: 31)))
        XCTAssertThrowsError(try TLSStream.validated(port: 7419, fingerprint: Data()))
        XCTAssertEqual(try TLSStream.validated(port: 7431, fingerprint: Data(count: 32)).0.rawValue, 7431)
    }
}
