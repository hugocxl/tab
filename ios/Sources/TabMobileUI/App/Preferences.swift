import Observation
import TabCommon
import TabProtocol
import UIKit
import UniformTypeIdentifiers

/// The person's terminal settings, kept in user defaults.
@MainActor
@Observable
final class Preferences {
    static let shared = Preferences()

    @ObservationIgnored private let defaults: UserDefaults

    var fontSize: CGFloat {
        didSet { defaults.set(Double(fontSize), forKey: "terminal.fontSize") }
    }

    var darkTheme: String {
        didSet { defaults.set(darkTheme, forKey: "terminal.darkTheme"); schemes = [:] }
    }

    var lightTheme: String {
        didSet { defaults.set(lightTheme, forKey: "terminal.lightTheme"); schemes = [:] }
    }

    /// Light or dark for the whole app, or whatever the device uses.
    enum Appearance: String, CaseIterable {
        case system, light, dark

        var title: String {
            switch self {
            case .system: "System"
            case .light: "Light"
            case .dark: "Dark"
            }
        }

        var style: UIUserInterfaceStyle {
            switch self {
            case .system: .unspecified
            case .light: .light
            case .dark: .dark
            }
        }
    }

    var appearance: Appearance {
        didSet { defaults.set(appearance.rawValue, forKey: "appearance") }
    }

    /// The on-screen keys above the system keyboard: a full grid, or one row.
    enum KeyboardLayout: String, CaseIterable {
        case full, compact

        var title: String {
            switch self {
            case .full: "Full"
            case .compact: "Compact"
            }
        }
    }

    var keyboardLayout: KeyboardLayout {
        didSet { defaults.set(keyboardLayout.rawValue, forKey: "terminal.keyboardLayout") }
    }

    /// The tab list groups its cards under their repositories, as the desktop
    /// sidebar's Repositories layout does, instead of one Open Tabs list.
    var groupsByRepository: Bool {
        didSet { defaults.set(groupsByRepository, forKey: "tabs.groupsByRepository") }
    }

    /// Repositories whose tabs the grouped list hides under their header.
    var collapsedRepositories: Set<RepositoryId> {
        didSet { defaults.set(collapsedRepositories.map(\.uuid.uuidString), forKey: "tabs.collapsedRepositories") }
    }

    /// Whether a terminal program may set the clipboard (OSC 52). Off by
    /// default: any output, such as a file a program prints, could replace
    /// what the person copied.
    var terminalClipboardWrite: Bool {
        didSet { defaults.set(terminalClipboardWrite, forKey: Self.terminalClipboardWriteKey) }
    }

    static let terminalClipboardWriteKey = "terminal.clipboardWrite"

    @ObservationIgnored private var schemes: [String: ColorScheme] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.double(forKey: "terminal.fontSize")
        fontSize = stored > 0 ? CGFloat(stored) : (UIDevice.current.userInterfaceIdiom == .pad ? 14 : 12)
        darkTheme = defaults.string(forKey: "terminal.darkTheme") ?? ThemeCatalog.defaultDark
        lightTheme = defaults.string(forKey: "terminal.lightTheme") ?? ThemeCatalog.defaultLight
        appearance = defaults.string(forKey: "appearance").flatMap(Appearance.init) ?? .system
        keyboardLayout = defaults.string(forKey: "terminal.keyboardLayout").flatMap(KeyboardLayout.init)
            ?? (UIDevice.current.userInterfaceIdiom == .pad ? .compact : .full)
        groupsByRepository = defaults.bool(forKey: "tabs.groupsByRepository")
        collapsedRepositories = Set((defaults.stringArray(forKey: "tabs.collapsedRepositories") ?? [])
            .compactMap(UUID.init(uuidString:)).map(RepositoryId.init(uuid:)))
        terminalClipboardWrite = defaults.bool(forKey: Self.terminalClipboardWriteKey)
    }

    /// The terminal colors for the appearance, read from the bundled theme file.
    func scheme(dark: Bool) -> ColorScheme {
        let name = dark ? darkTheme : lightTheme
        if let cached = schemes[name] { return cached }
        let fallback = dark ? ThemeCatalog.defaultDark : ThemeCatalog.defaultLight
        let scheme = [name, fallback].lazy.compactMap(TabTheme.scheme(named:)).first ?? ColorScheme()
        schemes[name] = scheme
        return scheme
    }

    /// Every bundled theme name, for Settings.
    static let themeNames: [String] = {
        guard let directory = ThemeCatalog.bundledDirectory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        let own = [ThemeCatalog.defaultDark, ThemeCatalog.defaultLight]
        return own + names.filter { !$0.hasPrefix(".") && !own.contains($0) }.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }()
}

/// Text a terminal program copies with OSC 52, taken only when the person
/// allowed it, and kept on this device rather than shared through Universal
/// Clipboard.
enum TerminalClipboard {
    /// Writes `text` to `pasteboard` when `allowed`; returns whether it did.
    @discardableResult
    static func write(_ text: String, allowed: Bool, to pasteboard: UIPasteboard) -> Bool {
        guard allowed else { return false }
        pasteboard.setItems([[UTType.utf8PlainText.identifier: text]], options: [.localOnly: true])
        return true
    }
}
