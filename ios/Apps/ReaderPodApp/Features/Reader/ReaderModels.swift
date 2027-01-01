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
        case .topPicks: return String(localized: "Top Stories")
        case .forYou: return String(localized: "For You")
        case .becauseYouRead: return String(localized: "Because You Read")
        case .trending: return String(localized: "Trending")
        case .favoriteAuthors: return String(localized: "Favorite Authors")
        case .timelessClassics: return String(localized: "Timeless Classics")
        }
    }

    public var subtitle: String {
        switch self {
        case .topPicks: return String(localized: "Curated long-form essays from our editors")
        case .forYou: return String(localized: "Matched to your reading topics and saved authors")
        case .becauseYouRead: return String(localized: "Connected to articles you recently read")
        case .trending: return String(localized: "External hotlists and verified reader activity")
        case .favoriteAuthors: return String(localized: "Recent essays from writers you follow")
        case .timelessClassics: return String(localized: "Enduring essays worth revisiting")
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

public enum NotInterestedTarget: Equatable, Hashable, Sendable {
    case article(String)
    case author(String)
    case source(String)
    case topic(String)

    public var label: String {
        switch self {
        case .article: return String(localized: "This article")
        case .author(let name): return String(localized: "Author: \(name)")
        case .source(let domain): return String(localized: "Source: \(domain)")
        case .topic(let topic): return String(localized: "Topic: #\(topic)")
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
    var qualifiesForFiveMinuteReads: Bool { (1...5).contains(readingTimeMinutes) }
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
        contentVersion: Int = 1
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
            return raw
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
        preferredArtworkAspectRatio >= 1.9
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    public func toLibraryItemViewModel() -> LibraryItemViewModel {
        let resolvedSourceType: ReaderPodCore.SourceType = switch normalizedContentKind {
        case "podcast": .podcast
        case "x_article": .xArticle
        case "video": .youtube
        default: .web
        }
        return LibraryItemViewModel(
            id: "discover-\(id)",
            articleID: articleID,
            sourceType: resolvedSourceType,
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
            publishedAt: publishedAt,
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
        case .all: return String(localized: "All")
        case .article: return String(localized: "Articles")
        case .podcast: return String(localized: "Podcasts")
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
        case .original: return String(localized: "Original")
        case .fullTranslation: return String(localized: "Translated")
        case .bilingual: return String(localized: "Bilingual")
        }
    }

    public var fullLabel: String {
        switch self {
        case .original: return String(localized: "Original Text")
        case .fullTranslation: return String(localized: "Full Translation")
        case .bilingual: return String(localized: "Paragraph Bilingual")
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
        case .zhHans: return String(localized: "Chinese")
        case .en: return String(localized: "English")
        case .ja: return String(localized: "Japanese")
        case .ko: return String(localized: "Korean")
        case .es: return String(localized: "Spanish")
        case .fr: return String(localized: "French")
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
        case .matchSystem: return String(localized: "Match System")
        case .light: return String(localized: "White")
        case .sepia: return String(localized: "Sepia")
        case .dawn: return String(localized: "Dawn")
        case .paper: return String(localized: "Paper")
        case .carbon: return String(localized: "Carbon")
        case .dark: return String(localized: "Dark")
        case .pureBlack: return String(localized: "Black")
        case .winter: return String(localized: "Winter")
        case .forest: return String(localized: "Forest")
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

    /// High-contrast long-form prose ink dedicated to bilingual translations (WCAG AAA >= 9.5:1 on
    /// warm themes, >= 11:1 on neutral/dark/pureBlack themes) — one subtle step softer than
    /// `primaryTextColor` for effortless sustained reading while preserving clear original-vs-translation hierarchy.
    public func translationTextColor(for systemScheme: ColorScheme) -> Color {
        switch resolved(for: systemScheme) {
        case .light, .matchSystem: return Color(red: 0.15, green: 0.16, blue: 0.19)
        case .sepia: return Color(red: 0.28, green: 0.22, blue: 0.16)
        case .dawn: return Color(red: 0.27, green: 0.21, blue: 0.20)
        case .paper: return Color(red: 0.19, green: 0.19, blue: 0.18)
        case .carbon: return Color(red: 0.85, green: 0.86, blue: 0.89)
        case .dark: return Color(red: 0.85, green: 0.86, blue: 0.89)
        case .pureBlack: return Color(red: 0.87, green: 0.88, blue: 0.90)
        case .winter: return Color(red: 0.82, green: 0.87, blue: 0.93)
        case .forest: return Color(red: 0.81, green: 0.89, blue: 0.84)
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
    public var translationTextColor: Color { translationTextColor(for: .light) }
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
        case .lxgwWenKai: return String(localized: "LXGW WenKai")
        case .notoSerifSC: return String(localized: "Noto Serif SC")
        case .zhuqueFangsong: return String(localized: "Zhuque Fangsong")
        case .pingFang: return String(localized: "PingFang SC")
        case .shipporiMincho: return String(localized: "Shippori Mincho")
        case .gowunBatang: return String(localized: "Gowun Batang")
        case .ebGaramond: return "EB Garamond"
        case .vollkorn: return "Vollkorn"
        }
    }

    public var regionBadge: String? {
        switch self {
        case .lxgwWenKai, .notoSerifSC, .zhuqueFangsong, .pingFang: return String(localized: "Chinese")
        case .shipporiMincho: return String(localized: "Japanese")
        case .gowunBatang: return String(localized: "Korean")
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
            return .system(size: size, weight: .regular, design: .serif)
        case .inter:
            return .custom("Inter-Regular", size: size, relativeTo: .body)
        case .sfPro:
            return .system(size: size, weight: .regular, design: .default)
        case .avenirNext:
            return .custom("AvenirNext-Regular", size: size, relativeTo: .body)
        case .atkinson:
            return .custom("AtkinsonHyperlegible-Regular", size: size, relativeTo: .body)
        case .mono:
            return .system(size: size, weight: .regular, design: .monospaced)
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
            return .system(size: size, weight: .bold, design: .serif)
        case .inter:
            return .custom("Inter-Regular_Bold", size: size, relativeTo: .title)
        case .sfPro:
            return .system(size: size, weight: .bold, design: .default)
        case .avenirNext:
            return .custom("AvenirNext-DemiBold", size: size, relativeTo: .title)
        case .atkinson:
            return .custom("AtkinsonHyperlegible-Bold", size: size, relativeTo: .title)
        case .mono:
            return .system(size: size, weight: .bold, design: .monospaced)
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
        case .compact: return String(localized: "Compact")
        case .standard: return String(localized: "Standard")
        case .wide: return String(localized: "Wide")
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
        case .notoSerifSC: return String(localized: "Noto Serif SC")
        case .lxgwWenKai: return String(localized: "LXGW WenKai")
        case .zhuqueFangsong: return String(localized: "Zhuque Fangsong")
        case .pingFang: return String(localized: "PingFang")
        }
    }

    public var styleDescriptor: String {
        switch self {
        case .notoSerifSC: return String(localized: "Serif · Editorial Long-Form")
        case .lxgwWenKai: return String(localized: "Kai · Warm & Bookish")
        case .zhuqueFangsong: return String(localized: "Fangsong · Classic & Refined")
        case .pingFang: return String(localized: "Sans-Serif · Modern & Crisp")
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

    /// Optical size for Chinese/CJK blocks relative to Latin body size (0.95x balances thin CJK serif strokes cleanly).
    public var opticalChineseBodySize: CGFloat {
        max(13.5, (CGFloat(fontSize) * 0.95 * 2).rounded() / 2)
    }

    /// Calibrated inter-line spacing for CJK SwiftUI fallback views via `ReaderTypographyMetrics`
    /// (TextKit 2 prose applies full `minimumLineHeight` / `maximumLineHeight` / `effectiveLineSpacing`).
    public var opticalChineseLineSpacing: CGFloat {
        CGFloat(
            ReaderTypographyMetrics.lineMetrics(
                fontSize: fontSize,
                userLineSpacing: lineSpacing,
                isCJKDominant: true,
                intrinsicLineHeight: Double(opticalChineseBodySize) * 1.44
            ).effectiveLineSpacing
        )
    }

    /// Calibrated inter-paragraph spacing from `ReaderTypographyMetrics` (always >= 24pt and >= 1.85x inter-line gap).
    public func paragraphSpacing(isCJKDominant: Bool) -> CGFloat {
        CGFloat(
            ReaderTypographyMetrics.paragraphSpacing(
                fontSize: fontSize,
                userLineSpacing: lineSpacing,
                isCJKDominant: isCJKDominant
            )
        )
    }

    /// Calibrated SwiftUI `.lineSpacing(...)` for secondary/fallback prose views (e.g., paywall previews).
    public func effectiveSwiftUILineSpacing(for text: String, size: CGFloat? = nil) -> CGFloat {
        let effectiveSize = Double(size ?? CGFloat(fontSize))
        let isCJK = ReaderTypographyMetrics.isCJKDominant(text)
        let estimatedIntrinsic = isCJK ? (ReaderTypographyMetrics.opticalCJKBodySize(fontSize: effectiveSize) * 1.44) : (effectiveSize * 1.25)
        return CGFloat(
            ReaderTypographyMetrics.lineMetrics(
                fontSize: effectiveSize,
                userLineSpacing: lineSpacing,
                isCJKDominant: isCJK,
                intrinsicLineHeight: estimatedIntrinsic
            ).effectiveLineSpacing
        )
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

    private func applyCJKOpticalKerning(
        to attr: inout AttributedString,
        sourceText: String,
        fontSize: CGFloat,
        includeIdeographTracking: Bool
    ) {
        let adjustments = CJKOpticalKerning.proseAdjustments(
            in: sourceText,
            fontSize: Double(fontSize),
            includeIdeographTracking: includeIdeographTracking
        )
        guard !adjustments.isEmpty else { return }
        let utf16 = sourceText.utf16
        for adjustment in adjustments {
            guard adjustment.utf16Location >= 0,
                  adjustment.utf16Location + adjustment.utf16Length <= utf16.count,
                  let startUTF16 = utf16.index(utf16.startIndex, offsetBy: adjustment.utf16Location, limitedBy: utf16.endIndex),
                  let endUTF16 = utf16.index(startUTF16, offsetBy: adjustment.utf16Length, limitedBy: utf16.endIndex),
                  let attrStart = AttributedString.Index(startUTF16, within: attr),
                  let attrEnd = AttributedString.Index(endUTF16, within: attr),
                  attrStart < attrEnd else {
                continue
            }
            attr[attrStart..<attrEnd].kern = CGFloat(adjustment.kern)
        }
    }

    public func applyPairedBodyFonts(
        to attr: inout AttributedString,
        sourceText: String,
        size: CGFloat? = nil
    ) {
        let baseSize = size ?? CGFloat(fontSize)
        let cjkSize = max(12.5, (baseSize * 0.95 * 2).rounded() / 2)
        applyPairedFonts(
            to: &attr,
            sourceText: sourceText,
            latinFont: fontFamily.bodyFont(size: baseSize),
            chineseFont: chineseFontFamily.bodyFont(size: cjkSize)
        )
        applyCJKOpticalKerning(
            to: &attr,
            sourceText: sourceText,
            fontSize: cjkSize,
            includeIdeographTracking: ReaderTypographyMetrics.isCJKDominant(sourceText)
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
            ? max(12.5, (baseSize * 0.95 * 2).rounded() / 2)
            : opticalChineseBodySize
        applyPairedFonts(
            to: &attr,
            sourceText: sourceText,
            latinFont: fontFamily.bodyFont(size: latinSize),
            chineseFont: chineseFontFamily.bodyFont(size: cjkSize)
        )
        applyCJKOpticalKerning(
            to: &attr,
            sourceText: sourceText,
            fontSize: cjkSize,
            includeIdeographTracking: ReaderTypographyMetrics.isCJKDominant(sourceText)
        )
    }

    public func applyPairedTitleFonts(
        to attr: inout AttributedString,
        sourceText: String,
        size: CGFloat
    ) {
        let cjkSize = max(15, (size * 0.95 * 2).rounded() / 2)
        applyPairedFonts(
            to: &attr,
            sourceText: sourceText,
            latinFont: fontFamily.titleFont(size: size),
            chineseFont: chineseFontFamily.titleFont(size: cjkSize)
        )
        applyCJKOpticalKerning(
            to: &attr,
            sourceText: sourceText,
            fontSize: cjkSize,
            includeIdeographTracking: false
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

public enum HighlightColor: String, CaseIterable, Identifiable, Sendable {
    case yellow
    case blue
    case green
    case pink

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .yellow: return String(localized: "Yellow")
        case .blue: return String(localized: "Blue")
        case .green: return String(localized: "Green")
        case .pink: return String(localized: "Pink")
        }
    }

    public var tintColor: Color {
        switch self {
        case .yellow: return Color.yellow
        case .blue: return Color.blue
        case .green: return Color.green
        case .pink: return Color.pink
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
        let selection = UTF16TextRange.selection(start: utf16Start, length: utf16Length)
        self.utf16Start = selection?.location
        self.utf16Length = selection?.length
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
            resolvedSha = "v1-\(payload.blocks.count)"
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
            ?? (markdownBody.map(LocatorBuilder.sha256Hex) ?? "ext-\(blocks.count)")
        let key = CacheKey(
            articleID: articleID,
            contentVersion: contentVersion,
            contentSha256: "ext:\(sha)"
        )
        var resolvedTables = tables
        for block in blocks where block.blockType == "table" && resolvedTables[block.locatorID] == nil {
            if let parsed = MarkdownBlockProjector.parseTableData(from: block.plainText) {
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

    public func rekeyArticle(from oldArticleID: String, to newArticleID: String, overwrite: Bool = false) {
        guard !oldArticleID.isEmpty, !newArticleID.isEmpty, oldArticleID != newArticleID else { return }
        guard let oldKey = latestKeyByArticleID[oldArticleID],
              let entry = entriesByKey[oldKey] else {
            if overwrite, let staleKey = latestKeyByArticleID.removeValue(forKey: newArticleID) {
                entriesByKey.removeValue(forKey: staleKey)
            }
            return
        }
        if !overwrite, latestKeyByArticleID[newArticleID] != nil {
            return
        }
        let migratedKey = CacheKey(
            articleID: newArticleID,
            contentVersion: oldKey.contentVersion,
            contentSha256: oldKey.contentSha256
        )
        store(projected: entry.projected, markdownBody: entry.markdownBody, for: migratedKey)
    }

    public func retainMatchingEdition(articleID: String, contentVersion: Int, blocks: [ContentBlock]) {
        guard let key = latestKeyByArticleID[articleID],
              let entry = entriesByKey[key] else { return }
        if key.contentVersion != contentVersion || entry.projected.blocks != blocks {
            latestKeyByArticleID.removeValue(forKey: articleID)
            entriesByKey.removeValue(forKey: key)
        }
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

/// Per-locator `@Observable` leaf slot isolating SwiftUI view invalidations to the single block
/// (or title) whose streaming delta or committed translation actually changed.
@Observable
@MainActor
public final class BlockTranslationSlot {
    public fileprivate(set) var text: String?
    public fileprivate(set) var committedText: String?
    public fileprivate(set) var isStreaming: Bool

    init(text: String? = nil, committedText: String? = nil, isStreaming: Bool = false) {
        self.text = text
        self.committedText = committedText
        self.isStreaming = isStreaming
    }
}

enum ReaderTranslationFailure: Error, Equatable, Sendable {
    case unavailable
    case connectionInterrupted
    case signInRequired(sessionExpired: Bool)
    case signInCompleted
    case startUnavailable
    case accountVerificationUnavailable
    case quotaVerificationUnavailable
    case planChanged
    case unconfirmedQuota(retryAt: Date)
    case admission(EdgeQuotaError, retryAt: Date?)

    private static let unknownResetCooldown: TimeInterval = 60

    var retryAt: Date? {
        switch self {
        case .unconfirmedQuota(let retryAt): return retryAt
        case .admission(_, let retryAt): return retryAt
        default: return nil
        }
    }

    var hasConfirmedResetTime: Bool {
        if case .admission(let quota, let retryAt) = self {
            return quota.resetAt != nil && quota.resetAt == retryAt
        }
        return false
    }

    func allowsRequest(userInitiated: Bool, now: Date) -> Bool {
        switch self {
        case .unavailable: return true
        case .signInRequired, .startUnavailable: return false
        case .accountVerificationUnavailable, .quotaVerificationUnavailable, .planChanged, .signInCompleted,
             .connectionInterrupted:
            return userInitiated
        case .unconfirmedQuota(let retryAt): return userInitiated && now >= retryAt
        case .admission(let quota, let retryAt):
            switch quota {
            case .quotaExceeded: return userInitiated && (retryAt.map { now >= $0 } ?? false)
            case .rateLimited, .membershipUnavailable:
                return userInitiated && (retryAt.map { now >= $0 } ?? true)
            case .tierRequired: return false
            }
        }
    }

    // A denial is visible even if earlier batches or the disk cache supplied some translations.
    var isAdmissionFailure: Bool { self != .unavailable }

    // A viewport cancellation or language change cannot resolve an access or quota refusal.
    func retainsQuotaOnCancellation(endingSession: Bool = false, now: Date = .distantPast) -> Bool {
        switch self {
        case .unconfirmedQuota, .admission(.quotaExceeded, _): true
        case .admission(.tierRequired, _), .planChanged, .signInRequired, .signInCompleted, .startUnavailable:
            !endingSession
        case .admission(.rateLimited, let retryAt): (retryAt ?? .distantPast) > now
        default: false
        }
    }

    var priority: Int {
        switch self {
        case .admission(.quotaExceeded(_, _, _, _, let code, _), _):
            return code == "DAILY_QUOTA_EXCEEDED" ? 3 : 4
        case .admission(.tierRequired, _), .signInRequired, .startUnavailable: return 2
        case .unconfirmedQuota, .admission(.membershipUnavailable, _), .accountVerificationUnavailable,
             .quotaVerificationUnavailable: return 1
        case .admission(.rateLimited, _), .planChanged, .signInCompleted, .connectionInterrupted: return 0
        case .unavailable: return -1
        }
    }

    // Only fixed local categories may be written to the public log. Never include
    // arbitrary server codes, messages, article identifiers or subscription details.
    var diagnosticReason: String {
        switch self {
        case .unavailable: "TRANSLATION_UNAVAILABLE"
        case .connectionInterrupted: "CONNECTION_INTERRUPTED"
        case .signInRequired(let expired): expired ? "TOKEN_EXPIRED" : "SIGN_IN_REQUIRED"
        case .signInCompleted: "SIGN_IN_COMPLETED"
        case .startUnavailable: "START_UNAVAILABLE"
        case .accountVerificationUnavailable: "ACCOUNT_ACCESS_UNAVAILABLE"
        case .quotaVerificationUnavailable: "QUOTA_LEDGER_UNAVAILABLE"
        case .planChanged: "PLAN_CHANGED"
        case .unconfirmedQuota: "UNCONFIRMED_402"
        case .admission(.tierRequired, _): "TIER_REQUIRED"
        case .admission(.membershipUnavailable, _): "MEMBERSHIP_UNAVAILABLE"
        case .admission(.rateLimited, _): "RATE_LIMITED"
        case .admission(.quotaExceeded(_, _, _, _, let code, _), _):
            switch code {
            case "TRANSLATION_LIMIT_EXCEEDED", "MONTHLY_QUOTA_EXCEEDED", "DAILY_QUOTA_EXCEEDED": code
            default: "QUOTA_EXCEEDED"
            }
        }
    }

    func preferring(_ other: Self) -> Self {
        if priority != other.priority { return priority > other.priority ? self : other }
        // The body may confirm token expiry after the initial 401 headers.
        if case .signInRequired(false) = self, case .signInRequired(true) = other { return other }
        // When both refusals are equally specific, never replace the later bound with an earlier one.
        return (retryAt ?? .distantPast) >= (other.retryAt ?? .distantPast) ? self : other
    }

    static func from(response: HTTPURLResponse, data: Data?, now: Date) -> Self? {
        let status = response.statusCode
        if status == 401 {
            return .signInRequired(sessionExpired: EdgeQuotaError.responseCode(from: data) == "TOKEN_EXPIRED")
        }
        // Even an authenticated request can receive 403 UNKNOWN_SKU. Do not infer an account restriction.
        if status == 403 { return .startUnavailable }
        if let quota = EdgeQuotaError.parseTranslationResponse(response: response, data: data) {
            if case .tierRequired(let required, let current?, _, _) = quota {
                // Trial has no paid-tier equivalent. Never suggest buying an
                // already satisfied or unverifiable upgrade.
                guard let paid = current.paidTierEquivalent, paid < required else {
                    return .unconfirmedQuota(retryAt: now.addingTimeInterval(unknownResetCooldown))
                }
            }
            let resetAt = quota.resetAt.flatMap { date in
                let delay = date.timeIntervalSince(now)
                return delay > 0 && delay <= 366 * 86_400 ? date : nil
            }
            let retryAt = resetAt ?? quota.retryAfterSeconds.map { now.addingTimeInterval(TimeInterval($0)) }
            if case .quotaExceeded = quota, retryAt == nil {
                // No server reset was supplied. Limit manual rechecks without claiming an allowance reset.
                return .admission(quota, retryAt: now.addingTimeInterval(unknownResetCooldown))
            }
            return .admission(quota, retryAt: retryAt)
        }
        if status == 402 { return .unconfirmedQuota(retryAt: now.addingTimeInterval(unknownResetCooldown)) }
        if status == 503 {
            if EdgeQuotaError.hasMembershipUnavailableHeader(response) {
                return .admission(.membershipUnavailable(serverMessage: nil), retryAt: nil)
            }
            switch EdgeQuotaError.responseCode(from: data) {
            case "ACCOUNT_ACCESS_UNAVAILABLE": return .accountVerificationUnavailable
            case "QUOTA_LEDGER_UNAVAILABLE": return .quotaVerificationUnavailable
            default: return nil
            }
        }
        return nil
    }
}

@Observable
@MainActor
public final class LiveTranslationCache {
    public static let shared = LiveTranslationCache()

    private static let legacyStorageKey = "readerpod.liveTranslationCache.v1"
    private static let maxCachedArticles = 100
    public nonisolated static let defaultPersistenceDebounce: Duration = .milliseconds(1500)
    public nonisolated static let titleDeferralAnchorThreshold = 3
    public nonisolated static let defaultSSETimeoutInterval: TimeInterval = 25
    public nonisolated static let defaultJSONFallbackTimeoutInterval: TimeInterval = 20
    public nonisolated static let defaultFirstBlockStallTimeout: Duration = .seconds(15)
    private nonisolated static let maxArticleContextChars = 2000
    private nonisolated static let noTranslationNeededSentinel = "NO_TRANSLATION_NEEDED"
    private nonisolated static let maxRateLimitRetriesPerBatch = 2
    fileprivate nonisolated static let logger = Logger(subsystem: "app.readerpod.ios", category: "LiveTranslationCache")

    protocol NetworkTransport: Sendable {
        func streamSSE(
            for request: URLRequest,
            onHeaders: @Sendable (URLResponse) async -> Void,
            onResponse: @Sendable (URLResponse) async throws -> Bool,
            onEvent: @Sendable (SSEEvent) async throws -> Bool
        ) async throws
        func fetchData(
            for request: URLRequest, shouldRetry: @escaping @Sendable () async -> Bool
        ) async throws -> (Data, URLResponse)
        func bearerToken() async -> String?
    }

    struct DefaultNetworkTransport: NetworkTransport {
        let client: ResilientHTTPClient
        let now: @Sendable () -> Date

        init(client: ResilientHTTPClient = .shared, now: @escaping @Sendable () -> Date = { Date() }) {
            self.client = client
            self.now = now
        }

        func streamSSE(
            for request: URLRequest,
            onHeaders: @Sendable (URLResponse) async -> Void,
            onResponse: @Sendable (URLResponse) async throws -> Bool,
            onEvent: @Sendable (SSEEvent) async throws -> Bool
        ) async throws {
            let (bytes, response) = try await client.bytes(for: request)
            await onHeaders(response)
            if let http = response as? HTTPURLResponse {
                if [401, 402, 429, 503].contains(http.statusCode) {
                    var body = Data()
                    do {
                        // One extra byte lets the shared decoder reject a truncated body.
                        for try await byte in bytes.prefix(64_001) {
                            try Task.checkCancellation()
                            body.append(byte)
                        }
                    } catch {
                        try Task.checkCancellation()
                        body.removeAll()
                    }
                    if let failure = ReaderTranslationFailure.from(response: http, data: body, now: now()) {
                        // bytes(for:) counts 5xx before its caller can inspect the body.
                        // These 503s concern verification and should leave the provider breaker unchanged.
                        if http.statusCode == 503, !EdgeQuotaError.hasMembershipUnavailableHeader(http) {
                            client.revertCircuitBreakerFailure(for: request.url)
                        }
                        throw failure
                    }
                } else if let failure = ReaderTranslationFailure.from(response: http, data: nil, now: now()) {
                    throw failure
                }
            }
            guard try await onResponse(response) else { return }
            var parser = SSEEventParser()
            var finished = false
            for try await byte in bytes {
                if Task.isCancelled {
                    finished = true
                    break
                }
                if let sseEvent = parser.feed(byte) {
                    if try await onEvent(sseEvent) {
                        finished = true
                        break
                    }
                }
            }
            if !finished && !Task.isCancelled {
                for sseEvent in parser.finish() {
                    if try await onEvent(sseEvent) {
                        break
                    }
                }
            }
        }

        func fetchData(
            for request: URLRequest, shouldRetry: @escaping @Sendable () async -> Bool
        ) async throws -> (Data, URLResponse) {
            try await client.data(for: request, handlingTranslationAdmission: true, shouldRetry: shouldRetry)
        }

        func bearerToken() async -> String? {
            try? await ClerkAuthTokenProvider().bearerToken()
        }
    }

    private final class ActiveCycleState {
        let workerToken: UUID
        let cycleToken: UUID
        var revealBuffer: TranslationOrderedRevealBuffer
        var cycleTask: Task<Void, Never>?
        var isCancelledForPivot: Bool = false
        var didModifyAny: Bool = false
        var failure: ReaderTranslationFailure?

        init(workerToken: UUID, cycleToken: UUID, batches: [[String]]) {
            self.workerToken = workerToken
            self.cycleToken = cycleToken
            self.revealBuffer = TranslationOrderedRevealBuffer(batches: batches)
        }
    }

    private enum StreamStallError: Error {
        case firstBlockTimedOut
    }

    private enum SSEAttemptOutcome: Sendable {
        case streamCompleted(rateLimitRetryAfter: TimeInterval?)
        case watchdogDisarmed
    }

    private struct SSEAttemptState: Sendable {
        var receivedLocatorIDs: Set<String> = []
        var didModify: Bool = false
        var timedOut: Bool = false
        var rateLimitRetryAfter: TimeInterval?
        var rejectionResponse: HTTPURLResponse?
        var rejectionReceivedAt: ContinuousClock.Instant?
    }

    fileprivate struct ArticleTranslationBucket: Codable, Sendable {
        var lastAccessedAt: Date
        var blocks: [String: String]
    }

    fileprivate struct DiskTranslationEnvelope: Codable, Sendable {
        var schemaVersion: Int
        var articles: [String: ArticleTranslationBucket]
    }

    private actor TranslationDiskPersistenceActor {
        private let fileURL: URL
        private let debounceDuration: Duration
        private var pendingBuckets: [String: ArticleTranslationBucket]?
        private var latestScheduledGeneration: UInt64 = 0
        private var writtenGeneration: UInt64 = 0
        private var debounceTask: Task<Void, Never>?
        private(set) var writeCount: Int = 0
        private(set) var lastWriteWasOffMainThread: Bool = false

        init(fileURL: URL, debounceDuration: Duration) {
            self.fileURL = fileURL
            self.debounceDuration = debounceDuration
        }

        func scheduleWrite(_ buckets: [String: ArticleTranslationBucket], generation: UInt64) {
            guard generation > writtenGeneration, generation >= latestScheduledGeneration else { return }
            latestScheduledGeneration = generation
            pendingBuckets = buckets
            debounceTask?.cancel()
            let delay = debounceDuration
            debounceTask = Task {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self.writePendingNow()
            }
        }

        func flushNow(_ latestBuckets: [String: ArticleTranslationBucket]?, generation: UInt64) {
            if let latestBuckets, generation >= latestScheduledGeneration {
                latestScheduledGeneration = generation
                pendingBuckets = latestBuckets
            }
            debounceTask?.cancel()
            debounceTask = nil
            writePendingNow()
        }

        func discardAndDeleteFile(generation: UInt64) {
            latestScheduledGeneration = generation
            writtenGeneration = generation
            pendingBuckets = nil
            debounceTask?.cancel()
            debounceTask = nil
            try? FileManager.default.removeItem(at: fileURL)
        }

        func testingMetrics() -> (writes: Int, lastWriteOffMain: Bool) {
            (writeCount, lastWriteWasOffMainThread)
        }

        private func writePendingNow() {
            guard let buckets = pendingBuckets else { return }
            let targetGeneration = max(writtenGeneration, latestScheduledGeneration)
            pendingBuckets = nil
            lastWriteWasOffMainThread = (pthread_main_np() == 0)
            do {
                try FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let data = try JSONEncoder().encode(
                    DiskTranslationEnvelope(schemaVersion: 1, articles: buckets)
                )
                try data.write(to: fileURL, options: .atomic)
                writtenGeneration = targetGeneration
                writeCount += 1
            } catch {
                if pendingBuckets == nil {
                    pendingBuckets = buckets
                }
                LiveTranslationCache.logger.error(
                    "Failed to save LiveTranslationCache disk cache: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    private struct PendingTranslationRequest: Equatable, Sendable {
        let blocks: [ContentBlock]
        let articleTitle: String
        let priorityLocatorID: String?
        let sourceLanguage: ArticleLanguageCode?
        let userInitiatedRetry: Bool
        let recheckingAdmission: Bool
    }
    private struct ViewportExecutionPlan {
        let anchorIndex: Int
        let viewportPlan: TranslationViewportPlan
        let untranslatedBlocks: [ContentBlock]
        let hasMissingParagraphs: Bool
        let trimmedTitle: String
        let titleLocatorID: String
        let needsTitleTranslation: Bool
    }

    struct EdgeBlockInputDTO: Encodable, Equatable, Sendable {
        let locator_id: String
        let text: String
    }

    private struct EdgeTranslationRequestDTO: Encodable, Sendable {
        let target_lang: String
        let article_id: String
        let article_title: String
        let article_context: String
        let blocks: [EdgeBlockInputDTO]
    }

    private struct EdgeBlockTranslationDTO: Decodable, Sendable {
        let locator_id: String
        let translated_text: String?
    }

    private struct EdgeTranslationResponseDTO: Decodable, Sendable {
        let blocks: [EdgeBlockTranslationDTO]
    }

    private struct EdgeStreamEventDTO: Decodable, Sendable {
        let type: String?
        let locator_id: String?
        let translated_text: String?
    }

    private struct BatchStreamConfig: Sendable {
        let streamURL: URL
        let fallbackURL: URL
        let bearerToken: String?
        let articleID: String
        let articleTitle: String
        let articleContext: String
        let targetLanguage: SupportedLanguage
        let flightKey: String
        let workerToken: UUID
        let cycleToken: UUID
        let transport: any NetworkTransport
        let firstBlockStallTimeout: Duration
        let now: @Sendable () -> Date
    }

    private struct BatchStreamResult: Sendable {
        let batchIndex: Int
        let failed: Bool
        let didModify: Bool
        let rateLimitRetryAfter: TimeInterval?
    }

    @ObservationIgnored public private(set) var translations: [String: String]
    @ObservationIgnored public private(set) var streamingTranslations: [String: String] = [:]
    public private(set) var inFlightArticleKeys: Set<String> = []
    private var failuresByFlightKey: [String: ReaderTranslationFailure] = [:]
    @ObservationIgnored private var slotsByKey: [String: BlockTranslationSlot] = [:]
    @ObservationIgnored private var activeRequestByFlightKey: [String: PendingTranslationRequest] = [:]
    @ObservationIgnored private var pendingRequestByFlightKey: [String: PendingTranslationRequest] = [:]
    @ObservationIgnored private var activeTasksByFlightKey: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeTaskTokensByFlightKey: [String: UUID] = [:]
    @ObservationIgnored private var activeCycleByFlightKey: [String: ActiveCycleState] = [:]
    @ObservationIgnored private var streamingKeysByFlightKey: [String: Set<String>] = [:]
    @ObservationIgnored private var articleBuckets: [String: ArticleTranslationBucket] = [:]
    @ObservationIgnored private var articleIDAliases: [String: String] = [:]
    @ObservationIgnored private var titleLocatorAliases: [String: String] = [:]
    @ObservationIgnored private var hasDirtyPersistence: Bool = false
    @ObservationIgnored private var persistenceGeneration: UInt64 = 0
    @ObservationIgnored private let cacheFileURL: URL
    @ObservationIgnored private let persistenceActor: TranslationDiskPersistenceActor
    @ObservationIgnored private let networkTransport: any NetworkTransport
    @ObservationIgnored private let firstBlockStallTimeout: Duration
    @ObservationIgnored private let quotaNow: @Sendable () -> Date
    // Both reader endpoints share the Edge translation burst limit, across articles and languages.
    @ObservationIgnored private var nextTranslationAttempt: ContinuousClock.Instant?
    @ObservationIgnored private var translationBurstRetryAt: Date?

    private static var defaultCacheFileURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("ReaderPod", isDirectory: true).appendingPathComponent("translations_v1.json", isDirectory: false)
    }

    private static func scrubPoisonedLegacyLocators(
        in buckets: [String: ArticleTranslationBucket]
    ) -> (buckets: [String: ArticleTranslationBucket], didModify: Bool) {
        var didModify = false
        var cleaned: [String: ArticleTranslationBucket] = [:]
        for (articleKey, var bucket) in buckets {
            let beforeCount = bucket.blocks.count
            bucket.blocks = bucket.blocks.filter { !$0.key.hasSuffix("::blk_0001_summary") }
            if bucket.blocks.count != beforeCount {
                didModify = true
            }
            if !bucket.blocks.isEmpty {
                cleaned[articleKey] = bucket
            }
        }
        return (cleaned, didModify)
    }

    public convenience init(
        cacheFileURL: URL? = nil,
        persistenceDebounce: Duration = LiveTranslationCache.defaultPersistenceDebounce,
        migrateLegacyUserDefaults: Bool = true
    ) {
        self.init(
            cacheFileURL: cacheFileURL,
            persistenceDebounce: persistenceDebounce,
            migrateLegacyUserDefaults: migrateLegacyUserDefaults,
            networkTransport: DefaultNetworkTransport(),
            firstBlockStallTimeout: Self.defaultFirstBlockStallTimeout
        )
    }

    init(
        cacheFileURL: URL? = nil,
        persistenceDebounce: Duration = LiveTranslationCache.defaultPersistenceDebounce,
        migrateLegacyUserDefaults: Bool = true,
        networkTransport: any NetworkTransport,
        firstBlockStallTimeout: Duration = LiveTranslationCache.defaultFirstBlockStallTimeout,
        quotaNow: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.quotaNow = quotaNow
        let fileURL = cacheFileURL ?? Self.defaultCacheFileURL
        self.cacheFileURL = fileURL
        self.networkTransport = networkTransport
        self.firstBlockStallTimeout = firstBlockStallTimeout
        self.persistenceActor = TranslationDiskPersistenceActor(
            fileURL: fileURL,
            debounceDuration: persistenceDebounce
        )
        if let data = try? Data(contentsOf: fileURL),
           let envelope = try? JSONDecoder().decode(DiskTranslationEnvelope.self, from: data) {
            let scrubbed = Self.scrubPoisonedLegacyLocators(in: Self.pruneBuckets(envelope.articles))
            self.articleBuckets = scrubbed.buckets
            self.translations = Self.flattenBuckets(scrubbed.buckets)
            if scrubbed.didModify {
                scheduleDebouncedPersistence()
            }
        } else if migrateLegacyUserDefaults,
                  let saved = UserDefaults.standard.dictionary(forKey: Self.legacyStorageKey) as? [String: String],
                  !saved.isEmpty {
            let cleanSaved = saved.filter { !$0.key.hasSuffix("::blk_0001_summary") }
            let migrated: [String: ArticleTranslationBucket] = [
                "legacy": ArticleTranslationBucket(lastAccessedAt: Date(), blocks: cleanSaved)
            ]
            self.articleBuckets = migrated
            self.translations = cleanSaved
            scheduleDebouncedPersistence()
            UserDefaults.standard.removeObject(forKey: Self.legacyStorageKey)
        } else {
            self.articleBuckets = [:]
            self.translations = [:]
        }
    }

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

    private func scheduleDebouncedPersistence() {
        hasDirtyPersistence = true
        persistenceGeneration &+= 1
        let generation = persistenceGeneration
        let snapshot = articleBuckets
        let actor = persistenceActor
        Task {
            await actor.scheduleWrite(snapshot, generation: generation)
        }
    }

    /// Immediately flushes any pending debounced translation cache writes off-MainActor.
    /// Called on stream completion and safe to call when transitioning to app background.
    public func flushPendingPersistence() async {
        let latest: [String: ArticleTranslationBucket]?
        let generation: UInt64
        if hasDirtyPersistence {
            hasDirtyPersistence = false
            persistenceGeneration &+= 1
            generation = persistenceGeneration
            latest = articleBuckets
        } else {
            generation = persistenceGeneration
            latest = nil
        }
        await persistenceActor.flushNow(latest, generation: generation)
    }

    /// Non-blocking fire-and-forget wrapper for synchronous lifecycle callbacks (e.g. scene backgrounding).
    public func scheduleFlushPendingPersistence() {
        Task { @MainActor [weak self] in
            await self?.flushPendingPersistence()
        }
    }

    func persistedWriteMetricsForTesting() async -> (writes: Int, lastWriteOffMain: Bool) {
        await persistenceActor.testingMetrics()
    }

    public static func isTranslatableBlock(_ block: ContentBlock) -> Bool {
        block.blockType != "code"
            && block.blockType != "table"
            && block.blockType != "formula"
            && block.blockType != "divider"
            && block.blockType != "image"
            && block.blockType != "video"
            && block.blockType != "cover"
            && !block.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func cacheKey(locatorID: String, targetLanguage: SupportedLanguage) -> String { "\(targetLanguage.rawValue)::\(locatorID)" }
    public func titleLocatorID(for articleID: String, originalTitle: String? = nil) -> String {
        TranslationViewportPlanner.titleCacheLocatorID(articleID: articleID, originalTitle: originalTitle)
    }

    /// Returns the isolated per-locator observable slot for `(locatorID, targetLanguage)`.
    /// Reading `slot.text` inside a SwiftUI view subscribes ONLY to mutations of this specific locator.
    public func slot(forKey key: String) -> BlockTranslationSlot {
        if let existing = slotsByKey[key] {
            return existing
        }
        let committed = translations[key]
        let streaming = streamingTranslations[key]
        let created = BlockTranslationSlot(
            text: committed ?? streaming,
            committedText: committed,
            isStreaming: committed == nil && streaming != nil
        )
        slotsByKey[key] = created
        return created
    }

    public func slot(locatorID: String, targetLanguage: SupportedLanguage) -> BlockTranslationSlot {
        slot(forKey: cacheKey(locatorID: locatorID, targetLanguage: targetLanguage))
    }

    private func syncSlot(forKey key: String) {
        guard let existing = slotsByKey[key] else { return }
        let committed = translations[key]
        let streaming = streamingTranslations[key]
        let nextText = committed ?? streaming
        let nextStreaming = (committed == nil && streaming != nil)
        if existing.committedText != committed {
            existing.committedText = committed
        }
        if existing.text != nextText {
            existing.text = nextText
        }
        if existing.isStreaming != nextStreaming {
            existing.isStreaming = nextStreaming
        }
    }

    public func canonicalArticleID(for articleID: String) -> String {
        guard !articleID.isEmpty else { return articleID }
        var current = articleID
        var visited: Set<String> = [current]
        while let next = articleIDAliases[current], !next.isEmpty, visited.insert(next).inserted {
            current = next
            if visited.count >= 16 { break }
        }
        return current
    }

    private func resolvedFlightKey(for flightKey: String) -> String {
        guard let separatorRange = flightKey.range(of: "::") else { return flightKey }
        let langPrefix = String(flightKey[..<separatorRange.lowerBound])
        let rawArticleID = String(flightKey[separatorRange.upperBound...])
        let canonical = canonicalArticleID(for: rawArticleID)
        return canonical == rawArticleID ? flightKey : "\(langPrefix)::\(canonical)"
    }

    private func resolvedTitleLocatorAlias(for locatorID: String) -> String? {
        guard var current = titleLocatorAliases[locatorID], !current.isEmpty else { return nil }
        var visited: Set<String> = [locatorID, current]
        while let next = titleLocatorAliases[current], !next.isEmpty, visited.insert(next).inserted {
            current = next
            if visited.count >= 16 { break }
        }
        return current == locatorID ? nil : current
    }

    /// Seamlessly migrates in-flight workers, cached buckets, streaming deltas, and title cache
    /// entries when a provisional local article ID is reconciled to its canonical server article ID
    /// (e.g. X share-import background save completion or cloud sync) — zero SSE cancellation.
    public func rekeyArticleTranslation(
        fromArticleID oldArticleID: String,
        toArticleID newArticleID: String,
        oldTitle: String? = nil,
        newTitle: String? = nil
    ) {
        let canonicalOld = canonicalArticleID(for: oldArticleID)
        let canonicalNew = canonicalArticleID(for: newArticleID)
        guard !oldArticleID.isEmpty, !newArticleID.isEmpty, canonicalOld != canonicalNew else { return }

        articleIDAliases[oldArticleID] = canonicalNew
        articleIDAliases[canonicalOld] = canonicalNew

        var didMutateBuckets = false
        for language in SupportedLanguage.allCases {
            let oldKeys = Array(Set(["\(language.rawValue)::\(oldArticleID)", "\(language.rawValue)::\(canonicalOld)"]))
            let newFlightKey = "\(language.rawValue)::\(canonicalNew)"
            let targetHadTaskBeforeRekey = activeTasksByFlightKey[newFlightKey] != nil

            for oldFlightKey in oldKeys where oldFlightKey != newFlightKey {
                let targetAlreadyHasTask = activeTasksByFlightKey[newFlightKey] != nil
                let movedInFlight = inFlightArticleKeys.remove(oldFlightKey) != nil
                if movedInFlight {
                    inFlightArticleKeys.insert(newFlightKey)
                    if !targetHadTaskBeforeRekey, failuresByFlightKey[newFlightKey]?.retainsQuotaOnCancellation() != true {
                        failuresByFlightKey.removeValue(forKey: newFlightKey)
                    }
                }
                if let incoming = failuresByFlightKey.removeValue(forKey: oldFlightKey) {
                    let existing = failuresByFlightKey[newFlightKey]
                    if incoming.retainsQuotaOnCancellation() || existing?.retainsQuotaOnCancellation() == true {
                        failuresByFlightKey[newFlightKey] = existing?.preferring(incoming) ?? incoming
                    } else if !inFlightArticleKeys.contains(newFlightKey) {
                        failuresByFlightKey[newFlightKey] = incoming
                    }
                }
                if let task = activeTasksByFlightKey.removeValue(forKey: oldFlightKey) {
                    if activeTasksByFlightKey[newFlightKey] == nil {
                        activeTasksByFlightKey[newFlightKey] = task
                    } else {
                        task.cancel()
                    }
                }
                if let token = activeTaskTokensByFlightKey.removeValue(forKey: oldFlightKey),
                   !targetAlreadyHasTask,
                   activeTaskTokensByFlightKey[newFlightKey] == nil {
                    activeTaskTokensByFlightKey[newFlightKey] = token
                }
                if let activeReq = activeRequestByFlightKey.removeValue(forKey: oldFlightKey),
                   !targetAlreadyHasTask,
                   activeRequestByFlightKey[newFlightKey] == nil {
                    activeRequestByFlightKey[newFlightKey] = activeReq
                }
                if let pendingReq = pendingRequestByFlightKey.removeValue(forKey: oldFlightKey),
                   !targetAlreadyHasTask,
                   pendingRequestByFlightKey[newFlightKey] == nil {
                    pendingRequestByFlightKey[newFlightKey] = pendingReq
                }
                if let cycle = activeCycleByFlightKey.removeValue(forKey: oldFlightKey) {
                    if !targetAlreadyHasTask && activeCycleByFlightKey[newFlightKey] == nil {
                        activeCycleByFlightKey[newFlightKey] = cycle
                    } else {
                        cycle.cycleTask?.cancel()
                    }
                }
                if targetAlreadyHasTask {
                    // Clear ONLY the raw oldFlightKey's streaming entries directly (without
                    // resolvedFlightKey indirection) so the surviving target stream stays intact
                    // and cancelled old deltas never leak.
                    if let staleKeys = streamingKeysByFlightKey.removeValue(forKey: oldFlightKey), !staleKeys.isEmpty {
                        let survivingKeys = streamingKeysByFlightKey[newFlightKey] ?? []
                        for key in staleKeys where !survivingKeys.contains(key) {
                            streamingTranslations.removeValue(forKey: key)
                            syncSlot(forKey: key)
                        }
                    }
                } else if let streamingKeys = streamingKeysByFlightKey.removeValue(forKey: oldFlightKey), !streamingKeys.isEmpty {
                    streamingKeysByFlightKey[newFlightKey, default: []].formUnion(streamingKeys)
                }
                if let oldBucket = articleBuckets.removeValue(forKey: oldFlightKey) {
                    var mergedBucket = articleBuckets[newFlightKey] ?? ArticleTranslationBucket(
                        lastAccessedAt: oldBucket.lastAccessedAt,
                        blocks: [:]
                    )
                    for (k, v) in oldBucket.blocks where mergedBucket.blocks[k] == nil {
                        mergedBucket.blocks[k] = v
                    }
                    mergedBucket.lastAccessedAt = max(mergedBucket.lastAccessedAt, oldBucket.lastAccessedAt)
                    articleBuckets[newFlightKey] = mergedBucket
                    didMutateBuckets = true
                }
            }

            // Migrate and alias title cache slots ONLY for matching title text across reconciled IDs
            // so a provisional/slug title's translation can never poison a changed canonical title's slot.
            var titlePairs: [(old: String, new: String)] = []
            let trimmedOldTitle = oldTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedNewTitle = newTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedOldTitle = (trimmedOldTitle?.isEmpty == false) ? trimmedOldTitle : nil
            let normalizedNewTitle = (trimmedNewTitle?.isEmpty == false) ? trimmedNewTitle : nil
            for sourceID in Set([oldArticleID, canonicalOld]) {
                if let normalizedOldTitle {
                    titlePairs.append((
                        old: titleLocatorID(for: sourceID, originalTitle: normalizedOldTitle),
                        new: titleLocatorID(for: canonicalNew, originalTitle: normalizedOldTitle)
                    ))
                }
                titlePairs.append((
                    old: titleLocatorID(for: sourceID, originalTitle: nil),
                    new: titleLocatorID(for: canonicalNew, originalTitle: nil)
                ))
                if let normalizedNewTitle, normalizedNewTitle != normalizedOldTitle {
                    titlePairs.append((
                        old: titleLocatorID(for: sourceID, originalTitle: normalizedNewTitle),
                        new: titleLocatorID(for: canonicalNew, originalTitle: normalizedNewTitle)
                    ))
                }
            }
            for pair in titlePairs where pair.old != pair.new {
                titleLocatorAliases[pair.old] = pair.new
                let oldKey = cacheKey(locatorID: pair.old, targetLanguage: language)
                let newKey = cacheKey(locatorID: pair.new, targetLanguage: language)
                if let committed = translations[oldKey], translations[newKey] == nil {
                    translations[newKey] = committed
                    var bucket = articleBuckets[newFlightKey] ?? ArticleTranslationBucket(lastAccessedAt: Date(), blocks: [:])
                    bucket.blocks[newKey] = committed
                    bucket.lastAccessedAt = Date()
                    articleBuckets[newFlightKey] = bucket
                    syncSlot(forKey: newKey)
                    didMutateBuckets = true
                }
                if !targetHadTaskBeforeRekey,
                   let streaming = streamingTranslations[oldKey],
                   translations[newKey] == nil,
                   streamingTranslations[newKey] == nil {
                    streamingTranslations[newKey] = streaming
                    streamingKeysByFlightKey[newFlightKey, default: []].insert(newKey)
                    syncSlot(forKey: newKey)
                }
            }
        }
        if didMutateBuckets {
            scheduleDebouncedPersistence()
        }
    }

    public func translatedTitle(
        for articleID: String,
        originalTitle: String? = nil,
        targetLanguage: SupportedLanguage
    ) -> String? {
        let canonical = canonicalArticleID(for: articleID)
        let key = cacheKey(locatorID: titleLocatorID(for: canonical, originalTitle: originalTitle), targetLanguage: targetLanguage)
        let canonicalSlot = slot(forKey: key)
        if let text = canonicalSlot.text {
            return text
        }
        if canonical != articleID {
            let legacyKey = cacheKey(locatorID: titleLocatorID(for: articleID, originalTitle: originalTitle), targetLanguage: targetLanguage)
            return slot(forKey: legacyKey).text
        }
        return nil
    }

    public func translatedText(for block: ContentBlock, targetLanguage: SupportedLanguage) -> String? {
        if block.blockType == "code" || block.blockType == "table" || block.blockType == "formula" || block.blockType == "divider" { return nil }
        let key = cacheKey(locatorID: block.locatorID, targetLanguage: targetLanguage)
        return slot(forKey: key).text
    }

    /// Returns only finalized, committed translations (never partial streaming deltas),
    /// suitable for TTS playback and persisted lookups.
    public func committedTranslatedText(for block: ContentBlock, targetLanguage: SupportedLanguage) -> String? {
        if block.blockType == "code" || block.blockType == "table" || block.blockType == "formula" || block.blockType == "divider" { return nil }
        return slot(forKey: cacheKey(locatorID: block.locatorID, targetLanguage: targetLanguage)).committedText
    }

    public func isStreaming(block: ContentBlock, targetLanguage: SupportedLanguage) -> Bool {
        let key = cacheKey(locatorID: block.locatorID, targetLanguage: targetLanguage)
        return slot(forKey: key).isStreaming
    }

    public func viewportDescriptors(
        for blocks: [ContentBlock],
        targetLanguage: SupportedLanguage
    ) -> [TranslationViewportBlockDescriptor] {
        blocks.map { block in
            let isTranslatable = Self.isTranslatableBlock(block)
            let committed = translations[cacheKey(locatorID: block.locatorID, targetLanguage: targetLanguage)]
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
        let canonical = canonicalArticleID(for: articleID)
        return inFlightArticleKeys.contains("\(targetLanguage.rawValue)::\(canonical)")
    }

    public func hasFailed(articleID: String, targetLanguage: SupportedLanguage) -> Bool {
        failure(articleID: articleID, targetLanguage: targetLanguage) != nil
    }

    func failure(articleID: String, targetLanguage: SupportedLanguage) -> ReaderTranslationFailure? {
        let canonical = canonicalArticleID(for: articleID)
        return failuresByFlightKey["\(targetLanguage.rawValue)::\(canonical)"]
    }

    private func clearStreamingKeys(for flightKey: String) {
        let effectiveFlightKey = resolvedFlightKey(for: flightKey)
        guard let keys = streamingKeysByFlightKey.removeValue(forKey: effectiveFlightKey), !keys.isEmpty else { return }
        for key in keys {
            streamingTranslations.removeValue(forKey: key)
            syncSlot(forKey: key)
        }
    }

    private static func targetLanguage(fromFlightKey flightKey: String) -> SupportedLanguage? {
        guard let separatorRange = flightKey.range(of: "::") else { return nil }
        return SupportedLanguage(rawValue: String(flightKey[..<separatorRange.lowerBound]))
    }

    /// Commits already-received buffered translations during cancellation/teardown so ahead-of-frontier
    /// batches that completed before exit are preserved locally and persisted to disk.
    private func commitPersistedPairsOnTeardown(
        _ pairs: [(String, String)],
        targetLanguage: SupportedLanguage,
        flightKey: String
    ) -> Bool {
        guard !pairs.isEmpty else { return false }
        let effectiveFlightKey = resolvedFlightKey(for: flightKey)
        var bucket = articleBuckets[effectiveFlightKey] ?? ArticleTranslationBucket(lastAccessedAt: Date(), blocks: [:])
        var didAdd = false
        var touchedKeys: [String] = []
        touchedKeys.reserveCapacity(pairs.count)
        for (locatorID, rawText) in pairs {
            var targetLocators = [locatorID]
            if let aliasedLocator = resolvedTitleLocatorAlias(for: locatorID) {
                targetLocators.append(aliasedLocator)
            }
            for effectiveLocator in targetLocators {
                let key = cacheKey(locatorID: effectiveLocator, targetLanguage: targetLanguage)
                let hadStreaming = streamingTranslations.removeValue(forKey: key) != nil
                if hadStreaming {
                    streamingKeysByFlightKey[effectiveFlightKey]?.remove(key)
                }
                if translations[key] != rawText {
                    translations[key] = rawText
                    didAdd = true
                    touchedKeys.append(key)
                } else if hadStreaming {
                    touchedKeys.append(key)
                }
                bucket.blocks[key] = rawText
            }
        }
        bucket.lastAccessedAt = Date()
        articleBuckets[effectiveFlightKey] = bucket
        for key in touchedKeys {
            syncSlot(forKey: key)
        }
        if didAdd {
            hasDirtyPersistence = true
        }
        return didAdd
    }

    /// Immediately cancels any in-flight or queued translation work for this article so turning off
    /// translation halts network batches and clears spinners on Frame 0, while preserving and flushing
    /// every already-translated block (including buffered ahead-of-frontier batches) to local disk.
    public func cancelArticleTranslation(articleID: String, targetLanguage: SupportedLanguage? = nil) {
        let canonical = canonicalArticleID(for: articleID)
        let matchingKeys: [String]
        if let targetLanguage {
            matchingKeys = Array(Set([
                "\(targetLanguage.rawValue)::\(canonical)",
                "\(targetLanguage.rawValue)::\(articleID)"
            ]))
        } else {
            let suffixes = Set(["::\(canonical)", "::\(articleID)"])
            let allKeys = Set(activeTasksByFlightKey.keys)
                .union(activeCycleByFlightKey.keys)
                .union(pendingRequestByFlightKey.keys)
                .union(inFlightArticleKeys)
                .union(failuresByFlightKey.keys)
                .union(streamingKeysByFlightKey.keys)
            matchingKeys = allKeys.filter { key in suffixes.contains(where: { key.hasSuffix($0) }) }
        }
        cancelTranslationRequests(for: matchingKeys, endingSession: targetLanguage == nil)
    }

    private func cancelTranslationRequests(for matchingKeys: [String], endingSession: Bool) {
        var didCommitBuffered = false
        for key in matchingKeys {
            if let cycle = activeCycleByFlightKey.removeValue(forKey: key) {
                if let resolvedLanguage = Self.targetLanguage(fromFlightKey: key) {
                    let bufferedPairs = cycle.revealBuffer.drainAllBufferedTranslations()
                    if !bufferedPairs.isEmpty,
                       commitPersistedPairsOnTeardown(
                           bufferedPairs.map { ($0.locatorID, $0.text) },
                           targetLanguage: resolvedLanguage,
                           flightKey: key
                       ) {
                        didCommitBuffered = true
                    }
                }
                cycle.cycleTask?.cancel()
            }
            activeTasksByFlightKey.removeValue(forKey: key)?.cancel()
            activeTaskTokensByFlightKey.removeValue(forKey: key)
            activeRequestByFlightKey.removeValue(forKey: key)
            pendingRequestByFlightKey.removeValue(forKey: key)
            if inFlightArticleKeys.contains(key) {
                inFlightArticleKeys.remove(key)
            }
            if failuresByFlightKey[key]?.retainsQuotaOnCancellation(endingSession: endingSession, now: quotaNow()) != true {
                failuresByFlightKey.removeValue(forKey: key)
            }
            clearStreamingKeys(for: key)
        }
        if didCommitBuffered || hasDirtyPersistence {
            pruneBucketsIfNeeded()
            scheduleFlushPendingPersistence()
        }
    }

    /// Completing sign-in can leave the same active Clerk session in place.
    /// Only permit a manual recheck of translations blocked on authentication.
    func releaseTranslationSignInDenials() {
        for (key, failure) in failuresByFlightKey {
            guard case .signInRequired = failure else { continue }
            cancelTranslationRequests(for: [key], endingSession: false)
            failuresByFlightKey[key] = .signInCompleted
        }
    }

    /// A verified upgrade can change access or the article count limit. Keep
    /// the reader paused until a manual request obtains the new server decision.
    func releaseTranslationDenialsAfterUpgrade(from previous: SubscriptionTier, to current: SubscriptionTier) {
        guard current > previous else { return }
        for (key, failure) in failuresByFlightKey {
            guard case .admission(let quota, _) = failure else { continue }
            switch quota {
            case .tierRequired(let required, let tier, _, _):
                guard previous < required, current >= required,
                      tier == nil || tier?.paidTierEquivalent == previous else { continue }
            case .quotaExceeded(let tier, _, _, _, "TRANSLATION_LIMIT_EXCEEDED", _):
                guard tier?.paidTierEquivalent == previous else { continue }
            default:
                continue
            }
            cancelTranslationRequests(for: [key], endingSession: false)
            failuresByFlightKey[key] = .planChanged
        }
    }

    func clearAccountTranslationRequests() {
        nextTranslationAttempt = nil
        translationBurstRetryAt = nil
        for cycle in activeCycleByFlightKey.values {
            cycle.cycleTask?.cancel()
        }
        activeCycleByFlightKey = [:]
        for task in activeTasksByFlightKey.values {
            task.cancel()
        }
        activeTasksByFlightKey = [:]
        activeTaskTokensByFlightKey = [:]
        activeRequestByFlightKey = [:]
        pendingRequestByFlightKey = [:]
        streamingKeysByFlightKey = [:]
        let discardedStreamingKeys = Array(streamingTranslations.keys)
        streamingTranslations = [:]
        for key in discardedStreamingKeys { syncSlot(forKey: key) }
        if !inFlightArticleKeys.isEmpty { inFlightArticleKeys = [] }
        if !failuresByFlightKey.isEmpty { failuresByFlightKey = [:] }
    }

    public func clearAll() {
        clearAccountTranslationRequests()
        translations = [:]
        articleBuckets = [:]
        articleIDAliases = [:]
        titleLocatorAliases = [:]
        hasDirtyPersistence = false
        persistenceGeneration &+= 1
        let clearGeneration = persistenceGeneration
        for existingSlot in slotsByKey.values {
            if existingSlot.committedText != nil { existingSlot.committedText = nil }
            if existingSlot.text != nil { existingSlot.text = nil }
            if existingSlot.isStreaming { existingSlot.isStreaming = false }
        }
        slotsByKey = [:]
        try? FileManager.default.removeItem(at: cacheFileURL)
        let actor = persistenceActor
        Task {
            await actor.discardAndDeleteFile(generation: clearGeneration)
        }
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
        let descriptors = viewportDescriptors(for: blocks, targetLanguage: targetLanguage)
        // Only an explicit tap on the banner can move beyond a translated window.
        // If the visible anchor still points at the end, retry the first earlier gap.
        var windowStart = anchorIdx
        if request.userInitiatedRetry {
            windowStart = descriptors[anchorIdx...].firstIndex(where: { !$0.isTranslated })
                ?? descriptors[..<anchorIdx].firstIndex(where: { !$0.isTranslated })
                ?? anchorIdx
        }
        let viewportPlan = TranslationViewportPlanner.plan(blocks: descriptors, anchorIndex: windowStart)
        let targetLocatorSet = Set(viewportPlan.locatorIDsToTranslate)
        let untranslatedBlocks = blocks[windowStart...].filter { targetLocatorSet.contains($0.locatorID) }
        let trimmedTitle = request.articleTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleLocator = titleLocatorID(for: articleID, originalTitle: trimmedTitle)
        let titleKey = cacheKey(locatorID: titleLocator, targetLanguage: targetLanguage)
        let needsTitleTranslation = !trimmedTitle.isEmpty
            && translations[titleKey] == nil
            && ArticleTranslationHelper.translatedTitle(trimmedTitle, targetLanguage: targetLanguage) == trimmedTitle
        return ViewportExecutionPlan(
            anchorIndex: windowStart,
            viewportPlan: viewportPlan,
            untranslatedBlocks: Array(untranslatedBlocks),
            hasMissingParagraphs: !targetLocatorSet.isEmpty || descriptors.contains { !$0.isTranslated },
            trimmedTitle: trimmedTitle,
            titleLocatorID: titleLocator,
            needsTitleTranslation: needsTitleTranslation
        )
    }

    public func requestArticleTranslation(
        articleID: String,
        blocks: [ContentBlock],
        targetLanguage: SupportedLanguage,
        articleTitle: String = "",
        priorityLocatorID: String? = nil,
        sourceLanguage: ArticleLanguageCode? = nil,
        userInitiatedRetry: Bool = false
    ) async {
        let detectedSource = sourceLanguage
            ?? LanguagePreferences.detectArticleLanguage(title: articleTitle, blocks: blocks)
        guard LanguagePreferences.needsTranslation(from: detectedSource, to: targetLanguage) else {
            return
        }

        guard !blocks.isEmpty else { return }

        let canonicalArticle = canonicalArticleID(for: articleID)
        let flightKey = "\(targetLanguage.rawValue)::\(canonicalArticle)"
        let failure = failuresByFlightKey[flightKey]
        if let failure, !failure.allowsRequest(userInitiated: userInitiatedRetry, now: quotaNow()) { return }

        let request = PendingTranslationRequest(
            blocks: blocks,
            articleTitle: articleTitle,
            priorityLocatorID: priorityLocatorID,
            sourceLanguage: detectedSource,
            userInitiatedRetry: userInitiatedRetry,
            recheckingAdmission: failure?.isAdmissionFailure == true
        )

        // If a worker is already running for this (article, language), save the full fresh request
        // (updated blocks, title, and anchor — even when priorityLocatorID is nil) so newly extracted
        // blocks or scroll updates are never dropped or replayed with stale placeholder blocks.
        if let existingTask = activeTasksByFlightKey[flightKey] {
            if request.recheckingAdmission || pendingRequestByFlightKey[flightKey] != nil
                || activeRequestByFlightKey[flightKey] != request {
                pendingRequestByFlightKey[flightKey] = request
                maybePreemptActiveCycleForScrollPivot(
                    flightKey: flightKey,
                    articleID: canonicalArticle,
                    request: request,
                    targetLanguage: targetLanguage
                )
            }
            await existingTask.value
            return
        }

        guard !Task.isCancelled else { return }
        let initialPlan = buildExecutionPlan(articleID: canonicalArticle, request: request, targetLanguage: targetLanguage)
        guard !Task.isCancelled else { return }
        guard !initialPlan.untranslatedBlocks.isEmpty || initialPlan.needsTitleTranslation else {
            if !initialPlan.hasMissingParagraphs { failuresByFlightKey.removeValue(forKey: flightKey) }
            return
        }

        failuresByFlightKey.removeValue(forKey: flightKey)
        if !inFlightArticleKeys.contains(flightKey) {
            inFlightArticleKeys.insert(flightKey)
        }

        // Own the worker task inside LiveTranslationCache so transient SwiftUI .task cancellations
        // (e.g. bookmarking a preview item) never strand queued viewport updates, while explicit
        // user cancellation (`cancelArticleTranslation`) terminates it immediately.
        let workerToken = UUID()
        let workerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                let effectiveFlightKey = self.resolvedFlightKey(for: flightKey)
                if self.activeTaskTokensByFlightKey[effectiveFlightKey] == workerToken {
                    self.activeCycleByFlightKey.removeValue(forKey: effectiveFlightKey)?.cycleTask?.cancel()
                    self.inFlightArticleKeys.remove(effectiveFlightKey)
                    self.activeRequestByFlightKey.removeValue(forKey: effectiveFlightKey)
                    self.activeTasksByFlightKey.removeValue(forKey: effectiveFlightKey)
                    self.activeTaskTokensByFlightKey.removeValue(forKey: effectiveFlightKey)
                    self.clearStreamingKeys(for: effectiveFlightKey)
                }
            }

            var currentRequest: PendingTranslationRequest? = request.userInitiatedRetry ? request : self.pendingRequestByFlightKey.removeValue(
                forKey: self.resolvedFlightKey(for: flightKey)
            ) ?? request
            while let activeReq = currentRequest {
                let effectiveFlightKey = self.resolvedFlightKey(for: flightKey)
                let effectiveArticleID = self.canonicalArticleID(for: canonicalArticle)
                if Task.isCancelled || self.activeTaskTokensByFlightKey[effectiveFlightKey] != workerToken { break }
                self.activeRequestByFlightKey[effectiveFlightKey] = activeReq
                await self.executeSingleViewportCycle(
                    flightKey: effectiveFlightKey,
                    articleID: effectiveArticleID,
                    request: activeReq,
                    targetLanguage: targetLanguage,
                    workerToken: workerToken
                )
                let postCycleFlightKey = self.resolvedFlightKey(for: flightKey)
                if Task.isCancelled || self.activeTaskTokensByFlightKey[postCycleFlightKey] != workerToken { break }
                currentRequest = self.pendingRequestByFlightKey.removeValue(forKey: postCycleFlightKey)
                if let refusal = self.failuresByFlightKey[postCycleFlightKey], refusal.isAdmissionFailure {
                    // A tap on the visible refusal can arrive before the other admitted batch finishes.
                    // Never replay a scroll request or bypass a stronger refusal from that last batch.
                    guard currentRequest?.userInitiatedRetry == true, currentRequest?.recheckingAdmission == true,
                          refusal.allowsRequest(userInitiated: true, now: self.quotaNow()) else { break }
                    self.failuresByFlightKey.removeValue(forKey: postCycleFlightKey)
                }
            }

            let finalFlightKey = self.resolvedFlightKey(for: flightKey)
            guard !Task.isCancelled, self.activeTaskTokensByFlightKey[finalFlightKey] == workerToken else { return }
            if let settled = self.failuresByFlightKey[finalFlightKey], userInitiatedRetry || failure != settled {
                Self.logger.notice("Reader translation paused: \(settled.diagnosticReason, privacy: .public)")
            }
            if self.hasDirtyPersistence {
                self.pruneBucketsIfNeeded()
                await self.flushPendingPersistence()
            }
        }
        activeTaskTokensByFlightKey[flightKey] = workerToken
        activeRequestByFlightKey[flightKey] = request
        activeTasksByFlightKey[flightKey] = workerTask
        await workerTask.value
    }

    private func maybePreemptActiveCycleForScrollPivot(
        flightKey: String,
        articleID: String,
        request: PendingTranslationRequest,
        targetLanguage: SupportedLanguage
    ) {
        let effectiveFlightKey = resolvedFlightKey(for: flightKey)
        let effectiveArticleID = canonicalArticleID(for: articleID)
        guard let activeCycle = activeCycleByFlightKey[effectiveFlightKey],
              !activeCycle.isCancelledForPivot,
              activeCycle.failure?.isAdmissionFailure != true,
              !(activeRequestByFlightKey[effectiveFlightKey]?.recheckingAdmission == true && !activeCycle.didModifyAny),
              activeTaskTokensByFlightKey[effectiveFlightKey] == activeCycle.workerToken else {
            return
        }
        let newPlan = buildExecutionPlan(
            articleID: effectiveArticleID,
            request: request,
            targetLanguage: targetLanguage
        )
        guard newPlan.viewportPlan.hasVisibleUntranslated,
              let firstUntranslatedVisibleID = newPlan.viewportPlan.locatorIDsToTranslate.first else {
            return
        }
        if activeCycle.revealBuffer.frontierBatchLocatorIDs.contains(firstUntranslatedVisibleID) {
            // The user's top visible untranslated block is still inside the currently executing
            // frontier batch — let the in-flight stream finish cleanly without thrashing.
            return
        }

        // User scrolled away from a slow/stalled off-screen frontier batch onto brand-new
        // untranslated text:
        // 1. Flush any ahead-of-frontier buffered prefetch blocks at or below the new anchorIndex
        //    so already-translated prefetched blocks appear immediately with zero above-viewport CLS.
        let allowedLocators = Set(request.blocks[newPlan.anchorIndex...].map(\.locatorID))
        let reusablePairs = activeCycle.revealBuffer.drainBufferedTranslations(
            matchingAllowedLocators: allowedLocators
        )
        if !reusablePairs.isEmpty {
            let committed = commitBatchPairs(
                reusablePairs.map { ($0.locatorID, $0.text) },
                targetLanguage: targetLanguage,
                flightKey: effectiveFlightKey,
                workerToken: activeCycle.workerToken,
                schedulePersistence: true
            )
            if committed {
                activeCycle.didModifyAny = true
            }
        }

        // 2. Cancel ONLY this stale viewport cycle's HTTP tasks so the worker exits immediately
        //    and pivots straight into pendingRequestByFlightKey for the visible screen.
        activeCycle.isCancelledForPivot = true
        clearStreamingKeys(for: effectiveFlightKey)
        activeCycle.cycleTask?.cancel()
    }

    private func applyOrderedStreamingDelta(
        batchIndex: Int,
        locatorID: String,
        rawText: String,
        targetLanguage: SupportedLanguage,
        flightKey: String,
        workerToken: UUID,
        cycleToken: UUID
    ) {
        let effectiveFlightKey = resolvedFlightKey(for: flightKey)
        guard !Task.isCancelled,
              activeTaskTokensByFlightKey[effectiveFlightKey] == workerToken,
              let cycle = activeCycleByFlightKey[effectiveFlightKey],
              cycle.cycleToken == cycleToken,
              !cycle.isCancelledForPivot,
              cycle.revealBuffer.canEmitStreamingDelta(batchIndex: batchIndex, locatorID: locatorID) else {
            return
        }
        applyStreamingDelta(
            locatorID: locatorID,
            rawText: rawText,
            targetLanguage: targetLanguage,
            flightKey: effectiveFlightKey,
            workerToken: workerToken
        )
    }

    private func recordOrderedRevealedBlock(
        batchIndex: Int,
        locatorID: String,
        rawText: String,
        targetLanguage: SupportedLanguage,
        flightKey: String,
        workerToken: UUID,
        cycleToken: UUID
    ) -> Bool {
        let effectiveFlightKey = resolvedFlightKey(for: flightKey)
        guard !Task.isCancelled,
              activeTaskTokensByFlightKey[effectiveFlightKey] == workerToken,
              let cycle = activeCycleByFlightKey[effectiveFlightKey],
              cycle.cycleToken == cycleToken,
              !cycle.isCancelledForPivot else {
            return false
        }
        let readyPairs = cycle.revealBuffer.receiveBlock(
            batchIndex: batchIndex,
            locatorID: locatorID,
            text: rawText
        )
        guard !readyPairs.isEmpty else { return false }
        let committed = commitBatchPairs(
            readyPairs.map { ($0.locatorID, $0.text) },
            targetLanguage: targetLanguage,
            flightKey: effectiveFlightKey,
            workerToken: workerToken,
            schedulePersistence: true
        )
        if committed {
            cycle.didModifyAny = true
        }
        return committed
    }

    private func finishOrderedBatch(
        batchIndex: Int,
        targetLanguage: SupportedLanguage,
        flightKey: String,
        workerToken: UUID,
        cycleToken: UUID
    ) -> Bool {
        let effectiveFlightKey = resolvedFlightKey(for: flightKey)
        guard !Task.isCancelled,
              activeTaskTokensByFlightKey[effectiveFlightKey] == workerToken,
              let cycle = activeCycleByFlightKey[effectiveFlightKey],
              cycle.cycleToken == cycleToken,
              !cycle.isCancelledForPivot else {
            return false
        }
        let flushedPairs = cycle.revealBuffer.finishBatch(batchIndex: batchIndex)
        guard !flushedPairs.isEmpty else { return false }
        let committed = commitBatchPairs(
            flushedPairs.map { ($0.locatorID, $0.text) },
            targetLanguage: targetLanguage,
            flightKey: effectiveFlightKey,
            workerToken: workerToken,
            schedulePersistence: true
        )
        if committed {
            cycle.didModifyAny = true
        }
        return committed
    }

    private func pruneBucketsIfNeeded() {
        let pruned = Self.pruneBuckets(articleBuckets)
        if pruned.count != articleBuckets.count {
            let nextFlat = Self.flattenBuckets(pruned)
            let evictedKeys = Set(translations.keys).subtracting(nextFlat.keys)
            articleBuckets = pruned
            translations = nextFlat
            hasDirtyPersistence = true
            for evictedKey in evictedKeys {
                syncSlot(forKey: evictedKey)
            }
        }
    }

    private func applyStreamingDelta(
        locatorID: String,
        rawText: String,
        targetLanguage: SupportedLanguage,
        flightKey: String,
        workerToken: UUID
    ) {
        let effectiveFlightKey = resolvedFlightKey(for: flightKey)
        guard !Task.isCancelled, activeTaskTokensByFlightKey[effectiveFlightKey] == workerToken else { return }
        var targetLocators = [locatorID]
        if let aliased = resolvedTitleLocatorAlias(for: locatorID) {
            targetLocators.append(aliased)
        }
        for effectiveLocator in targetLocators {
            let key = cacheKey(locatorID: effectiveLocator, targetLanguage: targetLanguage)
            guard translations[key] == nil else { continue }
            guard streamingTranslations[key] != rawText else { continue }
            streamingTranslations[key] = rawText
            streamingKeysByFlightKey[effectiveFlightKey, default: []].insert(key)
            syncSlot(forKey: key)
        }
    }

    private func clearStreamingKeys(
        for locatorIDs: [String],
        targetLanguage: SupportedLanguage,
        flightKey: String,
        workerToken: UUID,
        cycleToken: UUID
    ) {
        let effectiveFlightKey = resolvedFlightKey(for: flightKey)
        guard activeTaskTokensByFlightKey[effectiveFlightKey] == workerToken,
              let cycle = activeCycleByFlightKey[effectiveFlightKey],
              cycle.cycleToken == cycleToken,
              !cycle.isCancelledForPivot else { return }
        guard !locatorIDs.isEmpty else { return }
        for locatorID in locatorIDs {
            var targetLocators = [locatorID]
            if let aliased = resolvedTitleLocatorAlias(for: locatorID) {
                targetLocators.append(aliased)
            }
            for effectiveLocator in targetLocators {
                let key = cacheKey(locatorID: effectiveLocator, targetLanguage: targetLanguage)
                let didRemove = streamingTranslations.removeValue(forKey: key) != nil
                streamingKeysByFlightKey[effectiveFlightKey]?.remove(key)
                if didRemove {
                    syncSlot(forKey: key)
                }
            }
        }
    }

    private func commitBatchPairs(
        _ pairs: [(String, String)],
        targetLanguage: SupportedLanguage,
        flightKey: String,
        workerToken: UUID,
        schedulePersistence: Bool
    ) -> Bool {
        let effectiveFlightKey = resolvedFlightKey(for: flightKey)
        guard !Task.isCancelled,
              activeTaskTokensByFlightKey[effectiveFlightKey] == workerToken,
              !pairs.isEmpty else {
            return false
        }
        var bucket = articleBuckets[effectiveFlightKey] ?? ArticleTranslationBucket(lastAccessedAt: Date(), blocks: [:])
        var didAdd = false
        var touchedKeys: [String] = []
        touchedKeys.reserveCapacity(pairs.count)
        for (locatorID, rawText) in pairs {
            var targetLocators = [locatorID]
            if let aliased = resolvedTitleLocatorAlias(for: locatorID) {
                targetLocators.append(aliased)
            }
            for effectiveLocator in targetLocators {
                let key = cacheKey(locatorID: effectiveLocator, targetLanguage: targetLanguage)
                let hadStreaming = streamingTranslations.removeValue(forKey: key) != nil
                if hadStreaming {
                    streamingKeysByFlightKey[effectiveFlightKey]?.remove(key)
                }
                if translations[key] != rawText {
                    translations[key] = rawText
                    didAdd = true
                    touchedKeys.append(key)
                } else if hadStreaming {
                    touchedKeys.append(key)
                }
                bucket.blocks[key] = rawText
            }
        }
        bucket.lastAccessedAt = Date()
        articleBuckets[effectiveFlightKey] = bucket
        for key in touchedKeys {
            syncSlot(forKey: key)
        }
        if didAdd && schedulePersistence {
            scheduleDebouncedPersistence()
        }
        return didAdd
    }

    func recordStreamingDeltaForTesting(
        locatorID: String,
        text: String,
        targetLanguage: SupportedLanguage,
        articleID: String = "test-article"
    ) {
        let flightKey = "\(targetLanguage.rawValue)::\(articleID)"
        let key = cacheKey(locatorID: locatorID, targetLanguage: targetLanguage)
        guard translations[key] == nil else { return }
        guard streamingTranslations[key] != text else { return }
        streamingTranslations[key] = text
        streamingKeysByFlightKey[flightKey, default: []].insert(key)
        syncSlot(forKey: key)
    }

    func commitTranslationForTesting(
        locatorID: String,
        text: String,
        targetLanguage: SupportedLanguage,
        articleID: String = "test-article"
    ) {
        let flightKey = "\(targetLanguage.rawValue)::\(articleID)"
        let key = cacheKey(locatorID: locatorID, targetLanguage: targetLanguage)
        streamingTranslations.removeValue(forKey: key)
        streamingKeysByFlightKey[flightKey]?.remove(key)
        let didChange = translations[key] != text
        translations[key] = text
        var bucket = articleBuckets[flightKey] ?? ArticleTranslationBucket(lastAccessedAt: Date(), blocks: [:])
        bucket.blocks[key] = text
        bucket.lastAccessedAt = Date()
        articleBuckets[flightKey] = bucket
        syncSlot(forKey: key)
        if didChange {
            scheduleDebouncedPersistence()
        }
    }

    static func makeTranslationBatches(
        untranslatedBlocks: [ContentBlock],
        needsTitleTranslation: Bool,
        titleLocatorID: String,
        trimmedTitle: String,
        anchorIndex: Int,
        batchBlockCap: Int = 4,
        batchCharCap: Int = 1000
    ) -> [[EdgeBlockInputDTO]] {
        let deferTitleToTrailing = needsTitleTranslation
            && anchorIndex > titleDeferralAnchorThreshold
            && !untranslatedBlocks.isEmpty
        let prependTitle = needsTitleTranslation && !deferTitleToTrailing

        var batches: [[EdgeBlockInputDTO]] = []
        var currentBatch: [EdgeBlockInputDTO] = []
        var currentChars = 0

        if prependTitle {
            currentBatch.append(EdgeBlockInputDTO(locator_id: titleLocatorID, text: trimmedTitle))
            currentChars += trimmedTitle.count
        }

        for block in untranslatedBlocks {
            let len = block.plainText.count
            let hasOnlyTitle = prependTitle && batches.isEmpty && currentBatch.count == 1
            if !hasOnlyTitle
                && !currentBatch.isEmpty
                && (currentBatch.count >= batchBlockCap || currentChars + len > batchCharCap) {
                batches.append(currentBatch)
                currentBatch = []
                currentChars = 0
            }
            currentBatch.append(EdgeBlockInputDTO(locator_id: block.locatorID, text: block.plainText))
            currentChars += len
        }

        if !currentBatch.isEmpty {
            batches.append(currentBatch)
        }
        if deferTitleToTrailing {
            batches.append([EdgeBlockInputDTO(locator_id: titleLocatorID, text: trimmedTitle)])
        }
        return batches
    }

    private func buildArticleContext(articleID: String, blocks: [ContentBlock]) -> String {
        _ = articleID
        // Derive article context deterministically from the ordered translatable blocks rather than
        // transient in-memory Markdown caches so initial batches, later scrolled batches, and cold
        // re-entry sessions always send an identical context fingerprint.
        var chunks: [String] = []
        var totalChars = 0
        for block in blocks where Self.isTranslatableBlock(block) {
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

    private nonisolated static func automaticPacingDelay(for failure: ReaderTranslationFailure, now: Date) -> TimeInterval? {
        guard case .admission(.rateLimited(let seconds, _, _), let retryAt) = failure else { return nil }
        let delay = seconds.map(TimeInterval.init) ?? retryAt?.timeIntervalSince(now) ?? 2
        // Leave long server pauses to the banner rather than retrying earlier than requested.
        return delay <= 15 ? max(delay, 1) : nil
    }

    private nonisolated func translateBatchJSONFallback(
        _ batch: [EdgeBlockInputDTO],
        config: BatchStreamConfig
    ) async throws -> (pairs: [(String, String)], failed: Bool, rateLimitRetryAfter: TimeInterval?) {
        if Task.isCancelled { return ([], false, nil) }
        var req = URLRequest(url: config.fallbackURL)
        req.httpMethod = "POST"
        req.timeoutInterval = Self.defaultJSONFallbackTimeoutInterval
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearerToken = config.bearerToken, !bearerToken.isEmpty {
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        let targetLangCode = config.targetLanguage.rawValue
        let fallbackPrefix = "[\(targetLangCode)] "
        let sourceTextByLocatorID = Dictionary(
            batch.map { ($0.locator_id, $0.text) },
            uniquingKeysWith: { first, _ in first }
        )
        let payload = EdgeTranslationRequestDTO(
            target_lang: targetLangCode,
            article_id: config.articleID,
            article_title: config.articleTitle,
            article_context: config.articleContext,
            blocks: batch
        )
        guard let bodyData = try? JSONEncoder().encode(payload) else { return ([], true, nil) }
        req.httpBody = bodyData

        do {
            let (data, response) = try await config.transport.fetchData(for: req) {
                await self.canStartTranslationRequest(config: config)
            }
            guard let http = response as? HTTPURLResponse else {
                return ([], !Task.isCancelled, nil)
            }
            if let failure = ReaderTranslationFailure.from(response: http, data: data, now: config.now()) {
                if let delay = Self.automaticPacingDelay(for: failure, now: config.now()) {
                    await pauseTranslationRequests(until: .now + .seconds(delay), config: config)
                    return ([], false, delay)
                }
                throw failure
            }
            guard (200...299).contains(http.statusCode) else {
                return ([], !Task.isCancelled, nil)
            }
            let decoded = try JSONDecoder().decode(EdgeTranslationResponseDTO.self, from: data)
            let pairs: [(String, String)] = decoded.blocks.compactMap { block in
                guard let sourceText = sourceTextByLocatorID[block.locator_id],
                      let rawText = block.translated_text?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawText.isEmpty,
                      !rawText.hasPrefix(fallbackPrefix) else {
                    return nil
                }
                if rawText == Self.noTranslationNeededSentinel {
                    guard !sourceText.isEmpty else { return nil }
                    return (block.locator_id, sourceText)
                }
                return (block.locator_id, rawText)
            }
            return (pairs, Set(pairs.map { $0.0 }).count < sourceTextByLocatorID.count, nil)
        } catch let failure as ReaderTranslationFailure {
            throw failure
        } catch is CancellationError {
            return ([], false, nil)
        } catch let urlError as URLError where urlError.code == .cancelled {
            return ([], false, nil)
        } catch {
            if Task.isCancelled { return ([], false, nil) }
            if let urlError = error as? URLError {
                let category = AppNetworkErrorCategory.classify(urlError)
                if category == .offline || category == .connectionInterrupted {
                    throw ReaderTranslationFailure.connectionInterrupted
                }
            }
            return ([], true, nil)
        }
    }

    private nonisolated func streamSingleBatch(
        batchIndex: Int,
        batch: [EdgeBlockInputDTO],
        config: BatchStreamConfig
    ) async -> BatchStreamResult {
        guard await canStartTranslationRequest(config: config) else {
            return BatchStreamResult(batchIndex: batchIndex, failed: false, didModify: false, rateLimitRetryAfter: nil)
        }
        var req = URLRequest(url: config.streamURL)
        req.httpMethod = "POST"
        req.timeoutInterval = Self.defaultSSETimeoutInterval
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let bearerToken = config.bearerToken, !bearerToken.isEmpty {
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        let targetLangCode = config.targetLanguage.rawValue
        let fallbackPrefix = "[\(targetLangCode)] "
        let sourceTextByLocatorID = Dictionary(
            batch.map { ($0.locator_id, $0.text) },
            uniquingKeysWith: { first, _ in first }
        )
        let payload = EdgeTranslationRequestDTO(
            target_lang: targetLangCode,
            article_id: config.articleID,
            article_title: config.articleTitle,
            article_context: config.articleContext,
            blocks: batch
        )
        guard let bodyData = try? JSONEncoder().encode(payload) else {
            return BatchStreamResult(batchIndex: batchIndex, failed: true, didModify: false, rateLimitRetryAfter: nil)
        }
        req.httpBody = bodyData

        let batchLocatorIDs = batch.map(\.locator_id)
        let attemptState = OSAllocatedUnfairLock<SSEAttemptState>(initialState: SSEAttemptState())
        let capturedRequest = req

        @Sendable
        func processEvent(_ sseEvent: SSEEvent) async throws -> Bool {
            if attemptState.withLock({ $0.timedOut }) {
                throw StreamStallError.firstBlockTimedOut
            }
            let trimmedData = sseEvent.data.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedData.isEmpty, trimmedData != "[DONE]",
                  let data = trimmedData.data(using: .utf8),
                  let event = try? JSONDecoder().decode(EdgeStreamEventDTO.self, from: data) else {
                return false
            }
            let eventType = event.type ?? sseEvent.event
            if eventType == "done" {
                return true
            }
            if eventType == "error" {
                // This is an in-stream provider error, not another Edge admission response.
                throw ResilientHTTPClientError.invalidHTTPResponse
            }
            if eventType == "delta",
               let locatorID = event.locator_id,
               let text = event.translated_text?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty,
               text != Self.noTranslationNeededSentinel,
               !text.hasPrefix(fallbackPrefix) {
                await self.applyOrderedStreamingDelta(
                    batchIndex: batchIndex,
                    locatorID: locatorID,
                    rawText: text,
                    targetLanguage: config.targetLanguage,
                    flightKey: config.flightKey,
                    workerToken: config.workerToken,
                    cycleToken: config.cycleToken
                )
            } else if eventType == "block",
                      let locatorID = event.locator_id,
                      let original = sourceTextByLocatorID[locatorID],
                      let rawText = event.translated_text?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawText.isEmpty,
                      !rawText.hasPrefix(fallbackPrefix) {
                let resolvedText: String
                if rawText == Self.noTranslationNeededSentinel {
                    guard !original.isEmpty else { return false }
                    resolvedText = original
                } else {
                    resolvedText = rawText
                }
                let alreadyTimedOut = attemptState.withLock { state -> Bool in
                    if state.timedOut { return true }
                    state.receivedLocatorIDs.insert(locatorID)
                    return false
                }
                if alreadyTimedOut {
                    throw StreamStallError.firstBlockTimedOut
                }
                let committed = await self.recordOrderedRevealedBlock(
                    batchIndex: batchIndex,
                    locatorID: locatorID,
                    rawText: resolvedText,
                    targetLanguage: config.targetLanguage,
                    flightKey: config.flightKey,
                    workerToken: config.workerToken,
                    cycleToken: config.cycleToken
                )
                if committed {
                    attemptState.withLock { $0.didModify = true }
                }
            }
            return false
        }

        let result: BatchStreamResult
        do {
            let rateLimitRetryAfter: TimeInterval? = try await withThrowingTaskGroup(of: SSEAttemptOutcome.self) { group in
                group.addTask {
                    do {
                        try await config.transport.streamSSE(
                            for: capturedRequest,
                            onHeaders: { response in
                                if let http = response as? HTTPURLResponse, [401, 402, 403, 429, 503].contains(http.statusCode) {
                                    let receivedAt = ContinuousClock.now
                                    attemptState.withLock {
                                        $0.rejectionResponse = http
                                        $0.rejectionReceivedAt = receivedAt
                                    }
                                    let now = config.now()
                                    guard let provisional = ReaderTranslationFailure.from(
                                        response: http, data: nil, now: now
                                    ) else { return }
                                    if let delay = Self.automaticPacingDelay(for: provisional, now: now) {
                                        await self.pauseTranslationRequests(until: receivedAt + .seconds(delay), config: config)
                                    } else {
                                        // Do not let a scroll pivot send new work while details arrive.
                                        await self.recordAdmissionFailure(provisional, config: config)
                                    }
                                }
                            },
                            onResponse: { response in
                                guard let http = response as? HTTPURLResponse else {
                                    throw ResilientHTTPClientError.invalidHTTPResponse
                                }
                                if let failure = ReaderTranslationFailure.from(response: http, data: nil, now: config.now()) {
                                    throw failure
                                }
                                guard (200...299).contains(http.statusCode) else {
                                    throw ResilientHTTPClientError.invalidHTTPResponse
                                }
                                return true
                            },
                            onEvent: { sseEvent in
                                try await processEvent(sseEvent)
                            }
                        )
                    } catch let failure as ReaderTranslationFailure {
                        guard let delay = Self.automaticPacingDelay(for: failure, now: config.now()) else { throw failure }
                        let receivedAt = attemptState.withLock { state in
                            state.rateLimitRetryAfter = delay
                            return state.rejectionReceivedAt ?? .now
                        }
                        await self.pauseTranslationRequests(until: receivedAt + .seconds(delay), config: config)
                    }
                    let retryAfter = attemptState.withLock { $0.rateLimitRetryAfter }
                    return .streamCompleted(rateLimitRetryAfter: retryAfter)
                }

                group.addTask {
                    try await Task.sleep(for: config.firstBlockStallTimeout)
                    let stalled = attemptState.withLock { state -> SSEAttemptState? in
                        guard state.receivedLocatorIDs.isEmpty, state.rateLimitRetryAfter == nil else { return nil }
                        state.timedOut = true
                        return state
                    }
                    guard let stalled else { return .watchdogDisarmed }
                    // Authentication/quota headers already received are not a hung success stream.
                    // If their body misses the same deadline, preserve only facts from the headers.
                    if let response = stalled.rejectionResponse,
                       let failure = ReaderTranslationFailure.from(response: response, data: nil, now: config.now()) {
                        throw failure
                    }
                    throw StreamStallError.firstBlockTimedOut
                }

                while let outcome = try await group.next() {
                    switch outcome {
                    case .streamCompleted(let delay):
                        group.cancelAll()
                        return delay
                    case .watchdogDisarmed:
                        continue
                    }
                }
                return nil
            }

            let snapshot = attemptState.withLock { $0 }
            if let rateLimitRetryAfter {
                await clearStreamingKeys(
                    for: batchLocatorIDs,
                    targetLanguage: config.targetLanguage,
                    flightKey: config.flightKey,
                    workerToken: config.workerToken,
                    cycleToken: config.cycleToken
                )
                return BatchStreamResult(
                    batchIndex: batchIndex,
                    failed: false,
                    didModify: snapshot.didModify,
                    rateLimitRetryAfter: rateLimitRetryAfter
                )
            }
            result = BatchStreamResult(
                batchIndex: batchIndex,
                // A healthy HTTP stream can finish cleanly with only the verified subset.
                failed: !Task.isCancelled && snapshot.receivedLocatorIDs.count < sourceTextByLocatorID.count,
                didModify: snapshot.didModify,
                rateLimitRetryAfter: nil
            )
        } catch let failure as ReaderTranslationFailure {
            let snapshot = attemptState.withLock { $0 }
            await recordAdmissionFailure(failure, config: config)
            result = BatchStreamResult(
                batchIndex: batchIndex, failed: false, didModify: snapshot.didModify, rateLimitRetryAfter: nil
            )
        } catch is CancellationError {
            let snapshot = attemptState.withLock { $0 }
            result = BatchStreamResult(batchIndex: batchIndex, failed: false, didModify: snapshot.didModify, rateLimitRetryAfter: nil)
        } catch let urlError as URLError where urlError.code == .cancelled {
            let snapshot = attemptState.withLock { $0 }
            result = BatchStreamResult(batchIndex: batchIndex, failed: false, didModify: snapshot.didModify, rateLimitRetryAfter: nil)
        } catch {
            let snapshot = attemptState.withLock { $0 }
            let network = (error as? URLError).map { AppNetworkErrorCategory.classify($0) }
            if Task.isCancelled {
                result = BatchStreamResult(batchIndex: batchIndex, failed: false, didModify: snapshot.didModify, rateLimitRetryAfter: nil)
            } else if network == .offline || (network == .connectionInterrupted && !snapshot.receivedLocatorIDs.isEmpty) {
                if snapshot.receivedLocatorIDs.count < sourceTextByLocatorID.count {
                    await recordAdmissionFailure(.connectionInterrupted, config: config)
                }
                result = BatchStreamResult(batchIndex: batchIndex, failed: false, didModify: snapshot.didModify, rateLimitRetryAfter: nil)
            } else if !snapshot.receivedLocatorIDs.isEmpty {
                // Preserve revealed translations and let an explicit Retry request only missing blocks.
                result = BatchStreamResult(
                    batchIndex: batchIndex, failed: snapshot.receivedLocatorIDs.count < sourceTextByLocatorID.count,
                    didModify: snapshot.didModify, rateLimitRetryAfter: nil
                )
            } else {
                // Transparent fallback to non-streaming JSON endpoint if SSE route stalls or is temporarily unreachable
                do {
                    guard await canStartTranslationRequest(config: config) else {
                        return BatchStreamResult(
                            batchIndex: batchIndex, failed: false, didModify: snapshot.didModify, rateLimitRetryAfter: nil
                        )
                    }
                    let fallback = try await translateBatchJSONFallback(batch, config: config)
                    var didModify = snapshot.didModify
                    if !Task.isCancelled && !fallback.pairs.isEmpty {
                        for (locatorID, translatedText) in fallback.pairs {
                            let committed = await recordOrderedRevealedBlock(
                                batchIndex: batchIndex,
                                locatorID: locatorID,
                                rawText: translatedText,
                                targetLanguage: config.targetLanguage,
                                flightKey: config.flightKey,
                                workerToken: config.workerToken,
                                cycleToken: config.cycleToken
                            )
                            if committed { didModify = true }
                        }
                    }
                    result = BatchStreamResult(
                        batchIndex: batchIndex,
                        failed: fallback.failed,
                        didModify: didModify,
                        rateLimitRetryAfter: fallback.rateLimitRetryAfter
                    )
                } catch {
                    // Preserve the specific reason for pausing the rest of this request.
                    let failure = (error as? ReaderTranslationFailure) ?? .unavailable
                    await recordAdmissionFailure(failure, config: config)
                    result = BatchStreamResult(
                        batchIndex: batchIndex, failed: false, didModify: snapshot.didModify, rateLimitRetryAfter: nil
                    )
                }
            }
        }

        await clearStreamingKeys(
            for: batchLocatorIDs,
            targetLanguage: config.targetLanguage,
            flightKey: config.flightKey,
            workerToken: config.workerToken,
            cycleToken: config.cycleToken
        )
        return result
    }

    private func currentCycle(for config: BatchStreamConfig) -> ActiveCycleState? {
        let key = resolvedFlightKey(for: config.flightKey)
        guard !Task.isCancelled,
              activeTaskTokensByFlightKey[key] == config.workerToken,
              let cycle = activeCycleByFlightKey[key],
              cycle.cycleToken == config.cycleToken,
              !cycle.isCancelledForPivot else { return nil }
        return cycle
    }

    private func canDispatchTranslation(cycle: ActiveCycleState, flightKey: String) -> Bool {
        cycle.failure?.isAdmissionFailure != true && failuresByFlightKey[flightKey]?.retainsQuotaOnCancellation() != true
    }

    private func pauseTranslationRequests(until deadline: ContinuousClock.Instant, config: BatchStreamConfig) {
        guard currentCycle(for: config) != nil else { return }
        nextTranslationAttempt = max(nextTranslationAttempt ?? deadline, deadline)
    }

    // Long bursts require a manual recheck. Keep only the deadline, never a response body.
    private var activeTranslationBurst: ReaderTranslationFailure? {
        guard let retryAt = translationBurstRetryAt, retryAt > quotaNow() else { return nil }
        return .admission(
            .rateLimited(retryAfterSeconds: nil, code: "RATE_LIMIT_EXCEEDED", serverMessage: nil), retryAt: retryAt
        )
    }

    // One monotonic deadline covers a queued viewport, a scroll pivot and either transport.
    // A later response may extend it or replace the pending retry with a definitive refusal.
    private func canStartTranslationRequest(config: BatchStreamConfig) async -> Bool {
        while let cycle = currentCycle(for: config),
              canDispatchTranslation(cycle: cycle, flightKey: resolvedFlightKey(for: config.flightKey)) {
            if let burst = activeTranslationBurst {
                recordAdmissionFailure(burst, config: config)
                return false
            }
            guard let deadline = nextTranslationAttempt, deadline > .now else { return true }
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
            } catch { return false }
        }
        return false
    }

    private func recordAdmissionFailure(_ failure: ReaderTranslationFailure, config: BatchStreamConfig) {
        guard let cycle = currentCycle(for: config) else { return }
        let key = resolvedFlightKey(for: config.flightKey)
        // A bare 429 can still be a daily allowance refusal. Only the confirmed
        // route code may pause a different article after automatic pacing declined it.
        if case .admission(.rateLimited(_?, "RATE_LIMIT_EXCEEDED", _), let retryAt?) = failure,
           Self.automaticPacingDelay(for: failure, now: config.now()) == nil {
            translationBurstRetryAt = max(translationBurstRetryAt ?? retryAt, retryAt)
        }
        // The first refusal stops new batches, but a late admitted result or rekey must not
        // replace a more specific/longer held allowance with ordinary pacing.
        let bestInCycle = cycle.failure?.preferring(failure) ?? failure
        let best = failuresByFlightKey[key]?.preferring(bestInCycle) ?? bestInCycle
        cycle.failure = best
        failuresByFlightKey[key] = best
    }

    private func executeSingleViewportCycle(
        flightKey: String,
        articleID: String,
        request: PendingTranslationRequest,
        targetLanguage: SupportedLanguage,
        workerToken: UUID
    ) async {
        // Check cancellation token BEFORE cache lookup so cancelled sessions never inspect or dispatch stale work.
        let initialFlightKey = resolvedFlightKey(for: flightKey)
        let initialArticleID = canonicalArticleID(for: articleID)
        guard !Task.isCancelled, activeTaskTokensByFlightKey[initialFlightKey] == workerToken else { return }
        let blocks = request.blocks
        guard !blocks.isEmpty else { return }

        let plan = buildExecutionPlan(articleID: initialArticleID, request: request, targetLanguage: targetLanguage)
        // Re-check cancellation token AFTER cache lookup.
        let postPlanFlightKey = resolvedFlightKey(for: initialFlightKey)
        guard !Task.isCancelled, activeTaskTokensByFlightKey[postPlanFlightKey] == workerToken else { return }
        guard !plan.untranslatedBlocks.isEmpty || plan.needsTitleTranslation else {
            if !plan.hasMissingParagraphs { failuresByFlightKey.removeValue(forKey: postPlanFlightKey) }
            return
        }
        if let burst = activeTranslationBurst {
            failuresByFlightKey[postPlanFlightKey] = failuresByFlightKey[postPlanFlightKey]?.preferring(burst) ?? burst
            return
        }

        // Canonical Markdown article context (up to 2,000 chars) for cross-batch terminology consistency.
        let articleContext = buildArticleContext(articleID: initialArticleID, blocks: blocks)

        // Read Frog small-batch sizing (`<=4` paragraphs, `<=1000` chars per batch) so first-paragraph
        // SSE streaming renders in ~1.5-3s instead of stalling 10-20s on giant monolithic JSON batches.
        // When opened/scrolled deep in the article (`anchorIndex > 3`), defer off-screen masthead title
        // translation to a trailing batch so Batch 0 immediately serves the user's visible paragraph.
        let batches = Self.makeTranslationBatches(
            untranslatedBlocks: plan.untranslatedBlocks,
            needsTitleTranslation: plan.needsTitleTranslation,
            titleLocatorID: plan.titleLocatorID,
            trimmedTitle: plan.trimmedTitle,
            anchorIndex: plan.anchorIndex
        )
        guard !batches.isEmpty else { return }

        let streamURL = LiveServicesManager.apiBaseURL
            .appending(path: "translations/blocks/stream")
        let fallbackURL = LiveServicesManager.apiBaseURL
            .appending(path: "translations/blocks")

        let cycleToken = UUID()
        let activeCycle = ActiveCycleState(
            workerToken: workerToken,
            cycleToken: cycleToken,
            batches: batches.map { $0.map(\.locator_id) }
        )
        activeCycleByFlightKey[postPlanFlightKey] = activeCycle

        let transport = self.networkTransport
        let stallTimeout = self.firstBlockStallTimeout

        let cycleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let bearerToken = await transport.bearerToken()
            let preStreamFlightKey = self.resolvedFlightKey(for: postPlanFlightKey)
            guard !Task.isCancelled,
                  self.activeTaskTokensByFlightKey[preStreamFlightKey] == workerToken,
                  self.activeCycleByFlightKey[preStreamFlightKey]?.cycleToken == cycleToken,
                  !activeCycle.isCancelledForPivot else {
                return
            }

            let config = BatchStreamConfig(
                streamURL: streamURL,
                fallbackURL: fallbackURL,
                bearerToken: bearerToken,
                articleID: self.canonicalArticleID(for: initialArticleID),
                articleTitle: request.articleTitle,
                articleContext: articleContext,
                targetLanguage: targetLanguage,
                flightKey: preStreamFlightKey,
                workerToken: workerToken,
                cycleToken: cycleToken,
                transport: transport,
                firstBlockStallTimeout: stallTimeout,
                now: self.quotaNow
            )

            // Bounded concurrency (`maxConcurrent = 2`) with ordered top-down reveal across concurrent
            // batches and HTTP 429 pause-and-retry that preserves queued batches.
            let maxConcurrentBatches = request.recheckingAdmission ? 1 : 2
            var pendingBatchIndices = Array(batches.indices)
            var rateLimitRetriesByBatch: [Int: Int] = [:]
            var dispatchedCount = 0

            await withTaskGroup(of: BatchStreamResult.self) { group in
                @MainActor
                func enqueueNext() {
                    let currentFlightKey = self.resolvedFlightKey(for: preStreamFlightKey)
                    guard !pendingBatchIndices.isEmpty,
                          !Task.isCancelled,
                          self.activeTaskTokensByFlightKey[currentFlightKey] == workerToken,
                          !activeCycle.isCancelledForPivot,
                          self.canDispatchTranslation(cycle: activeCycle, flightKey: currentFlightKey) else { return }
                    let hasPendingPivot = self.pendingRequestByFlightKey[currentFlightKey] != nil
                    if dispatchedCount > 0 && hasPendingPivot { return }
                    let batchIndex = pendingBatchIndices.removeFirst()
                    dispatchedCount += 1
                    let batch = batches[batchIndex]
                    group.addTask { [self] in
                        await self.streamSingleBatch(batchIndex: batchIndex, batch: batch, config: config)
                    }
                }

                for _ in 0..<min(maxConcurrentBatches, batches.count) {
                    enqueueNext()
                }

                while let result = await group.next() {
                    let currentFlightKey = self.resolvedFlightKey(for: preStreamFlightKey)
                    if Task.isCancelled
                        || self.activeTaskTokensByFlightKey[currentFlightKey] != workerToken
                        || activeCycle.isCancelledForPivot {
                        group.cancelAll()
                        break
                    }
                    if result.didModify { activeCycle.didModifyAny = true }
                    if let retryDelay = result.rateLimitRetryAfter,
                       self.canDispatchTranslation(cycle: activeCycle, flightKey: currentFlightKey) {
                        let attempts = rateLimitRetriesByBatch[result.batchIndex, default: 0] + 1
                        rateLimitRetriesByBatch[result.batchIndex] = attempts
                        if attempts <= Self.maxRateLimitRetriesPerBatch {
                            if self.pendingRequestByFlightKey[currentFlightKey] == nil,
                               await self.canStartTranslationRequest(config: config) {
                                pendingBatchIndices.insert(result.batchIndex, at: 0)
                            }
                            // A pending pivot also observes the deadline before dispatch. Keep the
                            // old frontier unsettled so buffered blocks never flash above the pivot.
                        } else {
                            activeCycle.failure = .admission(
                                .rateLimited(retryAfterSeconds: nil, code: "RATE_LIMITED", serverMessage: nil),
                                retryAt: config.now().addingTimeInterval(retryDelay)
                            )
                            self.failuresByFlightKey[currentFlightKey] = activeCycle.failure
                            _ = self.finishOrderedBatch(
                                batchIndex: result.batchIndex,
                                targetLanguage: targetLanguage,
                                flightKey: currentFlightKey,
                                workerToken: workerToken,
                                cycleToken: cycleToken
                            )
                        }
                    } else {
                        if result.failed, activeCycle.failure == nil {
                            activeCycle.failure = .unavailable
                        }
                        _ = self.finishOrderedBatch(
                            batchIndex: result.batchIndex,
                            targetLanguage: targetLanguage,
                            flightKey: currentFlightKey,
                            workerToken: workerToken,
                            cycleToken: cycleToken
                        )
                    }
                    let nextCheckFlightKey = self.resolvedFlightKey(for: preStreamFlightKey)
                    if self.pendingRequestByFlightKey[nextCheckFlightKey] == nil {
                        enqueueNext()
                    }
                }
            }
        }

        activeCycle.cycleTask = cycleTask
        await withTaskCancellationHandler {
            await cycleTask.value
        } onCancel: {
            cycleTask.cancel()
        }

        let endFlightKey = resolvedFlightKey(for: postPlanFlightKey)
        if activeCycleByFlightKey[endFlightKey]?.cycleToken == cycleToken {
            activeCycleByFlightKey.removeValue(forKey: endFlightKey)
        }

        let wasCancelledForPivot = activeCycle.isCancelledForPivot
        let isCurrentWorker = !Task.isCancelled && activeTaskTokensByFlightKey[endFlightKey] == workerToken
        if isCurrentWorker && !wasCancelledForPivot {
            clearStreamingKeys(for: endFlightKey)
            if let failure = activeCycle.failure {
                failuresByFlightKey[endFlightKey] = failuresByFlightKey[endFlightKey]?.preferring(failure) ?? failure
                // A refusal may strand the frontier in backoff. The cycle has ended,
                // so keep verified later blocks even when that retry never ran.
                if failure.isAdmissionFailure {
                    let accepted = activeCycle.revealBuffer.drainAllBufferedTranslations()
                    if commitBatchPairs(
                        accepted.map { ($0.locatorID, $0.text) }, targetLanguage: targetLanguage,
                        flightKey: endFlightKey, workerToken: workerToken, schedulePersistence: true
                    ) {
                        activeCycle.didModifyAny = true
                    }
                }
            } else if failuresByFlightKey[endFlightKey]?.retainsQuotaOnCancellation() != true {
                failuresByFlightKey.removeValue(forKey: endFlightKey)
            }
        }

        if activeCycle.didModifyAny && !wasCancelledForPivot {
            pruneBucketsIfNeeded()
            await flushPendingPersistence()
        }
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


