/**
 * ReaderPod Multi-Language Feed Directory & Unified Feed Resolver
 * (`GET /v1/feeds/directory` and `POST /v1/feeds/resolve`)
 *
 * Single Source of Truth (SSOT):
 * - Imports `shared/feed-directory-v1.json` directly (exact parity with bundled iOS fallback).
 * - Free-only, objective & open-licensed sources: zero paid APIs, zero LLM calls, zero fabricated counts.
 * - Live Apple Podcasts Top Charts (`rss.applemarketingtools.com` + `itunes.apple.com/lookup`, 6h R2 cache)
 *   for genuine per-language podcast discovery, with graceful fallback to bundled podcasts on error.
 * - Live RSSHub popular routes catalog from `RssHubContainer` (`/api/category/popular`, 24h R2 cache)
 *   when RSSHub transport is configured.
 * - Multi-language BCP-47 filtering (`langs=zh-Hans,en` or `all`) with fair round-robin interleaving,
 *   canonical category aliasing (`popular` + legacy `trending` alias), and search.
 * - `POST /v1/feeds/resolve` auto-classifies `rsshub://`, `http(s)://` / domain, or keyword queries,
 *   returning native `<link rel="alternate">` feeds, R2-cached RSSHub Radar routes, protocol routes,
 *   and SSOT directory matches without waking `RssHubContainer` unnecessarily.
 */

import rawFeedDirectory from "../../shared/feed-directory-v1.json" with { type: "json" };
import {
  loadRssHubRadarRules,
  matchRssHubRadarRoute,
  resolveRssHubTransport,
  type RssHubEnv,
  type RssHubRadarRulesMap,
} from "./author-rsshub";
import { discoverAlternateFeedUrlsFromHtml, resolveSafeRequestId } from "./feed-fetch";
import { isSafePublicHttpUrl, parseCanonicalFeed, stripHtmlToPlainText } from "./feed-parser";
import { fetchFromRssHubContainer } from "./rsshub-container";
import {
  READERPOD_FEED_UA,
  isRssHubUrl,
  matchProtocolRssHubRoutes,
  normalizeRssHubRoutePathToUrl,
  parseSafeRssHubUrl,
  resolveRssHubUpstreamOrigin,
} from "./rsshub-route";

export const FEED_DIRECTORY_CONTRACT_VERSION = 1 as const;
export const APPLE_PODCASTS_CACHE_KEY_PREFIX = "feeds/apple-podcasts-top/v1/";
export const APPLE_PODCASTS_CACHE_TTL_MS = 6 * 60 * 60 * 1000;
export const RSSHUB_POPULAR_ROUTES_CACHE_R2_KEY = "feeds/rsshub-routes-popular/v1.json";
export const RSSHUB_POPULAR_ROUTES_CACHE_TTL_MS = 24 * 60 * 60 * 1000;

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

const DEFAULT_DIRECTORY_LIMIT = 60;
const MAX_DIRECTORY_LIMIT = 200;
const APPLE_PODCASTS_CHART_LIMIT = 15;
const APPLE_PODCASTS_FETCH_TIMEOUT_MS = 3_500;
const RSSHUB_ROUTES_FETCH_TIMEOUT_MS = 4_000;
const RSSHUB_LIVE_ROUTES_CAP = 24;
const RESOLVE_FETCH_TIMEOUT_MS = 8_000;
const RESOLVE_MAX_HTML_BYTES = 512 * 1024;

export type FeedSourceKind = "feed" | "writer" | "newsletter" | "podcast" | "video" | "channel";
export type FeedTransportKind = "direct_rss" | "rsshub";
export type FeedResolveQueryKind = "rsshub" | "url" | "keyword";
export type FetchLike = (input: RequestInfo | URL, init?: RequestInit) => Promise<Response>;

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
  featured_rank: number;
  subscriber_count: number | null;
  origin_source?: string;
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

export type LocalizedTextMap = Record<string, string>;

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

export interface FeedDirectoryDocument {
  contract_version: typeof FEED_DIRECTORY_CONTRACT_VERSION;
  items: FeedDirectoryItemDTO[];
  route_builders: PlatformRouteBuilderDTO[];
  starter_packs?: FeedStarterPackDefinitionDTO[];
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
  route_builders: PlatformRouteBuilderDTO[];
  starter_packs: FeedStarterPackDTO[];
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
  discovered_via: string;
}

export interface FeedResolveResponseDTO {
  contract_version: typeof FEED_DIRECTORY_CONTRACT_VERSION;
  query_kind: FeedResolveQueryKind;
  candidates: FeedResolveCandidateDTO[];
  route_builders: PlatformRouteBuilderDTO[];
}

export interface FeedDirectoryEnv extends RssHubEnv {}

export interface FilterDirectoryItemsOptions {
  langs?: string[] | null;
  category?: string | null;
  query?: string | null;
  limit?: number;
}

export interface HandleFeedDirectoryGetOptions {
  fetchImpl?: FetchLike;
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
}

interface ItunesLookupResponse {
  results?: ItunesLookupPodcast[];
}

interface CachedApplePodcastsPayload {
  storefront?: string;
  language?: string;
  cached_at?: number;
  items?: FeedDirectoryItemDTO[];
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

interface CachedRssHubRoutesPayload {
  cached_at?: number;
  items?: FeedDirectoryItemDTO[];
}

const DIRECTORY_DATA = rawFeedDirectory as FeedDirectoryDocument;

export function getFeedDirectoryDocument(): FeedDirectoryDocument {
  return DIRECTORY_DATA;
}

export function isRssHubEnabled(env?: FeedDirectoryEnv): boolean {
  return resolveRssHubTransport(env).kind !== "none";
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

function parseLanguageFilter(raw: string | string[] | null | undefined): string[] | null {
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

/**
 * Normalizes category query slugs and maps legacy aliases (e.g. `trending` -> `popular`,
 * `tech` -> `ai-tech`, `channels` -> `channels-video`, `podcast` -> `podcasts`).
 */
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
    case "newsletter":
      return "writers";
    case "ai-tech":
    case "ai":
    case "tech":
    case "technology":
      return "ai-tech";
    case "engineering":
    case "programming":
    case "dev":
    case "developer":
      return "engineering";
    case "science":
    case "research":
      return "science";
    case "finance":
    case "business":
    case "economics":
      return "finance";
    case "design":
    case "product":
    case "ux":
      return "design";
    case "news":
    case "world":
      return "news";
    case "culture":
    case "essays":
    case "humanities":
      return "culture";
    case "podcasts":
    case "podcast":
      return "podcasts";
    case "channels-video":
    case "channels":
    case "channel":
    case "video":
      return "channels-video";
    default:
      return lower;
  }
}

function itemMatchesCategory(item: FeedDirectoryItemDTO, normalizedCategory: string): boolean {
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

function computeAvailableLanguages(items: FeedDirectoryItemDTO[]): FeedDirectoryLanguageCountDTO[] {
  const counts = new Map<string, number>();
  for (const item of items) {
    counts.set(item.language, (counts.get(item.language) || 0) + 1);
  }
  return Array.from(counts.entries()).map(([code, count]) => ({ code, count }));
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
  }
  const ordered = PREFERRED_DIRECTORY_CATEGORIES.filter((cat) => present.has(cat));
  for (const cat of present) {
    if (!ordered.includes(cat)) ordered.push(cat);
  }
  return ordered;
}

function matchesSearchQuery(item: FeedDirectoryItemDTO, queryLower: string): boolean {
  if (!queryLower) return true;
  if (item.title.toLowerCase().includes(queryLower)) return true;
  if (item.subtitle.toLowerCase().includes(queryLower)) return true;
  if (item.site_domain.toLowerCase().includes(queryLower)) return true;
  if (item.feed_url.toLowerCase().includes(queryLower)) return true;
  if (item.site_url.toLowerCase().includes(queryLower)) return true;
  if (item.id.toLowerCase().includes(queryLower)) return true;
  if (item.categories.some((c) => c.toLowerCase().includes(queryLower))) return true;
  return false;
}

function filterRouteBuilders(
  builders: PlatformRouteBuilderDTO[],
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

function compareWithinLanguageBucket(a: FeedDirectoryItemDTO, b: FeedDirectoryItemDTO): number {
  if (a.featured_rank !== b.featured_rank) {
    return a.featured_rank - b.featured_rank;
  }
  return a.id.localeCompare(b.id);
}

/**
 * Interleaves items across language buckets in round-robin order so no single language
 * dominates the top slots when multiple languages are active.
 */
function interleaveDirectoryItemsByLanguage(
  items: FeedDirectoryItemDTO[],
  langs: string[] | null
): FeedDirectoryItemDTO[] {
  if (items.length <= 1) return [...items];

  const buckets = new Map<string, FeedDirectoryItemDTO[]>();
  for (const item of items) {
    const key = normalizeLanguageCode(item.language).toLowerCase();
    const list = buckets.get(key);
    if (list) {
      list.push(item);
    } else {
      buckets.set(key, [item]);
    }
  }

  for (const list of buckets.values()) {
    list.sort(compareWithinLanguageBucket);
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

/**
 * Filters directory items by languages, canonical/aliased category, and search query,
 * then interleaves multi-language buckets fairly in round-robin order.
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

  const interleaved = interleaveDirectoryItemsByLanguage(filtered, langs);
  if (typeof options.limit === "number" && Number.isFinite(options.limit) && options.limit > 0) {
    return interleaved.slice(0, options.limit);
  }
  return interleaved;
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
  return ["us", "cn", "tw", "jp", "kr"];
}

async function fetchJsonWithTimeout<T>(
  url: string,
  timeoutMs: number,
  fetchImpl: FetchLike
): Promise<T | null> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const resp = await fetchImpl(url, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": READERPOD_FEED_UA,
        Accept: "application/json",
      },
    });
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      return null;
    }
    return (await resp.json()) as T;
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

function sanitizeApplePodcastSiteUrl(rawSiteUrl: string, fallbackFeedUrl: string): {
  siteUrl: string;
  siteDomain: string;
} {
  if (rawSiteUrl && isSafePublicHttpUrl(rawSiteUrl)) {
    try {
      const parsed = new URL(rawSiteUrl);
      parsed.searchParams.delete("uo");
      const siteUrl = parsed.toString();
      const siteDomain = parsed.hostname.toLowerCase().replace(/^www\./, "");
      if (siteDomain.includes(".")) {
        return { siteUrl, siteDomain };
      }
    } catch {
      // Fall through to feed origin
    }
  }
  const feedOriginUrl = new URL(fallbackFeedUrl);
  return {
    siteUrl: feedOriginUrl.origin,
    siteDomain: feedOriginUrl.hostname.toLowerCase().replace(/^www\./, ""),
  };
}

async function fetchAppleTopPodcastsForStorefront(
  env: FeedDirectoryEnv | undefined,
  storefront: string,
  fetchImpl: FetchLike
): Promise<FeedDirectoryItemDTO[]> {
  const cleanStorefront = storefront.trim().toLowerCase();
  if (!/^[a-z]{2}$/.test(cleanStorefront)) return [];

  const cacheKey = `${APPLE_PODCASTS_CACHE_KEY_PREFIX}${cleanStorefront}.json`;
  const bucket = env?.CONTENT_BUCKET;

  // 1. Check 6h R2 cache first
  if (bucket) {
    try {
      const cached = await bucket.get(cacheKey);
      if (cached) {
        const parsed = (await cached.json()) as CachedApplePodcastsPayload;
        if (
          parsed &&
          typeof parsed.cached_at === "number" &&
          Date.now() - parsed.cached_at < APPLE_PODCASTS_CACHE_TTL_MS &&
          Array.isArray(parsed.items)
        ) {
          return parsed.items.filter(
            (item) =>
              item &&
              typeof item.feed_url === "string" &&
              isSafePublicHttpUrl(item.feed_url) &&
              item.subscriber_count === null
          );
        }
      }
    } catch {
      // Cache read error -> fall through to live fetch
    }
  }

  // 2. Fetch official Apple Marketing Tools Top 15 Podcasts JSON
  const chartUrl = `https://rss.applemarketingtools.com/api/v2/${cleanStorefront}/podcasts/top/${APPLE_PODCASTS_CHART_LIMIT}/podcasts.json`;
  const chartPayload = await fetchJsonWithTimeout<AppleMarketingChartResponse>(
    chartUrl,
    APPLE_PODCASTS_FETCH_TIMEOUT_MS,
    fetchImpl
  );
  const rawResults = chartPayload?.feed?.results;
  if (!Array.isArray(rawResults) || rawResults.length === 0) {
    return [];
  }

  const orderedChartEntries: Array<{
    id: string;
    name: string;
    artistName: string;
    url: string;
    primaryGenre: string;
  }> = [];
  const seenChartIds = new Set<string>();
  for (const entry of rawResults) {
    const id = typeof entry?.id === "string" ? entry.id.trim() : "";
    if (!/^\d+$/.test(id) || seenChartIds.has(id)) continue;
    seenChartIds.add(id);
    orderedChartEntries.push({
      id,
      name: typeof entry.name === "string" ? entry.name.trim() : "",
      artistName: typeof entry.artistName === "string" ? entry.artistName.trim() : "",
      url: typeof entry.url === "string" ? entry.url.trim() : "",
      primaryGenre: typeof entry.genres?.[0]?.name === "string" ? entry.genres[0].name.trim() : "",
    });
    if (orderedChartEntries.length >= APPLE_PODCASTS_CHART_LIMIT) break;
  }
  if (orderedChartEntries.length === 0) return [];

  // 3. Batch-resolve genuine RSS `feedUrl`s via official iTunes Lookup API
  const lookupUrl = `https://itunes.apple.com/lookup?id=${encodeURIComponent(
    orderedChartEntries.map((e) => e.id).join(",")
  )}&country=${cleanStorefront}`;
  const lookupPayload = await fetchJsonWithTimeout<ItunesLookupResponse>(
    lookupUrl,
    APPLE_PODCASTS_FETCH_TIMEOUT_MS,
    fetchImpl
  );
  const lookupResults = lookupPayload?.results;
  if (!Array.isArray(lookupResults) || lookupResults.length === 0) {
    return [];
  }

  const lookupById = new Map<string, ItunesLookupPodcast>();
  for (const item of lookupResults) {
    const key = String(item?.collectionId ?? item?.trackId ?? "").trim();
    if (key) {
      lookupById.set(key, item);
    }
  }

  const language = APPLE_STOREFRONT_TO_LANGUAGE[cleanStorefront] || "en";
  const resolvedItems: FeedDirectoryItemDTO[] = [];
  const seenFeedUrls = new Set<string>();

  for (const chartEntry of orderedChartEntries) {
    const lookup = lookupById.get(chartEntry.id);
    const rawFeedUrl = typeof lookup?.feedUrl === "string" ? lookup.feedUrl.trim() : "";
    if (!rawFeedUrl || !isSafePublicHttpUrl(rawFeedUrl)) continue;

    const feedUrlKey = rawFeedUrl.toLowerCase();
    if (seenFeedUrls.has(feedUrlKey)) continue;
    seenFeedUrls.add(feedUrlKey);

    const title = (lookup?.collectionName || lookup?.trackName || chartEntry.name).trim();
    if (!title) continue;

    const artist = (lookup?.artistName || chartEntry.artistName).trim();
    const genre = (lookup?.primaryGenreName || chartEntry.primaryGenre).trim();
    const subtitleParts = [artist, genre].filter(Boolean);
    const subtitle = subtitleParts.length > 0 ? subtitleParts.join(" · ") : "Apple Podcasts Top Chart";

    const rawSiteUrl = (lookup?.collectionViewUrl || lookup?.trackViewUrl || chartEntry.url).trim();
    const { siteUrl, siteDomain } = sanitizeApplePodcastSiteUrl(rawSiteUrl, rawFeedUrl);

    const chartRank = resolvedItems.length + 1;
    const categories = chartRank <= 2 ? ["podcasts", "popular"] : ["podcasts"];

    resolvedItems.push({
      id: `apple-podcast-${cleanStorefront}-${chartEntry.id}`,
      title,
      subtitle,
      feed_url: rawFeedUrl,
      fallback_feed_url: null,
      site_url: siteUrl,
      site_domain: siteDomain,
      language,
      categories,
      source_kind: "podcast",
      transport: "direct_rss",
      featured_rank: 6 + chartRank,
      subscriber_count: null,
      origin_source: "apple_podcasts_top",
    });
  }

  // 4. Persist to R2 cache (6h TTL)
  if (bucket && resolvedItems.length > 0) {
    await bucket
      .put(
        cacheKey,
        JSON.stringify({
          storefront: cleanStorefront,
          language,
          cached_at: Date.now(),
          items: resolvedItems,
        }),
        { httpMetadata: { contentType: "application/json; charset=utf-8" } }
      )
      .catch(() => {});
  }

  return resolvedItems;
}

/**
 * Fetches live Apple Podcasts Top Charts for the requested storefronts, resolves real RSS
 * `feedUrl`s via `itunes.apple.com/lookup` (filtered strictly through `isSafePublicHttpUrl`),
 * and caches parsed results in R2 for 6 hours. Never throws; returns `[]` on upstream outage.
 */
export async function fetchAppleTopPodcasts(
  env?: FeedDirectoryEnv,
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

  const settled = await Promise.allSettled(
    uniqueStorefronts.map((sf) => fetchAppleTopPodcastsForStorefront(env, sf, fetchImpl))
  );

  const combined: FeedDirectoryItemDTO[] = [];
  const seenIds = new Set<string>();
  const seenFeedUrls = new Set<string>();
  for (const result of settled) {
    if (result.status !== "fulfilled") continue;
    for (const item of result.value) {
      const feedKey = item.feed_url.toLowerCase();
      if (seenIds.has(item.id) || seenFeedUrls.has(feedKey)) continue;
      seenIds.add(item.id);
      seenFeedUrls.add(feedKey);
      combined.push(item);
    }
  }
  return combined;
}

function mapRssHubCategoriesToCanonical(rawCategories?: string[]): string[] {
  const out = new Set<string>(["channels-video"]);
  if (!Array.isArray(rawCategories)) return Array.from(out);
  for (const raw of rawCategories) {
    const lower = String(raw || "").trim().toLowerCase();
    if (!lower) continue;
    if (lower === "popular") out.add("popular");
    else if (lower === "programming") out.add("engineering");
    else if (lower === "new-media" || lower === "traditional-media" || lower === "government") out.add("news");
    else if (lower === "finance") out.add("finance");
    else if (lower === "design") out.add("design");
    else if (lower === "reading" || lower === "blog") out.add("writers");
    else if (lower === "journal" || lower === "study") out.add("science");
    else if (lower === "anime" || lower === "game" || lower === "picture" || lower === "travel") out.add("culture");
  }
  return Array.from(out);
}

function parseRssHubPopularRoutesPayload(
  payload: Record<string, RssHubApiNamespaceEntry>
): FeedDirectoryItemDTO[] {
  const items: FeedDirectoryItemDTO[] = [];
  const seenFeedUrls = new Set<string>();

  for (const [namespaceKey, ns] of Object.entries(payload)) {
    if (items.length >= RSSHUB_LIVE_ROUTES_CAP) break;
    if (!ns || typeof ns !== "object" || !ns.routes || typeof ns.routes !== "object") continue;

    const nsName = typeof ns.name === "string" && ns.name.trim() ? ns.name.trim() : namespaceKey;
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
          siteDomain = parsedSite.hostname.toLowerCase().replace(/^www\./, "");
        } catch {
          // Keep fallback origin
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
      seenFeedUrls.add(feedKey);

      const routeName = typeof route.name === "string" ? route.name.trim() : "";
      const title =
        routeName && !routeName.toLowerCase().includes(nsName.toLowerCase())
          ? `${nsName} · ${routeName}`
          : routeName || nsName;
      const subtitle =
        typeof route.description === "string" && route.description.trim()
          ? stripHtmlToPlainText(route.description).slice(0, 140) || parsedRoute.canonicalUrl
          : parsedRoute.canonicalUrl;

      const combinedRawCategories = [
        ...(Array.isArray(ns.categories) ? ns.categories : []),
        ...(Array.isArray(route.categories) ? route.categories : []),
      ];
      const categories = mapRssHubCategoriesToCanonical(combinedRawCategories);
      const slug = parsedRoute.routePath.replace(/[^a-z0-9]+/gi, "-").replace(/^-|-$/g, "").toLowerCase();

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
        source_kind:
          parsedRoute.namespace === "youtube" || parsedRoute.namespace === "bilibili" ? "video" : "channel",
        transport: "rsshub",
        featured_rank: 20 + items.length,
        subscriber_count: null,
        origin_source: "rsshub",
      });
      // Keep at most 1 live dynamic route per namespace for balanced platform diversity
      break;
    }
  }

  return items;
}

/**
 * Loads popular routes from ReaderPod's RSSHub instance (`/api/category/popular` with
 * `/api/routes` fallback), cached for 24h in R2 so warm requests never wake `RssHubContainer`.
 */
export async function fetchRssHubPopularRoutes(
  env?: FeedDirectoryEnv,
  fetchImpl: FetchLike = fetch
): Promise<FeedDirectoryItemDTO[]> {
  const transport = resolveRssHubTransport(env);
  if (transport.kind === "none") return [];

  const bucket = env?.CONTENT_BUCKET;
  if (bucket) {
    try {
      const cached = await bucket.get(RSSHUB_POPULAR_ROUTES_CACHE_R2_KEY);
      if (cached) {
        const parsed = (await cached.json()) as CachedRssHubRoutesPayload;
        if (
          parsed &&
          typeof parsed.cached_at === "number" &&
          Date.now() - parsed.cached_at < RSSHUB_POPULAR_ROUTES_CACHE_TTL_MS &&
          Array.isArray(parsed.items)
        ) {
          return parsed.items;
        }
      }
    } catch {
      // Fall through to container/HTTP fetch
    }
  }

  let rawPayload: Record<string, RssHubApiNamespaceEntry> | null = null;
  const candidatePaths = ["/api/category/popular", "/api/routes"];

  for (const apiPath of candidatePaths) {
    try {
      let resp: Response | null = null;
      if (transport.kind === "container") {
        resp = await fetchFromRssHubContainer(env, apiPath, {
          timeoutMs: RSSHUB_ROUTES_FETCH_TIMEOUT_MS,
          accept: "application/json",
          userAgent: READERPOD_FEED_UA,
        });
      } else {
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), RSSHUB_ROUTES_FETCH_TIMEOUT_MS);
        try {
          resp = await fetchImpl(`${transport.baseUrl}${apiPath}`, {
            method: "GET",
            redirect: "follow",
            signal: controller.signal,
            headers: {
              "User-Agent": READERPOD_FEED_UA,
              Accept: "application/json",
            },
          });
        } finally {
          clearTimeout(timer);
        }
      }

      if (!resp) break;
      if (resp.status === 404) {
        await resp.body?.cancel().catch(() => {});
        continue;
      }
      if (!resp.ok) {
        await resp.body?.cancel().catch(() => {});
        break;
      }
      const decoded = (await resp.json()) as Record<string, RssHubApiNamespaceEntry>;
      if (decoded && typeof decoded === "object" && !Array.isArray(decoded)) {
        rawPayload = decoded;
        break;
      }
    } catch {
      break;
    }
  }

  if (!rawPayload) return [];
  const items = parseRssHubPopularRoutesPayload(rawPayload);

  if (bucket && items.length > 0) {
    await bucket
      .put(
        RSSHUB_POPULAR_ROUTES_CACHE_R2_KEY,
        JSON.stringify({
          cached_at: Date.now(),
          items,
        }),
        { httpMetadata: { contentType: "application/json; charset=utf-8" } }
      )
      .catch(() => {});
  }

  return items;
}

function mergeDirectoryItems(
  curated: FeedDirectoryItemDTO[],
  supplementalGroups: FeedDirectoryItemDTO[][]
): FeedDirectoryItemDTO[] {
  const merged = [...curated];
  const seenIds = new Set<string>();
  const seenFeedUrls = new Set<string>();

  for (const item of curated) {
    seenIds.add(item.id);
    seenFeedUrls.add(item.feed_url.toLowerCase());
    if (item.fallback_feed_url) {
      seenFeedUrls.add(item.fallback_feed_url.toLowerCase());
    }
  }

  for (const group of supplementalGroups) {
    for (const item of group) {
      const feedKey = item.feed_url.toLowerCase();
      if (seenIds.has(item.id) || seenFeedUrls.has(feedKey)) continue;
      seenIds.add(item.id);
      seenFeedUrls.add(feedKey);
      merged.push(item);
    }
  }

  return merged;
}

export interface HydrateStarterPacksOptions {
  langs?: string[] | null;
  query?: string | null;
}

function starterPackMatchesQuery(
  pack: FeedStarterPackDefinitionDTO,
  hydratedItems: readonly FeedDirectoryItemDTO[],
  queryLower: string
): boolean {
  if (!queryLower) return true;
  if (pack.id.toLowerCase().includes(queryLower)) return true;
  if (pack.slug.toLowerCase().includes(queryLower)) return true;
  for (const val of Object.values(pack.title)) {
    if (val.toLowerCase().includes(queryLower)) return true;
  }
  for (const val of Object.values(pack.subtitle)) {
    if (val.toLowerCase().includes(queryLower)) return true;
  }
  return hydratedItems.some((item) => matchesSearchQuery(item, queryLower));
}

/**
 * Hydrates curated Starter Packs against the canonical item map and orders matching-language
 * packs first when `langs` is specified while preserving curated order within each tier.
 */
export function hydrateStarterPacks(
  packs: readonly FeedStarterPackDefinitionDTO[],
  items: readonly FeedDirectoryItemDTO[],
  options: HydrateStarterPacksOptions = {}
): FeedStarterPackDTO[] {
  const itemsById = new Map<string, FeedDirectoryItemDTO>();
  for (const item of items) {
    if (!itemsById.has(item.id)) {
      itemsById.set(item.id, item);
    }
  }

  const normalizedLangs = options.langs ? parseLanguageFilter(options.langs) : null;
  const langRank = new Map<string, number>();
  if (normalizedLangs) {
    normalizedLangs.forEach((code, idx) => {
      langRank.set(code.toLowerCase(), idx);
    });
  }
  const queryLower = (options.query || "").trim().toLowerCase();

  interface ScoredPack {
    pack: FeedStarterPackDTO;
    originalIndex: number;
    hasMatch: boolean;
    bestPrefRank: number;
    matchFraction: number;
  }

  const scored: ScoredPack[] = [];
  packs.forEach((def, index) => {
    const seenItemIds = new Set<string>();
    const hydratedItems: FeedDirectoryItemDTO[] = [];
    for (const itemId of def.item_ids) {
      if (seenItemIds.has(itemId)) continue;
      const found = itemsById.get(itemId);
      if (!found) continue;
      seenItemIds.add(itemId);
      hydratedItems.push(found);
    }
    if (hydratedItems.length === 0) return;
    if (queryLower && !starterPackMatchesQuery(def, hydratedItems, queryLower)) return;

    let bestPrefRank = Number.POSITIVE_INFINITY;
    let matchingItems = 0;
    if (langRank.size > 0) {
      for (const lang of def.languages) {
        const rank = langRank.get(normalizeLanguageCode(lang).toLowerCase());
        if (rank !== undefined && rank < bestPrefRank) {
          bestPrefRank = rank;
        }
      }
      for (const item of hydratedItems) {
        const itemLangKey = normalizeLanguageCode(item.language).toLowerCase();
        const rank = langRank.get(itemLangKey);
        if (rank !== undefined) {
          matchingItems += 1;
          if (rank < bestPrefRank) {
            bestPrefRank = rank;
          }
        }
      }
    }

    const hydratedPack: FeedStarterPackDTO = {
      id: def.id,
      slug: def.slug,
      title: def.title,
      subtitle: def.subtitle,
      icon: def.icon,
      accent_token: def.accent_token,
      languages: def.languages,
      item_ids: def.item_ids,
      items: hydratedItems,
    };

    scored.push({
      pack: hydratedPack,
      originalIndex: index,
      hasMatch: bestPrefRank !== Number.POSITIVE_INFINITY,
      bestPrefRank,
      matchFraction: hydratedItems.length > 0 ? matchingItems / hydratedItems.length : 0,
    });
  });

  if (langRank.size > 0) {
    scored.sort((a, b) => {
      if (a.hasMatch !== b.hasMatch) return a.hasMatch ? -1 : 1;
      if (a.bestPrefRank !== b.bestPrefRank) return a.bestPrefRank - b.bestPrefRank;
      if (a.matchFraction !== b.matchFraction) return b.matchFraction - a.matchFraction;
      return a.originalIndex - b.originalIndex;
    });
  }

  return scored.map((entry) => entry.pack);
}

/**
 * `GET /v1/feeds/directory?langs=...&category=...&q=...&limit=...`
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

  const rsshubEnabled = isRssHubEnabled(env);
  const hasLiveCacheOrInjectedFetch = Boolean(env?.CONTENT_BUCKET) || Boolean(options?.fetchImpl);
  const effectiveFetch = options?.fetchImpl ?? fetch;

  const shouldEnrichApplePodcasts =
    hasLiveCacheOrInjectedFetch &&
    (category === "podcasts" || category === "popular" || category === null);
  const shouldEnrichRssHubCatalog =
    rsshubEnabled &&
    hasLiveCacheOrInjectedFetch &&
    (category === "popular" || category === "channels-video" || category === null);

  const [livePodcastsRaw, liveRssHubRoutes] = await Promise.all([
    shouldEnrichApplePodcasts
      ? fetchAppleTopPodcasts(env, resolveStorefrontsForLanguages(langs, category), effectiveFetch)
      : Promise.resolve<FeedDirectoryItemDTO[]>([]),
    shouldEnrichRssHubCatalog
      ? fetchRssHubPopularRoutes(env, effectiveFetch)
      : Promise.resolve<FeedDirectoryItemDTO[]>([]),
  ]);

  // Keep full `category=all` responses well within iOS's 200-item snapshot budget while
  // surfacing the full Top 15 live chart on explicit `category=podcasts` queries.
  let livePodcasts = livePodcastsRaw;
  if (category === null && livePodcastsRaw.length > 0) {
    const perLangCounts = new Map<string, number>();
    livePodcasts = livePodcastsRaw.filter((item) => {
      const count = perLangCounts.get(item.language) || 0;
      if (count >= 4) return false;
      perLangCounts.set(item.language, count + 1);
      return true;
    });
  }

  const allItems = mergeDirectoryItems(DIRECTORY_DATA.items, [livePodcasts, liveRssHubRoutes]);
  const filtered = filterDirectoryItems(allItems, {
    langs,
    category,
    query: queryLower,
    limit,
  });
  const builders = filterRouteBuilders(DIRECTORY_DATA.route_builders, langs, queryLower);
  const starterPacks = hydrateStarterPacks(DIRECTORY_DATA.starter_packs ?? [], allItems, {
    langs,
    query: queryLower,
  });

  const payload: FeedDirectoryResponseDTO = {
    contract_version: FEED_DIRECTORY_CONTRACT_VERSION,
    capabilities: {
      rsshub_enabled: rsshubEnabled,
    },
    available_languages: computeAvailableLanguages(allItems),
    available_categories: computeAvailableCategories(allItems),
    items: filtered,
    route_builders: builders,
    starter_packs: starterPacks,
  };

  return Response.json(payload, {
    status: 200,
    headers: {
      "Cache-Control": "public, max-age=300",
      "X-Request-Id": requestId,
    },
  });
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
  // Bare domain or host/path without whitespace (e.g. `sspai.com`, `youtube.com/@3blue1brown`, `t.me/durov`)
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

  const siteLabel = typeof domainEntry._name === "string" && domainEntry._name.trim() ? domainEntry._name.trim() : apex2;
  const ruleLists = [
    ...(Array.isArray(domainEntry[sub2]) ? [domainEntry[sub2]] : []),
    ...(sub2 !== "." && Array.isArray(domainEntry["."]) ? [domainEntry["."]] : []),
  ];

  for (const list of ruleLists) {
    for (const rule of list) {
      if (!rule || typeof rule.target !== "string" || !Array.isArray(rule.source)) continue;
      // Match single-rule helper by testing a synthetic 1-rule map so we reuse the exact matcher.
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
    discovered_via: discoveredVia,
  };
}

/**
 * `POST /v1/feeds/resolve` — Unified auto-classifying feed resolver (`rsshub://` | URL | keyword).
 */
export async function handleFeedResolvePost(
  request: Request,
  env?: FeedDirectoryEnv
): Promise<Response> {
  const requestId = resolveSafeRequestId(request);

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

  const pushCandidate = (candidate: FeedResolveCandidateDTO) => {
    const key = candidate.feed_url.toLowerCase();
    if (seenFeedUrls.has(key)) return;
    seenFeedUrls.add(key);
    candidates.push(candidate);
  };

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

    const existingDirectoryMatch = DIRECTORY_DATA.items.find(
      (item) => item.feed_url.toLowerCase() === parsedRoute.canonicalUrl.toLowerCase()
    );
    if (existingDirectoryMatch) {
      pushCandidate(directoryItemToCandidate(existingDirectoryMatch, "directory"));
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
      candidates,
      route_builders: filterRouteBuilders(DIRECTORY_DATA.route_builders, langs, parsedRoute.namespace),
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
    const targetDomain = parsedUrl.hostname.toLowerCase().replace(/^www\./, "");

    // 2a. Curated SSOT matches for the same domain (surfaces curated RSSHub upgrades like sspai.com -> rsshub://sspai/index)
    for (const item of DIRECTORY_DATA.items) {
      const itemDomain = item.site_domain.toLowerCase().replace(/^www\./, "");
      if (itemDomain === targetDomain || targetDomain.endsWith(`.${itemDomain}`)) {
        pushCandidate(directoryItemToCandidate(item, "directory"));
      }
    }

    // 2b. Protocol-level routes (YouTube @handle, GitHub repo/trending, Telegram, Bilibili, Reddit, Substack)
    for (const proto of matchProtocolRssHubRoutes(normalizedUrl)) {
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

    // 2c. R2-cached Radar rules (only when RSSHub transport is configured)
    if (rsshubEnabled) {
      try {
        const rules = await loadRssHubRadarRules(env);
        if (rules) {
          for (const radarMatch of matchAllRadarRoutesForUrl(rules, normalizedUrl)) {
            const parsedRoute = parseSafeRssHubUrl(radarMatch.canonicalUrl);
            if (!parsedRoute) continue;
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

    // 2d. Direct HTTP probe (direct feed parse OR HTML `<link rel="alternate">` discovery)
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), RESOLVE_FETCH_TIMEOUT_MS);
    try {
      const resp = await fetch(normalizedUrl, {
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
        const rawText = (await resp.text()).slice(0, RESOLVE_MAX_HTML_BYTES);
        const directFeed = parseCanonicalFeed(rawText, finalUrl, { contentType, maxEntries: 3 });
        if (directFeed && (directFeed.entries.length > 0 || directFeed.title)) {
          const siteUrl = directFeed.site_url || new URL(finalUrl).origin;
          const siteDomain = new URL(siteUrl).hostname.toLowerCase().replace(/^www\./, "");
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
      // Network probe failed; return any directory/protocol/radar candidates already gathered.
    } finally {
      clearTimeout(timer);
    }

    const payload: FeedResolveResponseDTO = {
      contract_version: FEED_DIRECTORY_CONTRACT_VERSION,
      query_kind: "url",
      candidates,
      route_builders: filterRouteBuilders(DIRECTORY_DATA.route_builders, langs, targetDomain),
    };
    return Response.json(payload, {
      status: 200,
      headers: { "Cache-Control": "private, no-store", "X-Request-Id": requestId },
    });
  }

  // 3. Keyword search across SSOT directory + platform route builders
  const queryLower = rawInput.toLowerCase();
  const langSet = langs ? new Set(langs.map((l) => l.toLowerCase())) : null;
  const matchedAll = DIRECTORY_DATA.items.filter((item) => matchesSearchQuery(item, queryLower));

  // Prioritize selected languages first (interleaved fairly), then cross-language matches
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

  for (const item of [...preferredLangMatches, ...otherLangMatches].slice(0, 30)) {
    pushCandidate(directoryItemToCandidate(item, "directory"));
  }

  const matchedBuilders = filterRouteBuilders(DIRECTORY_DATA.route_builders, null, queryLower);
  const payload: FeedResolveResponseDTO = {
    contract_version: FEED_DIRECTORY_CONTRACT_VERSION,
    query_kind: "keyword",
    candidates,
    route_builders: matchedBuilders,
  };

  return Response.json(payload, {
    status: 200,
    headers: { "Cache-Control": "private, no-store", "X-Request-Id": requestId },
  });
}
