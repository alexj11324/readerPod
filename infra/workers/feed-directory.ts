/**
 * ReaderPod Multi-Language Live Feed Directory & Unified Feed Resolver
 * (`GET /v1/feeds/directory`, `POST /v1/feeds/resolve`, `POST /v1/feeds/directory/refresh`)
 *
 * 100% Dynamic Authoritative Architecture (AGENTS.md D6 & D9):
 * - ZERO hardcoded static publication/writer lists and ZERO hardcoded starter-pack `item_ids`.
 * - Pure structural config (`shared/feed-directory-config.json`): 8 generic multi-user platform
 *   `route_builders`, 6 language-agnostic topic `starter_pack_recipes`, and strictly compliant
 *   `official_api` / `MIT` / `CC0-1.0` source manifest.
 * - `GET /v1/feeds/directory` serves live ranked R2 snapshots (`feeds/directory-live/v2.json`),
 *   performing an on-demand live bootstrap on cold deploy (persisting via `ctx.waitUntil`) and
 *   NEVER falling back to hardcoded static publication lists.
 * - Strict content-language isolation: `GET /v1/feeds/directory?langs=...` returns ONLY items,
 *   writers, and dynamically assembled Topic Starter Packs matching the requested `langs`
 *   (omitting any pack with `< 3` live items in `langs` rather than backfilling foreign feeds).
 * - `POST /v1/feeds/resolve` resolves `rsshub://`, URLs/domains (live R2 snapshot + zero-HTTP
 *   `v2-domain-index.json` + protocol routes + Radar rules + direct HTTP probe), and keywords.
 */

import {
  loadRssHubRadarRules,
  matchRssHubRadarRoute,
  resolveRssHubTransport,
  type RssHubRadarRulesMap,
} from "./author-rsshub";
import {
  DIRECTORY_DOMAIN_INDEX_R2_KEY,
  DIRECTORY_LIVE_SCHEMA_VERSION,
  DIRECTORY_LIVE_SNAPSHOT_R2_KEY,
  DIRECTORY_PROBE_STATE_R2_KEY,
  DIRECTORY_REALTIME_REFRESH_MS,
  DIRECTORY_REGISTRY_CACHE_R2_KEY,
  DIRECTORY_REGISTRY_REFRESH_MS,
  FEED_DIRECTORY_CONTRACT_VERSION,
  LANGUAGE_TO_APPLE_STOREFRONT,
  PREFERRED_DIRECTORY_CATEGORIES,
  RSSHUB_SYNC_TIMEOUT_MS,
  STARTER_PACK_ACCENT_TOKENS,
  assembleDynamicStarterPacks,
  buildRankedDirectoryItems,
  canonicalFeedKey,
  compareByAuthority,
  fetchApplePodcastsChartsForStorefront,
  fetchRssHubContainerPopularRoutes,
  filterDirectoryItems,
  getFeedDirectoryConfig,
  interleaveDirectoryItemsByLanguage,
  lookupDomainInIndex,
  matchesSearchQuery,
  normalizeCategorySlug,
  normalizeDomain,
  normalizeLanguageCode,
  parseLanguageFilter,
  readLiveDirectorySnapshot,
  readLiveDomainIndex,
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
  type LocalizedTextMap,
  type PlatformRouteBuilderDTO,
  type StarterPackRecipeConfig,
} from "./directory-sync";
import { discoverAlternateFeedUrlsFromHtml, resolveSafeRequestId } from "./feed-fetch";
import { isSafePublicHttpUrl, parseCanonicalFeed, stripHtmlToPlainText } from "./feed-parser";
import {
  READERPOD_FEED_UA,
  isRssHubUrl,
  matchProtocolRssHubRoutes,
  normalizeRssHubRoutePathToUrl,
  parseSafeRssHubUrl,
  resolveRssHubUpstreamOrigin,
} from "./rsshub-route";

export {
  DIRECTORY_DOMAIN_INDEX_R2_KEY,
  DIRECTORY_LIVE_SCHEMA_VERSION,
  DIRECTORY_LIVE_SNAPSHOT_R2_KEY,
  DIRECTORY_PROBE_STATE_R2_KEY,
  DIRECTORY_REALTIME_REFRESH_MS,
  DIRECTORY_REGISTRY_CACHE_R2_KEY,
  DIRECTORY_REGISTRY_REFRESH_MS,
  FEED_DIRECTORY_CONTRACT_VERSION,
  LANGUAGE_TO_APPLE_STOREFRONT,
  PREFERRED_DIRECTORY_CATEGORIES,
  RSSHUB_SYNC_TIMEOUT_MS,
  STARTER_PACK_ACCENT_TOKENS,
  assembleDynamicStarterPacks,
  compareByAuthority,
  filterDirectoryItems,
  getFeedDirectoryConfig,
  interleaveDirectoryItemsByLanguage,
  normalizeCategorySlug,
  normalizeLanguageCode,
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
  type LocalizedTextMap,
  type PlatformRouteBuilderDTO,
  type StarterPackRecipeConfig,
};

export type FeedDirectoryEnv = DirectorySyncEnv;

export interface HandleFeedDirectoryGetOptions {
  fetchImpl?: FetchLike;
  ctx?: Pick<ExecutionContext, "waitUntil">;
  now?: Date;
}

export interface HandleFeedResolvePostOptions {
  fetchImpl?: FetchLike;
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
const RESOLVE_MAX_HTML_BYTES = 512 * 1024;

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

  const settled = await Promise.allSettled(
    uniqueStorefronts.map((sf) =>
      fetchApplePodcastsChartsForStorefront(sf, { fetchImpl, includeGenres: true })
    )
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
 * Fetches live popular routes from ReaderPod's `RssHubContainer` using real paths
 * (`/api/category/popular`, `/api/category/programming`, `/api/category/new-media`, fallback
 * `/api/namespace`), 15s timeout, explicit stop, and fair dynamic authority scoring.
 */
export async function fetchRssHubPopularRoutes(
  env?: FeedDirectoryEnv,
  fetchImpl: FetchLike = fetch
): Promise<FeedDirectoryItemDTO[]> {
  const candidates = await fetchRssHubContainerPopularRoutes(env, fetchImpl);
  if (candidates.length === 0) return [];
  const { items } = buildRankedDirectoryItems(candidates, {
    schema_version: 1,
    updated_at: new Date().toISOString(),
    entries: {},
  });
  return items;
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

function collectLiveWritersPool(snapshot: LiveDirectorySnapshot): FeedDirectoryItemDTO[] {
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

  for (const writer of snapshot.writers ?? []) {
    add(writer);
  }
  for (const item of snapshot.items ?? []) {
    if (item.source_kind === "writer") {
      add(item);
    }
  }
  return merged;
}

/**
 * `GET /v1/feeds/directory?langs=...&category=...&q=...&limit=...`
 *
 * Reads live R2 snapshot (`feeds/directory-live/v2.json`). On cold start (missing R2 key),
 * dynamically builds a live bootstrap snapshot from authoritative endpoints and persists it
 * via `ctx.waitUntil` — NEVER falling back to static hardcoded publication lists.
 * Enforces strict content-language isolation across `items`, `writers`, and `starter_packs`.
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

  let snapshot = await readLiveDirectorySnapshot(env);
  if (!snapshot) {
    const bootstrap = await syncLiveFeedDirectory(env, {
      mode: "fast_bootstrap",
      fetchImpl: effectiveFetch,
      ctx: options?.ctx,
      now: options?.now,
    });
    snapshot = bootstrap.snapshot;
  }

  const allSnapshotItems = snapshot.items ?? [];
  const filteredItems = filterDirectoryItems(allSnapshotItems, {
    langs,
    category,
    query: queryLower,
    limit,
  });

  const writersPool = collectLiveWritersPool(snapshot);
  const filteredWriters = filterDirectoryItems(writersPool, {
    langs,
    query: queryLower,
    limit,
  });

  const starterPacks = assembleDynamicStarterPacks(
    config.starter_pack_recipes,
    allSnapshotItems,
    {
      langs,
      query: queryLower,
      rsshubEnabled,
    }
  );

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

  const payload: FeedDirectoryResponseDTO = {
    contract_version: FEED_DIRECTORY_CONTRACT_VERSION,
    capabilities: {
      rsshub_enabled: rsshubEnabled,
    },
    available_languages: computeAvailableLanguages(allSnapshotItems),
    available_categories: computeAvailableCategories(langScopedForCategories),
    items: filteredItems,
    writers: filteredWriters,
    route_builders: builders,
    starter_packs: starterPacks,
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

  return Response.json(
    {
      ok: true,
      mode,
      generated_at: result.snapshot.generated_at,
      item_count: result.snapshot.items.length,
      writer_count: result.snapshot.writers.length,
      starter_pack_count: result.snapshot.starter_packs.length,
      domain_index_count: Object.keys(result.domainIndex.domains).length,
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
    discovered_via: discoveredVia,
  };
}

/**
 * `POST /v1/feeds/resolve` — Unified auto-classifying feed resolver (`rsshub://` | URL | keyword).
 * Searches strictly the live R2 snapshot (`v2.json`) and zero-HTTP `v2-domain-index.json`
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

  const pushCandidate = (candidate: FeedResolveCandidateDTO) => {
    const key = canonicalFeedKey(candidate.feed_url);
    if (!key || seenFeedUrls.has(key)) return;
    seenFeedUrls.add(key);
    candidates.push(candidate);
  };

  const [liveSnapshot, domainIndex] = await Promise.all([
    readLiveDirectorySnapshot(env),
    readLiveDomainIndex(env),
  ]);

  const liveSearchPool: FeedDirectoryItemDTO[] = [];
  if (liveSnapshot) {
    const seenLive = new Set<string>();
    for (const item of [...(liveSnapshot.items ?? []), ...(liveSnapshot.writers ?? [])]) {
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
      candidates,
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
      if (itemDomain === targetDomain || targetDomain.endsWith(`.${itemDomain}`)) {
        pushCandidate(directoryItemToCandidate(item, "directory_live"));
      }
    }

    // 2b. Fast zero-HTTP lookup from `v2-domain-index.json` (`kagisearch/smallweb` + open registries)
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
        const rawText = (await resp.text()).slice(0, RESOLVE_MAX_HTML_BYTES);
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
      candidates,
      route_builders: filterRouteBuilders(config.route_builders, langs, targetDomain),
    };
    return Response.json(payload, {
      status: 200,
      headers: { "Cache-Control": "private, no-store", "X-Request-Id": requestId },
    });
  }

  // 3. Keyword search across live R2 snapshot (`items` + `writers`) + `v2-domain-index.json` + platform route builders
  const queryLower = rawInput.toLowerCase();
  const langSet = langs ? new Set(langs.map((l) => l.toLowerCase())) : null;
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

  for (const item of [...preferredLangMatches, ...otherLangMatches].slice(0, 30)) {
    pushCandidate(directoryItemToCandidate(item, "directory_live"));
  }

  // Also match domain index entries when keyword has >= 3 chars (bounded scan)
  if (queryLower.length >= 3 && candidates.length < 30 && domainIndex.size > 0) {
    let addedFromIndex = 0;
    for (const [host, feedUrl] of domainIndex.entries()) {
      if (candidates.length >= 30 || addedFromIndex >= 10) break;
      if (!host.includes(queryLower)) continue;
      if (!isSafePublicHttpUrl(feedUrl)) continue;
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
      addedFromIndex += 1;
    }
  }

  const matchedBuilders = filterRouteBuilders(config.route_builders, null, queryLower);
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
