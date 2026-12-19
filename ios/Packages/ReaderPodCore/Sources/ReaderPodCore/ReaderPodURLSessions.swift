import Foundation

/// The same private first-party session used by the protected native client.
public enum ReaderPodURLSessions {
    public static let api = ephemeralWithoutRedirects()

    /// Unauthenticated publisher requests must not inherit app/browser credentials.
    public static let publisherIcons = ephemeralWithoutRedirects(timeout: 5)

    private static func ephemeralWithoutRedirects(timeout: TimeInterval? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let timeout {
            configuration.timeoutIntervalForRequest = timeout
            configuration.timeoutIntervalForResource = timeout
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
