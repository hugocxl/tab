import Foundation

/// Checks what clients name before it reaches `simctl`, `devicectl`, `adb`
/// or the emulator as an argument: nothing may read as an option, and URLs
/// may not reach local files or Android's intent and content providers.
public enum SimulatorArguments {
    /// A simulator's UDID, as CoreSimulator writes it.
    public static func udid(_ value: String) throws -> String {
        guard UUID(uuidString: value) != nil else { throw invalid("simulator UDID") }
        return value
    }

    /// An iOS app's bundle identifier: letters, digits, `.`, `-` and `_`,
    /// starting with a letter or digit.
    public static func bundleID(_ value: String) throws -> String {
        guard value.utf8.count <= 255, let first = value.unicodeScalars.first, isAlphanumeric(first),
              value.unicodeScalars.allSatisfy({ isAlphanumeric($0) || $0 == "." || $0 == "-" || $0 == "_" }) else {
            throw invalid("bundle identifier")
        }
        return value
    }

    /// An Android package name: two or more dot-separated Java identifiers
    /// of ASCII letters, digits and `_`, each starting with a letter.
    public static func androidPackage(_ value: String) throws -> String {
        let segments = value.split(separator: ".", omittingEmptySubsequences: false)
        guard value.utf8.count <= 255, segments.count >= 2, segments.allSatisfy({ segment in
            guard let first = segment.unicodeScalars.first, isLetter(first) else { return false }
            return segment.unicodeScalars.allSatisfy { isAlphanumeric($0) || $0 == "_" }
        }) else { throw invalid("package name") }
        return value
    }

    /// An Android Virtual Device's name, as `emulator -avd` takes it.
    public static func avdName(_ value: String) throws -> String {
        guard !value.isEmpty, value.utf8.count <= 255, let first = value.unicodeScalars.first, isAlphanumeric(first),
              value.unicodeScalars.allSatisfy({ isAlphanumeric($0) || $0 == "." || $0 == "-" || $0 == "_" }) else {
            throw invalid("virtual device name")
        }
        return value
    }

    /// A path on this Mac, expanded from `~`, that can't read as an option.
    public static func path(_ value: String) throws -> String {
        let expanded = (value as NSString).expandingTildeInPath
        guard !expanded.isEmpty, !expanded.hasPrefix("-"), !hasControl(expanded) else { throw invalid("path") }
        return expanded
    }

    /// Schemes a simulator never opens: local files on this Mac, and on
    /// Android, intents and content providers that reach other apps' data.
    static let blockedSchemes: Set<String> = ["file", "content", "intent", "android-app"]

    /// A URL to open in a simulator: it has a scheme, which isn't blocked,
    /// and nothing in it reads as an option or breaks a line.
    public static func url(_ value: String) throws -> String {
        guard !value.hasPrefix("-"), !hasControl(value), let url = URL(string: value),
              let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { throw invalid("URL") }
        guard !blockedSchemes.contains(scheme) else {
            throw SimulatorArgumentError(message: "Simulators can't open \(scheme): URLs")
        }
        return value
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
    }

    private static func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        isLetter(scalar) || ("0"..."9").contains(scalar)
    }

    private static func hasControl(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    private static func invalid(_ what: String) -> SimulatorArgumentError {
        SimulatorArgumentError(message: "That isn't a valid \(what)")
    }
}

/// A client named something a simulator tool would misread.
public struct SimulatorArgumentError: Error, Equatable, CustomStringConvertible {
    public var message: String
    public var description: String { message }
}
