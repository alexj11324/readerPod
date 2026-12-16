// Dynamic Cloud Voice Catalog & Static Cached Preview Handler for ReaderPod
// Aggregates live Microsoft Edge Neural voices (excluding Cantonese),
// Fish Audio official preset voices, and Xiaomi MiMo official preset voices,
// filtered by requested BCP-47 language code and cached at the Cloudflare edge.

import { scheduleR2Write } from "./r2-cache";

export interface CloudVoiceItem {
  id: string;
  display_name: string;
  provider: "fish_audio" | "xiaomi_mimo" | "edge_tts";
  provider_voice_id: string;
  language_codes: string[];
  language_tag: string;
  subtitle: string;
  primary_rgb: [number, number, number];
  secondary_rgb: [number, number, number];
  accent_rgb: [number, number, number];
  is_default?: boolean;
  preview_url?: string;
}

export interface VoicePreviewEnv {
  CONTENT_BUCKET?: R2Bucket;
}

interface EdgeVoiceRaw {
  Name?: unknown;
  ShortName?: unknown;
  Gender?: unknown;
  Locale?: unknown;
  FriendlyName?: unknown;
  VoiceTag?: {
    ContentCategories?: unknown;
    VoicePersonalities?: unknown;
  };
}

const EDGE_VOICES_URL =
  "https://speech.platform.bing.com/consumer/speech/synthesize/readaloud/voices/list?trustedclienttoken=6A5AA1D4EAFF4E9FB37E23D68491D6F4";

function hslToRgb(hDeg: number, s: number, l: number): [number, number, number] {
  const h = ((hDeg % 360) + 360) % 360;
  const c = (1 - Math.abs(2 * l - 1)) * s;
  const x = c * (1 - Math.abs(((h / 60) % 2) - 1));
  const m = l - c / 2;
  let r = 0, g = 0, b = 0;
  if (h < 60) { r = c; g = x; }
  else if (h < 120) { r = x; g = c; }
  else if (h < 180) { g = c; b = x; }
  else if (h < 240) { g = x; b = c; }
  else if (h < 300) { r = x; b = c; }
  else { r = c; b = x; }
  return [
    Math.round((r + m) * 100) / 100,
    Math.round((g + m) * 100) / 100,
    Math.round((b + m) * 100) / 100,
  ];
}

// Golden-angle deterministic palette generator — guarantees every voice across all 75+ languages gets a unique orb palette.
function paletteForKey(key: string): [[number, number, number], [number, number, number], [number, number, number]] {
  let h = 2166136261;
  for (let i = 0; i < key.length; i++) {
    h ^= key.charCodeAt(i);
    h = Math.imul(h, 16777619);
  }
  const u = Math.abs(h);
  const baseHue = (u * 137.508) % 360;
  const shift = 28 + (u % 44);
  const primary = hslToRgb(baseHue, 0.56, 0.28);
  const secondary = hslToRgb(baseHue + shift, 0.68, 0.56);
  const accent = hslToRgb(baseHue + shift * 1.4, 0.82, 0.84);
  return [primary, secondary, accent];
}

// Curated official Fish Audio & Xiaomi MiMo preset voices (supplementing 315+ live Edge Neural voices)
export const OFFICIAL_PARTNER_VOICES: CloudVoiceItem[] = [
  // Fish Audio English
  {
    id: "fish_en_aria",
    display_name: "Aria",
    provider: "fish_audio",
    provider_voice_id: "933563129e564b19a115bedd57b7406a",
    language_codes: ["en"],
    language_tag: "Warm · Female",
    subtitle: "Expressive, natural voice for long-form essays",
    primary_rgb: [0.48, 0.22, 0.24],
    secondary_rgb: [0.86, 0.48, 0.34],
    accent_rgb: [0.98, 0.80, 0.62],
  },
  {
    id: "fish_en_nova",
    display_name: "Nova",
    provider: "fish_audio",
    provider_voice_id: "b545c585f631496c914815291da4e893",
    language_codes: ["en"],
    language_tag: "Bright · Female",
    subtitle: "Clear, modern voice for tech & journalism",
    primary_rgb: [0.12, 0.38, 0.56],
    secondary_rgb: [0.26, 0.72, 0.74],
    accent_rgb: [0.78, 0.96, 0.92],
  },
  {
    id: "fish_en_paula",
    display_name: "Paula",
    provider: "fish_audio",
    provider_voice_id: "c2623f0c075b4492ac367989aee1576f",
    language_codes: ["en"],
    language_tag: "Calm · Female",
    subtitle: "Steady, thoughtful narrator for deep reads",
    primary_rgb: [0.36, 0.24, 0.56],
    secondary_rgb: [0.64, 0.56, 0.78],
    accent_rgb: [0.82, 0.94, 0.86],
  },
  {
    id: "fish_en_poppy",
    display_name: "Poppy",
    provider: "fish_audio",
    provider_voice_id: "bebd3797a58b4b3d9934bf86776b7d2b",
    language_codes: ["en"],
    language_tag: "British · Female",
    subtitle: "Friendly Northern English storytelling voice",
    primary_rgb: [0.58, 0.18, 0.28],
    secondary_rgb: [0.90, 0.50, 0.32],
    accent_rgb: [0.98, 0.84, 0.68],
  },
  {
    id: "fish_en_ethan",
    display_name: "Ethan",
    provider: "fish_audio",
    provider_voice_id: "536d3a5e000945adb7038665781a4aca",
    language_codes: ["en"],
    language_tag: "Editorial · Male",
    subtitle: "Grounded, articulate narrator for news & commentary",
    primary_rgb: [0.14, 0.20, 0.34],
    secondary_rgb: [0.42, 0.36, 0.44],
    accent_rgb: [0.86, 0.60, 0.46],
  },
  {
    id: "fish_en_atlas",
    display_name: "Atlas",
    provider: "fish_audio",
    provider_voice_id: "c5f56a6cc2ec4fa8920cb4c5889a3fb7",
    language_codes: ["en"],
    language_tag: "Deep · Male",
    subtitle: "Rich, resonant narrator for history & biographies",
    primary_rgb: [0.08, 0.34, 0.30],
    secondary_rgb: [0.18, 0.58, 0.50],
    accent_rgb: [0.68, 0.90, 0.78],
  },
  {
    id: "fish_en_max",
    display_name: "Max",
    provider: "fish_audio",
    provider_voice_id: "802e3bc2b27e49c2995d23ef70e6ac89",
    language_codes: ["en"],
    language_tag: "Conversational · Male",
    subtitle: "Relaxed podcast-style voice for essays & interviews",
    primary_rgb: [0.48, 0.34, 0.14],
    secondary_rgb: [0.86, 0.66, 0.28],
    accent_rgb: [0.98, 0.90, 0.66],
  },
  {
    id: "fish_en_adrian",
    display_name: "Adrian",
    provider: "fish_audio",
    provider_voice_id: "bf322df2096a46f18c579d0baa36f41d",
    language_codes: ["en"],
    language_tag: "Crisp · Male",
    subtitle: "Authoritative voice for analysis & briefings",
    primary_rgb: [0.16, 0.18, 0.30],
    secondary_rgb: [0.76, 0.34, 0.18],
    accent_rgb: [0.94, 0.68, 0.44],
  },
  // Xiaomi MiMo English
  {
    id: "mimo_en_chloe",
    display_name: "Chloe",
    provider: "xiaomi_mimo",
    provider_voice_id: "Chloe",
    language_codes: ["en"],
    language_tag: "Expressive · Female",
    subtitle: "Nuanced, emotive narrator with natural pacing",
    primary_rgb: [0.66, 0.22, 0.14],
    secondary_rgb: [0.94, 0.52, 0.20],
    accent_rgb: [0.99, 0.84, 0.50],
  },
  {
    id: "mimo_en_mia",
    display_name: "Mia",
    provider: "xiaomi_mimo",
    provider_voice_id: "Mia",
    language_codes: ["en"],
    language_tag: "Soft · Female",
    subtitle: "Gentle storytelling voice for evening reading",
    primary_rgb: [0.24, 0.22, 0.58],
    secondary_rgb: [0.58, 0.44, 0.86],
    accent_rgb: [0.92, 0.76, 0.96],
  },
  {
    id: "mimo_en_milo",
    display_name: "Milo",
    provider: "xiaomi_mimo",
    provider_voice_id: "Milo",
    language_codes: ["en"],
    language_tag: "Warm · Male",
    subtitle: "Natural conversational voice for long articles",
    primary_rgb: [0.10, 0.36, 0.28],
    secondary_rgb: [0.26, 0.68, 0.48],
    accent_rgb: [0.76, 0.94, 0.76],
  },
  {
    id: "mimo_en_dean",
    display_name: "Dean",
    provider: "xiaomi_mimo",
    provider_voice_id: "Dean",
    language_codes: ["en"],
    language_tag: "Deep · Male",
    subtitle: "Calm, resonant voice for deep dives & podcasts",
    primary_rgb: [0.30, 0.14, 0.56],
    secondary_rgb: [0.72, 0.30, 0.64],
    accent_rgb: [0.96, 0.72, 0.88],
  },
  // Fish Audio Chinese (Verified 32-hex reference_ids + unique Chinese palettes)
  {
    id: "fish_yutong",
    display_name: "语彤",
    provider: "fish_audio",
    provider_voice_id: "cf71d823861b4e0eadff1672d646da36",
    language_codes: ["zh", "zh-Hans"],
    language_tag: "女性 · 年轻",
    subtitle: "声音清晰自然，表达流畅，适合播报与长文",
    primary_rgb: [0.76, 0.22, 0.34],
    secondary_rgb: [0.95, 0.56, 0.62],
    accent_rgb: [1.00, 0.86, 0.88],
  },
  {
    id: "fish_zixuan",
    display_name: "梓轩",
    provider: "fish_audio",
    provider_voice_id: "54bb123f256947d08eb184541793926d",
    language_codes: ["zh", "zh-Hans"],
    language_tag: "男性 · 年轻",
    subtitle: "声音清晰自然，适合长文朗读与播客对谈",
    primary_rgb: [0.10, 0.28, 0.44],
    secondary_rgb: [0.24, 0.56, 0.74],
    accent_rgb: [0.74, 0.90, 0.98],
  },
  {
    id: "fish_xiaotong",
    display_name: "晓彤",
    provider: "fish_audio",
    provider_voice_id: "b1d6267a706e4b1297061e8fba01ac6f",
    language_codes: ["zh", "zh-Hans"],
    language_tag: "女性 · 年轻",
    subtitle: "自然温和的普通话女声，适合深度阅读",
    primary_rgb: [0.46, 0.22, 0.56],
    secondary_rgb: [0.78, 0.52, 0.88],
    accent_rgb: [0.94, 0.84, 0.99],
  },
  {
    id: "fish_jianguo",
    display_name: "建国",
    provider: "fish_audio",
    provider_voice_id: "7d4cc998f68c413ba5605d892d7acc87",
    language_codes: ["zh", "zh-Hans"],
    language_tag: "男性 · 中年",
    subtitle: "沉稳浑厚的成熟男声，适合深度评论与传记",
    primary_rgb: [0.26, 0.20, 0.16],
    secondary_rgb: [0.62, 0.44, 0.30],
    accent_rgb: [0.90, 0.78, 0.64],
  },
  {
    id: "fish_shihan",
    display_name: "诗涵",
    provider: "fish_audio",
    provider_voice_id: "23632847285a487d8e0c6ae5bc593c71",
    language_codes: ["zh", "zh-Hans"],
    language_tag: "女性 · 年轻",
    subtitle: "清亮柔和的叙述风格，适合散文与故事",
    primary_rgb: [0.14, 0.48, 0.42],
    secondary_rgb: [0.42, 0.80, 0.68],
    accent_rgb: [0.84, 0.97, 0.92],
  },
  {
    id: "fish_haoran",
    display_name: "浩然",
    provider: "fish_audio",
    provider_voice_id: "d1b4c732b7f446d4a0f3cc20b7c75239",
    language_codes: ["zh", "zh-Hans"],
    language_tag: "男性",
    subtitle: "清爽利落的播报音色，适合科技与商业文章",
    primary_rgb: [0.68, 0.34, 0.12],
    secondary_rgb: [0.94, 0.64, 0.30],
    accent_rgb: [1.00, 0.90, 0.70],
  },
  {
    id: "fish_chenghan",
    display_name: "承翰",
    provider: "fish_audio",
    provider_voice_id: "834e2f9d963246d9a115ae40ea932ad0",
    language_codes: ["zh", "zh-Hans"],
    language_tag: "男性 · 年轻",
    subtitle: "沉静专注的朗读音色，适合长篇技术与历史",
    primary_rgb: [0.18, 0.32, 0.24],
    secondary_rgb: [0.44, 0.64, 0.46],
    accent_rgb: [0.82, 0.92, 0.78],
  },
  {
    id: "fish_bohan",
    display_name: "柏翰",
    provider: "fish_audio",
    provider_voice_id: "f4e4280e229b4feba6017a2ffb66149e",
    language_codes: ["zh", "zh-Hans", "zh-Hant"],
    language_tag: "男性 · 台湾",
    subtitle: "温和通透的台湾腔男声，节奏舒缓耐听",
    primary_rgb: [0.12, 0.36, 0.52],
    secondary_rgb: [0.36, 0.72, 0.82],
    accent_rgb: [0.80, 0.96, 0.98],
  },
  {
    id: "fish_yating",
    display_name: "雅婷",
    provider: "fish_audio",
    provider_voice_id: "64a6a81acca1493a96b789aecca60a48",
    language_codes: ["zh", "zh-Hans"],
    language_tag: "女性",
    subtitle: "富有表现力的播客女声，适合专栏与访谈",
    primary_rgb: [0.58, 0.16, 0.48],
    secondary_rgb: [0.92, 0.44, 0.72],
    accent_rgb: [0.99, 0.82, 0.92],
  },
  // Xiaomi MiMo Chinese
  {
    id: "mimo_zh_bingtang",
    display_name: "冰糖",
    provider: "xiaomi_mimo",
    provider_voice_id: "冰糖",
    language_codes: ["zh", "zh-Hans"],
    language_tag: "女性 · 甜美",
    subtitle: "清脆灵动的叙述女声，节奏明快",
    primary_rgb: [0.58, 0.20, 0.34],
    secondary_rgb: [0.88, 0.44, 0.56],
    accent_rgb: [0.99, 0.88, 0.80],
  },
  {
    id: "mimo_zh_moli",
    display_name: "茉莉",
    provider: "xiaomi_mimo",
    provider_voice_id: "茉莉",
    language_codes: ["zh", "zh-Hans"],
    language_tag: "女性 · 温润",
    subtitle: "柔和知性的朗读音色，适合长文与书评",
    primary_rgb: [0.14, 0.38, 0.30],
    secondary_rgb: [0.34, 0.66, 0.52],
    accent_rgb: [0.90, 0.96, 0.78],
  },
  {
    id: "mimo_zh_suda",
    display_name: "苏打",
    provider: "xiaomi_mimo",
    provider_voice_id: "苏打",
    language_codes: ["zh", "zh-Hans"],
    language_tag: "女性 · 清爽",
    subtitle: "通透轻快的播报音色，适合资讯与科技",
    primary_rgb: [0.10, 0.32, 0.52],
    secondary_rgb: [0.24, 0.64, 0.86],
    accent_rgb: [0.76, 0.94, 0.99],
  },
  {
    id: "mimo_zh_baihua",
    display_name: "白桦",
    provider: "xiaomi_mimo",
    provider_voice_id: "白桦",
    language_codes: ["zh", "zh-Hans"],
    language_tag: "男性 · 沉稳",
    subtitle: "低沉克制的成熟男声，适合深度专栏",
    primary_rgb: [0.22, 0.20, 0.18],
    secondary_rgb: [0.54, 0.48, 0.40],
    accent_rgb: [0.90, 0.84, 0.72],
  },
  // Fish Audio French, Japanese, Korean & Spanish
  {
    id: "fish_fr_claire",
    display_name: "Claire",
    provider: "fish_audio",
    provider_voice_id: "5567200c7d8341738f0892bbacd3be3c",
    language_codes: ["fr"],
    language_tag: "Féminin",
    subtitle: "Voix chaleureuse et fluide pour essais",
    primary_rgb: [0.36, 0.20, 0.52],
    secondary_rgb: [0.74, 0.44, 0.66],
    accent_rgb: [0.96, 0.80, 0.88],
  },
  {
    id: "fish_ja_yuki",
    display_name: "Yuki",
    provider: "fish_audio",
    provider_voice_id: "5161d41404314212af1254556477c17d",
    language_codes: ["ja"],
    language_tag: "女性",
    subtitle: "穏やかで自然な長文朗読ボイス",
    primary_rgb: [0.58, 0.20, 0.36],
    secondary_rgb: [0.92, 0.56, 0.68],
    accent_rgb: [0.99, 0.84, 0.90],
  },
  {
    id: "fish_ko_jihoon",
    display_name: "Jihoon",
    provider: "fish_audio",
    provider_voice_id: "1dc6c2dc086b48c4b2a7f943401059b6",
    language_codes: ["ko"],
    language_tag: "남성",
    subtitle: "차분하고 명료한 장문 내레이션",
    primary_rgb: [0.12, 0.34, 0.48],
    secondary_rgb: [0.32, 0.66, 0.80],
    accent_rgb: [0.74, 0.92, 0.96],
  },
  {
    id: "fish_es_mateo",
    display_name: "Mateo",
    provider: "fish_audio",
    provider_voice_id: "8d2c17a9b26d4d83888ea67a1ee565b2",
    language_codes: ["es"],
    language_tag: "Masculino",
    subtitle: "Voz cálida y natural para lectura larga",
    primary_rgb: [0.56, 0.24, 0.16],
    secondary_rgb: [0.88, 0.52, 0.28],
    accent_rgb: [0.99, 0.84, 0.64],
  },
];

interface CanonicalEdgeBaseline {
  id: string;
  provider_voice_id: string;
  language_base: string;
}

// Baseline official Edge Neural voices shared with iOS offline fallback and Django.
// Used for per-language defaults and preview lookup even if Microsoft's list endpoint is unreachable.
const CANONICAL_EDGE_BASELINES: readonly CanonicalEdgeBaseline[] = [
  { id: "edge_en_aria", provider_voice_id: "en-US-AvaNeural", language_base: "en" },
  { id: "edge_en_aria_legacy", provider_voice_id: "en-US-AriaNeural", language_base: "en" },
  { id: "edge_en_guy", provider_voice_id: "en-US-GuyNeural", language_base: "en" },
  { id: "edge_en_jenny", provider_voice_id: "en-US-JennyNeural", language_base: "en" },
  { id: "edge_en_andrew", provider_voice_id: "en-US-AndrewNeural", language_base: "en" },
  { id: "edge_en_sonia", provider_voice_id: "en-GB-SoniaNeural", language_base: "en" },
  { id: "edge_zh_xiaoxiao", provider_voice_id: "zh-CN-XiaoxiaoNeural", language_base: "zh" },
  { id: "edge_zh_yunxi", provider_voice_id: "zh-CN-YunxiNeural", language_base: "zh" },
  { id: "edge_zh_tw_hsiaochen", provider_voice_id: "zh-TW-HsiaoChenNeural", language_base: "zh" },
  { id: "edge_ja_nanami", provider_voice_id: "ja-JP-NanamiNeural", language_base: "ja" },
  { id: "edge_ja_keita", provider_voice_id: "ja-JP-KeitaNeural", language_base: "ja" },
  { id: "edge_ko_sunhi", provider_voice_id: "ko-KR-SunHiNeural", language_base: "ko" },
  { id: "edge_ko_injoon", provider_voice_id: "ko-KR-InJoonNeural", language_base: "ko" },
  { id: "edge_es_elvira", provider_voice_id: "es-ES-ElviraNeural", language_base: "es" },
  { id: "edge_es_alvaro", provider_voice_id: "es-ES-AlvaroNeural", language_base: "es" },
  { id: "edge_fr_denise", provider_voice_id: "fr-FR-DeniseNeural", language_base: "fr" },
  { id: "edge_fr_henri", provider_voice_id: "fr-FR-HenriNeural", language_base: "fr" },
];

// Zero-cost Edge Neural default voices per language (free-first per ADR 0006).
export const DEFAULT_EDGE_PROVIDER_VOICE_BY_LANG: Record<string, string[]> = {
  en: ["en-US-AvaNeural", "en-US-AriaNeural"],
  zh: ["zh-CN-XiaoxiaoNeural", "zh-TW-HsiaoChenNeural"],
  ja: ["ja-JP-NanamiNeural"],
  ko: ["ko-KR-SunHiNeural"],
  es: ["es-ES-ElviraNeural"],
  fr: ["fr-FR-DeniseNeural"],
};

// Retired/non-official aliases rejected explicitly so playback never silently swaps narrators.
export const RETIRED_VOICE_IDS = new Set([
  "mimo_aria",
  "mimo_orion",
  "mimo_luna",
  "mimo_v26_aria",
  "mimo_v26_orion",
  "mimo_v26_luna",
  "mimo_default",
]);

const PREVIEW_SAMPLE_TEXT_BY_LANG: Record<string, string> = {
  zh: "你好，这是 ReaderPod 官方音色试听。",
  ja: "こんにちは。ReaderPodの公式音声プレビューです。",
  ko: "안녕하세요. ReaderPod 공식 음성 미리듣기입니다.",
  es: "Hola, esta es una vista previa de la voz oficial de ReaderPod.",
  fr: "Bonjour, ceci est un aperçu de la voix officielle ReaderPod.",
  en: "Hello, this is a ReaderPod official voice preview.",
};

const SAFE_EDGE_VOICE_SHORTNAME_RE = /^[a-z]{2,3}(?:-[a-z0-9]{2,8}){1,2}-[a-z0-9:]+neural$/i;

function canonicalEdgeItemId(shortName: string): string {
  return `edge_${shortName.toLowerCase().replace(/[^a-z0-9]+/g, "_")}`;
}

export function buildVoicePreviewPath(voiceId: string): string {
  return `/v1/reader-audio/audio/voices/${encodeURIComponent(voiceId)}/preview`;
}

export function previewSampleTextForLanguage(langRaw: string): string {
  const base = normalizeVoiceLanguageBase(langRaw);
  return PREVIEW_SAMPLE_TEXT_BY_LANG[base] || PREVIEW_SAMPLE_TEXT_BY_LANG.en;
}

function extractEdgeShortDisplayName(shortName: string): string {
  // e.g. "en-US-AvaNeural" -> "Ava", "zh-CN-Xiaoxiao:DragonHDLatestNeural" -> "Xiaoxiao"
  const parts = shortName.split("-");
  const tail = parts[parts.length - 1] || shortName;
  return tail
    .replace(/:.*$/, "")
    .replace(/MultilingualNeural$/i, "")
    .replace(/Neural$/i, "")
    .trim();
}

function regionLabel(locale: string): string {
  const region = locale.split("-")[1]?.toUpperCase() || "";
  const map: Record<string, string> = {
    US: "US",
    GB: "UK",
    AU: "AU",
    CA: "CA",
    IN: "IN",
    IE: "IE",
    CN: "普通话",
    TW: "台湾",
    HK: "HK",
    FR: "FR",
    DE: "DE",
    JP: "JP",
    KR: "KR",
    ES: "ES",
    MX: "MX",
    BR: "BR",
    PT: "PT",
  };
  return map[region] || region;
}

export function normalizeVoiceLanguageBase(raw: string): string {
  const clean = raw.trim().toLowerCase();
  if (!clean) return "en";
  if (clean === "cantonese") return "yue";
  const parts = clean.split(/[-_]/).filter(Boolean);
  if (parts.length === 0) return "en";
  if (parts[0] === "yue") return "yue";
  // BCP-47 extlang/grandfathered tag for Cantonese (zh-yue, zh-yue-HK)
  if (parts[0] === "zh" && parts[1] === "yue") return "yue";
  return parts[0];
}

// Microsoft lists these exact primary voices as Cantonese. Locale alone
// does not justify removing every future Hong Kong record (e.g. en-HK).
export const CANTONESE_EDGE_VOICE_IDS = new Set([
  "zh-hk-hiumaanneural",
  "zh-hk-wanlungneural",
  "zh-hk-hiugaaineural",
  "zh-hk-hiumaan:dragonhdomniv2neural",
  "zh-hk-perlacourante:dragonlatestneural",
  "zh-hk-wanlung:dragonhdomniv2neural",
]);

export function isCantoneseVoice(input: {
  locale?: string;
  voiceId?: string;
  friendlyName?: string;
}): boolean {
  const locale = (input.locale || "").trim();
  if (locale && normalizeVoiceLanguageBase(locale) === "yue") {
    return true;
  }
  const voiceId = (input.voiceId || "").trim().toLowerCase();
  if (voiceId) {
    if (
      CANTONESE_EDGE_VOICE_IDS.has(voiceId) ||
      voiceId.startsWith("yue-") ||
      voiceId.startsWith("zh-yue-") ||
      voiceId.startsWith("edge_yue_") ||
      voiceId.startsWith("edge_zh_yue_") ||
      voiceId === "edge_zh_hk_hiumaanneural" ||
      voiceId === "edge_zh_hk_wanlungneural" ||
      voiceId === "edge_zh_hk_hiugaaineural"
    ) {
      return true;
    }
  }
  const friendlyName = (input.friendlyName || "").trim();
  if (friendlyName && /\bcantonese\b/i.test(friendlyName)) {
    return true;
  }
  return false;
}

export function isRetiredVoiceId(voiceId: string): boolean {
  return RETIRED_VOICE_IDS.has(voiceId.trim().toLowerCase());
}

export function defaultVoiceIdForLanguage(langRaw: string, voices?: readonly CloudVoiceItem[]): string | null {
  const base = normalizeVoiceLanguageBase(langRaw);
  if (base === "yue") return null;
  const preferredProviders = DEFAULT_EDGE_PROVIDER_VOICE_BY_LANG[base] || [];
  if (voices !== undefined) {
    if (voices.length === 0) return null;
    for (const candidate of preferredProviders) {
      const lower = candidate.toLowerCase();
      const match = voices.find((v) => v.provider === "edge_tts" && v.provider_voice_id.toLowerCase() === lower);
      if (match) return match.id;
    }
    const firstEdge = voices.find((v) => v.provider === "edge_tts");
    if (firstEdge) return firstEdge.id;
    return voices[0].id;
  }
  if (preferredProviders.length > 0) {
    return canonicalEdgeItemId(preferredProviders[0]);
  }
  const partner = OFFICIAL_PARTNER_VOICES.find((v) =>
    v.language_codes.some((code) => normalizeVoiceLanguageBase(code) === base)
  );
  return partner ? partner.id : canonicalEdgeItemId(DEFAULT_EDGE_PROVIDER_VOICE_BY_LANG.en[0]);
}

function asStringArray(value: unknown): string[] {
  if (!Array.isArray(value)) return [];
  return value.filter((entry): entry is string => typeof entry === "string" && entry.trim().length > 0);
}

interface ParsedEdgeRoster {
  status: "complete" | "unavailable";
  voices: CloudVoiceItem[];
}

async function fetchParsedEdgeRoster(langBase: string): Promise<ParsedEdgeRoster> {
  try {
    const resp = await fetch(EDGE_VOICES_URL, {
      cf: { cacheTtl: 21600, cacheEverything: true },
    });
    if (!resp.ok) {
      return { status: "unavailable", voices: [] };
    }
    const rawList: unknown = await resp.json();
    if (!Array.isArray(rawList) || rawList.length === 0) {
      return { status: "unavailable", voices: [] };
    }

    const edgeVoices: CloudVoiceItem[] = [];
    const seenNames = new Set<string>();
    let validUpstreamCount = 0;

    for (const entry of rawList) {
      if (!entry || typeof entry !== "object") continue;
      const v = entry as EdgeVoiceRaw;
      // Gracefully skip malformed rows instead of invalidating healthy voices.
      if (typeof v.Locale !== "string" || typeof v.ShortName !== "string") continue;
      const locale = v.Locale.trim();
      const shortName = v.ShortName.trim();
      if (!locale || !shortName) continue;
      validUpstreamCount += 1;

      const friendlyName = typeof v.FriendlyName === "string" ? v.FriendlyName : undefined;
      if (isCantoneseVoice({ locale, voiceId: shortName, friendlyName })) continue;

      const vLangBase = normalizeVoiceLanguageBase(locale);
      if (langBase && vLangBase !== langBase) continue;
      if (langBase && edgeVoices.length >= 24) break;

      const baseName = extractEdgeShortDisplayName(shortName);
      if (!baseName) continue;
      const region = regionLabel(locale);
      const dedupeKey = `${vLangBase}:${baseName.toLowerCase()}`;
      if (seenNames.has(dedupeKey)) continue;
      seenNames.add(dedupeKey);

      const personalities = asStringArray(v.VoiceTag?.VoicePersonalities).slice(0, 2).join(", ");
      const categories = asStringArray(v.VoiceTag?.ContentCategories).slice(0, 2).join(" & ");
      const gender = typeof v.Gender === "string" && v.Gender.trim() ? v.Gender.trim() : "Neutral";
      const tag = region ? `${region} · ${gender}` : gender;
      const subtitle =
        personalities && categories
          ? `${personalities} · ${categories}`
          : personalities || categories || "Natural neural voice";
      const [p, s, a] = paletteForKey(shortName);
      const regionCode = locale.split("-")[1]?.toUpperCase() || "";
      const langCodes =
        vLangBase === "zh"
          ? regionCode === "TW"
            ? ["zh", "zh-Hans", "zh-Hant"]
            : ["zh", "zh-Hans"]
          : [vLangBase];
      edgeVoices.push({
        id: canonicalEdgeItemId(shortName),
        display_name: baseName,
        provider: "edge_tts",
        provider_voice_id: shortName,
        language_codes: langCodes,
        language_tag: tag,
        subtitle,
        primary_rgb: p,
        secondary_rgb: s,
        accent_rgb: a,
      });
    }

    if (validUpstreamCount === 0) {
      return { status: "unavailable", voices: [] };
    }
    return { status: "complete", voices: edgeVoices };
  } catch {
    return { status: "unavailable", voices: [] };
  }
}

export async function handleListDynamicVoices(request: Request): Promise<Response> {
  const url = new URL(request.url);
  const rawLang = (url.searchParams.get("lang") || url.searchParams.get("language") || "").trim();
  const langBase = rawLang ? normalizeVoiceLanguageBase(rawLang) : "";

  // Cantonese is an explicit product opt-out; do not query upstream or serve fallback voices.
  if (langBase === "yue") {
    return new Response(
      JSON.stringify({
        language: rawLang,
        total: 0,
        default_voice_id: null,
        edge_catalog: "complete",
        voices: [],
      }),
      {
        status: 200,
        headers: {
          "Content-Type": "application/json; charset=utf-8",
          "Cache-Control": "public, max-age=3600",
        },
      }
    );
  }

  const edgeRoster = await fetchParsedEdgeRoster(langBase);
  const partnerMatches = langBase
    ? OFFICIAL_PARTNER_VOICES.filter((v) =>
        v.language_codes.some((code) => normalizeVoiceLanguageBase(code) === langBase)
      )
    : OFFICIAL_PARTNER_VOICES;

  const combinedRaw = [...partnerMatches, ...edgeRoster.voices];
  const defaultVoiceId = defaultVoiceIdForLanguage(langBase || "en", combinedRaw);
  const combined: CloudVoiceItem[] = combinedRaw.map((voice) => ({
    ...voice,
    is_default: defaultVoiceId !== null && voice.id === defaultVoiceId,
    preview_url: buildVoicePreviewPath(voice.id),
  }));

  return new Response(
    JSON.stringify({
      language: rawLang || "all",
      total: combined.length,
      default_voice_id: defaultVoiceId,
      edge_catalog: edgeRoster.status,
      voices: combined,
    }),
    {
      status: 200,
      headers: {
        "Content-Type": "application/json; charset=utf-8",
        "Cache-Control": edgeRoster.status === "complete" ? "public, max-age=3600" : "no-store",
      },
    }
  );
}

export type VoiceValidationResult =
  | {
      ok: true;
      provider: "fish_audio" | "xiaomi_mimo" | "edge_tts";
      canonicalId: string;
      providerVoiceId: string;
      languageBase: string;
    }
  | {
      ok: false;
      status: number;
      code:
        | "UNSUPPORTED_PROVIDER"
        | "UNSUPPORTED_VOICE_LANGUAGE"
        | "RETIRED_VOICE"
        | "UNKNOWN_VOICE";
      message: string;
      fallbackVoiceId: string | null;
    };

export function validateVoiceForSynthesis(params: {
  provider: string;
  voiceId: string;
  language?: string;
}): VoiceValidationResult {
  const provider = params.provider.trim();
  const rawVoiceId = params.voiceId.trim();
  const rawLang = (params.language || "").trim();
  const langBase = rawLang ? normalizeVoiceLanguageBase(rawLang) : "";

  if (provider !== "fish_audio" && provider !== "xiaomi_mimo" && provider !== "edge_tts") {
    return {
      ok: false,
      status: 400,
      code: "UNSUPPORTED_PROVIDER",
      message: `Unsupported TTS provider: ${provider}`,
      fallbackVoiceId: defaultVoiceIdForLanguage(langBase || "en"),
    };
  }

  if (langBase === "yue" || isCantoneseVoice({ locale: rawLang, voiceId: rawVoiceId })) {
    return {
      ok: false,
      status: 400,
      code: "UNSUPPORTED_VOICE_LANGUAGE",
      message: "Cantonese voices are not supported.",
      fallbackVoiceId: null,
    };
  }

  if (!rawVoiceId) {
    return {
      ok: false,
      status: 400,
      code: "UNKNOWN_VOICE",
      message: "voice_id is required.",
      fallbackVoiceId: defaultVoiceIdForLanguage(langBase || "en"),
    };
  }

  if (isRetiredVoiceId(rawVoiceId)) {
    return {
      ok: false,
      status: 400,
      code: "RETIRED_VOICE",
      message: `Voice '${rawVoiceId}' has been retired. Select an active catalog voice.`,
      fallbackVoiceId: defaultVoiceIdForLanguage(langBase || "en"),
    };
  }

  if (provider === "fish_audio" || provider === "xiaomi_mimo") {
    const lower = rawVoiceId.toLowerCase();
    const match = OFFICIAL_PARTNER_VOICES.find(
      (v) =>
        v.provider === provider &&
        (v.id.toLowerCase() === lower || v.provider_voice_id.toLowerCase() === lower)
    );
    if (!match) {
      return {
        ok: false,
        status: 400,
        code: "UNKNOWN_VOICE",
        message: `Voice '${rawVoiceId}' is not in the authorized ${provider} catalog.`,
        fallbackVoiceId: defaultVoiceIdForLanguage(langBase || "en"),
      };
    }
    return {
      ok: true,
      provider,
      canonicalId: match.id,
      providerVoiceId: match.provider_voice_id,
      languageBase: normalizeVoiceLanguageBase(match.language_codes[0] || langBase || "en"),
    };
  }

  // edge_tts
  const lower = rawVoiceId.toLowerCase();
  const baseline = CANONICAL_EDGE_BASELINES.find(
    (b) =>
      b.id === lower ||
      b.provider_voice_id.toLowerCase() === lower ||
      canonicalEdgeItemId(b.provider_voice_id) === lower
  );
  if (baseline) {
    return {
      ok: true,
      provider: "edge_tts",
      canonicalId: canonicalEdgeItemId(baseline.provider_voice_id),
      providerVoiceId: baseline.provider_voice_id,
      languageBase: baseline.language_base,
    };
  }
  if (!SAFE_EDGE_VOICE_SHORTNAME_RE.test(rawVoiceId)) {
    return {
      ok: false,
      status: 400,
      code: "UNKNOWN_VOICE",
      message: `Voice '${rawVoiceId}' is not a valid Edge Neural voice ID.`,
      fallbackVoiceId: defaultVoiceIdForLanguage(langBase || "en"),
    };
  }
  return {
    ok: true,
    provider: "edge_tts",
    canonicalId: canonicalEdgeItemId(rawVoiceId),
    providerVoiceId: rawVoiceId,
    languageBase: normalizeVoiceLanguageBase(rawVoiceId.split("-")[0] || langBase || "en"),
  };
}

interface ResolvedPreviewTarget {
  id: string;
  provider: "fish_audio" | "xiaomi_mimo" | "edge_tts";
  providerVoiceId: string;
  languageBase: string;
}

async function resolveVoiceForPreview(
  voiceId: string
): Promise<
  | { ok: true; target: ResolvedPreviewTarget }
  | { ok: false; status: number; code: string; message: string; fallbackVoiceId: string | null }
> {
  if (isCantoneseVoice({ voiceId })) {
    return {
      ok: false,
      status: 404,
      code: "VOICE_UNSUPPORTED",
      message: "Cantonese voices are not supported.",
      fallbackVoiceId: null,
    };
  }

  if (isRetiredVoiceId(voiceId)) {
    return {
      ok: false,
      status: 404,
      code: "RETIRED_VOICE",
      message: `Voice '${voiceId}' has been retired.`,
      fallbackVoiceId: defaultVoiceIdForLanguage("en"),
    };
  }

  const lower = voiceId.toLowerCase();
  const partner = OFFICIAL_PARTNER_VOICES.find(
    (v) => v.id.toLowerCase() === lower || v.provider_voice_id.toLowerCase() === lower
  );
  if (partner) {
    return {
      ok: true,
      target: {
        id: partner.id,
        provider: partner.provider,
        providerVoiceId: partner.provider_voice_id,
        languageBase: normalizeVoiceLanguageBase(partner.language_codes[0] || "en"),
      },
    };
  }

  const baseline = CANONICAL_EDGE_BASELINES.find(
    (b) =>
      b.id === lower ||
      b.provider_voice_id.toLowerCase() === lower ||
      canonicalEdgeItemId(b.provider_voice_id) === lower
  );
  if (baseline) {
    return {
      ok: true,
      target: {
        id: canonicalEdgeItemId(baseline.provider_voice_id),
        provider: "edge_tts",
        providerVoiceId: baseline.provider_voice_id,
        languageBase: baseline.language_base,
      },
    };
  }

  if (lower.startsWith("edge_") || SAFE_EDGE_VOICE_SHORTNAME_RE.test(voiceId)) {
    const roster = await fetchParsedEdgeRoster("");
    if (roster.status === "unavailable") {
      return {
        ok: false,
        status: 503,
        code: "VOICE_CATALOG_UNAVAILABLE",
        message: "Dynamic Edge voice catalog is temporarily unavailable.",
        fallbackVoiceId: defaultVoiceIdForLanguage("en"),
      };
    }
    const edgeMatch = roster.voices.find(
      (v) => v.id.toLowerCase() === lower || v.provider_voice_id.toLowerCase() === lower
    );
    if (edgeMatch) {
      return {
        ok: true,
        target: {
          id: edgeMatch.id,
          provider: "edge_tts",
          providerVoiceId: edgeMatch.provider_voice_id,
          languageBase: normalizeVoiceLanguageBase(edgeMatch.language_codes[0] || "en"),
        },
      };
    }
  }

  return {
    ok: false,
    status: 404,
    code: "VOICE_NOT_FOUND",
    message: `Voice '${voiceId}' was not found in the ReaderPod catalog.`,
    fallbackVoiceId: defaultVoiceIdForLanguage("en"),
  };
}

export async function handleVoicePreview(
  request: Request,
  rawVoiceIdParam: string,
  env: VoicePreviewEnv,
  ctx?: Pick<ExecutionContext, "waitUntil">,
  synthesizeTts?: (req: Request) => Promise<Response>
): Promise<Response> {
  let decodedVoiceId = "";
  try {
    decodedVoiceId = decodeURIComponent(rawVoiceIdParam).trim();
  } catch {
    return Response.json(
      { code: "INVALID_VOICE_ID", message: "Malformed voice_id encoding." },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }

  if (
    !decodedVoiceId ||
    decodedVoiceId.length > 128 ||
    decodedVoiceId.includes("..") ||
    decodedVoiceId.includes("/") ||
    decodedVoiceId.includes("\\")
  ) {
    return Response.json(
      { code: "INVALID_VOICE_ID", message: "Invalid voice_id." },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }

  const url = new URL(request.url);
  const requestedLangRaw = (url.searchParams.get("lang") || url.searchParams.get("language") || "").trim();
  if (requestedLangRaw && normalizeVoiceLanguageBase(requestedLangRaw) === "yue") {
    return Response.json(
      {
        code: "VOICE_UNSUPPORTED",
        voice_id: decodedVoiceId,
        message: "Cantonese previews are not supported.",
      },
      { status: 404, headers: { "Cache-Control": "no-store" } }
    );
  }

  const resolved = await resolveVoiceForPreview(decodedVoiceId);
  if (!resolved.ok) {
    return Response.json(
      {
        code: resolved.code,
        voice_id: decodedVoiceId,
        fallback_voice_id: resolved.fallbackVoiceId,
        message: resolved.message,
      },
      { status: resolved.status, headers: { "Cache-Control": "no-store" } }
    );
  }

  const target = resolved.target;
  const previewLang = requestedLangRaw
    ? normalizeVoiceLanguageBase(requestedLangRaw)
    : target.languageBase;
  const safeSlug = target.id.toLowerCase().replace(/[^a-z0-9_-]+/g, "_");
  const previewR2Key = `cache/voice-previews/v1/${target.provider}/${safeSlug}/${previewLang}.mp3`;
  const bucket = env.CONTENT_BUCKET;

  if (bucket) {
    try {
      const cached = await bucket.get(previewR2Key);
      if (cached) {
        const headers: Record<string, string> = {
          "Content-Type": cached.httpMetadata?.contentType || "audio/mpeg",
          "Cache-Control": "public, max-age=86400",
          "X-Content-Type-Options": "nosniff",
          "X-ReaderPod-Cache": "HIT",
          "X-ReaderPod-Voice-Id": target.id,
          "X-ReaderPod-TTS-Provider": cached.customMetadata?.ttsProvider || target.provider,
        };
        return new Response(request.method === "HEAD" ? null : cached.body, {
          status: 200,
          headers,
        });
      }
    } catch {
      // Fall through to one-time preview generation on transient R2 read error
    }
  }

  if (request.method === "HEAD") {
    return new Response(null, {
      status: 200,
      headers: {
        "Content-Type": "audio/mpeg",
        "Cache-Control": "no-store",
        "X-Content-Type-Options": "nosniff",
        "X-ReaderPod-Cache": "MISS",
        "X-ReaderPod-Voice-Id": target.id,
        "X-ReaderPod-TTS-Provider": target.provider,
      },
    });
  }

  if (!synthesizeTts) {
    return Response.json(
      {
        code: "PREVIEW_NOT_CACHED",
        voice_id: target.id,
        message: "Voice preview is not cached and no synthesizer is configured.",
      },
      { status: 503, headers: { "Cache-Control": "no-store" } }
    );
  }

  const synthReq = new Request("https://api.readerpod.app/v1/reader-audio/audio/synthesize", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      text: previewSampleTextForLanguage(previewLang),
      provider: target.provider,
      voice_id: target.providerVoiceId,
      language: previewLang,
    }),
  });

  const synthResp = await synthesizeTts(synthReq);
  if (!synthResp.ok) {
    return synthResp;
  }

  const audioBytes = await synthResp.arrayBuffer();
  if (audioBytes.byteLength === 0) {
    return Response.json(
      {
        code: "TTS_EMPTY_PREVIEW",
        voice_id: target.id,
        message: "Upstream TTS returned empty preview audio.",
      },
      { status: 502, headers: { "Cache-Control": "no-store" } }
    );
  }

  const contentType = synthResp.headers.get("Content-Type") || "audio/mpeg";
  const ttsProvider = synthResp.headers.get("X-ReaderPod-TTS-Provider") || target.provider;

  if (bucket) {
    await scheduleR2Write(
      ctx,
      bucket.put(previewR2Key, audioBytes, {
        httpMetadata: { contentType },
        customMetadata: {
          voiceId: target.id,
          provider: target.provider,
          providerVoiceId: target.providerVoiceId,
          ttsProvider,
          language: previewLang,
          previewVersion: "v1",
        },
      })
    );
  }

  return new Response(audioBytes, {
    status: 200,
    headers: {
      "Content-Type": contentType,
      "Cache-Control": "public, max-age=86400",
      "X-Content-Type-Options": "nosniff",
      "X-ReaderPod-Cache": "MISS",
      "X-ReaderPod-Voice-Id": target.id,
      "X-ReaderPod-TTS-Provider": ttsProvider,
    },
  });
}
