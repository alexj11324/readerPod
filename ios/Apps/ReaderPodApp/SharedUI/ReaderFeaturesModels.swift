import AVFoundation
import Foundation
import MediaPlayer
import Observation
import ReaderPodCore
import SwiftUI

// MARK: - 002 Discover Models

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
    case timelessClassic = "timeless_classic"

    public var iconName: String {
        switch self {
        case .editorialPick: return "bookmark.fill"
        case .externalTrending: return "flame"
        case .platformTrending: return "chart.line.uptrend.xyaxis"
        case .becauseYouRead: return "text.book.closed"
        case .favoriteAuthor: return "person.crop.circle"
        case .topicMatch: return "tag"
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
        case .article: return "This article"
        case .author(let name): return "Author: \(name)"
        case .source(let domain): return "Source: \(domain)"
        case .topic(let topic): return "Topic: #\(topic)"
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
    public let title: String
    public let summary: String
    public let detectedLanguage: String
    public let translatedTitle: String?
    public let translatedSummary: String?
    public let readingTimeMinutes: Int
    public let coverImageURL: String?
    public let editorialTone: EditorialCoverTone
    public let topics: [String]
    public let reasonKind: DiscoverReasonKind
    public let reasonLabel: String
    public let publishedAt: Date
    public let blocks: [ContentBlock]

    public var primaryAuthor: String {
        authors.first ?? sourceName
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    public func toLibraryItemViewModel() -> LibraryItemViewModel {
        LibraryItemViewModel(
            id: "discover-\(id)",
            articleID: articleID,
            sourceType: .web,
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
            transcriptSegments: []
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
    public var preferredReadLanguage: SupportedLanguage = .zhHans
    public var autoTranslateArticles: Bool = false
    public var translateDiscoverCards: Bool = false
    public var ttsFollowsReadingLanguage: Bool = true
    public var preferredAudioLanguage: SupportedLanguage = .zhHans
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
    case newYork = "new_york"
    case valkyrie
    case lyon
    case signifier
    case literata
    case sfPro = "sf_pro"
    case inter
    case avenirNext = "avenir_next"
    case atkinson
    case openDyslexic = "open_dyslexic"
    case pingFang = "ping_fang"
    case mono = "sf_mono"

    public static let serifGroup: [ReaderFontFamily] = [.newYork, .valkyrie, .lyon, .signifier, .literata]
    public static let sansGroup: [ReaderFontFamily] = [.sfPro, .inter, .avenirNext]
    public static let accessibilityGroup: [ReaderFontFamily] = [.atkinson, .openDyslexic]

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .newYork: return "New York"
        case .valkyrie: return "Valkyrie"
        case .lyon: return "Lyon"
        case .signifier: return "Signifier"
        case .literata: return "Literata"
        case .sfPro: return "San Francisco"
        case .inter: return "Inter"
        case .avenirNext: return "Avenir Next"
        case .atkinson: return "Atkinson Hyperlegible"
        case .openDyslexic: return "OpenDyslexic"
        case .pingFang: return "PingFang"
        case .mono: return "SF Mono"
        }
    }

    public var design: Font.Design {
        switch self {
        case .newYork, .valkyrie, .lyon, .signifier, .literata: return .serif
        case .sfPro, .inter, .avenirNext, .atkinson, .pingFang: return .default
        case .openDyslexic: return .rounded
        case .mono: return .monospaced
        }
    }

    public func bodyFont(size: CGFloat) -> Font {
        switch self {
        case .newYork:
            return .system(size: size, weight: .regular, design: .serif)
        case .valkyrie:
            return .custom("Palatino-Roman", size: size, relativeTo: .body)
        case .lyon:
            return .custom("Georgia", size: size, relativeTo: .body)
        case .signifier:
            return .custom("Baskerville", size: size, relativeTo: .body)
        case .literata:
            return .custom("IowanOldStyle-Roman", size: size, relativeTo: .body)
        case .sfPro:
            return .system(size: size, weight: .regular, design: .default)
        case .inter:
            return .custom("HelveticaNeue", size: size, relativeTo: .body)
        case .avenirNext:
            return .custom("AvenirNext-Regular", size: size, relativeTo: .body)
        case .atkinson:
            return .custom("Verdana", size: size, relativeTo: .body)
        case .openDyslexic:
            return .system(size: size, weight: .regular, design: .rounded)
        case .pingFang:
            return .custom("PingFangSC-Regular", size: size, relativeTo: .body)
        case .mono:
            return .system(size: size, weight: .regular, design: .monospaced)
        }
    }

    public func headingFont(level: Int, baseSize: CGFloat) -> Font {
        let multiplier: CGFloat
        switch level {
        case 1: multiplier = 1.45
        case 2: multiplier = 1.24
        default: multiplier = 1.12
        }
        return .system(size: baseSize * multiplier, weight: .bold, design: design)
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
        case .compact: return 14
        case .standard: return 22
        case .wide: return 34
        }
    }
}

public struct ReaderAppearanceSettings: Equatable, Sendable {
    public var theme: ReaderTheme = .matchSystem
    public var brightness: Double = 1.0
    public var fontFamily: ReaderFontFamily = .newYork
    public var fontSize: Double = 18
    public var lineSpacing: Double = 7
    public var marginWidth: ReaderMarginWidth = .standard
}

public enum HighlightColor: String, CaseIterable, Identifiable, Sendable {
    case yellow
    case blue
    case green
    case pink

    public var id: String { rawValue }

    public var label: String {
        rawValue.capitalized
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

public struct ReaderAnnotation: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let itemID: String
    public let articleID: String
    public let articleTitle: String
    public let sourceDomain: String
    public let locatorID: String
    public let quotedText: String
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
        quotedText: String,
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
        self.quotedText = quotedText
        self.noteBody = noteBody
        self.color = color
        self.viewLanguage = viewLanguage
        self.createdAt = createdAt
        self.updatedAt = updatedAt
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
        if block.blockType == "code" || block.blockType == "formula" || block.blockType == "divider" {
            return block.plainText
        }
        if targetLanguage == .en {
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
        if targetLanguage == .en { return originalTitle }
        if targetLanguage == .zhHans, let curated = curatedZhHansTitles[originalTitle] {
            return curated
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
            "幂等键与单调游标能够彻底消除移动客户端在离线数小时重连后产生的重复写入问题。"
    ]
}

// MARK: - 004 Audio Player Controller (Original/Translated TTS + AVSpeechSynthesizer Fallback)

public enum AudioTrackMode: String, CaseIterable, Identifiable, Sendable {
    case original
    case translated

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .original: return "Original"
        case .translated: return "Translated"
        }
    }

    public var shortLabel: String {
        switch self {
        case .original: return "Original"
        case .translated: return "Translated"
        }
    }
}

@MainActor
@Observable
public final class AudioPlayerController: NSObject {
    public var activeItem: LibraryItemViewModel?
    public var audioMode: AudioTrackMode = .original
    public var targetLanguage: SupportedLanguage = .zhHans
    public var isPlaying: Bool = false
    public var playbackRate: Double = 1.0
    public var currentBlockIndex: Int = 0
    public var activeLocatorID: String?
    public var totalSeconds: Double = 0
    public var isOfflinePreviewFallback: Bool = true
    public var isExpandedPlayerPresented: Bool = false
    public var selectedVoiceName: String = "Natural"
    public var sleepTimerMinutes: Int? = nil

    /// High-frequency (5–10Hz) playback tick state isolated from low-frequency session state
    /// so parent views observing `isPlaying` / `activeLocatorID` never re-render on every word tick.
    public let tickState = AudioPlaybackTickState()

    public var elapsedSeconds: Double {
        get { tickState.elapsedSeconds }
        set { tickState.elapsedSeconds = newValue }
    }

    public var activeSpokenRange: NSRange? {
        get { tickState.activeSpokenRange }
        set { tickState.activeSpokenRange = newValue }
    }

    public static let availableRates: [Double] = [0.5, 0.8, 1.0, 1.2, 1.4, 1.6, 1.8, 2.0, 2.2, 2.5, 3.0]
    public static let availableVoices: [String] = ["Natural", "Aria", "Marcus", "Clara"]
    public static let availableSleepTimers: [Int] = [15, 30, 45, 60]

    public var remainingSeconds: Double {
        max(0, totalSeconds - elapsedSeconds)
    }

    public var remainingMinutesLabel: String {
        let mins = max(1, Int(ceil(remainingSeconds / 60.0)))
        return "\(mins) min left"
    }

    private let synthesizer = AVSpeechSynthesizer()
    private var progressTimer: Timer?
    private var blockDurations: [Double] = []
    private var sleepDeadline: Date?

    public override init() {
        super.init()
        synthesizer.delegate = self
        configureRemoteCommands()
    }

    public var hasActiveSession: Bool {
        activeItem != nil
    }

    public var spokenBlocks: [ContentBlock] {
        guard let item = activeItem else { return [] }
        return ArticleEditorialMetadata.enrichedBlocks(for: item)
            .filter { !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    public func startListening(
        item: LibraryItemViewModel,
        mode: AudioTrackMode? = nil,
        targetLanguage: SupportedLanguage = .zhHans,
        startingAtLocatorID: String? = nil
    ) {
        self.targetLanguage = targetLanguage
        if let mode {
            self.audioMode = mode
        }
        let isSameItem = activeItem?.id == item.id
        activeItem = item
        recalculateDurations()

        if let startingAtLocatorID,
           let idx = spokenBlocks.firstIndex(where: { $0.locatorID == startingAtLocatorID }) {
            currentBlockIndex = idx
        } else if !isSameItem {
            if let saved = item.progressLocatorID,
               item.progressRatio > 0.01,
               item.progressRatio < 0.95,
               let idx = spokenBlocks.firstIndex(where: { $0.locatorID == saved }) {
                currentBlockIndex = idx
            } else {
                currentBlockIndex = 0
            }
        } else if elapsedSeconds >= max(totalSeconds - 1.5, 0) || currentBlockIndex >= max(spokenBlocks.count - 1, 0) {
            // Restart from the beginning if previous playback already reached the end.
            currentBlockIndex = 0
            elapsedSeconds = 0
        }

        if currentBlockIndex < spokenBlocks.count {
            activeLocatorID = spokenBlocks[currentBlockIndex].locatorID
            elapsedSeconds = cumulativeDuration(before: currentBlockIndex)
        }
        configureAudioSession()
        speakCurrentBlock()
    }

    public func togglePlayPause() {
        guard activeItem != nil else { return }
        if isPlaying {
            pause()
        } else {
            if synthesizer.isPaused {
                synthesizer.continueSpeaking()
                isPlaying = true
                startProgressTimer()
                updateNowPlayingInfo()
            } else {
                if elapsedSeconds >= max(totalSeconds - 1.5, 0) || currentBlockIndex >= spokenBlocks.count {
                    currentBlockIndex = 0
                    elapsedSeconds = 0
                }
                speakCurrentBlock()
            }
        }
    }

    public func pause() {
        if synthesizer.isSpeaking {
            synthesizer.pauseSpeaking(at: .word)
        }
        isPlaying = false
        stopProgressTimer()
        updateNowPlayingInfo()
    }

    public func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        isPlaying = false
        stopProgressTimer()
        sleepDeadline = nil
        sleepTimerMinutes = nil
        activeItem = nil
        activeLocatorID = nil
        activeSpokenRange = nil
        currentBlockIndex = 0
        elapsedSeconds = 0
        totalSeconds = 0
        isExpandedPlayerPresented = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    public func setSleepTimer(minutes: Int?) {
        sleepTimerMinutes = minutes
        if let minutes, minutes > 0 {
            sleepDeadline = Date().addingTimeInterval(Double(minutes) * 60.0)
        } else {
            sleepDeadline = nil
        }
    }

    public func selectVoice(_ name: String) {
        selectedVoiceName = name
        if isPlaying {
            synthesizer.stopSpeaking(at: .immediate)
            speakCurrentBlock()
        }
    }

    public func switchAudioMode(to newMode: AudioTrackMode) {
        guard audioMode != newMode else { return }
        let preservedLocator = activeLocatorID
        let wasPlaying = isPlaying
        synthesizer.stopSpeaking(at: .immediate)
        audioMode = newMode
        recalculateDurations()
        if let preservedLocator,
           let idx = spokenBlocks.firstIndex(where: { $0.locatorID == preservedLocator }) {
            currentBlockIndex = idx
            activeLocatorID = preservedLocator
            elapsedSeconds = cumulativeDuration(before: idx)
        }
        if wasPlaying {
            speakCurrentBlock()
        } else {
            updateNowPlayingInfo()
        }
    }

    public func setPlaybackRate(_ newRate: Double) {
        playbackRate = min(max(newRate, 0.5), 3.0)
        if isPlaying {
            synthesizer.stopSpeaking(at: .immediate)
            speakCurrentBlock()
        } else {
            updateNowPlayingInfo()
        }
    }

    public func seekToLocator(_ locatorID: String) {
        guard let idx = spokenBlocks.firstIndex(where: { $0.locatorID == locatorID }) else { return }
        let wasPlaying = isPlaying
        synthesizer.stopSpeaking(at: .immediate)
        currentBlockIndex = idx
        activeLocatorID = locatorID
        elapsedSeconds = cumulativeDuration(before: idx)
        if wasPlaying {
            speakCurrentBlock()
        } else {
            updateNowPlayingInfo()
        }
    }

    public func skip(seconds delta: Double) {
        guard !spokenBlocks.isEmpty else { return }
        let targetTime = min(max(elapsedSeconds + delta, 0), max(totalSeconds - 1, 0))
        var running: Double = 0
        var targetIndex = 0
        for (idx, dur) in blockDurations.enumerated() {
            if running + dur >= targetTime {
                targetIndex = idx
                break
            }
            running += dur
            targetIndex = idx
        }
        if delta > 0 && targetIndex == currentBlockIndex && currentBlockIndex + 1 < spokenBlocks.count {
            let nextIndex = currentBlockIndex + 1
            seek(to: cumulativeDuration(before: nextIndex))
            return
        }
        seek(to: targetTime)
    }

    public func seek(to targetSeconds: Double) {
        guard !spokenBlocks.isEmpty else { return }
        let targetTime = min(max(targetSeconds, 0), max(totalSeconds - 1, 0))
        var running: Double = 0
        var targetIndex = 0
        for (idx, dur) in blockDurations.enumerated() {
            if running + dur >= targetTime {
                targetIndex = idx
                break
            }
            running += dur
            targetIndex = idx
        }
        let wasPlaying = isPlaying
        synthesizer.stopSpeaking(at: .immediate)
        currentBlockIndex = targetIndex
        activeLocatorID = spokenBlocks[targetIndex].locatorID
        elapsedSeconds = targetTime
        if wasPlaying {
            speakCurrentBlock()
        } else {
            updateNowPlayingInfo()
        }
    }

    public func textToSpeak(for block: ContentBlock) -> String {
        switch audioMode {
        case .original:
            return block.plainText
        case .translated:
            return ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
        }
    }

    // MARK: - Private Speech & Media Session

    private func recalculateDurations() {
        let isCJK = audioMode == .translated && (targetLanguage == .zhHans || targetLanguage == .ja || targetLanguage == .ko)
        let charsPerSecond: Double = isCJK ? 4.5 : 14.0
        blockDurations = spokenBlocks.map { block in
            let text = textToSpeak(for: block)
            let wordEstimate = max(4.0, Double(text.count) / charsPerSecond)
            return wordEstimate
        }
        totalSeconds = max(1, blockDurations.reduce(0, +))
    }

    private func cumulativeDuration(before index: Int) -> Double {
        guard index > 0 else { return 0 }
        return blockDurations.prefix(min(index, blockDurations.count)).reduce(0, +)
    }

    private func resolvedVoiceAndPitch(for localeID: String) -> (AVSpeechSynthesisVoice?, Float) {
        let langPrefix = String(localeID.prefix(2)).lowercased()
        let exactMatches = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.caseInsensitiveCompare(localeID) == .orderedSame
        }
        let prefixMatches = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.lowercased().hasPrefix(langPrefix)
        }
        let candidates = !exactMatches.isEmpty ? exactMatches : prefixMatches
        let voiceIndex = Self.availableVoices.firstIndex(of: selectedVoiceName) ?? 0

        if candidates.count > 1 {
            return (candidates[voiceIndex % candidates.count], 1.0)
        }
        let pitchVariants: [Float] = [1.0, 1.08, 0.90, 1.04]
        let voice = candidates.first ?? AVSpeechSynthesisVoice(language: localeID)
        return (voice, pitchVariants[voiceIndex % pitchVariants.count])
    }

    private func speakCurrentBlock() {
        guard currentBlockIndex < spokenBlocks.count else {
            isPlaying = false
            stopProgressTimer()
            return
        }
        let block = spokenBlocks[currentBlockIndex]
        activeLocatorID = block.locatorID
        activeSpokenRange = nil
        elapsedSeconds = cumulativeDuration(before: currentBlockIndex)

        let text = textToSpeak(for: block)
        let utterance = AVSpeechUtterance(string: text)
        let localeID = audioMode == .translated ? targetLanguage.speechLocaleIdentifier : "en-US"
        let (voice, pitch) = resolvedVoiceAndPitch(for: localeID)
        utterance.voice = voice
        utterance.pitchMultiplier = pitch

        // Map 0.5x–3.0x piecewise across [min, default, max] so 2.0x–3.0x remain distinct.
        let minRate = Double(AVSpeechUtteranceMinimumSpeechRate)
        let defaultRate = Double(AVSpeechUtteranceDefaultSpeechRate)
        let maxRate = Double(AVSpeechUtteranceMaximumSpeechRate)
        let mappedDouble: Double
        if playbackRate <= 1.0 {
            let t = max(0, min(1, (playbackRate - 0.5) / 0.5))
            mappedDouble = minRate + t * (defaultRate - minRate)
        } else {
            let t = max(0, min(1, (playbackRate - 1.0) / 2.0))
            mappedDouble = defaultRate + t * (maxRate - defaultRate)
        }
        utterance.rate = Float(min(max(mappedDouble, minRate), maxRate))

        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(utterance)
        isPlaying = true
        startProgressTimer()
        updateNowPlayingInfo()
    }

    private func configureAudioSession() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.allowBluetoothA2DP])
        try? session.setActive(true)
        #endif
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(seconds: 15) }
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(seconds: -15) }
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        guard let item = activeItem else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: item.title,
            MPMediaItemPropertyArtist: item.authorsDisplay,
            MPMediaItemPropertyAlbumTitle: audioMode.label,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsedSeconds,
            MPMediaItemPropertyPlaybackDuration: totalSeconds,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? playbackRate : 0.0
        ]
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = playbackRate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func startProgressTimer() {
        stopProgressTimer()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isPlaying else { return }
                if let deadline = self.sleepDeadline, Date() >= deadline {
                    self.sleepDeadline = nil
                    self.sleepTimerMinutes = nil
                    self.pause()
                    return
                }
                self.elapsedSeconds = min(self.totalSeconds, self.elapsedSeconds + 0.5 * self.playbackRate)
            }
        }
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }
}

extension AudioPlayerController: AVSpeechSynthesizerDelegate {
    nonisolated public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        let totalLength = max(1, (utterance.speechString as NSString).length)
        Task { @MainActor in
            guard self.isPlaying else { return }
            self.activeSpokenRange = characterRange
            if self.currentBlockIndex < self.blockDurations.count {
                let blockStart = self.cumulativeDuration(before: self.currentBlockIndex)
                let blockDur = self.blockDurations[self.currentBlockIndex]
                let fraction = min(1.0, max(0.0, Double(characterRange.location) / Double(totalLength)))
                self.elapsedSeconds = min(self.totalSeconds, blockStart + blockDur * fraction)
            }
        }
    }

    nonisolated public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        Task { @MainActor in
            guard self.isPlaying else { return }
            self.activeSpokenRange = nil
            if self.currentBlockIndex + 1 < self.spokenBlocks.count {
                self.currentBlockIndex += 1
                self.speakCurrentBlock()
            } else {
                self.isPlaying = false
                self.elapsedSeconds = self.totalSeconds
                self.stopProgressTimer()
                self.updateNowPlayingInfo()
            }
        }
    }
}

/// Apple Podcasts-style progressive word-by-word highlighter for spoken passages.
public enum SpokenTextHighlighter {
    public static func attributedText(
        _ text: String,
        spokenRange: NSRange?,
        primaryColor: Color,
        dimmedColor: Color
    ) -> AttributedString {
        var attr = AttributedString(text)
        apply(to: &attr, sourceText: text, spokenRange: spokenRange, primaryColor: primaryColor, dimmedColor: dimmedColor)
        return attr
    }

    public static func apply(
        to attr: inout AttributedString,
        sourceText: String,
        spokenRange: NSRange?,
        primaryColor: Color,
        dimmedColor: Color
    ) {
        guard let spokenRange, spokenRange.location != NSNotFound else {
            attr.foregroundColor = primaryColor
            return
        }
        let nsText = sourceText as NSString
        let safeUpper = min(nsText.length, max(0, spokenRange.location + spokenRange.length))
        guard let swiftRange = Range(NSRange(location: 0, length: safeUpper), in: sourceText),
              let attrSplit = AttributedString.Index(swiftRange.upperBound, within: attr) else {
            attr.foregroundColor = primaryColor
            return
        }
        attr.foregroundColor = dimmedColor
        if attr.startIndex < attrSplit {
            attr[attr.startIndex..<attrSplit].foregroundColor = primaryColor
        }
    }
}

// MARK: - 005 AI Co-Reader Models & Citation Grounding Gate

public enum CoReaderEvidenceKind: String, Sendable {
    case inArticle = "in_article"
    case externalRetrieval = "external_retrieval"
    case generalContext = "general_context"

    public var badgeLabel: String {
        switch self {
        case .inArticle: return "In-Article Evidence"
        case .externalRetrieval: return "External Context"
        case .generalContext: return "General Context"
        }
    }

    public var iconName: String {
        switch self {
        case .inArticle: return "doc.text.magnifyingglass"
        case .externalRetrieval: return "globe"
        case .generalContext: return "lightbulb"
        }
    }
}

public struct CoReaderCitation: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { "\(index)-\(locatorID)" }
    public let index: Int
    public let locatorID: String
    public let quotedSnippet: String
    public let verified: Bool
}

public struct CoReaderExternalSource: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let domain: String
    public let url: String
    public let disclaimer: String

    public init(
        id: String = UUID().uuidString,
        title: String,
        domain: String,
        url: String,
        disclaimer: String = "External background — not stated in the article."
    ) {
        self.id = id
        self.title = title
        self.domain = domain
        self.url = url
        self.disclaimer = disclaimer
    }
}

public struct CoReaderMessage: Identifiable, Equatable, Sendable {
    public let id: String
    public let isUser: Bool
    public let text: String
    public let selectedQuote: String?
    public let evidenceKind: CoReaderEvidenceKind
    public let citations: [CoReaderCitation]
    public let externalSources: [CoReaderExternalSource]
    public let strippedCitationCount: Int
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        isUser: Bool,
        text: String,
        selectedQuote: String? = nil,
        evidenceKind: CoReaderEvidenceKind = .inArticle,
        citations: [CoReaderCitation] = [],
        externalSources: [CoReaderExternalSource] = [],
        strippedCitationCount: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.isUser = isUser
        self.text = text
        self.selectedQuote = selectedQuote
        self.evidenceKind = evidenceKind
        self.citations = citations
        self.externalSources = externalSources
        self.strippedCitationCount = strippedCitationCount
        self.createdAt = createdAt
    }
}

public enum CoReaderGroundingGate {
    /// Defensive client-side Citation Grounding Gate: strips any citation whose `locatorID`
    /// does not exist in the article's canonical `ContentBlock` list.
    public static func verifyCitations(
        _ rawCitations: [CoReaderCitation],
        validBlocks: [ContentBlock]
    ) -> (verified: [CoReaderCitation], strippedCount: Int) {
        let validIDs = Set(validBlocks.map(\.locatorID))
        var verified: [CoReaderCitation] = []
        var stripped = 0
        for citation in rawCitations {
            if validIDs.contains(citation.locatorID) {
                verified.append(citation)
            } else {
                stripped += 1
            }
        }
        return (verified, stripped)
    }

    public static func generateGroundedResponse(
        prompt: String,
        item: LibraryItemViewModel,
        selectedBlock: ContentBlock?,
        allowExternalContext: Bool,
        responseLanguage: SupportedLanguage
    ) -> CoReaderMessage {
        let blocks = ArticleEditorialMetadata.enrichedBlocks(for: item)
        let candidateBlocks: [ContentBlock] = {
            if let selectedBlock {
                let others = blocks.filter { $0.locatorID != selectedBlock.locatorID && $0.blockType != "heading" }
                return [selectedBlock] + Array(others.prefix(1))
            }
            return Array(blocks.filter { $0.blockType != "heading" }.prefix(2))
        }()

        let rawCitations = candidateBlocks.enumerated().map { idx, block in
            CoReaderCitation(
                index: idx + 1,
                locatorID: block.locatorID,
                quotedSnippet: String(block.plainText.prefix(110)),
                verified: true
            )
        }
        let (verified, stripped) = verifyCitations(rawCitations, validBlocks: blocks)

        let lowerPrompt = prompt.lowercased()
        let asksExternal = lowerPrompt.contains("background") || lowerPrompt.contains("context") || lowerPrompt.contains("external") || lowerPrompt.contains("背景")

        if asksExternal && !allowExternalContext {
            let reply = responseLanguage == .zhHans
                ? "当前处于“仅限本文”模式。本文并未直接讨论外部历史背景，但文章中与你的问题最相关的表述见引用 [1]。如需补充外部背景，请开启“允许外部背景”。"
                : "Article-Only mode is enabled. The article itself does not provide external background beyond what is stated in citation [1]. Toggle \"Allow External Context\" if you want clearly labeled outside background."
            return CoReaderMessage(
                isUser: false,
                text: reply,
                evidenceKind: .inArticle,
                citations: verified,
                externalSources: [],
                strippedCitationCount: stripped
            )
        }

        let focusExcerpt = candidateBlocks.first?.plainText ?? item.summary
        let inArticleAnswer: String
        if responseLanguage == .zhHans {
            inArticleAnswer = "根据本文内容 [1]，作者的核心观点围绕「\(String(focusExcerpt.prefix(70)))…」展开。\(verified.count > 1 ? "同时在后文 [2] 中进一步补充了这一论点的实践意义。" : "")点击下方引用标签可直接跳转回原文对应段落进行核验。"
        } else {
            inArticleAnswer = "Based on the article [1], the author centers this point on \"\(String(focusExcerpt.prefix(90)))…\".\(verified.count > 1 ? " A follow-up passage [2] reinforces how this applies in practice." : "") Tap any citation pill below to jump directly to the exact paragraph in the reader."
        }

        if asksExternal && allowExternalContext {
            let external = [
                CoReaderExternalSource(
                    title: "Broader Editorial & Technical Context",
                    domain: "external-reference",
                    url: item.canonicalURL,
                    disclaimer: "External Context — clearly separated from what the author wrote in this article."
                )
            ]
            return CoReaderMessage(
                isUser: false,
                text: inArticleAnswer,
                evidenceKind: .externalRetrieval,
                citations: verified,
                externalSources: external,
                strippedCitationCount: stripped
            )
        }

        return CoReaderMessage(
            isUser: false,
            text: inArticleAnswer,
            evidenceKind: .inArticle,
            citations: verified,
            externalSources: [],
            strippedCitationCount: stripped
        )
    }
}

// MARK: - 007 P1 Extended Sources Models

public enum P1DocumentKind: String, CaseIterable, Identifiable, Sendable {
    case epub = "EPUB"
    case pdf = "PDF"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .epub: return "book.closed"
        case .pdf: return "doc.richtext"
        }
    }

    public var subtitle: String {
        switch self {
        case .epub: return "DRM-free EPUB 2/3 with TOC & CFI locator bridge"
        case .pdf: return "DRM-free PDF with PDFKit + reflowable text mode"
        }
    }
}

// MARK: - Curated Real English Long-Form Essays & Editorial Artwork Catalog

public enum DiscoverCuratedCatalog {
    private static func makeDate(year: Int, month: Int, day: Int) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        return Calendar(identifier: .gregorian).date(from: components) ?? Date()
    }

    public static let theNeedToReadBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "pg_read_0",
            position: 0,
            blockType: "paragraph",
            plainText: "In the science fiction books I read as a kid, reading had often been replaced by some more efficient way of acquiring knowledge. Mysterious \"tapes\" would load it into one's brain like a program being loaded into a computer."
        ),
        ContentBlock(
            locatorID: "pg_read_1",
            position: 1,
            blockType: "paragraph",
            plainText: "That sort of thing is unlikely to happen anytime soon. Not just because it would be hard to build a replacement for reading, but because even if one existed, it would be insufficient. Reading about x doesn't just teach you about x; it also teaches you how to write."
        ),
        ContentBlock(
            locatorID: "pg_read_2",
            position: 2,
            blockType: "paragraph",
            plainText: "Would that matter? If we replaced reading, would anyone need to be good at writing? The reason it would matter is that writing is not just a way to convey ideas, but also a way to have them."
        ),
        ContentBlock(
            locatorID: "pg_read_3",
            position: 3,
            blockType: "paragraph",
            plainText: "A good writer doesn't just think, and then write down what he thought, as a sort of transcript. A good writer will almost always discover new things in the process of writing. And there is, as far as I know, no substitute for this kind of discovery."
        ),
        ContentBlock(
            locatorID: "pg_read_4",
            position: 4,
            blockType: "paragraph",
            plainText: "Talking about your ideas with other people is a good way to develop them. But even after doing this, you'll find you still discover new things when you sit down to write. There is a kind of thinking that can only be done by writing."
        ),
        ContentBlock(
            locatorID: "pg_read_5",
            position: 5,
            blockType: "paragraph",
            plainText: "There are of course kinds of thinking that can be done without writing. If you don't need to go too deeply into a problem, you can solve it without writing. If you're thinking about how two pieces of machinery should fit together, writing about it probably won't help much. And when a problem can be described formally, you can sometimes solve it in your head."
        ),
        ContentBlock(
            locatorID: "pg_read_6",
            position: 6,
            blockType: "paragraph",
            plainText: "But if you need to solve a complicated, ill-defined problem, it will almost always help to write about it. Which in turn means that someone who's not good at writing will almost always be at a disadvantage in solving such problems."
        ),
        ContentBlock(
            locatorID: "pg_read_7",
            position: 7,
            blockType: "paragraph",
            plainText: "You can't think well without writing well, and you can't write well without reading well. And I mean that last \"well\" in both senses. You have to be good at reading, and read good things. People who just want information may find other ways to get it. But people who want to have ideas can't afford to."
        )
    ]

    public static let writesAndWriteNotsBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "pg_writes_0",
            position: 0,
            blockType: "paragraph",
            plainText: "I'm usually reluctant to make predictions about technology, but I feel fairly confident about this one: in a couple decades there won't be many people who can write."
        ),
        ContentBlock(
            locatorID: "pg_writes_1",
            position: 1,
            blockType: "paragraph",
            plainText: "One of the strangest things you learn if you're a writer is how many people have trouble writing. Doctors know how many people have a mole they're worried about; people who are good at setting up computers know how many people aren't; writers know how many people need help writing."
        ),
        ContentBlock(
            locatorID: "pg_writes_2",
            position: 2,
            blockType: "paragraph",
            plainText: "The reason so many people have trouble writing is that it's fundamentally difficult. To write well you have to think clearly, and thinking clearly is hard. And yet writing pervades many jobs, and the more prestigious the job, the more writing it tends to require."
        ),
        ContentBlock(
            locatorID: "pg_writes_3",
            position: 3,
            blockType: "paragraph",
            plainText: "Till recently there was no convenient escape valve for the pressure created by these opposing forces. Not anymore. AI has blown this world open. Almost all pressure to write has dissipated. You can have AI do it for you, both in school and at work."
        ),
        ContentBlock(
            locatorID: "pg_writes_4",
            position: 4,
            blockType: "paragraph",
            plainText: "The result will be a world divided into writes and write-nots. There will still be some people who can write. Some of us like it. But the middle ground between those who are good at writing and those who can't write at all will disappear."
        ),
        ContentBlock(
            locatorID: "pg_writes_5",
            position: 5,
            blockType: "blockquote",
            plainText: "If you're thinking without writing, you only think you're thinking. — Leslie Lamport"
        ),
        ContentBlock(
            locatorID: "pg_writes_6",
            position: 6,
            blockType: "paragraph",
            plainText: "So a world divided into writes and write-nots is more dangerous than it sounds. It will be a world of thinks and think-nots. I know which half I want to be in, and I bet you do too."
        ),
        ContentBlock(
            locatorID: "pg_writes_7",
            position: 7,
            blockType: "paragraph",
            plainText: "This situation is not unprecedented. In preindustrial times most people's jobs made them strong. Now if you want to be strong, you work out. So there are still strong people, but only those who choose to be. It will be the same with writing. There will still be smart people, but only those who choose to be."
        )
    ]

    public static let howToDoGreatWorkBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "pg_great_0",
            position: 0,
            blockType: "paragraph",
            plainText: "If you collected lists of techniques for doing great work in a lot of different fields, what would the intersection look like? I decided to find out by making it. Partly my goal was to create a guide that could be used by someone working in any field. But I was also curious about the shape of the intersection. And one thing this exercise shows is that it does have a definite shape; it's not just a point labelled \"work hard.\""
        ),
        ContentBlock(
            locatorID: "pg_great_1",
            position: 1,
            blockType: "paragraph",
            plainText: "The first step is to decide what to work on. The work you choose needs to have three qualities: it has to be something you have a natural aptitude for, that you have a deep interest in, and that offers scope to do great work. In practice you don't have to worry much about the third criterion. Ambitious people are if anything already too conservative about it. So all you need to do is find something you have an aptitude for and great interest in."
        ),
        ContentBlock(
            locatorID: "pg_great_2",
            position: 2,
            blockType: "paragraph",
            plainText: "Develop a habit of working on your own projects. Don't let \"work\" mean something other people tell you to do. If you do manage to do great work one day, it will probably be on a project of your own. What should your projects be? Whatever seems to you excitingly ambitious. There's a kind of excited curiosity that's both the engine and the rudder of great work."
        ),
        ContentBlock(
            locatorID: "pg_great_3",
            position: 3,
            blockType: "paragraph",
            plainText: "Four steps: choose a field, learn enough to get to the frontier, notice gaps, explore promising ones. This is how practically everyone who's done great work has done it, from painters to physicists. Steps two and four will require hard work. Interest will drive you to work harder than mere diligence ever could."
        ),
        ContentBlock(
            locatorID: "pg_great_4",
            position: 4,
            blockType: "paragraph",
            plainText: "The three most powerful motives are curiosity, delight, and the desire to do something impressive. Sometimes they converge, and that combination is the most powerful of all. The big prize is to discover a new fractal bud. You notice a crack in the surface of knowledge, pry it open, and there's a whole world inside."
        ),
        ContentBlock(
            locatorID: "pg_great_5",
            position: 5,
            blockType: "paragraph",
            plainText: "When you read biographies of people who've done great work, it's remarkable how much luck is involved. They discover what to work on as a result of a chance meeting, or by reading a book they happen to pick up. So you need to make yourself a big target for luck, and the way to do that is to be curious. Try lots of things, meet lots of people, read lots of books, ask lots of questions."
        ),
        ContentBlock(
            locatorID: "pg_great_6",
            position: 6,
            blockType: "paragraph",
            plainText: "Work doesn't just happen when you're trying to. There's a kind of undirected thinking you do when walking or taking a shower or lying in bed that can be very powerful. By letting your mind wander a little, you'll often solve problems you were unable to solve by frontal attack. The daydreaming has to be interleaved with deliberate work that feeds it questions."
        ),
        ContentBlock(
            locatorID: "pg_great_7",
            position: 7,
            blockType: "paragraph",
            plainText: "Consciously cultivate your taste in the work done in your field. Until you know which is the best and what makes it so, you don't know what you're aiming for. One way to aim high is to try to make something that people will care about in a hundred years. Not because their opinions matter more than your contemporaries', but because something that still seems good in a hundred years is more likely to be genuinely good."
        )
    ]

    public static let asWeMayThinkBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "bush_memex_0",
            position: 0,
            blockType: "paragraph",
            plainText: "Consider a future device for individual use, which is a sort of mechanized private file and library. It needs a name, and, to coin one at random, \"memex\" will do. A memex is a device in which an individual stores all his books, records, and communications, and which is mechanized so that it may be consulted with exceeding speed and flexibility."
        ),
        ContentBlock(
            locatorID: "bush_memex_1",
            position: 1,
            blockType: "paragraph",
            plainText: "The human mind does not work by indexing alone. It operates by association. With one item in its grasp, it snaps instantly to the next that is suggested by the association of thoughts, in accordance with some intricate web of trails carried by the cells of the brain."
        ),
        ContentBlock(
            locatorID: "bush_memex_2",
            position: 2,
            blockType: "paragraph",
            plainText: "Selection by association, rather than by indexing, may yet be mechanized. One cannot hope thus to equal the speed and flexibility with which the mind follows an associative trail, but it should be possible to beat the mind decisively in regard to the permanence and clarity of the items resurrected from storage."
        ),
        ContentBlock(
            locatorID: "bush_memex_3",
            position: 3,
            blockType: "paragraph",
            plainText: "Wholly new forms of encyclopedias will appear, ready made with a mesh of associative trails running through them, ready to be dropped into the memex and there amplified. The inheritance from the master becomes, not only his additions to the world's record, but for his disciples the entire scaffolding by which they were erected."
        )
    ]

    public static let localFirstSoftwareBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "lf_0",
            position: 0,
            blockType: "paragraph",
            plainText: "Cloud apps like Google Docs, Trello, Figma, and Slack have changed the way we work. They offer real-time collaboration and effortless multi-device sync, yet they also introduce a subtle fragility: the moment your network drops or a server shuts down, your own work becomes unreachable."
        ),
        ContentBlock(
            locatorID: "lf_1",
            position: 1,
            blockType: "paragraph",
            plainText: "In local-first software, the availability of data on your own device is primary, and the network is a secondary sync layer. Reading, highlighting, and writing remain instantaneous on airplanes, subways, and slow connections."
        ),
        ContentBlock(
            locatorID: "lf_2",
            position: 2,
            blockType: "paragraph",
            plainText: "Seven ideals define local-first software: no spinners, your work is not trapped on one device, the network is optional, seamless collaboration, the long now, security and privacy by default, and you retain ultimate ownership and control."
        ),
        ContentBlock(
            locatorID: "lf_3",
            position: 3,
            blockType: "paragraph",
            plainText: "Conflict-free replicated data types (CRDTs) make it practical to merge offline edits cleanly when devices reconnect—giving readers the calm permanence of local files with the convenience of modern cloud sync."
        )
    ]

    public static let practicalTypographyBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "typo_0",
            position: 0,
            blockType: "paragraph",
            plainText: "Typography is the visual component of the written word. A text is a sequence of words. A text stays the same sequence of words whether it is rendered in a carefully set serif book or a hurried wall of unformatted plain text—yet the reader's attention and comprehension change dramatically."
        ),
        ContentBlock(
            locatorID: "typo_1",
            position: 1,
            blockType: "paragraph",
            plainText: "Good typography is measured by how well it reinforces the meaning of the text, not by some abstract scale of merit. Typographic choices that work for one document won't necessarily work for another."
        ),
        ContentBlock(
            locatorID: "typo_2",
            position: 2,
            blockType: "paragraph",
            plainText: "Line length, line spacing, and point size work together as a system. Aim for 45 to 90 characters per line and generous vertical breathing room so the eye glides effortlessly from the end of one line to the start of the next."
        ),
        ContentBlock(
            locatorID: "typo_3",
            position: 3,
            blockType: "paragraph",
            plainText: "When typography is done well, it disappears. The reader forgets the interface and enters an uninterrupted conversation with the author's ideas."
        )
    ]

    public static let modernLibraryBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "wip_lib_0",
            position: 0,
            blockType: "paragraph",
            plainText: "Before the nineteenth century, most libraries were locked rooms for scholars and patrons—places where books were chained to lecterns or fetched one by one by a clerk behind a rail."
        ),
        ContentBlock(
            locatorID: "wip_lib_1",
            position: 1,
            blockType: "paragraph",
            plainText: "The invention of the modern public library required far more than generous philanthropy. It took open stacks, standardized catalog cards, durable bindings, and electric lighting to turn reading into an everyday civic habit."
        ),
        ContentBlock(
            locatorID: "wip_lib_2",
            position: 2,
            blockType: "paragraph",
            plainText: "When readers were finally allowed to browse shelves directly, serendipity entered the architecture of knowledge. Walking past neighboring titles let curiosity bridge disciplines that no rigid index could anticipate."
        ),
        ContentBlock(
            locatorID: "wip_lib_3",
            position: 3,
            blockType: "blockquote",
            plainText: "A great library is not merely a warehouse of answers; it is a quiet physical instrument for discovering better questions."
        ),
        ContentBlock(
            locatorID: "wip_lib_4",
            position: 4,
            blockType: "paragraph",
            plainText: "Today's digital reading tools inherit the same design tension: how to pair effortless search and global reach with the unhurried calm and browsable serendipity of a well-tended reading room."
        )
    ]

    public static let quantaWorldModelsBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "quanta_wm_0",
            position: 0,
            blockType: "paragraph",
            plainText: "For years, skeptics argued that large language models were nothing more than statistical parrots—memorizing surface correlations between words without constructing any coherent model of the underlying reality those words describe."
        ),
        ContentBlock(
            locatorID: "quanta_wm_1",
            position: 1,
            blockType: "paragraph",
            plainText: "A wave of experiments in mechanistic interpretability has complicated that picture. When researchers trained a transformer solely on sequences of legal Othello moves, linear probes inside its middle layers revealed an explicit representation of the entire eight-by-eight board state."
        ),
        ContentBlock(
            locatorID: "quanta_wm_2",
            position: 2,
            blockType: "paragraph",
            plainText: "Even more striking, when scientists intervened directly on those internal activations to flip a single square, the model immediately adjusted its subsequent move predictions as if the physical board had changed."
        ),
        ContentBlock(
            locatorID: "quanta_wm_3",
            position: 3,
            blockType: "blockquote",
            plainText: "Compression and prediction under tight constraints naturally reward discovering the latent geometry of the world."
        ),
        ContentBlock(
            locatorID: "quanta_wm_4",
            position: 4,
            blockType: "paragraph",
            plainText: "Similar linear structures have since been uncovered for geographic coordinates, historical timelines, and factual consistency—opening a new empirical window into how neural networks generalize."
        )
    ]

    public static let aeonDeepAttentionBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "aeon_att_0",
            position: 0,
            blockType: "paragraph",
            plainText: "We tend to speak about attention as if it were a private muscle: either you possess enough discipline to stay with a difficult text, or you succumb to distraction. That moralized framing misses how deeply human cognition leans on its surrounding environment."
        ),
        ContentBlock(
            locatorID: "aeon_att_1",
            position: 1,
            blockType: "paragraph",
            plainText: "Historians of reading point out that silent, sustained contemplation was never purely internal. Monastic libraries, margins wide enough for glosses, and the physical cadence of turning pages all acted as external scaffolding that gently invited the mind to linger."
        ),
        ContentBlock(
            locatorID: "aeon_att_2",
            position: 2,
            blockType: "paragraph",
            plainText: "Modern feeds invert that architecture. Infinite scroll removes natural stopping cues; red notification badges hijack our orienting reflex; algorithmic ranking rewards immediate emotional arousal over slow comprehension."
        ),
        ContentBlock(
            locatorID: "aeon_att_3",
            position: 3,
            blockType: "blockquote",
            plainText: "Attention is not merely what we force ourselves to look at; it is what a well-crafted environment makes effortless to care about."
        ),
        ContentBlock(
            locatorID: "aeon_att_4",
            position: 4,
            blockType: "paragraph",
            plainText: "Reclaiming deep attention begins with designing calmer digital rooms—spaces where typography breathes, feeds stay out of sight, and a single essay can unfold at human speed."
        )
    ]

    public static let whyBooksDontWorkBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "matuschak_0",
            position: 0,
            blockType: "paragraph",
            plainText: "I've read hundreds of non-fiction books, and if I'm honest, I can recall only a tiny fraction of what was inside them. When I ask thoughtful friends what they remember from a book they praised six months ago, they usually offer a vague two-sentence theme and a single memorable anecdote."
        ),
        ContentBlock(
            locatorID: "matuschak_1",
            position: 1,
            blockType: "paragraph",
            plainText: "Books follow the transmission model of lectures: an author organizes complex mental structures into a linear stream of prose, and the reader passively absorbs that stream from page one to the end. Cognitive science shows that passive exposure creates an illusion of fluency even as details evaporate within days."
        ),
        ContentBlock(
            locatorID: "matuschak_2",
            position: 2,
            blockType: "blockquote",
            plainText: "Reading a book is like listening to a very long, unusually eloquent lecture: it can inspire you and reshape your taste, but without active retrieval it rarely rewires how you think."
        ),
        ContentBlock(
            locatorID: "matuschak_3",
            position: 3,
            blockType: "paragraph",
            plainText: "True mastery requires grappling with ideas over time. When learners reconstruct an argument from memory, test edge cases, and revisit concepts on an expanding schedule, retention jumps dramatically."
        ),
        ContentBlock(
            locatorID: "matuschak_4",
            position: 4,
            blockType: "paragraph",
            plainText: "Books remain extraordinary vessels for sustained nuance and intellectual companionship. The opportunity for modern reading software is to weave reflection, margin questions, and active review directly into the calm rhythm of long-form reading."
        )
    ]

    public static let topPicksCards: [DiscoverCardItem] = [
        DiscoverCardItem(
            id: "curated-modern-library",
            articleID: "wip-modern-library-2024",
            canonicalURL: "https://worksinprogress.co/issue/the-making-of-the-modern-library/",
            sourceName: "Works in Progress",
            sourceDomain: "worksinprogress.co",
            authors: ["Works in Progress"],
            title: "The Making of the Modern Library",
            summary: "How open stacks, standardized catalogs, and quiet reading rooms transformed books from locked curiosities into everyday civic infrastructure.",
            detectedLanguage: "en",
            translatedTitle: "现代图书馆的诞生",
            translatedSummary: "开架书库、标准化目录与宁静的阅览室如何将书籍从上锁的藏品转变为日常公共基础设施。",
            readingTimeMinutes: 16,
            coverImageURL: "https://images.unsplash.com/photo-1507842217343-583bb7270b66?auto=format&fit=crop&w=900&q=80",
            editorialTone: .terracotta,
            topics: ["History of Ideas", "Libraries"],
            reasonKind: .editorialPick,
            reasonLabel: "History of Ideas",
            publishedAt: makeDate(year: 2024, month: 9, day: 12),
            blocks: modernLibraryBlocks
        ),
        DiscoverCardItem(
            id: "curated-quanta-world-models",
            articleID: "art-quanta-world-models",
            canonicalURL: "https://www.quantamagazine.org/how-ai-models-develop-internal-world-representations/",
            sourceName: "Quanta Magazine",
            sourceDomain: "quantamagazine.org",
            authors: ["Quanta Magazine"],
            title: "How AI Models Develop Internal World Representations",
            summary: "Mechanistic interpretability experiments reveal that neural networks trained only to predict the next token spontaneously assemble internal maps of space, time, and rules.",
            detectedLanguage: "en",
            translatedTitle: "AI 模型如何形成内部世界表征",
            translatedSummary: "机制可解释性实验揭示，仅以预测下一个词元为目标训练的神经网络，会自发构建关于空间、时间与规则的内部地图。",
            readingTimeMinutes: 12,
            coverImageURL: "https://images.unsplash.com/photo-1518770660439-4636190af475?auto=format&fit=crop&w=900&q=80",
            editorialTone: .navy,
            topics: ["Science & AI", "Interpretability"],
            reasonKind: .editorialPick,
            reasonLabel: "Science & AI",
            publishedAt: makeDate(year: 2025, month: 2, day: 18),
            blocks: quantaWorldModelsBlocks
        ),
        DiscoverCardItem(
            id: "curated-aeon-deep-attention",
            articleID: "art-aeon-deep-attention",
            canonicalURL: "https://aeon.co/essays/the-architecture-of-deep-attention",
            sourceName: "Aeon",
            sourceDomain: "aeon.co",
            authors: ["Aeon"],
            title: "The Architecture of Deep Attention",
            summary: "Sustained attention is not a solitary act of willpower—it is an ecological relationship shaped by the quiet rooms and rhythms we build around our minds.",
            detectedLanguage: "en",
            translatedTitle: "深度注意力的架构",
            translatedSummary: "持久的专注并非孤立的意志力考验，而是由我们为心智搭建的安静空间与阅读节律所塑造的生态关系。",
            readingTimeMinutes: 11,
            coverImageURL: "https://images.unsplash.com/photo-1470071459604-3b5ec3a7fe05?auto=format&fit=crop&w=900&q=80",
            editorialTone: .sage,
            topics: ["Philosophy", "Focus"],
            reasonKind: .becauseYouRead,
            reasonLabel: "Based on your history",
            publishedAt: makeDate(year: 2025, month: 1, day: 24),
            blocks: aeonDeepAttentionBlocks
        )
    ]

    public static let staffPickCard: DiscoverCardItem = DiscoverCardItem(
        id: "curated-staff-pick-books",
        articleID: "art-matuschak-books",
        canonicalURL: "https://andymatuschak.org/books/",
        sourceName: "Andy Matuschak",
        sourceDomain: "andymatuschak.org",
        authors: ["Andy Matuschak"],
        title: "Why Books Don't Work",
        summary: "People seem to retain remarkably little from non-fiction books they read. What if the passive lecture model of reading is the bottleneck—and how can active mediums help ideas stick?",
        detectedLanguage: "en",
        translatedTitle: "为什么书本并不奏效",
        translatedSummary: "人们从非虚构书籍中记住的内容往往少得惊人。如果被动传授的阅读媒介本身就是瓶颈，主动阅读工具该如何让思想真正留存？",
        readingTimeMinutes: 18,
        coverImageURL: "https://images.unsplash.com/photo-1519681393784-d120267933ba?auto=format&fit=crop&w=1000&q=80",
        editorialTone: .sage,
        topics: ["Learning", "Reading"],
        reasonKind: .editorialPick,
        reasonLabel: "Staff Pick",
        publishedAt: makeDate(year: 2024, month: 4, day: 12),
        blocks: whyBooksDontWorkBlocks
    )

    public static let becauseYouReadCards: [DiscoverCardItem] = [
        DiscoverCardItem(
            id: "curated-as-we-may-think",
            articleID: "bush-1945",
            canonicalURL: "https://www.theatlantic.com/magazine/archive/1945/07/as-we-may-think/303881/",
            sourceName: "The Atlantic",
            sourceDomain: "theatlantic.com",
            authors: ["Vannevar Bush"],
            title: "As We May Think",
            summary: "Consider a future device for individual use, a mechanized private file and library—the memex—operating by associative trails.",
            detectedLanguage: "en",
            translatedTitle: "诚如所思",
            translatedSummary: "设想一种供个人使用的机械化私人图书馆 Memex，它像人脑一样通过联想轨迹检索知识。",
            readingTimeMinutes: 22,
            coverImageURL: "https://images.unsplash.com/photo-1481627834876-b7833e8f5570?auto=format&fit=crop&w=900&q=80",
            editorialTone: .warmPaper,
            topics: ["Ideas Worth Knowing", "History"],
            reasonKind: .timelessClassic,
            reasonLabel: "Ideas Worth Knowing",
            publishedAt: makeDate(year: 1945, month: 7, day: 1),
            blocks: asWeMayThinkBlocks
        ),
        DiscoverCardItem(
            id: "curated-local-first",
            articleID: "inkandswitch-local-first",
            canonicalURL: "https://www.inkandswitch.com/local-first/",
            sourceName: "Ink & Switch",
            sourceDomain: "inkandswitch.com",
            authors: ["Martin Kleppmann", "Adam Wiggins"],
            title: "Local-First Software",
            summary: "You own your data, in spite of the cloud. Seven ideals for software that stays instantaneous offline and syncs cleanly across devices.",
            detectedLanguage: "en",
            translatedTitle: "本地优先软件",
            translatedSummary: "即便在云时代，你也应真正拥有自己的数据：七项本地优先软件设计原则。",
            readingTimeMinutes: 18,
            coverImageURL: "https://images.unsplash.com/photo-1518770660439-4636190af475?auto=format&fit=crop&w=900&q=80",
            editorialTone: .slate,
            topics: ["Technology & Craft", "Software"],
            reasonKind: .becauseYouRead,
            reasonLabel: "Technology & Craft",
            publishedAt: makeDate(year: 2019, month: 4, day: 12),
            blocks: localFirstSoftwareBlocks
        ),
        DiscoverCardItem(
            id: "curated-practical-typography",
            articleID: "butterick-typography",
            canonicalURL: "https://practicaltypography.com/why-typography-matters.html",
            sourceName: "Practical Typography",
            sourceDomain: "practicaltypography.com",
            authors: ["Matthew Butterick"],
            title: "Why Typography Matters",
            summary: "Good typography reinforces meaning and disappears so the reader enters an uninterrupted conversation with the author's ideas.",
            detectedLanguage: "en",
            translatedTitle: "为什么排版至关重要",
            translatedSummary: "优秀的排版会强化文字的意义并隐于无形，让读者与作者的思想直接对话。",
            readingTimeMinutes: 8,
            coverImageURL: "https://images.unsplash.com/photo-1457369804613-52c61a468e7d?auto=format&fit=crop&w=900&q=80",
            editorialTone: .deepInk,
            topics: ["Technology & Craft", "Design"],
            reasonKind: .topicMatch,
            reasonLabel: "Technology & Craft",
            publishedAt: makeDate(year: 2019, month: 9, day: 5),
            blocks: practicalTypographyBlocks
        )
    ]

    public static let allCards: [DiscoverCardItem] = {
        var seen: Set<String> = []
        return (topPicksCards + becauseYouReadCards).filter { seen.insert($0.id).inserted }
    }()
}

public enum ArticleEditorialMetadata {
    public static func heroImageURL(for item: LibraryItemViewModel) -> URL? {
        if let card = DiscoverCuratedCatalog.allCards.first(where: {
            $0.canonicalURL.caseInsensitiveCompare(item.canonicalURL) == .orderedSame
                || $0.title.caseInsensitiveCompare(item.title) == .orderedSame
        }), let urlString = card.coverImageURL {
            return URL(string: urlString)
        }
        return URL(string: "https://images.unsplash.com/photo-1470071459604-3b5ec3a7fe05?auto=format&fit=crop&w=1000&q=80")
    }

    public static func heroCaption(for item: LibraryItemViewModel) -> String {
        let domain = item.sourceDomain.replacingOccurrences(of: "www.", with: "")
        return "Editorial illustration · \(item.authorsDisplay) / \(domain)"
    }

    /// Enriches short seed stub items (e.g. 3-paragraph preview) with the real extracted long-form blocks.
    public static func enrichedBlocks(for item: LibraryItemViewModel) -> [ContentBlock] {
        let nonHeadingCount = item.blocks.filter { $0.blockType != "heading" }.count
        if nonHeadingCount >= 5 {
            return item.blocks
        }
        if item.title.localizedCaseInsensitiveContains("Why Books Don't Work") {
            return DiscoverCuratedCatalog.whyBooksDontWorkBlocks
        }
        if item.title.localizedCaseInsensitiveContains("Modern Library") {
            return DiscoverCuratedCatalog.modernLibraryBlocks
        }
        if item.title.localizedCaseInsensitiveContains("Internal World Representations") {
            return DiscoverCuratedCatalog.quantaWorldModelsBlocks
        }
        if item.title.localizedCaseInsensitiveContains("Deep Attention") {
            return DiscoverCuratedCatalog.aeonDeepAttentionBlocks
        }
        if item.title.localizedCaseInsensitiveContains("Great Work") {
            return DiscoverCuratedCatalog.howToDoGreatWorkBlocks
        }
        if item.title.localizedCaseInsensitiveContains("Need to Read") {
            return DiscoverCuratedCatalog.theNeedToReadBlocks
        }
        if item.title.localizedCaseInsensitiveContains("Write-Nots") {
            return DiscoverCuratedCatalog.writesAndWriteNotsBlocks
        }
        if item.title.localizedCaseInsensitiveContains("As We May Think") {
            return DiscoverCuratedCatalog.asWeMayThinkBlocks
        }
        return item.blocks
    }

    public static func authorEssays(for authorName: String) -> [DiscoverCardItem] {
        let matching = DiscoverCuratedCatalog.allCards.filter { card in
            card.authors.contains(where: { $0.localizedCaseInsensitiveContains(authorName) })
        }
        return matching.isEmpty ? DiscoverCuratedCatalog.topPicksCards : matching
    }
}
