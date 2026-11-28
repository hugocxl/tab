import AppKit
import TabCore

/// File-type icons from @hugocxl/icons, drawn by the rules of the shared
/// `FileTypeIcon`, which resolve remote paths without consulting the local filesystem.
@MainActor
public enum FileIcon {
    typealias Resolution = FileTypeIcon.Resolution

    /// Exact basenames precede suffix rules; overrides win within each group.
    static func resolve(_ path: String, mimeType: String? = nil) -> Resolution {
        FileTypeIcon.resolve(path, mimeType: mimeType)
    }

    static func syntheticFileName(language: String) -> String {
        FileTypeIcon.syntheticFileName(language: language)
    }

    static func name(for path: String, mimeType: String? = nil) -> String {
        FileTypeIcon.name(for: path, mimeType: mimeType)
    }

    static func hasSpecificIcon(for path: String) -> Bool { FileTypeIcon.hasSpecificIcon(for: path) }

    /// Resolves and draws file or folder glyphs in the supplied theme.
    public static func image(for path: String, isDirectory: Bool = false, isExpanded: Bool = false,
                      mimeType: String? = nil, theme: AppTheme, size: CGFloat = 14,
                      artwork: AppIcon.Artwork = .mark) -> NSImage? {
        let resolved: Resolution = isDirectory ? FileTypeIcon.folder(expanded: isExpanded)
            : resolve(path, mimeType: mimeType)
        return resolved.icon.image(size: size, theme: theme, artwork: artwork)
    }

    static func image(for path: String, mimeType: String? = nil, dark: Bool, size: CGFloat = 14) -> NSImage? {
        image(for: path, mimeType: mimeType, theme: dark ? darkTheme : lightTheme, size: size)
    }

    private static let darkTheme = AppTheme(systemIsDark: true)
    private static let lightTheme = AppTheme(systemIsDark: false)
}

/// A file glyph that updates with the app theme, independent of the file's location.
final class FileIconView: ThemedView {
    private let path: String
    private let size: CGFloat
    private var image: NSImage?

    init(path: String, size: CGFloat = 16) {
        self.path = path
        self.size = size
        super.init(frame: NSRect(x: 0, y: 0, width: size + 8, height: 24))
        setAccessibilityElement(false)
        themeDidChange()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func themeDidChange() {
        image = FileIcon.image(for: path, theme: theme, size: size)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        image?.draw(in: NSRect(x: bounds.midX - size / 2, y: bounds.midY - size / 2, width: size, height: size),
                    from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}
