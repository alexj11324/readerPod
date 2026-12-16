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

    public struct CanonicalFeedResult: Sendable {
        public let feed: ParsedRSSFeed
        public let resolvedFeedURL: URL
        public let parserPath: String
        public let upstreamStatus: Int
        public let requestID: String?
        public let canonicalPodcastEntries: [EdgeFeedEntryDTO]
    }

    private struct InFlightEntry {
        let task: Task<CanonicalFeedResult, Error>
        var waiterCount: Int
    }

    private let lock = OSAllocatedUnfairLock()
    private var inFlight: [String: InFlightEntry] = [:]

    /// Dedicated non-retrying client for Edge `/v1/feeds/fetch` so deterministic upstream 403/404/429/422
    /// responses surface immediately without amplifying retries or tripping the global breaker.
    private let httpClient = ResilientHTTPClient(
        configuration: ResilientHTTPClientConfiguration(
            defaultTimeout: 16,
            maxRetries: 0,
            circuitBreakerFailureThreshold: 10,
            circuitBreakerCooldownSeconds: 15
        )
    )

    private init() {}

    /// Fetches a feed through Edge `POST /v1/feeds/fetch` (single-flight deduplicated),
    /// falling back to local `RSSFeedFetcher` ONLY if the Edge gateway itself is unreachable.
    public func fetchCanonicalFeed(
        from rawURL: String,
        maxEntries: Int = 15,
        etag: String? = nil,
        lastModified: String? = nil,
        discover: Bool = true,
        operationID: String? = nil,
        requireCanonical: Bool = false
    ) async throws -> CanonicalFeedResult {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let validatedURL = URL(string: trimmed),
              let scheme = validatedURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw RSSFeedFetcherError.invalidURL
        }

        let key = "\(requireCanonical ? trimmed : trimmed.lowercased())|\(requireCanonical)|\(maxEntries)|\(discover ? 1 : 0)|\(etag ?? "")|\(lastModified ?? "")"
        let task = acquireTask(
            key: key,
            feedURL: trimmed,
            validatedURL: validatedURL,
            maxEntries: maxEntries,
            etag: etag,
            lastModified: lastModified,
            discover: discover,
            operationID: operationID,
            requireCanonical: requireCanonical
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
            return try await task.value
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
        feedURL: String,
        validatedURL: URL,
        maxEntries: Int,
        etag: String?,
        lastModified: String?,
        discover: Bool,
        operationID: String?,
        requireCanonical: Bool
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
                feedURL: feedURL,
                validatedURL: validatedURL,
                maxEntries: maxEntries,
                etag: etag,
                lastModified: lastModified,
                discover: discover,
                operationID: operationID,
                requireCanonical: requireCanonical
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
        feedURL: String,
        validatedURL: URL,
        maxEntries: Int,
        etag: String?,
        lastModified: String?,
        discover: Bool,
        operationID: String?,
        requireCanonical: Bool
    ) async throws -> CanonicalFeedResult {
        let apiBase = LiveServicesManager.apiBaseURL
        let versionedBase = apiBase.path.contains("/v1") ? apiBase : apiBase.appendingPathComponent("v1")
        let edgeEndpoint = versionedBase.appendingPathComponent("feeds/fetch")
        var request = URLRequest(url: edgeEndpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 16)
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

        do {
            let (data, response) = try await LiveServicesManager.dataForProductRead(request, purpose: .feed, client: httpClient)
            guard let http = response as? HTTPURLResponse else {
                return try await fallbackLocalFetch(urlString: feedURL, maxEntries: maxEntries, discover: discover, allowed: !requireCanonical)
            }
            let responseReqID = ReliabilityPrivacySanitizer.sanitizeRequestID(
                http.value(forHTTPHeaderField: "X-Request-Id")
            ) ?? reqID

            if http.statusCode == 200,
               let decoded = try? JSONDecoder().decode(EdgeFeedFetchResponseDTO.self, from: data) {
                let resolvedURL = URL(string: decoded.resolvedFeedURL) ?? validatedURL
                let parsed = Self.mapToParsedRSSFeed(decoded, fallbackBaseURL: resolvedURL)
                return CanonicalFeedResult(
                    feed: parsed,
                    resolvedFeedURL: resolvedURL,
                    parserPath: "edge_canonical",
                    upstreamStatus: decoded.upstreamStatus,
                    requestID: ReliabilityPrivacySanitizer.sanitizeRequestID(decoded.requestID) ?? responseReqID,
                    canonicalPodcastEntries: decoded.contractVersion == 1 && decoded.parserVersion == "feedsmith_v1"
                        && decoded.status == "ok" && !decoded.notModified
                        ? decoded.entries.filter { $0.podcast != nil } : []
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

            // Edge route missing (404 on old deployment) or transient 503 gateway -> fall back to local direct parser.
            if http.statusCode == 404 || http.statusCode == 503 {
                return try await fallbackLocalFetch(urlString: feedURL, maxEntries: maxEntries, discover: discover, allowed: !requireCanonical)
            }

            throw RSSFeedFetcherError.categorized(
                category: FeedRefreshErrorCategory.fromHTTPStatus(http.statusCode),
                upstreamStatus: http.statusCode,
                retryAfterSeconds: nil,
                requestID: responseReqID
            )
        } catch let rssError as RSSFeedFetcherError {
            throw rssError
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let urlErr = error as? URLError,
               urlErr.code == .notConnectedToInternet || urlErr.code == .networkConnectionLost ||
                  urlErr.code == .cancelled || urlErr.code == .userAuthenticationRequired {
                throw urlErr
            }
            if requireCanonical { throw error }
            Self.logger.debug("Edge /v1/feeds/fetch unreachable; falling back to local parser")
            return try await fallbackLocalFetch(urlString: feedURL, maxEntries: maxEntries, discover: discover, allowed: !requireCanonical)
        }
    }

    private func fallbackLocalFetch(
        urlString: String,
        maxEntries: Int,
        discover: Bool,
        allowed: Bool
    ) async throws -> CanonicalFeedResult {
        guard allowed else { throw RSSFeedFetcherError.parseFailed("Canonical feed unavailable.") }
        if discover {
            let (feed, resolved) = try await RSSFeedFetcher.shared.fetchFeedDirectlyWithDiscovery(
                from: urlString,
                maxEntries: maxEntries
            )
            return CanonicalFeedResult(
                feed: feed,
                resolvedFeedURL: resolved,
                parserPath: "local_fallback",
                upstreamStatus: 200,
                requestID: nil,
                canonicalPodcastEntries: []
            )
        } else {
            let feed = try await RSSFeedFetcher.shared.fetchFeedDirectly(
                from: urlString,
                maxEntries: maxEntries
            )
            let resolved = URL(string: urlString) ?? LiveServicesManager.apiBaseURL
            return CanonicalFeedResult(
                feed: feed,
                resolvedFeedURL: resolved,
                parserPath: "local_fallback",
                upstreamStatus: 200,
                requestID: nil,
                canonicalPodcastEntries: []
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
                summaryRichSpans: !item.hasFullContent && item.bodyCompleteness == .summaryOnly
                    && item.summaryText?.utf8.elementsEqual(summaryText.utf8) == true
                    ? item.summaryRichSpans : nil,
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
