import ReaderPodCore
import SwiftUI

public enum TTSVoiceTier: String, CaseIterable, Identifiable, Sendable {
    case premium
    case enhanced

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .premium: return String(localized: "Frontier · Pro")
        case .enhanced: return String(localized: "Standard")
        }
    }

    public var badgeLabel: String {
        switch self {
        case .premium: return String(localized: "PRO")
        case .enhanced: return String(localized: "Standard")
        }
    }
}

public enum TTSProviderKind: String, CaseIterable, Identifiable, Sendable {
    case fishAudio = "fish_audio"
    case xiaomiMiMo = "xiaomi_mimo"
    case edgeTTS = "edge_tts"

    public var id: String { rawValue }

    public var tier: TTSVoiceTier {
        switch self {
        case .fishAudio, .xiaomiMiMo: return .premium
        case .edgeTTS: return .enhanced
        }
    }

    public var displayName: String {
        tier.displayName
    }

    public var badgeLabel: String {
        tier.badgeLabel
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
    private static let offlineStandardPlaceholder = TTSVoiceOption(
        id: "edge_en_aria",
        displayName: "Ava",
        provider: .edgeTTS,
        providerVoiceID: "en-US-AvaNeural",
        languageCodes: ["en"],
        languageTag: "American · Female",
        subtitle: "Natural, expressive narrator for everyday reading",
        primaryRGB: (0.12, 0.26, 0.62),
        secondaryRGB: (0.24, 0.64, 0.78),
        accentRGB: (0.76, 0.92, 0.98)
    )

    /// Complete bundled voice definitions (Fish Audio, Xiaomi MiMo, and Edge Neural).
    /// User-facing APIs filter out `.xiaomiMiMo` whenever `LiveServicesManager.isFeatureEnabled(.mimoVoicesEnabled)` is `false`.
    private static let bundledVoices: [TTSVoiceOption] = [
        // MARK: - English Official Voices (Fish Audio: 8, Xiaomi MiMo: 4, Edge Neural: 5)
        TTSVoiceOption(
            id: "fish_en_aria",
            displayName: "Aria",
            provider: .fishAudio,
            providerVoiceID: "933563129e564b19a115bedd57b7406a",
            languageCodes: ["en"],
            languageTag: "Warm · Female",
            subtitle: "Expressive, natural voice for long-form essays",
            primaryRGB: (0.48, 0.22, 0.24),
            secondaryRGB: (0.86, 0.48, 0.34),
            accentRGB: (0.98, 0.80, 0.62)
        ),
        TTSVoiceOption(
            id: "fish_en_nova",
            displayName: "Nova",
            provider: .fishAudio,
            providerVoiceID: "b545c585f631496c914815291da4e893",
            languageCodes: ["en"],
            languageTag: "Bright · Female",
            subtitle: "Clear, modern voice for tech & journalism",
            primaryRGB: (0.12, 0.38, 0.56),
            secondaryRGB: (0.26, 0.72, 0.74),
            accentRGB: (0.78, 0.96, 0.92)
        ),
        TTSVoiceOption(
            id: "fish_en_paula",
            displayName: "Paula",
            provider: .fishAudio,
            providerVoiceID: "c2623f0c075b4492ac367989aee1576f",
            languageCodes: ["en"],
            languageTag: "Calm · Female",
            subtitle: "Steady, thoughtful narrator for deep reads",
            primaryRGB: (0.36, 0.24, 0.56),
            secondaryRGB: (0.64, 0.56, 0.78),
            accentRGB: (0.82, 0.94, 0.86)
        ),
        TTSVoiceOption(
            id: "fish_en_poppy",
            displayName: "Poppy",
            provider: .fishAudio,
            providerVoiceID: "bebd3797a58b4b3d9934bf86776b7d2b",
            languageCodes: ["en"],
            languageTag: "British · Female",
            subtitle: "Friendly Northern English storytelling voice",
            primaryRGB: (0.58, 0.18, 0.28),
            secondaryRGB: (0.90, 0.50, 0.32),
            accentRGB: (0.98, 0.84, 0.68)
        ),
        TTSVoiceOption(
            id: "fish_en_ethan",
            displayName: "Ethan",
            provider: .fishAudio,
            providerVoiceID: "536d3a5e000945adb7038665781a4aca",
            languageCodes: ["en"],
            languageTag: "Editorial · Male",
            subtitle: "Grounded, articulate narrator for news & commentary",
            primaryRGB: (0.14, 0.20, 0.34),
            secondaryRGB: (0.42, 0.36, 0.44),
            accentRGB: (0.86, 0.60, 0.46)
        ),
        TTSVoiceOption(
            id: "fish_en_atlas",
            displayName: "Atlas",
            provider: .fishAudio,
            providerVoiceID: "c5f56a6cc2ec4fa8920cb4c5889a3fb7",
            languageCodes: ["en"],
            languageTag: "Deep · Male",
            subtitle: "Rich, resonant narrator for history & biographies",
            primaryRGB: (0.08, 0.34, 0.30),
            secondaryRGB: (0.18, 0.58, 0.50),
            accentRGB: (0.68, 0.90, 0.78)
        ),
        TTSVoiceOption(
            id: "fish_en_max",
            displayName: "Max",
            provider: .fishAudio,
            providerVoiceID: "802e3bc2b27e49c2995d23ef70e6ac89",
            languageCodes: ["en"],
            languageTag: "Conversational · Male",
            subtitle: "Relaxed podcast-style voice for essays & interviews",
            primaryRGB: (0.48, 0.34, 0.14),
            secondaryRGB: (0.86, 0.66, 0.28),
            accentRGB: (0.98, 0.90, 0.66)
        ),
        TTSVoiceOption(
            id: "fish_en_adrian",
            displayName: "Adrian",
            provider: .fishAudio,
            providerVoiceID: "bf322df2096a46f18c579d0baa36f41d",
            languageCodes: ["en"],
            languageTag: "Crisp · Male",
            subtitle: "Authoritative voice for analysis & briefings",
            primaryRGB: (0.16, 0.18, 0.30),
            secondaryRGB: (0.76, 0.34, 0.18),
            accentRGB: (0.94, 0.68, 0.44)
        ),

        // Xiaomi MiMo Official English Presets
        TTSVoiceOption(
            id: "mimo_en_chloe",
            displayName: "Chloe",
            provider: .xiaomiMiMo,
            providerVoiceID: "Chloe",
            languageCodes: ["en"],
            languageTag: "Expressive · Female",
            subtitle: "Nuanced, emotive narrator with natural pacing",
            primaryRGB: (0.66, 0.22, 0.14),
            secondaryRGB: (0.94, 0.52, 0.20),
            accentRGB: (0.99, 0.84, 0.50)
        ),
        TTSVoiceOption(
            id: "mimo_en_mia",
            displayName: "Mia",
            provider: .xiaomiMiMo,
            providerVoiceID: "Mia",
            languageCodes: ["en"],
            languageTag: "Soft · Female",
            subtitle: "Gentle storytelling voice for evening reading",
            primaryRGB: (0.24, 0.22, 0.58),
            secondaryRGB: (0.58, 0.44, 0.86),
            accentRGB: (0.92, 0.76, 0.96)
        ),
        TTSVoiceOption(
            id: "mimo_en_milo",
            displayName: "Milo",
            provider: .xiaomiMiMo,
            providerVoiceID: "Milo",
            languageCodes: ["en"],
            languageTag: "Warm · Male",
            subtitle: "Natural conversational voice for long articles",
            primaryRGB: (0.10, 0.36, 0.28),
            secondaryRGB: (0.26, 0.68, 0.48),
            accentRGB: (0.76, 0.94, 0.76)
        ),
        TTSVoiceOption(
            id: "mimo_en_dean",
            displayName: "Dean",
            provider: .xiaomiMiMo,
            providerVoiceID: "Dean",
            languageCodes: ["en"],
            languageTag: "Deep · Male",
            subtitle: "Calm, resonant voice for deep dives & podcasts",
            primaryRGB: (0.30, 0.14, 0.56),
            secondaryRGB: (0.72, 0.30, 0.64),
            accentRGB: (0.96, 0.72, 0.88)
        ),

        // Microsoft Edge Neural Official English Voices
        offlineStandardPlaceholder,
        TTSVoiceOption(
            id: "edge_en_guy",
            displayName: "Guy",
            provider: .edgeTTS,
            providerVoiceID: "en-US-GuyNeural",
            languageCodes: ["en"],
            languageTag: "American · Male",
            subtitle: "Clear, steady news & essay narrator",
            primaryRGB: (0.16, 0.44, 0.44),
            secondaryRGB: (0.84, 0.56, 0.44),
            accentRGB: (0.96, 0.86, 0.74)
        ),
        TTSVoiceOption(
            id: "edge_en_jenny",
            displayName: "Jenny",
            provider: .edgeTTS,
            providerVoiceID: "en-US-JennyNeural",
            languageCodes: ["en"],
            languageTag: "American · Female",
            subtitle: "Warm, conversational voice for long-form articles",
            primaryRGB: (0.44, 0.20, 0.30),
            secondaryRGB: (0.82, 0.44, 0.36),
            accentRGB: (0.98, 0.82, 0.62)
        ),
        TTSVoiceOption(
            id: "edge_en_andrew",
            displayName: "Andrew",
            provider: .edgeTTS,
            providerVoiceID: "en-US-AndrewNeural",
            languageCodes: ["en"],
            languageTag: "American · Male",
            subtitle: "Confident, warm podcast-style voice",
            primaryRGB: (0.12, 0.22, 0.56),
            secondaryRGB: (0.34, 0.54, 0.88),
            accentRGB: (0.72, 0.86, 0.99)
        ),
        TTSVoiceOption(
            id: "edge_en_sonia",
            displayName: "Sonia",
            provider: .edgeTTS,
            providerVoiceID: "en-GB-SoniaNeural",
            languageCodes: ["en"],
            languageTag: "British · Female",
            subtitle: "Crisp British narrator for journalism & literature",
            primaryRGB: (0.56, 0.14, 0.38),
            secondaryRGB: (0.90, 0.42, 0.64),
            accentRGB: (0.98, 0.78, 0.88)
        ),

        // MARK: - Chinese Official Voices (Fish Audio: 9, Xiaomi MiMo: 4, Edge Neural: 2)
        TTSVoiceOption(
            id: "fish_yutong",
            displayName: "语彤",
            provider: .fishAudio,
            providerVoiceID: "cf71d823861b4e0eadff1672d646da36",
            languageCodes: ["zh-Hans"],
            languageTag: "女性 · 年轻",
            subtitle: "声音清晰自然，表达流畅，适合播报与长文",
            primaryRGB: (0.76, 0.22, 0.34),
            secondaryRGB: (0.95, 0.56, 0.62),
            accentRGB: (1.00, 0.86, 0.88)
        ),
        TTSVoiceOption(
            id: "fish_zixuan",
            displayName: "梓轩",
            provider: .fishAudio,
            providerVoiceID: "54bb123f256947d08eb184541793926d",
            languageCodes: ["zh-Hans"],
            languageTag: "男性 · 年轻",
            subtitle: "声音清晰自然，适合长文朗读与播客对谈",
            primaryRGB: (0.10, 0.28, 0.44),
            secondaryRGB: (0.24, 0.56, 0.74),
            accentRGB: (0.74, 0.90, 0.98)
        ),
        TTSVoiceOption(
            id: "fish_xiaotong",
            displayName: "晓彤",
            provider: .fishAudio,
            providerVoiceID: "b1d6267a706e4b1297061e8fba01ac6f",
            languageCodes: ["zh-Hans"],
            languageTag: "女性 · 年轻",
            subtitle: "自然温和的普通话女声，适合深度阅读",
            primaryRGB: (0.46, 0.22, 0.56),
            secondaryRGB: (0.78, 0.52, 0.88),
            accentRGB: (0.94, 0.84, 0.99)
        ),
        TTSVoiceOption(
            id: "fish_jianguo",
            displayName: "建国",
            provider: .fishAudio,
            providerVoiceID: "7d4cc998f68c413ba5605d892d7acc87",
            languageCodes: ["zh-Hans"],
            languageTag: "男性 · 中年",
            subtitle: "沉稳浑厚的成熟男声，适合深度评论与传记",
            primaryRGB: (0.26, 0.20, 0.16),
            secondaryRGB: (0.62, 0.44, 0.30),
            accentRGB: (0.90, 0.78, 0.64)
        ),
        TTSVoiceOption(
            id: "fish_shihan",
            displayName: "诗涵",
            provider: .fishAudio,
            providerVoiceID: "23632847285a487d8e0c6ae5bc593c71",
            languageCodes: ["zh-Hans"],
            languageTag: "女性 · 年轻",
            subtitle: "清亮柔和的叙述风格，适合散文与故事",
            primaryRGB: (0.14, 0.48, 0.42),
            secondaryRGB: (0.42, 0.80, 0.68),
            accentRGB: (0.84, 0.97, 0.92)
        ),
        TTSVoiceOption(
            id: "fish_haoran",
            displayName: "浩然",
            provider: .fishAudio,
            providerVoiceID: "d1b4c732b7f446d4a0f3cc20b7c75239",
            languageCodes: ["zh-Hans"],
            languageTag: "男性",
            subtitle: "清爽利落的播报音色，适合科技与商业文章",
            primaryRGB: (0.68, 0.34, 0.12),
            secondaryRGB: (0.94, 0.64, 0.30),
            accentRGB: (1.00, 0.90, 0.70)
        ),
        TTSVoiceOption(
            id: "fish_chenghan",
            displayName: "承翰",
            provider: .fishAudio,
            providerVoiceID: "834e2f9d963246d9a115ae40ea932ad0",
            languageCodes: ["zh-Hans"],
            languageTag: "男性 · 年轻",
            subtitle: "沉静专注的朗读音色，适合长篇技术与历史",
            primaryRGB: (0.18, 0.32, 0.24),
            secondaryRGB: (0.44, 0.64, 0.46),
            accentRGB: (0.82, 0.92, 0.78)
        ),
        TTSVoiceOption(
            id: "fish_bohan",
            displayName: "柏翰",
            provider: .fishAudio,
            providerVoiceID: "f4e4280e229b4feba6017a2ffb66149e",
            languageCodes: ["zh-Hans"],
            languageTag: "男性 · 台湾",
            subtitle: "温和通透的台湾腔男声，节奏舒缓耐听",
            primaryRGB: (0.12, 0.36, 0.52),
            secondaryRGB: (0.36, 0.72, 0.82),
            accentRGB: (0.80, 0.96, 0.98)
        ),
        TTSVoiceOption(
            id: "fish_yating",
            displayName: "雅婷",
            provider: .fishAudio,
            providerVoiceID: "64a6a81acca1493a96b789aecca60a48",
            languageCodes: ["zh-Hans"],
            languageTag: "女性",
            subtitle: "富有表现力的播客女声，适合专栏与访谈",
            primaryRGB: (0.58, 0.16, 0.48),
            secondaryRGB: (0.92, 0.44, 0.72),
            accentRGB: (0.99, 0.82, 0.92)
        ),

        // Xiaomi MiMo Official Chinese Presets
        TTSVoiceOption(
            id: "mimo_zh_bingtang",
            displayName: "冰糖",
            provider: .xiaomiMiMo,
            providerVoiceID: "冰糖",
            languageCodes: ["zh-Hans"],
            languageTag: "女性 · 甜美",
            subtitle: "清脆灵动的叙述女声，节奏明快",
            primaryRGB: (0.58, 0.20, 0.34),
            secondaryRGB: (0.88, 0.44, 0.56),
            accentRGB: (0.99, 0.88, 0.80)
        ),
        TTSVoiceOption(
            id: "mimo_zh_moli",
            displayName: "茉莉",
            provider: .xiaomiMiMo,
            providerVoiceID: "茉莉",
            languageCodes: ["zh-Hans"],
            languageTag: "女性 · 温润",
            subtitle: "柔和知性的朗读音色，适合长文与书评",
            primaryRGB: (0.14, 0.38, 0.30),
            secondaryRGB: (0.34, 0.66, 0.52),
            accentRGB: (0.90, 0.96, 0.78)
        ),
        TTSVoiceOption(
            id: "mimo_zh_suda",
            displayName: "苏打",
            provider: .xiaomiMiMo,
            providerVoiceID: "苏打",
            languageCodes: ["zh-Hans"],
            languageTag: "女性 · 清爽",
            subtitle: "通透轻快的播报音色，适合资讯与科技",
            primaryRGB: (0.10, 0.32, 0.52),
            secondaryRGB: (0.24, 0.64, 0.86),
            accentRGB: (0.76, 0.94, 0.99)
        ),
        TTSVoiceOption(
            id: "mimo_zh_baihua",
            displayName: "白桦",
            provider: .xiaomiMiMo,
            providerVoiceID: "白桦",
            languageCodes: ["zh-Hans"],
            languageTag: "男性 · 沉稳",
            subtitle: "低沉克制的成熟男声，适合深度专栏",
            primaryRGB: (0.22, 0.20, 0.18),
            secondaryRGB: (0.54, 0.48, 0.40),
            accentRGB: (0.90, 0.84, 0.72)
        ),

        // Microsoft Edge Neural Official Chinese Voices
        TTSVoiceOption(
            id: "edge_zh_xiaoxiao",
            displayName: "晓晓",
            provider: .edgeTTS,
            providerVoiceID: "zh-CN-XiaoxiaoNeural",
            languageCodes: ["zh-Hans"],
            languageTag: "女性",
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
            languageTag: "男性",
            subtitle: "阳光自然男声，适合科技与评论",
            primaryRGB: (0.14, 0.30, 0.62),
            secondaryRGB: (0.40, 0.62, 0.92),
            accentRGB: (0.78, 0.90, 0.99)
        ),

        // MARK: - French Official Voices (Fish Audio + Edge Neural)
        TTSVoiceOption(
            id: "fish_fr_claire",
            displayName: "Claire",
            provider: .fishAudio,
            providerVoiceID: "5567200c7d8341738f0892bbacd3be3c",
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

        // MARK: - Japanese Official Voices (Fish Audio + Edge Neural)
        TTSVoiceOption(
            id: "fish_ja_yuki",
            displayName: "Yuki",
            provider: .fishAudio,
            providerVoiceID: "5161d41404314212af1254556477c17d",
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

        // MARK: - Korean Official Voices (Fish Audio + Edge Neural)
        TTSVoiceOption(
            id: "fish_ko_jihoon",
            displayName: "Jihoon",
            provider: .fishAudio,
            providerVoiceID: "1dc6c2dc086b48c4b2a7f943401059b6",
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

        // MARK: - Spanish Official Voices (Fish Audio + Edge Neural)
        TTSVoiceOption(
            id: "fish_es_mateo",
            displayName: "Mateo",
            provider: .fishAudio,
            providerVoiceID: "8d2c17a9b26d4d83888ea67a1ee565b2",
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
    ]

    public static func normalizedLanguageCode(_ langCode: String) -> String {
        let lower = langCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = lower.split(whereSeparator: { $0 == "-" || $0 == "_" })
        guard let base = parts.first else { return "en" }
        if lower == "cantonese" || base == "yue" || (base == "zh" && parts.dropFirst().first == "yue") {
            return "yue"
        }
        return base == "zh" ? "zh-Hans" : String(base)
    }

    public static func languageDisplayName(for langCode: String) -> String {
        let normalized = normalizedLanguageCode(langCode)
        switch normalized {
        case "zh-Hans": return "中文"
        case "ja": return "日本語"
        case "ko": return "한국어"
        case "es": return "Español"
        case "fr": return "Français"
        case "en": return "English"
        default:
            if let localized = Locale.current.localizedString(forLanguageCode: normalized), !localized.isEmpty {
                return localized.prefix(1).uppercased() + localized.dropFirst()
            }
            return normalized.uppercased()
        }
    }

    @MainActor
    public static var isMiMoVoicesEnabled: Bool {
        LiveServicesManager.isFeatureEnabled(.mimoVoicesEnabled)
    }

    @MainActor
    public static func isVoiceAvailable(_ voice: TTSVoiceOption) -> Bool {
        voice.provider != .xiaomiMiMo || isMiMoVoicesEnabled
    }

    /// User-facing bundled voices filtered by live feature flags (excludes `.xiaomiMiMo` when disabled).
    @MainActor
    public static var allVoices: [TTSVoiceOption] {
        isMiMoVoicesEnabled ? bundledVoices : bundledVoices.filter { $0.provider != .xiaomiMiMo }
    }

    @MainActor
    public static func voices(forLanguageCode langCode: String, provider: TTSProviderKind? = nil) -> [TTSVoiceOption] {
        let normalized = normalizedLanguageCode(langCode)
        let matching = allVoices.filter { $0.languageCodes.contains(normalized) }
        guard let provider else { return matching }
        return matching.filter { $0.provider == provider }
    }

    @MainActor
    public static func availableProviders(forLanguageCode langCode: String) -> [TTSProviderKind] {
        let normalized = normalizedLanguageCode(langCode)
        let available = allVoices
        return TTSProviderKind.allCases.filter { provider in
            available.contains { $0.provider == provider && $0.languageCodes.contains(normalized) }
        }
    }

    static let explicitVoicePreferencesKey = "readerpod.audio.explicitVoices"
    static let localFallbackAccountID = "__local__"

    private static func explicitVoicePreferences(_ data: Data?) -> [String: [String: String]] {
        guard let data else { return [:] }
        return (try? JSONDecoder().decode([String: [String: String]].self, from: data)) ?? [:]
    }

    /// One selection policy for Settings, voice changes and the synthesized article.
    /// Automatic selection never writes a preference or silently falls back from Frontier.
    @MainActor
    static func playbackVoice(
        forLanguageCode code: String,
        accountID: String?,
        standardAllowed: Bool = true,
        frontierAllowed: Bool,
        prefersFrontierByDefault: Bool,
        explicitPreferences: Data? = nil,
        defaults: UserDefaults = .standard,
        catalog: RemoteVoiceCatalog = .shared
    ) -> Result<TTSVoiceOption, AudioPlaybackFailure> {
        if !standardAllowed && !frontierAllowed {
            return .failure(
                .admission(
                    .tierRequired(
                        requiredTier: .plus,
                        currentTier: .free,
                        code: "STANDARD_TTS_REQUIRES_PLUS",
                        serverMessage: nil
                    )
                )
            )
        }
        let language = normalizedLanguageCode(code)
        let voices = catalog.voices(forLanguageCode: language)
            .filter { $0.supports(languageCode: language) }
        let preferences = explicitVoicePreferences(explicitPreferences ?? defaults.data(forKey: explicitVoicePreferencesKey))
        let preferenceOwnerID = accountID ?? localFallbackAccountID
        let explicitVoiceID = preferences[preferenceOwnerID]?[language]
            ?? (accountID != nil ? preferences[localFallbackAccountID]?[language] : nil)
        if let selectedID = explicitVoiceID {
            let bundledProviderVoiceID = bundledVoices.first(where: { $0.id == selectedID })?.providerVoiceID
            let matchedVoice = voices.first(where: { $0.id == selectedID })
                ?? voices.first(where: {
                    $0.providerVoiceID.caseInsensitiveCompare(selectedID) == .orderedSame
                        || (bundledProviderVoiceID != nil && $0.providerVoiceID.caseInsensitiveCompare(bundledProviderVoiceID!) == .orderedSame)
                })
            if let voice = matchedVoice {
                if frontierAllowed || voice.provider.tier != .premium {
                    return .success(voice)
                }
                // User's Pro entitlement is inactive; fall through to their Standard voice tier cleanly.
            } else {
                // Explicitly selected voice is unavailable/disabled in this language catalog.
                // NEVER silently substitute a different voice behind the user's back.
                let missingName = catalog.voiceDisplayName(forID: selectedID)
                    ?? bundledVoices.first(where: { $0.id == selectedID })?.displayName
                if let missingName, !missingName.isEmpty {
                    return .failure(.unavailable(String(localized: "\(missingName) is currently unavailable. Choose another voice to listen.")))
                }
                return .failure(.unavailable(String(localized: "Your selected voice is currently unavailable. Choose another voice to listen.")))
            }
        }
        if frontierAllowed && prefersFrontierByDefault {
            if let firstPro = voices.first(where: { $0.provider.tier == .premium }) {
                return .success(firstPro)
            }
            return .failure(.unavailable(String(localized: "No ReaderPod Pro voice is available for \(languageDisplayName(for: language)). Choose a Standard voice to listen.")))
        }
        // Earlier versions used these keys for both hand selections and automatic writes.
        // Keep compatible Standard behavior outside Pro without treating them as deliberate choices.
        let legacyAliases = ["Elena": "edge_en_aria", "Marcus": "edge_en_guy", "Sora": "edge_zh_xiaoxiao"]
        for saved in [defaults.string(forKey: "readerpod.audio.defaultVoice.\(language)"),
                      defaults.string(forKey: "readerpod.audio.voice")].compactMap({ $0 }) {
            let key = legacyAliases[saved] ?? saved
            if let voice = voices.first(where: { ($0.id == key || $0.displayName == key) && $0.provider.tier == .enhanced }) {
                return .success(voice)
            }
        }
        if let standard = catalog.standardVoice(forLanguageCode: language) {
            return .success(standard)
        }
        return .failure(.unavailable(String(localized: "No voice is available for \(languageDisplayName(for: language)). Choose another voice or language.")))
    }

    @MainActor
    public static var defaultVoice: TTSVoiceOption {
        defaultVoice(forLanguageCode: "en")
    }

    /// Placeholder for non-playing surfaces that require a voice even before membership is known.
    @MainActor
    public static func defaultVoice(forLanguageCode langCode: String) -> TTSVoiceOption {
        defaultStandardVoice(forLanguageCode: langCode)
    }

    /// Placeholder for non-playing surfaces; narration uses the same-language catalog policy above.
    @MainActor
    public static func defaultStandardVoice(forLanguageCode langCode: String) -> TTSVoiceOption {
        RemoteVoiceCatalog.shared.standardVoice(forLanguageCode: langCode)
            ?? offlineStandardPlaceholder
    }

    @MainActor
    static func setExplicitVoice(
        _ voice: TTSVoiceOption, forLanguageCode langCode: String, accountID: String, defaults: UserDefaults = .standard
    ) {
        let language = normalizedLanguageCode(langCode)
        guard isVoiceAvailable(voice), voice.supports(languageCode: language) else { return }
        var preferences = explicitVoicePreferences(defaults.data(forKey: explicitVoicePreferencesKey))
        preferences[accountID, default: [:]][language] = voice.id
        if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: explicitVoicePreferencesKey) }
    }

    @MainActor
    public static func voice(named name: String) -> TTSVoiceOption {
        if let remote = RemoteVoiceCatalog.shared.voice(named: name) {
            return remote
        }
        if let local = allVoices.first(where: { $0.displayName == name || $0.id == name }) {
            return local
        }
        if let disabledLang = RemoteVoiceCatalog.shared.disabledVoiceLanguageCode(named: name)
            ?? bundledVoices.first(where: { $0.displayName == name || $0.id == name })?.languageCodes.first {
            return defaultVoice(forLanguageCode: disabledLang)
        }
        return defaultVoice
    }
}

/// Live cloud-served TTS voice catalog (`GET /v1/reader-audio/audio/voices?lang=<bcp47>`).
/// An unavailable Edge response does not replace the accepted Standard voices for that language.
@MainActor
@Observable
public final class RemoteVoiceCatalog {
    public static let shared = RemoteVoiceCatalog()

    public private(set) var loadingLanguages: Set<String> = []
    public private(set) var failedLanguages: Set<String> = []
    public private(set) var failedCategoriesByLanguage: [String: AppNetworkErrorCategory] = [:]
    private var voicesByLanguage: [String: [TTSVoiceOption]] = [:]
    private var defaultStandardIDs: [String: String] = [:]
    private var allFetchedByID: [String: TTSVoiceOption] = [:]
    private var allFetchedByName: [String: TTSVoiceOption] = [:]

    init() {}

    public func voices(forLanguageCode langCode: String, provider: TTSProviderKind? = nil) -> [TTSVoiceOption] {
        let normalized = TTSVoiceCatalog.normalizedLanguageCode(langCode)
        let rawPool = voicesByLanguage[normalized] ?? TTSVoiceCatalog.voices(forLanguageCode: normalized)
        let pool = rawPool.filter { TTSVoiceCatalog.isVoiceAvailable($0) }
        guard let provider else { return pool }
        return pool.filter { $0.provider == provider }
    }

    func standardVoice(forLanguageCode languageCode: String) -> TTSVoiceOption? {
        let language = TTSVoiceCatalog.normalizedLanguageCode(languageCode)
        let options = voices(forLanguageCode: language, provider: .edgeTTS)
        return options.first { $0.id == defaultStandardIDs[language] } ?? options.first
    }

    public func availableProviders(forLanguageCode langCode: String) -> [TTSProviderKind] {
        let pool = voices(forLanguageCode: langCode)
        return TTSProviderKind.allCases.filter { provider in
            pool.contains { $0.provider == provider }
        }
    }

    public func voice(named name: String) -> TTSVoiceOption? {
        guard let match = allFetchedByID[name] ?? allFetchedByName[name],
              TTSVoiceCatalog.isVoiceAvailable(match) else {
            return nil
        }
        return match
    }

    internal func disabledVoiceLanguageCode(named name: String) -> String? {
        guard let match = allFetchedByID[name] ?? allFetchedByName[name],
              !TTSVoiceCatalog.isVoiceAvailable(match) else {
            return nil
        }
        return match.languageCodes.first
    }

    internal func voiceDisplayName(forID id: String) -> String? {
        allFetchedByID[id]?.displayName
    }

    public func reload(forLanguageCode langCode: String) async {
        await load(forLanguageCode: langCode, refresh: true)
    }

    public func loadIfNeeded(forLanguageCode langCode: String) async {
        await load(forLanguageCode: langCode, refresh: false)
    }

    private func load(forLanguageCode langCode: String, refresh: Bool) async {
        let normalized = TTSVoiceCatalog.normalizedLanguageCode(langCode)
        guard !loadingLanguages.contains(normalized),
              refresh || voicesByLanguage[normalized] == nil || failedLanguages.contains(normalized) else { return }
        loadingLanguages.insert(normalized)
        defer { loadingLanguages.remove(normalized) }

        var components = URLComponents(
            url: LiveServicesManager.apiBaseURL.appendingPathComponent("reader-audio/audio/voices"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [URLQueryItem(name: "lang", value: normalized)]
        guard let url = components?.url else {
            failedLanguages.insert(normalized)
            return
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        do {
            let (data, response) = try await LiveServicesManager.dataForProductRead(request, purpose: .voices)
            guard !Task.isCancelled else { return }
            guard let http = response as? HTTPURLResponse else {
                failedLanguages.insert(normalized)
                failedCategoriesByLanguage[normalized] = .serverUnavailable(statusCode: nil)
                return
            }
            guard (200...299).contains(http.statusCode) else {
                failedLanguages.insert(normalized)
                let body = String(data: data.prefix(2048), encoding: .utf8) ?? ""
                failedCategoriesByLanguage[normalized] = AppNetworkErrorCategory.classify(
                    ResilientHTTPClientError.httpStatus(statusCode: http.statusCode, body: body),
                    isDeviceOffline: ReaderPodAppStore.current?.isOfflineMode ?? false
                )
                return
            }
            try acceptCatalog(data, forLanguageCode: normalized)
        } catch {
            if AppNetworkErrorCategory.isCancellation(error) || Task.isCancelled {
                return
            }
            let category = AppNetworkErrorCategory.classify(
                error,
                isDeviceOffline: ReaderPodAppStore.current?.isOfflineMode ?? false
            )
            guard category.shouldPresentToUser else { return }
            failedLanguages.insert(normalized)
            failedCategoriesByLanguage[normalized] = category
        }
    }

    func acceptCatalog(_ data: Data, forLanguageCode language: String) throws {
        let envelope = try JSONDecoder().decode(CloudVoicesEnvelope.self, from: data)
        guard envelope.language == language else { throw URLError(.badServerResponse) }
        let incoming = envelope.voices.compactMap { $0.toOption() }
            .filter { $0.supports(languageCode: language) }
        if envelope.edge_catalog == "complete" {
            voicesByLanguage[language] = incoming
            defaultStandardIDs[language] = envelope.default_voice_id
            failedLanguages.remove(language)
            failedCategoriesByLanguage.removeValue(forKey: language)
        } else {
            let standard = voices(forLanguageCode: language, provider: .edgeTTS)
            voicesByLanguage[language] = incoming.filter { $0.provider != .edgeTTS } + standard
            failedLanguages.insert(language)
            failedCategoriesByLanguage[language] = .serverUnavailable(statusCode: 503)
        }
        for voice in voicesByLanguage[language] ?? [] {
            allFetchedByID[voice.id] = voice
            if allFetchedByName[voice.displayName] == nil {
                allFetchedByName[voice.displayName] = voice
            }
        }
    }

    private struct CloudVoicesEnvelope: Decodable {
        let language: String
        let default_voice_id: String?
        let edge_catalog: String?
        let voices: [CloudVoiceDTO]
    }

    private struct CloudVoiceDTO: Decodable {
        let id: String
        let display_name: String
        let provider: String
        let provider_voice_id: String
        let language_codes: [String]
        let language_tag: String
        let subtitle: String
        let primary_rgb: [Double]
        let secondary_rgb: [Double]
        let accent_rgb: [Double]

        func toOption() -> TTSVoiceOption? {
            guard let kind = TTSProviderKind(rawValue: provider),
                  primary_rgb.count == 3,
                  secondary_rgb.count == 3,
                  accent_rgb.count == 3 else {
                return nil
            }
            let normalizedCodes = Set(language_codes.map { TTSVoiceCatalog.normalizedLanguageCode($0) })
            return TTSVoiceOption(
                id: id,
                displayName: display_name,
                provider: kind,
                providerVoiceID: provider_voice_id,
                languageCodes: normalizedCodes,
                languageTag: language_tag,
                subtitle: subtitle,
                primaryRGB: (primary_rgb[0], primary_rgb[1], primary_rgb[2]),
                secondaryRGB: (secondary_rgb[0], secondary_rgb[1], secondary_rgb[2]),
                accentRGB: (accent_rgb[0], accent_rgb[1], accent_rgb[2])
            )
        }
    }
}

/// Interactive Voice Picker Sheet featuring animated `VoiceOrbView` icons per official voice.
public struct VoicePickerSheet: View {
    @Bindable var controller: AudioPlayerController
    private let dismissHostBeforePaywall: (() -> Void)?
    @State private var remoteCatalog = RemoteVoiceCatalog.shared
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTierFilter: TTSVoiceTier? = nil
    @State private var lastPreviewedVoice: TTSVoiceOption? = nil
    @State private var selectionHapticTrigger: Int = 0

    private var activeLanguageCode: String {
        controller.activeSpokenLanguageCode
    }

    private var normalizedActiveLanguageCode: String {
        TTSVoiceCatalog.normalizedLanguageCode(activeLanguageCode)
    }

    private var availableTiers: [TTSVoiceTier] {
        let allForLang = remoteCatalog.voices(forLanguageCode: activeLanguageCode, provider: nil)
        let present = Set(allForLang.map(\.provider.tier))
        return TTSVoiceTier.allCases.filter { present.contains($0) }
    }

    private var filteredVoices: [TTSVoiceOption] {
        let allForLang = remoteCatalog.voices(forLanguageCode: activeLanguageCode, provider: nil)
        guard let filter = selectedTierFilter, availableTiers.contains(filter) else {
            return allForLang
        }
        return allForLang.filter { $0.provider.tier == filter }
    }

    private var previewFailure: (voiceID: String, failure: AudioPlaybackFailure)? {
        if case .failed(let voiceID, let failure) = controller.previewState {
            return (voiceID, failure)
        }
        return nil
    }

    private var retryablePreviewVoice: TTSVoiceOption? {
        guard let previewFailure, previewFailure.failure.canRetry else { return nil }
        let failedID = previewFailure.voiceID
        if let match = remoteCatalog.voices(forLanguageCode: activeLanguageCode, provider: nil).first(where: { $0.id == failedID })
            ?? TTSVoiceCatalog.allVoices.first(where: { $0.id == failedID }) {
            return match
        }
        return lastPreviewedVoice
    }

    public init(
        controller: AudioPlayerController,
        dismissHostBeforePaywall: (() -> Void)? = nil
    ) {
        self.controller = controller
        self.dismissHostBeforePaywall = dismissHostBeforePaywall
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Tier Filter Pills — All Voices, Frontier (Pro · 5h/mo), Standard (Plus & Pro · Unlimited).
                if availableTiers.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            tierChip(title: String(localized: "All Voices"), tier: nil)
                            ForEach(availableTiers) { tier in
                                tierChip(title: tier.displayName, tier: tier)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }
                }

                if filteredVoices.isEmpty {
                    let isLoadingVoices = remoteCatalog.loadingLanguages.contains(normalizedActiveLanguageCode)
                    let didFailLoadingVoices = remoteCatalog.failedLanguages.contains(normalizedActiveLanguageCode)
                    if isLoadingVoices {
                        VStack(spacing: 12) {
                            ProgressView("Loading voices…")
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        let failurePresentation = remoteCatalog.failedCategoriesByLanguage[normalizedActiveLanguageCode]?
                            .presentation(context: .voices)
                        ContentUnavailableView {
                            Label(
                                didFailLoadingVoices
                                    ? (failurePresentation?.title ?? String(localized: "Couldn't Load Voices"))
                                    : String(localized: "No Voices Available"),
                                systemImage: didFailLoadingVoices
                                    ? (failurePresentation?.systemImage ?? "exclamationmark.icloud")
                                    : "waveform.slash"
                            )
                        } description: {
                            Text(
                                didFailLoadingVoices
                                    ? (failurePresentation?.message ?? String(localized: "Voice catalog is temporarily unavailable. Please try again shortly."))
                                    : String(localized: "No voices are available for this language right now.")
                            )
                        } actions: {
                            Button {
                                selectedTierFilter = nil
                                Task {
                                    await remoteCatalog.reload(forLanguageCode: activeLanguageCode)
                                }
                            } label: {
                                Text("Retry")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color(uiColor: .systemBackground))
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 10)
                                    .background(Color.primary, in: Capsule())
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    List {
                        Section {
                            ForEach(filteredVoices) { voice in
                                let isLoadingPreview = controller.previewState == .loading(voice.id)
                                let isPlayingPreview = controller.previewState == .playing(voice.id)
                                let isFrontierVoice = voice.provider.tier == .premium
                                let canUseStandard = ReaderPodAppStore.current?.hasStandardTTSAccess ?? false
                                let canUseFrontier = ReaderPodAppStore.current?.hasFrontierTTSAccess ?? false
                                let isVoiceLocked = isFrontierVoice ? !canUseFrontier : !canUseStandard
                                let requiredTier: SubscriptionTier = isFrontierVoice ? .pro : .plus
                                let admission = ReaderPodAppStore.current?.audioAdmission(for: requiredTier)
                                let badgeTitle: String = isFrontierVoice
                                    ? voice.provider.badgeLabel
                                    : (isVoiceLocked && admission?.preferredUpgradeTier != nil ? String(localized: "PLUS") : voice.provider.badgeLabel)
                                let isSelected = !isVoiceLocked
                                    && (controller.activeVoice?.id == voice.id
                                        || controller.activeVoice?.providerVoiceID.caseInsensitiveCompare(voice.providerVoiceID) == .orderedSame
                                        || (controller.activeVoice == nil && !controller.selectedVoiceName.isEmpty && controller.selectedVoiceName == voice.displayName))

                                HStack(spacing: 12) {
                                    Button {
                                        if isVoiceLocked {
                                            guard let admission else { return }
                                            guard let targetTier = admission.preferredUpgradeTier else {
                                                controller.presentVoiceSelectionFailure(admission, voiceID: voice.id)
                                                return
                                            }
                                            controller.cancelPreviewWithoutResuming()
                                            let hostDismiss = dismissHostBeforePaywall
                                            dismiss()
                                            if let store = ReaderPodAppStore.current {
                                                store.isPresentingRootAudioSheet = false
                                            }
                                            hostDismiss?()
                                            Task { @MainActor in
                                                // Let the nested VoicePickerSheet + FullAudioPlayerSheet finish dismissing
                                                // before opening the root ProPaywall sheet so UIKit never drops it.
                                                try? await Task.sleep(for: .milliseconds(380))
                                                ReaderPodAppStore.current?.openSubscriptionPaywall(preferredTier: targetTier)
                                            }
                                        } else {
                                            controller.selectVoice(voice, forLanguageCode: activeLanguageCode)
                                            selectionHapticTrigger += 1
                                        }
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
                                            .opacity(isVoiceLocked ? 0.65 : 1.0)

                                            VStack(alignment: .leading, spacing: 3) {
                                                HStack(spacing: 6) {
                                                    Text(voice.displayName)
                                                        .font(.subheadline.weight(.semibold))
                                                        .foregroundStyle(.primary)
                                                        .lineLimit(1)
                                                    HStack(spacing: 3) {
                                                        if isVoiceLocked {
                                                            Image(systemName: "lock.fill")
                                                                .font(.caption2.weight(.semibold))
                                                        }
                                                        Text(badgeTitle)
                                                            .font(.caption2.weight(.semibold))
                                                    }
                                                    .foregroundStyle(isFrontierVoice ? Color(red: 0.72, green: 0.48, blue: 0.06) : Color.secondary)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(
                                                        isFrontierVoice ? Color(red: 0.92, green: 0.72, blue: 0.16).opacity(0.16) : Color.primary.opacity(0.06),
                                                        in: Capsule()
                                                    )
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
                                    .accessibilityAddTraits(isSelected ? .isSelected : [])

                                    Button {
                                        lastPreviewedVoice = voice
                                        controller.previewVoice(voice)
                                    } label: {
                                        Group {
                                            if isLoadingPreview {
                                                ProgressView()
                                                    .controlSize(.small)
                                            } else {
                                                Image(systemName: isPlayingPreview ? "stop.circle.fill" : "play.circle")
                                                    .font(.title3)
                                                    .foregroundStyle(isPlayingPreview ? Color.accentColor : Color.secondary)
                                            }
                                        }
                                        .frame(width: 44, height: 44)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(
                                        isLoadingPreview
                                            ? String(localized: "Loading preview of \(voice.displayName)")
                                            : (isPlayingPreview
                                                ? String(localized: "Stop preview of \(voice.displayName)")
                                                : String(localized: "Preview \(voice.displayName)"))
                                    )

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
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(String(localized: "\(TTSVoiceCatalog.languageDisplayName(for: activeLanguageCode)) Voices"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("audio.voicePicker.done")
                }
            }
            .sensoryFeedback(.selection, trigger: selectionHapticTrigger)
            .task(id: activeLanguageCode) {
                await remoteCatalog.loadIfNeeded(forLanguageCode: activeLanguageCode)
            }
            .onAppear {
                controller.isVoicePickerVisible = true
            }
            .onDisappear {
                controller.isVoicePickerVisible = false
                controller.finishVoicePreviewAndResumeIfNeeded()
            }
            .audioPlaybackFailureAlert(
                controller: controller,
                isActivePresenter: controller.isVoicePickerVisible,
                showChooseVoiceButton: false,
                onChooseVoice: {},
                onUpgrade: { targetTier in
                    controller.cancelPreviewWithoutResuming()
                    let hostDismiss = dismissHostBeforePaywall
                    dismiss()
                    if let store = ReaderPodAppStore.current {
                        store.isPresentingRootAudioSheet = false
                    }
                    hostDismiss?()
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(380))
                        ReaderPodAppStore.current?.openSubscriptionPaywall(preferredTier: targetTier)
                    }
                }
            )
            .alert(
                previewFailure?.failure.showsUpgradeAction == true
                    ? (previewFailure?.failure.alertTitle ?? String(localized: "Voice Preview Unavailable"))
                    : String(localized: "Voice Preview Unavailable"),
                isPresented: Binding(
                    get: { previewFailure != nil },
                    set: { isPresented in
                        if !isPresented, case .failed = controller.previewState {
                            controller.stopVoicePreview()
                        }
                    }
                )
            ) {
                if let reauthenticate = previewFailure?.failure.signInAction {
                    Button("Sign In") {
                        controller.cancelPreviewWithoutResuming()
                        let hostDismiss = dismissHostBeforePaywall
                        dismiss()
                        ReaderPodAppStore.current?.isPresentingRootAudioSheet = false
                        hostDismiss?()
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(380))
                            AudioPlaybackFailure.presentAudioSignIn(reauthenticate: reauthenticate)
                        }
                    }
                } else if previewFailure?.failure.needsMembershipRefresh == true {
                    Button("Try Again") {
                        controller.stopVoicePreview()
                        Task { await ReaderPodAppStore.current?.refreshSubscriptionStatus() }
                    }
                } else if let retryVoice = retryablePreviewVoice {
                    Button("Try Again") {
                        lastPreviewedVoice = retryVoice
                        controller.previewVoice(retryVoice)
                    }
                }
                if let targetTier = previewFailure?.failure.preferredUpgradeTier, ReaderPodAppStore.current?.paidSubscriptionTier != .pro {
                    Button("Upgrade") {
                        controller.cancelPreviewWithoutResuming()
                        let hostDismiss = dismissHostBeforePaywall
                        dismiss()
                        if let store = ReaderPodAppStore.current {
                            store.isPresentingRootAudioSheet = false
                        }
                        hostDismiss?()
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(380))
                            ReaderPodAppStore.current?.openSubscriptionPaywall(preferredTier: targetTier)
                        }
                    }
                }
                Button("Cancel", role: .cancel) {
                    controller.stopVoicePreview()
                }
            } message: {
                Text(previewFailure?.failure.message ?? "")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
    }

    private func tierChip(title: String, tier: TTSVoiceTier?) -> some View {
        let isSelected = selectedTierFilter == tier
        return Button {
            withAnimation(.snappy(duration: 0.2)) {
                selectedTierFilter = tier
            }
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isSelected ? Color(uiColor: .systemBackground) : Color.primary)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(
                    isSelected ? Color.primary : Color(uiColor: .secondarySystemGroupedBackground),
                    in: Capsule()
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Empty transcript state inside `FullAudioPlayerSheet` with a direct `"Generate Transcript"` CTA.
struct AudioPlayerEmptyTranscriptView: View {
    @Bindable var controller: AudioPlayerController

    var body: some View {
        ContentUnavailableView {
            Label(
                controller.isActiveItemUntranscribable
                    ? String(localized: "Transcript Unavailable")
                    : String(localized: "No Transcript Yet"),
                systemImage: "text.quote"
            )
        } description: {
            Text(
                controller.isActiveItemUntranscribable
                    ? String(localized: "Transcript unavailable for this source.")
                    : String(localized: "Generate a synced transcript to read along or jump to any moment.")
            )
        } actions: {
            if !controller.isActiveItemUntranscribable {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Button {
                        controller.generateTranscriptForActiveItem()
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            if controller.isGeneratingTranscript {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(DesignTokens.Colors.obsidianCanvas)
                            } else {
                                Image(systemName: "waveform.and.magnifyingglass")
                            }
                            Text(
                                controller.isGeneratingTranscript
                                    ? String(localized: "Transcribing...")
                                    : String(localized: "Generate Transcript")
                            )
                                .font(DesignTokens.Typography.subheadlineSemibold)
                        }
                        .foregroundStyle(DesignTokens.Colors.obsidianCanvas)
                        .padding(.horizontal, DesignTokens.Spacing.lg)
                        .frame(minHeight: 44)
                        .background(Color.white.opacity(0.94), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.isGeneratingTranscript)
                    .accessibilityIdentifier("audioPlayer.generateTranscript")

                    if controller.isGeneratingTranscript {
                        Button {
                            controller.cancelTranscriptGeneration()
                        } label: {
                            Text("Cancel")
                                .font(DesignTokens.Typography.subheadlineSemibold)
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, DesignTokens.Spacing.md)
                                .frame(minHeight: 44)
                                .background(Color.white.opacity(0.16), in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .foregroundStyle(Color.white)
    }
}
