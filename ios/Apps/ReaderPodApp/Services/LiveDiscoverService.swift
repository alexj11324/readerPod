import Foundation
import os
import ReaderPodCore

// MARK: - Live Discover API DTOs (`GET /v1/discover/feed`, `GET /v1/discover/related`, `POST /v1/discover/signals`)

public struct LiveDiscoverFeedResponse: Codable, Equatable, Sendable {
    public let personalizationState: String?
    public let rankingEngine: String?
    public let generatedAt: String?
    public let sections: [LiveDiscoverSection]

    enum CodingKeys: String, CodingKey {
        case personalizationState = "personalization_state"
        case rankingEngine = "ranking_engine"
        case generatedAt = "generated_at"
        case sections
    }

    public init(
        personalizationState: String? = nil,
        rankingEngine: String? = nil,
        generatedAt: String? = nil,
        sections: [LiveDiscoverSection]
    ) {
        self.personalizationState = personalizationState
        self.rankingEngine = rankingEngine
        self.generatedAt = generatedAt
        self.sections = sections
    }
}

public struct LiveDiscoverSection: Codable, Equatable, Sendable, Identifiable {
    public var id: String { sectionKey }
    public let sectionKey: String
    public let title: String
    public let subtitle: String?
    public let cards: [LiveDiscoverCard]

    enum CodingKeys: String, CodingKey {
        case sectionKey = "section_key"
        case slug
        case key
        case id
        case title
        case subtitle
        case cards
        case items
    }

    public init(
        sectionKey: String,
        title: String,
        subtitle: String? = nil,
        cards: [LiveDiscoverCard]
    ) {
        self.sectionKey = sectionKey
        self.title = title
        self.subtitle = subtitle
        self.cards = cards
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let resolvedKey = Self.firstString(in: container, keys: [.sectionKey, .slug, .key, .id]) ?? "top_picks"
        self.sectionKey = resolvedKey
        self.title = Self.firstString(in: container, keys: [.title]) ?? Self.defaultTitle(for: resolvedKey)
        self.subtitle = Self.firstString(in: container, keys: [.subtitle])
        if let decodedCards = try? container.decodeIfPresent([LiveDiscoverCard].self, forKey: .cards) {
            self.cards = decodedCards
        } else if let decodedItems = try? container.decodeIfPresent([LiveDiscoverCard].self, forKey: .items) {
            self.cards = decodedItems
        } else {
            self.cards = []
        }
    }

    private static func firstString(
        in container: KeyedDecodingContainer<CodingKeys>,
        keys: [CodingKeys]
    ) -> String? {
        for key in keys {
            if let value = try? container.decodeIfPresent(String.self, forKey: key), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sectionKey, forKey: .sectionKey)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(subtitle, forKey: .subtitle)
        try container.encode(cards, forKey: .cards)
    }

    public var isPersonalized: Bool {
        switch sectionKey {
        case "for_you", "because_you_read", "favorite_authors":
            return true
        default:
            return false
        }
    }

    public var mappedSectionKey: DiscoverSectionKey {
        if let exact = DiscoverSectionKey(rawValue: sectionKey) {
            return exact
        }
        switch sectionKey {
        case "deep_reads":
            return .timelessClassics
        case "five_min_reads":
            return .becauseYouRead
        case "rising":
            return .trending
        case "topics":
            return .favoriteAuthors
        default:
            return .topPicks
        }
    }

    public static func defaultTitle(for key: String) -> String {
        switch key {
        case "top_picks": return "Top Picks"
        case "for_you": return "For You"
        case "deep_reads": return "Deep Reads"
        case "five_min_reads": return "5-Min Reads"
        case "rising": return "Rising"
        case "topics": return "Topics"
        case "because_you_read": return "Because You Read"
        case "trending": return "Trending"
        case "favorite_authors": return "Favorite Authors"
        case "timeless_classics": return "Timeless Classics"
        default:
            return key
                .replacingOccurrences(of: "_", with: " ")
                .capitalized
        }
    }
}

public struct LiveDiscoverCard: Codable, Equatable, Sendable, Identifiable {
    public var id: String { catalogItemID }
    public let catalogItemID: String
    public let articleID: String
    public let canonicalURL: String
    public let title: String
    public let summary: String
    public let detectedLanguage: String
    public let translatedTitle: String?
    public let translatedSummary: String?
    public let authors: [String]
    public let primaryAuthorID: String?
    public let authorAvatarURL: String?
    public let sourceName: String
    public let sourceDomain: String
    public let coverImageURL: String?
    public let coverImageWidth: Int?
    public let coverImageHeight: Int?
    public let coverImageAspectRatio: Double?
    public let topics: [String]
    public let readingTimeMinutes: Int
    public let publishedAt: String
    public let contentKind: String
    public let audioEnclosureURL: String?
    public let durationSeconds: Int?
    public let reasonLabel: String?
    public let reasonType: String?
    public let publisherSiteName: String?
    public let publisherBrandColor: String?
    public let publisherDarkSurfaceColor: String?
    public let publisherLogoURL: String?
    public let publisherLogoDarkURL: String?
    public let publisherLogoSVGURL: String?
    public let publisherIconURL: String?

    private struct AuthorObject: Codable {
        let name: String
        let slug: String?
        let authorID: String?
        let avatarURL: String?

        enum CodingKeys: String, CodingKey {
            case name
            case slug
            case authorID = "author_id"
            case avatarURL = "avatar_url"
        }
    }

    private struct ReasonObject: Codable {
        let label: String?
        let reasonType: String?

        enum CodingKeys: String, CodingKey {
            case label
            case reasonType = "reason_type"
        }
    }

    enum CodingKeys: String, CodingKey {
        case catalogItemID = "catalog_item_id"
        case id
        case articleID = "article_id"
        case canonicalURL = "canonical_url"
        case url
        case title
        case summary
        case excerpt
        case description
        case detectedLanguage = "detected_language"
        case language
        case translatedTitle = "translated_title"
        case translatedSummary = "translated_summary"
        case authors
        case author
        case authorName = "author_name"
        case primaryAuthorID = "primary_author_id"
        case authorID = "author_id"
        case authorAvatarURL = "author_avatar_url"
        case sourceName = "source_name"
        case publisher
        case source
        case sourceDomain = "source_domain"
        case domain
        case coverImageURL = "cover_image_url"
        case coverImageWidth = "cover_image_width"
        case coverImageHeight = "cover_image_height"
        case coverImageAspectRatio = "cover_image_aspect_ratio"
        case imageURL = "image_url"
        case coverImage = "cover_image"
        case topics
        case tags
        case readingTimeMinutes = "reading_time_minutes"
        case estimatedMinutes = "estimated_minutes"
        case readingMinutes = "reading_minutes"
        case publishedAt = "published_at"
        case contentKind = "content_kind"
        case audioEnclosureURL = "audio_enclosure_url"
        case durationSeconds = "duration_seconds"
        case reason
        case reasonLabel = "reason_label"
        case reasonType = "reason_type"
        case publisherSiteName = "publisher_site_name"
        case publisherBrandColor = "publisher_brand_color"
        case publisherDarkSurfaceColor = "publisher_dark_surface_color"
        case publisherLogoURL = "publisher_logo_url"
        case publisherLogoDarkURL = "publisher_logo_dark_url"
        case publisherLogoSVGURL = "publisher_logo_svg_url"
        case publisherIconURL = "publisher_icon_url"
    }

    public init(
        catalogItemID: String,
        articleID: String,
        canonicalURL: String,
        title: String,
        summary: String,
        detectedLanguage: String = "en",
        translatedTitle: String? = nil,
        translatedSummary: String? = nil,
        authors: [String] = [],
        primaryAuthorID: String? = nil,
        authorAvatarURL: String? = nil,
        sourceName: String,
        sourceDomain: String,
        coverImageURL: String? = nil,
        coverImageWidth: Int? = nil,
        coverImageHeight: Int? = nil,
        coverImageAspectRatio: Double? = nil,
        topics: [String] = [],
        readingTimeMinutes: Int = 5,
        publishedAt: String = Date().formatted(.iso8601),
        contentKind: String = "article",
        audioEnclosureURL: String? = nil,
        durationSeconds: Int? = nil,
        reasonLabel: String? = nil,
        reasonType: String? = nil,
        publisherSiteName: String? = nil,
        publisherBrandColor: String? = nil,
        publisherDarkSurfaceColor: String? = nil,
        publisherLogoURL: String? = nil,
        publisherLogoDarkURL: String? = nil,
        publisherLogoSVGURL: String? = nil,
        publisherIconURL: String? = nil
    ) {
        self.catalogItemID = catalogItemID
        self.articleID = articleID
        self.canonicalURL = canonicalURL
        self.title = title
        self.summary = summary
        self.detectedLanguage = detectedLanguage
        self.translatedTitle = translatedTitle
        self.translatedSummary = translatedSummary
        self.authors = authors
        self.primaryAuthorID = primaryAuthorID
        self.authorAvatarURL = authorAvatarURL
        self.sourceName = sourceName
        self.sourceDomain = sourceDomain
        self.coverImageURL = coverImageURL
        self.coverImageWidth = coverImageWidth
        self.coverImageHeight = coverImageHeight
        self.coverImageAspectRatio = coverImageAspectRatio
        self.topics = topics
        self.readingTimeMinutes = max(1, readingTimeMinutes)
        self.publishedAt = publishedAt
        self.contentKind = contentKind
        self.audioEnclosureURL = audioEnclosureURL
        self.durationSeconds = durationSeconds
        self.reasonLabel = reasonLabel
        self.reasonType = reasonType
        self.publisherSiteName = publisherSiteName
        self.publisherBrandColor = publisherBrandColor
        self.publisherDarkSurfaceColor = publisherDarkSurfaceColor
        self.publisherLogoURL = publisherLogoURL
        self.publisherLogoDarkURL = publisherLogoDarkURL
        self.publisherLogoSVGURL = publisherLogoSVGURL
        self.publisherIconURL = publisherIconURL
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let resolvedURL = Self.firstString(in: container, keys: [.canonicalURL, .url]) ?? ""
        let resolvedID = Self.firstString(in: container, keys: [.catalogItemID, .id]) ?? resolvedURL
        self.catalogItemID = resolvedID.isEmpty ? UUID().uuidString : resolvedID
        self.articleID = Self.firstString(in: container, keys: [.articleID]) ?? self.catalogItemID
        self.canonicalURL = resolvedURL
        self.title = Self.firstString(in: container, keys: [.title]) ?? "Untitled Article"
        self.summary = Self.firstString(in: container, keys: [.summary, .excerpt, .description]) ?? ""
        self.detectedLanguage = Self.firstString(in: container, keys: [.detectedLanguage, .language]) ?? "en"
        self.translatedTitle = Self.firstString(in: container, keys: [.translatedTitle])
        self.translatedSummary = Self.firstString(in: container, keys: [.translatedSummary])

        var firstAuthorObjectID: String? = nil
        var firstAuthorObjectAvatarURL: String? = nil
        if let authorObjects = try? container.decodeIfPresent([AuthorObject].self, forKey: .authors),
           !authorObjects.isEmpty {
            self.authors = authorObjects
                .map(\.name)
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            firstAuthorObjectID = authorObjects.first(where: { $0.authorID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false })?.authorID?.trimmingCharacters(in: .whitespacesAndNewlines)
            firstAuthorObjectAvatarURL = authorObjects.first(where: { $0.avatarURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false })?.avatarURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let authorStrings = try? container.decodeIfPresent([String].self, forKey: .authors),
                  !authorStrings.isEmpty {
            self.authors = authorStrings
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        } else if let singleAuthor = Self.firstString(in: container, keys: [.authorName, .author]) {
            self.authors = [singleAuthor]
        } else {
            self.authors = []
        }
        self.primaryAuthorID = Self.firstString(in: container, keys: [.primaryAuthorID, .authorID]) ?? firstAuthorObjectID
        self.authorAvatarURL = Self.firstString(in: container, keys: [.authorAvatarURL]) ?? firstAuthorObjectAvatarURL

        let extractedHost = URL(string: resolvedURL)?.host?.replacingOccurrences(of: "www.", with: "") ?? ""
        self.sourceDomain = Self.firstString(in: container, keys: [.sourceDomain, .domain]) ?? extractedHost
        let defaultSource = self.sourceDomain.isEmpty ? "ReaderPod" : self.sourceDomain
        self.sourceName = Self.firstString(in: container, keys: [.sourceName, .publisher, .source]) ?? defaultSource
        self.coverImageURL = Self.firstString(in: container, keys: [.coverImageURL, .imageURL, .coverImage])
        self.coverImageWidth = Self.firstInt(in: container, keys: [.coverImageWidth])
        self.coverImageHeight = Self.firstInt(in: container, keys: [.coverImageHeight])
        self.coverImageAspectRatio = try? container.decodeIfPresent(Double.self, forKey: .coverImageAspectRatio)
        if let decodedTopics = try? container.decodeIfPresent([String].self, forKey: .topics) {
            self.topics = decodedTopics
        } else if let decodedTags = try? container.decodeIfPresent([String].self, forKey: .tags) {
            self.topics = decodedTags
        } else {
            self.topics = []
        }
        let minutes = Self.firstInt(in: container, keys: [.readingTimeMinutes, .estimatedMinutes, .readingMinutes]) ?? 5
        self.readingTimeMinutes = max(1, minutes)
        self.publishedAt = Self.firstString(in: container, keys: [.publishedAt]) ?? Date().formatted(.iso8601)
        self.contentKind = Self.firstString(in: container, keys: [.contentKind]) ?? "article"
        self.audioEnclosureURL = Self.firstString(in: container, keys: [.audioEnclosureURL])
        self.durationSeconds = Self.firstInt(in: container, keys: [.durationSeconds])

        if let reasonObj = try? container.decodeIfPresent(ReasonObject.self, forKey: .reason) {
            self.reasonLabel = reasonObj.label
            self.reasonType = reasonObj.reasonType
        } else if let reasonStr = try? container.decodeIfPresent(String.self, forKey: .reason) {
            self.reasonLabel = reasonStr
            self.reasonType = Self.firstString(in: container, keys: [.reasonType])
        } else {
            self.reasonLabel = Self.firstString(in: container, keys: [.reasonLabel])
            self.reasonType = Self.firstString(in: container, keys: [.reasonType])
        }
        self.publisherSiteName = Self.firstString(in: container, keys: [.publisherSiteName])
        self.publisherBrandColor = Self.firstString(in: container, keys: [.publisherBrandColor])
        self.publisherDarkSurfaceColor = Self.firstString(in: container, keys: [.publisherDarkSurfaceColor])
        self.publisherLogoURL = Self.firstString(in: container, keys: [.publisherLogoURL])
        self.publisherLogoDarkURL = Self.firstString(in: container, keys: [.publisherLogoDarkURL])
        self.publisherLogoSVGURL = Self.firstString(in: container, keys: [.publisherLogoSVGURL])
        self.publisherIconURL = Self.firstString(in: container, keys: [.publisherIconURL])
    }

    private static func firstString(
        in container: KeyedDecodingContainer<CodingKeys>,
        keys: [CodingKeys]
    ) -> String? {
        for key in keys {
            if let value = try? container.decodeIfPresent(String.self, forKey: key), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func firstInt(
        in container: KeyedDecodingContainer<CodingKeys>,
        keys: [CodingKeys]
    ) -> Int? {
        for key in keys {
            if let value = try? container.decodeIfPresent(Int.self, forKey: key) {
                return value
            }
        }
        return nil
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(catalogItemID, forKey: .catalogItemID)
        try container.encode(articleID, forKey: .articleID)
        try container.encode(canonicalURL, forKey: .canonicalURL)
        try container.encode(title, forKey: .title)
        try container.encode(summary, forKey: .summary)
        try container.encode(detectedLanguage, forKey: .detectedLanguage)
        try container.encodeIfPresent(translatedTitle, forKey: .translatedTitle)
        try container.encodeIfPresent(translatedSummary, forKey: .translatedSummary)
        try container.encode(authors, forKey: .authors)
        try container.encodeIfPresent(primaryAuthorID, forKey: .primaryAuthorID)
        try container.encodeIfPresent(authorAvatarURL, forKey: .authorAvatarURL)
        try container.encode(sourceName, forKey: .sourceName)
        try container.encode(sourceDomain, forKey: .sourceDomain)
        try container.encodeIfPresent(coverImageURL, forKey: .coverImageURL)
        try container.encodeIfPresent(coverImageWidth, forKey: .coverImageWidth)
        try container.encodeIfPresent(coverImageHeight, forKey: .coverImageHeight)
        try container.encodeIfPresent(coverImageAspectRatio, forKey: .coverImageAspectRatio)
        try container.encode(topics, forKey: .topics)
        try container.encode(readingTimeMinutes, forKey: .readingTimeMinutes)
        try container.encode(publishedAt, forKey: .publishedAt)
        try container.encode(contentKind, forKey: .contentKind)
        try container.encodeIfPresent(audioEnclosureURL, forKey: .audioEnclosureURL)
        try container.encodeIfPresent(durationSeconds, forKey: .durationSeconds)
        try container.encodeIfPresent(reasonLabel, forKey: .reasonLabel)
        try container.encodeIfPresent(reasonType, forKey: .reasonType)
        try container.encodeIfPresent(publisherSiteName, forKey: .publisherSiteName)
        try container.encodeIfPresent(publisherBrandColor, forKey: .publisherBrandColor)
        try container.encodeIfPresent(publisherDarkSurfaceColor, forKey: .publisherDarkSurfaceColor)
        try container.encodeIfPresent(publisherLogoURL, forKey: .publisherLogoURL)
        try container.encodeIfPresent(publisherLogoDarkURL, forKey: .publisherLogoDarkURL)
        try container.encodeIfPresent(publisherLogoSVGURL, forKey: .publisherLogoSVGURL)
        try container.encodeIfPresent(publisherIconURL, forKey: .publisherIconURL)
    }

    public func toDiscoverCardItem(index: Int, sectionKey: String = "top_picks") -> DiscoverCardItem {
        let tones: [EditorialCoverTone] = [.terracotta, .navy, .slate, .sage, .deepInk, .warmPaper]
        let parsedDate = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(publishedAt))
            ?? (try? Date.ISO8601FormatStyle().parse(publishedAt))
            ?? Date()
        // `authors` is semantic attribution evidence only. Presentation may still fall back to
        // `primaryAuthor`/`sourceName`, but a discovery channel must never become an implicit author
        // that can be muted across unrelated publishers.
        let resolvedAuthors = authors
        let fallbackTopic = topics.first?.capitalized ?? sourceName
        let resolvedReasonKind: DiscoverReasonKind = {
            if let reasonType, let parsed = DiscoverReasonKind(rawValue: reasonType) {
                return parsed
            }
            switch sectionKey {
            case "deep_reads", "timeless_classics":
                return .timelessClassic
            case "rising", "trending":
                return .externalTrending
            case "for_you", "topics":
                return .topicMatch
            case "five_min_reads", "because_you_read":
                return .becauseYouRead
            default:
                return .editorialPick
            }
        }()

        return DiscoverCardItem(
            id: catalogItemID,
            articleID: articleID,
            canonicalURL: canonicalURL,
            sourceName: sourceName,
            sourceDomain: sourceDomain,
            authors: resolvedAuthors,
            primaryAuthorID: primaryAuthorID,
            authorAvatarURL: authorAvatarURL,
            title: title,
            summary: summary,
            detectedLanguage: detectedLanguage,
            translatedTitle: translatedTitle,
            translatedSummary: translatedSummary,
            readingTimeMinutes: max(1, readingTimeMinutes),
            coverImageURL: coverImageURL,
            coverImageWidth: coverImageWidth,
            coverImageHeight: coverImageHeight,
            coverImageAspectRatio: coverImageAspectRatio,
            editorialTone: tones[abs(index) % tones.count],
            topics: topics,
            reasonKind: resolvedReasonKind,
            reasonLabel: reasonLabel ?? fallbackTopic,
            publishedAt: parsedDate,
            // Leave blocks empty before on-demand extraction so ArticleReaderView shows its native loading skeleton
            // instead of flashing a truncated RSS snippet or colliding on a shared placeholder locator ID.
            blocks: [],
            publisherSiteName: publisherSiteName,
            publisherBrandColor: publisherBrandColor,
            publisherDarkSurfaceColor: publisherDarkSurfaceColor,
            publisherLogoURL: publisherLogoURL,
            publisherLogoDarkURL: publisherLogoDarkURL,
            publisherLogoSVGURL: publisherLogoSVGURL,
            publisherIconURL: publisherIconURL
        )
    }
}

/// UI-ready section model preserving the live API section slug, display title, and editorial cards.
public struct LiveDiscoverSectionModel: Identifiable, Equatable, Sendable {
    public var id: String { slug }
    public let slug: String
    public let title: String
    public let subtitle: String?
    public let isPersonalized: Bool
    public let items: [DiscoverCardItem]

    public init(
        slug: String,
        title: String,
        subtitle: String? = nil,
        isPersonalized: Bool = false,
        items: [DiscoverCardItem]
    ) {
        self.slug = slug
        self.title = title
        self.subtitle = subtitle
        self.isPersonalized = isPersonalized
        self.items = items
    }
}

private struct LiveDiscoverRelatedResponse: Decodable {
    let items: [LiveDiscoverCard]?
    let cards: [LiveDiscoverCard]?
    let related: [LiveDiscoverCard]?

    var resolvedCards: [LiveDiscoverCard] {
        items ?? cards ?? related ?? []
    }
}

private struct LiveDiscoverSignalPayload: Encodable, Sendable {
    let itemURL: String
    let signal: String
    let section: String?
    let userID: String?
    let timestamp: String

    enum CodingKeys: String, CodingKey {
        case itemURL = "item_url"
        case signal
        case section
        case userID = "user_id"
        case timestamp
    }
}

struct CachedDiscoverFeedEnvelope: Codable, Sendable {
    let cachedAt: Date
    let topicsKey: String
    let response: LiveDiscoverFeedResponse
    // A missing owner marks the existing unowned format; never use it as a
    // signed response. The legacy cache path is never opened by this format.
    let ownerKey: String?

    static func decodeOwned(from data: Data, ownerKey: String) throws -> Self? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let envelope = try decoder.decode(Self.self, from: data)
        return !ownerKey.isEmpty && envelope.ownerKey == ownerKey ? envelope : nil
    }

    func freshResponse(topicsKey expectedTopics: String, now: Date, ttl: TimeInterval,
                       forceRefresh: Bool) -> LiveDiscoverFeedResponse? {
        let age = now.timeIntervalSince(cachedAt)
        guard !forceRefresh, topicsKey == expectedTopics, age >= 0, age <= ttl,
              !response.sections.isEmpty else { return nil }
        return response
    }
}

/// Main-actor presentation order for one ephemeral identity lease. A cached
/// or unavailable result has no authority to supersede a server denial.
struct DiscoverRequestOrdering {
    enum ResultKind { case cached, live, unavailable, authorizationDenied }

    struct Stamp: Equatable {
        fileprivate let epoch: UUID
        fileprivate let sequence: UInt64
    }

    private let epoch = UUID()
    private var newest: UInt64 = 0
    private var lastAuthoritative: UInt64 = 0
    private(set) var cacheDenied = false

    mutating func begin() -> Stamp {
        newest &+= 1
        return Stamp(epoch: epoch, sequence: newest)
    }

    func isNewest(_ stamp: Stamp) -> Bool {
        stamp.epoch == epoch && stamp.sequence == newest
    }

    mutating func accept(_ kind: ResultKind, for stamp: Stamp) -> Bool {
        guard stamp.epoch == epoch, stamp.sequence > 0, stamp.sequence <= newest else { return false }
        switch kind {
        case .authorizationDenied:
            // A cache-only newer request doesn't trump an actual server decision.
            guard stamp.sequence >= lastAuthoritative else { return false }
            lastAuthoritative = stamp.sequence
            cacheDenied = true
            return true
        case .live:
            guard isNewest(stamp), stamp.sequence >= lastAuthoritative else { return false }
            lastAuthoritative = stamp.sequence
            cacheDenied = false
            return true
        case .cached:
            return isNewest(stamp) && !cacheDenied
        case .unavailable:
            return isNewest(stamp)
        }
    }
}

// MARK: - Live Discover Service (ResilientHTTPClient + Bounded Disk Cache)

public actor LiveDiscoverService {
    public static let shared = LiveDiscoverService()
    public static let cacheTTLSeconds: TimeInterval = 30 * 60
    public static let maxCacheBytes: Int = 2 * 1024 * 1024

    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "LiveDiscoverService")
    private let httpClient: ResilientHTTPClient

    public init(httpClient: ResilientHTTPClient? = nil) {
        if let httpClient {
            self.httpClient = httpClient
            return
        }
        // Signed responses are cached only through the app's owner-bound envelope.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.httpClient = ResilientHTTPClient(transport: URLSession(configuration: configuration))
    }

    public nonisolated static var cacheFileURL: URL? {
        guard let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return cachesDir
            .appendingPathComponent("ReaderPod", isDirectory: true)
            .appendingPathComponent("discover_feed_owner_v2.json")
    }

    /// An unconfigured or signed-out client must not hydrate the old signed feed.
    @MainActor
    public static func loadCachedFeedSnapshot(allowExpired: Bool = true) -> LiveDiscoverFeedResponse? {
        guard let lease = LiveServicesManager.currentClerkLease,
              let envelope = readCacheEnvelope(ownerKey: Self.cacheOwnerKey(for: lease.owner)) else { return nil }
        if !allowExpired, Date().timeIntervalSince(envelope.cachedAt) > cacheTTLSeconds {
            return nil
        }
        return envelope.response
    }

    nonisolated static func cacheOwnerKey(for owner: String, endpoint: URL = LiveServicesManager.apiBaseURL) -> String {
        LocatorBuilder.sha256Hex("readerpod.discover.cache-owner.v1\n\(endpoint.absoluteString)\n\(owner)")
    }

    private static func discoverAuthorization(
        matching expected: LiveServicesManager.ClerkSessionLease? = nil
    ) async -> (lease: LiveServicesManager.ClerkSessionLease, token: String)? {
        guard !Task.isCancelled, let lease = await LiveServicesManager.currentClerkLease,
              expected == nil || expected == lease,
              let token = try? await LiveServicesManager.activeClerkToken(matching: lease),
              await isCurrentDiscoverLease(lease) else { return nil }
        return (lease, token)
    }

    private static func isCurrentDiscoverLease(_ lease: LiveServicesManager.ClerkSessionLease) async -> Bool {
        let current = await LiveServicesManager.currentClerkLease
        return !Task.isCancelled && current == lease
    }

    /// Fetches the live 6-section Discover feed (`GET <API_BASE_URL>/discover/feed`),
    /// caching to `Library/Caches/ReaderPod/discover_feed_owner_v2.json` with a 30-minute TTL.
    public enum FeedLoad: Equatable, Sendable {
        case cached(LiveDiscoverFeedResponse)
        case live(LiveDiscoverFeedResponse, preparedCache: Data?)
        case unavailable
        case authorizationDenied
    }

    nonisolated static func isAuthorizationDenial(_ status: Int) -> Bool {
        status == 401 || status == 403
    }

    func fetchFeed(topics: [String] = [], forceRefresh: Bool = false, allowCachedFeed: Bool = true,
                   expectedLease: LiveServicesManager.ClerkSessionLease? = nil) async -> FeedLoad {
        // An active local lease may use its own cache even if token refresh is offline.
        guard !Task.isCancelled, let lease = await LiveServicesManager.currentClerkLease,
              expectedLease == nil || expectedLease == lease else { return .unavailable }
        let ownerKey = Self.cacheOwnerKey(for: lease.owner)
        let topicsKey = Self.normalizeTopics(topics).joined(separator: ",")
        let cached = allowCachedFeed && !forceRefresh ? Self.readCacheEnvelope(ownerKey: ownerKey) : nil
        let offlineFallback: FeedLoad = cached.map { .cached($0.response) } ?? .unavailable

        if let fresh = cached?.freshResponse(topicsKey: topicsKey, now: Date(),
                                               ttl: Self.cacheTTLSeconds, forceRefresh: forceRefresh),
           await Self.isCurrentDiscoverLease(lease) {
            return .cached(fresh)
        }

        guard let authorization = await Self.discoverAuthorization(matching: lease) else {
            return await Self.isCurrentDiscoverLease(lease) ? offlineFallback : .unavailable
        }
        let endpoint = LiveServicesManager.apiBaseURL.appendingPathComponent("discover/feed")
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            return offlineFallback
        }

        var queryItems: [URLQueryItem] = []
        if !topicsKey.isEmpty {
            queryItems.append(URLQueryItem(name: "topics", value: topicsKey))
        }
        queryItems.append(URLQueryItem(name: "user_id", value: lease.owner))
        if forceRefresh {
            queryItems.append(URLQueryItem(name: "refresh", value: "1"))
        }
        components.queryItems = queryItems

        guard let requestURL = components.url else { return offlineFallback }

        var request = URLRequest(url: requestURL)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = forceRefresh ? 25 : 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(authorization.token)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await httpClient.data(for: request)
            guard await Self.isCurrentDiscoverLease(lease) else { return .unavailable }
            if let http = response as? HTTPURLResponse, Self.isAuthorizationDenial(http.statusCode) {
                return .authorizationDenied
            }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                Self.logger.warning("Live discover feed returned HTTP \(status)")
                return offlineFallback
            }
            let decoded = try JSONDecoder().decode(LiveDiscoverFeedResponse.self, from: data)
            guard !decoded.sections.isEmpty else { return offlineFallback }
            let preparedCache = Self.encodeCacheEnvelope(
                CachedDiscoverFeedEnvelope(cachedAt: Date(), topicsKey: topicsKey, response: decoded, ownerKey: ownerKey)
            )
            return .live(decoded, preparedCache: preparedCache)
        } catch {
            guard await Self.isCurrentDiscoverLease(lease) else { return .unavailable }
            Self.logger.warning("Live discover feed fetch failed: \(error.localizedDescription, privacy: .public)")
            return offlineFallback
        }
    }

    /// Fires a non-blocking user feedback signal (`open`, `save`, `thumbs_up`, `thumbs_down`, `dismiss`)
    /// to `POST <API_BASE_URL>/discover/signals`.
    public func sendSignal(itemURL: String, signal: String, section: String? = nil) async {
        let trimmedURL = itemURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty,
              let authorization = await Self.discoverAuthorization() else { return }

        let endpoint = LiveServicesManager.apiBaseURL.appendingPathComponent("discover/signals")
        let payload = LiveDiscoverSignalPayload(
            itemURL: trimmedURL,
            signal: signal,
            section: section,
            userID: authorization.lease.owner,
            timestamp: Date().formatted(.iso8601)
        )

        guard let body = try? JSONEncoder().encode(payload) else { return }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(authorization.token)", forHTTPHeaderField: "Authorization")

        do {
            let (_, response) = try await httpClient.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                Self.logger.warning("Discover signal '\(signal, privacy: .public)' returned HTTP \(http.statusCode)")
            }
        } catch {
            Self.logger.debug("Discover signal '\(signal, privacy: .public)' skipped: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Queries `GET <API_BASE_URL>/discover/related` for live `"More like this"` recommendations.
    public func fetchRelated(url: String, title: String, limit: Int = 6) async -> [LiveDiscoverCard] {
        guard let authorization = await Self.discoverAuthorization() else { return [] }
        let endpoint = LiveServicesManager.apiBaseURL.appendingPathComponent("discover/related")
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            return []
        }

        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "limit", value: String(max(1, min(limit, 20))))
        ]
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedURL.isEmpty {
            queryItems.append(URLQueryItem(name: "url", value: trimmedURL))
        }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            queryItems.append(URLQueryItem(name: "title", value: trimmedTitle))
        }
        components.queryItems = queryItems

        guard let requestURL = components.url else { return [] }

        var request = URLRequest(url: requestURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(authorization.token)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await httpClient.data(for: request)
            guard await Self.isCurrentDiscoverLease(authorization.lease) else { return [] }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                Self.logger.warning("Discover related endpoint returned HTTP \(status)")
                return []
            }
            if let wrapped = try? JSONDecoder().decode(LiveDiscoverRelatedResponse.self, from: data) {
                return wrapped.resolvedCards
            }
            if let direct = try? JSONDecoder().decode([LiveDiscoverCard].self, from: data) {
                return direct
            }
            Self.logger.warning("Discover related response decoding yielded no recognized payload")
            return []
        } catch {
            Self.logger.warning("Discover related fetch failed: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    /// Converts a live API response into UI-ready section models and legacy `DiscoverSectionModel` arrays.
    public nonisolated static func mapSections(
        from response: LiveDiscoverFeedResponse
    ) -> (liveSections: [LiveDiscoverSectionModel], catalogSections: [DiscoverSectionModel]) {
        var liveSections: [LiveDiscoverSectionModel] = []
        var catalogByKey: [DiscoverSectionKey: [DiscoverCardItem]] = [:]
        var catalogOrder: [DiscoverSectionKey] = []

        for (sectionIndex, section) in response.sections.enumerated() {
            let cards = section.cards.enumerated().map { idx, card in
                card.toDiscoverCardItem(index: sectionIndex * 7 + idx, sectionKey: section.sectionKey)
            }
            guard !cards.isEmpty else { continue }
            liveSections.append(
                LiveDiscoverSectionModel(
                    slug: section.sectionKey,
                    title: section.title,
                    subtitle: section.subtitle,
                    isPersonalized: section.isPersonalized,
                    items: cards
                )
            )
            let mappedKey = section.mappedSectionKey
            if catalogByKey[mappedKey] == nil {
                catalogOrder.append(mappedKey)
                catalogByKey[mappedKey] = cards
            } else {
                catalogByKey[mappedKey, default: []].append(contentsOf: cards)
            }
        }

        let catalogSections = catalogOrder.compactMap { key -> DiscoverSectionModel? in
            guard let cards = catalogByKey[key], !cards.isEmpty else { return nil }
            return DiscoverSectionModel(key: key, items: cards)
        }
        return (liveSections, catalogSections)
    }

    // MARK: - Private Disk Cache Helpers

    private static func normalizeTopics(_ topics: [String]) -> [String] {
        var seen: Set<String> = []
        return topics
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .sorted()
    }

    private nonisolated static func readCacheEnvelope(ownerKey: String) -> CachedDiscoverFeedEnvelope? {
        guard let url = cacheFileURL else { return nil }
        return readCacheEnvelope(ownerKey: ownerKey, from: url)
    }

    private nonisolated static func readCacheEnvelope(ownerKey: String, from url: URL) -> CachedDiscoverFeedEnvelope? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= maxCacheBytes else { return nil }
            return try CachedDiscoverFeedEnvelope.decodeOwned(from: data, ownerKey: ownerKey)
        } catch {
            logger.debug("Ignoring unreadable Discover disk cache: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private nonisolated static func encodeCacheEnvelope(_ envelope: CachedDiscoverFeedEnvelope) -> Data? {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(envelope)
            return data.count <= maxCacheBytes ? data : nil
        } catch {
            logger.warning("Could not prepare the Discover cache.")
            return nil
        }
    }

    // Apply only accepted live results. This bounded atomic write shares the same
    // MainActor turn as authorization ordering, with no reentrant await between them.
    @MainActor
    static func persistAcceptedFeedCache(_ data: Data?, matching lease: LiveServicesManager.ClerkSessionLease) {
        guard let data, data.count <= maxCacheBytes, let url = cacheFileURL,
              LiveServicesManager.currentClerkLease == lease else { return }
        do {
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic])
        } catch {
            logger.warning("Could not write the Discover cache.")
        }
    }

    @MainActor
    static func invalidateDeniedFeedCache(matching lease: LiveServicesManager.ClerkSessionLease) {
        guard let url = cacheFileURL, LiveServicesManager.currentClerkLease == lease else { return }
        do {
            try removeMatchingFeedCache(ownerKey: cacheOwnerKey(for: lease.owner), at: url)
        } catch {
            logger.warning("Could not invalidate the Discover cache.")
        }
    }

    // Read only the v2 cache supplied by the caller and preserve another owner's
    // bytes. Only the ordered presentation commits writes and invalidations.
    @MainActor
    @discardableResult
    static func removeMatchingFeedCache(ownerKey: String, at url: URL) throws -> Bool {
        guard readCacheEnvelope(ownerKey: ownerKey, from: url) != nil else { return false }
        try FileManager.default.removeItem(at: url)
        return true
    }
}
