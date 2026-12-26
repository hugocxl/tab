import AppKit
import TabCore
import UniformTypeIdentifiers
import WebKit

/// The HTML file a pane shows because the user opened it, and the only
/// folder its page may load files from. Pages from the web never have one.
struct BrowserFileScope: Equatable {
    let file: URL
    let folder: URL

    static let extensions: Set<String> = ["html", "htm", "xhtml"]

    /// `nil` unless `url` is a readable HTML file on this Mac.
    init?(_ url: URL) {
        guard url.isFileURL, ["", "localhost"].contains(url.host?.lowercased() ?? "") else { return nil }
        // Resolved, so a link to a file elsewhere opens that file's folder.
        let file = url.resolvingSymlinksInPath()
        var directory: ObjCBool = false
        guard Self.extensions.contains(file.pathExtension.lowercased()),
              FileManager.default.fileExists(atPath: file.path, isDirectory: &directory), !directory.boolValue,
              FileManager.default.isReadableFile(atPath: file.path) else { return nil }
        self.file = file
        folder = file.deletingLastPathComponent()
    }

    /// The file text typed in the address bar names: a `file://` address or a path.
    static func file(typed text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("file://") {
            return URL(string: text) ?? URL(fileURLWithPath: String(text.dropFirst("file://".count)))
        }
        guard text.hasPrefix("/") || text.hasPrefix("~/") else { return nil }
        let url = URL(fileURLWithPath: (text as NSString).expandingTildeInPath)
        return extensions.contains(url.pathExtension.lowercased()) ? url : nil
    }

    /// Whether the page may go to `url`: a file in the folder, links followed.
    func allows(_ url: URL) -> Bool {
        guard url.isFileURL, ["", "localhost"].contains(url.host?.lowercased() ?? "") else { return false }
        return url.resolvingSymlinksInPath().path.hasPrefix(folder.path + "/")
    }
}

/// The files the user opened in browser panes, in `browser/local-files.json`,
/// so a restored pane shows its file again. A pane whose saved address names
/// any other file, as another client of the server could write, doesn't.
@MainActor
final class BrowserLocalFiles {
    static let limit = 100
    private let store: URL
    private var paths: [String]

    init(store: URL) {
        self.store = store
        paths = (try? Data(contentsOf: store)).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
    }

    func remember(_ scope: BrowserFileScope) {
        guard paths.last != scope.file.path else { return }
        paths.removeAll { $0 == scope.file.path }
        paths.append(scope.file.path)
        paths = Array(paths.suffix(Self.limit))
        guard let data = try? JSONEncoder().encode(paths) else { return }
        try? FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: store, options: .atomic)
    }

    /// The scope for a saved address the user once opened.
    func scope(forSaved address: String) -> BrowserFileScope? {
        guard let url = URL(string: address), let scope = BrowserFileScope(url), paths.contains(scope.file.path) else { return nil }
        return scope
    }
}

extension BrowserPaneController {
    /// Opens an HTML file the user named. It gets a web view of its own, so
    /// no page from the web ever shares one that may read files.
    func openLocalFile(_ url: URL) {
        guard network.server == nil else {
            host?.showToast("Files open only in tabs on this Mac", isError: true)
            return
        }
        guard let scope = BrowserFileScope(url) else {
            host?.showToast("Tab couldn't open \(url.lastPathComponent): it isn't a readable HTML file", isError: true)
            return
        }
        profiles.localFiles.remember(scope)
        replacePage(loading: scope.file.absoluteString, scope: scope)
    }

    func chooseLocalFile() {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.html, UTType("public.xhtml")].compactMap { $0 }
        panel.message = "The page can load images, styles and scripts from the file's folder."
        panel.prompt = "Open"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.openLocalFile(url)
        }
    }

    /// Whether a page on a local file may go where `action` leads. The web
    /// loads in a new web view, without the file's access.
    func decideFromLocalFile(_ action: WKNavigationAction, scope: BrowserFileScope) -> Bool {
        guard let url = action.request.url else { return false }
        if url.isFileURL { return scope.allows(url) }
        guard BrowserAddress.engineLoads(url.absoluteString) else {
            if action.navigationType == .linkActivated { openExternally(url) }
            return false
        }
        guard action.targetFrame?.isMainFrame == true, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return true }
        if (action.request.httpMethod ?? "GET").uppercased() == "GET" {
            replacePage(loading: url.absoluteString, scope: nil)
        } else {
            host?.showToast("Forms in a local file can't be sent from Tab", isError: true)
        }
        return false
    }
}
