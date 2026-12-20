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
        if raw == "rsshub_unavailable" {
            return .http5xx
        }
        return FeedRefreshErrorCategory(rawValue: raw) ?? .unknown
    }

    public static func classify(_ error: any Error, isDeviceOffline: Bool = false) -> FeedRefreshErrorCategory {
        if Task.isCancelled || AppNetworkErrorCategory.isCancellation(error) {
            return .cancelled
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return .cancelled
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
                return .offline
            case .timedOut:
                return .timeout
            case .badURL, .unsupportedURL:
                return .invalidURL
            case .cannotDecodeRawData, .cannotDecodeContentData, .cannotParseResponse:
                return .decodeFailed
            case .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .resourceUnavailable:
                return isDeviceOffline ? .offline : .unknown
            default:
                return isDeviceOffline ? .offline : .unknown
            }
        }
        if error is DecodingError {
            return .decodeFailed
        }
        if let categorizable = error as? any CoreErrorCategorizable {
            return categorizable.toAppNetworkErrorCategory(isDeviceOffline: isDeviceOffline).feedRefreshCategory
        }
        return .unknown
    }

    /// Honest user-facing feed refresh message. Only mentions offline when `self == .offline`.
    public var feedUserFacingMessage: String? {
        switch self {
        case .cancelled:
            return nil
        case .offline:
            return String(localized: "You're offline. Connect to the internet to refresh this feed.", bundle: .module, comment: "Feed refresh error when device is offline")
        case .timeout:
            return String(localized: "This feed took too long to respond. Tap Retry to try again.", bundle: .module, comment: "Feed refresh error on timeout")
        case .http401, .http403:
            let statusCode = self == .http401 ? 401 : 403
            return String(localized: "The publisher denied access to this feed (HTTP \(statusCode)).", bundle: .module, comment: "Feed refresh error when publisher returns HTTP 401 or 403")
        case .http404:
            return String(localized: "This feed address wasn't found on the publisher's site (HTTP 404).", bundle: .module, comment: "Feed refresh error when feed URL returns HTTP 404")
        case .http429:
            return String(localized: "This feed is temporarily rate-limited. Wait a moment and tap Retry.", bundle: .module, comment: "Feed refresh error when feed is rate-limited")
        case .http5xx:
            return String(localized: "The publisher's server is temporarily unavailable. Try again shortly.", bundle: .module, comment: "Feed refresh error on publisher 5xx server failure")
        case .httpOther:
            return String(localized: "The feed server returned an unexpected error. Try again later.", bundle: .module, comment: "Feed refresh error on unexpected HTTP status")
        case .parseFailed, .decodeFailed, .invalidMIME:
            return String(localized: "The feed returned malformed data and couldn't be parsed.", bundle: .module, comment: "Feed refresh error when feed XML or JSON cannot be parsed")
        case .invalidURL, .unsafeURL:
            return String(localized: "This feed address isn't valid. Check the URL and try again.", bundle: .module, comment: "Feed refresh error when feed URL is invalid")
        case .noFeedFound:
            return String(localized: "No readable RSS, Atom, or JSON feed was found at this site.", bundle: .module, comment: "Feed discovery error when no feed is found")
        case .payloadTooLarge:
            return String(localized: "This feed response was too large to load.", bundle: .module, comment: "Feed refresh error when payload exceeds size limit")
        case .unknown:
            return String(localized: "Couldn't refresh this feed right now. Tap Retry to try again.", bundle: .module, comment: "Generic feed refresh error")
        }
    }

    /// Honest user-facing image load error message. NEVER says offline unless genuinely offline.
    public var imageUserFacingMessage: String {
        switch self {
        case .offline:
            return String(localized: "Image unavailable offline", bundle: .module, comment: "Inline image placeholder caption when offline")
        case .timeout:
            return String(localized: "Image timed out", bundle: .module, comment: "Inline image placeholder caption on timeout")
        case .http401, .http403:
            return String(localized: "Image blocked by host", bundle: .module, comment: "Inline image placeholder caption on HTTP 401/403")
        case .http404:
            return String(localized: "Image no longer available", bundle: .module, comment: "Inline image placeholder caption on HTTP 404")
        case .http429:
            return String(localized: "Image rate-limited", bundle: .module, comment: "Inline image placeholder caption on HTTP 429")
        case .http5xx:
            return String(localized: "Image host unavailable", bundle: .module, comment: "Inline image placeholder caption on HTTP 5xx")
        case .decodeFailed, .invalidMIME:
            return String(localized: "Couldn't display image", bundle: .module, comment: "Inline image placeholder caption when image cannot be decoded")
        case .invalidURL, .unsafeURL:
            return String(localized: "Invalid image address", bundle: .module, comment: "Inline image placeholder caption for invalid URL")
        case .cancelled:
            return String(localized: "Image loading cancelled", bundle: .module, comment: "Inline image placeholder caption when cancelled")
        case .httpOther, .parseFailed, .noFeedFound, .payloadTooLarge, .unknown:
            return String(localized: "Couldn't load image", bundle: .module, comment: "Generic inline image placeholder caption")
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
    public let contentHTML: String?
    public let contentText: String?
    public let hasFullContent: Bool
    public let bodyCompleteness: BodyCompleteness
    public let contentVersion: Int
    public let sourceName: String?
    public let coverImageURL: String?
    public let media: [EdgeFeedMediaDTO]
    public let categories: [String]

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
        case contentHTML = "content_html"
        case contentText = "content_text"
        case hasFullContent = "has_full_content"
        case bodyCompleteness = "body_completeness"
        case contentVersion = "content_version"
        case sourceName = "source_name"
        case coverImageURL = "cover_image_url"
        case media
        case categories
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
    public let discoveredVia: String?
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
        case discoveredVia = "discovered_via"
        case entries
    }
}

// MARK: - Multi-Language Feed Directory & Auto-Discovery Resolve Wire DTOs (`/v1/feeds/directory`, `/v1/feeds/resolve`)

public struct FeedDirectoryCapabilitiesDTO: Codable, Equatable, Hashable, Sendable {
    public let rsshubEnabled: Bool

    enum CodingKeys: String, CodingKey {
        case rsshubEnabled = "rsshub_enabled"
    }

    public init(rsshubEnabled: Bool) {
        self.rsshubEnabled = rsshubEnabled
    }
}

public struct FeedDirectoryLanguageCountDTO: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let code: String
    public let count: Int

    public var id: String { code }

    public init(code: String, count: Int) {
        self.code = code
        self.count = count
    }
}

public struct FeedDirectoryItemDTO: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let feedURL: String
    public let fallbackFeedURL: String?
    public let siteURL: String
    public let siteDomain: String
    public let language: String
    public let categories: [String]
    public let sourceKind: String
    public let transport: String
    public let authorID: String?
    public let featuredRank: Int?
    public let subscriberCount: Int?
    public let originSource: String?
    public let rank: Int?
    public let authorityScore: Double?
    public let sourceBadge: String?
    public let provenanceSources: [String]?
    public let recentPosts7d: Int?
    public let lastPublishedAt: String?
    public let verifiedAt: String?
    public let iconURL: String?

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case subtitle
        case feedURL = "feed_url"
        case fallbackFeedURL = "fallback_feed_url"
        case siteURL = "site_url"
        case siteDomain = "site_domain"
        case language
        case categories
        case sourceKind = "source_kind"
        case transport
        case authorID = "author_id"
        case featuredRank = "featured_rank"
        case subscriberCount = "subscriber_count"
        case originSource = "origin_source"
        case rank
        case authorityScore = "authority_score"
        case sourceBadge = "source_badge"
        case provenanceSources = "provenance_sources"
        case recentPosts7d = "recent_posts_7d"
        case lastPublishedAt = "last_published_at"
        case verifiedAt = "verified_at"
        case iconURL = "icon_url"
    }

    public init(
        id: String,
        title: String,
        subtitle: String,
        feedURL: String,
        fallbackFeedURL: String? = nil,
        siteURL: String,
        siteDomain: String,
        language: String,
        categories: [String],
        sourceKind: String = "feed",
        transport: String = "direct_rss",
        authorID: String? = nil,
        featuredRank: Int? = nil,
        subscriberCount: Int? = nil,
        originSource: String? = nil,
        rank: Int? = nil,
        authorityScore: Double? = nil,
        sourceBadge: String? = nil,
        provenanceSources: [String]? = nil,
        recentPosts7d: Int? = nil,
        lastPublishedAt: String? = nil,
        verifiedAt: String? = nil,
        iconURL: String? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.feedURL = feedURL
        self.fallbackFeedURL = fallbackFeedURL
        self.siteURL = siteURL
        self.siteDomain = siteDomain
        self.language = language
        self.categories = categories
        self.sourceKind = sourceKind
        self.transport = transport
        self.authorID = authorID
        self.featuredRank = featuredRank
        self.subscriberCount = subscriberCount
        self.originSource = originSource
        self.rank = rank
        self.authorityScore = authorityScore
        self.sourceBadge = sourceBadge
        self.provenanceSources = provenanceSources
        self.recentPosts7d = recentPosts7d
        self.lastPublishedAt = lastPublishedAt
        self.verifiedAt = verifiedAt
        self.iconURL = iconURL
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.title = try container.decode(String.self, forKey: .title)
        self.subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle) ?? ""
        self.feedURL = try container.decode(String.self, forKey: .feedURL)
        self.fallbackFeedURL = try container.decodeIfPresent(String.self, forKey: .fallbackFeedURL)
        self.siteURL = try container.decodeIfPresent(String.self, forKey: .siteURL) ?? ""
        self.siteDomain = try container.decodeIfPresent(String.self, forKey: .siteDomain) ?? ""
        self.language = try container.decodeIfPresent(String.self, forKey: .language) ?? "en"
        self.categories = try container.decodeIfPresent([String].self, forKey: .categories) ?? []
        self.sourceKind = try container.decodeIfPresent(String.self, forKey: .sourceKind) ?? "feed"
        self.transport = try container.decodeIfPresent(String.self, forKey: .transport) ?? "direct_rss"
        self.authorID = try container.decodeIfPresent(String.self, forKey: .authorID)
        self.featuredRank = try container.decodeIfPresent(Int.self, forKey: .featuredRank)
        self.subscriberCount = try container.decodeIfPresent(Int.self, forKey: .subscriberCount)
        self.originSource = try container.decodeIfPresent(String.self, forKey: .originSource)
        self.rank = try container.decodeIfPresent(Int.self, forKey: .rank)
        self.authorityScore = try container.decodeIfPresent(Double.self, forKey: .authorityScore)
        self.sourceBadge = try container.decodeIfPresent(String.self, forKey: .sourceBadge)
        self.provenanceSources = try container.decodeIfPresent([String].self, forKey: .provenanceSources)
        self.recentPosts7d = try container.decodeIfPresent(Int.self, forKey: .recentPosts7d)
        self.lastPublishedAt = try container.decodeIfPresent(String.self, forKey: .lastPublishedAt)
        self.verifiedAt = try container.decodeIfPresent(String.self, forKey: .verifiedAt)
        self.iconURL = try container.decodeIfPresent(String.self, forKey: .iconURL)
    }

    /// Returns a validated HTTPS icon/artwork URL (`icon_url`, e.g. Apple Podcasts `artworkUrl600`
    /// or verified publisher/author icon), strictly rejecting non-HTTPS schemes or empty hosts.
    public var resolvedIconURL: URL? {
        guard let raw = iconURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    /// Returns `true` when `title` is empty, a raw HTTP(S) URL, or an `"Unknown author (...)"` fallback.
    public var isRawURLTitle: Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let lower = trimmed.lowercased()
        return lower.hasPrefix("http://")
            || lower.hasPrefix("https://")
            || lower.hasPrefix("unknown author (")
    }

    /// Safe human-readable display title that never renders a raw `http(s)://` URL.
    public func safeDisplayTitle(rsshubEnabled: Bool) -> String {
        guard isRawURLTitle else { return title }
        let domain = cleanDisplayDomain(rsshubEnabled: rsshubEnabled)
        return domain.isEmpty ? title : domain
    }

    /// Canonical cross-stack RFC-4122 UUID v5 author ID (uses server-supplied `authorID` when present).
    public var canonicalAuthorID: String {
        if let explicit = authorID?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        return AuthorIdentityMatcher.deterministicAuthorID(domain: siteDomain, authorName: title)
    }

    public var isRssHub: Bool {
        transport == "rsshub" || FeedURLValidator.isRssHubScheme(feedURL)
    }

    /// Returns the feed URL to subscribe/preview given Edge's live `rsshub_enabled` capability.
    /// When `rsshub_enabled == false`, seamlessly falls back to `fallbackFeedURL` if provided.
    public func effectiveFeedURL(rsshubEnabled: Bool) -> String {
        if isRssHub, !rsshubEnabled, let fallback = fallbackFeedURL, !fallback.isEmpty {
            return fallback
        }
        return feedURL
    }

    /// Whether this item can be fetched right now given Edge's `rsshub_enabled` capability.
    public func isAvailable(rsshubEnabled: Bool) -> Bool {
        if !isRssHub || rsshubEnabled {
            return true
        }
        return fallbackFeedURL?.isEmpty == false
    }

    public var resolvedFollowedSourceKind: FollowedSourceKind {
        switch sourceKind.lowercased() {
        case "writer": return .writer
        case "newsletter": return .newsletter
        default: return .feed
        }
    }

    /// Clean human-readable URL/route label for Folo-style directory rows.
    public var displayRouteSubtitle: String {
        if isRssHub {
            return feedURL
        }
        let cleaned = feedURL
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .replacingOccurrences(of: "www.", with: "")
        return cleaned.hasSuffix("/") ? String(cleaned.dropLast()) : cleaned
    }

    /// Compact single-line domain or short `rsshub://` route for minimalist directory rows.
    /// - Direct HTTP(S) feeds show the clean host (e.g. `openai.com`, `sspai.com`, `sebastianraschka.com`).
    /// - Active `rsshub://` routes show a crisp short route (e.g. `rsshub://github/trending`, `rsshub://sspai/index`).
    public func cleanDisplayDomain(rsshubEnabled: Bool) -> String {
        let effective = effectiveFeedURL(rsshubEnabled: rsshubEnabled)
        if FeedURLValidator.isRssHubScheme(effective) {
            return Self.compactRssHubDisplayRoute(effective)
        }
        let trimmedDomain = siteDomain.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmedDomain.isEmpty
            ? (FeedURLValidator.siteDomain(forFeedURL: effective) ?? effective)
            : trimmedDomain
        return Self.compactSiteDomain(resolved)
    }

    /// Round-robin interleaves items across normalized language buckets so no single language
    /// dominates the top of multi-language discovery lists (`Popular`, category views, etc.).
    public static func interleavedByLanguage(
        _ items: [FeedDirectoryItemDTO],
        preferredLanguages: [String]?,
        normalizeLanguage: (String) -> String
    ) -> [FeedDirectoryItemDTO] {
        guard items.count > 1 else { return items }

        var buckets: [String: [FeedDirectoryItemDTO]] = [:]
        for item in items {
            let code = normalizeLanguage(item.language)
            buckets[code, default: []].append(item)
        }

        for key in buckets.keys {
            buckets[key]?.sort(by: Self.hasHigherAuthority)
        }

        guard buckets.count > 1 else {
            return buckets.values.first ?? items
        }

        var orderedKeys: [String] = []
        var seenKeys = Set<String>()
        if let preferredLanguages {
            for raw in preferredLanguages {
                let normalized = normalizeLanguage(raw)
                if buckets[normalized] != nil, seenKeys.insert(normalized).inserted {
                    orderedKeys.append(normalized)
                }
            }
        }

        let remainingKeys = buckets.keys
            .filter { !seenKeys.contains($0) }
            .sorted { lhs, rhs in
                let lItems = buckets[lhs] ?? []
                let rItems = buckets[rhs] ?? []
                if let lTop = lItems.first, let rTop = rItems.first {
                    let lScore = lTop.authorityScore ?? -1
                    let rScore = rTop.authorityScore ?? -1
                    if lScore != rScore { return lScore > rScore }
                    let lBest = lTop.rank ?? lTop.featuredRank ?? Int.max
                    let rBest = rTop.rank ?? rTop.featuredRank ?? Int.max
                    if lBest != rBest { return lBest < rBest }
                }
                if lItems.count != rItems.count { return lItems.count > rItems.count }
                return lhs < rhs
            }
        orderedKeys.append(contentsOf: remainingKeys)

        var result: [FeedDirectoryItemDTO] = []
        result.reserveCapacity(items.count)
        var round = 0
        var addedAny = true
        while addedAny {
            addedAny = false
            for key in orderedKeys {
                if let bucket = buckets[key], round < bucket.count {
                    result.append(bucket[round])
                    addedAny = true
                }
            }
            round += 1
        }
        return result
    }

    /// Deterministic ranking comparator prioritizing live `authorityScore` (descending),
    /// then live `rank` / `featuredRank` (ascending), then title (ascending).
    public static func hasHigherAuthority(_ lhs: FeedDirectoryItemDTO, _ rhs: FeedDirectoryItemDTO) -> Bool {
        if lhs.authorityScore != nil || rhs.authorityScore != nil {
            let lScore = lhs.authorityScore ?? -1
            let rScore = rhs.authorityScore ?? -1
            if lScore != rScore { return lScore > rScore }
        }
        let lRank = lhs.rank ?? lhs.featuredRank ?? Int.max
        let rRank = rhs.rank ?? rhs.featuredRank ?? Int.max
        if lRank != rRank { return lRank < rRank }
        return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
    }

    private static func compactSiteDomain(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("https://") {
            host = String(host.dropFirst("https://".count))
        } else if host.hasPrefix("http://") {
            host = String(host.dropFirst("http://".count))
        }
        if let slashIndex = host.firstIndex(of: "/") {
            host = String(host[..<slashIndex])
        }
        for prefix in ["www.", "m.", "feeds.", "feed.", "rss."] where host.hasPrefix(prefix) {
            let candidate = String(host.dropFirst(prefix.count))
            if candidate.contains(".") {
                host = candidate
            }
        }
        let labels = host.split(separator: ".").map(String.init)
        if labels.count >= 3, host.count > 24,
           ["magazine", "newsletter", "articles"].contains(labels[0]) {
            return labels.dropFirst().joined(separator: ".")
        }
        return host
    }

    private static func compactRssHubDisplayRoute(_ raw: String) -> String {
        guard let parsed = FeedURLValidator.parseRssHubRoute(raw) else {
            let stripped = raw.split(separator: "?", maxSplits: 1).first.map(String.init) ?? raw
            return stripped.hasSuffix("/") ? String(stripped.dropLast()) : stripped
        }
        let pathOnly = parsed.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? parsed.path
        let segments = pathOnly.split(separator: "/").map(String.init)
        guard !segments.isEmpty else {
            return "rsshub://\(parsed.namespace)"
        }
        if segments.count == 1 {
            return "rsshub://\(parsed.namespace)/\(segments[0])"
        }
        let entityContainers: Set<String> = [
            "user", "channel", "board", "release", "subreddit", "space", "tag", "u", "c"
        ]
        if entityContainers.contains(segments[0].lowercased()) {
            return "rsshub://\(parsed.namespace)/\(segments[0])/\(segments[1])"
        }
        if segments.count == 2 {
            let twoSegment = "rsshub://\(parsed.namespace)/\(segments[0])/\(segments[1])"
            let trailingQualifiers: Set<String> = [
                "24h", "daily", "weekly", "monthly", "any", "all", "global", "latest"
            ]
            if twoSegment.count <= 24 && !trailingQualifiers.contains(segments[1].lowercased()) {
                return twoSegment
            }
        }
        return "rsshub://\(parsed.namespace)/\(segments[0])"
    }
}

public struct PlatformRouteBuilderDTO: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let platform: String
    public let icon: String
    public let placeholder: String
    public let example: String
    public let hint: String
    public let routeTemplate: String
    public let siteDomain: String
    public let languages: [String]

    enum CodingKeys: String, CodingKey {
        case id
        case platform
        case icon
        case placeholder
        case example
        case hint
        case routeTemplate = "route_template"
        case siteDomain = "site_domain"
        case languages
    }

    public init(
        id: String,
        platform: String,
        icon: String,
        placeholder: String,
        example: String,
        hint: String,
        routeTemplate: String,
        siteDomain: String,
        languages: [String]
    ) {
        self.id = id
        self.platform = platform
        self.icon = icon
        self.placeholder = placeholder
        self.example = example
        self.hint = hint
        self.routeTemplate = routeTemplate
        self.siteDomain = siteDomain
        self.languages = languages
    }

    public var isRssHubTemplate: Bool {
        FeedURLValidator.isRssHubScheme(routeTemplate)
    }

    public func buildRouteURL(from rawInput: String) -> String? {
        FeedURLValidator.buildRouteURL(
            template: routeTemplate,
            rawInput: rawInput,
            siteDomain: siteDomain
        )
    }
}

/// Dynamic topic Starter Pack for one-tap batch feed subscriptions.
public struct FeedStarterPackDTO: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let slug: String
    public let title: [String: String]
    public let subtitle: [String: String]
    public let icon: String
    public let accentToken: String
    public let languages: [String]
    public let itemIDs: [String]
    public let items: [FeedDirectoryItemDTO]
    public let generatedAt: String?

    enum CodingKeys: String, CodingKey {
        case id
        case slug
        case title
        case subtitle
        case icon
        case accentToken = "accent_token"
        case languages
        case itemIDs = "item_ids"
        case items
        case generatedAt = "generated_at"
    }

    public init(
        id: String,
        slug: String,
        title: [String: String],
        subtitle: [String: String],
        icon: String,
        accentToken: String,
        languages: [String],
        itemIDs: [String],
        items: [FeedDirectoryItemDTO] = [],
        generatedAt: String? = nil
    ) {
        self.id = id
        self.slug = slug
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.accentToken = accentToken
        self.languages = languages
        self.itemIDs = itemIDs
        self.items = items
        self.generatedAt = generatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try container.decode(String.self, forKey: .id)
        self.id = decodedID
        self.slug = try container.decodeIfPresent(String.self, forKey: .slug) ?? decodedID
        self.title = try container.decode([String: String].self, forKey: .title)
        self.subtitle = try container.decode([String: String].self, forKey: .subtitle)
        self.icon = try container.decode(String.self, forKey: .icon)
        self.accentToken = try container.decodeIfPresent(String.self, forKey: .accentToken) ?? "blue"
        self.languages = try container.decodeIfPresent([String].self, forKey: .languages) ?? []
        self.itemIDs = try container.decodeIfPresent([String].self, forKey: .itemIDs) ?? []
        self.items = try container.decodeIfPresent([FeedDirectoryItemDTO].self, forKey: .items) ?? []
        self.generatedAt = try container.decodeIfPresent(String.self, forKey: .generatedAt)
    }

    /// Hydrates `items` from `itemsByID` when a wire payload provides `item_ids` without inline `items`.
    public func hydrated(using itemsByID: [String: FeedDirectoryItemDTO]) -> FeedStarterPackDTO {
        if !items.isEmpty {
            return self
        }
        var seen = Set<String>()
        let resolved = itemIDs.compactMap { itemID -> FeedDirectoryItemDTO? in
            guard seen.insert(itemID).inserted else { return nil }
            return itemsByID[itemID]
        }
        return FeedStarterPackDTO(
            id: id,
            slug: slug,
            title: title,
            subtitle: subtitle,
            icon: icon,
            accentToken: accentToken,
            languages: languages,
            itemIDs: itemIDs,
            items: resolved,
            generatedAt: generatedAt
        )
    }

    /// Filters hydrated items to those currently subscribable given Edge's `rsshub_enabled` capability.
    public func availableItems(rsshubEnabled: Bool) -> [FeedDirectoryItemDTO] {
        items.filter { $0.isAvailable(rsshubEnabled: rsshubEnabled) }
    }

    /// Filters hydrated items strictly to those subscribable AND matching `allowedLanguages` (when non-nil),
    /// ensuring zero foreign-language leakage for single-language or opted-in bilingual users.
    public func availableItems(
        rsshubEnabled: Bool,
        allowedLanguages: Set<String>?,
        normalizeLanguage: (String) -> String
    ) -> [FeedDirectoryItemDTO] {
        items.filter { item in
            guard item.isAvailable(rsshubEnabled: rsshubEnabled) else { return false }
            guard let allowedLanguages, !allowedLanguages.isEmpty else { return true }
            return allowedLanguages.contains(normalizeLanguage(item.language))
        }
    }

    /// Resolves the best localized title for a BCP-47 locale identifier (falls back cleanly to `"en"`).
    public func localizedTitle(
        for localeIdentifier: String = Locale.preferredLanguages.first ?? Locale.current.identifier
    ) -> String {
        Self.resolveLocalizedValue(from: title, localeIdentifier: localeIdentifier, fallback: slug)
    }

    /// Resolves the best localized subtitle for a BCP-47 locale identifier (falls back cleanly to `"en"`).
    public func localizedSubtitle(
        for localeIdentifier: String = Locale.preferredLanguages.first ?? Locale.current.identifier
    ) -> String {
        Self.resolveLocalizedValue(from: subtitle, localeIdentifier: localeIdentifier, fallback: "")
    }

    /// Orders starter packs so packs matching preferred languages appear first, mirroring Edge
    /// `hydrateStarterPacks` tie-breaking deterministically.
    public static func orderedForLanguages(
        _ packs: [FeedStarterPackDTO],
        preferredLanguages: [String]?,
        normalizeLanguage: (String) -> String
    ) -> [FeedStarterPackDTO] {
        guard let preferredLanguages, !preferredLanguages.isEmpty else {
            return packs
        }
        var langRank: [String: Int] = [:]
        for (idx, raw) in preferredLanguages.enumerated() {
            let key = normalizeLanguage(raw).lowercased()
            if !key.isEmpty, langRank[key] == nil {
                langRank[key] = idx
            }
        }
        guard !langRank.isEmpty else { return packs }

        struct Scored {
            let pack: FeedStarterPackDTO
            let originalIndex: Int
            let hasMatch: Bool
            let bestPrefRank: Int
            let matchFraction: Double
        }

        let scored: [Scored] = packs.enumerated().map { idx, pack in
            var bestRank = Int.max
            var matchingItems = 0
            for lang in pack.languages {
                if let rank = langRank[normalizeLanguage(lang).lowercased()], rank < bestRank {
                    bestRank = rank
                }
            }
            for item in pack.items {
                let key = normalizeLanguage(item.language).lowercased()
                if let rank = langRank[key] {
                    matchingItems += 1
                    if rank < bestRank {
                        bestRank = rank
                    }
                }
            }
            let fraction = pack.items.isEmpty ? 0.0 : Double(matchingItems) / Double(pack.items.count)
            return Scored(
                pack: pack,
                originalIndex: idx,
                hasMatch: bestRank != Int.max,
                bestPrefRank: bestRank,
                matchFraction: fraction
            )
        }

        return scored.sorted { lhs, rhs in
            if lhs.hasMatch != rhs.hasMatch { return lhs.hasMatch }
            if lhs.bestPrefRank != rhs.bestPrefRank { return lhs.bestPrefRank < rhs.bestPrefRank }
            if lhs.matchFraction != rhs.matchFraction { return lhs.matchFraction > rhs.matchFraction }
            return lhs.originalIndex < rhs.originalIndex
        }.map(\.pack)
    }

    private static func resolveLocalizedValue(
        from map: [String: String],
        localeIdentifier: String,
        fallback: String
    ) -> String {
        let cleaned = localeIdentifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
        if let exact = map[cleaned], !exact.isEmpty {
            return exact
        }
        let lower = cleaned.lowercased()
        let parts = lower.split(separator: "-").map(String.init)
        if let primary = parts.first, !primary.isEmpty {
            if primary == "zh" || primary == "cmn" {
                let isTraditional = parts.contains("hant")
                    || parts.contains("tw")
                    || parts.contains("hk")
                    || parts.contains("mo")
                let primaryKey = isTraditional ? "zh-Hant" : "zh-Hans"
                let secondaryKey = isTraditional ? "zh-Hans" : "zh-Hant"
                if let matched = map[primaryKey], !matched.isEmpty {
                    return matched
                }
                if let alt = map[secondaryKey], !alt.isEmpty {
                    return alt
                }
            } else if let matched = map[primary], !matched.isEmpty {
                return matched
            }
        }
        if let english = map["en"], !english.isEmpty {
            return english
        }
        if let anyNonEmpty = map.sorted(by: { $0.key < $1.key }).first(where: { !$0.value.isEmpty })?.value {
            return anyNonEmpty
        }
        return fallback
    }
}

/// Pure structural configuration payload (`shared/feed-directory-config.json` / `feed-directory-config.json`).
/// Contains ONLY generic protocol `route_builders` — strictly ZERO hardcoded publication names, feed URLs, or `item_ids`.
public struct FeedDirectoryConfigDTO: Codable, Equatable, Sendable {
    public let contractVersion: Int
    public let routeBuilders: [PlatformRouteBuilderDTO]

    enum CodingKeys: String, CodingKey {
        case contractVersion = "contract_version"
        case routeBuilders = "route_builders"
    }

    public init(
        contractVersion: Int = 2,
        routeBuilders: [PlatformRouteBuilderDTO]
    ) {
        self.contractVersion = contractVersion
        self.routeBuilders = routeBuilders
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.contractVersion = try container.decodeIfPresent(Int.self, forKey: .contractVersion) ?? 2
        self.routeBuilders = try container.decodeIfPresent([PlatformRouteBuilderDTO].self, forKey: .routeBuilders) ?? []
    }
}

/// Live Edge `GET /v1/feeds/directory` wire response DTO.
public struct FeedDirectoryResponseDTO: Codable, Equatable, Sendable {
    public let contractVersion: Int
    public let capabilities: FeedDirectoryCapabilitiesDTO
    public let availableLanguages: [FeedDirectoryLanguageCountDTO]
    public let availableCategories: [String]
    public let items: [FeedDirectoryItemDTO]
    public let writers: [FeedDirectoryItemDTO]
    public let routeBuilders: [PlatformRouteBuilderDTO]
    public let starterPacks: [FeedStarterPackDTO]
    public let generatedAt: String?

    enum CodingKeys: String, CodingKey {
        case contractVersion = "contract_version"
        case capabilities
        case availableLanguages = "available_languages"
        case availableCategories = "available_categories"
        case items
        case writers
        case routeBuilders = "route_builders"
        case starterPacks = "starter_packs"
        case generatedAt = "generated_at"
    }

    public init(
        contractVersion: Int = 1,
        capabilities: FeedDirectoryCapabilitiesDTO,
        availableLanguages: [FeedDirectoryLanguageCountDTO],
        availableCategories: [String],
        items: [FeedDirectoryItemDTO],
        writers: [FeedDirectoryItemDTO] = [],
        routeBuilders: [PlatformRouteBuilderDTO],
        starterPacks: [FeedStarterPackDTO] = [],
        generatedAt: String? = nil
    ) {
        self.contractVersion = contractVersion
        self.capabilities = capabilities
        self.availableLanguages = availableLanguages
        self.availableCategories = availableCategories
        self.items = items
        self.writers = writers
        self.routeBuilders = routeBuilders
        self.starterPacks = starterPacks
        self.generatedAt = generatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.contractVersion = try container.decode(Int.self, forKey: .contractVersion)
        self.capabilities = try container.decode(FeedDirectoryCapabilitiesDTO.self, forKey: .capabilities)
        self.availableLanguages = try container.decodeIfPresent([FeedDirectoryLanguageCountDTO].self, forKey: .availableLanguages) ?? []
        self.availableCategories = try container.decodeIfPresent([String].self, forKey: .availableCategories) ?? []
        self.items = try container.decodeIfPresent([FeedDirectoryItemDTO].self, forKey: .items) ?? []
        self.writers = try container.decodeIfPresent([FeedDirectoryItemDTO].self, forKey: .writers) ?? []
        self.routeBuilders = try container.decodeIfPresent([PlatformRouteBuilderDTO].self, forKey: .routeBuilders) ?? []
        self.starterPacks = try container.decodeIfPresent([FeedStarterPackDTO].self, forKey: .starterPacks) ?? []
        self.generatedAt = try container.decodeIfPresent(String.self, forKey: .generatedAt)
    }
}

/// Live Edge `POST /v1/feeds/resolve` request payload.
public struct FeedResolveRequestDTO: Codable, Equatable, Sendable {
    public let input: String
    public let langs: [String]?

    public init(input: String, langs: [String]? = nil) {
        self.input = input
        self.langs = langs
    }
}

public struct FeedResolveCandidateDTO: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let feedURL: String
    public let fallbackFeedURL: String?
    public let siteURL: String
    public let siteDomain: String
    public let language: String?
    public let categories: [String]
    public let sourceKind: String
    public let transport: String
    public let discoveredVia: String
    public let iconURL: String?

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case subtitle
        case feedURL = "feed_url"
        case fallbackFeedURL = "fallback_feed_url"
        case siteURL = "site_url"
        case siteDomain = "site_domain"
        case language
        case categories
        case sourceKind = "source_kind"
        case transport
        case discoveredVia = "discovered_via"
        case iconURL = "icon_url"
    }

    public init(
        id: String,
        title: String,
        subtitle: String,
        feedURL: String,
        fallbackFeedURL: String? = nil,
        siteURL: String,
        siteDomain: String,
        language: String? = nil,
        categories: [String] = [],
        sourceKind: String = "feed",
        transport: String = "direct_rss",
        discoveredVia: String = "directory",
        iconURL: String? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.feedURL = feedURL
        self.fallbackFeedURL = fallbackFeedURL
        self.siteURL = siteURL
        self.siteDomain = siteDomain
        self.language = language
        self.categories = categories
        self.sourceKind = sourceKind
        self.transport = transport
        self.discoveredVia = discoveredVia
        self.iconURL = iconURL
    }

    public var isRssHub: Bool {
        transport == "rsshub" || FeedURLValidator.isRssHubScheme(feedURL)
    }

    public func toDirectoryItemDTO() -> FeedDirectoryItemDTO {
        FeedDirectoryItemDTO(
            id: id,
            title: title,
            subtitle: subtitle,
            feedURL: feedURL,
            fallbackFeedURL: fallbackFeedURL,
            siteURL: siteURL,
            siteDomain: siteDomain,
            language: language ?? "en",
            categories: categories,
            sourceKind: sourceKind,
            transport: transport,
            iconURL: iconURL
        )
    }
}

/// Live Edge `POST /v1/feeds/resolve` wire response DTO.
public struct FeedResolveResponseDTO: Codable, Equatable, Sendable {
    public let contractVersion: Int
    public let queryKind: String
    public let candidates: [FeedResolveCandidateDTO]
    public let routeBuilders: [PlatformRouteBuilderDTO]

    enum CodingKeys: String, CodingKey {
        case contractVersion = "contract_version"
        case queryKind = "query_kind"
        case candidates
        case routeBuilders = "route_builders"
    }

    public init(
        contractVersion: Int = 1,
        queryKind: String,
        candidates: [FeedResolveCandidateDTO],
        routeBuilders: [PlatformRouteBuilderDTO]
    ) {
        self.contractVersion = contractVersion
        self.queryKind = queryKind
        self.candidates = candidates
        self.routeBuilders = routeBuilders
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
