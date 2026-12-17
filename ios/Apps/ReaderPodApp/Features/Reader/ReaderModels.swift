import Foundation
import MediaPlayer
import Observation
import os
import ReaderPodCore
import SwiftUI

// MARK: - 002 Discover Models


struct ReaderEndScrollSnapshot: Equatable {
    let isNearEnd: Bool
    let overscroll: CGFloat
    let isScrolledPastTop: Bool
    let viewportHeight: CGFloat
    var progressBand: Int = 0
    var fits: Bool = false
}

/// A position is not a read. This object has no durable side effects. Each
/// instance represents a single foreground exposure to visible prose; sheets,
/// backgrounding, changing reader, edition or account end that exposure.
final class ForegroundReadingVisit {
    struct Work: Equatable {
        let id: String
        let articleID: String
        let owner: String
        let epoch: UUID
        let version: Int
        let revision: Int?
        let previewURL: String?
        var publicationEdition: PublishedReadingEdition? = nil
    }

    struct Evidence: Equatable {
        let seconds: Int
        let completed: Bool
    }

    /// A partial observation is not a terminal latch. Continue in the same
    /// scope after a sheet, a momentary loss of visible prose, or background.
    /// Carry coverage, never wall time, from that scope. A previously emitted
    /// duration is not counted a second time. A real close discards the journey.
    struct Journey {
        private var interrupted: Work?
        private var bands = Set<Int>()
        private var unrecorded: TimeInterval = 0
        private var physicalScroll = false
        private var reachedEnd = false
        private var completed: Work?

        mutating func resume(_ work: Work, now: TimeInterval) -> ForegroundReadingVisit? {
            if let completed, completed.id == work.id, completed.articleID == work.articleID,
               completed.epoch == work.epoch, completed.owner == work.owner,
               completed.version == work.version, completed.previewURL == work.previewURL,
               completed.publicationEdition == work.publicationEdition { return nil }
            let fresh = ForegroundReadingVisit(work: work, now: now)
            if interrupted == work {
                fresh.bands = bands
                fresh.unrecorded = unrecorded
                fresh.hasMoved = physicalScroll
                fresh.atEndByHand = reachedEnd
            }
            self = Self()
            return fresh
        }

        mutating func pause(_ current: ForegroundReadingVisit, proof: Evidence?, now: TimeInterval) {
            self = Self()
            if proof?.completed == true {
                completed = current.work
                return
            }
            interrupted = current.work
            bands = current.bands
            if proof == nil {
                unrecorded = min(86_400, current.unrecorded + max(0, now - current.began))
                physicalScroll = current.hasMoved
                reachedEnd = current.atEndByHand
            }
        }
    }

    let id = UUID()
    let work: Work
    private let began: TimeInterval
    private var bands = Set<Int>()
    private var unrecorded: TimeInterval = 0
    private var atEndByHand = false
    // A flick belongs to this visit only. A programmatic scroll, geometry
    // update, new account or resumed view cannot inherit its deceleration.
    private(set) var userMotion = false
    private var manualTerminalBand = false
    private var terminalVisible = false

    func transition(from old: ScrollPhase, to new: ScrollPhase) {
        userMotion = new == .interacting ||
            (old == .interacting && new == .decelerating && userMotion)
        if new == .animating || new == .tracking { manualTerminalBand = false }
    }

    /// Scroll offsets alone don't prove that the prose was actually shown.
    /// Geometry and phase callbacks can be delivered in either order.
    func observeLastLine(_ visible: Bool) {
        terminalVisible = visible
        if visible && manualTerminalBand { atEndByHand = true }
    }

    private var fits = false
    private var hasMoved = false
    private var previousBand: Int?
    private var firstFullyVisibleAt: TimeInterval?

    init(work: Work, now: TimeInterval) {
        self.work = work
        began = now
    }

    func observe(band: Int, short: Bool, manual: Bool, now: TimeInterval) {
        let measured = max(0, min(100, band))
        if short != fits { firstFullyVisibleAt = short ? now : nil }
        fits = short
        if manual && !short {
            let moved = previousBand.map { $0 != measured } ?? false
            if moved {
                hasMoved = true
                bands.insert(measured / 10)
            }
            if moved && measured >= 95 {
                manualTerminalBand = true
                if terminalVisible { atEndByHand = true }
            }
        }
        if measured < 95 || short { manualTerminalBand = false }
        previousBand = measured
    }

    func evidence(at now: TimeInterval) -> Evidence? {
        let interval = unrecorded + now - began
        guard interval.isFinite, interval >= 15 else { return nil }
        let shortRead = fits && firstFullyVisibleAt.map { now - $0 >= 15 } == true
        guard shortRead || hasMoved else { return nil }
        return Evidence(seconds: Int(min(86_400, interval)),
                        completed: shortRead || (atEndByHand && bands.count >= 5))
    }
}

public enum DiscoverSectionKey: String, CaseIterable, Identifiable, Sendable {
    case topPicks = "top_picks"
    case forYou = "for_you"
    case becauseYouRead = "because_you_read"
    case trending = "trending"
    case favoriteAuthors = "favorite_authors"
    case timelessClassics = "timeless_classics"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .topPicks: return "Top Picks"
        case .forYou: return "For You"
        case .becauseYouRead: return "Because You Read"
        case .trending: return "Trending"
        case .favoriteAuthors: return "Favorite Authors"
        case .timelessClassics: return "Timeless Classics"
        }
    }

    public var subtitle: String {
        switch self {
        case .topPicks: return "Curated long-form essays from our editors"
        case .forYou: return "Matched to your reading topics and saved authors"
        case .becauseYouRead: return "Connected to articles you recently read"
        case .trending: return "External hotlists and verified reader activity"
        case .favoriteAuthors: return "Recent essays from writers you follow"
        case .timelessClassics: return "Enduring essays worth revisiting"
        }
    }

    public var isPersonalized: Bool {
        switch self {
        case .forYou, .becauseYouRead, .favoriteAuthors:
            return true
        case .topPicks, .trending, .timelessClassics:
            return false
        }
    }
}

public enum DiscoverReasonKind: String, Sendable {
    case editorialPick = "editorial_pick"
    case externalTrending = "external_trending"
    case platformTrending = "platform_trending"
    case becauseYouRead = "because_you_read"
    case favoriteAuthor = "favorite_author"
    case topicMatch = "topic_match"
    case lexicalInterestMatch = "lexical_interest_match"
    case timelessClassic = "timeless_classic"

    public var iconName: String {
        switch self {
        case .editorialPick: return "bookmark.fill"
        case .externalTrending: return "flame"
        case .platformTrending: return "chart.line.uptrend.xyaxis"
        case .becauseYouRead: return "text.book.closed"
        case .favoriteAuthor: return "person.crop.circle"
        case .topicMatch: return "tag"
        case .lexicalInterestMatch: return "text.magnifyingglass"
        case .timelessClassic: return "clock.arrow.circlepath"
        }
    }
}

public struct DiscoverCardItem: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let articleID: String
    public let canonicalURL: String
    public let sourceName: String
    public let sourceDomain: String
    public let authors: [String]
    public let primaryAuthorID: String?
    public let authorAvatarURL: String?
    public let title: String
    public let summary: String
    public let detectedLanguage: String
    public let translatedTitle: String?
    public let translatedSummary: String?
    public let readingTimeMinutes: Int
    public let coverImageURL: String?
    public let coverImageWidth: Int?
    public let coverImageHeight: Int?
    public let coverImageAspectRatio: Double?
    public let editorialTone: EditorialCoverTone
    public let topics: [String]
    public let reasonKind: DiscoverReasonKind
    public let reasonLabel: String
    public let publishedAt: Date
    public let blocks: [ContentBlock]
    public let contentKind: String?
    public let audioURL: String?
    public let publisherSiteName: String?
    public let publisherBrandColor: String?
    public let publisherDarkSurfaceColor: String?
    public let publisherLogoURL: String?
    public let publisherLogoDarkURL: String?
    public let publisherLogoSVGURL: String?
    public let publisherIconURL: String?
    public let bodyCompleteness: BodyCompleteness
    public let contentVersion: Int
    public let advertisedPublicationVersion: String?

    public init(
        id: String,
        articleID: String,
        canonicalURL: String,
        sourceName: String,
        sourceDomain: String,
        authors: [String],
        primaryAuthorID: String? = nil,
        authorAvatarURL: String? = nil,
        title: String,
        summary: String,
        detectedLanguage: String,
        translatedTitle: String?,
        translatedSummary: String?,
        readingTimeMinutes: Int,
        coverImageURL: String?,
        coverImageWidth: Int? = nil,
        coverImageHeight: Int? = nil,
        coverImageAspectRatio: Double? = nil,
        editorialTone: EditorialCoverTone,
        topics: [String],
        reasonKind: DiscoverReasonKind,
        reasonLabel: String,
        publishedAt: Date,
        blocks: [ContentBlock],
        contentKind: String? = nil,
        audioURL: String? = nil,
        publisherSiteName: String? = nil,
        publisherBrandColor: String? = nil,
        publisherDarkSurfaceColor: String? = nil,
        publisherLogoURL: String? = nil,
        publisherLogoDarkURL: String? = nil,
        publisherLogoSVGURL: String? = nil,
        publisherIconURL: String? = nil,
        bodyCompleteness: BodyCompleteness? = nil,
        contentVersion: Int = 1, advertisedPublicationVersion: String? = nil
    ) {
        self.id = id
        self.articleID = articleID
        self.canonicalURL = canonicalURL
        self.sourceName = sourceName
        self.sourceDomain = sourceDomain
        self.authors = authors
        self.primaryAuthorID = primaryAuthorID
        self.authorAvatarURL = authorAvatarURL
        self.title = title
        self.summary = summary
        self.detectedLanguage = detectedLanguage
        self.translatedTitle = translatedTitle
        self.translatedSummary = translatedSummary
        self.readingTimeMinutes = readingTimeMinutes
        self.coverImageURL = coverImageURL
        self.coverImageWidth = coverImageWidth
        self.coverImageHeight = coverImageHeight
        self.coverImageAspectRatio = coverImageAspectRatio
        self.editorialTone = editorialTone
        self.topics = topics
        self.reasonKind = reasonKind
        self.reasonLabel = reasonLabel
        self.publishedAt = publishedAt
        self.blocks = blocks
        self.contentKind = contentKind
        self.audioURL = audioURL
        self.publisherSiteName = publisherSiteName
        self.publisherBrandColor = publisherBrandColor
        self.publisherDarkSurfaceColor = publisherDarkSurfaceColor
        self.publisherLogoURL = publisherLogoURL
        self.publisherLogoDarkURL = publisherLogoDarkURL
        self.publisherLogoSVGURL = publisherLogoSVGURL
        self.publisherIconURL = publisherIconURL
        self.advertisedPublicationVersion = advertisedPublicationVersion
        if let bodyCompleteness {
            self.bodyCompleteness = bodyCompleteness
        } else {
            let proseCount = blocks.filter { $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover" }.count
            if proseCount >= 3 {
                self.bodyCompleteness = .full
            } else if !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.bodyCompleteness = .summaryOnly
            } else {
                self.bodyCompleteness = .empty
            }
        }
        self.contentVersion = max(1, contentVersion)
    }

    public var primaryAuthor: String {
        authors.first ?? sourceName
    }

    /// Normalized content kind (`"article"`, `"podcast"`, `"newsletter"`, `"x_article"`, `"video"`).
    public var normalizedContentKind: String {
        if let raw = contentKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty {
            return raw == "podcast_episode" ? "podcast" : raw
        }
        if let audio = audioURL?.trimmingCharacters(in: .whitespacesAndNewlines), !audio.isEmpty {
            return "podcast"
        }
        let host = AuthorIdentityMatcher.normalizedDomain(from: sourceDomain.isEmpty ? canonicalURL : sourceDomain)
        if host == "podcasts.apple.com" || host == "podcasts.beehiiv.com" {
            return "podcast"
        }
        return "article"
    }

    public var isPodcast: Bool {
        normalizedContentKind == "podcast"
    }

    public var hasValidCoverImageURL: Bool {
        guard let raw = coverImageURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return false
        }
        return true
    }

    /// Natural artwork aspect ratio (`width / height`) measured by the backend byte-probe
    /// (zero hardcoded publisher domain guesses — falls back cleanly to neutral 4:3 framing).
    public var preferredArtworkAspectRatio: Double {
        if let ratio = coverImageAspectRatio, ratio > 0.3, ratio < 4.5 {
            return ratio
        }
        if let w = coverImageWidth, let h = coverImageHeight, w > 0, h > 0 {
            let computed = Double(w) / Double(h)
            if computed > 0.3, computed < 4.5 {
                return computed
            }
        }
        let host = AuthorIdentityMatcher.normalizedDomain(from: sourceDomain)
        if AuthorIdentityMatcher.isXHost(host) {
            return 2.2
        }
        return 1.33
    }

    public var isWideBannerArtwork: Bool {
        preferredArtworkAspectRatio >= 1.75
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    var discoverSourceType: ReaderPodCore.SourceType {
        switch normalizedContentKind {
        case "podcast": .podcast
        case "x_article": .xArticle
        case "video": .youtube
        default: .web
        }
    }

    public func toLibraryItemViewModel() -> LibraryItemViewModel {
        return LibraryItemViewModel(
            id: "discover-\(id)",
            articleID: articleID,
            sourceType: discoverSourceType,
            canonicalURL: canonicalURL,
            sourceDomain: sourceDomain,
            title: title,
            authors: authors,
            summary: summary,
            state: .queue,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: topics,
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: readingTimeMinutes,
            publishedAt: publishedAt == .distantPast ? nil : publishedAt,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            authorID: primaryAuthorID,
            authorAvatarURL: authorAvatarURL
        )
    }
}

/// Restrained publication artwork palette used only as clean typographic cover fallback
/// when an article has no remote cover image (zero decorative rainbow gradients).
public enum EditorialCoverTone: String, Sendable {
    case slate
    case warmPaper
    case deepInk
    case sage
    case terracotta
    case navy

    public var backgroundColor: Color {
        switch self {
        case .slate: return Color(red: 0.19, green: 0.22, blue: 0.27)
        case .warmPaper: return Color(red: 0.92, green: 0.89, blue: 0.84)
        case .deepInk: return Color(red: 0.12, green: 0.13, blue: 0.16)
        case .sage: return Color(red: 0.22, green: 0.30, blue: 0.26)
        case .terracotta: return Color(red: 0.42, green: 0.24, blue: 0.20)
        case .navy: return Color(red: 0.14, green: 0.21, blue: 0.32)
        }
    }

    public var foregroundColor: Color {
        switch self {
        case .warmPaper: return Color(red: 0.16, green: 0.15, blue: 0.14)
        default: return Color.white
        }
    }
}

public struct DiscoverSectionModel: Identifiable, Equatable, Sendable {
    public var id: DiscoverSectionKey { key }
    public let key: DiscoverSectionKey
    public let items: [DiscoverCardItem]
}

public enum AuthorWorkFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case article
    case podcast

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: return "All"
        case .article: return "Articles"
        case .podcast: return "Podcasts"
        }
    }

    public var systemImage: String? {
        switch self {
        case .all: return nil
        case .article: return "doc.text"
        case .podcast: return "headphones"
        }
    }

    public var accessibilityIdentifier: String {
        "author.filter.\(rawValue)"
    }
}

// MARK: - 003 Cross-Language Models

public enum ReaderLanguageMode: String, CaseIterable, Identifiable, Sendable {
    case original
    case fullTranslation = "full_translation"
    case bilingual

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .original: return "Original"
        case .fullTranslation: return "Translated"
        case .bilingual: return "Bilingual"
        }
    }

    public var fullLabel: String {
        switch self {
        case .original: return "Original Text"
        case .fullTranslation: return "Full Translation"
        case .bilingual: return "Paragraph Bilingual"
        }
    }

    public var systemImage: String {
        switch self {
        case .original: return "doc.plaintext"
        case .fullTranslation: return "globe"
        case .bilingual: return "text.alignleft"
        }
    }
}

public enum SupportedLanguage: String, CaseIterable, Identifiable, Sendable {
    case zhHans = "zh-Hans"
    case en = "en"
    case ja = "ja"
    case ko = "ko"
    case es = "es"
    case fr = "fr"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .zhHans: return "简体中文"
        case .en: return "English"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .es: return "Español"
        case .fr: return "Français"
        }
    }

    public var humanName: String {
        switch self {
        case .zhHans: return "Chinese"
        case .en: return "English"
        case .ja: return "Japanese"
        case .ko: return "Korean"
        case .es: return "Spanish"
        case .fr: return "French"
        }
    }

    public var shortCode: String {
        switch self {
        case .zhHans: return "ZH"
        case .en: return "EN"
        case .ja: return "JA"
        case .ko: return "KO"
        case .es: return "ES"
        case .fr: return "FR"
        }
    }

    public var speechLocaleIdentifier: String {
        switch self {
        case .zhHans: return "zh-CN"
        case .en: return "en-US"
        case .ja: return "ja-JP"
        case .ko: return "ko-KR"
        case .es: return "es-ES"
        case .fr: return "fr-FR"
        }
    }
}

public struct LanguageAudioPreferences: Equatable, Sendable {
    public var preferredReadLanguage: SupportedLanguage = LanguagePreferences.defaultPreferredLanguage()
    public var autoTranslateArticles: Bool = false
    public var translateDiscoverCards: Bool = false
    public var ttsFollowsReadingLanguage: Bool = true
    public var preferredAudioLanguage: SupportedLanguage = LanguagePreferences.defaultPreferredLanguage()
}

// MARK: - 004 Reader Appearance & Annotations

public enum ReaderTheme: String, CaseIterable, Identifiable, Sendable {
    case matchSystem = "match_system"
    case light
    case sepia
    case dawn
    case paper
    case carbon
    case dark
    case pureBlack = "pure_black"
    case winter
    case forest

    public static let lightSwatches: [ReaderTheme] = [.light, .sepia, .dawn, .paper]
    public static let darkSwatches: [ReaderTheme] = [.carbon, .pureBlack, .winter, .forest]

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .matchSystem: return "Match System"
        case .light: return "White"
        case .sepia: return "Sepia"
        case .dawn: return "Dawn"
        case .paper: return "Paper"
        case .carbon: return "Carbon"
        case .dark: return "Dark"
        case .pureBlack: return "Black"
        case .winter: return "Winter"
        case .forest: return "Forest"
        }
    }

    public var isDarkSwatch: Bool {
        switch self {
        case .carbon, .dark, .pureBlack, .winter, .forest:
            return true
        default:
            return false
        }
    }

    private func resolved(for systemScheme: ColorScheme) -> ReaderTheme {
        if self == .matchSystem {
            return systemScheme == .dark ? .carbon : .light
        }
        return self
    }

    public func backgroundColor(for systemScheme: ColorScheme) -> Color {
        switch resolved(for: systemScheme) {
        case .light, .matchSystem: return Color(red: 0.99, green: 0.99, blue: 0.99)
        case .sepia: return Color(red: 0.96, green: 0.93, blue: 0.86)
        case .dawn: return Color(red: 0.97, green: 0.94, blue: 0.91)
        case .paper: return Color(red: 0.93, green: 0.93, blue: 0.92)
        case .carbon: return Color(red: 0.14, green: 0.14, blue: 0.15)
        case .dark: return Color(red: 0.13, green: 0.13, blue: 0.15)
        case .pureBlack: return Color.black
        case .winter: return Color(red: 0.08, green: 0.11, blue: 0.16)
        case .forest: return Color(red: 0.07, green: 0.12, blue: 0.09)
        }
    }

    public func secondarySurfaceColor(for systemScheme: ColorScheme) -> Color {
        switch resolved(for: systemScheme) {
        case .light, .matchSystem: return Color(red: 0.94, green: 0.94, blue: 0.96)
        case .sepia: return Color(red: 0.91, green: 0.87, blue: 0.78)
        case .dawn: return Color(red: 0.93, green: 0.89, blue: 0.85)
        case .paper: return Color(red: 0.88, green: 0.88, blue: 0.86)
        case .carbon: return Color(red: 0.20, green: 0.20, blue: 0.22)
        case .dark: return Color(red: 0.19, green: 0.19, blue: 0.21)
        case .pureBlack: return Color(red: 0.10, green: 0.10, blue: 0.11)
        case .winter: return Color(red: 0.13, green: 0.17, blue: 0.24)
        case .forest: return Color(red: 0.11, green: 0.18, blue: 0.14)
        }
    }

    public func primaryTextColor(for systemScheme: ColorScheme) -> Color {
        switch resolved(for: systemScheme) {
        case .light, .matchSystem: return Color(red: 0.11, green: 0.11, blue: 0.13)
        case .sepia: return Color(red: 0.24, green: 0.19, blue: 0.14)
        case .dawn: return Color(red: 0.22, green: 0.17, blue: 0.16)
        case .paper: return Color(red: 0.15, green: 0.15, blue: 0.14)
        case .carbon: return Color(red: 0.93, green: 0.93, blue: 0.95)
        case .dark: return Color(red: 0.93, green: 0.93, blue: 0.95)
        case .pureBlack: return Color(red: 0.95, green: 0.95, blue: 0.96)
        case .winter: return Color(red: 0.91, green: 0.94, blue: 0.98)
        case .forest: return Color(red: 0.90, green: 0.95, blue: 0.91)
        }
    }

    public func secondaryTextColor(for systemScheme: ColorScheme) -> Color {
        switch resolved(for: systemScheme) {
        case .light, .matchSystem: return Color(red: 0.42, green: 0.43, blue: 0.47)
        case .sepia: return Color(red: 0.46, green: 0.39, blue: 0.31)
        case .dawn: return Color(red: 0.47, green: 0.39, blue: 0.37)
        case .paper: return Color(red: 0.42, green: 0.42, blue: 0.40)
        case .carbon: return Color(red: 0.64, green: 0.65, blue: 0.69)
        case .dark: return Color(red: 0.64, green: 0.65, blue: 0.69)
        case .pureBlack: return Color(red: 0.62, green: 0.62, blue: 0.66)
        case .winter: return Color(red: 0.58, green: 0.65, blue: 0.76)
        case .forest: return Color(red: 0.56, green: 0.68, blue: 0.60)
        }
    }

    public var backgroundColor: Color { backgroundColor(for: .light) }
    public var secondarySurfaceColor: Color { secondarySurfaceColor(for: .light) }
    public var primaryTextColor: Color { primaryTextColor(for: .light) }
    public var secondaryTextColor: Color { secondaryTextColor(for: .light) }

    public var preferredColorScheme: ColorScheme? {
        switch self {
        case .matchSystem: return nil
        case .light, .sepia, .dawn, .paper: return .light
        case .carbon, .dark, .pureBlack, .winter, .forest: return .dark
        }
    }
}

public enum ReaderFontFamily: String, CaseIterable, Identifiable, Sendable {
    // Editorial Serifs (Bundled SIL OFL + Apple Native)
    case newsreader
    case literata
    case sourceSerif4 = "source_serif_4"
    case charter
    case newYork = "new_york"

    // Modern Sans & Accessibility
    case inter
    case sfPro = "sf_pro"
    case avenirNext = "avenir_next"
    case atkinson
    case mono = "sf_mono"

    // Global Languages (ZH / JA / KO / FR / DE — 100% SIL OFL / Native)
    case lxgwWenKai = "lxgw_wenkai"
    case notoSerifSC = "noto_serif_sc"
    case zhuqueFangsong = "zhuque_fangsong"
    case pingFang = "ping_fang"
    case shipporiMincho = "shippori_mincho"
    case gowunBatang = "gowun_batang"
    case ebGaramond = "eb_garamond"
    case vollkorn

    public static let latinSerifGroup: [ReaderFontFamily] = [.newsreader, .literata, .sourceSerif4, .charter, .newYork]
    public static let latinSansGroup: [ReaderFontFamily] = [.inter, .sfPro, .avenirNext, .atkinson]
    public static let serifGroup: [ReaderFontFamily] = latinSerifGroup
    public static let sansGroup: [ReaderFontFamily] = latinSansGroup

    /// Migrates legacy single-picker CJK choices cleanly into the dedicated Chinese script slot.
    public var migratedChineseFont: ReaderChineseFontFamily? {
        switch self {
        case .notoSerifSC: return .notoSerifSC
        case .lxgwWenKai: return .lxgwWenKai
        case .zhuqueFangsong: return .zhuqueFangsong
        case .pingFang: return .pingFang
        default: return nil
        }
    }

    public var isLatinScript: Bool {
        switch self {
        case .lxgwWenKai, .notoSerifSC, .zhuqueFangsong, .pingFang, .shipporiMincho, .gowunBatang:
            return false
        default:
            return true
        }
    }

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .newsreader: return "Newsreader"
        case .literata: return "Literata"
        case .sourceSerif4: return "Source Serif 4"
        case .charter: return "Charter"
        case .newYork: return "New York"
        case .inter: return "Inter"
        case .sfPro: return "San Francisco"
        case .avenirNext: return "Avenir Next"
        case .atkinson: return "Atkinson Hyperlegible"
        case .mono: return "SF Mono"
        case .lxgwWenKai: return "霞鹜文楷"
        case .notoSerifSC: return "思源宋体"
        case .zhuqueFangsong: return "朱雀仿宋"
        case .pingFang: return "PingFang SC"
        case .shipporiMincho: return "しっぽり明朝"
        case .gowunBatang: return "고운바탕"
        case .ebGaramond: return "EB Garamond"
        case .vollkorn: return "Vollkorn"
        }
    }

    public var regionBadge: String? {
        switch self {
        case .lxgwWenKai, .notoSerifSC, .zhuqueFangsong, .pingFang: return "中文"
        case .shipporiMincho: return "日本語"
        case .gowunBatang: return "한국어"
        default: return nil
        }
    }

    public var design: Font.Design {
        switch self {
        case .newsreader, .literata, .sourceSerif4, .charter, .newYork,
             .lxgwWenKai, .notoSerifSC, .zhuqueFangsong, .shipporiMincho, .gowunBatang, .ebGaramond, .vollkorn:
            return .serif
        case .inter, .sfPro, .avenirNext, .atkinson, .pingFang:
            return .default
        case .mono:
            return .monospaced
        }
    }

    public func bodyFont(size: CGFloat) -> Font {
        switch self {
        case .newsreader:
            return .custom("Newsreader16pt-Regular", size: size, relativeTo: .body)
        case .literata:
            return .custom("Literata-Regular", size: size, relativeTo: .body)
        case .sourceSerif4:
            return .custom("SourceSerif4Roman-Regular", size: size, relativeTo: .body)
        case .charter:
            return .custom("Charter-Roman", size: size, relativeTo: .body)
        case .newYork:
            return .system(size: UIFontMetrics(forTextStyle: .body).scaledValue(for: size), weight: .regular, design: .serif)
        case .inter:
            return .custom("Inter-Regular", size: size, relativeTo: .body)
        case .sfPro:
            return .system(size: UIFontMetrics(forTextStyle: .body).scaledValue(for: size), weight: .regular, design: .default)
        case .avenirNext:
            return .custom("AvenirNext-Regular", size: size, relativeTo: .body)
        case .atkinson:
            return .custom("AtkinsonHyperlegible-Regular", size: size, relativeTo: .body)
        case .mono:
            return .system(size: UIFontMetrics(forTextStyle: .body).scaledValue(for: size), weight: .regular, design: .monospaced)
        case .lxgwWenKai:
            return .custom("LXGWWenKaiTC-Regular", size: size, relativeTo: .body)
        case .notoSerifSC:
            return .custom("NotoSerifSC-Regular", size: size, relativeTo: .body)
        case .zhuqueFangsong:
            return .custom("ZhuqueFangsong-Regular", size: size, relativeTo: .body)
        case .pingFang:
            return .custom("PingFangSC-Regular", size: size, relativeTo: .body)
        case .shipporiMincho:
            return .custom("ShipporiMincho-Regular", size: size, relativeTo: .body)
        case .gowunBatang:
            return .custom("GowunBatang-Regular", size: size, relativeTo: .body)
        case .ebGaramond:
            return .custom("EBGaramond-Regular", size: size, relativeTo: .body)
        case .vollkorn:
            return .custom("Vollkorn-Regular", size: size, relativeTo: .body)
        }
    }

    public func titleFont(size: CGFloat) -> Font {
        switch self {
        case .newsreader:
            return .custom("NewsreaderRoman-Bold", size: size, relativeTo: .title)
        case .literata:
            return .custom("Literata-Regular_Bold", size: size, relativeTo: .title)
        case .sourceSerif4:
            return .custom("SourceSerif4Roman-Bold", size: size, relativeTo: .title)
        case .charter:
            return .custom("Charter-Bold", size: size, relativeTo: .title)
        case .newYork:
            return .system(size: UIFontMetrics(forTextStyle: .title1).scaledValue(for: size), weight: .bold, design: .serif)
        case .inter:
            return .custom("Inter-Regular_Bold", size: size, relativeTo: .title)
        case .sfPro:
            return .system(size: UIFontMetrics(forTextStyle: .title1).scaledValue(for: size), weight: .bold, design: .default)
        case .avenirNext:
            return .custom("AvenirNext-DemiBold", size: size, relativeTo: .title)
        case .atkinson:
            return .custom("AtkinsonHyperlegible-Bold", size: size, relativeTo: .title)
        case .mono:
            return .system(size: UIFontMetrics(forTextStyle: .title1).scaledValue(for: size), weight: .bold, design: .monospaced)
        case .lxgwWenKai:
            return .custom("LXGWWenKaiTC-Regular", size: size, relativeTo: .title).weight(.bold)
        case .notoSerifSC:
            return .custom("NotoSerifSC-Bold", size: size, relativeTo: .title)
        case .zhuqueFangsong:
            return .custom("ZhuqueFangsong-Regular", size: size, relativeTo: .title).weight(.bold)
        case .pingFang:
            return .custom("PingFangSC-Semibold", size: size, relativeTo: .title)
        case .shipporiMincho:
            return .custom("ShipporiMincho-Regular", size: size, relativeTo: .title).weight(.bold)
        case .gowunBatang:
            return .custom("GowunBatang-Regular", size: size, relativeTo: .title).weight(.bold)
        case .ebGaramond:
            return .custom("EBGaramond-Bold", size: size, relativeTo: .title)
        case .vollkorn:
            return .custom("VollkornRoman-Bold", size: size, relativeTo: .title)
        }
    }

    public func headingFont(level: Int, baseSize: CGFloat) -> Font {
        let multiplier: CGFloat
        switch level {
        case 1: multiplier = 1.42
        case 2: multiplier = 1.22
        default: multiplier = 1.10
        }
        return titleFont(size: baseSize * multiplier)
    }
}

public enum ReaderMarginWidth: String, CaseIterable, Identifiable, Sendable {
    case compact
    case standard
    case wide

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .compact: return "Compact"
        case .standard: return "Standard"
        case .wide: return "Wide"
        }
    }

    public var horizontalPadding: CGFloat {
        switch self {
        case .compact: return 16
        case .standard: return 20
        case .wide: return 32
        }
    }
}

public enum ReaderChineseFontFamily: String, CaseIterable, Identifiable, Sendable {
    case notoSerifSC = "noto_serif_sc"
    case lxgwWenKai = "lxgw_wenkai"
    case zhuqueFangsong = "zhuque_fangsong"
    case pingFang = "ping_fang"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .notoSerifSC: return "思源宋体"
        case .lxgwWenKai: return "霞鹜文楷"
        case .zhuqueFangsong: return "朱雀仿宋"
        case .pingFang: return "苹方"
        }
    }

    public var styleDescriptor: String {
        switch self {
        case .notoSerifSC: return "衬线 · 杂志长文"
        case .lxgwWenKai: return "楷体 · 温和书卷"
        case .zhuqueFangsong: return "仿宋 · 典雅清秀"
        case .pingFang: return "无衬线 · 现代清晰"
        }
    }

    public var regularPostScriptName: String {
        switch self {
        case .notoSerifSC: return "NotoSerifSC-Regular"
        case .lxgwWenKai: return "LXGWWenKaiTC-Regular"
        case .zhuqueFangsong: return "ZhuqueFangsong-Regular"
        case .pingFang: return "PingFangSC-Regular"
        }
    }

    public var boldPostScriptName: String {
        switch self {
        case .notoSerifSC: return "NotoSerifSC-Bold"
        case .lxgwWenKai: return "LXGWWenKaiTC-Regular"
        case .zhuqueFangsong: return "ZhuqueFangsong-Regular"
        case .pingFang: return "PingFangSC-Semibold"
        }
    }

    public func sampleFont(size: CGFloat) -> Font {
        .custom(regularPostScriptName, size: size, relativeTo: .body)
    }

    public func bodyFont(size: CGFloat) -> Font {
        .custom(regularPostScriptName, size: size, relativeTo: .body)
    }

    public func titleFont(size: CGFloat) -> Font {
        .custom(boldPostScriptName, size: size, relativeTo: .title)
    }
}

public struct ReaderAppearanceSettings: Equatable, Sendable {
    public var theme: ReaderTheme = .matchSystem
    public var brightness: Double = 1.0
    public var fontFamily: ReaderFontFamily = .newsreader
    public var chineseFontFamily: ReaderChineseFontFamily = .notoSerifSC
    public var fontSize: Double = 19
    public var lineSpacing: Double = 8
    public var marginWidth: ReaderMarginWidth = .standard

    /// Optical size for Chinese/CJK blocks relative to Latin body size (square CJK glyphs appear ~10% larger at equal point size).
    public var opticalChineseBodySize: CGFloat {
        max(13.5, (CGFloat(fontSize) * 0.90 * 2).rounded() / 2)
    }

    /// Slightly airier line spacing for dense CJK paragraphs.
    public var opticalChineseLineSpacing: CGFloat {
        CGFloat(lineSpacing) + 2
    }

    public func fontPairingSummary(includeChinese: Bool = true) -> String {
        includeChinese ? "\(fontFamily.label) · \(chineseFontFamily.label)" : fontFamily.label
    }

    /// Applies explicit per-script `Font` runs (`fontFamily` on Latin/ASCII, `chineseFontFamily` on CJK)
    /// to an `AttributedString`, bypassing SwiftUI's `Font(uiFont)` cascade-list stripping so CJK glyphs
    /// always render in the authentic bundled Chinese typeface (default: 思源宋体 / NotoSerifSC-Regular).
    public func applyPairedFonts(
        to attr: inout AttributedString,
        sourceText: String,
        latinFont: Font,
        chineseFont: Font
    ) {
        attr.font = latinFont
        guard fontFamily.isLatinScript else { return }
        let cjkRanges = ScriptFontRunDetector.cjkCharacterRanges(in: sourceText)
        guard !cjkRanges.isEmpty else { return }
        for range in cjkRanges {
            if let attrStart = AttributedString.Index(range.lowerBound, within: attr),
               let attrEnd = AttributedString.Index(range.upperBound, within: attr),
               attrStart < attrEnd {
                attr[attrStart..<attrEnd].font = chineseFont
            }
        }
    }

    public func applyPairedBodyFonts(
        to attr: inout AttributedString,
        sourceText: String,
        size: CGFloat? = nil
    ) {
        let baseSize = size ?? CGFloat(fontSize)
        let cjkSize = max(12.5, (baseSize * 0.92 * 2).rounded() / 2)
        applyPairedFonts(
            to: &attr,
            sourceText: sourceText,
            latinFont: fontFamily.bodyFont(size: baseSize),
            chineseFont: chineseFontFamily.bodyFont(size: cjkSize)
        )
    }

    public func applyPairedTranslationFonts(
        to attr: inout AttributedString,
        sourceText: String,
        size: CGFloat? = nil
    ) {
        let baseSize = size ?? CGFloat(fontSize)
        let latinSize = max(14, baseSize - 0.5)
        let cjkSize = size != nil
            ? max(12.5, (baseSize * 0.90 * 2).rounded() / 2)
            : opticalChineseBodySize
        applyPairedFonts(
            to: &attr,
            sourceText: sourceText,
            latinFont: fontFamily.bodyFont(size: latinSize),
            chineseFont: chineseFontFamily.bodyFont(size: cjkSize)
        )
    }

    public func applyPairedTitleFonts(
        to attr: inout AttributedString,
        sourceText: String,
        size: CGFloat
    ) {
        let cjkSize = max(15, (size * 0.93 * 2).rounded() / 2)
        applyPairedFonts(
            to: &attr,
            sourceText: sourceText,
            latinFont: fontFamily.titleFont(size: size),
            chineseFont: chineseFontFamily.titleFont(size: cjkSize)
        )
    }

    public func applyPairedHeadingFonts(
        to attr: inout AttributedString,
        sourceText: String,
        level: Int,
        baseSize: CGFloat
    ) {
        let multiplier: CGFloat
        switch level {
        case 1: multiplier = 1.42
        case 2: multiplier = 1.22
        default: multiplier = 1.10
        }
        applyPairedTitleFonts(to: &attr, sourceText: sourceText, size: baseSize * multiplier)
    }

    public func pairedBodyAttributed(_ text: String, size: CGFloat? = nil) -> AttributedString {
        var attr = AttributedString(text)
        applyPairedBodyFonts(to: &attr, sourceText: text, size: size)
        return attr
    }

    public func pairedTranslationAttributed(_ text: String, size: CGFloat? = nil) -> AttributedString {
        var attr = AttributedString(text)
        applyPairedTranslationFonts(to: &attr, sourceText: text, size: size)
        return attr
    }

    public func pairedTitleAttributed(_ text: String, size: CGFloat) -> AttributedString {
        var attr = AttributedString(text)
        applyPairedTitleFonts(to: &attr, sourceText: text, size: size)
        return attr
    }
}

public typealias HighlightColor = ReaderPodCore.HighlightColor

extension ReaderPodCore.HighlightColor {
    public var label: String {
        rawValue.capitalized
    }

    public var tintColor: Color {
        switch self {
        case .yellow: return Color.yellow
        case .blue: return Color.blue
        case .green: return Color.green
        case .pink: return Color.pink
        case .purple: return Color.purple
        }
    }

    public var fillColor: Color {
        tintColor.opacity(0.22)
    }
}

public struct EmbeddedQuotedTweet: Codable, Equatable, Sendable {
    public let tweetID: String
    public let authorName: String
    public let screenName: String
    public let avatarURL: String?
    public let text: String
    public let createdTimestamp: Double?
    public let imageURLs: [String]
    public let videoURL: String?
    public let videoPosterURL: String?
    public let tweetURL: String
    public let articleTitle: String?
    public let articlePreview: String?
    public let articleCoverURL: String?

    public init(
        tweetID: String,
        authorName: String,
        screenName: String,
        avatarURL: String? = nil,
        text: String,
        createdTimestamp: Double? = nil,
        imageURLs: [String] = [],
        videoURL: String? = nil,
        videoPosterURL: String? = nil,
        tweetURL: String,
        articleTitle: String? = nil,
        articlePreview: String? = nil,
        articleCoverURL: String? = nil
    ) {
        self.tweetID = tweetID
        self.authorName = authorName
        self.screenName = screenName
        self.avatarURL = avatarURL
        self.text = text
        self.createdTimestamp = createdTimestamp
        self.imageURLs = imageURLs
        self.videoURL = videoURL
        self.videoPosterURL = videoPosterURL
        self.tweetURL = tweetURL
        self.articleTitle = articleTitle
        self.articlePreview = articlePreview
        self.articleCoverURL = articleCoverURL
    }
}

public struct EmbeddedTweetPayload: Codable, Equatable, Sendable {
    public let tweetID: String
    public let authorName: String
    public let screenName: String
    public let avatarURL: String?
    public let text: String
    public let createdTimestamp: Double?
    public let imageURLs: [String]
    public let videoURL: String?
    public let videoPosterURL: String?
    public let tweetURL: String
    public let quotedTweet: EmbeddedQuotedTweet?
    public let schemaVersion: Int?

    public init(
        tweetID: String,
        authorName: String,
        screenName: String,
        avatarURL: String? = nil,
        text: String,
        createdTimestamp: Double? = nil,
        imageURLs: [String] = [],
        videoURL: String? = nil,
        videoPosterURL: String? = nil,
        tweetURL: String,
        quotedTweet: EmbeddedQuotedTweet? = nil,
        schemaVersion: Int? = 2
    ) {
        self.tweetID = tweetID
        self.authorName = authorName
        self.screenName = screenName
        self.avatarURL = avatarURL
        self.text = text
        self.createdTimestamp = createdTimestamp
        self.imageURLs = imageURLs
        self.videoURL = videoURL
        self.videoPosterURL = videoPosterURL
        self.tweetURL = tweetURL
        self.quotedTweet = quotedTweet
        self.schemaVersion = schemaVersion
    }

    public func encodedJSONString() -> String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func decode(from raw: String?) -> EmbeddedTweetPayload? {
        guard let raw, let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(EmbeddedTweetPayload.self, from: data)
    }
}

public struct ReaderAnnotation: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let itemID: String
    public let articleID: String
    public let articleTitle: String
    public let sourceDomain: String
    public let locatorID: String
    public let utf16Start: Int?
    public let utf16Length: Int?
    public let quotedText: String
    public let prefixContext: String?
    public let suffixContext: String?
    public let track: HighlightTrack
    public let isLegacyTrackInferred: Bool
    public let contentVersion: Int
    public var presentationStyle: HighlightPresentationStyle
    public var noteBody: String
    public var color: HighlightColor
    public let viewLanguage: String
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        itemID: String,
        articleID: String,
        articleTitle: String,
        sourceDomain: String,
        locatorID: String,
        utf16Start: Int? = nil,
        utf16Length: Int? = nil,
        quotedText: String,
        prefixContext: String? = nil,
        suffixContext: String? = nil,
        track: HighlightTrack = .original,
        isLegacyTrackInferred: Bool = false,
        contentVersion: Int = 1,
        presentationStyle: HighlightPresentationStyle = .highlight,
        noteBody: String = "",
        color: HighlightColor = .yellow,
        viewLanguage: String = "en",
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.itemID = itemID
        self.articleID = articleID
        self.articleTitle = articleTitle
        self.sourceDomain = sourceDomain
        self.locatorID = locatorID
        if let start = utf16Start, let length = utf16Length, start >= 0, length > 0 {
            self.utf16Start = start
            self.utf16Length = length
        } else {
            self.utf16Start = nil
            self.utf16Length = nil
        }
        self.quotedText = quotedText
        self.prefixContext = prefixContext?.isEmpty == true ? nil : prefixContext
        self.suffixContext = suffixContext?.isEmpty == true ? nil : suffixContext
        self.track = track
        self.isLegacyTrackInferred = isLegacyTrackInferred
        self.contentVersion = max(1, contentVersion)
        self.presentationStyle = presentationStyle
        self.noteBody = noteBody
        self.color = color
        self.viewLanguage = viewLanguage
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public func resolvedTrack(articleDetectedLanguage: String = "en") -> HighlightTrack {
        if isLegacyTrackInferred {
            return HighlightAnchorResolver.inferredLegacyTrack(
                viewLanguage: viewLanguage,
                articleDetectedLanguage: articleDetectedLanguage
            )
        }
        return track
    }

    public func highlightAnchor(articleDetectedLanguage: String = "en") -> HighlightAnchor {
        HighlightAnchor(
            locatorID: locatorID,
            utf16Start: utf16Start,
            utf16Length: utf16Length,
            quotedText: quotedText,
            prefixContext: prefixContext,
            suffixContext: suffixContext,
            track: resolvedTrack(articleDetectedLanguage: articleDetectedLanguage),
            viewLanguage: viewLanguage,
            contentVersion: contentVersion
        )
    }
}

// MARK: - Canonical Markdown Pre-Projection Cache (Off Hot Paths)

/// Bounded `@MainActor` cache of pre-projected `ProjectedArticleDocument` instances keyed by
/// `(articleID, contentVersion, contentSha256)` so SwiftUI `body`, 120Hz scroll, and 10Hz TTS ticks
/// perform strictly O(1) dictionary lookups with zero Markdown parsing on hot paths.
@MainActor
public final class ArticleDocumentProjectionCache {
    public static let shared = ArticleDocumentProjectionCache()

    private static let maxCachedDocuments = 64

    private struct CacheKey: Hashable {
        let articleID: String
        let contentVersion: Int
        let contentSha256: String
    }

    private struct Entry {
        let projected: ProjectedArticleDocument
        let markdownBody: String?
        var lastAccessedAt: Date
    }

    private var entriesByKey: [CacheKey: Entry] = [:]
    private var latestKeyByArticleID: [String: CacheKey] = [:]

    public init() {}

    @discardableResult
    public func projectAndCache(
        payload: ArticleContentPayload,
        preferMarkdown: Bool
    ) -> ProjectedArticleDocument {
        let resolvedSha: String
        if let sha = payload.contentSha256, !sha.isEmpty {
            resolvedSha = sha
        } else if let md = payload.markdownBody, !md.isEmpty {
            resolvedSha = LocatorBuilder.sha256Hex(md)
        } else {
            resolvedSha = Self.blockFingerprint(payload.blocks)
        }
        let key = CacheKey(
            articleID: payload.articleID,
            contentVersion: payload.contentVersion,
            contentSha256: "\(preferMarkdown ? "md" : "v1"):\(resolvedSha)"
        )
        if var existing = entriesByKey[key] {
            existing.lastAccessedAt = Date()
            entriesByKey[key] = existing
            latestKeyByArticleID[payload.articleID] = key
            return existing.projected
        }

        let projected = MarkdownBlockProjector.resolveBlocks(from: payload, preferMarkdown: preferMarkdown)
        store(
            projected: projected,
            markdownBody: payload.markdownBody,
            for: key
        )
        return projected
    }

    @discardableResult
    public func projectAndCache(
        articleID: String,
        contentVersion: Int = 1,
        markdown: String,
        contentSha256: String? = nil,
        sidecar: MarkdownSidecar? = nil
    ) -> ProjectedArticleDocument {
        let sha = (contentSha256?.isEmpty == false ? contentSha256 : nil)
            ?? LocatorBuilder.sha256Hex(markdown)
        let key = CacheKey(
            articleID: articleID,
            contentVersion: contentVersion,
            contentSha256: "md:\(sha)"
        )
        if var existing = entriesByKey[key] {
            existing.lastAccessedAt = Date()
            entriesByKey[key] = existing
            latestKeyByArticleID[articleID] = key
            return existing.projected
        }

        let projected = MarkdownBlockProjector.project(markdown: markdown, sidecar: sidecar)
        store(projected: projected, markdownBody: markdown, for: key)
        return projected
    }

    // Scope local memoization by the actual representation, not a block
    // count. This fingerprint is never sent as the server content version.
    private static func blockFingerprint(_ blocks: [ContentBlock]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(blocks) else { return UUID().uuidString }
        return "blocks:" + LocatorBuilder.sha256Hex(String(decoding: data, as: UTF8.self))
    }

    public func cacheExtracted(
        articleID: String,
        contentVersion: Int = 1,
        blocks: [ContentBlock],
        markdownBody: String?,
        contentSha256: String?,
        tables: [String: MarkdownTableData],
        codeLanguages: [String: String],
        locatorAliases: [String: String] = [:]
    ) {
        let sha = (contentSha256?.isEmpty == false ? contentSha256 : nil)
            ?? (markdownBody.map(LocatorBuilder.sha256Hex) ?? Self.blockFingerprint(blocks))
        let key = CacheKey(
            articleID: articleID,
            contentVersion: contentVersion,
            contentSha256: "ext:\(sha)"
        )
        var resolvedTables: [String: MarkdownTableData] = [:]
        for block in blocks where block.blockType == "table" {
            if let parsed = block.tableData
                ?? tables[block.locatorID]?.matching(block.plainText)
                ?? MarkdownBlockProjector.parseTableData(from: block.plainText) {
                resolvedTables[block.locatorID] = parsed
            }
        }
        let projected = ProjectedArticleDocument(
            blocks: blocks,
            tablesByLocator: resolvedTables,
            codeLanguageByLocator: codeLanguages,
            locatorAliases: locatorAliases
        )
        store(projected: projected, markdownBody: markdownBody, for: key)
    }

    public func cachedDocument(for articleID: String) -> ProjectedArticleDocument? {
        guard let key = latestKeyByArticleID[articleID],
              let entry = entriesByKey[key] else {
            return nil
        }
        return entry.projected
    }

    public func cachedMarkdown(for articleID: String) -> String? {
        guard let key = latestKeyByArticleID[articleID],
              let entry = entriesByKey[key] else {
            return nil
        }
        return entry.markdownBody
    }

    public func tableData(for articleID: String, locatorID: String) -> MarkdownTableData? {
        cachedDocument(for: articleID)?.tablesByLocator[locatorID]
    }

    public func tableData(for articleID: String, contentVersion: Int, block: ContentBlock) -> MarkdownTableData? {
        if let table = block.tableData { return table }
        guard let key = latestKeyByArticleID[articleID], key.contentVersion == contentVersion,
              let shape = entriesByKey[key]?.projected.tablesByLocator[block.locatorID]?.matching(block.plainText) else {
            return nil
        }
        // Old snapshots can borrow matching geometry, never another
        // representation's links. The current block or source AST owns them.
        return MarkdownTableData(headers: shape.headers, rows: shape.rows, alignments: shape.alignments)
    }

    public func codeLanguage(for articleID: String, locatorID: String) -> String? {
        cachedDocument(for: articleID)?.codeLanguageByLocator[locatorID]
    }

    public func locatorAliases(for articleID: String) -> [String: String]? {
        guard let aliases = cachedDocument(for: articleID)?.locatorAliases, !aliases.isEmpty else {
            return nil
        }
        return aliases
    }

    public func contentVersion(for articleID: String) -> Int {
        latestKeyByArticleID[articleID]?.contentVersion ?? 1
    }

    public func clearAll() {
        entriesByKey.removeAll()
        latestKeyByArticleID.removeAll()
    }

    private func store(projected: ProjectedArticleDocument, markdownBody: String?, for key: CacheKey) {
        entriesByKey[key] = Entry(
            projected: projected,
            markdownBody: markdownBody,
            lastAccessedAt: Date()
        )
        latestKeyByArticleID[key.articleID] = key
        if entriesByKey.count > Self.maxCachedDocuments {
            let sorted = entriesByKey.sorted { $0.value.lastAccessedAt > $1.value.lastAccessedAt }
            let keepKeys = Set(sorted.prefix(Self.maxCachedDocuments).map(\.key))
            entriesByKey = entriesByKey.filter { keepKeys.contains($0.key) }
            latestKeyByArticleID = latestKeyByArticleID.filter { keepKeys.contains($0.value) }
        }
    }
}

// MARK: - 003 Live Cloud LLM Translation Cache

@Observable
@MainActor
public final class LiveTranslationCache {
    public static let shared = LiveTranslationCache()

    private static let legacyStorageKey = "readerpod.liveTranslationCache.v1"
    private static let maxCachedArticles = 100
    private nonisolated static let maxArticleContextChars = 2000
    private nonisolated static let maxRateLimitRetriesPerBatch = 2
    private nonisolated static let logger = Logger(subsystem: "app.readerpod.ios", category: "LiveTranslationCache")

    private struct ArticleTranslationBucket: Codable { var lastAccessedAt: Date; var blocks: [String: String] }
    private struct DiskTranslationEnvelope: Codable { var schemaVersion: Int; var articles: [String: ArticleTranslationBucket] }
    private struct PendingTranslationRequest: Equatable, Sendable {
        let lease: ReaderTextLease
        let sources: [String: String]
        let leafParents: [String: String]
        let leavesByParent: [String: [String]]
        let blocks: [ContentBlock]
        let articleTitle: String
        let priorityLocatorID: String?
        let sourceLanguage: ArticleLanguageCode?
    }
    private struct ViewportExecutionPlan {
        let viewportPlan: TranslationViewportPlan
        let untranslatedBlocks: [ContentBlock]
        let trimmedTitle: String
        let titleLocatorID: String
        let needsTitleTranslation: Bool
    }

    private struct EdgeBlockInputDTO: Encodable, Sendable {
        let locator_id: String
        let text: String
    }

    private struct EdgeTranslationRequestDTO: Encodable, Sendable {
        let target_lang: String
        let article_title: String
        let article_context: String
        let blocks: [EdgeBlockInputDTO]
        var locator_contract: String? = nil
        var locator_revision: String? = nil
    }

    private struct BatchStreamConfig: Sendable {
        let lease: ReaderTextLease
        let streamURL: URL
        let fallbackURL: URL
        let structure: StableTranslationContract?
        let bearerToken: String?
        let articleID: String
        let articleTitle: String
        let articleContext: String
        let targetLanguage: SupportedLanguage
        let flightKey: String
        let workerToken: UUID
    }

    private struct BatchStreamResult: Sendable {
        let batchIndex: Int
        let failed: Bool
        let didModify: Bool
        let rateLimitRetryAfter: TimeInterval?
    }

    private enum ViewportBatchEvent: Sendable {
        case result(BatchStreamResult)
        case pivot
    }

    private struct ViewportPivot {
        let signal: AsyncStream<Void>.Continuation
        let protectedLocators: Set<String>
    }

    public private(set) var translations: [String: String]
    public private(set) var streamingTranslations: [String: String] = [:]
    public private(set) var inFlightArticleKeys: Set<String> = []
    public private(set) var failedArticleKeys: Set<String> = []
    private var stableAttempts = StableTranslationAttempts()

    func hasUnconfirmedTranslation(scope: ReaderTextScope, target: SupportedLanguage) -> Bool {
        guard scope.isCurrent else { return false }
        return stableAttempts.hasPending(for: StableTranslationAttempts.key(scope: scope, target: target))
    }

    private var activeRequestByFlightKey: [String: PendingTranslationRequest] = [:]
    private var pendingRequestByFlightKey: [String: PendingTranslationRequest] = [:]
    private var activeTasksByFlightKey: [String: Task<Void, Never>] = [:]
    private var activeTaskTokensByFlightKey: [String: UUID] = [:]
    private var streamingKeysByFlightKey: [String: Set<String>] = [:]
    private var viewportPivotByFlightKey: [String: ViewportPivot] = [:]
    private var articleBuckets: [String: ArticleTranslationBucket] = [:]
    @ObservationIgnored private var plans: [String: (block: ContentBlock, plan: ReaderStructuredTranslation?)] = [:]

    private static var cacheFileURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent(ReaderPodLocalStorage.current.directoryName, isDirectory: true).appendingPathComponent("translations_v1.json", isDirectory: false)
    }

    public init() {
        // v1 keys did not prove principal, work or source. Do not guess how
        // to assign old entries, including the legacy UserDefaults format.
        if let data = try? Data(contentsOf: Self.cacheFileURL),
           let envelope = try? JSONDecoder().decode(DiskTranslationEnvelope.self, from: data),
           envelope.schemaVersion == 2 {
            let buckets = Self.pruneBuckets(envelope.articles)
            articleBuckets = buckets
            translations = Self.flattenBuckets(buckets)
        } else {
            translations = [:]
        }
    }

    #if DEBUG
    /// Synthetic fixtures do not touch the user's cache or any provider.
    init(memoryOnly translations: [String: String]) { self.translations = translations }

    func installFixture(_ values: [String: String]) {
        guard ReaderPodIsolatedAcceptance.requested else { return }
        translations.merge(values) { _, updated in updated }
    }
    #endif

    private static func pruneBuckets(_ buckets: [String: ArticleTranslationBucket]) -> [String: ArticleTranslationBucket] {
        guard buckets.count > maxCachedArticles else { return buckets }
        let kept = buckets.sorted { $0.value.lastAccessedAt > $1.value.lastAccessedAt }.prefix(maxCachedArticles)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    private static func flattenBuckets(_ buckets: [String: ArticleTranslationBucket]) -> [String: String] {
        buckets.values.reduce(into: [:]) { flat, bucket in
            for (key, value) in bucket.blocks { flat[key] = value }
        }
    }

    private static func persistBuckets(_ buckets: [String: ArticleTranslationBucket]) {
        let fileURL = cacheFileURL
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(DiskTranslationEnvelope(schemaVersion: 2, articles: buckets))
            try data.write(to: fileURL, options: .atomic)
        } catch {
            logger.error("Failed to save LiveTranslationCache disk cache: \(error.localizedDescription, privacy: .private)")
        }
    }

    public static func isTranslatableBlock(_ block: ContentBlock) -> Bool {
        block.blockType != "code"
            && (block.blockType != "table" || block.tableData != nil)
            && block.blockType != "formula"
            && block.blockType != "divider"
            && block.blockType != "image"
            && block.blockType != "video"
            && block.blockType != "cover"
            && !block.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func titleLocatorID(for articleID: String, originalTitle: String? = nil) -> String {
        TranslationViewportPlanner.titleCacheLocatorID(articleID: articleID, originalTitle: originalTitle)
    }

    public func translatedTitle(
        for articleID: String,
        originalTitle: String? = nil,
        targetLanguage: SupportedLanguage,
        scope: ReaderTextScope,
        committedOnly: Bool = false
    ) -> String? {
        guard scope.isCurrent else { return nil }
        let title = originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let key = scope.key(locatorID: titleLocatorID(for: articleID, originalTitle: title),
                            source: title, targetLanguage: targetLanguage)
        return translations[key] ?? (committedOnly ? nil : streamingTranslations[key])
    }

    /// A rendered table or rich paragraph is all-or-original. Rebuild it
    /// synchronously from the verified source structure and committed text
    /// only, never from streaming ranges or a translated URL.
    private func structure(_ block: ContentBlock, scope: ReaderTextScope) -> ReaderStructuredTranslation? {
        guard block.tableData != nil || !(block.richSpans ?? []).isEmpty else { return nil }
        let key = scope.namespace + ":" + block.locatorID
        if let entry = plans[key], entry.block == block,
           entry.block.plainText.utf8.elementsEqual(block.plainText.utf8) {
            return entry.plan
        }
        let plan = ReaderStructuredTranslation(block, scope: scope.namespace)
        if plans.count >= 1024 { plans.removeAll(keepingCapacity: true) }
        plans[key] = (block, plan)
        return plan
    }

    public func structuredText(
        for block: ContentBlock, targetLanguage: SupportedLanguage, scope: ReaderTextScope
    ) -> ReaderStructuredTranslation.Rendered? {
        guard scope.isCurrent, Self.isTranslatableBlock(block),
              let plan = structure(block, scope: scope) else { return nil }
        return plan.render { leaf in
            translations[scope.key(locatorID: leaf.id, source: leaf.text, targetLanguage: targetLanguage)]
        }
    }

    private func committedValue(
        _ block: ContentBlock, targetLanguage: SupportedLanguage, scope: ReaderTextScope
    ) -> String? {
        if let structure = structuredText(for: block, targetLanguage: targetLanguage, scope: scope) {
            return structure.text
        }
        // A legacy receipt may keep an unambiguous unchanged label, never
        // displace a table or steal a link from another occurrence.
        let key = scope.key(block: block, targetLanguage: targetLanguage)
        guard block.blockType != "table", let legacy = translations[key] else { return nil }
        let links = ReaderInlineLinks.verified(in: block.plainText, spans: block.richSpans)
        if !links.isEmpty,
           ReaderInlineLinks.translated(from: block.plainText, to: legacy, spans: links).count != links.count {
            return nil
        }
        return legacy
    }

    public func translatedText(
        for block: ContentBlock, targetLanguage: SupportedLanguage, scope: ReaderTextScope
    ) -> String? {
        guard scope.isCurrent, Self.isTranslatableBlock(block) else { return nil }
        if let final = committedValue(block, targetLanguage: targetLanguage, scope: scope) { return final }
        guard block.tableData == nil, (block.richSpans ?? []).isEmpty else { return nil }
        return streamingTranslations[scope.key(block: block, targetLanguage: targetLanguage)]
    }

    /// Only committed blocks may be spoken or counted as an offline translation.
    public func committedTranslatedText(
        for block: ContentBlock, targetLanguage: SupportedLanguage, scope: ReaderTextScope
    ) -> String? {
        guard scope.isCurrent, Self.isTranslatableBlock(block) else { return nil }
        return committedValue(block, targetLanguage: targetLanguage, scope: scope)
    }

    public func viewportDescriptors(
        for blocks: [ContentBlock],
        targetLanguage: SupportedLanguage,
        scope: ReaderTextScope
    ) -> [TranslationViewportBlockDescriptor] {
        blocks.map { block in
            let isTranslatable = Self.isTranslatableBlock(block)
            let committed = committedTranslatedText(for: block, targetLanguage: targetLanguage, scope: scope)
            let isTranslated = !isTranslatable
                || committed != nil
                || ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage) != block.plainText
            return TranslationViewportBlockDescriptor(
                locatorID: block.locatorID,
                isTranslatable: isTranslatable,
                isTranslated: isTranslated
            )
        }
    }

    public func isTranslating(articleID: String, targetLanguage: SupportedLanguage) -> Bool {
        inFlightArticleKeys.contains("\(targetLanguage.rawValue)::\(articleID)")
    }

    public func hasFailed(articleID: String, targetLanguage: SupportedLanguage) -> Bool {
        failedArticleKeys.contains("\(targetLanguage.rawValue)::\(articleID)")
    }

    private func clearStreamingKeys(for flightKey: String) {
        guard let keys = streamingKeysByFlightKey.removeValue(forKey: flightKey), !keys.isEmpty else { return }
        var next = streamingTranslations
        for key in keys {
            next.removeValue(forKey: key)
        }
        streamingTranslations = next
    }

    /// Immediately cancels any in-flight or queued translation work for this article so turning off
    /// translation halts network batches and clears spinners on Frame 0.
    public func cancelArticleTranslation(articleID: String, targetLanguage: SupportedLanguage? = nil) {
        let matchingKeys: [String]
        if let targetLanguage {
            matchingKeys = ["\(targetLanguage.rawValue)::\(articleID)"]
        } else {
            let suffix = "::\(articleID)"
            let allKeys = Set(activeTasksByFlightKey.keys)
                .union(pendingRequestByFlightKey.keys)
                .union(inFlightArticleKeys)
                .union(failedArticleKeys)
                .union(streamingKeysByFlightKey.keys)
            matchingKeys = allKeys.filter { $0.hasSuffix(suffix) }
        }
        for key in matchingKeys {
            activeTasksByFlightKey.removeValue(forKey: key)?.cancel()
            activeTaskTokensByFlightKey.removeValue(forKey: key)
            activeRequestByFlightKey.removeValue(forKey: key)
            pendingRequestByFlightKey.removeValue(forKey: key)
            inFlightArticleKeys.remove(key)
            failedArticleKeys.remove(key)
            clearStreamingKeys(for: key)
        }
    }

    public func clearAll() {
        for task in activeTasksByFlightKey.values {
            task.cancel()
        }
        activeTasksByFlightKey = [:]
        activeTaskTokensByFlightKey = [:]
        activeRequestByFlightKey = [:]
        pendingRequestByFlightKey = [:]
        streamingKeysByFlightKey = [:]
        translations = [:]
        streamingTranslations = [:]
        articleBuckets = [:]
        plans = [:]
        stableAttempts = StableTranslationAttempts()
        inFlightArticleKeys = []
        failedArticleKeys = []
        try? FileManager.default.removeItem(at: Self.cacheFileURL)
        UserDefaults.standard.removeObject(forKey: Self.legacyStorageKey)
    }

    private func buildExecutionPlan(
        articleID: String,
        request: PendingTranslationRequest,
        targetLanguage: SupportedLanguage
    ) -> ViewportExecutionPlan {
        // Proactive ReadFrog sliding lookahead window (TranslationViewportPlanner):
        // - Scans strictly forward from anchorIdx (never anchorIdx - N, zero above-viewport CLS)
        // - Skips images, videos, cover, code, formulas, and dividers so media/bullets never starve lookahead
        // - Keeps ~2-3 phone screens translated ahead and proactively refills when < 8 blocks remain
        let blocks = request.blocks
        let anchorIdx = request.priorityLocatorID.flatMap { id in
            blocks.firstIndex(where: { $0.locatorID == id })
        } ?? 0
        let windowStart = anchorIdx
        let descriptors = viewportDescriptors(for: blocks, targetLanguage: targetLanguage, scope: request.lease.scope)
        let viewportPlan = TranslationViewportPlanner.plan(blocks: descriptors, anchorIndex: windowStart)
        let targetLocatorSet = Set(viewportPlan.locatorIDsToTranslate)
        let untranslatedBlocks = blocks[windowStart...].filter { targetLocatorSet.contains($0.locatorID) }
        let trimmedTitle = request.articleTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleLocator = titleLocatorID(for: articleID, originalTitle: trimmedTitle)
        let titleKey = request.lease.scope.key(locatorID: titleLocator, source: trimmedTitle, targetLanguage: targetLanguage)
        let needsTitleTranslation = !trimmedTitle.isEmpty
            && !ReaderStructuredTranslation.isLocalLiteral(trimmedTitle)
            && translations[titleKey] == nil
            && ArticleTranslationHelper.translatedTitle(trimmedTitle, targetLanguage: targetLanguage) == trimmedTitle
        return ViewportExecutionPlan(
            viewportPlan: viewportPlan,
            untranslatedBlocks: Array(untranslatedBlocks),
            trimmedTitle: trimmedTitle,
            titleLocatorID: titleLocator,
            needsTitleTranslation: needsTitleTranslation
        )
    }

    public func requestArticleTranslation(
        articleID: String,
        contentVersion: Int,
        onPermissionDeclined: @MainActor () -> Void,
        blocks: [ContentBlock],
        targetLanguage: SupportedLanguage,
        articleTitle: String = "",
        priorityLocatorID: String? = nil,
        sourceLanguage: ArticleLanguageCode? = nil
    ) async {
        let detectedSource = sourceLanguage
            ?? LanguagePreferences.detectArticleLanguage(title: articleTitle, blocks: blocks)
        guard LanguagePreferences.needsTranslation(from: detectedSource, to: targetLanguage) else {
            return
        }

        guard !blocks.isEmpty else { return }

        let flightKey = "\(targetLanguage.rawValue)::\(articleID)"
        let scope = ReaderTextScope.current(articleID: articleID, contentVersion: contentVersion)
        let permission = ReaderCloudSharing.Request(.translate, documentID: articleID, revision: contentVersion)
        let title = articleTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        var sources: [String: String] = [:]
        if !title.isEmpty { sources[titleLocatorID(for: articleID, originalTitle: title)] = title }
        var leafParents: [String: String] = [:]
        var leavesByParent: [String: [String]] = [:]
        var originals: Set<String> = []
        for block in blocks where Self.isTranslatableBlock(block) {
            guard originals.insert(block.locatorID).inserted, sources[block.locatorID] == nil else {
                failedArticleKeys.insert(flightKey)
                return
            }
            if let plan = structure(block, scope: scope) {
                leavesByParent[block.locatorID] = plan.leaves.map(\.id)
                for leaf in plan.leaves {
                    guard !originals.contains(leaf.id), sources.updateValue(leaf.text, forKey: leaf.id) == nil else {
                        failedArticleKeys.insert(flightKey)
                        return
                    }
                    leafParents[leaf.id] = block.locatorID
                }
                continue
            }
            guard block.blockType != "table", (block.richSpans ?? []).isEmpty,
                  sources.updateValue(block.plainText, forKey: block.locatorID) == nil else {
                failedArticleKeys.insert(flightKey)
                return
            }
        }
        let request = PendingTranslationRequest(
            lease: .init(scope: scope, permission: permission, sharing: .shared),
            sources: sources,
            leafParents: leafParents,
            leavesByParent: leavesByParent,
            blocks: blocks,
            articleTitle: articleTitle,
            priorityLocatorID: priorityLocatorID,
            sourceLanguage: detectedSource
        )

        guard !Task.isCancelled else { return }
        let initialPlan = buildExecutionPlan(articleID: articleID, request: request, targetLanguage: targetLanguage)
        guard !Task.isCancelled else { return }
        guard !initialPlan.untranslatedBlocks.isEmpty || initialPlan.needsTitleTranslation else {
            failedArticleKeys.remove(flightKey)
            return
        }

        // Reading a cached translation never shares content. If network
        // generation is needed, re-check the worker after awaiting consent:
        // other viewport requests can reach this point during the prompt.
        guard await ReaderCloudSharing.shared.authorize(permission), request.lease.isAuthorized else {
            if !Task.isCancelled { onPermissionDeclined() }
            return
        }

        // If a worker is already running for this (article, language), save the full fresh request
        // (updated blocks, title, and anchor — even when priorityLocatorID is nil) so newly extracted
        // blocks or scroll updates are never dropped or replayed with stale placeholder blocks.
        if let existingTask = activeTasksByFlightKey[flightKey] {
            if pendingRequestByFlightKey[flightKey] != nil || activeRequestByFlightKey[flightKey] != request {
                pendingRequestByFlightKey[flightKey] = request
                // Stop obsolete lookahead only for a real newly visible anchor.
                // Overlapping/metadata-only updates let current paid work settle.
                if let anchor = request.priorityLocatorID,
                   let active = activeRequestByFlightKey[flightKey],
                   let pivot = viewportPivotByFlightKey[flightKey],
                   request.lease.scope.namespace == active.lease.scope.namespace,
                   anchor != active.priorityLocatorID,
                   !pivot.protectedLocators.contains(anchor) {
                    pivot.signal.yield(())
                }
            }
            await existingTask.value
            return
        }

        failedArticleKeys.remove(flightKey)
        inFlightArticleKeys.insert(flightKey)

        // Own the worker task inside LiveTranslationCache so transient SwiftUI .task cancellations
        // (e.g. bookmarking a preview item) never strand queued viewport updates, while explicit
        // user cancellation (`cancelArticleTranslation`) terminates it immediately.
        let workerToken = UUID()
        let workerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeTaskTokensByFlightKey[flightKey] == workerToken {
                    self.inFlightArticleKeys.remove(flightKey)
                    self.activeRequestByFlightKey.removeValue(forKey: flightKey)
                    self.activeTasksByFlightKey.removeValue(forKey: flightKey)
                    self.activeTaskTokensByFlightKey.removeValue(forKey: flightKey)
                    self.clearStreamingKeys(for: flightKey)
                }
            }

            var currentRequest: PendingTranslationRequest? = request
            var dispatchedIdentities: Set<String> = []
            while let activeReq = currentRequest {
                guard activeReq.lease.isAuthorized else { break }
                if Task.isCancelled || self.activeTaskTokensByFlightKey[flightKey] != workerToken { break }
                self.activeRequestByFlightKey[flightKey] = activeReq
                dispatchedIdentities = await self.executeSingleViewportCycle(
                    flightKey: flightKey,
                    articleID: articleID,
                    request: activeReq,
                    targetLanguage: targetLanguage,
                    workerToken: workerToken,
                    previouslyDispatched: dispatchedIdentities
                )
                if Task.isCancelled || self.activeTaskTokensByFlightKey[flightKey] != workerToken { break }
                currentRequest = self.pendingRequestByFlightKey.removeValue(forKey: flightKey)
            }
        }
        activeTaskTokensByFlightKey[flightKey] = workerToken
        activeTasksByFlightKey[flightKey] = workerTask
        await workerTask.value
    }

    private func applyStreamingDelta(
        locatorID: String,
        rawText: String,
        targetLanguage: SupportedLanguage,
        flightKey: String,
        workerToken: UUID
    ) {
        guard !Task.isCancelled, activeTaskTokensByFlightKey[flightKey] == workerToken else { return }
        guard let request = activeRequestByFlightKey[flightKey], request.lease.isAuthorized,
              let source = request.sources[locatorID] else { return }
        let key = request.lease.scope.key(locatorID: locatorID, source: source, targetLanguage: targetLanguage)
        guard translations[key] == nil else { return }
        streamingTranslations[key] = rawText
        streamingKeysByFlightKey[flightKey, default: []].insert(key)
    }

    private func clearStreamingKeys(
        for locatorIDs: [String],
        targetLanguage: SupportedLanguage,
        flightKey: String,
        workerToken: UUID
    ) {
        guard activeTaskTokensByFlightKey[flightKey] == workerToken else { return }
        guard !locatorIDs.isEmpty else { return }
        var next = streamingTranslations
        var didRemove = false
        for locatorID in locatorIDs {
            guard let request = activeRequestByFlightKey[flightKey], let source = request.sources[locatorID] else { continue }
            let key = request.lease.scope.key(locatorID: locatorID, source: source, targetLanguage: targetLanguage)
            if next.removeValue(forKey: key) != nil {
                didRemove = true
            }
            streamingKeysByFlightKey[flightKey]?.remove(key)
        }
        if didRemove {
            streamingTranslations = next
        }
    }

    private func commitBatchPairs(
        _ pairs: [(String, String)],
        targetLanguage: SupportedLanguage,
        flightKey: String,
        workerToken: UUID,
        persistNow: Bool
    ) -> Bool {
        guard !Task.isCancelled,
              activeTaskTokensByFlightKey[flightKey] == workerToken,
              let request = activeRequestByFlightKey[flightKey], request.lease.isAuthorized,
              !pairs.isEmpty else {
            return false
        }
        var updated = translations
        let bucketKey = request.lease.scope.namespace
        var bucket = articleBuckets[bucketKey] ?? ArticleTranslationBucket(lastAccessedAt: Date(), blocks: [:])
        var didAdd = false
        var keysToClearFromStreaming: [String] = []
        var verified: [String] = []
        for (locatorID, rawText) in pairs {
            guard let source = request.sources[locatorID],
                  request.leafParents[locatorID] == nil || ReaderStructuredTranslation.accepts(rawText) else {
                return false
            }
            let key = request.lease.scope.key(locatorID: locatorID, source: source, targetLanguage: targetLanguage)
            if streamingTranslations[key] != nil {
                keysToClearFromStreaming.append(key)
            }
            if updated[key] != rawText {
                updated[key] = rawText
                didAdd = true
            }
            bucket.blocks[key] = rawText
            verified.append(key)
        }
        stableAttempts.verified(
            verified, for: StableTranslationAttempts.key(scope: request.lease.scope, target: targetLanguage)
        )
        bucket.lastAccessedAt = Date()
        articleBuckets[bucketKey] = bucket
        // Commit finalized translations BEFORE clearing streaming entries so readers never observe a nil gap.
        if didAdd {
            translations = updated
            if persistNow {
                Self.persistBuckets(articleBuckets)
            }
        }
        if !keysToClearFromStreaming.isEmpty {
            var nextStreaming = streamingTranslations
            for key in keysToClearFromStreaming {
                nextStreaming.removeValue(forKey: key)
                streamingKeysByFlightKey[flightKey]?.remove(key)
            }
            streamingTranslations = nextStreaming
        }
        return didAdd
    }

    private func buildArticleContext(articleID: String, blocks: [ContentBlock]) -> String {
        // Cached Markdown can contain hidden links, media references and
        // code. Only use visible prose as context for a plain-text request.
        var chunks: [String] = []
        var totalChars = 0
        for block in blocks where Self.isTranslatableBlock(block) {
            guard !ReaderStructuredTranslation.isLocalLiteral(block.plainText),
                  block.richSpans?.contains(where: { $0.kind == "code" }) != true else { continue }
            let line: String
            switch block.blockType {
            case "heading":
                let hashes = String(repeating: "#", count: min(max(block.level ?? 2, 1), 6))
                line = "\(hashes) \(block.plainText)"
            case "blockquote", "quote":
                line = "> \(block.plainText)"
            case "list_item":
                line = "- \(block.plainText)"
            default:
                line = block.plainText
            }
            chunks.append(line)
            totalChars += line.count + 2
            if totalChars >= Self.maxArticleContextChars {
                break
            }
        }
        return String(chunks.joined(separator: "\n\n").prefix(Self.maxArticleContextChars))
    }

    private nonisolated static func resolveRateLimitDelay(from response: HTTPURLResponse) -> TimeInterval {
        let parsed = ResilientHTTPClient.parseRetryAfter(response.value(forHTTPHeaderField: "Retry-After")) ?? 2.0
        return min(max(parsed, 1.0), 15.0)
    }

    private nonisolated func translateBatchJSONFallback(
        _ batch: [EdgeBlockInputDTO],
        config: BatchStreamConfig
    ) async -> (pairs: [(String, String)], failed: Bool, rateLimitRetryAfter: TimeInterval?) {
        guard config.structure == nil, !Task.isCancelled, await config.lease.isAuthorized else { return ([], false, nil) }
        var req = URLRequest(url: config.fallbackURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearerToken = config.bearerToken, !bearerToken.isEmpty {
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        let targetLangCode = config.targetLanguage.rawValue
        let payload = EdgeTranslationRequestDTO(
            target_lang: targetLangCode,
            article_title: config.articleTitle,
            article_context: config.articleContext,
            blocks: batch
        )
        guard let bodyData = try? JSONEncoder().encode(payload) else { return ([], true, nil) }
        req.httpBody = bodyData

        do {
            let (data, response) = try await ResilientHTTPClient.shared.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                return ([], !Task.isCancelled, nil)
            }
            if http.statusCode == 429 {
                return ([], false, Self.resolveRateLimitDelay(from: http))
            }
            guard (200...299).contains(http.statusCode) else {
                return ([], !Task.isCancelled, nil)
            }
            guard let receipt = TranslationDelivery(
                batch: batch.map { ($0.locator_id, $0.text) }, language: targetLangCode
            ) else { return ([], true, nil) }
            let verified = receipt.decodeJSON(data)
            return (verified.pairs, !verified.complete, nil)
        } catch is CancellationError {
            return ([], false, nil)
        } catch let urlError as URLError where urlError.code == .cancelled {
            return ([], false, nil)
        } catch {
            if Task.isCancelled { return ([], false, nil) }
            Self.logger.error("Translation fallback could not be verified.")
            return ([], true, nil)
        }
    }

    /// Reserve at the last app-owned dispatch point, not when scheduling
    /// lookahead. An interrupted observer cannot prove a request wasn't sent.
    private func reserveStableAttempt(_ batch: [EdgeBlockInputDTO], config: BatchStreamConfig) -> Bool {
        guard !Task.isCancelled, config.lease.isAuthorized,
              activeTaskTokensByFlightKey[config.flightKey] == config.workerToken,
              let current = activeRequestByFlightKey[config.flightKey],
              current.lease == config.lease,
              batch.allSatisfy({ current.sources[$0.locator_id] == $0.text }) else { return false }
        let scope = config.lease.scope
        let units = batch.map {
            scope.key(locatorID: $0.locator_id, source: $0.text, targetLanguage: config.targetLanguage)
        }
        return stableAttempts.reserve(units, for: StableTranslationAttempts.key(scope: scope, target: config.targetLanguage))
    }

    private nonisolated func streamSingleBatch(
        batchIndex: Int,
        batch: [EdgeBlockInputDTO],
        config: BatchStreamConfig
    ) async -> BatchStreamResult {
        guard !Task.isCancelled, await config.lease.isAuthorized else {
            return BatchStreamResult(batchIndex: batchIndex, failed: false, didModify: false, rateLimitRetryAfter: nil)
        }
        var req = URLRequest(url: config.streamURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 45
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let bearerToken = config.bearerToken, !bearerToken.isEmpty {
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        let targetLangCode = config.targetLanguage.rawValue
        let outbound = batch.map { input in
            EdgeBlockInputDTO(
                locator_id: config.structure?.identifier(for: input.locator_id) ?? input.locator_id,
                text: input.text
            )
        }
        let batchLocatorIDs = batch.map(\.locator_id)
        guard var receipt = TranslationDelivery(
            batch: outbound.map { ($0.locator_id, $0.text) }, language: targetLangCode, revision: config.structure?.revision
        ) else { return BatchStreamResult(batchIndex: batchIndex, failed: true, didModify: false, rateLimitRetryAfter: nil) }
        let payload = EdgeTranslationRequestDTO(
            target_lang: targetLangCode,
            article_title: config.articleTitle,
            article_context: config.articleContext,
            blocks: outbound,
            locator_contract: config.structure == nil ? nil : StableTranslationContract.name,
            locator_revision: config.structure?.revision
        )
        guard let bodyData = try? JSONEncoder().encode(payload) else {
            return BatchStreamResult(batchIndex: batchIndex, failed: true, didModify: false, rateLimitRetryAfter: nil)
        }
        req.httpBody = bodyData

        var didModify = false

        func processEvent(_ sseEvent: SSEEvent) async -> Bool {
            let data = Data(sseEvent.data.utf8)
            switch receipt.ingest(data, eventName: sseEvent.event) {
            case .failed:
                return true
            case .preview(let locatorID, let text):
                await applyStreamingDelta(
                    locatorID: locatorID, rawText: text,
                    targetLanguage: config.targetLanguage,
                    flightKey: config.flightKey, workerToken: config.workerToken
                )
            case .commit(let entries):
                let pairs = zip(batchLocatorIDs, outbound).compactMap { parent, wire in
                    entries[wire.locator_id].map { (parent, $0) }
                }
                let committed = await commitBatchPairs(
                    pairs,
                    targetLanguage: config.targetLanguage,
                    flightKey: config.flightKey,
                    workerToken: config.workerToken,
                    persistNow: true
                )
                if committed { didModify = true }
            case nil:
                break
            }
            return receipt.isComplete || receipt.failed
        }

        var supportsOnlyJSON = false
        let result: BatchStreamResult
        do {
            if config.structure != nil {
                guard await reserveStableAttempt(batch, config: config) else {
                    return BatchStreamResult(batchIndex: batchIndex, failed: true, didModify: false, rateLimitRetryAfter: nil)
                }
            }
            let (bytes, response) = try await ResilientHTTPClient.shared.bytes(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw ResilientHTTPClientError.invalidHTTPResponse
            }
            if config.structure != nil && http.url != config.streamURL {
                throw ResilientHTTPClientError.invalidHTTPResponse
            }
            // Unlike legacy pre-admission responses, a generic 429 is not
            // a signed negative dispatch receipt for a structured request.
            if http.statusCode == 429, config.structure == nil {
                let delay = Self.resolveRateLimitDelay(from: http)
                await clearStreamingKeys(
                    for: batchLocatorIDs,
                    targetLanguage: config.targetLanguage,
                    flightKey: config.flightKey,
                    workerToken: config.workerToken
                )
                return BatchStreamResult(
                    batchIndex: batchIndex,
                    failed: false,
                    didModify: didModify,
                    rateLimitRetryAfter: delay
                )
            }
            guard (200...299).contains(http.statusCode), http.mimeType == "text/event-stream" else {
                // Only retry an explicitly unsupported transport. Reposting a
                // failed, partial or interrupted AI job may charge it twice.
                supportsOnlyJSON = config.structure == nil && [404, 405, 406, 415].contains(http.statusCode)
                throw ResilientHTTPClientError.invalidHTTPResponse
            }
            var parser = SSEEventParser()
            var finishedStream = false
            for try await byte in bytes {
                if Task.isCancelled {
                    finishedStream = true
                    break
                }
                if let sseEvent = parser.feed(byte) {
                    if await processEvent(sseEvent) {
                        finishedStream = true
                        break
                    }
                }
            }
            if !finishedStream && !Task.isCancelled {
                for sseEvent in parser.finish() {
                    if await processEvent(sseEvent) {
                        break
                    }
                }
            }
            result = BatchStreamResult(
                batchIndex: batchIndex,
                failed: !Task.isCancelled && !receipt.isComplete,
                didModify: didModify,
                rateLimitRetryAfter: nil
            )
        } catch is CancellationError {
            result = BatchStreamResult(batchIndex: batchIndex, failed: false, didModify: didModify, rateLimitRetryAfter: nil)
        } catch let urlError as URLError where urlError.code == .cancelled {
            result = BatchStreamResult(batchIndex: batchIndex, failed: false, didModify: didModify, rateLimitRetryAfter: nil)
        } catch {
            if Task.isCancelled {
                result = BatchStreamResult(batchIndex: batchIndex, failed: false, didModify: didModify, rateLimitRetryAfter: nil)
            } else if !supportsOnlyJSON {
                result = BatchStreamResult(batchIndex: batchIndex, failed: true, didModify: didModify, rateLimitRetryAfter: nil)
            } else {
                // Existing verified blocks are kept; a user retry replans only missing locators.
                let fallback = await translateBatchJSONFallback(batch, config: config)
                if !Task.isCancelled && !fallback.pairs.isEmpty {
                    let committed = await commitBatchPairs(
                        fallback.pairs,
                        targetLanguage: config.targetLanguage,
                        flightKey: config.flightKey,
                        workerToken: config.workerToken,
                        persistNow: true
                    )
                    if committed { didModify = true }
                }
                result = BatchStreamResult(
                    batchIndex: batchIndex,
                    failed: fallback.failed,
                    didModify: didModify,
                    rateLimitRetryAfter: fallback.rateLimitRetryAfter
                )
            }
        }

        await clearStreamingKeys(
            for: batchLocatorIDs,
            targetLanguage: config.targetLanguage,
            flightKey: config.flightKey,
            workerToken: config.workerToken
        )
        return result
    }

    private func executeSingleViewportCycle(
        flightKey: String,
        articleID: String,
        request: PendingTranslationRequest,
        targetLanguage: SupportedLanguage,
        workerToken: UUID,
        previouslyDispatched: Set<String>
    ) async -> Set<String> {
        // Check cancellation token BEFORE cache lookup so cancelled sessions never inspect or dispatch stale work.
        guard !Task.isCancelled, activeTaskTokensByFlightKey[flightKey] == workerToken else { return previouslyDispatched }
        let blocks = request.blocks
        guard !blocks.isEmpty else { return previouslyDispatched }

        let plan = buildExecutionPlan(articleID: articleID, request: request, targetLanguage: targetLanguage)
        // Re-check cancellation token AFTER cache lookup.
        guard !Task.isCancelled, activeTaskTokensByFlightKey[flightKey] == workerToken else { return previouslyDispatched }
        guard !plan.untranslatedBlocks.isEmpty || plan.needsTitleTranslation else {
            failedArticleKeys.remove(flightKey)
            return previouslyDispatched
        }

        // Visible text only (up to 2,000 chars) for cross-batch terminology consistency.
        let articleContext = buildArticleContext(articleID: articleID, blocks: blocks)

        let streamURL = LiveServicesManager.apiBaseURL
            .appending(path: "translations/blocks/stream")
        let fallbackURL = LiveServicesManager.apiBaseURL
            .appending(path: "translations/blocks")
        let bearerToken = request.lease.scope.requiresSignedAccess
            ? try? await ClerkAuthTokenProvider().bearerToken() : nil
        guard !Task.isCancelled, request.lease.isAuthorized, activeTaskTokensByFlightKey[flightKey] == workerToken else { return previouslyDispatched }

        // Read Frog small-batch sizing (`<=4` paragraphs, `<=1000` chars per batch) so first-paragraph
        // SSE streaming renders in ~1.5-3s instead of stalling 10-20s on giant monolithic JSON batches.
        let batchBlockCap = 4
        let batchCharCap = 1000
        var batches: [[EdgeBlockInputDTO]] = []
        var currentBatch: [EdgeBlockInputDTO] = []
        var currentChars = 0
        if plan.needsTitleTranslation {
            currentBatch.append(EdgeBlockInputDTO(locator_id: plan.titleLocatorID, text: plan.trimmedTitle))
            currentChars += plan.trimmedTitle.count
        }
        for block in plan.untranslatedBlocks {
            let units = request.leavesByParent[block.locatorID] ?? [block.locatorID]
            for locator in units {
                guard let text = request.sources[locator] else { continue }
                let key = request.lease.scope.key(locatorID: locator, source: text, targetLanguage: targetLanguage)
                guard translations[key] == nil else { continue }
                let len = text.utf16.count
                let hasOnlyTitle = plan.needsTitleTranslation && batches.isEmpty && currentBatch.count == 1
                if !hasOnlyTitle && !currentBatch.isEmpty &&
                    (currentBatch.count >= batchBlockCap || currentChars + len > batchCharCap) {
                    batches.append(currentBatch); currentBatch = []; currentChars = 0
                }
                currentBatch.append(EdgeBlockInputDTO(locator_id: locator, text: text))
                currentChars += len
            }
        }
        if !currentBatch.isEmpty { batches.append(currentBatch) }

        func identity(_ block: EdgeBlockInputDTO) -> String {
            request.lease.scope.key(locatorID: block.locator_id, source: block.text, targetLanguage: targetLanguage)
        }
        let requested = batches.flatMap { $0 }
        // Reconcile only unresolved identities against authoritative local commits.
        // A partial/EOF may already have reached the provider; don't repost that
        // transport automatically. Only pre-admission HTTP 429 can retry here.
        let stableKey = StableTranslationAttempts.key(scope: request.lease.scope, target: targetLanguage)
        batches = batches.map { batch in
            batch.filter {
                let key = identity($0)
                return !previouslyDispatched.contains(key) && !stableAttempts.contains(key, for: stableKey)
            }
        }.filter { !$0.isEmpty }
        if batches.isEmpty {
            if requested.contains(where: { translations[identity($0)] == nil }) {
                failedArticleKeys.insert(flightKey)
            }
            return previouslyDispatched
        }

        // A legacy endpoint can otherwise accept a new body, bill for it,
        // and return no structural proof. Negotiate without sharing text,
        // then use only namespaced routes even across a Worker rollback.
        let structure: StableTranslationContract?
        if !request.leavesByParent.isEmpty {
            guard StableTranslationContract.canDispatch(scope: request.lease.scope, bearerToken: bearerToken),
                  request.lease.isAuthorized, !Task.isCancelled,
                  let revision = StableTranslationContract.revision(
                    scope: request.lease.scope, title: request.articleTitle, language: targetLanguage, blocks: blocks
                  ),
                  let supported = await StableTranslationContract.negotiate(
                    base: LiveServicesManager.apiBaseURL, revision: revision, bearerToken: bearerToken
                  ),
                  !Task.isCancelled, request.lease.isAuthorized,
                  activeTaskTokensByFlightKey[flightKey] == workerToken else {
                if !Task.isCancelled, request.lease.isAuthorized, activeTaskTokensByFlightKey[flightKey] == workerToken {
                    failedArticleKeys.insert(flightKey)
                }
                return previouslyDispatched
            }
            structure = supported
        } else {
            structure = nil
        }
        let config = BatchStreamConfig(
            lease: request.lease,
            streamURL: structure?.stream ?? streamURL,
            fallbackURL: structure?.json ?? fallbackURL,
            structure: structure,
            bearerToken: bearerToken,
            articleID: articleID,
            articleTitle: ReaderStructuredTranslation.isLocalLiteral(request.articleTitle) ? "" : request.articleTitle,
            articleContext: articleContext,
            targetLanguage: targetLanguage,
            flightKey: flightKey,
            workerToken: workerToken
        )

        var didModifyAny = false
        var anyBatchFailed = false

        let maxConcurrentBatches = 2
        var pendingBatchIndices = Array(batches.indices)
        var rateLimitRetriesByBatch: [Int: Int] = [:]
        var running: Set<Int> = []
        var dispatched = previouslyDispatched
        let (pivots, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer {
            signal.finish()
            if activeTaskTokensByFlightKey[flightKey] == workerToken {
                viewportPivotByFlightKey.removeValue(forKey: flightKey)
            }
        }

        await withTaskGroup(of: ViewportBatchEvent.self) { group in
            @MainActor
            func listenForPivot() {
                group.addTask {
                    for await _ in pivots { return .pivot }
                    return .pivot
                }
            }
            listenForPivot()

            @MainActor
            func enqueueNext() {
                guard !pendingBatchIndices.isEmpty, request.lease.isAuthorized,
                      !Task.isCancelled, pendingRequestByFlightKey[flightKey] == nil,
                      activeTaskTokensByFlightKey[flightKey] == workerToken else { return }
                let batchIndex = pendingBatchIndices.removeFirst()
                let batch = batches[batchIndex]
                running.insert(batchIndex)
                for block in batch { dispatched.insert(identity(block)) }
                viewportPivotByFlightKey[flightKey] = .init(
                    signal: signal,
                    protectedLocators: Set(running.flatMap { index in
                        batches[index].map { request.leafParents[$0.locator_id] ?? $0.locator_id }
                    })
                )
                group.addTask { [self] in
                    .result(await self.streamSingleBatch(batchIndex: batchIndex, batch: batch, config: config))
                }
            }

            for _ in 0..<min(maxConcurrentBatches, batches.count) { enqueueNext() }
            while !running.isEmpty, let event = await group.next() {
                guard !Task.isCancelled, request.lease.isAuthorized,
                      activeTaskTokensByFlightKey[flightKey] == workerToken else { break }
                guard case .result(let result) = event else {
                    // Fire only for an anchor outside in-flight work. A newer
                    // overlapping request may have replaced the queued pivot.
                    let latest = pendingRequestByFlightKey[flightKey]?.priorityLocatorID
                    let current = viewportPivotByFlightKey[flightKey]?.protectedLocators ?? []
                    if let latest, !current.contains(latest) { break }
                    listenForPivot()
                    continue
                }
                running.remove(result.batchIndex)
                viewportPivotByFlightKey[flightKey] = .init(
                    signal: signal,
                    protectedLocators: Set(running.flatMap { index in
                        batches[index].map { request.leafParents[$0.locator_id] ?? $0.locator_id }
                    })
                )
                if result.didModify { didModifyAny = true }
                if let retryDelay = result.rateLimitRetryAfter {
                    let attempts = rateLimitRetriesByBatch[result.batchIndex, default: 0] + 1
                    rateLimitRetriesByBatch[result.batchIndex] = attempts
                    if attempts <= Self.maxRateLimitRetriesPerBatch {
                        // Respect the server's Retry-After even on viewport changes.
                        pendingBatchIndices.insert(result.batchIndex, at: 0)
                        try? await Task.sleep(for: .seconds(retryDelay))
                        for block in batches[result.batchIndex] { dispatched.remove(identity(block)) }
                        if Task.isCancelled || !request.lease.isAuthorized ||
                            activeTaskTokensByFlightKey[flightKey] != workerToken { break }
                    } else {
                        anyBatchFailed = true
                    }
                } else if result.failed {
                    anyBatchFailed = true
                }
                enqueueNext()
            }
            group.cancelAll()
        }

        let isCurrentWorker = !Task.isCancelled && request.lease.isAuthorized && activeTaskTokensByFlightKey[flightKey] == workerToken
        if isCurrentWorker {
            clearStreamingKeys(for: flightKey)
            let hasUnresolvedDispatch = requested.contains {
                (dispatched.contains(identity($0)) || stableAttempts.contains(identity($0), for: stableKey))
                    && translations[identity($0)] == nil
            }
            if pendingRequestByFlightKey[flightKey] == nil && (anyBatchFailed || hasUnresolvedDispatch) {
                failedArticleKeys.insert(flightKey)
            } else {
                failedArticleKeys.remove(flightKey)
            }
        }

        if isCurrentWorker && didModifyAny {
            let pruned = Self.pruneBuckets(articleBuckets)
            if pruned.count != articleBuckets.count {
                articleBuckets = pruned
                translations = Self.flattenBuckets(pruned)
            }
            Self.persistBuckets(articleBuckets)
        }
        return dispatched
    }
}

// MARK: - 003 Faithful Block Translation Helper (Local Cache / Offline Fallback)

public enum ArticleTranslationHelper {
    /// Returns a deterministic translated string for a `ContentBlock` in `targetLanguage`.
    /// Preserves code and formula blocks untouched (`is_passthrough`).
    public static func translatedText(
        for block: ContentBlock,
        targetLanguage: SupportedLanguage
    ) -> String {
        if block.blockType == "code" || block.blockType == "table" || block.blockType == "formula" || block.blockType == "divider" {
            return block.plainText
        }
        if targetLanguage == .zhHans, let curated = curatedZhHansBlocks[block.plainText] {
            return curated
        }
        // Return original text cleanly when no cached translation is available (never prepend fake prefixes).
        return block.plainText
    }

    public static func translatedTitle(
        _ originalTitle: String,
        targetLanguage: SupportedLanguage
    ) -> String {
        if targetLanguage == .zhHans {
            if let curated = curatedZhHansTitles[originalTitle] {
                return curated
            }
            let normalized = originalTitle
                .replacingOccurrences(of: "’", with: "'")
                .replacingOccurrences(of: "‘", with: "'")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if let match = curatedZhHansTitles.first(where: {
                $0.key.replacingOccurrences(of: "’", with: "'").lowercased() == normalized
            }) {
                return match.value
            }
        }
        return originalTitle
    }

    private static let curatedZhHansTitles: [String: String] = [
        "Why Books Don't Work": "为什么书本并不奏效",
        "The Making of the Modern Library": "现代图书馆的诞生",
        "How AI Models Develop Internal World Representations": "AI 模型如何形成内部世界表征",
        "The Architecture of Deep Attention": "深度注意力的架构",
        "Treat your to-read pile like a river, not a bucket": "把待读清单当作河流，而非水桶",
        "Things we learned about LLMs in 2024": "2024 年我们关于大语言模型的收获",
        "Aggregation Theory": "聚合理论",
        "As We May Think": "诚如所思",
        "Local-First Software": "本地优先软件",
        "Why Typography Matters": "为什么排版至关重要",
        "How to Do Great Work": "如何做出伟大的工作",
        "Aggregation, Distribution, and Calm Reading Software": "聚合、分发与克制的阅读软件",
        "The Quiet Return of Long-Form Reading": "长文阅读的静谧回归",
        "Designing Local-First Software for Calm Focus": "为专注而设计的本地优先软件",
        "Why Typography Shapes How Deeply We Think": "为什么排版会影响我们思考的深度",
        "The Architecture of Durable Personal Knowledge": "持久个人知识库的架构设计",
        "Notes on Building Reliable Distributed Queues": "构建可靠分布式队列的工程笔记",
        "On Reading Books Twice and Keeping Margin Notes": "关于重读经典与保留批注笔记",
        "How Independent Newsletters Rebuilt Editorial Trust": "独立通讯如何重建编辑信任",
        "The Craft of Writing Technical Essays That Age Well": "撰写经久不衰的技术长文之工艺",
        "CS 61A Lecture 1: Functions & Higher-Order Abstraction": "CS 61A 第一讲：函数与高阶抽象"
    ]

    private static let curatedZhHansBlocks: [String: String] = [
        "How to Do Great Work": "如何做出伟大的工作",
        "The four steps are simple: choose a field, learn enough to get to the frontier, notice gaps, and explore promising ones.":
            "四个步骤非常简单：选择一个领域，学习到足以触及前沿，留意其中的空白，然后探索最有前景的方向。",
        "Curiosity is the best guide. Your curiosity never lies, and it knows more than you do about what's worth paying attention to.":
            "好奇心是最好的向导。你的好奇心从不说谎，它比你更清楚什么值得投入注意力。",
        "Work doesn't just happen when you're trying to. There's a kind of undirected thinking you do when walking or taking a shower or lying in bed that can be very powerful.":
            "工作并不仅仅发生在你刻意专注的时候。在散步、淋浴或躺在床上时那种漫无目的的思考，往往具有极其强大的力量。",
        "Aggregation, Distribution, and Calm Reading Software": "聚合、分发与克制的阅读软件",
        "Readers increasingly prefer quiet vertical queues over algorithmic feeds.":
            "读者越来越偏爱安静的纵向阅读队列，而非喧嚣的算法信息流。",
        "Only the public preview excerpt is available without publisher authorization.":
            "在未获得出版方授权的情况下，仅可查看公开预览节选。",
        "Local-first tools keep your library readable on flights, subways, and slow networks without sacrificing cross-device sync.":
            "本地优先的工具让你的阅读库在航班、地铁和弱网环境下依然完整可读，同时不牺牲跨设备同步体验。",
        "When every paragraph carries a deterministic locator ID, highlights, translations, and audio playback remain permanently aligned.":
            "当每一个段落都拥有稳定的锚点时，高亮、译文与音频朗读就能始终保持精确对齐。",
        "Good typography disappears so the author's argument can take center stage without visual fatigue.":
            "优秀的排版会隐身于文字之后，让作者的论述成为焦点，而不带来视觉疲劳。",
        "Separating discovery carousels from a quiet vertical reading queue prevents algorithmic fatigue while encouraging serendipity.":
            "将杂志式的横向发现栏与安静的纵向阅读队列分开，既能激发偶遇好文的惊喜，又能避免算法疲劳。",
        "A personal archive is only truly yours when open JSON and Markdown exports work reliably at any time.":
            "只有当开放的 JSON 和 Markdown 导出随时可用时，个人知识档案才真正属于你。",
        "Idempotency keys and monotonic cursors eliminate duplicate writes when mobile clients reconnect after hours offline.":
            "幂等键与单调游标能够彻底消除移动客户端在离线数小时重连后产生的重复写入问题。",
        "Treat your to-read pile like a river, not a bucket":
            "把待读清单当作河流，而非水桶",
        "Most readers treat their list of saved articles and books like a bucket that demands to be emptied. Every new recommendation adds weight, until opening your reading app feels less like curiosity and more like overdue chores.":
            "许多读者把收藏的文章和书籍清单当作一只必须清空的水桶。每一条新推荐都会增加重量，直到打开阅读应用时感觉不再像好奇探索，反而像处理逾期杂务。",
        "The healthier mental model is to treat your reading queue like a river: a stream that flows past you, from which you pluck a few intriguing pieces here and there, without any guilt about the rest flowing onward to the sea.":
            "更健康的心智模型是把你的待读清单当作一条河流：它从你面前缓缓流过，你只需随手掬起几篇打动你的文章，完全不必为流向大海的其余内容感到愧疚。",
        "Once you accept that you will never read everything worth reading, your attention shifts from throughput to resonance. You read what genuinely pulls at your curiosity today, archive what no longer fits, and leave room for deeper reflection.":
            "一旦你接受自己永远不可能读完所有值得一读的文章，你的注意力就会从「吞吐量」转向「共鸣」。今天真正勾起你好奇心的就去读，不再契合的就归档，为更深层的思考留出空间。",
        "You don't have to drink the entire river to enjoy a cold glass of water.":
            "你不必喝光整条河流，才能享受一杯清凉的水。",
        "Good reading software should reinforce that calm rhythm — making it effortless to save things when they catch your eye, and equally effortless to let them go when the moment has passed.":
            "好的阅读软件应当强化这种从容的节奏——让你在眼前一亮时毫不费力地收藏，也能在兴致过去后同样轻松自如地放下。"
    ]
}

// MARK: - Privacy-Safe Reader Open & Avatar Reliability Tracker (Issue #30)

/// Tracks a single Reader open lifecycle (`reader_open` -> `reader_content_ready` [`data_ready` / `ui_ready`]
/// or `reader_load_failed` / `reader_open_cancelled`) with a monotonic `ContinuousClock` timer and opaque
/// `operation_id`. Emits zero per-frame, per-block, or per-scroll-tick events.
@MainActor
final class ReaderOpenTelemetryTracker {
    private var activeTimer: ReliabilityOperationTimer?
    private var activeSourceType: ReliabilitySourceType = .unknown
    private var activeCacheHit: ReliabilityCacheHit = .unknown
    private var didRecordAvatarForOperationID: String?

    func beginOpen(
        item: LibraryItemViewModel,
        startedWithPlaceholder: Bool,
        isOffline: Bool
    ) {
        if activeTimer != nil {
            cancelIfPending(isOffline: isOffline)
        }
        let timer = ReliabilityOperationTimer()
        let isEmailNewsletter = item.id.hasPrefix("gmail-")
            || item.id.hasPrefix("fwd-")
            || item.canonicalURL.hasPrefix("readerpod-mail://")
        let sourceType = ReliabilitySourceType(
            sourceType: item.sourceType,
            isNewsletter: isEmailNewsletter,
            isRSS: item.savedVia == .rss
        )
        let cacheHit: ReliabilityCacheHit = startedWithPlaceholder ? .network : .disk
        activeTimer = timer
        activeSourceType = sourceType
        activeCacheHit = cacheHit

        LiveServicesManager.reliabilityTelemetry.recordReaderOpen(
            operationID: timer.operationID,
            sourceType: sourceType,
            cacheHit: cacheHit,
            networkState: ReliabilityNetworkState(isOffline: isOffline)
        )
    }

    func completeAfterExtraction(
        item: LibraryItemViewModel,
        blocks: [ContentBlock],
        hasPlaceholderOnly: Bool,
        isOffline: Bool
    ) async {
        guard let timer = activeTimer else { return }
        let sourceType = activeSourceType
        let cacheHit = activeCacheHit
        let networkState = ReliabilityNetworkState(isOffline: isOffline)
        let completeness = classifyBodyCompleteness(
            item: item,
            blocks: blocks,
            hasPlaceholderOnly: hasPlaceholderOnly
        )

        if item.accessState == .fetchFailed || completeness == .empty || completeness == .placeholder {
            activeTimer = nil
            let errCategory: ReliabilityErrorCategory = isOffline
                ? .offline
                : (item.accessState == .paywallPreview ? .paywall : .extractionEmpty)
            LiveServicesManager.reliabilityTelemetry.recordReaderLoadFailed(
                operationID: timer.operationID,
                sourceType: sourceType,
                bodyCompleteness: completeness,
                errorCategory: errCategory,
                durationMS: timer.elapsedMilliseconds(),
                networkState: networkState
            )
            return
        }

        // 1. Data-ready milestone immediately after extraction/cache validation completes.
        LiveServicesManager.reliabilityTelemetry.recordReaderContentReady(
            operationID: timer.operationID,
            sourceType: sourceType,
            bodyCompleteness: completeness,
            readyStage: .dataReady,
            cacheHit: cacheHit,
            durationMS: timer.elapsedMilliseconds(),
            blockCount: blocks.count,
            networkState: networkState
        )

        // 2. Yield to next MainActor turn so SwiftUI commits the readable content frame before marking ui_ready.
        await Task.yield()
        guard !Task.isCancelled else {
            cancelIfPending(isOffline: isOffline)
            return
        }
        guard activeTimer?.operationID == timer.operationID else { return }
        activeTimer = nil
        LiveServicesManager.reliabilityTelemetry.recordReaderContentReady(
            operationID: timer.operationID,
            sourceType: sourceType,
            bodyCompleteness: completeness,
            readyStage: .uiReady,
            cacheHit: cacheHit,
            durationMS: timer.elapsedMilliseconds(),
            blockCount: blocks.count,
            networkState: networkState
        )
    }

    func cancelIfPending(isOffline: Bool) {
        guard let timer = activeTimer else { return }
        activeTimer = nil
        LiveServicesManager.reliabilityTelemetry.recordReaderOpenCancelled(
            operationID: timer.operationID,
            sourceType: activeSourceType,
            durationMS: timer.elapsedMilliseconds(),
            networkState: ReliabilityNetworkState(isOffline: isOffline)
        )
    }

    func recordAvatarResolution(
        hasAvatarURL: Bool,
        isCached: Bool,
        isPersonalSite: Bool,
        isOffline: Bool
    ) {
        let opID = activeTimer?.operationID ?? UUID().uuidString.lowercased()
        guard didRecordAvatarForOperationID != opID else { return }
        didRecordAvatarForOperationID = opID
        let source: ReliabilityAvatarResolutionSource
        if hasAvatarURL {
            source = isCached ? .cachedPortrait : .verifiedPortrait
        } else {
            source = isPersonalSite ? .faviconFallback : .monogramFallback
        }
        LiveServicesManager.reliabilityTelemetry.recordAuthorAvatarResolved(
            operationID: opID,
            resolutionSource: source,
            result: hasAvatarURL ? .success : .fallback,
            cacheHit: isCached ? .memory : .network,
            durationMS: activeTimer?.elapsedMilliseconds() ?? 0,
            networkState: ReliabilityNetworkState(isOffline: isOffline)
        )
    }

    func recordUnexpectedReplaceIfNeeded(
        startedWithPlaceholder: Bool,
        initialItem: LibraryItemViewModel,
        updatedItem: LibraryItemViewModel,
        preservedScrollAnchor: Bool,
        isOffline: Bool
    ) {
        guard !startedWithPlaceholder, updatedItem.contentVersion != initialItem.contentVersion else { return }
        LiveServicesManager.reliabilityTelemetry.recordReaderUnexpectedContentReplace(
            operationID: UUID().uuidString.lowercased(),
            sourceType: ReliabilitySourceType(sourceType: updatedItem.sourceType, isRSS: updatedItem.savedVia == .rss),
            previousCompleteness: initialItem.bodyCompleteness,
            newCompleteness: updatedItem.bodyCompleteness,
            previousBlockCount: initialItem.blocks.count,
            newBlockCount: updatedItem.blocks.count,
            contentVersion: updatedItem.contentVersion,
            preservedScrollAnchor: preservedScrollAnchor,
            blockedDowngrade: false,
            networkState: ReliabilityNetworkState(isOffline: isOffline)
        )
    }

    private func classifyBodyCompleteness(
        item: LibraryItemViewModel,
        blocks: [ContentBlock],
        hasPlaceholderOnly: Bool
    ) -> ReliabilityBodyCompleteness {
        if item.accessState == .paywallPreview {
            return .paywallPreview
        }
        if item.bodyCompleteness != .unknown {
            return ReliabilityBodyCompleteness(bodyCompleteness: item.bodyCompleteness)
        }
        if blocks.isEmpty {
            return .empty
        }
        if hasPlaceholderOnly {
            if blocks.count == 1 && blocks.first?.locatorID == "blk_0001_summary" {
                return .summaryOnly
            }
            return .placeholder
        }
        let proseBlocks = blocks.filter {
            $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
                && !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let totalChars = proseBlocks.reduce(0) { $0 + $1.plainText.count }
        if item.accessState == .partialExtraction || (proseBlocks.count < 2 && totalChars < 240) {
            return .partial
        }
        return .full
    }
}
