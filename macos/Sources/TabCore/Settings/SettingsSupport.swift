import Foundation

/// A settings problem, naming the setting it is about.
public struct SettingsError: Error, Equatable, CustomStringConvertible, LocalizedError {
    /// The setting, such as `keymap.split_right` or a file path.
    public let key: String
    /// What is wrong with it.
    public let message: String

    /// A problem with the setting `key`, explained by `message`.
    public init(_ key: String, _ message: String) {
        self.key = key
        self.message = message
    }

    /// The setting and the problem, as `key: message`.
    public var description: String { "\(key): \(message)" }
    /// The setting and the problem, for the person.
    public var errorDescription: String? { description }
}

extension KeyedDecodingContainer {
    /// The value at `key`, or `fallback` when the key is missing or null.
    /// Present values of the wrong type still fail.
    func value<T: Decodable>(_ key: Key, _ fallback: @autoclosure () -> T) throws -> T {
        try decodeIfPresent(T.self, forKey: key) ?? fallback()
    }
}

/// How settings files are written: pretty, with sorted keys, so hand edits
/// and diffs stay readable.
enum SettingsJSON {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        var data = try encoder().encode(value)
        data.append(0x0A)
        return data
    }

    /// `value` as a JSON object tree.
    static func object<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: encoder().encode(value), options: [.fragmentsAllowed])
    }

    static func decode<T: Decodable>(_ type: T.Type, from object: Any) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed])
        return try JSONDecoder().decode(type, from: data)
    }

    /// A readable reason a decode failed, naming the field.
    static func describe(_ error: Error) -> String {
        guard let error = error as? DecodingError else { return error.localizedDescription }
        func path(_ context: DecodingError.Context) -> String {
            context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
        }
        switch error {
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            return "\(path(context)): \(context.debugDescription)"
        case .keyNotFound(let key, let context):
            let prefix = path(context)
            return "\(prefix.isEmpty ? "" : prefix + ".")\(key.stringValue) is missing"
        case .dataCorrupted(let context):
            let prefix = path(context)
            let underlying = (context.underlyingError as NSError?)?.userInfo[NSDebugDescriptionErrorKey] as? String
            let message = underlying ?? context.debugDescription
            return prefix.isEmpty ? message : "\(prefix): \(message)"
        @unknown default:
            return error.localizedDescription
        }
    }
}

/// The names `settings.json` used before the folders Tab works in were called
/// repositories. A file that still has them loads as if it used today's, and
/// is written back with today's.
enum SettingsLegacyNames {
    private static let keymap: [String: String] = {
        var names = [
            "previous_project": "previous_repository", "next_project": "next_repository",
            "add_project": "add_repository", "new_tab_in_project": "new_tab_in_repository",
            "new_agent_in_project": "new_agent_in_repository",
        ]
        for index in 1...9 { names["select_project\(index)"] = "select_repository\(index)" }
        return names
    }()

    static func modernize(_ root: inout [String: Any]) {
        rename(&root, "projects", "repositories")
        section(&root, "appearance") { appearance in
            rename(&appearance, "projectRecent", "repositoryRecent")
            rename(&appearance, "sidebarProjectOrder", "sidebarRepositoryOrder")
            if appearance["sidebarLayout"] as? String == "projects" { appearance["sidebarLayout"] = "repositories" }
        }
        section(&root, "openers") { rename(&$0, "projectTarget", "repositoryTarget") }
        section(&root, "keymap") { bindings in
            for (old, new) in keymap { rename(&bindings, old, new) }
        }
    }

    /// `data` with today's names, or `data` itself when it is not a JSON object.
    static func modernize(_ data: Data) -> Data {
        guard var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return data }
        modernize(&root)
        return (try? JSONSerialization.data(withJSONObject: root)) ?? data
    }

    /// Moves `old` to `new`; a value already under `new` wins.
    private static func rename(_ object: inout [String: Any], _ old: String, _ new: String) {
        guard let value = object.removeValue(forKey: old) else { return }
        if object[new] == nil { object[new] = value }
    }

    private static func section(_ root: inout [String: Any], _ name: String, _ edit: (inout [String: Any]) -> Void) {
        guard var section = root[name] as? [String: Any] else { return }
        edit(&section)
        root[name] = section
    }
}

/// A settings file as a JSON object, edited section by section so values
/// written by hand or by another window since loading are kept.
struct SettingsDocument {
    var root: [String: Any]

    /// The file's object; empty when the file is missing. A file that is not
    /// a JSON object is an error, so it is never overwritten.
    static func read(_ url: URL) throws -> SettingsDocument {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return SettingsDocument(root: [:])
        } catch {
            throw SettingsError(url.path, error.localizedDescription)
        }
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) {
            return SettingsDocument(root: [:])
        }
        guard var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SettingsError(url.path, "is not a valid JSON object")
        }
        SettingsLegacyNames.modernize(&root)
        return SettingsDocument(root: root)
    }

    func write(to url: URL) throws {
        do {
            var data = try JSONSerialization.data(
                withJSONObject: root,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            data.append(0x0A)
            try AtomicFile.write(data, to: url)
        } catch let error as SettingsError {
            throw error
        } catch {
            throw SettingsError(url.path, error.localizedDescription)
        }
    }

    /// Sets each key of `section` to the encoded value's, keeping keys the
    /// value does not have.
    mutating func merge<T: Encodable>(_ section: String, _ value: T) throws {
        guard let values = try SettingsJSON.object(value) as? [String: Any] else {
            throw SettingsError(section, "must be an object")
        }
        var target = root[section] as? [String: Any] ?? [:]
        if root[section] != nil && !(root[section] is [String: Any]) {
            throw SettingsError(section, "must be an object")
        }
        target.merge(values) { _, new in new }
        root[section] = target
    }

    /// Replaces `section` with the encoded value.
    mutating func replace<T: Encodable>(_ section: String, _ value: T) throws {
        root[section] = try SettingsJSON.object(value)
    }
}

/// Reads `url`, first writing `defaults` there when it does not exist.
func readOrCreate(_ url: URL, defaults: () throws -> Data) throws -> Data {
    if let data = try? Data(contentsOf: url) { return data }
    guard !FileManager.default.fileExists(atPath: url.path) else {
        throw SettingsError(url.path, "could not be read")
    }
    let data = try defaults()
    do {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        if descriptor < 0 {
            if errno == EEXIST { return try Data(contentsOf: url) }
            throw posixError(path: url.path)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        return data
    } catch let error as SettingsError {
        throw error
    } catch {
        throw SettingsError(url.path, error.localizedDescription)
    }
}

extension String {
    var hasControlCharacter: Bool {
        unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}
