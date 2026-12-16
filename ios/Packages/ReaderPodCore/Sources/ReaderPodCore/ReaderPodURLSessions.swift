import Foundation

/// API traffic never depends on browser state. The durable, scoped library
/// and explicit sync receipts are the source of offline data, not HTTP caches.
public enum ReaderPodURLSessions {
    public static let api = URLSession(configuration: transientConfiguration(),
                                       delegate: Redirects(allowPublicLinks: false), delegateQueue: nil)

    public static func transientConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    /// Redirects and implicit backoff may carry only anonymous reads. A caller
    /// retrying scoped work must re-enter its own lease and receipt checks.
    static func isPublicRead(_ request: URLRequest) -> Bool {
        guard request.httpMethod == "GET" || request.httpMethod == "HEAD",
              request.url?.user == nil, request.url?.password == nil,
              request.httpBody == nil, request.httpBodyStream == nil else { return false }
        return !(request.allHTTPHeaderFields ?? [:]).keys.contains { name in
            let field = name.lowercased()
            return field == "authorization" || field == "proxy-authorization" || field == "cookie"
                || field == "idempotency-key" || field == "x-api-key" || field.hasPrefix("x-readerpod-")
        }
    }

    /// The general transport also resolves ordinary publisher GETs. Only these
    /// may follow redirects; mutations, owner-bound reads and streams may not.
    static func general(_ configuration: URLSessionConfiguration) -> URLSession {
        URLSession(configuration: configuration, delegate: Redirects(allowPublicLinks: true), delegateQueue: nil)
    }

    final class Redirects: NSObject, URLSessionTaskDelegate {
        let allowPublicLinks: Bool

        init(allowPublicLinks: Bool) { self.allowPublicLinks = allowPublicLinks }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(permittedRedirect(original: task.originalRequest, proposed: request))
        }

        func permittedRedirect(original: URLRequest?, proposed: URLRequest) -> URLRequest? {
            guard allowPublicLinks, let original,
                  ReaderPodURLSessions.isPublicRead(original), ReaderPodURLSessions.isPublicRead(proposed),
                  let target = proposed.url, target.scheme?.lowercased() == "https",
                  target.host != nil, target.user == nil, target.password == nil else { return nil }
            return proposed
        }

    }
}
