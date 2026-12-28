/**
 * ReaderPod Multi-Language Live Feed Directory & Unified Feed Resolver
 * (`GET /v1/feeds/directory`, `POST /v1/feeds/resolve`, `POST /v1/feeds/directory/refresh`)
 *
 * 100% Dynamic Authoritative Architecture (AGENTS.md D6 & D9):
 * - ZERO hardcoded static publication/writer lists and ZERO starter packs (`starter_packs: []` kept for D6 wire compatibility).
 * - Pure structural config (`shared/feed-directory-config.json`): 8 generic multi-user platform
 *   `route_builders`, empty `starter_pack_recipes: []`, and strictly compliant
 *   `official_api` / `MIT` / `CC0-1.0` source manifest.
 * - `GET /v1/feeds/directory` serves live ranked R2 snapshots (`feeds/directory-live/v2.json`),
 *   strictly limited to professional/authoritative chart & verified catalog sources (enforcing
 *   `>= 3` authoritative items per language to expose `"popular"`), performing an on-demand
 *   live bootstrap on cold deploy (persisting via `ctx.waitUntil`) and NEVER falling back to
 *   hardcoded static publication lists or unranked blog dumps.
 * - Strict content-language isolation: `GET /v1/feeds/directory?langs=...` returns ONLY items
 *   and writers matching the requested `langs` (with `starter_packs: []`).
 * - `POST /v1/feeds/resolve` resolves `rsshub://`, URLs/domains (live R2 snapshot + multi-language
 *   `v2-search-index.json` + zero-HTTP `v2-domain-index.json` + protocol routes + Radar rules +
 *   direct HTTP probe), and keywords (live snapshot + `v2-search-index.json` + static Radar rules
 *   + `v2-domain-index.json`).
 */

import { IsolateSingleFlightCoordinator } from "./single-flight";
import {
  isRssHubContainerUnsupportedSocialRoute,
  loadRssHubRadarRules,
  matchRssHubRadarRoute,
  resolveRssHubTransport,
  type RssHubRadarRulesMap,
} from "./author-rsshub";
import { readBoundedBytes } from "./bounded-body";
import {
  APPLE_LOOKUP_BATCH_SIZE,
  DIRECTORY_DOMAIN_INDEX_R2_KEY,
  DIRECTORY_LIVE_SCHEMA_VERSION,
  DIRECTORY_LIVE_SNAPSHOT_R2_KEY,
  DIRECTORY_MAX_OUTBOUND_CONCURRENCY,
  DIRECTORY_PROBE_STATE_R2_KEY,
  DIRECTORY_REALTIME_REFRESH_MS,
  DIRECTORY_REGISTRY_CACHE_R2_KEY,
  DIRECTORY_REGISTRY_REFRESH_MS,
  DIRECTORY_SEARCH_INDEX_R2_KEY,
  DIRECTORY_SYNC_LOCK_R2_KEY,
  DIRECTORY_SYNC_LOCK_TTL_MS,
  DISCOVER_AUTHORITY_TIMEOUT_MS,
  EXCLUDED_DIRECTORY_PROVENANCES,
  FAST_BOOTSTRAP_BUDGET_MS,
  FEED_DIRECTORY_CONTRACT_VERSION,
  LANGUAGE_TO_APPLE_STOREFRONT,
  LIVE_AUTHORITY_POPULAR_PROVENANCES,
  MIN_POPULAR_ITEMS_PER_LANGUAGE,
  PREFERRED_DIRECTORY_CATEGORIES,
  RSSHUB_SYNC_TIMEOUT_MS,
  STARTER_PACK_ACCENT_TOKENS,
  UNRANKED_REGISTRY_PROVENANCES,
  acquireDirectorySyncLock,
  assembleDynamicStarterPacks,
  buildRankedDirectoryItems,
  canonicalFeedKey,
  compareByAuthority,
  fetchApplePodcastsChartsForStorefront,
  filterDirectoryItems,
  getFeedDirectoryConfig,
  hasLivePopularAuthority,
  interleaveDirectoryItemsByLanguage,
  isDirtyDirectoryTitle,
  isStagingDirectoryEnv,
  lookupDomainInIndex,
  mapWithConcurrency,
  matchesSearchQuery,
  normalizeCategorySlug,
  normalizeDomain,
  normalizeLanguageCode,
  parseLanguageFilter,
  readLiveDirectorySnapshot,
  readLiveDomainIndex,
  readLiveSearchIndex,
  releaseDirectorySyncLock,
  sanitizeSafeHttpsIconUrl,
  syncLiveFeedDirectory,
  type DirectorySyncEnv,
  type FeedDirectoryConfig,
  type FeedDirectoryItemDTO,
  type FeedDirectoryLanguageCountDTO,
  type FeedDirectoryResponseDTO,
  type FeedResolveCandidateDTO,
  type FeedResolveQueryKind,
  type FeedResolveResponseDTO,
  type FeedSourceKind,
  type FeedStarterPackDTO,
  type FeedStarterPackDefinitionDTO,
  type FeedTransportKind,
  type FetchLike,
  type FilterDirectoryItemsOptions,
  type LiveDirectorySnapshot,
  type LiveSearchIndexEntry,
  type LiveSearchIndexSnapshot,
  type LocalizedTextMap,
  type PlatformRouteBuilderDTO,
  type StarterPackRecipeConfig,
} from "./directory-sync";
import { discoverAlternateFeedUrlsFromHtml, resolveSafeRequestId } from "./feed-fetch";
import { isSafePublicHttpUrl, parseCanonicalFeed, stripHtmlToPlainText } from "./feed-parser";
import { searchRssHubRadarRules } from "./radar-search";
import {
  READERPOD_FEED_UA,
  isRssHubUrl,
  matchProtocolRssHubRoutes,
  normalizeRssHubRoutePathToUrl,
  parseSafeRssHubUrl,
  resolveRssHubUpstreamOrigin,
} from "./rsshub-route";

export {
  APPLE_LOOKUP_BATCH_SIZE,
  DIRECTORY_DOMAIN_INDEX_R2_KEY,
  DIRECTORY_LIVE_SCHEMA_VERSION,
  DIRECTORY_LIVE_SNAPSHOT_R2_KEY,
  DIRECTORY_MAX_OUTBOUND_CONCURRENCY,
  DIRECTORY_PROBE_STATE_R2_KEY,
  DIRECTORY_REALTIME_REFRESH_MS,
  DIRECTORY_REGISTRY_CACHE_R2_KEY,
  DIRECTORY_REGISTRY_REFRESH_MS,
  DIRECTORY_SEARCH_INDEX_R2_KEY,
  DIRECTORY_SYNC_LOCK_R2_KEY,
  DIRECTORY_SYNC_LOCK_TTL_MS,
  DISCOVER_AUTHORITY_TIMEOUT_MS,
  EXCLUDED_DIRECTORY_PROVENANCES,
  FAST_BOOTSTRAP_BUDGET_MS,
  FEED_DIRECTORY_CONTRACT_VERSION,
  LANGUAGE_TO_APPLE_STOREFRONT,
  LIVE_AUTHORITY_POPULAR_PROVENANCES,
  MIN_POPULAR_ITEMS_PER_LANGUAGE,
  PREFERRED_DIRECTORY_CATEGORIES,
  RSSHUB_SYNC_TIMEOUT_MS,
  STARTER_PACK_ACCENT_TOKENS,
  UNRANKED_REGISTRY_PROVENANCES,
  assembleDynamicStarterPacks,
  compareByAuthority,
  filterDirectoryItems,
  getFeedDirectoryConfig,
  hasLivePopularAuthority,
  interleaveDirectoryItemsByLanguage,
  isDirtyDirectoryTitle,
  mapWithConcurrency,
  normalizeCategorySlug,
  normalizeLanguageCode,
  sanitizeSafeHttpsIconUrl,
  type FeedDirectoryConfig,
  type FeedDirectoryItemDTO,
  type FeedDirectoryLanguageCountDTO,
  type FeedDirectoryResponseDTO,
  type FeedResolveCandidateDTO,
  type FeedResolveQueryKind,
  type FeedResolveResponseDTO,
  type FeedSourceKind,
  type FeedStarterPackDTO,
  type FeedStarterPackDefinitionDTO,
  type FeedTransportKind,
  type FetchLike,
  type FilterDirectoryItemsOptions,
  type LiveDirectorySnapshot,
  type LiveSearchIndexEntry,
  type LiveSearchIndexSnapshot,
  type LocalizedTextMap,
  type PlatformRouteBuilderDTO,
  type StarterPackRecipeConfig,
};

export const DIRECTORY_ISOLATE_CACHE_TTL_MS = 90_000;

export type FeedDirectoryEnv = DirectorySyncEnv;

export interface HandleFeedDirectoryGetOptions {
  fetchImpl?: FetchLike;
  ctx?: Pick<ExecutionContext, "waitUntil">;
  now?: Date;
  bootstrapBudgetMs?: number;
}

export interface HandleFeedResolvePostOptions {
  fetchImpl?: FetchLike;
  now?: Date;
}

export interface HandleFeedDirectoryRefreshOptions {
  fetchImpl?: FetchLike;
  now?: Date;
}

export interface HydrateStarterPacksOptions {
  langs?: string[] | null;
  query?: string | null;
}

const DEFAULT_DIRECTORY_LIMIT = 60;
const MAX_DIRECTORY_LIMIT = 200;
const RESOLVE_FETCH_TIMEOUT_MS = 8_000;
const RESOLVE_MAX_HTML_BYTES = 1024 * 1024;
const MAX_KEYWORD_CANDIDATES = 30;
const MAX_RADAR_KEYWORD_CANDIDATES = 10;

interface IsolateDirectoryCacheState {
  snapshot?: { value: LiveDirectorySnapshot; cachedAtMs: number };
  domainIndex?: { value: Map<string, string>; cachedAtMs: number };
  searchIndex?: { value: LiveSearchIndexEntry[]; cachedAtMs: number };
  swrInFlightUntilMs: number;
}

const DIRECTORY_SWR_FLIGHT_LEASE_MS = 120_000;
const isolateCacheByBucket = new WeakMap<R2Bucket, Map<string, IsolateDirectoryCacheState>>();
const bucketCacheIds = new WeakMap<R2Bucket, number>();
let nextBucketCacheId = 1;
const bootstrapDirectoryFlight = new IsolateSingleFlightCoordinator<LiveDirectorySnapshot>(60_000);

function resolveEnvironmentCacheName(env: FeedDirectoryEnv | undefined): string {
  return (env?.READERPOD_ENVIRONMENT || "production").trim().toLowerCase() || "production";
}

function resolveCacheIdentityBucket(env: FeedDirectoryEnv | undefined): R2Bucket | null {
  if (!env) return null;
  // In Staging, `CONTENT_BUCKET` is wrapped in a per-request overlay object while
  // `PROD_PUBLIC_CONTENT_BUCKET` is the stable R2 binding identity across requests.
  if (isStagingDirectoryEnv(env) && env.PROD_PUBLIC_CONTENT_BUCKET) {
    return env.PROD_PUBLIC_CONTENT_BUCKET;
  }
  return env.CONTENT_BUCKET ?? null;
}

function getIsolateCacheState(env: FeedDirectoryEnv | undefined): IsolateDirectoryCacheState | null {
  const bucket = resolveCacheIdentityBucket(env);
  if (!bucket) return null;
  const envName = resolveEnvironmentCacheName(env);
  let byEnv = isolateCacheByBucket.get(bucket);
  if (!byEnv) {
    byEnv = new Map<string, IsolateDirectoryCacheState>();
    isolateCacheByBucket.set(bucket, byEnv);
  }
  let state = byEnv.get(envName);
  if (!state) {
    state = { swrInFlightUntilMs: 0 };
    byEnv.set(envName, state);
  }
  return state;
}

function getSingleFlightBucketKey(env: FeedDirectoryEnv | undefined): string {
  const envName = resolveEnvironmentCacheName(env);
  const bucket = resolveCacheIdentityBucket(env);
  if (!bucket) return `${envName}:no-bucket`;
  let id = bucketCacheIds.get(bucket);
  if (!id) {
    id = nextBucketCacheId;
    nextBucketCacheId += 1;
    bucketCacheIds.set(bucket, id);
  }
  return `${envName}:bucket-${id}`;
}

export function clearFeedDirectoryMemoryCache(env?: FeedDirectoryEnv): void {
  if (!env) return;
  const bucket = resolveCacheIdentityBucket(env);
  if (!bucket) return;
  const byEnv = isolateCacheByBucket.get(bucket);
  if (byEnv) {
    byEnv.delete(resolveEnvironmentCacheName(env));
  }
}

function isCacheFresh(cachedAtMs: number, nowMs: number): boolean {
  return nowMs >= cachedAtMs && nowMs - cachedAtMs < DIRECTORY_ISOLATE_CACHE_TTL_MS;
}

function writeSnapshotToIsolateCache(
  env: FeedDirectoryEnv | undefined,
  snapshot: LiveDirectorySnapshot,
  nowMs: number
): void {
  const state = getIsolateCacheState(env);
  if (!state) return;
  state.snapshot = { value: snapshot, cachedAtMs: nowMs };
}

function writeDomainIndexToIsolateCache(
  env: FeedDirectoryEnv | undefined,
  domainIndex: Map<string, string>,
  nowMs: number
): void {
  if (domainIndex.size === 0) return;
  const state = getIsolateCacheState(env);
  if (!state) return;
  state.domainIndex = { value: domainIndex, cachedAtMs: nowMs };
}

function writeSearchIndexToIsolateCache(
  env: FeedDirectoryEnv | undefined,
  items: LiveSearchIndexEntry[],
  nowMs: number
): void {
  if (items.length === 0) return;
  const state = getIsolateCacheState(env);
  if (!state) return;
  state.searchIndex = { value: items, cachedAtMs: nowMs };
}

async function readCachedLiveDirectorySnapshot(
  env: FeedDirectoryEnv | undefined,
  nowMs: number
): Promise<LiveDirectorySnapshot | null> {
  const state = getIsolateCacheState(env);
  if (state?.snapshot && isCacheFresh(state.snapshot.cachedAtMs, nowMs)) {
    return state.snapshot.value;
  }
  const fresh = await readLiveDirectorySnapshot(env);
  if (fresh && state) {
    state.snapshot = { value: fresh, cachedAtMs: nowMs };
  }
  return fresh;
}

async function readCachedLiveDomainIndex(
  env: FeedDirectoryEnv | undefined,
  nowMs: number
): Promise<Map<string, string>> {
  const state = getIsolateCacheState(env);
  if (state?.domainIndex && isCacheFresh(state.domainIndex.cachedAtMs, nowMs)) {
    return state.domainIndex.value;
  }
  const fresh = await readLiveDomainIndex(env);
  if (fresh.size > 0 && state) {
    state.domainIndex = { value: fresh, cachedAtMs: nowMs };
  }
  return fresh;
}

async function readCachedLiveSearchIndex(
  env: FeedDirectoryEnv | undefined,
  nowMs: number
): Promise<LiveSearchIndexEntry[]> {
  const state = getIsolateCacheState(env);
  if (state?.searchIndex && isCacheFresh(state.searchIndex.cachedAtMs, nowMs)) {
    return state.searchIndex.value;
  }
  const fresh = await readLiveSearchIndex(env);
  if (fresh.length > 0 && state) {
    state.searchIndex = { value: fresh, cachedAtMs: nowMs };
  }
  return fresh;
}

export function isRssHubEnabled(env?: FeedDirectoryEnv): boolean {
  return resolveRssHubTransport(env).kind !== "none";
}

export function resolveStorefrontsForLanguages(
  langs: string[] | null,
  category: string | null
): string[] {
  if (langs && langs.length > 0) {
    const out: string[] = [];
    const seen = new Set<string>();
    for (const rawLang of langs) {
      const normalized = normalizeLanguageCode(rawLang);
      const storefront = LANGUAGE_TO_APPLE_STOREFRONT[normalized];
      if (storefront && !seen.has(storefront)) {
        seen.add(storefront);
        out.push(storefront);
      }
    }
    return out;
  }
  if (category === "podcasts") {
    return Object.values(LANGUAGE_TO_APPLE_STOREFRONT);
  }
  return ["us", "cn", "tw", "jp", "kr", "fr", "es"];
}

function computeAvailableLanguages(items: FeedDirectoryItemDTO[]): FeedDirectoryLanguageCountDTO[] {
  const counts = new Map<string, number>();
  for (const item of items) {
    counts.set(item.language, (counts.get(item.language) || 0) + 1);
  }
  return Array.from(counts.entries())
    .sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]))
    .map(([code, count]) => ({ code, count }));
}

function computeAvailableCategories(items: FeedDirectoryItemDTO[]): string[] {
  const present = new Set<string>();
  for (const item of items) {
    for (const cat of item.categories) {
      const normalized = normalizeCategorySlug(cat);
      if (normalized) present.add(normalized);
    }
    if (item.source_kind === "podcast") {
      present.add("podcasts");
    }
    if (item.source_kind === "writer") {
      present.add("writers");
    }
  }
  const ordered = PREFERRED_DIRECTORY_CATEGORIES.filter((cat) => present.has(cat));
  for (const cat of present) {
    if (!ordered.includes(cat)) ordered.push(cat);
  }
  return ordered;
}

function filterRouteBuilders(
  builders: readonly PlatformRouteBuilderDTO[],
  langs: string[] | null,
  queryLower: string
): PlatformRouteBuilderDTO[] {
  const langSet = langs ? new Set(langs.map((l) => l.toLowerCase())) : null;
  return builders.filter((builder) => {
    if (langSet && builder.languages.length > 0) {
      const hasLang = builder.languages.some((l) => langSet.has(l.toLowerCase()));
      if (!hasLang) return false;
    }
    if (queryLower) {
      return (
        builder.platform.toLowerCase().includes(queryLower) ||
        builder.site_domain.toLowerCase().includes(queryLower) ||
        builder.route_template.toLowerCase().includes(queryLower) ||
        builder.hint.toLowerCase().includes(queryLower) ||
        builder.id.toLowerCase().includes(queryLower)
      );
    }
    return true;
  });
}

/**
 * Fetches live Apple Podcasts charts across the requested storefronts with fair dynamic ranking
 * (zero artificial rank-offset penalties).
 */
export async function fetchAppleTopPodcasts(
  _env?: FeedDirectoryEnv,
  storefronts: string[] = ["us"],
  fetchImpl: FetchLike = fetch
): Promise<FeedDirectoryItemDTO[]> {
  const uniqueStorefronts: string[] = [];
  const seen = new Set<string>();
  for (const sf of storefronts) {
    const clean = sf.trim().toLowerCase();
    if (/^[a-z]{2}$/.test(clean) && !seen.has(clean)) {
      seen.add(clean);
      uniqueStorefronts.push(clean);
    }
  }
  if (uniqueStorefronts.length === 0) return [];

  const settled = await mapWithConcurrency(uniqueStorefronts, 2, (sf) =>
    fetchApplePodcastsChartsForStorefront(sf, { fetchImpl, includeGenres: true })
  );
  const candidates = settled.flatMap((r) => (r.status === "fulfilled" ? r.value : []));
  const { items } = buildRankedDirectoryItems(candidates, {
    schema_version: 1,
    updated_at: new Date().toISOString(),
    entries: {},
  });
  return items;
}

/**
 * RSSHub container namespaces have no popularity metric (alphabetical dumps only) and are
 * strictly excluded from user-visible directory rankings (`items` & `"popular"`).
 * Retained as a D6 backward-compatible export returning `[]`.
 */
export async function fetchRssHubPopularRoutes(
  _env?: FeedDirectoryEnv,
  _fetchImpl: FetchLike = fetch
): Promise<FeedDirectoryItemDTO[]> {
  return [];
}

/**
 * Hydrates explicit Starter Pack definitions against an item catalog (retained for backward
 * compatibility with existing callers; live serving uses `assembleDynamicStarterPacks`).
 */
export function hydrateStarterPacks(
  packs: readonly FeedStarterPackDefinitionDTO[],
  items: readonly FeedDirectoryItemDTO[],
  options: HydrateStarterPacksOptions = {}
): FeedStarterPackDTO[] {
  const itemsById = new Map<string, FeedDirectoryItemDTO>();
  for (const item of items) {
    if (!itemsById.has(item.id)) itemsById.set(item.id, item);
  }
  const normalizedLangs = options.langs ? parseLanguageFilter(options.langs) : null;
  const langSet = normalizedLangs ? new Set(normalizedLangs.map((c) => c.toLowerCase())) : null;
  const queryLower = (options.query || "").trim().toLowerCase();

  const out: FeedStarterPackDTO[] = [];
  for (const def of packs) {
    const seenItemIds = new Set<string>();
    const hydratedItems: FeedDirectoryItemDTO[] = [];
    for (const itemId of def.item_ids) {
      if (seenItemIds.has(itemId)) continue;
      const found = itemsById.get(itemId);
      if (!found) continue;
      if (langSet && !langSet.has(normalizeLanguageCode(found.language).toLowerCase())) {
        continue;
      }
      seenItemIds.add(itemId);
      hydratedItems.push(found);
    }
    if (hydratedItems.length === 0) continue;

    if (queryLower) {
      const matchesPack =
        def.id.toLowerCase().includes(queryLower) ||
        def.slug.toLowerCase().includes(queryLower) ||
        Object.values(def.title).some((v) => v.toLowerCase().includes(queryLower)) ||
        Object.values(def.subtitle).some((v) => v.toLowerCase().includes(queryLower)) ||
        hydratedItems.some((item) => matchesSearchQuery(item, queryLower));
      if (!matchesPack) continue;
    }

    out.push({
      id: def.id,
      slug: def.slug,
      title: def.title,
      subtitle: def.subtitle,
      icon: def.icon,
      accent_token: def.accent_token,
      languages: Array.from(new Set(hydratedItems.map((i) => i.language))),
      item_ids: hydratedItems.map((i) => i.id),
      items: hydratedItems,
    });
  }
  return out;
}

function itemHasServingAuthority(item: FeedDirectoryItemDTO): boolean {
  if (Array.isArray(item.provenance_sources) && item.provenance_sources.length > 0) {
    return hasLivePopularAuthority(item.provenance_sources);
  }
  if (item.origin_source) {
    return hasLivePopularAuthority([item.origin_source]);
  }
  return false;
}

/**
 * Defense-in-depth sanitization applied on `GET /v1/feeds/directory` snapshot reads so stale R2
 * snapshots immediately honor:
 * 1. Strict professional/authoritative provenance allowlist (drops unranked registries, Kagi Small Web, RSSHub dumps)
 * 2. Strict title hygiene (drops raw URLs and `"Unknown author (...)"`)
 * 3. Strictly `https://`-validated `icon_url`
 * 4. Minimum `>= 3` authoritative items per language to expose `"popular"`
 */
function sanitizeServingDirectoryItems(
  rawItems: readonly FeedDirectoryItemDTO[]
): FeedDirectoryItemDTO[] {
  const clean: FeedDirectoryItemDTO[] = [];
  const popularCountByLang = new Map<string, number>();

  for (const item of rawItems) {
    if (!item || isDirtyDirectoryTitle(item.title)) continue;
    if (!itemHasServingAuthority(item)) continue;
    const safeIconUrl = sanitizeSafeHttpsIconUrl(item.icon_url);
    const normalizedLang = normalizeLanguageCode(item.language).toLowerCase() || "en";
    if (item.categories.some((c) => normalizeCategorySlug(c) === "popular")) {
      popularCountByLang.set(normalizedLang, (popularCountByLang.get(normalizedLang) ?? 0) + 1);
    }
    clean.push({
      ...item,
      icon_url: safeIconUrl,
    });
  }

  return clean.map((item) => {
    const normalizedLang = normalizeLanguageCode(item.language).toLowerCase() || "en";
    const popularCount = popularCountByLang.get(normalizedLang) ?? 0;
    if (popularCount >= MIN_POPULAR_ITEMS_PER_LANGUAGE) {
      return item;
    }
    if (!item.categories.some((c) => normalizeCategorySlug(c) === "popular")) {
      return item;
    }
    return {
      ...item,
      categories: item.categories.filter((c) => normalizeCategorySlug(c) !== "popular"),
    };
  });
}

function collectLiveWritersPool(
  snapshot: LiveDirectorySnapshot,
  sanitizedItems: readonly FeedDirectoryItemDTO[]
): FeedDirectoryItemDTO[] {
  const merged: FeedDirectoryItemDTO[] = [];
  const seenFeedKeys = new Set<string>();
  const seenIds = new Set<string>();

  const add = (item: FeedDirectoryItemDTO) => {
    const feedKey = canonicalFeedKey(item.feed_url);
    if (!feedKey || seenFeedKeys.has(feedKey) || seenIds.has(item.id)) return;
    seenFeedKeys.add(feedKey);
    seenIds.add(item.id);
    merged.push(item);
  };

  for (const writer of sanitizeServingDirectoryItems(snapshot.writers ?? [])) {
    add(writer);
  }
  for (const item of sanitizedItems) {
    if (item.source_kind === "writer") {
      add(item);
    }
  }
  return merged;
}

function scheduleBackgroundSwrRefresh(
  env: FeedDirectoryEnv,
  snapshot: LiveDirectorySnapshot,
  options: {
    ctx: Pick<ExecutionContext, "waitUntil">;
    fetchImpl: FetchLike;
    now: Date;
    useExplicitNow: boolean;
  }
): void {
  const bucket = env.CONTENT_BUCKET;
  if (!bucket || isStagingDirectoryEnv(env)) return;
  const cacheState = getIsolateCacheState(env);
  if (cacheState && cacheState.swrInFlightUntilMs > Date.now()) return;

  const nowMs = options.now.getTime();
  const registrySyncedAtMs =
    Date.parse(snapshot.registry_synced_at || snapshot.generated_at) || 0;
  const refreshMode: "full" | "realtime" =
    nowMs - registrySyncedAtMs >= DIRECTORY_REGISTRY_REFRESH_MS ? "full" : "realtime";

  const swrTask = (async (): Promise<void> => {
    const lock = await acquireDirectorySyncLock(bucket, nowMs, refreshMode);
    if (!lock.acquired) return;
    try {
      const result = await syncLiveFeedDirectory(env, {
        mode: refreshMode,
        fetchImpl: options.fetchImpl,
        now: options.now,
      });
      if (result.snapshot.items.length > 0) {
        const refreshedMs = options.useExplicitNow ? options.now.getTime() : Date.now();
        writeSnapshotToIsolateCache(env, result.snapshot, refreshedMs);
        writeDomainIndexToIsolateCache(
          env,
          new Map(Object.entries(result.domainIndex.domains)),
          refreshedMs
        );
        writeSearchIndexToIsolateCache(env, result.searchIndex.items, refreshedMs);
      }
    } catch (err) {
      console.warn(
        JSON.stringify({
          event: "directory_swr_refresh_failed",
          mode: refreshMode,
          error: err instanceof Error ? err.message : String(err),
        })
      );
    } finally {
      await releaseDirectorySyncLock(bucket, lock.holderId);
      if (cacheState) {
        cacheState.swrInFlightUntilMs = 0;
      }
    }
  })();

  if (cacheState) {
    cacheState.swrInFlightUntilMs = Date.now() + DIRECTORY_SWR_FLIGHT_LEASE_MS;
  }
  options.ctx.waitUntil(swrTask);
}

/**
 * `GET /v1/feeds/directory?langs=...&category=...&q=...&limit=...`
 *
 * Serves parsed live R2 snapshots (`feeds/directory-live/v2.json`) through a 90s L1 isolate
 * memory cache for <10ms hot reads. When a snapshot is stale (`age >= 6h`), returns it
 * immediately and triggers a single-flight, R2-lease-guarded (`sync-lock.json`, 5m TTL)
 * background refresh via `ctx.waitUntil`. On cold deploy (missing R2 key), runs an ultra-fast
 * single-flight `fast_bootstrap` (<2.2s hard budget, zero GitHub registries / zero Django
 * wakeups) and defers serialization + R2 persistence inside `ctx.waitUntil`.
 */
export async function handleFeedDirectoryGet(
  request: Request,
  env?: FeedDirectoryEnv,
  options?: HandleFeedDirectoryGetOptions
): Promise<Response> {
  const requestId = resolveSafeRequestId(request);
  const url = new URL(request.url);
  const langs = parseLanguageFilter(url.searchParams.get("langs"));
  const category = normalizeCategorySlug(url.searchParams.get("category"));
  const queryLower = (url.searchParams.get("q") || "").trim().toLowerCase();
  const limitRaw = Number.parseInt(url.searchParams.get("limit") || "", 10);
  const limit = Number.isFinite(limitRaw)
    ? Math.max(1, Math.min(MAX_DIRECTORY_LIMIT, limitRaw))
    : DEFAULT_DIRECTORY_LIMIT;

  const config = getFeedDirectoryConfig();
  const rsshubEnabled = isRssHubEnabled(env);
  const effectiveFetch = options?.fetchImpl ?? fetch;
  const now = options?.now ?? new Date();
  const nowMs = now.getTime();

  let snapshot = await readCachedLiveDirectorySnapshot(env, nowMs);
  if (snapshot) {
    const syncedAtMs = Date.parse(snapshot.realtime_synced_at || snapshot.generated_at) || 0;
    const isStale = nowMs - syncedAtMs >= DIRECTORY_REALTIME_REFRESH_MS;
    if (
      isStale &&
      env?.CONTENT_BUCKET &&
      !isStagingDirectoryEnv(env) &&
      options?.ctx &&
      typeof options.ctx.waitUntil === "function"
    ) {
      scheduleBackgroundSwrRefresh(env, snapshot, {
        ctx: options.ctx,
        fetchImpl: effectiveFetch,
        now,
        useExplicitNow: Boolean(options.now),
      });
    }
  } else {
    const langKey = langs ? [...langs].sort().join(",") : "all";
    const flightKey = `${getSingleFlightBucketKey(env)}|${langKey}`;
    snapshot = await bootstrapDirectoryFlight.run(
      flightKey,
      async (): Promise<LiveDirectorySnapshot> => {
        const bootstrap = await syncLiveFeedDirectory(env, {
          mode: "fast_bootstrap",
          langs,
          bootstrapBudgetMs: options?.bootstrapBudgetMs,
          fetchImpl: effectiveFetch,
          ctx: options?.ctx,
          now,
        });
        if (bootstrap.snapshot.items.length > 0 && !isStagingDirectoryEnv(env)) {
          writeSnapshotToIsolateCache(env, bootstrap.snapshot, nowMs);
        }
        return bootstrap.snapshot;
      },
      { ctx: options?.ctx, callerSignal: request.signal }
    );
  }

  const allSnapshotItems = sanitizeServingDirectoryItems(snapshot.items ?? []);
  const filteredItems = filterDirectoryItems(allSnapshotItems, {
    langs,
    category,
    query: queryLower,
    limit,
  });

  const writersPool = collectLiveWritersPool(snapshot, allSnapshotItems);
  const filteredWriters = filterDirectoryItems(writersPool, {
    langs,
    query: queryLower,
    limit,
  });

  const langScopedForCategories = langs
    ? filterDirectoryItems(allSnapshotItems, { langs })
    : allSnapshotItems;
  const builders = filterRouteBuilders(
    snapshot.route_builders && snapshot.route_builders.length > 0
      ? snapshot.route_builders
      : config.route_builders,
    langs,
    queryLower
  );

  // Strip internal ingestion/chart provenance badges from public responses while preserving
  // D6 wire compatibility (`source_badge: null`) and user-facing metrics (`recent_posts_7d`).
  const publicItems = filteredItems.map((item) => ({
    ...item,
    source_badge: null,
  }));
  const publicWriters = filteredWriters.map((writer) => ({
    ...writer,
    source_badge: null,
  }));

  const payload: FeedDirectoryResponseDTO = {
    contract_version: FEED_DIRECTORY_CONTRACT_VERSION,
    capabilities: {
      rsshub_enabled: rsshubEnabled,
    },
    available_languages: computeAvailableLanguages(allSnapshotItems),
    available_categories: computeAvailableCategories(langScopedForCategories),
    items: publicItems,
    writers: publicWriters,
    route_builders: builders,
    starter_packs: [],
    generated_at: snapshot.generated_at,
  };

  return Response.json(payload, {
    status: 200,
    headers: {
      "Cache-Control": "public, max-age=300",
      "X-Request-Id": requestId,
    },
  });
}

/**
 * `POST /v1/feeds/directory/refresh` (operator/bootstrap endpoint, guarded by `worker_secret_auth` in `index.ts`).
 */
export async function handleFeedDirectoryRefreshPost(
  request: Request,
  env?: FeedDirectoryEnv,
  options?: HandleFeedDirectoryRefreshOptions
): Promise<Response> {
  const requestId = resolveSafeRequestId(request);
  let mode: "full" | "realtime" | "fast_bootstrap" = "full";
  let probeBatchSize: number | undefined;

  try {
    const text = await request.text();
    if (text.trim()) {
      const body = JSON.parse(text) as Record<string, unknown>;
      if (body.mode === "full" || body.mode === "realtime" || body.mode === "fast_bootstrap") {
        mode = body.mode;
      }
      if (typeof body.probe_batch_size === "number" && Number.isFinite(body.probe_batch_size)) {
        probeBatchSize = Math.max(0, Math.min(100, Math.floor(body.probe_batch_size)));
      }
    }
  } catch {
    return Response.json(
      { code: "invalid_request", message: "Request body must be valid JSON.", request_id: requestId },
      { status: 400, headers: { "Cache-Control": "no-store", "X-Request-Id": requestId } }
    );
  }

  const result = await syncLiveFeedDirectory(env, {
    mode,
    probeBatchSize,
    fetchImpl: options?.fetchImpl,
    now: options?.now,
  });

  if (result.snapshot.items.length > 0 && !(mode === "fast_bootstrap" && isStagingDirectoryEnv(env))) {
    const refreshedMs = (options?.now ?? new Date()).getTime();
    writeSnapshotToIsolateCache(env, result.snapshot, refreshedMs);
    writeDomainIndexToIsolateCache(
      env,
      new Map(Object.entries(result.domainIndex.domains)),
      refreshedMs
    );
    writeSearchIndexToIsolateCache(env, result.searchIndex.items, refreshedMs);
  }

  return Response.json(
    {
      ok: true,
      mode,
      generated_at: result.snapshot.generated_at,
      item_count: result.snapshot.items.length,
      writer_count: result.snapshot.writers.length,
      starter_pack_count: result.snapshot.starter_packs.length,
      domain_index_count: Object.keys(result.domainIndex.domains).length,
      search_index_count: result.searchIndex.items.length,
      probed_count: result.probedCount,
      dropped_dead_count: result.droppedDeadCount,
      languages: computeAvailableLanguages(result.snapshot.items),
      source_stats: result.sourceStats,
      request_id: requestId,
    },
    {
      status: 200,
      headers: {
        "Cache-Control": "private, no-store",
        "X-Request-Id": requestId,
      },
    }
  );
}

function classifyResolveInput(rawInput: string): {
  queryKind: FeedResolveQueryKind;
  normalizedUrl: string | null;
} {
  const trimmed = rawInput.trim();
  if (isRssHubUrl(trimmed)) {
    return { queryKind: "rsshub", normalizedUrl: trimmed };
  }
  if (/^https?:\/\//i.test(trimmed)) {
    return { queryKind: "url", normalizedUrl: trimmed };
  }
  if (!/\s/.test(trimmed) && /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9-]+)+(?:\/.*)?$/i.test(trimmed)) {
    return { queryKind: "url", normalizedUrl: `https://${trimmed}` };
  }
  return { queryKind: "keyword", normalizedUrl: null };
}

function extractHtmlTitle(html: string): string | null {
  const match = /<title\b[^>]*>([\s\S]*?)<\/title>/i.exec(html.slice(0, 65_536));
  if (!match?.[1]) return null;
  const cleaned = stripHtmlToPlainText(match[1]);
  return cleaned ? cleaned.slice(0, 140) : null;
}

function matchAllRadarRoutesForUrl(
  rules: RssHubRadarRulesMap,
  targetUrl: string
): Array<{ title: string; routePath: string; canonicalUrl: string }> {
  const out: Array<{ title: string; routePath: string; canonicalUrl: string }> = [];
  const seen = new Set<string>();

  const primary = matchRssHubRadarRoute(rules, targetUrl);
  if (primary) {
    const canonical = normalizeRssHubRoutePathToUrl(primary);
    if (canonical && !seen.has(canonical.toLowerCase())) {
      seen.add(canonical.toLowerCase());
      out.push({ title: primary, routePath: primary, canonicalUrl: canonical });
    }
  }

  let parsed: URL;
  try {
    parsed = new URL(targetUrl);
  } catch {
    return out;
  }
  const host = parsed.hostname.toLowerCase();
  const hostParts = host.split(".");
  if (hostParts.length < 2) return out;
  const apex2 = hostParts.slice(-2).join(".");
  const sub2 = hostParts.length > 2 ? hostParts.slice(0, -2).join(".") : ".";
  const domainEntry = rules[apex2];
  if (!domainEntry || typeof domainEntry !== "object") return out;

  const siteLabel =
    typeof domainEntry._name === "string" && domainEntry._name.trim()
      ? domainEntry._name.trim()
      : apex2;
  const ruleLists = [
    ...(Array.isArray(domainEntry[sub2]) ? [domainEntry[sub2]] : []),
    ...(sub2 !== "." && Array.isArray(domainEntry["."]) ? [domainEntry["."]] : []),
  ];

  for (const list of ruleLists) {
    for (const rule of list) {
      if (!rule || typeof rule.target !== "string" || !Array.isArray(rule.source)) continue;
      const singleMatched = matchRssHubRadarRoute(
        { [apex2]: { _name: siteLabel, [sub2]: [rule], ".": [rule] } },
        targetUrl
      );
      if (!singleMatched) continue;
      const canonical = normalizeRssHubRoutePathToUrl(singleMatched);
      if (!canonical || seen.has(canonical.toLowerCase())) continue;
      seen.add(canonical.toLowerCase());
      const title =
        typeof rule.title === "string" && rule.title.trim()
          ? `${siteLabel} · ${rule.title.trim()}`
          : `${siteLabel} (${singleMatched})`;
      out.push({ title, routePath: singleMatched, canonicalUrl: canonical });
    }
  }
  return out;
}

function directoryItemToCandidate(
  item: FeedDirectoryItemDTO,
  discoveredVia: string
): FeedResolveCandidateDTO {
  return {
    id: item.id,
    title: item.title,
    subtitle: item.subtitle,
    feed_url: item.feed_url,
    fallback_feed_url: item.fallback_feed_url,
    site_url: item.site_url,
    site_domain: item.site_domain,
    language: item.language,
    categories: item.categories,
    source_kind: item.source_kind,
    transport: item.transport,
    icon_url: sanitizeSafeHttpsIconUrl(item.icon_url),
    discovered_via: discoveredVia,
  };
}

function searchIndexEntryToCandidate(
  entry: LiveSearchIndexEntry,
  discoveredVia: string
): FeedResolveCandidateDTO {
  const normalizedDomain = normalizeDomain(entry.site_domain);
  const safeSiteUrl =
    entry.site_url && isSafePublicHttpUrl(entry.site_url)
      ? entry.site_url
      : normalizedDomain
        ? `https://${normalizedDomain}`
        : "";
  const subtitle =
    typeof entry.subtitle === "string" && entry.subtitle.trim()
      ? entry.subtitle.trim()
      : entry.feed_url;
  return {
    id: entry.id,
    title: entry.title,
    subtitle,
    feed_url: entry.feed_url,
    fallback_feed_url: null,
    site_url: safeSiteUrl,
    site_domain: normalizedDomain || entry.site_domain,
    language: entry.language ?? null,
    categories: Array.isArray(entry.categories) ? entry.categories : [],
    source_kind: entry.source_kind ?? "feed",
    transport: entry.transport ?? "direct_rss",
    discovered_via: discoveredVia,
  };
}

function scoreSearchIndexToken(
  token: string,
  titleLower: string,
  subtitleLower: string,
  domainLower: string,
  domainStem: string,
  feedUrlLower: string
): number {
  if (titleLower === token) return 4_500;
  if (domainLower === token || domainStem === token) return 4_200;
  if (titleLower.startsWith(token)) return 3_400;
  if (domainLower.startsWith(token) || domainStem.startsWith(token)) return 3_200;
  if (titleLower.includes(token)) return 2_400;
  if (domainLower.includes(token)) return 2_100;
  if (subtitleLower.includes(token)) return 1_400;
  if (feedUrlLower.includes(token)) return 1_000;
  return 0;
}

function searchLiveSearchIndex(
  entries: readonly LiveSearchIndexEntry[],
  rawInput: string,
  langs: string[] | null,
  limit: number
): LiveSearchIndexEntry[] {
  const normalizedQuery = rawInput.trim().toLowerCase().replace(/\s+/g, " ");
  if (!normalizedQuery || limit <= 0) return [];
  const tokens = normalizedQuery.split(" ").filter(Boolean);
  if (tokens.length === 0) return [];

  const preferredLangOrder =
    langs && langs.length > 0
      ? new Map(langs.map((code, idx) => [normalizeLanguageCode(code).toLowerCase(), idx]))
      : null;

  interface ScoredSearchIndexEntry {
    entry: LiveSearchIndexEntry;
    score: number;
    langOrder: number;
  }

  const scored: ScoredSearchIndexEntry[] = [];
  for (const entry of entries) {
    if (!entry || isDirtyDirectoryTitle(entry.title) || !isSafePublicHttpUrl(entry.feed_url)) {
      continue;
    }
    const titleLower = entry.title.trim().toLowerCase();
    const subtitleLower = (typeof entry.subtitle === "string" ? entry.subtitle : "").trim().toLowerCase();
    const domainLower = normalizeDomain(entry.site_domain);
    const domainStem = domainLower.split(".")[0] ?? "";
    const feedUrlLower = entry.feed_url.toLowerCase();

    let allMatch = true;
    for (const token of tokens) {
      if (
        !titleLower.includes(token) &&
        !subtitleLower.includes(token) &&
        !domainLower.includes(token) &&
        !feedUrlLower.includes(token)
      ) {
        allMatch = false;
        break;
      }
    }
    if (!allMatch) continue;

    let matchScore = 0;
    if (titleLower === normalizedQuery) {
      matchScore = 10_000;
    } else if (domainLower === normalizedQuery || domainStem === normalizedQuery) {
      matchScore = 9_000;
    } else if (titleLower.startsWith(normalizedQuery)) {
      matchScore = 7_500;
    } else if (domainLower.startsWith(normalizedQuery) || domainStem.startsWith(normalizedQuery)) {
      matchScore = 7_000;
    } else if (titleLower.includes(normalizedQuery)) {
      matchScore = 5_000;
    } else if (domainLower.includes(normalizedQuery)) {
      matchScore = 4_500;
    } else if (subtitleLower.includes(normalizedQuery)) {
      matchScore = 3_000;
    } else if (feedUrlLower.includes(normalizedQuery)) {
      matchScore = 2_000;
    } else if (tokens.length > 1) {
      let total = 0;
      for (const token of tokens) {
        total += scoreSearchIndexToken(
          token,
          titleLower,
          subtitleLower,
          domainLower,
          domainStem,
          feedUrlLower
        );
      }
      matchScore = Math.round(total / tokens.length);
    }

    if (matchScore <= 0) continue;

    let langBonus = 0;
    let langOrder = Number.MAX_SAFE_INTEGER;
    if (preferredLangOrder && entry.language) {
      const entryLang = normalizeLanguageCode(entry.language).toLowerCase();
      const idx = preferredLangOrder.get(entryLang);
      if (idx !== undefined) {
        langBonus = 1_500;
        langOrder = idx;
      }
    }

    scored.push({
      entry,
      score: matchScore + langBonus,
      langOrder,
    });
  }

  scored.sort(
    (a, b) =>
      b.score - a.score ||
      a.langOrder - b.langOrder ||
      a.entry.title.length - b.entry.title.length ||
      a.entry.id.localeCompare(b.entry.id)
  );

  return scored.slice(0, limit).map((item) => item.entry);
}

function isRssHubCandidate(candidate: FeedResolveCandidateDTO): boolean {
  return candidate.transport === "rsshub" || isRssHubUrl(candidate.feed_url);
}

/**
 * Spec 011 FR-002 / T009: Enforces direct official RSS/Atom/JSON preference over `rsshub://`:
 * 1) Promotes any verified public HTTP(S) `fallback_feed_url` on an `rsshub://` candidate
 *    into an explicit `direct_rss` candidate ahead of the container route.
 * 2) For URL resolves (`preferDirectGlobally: true`), stably orders all direct official feeds
 *    ahead of all `rsshub://` routes.
 * 3) For keyword / direct-rsshub resolves, whenever both direct official and `rsshub://`
 *    candidates exist for the same site domain, stably orders the direct official feed(s)
 *    ahead of the `rsshub://` route(s) for that site.
 */
export function preferDirectOfficialCandidates(
  candidates: readonly FeedResolveCandidateDTO[],
  options: { preferDirectGlobally?: boolean; maxCandidates?: number } = {}
): FeedResolveCandidateDTO[] {
  const expanded: FeedResolveCandidateDTO[] = [];
  const seenKeys = new Set<string>();
  const pushUnique = (candidate: FeedResolveCandidateDTO) => {
    const key = canonicalFeedKey(candidate.feed_url);
    if (!key || seenKeys.has(key)) return;
    seenKeys.add(key);
    expanded.push(candidate);
  };

  for (const candidate of candidates) {
    if (
      isRssHubCandidate(candidate) &&
      typeof candidate.fallback_feed_url === "string" &&
      isSafePublicHttpUrl(candidate.fallback_feed_url.trim())
    ) {
      const directUrl = candidate.fallback_feed_url.trim();
      pushUnique({
        ...candidate,
        id: `direct-official-${candidate.id}`,
        feed_url: directUrl,
        fallback_feed_url: candidate.feed_url,
        transport: "direct_rss",
      });
    }
    pushUnique(candidate);
  }

  let ordered: FeedResolveCandidateDTO[];
  if (options.preferDirectGlobally) {
    const direct = expanded.filter((c) => !isRssHubCandidate(c));
    const rsshub = expanded.filter((c) => isRssHubCandidate(c));
    ordered = [...direct, ...rsshub];
  } else {
    // Group direct candidates by normalized site_domain so that before emitting the first
    // rsshub:// candidate for domain D, any direct official candidate(s) for domain D are
    // emitted first (preserving global ordering of all unrelated domains).
    const directByDomain = new Map<string, FeedResolveCandidateDTO[]>();
    for (const candidate of expanded) {
      if (isRssHubCandidate(candidate)) continue;
      const domain = normalizeDomain(candidate.site_domain);
      if (!domain) continue;
      const bucket = directByDomain.get(domain);
      if (bucket) {
        bucket.push(candidate);
      } else {
        directByDomain.set(domain, [candidate]);
      }
    }

    ordered = [];
    const emittedKeys = new Set<string>();
    const emit = (candidate: FeedResolveCandidateDTO) => {
      const key = canonicalFeedKey(candidate.feed_url);
      if (!key || emittedKeys.has(key)) return;
      emittedKeys.add(key);
      ordered.push(candidate);
    };

    for (const candidate of expanded) {
      if (isRssHubCandidate(candidate)) {
        const domain = normalizeDomain(candidate.site_domain);
        const directMatches = domain ? directByDomain.get(domain) : undefined;
        if (directMatches) {
          for (const directCandidate of directMatches) {
            emit(directCandidate);
          }
        }
      }
      emit(candidate);
    }
  }

  if (typeof options.maxCandidates === "number" && options.maxCandidates > 0) {
    return ordered.slice(0, options.maxCandidates);
  }
  return ordered;
}

/**
 * `POST /v1/feeds/resolve` — Unified auto-classifying feed resolver (`rsshub://` | URL | keyword).
 * Searches the live R2 snapshot (`v2.json`), multi-language open-registry search index
 * (`v2-search-index.json`), R2-cached Radar rules, and zero-HTTP `v2-domain-index.json`
 * (NEVER static hardcoded catalogs).
 */
export async function handleFeedResolvePost(
  request: Request,
  env?: FeedDirectoryEnv,
  options?: HandleFeedResolvePostOptions
): Promise<Response> {
  const requestId = resolveSafeRequestId(request);
  const config = getFeedDirectoryConfig();
  const effectiveFetch = options?.fetchImpl ?? fetch;

  let rawBody: Record<string, unknown>;
  try {
    rawBody = (await request.json()) as Record<string, unknown>;
  } catch {
    return Response.json(
      { code: "invalid_request", message: "Request body must be valid JSON.", request_id: requestId },
      { status: 400, headers: { "Cache-Control": "no-store", "X-Request-Id": requestId } }
    );
  }

  const rawInput = typeof rawBody.input === "string" ? rawBody.input.trim() : "";
  if (!rawInput) {
    return Response.json(
      { code: "invalid_input", message: "Field `input` is required.", request_id: requestId },
      { status: 422, headers: { "Cache-Control": "no-store", "X-Request-Id": requestId } }
    );
  }

  const langs = parseLanguageFilter(Array.isArray(rawBody.langs) ? (rawBody.langs as string[]) : null);
  const { queryKind, normalizedUrl } = classifyResolveInput(rawInput);
  const candidates: FeedResolveCandidateDTO[] = [];
  const seenFeedUrls = new Set<string>();
  const rsshubEnabled = isRssHubEnabled(env);
  const skipSocialContainerRoutes = resolveRssHubTransport(env).kind === "container";

  const pushCandidate = (candidate: FeedResolveCandidateDTO) => {
    const key = canonicalFeedKey(candidate.feed_url);
    if (!key || seenFeedUrls.has(key)) return;
    seenFeedUrls.add(key);
    candidates.push(candidate);
  };

  const nowMs = (options?.now ?? new Date()).getTime();
  const [liveSnapshot, domainIndex, searchIndex] = await Promise.all([
    readCachedLiveDirectorySnapshot(env, nowMs),
    readCachedLiveDomainIndex(env, nowMs),
    readCachedLiveSearchIndex(env, nowMs),
  ]);

  const liveSearchPool: FeedDirectoryItemDTO[] = [];
  if (liveSnapshot) {
    const seenLive = new Set<string>();
    for (const item of [...(liveSnapshot.items ?? []), ...(liveSnapshot.writers ?? [])]) {
      if (!item || isDirtyDirectoryTitle(item.title)) continue;
      const k = canonicalFeedKey(item.feed_url);
      if (!k || seenLive.has(k)) continue;
      seenLive.add(k);
      liveSearchPool.push(item);
    }
  }

  // 1. Direct `rsshub://<namespace>/<path>`
  if (queryKind === "rsshub") {
    const parsedRoute = parseSafeRssHubUrl(rawInput);
    if (!parsedRoute) {
      return Response.json(
        {
          code: "invalid_rsshub_route",
          message: "Invalid or disallowed rsshub:// route. Use rsshub://<namespace>/<path>.",
          request_id: requestId,
        },
        { status: 422, headers: { "Cache-Control": "no-store", "X-Request-Id": requestId } }
      );
    }

    const existingLiveMatch = liveSearchPool.find(
      (item) => item.feed_url.toLowerCase() === parsedRoute.canonicalUrl.toLowerCase()
    );
    if (existingLiveMatch) {
      pushCandidate(directoryItemToCandidate(existingLiveMatch, "directory_live"));
    } else {
      const origin = resolveRssHubUpstreamOrigin(parsedRoute.namespace, null);
      pushCandidate({
        id: `rsshub-${parsedRoute.namespace}-${parsedRoute.routePath.replace(/[^a-z0-9]+/gi, "-").replace(/^-|-$/g, "")}`,
        title: `${parsedRoute.namespace} · ${parsedRoute.routePath}`,
        subtitle: parsedRoute.canonicalUrl,
        feed_url: parsedRoute.canonicalUrl,
        fallback_feed_url: null,
        site_url: origin.siteUrl ?? "",
        site_domain: origin.siteDomain || parsedRoute.namespace,
        language: null,
        categories: [],
        source_kind: "channel",
        transport: "rsshub",
        discovered_via: "rsshub_direct",
      });
    }

    const payload: FeedResolveResponseDTO = {
      contract_version: FEED_DIRECTORY_CONTRACT_VERSION,
      query_kind: "rsshub",
      candidates: preferDirectOfficialCandidates(candidates),
      route_builders: filterRouteBuilders(config.route_builders, langs, parsedRoute.namespace),
    };
    return Response.json(payload, {
      status: 200,
      headers: { "Cache-Control": "private, no-store", "X-Request-Id": requestId },
    });
  }

  // 2. Website URL or direct feed URL (or bare domain)
  if (queryKind === "url" && normalizedUrl) {
    if (!isSafePublicHttpUrl(normalizedUrl)) {
      return Response.json(
        {
          code: "unsafe_url",
          message: "Private, loopback, or internal addresses are blocked.",
          request_id: requestId,
        },
        { status: 422, headers: { "Cache-Control": "no-store", "X-Request-Id": requestId } }
      );
    }

    let parsedUrl: URL;
    try {
      parsedUrl = new URL(normalizedUrl);
    } catch {
      return Response.json(
        { code: "invalid_url", message: "URL is malformed.", request_id: requestId },
        { status: 422, headers: { "Cache-Control": "no-store", "X-Request-Id": requestId } }
      );
    }
    const targetDomain = normalizeDomain(parsedUrl.hostname);

    // 2a. Live R2 directory matches for the same domain
    for (const item of liveSearchPool) {
      const itemDomain = normalizeDomain(item.site_domain);
      if (itemDomain && (itemDomain === targetDomain || targetDomain.endsWith(`.${itemDomain}`))) {
        pushCandidate(directoryItemToCandidate(item, "directory_live"));
      }
    }

    // 2b. Dedicated multi-language search index (`v2-search-index.json`) for clean titles & subtitles
    for (const entry of searchIndex) {
      if (!entry || isDirtyDirectoryTitle(entry.title) || !isSafePublicHttpUrl(entry.feed_url)) {
        continue;
      }
      const itemDomain = normalizeDomain(entry.site_domain);
      if (itemDomain && (itemDomain === targetDomain || targetDomain.endsWith(`.${itemDomain}`))) {
        pushCandidate(searchIndexEntryToCandidate(entry, "directory_registry"));
      }
    }

    // 2c. Fast zero-HTTP lookup from `v2-domain-index.json` (`kagisearch/smallweb` + open registries)
    const indexedFeedUrl = lookupDomainInIndex(domainIndex, targetDomain);
    if (indexedFeedUrl && isSafePublicHttpUrl(indexedFeedUrl)) {
      pushCandidate({
        id: `domain-idx-${targetDomain.replace(/[^a-z0-9]+/gi, "-")}`,
        title: targetDomain,
        subtitle: indexedFeedUrl,
        feed_url: indexedFeedUrl,
        fallback_feed_url: null,
        site_url: parsedUrl.origin,
        site_domain: targetDomain,
        language: null,
        categories: [],
        source_kind: "feed",
        transport: "direct_rss",
        discovered_via: "domain_index",
      });
    }

    // 2c. Protocol-level routes (YouTube @handle, GitHub repo/trending, Telegram, Bilibili, Reddit, Medium, Substack)
    for (const proto of matchProtocolRssHubRoutes(normalizedUrl)) {
      if (
        proto.transport === "rsshub" &&
        skipSocialContainerRoutes &&
        isRssHubContainerUnsupportedSocialRoute(proto.feedUrl)
      ) {
        continue;
      }
      pushCandidate({
        id: `proto-${proto.feedUrl.replace(/[^a-z0-9]+/gi, "-").replace(/^-|-$/g, "").toLowerCase()}`,
        title: proto.title,
        subtitle: proto.subtitle,
        feed_url: proto.feedUrl,
        fallback_feed_url: null,
        site_url: proto.siteUrl,
        site_domain: proto.siteDomain,
        language: null,
        categories: [],
        source_kind: proto.sourceKind,
        transport: proto.transport,
        discovered_via: proto.transport === "rsshub" ? "rsshub_radar" : "protocol_rule",
      });
    }

    // 2d. R2-cached Radar rules (only when RSSHub transport is configured)
    if (rsshubEnabled) {
      try {
        const rules = await loadRssHubRadarRules(env);
        if (rules) {
          for (const radarMatch of matchAllRadarRoutesForUrl(rules, normalizedUrl)) {
            const parsedRoute = parseSafeRssHubUrl(radarMatch.canonicalUrl);
            if (!parsedRoute) continue;
            if (skipSocialContainerRoutes && isRssHubContainerUnsupportedSocialRoute(parsedRoute.routePath)) {
              continue;
            }
            const origin = resolveRssHubUpstreamOrigin(parsedRoute.namespace, normalizedUrl);
            pushCandidate({
              id: `radar-${parsedRoute.namespace}-${parsedRoute.routePath.replace(/[^a-z0-9]+/gi, "-").replace(/^-|-$/g, "").toLowerCase()}`,
              title: radarMatch.title,
              subtitle: parsedRoute.canonicalUrl,
              feed_url: parsedRoute.canonicalUrl,
              fallback_feed_url: null,
              site_url: origin.siteUrl || normalizedUrl,
              site_domain: origin.siteDomain || targetDomain,
              language: null,
              categories: [],
              source_kind: "feed",
              transport: "rsshub",
              discovered_via: "rsshub_radar",
            });
          }
        }
      } catch {
        // Non-fatal: continue to native HTTP probe
      }
    }

    // 2e. Direct HTTP probe (direct feed parse OR HTML `<link rel="alternate">` discovery)
    const probeStartedAtMs = Date.now();
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), RESOLVE_FETCH_TIMEOUT_MS);
    try {
      const resp = await effectiveFetch(normalizedUrl, {
        method: "GET",
        redirect: "follow",
        signal: controller.signal,
        headers: {
          "User-Agent": READERPOD_FEED_UA,
          Accept:
            "application/atom+xml, application/rss+xml, application/feed+json, application/xml, text/xml;q=0.9, text/html;q=0.8, */*;q=0.7",
        },
      });
      const finalUrl = resp.url || normalizedUrl;
      if (resp.ok && isSafePublicHttpUrl(finalUrl)) {
        const contentType = resp.headers.get("Content-Type") || "";
        const remainingBodyMs = Math.max(100, RESOLVE_FETCH_TIMEOUT_MS - (Date.now() - probeStartedAtMs));
        const bodyBytes = await readBoundedBytes(resp, RESOLVE_MAX_HTML_BYTES, remainingBodyMs);
        const rawText = new TextDecoder("utf-8", { fatal: false }).decode(bodyBytes);
        const directFeed = parseCanonicalFeed(rawText, finalUrl, { contentType, maxEntries: 3 });
        if (directFeed && (directFeed.entries.length > 0 || directFeed.title)) {
          const siteUrl = directFeed.site_url || new URL(finalUrl).origin;
          const siteDomain = normalizeDomain(new URL(siteUrl).hostname);
          pushCandidate({
            id: `direct-${siteDomain}-${finalUrl.replace(/[^a-z0-9]+/gi, "-").slice(-32).toLowerCase()}`,
            title: directFeed.title || siteDomain,
            subtitle: directFeed.description || finalUrl,
            feed_url: finalUrl,
            fallback_feed_url: null,
            site_url: siteUrl,
            site_domain: siteDomain,
            language: null,
            categories: [],
            source_kind: "feed",
            transport: "direct_rss",
            discovered_via: "direct_feed",
          });
        } else {
          const pageTitle = extractHtmlTitle(rawText) || targetDomain;
          const alternates = discoverAlternateFeedUrlsFromHtml(rawText, finalUrl);
          for (const altUrl of alternates) {
            if (!isSafePublicHttpUrl(altUrl)) continue;
            pushCandidate({
              id: `alt-${targetDomain}-${altUrl.replace(/[^a-z0-9]+/gi, "-").slice(-32).toLowerCase()}`,
              title: pageTitle,
              subtitle: altUrl,
              feed_url: altUrl,
              fallback_feed_url: null,
              site_url: new URL(finalUrl).origin,
              site_domain: targetDomain,
              language: null,
              categories: [],
              source_kind: "feed",
              transport: "direct_rss",
              discovered_via: "html_alternate",
            });
          }
        }
      } else {
        await resp.body?.cancel().catch(() => {});
      }
    } catch {
      // Network probe failed; return any live directory/index/protocol/radar candidates already gathered.
    } finally {
      clearTimeout(timer);
    }

    const payload: FeedResolveResponseDTO = {
      contract_version: FEED_DIRECTORY_CONTRACT_VERSION,
      query_kind: "url",
      candidates: preferDirectOfficialCandidates(candidates, { preferDirectGlobally: true }),
      route_builders: filterRouteBuilders(config.route_builders, langs, targetDomain),
    };
    return Response.json(payload, {
      status: 200,
      headers: { "Cache-Control": "private, no-store", "X-Request-Id": requestId },
    });
  }

  // 3. Keyword search across live R2 snapshot (`items` + `writers`) + multi-language search index
  //    (`v2-search-index.json`) + static RSSHub Radar rules + `v2-domain-index.json` + route builders
  const queryLower = rawInput.toLowerCase();
  const langSet = langs ? new Set(langs.map((l) => l.toLowerCase())) : null;

  // 3a. Live authoritative directory matches (`discovered_via: "directory_live"`)
  const matchedAll = liveSearchPool.filter((item) => matchesSearchQuery(item, queryLower));

  const preferredLangMatches = langSet
    ? interleaveDirectoryItemsByLanguage(
        matchedAll.filter((item) => langSet.has(normalizeLanguageCode(item.language).toLowerCase())),
        langs
      )
    : interleaveDirectoryItemsByLanguage(matchedAll, null);
  const otherLangMatches = langSet
    ? interleaveDirectoryItemsByLanguage(
        matchedAll.filter((item) => !langSet.has(normalizeLanguageCode(item.language).toLowerCase())),
        null
      )
    : [];

  for (const item of [...preferredLangMatches, ...otherLangMatches]) {
    if (candidates.length >= MAX_KEYWORD_CANDIDATES) break;
    pushCandidate(directoryItemToCandidate(item, "directory_live"));
  }

  // Load R2-cached Radar static keyword matches when RSSHub transport is enabled
  let radarKeywordCandidates: FeedResolveCandidateDTO[] = [];
  if (rsshubEnabled && candidates.length < MAX_KEYWORD_CANDIDATES) {
    try {
      const rules = await loadRssHubRadarRules(env);
      if (rules) {
        radarKeywordCandidates = searchRssHubRadarRules(rules, rawInput, {
          limit: MAX_RADAR_KEYWORD_CANDIDATES,
        }).filter((candidate) => {
          if (skipSocialContainerRoutes && isRssHubContainerUnsupportedSocialRoute(candidate.feed_url)) {
            return false;
          }
          const key = canonicalFeedKey(candidate.feed_url);
          return Boolean(key && !seenFeedUrls.has(key));
        });
      }
    } catch {
      // Non-fatal: continue with registry + domain index results
    }
  }

  // 3b. Multi-language search index (`v2-search-index.json`, `discovered_via: "directory_registry"`)
  if (candidates.length < MAX_KEYWORD_CANDIDATES && searchIndex.length > 0) {
    const reservedForRadar = Math.min(radarKeywordCandidates.length, MAX_RADAR_KEYWORD_CANDIDATES);
    const registryBudget = Math.max(0, MAX_KEYWORD_CANDIDATES - candidates.length - reservedForRadar);
    const matchedRegistryEntries = searchLiveSearchIndex(
      searchIndex,
      rawInput,
      langs,
      MAX_KEYWORD_CANDIDATES
    );
    let addedFromRegistry = 0;
    for (const entry of matchedRegistryEntries) {
      if (candidates.length >= MAX_KEYWORD_CANDIDATES || addedFromRegistry >= registryBudget) {
        break;
      }
      const beforeCount = candidates.length;
      pushCandidate(searchIndexEntryToCandidate(entry, "directory_registry"));
      if (candidates.length > beforeCount) {
        addedFromRegistry += 1;
      }
    }
  }

  // 3c. Static RSSHub Radar routes (`discovered_via: "rsshub_radar"`)
  if (radarKeywordCandidates.length > 0 && candidates.length < MAX_KEYWORD_CANDIDATES) {
    for (const radarCandidate of radarKeywordCandidates) {
      if (candidates.length >= MAX_KEYWORD_CANDIDATES) break;
      pushCandidate(radarCandidate);
    }
  }

  // 3d. Domain index substring fallback (`v2-domain-index.json`, `discovered_via: "domain_index"`)
  if (queryLower.length >= 3 && candidates.length < MAX_KEYWORD_CANDIDATES && domainIndex.size > 0) {
    let addedFromIndex = 0;
    for (const [host, feedUrl] of domainIndex.entries()) {
      if (candidates.length >= MAX_KEYWORD_CANDIDATES || addedFromIndex >= 10) break;
      if (!host.includes(queryLower)) continue;
      if (!isSafePublicHttpUrl(feedUrl)) continue;
      const beforeCount = candidates.length;
      pushCandidate({
        id: `domain-idx-${host.replace(/[^a-z0-9]+/gi, "-")}`,
        title: host,
        subtitle: feedUrl,
        feed_url: feedUrl,
        fallback_feed_url: null,
        site_url: `https://${host}`,
        site_domain: host,
        language: null,
        categories: [],
        source_kind: "feed",
        transport: "direct_rss",
        discovered_via: "domain_index",
      });
      if (candidates.length > beforeCount) {
        addedFromIndex += 1;
      }
    }
  }

  const matchedBuilders = filterRouteBuilders(config.route_builders, null, queryLower);
  const payload: FeedResolveResponseDTO = {
    contract_version: FEED_DIRECTORY_CONTRACT_VERSION,
    query_kind: "keyword",
    candidates: preferDirectOfficialCandidates(candidates, {
      maxCandidates: MAX_KEYWORD_CANDIDATES,
    }),
    route_builders: matchedBuilders,
  };

  return Response.json(payload, {
    status: 200,
    headers: { "Cache-Control": "private, no-store", "X-Request-Id": requestId },
  });
}
