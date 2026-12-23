import ReaderPodCore
import SwiftUI

/// Single source of truth unifying Settings' global opt-in Auto-Translate toggle (`false` by default),
/// per-source-language overrides (including explicit opt-outs), and the user's preferred translation layout
/// (`"bilingual"` vs `"fullTranslation"`).
@MainActor
public enum ReaderTranslationPolicy {
    public static let preferredLayoutDefaultsKey = "readerpod.reader.preferredTranslationLayout"
    public static let disabledAutoTranslateLanguagesKey = "readerpod.lang.disabledAutoTranslateLanguages"
    public static let enabledAutoTranslateLanguagesKey = "readerpod.lang.enabledAutoTranslateLanguages"
    public static let bilingualStorageValue = "bilingual"
    public static let fullTranslationStorageValue = "fullTranslation"

    public static var preferredTranslationLayout: ReaderLanguageMode {
        let defaults = UserDefaults.standard
        if let raw = defaults.string(forKey: preferredLayoutDefaultsKey) {
            return decodeLayout(raw)
        }
        if let legacy = defaults.string(forKey: "readerpod.reader.defaultMode"),
           legacy == fullTranslationStorageValue
            || legacy == ReaderLanguageMode.fullTranslation.rawValue
            || legacy == "translated" {
            return .fullTranslation
        }
        return .bilingual
    }

    public static func decodeLayout(_ raw: String) -> ReaderLanguageMode {
        if raw == fullTranslationStorageValue
            || raw == ReaderLanguageMode.fullTranslation.rawValue
            || raw == "translated" {
            return .fullTranslation
        }
        return .bilingual
    }

    public static func storageValue(for mode: ReaderLanguageMode) -> String {
        mode == .fullTranslation ? fullTranslationStorageValue : bilingualStorageValue
    }

    public static func setPreferredTranslationLayout(_ mode: ReaderLanguageMode) {
        guard mode == .bilingual || mode == .fullTranslation else { return }
        UserDefaults.standard.set(storageValue(for: mode), forKey: preferredLayoutDefaultsKey)
    }

    public static var disabledAutoTranslateLanguages: Set<String> {
        let list = UserDefaults.standard.stringArray(forKey: disabledAutoTranslateLanguagesKey) ?? []
        return Set(list.map { LanguagePreferences.normalizeLanguageCode($0) })
    }

    public static var enabledAutoTranslateLanguages: Set<String> {
        let list = UserDefaults.standard.stringArray(forKey: enabledAutoTranslateLanguagesKey) ?? []
        return Set(list.map { LanguagePreferences.normalizeLanguageCode($0) })
    }

    public static func isAutoTranslateEffective(
        for articleLanguage: ArticleLanguageCode,
        globalAutoTranslate: Bool
    ) -> Bool {
        let normalized = LanguagePreferences.normalizeLanguageCode(articleLanguage)
        guard !normalized.isEmpty, normalized != "und" else { return false }
        // Read LanguagePreferences.shared so @Observable invalidates SwiftUI menus on toggle.
        let legacyEnabled = LanguagePreferences.shared.isAutoTranslateEnabled(for: normalized)
        if disabledAutoTranslateLanguages.contains(normalized) {
            return false
        }
        if enabledAutoTranslateLanguages.contains(normalized) || legacyEnabled {
            return true
        }
        return globalAutoTranslate
    }

    public static func setAutoTranslate(_ enabled: Bool, for articleLanguage: ArticleLanguageCode) {
        let normalized = LanguagePreferences.normalizeLanguageCode(articleLanguage)
        guard !normalized.isEmpty, normalized != "und" else { return }
        var disabled = disabledAutoTranslateLanguages
        var enabledSet = enabledAutoTranslateLanguages
        if enabled {
            disabled.remove(normalized)
            enabledSet.insert(normalized)
        } else {
            enabledSet.remove(normalized)
            disabled.insert(normalized)
        }
        let defaults = UserDefaults.standard
        defaults.set(Array(disabled).sorted(), forKey: disabledAutoTranslateLanguagesKey)
        defaults.set(Array(enabledSet).sorted(), forKey: enabledAutoTranslateLanguagesKey)
        LanguagePreferences.shared.setAutoTranslate(enabled, for: normalized)
    }

    public static func clearPerLanguageOverrides() {
        let defaults = UserDefaults.standard
        let affected = disabledAutoTranslateLanguages.union(enabledAutoTranslateLanguages)
        defaults.removeObject(forKey: disabledAutoTranslateLanguagesKey)
        defaults.removeObject(forKey: enabledAutoTranslateLanguagesKey)
        for code in affected {
            LanguagePreferences.shared.setAutoTranslate(false, for: code)
        }
        for lang in SupportedLanguage.allCases where LanguagePreferences.shared.isAutoTranslateEnabled(for: lang.rawValue) {
            LanguagePreferences.shared.setAutoTranslate(false, for: lang.rawValue)
        }
    }

    /// Network translation generation is valid only when authorized by an explicit user action
    /// (tapping Translate/Retry/layout/target language) or an explicit opt-in Auto-Translate preference
    /// on foreground article open. Unapproved display modes or background syncs must never start generation.
    public static func allowsTranslationGenerationRequest(
        translationGenerationApproved: Bool,
        languageMode: ReaderLanguageMode,
        needsTranslation: Bool
    ) -> Bool {
        translationGenerationApproved
            && (languageMode == .bilingual || languageMode == .fullTranslation)
            && needsTranslation
    }

    /// Foreground open-article translation decision governed by explicit user opt-in preferences
    /// (global `autoTranslateArticles` or per-language "Always Translate") and full-article prose gates.
    public struct OpenArticleDecision: Equatable, Sendable {
        public let displayMode: ReaderLanguageMode
        public let authorizesTranslationGeneration: Bool

        public init(displayMode: ReaderLanguageMode, authorizesTranslationGeneration: Bool) {
            self.displayMode = displayMode
            self.authorizesTranslationGeneration = authorizesTranslationGeneration
        }
    }

    public static func decodePersistedMode(_ raw: String?) -> ReaderLanguageMode? {
        guard let raw else { return nil }
        switch raw {
        case ReaderLanguageMode.original.rawValue, "original":
            return .original
        case ReaderLanguageMode.bilingual.rawValue, bilingualStorageValue:
            return .bilingual
        case ReaderLanguageMode.fullTranslation.rawValue, fullTranslationStorageValue, "translated":
            return .fullTranslation
        default:
            return nil
        }
    }

    public static func persistedModeRawValue(for mode: ReaderLanguageMode) -> String {
        switch mode {
        case .original: return "original"
        case .bilingual: return bilingualStorageValue
        case .fullTranslation: return fullTranslationStorageValue
        }
    }

    /// Resolves whether opening a foreground article should automatically enter the user's preferred
    /// translation layout and authorize live translation generation (local cache -> R2 cache -> stream).
    ///
    /// Precedence & fail-closed invariants:
    /// 1. Same-language articles always stay `.original` with `authorizesTranslationGeneration == false`.
    /// 2. Explicit manual opt-out (`hasUserDisabledTranslation == true` or persisted `.original` for this article)
    ///    always stays `.original` with `authorizesTranslationGeneration == false`.
    /// 3. Explicit persisted per-article translation mode (`.bilingual` / `.fullTranslation`) restores the user's
    ///    chosen layout across exit & reopen (authorizing continuation when the target language matches, or
    ///    staying cache-only fail-closed if global target language changed externally).
    /// 4. Untouched articles fall through to explicit opt-in Auto-Translate (default OFF stays `.original`).
    /// 5. Never triggers on paywall handoff, non-prose articles, or placeholder-only blocks.
    public static func resolveInitialOpenDecision(
        articleLanguage: ArticleLanguageCode,
        targetLanguage: SupportedLanguage,
        globalAutoTranslate: Bool,
        currentMode: ReaderLanguageMode,
        hasUserDisabledTranslation: Bool,
        canRunFullArticleFeatures: Bool,
        hasPlaceholderOnlyBlocks: Bool,
        savedArticleLanguageMode: ReaderLanguageMode? = nil,
        savedArticleTargetLanguage: String? = nil,
        hasCompleteCachedTranslation: Bool = false
    ) -> OpenArticleDecision {
        guard LanguagePreferences.needsTranslation(from: articleLanguage, to: targetLanguage) else {
            return OpenArticleDecision(displayMode: .original, authorizesTranslationGeneration: false)
        }
        guard !hasUserDisabledTranslation else {
            return OpenArticleDecision(displayMode: currentMode, authorizesTranslationGeneration: false)
        }
        if savedArticleLanguageMode == .original {
            return OpenArticleDecision(displayMode: .original, authorizesTranslationGeneration: false)
        }
        if let savedMode = savedArticleLanguageMode,
           savedMode == .bilingual || savedMode == .fullTranslation {
            let matchesTarget = savedArticleTargetLanguage == nil
                || savedArticleTargetLanguage == targetLanguage.rawValue
            if matchesTarget {
                let canGenerate = canRunFullArticleFeatures && !hasPlaceholderOnlyBlocks
                return OpenArticleDecision(displayMode: savedMode, authorizesTranslationGeneration: canGenerate)
            }
            if hasCompleteCachedTranslation {
                return OpenArticleDecision(displayMode: savedMode, authorizesTranslationGeneration: false)
            }
            return OpenArticleDecision(displayMode: .original, authorizesTranslationGeneration: false)
        }
        guard currentMode == .original else {
            return OpenArticleDecision(displayMode: currentMode, authorizesTranslationGeneration: false)
        }
        guard canRunFullArticleFeatures, !hasPlaceholderOnlyBlocks else {
            return OpenArticleDecision(displayMode: .original, authorizesTranslationGeneration: false)
        }
        let automaticMode = initialDisplayMode(
            articleLanguage: articleLanguage,
            targetLanguage: targetLanguage,
            globalAutoTranslate: globalAutoTranslate
        )
        guard automaticMode != .original else {
            return OpenArticleDecision(displayMode: .original, authorizesTranslationGeneration: false)
        }
        return OpenArticleDecision(displayMode: automaticMode, authorizesTranslationGeneration: true)
    }

    /// Cache-only result of an external target-language change. Preference/sync changes are not
    /// translation-generation commands, so uncached targets return to Original rather than showing
    /// untranslated plain text inside a translated layout.
    public static func cacheOnlyDisplayModeAfterTargetLanguageChange(
        currentMode: ReaderLanguageMode,
        needsTranslation: Bool,
        hasCompleteCachedTranslation: Bool
    ) -> ReaderLanguageMode {
        guard needsTranslation else { return .original }
        guard currentMode == .bilingual || currentMode == .fullTranslation, hasCompleteCachedTranslation else { return .original }
        return currentMode
    }

    /// Whether a complete finalized local/offline translation exists for the article title and all
    /// translatable body blocks (used to keep external target-language syncs cache-only fail-closed).
    public static func hasCompleteCachedTranslation(
        articleID: String,
        title: String,
        blocks: [ContentBlock],
        targetLanguage: SupportedLanguage
    ) -> Bool {
        let cache = LiveTranslationCache.shared
        let translatableBlocks = blocks.filter { LiveTranslationCache.isTranslatableBlock($0) }
        guard !translatableBlocks.isEmpty else { return false }
        let allBlocksCached = translatableBlocks.allSatisfy { block in
            cache.committedTranslatedText(for: block, targetLanguage: targetLanguage) != nil
                || ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage) != block.plainText
        }
        guard allBlocksCached else { return false }

        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return true }
        return cache.translatedTitle(
            for: articleID,
            originalTitle: trimmedTitle,
            targetLanguage: targetLanguage
        ) != nil
            || ArticleTranslationHelper.translatedTitle(trimmedTitle, targetLanguage: targetLanguage) != trimmedTitle
    }

    public static func initialDisplayMode(
        articleLanguage: ArticleLanguageCode,
        targetLanguage: SupportedLanguage,
        globalAutoTranslate: Bool
    ) -> ReaderLanguageMode {
        guard LanguagePreferences.needsTranslation(from: articleLanguage, to: targetLanguage) else {
            return .original
        }
        guard isAutoTranslateEffective(for: articleLanguage, globalAutoTranslate: globalAutoTranslate) else {
            return .original
        }
        return preferredTranslationLayout
    }
}

/// Native iOS 26 toolbar button for 1-tap translation (`Original <-> Preferred Layout`) with
/// long-press menu for Display Mode, per-source-language Auto-Translate, and Target Language.
///
/// Visibility gating belongs at the enclosing `ToolbarItem` level so the button body stays
/// structurally unconditional (avoiding SwiftUI/Liquid Glass toolbar slot recycling bugs).
public struct ReaderTranslateToolbarButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public let articleLanguage: ArticleLanguageCode
    public let targetLanguage: SupportedLanguage
    public let isTranslating: Bool
    public let isTranslated: Bool
    public let globalAutoTranslate: Bool
    public let isOverDarkMasthead: Bool
    @Binding public var displayMode: ReaderLanguageMode
    public let onToggleTranslate: () -> Void
    public let onSelectMode: (ReaderLanguageMode) -> Void
    public let onSelectTargetLanguage: ((TranslationLanguage) -> Void)?

    public init(
        articleLanguage: ArticleLanguageCode,
        targetLanguage: SupportedLanguage = LanguagePreferences.shared.preferredReadingLanguage,
        isTranslating: Bool,
        isTranslated: Bool,
        globalAutoTranslate: Bool = false,
        isOverDarkMasthead: Bool = false,
        displayMode: Binding<ReaderLanguageMode>,
        onToggleTranslate: @escaping () -> Void,
        onSelectMode: @escaping (ReaderLanguageMode) -> Void,
        onSelectTargetLanguage: ((TranslationLanguage) -> Void)? = nil
    ) {
        self.articleLanguage = articleLanguage
        self.targetLanguage = targetLanguage
        self.isTranslating = isTranslating
        self.isTranslated = isTranslated
        self.globalAutoTranslate = globalAutoTranslate
        self.isOverDarkMasthead = isOverDarkMasthead
        self._displayMode = displayMode
        self.onToggleTranslate = onToggleTranslate
        self.onSelectMode = onSelectMode
        self.onSelectTargetLanguage = onSelectTargetLanguage
    }

    private var preferences: LanguagePreferences {
        LanguagePreferences.shared
    }

    private var isAutoTranslateActiveForArticle: Bool {
        ReaderTranslationPolicy.isAutoTranslateEffective(
            for: articleLanguage,
            globalAutoTranslate: globalAutoTranslate
        )
    }

    private var accessibilityTitle: String {
        if isTranslating {
            return String(localized: "Stop translating")
        }
        return isTranslated
            ? String(localized: "Turn off translation")
            : String(localized: "Translate article")
    }

    public var body: some View {
        Menu {
            Section("Display Mode") {
                modeButton(.original, title: "Original")
                modeButton(.bilingual, title: "Bilingual")
                modeButton(.fullTranslation, title: "Translated")
            }

            let langName = LanguagePreferences.displayName(for: articleLanguage)
            Button {
                let nextEnabled = !isAutoTranslateActiveForArticle
                ReaderTranslationPolicy.setAutoTranslate(nextEnabled, for: articleLanguage)
                if nextEnabled {
                    let targetMode = displayMode == .original
                        ? ReaderTranslationPolicy.preferredTranslationLayout
                        : displayMode
                    onSelectMode(targetMode)
                }
            } label: {
                if isAutoTranslateActiveForArticle {
                    Label("Stop Auto-Translating \(langName)", systemImage: "xmark.circle")
                } else {
                    Label("Always Translate \(langName)", systemImage: "translate")
                }
            }

            Section("Translate To") {
                Button {
                    let systemLang = LanguagePreferences.defaultPreferredLanguage()
                    preferences.followsSystemLanguage = true
                    preferences.preferredReadingLanguage = systemLang
                    onSelectTargetLanguage?(systemLang)
                } label: {
                    let title = String(localized: "System (\(LanguagePreferences.defaultPreferredLanguage().displayName))")
                    if preferences.followsSystemLanguage {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }

                ForEach(SupportedLanguage.allCases) { lang in
                    Button {
                        preferences.followsSystemLanguage = false
                        preferences.preferredReadingLanguage = lang
                        onSelectTargetLanguage?(lang)
                    } label: {
                        if !preferences.followsSystemLanguage && targetLanguage == lang {
                            Label(lang.displayName, systemImage: "checkmark")
                        } else {
                            Text(lang.displayName)
                        }
                    }
                }
            }
        } label: {
            let activeTint: Color = isOverDarkMasthead ? .white : Color(uiColor: .systemBlue)
            Label {
                Text(accessibilityTitle)
            } icon: {
                Image(systemName: "translate")
                    .font(.subheadline.weight(isTranslating ? .semibold : .medium))
                    .symbolEffect(.pulse, options: .repeating, isActive: isTranslating && !reduceMotion)
            }
            .labelStyle(.iconOnly)
            .foregroundStyle((isTranslating || isTranslated) ? activeTint : .primary)
        } primaryAction: {
            onToggleTranslate()
        }
        .tint((isTranslating || isTranslated) ? (isOverDarkMasthead ? .white : Color(uiColor: .systemBlue)) : nil)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityIdentifier("reader.toolbar.translate")
    }

    @ViewBuilder
    private func modeButton(_ mode: ReaderLanguageMode, title: LocalizedStringKey) -> some View {
        Button {
            onSelectMode(mode)
        } label: {
            if displayMode == mode {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}

/// Inline in-article header pill placed beside `Summary` right above the opening paragraph.
/// Shows real-time translation progress and lets the reader stop/cancel translation immediately on tap.
public struct ReaderHeaderTranslatePill: View {
    public let languageMode: ReaderLanguageMode
    public let isTranslating: Bool
    public let primaryTextColor: Color
    public let secondaryTextColor: Color
    public let surfaceColor: Color
    public let onToggleTranslate: () -> Void

    public init(
        languageMode: ReaderLanguageMode,
        isTranslating: Bool,
        primaryTextColor: Color,
        secondaryTextColor: Color,
        surfaceColor: Color,
        onToggleTranslate: @escaping () -> Void
    ) {
        self.languageMode = languageMode
        self.isTranslating = isTranslating
        self.primaryTextColor = primaryTextColor
        self.secondaryTextColor = secondaryTextColor
        self.surfaceColor = surfaceColor
        self.onToggleTranslate = onToggleTranslate
    }

    private var isActive: Bool { isTranslating || languageMode != .original }

    public var body: some View {
        Button(action: onToggleTranslate) {
            HStack(spacing: 6) {
                if isTranslating {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(Color(uiColor: .systemBlue))
                    Text("Translating")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Image(systemName: "stop.circle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBlue))
                } else if languageMode != .original {
                    Image(systemName: "translate")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBlue))
                    Text(languageMode == .bilingual ? "Bilingual" : "Translated")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(secondaryTextColor)
                } else {
                    Image(systemName: "translate")
                        .font(.footnote.weight(.semibold))
                    Text("Translate")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .foregroundStyle(isActive ? Color(uiColor: .systemBlue) : primaryTextColor)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                isActive ? Color(uiColor: .systemBlue).opacity(0.14) : surfaceColor,
                in: Capsule()
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            isTranslating
                ? "Stop translating"
                : (languageMode != .original ? "Turn off translation" : "Translate article")
        )
        .accessibilityIdentifier("reader.header.translate")
    }
}
