import Foundation

/// Versions 0.200 to 0.204 saved the catalog and the tabs with `repository` where every
/// other version writes `project`. Their files are read by putting the names back.
enum RenamedKeys {
    private static let keys = ["repositories": "projects", "repository": "project"]

    /// `data` with the saved names, or `data` itself when it never had the renamed ones.
    static func restore(_ data: Data) -> Data {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any], root["repositories"] != nil,
              let restored = try? JSONSerialization.data(withJSONObject: restore(root))
        else { return data }
        return restored
    }

    private static func restore(_ value: Any) -> Any {
        if let list = value as? [Any] { return list.map(restore) }
        guard let object = value as? [String: Any] else { return value }
        var result: [String: Any] = [:]
        for (key, value) in object { result[keys[key] ?? key] = restore(value) }
        return result
    }
}
