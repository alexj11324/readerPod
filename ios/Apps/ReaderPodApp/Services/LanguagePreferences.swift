import Foundation
import NaturalLanguage
import Observation
import ReaderPodCore

public typealias TranslationLanguage = SupportedLanguage
public typealias ArticleLanguageCode = String

/// Controls which language Folio uses for Article Summaries and Related Questions.
public enum FolioSummaryLanguageMode: Equatable, Hashable, Sendable {
    case myLanguage
    case matchArticle
    case pinned(TranslationLanguage)

    private static let myLanguageRaw = "my_language"
    private static let matchArticleRaw = "match_article"
    private static let pinnedPrefix = "pinned:"

    public var storageValue: String {
        switch self {
        case .myLanguage:
            return Self.myLanguageRaw
        case .matchArticle:
            return Self.matchArticleRaw
        case .pinned(let language):
            return "\(Self.pinnedPrefix)\(language.rawValue)"
        }
    }

    public init(storageValue: String) {
        if storageValue == Self.matchArticleRaw {
            self = .matchArticle
        } else if storageValue.hasPrefix(Self.pinnedPrefix) {
            let rawCode = String(storageValue.dropFirst(Self.pinnedPrefix.count))
            if let language = TranslationLanguage(rawValue: rawCode) {
                self = .pinned(language)
                return
            }
            self = .myLanguage
        } else {
            self = .myLanguage
        }
    }
}

/// Single source of truth for offline article language detection, unified preferred reading
/// language, per-source-language Auto-Translate toggles, and Folio Summary language selection.
@Observable
@MainActor
public final class LanguagePreferences {
    public static let shared = LanguagePreferences()

    private static let preferredReadingLanguageKey = "readerpod.lang.preferredReadingLanguage.v1"
    private static let followsSystemLanguageKey = "readerpod.lang.followsSystemLanguage.v1"
    private static let folioSummaryLanguageModeKey = "readerpod.lang.folioSummaryLanguageMode.v1"
    private static let feedDiscoveryLanguagesKey = "readerpod.feeds.discoveryLanguages.v1"
    private static let feedDiscoveryShowAllKey = "readerpod.feeds.discoveryShowAllLanguages.v1"
    private nonisolated static let autoTranslateKeyPrefix = "readerpod.lang.autoTranslate."

    /// Primary curated feed discovery languages surfaced at the top of `FeedLanguagesPickerSheet`.
    public nonisolated static let primaryFeedDiscoveryLanguages: [String] = [
        "en", "zh-Hans", "zh-Hant", "ja", "ko",
        "es", "fr", "de", "pt", "ru", "ar", "it"
    ]

    private let defaults: UserDefaults

    /// When `true`, `preferredReadingLanguage` dynamically follows `Locale.preferredLanguages`.
    public var followsSystemLanguage: Bool {
        didSet {
            guard followsSystemLanguage != oldValue else { return }
            defaults.set(followsSystemLanguage, forKey: Self.followsSystemLanguageKey)
            if followsSystemLanguage {
                preferredReadingLanguage = Self.defaultPreferredLanguage()
            }
        }
    }

    /// Unified preferred reading language — automatically initialized from `Locale.preferredLanguages`
    /// so users get their native language with zero first-time setup.
    public var preferredReadingLanguage: TranslationLanguage {
        didSet {
            guard preferredReadingLanguage != oldValue else { return }
            defaults.set(preferredReadingLanguage.rawValue, forKey: Self.preferredReadingLanguageKey)
        }
    }

    /// Language policy for Folio Summaries & Related Questions (`.myLanguage` by default).
    public var folioSummaryLanguageMode: FolioSummaryLanguageMode {
        didSet {
            guard folioSummaryLanguageMode != oldValue else { return }
            defaults.set(folioSummaryLanguageMode.storageValue, forKey: Self.folioSummaryLanguageModeKey)
        }
    }

    /// Multi-select ordered BCP-47 language codes used to filter RSS & RSSHub discovery
    /// (stored as a compact scalar CSV < 200 bytes in UserDefaults — AGENTS.md D3 compliant).
    public var feedDiscoveryLanguages: [String] {
        didSet {
            let normalized = Self.sanitizeDiscoveryLanguages(feedDiscoveryLanguages)
            if normalized != feedDiscoveryLanguages {
                feedDiscoveryLanguages = normalized
                return
            }
            guard normalized != oldValue else { return }
            defaults.set(normalized.joined(separator: ","), forKey: Self.feedDiscoveryLanguagesKey)
        }
    }

    /// When `true`, feed discovery shows feeds across all languages regardless of `feedDiscoveryLanguages`.
    public var feedDiscoveryShowAllLanguages: Bool {
        didSet {
            guard feedDiscoveryShowAllLanguages != oldValue else { return }
            defaults.set(feedDiscoveryShowAllLanguages, forKey: Self.feedDiscoveryShowAllKey)
        }
    }

    /// Lightweight observation counter bumped whenever any per-source-language Auto-Translate
    /// scalar key changes so SwiftUI views update immediately.
    private var autoTranslateVersion: Int = 0

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let storedFollowsSystem = defaults.object(forKey: Self.followsSystemLanguageKey) as? Bool
        if let storedLang = defaults.string(forKey: Self.preferredReadingLanguageKey),
           let parsed = TranslationLanguage(rawValue: storedLang) {
            let followSystem = storedFollowsSystem ?? false
            self.followsSystemLanguage = followSystem
            self.preferredReadingLanguage = followSystem ? Self.defaultPreferredLanguage() : parsed
        } else {
            self.followsSystemLanguage = storedFollowsSystem ?? true
            self.preferredReadingLanguage = Self.defaultPreferredLanguage()
        }

        if let storedMode = defaults.string(forKey: Self.folioSummaryLanguageModeKey) {
            self.folioSummaryLanguageMode = FolioSummaryLanguageMode(storageValue: storedMode)
        } else {
            self.folioSummaryLanguageMode = .myLanguage
        }

        if let storedCSV = defaults.string(forKey: Self.feedDiscoveryLanguagesKey) {
            let parsed = Self.sanitizeDiscoveryLanguages(
                storedCSV.split(separator: ",").map(String.init)
            )
            self.feedDiscoveryLanguages = parsed.isEmpty ? Self.defaultFeedDiscoveryLanguages() : parsed
        } else {
            self.feedDiscoveryLanguages = Self.defaultFeedDiscoveryLanguages()
        }
        self.feedDiscoveryShowAllLanguages = defaults.bool(forKey: Self.feedDiscoveryShowAllKey)
    }

    // MARK: - Multi-Language Feed Discovery Selection

    /// Smart default feed discovery languages derived from `Locale.preferredLanguages`.
    /// Non-English devices default to `[nativeLanguage, "en"]`; English devices default to `["en"]`.
    public nonisolated static func defaultFeedDiscoveryLanguages(
        from preferredLocales: [String] = Locale.preferredLanguages
    ) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for identifier in preferredLocales.prefix(3) {
            let code = normalizeLanguageCode(identifier)
            guard !code.isEmpty, code != "und" else { continue }
            if seen.insert(code).inserted {
                result.append(code)
            }
        }
        if result.isEmpty {
            result = ["en"]
        } else if !seen.contains("en") {
            result.append("en")
        }
        return Array(result.prefix(4))
    }

    public nonisolated static func sanitizeDiscoveryLanguages(_ raw: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for item in raw {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let code = normalizeLanguageCode(trimmed)
            guard !code.isEmpty, code != "und", seen.insert(code).inserted else { continue }
            result.append(code)
            if result.count >= 24 { break }
        }
        return result
    }

    /// Toggles a language in `feedDiscoveryLanguages`. Automatically exits "All Languages" mode.
    public func toggleFeedDiscoveryLanguage(_ code: String) {
        let normalized = Self.normalizeLanguageCode(code)
        guard !normalized.isEmpty else { return }
        if feedDiscoveryShowAllLanguages {
            feedDiscoveryShowAllLanguages = false
            feedDiscoveryLanguages = [normalized]
            return
        }
        if let idx = feedDiscoveryLanguages.firstIndex(of: normalized) {
            if feedDiscoveryLanguages.count > 1 {
                feedDiscoveryLanguages.remove(at: idx)
            } else {
                // Deselecting the last active language falls back to All Languages.
                feedDiscoveryShowAllLanguages = true
            }
        } else {
            feedDiscoveryLanguages.append(normalized)
        }
    }

    /// Adds a custom ISO-639 language code and ensures it is active in discovery filtering.
    public func addFeedDiscoveryLanguage(_ code: String) {
        let normalized = Self.normalizeLanguageCode(code)
        guard !normalized.isEmpty else { return }
        feedDiscoveryShowAllLanguages = false
        if !feedDiscoveryLanguages.contains(normalized) {
            feedDiscoveryLanguages.append(normalized)
        }
    }

    /// Compact label for the 1-tap language pill in `AddSourcesView` and `InboxListView` Trending header.
    public var feedDiscoveryPillLabel: String {
        if feedDiscoveryShowAllLanguages || feedDiscoveryLanguages.isEmpty {
            return "All"
        }
        let shortNames = feedDiscoveryLanguages.prefix(2).map(Self.shortDisplayName(for:))
        if feedDiscoveryLanguages.count > 2 {
            return "\(shortNames.joined(separator: " · ")) +\(feedDiscoveryLanguages.count - 2)"
        }
        return shortNames.joined(separator: " · ")
    }

    /// Active language filter list passed to `FeedDirectoryService` (`nil` means all languages).
    public var activeFeedDiscoveryFilterCodes: [String]? {
        if feedDiscoveryShowAllLanguages || feedDiscoveryLanguages.isEmpty {
            return nil
        }
        return feedDiscoveryLanguages
    }

    /// Compact native badge label for language pills & multi-language feed rows.
    public nonisolated static func shortDisplayName(for code: ArticleLanguageCode) -> String {
        let normalized = normalizeLanguageCode(code)
        switch normalized {
        case "zh-Hans": return "简体中文"
        case "zh-Hant": return "繁體中文"
        case "en": return "EN"
        case "ja": return "日本語"
        case "ko": return "한국어"
        case "es": return "ES"
        case "fr": return "FR"
        case "de": return "DE"
        case "pt": return "PT"
        case "ru": return "RU"
        case "ar": return "العربية"
        case "it": return "IT"
        default:
            return normalized.uppercased()
        }
    }

    // MARK: - Offline Article Language Detection (~1ms via NaturalLanguage)

    /// Detects the dominant language of an article offline using Apple's `NLLanguageRecognizer`.
    /// Distinguishes `"zh-Hans"`, `"zh-Hant"`, `"en"`, `"ja"`, `"ko"`, `"fr"`, `"de"`, `"es"`, etc.
    public nonisolated static func detectArticleLanguage(
        title: String,
        blocks: [ContentBlock]
    ) -> ArticleLanguageCode {
        var parts: [String] = []
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            parts.append(trimmedTitle)
        }

        var charBudget = trimmedTitle.count
        let maxSampleChars = 1200
        var proseCount = 0

        for block in blocks where proseCount < 6 && charBudget < maxSampleChars {
            guard block.blockType != "code",
                  block.blockType != "table",
                  block.blockType != "formula",
                  block.blockType != "divider",
                  block.blockType != "image",
                  block.blockType != "video" else {
                continue
            }
            let text = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let remaining = maxSampleChars - charBudget
            parts.append(String(text.prefix(remaining)))
            charBudget += min(text.count, remaining)
            proseCount += 1
        }

        let sample = parts.joined(separator: "\n")
        return detectLanguage(from: sample)
    }

    /// Convenience instance forwarding for callers holding `LanguagePreferences.shared`.
    public func detectArticleLanguage(
        title: String,
        blocks: [ContentBlock]
    ) -> ArticleLanguageCode {
        Self.detectArticleLanguage(title: title, blocks: blocks)
    }

    /// Detects the dominant language of a raw text sample offline using `NLLanguageRecognizer`.
    public nonisolated static func detectLanguage(from text: String) -> ArticleLanguageCode {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "en" }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(trimmed.prefix(1200)))
        guard let dominant = recognizer.dominantLanguage, dominant != .undetermined else {
            return "en"
        }
        return mapNLLanguage(dominant)
    }

    // MARK: - Translation & Auto-Translate Policy

    /// Returns `false` when the article is already written in the user's preferred reading language
    /// so we never surface a pointless translate button.
    public func shouldOfferTranslation(articleLanguage: ArticleLanguageCode) -> Bool {
        Self.needsTranslation(from: articleLanguage, to: preferredReadingLanguage)
    }

    /// Returns whether translating from `articleLanguage` into `targetLanguage` is meaningful.
    public nonisolated static func needsTranslation(
        from articleLanguage: ArticleLanguageCode,
        to targetLanguage: TranslationLanguage
    ) -> Bool {
        let normalized = normalizeLanguageCode(articleLanguage)
        guard !normalized.isEmpty, normalized != "und" else { return false }
        return normalized != targetLanguage.rawValue
    }

    /// Returns whether Auto-Translate is enabled for articles in `sourceLang`.
    public func isAutoTranslateEnabled(for sourceLang: String) -> Bool {
        _ = autoTranslateVersion
        let normalized = Self.normalizeLanguageCode(sourceLang)
        guard !normalized.isEmpty else { return false }
        return defaults.bool(forKey: Self.autoTranslateKey(for: normalized))
    }

    /// Persists the per-source-language Auto-Translate toggle as a tiny scalar `Bool` in `UserDefaults`.
    public func setAutoTranslate(_ enabled: Bool, for sourceLang: String) {
        let normalized = Self.normalizeLanguageCode(sourceLang)
        guard !normalized.isEmpty else { return }
        defaults.set(enabled, forKey: Self.autoTranslateKey(for: normalized))
        autoTranslateVersion &+= 1
    }

    /// Returns `true` only when the article is in a foreign language AND Auto-Translate is enabled for it.
    public func shouldAutoTranslate(articleLanguage: ArticleLanguageCode) -> Bool {
        shouldOfferTranslation(articleLanguage: articleLanguage)
            && isAutoTranslateEnabled(for: articleLanguage)
    }

    // MARK: - Folio Summary Language Resolution

    /// Resolves the output language for Folio Summaries and Related Questions according to
    /// `folioSummaryLanguageMode` (`.myLanguage`, `.matchArticle`, or `.pinned`).
    public func resolvedSummaryLanguage(articleLanguage: ArticleLanguageCode) -> TranslationLanguage {
        switch folioSummaryLanguageMode {
        case .myLanguage:
            return preferredReadingLanguage
        case .matchArticle:
            return Self.supportedLanguage(for: articleLanguage) ?? preferredReadingLanguage
        case .pinned(let language):
            return language
        }
    }

    // MARK: - Language Code Helpers

    /// Infers the default preferred reading language from `Locale.preferredLanguages`.
    public nonisolated static func defaultPreferredLanguage(
        from preferredLocales: [String] = Locale.preferredLanguages
    ) -> TranslationLanguage {
        for identifier in preferredLocales {
            let normalized = normalizeLanguageCode(identifier)
            if let supported = supportedLanguage(for: normalized) {
                return supported
            }
        }
        return .en
    }

    /// Maps an `ArticleLanguageCode` to a `TranslationLanguage` when supported.
    public nonisolated static func supportedLanguage(for code: ArticleLanguageCode) -> TranslationLanguage? {
        switch normalizeLanguageCode(code) {
        case "zh-Hans", "zh-Hant", "zh":
            return .zhHans
        case "en":
            return .en
        case "ja":
            return .ja
        case "ko":
            return .ko
        case "es":
            return .es
        case "fr":
            return .fr
        default:
            return nil
        }
    }

    /// Returns a clean native display name for an `ArticleLanguageCode` (e.g., `"English"`, `"简体中文"`, `"Deutsch"`).
    public nonisolated static func displayName(for code: ArticleLanguageCode) -> String {
        let normalized = normalizeLanguageCode(code)
        switch normalized {
        case "zh-Hans": return "简体中文"
        case "zh-Hant": return "繁體中文"
        case "en": return "English"
        case "ja": return "日本語"
        case "ko": return "한국어"
        case "fr": return "Français"
        case "de": return "Deutsch"
        case "es": return "Español"
        case "pt": return "Português"
        case "ru": return "Русский"
        case "ar": return "العربية"
        case "it": return "Italiano"
        default:
            let native = Locale(identifier: normalized).localizedString(forLanguageCode: normalized)
            let fallback = Locale.current.localizedString(forIdentifier: normalized)
            return (native ?? fallback)?.capitalized ?? normalized.uppercased()
        }
    }

    /// Normalizes BCP-47 locale/language tags into canonical `ArticleLanguageCode` values.
    public nonisolated static func normalizeLanguageCode(_ raw: String) -> ArticleLanguageCode {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
        guard !cleaned.isEmpty else { return "en" }

        let lower = cleaned.lowercased()
        if lower.hasPrefix("zh") {
            if lower.contains("hant") || lower.contains("-tw") || lower.contains("-hk") || lower.contains("-mo") {
                return "zh-Hant"
            }
            return "zh-Hans"
        }

        let primary = lower.split(separator: "-").first.map(String.init) ?? lower
        switch primary {
        case "en", "ja", "ko", "fr", "de", "es", "pt", "it", "ru", "ar", "hi", "nl", "sv", "tr", "vi", "th":
            return primary
        default:
            return primary
        }
    }

    private nonisolated static func mapNLLanguage(_ language: NLLanguage) -> ArticleLanguageCode {
        switch language {
        case .simplifiedChinese:
            return "zh-Hans"
        case .traditionalChinese:
            return "zh-Hant"
        case .english:
            return "en"
        case .japanese:
            return "ja"
        case .korean:
            return "ko"
        case .french:
            return "fr"
        case .german:
            return "de"
        case .spanish:
            return "es"
        default:
            return normalizeLanguageCode(language.rawValue)
        }
    }

    private nonisolated static func autoTranslateKey(for normalizedCode: ArticleLanguageCode) -> String {
        "\(autoTranslateKeyPrefix)\(normalizedCode)"
    }
}
