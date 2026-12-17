import Foundation
import os
import ReaderPodCore

// MARK: - Live Discover API DTOs (`GET /v1/discover/feed`, `GET /v1/discover/related`, `POST /v1/discover/signals`)

public struct LiveDiscoverRefill: Codable, Equatable, Sendable {
    public let order: [String]
    public let cards: [LiveDiscoverCard]
}

/// Ephemeral receipt for one authenticated reader's selection. Never a claim that
/// an unexamined cohort contains any unread articles, never stored as feed data.
enum DiscoverHomeScan: Equatable, Sendable, Decodable {
    case more(String)
    case manual(String)
    case end

    var continuation: (token: String, manual: Bool)? {
        switch self {
        case let .more(token): (token, false)
        case let .manual(token): (token, true)
        case .end: nil
        }
    }

    enum Fields: String, CodingKey {
        case state
        case nextCursor = "next_cursor"
        case nextAction = "next_action"
    }

    static let start = "start.lossless"

    enum CursorKind: Equatable { case ordinary, manual }

    static func cursorKind(_ token: String) -> CursorKind? {
        // Same current protocol, two signed shapes. Do not parse, edit or
        // derive the server's work progress, lease, ordinals or MAC.
        guard token.utf8.count <= 1_100 else { return nil }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 6 || parts.count == 7, parts[0] == "home", parts[1] == "2" else { return nil }
        func hex(_ part: Substring) -> Bool {
            part.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        let history = parts[4]
        let count = history.utf8.count
        guard parts[2].utf8.count == 64, hex(parts[2]),
              parts[3].utf8.count == 48, hex(parts[3]),
              history == "-" || ((32...608).contains(count) && count % 32 == 0 && hex(history)),
              let proof = parts.last, proof.utf8.count == 64, hex(proof) else { return nil }
        guard parts.count == 7 else { return .ordinary }
        let work = parts[5].split(separator: "~", omittingEmptySubsequences: false)
        guard let head = work.first, work.count <= 2 else { return nil }
        let headCount = head.utf8.count
        guard (56...216).contains(headCount), headCount % 8 == 0, hex(head) else { return nil }
        if work.count == 2 {
            let reclaim = work[1]
            guard reclaim.utf8.count == 40, hex(reclaim) else { return nil }
        }
        return .manual
    }

    static func validCursor(_ token: String) -> Bool { cursorKind(token) != nil }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Fields.self)
        let state = try values.decode(String.self, forKey: .state)
        switch state {
        case "more":
            let next = try values.decode(String.self, forKey: .nextCursor)
            switch Self.cursorKind(next) {
            case .manual:
                guard try values.decode(String.self, forKey: .nextAction) == "manual" else {
                    throw URLError(.cannotParseResponse)
                }
                self = .manual(next)
            case .ordinary:
                guard !values.contains(.nextAction) else { throw URLError(.cannotParseResponse) }
                self = .more(next)
            case nil:
                throw URLError(.cannotParseResponse)
            }
        case "end":
            guard try values.decodeNil(forKey: .nextCursor), !values.contains(.nextAction) else {
                throw URLError(.cannotParseResponse)
            }
            self = .end
        default:
            throw URLError(.cannotParseResponse)
        }
    }
}

struct DiscoverAdvance: Equatable, Sendable {
    let scope: DiscoverScope
    let forceRefresh: Bool
    let token: String
    // A signed empty server window has not yet supplied the opening selection.
    // This is local response validation, never a client override of the cursor.
    var awaitingFirstHistory = false
    // An authenticated work cursor advances only after an explicit UI action.
    // This property is never sent or interpreted as a cursor field.
    var requiresExplicitAdvance = false

    /// Continuations belong to the effective scan, not the user's first tap.
    /// At negotiation the Worker normalizes an accepted viewport offer to a
    /// non-randomized scan, stripping refresh. Every cursor otherwise binds
    /// the effective request, including refresh mode.
    static func continuation(
        scope: DiscoverScope, requestedRefresh: Bool, token: String, acceptedViewport: Bool,
        awaitingFirstHistory: Bool = false, requiresExplicitAdvance: Bool = false
    ) -> Self {
        Self(scope: scope, forceRefresh: !acceptedViewport && requestedRefresh, token: token,
             awaitingFirstHistory: awaitingFirstHistory, requiresExplicitAdvance: requiresExplicitAdvance)
    }

    static func header(scope: DiscoverScope, forceRefresh: Bool, after: Self?) throws -> String {
        guard let owner = scope.ownerID, !owner.isEmpty else { throw URLError(.userAuthenticationRequired) }
        if let after {
            guard after.scope == scope, after.forceRefresh == forceRefresh,
                  let shape = DiscoverHomeScan.cursorKind(after.token),
                  (shape == .manual) == after.requiresExplicitAdvance else { throw URLError(.badURL) }
            return after.token
        }
        return DiscoverHomeScan.start
    }
}


struct DiscoverIssuedViewport: Codable, Equatable, Sendable {
    let ticket: String
    let tags: [String: String]

    static func validTag(_ value: String) -> Bool {
        let bytes = value.utf8
        return bytes.count == 32 && bytes.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    var valid: Bool {
        !ticket.isEmpty && ticket.utf8.count <= 3300 && tags.count <= 96 &&
            tags.allSatisfy { !$0.key.isEmpty && Self.validTag($0.value) }
    }
}

struct DiscoverTrialPull: Equatable, Sendable {
    let scope: DiscoverScope
    let ticket: String?
    let visibleTags: [String]

    func header(for current: DiscoverScope) throws -> String {
        guard current == scope, scope.ownerID != nil,
              visibleTags.count <= 96, Set(visibleTags).count == visibleTags.count,
              visibleTags.allSatisfy(DiscoverIssuedViewport.validTag) else { throw URLError(.badURL) }
        guard let ticket else {
            guard visibleTags.isEmpty else { throw URLError(.badURL) }
            return "start"
        }
        guard !ticket.isEmpty, ticket.utf8.count <= 3300, !ticket.contains(":") else { throw URLError(.badURL) }
        return ticket + ":" + visibleTags.sorted().joined()
    }
}

private struct DiscoverWireFeed: Decodable {
    let feed: LiveDiscoverFeedResponse

    private enum Metadata: String, CodingKey {
        case scan = "home_scan"
        case viewport = "home_viewport"
        case readPolicy = "home_read_policy"
        case historyPolicy = "home_history_policy"
    }

    init(from decoder: any Decoder) throws {
        let meta = try decoder.container(keyedBy: Metadata.self)
        var value = try LiveDiscoverFeedResponse(from: decoder)
        if meta.contains(.scan) {
            value.homeScan = try meta.decode(DiscoverHomeScan.self, forKey: .scan)
        }
        if meta.contains(.readPolicy) {
            value.privateReadPolicy = try meta.decode(String.self, forKey: .readPolicy)
        }
        if meta.contains(.historyPolicy) {
            value.privateHistoryPolicy = try meta.decode(String.self, forKey: .historyPolicy)
        }
        if meta.contains(.viewport) {
            value.issuedViewport = try meta.decode(DiscoverIssuedViewport.self, forKey: .viewport)
        }
        feed = value
    }
}

public struct LiveDiscoverFeedResponse: Codable, Equatable, Sendable {
    // Does not participate in CodingKeys. Only the transient network wrapper decodes it.
    var homeScan: DiscoverHomeScan? = nil
    var issuedViewport: DiscoverIssuedViewport? = nil
    var privateReadPolicy: String? = nil
    var privateHistoryPolicy: String? = nil
    // Not Codable. Positive response provenance, never inferred from TTL == 0.
    var isPrivateLivePresentation = false
    public let personalizationState: String?
    public let rankingEngine: String?
    public let generatedAt: String?
    public let sections: [LiveDiscoverSection]
    public let topPickRefill: LiveDiscoverRefill?

    enum CodingKeys: String, CodingKey {
        case personalizationState = "personalization_state"
        case rankingEngine = "ranking_engine"
        case generatedAt = "generated_at"
        case sections
        case topPickRefill = "top_pick_refill"
    }

    public init(
        personalizationState: String? = nil,
        rankingEngine: String? = nil,
        generatedAt: String? = nil,
        sections: [LiveDiscoverSection],
        topPickRefill: LiveDiscoverRefill? = nil
    ) {
        self.personalizationState = personalizationState
        self.rankingEngine = rankingEngine
        self.generatedAt = generatedAt
        self.sections = sections
        self.topPickRefill = topPickRefill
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
        self.cards = try container.decode(
            [LiveDiscoverCard].self, forKey: container.contains(.cards) ? .cards : .items
        )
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
    /// A listing pin only. Never send this value directly with a save or visit.
    public let advertisedPublicationVersion: String?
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
        case advertisedPublicationVersion = "publication_version"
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
        publishedAt: String = "",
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
        self.advertisedPublicationVersion = nil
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
        self.advertisedPublicationVersion = try container.decodeIfPresent(String.self, forKey: .advertisedPublicationVersion)
        guard advertisedPublicationVersion.map(PublishedReadingEdition.isValid) != false else {
            throw URLError(.cannotParseResponse)
        }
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
        self.publishedAt = Self.firstString(in: container, keys: [.publishedAt]) ?? ""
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
        try container.encodeIfPresent(advertisedPublicationVersion, forKey: .advertisedPublicationVersion)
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

    public func toDiscoverCardItem(index: Int, sectionKey: String = "top_picks", promoted: Bool = false) -> DiscoverCardItem {
        let tones: [EditorialCoverTone] = [.terracotta, .navy, .slate, .sage, .deepInk, .warmPaper]
        let parsedDate = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(publishedAt))
            ?? (try? Date.ISO8601FormatStyle().parse(publishedAt))
            ?? .distantPast
        // `authors` is semantic attribution evidence only. Presentation may still fall back to
        // `primaryAuthor`/`sourceName`, but a discovery channel must never become an implicit author
        // that can be muted across unrelated publishers.
        let resolvedAuthors = authors
        // Neither a tag nor a section placement is evidence of a reader's interest.
        let resolvedReasonKind = promoted ? DiscoverReasonKind.editorialPick
            : (reasonType.flatMap { DiscoverReasonKind(rawValue: $0) } ?? .editorialPick)
        let mediaKind = contentKind.lowercased()
        let episode = mediaKind == "podcast_episode" || mediaKind == "podcast"
        // Link metadata is not playback permission. Do not prefetch an audio
        // resource or infer that it remains available at playback time.
        let mediaURL = audioEnclosureURL.flatMap { raw -> String? in
            guard episode, let url = URL(string: raw), url.scheme?.lowercased() == "https",
                  let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
            return raw
        }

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
            reasonLabel: promoted ? "Top Pick" : (reasonLabel ?? ""),
            publishedAt: parsedDate,
            // Leave blocks empty before on-demand extraction so ArticleReaderView shows its native loading skeleton
            // instead of flashing a truncated RSS snippet or colliding on a shared placeholder locator ID.
            blocks: [],
            contentKind: episode ? "podcast" : mediaKind,
            audioURL: mediaURL,
            publisherSiteName: publisherSiteName,
            publisherBrandColor: publisherBrandColor,
            publisherDarkSurfaceColor: publisherDarkSurfaceColor,
            publisherLogoURL: publisherLogoURL,
            publisherLogoDarkURL: publisherLogoDarkURL,
            publisherLogoSVGURL: publisherLogoSVGURL,
            publisherIconURL: publisherIconURL,
            advertisedPublicationVersion: advertisedPublicationVersion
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
}

/// UI context only: never serialize account identifiers or locally saved
/// titles into a request. An explicit, public Discover seed may carry its title.
struct DiscoverRelatedSeed: Equatable, Sendable {
    let title: String
    let url: String?
    let publicTitle: String?
    let cardID: String?
    let articleID: String

    init(card: DiscoverCardItem) {
        title = card.title
        url = DiscoverProjection.storyKey(card.canonicalURL)
        publicTitle = card.title
        cardID = card.id
        articleID = card.articleID
    }

    init(reader item: LibraryItemViewModel) {
        title = item.title
        let isPublic = item.accessState == .publicFull && item.savedVia != .authorizedWeb
            && !ReaderPodAppStore.isEmailNewsletterItem(item)
        // Never forward unknown query values from manually saved URLs.
        // Tracking-only aliases have already been normalized away.
        let canonical = isPublic ? DiscoverProjection.storyKey(item.canonicalURL) : nil
        url = canonical.flatMap { key in
            guard let parts = URLComponents(string: key), parts.query == nil else { return nil }
            return key
        }
        publicTitle = nil
        cardID = nil
        articleID = item.articleID
    }
}

struct DiscoverRelatedSession: Equatable, Sendable {
    let scope: DiscoverScope
    let epoch: UUID
}


struct DiscoverSignalSession: Equatable, Sendable {
    let ownerID: String?
    let epoch: UUID
}

private struct LiveDiscoverSignalPayload: Encodable, Sendable {
    let itemURL: String
    let signal: String
    let section: String?
    let timestamp: String

    enum CodingKeys: String, CodingKey {
        case itemURL = "item_url"
        case signal
        case section
        case timestamp
    }
}

/// Owner identity never enters a URL, a persistent cache key or diagnostics.
struct DiscoverScope: Equatable, Sendable {
    let ownerID: String?
    let personalization: Bool?
    let topics: [String]

    init(ownerID: String?, personalization: Bool?, topics: [String] = []) {
        self.ownerID = ownerID
        self.personalization = ownerID == nil ? nil : personalization
        self.topics = ownerID != nil && personalization == true
            ? Array(Set(topics.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty && !$0.contains(",") })).sorted()
            : []
    }

    func viewportReceiptScope(
        current: Self, serverPersonalizationDisabled: Bool, isInitialCohort: Bool
    ) -> Self? {
        guard let ownerID, ownerID == current.ownerID, topics == current.topics else { return nil }
        if self == current { return current }
        // The request was accepted for a signed actor but did not yet know the
        // setting. The same paired response proves opt-out for this scope.
        guard isInitialCohort, serverPersonalizationDisabled, personalization == nil,
              current.personalization == false, topics.isEmpty else { return nil }
        return current
    }
}

struct DiscoverTicket: Equatable, Sendable {
    let scope: DiscoverScope
    let generation = UUID()
    func remainsCurrent(_ pending: Self?, scope currentScope: DiscoverScope) -> Bool {
        pending == self && scope == currentScope
    }
}

struct DiscoverPresentation: Sendable {
    let scope: DiscoverScope
    let received: Date
    let lifetime: TimeInterval

    /// A currently drawn, authenticated Home is UI state, not an HTTP cache.
    /// This witness never contains a card, a token or a reusable response.
    struct Window: Sendable, Equatable {
        let epoch: UUID
        let generation: UUID
    }
    var window: Window? = nil

    static func isPrivateNoStore(_ response: HTTPURLResponse) -> Bool {
        let cache = response.value(forHTTPHeaderField: "Cache-Control") ?? ""
        let directives = cache.lowercased().split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        return directives.count == 2 && Set(directives) == ["private", "no-store"]
            && (response.value(forHTTPHeaderField: "Age") ?? "0") == "0"
    }

    static func isLiveHome(_ response: HTTPURLResponse) -> Bool {
        let vary = response.value(forHTTPHeaderField: "Vary") ?? ""
        return response.statusCode == 200 && isPrivateNoStore(response)
            && vary.lowercased().split(separator: ",").contains {
                $0.trimmingCharacters(in: .whitespaces) == "authorization"
            }
    }

    func mayKeepOnScreen(
        for current: DiscoverScope, echoing visible: Window?, at now: Date = Date()
    ) -> Bool {
        if mayRetain(for: current, at: now) { return true }
        // Don't turn an expired cache lifetime into a fresh result. Only the
        // same live selection that supplied this refresh's viewport can stay.
        guard lifetime == 0, current == scope, current.ownerID != nil, now >= received,
              let window, window == visible else { return false }
        return true
    }

    func mayRetain(for current: DiscoverScope, at now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince(received)
        return current == scope && age >= 0 && age < lifetime
    }

    static func lifetime(cacheControl: String?, age: String?) -> TimeInterval {
        guard let cacheControl else { return 0 }
        let directives = cacheControl.lowercased().split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard !directives.contains("no-store"), !directives.contains("no-cache"),
              !directives.contains("must-revalidate"),
              let raw = directives.first(where: { $0.hasPrefix("max-age=") }),
              let ttl = Int(raw.dropFirst(8)), ttl > 0,
              let elapsed = Int(age ?? "0"), elapsed >= 0, elapsed < ttl else { return 0 }
        return TimeInterval(min(1800, ttl - elapsed))
    }
}

/// A rejected cursor, unavailable server and disconnected device are
/// different events. Neither state nor artwork is inferred from prose.
enum DiscoverReloadIssue: Equatable, Sendable {
    case offline, unreachable, timeout, service, changed, invalid, invalidNext, access, signIn, preferences

    var title: String {
        switch self {
        case .changed: "Refresh Discover"
        case .offline: "You’re Offline"
        case .access: "Access Unavailable"
        case .signIn: "Sign In to Discover"
        case .preferences: "Refresh Discover"
        default: "Unable to Load Discover"
        }
    }

    var symbol: String {
        switch self {
        case .changed, .preferences: "arrow.clockwise"
        case .offline: "wifi.slash"
        case .timeout: "clock"
        case .access: "lock"
        case .signIn: "person.crop.circle"
        default: "exclamationmark.circle"
        }
    }

    func message(showingLast: Bool) -> String {
        switch self {
        case .offline: showingLast
            ? "Offline. Showing your last selection."
            : "Connect to the internet and try again."
        case .unreachable: showingLast
            ? "Couldn’t reach Discover. Showing your last selection."
            : "Couldn’t reach Discover. Please try again."
        case .timeout: showingLast
            ? "Refresh timed out. Showing your last selection."
            : "Discover took too long. Please try again."
        case .service: showingLast
            ? "Discover is temporarily unavailable. Showing your last selection."
            : "Discover is temporarily unavailable. Please try again."
        case .changed: "This selection has changed. Refresh to start again."
        case .invalid: "Discover couldn't load this selection. Please try again."
        case .invalidNext: "Couldn't verify the next selection. Refresh to start again."
        case .access: "Discover isn’t available for this account. Check your access and try again."
        case .signIn: "Sign in again to see your recommendations."
        case .preferences: "Refresh Discover to load your latest preferences."
        }
    }
}

enum DiscoverResult<Value: Sendable>: Sendable {
    case loaded(Value, lifetime: TimeInterval)
    case offline
    case transportUnavailable
    case serviceUnavailable
    case selectionChanged
    case insufficientDiversity
    case timedOut
    case signInRequired
    case accessDenied
    case invalidResponse
    case cancelled

    static func failedTransport(_ error: URLError) -> Self {
        switch error.code {
        case .cancelled: .cancelled
        case .timedOut: .timedOut
        case .notConnectedToInternet: .offline
        case .cannotConnectToHost, .networkConnectionLost, .cannotFindHost, .dnsLookupFailed:
            .transportUnavailable
        default: .invalidResponse
        }
    }

    var reloadIssue: DiscoverReloadIssue? {
        switch self {
        case .transportUnavailable: .unreachable
        case .serviceUnavailable: .service
        case .offline: .offline
        case .timedOut: .timeout
        case .accessDenied: .access
        case .signInRequired: .signIn
        case .selectionChanged: .changed
        case .invalidResponse: .invalid
        case .loaded, .insufficientDiversity, .cancelled: nil
        }
    }
}

private struct DiscoverPreferenceDTO: Codable, Sendable {
    let enabled: Bool
    enum CodingKeys: String, CodingKey {
        case enabled = "personalization_enabled"
    }
}

/// Discovery is rendered from this response only, not from an ownerless on-disk cache.
/// Project a feed exactly once per render. Discard neither the source rows nor
/// the reserve: reversing Mark Read can restore the original order.
enum DiscoverProjection {
    private static let tracking = Set(["traffic_source", "ref", "src", "ref_src", "source",
                                        "fbclid", "gclid", "mc_cid", "mc_eid"])

    static func storyKey(_ raw: String) -> String? {
        guard var value = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = value.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = value.host?.lowercased(), !host.isEmpty,
              value.user == nil, value.password == nil else { return nil }
        value.scheme = scheme
        value.host = host
        if (scheme == "https" && value.port == 443) || (scheme == "http" && value.port == 80) {
            value.port = nil
        }
        value.fragment = nil
        var path = value.percentEncodedPath
        while path.count > 1 && path.last == "/" { path.removeLast() }
        value.percentEncodedPath = path.isEmpty ? "/" : path
        let parts = (value.queryItems ?? []).filter {
            let name = $0.name.lowercased()
            return !name.hasPrefix("utm_") && !tracking.contains(name) && !($0.value ?? "").isEmpty
        }.sorted { $0.name < $1.name }
        value.queryItems = parts.isEmpty ? nil : parts
        return value.string
    }

    static func completedKeys(_ items: [LibraryItemViewModel], ownerKey: String? = nil) -> Set<String> {
        Set(items.compactMap { item in
            guard item.readOwnerKey == ownerKey, item.isCompleted, item.accessState == .publicFull,
                  !item.isTranscriptItem else { return nil }
            return storyKey(item.canonicalURL)
        })
    }

    static func alternatives(_ response: LiveDiscoverFeedResponse) -> [DiscoverCardItem] {
        guard let reserve = response.topPickRefill else { return [] }
        // Only use references to authorized cards from this very response.
        var cards = [String: LiveDiscoverCard]()
        for card in response.sections.flatMap(\.cards) + Array(reserve.cards.prefix(12)) {
            if let key = storyKey(card.canonicalURL), cards[key] == nil { cards[key] = card }
        }
        return reserve.order.prefix(12).enumerated().compactMap { index, url in
            guard let key = storyKey(url), let row = cards.removeValue(forKey: key) else { return nil }
            return row.toDiscoverCardItem(index: index, sectionKey: "top_picks", promoted: true)
        }
    }

    /// Re-evaluate local exclusions at presentation time, not just when a
    /// response first arrives. An empty server result remains terminal.
    static func related(
        _ rows: [LiveDiscoverCard], seed: DiscoverRelatedSeed,
        completed: Set<String>, dismissed: (DiscoverCardItem) -> Bool
    ) -> [DiscoverCardItem] {
        guard let seedKey = seed.url else { return [] }
        var urls = Set([seedKey])
        var ids = Set([seed.cardID].compactMap { $0 })
        var works = Set([seed.articleID])
        var output: [DiscoverCardItem] = []
        for (index, row) in rows.enumerated() {
            guard let key = storyKey(row.canonicalURL), !completed.contains(key),
                  !urls.contains(key), !ids.contains(row.catalogItemID),
                  !works.contains(row.articleID) else { continue }
            let card = row.toDiscoverCardItem(index: index, sectionKey: "related")
            guard !dismissed(card) else { continue }
            urls.insert(key)
            ids.insert(card.id)
            works.insert(card.articleID)
            output.append(card)
            if output.count == 6 { break }
        }
        return output
    }


    static func visible(
        _ source: [LiveDiscoverSectionModel], reserve: [DiscoverCardItem],
        completed: Set<String>, personal: Bool, dismissed: (DiscoverCardItem) -> Bool
    ) -> [LiveDiscoverSectionModel] {
        var used = Set<String>()
        var usedIDs = Set<String>()
        var output: [LiveDiscoverSectionModel] = []
        let ordered = source.filter { $0.slug == "top_picks" } + source.filter { $0.slug != "top_picks" }
        for section in ordered {
            if section.isPersonalized && !personal { continue }
            let top = section.slug == "top_picks"
            var publishers = Set<String>()
            var cards: [DiscoverCardItem] = []
            let candidates = top ? section.items + reserve : section.items
            for card in candidates {
                if cards.count == section.items.count { break }
                guard let key = storyKey(card.canonicalURL),
                      !completed.contains(key), !used.contains(key), !usedIDs.contains(card.id),
                      !dismissed(card) else { continue }
                if top && !publishers.insert(card.sourceDomain.lowercased()).inserted { continue }
                used.insert(key)
                usedIDs.insert(card.id)
                cards.append(card)
            }
            guard !cards.isEmpty else { continue }
            output.append(LiveDiscoverSectionModel(
                slug: section.slug, title: section.title, subtitle: section.subtitle,
                isPersonalized: section.isPersonalized, items: cards
            ))
        }
        return output
    }
}

public actor LiveDiscoverService {
    public static let shared = LiveDiscoverService()

    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "LiveDiscoverService")
    private let httpClient: ResilientHTTPClient

    public init(httpClient: ResilientHTTPClient = .shared) {
        self.httpClient = httpClient
    }

    public nonisolated static var cacheFileURL: URL? {
        guard let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return cachesDir
            .appendingPathComponent(ReaderPodLocalStorage.current.directoryName, isDirectory: true)
            .appendingPathComponent("discover_feed_v1.json")
    }

    private func perform<Value: Sendable>(
        _ original: URLRequest, ownerID: String?, singleAttempt: Bool = false,
        isHome: Bool = false, decode: @Sendable (Data, HTTPURLResponse) throws -> Value
    ) async -> DiscoverResult<Value> {
        var request = original
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let account = await LiveServicesManager.productAccount
        do {
            try Task.checkCancellation()
            guard await LiveServicesManager.currentUserID == ownerID,
                  await LiveServicesManager.productAccount == account else { return .cancelled }
            if let ownerID {
                guard let token = try await LiveServicesManager.discoverCredential(endpoint: request.url, owner: ownerID),
                      !token.isEmpty else { return isHome ? .signInRequired : .accessDenied }
                guard await LiveServicesManager.currentUserID == ownerID,
                  await LiveServicesManager.productAccount == account else { return .cancelled }
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            try Task.checkCancellation()
            let (data, response): (Data, URLResponse)
            if singleAttempt {
                (data, response) = try await httpClient.dataOnce(for: request)
            } else {
                (data, response) = try await httpClient.data(for: request)
            }
            try Task.checkCancellation()
            guard await LiveServicesManager.currentUserID == ownerID,
                  await LiveServicesManager.productAccount == account else { return .cancelled }
            guard let http = response as? HTTPURLResponse else { return .invalidResponse }
            if let account, account.subject == ownerID,
               await LiveServicesManager.fenceRejectedProductRequest(account, request: request, data: data, response: http) {
                return .signInRequired
            }
            return Self.interpret(data, response: http, isHome: isHome) { try decode($0, http) }
        } catch is CancellationError {
            return .cancelled
        } catch let error as URLError {
            return .failedTransport(error)
        } catch {
            return .invalidResponse
        }
    }

    nonisolated static func interpret<Value: Sendable>(
        _ data: Data, response: HTTPURLResponse, isHome: Bool = false, decode: (Data) throws -> Value
    ) -> DiscoverResult<Value> {
        // Expired identity and denied rights both invalidate the old view.
        // Only an actual authentication challenge asks to reconnect.
        if isHome, response.statusCode == 401 { return .signInRequired }
        if response.statusCode == 401 || response.statusCode == 403 { return .accessDenied }
        // The signed Home cursor was rejected before the viewport was
        // acknowledged. Only the private request-start-over response is
        // eligible for a one-shot handoff. Never retain cards on this error.
        if isHome, response.statusCode == 400, response.mimeType == "application/json",
           DiscoverPresentation.isPrivateNoStore(response),
           response.value(forHTTPHeaderField: "WWW-Authenticate") == nil,
           data.elementsEqual(#"{"code":"invalid_cursor","message":"This selection has changed or the cursor is invalid. Refresh to start again."}"#.utf8) {
            return .selectionChanged
        }
        // A verified but too narrow remaining set is an editorial outcome,
        // not an outage, invalid cursor, or authoritative true exhaustion.
        if isHome, response.statusCode == 409, response.mimeType == "application/json",
           DiscoverPresentation.isPrivateNoStore(response),
           response.value(forHTTPHeaderField: "WWW-Authenticate") == nil,
           response.value(forHTTPHeaderField: "Vary")?.trimmingCharacters(in: .whitespaces).lowercased() == "authorization",
           data.elementsEqual(#"{"code":"discover_insufficient_diversity"}"#.utf8) {
            return .insufficientDiversity
        }
        // A bare status cannot distinguish a gateway outage from a failed
        // authority check. In particular, selection and viewport failures
        // can also be 503. Unknown or mixed envelopes must never retain cards.
        if isHome, response.statusCode == 503, response.mimeType == "application/json",
           DiscoverPresentation.isPrivateNoStore(response),
           response.value(forHTTPHeaderField: "WWW-Authenticate") == nil,
           response.value(forHTTPHeaderField: "Vary") == nil,
           // This is the canonical pre-projection gateway envelope. Match
           // exact bytes: duplicate JSON keys must not mask an authority error.
           data.elementsEqual(#"{"code":"service_unavailable"}"#.utf8) {
            return .serviceUnavailable
        }
        guard response.statusCode == 200, let value = try? decode(data) else { return .invalidResponse }
        let lifetime = DiscoverPresentation.lifetime(
            cacheControl: response.value(forHTTPHeaderField: "Cache-Control"),
            age: response.value(forHTTPHeaderField: "Age")
        )
        return .loaded(value, lifetime: lifetime)
    }

    // Budget covers token acquisition, HTTP and decode together. Structured
    // cancellation never publishes a late success or starts a guest retry.
    nonisolated static func interactive<Value: Sendable>(
        budget: Duration = .seconds(15),
        operation: @escaping @Sendable () async -> DiscoverResult<Value>
    ) async -> DiscoverResult<Value> {
        guard !Task.isCancelled else { return .cancelled }
        guard budget > .zero else { return .timedOut }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: budget)
        let result = await withTaskGroup(of: DiscoverResult<Value>.self) { group in
            group.addTask {
                guard !Task.isCancelled else { return .cancelled }
                guard clock.now < deadline else { return .timedOut }
                let value = await operation()
                guard !Task.isCancelled else { return .cancelled }
                return clock.now < deadline ? value : .timedOut
            }
            group.addTask {
                do {
                    try await clock.sleep(until: deadline)
                    return .timedOut
                } catch {
                    return .cancelled
                }
            }
            defer { group.cancelAll() }
            return await group.next() ?? DiscoverResult<Value>.cancelled
        }
        return Task.isCancelled ? .cancelled : result
    }

    func fetchFeed(
        scope: DiscoverScope, forceRefresh: Bool, after: DiscoverAdvance? = nil,
        trial: DiscoverTrialPull? = nil, offerViewport: Bool = false
    ) async -> DiscoverResult<LiveDiscoverFeedResponse> {
        guard let ownerID = scope.ownerID, !ownerID.isEmpty else { return .signInRequired }
        guard let request = try? Self.feedRequest(
            scope: scope, forceRefresh: forceRefresh, after: after, trial: trial, offerViewport: offerViewport
        ) else { return .invalidResponse }
        return await Self.interactive {
            await self.perform(request, ownerID: ownerID, singleAttempt: true, isHome: true) { data, response in
                guard DiscoverPresentation.isLiveHome(response) else { throw URLError(.cannotParseResponse) }
                var decoded = try Self.decodeFeed(
                    data, request: request, awaitingFirstHistory: after?.awaitingFirstHistory == true,
                    signedLiveTraversal: true
                )
                decoded.isPrivateLivePresentation = true
                return decoded
            }
        }
    }

    /// The wire contract is a property of the request. Use it both at the
    /// network boundary and in deterministic, transport-free acceptance tests.
    nonisolated static func feedRequest(
        scope: DiscoverScope, forceRefresh: Bool, after: DiscoverAdvance?,
        trial: DiscoverTrialPull?, offerViewport: Bool
    ) throws -> URLRequest {
        let scanHeader = try DiscoverAdvance.header(scope: scope, forceRefresh: forceRefresh, after: after)
        let trialHeader = try trial?.header(for: scope)
        guard trialHeader == nil || !forceRefresh else { throw URLError(.badURL) }
        let endpoint = LiveServicesManager.apiBaseURL.appendingPathComponent("discover/feed")
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw URLError(.badURL)
        }
        var queryItems: [URLQueryItem] = []
        if !scope.topics.isEmpty {
            queryItems.append(URLQueryItem(name: "topics", value: scope.topics.joined(separator: ",")))
        }
        if forceRefresh { queryItems.append(URLQueryItem(name: "refresh", value: "1")) }
        components.queryItems = queryItems
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(scanHeader, forHTTPHeaderField: "X-ReaderPod-Discover-Scan")
        if let trialHeader {
            request.setValue(trialHeader, forHTTPHeaderField: "X-ReaderPod-Discover-Viewport")
        } else if offerViewport, scope.ownerID != nil, after == nil {
            request.setValue("imp5", forHTTPHeaderField: "X-ReaderPod-Discover-Viewport-Accepts")
        }
        return request
    }

    nonisolated static func decodeFeed(
        _ data: Data, request: URLRequest, awaitingFirstHistory: Bool = false,
        signedLiveTraversal: Bool = false
    ) throws -> LiveDiscoverFeedResponse {
        try decodeFeed(
            data, scanHeader: request.value(forHTTPHeaderField: "X-ReaderPod-Discover-Scan"),
            expectsViewport: request.value(forHTTPHeaderField: "X-ReaderPod-Discover-Viewport") != nil,
            acceptsViewportOffer: request.value(forHTTPHeaderField: "X-ReaderPod-Discover-Viewport-Accepts") == "imp5",
            awaitingFirstHistory: awaitingFirstHistory, signedLiveTraversal: signedLiveTraversal
        )
    }

    nonisolated static func decodeFeed(
        _ data: Data, scanHeader: String? = nil, expectsViewport: Bool = false, acceptsViewportOffer: Bool = false,
        awaitingFirstHistory: Bool = false, signedLiveTraversal: Bool = false
    ) throws -> LiveDiscoverFeedResponse {
        let feed = try JSONDecoder().decode(DiscoverWireFeed.self, from: data).feed
        if expectsViewport || acceptsViewportOffer {
            guard feed.privateReadPolicy == "completed-v3" else { throw URLError(.cannotParseResponse) }
        }
        if expectsViewport || (acceptsViewportOffer && feed.issuedViewport != nil) {
            guard let viewport = feed.issuedViewport, viewport.valid, feed.topPickRefill == nil,
                  Set(feed.sections.flatMap(\.cards).map(\.catalogItemID)) == Set(viewport.tags.keys) else {
                throw URLError(.cannotParseResponse)
            }
        } else if feed.issuedViewport != nil {
            throw URLError(.cannotParseResponse)
        }
        guard let scanHeader,
              scanHeader == DiscoverHomeScan.start || DiscoverHomeScan.validCursor(scanHeader),
              let scan = feed.homeScan, feed.topPickRefill == nil else {
            throw URLError(.cannotParseResponse)
        }
        guard signedLiveTraversal,
              feed.privateReadPolicy == "completed-v3", feed.privateHistoryPolicy == "meaningful-v1",
              !awaitingFirstHistory || scanHeader != DiscoverHomeScan.start else {
            throw URLError(.cannotParseResponse)
        }
        if scan.continuation?.token == scanHeader {
            // The server signs the cursor; the client never interprets position.
            throw URLError(.cannotParseResponse)
        }
        let cards = feed.sections.flatMap(\.cards) + (feed.topPickRefill?.cards ?? [])
        guard cards.allSatisfy({ DiscoverProjection.storyKey($0.canonicalURL) != nil }),
              Set(feed.sections.map(\.sectionKey)).count == feed.sections.count else {
            throw URLError(.cannotParseResponse)
        }
        return feed
    }

    func preferenceCommand(
        _ command: DiscoverPreferenceAction?, expected: DiscoverSignalSession,
        current: @escaping @MainActor @Sendable () -> DiscoverSignalSession?,
        authorize: (@Sendable () async throws -> String?)? = nil
    ) async -> DiscoverCommandReply {
        guard let owner = expected.ownerID, !owner.isEmpty, !Task.isCancelled,
              await current() == expected else { return .cancelled }
        let endpoint = LiveServicesManager.apiBaseURL.appendingPathComponent("discover/preferences/commands-v1")
        guard endpoint.query == nil, endpoint.fragment == nil else { return .unsupported }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let command {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = command.body
        }
        do {
            let credential: String?
            if let authorize {
                credential = try await authorize()
            } else {
                credential = try await LiveServicesManager.discoverCredential(endpoint: endpoint, owner: owner)
            }
            guard let token = credential, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return .unknown }
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            guard await current() == expected, !Task.isCancelled else { return .cancelled }
            let (body, response) = try await httpClient.dataOnce(for: request)
            guard await current() == expected, !Task.isCancelled else { return .cancelled }
            guard let http = response as? HTTPURLResponse, http.url == endpoint else { return .unknown }
            return DiscoverCommandReply.decode(body, response: http, command: command)
        } catch {
            guard await current() == expected, !Task.isCancelled else { return .cancelled }
            return .unknown
        }
    }

    func preference(ownerID: String, setting: Bool?) async -> DiscoverResult<Bool> {
        let url = LiveServicesManager.apiBaseURL.appendingPathComponent("discover/preferences")
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        if let setting {
            request.httpMethod = "PATCH"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            guard let data = try? JSONEncoder().encode(DiscoverPreferenceDTO(enabled: setting)) else {
                return .invalidResponse
            }
            request.httpBody = data
        }
        return await perform(request, ownerID: ownerID) { data, _ in
            try Self.confirmedPreference(data, expected: setting)
        }
    }

    nonisolated static func confirmedPreference(_ data: Data, expected: Bool?) throws -> Bool {
        let result = try JSONDecoder().decode(DiscoverPreferenceDTO.self, from: data)
        guard expected == nil || expected == result.enabled else { throw URLError(.cannotParseResponse) }
        return result.enabled
    }

    /// Freeze identity at interaction time; never attribute a prior tap to the
    /// credential available after an account change. No guest downgrade.
    func sendSignal(
        itemURL: String, signal: String, section: String? = nil,
        occurredAt: Date, expected: DiscoverSignalSession,
        current: @MainActor @Sendable () -> DiscoverSignalSession?,
        authorize: (@MainActor @Sendable () async throws -> String?)? = nil
    ) async {
        let trimmedURL = itemURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, !Task.isCancelled, await current() == expected else { return }
        let endpoint = LiveServicesManager.apiBaseURL.appendingPathComponent("discover/signals")
        let payload = LiveDiscoverSignalPayload(
            itemURL: trimmedURL, signal: signal, section: section,
            timestamp: Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(occurredAt)
        )
        guard let body = try? JSONEncoder().encode(payload) else { return }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let owner = expected.ownerID {
            let credential: String?
            if let authorize {
                credential = try? await authorize()
            } else {
                credential = try? await LiveServicesManager.discoverCredential(endpoint: endpoint, owner: owner)
            }
            guard let token = credential,
                  !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        guard await current() == expected, !Task.isCancelled else { return }
        do {
            // A ranking hint is best effort. Only the durable reading outbox
            // owns verifiable, identity-bound replay.
            let (_, response) = try await httpClient.dataOnce(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                Self.logger.warning("Discover signal returned HTTP \(http.statusCode)")
            }
        } catch {
            Self.logger.debug("Discover signal not delivered")
        }
    }

    /// No personal fallback, no ownerless URL cache, no raw query diagnostics.
    func fetchRelated(
        seed: DiscoverRelatedSeed, session: DiscoverRelatedSession, limit: Int = 6
    ) async -> DiscoverResult<[LiveDiscoverCard]> {
        guard let owner = session.scope.ownerID, !owner.isEmpty else { return .signInRequired }
        let endpoint = LiveServicesManager.apiBaseURL.appendingPathComponent("discover/related")
        guard let url = seed.url,
              var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            return .invalidResponse
        }
        var query = [
            URLQueryItem(name: "limit", value: String(max(1, min(limit, 20)))),
            URLQueryItem(name: "url", value: url)
        ]
        if let title = seed.publicTitle, !title.isEmpty {
            query.append(URLQueryItem(name: "title", value: title))
        }
        components.queryItems = query
        guard let requestURL = components.url else { return .invalidResponse }
        var request = URLRequest(url: requestURL)
        request.timeoutInterval = 12
        return await perform(request, ownerID: owner) { data, _ in
            try Self.decodeRelated(data)
        }
    }

    nonisolated static func decodeRelated(_ data: Data) throws -> [LiveDiscoverCard] {
        let decoder = JSONDecoder()
        let rows: [LiveDiscoverCard]
        if let wrapped = try? decoder.decode(LiveDiscoverRelatedResponse.self, from: data) {
            let arrays = [wrapped.items, wrapped.cards, wrapped.related].compactMap { $0 }
            guard let first = arrays.first, arrays.dropFirst().allSatisfy({ $0 == first }) else {
                throw URLError(.cannotParseResponse)
            }
            rows = first
        } else {
            rows = try decoder.decode([LiveDiscoverCard].self, from: data)
        }
        guard rows.count <= 20,
              rows.allSatisfy({ DiscoverProjection.storyKey($0.canonicalURL) != nil }) else {
            throw URLError(.cannotParseResponse)
        }
        return rows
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
}
