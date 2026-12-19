import Foundation

public enum DiscoverSectionKey: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case topPicks = "top_picks"
    case forYou = "for_you"
    case becauseYouRead = "because_you_read"
    case trending
    case favoriteAuthors = "favorite_authors"
    case timelessClassics = "timeless_classics"
}

public enum DiscoverSectionLayout: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case carouselHero = "carousel_hero"
    case carouselStandard = "carousel_standard"
    case carouselCompact = "carousel_compact"
}

public enum DiscoverPersonalizationState: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case personalized
    case coldStartAnonymous = "cold_start_anonymous"
    case coldStartNewUser = "cold_start_new_user"
    case personalizationDisabled = "personalization_disabled"
}

public enum DiscoverReasonType: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case editorialPick = "editorial_pick"
    case externalTrending = "external_trending"
    case platformTrending = "platform_trending"
    case becauseYouRead = "because_you_read"
    case favoriteAuthor = "favorite_author"
    case topicMatch = "topic_match"
    case lexicalInterestMatch = "lexical_interest_match"
    case timelessClassic = "timeless_classic"
}

public struct DiscoverReasonLabel: Codable, Equatable, Hashable, Sendable {
    public let reasonType: DiscoverReasonType
    public let label: String
    public let isExternalSignal: Bool
    public let anchorArticleID: String?

    enum CodingKeys: String, CodingKey {
        case reasonType = "reason_type"
        case label
        case isExternalSignal = "is_external_signal"
        case anchorArticleID = "anchor_article_id"
    }

    public init(
        reasonType: DiscoverReasonType,
        label: String,
        isExternalSignal: Bool = false,
        anchorArticleID: String? = nil
    ) {
        self.reasonType = reasonType
        self.label = label
        self.isExternalSignal = isExternalSignal
        self.anchorArticleID = anchorArticleID
    }

    public static var editorialPick: DiscoverReasonLabel {
        DiscoverReasonLabel(
            reasonType: .editorialPick,
            label: String(localized: "Editorial Pick", bundle: .module, comment: "Discover card recommendation reason for editorial picks"),
            isExternalSignal: false
        )
    }

    public static func externalTrending(source: String? = nil) -> DiscoverReasonLabel {
        let text = source.map {
            String(localized: "External Trending · \($0)", bundle: .module, comment: "Discover card recommendation reason for externally trending content with source")
        } ?? String(localized: "External Trending", bundle: .module, comment: "Discover card recommendation reason for externally trending content")
        return DiscoverReasonLabel(reasonType: .externalTrending, label: text, isExternalSignal: true)
    }

    public static var platformTrending: DiscoverReasonLabel {
        DiscoverReasonLabel(
            reasonType: .platformTrending,
            label: String(localized: "Trending on ReaderPod", bundle: .module, comment: "Discover card recommendation reason for trending content on ReaderPod"),
            isExternalSignal: false
        )
    }

    public static func becauseYouRead(articleTitle: String? = nil, anchorArticleID: String? = nil) -> DiscoverReasonLabel {
        let text = articleTitle.map {
            String(localized: "Because you read \($0)", bundle: .module, comment: "Discover card recommendation reason referencing a previously read article")
        } ?? String(localized: "Because you read...", bundle: .module, comment: "Discover card recommendation reason fallback for related reading")
        return DiscoverReasonLabel(
            reasonType: .becauseYouRead,
            label: text,
            isExternalSignal: false,
            anchorArticleID: anchorArticleID
        )
    }

    public static func favoriteAuthor(name: String? = nil) -> DiscoverReasonLabel {
        let text = name.map {
            String(localized: "Favorite Author · \($0)", bundle: .module, comment: "Discover card recommendation reason for a favorite author with name")
        } ?? String(localized: "Favorite Author", bundle: .module, comment: "Discover card recommendation reason for a favorite author")
        return DiscoverReasonLabel(reasonType: .favoriteAuthor, label: text, isExternalSignal: false)
    }

    public static func topicMatch(topic: String? = nil) -> DiscoverReasonLabel {
        let text = topic.map {
            String(localized: "Topic · \($0)", bundle: .module, comment: "Discover card recommendation reason for a matched topic with name")
        } ?? String(localized: "Topic Match", bundle: .module, comment: "Discover card recommendation reason for a matched topic")
        return DiscoverReasonLabel(reasonType: .topicMatch, label: text, isExternalSignal: false)
    }

    public static var timelessClassic: DiscoverReasonLabel {
        DiscoverReasonLabel(
            reasonType: .timelessClassic,
            label: String(localized: "Timeless Classic", bundle: .module, comment: "Discover card recommendation reason for a timeless classic"),
            isExternalSignal: false
        )
    }
}

public struct DiscoverAuthor: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let slug: String
    public let authorID: String?
    public let avatarURL: String?

    enum CodingKeys: String, CodingKey {
        case name
        case slug
        case authorID = "author_id"
        case avatarURL = "avatar_url"
    }

    public init(
        name: String,
        slug: String,
        authorID: String? = nil,
        avatarURL: String? = nil
    ) {
        self.name = name
        self.slug = slug
        self.authorID = authorID
        self.avatarURL = avatarURL
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        self.slug = try container.decodeIfPresent(String.self, forKey: .slug) ?? ""
        self.authorID = try container.decodeIfPresent(String.self, forKey: .authorID)
        self.avatarURL = try container.decodeIfPresent(String.self, forKey: .avatarURL)
    }
}

public struct DiscoverCard: Codable, Equatable, Sendable, Identifiable {
    public var id: String { catalogItemID }
    public let catalogItemID: String
    public let articleID: String
    public let canonicalURL: String
    public let title: String
    public let summary: String
    public let translatedTitle: String?
    public let translatedSummary: String?
    public let translationDisclosure: String?
    public let authors: [DiscoverAuthor]
    public let primaryAuthorID: String?
    public let authorAvatarURL: String?
    public let sourceName: String
    public let sourceDomain: String
    public let coverImageURL: String?
    public let coverImageWidth: Int?
    public let coverImageHeight: Int?
    public let coverImageAspectRatio: Double?
    public let detectedLanguage: String
    public let topics: [String]
    public let readingTimeMinutes: Int
    public let publishedAt: Date?
    public let contentKind: String
    public let audioEnclosureURL: String?
    public let durationSeconds: Int?
    public let reason: DiscoverReasonLabel
    public let isSaved: Bool
    public let publisherSiteName: String?
    public let publisherBrandColor: String?
    public let publisherDarkSurfaceColor: String?
    public let publisherLogoURL: String?
    public let publisherLogoDarkURL: String?
    public let publisherLogoSVGURL: String?
    public let publisherIconURL: String?

    enum CodingKeys: String, CodingKey {
        case catalogItemID = "catalog_item_id"
        case articleID = "article_id"
        case canonicalURL = "canonical_url"
        case title
        case summary
        case translatedTitle = "translated_title"
        case translatedSummary = "translated_summary"
        case translationDisclosure = "translation_disclosure"
        case authors
        case primaryAuthorID = "primary_author_id"
        case authorAvatarURL = "author_avatar_url"
        case sourceName = "source_name"
        case sourceDomain = "source_domain"
        case coverImageURL = "cover_image_url"
        case coverImageWidth = "cover_image_width"
        case coverImageHeight = "cover_image_height"
        case coverImageAspectRatio = "cover_image_aspect_ratio"
        case detectedLanguage = "detected_language"
        case topics
        case readingTimeMinutes = "reading_time_minutes"
        case publishedAt = "published_at"
        case contentKind = "content_kind"
        case audioEnclosureURL = "audio_enclosure_url"
        case durationSeconds = "duration_seconds"
        case reason
        case isSaved = "is_saved"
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
        translatedTitle: String? = nil,
        translatedSummary: String? = nil,
        translationDisclosure: String? = nil,
        authors: [DiscoverAuthor] = [],
        primaryAuthorID: String? = nil,
        authorAvatarURL: String? = nil,
        sourceName: String,
        sourceDomain: String,
        coverImageURL: String? = nil,
        coverImageWidth: Int? = nil,
        coverImageHeight: Int? = nil,
        coverImageAspectRatio: Double? = nil,
        detectedLanguage: String = "en",
        topics: [String] = [],
        readingTimeMinutes: Int = 0,
        publishedAt: Date? = Date(),
        contentKind: String = "article",
        audioEnclosureURL: String? = nil,
        durationSeconds: Int? = nil,
        reason: DiscoverReasonLabel,
        isSaved: Bool = false,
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
        self.translatedTitle = translatedTitle
        self.translatedSummary = translatedSummary
        self.translationDisclosure = translationDisclosure
        self.authors = authors
        self.primaryAuthorID = primaryAuthorID ?? authors.first?.authorID
        self.authorAvatarURL = authorAvatarURL ?? authors.first?.avatarURL
        self.sourceName = sourceName
        self.sourceDomain = sourceDomain
        self.coverImageURL = coverImageURL
        self.coverImageWidth = coverImageWidth
        self.coverImageHeight = coverImageHeight
        self.coverImageAspectRatio = coverImageAspectRatio
        self.detectedLanguage = detectedLanguage
        self.topics = topics
        self.readingTimeMinutes = max(0, readingTimeMinutes)
        self.publishedAt = publishedAt
        self.contentKind = contentKind
        self.audioEnclosureURL = audioEnclosureURL
        self.durationSeconds = durationSeconds
        self.reason = reason
        self.isSaved = isSaved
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
        self.catalogItemID = try container.decode(String.self, forKey: .catalogItemID)
        self.articleID = try container.decode(String.self, forKey: .articleID)
        self.canonicalURL = try container.decode(String.self, forKey: .canonicalURL)
        self.title = try container.decode(String.self, forKey: .title)
        self.summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? ""
        self.translatedTitle = try container.decodeIfPresent(String.self, forKey: .translatedTitle)
        self.translatedSummary = try container.decodeIfPresent(String.self, forKey: .translatedSummary)
        self.translationDisclosure = try container.decodeIfPresent(String.self, forKey: .translationDisclosure)
        let decodedAuthors = try container.decodeIfPresent([DiscoverAuthor].self, forKey: .authors) ?? []
        self.authors = decodedAuthors
        self.primaryAuthorID = try container.decodeIfPresent(String.self, forKey: .primaryAuthorID) ?? decodedAuthors.first?.authorID
        self.authorAvatarURL = try container.decodeIfPresent(String.self, forKey: .authorAvatarURL) ?? decodedAuthors.first?.avatarURL
        self.sourceName = try container.decode(String.self, forKey: .sourceName)
        self.sourceDomain = try container.decode(String.self, forKey: .sourceDomain)
        self.coverImageURL = try container.decodeIfPresent(String.self, forKey: .coverImageURL)
        self.coverImageWidth = try container.decodeIfPresent(Int.self, forKey: .coverImageWidth)
        self.coverImageHeight = try container.decodeIfPresent(Int.self, forKey: .coverImageHeight)
        self.coverImageAspectRatio = try container.decodeIfPresent(Double.self, forKey: .coverImageAspectRatio)
        self.detectedLanguage = try container.decode(String.self, forKey: .detectedLanguage)
        self.topics = try container.decodeIfPresent([String].self, forKey: .topics) ?? []
        self.readingTimeMinutes = max(0, try container.decodeIfPresent(Int.self, forKey: .readingTimeMinutes) ?? 0)
        self.publishedAt = try container.decodeIfPresent(Date.self, forKey: .publishedAt)
        self.contentKind = try container.decodeIfPresent(String.self, forKey: .contentKind) ?? "article"
        self.audioEnclosureURL = try container.decodeIfPresent(String.self, forKey: .audioEnclosureURL)
        self.durationSeconds = try container.decodeIfPresent(Int.self, forKey: .durationSeconds)
        self.reason = try container.decode(DiscoverReasonLabel.self, forKey: .reason)
        self.isSaved = try container.decode(Bool.self, forKey: .isSaved)
        self.publisherSiteName = try container.decodeIfPresent(String.self, forKey: .publisherSiteName)
        self.publisherBrandColor = try container.decodeIfPresent(String.self, forKey: .publisherBrandColor)
        self.publisherDarkSurfaceColor = try container.decodeIfPresent(String.self, forKey: .publisherDarkSurfaceColor)
        self.publisherLogoURL = try container.decodeIfPresent(String.self, forKey: .publisherLogoURL)
        self.publisherLogoDarkURL = try container.decodeIfPresent(String.self, forKey: .publisherLogoDarkURL)
        self.publisherLogoSVGURL = try container.decodeIfPresent(String.self, forKey: .publisherLogoSVGURL)
        self.publisherIconURL = try container.decodeIfPresent(String.self, forKey: .publisherIconURL)
    }
}

public struct DiscoverSection: Codable, Equatable, Sendable, Identifiable {
    public var id: String { sectionKey.rawValue }
    public let sectionKey: DiscoverSectionKey
    public let title: String
    public let subtitle: String?
    public let layout: DiscoverSectionLayout
    public let hasMore: Bool
    public let cards: [DiscoverCard]

    enum CodingKeys: String, CodingKey {
        case sectionKey = "section_key"
        case title
        case subtitle
        case layout
        case hasMore = "has_more"
        case cards
    }

    public init(
        sectionKey: DiscoverSectionKey,
        title: String,
        subtitle: String? = nil,
        layout: DiscoverSectionLayout = .carouselStandard,
        hasMore: Bool = false,
        cards: [DiscoverCard]
    ) {
        self.sectionKey = sectionKey
        self.title = title
        self.subtitle = subtitle
        self.layout = layout
        self.hasMore = hasMore
        self.cards = cards
    }
}

public struct DiscoverFeedResponse: Codable, Equatable, Sendable {
    public let personalizationState: DiscoverPersonalizationState
    public let generatedAt: Date
    public let sections: [DiscoverSection]

    enum CodingKeys: String, CodingKey {
        case personalizationState = "personalization_state"
        case generatedAt = "generated_at"
        case sections
    }

    public init(
        personalizationState: DiscoverPersonalizationState,
        generatedAt: Date = Date(),
        sections: [DiscoverSection]
    ) {
        self.personalizationState = personalizationState
        self.generatedAt = generatedAt
        self.sections = sections
    }
}
