import Icons
import TabCommon
import TabProtocol
import UIKit

/// Draws Tab's icons (`AppIcon`, shared with the Mac) as the Mac does: SF
/// Symbols for every UI glyph, @hugocxl/icons only for AI provider logos
/// (`AgentLogo`) and file-type icons (`FileIcon`). Signature marks keep their
/// theme hue; UI glyphs are templates that take the caller's tint.
extension AppIcon {
    /// The SF Symbol, unsized, for menus, bar buttons and button configurations.
    public var systemImage: UIImage? { UIImage(systemName: symbolName) }

    /// The artwork as a template image at its own aspect ratio, for an image
    /// view to tint and fit. SF Symbols are drawn at `pointSize`.
    public func template(_ artwork: Artwork = .stroke, pointSize: CGFloat = 17) -> UIImage? {
        switch artwork {
        case .stroke:
            return UIImage(systemName: symbolName,
                           withConfiguration: UIImage.SymbolConfiguration(pointSize: max(pointSize, 1), weight: .regular))
        case .mark: return StrokeIcon(rawValue: strokeName)?.uiImage ?? Icon(rawValue: duotoneName)?.uiImage
        case .duotone: return Icon(rawValue: duotoneName)?.uiImage
        }
    }

    /// The mark's color: its signature hue, else `plain`.
    public func color(plain: UIColor = TabTheme.fgMuted) -> UIColor {
        signatureHue?.uiColor ?? plain
    }

    /// The icon fitted to `side * scale` and centered on a square `side`
    /// points wide: signature marks in their hue for light and dark, UI
    /// glyphs as templates for the caller to tint. For menus, list cells and
    /// other places that take a finished image.
    @MainActor
    public func image(side: CGFloat, scale: CGFloat = 1, artwork: Artwork = .stroke) -> UIImage? {
        if let hue = signatureHue { return image(side: side, scale: scale, artwork: artwork, hue: hue) }
        return fitted(side: side, scale: scale, artwork: artwork)?.withRenderingMode(.alwaysTemplate)
    }

    /// The icon in `hue`, whatever its signature hue, such as a command's
    /// tool glyph in the terminal's green.
    @MainActor
    public func image(side: CGFloat, scale: CGFloat = 1, artwork: Artwork = .stroke, hue: IconHue) -> UIImage? {
        tinted(side: side, scale: scale, artwork: artwork, color: hue.uiColor, cacheKey: "hue-" + hue.rawValue)
    }

    /// The icon filled with `color`, resolved for light and dark and the
    /// window's themes, so a dynamic color makes an image that follows them.
    @MainActor
    public func image(side: CGFloat, scale: CGFloat = 1, artwork: Artwork = .stroke, color: UIColor) -> UIImage? {
        tinted(side: side, scale: scale, artwork: artwork, color: color, cacheKey: nil)
    }

    @MainActor
    private func tinted(side: CGFloat, scale: CGFloat, artwork: Artwork, color: UIColor, cacheKey: String?) -> UIImage? {
        let current = UITraitCollection.current
        let themes = current[TabTheme.ThemesTrait.self]
        let style: UIUserInterfaceStyle = current.userInterfaceStyle == .dark ? .dark : .light
        let key = cacheKey.map { "\($0)-\(artwork.rawValue)-\(rawValue)-\(side)-\(scale)-\(themes.dark)-\(themes.light)" }
        if let key, let asset = IconImageCache.assets[key] { return asset.image(with: traits(style, themes: themes)) }
        guard let template = fitted(side: side, scale: scale, artwork: artwork)?.withRenderingMode(.alwaysTemplate) else { return nil }
        // Each appearance is drawn at the screen's scale and registered for
        // it, so the asset hands back points, not pixels.
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = Self.displayScale
        let asset = UIImageAsset()
        for appearance in [UIUserInterfaceStyle.light, .dark] {
            let traits = traits(appearance, themes: themes)
            let tinted = template.withTintColor(color.resolvedColor(with: traits), renderingMode: .alwaysOriginal)
            let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
                tinted.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
            }
            asset.register(image, with: traits)
        }
        if let key { IconImageCache.assets[key] = asset }
        return asset.image(with: traits(style, themes: themes))
    }

    /// The artwork drawn fitted and centered on its square canvas.
    @MainActor
    private func fitted(side: CGFloat, scale: CGFloat, artwork: Artwork) -> UIImage? {
        let key = "fitted-\(artwork.rawValue)-\(rawValue)-\(side)-\(scale)"
        if let cached = IconImageCache.images[key] { return cached }
        guard let source = template(artwork, pointSize: side * scale), source.size.width > 0, source.size.height > 0 else { return nil }
        let fit = min(side * scale / source.size.width, side * scale / source.size.height)
        let size = CGSize(width: source.size.width * fit, height: source.size.height * fit)
        let rect = CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height)
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = Self.displayScale
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            source.withTintColor(.black, renderingMode: .alwaysOriginal).draw(in: rect)
        }
        IconImageCache.images[key] = image
        return image
    }

    @MainActor
    private static var displayScale: CGFloat {
        let scale = UITraitCollection.current.displayScale
        return scale > 0 ? scale : 3
    }

    @MainActor
    private func traits(_ style: UIUserInterfaceStyle, themes: TabTheme.Themes) -> UITraitCollection {
        UITraitCollection { traits in
            traits.userInterfaceStyle = style
            traits.displayScale = Self.displayScale
            traits[TabTheme.ThemesTrait.self] = themes
        }
    }
}

extension ChromeIcon {
    /// The SF Symbol, unsized, for menus, bar buttons and button configurations.
    public var systemImage: UIImage? { UIImage(systemName: symbolName) }
}

@MainActor
private enum IconImageCache {
    static var images: [String: UIImage] = [:]
    /// Finished images in a hue, by hue, size and themes.
    static var assets: [String: UIImageAsset] = [:]
}

/// Provider logos from @hugocxl/icons, in the provider's theme hue, as the
/// Mac's `AgentLogo` draws them.
public enum AgentLogo {
    /// The provider's logo, or a generic agent mark for one Tab doesn't know.
    @MainActor
    public static func image(_ provider: AgentProvider, side: CGFloat, scale: CGFloat = 1) -> UIImage? {
        provider.mark.image(side: side, scale: scale, artwork: .mark)
    }

    /// The logo of conversations of `provider`'s kind.
    @MainActor
    public static func image(_ provider: AgentChatProvider, side: CGFloat, scale: CGFloat = 1) -> UIImage? {
        image(provider.activityProvider, side: side, scale: scale)
    }

    /// A configured provider's logo, with a dot of its accent color in the
    /// corner when it has one, so several accounts of one kind tell apart.
    @MainActor
    public static func image(_ provider: AgentProviderConfig, side: CGFloat, scale: CGFloat = 1) -> UIImage? {
        let logo = image(provider.kind, side: side, scale: scale)
        guard let logo, let accent = provider.accentColor.flatMap(RGBColor.init(hex:)) else { return logo }
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = logo.scale
        return UIGraphicsImageRenderer(size: logo.size, format: format).image { _ in
            logo.draw(at: .zero)
            let dot = (logo.size.width * 0.4).rounded()
            UIColor(accent).setFill()
            UIBezierPath(ovalIn: CGRect(x: logo.size.width - dot, y: logo.size.height - dot, width: dot, height: dot)).fill()
        }
    }
}

/// File-type icons from @hugocxl/icons, by the shared `FileTypeIcon` rules,
/// as the Mac's `FileIcon` draws them.
public enum FileIcon {
    /// The icon for a file or folder at `path` in its file type's hue.
    /// Explorer file trees pass `.duotone` artwork; everything else the default.
    @MainActor
    public static func image(for path: String, isDirectory: Bool = false, isExpanded: Bool = false, mimeType: String? = nil,
                             side: CGFloat = 16, scale: CGFloat = 1, artwork: AppIcon.Artwork = .mark) -> UIImage? {
        let resolved = isDirectory ? FileTypeIcon.folder(expanded: isExpanded) : FileTypeIcon.resolve(path, mimeType: mimeType)
        return resolved.icon.image(side: side, scale: scale, artwork: artwork, hue: resolved.hue)
    }
}
