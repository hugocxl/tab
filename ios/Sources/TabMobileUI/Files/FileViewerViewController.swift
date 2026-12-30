import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// A repository file, read-only: text with syntax highlighting, or an image.
/// Opened from a content search, it scrolls to the matching line and marks it.
final class FileViewerViewController: UIViewController {
    private let server: ServerModel
    private let repository: RepositoryId
    private let path: String
    private let line: Int?
    private let text = UITextView()
    private let imageView = UIImageView()
    private var content: String?
    private var shareItem: UIBarButtonItem!

    private static let imageTypes: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "bmp", "tiff", "tif", "ico"]

    init(server: ServerModel, repository: RepositoryId, path: String, line: Int?) {
        self.server = server
        self.repository = repository
        self.path = path
        self.line = line
        super.init(nibName: nil, bundle: nil)
        title = (path as NSString).lastPathComponent
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private var isImage: Bool { Self.imageTypes.contains((path as NSString).pathExtension.lowercased()) }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationItem.largeTitleDisplayMode = .never
        let folder = (path as NSString).deletingLastPathComponent
        navigationItem.subtitle = line.map { "Line \($0)" } ?? (folder.isEmpty ? nil : folder)

        shareItem = UIBarButtonItem(title: "Share", image: UIImage(systemName: "square.and.arrow.up"), primaryAction: UIAction { [weak self] _ in
            self?.share()
        })
        shareItem.accessibilityLabel = "Share"
        let more = UIBarButtonItem(title: "More", image: AppIcon.ellipsis.systemImage,
                                   menu: UIMenu(children: FileActions.copyActions(server: server, repository: repository, path: path)))
        more.accessibilityLabel = "More"
        // Pinned, so a long file name shortens rather than sending the buttons to an overflow menu.
        navigationItem.pinnedTrailingGroup = .fixedGroup(items: [shareItem, more])

        text.isEditable = false
        text.isSelectable = true
        text.alwaysBounceVertical = true
        text.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 24, right: 12)
        text.adjustsFontForContentSizeCategory = true
        text.dataDetectorTypes = []
        text.accessibilityLabel = title
        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = title
        for subview in [text, imageView] as [UIView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            subview.isHidden = true
            view.addSubview(subview)
            NSLayoutConstraint.activate([
                subview.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                subview.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                subview.topAnchor.constraint(equalTo: view.topAnchor),
                subview.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _: UITraitCollection) in
            self.render(scroll: false)
        }
        load()
    }

    private func load() {
        var loading = UIContentUnavailableConfiguration.loading()
        loading.text = "Loading \(title ?? "File")"
        contentUnavailableConfiguration = loading
        Task { [weak self] in
            guard let self else { return }
            do {
                if isImage {
                    guard case .bytes(let file) = try await server.files(repository, .readBytes(ServerPath(path))) else {
                        throw ConnectError.failed("This image couldn't be read.")
                    }
                    let bytes = file.bytes
                    let decoded = await Task.detached(priority: .userInitiated) {
                        SafeImage.thumbnail(bytes, maxPixelSize: SafeImage.previewPixelSize).map { UIImage(cgImage: $0) }
                    }.value
                    guard let image = decoded else {
                        throw ConnectError.failed(SafeImage.pixelSize(bytes) == nil ? "This image couldn't be read."
                            : "This image is too large to show here.")
                    }
                    imageView.image = image
                    imageView.isHidden = false
                    contentUnavailableConfiguration = nil
                    return
                }
                guard case .content(let file) = try await server.files(repository, .read(ServerPath(path))) else {
                    throw ConnectError.failed("The Mac gave an unexpected reply.")
                }
                content = file.content
                if file.content.isEmpty {
                    var empty = UIContentUnavailableConfiguration.empty()
                    empty.image = AppIcon.file.systemImage
                    empty.text = "Empty File"
                    contentUnavailableConfiguration = empty
                    return
                }
                contentUnavailableConfiguration = nil
                text.isHidden = false
                render(scroll: true)
            } catch {
                var failed = UIContentUnavailableConfiguration.empty()
                failed.image = AppIcon.triangleAlert.systemImage
                failed.text = "Can't Show This File"
                failed.secondaryText = "\(error.localizedDescription)\nShare it to open it in another app."
                var share = UIButton.Configuration.bordered()
                share.title = "Share…"
                failed.button = share
                failed.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.share() }
                contentUnavailableConfiguration = failed
            }
        }
    }

    /// Draws the text in the reader's text size, highlighted for its language, with the opened line marked.
    private func render(scroll: Bool) {
        guard let content else { return }
        let highlighted = NSMutableAttributedString(attributedString: CodeBlockView.highlighted(
            content, language: FileBrowsing.language(forPath: path), textStyle: .body))
        let lineRange = line.flatMap { FileBrowsing.range(ofLine: $0, in: content) }
        if let lineRange {
            highlighted.addAttribute(.backgroundColor, value: TabTheme.accentSoft, range: lineRange)
        }
        text.attributedText = highlighted
        guard scroll, let lineRange else { return }
        view.layoutIfNeeded()
        text.scrollRangeToVisible(lineRange)
        text.selectedRange = NSRange(location: lineRange.location, length: 0)
    }

    private func share() {
        FileActions.share(server: server, repository: repository, path: path, from: self, source: nil, barButton: shareItem)
    }
}
