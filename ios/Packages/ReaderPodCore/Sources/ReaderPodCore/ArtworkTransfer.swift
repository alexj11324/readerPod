import Foundation

/// One session for publisher images; no account cookies, credentials or API
/// cache. Foundation controls HTTP freshness, revalidation and evictions.
/// Our only extra rule is which public objects may enter the shared cache.
public final class ArtworkTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var source: URLSessionTaskMetrics.ResourceFetchType?
    private let redirects = ReaderPodURLSessions.Redirects(allowPublicLinks: true)

    public static func session(cache: PublicArtworkCache) -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .useProtocolCachePolicy
        configuration.urlCache = cache
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: configuration, delegate: ArtworkTransfer(), delegateQueue: nil)
    }

    public var isCacheHit: Bool { lock.withLock { source == .localCache } }

    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           didFinishCollecting metrics: URLSessionTaskMetrics) {
        let type = metrics.transactionMetrics.last?.resourceFetchType
        lock.withLock { source = type }
    }

    public func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(redirect(original: task.originalRequest, proposed: request))
    }

    func redirect(original: URLRequest?, proposed: URLRequest) -> URLRequest? {
        guard var result = redirects.permittedRedirect(original: original, proposed: proposed) else { return nil }
        result.setValue(nil, forHTTPHeaderField: "Referer")
        result.httpShouldHandleCookies = false
        return result
    }

    static func eligible(request: URLRequest, response: HTTPURLResponse) -> Bool {
        guard request.httpMethod == "GET", let url = request.url, url == response.url,
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              request.httpBody == nil, request.httpBodyStream == nil,
              !(request.allHTTPHeaderFields ?? [:]).keys.contains(where: { name in
                  let key = name.lowercased()
                  return key == "authorization" || key == "proxy-authorization" || key == "cookie"
                      || key.hasPrefix("x-readerpod-")
              }), response.statusCode == 200, response.mimeType?.lowercased().hasPrefix("image/") == true,
              response.value(forHTTPHeaderField: "Set-Cookie") == nil,
              response.value(forHTTPHeaderField: "Content-Location") == nil else { return false }
        let fields = directives(response)
        let vary = response.value(forHTTPHeaderField: "Vary")?.lowercased().split(separator: ",") ?? []
        return fields.contains("public") && !fields.contains(where: {
            $0.hasPrefix("private") || $0.hasPrefix("no-store") || $0.hasPrefix("no-cache")
        }) && vary.allSatisfy { ["accept", "accept-encoding"].contains($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// Only a short-lived decoded *thumbnail* can bypass URL loading. Dynamic
    /// resources always pass through URLSession's normal cache policy again.
    public func thumbnailLifetime(request: URLRequest, response: HTTPURLResponse) -> Int? {
        guard lock.withLock({ source == .networkLoad }),
              Self.eligible(request: request, response: response) else { return nil }
        return Self.thumbnailBudget(response)
    }

    static func thumbnailBudget(_ response: HTTPURLResponse) -> Int? {
        let values = directives(response)
        let ages = values.filter { $0.hasPrefix("max-age") }
        guard values.contains("immutable"), !values.contains("must-revalidate"), ages.count == 1,
              let declaration = ages.first, declaration.hasPrefix("max-age="),
              let seconds = Int(declaration.dropFirst("max-age=".count)), seconds > 0,
              let age = Int(response.value(forHTTPHeaderField: "Age") ?? "0"), age >= 0,
              seconds > age else { return nil }
        return min(60, seconds - age)
    }

    private static func directives(_ response: HTTPURLResponse) -> [String] {
        (response.value(forHTTPHeaderField: "Cache-Control") ?? "").lowercased()
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
}

/// Completion-based URLSession transfers do not consistently call
/// URLSessionDataDelegate.willCacheResponse. Screen both native URLCache
/// store entry points, leaving freshness, cache keys and eviction to HTTP.
// unchecked-sendable-justification: URLCache is thread safe on our deployment targets. Neither override adds stored state; both filter only immutable request/response values and delegate storage to super.
public final class PublicArtworkCache: URLCache, @unchecked Sendable {
    public override func storeCachedResponse(_ cachedResponse: CachedURLResponse, for dataTask: URLSessionDataTask) {
        guard let request = dataTask.originalRequest, let current = dataTask.currentRequest,
              let response = cachedResponse.response as? HTTPURLResponse,
              ArtworkTransfer.eligible(request: request, response: response),
              ArtworkTransfer.eligible(request: current, response: response) else { return }
        super.storeCachedResponse(cachedResponse, for: dataTask)
    }

    public override func storeCachedResponse(_ cachedResponse: CachedURLResponse, for request: URLRequest) {
        guard let response = cachedResponse.response as? HTTPURLResponse,
              ArtworkTransfer.eligible(request: request, response: response) else { return }
        super.storeCachedResponse(cachedResponse, for: request)
    }
}
