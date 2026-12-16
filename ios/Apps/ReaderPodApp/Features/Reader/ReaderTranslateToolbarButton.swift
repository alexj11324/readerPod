import ReaderPodCore
import SwiftUI

/// Single source of truth unifying Settings' global saved-translation display toggle, per-source-language
/// cache-display overrides (including explicit opt-outs), and the user's preferred translation layout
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

    /// Network translation generation is valid only as the continuation of an explicit user
    /// translation action. Cache-display mode alone must never be enough to start generation.
    public static func allowsTranslationGenerationRequest(
        translationGenerationApproved: Bool,
        languageMode: ReaderLanguageMode,
        needsTranslation: Bool
    ) -> Bool {
        translationGenerationApproved
            && (languageMode == .bilingual || languageMode == .fullTranslation)
            && needsTranslation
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

    /// Whether automatic translation mode can be shown entirely from finalized cached/offline
    /// translations. Opening an article must never use this preference to trigger a network
    /// generation request; cache misses remain in original mode until an explicit Translate action.
    public static func hasCompleteCachedTranslation(
        articleID: String,
        scope requestedScope: ReaderTextScope? = nil,
        title: String,
        blocks: [ContentBlock],
        targetLanguage: SupportedLanguage
    ) -> Bool {
        let cache = LiveTranslationCache.shared
        let scope = requestedScope ?? .current(articleID: articleID, contentVersion: 1)
        guard scope.isCurrent else { return false }
        let translatableBlocks = blocks.filter { LiveTranslationCache.isTranslatableBlock($0) }
        guard !translatableBlocks.isEmpty else { return false }
        let allBlocksCached = translatableBlocks.allSatisfy { block in
            cache.committedTranslatedText(for: block, targetLanguage: targetLanguage, scope: scope) != nil
                || ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage) != block.plainText
        }
        guard allBlocksCached else { return false }

        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return true }
        return cache.translatedTitle(
            for: articleID,
            originalTitle: trimmedTitle,
            targetLanguage: targetLanguage, scope: scope, committedOnly: true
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

/// One tap always exposes the current mode and target language. Matching
/// source and target languages must never hide the language chooser.
public struct ReaderTranslateToolbarButton: View {
    public let articleLanguage: ArticleLanguageCode
    public let isTranslating: Bool
    public let isTranslated: Bool
    public let globalAutoTranslate: Bool
    public let isOverDarkMasthead: Bool
    public let hasOfflineTranslation: Bool
    public let isOffline: Bool
    public let targetLanguage: SupportedLanguage
    @Binding public var displayMode: ReaderLanguageMode
    public let onToggleTranslate: () -> Void
    public let onSelectMode: (ReaderLanguageMode) -> Void
    public let onSelectTargetLanguage: ((TranslationLanguage) -> Void)?

    public init(
        articleLanguage: ArticleLanguageCode,
        isTranslating: Bool,
        isTranslated: Bool,
        globalAutoTranslate: Bool = false,
        isOverDarkMasthead: Bool = false,
        displayMode: Binding<ReaderLanguageMode>,
        hasOfflineTranslation: Bool = false,
        isOffline: Bool = false,
        targetLanguage: SupportedLanguage? = nil,
        onToggleTranslate: @escaping () -> Void,
        onSelectMode: @escaping (ReaderLanguageMode) -> Void,
        onSelectTargetLanguage: ((TranslationLanguage) -> Void)? = nil
    ) {
        self.articleLanguage = articleLanguage
        self.isTranslating = isTranslating
        self.isTranslated = isTranslated
        self.globalAutoTranslate = globalAutoTranslate
        self.isOverDarkMasthead = isOverDarkMasthead
        self._displayMode = displayMode
        self.hasOfflineTranslation = hasOfflineTranslation
        self.isOffline = isOffline
        self.targetLanguage = targetLanguage ?? LanguagePreferences.shared.preferredReadingLanguage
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

    public var body: some View {
        let validSource = !["und", ""].contains(LanguagePreferences.normalizeLanguageCode(articleLanguage))
        let needsLanguage = !LanguagePreferences.needsTranslation(from: articleLanguage, to: targetLanguage)
        let canTranslate = !needsLanguage && (!isOffline || hasOfflineTranslation)
        Menu {
            if isTranslating {
                Button(action: onToggleTranslate) {
                    Label("Stop Translating", systemImage: "stop.circle")
                }
            }
            Section("Reading Mode") {
                modeButton(.original, title: "Original")
                if !validSource {
                    Text("The article language couldn’t be identified.")
                } else if !needsLanguage {
                    modeButton(.bilingual, title: "Bilingual").disabled(!canTranslate)
                    modeButton(.fullTranslation, title: "Translated").disabled(!canTranslate)
                    if !canTranslate { Text("Connect to download a translation.") }
                }
            }
            Menu {
                Button {
                    let language = preferences.selectReadingLanguage(nil)
                    onSelectTargetLanguage?(language)
                } label: {
                    let title = "System (\(LanguagePreferences.defaultPreferredLanguage().displayName))"
                    if !needsLanguage && preferences.followsSystemLanguage && targetLanguage == LanguagePreferences.defaultPreferredLanguage() {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }

                ForEach(SupportedLanguage.allCases.filter { LanguagePreferences.needsTranslation(from: articleLanguage, to: $0) }) { lang in
                    Button {
                        preferences.selectReadingLanguage(lang)
                        onSelectTargetLanguage?(lang)
                    } label: {
                        if targetLanguage == lang && (!preferences.followsSystemLanguage || lang != LanguagePreferences.defaultPreferredLanguage()) {
                            Label(lang.displayName, systemImage: "checkmark")
                        } else {
                            Text(lang.displayName)
                        }
                    }
                }
            } label: {
                Label(needsLanguage ? "Choose Translation Language" : "Translate to \(targetLanguage.displayName)",
                      systemImage: "globe")
            }
            .disabled(!validSource)
            if canTranslate {
                let langName = targetLanguage.displayName
                Toggle("Automatically Show Saved \(langName) Translations", isOn: Binding(
                    get: { isAutoTranslateActiveForArticle },
                    set: { ReaderTranslationPolicy.setAutoTranslate($0, for: articleLanguage) }
                ))
            }
        } label: {
            let tint: Color = isOverDarkMasthead ? .white : Color(uiColor: .systemBlue)
            Label("Reading Mode", systemImage: isTranslating ? "ellipsis.circle" : "translate")
                .foregroundStyle(isTranslated || isOverDarkMasthead ? tint : .primary)
        }
        .accessibilityIdentifier("reader.readingMode")
        .accessibilityLabel("Reading Mode")
        .accessibilityValue(isTranslating ? "Translating" : displayMode.shortLabel)
        .accessibilityHint("Choose Original, Bilingual, Translated, or another language.")
    }

    @ViewBuilder
    private func modeButton(_ mode: ReaderLanguageMode, title: String) -> some View {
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
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "stop.circle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBlue))
                } else if languageMode != .original {
                    Image(systemName: "translate")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBlue))
                    Text(languageMode == .bilingual ? "Bilingual" : "Translated")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(secondaryTextColor)
                } else {
                    Image(systemName: "translate")
                        .font(.footnote.weight(.semibold))
                    Text("Translate")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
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
