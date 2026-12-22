import Foundation
import os
import ReaderPodCore

// MARK: - Live Discover API DTOs (`GET /v1/discover/feed`, `GET /v1/discover/related`, `POST /v1/discover/signals`, `POST /v1/discover/preferences/reset`)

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
    public let hasMore: Bool?
    public let cards: [LiveDiscoverCard]

    private struct SkippedCardElement: Decodable {}

    enum CodingKeys: String, CodingKey {
        case sectionKey = "section_key"
        case slug
        case key
        case id
        case title
        case subtitle
        case hasMore = "has_more"
        case cards
        case items
    }

    public init(
        sectionKey: String,
        title: String,
        subtitle: String? = nil,
        hasMore: Bool? = nil,
        cards: [LiveDiscoverCard]
    ) {
        self.sectionKey = sectionKey
        self.title = title
        self.subtitle = subtitle
        self.hasMore = hasMore
        self.cards = cards
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let resolvedKey = Self.firstString(in: container, keys: [.sectionKey, .slug, .key, .id]) ?? "top_picks"
        self.sectionKey = resolvedKey
        self.title = Self.firstString(in: container, keys: [.title]) ?? Self.defaultTitle(for: resolvedKey)
        self.subtitle = Self.firstString(in: container, keys: [.subtitle])
        self.hasMore = try? container.decodeIfPresent(Bool.self, forKey: .hasMore)
        if let decodedCards = Self.decodeLossyCards(in: container, forKey: .cards, sectionKey: resolvedKey) {
            self.cards = decodedCards
        } else if let decodedItems = Self.decodeLossyCards(in: container, forKey: .items, sectionKey: resolvedKey) {
            self.cards = decodedItems
        } else {
            self.cards = []
        }
    }

    private static func decodeLossyCards(
        in container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys,
        sectionKey: String
    ) -> [LiveDiscoverCard]? {
        guard container.contains(key) else { return nil }
        guard var arrayContainer = try? container.nestedUnkeyedContainer(forKey: key) else {
            return nil
        }
        var decoded: [LiveDiscoverCard] = []
        var skippedCount = 0
        while !arrayContainer.isAtEnd {
            do {
                let card = try arrayContainer.decode(LiveDiscoverCard.self)
                decoded.append(card)
            } catch {
                skippedCount += 1
                _ = try? arrayContainer.decode(SkippedCardElement.self)
            }
        }
        if skippedCount > 0 {
            LiveDiscoverService.logger.warning(
                "Skipped \(skippedCount) malformed card(s) in Discover section '\(sectionKey, privacy: .public)' while preserving \(decoded.count) valid card(s)"
            )
        }
        return decoded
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
        try container.encodeIfPresent(hasMore, forKey: .hasMore)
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

    public static let knownLocalizedSlugs: Set<String> = [
        "top_picks",
        "for_you",
        "deep_reads",
        "five_min_reads",
        "rising",
        "topics",
        "because_you_read",
        "trending",
        "favorite_authors",
        "timeless_classics"
    ]

    /// Returns the localized title for known Discover section slugs instead of showing raw
    /// English server titles on non-English devices, falling back to `serverTitle` for custom slugs.
    public static func localizedTitle(for key: String, serverTitle: String? = nil) -> String {
        if knownLocalizedSlugs.contains(key) {
            return defaultTitle(for: key)
        }
        let trimmed = serverTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? defaultTitle(for: key) : trimmed
    }

    public static func defaultTitle(for key: String) -> String {
        switch key {
        case "top_picks": return String(localized: "Top Stories")
        case "for_you": return String(localized: "For You")
        case "deep_reads": return String(localized: "Deep Reads")
        case "five_min_reads": return String(localized: "5-Min Reads")
        case "rising": return String(localized: "Rising")
        case "topics": return String(localized: "Topics")
        case "because_you_read": return String(localized: "Because You Read")
        case "trending": return String(localized: "Trending")
        case "favorite_authors": return String(localized: "Favorite Authors")
        case "timeless_classics": return String(localized: "Timeless Classics")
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
    public let publishedAt: Date?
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
        readingTimeMinutes: Int = 0,
        publishedAt: String? = nil,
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
        self.readingTimeMinutes = max(0, readingTimeMinutes)
        self.publishedAt = Self.parsePublicationDate(publishedAt)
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
        self.title = Self.firstString(in: container, keys: [.title]) ?? String(localized: "Untitled Article")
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
        let minutes = Self.firstInt(in: container, keys: [.readingTimeMinutes, .estimatedMinutes, .readingMinutes]) ?? 0
        self.readingTimeMinutes = max(0, minutes)
        self.publishedAt = Self.parsePublicationDate(Self.firstString(in: container, keys: [.publishedAt]))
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

    private static func parsePublicationDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        let timestamp = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(timestamp))
            ?? (try? Date.ISO8601FormatStyle().parse(timestamp))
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
        try container.encodeIfPresent(
            publishedAt?.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)),
            forKey: .publishedAt
        )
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
            readingTimeMinutes: readingTimeMinutes > 0 ? readingTimeMinutes : Int(ceil(Double(max(0, durationSeconds ?? 0)) / 60)),
            coverImageURL: coverImageURL,
            coverImageWidth: coverImageWidth,
            coverImageHeight: coverImageHeight,
            coverImageAspectRatio: coverImageAspectRatio,
            editorialTone: tones[abs(index) % tones.count],
            topics: topics,
            reasonKind: resolvedReasonKind,
            reasonLabel: reasonLabel ?? fallbackTopic,
            publishedAt: publishedAt ?? .distantPast,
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
    public let hasMore: Bool
    public let items: [DiscoverCardItem]

    public init(
        slug: String,
        title: String,
        subtitle: String? = nil,
        isPersonalized: Bool = false,
        hasMore: Bool = false,
        items: [DiscoverCardItem]
    ) {
        self.slug = slug
        self.title = title
        self.subtitle = subtitle
        self.isPersonalized = isPersonalized
        self.hasMore = hasMore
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

public enum DiscoverSignalKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case open = "open"
    case save = "save"
    case thumbsUp = "thumbs_up"
    case thumbsDown = "thumbs_down"
    case dismiss = "dismiss"
    case undoNotInterested = "undo_not_interested"

    /// Whether recording this interaction invalidates passive feed freshness so the next
    /// online Discover visit fetches server-rotated rankings while preserving the offline cache.
    public var invalidatesFeedFreshness: Bool { true }

    /// Whether this signal optimistically removes the article from all sections in the live
    /// Discover feed and persisted offline cache.
    public var removesItemFromFeedCache: Bool {
        self == .dismiss || self == .thumbsDown
    }
}

private struct LiveDiscoverSignalPayload: Encodable, Sendable {
    let itemURL: String
    let signal: String
    let section: String?
    let topics: [String]?
    let sourceDomain: String?
    let userID: String?
    let timestamp: String

    enum CodingKeys: String, CodingKey {
        case itemURL = "item_url"
        case signal
        case section
        case topics
        case sourceDomain = "source_domain"
        case userID = "user_id"
        case timestamp
    }
}

private struct LiveDiscoverResetPreferencesPayload: Encodable, Sendable {
    let scope: String
}

private struct CachedDiscoverFeedEnvelope: Codable, Sendable {
    let cachedAt: Date
    let topicsKey: String
    let response: LiveDiscoverFeedResponse
    let isStale: Bool

    enum CodingKeys: String, CodingKey {
        case cachedAt
        case topicsKey
        case response
        case isStale
    }

    init(
        cachedAt: Date,
        topicsKey: String,
        response: LiveDiscoverFeedResponse,
        isStale: Bool = false
    ) {
        self.cachedAt = cachedAt
        self.topicsKey = topicsKey
        self.response = response
        self.isStale = isStale
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.cachedAt = try container.decode(Date.self, forKey: .cachedAt)
        self.topicsKey = try container.decode(String.self, forKey: .topicsKey)
        self.response = try container.decode(LiveDiscoverFeedResponse.self, forKey: .response)
        self.isStale = try container.decodeIfPresent(Bool.self, forKey: .isStale) ?? false
    }
}

/// Lock-protected in-memory + bounded disk cache for Discover feed snapshots.
/// Supports synchronous non-blocking freshness checks and in-memory staleness/pruning from `@MainActor`
/// without performing disk writes on the main thread, while preserving the last cached payload for offline fallback.
private final class DiscoverFeedCacheStore: Sendable {
    private struct State: Sendable {
        var loadedFromDisk: Bool = false
        var envelope: CachedDiscoverFeedEnvelope? = nil
        var markedStaleWithoutEnvelope: Bool = false
        var mutationGeneration: UInt64 = 0
        var clearGeneration: UInt64 = 0
        var nextFetchSequence: UInt64 = 0
        var lastStoredFetchSequence: UInt64 = 0
    }

    struct FetchToken: Sendable {
        let mutationGeneration: UInt64
        let clearGeneration: UInt64
        let fetchSequence: UInt64
    }

    enum StoreFreshResult: Sendable {
        case stored(CachedDiscoverFeedEnvelope)
        case supersededByNewerFetch
        case invalidatedByClear
    }

    private let fileURL: URL?
    private let maxCacheBytes: Int
    private let nowProvider: @Sendable () -> Date
    private let logger: Logger
    private let state = OSAllocatedUnfairLock<State>(initialState: State())
    private let diskLock = OSAllocatedUnfairLock<Void>(initialState: ())

    init(
        fileURL: URL?,
        maxCacheBytes: Int,
        nowProvider: @escaping @Sendable () -> Date,
        logger: Logger
    ) {
        self.fileURL = fileURL
        self.maxCacheBytes = maxCacheBytes
        self.nowProvider = nowProvider
        self.logger = logger
    }

    func loadSnapshot(allowExpired: Bool, ttlSeconds: TimeInterval) -> LiveDiscoverFeedResponse? {
        let now = nowProvider()
        let (envelope, markedStaleWithoutEnvelope) = readLockedEnvelope()
        guard let envelope else { return nil }
        if !allowExpired {
            guard !markedStaleWithoutEnvelope,
                  !envelope.isStale,
                  now.timeIntervalSince(envelope.cachedAt) <= ttlSeconds,
                  envelope.response.sections.contains(where: { !$0.cards.isEmpty }) else {
                return nil
            }
        }
        return envelope.response
    }

    func freshSnapshot(forTopicsKey topicsKey: String, ttlSeconds: TimeInterval) -> LiveDiscoverFeedResponse? {
        let now = nowProvider()
        let (envelope, markedStaleWithoutEnvelope) = readLockedEnvelope()
        guard let envelope,
              !markedStaleWithoutEnvelope,
              !envelope.isStale,
              envelope.topicsKey == topicsKey,
              now.timeIntervalSince(envelope.cachedAt) <= ttlSeconds,
              envelope.response.sections.contains(where: { !$0.cards.isEmpty }) else {
            return nil
        }
        return envelope.response
    }

    func isStaleOrExpired(topicsKey: String, ttlSeconds: TimeInterval) -> Bool {
        freshSnapshot(forTopicsKey: topicsKey, ttlSeconds: ttlSeconds) == nil
    }

    func currentGeneration() -> UInt64 {
        state.withLock { $0.mutationGeneration }
    }

    func currentClearGeneration() -> UInt64 {
        state.withLock { $0.clearGeneration }
    }

    func beginFetch() -> FetchToken {
        state.withLock { state in
            state.nextFetchSequence &+= 1
            return FetchToken(
                mutationGeneration: state.mutationGeneration,
                clearGeneration: state.clearGeneration,
                fetchSequence: state.nextFetchSequence
            )
        }
    }

    func currentEnvelopeForPersistence(
        expectedGeneration: UInt64? = nil
    ) -> (envelope: CachedDiscoverFeedEnvelope, clearGeneration: UInt64)? {
        ensureLoadedFromDiskIfNeeded()
        return state.withLock { state in
            if let expectedGeneration, state.mutationGeneration != expectedGeneration {
                return nil
            }
            guard let envelope = state.envelope else { return nil }
            return (envelope, state.clearGeneration)
        }
    }

    @discardableResult
    func markStaleInMemory() -> (envelope: CachedDiscoverFeedEnvelope, clearGeneration: UInt64)? {
        ensureLoadedFromDiskIfNeeded()
        return state.withLock { state in
            state.mutationGeneration &+= 1
            guard let existing = state.envelope else {
                state.markedStaleWithoutEnvelope = true
                return nil
            }
            let updated = CachedDiscoverFeedEnvelope(
                cachedAt: existing.cachedAt,
                topicsKey: existing.topicsKey,
                response: existing.response,
                isStale: true
            )
            state.envelope = updated
            return (updated, state.clearGeneration)
        }
    }

    func pruneInMemory(
        expectedGeneration: UInt64? = nil,
        matching shouldRemove: @Sendable (LiveDiscoverCard) -> Bool,
        markStale: Bool = true
    ) -> (previous: LiveDiscoverFeedResponse?, updated: CachedDiscoverFeedEnvelope?, clearGeneration: UInt64) {
        ensureLoadedFromDiskIfNeeded()
        return state.withLock { state in
            if let expectedGeneration, state.mutationGeneration != expectedGeneration {
                return (nil, nil, state.clearGeneration)
            }
            state.mutationGeneration &+= 1
            guard let existing = state.envelope else {
                if markStale {
                    state.markedStaleWithoutEnvelope = true
                }
                return (nil, nil, state.clearGeneration)
            }
            let prunedSections = existing.response.sections.compactMap { section -> LiveDiscoverSection? in
                let remaining = section.cards.filter { !shouldRemove($0) }
                guard !remaining.isEmpty else { return nil }
                return LiveDiscoverSection(
                    sectionKey: section.sectionKey,
                    title: section.title,
                    subtitle: section.subtitle,
                    hasMore: section.hasMore,
                    cards: remaining
                )
            }
            let prunedResponse = LiveDiscoverFeedResponse(
                personalizationState: existing.response.personalizationState,
                rankingEngine: existing.response.rankingEngine,
                generatedAt: existing.response.generatedAt,
                sections: prunedSections
            )
            let updated = CachedDiscoverFeedEnvelope(
                cachedAt: existing.cachedAt,
                topicsKey: existing.topicsKey,
                response: prunedResponse,
                isStale: markStale || existing.isStale
            )
            state.envelope = updated
            return (existing.response, updated, state.clearGeneration)
        }
    }

    @discardableResult
    func restoreInMemory(
        response: LiveDiscoverFeedResponse,
        isStale: Bool = true
    ) -> CachedDiscoverFeedEnvelope {
        ensureLoadedFromDiskIfNeeded()
        let now = nowProvider()
        return state.withLock { state in
            state.mutationGeneration &+= 1
            let restored = CachedDiscoverFeedEnvelope(
                cachedAt: state.envelope?.cachedAt ?? now,
                topicsKey: state.envelope?.topicsKey ?? "",
                response: response,
                isStale: isStale
            )
            state.envelope = restored
            if !isStale {
                state.markedStaleWithoutEnvelope = false
            }
            return restored
        }
    }

    func storeFreshInMemory(
        response: LiveDiscoverFeedResponse,
        topicsKey: String,
        token: FetchToken
    ) -> StoreFreshResult {
        let now = nowProvider()
        return state.withLock { state in
            guard state.clearGeneration == token.clearGeneration else {
                return .invalidatedByClear
            }
            guard token.fetchSequence >= state.lastStoredFetchSequence else {
                return .supersededByNewerFetch
            }
            let becameStaleDuringFetch = state.mutationGeneration != token.mutationGeneration
            if !becameStaleDuringFetch {
                state.markedStaleWithoutEnvelope = false
            }
            let envelope = CachedDiscoverFeedEnvelope(
                cachedAt: now,
                topicsKey: topicsKey,
                response: response,
                isStale: becameStaleDuringFetch
            )
            state.loadedFromDisk = true
            state.envelope = envelope
            state.lastStoredFetchSequence = token.fetchSequence
            return .stored(envelope)
        }
    }

    func persistToDisk(
        _ envelope: CachedDiscoverFeedEnvelope,
        expectedClearGeneration: UInt64,
        expectedFetchSequence: UInt64? = nil
    ) {
        guard let url = fileURL else { return }
        let canPrepare = state.withLock { state -> Bool in
            guard state.clearGeneration == expectedClearGeneration else { return false }
            if let expectedFetchSequence, expectedFetchSequence < state.lastStoredFetchSequence {
                return false
            }
            return true
        }
        guard canPrepare else { return }
        do {
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(envelope)
            guard data.count <= maxCacheBytes else {
                logger.warning("Skipping Discover disk cache write (\(data.count) bytes exceeds cap)")
                return
            }
            try diskLock.withLock {
                let canWrite = state.withLock { state -> Bool in
                    guard state.clearGeneration == expectedClearGeneration else { return false }
                    if let expectedFetchSequence, expectedFetchSequence < state.lastStoredFetchSequence {
                        return false
                    }
                    return true
                }
                guard canWrite else { return }
                try data.write(to: url, options: [.atomic])
            }
        } catch {
            logger.warning("Failed to persist Discover disk cache: \(error.localizedDescription, privacy: .public)")
        }
    }

    func clearAll() {
        state.withLock { state in
            state.loadedFromDisk = true
            state.envelope = nil
            state.markedStaleWithoutEnvelope = false
            state.mutationGeneration &+= 1
            state.clearGeneration &+= 1
            state.lastStoredFetchSequence = state.nextFetchSequence
        }
        guard let url = fileURL else { return }
        diskLock.withLock {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func readLockedEnvelope() -> (envelope: CachedDiscoverFeedEnvelope?, markedStaleWithoutEnvelope: Bool) {
        ensureLoadedFromDiskIfNeeded()
        return state.withLock { ($0.envelope, $0.markedStaleWithoutEnvelope) }
    }

    private func ensureLoadedFromDiskIfNeeded() {
        let alreadyLoaded = state.withLock { $0.loadedFromDisk }
        guard !alreadyLoaded else { return }
        let diskEnvelope = readEnvelopeFromDisk()
        state.withLock { state in
            guard !state.loadedFromDisk else { return }
            state.loadedFromDisk = true
            if state.envelope == nil, let diskEnvelope {
                if state.markedStaleWithoutEnvelope {
                    state.envelope = CachedDiscoverFeedEnvelope(
                        cachedAt: diskEnvelope.cachedAt,
                        topicsKey: diskEnvelope.topicsKey,
                        response: diskEnvelope.response,
                        isStale: true
                    )
                } else {
                    state.envelope = diskEnvelope
                }
            }
        }
    }

    private func readEnvelopeFromDisk() -> CachedDiscoverFeedEnvelope? {
        guard let url = fileURL,
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= maxCacheBytes else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(CachedDiscoverFeedEnvelope.self, from: data)
        } catch {
            logger.debug("Ignoring unreadable Discover disk cache: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}

// MARK: - Live Discover Service (ResilientHTTPClient + Bounded Disk Cache)

public actor LiveDiscoverService {
    public static let shared = LiveDiscoverService()
    /// Passive cache TTL (10 minutes) so returning later in the day picks up new publications
    /// and server-side rotation automatically, while preserving the cached snapshot for offline fallback.
    public static let cacheTTLSeconds: TimeInterval = 10 * 60
    public static let maxCacheBytes: Int = 2 * 1024 * 1024

    /// Resilient pull-to-refresh client for Discover: allows 1 short jittered retry on transient
    /// 502/503/504 responses within a 15s request budget instead of failing immediately on a single blip.
    public static let defaultInteractiveHTTPClient = ResilientHTTPClient(
        configuration: ResilientHTTPClientConfiguration(
            defaultTimeout: 15,
            maxRetries: 1,
            baseBackoffSeconds: 0.35,
            maxBackoffSeconds: 1.5,
            jitterFactor: 0.25,
            retryableStatusCodes: [429, 502, 503, 504],
            circuitBreakerFailureThreshold: 5,
            circuitBreakerCooldownSeconds: 30.0
        ),
        transport: ReaderPodURLSessions.api,
        streamingSession: ReaderPodURLSessions.api
    )

    fileprivate static let logger = Logger(subsystem: "app.readerpod.ios", category: "LiveDiscoverService")
    private let httpClient: ResilientHTTPClient
    private let interactiveHTTPClient: ResilientHTTPClient
    private nonisolated let cacheStore: DiscoverFeedCacheStore
    private let apiBaseURLProvider: @Sendable () -> URL
    private let userIDProvider: @Sendable () async -> String?
    private let authTokenProvider: @Sendable () async throws -> String?
    private let nowProvider: @Sendable () -> Date
    private let telemetry: ReliabilityTelemetryEmitter

    public init(
        httpClient: ResilientHTTPClient = .shared,
        interactiveHTTPClient: ResilientHTTPClient? = nil,
        cacheFileURL: URL? = LiveDiscoverService.cacheFileURL,
        apiBaseURLProvider: @escaping @Sendable () -> URL = { LiveServicesManager.apiBaseURL },
        userIDProvider: @escaping @Sendable () async -> String? = { await MainActor.run { LiveServicesManager.currentUserID } },
        authTokenProvider: @escaping @Sendable () async throws -> String? = { try await ClerkAuthTokenProvider().bearerToken() },
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        telemetry: ReliabilityTelemetryEmitter = LiveServicesManager.reliabilityTelemetry
    ) {
        self.httpClient = httpClient
        self.interactiveHTTPClient = interactiveHTTPClient
            ?? (httpClient === ResilientHTTPClient.shared ? Self.defaultInteractiveHTTPClient : httpClient)
        self.apiBaseURLProvider = apiBaseURLProvider
        self.userIDProvider = userIDProvider
        self.authTokenProvider = authTokenProvider
        self.nowProvider = nowProvider
        self.telemetry = telemetry
        self.cacheStore = DiscoverFeedCacheStore(
            fileURL: cacheFileURL,
            maxCacheBytes: Self.maxCacheBytes,
            nowProvider: nowProvider,
            logger: Self.logger
        )
    }

    public nonisolated static var cacheFileURL: URL? {
        guard let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return cachesDir
            .appendingPathComponent("ReaderPod", isDirectory: true)
            .appendingPathComponent("discover_feed_v1.json")
    }

    /// Synchronously loads the persisted disk-cached Discover feed for instant launch hydration
    /// and offline fallback.
    public nonisolated static func loadCachedFeedSnapshot(allowExpired: Bool = true) -> LiveDiscoverFeedResponse? {
        shared.loadCachedFeedSnapshot(allowExpired: allowExpired)
    }

    /// Synchronously loads this service's cached Discover feed snapshot.
    /// When `allowExpired` is `true`, stale or TTL-expired snapshots are still returned so
    /// offline mode always displays the last refreshed result.
    public nonisolated func loadCachedFeedSnapshot(allowExpired: Bool = true) -> LiveDiscoverFeedResponse? {
        cacheStore.loadSnapshot(allowExpired: allowExpired, ttlSeconds: Self.cacheTTLSeconds)
    }

    /// Returns `true` if no fresh cached snapshot matches `topics` (missing, marked stale after
    /// interaction, or older than `cacheTTLSeconds`).
    public nonisolated func isFeedCacheStaleOrExpired(topics: [String] = []) -> Bool {
        let topicsKey = Self.normalizeTopics(topics).joined(separator: ",")
        return cacheStore.isStaleOrExpired(topicsKey: topicsKey, ttlSeconds: Self.cacheTTLSeconds)
    }

    /// Monotonic generation counter for local cache mutations (prune/restore/stale/clear)
    /// used to prevent stale in-flight actor calls from re-pruning a card restored by Undo.
    public nonisolated func currentCacheGeneration() -> UInt64 {
        cacheStore.currentGeneration()
    }

    /// Synchronously marks the in-memory cache stale without deleting the cached snapshot payload
    /// or performing main-thread disk I/O. Follow up with `markFeedCacheStale()` or `persistCurrentCacheEnvelope()`
    /// to persist the staleness flag to disk.
    public nonisolated func markFeedCacheStaleImmediately() {
        _ = cacheStore.markStaleInMemory()
    }

    /// Synchronously removes matching cards across all sections in the in-memory cached snapshot
    /// and marks the cache stale, returning the previous snapshot for Undo support.
    public nonisolated func pruneCachedFeedImmediately(
        matching shouldRemove: @Sendable (LiveDiscoverCard) -> Bool
    ) -> LiveDiscoverFeedResponse? {
        cacheStore.pruneInMemory(matching: shouldRemove, markStale: true).previous
    }

    /// Synchronously restores a previously backed-up snapshot in memory (used for Undo),
    /// keeping the cache marked stale so the next online visit re-syncs with the server.
    public nonisolated func restoreCachedFeedImmediately(_ response: LiveDiscoverFeedResponse) {
        _ = cacheStore.restoreInMemory(response: response, isStale: true)
    }

    /// Clears both the in-memory and on-disk Discover feed cache (sign-out / cache wipe only).
    public nonisolated func clearCachedFeed() {
        cacheStore.clearAll()
    }

    /// Marks the feed cache stale in memory AND persists the staleness flag to disk
    /// WITHOUT deleting the cached snapshot payload so offline fallback remains intact.
    public func markFeedCacheStale() {
        if let marked = cacheStore.markStaleInMemory() {
            cacheStore.persistToDisk(marked.envelope, expectedClearGeneration: marked.clearGeneration)
        }
    }

    /// Persists the current in-memory cache envelope atomically to disk off the main thread.
    public func persistCurrentCacheEnvelope(expectedGeneration: UInt64? = nil) {
        if let snapshot = cacheStore.currentEnvelopeForPersistence(expectedGeneration: expectedGeneration) {
            cacheStore.persistToDisk(snapshot.envelope, expectedClearGeneration: snapshot.clearGeneration)
        }
    }

    internal nonisolated func currentCacheClearGeneration() -> UInt64 {
        cacheStore.currentClearGeneration()
    }

    internal func persistEnvelopeSnapshotForClearBoundaryTest(
        _ response: LiveDiscoverFeedResponse,
        expectedClearGeneration: UInt64
    ) {
        let envelope = CachedDiscoverFeedEnvelope(
            cachedAt: nowProvider(),
            topicsKey: "",
            response: response,
            isStale: true
        )
        cacheStore.persistToDisk(envelope, expectedClearGeneration: expectedClearGeneration)
    }

    /// Removes cards matching `itemURL` (or any ID in `matchingIDs`) from every section in the
    /// cached snapshot, marks the cache stale, and persists the updated snapshot to disk.
    public func pruneCachedFeed(
        removingURL itemURL: String,
        matchingIDs: Set<String> = [],
        expectedGeneration: UInt64? = nil
    ) {
        let normalizedTargetURL = Self.normalizedCanonicalURLKey(itemURL)
        guard !normalizedTargetURL.isEmpty || !matchingIDs.isEmpty else {
            if expectedGeneration == nil || cacheStore.currentGeneration() == expectedGeneration {
                markFeedCacheStale()
            }
            return
        }
        let (_, updated, clearGeneration) = cacheStore.pruneInMemory(
            expectedGeneration: expectedGeneration,
            matching: { card in
                if !matchingIDs.isEmpty && (matchingIDs.contains(card.catalogItemID) || matchingIDs.contains(card.articleID)) {
                    return true
                }
                if !normalizedTargetURL.isEmpty
                    && Self.normalizedCanonicalURLKey(card.canonicalURL) == normalizedTargetURL {
                    return true
                }
                return false
            },
            markStale: true
        )
        if let updated {
            cacheStore.persistToDisk(updated, expectedClearGeneration: clearGeneration)
        }
    }

    /// Fetches the live 6-section Discover feed (`GET <API_BASE_URL>/discover/feed`),
    /// caching to `Library/Caches/ReaderPod/discover_feed_v1.json` with a 10-minute passive TTL,
    /// bypassing local cache when stale or explicitly force-refreshed, and preserving the last
    /// cached snapshot + honest `AppNetworkErrorCategory` on failure.
    public func fetchFeedResult(
        topics: [String] = [],
        forceRefresh: Bool = false,
        isDeviceOffline: Bool = false,
        trigger: String? = nil
    ) async -> Result<LiveDiscoverFeedResponse, AppNetworkErrorCategory> {
        let normalizedTopics = Self.normalizeTopics(topics)
        let topicsKey = normalizedTopics.joined(separator: ",")

        if !forceRefresh,
           let cached = cacheStore.freshSnapshot(forTopicsKey: topicsKey, ttlSeconds: Self.cacheTTLSeconds) {
            return .success(cached)
        }

        let timer = ReliabilityOperationTimer()
        let resolvedTrigger = trigger ?? (forceRefresh ? "pull_to_refresh" : "background_refresh")
        let networkState = ReliabilityNetworkState(isOffline: isDeviceOffline)

        func recordRefreshOutcome(
            _ outcome: ReliabilityDiscoverRefreshOutcome,
            itemCount: Int = 0,
            errorCategory: ReliabilityErrorCategory = .none,
            httpStatusCode: Int? = nil,
            requestID: String? = nil
        ) {
            telemetry.recordDiscoverRefreshCompleted(
                operationID: timer.operationID,
                outcome: outcome,
                durationMS: timer.elapsedMilliseconds(),
                trigger: resolvedTrigger,
                isForced: forceRefresh,
                itemCount: itemCount,
                errorCategory: errorCategory,
                networkState: networkState,
                cacheHit: .network,
                httpStatusBucket: httpStatusCode.map { ReliabilityErrorCategory.httpStatusBucket(for: $0) },
                requestID: requestID
            )
        }

        let fetchToken = cacheStore.beginFetch()
        let endpoint = apiBaseURLProvider().appendingPathComponent("discover/feed")
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            recordRefreshOutcome(.failed, errorCategory: .fromAppNetworkCategory(.serverUnavailable(statusCode: nil)))
            return .failure(.serverUnavailable(statusCode: nil))
        }

        var queryItems: [URLQueryItem] = []
        if !topicsKey.isEmpty {
            queryItems.append(URLQueryItem(name: "topics", value: topicsKey))
        }
        if let userID = await userIDProvider(), !userID.isEmpty {
            queryItems.append(URLQueryItem(name: "user_id", value: userID))
        }
        if forceRefresh {
            queryItems.append(URLQueryItem(name: "refresh", value: "1"))
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }

        guard let requestURL = components.url else {
            recordRefreshOutcome(.failed, errorCategory: .fromAppNetworkCategory(.serverUnavailable(statusCode: nil)))
            return .failure(.serverUnavailable(statusCode: nil))
        }

        var request = URLRequest(url: requestURL)
        request.httpMethod = "GET"
        // LiveDiscoverService manages its own 10-minute bounded disk cache and staleness flags;
        // once a network refresh is triggered (forceRefresh, stale, or expired), bypass URLCache
        // so server-side rotation is never replayed from an older HTTP cache entry.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            if let token = try await authTokenProvider(), !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
        } catch {
            let category = AppNetworkErrorCategory.classify(error, isDeviceOffline: isDeviceOffline)
            if category.shouldPresentToUser {
                Self.logger.warning("Live discover auth token resolution failed (\(String(describing: category), privacy: .public)): \(error.localizedDescription, privacy: .public)")
            }
            recordRefreshOutcome(
                category == .cancelled ? .cancelled : .failed,
                errorCategory: .fromAppNetworkCategory(category)
            )
            return .failure(category)
        }

        guard !Task.isCancelled else {
            recordRefreshOutcome(.cancelled, errorCategory: .cancelled)
            return .failure(.cancelled)
        }

        let client = forceRefresh ? interactiveHTTPClient : httpClient

        do {
            let (data, response) = try await client.data(for: request)
            guard !Task.isCancelled else {
                recordRefreshOutcome(.cancelled, errorCategory: .cancelled)
                return .failure(.cancelled)
            }
            guard let http = response as? HTTPURLResponse else {
                recordRefreshOutcome(.failed, errorCategory: .http5xx)
                return .failure(.serverUnavailable(statusCode: nil))
            }
            let responseRequestID = http.value(forHTTPHeaderField: "X-Request-Id")
            guard (200...299).contains(http.statusCode) else {
                Self.logger.warning("Live discover feed returned HTTP \(http.statusCode)")
                let body = String(data: data.prefix(2048), encoding: .utf8) ?? ""
                let category = AppNetworkErrorCategory.classify(
                    ResilientHTTPClientError.httpStatus(statusCode: http.statusCode, body: body),
                    isDeviceOffline: isDeviceOffline
                )
                recordRefreshOutcome(
                    category == .cancelled ? .cancelled : .failed,
                    errorCategory: .fromAppNetworkCategory(category),
                    httpStatusCode: http.statusCode,
                    requestID: responseRequestID
                )
                return .failure(category)
            }
            let decoded: LiveDiscoverFeedResponse
            do {
                decoded = try JSONDecoder().decode(LiveDiscoverFeedResponse.self, from: data)
            } catch {
                Self.logger.warning("Live discover feed decode failed: \(error.localizedDescription, privacy: .public)")
                recordRefreshOutcome(
                    .failed,
                    errorCategory: .decodeFailed,
                    httpStatusCode: http.statusCode,
                    requestID: responseRequestID
                )
                return .failure(.decodeFailed)
            }
            guard !Task.isCancelled, cacheStore.currentClearGeneration() == fetchToken.clearGeneration else {
                recordRefreshOutcome(
                    .cancelled,
                    errorCategory: .cancelled,
                    httpStatusCode: http.statusCode,
                    requestID: responseRequestID
                )
                return .failure(.cancelled)
            }
            // Never poison discover_feed_v1.json with an empty-cards payload, and treat a valid
            // HTTP 200 OK with empty sections honestly instead of reporting a fake 5xx outage.
            if decoded.sections.contains(where: { !$0.cards.isEmpty }) {
                switch cacheStore.storeFreshInMemory(
                    response: decoded,
                    topicsKey: topicsKey,
                    token: fetchToken
                ) {
                case .stored(let envelope):
                    cacheStore.persistToDisk(
                        envelope,
                        expectedClearGeneration: fetchToken.clearGeneration,
                        expectedFetchSequence: fetchToken.fetchSequence
                    )
                case .supersededByNewerFetch:
                    break
                case .invalidatedByClear:
                    recordRefreshOutcome(
                        .cancelled,
                        errorCategory: .cancelled,
                        httpStatusCode: http.statusCode,
                        requestID: responseRequestID
                    )
                    return .failure(.cancelled)
                }
            } else {
                Self.logger.info("Live discover feed returned HTTP 200 with zero cards; preserving existing disk cache")
            }
            let totalItemCount = decoded.sections.reduce(0) { $0 + $1.cards.count }
            recordRefreshOutcome(
                .success,
                itemCount: totalItemCount,
                errorCategory: .none,
                httpStatusCode: http.statusCode,
                requestID: responseRequestID
            )
            return .success(decoded)
        } catch {
            let category = AppNetworkErrorCategory.classify(error, isDeviceOffline: isDeviceOffline)
            if category.shouldPresentToUser {
                Self.logger.warning("Live discover feed fetch failed (\(String(describing: category), privacy: .public)): \(error.localizedDescription, privacy: .public)")
            }
            let httpStatusCode: Int? = {
                if case .serverUnavailable(let statusCode) = category {
                    return statusCode
                }
                if case .rateLimited = category {
                    return 429
                }
                if case .httpStatus(let statusCode, _) = error as? ResilientHTTPClientError {
                    return statusCode
                }
                return nil
            }()
            recordRefreshOutcome(
                category == .cancelled ? .cancelled : .failed,
                errorCategory: .fromAppNetworkCategory(category),
                httpStatusCode: httpStatusCode
            )
            return .failure(category)
        }
    }

    /// Fetches the live 6-section Discover feed (`GET <API_BASE_URL>/discover/feed`),
    /// caching to `Library/Caches/ReaderPod/discover_feed_v1.json` with a 10-minute TTL
    /// and falling back to the last persisted cached snapshot when offline or network fails.
    public func fetchFeed(
        topics: [String] = [],
        forceRefresh: Bool = false,
        isDeviceOffline: Bool = false
    ) async -> LiveDiscoverFeedResponse? {
        switch await fetchFeedResult(topics: topics, forceRefresh: forceRefresh, isDeviceOffline: isDeviceOffline) {
        case .success(let response):
            return response
        case .failure:
            return forceRefresh ? nil : cacheStore.loadSnapshot(allowExpired: true, ttlSeconds: Self.cacheTTLSeconds)
        }
    }

    /// Canonical user-signal reporter (`open`, `save`, `thumbs_up`, `thumbs_down`, `dismiss`, `undo_not_interested`)
    /// to `POST <API_BASE_URL>/discover/signals`.
    /// Immediately marks the local Discover cache stale (preserving offline fallback) and, for
    /// dismissal signals, prunes the dismissed article from every section in the cached snapshot.
    public func recordSignal(
        _ signal: DiscoverSignalKind,
        itemURL: String,
        section: String? = nil,
        topics: [String] = [],
        sourceDomain: String? = nil,
        expectedCacheGeneration: UInt64? = nil
    ) async {
        let trimmedURL = itemURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return }

        if let expectedCacheGeneration {
            // Immediate in-memory mutation already ran on @MainActor; only persist if no newer
            // mutation (such as Undo restoring the dismissed card) superseded this generation.
            if cacheStore.currentGeneration() == expectedCacheGeneration {
                persistCurrentCacheEnvelope(expectedGeneration: expectedCacheGeneration)
            }
        } else if signal.removesItemFromFeedCache {
            pruneCachedFeed(removingURL: trimmedURL)
        } else if signal.invalidatesFeedFreshness {
            markFeedCacheStale()
        }

        await postSignalRequest(
            itemURL: trimmedURL,
            signal: signal.rawValue,
            section: section,
            topics: topics,
            sourceDomain: sourceDomain
        )
    }

    /// Fires a non-blocking user feedback signal (`open`, `save`, `thumbs_up`, `thumbs_down`, `dismiss`)
    /// to `POST <API_BASE_URL>/discover/signals`.
    public func sendSignal(
        itemURL: String,
        signal: String,
        section: String? = nil,
        topics: [String] = [],
        sourceDomain: String? = nil
    ) async {
        let normalized = signal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let kind = DiscoverSignalKind(rawValue: normalized) {
            await recordSignal(
                kind,
                itemURL: itemURL,
                section: section,
                topics: topics,
                sourceDomain: sourceDomain
            )
            return
        }
        let trimmedURL = itemURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, !normalized.isEmpty else { return }
        markFeedCacheStale()
        await postSignalRequest(
            itemURL: trimmedURL,
            signal: normalized,
            section: section,
            topics: topics,
            sourceDomain: sourceDomain
        )
    }

    private func postSignalRequest(
        itemURL: String,
        signal: String,
        section: String?,
        topics: [String],
        sourceDomain: String?
    ) async {
        let endpoint = apiBaseURLProvider().appendingPathComponent("discover/signals")
        let userID = await userIDProvider()
        let cleanedTopics = Self.normalizeTopics(topics)
        let cleanedDomain = sourceDomain?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let payload = LiveDiscoverSignalPayload(
            itemURL: itemURL,
            signal: signal,
            section: section,
            topics: cleanedTopics.isEmpty ? nil : cleanedTopics,
            sourceDomain: (cleanedDomain?.isEmpty == false) ? cleanedDomain : nil,
            userID: userID,
            timestamp: nowProvider().formatted(.iso8601)
        )

        guard let body = try? JSONEncoder().encode(payload) else { return }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            if let token = try await authTokenProvider(), !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
        } catch {
            Self.logger.warning("Discover signal '\(signal, privacy: .public)' auth token failed: \(error.localizedDescription, privacy: .public)")
            return
        }

        do {
            let (_, response) = try await httpClient.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                Self.logger.warning("Discover signal '\(signal, privacy: .public)' returned HTTP \(http.statusCode)")
            }
        } catch {
            Self.logger.debug("Discover signal '\(signal, privacy: .public)' skipped: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Updates server-side Discover preferred topics via
    /// `PATCH <API_BASE_URL>/discover/preferences`.
    /// Returns `true` when the backend confirms the update (HTTP 2xx).
    @discardableResult
    public func updatePreferredTopics(_ topics: [String]) async -> Bool {
        let normalized = Array(
            Set(
                topics
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { !$0.isEmpty }
            )
        ).sorted()

        let token: String
        do {
            guard let resolved = try await authTokenProvider(), !resolved.isEmpty else {
                Self.logger.debug("Skipping server Discover topic sync: no active bearer token")
                return false
            }
            token = resolved
        } catch {
            Self.logger.warning("Skipping server Discover topic sync: auth token error \(error.localizedDescription, privacy: .public)")
            return false
        }

        let endpoint = apiBaseURLProvider().appendingPathComponent("discover/preferences")
        struct TopicPreferencesPayload: Encodable {
            let preferred_topics: [String]
        }
        guard let body = try? JSONEncoder().encode(TopicPreferencesPayload(preferred_topics: normalized)) else {
            return false
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "PATCH"
        request.timeoutInterval = 15
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        do {
            let (_, response) = try await httpClient.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                Self.logger.warning("Discover preferred topics update returned HTTP \(status)")
                return false
            }
            markFeedCacheStale()
            return true
        } catch {
            Self.logger.warning("Discover preferred topics update failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Resets server-side Discover hidden/dismissed preferences via
    /// `POST <API_BASE_URL>/discover/preferences/reset`.
    /// Returns `true` when the backend confirms the reset (HTTP 2xx).
    @discardableResult
    public func resetHiddenPreferences(scope: String = "dismissals") async -> Bool {
        let token: String
        do {
            guard let resolved = try await authTokenProvider(), !resolved.isEmpty else {
                Self.logger.debug("Skipping server Discover preference reset: no active bearer token")
                return false
            }
            token = resolved
        } catch {
            Self.logger.warning("Skipping server Discover preference reset: auth token error \(error.localizedDescription, privacy: .public)")
            return false
        }

        let endpoint = apiBaseURLProvider().appendingPathComponent("discover/preferences/reset")
        guard let body = try? JSONEncoder().encode(LiveDiscoverResetPreferencesPayload(scope: scope)) else {
            return false
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "Idempotency-Key")

        do {
            let (_, response) = try await httpClient.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                Self.logger.warning("Discover preferences reset returned HTTP \(status)")
                return false
            }
            markFeedCacheStale()
            return true
        } catch {
            Self.logger.warning("Discover preferences reset failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Queries `GET <API_BASE_URL>/discover/related` for live `"More like this"` recommendations.
    public func fetchRelated(url: String, title: String, limit: Int = 6) async -> [LiveDiscoverCard] {
        let endpoint = apiBaseURLProvider().appendingPathComponent("discover/related")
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
        do {
            if let token = try await authTokenProvider(), !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
        } catch {
            Self.logger.warning("Discover related auth token resolution failed: \(error.localizedDescription, privacy: .public)")
            return []
        }

        do {
            let (data, response) = try await httpClient.data(for: request)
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
            let cards = section.cards.enumerated().compactMap { idx, card -> DiscoverCardItem? in
                let item = card.toDiscoverCardItem(index: sectionIndex * 7 + idx, sectionKey: section.sectionKey)
                return section.sectionKey == "five_min_reads" && !item.qualifiesForFiveMinuteReads ? nil : item
            }
            guard !cards.isEmpty else { continue }
            liveSections.append(
                LiveDiscoverSectionModel(
                    slug: section.sectionKey,
                    title: LiveDiscoverSection.localizedTitle(for: section.sectionKey, serverTitle: section.title),
                    subtitle: section.subtitle,
                    isPersonalized: section.isPersonalized,
                    hasMore: section.hasMore ?? false,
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

    /// Normalizes a canonical URL for deterministic cache matching & deduplication across sections.
    public nonisolated static func normalizedCanonicalURLKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard var components = URLComponents(string: trimmed) else {
            return trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        components.scheme = components.scheme?.lowercased()
        if let host = components.host?.lowercased() {
            components.host = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        if let queryItems = components.queryItems {
            let filtered = queryItems.filter {
                let name = $0.name.lowercased()
                return !name.hasPrefix("utm_") && name != "fbclid" && name != "gclid" && name != "ref"
            }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }
        components.fragment = nil
        var result = (components.string ?? trimmed).lowercased()
        while result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    // MARK: - Private Helpers

    private nonisolated static func normalizeTopics(_ topics: [String]) -> [String] {
        var seen: Set<String> = []
        return topics
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .sorted()
    }
}
