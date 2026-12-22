import Foundation
import os
import OSLog
import ReaderPodCore

/// Edge-first canonical feed fetcher consuming `POST /v1/feeds/fetch` (backed by Edge `feedsmith_v1` SSOT)
/// with single-flight in-flight deduplication, waiter-aware cancellation, conditional ETag/Last-Modified 304,
/// honest HTTP/timeout/parse error categories, and privacy-safe `X-Request-Id` correlation (Issue #49).
public final class EdgeCanonicalFeedClient: @unchecked Sendable {
    public static let shared = EdgeCanonicalFeedClient()
    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "EdgeCanonicalFeedClient")

    /// Edge Worker allocates `RSSHUB_FETCH_TIMEOUT_MS = 28_000` for `RSSHUB_CONTAINER` cold start + upstream fetch,
    /// so iOS must wait past 28s for `rsshub://` routes instead of self-canceling early.
    public static let rssHubRequestTimeout: TimeInterval = 32
    /// Edge Worker allocates `FEED_FETCH_TIMEOUT_MS = 12_000` for standard HTTP(S) feeds.
    public static let standardRequestTimeout: TimeInterval = 15

    public static func requestTimeoutInterval(forFeedURL feedURL: String) -> TimeInterval {
        FeedURLValidator.isRssHubScheme(feedURL) ? rssHubRequestTimeout : standardRequestTimeout
    }

    internal static func makeEdgeFetchRequest(
        endpoint: URL,
        feedURL: String,
        maxEntries: Int,
        etag: String?,
        lastModified: String?,
        discover: Bool,
        operationID: String?
    ) throws -> (request: URLRequest, requestID: String) {
        let timeoutInterval = requestTimeoutInterval(forFeedURL: feedURL)
        var request = URLRequest(
            url: endpoint,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeoutInterval
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let reqID = ReliabilityPrivacySanitizer.sanitizeRequestID(operationID) ?? UUID().uuidString.lowercased()
        request.setValue(reqID, forHTTPHeaderField: "X-Request-Id")

        let payload = EdgeFeedFetchRequestDTO(
            url: feedURL,
            maxEntries: maxEntries,
            etag: etag,
            lastModified: lastModified,
            discover: discover
        )
        request.httpBody = try JSONEncoder().encode(payload)
        return (request, reqID)
    }

    internal static func categorizedTransportError(
        for urlError: URLError,
        requestID: String
    ) -> RSSFeedFetcherError {
        if urlError.code == .timedOut {
            return .categorized(
                category: .timeout,
                upstreamStatus: nil,
                retryAfterSeconds: nil,
                requestID: requestID
            )
        }
        return .categorized(
            category: .http5xx,
            upstreamStatus: 503,
            retryAfterSeconds: nil,
            requestID: requestID
        )
    }

    public struct CanonicalFeedResult: Sendable {
        public let feed: ParsedRSSFeed
        public let resolvedFeedURL: URL
        public let parserPath: String
        public let upstreamStatus: Int
        public let requestID: String?
    }

    private struct InFlightEntry {
        let task: Task<CanonicalFeedResult, Error>
        var waiterCount: Int
    }

    private let lock = OSAllocatedUnfairLock()
    private var inFlight: [String: InFlightEntry] = [:]

    /// Fetches a feed through Edge `POST /v1/feeds/fetch` (single-flight deduplicated),
    /// supporting both standard `http(s)://` feeds and `rsshub://<namespace>/<path>` routes.
    /// Falls back to local `RSSFeedFetcher` ONLY for `http(s)://` feeds (or an explicit HTTP `fallbackFeedURL`)
    /// if the Edge gateway itself is unreachable or hasn't enabled RSSHub yet.
    public func fetchCanonicalFeed(
        from rawURL: String,
        maxEntries: Int = 15,
        etag: String? = nil,
        lastModified: String? = nil,
        discover: Bool = true,
        operationID: String? = nil,
        fallbackFeedURL: String? = nil
    ) async throws -> CanonicalFeedResult {
        guard let normalized = FeedURLValidator.normalizedFeedURL(rawURL, allowBareDomain: false),
              let validatedURL = URL(string: normalized) else {
            throw RSSFeedFetcherError.invalidURL
        }
        let normalizedFallback = fallbackFeedURL.flatMap { FeedURLValidator.normalizedFeedURL($0, allowBareDomain: false) }

        guard let lease = await LiveServicesManager.productReadLease else {
            throw URLError(.userAuthenticationRequired)
        }
        let key = "\(lease.session)|\(lease.generation)|\(normalized.lowercased())|\(maxEntries)|\(discover ? 1 : 0)|\(etag ?? "")|\(lastModified ?? "")|\(normalizedFallback ?? "")"
        let task = acquireTask(
            key: key,
            lease: lease,
            feedURL: normalized,
            validatedURL: validatedURL,
            maxEntries: maxEntries,
            etag: etag,
            lastModified: lastModified,
            discover: discover,
            operationID: operationID,
            fallbackFeedURL: normalizedFallback
        )

        let releaseOnce = OSAllocatedUnfairLock<Bool>(initialState: false)
        return try await withTaskCancellationHandler {
            defer {
                if releaseOnce.withLock({ released in
                    guard !released else { return false }
                    released = true
                    return true
                }) {
                    releaseWaiter(forKey: key, cancelIfLast: false)
                }
            }
            let result = try await task.value
            guard await LiveServicesManager.hasProductAdmission(lease), !Task.isCancelled else {
                throw CancellationError()
            }
            return result
        } onCancel: {
            if releaseOnce.withLock({ released in
                guard !released else { return false }
                released = true
                return true
            }) {
                releaseWaiter(forKey: key, cancelIfLast: true)
            }
        }
    }

    private func acquireTask(
        key: String,
        lease: LiveServicesManager.ProductReadLease,
        feedURL: String,
        validatedURL: URL,
        maxEntries: Int,
        etag: String?,
        lastModified: String?,
        discover: Bool,
        operationID: String?,
        fallbackFeedURL: String?
    ) -> Task<CanonicalFeedResult, Error> {
        lock.lock()
        defer { lock.unlock() }
        if var existing = inFlight[key], !existing.task.isCancelled {
            existing.waiterCount += 1
            inFlight[key] = existing
            return existing.task
        }
        // detached-justification: single-flight Edge feed fetch shared across concurrent waiters;
        // cancelled cleanly via `releaseWaiter(forKey:cancelIfLast:)` if all waiters cancel.
        let task = Task.detached(priority: .userInitiated) { [weak self] () throws -> CanonicalFeedResult in
            guard let self else { throw CancellationError() }
            defer { self.clearTask(forKey: key) }
            return try await self.executeEdgeFirstFetch(
                lease: lease,
                feedURL: feedURL,
                validatedURL: validatedURL,
                maxEntries: maxEntries,
                etag: etag,
                lastModified: lastModified,
                discover: discover,
                operationID: operationID,
                fallbackFeedURL: fallbackFeedURL
            )
        }
        inFlight[key] = InFlightEntry(task: task, waiterCount: 1)
        return task
    }

    private func releaseWaiter(forKey key: String, cancelIfLast: Bool) {
        var toCancel: Task<CanonicalFeedResult, Error>?
        lock.lock()
        if var entry = inFlight[key] {
            entry.waiterCount = max(0, entry.waiterCount - 1)
            if entry.waiterCount == 0 && cancelIfLast {
                toCancel = entry.task
                inFlight.removeValue(forKey: key)
            } else {
                inFlight[key] = entry
            }
        }
        lock.unlock()
        toCancel?.cancel()
    }

    private func clearTask(forKey key: String) {
        lock.lock()
        inFlight.removeValue(forKey: key)
        lock.unlock()
    }

    private func executeEdgeFirstFetch(
        lease: LiveServicesManager.ProductReadLease,
        feedURL: String,
        validatedURL: URL,
        maxEntries: Int,
        etag: String?,
        lastModified: String?,
        discover: Bool,
        operationID: String?,
        fallbackFeedURL: String?
    ) async throws -> CanonicalFeedResult {
        let isRssHub = FeedURLValidator.isRssHubScheme(feedURL)
        guard let edgeEndpoint = LiveServicesManager.v1Endpoint("feeds/fetch") else {
            throw RSSFeedFetcherError.invalidURL
        }
        let (request, reqID) = try Self.makeEdgeFetchRequest(
            endpoint: edgeEndpoint,
            feedURL: feedURL,
            maxEntries: maxEntries,
            etag: etag,
            lastModified: lastModified,
            discover: discover,
            operationID: operationID
        )

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await LiveServicesManager.dataForProductRead(
                request, purpose: .feed, expectedLease: lease
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard let urlError = error as? URLError,
                  [.timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(urlError.code) else {
                throw error
            }
            Self.logger.debug("Edge /v1/feeds/fetch unreachable for an admitted session")
            if isRssHub {
                if let fallbackFeedURL, !FeedURLValidator.isRssHubScheme(fallbackFeedURL) {
                    return try await admittedFallback(lease: lease, urlString: fallbackFeedURL, maxEntries: maxEntries, discover: discover)
                }
                throw Self.categorizedTransportError(for: urlError, requestID: reqID)
            }
            return try await admittedFallback(lease: lease, urlString: feedURL, maxEntries: maxEntries, discover: discover)
        }
        guard let http = response as? HTTPURLResponse else {
            if isRssHub {
                if let fallbackFeedURL, !FeedURLValidator.isRssHubScheme(fallbackFeedURL) {
                    return try await admittedFallback(lease: lease, urlString: fallbackFeedURL, maxEntries: maxEntries, discover: discover)
                }
                throw RSSFeedFetcherError.categorized(
                    category: .http5xx,
                    upstreamStatus: 503,
                    retryAfterSeconds: nil,
                    requestID: reqID
                )
            }
            return try await admittedFallback(lease: lease, urlString: feedURL, maxEntries: maxEntries, discover: discover)
        }
        let responseReqID = ReliabilityPrivacySanitizer.sanitizeRequestID(
            http.value(forHTTPHeaderField: "X-Request-Id")
        ) ?? reqID

        if http.statusCode == 200,
           let decoded = try? JSONDecoder().decode(EdgeFeedFetchResponseDTO.self, from: data) {
            let resolvedURL = URL(string: decoded.resolvedFeedURL) ?? validatedURL
            let upstreamBaseURL = decoded.siteURL.flatMap(URL.init(string:))
                ?? FeedURLValidator.upstreamSiteURL(forRssHubRoute: decoded.resolvedFeedURL)
                ?? resolvedURL
            let parsed = Self.mapToParsedRSSFeed(decoded, fallbackBaseURL: upstreamBaseURL)
            return CanonicalFeedResult(
                feed: parsed,
                resolvedFeedURL: resolvedURL,
                parserPath: "edge_canonical",
                upstreamStatus: decoded.upstreamStatus,
                requestID: ReliabilityPrivacySanitizer.sanitizeRequestID(decoded.requestID) ?? responseReqID
            )
        }

        // If Edge returned 404/503/422 for an rsshub:// route (e.g. pre-deploy Edge or RSSHub temporarily down)
        // and the caller supplied an explicit HTTP fallbackFeedURL, try that fallback via Edge first.
        if isRssHub,
           (http.statusCode == 404 || http.statusCode == 503 || http.statusCode == 422),
           let fallbackFeedURL,
           !FeedURLValidator.isRssHubScheme(fallbackFeedURL),
           let fallbackValidated = URL(string: fallbackFeedURL) {
            return try await executeEdgeFirstFetch(
                lease: lease,
                feedURL: fallbackFeedURL,
                validatedURL: fallbackValidated,
                maxEntries: maxEntries,
                etag: etag,
                lastModified: lastModified,
                discover: discover,
                operationID: operationID,
                fallbackFeedURL: nil
            )
        }

        // Deterministic Edge/upstream feed error -> surface cleanly without wasteful duplicate local scrape.
        if let errDTO = try? JSONDecoder().decode(EdgeFeedErrorResponseDTO.self, from: data),
           let categoryRaw = errDTO.errorCategory ?? errDTO.code {
            let category = FeedRefreshErrorCategory.fromEdgeCode(categoryRaw)
            if category != .unknown {
                throw RSSFeedFetcherError.categorized(
                    category: category,
                    upstreamStatus: errDTO.upstreamStatus ?? http.statusCode,
                    retryAfterSeconds: errDTO.retryAfterSeconds,
                    requestID: ReliabilityPrivacySanitizer.sanitizeRequestID(errDTO.requestID) ?? responseReqID
                )
            }
        }

        // Never attempt direct on-device XML fetch for rsshub:// routes — fail closed cleanly.
        if isRssHub {
            throw RSSFeedFetcherError.categorized(
                category: (http.statusCode == 503 || http.statusCode == 404)
                    ? .http5xx
                    : FeedRefreshErrorCategory.fromHTTPStatus(http.statusCode),
                upstreamStatus: http.statusCode,
                retryAfterSeconds: nil,
                requestID: responseReqID
            )
        }

        // Preserve the prior fallback only for an already admitted, unchanged account.
        if http.statusCode == 404 || http.statusCode == 503 {
            return try await admittedFallback(lease: lease, urlString: feedURL, maxEntries: maxEntries, discover: discover)
        }

        throw RSSFeedFetcherError.categorized(
            category: FeedRefreshErrorCategory.fromHTTPStatus(http.statusCode),
            upstreamStatus: http.statusCode,
            retryAfterSeconds: nil,
            requestID: responseReqID
        )
    }

    private func admittedFallback(
        lease: LiveServicesManager.ProductReadLease, urlString: String, maxEntries: Int, discover: Bool
    ) async throws -> CanonicalFeedResult {
        try await ReaderPodProductRequest.withCurrentAdmission({
            await LiveServicesManager.hasProductAdmission(lease)
        }) {
            try await self.fallbackLocalFetch(urlString: urlString, maxEntries: maxEntries, discover: discover)
        }
    }

    private func fallbackLocalFetch(
        urlString: String,
        maxEntries: Int,
        discover: Bool
    ) async throws -> CanonicalFeedResult {
        if discover {
            let (feed, resolved) = try await RSSFeedFetcher.fastFallback.fetchFeedDirectlyWithDiscovery(
                from: urlString,
                maxEntries: maxEntries
            )
            return CanonicalFeedResult(
                feed: feed,
                resolvedFeedURL: resolved,
                parserPath: "local_fallback",
                upstreamStatus: 200,
                requestID: nil
            )
        } else {
            let feed = try await RSSFeedFetcher.fastFallback.fetchFeedDirectly(
                from: urlString,
                maxEntries: maxEntries
            )
            let resolved = URL(string: urlString) ?? LiveServicesManager.apiBaseURL
            return CanonicalFeedResult(
                feed: feed,
                resolvedFeedURL: resolved,
                parserPath: "local_fallback",
                upstreamStatus: 200,
                requestID: nil
            )
        }
    }

    private static func mapToParsedRSSFeed(
        _ dto: EdgeFeedFetchResponseDTO,
        fallbackBaseURL: URL
    ) -> ParsedRSSFeed {
        let entries: [RSSFeedEntry] = dto.entries.map { item in
            let entryBaseURL = URL(string: item.canonicalURL) ?? URL(string: item.url) ?? fallbackBaseURL
            let blocks: [RSSFeedBlock]
            if item.bodyCompleteness == .full, let html = item.contentHTML, !html.isEmpty {
                let extracted = RSSHTMLContentParser.extractBlocks(fromHTML: html, baseURL: entryBaseURL)
                blocks = extracted.isEmpty
                    ? (item.contentText.map { [RSSFeedBlock(blockType: "paragraph", plainText: $0)] } ?? [])
                    : extracted
            } else if item.bodyCompleteness == .full, let text = item.contentText, !text.isEmpty {
                blocks = [RSSFeedBlock(blockType: "paragraph", plainText: text)]
            } else {
                // Summary-only / partial / empty feed entries MUST NOT synthesize fake full body blocks.
                blocks = []
            }
            let paragraphs = blocks.compactMap { b -> String? in
                guard b.blockType != "image" && b.blockType != "divider" else { return nil }
                let trimmed = b.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            let summaryText = (item.summaryText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return RSSFeedEntry(
                title: item.title,
                link: item.canonicalURL.isEmpty ? item.url : item.canonicalURL,
                summary: summaryText,
                paragraphs: paragraphs,
                blocks: blocks,
                author: item.primaryAuthor ?? item.authors.first,
                publishedAt: parseISO8601Date(item.publishedAt ?? item.updatedAt),
                coverImageURL: item.coverImageURL,
                bodyCompleteness: item.bodyCompleteness,
                contentVersion: max(1, item.contentVersion)
            )
        }

        return ParsedRSSFeed(
            feedTitle: dto.title,
            siteURL: dto.siteURL,
            entries: entries,
            etag: dto.etag,
            lastModified: dto.lastModified,
            notModified: dto.notModified,
            requestID: dto.requestID,
            parserPath: "edge_canonical"
        )
    }

    private static func parseISO8601Date(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let fractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        if let parsed = try? fractionalStyle.parse(raw) {
            return parsed
        }
        let standardStyle = Date.ISO8601FormatStyle()
        return try? standardStyle.parse(raw)
    }
}
