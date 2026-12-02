import Foundation
import TabCore

/// The files the updater keeps in the profile.
struct UpdaterFiles: Sendable {
    let root: URL
    /// `pending-update.json`
    let record: URL
    /// `updated-to`
    let updated: URL
    /// `quiet-relaunch`
    let quietRelaunch: URL
    /// `update-check-state.json`
    let checkState: URL
    /// Held while installing, so no server starts from a half-replaced app.
    let serverStartupLock: URL

    init(_ dirs: TabDirs) {
        root = dirs.root
        record = dirs.root.appendingPathComponent("pending-update.json")
        updated = dirs.root.appendingPathComponent("updated-to")
        quietRelaunch = dirs.root.appendingPathComponent("quiet-relaunch")
        checkState = dirs.root.appendingPathComponent("update-check-state.json")
        serverStartupLock = dirs.root.appendingPathComponent("server.startup-lock")
    }
}

/// `updated-to`: the version just installed, so its first launch can say so.
enum UpdatedMarker {
    static func save(_ version: String, to url: URL) {
        try? AtomicFile.write(Data(version.utf8), to: url)
    }

    /// The version just installed when it is this build, and forgets it.
    static func take(_ url: URL, current: String = Release.version) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.removeItem(at: url)
        let version = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return version == current ? version : nil
    }
}

/// `pending-update.json`: the downloaded release, so a restart keeps it.
enum PendingUpdateRecord {
    struct Stored: Codable {
        var manifest: UpdateManifest
        var staging: String
        /// Written for older builds, which waited for terminals to end when set.
        var scheduled: Bool?
        /// When the download became ready.
        var preparedAt: Date?
    }

    /// A pending update read back, and when it became ready.
    struct Restored {
        var update: PreparedUpdate
        var preparedAt: Date?
    }

    static func save(_ update: PreparedUpdate, to url: URL, at date: Date = Date()) {
        let stored = Stored(manifest: update.manifest, staging: update.staging.path, scheduled: false, preparedAt: date)
        do {
            try AtomicFile.write(JSONEncoder().encode(stored), to: url)
        } catch {
            Log.updates.error("could not save the pending update: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The pending update when it is still newer than this build and its
    /// staged app is still intact; anything else is forgotten.
    static func restore(_ url: URL, installation: Installation, current: String = Release.version) -> Restored? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let stored = try? JSONDecoder().decode(Stored.self, from: data),
              ReleaseVersion.isNewer(stored.manifest.version, than: current)
        else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        let update = PreparedUpdate(manifest: stored.manifest, installation: installation,
                                    staging: URL(fileURLWithPath: stored.staging, isDirectory: true))
        do {
            try update.validate()
        } catch {
            update.discard()
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return Restored(update: update, preparedAt: stored.preparedAt)
    }
}

/// `quiet-relaunch`: written right before an automatic relaunch so the
/// next launch comes back as Tab was — in front, behind other apps, or
/// hidden — instead of stealing focus.
public enum QuietRelaunchMarker {
    /// A marker older than this belongs to a relaunch that never happened,
    /// and must not hide a launch the person started.
    public static let maximumAge: TimeInterval = 5 * 60

    public static func save(_ presentation: RelaunchPresentation = .hidden, to url: URL) {
        try? AtomicFile.write(Data(presentation.rawValue.utf8), to: url)
    }

    /// How this launch should show itself when it was a quiet relaunch, and
    /// forgets it. Markers from older builds mean hidden.
    public static func take(_ url: URL, now: Date = Date()) -> RelaunchPresentation? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let written = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        try? FileManager.default.removeItem(at: url)
        guard let written, now.timeIntervalSince(written) < maximumAge else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return RelaunchPresentation(rawValue: text) ?? .hidden
    }
}

/// `update-check-state.json`: remembers when Tab last checked for updates so
/// Settings can show it across launches.
enum UpdateCheckState {
    struct Stored: Codable {
        var lastCheckDate: Date
    }

    static func save(_ date: Date, to url: URL) {
        guard let data = try? JSONEncoder().encode(Stored(lastCheckDate: date)) else { return }
        try? AtomicFile.write(data, to: url)
    }

    static func load(from url: URL) -> Date? {
        guard let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(Stored.self, from: data)
        else { return nil }
        return stored.lastCheckDate
    }
}

/// External work, separated from orchestration for failure-path tests.
struct UpdaterOperations {
    var latest: @Sendable (UpdateDownloader) async throws -> UpdateManifest? = { try await $0.latest() }
    var downloadAndPrepare: @Sendable (
        UpdateDownloader, UpdateManifest, Installation,
        @escaping @Sendable (Double) -> Void, @escaping @Sendable () -> Void
    ) async throws -> PreparedUpdate = { downloader, manifest, installation, onProgress, onPreparing in
        try UpdateDownloader.checkSpace(for: manifest, in: [FileManager.default.temporaryDirectory, installation.directory])
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tab-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = try await downloader.download(manifest, into: folder, progress: onProgress)
        try Task.checkCancellation()
        onPreparing()
        return try await Task.detached(priority: .utility) {
            try installation.prepare(archive: archive, manifest: manifest)
        }.value
    }
    var validate: @Sendable (PreparedUpdate) throws -> Void = { try $0.validate() }
    var install: @Sendable (PreparedUpdate) throws -> Void = { try $0.install() }
    /// Starts the app again once this process exits.
    var relaunch: @Sendable (URL, PreparedUpdate.Relaunch) throws -> Void = { bundle, relaunch in
        try RelaunchHelper.schedule(bundle, relaunch)
    }
}
