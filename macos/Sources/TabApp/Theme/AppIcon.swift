import AppKit
import SwiftUI
import TabCore
import TabProtocol
import Icons

/// Draws Tab's icons (`AppIcon`, shared with the iPhone and iPad app): SF Symbols for
/// the UI, @hugocxl/icons for provider logos and file-type icons. Signature marks
/// carry their theme hue; UI templates inherit the caller's tint.
extension AppIcon {
    /// Draws signature marks in their theme hue; UI glyphs remain templates.
    @MainActor
    public func image(size: CGFloat = Metrics.glyph, scale: CGFloat = 1, theme: AppTheme,
                      artwork: Artwork = .stroke) -> NSImage? {
        if let hue = signatureHue { return image(size: size, scale: scale, hue: hue, theme: theme, artwork: artwork) }
        return image(size: size, scale: scale, artwork: artwork)
    }

    /// Applies a contextual tint only to UI glyphs, preserving signature colors.
    @MainActor
    public func image(size: CGFloat, scale: CGFloat = 1, theme: AppTheme, tint: NSColor) -> NSImage? {
        if signatureHue != nil { return image(size: size, scale: scale, theme: theme) }
        return image(size: size, scale: scale, color: tint)
    }

    /// The glyph from the chosen source, sized for `pointSize` when it is an SF Symbol.
    private func source(_ artwork: Artwork, pointSize: CGFloat) -> NSImage? {
        switch artwork {
        case .stroke: return SFSymbol.image(symbolName, pointSize: pointSize)
        case .mark: return StrokeIcon(rawValue: strokeName)?.nsImage ?? Icon(rawValue: duotoneName)?.nsImage
        case .duotone: return Icon(rawValue: duotoneName)?.nsImage
        }
    }

    /// A template image on a square canvas `size` points on a side, with the
    /// glyph fitted to `size * scale` and centered, so wide and narrow icons
    /// lay out like the square ones.
    @MainActor
    public func image(size: CGFloat = Metrics.glyph, scale: CGFloat = 1, artwork: Artwork = .stroke) -> NSImage? {
        let key = "template-\(artwork.rawValue)-\(rawValue)-\(size)-\(scale)"
        if let cached = IconCache.images[key] { return cached }
        guard let source = source(artwork, pointSize: size * scale), source.size.width > 0, source.size.height > 0 else { return nil }
        let fit = min(size * scale / source.size.width, size * scale / source.size.height)
        let fitted = NSSize(width: source.size.width * fit, height: source.size.height * fit)
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            source.draw(in: NSRect(x: (rect.width - fitted.width) / 2, y: (rect.height - fitted.height) / 2,
                                   width: fitted.width, height: fitted.height))
            return true
        }
        image.isTemplate = true
        IconCache.images[key] = image
        return image
    }

    /// A non-template image filled with `color`, preserving the symbol's opacity.
    @MainActor
    public func image(size: CGFloat, scale: CGFloat = 1, color: NSColor, artwork: Artwork = .stroke) -> NSImage? {
        let resolved = color.usingColorSpace(.sRGB) ?? color
        let key = "tinted-\(artwork.rawValue)-\(rawValue)-\(size)-\(scale)-\(resolved)"
        if let cached = IconCache.images[key] { return cached }
        guard let source = image(size: size, scale: scale, artwork: artwork) else { return nil }
        let tinted = NSImage(size: source.size, flipped: false) { rect in
            source.draw(in: rect)
            resolved.setFill()
            rect.fill(using: .sourceIn)
            return true
        }
        tinted.isTemplate = false
        IconCache.images[key] = tinted
        return tinted
    }

    /// A non-template image in the chosen theme hue.
    @MainActor
    public func image(size: CGFloat, scale: CGFloat = 1, hue: AppTheme.IconHue, theme: AppTheme,
                      artwork: Artwork = .stroke) -> NSImage? {
        guard let hex = UInt32(theme.iconHex(hue).dropFirst(), radix: 16) else { return nil }
        return image(size: size, scale: scale, color: NSColor(hex: hex), artwork: artwork)
    }
}

extension SwiftUI.Image {
    /// Signature marks keep their theme color; UI glyphs accept foreground styling.
    @MainActor
    public init(_ icon: AppIcon, size: CGFloat = 16) {
        self.init(icon, size: size, theme: .shared)
    }

    /// A Tab Icon drawn with an explicitly supplied app theme.
    @MainActor
    public init(_ icon: AppIcon, size: CGFloat = 16, theme: AppTheme) {
        self = Image(nsImage: icon.image(size: size, theme: theme) ?? NSImage())
            .renderingMode(icon.signatureHue == nil ? .template : .original)
    }
}

@MainActor
private enum IconCache {
    static var images: [String: NSImage] = [:]
    static var ink: [ObjectIdentifier: NSRect] = [:]
}

extension NSImage {
    /// The part of the image that is drawn, in its own points: glyphs leave
    /// uneven margins, which matters when spacing them by what is visible.
    @MainActor
    var inkBounds: NSRect {
        if let cached = IconCache.ink[ObjectIdentifier(self)] { return cached }
        let scale = 4
        let width = Int(ceil(size.width)) * scale, height = Int(ceil(size.height)) * scale
        var bounds = NSRect(origin: .zero, size: size)
        if width > 0, height > 0, let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32
        ), let data = rep.bitmapData {
            rep.size = NSSize(width: ceil(size.width), height: ceil(size.height))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            draw(in: NSRect(origin: .zero, size: size))
            NSGraphicsContext.restoreGraphicsState()
            var minX = width, maxX = -1, minY = height, maxY = -1
            for y in 0..<height {
                for x in 0..<width where data[(y * width + x) * 4 + 3] > 76 {
                    minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                }
            }
            if maxX >= 0 {
                let unit = 1 / CGFloat(scale)
                // Bitmap rows run top down; the image's points run bottom up.
                bounds = NSRect(x: CGFloat(minX) * unit, y: size.height - CGFloat(maxY + 1) * unit,
                                width: CGFloat(maxX + 1 - minX) * unit, height: CGFloat(maxY + 1 - minY) * unit)
            }
        }
        IconCache.ink[ObjectIdentifier(self)] = bounds
        return bounds
    }
}

/// Provider logos from @hugocxl/icons, colored in the provider's theme hue.
public enum AgentLogo {
    /// The provider's mark on a 64-point square canvas, including a generic
    /// agent mark for unknown providers.
    @MainActor
    public static func image(for provider: AgentProvider, lightBackground: Bool) -> NSImage? {
        image(for: provider, size: 64, theme: AppTheme.shared)
    }

    /// The provider's logo at `size` in `theme`.
    @MainActor
    public static func image(for provider: AgentProvider, size: CGFloat, theme: AppTheme) -> NSImage? {
        mark(provider).image(size: size, theme: theme, artwork: .mark)
    }

    /// A configured provider's mark, with a dot of its accent color in the corner when it has one,
    /// so several accounts of one kind tell apart.
    @MainActor
    public static func image(for provider: AgentProviderConfig, lightBackground: Bool) -> NSImage? {
        let logo = image(for: provider.kind.activityProvider, lightBackground: lightBackground)
        guard let logo, let accent = provider.accentColor.flatMap(RGBColor.init(hex:))?.nsColor else { return logo }
        return NSImage(size: logo.size, flipped: false) { rect in
            logo.draw(in: rect)
            let side = (rect.width * 0.4).rounded()
            accent.setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.maxX - side, y: rect.minY, width: side, height: side)).fill()
            return true
        }
    }

    /// A configured provider's mark at menu-item size.
    @MainActor
    static func menuImage(for provider: AgentProviderConfig, lightBackground: Bool) -> NSImage? {
        // Copy, since the unaccented mark is the shared cached image.
        guard let image = image(for: provider, lightBackground: lightBackground)?.copy() as? NSImage else { return nil }
        image.size = NSSize(width: 16, height: 16)
        image.isTemplate = false
        return image
    }

    /// The provider's mark; draw it with `.mark` artwork.
    public static func mark(_ provider: AgentProvider) -> AppIcon { provider.mark }
}
