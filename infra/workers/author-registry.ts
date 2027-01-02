import { authorFetch } from "./author-budget";
/**
 * Author Registry V2 — Layer 3: Persistent Author Registry, R2 Avatar Mirror/CDN,
 * Deterministic UUID v5 author_id, Jev Identity Disambiguation, Django Postgres Sync,
 * and Async `kind: "author_enrich"` Queue Producer/Consumer.
 *
 * Strict Multi-Author Isolation & Read-Through Contract:
 *   - `authors/by-id/<author_id>.json` -> canonical AuthorRegistryRecord (or alias pointer)
 *   - `authors/by-key/<domain>::<normalized_name>.json` -> AuthorRegistryRecord (STRICT composite key;
 *     multi-author writers NEVER read or write a bare-domain key!)
 *   - `authors/by-same-as/<sha256(canonical_url)>.json` -> `{ author_id }` pointer
 *   - `authors/avatars/<sha256>.<ext>` -> R2-mirrored author portrait (magic-byte + Content-Type
 *     validated, <= 2MB, served via `GET /v1/authors/avatar/:key` with 7-day immutable caching)
 *   - Freshness classification TTL: 24 hours. Age alone does not re-enrich a cached author.
 *     Request handlers admit bounded repairs only for known incomplete records.
 */

import { getContainer } from "@cloudflare/containers";
import { classifyFirecrawlContentKind, isCleanAuthorWorkItem } from "./author-firecrawl";
import {
  DJANGO_AUTHOR_SYNC_FALLBACK_INSTANCE,
  DJANGO_PRIMARY_CONTAINER_INSTANCE,
  drainContainerResponseBody,
  fetchDjangoWithCapacityFallback,
  isUpstreamTimeoutError,
  selectAuthorSyncContainerInstance,
} from "./django-container";
import {
  sanitizeAuthorDisplayName,
  sanitizeAuthorFeedSourceName,
  sanitizeVerifiedAuthorBio,
} from "./author-hygiene";
import { isExcludedAuthorWork, isRetiredSubstackArchive, sanitizeArticleUrlForPersistence, shouldStripArticleQueryParam } from "./author-url";
import { callJevSystemOne, isJevConfigured, type JevEnv } from "./jev";
import {  sha256Hex } from "./r2-cache";
import { validateSafePublicHttpUrl } from "./url-safety";

export {
  sanitizeAuthorDisplayName,
  sanitizeAuthorFeedSourceName,
  sanitizeVerifiedAuthorBio,
};

export const AUTHOR_REGISTRY_FRESH_TTL_MS = 24 * 60 * 60 * 1000; // 24 hours
export const AUTHOR_AVATAR_MAX_BYTES = 2 * 1024 * 1024; // 2 MB
export const AUTHOR_AVATAR_CACHE_CONTROL = "public, max-age=604800, immutable";
export const AUTHOR_ENRICH_DEDUP_TTL_MS = 15 * 60 * 1000; // 15 minutes
export const AUTHOR_ENRICH_MAX_ATTEMPTS = 3;
export const AUTHOR_ENRICH_LEASE_TTL_MS = 30 * 60 * 1000;

export class AuthorEnrichLeaseContentionError extends Error {
  constructor(authorId: string) {
    super(`author_enrich_lease_contention:${authorId}`);
    this.name = "AuthorEnrichLeaseContentionError";
  }
}

// IMPORT_QUEUE permits five retries. Handle short overlaps promptly, then
// allow even a crashed holder's lease to expire before the fourth delivery.
function leaseRetrySeconds(attempt: number): number {
  if (attempt <= 2) return 30 * attempt;
  return Math.ceil(AUTHOR_ENRICH_LEASE_TTL_MS / 1000);
}

export const DEFAULT_AUTHOR_PAGE_SIZE = 20;
export const MAX_AUTHOR_PAGE_SIZE = 50;
export const MAX_PERSISTED_AUTHOR_ARTICLES = 5000;
export const MAX_FETCHED_PAGE_URLS = 500;
export const MAX_NEXT_ARCHIVE_URLS = 100;

const AVATAR_FETCH_TIMEOUT_MS = 3_500;
const DJANGO_SYNC_TIMEOUT_MS = 30_000;
const ITUNES_PODCAST_SEARCH_TIMEOUT_MS = 3_500;
const USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app)";
const VALID_AVATAR_KEY_RE = /^[a-f0-9]{64}\.(?:jpg|png|webp|gif|avif)$/;
const UUID_V5_NAMESPACE_PREFIX = "readerpod:author:v2:";
const ARTICLE_ACCESS_OR_PAGINATION_QUERY_PARAMS = new Set<string>([
  "page",
  "pg",
  "seq",
  "redirectedfrom",
]);

// v6 revalidates discovery state stamped before author-archive HTML recovery required
// exact per-card author context and rejected invalid recovery evidence; v5 covered the
// live-matrix limit-10 editorial genre facets, and v4 covered selective evidence scraping.
export const AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION = 6 as const;
// v4 revalidates rows admitted before mixed weak-positive/wrong-metadata evidence stopped
// counting as deterministic acceptance or destructive rejection; v3 covered fail-closed
// structured wrong-author evidence, and v2 revalidated the fail-open v1 attribution pass.
export const AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION = 5 as const;
// v2 marks records enriched after generic SPA hydration JSON and corroborated social
// profile portrait fallbacks landed, allowing legacy null-avatar records with a profile
// URL or corroborated social evidence to self-heal once without looping on portraitless authors.
export const AUTHOR_AVATAR_ENRICHMENT_VERSION = 2 as const;

export type AuthorContentKind = "article" | "book" | "podcast" | "newsletter" | "x_article" | "video" | "discussion" | "qanda" | "excluded_non_article";
export type AuthorContentKindFilter = "all" | AuthorContentKind;
export const CANONICAL_CONTENT_KIND_ORDER: readonly AuthorContentKind[] = [
  "article",
  "book",
  "podcast",
  "newsletter",
  "x_article",
  "video",
  "discussion",
  "qanda",
];
const VALID_CONTENT_KIND_SET = new Set<string>(CANONICAL_CONTENT_KIND_ORDER);

export type AuthorEnrichmentLayer =
  | "registry_cache"
  | "rsshub"
  | "native_rss"
  | "firecrawl"
  | "rsshub_and_firecrawl"
  | "native_signals"
  | "fxtwitter"
  | "none";

export type AuthorEnrichmentStatus =
  | "completed"
  | "partial"
  | "stale_refreshing"
  | "pending"
  | "failed";

export interface RegistryAuthorArticle {
  title: string;
  url: string;
  published_at?: string | null;
  summary?: string | null;
  cover_image_url?: string | null;
  reading_time_minutes?: number | null;
  source_domain?: string | null;
  source_name?: string | null;
  content_kind?: AuthorContentKind;
  /** Provenance invariant: true only when content_kind came from structured first-party
   * archive evidence (deep-archive adapter rows). Authoritative kinds are never overridden
   * by generic title/URL inference and win merge precedence over weakly inferred kinds. */
  kind_authoritative?: boolean;
  audio_url?: string | null;
  /** First-party per-item byline names exactly as the source feed/API records them. This is
   * the strongest authorship evidence the pipeline ever holds and must never be stripped:
   * owner attribution is derived and fallible, explicit bylines are not. */
  byline_authors?: string[];
  /** Exact public feed/archive entrance that surfaced this work; internal catalog provenance. */
  evidence_url?: string | null;
  /** Identity/profile/source page that led to the evidence feed or route. */
  evidence_source_url?: string | null;
  /**
   * True only when an X/Twitter work was positively verified as a long-form X Article.
   * Legacy registry rows do not carry this marker; ordinary `/status/` posts, replies,
   * reposts, and event notices must be purged instead of being treated as bibliography.
   */
  x_article_verified?: boolean;
  /** Internal X Article entity id (`tweet.article.id`), distinct from the public seed post id. */
  x_article_id?: string;
  /** Public X seed post id used to hydrate and canonicalize the article. */
  x_source_post_id?: string;
  /** Articles-only endpoint that enumerated this X article, when applicable. */
  x_discovery_endpoint?: string;
  /** Pagination cursor used for the endpoint request that first enumerated this X article. */
  x_discovery_cursor?: string;
  /** Precision-strategy version at which this work's attribution was positively verified. */
  author_attribution_precision_version?: number;
  /** Exact visible/shallow-card author evidence preserved through normalization — attribution
   *  provenance distinguishing evidence-backed rows from unattributed rows. */
  author_name?: string | null;
  /** First-party Substack byline handle — namesake-safe platform-person key. */
  substack_byline_handle?: string | null;
  /** Immutable Substack platform user id — strongest namesake-safe person key. */
  substack_user_id?: string | null;
  /** Precision-strategy version whose evidence pass last failed to fetch this work's page. */
  author_attribution_evidence_attempted_version?: number;
}

export interface AuthorSourceFeedReference {
  layer: "rsshub" | "native_rss";
  sourceUrl: string | null;
  feedUrl: string | null;
  rsshubRoute: string | null;
  rsshubRouteSourceUrl?: string | null;
}

export interface AuthorRegistryRecord {
  schema_version: 2;
  /**
   * Content hash of the full canonical works identity set (diagnostic/reconciliation
   * auditing only). Additive discovery changes it, so clients must NEVER use it to
   * invalidate pagination state.
   */
  /** Positive-exhaustion evidence backing a "completed" enrichment status, persisted
   *  for auditability: cursor_or_official_api_exhausted | final_page_reached |
   *  deep_discovery_completed. Absent when recall is partial/window-capped. */
  exhaustion_evidence?: string;
  /** Closed-loop cross-platform employer identity evidence edges. */
  cross_platform_evidence?: Array<{
    kind: string;
    publication: string;
    publisher_domain: string;
    claim_text: string;
    claim_source: string;
    corroboration_url: string | null;
    corroborated: boolean;
    tense: string;
    verified_at: string;
  }>;
  works_snapshot_hash?: string;
  /**
   * Monotonic destructive-reconciliation revision. Bumps ONLY when a previously persisted
   * canonical work identity key (normalized kind + canonical URL + normalized title)
   * disappears from the catalog — wrong-author healing, identity merges, dedupe
   * suppression, kind/title authoritative corrections. Pure additive discovery (normal
   * deep-recall continuation adding works) never bumps it, so mid-pagination additions
   * do not force clients back to the first page. Clients discard local works/cursors and
   * rebuild only when this revision changes.
   */
  works_reconcile_revision?: number;
  author_id: string;
  domain: string;
  display_name: string;
  normalized_name: string;
  is_personal_site: boolean;
  avatar_source_url: string | null;
  avatar_r2_key: string | null;
  avatar_source: string;
  avatar_license: string | null;
  avatar_attribution: string | null;
  feed_url: string | null;
  profile_url: string | null;
  rsshub_route: string | null;
  source_feeds?: AuthorSourceFeedReference[];
  bio: string | null;
  same_as: string[];
  articles: RegistryAuthorArticle[];
  article_count: number;
  fetched_page_urls?: string[];
  next_archive_urls?: string[];
  /** This publication supplies a rolling RSS window, never a completeness proof. */
  substack_rss_only?: boolean;
  bibliography_exhausted?: boolean;
  bibliography_discovery_version?: number;
  bibliography_precision_version?: number;
  /** Portrait-strategy version stamped when hydration-JSON + corroborated social fallbacks ran. */
  avatar_enrichment_version?: number;
  /** Cost guard for bottom-scroll cross-web continuation: catalog size before the last paid attempt. */
  bibliography_continuation_article_count?: number;
  /** Cost guard for bottom-scroll cross-web continuation: last paid attempt start time. */
  bibliography_continuation_attempted_at?: string;
  bibliography_continuation_incomplete_at?: string;
  /** Whether the current X articles-only enumeration reached a successful terminal page. */
  x_articles_enumeration_complete?: boolean;
  /** User-supplied direct article input preserved as incomplete because authorship could not yet be verified. */
  unresolved_direct_article_url?: string;
  source: string;
  enrichment_layer: AuthorEnrichmentLayer;
  enrichment_status: AuthorEnrichmentStatus;
  identity_conflict: boolean;
  cached_at: string;
  updated_at: string;
}

interface AuthorIdAliasPointer {
  alias_of: string;
  updated_at: string;
}

interface SameAsIndexPointer {
  author_id: string;
  updated_at: string;
}

export interface AuthorRegistryEnv extends JevEnv {
  CONTENT_BUCKET?: R2Bucket;
  IMPORT_QUEUE?: Queue<unknown>;
  DJANGO_BACKEND?: DurableObjectNamespace<unknown>;
  READERPOD_ENVIRONMENT?: string;
  BACKEND_ORIGIN?: string;
  PUBLIC_API_ORIGIN?: string;
  WORKER_SHARED_SECRET?: string;
  INTERNAL_WORKER_SECRET?: string;
}

export function authorResolveEnvironmentForQueueTrigger<
  TEnv extends {
    FIRECRAWL_API_KEY?: string;
    CF_AIG_TOKEN?: string;
    CF_AIG_FIRECRAWL_PROVIDER?: string;
    AUTHOR_QUEUE_FIRECRAWL_ENABLED?: string;
    AI?: JevEnv["AI"];
    TYPESAFE_API_KEY?: string;
  },
>(
  env: TEnv,
  trigger?: string,
  options?: { disablePaidFallback?: boolean }
): TEnv {
  if (trigger !== "cold_start" && trigger !== "avatar_backfill" && options?.disablePaidFallback !== true) {
    // Keep Jev and the free profile sources available without spending article credits.
    return env.AUTHOR_QUEUE_FIRECRAWL_ENABLED === "false"
      ? { ...env, FIRECRAWL_API_KEY: "", CF_AIG_FIRECRAWL_PROVIDER: "" } : env;
  }
  const sanitized = { ...env, FIRECRAWL_API_KEY: "", CF_AIG_TOKEN: "", CF_AIG_FIRECRAWL_PROVIDER: "" };
  // Ordinary cold-start excludes paid scraping. Explicit free-only validation
  // and cloud avatar backfill also remove both Jev transports from this job's isolated environment.
  if (options?.disablePaidFallback === true || trigger === "avatar_backfill") {
    delete sanitized.AI;
    delete sanitized.TYPESAFE_API_KEY;
  }
  return sanitized;
}

export interface AuthorEnrichQueueMessage {
  kind: "author_enrich";
  authorId?: string;
  domain: string;
  authorName: string;
  articleUrl?: string | null;
  handle?: string | null;
  profileUrl?: string | null;
  homepageUrl?: string | null;
  feedUrl?: string | null;
  seedFeedUrls?: string[] | null;
  seedArticleUrls?: string[] | null;
  /** Internal queue-only cost constraint; cold-start retries must remain free-source validation. */
  disablePaidFallback?: boolean;
  trigger:
    | "stale_revalidate"
    | "discover_refresh"
    | "discover_feed"
    | "extract"
    | "manual_enrich"
    | "incomplete_revalidate"
    | "cold_start"
    | "avatar_backfill"
    | "deadline_continuation";
  /** Optional structured reason tag for version-gated cloud backfill sweeps (e.g. `avatar_backfill_v2`). */
  reason?: string;
  /** Optional phase tag distinguishing Discover-priority vs full-registry cloud avatar backfill messages. */
  backfillPhase?: "discover_priority" | "full_registry";
  /** Exact resumable checkpoint fingerprint for internally generated deadline-continuation messages. */
  continuationCheckpoint?: string;
  /** Chain depth for deadline continuation: bounds hot-chain cadence for permanently
   *  transport-incomplete cursors. Beyond the cap the 30-minute revalidation wave takes over. */
  continuationDepth?: number;
  forceRefresh?: boolean;
  idempotencyKey: string;
  enqueuedAt: string;
}

export interface DeterministicAuthorIdInput {
  domain: string;
  authorName?: string | null;
  isPersonalSite: boolean;
  sameAs?: string[];
  handle?: string | null;
}

export interface AuthorRegistryLookupInput {
  /** Queue checkpoints must distinguish a missing object from failed storage. */
  strictRead?: boolean;
  authorId?: string | null;
  domain?: string | null;
  authorName?: string | null;
  handle?: string | null;
  sameAs?: string[];
}

export interface AuthorRegistryLookupResult {
  hit: boolean;
  record: AuthorRegistryRecord | null;
  isFresh: boolean;
  isStale: boolean;
  matchedBy: "author_id" | "composite_key" | "same_as" | "personal_site" | "none";
  didAutoHeal?: boolean;
}

export interface AuthorRegistryHealResult {
  record: AuthorRegistryRecord;
  droppedCount: number;
  reclassifiedCount: number;
  didHeal: boolean;
}

export interface AvatarMirrorResult {
  mirrored: boolean;
  r2Key: string | null;
  avatarKey: string | null;
  contentType: string | null;
  byteLength: number;
  reason?: string;
}

export interface AuthorIdentityCandidate {
  displayName: string;
  domain: string;
  isPersonalSite?: boolean;
  bio?: string | null;
  sameAs?: string[];
  sampleTitles?: string[];
}

export interface JevAuthorDisambiguationResult {
  decision: "same_person" | "different_person" | "uncertain_keep_separate";
  identityConflict: boolean;
  confidence: number;
  method:
    | "same_as_overlap"
    | "same_domain_name"
    | "name_mismatch"
    | "strong_identity_conflict"
    | "jev_system_one"
    | "unconfigured_fail_closed"
    | "jev_uncertain_fail_closed";
}

// ============================================================================
// Normalization, Key Builders & Deterministic UUID v5 author_id
// ============================================================================

export function normalizeRegistryDomain(raw: string | null | undefined): string {
  const trimmed = (raw || "").trim().toLowerCase();
  if (!trimmed) return "";
  if (trimmed.includes("://") || trimmed.includes("/")) {
    try {
      const parsed = new URL(
        trimmed.startsWith("http://") || trimmed.startsWith("https://")
          ? trimmed
          : `https://${trimmed}`
      );
      return parsed.hostname.toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
    } catch {
      return "";
    }
  }
  return trimmed.replace(/^www\./, "").replace(/\.$/, "");
}

export function normalizeAuthorKeyName(name: string | null | undefined): string {
  return (name || "")
    .trim()
    .toLowerCase()
    .replace(/^@+/, "")
    .replace(/[^\p{L}\p{N}]+/gu, " ")
    .replace(/\s+/g, " ")
    .trim();
}

export function normalizeAuthorKeySlug(name: string | null | undefined): string {
  const norm = normalizeAuthorKeyName(name);
  if (!norm) return "";
  return norm.replace(/\s+/g, "-").slice(0, 120);
}

export function canonicalizeIdentityUrl(rawUrl: string | null | undefined): string | null {
  if (!rawUrl) return null;
  const trimmed = rawUrl.trim();
  if (!trimmed) return null;
  try {
    const parsed = new URL(
      trimmed.startsWith("http://") || trimmed.startsWith("https://")
        ? trimmed
        : `https://${trimmed}`
    );
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "").replace(/^mobile\./, "");
    // Normalize twitter.com -> x.com so identical handles unify cleanly
    const canonicalHost = host === "twitter.com" ? "x.com" : host;
    const rawPath = parsed.pathname.replace(/\/+$/, "");
    const path = canonicalHost === "x.com" ? rawPath.toLowerCase() : rawPath;
    const trackingParams = new Set(["fbclid", "gclid", "mc_cid", "mc_eid", "ref", "ref_src", "source", "spm", "lang", "locale", "hl"]);
    const semanticParams = new URLSearchParams();
    parsed.searchParams.forEach((value, key) => {
      const lower = key.toLowerCase();
      if (lower.startsWith("utm_") || trackingParams.has(lower)) return;
      semanticParams.append(key, value);
    });
    // Stable sort orders fields while preserving the order and multiplicity of repeated values.
    semanticParams.sort();
    const query = semanticParams.toString();
    return `https://${canonicalHost}${path}${query ? `?${query}` : ""}`;
  } catch {
    return null;
  }
}

function identityUrlMatchKey(rawUrl: string | null | undefined): string | null {
  const canonical = canonicalizeIdentityUrl(rawUrl);
  if (!canonical) return null;
  try {
    const parsed = new URL(canonical);
    const host = parsed.hostname.toLowerCase();
    if (host === "wikidata.org") {
      const qidMatch = /^\/wiki\/(Q[1-9]\d*)$/i.exec(parsed.pathname);
      if (qidMatch) {
        return `https://wikidata.org/wiki/${qidMatch[1].toUpperCase()}`;
      }
    }
    if (host === "bsky.app") {
      const bskyMatch = /^\/profile\/([A-Za-z0-9._:-]+)$/.exec(parsed.pathname);
      if (bskyMatch) {
        return `https://bsky.app/profile/${bskyMatch[1].toLowerCase()}`;
      }
    }
    if (host === "github.com") {
      const ghMatch = /^\/([A-Za-z0-9](?:[A-Za-z0-9-]{0,38}))$/.exec(parsed.pathname);
      if (ghMatch) {
        return `https://github.com/${ghMatch[1].toLowerCase()}`;
      }
    }
    const atMatch = /^\/(@[A-Za-z0-9_.-]+)$/.exec(parsed.pathname);
    if (atMatch && !parsed.search) {
      return `${parsed.origin}/${atMatch[1].toLowerCase()}`;
    }
    if (host.endsWith(".wikipedia.org") && parsed.pathname.startsWith("/wiki/")) {
      const rawTitle = parsed.pathname.slice("/wiki/".length);
      let title = rawTitle;
      try {
        title = decodeURIComponent(rawTitle);
      } catch {
        title = rawTitle;
      }
      const first = title.charAt(0);
      const wikiLanguage = host.split(".")[0];
      const usesDotlessI = new Set(["az", "ba", "crh", "gag", "kk", "ky", "sah", "tr", "tt", "tk", "ug"]).has(wikiLanguage);
      const foldedFirst = usesDotlessI && first === "I"
        ? "ı"
        : usesDotlessI && first === "İ"
          ? "i"
          : first.toLowerCase();
      const matchTitle = first && foldedFirst !== first ? `${foldedFirst}${title.slice(1)}` : title;
      return `${parsed.origin}/wiki/${encodeURIComponent(matchTitle)}${parsed.search}`;
    }
    return canonical;
  } catch {
    return canonical;
  }
}

const PODCAST_TITLE_SUFFIX_RE = /[-–—|]\s*podcast\s*$/i;

export function normalizeAuthorContentKind(
  raw: string | null | undefined,
  options?: { url?: string | null; title?: string | null; audioUrl?: string | null; authoritative?: boolean }
): AuthorContentKind {
  let cleaned = (raw || "").trim().toLowerCase();
  if (cleaned === "podcast_episode") cleaned = "podcast";
  if (cleaned === "x_post") cleaned = "x_article";
  if (isExcludedAuthorWork(cleaned, options?.url)) return "excluded_non_article";
  if (cleaned && cleaned !== "article" && VALID_CONTENT_KIND_SET.has(cleaned)) {
    return cleaned as AuthorContentKind;
  }
  // Structured first-party archive evidence (deep-archive adapter rows: Vox SSR archive,
  // Atlantic river, Aeon GraphQL, Substack archive API) is authoritative provenance:
  // generic URL/title heuristics must never re-classify it — a text article titled
  // "episode 15" stays an article, and inferred podcast/book can never stick over it.
  if (options?.authoritative === true && cleaned === "article") {
    return "article";
  }

  const audio = (options?.audioUrl || "").trim();
  if (audio.startsWith("http://") || audio.startsWith("https://")) {
    return "podcast";
  }

  const url = (options?.url || "").trim();
  const title = (options?.title || "").trim();
  const host = normalizeRegistryDomain(url);
  const isXPlatform =
    host === "x.com" ||
    host.endsWith(".x.com") ||
    host === "twitter.com" ||
    host.endsWith(".twitter.com");
  const isVideoPlatform =
    host === "youtube.com" || host.endsWith(".youtube.com") || host === "youtu.be";

  if (url && !isXPlatform && !isVideoPlatform) {
    const classifiedKind = classifyFirecrawlContentKind(url, title || null, null, audio || null);
    if (classifiedKind === "book") {
      return "book";
    }
    if (classifiedKind === "podcast") {
      return "podcast";
    }
  } else if (!url && title && PODCAST_TITLE_SUFFIX_RE.test(title)) {
    return "podcast";
  }

  if (cleaned === "article") {
    return "article";
  }

  if (isXPlatform) {
    return "x_article";
  }
  if (isVideoPlatform) {
    return "video";
  }
  if (host === "podcasts.apple.com" || host.endsWith(".podcasts.apple.com")) {
    return "podcast";
  }
  return "article";
}

export function parseAuthorContentKindFilter(
  raw: string | null | undefined
): AuthorContentKindFilter | null {
  const cleaned = (raw || "all").trim().toLowerCase() || "all";
  if (cleaned === "all") return "all";
  if (VALID_CONTENT_KIND_SET.has(cleaned)) {
    return cleaned as AuthorContentKind;
  }
  return null;
}

/**
 * Extracts an article's OWN domain from `articleUrl` (never forcing an author's initial domain).
 */
export function extractArticleOwnDomain(
  articleUrl: string | null | undefined,
  fallbackDomain?: string | null
): string | null {
  const fromUrl = normalizeRegistryDomain(articleUrl);
  if (fromUrl) return fromUrl;
  const fromFallback = normalizeRegistryDomain(fallbackDomain);
  return fromFallback || null;
}

/**
 * Canonicalizes an archive/pagination or article URL while preserving meaningful query params
 * (such as `page`, `cursor`, `offset`, `p`) and stripping tracking params (`utm_*`, `fbclid`, etc.).
 */
export function normalizeArchivePageUrl(rawUrl: string | null | undefined): string | null {
  if (!rawUrl) return null;
  const trimmed = rawUrl.trim();
  if (!trimmed) return null;
  // Structured continuation namespaces ride the same ledger as opaque tokens: they carry
  // adapter/domain/cursor checkpoints that HTTP normalization would destroy. They are
  // never fetchable pages, so they can never be evicted into fetchedPageUrls — the
  // continuation survives persistence exactly as written and the drain check stays honest.
  if (/^(?:deepwalk|x-articles|ledger-overflow):\/\//i.test(trimmed)) return trimmed;
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
    if (!host) return null;
    const scheme = parsed.protocol.toLowerCase();
    const isDefaultPort =
      !parsed.port ||
      (scheme === "http:" && parsed.port === "80") ||
      (scheme === "https:" && parsed.port === "443");
    const netloc = isDefaultPort ? host : `${host}:${parsed.port}`;
    const cleanPath = parsed.pathname.replace(/\/+$/, "");

    const keptParams: Array<[string, string]> = [];
    for (const [k, v] of parsed.searchParams.entries()) {
      const lowerKey = k.toLowerCase();
      if (shouldStripArticleQueryParam(lowerKey, parsed.hostname)) {
        continue;
      }
      if (!v.trim()) continue;
      keptParams.push([k, v]);
    }
    keptParams.sort((a, b) => {
      const keyCmp = a[0].toLowerCase().localeCompare(b[0].toLowerCase());
      return keyCmp !== 0 ? keyCmp : a[1].localeCompare(b[1]);
    });

    const queryStr = keptParams.length > 0 ? `?${new URLSearchParams(keptParams).toString()}` : "";
    const pathPart = cleanPath || (queryStr ? "/" : "");
    return `${scheme}//${netloc}${pathPart}${queryStr}`;
  } catch {
    return null;
  }
}

function hasPathBasedWorkIdentifier(cleanPath: string): boolean {
  const path = cleanPath.replace(/\/+$/, "");
  if (!path || path === "/") return false;
  if (/(?:^|\/)(?:article|articles|doi|papers?|stable|pii)\/[^/]+/i.test(path)) return true;
  const leaf = path.split("/").filter(Boolean).pop() || "";
  if (leaf.length < 8) return false;
  return /\d/.test(leaf) || leaf.includes("-") || leaf.includes("_");
}

export function canonicalizeArticleUrlForDedup(rawUrl: string | null | undefined): string | null {
  const normalized = normalizeArchivePageUrl(rawUrl);
  if (!normalized) return null;
  try {
    const parsed = new URL(normalized);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
    if (!host) return null;
    const netloc = parsed.port ? `${host}:${parsed.port}` : host;
    const cleanPath = parsed.pathname.replace(/\/+$/, "");
    const keptParams: Array<[string, string]> = [];
    const pathHasWorkIdentifier = hasPathBasedWorkIdentifier(cleanPath);
    for (const [k, v] of parsed.searchParams.entries()) {
      const lowerKey = k.toLowerCase();
      if (ARTICLE_ACCESS_OR_PAGINATION_QUERY_PARAMS.has(lowerKey)) {
        // `redirectedFrom` is navigation state, but page/pg/seq are only safe to erase
        // when the path already carries the work identifier (for example `/stable/<id>`
        // or a deep article slug). On query-addressed endpoints such as `/article?pg=123`,
        // those parameters are the content identifier and must remain part of the key.
        if (lowerKey === "redirectedfrom" || pathHasWorkIdentifier) continue;
      }
      keptParams.push([k, v]);
    }
    const queryStr = keptParams.length > 0 ? `?${new URLSearchParams(keptParams).toString()}` : "";
    const pathPart = cleanPath || (queryStr ? "/" : "");
    // Dedupe identity is scheme-insensitive: many bibliographic/publisher sources cite the
    // same canonical work once as `http` and once as `https`. This canonical key is never
    // written back as the user-facing URL; it only prevents duplicate works in the registry.
    return `https://${netloc}${pathPart}${queryStr}`.toLowerCase();
  } catch {
    return normalized.toLowerCase();
  }
}

function stripTrackingQueryParamsFromArticleUrl(rawUrl: string): string {
  const trimmed = rawUrl.trim();
  return sanitizeArticleUrlForPersistence(trimmed) || trimmed;
}

function titleFromUrlSlug(url: string): string {
  try {
    const path = new URL(url).pathname.replace(/\/+$/, "");
    const last = path.split("/").filter(Boolean).pop() || "";
    const stem = last.replace(/\.html?$/, "").replace(/[-_]+/g, " ").replace(/\s+/g, " ").trim();
    return stem ? stem.charAt(0).toUpperCase() + stem.slice(1) : "";
  } catch {
    return "";
  }
}

export function normalizeRegistryArticle(
  article: RegistryAuthorArticle,
  options?: { authorName?: string | null }
): RegistryAuthorArticle {
  // A URL is never a title: when upstream extraction fails, derive a readable slug-title
  // rather than persisting the raw URL string as the work's display title.
  if (typeof article.title === "string" && /^https?:\/\//i.test(article.title.trim()) && typeof article.url === "string") {
    const derived = titleFromUrlSlug(article.url);
    if (derived) article = { ...article, title: derived };
  }
  const ownDomain = extractArticleOwnDomain(article.url, article.source_domain);
  const cleanAudioUrl =
    typeof article.audio_url === "string" &&
    (article.audio_url.trim().startsWith("http://") || article.audio_url.trim().startsWith("https://"))
      ? article.audio_url.trim()
      : null;
  const cleanCoverUrl =
    typeof article.cover_image_url === "string" &&
    (article.cover_image_url.trim().startsWith("http://") ||
      article.cover_image_url.trim().startsWith("https://"))
      ? article.cover_image_url.trim()
      : null;
  const cleanReadMins =
    typeof article.reading_time_minutes === "number" &&
    Number.isFinite(article.reading_time_minutes) &&
    article.reading_time_minutes > 0
      ? Math.max(1, Math.min(240, Math.round(article.reading_time_minutes)))
      : null;
  const cleanSummary =
    typeof article.summary === "string" && article.summary.trim() ? article.summary.trim() : null;
  const rawSourceName =
    typeof article.source_name === "string" && article.source_name.trim()
      ? article.source_name.trim()
      : null;
  const authorHintForSourceName =
    options?.authorName ||
    (typeof article.author_name === "string" && article.author_name.trim() ? article.author_name.trim() : null);
  const sanitizedSourceName =
    rawSourceName && authorHintForSourceName
      ? sanitizeAuthorFeedSourceName(rawSourceName, authorHintForSourceName, ownDomain)
      : rawSourceName;
  const cleanSourceName = sanitizedSourceName || ownDomain;
  const cleanEvidenceUrl =
    typeof article.evidence_url === "string" &&
    (article.evidence_url.trim().startsWith("http://") || article.evidence_url.trim().startsWith("https://"))
      ? article.evidence_url.trim()
      : null;
  const cleanEvidenceSourceUrl =
    typeof article.evidence_source_url === "string" &&
    (article.evidence_source_url.trim().startsWith("http://") || article.evidence_source_url.trim().startsWith("https://"))
      ? article.evidence_source_url.trim()
      : null;
  const cleanXDiscoveryEndpoint =
    typeof article.x_discovery_endpoint === "string" &&
    (article.x_discovery_endpoint.trim().startsWith("http://") || article.x_discovery_endpoint.trim().startsWith("https://"))
      ? article.x_discovery_endpoint.trim()
      : null;

  return {
    title: article.title.trim(),
    url: stripTrackingQueryParamsFromArticleUrl(article.url),
    published_at: article.published_at ?? null,
    summary: cleanSummary,
    cover_image_url: cleanCoverUrl,
    reading_time_minutes: cleanReadMins,
    source_domain: ownDomain,
    source_name: cleanSourceName,
    content_kind: normalizeAuthorContentKind(article.content_kind, {
      url: article.url,
      title: article.title,
      audioUrl: cleanAudioUrl,
      authoritative: article.kind_authoritative === true,
    }),
    audio_url: cleanAudioUrl,
    ...(article.kind_authoritative === true ? { kind_authoritative: true } : {}),
    ...(Array.isArray(article.byline_authors) && article.byline_authors.length > 0
      ? { byline_authors: article.byline_authors.map((name) => String(name).trim()).filter(Boolean) }
      : {}),
    ...(typeof article.author_name === "string" && article.author_name.trim()
      ? { author_name: article.author_name.trim() }
      : {}),
    ...(cleanEvidenceUrl ? { evidence_url: cleanEvidenceUrl } : {}),
    ...(cleanEvidenceSourceUrl ? { evidence_source_url: cleanEvidenceSourceUrl } : {}),
    ...(article.x_article_verified === true ? { x_article_verified: true } : {}),
    ...(typeof article.x_article_id === "string" && /^\d{10,25}$/.test(article.x_article_id)
      ? { x_article_id: article.x_article_id }
      : {}),
    ...(typeof article.x_source_post_id === "string" && /^\d{10,25}$/.test(article.x_source_post_id)
      ? { x_source_post_id: article.x_source_post_id }
      : {}),
    ...(cleanXDiscoveryEndpoint ? { x_discovery_endpoint: cleanXDiscoveryEndpoint } : {}),
    ...(typeof article.x_discovery_cursor === "string" && article.x_discovery_cursor.trim()
      ? { x_discovery_cursor: article.x_discovery_cursor.trim() }
      : {}),
    ...(typeof article.substack_byline_handle === "string" && article.substack_byline_handle.trim()
      ? { substack_byline_handle: article.substack_byline_handle.trim().toLowerCase() }
      : {}),
    ...(typeof article.substack_user_id === "string" && article.substack_user_id.trim()
      ? { substack_user_id: article.substack_user_id.trim() }
      : typeof article.substack_user_id === "number"
        ? { substack_user_id: String(article.substack_user_id) }
        : {}),
    ...(typeof article.author_attribution_precision_version === "number"
      ? { author_attribution_precision_version: article.author_attribution_precision_version }
      : {}),
    ...(typeof article.author_attribution_evidence_attempted_version === "number"
      ? { author_attribution_evidence_attempted_version: article.author_attribution_evidence_attempted_version }
      : {}),
  };
}

function isLegacyUnverifiedXRegistryWork(article: RegistryAuthorArticle): boolean {
  try {
    const host = new URL(article.url).hostname.toLowerCase().replace(/^(?:www|mobile)\./, "");
    if (host !== "x.com" && host !== "twitter.com") return false;
  } catch {
    return false;
  }
  const kind = normalizeAuthorContentKind(article.content_kind, {
    url: article.url,
    title: article.title,
    audioUrl: article.audio_url,
  });
  if (kind !== "x_article") return false;
  if (article.x_article_verified === true && article.x_article_id) return false;
  try {
    const parsed = new URL(article.url);
    // Legacy rows that already carried positive verification remain rehydratable when
    // their URL contains the source post id. Re-enrichment resolves the internal article
    // entity id before deciding whether the row survives; malformed/share-only legacy
    // URLs and rows never positively verified have no safe free resolution path and are purged.
    const rehydratableLegacyVerified =
      article.x_article_verified === true &&
      /^\/[A-Za-z0-9_]{1,15}\/(?:status|article)\/\d{10,25}(?:\/|$)/i.test(parsed.pathname);
    return !rehydratableLegacyVerified;
  } catch {
    return true;
  }
}


function extractXHandleFromRegistryUrl(rawUrl: string): string | null {
  try {
    const parsed = new URL(rawUrl);
    const host = parsed.hostname.toLowerCase().replace(/^(?:www|mobile)\./, "");
    if (host !== "x.com" && host !== "twitter.com") return null;
    const first = parsed.pathname.split("/").filter(Boolean)[0] || "";
    const clean = first.replace(/^@/, "").trim().toLowerCase();
    return /^[a-z0-9_]{1,15}$/.test(clean) ? clean : null;
  } catch {
    return null;
  }
}

function isXWorkMismatchedToRecordIdentity(
  article: RegistryAuthorArticle,
  expectedHandle: string | null
): boolean {
  const urlHandle = extractXHandleFromRegistryUrl(article.url);
  if (!urlHandle) return false;
  const kind = normalizeAuthorContentKind(article.content_kind, {
    url: article.url,
    title: article.title,
    audioUrl: article.audio_url,
  });
  if (kind !== "x_article") return false;
  // X bibliography entries must be attributable to this exact author identity; the URL path
  // alone is never positive authorship or long-form evidence.
  return !expectedHandle || urlHandle.toLowerCase() !== expectedHandle.toLowerCase();
}

/**
 * Auto-heals a cached or incoming AuthorRegistryRecord by purging poisoned non-work items
 * (chrome/storefront/taxonomy/CV downloads/retail search pages) via `isCleanAuthorWorkItem`
 * and re-normalizing `content_kind` so previously cached `/audio/` & `– podcast` episodes
 * upgrade cleanly to `"podcast"`.
 */
export function healAuthorRegistryRecord(
  record: AuthorRegistryRecord
): AuthorRegistryHealResult {
  const rawArticles = Array.isArray(record.articles) ? record.articles : [];
  const rawDisplayName = typeof record.display_name === "string" ? record.display_name : null;
  const healedDisplayName =
    rawDisplayName !== null
      ? sanitizeAuthorDisplayName(rawDisplayName, record.domain) || rawDisplayName.trim()
      : null;
  const displayNameHealed =
    rawDisplayName !== null && healedDisplayName !== null && healedDisplayName !== rawDisplayName;
  const healedAuthorName = healedDisplayName || record.normalized_name || null;
  const healedNormalizedName =
    displayNameHealed && typeof record.normalized_name === "string" && healedDisplayName
      ? normalizeAuthorKeyName(healedDisplayName)
      : record.normalized_name;
  const normalizedNameHealed =
    typeof record.normalized_name === "string" &&
    typeof healedNormalizedName === "string" &&
    healedNormalizedName !== record.normalized_name;

  const cleanOptions = {
    authorName: healedAuthorName,
    isPersonalSite: Boolean(record.is_personal_site),
  };
  const expectedXHandle = [record.profile_url, ...(record.same_as || [])]
    .map((url) => (url ? extractXHandleFromRegistryUrl(url) : null))
    .find((handle): handle is string => Boolean(handle)) || null;

  const healedArticles: RegistryAuthorArticle[] = [];
  const healedCanonicalKeys = new Map<string, number>();
  const healedXArticleIds = new Map<string, number>();
  const healedXSourcePostIds = new Map<string, number>();
  let droppedCount = 0;
  let reclassifiedCount = 0;
  let sourceNameHealed = false;

  for (const raw of rawArticles) {
    if (
      !raw ||
      typeof raw !== "object" ||
      typeof raw.title !== "string" ||
      typeof raw.url !== "string"
    ) {
      droppedCount += 1;
      continue;
    }
    if (
      isLegacyUnverifiedXRegistryWork(raw) ||
      isXWorkMismatchedToRecordIdentity(raw, expectedXHandle) ||
      !isCleanAuthorWorkItem(raw, cleanOptions)
    ) {
      droppedCount += 1;
      continue;
    }
    const normalized = normalizeRegistryArticle(raw, { authorName: healedAuthorName });
    const rawSourceTrimmed = typeof raw.source_name === "string" ? raw.source_name.trim() : "";
    const normSourceTrimmed = typeof normalized.source_name === "string" ? normalized.source_name.trim() : "";
    if (rawSourceTrimmed && normSourceTrimmed && rawSourceTrimmed !== normSourceTrimmed) {
      sourceNameHealed = true;
    }
    const prevKind =
      typeof raw.content_kind === "string" ? raw.content_kind.trim().toLowerCase() : "";
    if (
      (prevKind && prevKind !== normalized.content_kind) ||
      (!prevKind && normalized.content_kind === "podcast")
    ) {
      reclassifiedCount += 1;
    }
    const canonicalKey = canonicalizeArticleUrlForDedup(normalized.url);
    const xSourcePostId = registryArticleXSourcePostId(normalized);
    const existingIdx =
      (canonicalKey ? healedCanonicalKeys.get(canonicalKey) : undefined) ??
      (normalized.x_article_id ? healedXArticleIds.get(normalized.x_article_id) : undefined) ??
      (xSourcePostId ? healedXSourcePostIds.get(xSourcePostId) : undefined);
    // The first occurrence owns the position. Later copies can supply missing
    // credits and evidence, and may be the first to carry an alternate ID.
    const idx = existingIdx ?? healedArticles.length;
    if (canonicalKey) healedCanonicalKeys.set(canonicalKey, idx);
    if (normalized.x_article_id) healedXArticleIds.set(normalized.x_article_id, idx);
    if (xSourcePostId) healedXSourcePostIds.set(xSourcePostId, idx);
    if (existingIdx !== undefined) {
      healedArticles[idx] = mergeRegistryArticlePair(healedArticles[idx], normalized);
      droppedCount += 1;
      continue;
    }
    healedArticles.push(normalized);
  }

  const cappedArticles = healedArticles.slice(0, MAX_PERSISTED_AUTHOR_ARTICLES);
  const rawArticleCount =
    typeof record.article_count === "number" && Number.isFinite(record.article_count)
      ? record.article_count
      : rawArticles.length;
  // `articles` is the authoritative persisted bibliography. When poisoned rows are
  // purged, the count MUST shrink with them; retaining the old inflated count would
  // keep deleted X posts visible in clients even though the rows are gone.
  const adjustedCount = cappedArticles.length;

  const rawBio = typeof record.bio === "string" ? record.bio : null;
  const healedBio =
    rawBio !== null
      ? sanitizeVerifiedAuthorBio(rawBio, cappedArticles, {
          authorName: healedAuthorName,
          domain: record.domain,
        })
      : null;
  const bioHealed = rawBio !== null && healedBio !== rawBio;

  // Old records may still contain both a Substack API cursor and guessed
  // archive pages for the same publication (including custom domains).
  const pending = Array.isArray(record.next_archive_urls) ? record.next_archive_urls : [];
  const sources = new Set<string>();
  const native = normalizeRegistryDomain(record.domain).endsWith(".substack.com");
  if (native || record.substack_rss_only) {
    sources.add(normalizeRegistryDomain(record.domain));
    if (record.feed_url && (native || normalizeRegistryDomain(record.feed_url) === normalizeRegistryDomain(record.domain))) {
      sources.add(normalizeRegistryDomain(record.feed_url));
    }
  }
  for (const entry of pending) {
    if (isRetiredSubstackArchive(entry)) sources.add(normalizeRegistryDomain(entry));
  }
  const rssOnly = native || record.substack_rss_only || sources.has(normalizeRegistryDomain(record.domain));
  const active = pending.filter(entry =>
    !/^https?:\/\//i.test(entry) || !sources.has(normalizeRegistryDomain(entry)));
  const didHeal =
    displayNameHealed ||
    normalizedNameHealed ||
    bioHealed ||
    sourceNameHealed ||
    (rssOnly && (record.substack_rss_only !== true || record.bibliography_exhausted === true || record.enrichment_status === "completed")) ||
    active.length !== pending.length ||
    droppedCount > 0 || reclassifiedCount > 0 || adjustedCount !== rawArticleCount;

  return {
    record: {
      ...record,
      ...(displayNameHealed && healedDisplayName !== null ? { display_name: healedDisplayName } : {}),
      ...(normalizedNameHealed && typeof healedNormalizedName === "string"
        ? { normalized_name: healedNormalizedName }
        : {}),
      ...(bioHealed ? { bio: healedBio } : {}),
      ...(rssOnly ? { substack_rss_only: true, bibliography_exhausted: false, exhaustion_evidence: undefined,
        ...(record.enrichment_status === "completed" ? { enrichment_status: "partial" as const } : {}) } : {}),
      ...(pending.length ? { next_archive_urls: active } : {}),
      articles: cappedArticles,
      article_count: adjustedCount,
    },
    droppedCount,
    reclassifiedCount,
    didHeal,
  };
}

export function computeAuthorArticleFacets(
  articles: ReadonlyArray<RegistryAuthorArticle>
): { contentKinds: AuthorContentKind[]; sourceDomains: string[] } {
  const kindSet = new Set<AuthorContentKind>();
  const domainSet = new Set<string>();
  const sourceDomains: string[] = [];

  for (const raw of articles) {
    const kind = normalizeAuthorContentKind(raw.content_kind, {
      url: raw.url,
      title: raw.title,
      audioUrl: raw.audio_url,
      authoritative: raw.kind_authoritative === true,
    });
    if (kind === "excluded_non_article") continue;
    kindSet.add(kind);
    const domain = extractArticleOwnDomain(raw.url, raw.source_domain);
    if (domain && !domainSet.has(domain)) {
      domainSet.add(domain);
      sourceDomains.push(domain);
    }
  }

  const contentKinds = CANONICAL_CONTENT_KIND_ORDER.filter((k) => kindSet.has(k));
  return { contentKinds, sourceDomains };
}

/**
 * Merges `fetched_page_urls` and `next_archive_urls` guaranteeing zero re-fetching:
 * any URL in `fetchedPageUrls` is strictly evicted from `nextArchiveUrls`.
 */
export function mergePaginationLedgers(input: {
  existingFetched?: ReadonlyArray<string> | null;
  incomingFetched?: ReadonlyArray<string> | null;
  existingNext?: ReadonlyArray<string> | null;
  incomingNext?: ReadonlyArray<string> | null;
}): { fetchedPageUrls: string[]; nextArchiveUrls: string[] } {
  // Evict completed checkpoints against the whole batch before bounding
  // persisted history. A full history must never hide newly consumed cursors.
  const fetchedSet = new Set<string>();
  for (const list of [input.existingFetched, input.incomingFetched]) {
    if (!Array.isArray(list)) continue;
    for (const raw of list) {
      const canon = normalizeArchivePageUrl(raw);
      if (canon) fetchedSet.add(canon);
    }
  }
  const fetchedPageUrls = [...fetchedSet].slice(-MAX_FETCHED_PAGE_URLS);

  const nextArchiveUrls: string[] = [];
  const nextSet = new Set<string>();
  let nextOverflow = false;
  for (const list of [input.existingNext, input.incomingNext]) {
    if (!Array.isArray(list)) continue;
    for (const raw of list) {
      const canon = normalizeArchivePageUrl(raw);
      if (!canon || fetchedSet.has(canon) || nextSet.has(canon) || isRetiredSubstackArchive(canon)) continue;
      if (nextArchiveUrls.length >= MAX_NEXT_ARCHIVE_URLS) {
        // Never silently drop continuation entries: a truncated tail would let the
        // drain check (next_archive_urls.length === 0) pass on an unfinished deep
        // archive. Overflow pins a permanent retryable marker instead — it is never
        // in fetchedPageUrls, so the ledger can never falsely drain and the author
        // stays retryable-incomplete until a structured checkpoint merge shrinks it.
        nextOverflow = true;
        break;
      }
      nextSet.add(canon);
      nextArchiveUrls.push(canon);
    }
    if (nextOverflow) break;
  }
  if (nextOverflow) {
    nextArchiveUrls.push("ledger-overflow://unmerged-archive-continuation");
  }

  return { fetchedPageUrls, nextArchiveUrls };
}

/**
 * Deduplicates incoming articles against existing articles by canonical URL SHA-256 hash
 * (and normalized title), preserving existing item indices for cursor pagination stability
 * and appending genuinely new works up to `maxCount`. Later duplicates can still enrich those works.
 */
function xSourcePostIdFromRegistryUrl(rawUrl: string | null | undefined): string | null {
  if (!rawUrl) return null;
  try {
    const parsed = new URL(rawUrl);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (host !== "x.com" && host !== "twitter.com") return null;
    const match = /^\/[^/]+\/(?:status|article)\/(\d{6,25})\/?$/i.exec(parsed.pathname);
    return match ? match[1] : null;
  } catch {
    return null;
  }
}

export function registryArticleXSourcePostId(article: RegistryAuthorArticle): string | null {
  return article.x_source_post_id || xSourcePostIdFromRegistryUrl(article.url);
}

export function mergeRegistryArticlePair(
  prev: RegistryAuthorArticle,
  norm: RegistryAuthorArticle
): RegistryAuthorArticle {
  const mergedAudioUrl = prev.audio_url ?? norm.audio_url;
  const hasAudioEvidence = typeof mergedAudioUrl === "string" && /^https?:\/\//.test(mergedAudioUrl);
  // Provenance-aware precedence (never kind-string-aware):
  //   1. real audio evidence is the strongest podcast signal and always wins;
  //   2. exactly one authoritative (structured first-party archive) side beats weak inference;
  //   3. authoritative article beats inference-only podcast/book with no audio evidence;
  //   4. weak/generic article never beats authoritative structured podcast.
  const prevAuthoritative = (prev as { kind_authoritative?: boolean }).kind_authoritative === true;
  const normAuthoritative = (norm as { kind_authoritative?: boolean }).kind_authoritative === true;
  let rawMergedKind: string;
  const mergedAuthoritative = prevAuthoritative || normAuthoritative;
  if (hasAudioEvidence) {
    rawMergedKind = "podcast";
  } else if (prevAuthoritative && !normAuthoritative) {
    rawMergedKind = prev.content_kind || "article";
  } else if (normAuthoritative && !prevAuthoritative) {
    rawMergedKind = norm.content_kind || "article";
  } else if (prevAuthoritative && normAuthoritative) {
    // Both sides structured: disagreement is impossible for the same canonical row in
    // practice; keep the more specific non-article kind when exactly one side has one.
    rawMergedKind =
      prev.content_kind && prev.content_kind !== "article" ? prev.content_kind
      : norm.content_kind && norm.content_kind !== "article" ? norm.content_kind
      : prev.content_kind || norm.content_kind || "article";
  } else {
    rawMergedKind =
      prev.content_kind === "article" && norm.content_kind && norm.content_kind !== "article"
        ? norm.content_kind
        : prev.content_kind || "article";
  }
  const mergedKind = normalizeAuthorContentKind(rawMergedKind, {
    url: prev.url,
    title: prev.title,
    audioUrl: mergedAudioUrl,
    authoritative: mergedAuthoritative,
  });
  const preferIncomingUrl =
    norm.x_article_verified === true &&
    /\/status\//i.test(prev.url) &&
    /\/article\//i.test(norm.url);
  // URL-shaped titles are extraction-failure placeholders, not metadata: when one side
  // carries a real adapter/extracted title, it always outranks the placeholder regardless
  // of merge order. Same-shape ties keep first-write precedence.
  const prevTitleUrlShaped = /^https?:\/\//i.test((prev.title || "").trim());
  const normTitleUrlShaped = /^https?:\/\//i.test((norm.title || "").trim());
  const mergedTitle = prevTitleUrlShaped && !normTitleUrlShaped ? norm.title : prev.title;
  // Date integrity: an epoch/missing date is hydration failure, never metadata. When one
  // side carries a real timestamp, it outranks the placeholder regardless of merge order —
  // otherwise a hydration race can persist 1970 over the correct FxTwitter created_at.
  const dateMs = (v: unknown): number => {
    if (typeof v !== "string" || !v) return 0;
    const t = Date.parse(v);
    return Number.isFinite(t) ? t : 0;
  };
  const prevDateMs = dateMs(prev.published_at);
  const normDateMs = dateMs(norm.published_at);
  // When NEITHER side carries a valid date, the epoch placeholder must not survive as
  // if it were metadata: clear it so the row is visibly hydration-incomplete and eligible
  // for date revalidation instead of presenting 1970 as truth.
  const mergedPublishedAt =
    prevDateMs >= 315532800000
      ? prev.published_at
      : normDateMs >= 315532800000
        ? norm.published_at
        : null;
  // Byline provenance precedence: first-party publishedBylines (exact author arrays) are
  // audit-critical metadata, not fill-when-null decoration. The side carrying MORE byline
  // information always wins regardless of merge order — an RSS row with no bylines must
  // never shadow the API adapter's exact publishedBylines row for the same work.
  const prevBylines = Array.isArray(prev.byline_authors) ? prev.byline_authors.filter(Boolean) : [];
  const normBylines = Array.isArray(norm.byline_authors) ? norm.byline_authors.filter(Boolean) : [];
  // Union exact byline names case-insensitively: coauthor arrays from first-party
  // publishedBylines must never be dropped, and a shallow row's empty list never
  // suppresses the rich row. Order follows first-seen provenance.
  const seenBylineKeys = new Set<string>();
  const unionBylines: string[] = [];
  for (const name of [...prevBylines, ...normBylines]) {
    const key = String(name).trim().toLowerCase().replace(/\s+/g, " ");
    if (!key || seenBylineKeys.has(key)) continue;
    seenBylineKeys.add(key);
    unionBylines.push(String(name).trim());
  }
  const mergedBylines = unionBylines.length > 0 ? unionBylines : undefined;
  return {
    ...prev,
    title: mergedTitle,
    url: preferIncomingUrl ? norm.url : prev.url,
    byline_authors: mergedBylines,
    published_at: mergedPublishedAt,
    summary: prev.summary ?? norm.summary,
    cover_image_url: prev.cover_image_url ?? norm.cover_image_url,
    reading_time_minutes: prev.reading_time_minutes ?? norm.reading_time_minutes,
    audio_url: mergedAudioUrl,
    content_kind: mergedKind,
    // Keep provenance with the data that determined the type. An inferred
    // podcast label cannot replace a verified essay's archive link.
    ...((): { evidence_url?: string | null; evidence_source_url?: string | null } => {
      const rank = (kind: string | null | undefined): number => {
        switch (kind) {
          case "newsletter": return 5;
          case "x_article": return 5;
          case "podcast": return 4;
          case "video": return 4;
          case "discussion": return 3;
          case "qanda": return 3;
          case "book": return 2;
          default: return kind === "article" ? 1 : 0;
        }
      };
      const preferIncomingEvidence = hasAudioEvidence
        ? !prev.audio_url && Boolean(norm.audio_url)
        : prevAuthoritative !== normAuthoritative
          ? normAuthoritative
          : rank(norm.content_kind) > rank(prev.content_kind);
      if (preferIncomingEvidence) {
        return {
          evidence_url: norm.evidence_url ?? prev.evidence_url,
          evidence_source_url: norm.evidence_source_url ?? prev.evidence_source_url,
        };
      }
      return {
        evidence_url: prev.evidence_url ?? norm.evidence_url,
        evidence_source_url: prev.evidence_source_url ?? norm.evidence_source_url,
      };
    })(),
    x_article_verified: prev.x_article_verified === true || norm.x_article_verified === true || undefined,
    x_article_id: prev.x_article_id ?? norm.x_article_id,
    x_source_post_id: prev.x_source_post_id ?? norm.x_source_post_id,
    x_discovery_endpoint: prev.x_discovery_endpoint ?? norm.x_discovery_endpoint,
    x_discovery_cursor: prev.x_discovery_cursor ?? norm.x_discovery_cursor,
    author_attribution_precision_version:
      Math.max(prev.author_attribution_precision_version ?? 0, norm.author_attribution_precision_version ?? 0) || undefined,
    author_attribution_evidence_attempted_version:
      Math.max(
        prev.author_attribution_evidence_attempted_version ?? 0,
        norm.author_attribution_evidence_attempted_version ?? 0
      ) || undefined,
    ...(mergedAuthoritative ? { kind_authoritative: true } : {}),
    // Exact-evidence provenance never dies in a merge: prefer whichever side carries it.
    // Dedupe order is existing-first/incoming-later, so a shallow evidence-less row merged
    // with a later structured row must inherit the structured provenance — both for
    // attribution healing and for platform-person-key derivation downstream.
    ...(() => {
      // pick returns {value} when exactly one side carries evidence, {conflict:true} when
      // both carry DISAGREEING evidence. On conflict the key MUST be explicitly undefined —
      // the spread starts from ...prev, so omitting the key would silently retain prev's
      // conflicting value. "Preserve neither" means actively erasing it for identity use.
      const pick = (a: unknown, b: unknown): { value?: string; conflict?: boolean } => {
        const av = typeof a === "string" && a.trim() ? a.trim() : null;
        const bv = typeof b === "string" && b.trim() ? b.trim() : null;
        if (av && bv && av !== bv) return { conflict: true };
        const v = av || bv;
        return v ? { value: v } : {};
      };
      const out: Record<string, unknown> = {};
      const an = pick(prev.author_name, norm.author_name);
      if (an.value) out.author_name = an.value;
      else if (an.conflict) out.author_name = undefined;
      const bh = pick(prev.substack_byline_handle, norm.substack_byline_handle);
      if (bh.value) out.substack_byline_handle = bh.value;
      else if (bh.conflict) out.substack_byline_handle = undefined;
      const uid = pick(
        prev.substack_user_id != null ? String(prev.substack_user_id) : null,
        norm.substack_user_id != null ? String(norm.substack_user_id) : null
      );
      if (uid.value) out.substack_user_id = uid.value;
      else if (uid.conflict) out.substack_user_id = undefined;
      return out;
    })(),
  };
}

export async function deduplicateAndMergeArticles(
  existing: ReadonlyArray<RegistryAuthorArticle>,
  incoming: ReadonlyArray<RegistryAuthorArticle>,
  maxCount: number = MAX_PERSISTED_AUTHOR_ARTICLES
): Promise<{ merged: RegistryAuthorArticle[]; addedCount: number }> {
  const cap = Math.max(1, Math.min(MAX_PERSISTED_AUTHOR_ARTICLES, maxCount));
  const merged: RegistryAuthorArticle[] = [];
  const indexByHash = new Map<string, number>();
  const indexByXSourcePostId = new Map<string, number>();
  const titleDomainsByKey = new Map<string, Set<string>>();

  // Verified long-form X Articles are primary author works, not ordinary social provenance.
  // Process them as a cross-collection high-priority tier so high-volume native/docs/video
  // expansion cannot crowd them out regardless of which side of the merge currently holds them.
  const mergeItems = [
    ...existing.filter((item) => item.x_article_verified === true).map((raw) => ({ raw, isIncoming: false })),
    ...incoming.filter((item) => item.x_article_verified === true).map((raw) => ({ raw, isIncoming: true })),
    ...existing.filter((item) => item.x_article_verified !== true).map((raw) => ({ raw, isIncoming: false })),
    ...incoming.filter((item) => item.x_article_verified !== true).map((raw) => ({ raw, isIncoming: true })),
  ];

  let addedCount = 0;
  for (const item of mergeItems) {
    const norm = normalizeRegistryArticle(item.raw);
    // Excluded non-article rows (section indexes, restacks, threads) are audit concepts,
    // never bibliography entries: hard-filter them here rather than letting a kind tag
    // leak them into the persisted works list where clients/counts can pick them up.
    if (norm.content_kind === "excluded_non_article") continue;
    const canonUrl = canonicalizeArticleUrlForDedup(norm.url);
    if (!canonUrl || !norm.title) continue;
    const urlHash = await sha256Hex(canonUrl);
    const xSourcePostId = registryArticleXSourcePostId(norm);
    const existingIdx = indexByHash.get(urlHash) ?? (xSourcePostId ? indexByXSourcePostId.get(xSourcePostId) : undefined);
    if (existingIdx !== undefined) {
      merged[existingIdx] = mergeRegistryArticlePair(merged[existingIdx], norm);
      continue;
    }
    // Cap new slots only. A later row can still carry a coauthor credit,
    // publication date or other evidence for a work already in the list.
    if (merged.length >= cap) continue;

    const titleKey = `${norm.content_kind}:${norm.title.toLowerCase()}`;
    const titleDomain = normalizeRegistryDomain(norm.source_domain || (() => {
      try {
        return new URL(canonUrl).hostname;
      } catch {
        return "";
      }
    })());
    const titleDomains = titleDomainsByKey.get(titleKey);
    // Same-domain reposts or multipart works can share an exact title while remaining distinct
    // canonical URLs (for example a two-part essay published a month apart). Title-only fallback
    // is therefore exclusively a cross-platform dedupe heuristic, never a same-domain drop rule.
    if (norm.x_article_verified !== true && titleDomains && !titleDomains.has(titleDomain)) continue;

    indexByHash.set(urlHash, merged.length);
    if (xSourcePostId) indexByXSourcePostId.set(xSourcePostId, merged.length);
    if (norm.x_article_verified !== true) {
      const domains = titleDomainsByKey.get(titleKey) || new Set<string>();
      domains.add(titleDomain);
      titleDomainsByKey.set(titleKey, domains);
    }
    merged.push(norm);
    if (item.isIncoming) addedCount += 1;
  }

  return { merged, addedCount };
}

export const AUTHOR_COMPOSITE_KEY_PREFIX = "authors/by-key/" as const;
export const AUTHOR_SUMMARY_KEY_PREFIX = "authors/by-summary/" as const;
const AUTHOR_SUMMARY_SCHEMA_VERSION = 1 as const;

export function authorRegistryByIdKey(authorId: string): string {
  return `authors/by-id/${authorId.trim().toLowerCase()}.json`;
}

function compositeAuthorKeyFileName(domain: string, authorName: string): string {
  const cleanDomain = normalizeRegistryDomain(domain);
  const slug = normalizeAuthorKeySlug(authorName);
  return `${cleanDomain}::${slug || "__site__"}.json`;
}

export function authorRegistryByCompositeKey(domain: string, authorName: string): string {
  return `${AUTHOR_COMPOSITE_KEY_PREFIX}${compositeAuthorKeyFileName(domain, authorName)}`;
}

export function authorRegistrySummaryByCompositeKey(domain: string, authorName: string): string {
  return `${AUTHOR_SUMMARY_KEY_PREFIX}${compositeAuthorKeyFileName(domain, authorName)}`;
}

export function authorSummaryKeyForCompositeKey(compositeKey: string): string | null {
  if (!compositeKey.startsWith(AUTHOR_COMPOSITE_KEY_PREFIX) || !compositeKey.endsWith(".json")) {
    return null;
  }
  return `${AUTHOR_SUMMARY_KEY_PREFIX}${compositeKey.slice(AUTHOR_COMPOSITE_KEY_PREFIX.length)}`;
}

export function authorRegistryPersonalSiteKey(domain: string): string {
  const cleanDomain = normalizeRegistryDomain(domain);
  return `${AUTHOR_COMPOSITE_KEY_PREFIX}${cleanDomain}::__site__.json`;
}

export function hasVerifiedXArticleEvidence(article: { x_article_verified?: boolean; x_article_id?: string }): boolean {
  return article.x_article_verified === true && typeof article.x_article_id === "string" && article.x_article_id.length > 0;
}

export function countEditorialBibliographyWorks(
  articles:
    | ReadonlyArray<{
        title: string;
        url: string;
        content_kind?: AuthorContentKind;
        audio_url?: string | null;
        x_article_verified?: boolean;
        x_article_id?: string;
        kind_authoritative?: boolean;
        published_at?: string | null;
        summary?: string | null;
      }>
    | undefined,
  stopAt = Number.POSITIVE_INFINITY,
): number {
  if (!Array.isArray(articles)) return 0;
  let count = 0;
  for (const article of articles) {
    if (!isCleanAuthorWorkItem(article, { isPersonalSite: true })) continue;
    const kind = normalizeAuthorContentKind(article.content_kind, {
      url: article.url,
      title: article.title,
      audioUrl: article.audio_url,
      authoritative: article.kind_authoritative === true,
    });
    if (kind === "article" || kind === "newsletter" || (kind === "x_article" && hasVerifiedXArticleEvidence(article))) {
      count++;
      if (count >= stopAt) break;
    }
  }
  return count;
}

function isAuthorSubstackRssOnlyRecord(record: Pick<AuthorRegistryRecord, "substack_rss_only" | "domain">): boolean {
  if (record.substack_rss_only === true) return true;
  const host = normalizeRegistryDomain(record.domain);
  return host === "substack.com" || host.endsWith(".substack.com");
}

function needsAuthorBibliographyPrecisionHeal(record: Pick<AuthorRegistryRecord, "bibliography_precision_version">): boolean {
  return (record.bibliography_precision_version ?? 0) < AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION;
}

export function hasHealableAvatarSignal(
  record: Pick<AuthorRegistryRecord, "domain" | "profile_url" | "same_as" | "cross_platform_evidence">
): boolean {
  if (typeof record.profile_url === "string" && /^https?:\/\//i.test(record.profile_url.trim())) {
    return true;
  }
  if (Array.isArray(record.same_as)) {
    for (const raw of record.same_as) {
      if (typeof raw !== "string") continue;
      const trimmed = raw.trim();
      if (!/^https?:\/\//i.test(trimmed)) continue;
      if (
        /^https?:\/\/(?:www\.)?bsky\.app\/profile\/[a-z0-9._:-]+\/?$/i.test(trimmed) ||
        /^https?:\/\/(?:www\.)?github\.com\/[a-z0-9](?:[a-z0-9-]{0,37}[a-z0-9])?\/?$/i.test(trimmed) ||
        /^https:\/\/[^/?#]+\/@[a-z0-9_.-]{1,64}\/?$/i.test(trimmed)
      ) {
        return true;
      }
    }
  }
  if (Array.isArray(record.cross_platform_evidence)) {
    const cleanRecordDomain = normalizeRegistryDomain(record.domain);
    for (const edge of record.cross_platform_evidence) {
      if (!edge || typeof edge !== "object") continue;
      if (edge.corroborated !== true || edge.kind === "social_post_link") continue;
      const src = typeof edge.claim_source === "string" ? edge.claim_source.trim() : "";
      const bskyMatch =
        src && src !== "bluesky_guessed_candidate"
          ? /^https?:\/\/(?:www\.)?bsky\.app\/profile\/([a-z0-9._:-]+)\/?$/i.exec(src)
          : null;
      if (!bskyMatch) continue;
      const handle = bskyMatch[1].toLowerCase();
      const edgeDomain = normalizeRegistryDomain(
        typeof edge.publisher_domain === "string" ? edge.publisher_domain : null
      );
      const domainMatches = Boolean(
        cleanRecordDomain &&
          edgeDomain &&
          (edgeDomain === cleanRecordDomain ||
            edgeDomain.endsWith(`.${cleanRecordDomain}`) ||
            cleanRecordDomain.endsWith(`.${edgeDomain}`))
      );
      const handleMatchesDomain = Boolean(
        cleanRecordDomain &&
          !isSharedHostingApexHost(cleanRecordDomain) &&
          (handle === cleanRecordDomain || handle.endsWith(`.${cleanRecordDomain}`))
      );
      if (domainMatches || handleMatchesDomain) {
        return true;
      }
    }
  }
  return false;
}

export function shouldRevalidateIncompleteAuthorRecord(record: AuthorRegistryRecord): boolean {
  if (isAuthorSubstackRssOnlyRecord(record)) return false;
  if (record.enrichment_status !== "partial" && record.enrichment_status !== "completed") return false;
  if (needsAuthorBibliographyPrecisionHeal(record)) return true;
  if (record.unresolved_direct_article_url) return true;
  if (Array.isArray(record.next_archive_urls) && record.next_archive_urls.length > 0) return true;
  const edges = Array.isArray((record as { cross_platform_evidence?: unknown[] }).cross_platform_evidence)
    ? ((record as { cross_platform_evidence?: unknown[] }).cross_platform_evidence as Array<Record<string, unknown>>)
    : [];
  for (const edge of edges) {
    if (!edge || typeof edge !== "object") continue;
    const cause = typeof edge.incomplete_cause === "string" ? edge.incomplete_cause : "";
    if (cause === "structurally_unsupported") continue;
    const disposition = typeof edge.disposition === "string" ? edge.disposition : "";
    if (disposition === "negative_verified" || disposition === "excluded_non_bibliographic") continue;
    if (edge.corroborated === false) return true;
    if (cause) return true;
    if (edge.recall_exhausted !== true) return true;
  }
  if (
    !record.avatar_r2_key &&
    !record.avatar_source_url &&
    (record.avatar_enrichment_version ?? 0) < AUTHOR_AVATAR_ENRICHMENT_VERSION &&
    hasHealableAvatarSignal(record)
  ) {
    return true;
  }
  if (record.bibliography_exhausted === true &&
      (record.bibliography_discovery_version ?? 0) >= AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION) return false;
  return (!record.avatar_r2_key && !record.avatar_source_url) ||
    countEditorialBibliographyWorks(record.articles, DEFAULT_AUTHOR_PAGE_SIZE) < DEFAULT_AUTHOR_PAGE_SIZE;
}

async function authorRegistrySameAsKey(canonicalUrl: string): Promise<string> {
  const hash = await sha256Hex(canonicalUrl);
  return `authors/by-same-as/${hash}.json`;
}

function formatUuidV5FromSha256Hex(hex: string): string {
  const clean = hex.slice(0, 32).padEnd(32, "0");
  const bytes = new Uint8Array(16);
  for (let i = 0; i < 16; i += 1) {
    bytes[i] = Number.parseInt(clean.slice(i * 2, i * 2 + 2), 16);
  }
  // RFC 4122 version 5 & variant 1 bits
  bytes[6] = (bytes[6] & 0x0f) | 0x50;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const outHex = Array.from(bytes)
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
  return `${outHex.slice(0, 8)}-${outHex.slice(8, 12)}-${outHex.slice(12, 16)}-${outHex.slice(16, 20)}-${outHex.slice(20, 32)}`;
}

function filterCanonicalSameAsUrls(
  sameAs: string[] | undefined,
  domain: string,
  isPersonalSite: boolean
): string[] {
  if (!Array.isArray(sameAs) || sameAs.length === 0) return [];
  const cleanDomain = normalizeRegistryDomain(domain);
  const out = new Set<string>();
  for (const raw of sameAs) {
    const canon = canonicalizeIdentityUrl(raw);
    if (!canon) continue;
    // Never treat a multi-author publisher's bare homepage as an individual writer's canonical same_as.
    // Locale/share query parameters do not turn that homepage into person-specific evidence.
    if (!isPersonalSite) {
      try {
        const parsed = new URL(canon);
        if (parsed.hostname === cleanDomain && !parsed.pathname.replace(/\/+$/, "")) {
          continue;
        }
      } catch {
        // canonicalizeIdentityUrl has already validated the URL shape.
      }
    }
    out.add(canon);
  }
  return Array.from(out).sort();
}


function decodedUrlPathSegments(url: string): string[] {
  try {
    return new URL(url).pathname.split("/").filter(Boolean).map((segment) => {
      try {
        return decodeURIComponent(segment).toLowerCase().replace(/[._+]+/g, "-").replace(/-+/g, "-");
      } catch {
        return segment.toLowerCase().replace(/[._+]+/g, "-").replace(/-+/g, "-");
      }
    });
  } catch {
    return [];
  }
}

function isExactAuthorSlugIdentityUrl(url: string, authorName?: string | null): boolean {
  const slug = normalizeAuthorKeySlug(authorName);
  if (!slug) return false;
  return decodedUrlPathSegments(url).some((segment) => segment === slug || segment === `@${slug}`);
}

function filterDeterministicIdentitySeedUrls(
  sameAs: string[] | undefined,
  domain: string,
  isPersonalSite: boolean,
  authorName?: string | null
): string[] {
  const cleanDomain = normalizeRegistryDomain(domain);
  const publisherDomains = new Set(!isPersonalSite && cleanDomain ? [cleanDomain] : []);
  return filterCanonicalSameAsUrls(sameAs, cleanDomain, isPersonalSite).filter((url) => {
    if (isStrongPersonalIdentityUrl(url, publisherDomains)) return true;
    return isExactAuthorSlugIdentityUrl(url, authorName);
  });
}


// Multi-tenant UGC/social/hosting apex domains whose bare roots belong to platforms,
// never to an individual human writer (platform boundaries, not editorial publisher lists).
const SHARED_HOSTING_APEX_HOSTS = new Set<string>([
  "beehiiv.com",
  "blogspot.com",
  "bsky.app",
  "facebook.com",
  "ghost.io",
  "github.com",
  "github.io",
  "instagram.com",
  "linkedin.com",
  "medium.com",
  "mirror.xyz",
  "mp.weixin.qq.com",
  "notion.site",
  "open.spotify.com",
  "paragraph.xyz",
  "podcasts.apple.com",
  "reddit.com",
  "substack.com",
  "threads.net",
  "tiktok.com",
  "twitter.com",
  "wikidata.org",
  "wikipedia.org",
  "wordpress.com",
  "x.com",
  "youtu.be",
  "youtube.com",
  "zhihu.com",
]);

const RESERVED_X_HANDLES = new Set<string>([
  "explore",
  "hashtag",
  "home",
  "i",
  "intent",
  "login",
  "messages",
  "notifications",
  "privacy",
  "search",
  "settings",
  "share",
  "signup",
  "tos",
  "widgets",
]);

const RESERVED_GITHUB_PATHS = new Set<string>([
  "about",
  "account",
  "apps",
  "collections",
  "contact",
  "customer-stories",
  "enterprise",
  "events",
  "explore",
  "features",
  "issues",
  "login",
  "marketplace",
  "new",
  "notifications",
  "orgs",
  "organizations",
  "pricing",
  "pulls",
  "search",
  "security",
  "settings",
  "signup",
  "site",
  "sponsors",
  "team",
  "topics",
  "trending",
]);

export function isSharedHostingApexHost(domain: string | null | undefined): boolean {
  const host = normalizeRegistryDomain(domain);
  if (!host) return false;
  return SHARED_HOSTING_APEX_HOSTS.has(host) || host.endsWith(".wikipedia.org");
}

function identitySeedPriority(matchKey: string): number {
  try {
    const parsed = new URL(matchKey);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    const path = parsed.pathname.replace(/\/+$/, "");
    if (wikidataIdFromCanonicalIdentityUrl(matchKey)) return 0;
    if (wikipediaArticleTitleFromUrl(matchKey)) return 1;
    if (
      xHandleFromCanonicalIdentityUrl(matchKey) ||
      substackUserIdFromCanonicalIdentityUrl(matchKey) ||
      bskyHandleFromCanonicalIdentityUrl(matchKey) ||
      githubUserFromCanonicalIdentityUrl(matchKey) ||
      linkedinPersonSlugFromCanonicalIdentityUrl(matchKey) ||
      atHandleProfileFromCanonicalIdentityUrl(matchKey)
    ) {
      return 2;
    }
    if ((!path || path === "/") && !isSharedHostingApexHost(host)) return 3;
    return 4;
  } catch {
    return 4;
  }
}

function sortSameAsByIdentityStrength(urls: ReadonlyArray<string>): string[] {
  return [...urls].sort((a, b) => {
    const keyA = identityUrlMatchKey(a) || a;
    const keyB = identityUrlMatchKey(b) || b;
    return identitySeedPriority(keyA) - identitySeedPriority(keyB) || keyA.localeCompare(keyB);
  });
}

/**
 * Computes a deterministic RFC-4122 UUID v5-style `author_id`.
 *
 * Isolation guarantee:
 *   - NEVER uses bare domain when `isPersonalSite === false` or when an explicit writer name/handle exists!
 *   - Oliver Bullough and Hannah Wohl on the same multi-author domain ALWAYS receive distinct UUIDs.
 *   - Identical canonical `same_as` URLs across domains produce the same canonical `author_id`.
 */
export async function computeDeterministicAuthorId(
  input: DeterministicAuthorIdInput
): Promise<string> {
  const cleanDomain = normalizeRegistryDomain(input.domain) || "unknown.invalid";
  const slugName = normalizeAuthorKeySlug(input.authorName);
  const cleanHandle = (input.handle || "").trim().toLowerCase().replace(/^@+/, "");
  const canonicalSameAs = filterDeterministicIdentitySeedUrls(
    input.sameAs,
    cleanDomain,
    input.isPersonalSite,
    input.authorName
  );

  const personSeedKey = tokenMultisetKey(registryNameTokens(input.authorName || ""));
  const identitySeeds = Array.from(
    new Map(
      canonicalSameAs
        .map((url) => identityUrlMatchKey(url))
        .filter((url): url is string => Boolean(url))
        .map((url) => {
          const priority = identitySeedPriority(url);
          return [
            priority === 3 && personSeedKey ? `${url}::writer:${personSeedKey}` : url,
            { url, priority },
          ] as const;
        })
    ).values()
  );

  let seed: string;
  if (identitySeeds.length > 0) {
    const stableSeed = identitySeeds
      .map((entry) => ({
        ...entry,
        seedKey: entry.priority === 3 && personSeedKey ? `${entry.url}::writer:${personSeedKey}` : entry.url,
      }))
      .sort((a, b) => a.priority - b.priority || a.seedKey.localeCompare(b.seedKey))[0];
    seed = `${UUID_V5_NAMESPACE_PREFIX}same_as:${stableSeed.seedKey}`;
  } else if (slugName) {
    seed = `${UUID_V5_NAMESPACE_PREFIX}writer:${cleanDomain}::${slugName}`;
  } else if (cleanHandle) {
    seed = `${UUID_V5_NAMESPACE_PREFIX}handle:${cleanDomain}::${cleanHandle}`;
  } else if (input.isPersonalSite && !isSharedHostingApexHost(cleanDomain)) {
    seed = `${UUID_V5_NAMESPACE_PREFIX}site:${cleanDomain}`;
  } else {
    seed = `${UUID_V5_NAMESPACE_PREFIX}publisher:${cleanDomain}`;
  }

  const hash = await sha256Hex(seed);
  return formatUuidV5FromSha256Hex(hash);
}

/**
 * Computes the fallback composite `(domain, authorName)` UUID v5 (without `same_as`),
 * used by Discover/Extract pre-enrichment and stored as an alias pointer when `same_as`
 * unifies a writer under a cross-domain canonical ID.
 */
export async function computeCompositeAuthorId(
  domain: string,
  authorName?: string | null,
  isPersonalSite: boolean = false,
  handle?: string | null
): Promise<string> {
  return computeDeterministicAuthorId({
    domain,
    authorName,
    isPersonalSite,
    handle,
    sameAs: [],
  });
}

function accentInsensitiveAuthorKeyName(name: string): string {
  return normalizeAuthorKeyName(name.normalize("NFC"))
    .normalize("NFKD")
    .replace(/i̇/g, "i")
    .replace(/[̀-ͯ]/g, "")
    .replace(/\s+/g, " ")
    .trim();
}

export type RegistryNameCompatibility = "equivalent" | "variant" | "conflict";

function registryNameTokens(name: string): string[] {
  return accentInsensitiveAuthorKeyName(name).split(/\s+/).filter(Boolean);
}

function tokenMultisetKey(tokens: string[]): string {
  return [...tokens].sort().join(" ");
}

function tokenMultisetIsSubset(small: string[], large: string[]): boolean {
  const remaining = [...large];
  for (const token of small) {
    const index = remaining.indexOf(token);
    if (index < 0) return false;
    remaining.splice(index, 1);
  }
  return true;
}

function tokensDifferOnlyByPrefixVariant(tokensA: string[], tokensB: string[]): boolean {
  if (tokensA.length !== tokensB.length || tokensA.length < 2) return false;
  const remainingB = [...tokensB];
  const unmatchedA: string[] = [];
  for (const token of tokensA) {
    const index = remainingB.indexOf(token);
    if (index >= 0) {
      remainingB.splice(index, 1);
    } else {
      unmatchedA.push(token);
    }
  }
  if (unmatchedA.length !== 1 || remainingB.length !== 1) return false;
  const [a, b] = [unmatchedA[0], remainingB[0]].sort((x, y) => x.length - y.length);
  return a.length >= 3 && b.startsWith(a);
}

export function registryNameCompatibility(a: string, b: string): RegistryNameCompatibility {
  const normA = normalizeAuthorKeyName(a);
  const normB = normalizeAuthorKeyName(b);
  if (!normA || !normB) return "equivalent";
  const foldedA = accentInsensitiveAuthorKeyName(a);
  const foldedB = accentInsensitiveAuthorKeyName(b);
  if (normA === normB || foldedA === foldedB) return "equivalent";
  const tokensA = registryNameTokens(a);
  const tokensB = registryNameTokens(b);
  if (!tokensA.length || !tokensB.length) return "equivalent";
  if (tokenMultisetKey(tokensA) === tokenMultisetKey(tokensB)) return "equivalent";
  if (
    tokenMultisetIsSubset(tokensA, tokensB) ||
    tokenMultisetIsSubset(tokensB, tokensA) ||
    tokensDifferOnlyByPrefixVariant(tokensA, tokensB)
  ) {
    return "variant";
  }
  // Allow whitespace-stripped compound variants ("ScottAlexander" <-> "Scott Alexander")
  // without permitting arbitrary partial-token substrings ("Al" inside "Malcom").
  const compactA = foldedA.replace(/\s+/g, "");
  const compactB = foldedB.replace(/\s+/g, "");
  if (compactA.length >= 4 && compactA === compactB) {
    return "variant";
  }
  return "conflict";
}

export function registryNamesConflict(a: string, b: string): boolean {
  return registryNameCompatibility(a, b) === "conflict";
}

function canonicalSameAsSet(sameAs: string[] | undefined): Set<string> {
  return new Set(
    (sameAs || [])
      .map((url) => identityUrlMatchKey(url))
      .filter((url): url is string => Boolean(url))
  );
}

function xHandleFromCanonicalIdentityUrl(url: string): string | null {
  try {
    const parsed = new URL(url);
    const host = parsed.hostname.toLowerCase().replace(/^(?:www|mobile)\./, "");
    if (host !== "x.com" && host !== "twitter.com") return null;
    const segments = parsed.pathname.split("/").filter(Boolean);
    if (segments.length !== 1) return null;
    const handle = segments[0].replace(/^@/, "").toLowerCase();
    if (!/^[a-z0-9_]{1,15}$/.test(handle) || RESERVED_X_HANDLES.has(handle)) return null;
    return handle;
  } catch {
    return null;
  }
}

function wikidataIdFromCanonicalIdentityUrl(url: string): string | null {
  try {
    const parsed = new URL(url);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (host !== "wikidata.org") return null;
    const match = /^\/wiki\/(Q[1-9]\d*)$/i.exec(parsed.pathname);
    return match ? match[1].toUpperCase() : null;
  } catch {
    return null;
  }
}

function wikipediaArticleTitleFromUrl(url: string): string | null {
  try {
    const parsed = new URL(url);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (!host.endsWith(".wikipedia.org") || !parsed.pathname.startsWith("/wiki/")) return null;
    const rawTitle = parsed.pathname.slice("/wiki/".length).replace(/\/+$/, "");
    if (!rawTitle || rawTitle.includes("/")) return null;
    let decoded = rawTitle;
    try {
      decoded = decodeURIComponent(rawTitle);
    } catch {
      decoded = rawTitle;
    }
    if (/^(?:special|category|help|wikipedia|file|template|portal|talk):/i.test(decoded)) return null;
    if (decoded.toLowerCase() === "main_page") return null;
    return decoded;
  } catch {
    return null;
  }
}

function bskyHandleFromCanonicalIdentityUrl(url: string): string | null {
  try {
    const parsed = new URL(url);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (host !== "bsky.app") return null;
    const segments = parsed.pathname.split("/").filter(Boolean);
    if (segments.length !== 2 || segments[0].toLowerCase() !== "profile") return null;
    const handle = segments[1].toLowerCase();
    return /^[a-z0-9._:-]{3,253}$/.test(handle) ? handle : null;
  } catch {
    return null;
  }
}

function substackUserIdFromCanonicalIdentityUrl(url: string): string | null {
  try {
    const parsed = new URL(url);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (host !== "substack.com") return null;
    const segments = parsed.pathname.split("/").filter(Boolean);
    if (segments.length !== 2 || segments[0].toLowerCase() !== "profile") return null;
    return /^\d{1,20}$/.test(segments[1]) ? segments[1] : null;
  } catch {
    return null;
  }
}

function githubUserFromCanonicalIdentityUrl(url: string): string | null {
  try {
    const parsed = new URL(url);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (host !== "github.com") return null;
    const segments = parsed.pathname.split("/").filter(Boolean);
    if (segments.length !== 1) return null;
    const username = segments[0].toLowerCase();
    if (!/^[a-z0-9](?:[a-z0-9-]{0,38})$/.test(username) || RESERVED_GITHUB_PATHS.has(username)) {
      return null;
    }
    return username;
  } catch {
    return null;
  }
}

function linkedinPersonSlugFromCanonicalIdentityUrl(url: string): string | null {
  try {
    const parsed = new URL(url);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (host !== "linkedin.com") return null;
    const segments = parsed.pathname.split("/").filter(Boolean);
    if (segments.length !== 2 || segments[0].toLowerCase() !== "in") return null;
    const slug = segments[1].toLowerCase();
    return /^[a-z0-9][a-z0-9._-]{1,100}$/.test(slug) ? slug : null;
  } catch {
    return null;
  }
}

function atHandleProfileFromCanonicalIdentityUrl(url: string): string | null {
  try {
    const parsed = new URL(url);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (!host || parsed.search) return null;
    const segments = parsed.pathname.split("/").filter(Boolean);
    if (segments.length !== 1 || !segments[0].startsWith("@") || segments[0].length < 3) return null;
    return `${host}/${segments[0].toLowerCase()}`;
  } catch {
    return null;
  }
}

function isVerifiedPersonalSiteRootUrl(
  url: string,
  publisherDomains: ReadonlySet<string> = new Set()
): boolean {
  try {
    const parsed = new URL(url);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (!host || parsed.search) return false;
    const segments = parsed.pathname.split("/").filter(Boolean);
    if (segments.length > 0) return false;
    return !publisherDomains.has(host) && !isSharedHostingApexHost(host);
  } catch {
    return false;
  }
}

function strongIdentityValues(urls: ReadonlySet<string>): {
  wikidata: Set<string>;
  x: Set<string>;
  substackUserIds: Set<string>;
  bsky: Set<string>;
  github: Set<string>;
  atProfiles: Set<string>;
} {
  const wikidata = new Set<string>();
  const x = new Set<string>();
  const substackUserIds = new Set<string>();
  const bsky = new Set<string>();
  const github = new Set<string>();
  const atProfiles = new Set<string>();
  for (const url of urls) {
    const qid = wikidataIdFromCanonicalIdentityUrl(url);
    if (qid) wikidata.add(qid);
    const handle = xHandleFromCanonicalIdentityUrl(url);
    if (handle) x.add(handle);
    const substackId = substackUserIdFromCanonicalIdentityUrl(url);
    if (substackId) substackUserIds.add(substackId);
    const bskyHandle = bskyHandleFromCanonicalIdentityUrl(url);
    if (bskyHandle) bsky.add(bskyHandle);
    const ghUser = githubUserFromCanonicalIdentityUrl(url);
    if (ghUser) github.add(ghUser);
    const atProfile = atHandleProfileFromCanonicalIdentityUrl(url);
    if (atProfile) atProfiles.add(atProfile);
  }
  return { wikidata, x, substackUserIds, bsky, github, atProfiles };
}

function disjointNonEmptySets(a: ReadonlySet<string>, b: ReadonlySet<string>): boolean {
  if (!a.size || !b.size) return false;
  for (const value of a) {
    if (b.has(value)) return false;
  }
  return true;
}

function strongIdentityConflict(
  sameAsA: ReadonlySet<string>,
  sameAsB: ReadonlySet<string>
): boolean {
  const a = strongIdentityValues(sameAsA);
  const b = strongIdentityValues(sameAsB);
  return (
    disjointNonEmptySets(a.wikidata, b.wikidata) ||
    disjointNonEmptySets(a.substackUserIds, b.substackUserIds)
  );
}

function isStrongPersonalIdentityUrl(
  url: string,
  publisherDomains: ReadonlySet<string> = new Set()
): boolean {
  return Boolean(
    wikidataIdFromCanonicalIdentityUrl(url) ||
      wikipediaArticleTitleFromUrl(url) ||
      xHandleFromCanonicalIdentityUrl(url) ||
      bskyHandleFromCanonicalIdentityUrl(url) ||
      substackUserIdFromCanonicalIdentityUrl(url) ||
      githubUserFromCanonicalIdentityUrl(url) ||
      linkedinPersonSlugFromCanonicalIdentityUrl(url) ||
      atHandleProfileFromCanonicalIdentityUrl(url) ||
      isVerifiedPersonalSiteRootUrl(url, publisherDomains)
  );
}

function isVerifiedSocialProfileAnchorUrl(url: string): boolean {
  return Boolean(
    xHandleFromCanonicalIdentityUrl(url) ||
      bskyHandleFromCanonicalIdentityUrl(url) ||
      githubUserFromCanonicalIdentityUrl(url)
  );
}

// ============================================================================
// Freshness, Public Avatar URL Resolution & R2 Read/Write Operations
// ============================================================================

export function isRegistryRecordFresh(
  record: Pick<AuthorRegistryRecord, "cached_at">,
  nowMs: number = Date.now()
): boolean {
  const cachedMs = Date.parse(record.cached_at || "");
  if (!Number.isFinite(cachedMs) || cachedMs <= 0) return false;
  return nowMs - cachedMs < AUTHOR_REGISTRY_FRESH_TTL_MS;
}

export function extractAvatarKeyFromR2Key(r2Key: string | null | undefined): string | null {
  if (!r2Key) return null;
  const prefix = "authors/avatars/";
  const basename = r2Key.startsWith(prefix) ? r2Key.slice(prefix.length) : r2Key;
  return VALID_AVATAR_KEY_RE.test(basename) ? basename : null;
}

function resolvePublicOrigin(requestUrl?: string | null, env?: AuthorRegistryEnv): string | null {
  const configured = (env?.PUBLIC_API_ORIGIN || "").trim().replace(/\/+$/, "");
  if (configured) {
    try {
      const parsed = new URL(configured);
      if (parsed.protocol === "http:" || parsed.protocol === "https:") {
        return parsed.origin;
      }
    } catch {
      // ignore invalid configured origin
    }
  }
  if (!requestUrl) return null;
  try {
    const parsed = new URL(requestUrl);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    const host = parsed.hostname.toLowerCase();
    if (host === "localhost" || host.endsWith(".internal") || host.endsWith(".local")) {
      return null;
    }
    return parsed.origin;
  } catch {
    return null;
  }
}

/**
 * Resolves the best client-facing `avatar_url` for a Registry record:
 *   - When `avatar_r2_key` is mirrored AND a public Worker origin is available,
 *     returns `${origin}/v1/authors/avatar/${avatarKey}` (backed by R2 immutable CDN).
 *   - Otherwise falls back cleanly to `avatar_source_url`.
 */
export function resolvePublicAvatarUrl(
  record: Pick<AuthorRegistryRecord, "avatar_r2_key" | "avatar_source_url">,
  requestUrl?: string | null,
  env?: AuthorRegistryEnv
): string | null {
  const avatarKey = extractAvatarKeyFromR2Key(record.avatar_r2_key);
  const publicOrigin = resolvePublicOrigin(requestUrl, env);
  if (avatarKey && publicOrigin) {
    return `${publicOrigin}/v1/authors/avatar/${avatarKey}`;
  }
  return record.avatar_source_url || null;
}

async function readRecordOrAliasById(
  bucket: R2Bucket,
  authorId: string,
  strictRead = false,
  depth = 0
): Promise<AuthorRegistryRecord | null> {
  if (depth > 2) {
    if (strictRead) throw new Error("author_registry_alias_depth");
    return null;
  }
  try {
    const obj = await bucket.get(authorRegistryByIdKey(authorId));
    if (!obj) return null;
    const parsed = (await obj.json()) as Partial<AuthorRegistryRecord & AuthorIdAliasPointer>;
    if (typeof parsed.alias_of === "string" && parsed.alias_of && !parsed.display_name) {
      return readRecordOrAliasById(bucket, parsed.alias_of, strictRead, depth + 1);
    }
    if (typeof parsed.author_id === "string" && typeof parsed.domain === "string") {
      return parsed as AuthorRegistryRecord;
    }
    if (strictRead) throw new Error("invalid_author_registry_record");
    return null;
  } catch (error) {
    if (strictRead) throw error;
    return null;
  }
}

// A reverse pointer is only a hint. A refresh can retire a URL, and deleting
// its index unconditionally would race a new owner. Validate the live record
// using the same URL policy as the writer, including for legacy pointers.
async function readIndexedAuthor(
  bucket: R2Bucket,
  authorId: string,
  matchKey?: string,
  strictRead = false
): Promise<AuthorRegistryRecord | null> {
  const record = await readRecordOrAliasById(bucket, authorId, strictRead);
  if (!record) return null;
  // Publisher edges have separate evidence and must point directly at a live ID.
  if (matchKey === undefined) return record.author_id.toLowerCase() === authorId ? record : null;
  const urls = filterCanonicalSameAsUrls(record.same_as, record.domain, record.is_personal_site);
  return urls.some((url) => identityUrlMatchKey(url) === matchKey) ? record : null;
}

/**
 * Fast <100ms R2-only Author Registry lookup.
 * Priority:
 *   1. Exact `author_id` (`authors/by-id/<author_id>.json`)
 *   2. Exact composite key (`authors/by-key/<domain>::<normalized_name>.json`)
 *   3. Exact `same_as` identity index (`authors/by-same-as/<sha256>.json`)
 *   4. Bare personal-site key (`authors/by-key/<domain>::__site__.json`) ONLY when
 *      `authorName` is empty AND stored record has `is_personal_site === true`!
 *
 * Strict isolation: NEVER returns a multi-author writer record for a bare domain lookup
 * or for a mismatched author name!
 */
export async function lookupAuthorRegistry(
  env: AuthorRegistryEnv | undefined,
  input: AuthorRegistryLookupInput,
  nowMs: number = Date.now()
): Promise<AuthorRegistryLookupResult> {
  try {
    return await lookupRegistryRecord(env, input, nowMs);
  } catch (error) {
    if (input.strictRead) throw new AuthorRegistryReadError("author_registry_read_failed", { cause: error });
    throw error;
  }
}

class AuthorRegistryReadError extends Error {}

async function lookupRegistryRecord(
  env: AuthorRegistryEnv | undefined,
  input: AuthorRegistryLookupInput,
  nowMs: number = Date.now()
): Promise<AuthorRegistryLookupResult> {
  const miss: AuthorRegistryLookupResult = {
    hit: false,
    record: null,
    isFresh: false,
    isStale: false,
    matchedBy: "none",
  };
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) return miss;

  const cleanAuthorId = (input.authorId || "").trim().toLowerCase();
  if (cleanAuthorId) {
    const rec = await readRecordOrAliasById(bucket, cleanAuthorId, input.strictRead);
    if (rec) {
      const healed = healAuthorRegistryRecord(rec);
      const fresh = isRegistryRecordFresh(healed.record, nowMs);
      return {
        hit: true,
        record: healed.record,
        isFresh: fresh,
        isStale: !fresh,
        matchedBy: "author_id",
        didAutoHeal: healed.didHeal,
      };
    }
  }

  const cleanDomain = normalizeRegistryDomain(input.domain);
  const rawName = (input.authorName || "").trim();
  const cleanName = sanitizeAuthorDisplayName(rawName, cleanDomain) || rawName;
  const cleanHandle = (input.handle || "").trim().replace(/^@+/, "");

  // 2. Strict composite key lookup: authors/by-key/<domain>::<normalized_name>.json
  if (cleanDomain && (cleanName || cleanHandle)) {
    const compositeCandidates: string[] = [];
    if (cleanName) {
      compositeCandidates.push(authorRegistryByCompositeKey(cleanDomain, cleanName));
    }
    if (rawName && rawName !== cleanName) {
      const rawKey = authorRegistryByCompositeKey(cleanDomain, rawName);
      if (!compositeCandidates.includes(rawKey)) {
        compositeCandidates.push(rawKey);
      }
    }
    if (cleanHandle) {
      const handleKey = authorRegistryByCompositeKey(cleanDomain, cleanHandle);
      if (!compositeCandidates.includes(handleKey)) {
        compositeCandidates.push(handleKey);
      }
    }
    for (const key of compositeCandidates) {
      try {
        const obj = await bucket.get(key);
        if (!obj) continue;
        const parsed = (await obj.json()) as Partial<AuthorRegistryRecord>;
        if (!parsed || typeof parsed.author_id !== "string") {
          if (input.strictRead) throw new Error("invalid_author_composite_record");
          continue;
        }
        // Defense-in-depth: never return a conflicting human writer
        const parsedCleanName = parsed.display_name
          ? sanitizeAuthorDisplayName(parsed.display_name, parsed.domain || cleanDomain) || parsed.display_name
          : "";
        if (cleanName && parsedCleanName && registryNamesConflict(cleanName, parsedCleanName)) {
          continue;
        }
        const canonical = await readRecordOrAliasById(bucket, parsed.author_id, input.strictRead);
        const canonicalIsNewer =
          canonical && Date.parse(canonical.updated_at || "") >= Date.parse(parsed.updated_at || "");
        const sourceRecord = (canonicalIsNewer ? canonical : parsed) as AuthorRegistryRecord;
        if (canonicalIsNewer && !input.strictRead) {
          // The writer stores the same serialized record under both keys. An
          // equal timestamp still selects the canonical ID, but only changed
          // data (including alias repairs) warrants an R2 write on a read.
          const serialized = JSON.stringify(canonical);
          if (serialized !== JSON.stringify(parsed)) {
            await bucket.put(key, serialized, {
              httpMetadata: { contentType: "application/json; charset=utf-8" },
            });
            invalidateAuthorCardSummaryKey(bucket, key);
          }
        }
        const healed = healAuthorRegistryRecord(sourceRecord);
        const fresh = isRegistryRecordFresh(healed.record, nowMs);
        return {
          hit: true,
          record: healed.record,
          isFresh: fresh,
          isStale: !fresh,
          matchedBy: "composite_key",
          didAutoHeal: healed.didHeal,
        };
      } catch (error) {
        if (input.strictRead) throw error;
        // continue
      }
    }
  }

  // 3. Canonical same_as lookup (prioritizing strongest identity anchors like Wikidata/Wikipedia/X first)
  if (Array.isArray(input.sameAs) && input.sameAs.length > 0) {
    const incomingSameAsSet = canonicalSameAsSet(input.sameAs);
    const prioritizedSameAs = sortSameAsByIdentityStrength(input.sameAs).slice(0, 12);
    for (const rawUrl of prioritizedSameAs) {
      const canon = identityUrlMatchKey(rawUrl);
      if (!canon) continue;
      if (isSharedHostingApexHost(canon) && new URL(canon).pathname.replace(/\/+$/, "") === "") {
        continue;
      }
      try {
        const idxKey = await authorRegistrySameAsKey(canon);
        const idxObj = await bucket.get(idxKey);
        if (!idxObj) continue;
        const ptr = (await idxObj.json()) as Partial<SameAsIndexPointer>;
        if (!ptr?.author_id) continue;
        const rec = await readIndexedAuthor(bucket, ptr.author_id, canon, input.strictRead);
        if (!rec) continue;
        const recCleanName = rec.display_name
          ? sanitizeAuthorDisplayName(rec.display_name, rec.domain || cleanDomain) || rec.display_name
          : "";
        if (cleanName && recCleanName && registryNamesConflict(cleanName, recCleanName)) {
          continue;
        }
        if (strongIdentityConflict(incomingSameAsSet, canonicalSameAsSet(rec.same_as))) {
          continue;
        }
        const healed = healAuthorRegistryRecord(rec);
        const fresh = isRegistryRecordFresh(healed.record, nowMs);
        return {
          hit: true,
          record: healed.record,
          isFresh: fresh,
          isStale: !fresh,
          matchedBy: "same_as",
          didAutoHeal: healed.didHeal,
        };
      } catch (error) {
        if (input.strictRead) throw error;
        // continue
      }
    }
  }

  // 4. Bare personal-site lookup ONLY when authorName is absent AND stored record is a verified personal site
  if (cleanDomain && !cleanName && !cleanHandle) {
    try {
      const obj = await bucket.get(authorRegistryPersonalSiteKey(cleanDomain));
      if (obj) {
        const parsed = (await obj.json()) as Partial<AuthorRegistryRecord>;
        if (parsed && typeof parsed.author_id === "string" && parsed.is_personal_site === true) {
          const healed = healAuthorRegistryRecord(parsed as AuthorRegistryRecord);
          const fresh = isRegistryRecordFresh(healed.record, nowMs);
          return {
            hit: true,
            record: healed.record,
            isFresh: fresh,
            isStale: !fresh,
            matchedBy: "personal_site",
            didAutoHeal: healed.didHeal,
          };
        }
      }
    } catch (error) {
      if (input.strictRead) throw error;
      // ignore
    }
  }

  return miss;
}

/**
 * Bounded parallel R2-only batch lookup for Discover feed / section hydration (<100ms).
 * Keyed strictly by `<domain>::<normalized_name>` to prevent cross-author leakage.
 */
export async function lookupAuthorRegistryBatch(
  env: AuthorRegistryEnv | undefined,
  pairs: Array<{ domain: string; authorName: string }>,
  nowMs: number = Date.now()
): Promise<Map<string, AuthorRegistryLookupResult>> {
  const results = new Map<string, AuthorRegistryLookupResult>();
  if (!env?.CONTENT_BUCKET || pairs.length === 0) return results;

  const unique = new Map<string, { domain: string; authorName: string }>();
  for (const p of pairs) {
    const dom = normalizeRegistryDomain(p.domain);
    const slug = normalizeAuthorKeySlug(p.authorName);
    if (!dom || !slug) continue;
    const mapKey = `${dom}::${slug}`;
    if (!unique.has(mapKey)) {
      unique.set(mapKey, { domain: dom, authorName: p.authorName.trim() });
    }
  }

  const entries = Array.from(unique.entries());
  const CONCURRENCY = 12;
  // Keep the same cap without blocking each subsequent batch on its slowest peer.
  let next = 0;
  async function drain() {
    while (next < entries.length) {
      const [mapKey, pair] = entries[next++];
      const lookup = await lookupAuthorRegistry(env, pair, nowMs);
      results.set(mapKey, lookup);
    }
  }
  await Promise.all(Array.from({ length: Math.min(CONCURRENCY, entries.length) }, drain));
  return results;
}

export interface AuthorCardSummary {
  author_id: string;
  avatar_r2_key: string | null;
  avatar_source_url: string | null;
  needs_revalidation: boolean;
}

export interface AuthorCardSummaryLookupResult {
  hit: boolean;
  summary: AuthorCardSummary | null;
  missConfirmed?: boolean;
}

interface CachedAuthorCardSummaryEntry {
  expiresAt: number;
  result: AuthorCardSummaryLookupResult;
}

export const AUTHOR_CARD_CACHE_MAX_ENTRIES = 512;
export const AUTHOR_CARD_CACHE_HIT_TTL_MS = 5 * 60_000;
export const AUTHOR_CARD_CACHE_MISS_TTL_MS = 60_000;
export const AUTHOR_LOCAL_INVALIDATION_TTL_MS = 10 * 60_000;

let authorCardSummaryCaches = new WeakMap<R2Bucket, Map<string, CachedAuthorCardSummaryEntry>>();
let recentlyInvalidatedAuthorsByBucket = new WeakMap<R2Bucket, Map<string, number>>();
let fullInvalidatedUntilByBucket = new WeakMap<R2Bucket, number>();

function getAuthorCardSummaryCache(bucket: R2Bucket): Map<string, CachedAuthorCardSummaryEntry> {
  let cache = authorCardSummaryCaches.get(bucket);
  if (!cache) {
    cache = new Map();
    authorCardSummaryCaches.set(bucket, cache);
  }
  return cache;
}

function readCachedAuthorCardSummary(
  bucket: R2Bucket,
  mapKey: string,
  nowMs: number
): AuthorCardSummaryLookupResult | undefined {
  const cache = authorCardSummaryCaches.get(bucket);
  if (!cache) return undefined;
  const entry = cache.get(mapKey);
  if (!entry) return undefined;
  if (nowMs >= entry.expiresAt) {
    cache.delete(mapKey);
    return undefined;
  }
  // Touch entry for bounded LRU retention.
  cache.delete(mapKey);
  cache.set(mapKey, entry);
  return entry.result;
}

export function writeCachedAuthorCardSummary(
  bucket: R2Bucket,
  mapKey: string,
  result: AuthorCardSummaryLookupResult,
  nowMs: number
): void {
  const cache = getAuthorCardSummaryCache(bucket);
  if (cache.has(mapKey)) {
    cache.delete(mapKey);
  } else if (cache.size >= AUTHOR_CARD_CACHE_MAX_ENTRIES) {
    const oldestKey = cache.keys().next().value;
    if (oldestKey !== undefined) {
      cache.delete(oldestKey);
    }
  }
  const ttlMs = result.hit ? AUTHOR_CARD_CACHE_HIT_TTL_MS : AUTHOR_CARD_CACHE_MISS_TTL_MS;
  cache.set(mapKey, { expiresAt: nowMs + ttlMs, result });
}

export function readCachedAuthorCardSummaryEntries(
  bucket: R2Bucket | undefined,
  pairs: ReadonlyArray<{ domain: string; authorName: string }>,
  nowMs: number = Date.now()
): Map<string, AuthorCardSummaryLookupResult> {
  const results = new Map<string, AuthorCardSummaryLookupResult>();
  if (!bucket || pairs.length === 0) return results;
  for (const p of pairs) {
    const dom = normalizeRegistryDomain(p.domain);
    const slug = normalizeAuthorKeySlug(p.authorName);
    if (!dom || !slug) continue;
    const mapKey = `${dom}::${slug}`;
    if (results.has(mapKey)) continue;
    const cached = readCachedAuthorCardSummary(bucket, mapKey, nowMs);
    if (cached !== undefined) {
      results.set(mapKey, cached);
    }
  }
  return results;
}

export function seedAuthorCardSummariesIntoCache(
  bucket: R2Bucket | undefined,
  entries: ReadonlyMap<string, AuthorCardSummaryLookupResult>,
  nowMs: number = Date.now()
): void {
  if (!bucket || entries.size === 0) return;
  for (const [mapKey, result] of entries) {
    writeCachedAuthorCardSummary(bucket, mapKey, result, nowMs);
  }
}

export interface AuthorCardSummaryObject {
  schema_version: typeof AUTHOR_SUMMARY_SCHEMA_VERSION;
  author_id: string;
  domain: string;
  display_name: string;
  normalized_name: string;
  avatar_r2_key: string | null;
  avatar_source_url: string | null;
  needs_revalidation: boolean;
  updated_at: string;
}

function buildAuthorCardSummaryObject(record: AuthorRegistryRecord): AuthorCardSummaryObject {
  return {
    schema_version: AUTHOR_SUMMARY_SCHEMA_VERSION,
    author_id: record.author_id,
    domain: record.domain,
    display_name: record.display_name,
    normalized_name: record.normalized_name,
    avatar_r2_key: record.avatar_r2_key ?? null,
    avatar_source_url: record.avatar_source_url ?? null,
    needs_revalidation: shouldRevalidateIncompleteAuthorRecord(record),
    updated_at: record.updated_at,
  };
}

function stripRetiredSubstackLinksForSummary(record: AuthorRegistryRecord): AuthorRegistryRecord {
  const pending = Array.isArray(record.next_archive_urls) ? record.next_archive_urls : [];
  if (pending.length === 0 && !record.substack_rss_only) return record;
  const native = normalizeRegistryDomain(record.domain).endsWith(".substack.com");
  const sources = new Set<string>();
  if (native || record.substack_rss_only) {
    sources.add(normalizeRegistryDomain(record.domain));
    if (record.feed_url && (native || normalizeRegistryDomain(record.feed_url) === normalizeRegistryDomain(record.domain))) {
      sources.add(normalizeRegistryDomain(record.feed_url));
    }
  }
  for (const entry of pending) {
    if (isRetiredSubstackArchive(entry)) sources.add(normalizeRegistryDomain(entry));
  }
  const rssOnly = native || record.substack_rss_only || sources.has(normalizeRegistryDomain(record.domain));
  if (!rssOnly && pending.length === 0) return record;
  const active = pending.filter((entry) => !/^https?:\/\//i.test(entry) || !sources.has(normalizeRegistryDomain(entry)));
  if (!rssOnly && active.length === pending.length) return record;
  return {
    ...record,
    ...(rssOnly ? { substack_rss_only: true, bibliography_exhausted: false } : {}),
    next_archive_urls: active,
  };
}

function compositeKeyToMapKey(compositeKey: string): string | null {
  const prefix = AUTHOR_COMPOSITE_KEY_PREFIX;
  const suffix = ".json";
  if (!compositeKey.startsWith(prefix) || !compositeKey.endsWith(suffix)) return null;
  const raw = compositeKey.slice(prefix.length, -suffix.length);
  return raw || null;
}

function markAuthorLocallyInvalidated(
  bucket: R2Bucket,
  mapKey: string,
  nowMs: number = Date.now()
): void {
  let map = recentlyInvalidatedAuthorsByBucket.get(bucket);
  if (!map) {
    map = new Map();
    recentlyInvalidatedAuthorsByBucket.set(bucket, map);
  }
  if (map.size >= AUTHOR_CARD_CACHE_MAX_ENTRIES && !map.has(mapKey)) {
    const oldest = map.keys().next().value;
    if (oldest !== undefined) map.delete(oldest);
  }
  map.set(mapKey, nowMs + AUTHOR_LOCAL_INVALIDATION_TTL_MS);
}

function clearAuthorLocalInvalidation(bucket: R2Bucket, mapKey: string): void {
  const map = recentlyInvalidatedAuthorsByBucket.get(bucket);
  if (map) {
    map.delete(mapKey);
  }
}

export function isAuthorCardSummaryLocallyInvalidated(
  bucket: R2Bucket | undefined,
  mapKey: string,
  nowMs: number = Date.now()
): boolean {
  if (!bucket) return false;
  const fullUntil = fullInvalidatedUntilByBucket.get(bucket);
  if (fullUntil !== undefined) {
    if (nowMs < fullUntil) return true;
    fullInvalidatedUntilByBucket.delete(bucket);
  }
  const map = recentlyInvalidatedAuthorsByBucket.get(bucket);
  if (!map) return false;
  const until = map.get(mapKey);
  if (until === undefined) return false;
  if (nowMs >= until) {
    map.delete(mapKey);
    return false;
  }
  return true;
}

function invalidateAuthorCardSummaryKey(bucket: R2Bucket, compositeKey: string): void {
  const mapKey = compositeKeyToMapKey(compositeKey);
  if (mapKey) {
    authorCardSummaryCaches.get(bucket)?.delete(mapKey);
    markAuthorLocallyInvalidated(bucket, mapKey);
  }
}

export function invalidateAuthorCardSummaryCache(
  bucket: R2Bucket | undefined,
  keys?: Iterable<string>
): void {
  if (!bucket) return;
  const cache = authorCardSummaryCaches.get(bucket);
  const nowMs = Date.now();
  if (!keys) {
    cache?.clear();
    recentlyInvalidatedAuthorsByBucket.delete(bucket);
    fullInvalidatedUntilByBucket.set(bucket, nowMs + AUTHOR_LOCAL_INVALIDATION_TTL_MS);
    return;
  }
  for (const key of keys) {
    const mapKey = compositeKeyToMapKey(key) ?? key;
    cache?.delete(mapKey);
    markAuthorLocallyInvalidated(bucket, mapKey, nowMs);
  }
}

export function resetAuthorCardCacheForTests(): void {
  authorCardSummaryCaches = new WeakMap();
  recentlyInvalidatedAuthorsByBucket = new WeakMap();
  fullInvalidatedUntilByBucket = new WeakMap();
}

async function readSingleAuthorSummaryObject(
  bucket: R2Bucket,
  summaryKey: string,
  cleanDomain: string,
  cleanName: string
): Promise<{ ok: true; summary: AuthorCardSummary | null } | { ok: false }> {
  try {
    const obj = await bucket.get(summaryKey);
    if (!obj) return { ok: true, summary: null };
    const parsed = (await obj.json()) as Partial<AuthorCardSummaryObject>;
    if (!parsed || typeof parsed.author_id !== "string" || !parsed.author_id) {
      return { ok: true, summary: null };
    }
    const parsedCleanName = parsed.display_name
      ? sanitizeAuthorDisplayName(parsed.display_name, parsed.domain || cleanDomain) || parsed.display_name
      : "";
    if (cleanName && parsedCleanName && registryNamesConflict(cleanName, parsedCleanName)) {
      return { ok: true, summary: null };
    }
    return {
      ok: true,
      summary: {
        author_id: parsed.author_id,
        avatar_r2_key: parsed.avatar_r2_key ?? null,
        avatar_source_url: parsed.avatar_source_url ?? null,
        needs_revalidation: Boolean(parsed.needs_revalidation),
      },
    };
  } catch {
    return { ok: false };
  }
}

async function readSingleAuthorCompositeSummary(
  bucket: R2Bucket,
  key: string,
  cleanDomain: string,
  cleanName: string,
  computeNeedsRevalidation?: (record: AuthorRegistryRecord) => boolean
): Promise<{ ok: true; summary: AuthorCardSummary | null } | { ok: false }> {
  try {
    const obj = await bucket.get(key);
    if (!obj) return { ok: true, summary: null };
    const parsed = (await obj.json()) as Partial<AuthorRegistryRecord>;
    if (!parsed || typeof parsed.author_id !== "string") {
      return { ok: true, summary: null };
    }
    const parsedCleanName = parsed.display_name
      ? sanitizeAuthorDisplayName(parsed.display_name, parsed.domain || cleanDomain) || parsed.display_name
      : "";
    if (cleanName && parsedCleanName && registryNamesConflict(cleanName, parsedCleanName)) {
      return { ok: true, summary: null };
    }
    const needsRevalidation = computeNeedsRevalidation
      ? computeNeedsRevalidation(stripRetiredSubstackLinksForSummary(parsed as AuthorRegistryRecord))
      : shouldRevalidateIncompleteAuthorRecord(stripRetiredSubstackLinksForSummary(parsed as AuthorRegistryRecord));
    return {
      ok: true,
      summary: {
        author_id: parsed.author_id,
        avatar_r2_key: parsed.avatar_r2_key ?? null,
        avatar_source_url: parsed.avatar_source_url ?? null,
        needs_revalidation: needsRevalidation,
      },
    };
  } catch {
    return { ok: false };
  }
}

async function readAuthorCardSummaryFromR2(
  bucket: R2Bucket,
  domain: string,
  rawAuthorName: string,
  computeNeedsRevalidation?: (record: AuthorRegistryRecord) => boolean
): Promise<{ status: "ok"; result: AuthorCardSummaryLookupResult } | { status: "error" }> {
  const cleanDomain = normalizeRegistryDomain(domain);
  const rawName = rawAuthorName.trim();
  const cleanName = sanitizeAuthorDisplayName(rawName, cleanDomain) || rawName;
  if (!cleanDomain || !cleanName) {
    return { status: "ok", result: { hit: false, summary: null } };
  }

  const summaryCandidates: string[] = [authorRegistrySummaryByCompositeKey(cleanDomain, cleanName)];
  const compositeCandidates: string[] = [authorRegistryByCompositeKey(cleanDomain, cleanName)];
  if (rawName && rawName !== cleanName) {
    const rawSummaryKey = authorRegistrySummaryByCompositeKey(cleanDomain, rawName);
    if (!summaryCandidates.includes(rawSummaryKey)) {
      summaryCandidates.push(rawSummaryKey);
    }
    const rawKey = authorRegistryByCompositeKey(cleanDomain, rawName);
    if (!compositeCandidates.includes(rawKey)) {
      compositeCandidates.push(rawKey);
    }
  }

  let sawReadError = false;
  // 1. Fast path: tiny ~200B `authors/by-summary/*` object (zero `articles[]` parsing).
  for (const summaryKey of summaryCandidates) {
    const res = await readSingleAuthorSummaryObject(bucket, summaryKey, cleanDomain, cleanName);
    if (!res.ok) {
      sawReadError = true;
    } else if (res.summary) {
      return { status: "ok", result: { hit: true, summary: res.summary } };
    }
  }

  // 2. Legacy fallback: read `authors/by-key/*` one candidate at a time in its own frame
  // so large `articles[]` payloads become eligible for GC immediately after summary projection.
  for (const key of compositeCandidates) {
    const res = await readSingleAuthorCompositeSummary(
      bucket,
      key,
      cleanDomain,
      cleanName,
      computeNeedsRevalidation
    );
    if (!res.ok) {
      sawReadError = true;
    } else if (res.summary) {
      return { status: "ok", result: { hit: true, summary: res.summary } };
    }
  }
  if (sawReadError) {
    return { status: "error" };
  }
  return { status: "ok", result: { hit: false, summary: null, missConfirmed: true } };
}

/**
 * Hot-path Zone A public author card-summary batch lookup for Discover feeds/sections.
 * Uses a bounded short-TTL isolate cache (hits + short negative hits, invalidated on local saves)
 * and reads only `authors/by-key/*` on cache miss instead of double-fetching 65KB `authors/by-id/*`.
 */
export async function lookupAuthorCardSummariesBatch(
  env: AuthorRegistryEnv | undefined,
  pairs: Array<{ domain: string; authorName: string }>,
  options: {
    nowMs?: number;
    computeNeedsRevalidation?: (record: AuthorRegistryRecord) => boolean;
  } = {}
): Promise<Map<string, AuthorCardSummaryLookupResult>> {
  const results = new Map<string, AuthorCardSummaryLookupResult>();
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket || pairs.length === 0) return results;

  const nowMs = options.nowMs ?? Date.now();
  const uncached: Array<[string, { domain: string; authorName: string }]> = [];
  const seen = new Set<string>();

  for (const p of pairs) {
    const dom = normalizeRegistryDomain(p.domain);
    const slug = normalizeAuthorKeySlug(p.authorName);
    if (!dom || !slug) continue;
    const mapKey = `${dom}::${slug}`;
    if (seen.has(mapKey)) continue;
    seen.add(mapKey);

    const cached = readCachedAuthorCardSummary(bucket, mapKey, nowMs);
    if (cached !== undefined) {
      results.set(mapKey, cached);
    } else {
      uncached.push([mapKey, { domain: dom, authorName: p.authorName.trim() }]);
    }
  }

  if (uncached.length === 0) return results;

  const CONCURRENCY = 6;
  let next = 0;
  async function drain() {
    while (next < uncached.length) {
      const [mapKey, pair] = uncached[next++];
      const outcome = await readAuthorCardSummaryFromR2(
        bucket!,
        pair.domain,
        pair.authorName,
        options.computeNeedsRevalidation
      );
      if (outcome.status === "ok") {
        clearAuthorLocalInvalidation(bucket!, mapKey);
        writeCachedAuthorCardSummary(bucket!, mapKey, outcome.result, nowMs);
        results.set(mapKey, outcome.result);
      } else {
        // Never cache transient R2 read errors as negative hits.
        results.set(mapKey, { hit: false, summary: null });
      }
    }
  }
  await Promise.all(Array.from({ length: Math.min(CONCURRENCY, uncached.length) }, drain));
  return results;
}

/**
 * Persists an AuthorRegistryRecord to R2 with strict multi-author key isolation:
 *   - Writes `authors/by-id/<author_id>.json`
 *   - Writes `authors/by-key/<domain>::<normalized_name>.json` (and optional extra keys like handle/alias domain)
 *   - Writes `authors/by-key/<domain>::__site__.json` ONLY when `record.is_personal_site === true`
 *   - Writes `authors/by-same-as/<sha256>.json` pointers for canonical external identity URLs
 *   - Optionally writes an alias pointer at `authors/by-id/<fallbackCompositeId>.json` if `same_as`
 *     unified the writer under a different canonical UUID.
 */
/**
 * Full-record reconciliation merge: unions works, identity links, evidence edges, source
 * feeds, pagination ledgers; scalar closure truth is monotonic (never regresses). Shared by
 * the pre-save reconciliation and the post-write read-back pass — both MUST apply identical
 * semantics or concurrent-race merges lose evidence the sequential path keeps.
 */
function mergeAuthorRecordsForReconciliation(
  winnerRecord: AuthorRegistryRecord,
  loserRecord: AuthorRegistryRecord
): AuthorRegistryRecord {
  // Canonical dedupe with pair-merge provenance precedence — raw lowercase URL union would
  // duplicate canonical-equal rows and drop exact evidence exactly in the identity-merge path.
  const articleIndexByKey = new Map<string, number>();
  const mergedArticles: RegistryAuthorArticle[] = [];
  for (const article of [...(winnerRecord.articles || []), ...(loserRecord.articles || [])]) {
    const key = canonicalizeArticleUrlForDedup(article.url) || (article.url || "").toLowerCase();
    if (!key) continue;
    const existingIdx = articleIndexByKey.get(key);
    if (existingIdx === undefined) {
      articleIndexByKey.set(key, mergedArticles.length);
      mergedArticles.push(article);
    } else {
      mergedArticles[existingIdx] = mergeRegistryArticlePair(mergedArticles[existingIdx], article);
    }
  }
  const mergedSameAs = Array.from(new Set([...(winnerRecord.same_as || []), ...(loserRecord.same_as || [])])).slice(0, 20);
  const feedKey = (f: { feedUrl?: string | null; sourceUrl?: string | null; feed_url?: string | null; source_url?: string | null }) =>
    (f.feedUrl || f.sourceUrl || f.feed_url || f.source_url || "").toLowerCase();
  const seenFeeds = new Set((winnerRecord.source_feeds || []).map(feedKey));
  const mergedFeeds = [...(winnerRecord.source_feeds || [])];
  for (const feed of loserRecord.source_feeds || []) {
    const key = feedKey(feed);
    if (key && !seenFeeds.has(key)) {
      seenFeeds.add(key);
      mergedFeeds.push(feed);
    }
  }
  const slicedArticles = mergedArticles.slice(0, MAX_PERSISTED_AUTHOR_ARTICLES);
  const edgeKey = (e: { publisher_domain?: string; claim_source?: string }) =>
    `${(e.publisher_domain || "").toLowerCase()}::${(e.claim_source || "").toLowerCase()}`;
  const seenEdges = new Set((winnerRecord.cross_platform_evidence || []).map(edgeKey));
  const mergedEvidence = [...(winnerRecord.cross_platform_evidence || [])];
  for (const edge of loserRecord.cross_platform_evidence || []) {
    const key = edgeKey(edge);
    if (!seenEdges.has(key)) {
      seenEdges.add(key);
      mergedEvidence.push(edge);
    }
  }
  const unionStrings = (a?: string[] | null, b?: string[] | null, cap = 400) =>
    Array.from(new Set([...(a || []), ...(b || [])])).slice(0, cap);
  const pickRicher = <T>(a: T | null | undefined, b: T | null | undefined): T | null =>
    (a !== null && a !== undefined && a !== "") ? a : (b !== null && b !== undefined && b !== "") ? b : null;
  const orFlag = (a?: boolean | null, b?: boolean | null) => a === true || b === true ? true : (a ?? b ?? undefined);
  const statusRank = (v?: string | null) =>
    v === "exhausted" || v === "complete" || v === "completed" || v === "verified" ? 3 : v === "partial" ? 2 : v ? 1 : 0;
  const betterStatus = (a?: string | null, b?: string | null) =>
    statusRank(a) >= statusRank(b) ? a : b;
  const revA = typeof winnerRecord.works_reconcile_revision === "number" ? winnerRecord.works_reconcile_revision : 0;
  const revB = typeof loserRecord.works_reconcile_revision === "number" ? loserRecord.works_reconcile_revision : 0;
  const winnerCleanName = sanitizeAuthorDisplayName(winnerRecord.display_name, winnerRecord.domain);
  const loserCleanName = sanitizeAuthorDisplayName(loserRecord.display_name, loserRecord.domain);
  const mergedDisplayName = winnerCleanName || loserCleanName || winnerRecord.display_name || loserRecord.display_name;
  const mergedNormalizedName = mergedDisplayName
    ? normalizeAuthorKeyName(mergedDisplayName)
    : winnerRecord.normalized_name || loserRecord.normalized_name;
  const loserVerifiedBio = sanitizeVerifiedAuthorBio(loserRecord.bio, slicedArticles, {
    authorName: mergedDisplayName,
    domain: winnerRecord.domain,
  });
  const winnerVerifiedBio = sanitizeVerifiedAuthorBio(winnerRecord.bio, slicedArticles, {
    authorName: mergedDisplayName,
    domain: winnerRecord.domain,
  });
  const mergedRecord: AuthorRegistryRecord = {
    ...winnerRecord,
    ...loserRecord,
    author_id: winnerRecord.author_id,
    bibliography_exhausted: orFlag(winnerRecord.bibliography_exhausted, loserRecord.bibliography_exhausted),
    x_articles_enumeration_complete: orFlag(
      (winnerRecord as { x_articles_enumeration_complete?: boolean }).x_articles_enumeration_complete,
      (loserRecord as { x_articles_enumeration_complete?: boolean }).x_articles_enumeration_complete
    ),
    enrichment_status: (betterStatus(winnerRecord.enrichment_status, loserRecord.enrichment_status) || loserRecord.enrichment_status || winnerRecord.enrichment_status) as typeof loserRecord.enrichment_status,
    identity_conflict: orFlag(winnerRecord.identity_conflict, loserRecord.identity_conflict) ?? false,
    works_reconcile_revision: Math.max(revA, revB),
    avatar_attribution: pickRicher(loserRecord.avatar_attribution, winnerRecord.avatar_attribution),
    avatar_license: pickRicher(loserRecord.avatar_license, winnerRecord.avatar_license),
    avatar_source: pickRicher(loserRecord.avatar_source, winnerRecord.avatar_source) || winnerRecord.avatar_source || loserRecord.avatar_source,
    rsshub_route: pickRicher(loserRecord.rsshub_route, winnerRecord.rsshub_route),
    enrichment_layer: (winnerRecord.enrichment_layer || loserRecord.enrichment_layer) as typeof loserRecord.enrichment_layer,
    domain: winnerRecord.domain,
    normalized_name: mergedNormalizedName,
    display_name: mergedDisplayName,
    articles: slicedArticles,
    article_count: slicedArticles.length,
    same_as: mergedSameAs,
    source_feeds: mergedFeeds,
    cross_platform_evidence: mergedEvidence,
    fetched_page_urls: unionStrings(winnerRecord.fetched_page_urls, loserRecord.fetched_page_urls),
    next_archive_urls: (() => {
      // Per-adapter replacement semantics: continuation tokens are keyed by adapter prefix
      // (scheme + host). A loser token whose adapter the winner has already drained must not
      // resurrect — but a loser token for an adapter the winner never started is genuine
      // merged continuation state and survives.
      const adapterKey = (u: string) => {
        // deepwalk://<adapter>/<domain>?cursor — the adapter segment alone is cross-domain
        // unsafe; include the first path segment (domain scope).
        const dw = /^(deepwalk):\/\/([^/?]+)\/([^/?]+)/i.exec(u);
        if (dw) return `deepwalk://${dw[2].toLowerCase()}/${dw[3].toLowerCase()}`;
        // x-articles://id:<uid>/articles — scope per uid.
        const xa = /^(x-articles):\/\/id:([^/?]+)/i.exec(u);
        if (xa) return `x-articles://id:${xa[2].toLowerCase()}`;
        const m = /^([a-z0-9-]+):\/\/([^/?]+)/i.exec(u);
        if (m) return `${m[1].toLowerCase()}://${m[2].toLowerCase()}`;
        try { return new URL(u).host.toLowerCase(); } catch { return u.slice(0, 40).toLowerCase(); }
      };
      const winnerTokens = winnerRecord.next_archive_urls || [];
      const loserTokens = loserRecord.next_archive_urls || [];
      const winnerAdapters = new Set(winnerTokens.map(adapterKey));
      const winnerFetched = new Set((winnerRecord.fetched_page_urls || []).map((u) => u.toLowerCase()));
      // Durable terminal state: positively-exhausted winner evidence edges prove the domain's
      // continuation is CONSUMED — drained structured tokens are never moved into
      // fetched_page_urls, so token-ledger checks alone cannot see terminal exhaustion.
      // A loser token for a positively-exhausted domain is precisely the resurrection the
      // merge must suppress.
      const winnerExhaustedDomains = new Set(
        (winnerRecord.cross_platform_evidence || [])
          .filter((e) => e && (e as { recall_exhausted?: boolean }).recall_exhausted === true)
          .map((e) => String(e.publisher_domain || "").toLowerCase())
          .filter(Boolean)
      );
      const tokenDomain = (u: string) => {
        if (/^x-articles:\/\//i.test(u)) return "x.com";
        const dw = /^deepwalk:\/\/[^/?]+\/([^/?]+)/i.exec(u);
        if (dw) return dw[1].toLowerCase();
        try { return new URL(u).host.toLowerCase().replace(/^www\./, ""); } catch { return ""; }
      };
      const merged: string[] = [];
      const seen = new Set<string>();
      for (const token of [...winnerTokens, ...loserTokens]) {
        const key = adapterKey(token);
        const low = token.toLowerCase();
        if (seen.has(low)) continue;
        // Loser token for an adapter the winner ALSO has tokens for: winner state already
        // represents the furthest progress; the loser token is superseded. Same when the
        // winner already fetched that exact token (drained).
        const isLoserOnly = loserTokens.includes(token) && !winnerTokens.includes(token);
        if (isLoserOnly && (winnerAdapters.has(key) || winnerFetched.has(low))) continue;
        // Terminal-exhaustion suppression: winner positively exhausted this domain — the
        // loser token is consumed state and must never resurrect.
        if (isLoserOnly && winnerExhaustedDomains.has(tokenDomain(token))) continue;
        seen.add(low);
        merged.push(token);
      }
      return merged.slice(0, 64);
    })(),
    bio: pickRicher(loserVerifiedBio, winnerVerifiedBio),
    avatar_source_url: pickRicher(loserRecord.avatar_source_url, winnerRecord.avatar_source_url),
    avatar_r2_key: pickRicher(loserRecord.avatar_r2_key, winnerRecord.avatar_r2_key),
    avatar_enrichment_version:
      Math.max(winnerRecord.avatar_enrichment_version ?? 0, loserRecord.avatar_enrichment_version ?? 0) || undefined,
    feed_url: pickRicher(loserRecord.feed_url, winnerRecord.feed_url),
    profile_url: pickRicher(loserRecord.profile_url, winnerRecord.profile_url),
    exhaustion_evidence: pickRicher(loserRecord.exhaustion_evidence, winnerRecord.exhaustion_evidence) ?? undefined,
    is_personal_site: loserRecord.is_personal_site === true || winnerRecord.is_personal_site === true,
  };
  // Exhausting one publication cannot close a different publication's cursor.
  if (mergedRecord.next_archive_urls?.length) {
    mergedRecord.bibliography_exhausted = false;
    mergedRecord.enrichment_status = "partial";
    delete mergedRecord.exhaustion_evidence;
  }
  return mergedRecord;
}


/** Namesake-safe platform-person key derivation: immutable substack uid preferred, handle fallback. */
function derivePlatformPersonKey(record: Partial<AuthorRegistryRecord>): string | null {
  // Cross-row conflict rule (identity-critical): if articles carry MULTIPLE distinct uids —
  // contamination, multi-account, or a prior bad merge — first-wins would arbitrarily bind the
  // record to one platform person. Conflicting evidence must produce NO key: an unkeyed record
  // is merge-restricted but never wrongly bound. Same for handles when no uid exists.
  const uids = new Set<string>();
  const handles = new Set<string>();
  for (const a of record.articles || []) {
    const uid = a?.substack_user_id;
    if (uid !== undefined && uid !== null && String(uid).trim()) uids.add(String(uid).trim());
    const h = typeof a?.substack_byline_handle === "string" ? a.substack_byline_handle.trim().toLowerCase() : "";
    if (h) handles.add(h);
  }
  if (uids.size === 1) return `substack:uid:${[...uids][0]}`;
  if (uids.size > 1) return null;
  if (handles.size === 1) return `substack:handle:${[...handles][0]}`;
  return null;
}

// A publication can lack a platform UID even though its own author archive was
// independently corroborated from the writer's About page. Neither the slug nor
// a publisher binding alone proves identity. Require agreement on the exact
// archive, a unique immutable writer UID and multiple solo-byline works.
function corroboratesPublisherRecord(
  writer: AuthorRegistryRecord,
  publisher: AuthorRegistryRecord,
  personKey: string
): boolean {
  if (writer.identity_conflict || publisher.identity_conflict ||
      !/^substack:uid:\d+$/.test(personKey) || derivePlatformPersonKey(writer) !== personKey ||
      publisher.articles.some((a) => a.substack_user_id || a.substack_byline_handle)) return false;
  const domain = normalizeRegistryDomain(publisher.domain);
  const name = normalizeAuthorKeyName(publisher.display_name);
  if (!domain || domain === normalizeRegistryDomain(writer.domain) || !name ||
      normalizeAuthorKeyName(writer.display_name) !== name) return false;
  if (!writer.articles.some((article) =>
    `substack:uid:${article.substack_user_id}` === personKey &&
    normalizeAuthorKeyName(article.author_name) === name &&
    normalizeRegistryDomain(article.evidence_url) === normalizeRegistryDomain(writer.domain))) return false;
  const a = strongIdentityValues(canonicalSameAsSet(writer.same_as));
  const b = strongIdentityValues(canonicalSameAsSet(publisher.same_as));
  if (disjointNonEmptySets(a.wikidata, b.wikidata) || disjointNonEmptySets(a.x, b.x)) return false;
  const archive = canonicalizeIdentityUrl(publisher.profile_url);
  if (!archive || normalizeRegistryDomain(archive) !== domain ||
      !isExactAuthorSlugIdentityUrl(archive, publisher.display_name)) return false;
  const hasEdge = (record: AuthorRegistryRecord, source: string) =>
    record.cross_platform_evidence?.some((edge) =>
      edge.corroborated === true && edge.claim_source === source &&
      normalizeRegistryDomain(edge.publisher_domain) === domain &&
      canonicalizeIdentityUrl(edge.corroboration_url) === archive);
  if (!hasEdge(writer, "author_owned_about") || !hasEdge(publisher, "primary_publisher_adapter")) return false;

  const soloWorks = (record: AuthorRegistryRecord) => new Set(record.articles
    .filter((article) => article.byline_authors?.length === 1 &&
      normalizeAuthorKeyName(article.byline_authors[0]) === name &&
      normalizeRegistryDomain(article.url) === domain &&
      // Structured adapters store the exact contributor archive as the
      // source. An explicit conflicting work URL must never fall back to it.
      (article.evidence_url
        ? normalizeRegistryDomain(article.evidence_url) === domain
        : article.kind_authoritative === true && canonicalizeIdentityUrl(article.evidence_source_url) === archive))
    .map((article) => canonicalizeArticleUrlForDedup(article.url)).filter(Boolean));
  const known = soloWorks(writer);
  let shared = 0;
  for (const url of soloWorks(publisher)) {
    if (known.has(url) && ++shared >= 2) return true;
  }
  return false;
}

function canonicalWorkKey(article: { content_kind?: string | null; url?: string | null; title?: string | null }): string {
  return `${(article.content_kind || "article").toLowerCase()}::${(article.url || "").trim().toLowerCase()}::${(article.title || "").trim().toLowerCase()}`;
}

async function computeWorksSnapshotHash(
  articles: ReadonlyArray<{ content_kind?: string | null; url?: string | null; title?: string | null }>
): Promise<string> {
  const fingerprint = articles.map(canonicalWorkKey).sort().join("\n");
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(fingerprint));
  return Array.from(new Uint8Array(digest).slice(0, 16))
    .map((byte) => byte.toString(16).padStart(2, "0"))
    .join("");
}

function strongReconciliationUrlsForRecord(record: Pick<AuthorRegistryRecord, "same_as" | "domain" | "is_personal_site">): string[] {
  const cleanDomain = normalizeRegistryDomain(record.domain);
  const publisherDomains = new Set(record.is_personal_site === true || !cleanDomain ? [] : [cleanDomain]);
  const filtered = filterCanonicalSameAsUrls(record.same_as, cleanDomain, record.is_personal_site)
    .filter((url) => isStrongPersonalIdentityUrl(url, publisherDomains));
  return sortSameAsByIdentityStrength(filtered);
}

function canSafelyReconcileRecords(
  winner: AuthorRegistryRecord,
  incoming: AuthorRegistryRecord,
  matchKey?: string
): boolean {
  if (
    winner.display_name &&
    incoming.display_name &&
    registryNamesConflict(winner.display_name, incoming.display_name)
  ) {
    return false;
  }
  const sameAsWinner = canonicalSameAsSet(winner.same_as);
  const sameAsIncoming = canonicalSameAsSet(incoming.same_as);
  if (strongIdentityConflict(sameAsWinner, sameAsIncoming)) {
    return false;
  }
  const winnerPersonKey = derivePlatformPersonKey(winner);
  const incomingPersonKey = derivePlatformPersonKey(incoming);
  if (winnerPersonKey && incomingPersonKey && winnerPersonKey !== incomingPersonKey) {
    return false;
  }
  if (matchKey) {
    const combinedPublisherDomains = new Set<string>();
    const winnerDomain = normalizeRegistryDomain(winner.domain);
    const incomingDomain = normalizeRegistryDomain(incoming.domain);
    if (winner.is_personal_site !== true && winnerDomain) combinedPublisherDomains.add(winnerDomain);
    if (incoming.is_personal_site !== true && incomingDomain) combinedPublisherDomains.add(incomingDomain);
    if (!isStrongPersonalIdentityUrl(matchKey, combinedPublisherDomains)) {
      return false;
    }
  }
  return true;
}

async function resolvePublisherEdgeWinnerId(
  bucket: R2Bucket,
  edgeKey: string,
  record: AuthorRegistryRecord,
  options: {
    allowCorroboratedPublisherUpgrade?: boolean;
    edgeDomain?: string;
    publisherKeys?: Array<{ domain: string; authorName: string }>;
  } = {}
): Promise<string> {
  const edgeObj = await bucket.get(edgeKey);
  const edgePtr = edgeObj ? ((await edgeObj.json()) as { author_id?: string }) : null;
  const personKey = derivePlatformPersonKey(record);
  const ownLower = record.author_id.toLowerCase();
  const basePrefix = edgeKey.replace(/\.json$/, "");

  if (personKey) {
    const encodedKey = personKey.replace(/[^a-z0-9:-]/gi, "_").slice(0, 80);
    const samePersonList = await bucket.list({ prefix: `${basePrefix}__pk_${encodedKey}__aid_` });
    for (const obj of samePersonList?.objects || []) {
      const bindingObj = await bucket.get(obj.key);
      if (!bindingObj) continue;
      const keyedPtr = (await bindingObj.json()) as { author_id?: string };
      const candidate = typeof keyedPtr.author_id === "string" ? keyedPtr.author_id.trim().toLowerCase() : "";
      if (candidate && candidate !== ownLower) return candidate;
    }
    const keyedList = await bucket.list({ prefix: `${basePrefix}__pk_` });
    if ((keyedList?.objects || []).length > 0) {
      return "";
    }
    return edgePtr && typeof edgePtr.author_id === "string" ? edgePtr.author_id.trim().toLowerCase() : "";
  }

  const keyedList = await bucket.list({ prefix: `${basePrefix}__pk_` });
  if (options.allowCorroboratedPublisherUpgrade && !keyedList.truncated && keyedList.objects.length === 1) {
    const binding = await bucket.get(keyedList.objects[0].key);
    const ptr = (await binding?.json()) as { author_id?: string; platform_person_key?: string } | undefined;
    if (ptr?.author_id && ptr.platform_person_key) {
      const writer = await readRecordOrAliasById(bucket, ptr.author_id);
      if (writer && corroboratesPublisherRecord(writer, record, ptr.platform_person_key)) {
        if (options.edgeDomain && options.publisherKeys) {
          options.publisherKeys.push({ domain: options.edgeDomain, authorName: record.display_name });
        }
        return writer.author_id.toLowerCase();
      }
    }
    return "";
  }
  if (!keyedList.truncated && keyedList.objects.length === 0) {
    return edgePtr && typeof edgePtr.author_id === "string" ? edgePtr.author_id.trim().toLowerCase() : "";
  }
  return "";
}

export async function saveAuthorRegistryRecord(
  env: AuthorRegistryEnv | undefined,
  record: AuthorRegistryRecord,
  options: {
    ctx?: Pick<ExecutionContext, "waitUntil">;
    extraCompositeKeys?: Array<{ domain: string; authorName: string }>;
    aliasAuthorIds?: string[];
  } = {}
): Promise<AuthorRegistryRecord> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) return record;

  // Verified social profile anchors from CORROBORATED non-post cross-platform evidence
  // (never uncorroborated edges, never social post URLs, never bare publisher links,
  // and never unanchored cross-domain `social_bio` guesses whose publisher_domain and
  // handle do not belong to `record.domain`) are indexed into same_as.
  const recordCleanDomain = normalizeRegistryDomain(record.domain);
  const evidenceAnchors = (record.cross_platform_evidence || [])
    .filter((edge) => {
      if (edge?.corroborated !== true || edge.kind === "social_post_link") return false;
      if (edge.kind === "social_bio") {
        const edgeDomain = normalizeRegistryDomain(edge.publisher_domain);
        const domainMatches = Boolean(
          recordCleanDomain &&
            edgeDomain &&
            (edgeDomain === recordCleanDomain ||
              edgeDomain.endsWith(`.${recordCleanDomain}`) ||
              recordCleanDomain.endsWith(`.${edgeDomain}`))
        );
        const bskyMatch = /^https?:\/\/(?:www\.)?bsky\.app\/profile\/([a-z0-9._:-]+)\/?$/i.exec(
          String(edge.claim_source || "").trim()
        );
        const handle = bskyMatch ? bskyMatch[1].toLowerCase() : "";
        const handleMatchesDomain = Boolean(
          recordCleanDomain &&
            handle &&
            !isSharedHostingApexHost(recordCleanDomain) &&
            (handle === recordCleanDomain || handle.endsWith(`.${recordCleanDomain}`))
        );
        return domainMatches || handleMatchesDomain;
      }
      return true;
    })
    .map((edge) => canonicalizeIdentityUrl(edge.claim_source))
    .filter((url): url is string => Boolean(url && isVerifiedSocialProfileAnchorUrl(url)));
  if (evidenceAnchors.length > 0) {
    record = {
      ...record,
      same_as: Array.from(new Set([...(record.same_as || []), ...evidenceAnchors])).slice(0, 20),
    };
  }

  const { record: healedRecord } = healAuthorRegistryRecord(record);
  const { fetchedPageUrls, nextArchiveUrls } = mergePaginationLedgers({
    existingFetched: healedRecord.fetched_page_urls,
    existingNext: healedRecord.next_archive_urls,
  });
  const normalizedRecord: AuthorRegistryRecord = {
    ...healedRecord,
    articles: healedRecord.articles.slice(0, MAX_PERSISTED_AUTHOR_ARTICLES),
    article_count: healedRecord.article_count,
    fetched_page_urls: fetchedPageUrls,
    next_archive_urls: nextArchiveUrls,
  };

  // Cross-id identity reconciliation BEFORE writing: a verified strong same_as anchor
  // (Wikidata QID, Wikipedia, verified social/platform profile, or verified personal site)
  // or corroborated publisher edge pointing to a compatible live author unifies both records
  // under the pre-existing canonical author_id while refusing any name or strong-ID conflict.
  let reconciledRecord = normalizedRecord;
  const loserAliasIds: string[] = [...(options.aliasAuthorIds || [])];
  const publisherKeys: Array<{ domain: string; authorName: string }> = [];
  const incomingWinnerIds = new Set<string>();
  try {
    const edgeDomain = normalizeRegistryDomain(normalizedRecord.domain || "");
    const edgeSlug = normalizeAuthorKeySlug(normalizedRecord.display_name || normalizedRecord.normalized_name || "");
    if (edgeDomain && edgeSlug) {
      const edgeKey = `authors/by-publisher-edge/${edgeDomain}/${edgeSlug}.json`;
      const edgeWinnerId = await resolvePublisherEdgeWinnerId(bucket, edgeKey, normalizedRecord, {
        allowCorroboratedPublisherUpgrade: true,
        edgeDomain,
        publisherKeys,
      });
      if (edgeWinnerId && edgeWinnerId !== normalizedRecord.author_id.toLowerCase()) {
        const winnerObj = await bucket.get(authorRegistryByIdKey(edgeWinnerId));
        if (winnerObj) {
          const winnerParsed = (await winnerObj.json()) as Partial<AuthorRegistryRecord> & { alias_of?: string };
          if (winnerParsed && typeof winnerParsed.alias_of !== "string" && typeof winnerParsed.author_id === "string") {
            incomingWinnerIds.add(edgeWinnerId);
          }
        }
      }
    }

    const incomingSameAs = strongReconciliationUrlsForRecord(normalizedRecord);
    const tryMergeIntoWinner = async (winnerId: string, matchKey?: string): Promise<boolean> => {
      if (!winnerId || winnerId === normalizedRecord.author_id.toLowerCase()) return false;
      const winnerRecord = await readIndexedAuthor(bucket, winnerId, matchKey);
      if (!winnerRecord || winnerRecord.author_id.toLowerCase() === normalizedRecord.author_id.toLowerCase()) {
        return false;
      }
      if (!canSafelyReconcileRecords(winnerRecord, normalizedRecord, matchKey)) {
        return false;
      }
      reconciledRecord = mergeAuthorRecordsForReconciliation(winnerRecord, normalizedRecord);
      if (!loserAliasIds.includes(normalizedRecord.author_id.toLowerCase())) {
        loserAliasIds.push(normalizedRecord.author_id.toLowerCase());
      }
      if (edgeDomain && normalizedRecord.display_name) {
        publisherKeys.push({ domain: edgeDomain, authorName: normalizedRecord.display_name });
      }
      return true;
    };

    for (const edgeWinnerId of incomingWinnerIds) {
      if (await tryMergeIntoWinner(edgeWinnerId)) break;
    }
    for (const canonicalUrl of incomingSameAs.slice(0, 12)) {
      if (reconciledRecord !== normalizedRecord) break;
      const canonUrl = identityUrlMatchKey(canonicalUrl) || canonicalUrl;
      const idxKey = await authorRegistrySameAsKey(canonUrl);
      const ptrObj = await bucket.get(idxKey);
      if (!ptrObj) continue;
      const ptr = (await ptrObj.json()) as { author_id?: string };
      const hitId = typeof ptr.author_id === "string" ? ptr.author_id.trim().toLowerCase() : "";
      if (!hitId || hitId === normalizedRecord.author_id.toLowerCase()) continue;
      if (await tryMergeIntoWinner(hitId, canonUrl)) break;
    }

    // Reverse arrival order: the publisher profile was saved before the
    // independent writer. Preserve the UID-bearing home record in both orders.
    const writerKey = derivePlatformPersonKey(normalizedRecord);
    if (reconciledRecord === normalizedRecord && writerKey?.startsWith("substack:uid:")) {
      for (const claim of (normalizedRecord.cross_platform_evidence || []).slice(0, 8)) {
        if (!claim.corroborated || claim.claim_source !== "author_owned_about") continue;
        const domain = normalizeRegistryDomain(claim.publisher_domain);
        const prefix = `authors/by-publisher-edge/${domain}/${edgeSlug}`;
        const object = await bucket.get(`${prefix}.json`);
        const pointer = (await object?.json()) as { author_id?: string } | undefined;
        if (!pointer?.author_id || pointer.author_id === normalizedRecord.author_id) continue;
        const existing = await bucket.list({ prefix: `${prefix}__pk_`, limit: 2 });
        if (existing.truncated || existing.objects.some(({ key }) =>
          !key.endsWith(`__pk_${writerKey}__aid_${normalizedRecord.author_id}.json`))) continue;
        const publisher = await readRecordOrAliasById(bucket, pointer.author_id);
        if (!publisher || publisher.author_id !== pointer.author_id ||
            normalizeRegistryDomain(publisher.domain) !== domain ||
            !corroboratesPublisherRecord(normalizedRecord, publisher, writerKey)) continue;
        reconciledRecord = mergeAuthorRecordsForReconciliation(reconciledRecord, publisher);
        loserAliasIds.push(publisher.author_id);
        publisherKeys.push({ domain, authorName: publisher.display_name });
      }
    }
  } catch {
    // Reconciliation failure must never block persistence; the record writes under its own
    // id and converges on the next verified save.
  }

  const { record: finalRecord } = healAuthorRegistryRecord(reconciledRecord);
  finalRecord.works_snapshot_hash = await computeWorksSnapshotHash(finalRecord.articles);

  let reconcileRevision = typeof finalRecord.works_reconcile_revision === "number" ? finalRecord.works_reconcile_revision : 0;
  if (typeof record.works_reconcile_revision === "number" && record.works_reconcile_revision > reconcileRevision) {
    reconcileRevision = record.works_reconcile_revision;
  }
  try {
    const existingObject = await bucket.get(authorRegistryByIdKey(finalRecord.author_id));
    if (existingObject) {
      const existing = (await existingObject.json()) as AuthorRegistryRecord;
      const existingKeys = new Set((existing.articles || []).map(canonicalWorkKey));
      const newKeys = new Set(finalRecord.articles.map(canonicalWorkKey));
      let disappeared = 0;
      for (const key of existingKeys) {
        if (!newKeys.has(key)) disappeared += 1;
      }
      if (typeof existing.works_reconcile_revision === "number" && existing.works_reconcile_revision > reconcileRevision) {
        reconcileRevision = existing.works_reconcile_revision;
      }
      if (disappeared > 0) {
        reconcileRevision += 1;
      }
    }
  } catch {
    // Revision continuity failure must never block persistence.
  }
  finalRecord.works_reconcile_revision = reconcileRevision;

  const serialized = JSON.stringify(finalRecord);
  const summarySerialized = JSON.stringify(buildAuthorCardSummaryObject(finalRecord));
  const jsonMeta = { httpMetadata: { contentType: "application/json; charset=utf-8" } };
  const writes: Array<Promise<unknown>> = [];

  const pushCompositeWithSummary = (compositeKey: string): void => {
    writes.push(bucket.put(compositeKey, serialized, jsonMeta));
    const summaryKey = authorSummaryKeyForCompositeKey(compositeKey);
    if (summaryKey) {
      writes.push(bucket.put(summaryKey, summarySerialized, jsonMeta));
    }
  };

  // 1. Canonical by-id record (stable winner id after reconciliation)
  writes.push(bucket.put(authorRegistryByIdKey(finalRecord.author_id), serialized, jsonMeta));

  // 2. Primary composite key (`authors/by-key/<domain>::<normalized_name>.json` + compact `by-summary`)
  const primaryCompositeKey = authorRegistryByCompositeKey(
    finalRecord.domain,
    finalRecord.normalized_name || finalRecord.display_name
  );
  const writtenCompositeKeys = new Set<string>([primaryCompositeKey]);
  pushCompositeWithSummary(primaryCompositeKey);

  // 3. Extra composite keys (e.g. caller requested domain/name alias or X handle)
  for (const extra of [...(options.extraCompositeKeys || []), ...publisherKeys]) {
    const extraDomain = normalizeRegistryDomain(extra.domain);
    const cleanExtraAuthor = sanitizeAuthorDisplayName(extra.authorName, extraDomain) || extra.authorName;
    const extraSlug = normalizeAuthorKeySlug(cleanExtraAuthor);
    if (!extraDomain || !extraSlug) continue;
    const extraKey = authorRegistryByCompositeKey(extraDomain, cleanExtraAuthor);
    if (writtenCompositeKeys.has(extraKey)) continue;
    writtenCompositeKeys.add(extraKey);
    pushCompositeWithSummary(extraKey);
  }

  // 4. Bare personal-site key ONLY when explicitly verified as personal site (NEVER for multi-author or shared UGC apex hosts!)
  const bareSiteKeySuppressed = isSharedHostingApexHost(finalRecord.domain);
  if (finalRecord.is_personal_site === true && !bareSiteKeySuppressed) {
    const siteKey = authorRegistryPersonalSiteKey(finalRecord.domain);
    if (!writtenCompositeKeys.has(siteKey)) {
      pushCompositeWithSummary(siteKey);
    }
  }

  // 5. Alias ID pointers (so pre-enrichment composite author_ids seamlessly resolve to canonical ID)
  for (const aliasId of loserAliasIds) {
    const cleanAlias = aliasId.trim().toLowerCase();
    if (!cleanAlias || cleanAlias === finalRecord.author_id.toLowerCase()) continue;
    const aliasPayload: AuthorIdAliasPointer = {
      alias_of: finalRecord.author_id,
      updated_at: finalRecord.updated_at,
    };
    writes.push(bucket.put(authorRegistryByIdKey(cleanAlias), JSON.stringify(aliasPayload), jsonMeta));
  }

  // 5b. Corroborated publisher-edge reverse pointers
  for (const edge of finalRecord.cross_platform_evidence || []) {
    if (!edge || edge.corroborated !== true) continue;
    const edgeDomain = normalizeRegistryDomain(edge.publisher_domain || "");
    const edgeSlug = normalizeAuthorKeySlug(finalRecord.display_name || finalRecord.normalized_name || "");
    if (!edgeDomain || !edgeSlug) continue;
    const edgeKey = `authors/by-publisher-edge/${edgeDomain}/${edgeSlug}.json`;
    const personKey = derivePlatformPersonKey(finalRecord);
    if (personKey) {
      const encodedKey = personKey.replace(/[^a-z0-9:-]/gi, "_").slice(0, 80);
      const encodedAid = finalRecord.author_id.toLowerCase().replace(/[^a-z0-9-]/gi, "_").slice(0, 64);
      writes.push(
        bucket.put(
          `${edgeKey.replace(/\.json$/, "")}__pk_${encodedKey}__aid_${encodedAid}.json`,
          JSON.stringify({ author_id: finalRecord.author_id, updated_at: finalRecord.updated_at, platform_person_key: personKey }),
          jsonMeta
        )
      );
    } else {
      writes.push(
        bucket.put(
          edgeKey,
          JSON.stringify({ author_id: finalRecord.author_id, updated_at: finalRecord.updated_at }),
          jsonMeta
        )
      );
    }
  }

  // 6. Canonical same_as reverse pointers — prioritized by identity strength so Wikidata QIDs
  // and verified handles are always indexed first and never truncated by alphabetical order.
  const canonicalSameAs = sortSameAsByIdentityStrength(
    filterCanonicalSameAsUrls(
      finalRecord.same_as,
      finalRecord.domain,
      finalRecord.is_personal_site
    )
  );
  for (const canonicalUrl of canonicalSameAs.slice(0, 12)) {
    const canonUrl = identityUrlMatchKey(canonicalUrl) || canonicalUrl;
    if (isSharedHostingApexHost(canonUrl) && new URL(canonUrl).pathname.replace(/\/+$/, "") === "") {
      continue;
    }
    const idxKey = await authorRegistrySameAsKey(canonUrl);
    const ptr: SameAsIndexPointer = {
      author_id: finalRecord.author_id,
      updated_at: finalRecord.updated_at,
    };
    writes.push(bucket.put(idxKey, JSON.stringify(ptr), jsonMeta));
  }

  await Promise.all(writes);
  invalidateAuthorCardSummaryCache(bucket, writtenCompositeKeys);
  await new Promise((resolve) => setTimeout(resolve, 0));

  // Post-write read-back reconciliation for concurrent first-seed races.
  try {
    const checkKeys: Array<{ idxKey: string; matchKey?: string }> = [];
    for (const canonicalUrl of strongReconciliationUrlsForRecord(finalRecord).slice(0, 12)) {
      const canonUrl = identityUrlMatchKey(canonicalUrl) || canonicalUrl;
      checkKeys.push({ idxKey: await authorRegistrySameAsKey(canonUrl), matchKey: canonUrl });
    }
    const rbEdgeDomain = normalizeRegistryDomain(finalRecord.domain || "");
    const rbEdgeSlug = normalizeAuthorKeySlug(finalRecord.display_name || finalRecord.normalized_name || "");
    if (rbEdgeDomain && rbEdgeSlug) {
      checkKeys.push({ idxKey: `authors/by-publisher-edge/${rbEdgeDomain}/${rbEdgeSlug}.json` });
    }
    for (const { idxKey, matchKey } of checkKeys) {
      let otherId = "";
      if (!matchKey) {
        otherId = await resolvePublisherEdgeWinnerId(bucket, idxKey, finalRecord);
      } else {
        const ptrObj = await bucket.get(idxKey);
        if (!ptrObj) continue;
        const ptr = (await ptrObj.json()) as { author_id?: string };
        otherId = typeof ptr.author_id === "string" ? ptr.author_id.trim().toLowerCase() : "";
      }
      if (!otherId || otherId === finalRecord.author_id.toLowerCase()) continue;
      const winnerRecord = await readIndexedAuthor(bucket, otherId, matchKey);
      if (!winnerRecord) continue;
      otherId = winnerRecord.author_id.toLowerCase();
      if (otherId === finalRecord.author_id.toLowerCase()) continue;
      if (!canSafelyReconcileRecords(winnerRecord, finalRecord, matchKey)) continue;
      if (finalRecord.author_id.toLowerCase() < otherId) continue;

      const mergedWinner = {
        ...mergeAuthorRecordsForReconciliation(winnerRecord, finalRecord),
        updated_at: finalRecord.updated_at,
      };
      mergedWinner.works_snapshot_hash = await computeWorksSnapshotHash(mergedWinner.articles);
      const priorKeys = new Set((winnerRecord.articles || []).map(canonicalWorkKey));
      const finalKeys = new Set(mergedWinner.articles.map(canonicalWorkKey));
      let destructive = false;
      for (const key of priorKeys) if (!finalKeys.has(key)) { destructive = true; break; }
      const baseRev = Math.max(
        typeof winnerRecord.works_reconcile_revision === "number" ? winnerRecord.works_reconcile_revision : 0,
        typeof finalRecord.works_reconcile_revision === "number" ? finalRecord.works_reconcile_revision : 0
      );
      mergedWinner.works_reconcile_revision = destructive ? baseRev + 1 : baseRev;

      const winnerSerialized = JSON.stringify(mergedWinner);
      const winnerSummarySerialized = JSON.stringify(buildAuthorCardSummaryObject(mergedWinner));
      const tombstone = JSON.stringify({ alias_of: mergedWinner.author_id, updated_at: finalRecord.updated_at } satisfies AuthorIdAliasPointer);
      const convergeWrites: Array<Promise<unknown>> = [
        bucket.put(authorRegistryByIdKey(mergedWinner.author_id), winnerSerialized, jsonMeta),
        bucket.put(authorRegistryByIdKey(finalRecord.author_id), tombstone, jsonMeta),
      ];
      for (const compositeKey of writtenCompositeKeys) {
        convergeWrites.push(bucket.put(compositeKey, winnerSerialized, jsonMeta));
        const summaryKey = authorSummaryKeyForCompositeKey(compositeKey);
        if (summaryKey) {
          convergeWrites.push(bucket.put(summaryKey, winnerSummarySerialized, jsonMeta));
        }
      }
      await Promise.all(convergeWrites);
      invalidateAuthorCardSummaryCache(bucket, writtenCompositeKeys);
      return mergedWinner;
    }
  } catch {
    // Read-back reconciliation failure is non-fatal.
  }
  return finalRecord;
}

// ============================================================================
// R2 Avatar Mirror / CDN (`authors/avatars/<sha256>.<ext>`)
// ============================================================================

export function detectImageMagicBytes(
  bytes: Uint8Array
): { ext: "jpg" | "png" | "gif" | "webp" | "avif"; contentType: string } | null {
  if (bytes.byteLength < 12) return null;

  // JPEG: FF D8 FF
  if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
    return { ext: "jpg", contentType: "image/jpeg" };
  }
  // PNG: 89 50 4E 47 0D 0A 1A 0A
  if (
    bytes[0] === 0x89 &&
    bytes[1] === 0x50 &&
    bytes[2] === 0x4e &&
    bytes[3] === 0x47 &&
    bytes[4] === 0x0d &&
    bytes[5] === 0x0a &&
    bytes[6] === 0x1a &&
    bytes[7] === 0x0a
  ) {
    return { ext: "png", contentType: "image/png" };
  }
  // GIF: GIF87a or GIF89a
  if (
    bytes[0] === 0x47 &&
    bytes[1] === 0x49 &&
    bytes[2] === 0x46 &&
    bytes[3] === 0x38 &&
    (bytes[4] === 0x37 || bytes[4] === 0x39) &&
    bytes[5] === 0x61
  ) {
    return { ext: "gif", contentType: "image/gif" };
  }
  // WebP: RIFF....WEBP
  if (
    bytes[0] === 0x52 &&
    bytes[1] === 0x49 &&
    bytes[2] === 0x46 &&
    bytes[3] === 0x46 &&
    bytes[8] === 0x57 &&
    bytes[9] === 0x45 &&
    bytes[10] === 0x42 &&
    bytes[11] === 0x50
  ) {
    return { ext: "webp", contentType: "image/webp" };
  }
  // AVIF: ....ftypavif or ....ftypavis
  if (
    bytes[4] === 0x66 &&
    bytes[5] === 0x74 &&
    bytes[6] === 0x79 &&
    bytes[7] === 0x70 &&
    bytes[8] === 0x61 &&
    bytes[9] === 0x76 &&
    bytes[10] === 0x69 &&
    (bytes[11] === 0x66 || bytes[11] === 0x73)
  ) {
    return { ext: "avif", contentType: "image/avif" };
  }

  return null;
}

function contentTypeForAvatarExt(ext: string): string {
  switch (ext.toLowerCase()) {
    case "png":
      return "image/png";
    case "webp":
      return "image/webp";
    case "gif":
      return "image/gif";
    case "avif":
      return "image/avif";
    default:
      return "image/jpeg";
  }
}

async function readBoundedImageBuffer(
  resp: Response,
  maxBytes: number
): Promise<{ ok: true; bytes: Uint8Array } | { ok: false; byteLength: number; reason: "empty_body" | "exceeds_max_bytes" }> {
  const body = resp.body;
  if (!body || typeof body.getReader !== "function") {
    const buf = await resp.arrayBuffer();
    if (buf.byteLength === 0) return { ok: false, byteLength: 0, reason: "empty_body" };
    if (buf.byteLength > maxBytes) return { ok: false, byteLength: buf.byteLength, reason: "exceeds_max_bytes" };
    return { ok: true, bytes: new Uint8Array(buf) };
  }
  const reader = body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done || !value) break;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel().catch(() => {});
        return { ok: false, byteLength: total, reason: "exceeds_max_bytes" };
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  if (total === 0) return { ok: false, byteLength: 0, reason: "empty_body" };
  const merged = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return { ok: true, bytes: merged };
}

/**
 * Downloads, validates (SSRF + manual redirects + Content-Type + magic bytes + <= 2MB cap),
 * and mirrors an author portrait into R2 at `authors/avatars/<sha256>.<ext>`.
 */
export async function mirrorAuthorAvatarToR2(
  env: AuthorRegistryEnv | undefined,
  avatarUrl: string | null | undefined,
  options: { timeoutMs?: number } = {}
): Promise<AvatarMirrorResult> {
  const bucket = env?.CONTENT_BUCKET;
  const cleanUrl = (avatarUrl || "").trim();
  if (!bucket || !cleanUrl || (!cleanUrl.startsWith("http://") && !cleanUrl.startsWith("https://"))) {
    return {
      mirrored: false,
      r2Key: null,
      avatarKey: null,
      contentType: null,
      byteLength: 0,
      reason: !bucket ? "no_bucket" : "invalid_url",
    };
  }

  const initialValidation = validateSafePublicHttpUrl(cleanUrl);
  if (!initialValidation.ok) {
    return {
      mirrored: false,
      r2Key: null,
      avatarKey: null,
      contentType: null,
      byteLength: 0,
      reason: "unsafe_url",
    };
  }

  const hash = await sha256Hex(cleanUrl);
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), options.timeoutMs ?? AVATAR_FETCH_TIMEOUT_MS);

  try {
    let currentUrl = initialValidation.url.toString();
    let resp: Response | null = null;
    for (let hop = 0; hop < 4; hop += 1) {
      const checked = validateSafePublicHttpUrl(currentUrl);
      if (!checked.ok) {
        return {
          mirrored: false,
          r2Key: null,
          avatarKey: null,
          contentType: null,
          byteLength: 0,
          reason: "unsafe_url",
        };
      }
      currentUrl = checked.url.toString();
      const candidateResp = await authorFetch(currentUrl, {
        method: "GET",
        redirect: "manual",
        signal: controller.signal,
        headers: {
          "User-Agent": USER_AGENT,
          Accept: "image/avif,image/webp,image/png,image/jpeg,image/gif;q=0.9,*/*;q=0.1",
        },
      });
      if (candidateResp.status >= 300 && candidateResp.status < 400) {
        const location = candidateResp.headers.get("location");
        await candidateResp.body?.cancel().catch(() => {});
        if (!location) {
          return {
            mirrored: false,
            r2Key: null,
            avatarKey: null,
            contentType: null,
            byteLength: 0,
            reason: `http_${candidateResp.status}`,
          };
        }
        const redirected = validateSafePublicHttpUrl(location, currentUrl);
        if (!redirected.ok) {
          return {
            mirrored: false,
            r2Key: null,
            avatarKey: null,
            contentType: null,
            byteLength: 0,
            reason: "unsafe_url",
          };
        }
        currentUrl = redirected.url.toString();
        continue;
      }
      resp = candidateResp;
      break;
    }

    if (!resp) {
      return {
        mirrored: false,
        r2Key: null,
        avatarKey: null,
        contentType: null,
        byteLength: 0,
        reason: "too_many_redirects",
      };
    }

    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      return {
        mirrored: false,
        r2Key: null,
        avatarKey: null,
        contentType: null,
        byteLength: 0,
        reason: `http_${resp.status}`,
      };
    }

    const headerType = (resp.headers.get("content-type") || "").toLowerCase().split(";")[0].trim();
    if (!headerType.startsWith("image/") || headerType === "image/svg+xml") {
      await resp.body?.cancel().catch(() => {});
      return {
        mirrored: false,
        r2Key: null,
        avatarKey: null,
        contentType: headerType || null,
        byteLength: 0,
        reason: "invalid_content_type",
      };
    }

    const declaredLength = Number.parseInt(resp.headers.get("content-length") || "", 10);
    if (Number.isFinite(declaredLength) && declaredLength > AUTHOR_AVATAR_MAX_BYTES) {
      await resp.body?.cancel().catch(() => {});
      return {
        mirrored: false,
        r2Key: null,
        avatarKey: null,
        contentType: headerType,
        byteLength: declaredLength,
        reason: "exceeds_max_bytes",
      };
    }

    const bounded = await readBoundedImageBuffer(resp, AUTHOR_AVATAR_MAX_BYTES);
    if (!bounded.ok) {
      return {
        mirrored: false,
        r2Key: null,
        avatarKey: null,
        contentType: headerType,
        byteLength: bounded.byteLength,
        reason: bounded.reason,
      };
    }
    const imageBytes = bounded.bytes;

    const detected = detectImageMagicBytes(imageBytes);
    if (!detected) {
      return {
        mirrored: false,
        r2Key: null,
        avatarKey: null,
        contentType: headerType,
        byteLength: imageBytes.byteLength,
        reason: "invalid_magic_bytes",
      };
    }

    const avatarKey = `${hash}.${detected.ext}`;
    const r2Key = `authors/avatars/${avatarKey}`;

    await bucket.put(r2Key, imageBytes, {
      httpMetadata: {
        contentType: detected.contentType,
        cacheControl: AUTHOR_AVATAR_CACHE_CONTROL,
      },
      customMetadata: {
        sourceUrl: cleanUrl.slice(0, 500),
      },
    });

    return {
      mirrored: true,
      r2Key,
      avatarKey,
      contentType: detected.contentType,
      byteLength: imageBytes.byteLength,
    };
  } catch (err) {
    return {
      mirrored: false,
      r2Key: null,
      avatarKey: null,
      contentType: null,
      byteLength: 0,
      reason: err instanceof Error ? err.message.slice(0, 120) : "mirror_error",
    };
  } finally {
    clearTimeout(timer);
  }
}

/**
 * HTTP handler for `GET /v1/authors/avatar/:key` (and `HEAD`).
 * Serves R2-mirrored author portraits with strict key validation and 7-day immutable caching.
 */
export async function handleAuthorAvatarServe(
  request: Request,
  rawKey: string,
  env?: AuthorRegistryEnv
): Promise<Response> {
  if (request.method !== "GET" && request.method !== "HEAD") {
    return Response.json(
      { code: "METHOD_NOT_ALLOWED", message: "Use GET or HEAD /v1/authors/avatar/:key" },
      { status: 405, headers: { Allow: "GET, HEAD" } }
    );
  }

  const cleanKey = decodeURIComponent(rawKey || "").trim().toLowerCase();
  if (!VALID_AVATAR_KEY_RE.test(cleanKey)) {
    return Response.json(
      { code: "INVALID_AVATAR_KEY", message: "Malformed avatar key." },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }

  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) {
    return Response.json(
      { code: "AVATAR_STORAGE_UNAVAILABLE", message: "Avatar storage is unavailable." },
      { status: 503, headers: { "Cache-Control": "no-store" } }
    );
  }

  const r2Key = `authors/avatars/${cleanKey}`;
  const etag = `"${cleanKey}"`;
  const ifNoneMatch = request.headers.get("If-None-Match");
  const ifNoneMatchMatched = Boolean(
    ifNoneMatch &&
      ifNoneMatch
        .split(",")
        .map((part) => part.trim())
        .some((tag) => tag === "*" || tag === etag || tag === `W/${etag}`)
  );
  const isHead = request.method === "HEAD";

  if (isHead || ifNoneMatchMatched) {
    let metaObj: { size?: number; httpMetadata?: { contentType?: string } } | null;
    if (typeof bucket.head === "function") {
      metaObj = (await bucket.head(r2Key)) as { size?: number; httpMetadata?: { contentType?: string } } | null;
    } else {
      const fallbackObj = await bucket.get(r2Key);
      if (fallbackObj?.body && typeof fallbackObj.body.cancel === "function") {
        await fallbackObj.body.cancel().catch(() => {});
      }
      metaObj = fallbackObj;
    }
    if (!metaObj) {
      return Response.json(
        { code: "AVATAR_NOT_FOUND", message: "Author avatar not found." },
        { status: 404, headers: { "Cache-Control": "no-store" } }
      );
    }
    const ext = cleanKey.split(".").pop() || "jpg";
    const contentType = metaObj.httpMetadata?.contentType || contentTypeForAvatarExt(ext);
    const headers = new Headers({
      "Content-Type": contentType,
      "Cache-Control": AUTHOR_AVATAR_CACHE_CONTROL,
      "X-Content-Type-Options": "nosniff",
      ETag: etag,
    });
    if (!ifNoneMatchMatched && typeof metaObj.size === "number" && metaObj.size > 0) {
      headers.set("Content-Length", String(metaObj.size));
    }
    return new Response(null, { status: ifNoneMatchMatched ? 304 : 200, headers });
  }

  const obj = await bucket.get(r2Key);
  if (!obj) {
    return Response.json(
      { code: "AVATAR_NOT_FOUND", message: "Author avatar not found." },
      { status: 404, headers: { "Cache-Control": "no-store" } }
    );
  }

  const ext = cleanKey.split(".").pop() || "jpg";
  const contentType = obj.httpMetadata?.contentType || contentTypeForAvatarExt(ext);
  const headers = new Headers({
    "Content-Type": contentType,
    "Cache-Control": AUTHOR_AVATAR_CACHE_CONTROL,
    "X-Content-Type-Options": "nosniff",
    ETag: etag,
  });
  if (typeof obj.size === "number" && obj.size > 0) {
    headers.set("Content-Length", String(obj.size));
  }

  if (obj.body) {
    return new Response(obj.body, { status: 200, headers });
  }
  const buf = await obj.arrayBuffer();
  return new Response(buf, { status: 200, headers });
}

// ============================================================================
// Jev Identity Disambiguation (`is_same_person`)
// ============================================================================

/**
 * Disambiguates two author candidate profiles with matching names across different domains
 * and zero overlapping `same_as` URLs via TypeSafe Jev (`typesafe/jev-1.14.0`).
 *
 * Fail-closed contract:
 *   - Returns `decision: "uncertain_keep_separate"` + `identityConflict: true` whenever Jev is
 *     unconfigured, fails, exceeds budget, or returns an ambiguous probability (0.25 < p < 0.80).
 */
export async function disambiguateAuthorIdentityWithJev(
  candidateA: AuthorIdentityCandidate,
  candidateB: AuthorIdentityCandidate,
  env?: AuthorRegistryEnv
): Promise<JevAuthorDisambiguationResult> {
  const nameCompatibility = registryNameCompatibility(candidateA.displayName, candidateB.displayName);
  if (nameCompatibility === "conflict") {
    return {
      decision: "different_person",
      identityConflict: false,
      confidence: 1.0,
      method: "name_mismatch",
    };
  }

  const sameAsA = canonicalSameAsSet(candidateA.sameAs);
  const sameAsB = canonicalSameAsSet(candidateB.sameAs);
  if (strongIdentityConflict(sameAsA, sameAsB)) {
    return {
      decision: "different_person",
      identityConflict: true,
      confidence: 1.0,
      method: "strong_identity_conflict",
    };
  }

  const publisherDomains = new Set(
    [
      ...(candidateA.isPersonalSite === true ? [] : [candidateA.domain]),
      ...(candidateB.isPersonalSite === true ? [] : [candidateB.domain]),
    ]
      .map((domain) => normalizeRegistryDomain(domain))
      .filter(Boolean)
  );
  let hasStrongOverlappingSameAs = false;
  for (const canonB of sameAsB) {
    if (sameAsA.has(canonB) && isStrongPersonalIdentityUrl(canonB, publisherDomains)) {
      hasStrongOverlappingSameAs = true;
      break;
    }
  }
  if (hasStrongOverlappingSameAs) {
    return {
      decision: "same_person",
      identityConflict: false,
      confidence: 1.0,
      method: "same_as_overlap",
    };
  }

  const domA = normalizeRegistryDomain(candidateA.domain);
  const domB = normalizeRegistryDomain(candidateB.domain);
  const hasConflictingSameDomainEvidence = (): boolean => {
    const valsA = strongIdentityValues(sameAsA);
    const valsB = strongIdentityValues(sameAsB);
    if (
      disjointNonEmptySets(valsA.x, valsB.x) ||
      disjointNonEmptySets(valsA.bsky, valsB.bsky) ||
      disjointNonEmptySets(valsA.github, valsB.github) ||
      disjointNonEmptySets(valsA.atProfiles, valsB.atProfiles)
    ) {
      return true;
    }
    const personalRoots = (urls: ReadonlySet<string>) =>
      new Set([...urls].filter((u) => isVerifiedPersonalSiteRootUrl(u, publisherDomains)));
    if (disjointNonEmptySets(personalRoots(sameAsA), personalRoots(sameAsB))) {
      return true;
    }
    const domainProfileUrls = (urls: ReadonlySet<string>) =>
      new Set(
        [...urls].filter((u) => {
          try {
            const parsed = new URL(u);
            return (
              normalizeRegistryDomain(parsed.hostname) === domA &&
              parsed.pathname.replace(/\/+$/, "").length > 0
            );
          } catch {
            return false;
          }
        })
      );
    return disjointNonEmptySets(domainProfileUrls(sameAsA), domainProfileUrls(sameAsB));
  };
  if (
    domA &&
    domB &&
    domA === domB &&
    nameCompatibility === "equivalent" &&
    !isSharedHostingApexHost(domA) &&
    !hasConflictingSameDomainEvidence()
  ) {
    return {
      decision: "same_person",
      identityConflict: false,
      confidence: 1.0,
      method: "same_domain_name",
    };
  }

  // Different domains, matching name, zero overlapping same_as -> consult Jev or fail closed!
  if (!isJevConfigured(env)) {
    return {
      decision: "uncertain_keep_separate",
      identityConflict: true,
      confidence: 0,
      method: "unconfigured_fail_closed",
    };
  }

  const state = {
    profile_a: {
      display_name: candidateA.displayName,
      domain: domA,
      bio: (candidateA.bio || "").slice(0, 300),
      same_as: (candidateA.sameAs || []).slice(0, 6),
      sample_titles: (candidateA.sampleTitles || []).slice(0, 5),
    },
    profile_b: {
      display_name: candidateB.displayName,
      domain: domB,
      bio: (candidateB.bio || "").slice(0, 300),
      same_as: (candidateB.sameAs || []).slice(0, 6),
      sample_titles: (candidateB.sampleTitles || []).slice(0, 5),
    },
  };

  let outcome: Awaited<ReturnType<typeof callJevSystemOne>>;
  try {
    outcome = await callJevSystemOne(env, state, {
      is_same_person: {
        type: "noul",
        instructions:
          "Do `profile_a` and `profile_b` refer to the exact same real-world human writer or author?",
        criteria: {
          true: "Clear biographical, topical, institutional, or cross-referenced evidence shows both profiles belong to the same individual writer.",
          false:
            "Different individuals who merely share a name, conflicting professions/beats/affiliations, or insufficient evidence to safely merge.",
        },
      },
    }, {
      action: "authors:jev_identity_resolution",
      trigger: "system_author_enrichment",
    });
  } catch {
    outcome = {
      ok: false,
      routeMode: "cloudflare_ai_binding",
      estimatedCostUsd: 0,
      unavailableReason: "upstream_error",
    };
  }

  if (!outcome.ok || !outcome.response) {
    return {
      decision: "uncertain_keep_separate",
      identityConflict: true,
      confidence: 0,
      method: "jev_uncertain_fail_closed",
    };
  }

  const answer = outcome.response.answers?.is_same_person;
  if (!answer || answer.type !== "noul" || !Number.isFinite(answer.noul)) {
    return {
      decision: "uncertain_keep_separate",
      identityConflict: true,
      confidence: 0,
      method: "jev_uncertain_fail_closed",
    };
  }

  if (answer.noul >= 0.8) {
    return {
      decision: "same_person",
      identityConflict: false,
      confidence: answer.noul,
      method: "jev_system_one",
    };
  }
  if (answer.noul <= 0.25) {
    return {
      decision: "different_person",
      identityConflict: false,
      confidence: 1 - answer.noul,
      method: "jev_system_one",
    };
  }

  return {
    decision: "uncertain_keep_separate",
    identityConflict: true,
    confidence: answer.noul,
    method: "jev_uncertain_fail_closed",
  };
}

// ============================================================================
// Django Postgres Sync with queue recovery (`POST /v1/authors/upsert`)
// ============================================================================

export function scheduleDjangoAuthorSync(
  env: AuthorRegistryEnv | undefined,
  record: AuthorRegistryRecord,
  options: { ctx?: Pick<ExecutionContext, "waitUntil">; publicAvatarUrl?: string | null } = {}
): Promise<void> {
  const hasContainer = Boolean(env?.DJANGO_BACKEND);
  const backendOrigin = (env?.BACKEND_ORIGIN || "").trim().replace(/\/+$/, "");
  if (!env || (!hasContainer && !backendOrigin)) return Promise.resolve();

  const task = postDjangoAuthorSync(env, record, options.publicAvatarUrl).then(
    () => undefined,
    async () => {
      // Retry by id only. Replaying an old pagination slice could delete newer works.
      if (env?.IMPORT_QUEUE && env.CONTENT_BUCKET) {
        await env.IMPORT_QUEUE.send({ kind: "author_registry_sync", authorId: record.author_id },
          { delaySeconds: 120 });
      }
    }
  );
  options.ctx?.waitUntil(task);
  return task;
}

export interface AuthorSyncMessage {
  kind: "author_registry_sync";
  authorId: string;
}

const AUTHOR_SYNC_UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
const OWNERSHIP_REFUSAL = "author_identity_unverified";
const SYNC_CONTROL_CHAR_RE = /[\u0000-\u001f\u007f]+/g;
const SYNC_MULTILINE_CONTROL_CHAR_RE = /[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]+/g;
const LONE_SURROGATE_RE = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/g;

function sanitizeSyncText(value: unknown, maxLength: number, multiline = false): string {
  if (typeof value !== "string") return "";
  const noSurrogates = value.replace(LONE_SURROGATE_RE, "");
  const cleaned = (multiline
    ? noSurrogates.replace(SYNC_MULTILINE_CONTROL_CHAR_RE, " ")
    : noSurrogates.replace(SYNC_CONTROL_CHAR_RE, " ")).trim();
  return cleaned.length > maxLength ? cleaned.slice(0, maxLength).trim() : cleaned;
}

function sanitizeOptionalSyncText(value: unknown, maxLength: number, multiline = false): string | null {
  const cleaned = sanitizeSyncText(value, maxLength, multiline);
  return cleaned || null;
}

async function hasOwnershipRefusal(bucket: R2Bucket, key: string, digest: string) {
  const prior = await (await bucket.get(key))?.json<{ status?: string; reason?: string; digest?: string }>();
  return prior?.status === "quarantined" && prior.reason === OWNERSHIP_REFUSAL && prior.digest === digest;
}

export async function handleAuthorRegistrySyncQueueMessage(
  env: AuthorRegistryEnv,
  message: Pick<Message<AuthorSyncMessage>, "body" | "attempts" | "ack" | "retry">,
  replay: (env: AuthorRegistryEnv, authorId: string) => Promise<"synced" | "quarantined"> = replayDjangoAuthorSync,
): Promise<"acked" | "dropped" | "retried"> {
  const authorId = message.body?.authorId;
  const attempts = typeof message.attempts === "number" && message.attempts > 0 ? message.attempts : 1;
  if (typeof authorId !== "string" || !AUTHOR_SYNC_UUID.test(authorId)) {
    console.warn("author_registry_sync_dropped", "invalid_author_sync", attempts);
    message.ack();
    return "dropped";
  }
  try {
    await replay(env, authorId);
    message.ack();
    return "acked";
  } catch (error) {
    const reason = error instanceof Error ? error.message : "unavailable";
    if (reason === "invalid_author_sync" || reason === "author_snapshot_unavailable") {
      console.warn("author_registry_sync_dropped", reason, attempts);
      message.ack();
      return "dropped";
    }
    if ((reason === "author_sync_http_400" || reason === "author_sync_http_422") && attempts >= 2) {
      console.warn("author_registry_sync_dropped", reason, attempts);
      message.ack();
      return "dropped";
    }
    const safeReason = /^[a-z0-9_]{1,70}$/.test(reason) ? reason : "unavailable";
    console.warn("author_registry_sync_retry", safeReason, attempts);
    message.retry({ delaySeconds: Math.min(900, 60 * attempts) });
    return "retried";
  }
}

export async function replayDjangoAuthorSync(env: AuthorRegistryEnv, authorId: string) {
  if (!env.CONTENT_BUCKET || !AUTHOR_SYNC_UUID.test(authorId)) {
    throw new Error("invalid_author_sync");
  }
  const record = await readRecordOrAliasById(env.CONTENT_BUCKET, authorId, true);
  if (!record || !Array.isArray(record.articles) || record.articles.length !== record.article_count) {
    throw new Error("author_snapshot_unavailable");
  }
  const result = await postDjangoAuthorSync(env, record, resolvePublicAvatarUrl(record, null, env), true);
  if (result === "quarantined") return result;
  await env.CONTENT_BUCKET.put("authors/sync-receipts/" + record.author_id + ".json",
    JSON.stringify({ updated_at: record.updated_at, synced_at: new Date().toISOString(), submitted: record.article_count }));
  return result;
}

async function postDjangoAuthorSync(
  env: AuthorRegistryEnv,
  record: AuthorRegistryRecord,
  publicAvatarUrl?: string | null,
  replay = false,
): Promise<"synced" | "quarantined"> {
  const backendOrigin = (env.BACKEND_ORIGIN || "").trim().replace(/\/+$/, "");
  const { record: healedRecord } = healAuthorRegistryRecord(record);
  const cleanDisplayName =
    sanitizeSyncText(healedRecord.display_name, 255) ||
    sanitizeSyncText(healedRecord.normalized_name, 255) ||
    sanitizeSyncText(healedRecord.domain, 255);
  if (!cleanDisplayName) throw new Error("invalid_author_sync");

  const cappedArticles = healedRecord.articles.slice(0, MAX_PERSISTED_AUTHOR_ARTICLES);
  const normalizedArticles = cappedArticles.flatMap((article) => {
    const cleanTitle = sanitizeSyncText(article?.title, 500);
    const cleanUrl = sanitizeSyncText(article?.url, 2000);
    if (!cleanTitle || !cleanUrl) return [];
    const rawMinutes = article.reading_time_minutes;
    const clampedMinutes =
      typeof rawMinutes === "number" && Number.isFinite(rawMinutes)
        ? Math.max(0, Math.min(240, Math.trunc(rawMinutes)))
        : undefined;
    return [{
      ...article,
      author_name: sanitizeOptionalSyncText(article.author_name, 255) ?? undefined,
      title: cleanTitle,
      url: cleanUrl,
      summary: sanitizeOptionalSyncText(article.summary, 1000, true) ?? undefined,
      source_domain: sanitizeSyncText(article.source_domain, 255),
      source_name: sanitizeOptionalSyncText(article.source_name, 255) ?? undefined,
      reading_time_minutes: clampedMinutes,
      evidence_url: sanitizeOptionalSyncText(article.evidence_url, 2000) ?? undefined,
    }];
  });
  const normalizedSourceFeeds = (Array.isArray(healedRecord.source_feeds) ? healedRecord.source_feeds : []).flatMap(
    (sourceFeed) => {
      const sourceUrl = sanitizeSyncText(sourceFeed?.sourceUrl, 2000);
      if (!sourceUrl) return [];
      return [{
        source_url: sourceUrl,
        feed_url: sanitizeOptionalSyncText(sourceFeed.feedUrl, 2000),
        rsshub_route: sanitizeOptionalSyncText(sourceFeed.rsshubRoute, 512),
        rsshub_route_source_url: sanitizeOptionalSyncText(sourceFeed.rsshubRouteSourceUrl, 2000),
      }];
    },
  );
  const { fetchedPageUrls, nextArchiveUrls } = mergePaginationLedgers({
    existingFetched: healedRecord.fetched_page_urls,
    existingNext: healedRecord.next_archive_urls,
  });

  const workerSecret = (env?.WORKER_SHARED_SECRET || env?.INTERNAL_WORKER_SECRET || "").trim();
  const payload = {
    author_id: healedRecord.author_id,
    domain: sanitizeSyncText(healedRecord.domain, 255),
    ...(healedRecord.substack_rss_only ? { platform: "substack" } : {}),
    display_name: cleanDisplayName,
    is_personal_site: healedRecord.is_personal_site,
    avatar_url: publicAvatarUrl ?? healedRecord.avatar_source_url,
    avatar_source_url: healedRecord.avatar_source_url,
    avatar_r2_key: healedRecord.avatar_r2_key,
    avatar_source: healedRecord.avatar_source,
    avatar_license: healedRecord.avatar_license,
    avatar_attribution: healedRecord.avatar_attribution,
    feed_url: sanitizeOptionalSyncText(healedRecord.feed_url, 1000),
    profile_url: sanitizeOptionalSyncText(healedRecord.profile_url, 2000),
    rsshub_route: sanitizeOptionalSyncText(healedRecord.rsshub_route, 512),
    source_feeds: normalizedSourceFeeds,
    bio: sanitizeOptionalSyncText(healedRecord.bio, 4000, true),
    same_as: healedRecord.same_as,
    articles: normalizedArticles,
    article_count: normalizedArticles.length,
    fetched_page_urls: fetchedPageUrls,
    next_archive_urls: nextArchiveUrls,
    enrichment_layer: healedRecord.enrichment_layer,
    enrichment_status: healedRecord.enrichment_status,
    // A rolling or capped list cannot establish that an older article disappeared.
    bibliography_incomplete: healedRecord.enrichment_status !== "completed" ||
      healedRecord.bibliography_exhausted === false || nextArchiveUrls.length > 0 ||
      cappedArticles.length >= MAX_PERSISTED_AUTHOR_ARTICLES,
    identity_conflict: healedRecord.identity_conflict,
    cached_at: healedRecord.cached_at,
  };

  const headers = { "Content-Type": "application/json", Accept: "application/json", "X-Worker-Secret": workerSecret };
  const body = JSON.stringify(payload);
  // Suppress a repeated delivery only for the exact rejected generation.
  // Normal refreshes always reach the registry so new evidence can resolve ownership.
  const updated = Date.parse(record.updated_at);
  const generation = Number.isFinite(updated) ? new Date(updated).toISOString() : null;
  const digest = await sha256Hex((generation ?? "") + "\n" + body);
  const refusalKey = "authors/sync-quarantine/v1/" + record.author_id + "/" + digest + ".json";
  if (!AUTHOR_SYNC_UUID.test(record.author_id)) throw new Error("invalid_author_sync");
  if (replay && env.CONTENT_BUCKET && await hasOwnershipRefusal(env.CONTENT_BUCKET, refusalKey, digest)) {
    return "quarantined";
  }
  let response: Response;
  if (backendOrigin) {
    response = await authorFetch(backendOrigin + "/v1/authors/upsert", {
      method: "POST", headers, body, signal: AbortSignal.timeout(DJANGO_SYNC_TIMEOUT_MS),
    });
  } else if (env.DJANGO_BACKEND) {
    const instanceName = selectAuthorSyncContainerInstance(env);
    response = await fetchDjangoWithCapacityFallback({
      primaryInstance: instanceName,
      fallbackInstance:
        instanceName !== DJANGO_PRIMARY_CONTAINER_INSTANCE
          ? DJANGO_AUTHOR_SYNC_FALLBACK_INSTANCE
          : null,
      makeRequest: () =>
        new Request("https://django.readerpod.internal/v1/authors/upsert", {
          method: "POST",
          headers,
          body,
          signal: AbortSignal.timeout(DJANGO_SYNC_TIMEOUT_MS),
        }),
      getStub: (name) => getContainer(env.DJANGO_BACKEND as never, name),
      isTimeoutError: isUpstreamTimeoutError,
    });
  } else {
    throw new Error("author_sync_unconfigured");
  }
  if (response.status === 409 && env.CONTENT_BUCKET) {
    const refusal = await response.json().catch(() => null) as { code?: string } | null;
    if (refusal?.code === OWNERSHIP_REFUSAL) {
      // No names, URLs, bylines, response text or credentials in the receipt.
      const stored = await env.CONTENT_BUCKET.put(refusalKey, JSON.stringify({
        status: "quarantined", reason: OWNERSHIP_REFUSAL, digest, generation,
        recorded_at: new Date().toISOString(), submitted: normalizedArticles.length,
      }), { onlyIf: { etagDoesNotMatch: "*" }, httpMetadata: { contentType: "application/json" } });
      if (!stored && !await hasOwnershipRefusal(env.CONTENT_BUCKET, refusalKey, digest)) {
        throw new Error("author_refusal_unrecorded");
      }
      return "quarantined";
    }
  }
  await drainContainerResponseBody(response);
  if (!response.ok) throw new Error("author_sync_http_" + response.status);
  return "synced";
}

// ============================================================================
// Async `kind: "author_enrich"` Queue Producer & Consumer
// ============================================================================

async function enrichDedupKey(domain: string, authorName: string, scope?: string | null): Promise<string> {
  const cleanScope = (scope || "").trim().toLowerCase();
  const prefix = cleanScope ? `${cleanScope}::` : "";
  const hash = await sha256Hex(`${prefix}${normalizeRegistryDomain(domain)}::${normalizeAuthorKeySlug(authorName)}`);
  return `authors/enqueue-dedup/${hash}.json`;
}


async function authorEnrichJobEvidenceKey(job: {
  articleUrl?: string | null;
  handle?: string | null;
  profileUrl?: string | null;
  homepageUrl?: string | null;
  feedUrl?: string | null;
  seedFeedUrls?: string[] | null;
  seedArticleUrls?: string[] | null;
}): Promise<string> {
  return sha256Hex(JSON.stringify({
    articleUrl: (job.articleUrl || "").trim(),
    handle: (job.handle || "").trim(),
    profileUrl: (job.profileUrl || "").trim(),
    homepageUrl: (job.homepageUrl || "").trim(),
    feedUrl: (job.feedUrl || "").trim(),
    seedFeedUrls: (job.seedFeedUrls || []).map((url) => String(url || "").trim()).filter(Boolean).sort(),
    seedArticleUrls: (job.seedArticleUrls || []).map((url) => String(url || "").trim()).filter(Boolean).sort(),
  }));
}

export async function enqueueAuthorEnrichJob(
  env: AuthorRegistryEnv | undefined,
  job: {
    authorId?: string;
    domain: string;
    authorName: string;
    articleUrl?: string | null;
    handle?: string | null;
    profileUrl?: string | null;
    homepageUrl?: string | null;
    feedUrl?: string | null;
    seedFeedUrls?: string[] | null;
    seedArticleUrls?: string[] | null;
    trigger: AuthorEnrichQueueMessage["trigger"];
    reason?: string;
    backfillPhase?: AuthorEnrichQueueMessage["backfillPhase"];
    continuationCheckpoint?: string;
    continuationDepth?: number;
    forceRefresh?: boolean;
    dedupTtlMs?: number;
    /** Explicit user-initiated refresh may bypass dedup; automatic force refreshes may not. */
    bypassDedup?: boolean;
    /** Cloudflare Queue delivery delay, used for bounded transient-incomplete revalidation waves. */
    delaySeconds?: number;
    /** Disable already-configured paid fallback providers for free-only validation waves. */
    disablePaidFallback?: boolean;
  },
  _ctx?: ExecutionContext
): Promise<{ enqueued: boolean; reason: string; idempotencyKey?: string; dedupStatus?: "completed" | "failed" | "queued" }> {
  const queue = env?.IMPORT_QUEUE;
  const cleanDomain = normalizeRegistryDomain(job.domain);
  const cleanName = (job.authorName || "").trim();
  if (!queue) {
    return { enqueued: false, reason: "no_queue_binding" };
  }
  if (!cleanDomain || (!cleanName && !job.handle)) {
    return { enqueued: false, reason: "missing_author_identity" };
  }

  const bucket = env?.CONTENT_BUCKET;
  const dedupScope = job.trigger === "avatar_backfill" && job.reason ? job.reason : null;
  const dedupKey = await enrichDedupKey(cleanDomain, cleanName || job.handle || "", dedupScope);
  const evidenceKey = await authorEnrichJobEvidenceKey(job);
  if (bucket && job.bypassDedup !== true) {
    try {
      const existing = await bucket.get(dedupKey);
      if (existing) {
        const parsed = (await existing.json()) as { enqueued_at?: number; status?: string; evidence_key?: string };
        const withinCooldown =
          typeof parsed.enqueued_at === "number" &&
          Date.now() - parsed.enqueued_at < (job.dedupTtlMs ?? AUTHOR_ENRICH_DEDUP_TTL_MS);
        if (
          withinCooldown &&
          (!parsed.status || parsed.status === "queued" || !parsed.evidence_key || parsed.evidence_key === evidenceKey)
        ) {
          return {
            enqueued: false,
            reason: "dedup_cooldown",
            dedupStatus: parsed.status === "completed" || parsed.status === "failed" ? parsed.status : "queued",
          };
        }
      }
    } catch {
      // Proceed to enqueue
    }
  }

  const nowIso = new Date().toISOString();
  const hourBucket = nowIso.slice(0, 13);
  const idempotencyKey =
    job.trigger === "avatar_backfill" && job.reason
      ? `author-enrich:${job.reason}:${cleanDomain}:${normalizeAuthorKeySlug(cleanName || job.handle || "")}:${hourBucket}`
      : `author-enrich:${cleanDomain}:${normalizeAuthorKeySlug(cleanName || job.handle || "")}:${hourBucket}`;
  const message: AuthorEnrichQueueMessage = {
    kind: "author_enrich",
    ...(job.authorId ? { authorId: job.authorId } : {}),
    domain: cleanDomain,
    authorName: cleanName,
    ...(job.articleUrl ? { articleUrl: job.articleUrl } : {}),
    ...(job.handle ? { handle: job.handle } : {}),
    ...(job.profileUrl ? { profileUrl: job.profileUrl } : {}),
    ...(job.homepageUrl ? { homepageUrl: job.homepageUrl } : {}),
    ...(job.feedUrl ? { feedUrl: job.feedUrl } : {}),
    ...(Array.isArray(job.seedFeedUrls) && job.seedFeedUrls.length > 0 ? { seedFeedUrls: Array.from(new Set(job.seedFeedUrls.map((url) => String(url || "").trim()).filter(Boolean))).slice(0, 5) } : {}),
    ...(Array.isArray(job.seedArticleUrls) && job.seedArticleUrls.length > 0 ? { seedArticleUrls: Array.from(new Set(job.seedArticleUrls.map((url) => String(url || "").trim()).filter(Boolean))).slice(0, 5) } : {}),
    trigger: job.trigger,
    ...(job.reason ? { reason: job.reason } : {}),
    ...(job.backfillPhase ? { backfillPhase: job.backfillPhase } : {}),
    ...(job.continuationCheckpoint ? { continuationCheckpoint: job.continuationCheckpoint } : {}),
    ...(typeof job.continuationDepth === "number" ? { continuationDepth: job.continuationDepth } : {}),
    ...(job.disablePaidFallback ? { disablePaidFallback: true } : {}),
    ...(job.forceRefresh ? { forceRefresh: true } : {}),
    idempotencyKey,
    enqueuedAt: nowIso,
  };

  try {
    await queue.send(message, job.delaySeconds ? { delaySeconds: job.delaySeconds } : undefined);
    if (bucket) {
      // Dedup state is part of the cost guard, not an optional cache write. Await it so an
      // immediate repeated trigger cannot slip through before the negative-cache object exists.
      await bucket.put(
        dedupKey,
        JSON.stringify({ enqueued_at: Date.now(), idempotency_key: idempotencyKey, status: "queued", evidence_key: evidenceKey }),
        { httpMetadata: { contentType: "application/json; charset=utf-8" } }
      );
    }
    return { enqueued: true, reason: "enqueued", idempotencyKey };
  } catch (err) {
    return {
      enqueued: false,
      reason: err instanceof Error ? err.message.slice(0, 120) : "queue_send_error",
    };
  }
}


async function writeAuthorEnrichDedupStatus(
  env: AuthorRegistryEnv,
  domain: string,
  authorName: string,
  handle: string | null | undefined,
  status: "completed" | "failed" | "queued",
  evidenceKey?: string,
  scope?: string | null
): Promise<void> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) return;
  try {
    const key = await enrichDedupKey(domain, authorName || handle || "", scope);
    await bucket.put(
      key,
      JSON.stringify({ enqueued_at: Date.now(), status, ...(evidenceKey ? { evidence_key: evidenceKey } : {}) }),
      { httpMetadata: { contentType: "application/json; charset=utf-8" } }
    );
  } catch {
    // Queue processing must not fail only because the dedup state ledger is unavailable.
  }
}

/** Soft queue batch wall-clock ceiling inside Cloudflare's hard 15-minute limit,
 *  reserving headroom for Django sync awaits, R2 chrome merges, container stop, and sibling handlers. */
export const AUTHOR_ENRICH_BATCH_WALL_CLOCK_MS = 11 * 60 * 1000;
/** Reserve enough time for a chunk to persist its checkpoint and exit cleanly. */
export const AUTHOR_ENRICH_BATCH_START_RESERVE_MS = 90 * 1000;
/** Per-chunk deadline reserve: enrichment must stop starting new page work this far
 *  before the invocation deadline so final merge/persist can complete. */
export const AUTHOR_ENRICH_CHUNK_STOP_RESERVE_MS = 60 * 1000;

/**
 * Enqueues an internally generated deadline-continuation message for a chunked
 * enrichment that hit the invocation wall clock with a non-empty resumable ledger.
 * This bypasses the external cost dedup ledger BY DESIGN: continuation is not new
 * discovery work, it is the exact same job resuming at a persisted checkpoint.
 * Idempotency/loop safety comes from (a) the checkpoint fingerprint carried on the
 * message, (b) terminal exhaustion producing an empty ledger so no further
 * continuation is generated, and (c) the same-author enrichment lease.
 */
export async function enqueueAuthorDeadlineContinuation(
  env: AuthorRegistryEnv | undefined,
  job: {
    authorId?: string;
    domain: string;
    authorName: string;
    handle?: string | null;
    articleUrl?: string | null;
    profileUrl?: string | null;
    homepageUrl?: string | null;
    feedUrl?: string | null;
    seedFeedUrls?: string[] | null;
    seedArticleUrls?: string[] | null;
    disablePaidFallback?: boolean;
    reason?: string;
    backfillPhase?: AuthorEnrichQueueMessage["backfillPhase"];
    checkpointFingerprint: string;
    continuationDepth?: number;
    delaySeconds?: number;
  }
): Promise<{ enqueued: boolean; reason: string }> {
  const checkpoint = job.checkpointFingerprint.trim();
  if (!checkpoint) return { enqueued: false, reason: "missing_checkpoint" };
  // Original job shaping is preserved EXACTLY: a free-validation/cold-start/backfill chunk must
  // continuation-chain into the same free-source contract and backfill phase, never into paid fallback or card-chrome bloat.
  const result = await enqueueAuthorEnrichJob(env, {
    authorId: job.authorId,
    domain: job.domain,
    authorName: job.authorName,
    articleUrl: job.articleUrl ?? null,
    handle: job.handle ?? null,
    profileUrl: job.profileUrl ?? null,
    homepageUrl: job.homepageUrl ?? null,
    feedUrl: job.feedUrl ?? null,
    seedFeedUrls: job.seedFeedUrls ?? null,
    seedArticleUrls: job.seedArticleUrls ?? null,
    ...(job.disablePaidFallback ? { disablePaidFallback: true } : {}),
    ...(job.reason ? { reason: job.reason } : {}),
    ...(job.backfillPhase ? { backfillPhase: job.backfillPhase } : {}),
    trigger: "deadline_continuation",
    continuationCheckpoint: checkpoint,
    continuationDepth: job.continuationDepth ?? 1,
    bypassDedup: true,
    delaySeconds: job.delaySeconds ?? 5,
  });
  return { enqueued: result.enqueued, reason: result.reason };
}

/** Exact fingerprint of the open continuation ledger — the idempotency key for
 *  deadline-continuation messages. Stale/duplicate deliveries whose fingerprint no
 *  longer matches the persisted ledger are acked without rerunning enrichment. */
export async function continuationLedgerFingerprint(nextArchiveUrls: ReadonlyArray<string>): Promise<string> {
  const fingerprintSource = nextArchiveUrls.slice().sort().join("\n");
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(fingerprintSource));
  return Array.from(new Uint8Array(digest)).map((b) => b.toString(16).padStart(2, "0")).join("").slice(0, 32);
}

export async function processAuthorEnrichQueueBatch(
  messages: ReadonlyArray<Message<AuthorEnrichQueueMessage>>,
  env: AuthorRegistryEnv,
  ctx: ExecutionContext | undefined,
  enricher: (
    msg: AuthorEnrichQueueMessage,
    env: AuthorRegistryEnv,
    ctx?: ExecutionContext,
    deadlineMs?: number,
    messageId?: string
  ) => Promise<void>,
  options?: { wallClockBudgetMs?: number; startReserveMs?: number; chunkStopReserveMs?: number; onMessageElapsed?: (body: AuthorEnrichQueueMessage, ms: number) => void }
): Promise<{ processed: number; succeeded: number; retried: number; dropped: number }> {
  let processed = 0;
  let succeeded = 0;
  let retried = 0;
  let dropped = 0;
  const invocationStartedMs = Date.now();
  const invocationDeadlineMs = invocationStartedMs + (options?.wallClockBudgetMs ?? AUTHOR_ENRICH_BATCH_WALL_CLOCK_MS);
  const startReserveMs = options?.startReserveMs ?? AUTHOR_ENRICH_BATCH_START_RESERVE_MS;
  const chunkStopReserveMs = options?.chunkStopReserveMs ?? AUTHOR_ENRICH_CHUNK_STOP_RESERVE_MS;

  for (const message of messages) {
    processed += 1;
    const body = message.body;
    // Malformed/poison messages must be validated BEFORE admission control: a poison
    // message is never resumable work, so it is acked/dropped regardless of budget state
    // rather than retried forever near the invocation deadline.
    if (!body || body.kind !== "author_enrich" ||
        typeof body.domain !== "string" || !normalizeRegistryDomain(body.domain) ||
        typeof body.authorName !== "string" || (!body.authorName.trim() && !body.handle) ||
        [body.authorId, body.handle, body.articleUrl, body.profileUrl, body.homepageUrl, body.feedUrl]
          .some((value) => value != null && typeof value !== "string") ||
        [body.seedFeedUrls, body.seedArticleUrls].some((urls) =>
          urls != null && (!Array.isArray(urls) || urls.some((url) => typeof url !== "string"))) ||
        (body.trigger === "deadline_continuation" &&
          (typeof body.continuationCheckpoint !== "string" || !/^[a-f0-9]{32}$/.test(body.continuationCheckpoint) ||
           !Number.isInteger(body.continuationDepth) || body.continuationDepth! < 1 || body.continuationDepth! > 50))) {
      message.ack();
      dropped += 1;
      continue;
    }
    // Wall-clock admission control: never begin a chunk that cannot reach its own
    // checkpoint/persist exit inside the invocation budget. Unstarted messages are
    // retried (redelivered) rather than dropped — no work is lost.
    if (Date.now() + startReserveMs >= invocationDeadlineMs) {
      message.retry({ delaySeconds: 30 });
      retried += 1;
      continue;
    }
    const messageStart = Date.now();
    const chunkDeadlineMs = invocationDeadlineMs - chunkStopReserveMs;

    const dedupScope = body.trigger === "avatar_backfill" && body.reason ? body.reason : null;
    try {
      await enricher(body, env, ctx, chunkDeadlineMs, message.id);
      message.ack();
      await writeAuthorEnrichDedupStatus(env, body.domain, body.authorName, body.handle, "completed", await authorEnrichJobEvidenceKey(body), dedupScope);
      succeeded += 1;
    } catch (error) {
      const attempts = typeof message.attempts === "number" ? message.attempts : 1;
      // Contention and pending handoffs are recoverable infrastructure states.
      // Preserve the original delivery and let the platform's retry limit route
      // persistent failures to the DLQ instead of acknowledging unfinished work.
      if (error instanceof AuthorEnrichLeaseContentionError) {
        message.retry({ delaySeconds: leaseRetrySeconds(attempts) });
        retried += 1;
      } else if (error instanceof AuthorRegistryReadError ||
          (error instanceof Error && error.message.startsWith("author_continuation_delivery:"))) {
        message.retry({ delaySeconds: Math.min(300, 30 * attempts) });
        retried += 1;
      } else if (attempts >= AUTHOR_ENRICH_MAX_ATTEMPTS) {
        message.ack();
        await writeAuthorEnrichDedupStatus(env, body.domain, body.authorName, body.handle, "failed", await authorEnrichJobEvidenceKey(body), dedupScope);
        dropped += 1;
      } else {
        message.retry({ delaySeconds: Math.min(300, 30 * attempts) });
        retried += 1;
      }
    } finally {
      options?.onMessageElapsed?.(body, Date.now() - messageStart);
    }
  }

  return { processed, succeeded, retried, dropped };
}

// ============================================================================
// Free Apple iTunes Podcast Episode Search (Zero API Key, Strict Exact Match)
// ============================================================================

interface ItunesPodcastEpisodeRaw {
  wrapperType?: string;
  kind?: string;
  trackName?: string;
  collectionName?: string;
  artistName?: string;
  description?: string;
  shortDescription?: string;
  releaseDate?: string;
  trackViewUrl?: string;
  collectionViewUrl?: string;
  episodeUrl?: string;
  previewUrl?: string;
  artworkUrl600?: string;
  artworkUrl160?: string;
  artworkUrl60?: string;
  trackTimeMillis?: number;
}

function escapeRegExpLiteral(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function containsExactAuthorNameMatch(text: string, normalizedTarget: string): boolean {
  if (!text || !normalizedTarget) return false;
  const normalizedHaystack = normalizeAuthorKeyName(text);
  if (!normalizedHaystack) return false;
  // Require token boundaries so "Paul Graham" matches "with Paul Graham" and not "Pauline Grahamson"
  const pattern = new RegExp(`(?:^|\\s)${escapeRegExpLiteral(normalizedTarget)}(?:$|\\s)`, "i");
  return pattern.test(normalizedHaystack);
}

function cleanPodcastDescription(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const stripped = raw
    .replace(/<[^>]+>/g, " ")
    .replace(/\s+/g, " ")
    .trim();
  if (stripped.length < 4) return null;
  return stripped.length > 320 ? `${stripped.slice(0, 317).trimEnd()}...` : stripped;
}

/**
 * Queries Apple's free, keyless iTunes Podcast Search API for episodes hosted by
 * `authorName`. Enforces exact full-name matching in show or artist metadata; episode
 * descriptions and guest mentions are not enough to attribute a work.
 */
export async function fetchFreePodcastEpisodesForAuthor(
  authorName: string,
  options: { limit?: number; timeoutMs?: number } = {}
): Promise<RegistryAuthorArticle[]> {
  const trimmed = (authorName || "").trim();
  if (!trimmed || trimmed.includes(".")) return [];

  const normalizedTarget = normalizeAuthorKeyName(trimmed);
  const tokens = normalizedTarget.split(/\s+/).filter(Boolean);
  if (tokens.length < 2 || normalizedTarget.length < 4) return [];

  const limit = Math.max(1, Math.min(20, options.limit ?? 10));
  const timeoutMs = options.timeoutMs ?? ITUNES_PODCAST_SEARCH_TIMEOUT_MS;
  const endpoint =
    `https://itunes.apple.com/search?media=podcast&entity=podcastEpisode` +
    `&term=${encodeURIComponent(trimmed)}&limit=${limit}`;

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const resp = await authorFetch(endpoint, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": USER_AGENT,
        Accept: "application/json",
      },
    });
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      return [];
    }

    const data = (await resp.json()) as { results?: ItunesPodcastEpisodeRaw[] };
    const results = Array.isArray(data.results) ? data.results : [];
    const episodes: RegistryAuthorArticle[] = [];
    const seenUrls = new Set<string>();
    const seenTitles = new Set<string>();

    for (const item of results) {
      const title = (item.trackName || "").trim();
      if (!title) continue;

      // Episode titles and descriptions usually mean the person was interviewed or mentioned,
      // not that they authored/produced the episode. Only show/channel ownership metadata is
      // positive host evidence; guest-only text is fail-closed rather than bibliography evidence.
      const matchesAuthor =
        containsExactAuthorNameMatch(item.collectionName || "", normalizedTarget) ||
        containsExactAuthorNameMatch(item.artistName || "", normalizedTarget);
      if (!matchesAuthor) continue;

      const rawPageUrl = (
        item.trackViewUrl ||
        item.episodeUrl ||
        item.collectionViewUrl ||
        ""
      ).trim();
      if (!rawPageUrl.startsWith("http://") && !rawPageUrl.startsWith("https://")) continue;

      const rawAudioUrl = (item.episodeUrl || item.previewUrl || "").trim();
      const audioUrl =
        rawAudioUrl.startsWith("http://") || rawAudioUrl.startsWith("https://")
          ? rawAudioUrl
          : null;

      const rawCover = (
        item.artworkUrl600 ||
        item.artworkUrl160 ||
        item.artworkUrl60 ||
        ""
      ).trim();
      const coverUrl =
        rawCover.startsWith("http://") || rawCover.startsWith("https://") ? rawCover : null;

      let publishedAt: string | null = null;
      if (item.releaseDate) {
        const parsedMs = Date.parse(item.releaseDate);
        if (Number.isFinite(parsedMs)) {
          publishedAt = new Date(parsedMs).toISOString();
        }
      }

      const durationMinutes =
        typeof item.trackTimeMillis === "number" &&
        Number.isFinite(item.trackTimeMillis) &&
        item.trackTimeMillis > 0
          ? Math.max(1, Math.min(240, Math.round(item.trackTimeMillis / 60_000)))
          : null;

      const dedupUrl = canonicalizeArticleUrlForDedup(rawPageUrl);
      const titleKey = title.toLowerCase();
      if (!dedupUrl || seenUrls.has(dedupUrl) || seenTitles.has(titleKey)) continue;
      seenUrls.add(dedupUrl);
      seenTitles.add(titleKey);

      episodes.push(
        normalizeRegistryArticle({
          title,
          url: rawPageUrl,
          published_at: publishedAt,
          summary: cleanPodcastDescription(item.shortDescription || item.description),
          cover_image_url: coverUrl,
          reading_time_minutes: durationMinutes,
          source_domain: extractArticleOwnDomain(rawPageUrl, "podcasts.apple.com"),
          source_name: (item.collectionName || "").trim() || "Apple Podcasts",
          content_kind: "podcast",
          audio_url: audioUrl,
        })
      );
    }

    return episodes;
  } catch {
    return [];
  } finally {
    clearTimeout(timer);
  }
}


// --- Bounded publisher-edge reconciliation sweep -------------------------------------------
// Eventual-consistency closure for distributed first-seed races: per-author binding keys can
// never overwrite each other, so same-person bindings with DIVERGENT author ids are durable
// evidence of an unconverged concurrent race (cross-isolate simultaneity the post-write scan
// cannot formally close). This sweep groups keyed bindings by
// (publisher domain, name slug, platform person key), resolves aliases, deterministically
// merges divergent live records through the canonical/provenance/final-hash/revision path,
// tombstones losers, and rewrites their edge + primary composite bindings. Bounded: scan and
// group caps make it safe as a scheduled production safety net.

export interface PublisherEdgeSweepMetrics {
  scanned_bindings: number;
  duplicate_groups: number;
  merged_groups: number;
  failed_groups: number;
  scan_truncated: boolean;
}

export async function reconcilePublisherEdgeDuplicateIdentities(
  env: AuthorRegistryEnv | undefined,
  options: { scanLimit?: number; groupLimit?: number } = {}
): Promise<PublisherEdgeSweepMetrics> {
  const metrics: PublisherEdgeSweepMetrics = {
    scanned_bindings: 0,
    duplicate_groups: 0,
    merged_groups: 0,
    failed_groups: 0,
    scan_truncated: false,
  };
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket || typeof bucket.list !== "function") return metrics;
  const scanLimit = Math.max(1, options.scanLimit ?? 5000);
  const groupLimit = Math.max(1, options.groupLimit ?? 200);
  const jsonMeta = { httpMetadata: { contentType: "application/json; charset=utf-8" } };

  // 1. Bounded scan of keyed binding objects.
  const bindingKeys: string[] = [];
  let cursor: string | undefined;
  try {
    for (;;) {
      const page = await bucket.list({ prefix: "authors/by-publisher-edge/", cursor, limit: 1000 });
      for (const obj of page?.objects || []) {
        if (bindingKeys.length < scanLimit) bindingKeys.push(obj.key);
      }
      if (!page?.truncated || !page.cursor || bindingKeys.length >= scanLimit) {
        metrics.scan_truncated = page?.truncated === true && bindingKeys.length >= scanLimit;
        break;
      }
      cursor = page.cursor;
    }
  } catch {
    return metrics;
  }
  metrics.scanned_bindings = bindingKeys.length;

  // 2. Group keyed bindings by (domain, slug, person key). Key shape:
  //    authors/by-publisher-edge/<domain>/<slug>__pk_<encoded>__aid_<aid>.json
  type Binding = { key: string; authorId: string };
  const groups = new Map<string, Binding[]>();
  const byArchive = new Map<string, Array<Binding & { personKey: string }>>();
  for (const key of bindingKeys) {
    const m = /^authors\/by-publisher-edge\/.+__pk_(.+)__aid_([a-z0-9_\-]+)\.json$/i.exec(key);
    if (!m) continue;
    // Cross-platform closure: keyed immutable platform identity (e.g. substack:uid:4202) is
    // itself the strong same-person evidence — group by the platform-person key GLOBALLY,
    // not by edge domain/slug. The same person seeds across vox.com and their own substack
    // must converge; requiring same-domain would defeat exactly that race. Legacy bare
    // `uid:`/`handle:` keys normalize into the substack namespace for compatibility.
    let personKey = m[1];
    if (/^uid:/i.test(personKey)) personKey = `substack:${personKey}`;
    else if (/^handle:/i.test(personKey)) personKey = `substack:${personKey}`;
    const groupKey = personKey.toLowerCase();
    const aid = m[2].replace(/_/g, "-").toLowerCase();
    const list = groups.get(groupKey) || [];
    list.push({ key, authorId: aid });
    groups.set(groupKey, list);
    const archiveKey = key.slice(0, key.lastIndexOf("__pk_")) + ".json";
    const matches = byArchive.get(archiveKey) || [];
    matches.push({ key, authorId: aid, personKey: groupKey });
    byArchive.set(archiveKey, matches);
  }

  // A simultaneous first write may leave both the UID binding and a separate
  // primary publisher pointer. Only a complete scan can establish uniqueness.
  // The bindings are just candidates. Check the live records before merging.
  const publisherPairs = new Map<string, string>();
  if (!metrics.scan_truncated) {
    let checked = 0;
    for (const key of bindingKeys) {
      const matches = byArchive.get(key);
      if (matches?.length !== 1 || !matches[0].personKey.startsWith("substack:uid:")) continue;
      if (checked++ >= groupLimit) { metrics.scan_truncated = true; break; }
      try {
        const object = await bucket.get(key);
        const pointer = await object?.json() as { author_id?: string } | undefined;
        const publisherId = pointer?.author_id?.trim().toLowerCase();
        if (!publisherId || publisherId === matches[0].authorId) continue;
        groups.set(key, [matches[0], { key, authorId: publisherId }]);
        publisherPairs.set(key, matches[0].personKey);
      } catch { metrics.failed_groups += 1; }
    }
  }

  // 3. Resolve divergent live ids per group.
  let processed = 0;
  for (const [key, bindings] of groups) {
    if (processed >= groupLimit) break;
    const distinctIds = [...new Set(bindings.map((b) => b.authorId))];
    if (distinctIds.length < 2) continue;
    processed += 1;
    try {
      // Load records; resolve alias tombstones to their canonical targets.
      const live = new Map<string, AuthorRegistryRecord>();
      for (const id of distinctIds) {
        const obj = await bucket.get(authorRegistryByIdKey(id));
        if (!obj) continue;
        const parsed = (await obj.json()) as Partial<AuthorRegistryRecord> & { alias_of?: string };
        if (!parsed) continue;
        if (typeof parsed.alias_of === "string") {
          // Tombstone: re-resolve canonical target.
          const canonicalId = parsed.alias_of.trim().toLowerCase();
          const canonObj = await bucket.get(authorRegistryByIdKey(canonicalId));
          if (!canonObj) continue;
          const canon = (await canonObj.json()) as Partial<AuthorRegistryRecord> & { alias_of?: string };
          if (canon && typeof canon.alias_of !== "string" && typeof canon.author_id === "string") {
            live.set(canon.author_id.toLowerCase(), canon as AuthorRegistryRecord);
          }
          continue;
        }
        if (typeof parsed.author_id === "string") live.set(parsed.author_id.toLowerCase(), parsed as AuthorRegistryRecord);
      }
      const liveIds = [...live.keys()];
      const personKey = publisherPairs.get(key);
      if (personKey) {
        const writer = live.get(bindings[0].authorId);
        const publisher = live.get(bindings[1].authorId);
        if (!writer || !publisher || !corroboratesPublisherRecord(writer, publisher, personKey)) continue;
      }
      metrics.duplicate_groups += 1;
      if (liveIds.length < 2) {
        // Already converged (or records missing) — nothing to merge, but count as resolved.
        metrics.merged_groups += 1;
        continue;
      }
      // 4. Deterministic winner: lowest canonical author id — identical outcome regardless of
      //    scan order or which isolate runs the sweep.
      // Keep the UID-bearing record's home domain and open archive cursors.
      if (!personKey) liveIds.sort();
      const winnerId = liveIds[0];
      let mergedWinner = live.get(winnerId)!;
      const loserIds = liveIds.slice(1).filter((loserId) => canSafelyReconcileRecords(mergedWinner, live.get(loserId)!));
      if (loserIds.length === 0) continue;
      for (const loserId of loserIds) {
        mergedWinner = {
          ...mergeAuthorRecordsForReconciliation(mergedWinner, live.get(loserId)!),
          updated_at: new Date().toISOString(),
        };
      }
      // 5. Final-catalog invariants: hash + monotonic destructive revision.
      mergedWinner.works_snapshot_hash = await computeWorksSnapshotHash(mergedWinner.articles);
      const finalKeys = new Set(mergedWinner.articles.map(canonicalWorkKey));
      let maxRev = typeof mergedWinner.works_reconcile_revision === "number" ? mergedWinner.works_reconcile_revision : 0;
      let destructive = false;
      for (const id of [winnerId, ...loserIds]) {
        const rec = live.get(id)!;
        if (typeof rec.works_reconcile_revision === "number") maxRev = Math.max(maxRev, rec.works_reconcile_revision);
        if (id === winnerId) {
          for (const key of (rec.articles || []).map(canonicalWorkKey)) {
            if (!finalKeys.has(key)) { destructive = true; break; }
          }
        }
      }
      mergedWinner.works_reconcile_revision = destructive ? maxRev + 1 : maxRev;
      // 6. Persist: winner by-id + tombstones + rewrite loser edge bindings + primary composite.
      const winnerSerialized = JSON.stringify(mergedWinner);
      const winnerSummarySerialized = JSON.stringify(buildAuthorCardSummaryObject(mergedWinner));
      const writes: Array<Promise<unknown>> = [bucket.put(authorRegistryByIdKey(mergedWinner.author_id), winnerSerialized, jsonMeta)];
      const touchedCompositeKeys: string[] = [];
      for (const loserId of loserIds) {
        const loser = live.get(loserId)!;
        writes.push(bucket.put(
          authorRegistryByIdKey(loser.author_id),
          JSON.stringify({ alias_of: mergedWinner.author_id, updated_at: mergedWinner.updated_at } satisfies AuthorIdAliasPointer),
          jsonMeta
        ));
        // Loser's edge binding keys now point at the winner.
        for (const b of bindings) {
          if (b.authorId === loserId) {
            writes.push(bucket.put(b.key, JSON.stringify({ author_id: mergedWinner.author_id, updated_at: mergedWinner.updated_at }), jsonMeta));
          }
        }
        // Loser composite keys must ALL carry the winner generation — public by-key lookup
        // is exactly what matrix measurement reads, and any surviving loser generation would
        // expose duplicate-live identity even though by-id is tombstoned.
        const loserName = loser.normalized_name || loser.display_name;
        const compositeKeys = new Set<string>([authorRegistryByCompositeKey(loser.domain, loserName)]);
        for (const ev of loser.cross_platform_evidence || []) {
          const dom = typeof ev?.publisher_domain === "string" ? ev.publisher_domain : "";
          if (dom) compositeKeys.add(authorRegistryByCompositeKey(dom, loserName));
        }
        for (const ck of compositeKeys) {
          writes.push(bucket.put(ck, winnerSerialized, jsonMeta));
          const sk = authorSummaryKeyForCompositeKey(ck);
          if (sk) writes.push(bucket.put(sk, winnerSummarySerialized, jsonMeta));
          touchedCompositeKeys.push(ck);
        }
      }
      // Bounded by-key sweep: inference cannot cover caller-supplied alias composite keys,
      // so scan the by-key namespace (bounded) and rewrite any object that concretely embeds
      // a loser author id as its own generation.
      try {
        const mergedIds = new Set(liveIds);
        let bkCursor: string | undefined;
        let scanned = 0;
        const scanCap = 2000;
        for (;;) {
          const page = await bucket.list({ prefix: "authors/by-key/", cursor: bkCursor, limit: 1000 });
          let any = false;
          for (const obj of page?.objects || []) {
            if (scanned >= scanCap) break;
            scanned += 1;
            any = true;
            const objBody = await bucket.get(obj.key);
            if (!objBody) continue;
            const parsed = (await objBody.json()) as { author_id?: string };
            if (typeof parsed.author_id === "string" && mergedIds.has(parsed.author_id.toLowerCase())) {
              writes.push(bucket.put(obj.key, winnerSerialized, jsonMeta));
              const sk = authorSummaryKeyForCompositeKey(obj.key);
              if (sk) writes.push(bucket.put(sk, winnerSummarySerialized, jsonMeta));
              touchedCompositeKeys.push(obj.key);
            }
          }
          if (!page?.truncated || !page.cursor || !any || scanned >= scanCap) break;
          bkCursor = page.cursor;
        }
      } catch { /* scan failure must not fail the merge — inference writes already cover the common case */ }
      await Promise.all(writes);
      invalidateAuthorCardSummaryCache(bucket, touchedCompositeKeys);
      metrics.merged_groups += 1;
    } catch {
      metrics.failed_groups += 1;
    }
  }
  return metrics;
}
