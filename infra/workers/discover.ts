import { capturePostHogEvent, type PostHogEnv } from "./authors";
import { isBlocklistedDomain } from "./extract";

export interface DiscoverEnv extends PostHogEnv {
  CONTENT_BUCKET?: R2Bucket;
  EXTRACTION_DOMAIN_BLOCKLIST?: string;
  EXTRACTION_BLOCKLIST_EXTRA?: string;
  CF_VERTEX_PROJECT_ID?: string;
  GOOGLE_DISCOVERY_ENGINE_PROJECT_ID?: string;
  GOOGLE_DISCOVERY_ENGINE_ACCESS_TOKEN?: string;
  GOOGLE_RANKING_API_KEY?: string;
}

export type DiscoverSectionSlug =
  | "top_picks"
  | "for_you"
  | "deep_reads"
  | "five_min_reads"
  | "rising"
  | "topics";

export type DiscoverSignalType =
  | "open"
  | "save"
  | "thumbs_up"
  | "thumbs_down"
  | "dismiss";

export type RankingEngineName = "google_ranking_api" | "hybrid_semantic_freshness";

export interface DiscoverSourceDef {
  slug: string;
  name: string;
  domain: string;
  feedUrl: string;
  topics: string[];
  defaultAuthor?: string;
  kind: "publisher" | "author" | "newsletter";
  qualityWeight: number;
  typicalReadMinutes: number;
}

export interface DiscoverCatalogArticle {
  id: string;
  canonical_url: string;
  title: string;
  summary: string;
  author_name: string;
  author_slug: string;
  source_slug: string;
  source_name: string;
  source_domain: string;
  cover_image_url: string | null;
  detected_language: string;
  topics: string[];
  reading_time_minutes: number;
  word_count: number;
  published_at: string;
  quality_weight: number;
}

export interface DiscoverCatalogSnapshot {
  version: 1;
  generated_at: string;
  source_count: number;
  synced_sources: number;
  failed_sources: string[];
  item_count: number;
  items: DiscoverCatalogArticle[];
}

export interface DiscoverCard {
  id: string;
  article_id: string;
  catalog_item_id: string;
  canonical_url: string;
  url: string;
  title: string;
  summary: string;
  authors: Array<{ name: string; slug: string }>;
  author_name: string;
  source_name: string;
  source_domain: string;
  cover_image_url: string | null;
  detected_language: string;
  topics: string[];
  reading_time_minutes: number;
  published_at: string;
  score: number;
  reason: {
    reason_type: string;
    label: string;
    is_external_signal: boolean;
  };
  is_saved: boolean;
}

export interface DiscoverSectionPayload {
  section_key: DiscoverSectionSlug;
  slug: DiscoverSectionSlug;
  title: string;
  subtitle: string;
  layout: "carousel_hero" | "carousel_standard" | "carousel_compact";
  has_more: boolean;
  cards: DiscoverCard[];
}

export interface UserSignalRecord {
  item_url: string;
  signal: DiscoverSignalType;
  section?: string;
  topics?: string[];
  source_domain?: string;
  recorded_at: string;
}

export interface UserSignalProfile {
  user_id: string;
  updated_at: string;
  saved_urls: string[];
  dismissed_urls: string[];
  topic_weights: Record<string, number>;
  source_weights: Record<string, number>;
  recent_signals: UserSignalRecord[];
}

const CATALOG_R2_KEY = "discover/catalog_v1.json";
const CATALOG_TTL_MS = 30 * 60 * 1000; // 30 minutes
const FEED_FETCH_TIMEOUT_MS = 4_500;
const GOOGLE_RANKING_TIMEOUT_MS = 2_500;
const MAX_ITEMS_PER_SOURCE = 12;
const MAX_CATALOG_ITEMS = 280;
const PUBLISHER_DIVERSITY_CAP = 2;
const USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app; discover-crawler)";

export const VALID_DISCOVER_SECTIONS: readonly DiscoverSectionSlug[] = [
  "top_picks",
  "for_you",
  "deep_reads",
  "five_min_reads",
  "rising",
  "topics",
] as const;

export const VALID_SIGNAL_TYPES: readonly DiscoverSignalType[] = [
  "open",
  "save",
  "thumbs_up",
  "thumbs_down",
  "dismiss",
] as const;

export const SECTION_METADATA: Record<
  DiscoverSectionSlug,
  {
    title: string;
    subtitle: string;
    layout: "carousel_hero" | "carousel_standard" | "carousel_compact";
  }
> = {
  top_picks: {
    title: "Top Picks",
    subtitle: "Editorial standouts across flagship publications",
    layout: "carousel_hero",
  },
  for_you: {
    title: "For You",
    subtitle: "Personalized from your topics and reading signals",
    layout: "carousel_standard",
  },
  deep_reads: {
    title: "Deep Reads",
    subtitle: "Long-form essays and investigations worth lingering over",
    layout: "carousel_standard",
  },
  five_min_reads: {
    title: "5-Min Reads",
    subtitle: "Sharp, high-signal pieces you can finish in minutes",
    layout: "carousel_compact",
  },
  rising: {
    title: "Rising",
    subtitle: "Freshly published across independent writers and magazines",
    layout: "carousel_standard",
  },
  topics: {
    title: "Topics",
    subtitle: "Explore AI, Engineering, Science, Philosophy, Economics & Culture",
    layout: "carousel_standard",
  },
};

export const CURATED_DISCOVER_SOURCES: readonly DiscoverSourceDef[] = [
  {
    slug: "aeon",
    name: "Aeon",
    domain: "aeon.co",
    feedUrl: "https://aeon.co/feed.rss",
    topics: ["philosophy", "culture", "science"],
    kind: "publisher",
    qualityWeight: 0.98,
    typicalReadMinutes: 14,
  },
  {
    slug: "psyche",
    name: "Psyche",
    domain: "psyche.co",
    feedUrl: "https://psyche.co/feed",
    topics: ["psychology", "philosophy", "culture"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 7,
  },
  {
    slug: "quanta-magazine",
    name: "Quanta Magazine",
    domain: "quantamagazine.org",
    feedUrl: "https://api.quantamagazine.org/feed/",
    topics: ["science", "ai", "math"],
    kind: "publisher",
    qualityWeight: 0.99,
    typicalReadMinutes: 11,
  },
  {
    slug: "works-in-progress",
    name: "Works in Progress",
    domain: "worksinprogress.co",
    feedUrl: "https://worksinprogress.co/feed.xml",
    topics: ["economics", "science", "history"],
    kind: "publisher",
    qualityWeight: 0.97,
    typicalReadMinutes: 16,
  },
  {
    slug: "guardian-long-read",
    name: "The Guardian Long Read",
    domain: "theguardian.com",
    feedUrl: "https://www.theguardian.com/news/series/the-long-read/rss",
    topics: ["culture", "society", "economics"],
    kind: "publisher",
    qualityWeight: 0.96,
    typicalReadMinutes: 18,
  },
  {
    slug: "simon-willison",
    name: "Simon Willison's Weblog",
    domain: "simonwillison.net",
    feedUrl: "https://simonwillison.net/atom/everything/",
    topics: ["ai", "engineering", "tech"],
    defaultAuthor: "Simon Willison",
    kind: "author",
    qualityWeight: 0.95,
    typicalReadMinutes: 4,
  },
  {
    slug: "stratechery",
    name: "Stratechery",
    domain: "stratechery.com",
    feedUrl: "https://stratechery.com/feed/",
    topics: ["tech", "business", "ai"],
    defaultAuthor: "Ben Thompson",
    kind: "newsletter",
    qualityWeight: 0.96,
    typicalReadMinutes: 10,
  },
  {
    slug: "farnam-street",
    name: "Farnam Street",
    domain: "fs.blog",
    feedUrl: "https://fs.blog/feed/",
    topics: ["psychology", "philosophy", "business"],
    defaultAuthor: "Shane Parrish",
    kind: "newsletter",
    qualityWeight: 0.9,
    typicalReadMinutes: 6,
  },
  {
    slug: "noema",
    name: "Noema Magazine",
    domain: "noemamag.com",
    feedUrl: "https://www.noemamag.com/feed/",
    topics: ["philosophy", "society", "ai"],
    kind: "publisher",
    qualityWeight: 0.95,
    typicalReadMinutes: 13,
  },
  {
    slug: "mit-tech-review",
    name: "MIT Technology Review",
    domain: "technologyreview.com",
    feedUrl: "https://www.technologyreview.com/feed/",
    topics: ["ai", "tech", "science"],
    kind: "publisher",
    qualityWeight: 0.94,
    typicalReadMinutes: 6,
  },
  {
    slug: "paul-graham",
    name: "Paul Graham",
    domain: "paulgraham.com",
    feedUrl: "http://www.aaronsw.com/2002/feeds/pgessays.rss",
    topics: ["startups", "tech", "philosophy"],
    defaultAuthor: "Paul Graham",
    kind: "author",
    qualityWeight: 0.97,
    typicalReadMinutes: 12,
  },
  {
    slug: "asimov-press",
    name: "Asimov Press",
    domain: "asimov.press",
    feedUrl: "https://www.asimov.press/feed",
    topics: ["science", "engineering", "history"],
    kind: "publisher",
    qualityWeight: 0.94,
    typicalReadMinutes: 15,
  },
  {
    slug: "astral-codex-ten",
    name: "Astral Codex Ten",
    domain: "astralcodexten.com",
    feedUrl: "https://www.astralcodexten.com/feed",
    topics: ["science", "psychology", "economics"],
    defaultAuthor: "Scott Alexander",
    kind: "newsletter",
    qualityWeight: 0.93,
    typicalReadMinutes: 14,
  },
  {
    slug: "marginal-revolution",
    name: "Marginal Revolution",
    domain: "marginalrevolution.com",
    feedUrl: "https://marginalrevolution.com/feed",
    topics: ["economics", "society", "tech"],
    defaultAuthor: "Tyler Cowen",
    kind: "author",
    qualityWeight: 0.89,
    typicalReadMinutes: 3,
  },
  {
    slug: "benedict-evans",
    name: "Benedict Evans",
    domain: "ben-evans.com",
    feedUrl: "https://www.ben-evans.com/benedictevans?format=rss",
    topics: ["tech", "ai", "business"],
    defaultAuthor: "Benedict Evans",
    kind: "newsletter",
    qualityWeight: 0.92,
    typicalReadMinutes: 8,
  },
  {
    slug: "pragmatic-engineer",
    name: "The Pragmatic Engineer",
    domain: "newsletter.pragmaticengineer.com",
    feedUrl: "https://newsletter.pragmaticengineer.com/feed",
    topics: ["engineering", "tech", "business"],
    defaultAuthor: "Gergely Orosz",
    kind: "newsletter",
    qualityWeight: 0.93,
    typicalReadMinutes: 11,
  },
  {
    slug: "interconnected",
    name: "Interconnected",
    domain: "interconnected.org",
    feedUrl: "https://interconnected.org/home/feed",
    topics: ["tech", "ai", "culture"],
    defaultAuthor: "Matt Webb",
    kind: "author",
    qualityWeight: 0.88,
    typicalReadMinutes: 4,
  },
  {
    slug: "lilian-weng",
    name: "Lil'Log",
    domain: "lilianweng.github.io",
    feedUrl: "https://lilianweng.github.io/index.xml",
    topics: ["ai", "engineering", "science"],
    defaultAuthor: "Lilian Weng",
    kind: "author",
    qualityWeight: 0.96,
    typicalReadMinutes: 16,
  },
  {
    slug: "julia-evans",
    name: "Julia Evans",
    domain: "jvns.ca",
    feedUrl: "https://jvns.ca/atom.xml",
    topics: ["engineering", "tech"],
    defaultAuthor: "Julia Evans",
    kind: "author",
    qualityWeight: 0.92,
    typicalReadMinutes: 5,
  },
  {
    slug: "martin-fowler",
    name: "Martin Fowler",
    domain: "martinfowler.com",
    feedUrl: "https://martinfowler.com/feed.atom",
    topics: ["engineering", "tech", "ai"],
    defaultAuthor: "Martin Fowler",
    kind: "author",
    qualityWeight: 0.93,
    typicalReadMinutes: 9,
  },
  {
    slug: "construction-physics",
    name: "Construction Physics",
    domain: "construction-physics.com",
    feedUrl: "https://www.construction-physics.com/feed",
    topics: ["engineering", "economics", "history"],
    defaultAuthor: "Brian Potter",
    kind: "newsletter",
    qualityWeight: 0.94,
    typicalReadMinutes: 14,
  },
  {
    slug: "nautilus",
    name: "Nautilus",
    domain: "nautil.us",
    feedUrl: "https://nautil.us/feed/",
    topics: ["science", "philosophy", "culture"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 10,
  },
  {
    slug: "asterisk",
    name: "Asterisk Magazine",
    domain: "asteriskmag.com",
    feedUrl: "https://asteriskmag.com/feed",
    topics: ["science", "economics", "society"],
    kind: "publisher",
    qualityWeight: 0.93,
    typicalReadMinutes: 13,
  },
  {
    slug: "dan-luu",
    name: "Dan Luu",
    domain: "danluu.com",
    feedUrl: "https://danluu.com/atom.xml",
    topics: ["engineering", "tech"],
    defaultAuthor: "Dan Luu",
    kind: "author",
    qualityWeight: 0.92,
    typicalReadMinutes: 12,
  },
];

const TRACKING_QUERY_PARAMS = new Set([
  "utm_source",
  "utm_medium",
  "utm_campaign",
  "utm_term",
  "utm_content",
  "ref",
  "source",
  "fbclid",
  "gclid",
  "mc_cid",
  "mc_eid",
]);

const STOPWORDS = new Set([
  "the",
  "and",
  "for",
  "that",
  "with",
  "from",
  "this",
  "into",
  "about",
  "what",
  "when",
  "where",
  "which",
  "while",
  "their",
  "there",
  "these",
  "those",
  "have",
  "has",
  "had",
  "will",
  "would",
  "could",
  "should",
  "your",
  "our",
  "they",
  "them",
  "been",
  "being",
  "more",
  "most",
  "very",
  "just",
  "than",
  "then",
  "also",
  "only",
  "over",
  "under",
  "after",
  "before",
  "how",
  "why",
  "who",
  "are",
  "was",
  "were",
  "not",
  "but",
  "you",
  "all",
  "can",
  "new",
  "one",
  "two",
  "out",
  "now",
]);

const TOPIC_SYNONYMS: Record<string, string> = {
  ai: "ai",
  "artificial intelligence": "ai",
  "machine learning": "ai",
  llm: "ai",
  llms: "ai",
  tech: "tech",
  technology: "tech",
  computing: "tech",
  software: "engineering",
  engineering: "engineering",
  programming: "engineering",
  systems: "engineering",
  science: "science",
  physics: "science",
  biology: "science",
  math: "science",
  mathematics: "science",
  philosophy: "philosophy",
  ethics: "philosophy",
  economics: "economics",
  economy: "economics",
  finance: "economics",
  business: "business",
  startups: "business",
  startup: "business",
  culture: "culture",
  arts: "culture",
  literature: "culture",
  psychology: "psychology",
  mind: "psychology",
  society: "society",
  politics: "society",
  history: "history",
};

// In-memory isolate cache for sub-5ms warm reads
let inMemoryCatalog: { snapshot: DiscoverCatalogSnapshot; loadedAt: number } | null = null;
let inFlightRefresh: Promise<DiscoverCatalogSnapshot> | null = null;

export function resetDiscoverCacheForTests(): void {
  inMemoryCatalog = null;
  inFlightRefresh = null;
}

export function canonicalizeUrl(rawUrl: string): string | null {
  const trimmed = rawUrl.trim();
  if (!trimmed) return null;
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    parsed.hash = "";
    for (const key of Array.from(parsed.searchParams.keys())) {
      if (TRACKING_QUERY_PARAMS.has(key.toLowerCase())) {
        parsed.searchParams.delete(key);
      }
    }
    const normalized = parsed.toString();
    return normalized.endsWith("/") && parsed.pathname !== "/" ? normalized.slice(0, -1) : normalized;
  } catch {
    return null;
  }
}

export function slugify(input: string): string {
  return (
    input
      .toLowerCase()
      .replace(/[^a-z0-9]+/g, "-")
      .replace(/^-+|-+$/g, "")
      .slice(0, 64) || "unknown"
  );
}

export function stableArticleId(canonicalUrl: string): string {
  // Deterministic 32-bit FNV-1a hex pairs -> UUID-shaped stable ID for client/Django compatibility
  let h1 = 0x811c9dc5;
  let h2 = 0x01000193;
  for (let i = 0; i < canonicalUrl.length; i++) {
    const c = canonicalUrl.charCodeAt(i);
    h1 ^= c;
    h1 = Math.imul(h1, 0x01000193);
    h2 ^= c + i;
    h2 = Math.imul(h2, 0x85ebca6b);
  }
  const hex1 = (h1 >>> 0).toString(16).padStart(8, "0");
  const hex2 = (h2 >>> 0).toString(16).padStart(8, "0");
  const hex3 = ((h1 ^ h2) >>> 0).toString(16).padStart(8, "0");
  const hex4 = ((Math.imul(h1, 31) ^ h2) >>> 0).toString(16).padStart(8, "0");
  const full = `${hex1}${hex2}${hex3}${hex4}`;
  return `${full.slice(0, 8)}-${full.slice(8, 12)}-4${full.slice(13, 16)}-8${full.slice(17, 20)}-${full.slice(20, 32)}`;
}

export function decodeHtmlEntities(input: string): string {
  if (!input) return "";
  return input
    .replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, "$1")
    .replace(/&#x([0-9a-fA-F]+);/g, (_m, hex: string) => {
      const code = Number.parseInt(hex, 16);
      return Number.isFinite(code) ? String.fromCodePoint(code) : "";
    })
    .replace(/&#(\d+);/g, (_m, dec: string) => {
      const code = Number.parseInt(dec, 10);
      return Number.isFinite(code) ? String.fromCodePoint(code) : "";
    })
    .replace(/&nbsp;/gi, " ")
    .replace(/&amp;/gi, "&")
    .replace(/&lt;/gi, "<")
    .replace(/&gt;/gi, ">")
    .replace(/&quot;/gi, '"')
    .replace(/&apos;|&#39;/gi, "'")
    .replace(/&mdash;/gi, "—")
    .replace(/&ndash;/gi, "–")
    .replace(/&hellip;/gi, "…")
    .replace(/&rsquo;|&lsquo;/gi, "'")
    .replace(/&rdquo;|&ldquo;/gi, '"');
}

function stripHtmlTags(raw: string): string {
  const decoded = decodeHtmlEntities(raw);
  return decoded
    .replace(/<script[\s\S]*?<\/script>/gi, " ")
    .replace(/<style[\s\S]*?<\/style>/gi, " ")
    .replace(/<[^>]+>/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}

function extractTagContent(block: string, tagNames: string[]): string {
  for (const tag of tagNames) {
    const escaped = tag.replace(/:/g, "\\:");
    const regex = new RegExp(`<${escaped}(?:\\s[^>]*)?>([\\s\\S]*?)<\\/${escaped}>`, "i");
    const match = regex.exec(block);
    if (match && match[1]) {
      return match[1].trim();
    }
  }
  return "";
}

function extractAllTagContents(block: string, tagName: string): string[] {
  const escaped = tagName.replace(/:/g, "\\:");
  const regex = new RegExp(`<${escaped}(?:\\s[^>]*)?>([\\s\\S]*?)<\\/${escaped}>`, "gi");
  const out: string[] = [];
  let match: RegExpExecArray | null;
  while ((match = regex.exec(block)) !== null) {
    const val = stripHtmlTags(match[1] || "");
    if (val) out.push(val);
  }
  return out;
}

function extractAtomLink(block: string): string {
  const linkTags = block.match(/<link\b[^>]*>/gi) || [];
  let fallback = "";
  for (const tag of linkTags) {
    const hrefMatch = /\bhref\s*=\s*["']([^"']+)["']/i.exec(tag);
    if (!hrefMatch) continue;
    const href = decodeHtmlEntities(hrefMatch[1]).trim();
    if (!href) continue;
    const relMatch = /\brel\s*=\s*["']([^"']+)["']/i.exec(tag);
    const rel = relMatch ? relMatch[1].toLowerCase() : "alternate";
    if (rel === "alternate") return href;
    if (!fallback && rel !== "self" && rel !== "enclosure") {
      fallback = href;
    }
  }
  if (fallback) return fallback;
  const plainLink = extractTagContent(block, ["link"]);
  return decodeHtmlEntities(plainLink).trim();
}

function extractImageUrl(block: string, htmlBodies: string[]): string | null {
  const candidates: string[] = [];

  const mediaPatterns = [
    /<media:content\b[^>]*\burl\s*=\s*["']([^"']+)["'][^>]*>/gi,
    /<media:thumbnail\b[^>]*\burl\s*=\s*["']([^"']+)["'][^>]*>/gi,
    /<enclosure\b[^>]*\btype\s*=\s*["']image\/[^"']*["'][^>]*\burl\s*=\s*["']([^"']+)["'][^>]*>/gi,
    /<enclosure\b[^>]*\burl\s*=\s*["']([^"']+)["'][^>]*\btype\s*=\s*["']image\/[^"']*["'][^>]*>/gi,
  ];
  for (const pattern of mediaPatterns) {
    let m: RegExpExecArray | null;
    while ((m = pattern.exec(block)) !== null) {
      if (m[1]) candidates.push(decodeHtmlEntities(m[1]).trim());
    }
  }

  for (const rawHtml of htmlBodies) {
    if (!rawHtml) continue;
    const decoded = decodeHtmlEntities(rawHtml);
    const imgRegex = /<img\b[^>]*\bsrc\s*=\s*["']([^"']+)["'][^>]*>/gi;
    let m: RegExpExecArray | null;
    while ((m = imgRegex.exec(decoded)) !== null) {
      if (m[1]) candidates.push(decodeHtmlEntities(m[1]).trim());
    }
  }

  for (const candidate of candidates) {
    if (!candidate.startsWith("http://") && !candidate.startsWith("https://")) continue;
    const lower = candidate.toLowerCase();
    if (
      lower.includes("pixel") ||
      lower.includes("tracker") ||
      lower.includes("1x1") ||
      lower.includes("favicon") ||
      lower.includes("doubleclick") ||
      lower.endsWith(".ico")
    ) {
      continue;
    }
    return candidate;
  }
  return null;
}

function normalizeTopics(sourceTopics: string[], rawCategories: string[]): string[] {
  const set = new Set<string>();
  for (const t of sourceTopics) {
    const mapped = TOPIC_SYNONYMS[t.toLowerCase()] || t.toLowerCase();
    if (mapped) set.add(mapped);
  }
  for (const cat of rawCategories) {
    const clean = cat.toLowerCase().trim();
    if (!clean || clean.length > 40) continue;
    const mapped = TOPIC_SYNONYMS[clean];
    if (mapped) {
      set.add(mapped);
    }
  }
  return Array.from(set).slice(0, 5);
}

function parseIsoDate(raw: string, fallbackIso: string): string {
  const cleaned = stripHtmlTags(raw);
  if (!cleaned) return fallbackIso;
  const parsed = new Date(cleaned);
  if (Number.isNaN(parsed.getTime())) return fallbackIso;
  const year = parsed.getUTCFullYear();
  if (year < 1995 || year > 2100) return fallbackIso;
  return parsed.toISOString();
}

export function parseRssOrAtomFeed(
  xml: string,
  source: DiscoverSourceDef,
  nowIso: string = new Date().toISOString()
): DiscoverCatalogArticle[] {
  if (!xml || xml.length < 40) return [];

  const isAtom = /<feed[\s>]/i.test(xml) && /<entry[\s>]/i.test(xml);
  const blockRegex = isAtom ? /<entry\b[^>]*>([\s\S]*?)<\/entry>/gi : /<item\b[^>]*>([\s\S]*?)<\/item>/gi;
  const results: DiscoverCatalogArticle[] = [];
  const seenUrls = new Set<string>();

  let match: RegExpExecArray | null;
  while ((match = blockRegex.exec(xml)) !== null) {
    if (results.length >= MAX_ITEMS_PER_SOURCE) break;
    const block = match[1] || "";

    const rawTitle = extractTagContent(block, ["title"]);
    const title = stripHtmlTags(rawTitle);
    if (!title || title.length < 4) continue;

    let rawLink = isAtom ? extractAtomLink(block) : decodeHtmlEntities(extractTagContent(block, ["link"]));
    if (!rawLink) {
      const guid = decodeHtmlEntities(extractTagContent(block, ["guid", "id"]));
      if (guid.startsWith("http://") || guid.startsWith("https://")) {
        rawLink = guid;
      }
    }
    const canonicalUrl = canonicalizeUrl(rawLink);
    if (!canonicalUrl || seenUrls.has(canonicalUrl)) continue;
    seenUrls.add(canonicalUrl);

    const rawContent = extractTagContent(block, ["content:encoded", "content"]);
    const rawDesc = extractTagContent(block, ["description", "summary"]);
    const contentText = stripHtmlTags(rawContent);
    const descText = stripHtmlTags(rawDesc);
    const primaryText = contentText.length >= descText.length ? contentText : descText;

    let summary = descText || contentText;
    if (summary.length > 260) {
      summary = `${summary.slice(0, 257).replace(/\s+\S*$/, "").trimEnd()}...`;
    }
    if (!summary) {
      summary = `Published by ${source.name}.`;
    }

    const wordsInFeed = primaryText ? primaryText.split(/\s+/).filter(Boolean).length : 0;
    const readingTimeMinutes =
      wordsInFeed >= 220
        ? Math.max(2, Math.min(45, Math.round(wordsInFeed / 225)))
        : source.typicalReadMinutes;
    const wordCount = wordsInFeed >= 220 ? wordsInFeed : readingTimeMinutes * 225;

    let rawAuthor = extractTagContent(block, ["dc:creator"]);
    if (!rawAuthor) {
      const authorBlock = extractTagContent(block, ["author"]);
      rawAuthor = extractTagContent(authorBlock, ["name"]) || authorBlock;
    }
    const authorName =
      stripHtmlTags(rawAuthor).replace(/^by\s+/i, "").trim() || source.defaultAuthor || source.name;

    const rawDate = extractTagContent(block, ["pubDate", "published", "updated", "dc:date"]);
    const publishedAt = parseIsoDate(rawDate, nowIso);

    const categories = extractAllTagContents(block, "category");
    const catAttrRegex = /<category\b[^>]*\bterm\s*=\s*["']([^"']+)["'][^>]*\/?>/gi;
    let catMatch: RegExpExecArray | null;
    while ((catMatch = catAttrRegex.exec(block)) !== null) {
      if (catMatch[1]) categories.push(decodeHtmlEntities(catMatch[1]));
    }
    const topics = normalizeTopics(source.topics, categories);
    const coverImageUrl = extractImageUrl(block, [rawContent, rawDesc]);

    results.push({
      id: stableArticleId(canonicalUrl),
      canonical_url: canonicalUrl,
      title,
      summary,
      author_name: authorName,
      author_slug: slugify(authorName),
      source_slug: source.slug,
      source_name: source.name,
      source_domain: source.domain,
      cover_image_url: coverImageUrl,
      detected_language: "en",
      topics,
      reading_time_minutes: readingTimeMinutes,
      word_count: wordCount,
      published_at: publishedAt,
      quality_weight: source.qualityWeight,
    });
  }

  return results;
}

async function fetchSingleFeed(
  source: DiscoverSourceDef,
  nowIso: string
): Promise<{ source: DiscoverSourceDef; items: DiscoverCatalogArticle[]; ok: boolean }> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), FEED_FETCH_TIMEOUT_MS);
  try {
    const resp = await fetch(source.feedUrl, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": USER_AGENT,
        Accept: "application/rss+xml, application/atom+xml, application/xml, text/xml;q=0.9, */*;q=0.5",
      },
    });
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      return { source, items: [], ok: false };
    }
    const xml = await resp.text();
    const items = parseRssOrAtomFeed(xml, source, nowIso);
    return { source, items, ok: items.length > 0 };
  } catch {
    return { source, items: [], ok: false };
  } finally {
    clearTimeout(timer);
  }
}

export async function refreshDiscoverCatalog(
  env: DiscoverEnv,
  ctx?: ExecutionContext,
  sources: readonly DiscoverSourceDef[] = CURATED_DISCOVER_SOURCES
): Promise<DiscoverCatalogSnapshot> {
  if (inFlightRefresh && sources === CURATED_DISCOVER_SOURCES) {
    return inFlightRefresh;
  }

  const run = async (): Promise<DiscoverCatalogSnapshot> => {
    const startedAt = Date.now();
    const nowIso = new Date().toISOString();

    const settled = await Promise.all(sources.map((src) => fetchSingleFeed(src, nowIso)));

    const byUrl = new Map<string, DiscoverCatalogArticle>();
    let syncedSources = 0;
    const failedSources: string[] = [];

    for (const res of settled) {
      if (res.ok) {
        syncedSources += 1;
      } else {
        failedSources.push(res.source.slug);
      }
      for (const item of res.items) {
        if (
          isBlocklistedDomain(
            item.canonical_url,
            env.EXTRACTION_DOMAIN_BLOCKLIST,
            env.EXTRACTION_BLOCKLIST_EXTRA
          )
        ) {
          continue;
        }
        const existing = byUrl.get(item.canonical_url);
        if (!existing || item.quality_weight > existing.quality_weight) {
          byUrl.set(item.canonical_url, item);
        }
      }
    }

    const items = Array.from(byUrl.values())
      .sort((a, b) => Date.parse(b.published_at) - Date.parse(a.published_at))
      .slice(0, MAX_CATALOG_ITEMS);

    const snapshot: DiscoverCatalogSnapshot = {
      version: 1,
      generated_at: nowIso,
      source_count: sources.length,
      synced_sources: syncedSources,
      failed_sources: failedSources,
      item_count: items.length,
      items,
    };

    if (items.length > 0) {
      inMemoryCatalog = { snapshot, loadedAt: Date.now() };
      if (env.CONTENT_BUCKET) {
        await env.CONTENT_BUCKET.put(CATALOG_R2_KEY, JSON.stringify(snapshot), {
          httpMetadata: { contentType: "application/json; charset=utf-8" },
        }).catch(() => {});
      }
    }

    capturePostHogEvent(
      env,
      "discover_supply_synced",
      {
        distinct_id: "readerpod-discover-cron",
        source_count: snapshot.source_count,
        synced_sources: snapshot.synced_sources,
        failed_count: snapshot.failed_sources.length,
        item_count: snapshot.item_count,
        duration_ms: Date.now() - startedAt,
      },
      ctx
    );

    return snapshot;
  };

  if (sources === CURATED_DISCOVER_SOURCES) {
    inFlightRefresh = run().finally(() => {
      inFlightRefresh = null;
    });
    return inFlightRefresh;
  }
  return run();
}

async function loadCatalogSnapshot(
  env: DiscoverEnv,
  ctx?: ExecutionContext,
  forceRefresh: boolean = false
): Promise<{ snapshot: DiscoverCatalogSnapshot; cacheStatus: "HIT" | "STALE" | "MISS" }> {
  const now = Date.now();

  if (!forceRefresh && inMemoryCatalog) {
    const age = now - inMemoryCatalog.loadedAt;
    if (age < CATALOG_TTL_MS && inMemoryCatalog.snapshot.items.length > 0) {
      return { snapshot: inMemoryCatalog.snapshot, cacheStatus: "HIT" };
    }
    if (inMemoryCatalog.snapshot.items.length > 0) {
      ctx?.waitUntil(refreshDiscoverCatalog(env, ctx).catch(() => {}));
      return { snapshot: inMemoryCatalog.snapshot, cacheStatus: "STALE" };
    }
  }

  if (!forceRefresh && env.CONTENT_BUCKET) {
    try {
      const obj = await env.CONTENT_BUCKET.get(CATALOG_R2_KEY);
      if (obj) {
        const parsed = (await obj.json()) as DiscoverCatalogSnapshot;
        if (parsed && Array.isArray(parsed.items) && parsed.items.length > 0) {
          const generatedMs = Date.parse(parsed.generated_at) || 0;
          inMemoryCatalog = { snapshot: parsed, loadedAt: generatedMs || now };
          const isFresh = now - generatedMs < CATALOG_TTL_MS;
          if (!isFresh) {
            ctx?.waitUntil(refreshDiscoverCatalog(env, ctx).catch(() => {}));
          }
          return { snapshot: parsed, cacheStatus: isFresh ? "HIT" : "STALE" };
        }
      }
    } catch {
      // Fall through to live hydration
    }
  }

  const fresh = await refreshDiscoverCatalog(env, ctx);
  return { snapshot: fresh, cacheStatus: "MISS" };
}

function sanitizeUserId(raw: string | null | undefined): string {
  const cleaned = (raw || "").trim();
  if (!cleaned) return "";
  return cleaned.replace(/[^a-zA-Z0-9._-]/g, "_").slice(0, 80);
}

function signalProfileKey(userId: string): string {
  return `discover/signals/${userId}.json`;
}

async function loadUserSignalProfile(
  env: DiscoverEnv,
  userId: string
): Promise<UserSignalProfile | null> {
  if (!userId || !env.CONTENT_BUCKET) return null;
  try {
    const obj = await env.CONTENT_BUCKET.get(signalProfileKey(userId));
    if (!obj) return null;
    return (await obj.json()) as UserSignalProfile;
  } catch {
    return null;
  }
}

export function applySignalToProfile(
  existing: UserSignalProfile | null,
  userId: string,
  record: UserSignalRecord
): UserSignalProfile {
  const profile: UserSignalProfile = existing
    ? {
        ...existing,
        saved_urls: [...(existing.saved_urls || [])],
        dismissed_urls: [...(existing.dismissed_urls || [])],
        topic_weights: { ...(existing.topic_weights || {}) },
        source_weights: { ...(existing.source_weights || {}) },
        recent_signals: [...(existing.recent_signals || [])],
      }
    : {
        user_id: userId,
        updated_at: record.recorded_at,
        saved_urls: [],
        dismissed_urls: [],
        topic_weights: {},
        source_weights: {},
        recent_signals: [],
      };

  profile.updated_at = record.recorded_at;
  profile.recent_signals = [record, ...profile.recent_signals].slice(0, 100);

  const deltaBySignal: Record<DiscoverSignalType, number> = {
    open: 0.4,
    save: 1.2,
    thumbs_up: 1.5,
    thumbs_down: -1.4,
    dismiss: -1.0,
  };
  const delta = deltaBySignal[record.signal] ?? 0;

  if (record.signal === "save" && !profile.saved_urls.includes(record.item_url)) {
    profile.saved_urls = [record.item_url, ...profile.saved_urls].slice(0, 200);
  }
  if (
    (record.signal === "dismiss" || record.signal === "thumbs_down") &&
    !profile.dismissed_urls.includes(record.item_url)
  ) {
    profile.dismissed_urls = [record.item_url, ...profile.dismissed_urls].slice(0, 200);
  }

  for (const rawTopic of record.topics || []) {
    const topic = rawTopic.trim().toLowerCase();
    if (!topic) continue;
    const prev = profile.topic_weights[topic] ?? 0;
    profile.topic_weights[topic] = Math.max(-5, Math.min(8, Number((prev + delta).toFixed(2))));
  }
  if (record.source_domain) {
    const dom = record.source_domain.trim().toLowerCase();
    const prev = profile.source_weights[dom] ?? 0;
    profile.source_weights[dom] = Math.max(-4, Math.min(6, Number((prev + delta * 0.6).toFixed(2))));
  }

  return profile;
}

export function applyPublisherDiversityCap<T extends { source_domain: string }>(
  ranked: T[],
  limit: number,
  maxPerPublisher: number = PUBLISHER_DIVERSITY_CAP
): T[] {
  const counts = new Map<string, number>();
  const selected: T[] = [];
  for (const item of ranked) {
    if (selected.length >= limit) break;
    const domain = item.source_domain.toLowerCase();
    const count = counts.get(domain) ?? 0;
    if (count >= maxPerPublisher) continue;
    counts.set(domain, count + 1);
    selected.push(item);
  }
  return selected;
}

function scoreArticleHybrid(
  item: DiscoverCatalogArticle,
  nowMs: number,
  preferredTopics: Set<string>,
  profile: UserSignalProfile | null,
  halfLifeDays: number = 10
): number {
  const pubMs = Date.parse(item.published_at) || nowMs;
  const ageDays = Math.max(0, (nowMs - pubMs) / (1000 * 60 * 60 * 24));
  const freshness = Math.exp(-ageDays / halfLifeDays);

  let topicBoost = 0;
  for (const topic of item.topics) {
    if (preferredTopics.has(topic)) {
      topicBoost += 0.35;
    }
    if (profile?.topic_weights[topic]) {
      topicBoost += profile.topic_weights[topic] * 0.12;
    }
  }
  topicBoost = Math.max(-0.5, Math.min(1.0, topicBoost));

  const sourceAffinity = profile?.source_weights[item.source_domain.toLowerCase()]
    ? Math.max(-0.4, Math.min(0.4, profile.source_weights[item.source_domain.toLowerCase()] * 0.1))
    : 0;

  const mediaBonus = item.cover_image_url ? 0.08 : 0;
  const rawScore = item.quality_weight * 0.45 + freshness * 0.35 + topicBoost * 0.25 + sourceAffinity + mediaBonus;
  return Number(Math.max(0.01, rawScore).toFixed(4));
}

async function tryGoogleRankingApiRerank(
  env: DiscoverEnv,
  query: string,
  candidates: DiscoverCatalogArticle[]
): Promise<{ ordered: DiscoverCatalogArticle[]; usedGoogleRanking: boolean }> {
  const projectId = (env.GOOGLE_DISCOVERY_ENGINE_PROJECT_ID || "").trim();
  const accessToken = (env.GOOGLE_DISCOVERY_ENGINE_ACCESS_TOKEN || "").trim();
  const apiKey = (env.GOOGLE_RANKING_API_KEY || "").trim();
  if (!projectId || (!accessToken && !apiKey) || candidates.length === 0) {
    return { ordered: candidates, usedGoogleRanking: false };
  }

  const slice = candidates.slice(0, 30);
  const endpoint =
    `https://discoveryengine.googleapis.com/v1/projects/${encodeURIComponent(projectId)}` +
    `/locations/global/rankingConfigs/default_ranking_config:rank` +
    (apiKey && !accessToken ? `?key=${encodeURIComponent(apiKey)}` : "");

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), GOOGLE_RANKING_TIMEOUT_MS);
  try {
    const headers: Record<string, string> = { "Content-Type": "application/json" };
    if (accessToken) {
      headers.Authorization = `Bearer ${accessToken}`;
    }
    const resp = await fetch(endpoint, {
      method: "POST",
      signal: controller.signal,
      headers,
      body: JSON.stringify({
        model: "semantic-ranker-default@latest",
        query,
        topN: slice.length,
        records: slice.map((item) => ({
          id: item.id,
          title: item.title,
          content: `${item.summary} Topics: ${item.topics.join(", ")}. Source: ${item.source_name}.`,
        })),
      }),
    });
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      return { ordered: candidates, usedGoogleRanking: false };
    }
    const data = (await resp.json()) as {
      records?: Array<{ id?: string; score?: number }>;
    };
    if (!Array.isArray(data.records) || data.records.length === 0) {
      return { ordered: candidates, usedGoogleRanking: false };
    }
    const byId = new Map(slice.map((item) => [item.id, item]));
    const reranked: DiscoverCatalogArticle[] = [];
    const seen = new Set<string>();
    for (const rec of data.records) {
      if (!rec.id || seen.has(rec.id)) continue;
      const item = byId.get(rec.id);
      if (item) {
        seen.add(rec.id);
        reranked.push(item);
      }
    }
    for (const item of candidates) {
      if (!seen.has(item.id)) reranked.push(item);
    }
    return { ordered: reranked, usedGoogleRanking: true };
  } catch {
    return { ordered: candidates, usedGoogleRanking: false };
  } finally {
    clearTimeout(timer);
  }
}

function toDiscoverCard(
  item: DiscoverCatalogArticle,
  score: number,
  reasonType: string,
  reasonLabel: string,
  savedSet: Set<string>
): DiscoverCard {
  return {
    id: item.id,
    article_id: item.id,
    catalog_item_id: item.id,
    canonical_url: item.canonical_url,
    url: item.canonical_url,
    title: item.title,
    summary: item.summary,
    authors: [{ name: item.author_name, slug: item.author_slug }],
    author_name: item.author_name,
    source_name: item.source_name,
    source_domain: item.source_domain,
    cover_image_url: item.cover_image_url,
    detected_language: item.detected_language,
    topics: item.topics,
    reading_time_minutes: item.reading_time_minutes,
    published_at: item.published_at,
    score,
    reason: {
      reason_type: reasonType,
      label: reasonLabel,
      is_external_signal: false,
    },
    is_saved: savedSet.has(item.canonical_url),
  };
}

const VIDEO_ONLY_URL_RE =
  /(?:^https?:\/\/(?:www\.|m\.)?(?:youtube\.com\/(?:watch|shorts|live)|youtu\.be\/|vimeo\.com\/\d+|player\.vimeo\.com\/video\/))|(?:\/videos?\/[^/?#]+)/i;

export function isVideoOnlyUrl(url: string): boolean {
  if (!url) return false;
  return VIDEO_ONLY_URL_RE.test(url.trim());
}

export function buildSectionItems(
  section: DiscoverSectionSlug,
  catalogItems: DiscoverCatalogArticle[],
  options: {
    nowMs: number;
    preferredTopics: Set<string>;
    profile: UserSignalProfile | null;
    excludeUrls?: Set<string>;
  }
): Array<{ item: DiscoverCatalogArticle; score: number; reasonType: string; reasonLabel: string }> {
  const dismissed = new Set(options.profile?.dismissed_urls || []);
  const eligible = catalogItems.filter(
    (item) => !dismissed.has(item.canonical_url) && !(options.excludeUrls?.has(item.canonical_url) ?? false)
  );

  let filtered: DiscoverCatalogArticle[] = eligible;
  let halfLifeDays = 10;
  let reasonType = "editorial_pick";
  let reasonLabel = "Editorial pick";

  switch (section) {
    case "top_picks":
      halfLifeDays = 14;
      reasonType = "editorial_pick";
      reasonLabel = "Top editorial pick";
      break;
    case "for_you":
      halfLifeDays = 12;
      reasonType = options.preferredTopics.size > 0 || options.profile ? "topic_match" : "editorial_pick";
      reasonLabel =
        options.preferredTopics.size > 0
          ? `Matches ${Array.from(options.preferredTopics).slice(0, 2).join(" & ")}`
          : "Curated for your reading list";
      break;
    case "deep_reads": {
      const textEligible = eligible.filter((i) => !isVideoOnlyUrl(i.canonical_url));
      const pool = textEligible.length > 0 ? textEligible : eligible;
      const longForm = pool.filter((i) => i.reading_time_minutes >= 10);
      filtered = longForm.length >= 4 ? longForm : pool;
      halfLifeDays = 30;
      reasonType = "timeless_classic";
      reasonLabel = "Deep long-form essay";
      break;
    }
    case "five_min_reads": {
      const textEligible = eligible.filter((i) => !isVideoOnlyUrl(i.canonical_url));
      const pool = textEligible.length > 0 ? textEligible : eligible;
      const shortForm = pool.filter((i) => i.reading_time_minutes <= 6);
      filtered =
        shortForm.length >= 4
          ? shortForm
          : [...pool].sort((a, b) => a.reading_time_minutes - b.reading_time_minutes);
      halfLifeDays = 7;
      reasonType = "editorial_pick";
      reasonLabel = "Quick 5-min read";
      break;
    }
    case "rising":
      halfLifeDays = 3;
      reasonType = "external_trending";
      reasonLabel = "Freshly published";
      break;
    case "topics": {
      if (options.preferredTopics.size > 0) {
        const matched = eligible.filter((i) => i.topics.some((t) => options.preferredTopics.has(t)));
        filtered = matched.length >= 4 ? matched : eligible;
      }
      halfLifeDays = 14;
      reasonType = "topic_match";
      reasonLabel = "Topic spotlight";
      break;
    }
  }

  return filtered
    .map((item) => {
      let score = scoreArticleHybrid(item, options.nowMs, options.preferredTopics, options.profile, halfLifeDays);
      if (section === "deep_reads" && item.reading_time_minutes >= 10) {
        score += 0.15;
      } else if (section === "five_min_reads" && item.reading_time_minutes <= 6) {
        score += 0.15;
      } else if (section === "rising") {
        const ageHours = Math.max(0, (options.nowMs - (Date.parse(item.published_at) || options.nowMs)) / 3_600_000);
        score += Math.exp(-ageHours / 48) * 0.35;
      }
      const label =
        section === "topics" && item.topics[0]
          ? `In ${item.topics[0].toUpperCase()}`
          : reasonLabel;
      return {
        item,
        score: Number(score.toFixed(4)),
        reasonType,
        reasonLabel: label,
      };
    })
    .sort((a, b) => b.score - a.score);
}

const SHORT_SIGNAL_TOKENS = new Set([
  "ai",
  "ml",
  "os",
  "ui",
  "ux",
  "db",
  "vr",
  "ar",
  "uk",
  "us",
  "eu",
  "ev",
]);

export function tokenizeForSimilarity(text: string): Set<string> {
  const tokens = text
    .toLowerCase()
    .replace(/[^a-z0-9\u4e00-\u9fff]+/g, " ")
    .split(/\s+/)
    .filter((tok) => (tok.length >= 3 || SHORT_SIGNAL_TOKENS.has(tok)) && !STOPWORDS.has(tok));
  return new Set(tokens);
}

export function rankRelatedArticles(
  catalogItems: DiscoverCatalogArticle[],
  query: { url?: string; title?: string; topics?: string[]; limit?: number }
): DiscoverCard[] {
  const limit = Math.min(Math.max(query.limit ?? 6, 1), 20);
  const queryCanonical = query.url ? canonicalizeUrl(query.url) : null;
  const queryTokens = tokenizeForSimilarity(`${query.title || ""} ${(query.topics || []).join(" ")}`);
  const queryTopics = new Set((query.topics || []).map((t) => t.toLowerCase().trim()).filter(Boolean));

  // If the queried URL is in our catalog, enrich query tokens & topics from it
  if (queryCanonical) {
    const anchor = catalogItems.find((i) => i.canonical_url === queryCanonical);
    if (anchor) {
      for (const tok of tokenizeForSimilarity(`${anchor.title} ${anchor.summary}`)) {
        queryTokens.add(tok);
      }
      for (const t of anchor.topics) {
        queryTopics.add(t);
      }
    }
  }

  // Infer topics from title keywords if no explicit topics passed
  if (queryTopics.size === 0) {
    for (const tok of queryTokens) {
      const mapped = TOPIC_SYNONYMS[tok];
      if (mapped) queryTopics.add(mapped);
    }
  }

  const nowMs = Date.now();
  const scored = catalogItems
    .filter((item) => !queryCanonical || item.canonical_url !== queryCanonical)
    .map((item) => {
      const itemTokens = tokenizeForSimilarity(`${item.title} ${item.summary} ${item.topics.join(" ")}`);
      let overlap = 0;
      for (const tok of queryTokens) {
        if (itemTokens.has(tok)) overlap += 1;
      }
      const unionSize = Math.max(1, queryTokens.size + itemTokens.size - overlap);
      const lexicalScore = queryTokens.size > 0 ? overlap / Math.sqrt(unionSize) : 0;

      let topicOverlap = 0;
      for (const t of item.topics) {
        if (queryTopics.has(t)) topicOverlap += 1;
      }
      const topicScore = queryTopics.size > 0 ? topicOverlap / Math.max(1, queryTopics.size) : 0;

      const pubMs = Date.parse(item.published_at) || nowMs;
      const ageDays = Math.max(0, (nowMs - pubMs) / (1000 * 60 * 60 * 24));
      const freshness = Math.exp(-ageDays / 30);

      const totalScore = Number(
        (lexicalScore * 0.55 + topicScore * 0.3 + item.quality_weight * 0.1 + freshness * 0.05).toFixed(4)
      );
      const matchedTopic = item.topics.find((t) => queryTopics.has(t));
      const reasonLabel =
        overlap > 0
          ? "Similar themes & concepts"
          : matchedTopic
            ? `Related in ${matchedTopic}`
            : "Recommended next read";

      return { item, score: totalScore, reasonLabel };
    })
    .sort((a, b) => b.score - a.score);

  const diversified = applyPublisherDiversityCap(
    scored.map((s) => ({ ...s, source_domain: s.item.source_domain })),
    limit,
    PUBLISHER_DIVERSITY_CAP
  );

  const emptySaved = new Set<string>();
  return diversified.map((entry) =>
    toDiscoverCard(entry.item, entry.score, "because_you_read", entry.reasonLabel, emptySaved)
  );
}

function parseTopicsParam(raw: string | null): Set<string> {
  const out = new Set<string>();
  if (!raw) return out;
  for (const part of raw.split(",")) {
    const clean = part.trim().toLowerCase();
    if (!clean) continue;
    out.add(TOPIC_SYNONYMS[clean] || clean);
  }
  return out;
}

export async function handleDiscoverFeed(
  request: Request,
  env: DiscoverEnv,
  ctx?: ExecutionContext
): Promise<Response> {
  const startedAt = Date.now();
  const url = new URL(request.url);
  const preferredTopics = parseTopicsParam(url.searchParams.get("topics"));
  const userId = sanitizeUserId(url.searchParams.get("user_id"));
  const forceRefresh = url.searchParams.get("refresh") === "1" || url.searchParams.get("refresh") === "true";
  const limitPerSection = Math.min(
    Math.max(Number.parseInt(url.searchParams.get("limit_per_section") || "8", 10) || 8, 4),
    20
  );

  const [{ snapshot, cacheStatus }, profile] = await Promise.all([
    loadCatalogSnapshot(env, ctx, forceRefresh),
    loadUserSignalProfile(env, userId),
  ]);

  const savedSet = new Set(profile?.saved_urls || []);
  const nowMs = Date.now();
  let rankingEngine: RankingEngineName = "hybrid_semantic_freshness";

  // Optional Google Discovery Engine Ranking API pass on the personalized "for_you" candidates
  let googleRerankedForYou: DiscoverCatalogArticle[] | null = null;
  if (snapshot.items.length > 0) {
    const rankingQuery =
      preferredTopics.size > 0
        ? `High-signal long-form articles about ${Array.from(preferredTopics).join(", ")}`
        : "Thoughtful, high-signal long-form essays in technology, science, philosophy, and economics";
    const rerankRes = await tryGoogleRankingApiRerank(env, rankingQuery, snapshot.items.slice(0, 30));
    if (rerankRes.usedGoogleRanking) {
      rankingEngine = "google_ranking_api";
      googleRerankedForYou = rerankRes.ordered;
    }
  }

  const sections: DiscoverSectionPayload[] = [];
  const usedInTopPicks = new Set<string>();

  for (const slug of VALID_DISCOVER_SECTIONS) {
    const meta = SECTION_METADATA[slug];
    const sourcePool =
      slug === "for_you" && googleRerankedForYou ? googleRerankedForYou : snapshot.items;

    const scored = buildSectionItems(slug, sourcePool, {
      nowMs,
      preferredTopics,
      profile,
      excludeUrls: slug === "for_you" || slug === "rising" ? usedInTopPicks : undefined,
    });

    const diversified = applyPublisherDiversityCap(
      scored.map((s) => ({ ...s, source_domain: s.item.source_domain })),
      limitPerSection,
      PUBLISHER_DIVERSITY_CAP
    );

    if (slug === "top_picks") {
      for (const entry of diversified.slice(0, 4)) {
        usedInTopPicks.add(entry.item.canonical_url);
      }
    }

    sections.push({
      section_key: slug,
      slug,
      title: meta.title,
      subtitle: meta.subtitle,
      layout: meta.layout,
      has_more: scored.length > diversified.length,
      cards: diversified.map((entry) =>
        toDiscoverCard(entry.item, entry.score, entry.reasonType, entry.reasonLabel, savedSet)
      ),
    });
  }

  const availableTopics = Array.from(
    new Set(snapshot.items.flatMap((item) => item.topics))
  ).sort();

  const personalizationState =
    preferredTopics.size > 0 || (profile && profile.recent_signals.length > 0)
      ? "personalized"
      : "cold_start_anonymous";

  capturePostHogEvent(
    env,
    "discover_feed_served",
    {
      distinct_id: userId || "discover-anonymous",
      personalization_state: personalizationState,
      ranking_engine: rankingEngine,
      cache_status: cacheStatus,
      topic_count: preferredTopics.size,
      catalog_item_count: snapshot.item_count,
      latency_ms: Date.now() - startedAt,
    },
    ctx
  );

  const cacheControl =
    userId || forceRefresh ? "private, max-age=60" : "public, max-age=300, stale-while-revalidate=1500";

  return Response.json(
    {
      generated_at: new Date().toISOString(),
      catalog_synced_at: snapshot.generated_at,
      personalization_state: personalizationState,
      ranking_engine: rankingEngine,
      cache_status: cacheStatus,
      source_count: snapshot.synced_sources,
      available_topics: availableTopics,
      sections,
    },
    {
      status: 200,
      headers: {
        "Cache-Control": cacheControl,
        "X-Discover-Cache": cacheStatus,
        "X-Discover-Ranking-Engine": rankingEngine,
      },
    }
  );
}

export async function handleDiscoverSectionPage(
  request: Request,
  sectionSlug: string,
  env: DiscoverEnv,
  ctx?: ExecutionContext
): Promise<Response> {
  if (!VALID_DISCOVER_SECTIONS.includes(sectionSlug as DiscoverSectionSlug)) {
    return Response.json(
      { code: "SECTION_NOT_FOUND", message: `Unknown Discover section: ${sectionSlug}` },
      { status: 404 }
    );
  }

  const slug = sectionSlug as DiscoverSectionSlug;
  const url = new URL(request.url);
  const preferredTopics = parseTopicsParam(url.searchParams.get("topics"));
  const userId = sanitizeUserId(url.searchParams.get("user_id"));
  const limit = Math.min(Math.max(Number.parseInt(url.searchParams.get("limit") || "15", 10) || 15, 1), 40);
  const cursorRaw = url.searchParams.get("cursor") || "0";
  const offset = Math.max(0, Number.parseInt(cursorRaw, 10) || 0);

  const [{ snapshot }, profile] = await Promise.all([
    loadCatalogSnapshot(env, ctx, false),
    loadUserSignalProfile(env, userId),
  ]);

  const savedSet = new Set(profile?.saved_urls || []);
  const scored = buildSectionItems(slug, snapshot.items, {
    nowMs: Date.now(),
    preferredTopics,
    profile,
  });

  const diversifiedAll = applyPublisherDiversityCap(
    scored.map((s) => ({ ...s, source_domain: s.item.source_domain })),
    offset + limit + 1,
    slug === "topics" ? 4 : PUBLISHER_DIVERSITY_CAP
  );

  const pageItems = diversifiedAll.slice(offset, offset + limit);
  const hasMore = diversifiedAll.length > offset + limit;
  const meta = SECTION_METADATA[slug];

  return Response.json(
    {
      section_key: slug,
      slug,
      title: meta.title,
      subtitle: meta.subtitle,
      ranking_engine: "hybrid_semantic_freshness" as RankingEngineName,
      total_count: scored.length,
      next_cursor: hasMore ? String(offset + limit) : null,
      cards: pageItems.map((entry) =>
        toDiscoverCard(entry.item, entry.score, entry.reasonType, entry.reasonLabel, savedSet)
      ),
    },
    {
      status: 200,
      headers: {
        "Cache-Control": userId ? "private, max-age=60" : "public, max-age=300",
      },
    }
  );
}

export async function handleDiscoverSignals(
  request: Request,
  env: DiscoverEnv,
  ctx?: ExecutionContext
): Promise<Response> {
  try {
    const body = (await request.json()) as {
      user_id?: string;
      item_url?: string;
      url?: string;
      signal?: string;
      section?: string;
      topics?: string[];
      source_domain?: string;
    };

    const rawSignal = (body.signal || "").trim().toLowerCase();
    if (!VALID_SIGNAL_TYPES.includes(rawSignal as DiscoverSignalType)) {
      return Response.json(
        {
          code: "INVALID_SIGNAL",
          message: `signal must be one of: ${VALID_SIGNAL_TYPES.join(", ")}`,
        },
        { status: 400 }
      );
    }

    const rawUrl = (body.item_url || body.url || "").trim();
    const canonical = canonicalizeUrl(rawUrl);
    if (!canonical) {
      return Response.json(
        { code: "INVALID_URL", message: "item_url (or url) must be a valid http/https URL" },
        { status: 400 }
      );
    }

    const userId = sanitizeUserId(body.user_id) || "anonymous";
    const signal = rawSignal as DiscoverSignalType;
    const recordedAt = new Date().toISOString();

    let sourceDomain = (body.source_domain || "").trim().toLowerCase();
    if (!sourceDomain) {
      try {
        sourceDomain = new URL(canonical).hostname.replace(/^www\./, "");
      } catch {
        sourceDomain = "";
      }
    }

    const record: UserSignalRecord = {
      item_url: canonical,
      signal,
      section: body.section?.trim() || undefined,
      topics: Array.isArray(body.topics) ? body.topics.map((t) => String(t).trim().toLowerCase()).filter(Boolean) : undefined,
      source_domain: sourceDomain || undefined,
      recorded_at: recordedAt,
    };

    if (env.CONTENT_BUCKET && userId !== "anonymous") {
      const existing = await loadUserSignalProfile(env, userId);
      const updated = applySignalToProfile(existing, userId, record);
      await env.CONTENT_BUCKET.put(signalProfileKey(userId), JSON.stringify(updated), {
        httpMetadata: { contentType: "application/json; charset=utf-8" },
      }).catch(() => {});
    }

    capturePostHogEvent(
      env,
      "discover_signal_recorded",
      {
        distinct_id: userId,
        signal,
        item_url: canonical,
        section: record.section || null,
        source_domain: record.source_domain || null,
        topics: record.topics || [],
      },
      ctx
    );

    return Response.json(
      {
        ok: true,
        accepted: true,
        user_id: userId,
        signal,
        item_url: canonical,
        recorded_at: recordedAt,
      },
      { status: 202, headers: { "Cache-Control": "no-store" } }
    );
  } catch (err) {
    return Response.json(
      { code: "INVALID_JSON", message: err instanceof Error ? err.message : String(err) },
      { status: 400 }
    );
  }
}

export async function handleDiscoverRelated(
  request: Request,
  env: DiscoverEnv,
  ctx?: ExecutionContext
): Promise<Response> {
  const url = new URL(request.url);
  const articleUrl = (url.searchParams.get("url") || "").trim();
  const title = (url.searchParams.get("title") || "").trim();
  const topics = Array.from(parseTopicsParam(url.searchParams.get("topics")));
  const limit = Math.min(Math.max(Number.parseInt(url.searchParams.get("limit") || "6", 10) || 6, 1), 20);

  if (!articleUrl && !title && topics.length === 0) {
    return Response.json(
      { code: "INVALID_REQUEST", message: "At least one of url, title, or topics is required" },
      { status: 400 }
    );
  }

  const { snapshot, cacheStatus } = await loadCatalogSnapshot(env, ctx, false);
  const relatedCards = rankRelatedArticles(snapshot.items, {
    url: articleUrl || undefined,
    title: title || undefined,
    topics,
    limit,
  });

  return Response.json(
    {
      query: {
        url: articleUrl || null,
        title: title || null,
        topics,
      },
      ranking_engine: "hybrid_semantic_freshness" as RankingEngineName,
      cache_status: cacheStatus,
      count: relatedCards.length,
      items: relatedCards,
      cards: relatedCards,
    },
    {
      status: 200,
      headers: {
        "Cache-Control": "public, max-age=300",
        "X-Discover-Cache": cacheStatus,
      },
    }
  );
}
