import SwiftUI

public enum TTSProviderKind: String, CaseIterable, Identifiable, Sendable {
    case fishAudio = "fish_audio"
    case xiaomiMiMo = "xiaomi_mimo"
    case edgeTTS = "edge_tts"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fishAudio: return "Fish Audio"
        case .xiaomiMiMo: return "Xiaomi MiMo"
        case .edgeTTS: return "Edge TTS"
        }
    }

    public var badgeLabel: String {
        switch self {
        case .fishAudio: return "Fish Official"
        case .xiaomiMiMo: return "MiMo Official"
        case .edgeTTS: return "Edge Neural"
        }
    }
}

public struct TTSVoiceOption: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let provider: TTSProviderKind
    public let providerVoiceID: String
    public let languageCodes: Set<String>
    public let languageTag: String
    public let subtitle: String
    public let primaryRGB: (Double, Double, Double)
    public let secondaryRGB: (Double, Double, Double)
    public let accentRGB: (Double, Double, Double)

    public func supports(languageCode: String) -> Bool {
        languageCodes.contains(TTSVoiceCatalog.normalizedLanguageCode(languageCode))
    }

    public var orbSeed: Float {
        let sum = id.utf8.enumerated().reduce(0) { acc, pair in
            acc &+ (Int(pair.element) &* (pair.offset + 17))
        }
        return Float(abs(sum % 997)) / 73.0 + 0.42
    }

    public var primaryColor: Color {
        Color(red: primaryRGB.0, green: primaryRGB.1, blue: primaryRGB.2)
    }

    public var secondaryColor: Color {
        Color(red: secondaryRGB.0, green: secondaryRGB.1, blue: secondaryRGB.2)
    }

    public var accentColor: Color {
        Color(red: accentRGB.0, green: accentRGB.1, blue: accentRGB.2)
    }

    public static func == (lhs: TTSVoiceOption, rhs: TTSVoiceOption) -> Bool {
        lhs.id == rhs.id
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

/// Official voice catalog covering Fish Audio Official, Xiaomi MiMo Official, and Microsoft Edge Neural TTS.
public enum TTSVoiceCatalog {
    public static let allVoices: [TTSVoiceOption] = [
        // MARK: - Microsoft Edge TTS Official Neural Voices (English)
        TTSVoiceOption(
            id: "edge_en_aria",
            displayName: "Aria (en-US)",
            provider: .edgeTTS,
            providerVoiceID: "en-US-AriaNeural",
            languageCodes: ["en"],
            languageTag: "English (US) · Female · Neural",
            subtitle: "Natural expressive American English female voice",
            primaryRGB: (0.04, 0.38, 0.94),
            secondaryRGB: (0.14, 0.82, 0.92),
            accentRGB: (0.72, 0.96, 1.00)
        ),
        TTSVoiceOption(
            id: "edge_en_guy",
            displayName: "Guy (en-US)",
            provider: .edgeTTS,
            providerVoiceID: "en-US-GuyNeural",
            languageCodes: ["en"],
            languageTag: "English (US) · Male · Neural",
            subtitle: "Clear American English male narrator for news & essays",
            primaryRGB: (0.06, 0.56, 0.42),
            secondaryRGB: (0.28, 0.88, 0.62),
            accentRGB: (0.78, 0.98, 0.82)
        ),
        TTSVoiceOption(
            id: "edge_en_jenny",
            displayName: "Jenny (en-US)",
            provider: .edgeTTS,
            providerVoiceID: "en-US-JennyNeural",
            languageCodes: ["en"],
            languageTag: "English (US) · Female · Neural",
            subtitle: "Warm conversational English voice for long-form reading",
            primaryRGB: (0.94, 0.30, 0.38),
            secondaryRGB: (0.99, 0.66, 0.28),
            accentRGB: (1.00, 0.90, 0.68)
        ),
        TTSVoiceOption(
            id: "edge_en_andrew",
            displayName: "Andrew (en-US)",
            provider: .edgeTTS,
            providerVoiceID: "en-US-AndrewNeural",
            languageCodes: ["en"],
            languageTag: "English (US) · Male · Neural",
            subtitle: "Confident warm podcast-style American male voice",
            primaryRGB: (0.42, 0.16, 0.88),
            secondaryRGB: (0.86, 0.32, 0.76),
            accentRGB: (0.98, 0.74, 0.96)
        ),
        TTSVoiceOption(
            id: "edge_en_sonia",
            displayName: "Sonia (en-GB)",
            provider: .edgeTTS,
            providerVoiceID: "en-GB-SoniaNeural",
            languageCodes: ["en"],
            languageTag: "English (UK) · Female · Neural",
            subtitle: "Crisp British English narrator for journalism & literature",
            primaryRGB: (0.74, 0.14, 0.42),
            secondaryRGB: (0.96, 0.54, 0.24),
            accentRGB: (1.00, 0.86, 0.62)
        ),

        // MARK: - Xiaomi MiMo Official Voices (Bilingual EN / 中文)
        TTSVoiceOption(
            id: "mimo_aria",
            displayName: "MiMo Aria",
            provider: .xiaomiMiMo,
            providerVoiceID: "mimo_v26_aria",
            languageCodes: ["en", "zh-Hans"],
            languageTag: "EN / 中文 · Official",
            subtitle: "Xiaomi MiMo expressive bilingual narrator (English & Chinese)",
            primaryRGB: (0.99, 0.42, 0.16),
            secondaryRGB: (0.99, 0.68, 0.30),
            accentRGB: (0.99, 0.86, 0.54)
        ),
        TTSVoiceOption(
            id: "mimo_orion",
            displayName: "MiMo Orion",
            provider: .xiaomiMiMo,
            providerVoiceID: "mimo_v26_orion",
            languageCodes: ["en", "zh-Hans"],
            languageTag: "EN / 中文 · Official",
            subtitle: "Xiaomi MiMo calm deep podcast voice (English & Chinese)",
            primaryRGB: (0.18, 0.22, 0.32),
            secondaryRGB: (0.98, 0.46, 0.18),
            accentRGB: (0.42, 0.52, 0.68)
        ),
        TTSVoiceOption(
            id: "mimo_luna",
            displayName: "MiMo Luna",
            provider: .xiaomiMiMo,
            providerVoiceID: "mimo_v26_luna",
            languageCodes: ["en", "zh-Hans"],
            languageTag: "EN / 中文 · Official",
            subtitle: "Xiaomi MiMo soft storytelling voice for evening reading",
            primaryRGB: (0.36, 0.44, 0.96),
            secondaryRGB: (0.64, 0.58, 0.98),
            accentRGB: (0.84, 0.80, 0.99)
        ),

        // MARK: - Fish Audio Official Voices (中文)
        TTSVoiceOption(
            id: "fish_yutong",
            displayName: "语彤 Yutong",
            provider: .fishAudio,
            providerVoiceID: "fish_official_yutong",
            languageCodes: ["zh-Hans"],
            languageTag: "中文 · 女性 · 年轻",
            subtitle: "声音清晰自然，表达流畅，适合语音助手与播报",
            primaryRGB: (0.93, 0.72, 0.56),
            secondaryRGB: (0.58, 0.76, 0.78),
            accentRGB: (0.98, 0.88, 0.76)
        ),
        TTSVoiceOption(
            id: "fish_zixuan",
            displayName: "梓轩 Zixuan",
            provider: .fishAudio,
            providerVoiceID: "fish_official_zixuan",
            languageCodes: ["zh-Hans"],
            languageTag: "中文 · 男性 · 年轻",
            subtitle: "声音清晰自然，适合长文朗读与播客对谈",
            primaryRGB: (0.98, 0.78, 0.36),
            secondaryRGB: (0.60, 0.80, 0.96),
            accentRGB: (0.99, 0.90, 0.62)
        ),
        TTSVoiceOption(
            id: "fish_xiaotong",
            displayName: "晓彤 Xiaotong",
            provider: .fishAudio,
            providerVoiceID: "fish_official_xiaotong",
            languageCodes: ["zh-Hans"],
            languageTag: "中文 · 女性 · 年轻",
            subtitle: "自然温和的普通话女声，适合深度阅读",
            primaryRGB: (0.97, 0.70, 0.50),
            secondaryRGB: (0.52, 0.86, 0.80),
            accentRGB: (0.99, 0.84, 0.68)
        ),
        TTSVoiceOption(
            id: "fish_jianguo",
            displayName: "建国 Jianguo",
            provider: .fishAudio,
            providerVoiceID: "fish_official_jianguo",
            languageCodes: ["zh-Hans"],
            languageTag: "中文 · 男性 · 中年",
            subtitle: "沉稳浑厚的成熟男声，适合深度评论与人物传记",
            primaryRGB: (0.28, 0.82, 0.56),
            secondaryRGB: (0.52, 0.92, 0.74),
            accentRGB: (0.76, 0.96, 0.86)
        ),
        TTSVoiceOption(
            id: "fish_shihan",
            displayName: "诗涵 Shihan",
            provider: .fishAudio,
            providerVoiceID: "fish_official_shihan",
            languageCodes: ["zh-Hans"],
            languageTag: "中文 · 女性 · 年轻",
            subtitle: "清亮柔和的叙述风格，适合散文与故事",
            primaryRGB: (0.98, 0.58, 0.52),
            secondaryRGB: (0.99, 0.78, 0.66),
            accentRGB: (0.96, 0.44, 0.52)
        ),
        TTSVoiceOption(
            id: "fish_haoran",
            displayName: "浩然 Haoran",
            provider: .fishAudio,
            providerVoiceID: "fish_official_haoran",
            languageCodes: ["zh-Hans"],
            languageTag: "中文 · 男性",
            subtitle: "清爽利落的播报音色，适合科技与商业文章",
            primaryRGB: (0.24, 0.80, 0.82),
            secondaryRGB: (0.54, 0.92, 0.86),
            accentRGB: (0.74, 0.96, 0.96)
        ),
        TTSVoiceOption(
            id: "fish_chenghan",
            displayName: "承翰 Chenghan",
            provider: .fishAudio,
            providerVoiceID: "fish_official_chenghan",
            languageCodes: ["zh-Hans"],
            languageTag: "中文 · 男性 · 年轻",
            subtitle: "沉静专注的朗读音色，适合长篇技术与历史",
            primaryRGB: (0.14, 0.36, 0.86),
            secondaryRGB: (0.36, 0.62, 0.96),
            accentRGB: (0.56, 0.78, 0.99)
        ),
        TTSVoiceOption(
            id: "fish_bohan",
            displayName: "柏翰 Bohan",
            provider: .fishAudio,
            providerVoiceID: "fish_official_bohan",
            languageCodes: ["zh-Hans"],
            languageTag: "中文 · 男性 · 年轻",
            subtitle: "温和通透的台湾腔男声，节奏舒缓耐听",
            primaryRGB: (0.48, 0.28, 0.92),
            secondaryRGB: (0.68, 0.46, 0.98),
            accentRGB: (0.80, 0.66, 0.99)
        ),
        TTSVoiceOption(
            id: "fish_yating",
            displayName: "雅婷 Ya-Ting",
            provider: .fishAudio,
            providerVoiceID: "fish_official_yating",
            languageCodes: ["zh-Hans"],
            languageTag: "中文 · 女性",
            subtitle: "富有表现力的播客女声，适合专栏与访谈",
            primaryRGB: (0.96, 0.22, 0.56),
            secondaryRGB: (0.99, 0.56, 0.74),
            accentRGB: (0.99, 0.80, 0.88)
        ),

        // MARK: - Microsoft Edge TTS Official Neural Voices (中文)
        TTSVoiceOption(
            id: "edge_zh_xiaoxiao",
            displayName: "晓晓 Xiaoxiao",
            provider: .edgeTTS,
            providerVoiceID: "zh-CN-XiaoxiaoNeural",
            languageCodes: ["zh-Hans"],
            languageTag: "中文 (简体) · Neural",
            subtitle: "Microsoft Edge 官方旗舰中文女声，清晰流畅",
            primaryRGB: (0.08, 0.66, 0.62),
            secondaryRGB: (0.30, 0.82, 0.74),
            accentRGB: (0.70, 0.96, 0.90)
        ),
        TTSVoiceOption(
            id: "edge_zh_yunxi",
            displayName: "云希 Yunxi",
            provider: .edgeTTS,
            providerVoiceID: "zh-CN-YunxiNeural",
            languageCodes: ["zh-Hans"],
            languageTag: "中文 (简体) · Neural",
            subtitle: "Microsoft Edge 官方阳光男声，适合科技与评论",
            primaryRGB: (0.22, 0.48, 0.94),
            secondaryRGB: (0.48, 0.70, 0.98),
            accentRGB: (0.76, 0.88, 0.99)
        ),

        // MARK: - Microsoft Edge TTS Official Neural Voices (日本語 / 한국어 / Español / Français)
        TTSVoiceOption(
            id: "edge_ja_nanami",
            displayName: "Nanami (ja-JP)",
            provider: .edgeTTS,
            providerVoiceID: "ja-JP-NanamiNeural",
            languageCodes: ["ja"],
            languageTag: "日本語 · Female · Neural",
            subtitle: "Microsoft Edge 公式日本語女性ナレーター",
            primaryRGB: (0.92, 0.36, 0.56),
            secondaryRGB: (0.98, 0.64, 0.76),
            accentRGB: (0.99, 0.84, 0.90)
        ),
        TTSVoiceOption(
            id: "edge_ja_keita",
            displayName: "Keita (ja-JP)",
            provider: .edgeTTS,
            providerVoiceID: "ja-JP-KeitaNeural",
            languageCodes: ["ja"],
            languageTag: "日本語 · Male · Neural",
            subtitle: "Microsoft Edge 公式日本語男性ナレーター",
            primaryRGB: (0.20, 0.44, 0.78),
            secondaryRGB: (0.46, 0.68, 0.92),
            accentRGB: (0.76, 0.88, 0.98)
        ),
        TTSVoiceOption(
            id: "edge_ko_sunhi",
            displayName: "Sun-Hi (ko-KR)",
            provider: .edgeTTS,
            providerVoiceID: "ko-KR-SunHiNeural",
            languageCodes: ["ko"],
            languageTag: "한국어 · Female · Neural",
            subtitle: "Microsoft Edge 공식 한국어 여성 내레이터",
            primaryRGB: (0.42, 0.36, 0.92),
            secondaryRGB: (0.64, 0.58, 0.98),
            accentRGB: (0.84, 0.80, 0.99)
        ),
        TTSVoiceOption(
            id: "edge_ko_injoon",
            displayName: "InJoon (ko-KR)",
            provider: .edgeTTS,
            providerVoiceID: "ko-KR-InJoonNeural",
            languageCodes: ["ko"],
            languageTag: "한국어 · Male · Neural",
            subtitle: "Microsoft Edge 공식 한국어 남성 내레이터",
            primaryRGB: (0.14, 0.54, 0.74),
            secondaryRGB: (0.36, 0.74, 0.88),
            accentRGB: (0.68, 0.90, 0.96)
        ),
        TTSVoiceOption(
            id: "edge_es_elvira",
            displayName: "Elvira (es-ES)",
            provider: .edgeTTS,
            providerVoiceID: "es-ES-ElviraNeural",
            languageCodes: ["es"],
            languageTag: "Español · Female · Neural",
            subtitle: "Voz neuronal oficial en español para lectura larga",
            primaryRGB: (0.94, 0.48, 0.22),
            secondaryRGB: (0.98, 0.72, 0.42),
            accentRGB: (0.99, 0.88, 0.68)
        ),
        TTSVoiceOption(
            id: "edge_es_alvaro",
            displayName: "Alvaro (es-ES)",
            provider: .edgeTTS,
            providerVoiceID: "es-ES-AlvaroNeural",
            languageCodes: ["es"],
            languageTag: "Español · Male · Neural",
            subtitle: "Narrador neuronal oficial en español",
            primaryRGB: (0.76, 0.28, 0.24),
            secondaryRGB: (0.92, 0.52, 0.42),
            accentRGB: (0.98, 0.78, 0.70)
        ),
        TTSVoiceOption(
            id: "edge_fr_denise",
            displayName: "Denise (fr-FR)",
            provider: .edgeTTS,
            providerVoiceID: "fr-FR-DeniseNeural",
            languageCodes: ["fr"],
            languageTag: "Français · Female · Neural",
            subtitle: "Voix neuronale officielle en français, claire et naturelle",
            primaryRGB: (0.20, 0.42, 0.88),
            secondaryRGB: (0.48, 0.64, 0.96),
            accentRGB: (0.78, 0.86, 0.99)
        ),
        TTSVoiceOption(
            id: "edge_fr_henri",
            displayName: "Henri (fr-FR)",
            provider: .edgeTTS,
            providerVoiceID: "fr-FR-HenriNeural",
            languageCodes: ["fr"],
            languageTag: "Français · Male · Neural",
            subtitle: "Narrateur neuronal officiel en français pour essais et presse",
            primaryRGB: (0.16, 0.30, 0.64),
            secondaryRGB: (0.38, 0.54, 0.84),
            accentRGB: (0.68, 0.78, 0.96)
        ),
    ]

    public static func normalizedLanguageCode(_ langCode: String) -> String {
        let lower = langCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("zh") { return "zh-Hans" }
        if lower.hasPrefix("ja") { return "ja" }
        if lower.hasPrefix("ko") { return "ko" }
        if lower.hasPrefix("es") { return "es" }
        if lower.hasPrefix("fr") { return "fr" }
        return "en"
    }

    public static func languageDisplayName(for langCode: String) -> String {
        switch normalizedLanguageCode(langCode) {
        case "zh-Hans": return "中文"
        case "ja": return "日本語"
        case "ko": return "한국어"
        case "es": return "Español"
        case "fr": return "Français"
        default: return "English"
        }
    }

    public static func voices(forLanguageCode langCode: String, provider: TTSProviderKind? = nil) -> [TTSVoiceOption] {
        let normalized = normalizedLanguageCode(langCode)
        let matching = allVoices.filter { $0.languageCodes.contains(normalized) }
        guard let provider else { return matching }
        return matching.filter { $0.provider == provider }
    }

    public static func availableProviders(forLanguageCode langCode: String) -> [TTSProviderKind] {
        let normalized = normalizedLanguageCode(langCode)
        return TTSProviderKind.allCases.filter { provider in
            allVoices.contains { $0.provider == provider && $0.languageCodes.contains(normalized) }
        }
    }

    public static var defaultVoice: TTSVoiceOption {
        defaultVoice(forLanguageCode: "en")
    }

    /// Issue #6: Per-language default voice persisted in UserDefaults (zero-cost Edge Neural default).
    public static func defaultVoice(forLanguageCode langCode: String) -> TTSVoiceOption {
        let normalized = normalizedLanguageCode(langCode)
        let key = "readerpod.audio.defaultVoice.\(normalized)"
        if let saved = UserDefaults.standard.string(forKey: key),
           let match = allVoices.first(where: { ($0.displayName == saved || $0.id == saved) && $0.languageCodes.contains(normalized) }) {
            return match
        }
        let fallbackID: String
        switch normalized {
        case "zh-Hans": fallbackID = "edge_zh_xiaoxiao"
        case "ja": fallbackID = "edge_ja_nanami"
        case "ko": fallbackID = "edge_ko_sunhi"
        case "es": fallbackID = "edge_es_elvira"
        case "fr": fallbackID = "edge_fr_denise"
        default: fallbackID = "edge_en_aria"
        }
        return allVoices.first(where: { $0.id == fallbackID }) ?? allVoices[0]
    }

    public static func setDefaultVoice(_ voice: TTSVoiceOption, forLanguageCode langCode: String) {
        let normalized = normalizedLanguageCode(langCode)
        UserDefaults.standard.set(voice.displayName, forKey: "readerpod.audio.defaultVoice.\(normalized)")
    }

    public static func voice(named name: String) -> TTSVoiceOption {
        allVoices.first(where: { $0.displayName == name || $0.id == name }) ?? defaultVoice
    }
}

/// Interactive Voice Picker Sheet featuring animated `VoiceOrbView` icons per official voice.
public struct VoicePickerSheet: View {
    @Bindable var controller: AudioPlayerController
    @Environment(\.dismiss) private var dismiss
    @State private var selectedProviderFilter: TTSProviderKind? = nil
    @State private var loadingPreviewVoiceID: String? = nil
    @State private var lastPreviewedVoiceName: String? = nil
    @State private var previewStartedAt: Date? = nil
    @State private var didUserStopPreview: Bool = false
    @State private var previewErrorMessage: String? = nil
    @State private var previewLoadingTask: Task<Void, Never>? = nil

    private var activeLanguageCode: String {
        controller.activeSpokenLanguageCode
    }

    private var availableProviders: [TTSProviderKind] {
        TTSVoiceCatalog.availableProviders(forLanguageCode: activeLanguageCode)
    }

    private var filteredVoices: [TTSVoiceOption] {
        let effectiveFilter = selectedProviderFilter.flatMap { availableProviders.contains($0) ? $0 : nil }
        return TTSVoiceCatalog.voices(forLanguageCode: activeLanguageCode, provider: effectiveFilter)
    }

    public init(controller: AudioPlayerController) {
        self.controller = controller
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Provider Filter Pills — only show providers that offer voices for the active reading language.
                if availableProviders.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            providerChip(title: "All Voices", provider: nil)
                            ForEach(availableProviders) { provider in
                                providerChip(title: provider.displayName, provider: provider)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }
                }

                List {
                    Section {
                        ForEach(filteredVoices) { voice in
                            let isSelected = controller.selectedVoiceName == voice.displayName
                            let isPreviewing = controller.previewingVoiceID == voice.id
                            let isLoadingPreview = loadingPreviewVoiceID == voice.id && isPreviewing

                            HStack(spacing: 12) {
                                Button {
                                    controller.selectVoice(voice.displayName)
                                    dismiss()
                                } label: {
                                    HStack(spacing: 14) {
                                        VoiceOrbView(
                                            primaryColor: voice.primaryColor,
                                            secondaryColor: voice.secondaryColor,
                                            accentColor: voice.accentColor,
                                            size: 40,
                                            seed: voice.orbSeed,
                                            isAnimating: isSelected && controller.isPlaying
                                        )

                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 6) {
                                                Text(voice.displayName)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(.primary)
                                                Text(voice.provider.badgeLabel)
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                            }

                                            Text(voice.languageTag)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)

                                            Text(voice.subtitle)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }

                                        Spacer(minLength: 6)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    handlePreviewTap(for: voice)
                                } label: {
                                    Group {
                                        if isLoadingPreview {
                                            ProgressView()
                                                .controlSize(.small)
                                        } else {
                                            Image(systemName: isPreviewing ? "stop.circle.fill" : "play.circle")
                                                .font(.title3)
                                                .foregroundStyle(isPreviewing ? Color.accentColor : Color.secondary)
                                        }
                                    }
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(isPreviewing ? "Stop preview of \(voice.displayName)" : "Preview \(voice.displayName)")

                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.title3)
                                        .foregroundStyle(Color.accentColor)
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("\(TTSVoiceCatalog.languageDisplayName(for: activeLanguageCode)) Voices")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .onChange(of: controller.previewingVoiceID) { oldValue, newValue in
                if newValue == nil {
                    previewLoadingTask?.cancel()
                    let wasLoading = loadingPreviewVoiceID != nil && loadingPreviewVoiceID == oldValue
                    let elapsed = previewStartedAt.map { Date().timeIntervalSince($0) } ?? .infinity
                    loadingPreviewVoiceID = nil
                    previewStartedAt = nil
                    if !didUserStopPreview && (wasLoading || elapsed < 1.2), let voiceName = lastPreviewedVoiceName {
                        previewErrorMessage = "Unable to play preview for \(voiceName). Check your connection and try again."
                    }
                    didUserStopPreview = false
                }
            }
            .onDisappear {
                previewLoadingTask?.cancel()
            }
            .alert(
                "Voice Preview Unavailable",
                isPresented: Binding(
                    get: { previewErrorMessage != nil },
                    set: { if !$0 { previewErrorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(previewErrorMessage ?? "")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
    }

    private func handlePreviewTap(for voice: TTSVoiceOption) {
        previewLoadingTask?.cancel()
        if controller.previewingVoiceID == voice.id {
            didUserStopPreview = true
            loadingPreviewVoiceID = nil
            previewStartedAt = nil
            controller.previewVoice(voice)
            return
        }

        didUserStopPreview = false
        loadingPreviewVoiceID = voice.id
        lastPreviewedVoiceName = voice.displayName
        previewStartedAt = Date()
        controller.previewVoice(voice)

        let targetID = voice.id
        previewLoadingTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(650))
            if !Task.isCancelled && loadingPreviewVoiceID == targetID {
                loadingPreviewVoiceID = nil
            }
        }
    }

    private func providerChip(title: String, provider: TTSProviderKind?) -> some View {
        let isSelected = selectedProviderFilter == provider
        return Button {
            withAnimation(.snappy(duration: 0.2)) {
                selectedProviderFilter = provider
            }
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isSelected ? Color(uiColor: .systemBackground) : Color.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    isSelected ? Color.primary : Color(uiColor: .secondarySystemGroupedBackground),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }
}
