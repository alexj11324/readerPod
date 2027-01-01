import { bodyAuthority, canCheckTogether, servingAuthority, wholeWindowAuthority } from "./serving-authority";
import { discoverOwnerPaywallHeld, discoverOwnerPaywallUrl } from "./discover-owner-paywall";
import { PUBLICATION_INDEXES, INDEX_AUDIT, readPublicationLinks, isIndexedDomain, type IndexCaptureContinuation } from "./publication-index";
import { capturePostHogEvent, type PostHogEnv } from "./authors";
import { timeFeedIO, type DiscoverResponseObservation } from "./discover-observability";
import {
  computeCompositeAuthorId,
  enqueueAuthorEnrichJob,
  isAuthorCardSummaryLocallyInvalidated,
  lookupAuthorCardSummariesBatch,
  lookupAuthorRegistryBatch,
  normalizeAuthorKeySlug,
  normalizeRegistryDomain,
  readCachedAuthorCardSummaryEntries,
  resetAuthorCardCacheForTests,
  resolvePublicAvatarUrl,
  seedAuthorCardSummariesIntoCache,
  shouldRevalidateIncompleteAuthorRecord,
  type AuthorCardSummaryLookupResult,
} from "./author-registry";
import {
  hasLoadedDiscoverCardChrome,
  inflatePublisherBrandRecordFromChrome,
  isFreshChromeMiss,
  loadDiscoverCardChrome,
  resetDiscoverCardChromeCacheForTests,
  scheduleDiscoverCardChromeBackfill,
} from "./discover-card-chrome";
import {
  enqueuePublisherBrandEnrichJob,
  isPublisherBrandEnrichmentConfigured,
  lookupPublisherBrandBatch,
  needsPublisherBrandEnrichment,
  normalizePublisherDomain,
  readCachedPublisherBrands,
  resetPublisherBrandCacheForTests,
  resolvePublisherBrandSummaryForCard,
  seedPublisherBrandsIntoCache,
  type PublisherBrandRecord,
} from "./publisher-brand";
import { PUBLISHER_FEEDS, PUBLISHER_FEED_AUDIT, acceptPublisherEntry, isFeedOnlyPublisher } from "./publisher-feeds";
import { INDEPENDENT_DISCOVER_SOURCES } from "./independent-blogs";
import type { PublisherObserver } from "./publisher-observations";
import { ROOT as DAILY_READING_ROOT } from "./reading-store";
import { canonicalizeUrl, directoryFeedKey } from "./article-identity";
export { canonicalizeUrl } from "./article-identity";
import { observeFeed, parseCanonicalFeed, parseCompleteCanonicalFeed, readFeedEnvelope, type CanonicalFeedDocument } from "./feed-parser";
import { publisherCaptureReceipt, sourceSettlementReceipt, type SourceSettlement } from "./discover-source-settlement";
import { publisherHost, resetRssOnlyCacheForTests, rssOnly, rssOnlyItem, rssOnlyOrigins, substackChannel, verifiedRssOnlyOrigins } from "./rss-only";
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
import {
  chartEpisode,
  createDiscoverRequestProofCache,
  firstPartyArticle,
  isAcceptedReading,
  isCurrentReadingEdition,
  matchesReadingBody,
  storedArticleDigests,
  passesArticleReview,
  prepareBoundedReadingFilter,
  prepareReadingFilter,
  publicArticleUrl,
  publishedReading,
  readingDigest,
  readingKey,
  READING_TTL,
  resetPublishedReadingCacheForTests,
  reviewedArticle,
  usesPublishedReadingCatalog,
  validPublicText,
  isRecentPublication,
  type BoundedReadingProofStats,
  type DiscoverRequestProofCache,
  type ReadingFilter,
} from "./public-reading";
import { invalidateServingActiveReadingSourcesCache } from "./reading-catalog";
import { type WebExtractResponse, countEffectiveWords, isBlocklistedDomain } from "./extract";
import {
  DISCOVER_CATALOG_R2_KEY,
  discoverCatalogWitnessKey,
  prepareDiscoverMetadataTasks,
  type DiscoverMetadataEnrichmentState,
} from "./discover-metadata";
import {
  discoverCatalogRunPayload,
  exactEmptySourceCaptureRecorded,
  enqueueDiscoverCatalogPgSync,
  isDiscoverCatalogPgSyncConfigured,
  prepareDiscoverCatalogPgSyncOutbox,
  fetchDiscoverCatalogSourceStates,
  fetchDiscoverCatalogSourceDirectory,
  fetchDiscoverCatalogSourceDirectoryWithPolicy,
  type DiscoverCatalogSourceDirectoryEntry,
} from "./discover-catalog-sync";
import {
  applyOperatingPolicyToSources,
  DEFAULT_DISCOVER_OPERATING_POLICY,
  loadDiscoverOperatingPolicy,
  type DiscoverOperatingPolicy,
  type OperatingPolicyEnv,
} from "./discover-operating-policy";
import {
  DISCOVER_CONTRACT,
  assertDiscoverCandidateBudget,
  assertDiscoverProviderAllowed,
  isEdgeCostKillSwitchActive,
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
  resetJevBudgetLedgerCacheForTests,
  resolveJevTransport,
  type JevAnswer,
  type JevContentFormat,
  type JevEnv,
  type JevRouteMode,
  type JevTriageAction,
} from "./jev";
import { sha256Hex } from "./r2-cache";
import {
  canonicalDiscoverPublisherHost,
  discoverExposureIdentity, discoverExposureKey, discoverExposurePublisher, finalDiscoverRecommendations,
  liveRecommendationKeys, readDiscoverRecommendationGate, type DiscoverRecommendations,
} from "./discover-exposure";
import {
  buildPositiveSourceHostSet,
  computeEditorialReachMultiplier,
  EFFECTIVE_QUALITY_JEV_WEIGHT,
  EFFECTIVE_QUALITY_SOURCE_WEIGHT,
  FLAGSHIP_EVERGREEN_FRESHNESS_FLOOR,
  interleaveDiscoverHomePools,
  isFlagshipEvergreen,
  precomputeRankingItemSignals,
  resolveCalibratedQualityWeight,
  resolveEditorialReach,
  STANDARD_EVERGREEN_FRESHNESS_FLOOR,
  type EditorialReach,
} from "./discover-ranking";

export interface DiscoverEnv extends PostHogEnv, JevEnv, OperatingPolicyEnv {
  READERPOD_ENVIRONMENT?: string;
  DISCOVER_PUBLIC_READING?: string;
  DISCOVER_AUTOMATIC_READING?: string;
  DISCOVER_READ_ONLY_PUBLICATION?: string;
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

export const VALID_SIGNAL_TYPES = [
  "open",
  "save",
  "thumbs_up",
  "thumbs_down",
  "dismiss",
  "undo_not_interested",
] as const;

export type DiscoverSignalType = (typeof VALID_SIGNAL_TYPES)[number];

export function isDiscoverSignal(value: string): value is DiscoverSignalType {
  return VALID_SIGNAL_TYPES.some((signal) => signal === value);
}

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
  language?: string;
  defaultAuthor?: string;
  kind: "publisher" | "author" | "newsletter" | "podcast" | "curator";
  qualityWeight: number;
  editorialReach?: EditorialReach;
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
  advisoryNote?: string;
}

export interface DiscoverCatalogArticle {
  id: string;
  canonical_url: string;
  feed_trailing_slash?: boolean;
  // Internal exact-feed proof delivered only to the manual metadata writer.
  manual_feed_url?: string;
  // Internal collection proof, never a public card or a grant. Binds an
  // ordinary feed to the exact endpoint used to collect this work.
  daily_feed_key?: string;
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
  approval_proof_cutoff_at?: string;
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
  /** Private selective-operator snapshot only; never a daily completion receipt. */
  operator_pending_sources?: number;
  operator_incomplete_sources?: number;
  // Receipt identity only. Never an input to serving, classification, or acquisition.
  unproved_prior_approvals?: Record<string, { item_id: string; source_ref: string }>;
  withdrawn_article_digests?: string[];
  collection_verified_empty?: true;
  /** True when durable daily capture yielded cleanly at per-invocation budget and enqueued continuation. */
  collection_continuation_pending?: true;
  version: 1;
  automated?: boolean;
  collection_only?: boolean;
  generated_at: string;
  run_completed_at?: string;
  daily_run_date?: string;
  /** Ranking-only projection, distinct from the durable approval inventory. */
  recommendations?: DiscoverRecommendations;
  cadence_hours?: 24;
  source_count: number;
  synced_sources: number;
  skipped_inactive_sources?: string[];
  failed_sources: string[];
  source_failures?: Record<string, string>;
  item_count: number;
  daily_candidate_count?: number;
  feed_review_pending?: number;
  capture_checkpoint_id?: string;
  daily_candidate_within_target_band?: boolean;
  xworkmind_item_count?: number;
  podcast_item_count?: number;
  // Private publication evidence. Older editions require the existing source
  // recheck before they can grant a chart entry; never infer this from age.
  podcast_sources_checked?: boolean;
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

export interface SeenImpressionEntry {
  count: number;
  last_seen_at: string;
}

export interface UserSignalProfile {
  user_id: string;
  updated_at: string;
  saved_urls: string[];
  dismissed_urls: string[];
  topic_weights: Record<string, number>;
  source_weights: Record<string, number>;
  // Only the private, bounded Edge profile stores actual deductions. Old events have no
  // receipt: never guess a nominal reversal and turn a corrective action into a boost.
  recent_signals: Array<UserSignalRecord & {
    applied_penalty?: { topics: Array<[string, number]>; source: number };
  }>;
  // Private ordering only. Retain no score receipt after the event ages
  // out of recent_signals, even when its ordering still matters for retries.
  previous_feedback?: Array<[url: string, recordedAt: string]>;
  seen_impressions?: Record<string, SeenImpressionEntry>;
  opened_urls?: Record<string, string>;
}

const CATALOG_R2_KEY = DISCOVER_CATALOG_R2_KEY;
const SOURCE_STATE_R2_KEY = "discover/source-state/v1.json";
export const DISCOVER_CADENCE_HOURS = 24 as const;
const CATALOG_TTL_MS = DISCOVER_CADENCE_HOURS * 60 * 60 * 1000; // 24 hours (Issue #11)
const FEED_FETCH_TIMEOUT_MS = 6_000;
const FEED_FETCH_DOMAIN_CONCURRENCY = 16;
export const DISCOVER_CAPTURE_CHECKPOINT_BATCH_SIZE = 32;
export const DISCOVER_CAPTURE_MAX_SUBREQUESTS = 250;
export const DISCOVER_CAPTURE_MAX_WALL_CLOCK_MS = 40_000;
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

function isRssOnlyDiscoverSource(
  source: Pick<DiscoverSourceDef, "domain" | "feedUrl" | "sourceCategory">,
  learned?: ReadonlySet<string>,
): boolean {
  return (
    source.sourceCategory === "substack" ||
    (Boolean(source.domain) && rssOnly(source.domain, learned)) ||
    (Boolean(source.feedUrl) && rssOnly(source.feedUrl, learned))
  );
}

/**
 * Deterministically scale per-source ceilings into the Issue #11 global raw-candidate ceiling.
 * Largest remainder allocation preserves the configured relative source weights without letting
 * feed ordering or duplicate collapse decide which publishers get starved.
 */
export function allocateDiscoverSourceCandidateBudgets(
  sources: readonly DiscoverSourceDef[],
  totalBudget: number = DISCOVER_CONTRACT.dailyCandidateMax,
  rotation = 0,
  options?: { excludeRssOnly?: boolean; rssOnlyHosts?: ReadonlySet<string> },
): Map<string, number> {
  const allocations = new Map<string, number>();
  const eligibleSources = options?.excludeRssOnly
    ? sources.filter((source) => {
        if (isRssOnlyDiscoverSource(source, options.rssOnlyHosts)) {
          allocations.set(source.slug, 0);
          return false;
        }
        return true;
      })
    : sources;
  const requested = eligibleSources.map((source) => ({
    slug: source.slug,
    requested: resolveDiscoverSourceItemBudget(source),
    floor: requiredDiscoverSourceFloor(source),
  }));
  const requestedTotal = requested.reduce((sum, entry) => sum + entry.requested, 0);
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

async function fetchFeedResponse(url: string, init: RequestInit, maxRedirects = 5, continuationOrigin?: string) {
  let currentUrl = url;
  for (let redirectCount = 0; redirectCount <= maxRedirects; redirectCount += 1) {
    if (continuationOrigin && !sameScopedFeedPage(currentUrl, continuationOrigin)) throw Error("feed_page_outside_source");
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

export const SECTION_METADATA: Record<
  DiscoverSectionSlug,
  {
    title: string;
    subtitle: string;
    layout: "carousel_hero" | "carousel_standard" | "carousel_compact";
  }
> = {
  top_picks: {
    title: "Top Stories",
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
    sourceCategory: "traditional_media",
    qualityWeight: 0.98,
    editorialReach: "flagship_longform",
    typicalReadMinutes: 14,
  },
  {
    slug: "psyche",
    name: "Psyche",
    domain: "psyche.co",
    feedUrl: "https://psyche.co/feed.rss",
    topics: ["psychology", "philosophy", "culture"],
    kind: "publisher",
    sourceCategory: "traditional_media",
    qualityWeight: 0.93,
    editorialReach: "flagship_longform",
    typicalReadMinutes: 7,
  },
  {
    slug: "quanta-magazine",
    name: "Quanta Magazine",
    domain: "quantamagazine.org",
    feedUrl: "https://www.quantamagazine.org/feed/",
    topics: ["science", "ai", "math"],
    kind: "publisher",
    sourceCategory: "traditional_media",
    qualityWeight: 0.99,
    editorialReach: "flagship_longform",
    typicalReadMinutes: 11,
  },
  {
    slug: "works-in-progress",
    name: "Works in Progress",
    domain: "worksinprogress.co",
    feedUrl: "https://worksinprogress.co/rss.xml",
    topics: ["economics", "science", "history"],
    kind: "publisher",
    sourceCategory: "traditional_media",
    qualityWeight: 0.98,
    editorialReach: "flagship_longform",
    typicalReadMinutes: 16,
  },
  {
    slug: "guardian-long-read",
    name: "The Guardian Long Read",
    domain: "theguardian.com",
    feedUrl: "https://www.theguardian.com/news/series/the-long-read/rss",
    topics: ["culture", "society", "economics"],
    kind: "publisher",
    sourceCategory: "traditional_media",
    qualityWeight: 0.96,
    editorialReach: "global_mainstream",
    typicalReadMinutes: 18,
  },
  {
    slug: "nytimes-homepage",
    name: "The New York Times",
    domain: "nytimes.com",
    feedUrl: "https://rss.nytimes.com/services/xml/rss/nyt/HomePage.xml",
    topics: ["news", "culture", "society"],
    kind: "publisher",
    qualityWeight: 0.96,
    editorialReach: "global_mainstream",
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
    qualityWeight: 0.95,
    editorialReach: "global_mainstream",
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
    qualityWeight: 0.94,
    editorialReach: "global_mainstream",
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
    editorialReach: "global_mainstream",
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
    qualityWeight: 0.96,
    editorialReach: "global_mainstream",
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
    sourceCategory: "traditional_media",
    qualityWeight: 0.96,
    editorialReach: "flagship_longform",
    typicalReadMinutes: 13,
  },
  {
    slug: "mit-tech-review",
    name: "MIT Technology Review",
    domain: "technologyreview.com",
    feedUrl: "https://www.technologyreview.com/feed/",
    topics: ["ai", "tech", "science"],
    kind: "publisher",
    sourceCategory: "traditional_media",
    qualityWeight: 0.95,
    editorialReach: "global_mainstream",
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
    editorialReach: "flagship_longform",
    typicalReadMinutes: 12,
  },
  {
    slug: "asimov-press",
    name: "Asimov Press",
    domain: "asimov.press",
    feedUrl: "https://www.asimov.press/feed",
    topics: ["science", "engineering", "history"],
    kind: "publisher",
    sourceCategory: "traditional_media",
    qualityWeight: 0.96,
    editorialReach: "flagship_longform",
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
    qualityWeight: 0.95,
    editorialReach: "flagship_longform",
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
    qualityWeight: 0.94,
    editorialReach: "global_mainstream",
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
    qualityWeight: 0.95,
    editorialReach: "flagship_longform",
    typicalReadMinutes: 14,
  },
  {
    slug: "nautilus",
    name: "Nautilus",
    domain: "nautil.us",
    feedUrl: "https://nautil.us/feed/",
    topics: ["science", "philosophy", "culture"],
    kind: "publisher",
    sourceCategory: "traditional_media",
    qualityWeight: 0.93,
    editorialReach: "flagship_longform",
    typicalReadMinutes: 10,
  },
  {
    slug: "asterisk",
    name: "Asterisk Magazine",
    domain: "asteriskmag.com",
    feedUrl: "https://asteriskmag.com/feed",
    topics: ["science", "economics", "society"],
    kind: "publisher",
    sourceCategory: "traditional_media",
    qualityWeight: 0.95,
    editorialReach: "flagship_longform",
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
    qualityWeight: 0.72,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.70,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.68,
    editorialReach: "regional_niche",
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "independent_blog",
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
    qualityWeight: 0.84,
    editorialReach: "specialist_beat",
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
    qualityWeight: 0.70,
    editorialReach: "regional_niche",
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "independent_blog",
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
    sourceCategory: "independent_blog",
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
    qualityWeight: 0.70,
    editorialReach: "regional_niche",
    typicalReadMinutes: 8,
    adapter: "rss",
    sourceCategory: "independent_blog",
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
    typicalReadMinutes: 7,
    adapter: "rss",
    sourceCategory: "independent_blog",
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
    qualityWeight: 0.88,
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
    sourceCategory: "independent_blog",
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
    sourceCategory: "independent_blog",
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.74,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.76,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "independent_blog",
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
    qualityWeight: 0.73,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.90,
    editorialReach: "flagship_longform",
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
    qualityWeight: 0.74,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
    typicalReadMinutes: 9,
    adapter: "rss",
    sourceCategory: "independent_blog",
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.73,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.75,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.82,
    editorialReach: "specialist_beat",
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
    qualityWeight: 0.72,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.73,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.88,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
    typicalReadMinutes: 12,
    adapter: "rss",
    sourceCategory: "independent_blog",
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.74,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.72,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.74,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.73,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.89,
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
    qualityWeight: 0.90,
    editorialReach: "global_mainstream",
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
    qualityWeight: 0.74,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.73,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.74,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.73,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.73,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.90,
    editorialReach: "global_mainstream",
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
    qualityWeight: 0.73,
    editorialReach: "regional_niche",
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
    qualityWeight: 0.90,
    editorialReach: "global_mainstream",
    typicalReadMinutes: 5,
    adapter: "rss",
    sourceCategory: "traditional_media",
    isActive: true,
    dailyCandidateBudget: 10,
    validationProvenance: "feedsbar_signal500_ccby40_live_validated_2026-12-10",
  },
  ...PUBLISHER_FEEDS,
  ...PUBLICATION_INDEXES,
  ...INDEPENDENT_DISCOVER_SOURCES,
];

// Lifecycle is exact-feed data from the current directory, not a domain
// blacklist. A publisher advisory is information, never an admission gate.
export const CURATED_DISCOVER_SOURCES: readonly DiscoverSourceDef[] = sourceDirectory.map(source =>
  source.domain === "wired.com"
    ? { ...source, advisoryNote: "WIRED availability varies by article; some links require a subscription." }
    : source);

const KNOWN_HTTPS_FIRST_PARTY_PUBLISHERS: ReadonlySet<string> = new Set(
  CURATED_DISCOVER_SOURCES.flatMap((source) => {
    if (
      (source.isLinkAggregator && source.adapter !== "publication_index") ||
      source.sourceCategory === "substack" ||
      !source.feedUrl.trim().toLowerCase().startsWith("https://")
    ) {
      return [];
    }
    const bare = source.domain.trim().toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
    const canonical = canonicalDiscoverPublisherHost(bare);
    return [bare, canonical].filter(Boolean);
  }),
);

/**
 * Upgrade first-party cleartext `http://` links to `https://` at feed intake when the source's
 * own feed is HTTPS or the destination belongs to a known HTTPS-capable first-party publisher.
 * Leaves `publicArticleUrl()` strictly HTTPS-only and never blindly upgrades unknown hosts.
 */
export function upgradeFirstPartyHttpLink(
  rawLink: string,
  source: Pick<DiscoverSourceDef, "domain" | "feedUrl" | "isLinkAggregator">,
): string {
  if (!rawLink || !/^http:\/\//i.test(rawLink.trim())) return rawLink;
  let parsed: URL;
  try {
    parsed = new URL(rawLink.trim());
  } catch {
    return rawLink;
  }
  if (parsed.protocol !== "http:" || parsed.port || parsed.username || parsed.password) {
    return rawLink;
  }
  const linkHost = parsed.hostname.toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
  if (!linkHost || !linkHost.includes(".")) return rawLink;
  const canonicalLinkHost = canonicalDiscoverPublisherHost(linkHost);
  const sourceDomain = source.domain.trim().toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
  const canonicalSourceDomain = sourceDomain ? canonicalDiscoverPublisherHost(sourceDomain) : "";
  const matchesOwnHttpsFeed =
    !source.isLinkAggregator &&
    source.feedUrl.trim().toLowerCase().startsWith("https://") &&
    Boolean(sourceDomain) &&
    (linkHost === sourceDomain ||
      linkHost.endsWith("." + sourceDomain) ||
      (Boolean(canonicalSourceDomain) && canonicalLinkHost === canonicalSourceDomain));
  const matchesKnownHttpsPublisher =
    KNOWN_HTTPS_FIRST_PARTY_PUBLISHERS.has(linkHost) ||
    KNOWN_HTTPS_FIRST_PARTY_PUBLISHERS.has(canonicalLinkHost);
  if (!matchesOwnHttpsFeed && !matchesKnownHttpsPublisher) return rawLink;
  parsed.protocol = "https:";
  return parsed.toString();
}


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

export interface EditionItemMeta {
  canonicalKey: string | null;
  exposureKey: string | null;
  exposurePublisher: string;
  exposureCeiling: number;
  editorialDenied: boolean;
  inMemoryEligible: boolean;
  publishedMs: number;
  rawPublishedOrDiscoveredMs: number;
  publishedOnlyMs: number;
  historicalLane: boolean;
  tieHash: number;
  rankingHost: string;
  calibratedQualityWeight: number;
  editorialReach: EditorialReach;
  flagshipEvergreen: boolean;
  lowerSourceDomain: string;
  effectiveQuality: number;
  downrankFactor: number;
  mediaBonus: number;
  timelinessHalfLifeDays: number;
}

export interface EditionIndex {
  itemsRef: DiscoverCatalogArticle[];
  itemsLength: number;
  builtAtMs: number;
  notBeforeMs: number;
  validUntilMs: number;
  recommendationGate: ReturnType<typeof readDiscoverRecommendationGate>;
  baseDenials: ReadonlySet<string>;
  selectableAll: DiscoverCatalogArticle[];
  selectableInMemory: DiscoverCatalogArticle[];
  availableTopics: string[];
  itemMeta: Map<DiscoverCatalogArticle, EditionItemMeta>;
  canonicalByUrl: Map<string, string | null>;
  exposureKeyByUrl: Map<string, string | null>;
  exposureByUrl: Map<string, { publisher: string; ceiling: number }>;
  baseOrderDigests: Map<string, string>;
}

let editionIndexCache = new WeakMap<DiscoverCatalogSnapshot, Map<string, EditionIndex>>();

export function resetDiscoverCacheForTests(): void {
  inMemoryCatalog = null;
  editionIndexCache = new WeakMap();
  resetAuthorCardCacheForTests();
  resetPublisherBrandCacheForTests();
  resetDiscoverCardChromeCacheForTests();
  resetPublishedReadingCacheForTests();
  resetRssOnlyCacheForTests();
  invalidateServingActiveReadingSourcesCache();
  resetJevBudgetLedgerCacheForTests();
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

interface BackendEntityDismissals {
  urls: Set<string>;
  authors: Set<string>;
  sources: Set<string>;
  topics: Set<string>;
}

function normalizeDismissalSlug(value: string): string {
  return value
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
}

function normalizeDismissalDomain(value: string): string {
  return value.trim().toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
}

function extractBackendDismissals(backendPayload: Record<string, unknown>): BackendEntityDismissals {
  const urls = new Set<string>();
  const authors = new Set<string>();
  const sources = new Set<string>();
  const topics = new Set<string>();
  if (Array.isArray(backendPayload.dismissed_article_urls)) {
    for (const rawUrl of backendPayload.dismissed_article_urls) {
      if (typeof rawUrl !== "string") continue;
      const canonical = canonicalizeUrl(rawUrl) || rawUrl.trim();
      if (canonical) urls.add(canonical);
    }
  }
  if (Array.isArray(backendPayload.dismissed_authors)) {
    for (const raw of backendPayload.dismissed_authors) {
      if (typeof raw !== "string") continue;
      const norm = normalizeDismissalSlug(raw);
      if (norm) authors.add(norm);
    }
  }
  if (Array.isArray(backendPayload.dismissed_sources)) {
    for (const raw of backendPayload.dismissed_sources) {
      if (typeof raw !== "string") continue;
      const norm = normalizeDismissalDomain(raw);
      if (norm) sources.add(norm);
    }
  }
  if (Array.isArray(backendPayload.dismissed_topics)) {
    for (const raw of backendPayload.dismissed_topics) {
      if (typeof raw !== "string") continue;
      const norm = normalizeDismissalSlug(raw);
      if (norm) topics.add(norm);
    }
  }
  return { urls, authors, sources, topics };
}

function matchesBackendEntityDismissal(
  card: {
    canonical_url?: unknown;
    url?: unknown;
    author_slug?: unknown;
    author_name?: unknown;
    source_domain?: unknown;
    topics?: unknown;
  },
  dismissals: BackendEntityDismissals,
): boolean {
  if (dismissals.authors.size > 0) {
    const rawSlug = typeof card.author_slug === "string" ? normalizeDismissalSlug(card.author_slug) : "";
    const rawName = typeof card.author_name === "string" ? normalizeDismissalSlug(card.author_name) : "";
    if ((rawSlug && dismissals.authors.has(rawSlug)) || (rawName && dismissals.authors.has(rawName))) {
      return true;
    }
  }
  if (dismissals.sources.size > 0) {
    const rawDomain = typeof card.source_domain === "string" ? normalizeDismissalDomain(card.source_domain) : "";
    if (rawDomain && dismissals.sources.has(rawDomain)) {
      return true;
    }
    const rawUrl = typeof card.canonical_url === "string" ? card.canonical_url : typeof card.url === "string" ? card.url : "";
    if (rawUrl) {
      try {
        const host = normalizeDismissalDomain(new URL(rawUrl).hostname);
        if (host && dismissals.sources.has(host)) return true;
      } catch {
        // Ignore unparseable URL
      }
    }
  }
  if (dismissals.topics.size > 0 && Array.isArray(card.topics)) {
    for (const rawTopic of card.topics) {
      if (typeof rawTopic !== "string") continue;
      const norm = normalizeDismissalSlug(rawTopic);
      if (norm && dismissals.topics.has(norm)) return true;
    }
  }
  return false;
}

function createMergedSectionCardTaker(
  dismissals: BackendEntityDismissals,
  used: Set<string>,
  pagePublisherCounts: Map<string, number>,
  options: {
    operatingPolicy?: DiscoverOperatingPolicy;
    enforcePagePublisherCap: boolean;
    pageCapResolver: ((item: DiscoverCatalogArticle) => number) | null;
  }
) {
  const cardPublisherKey = (card: DiscoverApiCardPayload, canonicalKey: string): string =>
    canonicalExposurePublisher(
      canonicalKey,
      String(card.source_domain || new URL(canonicalKey).hostname),
      options.operatingPolicy,
    );
  const cardPageMax = (card: DiscoverApiCardPayload, canonicalKey: string): number => {
    if (!options.pageCapResolver) return Number.MAX_SAFE_INTEGER;
    return options.pageCapResolver({
      canonical_url: canonicalKey,
      source_domain: String(card.source_domain || new URL(canonicalKey).hostname),
      content_kind: typeof card.content_kind === "string" ? card.content_kind : "article",
    } as DiscoverCatalogArticle);
  };
  return (
    raw: unknown[],
    cap = Number.MAX_SAFE_INTEGER,
    perDomain = Number.MAX_SAFE_INTEGER,
    takeOptions?: { skipPass2?: boolean },
  ) => {
    const validCandidates: Array<{ card: DiscoverApiCardPayload; key: string; domain: string; pubKey: string; pageMax: number }> = [];
    const seenInBatch = new Set<string>();
    for (const value of raw) {
      if (!value || typeof value !== "object" || Array.isArray(value)) continue;
      const card = value as DiscoverApiCardPayload;
      const key = canonicalizeUrl(canonicalUrlFromApiCard(card));
      if (!key || used.has(key) || seenInBatch.has(key) || dismissals.urls.has(key)) continue;
      if (matchesBackendEntityDismissal(card, dismissals)) continue;
      seenInBatch.add(key);
      const domain = String(card.source_domain || new URL(key).hostname).trim().toLowerCase();
      const pubKey = options.enforcePagePublisherCap ? cardPublisherKey(card, key) : domain;
      const pageMax = cardPageMax(card, key);
      validCandidates.push({ card, key, domain, pubKey, pageMax });
    }
    const result: DiscoverApiCardPayload[] = [];
    const counts = new Map<string, number>();
    const tryAdd = (entry: (typeof validCandidates)[number], requireFreshPagePublisher: boolean): boolean => {
      if (result.length >= cap) return false;
      if (used.has(entry.key)) return false;
      const domainCount = counts.get(entry.domain) ?? 0;
      if (domainCount >= perDomain) return false;
      const pageCount = pagePublisherCounts.get(entry.pubKey) ?? 0;
      if (requireFreshPagePublisher && pageCount > 0) return false;
      if (options.enforcePagePublisherCap && pageCount >= entry.pageMax) return false;
      counts.set(entry.domain, domainCount + 1);
      if (options.enforcePagePublisherCap) {
        pagePublisherCounts.set(entry.pubKey, pageCount + 1);
      }
      used.add(entry.key);
      result.push(entry.card);
      return true;
    };
    if (options.enforcePagePublisherCap) {
      for (const entry of validCandidates) {
        if (result.length >= cap) break;
        tryAdd(entry, true);
      }
    }
    if (!takeOptions?.skipPass2) {
      for (const entry of validCandidates) {
        if (result.length >= cap) break;
        tryAdd(entry, false);
      }
    }
    return result;
  };
}

export function backendFillsForYouSection(
  backendPayload: Record<string, unknown>,
  topPicksCards: ReadonlyArray<DiscoverCatalogArticle>,
  eligible: ReadingFilter,
  limitPerSection: number,
  options?: {
    operatingPolicy?: DiscoverOperatingPolicy;
    recommendationKeys?: ReadonlySet<string>;
  }
): boolean {
  const backendSections = Array.isArray(backendPayload.sections)
    ? (backendPayload.sections as DiscoverApiSectionPayload[])
    : [];
  const rawForYou = backendSections.find(
    (s) => s && typeof s === "object" && (s.section_key === "for_you" || s.slug === "for_you")
  );
  if (!rawForYou) return false;
  const normalized = normalizeBackendDiscoverSection(normalizeBackendDiscoverSectionPayload(rawForYou, eligible));
  const personal = Array.isArray(normalized.cards) ? normalized.cards : [];
  if (personal.length < limitPerSection) return false;

  const dismissals = extractBackendDismissals(backendPayload);
  const used = new Set<string>();
  const pagePublisherCounts = new Map<string, number>();
  const enforcePagePublisherCap = Boolean(options?.recommendationKeys);
  const estimatedPageSize = Math.max(20, Math.min(48, VALID_DISCOVER_SECTIONS.length * limitPerSection));
  const pageCapResolver = enforcePagePublisherCap
    ? recommendationWindowCap(estimatedPageSize, options?.operatingPolicy)
    : null;
  const take = createMergedSectionCardTaker(dismissals, used, pagePublisherCounts, {
    operatingPolicy: options?.operatingPolicy,
    enforcePagePublisherCap,
    pageCapResolver,
  });
  // Reserve the preceding `top_picks` slice first, matching `mergeBackendPersonalizedDiscoverFeed`.
  take(
    topPicksCards.map((item) => ({
      canonical_url: item.canonical_url,
      source_domain: item.source_domain,
      content_kind: item.content_kind,
      topics: item.topics,
      authors: item.author_name ? [{ name: item.author_name }] : [],
    })),
  );
  // When `enforcePagePublisherCap` is active, `mergeBackendPersonalizedDiscoverFeed` runs Pass 1
  // (fresh page publishers only) across `[...personal, ...local]` before any Pass 2 fallback.
  // Require `personal` alone to fill `limitPerSection` in Pass 1 so `local` is guaranteed 0 slots.
  const takenForYou = take(personal, limitPerSection, PUBLISHER_DIVERSITY_CAP, {
    skipPass2: enforcePagePublisherCap,
  });
  return takenForYou.length >= limitPerSection;
}

export function mergeBackendPersonalizedDiscoverFeed<T extends Record<string, unknown>>(
  edgePayload: T,
  backendPayload: Record<string, unknown>,
  eligible: ReadingFilter = () => true,
  limitPerSection = 8,
  options?: {
    operatingPolicy?: DiscoverOperatingPolicy;
    recommendationKeys?: ReadonlySet<string>;
  }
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

  const dismissals = extractBackendDismissals(backendPayload);
  const used = new Set<string>();
  const pagePublisherCounts = new Map<string, number>();
  const enforcePagePublisherCap = Boolean(options?.recommendationKeys);
  const estimatedPageSize = Math.max(20, Math.min(48, Math.max(edgeSections.length, 4) * limitPerSection));
  const pageCapResolver = enforcePagePublisherCap
    ? recommendationWindowCap(estimatedPageSize, options?.operatingPolicy)
    : null;
  const mergedSections: DiscoverApiSectionPayload[] = [];
  // Consume every shelf through ONE canonical, suppression-aware path. Candidate order
  // is authoritative, but an exhausted personalized list never authorizes repetition.
  const take = createMergedSectionCardTaker(dismissals, used, pagePublisherCounts, {
    operatingPolicy: options?.operatingPolicy,
    enforcePagePublisherCap,
    pageCapResolver,
  });

  for (const edgeSection of edgeSections) {
    const key = String(edgeSection.section_key || edgeSection.slug || "");
    const local = Array.isArray(edgeSection.cards) ? edgeSection.cards : [];
    const remote = key === "for_you" ? backendByKey.get(key) : undefined;
    const personal = Array.isArray(remote?.cards) ? remote.cards : [];
    const cards = remote
      ? take([...personal, ...local], limitPerSection, PUBLISHER_DIVERSITY_CAP)
      : take(local);
    if (cards.length > 0) {
      mergedSections.push({
        ...edgeSection, cards, items: cards,
        ...(remote ? { has_more: Boolean(remote.has_more) } : {}),
      });
    }
    if (key !== "for_you") continue;
    const related = backendByKey.get("because_you_read");
    if (related && Array.isArray(related.cards)) {
      const cards = take(related.cards, limitPerSection, PUBLISHER_DIVERSITY_CAP);
      if (cards.length > 0) mergedSections.push({ ...related, cards, items: cards });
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
      reading_time_minutes: 0,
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

// Private publisher intake receives the same ordinary bounded selection;
// the metadata walk is a different consumer, not extra paid work.
export function observePublisherFeed(xml: string, source: DiscoverSourceDef, nowIso: string) {
  const observation = observeFeed(xml, source.feedUrl, resolveDiscoverSourceItemBudget(source) * 2);
  if (!observation) return null;
  return { sample: feedArticles(observation.preview, source, nowIso), metadata: observation.metadata };
}

function readSourceFeed(xml: string, source: DiscoverSourceDef, onRawEntryCount?: (count: number) => void) {
  if (!xml || xml.length < 40) return null;
  return parseCanonicalFeed(xml, source.feedUrl || "https://" + source.domain + "/feed", {
    maxEntries: resolveDiscoverSourceItemBudget(source) * 2,
    includeGenerator: true,
    onRawEntryCount,
  });
}

function feedArticles(
  canonical: CanonicalFeedDocument | null, source: DiscoverSourceDef, nowIso: string, complete = false, retainHistory = false,
) {
  if (!canonical) return [];
  const sourceItemBudget = complete ? canonical.entries.length : resolveDiscoverSourceItemBudget(source);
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

    const normalizedRawLink = upgradeFirstPartyHttpLink(rawLink, source);
    const canonicalUrl = canonicalizeUrl(normalizedRawLink);
    if (!canonicalUrl || seenUrls.has(canonicalUrl)) continue;
    if (source.validationProvenance === PUBLISHER_FEED_AUDIT &&
        !acceptPublisherEntry(canonicalUrl, source.domain, entry.published_at, nowIso, retainHistory)) continue;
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

    // The source's usual duration and the aggregator's synopsis are not a count of the target article.
    const wordCount = entry.has_full_content && !source.isLinkAggregator && !usedCuratedUnwrap
      ? countEffectiveWords([{ block_type: "paragraph", plain_text: contentText }]) : 0;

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
      ...(normalizedRawLink === canonicalUrl + "/" && firstPartyArticle(canonicalUrl, source.domain)
        ? { feed_trailing_slash: true } : {}),
      title,
      summary,
      author_name: authorName,
      author_slug: slugify(authorName),
      source_slug: source.slug,
      source_name: resolvedSourceName,
      source_domain: resolvedDomain,
      cover_image_url: coverImageUrl,
      detected_language: source.language || "en",
      topics,
      reading_time_minutes: wordCount > 0 ? Math.max(1, Math.ceil(wordCount / 225)) : 0,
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
      reading_time_minutes: 0,
      word_count: 0,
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

interface FeedContinuation {
  url: string;
  origin: string;
  seen: string[];
  etag?: string;
  lastModified?: string;
}

function sameScopedFeedPage(value: string, origin: string) {
  try {
    const url = new URL(value);
    return url.protocol === "https:" && url.origin === origin && !url.username && !url.password && !url.hash;
  } catch { return false; }
}

interface SourceConditionalState {
  // A mutable human-readable slug is not sufficient to scope a validator.
  sourceDigest?: string;
  // Private, one-way binding to the enrolled source's custody and scope.
  publisherBinding?: string;
  platformChecked?: boolean;
  // Binds a validator to the exact ordinary source rows committed in the raw catalog.
  captureCoverage?: string;
  continuation?: FeedContinuation;
  indexContinuation?: IndexCaptureContinuation;
  etag?: string;
  lastModified?: string;
  lastRunDate?: string;
}

function capturedCoverage(items: readonly DiscoverCatalogArticle[]) {
  const bySource = new Map<string, string[]>();
  for (const item of items) {
    if (!item.daily_feed_key) continue;
    const keys = bySource.get(item.daily_feed_key) ?? [];
    keys.push(item.canonical_url);
    bySource.set(item.daily_feed_key, keys);
  }
  return new Map([...bySource].map(([feed, keys]) => [feed, readingDigest(JSON.stringify(keys.sort()))]));
}

function ordinaryRss(source: DiscoverSourceDef) {
  return !source.adapter || source.adapter === "rss";
}

function supportsDurableCapture(source: DiscoverSourceDef) {
  return ordinaryRss(source) || source.adapter === "publication_index";
}

function dailyRunMarkerKey(runDateUtc: string): string {
  return `discover/daily-run/v1/${runDateUtc}.json`;
}

export async function dailyDiscoverCollectionState(env: DiscoverEnv, day: string) {
  const marker = await env.CONTENT_BUCKET?.get(dailyRunMarkerKey(day));
  if (!marker) return "due";
  return marker.customMetadata?.source_capture === "verified_empty" ? "verified_empty" : "collected";
}

export async function isDailyDiscoverRunDue(
  env: DiscoverEnv,
  runDateUtc: string = new Date().toISOString().slice(0, 10)
): Promise<boolean> {
  return (await dailyDiscoverCollectionState(env, runDateUtc)) === "due";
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
  const canonical = canonicalizeUrl(upgradeFirstPartyHttpLink(story.url, source));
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
    reading_time_minutes: 0,
    word_count: 0,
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

function permitsFeedContinuation(source: DiscoverSourceDef, knownFeedOnly?: ReadonlySet<string>) {
  return source.kind === "publisher" && !source.isLinkAggregator && source.sourceCategory !== "substack" &&
    !rssOnly(source.domain, knownFeedOnly) && !rssOnly(source.feedUrl, knownFeedOnly);
}

async function fetchSingleFeed(
  source: DiscoverSourceDef,
  nowIso: string,
  prevState?: SourceConditionalState,
  observer?: PublisherObserver,
  runDate?: string,
  completeRss = false,
  durableCapture = false,
  knownFeedOnly?: ReadonlySet<string>,
): Promise<{
  source: DiscoverSourceDef;
  items: DiscoverCatalogArticle[];
  ok: boolean;
  failure?: string;
  rssOnlyOrigins?: string[];
  publisherOwned?: true;
  publisherBinding?: string;
  notModified?: boolean;
  captureComplete?: boolean;
  captureContinued?: boolean;
  continuationGone?: boolean;
  continuation?: FeedContinuation;
  indexContinuation?: IndexCaptureContinuation;
  settlement?: SourceSettlement["disposition"];
  rawEntries?: number;
  indexEvidence?: SourceSettlement["indexEvidence"];
  etag?: string;
  lastModified?: string;
}> {
  if (source.isActive === false) {
    return { source, items: [], ok: false };
  }
  if (source.adapter === "publication_index") {
    const prior = prevState?.sourceDigest === sourceStateDigest(source) ? prevState.indexContinuation : undefined;
    const result = await readPublicationLinks(
      source, nowIso, resolveDiscoverSourceItemBudget(source), DISCOVER_READER_USER_AGENT,
      durableCapture ? prior ?? { pending: [], resume: false } : undefined,
    );
    const items = new Map<string, DiscoverCatalogArticle>();
    for (const link of result.links) {
      const item = buildCuratedLinkItem({
        title: link.title, url: link.url, time: Date.parse(link.observed) / 1000,
      }, source, nowIso);
      if (item) items.set(item.canonical_url, { ...item, summary: link.summary || "" });
    }
    return {
      source, items: [...items.values()], ok: items.size > 0, indexContinuation: result.continuation,
      captureContinued: durableCapture && !!prior?.resume && prior.pending.length > 0,
      failure: result.failure ?? "no_eligible_items",
      settlement: result.indexEvidence
        ? (result.indexEvidence.parsed || result.indexEvidence.partial ? "sampled" : "unavailable")
        : (items.size ? "sampled" : "unavailable"),
      indexEvidence: result.indexEvidence,
    };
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
  let checkCustody = !!(observer && runDate);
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
    if (prevState && prevState.sourceDigest !== sourceStateDigest(source)) prevState = undefined;
    const intake = observer && runDate ? await observer(source, runDate) : null;
    checkCustody = !!intake;
    if (intake?.kind === "resume") return { source, items: [], ok: false, publisherOwned: true, failure: "publisher_intake_pending" };
    if (intake?.kind === "poll") {
      // Never mix legacy validators with a metadata-coverage receipt.
      prevState = {
        platformChecked: true,
        etag: intake.headers.get("If-None-Match") ?? undefined,
        lastModified: intake.headers.get("If-Modified-Since") ?? undefined,
      };
    }
    // A legacy ETag alone says nothing about this channel's platform.
    const mayContinue = durableCapture && permitsFeedContinuation(source, knownFeedOnly);
    const origin = new URL(source.feedUrl).origin;
    const pending = prevState?.continuation;
    const continuation = mayContinue && pending?.origin === origin && sameScopedFeedPage(pending.url, origin)
      ? pending : undefined;
    const useValidators = (!durableCapture || (!!prevState?.captureCoverage && !continuation)) &&
      source.adapter !== "xworkmind_ranking" &&
      (source.adapter === "apple_podcasts_episodes" || prevState?.platformChecked);
    if (useValidators && prevState?.etag) {
      headers["If-None-Match"] = prevState.etag;
    }
    if (useValidators && prevState?.lastModified) {
      headers["If-Modified-Since"] = prevState.lastModified;
    }

    const { response: resp, finalUrl } = await fetchFeedResponse(continuation?.url ?? source.feedUrl, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers,
    }, 5, continuation?.origin);
    if (intake?.kind === "poll") {
      try {
        const observed = await intake.accept(resp, finalUrl);
        if (observed.kind === "feed_only") return {
          source, items: [], ok: false, publisherOwned: true, rssOnlyOrigins: [source.domain], failure: "publisher_feed_only",
        };
        if (observed.kind === "unchanged") return { source, items: [], ok: true, publisherOwned: true, publisherBinding: intake.binding, notModified: true };
        return { source, items: observed.items, ok: true, publisherOwned: true, publisherBinding: intake.binding };
      } finally {
        if (!resp.bodyUsed) await resp.body?.cancel().catch(() => {});
      }
    }
    if (resp.status === 304) {
      await resp.body?.cancel().catch(() => {});
      if (!headers["If-None-Match"] && !headers["If-Modified-Since"]) {
        return { source, items: [], ok: false, failure: "feed_validator_unbound" };
      }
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
      return {
        source, items: [], ok: false, failure: `http_${resp.status}`,
        continuationGone: !!continuation && [404,410].includes(resp.status),
      };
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

    const envelope = await readFeedEnvelope(resp, { timeoutMs });
    if (completeRss && envelope.clipped && !durableCapture) return { source, items: [], ok: false, failure: "partial_feed" };
    let rawCount: number | undefined;
    const countEntries = (count: number) => { rawCount = count; };
    const channel = completeRss
      ? parseCompleteCanonicalFeed(envelope.text, source.feedUrl, countEntries)
      : readSourceFeed(envelope.text, source, countEntries);
    // A continuation (even its final page) is not a full source observation
    // for this run. It must never be recorded as a verified empty source.
    const settlement = !channel ? "invalid_feed" : envelope.clipped || !!channel.next_page_url || !!continuation
      ? "sampled" : rawCount === 0 ? "verified_empty_feed" : "parsed";
    const items = feedArticles(channel, source, nowIso, completeRss, durableCapture);
    // Trust channel identity even if every entry is filtered out. Never
    // promote a third-party URL found in the body to a platform record.
    const feedOnlyChannel = substackChannel(channel?.generator, source.feedUrl, finalUrl);
    const origins = feedOnlyChannel && !source.isLinkAggregator
      ? verifiedRssOnlyOrigins(source.domain, source.feedUrl, finalUrl, channel?.generator)
      : [];
    // Learn channel authority from the head before staging any next page.
    // Native, configured, and previously verified RSS-only feeds stay head-only.
    const advertised = channel?.next_page_url;
    const next = mayContinue && channel?.format !== "json" && !feedOnlyChannel && sameScopedFeedPage(finalUrl, origin)
      ? advertised : undefined;
    const seen = durableCapture ? [...new Set([...continuation?.seen ?? [], readingDigest(finalUrl)])] : [];
    const nextCursor = next && !envelope?.clipped && sameScopedFeedPage(next, origin) && !seen.includes(readingDigest(next))
      ? { url: next, origin, seen, etag: continuation ? continuation.etag : etag,
          lastModified: continuation ? continuation.lastModified : lastModified } : undefined;
    return {
      source, items, settlement, rawEntries: channel ? rawCount : undefined, ok: items.length > 0 || (durableCapture && !!channel),
      rssOnlyOrigins: origins, etag: continuation ? continuation.etag : etag,
      lastModified: continuation ? continuation.lastModified : lastModified,
      captureComplete: durableCapture && !!channel && !envelope.clipped && !advertised,
      captureContinued: !!continuation, continuation: nextCursor,
      failure: envelope.clipped ? "partial_feed" : advertised && !nextCursor ? "feed_continuation_unavailable"
        : items.length ? undefined : "no_eligible_items",
    };
  } catch {
    return { source, items: [], ok: false, ...(checkCustody ? { publisherOwned: true as const } : {}),
      failure: controller.signal.aborted ? "timeout" : "fetch_or_parse_error" };
  } finally {
    clearTimeout(timer);
  }
}

export { directoryFeedKey as normalizeDiscoverDirectoryFeedKey } from "./article-identity";

export function sourceStateDigestWithFeedKey(source: DiscoverSourceDef, feedKey: string): string {
  return readingDigest(JSON.stringify([feedKey, source.domain, source.adapter ?? "rss"]));
}

export function sourceStateDigest(source: DiscoverSourceDef): string {
  return sourceStateDigestWithFeedKey(source, directoryFeedKey(source.feedUrl));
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

export type SourcePollingDisposition = "active" | "withdrawn" | "paused" | "unverified" | "policy_hold";

// Use the same read-only decision for origin attempts and their receipts.
// Removing list membership may undo only this overlay, never durable lifecycle.
export function sourcePollingDisposition(
  source: Pick<DiscoverSourceDef, "domain" | "feedUrl" | "isActive">,
  lifecycle: { is_active: boolean; is_withdrawn: boolean } | undefined,
  hasCurrentAuthority: boolean,
  policy?: ReadonlySet<string>,
): SourcePollingDisposition {
  if (lifecycle?.is_withdrawn === true) return "withdrawn";
  if (lifecycle?.is_active === false) return "paused";
  if (!hasCurrentAuthority) return "unverified";
  if (source.isActive === false) return "paused";
  if (discoverOwnerPaywallHeld(source.domain, policy) || discoverOwnerPaywallUrl(source.feedUrl, policy)) return "policy_hold";
  return "active";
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
  const guarded = new Set<string>();
  const distinct = new Map<string, Set<string>>();
  const feedKeyCache = new Map<string, string>();
  const cachedFeedKey = (raw: string): string => {
    let cached = feedKeyCache.get(raw);
    if (cached === undefined) {
      cached = directoryFeedKey(raw);
      feedKeyCache.set(raw, cached);
    }
    return cached;
  };
  // Legacy folded names can deny unsafe fallback adoption, never establish
  // a positive match. Distinct operator-approved endpoints remain distinct.
  for (const row of postgresSources) {
    const key = cachedFeedKey(row.feed_url);
    if (!key) continue;
    const fold = key.toLowerCase();
    const aliases = distinct.get(fold) ?? new Set<string>();
    aliases.add(key);
    distinct.set(fold, aliases);
  }
  for (const source of fallbackSources) {
    const key = cachedFeedKey(source.feedUrl);
    if (!key) continue;
    const fold = key.toLowerCase();
    const peers = distinct.get(fold);
    if (source.isActive === false || source.blockerNote || source.isLinkAggregator ||
        source.adapter === "publication_index" || source.sourceCategory === "substack") guarded.add(fold);
    if (peers && !peers.has(key)) continue;
    merged.set(key, merged.get(key)?.isActive === false ? { ...source, isActive: false } : source);
  }
  for (const row of postgresSources) {
    const key = cachedFeedKey(row.feed_url);
    if (!key) continue;
    const fallback = merged.get(key);
    const fold = key.toLowerCase();
    const split = (distinct.get(fold)?.size ?? 0) > 1;
    const granted = row.is_active === true && row.is_withdrawn === false &&
      (fallback != null || !guarded.has(fold)) && fallback?.isActive !== false;
    // The database represents public indexes as curated lists. Keep their pinned
    // endpoint and parser when applying operator withdrawal and budget settings.
    if (fallback?.adapter === "publication_index") {
      merged.set(key, {
        ...fallback,
        isActive: granted,
        dailyCandidateBudget: Math.min(fallback.dailyCandidateBudget ?? 10, row.daily_candidate_budget || 10),
      });
      continue;
    }
    merged.set(key, {
      // Colliding slugs may previously have represented their sibling feed.
      // Do not inherit legacy validators or old articles across that boundary.
      slug: fallback?.slug || (split ? row.slug + "-" + readingDigest(key).slice(0, 16) : row.slug),
      name: row.name || fallback?.name || row.slug,
      domain: (row.domain || fallback?.domain || "").trim().toLowerCase(),
      feedUrl: row.feed_url,
      topics: Array.isArray(row.topics) && row.topics.length > 0 ? row.topics : fallback?.topics || [],
      defaultAuthor: row.default_author || fallback?.defaultAuthor,
      kind: row.kind || fallback?.kind || "publisher",
      qualityWeight: fallback?.qualityWeight ?? row.quality_weight ?? 0.85,
      typicalReadMinutes: fallback?.typicalReadMinutes ?? row.typical_read_minutes ?? 10,
      adapter: discoverDirectoryAdapter(row.adapter || fallback?.adapter),
      sourceCategory:
        fallback?.sourceCategory === "substack" ||
        discoverDirectoryCategory(row.source_category) === "substack" ||
        rssOnly(row.domain) ||
        rssOnly(row.feed_url)
          ? "substack"
          : fallback?.sourceCategory || discoverDirectoryCategory(row.source_category),
      // PostgreSQL lifecycle can pause or retire a source, but it must not reactivate an embedded
      // source that failed validation. Reactivating a blocked fallback requires refreshing the
      // validated source contract, not merely mirroring an Edge-created database row.
      isActive: granted,
      isLinkAggregator: fallback?.isLinkAggregator,
      dailyCandidateBudget: row.daily_candidate_budget || fallback?.dailyCandidateBudget,
      validationProvenance: fallback?.validationProvenance,
      termsUrl: fallback?.termsUrl,
      blockerNote: fallback?.blockerNote,
      advisoryNote: fallback?.advisoryNote,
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

export function isRecentAssessment(item: DiscoverCatalogArticle, nowMs = Date.now()) {
  const age = nowMs - Date.parse(item.jev_assessed_at || "");
  return age >= 0 && age < 7 * 86400_000;
}

type SourceCaptureRow = Awaited<ReturnType<typeof fetchSingleFeed>> & {
  operatorIncomplete?: { reason: "source_continuation_gone" | "source_continuation_incomplete"; cursor?: FeedContinuation };
};
type SourceCaptureBatch = SourceCaptureRow[];
type FeedReviewMetrics = Awaited<ReturnType<typeof assessCatalogBatch>>;
// 160 items = 2 parallel Jev waves (10 items/call * 8 concurrency) so mid-batch
// crashes lose at most 1 chunk and confirmed chunks replay with zero duplicate spend.
const REVIEW_CHECKPOINT_CHUNK_SIZE = DEFAULT_JEV_ARTICLE_BATCH_SIZE * DEFAULT_JEV_BATCH_CONCURRENCY * 2;
const MAX_REVIEW_RECOVERY_ATTEMPTS = 2;

type CaptureReviewState = {
  input: string;
  attempts: number;
  complete: boolean;
  rows: DiscoverCatalogArticle[];
  metrics: FeedReviewMetrics;
};
type LegacyCaptureReviewState = {
  input: string;
  identities: string[];
  result?: { rows: DiscoverCatalogArticle[]; metrics: FeedReviewMetrics };
};
type CaptureWork = {
  day: string;
  scope: string;
  id: string;
  settled: SourceCaptureBatch;
  recovered?: DiscoverCatalogArticle[];
  parked?: DiscoverCatalogArticle[];
  review?: CaptureReviewState | LegacyCaptureReviewState;
};
type CaptureCheckpoint = { value: CaptureWork; etag: string };
type ClosedCaptureCheckpoint = { closed: true; day: string; id: string; parked?: DiscoverCatalogArticle[] };
type CaptureHead = CaptureCheckpoint | { closed: ClosedCaptureCheckpoint; etag: string };
const captureWorkKey = DAILY_READING_ROOT + "feed-capture-current.json";
const captureWorkIdentity = ({ day, scope, settled, recovered, parked }: Omit<CaptureWork, "id" | "review">) =>
  readingDigest(JSON.stringify([day, scope, settled, recovered, parked]));

const emptyFeedReviewMetrics = (): FeedReviewMetrics => ({
  jevEnrichedCount: 0,
  jevBatchRequestCount: 0,
  jevInputTokens: 0,
  jevOutputTokens: 0,
  jevEstimatedCostUsd: 0,
  jevLastError: null,
});

function normalizeCaptureReview(
  review: CaptureReviewState | LegacyCaptureReviewState | undefined,
): CaptureReviewState | undefined {
  if (!review) return undefined;
  if ("complete" in review && Array.isArray(review.rows)) {
    return {
      input: review.input,
      attempts: Number.isInteger(review.attempts) && review.attempts > 0 ? review.attempts : 1,
      complete: review.complete === true,
      rows: review.rows,
      metrics: review.metrics ?? emptyFeedReviewMetrics(),
    };
  }
  if ("result" in review && review.result) {
    return {
      input: review.input,
      attempts: 1,
      complete: true,
      rows: review.result.rows,
      metrics: review.result.metrics,
    };
  }
  return {
    input: review.input,
    attempts: 1,
    complete: false,
    rows: [],
    metrics: emptyFeedReviewMetrics(),
  };
}

async function readCaptureCheckpoint(bucket: R2Bucket): Promise<CaptureHead | undefined> {
  const stored = await bucket.get(captureWorkKey);
  if (!stored) return undefined;
  const value = await stored.json<CaptureWork | ClosedCaptureCheckpoint>();
  if (!stored.etag || !/^\d{4}-\d{2}-\d{2}$/.test(value.day) || !/^[a-f0-9]{64}$/.test(value.id)) {
    throw Error("discover_capture_checkpoint_changed");
  }
  if ("closed" in value) {
    if (value.closed !== true) throw Error("discover_capture_checkpoint_changed");
    return { closed: value, etag: stored.etag };
  }
  if (!/^[a-f0-9]{64}$/.test(value.scope) || !Array.isArray(value.settled) ||
      value.id !== captureWorkIdentity(value)) {
    throw Error("discover_capture_checkpoint_changed");
  }
  return { value, etag: stored.etag };
}

async function saveCaptureCheckpoint(bucket: R2Bucket, value: CaptureWork, prior?: CaptureHead) {
  const stored = await bucket.put(captureWorkKey, JSON.stringify(value), {
    onlyIf: prior ? { etagMatches: prior.etag } : { etagDoesNotMatch: "*" },
  }) as { etag?: string } | null;
  if (!stored?.etag) throw Error("discover_capture_checkpoint_changed");
  return { value, etag: stored.etag };
}

const assessmentIdentity = (row: DiscoverCatalogArticle) => readingDigest(JSON.stringify([
  JEV_ARTICLE_INTEL_VERSION, row.daily_feed_key, row.canonical_url, row.source_slug, row.source_name,
  row.source_domain, row.title, row.summary, row.author_name, row.published_at,
]));

async function applyConfirmedReview(
  row: DiscoverCatalogArticle,
  decision: DiscoverCatalogArticle | undefined,
): Promise<boolean> {
  if (!decision?.jev_assessed || !isRecentAssessment(decision) ||
      decision.jev_intel_version !== JEV_ARTICLE_INTEL_VERSION ||
      !await matchesCatalogJevEvidence(row, decision)) {
    return false;
  }
  // Copy only confirmed assessment fields; never restore authority or card metadata.
  for (const [field, value] of Object.entries(decision)) {
    if (field.startsWith("jev_")) Object.assign(row, { [field]: value });
  }
  row.topics = Array.from(new Set([
    decision.jev_primary_topic,
    ...(decision.jev_secondary_topics ?? []),
    ...row.topics,
  ].filter((value): value is string => Boolean(value)))).slice(0, 5);
  return true;
}

async function sealCaptureCheckpoint(bucket: R2Bucket, day: string, id: string) {
  const current = await readCaptureCheckpoint(bucket);
  if (!current || "closed" in current || current.value.day !== day || current.value.id !== id) return;
  await bucket.put(captureWorkKey, JSON.stringify({
    closed: true, day, id, ...(current.value.parked?.length ? { parked: current.value.parked } : {}),
  } satisfies ClosedCaptureCheckpoint), {
    onlyIf: { etagMatches: current.etag },
  });
}

async function recoverOrdinaryCapture(
  work: CaptureWork | ClosedCaptureCheckpoint, active: Set<string>, withdrawn: Set<string>, rawCommitted: boolean,
) {
  const live = "settled" in work && !rawCommitted ? work : undefined;
  const previous = live?.settled.filter(result => active.has(sourceStateDigest(result.source))) ?? [];
  const recovered = new Map<string, DiscoverCatalogArticle>();
  const parked = new Map<string, DiscoverCatalogArticle>();
  const priorReview = live ? normalizeCaptureReview(live.review) : undefined;
  const exactReview = new Map(priorReview?.rows.map(row => [assessmentIdentity(row), row]));
  const raw = [...work.parked ?? [], ...live?.recovered ?? [], ...live?.settled.flatMap(result => result.items.map(row => ({
    ...row, daily_feed_key: sourceStateDigest(result.source),
  }))) ?? []];
  for (const row of raw) {
    if (!row.daily_feed_key || withdrawn.has(row.daily_feed_key)) continue;
    await applyConfirmedReview(row, exactReview.get(assessmentIdentity(row)));
    if (active.has(row.daily_feed_key)) recovered.set(row.canonical_url, row);
    else parked.set(JSON.stringify([row.daily_feed_key, row.canonical_url]), row);
  }
  return { rows: [...recovered.values()], parked: [...parked.values()], previous };
}

async function assessCaptured(
  env: DiscoverEnv,
  checkpoint: CaptureCheckpoint,
  rows: DiscoverCatalogArticle[],
  canAssess: boolean,
): Promise<FeedReviewMetrics> {
  const input = readingDigest(JSON.stringify(rows.map(assessmentIdentity).sort()));
  const prior = normalizeCaptureReview(checkpoint.value.review);
  const confirmed = new Map<string, DiscoverCatalogArticle>();
  for (const row of prior?.rows ?? []) confirmed.set(assessmentIdentity(row), row);

  const remaining: DiscoverCatalogArticle[] = [];
  for (const row of rows) {
    if (!await applyConfirmedReview(row, confirmed.get(assessmentIdentity(row)))) {
      remaining.push(row);
    }
  }

  const totals: FeedReviewMetrics = prior ? { ...prior.metrics } : emptyFeedReviewMetrics();
  const finishMetrics = (overrideError?: string | null): FeedReviewMetrics => ({
    ...totals,
    jevEnrichedCount: prior?.input === input && remaining.length === 0
      ? totals.jevEnrichedCount
      : rows.filter(row => row.jev_assessed).length,
    jevLastError: overrideError ?? totals.jevLastError,
  });

  if (remaining.length === 0 || (prior?.complete && prior.input === input)) {
    return finishMetrics();
  }
  if (!canAssess) {
    return finishMetrics(isEdgeCostKillSwitchActive(env) ? "kill_switch_active" : totals.jevLastError);
  }
  if (prior && !prior.complete && prior.attempts >= MAX_REVIEW_RECOVERY_ATTEMPTS) {
    // Bounded retry ceiling prevents crash loops from causing paid retry storms
    // without permanently poisoning items; unconfirmed rows retry cleanly next cycle.
    return finishMetrics(totals.jevLastError || "review_retry_budget_exhausted");
  }

  const attempts = (prior?.attempts ?? 0) + 1;
  let currentCheckpoint = await saveCaptureCheckpoint(env.CONTENT_BUCKET!, {
    ...checkpoint.value,
    review: { input, attempts, complete: false, rows: [...confirmed.values()], metrics: { ...totals } },
  }, checkpoint);

  for (let start = 0; start < remaining.length; start += REVIEW_CHECKPOINT_CHUNK_SIZE) {
    const chunk = remaining.slice(start, start + REVIEW_CHECKPOINT_CHUNK_SIZE);
    const chunkMetrics = await assessCatalogBatch(env, chunk);
    for (const row of chunk) {
      if (row.jev_assessed) confirmed.set(assessmentIdentity(row), row);
    }
    totals.jevBatchRequestCount += chunkMetrics.jevBatchRequestCount;
    totals.jevEnrichedCount += chunkMetrics.jevEnrichedCount;
    totals.jevInputTokens += chunkMetrics.jevInputTokens;
    totals.jevOutputTokens += chunkMetrics.jevOutputTokens;
    totals.jevEstimatedCostUsd += chunkMetrics.jevEstimatedCostUsd;
    if (chunkMetrics.jevLastError) totals.jevLastError = chunkMetrics.jevLastError;

    const hardStop = Boolean(
      chunkMetrics.jevLastError && (
        chunkMetrics.jevEnrichedCount === 0 ||
        chunkMetrics.jevLastError.includes("budget_exceeded") ||
        chunkMetrics.jevLastError.includes("kill_switch")
      )
    );
    const isFinalChunk = start + REVIEW_CHECKPOINT_CHUNK_SIZE >= remaining.length || hardStop;
    currentCheckpoint = await saveCaptureCheckpoint(env.CONTENT_BUCKET!, {
      ...currentCheckpoint.value,
      review: {
        input,
        attempts,
        complete: isFinalChunk,
        rows: [...confirmed.values()],
        metrics: { ...totals },
      },
    }, currentCheckpoint);
    if (hardStop) break;
  }

  return totals;
}

type OperatorCapture = { bucket: R2Bucket; prefix: string; allowPartial: boolean };

async function readOperatorSource(
  { bucket, prefix }: OperatorCapture, source: DiscoverSourceDef, now: string, feedOnly?: ReadonlySet<string>,
) {
  const digest = sourceStateDigest(source);
  const key = prefix + "/source-" + digest + ".json";
  const existing = await bucket.get(key);
  const previous = await existing?.json<SourceCaptureRow>();
  if (existing && (!existing.etag || !previous || sourceStateDigest(previous.source) !== digest)) {
    throw Error("discover_operator_capture_unbound");
  }
  const mayContinue = permitsFeedContinuation(source, feedOnly);
  const restrictedPrior = !mayContinue && !!(previous?.continuation || previous?.captureContinued ||
    previous?.operatorIncomplete?.cursor);
  if (previous && !restrictedPrior && !previous.continuation && !previous.indexContinuation?.pending.length) return previous;
  const pendingFeed = mayContinue ? previous?.continuation : undefined;
  const state: SourceConditionalState | undefined = previous
    ? { sourceDigest: digest, continuation: pendingFeed,
        indexContinuation: previous.indexContinuation?.pending.length
          ? { ...previous.indexContinuation, resume: true } : undefined } : undefined;
  const next = await fetchSingleFeed(source, now, state, undefined, undefined, ordinaryRss(source), true, feedOnly);
  const rows = new Map((restrictedPrior ? [] : previous?.items ?? []).map(row => [row.canonical_url, row]));
  for (const row of next.items) rows.set(row.canonical_url, row);
  const missingFeedPage = next.failure === "partial_feed" ||
    (mayContinue && !next.rssOnlyOrigins?.length && next.failure === "feed_continuation_unavailable") ||
    (!!pendingFeed && !next.captureComplete && !next.continuation && (!!next.continuationGone || next.ok));
  const settled: SourceCaptureRow = {
    ...next, ok: next.ok || (!restrictedPrior && !!previous?.ok), items: [...rows.values()],
    // A clipped or withdrawn page is not end-of-feed. Keep its exact prior
    // cursor as held evidence but don't automatically repeat a terminal request.
    ...(missingFeedPage ? { operatorIncomplete: {
      reason: next.continuationGone ? "source_continuation_gone" : "source_continuation_incomplete",
      ...(pendingFeed ? { cursor: pendingFeed } : {}),
    } } : {}),
    continuation: next.continuation ??
      (!missingFeedPage && !next.ok && !next.continuationGone ? pendingFeed : undefined),
  };
  const committed = await bucket.put(key, JSON.stringify(settled), {
    onlyIf: existing ? { etagMatches: existing.etag } : { etagDoesNotMatch: "*" },
  });
  if (!committed) throw Error("discover_operator_capture_changed");
  return settled;
}

export async function hasPendingDiscoverCaptureCheckpoint(env: DiscoverEnv, day: string): Promise<boolean> {
  if (!env.CONTENT_BUCKET || !/^\d{4}-\d{2}-\d{2}$/.test(day)) return false;
  if ((await dailyDiscoverCollectionState(env, day)) !== "due") return false;
  const head = await readCaptureCheckpoint(env.CONTENT_BUCKET).catch(() => undefined);
  return Boolean(head && "value" in head && head.value.day === day);
}

export async function refreshDiscoverCatalog(
  env: DiscoverEnv,
  ctx?: ExecutionContext,
  sources: readonly DiscoverSourceDef[] = CURATED_DISCOVER_SOURCES,
  options?: {
    dailyRunDate?: string;
    enrichCovers?: boolean;
    isolated?: boolean;
    publisherFeedsOnly?: boolean;
    indexedOnly?: boolean;
    retrySlugs?: ReadonlySet<string>;
    observer?: PublisherObserver;
    operatorCapture?: OperatorCapture;
    ownerPaywallPolicy?: ReadonlySet<string>;
    maxSubrequestsPerInvocation?: number;
    maxWallClockMsPerInvocation?: number;
    checkpointFlushEverySources?: number;
    domainConcurrency?: number;
    skipYieldCycleEnqueue?: boolean;
  }
): Promise<DiscoverCatalogSnapshot> {
  const startedAt = Date.now();
    const nowIso = new Date().toISOString();
    const runDateUtc = options?.dailyRunDate || nowIso.slice(0, 10);
    const ownerPaywallPolicy = options?.ownerPaywallPolicy;

    // Load prior valid catalog & source conditional headers (ETag/Last-Modified) so 304/failures
    // retain previous valid metadata instead of dropping items or escalating to paid providers.
    // 文章首次收录成功后，禁止再次检查文章状态或回源。只有管理员明确撤回或更新才能改变已收录版本。
    const settledArticles = await storedArticleDigests(env.CONTENT_BUCKET ?? options?.operatorCapture?.bucket);
    const settledArticle = (item: DiscoverCatalogArticle) => settledArticles.has(readingDigest(item.canonical_url));
    const scheduled = env.DISCOVER_AUTOMATIC_READING === "true" && !!options?.dailyRunDate && !options.isolated;
    // The automatic-reading switch selects the publishing path, not whether
    // a real daily collection may preserve its source continuation.
    const durableCapture = !!options?.dailyRunDate && !!env.CONTENT_BUCKET && !options.isolated && !options.observer;
    const operatorCapture = options?.isolated ? options.operatorCapture : undefined;
    const completeOrdinaryCapture = durableCapture || !!operatorCapture;
    let priorItems: DiscoverCatalogArticle[] = [];
    let priorSnapshot: DiscoverCatalogSnapshot | undefined;
    let catalogParent: string | undefined, stateParent: string | undefined;
    let sourceStates: Record<string, SourceConditionalState> = {};
    if (env.CONTENT_BUCKET) {
      try {
        const prevObj = await env.CONTENT_BUCKET.get(CATALOG_R2_KEY);
        if (prevObj) {
          catalogParent = prevObj.etag;
          const prevSnap = (await prevObj.json()) as DiscoverCatalogSnapshot;
          priorSnapshot = prevSnap;
          if (durableCapture && (!catalogParent || !Array.isArray(prevSnap?.items) ||
              (prevSnap.daily_run_date && prevSnap.daily_run_date > runDateUtc))) throw Error("discover_capture_catalog_changed");
          if (Array.isArray(prevSnap?.items)) {
            priorItems = prevSnap.items;
          }
        }
      } catch {
        if (durableCapture) throw Error("discover_capture_catalog_unavailable");
      }
      try {
        const stObj = await env.CONTENT_BUCKET.get(SOURCE_STATE_R2_KEY);
        if (stObj && !options?.isolated) {
          stateParent = stObj.etag;
          sourceStates = (await stObj.json()) as Record<string, SourceConditionalState>;
          if (durableCapture && (!stateParent || !sourceStates || typeof sourceStates !== "object" ||
              Array.isArray(sourceStates))) throw Error("discover_capture_source_state_changed");
        }
      } catch {
        if (durableCapture) throw Error("discover_capture_source_state_unavailable");
        sourceStates = {};
      }
    }

    if (durableCapture) {
      const persisted = capturedCoverage(priorItems);
      for (const [slug, state] of Object.entries(sourceStates)) {
        if ((state.captureCoverage || state.continuation) &&
            (!state.sourceDigest || persisted.get(state.sourceDigest) !== state.captureCoverage)) {
          sourceStates[slug] = { ...state, captureCoverage: undefined, continuation: undefined };
        }
      }
    }
    const shouldReadPostgresDirectory = sources === CURATED_DISCOVER_SOURCES;
    const requiresDirectoryAuthority = (env.DISCOVER_AUTOMATIC_READING === "true" || options?.isolated === true) && shouldReadPostgresDirectory;
    const current = scheduled && requiresDirectoryAuthority ? "current" : undefined;
    const [rawLifecycleStates, directoryResult] = await Promise.all([
      fetchDiscoverCatalogSourceStates(env, current),
      shouldReadPostgresDirectory
        ? fetchDiscoverCatalogSourceDirectoryWithPolicy(env, current)
        : Promise.resolve({ sources: [] as DiscoverCatalogSourceDirectoryEntry[], operatingPolicy: undefined as DiscoverOperatingPolicy | undefined }),
    ]);
    const postgresDirectory = directoryResult.sources;
    const operatingPolicy =
      directoryResult.operatingPolicy ?? (await loadDiscoverOperatingPolicy(env, { fresh: true }));
    if ((options?.isolated || requiresDirectoryAuthority) && (!rawLifecycleStates.size || !postgresDirectory.length)) {
      throw new Error("free_refresh_directory_unavailable");
    }
    const mergedDirectorySources = shouldReadPostgresDirectory
      ? mergeDiscoverSourceDirectories(sources, postgresDirectory)
      : sources;
    const { sources: directorySources, lifecycleStates } = applyOperatingPolicyToSources(
      mergedDirectorySources,
      rawLifecycleStates,
      operatingPolicy,
    );
    const exactDirectoryFeeds = new Set(postgresDirectory.map(row => directoryFeedKey(row.feed_url)));
    for (const override of operatingPolicy.source_overrides) {
      if (override.feed_url_override && exactDirectoryFeeds.has(directoryFeedKey(override.target_feed_url))) {
        exactDirectoryFeeds.add(directoryFeedKey(override.feed_url_override));
      }
    }
    const activeSources: DiscoverSourceDef[] = [];
    const skippedInactiveSources: string[] = [];
    const dispositions = new Map<DiscoverSourceDef, SourcePollingDisposition>();
    for (const src of directorySources) {
      if (options?.isolated && options.publisherFeedsOnly && src.validationProvenance !== PUBLISHER_FEED_AUDIT) continue;
      if (options?.isolated && options.indexedOnly && src.validationProvenance !== INDEX_AUDIT) continue;
      if (options?.isolated && options.retrySlugs && !options.retrySlugs.has(src.slug)) continue;
      const feed = directoryFeedKey(src.feedUrl);
      const lifecycle = lifecycleStates.get(feed);
      const hasCurrentAuthority = !requiresDirectoryAuthority || (!!lifecycle && exactDirectoryFeeds.has(feed));
      const disposition = sourcePollingDisposition(src, lifecycle, hasCurrentAuthority, ownerPaywallPolicy);
      dispositions.set(src, disposition);
      if (disposition === "active") {
        activeSources.push(src);
      } else {
        skippedInactiveSources.push(src.slug);
      }
    }

    const declarations = directorySources
      .filter(s => s.sourceCategory === "substack" || rssOnly(s.feedUrl))
      .map(s => s.domain);
    const feedOnlyBase = durableCapture ? await rssOnlyOrigins(env.CONTENT_BUCKET, declarations) :
      operatorCapture ? await rssOnlyOrigins(operatorCapture.bucket) : undefined;
    const budgetRotation = Math.floor(Date.parse(runDateUtc) / 86400_000) || 0;
    const sourceBudgetAllocations = completeOrdinaryCapture
      ? allocateDiscoverSourceCandidateBudgets(activeSources, DISCOVER_CONTRACT.dailyCandidateMax, budgetRotation, {
          excludeRssOnly: true,
          rssOnlyHosts: feedOnlyBase,
        })
      : allocateDiscoverSourceCandidateBudgets(activeSources, DISCOVER_CONTRACT.dailyCandidateMax, budgetRotation);
    const budgetedActiveSources = activeSources.map((source) => {
      const allocated = sourceBudgetAllocations.get(source.slug);
      // Preserve bounded RSS metadata capture for rss-only sources without diluting article budgets.
      const captureBudget =
        completeOrdinaryCapture && isRssOnlyDiscoverSource(source, feedOnlyBase)
          ? Math.min(10, resolveDiscoverSourceItemBudget(source))
          : (allocated ?? resolveDiscoverSourceItemBudget(source));
      return {
        ...source,
        dailyCandidateBudget: captureBudget,
      };
    });
    const sourcesByDomain = new Map<string, typeof budgetedActiveSources>();
    for (const source of budgetedActiveSources) {
      if (!source.dailyCandidateBudget && !(completeOrdinaryCapture && supportsDurableCapture(source))) continue;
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
    const captureScope = durableCapture ? readingDigest(JSON.stringify(activeSources.map(
      source => sourceStateDigest(source)
    ).sort())) : "";
    const captureBucket = durableCapture ? env.CONTENT_BUCKET : undefined;
    const captureHead = captureBucket ? await readCaptureCheckpoint(captureBucket) : undefined;
    const storedDay = captureHead && ("closed" in captureHead ? captureHead.closed.day : captureHead.value.day);
    if (storedDay && storedDay > runDateUtc) throw Error("discover_capture_checkpoint_changed");
    if (captureHead && storedDay === runDateUtc) {
      const id = "closed" in captureHead ? captureHead.closed.id : captureHead.value.id;
      // A wholly empty capture has a durable marker/outbox but deliberately
      // does not replace the last nonempty raw catalog. Its exact receipt is
      // therefore also the replay witness, including a lost marker ACK.
      const marker = await captureBucket?.get(dailyRunMarkerKey(runDateUtc));
      if (marker?.customMetadata?.source_capture === "verified_empty") {
        const receipt = await marker.json<Omit<DiscoverCatalogSnapshot, "items"> & {
          run_date: string; completed_at: string; sourceSettlement?: unknown; publisherCapture?: unknown;
          captureIntake?: { runDate: string; syncKey: string; outboxFingerprint: string; settlementDigest: string };
          zero_background_ai?: unknown;
        }>();
        if (receipt.run_date !== runDateUtc || receipt.daily_run_date !== runDateUtc ||
            receipt.capture_checkpoint_id !== id || receipt.collection_verified_empty !== true ||
            receipt.item_count !== 0 || receipt.captureIntake?.runDate !== runDateUtc ||
            receipt.captureIntake.syncKey !== `full:${runDateUtc}` ||
            !/^[a-f0-9]{64}$/.test(receipt.captureIntake.outboxFingerprint) ||
            !/^[a-f0-9]{64}$/.test(receipt.captureIntake.settlementDigest) ||
            !await exactEmptySourceCaptureRecorded(env, receipt.captureIntake, receipt.completed_at)) {
          throw Error("discover_capture_checkpoint_changed");
        }
        const { run_date, completed_at, sourceSettlement, publisherCapture, captureIntake, zero_background_ai,
          ...stats } = receipt;
        return { ...stats, items: [] };
      }
      if ("closed" in captureHead) {
        if (priorSnapshot?.daily_run_date === runDateUtc && priorSnapshot.capture_checkpoint_id === id && marker) return priorSnapshot;
        throw Error("discover_capture_checkpoint_changed");
      }
    }
    const open = captureHead && "value" in captureHead ? captureHead : undefined;
    let checkpoint = storedDay === runDateUtc ? open : undefined;
    const activeDigests = new Set(activeSources.map(sourceStateDigest));
    const withdrawnDigests = new Set(directorySources.filter(source =>
      lifecycleStates.get(directoryFeedKey(source.feedUrl))?.is_withdrawn === true).map(sourceStateDigest));
    const earlier = captureHead && ("closed" in captureHead ? captureHead.closed : captureHead.value);
    const interrupted = earlier && (storedDay !== runDateUtc || checkpoint?.value.scope !== captureScope)
      ? await recoverOrdinaryCapture(earlier, activeDigests, withdrawnDigests, priorSnapshot?.capture_checkpoint_id === earlier.id)
      : undefined;
    let recovered = interrupted?.rows ?? checkpoint?.value.recovered;
    const interruptedCursors = new Map(interrupted?.previous.filter(row => row.continuation)
      .map(row => [sourceStateDigest(row.source), row.continuation!]));
    // A registry change may block the previously staged source, not its
    // unrelated siblings. Never revive a captured row under a replaced slug.
    const settled: SourceCaptureBatch = checkpoint?.value.settled.filter(
      row => activeDigests.has(sourceStateDigest(row.source)),
    ) ?? [];
    const observed = new Set(settled.map(row => sourceStateDigest(row.source)));
    const pendingGroups = domainGroups
      .map(group => group.filter(source => !observed.has(sourceStateDigest(source))))
      .filter(group => group.length > 0);
    const carriedParked = interrupted?.parked ?? checkpoint?.value.parked ?? [];
    const enableBudgetYield = Boolean(
      durableCapture &&
      captureBucket &&
      (scheduled || options?.maxSubrequestsPerInvocation !== undefined || options?.maxWallClockMsPerInvocation !== undefined),
    );
    const maxSubrequests = Math.max(1, options?.maxSubrequestsPerInvocation ?? DISCOVER_CAPTURE_MAX_SUBREQUESTS);
    const maxWallClockMs = Math.max(1, options?.maxWallClockMsPerInvocation ?? DISCOVER_CAPTURE_MAX_WALL_CLOCK_MS);
    const flushEverySources = Math.max(1, options?.checkpointFlushEverySources ?? DISCOVER_CAPTURE_CHECKPOINT_BATCH_SIZE);
    const domainConcurrency = Math.max(1, options?.domainConcurrency ?? FEED_FETCH_DOMAIN_CONCURRENCY);

    let estimatedSubrequests = 0;
    let newlySettledCount = 0;
    let newlySettledSinceFlush = 0;
    let budgetExceeded = false;
    let pendingRemaining = false;
    let nextGroupIdx = 0;
    let checkpointWriteChain: Promise<void> = Promise.resolve();
    let checkpointWriteError: unknown = null;

    const flushIncrementalCheckpoint = (force: boolean): Promise<void> => {
      if (!durableCapture || !captureBucket) return Promise.resolve();
      if (!force && newlySettledSinceFlush < flushEverySources) return Promise.resolve();
      newlySettledSinceFlush = 0;
      const snapshotSettled = settled.slice();
      const nextWrite = checkpointWriteChain.then(async () => {
        if (checkpointWriteError) return;
        const capture = {
          day: runDateUtc,
          scope: captureScope,
          settled: snapshotSettled,
          ...(recovered?.length ? { recovered } : {}),
          ...(carriedParked.length ? { parked: carriedParked } : {}),
        };
        const id = captureWorkIdentity(capture);
        if (checkpoint?.value.id !== id) {
          checkpoint = await saveCaptureCheckpoint(
            captureBucket,
            { ...capture, id, review: checkpoint?.value.review },
            checkpoint ?? captureHead,
          );
          estimatedSubrequests += 1;
        }
      });
      checkpointWriteChain = nextWrite.catch((error) => {
        if (!checkpointWriteError) checkpointWriteError = error;
      });
      return nextWrite;
    };

    const estimateSourceSubrequests = (source: DiscoverSourceDef, row: SourceCaptureRow): number => {
      if (source.adapter === "hn_api") return 25;
      if (source.adapter === "publication_index") return 6;
      return row.continuation || row.captureContinued ? 4 : 2;
    };
    const isOverBudget = () =>
      enableBudgetYield &&
      newlySettledCount > 0 &&
      (estimatedSubrequests >= maxSubrequests || Date.now() - startedAt >= maxWallClockMs);

    const workerCount = Math.min(domainConcurrency, pendingGroups.length);
    await Promise.all(
      Array.from({ length: workerCount }, async () => {
        while (true) {
          if (checkpointWriteError || budgetExceeded) break;
          if (isOverBudget()) {
            budgetExceeded = true;
            break;
          }
          const groupIndex = nextGroupIdx++;
          if (groupIndex >= pendingGroups.length) break;
          const group = pendingGroups[groupIndex];
          for (let sourceIdx = 0; sourceIdx < group.length; sourceIdx += 1) {
            if (checkpointWriteError) break;
            if (sourceIdx > 0 && isOverBudget()) {
              budgetExceeded = true;
              pendingRemaining = true;
              break;
            }
            const source = group[sourceIdx];
            let row: SourceCaptureRow;
            if (operatorCapture && (ordinaryRss(source) || source.adapter === "publication_index")) {
              row = await readOperatorSource(operatorCapture, source, nowIso, feedOnlyBase);
            } else {
              const capture = durableCapture && ordinaryRss(source);
              const captureIndex = durableCapture && source.adapter === "publication_index";
              const interruptedIndex = captureIndex && interrupted?.previous.find(r =>
                sourceStateDigest(r.source) === sourceStateDigest(source))?.indexContinuation;
              const interruptedCursor = capture && interruptedCursors.get(sourceStateDigest(source));
              const state = interruptedCursor || interruptedIndex
                ? { ...sourceStates[source.slug], sourceDigest: sourceStateDigest(source),
                    ...(interruptedCursor ? { continuation: interruptedCursor } : {}),
                    ...(interruptedIndex ? { indexContinuation: interruptedIndex } : {}) }
                : sourceStates[source.slug];
              row = await fetchSingleFeed(source, nowIso, state,
                scheduled ? options?.observer : undefined, runDateUtc, capture, capture || captureIndex, feedOnlyBase);
            }
            settled.push(row);
            newlySettledCount += 1;
            newlySettledSinceFlush += 1;
            estimatedSubrequests += estimateSourceSubrequests(source, row);
            if (durableCapture && captureBucket && newlySettledSinceFlush >= flushEverySources) {
              await flushIncrementalCheckpoint(false).catch(() => undefined);
            }
          }
        }
      }),
    );
    await checkpointWriteChain;
    if (checkpointWriteError) throw checkpointWriteError;
    if (nextGroupIdx < pendingGroups.length) {
      pendingRemaining = true;
    }

    if (enableBudgetYield && pendingRemaining && captureBucket) {
      await flushIncrementalCheckpoint(true).catch(() => undefined);
      await checkpointWriteChain;
      if (checkpointWriteError) throw checkpointWriteError;
      if (env.IMPORT_QUEUE && !options?.skipYieldCycleEnqueue) {
        await env.IMPORT_QUEUE.send({ kind: "discover_cycle", day: runDateUtc });
      }
      const partialSynced = settled.filter(r => r.ok).length;
      const partialFailed = settled.filter(r => !r.ok).map(r => r.source.slug);
      return {
        version: 1,
        generated_at: nowIso,
        daily_run_date: runDateUtc,
        ...(scheduled ? { collection_only: true } : {}),
        collection_continuation_pending: true,
        ...(checkpoint ? { capture_checkpoint_id: checkpoint.value.id } : {}),
        cadence_hours: DISCOVER_CADENCE_HOURS,
        source_count: activeSources.length,
        synced_sources: partialSynced,
        skipped_inactive_sources: skippedInactiveSources,
        failed_sources: partialFailed,
        item_count: 0,
        items: [],
      };
    }

    // Queue retry resumes the exact isolated source receipts before assessment.
    // Never label scoped capture complete while remote work was only staged.
    const operatorIncomplete = operatorCapture ? settled.filter(row => row.operatorIncomplete).length : 0;
    const operatorResumable = operatorCapture
      ? settled.filter(row => row.continuation || row.indexContinuation?.pending.length).length : 0;
    const operatorPending = operatorIncomplete + operatorResumable;
    if (operatorResumable && !operatorCapture?.allowPartial) throw Error("discover_operator_capture_pending");
    const observedOrigins = settled.flatMap(r => r.rssOnlyOrigins ?? []);
    const feedOnly = feedOnlyBase && observedOrigins.every(host => rssOnly(host, feedOnlyBase)) ? feedOnlyBase :
      await rssOnlyOrigins(options?.isolated ? undefined : env.CONTENT_BUCKET,
        [...(operatorCapture ? feedOnlyBase ?? [] : []), ...declarations, ...observedOrigins]);

    const parkedByIdentity = new Map(carriedParked.map(row =>
      [JSON.stringify([row.daily_feed_key, row.canonical_url]), row] as const));
    if (durableCapture) {
      // Already committed pending review lives in the raw snapshot, not in
      // the compacted capture checkpoint. Only an exact, known lifecycle
      // pause may preserve that debt privately while another feed commits.
      const paused = new Map(directorySources.filter(source => {
        const feed = directoryFeedKey(source.feedUrl);
        const lifecycle = lifecycleStates.get(feed);
        return exactDirectoryFeeds.has(feed) && lifecycle?.is_active === false &&
          lifecycle.is_withdrawn === false && supportsDurableCapture(source);
      }).map(source => [source.slug, sourceStateDigest(source)] as const));
      for (const row of priorItems) {
        if (row.content_kind !== "article" || row.jev_assessed || !row.daily_feed_key ||
            paused.get(row.source_slug) !== row.daily_feed_key || rssOnlyItem(row, feedOnly) ||
            discoverOwnerPaywallHeld(row.source_domain, ownerPaywallPolicy) ||
            discoverOwnerPaywallUrl(row.canonical_url, ownerPaywallPolicy) ||
            isBlocklistedDomain(row.canonical_url, env.EXTRACTION_DOMAIN_BLOCKLIST, env.EXTRACTION_BLOCKLIST_EXTRA) ||
            isNonEssayDiscoverCandidate(row)) continue;
        parkedByIdentity.set(JSON.stringify([row.daily_feed_key, row.canonical_url]), row);
      }
    }
    // A definitive publisher removal on the reactivated exact feed discards
    // the recovered debt rather than bypassing ordinary raw retention.
    const gone = new Set(settled.filter(result => result.failure === "http_410")
      .map(result => sourceStateDigest(result.source)));
    const isGone = (row: DiscoverCatalogArticle) => !!row.daily_feed_key && gone.has(row.daily_feed_key);
    const removedDebt = !!recovered?.some(isGone) || [...parkedByIdentity.values()].some(isGone);
    recovered = recovered?.filter(row => !isGone(row));
    const parked = [...parkedByIdentity.values()].filter(row => !isGone(row));
    // A durable 410 is a change even when every poll in the wave failed.
    if (captureBucket && (removedDebt || settled.some(result => result.ok || result.indexContinuation) || recovered?.length)) {
      const capture = {
        day: runDateUtc, scope: captureScope, settled,
        ...(recovered?.length ? { recovered } : {}), ...(parked?.length ? { parked } : {}),
      };
      const id = captureWorkIdentity(capture);
      if (checkpoint?.value.id !== id) {
        checkpoint = await saveCaptureCheckpoint(captureBucket, {
          ...capture, id, review: checkpoint?.value.review,
        }, checkpoint ?? captureHead);
      }
    }
    if (checkpoint?.value.scope !== captureScope) checkpoint = undefined;
    const byUrl = new Map<string, DiscoverCatalogArticle>();
    // Partial observations never replace an exact source's prior raw cohort.
    const refreshedSourceSlugs = new Set<string>();
    for (const res of settled) {
      const missingRssCoverage = durableCapture && ordinaryRss(res.source) && !res.captureComplete;
      const index = res.indexEvidence;
      const missingIndexCoverage = durableCapture && res.source.adapter === "publication_index" &&
        (!!res.indexContinuation?.pending.length || !!(index && (index.partial || index.malformed || index.unavailable)));
      if (res.ok && !res.notModified && !res.captureContinued && !missingRssCoverage && !missingIndexCoverage && res.items.length > 0) {
        refreshedSourceSlugs.add(res.source.slug);
      }
    }
    const priorByUrl = new Map<string, DiscoverCatalogArticle>();
    const currentSlugs = new Map(activeSources.map(s => [s.slug, sourceStateDigest(s)]));
    const sampled = new Map(settled.map(res => [res.source.slug, res]));
    for (const oldItem of priorItems) {
      const conditional = sourceStates[oldItem.source_slug];
      const latest = sampled.get(oldItem.source_slug);
      // No legacy cache fallback for a changed, missing or failed enrollment.
      // Unbound legacy metadata is usable only on an actual recurring URL
      // or inside the existing feed-only quarantine, never on a failed poll.
      // This is a background sample, not a publication or rights decision.
      if (!currentSlugs.has(oldItem.source_slug) ||
          (conditional && conditional.sourceDigest !== currentSlugs.get(oldItem.source_slug)) ||
          (!conditional && !latest?.items.some(row => row.canonical_url === oldItem.canonical_url &&
            row.source_domain === oldItem.source_domain) &&
            !(scheduled && latest?.rssOnlyOrigins?.includes(oldItem.source_domain) && rssOnlyItem(oldItem, feedOnly))) ||
          (latest?.publisherOwned && (!latest.ok || !latest.publisherBinding)) ||
          conditional?.publisherBinding !== latest?.publisherBinding ||
          isBlocklistedDomain(oldItem.canonical_url, env.EXTRACTION_DOMAIN_BLOCKLIST, env.EXTRACTION_BLOCKLIST_EXTRA) ||
          discoverOwnerPaywallHeld(oldItem.source_domain, ownerPaywallPolicy) || discoverOwnerPaywallUrl(oldItem.canonical_url, ownerPaywallPolicy) || isNonEssayDiscoverCandidate(oldItem)) {
        continue;
      }
      priorByUrl.set(oldItem.canonical_url, oldItem);
      const unfinishedDurable = durableCapture && latest && supportsDurableCapture(latest.source) &&
        !oldItem.jev_assessed && oldItem.daily_feed_key === currentSlugs.get(oldItem.source_slug) &&
        latest.failure !== "http_410";
      if (!options?.isolated && (!refreshedSourceSlugs.has(oldItem.source_slug) || unfinishedDurable)) {
        byUrl.set(oldItem.canonical_url, oldItem);
      }
    }

    if (recovered) for (const row of recovered) {
      if (!row.daily_feed_key || currentSlugs.get(row.source_slug) !== row.daily_feed_key ||
          !activeDigests.has(row.daily_feed_key) || rssOnlyItem(row, feedOnly) ||
          discoverOwnerPaywallHeld(row.source_domain, ownerPaywallPolicy) || discoverOwnerPaywallUrl(row.canonical_url, ownerPaywallPolicy) ||
          isBlocklistedDomain(row.canonical_url, env.EXTRACTION_DOMAIN_BLOCKLIST, env.EXTRACTION_BLOCKLIST_EXTRA) ||
          isNonEssayDiscoverCandidate(row)) continue;
      for (const rows of [priorByUrl, byUrl]) {
        const current = rows.get(row.canonical_url);
        if (!current || (!current.jev_assessed && assessmentIdentity(current) === assessmentIdentity(row) &&
            row.jev_assessed)) rows.set(row.canonical_url, row);
      }
    }
    let syncedSources = 0;
    const failedSources: string[] = [];
    const failures = new Map<string, string>();
    const nextSourceStates: Record<string, SourceConditionalState> = { ...sourceStates };

    for (const res of settled) {
      // The manifest owner is the only authority for enrolled validators.
      // Never leave a stale legacy conditional usable after custody changes.
      if (res.publisherOwned) delete nextSourceStates[res.source.slug];
      if (res.ok) {
        syncedSources += 1;
        const legacyHeaders = !durableCapture || !ordinaryRss(res.source) || res.notModified;
        nextSourceStates[res.source.slug] = {
          sourceDigest: sourceStateDigest(res.source),
          publisherBinding: res.publisherBinding,
          etag: legacyHeaders ? res.etag : undefined,
          lastModified: legacyHeaders ? res.lastModified : undefined,
          captureCoverage: res.notModified ? sourceStates[res.source.slug]?.captureCoverage : undefined,
          continuation: res.continuation,
          indexContinuation: res.indexContinuation,
          lastRunDate: runDateUtc,
          platformChecked: !res.notModified || nextSourceStates[res.source.slug]?.platformChecked === true,
        };
        if (res.failure === "feed_continuation_unavailable" || res.failure === "partial_feed") {
          failures.set(res.source.slug, res.failure);
        }
      } else {
        if (durableCapture && res.source.adapter === "publication_index") {
          // The unresolved input is private and only tied to this exact index.
          nextSourceStates[res.source.slug] = {
            ...nextSourceStates[res.source.slug], sourceDigest: sourceStateDigest(res.source),
            indexContinuation: res.indexContinuation,
          };
        }
        if (res.continuationGone && nextSourceStates[res.source.slug]) {
          nextSourceStates[res.source.slug] = {
            ...nextSourceStates[res.source.slug], continuation: undefined, captureCoverage: undefined,
          };
        }
        failedSources.push(res.source.slug);
        failures.set(res.source.slug, res.failure ?? "unavailable");
      }
      for (const item of res.items) {
        if (discoverOwnerPaywallHeld(item.source_domain, ownerPaywallPolicy) || discoverOwnerPaywallUrl(item.canonical_url, ownerPaywallPolicy)) continue;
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
          !settledArticle(item) && priorAssessed?.jev_assessed === true &&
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
        mergedItem.daily_feed_key = sourceStateDigest(res.source);
        const existing = byUrl.get(item.canonical_url);
        if (!existing || mergedItem.quality_weight > existing.quality_weight ||
            (durableCapture && existing.source_slug === mergedItem.source_slug &&
              existing.daily_feed_key === mergedItem.daily_feed_key)) {
          byUrl.set(item.canonical_url, mergedItem);
        }
      }
    }

    const dailyCandidateCount = settled.reduce((sum, res) => sum + res.items.length, 0);
    // The daily limit paces inspection/classification, not valid raw capture.
    const candidateBudget = completeOrdinaryCapture
      ? { candidateCount: dailyCandidateCount,
          withinTargetBand: dailyCandidateCount >= DISCOVER_CONTRACT.dailyCandidateMin &&
            dailyCandidateCount <= DISCOVER_CONTRACT.dailyCandidateMax }
      : assertDiscoverCandidateBudget(dailyCandidateCount);

    const sortTimestamp = (item: DiscoverCatalogArticle): number =>
      Date.parse(item.published_at || item.discovered_at || "") || 0;

    const items = Array.from(byUrl.values())
      .sort((a, b) => sortTimestamp(b) - sortTimestamp(a));

    if (durableCapture) {
      const persisted = capturedCoverage(items);
      for (const result of settled) {
        if ((!result.captureComplete && !result.continuation) || !result.ok || result.notModified) continue;
        const state = nextSourceStates[result.source.slug];
        const coverage = state?.sourceDigest && persisted.get(state.sourceDigest);
        if (coverage) {
          state.captureCoverage = coverage;
          if (result.captureComplete) {
            state.etag = result.etag;
            state.lastModified = result.lastModified;
          }
        }
        // A valid first page need not contain any canonical articles. Its
        // same-source cursor still advances; absent coverage permits no
        // conditional request and does not certify an empty full feed.
      }
    }

    const isJevEligibleArticle = (it: DiscoverCatalogArticle): boolean =>
      it.content_kind === "article" &&
      !settledArticle(it) &&
      !rssOnlyItem(it, feedOnly) &&
      !discoverOwnerPaywallHeld(it.source_domain, ownerPaywallPolicy) &&
      !discoverOwnerPaywallUrl(it.canonical_url, ownerPaywallPolicy) &&
      !isBlocklistedDomain(it.canonical_url, env.EXTRACTION_DOMAIN_BLOCKLIST, env.EXTRACTION_BLOCKLIST_EXTRA) &&
      publicArticleUrl(it.canonical_url);

    // Full-catalog TypeSafe Jev Article Intelligence v2 pass via multi-item parallel-question batching.
    // Audits publishable unassessed articles only (excluding rss-only, non-articles, paywall-held,
    // blocklisted, and non-publicArticleUrl rows) so daily Jev slots are never wasted.
    const jevRouteMode = resolveJevTransport(env).mode;
    let jevEnrichedCount = 0;
    let jevBatchRequestCount = 0;
    let jevInputTokens = 0;
    let jevOutputTokens = 0;
    let jevEstimatedCostUsd = 0;
    let jevLastError: string | null = null;
    const reviewStopped = durableCapture && isEdgeCostKillSwitchActive(env);
    const canAssess = isJevConfigured(env) && !reviewStopped;
    const priorReview = normalizeCaptureReview(checkpoint?.value.review);
    const hasConfirmedReview = Boolean(priorReview?.rows.length);
    if (!operatorPending && (canAssess || hasConfirmedReview || reviewStopped) && items.length > 0) {
      const nowMsForPriority = Date.now();
      const emptyTopics = new Set<string>();
      const needsAssessment = new Set<DiscoverCatalogArticle>();
      for (const it of items) {
        if (!isJevEligibleArticle(it)) continue;
        if (!it.jev_assessed || it.jev_intel_version !== JEV_ARTICLE_INTEL_VERSION ||
            it.jev_triage_action === "unassessed" || !it.jev_timeliness_type ||
            (scheduled && (!isRecentAssessment(it) || !await matchesCatalogJevEvidence(it, it)))) {
          if (scheduled) it.jev_assessed = false;
          needsAssessment.add(it);
        }
      }
      const activeSourceBySlug = new Map<string, DiscoverSourceDef>();
      const activeDirectDomains = new Set<string>();
      const activeDirectCanonicalPublishers = new Set<string>();
      for (const src of activeSources) {
        activeSourceBySlug.set(src.slug, src);
        if (
          (!src.isLinkAggregator || src.adapter === "publication_index") &&
          !isRssOnlyDiscoverSource(src, feedOnly)
        ) {
          const bare = src.domain.trim().toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
          if (bare) {
            activeDirectDomains.add(bare);
            activeDirectCanonicalPublishers.add(canonicalDiscoverPublisherHost(bare));
          }
        }
      }
      const isPublishEligibleForJev = (x: DiscoverCatalogArticle): boolean => {
        if (!isJevEligibleArticle(x)) return false;
        if (reviewedArticle(x.canonical_url)) return true;
        const src = activeSourceBySlug.get(x.source_slug);
        const itemHost = publisherHost(x.canonical_url);
        const itemCanonicalPub = itemHost ? canonicalDiscoverPublisherHost(itemHost) : "";
        if (src && (!src.isLinkAggregator || src.adapter === "publication_index")) {
          if (firstPartyArticle(x.canonical_url, src.domain)) return true;
          const srcCanonicalPub = canonicalDiscoverPublisherHost(src.domain);
          return Boolean(itemCanonicalPub && srcCanonicalPub && itemCanonicalPub === srcCanonicalPub);
        }
        if (src?.isLinkAggregator) {
          // Never let overwritten item.source_domain spoof first-party ownership for link aggregators.
          return Boolean(
            (itemHost && activeDirectDomains.has(itemHost)) ||
            (itemCanonicalPub && activeDirectCanonicalPublishers.has(itemCanonicalPub)),
          );
        }
        return firstPartyArticle(x.canonical_url, x.source_domain);
      };
      const FRESH_JEV_WINDOW_MS = 7 * 86400_000;
      const isFreshJevItem = (x: DiscoverCatalogArticle): boolean => {
        if (x.published_at) {
          const pubMs = Date.parse(x.published_at);
          if (!Number.isFinite(pubMs)) return false;
          const ageMs = nowMsForPriority - pubMs;
          return ageMs >= -3600_000 && ageMs <= FRESH_JEV_WINDOW_MS;
        }
        if (x.acquisition_lane === "archive") return false;
        const observedMs = Date.parse(x.curation_at || x.discovered_at || "");
        if (!Number.isFinite(observedMs)) return false;
        const ageMs = nowMsForPriority - observedMs;
        return ageMs >= -3600_000 && ageMs <= FRESH_JEV_WINDOW_MS;
      };
      const jevPriorityTier = (x: DiscoverCatalogArticle): number => {
        const eligible = isPublishEligibleForJev(x);
        const recent = isFreshJevItem(x);
        if (eligible && recent) return 3;
        if (eligible) return 2;
        if (recent) return 1;
        return 0;
      };
      const unassessedAll = [...needsAssessment]
        // Prioritize publish-eligible fresh articles ahead of archive/unreviewed items.
        // Do NOT hard-sort by coverDiff (which starves RSS newsrooms without thumbnails);
        // keep soft mediaBonus solely inside scoreArticleHybrid.
        .sort((a, b) => {
          const tierDiff = jevPriorityTier(b) - jevPriorityTier(a);
          if (tierDiff !== 0) return tierDiff;
          return (
            scoreArticleHybrid(b, nowMsForPriority, emptyTopics, null, 14) -
            scoreArticleHybrid(a, nowMsForPriority, emptyTopics, null, 14)
          );
        });

      if (unassessedAll.length > 0) {
        // Review is paced; it neither truncates captured work nor closes a
        // feed validator. Preserve fair-share source priority within fresh work,
        // preserve priority tiers inside backfill, and allocate >= 75% of daily
        // slots to fresh (<= 7d) publishable articles (3:1 interleave).
        let reviewOrder = unassessedAll;
        if (durableCapture) {
          const confirmedIds = new Set(priorReview?.rows.map(assessmentIdentity));
          const alreadyConfirmed: DiscoverCatalogArticle[] = [];
          const backfill: DiscoverCatalogArticle[] = [];
          const fresh: DiscoverCatalogArticle[] = [];
          for (const item of reviewOrder) {
            if (confirmedIds.has(assessmentIdentity(item))) {
              alreadyConfirmed.push(item);
              continue;
            }
            const old = priorByUrl.get(item.canonical_url);
            (old && !old.jev_assessed && old.daily_feed_key === item.daily_feed_key ? backfill : fresh).push(item);
          }
          const articleReviewSources = activeSources.filter((source) =>
            !isRssOnlyDiscoverSource(source, feedOnly) &&
            source.adapter !== "xworkmind_ranking" &&
            source.adapter !== "apple_podcasts_episodes" &&
            source.sourceCategory !== "x_articles" &&
            source.sourceCategory !== "podcast_episodes"
          );
          const shares = allocateDiscoverSourceCandidateBudgets(
            articleReviewSources,
            DISCOVER_CONTRACT.dailyCandidateMax,
            budgetRotation,
          );
          const applyFairShare = (bucketItems: DiscoverCatalogArticle[]): DiscoverCatalogArticle[] => {
            const fair: DiscoverCatalogArticle[] = [];
            const overflow: DiscoverCatalogArticle[] = [];
            for (const item of bucketItems) {
              const remaining = shares.get(item.source_slug) ?? 0;
              if (remaining > 0) {
                shares.set(item.source_slug, remaining - 1);
                fair.push(item);
              } else {
                overflow.push(item);
              }
            }
            return fair.concat(overflow);
          };
          const freshPrimary = applyFairShare(fresh.filter((item) => jevPriorityTier(item) === 3));
          const freshSecondary = applyFairShare(fresh.filter((item) => jevPriorityTier(item) < 3));
          const admittedAt = (row: DiscoverCatalogArticle) => Date.parse(priorByUrl.get(row.canonical_url)?.discovered_at || "") || 0;
          backfill.sort((a, b) => {
            const tierDiff = jevPriorityTier(b) - jevPriorityTier(a);
            if (tierDiff !== 0) return tierDiff;
            return admittedAt(a) - admittedAt(b);
          });
          const backfillPrimary = backfill.filter((item) => jevPriorityTier(item) === 3);
          const backfillSecondary = backfill.filter((item) => jevPriorityTier(item) < 3);
          const interleave3To1 = (
            high: readonly DiscoverCatalogArticle[],
            low: readonly DiscoverCatalogArticle[],
          ): DiscoverCatalogArticle[] => {
            const out: DiscoverCatalogArticle[] = [];
            let hi = 0;
            let lo = 0;
            while (hi < high.length || lo < low.length) {
              for (let k = 0; k < 3 && hi < high.length; k += 1) {
                out.push(high[hi++]);
              }
              if (lo < low.length) {
                out.push(low[lo++]);
              }
            }
            return out;
          };
          const primaryStream = interleave3To1(freshPrimary, backfillPrimary);
          const secondaryStream = interleave3To1(freshSecondary, backfillSecondary);
          reviewOrder = [...alreadyConfirmed, ...interleave3To1(primaryStream, secondaryStream)];
        }
        const boundedCandidates = reviewOrder.slice(0, DISCOVER_CONTRACT.dailyCandidateMax);
        if (canAssess && captureBucket && !checkpoint) {
          // An all-failed poll may retain earlier unassessed raw work. It
          // follows the same durable before-dispatch rule as fresh input.
          const capture = { day: runDateUtc, scope: captureScope, settled, recovered: items, parked };
          checkpoint = await saveCaptureCheckpoint(captureBucket, {
            ...capture, id: captureWorkIdentity(capture),
          }, captureHead);
        }
        if (checkpoint) {
          const result = await assessCaptured(env, checkpoint, boundedCandidates, canAssess);
          ({ jevEnrichedCount, jevBatchRequestCount, jevInputTokens, jevOutputTokens, jevEstimatedCostUsd } = result);
          jevLastError = result.jevLastError || jevLastError;
        } else if (canAssess) {
          const result = await assessCatalogBatch(env, boundedCandidates);
          ({ jevEnrichedCount, jevBatchRequestCount, jevInputTokens, jevOutputTokens, jevEstimatedCostUsd } = result);
          jevLastError = result.jevLastError || jevLastError;
        } else if (reviewStopped) {
          jevLastError ||= "kill_switch_active";
        }
      }
    }

    // Feed-only sources still replicate their metadata. Only schedule
    // article-page work for recommendations that can use the result.
    const enrichmentItems = items.filter(item => !settledArticle(item) && !rssOnlyItem(item, feedOnly) &&
      (!scheduled || item.content_kind !== "article" || isAcceptedReading(item)));
    const shouldEnrichMetadata = options?.enrichCovers === true ||
      (options?.enrichCovers !== false && Boolean(env.CONTENT_BUCKET) && activeSources.length >= 4);
    const preparedMetadataTasks = shouldEnrichMetadata && enrichmentItems.length
      ? await prepareDiscoverMetadataTasks(env, enrichmentItems.filter(i => !isIndexedDomain(i.source_domain)), runDateUtc, ctx)
      : null;
    // A stale collector that loses the R2 CAS commit must not dispatch side
    // work for a competing catalog. Preserve the existing async lifecycle once
    // both conditional catalog and validator writes succeed.
    const afterCommit: Array<() => Promise<unknown>> = [];
    const dispatchAsync = async (start: () => Promise<unknown>) => {
      const job = start();
      if (ctx && typeof ctx.waitUntil === "function") ctx.waitUntil(job);
      else await job;
    };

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
          ? await lookupPublisherBrandBatch(env, domainList, ctx)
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
            const enqueueBrandAll = async () => {
              const queue = env.IMPORT_QUEUE;
              if (!queue) return;
              const enqueuedAt = new Date().toISOString();
              const hourBucket = enqueuedAt.slice(0, 13);
              const messages = domainsToEnqueue.map((dom) => {
                const siteName = vettedDomains.get(dom) ?? null;
                return {
                  kind: "publisher_brand_enrich" as const,
                  domain: dom,
                  ...(siteName ? { siteName } : {}),
                  trigger: "discover_refresh" as const,
                  idempotencyKey: `publisher-brand:${dom}:${hourBucket}`,
                  enqueuedAt,
                };
              });
              if (typeof queue.sendBatch === "function") {
                for (let i = 0; i < messages.length; i += 100) {
                  await queue.sendBatch(messages.slice(i, i + 100).map((body) => ({ body }))).catch(() => {});
                }
              } else {
                await Promise.all(messages.map((body) => queue.send(body).catch(() => {})));
              }
            };
            if (durableCapture) afterCommit.push(enqueueBrandAll);
            else await dispatchAsync(enqueueBrandAll);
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
            return !hit?.hit || !hit.record || shouldRevalidateIncompleteAuthorRecord(hit.record);
          })
          .slice(0, 40);

        if (toEnqueue.length > 0) {
          const enqueueAll = () => Promise.all(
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
          if (durableCapture) afterCommit.push(enqueueAll);
          else await dispatchAsync(enqueueAll);
        }
      }
    }

    const jevTotalAssessedCount = items.filter(
      (it) => it.jev_assessed === true && it.jev_triage_action !== "unassessed"
    ).length;
    const xworkmindItemCount = items.filter((it) => it.source_slug === "xworkmind-overseas").length;
    const podcastItemCount = items.filter((it) => it.content_kind === "podcast_episode").length;

    let snapshot: DiscoverCatalogSnapshot = {
      version: 1,
      generated_at: nowIso,
      run_completed_at: scheduled ? new Date().toISOString() : nowIso,
      daily_run_date: runDateUtc,
      ...(scheduled ? { collection_only: true } : {}),
      ...(operatorPending ? { operator_pending_sources: operatorPending } : {}),
      ...(operatorIncomplete ? { operator_incomplete_sources: operatorIncomplete } : {}),
      cadence_hours: DISCOVER_CADENCE_HOURS,
      source_count: activeSources.length,
      synced_sources: syncedSources,
      skipped_inactive_sources: skippedInactiveSources,
      failed_sources: failedSources,
      source_failures: Object.fromEntries(failures),
      item_count: items.length,
      daily_candidate_count: candidateBudget.candidateCount,
      ...(checkpoint ? { capture_checkpoint_id: checkpoint.value.id } : {}),
      ...(durableCapture ? { feed_review_pending: items.filter(item =>
        isJevEligibleArticle(item) && !item.jev_assessed).length } : {}),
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
    const rawAlreadyCommitted = !!checkpoint && priorSnapshot?.daily_run_date === runDateUtc &&
      priorSnapshot.capture_checkpoint_id === checkpoint.value.id;
    if (rawAlreadyCommitted) snapshot = priorSnapshot!;
    const settledBySource = new Map(settled.map(row => [sourceStateDigest(row.source), row]));
    const verifiedEmpty = scheduled && !snapshot.items.length && activeSources.length > 0 &&
      activeSources.every(source => settledBySource.get(sourceStateDigest(source))?.settlement === "verified_empty_feed");
    if (verifiedEmpty) snapshot.collection_verified_empty = true;
    if (snapshot.items.length || (verifiedEmpty && isDiscoverCatalogPgSyncConfigured(env))) {
      if (env.CONTENT_BUCKET) {
        const sourceSettlement = scheduled ? sourceSettlementReceipt(directorySources.map(source => {
          const reference = sourceStateDigest(source);
          const result = settledBySource.get(reference);
          const disposition = dispositions.get(source);
          const notAttempted = result ? undefined : disposition && disposition !== "active" ? disposition
            : sourceBudgetAllocations.get(source.slug) === 0 ? "budget_deferred" : "unknown";
          return {
            source: reference, feedRef: readingDigest(source.feedUrl), publisher: publisherHost(source.domain),
            disposition: !result ? "not_attempted" : result.notModified ? "conditional_unchanged"
              : result.settlement ?? (result.ok ? "sampled" : "unavailable"),
            observed: result?.items.map(item => item.canonical_url) ?? [],
            rawEntries: result?.rawEntries,
            indexEvidence: result?.indexEvidence,
            notAttempted,
          };
        }), isDiscoverCatalogPgSyncConfigured(env) ? items.filter(item => item.daily_feed_key)
          .map(item => ({source: item.daily_feed_key!, url: item.canonical_url})) : null) : undefined;
        const publisherCapture = sourceSettlement ? publisherCaptureReceipt(sourceSettlement) : undefined;
        const settlementByPublisher = new Map<string, NonNullable<typeof sourceSettlement>>();
        for (const row of sourceSettlement ?? []) {
          const entries = settlementByPublisher.get(row.publisher) ?? [];
          entries.push(row);
          settlementByPublisher.set(row.publisher, entries);
        }
        const pgSyncMessage = {
          sync_key: `full:${runDateUtc}`,
          run_date: runDateUtc,
          run: { ...discoverCatalogRunPayload(snapshot), ...(publisherCapture ? {
            source_capture: { completion: verifiedEmpty ? "verified_empty" : "items", publishers: publisherCapture.map(row => ({
              publisher: row.publisher, sources: row.sources, status: row.status,
              durable_captured_distinct: row.durableCapturedDistinct,
              incomplete_source_observations: row.incompleteSourceObservations, dispositions: row.dispositions,
              receipts: settlementByPublisher.get(row.publisher)?.map(source => ({
                feed_ref: source.feedRef, disposition: source.disposition, raw_entries: source.rawEntries ?? null,
                observed_distinct: source.observedDistinct, durable_captured_distinct: source.durableCapturedDistinct,
                ...(source.indexEvidence ? { index_evidence: source.indexEvidence } : {}),
              })),
            })) },
          } : {}) },
        };
        // Prepare the durable PostgreSQL outbox before publishing the serving snapshot or daily-run
        // marker. If this write fails, the run must fail visibly instead of silently losing articles
        // that may rotate out before the next daily crawl.
        const preparedPgSyncPayload = isDiscoverCatalogPgSyncConfigured(env)
          ? await prepareDiscoverCatalogPgSyncOutbox(env, pgSyncMessage, snapshot.items)
          : null;
        if (isDiscoverCatalogPgSyncConfigured(env) && !preparedPgSyncPayload) {
          throw new Error("discover_catalog_pg_sync_outbox_write_failed");
        }

        // Publication order is deliberate. A source validator must never point
        // to an unpublished catalog. The completion marker is the last commit.
        const metadata = { httpMetadata: { contentType: "application/json; charset=utf-8" } };
        const guard = (etag?: string) => durableCapture
          ? { onlyIf: etag ? { etagMatches: etag } : { etagDoesNotMatch: "*" } } : {};
        if (!rawAlreadyCommitted && !verifiedEmpty) {
          const snapshotJson = JSON.stringify(snapshot);
          const rawCommit = await env.CONTENT_BUCKET.put(CATALOG_R2_KEY, snapshotJson, {
            ...metadata, ...guard(catalogParent),
          });
          if (durableCapture && !rawCommit) throw Error("discover_capture_catalog_changed");
          // Write immutable per-day raw catalog witness so tomorrow's 05:00 UTC catalog
          // rollover cannot cause `reading_catalog_not_current` 503s in servingAuthority.
          if (/^\d{4}-\d{2}-\d{2}$/.test(runDateUtc)) {
            await env.CONTENT_BUCKET.put(discoverCatalogWitnessKey(runDateUtc), snapshotJson, metadata).catch(() => {});
          }
        }
        const stateCommit = await env.CONTENT_BUCKET.put(SOURCE_STATE_R2_KEY, JSON.stringify(nextSourceStates), {
          ...metadata, ...guard(stateParent),
        });
        if (durableCapture && !stateCommit) throw Error("discover_capture_source_state_changed");
        for (const start of afterCommit) await dispatchAsync(start);
        if (!scheduled && env.IMPORT_QUEUE && items.some(i => reviewedArticle(i.canonical_url))) {
          await env.IMPORT_QUEUE.send({ kind: "discover_reading" });
        }
        if (preparedMetadataTasks) await preparedMetadataTasks.send();
        const { items: _items, ...stats } = snapshot;
        await env.CONTENT_BUCKET.put(dailyRunMarkerKey(runDateUtc), JSON.stringify({
          ...stats, run_date: runDateUtc, completed_at: snapshot.run_completed_at, sourceSettlement,
          publisherCapture,
          captureIntake: sourceSettlement && preparedPgSyncPayload?.items_fingerprint ? {
            runDate: preparedPgSyncPayload.run_date, syncKey: preparedPgSyncPayload.sync_key,
            outboxFingerprint: preparedPgSyncPayload.items_fingerprint,
            settlementDigest: preparedPgSyncPayload.run?.source_capture_digest,
          } : undefined,
          zero_background_ai: {
            translation_calls: 0, summary_calls: 0, tts_calls: 0, stt_calls: 0,
            embedding_calls: 0, google_ranking_calls: 0, paid_search_calls: 0, paid_x_api_calls: 0,
          },
        }), verifiedEmpty ? { ...metadata, customMetadata: { source_capture: "verified_empty" } } : metadata);
        if (preparedPgSyncPayload) {
          // The marker and outbox must both be durable before the PG consumer
          // can use a completed source settlement. Existing outbox retry stays.
          await enqueueDiscoverCatalogPgSync(env, pgSyncMessage, { preparedPayload: preparedPgSyncPayload });
        }
        if (checkpoint) {
          // The canonical raw catalog and the existing outbox now own every
          // row. Compact only the exact finished private work checkpoint.
          await sealCaptureCheckpoint(env.CONTENT_BUCKET, runDateUtc, checkpoint.value.id).catch(() => undefined);
        }
      }
      if (!verifiedEmpty) inMemoryCatalog = { snapshot, loadedAt: Date.now() };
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

type CatalogLoadMode = "default" | "pull_refresh";

async function loadCatalogSnapshot(
  env: DiscoverEnv,
  ctx?: ExecutionContext,
  mode: CatalogLoadMode = "default",
  requestCache?: DiscoverRequestProofCache,
): Promise<{ snapshot: DiscoverCatalogSnapshot; cacheStatus: "HIT" | "STALE" | "MISS" } | null> {
  const now = Date.now();

  if (usesPublishedReadingCatalog(env)) {
    // Never let a client cache miss or pull-to-refresh start a paid cycle.
    const current = await publishedReading(env, requestCache);
    if (!current) return null;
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
  // upstream catalog crawl or repeat Jev work outside scheduled or queue-backed collection.
  if (env.CONTENT_BUCKET) {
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
      // Unavailable or a still-usable in-memory snapshot.
    }
  }

  if (inMemoryCatalog && inMemoryCatalog.snapshot.items.length > 0) {
    return { snapshot: inMemoryCatalog.snapshot, cacheStatus: "STALE" };
  }

  // Keep no-binding development preview separate from deployed cold reads.
  if (env.CONTENT_BUCKET || env.IMPORT_QUEUE || env.DJANGO_BACKEND || env.BACKEND_ORIGIN ||
      env.WORKER_SHARED_SECRET || env.INTERNAL_WORKER_SECRET) return null;
  const fresh = await refreshDiscoverCatalog({}, ctx, CURATED_DISCOVER_SOURCES, { enrichCovers: false });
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

async function updateUserSignalProfileWithCas(
  bucket: R2Bucket,
  userId: string,
  fallbackProfile: UserSignalProfile | null,
  transform: (current: UserSignalProfile | null) => UserSignalProfile,
  maxAttempts = 3,
): Promise<UserSignalProfile | null> {
  const key = signalProfileKey(userId);
  for (let attempt = 0; attempt < maxAttempts; attempt += 1) {
    const obj = await bucket.get(key);
    let current: UserSignalProfile | null = null;
    if (obj) {
      try {
        current = (await obj.json()) as UserSignalProfile;
      } catch {
        current = attempt === 0 ? fallbackProfile : null;
      }
    } else if (attempt === 0) {
      current = fallbackProfile;
    }
    const updated = transform(current);
    const putOptions: R2PutOptions = {
      httpMetadata: { contentType: "application/json; charset=utf-8" },
      ...(obj?.etag
        ? { onlyIf: { etagMatches: obj.etag } }
        : !obj
          ? { onlyIf: { etagDoesNotMatch: "*" } }
          : {}),
    };
    const written = await bucket.put(key, JSON.stringify(updated), putOptions);
    if (written !== null) return updated;
  }
  return null;
}

const OPENED_URLS_MAX_ENTRIES = 300;
const OPENED_URLS_TTL_MS = 30 * 24 * 60 * 60 * 1000;
const SEEN_IMPRESSIONS_MAX_ENTRIES = 400;
const SEEN_IMPRESSIONS_TTL_MS = 14 * 24 * 60 * 60 * 1000;

const SAVED_FATIGUE_PENALTY = 0.40;
const OPENED_FATIGUE_MAX_PENALTY = 0.32;
const OPENED_FATIGUE_WINDOW_DAYS = 14;
const SEEN_FATIGUE_WINDOW_DAYS = 7;
const EXPOSURE_FATIGUE_MAX_PENALTY = 0.45;

export interface ExposureFatigueLookup {
  savedUrls: Set<string>;
  openedUrls: Map<string, number>;
  seenImpressions: Map<string, { count: number; lastSeenMs: number }>;
}

function pruneOpenedUrls(
  raw: Record<string, string> | undefined,
  nowMs: number
): Record<string, string> {
  if (!raw) return {};
  const deduped = new Map<string, { iso: string; ts: number }>();
  for (const [rawKey, iso] of Object.entries(raw)) {
    const key = canonicalizeUrl(rawKey);
    if (!key || typeof iso !== "string") continue;
    const ts = Date.parse(iso);
    if (!Number.isFinite(ts)) continue;
    if (nowMs - ts > OPENED_URLS_TTL_MS) continue;
    const prev = deduped.get(key);
    if (!prev || ts > prev.ts) {
      deduped.set(key, { iso, ts });
    }
  }
  const sorted = Array.from(deduped.entries())
    .sort((a, b) => b[1].ts - a[1].ts || a[0].localeCompare(b[0]))
    .slice(0, OPENED_URLS_MAX_ENTRIES);
  const out: Record<string, string> = {};
  for (const [key, entry] of sorted) {
    out[key] = entry.iso;
  }
  return out;
}

export function recordServedImpressionsToProfile(
  existing: UserSignalProfile | null,
  userId: string,
  servedUrls: Iterable<string>,
  nowIso: string = new Date().toISOString()
): UserSignalProfile {
  const parsedNow = Date.parse(nowIso);
  const safeNowMs = Number.isFinite(parsedNow) ? parsedNow : Date.now();
  const safeNowIso = new Date(safeNowMs).toISOString();

  const profile: UserSignalProfile = existing
    ? {
        ...existing,
        saved_urls: [...(existing.saved_urls || [])],
        dismissed_urls: [...(existing.dismissed_urls || [])],
        topic_weights: { ...(existing.topic_weights || {}) },
        source_weights: { ...(existing.source_weights || {}) },
        recent_signals: [...(existing.recent_signals || [])],
        ...(existing.opened_urls ? { opened_urls: { ...existing.opened_urls } } : {}),
      }
    : {
        user_id: userId,
        updated_at: safeNowIso,
        saved_urls: [],
        dismissed_urls: [],
        topic_weights: {},
        source_weights: {},
        recent_signals: [],
      };

  const merged = new Map<string, { count: number; last_seen_at: string; ts: number }>();
  if (existing?.seen_impressions) {
    for (const [rawKey, entry] of Object.entries(existing.seen_impressions)) {
      const key = canonicalizeUrl(rawKey);
      if (!key || !entry || typeof entry !== "object") continue;
      const ts = typeof entry.last_seen_at === "string" ? Date.parse(entry.last_seen_at) : Number.NaN;
      const count =
        typeof entry.count === "number" && Number.isFinite(entry.count) && entry.count > 0
          ? Math.floor(entry.count)
          : 0;
      if (!Number.isFinite(ts) || count <= 0) continue;
      if (safeNowMs - ts > SEEN_IMPRESSIONS_TTL_MS) continue;
      const prev = merged.get(key);
      if (!prev) {
        merged.set(key, { count, last_seen_at: entry.last_seen_at, ts });
      } else {
        merged.set(key, {
          count: Math.min(999, prev.count + count),
          last_seen_at: ts >= prev.ts ? entry.last_seen_at : prev.last_seen_at,
          ts: Math.max(prev.ts, ts),
        });
      }
    }
  }

  const uniqueServed = new Set<string>();
  for (const rawUrl of servedUrls) {
    const key = canonicalizeUrl(rawUrl);
    if (key) uniqueServed.add(key);
  }

  for (const key of uniqueServed) {
    const prev = merged.get(key);
    if (prev) {
      merged.set(key, {
        count: Math.min(999, prev.count + 1),
        last_seen_at: safeNowMs >= prev.ts ? safeNowIso : prev.last_seen_at,
        ts: Math.max(prev.ts, safeNowMs),
      });
    } else {
      merged.set(key, {
        count: 1,
        last_seen_at: safeNowIso,
        ts: safeNowMs,
      });
    }
  }

  const sorted = Array.from(merged.entries())
    .sort((a, b) => b[1].ts - a[1].ts || b[1].count - a[1].count || a[0].localeCompare(b[0]))
    .slice(0, SEEN_IMPRESSIONS_MAX_ENTRIES);

  const seenImpressions: Record<string, SeenImpressionEntry> = {};
  for (const [key, entry] of sorted) {
    seenImpressions[key] = { count: entry.count, last_seen_at: entry.last_seen_at };
  }

  profile.seen_impressions = seenImpressions;
  profile.updated_at = safeNowIso;
  return profile;
}

function hasExposureFatigueSignals(profile: UserSignalProfile | null): boolean {
  if (!profile) return false;
  if (profile.saved_urls && profile.saved_urls.length > 0) return true;
  if (profile.opened_urls && Object.keys(profile.opened_urls).length > 0) return true;
  if (profile.seen_impressions && Object.keys(profile.seen_impressions).length > 0) return true;
  return false;
}

export function buildExposureFatigueLookup(
  profile: UserSignalProfile,
  nowMs: number
): ExposureFatigueLookup | null {
  const savedUrls = new Set<string>();
  for (const rawUrl of profile.saved_urls || []) {
    const key = canonicalizeUrl(rawUrl);
    if (key) savedUrls.add(key);
  }

  const openedUrls = new Map<string, number>();
  if (profile.opened_urls) {
    const openedMaxAgeMs = OPENED_FATIGUE_WINDOW_DAYS * 24 * 60 * 60 * 1000;
    for (const [rawKey, iso] of Object.entries(profile.opened_urls)) {
      const key = canonicalizeUrl(rawKey);
      if (!key || typeof iso !== "string") continue;
      const ts = Date.parse(iso);
      if (!Number.isFinite(ts)) continue;
      if (nowMs - ts >= openedMaxAgeMs) continue;
      const prev = openedUrls.get(key);
      if (prev === undefined || ts > prev) openedUrls.set(key, ts);
    }
  }

  const seenImpressions = new Map<string, { count: number; lastSeenMs: number }>();
  if (profile.seen_impressions) {
    const seenMaxAgeMs = SEEN_FATIGUE_WINDOW_DAYS * 24 * 60 * 60 * 1000;
    for (const [rawKey, entry] of Object.entries(profile.seen_impressions)) {
      const key = canonicalizeUrl(rawKey);
      if (!key || !entry || typeof entry !== "object") continue;
      const count =
        typeof entry.count === "number" && Number.isFinite(entry.count) && entry.count > 0
          ? Math.floor(entry.count)
          : 0;
      const ts = typeof entry.last_seen_at === "string" ? Date.parse(entry.last_seen_at) : Number.NaN;
      if (count <= 0 || !Number.isFinite(ts)) continue;
      if (nowMs - ts >= seenMaxAgeMs) continue;
      const prev = seenImpressions.get(key);
      if (!prev) {
        seenImpressions.set(key, { count, lastSeenMs: ts });
      } else {
        seenImpressions.set(key, {
          count: prev.count + count,
          lastSeenMs: Math.max(prev.lastSeenMs, ts),
        });
      }
    }
  }

  if (savedUrls.size === 0 && openedUrls.size === 0 && seenImpressions.size === 0) {
    return null;
  }
  return { savedUrls, openedUrls, seenImpressions };
}

export function computeExposureFatiguePenalty(
  canonicalUrl: string,
  nowMs: number,
  lookup: ExposureFatigueLookup,
  precomputedKey?: string | null
): number {
  const key = precomputedKey !== undefined ? precomputedKey : canonicalizeUrl(canonicalUrl);
  if (!key) return 0;

  const savedPenalty = lookup.savedUrls.has(key) ? SAVED_FATIGUE_PENALTY : 0;

  let openedPenalty = 0;
  const openedMs = lookup.openedUrls.get(key);
  if (openedMs !== undefined) {
    const ageDays = Math.max(0, (nowMs - openedMs) / (1000 * 60 * 60 * 24));
    if (ageDays < OPENED_FATIGUE_WINDOW_DAYS) {
      openedPenalty = OPENED_FATIGUE_MAX_PENALTY * (1 - ageDays / OPENED_FATIGUE_WINDOW_DAYS);
    }
  }

  let seenPenalty = 0;
  const seen = lookup.seenImpressions.get(key);
  if (seen && seen.count > 0) {
    const ageDays = Math.max(0, (nowMs - seen.lastSeenMs) / (1000 * 60 * 60 * 24));
    if (ageDays < SEEN_FATIGUE_WINDOW_DAYS) {
      const base = seen.count === 1 ? 0.14 : seen.count === 2 ? 0.26 : 0.36;
      const smoothDecay = 0.5 * (1 + Math.cos((Math.PI * ageDays) / SEEN_FATIGUE_WINDOW_DAYS));
      seenPenalty = base * smoothDecay;
    }
  }

  if (savedPenalty === 0 && openedPenalty === 0 && seenPenalty === 0) return 0;
  const primary = Math.max(savedPenalty, openedPenalty, seenPenalty);
  let secondary = 0;
  if (savedPenalty > 0 && (openedPenalty > 0 || seenPenalty > 0)) secondary += 0.05;
  if (openedPenalty > 0 && seenPenalty > 0) secondary += 0.04;
  return Number(Math.min(EXPOSURE_FATIGUE_MAX_PENALTY, primary + secondary).toFixed(6));
}

const MAX_DISMISSED_URLS = 200;
const MAX_RECENT_SIGNALS = 100;

function isDismissalOrUndo(record: UserSignalRecord): boolean {
  return record.signal === "dismiss" || record.signal === "thumbs_down" || record.signal === "undo_not_interested";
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
        ...(existing.seen_impressions
          ? {
              seen_impressions: Object.fromEntries(
                Object.entries(existing.seen_impressions).map(([k, v]) => [k, { ...v }])
              ),
            }
          : {}),
        ...(existing.opened_urls ? { opened_urls: { ...existing.opened_urls } } : {}),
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

  const deltaBySignal: Record<DiscoverSignalType, number> = {
    open: 0.4, save: 1.2, thumbs_up: 1.5, thumbs_down: -1.4, dismiss: -1.0, undo_not_interested: 0,
  };
  const adjust = (weights: Record<string, number>, key: string, delta: number, min: number, max: number) => {
    const previous = Object.hasOwn(weights, key) ? weights[key] : 0;
    const next = Math.max(min, Math.min(max, Number((previous + delta).toFixed(2))));
    weights[key] = next;
    return Number((previous - next).toFixed(2));
  };
  const negative = record.signal === "dismiss" || record.signal === "thumbs_down";
  const undo = record.signal === "undo_not_interested";
  const alreadyDismissed = profile.dismissed_urls.includes(record.item_url);
  let event: UserSignalProfile["recent_signals"][number] = { ...record };
  if (negative || undo) {
    const sameTarget = (prior: UserSignalRecord) =>
      prior.item_url === record.item_url && isDismissalOrUndo(prior);
    const previous = profile.recent_signals.find(sameTarget);
    // Match PostgreSQL's ordering: an Undo wins a same-second tie. Keep one bounded
    // tombstone per target so retries never count as another vote.
    const previousTime = previous?.recorded_at ??
      profile.previous_feedback?.find(([url]) => url === record.item_url)?.[1];
    if (previousTime) {
      const elapsed = Date.parse(record.recorded_at) - Date.parse(previousTime);
      if (elapsed < 0 || (elapsed === 0 && (negative || !alreadyDismissed))) return profile;
    }
    if (profile.previous_feedback) {
      profile.previous_feedback = profile.previous_feedback.filter(([url]) => url !== record.item_url);
    }
    profile.recent_signals = profile.recent_signals.filter((prior) => !sameTarget(prior));
    if (undo) {
      profile.dismissed_urls = profile.dismissed_urls.filter((url) => url !== record.item_url);
      const deduction = previous?.applied_penalty;
      if (alreadyDismissed && previous && previous.signal !== "undo_not_interested" && deduction) {
        for (const [topic, amount] of deduction.topics) {
          if (amount > 0) adjust(profile.topic_weights, topic, amount, -5, 8);
        }
        const domain = previous.source_domain?.trim().toLowerCase();
        if (domain && deduction.source > 0) adjust(profile.source_weights, domain, deduction.source, -4, 6);
      }
    } else if (alreadyDismissed && previous && previous.signal !== "undo_not_interested") {
      event = { ...previous, recorded_at: record.recorded_at };
    } else if (!alreadyDismissed) {
      profile.dismissed_urls = [record.item_url, ...profile.dismissed_urls].slice(0, MAX_DISMISSED_URLS);
    }
  }

  if (!undo && !(negative && alreadyDismissed)) {
    const delta = deltaBySignal[record.signal];
    const topics: Array<[string, number]> = [];
    const normalized = (record.topics || []).map((value) => value.trim().toLowerCase());
    for (const topic of new Set(normalized)) {
      if (!topic) continue;
      const applied = adjust(profile.topic_weights, topic, delta, -5, 8);
      if (negative && applied > 0) topics.push([topic, applied]);
    }
    const domain = record.source_domain?.trim().toLowerCase();
    const source = domain ? adjust(profile.source_weights, domain, delta * 0.6, -4, 6) : 0;
    if (negative) event.applied_penalty = { topics, source };
  }
  if (record.signal === "save" && !profile.saved_urls.includes(record.item_url)) {
    profile.saved_urls = [record.item_url, ...profile.saved_urls].slice(0, 200);
  }
  if (record.signal === "open") {
    const openedKey = canonicalizeUrl(record.item_url);
    if (openedKey) {
      const openNowMs = Date.parse(record.recorded_at);
      const safeOpenNowMs = Number.isFinite(openNowMs) ? openNowMs : Date.now();
      const safeOpenIso = Number.isFinite(openNowMs) ? record.recorded_at : new Date(safeOpenNowMs).toISOString();
      const nextOpened = profile.opened_urls ? { ...profile.opened_urls } : {};
      const prevIso = nextOpened[openedKey];
      const prevTs = typeof prevIso === "string" ? Date.parse(prevIso) : Number.NaN;
      nextOpened[openedKey] = Number.isFinite(prevTs) && prevTs > safeOpenNowMs ? prevIso : safeOpenIso;
      profile.opened_urls = pruneOpenedUrls(nextOpened, safeOpenNowMs);
    }
  }
  profile.updated_at = record.recorded_at;
  // Opening or saving unrelated articles must not erase the ordering of
  // feedback retries. Keep just the old URL and time, bounded like dismissals.
  const expired = profile.recent_signals[MAX_RECENT_SIGNALS - 1];
  if (expired && isDismissalOrUndo(expired)) {
    const older = (profile.previous_feedback ?? []).filter(([url]) => url !== expired.item_url);
    profile.previous_feedback = [[expired.item_url, expired.recorded_at], ...older.slice(0, MAX_DISMISSED_URLS - 1)];
  }
  profile.recent_signals = [event, ...profile.recent_signals].slice(0, MAX_RECENT_SIGNALS);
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
  evergreen_deep: 45,
};

function scoreArticleHybridDetailed(
  item: DiscoverCatalogArticle,
  nowMs: number,
  preferredTopics: Set<string>,
  profile: UserSignalProfile | null,
  halfLifeDays: number = 10,
  fatigueLookup?: ExposureFatigueLookup | null,
  itemMeta?: EditionItemMeta,
  positiveSourceHosts?: ReadonlySet<string> | null
): { score: number; rawScore: number; downrankFactor: number; fatigueFactor: number } {
  const pubMs = itemMeta ? (itemMeta.publishedMs || nowMs) : (Date.parse(item.published_at || item.discovered_at || "") || nowMs);
  const ageDays = Math.max(0, (nowMs - pubMs) / (1000 * 60 * 60 * 24));
  const timelinessHalfLifeDays = itemMeta
    ? itemMeta.timelinessHalfLifeDays
    : (JEV_TIMELINESS_HALF_LIFE_DAYS[item.jev_timeliness_type || "timely_discussion"] ||
        JEV_TIMELINESS_HALF_LIFE_DAYS.timely_discussion);
  // Short-horizon sections (`rising` = 3d, `five_min_reads` = 7d) cap the timeliness half-life
  // and disable the evergreen floor so old essays cannot crowd out fresh picks.
  const effectiveHalfLifeDays = item.jev_timeliness_type
    ? halfLifeDays < 10
      ? Math.min(timelinessHalfLifeDays, halfLifeDays)
      : timelinessHalfLifeDays
    : halfLifeDays;
  const calibratedQw = itemMeta ? itemMeta.calibratedQualityWeight : resolveCalibratedQualityWeight(item);
  const reach = itemMeta ? itemMeta.editorialReach : resolveEditorialReach(item);
  const rankingHost = itemMeta?.rankingHost;
  const reachMultiplier = computeEditorialReachMultiplier(
    item,
    reach,
    preferredTopics,
    profile,
    rankingHost,
    positiveSourceHosts,
  );
  const flagshipEvergreen = itemMeta ? itemMeta.flagshipEvergreen : isFlagshipEvergreen(item);
  const evergreenFloor =
    item.jev_timeliness_type === "evergreen_deep" && halfLifeDays >= 10
      ? flagshipEvergreen
        ? FLAGSHIP_EVERGREEN_FRESHNESS_FLOOR
        : STANDARD_EVERGREEN_FRESHNESS_FLOOR
      : 0;
  const rawFreshness = Math.max(
    evergreenFloor,
    Math.exp((-Math.log(2) * ageDays) / effectiveHalfLifeDays)
  );
  // Items without an honest publisher `published_at` timestamp (e.g. ranking scrapes) cap at 0.75
  // freshness so they cannot artificially outrank freshly published dated essays.
  const freshness = item.published_at ? rawFreshness : Math.min(0.75, rawFreshness);

  let topicBoost = 0;
  if (preferredTopics.size > 0 || profile?.topic_weights) {
    for (const topic of item.topics) {
      if (preferredTopics.has(topic)) {
        topicBoost += 0.35;
      }
      if (profile?.topic_weights[topic]) {
        topicBoost += profile.topic_weights[topic] * 0.12;
      }
    }
    topicBoost = Math.max(-0.5, Math.min(1.0, topicBoost));
  }

  const lowerDomain = itemMeta ? itemMeta.lowerSourceDomain : item.source_domain.toLowerCase();
  const sourceWeight = profile?.source_weights[lowerDomain];
  const sourceAffinity = sourceWeight
    ? Math.max(-0.15, Math.min(0.15, sourceWeight * 0.05))
    : 0;

  // Apply qualified cover bonus once, BEFORE multiplicative reach and fatigue decay.
  // Keep cover bonus modest (0.025) so missing RSS thumbnails never outweigh +0.25 Jev quality.
  const mediaBonus = itemMeta ? itemMeta.mediaBonus : (hasQualifiedDiscoverCover(item) ? 0.025 : 0);
  const effectiveQuality = itemMeta
    ? itemMeta.effectiveQuality
    : (() => {
        const isJevVerified =
          item.jev_assessed === true &&
          typeof item.jev_composite_score === "number" &&
          item.jev_triage_action !== "unassessed";
        return isJevVerified
          ? item.jev_composite_score! * EFFECTIVE_QUALITY_JEV_WEIGHT + calibratedQw * EFFECTIVE_QUALITY_SOURCE_WEIGHT
          : calibratedQw * 0.72;
      })();
  const downrankFactor = itemMeta
    ? itemMeta.downrankFactor
    : item.jev_triage_action === "downrank"
      ? 0.45
      : item.jev_triage_action === "uncertain"
        ? 0.82
        : 1.0;
  const rawScore = Math.max(
    0.01,
    (effectiveQuality * 0.45 + freshness * 0.35 + topicBoost * 0.25 + sourceAffinity + mediaBonus) *
      reachMultiplier *
      downrankFactor
  );
  const fatigueFactor = fatigueLookup
    ? computeExposureFatiguePenalty(item.canonical_url, nowMs, fatigueLookup, itemMeta?.canonicalKey)
    : 0;
  // Multiplicative decay preserves relative quality/freshness ordering instead of
  // collapsing repeatedly seen items into flat 0.01 ties.
  const decayedScore = rawScore * (1 - fatigueFactor);
  return {
    score: Number(Math.max(0.01, decayedScore).toFixed(4)),
    rawScore: Number(rawScore.toFixed(4)),
    downrankFactor,
    fatigueFactor,
  };
}

function scoreArticleHybrid(
  item: DiscoverCatalogArticle,
  nowMs: number,
  preferredTopics: Set<string>,
  profile: UserSignalProfile | null,
  halfLifeDays: number = 10,
  fatigueLookup?: ExposureFatigueLookup | null
): number {
  return scoreArticleHybridDetailed(item, nowMs, preferredTopics, profile, halfLifeDays, fatigueLookup).score;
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

export async function hydrateDiscoverCardsWithAuthorRegistry(
  cards: DiscoverCard[],
  env: DiscoverEnv,
  requestUrl: string,
  ctx?: ExecutionContext,
  options: {
    enqueueMissing?: boolean;
    maxEnqueue?: number;
    deferredTasks?: Array<() => Promise<unknown>>;
    requestCache?: DiscoverRequestProofCache;
  } = {}
): Promise<void> {
  if (cards.length === 0) return;

  const rawPairs = cards
    .filter((c) => Boolean(c.author_name?.trim()) && Boolean(c.source_domain?.trim()))
    .map((c) => ({ domain: c.source_domain, authorName: c.author_name }));

  const dedupedPairs: Array<{ mapKey: string; domain: string; authorName: string }> = [];
  const seenKeys = new Set<string>();
  for (const pair of rawPairs) {
    const dom = normalizeRegistryDomain(pair.domain);
    const slug = normalizeAuthorKeySlug(pair.authorName);
    if (!dom || !slug) continue;
    const mapKey = `${dom}::${slug}`;
    if (seenKeys.has(mapKey)) continue;
    seenKeys.add(mapKey);
    dedupedPairs.push({ mapKey, domain: dom, authorName: pair.authorName });
  }

  let batchMap = new Map<string, AuthorCardSummaryLookupResult>();
  if (env.CONTENT_BUCKET && dedupedPairs.length > 0) {
    // 1. Fresh per-isolate cache entries take precedence over any shared bundle.
    batchMap = readCachedAuthorCardSummaryEntries(env.CONTENT_BUCKET, dedupedPairs);
    const uncachedPairs = dedupedPairs.filter((entry) => !batchMap.has(entry.mapKey));
    if (uncachedPairs.length > 0) {
      // 2. Single ETag-cached `card-chrome.json` bundle shared with brand hydration.
      const chrome = await loadDiscoverCardChrome(env.CONTENT_BUCKET, options.requestCache);
      let unresolvedPairs = uncachedPairs;
      if (chrome) {
        const nowMs = Date.now();
        const seeded = new Map<string, AuthorCardSummaryLookupResult>();
        unresolvedPairs = [];
        for (const entry of uncachedPairs) {
          if (isAuthorCardSummaryLocallyInvalidated(env.CONTENT_BUCKET, entry.mapKey, nowMs)) {
            unresolvedPairs.push(entry);
            continue;
          }
          const chromeSummary = chrome.authors[entry.mapKey];
          if (chromeSummary) {
            const outcome: AuthorCardSummaryLookupResult = { hit: true, summary: chromeSummary };
            batchMap.set(entry.mapKey, outcome);
            seeded.set(entry.mapKey, outcome);
          } else if (isFreshChromeMiss(chrome.author_misses?.[entry.mapKey], nowMs)) {
            const outcome: AuthorCardSummaryLookupResult = { hit: false, summary: null, missConfirmed: true };
            batchMap.set(entry.mapKey, outcome);
            seeded.set(entry.mapKey, outcome);
          } else {
            unresolvedPairs.push(entry);
          }
        }
        if (seeded.size > 0) {
          seedAuthorCardSummariesIntoCache(env.CONTENT_BUCKET, seeded, nowMs);
        }
      }
      // 3. Fallback to compact `authors/by-summary/*` (then legacy `by-key/*`) only for unbundled/invalidated misses.
      if (unresolvedPairs.length > 0) {
        const fetched = await lookupAuthorCardSummariesBatch(env, unresolvedPairs, {
          computeNeedsRevalidation: shouldRevalidateIncompleteAuthorRecord,
        });
        const confirmedForChrome = new Map<string, AuthorCardSummaryLookupResult>();
        for (const [k, v] of fetched) {
          batchMap.set(k, v);
          if (v.hit || v.missConfirmed) {
            confirmedForChrome.set(k, v);
          }
        }
        if (confirmedForChrome.size > 0) {
          scheduleDiscoverCardChromeBackfill(
            env.CONTENT_BUCKET,
            ctx,
            { authors: confirmedForChrome },
            options.deferredTasks
          );
        }
      }
    }
  }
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

    if (lookup?.hit && lookup.summary) {
      resolvedAuthorId = lookup.summary.author_id;
      resolvedAvatarUrl = resolvePublicAvatarUrl(lookup.summary, requestUrl, env);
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
      (!lookup?.hit || !lookup.summary || lookup.summary.needs_revalidation)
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
    const runEnqueue = () =>
      Promise.all(
        pendingEnrichJobs.map((job) =>
          enqueueAuthorEnrichJob(
            env,
            {
              authorId: job.authorId || undefined,
              domain: job.domain,
              authorName: job.authorName,
              articleUrl: usesPublishedReadingCatalog(env) ? undefined : job.articleUrl,
              trigger: "discover_feed",
            },
            ctx
          ).catch(() => {})
        )
      );
    if (options.deferredTasks) {
      options.deferredTasks.push(runEnqueue);
    } else if (ctx && typeof ctx.waitUntil === "function") {
      ctx.waitUntil(Promise.resolve().then(runEnqueue));
    }
  }
}

export async function hydrateDiscoverCardsWithPublisherBrandRegistry(
  cards: DiscoverCard[],
  env: DiscoverEnv,
  requestUrl: string,
  ctx?: ExecutionContext,
  options: {
    enqueueMissing?: boolean;
    maxEnqueue?: number;
    deferredTasks?: Array<() => Promise<unknown>>;
    requestCache?: DiscoverRequestProofCache;
  } = {}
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

  const allDomains = Array.from(domainSiteNames.keys());
  const brandMap = new Map<string, PublisherBrandRecord>();
  if (env.CONTENT_BUCKET && allDomains.length > 0) {
    // 1. Fresh per-isolate cache entries (including negative misses) win over shared bundle.
    const cachedBrands = readCachedPublisherBrands(env.CONTENT_BUCKET, allDomains);
    const uncachedDomains: string[] = [];
    for (const dom of allDomains) {
      if (cachedBrands.has(dom)) {
        const hit = cachedBrands.get(dom);
        if (hit) brandMap.set(dom, hit);
      } else {
        uncachedDomains.push(dom);
      }
    }
    if (uncachedDomains.length > 0) {
      // 2. Shared ETag-cached `card-chrome.json` bundle (deduped per request with author hydration).
      const chrome = await loadDiscoverCardChrome(env.CONTENT_BUCKET, options.requestCache);
      let unresolvedDomains = uncachedDomains;
      if (chrome) {
        const nowMs = Date.now();
        const seeded = new Map<string, PublisherBrandRecord | null>();
        unresolvedDomains = [];
        for (const dom of uncachedDomains) {
          const chromeBrand = chrome.brands[dom];
          const inflated = chromeBrand ? inflatePublisherBrandRecordFromChrome(dom, chromeBrand) : null;
          if (inflated) {
            brandMap.set(dom, inflated);
            seeded.set(dom, inflated);
          } else if (isFreshChromeMiss(chrome.brand_misses?.[dom], nowMs)) {
            seeded.set(dom, null);
          } else {
            unresolvedDomains.push(dom);
          }
        }
        if (seeded.size > 0) {
          seedPublisherBrandsIntoCache(env.CONTENT_BUCKET, seeded, nowMs);
        }
      }
      // 3. Per-key R2 fallback + non-blocking backfill for confirmed hits/misses only (never transient R2 errors
      // or unverified SVG records whose deferred heal has not yet completed).
      if (unresolvedDomains.length > 0) {
        const fetched = await lookupPublisherBrandBatch(env, unresolvedDomains, ctx, {
          deferredTasks: options.deferredTasks,
          onSvgHealed: (healedBrands) => {
            scheduleDiscoverCardChromeBackfill(env.CONTENT_BUCKET, ctx, { brands: healedBrands });
          },
        });
        for (const [dom, rec] of fetched) {
          brandMap.set(dom, rec);
        }
        const postLookupCache = readCachedPublisherBrands(env.CONTENT_BUCKET, unresolvedDomains);
        const confirmedMissDomains = unresolvedDomains.filter(
          (dom) => !fetched.has(dom) && postLookupCache.get(dom) === null
        );
        const verifiedBrandsForChrome = new Map<string, PublisherBrandRecord>();
        for (const [dom, rec] of fetched) {
          const pendingDeferredSvgHeal =
            Boolean(options.deferredTasks) &&
            !rec.svg_style_verified &&
            Boolean(rec.logo_dark_svg_r2_key || rec.logo_light_svg_r2_key);
          if (!pendingDeferredSvgHeal) {
            verifiedBrandsForChrome.set(dom, rec);
          }
        }
        if (verifiedBrandsForChrome.size > 0 || confirmedMissDomains.length > 0) {
          scheduleDiscoverCardChromeBackfill(
            env.CONTENT_BUCKET,
            ctx,
            { brands: verifiedBrandsForChrome, checkedBrandDomains: confirmedMissDomains },
            options.deferredTasks
          );
        }
      }
    }
  }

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
    const runEnqueue = () =>
      Promise.all(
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
    if (options.deferredTasks) {
      options.deferredTasks.push(runEnqueue);
    } else if (ctx && typeof ctx.waitUntil === "function") {
      ctx.waitUntil(Promise.resolve().then(runEnqueue));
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

/** Editorial review is a property of the work, never of its reader or the number left. */
function approvedEditorialItem(item: DiscoverCatalogArticle, nowMs = Date.now()): boolean {
  if (discoverOwnerPaywallHeld(item.source_domain) || discoverOwnerPaywallUrl(item.canonical_url) ||
      isNonEssayDiscoverCandidate(item)) return false;
  // Podcast playback is separately curated. Do not turn it into a prose review.
  if (item.content_kind === "podcast_episode") return item.jev_triage_action !== "suppress_from_discover";
  return passesArticleReview(item) && (item.approval_proof_cutoff_at !== undefined || isRecentAssessment(item, nowMs));
}

function hiddenKeys(profile: UserSignalProfile | null, excludeUrls?: Set<string>) {
  const hidden = new Set<string>();
  for (const raw of [...(profile?.dismissed_urls ?? []), ...(excludeUrls ?? [])]) {
    const key = canonicalizeUrl(raw);
    if (key) hidden.add(key);
  }
  return hidden;
}

function editorialDenials(items: DiscoverCatalogArticle[], hidden: Set<string>, nowMs = Date.now()) {
  const denied = new Set(hidden);
  for (const item of items) {
    if (!approvedEditorialItem(item, nowMs)) {
      const key = canonicalizeUrl(item.canonical_url);
      if (key) denied.add(key);
    }
  }
  return denied;
}

// A presentation id is not a database id. Check the exact published link
// and one body proof before sending the stable, normalized key to the reader's
// private write path. We never look up a reader-selected external URL.
export async function publishedReadingEventKey(env: DiscoverEnv, url: string): Promise<string | null> {
  if (!publicArticleUrl(url)) return null;
  if (env.DISCOVER_PUBLIC_READING !== "true" || env.DISCOVER_AUTOMATIC_READING !== "true" || !env.CONTENT_BUCKET) {
    throw new Error("reading_receipt_unavailable");
  }
  const snapshot = await publishedReading(env);
  if (!snapshot?.automated) throw new Error("reading_receipt_unavailable");
  if (!(Date.parse(snapshot.run_completed_at || "") <= Date.now())) return null;
  const canonical = canonicalizeUrl(url);
  const selected = snapshot.items.find(row => row.canonical_url === url && isAcceptedReading(row));
  if (!canonical || !selected) return null;
  // A contradictory alias cannot become a grant by arriving before its denial.
  if (editorialDenials(snapshot.items, new Set()).has(canonical)) return null;
  // A HEAD or a fresh filename is not evidence of readable prose. This
  // single first-party check is reserved for an explicit reading command,
  // never on a feed request or as an eligibility limit on the catalog.
  const key = readingKey(url);
  const proof = await env.CONTENT_BUCKET.get(key);
  if (!proof || proof.key !== key || !matchesReadingBody(proof.uploaded, selected) ||
      !Number.isSafeInteger(proof.size) || proof.size <= 0 || proof.size > 16 * 1024 * 1024) return null;
  const article = await proof.json<WebExtractResponse>();
  if (!validPublicText(article, url)) return null;
  const allowed = await bodyAuthority(env, snapshot, url);
  if (allowed === null) throw new Error("reading_receipt_unavailable");
  return allowed ? readingDigest(canonical) : null;
}

function selectableArticles(
  items: DiscoverCatalogArticle[],
  hidden = new Set<string>(),
  nowMs = Date.now()
) {
  // A pending alias and a current approval for the same work are ambiguous;
  // the order in which they arrived must not decide what gets exposed.
  const unavailable = editorialDenials(items, hidden, nowMs);
  return items.filter(item => {
    const key = canonicalizeUrl(item.canonical_url);
    if (!key || unavailable.has(key)) return false;
    unavailable.add(key);
    return true;
  });
}

function deterministicTieBreakHash(value: string): number {
  let h = 2166136261;
  for (let i = 0; i < value.length; i += 1) {
    h ^= value.charCodeAt(i);
    h = Math.imul(h, 16777619);
  }
  return h >>> 0;
}

export function buildSectionItems(
  section: DiscoverSectionSlug,
  catalogItems: DiscoverCatalogArticle[],
  options: {
    nowMs: number;
    preferredTopics: Set<string>;
    profile: UserSignalProfile | null;
    excludeUrls?: Set<string>;
    preFiltered?: boolean;
    applyExposureFatigue?: boolean;
    editionIndex?: EditionIndex;
    fatigueLookup?: ExposureFatigueLookup | null;
    positiveSourceHosts?: ReadonlySet<string> | null;
  }
): Array<{
  item: DiscoverCatalogArticle;
  score: number;
  rawScore: number;
  downrankFactor: number;
  publishedMs: number;
  tieHash: number;
  reasonType: string;
  reasonLabel: string;
}> {
  // Missing covers do not disqualify text cards. A missing review does.
  const editionIndex = options.editionIndex;
  const hidden = hiddenKeys(options.profile, options.excludeUrls);
  const eligible = options.preFiltered
    ? (hidden.size ? catalogItems.filter(item => {
        const key = editionIndex?.itemMeta.get(item)?.canonicalKey ?? canonicalizeUrl(item.canonical_url);
        return !!key && !hidden.has(key);
      }) : catalogItems)
    : selectableArticles(catalogItems, hidden, options.nowMs);
  const personalized = section === "for_you";
  const affinity = personalized ? options.preferredTopics : new Set<string>();
  const profile = personalized ? options.profile : null;
  const fatigueLookup =
    options.fatigueLookup !== undefined
      ? options.fatigueLookup
      : options.applyExposureFatigue && options.profile
        ? buildExposureFatigueLookup(options.profile, options.nowMs)
        : null;
  const positiveSourceHosts =
    options.positiveSourceHosts !== undefined
      ? options.positiveSourceHosts
      : profile
        ? buildPositiveSourceHostSet(profile)
        : null;

  let filtered: DiscoverCatalogArticle[] = eligible;
  let halfLifeDays = 10;
  let reasonType = "editorial_pick";
  let reasonLabel = "Editorial pick";

  switch (section) {
    case "top_picks": {
      halfLifeDays = 14;
      reasonType = "editorial_pick";
      reasonLabel = "Top editorial pick";
      break;
    }
    case "for_you":
      halfLifeDays = 12;
      reasonLabel = "Discover pick";
      break;
    case "deep_reads":
    case "five_min_reads": {
      const long = section === "deep_reads";
      filtered = eligible.filter(item => railAcceptsItem(section, item, options.nowMs, personalized));
      halfLifeDays = long ? 30 : 7;
      reasonLabel = long ? "Deep long-form essay" : "Quick 5-min read";
      break;
    }
    case "rising":
      filtered = eligible.filter(i => {
        const meta = editionIndex?.itemMeta.get(i);
        if (meta) {
          const age = options.nowMs - meta.publishedOnlyMs;
          return !meta.historicalLane && age >= 0 && age < 7 * 86400_000;
        }
        return isRecentPublication(i, options.nowMs);
      });
      halfLifeDays = 3;
      reasonType = "external_trending";
      reasonLabel = "Freshly published";
      break;
    case "topics":
      halfLifeDays = 14;
      reasonLabel = "Topic spotlight";
      break;
  }

  return filtered
    .map((item) => {
      const meta = editionIndex?.itemMeta.get(item);
      const detailed = scoreArticleHybridDetailed(
        item,
        options.nowMs,
        affinity,
        profile,
        halfLifeDays,
        fatigueLookup,
        meta,
        positiveSourceHosts,
      );
      let sectionBonus = 0;
      const publishedMs = meta ? meta.publishedMs : (Date.parse(item.published_at || item.discovered_at || "") || 0);
      if (section === "deep_reads" || section === "five_min_reads") {
        sectionBonus = 0.15;
      } else if (section === "rising") {
        const ageHours = Math.max(
          0,
          (options.nowMs - (publishedMs || options.nowMs)) /
            3_600_000
        );
        sectionBonus = Math.exp(-ageHours / 48) * 0.35;
      }
      const fatigueFactor = detailed.fatigueFactor;
      const rawScore = Number((detailed.rawScore + sectionBonus * detailed.downrankFactor).toFixed(4));
      const score = Number(Math.max(0.01, detailed.score + sectionBonus * detailed.downrankFactor * (1 - fatigueFactor)).toFixed(4));
      const hasTopicWeight = profile?.topic_weights !== undefined;
      const matches = (affinity.size > 0 || hasTopicWeight)
        ? item.topics.filter((topic) => affinity.has(topic) || (profile?.topic_weights[topic] ?? 0) > 0)
        : [];
      const topic = section === "topics" ? item.topics[0] : undefined;
      return {
        item,
        score,
        rawScore,
        downrankFactor: detailed.downrankFactor,
        publishedMs,
        tieHash: meta ? meta.tieHash : deterministicTieBreakHash(item.canonical_url),
        reasonType: matches.length ? "topic_match" : reasonType,
        reasonLabel: matches.length
          ? "Matches " + matches.slice(0, 2).join(" & ")
          : topic ? "In " + topic.toUpperCase() : reasonLabel,
      };
    })
    .sort((a, b) =>
      (b.score - a.score) ||
      (b.rawScore - a.rawScore) ||
      (b.publishedMs - a.publishedMs) ||
      (a.tieHash - b.tieHash) ||
      a.item.canonical_url.localeCompare(b.item.canonical_url)
    );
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

const RELATED_RECENT_SUMMARY_FALLBACK_LIMIT = 250;

export function rankRelatedArticles(
  catalogItems: DiscoverCatalogArticle[],
  query: { url?: string; title?: string; topics?: string[]; limit?: number; preFiltered?: boolean },
  hidden = new Set<string>(),
  editionIndex?: EditionIndex,
): DiscoverCard[] {
  const limit = Math.min(Math.max(query.limit ?? 6, 1), 20);
  const queryCanonical = query.url ? canonicalizeUrl(query.url) : null;
  const queryTokens = tokenizeForSimilarity(`${query.title || ""} ${(query.topics || []).join(" ")}`);
  const queryTopics = new Set((query.topics || []).map((t) => t.toLowerCase().trim()).filter(Boolean));
  const canonicalOf = (item: DiscoverCatalogArticle) =>
    editionIndex?.itemMeta.get(item)?.canonicalKey ?? canonicalizeUrl(item.canonical_url);

  // A read anchor is valid, but only a qualified work can supply topics.
  const qualified = query.preFiltered ? catalogItems : selectableArticles(catalogItems);
  let anchorDomain = "";
  if (queryCanonical) {
    const anchor = qualified.find(item => canonicalOf(item) === queryCanonical);
    if (anchor) {
      anchorDomain = anchor.source_domain.toLowerCase();
      for (const tok of tokenizeForSimilarity(`${anchor.title} ${anchor.summary}`)) {
        queryTokens.add(tok);
      }
      for (const t of anchor.topics) {
        queryTopics.add(t);
      }
    } else {
      try {
        anchorDomain = new URL(queryCanonical).hostname.replace(/^www\./, "").toLowerCase();
      } catch {
        anchorDomain = "";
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
  const hasQueryTokens = queryTokens.size > 0;
  const queryTokenList = hasQueryTokens ? Array.from(queryTokens) : [];

  // Pre-filter before tokenizing full summaries: always retain shared-topic, same-domain,
  // and title-matching candidates; for remaining items without topic/domain/title overlap,
  // only tokenize summaries for the most recent bounded cohort to protect Worker CPU.
  type PreFilteredEntry = { item: DiscoverCatalogArticle; topicOverlap: number; pubMs: number };
  const primaryCandidates: PreFilteredEntry[] = [];
  const recencyFallback: PreFilteredEntry[] = [];

  for (const item of qualified) {
    const key = canonicalOf(item);
    if (!key || key === queryCanonical || hidden.has(key)) continue;

    let topicOverlap = 0;
    if (queryTopics.size > 0) {
      for (const t of item.topics) {
        if (queryTopics.has(t)) topicOverlap += 1;
      }
    }
    if (!hasQueryTokens && topicOverlap === 0) continue;

    const meta = editionIndex?.itemMeta.get(item);
    const pubMs = (meta ? meta.publishedMs : Date.parse(item.published_at || item.discovered_at || "")) || nowMs;

    if (topicOverlap > 0 || (anchorDomain && item.source_domain.toLowerCase() === anchorDomain)) {
      primaryCandidates.push({ item, topicOverlap, pubMs });
      continue;
    }

    if (hasQueryTokens) {
      const titleLower = item.title.toLowerCase();
      if (queryTokenList.some(tok => titleLower.includes(tok))) {
        primaryCandidates.push({ item, topicOverlap, pubMs });
      } else {
        recencyFallback.push({ item, topicOverlap, pubMs });
      }
    }
  }

  let candidates: PreFilteredEntry[];
  if (!hasQueryTokens || recencyFallback.length === 0) {
    candidates = primaryCandidates;
  } else if (recencyFallback.length <= RELATED_RECENT_SUMMARY_FALLBACK_LIMIT) {
    candidates = primaryCandidates.concat(recencyFallback);
  } else {
    recencyFallback.sort((a, b) => b.pubMs - a.pubMs);
    candidates = primaryCandidates.concat(recencyFallback.slice(0, RELATED_RECENT_SUMMARY_FALLBACK_LIMIT));
  }

  const scored = candidates
    .map(({ item, topicOverlap, pubMs }) => {
      let overlap = 0;
      let lexicalScore = 0;
      if (hasQueryTokens) {
        const itemTokens = tokenizeForSimilarity(`${item.title} ${item.summary} ${item.topics.join(" ")}`);
        for (const tok of queryTokens) {
          if (itemTokens.has(tok)) overlap += 1;
        }
        const unionSize = Math.max(1, queryTokens.size + itemTokens.size - overlap);
        lexicalScore = overlap / Math.sqrt(unionSize);
      }

      const topicScore = queryTopics.size > 0 ? topicOverlap / Math.max(1, queryTopics.size) : 0;
      const ageDays = Math.max(0, (nowMs - pubMs) / (1000 * 60 * 60 * 24));
      const freshness = Math.exp(-ageDays / 30);

      if (!overlap && !topicOverlap) return null;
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

      return {
        item, score: totalScore, reasonLabel,
        reasonType: topicOverlap > 0 ? "topic_match" : "lexical_interest_match",
      };
    })
    .filter(entry => entry !== null)
    .sort((a, b) => b.score - a.score);

  const diversified = applyPublisherDiversityCap(
    scored.map((s) => ({ ...s, source_domain: s.item.source_domain })),
    limit,
    PUBLISHER_DIVERSITY_CAP
  );

  const emptySaved = new Set<string>();
  return diversified.map((entry) =>
    toDiscoverCard(entry.item, entry.score, entry.reasonType, entry.reasonLabel, emptySaved)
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

function refreshExplorationBoost(canonicalUrl: string, seed: number, downrankFactor = 1.0): number {
  let h = 2166136261 ^ (seed & 0xffffffff);
  for (let i = 0; i < canonicalUrl.length; i += 1) {
    h ^= canonicalUrl.charCodeAt(i);
    h = Math.imul(h, 16777619);
  }
  return (((h >>> 0) % 1000) / 1000) * 0.14 * downrankFactor;
}

const MAX_REFRESH_WINDOW = 96;
type LoadDiscoverProjection = (window?: string) => Promise<Response | null>;

function confirmedPositions(raw: string | null, size: number): number[] | null {
  if (size < 1 || size > MAX_REFRESH_WINDOW || !raw || raw.length >= 3 * MAX_REFRESH_WINDOW) return null;
  if (raw === "-") return [];
  const positions: number[] = [];
  for (const value of raw.split(",")) {
    const n = Number(value);
    if (!/^(0|[1-9][0-9]?)$/.test(value) || n >= size || n <= (positions.at(-1) ?? -1)) return null;
    positions.push(n);
  }
  return positions;
}

async function loadFeedPersonalization(
  load: LoadDiscoverProjection, shortlist: string[], observation?: DiscoverResponseObservation,
): Promise<{ backend: Record<string, unknown>; excluded: Set<string>; dismissals: BackendEntityDismissals } | Response> {
  const window = shortlist.map(readingDigest).join(",");
  observation?.projectionStarted(shortlist.length);
  const response = await load(window || undefined);
  observation?.projectionResponse(response?.status);
  const excluded = new Set<string>();
  if (response?.status === 401 || response?.status === 403) {
    return Response.json({ code: "discover_access_denied" }, {
      status: response.status, headers: { "Cache-Control": "private, no-store", Vary: "Authorization" },
    });
  }
  if (response?.status !== 200 || !confirmsPersonalSelection(response)) return selectionUnavailable("projection_invalid_or_unavailable");
  let backend: unknown;
  try {
    backend = await response.json();
  } catch {
    return selectionUnavailable("projection_json_parse_failed");
  }
  if (!backend || typeof backend !== "object" || !("sections" in backend) || !Array.isArray(backend.sections)) {
    return selectionUnavailable("projection_missing_sections");
  }
  const result = backend as Record<string, unknown>;
  // Ordinals apply only to this particular in-memory list. Never add this
  // private response header or its values to an API record or telemetry.
  if (shortlist.length) {
    const positions = confirmedPositions(response.headers.get("X-ReaderPod-Discover-Completed-V3"), shortlist.length);
    if (!positions) return selectionUnavailable("projection_invalid_completed_header");
    for (const index of positions) excluded.add(shortlist[index]);
  }
  const dismissals = extractBackendDismissals(result);
  for (const url of dismissals.urls) {
    excluded.add(url);
  }
  return { backend: result, excluded, dismissals };
}

// Home is a preview, not an exhaustive section or a stored reading history.
// A continuation advances one fixed cohort before per-reader suppression.
// Never loop to fill a page: a sparse cohort returns immediately.
// An opt-in receipt means returned cards; the client echoes it only after rendering.
// The scope and account are never serialized in the receipt.
// Held private port: one current account/filter transaction, bounded requests.
// No transition may attach it without a verified service-side pilot owner.
type DiscoverViewportHistory = {
  acknowledgeAndIntersect(scope: string, acknowledge: readonly string[], candidates: readonly string[], mayInitialize: boolean): Promise<{ state: "current"; seen: readonly string[] } | { state: "unavailable" }>;
};

const HOME_IMPRESSION = "X-ReaderPod-Discover-Viewport";
async function impressionCodec(secret: string, viewerScope: string, issueContext: string) {
  const utf = new TextEncoder();
  const key = await crypto.subtle.importKey("raw", utf.encode(secret), {name:"HMAC",hash:"SHA-256"}, false, ["sign","verify"]);
  const hex = (value: Uint8Array) => Array.from(value, b => b.toString(16).padStart(2,"0")).join("");
  const proof = (payload: string) => utf.encode("discover-home-viewport-v5:" + viewerScope + ":" + payload);
  const parse = (v: string) => /^(?:[0-9a-f]{32}){0,96}$/.test(v) ? v.match(/.{32}/g) ?? [] : null;
  return {
    async tag(url: string) {
      // URL is validated canonical public work identity; stable across signing rotation.
      return (await sha256Hex("discover-viewport-stable-work-v5:" + url)).slice(0,32);
    },
    async read(v: string) {
      const [ticket, ackRaw, overflow] = v.split(":");
      const [version, issuedAt, issuedRaw, mac, extra] = ticket.split(".");
      if (overflow !== undefined || extra !== undefined || version !== "imp5" ||
          !/^[0-9a-f]{64}$/.test(issuedAt ?? "") || !/^[0-9a-f]{64}$/.test(mac ?? "")) return null;
      const issued = parse(issuedRaw ?? "!"), ack = parse(ackRaw ?? "!");
      if (!issued || !ack || new Set(issued).size !== issued.length || new Set(ack).size !== ack.length) return null;
      const sig = new Uint8Array(mac.match(/../g)!.map(x => parseInt(x,16)));
      if (!await crypto.subtle.verify("HMAC", key, sig, proof(issuedAt + "." + issuedRaw))) return null;
      const issuedSet = new Set(issued);
      return ack.every(tag => issuedSet.has(tag)) ? ack : null;
    },
    async write(issued: Set<string>) {
      if (issued.size > 96) return null;
      const body = issueContext + "." + [...issued].sort().join("");
      return "imp5." + body + "." + hex(new Uint8Array(await crypto.subtle.sign("HMAC", key, proof(body))));
    }
  };
}

const HOME_SCAN = "X-ReaderPod-Discover-Scan";
const HOME_CURSOR = /^home\.1\.[0-9a-f]{24}\.([1-9][0-9]{0,14})$/;
const MAX_SPARSE_GUEST_WINDOWS = 3;

function homeStart(token: string | null) {
  if (token === null || token === "start") return 0;
  const match = HOME_CURSOR.exec(token);
  const offset = match ? Number(match[1]) : NaN;
  return Number.isSafeInteger(offset) && offset >= 1 ? offset : null;
}

function canUseBoundedReadingProof(env: DiscoverEnv): boolean {
  if (env.DISCOVER_PUBLIC_READING !== "true") return true;
  if (usesPublishedReadingCatalog(env)) return true;
  return typeof env.CONTENT_BUCKET?.head === "function";
}

function passesInMemoryReadingEligibility(
  env: DiscoverEnv,
  snapshot: DiscoverCatalogSnapshot,
  item: DiscoverCatalogArticle,
): boolean {
  if (discoverOwnerPaywallHeld(item.source_domain) || discoverOwnerPaywallUrl(item.canonical_url)) {
    return false;
  }
  if (env.DISCOVER_PUBLIC_READING !== "true") return true;
  if (usesPublishedReadingCatalog(env)) {
    if (item.content_kind === "podcast_episode") {
      return isCurrentReadingEdition(snapshot) && chartEpisode(item);
    }
    return isAcceptedReading(item) && publicArticleUrl(item.canonical_url);
  }
  return item.content_kind === "podcast_episode" || reviewedArticle(item.canonical_url);
}

function fallbackExposureHost(fallbackDomain: string): string {
  return canonicalDiscoverPublisherHost(fallbackDomain);
}

function canonicalExposurePublisher(
  url: string,
  fallbackDomain: string,
  policy?: DiscoverOperatingPolicy,
  editionIndex?: EditionIndex,
): string {
  const cached = editionIndex?.exposureByUrl.get(url);
  if (cached) return cached.publisher;
  const identity = discoverExposurePublisher({ canonical_url: url }, policy);
  if (identity) return identity.publisher;
  return fallbackExposureHost(fallbackDomain);
}

function recommendationWindowCap(
  limit: number,
  policy?: DiscoverOperatingPolicy,
  editionIndex?: EditionIndex,
): (item: DiscoverCatalogArticle) => number {
  const topPct = policy?.concentration_limits.top_publisher_ceiling_pct ?? 10;
  const normalPct = policy?.concentration_limits.normal_publisher_ceiling_pct ?? 5;
  const topSet = policy ? new Set(policy.publisher_tiers.top_publishers.map((d) => canonicalDiscoverPublisherHost(d))) : null;
  return (item: DiscoverCatalogArticle) => {
    const meta = editionIndex?.itemMeta.get(item);
    if (meta) {
      return Math.max(1, Math.floor((limit * meta.exposureCeiling) / 100));
    }
    const identity = discoverExposurePublisher(item, policy);
    const pub = identity ? identity.publisher : canonicalExposurePublisher(item.canonical_url, item.source_domain, policy);
    const ceiling = identity ? identity.ceiling : ((topSet ? topSet.has(pub) : pub === "reuters.com") ? topPct : normalPct);
    return Math.max(1, Math.floor((limit * ceiling) / 100));
  };
}

/**
 * Memoized per-(snapshot, policy.digest) read-path index computed once per live R2 ETag /
 * policy digest. Eliminates ~13×N repeated `new URL()` parses and redundant recommendation-gate
 * validation on every Discover Home, Section, and Related request.
 */
export function getOrBuildEditionIndex(
  snapshot: DiscoverCatalogSnapshot,
  env: DiscoverEnv,
  policy: DiscoverOperatingPolicy = DEFAULT_DISCOVER_OPERATING_POLICY,
): EditionIndex {
  const publicReadingEnabled = env.DISCOVER_PUBLIC_READING === "true";
  const usesPublished = usesPublishedReadingCatalog(env);
  const cacheKey = `${policy.digest}|${publicReadingEnabled ? "1" : "0"}|${usesPublished ? "1" : "0"}`;
  const nowMs = Date.now();

  let byKey = editionIndexCache.get(snapshot);
  const existing = byKey?.get(cacheKey);
  if (
    existing &&
    existing.itemsRef === snapshot.items &&
    existing.itemsLength === snapshot.items.length &&
    nowMs >= existing.notBeforeMs &&
    nowMs < existing.validUntilMs
  ) {
    return existing;
  }

  let notBeforeMs = 0;
  let validUntilMs = Number.POSITIVE_INFINITY;
  if (usesPublished && snapshot.automated === true && snapshot.podcast_sources_checked === true) {
    const runCompletedMs = Date.parse(snapshot.run_completed_at || "");
    if (Number.isFinite(runCompletedMs)) {
      if (nowMs < runCompletedMs) {
        validUntilMs = Math.min(validUntilMs, runCompletedMs);
      } else if (nowMs < runCompletedMs + READING_TTL) {
        notBeforeMs = Math.max(notBeforeMs, runCompletedMs);
        validUntilMs = Math.min(validUntilMs, runCompletedMs + READING_TTL);
      } else {
        notBeforeMs = Math.max(notBeforeMs, runCompletedMs + READING_TTL);
      }
    }
  }

  const recommendationGate = readDiscoverRecommendationGate(snapshot, policy);
  const topPct = policy.concentration_limits.top_publisher_ceiling_pct;
  const normalPct = policy.concentration_limits.normal_publisher_ceiling_pct;
  const topSet = new Set(policy.publisher_tiers.top_publishers.map((d) => canonicalDiscoverPublisherHost(d)));

  const baseDenials = new Set<string>();
  const itemMeta = new Map<DiscoverCatalogArticle, EditionItemMeta>();
  const canonicalByUrl = new Map<string, string | null>();
  const exposureKeyByUrl = new Map<string, string | null>();
  const exposureByUrl = new Map<string, { publisher: string; ceiling: number }>();

  for (const item of snapshot.items) {
    const canonicalKey = canonicalizeUrl(item.canonical_url);
    canonicalByUrl.set(item.canonical_url, canonicalKey);
    if (item.content_kind !== "podcast_episode" && item.approval_proof_cutoff_at === undefined) {
      const assessedMs = Date.parse(item.jev_assessed_at || "");
      if (Number.isFinite(assessedMs)) {
        const expiresMs = assessedMs + 7 * 86400_000;
        if (nowMs < assessedMs) {
          validUntilMs = Math.min(validUntilMs, assessedMs);
        } else if (nowMs < expiresMs) {
          notBeforeMs = Math.max(notBeforeMs, assessedMs);
          validUntilMs = Math.min(validUntilMs, expiresMs);
        } else {
          notBeforeMs = Math.max(notBeforeMs, expiresMs);
        }
      }
    }
    const approved = approvedEditorialItem(item);
    if (!approved && canonicalKey) {
      baseDenials.add(canonicalKey);
    }
    const identity = discoverExposureIdentity(item, policy);
    const exposureKey = identity?.key ?? null;
    const exposurePublisher = identity?.publisher ?? fallbackExposureHost(item.source_domain);
    const exposureCeiling = identity?.ceiling ?? (topSet.has(exposurePublisher) ? topPct : normalPct);
    const inMemoryEligible = passesInMemoryReadingEligibility(env, snapshot, item);
    const publishedOnlyMs = item.published_at ? Date.parse(item.published_at) : Number.NaN;
    const rawPublishedOrDiscoveredMs = Date.parse(item.published_at || item.discovered_at || "");
    const publishedMs = rawPublishedOrDiscoveredMs || 0;
    const historicalLane = item.acquisition_lane === "priority" || item.acquisition_lane === "archive";
    const tieHash = deterministicTieBreakHash(item.canonical_url);
    const rankingSignals = precomputeRankingItemSignals(item);
    const isJevVerified =
      item.jev_assessed === true &&
      typeof item.jev_composite_score === "number" &&
      item.jev_triage_action !== "unassessed";
    const effectiveQuality = isJevVerified
      ? item.jev_composite_score! * EFFECTIVE_QUALITY_JEV_WEIGHT +
        rankingSignals.calibratedQualityWeight * EFFECTIVE_QUALITY_SOURCE_WEIGHT
      : rankingSignals.calibratedQualityWeight * 0.72;
    const downrankFactor =
      item.jev_triage_action === "downrank"
        ? 0.45
        : item.jev_triage_action === "uncertain"
          ? 0.82
          : 1.0;
    const mediaBonus = hasQualifiedDiscoverCover(item) ? 0.025 : 0;
    const timelinessHalfLifeDays =
      JEV_TIMELINESS_HALF_LIFE_DAYS[item.jev_timeliness_type || "timely_discussion"] ||
      JEV_TIMELINESS_HALF_LIFE_DAYS.timely_discussion;

    itemMeta.set(item, {
      canonicalKey,
      exposureKey,
      exposurePublisher,
      exposureCeiling,
      editorialDenied: !approved,
      inMemoryEligible,
      publishedMs,
      rawPublishedOrDiscoveredMs,
      publishedOnlyMs,
      historicalLane,
      tieHash,
      rankingHost: rankingSignals.rankingHost,
      calibratedQualityWeight: rankingSignals.calibratedQualityWeight,
      editorialReach: rankingSignals.editorialReach,
      flagshipEvergreen: rankingSignals.flagshipEvergreen,
      lowerSourceDomain: item.source_domain.toLowerCase(),
      effectiveQuality,
      downrankFactor,
      mediaBonus,
      timelinessHalfLifeDays,
    });
    exposureKeyByUrl.set(item.canonical_url, exposureKey);
    exposureByUrl.set(item.canonical_url, { publisher: exposurePublisher, ceiling: exposureCeiling });
  }

  const seenCanonical = new Set<string>();
  const selectableAll: DiscoverCatalogArticle[] = [];
  const selectableInMemory: DiscoverCatalogArticle[] = [];
  const topicSet = new Set<string>();
  for (const item of snapshot.items) {
    const meta = itemMeta.get(item)!;
    const key = meta.canonicalKey;
    if (!key || baseDenials.has(key) || seenCanonical.has(key)) continue;
    seenCanonical.add(key);
    selectableAll.push(item);
    if (meta.inMemoryEligible) {
      selectableInMemory.push(item);
      for (const topic of item.topics) topicSet.add(topic);
    }
  }

  const index: EditionIndex = {
    itemsRef: snapshot.items,
    itemsLength: snapshot.items.length,
    builtAtMs: nowMs,
    notBeforeMs,
    validUntilMs,
    recommendationGate,
    baseDenials,
    selectableAll,
    selectableInMemory,
    availableTopics: Array.from(topicSet).sort(),
    itemMeta,
    canonicalByUrl,
    exposureKeyByUrl,
    exposureByUrl,
    baseOrderDigests: new Map(),
  };

  if (!byKey) {
    byKey = new Map();
    editionIndexCache.set(snapshot, byKey);
  }
  byKey.set(cacheKey, index);
  return index;
}

function cardReasonForRail(
  slug: DiscoverSectionSlug,
  entry: SectionEntries[number],
  preferredTopics: Set<string>,
  profile: UserSignalProfile | null,
): { reasonType: string; reasonLabel: string } {
  if (slug === "for_you") {
    const matches = entry.item.topics.filter((topic) => preferredTopics.has(topic) || (profile?.topic_weights[topic] ?? 0) > 0);
    if (matches.length) {
      return { reasonType: "topic_match", reasonLabel: "Matches " + matches.slice(0, 2).join(" & ") };
    }
    return { reasonType: "editorial_pick", reasonLabel: "Discover pick" };
  }
  if (slug === "deep_reads") return { reasonType: "editorial_pick", reasonLabel: "Deep long-form essay" };
  if (slug === "five_min_reads") return { reasonType: "editorial_pick", reasonLabel: "Quick 5-min read" };
  if (slug === "rising") return { reasonType: "external_trending", reasonLabel: "Freshly published" };
  if (slug === "topics") {
    const topic = entry.item.topics[0];
    return { reasonType: "editorial_pick", reasonLabel: topic ? "In " + topic.toUpperCase() : "Topic spotlight" };
  }
  return { reasonType: entry.reasonType, reasonLabel: entry.reasonLabel };
}

function railAcceptsItem(slug: DiscoverSectionSlug, item: DiscoverCatalogArticle, nowMs: number, personal: boolean): boolean {
  switch (slug) {
    case "top_picks":
    case "topics":
      return true;
    case "for_you":
      return personal;
    case "deep_reads":
      return !isVideoOnlyUrl(item.canonical_url) && item.content_kind !== "podcast_episode" && item.reading_time_minutes >= 10;
    case "five_min_reads":
      return !isVideoOnlyUrl(item.canonical_url) && item.content_kind !== "podcast_episode" &&
        Number.isInteger(item.reading_time_minutes) && item.reading_time_minutes >= 1 && item.reading_time_minutes <= 5;
    case "rising":
      return isRecentPublication(item, nowMs);
  }
}

function buildContiguousHomeScanSections(
  topEntries: SectionEntries,
  excluded: ReadonlySet<string>,
  options: {
    nowMs: number;
    personal: boolean;
    limitPerSection: number;
    preferredTopics: Set<string>;
    profile: UserSignalProfile | null;
    savedSet: Set<string>;
    recommendationKeys?: ReadonlySet<string>;
    operatingPolicy?: DiscoverOperatingPolicy;
    editionIndex?: EditionIndex;
  },
): { sections: DiscoverSectionPayload[]; consumed: number } {
  const activeSlugs = VALID_DISCOVER_SECTIONS.filter(slug => slug !== "for_you" || options.personal);
  const buckets = new Map<DiscoverSectionSlug, { cards: DiscoverCard[]; domainCounts: Map<string, number> }>();
  for (const slug of activeSlugs) {
    buckets.set(slug, { cards: [], domainCounts: new Map() });
  }
  const pagePublisherCounts = new Map<string, number>();
  const targetCards = Math.min(40, activeSlugs.length * options.limitPerSection);
  const publisherCap = options.recommendationKeys
    ? recommendationWindowCap(Math.max(20, targetCards), options.operatingPolicy, options.editionIndex)
    : null;

  let consumed = 0;
  let totalPlaced = 0;
  for (let idx = 0; idx < topEntries.length; idx++) {
    const entry = topEntries[idx];
    const meta = options.editionIndex?.itemMeta.get(entry.item);
    const key = meta ? meta.canonicalKey : canonicalizeUrl(entry.item.canonical_url);
    if (!key || excluded.has(key)) {
      consumed = idx + 1;
      continue;
    }
    const pubKey = publisherCap
      ? (meta ? meta.exposurePublisher : canonicalExposurePublisher(entry.item.canonical_url, entry.item.source_domain, options.operatingPolicy))
      : "";
    const maxForPage = publisherCap ? publisherCap(entry.item) : Number.MAX_SAFE_INTEGER;
    if (publisherCap && (totalPlaced >= targetCards || (pagePublisherCounts.get(pubKey) ?? 0) >= maxForPage)) {
      break;
    }
    const domain = entry.item.source_domain.toLowerCase();
    let placed = false;
    for (const slug of activeSlugs) {
      if (!railAcceptsItem(slug, entry.item, options.nowMs, options.personal)) continue;
      const bucket = buckets.get(slug)!;
      const domainCap = slug === "top_picks" ? 1 : PUBLISHER_DIVERSITY_CAP;
      if (bucket.cards.length >= options.limitPerSection) continue;
      if ((bucket.domainCounts.get(domain) ?? 0) >= domainCap) continue;
      const reason = cardReasonForRail(slug, entry, options.preferredTopics, options.profile);
      bucket.cards.push(toDiscoverCard(entry.item, entry.score, reason.reasonType, reason.reasonLabel, options.savedSet));
      bucket.domainCounts.set(domain, (bucket.domainCounts.get(domain) ?? 0) + 1);
      if (publisherCap) {
        pagePublisherCounts.set(pubKey, (pagePublisherCounts.get(pubKey) ?? 0) + 1);
      }
      totalPlaced++;
      placed = true;
      break;
    }
    if (!placed) break;
    consumed = idx + 1;
  }

  const remainingAvailable = topEntries.slice(consumed).some(row => {
    const key = options.editionIndex?.itemMeta.get(row.item)?.canonicalKey ?? canonicalizeUrl(row.item.canonical_url);
    return !!key && !excluded.has(key);
  });
  const sections: DiscoverSectionPayload[] = activeSlugs.map(slug => {
    const meta = SECTION_METADATA[slug];
    const cards = buckets.get(slug)!.cards;
    return {
      section_key: slug,
      slug,
      title: meta.title,
      subtitle: meta.subtitle,
      layout: meta.layout,
      has_more: remainingAvailable,
      cards,
    };
  });
  return { sections, consumed };
}

async function prepareHomeScan(
  token: string, start: number, ranked: SectionEntries,
  edition: DiscoverCatalogSnapshot, viewer: string, topics: Set<string>,
  limit: number, refresh: boolean, reserve: boolean, language: string | null,
) {
  // A rolling order, changed permission or changed filter must not turn a
  // continuation into page one. Only the opaque digest leaves this scope.
  const scope = await sha256Hex(JSON.stringify([
    "home-v1", viewer, [...topics].sort(), limit, refresh, reserve, language,
    edition.generated_at, edition.run_completed_at,
    ranked.map(row => [row.item.canonical_url, row.item.content_kind]),
  ]));
  const cursor = async (at: number, disabled: boolean) => {
    const digest = await sha256Hex(scope + ":" + at + ":" + Number(disabled));
    return "home.1." + digest.slice(0, 24) + "." + at;
  };
  let previous: boolean | undefined;
  if (start) {
    const [enabled, disabled] = await Promise.all([cursor(start, false), cursor(start, true)]);
    if (token !== enabled && token !== disabled) return null;
    previous = token === disabled;
  }
  return { previous, cursorAt: (at: number, disabled: boolean) => cursor(at, disabled) };
}

interface DiscoverDegradationDiagnostics {
  route?: "feed" | "section";
  stage: string;
  status: number;
  outcome: "error" | "empty";
  served_count: number;
  fresh_proofs?: number;
  stale_proofs?: number;
  missing_proofs?: number;
  failed_proofs?: number;
  unique_publishers?: number;
  backfill_attempted?: boolean;
  catalog_items?: number;
  candidate_window?: number;
  section_slug?: string;
}

function logDiscoverDegradation(event: DiscoverDegradationDiagnostics): void {
  console.error("discover_degradation", JSON.stringify({
    route: event.route ?? "feed",
    ...event,
  }));
}

function selectionUnavailable(
  stage = "unknown",
  diagnostics: Partial<Omit<DiscoverDegradationDiagnostics, "stage" | "status" | "outcome" | "served_count">> = {},
) {
  logDiscoverDegradation({
    route: "feed",
    stage,
    status: 503,
    outcome: "error",
    served_count: 0,
    ...diagnostics,
  });
  return Response.json({ code: "discover_selection_unavailable" }, {
    status: 503, headers: { "Cache-Control": "private, no-store", Vary: "Authorization" },
  });
}

export async function handleDiscoverFeed(
  request: Request,
  env: DiscoverEnv,
  ctx?: ExecutionContext,
  loadProjection?: LoadDiscoverProjection,
  observation?: DiscoverResponseObservation,
  impressionTrialApproved = false,
  viewportHistory?: DiscoverViewportHistory,
): Promise<Response> {
  // Missing backend configuration is not a guest or a confirmed empty history.
  if (!loadProjection && request.headers.get("Authorization")?.trim()) {
    return selectionUnavailable("missing_projection");
  }
  const url = new URL(request.url);
  const preferredTopics = parseTopicsParam(url.searchParams.get("topics"));
  const userId = sanitizeUserId(url.searchParams.get("user_id"));
  const refreshParam = (url.searchParams.get("refresh") || "").trim().toLowerCase();
  const forceCatalogSync =
    refreshParam === "catalog" ||
    url.searchParams.get("force_sync") === "1" ||
    url.searchParams.get("force_sync") === "true";
  const userPullRefresh = refreshParam === "1" || refreshParam === "true";
  const scanToken = request.headers.get(HOME_SCAN);
  const start = homeStart(scanToken);
  if (start === null || (scanToken !== null && (!loadProjection || !userId || forceCatalogSync))) {
    return invalidDiscoverCursor();
  }
  const loadMode: CatalogLoadMode = userPullRefresh ? "pull_refresh" : "default";
  const limitPerSection = Math.min(
    Math.max(Number.parseInt(url.searchParams.get("limit_per_section") || "8", 10) || 8, 4),
    20
  );

  // Strictly per-HTTP-request proof & authority confirmation cache. Never shared across requests.
  const requestCache = createDiscoverRequestProofCache();
  // Overlap card-chrome.json load (cold read or conditional ETag check) with catalog/policy/profile
  // and Django so post-Django card hydration does not wait on a serial R2 roundtrip.
  if (env.CONTENT_BUCKET) {
    void loadDiscoverCardChrome(env.CONTENT_BUCKET, requestCache);
  }
  const [policyOutcome, catalogOutcome, profileOutcome] = await timeFeedIO(observation, "catalog", () => Promise.all([
    loadDiscoverOperatingPolicy(env).then(
      value => ({ ok: true as const, value }),
      error => ({ ok: false as const, error }),
    ),
    loadCatalogSnapshot(env, ctx, loadMode, requestCache).then(
      value => ({ ok: true as const, value }),
      error => ({ ok: false as const, error }),
    ),
    loadUserSignalProfile(env, userId).then(
      value => ({ ok: true as const, value }),
      error => ({ ok: false as const, error }),
    ),
  ]));
  if (!policyOutcome.ok) {
    const error = policyOutcome.error;
    if (error instanceof Error && error.message === "discover_operating_policy_unavailable") {
      return selectionUnavailable("operating_policy_invalid");
    }
    return selectionUnavailable("operating_policy_read_error");
  }
  if (!catalogOutcome.ok) {
    observation?.proofFailed(catalogOutcome.error);
    return selectionUnavailable("catalog_read_error");
  }
  if (!profileOutcome.ok) {
    observation?.proofFailed(profileOutcome.error);
    return selectionUnavailable("catalog_read_error");
  }
  const operatingPolicy = policyOutcome.value;
  const catalog = catalogOutcome.value;
  const profile = profileOutcome.value;
  if (!catalog) return selectionUnavailable("catalog_unavailable");
  const { snapshot, cacheStatus } = catalog;
  observation?.catalog(cacheStatus);

  const editionIndex = getOrBuildEditionIndex(snapshot, env, operatingPolicy);
  const recommendationGate = editionIndex.recommendationGate;
  if (recommendationGate.state === "invalid") {
    return selectionUnavailable("recommendation_gate_invalid", { catalog_items: snapshot.items.length });
  }
  const recommendationKeys = liveRecommendationKeys(recommendationGate);
  const exposureKeyOf = (card: { canonical_url?: unknown; url?: unknown }): string | null => {
    const raw = typeof card.canonical_url === "string" && card.canonical_url ? card.canonical_url : card.url;
    if (typeof raw === "string" && editionIndex.exposureKeyByUrl.has(raw)) {
      return editionIndex.exposureKeyByUrl.get(raw) ?? null;
    }
    return discoverExposureKey(card);
  };
  const recommendable = (card: { canonical_url?: unknown; url?: unknown }) =>
    !recommendationKeys || recommendationKeys.has(exposureKeyOf(card) ?? "");

  const useBoundedHead = canUseBoundedReadingProof(env);
  const baseDenials = editionIndex.baseDenials;
  let legacyEligible: ReadingFilter | undefined;
  let readableItems: DiscoverCatalogArticle[];
  if (!useBoundedHead) {
    const legacy = await timeFeedIO(observation, "proof",
      () => prepareReadingFilter(env, snapshot, observation));
    if (!legacy.ready) {
      return selectionUnavailable("legacy_proof_unavailable", { catalog_items: snapshot.items.length });
    }
    legacyEligible = legacy.eligible;
    readableItems = editionIndex.selectableAll.filter(legacyEligible);
  } else {
    readableItems = editionIndex.selectableInMemory;
  }

  const recommendationItems = recommendationKeys
    ? readableItems.filter(item => recommendationKeys.has(editionIndex.itemMeta.get(item)?.exposureKey ?? discoverExposureKey(item) ?? ""))
    : readableItems;
  const savedSet = new Set(profile?.saved_urls || []);
  const nowMs = Date.now();
  // Use the same authorization snapshot for both engines. The window is public
  // article identity only, before publisher limits, not a library/history query.
  const editionTime = Date.parse(snapshot.generated_at);
  // Stabilize scoring only. Every request still rechecks live publication,
  // current rights, withdrawals, expiration, visibility and read state.
  const rankTime = scanToken && Number.isFinite(editionTime) ? Math.min(editionTime, nowMs) : nowMs;
  const previousImpression = request.headers.get(HOME_IMPRESSION);
  const candidateExposureFatigue = Boolean(
    userId &&
    scanToken === null &&
    previousImpression === null &&
    hasExposureFatigueSignals(profile)
  );
  const homeWindowCap = recommendationKeys ? recommendationWindowCap(20, operatingPolicy, editionIndex) : null;
  const rankFatigueLookup =
    candidateExposureFatigue && profile ? buildExposureFatigueLookup(profile, rankTime) : null;
  const positiveSourceHosts = buildPositiveSourceHostSet(profile);
  const resolveInterleaveSignals = (item: DiscoverCatalogArticle) => {
    const meta = editionIndex.itemMeta.get(item);
    if (meta) return meta;
    return precomputeRankingItemSignals(item);
  };
  const interleaveHome = (
    entries: SectionEntries,
    topics: ReadonlySet<string> = preferredTopics,
    userProfile: UserSignalProfile | null = profile,
  ) =>
    interleaveDiscoverHomePools(entries, {
      nowMs: rankTime,
      preferredTopics: topics,
      profile: userProfile,
      resolveItemSignals: resolveInterleaveSignals,
    });
  const diversifyRankedHome = (entries: SectionEntries) =>
    homeWindowCap
      ? discoverWindows(entries, 20, homeWindowCap, operatingPolicy, editionIndex).flat()
      : entries;
  let rawRankedHome = buildSectionItems("top_picks", recommendationItems, {
    nowMs: rankTime,
    preferredTopics,
    profile,
    preFiltered: true,
    applyExposureFatigue: candidateExposureFatigue,
    editionIndex,
    fatigueLookup: rankFatigueLookup,
    positiveSourceHosts,
  });
  // Stage 3 deterministic 3-pool Home interleaving strictly BEFORE ADR-0299 discoverWindows,
  // preserving a 1:1 permutation for ADR-0294 cursor traversal while surfacing mainstream +
  // flagship evergreen + specialist/personalized cards upfront.
  // During Home Scan (`scanToken !== null`), exclude mutable R2 `profile` weights from
  // interleaving so mid-scan opens/saves cannot shift `rankedHome` and invalidate `home.1.*`
  // cursors, and match cold-start vs personalized scan order cleanly against `optedOut`.
  const initialInterleaveProfile = scanToken !== null ? null : profile;
  const rankedHomePersonalized = diversifyRankedHome(
    interleaveHome(rawRankedHome, preferredTopics, initialInterleaveProfile),
  );
  const rankedHomeColdStart =
    scanToken !== null && preferredTopics.size > 0
      ? diversifyRankedHome(interleaveHome(rawRankedHome, new Set(), null))
      : rankedHomePersonalized;
  let rankedHome = rankedHomePersonalized;
  if (start && start >= rankedHome.length) return invalidDiscoverCursor();
  // A hidden server reserve cannot safely change the final denominator
  // when swapped into an independently filtered client view.
  const wantsRefill = !recommendationKeys && url.searchParams.get("top_reserve") === "1";
  let scan: Awaited<ReturnType<typeof prepareHomeScan>> | undefined;
  if (scanToken !== null) {
    if (start && rankedHomeColdStart !== rankedHomePersonalized) {
      const personalizedScan = await prepareHomeScan(
        scanToken, start, rankedHomePersonalized, snapshot, userId, preferredTopics,
        limitPerSection, userPullRefresh, wantsRefill, url.searchParams.get("preferred_lang"),
      );
      if (personalizedScan && personalizedScan.previous === false) {
        scan = personalizedScan;
      } else {
        const coldStartScan = await prepareHomeScan(
          scanToken, start, rankedHomeColdStart, snapshot, userId, preferredTopics,
          limitPerSection, userPullRefresh, wantsRefill, url.searchParams.get("preferred_lang"),
        );
        if (coldStartScan && coldStartScan.previous === true) {
          rankedHome = rankedHomeColdStart;
          scan = coldStartScan;
        } else {
          return invalidDiscoverCursor();
        }
      }
    } else {
      scan = await prepareHomeScan(
        scanToken, start, rankedHome, snapshot, userId, preferredTopics,
        limitPerSection, userPullRefresh, wantsRefill, url.searchParams.get("preferred_lang"),
      );
      if (scan === null) return invalidDiscoverCursor();
    }
  }
  let top = loadProjection ? rankedHome.slice(start, start + MAX_REFRESH_WINDOW) : rankedHome;
  let initialEnd = start + top.length;
  let initialMore = initialEnd < rankedHome.length;
  // Legacy deployments with no publication gate and a single cohort may
  // still admit Django's own, independently read-filtered archive recall.
  let scoped = !!loadProjection && (scanToken !== null || initialMore || env.DISCOVER_PUBLIC_READING === "true");
  const HOME_SLICED_SECTIONS: readonly DiscoverSectionSlug[] = ["deep_reads", "five_min_reads", "rising"];
  const HOME_PRIMARY_TOP_BASE = 48;
  const HOME_PER_SECTION_SLICE = 16;
  const buildBalancedHomeCohort = (
    fullRankedHome: SectionEntries,
    pool: DiscoverCatalogArticle[],
    applyFatigue: boolean,
  ): { topEntries: SectionEntries; cohortItems: DiscoverCatalogArticle[] } => {
    if (scanToken !== null || previousImpression !== null || !scoped || fullRankedHome.length <= MAX_REFRESH_WINDOW) {
      const slice = loadProjection ? fullRankedHome.slice(start, start + MAX_REFRESH_WINDOW) : fullRankedHome;
      return {
        topEntries: slice,
        cohortItems: scoped ? slice.map(row => row.item) : pool,
      };
    }
    const primaryCount = Math.min(HOME_PRIMARY_TOP_BASE, fullRankedHome.length);
    const primaryTop = fullRankedHome.slice(0, primaryCount);
    const seen = new Set<string>();
    for (const row of primaryTop) {
      const key = editionIndex.itemMeta.get(row.item)?.canonicalKey ?? canonicalizeUrl(row.item.canonical_url);
      if (key) seen.add(key);
    }
    const sectionExtras: DiscoverCatalogArticle[] = [];
    const maxSectionExtras = Math.max(0, MAX_REFRESH_WINDOW - primaryTop.length);
    for (const sectionSlug of HOME_SLICED_SECTIONS) {
      if (sectionExtras.length >= maxSectionExtras) break;
        const sectionEntries = diversifyRankedHome(
        buildSectionItems(sectionSlug, pool, {
          nowMs: rankTime,
          preferredTopics,
          profile,
          preFiltered: true,
          applyExposureFatigue: applyFatigue,
          editionIndex,
          fatigueLookup: applyFatigue ? rankFatigueLookup : null,
          positiveSourceHosts,
        }),
      );
      let added = 0;
      for (const row of sectionEntries) {
        if (added >= HOME_PER_SECTION_SLICE || sectionExtras.length >= maxSectionExtras) break;
        const key = editionIndex.itemMeta.get(row.item)?.canonicalKey ?? canonicalizeUrl(row.item.canonical_url);
        if (!key || seen.has(key)) continue;
        seen.add(key);
        sectionExtras.push(row.item);
        added += 1;
      }
    }
    const topFill: SectionEntries = [];
    const remainingSlots = Math.max(0, MAX_REFRESH_WINDOW - primaryTop.length - sectionExtras.length);
    for (let idx = primaryCount; idx < fullRankedHome.length && topFill.length < remainingSlots; idx += 1) {
      const row = fullRankedHome[idx];
      const key = editionIndex.itemMeta.get(row.item)?.canonicalKey ?? canonicalizeUrl(row.item.canonical_url);
      if (!key || seen.has(key)) continue;
      seen.add(key);
      topFill.push(row);
    }
    const topEntries = primaryTop.concat(topFill);
    return {
      topEntries,
      cohortItems: [...topEntries.map(row => row.item), ...sectionExtras],
    };
  };
  const initialCohort = buildBalancedHomeCohort(rankedHome, recommendationItems, candidateExposureFatigue);
  top = initialCohort.topEntries;
  let homeItems = initialCohort.cohortItems;

  const fullInventoryFits = canCheckTogether(readableItems) &&
    (!loadProjection || readableItems.length <= MAX_REFRESH_WINDOW);
  let authorityItems = recommendationKeys && fullInventoryFits ? readableItems : homeItems;
  let checkWholeWindow = canCheckTogether(authorityItems);

  // Resolve only this window of the official publication before the private reader projection.
  const proofChecks: Array<Awaited<ReturnType<typeof prepareBoundedReadingFilter>>> = [];
  const aggregateProofStats: BoundedReadingProofStats = {
    freshCount: 0,
    staleCount: 0,
    missingCount: 0,
    failedCount: 0,
  };
  let windowProof: Awaited<ReturnType<typeof prepareBoundedReadingFilter>> | undefined;
  const proofDenied = new Set<string>();
  const runWindowProof = async (
    itemsToProve: DiscoverCatalogArticle[],
    options?: { replace?: boolean },
  ): Promise<Awaited<ReturnType<typeof prepareBoundedReadingFilter>> | null> => {
    const windowUrls = new Set(itemsToProve.map(item => item.canonical_url));
    const result = await timeFeedIO(observation, "proof", () => prepareBoundedReadingFilter(env, snapshot, {
      urls: windowUrls,
      maxWindowSize: 200,
      requestCache,
      observation,
    }));
    aggregateProofStats.freshCount += result.stats.freshCount;
    aggregateProofStats.staleCount += result.stats.staleCount;
    aggregateProofStats.missingCount += result.stats.missingCount;
    aggregateProofStats.failedCount += result.stats.failedCount;
    if (!result.ready) return null;
    if (options?.replace !== false) {
      proofChecks.length = 0;
      windowProof = result;
    }
    proofChecks.push(result);
    const missingProofUrls = new Set<string>();
    for (const item of itemsToProve) {
      if (!result.eligible(item)) {
        missingProofUrls.add(item.canonical_url);
        const key = canonicalizeUrl(item.canonical_url);
        if (key) proofDenied.add(key);
      }
    }
    if (missingProofUrls.size) {
      readableItems = readableItems.filter(item => !missingProofUrls.has(item.canonical_url));
      homeItems = homeItems.filter(item => !missingProofUrls.has(item.canonical_url));
    }
    return result;
  };
  if (useBoundedHead && checkWholeWindow) {
    if (!(await runWindowProof(authorityItems))) {
      return selectionUnavailable("window_proof_unavailable", {
        catalog_items: snapshot.items.length,
        candidate_window: authorityItems.length,
        fresh_proofs: aggregateProofStats.freshCount,
        stale_proofs: aggregateProofStats.staleCount,
        missing_proofs: aggregateProofStats.missingCount,
        failed_proofs: aggregateProofStats.failedCount,
      });
    }
  }

  let shortlist = loadProjection
    ? (scoped ? homeItems : top.map(row => row.item))
        .filter(item => item.content_kind !== "podcast_episode")
        .map(item => canonicalizeUrl(item.canonical_url)!)
    : [];
  const unresolved = new Set<string>();
  const initialAuthorityInput = windowProof ? authorityItems.filter(windowProof.eligible) : authorityItems;
  const shouldPrefetchJevLedger =
    scanToken === null &&
    preferredTopics.size > 0 &&
    homeItems.length > 0 &&
    (env.DISCOVER_JEV_PERSONALIZED_RERANK || "").trim().toLowerCase() === "true" &&
    isJevConfigured(env) &&
    Boolean(env.CONTENT_BUCKET);
  const prefetchedJevLedgerPromise = shouldPrefetchJevLedger
    ? readJevBudgetLedger(env, new Date())
    : null;
  if (prefetchedJevLedgerPromise) {
    // Prevent unhandled rejections when backend skips Edge Jev or feed returns early.
    void prefetchedJevLedgerPromise.catch(() => undefined);
  }
  // Run Django projection, servingAuthority, and optional Jev budget check in parallel to cut hot-path waterfall.
  const [initialProjection, initialAuthority] = await Promise.all([
    loadProjection
      ? timeFeedIO(observation, "projection", () => loadFeedPersonalization(loadProjection, shortlist, observation))
      : Promise.resolve(null),
    checkWholeWindow
      ? servingAuthority(env, snapshot, initialAuthorityInput, unresolved, requestCache)
      : Promise.resolve(undefined),
  ]);
  if (initialProjection instanceof Response) return initialProjection;
  let projection = initialProjection;
  let backend = projection?.backend;
  let authority: ReadingFilter | null | undefined = initialAuthority;
  const optedOut = backend?.personalization_state === "personalization_disabled";

  const hasInterleavePersonalization =
    (scanToken === null &&
      (preferredTopics.size > 0 ||
        Object.values(profile?.source_weights ?? {}).some((w) => w > 0) ||
        Object.values(profile?.topic_weights ?? {}).some((w) => w > 0))) ||
    (scanToken !== null && start === 0 && rankedHome !== rankedHomeColdStart);
  if (optedOut && (candidateExposureFatigue || hasInterleavePersonalization)) {
    const previousShortlistSet = new Set(shortlist);
    if (candidateExposureFatigue) {
      rawRankedHome = buildSectionItems("top_picks", recommendationItems, {
        nowMs: rankTime,
        preferredTopics,
        profile,
        preFiltered: true,
        applyExposureFatigue: false,
        editionIndex,
      });
      rankedHome = diversifyRankedHome(interleaveHome(rawRankedHome, new Set(), null));
    } else {
      rankedHome =
        scanToken !== null
          ? rankedHomeColdStart
          : diversifyRankedHome(interleaveHome(rawRankedHome, new Set(), null));
    }
    if (scanToken !== null && start === 0) {
      const rebuiltScan = await prepareHomeScan(
        scanToken, 0, rankedHome, snapshot, userId, preferredTopics,
        limitPerSection, userPullRefresh, wantsRefill, url.searchParams.get("preferred_lang"),
      );
      if (rebuiltScan === null) return invalidDiscoverCursor();
      scan = rebuiltScan;
    }
    initialEnd = Math.min(start + MAX_REFRESH_WINDOW, rankedHome.length);
    initialMore = initialEnd < rankedHome.length;
    scoped = !!loadProjection && (scanToken !== null || initialMore || env.DISCOVER_PUBLIC_READING === "true");
    const nextCohort = buildBalancedHomeCohort(rankedHome, recommendationItems, false);
    top = nextCohort.topEntries;
    homeItems = nextCohort.cohortItems.filter(item => {
      const key = canonicalizeUrl(item.canonical_url);
      return !key || !proofDenied.has(key);
    });
    authorityItems = recommendationKeys && fullInventoryFits ? readableItems : homeItems;
    checkWholeWindow = canCheckTogether(authorityItems);
    const nextShortlist = loadProjection
      ? (scoped ? nextCohort.cohortItems : top.map(row => row.item))
          .filter(item => item.content_kind !== "podcast_episode")
          .map(item => canonicalizeUrl(item.canonical_url)!)
      : [];
    const needsRevalidation = nextShortlist.some(urlKey => !previousShortlistSet.has(urlKey));
    if (needsRevalidation) {
      unresolved.clear();
      if (useBoundedHead && checkWholeWindow) {
        if (!(await runWindowProof(authorityItems))) {
          return selectionUnavailable("opted_out_proof_unavailable", {
            catalog_items: snapshot.items.length,
            candidate_window: authorityItems.length,
            fresh_proofs: aggregateProofStats.freshCount,
            stale_proofs: aggregateProofStats.staleCount,
          });
        }
      }
      shortlist = nextShortlist;
      const revalAuthorityInput = windowProof ? authorityItems.filter(windowProof.eligible) : authorityItems;
      const [nextProjection, nextAuthority] = await Promise.all([
        loadProjection
          ? timeFeedIO(observation, "projection", () => loadFeedPersonalization(loadProjection, shortlist, observation))
          : Promise.resolve(null),
        checkWholeWindow
          ? servingAuthority(env, snapshot, revalAuthorityInput, unresolved, requestCache)
          : Promise.resolve(undefined),
      ]);
      if (nextProjection instanceof Response) return nextProjection;
      projection = nextProjection;
      backend = projection?.backend;
      authority = nextAuthority;
    }
  }

  const excluded = hiddenKeys(profile, projection?.excluded);
  for (const deniedKey of proofDenied) excluded.add(deniedKey);
  const backendDismissals = projection?.dismissals;
  if (
    backendDismissals &&
    (backendDismissals.authors.size > 0 || backendDismissals.sources.size > 0 || backendDismissals.topics.size > 0)
  ) {
    for (const item of homeItems) {
      if (matchesBackendEntityDismissal(item, backendDismissals)) {
        const key = canonicalizeUrl(item.canonical_url);
        if (key) excluded.add(key);
      }
    }
  }

  if (authority === null) {
    return selectionUnavailable("serving_authority_unavailable", {
      catalog_items: snapshot.items.length,
      candidate_window: authorityItems.length,
      fresh_proofs: aggregateProofStats.freshCount,
      stale_proofs: aggregateProofStats.staleCount,
    });
  }
  // Check before merging public denials into excluded: an independently
  // completed or hidden story can never fill this owner's window.
  for (const unresolvedUrl of unresolved) {
    if (!recommendable({ canonical_url: unresolvedUrl }) || excluded.has(canonicalizeUrl(unresolvedUrl)!)) {
      unresolved.delete(unresolvedUrl);
    }
  }
  const authorityFilters: ReadingFilter[] = [];
  if (authority) {
    authorityFilters.push(authority);
    for (const item of homeItems) if (!authority(item)) excluded.add(canonicalizeUrl(item.canonical_url)!);
    homeItems = homeItems.filter(authority);
  }

  // Bounded backfill loop (window 96..192, strictly <= 200 URLs total):
  // If post-slice exclusions (completed/dismissed/expired proofs/authority denials)
  // shrink surviving publishers below the ADR-0299 20-publisher floor or starve sections,
  // pull one additional verified candidate window before building sections.
  let backfillAttempted = false;
  const countDistinctSurvivingPublishers = (items: DiscoverCatalogArticle[]): number => {
    const pubs = new Set<string>();
    for (const item of items) {
      const meta = editionIndex.itemMeta.get(item);
      const key = meta ? meta.canonicalKey : canonicalizeUrl(item.canonical_url);
      if (!key || excluded.has(key)) continue;
      pubs.add(meta ? meta.exposurePublisher : canonicalExposurePublisher(item.canonical_url, item.source_domain, operatingPolicy, editionIndex));
    }
    return pubs.size;
  };
  const survivingCountNow = () =>
    homeItems.filter(item => {
      const key = editionIndex.itemMeta.get(item)?.canonicalKey ?? canonicalizeUrl(item.canonical_url);
      return !!key && !excluded.has(key);
    }).length;
  const survivingInFirstWindow = survivingCountNow();
  const needsBackfill =
    scanToken === null &&
    scoped &&
    initialMore &&
    initialEnd < Math.min(rankedHome.length, 192) &&
    (Boolean(recommendationKeys)
      ? countDistinctSurvivingPublishers(homeItems) < 22 ||
        survivingInFirstWindow < Math.min(32, limitPerSection * 4)
      : (proofDenied.size > 0 || survivingInFirstWindow > 0) &&
        survivingInFirstWindow < Math.min(32, limitPerSection * 4));
  if (needsBackfill) {
    backfillAttempted = true;
    const backfillEnd = Math.min(rankedHome.length, Math.min(192, initialEnd + MAX_REFRESH_WINDOW));
    const alreadyCheckedKeys = new Set(
      authorityItems
        .map(item => editionIndex.itemMeta.get(item)?.canonicalKey ?? canonicalizeUrl(item.canonical_url))
        .filter((key): key is string => Boolean(key)),
    );
    const backfillEntries = rankedHome.slice(initialEnd, backfillEnd).filter(row => {
      const key = editionIndex.itemMeta.get(row.item)?.canonicalKey ?? canonicalizeUrl(row.item.canonical_url);
      return key !== null && !alreadyCheckedKeys.has(key);
    });
    let backfillItems = backfillEntries.map(row => row.item);
    let backfillProofResult: Awaited<ReturnType<typeof prepareBoundedReadingFilter>> | null = null;
    if (useBoundedHead && backfillItems.length > 0) {
      backfillProofResult = await runWindowProof(backfillItems, { replace: false });
      if (!backfillProofResult) {
        return selectionUnavailable("backfill_proof_unavailable", {
          catalog_items: snapshot.items.length,
          candidate_window: authorityItems.length + backfillItems.length,
          fresh_proofs: aggregateProofStats.freshCount,
          stale_proofs: aggregateProofStats.staleCount,
          backfill_attempted: true,
        });
      }
      backfillItems = backfillItems.filter(backfillProofResult.eligible);
    }
    const backfillShortlist = loadProjection
      ? backfillEntries
          .filter(row => row.item.content_kind !== "podcast_episode")
          .map(row => canonicalizeUrl(row.item.canonical_url)!)
      : [];
    const backfillUnresolved = new Set<string>();
    const [backfillProjection, backfillAuthority] = await Promise.all([
      loadProjection && backfillShortlist.length > 0
        ? timeFeedIO(observation, "projection", () =>
            loadFeedPersonalization(loadProjection, backfillShortlist, observation),
          )
        : Promise.resolve(null),
      backfillItems.length > 0
        ? servingAuthority(env, snapshot, backfillItems, backfillUnresolved, requestCache)
        : Promise.resolve((() => true) as ReadingFilter),
    ]);
    if (backfillProjection instanceof Response) return backfillProjection;
    if (backfillProjection) {
      for (const excludedUrl of backfillProjection.excluded) excluded.add(excludedUrl);
    }
    if (
      backendDismissals &&
      (backendDismissals.authors.size > 0 || backendDismissals.sources.size > 0 || backendDismissals.topics.size > 0)
    ) {
      for (const item of backfillItems) {
        if (matchesBackendEntityDismissal(item, backendDismissals)) {
          const key = canonicalizeUrl(item.canonical_url);
          if (key) excluded.add(key);
        }
      }
    }
    if (backfillAuthority === null) {
      return selectionUnavailable("backfill_authority_unavailable", {
        catalog_items: snapshot.items.length,
        candidate_window: authorityItems.length + backfillItems.length,
        fresh_proofs: aggregateProofStats.freshCount,
        stale_proofs: aggregateProofStats.staleCount,
        backfill_attempted: true,
      });
    }
    for (const u of backfillUnresolved) {
      if (recommendable({ canonical_url: u }) && !excluded.has(canonicalizeUrl(u)!)) {
        unresolved.add(u);
      }
    }
    authorityFilters.push(backfillAuthority);
    for (const item of backfillItems) {
      if (!backfillAuthority(item)) {
        const key = canonicalizeUrl(item.canonical_url);
        if (key) excluded.add(key);
      }
    }
    const survivingBackfill = backfillItems.filter(backfillAuthority);
    top = [...top, ...backfillEntries];
    homeItems = [...homeItems, ...survivingBackfill];
    authorityItems = [...authorityItems, ...backfillEntries.map(row => row.item)];
    initialEnd = backfillEnd;
    initialMore = initialEnd < rankedHome.length;
  }

  const combinedAuthority: ReadingFilter | undefined =
    authorityFilters.length === 0
      ? undefined
      : authorityFilters.length === 1
        ? authorityFilters[0]
        : (card => authorityFilters.some(fn => fn(card)));
  authority = combinedAuthority;

  const personal = !optedOut && (!loadProjection || !!backend);
  if (scan?.previous !== undefined && scan.previous !== optedOut) return invalidDiscoverCursor();

  let impression: Awaited<ReturnType<typeof impressionCodec>> | undefined;
  let seenImpressions = new Set<string>();
  if (previousImpression !== null) {
    // Narrow matched-client Home mode only. Do not mix with refill/continuations
    // or promise that the previous library's cached order is current.
    if (!impressionTrialApproved || !viewportHistory || scanToken === null || !scoped || !backend || !userId || !env.WORKER_SHARED_SECRET || wantsRefill ||
        forceCatalogSync || previousImpression.length > 6500 ||
        (previousImpression === "start" && userPullRefresh && !start)) return invalidDiscoverCursor();
    const viewerScope = await sha256Hex(JSON.stringify([
      userId, [...preferredTopics].sort(), url.searchParams.get("preferred_lang"), limitPerSection, optedOut,
    ]));
    // Separate the stable reader's verified history from where individual
    // tags were issued. Moving cohorts never authorizes unissued ACK tags.
    const issueContext = await sha256Hex(JSON.stringify([
      snapshot.generated_at, snapshot.run_completed_at, start,
      rankedHome.map(row => [row.item.canonical_url, row.item.content_kind]),
    ]));
    impression = await impressionCodec(env.WORKER_SHARED_SECRET, viewerScope, issueContext);
    const acknowledged = previousImpression === "start" ? [] : await impression.read(previousImpression);
    if (acknowledged === null) return invalidDiscoverCursor();
    const keyed = new Map<string,string>();
    await Promise.all(homeItems.map(async item => {
      const key = canonicalizeUrl(item.canonical_url);
      if (key) keyed.set(key, await impression!.tag(key));
    }));
    const candidates = [...new Set(keyed.values())];
    if (candidates.length > MAX_REFRESH_WINDOW) return selectionUnavailable();
    const bounded = new Set(candidates);
    try {
      // Permanent display history belongs to the authenticated account.
      // Topic, language, limit and personalization only bind the issued ticket.
      const historyScope = await sha256Hex("viewport-account-history-v1");
      const receipt = await viewportHistory.acknowledgeAndIntersect(historyScope, acknowledged, candidates, previousImpression === "start");
      if (receipt?.state !== "current") return selectionUnavailable();
      const projected = receipt.seen;
      if (!Array.isArray(projected) || projected.length > candidates.length ||
          projected.some(tag => typeof tag !== "string" || !bounded.has(tag)) ||
          new Set(projected).size !== projected.length) return selectionUnavailable();
      seenImpressions = new Set(projected);
    } catch {
      return selectionUnavailable();
    }
    for (const [key, tag] of keyed) if (seenImpressions.has(tag)) excluded.add(key);
  }

  const applyExposureFatigue = Boolean(
    userId && personal && !optedOut && scanToken === null && !impression
  );

  const randomEntropy = crypto.getRandomValues(new Uint32Array(1))[0] & 0x7fffffff;
  const refreshSeed = userPullRefresh && !impression ? (nowMs ^ randomEntropy) : null;
  let rankingEngine: RankingEngineName = "sql_rules_hybrid";

  // Discover V2 (2026-12-09): Google Ranking API is permanently REMOVED from Discover.
  // Optional selective personalized rerank via TypeSafe Jev runs ONLY when opted in,
  // budgeted, and user has explicit topics — using a SINGLE batched System One request for the shortlist.
  // Skip when Django `backend` already fills the `for_you` shelf, because
  // `mergeBackendPersonalizedDiscoverFeed` takes `backend` cards first (`local` receives 0 slots).
  let skipEdgeJevForBackend = false;
  if (
    personal &&
    homeItems.length > 0 &&
    preferredTopics.size > 0 &&
    backend &&
    authority &&
    scanToken === null &&
    (!useBoundedHead || proofChecks.length > 0 || !windowProof)
  ) {
    const preCheckAt = Date.now();
    const earlyCohort = new Set(homeItems.map((item) => canonicalizeUrl(item.canonical_url)));
    const earlyProofEligible: ReadingFilter = (card) =>
      legacyEligible
        ? legacyEligible(card)
        : proofChecks.length > 0
          ? proofChecks.some((check) => check.eligible(card) && check.freshAt(card, preCheckAt))
          : true;
    const earlyAllowed = projectionFilter(
      snapshot,
      (card) => {
        if (!earlyProofEligible(card) || !authority!(card) || !recommendable(card)) return false;
        if (
          backendDismissals &&
          matchesBackendEntityDismissal(card as Parameters<typeof matchesBackendEntityDismissal>[0], backendDismissals)
        ) {
          return false;
        }
        const cardUrl = card.canonical_url || card.url;
        return typeof cardUrl === "string" && earlyCohort.has(canonicalizeUrl(cardUrl));
      },
      excluded,
      baseDenials,
    );
    const earlyTopPool = top
      .filter((row) => {
        const k = editionIndex.itemMeta.get(row.item)?.canonicalKey ?? canonicalizeUrl(row.item.canonical_url);
        return !!k && !excluded.has(k) && earlyProofEligible(row.item) && authority!(row.item) && recommendable(row.item);
      });
    const earlyTopExplored =
      refreshSeed !== null
        ? earlyTopPool
            .map((entry, idx) => {
              const boost =
                idx < MAX_REFRESH_WINDOW
                  ? refreshExplorationBoost(
                      entry.item.canonical_url,
                      refreshSeed + "top_picks".length * 31,
                      entry.downrankFactor,
                    )
                  : 0;
              return { ...entry, score: Number((entry.score + boost).toFixed(4)) };
            })
            .sort((a, b) =>
              (b.score - a.score) ||
              (b.rawScore - a.rawScore) ||
              (b.publishedMs - a.publishedMs) ||
              a.item.canonical_url.localeCompare(b.item.canonical_url)
            )
        : earlyTopPool;
    const earlyRankedTop = earlyTopExplored.map((row) => ({ ...row, source_domain: row.item.source_domain }));
    let earlyTopDiversified: typeof earlyRankedTop;
    if (recommendationKeys) {
      const earlyActiveCount = VALID_DISCOVER_SECTIONS.filter((slug) => slug !== "for_you" || personal).length;
      const earlyTargetCards = Math.max(20, Math.min(48, earlyActiveCount * limitPerSection));
      const earlyPageCap = recommendationWindowCap(earlyTargetCards, operatingPolicy, editionIndex);
      const selected: typeof earlyRankedTop = [];
      const domainCounts = new Map<string, number>();
      const pageCounts = new Map<string, number>();
      const picked = new Set<string>();
      const tryPick = (row: (typeof earlyRankedTop)[number], requireFreshPagePub: boolean) => {
        if (selected.length >= limitPerSection) return;
        const itemMeta = editionIndex.itemMeta.get(row.item);
        const urlKey = itemMeta ? itemMeta.canonicalKey : canonicalizeUrl(row.item.canonical_url);
        if (!urlKey || picked.has(urlKey)) return;
        const dom = row.source_domain.toLowerCase();
        if ((domainCounts.get(dom) ?? 0) >= 1) return;
        const pubKey = itemMeta ? itemMeta.exposurePublisher : canonicalExposurePublisher(row.item.canonical_url, row.item.source_domain, operatingPolicy, editionIndex);
        const pageCount = pageCounts.get(pubKey) ?? 0;
        if (requireFreshPagePub && pageCount > 0) return;
        if (pageCount >= earlyPageCap(row.item)) return;
        domainCounts.set(dom, (domainCounts.get(dom) ?? 0) + 1);
        pageCounts.set(pubKey, pageCount + 1);
        picked.add(urlKey);
        selected.push(row);
      };
      for (const row of earlyRankedTop) {
        if (selected.length >= limitPerSection) break;
        tryPick(row, true);
      }
      for (const row of earlyRankedTop) {
        if (selected.length >= limitPerSection) break;
        tryPick(row, false);
      }
      earlyTopDiversified = selected;
    } else {
      earlyTopDiversified = applyPublisherDiversityCap(earlyRankedTop, limitPerSection, 1);
    }
    const earlyTopPicks = earlyTopDiversified.map((row) => row.item);
    skipEdgeJevForBackend = backendFillsForYouSection(backend, earlyTopPicks, earlyAllowed, limitPerSection, {
      operatingPolicy,
      recommendationKeys,
    });
  }
  let jevScoreMap: Map<string, number> | null = null;
  let jevRejectedUrls: Set<string> | null = null;
  const activeFatigueLookup =
    applyExposureFatigue && profile
      ? rankTime === nowMs && rankFatigueLookup
        ? rankFatigueLookup
        : buildExposureFatigueLookup(profile, nowMs)
      : null;
  if (!skipEdgeJevForBackend && personal && homeItems.length > 0 && preferredTopics.size > 0) {
    const rawForYouPool = buildSectionItems("for_you", homeItems, {
      nowMs,
      preferredTopics,
      profile,
      excludeUrls: excluded,
      preFiltered: true,
      applyExposureFatigue,
      editionIndex,
      fatigueLookup: activeFatigueLookup,
      positiveSourceHosts,
    });
    const rerankInputPool =
      refreshSeed !== null
        ? rawForYouPool
            .slice(0, 28)
            .map((entry) => ({
              ...entry,
              score: entry.score + refreshExplorationBoost(entry.item.canonical_url, refreshSeed, entry.downrankFactor),
            }))
            .sort((a, b) =>
              (b.score - a.score) ||
              (b.rawScore - a.rawScore) ||
              (b.publishedMs - a.publishedMs) ||
              a.item.canonical_url.localeCompare(b.item.canonical_url)
            )
            .slice(0, 12)
            .map((entry) => entry.item)
        : rawForYouPool.slice(0, 12).map((entry) => entry.item);
    let rerankCandidates = rerankInputPool;
    if (useBoundedHead && !windowProof && rerankInputPool.length > 0) {
      const rerankProof = await prepareBoundedReadingFilter(env, snapshot, {
        urls: new Set(rerankInputPool.map(item => item.canonical_url)),
        maxWindowSize: 200,
        requestCache,
        observation,
      });
      if (!rerankProof.ready) return selectionUnavailable();
      rerankCandidates = rerankInputPool.filter(rerankProof.eligible);
    }
    const rerankGuard = authority ?? await servingAuthority(env, snapshot, rerankCandidates, undefined, requestCache);
    if (!rerankGuard) return selectionUnavailable();
    const rerankRes = await timeFeedIO(observation, "rerank", () => rerankCandidatesWithJev(
      env,
      Array.from(preferredTopics),
      rerankCandidates.filter(rerankGuard),
      8,
      ctx,
      { preloadedLedgerPromise: prefetchedJevLedgerPromise }
    ));
    if (rerankRes.usedJev) {
      rankingEngine = "jev_system_one";
      jevScoreMap = rerankRes.scores ?? new Map<string, number>();
      jevRejectedUrls = rerankRes.rejectedIds ?? new Set<string>();
    }
  }

  const buildStandardSections = (
    topEntries: SectionEntries,
    poolItems: DiscoverCatalogArticle[],
    excludedSet: ReadonlySet<string>,
  ) => {
    const builtSections: DiscoverSectionPayload[] = [];
    const used = new Set<string>();
    const alternates: DiscoverCard[] = [];
    const pagePublisherCounts = new Map<string, number>();
    const activeSectionCount = VALID_DISCOVER_SECTIONS.filter(slug => slug !== "for_you" || personal).length;
    const targetPageCards = Math.max(20, Math.min(48, activeSectionCount * limitPerSection));
    const pagePublisherCap = recommendationKeys
      ? recommendationWindowCap(targetPageCards, operatingPolicy, editionIndex)
      : null;
    for (const slug of VALID_DISCOVER_SECTIONS) {
      if (slug === "for_you" && !personal) continue;
      const meta = SECTION_METADATA[slug];
      const scoredPool = slug === "top_picks"
        ? topEntries.filter(row => !excludedSet.has((editionIndex.itemMeta.get(row.item)?.canonicalKey ?? canonicalizeUrl(row.item.canonical_url))!))
        : buildSectionItems(slug, poolItems, {
            nowMs,
            preferredTopics,
            profile,
            excludeUrls: new Set(excludedSet),
            preFiltered: true,
            applyExposureFatigue,
            editionIndex,
            fatigueLookup: activeFatigueLookup,
            positiveSourceHosts,
          });
      // A sparse feed should be short, not repeat the same article across rails.
      const scoredRaw =
        slug === "top_picks"
          ? scoredPool
          : scoredPool.filter((entry) => !used.has((editionIndex.itemMeta.get(entry.item)?.canonicalKey ?? canonicalizeUrl(entry.item.canonical_url))!));
      const scoredWithExploration =
        refreshSeed !== null
          ? scoredRaw
              .map((entry, idx) => {
                // Apply gentle bounded exploration scaled by downrankFactor across the Home window
                // so pull-to-refresh surfaces fresh high-quality picks without promoting downranked items.
                const boost =
                  idx < MAX_REFRESH_WINDOW
                    ? refreshExplorationBoost(
                        entry.item.canonical_url,
                        refreshSeed + slug.length * 31,
                        entry.downrankFactor,
                      )
                    : 0;
                return { ...entry, score: Number((entry.score + boost).toFixed(4)) };
              })
              .sort((a, b) =>
                (b.score - a.score) ||
                (b.rawScore - a.rawScore) ||
                (b.publishedMs - a.publishedMs) ||
                a.item.canonical_url.localeCompare(b.item.canonical_url)
              )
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
              .sort((a, b) =>
                (b.score - a.score) ||
                (b.rawScore - a.rawScore) ||
                (b.publishedMs - a.publishedMs) ||
                a.item.canonical_url.localeCompare(b.item.canonical_url)
              )
          : scoredWithExploration;

      const domainCap = slug === "top_picks" ? 1 : PUBLISHER_DIVERSITY_CAP;
      const ranked = scored.map((row) => ({ ...row, source_domain: row.item.source_domain }));
      // One nearby-quality discovery can break a same-interest streak without
      // rescuing rejected or low-quality results from the long tail.
      if (slug === "for_you" && ranked.length > 4 && ranked.slice(0, 4).every(x => x.reasonType === "topic_match")) {
        const floor = ranked[3].score - 0.2;
        const alternative = ranked.findIndex((x, i) => i < 32 && x.reasonType !== "topic_match" && x.score >= floor);
        if (alternative > 3) ranked.splice(3, 0, ...ranked.splice(alternative, 1));
      }
      let diversified: typeof ranked;
      if (pagePublisherCap) {
        // Cross-section page-level publisher cap: prioritize unseen page publishers first
        // so the full Home slate stays wide (>= 20 distinct publishers) under ADR-0299.
        const selected: typeof ranked = [];
        const sectionDomainCounts = new Map<string, number>();
        const pickedUrls = new Set<string>();
        const trySelect = (row: (typeof ranked)[number], requireFreshPagePublisher: boolean) => {
          if (selected.length >= limitPerSection) return;
          const itemMeta = editionIndex.itemMeta.get(row.item);
          const urlKey = itemMeta ? itemMeta.canonicalKey : canonicalizeUrl(row.item.canonical_url);
          if (!urlKey || pickedUrls.has(urlKey)) return;
          const domain = row.source_domain.toLowerCase();
          const secCount = sectionDomainCounts.get(domain) ?? 0;
          if (secCount >= domainCap) return;
          const pubKey = itemMeta ? itemMeta.exposurePublisher : canonicalExposurePublisher(row.item.canonical_url, row.item.source_domain, operatingPolicy, editionIndex);
          const pageCount = pagePublisherCounts.get(pubKey) ?? 0;
          if (requireFreshPagePublisher && pageCount > 0) return;
          if (pageCount >= pagePublisherCap(row.item)) return;
          sectionDomainCounts.set(domain, secCount + 1);
          pagePublisherCounts.set(pubKey, pageCount + 1);
          pickedUrls.add(urlKey);
          selected.push(row);
        };
        for (const row of ranked) {
          if (selected.length >= limitPerSection) break;
          trySelect(row, true);
        }
        for (const row of ranked) {
          if (selected.length >= limitPerSection) break;
          trySelect(row, false);
        }
        diversified = selected;
      } else {
        diversified = applyPublisherDiversityCap(ranked, limitPerSection, domainCap);
      }

      for (const entry of diversified) {
        used.add((editionIndex.itemMeta.get(entry.item)?.canonicalKey ?? canonicalizeUrl(entry.item.canonical_url))!);
      }
      if (slug === "top_picks" && wantsRefill) {
        // A1 may already be completed locally, but not yet on the server.
        // A2 from the same publisher must survive long enough to be a replacement.
        const remaining = ranked.filter(row => !used.has(canonicalizeUrl(row.item.canonical_url)!));
        const need = new Set(diversified.map(row => row.source_domain.toLowerCase()));
        const firstReplacement = remaining.filter(row => need.delete(row.source_domain.toLowerCase()));
        const alternatives = [...new Set([...firstReplacement, ...remaining])].slice(0, Math.min(12, limitPerSection * 2));
        for (const row of alternatives) {
          alternates.push(toDiscoverCard(row.item, row.score, row.reasonType, row.reasonLabel, savedSet));
        }
      }

      builtSections.push({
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
    return { sections: builtSections, used, topAlternates: alternates };
  };

  let sections: DiscoverSectionPayload[];
  let topAlternates: DiscoverCard[];
  let scanConsumed = top.length;

  if (scanToken !== null) {
    const standard = buildStandardSections(top, homeItems, excluded);
    const hasUnplacedAvailable = top.some(row => {
      const key = canonicalizeUrl(row.item.canonical_url);
      return !!key && !excluded.has(key) && !standard.used.has(key);
    });
    if (!hasUnplacedAvailable) {
      sections = standard.sections;
      topAlternates = standard.topAlternates;
      scanConsumed = top.length;
    } else {
      const contiguous = buildContiguousHomeScanSections(top, excluded, {
        nowMs: rankTime,
        personal,
        limitPerSection,
        preferredTopics,
        profile,
        savedSet,
        recommendationKeys,
        operatingPolicy,
        editionIndex,
      });
      sections = contiguous.sections;
      scanConsumed = contiguous.consumed;
      topAlternates = [];
      if (wantsRefill) {
        const usedInContiguous = new Set(
          sections.flatMap(sec => sec.cards.map(card => canonicalizeUrl(card.canonical_url)!)),
        );
        const topSection = sections.find(sec => sec.slug === "top_picks");
        const need = new Set((topSection?.cards ?? []).map(card => card.source_domain.toLowerCase()));
        const remaining = top.slice(0, scanConsumed).filter(row => {
          const key = canonicalizeUrl(row.item.canonical_url);
          return !!key && !excluded.has(key) && !usedInContiguous.has(key);
        });
        const firstReplacement = remaining.filter(row => need.delete(row.item.source_domain.toLowerCase()));
        const alternatives = [...new Set([...firstReplacement, ...remaining])].slice(0, Math.min(12, limitPerSection * 2));
        for (const row of alternatives) {
          topAlternates.push(toDiscoverCard(row.item, row.score, row.reasonType, row.reasonLabel, savedSet));
        }
      }
    }
  } else {
    const standard = buildStandardSections(top, homeItems, excluded);
    sections = standard.sections;
    topAlternates = standard.topAlternates;
  }

  // Fast R2-only Author & Publisher Brand Registry hydration across all visible Discover cards (<100ms, non-blocking enqueue)
  // Guest ranking still spans the full inventory. Recheck only the final
  // candidates, including every reserve, reusing per-request confirmed proofs so
  // items already checked in rerankInputPool are never evaluated twice.
  let activeProof = windowProof;
  let clear: ReadingFilter | null = authority ?? null;
  if (!clear) {
    let guestExcluded = new Set(excluded);
    let attempts = 0;
    while (attempts < MAX_SPARSE_GUEST_WINDOWS) {
      attempts++;
      const visible = [...sections.flatMap(sec => sec.cards), ...topAlternates];
      let visibleProof = windowProof;
      if (useBoundedHead && !visibleProof) {
        visibleProof = await timeFeedIO(observation, "proof", () => prepareBoundedReadingFilter(env, snapshot, {
          urls: new Set(visible.map(card => card.canonical_url)),
          maxWindowSize: 200,
          requestCache,
          observation,
        }));
        if (!visibleProof.ready) return selectionUnavailable();
      }
      const visibleAfterProof = visibleProof ? visible.filter(visibleProof.eligible) : visible;
      const attemptClear = await servingAuthority(env, snapshot, visibleAfterProof, unresolved, requestCache);
      if (!attemptClear) return selectionUnavailable();
      activeProof = visibleProof;
      clear = attemptClear;
      const checkedAt = Date.now();
      const visiblePass = (card: Parameters<ReadingFilter>[0]) =>
        (!visibleProof || (visibleProof.eligible(card) && visibleProof.freshAt(card, checkedAt))) &&
        attemptClear(card);
      const blockedNow = new Set<string>();
      for (const card of visible) {
        if (!visiblePass(card)) {
          blockedNow.add(card.canonical_url);
          const key = canonicalizeUrl(card.canonical_url);
          if (key) guestExcluded.add(key);
        }
      }
      if (blockedNow.size) {
        readableItems = readableItems.filter(item => !blockedNow.has(item.canonical_url));
      }
      for (const section of sections) section.cards = section.cards.filter(visiblePass);
      for (let i = topAlternates.length - 1; i >= 0; i--) {
        if (!visiblePass(topAlternates[i])) topAlternates.splice(i, 1);
      }
      const survivingCount = sections.reduce((sum, sec) => sum + sec.cards.length, 0);
      if (survivingCount > 0 || unresolved.size > 0 || blockedNow.size === 0 || attempts >= MAX_SPARSE_GUEST_WINDOWS) {
        break;
      }
      const retry = buildStandardSections(top, homeItems, guestExcluded);
      const retryVisibleCount = retry.sections.reduce((sum, sec) => sum + sec.cards.length, 0);
      if (retryVisibleCount === 0) break;
      sections = retry.sections;
      topAlternates = retry.topAlternates;
    }
  } else {
    const checked = authorityItems;
    const checkedAt = Date.now();
    const wholeProofPass = (card: Parameters<ReadingFilter>[0]) =>
      proofChecks.length === 0
        ? true
        : proofChecks.some(check => check.eligible(card) && check.freshAt(card, checkedAt));
    const wholePass = (card: Parameters<ReadingFilter>[0]) =>
      wholeProofPass(card) && clear!(card);
    const blocked = new Set(checked.filter(c => !wholePass(c)).map(c => c.canonical_url));
    if (blocked.size) readableItems = readableItems.filter(i => !blocked.has(i.canonical_url));
    for (const section of sections) section.cards = section.cards.filter(wholePass);
    for (let i = topAlternates.length - 1; i >= 0; i--) {
      if (!wholePass(topAlternates[i])) topAlternates.splice(i, 1);
    }
  }
  if (!clear) return selectionUnavailable("authority_missing_after_guest_check");
  const finalClear = clear;
  const checkedAt = Date.now();
  const cardProofEligible: ReadingFilter = card =>
    legacyEligible
      ? legacyEligible(card)
      : proofChecks.length > 0
        ? proofChecks.some(check => check.eligible(card) && check.freshAt(card, checkedAt))
        : (!activeProof || (activeProof.eligible(card) && activeProof.freshAt(card, checkedAt)));

  observation?.authorized(readableItems.length);
  const deferredEnrichTasks: Array<() => Promise<unknown>> = [];
  const canDeferEnrich = Boolean(ctx && typeof ctx.waitUntil === "function");

  const availableTopics =
    readableItems === editionIndex.selectableInMemory
      ? editionIndex.availableTopics
      : Array.from(new Set(readableItems.flatMap((item) => item.topics))).sort();

  const personalizationState = optedOut ? "personalization_disabled"
    : personal && (preferredTopics.size > 0 || (profile && profile.recent_signals.length > 0))
      ? "personalized"
      : "cold_start_anonymous";

  // discover_feed_served is a historical, pre-merge sample. Do not
  // send per-account timing or reuse its name for terminal measurements.
  const cacheControl =
    env.DISCOVER_PUBLIC_READING === "true" || userPullRefresh || forceCatalogSync
      ? "no-store"
      : userId
        ? "private, max-age=60"
        : "public, max-age=300, stale-while-revalidate=1500";

  const edge = {
    generated_at: new Date().toISOString(),
    catalog_synced_at: snapshot.generated_at,
    personalization_state: personalizationState,
    ranking_engine: rankingEngine,
    cache_status: cacheStatus,
    source_count: env.DISCOVER_PUBLIC_READING === "true" ? new Set(readableItems.map(i => i.source_slug)).size : snapshot.synced_sources,
    item_count: readableItems.length,
    xworkmind_item_count: env.DISCOVER_PUBLIC_READING === "true" ? readableItems.filter(i => i.content_kind === "x_article").length : snapshot.xworkmind_item_count ?? 0,
    podcast_item_count: readableItems.filter(item => item.content_kind === "podcast_episode").length,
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
  };
  const scanCohortItems = scanToken !== null ? top.slice(0, scanConsumed).map(row => row.item) : homeItems;
  const cohort = scoped ? new Set(scanCohortItems.map(item => canonicalizeUrl(item.canonical_url))) : undefined;
  const allowed = projectionFilter(snapshot, card => {
    if (!cardProofEligible(card) || !finalClear(card) || !recommendable(card)) return false;
    if (backendDismissals && matchesBackendEntityDismissal(card as Parameters<typeof matchesBackendEntityDismissal>[0], backendDismissals)) {
      return false;
    }
    const cardUrl = card.canonical_url || card.url;
    return !cohort || (typeof cardUrl === "string" && cohort.has(canonicalizeUrl(cardUrl)));
  }, excluded, baseDenials);
  const payload = backend
    ? mergeBackendPersonalizedDiscoverFeed(edge, backend, allowed, limitPerSection, {
        operatingPolicy,
        recommendationKeys,
      })
    : edge;
  // Only ordinary, already authorized cards. If another rail contains a
  // replacement, reuse it by canonical identity instead of copying its body.
  if (impression) {
    for (const section of payload.sections) {
      const check = await Promise.all(section.cards.map(async card => {
        const key = canonicalizeUrl(card.canonical_url);
        return !!key && !seenImpressions.has(await impression!.tag(key));
      }));
      section.cards = section.cards.filter((_card, position) => check[position]);
    }
  }
  const preCeilingCardCount = payload.sections.reduce((sum, s) => sum + s.cards.length, 0);
  const preCeilingPublishers = new Set(
    payload.sections.flatMap(section =>
      section.cards.map(card =>
        canonicalExposurePublisher(card.canonical_url, card.source_domain, operatingPolicy, editionIndex),
      ),
    ),
  ).size;
  if (recommendationKeys) {
    const selected = new Set(finalDiscoverRecommendations(
      payload.sections.flatMap(section => section.cards),
      liveRecommendationKeys(recommendationGate),
      operatingPolicy,
    ));
    for (const section of payload.sections) {
      section.cards = section.cards.filter(card => selected.has(card));
      if ("items" in section) section.items = section.cards;
    }
  }

  let served = new Map(payload.sections.flatMap(s => s.cards)
    .map(card => [canonicalizeUrl(card.canonical_url), card.canonical_url]));

  let finalEnd = initialEnd;
  let finalMore = initialMore;
  if (scan) {
    let contiguousConsumed = 0;
    while (contiguousConsumed < top.length) {
      const key = canonicalizeUrl(top[contiguousConsumed].item.canonical_url);
      if (!key || excluded.has(key) || served.has(key)) contiguousConsumed++;
      else break;
    }
    if (contiguousConsumed === 0 && top.length > 0 && served.size === 0 && recommendationKeys) {
      // An infeasible tail under ADR-0299 (< 20 diverse cards) legitimately yields 0 cards;
      // advance past this tail so traversal finishes cleanly without looping.
      contiguousConsumed = top.length;
    } else if (contiguousConsumed < top.length) {
      const allowedPrefix = new Set(
        top.slice(0, contiguousConsumed).map(row => canonicalizeUrl(row.item.canonical_url)),
      );
      let trimmed = false;
      for (const section of payload.sections) {
        const beforeLen = section.cards.length;
        section.cards = section.cards.filter(card => allowedPrefix.has(canonicalizeUrl(card.canonical_url)));
        if ("items" in section) section.items = section.cards;
        if (section.cards.length !== beforeLen) trimmed = true;
      }
      if (trimmed && recommendationKeys) {
        const selected = new Set(finalDiscoverRecommendations(
          payload.sections.flatMap(section => section.cards),
          liveRecommendationKeys(recommendationGate),
          operatingPolicy,
        ));
        for (const section of payload.sections) {
          section.cards = section.cards.filter(card => selected.has(card));
          if ("items" in section) section.items = section.cards;
        }
      }
      if (trimmed) {
        served = new Map(payload.sections.flatMap(s => s.cards)
          .map(card => [canonicalizeUrl(card.canonical_url), card.canonical_url]));
      }
    }
    finalEnd = start + contiguousConsumed;
    finalMore = finalEnd < rankedHome.length;
  }

  // Prune empty sections so the client never renders empty ghost headers/carousels.
  payload.sections = payload.sections.filter(section => section.cards.length > 0);

  // Hydrate author avatars & publisher logos/brand colors AFTER merging Django personalized
  // cards and AFTER exposure-ceiling selection so both Edge and Django cards get full chrome.
  const finalVisibleCards = payload.sections.flatMap((sec) => sec.cards);
  if (finalVisibleCards.length > 0) {
    await timeFeedIO(observation, "registry", () => Promise.all([
      hydrateDiscoverCardsWithAuthorRegistry(finalVisibleCards, env, request.url, ctx, {
        enqueueMissing: canDeferEnrich,
        maxEnqueue: 8,
        deferredTasks: canDeferEnrich ? deferredEnrichTasks : undefined,
        requestCache,
      }),
      hydrateDiscoverCardsWithPublisherBrandRegistry(finalVisibleCards, env, request.url, ctx, {
        enqueueMissing: canDeferEnrich,
        maxEnqueue: 12,
        deferredTasks: canDeferEnrich ? deferredEnrichTasks : undefined,
        requestCache,
      }),
    ]));
  }

  const receipt = scan ? {
    state: finalMore ? "more" : "end",
    next_cursor: finalMore ? await scan.cursorAt(finalEnd, optedOut) : null,
  } : undefined;

  const refill = wantsRefill ? {
    top_pick_refill: {
      order: topAlternates.map(card => served.get(canonicalizeUrl(card.canonical_url)) ?? card.canonical_url),
      cards: topAlternates.filter(card => !served.has(canonicalizeUrl(card.canonical_url))),
    },
  } : {};
  // An old client cannot distinguish an unfinished search from a real
  // empty result. Never imply completion and never include an unchecked card.
  if (!served.size && (unresolved.size || (finalMore && !receipt))) {
    return selectionUnavailable(
      unresolved.size ? "unresolved_authority_empty_selection" : "empty_selection_with_more_candidates",
      {
        catalog_items: snapshot.items.length,
        candidate_window: top.length,
        fresh_proofs: aggregateProofStats.freshCount,
        stale_proofs: aggregateProofStats.staleCount,
        missing_proofs: aggregateProofStats.missingCount,
        failed_proofs: aggregateProofStats.failedCount,
        unique_publishers: preCeilingPublishers,
        backfill_attempted: backfillAttempted,
      },
    );
  }
  if (!served.size) {
    logDiscoverDegradation({
      route: "feed",
      stage: preCeilingCardCount > 0 ? "exposure_ceiling_empty" : "empty_feed",
      status: 200,
      outcome: "empty",
      served_count: 0,
      fresh_proofs: aggregateProofStats.freshCount,
      stale_proofs: aggregateProofStats.staleCount,
      missing_proofs: aggregateProofStats.missingCount,
      failed_proofs: aggregateProofStats.failedCount,
      unique_publishers: preCeilingPublishers,
      backfill_attempted: backfillAttempted,
      catalog_items: snapshot.items.length,
      candidate_window: top.length,
    });
  }
  let viewport: { ticket: string; tags: Record<string,string> } | null = null;
  if (impression) {
    const tags: Record<string,string> = Object.create(null);
    const issued = new Set<string>();
    for (const card of payload.sections.flatMap(section => section.cards)) {
      const key = canonicalizeUrl(card.canonical_url);
      if (!key || !card.catalog_item_id) return selectionUnavailable();
      const tag = await impression.tag(key);
      if (tags[card.catalog_item_id] && tags[card.catalog_item_id] !== tag) return selectionUnavailable();
      tags[card.catalog_item_id] = tag;
      issued.add(tag);
    }
    const ticket = await impression.write(issued);
    if (!ticket) return selectionUnavailable();
    viewport = { ticket, tags };
  }
  // A sparse page keeps its already-authorized result; an empty page may
  // offer the next checked cohort, never an unchecked or read filler.
  const signedReadGuard = !!userId && !!backend && !!loadProjection && scoped;
  const response = Response.json({ ...payload, ...refill,
    ...(signedReadGuard ? { home_read_policy: "completed-v3" } : {}),
    ...(receipt ? { home_scan: receipt } : {}),
    ...(viewport ? { home_viewport: viewport } : {}),
  }, {
    status: 200,
    headers: {
      ...(loadProjection
        ? { "Cache-Control": "private, no-store", Vary: "Authorization" }
        : { "Cache-Control": cacheControl }),
      "X-Discover-Cache": cacheStatus,
      "X-Discover-Ranking-Engine": payload.ranking_engine,
    },
  });
  if (observation) {
    if (backend) observation.merged(optedOut);
    observation.serialized(
      payload.sections.reduce((n, section) => n + section.cards.length, 0),
      refill.top_pick_refill?.cards.length ?? 0,
      !!receipt && finalMore,
    );
  }
  const servedCanonicalUrls = Array.from(served.keys()).filter((key): key is string => Boolean(key));
  if (
    applyExposureFatigue &&
    userId &&
    servedCanonicalUrls.length > 0 &&
    env.CONTENT_BUCKET &&
    typeof env.CONTENT_BUCKET.put === "function"
  ) {
    const capturedUserId = userId;
    const capturedServedUrls = servedCanonicalUrls;
    const capturedNowIso = new Date(nowMs).toISOString();
    deferredEnrichTasks.push(async () => {
      try {
        await updateUserSignalProfileWithCas(
          env.CONTENT_BUCKET!,
          capturedUserId,
          profile,
          (latest) =>
            recordServedImpressionsToProfile(
              latest,
              capturedUserId,
              capturedServedUrls,
              capturedNowIso,
            ),
          3,
        );
      } catch {
        // Non-blocking best-effort impression persistence: never break or fail the served feed.
      }
    });
  }
  if (deferredEnrichTasks.length > 0 && ctx && typeof ctx.waitUntil === "function") {
    ctx.waitUntil(
      Promise.resolve().then(() =>
        Promise.allSettled(deferredEnrichTasks.map((run) => run()))
      )
    );
  }
  return response;
}

// Diversity constrains each visible window. Save publisher overflow for later
// windows so the count and the set reachable by following cursors are identical.
function discoverWindows<T extends { item: DiscoverCatalogArticle }>(
  ranked: T[],
  limit: number,
  cap: number | ((item: DiscoverCatalogArticle) => number),
  policy?: DiscoverOperatingPolicy,
  editionIndex?: EditionIndex,
): T[][] {
  const windows: T[][] = [];
  const last = new Map<string, { index: number; count: number }>();
  let firstOpen = 0;
  for (const row of ranked) {
    const meta = editionIndex?.itemMeta.get(row.item);
    const key = typeof cap === "function"
      ? (meta ? meta.exposurePublisher : canonicalExposurePublisher(row.item.canonical_url, row.item.source_domain, policy, editionIndex))
      : row.item.source_domain.toLowerCase();
    const maxInWindow = typeof cap === "function"
      ? (meta ? Math.max(1, Math.floor((limit * meta.exposureCeiling) / 100)) : cap(row.item))
      : cap;
    const previous = last.get(key);
    const earliest = previous ? previous.index + (previous.count >= maxInWindow ? 1 : 0) : 0;
    let index = Math.max(firstOpen, earliest);
    while (windows[index]?.length === limit) index++;
    (windows[index] ??= []).push(row);
    last.set(key, { index, count: previous?.index === index ? previous.count + 1 : 1 });
    while (windows[firstOpen]?.length === limit) firstOpen++;
  }
  return windows;
}

export function isEdgeSectionCursor(value: string | null): boolean {
  return !!value && /^edge[.]1[.][0-9a-f]{24}[.][1-9][0-9]{0,14}$/.test(value);
}

export function isBackendSectionCursor(value: string | null): boolean {
  return !!value && /^pg[.]1[.][0-9a-f]{24}[.][1-9][0-9]{0,14}$/.test(value);
}

export function invalidDiscoverCursor(): Response {
  return Response.json(
    { code: "invalid_cursor", message: "This selection has changed or the cursor is invalid. Refresh to start again." },
    { status: 400, headers: { "Cache-Control": "private, no-store" } }
  );
}

type SectionEntries = ReturnType<typeof buildSectionItems>;

function privateSectionError(status = 503) {
  const denied = status === 401 || status === 403;
  return Response.json({ code: denied ? "discover_access_denied" : "section_unavailable" }, {
    status: denied ? status : 503, headers: { "Cache-Control": "private, no-store", Vary: "Authorization" },
  });
}

// The chunk boundary (<= 96 rows) is a per-request proof budget, never an eligibility
// cap. Anchor it before removing completed stories. Recheck the current window
// on each request; do not fetch a reader's history or guess the next window.
async function checkedSectionWindow(
  ranked: SectionEntries, limit: number, cursor: string, userId: string | undefined, load: LoadDiscoverProjection,
  slug: DiscoverSectionSlug, topics: Set<string>, language: string | null,
  chunkSize = MAX_REFRESH_WINDOW,
) {
  if (!userId) return privateSectionError(401);
  if (cursor !== "0" && !isEdgeSectionCursor(cursor)) return invalidDiscoverCursor();
  const absolute = cursor === "0" ? 0 : Number(cursor.slice(cursor.lastIndexOf(".") + 1));
  const offset = absolute % chunkSize;
  const start = absolute - offset;
  if (absolute && absolute >= ranked.length) return invalidDiscoverCursor();
  const scope = await sha256Hex(JSON.stringify([
    "checked-section-v2", userId, slug, limit, chunkSize, [...topics].sort(), language,
    ranked.map(row => [row.item.canonical_url, row.item.content_kind]),
  ]));
  const scanPrefix = "edge.1." + scope.slice(0, 24) + ".";
  if (absolute && !offset && !cursor.startsWith(scanPrefix)) return invalidDiscoverCursor();

  const chunk = ranked.slice(start, start + chunkSize);
  const articles = chunk.filter(row => row.item.content_kind !== "podcast_episode");
  const finished = new Set<SectionEntries[number]>();
  if (articles.length) {
    const keys = articles.map(row => readingDigest(canonicalizeUrl(row.item.canonical_url)!));
    const reply = await load(keys.join(","));
    if (!reply || reply.status !== 204) return privateSectionError(reply?.status);
    if (!confirmsPersonalSelection(reply)) return privateSectionError();
    const positions = confirmedPositions(reply.headers.get("X-ReaderPod-Discover-Completed-V3"), articles.length);
    if (!positions) return privateSectionError();
    for (const index of positions) finished.add(articles[index]);
  }
  const visible = chunk.filter(row => !finished.has(row));
  const digest = await sha256Hex(JSON.stringify([scope, start, visible.map(row => row.item.canonical_url)]));
  const prefix = "edge.1." + digest.slice(0, 24) + ".";
  if (offset && (!cursor.startsWith(prefix) || offset >= visible.length)) return invalidDiscoverCursor();
  const end = start + chunk.length;
  return {
    visible, start, offset, prefix,
    scan: end < ranked.length ? scanPrefix + end : null,
    count: ranked.length <= chunkSize ? visible.length : undefined,
  };
}

export async function handleDiscoverSectionPage(
  request: Request,
  sectionSlug: string,
  env: DiscoverEnv,
  ctx?: ExecutionContext,
  loadCompleted?: LoadDiscoverProjection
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
  const limit = Math.min(Math.max(Number.parseInt(url.searchParams.get("limit") || "20", 10) || 20, 1), 50);
  const cursorRaw = url.searchParams.get("cursor") || "0";

  const requestCache = createDiscoverRequestProofCache();
  if (env.CONTENT_BUCKET && !hasLoadedDiscoverCardChrome(env.CONTENT_BUCKET)) {
    void loadDiscoverCardChrome(env.CONTENT_BUCKET, requestCache);
  }
  let operatingPolicy: DiscoverOperatingPolicy;
  let catalog: { snapshot: DiscoverCatalogSnapshot; cacheStatus: "HIT" | "STALE" | "MISS" } | null;
  let profile: UserSignalProfile | null;
  try {
    [operatingPolicy, catalog, profile] = await Promise.all([
      loadDiscoverOperatingPolicy(env),
      loadCatalogSnapshot(env, ctx, "default", requestCache),
      loadUserSignalProfile(env, userId),
    ]);
  } catch {
    return privateSectionError();
  }
  if (!catalog) return privateSectionError();
  const { snapshot } = catalog;

  const editionIndex = getOrBuildEditionIndex(snapshot, env, operatingPolicy);
  const recommendationGate = editionIndex.recommendationGate;
  if (recommendationGate.state === "invalid") return privateSectionError();
  const recommendationKeys = liveRecommendationKeys(recommendationGate);

  const useBoundedHead = canUseBoundedReadingProof(env);
  let readableItems: DiscoverCatalogArticle[];
  if (!useBoundedHead) {
    const legacy = await prepareReadingFilter(env, snapshot);
    if (!legacy.ready) return privateSectionError();
    readableItems = editionIndex.selectableAll.filter(legacy.eligible);
  } else {
    readableItems = editionIndex.selectableInMemory;
  }
  if (recommendationKeys) {
    readableItems = readableItems.filter(item =>
      recommendationKeys.has(editionIndex.itemMeta.get(item)?.exposureKey ?? discoverExposureKey(item) ?? "")
    );
  }

  const savedSet = new Set(profile?.saved_urls || []);
  const nowMs = Date.now();
  const editionTime = Date.parse(snapshot.generated_at);
  // Stabilize ranking scores to the immutable edition timestamp so multi-page
  // traversal and same-cursor failure recovery never drift on wall-clock ticks.
  const rankTime = Number.isFinite(editionTime) ? Math.min(editionTime, nowMs) : nowMs;
  const rawScored = buildSectionItems(slug, readableItems, {
    nowMs: rankTime,
    preferredTopics,
    profile,
    preFiltered: true,
    editionIndex,
  });

  const alignToExposureCeilings = !!recommendationKeys && limit >= 20;
  const windowCap: number | ((item: DiscoverCatalogArticle) => number) = alignToExposureCeilings
    ? recommendationWindowCap(limit, operatingPolicy, editionIndex)
    : (slug === "topics" ? 4 : PUBLISHER_DIVERSITY_CAP);
  const chunkSize = alignToExposureCeilings
    ? Math.max(limit, Math.floor(MAX_REFRESH_WINDOW / limit) * limit)
    : MAX_REFRESH_WINDOW;
  const alignedWindows = alignToExposureCeilings
    ? discoverWindows(rawScored, limit, windowCap, operatingPolicy, editionIndex)
    : null;
  const scored = alignedWindows ? alignedWindows.flat() : rawScored;

  const probeR2BeforeInvalidCursor = async (fallback: Response): Promise<Response> => {
    if (fallback.status !== 400 || !useBoundedHead || env.DISCOVER_PUBLIC_READING !== "true") return fallback;
    const probeUrl = scored.find(row => row.item.content_kind !== "podcast_episode")?.item.canonical_url;
    const probe = await prepareBoundedReadingFilter(env, snapshot, {
      urls: probeUrl ? new Set([probeUrl]) : new Set(),
      maxWindowSize: MAX_REFRESH_WINDOW,
      requestCache,
    });
    return probe.ready ? fallback : privateSectionError();
  };

  const checked = loadCompleted ? await checkedSectionWindow(
    scored, limit, cursorRaw, userId, loadCompleted, slug, preferredTopics, url.searchParams.get("preferred_lang"),
    chunkSize,
  ) : undefined;
  if (checked instanceof Response) return probeR2BeforeInvalidCursor(checked);
  const visible = checked?.visible ?? scored;
  const windows =
    checked === undefined && alignedWindows !== null
      ? alignedWindows
      : discoverWindows(visible, limit, windowCap, operatingPolicy, editionIndex);
  // Opaque consistency tag, NOT an authorization token. Requalify on every request.
  let prefix = checked?.prefix;
  if (!prefix) {
    const canCacheGuestDigest =
      !profile &&
      preferredTopics.size === 0 &&
      useBoundedHead &&
      Number.isFinite(editionTime) &&
      editionTime <= nowMs &&
      slug !== "rising";
    const recMode = !recommendationKeys
      ? "none"
      : recommendationGate.state === "published" && recommendationKeys === recommendationGate.keys
        ? "pub-all"
        : `pub-${recommendationKeys.size}`;
    const digestKey = canCacheGuestDigest ? `section:${slug}:${limit}:${recMode}` : "";
    let digest = digestKey ? editionIndex.baseOrderDigests.get(digestKey) : undefined;
    if (!digest) {
      digest = await sha256Hex(JSON.stringify([slug, limit, windows.map(rows => rows.map(row => row.item.canonical_url))]));
      if (digestKey) {
        editionIndex.baseOrderDigests.set(digestKey, digest);
      }
    }
    prefix = "edge.1." + digest.slice(0, 24) + ".";
    if (cursorRaw !== "0" && (!isEdgeSectionCursor(cursorRaw) || !cursorRaw.startsWith(prefix))) {
      return probeR2BeforeInvalidCursor(invalidDiscoverCursor());
    }
  }
  const cursorValue = checked?.offset ?? (cursorRaw === "0" ? 0 : Number(cursorRaw.slice(prefix.length)));
  let position = cursorValue;
  let pageItems: (typeof scored) = [];
  for (const rows of windows) {
    if (position < rows.length) {
      pageItems = rows.slice(position);
      break;
    }
    position -= rows.length;
  }
  const next = cursorValue + pageItems.length;
  const hasMore = next < visible.length;
  const continuation = hasMore ? prefix + ((checked?.start ?? 0) + next) : checked?.scan ?? null;
  const meta = SECTION_METADATA[slug];

  // Verify bounded R2 HEAD proofs and current serving authority ONLY for this page's window.
  // Advance by the exact examined span only after every remaining row can be resolved;
  // a denial takes its place in the span while a timeout/outage fails closed for same-cursor retry.
  let pageProof: Awaited<ReturnType<typeof prepareBoundedReadingFilter>> | undefined;
  if (useBoundedHead && env.DISCOVER_PUBLIC_READING === "true") {
    pageProof = await prepareBoundedReadingFilter(env, snapshot, {
      urls: new Set(pageItems.map(row => row.item.canonical_url)),
      maxWindowSize: MAX_REFRESH_WINDOW,
      requestCache,
    });
    if (!pageProof.ready) return privateSectionError();
  }
  const proofEligibleItems = pageProof
    ? pageItems.filter(row => pageProof!.eligible(row.item))
    : pageItems;
  const clear = await wholeWindowAuthority(env, snapshot, proofEligibleItems.map(row => row.item), requestCache);
  if (!clear) return privateSectionError();
  const checkedAt = Date.now();
  const authorized = proofEligibleItems
    .filter(row => clear(row.item) && (!pageProof || pageProof.freshAt(row.item, checkedAt)))
    .map((entry) => toDiscoverCard(entry.item, entry.score, entry.reasonType, entry.reasonLabel, savedSet));
  const cards = recommendationKeys
    ? finalDiscoverRecommendations(authorized, liveRecommendationKeys(recommendationGate), operatingPolicy) : authorized;
  const deferredSectionEnrichTasks: Array<() => Promise<unknown>> = [];
  const canDeferSectionEnrich = Boolean(ctx && typeof ctx.waitUntil === "function");
  await Promise.all([
    hydrateDiscoverCardsWithAuthorRegistry(cards, env, request.url, ctx, {
      enqueueMissing: canDeferSectionEnrich,
      maxEnqueue: 6,
      deferredTasks: canDeferSectionEnrich ? deferredSectionEnrichTasks : undefined,
      requestCache,
    }),
    hydrateDiscoverCardsWithPublisherBrandRegistry(cards, env, request.url, ctx, {
      enqueueMissing: canDeferSectionEnrich,
      maxEnqueue: 8,
      deferredTasks: canDeferSectionEnrich ? deferredSectionEnrichTasks : undefined,
      requestCache,
    }),
  ]);

  const knownWholeCount = !recommendationKeys && env.DISCOVER_PUBLIC_READING !== "true"
    ? (pageItems.length === cards.length ? (checked ? checked.count : scored.length) : undefined)
    : (!cursorValue && !checked?.start && !continuation ? cards.length : undefined);

  const sectionResponse = Response.json(
    {
      section_key: slug,
      slug,
      title: meta.title,
      subtitle: meta.subtitle,
      ranking_engine: "sql_rules_hybrid" as RankingEngineName,
      total_count: knownWholeCount,
      next_cursor: continuation,
      ...(recommendationKeys ? {
        continuation_state: continuation ? "scan" : "end",
        has_more: continuation ? undefined : false,
      } : checked ? {
        continuation_state: hasMore ? "ready" : checked.scan ? "scan" : "end",
        has_more: hasMore ? true : checked.scan ? undefined : false,
      } : {}),
      cards,
    },
    {
      status: 200,
      headers: {
        "Cache-Control": checked || usesPublishedReadingCatalog(env) ? "private, no-store" : userId ? "private, max-age=60" : "public, max-age=300",
        Vary: "Authorization",
      },
    }
  );
  if (deferredSectionEnrichTasks.length > 0 && ctx && typeof ctx.waitUntil === "function") {
    ctx.waitUntil(
      Promise.resolve().then(() =>
        Promise.allSettled(deferredSectionEnrichTasks.map((run) => run()))
      )
    );
  }
  return sectionResponse;
}

export async function handleDiscoverSignals(
  request: Request,
  env: DiscoverEnv,
  _ctx?: ExecutionContext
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
    if (!isDiscoverSignal(rawSignal)) {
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
    const signal = rawSignal;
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
      await updateUserSignalProfileWithCas(
        env.CONTENT_BUCKET,
        userId,
        null,
        (existing) => applySignalToProfile(existing, userId, record),
        3,
      ).catch(() => {});
    }

    // The request authorizes first-party feedback only. There is no
    // authoritative analytics preference on this path. Do not mirror it to
    // PostHog, including under a synthetic service identity.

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

// The authoritative server may have approved older inventory not present in a
// legacy local snapshot. A known pending edition, however, cannot be revived by
// an older backend card. Actual public reading/proof authorization always runs.
function projectionFilter(
  snapshot: DiscoverCatalogSnapshot,
  eligible: ReadingFilter,
  hidden: Set<string>,
  precomputedDenials?: ReadonlySet<string>,
): ReadingFilter {
  const denied = precomputedDenials
    ? (hidden.size ? new Set([...precomputedDenials, ...hidden]) : precomputedDenials)
    : editorialDenials(snapshot.items, hidden);
  return card => {
    const raw = card.canonical_url || card.url;
    const key = typeof raw === "string" && canonicalizeUrl(raw);
    return !!key && !denied.has(key) && eligible(card);
  };
}

export const DISCOVER_POLICY = "X-ReaderPod-Discover-Policy";
export function confirmsPersonalSelection(response: Response) {
  return response.headers.get(DISCOVER_POLICY) === "completed-v3";
}

function offeredCardUrls(rows: Record<string, unknown>): Set<string> {
  const rawCards = Array.isArray(rows.cards) ? rows.cards : Array.isArray(rows.items) ? rows.items : [];
  const urls = new Set<string>();
  for (const candidate of rawCards) {
    if (!candidate || typeof candidate !== "object") continue;
    const card = candidate as { canonical_url?: unknown; url?: unknown };
    const raw = card.canonical_url || card.url;
    if (typeof raw === "string" && (!card.url || card.url === raw)) urls.add(raw);
  }
  return urls;
}

async function checkedProjectionFilter(
  env: DiscoverEnv,
  snapshot: DiscoverCatalogSnapshot,
  rows: Record<string, unknown>,
  eligible: ReadingFilter,
  requestCache?: DiscoverRequestProofCache,
) {
  const selected = normalizeBackendDiscoverSectionPayload(rows, eligible);
  const check = await wholeWindowAuthority(env, snapshot, selected.cards as DiscoverApiCardPayload[], requestCache);
  return check ? (card: DiscoverApiCardPayload) => eligible(card) && check(card) : null;
}

export async function sectionProjectionFilter(env: DiscoverEnv, rows: Record<string, unknown>, verifiedId?: string) {
  const requestCache = createDiscoverRequestProofCache();
  let operatingPolicy: DiscoverOperatingPolicy;
  let profile: UserSignalProfile | null;
  let snapshot: DiscoverCatalogSnapshot | null | undefined;
  try {
    [operatingPolicy, profile, snapshot] = await Promise.all([
      loadDiscoverOperatingPolicy(env),
      loadUserSignalProfile(env, sanitizeUserId(verifiedId)),
      usesPublishedReadingCatalog(env)
        ? publishedReading(env, requestCache)
        : env.CONTENT_BUCKET?.get(CATALOG_R2_KEY).then(row => row?.json<DiscoverCatalogSnapshot>()),
    ]);
  } catch {
    return null;
  }
  if (!snapshot?.items || !Array.isArray(snapshot.items)) return null;
  const editionIndex = getOrBuildEditionIndex(snapshot, env, operatingPolicy);
  const recommendationGate = editionIndex.recommendationGate;
  if (recommendationGate.state === "invalid") return null;
  const recommendationKeys = liveRecommendationKeys(recommendationGate);
  const offered = offeredCardUrls(rows);
  const useBoundedHead = canUseBoundedReadingProof(env);
  const proof = useBoundedHead
    ? await prepareBoundedReadingFilter(env, snapshot, {
        urls: offered,
        maxWindowSize: 200,
        requestCache,
      })
    : await prepareReadingFilter(env, snapshot);
  if (!proof.ready) return null;
  const eligible = projectionFilter(
    snapshot,
    card => {
      if (!proof.eligible(card)) return false;
      if (!recommendationKeys) return true;
      const raw = card.canonical_url || card.url;
      const key = typeof raw === "string" && editionIndex.exposureKeyByUrl.has(raw)
        ? editionIndex.exposureKeyByUrl.get(raw)
        : discoverExposureKey(card);
      return recommendationKeys.has(key ?? "");
    },
    hiddenKeys(profile),
    editionIndex.baseDenials,
  );
  const checked = await checkedProjectionFilter(env, snapshot, rows, eligible, requestCache);
  if (!checked) return null;
  const checkedAt = Date.now();
  const stillFresh = proof.freshAt;
  const filter: ReadingFilter = stillFresh ? card => checked(card) && stillFresh(card, checkedAt) : checked;
  return { filter, recommendationGate, operatingPolicy };
}

export async function handleDiscoverRelated(
  request: Request,
  env: DiscoverEnv,
  ctx?: ExecutionContext,
  options: { verifiedId?: string; backend?: Promise<Response | null> } = {}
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

  const requestCache = createDiscoverRequestProofCache();
  if (env.CONTENT_BUCKET && !hasLoadedDiscoverCardChrome(env.CONTENT_BUCKET)) {
    void loadDiscoverCardChrome(env.CONTENT_BUCKET, requestCache);
  }
  const [catalog, profile] = await Promise.all([
    loadCatalogSnapshot(env, ctx, "default", requestCache),
    loadUserSignalProfile(env, sanitizeUserId(options.verifiedId)),
  ]);
  if (!catalog) return Response.json({ code: "related_unavailable" }, {
    status: 503, headers: { "Cache-Control": "private, no-store", Vary: "Authorization" },
  });
  const { snapshot, cacheStatus } = catalog;
  const authenticated = !!request.headers.get("Authorization")?.trim();
  const bounded = authenticated && !!options.verifiedId && snapshot.automated === true &&
    usesPublishedReadingCatalog(env) && env.DISCOVER_PUBLIC_READING === "true";
  const guestBounded = !authenticated && canUseBoundedReadingProof(env);
  const [legacyProof, backend] = await Promise.all([
    bounded || guestBounded ? undefined : prepareReadingFilter(env, snapshot), options.backend,
  ]);
  const hidden = hiddenKeys(profile);
  const privateHeaders = {
    "Cache-Control": "private, no-store",
    Vary: "Authorization",
  };
  if (backend && backend.status >= 400 && backend.status < 500) {
    return Response.json({ code: "related_unavailable" }, {
      status: backend.status, headers: { ...privateHeaders, "Cache-Control": "private, no-store" },
    });
  }
  if (!bounded && !guestBounded && !legacyProof?.ready) return selectionUnavailable();
  if (backend?.status === 200 && confirmsPersonalSelection(backend)) {
    try {
      const data = await backend.json() as Record<string, unknown>;
      const offered = Array.isArray(data.cards) ? data.cards : Array.isArray(data.items) ? data.items : undefined;
      if (offered) {
        if (bounded && offered.length > 20) return selectionUnavailable();
        const keys = new Set<string>();
        if (bounded) {
          // Django's matched response may narrow the current pool, never grant membership.
          for (const candidate of offered) {
            if (!candidate || typeof candidate !== "object") continue;
            const card = candidate as { canonical_url?: unknown; url?: unknown };
            const raw = card.canonical_url || card.url;
            if (typeof raw === "string" && (!card.url || card.url === raw)) keys.add(raw);
          }
        }
        const proof = bounded
          ? await prepareReadingFilter(env, snapshot, undefined, keys, requestCache)
          : legacyProof;
        if (!proof?.ready || (bounded && !proof.freshAt) || (bounded && request.signal.aborted)) return selectionUnavailable();
        const check = await checkedProjectionFilter(
          env, snapshot, data, projectionFilter(snapshot, proof.eligible, hidden), requestCache,
        );
        if (!check || (bounded && request.signal.aborted)) return selectionUnavailable();
        const checkedAt = Date.now();
        const stillFresh = proof.freshAt;
        const rows = normalizeBackendDiscoverSectionPayload(data,
          stillFresh ? card => check(card) && stillFresh(card, checkedAt) : check);
        // Successful exhaustion, including all candidates being hidden, is final.
        return Response.json(rows, {
          headers: { ...privateHeaders, "X-Discover-Ranking-Engine": "postgres_bm25_sql_hybrid" },
        });
      }
    } catch {
      // A malformed private result cannot authorize an unchecked public fallback.
    }
  }
  if (authenticated || (!guestBounded && !legacyProof?.ready)) return selectionUnavailable();
  const relatedEditionIndex = getOrBuildEditionIndex(snapshot, env, DEFAULT_DISCOVER_OPERATING_POLICY);
  const readableItems = guestBounded
    ? relatedEditionIndex.selectableInMemory
    : relatedEditionIndex.selectableAll.filter(legacyProof!.eligible);
  const ranked = rankRelatedArticles(readableItems, {
    url: articleUrl || undefined,
    title: title || undefined,
    topics,
    limit,
    preFiltered: true,
  }, hidden, relatedEditionIndex);
  let guestProof: Awaited<ReturnType<typeof prepareBoundedReadingFilter>> | undefined;
  if (guestBounded && env.DISCOVER_PUBLIC_READING === "true") {
    guestProof = await prepareBoundedReadingFilter(env, snapshot, {
      urls: new Set(ranked.map(card => card.canonical_url)),
      maxWindowSize: 20,
      requestCache,
    });
    if (!guestProof.ready) return selectionUnavailable();
  }
  const proofEligible = guestProof ? ranked.filter(guestProof.eligible) : ranked;
  const check = await wholeWindowAuthority(env, snapshot, proofEligible, requestCache);
  if (!check) return selectionUnavailable();
  const checkedAt = Date.now();
  const relatedCards = proofEligible.filter(card => check(card) && (!guestProof || guestProof.freshAt(card, checkedAt)));
  await Promise.all([
    hydrateDiscoverCardsWithAuthorRegistry(relatedCards, env, request.url, ctx, {
      enqueueMissing: false,
      requestCache,
    }),
    hydrateDiscoverCardsWithPublisherBrandRegistry(relatedCards, env, request.url, ctx, {
      enqueueMissing: false,
      requestCache,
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
        "Cache-Control": usesPublishedReadingCatalog(env) ? "private, no-store" : request.headers.get("Authorization") ? "private, max-age=60" : "public, max-age=300",
        Vary: "Authorization",
        "X-Discover-Cache": cacheStatus,
      },
    }
  );
}

// Current directory is the same source authority used by the scheduled collector.
// Return opaque exact endpoint references; no caller-selected URLs or slugs.
export async function currentManualDiscoverSources(env: DiscoverEnv, policy?: ReadonlySet<string>) {
  const [directory, states] = await Promise.all([
    fetchDiscoverCatalogSourceDirectory(env, "current"), fetchDiscoverCatalogSourceStates(env, "current"),
  ]);
  if (!directory.length || !states.size) throw new Error("manual_directory_unavailable");
  const exactDirectoryFeeds = new Set(directory.map(row => directoryFeedKey(row.feed_url)));
  return mergeDiscoverSourceDirectories(CURATED_DISCOVER_SOURCES, directory)
    .filter(source => {
      const feed = directoryFeedKey(source.feedUrl);
      const state = states.get(feed);
      const hasCurrentAuthority = !!state && exactDirectoryFeeds.has(feed);
      return sourcePollingDisposition(source, state, hasCurrentAuthority, policy) === "active" &&
        !isBlocklistedDomain(source.feedUrl, env.EXTRACTION_DOMAIN_BLOCKLIST, env.EXTRACTION_BLOCKLIST_EXTRA);
    })
    .map(source => ({ reference: sourceStateDigest(source), source }));
}

export async function captureManualDiscoverSource(env: DiscoverEnv, reference: string, beforeOrigin?: () => Promise<void>,
  pendingIndex?: IndexCaptureContinuation, policy?: ReadonlySet<string>,
) {
  const source = (await currentManualDiscoverSources(env, policy)).find(row => row.reference === reference)?.source;
  if (!source) return { outcome: "source_changed", items: [] as DiscoverCatalogArticle[] };
  await beforeOrigin?.();
  const indexed = source.adapter === "publication_index";
  if (pendingIndex && !indexed) return { outcome: "source_changed", items: [] as DiscoverCatalogArticle[] };
  const state: SourceConditionalState | undefined = pendingIndex
    ? { sourceDigest: reference, indexContinuation: { ...pendingIndex, resume: true } } : undefined;
  const result = await fetchSingleFeed(source, new Date().toISOString(), state, undefined, undefined, true, indexed);
  const rssOnlyFacts = await rssOnlyOrigins(env.CONTENT_BUCKET, result.rssOnlyOrigins || []);
  const items = result.items.filter(item => !rssOnlyItem(item, rssOnlyFacts) && !discoverOwnerPaywallHeld(item.source_domain, policy) &&
    !discoverOwnerPaywallUrl(item.canonical_url, policy) && !isNonEssayDiscoverCandidate(item) &&
    !isBlocklistedDomain(item.canonical_url, env.EXTRACTION_DOMAIN_BLOCKLIST, env.EXTRACTION_BLOCKLIST_EXTRA))
    .map(item => ({ ...item, summary: "", cover_image_url: null, manual_feed_url: source.feedUrl }));
  const partialIndex = (result.indexEvidence?.partial ?? 0) > 0;
  const parsedIndex = (result.indexEvidence?.parsed ?? 0) > 0;
  // The fixed adapter keeps transport errors retryable in pending, but terminal
  // ineligible destinations can exhaust a prior page without emitting cards.
  const resumedIndexSettled = indexed && result.captureContinued === true &&
    !result.indexContinuation?.pending.length && !result.indexEvidence && result.failure === "no_eligible_items";
  return { outcome: partialIndex ? "partial_index"
      : result.failure === "partial_feed" || result.failure === "feed_continuation_unavailable" ? result.failure
      : result.ok || parsedIndex || resumedIndexSettled || !!result.indexContinuation?.pending.length ||
        result.settlement === "verified_empty_feed" || result.settlement === "parsed" ? "captured"
      : result.failure || "source_unavailable", items,
    verifiedEmpty: result.settlement === "verified_empty_feed",
    ...(result.indexContinuation?.pending.length ? { indexContinuation: result.indexContinuation } : {}) };
}
