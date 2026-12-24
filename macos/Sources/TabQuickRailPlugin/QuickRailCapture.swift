import AppKit
import ImageIO
import ScreenCaptureKit
import TabApp
import UniformTypeIdentifiers

enum QuickRailCaptureError: LocalizedError {
    case displayUnavailable
    case writeFailed

    var errorDescription: String? {
        switch self {
        case .displayUnavailable: return "The display couldn't be found."
        case .writeFailed: return "The screenshot couldn't be saved."
        }
    }
}

/// Saves screenshots for agents to PNGs in a temporary folder, leaving the
/// rail and its windows out of the picture.
enum QuickRailCapture {
    static let filePrefix = "Screenshot-"

    static var folder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("QuickRail", isDirectory: true)
    }

    /// Captures `rect` (screen coordinates), or the whole of `screen` when nil.
    @MainActor
    static func capture(screen: NSScreen, rect: CGRect?, excluding windowNumbers: Set<Int>) async throws -> URL {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            throw QuickRailCaptureError.displayUnavailable
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == number.uint32Value }) else {
            throw QuickRailCaptureError.displayUnavailable
        }
        let excluded = content.windows.filter { windowNumbers.contains(Int($0.windowID)) }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.showsCursor = false
        if let rect = rect.map({ sourceRect($0, in: screen.frame) }) {
            configuration.sourceRect = rect
            configuration.width = max(Int(rect.width * scale), 1)
            configuration.height = max(Int(rect.height * scale), 1)
        } else {
            configuration.width = Int(filter.contentRect.width * scale)
            configuration.height = Int(filter.contentRect.height * scale)
        }
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(filePrefix)\(timestamp()).png")
        // Encoding a full-resolution PNG takes long enough to stall a frame.
        try await Task.detached(priority: .userInitiated) { try writePNG(image, to: url) }.value
        return url
    }

    /// `rect` in screen coordinates (origin bottom-left) as a display's source
    /// rectangle (origin top-left, in points).
    static func sourceRect(_ rect: CGRect, in screen: CGRect) -> CGRect {
        let clipped = rect.intersection(screen)
        return CGRect(x: clipped.minX - screen.minX, y: screen.maxY - clipped.maxY, width: clipped.width, height: clipped.height)
    }

    static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw QuickRailCaptureError.writeFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: url)
            throw QuickRailCaptureError.writeFailed
        }
    }

    /// Deletes this plugin's screenshots older than a day, never anything else.
    static func removeExpired(in folder: URL = folder, now: Date = Date()) throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: folder.path) else { return }
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let cutoff = now.addingTimeInterval(-24 * 60 * 60)
        for file in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)
        where file.lastPathComponent.hasPrefix(filePrefix) && file.pathExtension == "png" {
            let values = try file.resourceValues(forKeys: Set(keys))
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let modified = values.contentModificationDate, modified <= cutoff
            else { continue }
            try manager.removeItem(at: file)
        }
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HH.mm.ss.SSS"
        return formatter.string(from: Date())
    }
}

/// What the person chose to capture.
struct QuickRailSelection {
    let screen: NSScreen
    /// The area in screen coordinates; nil for the whole screen.
    let rect: CGRect?
}

/// Dims every screen and lets the person drag out an area, or click for the
/// whole screen under the pointer. Escape cancels.
@MainActor
final class QuickRailRegionPicker {
    private var panels: [QuickRailPanel] = []
    private var completion: ((QuickRailSelection?) -> Void)?

    var isPicking: Bool { completion != nil }
    var windowNumbers: Set<Int> { Set(panels.map(\.windowNumber)) }

    func pick(theme: AppTheme, completion: @escaping (QuickRailSelection?) -> Void) {
        cancel()
        self.completion = completion
        for screen in NSScreen.screens {
            let panel = QuickRailPanel(frame: screen.frame, keyable: true)
            panel.level = .screenSaver
            panel.hasShadow = false
            let view = QuickRailRegionView(screen: screen, theme: theme)
            view.onFinish = { [weak self] selection in self?.finish(selection) }
            panel.contentView = view
            panel.setFrame(screen.frame, display: false)
            panel.orderFrontRegardless()
            panels.append(panel)
        }
        let pointer = NSEvent.mouseLocation
        let start = panels.first { $0.frame.contains(pointer) } ?? panels.first
        start?.makeKey()
        start?.makeFirstResponder(start?.contentView)
        NSCursor.crosshair.push()
    }

    func cancel() {
        finish(nil)
    }

    private func finish(_ selection: QuickRailSelection?) {
        guard let completion else { return }
        self.completion = nil
        NSCursor.pop()
        for panel in panels {
            panel.orderOut(nil)
            panel.close()
        }
        panels = []
        completion(selection)
    }
}

private final class QuickRailRegionView: NSView {
    var onFinish: ((QuickRailSelection?) -> Void)?
    private let screen: NSScreen
    private let theme: AppTheme
    private var start: CGPoint?
    private var current: CGPoint?
    private let hint: NSTextField

    init(screen: NSScreen, theme: AppTheme) {
        self.screen = screen
        self.theme = theme
        hint = makeLabel("Drag to capture an area · Click for the whole screen · Esc to cancel",
                         font: .systemFont(ofSize: 13, weight: .medium))
        super.init(frame: CGRect(origin: .zero, size: screen.frame.size))
        wantsLayer = true
        hint.textColor = .white
        hint.alignment = .center
        hint.wantsLayer = true
        hint.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
        hint.layer?.cornerRadius = 8
        addSubview(hint)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func layout() {
        super.layout()
        let size = hint.intrinsicContentSize
        let width = size.width + 28
        hint.frame = CGRect(x: ((bounds.width - width) / 2).rounded(), y: bounds.height - 90, width: width, height: size.height + 12)
    }

    private var selection: CGRect? {
        guard let start, let current else { return nil }
        return CGRect(x: min(start.x, current.x), y: min(start.y, current.y),
                      width: abs(start.x - current.x), height: abs(start.y - current.y))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.22).setFill()
        bounds.fill()
        guard let selection, selection.width > 0, selection.height > 0 else { return }
        NSColor.clear.setFill()
        selection.fill(using: .copy)
        theme.accent.setStroke()
        let path = NSBezierPath(rect: selection.insetBy(dx: 0.5, dy: 0.5))
        path.lineWidth = 1
        path.stroke()
    }

    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil)
        current = start
        window?.makeKey()
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        current = convert(event.locationInWindow, from: nil)
        hint.isHidden = true
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        current = convert(event.locationInWindow, from: nil)
        guard let selection, selection.width >= 8, selection.height >= 8 else {
            onFinish?(QuickRailSelection(screen: screen, rect: nil))
            return
        }
        let global = selection.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        onFinish?(QuickRailSelection(screen: screen, rect: global))
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onFinish?(nil) } else { super.keyDown(with: event) }
    }

    override func cancelOperation(_ sender: Any?) {
        onFinish?(nil)
    }
}
