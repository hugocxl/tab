import Foundation
import TabCore

/// One browser pane's unsent notes, saved in a folder of the browser's data
/// so they outlive page loads and restarts until they are sent or cleared.
@MainActor
final class BrowserAnnotationStore {
    /// What fits an agent's message comfortably.
    static let maxNotes = 20
    static let maxDrawings = 6

    private(set) var notes: [BrowserAnnotation] = []
    var onChange: (() -> Void)?
    /// Set when saving fails, so the user hears of it once.
    var onError: ((Error) -> Void)?
    let folder: URL
    private var file: URL { folder.appendingPathComponent("notes.json") }

    static func folder(root: URL, pane: String) -> URL {
        let name = pane.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return root.appendingPathComponent("annotations", isDirectory: true).appendingPathComponent(name, isDirectory: true)
    }

    init(folder: URL) {
        self.folder = folder
        guard let data = try? Data(contentsOf: file) else { return }
        guard let saved = try? JSONDecoder().decode([BrowserAnnotation].self, from: data) else {
            // Kept aside rather than overwritten by the next note.
            try? FileManager.default.moveItem(at: file, to: folder.appendingPathComponent("notes.unreadable-\(UUID().uuidString).json"))
            return
        }
        notes = Array(saved.prefix(Self.maxNotes))
    }

    /// Why another note, or drawing, doesn't fit; `nil` when it does.
    func refusal(drawing: Bool = false) -> String? {
        if notes.count >= Self.maxNotes { return "A page holds at most \(Self.maxNotes) notes. Send or remove some first." }
        if drawing, notes.filter({ $0.drawing != nil }).count >= Self.maxDrawings {
            return "At most \(Self.maxDrawings) drawings fit a message. Send or remove some first."
        }
        return nil
    }

    func add(_ note: BrowserAnnotation) {
        guard refusal(drawing: note.drawing != nil) == nil else { return }
        var note = note
        note.note = BrowserPageText.clamp(note.note, BrowserAnnotation.noteLimit)
        notes.append(note)
        save()
    }

    /// Adds a drawing over the page at `url`, writing its picture first.
    func addDrawing(_ picture: Data, type: String, url: String) throws -> BrowserAnnotation {
        if let refusal = refusal(drawing: true) { throw ModelError(refusal) }
        var note = BrowserAnnotation(url: url, note: "")
        let name = "\(note.id).\(type)"
        try makeFolder()
        try write(picture, to: folder.appendingPathComponent(name))
        note.drawing = name
        add(note)
        return note
    }

    func update(_ id: String, note: String) {
        guard let index = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[index].note = BrowserPageText.clamp(note, BrowserAnnotation.noteLimit)
        save()
    }

    func remove(_ id: String) {
        remove { $0.id == id }
    }

    /// Removes what was delivered: a note changed since it was sent stays.
    func removeDelivered(_ sent: [BrowserAnnotation]) {
        remove { sent.contains($0) }
    }

    func clear() {
        remove { _ in true }
    }

    func picture(of note: BrowserAnnotation) -> URL? {
        note.drawing.map { folder.appendingPathComponent(($0 as NSString).lastPathComponent) }
    }

    /// Forgets everything, once the pane is closed.
    static func delete(root: URL, pane: String) {
        try? FileManager.default.removeItem(at: folder(root: root, pane: pane))
    }

    private func remove(where matches: (BrowserAnnotation) -> Bool) {
        let gone = notes.filter(matches)
        guard !gone.isEmpty else { return }
        notes.removeAll { note in gone.contains { $0.id == note.id } }
        for picture in gone.compactMap(picture) { try? FileManager.default.removeItem(at: picture) }
        save()
    }

    private func save() {
        do {
            if notes.isEmpty {
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            } else {
                try makeFolder()
                try write(try JSONEncoder().encode(notes), to: file)
            }
        } catch {
            onError?(error)
        }
        onChange?()
    }

    private func makeFolder() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
