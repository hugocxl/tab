import Foundation

/// Fetches small resources the app requests on its own, such as icons: a
/// redirect goes only where `allowsRedirect` says, and the body is streamed
/// and refused past a byte limit instead of being read whole.
enum GuardedFetch {
    struct Failure: Error, Equatable {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    /// Follows a redirect only when its policy allows the new address.
    final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
        let allows: @Sendable (_ target: URL, _ from: URL?) -> Bool

        init(allows: @escaping @Sendable (_ target: URL, _ from: URL?) -> Bool) {
            self.allows = allows
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard let target = request.url, allows(target, response.url ?? task.currentRequest?.url) else {
                return completionHandler(nil)
            }
            completionHandler(request)
        }
    }

    /// Hardens `base` so a request carries no cookies, credentials or cache
    /// and gives up after `timeout` seconds.
    static func privateConfiguration(_ base: URLSessionConfiguration = .ephemeral,
                                     timeout: TimeInterval) -> URLSessionConfiguration {
        let configuration = base
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        return configuration
    }

    /// The body of a 2xx response to `request`, at most `limit` bytes; a
    /// redirect the session's delegate refuses ends as a non-2xx response.
    static func data(for request: URLRequest, session: URLSession, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            bytes.task.cancel()
            throw Failure("the server did not return the file")
        }
        guard http.expectedContentLength <= Int64(limit) else {
            bytes.task.cancel()
            throw Failure("the file is too large")
        }
        var data = Data()
        data.reserveCapacity(min(limit, max(0, Int(http.expectedContentLength))))
        for try await byte in bytes {
            data.append(byte)
            if data.count > limit {
                bytes.task.cancel()
                throw Failure("the file is too large")
            }
        }
        return (data, http)
    }
}
