import AppKit
import TabCore

extension ChromeIcon {
    /// A cached template image on a square canvas `size` points on a side.
    @MainActor
    public func image(size: CGFloat = Metrics.glyph) -> NSImage? {
        let key = "\(rawValue)-\(size)"
        if let cached = Self.images[key] { return cached }
        guard let source = SFSymbol.image(symbolName, pointSize: size), source.size.width > 0, source.size.height > 0 else { return nil }
        let fit = min(size / source.size.width, size / source.size.height)
        let fitted = NSSize(width: source.size.width * fit, height: source.size.height * fit)
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            source.draw(in: NSRect(x: (rect.width - fitted.width) / 2, y: (rect.height - fitted.height) / 2,
                                   width: fitted.width, height: fitted.height))
            return true
        }
        image.isTemplate = true
        Self.images[key] = image
        return image
    }

    @MainActor private static var images: [String: NSImage] = [:]
}
