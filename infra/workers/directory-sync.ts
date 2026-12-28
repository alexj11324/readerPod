/**
 * ReaderPod Dynamic Authoritative Feed Directory Sync & Scoring Engine
 *
 * Strictly zero hardcoded publication/writer catalogs and zero hardcoded starter-pack `item_ids`.
 * All sources are strictly compliant (`official_api` | `MIT` | `CC0-1.0`) as declared in
 * `shared/feed-directory-config.json`.
 *
 * Materializes atomic Zone A R2 snapshots:
 * - `feeds/directory-live/v2.json`: ranked multi-language items, live writers, dynamic starter packs, route builders
 * - `feeds/directory-live/v2-domain-index.json`: zero-HTTP domain -> feed URL lookup index (Discover authority + curated registries + `kagisearch/smallweb`)
 * - `feeds/directory-live/v2-search-index.json`: dedicated search-only multi-language open-registry index (title + subtitle + language metadata; never enters `v2.json` charts)
 * - `feeds/directory-live/probe-state.json`: rolling conditional-GET (`If-None-Match` / `If-Modified-Since`) liveness state
 * - `feeds/directory-live/registry-cache.json`: 24h ETag-cached open-licensed directory snapshot
 */

import { XMLParser } from "fast-xml-parser";
import rawDirectoryConfig from "../../shared/feed-directory-config.json" with { type: "json" };
import { resolveRssHubTransport, type RssHubEnv } from "./author-rsshub";
import { readBoundedBytes } from "./bounded-body";
import {
  fetchDjangoWithCapacityFallback,
  getDjangoContainerStub,
  isUpstreamTimeoutError,
  selectWorkflowDjangoContainerPool,
} from "./django-container";
import { discoverAlternateFeedUrlsFromHtml } from "./feed-fetch";
import {
  isSafePublicHttpUrl,
  parseCanonicalFeed,
  stripHtmlToPlainText,
  stripUnsafeXmlDeclarations,
} from "./feed-parser";
import {
  INDEPENDENT_BLOGS_CATALOG,
  INDEPENDENT_BLOGS_PROVENANCE,
  mapIndependentBlogTopicsToDirectoryCategories,
} from "./independent-blogs";
import { fetchFromRssHubContainer, stopRssHubContainer } from "./rsshub-container";
import {
  READERPOD_FEED_UA,
  isRssHubUrl,
  normalizeRssHubRoutePathToUrl,
  parseSafeRssHubUrl,
  resolveRssHubUpstreamOrigin,
} from "./rsshub-route";

export const FEED_DIRECTORY_CONTRACT_VERSION = 1 as const;
export const DIRECTORY_LIVE_SCHEMA_VERSION = 2 as const;
export const DIRECTORY_LIVE_SNAPSHOT_R2_KEY = "feeds/directory-live/v2.json";
export const DIRECTORY_DOMAIN_INDEX_R2_KEY = "feeds/directory-live/v2-domain-index.json";
export const DIRECTORY_SEARCH_INDEX_R2_KEY = "feeds/directory-live/v2-search-index.json";
export const DIRECTORY_PROBE_STATE_R2_KEY = "feeds/directory-live/probe-state.json";
export const DIRECTORY_REGISTRY_CACHE_R2_KEY = "feeds/directory-live/registry-cache.json";
export const DIRECTORY_SYNC_LOCK_R2_KEY = "feeds/directory-live/sync-lock.json";

export const DIRECTORY_REALTIME_REFRESH_MS = 6 * 60 * 60 * 1000;
export const DIRECTORY_REGISTRY_REFRESH_MS = 24 * 60 * 60 * 1000;
export const DIRECTORY_SYNC_LOCK_TTL_MS = 5 * 60 * 1000;
export const DIRECTORY_MAX_OUTBOUND_CONCURRENCY = 5;
export const FAST_BOOTSTRAP_BUDGET_MS = 2_200;
export const RSSHUB_SYNC_TIMEOUT_MS = 12_000;
export const DISCOVER_AUTHORITY_TIMEOUT_MS = 25_000;
export const APPLE_LOOKUP_BATCH_SIZE = 15;
export const FETCH_REGISTRY_MAX_BODY_BYTES = 4 * 1024 * 1024;
export const FETCH_FEED_MAX_BODY_BYTES = 1 * 1024 * 1024;
export const PROBE_DROP_FAILURE_THRESHOLD = 3;
export const PROBE_RECHECK_DEAD_AFTER_MS = 7 * 24 * 60 * 60 * 1000;

export const ALLOWED_MANIFEST_LICENSES: ReadonlySet<string> = new Set([
  "official_api",
  "MIT",
  "CC0-1.0",
]);

/**
 * Strict professional/authoritative chart & verified catalog provenances eligible to emit
 * user-visible directory `items` and `"popular"` (`热门`) entries.
 *
 * Strictly excluded from directory `items` & `"popular"` ("把榜单功能停掉吧，没有专业权威榜单的语言一律不准留，宁缺毋滥"):
 * - Unranked GitHub community blog/OPML lists (invisible `v2-domain-index.json` auto-discovery ONLY)
 * - `kagi_smallweb_atom` (random indie blog firehose, not a popularity chart)
 * - `rsshub_popular` / `rsshub_catalog` (no popularity metric, alphabetical namespace dumps)
 */
export const LIVE_AUTHORITY_POPULAR_PROVENANCES: ReadonlySet<string> = new Set([
  "apple_podcasts_top",
  "discover_authority",
  "hn_algolia",
  "lobsters",
  "hatena_hotentry",
  "qiita_popular",
  "zenn_feed",
  "geeknews_rss",
  "journalduhacker",
  "linuxfr_atom",
]);

export const UNRANKED_REGISTRY_PROVENANCES: ReadonlySet<string> = new Set([
  "timqian_chinese_indie_blogs",
  "tidings_rss",
  "yamadashy_tech_blogs",
  "plenaryapp_awesome_rss",
  "tuan3w_awesome_tech_rss",
  "maczniak_korean_techblog",
]);

export const EXCLUDED_DIRECTORY_PROVENANCES: ReadonlySet<string> = new Set([
  ...UNRANKED_REGISTRY_PROVENANCES,
  "kagi_smallweb_atom",
  "rsshub_popular",
  "rsshub_catalog",
]);

export const MIN_POPULAR_ITEMS_PER_LANGUAGE = 3;

export function hasLivePopularAuthority(provenances: Iterable<string> | null | undefined): boolean {
  if (!provenances) return false;
  for (const prov of provenances) {
    if (LIVE_AUTHORITY_POPULAR_PROVENANCES.has(prov)) {
      return true;
    }
  }
  return false;
}

export const PREFERRED_DIRECTORY_CATEGORIES: readonly string[] = [
  "popular",
  "writers",
  "ai-tech",
  "engineering",
  "science",
  "finance",
  "design",
  "news",
  "culture",
  "podcasts",
  "channels-video",
];

export const STARTER_PACK_ACCENT_TOKENS: readonly string[] = [
  "indigo",
  "blue",
  "teal",
  "orange",
  "pink",
  "purple",
  "green",
  "mint",
];

export const LANGUAGE_TO_APPLE_STOREFRONT: Readonly<Record<string, string>> = {
  "zh-Hans": "cn",
  "zh-Hant": "tw",
  ja: "jp",
  ko: "kr",
  en: "us",
  fr: "fr",
  de: "de",
  es: "es",
  pt: "br",
  ru: "ru",
  ar: "sa",
};

const APPLE_STOREFRONT_TO_LANGUAGE: Readonly<Record<string, string>> = Object.fromEntries(
  Object.entries(LANGUAGE_TO_APPLE_STOREFRONT).map(([lang, storefront]) => [storefront, lang])
);

const CANONICAL_LANGUAGE_ROTATION: readonly string[] = [
  "en",
  "zh-hans",
  "zh-hant",
  "ja",
  "ko",
  "es",
  "fr",
  "de",
  "pt",
  "ru",
  "ar",
];

const APPLE_GENRE_TO_CATEGORY: Readonly<Record<string, string>> = {
  "1318": "ai-tech",
  "1321": "finance",
  "1489": "news",
  "1533": "science",
  "1324": "culture",
};

const SECOND_LEVEL_PUBLIC_SUFFIXES = new Set([
  "co",
  "com",
  "org",
  "net",
  "gov",
  "edu",
  "ac",
  "or",
  "ne",
  "go",
  "gr",
  "ed",
  "ad",
]);

/**
 * Multi-tenant hosting platforms where distinct subdomains or paths belong to independent
 * authors/publications. Never collapse these to a single apex domain in the domain index
 * or per-domain Starter Pack deduplication.
 */
const MULTI_TENANT_PLATFORM_HOSTS = new Set([
  "github.com",
  "github.io",
  "gitlab.io",
  "substack.com",
  "medium.com",
  "blogspot.com",
  "wordpress.com",
  "tumblr.com",
  "hatenablog.com",
  "hatenablog.jp",
  "hatenadiary.jp",
  "hatenadiary.com",
  "note.com",
  "zenn.dev",
  "qiita.com",
  "tistory.com",
  "velog.io",
  "youtube.com",
  "bilibili.com",
  "t.me",
  "reddit.com",
  "podcasts.apple.com",
  "netlify.app",
  "vercel.app",
  "pages.dev",
  "bearblog.dev",
  "buttondown.com",
  "buttondown.email",
  "world.hey.com",
  "quaily.com",
  "persumi.com",
  "devblogs.microsoft.com",
  "blogs.msdn.microsoft.com",
  "chiark.greenend.org.uk",
  "utcc.utoronto.ca",
  "micro.blog",
  "ghost.io",
  "hashnode.dev",
  "dev.to",
  "notion.site",
  "cnblogs.com",
  "csdn.net",
  "juejin.cn",
  "zhihu.com",
  "jianshu.com",
  "mp.weixin.qq.com",
  "feedburner.com",
  "feeds.feedburner.com",
  "feeds2.feedburner.com",
  "feedpress.me",
  "feedblitz.com",
  "feeds.feedblitz.com",
  "feeds.a.dj.com",
  "feeds.content.dowjones.io",
  "feeds.simplecast.com",
  "feeds.transistor.fm",
  "feeds.megaphone.fm",
  "feeds.fireside.fm",
  "feeds.redcircle.com",
  "feeds.acast.com",
  "rss.acast.com",
  "rss.art19.com",
  "anchor.fm",
  "audioboom.com",
  "omnycontent.com",
  "libsyn.com",
  "buzzsprout.com",
  "podbean.com",
  "feed.podbean.com",
  "ximalaya.com",
  "xyzfm.space",
]);

const SOCIAL_AGGREGATOR_HOSTS = new Set([
  "news.ycombinator.com",
  "lobste.rs",
  "b.hatena.ne.jp",
  "journalduhacker.net",
  "news.hada.io",
  "kagi.com",
  "x.com",
  "twitter.com",
  "t.co",
  "reddit.com",
  "old.reddit.com",
  "youtu.be",
  "youtube.com",
  "en.wikipedia.org",
  "wikipedia.org",
  "arxiv.org",
  "github.com",
]);

const THIRD_PARTY_PROXY_HOST_PATTERNS: readonly RegExp[] = [
  /(?:^|\.)rsshub\.app$/i,
  /(?:^|\.)rsshub\.bestblogs\.dev$/i,
  /^rsshub\./i,
  /\.rsshub\./i,
  /(?:^|\.)wechat2rss\./i,
  /(?:^|\.)wewe-rss\./i,
  /(?:^|\.)werss\./i,
  /(?:^|\.)rss\.qiaomu\.ai$/i,
  /(?:^|\.)feedx\.net$/i,
  /^rss\.lilydjwg\.me$/i,
  /(?:^|\.)feed43\.com$/i,
  /(?:^|\.)fetchrss\.com$/i,
  /(?:^|\.)politepol\.com$/i,
  /(?:^|\.)rss\.app$/i,
  /(?:^|\.)morss\.it$/i,
  /(?:^|\.)rss-bridge\./i,
];

const FETCH_DEFAULT_TIMEOUT_MS = 6_000;
const FETCH_BOOTSTRAP_TIMEOUT_MS = 2_000;
const PROBE_FETCH_TIMEOUT_MS = 4_500;
const PROBE_MAX_BODY_BYTES = 256 * 1024;
const APPLE_ITUNES_UA =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15";
const APPLE_STOREFRONT_ACCEPT_LANGUAGE: Readonly<Record<string, string>> = {
  us: "en-US,en;q=0.9",
  cn: "zh-CN,zh;q=0.9,en;q=0.5",
  tw: "zh-TW,zh;q=0.9,en;q=0.5",
  jp: "ja-JP,ja;q=0.9,en;q=0.5",
  kr: "ko-KR,ko;q=0.9,en;q=0.5",
  fr: "fr-FR,fr;q=0.9,en;q=0.5",
  de: "de-DE,de;q=0.9,en;q=0.5",
  es: "es-ES,es;q=0.9,en;q=0.5",
  br: "pt-BR,pt;q=0.9,en;q=0.5",
  ru: "ru-RU,ru;q=0.9,en;q=0.5",
  sa: "ar-SA,ar;q=0.9,en;q=0.5",
};
const MAX_SNAPSHOT_ITEMS_PER_LANGUAGE = 200;
const MAX_SNAPSHOT_TOTAL_ITEMS = 1_200;
const MAX_SNAPSHOT_WRITERS = 300;
export const MAX_DOMAIN_INDEX_ENTRIES = 20_000;
export const MAX_SEARCH_INDEX_ENTRIES = 10_000;
const MAX_PROBE_STATE_ENTRIES = 2_000;
const RSSHUB_LIVE_ROUTES_CAP = 36;

export type FeedSourceKind = "feed" | "writer" | "newsletter" | "podcast" | "video" | "channel";
export type FeedTransportKind = "direct_rss" | "rsshub";
export type FeedResolveQueryKind = "rsshub" | "url" | "keyword";
export type FetchLike = (input: RequestInfo | URL, init?: RequestInit) => Promise<Response>;
export type LocalizedTextMap = Record<string, string>;

export interface FeedDirectoryItemDTO {
  id: string;
  title: string;
  subtitle: string;
  feed_url: string;
  fallback_feed_url: string | null;
  site_url: string;
  site_domain: string;
  language: string;
  categories: string[];
  source_kind: FeedSourceKind;
  transport: FeedTransportKind;
  author_id?: string | null;
  icon_url?: string | null;
  featured_rank: number;
  subscriber_count: number | null;
  origin_source?: string;
  rank?: number;
  authority_score?: number;
  source_badge?: string | null;
  provenance_sources?: string[];
  recent_posts_7d?: number | null;
  last_published_at?: string | null;
  verified_at?: string | null;
}

export interface PlatformRouteBuilderDTO {
  id: string;
  platform: string;
  icon: string;
  placeholder: string;
  example: string;
  hint: string;
  route_template: string;
  site_domain: string;
  languages: string[];
}

export interface FeedStarterPackDefinitionDTO {
  id: string;
  slug: string;
  title: LocalizedTextMap;
  subtitle: LocalizedTextMap;
  icon: string;
  accent_token: string;
  languages: string[];
  item_ids: string[];
}

export interface FeedStarterPackDTO extends FeedStarterPackDefinitionDTO {
  items: FeedDirectoryItemDTO[];
}

export interface StarterPackRecipeConfig {
  id: string;
  slug: string;
  icon: string;
  accent_token: string;
  title: LocalizedTextMap;
  subtitle: LocalizedTextMap;
  languages: string[];
  categories: string[];
  source_kinds?: FeedSourceKind[];
  preferred_provenance?: string[];
  max_items: number;
  max_per_domain: number;
  min_items?: number;
}

export interface AuthoritativeSourceManifestEntry {
  id: string;
  tier: "realtime" | "registry" | "rsshub";
  refresh_hours: number;
  license: "official_api" | "MIT" | "CC0-1.0";
  format: string;
  url?: string;
  urls?: string[];
  path?: string;
  paths?: string[];
  fallback_path?: string;
  top_chart_url_template?: string;
  genre_chart_url_template?: string;
  lookup_url_template?: string;
  storefronts?: string[];
  genres?: string[];
  country_feeds?: Array<{ language: string; url: string }>;
  languages: string[];
}

export interface FeedDirectoryConfig {
  schema_version: number;
  contract_version: typeof FEED_DIRECTORY_CONTRACT_VERSION;
  route_builders: PlatformRouteBuilderDTO[];
  starter_pack_recipes: StarterPackRecipeConfig[];
  authoritative_sources_manifest: AuthoritativeSourceManifestEntry[];
}

export interface FeedDirectoryLanguageCountDTO {
  code: string;
  count: number;
}

export interface FeedDirectoryResponseDTO {
  contract_version: typeof FEED_DIRECTORY_CONTRACT_VERSION;
  capabilities: {
    rsshub_enabled: boolean;
  };
  available_languages: FeedDirectoryLanguageCountDTO[];
  available_categories: string[];
  items: FeedDirectoryItemDTO[];
  writers: FeedDirectoryItemDTO[];
  route_builders: PlatformRouteBuilderDTO[];
  starter_packs: FeedStarterPackDTO[];
  generated_at: string;
}

export interface FeedResolveCandidateDTO {
  id: string;
  title: string;
  subtitle: string;
  feed_url: string;
  fallback_feed_url?: string | null;
  site_url: string;
  site_domain: string;
  language?: string | null;
  categories: string[];
  source_kind: FeedSourceKind;
  transport: FeedTransportKind;
  icon_url?: string | null;
  discovered_via: string;
}

export interface FeedResolveResponseDTO {
  contract_version: typeof FEED_DIRECTORY_CONTRACT_VERSION;
  query_kind: FeedResolveQueryKind;
  candidates: FeedResolveCandidateDTO[];
  route_builders: PlatformRouteBuilderDTO[];
}

export interface LiveDirectorySnapshot {
  schema_version: typeof DIRECTORY_LIVE_SCHEMA_VERSION;
  generated_at: string;
  realtime_synced_at: string;
  registry_synced_at: string;
  items: FeedDirectoryItemDTO[];
  writers: FeedDirectoryItemDTO[];
  starter_packs: FeedStarterPackDTO[];
  route_builders: PlatformRouteBuilderDTO[];
}

export interface LiveDomainIndexSnapshot {
  schema_version: typeof DIRECTORY_LIVE_SCHEMA_VERSION;
  generated_at: string;
  domains: Record<string, string>;
}

export interface LiveSearchIndexEntry {
  id: string;
  title: string;
  subtitle: string;
  feed_url: string;
  site_url: string;
  site_domain: string;
  language: string | null;
  categories: string[];
  source_kind: FeedSourceKind;
  transport: FeedTransportKind;
}

export interface LiveSearchIndexSnapshot {
  schema_version: typeof DIRECTORY_LIVE_SCHEMA_VERSION;
  generated_at: string;
  items: LiveSearchIndexEntry[];
}

export interface FeedProbeStateEntry {
  etag?: string | null;
  last_modified?: string | null;
  last_probed_at: string;
  verified_at?: string | null;
  recent_posts_7d?: number | null;
  last_published_at?: string | null;
  consecutive_failures: number;
  last_status?: number | null;
  discovered_title?: string | null;
  discovered_subtitle?: string | null;
  discovered_icon_url?: string | null;
}

export interface DirectoryProbeState {
  schema_version: 1;
  updated_at: string;
  entries: Record<string, FeedProbeStateEntry>;
}

export interface DirectorySyncEnv extends RssHubEnv {
  DJANGO_BACKEND?: unknown;
  BACKEND_ORIGIN?: string;
  WORKER_SHARED_SECRET?: string;
  INTERNAL_WORKER_SECRET?: string;
  READERPOD_ENVIRONMENT?: string;
  PROD_PUBLIC_CONTENT_BUCKET?: R2Bucket;
}

export function isStagingDirectoryEnv(env: DirectorySyncEnv | undefined): boolean {
  return (env?.READERPOD_ENVIRONMENT || "").trim().toLowerCase() === "staging";
}

type OutboundSlotRunner = <T>(fn: () => Promise<T>) => Promise<T>;

/**
 * Bounded concurrency pool: runs at most `concurrency` tasks at once while preserving
 * input order. Callers should create per-request `AbortController` timers inside `fn`
 * so timeout clocks start ONLY after acquiring a slot.
 */
export async function mapWithConcurrency<T, R>(
  items: readonly T[],
  concurrency: number,
  fn: (item: T, index: number) => Promise<R>
): Promise<PromiseSettledResult<R>[]> {
  if (items.length === 0) return [];
  const limit = Math.max(1, Math.min(Math.floor(concurrency), items.length));
  const results = new Array<PromiseSettledResult<R>>(items.length);
  let nextIndex = 0;

  const worker = async (): Promise<void> => {
    while (nextIndex < items.length) {
      const currentIndex = nextIndex;
      nextIndex += 1;
      try {
        const value = await fn(items[currentIndex], currentIndex);
        results[currentIndex] = { status: "fulfilled", value };
      } catch (reason) {
        results[currentIndex] = { status: "rejected", reason };
      }
    }
  };

  await Promise.all(Array.from({ length: limit }, () => worker()));
  return results;
}

function createOutboundSlotRunner(concurrency: number): OutboundSlotRunner {
  const limit = Math.max(1, Math.floor(concurrency));
  let active = 0;
  const waiters: Array<() => void> = [];

  const acquire = async (): Promise<void> => {
    if (active < limit) {
      active += 1;
      return;
    }
    await new Promise<void>((resolve) => {
      waiters.push(resolve);
    });
    active += 1;
  };

  const release = (): void => {
    active -= 1;
    const next = waiters.shift();
    if (next) next();
  };

  return async <T>(fn: () => Promise<T>): Promise<T> => {
    await acquire();
    try {
      return await fn();
    } finally {
      release();
    }
  };
}

function createScopedAbortController(
  timeoutMs: number,
  outerSignal?: AbortSignal
): { controller: AbortController; cleanup: () => void } {
  const controller = new AbortController();
  const onOuterAbort = (): void => {
    controller.abort();
  };
  if (outerSignal) {
    if (outerSignal.aborted) {
      controller.abort();
    } else {
      outerSignal.addEventListener("abort", onOuterAbort, { once: true });
    }
  }
  const timer = setTimeout(() => controller.abort(), Math.max(1, timeoutMs));
  const cleanup = (): void => {
    clearTimeout(timer);
    if (outerSignal) {
      outerSignal.removeEventListener("abort", onOuterAbort);
    }
  };
  return { controller, cleanup };
}

interface DirectorySyncLockRecord {
  holder_id: string;
  acquired_at: string;
  expires_at: string;
  mode: string;
  released?: boolean;
}

/**
 * Acquires a best-effort R2 lease (`feeds/directory-live/sync-lock.json`, 5m TTL) using
 * conditional R2 `onlyIf` writes when available so concurrent isolates do not stampede
 * background stale-while-revalidate directory refreshes.
 */
export async function acquireDirectorySyncLock(
  bucket: R2Bucket | undefined,
  nowMs: number,
  mode: string
): Promise<{ acquired: boolean; holderId: string | null }> {
  if (!bucket) return { acquired: false, holderId: null };
  try {
    const existing = await bucket.get(DIRECTORY_SYNC_LOCK_R2_KEY);
    if (existing) {
      const existingData = (await existing.json().catch(() => null)) as DirectorySyncLockRecord | null;
      if (existingData && !existingData.released) {
        const expiresAtMs =
          Date.parse(existingData.expires_at) ||
          (Date.parse(existingData.acquired_at) || 0) + DIRECTORY_SYNC_LOCK_TTL_MS;
        if (Number.isFinite(expiresAtMs) && expiresAtMs > nowMs) {
          return { acquired: false, holderId: null };
        }
      }
    }

    const holderId = crypto.randomUUID();
    const lockRecord: DirectorySyncLockRecord = {
      holder_id: holderId,
      acquired_at: new Date(nowMs).toISOString(),
      expires_at: new Date(nowMs + DIRECTORY_SYNC_LOCK_TTL_MS).toISOString(),
      mode,
    };

    const putOpts: R2PutOptions = {
      httpMetadata: { contentType: "application/json; charset=utf-8" },
      ...(existing
        ? existing.etag
          ? { onlyIf: { etagMatches: existing.etag } }
          : {}
        : { onlyIf: { etagDoesNotMatch: "*" } }),
    };

    const putResult = await bucket.put(
      DIRECTORY_SYNC_LOCK_R2_KEY,
      JSON.stringify(lockRecord),
      putOpts
    );
    if (putResult === null) {
      return { acquired: false, holderId: null };
    }
    return { acquired: true, holderId };
  } catch (err) {
    console.warn(
      JSON.stringify({
        event: "directory_sync_lock_acquire_error",
        error: err instanceof Error ? err.message : String(err),
      })
    );
    return { acquired: false, holderId: null };
  }
}

export async function releaseDirectorySyncLock(
  bucket: R2Bucket | undefined,
  holderId: string | null
): Promise<void> {
  if (!bucket || !holderId) return;
  try {
    if (typeof bucket.delete === "function") {
      await bucket.delete(DIRECTORY_SYNC_LOCK_R2_KEY);
    } else {
      const released: DirectorySyncLockRecord = {
        holder_id: holderId,
        acquired_at: "1970-01-01T00:00:00.000Z",
        expires_at: "1970-01-01T00:00:00.000Z",
        mode: "released",
        released: true,
      };
      await bucket.put(DIRECTORY_SYNC_LOCK_R2_KEY, JSON.stringify(released), {
        httpMetadata: { contentType: "application/json; charset=utf-8" },
      });
    }
  } catch {
    // Non-fatal: 5m TTL is the safety backstop.
  }
}

export interface DirectoryCandidate {
  id?: string;
  title: string;
  subtitle: string;
  feed_url: string;
  fallback_feed_url?: string | null;
  site_url: string;
  site_domain: string;
  language: string;
  categories: string[];
  source_kind: FeedSourceKind;
  transport: FeedTransportKind;
  author_id?: string | null;
  icon_url?: string | null;
  subscriber_count?: number | null;
  provenance: string;
  source_badge?: string | null;
  chart_rank?: number | null;
  trend_points?: number;
  trend_hits?: number;
  db_authority_score?: number | null;
  avg_quality_score?: number | null;
  recent_posts_7d?: number | null;
  last_published_at?: string | null;
  verified_at?: string | null;
  is_official_aggregator?: boolean;
  is_writer_entry?: boolean;
}

export interface DomainTrendSignal {
  domain: string;
  siteUrl: string;
  sourceId: string;
  badge: string;
  language: string;
  points: number;
  hits: number;
  categories: string[];
  publishedAt: string | null;
  sampleTitle: string;
  authorName: string | null;
  treatAsWriter: boolean;
}

interface RegistryCacheSourceEntry {
  etag: string | null;
  last_modified: string | null;
  fetched_at: string;
  candidates: DirectoryCandidate[];
  domain_index_entries?: Record<string, string>;
}

interface DirectoryRegistryCache {
  schema_version: 1;
  updated_at: string;
  sources: Record<string, RegistryCacheSourceEntry>;
}

interface AppleMarketingChartResult {
  id?: string;
  name?: string;
  artistName?: string;
  url?: string;
  genres?: Array<{ name?: string }>;
}

interface AppleMarketingChartResponse {
  feed?: {
    results?: AppleMarketingChartResult[];
  };
}

interface AppleItunesRssGenreEntry {
  id?: {
    label?: string;
    attributes?: {
      "im:id"?: string;
    };
  };
  "im:name"?: { label?: string };
  "im:artist"?: { label?: string };
  category?: { attributes?: { label?: string } };
}

interface AppleItunesRssGenreResponse {
  feed?: {
    entry?: AppleItunesRssGenreEntry | AppleItunesRssGenreEntry[];
  };
}

interface ItunesLookupPodcast {
  collectionId?: number;
  trackId?: number;
  collectionName?: string;
  trackName?: string;
  artistName?: string;
  feedUrl?: string;
  collectionViewUrl?: string;
  trackViewUrl?: string;
  primaryGenreName?: string;
  artworkUrl600?: string;
  artworkUrl100?: string;
}

interface ItunesLookupResponse {
  results?: ItunesLookupPodcast[];
}

interface RssHubApiRouteEntry {
  name?: string;
  example?: string;
  description?: string;
  categories?: string[];
  features?: {
    requireConfig?: boolean | unknown[];
    requirePuppeteer?: boolean;
    antiCrawler?: boolean;
  };
}

interface RssHubApiNamespaceEntry {
  name?: string;
  url?: string;
  lang?: string;
  categories?: string[];
  routes?: Record<string, RssHubApiRouteEntry>;
}

interface DiscoverAuthoritySourceRow {
  feed_url?: string;
  site_url?: string;
  site_domain?: string;
  title?: string;
  subtitle?: string;
  icon_url?: string | null;
  language?: string;
  categories?: string[];
  topics?: string[];
  source_kind?: string;
  transport?: string;
  avg_quality_score?: number | null;
  recent_posts_7d?: number | null;
  recent_posts_30d?: number | null;
  last_published_at?: string | null;
  trend_hits_30d?: number | null;
  active_subscribers?: number | null;
  authority_score?: number | null;
}

interface DiscoverAuthorityWriterRow {
  id?: string;
  name?: string;
  display_name?: string;
  domain?: string;
  primary_domain?: string;
  publication?: string;
  bio?: string;
  avatar_url?: string | null;
  icon_url?: string | null;
  feed_url?: string;
  site_url?: string;
  language?: string;
  categories?: string[];
  topics?: string[];
  article_count?: number | null;
  recent_posts_30d?: number | null;
  last_published_at?: string | null;
  authority_score?: number | null;
}

interface DiscoverAuthorityResponse {
  generated_at?: string;
  sources?: DiscoverAuthoritySourceRow[];
  writers?: DiscoverAuthorityWriterRow[];
}

export interface SyncLiveDirectoryOptions {
  mode?: "full" | "realtime" | "fast_bootstrap";
  langs?: string[] | null;
  bootstrapBudgetMs?: number;
  fetchImpl?: FetchLike;
  ctx?: Pick<ExecutionContext, "waitUntil">;
  now?: Date;
  probeBatchSize?: number;
  maxDomainDiscoveryProbes?: number;
  storefronts?: string[];
}

export interface SyncLiveDirectoryResult {
  snapshot: LiveDirectorySnapshot;
  domainIndex: LiveDomainIndexSnapshot;
  searchIndex: LiveSearchIndexSnapshot;
  sourceStats: Record<string, number>;
  probedCount: number;
  droppedDeadCount: number;
}

const DIRECTORY_CONFIG = rawDirectoryConfig as FeedDirectoryConfig;

export function getFeedDirectoryConfig(): FeedDirectoryConfig {
  return DIRECTORY_CONFIG;
}

export function normalizeLanguageCode(raw: string): string {
  const cleaned = raw.trim().replace(/_/g, "-");
  if (!cleaned) return "";
  const lower = cleaned.toLowerCase();
  if (lower === "all" || lower === "*") return "all";
  const parts = lower.split("-").filter(Boolean);
  const primary = parts[0] || "";
  if (!primary) return "";
  if (primary === "zh" || primary === "cmn") {
    if (
      parts.includes("hant") ||
      parts.includes("tw") ||
      parts.includes("hk") ||
      parts.includes("mo")
    ) {
      return "zh-Hant";
    }
    return "zh-Hans";
  }
  return primary;
}

export function parseLanguageFilter(raw: string | string[] | null | undefined): string[] | null {
  const tokens: string[] = [];
  if (Array.isArray(raw)) {
    for (const part of raw) {
      if (typeof part === "string") {
        tokens.push(...part.split(","));
      }
    }
  } else if (typeof raw === "string") {
    tokens.push(...raw.split(","));
  }
  const normalized: string[] = [];
  const seen = new Set<string>();
  for (const token of tokens) {
    const code = normalizeLanguageCode(token);
    if (!code) continue;
    if (code === "all") return null;
    const key = code.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    normalized.push(code);
  }
  return normalized.length > 0 ? normalized : null;
}

export function normalizeCategorySlug(raw: string | null | undefined): string | null {
  const lower = (raw || "").trim().toLowerCase();
  if (!lower || lower === "all") return null;
  switch (lower) {
    case "popular":
    case "trending":
    case "featured":
      return "popular";
    case "writers":
    case "writer":
    case "blogs":
    case "blog":
    case "newsletter":
    case "newsletters":
    case "independent":
      return "writers";
    case "ai-tech":
    case "ai":
    case "artificial intelligence":
    case "machine learning":
    case "llm":
    case "tech":
    case "technology":
    case "tech & startups":
    case "startups":
    case "科技":
    case "人工智能":
      return "ai-tech";
    case "engineering":
    case "programming":
    case "dev":
    case "developer":
    case "developers":
    case "software":
    case "systems":
    case "security":
    case "open source":
    case "programming & dev":
    case "编程":
    case "开发":
    case "工程":
    case "技术":
    case "前端":
    case "后端":
    case "架构":
      return "engineering";
    case "science":
    case "research":
    case "learning":
    case "math":
    case "physics":
    case "biology":
    case "knowledge":
    case "科学":
    case "科研":
      return "science";
    case "finance":
    case "business":
    case "economics":
    case "economy":
    case "markets":
    case "investing":
    case "商业":
    case "经济":
    case "金融":
    case "投资":
    case "财经":
      return "finance";
    case "design":
    case "product":
    case "ux":
    case "ui":
    case "ui/ux":
    case "design & product":
    case "设计":
    case "产品":
      return "design";
    case "news":
    case "world":
    case "general":
    case "politics":
    case "actualités":
    case "noticias":
    case "新闻":
    case "资讯":
    case "媒体":
      return "news";
    case "culture":
    case "essays":
    case "humanities":
    case "society":
    case "society & culture":
    case "lifestyle":
    case "life":
    case "books":
    case "history":
    case "philosophy":
    case "人文":
    case "随笔":
    case "生活":
    case "读书":
    case "文化":
      return "culture";
    case "podcasts":
    case "podcast":
    case "audio":
    case "播客":
      return "podcasts";
    case "channels-video":
    case "channels":
    case "channel":
    case "video":
    case "videos":
    case "youtube":
    case "视频":
      return "channels-video";
    default:
      return lower;
  }
}

export function mapKeywordsToCanonicalCategories(raw: string): string[] {
  const trimmed = raw.trim().toLowerCase();
  if (!trimmed) return [];
  const direct = normalizeCategorySlug(trimmed);
  if (direct && PREFERRED_DIRECTORY_CATEGORIES.includes(direct)) {
    return [direct];
  }
  const matched: string[] = [];
  if (/\b(?:ai|llm|ml|gpt|machine\s*learning|deep\s*learning|neural|tech|startup|gadget|apple|android|mobile|hardware|cloud)\b|人工智能|人工智慧|大模型|科技|数码|數碼|创业|創業|テクノロジー/i.test(trimmed)) {
    matched.push("ai-tech");
  }
  if (/\b(?:rust|golang|python|swift|typescript|javascript|linux|kernel|database|db|compiler|devops|k8s|security|infosec|distributed|webdev|frontend|backend|coding|code|programming|engineering|software|developer|foss|open\s*source|git|unix|sysadmin|networking|a11y)\b|编程|編程|开源|開源|前端|后端|後端|运维|運維|安全|架构|架構|开发|開發|技术|技術|エンジニア|開発|개발/i.test(trimmed)) {
    matched.push("engineering");
  }
  if (/\b(?:science|physics|math|biology|chemistry|space|astronomy|medicine|neuro|climate|research|academic|paper)\b|科学|科學|物理|数学|數學|生物|科普|科学技術/i.test(trimmed)) {
    matched.push("science");
  }
  if (/\b(?:finance|business|econom|market|stock|invest|vc|money|fintech|startup|management|leadership|strategy)\b|商业|商業|财经|財經|金融|经济|經濟|投资|投資|経済|ビジネス/i.test(trimmed)) {
    matched.push("finance");
  }
  if (/\b(?:design|ux|ui|typography|css|product|figma|creative|architecture|visual|art|photo)\b|设计|設計|交互|产品|產品|摄影|攝影|デザイン/i.test(trimmed)) {
    matched.push("design");
  }
  if (/\b(?:news|world|politic|journal|daily|press|report|headline|global|current|media|economie|monde|politique|internacional|actualidad)\b|新闻|新聞|时事|時事|国际|國際|报道|報導|媒体|媒體|ニュース/i.test(trimmed)) {
    matched.push("news");
  }
  if (/\b(?:podcast|audio|radio)\b|播客|电台|電台|ポッドキャスト/i.test(trimmed)) {
    matched.push("podcasts");
  }
  if (/\b(?:essay|culture|book|literature|history|philosophy|society|film|movie|music|travel|food|life|personal|diary|humanities|art|reading)\b|人文|文化|历史|歷史|哲学|哲學|读书|讀書|随笔|隨筆|生活|日记|日記|映画|カルチャー/i.test(trimmed)) {
    matched.push("culture");
  }
  return matched;
}

export function mapKeywordToCanonicalCategory(raw: string): string | null {
  return mapKeywordsToCanonicalCategories(raw)[0] ?? null;
}

export function isThirdPartyFeedProxyUrl(rawUrl: string): boolean {
  try {
    const parsed = new URL(rawUrl);
    const host = parsed.hostname.toLowerCase().replace(/\.$/, "");
    if (!host) return true;
    return THIRD_PARTY_PROXY_HOST_PATTERNS.some((pattern) => pattern.test(host));
  } catch {
    return true;
  }
}

export function normalizeDomain(rawHost: string): string {
  return rawHost.trim().toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
}

export function registrableDomain(rawHost: string): string {
  const host = normalizeDomain(rawHost);
  if (!host || !host.includes(".")) return host;
  const labels = host.split(".").filter(Boolean);
  if (labels.length <= 2) return host;
  const last = labels[labels.length - 1];
  const secondLast = labels[labels.length - 2];
  if (last.length === 2 && SECOND_LEVEL_PUBLIC_SUFFIXES.has(secondLast)) {
    return labels.slice(-3).join(".");
  }
  return labels.slice(-2).join(".");
}

export function isMultiTenantPlatformHost(rawHost: string): boolean {
  const host = normalizeDomain(rawHost);
  if (!host) return false;
  if (MULTI_TENANT_PLATFORM_HOSTS.has(host)) return true;
  const apex = registrableDomain(host);
  return MULTI_TENANT_PLATFORM_HOSTS.has(apex);
}

/**
 * Returns true when `rawHost` is a shared multi-tenant platform root or generic feed-CDN host
 * (e.g. `buttondown.com`, `bearblog.dev`, `substack.com`, `feeds.feedburner.com`).
 * Distinct tenant subdomains (e.g. `alice.github.io`, `addyo.substack.com`) return false and
 * remain eligible for exact-host `v2-domain-index.json` lookup.
 */
export function isSharedRootDomainIndexHost(rawHost: string): boolean {
  const host = normalizeDomain(rawHost);
  if (!host) return true;
  return MULTI_TENANT_PLATFORM_HOSTS.has(host);
}

/**
 * Returns true when a feed or site URL points to a user-scoped path (`/~user/`, `/u/user/`,
 * `/users/user/`, `/@user/`) on a shared host, so one user's feed never hijacks the host's
 * root `v2-domain-index.json` entry.
 */
export function isUserScopedPathUrl(rawUrl: string): boolean {
  try {
    const pathname = new URL(rawUrl).pathname;
    return /(?:^|\/)(?:~[^/]+|u\/[^/]+|users\/[^/]+|@[^/]+)(?:\/|$)/i.test(pathname);
  } catch {
    return false;
  }
}

export function canonicalFeedKey(rawUrl: string): string {
  const trimmed = rawUrl.trim();
  if (!trimmed) return "";
  if (isRssHubUrl(trimmed)) {
    return (parseSafeRssHubUrl(trimmed)?.canonicalUrl ?? trimmed).toLowerCase();
  }
  try {
    const parsed = new URL(trimmed);
    const host = parsed.hostname.toLowerCase();
    const pathname = parsed.pathname.replace(/\/+$/, "") || "/";
    const keptParams = new URLSearchParams();
    const sortedEntries = Array.from(parsed.searchParams.entries()).sort(([a], [b]) =>
      a.localeCompare(b)
    );
    for (const [k, v] of sortedEntries) {
      if (/^(?:utm_|fbclid|gclid|ref|source)$/i.test(k)) continue;
      keptParams.append(k, v);
    }
    const qs = keptParams.toString();
    return `${parsed.protocol.toLowerCase()}//${host}${pathname}${qs ? `?${qs}` : ""}`;
  } catch {
    return trimmed.toLowerCase();
  }
}

function makeDeterministicFeedId(prefix: string, feedUrl: string): string {
  const key = canonicalFeedKey(feedUrl);
  let hash = 2166136261;
  for (let i = 0; i < key.length; i += 1) {
    hash ^= key.charCodeAt(i);
    hash = Math.imul(hash, 16777619);
  }
  const hex = (hash >>> 0).toString(16).padStart(8, "0");
  const slug = key
    .replace(/^https?:\/\/|^rsshub:\/\//i, "")
    .replace(/[^a-z0-9]+/gi, "-")
    .replace(/^-|-$/g, "")
    .slice(0, 32)
    .toLowerCase();
  return `${prefix}-${slug || "feed"}-${hex}`;
}

function extractDomainAndSite(
  rawSiteUrl: string | null | undefined,
  fallbackFeedUrl: string
): { siteUrl: string; siteDomain: string } {
  const trimmed = (rawSiteUrl || "").trim();
  if (trimmed && isSafePublicHttpUrl(trimmed)) {
    try {
      const parsed = new URL(trimmed);
      parsed.searchParams.delete("uo");
      const siteDomain = normalizeDomain(parsed.hostname);
      if (siteDomain.includes(".")) {
        return { siteUrl: parsed.toString(), siteDomain };
      }
    } catch {
      // Fall through to feed origin
    }
  }
  if (isRssHubUrl(fallbackFeedUrl)) {
    const parsed = parseSafeRssHubUrl(fallbackFeedUrl);
    if (parsed) {
      const origin = resolveRssHubUpstreamOrigin(parsed.namespace, null);
      return {
        siteUrl: origin.siteUrl ?? "",
        siteDomain: origin.siteDomain ?? parsed.namespace,
      };
    }
    return { siteUrl: "", siteDomain: "" };
  }
  try {
    const parsedFeed = new URL(fallbackFeedUrl);
    const siteDomain = normalizeDomain(parsedFeed.hostname);
    return {
      siteUrl: parsedFeed.origin,
      siteDomain,
    };
  } catch {
    return { siteUrl: "", siteDomain: "" };
  }
}

function normalizeSourceKind(raw: string | null | undefined, fallback: FeedSourceKind = "feed"): FeedSourceKind {
  const lower = (raw || "").trim().toLowerCase();
  switch (lower) {
    case "feed":
    case "writer":
    case "newsletter":
    case "podcast":
    case "video":
    case "channel":
      return lower;
    case "blog":
    case "author":
      return "writer";
    case "audio":
      return "podcast";
    default:
      return fallback;
  }
}

function normalizeIsoTimestamp(raw: string | null | undefined): string | null {
  if (!raw || typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const ms = Date.parse(trimmed);
  if (!Number.isFinite(ms)) return null;
  return new Date(ms).toISOString();
}

function cleanText(raw: string | null | undefined, maxLen: number): string {
  if (!raw || typeof raw !== "string") return "";
  return stripHtmlToPlainText(raw).replace(/\s+/g, " ").trim().slice(0, maxLen);
}

const RAW_URL_TITLE_RE = /^(?:https?|rsshub|feed|ftp):\/\/|^(?:javascript|data|mailto|vbscript):/i;
const BARE_URL_PATH_TITLE_RE = /^www\.[^\s/]+\/[^\s]*$/i;
const UNKNOWN_AUTHOR_TITLE_RE = /^unknown\s+author(?:\s*\(|$)/i;
const PLACEHOLDER_AUTHOR_RE = /^(?:unknown(?:\s+author)?|anonymous|none|null|n\/a|no\s+author|-+)$/i;
const NOISY_RSSHUB_ROUTE_TITLE_RE =
  /公告|活动|商店更新|开放平台|系统通知|维护通知|招聘|促销|抽奖|优惠券|报名|\b(?:announcements?|changelog|store\s+updates?|open\s+platform|maintenance\s+notice|events?\s+calendar)\b/i;

/**
 * Strictly validates an optional feed/writer icon URL: public `https://` only, zero credentials,
 * zero private/loopback/link-local SSRF targets, zero `javascript:`/`data:`/`http:` URLs.
 */
export function sanitizeSafeHttpsIconUrl(raw: string | null | undefined): string | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed || trimmed.length > 2048) return null;
  if (!/^https:\/\//i.test(trimmed)) return null;
  if (!isSafePublicHttpUrl(trimmed)) return null;
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol !== "https:") return null;
    if (parsed.username || parsed.password) return null;
    return parsed.toString();
  } catch {
    return null;
  }
}

/**
 * Returns `true` when a candidate title is empty, a raw URL (`https://...`), or an unresolved
 * `"Unknown author (...)"` placeholder that must never appear in the Feeds Directory.
 */
export function isDirtyDirectoryTitle(raw: string | null | undefined): boolean {
  const cleaned = cleanText(raw, 160);
  if (!cleaned) return true;
  if (RAW_URL_TITLE_RE.test(cleaned)) return true;
  if (BARE_URL_PATH_TITLE_RE.test(cleaned)) return true;
  if (UNKNOWN_AUTHOR_TITLE_RE.test(cleaned)) return true;
  return false;
}

/**
 * Strips `"Unknown author "` wrappers and drops placeholder author names (such as Kagi Small Web's
 * `"Unknown author"`) so trend resolution never produces `"Unknown author (domain)"` titles.
 */
function sanitizeTrendAuthorName(raw: string | null | undefined): string | null {
  const cleaned = cleanText(raw, 100);
  if (!cleaned) return null;
  const wrappedParen = /^unknown\s+author\s*\(([^)]+)\)\s*$/i.exec(cleaned);
  if (wrappedParen?.[1]) {
    const inner = wrappedParen[1].trim();
    if (!inner || PLACEHOLDER_AUTHOR_RE.test(inner) || isDirtyDirectoryTitle(inner)) {
      return null;
    }
    return inner;
  }
  const stripped = cleaned.replace(/^unknown\s+author\b[\s:·\-–—]*/i, "").trim();
  if (!stripped || PLACEHOLDER_AUTHOR_RE.test(stripped) || isDirtyDirectoryTitle(stripped)) {
    return null;
  }
  return stripped;
}

/**
 * Returns `true` for noisy admin/announcement/event/changelog RSSHub routes (e.g.
 * `当当开放平台 · 公告`, `dbaplus社群 · 活动`, `商店更新`).
 */
export function isNoisyRssHubRouteTitle(raw: string | null | undefined): boolean {
  const cleaned = cleanText(raw, 160);
  if (!cleaned) return true;
  return NOISY_RSSHUB_ROUTE_TITLE_RE.test(cleaned);
}

/**
 * Sanitizes bare `&` characters in OPML/XML documents while preserving valid XML entities
 * (`&amp;`, `&lt;`, `&gt;`, `&quot;`, `&apos;`, `&#123;`, `&#x1F4A1;`).
 */
export function sanitizeBareAmpersands(xml: string): string {
  return xml.replace(/&(?!(?:amp|lt|gt|quot|apos|#\d+|#x[0-9a-fA-F]+);)/g, "&amp;");
}

/**
 * RFC-4180 compliant CSV parser (handles quoted fields, embedded commas, escaped `""`, CRLF).
 */
export function parseCsvRows(csvText: string): string[][] {
  const rows: string[][] = [];
  let row: string[] = [];
  let field = "";
  let inQuotes = false;

  for (let i = 0; i < csvText.length; i += 1) {
    const ch = csvText[i];
    const next = csvText[i + 1];
    if (inQuotes) {
      if (ch === '"' && next === '"') {
        field += '"';
        i += 1;
      } else if (ch === '"') {
        inQuotes = false;
      } else {
        field += ch;
      }
      continue;
    }
    if (ch === '"') {
      inQuotes = true;
    } else if (ch === ",") {
      row.push(field.trim());
      field = "";
    } else if (ch === "\r" && next === "\n") {
      row.push(field.trim());
      if (row.some((cell) => cell.length > 0)) rows.push(row);
      row = [];
      field = "";
      i += 1;
    } else if (ch === "\n" || ch === "\r") {
      row.push(field.trim());
      if (row.some((cell) => cell.length > 0)) rows.push(row);
      row = [];
      field = "";
    } else {
      field += ch;
    }
  }
  row.push(field.trim());
  if (row.some((cell) => cell.length > 0)) rows.push(row);
  return rows;
}

/**
 * Parses `timqian/chinese-independent-blogs` (`blogs-original.csv`, MIT).
 */
export function parseTimqianBlogsCsv(csvText: string): DirectoryCandidate[] {
  const rows = parseCsvRows(csvText);
  if (rows.length <= 1) return [];

  const header = rows[0].map((col) => col.toLowerCase());
  const introIdx = Math.max(0, header.findIndex((h) => h.includes("intro") || h.includes("name") || h.includes("title")));
  const addrIdx = Math.max(1, header.findIndex((h) => h.includes("address") || h.includes("site") || h.includes("url")));
  const rssIdx = Math.max(2, header.findIndex((h) => h.includes("rss") || h.includes("feed")));
  const tagsIdx = Math.max(3, header.findIndex((h) => h.includes("tag")));

  const out: DirectoryCandidate[] = [];
  const seen = new Set<string>();

  for (let r = 1; r < rows.length; r += 1) {
    const cols = rows[r];
    const title = cleanText(cols[introIdx] || "", 120);
    const siteRaw = (cols[addrIdx] || "").trim();
    const feedRaw = (cols[rssIdx] || "").trim();
    const tagsRaw = cols[tagsIdx] || "";
    if (!title || isDirtyDirectoryTitle(title) || !feedRaw) continue;
    if (!isSafePublicHttpUrl(feedRaw) || isThirdPartyFeedProxyUrl(feedRaw)) continue;

    const feedKey = canonicalFeedKey(feedRaw);
    if (!feedKey || seen.has(feedKey)) continue;
    seen.add(feedKey);

    const { siteUrl, siteDomain } = extractDomainAndSite(siteRaw, feedRaw);
    if (!siteDomain) continue;

    const isTraditional = /\.(?:tw|hk|mo)$/i.test(siteDomain) || /繁體|台灣|香港/.test(`${title} ${tagsRaw}`);
    const language = isTraditional ? "zh-Hant" : "zh-Hans";

    const categories = new Set<string>(["writers"]);
    const rawTags = tagsRaw.split(/[;；,，/]+/).map((t) => t.trim()).filter(Boolean);
    for (const tag of rawTags) {
      const mapped = mapKeywordToCanonicalCategory(tag);
      if (mapped && mapped !== "popular") categories.add(mapped);
    }
    if (categories.size === 1) categories.add("culture");

    out.push({
      title,
      subtitle: rawTags.length > 0 ? rawTags.slice(0, 4).join(" · ") : siteDomain,
      feed_url: feedRaw,
      fallback_feed_url: null,
      site_url: siteUrl,
      site_domain: siteDomain,
      language,
      categories: Array.from(categories),
      source_kind: "writer",
      transport: "direct_rss",
      subscriber_count: null,
      provenance: "timqian_chinese_indie_blogs",
      is_writer_entry: true,
    });
  }

  return out;
}

/**
 * Parses `fuxiaoai/tidings-rss` (`data/feeds.json`, CC0-1.0) while strictly stripping
 * third-party proxy hosts (`rsshub.bestblogs.dev`, `wechat2rss.*`, `rsshub.app`, etc.).
 */
export function parseTidingsFeedsJson(payload: unknown): DirectoryCandidate[] {
  let rawList: unknown[] = [];
  if (Array.isArray(payload)) {
    rawList = payload;
  } else if (payload && typeof payload === "object") {
    const rec = payload as Record<string, unknown>;
    if (Array.isArray(rec.feeds)) {
      rawList = rec.feeds;
    } else if (Array.isArray(rec.items)) {
      rawList = rec.items;
    }
  }

  const out: DirectoryCandidate[] = [];
  const seen = new Set<string>();

  for (const entry of rawList) {
    if (!entry || typeof entry !== "object") continue;
    const rec = entry as Record<string, unknown>;
    const rawFeedUrl =
      typeof rec.feed_url === "string"
        ? rec.feed_url.trim()
        : typeof rec.xmlUrl === "string"
          ? rec.xmlUrl.trim()
          : typeof rec.url === "string"
            ? rec.url.trim()
            : "";
    if (!rawFeedUrl || !isSafePublicHttpUrl(rawFeedUrl) || isThirdPartyFeedProxyUrl(rawFeedUrl)) {
      continue;
    }

    const feedKey = canonicalFeedKey(rawFeedUrl);
    if (!feedKey || seen.has(feedKey)) continue;
    seen.add(feedKey);

    const rawTitle =
      typeof rec.title === "string"
        ? rec.title
        : typeof rec.name === "string"
          ? rec.name
          : "";
    const title = cleanText(rawTitle, 120);
    if (!title || isDirtyDirectoryTitle(title)) continue;

    const rawSiteUrl =
      typeof rec.site_url === "string"
        ? rec.site_url.trim()
        : typeof rec.htmlUrl === "string"
          ? rec.htmlUrl.trim()
          : "";
    const { siteUrl, siteDomain } = extractDomainAndSite(rawSiteUrl, rawFeedUrl);
    if (!siteDomain) continue;

    const rawLang =
      typeof rec.language === "string"
        ? rec.language
        : typeof rec.lang === "string"
          ? rec.lang
          : "zh-Hans";
    let language = normalizeLanguageCode(rawLang);
    if (!language || language === "all") {
      language = /[\u4e00-\u9fff]/.test(title) ? "zh-Hans" : "en";
    }
    if (language === "zh-Hans" && /\.(?:tw|hk|mo)$/i.test(siteDomain)) {
      language = "zh-Hant";
    }

    const categoryHints: string[] = [];
    if (typeof rec.category === "string") categoryHints.push(rec.category);
    if (Array.isArray(rec.categories)) {
      for (const c of rec.categories) {
        if (typeof c === "string") categoryHints.push(c);
      }
    }
    if (Array.isArray(rec.packs)) {
      for (const p of rec.packs) {
        if (typeof p === "string" && p.toLowerCase() !== "all") categoryHints.push(p);
      }
    }

    const categories = new Set<string>();
    for (const hint of categoryHints) {
      const mapped = mapKeywordToCanonicalCategory(hint);
      if (mapped && mapped !== "popular") categories.add(mapped);
    }
    if (categories.size === 0) categories.add("ai-tech");

    const rawKind = typeof rec.kind === "string" ? rec.kind.toLowerCase() : "";
    let sourceKind: FeedSourceKind = "feed";
    if (rawKind === "podcast" || categories.has("podcasts")) {
      sourceKind = "podcast";
      categories.add("podcasts");
    } else if (rawKind === "newsletter" || siteDomain.endsWith(".substack.com")) {
      sourceKind = "newsletter";
    } else if (categories.has("writers") || rawKind === "blog") {
      sourceKind = "writer";
    }

    let subtitle = cleanText(typeof rec.description === "string" ? rec.description : "", 160);
    // Avoid leaking Chinese boilerplate ("... 订阅源") onto non-Chinese feeds
    if (language !== "zh-Hans" && language !== "zh-Hant" && /订阅源\s*$/.test(subtitle)) {
      subtitle = subtitle.replace(/\s*订阅源\s*$/, "").trim();
    }
    if (!subtitle) {
      subtitle = siteDomain;
    }

    const lastPublishedAt = normalizeIsoTimestamp(
      typeof rec.latest_item_at === "string" ? rec.latest_item_at : null
    );
    const verifiedAt = normalizeIsoTimestamp(
      typeof rec.validated_at === "string" ? rec.validated_at : null
    );

    out.push({
      title,
      subtitle,
      feed_url: rawFeedUrl,
      fallback_feed_url: null,
      site_url: siteUrl,
      site_domain: siteDomain,
      language,
      categories: Array.from(categories),
      source_kind: sourceKind,
      transport: "direct_rss",
      subscriber_count: null,
      provenance: "tidings_rss",
      last_published_at: lastPublishedAt,
      verified_at: verifiedAt,
      is_writer_entry: sourceKind === "writer",
    });
  }

  return out;
}

/**
 * Strips single-line and block comments from TypeScript source
 * without corrupting `https://` inside string literals.
 */
function stripTsCommentsPreservingStrings(source: string): string {
  let out = "";
  let quote: "'" | '"' | "`" | null = null;
  let escaped = false;

  for (let i = 0; i < source.length; i += 1) {
    const ch = source[i];
    const next = source[i + 1];

    if (quote) {
      out += ch;
      if (escaped) {
        escaped = false;
      } else if (ch === "\\") {
        escaped = true;
      } else if (ch === quote) {
        quote = null;
      }
      continue;
    }

    if (ch === "'" || ch === '"' || ch === "`") {
      quote = ch;
      out += ch;
      continue;
    }

    if (ch === "/" && next === "/") {
      while (i < source.length && source[i] !== "\n") i += 1;
      out += "\n";
      continue;
    }

    if (ch === "/" && next === "*") {
      i += 2;
      while (i < source.length && !(source[i] === "*" && source[i + 1] === "/")) i += 1;
      i += 1;
      continue;
    }

    out += ch;
  }

  return out;
}

/**
 * Parses `yamadashy/tech-blog-rss-feed` (`src/resources/feed-info-list.ts`, MIT),
 * ignoring commented-out/excluded entries (`// [...]`).
 */
export function parseYamadashyFeedInfoList(tsSource: string): DirectoryCandidate[] {
  const uncommented = stripTsCommentsPreservingStrings(tsSource);
  const tupleRe = /\[\s*(['"])((?:\\.|(?!\1)[^\\])*?)\1\s*,\s*(['"])(https?:\/\/(?:\\.|(?!\3)[^\\])*?)\3\s*,?\s*\]/g;
  const out: DirectoryCandidate[] = [];
  const seen = new Set<string>();

  let match: RegExpExecArray | null;
  while ((match = tupleRe.exec(uncommented)) !== null) {
    const rawLabel = match[2].replace(/\\(['"\\])/g, "$1").trim();
    const rawUrl = match[4].replace(/\\(['"\\])/g, "$1").trim();
    const title = cleanText(rawLabel, 120);
    if (!title || isDirtyDirectoryTitle(title) || !rawUrl) continue;
    if (!isSafePublicHttpUrl(rawUrl) || isThirdPartyFeedProxyUrl(rawUrl)) continue;

    const feedKey = canonicalFeedKey(rawUrl);
    if (!feedKey || seen.has(feedKey)) continue;
    seen.add(feedKey);

    const { siteUrl, siteDomain } = extractDomainAndSite(null, rawUrl);
    if (!siteDomain) continue;

    out.push({
      title,
      subtitle: siteDomain,
      feed_url: rawUrl,
      fallback_feed_url: null,
      site_url: siteUrl,
      site_domain: siteDomain,
      language: "ja",
      categories: ["engineering", "ai-tech"],
      source_kind: "feed",
      transport: "direct_rss",
      subscriber_count: null,
      provenance: "yamadashy_tech_blogs",
    });
  }

  return out;
}

interface OpmlOutlineNode {
  "@_text"?: string;
  "@_title"?: string;
  "@_xmlUrl"?: string;
  "@_xmlurl"?: string;
  "@_htmlUrl"?: string;
  "@_htmlurl"?: string;
  "@_description"?: string;
  "@_type"?: string;
  outline?: OpmlOutlineNode | OpmlOutlineNode[];
}

/**
 * Parses OPML documents (`plenaryapp/awesome-rss-feeds`, `tuan3w/awesome-tech-rss`, CC0-1.0)
 * using `fast-xml-parser` after sanitizing bare `&` and stripping unsafe XML declarations.
 */
export function parseOpmlFeeds(
  opmlXml: string,
  options: {
    defaultLanguage: string;
    sourceId: string;
    defaultCategories?: string[];
  }
): DirectoryCandidate[] {
  const sanitized = sanitizeBareAmpersands(stripUnsafeXmlDeclarations(opmlXml));
  const parser = new XMLParser({
    ignoreAttributes: false,
    attributeNamePrefix: "@_",
    allowBooleanAttributes: true,
    parseTagValue: false,
    trimValues: true,
  });

  let parsed: { opml?: { body?: { outline?: OpmlOutlineNode | OpmlOutlineNode[] } } };
  try {
    parsed = parser.parse(sanitized) as { opml?: { body?: { outline?: OpmlOutlineNode | OpmlOutlineNode[] } } };
  } catch {
    return [];
  }

  const rootOutlines = parsed?.opml?.body?.outline;
  if (!rootOutlines) return [];

  const out: DirectoryCandidate[] = [];
  const seen = new Set<string>();
  const defaultLanguage = normalizeLanguageCode(options.defaultLanguage) || "en";
  const defaultCategories = options.defaultCategories ?? ["news"];

  const walk = (nodes: OpmlOutlineNode | OpmlOutlineNode[] | undefined, folderStack: string[]) => {
    if (!nodes) return;
    const list = Array.isArray(nodes) ? nodes : [nodes];
    for (const node of list) {
      if (!node || typeof node !== "object") continue;
      const xmlUrl = String(node["@_xmlUrl"] || node["@_xmlurl"] || "").trim();
      const label = cleanText(String(node["@_title"] || node["@_text"] || ""), 120);

      if (xmlUrl) {
        if (isSafePublicHttpUrl(xmlUrl) && !isThirdPartyFeedProxyUrl(xmlUrl)) {
          const feedKey = canonicalFeedKey(xmlUrl);
          if (feedKey && !seen.has(feedKey)) {
            seen.add(feedKey);
            const htmlUrl = String(node["@_htmlUrl"] || node["@_htmlurl"] || "").trim();
            const { siteUrl, siteDomain } = extractDomainAndSite(htmlUrl, xmlUrl);
            if (siteDomain) {
              if (label && isDirtyDirectoryTitle(label)) continue;
              const title = label || siteDomain;
              if (isDirtyDirectoryTitle(title)) continue;
              const rawDesc = cleanText(String(node["@_description"] || ""), 160);
              const subtitle = rawDesc && rawDesc.toLowerCase() !== title.toLowerCase() ? rawDesc : siteDomain;

              const categories = new Set<string>();
              for (const folder of folderStack) {
                for (const mapped of mapKeywordsToCanonicalCategories(folder)) {
                  if (mapped !== "popular") categories.add(mapped);
                }
              }
              for (const mapped of mapKeywordsToCanonicalCategories(`${title} ${rawDesc}`)) {
                if (mapped !== "popular") categories.add(mapped);
              }
              if (categories.size === 0) {
                for (const c of defaultCategories) categories.add(c);
              }

              const sourceKind: FeedSourceKind = categories.has("podcasts")
                ? "podcast"
                : categories.has("writers")
                  ? "writer"
                  : "feed";

              out.push({
                title,
                subtitle,
                feed_url: xmlUrl,
                fallback_feed_url: null,
                site_url: siteUrl,
                site_domain: siteDomain,
                language: defaultLanguage,
                categories: Array.from(categories),
                source_kind: sourceKind,
                transport: "direct_rss",
                subscriber_count: null,
                provenance: options.sourceId,
                is_writer_entry: sourceKind === "writer",
              });
            }
          }
        }
      }

      if (node.outline) {
        const nextStack = label ? [...folderStack, label] : folderStack;
        walk(node.outline, nextStack);
      }
    }
  };

  walk(rootOutlines, []);
  return out;
}

/**
 * Derives a protocol-native RSS feed URL for standard multi-user platforms (Medium, Velog,
 * Tistory, YouTube channels, Substack) without hardcoding any single publisher.
 */
function resolveProtocolNativeFeedUrl(siteUrl: string): string | null {
  let parsed: URL;
  try {
    parsed = new URL(siteUrl);
  } catch {
    return null;
  }
  const host = normalizeDomain(parsed.hostname);
  const segs = parsed.pathname.split("/").filter(Boolean);

  if (host === "medium.com" && segs.length >= 1 && segs[0] !== "feed") {
    return `https://medium.com/feed/${segs[0]}`;
  }
  if (host === "velog.io" && segs.length >= 1 && segs[0].startsWith("@")) {
    const user = segs[0].slice(1);
    if (user) return `https://v2.velog.io/rss/${encodeURIComponent(user)}`;
  }
  if (host.endsWith(".tistory.com") && host !== "tistory.com") {
    return `https://${host}/rss`;
  }
  if (host.endsWith(".substack.com") && host !== "substack.com") {
    return `https://${host}/feed`;
  }
  if (host === "youtube.com" && segs.length >= 2 && segs[0] === "channel" && /^UC[A-Za-z0-9_-]{10,40}$/.test(segs[1])) {
    return `https://www.youtube.com/feeds/videos.xml?channel_id=${segs[1]}`;
  }
  return null;
}

/**
 * Parses `maczniak/awesome-korean-techblog` (`README.md`, CC0-1.0), supporting both
 * Markdown bullet lists and Markdown tables, resolving real feed URLs via explicit RSS links,
 * `domainIndex`, or standard multi-user platform RSS protocols.
 */
export function parseKoreanTechBlogsMarkdown(
  markdown: string,
  domainIndex: ReadonlyMap<string, string> = new Map()
): DirectoryCandidate[] {
  const out: DirectoryCandidate[] = [];
  const seen = new Set<string>();
  const lines = markdown.split(/\r?\n/);

  const linkRe = /\[([^\]]+)\]\((https?:\/\/[^)\s]+)\)/g;

  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line || line.startsWith("#")) continue;
    const isBullet = line.startsWith("*") || line.startsWith("-");
    const isTable = line.startsWith("|") && !/^\|[\s:-]+\|$/.test(line);
    if (!isBullet && !isTable) continue;

    const links: Array<{ label: string; url: string }> = [];
    linkRe.lastIndex = 0;
    let m: RegExpExecArray | null;
    while ((m = linkRe.exec(line)) !== null) {
      links.push({ label: cleanText(m[1], 120), url: m[2].trim() });
    }
    if (links.length === 0) continue;

    let title = links[0].label;
    let siteUrl = links[0].url;
    let feedUrl: string | null = null;

    for (const l of links) {
      if (/\b(?:rss|atom|feed|xml)\b/i.test(l.label) || /(?:\/feed\/?|\/rss\/?|\.xml|\.atom)(?:$|\?)/i.test(l.url)) {
        feedUrl = l.url;
      }
    }

    if (!feedUrl) {
      const siteHost = (() => {
        try {
          return normalizeDomain(new URL(siteUrl).hostname);
        } catch {
          return "";
        }
      })();
      if (siteHost) {
        feedUrl =
          lookupDomainInIndex(domainIndex, siteHost) ||
          resolveProtocolNativeFeedUrl(siteUrl);
      }
    }

    if (!feedUrl || !isSafePublicHttpUrl(feedUrl) || isThirdPartyFeedProxyUrl(feedUrl)) continue;
    const feedKey = canonicalFeedKey(feedUrl);
    if (!feedKey || seen.has(feedKey)) continue;
    seen.add(feedKey);

    const { siteUrl: cleanSiteUrl, siteDomain } = extractDomainAndSite(siteUrl, feedUrl);
    if (!siteDomain || !title || isDirtyDirectoryTitle(title)) continue;

    // Extract optional parenthetical alias after bullet link as subtitle
    const aliasMatch = /\)\s*\(([^)]{2,80})\)/.exec(line);
    const subtitle = aliasMatch?.[1] ? cleanText(aliasMatch[1], 120) : siteDomain;
    const isYoutube = siteDomain === "youtube.com";

    out.push({
      title,
      subtitle,
      feed_url: feedUrl,
      fallback_feed_url: null,
      site_url: cleanSiteUrl,
      site_domain: siteDomain,
      language: "ko",
      categories: isYoutube ? ["engineering", "channels-video"] : ["engineering", "ai-tech"],
      source_kind: isYoutube ? "video" : "feed",
      transport: "direct_rss",
      subscriber_count: null,
      provenance: "maczniak_korean_techblog",
    });
  }

  return out;
}

/**
 * Parses `kagisearch/smallweb` (`smallweb.txt`, MIT) into a fast domain -> feed URL lookup map.
 * Respects multi-tenant hosts (`github.io`, `substack.com`, `medium.com`, etc.) so individual
 * user blogs never collide on the shared platform apex.
 */
export function parseSmallwebDomainIndex(txt: string): Map<string, string> {
  const index = new Map<string, string>();
  const lines = txt.split(/\r?\n/);

  for (const rawLine of lines) {
    const trimmed = rawLine.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    if (!isSafePublicHttpUrl(trimmed) || isThirdPartyFeedProxyUrl(trimmed)) continue;
    let parsed: URL;
    try {
      parsed = new URL(trimmed);
    } catch {
      continue;
    }
    const host = normalizeDomain(parsed.hostname);
    if (!host || !host.includes(".") || isSharedRootDomainIndexHost(host) || isUserScopedPathUrl(trimmed)) continue;
    if (!index.has(host)) {
      index.set(host, trimmed);
    }
    if (!isMultiTenantPlatformHost(host)) {
      const apex = registrableDomain(host);
      if (apex && apex !== host && !index.has(apex)) {
        index.set(apex, trimmed);
      }
    }
  }

  return index;
}

export function lookupDomainInIndex(
  index: ReadonlyMap<string, string>,
  rawDomain: string
): string | null {
  const host = normalizeDomain(rawDomain);
  if (!host) return null;
  const exact = index.get(host);
  if (exact) return exact;
  if (!isMultiTenantPlatformHost(host)) {
    const apex = registrableDomain(host);
    if (apex && apex !== host) {
      return index.get(apex) ?? null;
    }
  }
  return null;
}

/**
 * Parses HN Algolia story search payload (`hn.algolia.com/api/v1/search`) into per-domain
 * live trend signals.
 */
export function parseHnAlgoliaStories(payload: unknown): DomainTrendSignal[] {
  if (!payload || typeof payload !== "object") return [];
  const hits = (payload as { hits?: unknown }).hits;
  if (!Array.isArray(hits)) return [];

  const byDomain = new Map<string, DomainTrendSignal>();

  for (const rawHit of hits) {
    if (!rawHit || typeof rawHit !== "object") continue;
    const hit = rawHit as Record<string, unknown>;
    const rawUrl = typeof hit.url === "string" ? hit.url.trim() : "";
    if (!rawUrl || !isSafePublicHttpUrl(rawUrl)) continue;

    let parsed: URL;
    try {
      parsed = new URL(rawUrl);
    } catch {
      continue;
    }
    const domain = normalizeDomain(parsed.hostname);
    if (!domain || SOCIAL_AGGREGATOR_HOSTS.has(domain)) continue;

    const points = typeof hit.points === "number" && Number.isFinite(hit.points) ? Math.max(1, hit.points) : 100;
    const title = cleanText(typeof hit.title === "string" ? hit.title : "", 140);
    const publishedAt = normalizeIsoTimestamp(typeof hit.created_at === "string" ? hit.created_at : null);
    const inferredCat = mapKeywordToCanonicalCategory(title) || "ai-tech";

    const existing = byDomain.get(domain);
    if (existing) {
      existing.points += points;
      existing.hits += 1;
      if (!existing.categories.includes(inferredCat)) existing.categories.push(inferredCat);
      if (publishedAt && (!existing.publishedAt || publishedAt > existing.publishedAt)) {
        existing.publishedAt = publishedAt;
      }
    } else {
      byDomain.set(domain, {
        domain,
        siteUrl: parsed.origin,
        sourceId: "hn_algolia",
        badge: "HN Top",
        language: "en",
        points,
        hits: 1,
        categories: [inferredCat],
        publishedAt,
        sampleTitle: title,
        authorName: null,
        treatAsWriter: false,
      });
    }
  }

  return Array.from(byDomain.values()).sort((a, b) => b.points - a.points);
}

/**
 * Parses Lobsters (`lobste.rs/{hottest,active}.json`) and Journal du Hacker
 * (`journalduhacker.net/hottest.json`) JSON arrays into per-domain live trend signals.
 */
export function parseLobstersStories(
  payload: unknown,
  options: {
    sourceId: string;
    badge: string;
    defaultLanguage: string;
  }
): DomainTrendSignal[] {
  if (!Array.isArray(payload)) return [];
  const byDomain = new Map<string, DomainTrendSignal>();

  for (const rawStory of payload) {
    if (!rawStory || typeof rawStory !== "object") continue;
    const story = rawStory as Record<string, unknown>;
    const rawUrl = typeof story.url === "string" ? story.url.trim() : "";
    if (!rawUrl || !isSafePublicHttpUrl(rawUrl)) continue;

    let parsed: URL;
    try {
      parsed = new URL(rawUrl);
    } catch {
      continue;
    }
    const domain = normalizeDomain(parsed.hostname);
    if (!domain || SOCIAL_AGGREGATOR_HOSTS.has(domain)) continue;

    const score = typeof story.score === "number" && Number.isFinite(story.score) ? Math.max(1, story.score) : 10;
    const title = cleanText(typeof story.title === "string" ? story.title : "", 140);
    const publishedAt = normalizeIsoTimestamp(typeof story.created_at === "string" ? story.created_at : null);

    const categories = new Set<string>();
    if (Array.isArray(story.tags)) {
      for (const rawTag of story.tags) {
        if (typeof rawTag !== "string") continue;
        const mapped = mapKeywordToCanonicalCategory(rawTag);
        if (mapped && mapped !== "popular") categories.add(mapped);
      }
    }
    if (categories.size === 0) {
      categories.add(mapKeywordToCanonicalCategory(title) || "engineering");
    }

    const existing = byDomain.get(domain);
    if (existing) {
      existing.points += score * 5;
      existing.hits += 1;
      for (const cat of categories) {
        if (!existing.categories.includes(cat)) existing.categories.push(cat);
      }
      if (publishedAt && (!existing.publishedAt || publishedAt > existing.publishedAt)) {
        existing.publishedAt = publishedAt;
      }
    } else {
      byDomain.set(domain, {
        domain,
        siteUrl: parsed.origin,
        sourceId: options.sourceId,
        badge: options.badge,
        language: options.defaultLanguage,
        points: score * 5,
        hits: 1,
        categories: Array.from(categories),
        publishedAt,
        sampleTitle: title,
        authorName: null,
        treatAsWriter: false,
      });
    }
  }

  return Array.from(byDomain.values()).sort((a, b) => b.points - a.points);
}

/**
 * Parses an official RSS/Atom authority feed (Kagi Small Web Atom, Hatena Hotentry, Zenn,
 * Qiita, LinuxFr, GeekNews) using canonical `parseCanonicalFeed` (`feedsmith` — zero regex XML).
 */
export function parseAuthorityFeedSource(
  xmlText: string,
  feedUrl: string,
  meta: {
    sourceId: string;
    badge: string;
    language: string;
    defaultCategories: string[];
    registerSelfAsFeed: boolean;
    treatLinkedAsWriters?: boolean;
    now?: Date;
  }
): { selfCandidate: DirectoryCandidate | null; domainSignals: DomainTrendSignal[] } {
  const doc = parseCanonicalFeed(xmlText, feedUrl, { maxEntries: 50 });
  if (!doc || doc.entries.length === 0) {
    return { selfCandidate: null, domainSignals: [] };
  }

  const nowMs = (meta.now ?? new Date()).getTime();
  const sevenDaysAgoMs = nowMs - 7 * 24 * 60 * 60 * 1000;
  let recentPosts7d = 0;
  let lastPublishedAt: string | null = null;

  const feedHost = (() => {
    try {
      return normalizeDomain(new URL(feedUrl).hostname);
    } catch {
      return "";
    }
  })();

  const byDomain = new Map<string, DomainTrendSignal>();

  for (const entry of doc.entries) {
    const pubIso = normalizeIsoTimestamp(entry.published_at || entry.updated_at);
    if (pubIso) {
      const pubMs = Date.parse(pubIso);
      if (pubMs >= sevenDaysAgoMs && pubMs <= nowMs + 24 * 60 * 60 * 1000) {
        recentPosts7d += 1;
      }
      if (!lastPublishedAt || pubIso > lastPublishedAt) {
        lastPublishedAt = pubIso;
      }
    }

    if (!entry.url || !isSafePublicHttpUrl(entry.url)) continue;
    let entryParsed: URL;
    try {
      entryParsed = new URL(entry.url);
    } catch {
      continue;
    }
    const domain = normalizeDomain(entryParsed.hostname);
    if (!domain || domain === feedHost || SOCIAL_AGGREGATOR_HOSTS.has(domain)) continue;

    const existing = byDomain.get(domain);
    if (existing) {
      existing.points += 60;
      existing.hits += 1;
      if (pubIso && (!existing.publishedAt || pubIso > existing.publishedAt)) {
        existing.publishedAt = pubIso;
      }
    } else {
      byDomain.set(domain, {
        domain,
        siteUrl: entryParsed.origin,
        sourceId: meta.sourceId,
        badge: meta.badge,
        language: meta.language,
        points: 60,
        hits: 1,
        categories: [...meta.defaultCategories],
        publishedAt: pubIso,
        sampleTitle: cleanText(entry.title, 140),
        authorName: sanitizeTrendAuthorName(entry.primary_author),
        treatAsWriter: Boolean(meta.treatLinkedAsWriters),
      });
    }
  }

  let selfCandidate: DirectoryCandidate | null = null;
  if (meta.registerSelfAsFeed && isSafePublicHttpUrl(feedUrl) && !isThirdPartyFeedProxyUrl(feedUrl)) {
    const { siteUrl, siteDomain } = extractDomainAndSite(doc.site_url, feedUrl);
    const rawDocTitle = cleanText(doc.title, 120);
    const title = rawDocTitle && !isDirtyDirectoryTitle(rawDocTitle) ? rawDocTitle : siteDomain;
    const subtitle = cleanText(doc.description || siteDomain, 160) || siteDomain;
    if (title && !isDirtyDirectoryTitle(title) && siteDomain) {
      selfCandidate = {
        title,
        subtitle,
        feed_url: feedUrl,
        fallback_feed_url: null,
        site_url: siteUrl,
        site_domain: siteDomain,
        language: meta.language,
        categories: [...meta.defaultCategories],
        source_kind: "feed",
        transport: "direct_rss",
        icon_url: sanitizeSafeHttpsIconUrl(doc.avatar_url),
        subscriber_count: null,
        provenance: meta.sourceId,
        source_badge: meta.badge,
        recent_posts_7d: recentPosts7d,
        last_published_at: lastPublishedAt,
        verified_at: (meta.now ?? new Date()).toISOString(),
        is_official_aggregator: true,
      };
    }
  }

  return {
    selfCandidate,
    domainSignals: Array.from(byDomain.values()),
  };
}

/**
 * Parses ReaderPod Django's internal `GET /v1/discover/catalog/directory-authority` payload.
 * Preserves real anonymous `active_subscribers` ONLY when >= 2 (never fabricated).
 */
export function parseDiscoverAuthorityPayload(
  payload: unknown,
  now: Date = new Date()
): { sources: DirectoryCandidate[]; writers: DirectoryCandidate[] } {
  if (!payload || typeof payload !== "object") {
    return { sources: [], writers: [] };
  }
  const resp = payload as DiscoverAuthorityResponse;
  const verifiedAt = normalizeIsoTimestamp(resp.generated_at) ?? now.toISOString();

  const sources: DirectoryCandidate[] = [];
  if (Array.isArray(resp.sources)) {
    for (const row of resp.sources) {
      if (!row || typeof row !== "object") continue;
      const rawFeedUrl = typeof row.feed_url === "string" ? row.feed_url.trim() : "";
      if (!rawFeedUrl) continue;

      const isRssHub = row.transport === "rsshub" || isRssHubUrl(rawFeedUrl);
      if (isRssHub) {
        if (!parseSafeRssHubUrl(rawFeedUrl)) continue;
      } else if (!isSafePublicHttpUrl(rawFeedUrl) || isThirdPartyFeedProxyUrl(rawFeedUrl)) {
        continue;
      }

      const { siteUrl, siteDomain } = extractDomainAndSite(row.site_url, rawFeedUrl);
      const resolvedDomain = row.site_domain ? normalizeDomain(row.site_domain) : siteDomain;
      const rawSourceTitle = cleanText(row.title || "", 120);
      if (rawSourceTitle && isDirtyDirectoryTitle(rawSourceTitle)) continue;
      const title = rawSourceTitle || resolvedDomain;
      if (!title || isDirtyDirectoryTitle(title) || !resolvedDomain) continue;

      const subtitle = cleanText(row.subtitle || "", 160) || resolvedDomain;
      const language = normalizeLanguageCode(row.language || "en") || "en";
      const resolvedLang = language === "all" ? "en" : language;

      const categories = new Set<string>();
      for (const rawCat of [...(row.categories ?? []), ...(row.topics ?? [])]) {
        if (typeof rawCat !== "string") continue;
        const mapped = mapKeywordToCanonicalCategory(rawCat);
        if (mapped && mapped !== "popular") categories.add(mapped);
      }
      if (categories.size === 0) categories.add("ai-tech");

      const sourceKind = normalizeSourceKind(row.source_kind, "feed");
      if (sourceKind === "writer") categories.add("writers");
      if (sourceKind === "podcast") categories.add("podcasts");

      const realSubs =
        typeof row.active_subscribers === "number" && Number.isInteger(row.active_subscribers) && row.active_subscribers >= 2
          ? row.active_subscribers
          : null;

      sources.push({
        title,
        subtitle,
        feed_url: rawFeedUrl,
        fallback_feed_url: null,
        site_url: siteUrl,
        site_domain: resolvedDomain,
        language: resolvedLang,
        categories: Array.from(categories),
        source_kind: sourceKind,
        transport: isRssHub ? "rsshub" : "direct_rss",
        icon_url: sanitizeSafeHttpsIconUrl(row.icon_url),
        subscriber_count: realSubs,
        provenance: "discover_authority",
        source_badge: "Discover Verified",
        db_authority_score:
          typeof row.authority_score === "number" && Number.isFinite(row.authority_score)
            ? Math.max(0, Math.min(100, row.authority_score))
            : null,
        avg_quality_score:
          typeof row.avg_quality_score === "number" && Number.isFinite(row.avg_quality_score)
            ? row.avg_quality_score
            : null,
        recent_posts_7d:
          typeof row.recent_posts_7d === "number" && Number.isFinite(row.recent_posts_7d)
            ? Math.max(0, Math.floor(row.recent_posts_7d))
            : null,
        trend_hits:
          typeof row.trend_hits_30d === "number" && Number.isFinite(row.trend_hits_30d)
            ? Math.max(0, Math.floor(row.trend_hits_30d))
            : 0,
        last_published_at: normalizeIsoTimestamp(row.last_published_at),
        verified_at: verifiedAt,
        is_writer_entry: sourceKind === "writer",
      });
    }
  }

  const writers: DirectoryCandidate[] = [];
  if (Array.isArray(resp.writers)) {
    for (const row of resp.writers) {
      if (!row || typeof row !== "object") continue;
      const rawFeedUrl = typeof row.feed_url === "string" ? row.feed_url.trim() : "";
      if (!rawFeedUrl) continue;

      const isRssHub = isRssHubUrl(rawFeedUrl);
      if (isRssHub) {
        if (!parseSafeRssHubUrl(rawFeedUrl)) continue;
      } else if (!isSafePublicHttpUrl(rawFeedUrl) || isThirdPartyFeedProxyUrl(rawFeedUrl)) {
        continue;
      }

      const name = cleanText(row.name || row.display_name || "", 120);
      if (!name || isDirtyDirectoryTitle(name)) continue;

      const { siteUrl, siteDomain } = extractDomainAndSite(row.site_url, rawFeedUrl);
      const resolvedDomain = normalizeDomain(row.domain || row.primary_domain || siteDomain);
      if (!resolvedDomain) continue;

      const subtitle =
        cleanText(row.bio || "", 160) ||
        cleanText(row.publication || "", 120) ||
        resolvedDomain;

      const language = normalizeLanguageCode(row.language || "en") || "en";
      const resolvedLang = language === "all" ? "en" : language;

      const categories = new Set<string>(["writers"]);
      for (const rawCat of [...(row.categories ?? []), ...(row.topics ?? [])]) {
        if (typeof rawCat !== "string") continue;
        const mapped = mapKeywordToCanonicalCategory(rawCat);
        if (mapped && mapped !== "popular") categories.add(mapped);
      }

      writers.push({
        id: row.id ? `writer-${row.id}` : undefined,
        title: name,
        subtitle,
        feed_url: rawFeedUrl,
        fallback_feed_url: null,
        site_url: siteUrl,
        site_domain: resolvedDomain,
        language: resolvedLang,
        categories: Array.from(categories),
        source_kind: "writer",
        transport: isRssHub ? "rsshub" : "direct_rss",
        author_id: typeof row.id === "string" && row.id.trim() ? row.id.trim() : null,
        icon_url: sanitizeSafeHttpsIconUrl(row.avatar_url) ?? sanitizeSafeHttpsIconUrl(row.icon_url),
        subscriber_count: null,
        provenance: "discover_authority",
        source_badge: "Discover Verified",
        db_authority_score:
          typeof row.authority_score === "number" && Number.isFinite(row.authority_score)
            ? Math.max(0, Math.min(100, row.authority_score))
            : 65,
        last_published_at: normalizeIsoTimestamp(row.last_published_at),
        verified_at: verifiedAt,
        is_writer_entry: true,
      });
    }
  }

  return { sources, writers };
}

const RSSHUB_EDUCATION_COURSE_RE =
  /公开课|课程|教学|课堂|慕课|大学|学院|\b(?:course|courses|lecture|lectures|mooc|education|university|opencourseware)\b/i;
const RSSHUB_VIDEO_MEDIA_RE =
  /视频|直播|影视|纪录片|\b(?:video|videos|youtube|bilibili|vimeo|tiktok|livestream)\b/i;
const RSSHUB_VIDEO_NAMESPACES = new Set(["youtube", "bilibili", "vimeo", "tiktok", "twitch", "douyu", "huya"]);

function mapRssHubCategoriesToCanonical(
  rawCategories?: string[],
  context: {
    isPopularSource?: boolean;
    title?: string;
    description?: string;
    namespace?: string;
  } = {}
): string[] {
  const out = new Set<string>(["channels-video"]);
  const isPopularSource = context.isPopularSource ?? true;
  const normalizedRaw = Array.isArray(rawCategories)
    ? rawCategories.map((raw) => String(raw || "").trim().toLowerCase()).filter(Boolean)
    : [];
  const rawSet = new Set(normalizedRaw);
  const metaText = `${context.title || ""} ${context.description || ""}`;
  const namespaceLower = (context.namespace || "").trim().toLowerCase();

  const isEducationalOrCourse =
    rawSet.has("study") ||
    rawSet.has("university") ||
    rawSet.has("journal") ||
    RSSHUB_EDUCATION_COURSE_RE.test(metaText);
  const isVideoOrMultimedia =
    rawSet.has("multimedia") ||
    rawSet.has("live") ||
    RSSHUB_VIDEO_NAMESPACES.has(namespaceLower) ||
    RSSHUB_VIDEO_MEDIA_RE.test(metaText);

  if (isEducationalOrCourse) {
    out.add("science");
  }

  for (const lower of normalizedRaw) {
    if (lower === "popular") {
      if (isPopularSource) out.add("popular");
    } else if (lower === "programming") {
      out.add("engineering");
    } else if (lower === "traditional-media" || lower === "government") {
      if (!isEducationalOrCourse) out.add("news");
    } else if (lower === "new-media") {
      // Do not misclassify educational, course, or video channels as `news`.
      if (!isEducationalOrCourse && !isVideoOrMultimedia) {
        out.add("news");
      }
    } else if (lower === "finance") {
      out.add("finance");
    } else if (lower === "design") {
      out.add("design");
    } else if (lower === "reading" || lower === "blog") {
      out.add("writers");
    } else if (lower === "journal" || lower === "study" || lower === "university") {
      out.add("science");
    } else if (lower === "anime" || lower === "game" || lower === "picture" || lower === "travel") {
      out.add("culture");
    }
  }
  return Array.from(out);
}

/**
 * Parses `RssHubContainer` namespace payloads (`/api/category/popular` or fallback `/api/namespace`).
 * Skips config-gated/anti-crawler/parameterized routes, filters out noisy admin/event/announcement
 * routes, never misclassifies educational/course/video routes as `news`, never auto-tags arbitrary
 * `/api/namespace` fallback routes as `RSSHub Popular`, and never fabricates `https://<ns>.com/`.
 */
export function parseRssHubPopularRoutesPayload(
  payload: Record<string, RssHubApiNamespaceEntry>,
  now: Date = new Date(),
  options: { isPopularSource?: boolean } = {}
): DirectoryCandidate[] {
  const isPopularSource = options.isPopularSource ?? true;
  const items: DirectoryCandidate[] = [];
  const seenFeedUrls = new Set<string>();
  const verifiedAt = now.toISOString();

  for (const [namespaceKey, ns] of Object.entries(payload)) {
    if (items.length >= RSSHUB_LIVE_ROUTES_CAP) break;
    if (!ns || typeof ns !== "object" || !ns.routes || typeof ns.routes !== "object") continue;

    const nsName = typeof ns.name === "string" && ns.name.trim() ? ns.name.trim() : namespaceKey;
    if (isNoisyRssHubRouteTitle(nsName)) continue;

    const nsLang = normalizeLanguageCode(typeof ns.lang === "string" ? ns.lang : "en") || "en";
    const resolvedLang = nsLang === "all" ? "en" : nsLang;
    const nsOrigin = resolveRssHubUpstreamOrigin(namespaceKey, null);

    let siteUrl = nsOrigin.siteUrl ?? "";
    let siteDomain = nsOrigin.siteDomain ?? namespaceKey;
    if (typeof ns.url === "string" && ns.url.trim()) {
      const candidate = /^https?:\/\//i.test(ns.url.trim()) ? ns.url.trim() : `https://${ns.url.trim()}`;
      if (isSafePublicHttpUrl(candidate)) {
        try {
          const parsedSite = new URL(candidate);
          siteUrl = parsedSite.toString();
          siteDomain = normalizeDomain(parsedSite.hostname);
        } catch {
          // Keep fail-closed fallback origin
        }
      }
    }

    for (const route of Object.values(ns.routes)) {
      if (!route || typeof route !== "object") continue;
      const requiresConfig = Array.isArray(route.features?.requireConfig)
        ? route.features.requireConfig.length > 0
        : Boolean(route.features?.requireConfig);
      if (requiresConfig || route.features?.requirePuppeteer || route.features?.antiCrawler) {
        continue;
      }
      const example = typeof route.example === "string" ? route.example.trim() : "";
      if (!example || example.includes(":")) continue;

      const canonicalUrl = normalizeRssHubRoutePathToUrl(example);
      if (!canonicalUrl) continue;
      const parsedRoute = parseSafeRssHubUrl(canonicalUrl);
      if (!parsedRoute) continue;

      const feedKey = parsedRoute.canonicalUrl.toLowerCase();
      if (seenFeedUrls.has(feedKey)) continue;

      const routeName = typeof route.name === "string" ? route.name.trim() : "";
      const rawTitle =
        routeName && !routeName.toLowerCase().includes(nsName.toLowerCase())
          ? `${nsName} · ${routeName}`
          : routeName || nsName;
      const title = cleanText(rawTitle, 120);
      if (isDirtyDirectoryTitle(title) || isNoisyRssHubRouteTitle(title)) {
        continue;
      }
      seenFeedUrls.add(feedKey);

      const subtitle =
        typeof route.description === "string" && route.description.trim()
          ? cleanText(route.description, 140) || parsedRoute.canonicalUrl
          : parsedRoute.canonicalUrl;

      const combinedRawCategories = [
        ...(Array.isArray(ns.categories) ? ns.categories : []),
        ...(Array.isArray(route.categories) ? route.categories : []),
      ];
      const categories = mapRssHubCategoriesToCanonical(combinedRawCategories, {
        isPopularSource,
        title,
        description: subtitle,
        namespace: parsedRoute.namespace,
      });
      const slug = parsedRoute.routePath.replace(/[^a-z0-9]+/gi, "-").replace(/^-|-$/g, "").toLowerCase();
      const isVideoKind =
        RSSHUB_VIDEO_NAMESPACES.has(parsedRoute.namespace.toLowerCase()) ||
        RSSHUB_VIDEO_MEDIA_RE.test(title) ||
        RSSHUB_EDUCATION_COURSE_RE.test(title);

      items.push({
        id: `rsshub-catalog-${parsedRoute.namespace}-${slug || items.length + 1}`,
        title,
        subtitle,
        feed_url: parsedRoute.canonicalUrl,
        fallback_feed_url: null,
        site_url: siteUrl,
        site_domain: siteDomain,
        language: resolvedLang,
        categories,
        source_kind: isVideoKind ? "video" : "channel",
        transport: "rsshub",
        subscriber_count: null,
        provenance: isPopularSource ? "rsshub_popular" : "rsshub_catalog",
        source_badge: isPopularSource ? "RSSHub Popular" : null,
        verified_at: verifiedAt,
      });
      // At most 1 live route per namespace for balanced platform diversity
      break;
    }
  }

  return items;
}

/**
 * Fetches live popular routes from ReaderPod's own `RssHubContainer` (or configured `RSSHUB_BASE_URL`)
 * using ONLY `/api/category/popular` (fallback `/api/namespace` without `"RSSHub Popular"` tagging —
 * NEVER dead `/api/routes` and NEVER alphabetical category dumps!), within a shared 12s budget,
 * and explicitly stops `RssHubContainer` in `finally` so zero idle container compute is billed.
 */
export async function fetchRssHubContainerPopularRoutes(
  env: DirectorySyncEnv | undefined,
  fetchImpl: FetchLike = fetch,
  now: Date = new Date(),
  options: { budgetMs?: number; runInSlot?: OutboundSlotRunner } = {}
): Promise<DirectoryCandidate[]> {
  const transport = resolveRssHubTransport(env);
  if (transport.kind === "none") return [];

  const manifestEntry = DIRECTORY_CONFIG.authoritative_sources_manifest.find(
    (s) => s.id === "rsshub_container_popular"
  );
  const primaryPaths = manifestEntry?.paths ?? ["/api/category/popular"];
  const fallbackPath = manifestEntry?.fallback_path ?? "/api/namespace";

  const budgetMs = Math.max(250, options.budgetMs ?? RSSHUB_SYNC_TIMEOUT_MS);
  const deadlineMs = Date.now() + budgetMs;
  const remainingMs = (): number => Math.max(0, deadlineMs - Date.now());

  const combinedPayload: Record<string, RssHubApiNamespaceEntry> = {};
  let anySucceeded = false;
  let usedFallback = false;

  const fetchPath = async (
    apiPath: string
  ): Promise<Record<string, RssHubApiNamespaceEntry> | null> => {
    const rem = remainingMs();
    if (rem < 100) return null;
    try {
      let resp: Response | null = null;
      if (transport.kind === "container") {
        resp = await fetchFromRssHubContainer(env, apiPath, {
          keepWarm: true,
          timeoutMs: rem,
          accept: "application/json",
          userAgent: READERPOD_FEED_UA,
        });
      } else {
        const fetchHttp = async (): Promise<Response> => {
          const httpRem = remainingMs();
          if (httpRem < 100) {
            throw new Error("rsshub_budget_exhausted");
          }
          const { controller, cleanup } = createScopedAbortController(httpRem);
          try {
            return await fetchImpl(`${transport.baseUrl}${apiPath}`, {
              method: "GET",
              redirect: "follow",
              signal: controller.signal,
              headers: {
                "User-Agent": READERPOD_FEED_UA,
                Accept: "application/json",
              },
            });
          } finally {
            cleanup();
          }
        };
        resp = options.runInSlot ? await options.runInSlot(fetchHttp) : await fetchHttp();
      }

      if (!resp) return null;
      if (!resp.ok) {
        await resp.body?.cancel().catch(() => {});
        return null;
      }
      const bodyTimeoutMs = Math.max(100, remainingMs());
      const bytes = await readBoundedBytes(resp, FETCH_REGISTRY_MAX_BODY_BYTES, bodyTimeoutMs);
      const decodedText = new TextDecoder("utf-8", { fatal: false }).decode(bytes);
      const decoded = JSON.parse(decodedText) as Record<string, RssHubApiNamespaceEntry>;
      if (decoded && typeof decoded === "object" && !Array.isArray(decoded)) {
        return decoded;
      }
      return null;
    } catch (err) {
      console.warn(
        JSON.stringify({
          event: "directory_rsshub_fetch_error",
          path: apiPath,
          error: err instanceof Error ? err.message : String(err),
        })
      );
      return null;
    }
  };

  try {
    const primarySettled = await Promise.allSettled(
      primaryPaths.map((apiPath) => fetchPath(apiPath))
    );
    for (const res of primarySettled) {
      if (res.status !== "fulfilled" || !res.value) continue;
      const chunk = res.value;
      if (Object.keys(chunk).length > 0) {
        anySucceeded = true;
        for (const [nsKey, nsVal] of Object.entries(chunk)) {
          if (!combinedPayload[nsKey]) {
            combinedPayload[nsKey] = nsVal;
          }
        }
      }
    }

    if (!anySucceeded && fallbackPath && remainingMs() >= 250) {
      const fallbackChunk = await fetchPath(fallbackPath);
      if (fallbackChunk && Object.keys(fallbackChunk).length > 0) {
        usedFallback = true;
        for (const [nsKey, nsVal] of Object.entries(fallbackChunk)) {
          combinedPayload[nsKey] = nsVal;
        }
      }
    }
  } finally {
    if (transport.kind === "container") {
      await stopRssHubContainer(env).catch(() => {});
    }
  }

  return parseRssHubPopularRoutesPayload(combinedPayload, now, {
    isPopularSource: anySucceeded && !usedFallback,
  });
}

interface OutboundFetchOptions {
  headers?: Record<string, string>;
  maxBytes?: number;
  signal?: AbortSignal;
  runInSlot?: OutboundSlotRunner;
}

async function fetchJsonWithStatus<T>(
  url: string,
  timeoutMs: number,
  fetchImpl: FetchLike,
  options: OutboundFetchOptions = {}
): Promise<{ status: number; data: T | null }> {
  const execute = async (): Promise<{ status: number; data: T | null }> => {
    if (options.signal?.aborted) {
      return { status: 0, data: null };
    }
    const maxBytes = options.maxBytes ?? FETCH_FEED_MAX_BODY_BYTES;
    const startedAtMs = Date.now();
    const { controller, cleanup } = createScopedAbortController(timeoutMs, options.signal);
    try {
      const resp = await fetchImpl(url, {
        method: "GET",
        redirect: "follow",
        signal: controller.signal,
        headers: options.headers ?? {
          "User-Agent": READERPOD_FEED_UA,
          Accept: "application/json",
        },
      });
      if (!resp.ok) {
        await resp.body?.cancel().catch(() => {});
        return { status: resp.status, data: null };
      }
      const remainingBodyMs = Math.max(100, timeoutMs - (Date.now() - startedAtMs));
      const bytes = await readBoundedBytes(resp, maxBytes, remainingBodyMs);
      const rawText = new TextDecoder("utf-8", { fatal: false }).decode(bytes);
      return { status: resp.status, data: JSON.parse(rawText) as T };
    } catch {
      return { status: 0, data: null };
    } finally {
      cleanup();
    }
  };
  return options.runInSlot ? options.runInSlot(execute) : execute();
}

async function fetchJsonWithTimeout<T>(
  url: string,
  timeoutMs: number,
  fetchImpl: FetchLike,
  options: OutboundFetchOptions = {}
): Promise<T | null> {
  const res = await fetchJsonWithStatus<T>(url, timeoutMs, fetchImpl, options);
  return res.data;
}

async function fetchTextWithTimeout(
  url: string,
  timeoutMs: number,
  fetchImpl: FetchLike,
  options?: {
    etag?: string | null;
    lastModified?: string | null;
    maxBytes?: number;
    signal?: AbortSignal;
    runInSlot?: OutboundSlotRunner;
  }
): Promise<{ status: number; text: string | null; etag: string | null; lastModified: string | null }> {
  const execute = async (): Promise<{
    status: number;
    text: string | null;
    etag: string | null;
    lastModified: string | null;
  }> => {
    if (options?.signal?.aborted) {
      return { status: 0, text: null, etag: null, lastModified: null };
    }
    const maxBytes = options?.maxBytes ?? FETCH_FEED_MAX_BODY_BYTES;
    const startedAtMs = Date.now();
    const { controller, cleanup } = createScopedAbortController(timeoutMs, options?.signal);
    try {
      const headers: Record<string, string> = {
        "User-Agent": READERPOD_FEED_UA,
        Accept:
          "application/atom+xml, application/rss+xml, application/xml, text/xml, text/plain, application/json;q=0.9, */*;q=0.5",
      };
      if (options?.etag) headers["If-None-Match"] = options.etag;
      if (options?.lastModified) headers["If-Modified-Since"] = options.lastModified;

      const resp = await fetchImpl(url, {
        method: "GET",
        redirect: "follow",
        signal: controller.signal,
        headers,
      });
      const etag = resp.headers.get("ETag");
      const lastModified = resp.headers.get("Last-Modified");
      if (resp.status === 304) {
        await resp.body?.cancel().catch(() => {});
        return { status: 304, text: null, etag, lastModified };
      }
      if (!resp.ok) {
        await resp.body?.cancel().catch(() => {});
        return { status: resp.status, text: null, etag, lastModified };
      }
      const remainingBodyMs = Math.max(100, timeoutMs - (Date.now() - startedAtMs));
      const bytes = await readBoundedBytes(resp, maxBytes, remainingBodyMs);
      const text = new TextDecoder("utf-8", { fatal: false }).decode(bytes);
      return { status: resp.status, text, etag, lastModified };
    } catch {
      return { status: 0, text: null, etag: null, lastModified: null };
    } finally {
      cleanup();
    }
  };
  return options?.runInSlot ? options.runInSlot(execute) : execute();
}

function buildAppleHeaders(storefront: string): Record<string, string> {
  return {
    Accept: "application/json",
    "Accept-Language": APPLE_STOREFRONT_ACCEPT_LANGUAGE[storefront] ?? "en-US,en;q=0.9",
    "User-Agent": APPLE_ITUNES_UA,
  };
}

/**
 * Fetches Apple Podcasts Top 50 + optional category charts (`1318, 1321, 1489, 1533, 1324`)
 * for a single storefront, resolves real RSS `feedUrl`s via small batched iTunes Lookup
 * (<= 15 IDs per batch with clean standard headers + automatic `itunes.apple.com/search`
 * exact-ID fallback if `lookup` returns 403), and enforces `isSafePublicHttpUrl`.
 * Fair scoring across all storefronts with zero rank penalties.
 */
export async function fetchApplePodcastsChartsForStorefront(
  storefront: string,
  options: {
    fetchImpl?: FetchLike;
    timeoutMs?: number;
    includeGenres?: boolean;
    maxLookupEntries?: number;
    maxSearchFallback?: number;
    signal?: AbortSignal;
    runInSlot?: OutboundSlotRunner;
    now?: Date;
  } = {}
): Promise<DirectoryCandidate[]> {
  const cleanStorefront = storefront.trim().toLowerCase();
  if (!/^[a-z]{2}$/.test(cleanStorefront)) return [];

  const fetchImpl = options.fetchImpl ?? fetch;
  const timeoutMs = options.timeoutMs ?? FETCH_DEFAULT_TIMEOUT_MS;
  const includeGenres = options.includeGenres ?? true;
  const nowIso = (options.now ?? new Date()).toISOString();
  const appleHeaders = buildAppleHeaders(cleanStorefront);

  interface ChartEntryMeta {
    id: string;
    name: string;
    artistName: string;
    url: string;
    primaryGenre: string;
    overallRank: number | null;
    genreRank: number | null;
    categories: Set<string>;
  }

  const entryById = new Map<string, ChartEntryMeta>();

  const topUrl = `https://rss.applemarketingtools.com/api/v2/${cleanStorefront}/podcasts/top/50/podcasts.json`;
  const genres = includeGenres ? Object.keys(APPLE_GENRE_TO_CATEGORY) : [];

  type ChartTask =
    | { kind: "top"; url: string }
    | { kind: "genre"; genreCode: string; url: string };
  const chartTasks: ChartTask[] = [
    { kind: "top", url: topUrl },
    ...genres.map((genreCode) => ({
      kind: "genre" as const,
      genreCode,
      url: `https://itunes.apple.com/${cleanStorefront}/rss/toppodcasts/limit=25/genre=${genreCode}/json`,
    })),
  ];

  const chartSettled = await mapWithConcurrency(
    chartTasks,
    DIRECTORY_MAX_OUTBOUND_CONCURRENCY,
    async (task) => {
      if (task.kind === "top") {
        const res = await fetchJsonWithStatus<AppleMarketingChartResponse>(
          task.url,
          timeoutMs,
          fetchImpl,
          { headers: appleHeaders, signal: options.signal, runInSlot: options.runInSlot }
        );
        return { kind: "top" as const, status: res.status, data: res.data };
      }
      const res = await fetchJsonWithStatus<AppleItunesRssGenreResponse>(
        task.url,
        timeoutMs,
        fetchImpl,
        { headers: appleHeaders, signal: options.signal, runInSlot: options.runInSlot }
      );
      return {
        kind: "genre" as const,
        genreCode: task.genreCode,
        status: res.status,
        data: res.data,
      };
    }
  );

  const topRes = chartSettled[0]?.status === "fulfilled" ? chartSettled[0].value : null;
  const topPayload = topRes && topRes.kind === "top" ? topRes.data : null;
  const topResults = topPayload?.feed?.results;

  if (Array.isArray(topResults) && topResults.length > 0) {
    let rank = 0;
    for (const item of topResults) {
      const id = typeof item?.id === "string" ? item.id.trim() : "";
      if (!/^\d+$/.test(id)) continue;
      rank += 1;
      const genreName = typeof item.genres?.[0]?.name === "string" ? item.genres[0].name.trim() : "";
      const cats = new Set<string>(["podcasts"]);
      const mapped = mapKeywordToCanonicalCategory(genreName);
      if (mapped && mapped !== "popular") cats.add(mapped);

      entryById.set(id, {
        id,
        name: cleanText(item.name || "", 120),
        artistName: cleanText(item.artistName || "", 100),
        url: typeof item.url === "string" ? item.url.trim() : "",
        primaryGenre: genreName,
        overallRank: rank,
        genreRank: null,
        categories: cats,
      });
    }
  } else if (!options.signal?.aborted) {
    if (topRes && topRes.status !== 200 && topRes.status !== 0 && topRes.status !== 404) {
      console.warn(
        JSON.stringify({
          event: "directory_apple_top_chart_http_error",
          storefront: cleanStorefront,
          status: topRes.status,
          fallback: "itunes_rss_toppodcasts",
        })
      );
    }
    // Fallback to iTunes RSS Top Podcasts JSON if Apple Marketing Tools API fails
    const rssTopFallback = await fetchJsonWithStatus<AppleItunesRssGenreResponse>(
      `https://itunes.apple.com/${cleanStorefront}/rss/toppodcasts/limit=25/json`,
      timeoutMs,
      fetchImpl,
      { headers: appleHeaders, signal: options.signal, runInSlot: options.runInSlot }
    );
    const rawFallbackEntries = rssTopFallback.data?.feed?.entry;
    const fallbackList = Array.isArray(rawFallbackEntries)
      ? rawFallbackEntries
      : rawFallbackEntries
        ? [rawFallbackEntries]
        : [];
    let rank = 0;
    for (const entry of fallbackList) {
      const id = String(entry?.id?.attributes?.["im:id"] || "").trim();
      if (!/^\d+$/.test(id)) continue;
      rank += 1;
      const genreName = cleanText(entry?.category?.attributes?.label || "", 60);
      const cats = new Set<string>(["podcasts"]);
      const mapped = mapKeywordToCanonicalCategory(genreName);
      if (mapped && mapped !== "popular") cats.add(mapped);
      entryById.set(id, {
        id,
        name: cleanText(entry?.["im:name"]?.label || "", 120),
        artistName: cleanText(entry?.["im:artist"]?.label || "", 100),
        url: typeof entry?.id?.label === "string" ? entry.id.label.trim() : "",
        primaryGenre: genreName,
        overallRank: rank,
        genreRank: null,
        categories: cats,
      });
    }
  }

  for (let i = 1; i < chartSettled.length; i += 1) {
    const settled = chartSettled[i];
    if (settled?.status !== "fulfilled" || settled.value.kind !== "genre") continue;
    const genreCode = settled.value.genreCode;
    const mappedCat = APPLE_GENRE_TO_CATEGORY[genreCode];
    const rawEntries = settled.value.data?.feed?.entry;
    const list = Array.isArray(rawEntries) ? rawEntries : rawEntries ? [rawEntries] : [];
    let gRank = 0;
    for (const entry of list) {
      const id = String(entry?.id?.attributes?.["im:id"] || "").trim();
      if (!/^\d+$/.test(id)) continue;
      gRank += 1;
      const existing = entryById.get(id);
      if (existing) {
        if (mappedCat) existing.categories.add(mappedCat);
        if (existing.genreRank === null || gRank < existing.genreRank) {
          existing.genreRank = gRank;
        }
      } else {
        const cats = new Set<string>(["podcasts"]);
        if (mappedCat) cats.add(mappedCat);
        entryById.set(id, {
          id,
          name: cleanText(entry?.["im:name"]?.label || "", 120),
          artistName: cleanText(entry?.["im:artist"]?.label || "", 100),
          url: typeof entry?.id?.label === "string" ? entry.id.label.trim() : "",
          primaryGenre: cleanText(entry?.category?.attributes?.label || "", 60),
          overallRank: null,
          genreRank: gRank,
          categories: cats,
        });
      }
    }
  }

  let allEntries = Array.from(entryById.values());
  if (allEntries.length === 0) return [];
  if (typeof options.maxLookupEntries === "number" && options.maxLookupEntries > 0) {
    allEntries = allEntries.slice(0, options.maxLookupEntries);
  }

  // Batch iTunes Lookup in small chunks (<= 15 IDs) with literal commas & clean standard headers
  const lookupById = new Map<string, ItunesLookupPodcast>();
  const chunks: ChartEntryMeta[][] = [];
  for (let i = 0; i < allEntries.length; i += APPLE_LOOKUP_BATCH_SIZE) {
    chunks.push(allEntries.slice(i, i + APPLE_LOOKUP_BATCH_SIZE));
  }

  let lookupBlockedBy403 = false;
  const lookupSettled = await mapWithConcurrency(
    chunks,
    Math.min(3, DIRECTORY_MAX_OUTBOUND_CONCURRENCY),
    async (chunk) => {
      if (lookupBlockedBy403 || options.signal?.aborted) {
        return { status: 0, data: null as ItunesLookupResponse | null };
      }
      const lookupUrl = `https://itunes.apple.com/lookup?id=${chunk.map((e) => e.id).join(",")}&entity=podcast&country=${cleanStorefront}`;
      const res = await fetchJsonWithStatus<ItunesLookupResponse>(
        lookupUrl,
        timeoutMs,
        fetchImpl,
        { headers: appleHeaders, signal: options.signal, runInSlot: options.runInSlot }
      );
      if (res.status === 403 || res.status === 429) {
        lookupBlockedBy403 = true;
        console.warn(
          JSON.stringify({
            event: "directory_apple_lookup_http_error",
            storefront: cleanStorefront,
            status: res.status,
            batch_size: chunk.length,
            fallback: "itunes_search",
          })
        );
      } else if (res.status !== 200 && res.status !== 0) {
        console.warn(
          JSON.stringify({
            event: "directory_apple_lookup_http_error",
            storefront: cleanStorefront,
            status: res.status,
            batch_size: chunk.length,
            fallback: "none",
          })
        );
      }
      return res;
    }
  );

  for (const res of lookupSettled) {
    if (res.status !== "fulfilled" || !Array.isArray(res.value.data?.results)) continue;
    for (const item of res.value.data.results) {
      const key = String(item?.collectionId ?? item?.trackId ?? "").trim();
      if (key) lookupById.set(key, item);
    }
  }

  // Automatic exact-ID fallback via `itunes.apple.com/search` when `lookup` returns 403
  if (lookupBlockedBy403 && lookupById.size === 0 && !options.signal?.aborted) {
    const maxSearchFallback = Math.max(0, options.maxSearchFallback ?? 12);
    const searchCandidates = allEntries.filter((e) => e.name.length > 0).slice(0, maxSearchFallback);
    let searchBlocked = false;
    const searchSettled = await mapWithConcurrency(
      searchCandidates,
      Math.min(3, DIRECTORY_MAX_OUTBOUND_CONCURRENCY),
      async (entry) => {
        if (searchBlocked || options.signal?.aborted) return null;
        const searchUrl = `https://itunes.apple.com/search?term=${encodeURIComponent(entry.name)}&media=podcast&entity=podcast&limit=3&country=${cleanStorefront}`;
        const res = await fetchJsonWithStatus<ItunesLookupResponse>(
          searchUrl,
          timeoutMs,
          fetchImpl,
          { headers: appleHeaders, signal: options.signal, runInSlot: options.runInSlot }
        );
        if (res.status === 403 || res.status === 429) {
          searchBlocked = true;
          console.warn(
            JSON.stringify({
              event: "directory_apple_search_http_error",
              storefront: cleanStorefront,
              status: res.status,
            })
          );
          return null;
        }
        const results = res.data?.results;
        if (!Array.isArray(results)) return null;
        const exact = results.find(
          (item) => String(item?.collectionId ?? item?.trackId ?? "").trim() === entry.id
        );
        return exact ? { id: entry.id, item: exact } : null;
      }
    );
    for (const sr of searchSettled) {
      if (sr.status === "fulfilled" && sr.value) {
        lookupById.set(sr.value.id, sr.value.item);
      }
    }
  }

  const language = APPLE_STOREFRONT_TO_LANGUAGE[cleanStorefront] || "en";
  const resolved: DirectoryCandidate[] = [];
  const seenFeedKeys = new Set<string>();

  for (const entry of allEntries) {
    const lookup = lookupById.get(entry.id);
    const rawFeedUrl = typeof lookup?.feedUrl === "string" ? lookup.feedUrl.trim() : "";
    if (!rawFeedUrl || !isSafePublicHttpUrl(rawFeedUrl) || isThirdPartyFeedProxyUrl(rawFeedUrl)) continue;

    const feedKey = canonicalFeedKey(rawFeedUrl);
    if (!feedKey || seenFeedKeys.has(feedKey)) continue;
    seenFeedKeys.add(feedKey);

    const title = cleanText(lookup?.collectionName || lookup?.trackName || entry.name, 120);
    if (!title || isDirtyDirectoryTitle(title)) continue;

    const iconUrl =
      sanitizeSafeHttpsIconUrl(lookup?.artworkUrl600) ??
      sanitizeSafeHttpsIconUrl(lookup?.artworkUrl100) ??
      null;

    const artist = cleanText(lookup?.artistName || entry.artistName, 100);
    const genre = cleanText(lookup?.primaryGenreName || entry.primaryGenre, 60);
    const subtitleParts = [artist, genre].filter(Boolean);
    const subtitle = subtitleParts.length > 0 ? subtitleParts.join(" · ") : "Apple Podcasts";

    const rawSiteUrl = (lookup?.collectionViewUrl || lookup?.trackViewUrl || entry.url).trim();
    const { siteUrl, siteDomain } = extractDomainAndSite(rawSiteUrl, rawFeedUrl);

    const bestRank = entry.overallRank ?? (entry.genreRank !== null ? entry.genreRank + 10 : 50);
    const badgeRank = entry.overallRank ?? entry.genreRank;
    const badge = badgeRank !== null ? `Apple Podcasts #${badgeRank}` : "Apple Podcasts";

    if (genre) {
      const mapped = mapKeywordToCanonicalCategory(genre);
      if (mapped && mapped !== "popular") entry.categories.add(mapped);
    }

    resolved.push({
      id: `apple-podcast-${cleanStorefront}-${entry.id}`,
      title,
      subtitle,
      feed_url: rawFeedUrl,
      fallback_feed_url: null,
      site_url: siteUrl,
      site_domain: siteDomain,
      language,
      categories: Array.from(entry.categories),
      source_kind: "podcast",
      transport: "direct_rss",
      icon_url: iconUrl,
      subscriber_count: null,
      provenance: "apple_podcasts_top",
      source_badge: badge,
      chart_rank: bestRank,
      verified_at: nowIso,
    });
  }

  return resolved;
}

/**
 * Fetches internal ReaderPod Django authority endpoint (`GET /v1/discover/catalog/directory-authority`).
 * Graceful no-op returning `{ sources: [], writers: [] }` if backend or worker secret is unavailable.
 * Logs structured `console.warn` on timeout, non-200 HTTP response, or malformed JSON (zero silent drops).
 */
export async function fetchDiscoverDirectoryAuthority(
  env: DirectorySyncEnv | undefined,
  fetchImpl: FetchLike = fetch,
  now: Date = new Date(),
  options: { timeoutMs?: number; runInSlot?: OutboundSlotRunner } = {}
): Promise<{ sources: DirectoryCandidate[]; writers: DirectoryCandidate[] }> {
  if (!env) return { sources: [], writers: [] };
  const workerSecret = (env.WORKER_SHARED_SECRET || env.INTERNAL_WORKER_SECRET || "").trim();
  if (!workerSecret) return { sources: [], writers: [] };

  const backendOrigin = (env.BACKEND_ORIGIN || "").trim().replace(/\/+$/, "");
  if (!backendOrigin && !env.DJANGO_BACKEND) {
    return { sources: [], writers: [] };
  }

  const timeoutMs = options.timeoutMs ?? DISCOVER_AUTHORITY_TIMEOUT_MS;
  const via = backendOrigin ? "backend_origin" : "django_container";

  const execute = async (): Promise<{
    sources: DirectoryCandidate[];
    writers: DirectoryCandidate[];
  }> => {
    const startedAtMs = Date.now();
    let attemptStartedAtMs = startedAtMs;
    const cleanups: Array<() => void> = [];
    let currentCleanup: (() => void) | null = null;
    const createAttemptInit = (): { init: RequestInit; signal: AbortSignal } => {
      if (currentCleanup) {
        currentCleanup();
        currentCleanup = null;
      }
      attemptStartedAtMs = Date.now();
      const scoped = createScopedAbortController(timeoutMs);
      currentCleanup = scoped.cleanup;
      cleanups.push(scoped.cleanup);
      return {
        signal: scoped.controller.signal,
        init: {
          method: "GET",
          redirect: "manual",
          signal: scoped.controller.signal,
          headers: {
            Accept: "application/json",
            "X-Worker-Secret": workerSecret,
            "Cache-Control": "no-store, no-cache",
          },
        },
      };
    };

    let activeSignal: AbortSignal | null = null;
    try {
      let resp: Response;
      const authorityPath = "/v1/discover/catalog/directory-authority?limit=300&writers_limit=120";
      if (backendOrigin) {
        const attempt = createAttemptInit();
        activeSignal = attempt.signal;
        resp = await fetchImpl(`${backendOrigin}${authorityPath}`, attempt.init);
      } else {
        const backendBinding = env.DJANGO_BACKEND as never;
        const { primaryInstance, fallbackInstance } = selectWorkflowDjangoContainerPool(env);
        const makeContainerRequest = () => {
          const attempt = createAttemptInit();
          activeSignal = attempt.signal;
          return new Request(`https://django.readerpod.internal${authorityPath}`, attempt.init);
        };
        resp = await fetchDjangoWithCapacityFallback({
          primaryInstance,
          fallbackInstance,
          makeRequest: makeContainerRequest,
          makeFallbackRequest: makeContainerRequest,
          getStub: (name) => getDjangoContainerStub(backendBinding, name),
          allowNonCapacityGetFallback: true,
          isTimeoutError: isUpstreamTimeoutError,
        });
      }
      if (!resp.ok) {
        await resp.body?.cancel().catch(() => {});
        console.warn(
          JSON.stringify({
            event: "directory_discover_authority_http_error",
            status: resp.status,
            via,
            elapsed_ms: Date.now() - startedAtMs,
          })
        );
        return { sources: [], writers: [] };
      }
      const remainingBodyMs = Math.max(100, timeoutMs - (Date.now() - attemptStartedAtMs));
      const bytes = await readBoundedBytes(resp, FETCH_REGISTRY_MAX_BODY_BYTES, remainingBodyMs);
      const rawText = new TextDecoder("utf-8", { fatal: false }).decode(bytes);
      let payload: unknown = null;
      try {
        payload = JSON.parse(rawText);
      } catch (parseErr) {
        console.warn(
          JSON.stringify({
            event: "directory_discover_authority_invalid_json",
            via,
            elapsed_ms: Date.now() - startedAtMs,
            error: parseErr instanceof Error ? parseErr.message : String(parseErr),
          })
        );
        return { sources: [], writers: [] };
      }
      return parseDiscoverAuthorityPayload(payload, now);
    } catch (err) {
      const isAbort =
        Boolean(activeSignal?.aborted) || (err instanceof Error && err.name === "AbortError");
      console.warn(
        JSON.stringify({
          event: isAbort
            ? "directory_discover_authority_timeout"
            : "directory_discover_authority_error",
          timeout_ms: timeoutMs,
          elapsed_ms: Date.now() - startedAtMs,
          via,
          error: err instanceof Error ? err.message : String(err),
        })
      );
      return { sources: [], writers: [] };
    } finally {
      for (const cleanup of cleanups) {
        cleanup();
      }
    }
  };

  // Internal Durable Object container RPC does not consume external TCP sockets; only gate external URLs.
  return options.runInSlot && via === "backend_origin" ? options.runInSlot(execute) : execute();
}

interface MergedFeedAccumulator {
  id: string;
  title: string;
  subtitle: string;
  feed_url: string;
  fallback_feed_url: string | null;
  site_url: string;
  site_domain: string;
  language: string;
  categories: Set<string>;
  source_kind: FeedSourceKind;
  transport: FeedTransportKind;
  author_id: string | null;
  iconUrl: string | null;
  iconUrlPriority: number;
  subscriber_count: number | null;
  provenances: Set<string>;
  badges: Array<{ label: string; priority: number }>;
  bestChartRank: number | null;
  trendPoints: number;
  trendHits: number;
  trendSources: Set<string>;
  dbAuthorityScore: number | null;
  avgQualityScore: number | null;
  recentPosts7d: number | null;
  lastPublishedAt: string | null;
  verifiedAt: string | null;
  isOfficialAggregator: boolean;
  isWriterEntry: boolean;
  hasPopularRssHubTag: boolean;
}

const BADGE_PRIORITY: Readonly<Record<string, number>> = {
  apple_podcasts_top: 100,
  hn_algolia: 95,
  lobsters: 90,
  discover_authority: 88,
  hatena_hotentry: 84,
  zenn_feed: 82,
  qiita_popular: 82,
  geeknews_rss: 82,
  journalduhacker: 82,
  linuxfr_atom: 80,
  kagi_smallweb_atom: 78,
  rsshub_popular: 74,
};

function badgePriorityForProvenance(provenance: string): number {
  return BADGE_PRIORITY[provenance] ?? 40;
}

function defaultBadgeForProvenance(provenance: string): string | null {
  switch (provenance) {
    case "apple_podcasts_top":
      return "Apple Podcasts";
    case "hn_algolia":
      return "HN Top";
    case "lobsters":
      return "Lobsters";
    case "discover_authority":
      return "Discover Verified";
    case "hatena_hotentry":
      return "Hatena Hotentry";
    case "zenn_feed":
      return "Zenn";
    case "qiita_popular":
      return "Qiita";
    case "geeknews_rss":
      return "GeekNews";
    case "journalduhacker":
      return "Journal du Hacker";
    case "linuxfr_atom":
      return "LinuxFr";
    case "kagi_smallweb_atom":
      return "Kagi Small Web";
    case "rsshub_popular":
      return "RSSHub Popular";
    default:
      return null;
  }
}

/**
 * Computes a fair, deterministic dynamic authority score (`0..100`) purely from live
 * signals (charts, community trend velocity, multi-source corroboration, freshness/activity,
 * real anonymous DB counts, and liveness probe health) with ZERO language bias.
 */
export function computeDynamicAuthorityScore(
  acc: {
    bestChartRank: number | null;
    trendPoints: number;
    trendHits: number;
    trendSourcesCount: number;
    dbAuthorityScore: number | null;
    avgQualityScore: number | null;
    provenanceCount: number;
    isOfficialAggregator: boolean;
    hasRssHubPopular: boolean;
    hasPopularRssHubTag: boolean;
    recentPosts7d: number | null;
    lastPublishedAt: string | null;
    subscriberCount: number | null;
    consecutiveFailures: number;
  },
  now: Date = new Date()
): number {
  // 1. Live Chart / Trend / DB Authority (0..42)
  let signalAuthority = 0;
  if (acc.bestChartRank !== null && acc.bestChartRank >= 1) {
    const chartScore = Math.max(24, 42 - Math.log2(acc.bestChartRank) * 3.2);
    signalAuthority = Math.max(signalAuthority, chartScore);
  }
  if (acc.trendPoints > 0 || acc.trendHits > 0) {
    const effective = Math.max(acc.trendPoints, acc.trendHits * 40);
    const trendScore = Math.min(40, 18 + Math.log1p(effective) * 3.4 + acc.trendSourcesCount * 4);
    signalAuthority = Math.max(signalAuthority, trendScore);
  }
  if (acc.dbAuthorityScore !== null && Number.isFinite(acc.dbAuthorityScore)) {
    signalAuthority = Math.max(signalAuthority, (Math.max(0, Math.min(100, acc.dbAuthorityScore)) * 42) / 100);
  }
  if (acc.isOfficialAggregator) {
    signalAuthority = Math.max(signalAuthority, 34);
  }
  if (acc.hasRssHubPopular) {
    signalAuthority = Math.max(signalAuthority, acc.hasPopularRssHubTag ? 32 : 26);
  }
  if (signalAuthority === 0) {
    // Open-licensed directory baseline (always below live chart / aggregator / verified authority)
    signalAuthority = 12;
  }

  // 2. Multi-Source Corroboration (0..22)
  const corroboration =
    acc.provenanceCount >= 3
      ? 22
      : acc.provenanceCount === 2
        ? 17
        : 10;

  // 3. Real Freshness & Activity (0..24, or stale penalty)
  let freshness = 6;
  const nowMs = now.getTime();
  if (acc.recentPosts7d !== null && acc.recentPosts7d > 0) {
    freshness = Math.min(24, 18 + Math.min(6, acc.recentPosts7d));
  } else if (acc.lastPublishedAt) {
    const pubMs = Date.parse(acc.lastPublishedAt);
    if (Number.isFinite(pubMs)) {
      const ageDays = Math.max(0, (nowMs - pubMs) / (24 * 60 * 60 * 1000));
      if (ageDays <= 7) freshness = 19;
      else if (ageDays <= 30) freshness = 14;
      else if (ageDays <= 90) freshness = 9;
      else if (ageDays <= 180) freshness = 4;
      else if (ageDays > 365) freshness = -8;
      else freshness = 0;
    }
  }

  // 4. Real Anonymous Community Subscribers & DB Quality Bonus (0..12)
  let qualityBonus = 0;
  if (acc.subscriberCount !== null && acc.subscriberCount >= 2) {
    qualityBonus += Math.min(8, Math.log2(acc.subscriberCount) * 2.5);
  }
  if (acc.avgQualityScore !== null && Number.isFinite(acc.avgQualityScore)) {
    const normalizedQ = acc.avgQualityScore > 1 ? acc.avgQualityScore / 100 : acc.avgQualityScore;
    qualityBonus += Math.max(0, Math.min(4, normalizedQ * 4));
  }

  // 5. Rolling Liveness Failure Penalty
  const failurePenalty =
    acc.consecutiveFailures >= 2 ? 15 : acc.consecutiveFailures === 1 ? 5 : 0;

  const rawScore = signalAuthority + corroboration + freshness + qualityBonus - failurePenalty;
  return Math.round(Math.max(0, Math.min(100, rawScore)) * 10) / 10;
}

/**
 * Merges raw candidates, applies rolling liveness probe state (dropping feeds with
 * `consecutive_failures >= 3`), scores dynamically, assigns fair 1-based per-language ranks,
 * and dynamically marks top authoritative items per language as `"popular"`.
 */
export function buildRankedDirectoryItems(
  candidates: readonly DirectoryCandidate[],
  probeState: DirectoryProbeState,
  now: Date = new Date()
): { items: FeedDirectoryItemDTO[]; writers: FeedDirectoryItemDTO[]; droppedDeadCount: number } {
  const merged = new Map<string, MergedFeedAccumulator>();

  for (const cand of candidates) {
    if (!isRssHubUrl(cand.feed_url) && isThirdPartyFeedProxyUrl(cand.feed_url)) {
      continue;
    }
    const cleanCandTitle = cleanText(cand.title, 120);
    if (isDirtyDirectoryTitle(cleanCandTitle)) {
      continue;
    }
    const safeFallbackFeedUrl =
      cand.fallback_feed_url &&
      (isRssHubUrl(cand.fallback_feed_url) || !isThirdPartyFeedProxyUrl(cand.fallback_feed_url))
        ? cand.fallback_feed_url
        : null;
    const feedKey = canonicalFeedKey(cand.feed_url);
    if (!feedKey) continue;

    const existing = merged.get(feedKey);
    const badgeLabel = cand.source_badge ?? defaultBadgeForProvenance(cand.provenance);
    const badgePriority = badgePriorityForProvenance(cand.provenance);
    const candIconUrl = sanitizeSafeHttpsIconUrl(cand.icon_url);
    const candPopularRssHub =
      cand.provenance === "rsshub_popular" && cand.categories.includes("popular");

    if (existing) {
      existing.provenances.add(cand.provenance);
      if (badgeLabel) {
        existing.badges.push({ label: badgeLabel, priority: badgePriority });
      }
      for (const cat of cand.categories) {
        const norm = normalizeCategorySlug(cat);
        if (norm && norm !== "popular") existing.categories.add(norm);
      }
      if (candPopularRssHub) existing.hasPopularRssHubTag = true;
      if (cleanCandTitle.length > existing.title.length && existing.title === existing.site_domain) {
        existing.title = cleanCandTitle;
      }
      if (cand.subtitle && existing.subtitle === existing.site_domain && cand.subtitle !== cand.site_domain) {
        existing.subtitle = cand.subtitle;
      }
      if (!existing.fallback_feed_url && safeFallbackFeedUrl) {
        existing.fallback_feed_url = safeFallbackFeedUrl;
      }
      if (!existing.author_id && cand.author_id) {
        existing.author_id = cand.author_id;
      }
      if (candIconUrl && (!existing.iconUrl || badgePriority > existing.iconUrlPriority)) {
        existing.iconUrl = candIconUrl;
        existing.iconUrlPriority = badgePriority;
      }
      if (cand.source_kind === "podcast") {
        existing.source_kind = "podcast";
      } else if (cand.source_kind === "writer" && existing.source_kind === "feed") {
        existing.source_kind = "writer";
      }
      if (cand.is_writer_entry) existing.isWriterEntry = true;
      if (cand.is_official_aggregator) existing.isOfficialAggregator = true;
      if (cand.chart_rank != null && (existing.bestChartRank === null || cand.chart_rank < existing.bestChartRank)) {
        existing.bestChartRank = cand.chart_rank;
      }
      if (cand.trend_points && cand.trend_points > 0) {
        existing.trendPoints += cand.trend_points;
        existing.trendSources.add(cand.provenance);
      }
      if (cand.trend_hits && cand.trend_hits > 0) {
        existing.trendHits += cand.trend_hits;
        existing.trendSources.add(cand.provenance);
      }
      if (cand.db_authority_score != null && (existing.dbAuthorityScore === null || cand.db_authority_score > existing.dbAuthorityScore)) {
        existing.dbAuthorityScore = cand.db_authority_score;
      }
      if (cand.avg_quality_score != null && (existing.avgQualityScore === null || cand.avg_quality_score > existing.avgQualityScore)) {
        existing.avgQualityScore = cand.avg_quality_score;
      }
      if (cand.subscriber_count != null && cand.subscriber_count >= 2) {
        existing.subscriber_count = Math.max(existing.subscriber_count ?? 0, cand.subscriber_count);
      }
      if (cand.recent_posts_7d != null && (existing.recentPosts7d === null || cand.recent_posts_7d > existing.recentPosts7d)) {
        existing.recentPosts7d = cand.recent_posts_7d;
      }
      if (cand.last_published_at && (!existing.lastPublishedAt || cand.last_published_at > existing.lastPublishedAt)) {
        existing.lastPublishedAt = cand.last_published_at;
      }
      if (cand.verified_at && (!existing.verifiedAt || cand.verified_at > existing.verifiedAt)) {
        existing.verifiedAt = cand.verified_at;
      }
      continue;
    }

    const normalizedLang = normalizeLanguageCode(cand.language) || "en";
    const resolvedLang = normalizedLang === "all" ? "en" : normalizedLang;
    const cats = new Set<string>();
    for (const cat of cand.categories) {
      const norm = normalizeCategorySlug(cat);
      if (norm && norm !== "popular") cats.add(norm);
    }
    if (cand.source_kind === "podcast") cats.add("podcasts");
    if (cand.source_kind === "writer" || cand.is_writer_entry) cats.add("writers");
    if (cats.size === 0) cats.add("ai-tech");

    const trendSources = new Set<string>();
    if ((cand.trend_points ?? 0) > 0 || (cand.trend_hits ?? 0) > 0) {
      trendSources.add(cand.provenance);
    }

    merged.set(feedKey, {
      id: cand.id || makeDeterministicFeedId("dyn", cand.feed_url),
      title: cleanCandTitle,
      subtitle: cand.subtitle || cand.site_domain,
      feed_url: cand.feed_url,
      fallback_feed_url: safeFallbackFeedUrl,
      site_url: cand.site_url,
      site_domain: cand.site_domain,
      language: resolvedLang,
      categories: cats,
      source_kind: cand.source_kind,
      transport: cand.transport,
      author_id: cand.author_id ?? null,
      iconUrl: candIconUrl,
      iconUrlPriority: candIconUrl ? badgePriority : -1,
      subscriber_count: cand.subscriber_count != null && cand.subscriber_count >= 2 ? cand.subscriber_count : null,
      provenances: new Set<string>([cand.provenance]),
      badges: badgeLabel ? [{ label: badgeLabel, priority: badgePriority }] : [],
      bestChartRank: cand.chart_rank ?? null,
      trendPoints: cand.trend_points ?? 0,
      trendHits: cand.trend_hits ?? 0,
      trendSources,
      dbAuthorityScore: cand.db_authority_score ?? null,
      avgQualityScore: cand.avg_quality_score ?? null,
      recentPosts7d: cand.recent_posts_7d ?? null,
      lastPublishedAt: cand.last_published_at ?? null,
      verifiedAt: cand.verified_at ?? null,
      isOfficialAggregator: Boolean(cand.is_official_aggregator),
      isWriterEntry: Boolean(cand.is_writer_entry) || cand.source_kind === "writer",
      hasPopularRssHubTag: candPopularRssHub,
    });
  }

  let droppedDeadCount = 0;
  const scoredByLang = new Map<
    string,
    Array<{ item: FeedDirectoryItemDTO; isWriter: boolean; hasLiveAuthority: boolean }>
  >();

  for (const [feedKey, acc] of merged.entries()) {
    // Strict "宁缺毋滥" authority bar: NEVER emit unranked community blog dumps,
    // Kagi Small Web firehose, or RSSHub alphabetical namespace dumps into directory `items`.
    if (!hasLivePopularAuthority(acc.provenances)) {
      continue;
    }

    const probe = probeState.entries[feedKey];
    const consecutiveFailures = probe?.consecutive_failures ?? 0;
    if (consecutiveFailures >= PROBE_DROP_FAILURE_THRESHOLD) {
      droppedDeadCount += 1;
      continue;
    }

    // Apply verified metadata from rolling probe
    const recentPosts7d =
      probe?.recent_posts_7d != null
        ? probe.recent_posts_7d
        : acc.recentPosts7d;
    const lastPublishedAt =
      probe?.last_published_at && (!acc.lastPublishedAt || probe.last_published_at > acc.lastPublishedAt)
        ? probe.last_published_at
        : acc.lastPublishedAt;
    const verifiedAt =
      probe?.verified_at && (!acc.verifiedAt || probe.verified_at > acc.verifiedAt)
        ? probe.verified_at
        : acc.verifiedAt;
    const probedTitle =
      probe?.discovered_title && !isDirtyDirectoryTitle(probe.discovered_title)
        ? cleanText(probe.discovered_title, 120)
        : null;
    const title = acc.title === acc.site_domain && probedTitle ? probedTitle : acc.title;
    if (isDirtyDirectoryTitle(title)) {
      continue;
    }
    const subtitle =
      acc.subtitle === acc.site_domain && probe?.discovered_subtitle
        ? probe.discovered_subtitle
        : acc.subtitle;
    const iconUrl =
      sanitizeSafeHttpsIconUrl(acc.iconUrl) ??
      sanitizeSafeHttpsIconUrl(probe?.discovered_icon_url) ??
      null;

    const authorityScore = computeDynamicAuthorityScore(
      {
        bestChartRank: acc.bestChartRank,
        trendPoints: acc.trendPoints,
        trendHits: acc.trendHits,
        trendSourcesCount: acc.trendSources.size,
        dbAuthorityScore: acc.dbAuthorityScore,
        avgQualityScore: acc.avgQualityScore,
        provenanceCount: acc.provenances.size,
        isOfficialAggregator: acc.isOfficialAggregator,
        hasRssHubPopular: acc.provenances.has("rsshub_popular"),
        hasPopularRssHubTag: acc.hasPopularRssHubTag,
        recentPosts7d,
        lastPublishedAt,
        subscriberCount: acc.subscriber_count,
        consecutiveFailures,
      },
      now
    );

    acc.badges.sort((a, b) => b.priority - a.priority || a.label.localeCompare(b.label));
    const sourceBadge = acc.badges[0]?.label ?? null;
    const provenanceSources = Array.from(acc.provenances).sort();
    const hasLiveAuthority = hasLivePopularAuthority(acc.provenances);

    const item: FeedDirectoryItemDTO = {
      id: acc.id,
      title,
      subtitle,
      feed_url: acc.feed_url,
      fallback_feed_url: acc.fallback_feed_url,
      site_url: acc.site_url,
      site_domain: acc.site_domain,
      language: acc.language,
      categories: Array.from(acc.categories),
      source_kind: acc.source_kind,
      transport: acc.transport,
      ...(acc.author_id ? { author_id: acc.author_id } : {}),
      icon_url: iconUrl,
      featured_rank: 1,
      rank: 1,
      authority_score: authorityScore,
      subscriber_count: acc.subscriber_count,
      origin_source: provenanceSources[0],
      source_badge: sourceBadge,
      provenance_sources: provenanceSources,
      recent_posts_7d: recentPosts7d,
      last_published_at: lastPublishedAt,
      verified_at: verifiedAt,
    };

    const langKey = acc.language;
    const bucket = scoredByLang.get(langKey);
    const entry = { item, isWriter: acc.isWriterEntry, hasLiveAuthority };
    if (bucket) bucket.push(entry);
    else scoredByLang.set(langKey, [entry]);
  }

  const allItems: FeedDirectoryItemDTO[] = [];
  const allWriters: FeedDirectoryItemDTO[] = [];

  for (const bucket of scoredByLang.values()) {
    bucket.sort((a, b) => compareByAuthority(a.item, b.item));
    // Never let unranked registry entries evict live-authority entries at the per-language cap.
    let capped = bucket;
    if (bucket.length > MAX_SNAPSHOT_ITEMS_PER_LANGUAGE) {
      const liveEntries = bucket.filter((e) => e.hasLiveAuthority);
      const unrankedEntries = bucket.filter((e) => !e.hasLiveAuthority);
      const selectedLive = liveEntries.slice(0, MAX_SNAPSHOT_ITEMS_PER_LANGUAGE);
      const remainingSlots = MAX_SNAPSHOT_ITEMS_PER_LANGUAGE - selectedLive.length;
      capped = [...selectedLive, ...unrankedEntries.slice(0, remainingSlots)];
      capped.sort((a, b) => compareByAuthority(a.item, b.item));
    }

    // Strict "宁缺毋滥" authority bar: ONLY items backed by genuine professional/authoritative
    // charts may appear in `items`, and a language MUST have `>= 3` authoritative items to
    // expose `"popular"` (otherwise `"popular"` stays empty for that language).
    const meetsPopularThreshold = capped.length >= MIN_POPULAR_ITEMS_PER_LANGUAGE;
    capped.forEach((entry, index) => {
      const rank = index + 1;
      entry.item.featured_rank = rank;
      entry.item.rank = rank;
      const withoutPopular = entry.item.categories.filter((c) => c !== "popular");
      if (
        meetsPopularThreshold &&
        (rank <= 30 || (entry.item.authority_score ?? 0) >= 50)
      ) {
        entry.item.categories = ["popular", ...withoutPopular];
      } else {
        entry.item.categories = withoutPopular;
      }
      allItems.push(entry.item);
      if (entry.isWriter || entry.item.source_kind === "writer") {
        allWriters.push(entry.item);
      }
    });
  }

  allItems.sort(compareByAuthority);
  allWriters.sort(compareByAuthority);

  return {
    items: allItems.slice(0, MAX_SNAPSHOT_TOTAL_ITEMS),
    writers: allWriters.slice(0, MAX_SNAPSHOT_WRITERS),
    droppedDeadCount,
  };
}

/**
 * Fair authority comparator used within every language bucket (ZERO artificial rank penalties).
 */
export function compareByAuthority(a: FeedDirectoryItemDTO, b: FeedDirectoryItemDTO): number {
  const scoreA = a.authority_score ?? 0;
  const scoreB = b.authority_score ?? 0;
  if (scoreA !== scoreB) return scoreB - scoreA;

  const postsA = a.recent_posts_7d ?? -1;
  const postsB = b.recent_posts_7d ?? -1;
  if (postsA !== postsB) return postsB - postsA;

  const pubA = a.last_published_at || "";
  const pubB = b.last_published_at || "";
  if (pubA !== pubB) return pubB.localeCompare(pubA);

  if (a.featured_rank !== b.featured_rank) {
    return a.featured_rank - b.featured_rank;
  }
  return a.id.localeCompare(b.id);
}

/**
 * Round-robin interleaves items across language buckets ONLY when multiple languages are active,
 * ranking within each language purely by `authority_score DESC`.
 */
export function interleaveDirectoryItemsByLanguage(
  items: FeedDirectoryItemDTO[],
  langs: string[] | null
): FeedDirectoryItemDTO[] {
  if (items.length <= 1) return [...items];

  const buckets = new Map<string, FeedDirectoryItemDTO[]>();
  for (const item of items) {
    const key = normalizeLanguageCode(item.language).toLowerCase();
    const list = buckets.get(key);
    if (list) list.push(item);
    else buckets.set(key, [item]);
  }

  for (const list of buckets.values()) {
    list.sort(compareByAuthority);
  }

  if (buckets.size === 1) {
    const onlyBucket = buckets.values().next().value;
    return onlyBucket ? [...onlyBucket] : [];
  }

  const orderedKeys: string[] = [];
  const seenKeys = new Set<string>();
  const preferredKeys =
    langs && langs.length > 0
      ? langs.map((code) => normalizeLanguageCode(code).toLowerCase())
      : CANONICAL_LANGUAGE_ROTATION;

  for (const key of preferredKeys) {
    if (buckets.has(key) && !seenKeys.has(key)) {
      seenKeys.add(key);
      orderedKeys.push(key);
    }
  }
  for (const key of Array.from(buckets.keys()).sort()) {
    if (!seenKeys.has(key)) {
      seenKeys.add(key);
      orderedKeys.push(key);
    }
  }

  const orderedBuckets = orderedKeys
    .map((key) => buckets.get(key))
    .filter((b): b is FeedDirectoryItemDTO[] => Boolean(b && b.length > 0));

  const interleaved: FeedDirectoryItemDTO[] = [];
  let round = 0;
  let added = true;
  while (added) {
    added = false;
    for (const bucket of orderedBuckets) {
      if (round < bucket.length) {
        interleaved.push(bucket[round]);
        added = true;
      }
    }
    round += 1;
  }
  return interleaved;
}

export function itemMatchesCategory(item: FeedDirectoryItemDTO, normalizedCategory: string): boolean {
  if (item.categories.some((c) => normalizeCategorySlug(c) === normalizedCategory)) {
    return true;
  }
  if (normalizedCategory === "writers" && item.source_kind === "writer") {
    return true;
  }
  if (normalizedCategory === "podcasts" && item.source_kind === "podcast") {
    return true;
  }
  return false;
}

export function matchesSearchQuery(item: FeedDirectoryItemDTO, queryLower: string): boolean {
  if (!queryLower) return true;
  if (item.title.toLowerCase().includes(queryLower)) return true;
  if (item.subtitle.toLowerCase().includes(queryLower)) return true;
  if (item.site_domain.toLowerCase().includes(queryLower)) return true;
  if (item.feed_url.toLowerCase().includes(queryLower)) return true;
  if (item.site_url.toLowerCase().includes(queryLower)) return true;
  if (item.id.toLowerCase().includes(queryLower)) return true;
  if (item.source_badge && item.source_badge.toLowerCase().includes(queryLower)) return true;
  if (item.categories.some((c) => c.toLowerCase().includes(queryLower))) return true;
  return false;
}

export interface FilterDirectoryItemsOptions {
  langs?: string[] | null;
  category?: string | null;
  query?: string | null;
  limit?: number;
}

/**
 * Filters items with STRICT content-language isolation when `langs` is specified,
 * canonical/aliased category matching, and fair authority ordering + multi-language interleaving.
 */
export function filterDirectoryItems(
  items: FeedDirectoryItemDTO[],
  options: FilterDirectoryItemsOptions = {}
): FeedDirectoryItemDTO[] {
  const langs = options.langs ? parseLanguageFilter(options.langs) : null;
  const langSet = langs ? new Set(langs.map((l) => l.toLowerCase())) : null;
  const normalizedCategory = normalizeCategorySlug(options.category);
  const queryLower = (options.query || "").trim().toLowerCase();

  const filtered = items.filter((item) => {
    if (langSet && !langSet.has(normalizeLanguageCode(item.language).toLowerCase())) {
      return false;
    }
    if (normalizedCategory && !itemMatchesCategory(item, normalizedCategory)) {
      return false;
    }
    if (queryLower && !matchesSearchQuery(item, queryLower)) {
      return false;
    }
    return true;
  });

  const ordered = interleaveDirectoryItemsByLanguage(filtered, langs);
  if (typeof options.limit === "number" && Number.isFinite(options.limit) && options.limit > 0) {
    return ordered.slice(0, options.limit);
  }
  return ordered;
}

export interface AssembleDynamicStarterPacksOptions {
  langs?: string[] | null;
  query?: string | null;
  rsshubEnabled?: boolean;
}

/**
 * Starter Packs are retired ("直接下掉 Starter Pack · 宁缺毋滥").
 * Retained as a D6 backward-compatible export that always returns `[]`.
 */
export function assembleDynamicStarterPacks(
  _recipes: readonly StarterPackRecipeConfig[],
  _items: readonly FeedDirectoryItemDTO[],
  _options: AssembleDynamicStarterPacksOptions = {}
): FeedStarterPackDTO[] {
  return [];
}

/**
 * Runs a bounded conditional-GET (`If-None-Match` / `If-Modified-Since`) rolling liveness
 * probe against the oldest-probed feeds in `candidates`, updating `recent_posts_7d`,
 * `last_published_at`, `verified_at`, and `consecutive_failures` in `probeState`.
 * Concurrency is strictly bounded (`<= 5`), and each `AbortController` timer starts only
 * after acquiring an outbound slot.
 */
export async function runRollingLivenessProbe(
  candidates: readonly DirectoryCandidate[],
  probeState: DirectoryProbeState,
  options: {
    batchSize?: number;
    fetchImpl?: FetchLike;
    runInSlot?: OutboundSlotRunner;
    now?: Date;
  } = {}
): Promise<{ probedCount: number; probeState: DirectoryProbeState }> {
  const batchSize = Math.max(0, options.batchSize ?? 20);
  const now = options.now ?? new Date();
  const nowMs = now.getTime();
  const nowIso = now.toISOString();

  if (batchSize === 0 || candidates.length === 0) {
    return { probedCount: 0, probeState };
  }

  const fetchImpl = options.fetchImpl ?? fetch;
  const uniqueHttpFeeds = new Map<string, string>();
  for (const cand of candidates) {
    if (cand.transport !== "direct_rss" || !isSafePublicHttpUrl(cand.feed_url)) continue;
    const key = canonicalFeedKey(cand.feed_url);
    if (key && !uniqueHttpFeeds.has(key)) {
      uniqueHttpFeeds.set(key, cand.feed_url);
    }
  }

  const queue: Array<{ key: string; url: string; lastProbedMs: number }> = [];
  for (const [key, url] of uniqueHttpFeeds.entries()) {
    const existing = probeState.entries[key];
    if (existing && existing.consecutive_failures >= PROBE_DROP_FAILURE_THRESHOLD) {
      const lastMs = Date.parse(existing.last_probed_at);
      if (Number.isFinite(lastMs) && nowMs - lastMs < PROBE_RECHECK_DEAD_AFTER_MS) {
        continue;
      }
    }
    const lastProbedMs = existing ? Date.parse(existing.last_probed_at) || 0 : 0;
    queue.push({ key, url, lastProbedMs });
  }

  queue.sort((a, b) => a.lastProbedMs - b.lastProbedMs || a.key.localeCompare(b.key));
  const selected = queue.slice(0, batchSize);
  const nextEntries: Record<string, FeedProbeStateEntry> = { ...probeState.entries };

  const sevenDaysAgoMs = nowMs - 7 * 24 * 60 * 60 * 1000;

  await mapWithConcurrency(
    selected,
    DIRECTORY_MAX_OUTBOUND_CONCURRENCY,
    async ({ key, url }) => {
      const execute = async (): Promise<void> => {
        const prev = nextEntries[key];
        const startedAtMs = Date.now();
        const { controller, cleanup } = createScopedAbortController(PROBE_FETCH_TIMEOUT_MS);
        try {
          const headers: Record<string, string> = {
            "User-Agent": READERPOD_FEED_UA,
            Accept:
              "application/atom+xml, application/rss+xml, application/feed+json, application/xml, text/xml;q=0.9",
          };
          if (prev?.etag) headers["If-None-Match"] = prev.etag;
          if (prev?.last_modified) headers["If-Modified-Since"] = prev.last_modified;

          const resp = await fetchImpl(url, {
            method: "GET",
            redirect: "follow",
            signal: controller.signal,
            headers,
          });

          const etag = resp.headers.get("ETag") || prev?.etag || null;
          const lastModified = resp.headers.get("Last-Modified") || prev?.last_modified || null;

          if (resp.status === 304) {
            await resp.body?.cancel().catch(() => {});
            nextEntries[key] = {
              ...prev,
              etag,
              last_modified: lastModified,
              last_probed_at: nowIso,
              verified_at: nowIso,
              consecutive_failures: 0,
              last_status: 304,
            };
            return;
          }

          if (resp.status === 429) {
            await resp.body?.cancel().catch(() => {});
            nextEntries[key] = {
              ...prev,
              last_probed_at: nowIso,
              consecutive_failures: prev?.consecutive_failures ?? 0,
              last_status: 429,
            };
            return;
          }

          if (!resp.ok) {
            await resp.body?.cancel().catch(() => {});
            nextEntries[key] = {
              ...prev,
              last_probed_at: nowIso,
              consecutive_failures: (prev?.consecutive_failures ?? 0) + 1,
              last_status: resp.status,
            };
            return;
          }

          const remainingBodyMs = Math.max(100, PROBE_FETCH_TIMEOUT_MS - (Date.now() - startedAtMs));
          const bytes = await readBoundedBytes(resp, PROBE_MAX_BODY_BYTES, remainingBodyMs);
          const bodyText = new TextDecoder("utf-8", { fatal: false }).decode(bytes);
          const contentType = resp.headers.get("Content-Type") || "";
          const doc = parseCanonicalFeed(bodyText, resp.url || url, { contentType, maxEntries: 30 });

          if (!doc) {
            nextEntries[key] = {
              ...prev,
              last_probed_at: nowIso,
              consecutive_failures: (prev?.consecutive_failures ?? 0) + 1,
              last_status: resp.status,
            };
            return;
          }

          let recentPosts7d = 0;
          let lastPublishedAt: string | null = prev?.last_published_at ?? null;
          for (const entry of doc.entries) {
            const pubIso = normalizeIsoTimestamp(entry.published_at || entry.updated_at);
            if (!pubIso) continue;
            const pubMs = Date.parse(pubIso);
            if (pubMs >= sevenDaysAgoMs && pubMs <= nowMs + 24 * 60 * 60 * 1000) {
              recentPosts7d += 1;
            }
            if (!lastPublishedAt || pubIso > lastPublishedAt) {
              lastPublishedAt = pubIso;
            }
          }

          const rawDiscoveredTitle = doc.title ? cleanText(doc.title, 120) : null;
          const safeDiscoveredTitle =
            rawDiscoveredTitle && !isDirtyDirectoryTitle(rawDiscoveredTitle)
              ? rawDiscoveredTitle
              : null;
          const prevTitle =
            prev?.discovered_title && !isDirtyDirectoryTitle(prev.discovered_title)
              ? prev.discovered_title
              : null;
          const discoveredIconUrl =
            sanitizeSafeHttpsIconUrl(doc.avatar_url) ??
            sanitizeSafeHttpsIconUrl(prev?.discovered_icon_url) ??
            null;

          nextEntries[key] = {
            etag,
            last_modified: lastModified,
            last_probed_at: nowIso,
            verified_at: nowIso,
            recent_posts_7d: recentPosts7d,
            last_published_at: lastPublishedAt,
            consecutive_failures: 0,
            last_status: resp.status,
            discovered_title: safeDiscoveredTitle ?? prevTitle,
            discovered_subtitle: doc.description ? cleanText(doc.description, 160) : prev?.discovered_subtitle ?? null,
            discovered_icon_url: discoveredIconUrl,
          };
        } catch {
          nextEntries[key] = {
            ...prev,
            last_probed_at: nowIso,
            consecutive_failures: (prev?.consecutive_failures ?? 0) + 1,
            last_status: 0,
          };
        } finally {
          cleanup();
        }
      };

      if (options.runInSlot) {
        await options.runInSlot(execute);
      } else {
        await execute();
      }
    }
  );

  // Prune probe state to bounded size (keep most recently probed)
  const entryPairs = Object.entries(nextEntries);
  if (entryPairs.length > MAX_PROBE_STATE_ENTRIES) {
    entryPairs.sort(([, a], [, b]) => b.last_probed_at.localeCompare(a.last_probed_at));
    const bounded: Record<string, FeedProbeStateEntry> = {};
    for (const [k, v] of entryPairs.slice(0, MAX_PROBE_STATE_ENTRIES)) {
      bounded[k] = v;
    }
    return {
      probedCount: selected.length,
      probeState: { schema_version: 1, updated_at: nowIso, entries: bounded },
    };
  }

  return {
    probedCount: selected.length,
    probeState: { schema_version: 1, updated_at: nowIso, entries: nextEntries },
  };
}

/**
 * Resolves live domain trend signals (HN, Lobsters, Kagi Small Web Atom, Hatena, Journal du Hacker,
 * GeekNews) into real subscribable `DirectoryCandidate`s using the live domain -> feed index
 * (`kagisearch/smallweb` + open registries) plus bounded `<link rel="alternate">` discovery.
 */
async function resolveTrendSignalsToCandidates(
  signals: readonly DomainTrendSignal[],
  domainIndex: Map<string, string>,
  existingByDomain: ReadonlyMap<string, DirectoryCandidate>,
  options: {
    maxDiscoveryProbes: number;
    fetchImpl: FetchLike;
    timeoutMs: number;
    runInSlot?: OutboundSlotRunner;
    signal?: AbortSignal;
    now: Date;
  }
): Promise<DirectoryCandidate[]> {
  const candidates: DirectoryCandidate[] = [];
  const unindexed: DomainTrendSignal[] = [];

  for (const sig of signals) {
    // Exact host matches ALWAYS take priority over apex fallback so subdomains with
    // dedicated feeds never get hijacked by a sibling subdomain.
    const exactExisting = existingByDomain.get(sig.domain);
    const exactIndexed = domainIndex.get(sig.domain) ?? null;
    const apex = !isMultiTenantPlatformHost(sig.domain) ? registrableDomain(sig.domain) : "";
    const apexExisting = !exactExisting && !exactIndexed && apex ? existingByDomain.get(apex) : undefined;
    const existing = exactExisting ?? apexExisting;
    const resolvedFeedUrl =
      exactExisting?.feed_url ??
      exactIndexed ??
      apexExisting?.feed_url ??
      lookupDomainInIndex(domainIndex, sig.domain) ??
      resolveProtocolNativeFeedUrl(sig.siteUrl);
    if (resolvedFeedUrl && isSafePublicHttpUrl(resolvedFeedUrl) && !isThirdPartyFeedProxyUrl(resolvedFeedUrl)) {
      const { siteUrl, siteDomain } = extractDomainAndSite(existing?.site_url || sig.siteUrl, resolvedFeedUrl);
      const existingCleanTitle =
        existing?.title && !isDirtyDirectoryTitle(existing.title) ? existing.title : "";
      const cleanAuthor = sanitizeTrendAuthorName(sig.authorName);
      const resolvedDomainLabel = siteDomain || sig.domain;
      const title =
        existingCleanTitle ||
        (cleanAuthor &&
        resolvedDomainLabel &&
        cleanAuthor.toLowerCase() !== resolvedDomainLabel.toLowerCase()
          ? `${cleanAuthor} (${resolvedDomainLabel})`
          : cleanAuthor || resolvedDomainLabel);
      if (!title || isDirtyDirectoryTitle(title)) continue;

      const subtitle = existing?.subtitle || sig.sampleTitle || resolvedDomainLabel;
      const isWriter = sig.treatAsWriter || existing?.source_kind === "writer";
      const categories = new Set<string>([...(existing?.categories ?? []), ...sig.categories]);
      if (isWriter) categories.add("writers");

      candidates.push({
        title,
        subtitle,
        feed_url: resolvedFeedUrl,
        fallback_feed_url: existing?.fallback_feed_url ?? null,
        site_url: siteUrl,
        site_domain: resolvedDomainLabel,
        language: existing?.language || sig.language,
        categories: Array.from(categories),
        source_kind: existing?.source_kind ?? (isWriter ? "writer" : "feed"),
        transport: "direct_rss",
        icon_url: sanitizeSafeHttpsIconUrl(existing?.icon_url),
        subscriber_count: null,
        provenance: sig.sourceId,
        source_badge: sig.badge,
        trend_points: sig.points,
        trend_hits: sig.hits,
        last_published_at: sig.publishedAt,
        verified_at: options.now.toISOString(),
        is_writer_entry: isWriter,
      });
    } else if (!isMultiTenantPlatformHost(sig.domain)) {
      unindexed.push(sig);
    }
  }

  // Bounded `<link rel="alternate">` discovery for top unindexed trending domains
  const toProbe = unindexed
    .sort((a, b) => b.points - a.points)
    .slice(0, Math.max(0, options.maxDiscoveryProbes));

  if (toProbe.length > 0) {
    const discovered = await mapWithConcurrency(
      toProbe,
      DIRECTORY_MAX_OUTBOUND_CONCURRENCY,
      async (sig): Promise<DirectoryCandidate | null> => {
        const homeUrl = sig.siteUrl;
        if (!isSafePublicHttpUrl(homeUrl)) return null;
        const resp = await fetchTextWithTimeout(homeUrl, Math.min(options.timeoutMs, 3_500), options.fetchImpl, {
          maxBytes: FETCH_FEED_MAX_BODY_BYTES,
          signal: options.signal,
          runInSlot: options.runInSlot,
        });
        if (resp.status !== 200 || !resp.text) return null;
        const alternates = discoverAlternateFeedUrlsFromHtml(resp.text.slice(0, 131_072), homeUrl);
        const safeAlt = alternates.find((u) => isSafePublicHttpUrl(u) && !isThirdPartyFeedProxyUrl(u));
        if (!safeAlt) return null;

        if (!isSharedRootDomainIndexHost(sig.domain) && !isUserScopedPathUrl(safeAlt)) {
          domainIndex.set(sig.domain, safeAlt);
        }
        const titleMatch = /<title\b[^>]*>([\s\S]*?)<\/title>/i.exec(resp.text.slice(0, 32_768));
        const rawPageTitle = titleMatch?.[1] ? cleanText(titleMatch[1], 120) : "";
        const title = rawPageTitle && !isDirtyDirectoryTitle(rawPageTitle) ? rawPageTitle : sig.domain;
        if (!title || isDirtyDirectoryTitle(title)) return null;

        return {
          title,
          subtitle: sig.sampleTitle || sig.domain,
          feed_url: safeAlt,
          fallback_feed_url: null,
          site_url: homeUrl,
          site_domain: sig.domain,
          language: sig.language,
          categories: sig.treatAsWriter ? [...sig.categories, "writers"] : [...sig.categories],
          source_kind: sig.treatAsWriter ? "writer" : "feed",
          transport: "direct_rss",
          subscriber_count: null,
          provenance: sig.sourceId,
          source_badge: sig.badge,
          trend_points: sig.points,
          trend_hits: sig.hits,
          last_published_at: sig.publishedAt,
          verified_at: options.now.toISOString(),
          is_writer_entry: sig.treatAsWriter,
        };
      }
    );

    for (const res of discovered) {
      if (res.status === "fulfilled" && res.value) {
        candidates.push(res.value);
      }
    }
  }

  return candidates;
}

async function readR2Json<T>(bucket: R2Bucket | undefined, key: string): Promise<T | null> {
  if (!bucket) return null;
  try {
    const obj = await bucket.get(key);
    if (!obj) return null;
    return (await obj.json()) as T;
  } catch {
    return null;
  }
}

export async function readLiveDirectorySnapshot(
  env: DirectorySyncEnv | undefined
): Promise<LiveDirectorySnapshot | null> {
  const parsed = await readR2Json<LiveDirectorySnapshot>(
    env?.CONTENT_BUCKET,
    DIRECTORY_LIVE_SNAPSHOT_R2_KEY
  );
  if (
    !parsed ||
    parsed.schema_version !== DIRECTORY_LIVE_SCHEMA_VERSION ||
    !Array.isArray(parsed.items)
  ) {
    return null;
  }
  return parsed;
}

export async function readLiveDomainIndex(
  env: DirectorySyncEnv | undefined
): Promise<Map<string, string>> {
  const parsed = await readR2Json<LiveDomainIndexSnapshot>(
    env?.CONTENT_BUCKET,
    DIRECTORY_DOMAIN_INDEX_R2_KEY
  );
  if (!parsed || !parsed.domains || typeof parsed.domains !== "object") {
    return new Map();
  }
  return new Map(Object.entries(parsed.domains));
}

/**
 * Builds the dedicated, search-only multi-language open-registry snapshot
 * (`feeds/directory-live/v2-search-index.json`) from open-licensed registry candidates.
 *
 * Strictly separate from user-visible `v2.json` charts (`items` / `writers`), preserving
 * title + subtitle + language metadata so multi-language keyword search can match curated
 * open-registry publications without polluting authoritative charts.
 */
export function buildSearchIndexSnapshot(
  candidates: readonly DirectoryCandidate[],
  nowIso: string
): LiveSearchIndexSnapshot {
  const items: LiveSearchIndexEntry[] = [];
  const seen = new Set<string>();

  for (const cand of candidates) {
    if (items.length >= MAX_SEARCH_INDEX_ENTRIES) break;
    const rawFeedUrl = typeof cand.feed_url === "string" ? cand.feed_url.trim() : "";
    if (!rawFeedUrl || !isSafePublicHttpUrl(rawFeedUrl) || isThirdPartyFeedProxyUrl(rawFeedUrl)) {
      continue;
    }

    const title = cleanText(cand.title, 120);
    if (!title || isDirtyDirectoryTitle(title)) {
      continue;
    }

    const feedKey = canonicalFeedKey(rawFeedUrl);
    if (!feedKey || seen.has(feedKey)) {
      continue;
    }

    const extracted = extractDomainAndSite(cand.site_url, rawFeedUrl);
    const siteDomain = extracted.siteDomain || normalizeDomain(cand.site_domain || "");
    if (!siteDomain) {
      continue;
    }
    const siteUrl = extracted.siteUrl || `https://${siteDomain}`;

    seen.add(feedKey);

    const subtitle = cleanText(cand.subtitle, 160);
    const normalizedLang = cand.language ? normalizeLanguageCode(cand.language) : "";
    const language = normalizedLang && normalizedLang !== "all" ? normalizedLang : null;

    const categories: string[] = [];
    const seenCats = new Set<string>();
    if (Array.isArray(cand.categories)) {
      for (const rawCat of cand.categories) {
        if (typeof rawCat !== "string") continue;
        const slug = normalizeCategorySlug(rawCat);
        if (!slug || slug === "popular" || seenCats.has(slug)) continue;
        seenCats.add(slug);
        categories.push(slug);
      }
    }

    const sourceKind = normalizeSourceKind(cand.source_kind, "feed");

    items.push({
      id: makeDeterministicFeedId("reg", rawFeedUrl),
      title,
      subtitle,
      feed_url: rawFeedUrl,
      site_url: siteUrl,
      site_domain: siteDomain,
      language,
      categories,
      source_kind: sourceKind,
      transport: "direct_rss",
    });
  }

  return {
    schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
    generated_at: nowIso,
    items,
  };
}

export function buildIndependentBlogDirectoryCandidates(): DirectoryCandidate[] {
  const out: DirectoryCandidate[] = [];
  for (const blog of INDEPENDENT_BLOGS_CATALOG.blogs) {
    if (!isSafePublicHttpUrl(blog.feed_url) || isThirdPartyFeedProxyUrl(blog.feed_url)) {
      continue;
    }
    const title = cleanText(blog.name, 120);
    if (!title || isDirtyDirectoryTitle(title)) {
      continue;
    }
    const domain = normalizeDomain(blog.domain);
    if (!domain) continue;
    const siteUrl = isSafePublicHttpUrl(blog.site_url) ? blog.site_url : `https://${domain}`;
    out.push({
      title,
      subtitle: cleanText(blog.subtitle, 160),
      feed_url: blog.feed_url,
      fallback_feed_url: null,
      site_url: siteUrl,
      site_domain: domain,
      language: normalizeLanguageCode(blog.language) || "en",
      categories: mapIndependentBlogTopicsToDirectoryCategories(blog.topics),
      source_kind: "writer",
      transport: "direct_rss",
      provenance: INDEPENDENT_BLOGS_PROVENANCE,
      last_published_at: blog.last_published_at,
      verified_at: INDEPENDENT_BLOGS_CATALOG.validated_at,
      is_writer_entry: true,
    });
  }
  return out;
}

export async function readLiveSearchIndex(
  env: DirectorySyncEnv | undefined
): Promise<LiveSearchIndexEntry[]> {
  const parsed = await readR2Json<LiveSearchIndexSnapshot>(
    env?.CONTENT_BUCKET,
    DIRECTORY_SEARCH_INDEX_R2_KEY
  );
  if (
    !parsed ||
    parsed.schema_version !== DIRECTORY_LIVE_SCHEMA_VERSION ||
    !Array.isArray(parsed.items)
  ) {
    return [];
  }
  return parsed.items.filter(
    (item): item is LiveSearchIndexEntry =>
      Boolean(
        item &&
          typeof item === "object" &&
          typeof item.id === "string" &&
          item.id.length > 0 &&
          typeof item.title === "string" &&
          item.title.length > 0 &&
          typeof item.feed_url === "string" &&
          item.feed_url.length > 0 &&
          typeof item.site_domain === "string" &&
          item.site_domain.length > 0
      )
  );
}

async function refreshOpenRegistries(
  existingCache: DirectoryRegistryCache | null,
  options: {
    forceRefresh: boolean;
    fetchImpl: FetchLike;
    timeoutMs: number;
    runInSlot?: OutboundSlotRunner;
    now: Date;
  }
): Promise<{
  cache: DirectoryRegistryCache;
  candidates: DirectoryCandidate[];
  domainIndex: Map<string, string>;
  sourceStats: Record<string, number>;
}> {
  const nowIso = options.now.toISOString();
  const nowMs = options.now.getTime();
  const nextSources: Record<string, RegistryCacheSourceEntry> = { ...(existingCache?.sources ?? {}) };
  const sourceStats: Record<string, number> = {};

  const cacheAgeMs = existingCache?.updated_at ? nowMs - (Date.parse(existingCache.updated_at) || 0) : Infinity;
  const shouldFetchRegistries = options.forceRefresh || !existingCache || cacheAgeMs >= DIRECTORY_REGISTRY_REFRESH_MS;

  const manifestById = new Map(
    DIRECTORY_CONFIG.authoritative_sources_manifest.map((entry) => [entry.id, entry])
  );

  // 1. Fetch `kagisearch/smallweb` first so Korean/other parsers can resolve domains against it.
  //    Keep it in `smallwebDomainMap` separately so curated multi-language registries are always
  //    inserted into `domainIndex` BEFORE `smallweb` fills remaining capacity up to MAX_DOMAIN_INDEX_ENTRIES.
  const smallwebEntry = manifestById.get("kagisearch_smallweb_index");
  let freshSmallwebMap: Map<string, string> | null = null;
  if (shouldFetchRegistries && smallwebEntry?.url) {
    const prev = nextSources.kagisearch_smallweb_index;
    const res = await fetchTextWithTimeout(smallwebEntry.url, options.timeoutMs, options.fetchImpl, {
      etag: prev?.etag,
      lastModified: prev?.last_modified,
      maxBytes: FETCH_REGISTRY_MAX_BODY_BYTES,
      runInSlot: options.runInSlot,
    });
    if (res.status === 200 && res.text) {
      const parsedMap = parseSmallwebDomainIndex(res.text);
      freshSmallwebMap = parsedMap;
      const boundedObj: Record<string, string> = {};
      let count = 0;
      for (const [k, v] of parsedMap.entries()) {
        if (count >= MAX_DOMAIN_INDEX_ENTRIES) break;
        boundedObj[k] = v;
        count += 1;
      }
      nextSources.kagisearch_smallweb_index = {
        etag: res.etag,
        last_modified: res.lastModified,
        fetched_at: nowIso,
        candidates: [],
        domain_index_entries: boundedObj,
      };
    } else if (res.status === 304 && prev) {
      nextSources.kagisearch_smallweb_index = { ...prev, fetched_at: nowIso };
    }
  }

  const smallwebDomainMap = new Map<string, string>(
    Object.entries(nextSources.kagisearch_smallweb_index?.domain_index_entries ?? {})
  );
  const smallwebLookupMap = freshSmallwebMap ?? smallwebDomainMap;
  sourceStats.kagisearch_smallweb_index = smallwebDomainMap.size;

  // 2. Flatten remaining open-licensed MIT/CC0 registries and fetch with bounded concurrency (<= 5)
  const registryIds = [
    "tidings_rss",
    "timqian_chinese_indie_blogs",
    "yamadashy_tech_blogs",
    "plenaryapp_awesome_rss",
    "tuan3w_awesome_tech_rss",
    "maczniak_korean_techblog",
  ] as const;

  if (shouldFetchRegistries) {
    type RegistryFetchTask =
      | { kind: "plenary_country"; url: string; language: string }
      | {
          kind: "single";
          id:
            | "tidings_rss"
            | "timqian_chinese_indie_blogs"
            | "yamadashy_tech_blogs"
            | "tuan3w_awesome_tech_rss"
            | "maczniak_korean_techblog";
          url: string;
        };

    const tasks: RegistryFetchTask[] = [];
    for (const id of registryIds) {
      const entry = manifestById.get(id);
      if (!entry) continue;
      if (id === "plenaryapp_awesome_rss" && Array.isArray(entry.country_feeds)) {
        for (const cf of entry.country_feeds) {
          tasks.push({ kind: "plenary_country", url: cf.url, language: cf.language });
        }
      } else if (id !== "plenaryapp_awesome_rss" && entry.url) {
        tasks.push({ kind: "single", id, url: entry.url });
      }
    }

    const mergedPlenary: DirectoryCandidate[] = [];
    await mapWithConcurrency(
      tasks,
      DIRECTORY_MAX_OUTBOUND_CONCURRENCY,
      async (task) => {
        if (task.kind === "plenary_country") {
          const res = await fetchTextWithTimeout(task.url, options.timeoutMs, options.fetchImpl, {
            maxBytes: FETCH_REGISTRY_MAX_BODY_BYTES,
            runInSlot: options.runInSlot,
          });
          if (res.status === 200 && res.text) {
            const parsed = parseOpmlFeeds(res.text, {
              defaultLanguage: task.language,
              sourceId: "plenaryapp_awesome_rss",
              defaultCategories: ["news"],
            });
            mergedPlenary.push(...parsed);
          }
          return;
        }

        const prev = nextSources[task.id];
        const res = await fetchTextWithTimeout(task.url, options.timeoutMs, options.fetchImpl, {
          etag: prev?.etag,
          lastModified: prev?.last_modified,
          maxBytes: FETCH_REGISTRY_MAX_BODY_BYTES,
          runInSlot: options.runInSlot,
        });
        if (res.status === 304 && prev) {
          nextSources[task.id] = { ...prev, fetched_at: nowIso };
          return;
        }
        if (res.status !== 200 || !res.text) return;

        let parsed: DirectoryCandidate[] = [];
        if (task.id === "timqian_chinese_indie_blogs") {
          parsed = parseTimqianBlogsCsv(res.text);
        } else if (task.id === "tidings_rss") {
          try {
            parsed = parseTidingsFeedsJson(JSON.parse(res.text));
          } catch {
            parsed = [];
          }
        } else if (task.id === "yamadashy_tech_blogs") {
          parsed = parseYamadashyFeedInfoList(res.text);
        } else if (task.id === "tuan3w_awesome_tech_rss") {
          parsed = parseOpmlFeeds(res.text, {
            defaultLanguage: "en",
            sourceId: "tuan3w_awesome_tech_rss",
            defaultCategories: ["engineering", "ai-tech"],
          });
        } else if (task.id === "maczniak_korean_techblog") {
          parsed = parseKoreanTechBlogsMarkdown(res.text, smallwebLookupMap);
        }

        if (parsed.length > 0) {
          nextSources[task.id] = {
            etag: res.etag,
            last_modified: res.lastModified,
            fetched_at: nowIso,
            candidates: parsed,
          };
        }
      }
    );

    if (mergedPlenary.length > 0) {
      nextSources.plenaryapp_awesome_rss = {
        etag: null,
        last_modified: null,
        fetched_at: nowIso,
        candidates: mergedPlenary,
      };
    }
  }

  // Insert curated multi-language open registries and live-validated independent blogs BEFORE
  // `kagisearch/smallweb` so smallweb's >20,000 English indie blogs never crowd out curated
  // multi-language entries when bounded to `MAX_DOMAIN_INDEX_ENTRIES`.
  const domainIndex = new Map<string, string>();
  const allCandidates: DirectoryCandidate[] = [];
  for (const id of registryIds) {
    const list = nextSources[id]?.candidates ?? [];
    sourceStats[id] = list.length;
    for (const cand of list) {
      allCandidates.push(cand);
      const host = normalizeDomain(cand.site_domain);
      if (
        host &&
        cand.transport === "direct_rss" &&
        !isSharedRootDomainIndexHost(host) &&
        !isUserScopedPathUrl(cand.feed_url) &&
        !isUserScopedPathUrl(cand.site_url) &&
        !domainIndex.has(host)
      ) {
        domainIndex.set(host, cand.feed_url);
      }
    }
  }
  const independentBlogCandidates = buildIndependentBlogDirectoryCandidates();
  sourceStats.live_validated_independent_blogs = independentBlogCandidates.length;
  for (const cand of independentBlogCandidates) {
    allCandidates.push(cand);
    const host = normalizeDomain(cand.site_domain);
    if (
      host &&
      cand.transport === "direct_rss" &&
      !isSharedRootDomainIndexHost(host) &&
      !isUserScopedPathUrl(cand.feed_url) &&
      !isUserScopedPathUrl(cand.site_url) &&
      !domainIndex.has(host)
    ) {
      domainIndex.set(host, cand.feed_url);
    }
  }
  for (const [host, feedUrl] of smallwebDomainMap.entries()) {
    if (!isSharedRootDomainIndexHost(host) && !isUserScopedPathUrl(feedUrl) && !domainIndex.has(host)) {
      domainIndex.set(host, feedUrl);
    }
  }

  return {
    cache: {
      schema_version: 1,
      updated_at: shouldFetchRegistries ? nowIso : existingCache?.updated_at ?? nowIso,
      sources: nextSources,
    },
    candidates: allCandidates,
    domainIndex,
    sourceStats,
  };
}

/**
 * Ultra-fast cold bootstrap path (`mode === "fast_bootstrap"`):
 * - NEVER fetches the 12 GitHub registries or wakes `DjangoBackendContainer` / `RssHubContainer`.
 * - Fetches ONLY the fastest lightweight live sources for the requested `langs` under a hard
 *   `2,200ms` overall deadline, preserving all partial results that finish before the deadline.
 * - Defers `JSON.stringify` + R2 persistence inside `ctx.waitUntil` so writes NEVER block HTTP.
 * - In Staging (`READERPOD_ENVIRONMENT === "staging"`), NEVER writes a partial snapshot over
 *   `feeds/directory-live/v2.json` so Staging cannot shadow Production's full R2 snapshot.
 */
async function runFastBootstrapSync(
  env: DirectorySyncEnv | undefined,
  options: SyncLiveDirectoryOptions,
  now: Date,
  runInSlot: OutboundSlotRunner
): Promise<SyncLiveDirectoryResult> {
  const fetchImpl = options.fetchImpl ?? fetch;
  const nowIso = now.toISOString();
  const bucket = env?.CONTENT_BUCKET;
  const isStaging = isStagingDirectoryEnv(env);
  const budgetMs = Math.max(50, options.bootstrapBudgetMs ?? FAST_BOOTSTRAP_BUDGET_MS);
  const deadlineMs = Date.now() + budgetMs;
  const remainingMs = (): number => Math.max(50, deadlineMs - Date.now());

  const manifestById = new Map(
    DIRECTORY_CONFIG.authoritative_sources_manifest.map((entry) => [entry.id, entry])
  );

  const normalizedLangs = options.langs ? parseLanguageFilter(options.langs) : null;
  const langSet =
    normalizedLangs && normalizedLangs.length > 0
      ? new Set(normalizedLangs.map((l) => l.toLowerCase()))
      : null;
  const wantsLang = (code: string): boolean => !langSet || langSet.has(code.toLowerCase());

  const storefronts: string[] = [];
  if (options.storefronts && options.storefronts.length > 0) {
    storefronts.push(...options.storefronts);
  } else if (langSet) {
    const seenSf = new Set<string>();
    for (const rawLang of normalizedLangs ?? []) {
      const sf = LANGUAGE_TO_APPLE_STOREFRONT[rawLang];
      if (sf && !seenSf.has(sf)) {
        seenSf.add(sf);
        storefronts.push(sf);
      }
    }
  } else {
    storefronts.push("us", "cn", "jp");
  }

  const bootstrapAbort = new AbortController();
  const allCandidates: DirectoryCandidate[] = [];
  const allTrendSignals: DomainTrendSignal[] = [];
  const sourceStats: Record<string, number> = {
    apple_podcasts_top: 0,
    discover_authority: 0,
    rsshub_container_popular: 0,
  };
  let domainIndex = new Map<string, string>();

  const fastTasks: Array<() => Promise<void>> = [];

  if (bucket) {
    fastTasks.push(async () => {
      const existingIndex = await readLiveDomainIndex(env);
      if (existingIndex.size > 0) {
        domainIndex = existingIndex;
      }
    });
  }

  for (const sf of storefronts) {
    fastTasks.push(async () => {
      const pods = await fetchApplePodcastsChartsForStorefront(sf, {
        fetchImpl,
        timeoutMs: Math.min(FETCH_BOOTSTRAP_TIMEOUT_MS, remainingMs()),
        includeGenres: false,
        maxLookupEntries: APPLE_LOOKUP_BATCH_SIZE,
        maxSearchFallback: 4,
        signal: bootstrapAbort.signal,
        runInSlot,
        now,
      });
      if (pods.length > 0) {
        allCandidates.push(...pods);
        sourceStats.apple_podcasts_top = (sourceStats.apple_podcasts_top ?? 0) + pods.length;
      }
    });
  }

  if (wantsLang("en")) {
    fastTasks.push(async () => {
      const hnPayload = await fetchJsonWithTimeout<unknown>(
        manifestById.get("hn_algolia")?.url ||
          "https://hn.algolia.com/api/v1/search?tags=story&numericFilters=points>100&hitsPerPage=100",
        Math.min(FETCH_BOOTSTRAP_TIMEOUT_MS, remainingMs()),
        fetchImpl,
        { signal: bootstrapAbort.signal, runInSlot }
      );
      const signals = parseHnAlgoliaStories(hnPayload);
      sourceStats.hn_algolia = signals.length;
      allTrendSignals.push(...signals);
    });
    fastTasks.push(async () => {
      const lobstersHottest = await fetchJsonWithTimeout<unknown>(
        "https://lobste.rs/hottest.json",
        Math.min(FETCH_BOOTSTRAP_TIMEOUT_MS, remainingMs()),
        fetchImpl,
        { signal: bootstrapAbort.signal, runInSlot }
      );
      const signals = parseLobstersStories(lobstersHottest, {
        sourceId: "lobsters",
        badge: "Lobsters",
        defaultLanguage: "en",
      });
      sourceStats.lobsters = signals.length;
      allTrendSignals.push(...signals);
    });
  }

  if (wantsLang("ja")) {
    const hatenaItUrl =
      manifestById.get("hatena_hotentry")?.urls?.[0] || "https://b.hatena.ne.jp/hotentry/it.rss";
    fastTasks.push(async () => {
      const res = await fetchTextWithTimeout(
        hatenaItUrl,
        Math.min(FETCH_BOOTSTRAP_TIMEOUT_MS, remainingMs()),
        fetchImpl,
        { maxBytes: FETCH_FEED_MAX_BODY_BYTES, signal: bootstrapAbort.signal, runInSlot }
      );
      if (res.status === 200 && res.text) {
        const parsed = parseAuthorityFeedSource(res.text, hatenaItUrl, {
          sourceId: "hatena_hotentry",
          badge: "Hatena IT",
          language: "ja",
          defaultCategories: ["ai-tech", "engineering"],
          registerSelfAsFeed: true,
          now,
        });
        if (parsed.selfCandidate) allCandidates.push(parsed.selfCandidate);
        sourceStats.hatena_hotentry = parsed.domainSignals.length;
        allTrendSignals.push(...parsed.domainSignals);
      }
    });
    fastTasks.push(async () => {
      const zennUrl = manifestById.get("zenn_feed")?.url || "https://zenn.dev/feed";
      const res = await fetchTextWithTimeout(
        zennUrl,
        Math.min(FETCH_BOOTSTRAP_TIMEOUT_MS, remainingMs()),
        fetchImpl,
        { maxBytes: FETCH_FEED_MAX_BODY_BYTES, signal: bootstrapAbort.signal, runInSlot }
      );
      if (res.status === 200 && res.text) {
        const parsed = parseAuthorityFeedSource(res.text, zennUrl, {
          sourceId: "zenn_feed",
          badge: "Zenn",
          language: "ja",
          defaultCategories: ["engineering", "ai-tech"],
          registerSelfAsFeed: true,
          now,
        });
        if (parsed.selfCandidate) allCandidates.push(parsed.selfCandidate);
        sourceStats.zenn_feed = parsed.selfCandidate ? 1 : 0;
      }
    });
  }

  if (wantsLang("ko")) {
    const geekUrl = manifestById.get("geeknews_rss")?.url || "https://news.hada.io/rss/news";
    fastTasks.push(async () => {
      const res = await fetchTextWithTimeout(
        geekUrl,
        Math.min(FETCH_BOOTSTRAP_TIMEOUT_MS, remainingMs()),
        fetchImpl,
        { maxBytes: FETCH_FEED_MAX_BODY_BYTES, signal: bootstrapAbort.signal, runInSlot }
      );
      if (res.status === 200 && res.text) {
        const parsed = parseAuthorityFeedSource(res.text, geekUrl, {
          sourceId: "geeknews_rss",
          badge: "GeekNews",
          language: "ko",
          defaultCategories: ["ai-tech", "engineering"],
          registerSelfAsFeed: true,
          now,
        });
        if (parsed.selfCandidate) allCandidates.push(parsed.selfCandidate);
        allTrendSignals.push(...parsed.domainSignals);
        sourceStats.geeknews_rss = (parsed.selfCandidate ? 1 : 0) + parsed.domainSignals.length;
      }
    });
  }

  if (wantsLang("fr")) {
    const jdhUrl =
      manifestById.get("journalduhacker")?.url || "https://www.journalduhacker.net/hottest.json";
    fastTasks.push(async () => {
      const jdhPayload = await fetchJsonWithTimeout<unknown>(
        jdhUrl,
        Math.min(FETCH_BOOTSTRAP_TIMEOUT_MS, remainingMs()),
        fetchImpl,
        { signal: bootstrapAbort.signal, runInSlot }
      );
      const signals = parseLobstersStories(jdhPayload, {
        sourceId: "journalduhacker",
        badge: "Journal du Hacker",
        defaultLanguage: "fr",
      });
      sourceStats.journalduhacker = signals.length;
      allTrendSignals.push(...signals);
    });
    if (langSet) {
      const linuxfrUrl = manifestById.get("linuxfr_atom")?.url || "https://linuxfr.org/news.atom";
      fastTasks.push(async () => {
        const res = await fetchTextWithTimeout(
          linuxfrUrl,
          Math.min(FETCH_BOOTSTRAP_TIMEOUT_MS, remainingMs()),
          fetchImpl,
          { maxBytes: FETCH_FEED_MAX_BODY_BYTES, signal: bootstrapAbort.signal, runInSlot }
        );
        if (res.status === 200 && res.text) {
          const parsed = parseAuthorityFeedSource(res.text, linuxfrUrl, {
            sourceId: "linuxfr_atom",
            badge: "LinuxFr",
            language: "fr",
            defaultCategories: ["engineering", "news"],
            registerSelfAsFeed: true,
            now,
          });
          if (parsed.selfCandidate) allCandidates.push(parsed.selfCandidate);
          allTrendSignals.push(...parsed.domainSignals);
          sourceStats.linuxfr_atom = (parsed.selfCandidate ? 1 : 0) + parsed.domainSignals.length;
        }
      });
    }
  }

  let deadlineTimer: ReturnType<typeof setTimeout> | null = null;
  const deadlinePromise = new Promise<void>((resolve) => {
    deadlineTimer = setTimeout(() => {
      bootstrapAbort.abort();
      resolve();
    }, budgetMs);
  });

  const workPromise = mapWithConcurrency(
    fastTasks,
    DIRECTORY_MAX_OUTBOUND_CONCURRENCY,
    async (task) => {
      if (bootstrapAbort.signal.aborted) return;
      await task();
    }
  ).then(() => undefined);

  try {
    await Promise.race([workPromise, deadlinePromise]);
  } finally {
    if (deadlineTimer) clearTimeout(deadlineTimer);
  }

  const existingByDomain = new Map<string, DirectoryCandidate>();
  for (const cand of allCandidates) {
    if (cand.transport !== "direct_rss") continue;
    const host = normalizeDomain(cand.site_domain);
    if (host && !existingByDomain.has(host)) existingByDomain.set(host, cand);
    if (host && !isMultiTenantPlatformHost(host)) {
      const apex = registrableDomain(host);
      if (
        apex &&
        (host === apex || host === `blog.${apex}` || host === `feeds.${apex}`) &&
        !existingByDomain.has(apex)
      ) {
        existingByDomain.set(apex, cand);
      }
    }
  }

  const resolvedTrendCandidates = await resolveTrendSignalsToCandidates(
    allTrendSignals,
    domainIndex,
    existingByDomain,
    {
      maxDiscoveryProbes: 0,
      fetchImpl,
      timeoutMs: FETCH_BOOTSTRAP_TIMEOUT_MS,
      now,
    }
  );
  allCandidates.push(...resolvedTrendCandidates);

  const emptyProbeState: DirectoryProbeState = {
    schema_version: 1,
    updated_at: nowIso,
    entries: {},
  };
  const { items, writers, droppedDeadCount } = buildRankedDirectoryItems(
    allCandidates,
    emptyProbeState,
    now
  );

  const snapshot: LiveDirectorySnapshot = {
    schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
    generated_at: nowIso,
    realtime_synced_at: nowIso,
    // Mark registries epoch so the very next scheduled Cron tick upgrades this fast bootstrap to a full sync.
    registry_synced_at: "1970-01-01T00:00:00.000Z",
    items,
    writers,
    starter_packs: [],
    route_builders: DIRECTORY_CONFIG.route_builders,
  };

  const domainsObj: Record<string, string> = {};
  let domCount = 0;
  for (const [host, feedUrl] of domainIndex.entries()) {
    if (domCount >= MAX_DOMAIN_INDEX_ENTRIES) break;
    domainsObj[host] = feedUrl;
    domCount += 1;
  }
  const domainIndexSnapshot: LiveDomainIndexSnapshot = {
    schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
    generated_at: nowIso,
    domains: domainsObj,
  };

  // In Staging, NEVER write a partial fast_bootstrap snapshot over `feeds/directory-live/v2.json`
  // so Staging cannot shadow Production's full Zone A read-through snapshot.
  if (bucket && items.length > 0 && !isStaging) {
    const putOpts: R2PutOptions = {
      httpMetadata: { contentType: "application/json; charset=utf-8" },
    };
    const persistAsync = async (): Promise<void> => {
      try {
        const writes: Promise<unknown>[] = [
          bucket.put(DIRECTORY_LIVE_SNAPSHOT_R2_KEY, JSON.stringify(snapshot), putOpts),
        ];
        if (domCount > 0) {
          writes.push(
            bucket.put(DIRECTORY_DOMAIN_INDEX_R2_KEY, JSON.stringify(domainIndexSnapshot), putOpts)
          );
        }
        await Promise.allSettled(writes);
      } catch (err) {
        console.warn(
          JSON.stringify({
            event: "directory_bootstrap_r2_write_failed",
            error: err instanceof Error ? err.message : String(err),
          })
        );
      }
    };

    if (options.ctx && typeof options.ctx.waitUntil === "function") {
      // Yield past any coalesced single-flight followers' response serialization turn before running
      // JSON.stringify + R2 put in the background.
      options.ctx.waitUntil(
        new Promise<void>((resolve) => setTimeout(resolve, 25)).then(persistAsync)
      );
    } else {
      await persistAsync();
    }
  }

  const searchIndexSnapshot: LiveSearchIndexSnapshot = {
    schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
    generated_at: nowIso,
    items: [],
  };

  return {
    snapshot,
    domainIndex: domainIndexSnapshot,
    searchIndex: searchIndexSnapshot,
    sourceStats,
    probedCount: 0,
    droppedDeadCount,
  };
}

/**
 * Runs a full, realtime, or fast-bootstrap live authoritative directory sync, materializing
 * atomic R2 snapshots (`v2.json`, `v2-domain-index.json`, `v2-search-index.json`, `probe-state.json`, `registry-cache.json`).
 * All outbound HTTP fetches share a 5-slot concurrency pool so Cloudflare Workers' 6-connection
 * cap is never saturated and per-request timers only start after acquiring a slot.
 */
export async function syncLiveFeedDirectory(
  env: DirectorySyncEnv | undefined,
  options: SyncLiveDirectoryOptions = {}
): Promise<SyncLiveDirectoryResult> {
  const mode = options.mode ?? "full";
  const now = options.now ?? new Date();
  const runInSlot = createOutboundSlotRunner(DIRECTORY_MAX_OUTBOUND_CONCURRENCY);

  if (mode === "fast_bootstrap") {
    return runFastBootstrapSync(env, options, now, runInSlot);
  }

  const fetchImpl = options.fetchImpl ?? fetch;
  const nowIso = now.toISOString();
  const timeoutMs = FETCH_DEFAULT_TIMEOUT_MS;
  const bucket = env?.CONTENT_BUCKET;

  const [existingRegistryCache, existingProbeState] = await Promise.all([
    readR2Json<DirectoryRegistryCache>(bucket, DIRECTORY_REGISTRY_CACHE_R2_KEY),
    readR2Json<DirectoryProbeState>(bucket, DIRECTORY_PROBE_STATE_R2_KEY),
  ]);

  const probeState: DirectoryProbeState = existingProbeState?.entries
    ? existingProbeState
    : { schema_version: 1, updated_at: nowIso, entries: {} };

  const manifestById = new Map(
    DIRECTORY_CONFIG.authoritative_sources_manifest.map((entry) => [entry.id, entry])
  );

  const appleConfig = manifestById.get("apple_podcasts_top");
  const storefronts =
    options.storefronts && options.storefronts.length > 0
      ? options.storefronts
      : appleConfig?.storefronts ?? ["us", "cn", "tw", "jp", "kr", "fr", "es"];

  const shouldRefreshRegistries = mode === "full" || !existingRegistryCache;

  // Execute domain-index registries, Apple storefronts, authoritative live chart sources, and
  // Discover DB authority concurrently while sharing the 5-slot outbound HTTP limiter.
  // Unranked registries feed ONLY `v2-domain-index.json` + trend metadata lookup (NEVER `items`),
  // and `kagi_smallweb_atom` / `rsshub_container_popular` are strictly excluded from directory `items`.
  let hnPayload: unknown = null;
  let lobstersHottest: unknown = null;
  let lobstersActive: unknown = null;
  const hatenaResults: Array<{
    url: string;
    res: { status: number; text: string | null; etag: string | null; lastModified: string | null };
  }> = [];
  let zennRes = { status: 0, text: null as string | null, etag: null as string | null, lastModified: null as string | null };
  let qiitaRes = { status: 0, text: null as string | null, etag: null as string | null, lastModified: null as string | null };
  let jdhPayload: unknown = null;
  let linuxfrRes = { status: 0, text: null as string | null, etag: null as string | null, lastModified: null as string | null };
  let geeknewsRes = { status: 0, text: null as string | null, etag: null as string | null, lastModified: null as string | null };

  const hatenaUrls = manifestById.get("hatena_hotentry")?.urls ?? [
    "https://b.hatena.ne.jp/hotentry/it.rss",
    "https://b.hatena.ne.jp/hotentry/economics.rss",
    "https://b.hatena.ne.jp/hotentry/knowledge.rss",
  ];

  const liveSourceTasks: Array<() => Promise<void>> = [
    async () => {
      hnPayload = await fetchJsonWithTimeout<unknown>(
        manifestById.get("hn_algolia")?.url ||
          "https://hn.algolia.com/api/v1/search?tags=story&numericFilters=points>100&hitsPerPage=100",
        timeoutMs,
        fetchImpl,
        { runInSlot }
      );
    },
    async () => {
      lobstersHottest = await fetchJsonWithTimeout<unknown>(
        "https://lobste.rs/hottest.json",
        timeoutMs,
        fetchImpl,
        { runInSlot }
      );
    },
    async () => {
      lobstersActive = await fetchJsonWithTimeout<unknown>(
        "https://lobste.rs/active.json",
        timeoutMs,
        fetchImpl,
        { runInSlot }
      );
    },
    ...hatenaUrls.map((u) => async () => {
      const res = await fetchTextWithTimeout(u, timeoutMs, fetchImpl, {
        maxBytes: FETCH_FEED_MAX_BODY_BYTES,
        runInSlot,
      });
      hatenaResults.push({ url: u, res });
    }),
    async () => {
      zennRes = await fetchTextWithTimeout(
        manifestById.get("zenn_feed")?.url || "https://zenn.dev/feed",
        timeoutMs,
        fetchImpl,
        { maxBytes: FETCH_FEED_MAX_BODY_BYTES, runInSlot }
      );
    },
    async () => {
      qiitaRes = await fetchTextWithTimeout(
        manifestById.get("qiita_popular")?.url || "https://qiita.com/popular-items/feed",
        timeoutMs,
        fetchImpl,
        { maxBytes: FETCH_FEED_MAX_BODY_BYTES, runInSlot }
      );
    },
    async () => {
      jdhPayload = await fetchJsonWithTimeout<unknown>(
        manifestById.get("journalduhacker")?.url || "https://www.journalduhacker.net/hottest.json",
        timeoutMs,
        fetchImpl,
        { runInSlot }
      );
    },
    async () => {
      linuxfrRes = await fetchTextWithTimeout(
        manifestById.get("linuxfr_atom")?.url || "https://linuxfr.org/news.atom",
        timeoutMs,
        fetchImpl,
        { maxBytes: FETCH_FEED_MAX_BODY_BYTES, runInSlot }
      );
    },
    async () => {
      geeknewsRes = await fetchTextWithTimeout(
        manifestById.get("geeknews_rss")?.url || "https://news.hada.io/rss/news",
        timeoutMs,
        fetchImpl,
        { maxBytes: FETCH_FEED_MAX_BODY_BYTES, runInSlot }
      );
    },
  ];

  const [registryRes, appleResults, , discoverAuthority] = await Promise.all([
    refreshOpenRegistries(existingRegistryCache, {
      forceRefresh: shouldRefreshRegistries,
      fetchImpl,
      timeoutMs,
      runInSlot,
      now,
    }),
    mapWithConcurrency(storefronts, 2, (sf) =>
      fetchApplePodcastsChartsForStorefront(sf, {
        fetchImpl,
        timeoutMs,
        includeGenres: true,
        runInSlot,
        now,
      })
    ),
    mapWithConcurrency(liveSourceTasks, DIRECTORY_MAX_OUTBOUND_CONCURRENCY, (task) => task()),
    fetchDiscoverDirectoryAuthority(env, fetchImpl, now, {
      timeoutMs: DISCOVER_AUTHORITY_TIMEOUT_MS,
      runInSlot,
    }),
  ]);

  const sourceStats: Record<string, number> = {
    ...registryRes.sourceStats,
    kagi_smallweb_atom: 0,
    rsshub_container_popular: 0,
  };
  // Open-licensed GitHub registries stay strictly inside `domainIndex` (`v2-domain-index.json`),
  // `searchIndex` (`v2-search-index.json`), and `existingByDomain` metadata lookup — NEVER directly
  // pushed into user-visible `allCandidates` (`v2.json` popular charts).
  const allCandidates: DirectoryCandidate[] = [];

  // Build `domainIndex` with strict priority so `kagisearch/smallweb` never truncates higher-value domains:
  // 1. Discover DB authority sources & writers
  // 2. Curated multi-language open registries (ordered first in `registryRes.domainIndex`)
  // 3. `kagisearch/smallweb` filling remaining capacity up to `MAX_DOMAIN_INDEX_ENTRIES`
  const domainIndex = new Map<string, string>();
  for (const s of [...discoverAuthority.sources, ...discoverAuthority.writers]) {
    const host = normalizeDomain(s.site_domain);
    if (
      s.transport === "direct_rss" &&
      host &&
      !isSharedRootDomainIndexHost(host) &&
      !isUserScopedPathUrl(s.feed_url) &&
      !isUserScopedPathUrl(s.site_url) &&
      !domainIndex.has(host)
    ) {
      domainIndex.set(host, s.feed_url);
    }
  }
  for (const [host, feedUrl] of registryRes.domainIndex.entries()) {
    if (!isSharedRootDomainIndexHost(host) && !isUserScopedPathUrl(feedUrl) && !domainIndex.has(host)) {
      domainIndex.set(host, feedUrl);
    }
  }

  // Add Apple Podcasts live charts
  let appleCount = 0;
  for (const r of appleResults) {
    if (r.status === "fulfilled") {
      appleCount += r.value.length;
      allCandidates.push(...r.value);
    }
  }
  sourceStats.apple_podcasts_top = appleCount;

  // Add Discover DB authority sources & writers
  allCandidates.push(...discoverAuthority.sources, ...discoverAuthority.writers);
  sourceStats.discover_authority = discoverAuthority.sources.length + discoverAuthority.writers.length;

  // Build existing-by-domain lookup (authoritative candidates first, then invisible open-registry metadata)
  // purely to resolve feed URLs & clean titles for domains that actually trend on live charts.
  const existingByDomain = new Map<string, DirectoryCandidate>();
  for (const cand of [...allCandidates, ...registryRes.candidates]) {
    if (cand.transport !== "direct_rss") continue;
    const host = normalizeDomain(cand.site_domain);
    if (host && !existingByDomain.has(host)) existingByDomain.set(host, cand);
    if (host && !isMultiTenantPlatformHost(host)) {
      const apex = registrableDomain(host);
      if (apex && (host === apex || host === `blog.${apex}` || host === `feeds.${apex}`) && !existingByDomain.has(apex)) {
        existingByDomain.set(apex, cand);
      }
    }
  }

  const allTrendSignals: DomainTrendSignal[] = [];

  // HN Algolia
  const hnSignals = parseHnAlgoliaStories(hnPayload);
  sourceStats.hn_algolia = hnSignals.length;
  allTrendSignals.push(...hnSignals);

  // Lobsters
  const lobstersSignals = [
    ...parseLobstersStories(lobstersHottest, { sourceId: "lobsters", badge: "Lobsters", defaultLanguage: "en" }),
    ...parseLobstersStories(lobstersActive, { sourceId: "lobsters", badge: "Lobsters", defaultLanguage: "en" }),
  ];
  sourceStats.lobsters = lobstersSignals.length;
  allTrendSignals.push(...lobstersSignals);

  // Journal du Hacker
  const jdhSignals = parseLobstersStories(jdhPayload, {
    sourceId: "journalduhacker",
    badge: "Journal du Hacker",
    defaultLanguage: "fr",
  });
  sourceStats.journalduhacker = jdhSignals.length;
  allTrendSignals.push(...jdhSignals);

  // Hatena Bookmark Hotentry
  let hatenaSignalCount = 0;
  for (const hr of hatenaResults) {
    if (hr.res.status !== 200 || !hr.res.text) continue;
    const feedUrl = hr.url;
    const isIt = feedUrl.includes("/it.rss");
    const isEcon = feedUrl.includes("/economics.rss");
    const badge = isIt ? "Hatena IT" : isEcon ? "Hatena Economics" : "Hatena Knowledge";
    const cats = isIt ? ["ai-tech", "engineering"] : isEcon ? ["finance", "news"] : ["science", "culture"];
    const parsedHatena = parseAuthorityFeedSource(hr.res.text, feedUrl, {
      sourceId: "hatena_hotentry",
      badge,
      language: "ja",
      defaultCategories: cats,
      registerSelfAsFeed: true,
      now,
    });
    if (parsedHatena.selfCandidate) allCandidates.push(parsedHatena.selfCandidate);
    hatenaSignalCount += parsedHatena.domainSignals.length;
    allTrendSignals.push(...parsedHatena.domainSignals);
  }
  sourceStats.hatena_hotentry = hatenaSignalCount;

  // Zenn
  if (zennRes.status === 200 && zennRes.text) {
    const parsedZenn = parseAuthorityFeedSource(zennRes.text, "https://zenn.dev/feed", {
      sourceId: "zenn_feed",
      badge: "Zenn",
      language: "ja",
      defaultCategories: ["engineering", "ai-tech"],
      registerSelfAsFeed: true,
      now,
    });
    if (parsedZenn.selfCandidate) allCandidates.push(parsedZenn.selfCandidate);
    sourceStats.zenn_feed = parsedZenn.selfCandidate ? 1 : 0;
  } else {
    sourceStats.zenn_feed = 0;
  }

  // Qiita
  if (qiitaRes.status === 200 && qiitaRes.text) {
    const parsedQiita = parseAuthorityFeedSource(qiitaRes.text, "https://qiita.com/popular-items/feed", {
      sourceId: "qiita_popular",
      badge: "Qiita",
      language: "ja",
      defaultCategories: ["engineering", "ai-tech"],
      registerSelfAsFeed: true,
      now,
    });
    if (parsedQiita.selfCandidate) allCandidates.push(parsedQiita.selfCandidate);
    sourceStats.qiita_popular = parsedQiita.selfCandidate ? 1 : 0;
  } else {
    sourceStats.qiita_popular = 0;
  }

  // LinuxFr
  if (linuxfrRes.status === 200 && linuxfrRes.text) {
    const parsedLinuxFr = parseAuthorityFeedSource(linuxfrRes.text, "https://linuxfr.org/news.atom", {
      sourceId: "linuxfr_atom",
      badge: "LinuxFr",
      language: "fr",
      defaultCategories: ["engineering", "news"],
      registerSelfAsFeed: true,
      now,
    });
    if (parsedLinuxFr.selfCandidate) allCandidates.push(parsedLinuxFr.selfCandidate);
    allTrendSignals.push(...parsedLinuxFr.domainSignals);
    sourceStats.linuxfr_atom = (parsedLinuxFr.selfCandidate ? 1 : 0) + parsedLinuxFr.domainSignals.length;
  } else {
    sourceStats.linuxfr_atom = 0;
  }

  // GeekNews
  if (geeknewsRes.status === 200 && geeknewsRes.text) {
    const parsedGeek = parseAuthorityFeedSource(geeknewsRes.text, "https://news.hada.io/rss/news", {
      sourceId: "geeknews_rss",
      badge: "GeekNews",
      language: "ko",
      defaultCategories: ["ai-tech", "engineering"],
      registerSelfAsFeed: true,
      now,
    });
    if (parsedGeek.selfCandidate) allCandidates.push(parsedGeek.selfCandidate);
    allTrendSignals.push(...parsedGeek.domainSignals);
    sourceStats.geeknews_rss = (parsedGeek.selfCandidate ? 1 : 0) + parsedGeek.domainSignals.length;
  } else {
    sourceStats.geeknews_rss = 0;
  }

  // Resolve trend signals against domain index (+ bounded `<link rel="alternate">` discovery)
  const resolvedTrendCandidates = await resolveTrendSignalsToCandidates(
    allTrendSignals,
    domainIndex,
    existingByDomain,
    {
      maxDiscoveryProbes: options.maxDomainDiscoveryProbes ?? 8,
      fetchImpl,
      timeoutMs,
      runInSlot,
      now,
    }
  );
  allCandidates.push(...resolvedTrendCandidates);

  // Rolling conditional-GET liveness probe
  const probeOutcome = await runRollingLivenessProbe(allCandidates, probeState, {
    batchSize: options.probeBatchSize ?? 20,
    fetchImpl,
    runInSlot,
    now,
  });

  // Score, deduplicate, drop dead (`consecutive_failures >= 3`), and rank fairly
  const { items, writers, droppedDeadCount } = buildRankedDirectoryItems(
    allCandidates,
    probeOutcome.probeState,
    now
  );

  const snapshot: LiveDirectorySnapshot = {
    schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
    generated_at: nowIso,
    realtime_synced_at: nowIso,
    registry_synced_at: registryRes.cache.updated_at,
    items,
    writers,
    starter_packs: [],
    route_builders: DIRECTORY_CONFIG.route_builders,
  };

  // Build bounded domain index snapshot for fast zero-HTTP `POST /v1/feeds/resolve`
  const domainsObj: Record<string, string> = {};
  let domCount = 0;
  for (const [host, feedUrl] of domainIndex.entries()) {
    if (domCount >= MAX_DOMAIN_INDEX_ENTRIES) break;
    domainsObj[host] = feedUrl;
    domCount += 1;
  }
  const domainIndexSnapshot: LiveDomainIndexSnapshot = {
    schema_version: DIRECTORY_LIVE_SCHEMA_VERSION,
    generated_at: nowIso,
    domains: domainsObj,
  };

  // Build dedicated search-only multi-language open-registry snapshot (`v2-search-index.json`)
  const searchIndexSnapshot = buildSearchIndexSnapshot(registryRes.candidates, nowIso);

  // Persist atomically to R2 only when live items were actually built (never cache an empty outage!)
  if (bucket && items.length > 0) {
    const putOpts: R2PutOptions = {
      httpMetadata: { contentType: "application/json; charset=utf-8" },
    };
    const writes: Promise<unknown>[] = [
      bucket.put(DIRECTORY_LIVE_SNAPSHOT_R2_KEY, JSON.stringify(snapshot), putOpts),
      bucket.put(DIRECTORY_DOMAIN_INDEX_R2_KEY, JSON.stringify(domainIndexSnapshot), putOpts),
      bucket.put(DIRECTORY_SEARCH_INDEX_R2_KEY, JSON.stringify(searchIndexSnapshot), putOpts),
      bucket.put(DIRECTORY_PROBE_STATE_R2_KEY, JSON.stringify(probeOutcome.probeState), putOpts),
    ];
    if (shouldRefreshRegistries) {
      writes.push(
        bucket.put(DIRECTORY_REGISTRY_CACHE_R2_KEY, JSON.stringify(registryRes.cache), putOpts)
      );
    }
    await Promise.allSettled(writes);
  }

  return {
    snapshot,
    domainIndex: domainIndexSnapshot,
    searchIndex: searchIndexSnapshot,
    sourceStats,
    probedCount: probeOutcome.probedCount,
    droppedDeadCount,
  };
}

/**
 * Timestamp-gated Cron hook for the existing quarter-hour scheduled trigger (zero new Crons
 * in `wrangler.jsonc`). Refreshes realtime sources every 6h and open registries + RSSHub every 24h.
 */
export async function maybeRunScheduledDirectorySync(
  env: DirectorySyncEnv | undefined,
  scheduledDate: Date = new Date(),
  options: { fetchImpl?: FetchLike } = {}
): Promise<{ ran: boolean; mode: "full" | "realtime" | null; reason: string; itemCount?: number }> {
  if (!env?.CONTENT_BUCKET) {
    return { ran: false, mode: null, reason: "no_bucket" };
  }

  const nowMs = scheduledDate.getTime();
  const existing = await readLiveDirectorySnapshot(env);
  if (!existing) {
    const res = await syncLiveFeedDirectory(env, {
      mode: "full",
      now: scheduledDate,
      fetchImpl: options.fetchImpl,
    });
    return { ran: true, mode: "full", reason: "cold_start", itemCount: res.snapshot.items.length };
  }

  const registryAgeMs = nowMs - (Date.parse(existing.registry_synced_at || existing.generated_at) || 0);
  if (registryAgeMs >= DIRECTORY_REGISTRY_REFRESH_MS) {
    const res = await syncLiveFeedDirectory(env, {
      mode: "full",
      now: scheduledDate,
      fetchImpl: options.fetchImpl,
    });
    return { ran: true, mode: "full", reason: "registry_24h_due", itemCount: res.snapshot.items.length };
  }

  const realtimeAgeMs = nowMs - (Date.parse(existing.realtime_synced_at || existing.generated_at) || 0);
  if (realtimeAgeMs >= DIRECTORY_REALTIME_REFRESH_MS) {
    const res = await syncLiveFeedDirectory(env, {
      mode: "realtime",
      now: scheduledDate,
      fetchImpl: options.fetchImpl,
    });
    return { ran: true, mode: "realtime", reason: "realtime_6h_due", itemCount: res.snapshot.items.length };
  }

  return { ran: false, mode: null, reason: "fresh" };
}
