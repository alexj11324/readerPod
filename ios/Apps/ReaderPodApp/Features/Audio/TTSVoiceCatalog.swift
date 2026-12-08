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
        // MARK: - Fish Audio Official Voices (English)
        TTSVoiceOption(
            id: "fish_en_sarah",
            displayName: "Sarah",
            provider: .fishAudio,
            providerVoiceID: "fish_official_sarah",
            languageCodes: ["en"],
            languageTag: "Warm · Female",
            subtitle: "Warm, expressive storytelling voice for long-form essays",
            primaryRGB: (0.48, 0.22, 0.24),
            secondaryRGB: (0.86, 0.48, 0.34),
            accentRGB: (0.98, 0.80, 0.62)
        ),
        TTSVoiceOption(
            id: "fish_en_adrian",
            displayName: "Adrian",
            provider: .fishAudio,
            providerVoiceID: "fish_official_adrian",
            languageCodes: ["en"],
            languageTag: "Editorial · Male",
            subtitle: "Crisp, authoritative narrator for news & analysis",
            primaryRGB: (0.14, 0.20, 0.34),
            secondaryRGB: (0.42, 0.36, 0.44),
            accentRGB: (0.86, 0.60, 0.46)
        ),
        TTSVoiceOption(
            id: "fish_en_eleanor",
            displayName: "Eleanor",
            provider: .fishAudio,
            providerVoiceID: "fish_official_eleanor",
            languageCodes: ["en"],
            languageTag: "British · Female",
            subtitle: "Calm, literary British voice for features & books",
            primaryRGB: (0.36, 0.24, 0.56),
            secondaryRGB: (0.64, 0.56, 0.78),
            accentRGB: (0.82, 0.94, 0.86)
        ),
        TTSVoiceOption(
            id: "fish_en_marcus",
            displayName: "Marcus",
            provider: .fishAudio,
            providerVoiceID: "fish_official_marcus",
            languageCodes: ["en"],
            languageTag: "Podcast · Male",
            subtitle: "Deep, relaxed conversational host for tech & culture",
            primaryRGB: (0.08, 0.34, 0.30),
            secondaryRGB: (0.18, 0.58, 0.50),
            accentRGB: (0.68, 0.90, 0.78)
        ),

        // MARK: - Xiaomi MiMo Official Voices (Multilingual)
        TTSVoiceOption(
            id: "mimo_aria",
            displayName: "MiMo Aria",
            provider: .xiaomiMiMo,
            providerVoiceID: "mimo_v26_aria",
            languageCodes: ["en", "zh-Hans", "ja", "ko", "es", "fr"],
            languageTag: "Expressive · Female",
            subtitle: "Nuanced, emotive narrator with natural pacing",
            primaryRGB: (0.66, 0.22, 0.14),
            secondaryRGB: (0.94, 0.52, 0.20),
            accentRGB: (0.99, 0.84, 0.50)
        ),
        TTSVoiceOption(
            id: "mimo_orion",
            displayName: "MiMo Orion",
            provider: .xiaomiMiMo,
            providerVoiceID: "mimo_v26_orion",
            languageCodes: ["en", "zh-Hans", "ja", "ko", "es", "fr"],
            languageTag: "Deep · Male",
            subtitle: "Calm, resonant podcast voice for deep dives",
            primaryRGB: (0.16, 0.18, 0.30),
            secondaryRGB: (0.76, 0.34, 0.18),
            accentRGB: (0.94, 0.68, 0.44)
        ),
        TTSVoiceOption(
            id: "mimo_luna",
            displayName: "MiMo Luna",
            provider: .xiaomiMiMo,
            providerVoiceID: "mimo_v26_luna",
            languageCodes: ["en", "zh-Hans", "ja", "ko", "es", "fr"],
            languageTag: "Soft · Female",
            subtitle: "Gentle storytelling voice for evening reading",
            primaryRGB: (0.24, 0.22, 0.58),
            secondaryRGB: (0.58, 0.44, 0.86),
            accentRGB: (0.92, 0.76, 0.96)
        ),
        TTSVoiceOption(
            id: "mimo_nova",
            displayName: "MiMo Nova",
            provider: .xiaomiMiMo,
            providerVoiceID: "mimo_v26_nova",
            languageCodes: ["en", "zh-Hans", "ja", "ko", "es", "fr"],
            languageTag: "Bright · Female",
            subtitle: "Clear, upbeat narrator for tech & briefings",
            primaryRGB: (0.12, 0.38, 0.56),
            secondaryRGB: (0.26, 0.72, 0.74),
            accentRGB: (0.78, 0.96, 0.92)
        ),

        // MARK: - Microsoft Edge TTS Official Neural Voices (English)
        TTSVoiceOption(
            id: "edge_en_aria",
            displayName: "Aria",
            provider: .edgeTTS,
            providerVoiceID: "en-US-AriaNeural",
            languageCodes: ["en"],
            languageTag: "American · Female",
            subtitle: "Natural, expressive narrator for everyday reading",
            primaryRGB: (0.12, 0.26, 0.62),
            secondaryRGB: (0.24, 0.64, 0.78),
            accentRGB: (0.76, 0.92, 0.98)
        ),
        TTSVoiceOption(
            id: "edge_en_guy",
            displayName: "Guy",
            provider: .edgeTTS,
            providerVoiceID: "en-US-GuyNeural",
            languageCodes: ["en"],
            languageTag: "American · Male",
            subtitle: "Clear, steady news & essay narrator",
            primaryRGB: (0.10, 0.36, 0.28),
            secondaryRGB: (0.26, 0.68, 0.48),
            accentRGB: (0.76, 0.94, 0.76)
        ),
        TTSVoiceOption(
            id: "edge_en_jenny",
            displayName: "Jenny",
            provider: .edgeTTS,
            providerVoiceID: "en-US-JennyNeural",
            languageCodes: ["en"],
            languageTag: "American · Female",
            subtitle: "Warm, conversational voice for long-form articles",
            primaryRGB: (0.58, 0.18, 0.28),
            secondaryRGB: (0.90, 0.50, 0.32),
            accentRGB: (0.98, 0.84, 0.68)
        ),
        TTSVoiceOption(
            id: "edge_en_andrew",
            displayName: "Andrew",
            provider: .edgeTTS,
            providerVoiceID: "en-US-AndrewNeural",
            languageCodes: ["en"],
            languageTag: "American · Male",
            subtitle: "Confident, warm podcast-style voice",
            primaryRGB: (0.30, 0.14, 0.56),
            secondaryRGB: (0.72, 0.30, 0.64),
            accentRGB: (0.96, 0.72, 0.88)
        ),
        TTSVoiceOption(
            id: "edge_en_sonia",
            displayName: "Sonia",
            provider: .edgeTTS,
            providerVoiceID: "en-GB-SoniaNeural",
            languageCodes: ["en"],
            languageTag: "British · Female",
            subtitle: "Crisp British narrator for journalism & literature",
            primaryRGB: (0.44, 0.20, 0.30),
            secondaryRGB: (0.82, 0.44, 0.36),
            accentRGB: (0.98, 0.82, 0.62)
        ),

        // MARK: - Fish Audio Official Voices (中文)
        TTSVoiceOption(
            id: "fish_yutong",
            displayName: "语彤",
            provider: .fishAudio,
            providerVoiceID: "fish_official_yutong",
            languageCodes: ["zh-Hans"],
            languageTag: "女性 · 年轻",
            subtitle: "声音清晰自然，表达流畅，适合播报与长文",
            primaryRGB: (0.58, 0.30, 0.26),
            secondaryRGB: (0.88, 0.62, 0.48),
            accentRGB: (0.98, 0.88, 0.76)
        ),
        TTSVoiceOption(
            id: "fish_zixuan",
            displayName: "梓轩",
            provider: .fishAudio,
            providerVoiceID: "fish_official_zixuan",
            languageCodes: ["zh-Hans"],
            languageTag: "男性 · 年轻",
            subtitle: "声音清晰自然，适合长文朗读与播客对谈",
            primaryRGB: (0.48, 0.34, 0.14),
            secondaryRGB: (0.86, 0.66, 0.28),
            accentRGB: (0.98, 0.90, 0.66)
        ),
        TTSVoiceOption(
            id: "fish_xiaotong",
            displayName: "晓彤",
            provider: .fishAudio,
            providerVoiceID: "fish_official_xiaotong",
            languageCodes: ["zh-Hans"],
            languageTag: "女性 · 年轻",
            subtitle: "自然温和的普通话女声，适合深度阅读",
            primaryRGB: (0.16, 0.44, 0.44),
            secondaryRGB: (0.84, 0.56, 0.44),
            accentRGB: (0.96, 0.86, 0.74)
        ),
        TTSVoiceOption(
            id: "fish_jianguo",
            displayName: "建国",
            provider: .fishAudio,
            providerVoiceID: "fish_official_jianguo",
            languageCodes: ["zh-Hans"],
            languageTag: "男性 · 中年",
            subtitle: "沉稳浑厚的成熟男声，适合深度评论与传记",
            primaryRGB: (0.10, 0.38, 0.26),
            secondaryRGB: (0.28, 0.70, 0.48),
            accentRGB: (0.76, 0.94, 0.82)
        ),
        TTSVoiceOption(
            id: "fish_shihan",
            displayName: "诗涵",
            provider: .fishAudio,
            providerVoiceID: "fish_official_shihan",
            languageCodes: ["zh-Hans"],
            languageTag: "女性 · 年轻",
            subtitle: "清亮柔和的叙述风格，适合散文与故事",
            primaryRGB: (0.62, 0.20, 0.30),
            secondaryRGB: (0.92, 0.52, 0.48),
            accentRGB: (0.98, 0.82, 0.74)
        ),
        TTSVoiceOption(
            id: "fish_haoran",
            displayName: "浩然",
            provider: .fishAudio,
            providerVoiceID: "fish_official_haoran",
            languageCodes: ["zh-Hans"],
            languageTag: "男性",
            subtitle: "清爽利落的播报音色，适合科技与商业文章",
            primaryRGB: (0.10, 0.36, 0.48),
            secondaryRGB: (0.24, 0.72, 0.76),
            accentRGB: (0.76, 0.96, 0.96)
        ),
        TTSVoiceOption(
            id: "fish_chenghan",
            displayName: "承翰",
            provider: .fishAudio,
            providerVoiceID: "fish_official_chenghan",
            languageCodes: ["zh-Hans"],
            languageTag: "男性 · 年轻",
            subtitle: "沉静专注的朗读音色，适合长篇技术与历史",
            primaryRGB: (0.12, 0.22, 0.56),
            secondaryRGB: (0.34, 0.54, 0.88),
            accentRGB: (0.72, 0.86, 0.99)
        ),
        TTSVoiceOption(
            id: "fish_bohan",
            displayName: "柏翰",
            provider: .fishAudio,
            providerVoiceID: "fish_official_bohan",
            languageCodes: ["zh-Hans"],
            languageTag: "男性 · 台湾",
            subtitle: "温和通透的台湾腔男声，节奏舒缓耐听",
            primaryRGB: (0.28, 0.16, 0.58),
            secondaryRGB: (0.58, 0.38, 0.86),
            accentRGB: (0.86, 0.74, 0.98)
        ),
        TTSVoiceOption(
            id: "fish_yating",
            displayName: "雅婷",
            provider: .fishAudio,
            providerVoiceID: "fish_official_yating",
            languageCodes: ["zh-Hans"],
            languageTag: "女性",
            subtitle: "富有表现力的播客女声，适合专栏与访谈",
            primaryRGB: (0.56, 0.14, 0.38),
            secondaryRGB: (0.90, 0.42, 0.64),
            accentRGB: (0.98, 0.78, 0.88)
        ),

        // MARK: - Microsoft Edge TTS Official Neural Voices (中文)
        TTSVoiceOption(
            id: "edge_zh_xiaoxiao",
            displayName: "晓晓",
            provider: .edgeTTS,
            providerVoiceID: "zh-CN-XiaoxiaoNeural",
            languageCodes: ["zh-Hans"],
            languageTag: "女性 · Neural",
            subtitle: "旗舰自然女声，清晰流畅",
            primaryRGB: (0.08, 0.40, 0.40),
            secondaryRGB: (0.24, 0.74, 0.68),
            accentRGB: (0.74, 0.96, 0.90)
        ),
        TTSVoiceOption(
            id: "edge_zh_yunxi",
            displayName: "云希",
            provider: .edgeTTS,
            providerVoiceID: "zh-CN-YunxiNeural",
            languageCodes: ["zh-Hans"],
            languageTag: "男性 · Neural",
            subtitle: "阳光自然男声，适合科技与评论",
            primaryRGB: (0.14, 0.30, 0.62),
            secondaryRGB: (0.40, 0.62, 0.92),
            accentRGB: (0.78, 0.90, 0.99)
        ),

        // MARK: - Multilingual Official Voices (日本語 / 한국어 / Español / Français)
        TTSVoiceOption(
            id: "fish_ja_haruka",
            displayName: "Haruka",
            provider: .fishAudio,
            providerVoiceID: "fish_official_haruka",
            languageCodes: ["ja"],
            languageTag: "女性",
            subtitle: "穏やかで自然な長文朗読ボイス",
            primaryRGB: (0.58, 0.20, 0.36),
            secondaryRGB: (0.92, 0.56, 0.68),
            accentRGB: (0.99, 0.84, 0.90)
        ),
        TTSVoiceOption(
            id: "edge_ja_nanami",
            displayName: "Nanami",
            provider: .edgeTTS,
            providerVoiceID: "ja-JP-NanamiNeural",
            languageCodes: ["ja"],
            languageTag: "女性",
            subtitle: "クリアで聴きやすい標準ナレーター",
            primaryRGB: (0.44, 0.24, 0.52),
            secondaryRGB: (0.78, 0.48, 0.74),
            accentRGB: (0.96, 0.82, 0.94)
        ),
        TTSVoiceOption(
            id: "edge_ja_keita",
            displayName: "Keita",
            provider: .edgeTTS,
            providerVoiceID: "ja-JP-KeitaNeural",
            languageCodes: ["ja"],
            languageTag: "男性",
            subtitle: "落ち着いたニュース・解説ナレーター",
            primaryRGB: (0.14, 0.28, 0.54),
            secondaryRGB: (0.38, 0.58, 0.84),
            accentRGB: (0.76, 0.88, 0.98)
        ),
        TTSVoiceOption(
            id: "fish_ko_jihoon",
            displayName: "Jihoon",
            provider: .fishAudio,
            providerVoiceID: "fish_official_jihoon",
            languageCodes: ["ko"],
            languageTag: "남성",
            subtitle: "차분하고 명료한 장문 내레이션",
            primaryRGB: (0.12, 0.34, 0.48),
            secondaryRGB: (0.32, 0.66, 0.80),
            accentRGB: (0.74, 0.92, 0.96)
        ),
        TTSVoiceOption(
            id: "edge_ko_sunhi",
            displayName: "Sun-Hi",
            provider: .edgeTTS,
            providerVoiceID: "ko-KR-SunHiNeural",
            languageCodes: ["ko"],
            languageTag: "여성",
            subtitle: "자연스럽고 부드러운 여성 내레이터",
            primaryRGB: (0.30, 0.22, 0.62),
            secondaryRGB: (0.58, 0.48, 0.90),
            accentRGB: (0.86, 0.82, 0.99)
        ),
        TTSVoiceOption(
            id: "edge_ko_injoon",
            displayName: "InJoon",
            provider: .edgeTTS,
            providerVoiceID: "ko-KR-InJoonNeural",
            languageCodes: ["ko"],
            languageTag: "남성",
            subtitle: "깊고 안정적인 뉴스·칼럼 내레이터",
            primaryRGB: (0.14, 0.38, 0.34),
            secondaryRGB: (0.34, 0.68, 0.60),
            accentRGB: (0.76, 0.94, 0.88)
        ),
        TTSVoiceOption(
            id: "fish_es_mateo",
            displayName: "Mateo",
            provider: .fishAudio,
            providerVoiceID: "fish_official_mateo",
            languageCodes: ["es"],
            languageTag: "Masculino",
            subtitle: "Voz cálida y natural para lectura larga",
            primaryRGB: (0.56, 0.24, 0.16),
            secondaryRGB: (0.88, 0.52, 0.28),
            accentRGB: (0.99, 0.84, 0.64)
        ),
        TTSVoiceOption(
            id: "edge_es_elvira",
            displayName: "Elvira",
            provider: .edgeTTS,
            providerVoiceID: "es-ES-ElviraNeural",
            languageCodes: ["es"],
            languageTag: "Femenino",
            subtitle: "Voz clara y expresiva para artículos",
            primaryRGB: (0.62, 0.20, 0.26),
            secondaryRGB: (0.92, 0.56, 0.36),
            accentRGB: (0.99, 0.86, 0.68)
        ),
        TTSVoiceOption(
            id: "edge_es_alvaro",
            displayName: "Alvaro",
            provider: .edgeTTS,
            providerVoiceID: "es-ES-AlvaroNeural",
            languageCodes: ["es"],
            languageTag: "Masculino",
            subtitle: "Narrador profesional para prensa y ensayos",
            primaryRGB: (0.38, 0.16, 0.22),
            secondaryRGB: (0.74, 0.36, 0.32),
            accentRGB: (0.96, 0.74, 0.66)
        ),
        TTSVoiceOption(
            id: "fish_fr_camille",
            displayName: "Camille",
            provider: .fishAudio,
            providerVoiceID: "fish_official_camille",
            languageCodes: ["fr"],
            languageTag: "Féminin",
            subtitle: "Voix chaleureuse et fluide pour essais",
            primaryRGB: (0.36, 0.20, 0.52),
            secondaryRGB: (0.74, 0.44, 0.66),
            accentRGB: (0.96, 0.80, 0.88)
        ),
        TTSVoiceOption(
            id: "edge_fr_denise",
            displayName: "Denise",
            provider: .edgeTTS,
            providerVoiceID: "fr-FR-DeniseNeural",
            languageCodes: ["fr"],
            languageTag: "Féminin",
            subtitle: "Voix claire et naturelle pour lecture longue",
            primaryRGB: (0.14, 0.28, 0.62),
            secondaryRGB: (0.42, 0.56, 0.88),
            accentRGB: (0.80, 0.88, 0.99)
        ),
        TTSVoiceOption(
            id: "edge_fr_henri",
            displayName: "Henri",
            provider: .edgeTTS,
            providerVoiceID: "fr-FR-HenriNeural",
            languageCodes: ["fr"],
            languageTag: "Masculin",
            subtitle: "Narrateur posé pour presse et littérature",
            primaryRGB: (0.14, 0.22, 0.44),
            secondaryRGB: (0.36, 0.48, 0.74),
            accentRGB: (0.74, 0.82, 0.96)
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
                                            voiceID: voice.id,
                                            primaryColor: voice.primaryColor,
                                            secondaryColor: voice.secondaryColor,
                                            accentColor: voice.accentColor,
                                            size: 44,
                                            seed: voice.orbSeed,
                                            isAnimating: isSelected && controller.isPlaying
                                        )

                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 6) {
                                                Text(voice.displayName)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                Text(voice.provider.badgeLabel)
                                                    .font(.caption2.weight(.medium))
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                                    .lineLimit(1)
                                            }

                                            Text("\(voice.languageTag) · \(voice.subtitle)")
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
