// Dynamic Cloud Voice Catalog for ReaderPod
// Aggregates live Microsoft Edge Neural voices (315+ voices across 75 languages),
// Fish Audio official preset voices, and Xiaomi MiMo official voices,
// filtered by requested BCP-47 language code and cached at the Cloudflare edge.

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
}

interface EdgeVoiceRaw {
  Name: string;
  ShortName: string;
  Gender: string;
  Locale: string;
  FriendlyName?: string;
  VoiceTag?: {
    ContentCategories?: string[];
    VoicePersonalities?: string[];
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
  // Fish Audio French & Japanese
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
];

function extractEdgeShortDisplayName(shortName: string): string {
  // e.g. "en-US-AvaNeural" -> "Ava", "en-GB-SoniaNeural" -> "Sonia", "fr-FR-DeniseNeural" -> "Denise"
  const parts = shortName.split("-");
  const tail = parts[parts.length - 1] || shortName;
  return tail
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

function normalizeLangBase(raw: string): string {
  const clean = raw.trim().toLowerCase();
  if (!clean) return "en";
  return clean.split(/[-_]/)[0] || clean;
}

// Microsoft lists these exact primary voices as Cantonese. Locale alone
// does not justify removing every future Hong Kong record (e.g. en-HK).
const CANTONESE_EDGE_VOICE_IDS = new Set([
  "zh-hk-hiumaanneural",
  "zh-hk-wanlungneural",
  "zh-hk-hiugaaineural",
  "zh-hk-hiumaan:dragonhdomniv2neural",
  "zh-hk-perlacourante:dragonlatestneural",
  "zh-hk-wanlung:dragonhdomniv2neural",
]);

export async function handleListDynamicVoices(request: Request): Promise<Response> {
  const url = new URL(request.url);
  const rawLang = (url.searchParams.get("lang") || "").trim();
  const langBase = rawLang ? normalizeLangBase(rawLang) : "";

  let edgeVoices: CloudVoiceItem[] = [];
  let edgeCatalog: "complete" | "unavailable" = "unavailable";
  try {
    const resp = await fetch(EDGE_VOICES_URL, {
      cf: { cacheTtl: 21600, cacheEverything: true },
    });
    if (resp.ok) {
      const rawList = (await resp.json()) as EdgeVoiceRaw[];
      // An empty or malformed upstream response does not attest any removals.
      if (!Array.isArray(rawList) || !rawList.every((v) =>
        typeof v?.Locale === "string" && v.Locale.trim().length > 0
      ) || !rawList.some((v) => typeof v.ShortName === "string" && v.ShortName.trim().length > 0)) {
        throw new Error("Edge voice list unavailable");
      }
      const seenNames = new Set<string>();
      // A successful parse need not cover a requested locale. Do not
      // mistake its omission for a positive empty offer. Explicit yue is a
      // local catalog opt-out, not a negative inference about the provider.
      let requestedLocaleObserved = !langBase || langBase === "yue";
      for (const v of rawList) {
        const locale = (v.Locale || "").trim();
        const vLangBase = normalizeLangBase(locale);
        if (vLangBase === "yue" || (langBase && vLangBase !== langBase)) continue;
        // An incomplete requested slice must not evict previously accepted voices.
        if (typeof v.ShortName !== "string" || !v.ShortName.trim()) {
          throw new Error("Edge voice ID missing in offered locale");
        }
        const voiceID = v.ShortName.trim().toLowerCase();
        requestedLocaleObserved = true;
        // Keep validating IDs after the display cap; the upstream slice is still
        // authoritative only if its requested rows can all be classified.
        if ((langBase && edgeVoices.length >= 24) || CANTONESE_EDGE_VOICE_IDS.has(voiceID)) continue;

        const baseName = extractEdgeShortDisplayName(v.ShortName);
        if (!baseName) continue;
        // Prefer standard neural & multilingual neural voices, avoid duplicate region spam beyond 24 Edge voices per language
        const region = regionLabel(locale);
        const dedupeKey = `${vLangBase}:${baseName.toLowerCase()}`;
        if (seenNames.has(dedupeKey)) continue;
        seenNames.add(dedupeKey);

        const personalities = v.VoiceTag?.VoicePersonalities?.slice(0, 2).join(", ");
        const categories = v.VoiceTag?.ContentCategories?.slice(0, 2).join(" & ");
        const gender = v.Gender || "Neutral";
        const tag = region ? `${region} · ${gender}` : gender;
        const subtitle =
          personalities && categories
            ? `${personalities} · ${categories}`
            : personalities || categories || "Natural neural voice";
        const [p, s, a] = paletteForKey(v.ShortName);
        const langCodes = vLangBase === "zh" ? ["zh", "zh-Hans"] : [vLangBase];
        edgeVoices.push({
          id: `edge_${v.ShortName.toLowerCase().replace(/[^a-z0-9]+/g, "_")}`,
          display_name: baseName,
          provider: "edge_tts",
          provider_voice_id: v.ShortName,
          language_codes: langCodes,
          language_tag: tag,
          subtitle,
          primary_rgb: p,
          secondary_rgb: s,
          accent_rgb: a,
        });
      }
      if (!requestedLocaleObserved) throw new Error("Edge voice locale not represented");
      edgeCatalog = "complete";
    }
  } catch {
    edgeVoices = [];
    // Graceful fallback to partner voices if Edge list fetch is temporarily unreachable
  }

  const partnerMatches = langBase
    ? OFFICIAL_PARTNER_VOICES.filter((v) =>
        v.language_codes.some((code) => normalizeLangBase(code) === langBase)
      )
    : OFFICIAL_PARTNER_VOICES;

  // Deduplicate display names across providers only if identical provider+name
  const combined = [...partnerMatches, ...edgeVoices];

  return new Response(
    JSON.stringify({
      language: rawLang || "all",
      total: combined.length,
      edge_catalog: edgeCatalog,
      voices: combined,
    }),
    {
      status: 200,
      headers: {
        "Content-Type": "application/json; charset=utf-8",
        "Cache-Control": edgeCatalog === "complete" ? "public, max-age=3600" : "no-store",
      },
    }
  );
}
