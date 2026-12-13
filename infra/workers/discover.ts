import { PUBLICATION_INDEXES, INDEX_AUDIT, readPublicationLinks, isIndexedDomain } from "./publication-index";
import { capturePostHogEvent, type PostHogEnv } from "./authors";
import {
  computeCompositeAuthorId,
  enqueueAuthorEnrichJob,
  lookupAuthorRegistryBatch,
  normalizeAuthorKeySlug,
  normalizeRegistryDomain,
  resolvePublicAvatarUrl,
} from "./author-registry";
import {
  enqueuePublisherBrandEnrichJob,
  isPublisherBrandEnrichmentConfigured,
  lookupPublisherBrandBatch,
  needsPublisherBrandEnrichment,
  normalizePublisherDomain,
  resolvePublisherBrandSummaryForCard,
} from "./publisher-brand";
import { PUBLISHER_FEEDS, PUBLISHER_FEED_AUDIT, acceptPublisherEntry, isFeedOnlyPublisher } from "./publisher-feeds";
import { parseCanonicalFeed, readFeedText, type CanonicalFeedDocument } from "./feed-parser";
import { publisherHost, rssOnly, rssOnlyItem, rssOnlyOrigins, substackChannel } from "./rss-only";
import {
  BROWSER_USER_AGENT,
  decodeHtmlEntities,
  isLowResOrRejectedCoverUrl,
  normalizeCoverImageUrl,
  parseUrlDimensionHints,
} from "./discover-media";
export {
  BROWSER_USER_AGENT,
  decodeHtmlEntities,
  isLowResOrRejectedCoverUrl,
  normalizeCoverImageUrl,
  parseImageDimensionsFromBytes,
  parseUrlDimensionHints,
  probeCoverImageDimensions,
} from "./discover-media";
import { readingFilter, reviewedArticle, publishedReading, isRecentPublication, firstPartyArticle, isAcceptedReading, type ReadingFilter } from "./public-reading";
import { isKnownPaywalledDomain, isBlocklistedDomain } from "./extract";
import {
  DISCOVER_CATALOG_R2_KEY,
  prepareDiscoverMetadataTasks,
  type DiscoverMetadataEnrichmentState,
} from "./discover-metadata";
import {
  discoverCatalogRunPayload,
  enqueueDiscoverCatalogPgSync,
  isDiscoverCatalogPgSyncConfigured,
  prepareDiscoverCatalogPgSyncOutbox,
  fetchDiscoverCatalogSourceStates,
  fetchDiscoverCatalogSourceDirectory,
  type DiscoverCatalogSourceDirectoryEntry,
} from "./discover-catalog-sync";
import {
  DISCOVER_CONTRACT,
  assertDiscoverCandidateBudget,
  assertDiscoverProviderAllowed,
} from "./cost-budget-guard";
import {
  DEFAULT_JEV_ARTICLE_BATCH_SIZE,
  DEFAULT_JEV_BATCH_CONCURRENCY,
  JEV_ARTICLE_INTEL_VERSION,
  JEV_DISCOVER_TOPIC_CRITERIA,
  matchesCatalogJevEvidence,
  classifyDiscoverArticleBatchWithJev,
  estimateJevCostUsd,
  isJevConfigured,
  readJevBudgetLedger,
  recordJevUsageBatch,
  rerankCandidatesWithJev,
  resolveJevTransport,
  type JevAnswer,
  type JevContentFormat,
  type JevEnv,
  type JevRouteMode,
  type JevTriageAction,
} from "./jev";

export interface DiscoverEnv extends PostHogEnv, JevEnv {
  DISCOVER_PUBLIC_READING?: string;
  DISCOVER_AUTOMATIC_READING?: string;
  DISCOVER_DAILY_AUTHOR_RSS?: string;
  CONTENT_BUCKET?: R2Bucket;
  IMPORT_QUEUE?: Queue<unknown>;
  DJANGO_BACKEND?: DurableObjectNamespace<unknown>;
  BACKEND_ORIGIN?: string;
  WORKER_SHARED_SECRET?: string;
  INTERNAL_WORKER_SECRET?: string;
  PUBLIC_API_ORIGIN?: string;
  PUBLISHER_BRAND_FIRECRAWL_ENABLED?: string;
  CF_AIG_FIRECRAWL_PROVIDER?: string;
  FIRECRAWL_API_KEY?: string;
  EXTRACTION_DOMAIN_BLOCKLIST?: string;
  EXTRACTION_BLOCKLIST_EXTRA?: string;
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
  | "dismiss"
  | "undo_not_interested";

export type RankingEngineName = "jev_system_one" | "sql_rules_hybrid";

export type DiscoverSourceAdapter =
  | "rss"
  | "publication_index"
  | "hn_api"
  | "hn_algolia"
  | "apple_podcasts_episodes"
  | "xworkmind_ranking";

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
  isActive?: boolean;
  isLinkAggregator?: boolean;
  dailyCandidateBudget?: number;
  validationProvenance?: string;
  termsUrl?: string;
  blockerNote?: string;
}

export interface DiscoverCatalogArticle {
  id: string;
  canonical_url: string;
  feed_trailing_slash?: boolean;
  title: string;
  summary: string;
  author_name: string;
  author_slug: string;
  author_id?: string | null;
  author_avatar_url?: string | null;
  source_slug: string;
  source_name: string;
  source_domain: string;
  publisher_site_name?: string | null;
  publisher_brand_color?: string | null;
  publisher_dark_surface_color?: string | null;
  publisher_logo_url?: string | null;
  publisher_logo_dark_url?: string | null;
  publisher_logo_svg_url?: string | null;
  publisher_icon_url?: string | null;
  cover_image_url: string | null;
  cover_image_width?: number | null;
  cover_image_height?: number | null;
  cover_image_aspect_ratio?: number | null;
  cover_image_probed?: boolean;
  metadata_enrichment_state?: DiscoverMetadataEnrichmentState;
  metadata_enriched_at?: string;
  metadata_completed_at?: string;
  metadata_next_retry_at?: string | null;
  metadata_failure_reason?: string | null;
  detected_language: string;
  topics: string[];
  reading_time_minutes: number;
  word_count: number;
  published_at: string | null;
  // Observation/curation timestamp supplied by the discovery channel. This is evidence timing,
  // never a substitute for the original publisher publication date.
  curation_at?: string | null;
  discovered_at?: string;
  acquisition_lane?: "daily" | "recent" | "priority" | "archive";
  catalog_source_id?: string;
  carried_from?: string;
  quality_weight: number;
  content_kind?: DiscoverContentKind;
  rights_state?: "metadata_only" | "public_or_licensed_full";
  external_guid?: string | null;
  audio_enclosure_url?: string | null;
  duration_seconds?: number | null;
  external_bookmarks?: number | null;
  jev_assessed?: boolean;
  jev_intel_version?: string;
  jev_content_format?: JevContentFormat;
  jev_standalone_prob?: number | null;
  jev_timeliness_type?: "breaking_news" | "timely_discussion" | "evergreen_deep" | null;
  jev_assessed_at?: string | null;
  jev_composite_score?: number | null;
  jev_triage_action?: JevTriageAction;
  jev_evidence_level?: "metadata_only" | "excerpt" | null;
  jev_evidence_hash?: string | null;
  jev_answers?: Record<string, JevAnswer> | null;
  jev_primary_topic?: string | null;
  jev_secondary_topics?: string[] | null;
  jev_input_tokens?: number | null;
  jev_output_tokens?: number | null;
  jev_estimated_cost_usd?: number | null;
  jev_request_correlation_id?: string | null;
  jev_model_id?: string | null;
}

export interface DiscoverCatalogSnapshot {
  version: 1;
  automated?: boolean;
  collection_only?: boolean;
  generated_at: string;
  run_completed_at?: string;
  daily_run_date?: string;
  cadence_hours?: 24;
  source_count: number;
  synced_sources: number;
  skipped_inactive_sources?: string[];
  failed_sources: string[];
  source_failures?: Record<string, string>;
  item_count: number;
  daily_candidate_count?: number;
  daily_candidate_within_target_band?: boolean;
  xworkmind_item_count?: number;
  podcast_item_count?: number;
  jev_route_mode?: JevRouteMode;
  jev_enriched_count?: number;
  jev_total_assessed_count?: number;
  jev_batch_request_count?: number;
  jev_input_tokens?: number;
  jev_output_tokens?: number;
  jev_estimated_cost_usd?: number;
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
  authors: Array<{
    name: string;
    slug: string;
    author_id?: string | null;
    avatar_url?: string | null;
  }>;
  author_name: string;
  primary_author_id?: string | null;
  author_avatar_url?: string | null;
  source_name: string;
  source_domain: string;
  publisher_site_name?: string | null;
  publisher_brand_color?: string | null;
  publisher_dark_surface_color?: string | null;
  publisher_logo_url?: string | null;
  publisher_logo_dark_url?: string | null;
  publisher_logo_svg_url?: string | null;
  publisher_icon_url?: string | null;
  cover_image_url: string | null;
  cover_image_width?: number | null;
  cover_image_height?: number | null;
  cover_image_aspect_ratio?: number | null;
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

const CATALOG_R2_KEY = DISCOVER_CATALOG_R2_KEY;
const SOURCE_STATE_R2_KEY = "discover/source-state/v1.json";
export const DISCOVER_CADENCE_HOURS = 24 as const;
const CATALOG_TTL_MS = DISCOVER_CADENCE_HOURS * 60 * 60 * 1000; // 24 hours (Issue #11)
const FEED_FETCH_TIMEOUT_MS = 6_000;
const FEED_FETCH_DOMAIN_CONCURRENCY = 8;
const MAX_ITEMS_PER_SOURCE = 35;

function resolveDiscoverSourceItemBudget(source: DiscoverSourceDef): number {
  if (source.adapter === "xworkmind_ranking") {
    return Math.max(1, Math.min(100, source.dailyCandidateBudget ?? 100));
  }
  return Math.max(1, Math.min(MAX_ITEMS_PER_SOURCE, source.dailyCandidateBudget ?? MAX_ITEMS_PER_SOURCE));
}

function requiredDiscoverSourceFloor(source: DiscoverSourceDef): number {
  // ADR-0011 treats the free XWorkMind overseas ranking as a 100-item supply contract rather
  // than an ordinary feed ceiling, so global fairness may only redistribute the remaining 600.
  return source.adapter === "xworkmind_ranking" ? resolveDiscoverSourceItemBudget(source) : 1;
}

/**
 * Deterministically scale per-source ceilings into the Issue #11 global raw-candidate ceiling.
 * Largest remainder allocation preserves the configured relative source weights without letting
 * feed ordering or duplicate collapse decide which publishers get starved.
 */
export function allocateDiscoverSourceCandidateBudgets(
  sources: readonly DiscoverSourceDef[],
  totalBudget: number = DISCOVER_CONTRACT.dailyCandidateMax,
  rotation = 0
): Map<string, number> {
  const requested = sources.map((source) => ({
    slug: source.slug,
    requested: resolveDiscoverSourceItemBudget(source),
    floor: requiredDiscoverSourceFloor(source),
  }));
  const requestedTotal = requested.reduce((sum, entry) => sum + entry.requested, 0);
  const allocations = new Map<string, number>();
  if (requestedTotal <= totalBudget || requestedTotal === 0) {
    for (const entry of requested) allocations.set(entry.slug, entry.requested);
    return allocations;
  }

  const floorTotal = requested.reduce((sum, entry) => sum + entry.floor, 0);
  if (floorTotal >= totalBudget) {
    let remaining = Math.max(0, Math.floor(totalBudget));
    const ordinary = requested.filter(r => r.floor === 1);
    for (const entry of requested.filter(r => r.floor > 1)) {
      const count = Math.min(remaining, entry.floor);
      allocations.set(entry.slug, count);
      remaining -= count;
    }
    for (let i = 0; i < ordinary.length; i++) {
      const next = ordinary[(i + Math.max(0, rotation)) % ordinary.length];
      allocations.set(next.slug, i < remaining ? 1 : 0);
    }
    return allocations;
  }

  const flexibleTotal = requested.reduce((sum, entry) => sum + Math.max(0, entry.requested - entry.floor), 0);
  const flexibleBudget = totalBudget - floorTotal;
  const remainders: Array<{ slug: string; remainder: number; index: number }> = [];
  let assigned = floorTotal;
  requested.forEach((entry, index) => {
    const flexibleRequested = Math.max(0, entry.requested - entry.floor);
    const exact = flexibleTotal > 0 ? (flexibleRequested * flexibleBudget) / flexibleTotal : 0;
    const allocated = entry.floor + Math.floor(exact);
    allocations.set(entry.slug, allocated);
    assigned += Math.floor(exact);
    remainders.push({ slug: entry.slug, remainder: exact - Math.floor(exact), index });
  });

  remainders.sort((a, b) => {
    if (b.remainder !== a.remainder) return b.remainder - a.remainder;
    return a.index - b.index;
  });
  for (const entry of remainders) {
    if (assigned >= totalBudget) break;
    allocations.set(entry.slug, (allocations.get(entry.slug) ?? 0) + 1);
    assigned += 1;
  }
  return allocations;
}
const MAX_CATALOG_ITEMS = 2_500; // Retain full qualified metadata catalog (never truncate to 20-30)
const PUBLISHER_DIVERSITY_CAP = 2;
export const DISCOVER_READER_USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app; discover-v2-daily)";

const REDIRECT_STATUSES = new Set([301, 302, 303, 307, 308]);

/**
 * Follow redirects without allowing an HTTPS source to downgrade through a plaintext hop.
 * Fetch's automatic redirect mode hides intermediate URLs, so a secure feed redirected through
 * HTTP must be rejected rather than parsed as publisher evidence.
 */
export async function fetchWithoutCleartextRedirects(
  url: string,
  init: RequestInit = {},
  maxRedirects = 5
): Promise<Response> {
  return (await fetchFeedResponse(url, init, maxRedirects)).response;
}

async function fetchFeedResponse(url: string, init: RequestInit, maxRedirects = 5) {
  let currentUrl = url;
  for (let redirectCount = 0; redirectCount <= maxRedirects; redirectCount += 1) {
    const response = await fetch(currentUrl, { ...init, redirect: "manual" });
    if (!REDIRECT_STATUSES.has(response.status)) return { response, finalUrl: currentUrl };
    const location = response.headers.get("location");
    if (!location) return { response, finalUrl: currentUrl };
    await response.body?.cancel().catch(() => {});
    const nextUrl = new URL(location, currentUrl);
    if (nextUrl.protocol !== "https:") {
      throw new Error("cleartext_redirect_blocked");
    }
    currentUrl = nextUrl.toString();
  }
  throw new Error("too_many_redirects");
}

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

const sourceDirectory: readonly DiscoverSourceDef[] = [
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
    feedUrl: "https://psyche.co/feed.rss",
    topics: ["psychology", "philosophy", "culture"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 7,
  },
  {
    slug: "quanta-magazine",
    name: "Quanta Magazine",
    domain: "quantamagazine.org",
    feedUrl: "https://www.quantamagazine.org/feed/",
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
    slug: "nytimes-homepage",
    name: "The New York Times",
    domain: "nytimes.com",
    feedUrl: "https://rss.nytimes.com/services/xml/rss/nyt/HomePage.xml",
    topics: ["news", "culture", "society"],
    kind: "publisher",
    qualityWeight: 0.95,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 20,
  },
  {
    slug: "bbc-news-top",
    name: "BBC News",
    domain: "bbc.com",
    feedUrl: "https://feeds.bbci.co.uk/news/rss.xml",
    topics: ["news", "society", "science"],
    kind: "publisher",
    qualityWeight: 0.93,
    typicalReadMinutes: 6,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 20,
  },
  {
    slug: "npr-top-news",
    name: "NPR",
    domain: "npr.org",
    feedUrl: "https://feeds.npr.org/1001/rss.xml",
    topics: ["news", "culture", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 6,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 15,
  },
  {
    slug: "new-yorker-everything",
    name: "The New Yorker",
    domain: "newyorker.com",
    feedUrl: "https://www.newyorker.com/feed/everything",
    topics: ["culture", "society", "politics"],
    kind: "publisher",
    qualityWeight: 0.96,
    typicalReadMinutes: 14,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 20,
  },
  {
    slug: "the-atlantic-all",
    name: "The Atlantic",
    domain: "theatlantic.com",
    feedUrl: "https://www.theatlantic.com/feed/all/",
    topics: ["culture", "society", "politics"],
    kind: "publisher",
    qualityWeight: 0.95,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 20,
  },
  {
    slug: "medium-topic-technology",
    name: "Medium — Technology",
    domain: "medium.com",
    feedUrl: "https://medium.com/feed/tag/technology",
    topics: ["tech", "ai", "engineering"],
    kind: "curator",
    qualityWeight: 0.86,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "medium",
    isActive: true,
    isLinkAggregator: true,
    dailyCandidateBudget: 20,
  },
  {
    slug: "medium-topic-science",
    name: "Medium — Science",
    domain: "medium.com",
    feedUrl: "https://medium.com/feed/tag/science",
    topics: ["science", "ai", "health"],
    kind: "curator",
    qualityWeight: 0.85,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "medium",
    isActive: true,
    isLinkAggregator: true,
    dailyCandidateBudget: 15,
  },
  {
    slug: "medium-topic-culture",
    name: "Medium — Culture",
    domain: "medium.com",
    feedUrl: "https://medium.com/feed/tag/culture",
    topics: ["culture", "society", "psychology"],
    kind: "curator",
    qualityWeight: 0.84,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "medium",
    isActive: true,
    isLinkAggregator: true,
    dailyCandidateBudget: 15,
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
    feedUrl: "https://feeds.feedburner.com/PaulGrahamEssays",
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
    slug: "slate-star-codex",
    name: "Slate Star Codex",
    domain: "slatestarcodex.com",
    feedUrl: "https://slatestarcodex.com/feed/",
    topics: ["philosophy", "psychology", "science"],
    defaultAuthor: "Scott Alexander",
    kind: "author",
    qualityWeight: 0.95,
    typicalReadMinutes: 18,
    sourceCategory: "independent_blog",
  },
  {
    slug: "wait-but-why",
    name: "Wait But Why",
    domain: "waitbutwhy.com",
    feedUrl: "https://waitbutwhy.com/feed",
    topics: ["society", "science", "philosophy"],
    defaultAuthor: "Tim Urban",
    kind: "author",
    qualityWeight: 0.97,
    typicalReadMinutes: 25,
    sourceCategory: "independent_blog",
  },
  {
    slug: "after-babel",
    name: "After Babel",
    domain: "afterbabel.com",
    feedUrl: "https://www.afterbabel.com/feed",
    topics: ["psychology", "culture", "tech"],
    kind: "newsletter",
    qualityWeight: 0.88,
    typicalReadMinutes: 12,
    sourceCategory: "substack",
  },
  {
    slug: "the-substack-post",
    name: "The Substack Post",
    domain: "post.substack.com",
    feedUrl: "https://post.substack.com/feed",
    topics: ["culture", "classic-longform"],
    kind: "curator",
    qualityWeight: 0.86,
    typicalReadMinutes: 9,
    sourceCategory: "substack",
  },
  {
    slug: "lesswrong",
    name: "LessWrong",
    domain: "lesswrong.com",
    feedUrl: "https://www.lesswrong.com/feed.xml",
    topics: ["philosophy", "ai", "science"],
    kind: "publisher",
    qualityWeight: 0.9,
    typicalReadMinutes: 15,
    sourceCategory: "independent_blog",
  },
  {
    slug: "rootsofprogress",
    name: "The Roots of Progress",
    domain: "rootsofprogress.org",
    feedUrl: "https://rootsofprogress.org/feed.xml",
    topics: ["history", "technology", "economics"],
    kind: "publisher",
    qualityWeight: 0.94,
    typicalReadMinutes: 18,
    sourceCategory: "independent_blog",
  },
  {
    slug: "wired",
    name: "WIRED",
    domain: "wired.com",
    feedUrl: "https://www.wired.com/feed/rss",
    topics: ["technology", "science", "culture"],
    kind: "publisher",
    qualityWeight: 0.88,
    typicalReadMinutes: 10,
    sourceCategory: "traditional_media",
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
    isActive: false,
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
    isActive: true,
    isLinkAggregator: true,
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
    isActive: true,
    isLinkAggregator: true,
    dailyCandidateBudget: 25,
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
    isActive: true,
    isLinkAggregator: true,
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
    isActive: true,
    isLinkAggregator: true,
  },
  {
    slug: "mediagazer",
    name: "Mediagazer",
    domain: "mediagazer.com",
    feedUrl: "https://www.mediagazer.com/feed.xml",
    topics: ["media", "culture", "business"],
    kind: "curator",
    qualityWeight: 0.88,
    typicalReadMinutes: 5,
    adapter: "rss",
    sourceCategory: "cross_media_curated",
    isActive: true,
    isLinkAggregator: true,
    dailyCandidateBudget: 25,
  },
  {
    slug: "sunday-long-read",
    name: "The Sunday Long Read",
    domain: "sundaylongread.com",
    feedUrl: "https://sundaylongread.com/feed/",
    topics: ["culture", "society", "history"],
    kind: "curator",
    qualityWeight: 0.9,
    typicalReadMinutes: 15,
    adapter: "rss",
    sourceCategory: "cross_media_curated",
    isActive: true,
    dailyCandidateBudget: 15,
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
    isActive: true,
    isLinkAggregator: true,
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
    isActive: true,
    isLinkAggregator: true,
  },
  {
    slug: "hacker-news-algolia-evergreen",
    name: "Hacker News Historical Best",
    domain: "news.ycombinator.com",
    feedUrl: "https://hn.algolia.com/api/v1/search?tags=story&hitsPerPage=25&numericFilters=points%3E500",
    topics: ["tech", "engineering", "classic-longform"],
    kind: "curator",
    qualityWeight: 0.88,
    typicalReadMinutes: 8,
    adapter: "hn_algolia",
    sourceCategory: "tech_community",
    isActive: true,
    isLinkAggregator: true,
    dailyCandidateBudget: 25,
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
    isActive: true,
    dailyCandidateBudget: 100,
  },

  // Additional broad Supply Matrix entries selected and adapted from the FeedsBar Signal 500 OPML
  // (CC BY 4.0, https://feeds.bar/signal-500/). Every activated endpoint below returned a public
  // unauthenticated feed with parseable article entries in the 2026-12-10 live validation run.
  {
    slug: "vitalik-buterin-s-blog",
    name: "Vitalik Buterin's Blog",
    domain: "vitalik.eth.limo",
    feedUrl: "https://vitalik.eth.limo/feed.xml",
    topics: ["business", "economics", "tech"],
    defaultAuthor: "Vitalik Buterin",
    kind: "author",
    qualityWeight: 0.88,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "lenny-s-newsletter",
    name: "Lenny's Newsletter",
    domain: "lennysnewsletter.com",
    feedUrl: "https://www.lennysnewsletter.com/feed",
    topics: ["business", "economics", "tech"],
    defaultAuthor: "Lenny Rachitsky",
    kind: "newsletter",
    qualityWeight: 0.88,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "web3-is-going-great",
    name: "Web3 is Going Great (Molly White)",
    domain: "web3isgoinggreat.com",
    feedUrl: "https://www.web3isgoinggreat.com/feed/",
    topics: ["business", "economics", "tech"],
    defaultAuthor: "Molly White",
    kind: "author",
    qualityWeight: 0.88,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "financial-times",
    name: "Financial Times",
    domain: "ft.com",
    feedUrl: "https://www.ft.com/rss/home",
    topics: ["business", "economics", "tech"],
    kind: "publisher",
    qualityWeight: 0.88,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "feld-thoughts",
    name: "Feld Thoughts",
    domain: "feld.com",
    feedUrl: "https://feld.com/feed/",
    topics: ["business", "economics", "tech"],
    defaultAuthor: "Brad Feld",
    kind: "author",
    qualityWeight: 0.88,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "jstor-daily",
    name: "JSTOR Daily",
    domain: "daily.jstor.org",
    feedUrl: "https://daily.jstor.org/feed/",
    topics: ["culture", "arts", "media"],
    kind: "publisher",
    qualityWeight: 0.89,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-quietus",
    name: "The Quietus",
    domain: "thequietus.com",
    feedUrl: "https://thequietus.com/feed",
    topics: ["culture", "arts", "media"],
    kind: "publisher",
    qualityWeight: 0.89,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "london-review-of-books",
    name: "London Review of Books",
    domain: "lrb.co.uk",
    feedUrl: "https://www.lrb.co.uk/feeds/rss",
    topics: ["culture", "arts", "media"],
    kind: "publisher",
    qualityWeight: 0.89,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-paris-review",
    name: "The Paris Review",
    domain: "theparisreview.org",
    feedUrl: "https://www.theparisreview.org/blog/feed/",
    topics: ["culture", "arts", "media"],
    kind: "publisher",
    qualityWeight: 0.89,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "3-am-magazine",
    name: "3:AM Magazine",
    domain: "3ammagazine.com",
    feedUrl: "https://www.3ammagazine.com/3am/feed/",
    topics: ["culture", "arts", "media"],
    kind: "publisher",
    qualityWeight: 0.89,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: false,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "angry-metal-guy",
    name: "Angry Metal Guy",
    domain: "angrymetalguy.com",
    feedUrl: "https://www.angrymetalguy.com/feed/",
    topics: ["culture", "arts", "media"],
    kind: "publisher",
    qualityWeight: 0.89,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "bandcamp-daily",
    name: "Bandcamp Daily",
    domain: "daily.bandcamp.com",
    feedUrl: "https://daily.bandcamp.com/feed",
    topics: ["culture", "arts", "media"],
    kind: "publisher",
    qualityWeight: 0.89,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "aquarium-drunkard",
    name: "Aquarium Drunkard",
    domain: "aquariumdrunkard.com",
    feedUrl: "https://aquariumdrunkard.com/feed/",
    topics: ["culture", "arts", "media"],
    kind: "publisher",
    qualityWeight: 0.89,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "colossal",
    name: "Colossal",
    domain: "thisiscolossal.com",
    feedUrl: "https://www.thisiscolossal.com/feed/",
    topics: ["culture", "arts", "media"],
    kind: "publisher",
    qualityWeight: 0.89,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "mubi-notebook",
    name: "MUBI Notebook",
    domain: "mubi.com",
    feedUrl: "https://mubi.com/notebook/posts.rss",
    topics: ["culture", "arts", "media"],
    kind: "publisher",
    qualityWeight: 0.89,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-new-york-review-of-books",
    name: "The New York Review of Books",
    domain: "nybooks.com",
    feedUrl: "https://feeds.feedburner.com/nybooks",
    topics: ["culture", "arts", "media"],
    kind: "publisher",
    qualityWeight: 0.89,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "two-coats-of-paint",
    name: "Two Coats of Paint",
    domain: "twocoatsofpaint.com",
    feedUrl: "https://twocoatsofpaint.com/feed",
    topics: ["culture", "arts", "media"],
    kind: "publisher",
    qualityWeight: 0.89,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "pluralistic",
    name: "Pluralistic (Cory Doctorow)",
    domain: "pluralistic.net",
    feedUrl: "https://pluralistic.net/feed/",
    topics: ["tech", "ai", "engineering"],
    defaultAuthor: "Cory Doctorow",
    kind: "author",
    qualityWeight: 0.91,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "daring-fireball",
    name: "Daring Fireball",
    domain: "daringfireball.net",
    feedUrl: "https://daringfireball.net/feeds/main",
    topics: ["tech", "ai", "engineering"],
    defaultAuthor: "John Gruber",
    kind: "author",
    qualityWeight: 0.91,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "krebs-on-security",
    name: "Krebs on Security",
    domain: "krebsonsecurity.com",
    feedUrl: "https://krebsonsecurity.com/feed/",
    topics: ["tech", "ai", "engineering"],
    defaultAuthor: "Brian Krebs",
    kind: "author",
    qualityWeight: 0.91,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "schneier-on-security",
    name: "Schneier on Security",
    domain: "schneier.com",
    feedUrl: "https://www.schneier.com/feed/atom/",
    topics: ["tech", "ai", "engineering"],
    defaultAuthor: "Bruce Schneier",
    kind: "author",
    qualityWeight: 0.91,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "eff-deeplinks",
    name: "EFF Deeplinks",
    domain: "eff.org",
    feedUrl: "https://www.eff.org/rss/updates.xml",
    topics: ["tech", "ai", "engineering"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-markup",
    name: "The Markup",
    domain: "themarkup.org",
    feedUrl: "https://themarkup.org/feeds/rss.xml",
    topics: ["tech", "ai", "engineering"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "latent-space",
    name: "Latent Space",
    domain: "latent.space",
    feedUrl: "https://www.latent.space/feed",
    topics: ["tech", "ai", "engineering"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "citizen-lab",
    name: "Citizen Lab",
    domain: "citizenlab.ca",
    feedUrl: "https://citizenlab.ca/feed/",
    topics: ["tech", "ai", "engineering"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "smitten-kitchen",
    name: "Smitten Kitchen",
    domain: "smittenkitchen.com",
    feedUrl: "https://feeds.feedburner.com/smittenkitchen",
    topics: ["culture", "food", "travel"],
    kind: "publisher",
    qualityWeight: 0.84,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "101-cookbooks",
    name: "101 Cookbooks",
    domain: "101cookbooks.com",
    feedUrl: "https://www.101cookbooks.com/feed",
    topics: ["culture", "food", "travel"],
    kind: "publisher",
    qualityWeight: 0.84,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "carbon-brief",
    name: "Carbon Brief",
    domain: "carbonbrief.org",
    feedUrl: "https://www.carbonbrief.org/feed/",
    topics: ["science", "climate", "environment"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "yale-environment-360",
    name: "Yale Environment 360",
    domain: "e360.yale.edu",
    feedUrl: "https://e360.yale.edu/feed.xml",
    topics: ["science", "climate", "environment"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "yale-climate-connections",
    name: "Yale Climate Connections",
    domain: "yaleclimateconnections.org",
    feedUrl: "https://yaleclimateconnections.org/feed/",
    topics: ["science", "climate", "environment"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "nasa-breaking-news",
    name: "NASA Breaking News",
    domain: "nasa.gov",
    feedUrl: "https://www.nasa.gov/rss/dyn/breaking_news.rss",
    topics: ["science", "climate", "environment"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-narwhal",
    name: "The Narwhal",
    domain: "thenarwhal.ca",
    feedUrl: "https://thenarwhal.ca/feed/",
    topics: ["science", "climate", "environment"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "mongabay",
    name: "Mongabay",
    domain: "news.mongabay.com",
    feedUrl: "https://news.mongabay.com/feed/",
    topics: ["science", "climate", "environment"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "undark-magazine",
    name: "Undark Magazine",
    domain: "undark.org",
    feedUrl: "https://undark.org/feed/",
    topics: ["science", "climate", "environment"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "centauri-dreams",
    name: "Centauri Dreams",
    domain: "centauri-dreams.org",
    feedUrl: "https://www.centauri-dreams.org/feed/",
    topics: ["science", "climate", "environment"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "clean-energy-wire",
    name: "Clean Energy Wire",
    domain: "cleanenergywire.org",
    feedUrl: "https://www.cleanenergywire.org/rss.xml",
    topics: ["science", "climate", "environment"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "knowable-magazine",
    name: "Knowable Magazine",
    domain: "knowablemagazine.org",
    feedUrl: "https://knowablemagazine.org/rss",
    topics: ["science", "climate", "environment"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "dialogue-earth",
    name: "Dialogue Earth",
    domain: "dialogue.earth",
    feedUrl: "https://dialogue.earth/en/feed/",
    topics: ["science", "climate", "environment"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "science-magazine",
    name: "Science Magazine",
    domain: "science.org",
    feedUrl: "https://www.science.org/rss/news_current.xml",
    topics: ["science", "climate", "environment"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "universe-today",
    name: "Universe Today",
    domain: "universetoday.com",
    feedUrl: "https://www.universetoday.com/feed/",
    topics: ["science", "climate", "environment"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "grist",
    name: "Grist",
    domain: "grist.org",
    feedUrl: "https://grist.org/feed/",
    topics: ["science", "climate", "environment"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "volts",
    name: "Volts",
    domain: "volts.wtf",
    feedUrl: "https://volts.wtf/feed",
    topics: ["science", "climate", "environment"],
    kind: "publisher",
    qualityWeight: 0.92,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "propublica",
    name: "ProPublica",
    domain: "propublica.org",
    feedUrl: "https://www.propublica.org/feeds/propublica/main",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "bellingcat",
    name: "Bellingcat",
    domain: "bellingcat.com",
    feedUrl: "https://www.bellingcat.com/feed/",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-marshall-project",
    name: "The Marshall Project",
    domain: "themarshallproject.org",
    feedUrl: "https://www.themarshallproject.org/rss/recent.rss",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "rest-of-world",
    name: "Rest of World",
    domain: "restofworld.org",
    feedUrl: "https://restofworld.org/feed/latest/",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "just-security",
    name: "Just Security",
    domain: "justsecurity.org",
    feedUrl: "https://www.justsecurity.org/feed/",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "balkan-insight",
    name: "Balkan Insight",
    domain: "balkaninsight.com",
    feedUrl: "https://balkaninsight.com/feed/",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-conversation",
    name: "The Conversation (Global)",
    domain: "theconversation.com",
    feedUrl: "https://theconversation.com/global/articles.atom",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "ecfr",
    name: "ECFR (European Council on Foreign Relations)",
    domain: "ecfr.eu",
    feedUrl: "https://ecfr.eu/feed/",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-bulwark",
    name: "The Bulwark",
    domain: "thebulwark.com",
    feedUrl: "https://www.thebulwark.com/feed",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "coda-story",
    name: "Coda Story",
    domain: "codastory.com",
    feedUrl: "https://www.codastory.com/feed/",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-intercept",
    name: "The Intercept",
    domain: "theintercept.com",
    feedUrl: "https://theintercept.com/feed/?rss",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-new-humanitarian",
    name: "The New Humanitarian",
    domain: "thenewhumanitarian.org",
    feedUrl: "https://www.thenewhumanitarian.org/rss.xml",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "opendemocracy",
    name: "openDemocracy",
    domain: "opendemocracy.net",
    feedUrl: "https://www.opendemocracy.net/rss/",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "global-voices",
    name: "Global Voices",
    domain: "globalvoices.org",
    feedUrl: "https://globalvoices.org/feed/",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "democracy-now",
    name: "Democracy Now!",
    domain: "democracynow.org",
    feedUrl: "https://www.democracynow.org/democracynow.rss",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "slow-boring",
    name: "Slow Boring",
    domain: "slowboring.com",
    feedUrl: "https://www.slowboring.com/feed",
    topics: ["world", "politics", "society"],
    defaultAuthor: "Matt Yglesias",
    kind: "newsletter",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "aspi-the-strategist",
    name: "ASPI The Strategist",
    domain: "aspistrategist.org.au",
    feedUrl: "https://www.aspistrategist.org.au/feed/",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "responsible-statecraft",
    name: "Responsible Statecraft",
    domain: "responsiblestatecraft.org",
    feedUrl: "https://responsiblestatecraft.org/feed/",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "drop-site-news",
    name: "Drop Site News",
    domain: "dropsitenews.com",
    feedUrl: "https://www.dropsitenews.com/feed",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "foreign-affairs",
    name: "Foreign Affairs",
    domain: "foreignaffairs.com",
    feedUrl: "https://www.foreignaffairs.com/rss.xml",
    topics: ["world", "politics", "society"],
    kind: "publisher",
    qualityWeight: 0.91,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-marginalian",
    name: "The Marginalian",
    domain: "themarginalian.org",
    feedUrl: "https://www.themarginalian.org/feed/",
    topics: ["classic-longform", "culture", "philosophy"],
    defaultAuthor: "Maria Popova",
    kind: "author",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-pudding",
    name: "The Pudding",
    domain: "pudding.cool",
    feedUrl: "https://pudding.cool/rss.xml",
    topics: ["classic-longform", "culture", "philosophy"],
    kind: "publisher",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "public-domain-review",
    name: "Public Domain Review",
    domain: "publicdomainreview.org",
    feedUrl: "https://publicdomainreview.org/rss.xml",
    topics: ["classic-longform", "culture", "philosophy"],
    kind: "publisher",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "experimental-history",
    name: "Experimental History",
    domain: "experimental-history.com",
    feedUrl: "https://www.experimental-history.com/feed",
    topics: ["classic-longform", "culture", "philosophy"],
    defaultAuthor: "Adam Mastroianni",
    kind: "newsletter",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-honest-broker",
    name: "The Honest Broker",
    domain: "honest-broker.com",
    feedUrl: "https://www.honest-broker.com/feed",
    topics: ["classic-longform", "culture", "philosophy"],
    defaultAuthor: "Ted Gioia",
    kind: "newsletter",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "africa-is-a-country",
    name: "Africa Is a Country",
    domain: "africasacountry.com",
    feedUrl: "https://africasacountry.com/feed",
    topics: ["classic-longform", "culture", "philosophy"],
    kind: "publisher",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "guernica",
    name: "Guernica",
    domain: "guernicamag.com",
    feedUrl: "https://www.guernicamag.com/feed/",
    topics: ["classic-longform", "culture", "philosophy"],
    kind: "publisher",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "noahpinion",
    name: "Noahpinion",
    domain: "noahpinion.blog",
    feedUrl: "https://www.noahpinion.blog/feed",
    topics: ["classic-longform", "culture", "philosophy"],
    defaultAuthor: "Noah Smith",
    kind: "author",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-diff",
    name: "The Diff",
    domain: "thediff.co",
    feedUrl: "https://www.thediff.co/archive/rss/",
    topics: ["classic-longform", "culture", "philosophy"],
    defaultAuthor: "Byrne Hobart",
    kind: "newsletter",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "chartbook",
    name: "Chartbook",
    domain: "adamtooze.substack.com",
    feedUrl: "https://adamtooze.substack.com/feed",
    topics: ["classic-longform", "culture", "philosophy"],
    defaultAuthor: "Adam Tooze",
    kind: "author",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-browser",
    name: "The Browser",
    domain: "thebrowser.com",
    feedUrl: "https://thebrowser.com/free/rss/",
    topics: ["classic-longform", "culture", "philosophy"],
    kind: "publisher",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-convivial-society",
    name: "The Convivial Society",
    domain: "theconvivialsociety.substack.com",
    feedUrl: "https://theconvivialsociety.substack.com/feed",
    topics: ["classic-longform", "culture", "philosophy"],
    defaultAuthor: "L. M. Sacasas",
    kind: "newsletter",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-american-scholar",
    name: "The American Scholar",
    domain: "theamericanscholar.org",
    feedUrl: "https://theamericanscholar.org/feed/",
    topics: ["classic-longform", "culture", "philosophy"],
    kind: "publisher",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "vittles",
    name: "Vittles",
    domain: "vittlesmagazine.com",
    feedUrl: "https://www.vittlesmagazine.com/feed",
    topics: ["classic-longform", "culture", "philosophy"],
    kind: "publisher",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "eurozine",
    name: "Eurozine",
    domain: "eurozine.com",
    feedUrl: "https://www.eurozine.com/feed/",
    topics: ["classic-longform", "culture", "philosophy"],
    kind: "publisher",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "mada-masr",
    name: "Mada Masr",
    domain: "madamasr.com",
    feedUrl: "https://www.madamasr.com/en/feed/",
    topics: ["classic-longform", "culture", "philosophy"],
    kind: "publisher",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "sinocism",
    name: "Sinocism",
    domain: "sinocism.com",
    feedUrl: "https://sinocism.com/feed",
    topics: ["classic-longform", "culture", "philosophy"],
    defaultAuthor: "Bill Bishop",
    kind: "newsletter",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "harper-s-magazine",
    name: "Harper's Magazine",
    domain: "harpers.org",
    feedUrl: "https://harpers.org/feed/",
    topics: ["classic-longform", "culture", "philosophy"],
    kind: "publisher",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "palladium-magazine",
    name: "Palladium Magazine",
    domain: "palladiummag.com",
    feedUrl: "https://www.palladiummag.com/feed/",
    topics: ["classic-longform", "culture", "philosophy"],
    kind: "publisher",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-point-magazine",
    name: "The Point Magazine",
    domain: "thepointmag.com",
    feedUrl: "https://thepointmag.com/feed/",
    topics: ["classic-longform", "culture", "philosophy"],
    kind: "publisher",
    qualityWeight: 0.93,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "irrational-exuberance",
    name: "Irrational Exuberance (Will Larson)",
    domain: "lethain.com",
    feedUrl: "https://lethain.com/feeds/",
    topics: ["engineering", "tech", "craft"],
    defaultAuthor: "Will Larson",
    kind: "author",
    qualityWeight: 0.86,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "nikita-prokopov",
    name: "Nikita Prokopov (tonsky)",
    domain: "tonsky.me",
    feedUrl: "https://tonsky.me/atom.xml",
    topics: ["engineering", "tech", "craft"],
    defaultAuthor: "Nikita Prokopov",
    kind: "author",
    qualityWeight: 0.86,
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "independent_blog",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "kff-health-news",
    name: "KFF Health News",
    domain: "kffhealthnews.org",
    feedUrl: "https://kffhealthnews.org/feed/",
    topics: ["health", "science", "society"],
    kind: "publisher",
    qualityWeight: 0.87,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-conversation-2",
    name: "The Conversation (Health)",
    domain: "theconversation.com",
    feedUrl: "https://theconversation.com/global/health/articles.atom",
    topics: ["health", "science", "society"],
    kind: "publisher",
    qualityWeight: 0.87,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "science-based-medicine",
    name: "Science-Based Medicine",
    domain: "sciencebasedmedicine.org",
    feedUrl: "https://sciencebasedmedicine.org/feed/",
    topics: ["health", "science", "society"],
    kind: "publisher",
    qualityWeight: 0.87,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "pbs-news-politics",
    name: "PBS News Politics",
    domain: "pbs.org",
    feedUrl: "https://www.pbs.org/newshour/feeds/rss/politics",
    topics: ["news", "world", "society"],
    kind: "publisher",
    qualityWeight: 0.87,
    typicalReadMinutes: 5,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "meduza",
    name: "Meduza",
    domain: "meduza.io",
    feedUrl: "https://meduza.io/rss/en/all",
    topics: ["news", "world", "society"],
    kind: "publisher",
    qualityWeight: 0.87,
    typicalReadMinutes: 5,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "hong-kong-free-press",
    name: "Hong Kong Free Press",
    domain: "hongkongfp.com",
    feedUrl: "https://hongkongfp.com/feed/",
    topics: ["news", "world", "society"],
    kind: "publisher",
    qualityWeight: 0.87,
    typicalReadMinutes: 5,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-kyiv-independent",
    name: "The Kyiv Independent",
    domain: "kyivindependent.com",
    feedUrl: "https://kyivindependent.com/news-archive/rss/",
    topics: ["news", "world", "society"],
    kind: "publisher",
    qualityWeight: 0.87,
    typicalReadMinutes: 5,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "the-moscow-times",
    name: "The Moscow Times",
    domain: "themoscowtimes.com",
    feedUrl: "https://www.themoscowtimes.com/rss/news",
    topics: ["news", "world", "society"],
    kind: "publisher",
    qualityWeight: 0.87,
    typicalReadMinutes: 5,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "rfe-rl",
    name: "RFE/RL",
    domain: "rferl.org",
    feedUrl: "https://www.rferl.org/rss/",
    topics: ["news", "world", "society"],
    kind: "publisher",
    qualityWeight: 0.87,
    typicalReadMinutes: 5,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "deutsche-welle",
    name: "Deutsche Welle",
    domain: "dw.com",
    feedUrl: "https://rss.dw.com/rdf/rss-en-all",
    topics: ["news", "world", "society"],
    kind: "publisher",
    qualityWeight: 0.87,
    typicalReadMinutes: 5,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "mail-guardian",
    name: "Mail & Guardian",
    domain: "mg.co.za",
    feedUrl: "https://mg.co.za/rss/",
    topics: ["news", "world", "society"],
    kind: "publisher",
    qualityWeight: 0.87,
    typicalReadMinutes: 5,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  {
    slug: "semafor",
    name: "Semafor",
    domain: "semafor.com",
    feedUrl: "https://www.semafor.com/rss.xml",
    topics: ["news", "world", "society"],
    kind: "publisher",
    qualityWeight: 0.87,
    typicalReadMinutes: 5,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  ...PUBLISHER_FEEDS,
  ...PUBLICATION_INDEXES,
];

// Retain inactive records so a PostgreSQL mirror cannot re-enable a retired endpoint.
const verifiedFeeds = new Set(["techcrunch", "index-cnbc", "time-magazine", "al-jazeera",
  "new-republic", "guardian-technology", "index-national-geographic"]);
export const withdrawnHosts = [...PUBLISHER_FEEDS, ...PUBLICATION_INDEXES]
  .filter(source => !verifiedFeeds.has(source.slug)).map(source => source.domain);
export function withdrawn(host: string): boolean {
  return isKnownPaywalledDomain(host) || withdrawnHosts.some(d => host === d || host.endsWith("." + d));
}
export const CURATED_DISCOVER_SOURCES: readonly DiscoverSourceDef[] = sourceDirectory.map(source =>
  withdrawn(source.domain) ? { ...source, isActive: false, blockerNote: "No verified free public reading path" } : source);


const TRACKING_QUERY_PARAMS = new Set([
  "traffic_source",
  "utm_source",
  "utm_medium",
  "utm_campaign",
  "utm_term",
  "utm_content",
  "ref",
  "src",
  "ref_src",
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
  "software-engineering": "engineering",
  "health-life": "health",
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
  finance: "finance",
  business: "business",
  startups: "business",
  startup: "business",
  culture: "culture",
  arts: "culture",
  literature: "culture",
  psychology: "psychology",
  mind: "psychology",
  society: "society",
  politics: "politics",
  ...Object.fromEntries(Object.keys(JEV_DISCOVER_TOPIC_CRITERIA).map(id => [id, id])),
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
    const retainedParams: Array<[string, string]> = [];
    for (const [key, value] of parsed.searchParams.entries()) {
      const lowerKey = key.toLowerCase();
      if (lowerKey.startsWith("utm_") || TRACKING_QUERY_PARAMS.has(lowerKey) || value === "") {
        continue;
      }
      retainedParams.push([key, value]);
    }
    retainedParams.sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
    parsed.search = "";
    for (const [key, value] of retainedParams) {
      parsed.searchParams.append(key, value);
    }
    if (parsed.pathname !== "/" && parsed.pathname.endsWith("/")) {
      parsed.pathname = parsed.pathname.replace(/\/+$/, "");
    }
    return parsed.toString();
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

type DiscoverApiCardPayload = Record<string, unknown> & {
  canonical_url?: unknown;
  url?: unknown;
};

type DiscoverApiSectionPayload = Record<string, unknown> & {
  section_key?: unknown;
  slug?: unknown;
  cards?: unknown;
  items?: unknown;
};

export function stabilizeDiscoverCardIdentity<T extends DiscoverApiCardPayload>(card: T): T {
  const canonicalUrl =
    typeof card.canonical_url === "string" && card.canonical_url.trim()
      ? card.canonical_url.trim()
      : typeof card.url === "string"
        ? card.url.trim()
        : "";
  if (!canonicalUrl) return { ...card };
  // Edge cards have always used this deterministic URL-derived UUID-shaped ID. PostgreSQL rows use
  // database UUIDs internally, but client dismissals and cross-surface dedupe must remain stable when
  // the same canonical article is served by either the R2 snapshot or PostgreSQL BM25 recall.
  const stableId = stableArticleId(canonicalUrl);
  return {
    ...card,
    id: stableId,
    article_id: stableId,
    catalog_item_id: stableId,
  };
}

function normalizeBackendDiscoverSection(section: DiscoverApiSectionPayload): DiscoverApiSectionPayload {
  const rawCards = Array.isArray(section.cards)
    ? section.cards
    : Array.isArray(section.items)
      ? section.items
      : [];
  const cards = rawCards
    .filter((card): card is DiscoverApiCardPayload => Boolean(card) && typeof card === "object" && !Array.isArray(card))
    .map((card) => stabilizeDiscoverCardIdentity(card));
  const key =
    typeof section.section_key === "string" && section.section_key
      ? section.section_key
      : typeof section.slug === "string"
        ? section.slug
        : "";
  return {
    ...section,
    section_key: key,
    slug: key,
    cards,
    items: cards,
  };
}

export function normalizeBackendDiscoverSectionPayload<T extends Record<string, unknown>>(payload: T, eligible: ReadingFilter = () => true): T {
  const rawCards = Array.isArray(payload.cards)
    ? payload.cards
    : Array.isArray(payload.items)
      ? payload.items
      : [];
  const cards = rawCards
    .filter((card): card is DiscoverApiCardPayload => Boolean(card) && typeof card === "object" && !Array.isArray(card))
    .filter(eligible)
    .map((card) => stabilizeDiscoverCardIdentity(card));
  return {
    ...payload,
    cards,
    items: cards,
  };
}

function canonicalUrlFromApiCard(card: DiscoverApiCardPayload): string {
  if (typeof card.canonical_url === "string") return card.canonical_url;
  if (typeof card.url === "string") return card.url;
  return "";
}

export function mergeBackendPersonalizedDiscoverFeed<T extends Record<string, unknown>>(
  edgePayload: T,
  backendPayload: Record<string, unknown>,
  eligible: ReadingFilter = () => true
): T {
  const edgeSections = Array.isArray(edgePayload.sections)
    ? (edgePayload.sections as DiscoverApiSectionPayload[])
    : [];
  const backendSections = Array.isArray(backendPayload.sections)
    ? (backendPayload.sections as DiscoverApiSectionPayload[])
    : [];
  const backendByKey = new Map<string, DiscoverApiSectionPayload>();
  for (const rawSection of backendSections) {
    const section = normalizeBackendDiscoverSection(normalizeBackendDiscoverSectionPayload(rawSection, eligible));
    const key = typeof section.section_key === "string" ? section.section_key : "";
    const cards = Array.isArray(section.cards) ? section.cards : [];
    if (key && cards.length > 0) {
      backendByKey.set(key, section);
    }
  }

  const backendDismissedCanonicalUrls = new Set<string>();
  if (Array.isArray(backendPayload.dismissed_article_urls)) {
    for (const rawUrl of backendPayload.dismissed_article_urls) {
      if (typeof rawUrl !== "string") continue;
      const canonical = canonicalizeUrl(rawUrl) || rawUrl.trim();
      if (canonical) backendDismissedCanonicalUrls.add(canonical);
    }
  }
  const isBackendDismissedCard = (card: unknown): boolean => {
    if (!card || typeof card !== "object" || Array.isArray(card)) return false;
    const rawCanonical = canonicalUrlFromApiCard(card as DiscoverApiCardPayload);
    const canonical = canonicalizeUrl(rawCanonical) || rawCanonical;
    return Boolean(canonical && backendDismissedCanonicalUrls.has(canonical));
  };
  const filterBackendDismissedCards = (cards: unknown[]): unknown[] =>
    cards.filter((card) => !isBackendDismissedCard(card));

  const usedCanonicalUrls = new Set<string>();
  const mergedSections: DiscoverApiSectionPayload[] = [];
  const filterUnusedCards = (cards: unknown[]): unknown[] => {
    const kept: unknown[] = [];
    for (const rawCard of cards) {
      if (!rawCard || typeof rawCard !== "object" || Array.isArray(rawCard)) continue;
      const canonical = canonicalUrlFromApiCard(rawCard as DiscoverApiCardPayload);
      if (canonical && usedCanonicalUrls.has(canonical)) continue;
      if (canonical) usedCanonicalUrls.add(canonical);
      kept.push(rawCard);
    }
    return kept;
  };
  const markEdgeSectionUsed = (section: DiscoverApiSectionPayload): void => {
    const cards = Array.isArray(section.cards) ? section.cards : [];
    for (const rawCard of cards) {
      if (!rawCard || typeof rawCard !== "object" || Array.isArray(rawCard)) continue;
      const canonical = canonicalUrlFromApiCard(rawCard as DiscoverApiCardPayload);
      if (canonical) usedCanonicalUrls.add(canonical);
    }
  };

  for (const edgeSection of edgeSections) {
    const key =
      typeof edgeSection.section_key === "string"
        ? edgeSection.section_key
        : typeof edgeSection.slug === "string"
          ? edgeSection.slug
          : "";
    const edgeCards = Array.isArray(edgeSection.cards) ? edgeSection.cards : [];
    const visibleEdgeCards = filterBackendDismissedCards(edgeCards);
    const visibleEdgeSection: DiscoverApiSectionPayload = {
      ...edgeSection,
      cards: visibleEdgeCards,
      items: visibleEdgeCards,
    };
    if (key === "for_you") {
      const backendForYou = backendByKey.get("for_you");
      const backendCards = backendForYou && Array.isArray(backendForYou.cards) ? backendForYou.cards : [];
      if (backendForYou && backendCards.length > 0) {
        const filteredCards = filterUnusedCards(backendCards);
        const cards = filteredCards.length > 0 ? filteredCards : backendCards;
        mergedSections.push({
          ...visibleEdgeSection,
          cards,
          items: cards,
          has_more: Boolean(backendForYou.has_more),
        });
      } else {
        markEdgeSectionUsed(visibleEdgeSection);
        mergedSections.push(visibleEdgeSection);
      }

      const becauseYouRead = backendByKey.get("because_you_read");
      const becauseCards = becauseYouRead && Array.isArray(becauseYouRead.cards) ? becauseYouRead.cards : [];
      if (becauseYouRead && becauseCards.length > 0) {
        const cards = filterUnusedCards(becauseCards);
        if (cards.length > 0) {
          mergedSections.push({
            ...becauseYouRead,
            cards,
            items: cards,
          });
        }
      }
      continue;
    }
    if (visibleEdgeCards.length > 0) {
      markEdgeSectionUsed(visibleEdgeSection);
      mergedSections.push(visibleEdgeSection);
    }
  }

  return {
    ...edgePayload,
    ...(typeof backendPayload.personalization_state === "string"
      ? { personalization_state: backendPayload.personalization_state }
      : {}),
    sections: mergedSections,
    ranking_engine: "postgres_bm25_sql_hybrid",
  };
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

export function extractImageUrl(block: string, htmlBodies: string[]): string | null {
  interface ImageCandidate {
    url: string;
    score: number;
    declaredWidth: number | null;
    declaredHeight: number | null;
  }
  const candidates: ImageCandidate[] = [];

  const pushTag = (rawTag: string, rawUrl: string | undefined, priorityBonus: number) => {
    if (!rawUrl) return;
    const normalized = normalizeCoverImageUrl(rawUrl);
    if (!normalized) return;
    const wAttr = /\bwidth\s*=\s*["']?(\d{1,5})["']?/i.exec(rawTag);
    const hAttr = /\bheight\s*=\s*["']?(\d{1,5})["']?/i.exec(rawTag);
    const declaredWidth = wAttr ? Number.parseInt(wAttr[1], 10) : null;
    const declaredHeight = hAttr ? Number.parseInt(hAttr[1], 10) : null;
    // Guardian i.guim.co.uk URLs are normalized to width=1200 even when the RSS attribute says width="140"
    const isUpgradedGuardian = /^https:\/\/i\.guim\.co\.uk\/img\/media\//i.test(normalized);
    const effectiveW = isUpgradedGuardian ? 1200 : declaredWidth;
    const effectiveH = isUpgradedGuardian ? null : declaredHeight;

    if (isLowResOrRejectedCoverUrl(normalized, effectiveW, effectiveH)) {
      return;
    }
    const urlHints = parseUrlDimensionHints(normalized);
    const widthRank = Math.min(2400, effectiveW ?? urlHints.width ?? 640);
    candidates.push({
      url: normalized,
      score: widthRank + priorityBonus,
      declaredWidth: effectiveW,
      declaredHeight: effectiveH,
    });
  };

  const mediaTagRegex = /<(?:media:content|media:thumbnail|enclosure)\b[^>]*>/gi;
  let tagMatch: RegExpExecArray | null;
  while ((tagMatch = mediaTagRegex.exec(block)) !== null) {
    const tag = tagMatch[0];
    if (/^<enclosure\b/i.test(tag) && !/\btype\s*=\s*["']image\//i.test(tag)) {
      continue;
    }
    const urlMatch = /\burl\s*=\s*["']([^"']+)["']/i.exec(tag);
    if (urlMatch?.[1]) {
      const bonus = /^<media:content\b/i.test(tag) ? 200 : 120;
      pushTag(tag, urlMatch[1], bonus);
    }
  }

  for (const rawHtml of htmlBodies) {
    if (!rawHtml) continue;
    const decoded = decodeHtmlEntities(rawHtml);
    const imgTagRegex = /<img\b[^>]*>/gi;
    let m: RegExpExecArray | null;
    while ((m = imgTagRegex.exec(decoded)) !== null) {
      const tag = m[0];
      const srcMatch = /\bsrc\s*=\s*["']([^"']+)["']/i.exec(tag);
      if (srcMatch?.[1]) {
        pushTag(tag, srcMatch[1], 0);
      }
    }
  }

  if (candidates.length === 0) return null;
  candidates.sort((a, b) => b.score - a.score);
  return candidates[0].url;
}

export function hasQualifiedDiscoverCover(item: DiscoverCatalogArticle): boolean {
  const normalized = normalizeCoverImageUrl(item.cover_image_url);
  if (!normalized) return false;
  if (isLowResOrRejectedCoverUrl(normalized, item.cover_image_width, item.cover_image_height)) {
    return false;
  }
  return true;
}

function escapeRegExpLiteral(raw: string): string {
  return raw.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function extractCuratedTargetFromHtml(rawDesc: string, aggregatorHost: string): {
  targetUrl: string | null;
  publisherName: string | null;
  cleanSummary: string | null;
} {
  if (!rawDesc) return { targetUrl: null, publisherName: null, cleanSummary: null };
  const decoded = decodeHtmlEntities(rawDesc);
  const aggregatorHostRe = new RegExp(`//(?:www\\.)?${escapeRegExpLiteral(aggregatorHost)}\\b`, "i");

  // 1. Techmeme/Mediagazer canonical headline anchor: <SPAN ...><B><A HREF="https://...">Headline</A></B></SPAN>
  const headlineMatch = /<span\b[^>]*>\s*<b\b[^>]*>\s*<a\b[^>]*\bhref\s*=\s*["']([^"']+)["'][^>]*>/i.exec(decoded);
  let targetUrl: string | null = null;
  if (headlineMatch?.[1]) {
    const candidate = decodeHtmlEntities(headlineMatch[1]).trim();
    if (/^https?:\/\//i.test(candidate) && !aggregatorHostRe.test(candidate)) {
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
      if (aggregatorHostRe.test(candidate)) continue;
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
  const leadMatch = aggregatorHost === "longreads.com" ? null : /^([^:]{2,90}):/.exec(plainDesc);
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

  for (const ep of results.slice(0, resolveDiscoverSourceItemBudget(source))) {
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

/**
 * Detect meaningless RSS `<description>` placeholders (such as Substack's `"..."` or Lobsters' `"Comments"`)
 * so ingestion falls back to `<content:encoded>` instead of masking body prose from both readers and Jev.
 */
export function isPlaceholderRssDescription(rawText: string): boolean {
  const trimmed = rawText.trim();
  if (!trimmed) return true;
  if (/^[\s.…·•\-–—_]+$/.test(trimmed)) return true;
  const alnumCount = (trimmed.match(/[a-z0-9\u4e00-\u9fff]/gi) || []).length;
  if (alnumCount < 3) return true;
  if (
    trimmed.length <= 24 &&
    /^(?:comments?|read\s+more|continue\s+reading|view\s+(?:post|article|comments)|subscribe|link|permalink)$/i.test(
      trimmed
    )
  ) {
    return true;
  }
  return false;
}

export type NonEssayDiscoverReason =
  | "community_open_thread"
  | "classifieds_or_job_board"
  | "housekeeping_or_meta_notice"
  | "link_roundup_or_stub";

const NON_ESSAY_COMMUNITY_TITLE_PATTERNS: readonly RegExp[] = [
  // Open Threads / Hidden Open Threads / Subscriber Open Threads (never matches "Open-Source" or "Pulling the Thread")
  /\b(?:(?:hidden|subscriber(?:-only)?|paid|weekly|monthly|daily|weekend|visible|general|casual|friday|sunday|monday|saturday|midweek)\s+)*open\s+thread\b/i,
  // Recurring community discussion / chat / mailbag / check-in threads
  /^(?:weekly|monthly|daily|weekend|friday|sunday|saturday|subscriber(?:-only)?|reader|community|general)\s+(?:discussion(?:\s+thread)?|thread|chat(?:\s+thread)?|check-?in|hangout|q&a|qa|mailbag|roundtable)(?:\s*(?:#?\d+|[:–—-].*))?$/i,
  /\bdiscussion\s+thread\b/i,
  /^(?:thread\s*#\d+|weekly\s+thread|monthly\s+thread|reader\s+thread|subscriber\s+chat|office\s+hours(?:\s*(?:#?\d+|[:–—-].*))?)$/i,
  // AMAs (avoids false positives like "The AMA's Role in Medical Licensing")
  /\b(?:ask\s+me\s+anything|subscriber\s+ama|ama\s+thread|monthly\s+ama|weekly\s+ama|live\s+ama|reader\s+ama)\b/i,
  /^ama(?:\s*[:–—#]|\s+with\b|\s+thread\b)/i,
  /\bama\s+#?\d+\b/i,
  // Hacker News / Lobsters pure discussion self-posts
  /^(?:ask\s+hn|tell\s+hn|ask\s+lobsters)\s*:/i,
];

const NON_ESSAY_COMMUNITY_URL_PATTERNS: readonly RegExp[] = [
  /\/(?:p\/)?(?:hidden-)?(?:subscriber-)?open-thread(?:-\d+)?(?:\/|$)/i,
  /\/(?:weekly-discussion|monthly-discussion|subscriber-chat|ama-thread)(?:[-/]\d+)?(?:\/|$)/i,
];

const NON_ESSAY_COMMUNITY_BODY_PATTERNS: readonly RegExp[] = [
  /\bthis\s+is\s+the\s+(?:(?:weekly|monthly|daily|subscriber|hidden|visible)\s+)*open\s+thread\b/i,
  /\bpost\s+about\s+anything\s+you\s+want\b/i,
  /\bask\s+random\s+questions\b/i,
  /\b(?:drop|leave|post|put|share)\s+your\s+(?:questions|thoughts|links|recommendations)\s+in\s+the\s+comments\b/i,
  /\buse\s+the\s+comments\s+(?:below\s+)?to\s+(?:discuss|chat|ask|post)\b/i,
  /\bwelcome\s+to\s+(?:this\s+week'?s|our\s+weekly|our\s+monthly|the)\s+(?:open\s+thread|discussion\s+thread|subscriber\s+chat|ama)\b/i,
];

const NON_ESSAY_CLASSIFIEDS_TITLE_PATTERNS: readonly RegExp[] = [
  /^(?:acx\s+|weekly\s+|monthly\s+|subscriber\s+|community\s+)?classifieds(?:\s*(?:#?\d+|[:–—-].*))?$/i,
  /\bclassifieds\s+(?:thread|board|post)\b/i,
  /^(?:job\s+board|jobs?\s+thread|who\s+is\s+hiring|who'?s\s+hiring|we'?re\s+hiring|hiring\s+thread)\b/i,
  /\b(?:assistant|associate|full)?\s*professor\s+of\s+[\w\s]{2,40}\s+advertisement\b/i,
  /\b(?:job|hiring|position)\s+(?:advertisement|posting|opening|announcement)\s*$/i,
];

const NON_ESSAY_CLASSIFIEDS_URL_PATTERNS: readonly RegExp[] = [
  /\/(?:p\/)?(?:classifieds|job-board|who-is-hiring)(?:[-/]\d+)?(?:\/|$)/i,
];

const NON_ESSAY_CLASSIFIEDS_BODY_PATTERNS: readonly RegExp[] = [
  /^(?:one|two|three|several|\d+)\s+tenure-track\s+slots?,\s+here\s+is\s+the\s+ad\b/i,
];

const NON_ESSAY_HOUSEKEEPING_TITLE_PATTERNS: readonly RegExp[] = [
  /^(?:housekeeping|site\s+housekeeping|newsletter\s+housekeeping|meta\s*:|admin\s+note|subscriber\s+(?:announcement|update|notice|housekeeping|survey|poll))\b/i,
  /^(?:vote\s+in\s+the\s+\d{4}\b|suggest\s+questions\s+for\s+the\s+\d{4}\b|call\s+for\s+(?:submissions|entries|questions|proposals)\b|meetup\s+announcement\b|\d{4}\s+(?:spring|fall|summer|winter)\s+meetups?\s+everywhere\b)/i,
  /^(?:highlights\s+from\s+the\s+comments|best\s+comments\s+of\s+the\s+week)\b/i,
];

const NON_ESSAY_STUB_TITLE_PATTERNS: readonly RegExp[] = [
  /^(?:(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|weekly|monthly|daily|weekend|morning|evening)\s+)?(?:assorted\s+links|interesting\s+links|weekly\s+links|sunday\s+links|friday\s+links|link\s*post|link\s+roundup|links\s+for\s+[a-z]+\s+\d{4}|links\s+#?\d+)\b/i,
  /^reading\s+list\s+\d{1,2}[/-]\d{1,2}(?:[/-]\d{2,4})?$/i,
  /^links\s+(?:for|of)\s+(?:january|february|march|april|may|june|july|august|september|october|november|december)\b/i,
  // Bare package semver release tags (e.g. "datasette-llm 0.3a0", "datasette 1.0a48")
  /^[a-z0-9][a-z0-9._-]{1,40}\s+v?\d+\.\d+(?:\.\d+)?(?:[ab]|rc|alpha|beta|dev)?\d*$/i,
];

const NON_ESSAY_PAYWALL_TEASER_PATTERNS: readonly RegExp[] = [
  /^(?:this\s+post\s+is\s+(?:for\s+)?paid\s+subscribers\s+only|to\s+read\s+the\s+rest\s+of\s+this\s+post,\s+subscribe)\b/i,
];

/**
 * Layer 1 deterministic pre-filter for comment-dependent threads, classifieds, housekeeping notices,
 * link roundups, bare release stubs, and article-typed audio stubs.
 * Designed for high precision: never rejects legitimate essays containing words like "open-source",
 * "thread", "classified", or "AMA" in normal prose.
 */
export function classifyNonEssayDiscoverReason(candidate: {
  title: string;
  summary?: string | null;
  canonical_url?: string | null;
  body_text?: string | null;
  content_kind?: string | null;
}): NonEssayDiscoverReason | null {
  const title = (candidate.title || "").trim();
  const url = (candidate.canonical_url || "").trim();
  const summary = (candidate.summary || "").trim();
  const bodyLead = (candidate.body_text || "").trim().slice(0, 800);
  const textSample = bodyLead.length >= summary.length ? bodyLead : summary;

  if (
    NON_ESSAY_COMMUNITY_TITLE_PATTERNS.some((re) => re.test(title)) ||
    (url && NON_ESSAY_COMMUNITY_URL_PATTERNS.some((re) => re.test(url))) ||
    (textSample && NON_ESSAY_COMMUNITY_BODY_PATTERNS.some((re) => re.test(textSample)))
  ) {
    return "community_open_thread";
  }

  if (
    NON_ESSAY_CLASSIFIEDS_TITLE_PATTERNS.some((re) => re.test(title)) ||
    (url && NON_ESSAY_CLASSIFIEDS_URL_PATTERNS.some((re) => re.test(url))) ||
    (textSample && NON_ESSAY_CLASSIFIEDS_BODY_PATTERNS.some((re) => re.test(textSample)))
  ) {
    return "classifieds_or_job_board";
  }

  if (NON_ESSAY_HOUSEKEEPING_TITLE_PATTERNS.some((re) => re.test(title))) {
    return "housekeeping_or_meta_notice";
  }

  if (
    NON_ESSAY_STUB_TITLE_PATTERNS.some((re) => re.test(title)) ||
    (textSample && NON_ESSAY_PAYWALL_TEASER_PATTERNS.some((re) => re.test(textSample)))
  ) {
    return "link_roundup_or_stub";
  }

  // Guardian Long Read publishes duplicate audio-only stubs (`/news/audio/...` titled "... – podcast")
  // alongside the real text long-read essay; drop those article-typed audio stubs while keeping real podcast_episode entries.
  if (
    candidate.content_kind !== "podcast_episode" &&
    ((url && /\/news\/audio\//i.test(url)) || /\s+[–—-]\s+podcast\s*$/i.test(title))
  ) {
    return "link_roundup_or_stub";
  }

  return null;
}

export function isNonEssayDiscoverCandidate(candidate: {
  title: string;
  summary?: string | null;
  canonical_url?: string | null;
  body_text?: string | null;
  content_kind?: string | null;
}): boolean {
  return classifyNonEssayDiscoverReason(candidate) !== null;
}

export function parseRssOrAtomFeed(
  xml: string,
  source: DiscoverSourceDef,
  nowIso: string = new Date().toISOString()
): DiscoverCatalogArticle[] {
  return feedArticles(readSourceFeed(xml, source), source, nowIso);
}

function readSourceFeed(xml: string, source: DiscoverSourceDef) {
  if (!xml || xml.length < 40) return null;
  return parseCanonicalFeed(xml, source.feedUrl || "https://" + source.domain + "/feed", {
    maxEntries: resolveDiscoverSourceItemBudget(source) * 2,
    includeGenerator: true,
  });
}

function feedArticles(canonical: CanonicalFeedDocument | null, source: DiscoverSourceDef, nowIso: string) {
  if (!canonical) return [];
  const sourceItemBudget = resolveDiscoverSourceItemBudget(source);
  const results: DiscoverCatalogArticle[] = [];
  const seenUrls = new Set<string>();

  for (const entry of canonical.entries) {
    if (results.length >= sourceItemBudget) break;

    let title = entry.title;
    if (!title || title.length < 4) continue;

    let rawLink = entry.url;
    const rawDesc = entry.summary_html || entry.summary_text || "";
    const rawContent = entry.content_html || entry.content_text || "";

    // Aggregator unwrapping: Techmeme/Mediagazer RSS links point to curator permalinks, and
    // Longreads editor picks often wrap the original publisher URL inside the curated story body.
    // Resolve the real destination before identity, domain, metadata completion, and dedup.
    let resolvedSourceName = source.name;
    let techmemeAuthor: string | null = null;
    let techmemeCleanSummary: string | null = null;
    let usedCuratedUnwrap = false;
    let rawLinkHost = "";
    try {
      rawLinkHost = new URL(rawLink).hostname.replace(/^www\./, "").toLowerCase();
    } catch {
      rawLinkHost = "";
    }
    const curatedAggregatorHost = [source.domain, rawLinkHost].find((host) =>
      ["techmeme.com", "mediagazer.com", "longreads.com"].includes(host)
    );
    if (curatedAggregatorHost) {
      const unwrapped = extractCuratedTargetFromHtml(`${rawContent}\n${rawDesc}`, curatedAggregatorHost);
      if (unwrapped.targetUrl) {
        rawLink = unwrapped.targetUrl;
        usedCuratedUnwrap = true;
        techmemeCleanSummary = curatedAggregatorHost === "longreads.com" ? null : unwrapped.cleanSummary;
        const attr = parseTechmemeTitleAttribution(title);
        title = attr.cleanTitle;
        techmemeAuthor = attr.authorName;
        let targetPublisherHost: string | null = null;
        try {
          targetPublisherHost = new URL(unwrapped.targetUrl).hostname.replace(/^www\./, "").toLowerCase();
        } catch {
          targetPublisherHost = null;
        }
        resolvedSourceName = attr.publisherName || unwrapped.publisherName || targetPublisherHost || source.name;
      } else if (curatedAggregatorHost === "techmeme.com" || curatedAggregatorHost === "mediagazer.com") {
        continue;
      }
    }

    const canonicalUrl = canonicalizeUrl(rawLink);
    if (!canonicalUrl || seenUrls.has(canonicalUrl)) continue;
    if (source.validationProvenance === PUBLISHER_FEED_AUDIT &&
        !acceptPublisherEntry(canonicalUrl, source.domain, entry.published_at, nowIso)) continue;
    seenUrls.add(canonicalUrl);

    const contentText = entry.content_text || stripHtmlTags(rawContent);
    const descText = entry.summary_text || stripHtmlTags(rawDesc);
    const usableDesc = isPlaceholderRssDescription(descText) ? "" : descText;
    const primaryText = contentText.length >= usableDesc.length ? contentText : usableDesc;

    let summary = techmemeCleanSummary || usableDesc || contentText;
    if (summary.length > 260) {
      summary = `${summary.slice(0, 257).replace(/\s+\S*$/, "").trimEnd()}...`;
    }

    if (
      isNonEssayDiscoverCandidate({
        title,
        summary,
        canonical_url: canonicalUrl,
        body_text: primaryText,
        content_kind: "article",
      })
    ) {
      continue;
    }

    const wordsInFeed = primaryText ? primaryText.split(/\s+/).filter(Boolean).length : 0;
    const hasFullContentBody = contentText.length >= 120 && contentText.length > usableDesc.length;
    const readingTimeMinutes =
      wordsInFeed >= 220
        ? Math.max(2, Math.min(45, Math.round(wordsInFeed / 225)))
        : hasFullContentBody && wordsInFeed >= 20
          ? Math.max(1, Math.round(wordsInFeed / 225))
          : source.typicalReadMinutes;
    const wordCount =
      wordsInFeed >= 220 || (hasFullContentBody && wordsInFeed >= 20)
        ? wordsInFeed
        : readingTimeMinutes * 225;

    const authorName =
      techmemeAuthor ||
      (!usedCuratedUnwrap ? entry.primary_author : "") ||
      (resolvedSourceName !== source.name ? resolvedSourceName : "") ||
      source.defaultAuthor ||
      source.name;

    const topics = normalizeTopics(source.topics, entry.categories);
    const normalizedCover = entry.cover_image_url ? normalizeCoverImageUrl(entry.cover_image_url) : null;
    const htmlCheckedCover = extractImageUrl("", [rawContent, rawDesc]);
    const coverImageUrl =
      normalizedCover &&
      !isLowResOrRejectedCoverUrl(normalizedCover, null, null) &&
      (!rawDesc.includes(entry.cover_image_url || "\u0000") || htmlCheckedCover !== null)
        ? normalizedCover
        : htmlCheckedCover;

    let resolvedDomain = source.domain;
    if (source.isLinkAggregator) {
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
      ...(rawLink === canonicalUrl + "/" && firstPartyArticle(canonicalUrl, source.domain)
        ? { feed_trailing_slash: true } : {}),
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
      published_at: usedCuratedUnwrap ? null : entry.published_at,
      curation_at: usedCuratedUnwrap ? entry.published_at : null,
      discovered_at: nowIso,
      quality_weight: source.qualityWeight,
      content_kind: "article",
      rights_state: "metadata_only",
    });
  }

  return results;
}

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
    const coverImageUrl = normalizeCoverImageUrl(coverById.get(statusId) ?? null);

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
  platformChecked?: boolean;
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
  return (await env.CONTENT_BUCKET.get(dailyRunMarkerKey(runDateUtc))) === null;
}

interface HnStoryLike {
  id?: number;
  objectID?: string;
  title?: string;
  url?: string;
  by?: string;
  author?: string;
  score?: number;
  points?: number;
  time?: number;
  created_at_i?: number;
}

function buildCuratedLinkItem(
  story: HnStoryLike,
  source: DiscoverSourceDef,
  nowIso: string
): DiscoverCatalogArticle | null {
  if (!story.url || !story.title) return null;
  const canonical = canonicalizeUrl(story.url);
  if (!canonical) return null;
  let domain = source.domain;
  try {
    domain = new URL(canonical).hostname.replace(/^www\./, "").toLowerCase();
  } catch {
    // fallback to source domain
  }
  const cleanTitle = stripHtmlTags(story.title);
  if (
    isNonEssayDiscoverCandidate({
      title: cleanTitle,
      canonical_url: canonical,
      content_kind: "article",
    })
  ) {
    return null;
  }
  // HN's `by`/`author` is only the submitting community member, not the linked article's
  // publisher byline. Leave authorship unknown rather than fabricating a byline; asynchronous
  // origin metadata completion owns truthful author recovery.
  const unixSeconds = typeof story.time === "number" ? story.time : typeof story.created_at_i === "number" ? story.created_at_i : null;
  const storyId = story.id ?? (story.objectID ? Number.parseInt(story.objectID, 10) : null);
  return {
    id: stableArticleId(canonical),
    canonical_url: canonical,
    title: cleanTitle,
    summary: "",
    author_name: "",
    author_slug: "",
    source_slug: source.slug,
    source_name: source.name,
    source_domain: domain,
    cover_image_url: null,
    detected_language: "en",
    topics: [...source.topics],
    reading_time_minutes: source.typicalReadMinutes,
    word_count: source.typicalReadMinutes * 225,
    // HN's `time`/`created_at_i` is the submission/observation time, not the linked article's
    // original publication date. Keep it as curation evidence and let #9 metadata completion fill
    // the honest publisher date asynchronously.
    published_at: null,
    curation_at: unixSeconds ? new Date(unixSeconds * 1000).toISOString() : null,
    discovered_at: nowIso,
    quality_weight: source.qualityWeight,
    content_kind: "article",
    rights_state: "metadata_only",
    external_guid: storyId ? `hn:${storyId}` : null,
    external_bookmarks: typeof story.points === "number" ? story.points : typeof story.score === "number" ? story.score : null,
  };
}

async function fetchHackerNewsTopSource(
  source: DiscoverSourceDef,
  nowIso: string
): Promise<{ source: DiscoverSourceDef; items: DiscoverCatalogArticle[]; ok: boolean }> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), FEED_FETCH_TIMEOUT_MS);
  try {
    const resp = await fetchWithoutCleartextRedirects(source.feedUrl, {
      method: "GET",
      signal: controller.signal,
      headers: { "User-Agent": DISCOVER_READER_USER_AGENT, Accept: "application/json" },
    });
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      return { source, items: [], ok: false };
    }
    const ids = (await resp.json()) as number[];
    if (!Array.isArray(ids) || ids.length === 0) return { source, items: [], ok: false };
    const topIds = ids.slice(0, resolveDiscoverSourceItemBudget(source));
    const stories = await Promise.all(
      topIds.map(async (id) => {
        try {
          const itemResp = await fetchWithoutCleartextRedirects(
            `https://hacker-news.firebaseio.com/v0/item/${id}.json`,
            { signal: AbortSignal.timeout(3_500), headers: { "User-Agent": DISCOVER_READER_USER_AGENT } }
          );
          if (!itemResp.ok) return null;
          return (await itemResp.json()) as HnStoryLike;
        } catch {
          return null;
        }
      })
    );
    const items = stories
      .map((story) => (story ? buildCuratedLinkItem(story, source, nowIso) : null))
      .filter((item): item is DiscoverCatalogArticle => Boolean(item));
    return { source, items, ok: items.length > 0 };
  } catch {
    return { source, items: [], ok: false };
  } finally {
    clearTimeout(timer);
  }
}

async function fetchHackerNewsAlgoliaSource(
  source: DiscoverSourceDef,
  nowIso: string
): Promise<{ source: DiscoverSourceDef; items: DiscoverCatalogArticle[]; ok: boolean }> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), FEED_FETCH_TIMEOUT_MS);
  try {
    const resp = await fetchWithoutCleartextRedirects(source.feedUrl, {
      method: "GET",
      signal: controller.signal,
      headers: { "User-Agent": DISCOVER_READER_USER_AGENT, Accept: "application/json" },
    });
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      return { source, items: [], ok: false };
    }
    const payload = (await resp.json()) as { hits?: HnStoryLike[] };
    const hits = Array.isArray(payload.hits) ? payload.hits : [];
    const items = hits
      .slice(0, resolveDiscoverSourceItemBudget(source))
      .map((hit) => buildCuratedLinkItem(hit, source, nowIso))
      .filter((item): item is DiscoverCatalogArticle => Boolean(item));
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
  failure?: string;
  rssOnlyOrigins?: string[];
  notModified?: boolean;
  etag?: string;
  lastModified?: string;
}> {
  if (source.isActive === false) {
    return { source, items: [], ok: false };
  }
  if (source.adapter === "publication_index") {
    const result = await readPublicationLinks(source, nowIso, resolveDiscoverSourceItemBudget(source), DISCOVER_READER_USER_AGENT);
    const items = new Map<string, DiscoverCatalogArticle>();
    for (const link of result.links) {
      const item = buildCuratedLinkItem({
        title: link.title, url: link.url, time: Date.parse(link.observed) / 1000,
      }, source, nowIso);
      if (item) items.set(item.canonical_url, { ...item, summary: link.summary || "" });
    }
    return { source, items: [...items.values()], ok: items.size > 0, failure: result.failure ?? "no_eligible_items" };
  }
  if (source.adapter === "hn_api") {
    return fetchHackerNewsTopSource(source, nowIso);
  }
  if (source.adapter === "hn_algolia") {
    return fetchHackerNewsAlgoliaSource(source, nowIso);
  }

  const controller = new AbortController();
  const timeoutMs =
    source.validationProvenance === PUBLISHER_FEED_AUDIT ? 12_000 :
    source.adapter === "xworkmind_ranking" ? 10_000 : FEED_FETCH_TIMEOUT_MS;
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const headers: Record<string, string> = {
      "User-Agent": source.adapter === "xworkmind_ranking" ? BROWSER_USER_AGENT : DISCOVER_READER_USER_AGENT,
      Accept:
        source.adapter === "apple_podcasts_episodes"
          ? "application/json"
          : source.adapter === "xworkmind_ranking"
            ? "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
            : "application/rss+xml, application/atom+xml, application/xml, text/xml;q=0.9, */*;q=0.5",
    };
    // A legacy ETag alone says nothing about this channel's platform.
    const useValidators = source.adapter !== "xworkmind_ranking" &&
      (source.adapter === "apple_podcasts_episodes" || prevState?.platformChecked);
    if (useValidators && prevState?.etag) {
      headers["If-None-Match"] = prevState.etag;
    }
    if (useValidators && prevState?.lastModified) {
      headers["If-Modified-Since"] = prevState.lastModified;
    }

    const { response: resp, finalUrl } = await fetchFeedResponse(source.feedUrl, {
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
      return { source, items: [], ok: false, failure: `http_${resp.status}` };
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
      const items = parseXWorkMindRankingsHtml(html, source, nowIso, resolveDiscoverSourceItemBudget(source));
      return { source, items, ok: items.length > 0, etag, lastModified };
    }

    const xml = await readFeedText(resp, { timeoutMs });
    const channel = readSourceFeed(xml, source);
    const items = feedArticles(channel, source, nowIso);
    // Trust channel identity even if every entry is filtered out. Never
    // promote a third-party URL found in the body to a platform record.
    const origins = substackChannel(channel?.generator, source.feedUrl, finalUrl) && !source.isLinkAggregator
      ? [source.domain, publisherHost(finalUrl)] : [];
    return { source, items, ok: items.length > 0, etag, lastModified, rssOnlyOrigins: origins,
      failure: items.length ? undefined : "no_eligible_items" };
  } catch {
    return { source, items: [], ok: false, failure: controller.signal.aborted ? "timeout" : "fetch_or_parse_error" };
  } finally {
    clearTimeout(timer);
  }
}

export function normalizeDiscoverDirectoryFeedKey(feedUrl: string): string {
  return feedUrl.trim().replace(/\/+$/, "").toLowerCase();
}

function discoverDirectoryAdapter(raw: string | undefined): DiscoverSourceAdapter {
  return raw === "hn_api" || raw === "hn_algolia" || raw === "apple_podcasts_episodes" || raw === "xworkmind_ranking" ? raw : "rss";
}

function discoverDirectoryCategory(raw: string | undefined): DiscoverSourceDef["sourceCategory"] {
  return raw === "x_articles" ||
    raw === "substack" ||
    raw === "medium" ||
    raw === "cross_media_curated" ||
    raw === "traditional_media" ||
    raw === "independent_blog" ||
    raw === "tech_community" ||
    raw === "podcast_episodes"
    ? raw
    : undefined;
}

/**
 * PostgreSQL is the runtime source-directory authority: its rows add/retire operator-controlled
 * sources and carry lifecycle state. The embedded list remains only a cold-start/offline fallback
 * and supplies transport metadata PostgreSQL does not model yet (quality weight/read minutes).
 */
export function mergeDiscoverSourceDirectories(
  fallbackSources: readonly DiscoverSourceDef[],
  postgresSources: readonly DiscoverCatalogSourceDirectoryEntry[]
): DiscoverSourceDef[] {
  const merged = new Map<string, DiscoverSourceDef>();
  for (const source of fallbackSources) {
    merged.set(normalizeDiscoverDirectoryFeedKey(source.feedUrl), source);
  }
  for (const row of postgresSources) {
    const key = normalizeDiscoverDirectoryFeedKey(row.feed_url);
    const fallback = merged.get(key);
    // The database represents public indexes as curated lists. Keep their pinned
    // endpoint and parser when applying operator withdrawal and budget settings.
    if (fallback?.adapter === "publication_index") {
      merged.set(key, {
        ...fallback,
        isActive: fallback.isActive !== false && row.is_active !== false && row.is_withdrawn !== true,
        dailyCandidateBudget: Math.min(fallback.dailyCandidateBudget ?? 10, row.daily_candidate_budget || 10),
      });
      continue;
    }
    merged.set(key, {
      slug: fallback?.slug || row.slug,
      name: row.name || fallback?.name || row.slug,
      domain: (row.domain || fallback?.domain || "").trim().toLowerCase(),
      feedUrl: row.feed_url,
      topics: Array.isArray(row.topics) && row.topics.length > 0 ? row.topics : fallback?.topics || [],
      defaultAuthor: row.default_author || fallback?.defaultAuthor,
      kind: row.kind || fallback?.kind || "publisher",
      qualityWeight: fallback?.qualityWeight ?? row.quality_weight ?? 0.85,
      typicalReadMinutes: fallback?.typicalReadMinutes ?? row.typical_read_minutes ?? 10,
      adapter: discoverDirectoryAdapter(row.adapter || fallback?.adapter),
      sourceCategory: fallback?.sourceCategory === "substack" || rssOnly(row.domain) || rssOnly(row.feed_url)
        ? "substack" : discoverDirectoryCategory(row.source_category) || fallback?.sourceCategory,
      // PostgreSQL lifecycle can pause or retire a source, but it must not reactivate an embedded
      // source that failed validation. Reactivating a blocked fallback requires refreshing the
      // validated source contract, not merely mirroring an Edge-created database row.
      isActive: row.is_active !== false && row.is_withdrawn !== true && fallback?.isActive !== false,
      isLinkAggregator: fallback?.isLinkAggregator,
      dailyCandidateBudget: row.daily_candidate_budget || fallback?.dailyCandidateBudget,
      validationProvenance: fallback?.validationProvenance,
      termsUrl: fallback?.termsUrl,
      blockerNote: fallback?.blockerNote,
    });
  }
  return Array.from(merged.values()).filter((source) => source.feedUrl && source.domain);
}

export async function assessCatalogBatch(env: DiscoverEnv, boundedCandidates: DiscoverCatalogArticle[]) {
    let jevEnrichedCount = 0;
    let jevBatchRequestCount = 0;
    let jevInputTokens = 0;
    let jevOutputTokens = 0;
    let jevEstimatedCostUsd = 0;
    let jevLastError: string | null = null;
    assertDiscoverCandidateBudget(boundedCandidates.length);
    assertDiscoverProviderAllowed(DISCOVER_CONTRACT.soleDefaultPaidSku, {
      allowJevPaid: true,
    });
    const preloadedLedger = await readJevBudgetLedger(env);
    const batchResult = await classifyDiscoverArticleBatchWithJev(
      env,
      boundedCandidates.map((item) => ({
        title: item.title,
        summary: item.summary,
        source_name: item.source_name,
        source_domain: item.source_domain,
        content_kind: item.content_kind,
      })),
      {
        batchSize: DEFAULT_JEV_ARTICLE_BATCH_SIZE,
        concurrency: DEFAULT_JEV_BATCH_CONCURRENCY,
        preloadedLedger,
        skipBudgetWrite: true,
      }
    );

    jevBatchRequestCount = batchResult.requestCount;
    jevLastError = batchResult.lastError;
    jevInputTokens = batchResult.batchUsages.reduce((sum, usage) => sum + usage.input_tokens, 0);
    jevOutputTokens = batchResult.batchUsages.reduce((sum, usage) => sum + usage.output_tokens, 0);
    jevEstimatedCostUsd = estimateJevCostUsd(jevInputTokens);
    for (let idx = 0; idx < boundedCandidates.length; idx += 1) {
      const item = boundedCandidates[idx];
      const decision = batchResult.decisions[idx];
      if (!decision?.ok || decision.triageAction === "unassessed") {
        continue;
      }
      jevEnrichedCount += 1;
      item.jev_assessed = true;
      item.jev_intel_version = decision.intelVersion;
      item.jev_content_format = decision.contentFormat;
      item.jev_standalone_prob = decision.standaloneProbability ?? null;
      item.jev_timeliness_type = decision.timelinessType ?? null;
      item.jev_assessed_at = new Date().toISOString();
      item.jev_composite_score = decision.compositeScore ?? null;
      item.jev_triage_action = decision.triageAction;
      item.jev_evidence_level = decision.evidenceLevel ?? null;
      item.jev_evidence_hash = decision.evidenceHash ?? null;
      item.jev_answers = decision.answers ?? null;
      item.jev_primary_topic = decision.primaryTopic ?? null;
      item.jev_secondary_topics = decision.secondaryTopics;
      item.jev_input_tokens = decision.inputTokens;
      item.jev_output_tokens = decision.outputTokens;
      item.jev_estimated_cost_usd = decision.estimatedCostUsd;
      item.jev_request_correlation_id = decision.requestCorrelationId ?? null;
      item.jev_model_id = decision.modelId ?? null;
      if (decision.primaryTopic) {
        const mergedTopics = [
          decision.primaryTopic,
          ...decision.secondaryTopics,
          ...item.topics,
        ];
        item.topics = Array.from(new Set(mergedTopics)).slice(0, 5);
      }
    }

    if (batchResult.batchUsages.length > 0) {
      await recordJevUsageBatch(env, batchResult.batchUsages);
    }
    return { jevEnrichedCount, jevBatchRequestCount, jevInputTokens, jevOutputTokens, jevEstimatedCostUsd, jevLastError };
}

export function isRecentAssessment(item: DiscoverCatalogArticle) {
  const age = Date.now() - Date.parse(item.jev_assessed_at || "");
  return age >= 0 && age < 7 * 86400_000;
}

export async function refreshDiscoverCatalog(
  env: DiscoverEnv,
  ctx?: ExecutionContext,
  sources: readonly DiscoverSourceDef[] = CURATED_DISCOVER_SOURCES,
  options?: { dailyRunDate?: string; force?: boolean; enrichCovers?: boolean; isolated?: boolean; publisherFeedsOnly?: boolean; indexedOnly?: boolean; retrySlugs?: ReadonlySet<string> }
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
        if (stObj && !options?.isolated) {
          sourceStates = (await stObj.json()) as Record<string, SourceConditionalState>;
        }
      } catch {
        sourceStates = {};
      }
    }

    const scheduled = env.DISCOVER_AUTOMATIC_READING === "true" && !!options?.dailyRunDate && !options.isolated;
    const shouldReadPostgresDirectory = sources === CURATED_DISCOVER_SOURCES;
    const [lifecycleStates, postgresDirectory] = await Promise.all([
      fetchDiscoverCatalogSourceStates(env),
      shouldReadPostgresDirectory ? fetchDiscoverCatalogSourceDirectory(env) : Promise.resolve([]),
    ]);
    if ((options?.isolated || (scheduled && shouldReadPostgresDirectory)) && (!lifecycleStates.size || !postgresDirectory.length)) {
      throw new Error("free_refresh_directory_unavailable");
    }
    const directorySources = shouldReadPostgresDirectory
      ? mergeDiscoverSourceDirectories(sources, postgresDirectory)
      : sources;
    const activeSources: DiscoverSourceDef[] = [];
    const skippedInactiveSources: string[] = [];
    for (const src of directorySources) {
      if (options?.isolated && options.publisherFeedsOnly && src.validationProvenance !== PUBLISHER_FEED_AUDIT) continue;
      if (options?.isolated && options.indexedOnly && src.validationProvenance !== INDEX_AUDIT) continue;
      if (options?.isolated && options.retrySlugs && !options.retrySlugs.has(src.slug)) continue;
      const lifecycle = lifecycleStates.get(src.feedUrl.trim().replace(/\/+$/, "").toLowerCase());
      const lifecycleInactive = lifecycle ? lifecycle.is_active === false || lifecycle.is_withdrawn === true : false;
      if (src.isActive !== false && !lifecycleInactive && !withdrawn(src.domain) && (!scheduled || !shouldReadPostgresDirectory || !!lifecycle)) {
        activeSources.push(src);
      } else {
        skippedInactiveSources.push(src.slug);
      }
    }

    const sourceBudgetAllocations = allocateDiscoverSourceCandidateBudgets(activeSources, DISCOVER_CONTRACT.dailyCandidateMax, Math.floor(Date.parse(runDateUtc) / 86400_000) || 0);
    const budgetedActiveSources = activeSources.map((source) => ({
      ...source,
      dailyCandidateBudget: sourceBudgetAllocations.get(source.slug) ?? resolveDiscoverSourceItemBudget(source),
    }));
    const sourcesByDomain = new Map<string, typeof budgetedActiveSources>();
    for (const source of budgetedActiveSources) {
      if (!source.dailyCandidateBudget) continue;
      let domain = source.domain.toLowerCase();
      try {
        domain = new URL(source.feedUrl).hostname.replace(/^www\./, "").toLowerCase() || domain;
      } catch {
        // Keep the configured domain when the feed URL is malformed; fetchSingleFeed reports the failure.
      }
      const group = sourcesByDomain.get(domain) || [];
      group.push(source);
      sourcesByDomain.set(domain, group);
    }
    const domainGroups = Array.from(sourcesByDomain.values());
    const settled: Awaited<ReturnType<typeof fetchSingleFeed>>[] = [];
    for (let waveStart = 0; waveStart < domainGroups.length; waveStart += FEED_FETCH_DOMAIN_CONCURRENCY) {
      const wave = domainGroups.slice(waveStart, waveStart + FEED_FETCH_DOMAIN_CONCURRENCY);
      const waveResults = await Promise.all(
        wave.map(async (group) => {
          const groupResults: Awaited<ReturnType<typeof fetchSingleFeed>>[] = [];
          for (const source of group) {
            groupResults.push(await fetchSingleFeed(source, nowIso, sourceStates[source.slug]));
          }
          return groupResults;
        })
      );
      for (const groupResults of waveResults) {
        settled.push(...groupResults);
      }
    }

    const declarations = directorySources
      .filter(s => s.sourceCategory === "substack" || rssOnly(s.feedUrl))
      .map(s => s.domain);
    const observed = settled.flatMap(r => r.rssOnlyOrigins ?? []);
    const feedOnly = await rssOnlyOrigins(options?.isolated ? undefined : env.CONTENT_BUCKET, [...declarations, ...observed]);

    const byUrl = new Map<string, DiscoverCatalogArticle>();
    // Seed with prior legitimate items from sources that returned 304 or failed transiently
    const refreshedSourceSlugs = new Set<string>();
    for (const res of settled) {
      if (res.ok && !res.notModified && res.items.length > 0) {
        refreshedSourceSlugs.add(res.source.slug);
      }
    }
    const priorByUrl = new Map<string, DiscoverCatalogArticle>();
    const currentSlugs = new Set(activeSources.map(s => s.slug));
    for (const oldItem of priorItems) {
      if (!currentSlugs.has(oldItem.source_slug) ||
          isBlocklistedDomain(oldItem.canonical_url, env.EXTRACTION_DOMAIN_BLOCKLIST, env.EXTRACTION_BLOCKLIST_EXTRA) ||
          withdrawn(oldItem.source_domain) || withdrawn(new URL(oldItem.canonical_url).hostname) || isNonEssayDiscoverCandidate(oldItem)) {
        continue;
      }
      priorByUrl.set(oldItem.canonical_url, oldItem);
      if (!options?.isolated && !refreshedSourceSlugs.has(oldItem.source_slug)) {
        byUrl.set(oldItem.canonical_url, oldItem);
      }
    }

    let syncedSources = 0;
    const failedSources: string[] = [];
    const failures = new Map<string, string>();
    const nextSourceStates: Record<string, SourceConditionalState> = { ...sourceStates };

    for (const res of settled) {
      if (res.ok) {
        syncedSources += 1;
        nextSourceStates[res.source.slug] = {
          etag: res.etag ?? nextSourceStates[res.source.slug]?.etag,
          lastModified: res.lastModified ?? nextSourceStates[res.source.slug]?.lastModified,
          lastRunDate: runDateUtc,
          platformChecked: !res.notModified || nextSourceStates[res.source.slug]?.platformChecked === true,
        };
      } else {
        failedSources.push(res.source.slug);
        failures.set(res.source.slug, res.failure ?? "unavailable");
      }
      for (const item of res.items) {
        if (withdrawn(item.source_domain) || withdrawn(new URL(item.canonical_url).hostname)) continue;
        if (
          isBlocklistedDomain(
            item.canonical_url,
            env.EXTRACTION_DOMAIN_BLOCKLIST,
            env.EXTRACTION_BLOCKLIST_EXTRA
          ) ||
          isNonEssayDiscoverCandidate(item)
        ) {
          continue;
        }
        // A recurring URL can acquire a new title or a real excerpt. Reuse only
        // when the model would see the same public evidence, including carry-over.
        const priorAssessed = priorByUrl.get(item.canonical_url);
        // Sparse, unscored feeds can inherit their recovered description.
        // A revised title starts a new assessment without the old excerpt.
        const canCarrySummary = priorAssessed && priorAssessed.source_slug === item.source_slug &&
          priorAssessed.source_domain === item.source_domain &&
          (!priorAssessed.jev_assessed || priorAssessed.title === item.title);
        const summary = item.summary || (canCarrySummary ? priorAssessed.summary : item.summary);
        const canReusePriorJev =
          priorAssessed?.jev_assessed === true &&
          (!scheduled || isRecentAssessment(priorAssessed)) &&
          priorAssessed.jev_intel_version === JEV_ARTICLE_INTEL_VERSION &&
          priorAssessed.jev_triage_action !== "unassessed" &&
          Boolean(priorAssessed.jev_timeliness_type) &&
          await matchesCatalogJevEvidence({ ...item, summary }, priorAssessed);
        const normalizedIncomingCover = normalizeCoverImageUrl(item.cover_image_url);
        const priorCover = normalizeCoverImageUrl(priorAssessed?.cover_image_url);
        const retainedCover =
          normalizedIncomingCover ??
          (priorCover && !isLowResOrRejectedCoverUrl(priorCover, priorAssessed?.cover_image_width, priorAssessed?.cover_image_height)
            ? priorCover
            : null);
        const sameCoverAsPrior = Boolean(retainedCover && priorCover && retainedCover === priorCover);
        const coverDimensions = sameCoverAsPrior
          ? {
              cover_image_width: priorAssessed?.cover_image_width ?? null,
              cover_image_height: priorAssessed?.cover_image_height ?? null,
              cover_image_aspect_ratio: priorAssessed?.cover_image_aspect_ratio ?? null,
              cover_image_probed: priorAssessed?.cover_image_probed ?? false,
            }
          : {};
        const metadataEnrichmentCarry = priorAssessed
          ? {
              metadata_enrichment_state: priorAssessed.metadata_enrichment_state,
              metadata_enriched_at: priorAssessed.metadata_enriched_at,
              metadata_completed_at: priorAssessed.metadata_completed_at,
              metadata_next_retry_at: priorAssessed.metadata_next_retry_at ?? null,
              metadata_failure_reason: priorAssessed.metadata_failure_reason ?? null,
            }
          : {};
        // A recurring feed entry is only new discovery evidence, not authority to erase metadata
        // recovered asynchronously from the original article. Prefer fresh feed fields when present,
        // otherwise carry forward truthful recovered metadata alongside the enrichment state.
        const recoveredMetadataCarry = priorAssessed
          ? {
              summary,
              author_name:
                item.author_name && item.author_name !== item.source_name
                  ? item.author_name
                  : priorAssessed.author_name || item.author_name,
              published_at: item.published_at || priorAssessed.published_at,
              curation_at: item.curation_at || priorAssessed.curation_at || null,
              detected_language: item.detected_language || priorAssessed.detected_language,
              reading_time_minutes: item.reading_time_minutes || priorAssessed.reading_time_minutes,
              word_count: item.word_count || priorAssessed.word_count,
            }
          : {};
        const mergedItem: DiscoverCatalogArticle = canReusePriorJev && priorAssessed
          ? {
              ...item,
              cover_image_url: retainedCover,
              ...coverDimensions,
              ...metadataEnrichmentCarry,
              ...recoveredMetadataCarry,
              topics: priorAssessed.topics.length > 0 ? priorAssessed.topics : item.topics,
              jev_assessed: true,
              jev_intel_version: priorAssessed.jev_intel_version,
              jev_content_format: priorAssessed.jev_content_format,
              jev_standalone_prob: priorAssessed.jev_standalone_prob ?? null,
              jev_timeliness_type: priorAssessed.jev_timeliness_type ?? null,
              jev_assessed_at: priorAssessed.jev_assessed_at ?? null,
              jev_composite_score: priorAssessed.jev_composite_score,
              jev_triage_action: priorAssessed.jev_triage_action,
              jev_evidence_level: priorAssessed.jev_evidence_level ?? null,
              jev_evidence_hash: priorAssessed.jev_evidence_hash ?? null,
              jev_answers: priorAssessed.jev_answers ?? null,
              jev_primary_topic: priorAssessed.jev_primary_topic ?? null,
              jev_secondary_topics: priorAssessed.jev_secondary_topics ?? null,
              jev_input_tokens: priorAssessed.jev_input_tokens ?? null,
              jev_output_tokens: priorAssessed.jev_output_tokens ?? null,
              jev_estimated_cost_usd: priorAssessed.jev_estimated_cost_usd ?? null,
              jev_request_correlation_id: priorAssessed.jev_request_correlation_id ?? null,
              jev_model_id: priorAssessed.jev_model_id ?? null,
            }
          : {
              ...item,
              cover_image_url: retainedCover,
              ...coverDimensions,
              ...metadataEnrichmentCarry,
              ...recoveredMetadataCarry,
            };
        const existing = byUrl.get(item.canonical_url);
        if (!existing || mergedItem.quality_weight > existing.quality_weight) {
          byUrl.set(item.canonical_url, mergedItem);
        }
      }
    }

    const dailyCandidateCount = settled.reduce((sum, res) => sum + res.items.length, 0);
    const candidateBudget = assertDiscoverCandidateBudget(dailyCandidateCount);

    const sortTimestamp = (item: DiscoverCatalogArticle): number =>
      Date.parse(item.published_at || item.discovered_at || "") || 0;

    const items = Array.from(byUrl.values())
      .sort((a, b) => sortTimestamp(b) - sortTimestamp(a))
      .slice(0, MAX_CATALOG_ITEMS);

    // Full-catalog TypeSafe Jev Article Intelligence v2 pass via multi-item parallel-question batching.
    // Audits 100% of unassessed items (ZERO 24-item cap!) packing up to 10 articles per single Jev call
    // (~75 requests in waves of 8 for a 750-item cold catalog, ~$0.026 total; daily incremental syncs only
    // audit newly discovered URLs thanks to R2 `jev_assessed` + `jev_intel_version` persistence).
    const jevRouteMode = resolveJevTransport(env).mode;
    let jevEnrichedCount = 0;
    let jevBatchRequestCount = 0;
    let jevInputTokens = 0;
    let jevOutputTokens = 0;
    let jevEstimatedCostUsd = 0;
    let jevLastError: string | null = null;
    if (isJevConfigured(env) && items.length > 0) {
      const nowMsForPriority = Date.now();
      const emptyTopics = new Set<string>();
      const needsAssessment = new Set<DiscoverCatalogArticle>();
      for (const it of items) {
        if (!it.jev_assessed || it.jev_intel_version !== JEV_ARTICLE_INTEL_VERSION ||
            it.jev_triage_action === "unassessed" || !it.jev_timeliness_type ||
            (scheduled && (!isRecentAssessment(it) || !await matchesCatalogJevEvidence(it, it)))) {
          if (scheduled) it.jev_assessed = false;
          needsAssessment.add(it);
        }
      }
      const unassessedAll = [...needsAssessment]
        // Prioritize highest-visibility illustrated candidates in wave 1 so top Discover slots are
        // always audited first even if an external outage or monthly budget cap stops a later wave.
        .sort((a, b) => {
          if (scheduled) {
            const priority = (x: DiscoverCatalogArticle) => Number(x.content_kind === "article" &&
              (reviewedArticle(x.canonical_url) || firstPartyArticle(x.canonical_url, x.source_domain)));
            const priorityDiff = priority(b) - priority(a);
            if (priorityDiff) return priorityDiff;
          }
          const coverDiff =
            (hasQualifiedDiscoverCover(b) ? 1 : 0) - (hasQualifiedDiscoverCover(a) ? 1 : 0);
          if (coverDiff !== 0) return coverDiff;
          return (
            scoreArticleHybrid(b, nowMsForPriority, emptyTopics, null, 14) -
            scoreArticleHybrid(a, nowMsForPriority, emptyTopics, null, 14)
          );
        });

      if (unassessedAll.length > 0) {
        // Gate D / Issue #11 hard daily candidate ceiling (420-700 daily raw candidates)
        const boundedCandidates = unassessedAll.slice(0, DISCOVER_CONTRACT.dailyCandidateMax);
        ({ jevEnrichedCount, jevBatchRequestCount, jevInputTokens, jevOutputTokens, jevEstimatedCostUsd, jevLastError } = await assessCatalogBatch(env, boundedCandidates));
      }
    }

    // Feed-only sources still replicate their metadata. Only schedule
    // article-page work for recommendations that can use the result.
    const enrichmentItems = items.filter(item => !rssOnlyItem(item, feedOnly) &&
      (!scheduled || item.content_kind !== "article" || isAcceptedReading(item)));
    const shouldEnrichMetadata = options?.enrichCovers === true ||
      (options?.enrichCovers !== false && Boolean(env.CONTENT_BUCKET) && activeSources.length >= 4);
    const preparedMetadataTasks = shouldEnrichMetadata && enrichmentItems.length
      ? await prepareDiscoverMetadataTasks(env, enrichmentItems.filter(i => !isIndexedDomain(i.source_domain)), runDateUtc, ctx)
      : null;

    // Publisher Brand Registry V2 proactive pre-build (ADR-0021 Path A):
    // Immediately after Jev triage, collect unique source_domains across Discover-eligible / JEV-vetted
    // items (`jev_triage_action !== "suppress_from_discover"`), hydrate existing R2 brand assets onto
    // catalog items, and enqueue `kind: "publisher_brand_enrich"` for domains missing logo or chromatic color.
    if (!options?.isolated && items.length > 0 && (env.CONTENT_BUCKET || env.IMPORT_QUEUE)) {
      const vettedDomains = new Map<string, string | null>();
      for (const it of enrichmentItems) {
        if (it.jev_triage_action === "suppress_from_discover") continue;
        const dom = normalizePublisherDomain(it.source_domain);
        if (!dom) continue;
        if (!vettedDomains.has(dom)) {
          vettedDomains.set(dom, it.source_name?.trim() || null);
        }
      }

      if (vettedDomains.size > 0) {
        const domainList = Array.from(vettedDomains.keys());
        const brandBatch = env.CONTENT_BUCKET
          ? await lookupPublisherBrandBatch(env, domainList)
          : new Map();

        for (const it of enrichmentItems) {
          if (it.jev_triage_action === "suppress_from_discover") continue;
          const dom = normalizePublisherDomain(it.source_domain);
          if (!dom) continue;
          const brandRec = brandBatch.get(dom);
          if (brandRec) {
            const summary = resolvePublisherBrandSummaryForCard(brandRec, null, env);
            it.publisher_site_name = summary.publisher_site_name;
            it.publisher_brand_color = summary.publisher_brand_color;
            it.publisher_dark_surface_color = summary.publisher_dark_surface_color;
            it.publisher_logo_url = summary.publisher_logo_url;
            it.publisher_logo_dark_url = summary.publisher_logo_dark_url;
            it.publisher_logo_svg_url = summary.publisher_logo_svg_url;
            it.publisher_icon_url = summary.publisher_icon_url;
          }
        }

        if (env.IMPORT_QUEUE && isPublisherBrandEnrichmentConfigured(env)) {
          const domainsToEnqueue = domainList.filter((dom) =>
            !isFeedOnlyPublisher(dom) && needsPublisherBrandEnrichment(brandBatch.get(dom))
          );

          if (domainsToEnqueue.length > 0) {
            const enqueueBrandAll = Promise.all(
              domainsToEnqueue.map((dom) =>
                enqueuePublisherBrandEnrichJob(
                  env,
                  {
                    domain: dom,
                    siteName: vettedDomains.get(dom) ?? null,
                    trigger: "discover_refresh",
                  },
                  ctx
                ).catch(() => {})
              )
            );
            if (ctx && typeof ctx.waitUntil === "function") {
              ctx.waitUntil(enqueueBrandAll);
            } else {
              await enqueueBrandAll;
            }
          }
        }
      }
    }

    // Author Registry V2 pre-enrichment during Discover refresh (metadata/avatar/bibliography only;
    // preserves Discover V2 zero-background-translation/summary/TTS/STT/paid-search invariants).
    if (!options?.isolated && items.length > 0 && (env.CONTENT_BUCKET || env.IMPORT_QUEUE)) {
      const uniqueAuthorEntries: Array<{
        mapKey: string;
        domain: string;
        authorName: string;
        articleUrl: string;
      }> = [];
      const seenAuthorKeys = new Set<string>();
      for (const it of enrichmentItems) {
        if (!isEnrichableDiscoverAuthor(it.author_name, it.source_domain)) continue;
        const dom = normalizeRegistryDomain(it.source_domain);
        const slug = normalizeAuthorKeySlug(it.author_name);
        if (!dom || !slug) continue;
        const mapKey = `${dom}::${slug}`;
        if (seenAuthorKeys.has(mapKey)) continue;
        seenAuthorKeys.add(mapKey);
        uniqueAuthorEntries.push({
          mapKey,
          domain: dom,
          authorName: it.author_name.trim(),
          articleUrl: it.canonical_url,
        });
        if (uniqueAuthorEntries.length >= 60) break;
      }

      const registryBatch = env.CONTENT_BUCKET
        ? await lookupAuthorRegistryBatch(
            env,
            uniqueAuthorEntries.map((e) => ({ domain: e.domain, authorName: e.authorName }))
          )
        : new Map();

      for (const it of enrichmentItems) {
        const dom = normalizeRegistryDomain(it.source_domain);
        const slug = normalizeAuthorKeySlug(it.author_name);
        if (!dom || !slug) continue;
        const hit = registryBatch.get(`${dom}::${slug}`);
        if (hit?.hit && hit.record) {
          it.author_id = hit.record.author_id;
          it.author_avatar_url = resolvePublicAvatarUrl(hit.record, null, env);
        }
      }

      if (env.IMPORT_QUEUE) {
        const toEnqueue = uniqueAuthorEntries
          .filter((entry) => {
            if (isFeedOnlyPublisher(entry.domain)) return false;
            const hit = registryBatch.get(entry.mapKey);
            return (
              !hit?.hit ||
              hit.isStale ||
              !hit.record?.avatar_source_url
            );
          })
          .slice(0, 40);

        if (toEnqueue.length > 0) {
          const enqueueAll = Promise.all(
            toEnqueue.map((entry) =>
              enqueueAuthorEnrichJob(
                env,
                {
                  domain: entry.domain,
                  authorName: entry.authorName,
                  articleUrl: entry.articleUrl,
                  trigger: "discover_refresh",
                },
                ctx
              ).catch(() => {})
            )
          );
          if (ctx && typeof ctx.waitUntil === "function") {
            ctx.waitUntil(enqueueAll);
          } else {
            await enqueueAll;
          }
        }
      }
    }

    const jevTotalAssessedCount = items.filter(
      (it) => it.jev_assessed === true && it.jev_triage_action !== "unassessed"
    ).length;
    const xworkmindItemCount = items.filter((it) => it.source_slug === "xworkmind-overseas").length;
    const podcastItemCount = items.filter((it) => it.content_kind === "podcast_episode").length;

    const snapshot: DiscoverCatalogSnapshot = {
      version: 1,
      generated_at: nowIso,
      run_completed_at: scheduled ? new Date().toISOString() : nowIso,
      daily_run_date: runDateUtc,
      ...(scheduled ? { collection_only: true } : {}),
      cadence_hours: DISCOVER_CADENCE_HOURS,
      source_count: activeSources.length,
      synced_sources: syncedSources,
      skipped_inactive_sources: skippedInactiveSources,
      failed_sources: failedSources,
      source_failures: Object.fromEntries(failures),
      item_count: items.length,
      daily_candidate_count: candidateBudget.candidateCount,
      daily_candidate_within_target_band: candidateBudget.withinTargetBand,
      xworkmind_item_count: xworkmindItemCount,
      podcast_item_count: podcastItemCount,
      jev_route_mode: jevRouteMode,
      jev_enriched_count: jevEnrichedCount,
      jev_total_assessed_count: jevTotalAssessedCount,
      jev_batch_request_count: jevBatchRequestCount,
      jev_input_tokens: jevInputTokens,
      jev_output_tokens: jevOutputTokens,
      jev_estimated_cost_usd: jevEstimatedCostUsd,
      jev_last_error: jevLastError,
      items,
    };

    if (options?.isolated) return snapshot;
    if (items.length > 0) {
      if (env.CONTENT_BUCKET) {
        const pgSyncMessage = {
          sync_key: `full:${runDateUtc}`,
          run_date: runDateUtc,
          run: discoverCatalogRunPayload(snapshot),
        };
        // Prepare the durable PostgreSQL outbox before publishing the serving snapshot or daily-run
        // marker. If this write fails, the run must fail visibly instead of silently losing articles
        // that may rotate out before the next daily crawl.
        const preparedPgSyncPayload = isDiscoverCatalogPgSyncConfigured(env)
          ? await prepareDiscoverCatalogPgSyncOutbox(env, pgSyncMessage, items)
          : null;
        if (isDiscoverCatalogPgSyncConfigured(env) && !preparedPgSyncPayload) {
          throw new Error("discover_catalog_pg_sync_outbox_write_failed");
        }

        // Publication order is deliberate. A source validator must never point
        // to an unpublished catalog. The completion marker is the last commit.
        const metadata = { httpMetadata: { contentType: "application/json; charset=utf-8" } };
        await env.CONTENT_BUCKET.put(CATALOG_R2_KEY, JSON.stringify(snapshot), metadata);
        await env.CONTENT_BUCKET.put(SOURCE_STATE_R2_KEY, JSON.stringify(nextSourceStates), metadata);
        if (!scheduled && env.IMPORT_QUEUE && items.some(i => reviewedArticle(i.canonical_url))) {
          await env.IMPORT_QUEUE.send({ kind: "discover_reading" });
        }
        if (preparedMetadataTasks) await preparedMetadataTasks.send();
        if (preparedPgSyncPayload) {
          // The independent outbox reconciler republishes on a queue failure.
          await enqueueDiscoverCatalogPgSync(env, pgSyncMessage, { preparedPayload: preparedPgSyncPayload });
        }
        const { items: _items, ...stats } = snapshot;
        await env.CONTENT_BUCKET.put(dailyRunMarkerKey(runDateUtc), JSON.stringify({
          ...stats, run_date: runDateUtc, completed_at: snapshot.run_completed_at,
          zero_background_ai: {
            translation_calls: 0, summary_calls: 0, tts_calls: 0, stt_calls: 0,
            embedding_calls: 0, google_ranking_calls: 0, paid_search_calls: 0, paid_x_api_calls: 0,
          },
        }), metadata);
      }
      inMemoryCatalog = { snapshot, loadedAt: Date.now() };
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
        skipped_inactive_count: skippedInactiveSources.length,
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

  if (env.DISCOVER_AUTOMATIC_READING === "true") {
    // Never let a client cache miss or pull-to-refresh start a paid cycle.
    const current = await publishedReading(env);
    if (!current) throw new Error("discover_catalog_unavailable");
    return { snapshot: current, cacheStatus: current.automated ? "HIT" : "STALE" };
  }

  if (mode === "default" && inMemoryCatalog) {
    const age = now - inMemoryCatalog.loadedAt;
    if (age < CATALOG_TTL_MS && inMemoryCatalog.snapshot.items.length > 0) {
      return { snapshot: inMemoryCatalog.snapshot, cacheStatus: "HIT" };
    }
  }

  // On user pull-to-refresh (`refresh=1`), bypass isolate memory and reload the latest R2 snapshot
  // (~40ms). Stale snapshots remain serve-only: interactive reads must never fan out into a full
  // upstream catalog crawl or repeat Jev work outside the daily cron/authorized force-sync path.
  if (mode !== "force_sync" && env.CONTENT_BUCKET) {
    try {
      const obj = await env.CONTENT_BUCKET.get(CATALOG_R2_KEY);
      if (obj) {
        const parsed = (await obj.json()) as DiscoverCatalogSnapshot;
        if (parsed && Array.isArray(parsed.items) && parsed.items.length > 0) {
          const generatedMs = Date.parse(parsed.generated_at) || 0;
          inMemoryCatalog = { snapshot: parsed, loadedAt: generatedMs || now };
          const isFresh = now - generatedMs < CATALOG_TTL_MS;
          return { snapshot: parsed, cacheStatus: isFresh ? "HIT" : "STALE" };
        }
      }
    } catch {
      // Fall through to live hydration
    }
  }

  if (mode !== "force_sync" && inMemoryCatalog && inMemoryCatalog.snapshot.items.length > 0) {
    return { snapshot: inMemoryCatalog.snapshot, cacheStatus: "STALE" };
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
    undo_not_interested: 0,
  };
  const applyDelta = (sourceRecord: UserSignalRecord, delta: number): void => {
    for (const rawTopic of sourceRecord.topics || []) {
      const topic = rawTopic.trim().toLowerCase();
      if (!topic) continue;
      const prev = profile.topic_weights[topic] ?? 0;
      profile.topic_weights[topic] = Math.max(-5, Math.min(8, Number((prev + delta).toFixed(2))));
    }
    if (sourceRecord.source_domain) {
      const dom = sourceRecord.source_domain.trim().toLowerCase();
      const prev = profile.source_weights[dom] ?? 0;
      profile.source_weights[dom] = Math.max(-4, Math.min(6, Number((prev + delta * 0.6).toFixed(2))));
    }
  };

  if (record.signal === "undo_not_interested") {
    profile.dismissed_urls = profile.dismissed_urls.filter((url) => url !== record.item_url);
    const negativeIndex = profile.recent_signals.findIndex(
      (candidate, index) =>
        index > 0 &&
        candidate.item_url === record.item_url &&
        (candidate.signal === "dismiss" || candidate.signal === "thumbs_down")
    );
    const originalNegative = negativeIndex >= 0 ? profile.recent_signals[negativeIndex] : null;
    if (negativeIndex >= 0) {
      profile.recent_signals.splice(negativeIndex, 1);
    }
    const reversalRecord = originalNegative || { ...record, signal: "dismiss" as const };
    applyDelta(reversalRecord, -(deltaBySignal[reversalRecord.signal] ?? 0));
    return profile;
  }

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

  applyDelta(record, delta);

  return profile;
}

export function applyPublisherDiversityCap<T extends { source_domain: string }>(
  ranked: T[],
  limit: number,
  maxPerPublisher: number = PUBLISHER_DIVERSITY_CAP,
  initialCounts?: Map<string, number>
): T[] {
  const counts = new Map<string, number>(initialCounts || []);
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

const JEV_TIMELINESS_HALF_LIFE_DAYS: Record<string, number> = {
  breaking_news: 2,
  timely_discussion: 21,
  evergreen_deep: 1095,
};

function scoreArticleHybrid(
  item: DiscoverCatalogArticle,
  nowMs: number,
  preferredTopics: Set<string>,
  profile: UserSignalProfile | null,
  halfLifeDays: number = 10
): number {
  const pubMs = Date.parse(item.published_at || item.discovered_at || "") || nowMs;
  const ageDays = Math.max(0, (nowMs - pubMs) / (1000 * 60 * 60 * 24));
  const timelinessHalfLifeDays =
    JEV_TIMELINESS_HALF_LIFE_DAYS[item.jev_timeliness_type || "timely_discussion"] ||
    JEV_TIMELINESS_HALF_LIFE_DAYS.timely_discussion;
  const effectiveHalfLifeDays = item.jev_timeliness_type
    ? timelinessHalfLifeDays
    : halfLifeDays;
  const evergreenFloor = item.jev_timeliness_type === "evergreen_deep" ? 0.65 : 0;
  const rawFreshness = Math.max(
    evergreenFloor,
    Math.exp((-Math.log(2) * ageDays) / effectiveHalfLifeDays)
  );
  // Items without an honest publisher `published_at` timestamp (e.g. ranking scrapes) cap at 0.75
  // freshness so they cannot artificially outrank freshly published dated essays.
  const freshness = item.published_at ? rawFreshness : Math.min(0.75, rawFreshness);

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
  const isJevVerified =
    item.jev_assessed === true &&
    typeof item.jev_composite_score === "number" &&
    item.jev_triage_action !== "unassessed";
  // Fix unassessed score inversion: unassessed items get a conservative scaled prior (`quality_weight * 0.72`)
  // so Jev-verified substantive articles reliably outrank unassessed candidates while preserving source order.
  const effectiveQuality = isJevVerified
    ? item.jev_composite_score! * 0.72 + item.quality_weight * 0.28
    : item.quality_weight * 0.72;
  const downrankFactor =
    item.jev_triage_action === "downrank"
      ? 0.45
      : item.jev_triage_action === "uncertain"
        ? 0.82
        : 1.0;
  const rawScore =
    (effectiveQuality * 0.45 + freshness * 0.35 + topicBoost * 0.25 + sourceAffinity + mediaBonus) *
    downrankFactor;
  return Number(Math.max(0.01, rawScore).toFixed(4));
}

function isEnrichableDiscoverAuthor(authorName: string | null | undefined, domain: string): boolean {
  const clean = (authorName || "").trim();
  if (!clean || clean.length < 2) return false;
  const lower = clean.toLowerCase();
  if (
    lower === "unknown" ||
    lower === "editor" ||
    lower === "editors" ||
    lower === "staff" ||
    lower === "editorial" ||
    lower === "staff writer" ||
    lower === "newsroom" ||
    lower.includes(".")
  ) {
    return false;
  }
  const cleanDom = normalizeRegistryDomain(domain);
  const domCore = (cleanDom.split(".")[0] || "").replace(/[^a-z0-9]/g, "");
  const compactName = lower.replace(/^the\s+/i, "").replace(/[^a-z0-9]/g, "");
  if (domCore.length >= 4 && compactName === domCore) {
    return false;
  }
  return true;
}

async function hydrateDiscoverCardsWithAuthorRegistry(
  cards: DiscoverCard[],
  env: DiscoverEnv,
  requestUrl: string,
  ctx?: ExecutionContext,
  options: { enqueueMissing?: boolean; maxEnqueue?: number } = {}
): Promise<void> {
  if (cards.length === 0) return;

  const pairs = cards
    .filter((c) => Boolean(c.author_name?.trim()) && Boolean(c.source_domain?.trim()))
    .map((c) => ({ domain: c.source_domain, authorName: c.author_name }));

  const batchMap = env.CONTENT_BUCKET ? await lookupAuthorRegistryBatch(env, pairs) : new Map();
  const pendingEnrichJobs: Array<{
    authorId: string;
    domain: string;
    authorName: string;
    articleUrl: string;
  }> = [];
  const seenPending = new Set<string>();
  const maxEnqueue = options.maxEnqueue ?? 8;

  for (const card of cards) {
    const dom = normalizeRegistryDomain(card.source_domain);
    const authorName = (card.author_name || "").trim();
    const slug = normalizeAuthorKeySlug(authorName);
    const mapKey = dom && slug ? `${dom}::${slug}` : "";
    const lookup = mapKey ? batchMap.get(mapKey) : undefined;

    let resolvedAuthorId: string | null = card.primary_author_id ?? null;
    let resolvedAvatarUrl: string | null = card.author_avatar_url ?? null;

    if (lookup?.hit && lookup.record) {
      resolvedAuthorId = lookup.record.author_id;
      resolvedAvatarUrl = resolvePublicAvatarUrl(lookup.record, requestUrl, env);
    } else if (dom && authorName) {
      resolvedAuthorId =
        resolvedAuthorId || (await computeCompositeAuthorId(dom, authorName, false));
    }

    card.primary_author_id = resolvedAuthorId;
    card.author_avatar_url = resolvedAvatarUrl;
    if (Array.isArray(card.authors) && card.authors.length > 0) {
      card.authors[0] = {
        ...card.authors[0],
        author_id: resolvedAuthorId,
        avatar_url: resolvedAvatarUrl,
      };
    }

    if (
      options.enqueueMissing &&
      env.IMPORT_QUEUE &&
      mapKey &&
      pendingEnrichJobs.length < maxEnqueue &&
      !seenPending.has(mapKey) &&
      !isFeedOnlyPublisher(dom) &&
      isEnrichableDiscoverAuthor(authorName, dom) &&
      (!lookup?.hit || lookup.isStale || !lookup.record?.avatar_source_url)
    ) {
      seenPending.add(mapKey);
      pendingEnrichJobs.push({
        authorId: resolvedAuthorId || "",
        domain: dom,
        authorName,
        articleUrl: card.canonical_url,
      });
    }
  }

  if (pendingEnrichJobs.length > 0 && env.IMPORT_QUEUE) {
    const enqueueTask = Promise.all(
      pendingEnrichJobs.map((job) =>
        enqueueAuthorEnrichJob(
          env,
          {
            authorId: job.authorId || undefined,
            domain: job.domain,
            authorName: job.authorName,
            articleUrl: job.articleUrl,
            trigger: "discover_feed",
          },
          ctx
        ).catch(() => {})
      )
    );
    if (ctx && typeof ctx.waitUntil === "function") {
      ctx.waitUntil(enqueueTask);
    } else {
      await enqueueTask;
    }
  }
}

export async function hydrateDiscoverCardsWithPublisherBrandRegistry(
  cards: DiscoverCard[],
  env: DiscoverEnv,
  requestUrl: string,
  ctx?: ExecutionContext,
  options: { enqueueMissing?: boolean; maxEnqueue?: number } = {}
): Promise<void> {
  if (cards.length === 0) return;

  const domainSiteNames = new Map<string, string | null>();
  for (const card of cards) {
    const dom = normalizePublisherDomain(card.source_domain);
    if (!dom) continue;
    if (!domainSiteNames.has(dom)) {
      domainSiteNames.set(dom, card.source_name?.trim() || null);
    }
  }
  if (domainSiteNames.size === 0) return;

  const brandMap = env.CONTENT_BUCKET
    ? await lookupPublisherBrandBatch(env, Array.from(domainSiteNames.keys()))
    : new Map();

  const pendingBrandDomains: Array<{ domain: string; siteName: string | null }> = [];
  const seenPending = new Set<string>();
  const maxEnqueue = options.maxEnqueue ?? 12;

  for (const card of cards) {
    const dom = normalizePublisherDomain(card.source_domain);
    if (!dom) continue;
    const brandRec = brandMap.get(dom);
    if (brandRec) {
      const summary = resolvePublisherBrandSummaryForCard(brandRec, requestUrl, env);
      card.publisher_site_name = summary.publisher_site_name;
      card.publisher_brand_color = summary.publisher_brand_color;
      card.publisher_dark_surface_color = summary.publisher_dark_surface_color;
      card.publisher_logo_url = summary.publisher_logo_url;
      card.publisher_logo_dark_url = summary.publisher_logo_dark_url;
      card.publisher_logo_svg_url = summary.publisher_logo_svg_url;
      card.publisher_icon_url = summary.publisher_icon_url;
    }

    if (
      options.enqueueMissing &&
      env.IMPORT_QUEUE &&
      isPublisherBrandEnrichmentConfigured(env) &&
      pendingBrandDomains.length < maxEnqueue &&
      !seenPending.has(dom) &&
      !isFeedOnlyPublisher(dom) &&
      needsPublisherBrandEnrichment(brandRec)
    ) {
      seenPending.add(dom);
      pendingBrandDomains.push({
        domain: dom,
        siteName: domainSiteNames.get(dom) ?? null,
      });
    }
  }

  if (pendingBrandDomains.length > 0 && env.IMPORT_QUEUE) {
    const enqueueTask = Promise.all(
      pendingBrandDomains.map((entry) =>
        enqueuePublisherBrandEnrichJob(
          env,
          {
            domain: entry.domain,
            siteName: entry.siteName,
            trigger: "discover_feed",
          },
          ctx
        ).catch(() => {})
      )
    );
    if (ctx && typeof ctx.waitUntil === "function") {
      ctx.waitUntil(enqueueTask);
    } else {
      await enqueueTask;
    }
  }
}

function toDiscoverCard(
  item: DiscoverCatalogArticle,
  score: number,
  reasonType: string,
  reasonLabel: string,
  savedSet: Set<string>
): DiscoverCard {
  const normalizedCover = normalizeCoverImageUrl(item.cover_image_url);
  const effectiveCover =
    normalizedCover && !isLowResOrRejectedCoverUrl(normalizedCover, item.cover_image_width, item.cover_image_height)
      ? normalizedCover
      : null;
  const inferredHints = effectiveCover ? parseUrlDimensionHints(effectiveCover) : { width: null, height: null };
  const coverW = item.cover_image_width ?? inferredHints.width ?? null;
  const coverH = item.cover_image_height ?? inferredHints.height ?? null;
  const coverRatio =
    item.cover_image_aspect_ratio ??
    (coverW && coverH && coverH > 0 ? Number((coverW / coverH).toFixed(3)) : null);

  return {
    id: item.id,
    article_id: item.id,
    catalog_item_id: item.id,
    canonical_url: item.canonical_url,
    url: item.canonical_url,
    title: item.title,
    summary: item.summary,
    authors: [
      {
        name: item.author_name,
        slug: item.author_slug,
        ...(item.author_id !== undefined ? { author_id: item.author_id } : {}),
        ...(item.author_avatar_url !== undefined ? { avatar_url: item.author_avatar_url } : {}),
      },
    ],
    author_name: item.author_name,
    primary_author_id: item.author_id ?? null,
    author_avatar_url: item.author_avatar_url ?? null,
    source_name: item.source_name,
    source_domain: item.source_domain,
    ...(item.publisher_site_name !== undefined
      ? { publisher_site_name: item.publisher_site_name }
      : {}),
    ...(item.publisher_brand_color !== undefined
      ? { publisher_brand_color: item.publisher_brand_color }
      : {}),
    ...(item.publisher_dark_surface_color !== undefined
      ? { publisher_dark_surface_color: item.publisher_dark_surface_color }
      : {}),
    ...(item.publisher_logo_url !== undefined
      ? { publisher_logo_url: item.publisher_logo_url }
      : {}),
    ...(item.publisher_logo_dark_url !== undefined
      ? { publisher_logo_dark_url: item.publisher_logo_dark_url }
      : {}),
    ...(item.publisher_logo_svg_url !== undefined
      ? { publisher_logo_svg_url: item.publisher_logo_svg_url }
      : {}),
    ...(item.publisher_icon_url !== undefined
      ? { publisher_icon_url: item.publisher_icon_url }
      : {}),
    cover_image_url: effectiveCover,
    ...(coverW ? { cover_image_width: coverW } : {}),
    ...(coverH ? { cover_image_height: coverH } : {}),
    ...(coverRatio ? { cover_image_aspect_ratio: coverRatio } : {}),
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
  const baseEligible = catalogItems.filter(
    (item) =>
      item.jev_triage_action !== "suppress_from_discover" &&
      !isNonEssayDiscoverCandidate(item) &&
      !dismissed.has(item.canonical_url) &&
      !(options.excludeUrls?.has(item.canonical_url) ?? false)
  );
  // Fail-closed Discover Jev gate: once the catalog has sufficient Jev-audited items (>= 10),
  // gate Discover sections to Jev-audited items so unaudited items never silently leak onto the feed.
  // Falls back gracefully only when Jev is unconfigured or in small synthetic test snapshots.
  const jevAuditedEligible = baseEligible.filter(
    (item) => item.jev_assessed === true && item.jev_triage_action !== "unassessed"
  );
  const auditGated = jevAuditedEligible.length >= 10 ? jevAuditedEligible : baseEligible;

  // Cover quality is a presentation enhancement, not an article-quality gate. Issue #11's production
  // regression showed this filter silently excluded NYT/WSJ/Bloomberg/Reuters originals merely because
  // asynchronous metadata completion had not recovered their real covers yet. Text cards remain eligible;
  // image-first layouts may independently prefer illustrated cards without suppressing the article.
  const eligible = auditGated;

  let filtered: DiscoverCatalogArticle[] = eligible;
  let halfLifeDays = 10;
  let reasonType = "editorial_pick";
  let reasonLabel = "Editorial pick";

  switch (section) {
    case "top_picks": {
      const cleanTop = eligible.filter((i) => i.jev_triage_action !== "downrank");
      filtered = cleanTop.length >= 6 ? cleanTop : eligible;
      halfLifeDays = 14;
      reasonType = "editorial_pick";
      reasonLabel = "Top editorial pick";
      break;
    }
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
      const textEligible = eligible.filter(
        (i) => !isVideoOnlyUrl(i.canonical_url) && i.content_kind !== "podcast_episode"
      );
      const pool = textEligible.length > 0 ? textEligible : eligible;
      const longForm = pool.filter((i) => i.reading_time_minutes >= 10);
      filtered = longForm.length >= 4 ? longForm : pool;
      halfLifeDays = 30;
      reasonType = "timeless_classic";
      reasonLabel = "Deep long-form essay";
      break;
    }
    case "five_min_reads": {
      const textEligible = eligible.filter(
        (i) => !isVideoOnlyUrl(i.canonical_url) && i.content_kind !== "podcast_episode"
      );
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
      filtered = eligible.filter(i => isRecentPublication(i, options.nowMs));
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
      if (hasQualifiedDiscoverCover(item)) {
        score += 0.08;
      }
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
    .filter(
      (item) =>
        item.jev_triage_action !== "suppress_from_discover" &&
        !isNonEssayDiscoverCandidate(item) &&
        (!queryCanonical || item.canonical_url !== queryCanonical)
    )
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

  const readableItems = snapshot.items.filter(await readingFilter(env, snapshot));
  const savedSet = new Set(profile?.saved_urls || []);
  const nowMs = Date.now();
  const randomEntropy = crypto.getRandomValues(new Uint32Array(1))[0] & 0x7fffffff;
  const refreshSeed = userPullRefresh ? (nowMs ^ randomEntropy) : null;
  let rankingEngine: RankingEngineName = "sql_rules_hybrid";

  // Discover V2 (2026-12-09): Google Ranking API is permanently REMOVED from Discover.
  // Optional selective personalized rerank via TypeSafe Jev runs ONLY when opted in,
  // budgeted, and user has explicit topics — using a SINGLE batched System One request for the shortlist.
  let jevScoreMap: Map<string, number> | null = null;
  let jevRejectedUrls: Set<string> | null = null;
  if (readableItems.length > 0 && preferredTopics.size > 0) {
    const rawForYouPool = buildSectionItems("for_you", readableItems, {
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
      jevScoreMap = rerankRes.scores ?? new Map<string, number>();
      jevRejectedUrls = rerankRes.rejectedIds ?? new Set<string>();
    }
  }

  const sections: DiscoverSectionPayload[] = [];
  const usedInFeed = new Set<string>();

  for (const slug of VALID_DISCOVER_SECTIONS) {
    const meta = SECTION_METADATA[slug];
    const scoredPool = buildSectionItems(slug, readableItems, {
      nowMs,
      preferredTopics,
      profile,
    });
    // Prevent the same article from recurring across multiple sections whenever the catalog has
    // enough distinct qualified alternatives. Keep the unfiltered pool for sparse-catalog backfill.
    const scoredRaw =
      slug === "top_picks"
        ? scoredPool
        : scoredPool.filter((entry) => !usedInFeed.has(entry.item.canonical_url));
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
      slug === "for_you" && jevScoreMap
        ? scoredWithExploration
            .filter((entry) => !jevRejectedUrls?.has(entry.item.canonical_url))
            .map((entry) => {
              const jevScore = jevScoreMap!.get(entry.item.canonical_url);
              // Score-backed boost (never a blind positive floor for low-relevance items)
              const jevBoost =
                jevScore !== undefined && jevScore >= 0.45
                  ? Number(((jevScore - 0.35) * 1.4).toFixed(4))
                  : jevScore !== undefined
                    ? -0.25
                    : 0;
              return { ...entry, score: Number(Math.max(0.01, entry.score + jevBoost).toFixed(4)) };
            })
            .sort((a, b) => b.score - a.score)
        : scoredWithExploration;

    const domainCap = slug === "top_picks" ? 1 : PUBLISHER_DIVERSITY_CAP;
    let diversified = applyPublisherDiversityCap(
      scored.map((s) => ({ ...s, source_domain: s.item.source_domain })),
      limitPerSection,
      domainCap
    );

    // Cross-section dedupe is strict whenever the catalog has enough distinct qualified items.
    // In small/bootstrapping catalogs, backfill only up to the minimum visible row size so a
    // section does not disappear solely because earlier sections consumed the entire corpus.
    // Production-scale catalogs keep their long tail and therefore normally emit zero duplicates.
    const minimumVisibleCards = Math.min(4, limitPerSection);
    if (diversified.length < minimumVisibleCards) {
      const alreadyInSection = new Set(diversified.map((entry) => entry.item.canonical_url));
      const initialDomainCounts = new Map<string, number>();
      for (const entry of diversified) {
        const domain = entry.item.source_domain.toLowerCase();
        initialDomainCounts.set(domain, (initialDomainCounts.get(domain) ?? 0) + 1);
      }
      const backfill = applyPublisherDiversityCap(
        scoredPool
          .filter((entry) => !alreadyInSection.has(entry.item.canonical_url) && !jevRejectedUrls?.has(entry.item.canonical_url))
          .map((entry) => ({ ...entry, source_domain: entry.item.source_domain })),
        minimumVisibleCards - diversified.length,
        domainCap,
        initialDomainCounts
      );
      diversified = [...diversified, ...backfill];
    }

    for (const entry of diversified) {
      usedInFeed.add(entry.item.canonical_url);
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

  // Fast R2-only Author & Publisher Brand Registry hydration across all visible Discover cards (<100ms, non-blocking enqueue)
  const allVisibleCards = sections.flatMap((sec) => sec.cards);
  await Promise.all([
    hydrateDiscoverCardsWithAuthorRegistry(allVisibleCards, env, request.url, ctx, {
      enqueueMissing: true,
      maxEnqueue: 8,
    }),
    hydrateDiscoverCardsWithPublisherBrandRegistry(allVisibleCards, env, request.url, ctx, {
      enqueueMissing: true,
      maxEnqueue: 12,
    }),
  ]);

  const availableTopics = Array.from(
    new Set(readableItems.flatMap((item) => item.topics))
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
      catalog_item_count: readableItems.length,
      latency_ms: Date.now() - startedAt,
    },
    ctx
  );

  const cacheControl =
    env.DISCOVER_PUBLIC_READING === "true" || userPullRefresh || forceCatalogSync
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
      source_count: env.DISCOVER_PUBLIC_READING === "true" ? new Set(readableItems.map(i => i.source_slug)).size : snapshot.synced_sources,
      item_count: readableItems.length,
      xworkmind_item_count: env.DISCOVER_PUBLIC_READING === "true" ? readableItems.filter(i => i.content_kind === "x_article").length : snapshot.xworkmind_item_count ?? 0,
      podcast_item_count: snapshot.podcast_item_count ?? 0,
      jev_route_mode: snapshot.jev_route_mode ?? "unconfigured",
      jev_enriched_count: snapshot.jev_enriched_count ?? 0,
      jev_total_assessed_count:
        snapshot.jev_total_assessed_count ??
        readableItems.filter(
          (it) => it.jev_assessed === true && it.jev_triage_action !== "unassessed"
        ).length,
      ...(snapshot.jev_batch_request_count !== undefined
        ? { jev_batch_request_count: snapshot.jev_batch_request_count }
        : {}),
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

  const readableItems = snapshot.items.filter(await readingFilter(env, snapshot));
  const savedSet = new Set(profile?.saved_urls || []);
  const scored = buildSectionItems(slug, readableItems, {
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

  const cards = pageItems.map((entry) =>
    toDiscoverCard(entry.item, entry.score, entry.reasonType, entry.reasonLabel, savedSet)
  );
  await Promise.all([
    hydrateDiscoverCardsWithAuthorRegistry(cards, env, request.url, ctx, {
      enqueueMissing: true,
      maxEnqueue: 6,
    }),
    hydrateDiscoverCardsWithPublisherBrandRegistry(cards, env, request.url, ctx, {
      enqueueMissing: true,
      maxEnqueue: 8,
    }),
  ]);

  return Response.json(
    {
      section_key: slug,
      slug,
      title: meta.title,
      subtitle: meta.subtitle,
      ranking_engine: "sql_rules_hybrid" as RankingEngineName,
      total_count: scored.length,
      next_cursor: hasMore ? String(offset + limit) : null,
      cards,
    },
    {
      status: 200,
      headers: {
        "Cache-Control": env.DISCOVER_AUTOMATIC_READING === "true" ? "private, no-store" : userId ? "private, max-age=60" : "public, max-age=300",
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
      timestamp?: string;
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
    const clientTimestampMs = typeof body.timestamp === "string" ? Date.parse(body.timestamp) : Number.NaN;
    const recordedAt = Number.isFinite(clientTimestampMs)
      ? new Date(clientTimestampMs).toISOString()
      : new Date().toISOString();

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
  const readableItems = snapshot.items.filter(await readingFilter(env, snapshot));
  const relatedCards = rankRelatedArticles(readableItems, {
    url: articleUrl || undefined,
    title: title || undefined,
    topics,
    limit,
  });
  await Promise.all([
    hydrateDiscoverCardsWithAuthorRegistry(relatedCards, env, request.url, ctx, {
      enqueueMissing: false,
    }),
    hydrateDiscoverCardsWithPublisherBrandRegistry(relatedCards, env, request.url, ctx, {
      enqueueMissing: false,
    }),
  ]);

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
        "Cache-Control": env.DISCOVER_AUTOMATIC_READING === "true" ? "private, no-store" : request.headers.get("Authorization") ? "private, max-age=60" : "public, max-age=300",
        Vary: "Authorization",
        "X-Discover-Cache": cacheStatus,
      },
    }
  );
}
