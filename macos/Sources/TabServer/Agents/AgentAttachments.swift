import CoreGraphics
import Foundation
import TabCore
import TabProtocol

/// Only constructed from bytes accepted by the session owner. Never accepts a client path.
internal struct StagedAgentAttachment: Sendable {
    let attachment: AgentChatAttachment
    let url: URL
}

internal enum AgentAttachments {
    static let imageTypes: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp"]
    static let audioTypes: Set<String> = [
        "audio/mpeg", "audio/mp3", "audio/wav", "audio/x-wav", "audio/ogg",
        "audio/aac", "audio/flac", "audio/mp4", "audio/m4a", "audio/x-m4a", "audio/webm",
    ]
    static let maxAudioBytes = 20 * 1024 * 1024

    static func stage(_ attachments: [AgentChatAttachment], root: URL) throws -> [StagedAgentAttachment] {
        try validateForStaging(attachments)
        return try write(attachments, root: root)
    }

    /// The checks `stage` makes before writing anything, cheap enough for the sessions queue.
    static func validateForStaging(_ attachments: [AgentChatAttachment]) throws {
        try AgentChatAttachment.validate(attachments)
        // Reject unsupported native images explicitly instead of silently sending them as text.
        for attachment in attachments where attachment.mimeType.lowercased().hasPrefix("image/") {
            guard imageTypes.contains(attachment.mimeType.lowercased()) else {
                throw AgentRuntimeError("Unsupported image type for \(attachment.name): \(attachment.mimeType). Use PNG, JPEG, GIF or WebP.")
            }
        }
    }

    /// Writes and records `attachments` on a blocking worker, off the sessions queue.
    static func stageOffQueue(_ attachments: [AgentChatAttachment], root: URL) async throws -> [StagedAgentAttachment] {
        guard !attachments.isEmpty else { return [] }
        return try await runBlocking {
            let staged = try write(attachments, root: root)
            try record(staged, root: root)
            extractDocumentText(staged)
            return staged
        }
    }

    static func stageToolImages(_ attachments: [AgentChatAttachment], root: URL) throws -> [StagedAgentAttachment] {
        guard attachments.count <= 8 else { throw AgentRuntimeError("Too many tool images.") }
        for attachment in attachments {
            try attachment.descriptor.validate()
            guard imageTypes.contains(attachment.mimeType), attachment.data.count <= AgentChatAttachment.maxPayloadBytes else {
                throw AgentRuntimeError("Invalid tool image.")
            }
        }
        return try write(attachments, root: root)
    }

    /// Writes the text sidecar of each office document, notebook or book among `staged`,
    /// which an agent reads in its place; blocks, so call it off the sessions queue.
    static func extractDocumentText(_ staged: [StagedAgentAttachment]) {
        let documents = staged.filter { AgentDocumentText.handles($0.url) }
        guard !documents.isEmpty else { return }
        DispatchQueue.concurrentPerform(iterations: documents.count) { AgentDocumentText.ensure(documents[$0].url) }
    }

    private static func write(_ attachments: [AgentChatAttachment], root: URL) throws -> [StagedAgentAttachment] {
        guard !attachments.isEmpty else { return [] }
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        do {
            return try attachments.map { attachment in
                // Neither the supplied ID nor name can select a filesystem location.
                let ext = (attachment.name as NSString).pathExtension
                let safeExtension = !ext.isEmpty && ext.count <= 16 && ext.utf8.allSatisfy {
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                } ? "." + ext : ""
                let url = directory.appendingPathComponent(UUID().uuidString + safeExtension)
                try attachment.data.write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                return StagedAgentAttachment(attachment: attachment, url: url)
            }
        } catch {
            // Only remove this request's fresh directory; previously sent files remain resumable.
            try? FileManager.default.removeItem(at: directory)
            throw AgentRuntimeError("Could not stage attachments: \(error.localizedDescription)")
        }
    }

    private struct Record: Codable {
        let descriptor: AgentChatAttachmentDescriptor
        let path: String
    }

    static func record(_ staged: [StagedAgentAttachment], root: URL) throws {
        guard !staged.isEmpty else { return }
        let records = staged.map {
            Record(descriptor: $0.attachment.descriptor,
                   path: $0.url.deletingLastPathComponent().lastPathComponent + "/" + $0.url.lastPathComponent)
        }
        let url = root.appendingPathComponent("index.json")
        try JSONEncoder().encode(records).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func retrieve(_ descriptor: AgentChatAttachmentDescriptor, root: URL) throws -> AgentChatAttachment {
        try descriptor.validate()
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let index = base.appendingPathComponent("index.json")
        guard index.resolvingSymlinksInPath().standardizedFileURL == index,
              let size = try index.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 64 * 1024 else {
            throw AgentRuntimeError("Attachment preview index is unavailable.")
        }
        let records = try JSONDecoder().decode([Record].self, from: Data(contentsOf: index))
        guard let record = records.first(where: { $0.descriptor == descriptor }) else {
            throw AgentRuntimeError("Attachment preview is unavailable for this message.")
        }
        let components = record.path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 2, UUID(uuidString: String(components[0])) != nil,
              UUID(uuidString: (String(components[1]) as NSString).deletingPathExtension) != nil else {
            throw AgentRuntimeError("Invalid stored attachment path.")
        }
        let file = base.appendingPathComponent(record.path).standardizedFileURL
        guard file.path.hasPrefix(base.path + "/"), file.resolvingSymlinksInPath().standardizedFileURL == file else {
            throw AgentRuntimeError("Invalid stored attachment path.")
        }
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, info.fileSize == descriptor.byteCount else {
            throw AgentRuntimeError("Stored attachment is missing or has changed.")
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: AgentChatAttachment.maxPayloadBytes + 1) ?? Data()
        guard data.count == descriptor.byteCount else { throw AgentRuntimeError("Stored attachment size changed.") }
        return AgentChatAttachment(id: descriptor.id, name: descriptor.name, mimeType: descriptor.mimeType, data: data)
    }

    static func prompt(text: String, attachments: [StagedAgentAttachment]) -> String {
        let text = AgentAssistantCitation.expandForProvider(text)
        guard !attachments.isEmpty else { return text }
        let references = attachments.map { staged in
            // JSON quoting preserves boundaries even with unusual display names.
            var reference = ["name": staged.attachment.name, "path": staged.url.path]
            // An office document's text, which the agent can read where it can't read the file.
            let text = AgentDocumentText.sidecar(staged.url)
            if AgentDocumentText.handles(staged.url), FileManager.default.fileExists(atPath: text.path) {
                reference["text"] = text.path
            }
            // These are plain strings, so JSON encoding cannot fail.
            let encoded = (try? WireJSON.encode(reference)) ?? Data()
            return String(decoding: encoded, as: UTF8.self)
        }.joined(separator: "\n")
        let documents = references.contains(#""text":"#) ? "; a document's \"text\" path holds its extracted text" : ""
        return text + "\n\nAttached files (stored on this host; read these paths for their full contents\(documents)):\n" + references
    }

    static func claudeContent(text: String, attachments: [StagedAgentAttachment]) -> Any {
        guard !attachments.isEmpty else { return prompt(text: text, attachments: attachments) }
        var blocks: [[String: Any]] = []
        for staged in attachments {
            let attachment = staged.attachment
            let mime = attachment.mimeType.lowercased()
            if imageTypes.contains(mime) || mime == "application/pdf" {
                blocks.append(["type": mime == "application/pdf" ? "document" : "image",
                               "source": ["type": "base64", "media_type": mime,
                                          "data": attachment.data.base64EncodedString()]])
            }
        }
        // Claude expands a `/skill` only when it starts the last text block (#87113): the file
        // references go first, the files next, and the command last.
        if let command = claudeSkillCommand(text) {
            let references = prompt(text: "", attachments: attachments).trimmingCharacters(in: .whitespacesAndNewlines)
            return ClaudeSkills.dispatchContent(leading: references, command: command, attachmentBlocks: blocks)
        }
        return [["type": "text", "text": prompt(text: text, attachments: attachments)]] + blocks
    }

    /// `text` when it is a `/name …` skill or command invocation Claude expands natively.
    static func claudeSkillCommand(_ text: String) -> String? {
        guard text.hasPrefix("/"), let name = text.dropFirst().split(whereSeparator: \.isWhitespace).first,
              ClaudeSkills.validName(String(name)) else { return nil }
        return text
    }

    static func codexInput(text: String, attachments: [StagedAgentAttachment]) -> [[String: Any]] {
        var input: [[String: Any]] = [["type": "text", "text": prompt(text: text, attachments: attachments), "text_elements": []]]
        for staged in attachments where imageTypes.contains(staged.attachment.mimeType.lowercased()) {
            input.append(["type": "image", "url": "data:\(staged.attachment.mimeType.lowercased());base64,\(staged.attachment.data.base64EncodedString())"])
        }
        return input
    }
}

/// Claude refuses a request whose PDFs pass 100 pages, or whose inline files pass 28 MB once
/// base64 encoded, and the files stay in its session until it compacts. Tab counts what each
/// conversation's Claude session holds, so a file that would pass either is refused before it
/// is sent, with a reason, instead of failing the session's every later turn.
struct ClaudeAttachmentBudget: Equatable, Codable, Sendable {
    static let maxPages = 100
    static let maxBytes = 28 * 1024 * 1024

    var pages = 0
    var bytes = 0

    struct Cost: Equatable {
        var pages = 0
        var bytes = 0
    }

    /// What `attachments` add to the session: PDF pages, and the base64 size of each file sent inline.
    static func cost(_ attachments: [AgentChatAttachment]) -> Cost {
        var cost = Cost()
        for attachment in attachments {
            let mime = attachment.mimeType.lowercased()
            guard AgentAttachments.imageTypes.contains(mime) || mime == "application/pdf" else { continue }
            cost.bytes += (attachment.data.count + 2) / 3 * 4
            if mime == "application/pdf" { cost.pages += pdfPages(attachment.data) ?? 0 }
        }
        return cost
    }

    static func pdfPages(_ data: Data) -> Int? {
        guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider) else { return nil }
        return document.numberOfPages
    }

    /// Why `cost` can't be sent now, or nil when it fits.
    func refusal(_ cost: Cost) -> String? {
        if cost.pages > 0, pages + cost.pages > Self.maxPages {
            return "Claude can read at most \(Self.maxPages) PDF pages in a conversation until it compacts. This message adds \(cost.pages), and \(pages) are already in use. Compact the conversation with /compact or attach fewer pages."
        }
        if cost.bytes > 0, bytes + cost.bytes > Self.maxBytes {
            return "Claude can hold about 28 MB of attached files in a conversation until it compacts. Compact the conversation with /compact or attach smaller files."
        }
        return nil
    }

    mutating func commit(_ cost: Cost) {
        pages += cost.pages
        bytes += cost.bytes
    }

    /// Claude compacted or the session started afresh: the files it held are gone.
    mutating func reset() { self = ClaudeAttachmentBudget() }
}
