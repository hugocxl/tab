import CoreGraphics
import Foundation
import ImageIO

/// Decodes images a Mac or an agent sent without trusting their size: the
/// header's dimensions are checked before any pixels are, and only a
/// thumbnail no larger than what is shown is ever decoded, so a tiny file
/// that claims a huge canvas can't exhaust memory.
public enum SafeImage {
    /// The widest or tallest image read, in pixels.
    public static let maxDimension = 16_384
    /// The most pixels an image may have.
    public static let maxPixels = 64_000_000
    /// A repository icon's size, in pixels.
    public static let iconPixelSize = 96
    /// A preview's size, in pixels.
    public static let previewPixelSize = 2048

    /// The image's size as its header says, or nil when it isn't an image.
    public static func pixelSize(_ data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else { return nil }
        return (width, height)
    }

    /// Whether `data` is an image of a size it's safe to decode.
    public static func isAcceptable(_ data: Data) -> Bool {
        guard let size = pixelSize(data) else { return false }
        return accepts(width: size.width, height: size.height)
    }

    /// Whether an image of `width` by `height` pixels is within the limits.
    public static func accepts(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0, width <= maxDimension, height <= maxDimension else { return false }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return !overflow && pixels <= maxPixels
    }

    /// `data` decoded no larger than `maxPixelSize` on its longer side, or
    /// nil when it isn't an image or is too large to read.
    public static func thumbnail(_ data: Data, maxPixelSize: Int) -> CGImage? {
        guard isAcceptable(data),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
