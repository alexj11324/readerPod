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
    public var translateDiscoverCards: Bool = true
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

    public static let lightSwatches: [ReaderTheme] = [.light, .sepia, .dawn, .paper]
    public static let darkSwatches: [ReaderTheme] = [.carbon, .pureBlack]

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
        case .paper: return Color(red: 0.94, green: 0.94, blue: 0.92)
        case .carbon: return Color(red: 0.11, green: 0.11, blue: 0.12)
        case .dark: return Color(red: 0.13, green: 0.13, blue: 0.15)
        case .pureBlack: return Color.black
        }
    }

    public func secondarySurfaceColor(for systemScheme: ColorScheme) -> Color {
        switch resolved(for: systemScheme) {
        case .light, .matchSystem: return Color(red: 0.94, green: 0.94, blue: 0.96)
        case .sepia: return Color(red: 0.91, green: 0.87, blue: 0.78)
        case .dawn: return Color(red: 0.93, green: 0.89, blue: 0.85)
        case .paper: return Color(red: 0.89, green: 0.89, blue: 0.86)
        case .carbon: return Color(red: 0.17, green: 0.17, blue: 0.19)
        case .dark: return Color(red: 0.19, green: 0.19, blue: 0.21)
        case .pureBlack: return Color(red: 0.10, green: 0.10, blue: 0.11)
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
        case .carbon, .dark, .pureBlack: return .dark
        }
    }
}

public enum ReaderFontFamily: String, CaseIterable, Identifiable, Sendable {
    case newYork = "new_york"
    case sfPro = "sf_pro"
    case pingFang = "ping_fang"
    case mono = "sf_mono"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .newYork: return "New York"
        case .sfPro: return "SF Pro"
        case .pingFang: return "PingFang"
        case .mono: return "SF Mono"
        }
    }

    public var design: Font.Design {
        switch self {
        case .newYork: return .serif
        case .sfPro, .pingFang: return .default
        case .mono: return .monospaced
        }
    }

    public func bodyFont(size: CGFloat) -> Font {
        switch self {
        case .pingFang:
            return .custom("PingFangSC-Regular", size: size, relativeTo: .body)
        default:
            return .system(size: size, weight: .regular, design: design)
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
    public var brightness: Double = 0.7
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
        // Language-agnostic fallback prefix for uncached/newly pasted articles when offline.
        switch targetLanguage {
        case .zhHans:
            return "【译文】\(block.plainText)"
        case .ja:
            return "【機械翻訳 · ja】\(block.plainText)"
        case .ko:
            return "【기계 번역 · ko】\(block.plainText)"
        case .es:
            return "[Traducción automática · es] \(block.plainText)"
        case .fr:
            return "[Traduction automatique · fr] \(block.plainText)"
        case .en:
            return block.plainText
        }
    }

    public static func translatedTitle(
        _ originalTitle: String,
        targetLanguage: SupportedLanguage
    ) -> String {
        if targetLanguage == .en { return originalTitle }
        if targetLanguage == .zhHans, let curated = curatedZhHansTitles[originalTitle] {
            return curated
        }
        return "[\(targetLanguage.shortCode)] \(originalTitle)"
    }

    private static let curatedZhHansTitles: [String: String] = [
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
    public var elapsedSeconds: Double = 0
    public var totalSeconds: Double = 0
    public var isOfflinePreviewFallback: Bool = true
    public var isExpandedPlayerPresented: Bool = false
    public var selectedVoiceName: String = "Natural"
    public var sleepTimerMinutes: Int? = nil

    public static let availableRates: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5]
    public static let availableVoices: [String] = ["Natural", "Aria", "Marcus", "Clara"]
    public static let availableSleepTimers: [Int] = [15, 30, 45, 60]

    private let synthesizer = AVSpeechSynthesizer()
    private var progressTimer: Timer?
    private var blockDurations: [Double] = []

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
        return item.blocks.filter { !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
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
               let idx = spokenBlocks.firstIndex(where: { $0.locatorID == saved }) {
                currentBlockIndex = idx
            } else {
                currentBlockIndex = 0
            }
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
        activeItem = nil
        activeLocatorID = nil
        currentBlockIndex = 0
        elapsedSeconds = 0
        totalSeconds = 0
        isExpandedPlayerPresented = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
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
        playbackRate = min(max(newRate, 0.75), 2.5)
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
        seek(to: elapsedSeconds + delta)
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
        blockDurations = spokenBlocks.map { block in
            let text = textToSpeak(for: block)
            let wordEstimate = max(4.0, Double(text.count) / 14.0)
            return wordEstimate
        }
        totalSeconds = max(1, blockDurations.reduce(0, +))
    }

    private func cumulativeDuration(before index: Int) -> Double {
        guard index > 0 else { return 0 }
        return blockDurations.prefix(min(index, blockDurations.count)).reduce(0, +)
    }

    private func speakCurrentBlock() {
        guard currentBlockIndex < spokenBlocks.count else {
            isPlaying = false
            stopProgressTimer()
            return
        }
        let block = spokenBlocks[currentBlockIndex]
        activeLocatorID = block.locatorID
        elapsedSeconds = cumulativeDuration(before: currentBlockIndex)

        let text = textToSpeak(for: block)
        let utterance = AVSpeechUtterance(string: text)
        let localeID = audioMode == .translated ? targetLanguage.speechLocaleIdentifier : "en-US"
        utterance.voice = AVSpeechSynthesisVoice(language: localeID)
        // Map 0.75x–2.5x onto AVSpeechUtterance rate scale.
        let baseRate = Double(AVSpeechUtteranceDefaultSpeechRate)
        let mapped = Float(min(max(baseRate * playbackRate, Double(AVSpeechUtteranceMinimumSpeechRate)), Double(AVSpeechUtteranceMaximumSpeechRate)))
        utterance.rate = mapped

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
        didFinish utterance: AVSpeechUtterance
    ) {
        Task { @MainActor in
            guard self.isPlaying else { return }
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
        let candidateBlocks: [ContentBlock] = {
            if let selectedBlock {
                let others = item.blocks.filter { $0.locatorID != selectedBlock.locatorID && $0.blockType != "heading" }
                return [selectedBlock] + Array(others.prefix(1))
            }
            return Array(item.blocks.filter { $0.blockType != "heading" }.prefix(2))
        }()

        let rawCitations = candidateBlocks.enumerated().map { idx, block in
            CoReaderCitation(
                index: idx + 1,
                locatorID: block.locatorID,
                quotedSnippet: String(block.plainText.prefix(110)),
                verified: true
            )
        }
        let (verified, stripped) = verifyCitations(rawCitations, validBlocks: item.blocks)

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
