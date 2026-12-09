import { capturePostHogEvent, type PostHogEnv } from "./authors";
import { isBlocklistedDomain } from "./extract";
import {
  classifyDiscoverArticleWithJev,
  isJevConfigured,
  readJevBudgetLedger,
  recordJevUsageBatch,
  rerankCandidatesWithJev,
  resolveJevTransport,
  type JevEnv,
  type JevRouteMode,
  type JevUsage,
} from "./jev";

export interface DiscoverEnv extends PostHogEnv, JevEnv {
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

export type RankingEngineName = "jev_system_one" | "sql_rules_hybrid";

export type DiscoverSourceAdapter =
  | "rss"
  | "hn_api"
  | "apple_podcasts_episodes"
  | "xworkmind_ranking";

export type DiscoverSourceLicenseStatus =
  | "verified_public_feed"
  | "verified_free_api"
  | "verified_commercial"
  | "restricted_pending_license";

export type DiscoverContentKind =
  | "article"
  | "x_article"
  | "x_post"
  | "podcast_episode"
  | "video";

export interface DiscoverSourceDef {
  slug: string;
  name: string;
  domain: string;
  feedUrl: string;
  topics: string[];
  defaultAuthor?: string;
  kind: "publisher" | "author" | "newsletter" | "podcast" | "curator";
  qualityWeight: number;
  typicalReadMinutes: number;
  adapter?: DiscoverSourceAdapter;
  sourceCategory?:
    | "x_articles"
    | "substack"
    | "medium"
    | "cross_media_curated"
    | "traditional_media"
    | "independent_blog"
    | "tech_community"
    | "podcast_episodes";
  licenseStatus?: DiscoverSourceLicenseStatus;
  isActive?: boolean;
  termsUrl?: string;
  blockerNote?: string;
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
  published_at: string | null;
  discovered_at?: string;
  quality_weight: number;
  content_kind?: DiscoverContentKind;
  rights_state?: "metadata_only" | "public_or_licensed_full";
  external_guid?: string | null;
  audio_enclosure_url?: string | null;
  duration_seconds?: number | null;
  external_bookmarks?: number | null;
  jev_assessed?: boolean;
  jev_composite_score?: number | null;
  jev_triage_action?: "pass" | "downrank" | "suppress_from_discover" | "uncertain";
}

export interface DiscoverCatalogSnapshot {
  version: 1;
  generated_at: string;
  daily_run_date?: string;
  cadence_hours?: 24;
  source_count: number;
  synced_sources: number;
  skipped_unlicensed_sources?: string[];
  failed_sources: string[];
  item_count: number;
  xworkmind_item_count?: number;
  podcast_item_count?: number;
  jev_route_mode?: JevRouteMode;
  jev_enriched_count?: number;
  jev_last_error?: string | null;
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
  published_at: string | null;
  content_kind?: DiscoverContentKind;
  audio_enclosure_url?: string | null;
  duration_seconds?: number | null;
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
const SOURCE_STATE_R2_KEY = "discover/source-state/v1.json";
export const DISCOVER_CADENCE_HOURS = 24 as const;
const CATALOG_TTL_MS = DISCOVER_CADENCE_HOURS * 60 * 60 * 1000; // 24 hours (Issue #11)
const FEED_FETCH_TIMEOUT_MS = 6_000;
const MAX_ITEMS_PER_SOURCE = 35;
const MAX_CATALOG_ITEMS = 2_500; // Retain full qualified metadata catalog (never truncate to 20-30)
const PUBLISHER_DIVERSITY_CAP = 2;
const USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app; discover-v2-daily)";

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
    feedUrl: "https://worksinprogress.co/rss.xml",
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
    sourceCategory: "independent_blog",
    licenseStatus: "verified_public_feed",
    isActive: true,
  },
  // --- Discover V2 Free-First Multi-Category Supply (Issue #11, 2026-12-09) ---
  {
    slug: "kagi-small-web",
    name: "Kagi Small Web",
    domain: "kagi.com",
    feedUrl: "https://kagi.com/api/v1/smallweb/feed/",
    topics: ["tech", "culture", "science"],
    kind: "curator",
    qualityWeight: 0.9,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "independent_blog",
    licenseStatus: "verified_public_feed",
    isActive: true,
  },
  {
    slug: "longreads",
    name: "Longreads",
    domain: "longreads.com",
    feedUrl: "https://longreads.com/feed/",
    topics: ["culture", "history", "society"],
    kind: "curator",
    qualityWeight: 0.95,
    typicalReadMinutes: 16,
    adapter: "rss",
    sourceCategory: "cross_media_curated",
    licenseStatus: "verified_public_feed",
    isActive: true,
  },
  {
    slug: "arts-and-letters-daily",
    name: "Arts & Letters Daily",
    domain: "aldaily.com",
    feedUrl: "https://www.aldaily.com/feed/",
    topics: ["philosophy", "culture", "history"],
    kind: "curator",
    qualityWeight: 0.94,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "cross_media_curated",
    licenseStatus: "verified_public_feed",
    isActive: true,
  },
  {
    slug: "techmeme",
    name: "Techmeme",
    domain: "techmeme.com",
    feedUrl: "https://www.techmeme.com/feed.xml",
    topics: ["tech", "ai", "business"],
    kind: "curator",
    qualityWeight: 0.89,
    typicalReadMinutes: 4,
    adapter: "rss",
    sourceCategory: "tech_community",
    licenseStatus: "verified_public_feed",
    isActive: true,
  },
  {
    slug: "lobsters",
    name: "Lobsters",
    domain: "lobste.rs",
    feedUrl: "https://lobste.rs/rss",
    topics: ["engineering", "tech"],
    kind: "curator",
    qualityWeight: 0.91,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "tech_community",
    licenseStatus: "verified_public_feed",
    isActive: true,
  },
  {
    slug: "hacker-news-top",
    name: "Hacker News",
    domain: "news.ycombinator.com",
    feedUrl: "https://hacker-news.firebaseio.com/v0/topstories.json",
    topics: ["tech", "engineering", "ai"],
    kind: "curator",
    qualityWeight: 0.9,
    typicalReadMinutes: 6,
    adapter: "hn_api",
    sourceCategory: "tech_community",
    licenseStatus: "verified_free_api",
    isActive: true,
  },
  {
    slug: "apple-podcasts-top-episodes",
    name: "Apple Podcasts Top Episodes",
    domain: "podcasts.apple.com",
    feedUrl: "https://rss.marketingtools.apple.com/api/v2/us/podcasts/top/25/podcast-episodes.json",
    topics: ["culture", "tech", "science"],
    kind: "podcast",
    qualityWeight: 0.9,
    typicalReadMinutes: 30,
    adapter: "apple_podcasts_episodes",
    sourceCategory: "podcast_episodes",
    licenseStatus: "verified_free_api",
    isActive: true,
  },
  {
    slug: "xworkmind-overseas",
    name: "XWorkMind Overseas Bookmarks",
    domain: "xworkmind.com",
    feedUrl: "https://xworkmind.com/en/rankings/articles?sort=bookmarks&zone=overseas",
    topics: ["ai", "tech", "business"],
    kind: "curator",
    qualityWeight: 0.88,
    typicalReadMinutes: 8,
    adapter: "xworkmind_ranking",
    sourceCategory: "x_articles",
    licenseStatus: "verified_public_feed",
    isActive: true,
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

// In-memory isolate cache for sub-5ms warm reads (plain data only — NEVER store Promises at module scope in CF Workers)
let inMemoryCatalog: { snapshot: DiscoverCatalogSnapshot; loadedAt: number } | null = null;

export function resetDiscoverCacheForTests(): void {
  inMemoryCatalog = null;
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
      lower.includes("/img/pml") ||
      lower.endsWith("pml.png") ||
      lower.endsWith(".ico")
    ) {
      continue;
    }
    // Upgrade plain http:// image URLs to https:// so iOS App Transport Security (ATS) does not block cover art.
    if (candidate.startsWith("http://")) {
      return `https://${candidate.slice("http://".length)}`;
    }
    return candidate;
  }
  return null;
}

const LINK_AGGREGATOR_SLUGS = new Set([
  "techmeme",
  "arts-and-letters-daily",
  "kagi-small-web",
  "lobsters",
  "hacker-news",
]);

function extractTechmemeTargetFromHtml(rawDesc: string): {
  targetUrl: string | null;
  publisherName: string | null;
  cleanSummary: string | null;
} {
  if (!rawDesc) return { targetUrl: null, publisherName: null, cleanSummary: null };
  const decoded = decodeHtmlEntities(rawDesc);

  // 1. Techmeme's canonical headline anchor: <SPAN ...><B><A HREF="https://...">Headline</A></B></SPAN>
  const headlineMatch = /<span\b[^>]*>\s*<b\b[^>]*>\s*<a\b[^>]*\bhref\s*=\s*["']([^"']+)["'][^>]*>/i.exec(decoded);
  let targetUrl: string | null = null;
  if (headlineMatch?.[1]) {
    const candidate = decodeHtmlEntities(headlineMatch[1]).trim();
    if (/^https?:\/\//i.test(candidate) && !/\/\/(?:www\.)?techmeme\.com\b/i.test(candidate)) {
      targetUrl = candidate;
    }
  }

  // 2. Fallback: first external non-techmeme link with a real article path (skip publisher homepage root links)
  if (!targetUrl) {
    const anchorRegex = /<a\b[^>]*\bhref\s*=\s*["']([^"']+)["'][^>]*>/gi;
    let m: RegExpExecArray | null;
    let rootFallback: string | null = null;
    while ((m = anchorRegex.exec(decoded)) !== null) {
      const candidate = decodeHtmlEntities(m[1]).trim();
      if (!/^https?:\/\//i.test(candidate)) continue;
      if (/\/\/(?:www\.)?techmeme\.com\b/i.test(candidate)) continue;
      try {
        const parsed = new URL(candidate);
        if (parsed.pathname && parsed.pathname !== "/" && parsed.pathname.length > 2) {
          targetUrl = candidate;
          break;
        }
        if (!rootFallback) rootFallback = candidate;
      } catch {
        continue;
      }
    }
    if (!targetUrl) targetUrl = rootFallback;
  }

  // 3. Extract clean excerpt after the em-dash separator (omitting the duplicated "Author / Publisher: Headline —" prefix)
  let cleanSummary: string | null = null;
  const plainDesc = stripHtmlTags(rawDesc);
  const dashIdx = plainDesc.indexOf("—");
  if (dashIdx >= 0 && dashIdx < plainDesc.length - 20) {
    const afterDash = plainDesc.slice(dashIdx + 1).trim();
    if (afterDash.length >= 20) {
      cleanSummary = afterDash;
    }
  }

  // 4. Optional publisher name before the first colon in Techmeme's lead line (e.g. "Alexander Martin / The Record:")
  let publisherName: string | null = null;
  const leadMatch = /^([^:]{2,90}):/.exec(plainDesc);
  if (leadMatch?.[1]) {
    const parts = leadMatch[1].split("/").map((p) => p.trim()).filter(Boolean);
    if (parts.length >= 2) {
      publisherName = parts[parts.length - 1];
    } else if (parts.length === 1) {
      publisherName = parts[0];
    }
  }

  return { targetUrl, publisherName, cleanSummary };
}

function parseTechmemeTitleAttribution(rawTitle: string): {
  cleanTitle: string;
  authorName: string | null;
  publisherName: string | null;
} {
  // Techmeme titles end with "(Author/Publisher)" or "(Publisher)"
  const m = /^(.*?)\s*\(([^()]{2,80})\)\s*$/.exec(rawTitle.trim());
  if (!m) return { cleanTitle: rawTitle.trim(), authorName: null, publisherName: null };
  const cleanTitle = m[1].trim();
  const paren = m[2].trim();
  if (cleanTitle.length < 12) {
    return { cleanTitle: rawTitle.trim(), authorName: null, publisherName: null };
  }
  const slashParts = paren.split("/").map((p) => p.trim()).filter(Boolean);
  if (slashParts.length >= 2) {
    return {
      cleanTitle,
      authorName: slashParts[0],
      publisherName: slashParts[slashParts.length - 1],
    };
  }
  return { cleanTitle, authorName: null, publisherName: paren };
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

function parseIsoDate(raw: string): string | null {
  const cleaned = stripHtmlTags(raw);
  if (!cleaned) return null;
  const parsed = new Date(cleaned);
  if (Number.isNaN(parsed.getTime())) return null;
  const year = parsed.getUTCFullYear();
  if (year < 1995 || year > 2100) return null;
  return parsed.toISOString();
}

export function isDiscoverSourcePermitted(source: DiscoverSourceDef): boolean {
  if (source.isActive === false) return false;
  if (source.licenseStatus === "restricted_pending_license") return false;
  return true;
}

export function parseApplePodcastsTopEpisodesJson(
  payload: unknown,
  source: DiscoverSourceDef,
  nowIso: string = new Date().toISOString()
): DiscoverCatalogArticle[] {
  const root = payload as {
    feed?: {
      results?: Array<{
        id?: string;
        name?: string;
        artistName?: string;
        kind?: string;
        url?: string;
        artworkUrl100?: string;
        releaseDate?: string;
        genres?: Array<{ name?: string }>;
      }>;
    };
  };
  const results = Array.isArray(root?.feed?.results) ? root.feed.results : [];
  const items: DiscoverCatalogArticle[] = [];
  const seenKeys = new Set<string>();

  for (const ep of results.slice(0, MAX_ITEMS_PER_SOURCE)) {
    // Strictly episode-level entries only (never confuse Top Shows with Top Episodes)
    if (ep.kind && ep.kind !== "podcast-episodes") continue;
    const title = stripHtmlTags(ep.name || "");
    const canonicalUrl = canonicalizeUrl(ep.url || "");
    if (!title || !canonicalUrl) continue;
    const guid = ep.id ? `apple-episode:${ep.id}` : canonicalUrl;
    if (seenKeys.has(guid)) continue;
    seenKeys.add(guid);

    const authorName = stripHtmlTags(ep.artistName || "") || source.name;
    const genreNames = (ep.genres || []).map((g) => g.name || "").filter(Boolean);
    const topics = normalizeTopics(source.topics, genreNames);
    const artwork = ep.artworkUrl100 ? ep.artworkUrl100.replace("100x100bb", "600x600bb") : null;

    items.push({
      id: stableArticleId(canonicalUrl),
      canonical_url: canonicalUrl,
      title,
      summary: "", // Original episode description fetched only when legally available; never LLM-generated
      author_name: authorName,
      author_slug: slugify(authorName),
      source_slug: source.slug,
      source_name: authorName,
      source_domain: "podcasts.apple.com",
      cover_image_url: artwork,
      detected_language: "en",
      topics,
      reading_time_minutes: source.typicalReadMinutes,
      word_count: 0,
      published_at: parseIsoDate(ep.releaseDate || ""),
      discovered_at: nowIso,
      quality_weight: source.qualityWeight,
      content_kind: "podcast_episode",
      rights_state: "metadata_only",
      external_guid: guid,
      audio_enclosure_url: null,
      duration_seconds: null,
    });
  }
  return items;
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
    let title = stripHtmlTags(rawTitle);
    if (!title || title.length < 4) continue;

    const rawContent = extractTagContent(block, ["content:encoded", "content"]);
    const rawDesc = extractTagContent(block, ["description", "summary"]);

    let rawLink = isAtom ? extractAtomLink(block) : decodeHtmlEntities(extractTagContent(block, ["link"]));
    if (!rawLink) {
      const guid = decodeHtmlEntities(extractTagContent(block, ["guid", "id"]));
      if (guid.startsWith("http://") || guid.startsWith("https://")) {
        rawLink = guid;
      }
    }

    // Aggregator unwrapping: Techmeme RSS `<link>` points to Techmeme's homepage permalink
    // (`techmeme.com/YYMMDD/pN`), NOT the actual article. Unwrap the real destination URL from `<description>`.
    let resolvedSourceName = source.name;
    let techmemeAuthor: string | null = null;
    let techmemeCleanSummary: string | null = null;
    if (source.slug === "techmeme" || /\/\/(?:www\.)?techmeme\.com\/\d{6}\/p\d+/i.test(rawLink)) {
      const unwrapped = extractTechmemeTargetFromHtml(rawDesc);
      if (!unwrapped.targetUrl) {
        // Never emit a Techmeme homepage anchor into Discover if target URL cannot be unwrapped
        continue;
      }
      rawLink = unwrapped.targetUrl;
      techmemeCleanSummary = unwrapped.cleanSummary;
      const attr = parseTechmemeTitleAttribution(title);
      title = attr.cleanTitle;
      techmemeAuthor = attr.authorName;
      resolvedSourceName = attr.publisherName || unwrapped.publisherName || source.name;
    }

    const canonicalUrl = canonicalizeUrl(rawLink);
    if (!canonicalUrl || seenUrls.has(canonicalUrl)) continue;
    seenUrls.add(canonicalUrl);

    const contentText = stripHtmlTags(rawContent);
    const descText = stripHtmlTags(rawDesc);
    const primaryText = contentText.length >= descText.length ? contentText : descText;

    let summary = techmemeCleanSummary || descText || contentText;
    if (summary.length > 260) {
      summary = `${summary.slice(0, 257).replace(/\s+\S*$/, "").trimEnd()}...`;
    }
    // Honest metadata rule (Issue #11 §3B): omit summary when publisher provided none — never fabricate filler or call Gemini.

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
      techmemeAuthor ||
      stripHtmlTags(rawAuthor).replace(/^by\s+/i, "").trim() ||
      (resolvedSourceName !== source.name ? resolvedSourceName : "") ||
      source.defaultAuthor ||
      source.name;

    const rawDate = extractTagContent(block, ["pubDate", "published", "updated", "dc:date"]);
    const publishedAt = parseIsoDate(rawDate);

    const categories = extractAllTagContents(block, "category");
    const catAttrRegex = /<category\b[^>]*\bterm\s*=\s*["']([^"']+)["'][^>]*\/?>/gi;
    let catMatch: RegExpExecArray | null;
    while ((catMatch = catAttrRegex.exec(block)) !== null) {
      if (catMatch[1]) categories.push(decodeHtmlEntities(catMatch[1]));
    }
    const topics = normalizeTopics(source.topics, categories);
    const coverImageUrl = extractImageUrl(block, [rawContent, rawDesc]);

    // For link aggregators (Techmeme, ALDaily, Kagi Small Web, Lobsters), store the REAL article's
    // host as `source_domain` so favicons, diversity caps, and publisher provenance match the actual article.
    let resolvedDomain = source.domain;
    if (LINK_AGGREGATOR_SLUGS.has(source.slug)) {
      try {
        const host = new URL(canonicalUrl).hostname.replace(/^www\./, "").toLowerCase();
        if (host) resolvedDomain = host;
      } catch {
        // Keep fallback source.domain
      }
    }

    results.push({
      id: stableArticleId(canonicalUrl),
      canonical_url: canonicalUrl,
      title,
      summary,
      author_name: authorName,
      author_slug: slugify(authorName),
      source_slug: source.slug,
      source_name: resolvedSourceName,
      source_domain: resolvedDomain,
      cover_image_url: coverImageUrl,
      detected_language: "en",
      topics,
      reading_time_minutes: readingTimeMinutes,
      word_count: wordCount,
      published_at: publishedAt,
      discovered_at: nowIso,
      quality_weight: source.qualityWeight,
      content_kind: "article",
      rights_state: "metadata_only",
    });
  }

  return results;
}

const BROWSER_USER_AGENT =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

/**
 * Parse XWorkMind overseas bookmarks ranking page (Next.js SSR + RSC payload) into up to 100
 * X Article catalog candidates. Uses honest `published_at: null` and empty `summary: ""`.
 * Full text extraction on read uses free FxTwitter (`api.fxtwitter.com`).
 */
export function parseXWorkMindRankingsHtml(
  rawHtml: string,
  source: DiscoverSourceDef,
  nowIso: string = new Date().toISOString(),
  maxItems: number = 100
): DiscoverCatalogArticle[] {
  if (!rawHtml || rawHtml.length < 200) return [];
  const unescaped = rawHtml.replace(/\\"/g, '"');

  const pairs: Array<{ handle: string; statusId: string }> = [];
  const seenStatusIds = new Set<string>();
  const urlRe = /https:\/\/x\.com\/([A-Za-z0-9_]{1,40})\/status\/(\d{10,25})/g;
  let m: RegExpExecArray | null;
  while ((m = urlRe.exec(unescaped)) !== null) {
    const handle = m[1];
    const statusId = m[2];
    if (seenStatusIds.has(statusId)) continue;
    seenStatusIds.add(statusId);
    pairs.push({ handle, statusId });
    if (pairs.length >= maxItems) break;
  }
  if (pairs.length === 0) return [];

  const titleById = new Map<string, string>();
  // Pass 1: SSR HTML cards (top 12)
  const htmlTitleRe =
    /<a[^>]*title="([^"]{3,300})"[^>]*href="\/en\/rankings\/articles\/[^/]+\/(\d{10,25})"/g;
  while ((m = htmlTitleRe.exec(rawHtml)) !== null) {
    const title = decodeHtmlEntities(m[1]).trim();
    const sid = m[2];
    if (!titleById.has(sid) && !/^(View summary|Open this|Rank )/i.test(title)) {
      titleById.set(sid, title);
    }
  }
  // Pass 2: Next.js RSC chunks (all 100 entries)
  const rscTitleRe =
    /"href":"\/en\/rankings\/articles\/[^/]+\/(\d{10,25})"[^}]{0,240}?"title":"([^"]{3,300})"/g;
  while ((m = rscTitleRe.exec(unescaped)) !== null) {
    const sid = m[1];
    const title = decodeHtmlEntities(m[2]).replace(/\$\$/g, "$").trim();
    if (!titleById.has(sid) && !/^(View summary|Open this|Rank )/i.test(title)) {
      titleById.set(sid, title);
    }
  }

  const bookmarksById = new Map<string, number>();
  const bmRe = /\/en\/rankings\/articles\/[^/]+\/(\d{10,25})[\s\S]{0,900}?Bookmarks ([0-9,]+)/g;
  while ((m = bmRe.exec(unescaped)) !== null) {
    const sid = m[1];
    if (!bookmarksById.has(sid)) {
      const parsed = Number.parseInt(m[2].replace(/,/g, ""), 10);
      if (Number.isFinite(parsed)) bookmarksById.set(sid, parsed);
    }
  }

  const coverById = new Map<string, string>();
  const coverRe =
    /\/en\/rankings\/articles\/[^/]+\/(\d{10,25})[\s\S]{0,800}?(https:\/\/pbs\.twimg\.com\/media\/[^"&\\\s]+)/g;
  while ((m = coverRe.exec(unescaped)) !== null) {
    const sid = m[1];
    if (!coverById.has(sid)) {
      coverById.set(sid, m[2]);
    }
  }

  const results: DiscoverCatalogArticle[] = [];
  for (const { handle, statusId } of pairs) {
    const canonicalUrl = `https://x.com/${handle}/status/${statusId}`;
    const title = titleById.get(statusId) || `X Article by @${handle}`;
    const bookmarks = bookmarksById.get(statusId) ?? null;
    const coverImageUrl = coverById.get(statusId) ?? null;

    results.push({
      id: stableArticleId(canonicalUrl),
      canonical_url: canonicalUrl,
      title,
      summary: "",
      author_name: `@${handle}`,
      author_slug: slugify(handle),
      source_slug: source.slug,
      source_name: source.name,
      source_domain: "x.com",
      cover_image_url: coverImageUrl,
      detected_language: "en",
      topics: [...source.topics],
      reading_time_minutes: source.typicalReadMinutes,
      word_count: source.typicalReadMinutes * 225,
      published_at: null,
      discovered_at: nowIso,
      quality_weight: source.qualityWeight,
      content_kind: "x_article",
      rights_state: "metadata_only",
      external_guid: `x:${statusId}`,
      external_bookmarks: bookmarks,
    });
  }
  return results;
}

interface SourceConditionalState {
  etag?: string;
  lastModified?: string;
  lastRunDate?: string;
}

function dailyRunMarkerKey(runDateUtc: string): string {
  return `discover/daily-run/v1/${runDateUtc}.json`;
}

export async function isDailyDiscoverRunDue(
  env: DiscoverEnv,
  runDateUtc: string = new Date().toISOString().slice(0, 10)
): Promise<boolean> {
  if (!env.CONTENT_BUCKET) return true;
  try {
    const existing = await env.CONTENT_BUCKET.get(dailyRunMarkerKey(runDateUtc));
    return existing === null;
  } catch {
    return true;
  }
}

async function fetchHackerNewsTopSource(
  source: DiscoverSourceDef,
  nowIso: string
): Promise<{ source: DiscoverSourceDef; items: DiscoverCatalogArticle[]; ok: boolean }> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), FEED_FETCH_TIMEOUT_MS);
  try {
    const resp = await fetch(source.feedUrl, {
      method: "GET",
      signal: controller.signal,
      headers: { "User-Agent": USER_AGENT, Accept: "application/json" },
    });
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      return { source, items: [], ok: false };
    }
    const ids = (await resp.json()) as number[];
    if (!Array.isArray(ids) || ids.length === 0) return { source, items: [], ok: false };
    const topIds = ids.slice(0, 20);
    const stories = await Promise.all(
      topIds.map(async (id) => {
        try {
          const itemResp = await fetch(
            `https://hacker-news.firebaseio.com/v0/item/${id}.json`,
            { signal: AbortSignal.timeout(3_500), headers: { "User-Agent": USER_AGENT } }
          );
          if (!itemResp.ok) return null;
          return (await itemResp.json()) as {
            id?: number;
            title?: string;
            url?: string;
            by?: string;
            score?: number;
            time?: number;
          };
        } catch {
          return null;
        }
      })
    );
    const items: DiscoverCatalogArticle[] = [];
    for (const st of stories) {
      if (!st?.url || !st.title) continue;
      const canonical = canonicalizeUrl(st.url);
      if (!canonical) continue;
      let domain = source.domain;
      try {
        domain = new URL(canonical).hostname.replace(/^www\./, "").toLowerCase();
      } catch {
        // fallback to source domain
      }
      items.push({
        id: stableArticleId(canonical),
        canonical_url: canonical,
        title: stripHtmlTags(st.title),
        summary: "",
        author_name: st.by || "Hacker News",
        author_slug: slugify(st.by || "hacker-news"),
        source_slug: source.slug,
        source_name: source.name,
        source_domain: domain,
        cover_image_url: null,
        detected_language: "en",
        topics: [...source.topics],
        reading_time_minutes: source.typicalReadMinutes,
        word_count: source.typicalReadMinutes * 225,
        published_at:
          typeof st.time === "number" ? new Date(st.time * 1000).toISOString() : null,
        discovered_at: nowIso,
        quality_weight: source.qualityWeight,
        content_kind: "article",
        rights_state: "metadata_only",
        external_guid: st.id ? `hn:${st.id}` : null,
      });
    }
    return { source, items, ok: items.length > 0 };
  } catch {
    return { source, items: [], ok: false };
  } finally {
    clearTimeout(timer);
  }
}

async function fetchSingleFeed(
  source: DiscoverSourceDef,
  nowIso: string,
  prevState?: SourceConditionalState
): Promise<{
  source: DiscoverSourceDef;
  items: DiscoverCatalogArticle[];
  ok: boolean;
  notModified?: boolean;
  etag?: string;
  lastModified?: string;
}> {
  if (!isDiscoverSourcePermitted(source)) {
    return { source, items: [], ok: false };
  }
  if (source.adapter === "hn_api") {
    return fetchHackerNewsTopSource(source, nowIso);
  }

  const controller = new AbortController();
  const timeoutMs =
    source.adapter === "xworkmind_ranking" ? 10_000 : FEED_FETCH_TIMEOUT_MS;
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const headers: Record<string, string> = {
      "User-Agent": source.adapter === "xworkmind_ranking" ? BROWSER_USER_AGENT : USER_AGENT,
      Accept:
        source.adapter === "apple_podcasts_episodes"
          ? "application/json"
          : source.adapter === "xworkmind_ranking"
            ? "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
            : "application/rss+xml, application/atom+xml, application/xml, text/xml;q=0.9, */*;q=0.5",
    };
    if (prevState?.etag && source.adapter !== "xworkmind_ranking") {
      headers["If-None-Match"] = prevState.etag;
    }
    if (prevState?.lastModified && source.adapter !== "xworkmind_ranking") {
      headers["If-Modified-Since"] = prevState.lastModified;
    }

    const resp = await fetch(source.feedUrl, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers,
    });
    if (resp.status === 304) {
      await resp.body?.cancel().catch(() => {});
      return {
        source,
        items: [],
        ok: true,
        notModified: true,
        etag: resp.headers.get("etag") || prevState?.etag,
        lastModified: resp.headers.get("last-modified") || prevState?.lastModified,
      };
    }
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      return { source, items: [], ok: false };
    }
    const etag = resp.headers.get("etag") || undefined;
    const lastModified = resp.headers.get("last-modified") || undefined;

    if (source.adapter === "apple_podcasts_episodes") {
      const json = await resp.json();
      const items = parseApplePodcastsTopEpisodesJson(json, source, nowIso);
      return { source, items, ok: items.length > 0, etag, lastModified };
    }

    if (source.adapter === "xworkmind_ranking") {
      const html = await resp.text();
      const items = parseXWorkMindRankingsHtml(html, source, nowIso, 100);
      return { source, items, ok: items.length > 0, etag, lastModified };
    }

    const xml = await resp.text();
    const items = parseRssOrAtomFeed(xml, source, nowIso);
    return { source, items, ok: items.length > 0, etag, lastModified };
  } catch {
    return { source, items: [], ok: false };
  } finally {
    clearTimeout(timer);
  }
}

export async function refreshDiscoverCatalog(
  env: DiscoverEnv,
  ctx?: ExecutionContext,
  sources: readonly DiscoverSourceDef[] = CURATED_DISCOVER_SOURCES,
  options?: { dailyRunDate?: string; force?: boolean }
): Promise<DiscoverCatalogSnapshot> {
  const startedAt = Date.now();
    const nowIso = new Date().toISOString();
    const runDateUtc = options?.dailyRunDate || nowIso.slice(0, 10);

    // Load prior valid catalog & source conditional headers (ETag/Last-Modified) so 304/failures
    // retain previous valid metadata instead of dropping items or escalating to paid providers.
    let priorItems: DiscoverCatalogArticle[] = [];
    let sourceStates: Record<string, SourceConditionalState> = {};
    if (env.CONTENT_BUCKET) {
      try {
        const prevObj = await env.CONTENT_BUCKET.get(CATALOG_R2_KEY);
        if (prevObj) {
          const prevSnap = (await prevObj.json()) as DiscoverCatalogSnapshot;
          if (Array.isArray(prevSnap?.items)) {
            priorItems = prevSnap.items;
          }
        }
      } catch {
        // Ignore prior catalog read error
      }
      try {
        const stObj = await env.CONTENT_BUCKET.get(SOURCE_STATE_R2_KEY);
        if (stObj) {
          sourceStates = (await stObj.json()) as Record<string, SourceConditionalState>;
        }
      } catch {
        sourceStates = {};
      }
    }

    const permittedSources: DiscoverSourceDef[] = [];
    const skippedUnlicensedSources: string[] = [];
    for (const src of sources) {
      if (isDiscoverSourcePermitted(src)) {
        permittedSources.push(src);
      } else {
        skippedUnlicensedSources.push(src.slug);
      }
    }

    const settled = await Promise.all(
      permittedSources.map((src) => fetchSingleFeed(src, nowIso, sourceStates[src.slug]))
    );

    const byUrl = new Map<string, DiscoverCatalogArticle>();
    // Seed with prior legitimate items from sources that returned 304 or failed transiently
    const refreshedSourceSlugs = new Set<string>();
    for (const res of settled) {
      if (res.ok && !res.notModified && res.items.length > 0) {
        refreshedSourceSlugs.add(res.source.slug);
      }
    }
    const priorByUrl = new Map<string, DiscoverCatalogArticle>();
    for (const oldItem of priorItems) {
      priorByUrl.set(oldItem.canonical_url, oldItem);
      if (!refreshedSourceSlugs.has(oldItem.source_slug)) {
        byUrl.set(oldItem.canonical_url, oldItem);
      }
    }

    let syncedSources = 0;
    const failedSources: string[] = [];
    const nextSourceStates: Record<string, SourceConditionalState> = { ...sourceStates };

    for (const res of settled) {
      if (res.ok) {
        syncedSources += 1;
        nextSourceStates[res.source.slug] = {
          etag: res.etag ?? nextSourceStates[res.source.slug]?.etag,
          lastModified: res.lastModified ?? nextSourceStates[res.source.slug]?.lastModified,
          lastRunDate: runDateUtc,
        };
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
        // Preserve previously persisted Jev assessment so existing URLs are NEVER re-scored
        const priorAssessed = priorByUrl.get(item.canonical_url);
        const mergedItem: DiscoverCatalogArticle = priorAssessed?.jev_assessed
          ? {
              ...item,
              topics: priorAssessed.topics.length > 0 ? priorAssessed.topics : item.topics,
              jev_assessed: true,
              jev_composite_score: priorAssessed.jev_composite_score,
              jev_triage_action: priorAssessed.jev_triage_action,
            }
          : item;
        const existing = byUrl.get(item.canonical_url);
        if (!existing || mergedItem.quality_weight > existing.quality_weight) {
          byUrl.set(item.canonical_url, mergedItem);
        }
      }
    }

    const sortTimestamp = (item: DiscoverCatalogArticle): number =>
      Date.parse(item.published_at || item.discovered_at || "") || 0;

    const items = Array.from(byUrl.values())
      .sort((a, b) => sortTimestamp(b) - sortTimestamp(a))
      .slice(0, MAX_CATALOG_ITEMS);

    // Bounded TypeSafe Jev Article Intelligence pass via native Cloudflare env.AI binding
    // Enriches up to 24 unassessed items per refresh in parallel batches of 6 (preserving idempotency via `jev_assessed`).
    const jevRouteMode = resolveJevTransport(env).mode;
    let jevEnrichedCount = 0;
    let jevLastError: string | null = null;
    if (isJevConfigured(env) && items.length > 0) {
      // Sample across diverse sources (including XWorkMind, Podcasts, RSS) so enrichment covers the whole catalog
      const unassessedAll = items.filter((it) => !it.jev_assessed);
      const selected: DiscoverCatalogArticle[] = [];
      const perSourcePicked = new Map<string, number>();
      for (const item of unassessedAll) {
        if (selected.length >= 24) break;
        const cnt = perSourcePicked.get(item.source_slug) ?? 0;
        if (cnt >= 3) continue;
        perSourcePicked.set(item.source_slug, cnt + 1);
        selected.push(item);
      }
      const preloadedLedger = await readJevBudgetLedger(env);
      const batchUsages: JevUsage[] = [];
      for (let i = 0; i < selected.length; i += 6) {
        const batch = selected.slice(i, i + 6);
        const decisions = await Promise.all(
          batch.map((item) =>
            classifyDiscoverArticleWithJev(
              env,
              {
                title: item.title,
                summary: item.summary,
                source_name: item.source_name,
                source_domain: item.source_domain,
                content_kind: item.content_kind,
              },
              { preloadedLedger, skipBudgetWrite: true }
            )
          )
        );
        let fatalErr = false;
        for (let j = 0; j < batch.length; j += 1) {
          const item = batch[j];
          const decision = decisions[j];
          if (!decision.ok) {
            jevLastError = `http_${decision.httpStatus ?? 0}:${decision.errorDetail || "unavailable"}`;
            fatalErr = true;
            continue;
          }
          jevEnrichedCount += 1;
          batchUsages.push({
            input_tokens: decision.inputTokens,
            output_tokens: decision.outputTokens,
          });
          preloadedLedger.estimated_cost_usd = Number(
            (preloadedLedger.estimated_cost_usd + decision.estimatedCostUsd).toFixed(8)
          );
          item.jev_assessed = true;
          item.jev_composite_score = decision.compositeScore ?? null;
          item.jev_triage_action = decision.triageAction;
          if (decision.primaryTopic) {
            const mergedTopics = [
              decision.primaryTopic,
              ...decision.secondaryTopics,
              ...item.topics,
            ];
            item.topics = Array.from(new Set(mergedTopics)).slice(0, 5);
          }
        }
        if (fatalErr) break;
      }
      if (batchUsages.length > 0) {
        await recordJevUsageBatch(env, batchUsages);
      }
    }

    const xworkmindItemCount = items.filter((it) => it.source_slug === "xworkmind-overseas").length;
    const podcastItemCount = items.filter((it) => it.content_kind === "podcast_episode").length;

    const snapshot: DiscoverCatalogSnapshot = {
      version: 1,
      generated_at: nowIso,
      daily_run_date: runDateUtc,
      cadence_hours: DISCOVER_CADENCE_HOURS,
      source_count: permittedSources.length,
      synced_sources: syncedSources,
      skipped_unlicensed_sources: skippedUnlicensedSources,
      failed_sources: failedSources,
      item_count: items.length,
      xworkmind_item_count: xworkmindItemCount,
      podcast_item_count: podcastItemCount,
      jev_route_mode: jevRouteMode,
      jev_enriched_count: jevEnrichedCount,
      jev_last_error: jevLastError,
      items,
    };

    if (items.length > 0) {
      inMemoryCatalog = { snapshot, loadedAt: Date.now() };
      if (env.CONTENT_BUCKET) {
        await Promise.all([
          env.CONTENT_BUCKET.put(CATALOG_R2_KEY, JSON.stringify(snapshot), {
            httpMetadata: { contentType: "application/json; charset=utf-8" },
          }).catch(() => {}),
          env.CONTENT_BUCKET.put(SOURCE_STATE_R2_KEY, JSON.stringify(nextSourceStates), {
            httpMetadata: { contentType: "application/json; charset=utf-8" },
          }).catch(() => {}),
          env.CONTENT_BUCKET.put(
            dailyRunMarkerKey(runDateUtc),
            JSON.stringify({
              run_date: runDateUtc,
              completed_at: nowIso,
              synced_sources: syncedSources,
              skipped_unlicensed_sources: skippedUnlicensedSources,
              failed_sources: failedSources,
              item_count: items.length,
              xworkmind_item_count: xworkmindItemCount,
              podcast_item_count: podcastItemCount,
              jev_route_mode: jevRouteMode,
              jev_enriched_count: jevEnrichedCount,
              jev_last_error: jevLastError,
              zero_background_ai: {
                translation_calls: 0,
                summary_calls: 0,
                tts_calls: 0,
                stt_calls: 0,
                embedding_calls: 0,
                google_ranking_calls: 0,
                paid_search_calls: 0,
                paid_x_api_calls: 0,
              },
            }),
            { httpMetadata: { contentType: "application/json; charset=utf-8" } }
          ).catch(() => {}),
        ]);
      }
    }

    capturePostHogEvent(
      env,
      "discover_supply_synced",
      {
        distinct_id: "readerpod-discover-cron",
        daily_run_date: runDateUtc,
        cadence_hours: DISCOVER_CADENCE_HOURS,
        source_count: snapshot.source_count,
        synced_sources: snapshot.synced_sources,
        skipped_unlicensed_count: skippedUnlicensedSources.length,
        failed_count: snapshot.failed_sources.length,
        item_count: snapshot.item_count,
        duration_ms: Date.now() - startedAt,
      },
      ctx
    );

    return snapshot;
}

type CatalogLoadMode = "default" | "pull_refresh" | "force_sync";

async function loadCatalogSnapshot(
  env: DiscoverEnv,
  ctx?: ExecutionContext,
  mode: CatalogLoadMode = "default"
): Promise<{ snapshot: DiscoverCatalogSnapshot; cacheStatus: "HIT" | "STALE" | "MISS" }> {
  const now = Date.now();

  if (mode === "default" && inMemoryCatalog) {
    const age = now - inMemoryCatalog.loadedAt;
    if (age < CATALOG_TTL_MS && inMemoryCatalog.snapshot.items.length > 0) {
      return { snapshot: inMemoryCatalog.snapshot, cacheStatus: "HIT" };
    }
    if (inMemoryCatalog.snapshot.items.length > 0) {
      ctx?.waitUntil(refreshDiscoverCatalog(env, ctx).catch(() => {}));
      return { snapshot: inMemoryCatalog.snapshot, cacheStatus: "STALE" };
    }
  }

  // On user pull-to-refresh (`refresh=1`), bypass isolate memory and reload the latest R2 snapshot
  // (~40ms) instead of blocking an interactive iOS pull-to-refresh on 31 upstream RSS scrapes (~15s).
  // Full synchronous re-scrape is reserved for daily cron or explicit `?refresh=catalog` / `?force_sync=1`.
  if (mode !== "force_sync" && env.CONTENT_BUCKET) {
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

  const fresh = await refreshDiscoverCatalog(env, ctx, CURATED_DISCOVER_SOURCES, {
    force: mode === "force_sync",
  });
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
  const pubMs = Date.parse(item.published_at || item.discovered_at || "") || nowMs;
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
  const effectiveQuality =
    typeof item.jev_composite_score === "number"
      ? item.jev_composite_score * 0.65 + item.quality_weight * 0.35
      : item.quality_weight;
  const downrankFactor = item.jev_triage_action === "downrank" ? 0.55 : 1.0;
  const rawScore =
    (effectiveQuality * 0.45 + freshness * 0.35 + topicBoost * 0.25 + sourceAffinity + mediaBonus) *
    downrankFactor;
  return Number(Math.max(0.01, rawScore).toFixed(4));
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
    ...(item.content_kind ? { content_kind: item.content_kind } : {}),
    ...(item.audio_enclosure_url ? { audio_enclosure_url: item.audio_enclosure_url } : {}),
    ...(item.duration_seconds !== undefined ? { duration_seconds: item.duration_seconds } : {}),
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
    (item) =>
      item.jev_triage_action !== "suppress_from_discover" &&
      !dismissed.has(item.canonical_url) &&
      !(options.excludeUrls?.has(item.canonical_url) ?? false)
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
    case "for_you": {
      if (options.preferredTopics.size > 0) {
        const topicMatched = eligible.filter((i) =>
          i.topics.some((t) => options.preferredTopics.has(t))
        );
        if (topicMatched.length >= 4) {
          filtered = topicMatched;
        }
      }
      halfLifeDays = 12;
      reasonType = options.preferredTopics.size > 0 || options.profile ? "topic_match" : "editorial_pick";
      reasonLabel =
        options.preferredTopics.size > 0
          ? `Matches ${Array.from(options.preferredTopics).slice(0, 2).join(" & ")}`
          : "Curated for your reading list";
      break;
    }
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
        const ageHours = Math.max(
          0,
          (options.nowMs - (Date.parse(item.published_at || item.discovered_at || "") || options.nowMs)) /
            3_600_000
        );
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

      const pubMs = Date.parse(item.published_at || item.discovered_at || "") || nowMs;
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

function refreshExplorationBoost(canonicalUrl: string, seed: number): number {
  let h = 2166136261 ^ (seed & 0xffffffff);
  for (let i = 0; i < canonicalUrl.length; i += 1) {
    h ^= canonicalUrl.charCodeAt(i);
    h = Math.imul(h, 16777619);
  }
  return (((h >>> 0) % 1000) / 1000) * 0.45;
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
  const refreshParam = (url.searchParams.get("refresh") || "").trim().toLowerCase();
  const forceCatalogSync =
    refreshParam === "catalog" ||
    url.searchParams.get("force_sync") === "1" ||
    url.searchParams.get("force_sync") === "true";
  const userPullRefresh = refreshParam === "1" || refreshParam === "true";
  const loadMode: CatalogLoadMode = forceCatalogSync
    ? "force_sync"
    : userPullRefresh
      ? "pull_refresh"
      : "default";
  const limitPerSection = Math.min(
    Math.max(Number.parseInt(url.searchParams.get("limit_per_section") || "8", 10) || 8, 4),
    20
  );

  const [{ snapshot, cacheStatus }, profile] = await Promise.all([
    loadCatalogSnapshot(env, ctx, loadMode),
    loadUserSignalProfile(env, userId),
  ]);

  const savedSet = new Set(profile?.saved_urls || []);
  const nowMs = Date.now();
  const refreshSeed = userPullRefresh ? (nowMs ^ Math.floor(Math.random() * 0x7fffffff)) : null;
  let rankingEngine: RankingEngineName = "sql_rules_hybrid";

  // Discover V2 (2026-12-09): Google Ranking API is permanently REMOVED from Discover.
  // Optional selective personalized rerank via TypeSafe Jev runs ONLY when opted in,
  // budgeted, and user has explicit topics — using the full qualified catalog (never restricted to Top Picks).
  let jevRankOrder: Map<string, number> | null = null;
  if (snapshot.items.length > 0 && preferredTopics.size > 0) {
    const rawForYouPool = buildSectionItems("for_you", snapshot.items, {
      nowMs,
      preferredTopics,
      profile,
    });
    const rerankInputPool =
      refreshSeed !== null
        ? rawForYouPool
            .slice(0, 28)
            .map((entry) => ({
              ...entry,
              score: entry.score + refreshExplorationBoost(entry.item.canonical_url, refreshSeed),
            }))
            .sort((a, b) => b.score - a.score)
            .slice(0, 12)
            .map((entry) => entry.item)
        : rawForYouPool.slice(0, 12).map((entry) => entry.item);
    const rerankRes = await rerankCandidatesWithJev(
      env,
      Array.from(preferredTopics),
      rerankInputPool,
      8,
      ctx
    );
    if (rerankRes.usedJev) {
      rankingEngine = "jev_system_one";
      jevRankOrder = new Map<string, number>();
      rerankRes.ordered.forEach((it, idx) => {
        jevRankOrder!.set(it.canonical_url, idx);
      });
    }
  }

  const sections: DiscoverSectionPayload[] = [];
  const usedInTopPicks = new Set<string>();

  for (const slug of VALID_DISCOVER_SECTIONS) {
    const meta = SECTION_METADATA[slug];
    const scoredRaw = buildSectionItems(slug, snapshot.items, {
      nowMs,
      preferredTopics,
      profile,
      excludeUrls: slug === "for_you" || slug === "rising" ? usedInTopPicks : undefined,
    });
    const scoredWithExploration =
      refreshSeed !== null
        ? scoredRaw
            .map((entry, idx) => {
              // Apply gentle bounded exploration only within the top qualified pool so pull-to-refresh
              // surfaces fresh high-quality picks without ever promoting low-quality tail items.
              const boost =
                idx < 32
                  ? refreshExplorationBoost(entry.item.canonical_url, refreshSeed + slug.length * 31)
                  : 0;
              return { ...entry, score: Number((entry.score + boost).toFixed(4)) };
            })
            .sort((a, b) => b.score - a.score)
        : scoredRaw;
    const scored =
      slug === "for_you" && jevRankOrder
        ? scoredWithExploration
            .map((entry) => {
              const rankIdx = jevRankOrder!.get(entry.item.canonical_url);
              const jevBoost =
                rankIdx !== undefined ? Math.max(0.1, 1.2 - rankIdx * 0.12) : 0;
              return { ...entry, score: Number((entry.score + jevBoost).toFixed(4)) };
            })
            .sort((a, b) => b.score - a.score)
        : scoredWithExploration;

    const domainCap = slug === "top_picks" ? 1 : PUBLISHER_DIVERSITY_CAP;
    const diversified = applyPublisherDiversityCap(
      scored.map((s) => ({ ...s, source_domain: s.item.source_domain })),
      limitPerSection,
      domainCap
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
    userPullRefresh || forceCatalogSync
      ? "no-store"
      : userId
        ? "private, max-age=60"
        : "public, max-age=300, stale-while-revalidate=1500";

  return Response.json(
    {
      generated_at: new Date().toISOString(),
      catalog_synced_at: snapshot.generated_at,
      personalization_state: personalizationState,
      ranking_engine: rankingEngine,
      cache_status: cacheStatus,
      source_count: snapshot.synced_sources,
      item_count: snapshot.item_count,
      xworkmind_item_count: snapshot.xworkmind_item_count ?? 0,
      podcast_item_count: snapshot.podcast_item_count ?? 0,
      jev_route_mode: snapshot.jev_route_mode ?? "unconfigured",
      jev_enriched_count: snapshot.jev_enriched_count ?? 0,
      ...(snapshot.jev_last_error ? { jev_last_error: snapshot.jev_last_error } : {}),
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
    loadCatalogSnapshot(env, ctx, "default"),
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
      ranking_engine: "sql_rules_hybrid" as RankingEngineName,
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

  const { snapshot, cacheStatus } = await loadCatalogSnapshot(env, ctx, "default");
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
      ranking_engine: "sql_rules_hybrid" as RankingEngineName,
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
