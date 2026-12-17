import Foundation

/// Files read from a Mac to hand to the share sheet: each in its own folder
/// under one temporary folder, protected while the device is locked, named
/// only by a safe last path component, and swept at launch in case the
/// share sheet never finished.
public enum SharedFiles {
    /// The folder every shared file goes in, below `temporary`.
    public static func root(in temporary: URL = FileManager.default.temporaryDirectory) -> URL {
        temporary.appendingPathComponent("Share", isDirectory: true)
    }

    /// `path`'s file name, without separators, control characters or a
    /// leading dot, so it can't leave its folder or hide.
    public static func safeName(_ path: String) -> String {
        let last = (path as NSString).lastPathComponent
        var name = String(String.UnicodeScalarView(last.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0 != "/" && $0 != ":" && $0 != "\\"
        }))
        while name.hasPrefix(".") { name.removeFirst() }
        name = name.trimmingCharacters(in: .whitespaces)
        if name.utf8.count > 200 {
            let ext = (name as NSString).pathExtension
            let stem = String((name as NSString).deletingPathExtension.prefix(150))
            name = ext.isEmpty ? stem : "\(stem).\(ext.prefix(40))"
        }
        return name.isEmpty ? "File" : name
    }

    /// Writes `data` as `path`'s file in a new folder of its own; returns
    /// both, the folder to delete once shared.
    public static func write(_ data: Data, path: String, root: URL = root()) throws -> (folder: URL, file: URL) {
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(safeName(path), isDirectory: false)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        return (folder, file)
    }

    /// Deletes every file a share left behind.
    public static func sweep(root: URL = root()) {
        try? FileManager.default.removeItem(at: root)
    }
}
