import Foundation
import TabProtocol

/// What an agent pane's composer holds and hasn't sent: the message, its
/// files, the prompt last submitted (so a retry keeps its identity), and the
/// answers typed into a pending question, without private ones, and comments
/// on the changes of past turns.
public struct AgentDraft: Codable, Hashable, Sendable {
    public var text: String
    public var attachments: [AgentChatAttachment]
    /// The last prompt submitted from this draft; a retry of the same text and
    /// files reuses it, so the server can tell it already took it.
    public var submission: AgentPrompt?
    /// Answers by question request id, then by question id.
    public var answers: [String: [String: [String]]]
    /// Comments on turns' recorded changes, not yet added to the message.
    public var reviewComments: [AgentReviewComment]

    public init(text: String = "", attachments: [AgentChatAttachment] = [], submission: AgentPrompt? = nil,
                answers: [String: [String: [String]]] = [:], reviewComments: [AgentReviewComment] = []) {
        self.text = text
        self.attachments = attachments
        self.submission = submission
        self.answers = answers
        self.reviewComments = reviewComments
    }

    public var isEmpty: Bool {
        text.isEmpty && attachments.isEmpty && submission == nil && answers.isEmpty && reviewComments.isEmpty
    }

    private enum CodingKeys: String, CodingKey { case text, attachments, submission, answers, reviewComments }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        attachments = try c.decodeIfPresent([AgentChatAttachment].self, forKey: .attachments) ?? []
        submission = try? c.decodeIfPresent(AgentPrompt.self, forKey: .submission)
        answers = (try? c.decodeIfPresent([String: [String: [String]]].self, forKey: .answers)) ?? [:]
        reviewComments = (try? c.decodeIfPresent([AgentReviewComment].self, forKey: .reviewComments)) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(text, forKey: .text)
        try c.encode(attachments, forKey: .attachments)
        try c.encodeIfPresent(submission, forKey: .submission)
        try c.encode(answers, forKey: .answers)
        if !reviewComments.isEmpty { try c.encode(reviewComments, forKey: .reviewComments) }
    }
}

/// Each agent pane's draft in its own JSON file, written off the main thread.
/// Saves carry increasing revisions, and an older one never overwrites a newer.
/// One store per Mac, in its own folder, so forgetting a Mac deletes its drafts.
public actor AgentDraftStore {
    private let directory: URL
    /// Where drafts were kept before they were kept per Mac; one found there
    /// moves into `directory` when its pane reads it.
    private let legacyDirectory: URL?
    private var revisions: [SessionId: UInt64] = [:]
    private static let maximumBytes = 24 * 1024 * 1024

    public init(directory: URL, legacyDirectory: URL? = nil) {
        self.directory = directory
        self.legacyDirectory = legacyDirectory
    }

    private func url(_ session: SessionId) -> URL {
        directory.appendingPathComponent("\(session.description).json")
    }

    /// The saved draft, or nil when there is none or it can't be read.
    public func read(_ session: SessionId) -> AgentDraft? {
        let url = url(session)
        adoptLegacy(session, to: url)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.maximumBytes,
              let data = try? Data(contentsOf: url),
              var draft = try? JSONDecoder().decode(AgentDraft.self, from: data) else { return nil }
        if (try? AgentChatAttachment.validate(draft.attachments)) == nil { draft.attachments = [] }
        return draft
    }

    /// Moves `session`'s draft from the shared folder of older versions into this Mac's.
    private func adoptLegacy(_ session: SessionId, to url: URL) {
        guard let legacy = legacyDirectory?.appendingPathComponent("\(session.description).json"),
              FileManager.default.fileExists(atPath: legacy.path) else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: legacy)
            return
        }
        try? prepareDirectory()
        try? FileManager.default.moveItem(at: legacy, to: url)
    }

    /// Saves `draft`, or removes the file once the draft is empty.
    public func write(_ draft: AgentDraft, session: SessionId, revision: UInt64) throws {
        guard revision >= revisions[session] ?? 0 else { return }
        revisions[session] = revision
        let url = url(session)
        if let legacy = legacyDirectory?.appendingPathComponent("\(session.description).json") {
            try? FileManager.default.removeItem(at: legacy)
        }
        guard !draft.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try prepareDirectory()
        let data = try JSONEncoder().encode(draft)
        guard data.count <= Self.maximumBytes else { return }
        try data.write(to: url, options: [.atomic, .completeFileProtection])
    }

    /// Deletes drafts of sessions not in `keeping` that weren't saved since
    /// `cutoff`: panes closed on the Mac. Recent ones stay, since a project's
    /// conversation may not be on any tab.
    public func prune(keeping: Set<SessionId>, savedBefore cutoff: Date) {
        for folder in [directory, legacyDirectory].compactMap(\.self) {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [
                .contentModificationDateKey, .isRegularFileKey,
            ])) ?? []
            for file in files where file.pathExtension == "json" {
                let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard values?.isRegularFile == true else { continue }
                let name = file.deletingPathExtension().lastPathComponent
                if let uuid = UUID(uuidString: name), keeping.contains(SessionId(uuid: uuid)) { continue }
                guard (values?.contentModificationDate ?? .distantPast) < cutoff else { continue }
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        BackupExclusion.exclude(directory.deletingLastPathComponent())
        BackupExclusion.exclude(directory)
    }
}
