import Foundation

/// Hues for Tab's colorful icons: file types, providers, Git hosts and command brands.
public enum IconHue: String, CaseIterable, Sendable {
    case gray, red, vermilion, orange, yellow, green, mint, teal, cyan, blue, indigo, purple, pink, brown

    /// `0xRRGGBB` on light themes: shade 600, with neutral gray using shade 800.
    public var lightHex: UInt32 {
        switch self {
        case .gray: return 0x6c6c71
        case .red: return 0xd52c36
        case .vermilion: return 0xd5512f
        case .orange: return 0xd47628
        case .yellow: return 0xd5a910
        case .green: return 0x199f43
        case .mint: return 0x16a994
        case .teal: return 0x17a5af
        case .cyan: return 0x1ca1c7
        case .blue: return 0x1a85d4
        case .indigo: return 0x693acf
        case .purple: return 0xa631be
        case .pink: return 0xd32a61
        case .brown: return 0x956b4f
        }
    }

    /// `0xRRGGBB` on dark themes: shade 400.
    public var darkHex: UInt32 {
        switch self {
        case .gray: return 0xadadb1
        case .red: return 0xff6762
        case .vermilion: return 0xff8c5b
        case .orange: return 0xffa359
        case .yellow: return 0xffd452
        case .green: return 0x5ecc71
        case .mint: return 0x61d5c0
        case .teal: return 0x64d1db
        case .cyan: return 0x68cdf2
        case .blue: return 0x69b1ff
        case .indigo: return 0x9d6afb
        case .purple: return 0xd568ea
        case .pink: return 0xff678d
        case .brown: return 0xc3987b
        }
    }

    /// The hue for a light or dark theme.
    public func color(light: Bool) -> RGBColor { RGBColor(light ? lightHex : darkHex) }

    /// The hue as `#rrggbb` for a light or dark theme.
    public func hex(light: Bool) -> String { color(light: light).hex }
}
