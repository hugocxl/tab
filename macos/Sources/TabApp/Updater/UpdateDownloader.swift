import CryptoKit
import Foundation
import TabCore

/// Fetches the feed and the release, through a session the app configures
/// (with its proxy when the proxy is used for the whole app).
public struct UpdateDownloader: Sendable {
    public let session: URLSession
    /// Partial downloads that can continue where they stopped.
    private let partials = PartialDownloads()

    /// - Parameter configuration: such as one carrying the app's proxy.
    public init(configuration: URLSessionConfiguration = .ephemeral) {
        let configuration = configuration.copy() as? URLSessionConfiguration ?? .ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // A stalled connection fails soon; a slow one may take its time.
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 6 * 60 * 60
        configuration.httpAdditionalHeaders = (configuration.httpAdditionalHeaders ?? [:])
            .merging(["User-Agent": "Tab/\(Release.version)"]) { _, new in new }
        session = URLSession(configuration: configuration, delegate: UpdateRedirectPolicy(), delegateQueue: nil)
    }

    public init(session: URLSession) {
        self.session = session
    }

    /// Lets running transfers finish and releases the session.
    public func invalidate() {
        session.finishTasksAndInvalidate()
    }

    /// The newest release that replaces this build, if any, across `feedURLs`.
    /// A feed that can't be read or trusted only fails the check when every
    /// feed fails.
    public func latest(
        current: String = Release.version,
        feedURLs: [URL] = UpdateFeed.urls,
        signingKey: Data = UpdateFeed.signingKey
    ) async throws -> UpdateManifest? {
        var newest: UpdateManifest?
        var failure: Error?
        var answered = false
        for url in feedURLs {
            do {
                let manifest = try UpdateFeed.parse(try await feed(url), current: current, signedBy: signingKey)
                answered = true
                guard let manifest else { continue }
                if let known = newest, !ReleaseVersion.isNewer(manifest.version, than: known.version) { continue }
                newest = manifest
            } catch {
                // A feed that can't be trusted says more than one that can't be reached.
                if failure == nil || (Self.isTransport(failure) && !Self.isTransport(error)) { failure = error }
            }
        }
        if !answered, let failure { throw failure }
        return newest
    }

    private func feed(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        try Self.checkStatus(response)
        if response.expectedContentLength > Int64(UpdateFeed.maximumFeedSize) {
            throw UpdateError.invalidFeed("The update feed is too large")
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < UpdateFeed.maximumFeedSize else { throw UpdateError.invalidFeed("The update feed is too large") }
            data.append(byte)
        }
        return data
    }

    /// Downloads a bounded release into `directory`, then verifies its size
    /// and checksum. A transfer cut short is kept in memory so the next try
    /// continues it; no partial or rejected file is left in `directory`.
    /// `progress` hears the fraction downloaded, once per whole percent, when
    /// the size is known.
    public func download(_ manifest: UpdateManifest, into directory: URL,
                         progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        let destination = directory.appendingPathComponent("update." + manifest.url.pathExtension.lowercased())
        try? FileManager.default.removeItem(at: destination)
        let limit = min(manifest.size ?? UpdateFeed.maximumDownloadSize, UpdateFeed.maximumDownloadSize)
        let observer = DownloadObserver(limit: limit, expected: manifest.size, progress: progress)
        let key = PartialDownloads.key(manifest)
        let temporary: URL
        let response: URLResponse
        do {
            if let resume = partials.take(key) {
                (temporary, response) = try await session.download(resumeFrom: resume, delegate: observer)
            } else {
                (temporary, response) = try await session.download(for: URLRequest(url: manifest.url), delegate: observer)
            }
        } catch {
            if observer.exceededLimit { throw UpdateError.sizeMismatch }
            if let resume = (error as? URLError)?.downloadTaskResumeData { partials.keep(resume, for: key) }
            throw error
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Self.checkStatus(response)
        do {
            try FileManager.default.moveItem(at: temporary, to: destination)
            try Self.verify(destination, sha256: manifest.sha256, size: manifest.size)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        return destination
    }

    /// Checks a downloaded file against its expected size and SHA-256.
    public static func verify(_ file: URL, sha256 expected: String, size: Int64?) throws {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let actualSize = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
        if let size, actualSize != size { throw UpdateError.sizeMismatch }
        guard actualSize <= UpdateFeed.maximumDownloadSize else { throw UpdateError.sizeMismatch }
        guard !expected.isEmpty, try sha256(of: file) == expected.lowercased() else { throw UpdateError.checksumMismatch }
    }

    /// The file's SHA-256 as lowercase hex, read in chunks.
    public static func sha256(of file: URL) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: file)
        } catch {
            throw UpdateError.download(error.localizedDescription)
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func isTransport(_ error: Error?) -> Bool {
        guard let error = error as? UpdateError else { return true }
        switch error {
        case .download, .rateLimited: return true
        default: return false
        }
    }

    /// Fails early when `directory`'s volume can't hold the download, the app
    /// unpacked from it, and the app it replaces kept until its server exits.
    public static func checkSpace(for manifest: UpdateManifest, in directories: [URL]) throws {
        guard let size = manifest.size else { return }
        let needed = size * 3
        for directory in directories {
            let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            guard let available = values?.volumeAvailableCapacityForImportantUsage, available > 0 else { continue }
            if available < needed { throw UpdateError.notEnoughSpace(needed: needed) }
        }
    }

    private static func checkStatus(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { return }
        // GitHub answers 403 or 429 once an address made too many requests.
        if http.statusCode == 429 || (http.statusCode == 403 && http.value(forHTTPHeaderField: "x-ratelimit-remaining") == "0") {
            throw UpdateError.rateLimited
        }
        guard (200..<300).contains(http.statusCode) else {
            throw UpdateError.download("the server answered \(http.statusCode)")
        }
    }
}

/// Resume data of downloads cut short, one per release.
private final class PartialDownloads: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (key: String, data: Data)?

    static func key(_ manifest: UpdateManifest) -> String { manifest.url.absoluteString + "#" + manifest.sha256 }

    func keep(_ data: Data, for key: String) { lock.withLock { stored = (key, data) } }

    /// The resume data for `key`, once; anything for another release is dropped.
    func take(_ key: String) -> Data? {
        lock.withLock {
            defer { stored = nil }
            return stored?.key == key ? stored?.data : nil
        }
    }
}

/// Reports a download's progress and stops it once it outgrows its limit.
///
/// The async download API doesn't pass a task delegate the bytes written,
/// so this watches the task it is handed as it is created.
private final class DownloadObserver: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int64
    private let expected: Int64?
    private let progress: (@Sendable (Double) -> Void)?
    private var reported = -1
    private var exceeded = false
    private var observation: NSKeyValueObservation?

    init(limit: Int64, expected: Int64?, progress: (@Sendable (Double) -> Void)?) {
        self.limit = limit
        self.expected = expected
        self.progress = progress
    }

    deinit { observation?.invalidate() }

    var exceededLimit: Bool { lock.withLock { exceeded } }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let observation = task.observe(\.countOfBytesReceived, options: [.new]) { [weak self] task, _ in
            self?.received(task.countOfBytesReceived, expected: task.countOfBytesExpectedToReceive, task: task)
        }
        lock.withLock { self.observation = observation }
    }

    private func received(_ bytes: Int64, expected reportedTotal: Int64, task: URLSessionTask) {
        if bytes > limit {
            lock.withLock { exceeded = true }
            task.cancel()
            return
        }
        let total = expected ?? (reportedTotal > 0 ? reportedTotal : nil)
        guard let progress, let total else { return }
        let percent = Int(min(bytes * 100 / max(total, 1), 100))
        let changed: Bool = lock.withLock {
            guard percent > reported else { return false }
            reported = percent
            return true
        }
        if changed { progress(Double(percent) / 100) }
    }
}

/// GitHub redirects assets to its CDN; HTTPS downloads must stay HTTPS.
private final class UpdateRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard task.originalRequest?.url?.scheme != "https" || request.url?.scheme == "https" else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
