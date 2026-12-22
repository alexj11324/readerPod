import Foundation

/// The same private first-party session used by the protected native client.
public enum ReaderPodURLSessions {
    /// First-party API session with explicit bounded request (15s) and resource (30s) timeouts
    /// so interactive calls never inherit Apple's 60s / 7-day defaults.
    public static let api = ephemeralWithoutRedirects(requestTimeout: 15, resourceTimeout: 30)

    /// Extended-timeout first-party API session for Edge `rsshub://` feed fetches whose Worker budget
    /// is 28s (cold-starting `RSSHUB_CONTAINER` + upstream fetch) so `timeoutIntervalForResource`
    /// never prematurely truncates a 32s `URLRequest.timeoutInterval`.
    public static let extendedFeed = ephemeralWithoutRedirects(requestTimeout: 35, resourceTimeout: 40)

    /// Unauthenticated publisher requests must not inherit app/browser credentials.
    public static let publisherIcons = ephemeralWithoutRedirects(requestTimeout: 5, resourceTimeout: 5)

    private static func ephemeralWithoutRedirects(
        requestTimeout: TimeInterval? = nil,
        resourceTimeout: TimeInterval? = nil
    ) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let requestTimeout {
            configuration.timeoutIntervalForRequest = requestTimeout
        }
        if let resourceTimeout {
            configuration.timeoutIntervalForResource = resourceTimeout
        }
        return URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
    }

    final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
