import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 13 · Language & Audio Settings

struct LanguageAudioSettingsView: View {
    @Bindable var store: ReaderPodAppStore
    var onRequestProPaywall: ((ProPaywallView.PaywallTier) -> Void)? = nil

    @AppStorage(ReaderTranslationPolicy.preferredLayoutDefaultsKey)
    private var preferredLayoutRaw: String = ReaderTranslationPolicy.bilingualStorageValue
    @AppStorage(TTSVoiceCatalog.explicitVoicePreferencesKey) private var voicePreferences = Data()
    @AppStorage("readerpod.customize.ttsAutoDetect") private var ttsAutoDetectLanguage: Bool = true
    @State private var selectedPlaybackRate: Double = 1.0

    private enum ReadingLanguageChoice: Hashable {
        case system
        case explicit(SupportedLanguage)
    }

    private enum VoiceLanguageChoice: Hashable {
        case followReadingLanguage
        case explicit(SupportedLanguage)
    }

    private var readingLanguageSelection: Binding<ReadingLanguageChoice> {
        Binding(
            get: {
                if LanguagePreferences.shared.followsSystemLanguage {
                    return .system
                }
                return .explicit(store.languagePreferences.preferredReadLanguage)
            },
            set: { newChoice in
                switch newChoice {
                case .system:
                    let systemLang = LanguagePreferences.defaultPreferredLanguage()
                    LanguagePreferences.shared.followsSystemLanguage = true
                    store.languagePreferences.preferredReadLanguage = systemLang
                case .explicit(let lang):
                    LanguagePreferences.shared.followsSystemLanguage = false
                    store.languagePreferences.preferredReadLanguage = lang
                }
            }
        )
    }

    private var translationLayoutSelection: Binding<ReaderLanguageMode> {
        Binding(
            get: {
                ReaderTranslationPolicy.decodeLayout(preferredLayoutRaw)
            },
            set: { newMode in
                let stored = ReaderTranslationPolicy.storageValue(for: newMode)
                preferredLayoutRaw = stored
                ReaderTranslationPolicy.setPreferredTranslationLayout(newMode)
                if store.languagePreferences.autoTranslateArticles {
                    UserDefaults.standard.set(newMode.rawValue, forKey: "readerpod.reader.defaultMode")
                }
            }
        )
    }

    private var voiceLanguageSelection: Binding<VoiceLanguageChoice> {
        Binding(
            get: {
                if store.languagePreferences.ttsFollowsReadingLanguage {
                    return .followReadingLanguage
                }
                return .explicit(store.languagePreferences.preferredAudioLanguage)
            },
            set: { newChoice in
                switch newChoice {
                case .followReadingLanguage:
                    store.languagePreferences.ttsFollowsReadingLanguage = true
                case .explicit(let lang):
                    store.languagePreferences.ttsFollowsReadingLanguage = false
                    store.languagePreferences.preferredAudioLanguage = lang
                }
            }
        )
    }

    var body: some View {
        List {
            translationSection
            audioSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Language & Audio")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            selectedPlaybackRate = AudioPlayerController.snappedPlaybackRate(store.audioPlayer.playbackRate)
            if UserDefaults.standard.string(forKey: ReaderTranslationPolicy.preferredLayoutDefaultsKey) == nil {
                let migrated = ReaderTranslationPolicy.preferredTranslationLayout
                preferredLayoutRaw = ReaderTranslationPolicy.storageValue(for: migrated)
                ReaderTranslationPolicy.setPreferredTranslationLayout(migrated)
            }
            if !store.languagePreferences.autoTranslateArticles {
                UserDefaults.standard.set(ReaderLanguageMode.original.rawValue, forKey: "readerpod.reader.defaultMode")
            }
        }
        .onChange(of: store.languagePreferences.autoTranslateArticles) { _, isEnabled in
            ReaderTranslationPolicy.clearPerLanguageOverrides()
            if isEnabled {
                let layout = ReaderTranslationPolicy.decodeLayout(preferredLayoutRaw)
                ReaderTranslationPolicy.setPreferredTranslationLayout(layout)
                UserDefaults.standard.set(layout.rawValue, forKey: "readerpod.reader.defaultMode")
            } else {
                UserDefaults.standard.set(ReaderLanguageMode.original.rawValue, forKey: "readerpod.reader.defaultMode")
            }
        }
        .onChange(of: store.audioPlayer.playbackRate) { _, newValue in
            let snapped = AudioPlayerController.snappedPlaybackRate(newValue)
            if abs(selectedPlaybackRate - snapped) > 0.001 {
                selectedPlaybackRate = snapped
            }
        }
        .onChange(of: selectedPlaybackRate) { _, newValue in
            let snapped = AudioPlayerController.snappedPlaybackRate(newValue)
            if abs(store.audioPlayer.playbackRate - snapped) > 0.001 {
                store.audioPlayer.setPlaybackRate(snapped)
            }
        }
    }

    // MARK: - Section 1 · Translation

    @ViewBuilder
    private var translationSection: some View {
        let systemLangLabel = String(localized: "System (\(cleanLanguageName(LanguagePreferences.defaultPreferredLanguage())))")

        Section {
            Picker(selection: readingLanguageSelection) {
                Text(systemLangLabel)
                    .tag(ReadingLanguageChoice.system)
                ForEach(SupportedLanguage.allCases) { lang in
                    Text(cleanLanguageName(lang))
                        .tag(ReadingLanguageChoice.explicit(lang))
                }
            } label: {
                Text("Reading Language")
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
            }
            .pickerStyle(.menu)
            .tint(DesignTokens.Colors.textSecondary)
            .accessibilityIdentifier("settings.language.preferred")

            Toggle(isOn: $store.languagePreferences.autoTranslateArticles) {
                Text("Auto-Translate")
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
            }
            .accessibilityIdentifier("settings.language.autoTranslate")

            Picker(selection: translationLayoutSelection) {
                Text(ReaderLanguageMode.bilingual.shortLabel)
                    .tag(ReaderLanguageMode.bilingual)
                Text(ReaderLanguageMode.fullTranslation.shortLabel)
                    .tag(ReaderLanguageMode.fullTranslation)
            } label: {
                Text("Layout")
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
            }
            .pickerStyle(.menu)
            .tint(DesignTokens.Colors.textSecondary)
            .accessibilityIdentifier("settings.language.readerMode")
        } header: {
            Text("Translation")
        } footer: {
            Text(translationSectionFooter)
        }
    }

    private var translationSectionFooter: String {
        if store.languagePreferences.autoTranslateArticles {
            let disabled = ReaderTranslationPolicy.disabledAutoTranslateLanguages
                .map { LanguagePreferences.displayName(for: $0) }
                .sorted()
            if !disabled.isEmpty {
                let disabledList = disabled.formatted(.list(type: .and))
                return String(localized: "Automatically translates articles in other languages when you open them, except \(disabledList).")
            }
            return String(localized: "Automatically translates articles in other languages when you open them.")
        }
        let enabled = ReaderTranslationPolicy.enabledAutoTranslateLanguages
            .map { LanguagePreferences.displayName(for: $0) }
            .sorted()
        if !enabled.isEmpty {
            let enabledList = enabled.formatted(.list(type: .and))
            return String(localized: "Always auto-translating \(enabledList) when you open articles. Turn on Auto-Translate to translate all other languages.")
        }
        return String(localized: "Choose your preferred layout for 1-tap translation, or turn on Auto-Translate to translate articles in other languages when you open them.")
    }

    // MARK: - Section 2 · Audio

    @ViewBuilder
    private var audioSection: some View {
        let activeLangName = cleanLanguageName(effectiveAudioLanguage)

        Section {
            NavigationLink {
                VoicePickerSettingsView(
                    store: store,
                    languageCode: effectiveAudioLanguage.rawValue,
                    languageName: activeLangName,
                    voices: effectiveVoiceOptions,
                    onRequestProPaywall: onRequestProPaywall
                )
            } label: {
                HStack(spacing: DesignTokens.Spacing.md) {
                    Text("Voice")
                        .font(DesignTokens.Typography.body)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .layoutPriority(1)

                    Spacer(minLength: DesignTokens.Spacing.sm)

                    HStack(spacing: DesignTokens.Spacing.xs) {
                        let voice = activeVoiceOption
                        if let voice {
                            VoiceOrbView(
                                voiceID: voice.id,
                                primaryColor: voice.primaryColor,
                                secondaryColor: voice.secondaryColor,
                                accentColor: voice.accentColor,
                                size: 22,
                                seed: voice.orbSeed,
                                isAnimating: false
                            )
                            .accessibilityHidden(true)

                            Text(voice.displayName)
                                .font(DesignTokens.Typography.body)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        } else if let failure = store.audioAdmission(for: .plus), failure.preferredUpgradeTier == nil {
                            Text(failure.message)
                                .font(DesignTokens.Typography.footnote)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .lineLimit(2)
                        } else if !store.hasStandardTTSAccess {
                            HStack(spacing: 3) {
                                Image(systemName: "lock.fill")
                                    .font(DesignTokens.Typography.badge)
                                    .accessibilityHidden(true)
                                Text("PLUS")
                                    .font(DesignTokens.Typography.badge)
                            }
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                            .accessibilityLabel(Text("Plus"))
                        } else {
                            Text("Choose a voice")
                                .font(DesignTokens.Typography.body)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
            }
            .accessibilityIdentifier("settings.audio.voice")

            Toggle(isOn: $ttsAutoDetectLanguage) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto-Detect Language")
                        .font(DesignTokens.Typography.body)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                    Text("Match voice to each article's language")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
            }
            .accessibilityIdentifier("settings.audio.autoDetect")

            if !ttsAutoDetectLanguage {
                Picker(selection: voiceLanguageSelection) {
                    Text("Match Reading Language")
                        .tag(VoiceLanguageChoice.followReadingLanguage)
                    ForEach(SupportedLanguage.allCases) { lang in
                        Text(cleanLanguageName(lang))
                            .tag(VoiceLanguageChoice.explicit(lang))
                    }
                } label: {
                    Text("Voice Language")
                        .font(DesignTokens.Typography.body)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                }
                .pickerStyle(.menu)
                .tint(DesignTokens.Colors.textSecondary)
                .accessibilityIdentifier("settings.audio.language")
            }

            Picker(selection: $selectedPlaybackRate) {
                ForEach(AudioPlaybackSpeedPresets, id: \.self) { rate in
                    Text(formattedSpeedLabel(rate))
                        .tag(rate)
                }
            } label: {
                Text("Playback Speed")
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
            }
            .pickerStyle(.menu)
            .tint(DesignTokens.Colors.textSecondary)
            .accessibilityIdentifier("settings.audio.speed")

            NavigationLink {
                HeadphoneGesturesSettingsView {
                    store.audioPlayer.refreshRemoteCommandPreferences()
                }
            } label: {
                Text("Headphone Controls")
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
            }
            .accessibilityIdentifier("settings.audio.headphoneControls")
        } header: {
            Text("Audio")
        } footer: {
            Text(
                ttsAutoDetectLanguage
                    ? String(localized: "Automatically matches narration voice to each article's language, falling back to \(activeLangName).")
                    : String(localized: "Choose your default narration voice, playback speed, and headphone controls.")
            )
        }
    }

    // MARK: - Helpers

    private var effectiveAudioLanguage: SupportedLanguage {
        store.languagePreferences.ttsFollowsReadingLanguage
            ? store.languagePreferences.preferredReadLanguage
            : store.languagePreferences.preferredAudioLanguage
    }

    private var effectiveVoiceOptions: [TTSVoiceOption] {
        RemoteVoiceCatalog.shared.voices(forLanguageCode: effectiveAudioLanguage.rawValue)
    }

    private var activeVoiceOption: TTSVoiceOption? {
        try? TTSVoiceCatalog.playbackVoice(
            forLanguageCode: effectiveAudioLanguage.rawValue,
            accountID: LiveServicesManager.productReadLease?.subject,
            standardAllowed: store.hasStandardTTSAccess,
            frontierAllowed: store.hasFrontierTTSAccess,
            prefersFrontierByDefault: store.paidSubscriptionTier == .pro,
            explicitPreferences: voicePreferences
        ).get()
    }

    private func cleanLanguageName(_ language: SupportedLanguage) -> String {
        switch language {
        case .zhHans: return "简体中文"
        case .en: return "English"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .es: return "Español"
        case .fr: return "Français"
        }
    }

    private func formattedSpeedLabel(_ rate: Double) -> String {
        "\(rate.formatted(.number.precision(.fractionLength(1))))×"
    }
}

private struct VoicePickerSettingsView: View {
    @Bindable var store: ReaderPodAppStore
    let languageCode: String
    let languageName: String
    let voices: [TTSVoiceOption]
    var onRequestProPaywall: ((ProPaywallView.PaywallTier) -> Void)? = nil
    @AppStorage(TTSVoiceCatalog.explicitVoicePreferencesKey) private var voicePreferences = Data()


    @State private var remoteCatalog = RemoteVoiceCatalog.shared
    @State private var searchQuery: String = ""

    private var activeVoices: [TTSVoiceOption] {
        let remote = remoteCatalog.voices(forLanguageCode: languageCode)
        let pool = remote.isEmpty ? voices : remote
        return pool.filter { TTSVoiceCatalog.isVoiceAvailable($0) }
    }

    private var canUseStandardVoices: Bool {
        store.hasStandardTTSAccess
    }

    private var canUseFrontierVoices: Bool {
        store.hasFrontierTTSAccess
    }

    private var preferredVoiceID: String? {
        (try? TTSVoiceCatalog.playbackVoice(
            forLanguageCode: languageCode,
            accountID: LiveServicesManager.productReadLease?.subject,
            standardAllowed: store.hasStandardTTSAccess,
            frontierAllowed: store.hasFrontierTTSAccess,
            prefersFrontierByDefault: store.paidSubscriptionTier == .pro,
            explicitPreferences: voicePreferences
        ).get())?.id
    }

    private var filteredVoices: [TTSVoiceOption] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return activeVoices }
        return activeVoices.filter { voice in
            voice.displayName.localizedCaseInsensitiveContains(query)
                || voice.languageTag.localizedCaseInsensitiveContains(query)
                || voice.subtitle.localizedCaseInsensitiveContains(query)
        }
    }

    private var failedPreviewInfo: (voiceID: String, failure: AudioPlaybackFailure)? {
        if case .failed(let voiceID, let failure) = store.audioPlayer.previewState {
            return (voiceID, failure)
        }
        return nil
    }

    var body: some View {
        List {
            if let failed = failedPreviewInfo {
                Section {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(DesignTokens.Typography.subheadline)
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)

                        Text(failed.failure.message)
                            .font(DesignTokens.Typography.footnote)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)

                        Spacer(minLength: DesignTokens.Spacing.xs)

                        if let reauthenticate = failed.failure.signInAction {
                            Button("Sign In") {
                                store.audioPlayer.stopVoicePreview()
                                AudioPlaybackFailure.presentAudioSignIn(reauthenticate: reauthenticate)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(DesignTokens.Colors.accent)
                        } else if failed.failure.needsMembershipRefresh {
                            Button("Try Again") {
                                store.audioPlayer.stopVoicePreview()
                                Task { await store.refreshSubscriptionStatus() }
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(DesignTokens.Colors.accent)
                        } else if let upgradeTier = failed.failure.preferredUpgradeTier, store.paidSubscriptionTier != .pro {
                            Button {
                                store.audioPlayer.stopVoicePreview()
                                let target: ProPaywallView.PaywallTier = upgradeTier == .pro ? .pro : .plus
                                if let onRequestProPaywall {
                                    onRequestProPaywall(target)
                                } else {
                                    store.openSubscriptionPaywall(preferredTier: target.subscriptionTier)
                                }
                            } label: {
                                Text("Upgrade")
                                    .font(DesignTokens.Typography.footnote.weight(.semibold))
                                    .foregroundStyle(DesignTokens.Colors.accent)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        } else if failed.failure.canRetry, let retryVoice = activeVoices.first(where: { $0.id == failed.voiceID }) {
                            Button {
                                store.audioPlayer.previewVoice(retryVoice)
                            } label: {
                                Text("Retry")
                                    .font(DesignTokens.Typography.footnote.weight(.semibold))
                                    .foregroundStyle(DesignTokens.Colors.accent)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Retry voice preview")
                        }
                    }
                }
            }

            if filteredVoices.isEmpty {
                ContentUnavailableView.search(text: searchQuery)
            } else {
                Section {
                    ForEach(filteredVoices) { voice in
                        let isFrontierVoice = voice.provider.tier == .premium
                        let isVoiceLocked = isFrontierVoice ? !canUseFrontierVoices : !canUseStandardVoices
                        let admission = store.audioAdmission(for: isFrontierVoice ? .pro : .plus)
                        let isSelected = !isVoiceLocked && preferredVoiceID == voice.id
                        NarrationVoiceRow(
                            voice: voice,
                            isSelected: isSelected,
                            isLocked: isVoiceLocked,
                            requiresUpgrade: admission?.preferredUpgradeTier != nil,
                            previewState: store.audioPlayer.previewState,
                            onSelect: {
                                if isVoiceLocked {
                                    guard let admission else { return }
                                    guard let targetTier = admission.preferredUpgradeTier else {
                                        store.audioPlayer.presentVoiceSelectionFailure(admission, voiceID: voice.id)
                                        return
                                    }
                                    store.audioPlayer.stopVoicePreview()
                                    let target: ProPaywallView.PaywallTier = targetTier == .pro ? .pro : .plus
                                    if let onRequestProPaywall {
                                        onRequestProPaywall(target)
                                    } else {
                                        store.openSubscriptionPaywall(preferredTier: target.subscriptionTier)
                                    }
                                } else {
                                    store.audioPlayer.selectVoice(voice, forLanguageCode: languageCode)
                                }
                            },
                            onTogglePreview: {
                                store.audioPlayer.previewVoice(voice)
                            }
                        )
                        .accessibilityIdentifier("settings.audio.voice.\(voice.id)")
                    }
                } header: {
                    Text(languageName)
                } footer: {
                    if let failure = store.audioAdmission(for: .plus), failure.preferredUpgradeTier == nil {
                        Text(failure.message)
                    } else {
                        Text(
                        canUseFrontierVoices
                            ? String(localized: "Tap play to preview a voice.")
                            : (canUseStandardVoices
                                ? String(localized: "Tap play to preview a voice. Frontier AI voices require ReaderPod Pro (5h/mo).")
                                : String(localized: "AI voices require ReaderPod Plus (unlimited Standard AI voices) or Pro (Frontier AI voices)."))
                        )
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Voice")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchQuery, prompt: "Search voices")
        .task(id: languageCode) {
            await remoteCatalog.loadIfNeeded(forLanguageCode: languageCode)
        }
        .onDisappear {
            store.audioPlayer.stopVoicePreview()
        }
    }
}

private struct NarrationVoiceRow: View {
    let voice: TTSVoiceOption
    let isSelected: Bool
    let isLocked: Bool
    let requiresUpgrade: Bool
    let previewState: VoicePreviewState
    let onSelect: () -> Void
    let onTogglePreview: () -> Void

    private var isFrontierVoice: Bool {
        voice.provider.tier == .premium
    }

    private var badgeTitle: String {
        isFrontierVoice ? voice.provider.badgeLabel : (isLocked && requiresUpgrade ? String(localized: "PLUS") : voice.provider.badgeLabel)
    }

    private var isLoadingPreview: Bool {
        previewState == .loading(voice.id)
    }

    private var isPlayingPreview: Bool {
        previewState == .playing(voice.id)
    }

    private var isFailedPreview: Bool {
        if case .failed(let id, _) = previewState {
            return id == voice.id
        }
        return false
    }

    private var formattedSubtitle: String {
        Locale.current.localizedString(forIdentifier: voice.languageTag) ?? voice.languageTag
    }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Button(action: onSelect) {
                HStack(spacing: DesignTokens.Spacing.md) {
                    VoiceOrbView(
                        voiceID: voice.id,
                        primaryColor: voice.primaryColor,
                        secondaryColor: voice.secondaryColor,
                        accentColor: voice.accentColor,
                        size: 40,
                        seed: voice.orbSeed,
                        isAnimating: isPlayingPreview
                    )
                    .opacity(isLocked ? 0.65 : 1.0)
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: DesignTokens.Spacing.xs) {
                            Text(voice.displayName)
                                .font(DesignTokens.Typography.body)
                                .fontWeight(isSelected ? .semibold : .regular)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                                .lineLimit(1)

                            HStack(spacing: 3) {
                                if isLocked {
                                    Image(systemName: "lock.fill")
                                        .font(DesignTokens.Typography.badge)
                                        .accessibilityHidden(true)
                                }
                                Text(badgeTitle)
                                    .font(DesignTokens.Typography.badge)
                            }
                            .foregroundStyle(
                                isFrontierVoice ? DesignTokens.Colors.warning : DesignTokens.Colors.textSecondary
                            )
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                isFrontierVoice
                                    ? DesignTokens.Colors.warning.opacity(0.14)
                                    : Color.primary.opacity(0.06),
                                in: Capsule()
                            )
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        }

                        Text(formattedSubtitle)
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: DesignTokens.Spacing.sm)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                isLocked
                    ? (isFrontierVoice
                        ? String(localized: "\(voice.displayName), Pro voice, locked, \(formattedSubtitle)")
                        : String(localized: "\(voice.displayName), Plus voice, locked, \(formattedSubtitle)"))
                    : String(localized: "\(voice.displayName), \(voice.provider.badgeLabel), \(formattedSubtitle)")
            )
            .accessibilityHint(
                isLocked
                    ? (isFrontierVoice
                        ? String(localized: "Opens ReaderPod Pro upgrade options")
                        : String(localized: "Opens ReaderPod Plus upgrade options"))
                    : ""
            )
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            Button(action: onTogglePreview) {
                previewButtonGlyph
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                isLoadingPreview
                    ? String(localized: "Loading preview of \(voice.displayName)")
                    : (isPlayingPreview
                        ? String(localized: "Stop preview of \(voice.displayName)")
                        : (isFailedPreview
                            ? String(localized: "Preview failed for \(voice.displayName). Tap to retry.")
                            : String(localized: "Preview \(voice.displayName)")))
            )

            if isSelected && !isLocked {
                Image(systemName: "checkmark")
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(DesignTokens.Colors.accent)
                    .accessibilityHidden(true)
            }
        }
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
    }

    @ViewBuilder
    private var previewButtonGlyph: some View {
        if isLoadingPreview {
            ProgressView()
                .controlSize(.small)
        } else if isFailedPreview {
            Image(systemName: "exclamationmark.arrow.circlepath")
                .font(.title3)
                .foregroundStyle(.orange)
        } else {
            Image(systemName: isPlayingPreview ? "stop.circle.fill" : "play.circle")
                .font(.title3)
                .foregroundStyle(isPlayingPreview ? DesignTokens.Colors.accent : DesignTokens.Colors.textSecondary)
        }
    }
}

func formatPlaybackSpeed(_ rate: Double) -> String {
    formatAudioPlaybackSpeed(rate)
}

// MARK: - 06D · App Appearance (`34:396`–`34:1375`)

struct AppAppearanceSettingsView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage("readerpod.appearance.appTheme") private var selectedThemeMode: String = "system"
    @AppStorage("readerpod.appearance.lightInterfaceColor") private var lightInterfaceColor: String = "white"
    @AppStorage("readerpod.appearance.darkInterfaceColor") private var darkInterfaceColor: String = "carbon"
    @AppStorage("readerpod.reader.themeExplicitOverride") private var hasReaderThemeOverride: Bool = false
    private static let readerThemeDefaultsKey = "readerpod.reader.theme"
    private static let legacyReaderThemeDefaultsKey = "readerpod.appearance.readerTheme"
    private static let themeExplicitOverrideDefaultsKey = "readerpod.reader.themeExplicitOverride"
    private static let minFontSize: Double = 14
    private static let maxFontSize: Double = 28

    private struct InterfaceSwatch: Identifiable {
        let id: String
        let label: String
        let readerTheme: ReaderTheme

        func fill(for scheme: ColorScheme) -> Color {
            readerTheme.backgroundColor(for: scheme)
        }

        func textColor(for scheme: ColorScheme) -> Color {
            readerTheme.primaryTextColor(for: scheme)
        }
    }

    private var lightSwatches: [InterfaceSwatch] {
        [
            InterfaceSwatch(id: "white", label: String(localized: "White"), readerTheme: .light),
            InterfaceSwatch(id: "sepia", label: String(localized: "Sepia"), readerTheme: .sepia),
            InterfaceSwatch(id: "dawn", label: String(localized: "Dawn"), readerTheme: .dawn),
            InterfaceSwatch(id: "paper", label: String(localized: "Paper"), readerTheme: .paper)
        ]
    }

    private var darkSwatches: [InterfaceSwatch] {
        [
            InterfaceSwatch(id: "carbon", label: String(localized: "Carbon"), readerTheme: .carbon),
            InterfaceSwatch(id: "black", label: String(localized: "Black"), readerTheme: .pureBlack),
            InterfaceSwatch(id: "winter", label: String(localized: "Winter"), readerTheme: .winter),
            InterfaceSwatch(id: "forest", label: String(localized: "Forest"), readerTheme: .forest)
        ]
    }

    private var selectedLightSwatch: InterfaceSwatch {
        lightSwatches.first(where: { $0.id == lightInterfaceColor }) ?? lightSwatches[0]
    }

    private var selectedDarkSwatch: InterfaceSwatch {
        darkSwatches.first(where: { $0.id == darkInterfaceColor }) ?? darkSwatches[0]
    }

    private var isEffectiveDark: Bool {
        switch selectedThemeMode {
        case "dark": return true
        case "light": return false
        default: return systemColorScheme == .dark
        }
    }

    private var effectiveColorScheme: ColorScheme {
        isEffectiveDark ? .dark : .light
    }

    private var activeSwatches: [InterfaceSwatch] {
        isEffectiveDark ? darkSwatches : lightSwatches
    }

    private var activeInterfaceColorID: String {
        isEffectiveDark ? darkInterfaceColor : lightInterfaceColor
    }

    private let swatchGridColumns: [GridItem] = [
        GridItem(.flexible(), spacing: DesignTokens.Spacing.sm),
        GridItem(.flexible(), spacing: DesignTokens.Spacing.sm)
    ]

    var body: some View {
        List {
            themeSection
            pageColorSection
            textSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !hasReaderThemeOverride {
                syncSwatchFromStore()
            }
        }
        .onChange(of: systemColorScheme) { _, _ in
            if selectedThemeMode == "system", !hasReaderThemeOverride {
                applyCurrentSwatchTheme(clearOverride: false)
            }
        }
        .sensoryFeedback(.selection, trigger: store.appearance.theme)
        .sensoryFeedback(.selection, trigger: store.appearance.fontFamily)
        .sensoryFeedback(.selection, trigger: store.appearance.chineseFontFamily)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.75), trigger: store.appearance.fontSize)
    }

    // MARK: - Section 1 · Theme

    @ViewBuilder
    private var themeSection: some View {
        let lightFill = selectedLightSwatch.fill(for: .light)
        let lightInk = selectedLightSwatch.textColor(for: .light)
        let darkFill = selectedDarkSwatch.fill(for: .dark)
        let darkInk = selectedDarkSwatch.textColor(for: .dark)

        Section("Theme") {
            HStack(spacing: DesignTokens.Spacing.md) {
                ThemeModePreviewCard(
                    title: String(localized: "System"),
                    mode: .system,
                    isSelected: selectedThemeMode == "system",
                    lightCanvasFill: lightFill,
                    lightInkColor: lightInk,
                    darkCanvasFill: darkFill,
                    darkInkColor: darkInk
                ) {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                        selectedThemeMode = "system"
                        applyCurrentSwatchTheme(forMode: "system", clearOverride: true)
                    }
                }

                ThemeModePreviewCard(
                    title: String(localized: "Light"),
                    mode: .light,
                    isSelected: selectedThemeMode == "light",
                    lightCanvasFill: lightFill,
                    lightInkColor: lightInk,
                    darkCanvasFill: darkFill,
                    darkInkColor: darkInk
                ) {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                        selectedThemeMode = "light"
                        applyCurrentSwatchTheme(forMode: "light", clearOverride: true)
                    }
                }

                ThemeModePreviewCard(
                    title: String(localized: "Dark"),
                    mode: .dark,
                    isSelected: selectedThemeMode == "dark",
                    lightCanvasFill: lightFill,
                    lightInkColor: lightInk,
                    darkCanvasFill: darkFill,
                    darkInkColor: darkInk
                ) {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                        selectedThemeMode = "dark"
                        applyCurrentSwatchTheme(forMode: "dark", clearOverride: true)
                    }
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: lightInterfaceColor)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: darkInterfaceColor)
            .padding(.vertical, DesignTokens.Spacing.xs)
        }
    }

    // MARK: - Section 2 · Page Color

    @ViewBuilder
    private var pageColorSection: some View {
        Section {
            LazyVGrid(columns: swatchGridColumns, spacing: DesignTokens.Spacing.sm) {
                ForEach(activeSwatches) { swatch in
                    let isSelected = activeInterfaceColorID == swatch.id
                    let swatchFill = swatch.fill(for: effectiveColorScheme)

                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                            if isEffectiveDark {
                                darkInterfaceColor = swatch.id
                            } else {
                                lightInterfaceColor = swatch.id
                            }
                            setReaderTheme(swatch.readerTheme, clearOverride: true)
                        }
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            Circle()
                                .fill(swatchFill)
                                .frame(width: 20, height: 20)
                                .overlay(
                                    Circle()
                                        .strokeBorder(
                                            DesignTokens.Colors.hairlineBorder(for: effectiveColorScheme),
                                            lineWidth: DesignTokens.Border.hairline
                                        )
                                )

                            Text(swatch.label)
                                .font(isSelected ? DesignTokens.Typography.subheadlineSemibold : DesignTokens.Typography.subheadlineMedium)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)

                            Spacer(minLength: 0)

                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(DesignTokens.Typography.captionSemibold)
                                    .foregroundStyle(DesignTokens.Colors.accent)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, DesignTokens.Spacing.md)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                                .fill(
                                    isSelected
                                        ? DesignTokens.Colors.accent.opacity(isEffectiveDark ? 0.16 : 0.08)
                                        : Color(.tertiarySystemFill).opacity(0.6)
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                                .strokeBorder(
                                    isSelected
                                        ? DesignTokens.Colors.accent
                                        : DesignTokens.Colors.hairlineBorder(for: effectiveColorScheme),
                                    lineWidth: isSelected ? 1.5 : DesignTokens.Border.hairline
                                )
                        )
                        .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "\(swatch.label) page color"))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("settings.appearance.swatch.\(swatch.id)")
                }
            }
            .padding(.vertical, DesignTokens.Spacing.xs)
        } header: {
            Text("Page Color")
        } footer: {
            Text(
                hasReaderThemeOverride
                    ? String(localized: "Reader is currently using \(store.appearance.theme.label). Choosing a color here updates the Reader too.")
                    : (isEffectiveDark
                        ? String(localized: "Used for articles in Dark mode.")
                        : String(localized: "Used for articles in Light mode."))
            )
        }
    }

    // MARK: - Section 3 · Text

    @ViewBuilder
    private var textSection: some View {
        Section("Text") {
            fontPickerRow
            textSizeRow
        }
    }

    private var showsChineseFontOption: Bool {
        store.languagePreferences.preferredReadLanguage == .zhHans
            || Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
            || store.appearance.chineseFontFamily != .notoSerifSC
    }

    @ViewBuilder
    private var fontPickerRow: some View {
        NavigationLink {
            FontPickerListView(
                settings: $store.appearance,
                showChineseScript: showsChineseFontOption
            )
        } label: {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text("Font")
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)

                Spacer(minLength: DesignTokens.Spacing.sm)

                Text(store.appearance.pairedBodyAttributed(
                    store.appearance.fontPairingSummary(includeChinese: showsChineseFontOption),
                    size: 15
                ))
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .accessibilityIdentifier("settings.appearance.font")
    }

    @ViewBuilder
    private var textSizeRow: some View {
        Stepper(
            value: $store.appearance.fontSize,
            in: Self.minFontSize...Self.maxFontSize,
            step: 1
        ) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text("Text Size")
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)

                Spacer(minLength: DesignTokens.Spacing.sm)

                Text("\(Int(store.appearance.fontSize)) pt")
                    .font(DesignTokens.Typography.subheadline.monospacedDigit())
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .contentTransition(.numericText())
            }
        }
        .accessibilityIdentifier("settings.appearance.fontSize")
    }

    private func setReaderTheme(_ theme: ReaderTheme, clearOverride: Bool = true) {
        if clearOverride {
            hasReaderThemeOverride = false
            UserDefaults.standard.set(false, forKey: Self.themeExplicitOverrideDefaultsKey)
        }
        store.appearance.theme = theme
        store.persistAppearance()
        UserDefaults.standard.set(theme.rawValue, forKey: Self.readerThemeDefaultsKey)
        UserDefaults.standard.set(theme.rawValue, forKey: Self.legacyReaderThemeDefaultsKey)
    }

    private func applyCurrentSwatchTheme(forMode mode: String? = nil, clearOverride: Bool = true) {
        let resolvedMode = mode ?? selectedThemeMode
        let effectiveDark: Bool
        switch resolvedMode {
        case "dark": effectiveDark = true
        case "light": effectiveDark = false
        default: effectiveDark = (systemColorScheme == .dark)
        }
        let swatch = effectiveDark ? selectedDarkSwatch : selectedLightSwatch
        setReaderTheme(swatch.readerTheme, clearOverride: clearOverride)
    }

    private func syncSwatchFromStore() {
        if let lightMatch = lightSwatches.first(where: { $0.readerTheme == store.appearance.theme }) {
            lightInterfaceColor = lightMatch.id
        } else if let darkMatch = darkSwatches.first(where: { $0.readerTheme == store.appearance.theme }) {
            darkInterfaceColor = darkMatch.id
        }
    }
}

struct ThemeModePreviewCard: View {
    enum Mode {
        case system
        case light
        case dark

        var identifier: String {
            switch self {
            case .system: return "system"
            case .light: return "light"
            case .dark: return "dark"
            }
        }
    }

    @Environment(\.colorScheme) private var colorScheme

    let title: String
    let mode: Mode
    let isSelected: Bool
    var lightCanvasFill: Color = .white
    var lightInkColor: Color = DesignTokens.Colors.textPrimary
    var darkCanvasFill: Color = DesignTokens.Colors.obsidianSurface
    var darkInkColor: Color = .white
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: DesignTokens.Spacing.sm) {
                ZStack {
                    switch mode {
                    case .light:
                        miniPageContent(isDark: false)
                    case .dark:
                        miniPageContent(isDark: true)
                    case .system:
                        ZStack {
                            miniPageContent(isDark: false)
                            miniPageContent(isDark: true)
                                .mask(DiagonalBottomRightTriangle())
                        }
                    }
                }
                .frame(height: 124)
                .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                        .strokeBorder(
                            isSelected
                                ? DesignTokens.Colors.accent
                                : DesignTokens.Colors.hairlineBorder(for: colorScheme),
                            lineWidth: isSelected ? 2 : DesignTokens.Border.hairline
                        )
                )

                Text(title)
                    .font(isSelected ? DesignTokens.Typography.subheadlineSemibold : DesignTokens.Typography.subheadline)
                    .foregroundStyle(isSelected ? DesignTokens.Colors.accent : DesignTokens.Colors.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "\(title) theme"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("settings.appearance.theme.\(mode.identifier)")
    }

    private func miniPageContent(isDark: Bool) -> some View {
        let canvasFill = isDark ? darkCanvasFill : lightCanvasFill
        let inkColor = isDark ? darkInkColor : lightInkColor

        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: "Aa")
                .font(.title2.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .foregroundStyle(inkColor.opacity(isDark ? 0.94 : 1.0))
                .padding(.bottom, 2)

            Capsule()
                .fill(inkColor.opacity(isDark ? 0.68 : 0.72))
                .frame(width: 44, height: 3.5)

            Capsule()
                .fill(inkColor.opacity(isDark ? 0.34 : 0.42))
                .frame(maxWidth: .infinity)
                .frame(height: 3.5)

            Capsule()
                .fill(inkColor.opacity(isDark ? 0.34 : 0.42))
                .frame(maxWidth: .infinity)
                .frame(height: 3.5)

            Capsule()
                .fill(inkColor.opacity(isDark ? 0.24 : 0.28))
                .frame(width: 52, height: 3.5)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.top, DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(canvasFill)
    }
}

struct DiagonalBottomRightTriangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
