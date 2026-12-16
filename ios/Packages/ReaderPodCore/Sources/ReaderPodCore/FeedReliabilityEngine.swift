import Foundation

// MARK: - Canonical Feed Refresh State, Honest Error Classification & Signal-Driven Image Referer Policy (Issue #49)

/// Explicit feed lifecycle states for stale-while-revalidate UI rendering (zero contradictory error banners).
public enum FeedRefreshState: String, Codable, Equatable, Sendable {
    case idle
    case loading
    case fresh
    case stale
    case empty
    case error
    case cancelled
}

/// Honest, fine-grained error classification across Feed, Extraction, and Media pipelines.
/// NEVER conflates 403/404/429/5xx/timeout/parse/decode with offline.
public enum FeedRefreshErrorCategory: String, Codable, CaseIterable, Equatable, Sendable {
    case offline
    case connectionInterrupted = "connection_interrupted"
    case dataRestricted = "data_restricted"
    case timeout
    case http401 = "http_401"
    case http403 = "http_403"
    case http404 = "http_404"
    case http429 = "http_429"
    case http5xx = "http_5xx"
    case httpOther = "http_other"
    case parseFailed = "parse_failed"
    case decodeFailed = "decode_failed"
    case invalidMIME = "invalid_mime"
    case invalidURL = "invalid_url"
    case unsafeURL = "unsafe_url"
    case noFeedFound = "no_feed_found"
    case payloadTooLarge = "payload_too_large"
    case cancelled
    case unknown

    public static func fromHTTPStatus(_ status: Int) -> FeedRefreshErrorCategory {
        switch status {
        case 401: return .http401
        case 403: return .http403
        case 404, 410: return .http404
        case 429: return .http429
        case 500...599: return .http5xx
        default: return .httpOther
        }
    }

    public static func fromEdgeCode(_ code: String?) -> FeedRefreshErrorCategory {
        guard let raw = code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return .unknown
        }
        return FeedRefreshErrorCategory(rawValue: raw) ?? .unknown
    }

    public static func classify(_ error: any Error, isDeviceOffline: Bool = false) -> FeedRefreshErrorCategory {
        if error is CancellationError {
            return .cancelled
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return .cancelled
            case .notConnectedToInternet:
                return .offline
            case .networkConnectionLost:
                return .connectionInterrupted
            case .dataNotAllowed, .internationalRoamingOff:
                return .dataRestricted
            case .timedOut:
                return .timeout
            case .badURL, .unsupportedURL:
                return .invalidURL
            case .cannotDecodeRawData, .cannotDecodeContentData, .cannotParseResponse:
                return .decodeFailed
            default:
                return isDeviceOffline ? .offline : .unknown
            }
        }
        if error is DecodingError {
            return .decodeFailed
        }
        return isDeviceOffline ? .offline : .unknown
    }

    /// Honest user-facing feed refresh message. Only mentions offline when `self == .offline`.
    public var feedUserFacingMessage: String? {
        switch self {
        case .cancelled:
            return nil
        case .offline:
            return "You're offline. Connect to the internet to refresh this feed."
        case .connectionInterrupted:
            return "The connection was interrupted. Try refreshing this feed again."
        case .dataRestricted:
            return "Network access is restricted. Check your data settings or try Wi-Fi."
        case .timeout:
            return "This feed took too long to respond. Tap Retry to try again."
        case .http401, .http403:
            return "The publisher denied access to this feed (HTTP \(self == .http401 ? 401 : 403))."
        case .http404:
            return "This feed address wasn't found on the publisher's site (HTTP 404)."
        case .http429:
            return "This feed is temporarily rate-limited. Wait a moment and tap Retry."
        case .http5xx:
            return "The publisher's server is temporarily unavailable. Try again shortly."
        case .httpOther:
            return "The feed server returned an unexpected error. Try again later."
        case .parseFailed, .decodeFailed, .invalidMIME:
            return "The feed returned malformed data and couldn't be parsed."
        case .invalidURL, .unsafeURL:
            return "This feed address isn't valid. Check the URL and try again."
        case .noFeedFound:
            return "No readable RSS, Atom, or JSON feed was found at this site."
        case .payloadTooLarge:
            return "This feed response was too large to load."
        case .unknown:
            return "Couldn't refresh this feed right now. Tap Retry to try again."
        }
    }

    /// Retrying a rejected resource cannot grant permission. Only a user
    /// gesture on an individual transient failure may start another transfer.
    public var canRetryImage: Bool {
        switch self {
        case .offline, .timeout, .connectionInterrupted, .dataRestricted,
             .http429, .http5xx, .unknown, .cancelled: return true
        default: return false
        }
    }

    /// An article has its own navigation destination. Neither a failing CDN
    /// URL nor a network request header is a substitute for the original.
    public static func originalForImageFailure(article: URL?, image: URL) -> URL? {
        guard let article, article.scheme?.lowercased() == "https",
              let host = article.host, !host.isEmpty, article.user == nil, article.password == nil,
              article.baseURL == nil, article != image else { return nil }
        return article
    }

    /// Honest user-facing image load error message. NEVER says offline unless genuinely offline.
    public var imageUserFacingMessage: String {
        switch self {
        case .offline:
            return "Image unavailable offline"
        case .connectionInterrupted:
            return "Image connection interrupted"
        case .dataRestricted:
            return "Network access restricted"
        case .timeout:
            return "Image timed out"
        case .http401, .http403:
            return "Image blocked by host"
        case .http404:
            return "Image no longer available"
        case .http429:
            return "Image rate-limited"
        case .http5xx:
            return "Image host unavailable"
        case .decodeFailed, .invalidMIME:
            return "Couldn't display image"
        case .invalidURL, .unsafeURL:
            return "Invalid image address"
        case .cancelled:
            return "Image loading cancelled"
        case .httpOther, .parseFailed, .noFeedFound, .payloadTooLarge, .unknown:
            return "Couldn't load image"
        }
    }
}

// MARK: - Stale-While-Revalidate Feed State Machine

/// Pure value-type state machine for `FeedDetailView` & subscription refresh coordination.
/// Preserves last good entries across failures, clears stale errors on success / 304,
/// and computes exponential backoff intervals.
public struct FeedStaleWhileRevalidateState<Entry: Equatable & Sendable>: Equatable, Sendable {
    public private(set) var phase: FeedRefreshState = .idle
    public private(set) var entries: [Entry] = []
    public private(set) var lastError: FeedRefreshErrorCategory? = nil
    public private(set) var lastSuccessfulRefreshAt: Date? = nil
    public private(set) var etag: String? = nil
    public private(set) var lastModified: String? = nil
    public private(set) var consecutiveFailures: Int = 0
    public private(set) var nextAllowedRetryAt: Date? = nil
    public private(set) var lastRequestID: String? = nil

    public init(entries: [Entry] = []) {
        self.entries = entries
        self.phase = entries.isEmpty ? .idle : .fresh
    }

    public mutating func beginRefresh() {
        phase = .loading
    }

    public mutating func applySuccess(
        entries newEntries: [Entry],
        etag: String?,
        lastModified: String?,
        requestID: String?,
        now: Date = Date()
    ) {
        self.entries = newEntries
        self.etag = etag ?? self.etag
        self.lastModified = lastModified ?? self.lastModified
        self.lastSuccessfulRefreshAt = now
        self.lastError = nil
        self.consecutiveFailures = 0
        self.nextAllowedRetryAt = nil
        self.lastRequestID = requestID
        self.phase = newEntries.isEmpty ? .empty : .fresh
    }

    public mutating func applyNotModified(
        etag: String?,
        lastModified: String?,
        requestID: String?,
        now: Date = Date()
    ) {
        self.etag = etag ?? self.etag
        self.lastModified = lastModified ?? self.lastModified
        self.lastSuccessfulRefreshAt = now
        self.lastError = nil
        self.consecutiveFailures = 0
        self.nextAllowedRetryAt = nil
        self.lastRequestID = requestID
        self.phase = entries.isEmpty ? .empty : .fresh
    }

    public mutating func applyFailure(
        category: FeedRefreshErrorCategory,
        retryAfterSeconds: Int? = nil,
        requestID: String? = nil,
        now: Date = Date()
    ) {
        self.lastRequestID = requestID
        if category == .cancelled {
            self.phase = entries.isEmpty ? .cancelled : .stale
            return
        }
        self.lastError = category
        self.consecutiveFailures += 1
        let backoffSeconds = Self.computeBackoffSeconds(
            consecutiveFailures: consecutiveFailures,
            retryAfterSeconds: retryAfterSeconds
        )
        self.nextAllowedRetryAt = now.addingTimeInterval(TimeInterval(backoffSeconds))
        // Stale-while-revalidate: keep last good entries visible and mark state `.stale` instead of wiping list.
        self.phase = entries.isEmpty ? .error : .stale
    }

    public static func computeBackoffSeconds(
        consecutiveFailures: Int,
        retryAfterSeconds: Int? = nil
    ) -> Int {
        if let retryAfterSeconds, retryAfterSeconds > 0 {
            return min(retryAfterSeconds, 3600)
        }
        let clampedFailures = max(1, min(consecutiveFailures, 8))
        return min(15 * (1 << (clampedFailures - 1)), 1800)
    }
}

// MARK: - Canonical Edge Feed Fetch Wire DTOs (`POST /v1/feeds/fetch`)

public struct EdgeFeedFetchRequestDTO: Codable, Equatable, Sendable {
    public let url: String
    public let maxEntries: Int
    public let etag: String?
    public let lastModified: String?
    public let discover: Bool

    enum CodingKeys: String, CodingKey {
        case url
        case maxEntries = "max_entries"
        case etag
        case lastModified = "last_modified"
        case discover
    }

    public init(
        url: String,
        maxEntries: Int = 20,
        etag: String? = nil,
        lastModified: String? = nil,
        discover: Bool = true
    ) {
        self.url = url
        self.maxEntries = maxEntries
        self.etag = etag
        self.lastModified = lastModified
        self.discover = discover
    }
}

public struct EdgeFeedMediaDTO: Codable, Equatable, Sendable {
    public let url: String
    public let mimeType: String?
    public let kind: String

    enum CodingKeys: String, CodingKey {
        case url
        case mimeType = "mime_type"
        case kind
    }

    public init(url: String, mimeType: String? = nil, kind: String) {
        self.url = url
        self.mimeType = mimeType
        self.kind = kind
    }
}

public struct EdgeFeedPodcastTranscriptDTO: Codable, Equatable, Sendable {
    public let url: String
    public let type: String?
    public let language: String?
    public let rel: String?
}

public struct EdgeFeedPodcastDTO: Codable, Equatable, Sendable {
    public let audioURL: String?
    public let audioLanguage: String?
    public let transcriptInventory: String?
    public let transcripts: [EdgeFeedPodcastTranscriptDTO]?

    enum CodingKeys: String, CodingKey {
        case audioURL = "audio_url"
        case audioLanguage = "audio_language"
        case transcriptInventory = "transcript_inventory"
        case transcripts
    }
}

public struct EdgeFeedEntryDTO: Codable, Equatable, Sendable {
    public let guid: String?
    public let url: String
    public let canonicalURL: String
    public let title: String
    public let publishedAt: String?
    public let updatedAt: String?
    public let authors: [String]
    public let primaryAuthor: String?
    public let summaryText: String?
    public var summaryRichSpans: [RichSpan]? = nil
    public let contentHTML: String?
    public let contentText: String?
    public let hasFullContent: Bool
    public let bodyCompleteness: BodyCompleteness
    public let contentVersion: Int
    public let sourceName: String?
    public let coverImageURL: String?
    public let media: [EdgeFeedMediaDTO]
    public let categories: [String]
    public let podcast: EdgeFeedPodcastDTO?

    enum CodingKeys: String, CodingKey {
        case guid
        case url
        case canonicalURL = "canonical_url"
        case title
        case publishedAt = "published_at"
        case updatedAt = "updated_at"
        case authors
        case primaryAuthor = "primary_author"
        case summaryText = "summary_text"
        case summaryRichSpans = "summary_rich_spans"
        case contentHTML = "content_html"
        case contentText = "content_text"
        case hasFullContent = "has_full_content"
        case bodyCompleteness = "body_completeness"
        case contentVersion = "content_version"
        case sourceName = "source_name"
        case coverImageURL = "cover_image_url"
        case media
        case categories
        case podcast
    }
}

// Enrichment is optional. A malformed annotation must never make an
// otherwise valid subscription unusable. Keep all non-span fields strict.
private extension KeyedDecodingContainer where Key == EdgeFeedEntryDTO.CodingKeys {
    func decodeIfPresent(_ type: [RichSpan].Type, forKey key: Key) throws -> [RichSpan]? {
        try? decode(type, forKey: key)
    }
}

public struct EdgeFeedFetchResponseDTO: Codable, Equatable, Sendable {
    public let contractVersion: Int
    public let status: String
    public let notModified: Bool
    public let parserVersion: String
    public let contentVersion: Int
    public let format: String?
    public let feedURL: String
    public let resolvedFeedURL: String
    public let siteURL: String?
    public let title: String?
    public let description: String?
    public let avatarURL: String?
    public let authorName: String?
    public let distinctAuthors: [String]
    public let etag: String?
    public let lastModified: String?
    public let upstreamStatus: Int
    public let fetchedAt: String
    public let requestID: String?
    public let entries: [EdgeFeedEntryDTO]

    enum CodingKeys: String, CodingKey {
        case contractVersion = "contract_version"
        case status
        case notModified = "not_modified"
        case parserVersion = "parser_version"
        case contentVersion = "content_version"
        case format
        case feedURL = "feed_url"
        case resolvedFeedURL = "resolved_feed_url"
        case siteURL = "site_url"
        case title
        case description
        case avatarURL = "avatar_url"
        case authorName = "author_name"
        case distinctAuthors = "distinct_authors"
        case etag
        case lastModified = "last_modified"
        case upstreamStatus = "upstream_status"
        case fetchedAt = "fetched_at"
        case requestID = "request_id"
        case entries
    }
}

public struct EdgeFeedErrorResponseDTO: Codable, Equatable, Sendable {
    public let status: String?
    public let code: String?
    public let errorCategory: String?
    public let upstreamStatus: Int?
    public let retryAfterSeconds: Int?
    public let message: String?
    public let requestID: String?

    enum CodingKeys: String, CodingKey {
        case status
        case code
        case errorCategory = "error_category"
        case upstreamStatus = "upstream_status"
        case retryAfterSeconds = "retry_after_seconds"
        case message
        case requestID = "request_id"
    }
}

// MARK: - Signal-Driven Image Referer & MIME Validation Policy (Zero Publisher Whitelists — D9 Compliant)

public enum ImageRefererPolicy {
    /// Derives the legitimate origin `Referer` (`https://<host>/`) from an article's canonical URL
    /// without hardcoding any site or publisher domain list (AGENTS.md D9 compliant).
    public static func originReferer(forArticleURL articleURL: URL?) -> URL? {
        guard let articleURL,
              let scheme = articleURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = articleURL.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = host
        comps.path = "/"
        return comps.url
    }

    public static func originReferer(forArticleURLString raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw) else {
            return nil
        }
        return originReferer(forArticleURL: url)
    }

    /// Derives a same-apex fallback origin Referer from an image CDN URL (e.g. `cdnfile.sspai.com` -> `https://sspai.com/`)
    /// used strictly as a single 403/401 retry when no explicit article URL context was provided.
    public static func apexOriginFallback(forImageURL imageURL: URL) -> URL? {
        guard let host = imageURL.host?.lowercased(), !host.isEmpty else { return nil }
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count >= 3 else { return nil }
        // Avoid collapsing public multi-part suffixes like `.co.uk` or `.com.cn` to a bare suffix
        let secondLevelPublic = Set(["co", "com", "org", "net", "gov", "edu", "ac"])
        let apexLabels: ArraySlice<String>
        if labels.count >= 4 && secondLevelPublic.contains(labels[labels.count - 2]) && labels[labels.count - 1].count == 2 {
            apexLabels = labels.suffix(3)
        } else if secondLevelPublic.contains(labels[labels.count - 2]) && labels[labels.count - 1].count == 2 {
            return nil
        } else {
            apexLabels = labels.suffix(2)
        }
        let apexHost = apexLabels.joined(separator: ".")
        guard apexHost != host else { return nil }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = apexHost
        comps.path = "/"
        return comps.url
    }

    /// Returns a candidate Referer to retry once after an HTTP 403/401 hotlink rejection.
    public static func retryRefererCandidate(
        httpStatus: Int,
        imageURL: URL,
        articleReferer: URL?,
        alreadySentReferer: URL?
    ) -> URL? {
        guard httpStatus == 403 || httpStatus == 401 else { return nil }
        if let articleReferer, articleReferer.absoluteString != alreadySentReferer?.absoluteString {
            return articleReferer
        }
        if let apex = apexOriginFallback(forImageURL: imageURL),
           apex.absoluteString != alreadySentReferer?.absoluteString {
            return apex
        }
        return nil
    }

    /// Validates HTTP `Content-Type` so HTML error pages (`text/html`, `application/json`, `text/plain`)
    /// are rejected as `.invalidMIME` instead of silently failing image decode as offline.
    public static func isAcceptableImageMIME(_ rawContentType: String?) -> Bool {
        guard let raw = rawContentType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            // Some legacy static CDNs omit Content-Type; allow magic-byte/ImageIO validation downstream.
            return true
        }
        let mime = raw.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? raw
        if mime.hasPrefix("image/") || mime == "application/octet-stream" || mime == "binary/octet-stream" {
            return true
        }
        return false
    }
}
