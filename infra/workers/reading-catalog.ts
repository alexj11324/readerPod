import { discoverOwnerPaywallHeld, discoverOwnerPaywallUrl } from "./discover-owner-paywall";
import {
  fetchDjangoWithCapacityFallback,
  getDjangoContainerStub,
  isUpstreamTimeoutError,
  selectWorkflowDjangoContainerPool,
} from "./django-container";
import {
  CURATED_DISCOVER_SOURCES, isNonEssayDiscoverCandidate, mergeDiscoverSourceDirectories,
  normalizeDiscoverDirectoryFeedKey, slugify, sourceStateDigestWithFeedKey,
  type DiscoverCatalogArticle, type DiscoverEnv, type DiscoverCatalogSnapshot,
} from "./discover";
import { fetchDiscoverCatalogSourceDirectoryWithPolicy, itemPayload } from "./discover-catalog-sync";
import type { DiscoverOperatingPolicy } from "./discover-operating-policy";
import { DISCOVER_CATALOG_R2_KEY, discoverCatalogWitnessKey } from "./discover-metadata";
import { isBlocklistedDomain } from "./extract";
import { cachedRssOnlyOrigins, firstPartyArticle, publicArticleUrl, reviewedArticle, isAcceptedReading, chartEpisode, READING_TTL, type DiscoverRequestProofCache } from "./public-reading";
import { matchesCatalogJevEvidence } from "./jev";
import { streamCatalogSnapshot } from "./r2-catalog-stream";
import { publisherHost, rssOnly, rssOnlyItem, rssOnlyOrigins } from "./rss-only";
import { READING_VERIFY_INTERNAL_ORIGIN, READING_VERIFY_TRACE, observeReadingVerify } from "./reading-verify-observation";

export type CatalogLane = "recent" | "priority" | "archive";
export type HistoryCursors = Record<Exclude<CatalogLane, "recent">, string>;

export interface PublicCatalogRow {
  id: string;
  source_id: string;
  canonical_url: string;
  title: string;
  summary: string;
  source_name: string;
  source_domain: string;
  author_name: string;
  published_at: string | null;
  discovered_at: string;
  topics: string[];
  reading_time_minutes: number;
  cover_image_url: string | null;
  detected_language: string;
}

export interface PublicPage {
  items: PublicCatalogRow[];
  next_cursor: string;
  scanned: number;
}

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/;
// This predicate considers metadata only. It must never grant body acquisition.
export function canConsiderDiscoverMetadata(
  item: DiscoverCatalogArticle,
  env: DiscoverEnv,
  policy?: ReadonlySet<string>,
) {
  if (!item.source_domain || !item.title?.trim() || item.content_kind !== "article" ||
      !publicArticleUrl(item.canonical_url) || discoverOwnerPaywallHeld(item.source_domain, policy) ||
      discoverOwnerPaywallUrl(item.canonical_url, policy) ||
      isBlocklistedDomain(item.canonical_url, env.EXTRACTION_DOMAIN_BLOCKLIST, env.EXTRACTION_BLOCKLIST_EXTRA) ||
      isNonEssayDiscoverCandidate(item) || item.jev_triage_action === "suppress_from_discover") return false;
  return firstPartyArticle(item.canonical_url, item.source_domain) || reviewedArticle(item.canonical_url);
}

export function canReadLink(item: DiscoverCatalogArticle, env: DiscoverEnv) {
  return canConsiderDiscoverMetadata(item, env);
}

type ActiveReadingSources = ((item: DiscoverCatalogArticle, directOnly?: boolean) => boolean) & {
  ordinaryRecommendationHosts?: readonly string[];
  operatingPolicy?: DiscoverOperatingPolicy;
};

// Daily feeds can have different database aliases. An inactive directory row
// always wins. A curator cannot authorize a new host by describing it as its own.
export async function activeReadingSources(
  env: DiscoverEnv, publicationFacts?: ReadonlySet<string>,
  purpose?: "acquisition", policy?: ReadonlySet<string>,
  allowTransientServerRetry = false,
): Promise<ActiveReadingSources | null> {
  const { sources: rows, operatingPolicy } = await fetchDiscoverCatalogSourceDirectoryWithPolicy(
    env, "current", purpose, allowTransientServerRetry,
  );
  if (!rows.length) return null;
  const facts = publicationFacts ?? await rssOnlyOrigins(env.CONTENT_BUCKET);
  const feedKeyCache = new Map<string, string>();
  const cachedFeedKey = (rawUrl: string): string => {
    let cached = feedKeyCache.get(rawUrl);
    if (cached === undefined) {
      cached = normalizeDiscoverDirectoryFeedKey(rawUrl);
      feedKeyCache.set(rawUrl, cached);
    }
    return cached;
  };
  const current = new Map<string, boolean>();
  for (const row of rows) {
    const key = cachedFeedKey(row.feed_url);
    current.set(key, current.get(key) !== false && row.is_active === true && row.is_withdrawn === false);
  }
  const sources = mergeDiscoverSourceDirectories(CURATED_DISCOVER_SOURCES, rows)
    .filter(s => s.sourceCategory !== "substack" && !discoverOwnerPaywallHeld(s.domain, policy) &&
      !discoverOwnerPaywallUrl(s.feedUrl, policy) && s.isActive === true && current.get(cachedFeedKey(s.feedUrl)));
  const byKey = new Map<string, typeof sources>();
  for (const s of sources) {
    const key = `${s.slug}\0${sourceStateDigestWithFeedKey(s, cachedFeedKey(s.feedUrl))}`;
    let matched = byKey.get(key);
    if (!matched) {
      matched = [];
      byKey.set(key, matched);
    }
    matched.push(s);
  }
  const activePublisherDomains = new Set<string>();
  for (const s of sources) {
    if (
      !s.isLinkAggregator &&
      s.domain &&
      !isBlocklistedDomain(s.domain, env.EXTRACTION_DOMAIN_BLOCKLIST, env.EXTRACTION_BLOCKLIST_EXTRA) &&
      !rssOnly(s.domain, facts)
    ) {
      activePublisherDomains.add(s.domain.trim().toLowerCase().replace(/^www\./, ""));
    }
  }
  const matchesActivePublisher = (url: string): boolean => {
    if (
      discoverOwnerPaywallUrl(url, policy) ||
      isBlocklistedDomain(url, env.EXTRACTION_DOMAIN_BLOCKLIST, env.EXTRACTION_BLOCKLIST_EXTRA) ||
      rssOnly(url, facts)
    ) {
      return false;
    }
    const host = publisherHost(url);
    if (host && activePublisherDomains.has(host) && firstPartyArticle(url, host)) return true;
    for (const domain of activePublisherDomains) {
      if (firstPartyArticle(url, domain)) return true;
    }
    return false;
  };
  const allows: ActiveReadingSources = (item: DiscoverCatalogArticle, directOnly = false) => {
    if (rssOnlyItem(item, facts)) return false;
    // The same label or host can designate a replacement feed. A stale
    // selection cannot acquire, authorize recovery or survive withdrawal.
    const matched = byKey.get(`${item.source_slug}\0${item.daily_feed_key}`);
    if (!matched) return false;
    return matched.some(s => {
      if (item.content_kind === "podcast_episode") {
        return s.adapter === "apple_podcasts_episodes" && s.kind === "podcast" &&
          s.domain === item.source_domain && chartEpisode(item);
      }
      if (s.domain === item.source_domain && (firstPartyArticle(item.canonical_url, s.domain) ||
          reviewedArticle(item.canonical_url))) return true;
      return !directOnly && s.isLinkAggregator &&
        (matchesActivePublisher(item.canonical_url) || reviewedArticle(item.canonical_url));
    });
  };
  allows.ordinaryRecommendationHosts = sources
    .filter(s => s.sourceCategory === "traditional_media" && !s.isLinkAggregator).map(s => s.domain);
  allows.operatingPolicy = operatingPolicy;
  return allows;
}

export const SERVING_ACTIVE_SOURCES_TTL_MS = 60_000;

interface CachedServingActiveSources {
  loadedAt: number;
  factsSignature: string;
  backendKey: string;
  check: ActiveReadingSources;
}

let servingActiveSourcesCache = new WeakMap<object, CachedServingActiveSources>();
let servingActiveSourcesNoBucket: CachedServingActiveSources | null = null;

export function invalidateServingActiveReadingSourcesCache(env?: Pick<DiscoverEnv, "CONTENT_BUCKET">): void {
  if (env?.CONTENT_BUCKET) {
    servingActiveSourcesCache.delete(env.CONTENT_BUCKET);
  } else {
    servingActiveSourcesCache = new WeakMap();
  }
  servingActiveSourcesNoBucket = null;
}

/**
 * Serving-path podcast chart authority lookup. Uses `purpose="acquisition"` to skip full
 * author-enriched Django directory hydration and caches positive validated checks in isolate
 * memory for 60s so Discover Home / Section requests never trigger redundant slow Django
 * directory queries on every load. Outages/empty results are never cached (fail closed).
 */
export async function cachedServingActiveReadingSources(
  env: DiscoverEnv,
  publicationFacts?: ReadonlySet<string>,
): Promise<ActiveReadingSources | null> {
  const facts = publicationFacts ?? await rssOnlyOrigins(env.CONTENT_BUCKET);
  const factsSignature = [...facts].sort().join(",");
  const backendKey = (env.BACKEND_ORIGIN || "").trim().replace(/\/+$/, "") || (env.DJANGO_BACKEND ? "container" : "");
  const now = Date.now();
  const cached = env.CONTENT_BUCKET
    ? servingActiveSourcesCache.get(env.CONTENT_BUCKET)
    : servingActiveSourcesNoBucket;
  if (
    cached &&
    cached.factsSignature === factsSignature &&
    cached.backendKey === backendKey &&
    now >= cached.loadedAt &&
    now - cached.loadedAt < SERVING_ACTIVE_SOURCES_TTL_MS
  ) {
    return cached.check;
  }
  const fresh = await activeReadingSources(env, facts, "acquisition");
  if (!fresh) return null;
  const entry: CachedServingActiveSources = {
    loadedAt: Date.now(),
    factsSignature,
    backendKey,
    check: fresh,
  };
  if (env.CONTENT_BUCKET) {
    servingActiveSourcesCache.set(env.CONTENT_BUCKET, entry);
  } else {
    servingActiveSourcesNoBucket = entry;
  }
  return fresh;
}

export async function postReadingCatalog(
  env: DiscoverEnv, route: "author-arrivals" | "reading-candidates" | "upsert-batch", body: object,
  traceServingVerify = false,
) {
  const secret = (env.WORKER_SHARED_SECRET || env.INTERNAL_WORKER_SECRET || "").trim();
  if (!secret || (!env.BACKEND_ORIGIN && !env.DJANGO_BACKEND)) throw new Error("reading_directory_not_configured");
  const path = "/v1/discover/catalog/" + route;
  const headers: Record<string, string> = { "Content-Type": "application/json", "X-Worker-Secret": secret };
  const trace = route === "reading-candidates" && traceServingVerify
    ? crypto.randomUUID().replaceAll("-", "")
    : "";
  if (trace) headers[READING_VERIFY_TRACE] = trace;
  const timeoutMs = route === "upsert-batch" ? 60_000 : 25_000;
  const encodedBody = JSON.stringify(body);
  const makeInit = (): RequestInit => ({
    method: "POST",
    redirect: "manual",
    signal: AbortSignal.timeout(timeoutMs),
    headers,
    body: encodedBody,
  });
  if (env.BACKEND_ORIGIN) return fetch(env.BACKEND_ORIGIN.replace(/\/+$/, "") + path, makeInit());
  const { primaryInstance, fallbackInstance } = selectWorkflowDjangoContainerPool(env);
  const makeContainerRequest = () => new Request(READING_VERIFY_INTERNAL_ORIGIN + path, makeInit());
  const dispatch = () =>
    fetchDjangoWithCapacityFallback({
      primaryInstance,
      fallbackInstance,
      makeRequest: makeContainerRequest,
      makeFallbackRequest: makeContainerRequest,
      getStub: (name) => getDjangoContainerStub(env.DJANGO_BACKEND!, name),
      allowIdempotentTransientProxyFallback: true,
      isTimeoutError: isUpstreamTimeoutError,
    });
  if (!trace) return dispatch();
  return observeReadingVerify(
    trace,
    "worker",
    new Request(READING_VERIFY_INTERNAL_ORIGIN + path, makeInit()),
    dispatch,
  );
}

async function readPage(env: DiscoverEnv, request:
  { lane: CatalogLane; cursor: string; limit: number; purpose?: "metadata" }
  | { lane: "verify"; ids: string[]; purpose?: "metadata" },
  facts: ReadonlySet<string>, traceServingVerify = false): Promise<PublicPage> {
  // Exclude common hosts before the database LIMIT. The complete admission
  // check below remains authoritative even if the bounded hint list fills up.
  const exclude_domains = [...facts].slice(0, 100);
  const response = await postReadingCatalog(
    env, "reading-candidates", { ...request, exclude_domains }, request.lane === "verify" && traceServingVerify,
  );
  if (!response.ok) throw new Error("reading_catalog_http_" + response.status);
  if (request.lane === "verify") {
    // Never use stale or redirected verification as a current receipt.
    const status = response.headers.get("CF-Cache-Status")?.trim().toUpperCase();
    if (response.status !== 200 || response.redirected || response.headers.has("Age") ||
        response.headers.has("X-Cache") || response.headers.has("Warning") ||
        (status && !["BYPASS", "DYNAMIC", "MISS", "NONE"].includes(status))) {
      throw new Error("invalid_reading_catalog_verification");
    }
  }
  const page = (await response.json()) as PublicPage;
  const max = request.lane === "verify" ? request.ids.length : request.limit;
  if (!Array.isArray(page?.items) || page.items.length > max || !Number.isInteger(page.scanned) ||
      page.scanned > max || page.scanned < page.items.length || typeof page.next_cursor !== "string" ||
      (page.next_cursor && (!UUID.test(page.next_cursor) || request.lane === "verify" || request.lane === "recent" ||
        page.next_cursor <= request.cursor || !page.scanned)) ||
      page.items.some(r => !UUID.test(r.id) || !UUID.test(r.source_id) || !r.source_name || !r.title ||
        !Array.isArray(r.topics) || !r.source_domain || typeof r.summary !== "string")) {
    throw new Error("invalid_reading_catalog_page");
  }
  if (request.lane === "verify") {
    const expected = new Set(request.ids);
    if (page.items.some(row => !expected.delete(row.id))) throw new Error("unbound_review_row");
  }
  return page;
}

function fromRow(r: PublicCatalogRow, lane: CatalogLane): DiscoverCatalogArticle {
  return {
    id: r.id, canonical_url: r.canonical_url, acquisition_lane: lane, catalog_source_id: r.source_id,
    source_slug: "catalog-" + r.source_id, source_name: r.source_name, source_domain: r.source_domain,
    title: r.title, summary: r.summary, author_name: r.author_name || "", author_slug: slugify(r.author_name || ""),
    published_at: r.published_at, discovered_at: r.discovered_at, topics: r.topics,
    reading_time_minutes: r.reading_time_minutes, word_count: 0, detected_language: r.detected_language,
    cover_image_url: r.cover_image_url, content_kind: "article", rights_state: "metadata_only",
    quality_weight: 0.88,
  };
}

// Re-read today's metadata and source before spending any classification
// allowance. An inventory row alone is neither candidacy nor a body grant.
export async function currentReviewRows(env: DiscoverEnv, ids: string[]) {
  const facts = await rssOnlyOrigins(env.CONTENT_BUCKET);
  const page = await readPage(env, {lane:"verify", ids, purpose:"metadata"}, facts);
  return page.items.map(row => fromRow(row, row.published_at &&
    Date.now() - Date.parse(row.published_at) < 7 * 86400_000 ? "recent" : "archive"))
    .filter(item => !rssOnlyItem(item, facts) && canConsiderDiscoverMetadata(item, env) &&
      firstPartyArticle(item.canonical_url, item.source_domain));
}

export async function scanCatalog(
  env: DiscoverEnv, lane: CatalogLane, from: HistoryCursors, limit: number,
) {
  const facts = await rssOnlyOrigins(env.CONTENT_BUCKET);
  const cursor = lane === "recent" ? "" : from[lane];
  const page = await readPage(env, { lane, cursor, limit, purpose: "metadata" }, facts);
  return {
    scanned: page.scanned, next: page.next_cursor,
    items: page.items.map(row => fromRow(row, lane)).filter(item => !rssOnlyItem(item, facts) && canConsiderDiscoverMetadata(item, env) &&
      firstPartyArticle(item.canonical_url, item.source_domain)),
  };
}

// Per acquire() only. Never cache an authorization decision: an unchanged
// raw catalog says nothing about current enrollment, denials or eligibility.
type CatalogPin = { prior?: {
  version: string; etag: string; size: number; snapshot: DiscoverCatalogSnapshot; wantedUrls?: ReadonlySet<string>;
} };

function catalogPinCoversWanted(
  pinnedUrls: ReadonlySet<string> | undefined,
  wantedUrls: ReadonlySet<string> | undefined,
): boolean {
  if (!pinnedUrls) return true;
  if (!wantedUrls) return false;
  for (const url of wantedUrls) {
    if (!pinnedUrls.has(url)) return false;
  }
  return true;
}

// R2's range metadata can describe a full read even when no range was requested.
// Only accept an explicit range if it covers precisely the entire object.
function coversCatalog(value: R2Object, expectedKey: string = DISCOVER_CATALOG_R2_KEY) {
  const range = value.range;
  return range === undefined || (typeof value.size === "number" && Number.isSafeInteger(value.size) && value.size > 0 &&
    value.key === expectedKey && typeof range === "object" &&
    // Native workerd defines the optional suffix field even on an absolute
    // range. Only undefined means omitted; null, zero and every value fail.
    range !== null && !Array.isArray(range) && (!("suffix" in range) || range.suffix === undefined) &&
    "offset" in range && range.offset === 0 &&
    "length" in range && range.length === value.size);
}

function strongCatalogObject(
  value: R2Object,
  expectedKey: string = DISCOVER_CATALOG_R2_KEY,
): value is R2Object & { version: string; etag: string; size: number } {
  return value.key === expectedKey && coversCatalog(value, expectedKey) &&
    typeof value.version === "string" && !!value.version.trim() &&
    typeof value.etag === "string" && /^[a-f0-9]{32}(?:-[1-9][0-9]{0,4})?$/i.test(value.etag) &&
    value.httpEtag === '"' + value.etag + '"' && typeof value.size === "number" && Number.isSafeInteger(value.size) && value.size > 0;
}

export function acquisitionEvidence(env: DiscoverEnv, day: string, item: DiscoverCatalogArticle) {
  const pin: CatalogPin = {};
  return async () => (await verifyArticles(env, day, [item], undefined, pin, false, undefined, "acquisition"))
    .has(item.canonical_url);
}

export async function readDailyCatalog(env: DiscoverEnv, day: string) {
  return readCatalogEvidence(env, day);
}

async function parseCatalogObject(
  object: R2ObjectBody | R2Object | null | undefined,
  expectedKey: string,
  prior?: CatalogPin["prior"],
  wantedUrls?: ReadonlySet<string>,
): Promise<{ snapshot: DiscoverCatalogSnapshot; hasAnyItems: boolean } | undefined> {
  if (object && "json" in object && typeof object.json === "function") {
    if ((object.range !== undefined || object.key) && object.key !== expectedKey) {
      throw new Error("invalid_catalog_object", { cause: "key" });
    }
    if (!coversCatalog(object, expectedKey)) throw new Error("invalid_catalog_object", { cause: "range" });
    if (wantedUrls && typeof (object as { body?: { getReader?: unknown } }).body?.getReader === "function") {
      const matchedItems: DiscoverCatalogArticle[] = [];
      const streamed = await streamCatalogSnapshot<DiscoverCatalogArticle, DiscoverCatalogSnapshot>(object, {
        expectedKey,
        verifyByteLength: object.range !== undefined ? object.size : undefined,
        onItem: (item) => {
          if (item && typeof item.canonical_url === "string" && wantedUrls.has(item.canonical_url)) {
            matchedItems.push(item);
          }
        },
      });
      if (!streamed.header) throw new Error("invalid_catalog_object");
      const snapshot: DiscoverCatalogSnapshot = { ...streamed.header, items: matchedItems };
      return { snapshot, hasAnyItems: streamed.totalItems > 0 };
    }
    if (object.range !== undefined) {
      // Check the received length independently of the reported coverage.
      const bytes = await object.arrayBuffer();
      if (bytes.byteLength !== object.size) throw new Error("invalid_catalog_object", { cause: "bytes" });
      const snapshot = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes)) as DiscoverCatalogSnapshot;
      return { snapshot, hasAnyItems: Boolean(snapshot?.items?.length) };
    }
    const snapshot = await object.json<DiscoverCatalogSnapshot>();
    return snapshot ? { snapshot, hasAnyItems: Boolean(snapshot?.items?.length) } : undefined;
  }
  if (prior && object && !("body" in object && object.body != null) &&
      strongCatalogObject(object, expectedKey) && prior.version === object.version &&
      prior.etag === object.etag && prior.size === object.size) {
    return { snapshot: prior.snapshot, hasAnyItems: true };
  }
  return undefined;
}

async function readCatalogEvidence(
  env: DiscoverEnv,
  day: string,
  pin?: CatalogPin,
  options?: { preferWitness?: boolean; wantedUrls?: ReadonlySet<string> },
) {
  const prior = pin?.prior && catalogPinCoversWanted(pin.prior.wantedUrls, options?.wantedUrls)
    ? pin.prior
    : undefined;
  if (pin) pin.prior = undefined;
  const bucket = env.CONTENT_BUCKET;

  // On serving paths (no ETag pin), prefer the immutable per-day catalog witness
  // so 05:00 UTC rollover of `discover/catalog_v1.json` never causes date-skew 503s.
  if (options?.preferWitness && !pin && bucket && /^\d{4}-\d{2}-\d{2}$/.test(day)) {
    const witnessKey = discoverCatalogWitnessKey(day);
    const witnessObj = await bucket.get(witnessKey).catch(() => null);
    if (witnessObj) {
      const witnessParsed = await parseCatalogObject(witnessObj, witnessKey, undefined, options?.wantedUrls);
      assertCurrentCatalog(witnessParsed?.snapshot, day, witnessParsed?.hasAnyItems);
      return witnessParsed.snapshot;
    }
  }

  const object = prior
    ? await bucket?.get(DISCOVER_CATALOG_R2_KEY, { onlyIf: { etagDoesNotMatch: prior.etag } })
    : await bucket?.get(DISCOVER_CATALOG_R2_KEY);
  // R2 returns metadata, not an HTTP 304 response, when a precondition fails.
  // The raw ETag alone is insufficient: require the very same upload.
  const parsed = await parseCatalogObject(object, DISCOVER_CATALOG_R2_KEY, prior, options?.wantedUrls);
  assertCurrentCatalog(parsed?.snapshot, day, parsed?.hasAnyItems);
  const snapshot = parsed.snapshot;
  if (pin && object && strongCatalogObject(object, DISCOVER_CATALOG_R2_KEY)) {
    pin.prior = {
      version: object.version,
      etag: object.etag,
      size: object.size,
      snapshot,
      ...(options?.wantedUrls ? { wantedUrls: new Set(options.wantedUrls) } : {}),
    };
  }
  return snapshot;
}

function assertCurrentCatalog(
  snapshot: DiscoverCatalogSnapshot | undefined,
  day: string,
  hasAnyItems?: boolean,
): asserts snapshot is DiscoverCatalogSnapshot {
  const age = Date.now() - Date.parse(snapshot?.run_completed_at || "");
  const nonEmpty = hasAnyItems ?? Boolean(snapshot?.items?.length);
  if (!snapshot || !nonEmpty || snapshot.daily_run_date !== day || !(age >= 0 && age < READING_TTL)) {
    throw new Error("reading_catalog_not_current");
  }
}

// Only candidates awaiting first publication can enter this check.
export async function revalidateArticles(
  env: DiscoverEnv, day: string, articles: DiscoverCatalogArticle[],
  directory?: Awaited<ReturnType<typeof activeReadingSources>>, traceServingVerify = false,
  requestCache?: DiscoverRequestProofCache,
  publicationFacts?: ReadonlySet<string>,
) {
  return verifyArticles(env, day, articles, directory, undefined, traceServingVerify, undefined, undefined, requestCache, publicationFacts);
}

// The caller already read and validated this day's snapshot in this Worker
// invocation. Reuse read inputs, not decisions. Candidate and carried tuples
// are still evaluated independently and withdrawal remains a separate check.
export function publicationReadingEvidence(env: DiscoverEnv, day: string, snapshot: DiscoverCatalogSnapshot) {
  let currentFacts: ReturnType<typeof rssOnlyOrigins> | undefined;
  let currentDirectory: ReturnType<typeof activeReadingSources> | undefined;
  const facts = () => currentFacts ??= rssOnlyOrigins(env.CONTENT_BUCKET);
  const directory = () => currentDirectory ??= facts().then(facts => activeReadingSources(env, facts));
  let byUrl: Map<string, DiscoverCatalogArticle> | undefined;
  const current = () => {
    assertCurrentCatalog(snapshot, day);
    return byUrl ??= new Map(snapshot.items.map(item => [item.canonical_url, item]));
  };
  const evidence = { current, facts, directory };
  return {
    directory, verify: (items: DiscoverCatalogArticle[]) =>
      verifyArticles(env, day, items, undefined, undefined, false, evidence),
  };
}

function cachedRssOnlyFacts(env: DiscoverEnv, requestCache?: DiscoverRequestProofCache) {
  return cachedRssOnlyOrigins(env.CONTENT_BUCKET, requestCache);
}

function cachedDailyCatalogEvidence(
  env: DiscoverEnv,
  day: string,
  requestCache?: DiscoverRequestProofCache,
  pin?: CatalogPin,
  wantedUrls?: ReadonlySet<string>,
) {
  if (pin) return readCatalogEvidence(env, day, pin, { wantedUrls });
  if (!requestCache) return readCatalogEvidence(env, day, undefined, { preferWitness: true, wantedUrls });
  const existing = requestCache.dailyCatalog.get(day);
  if (existing) return existing;
  const pending = readCatalogEvidence(env, day, undefined, { preferWitness: true }).catch(error => {
    if (requestCache.dailyCatalog.get(day) === pending) requestCache.dailyCatalog.delete(day);
    throw error;
  });
  requestCache.dailyCatalog.set(day, pending);
  return pending;
}

async function verifyArticles(
  env: DiscoverEnv, day: string, articles: DiscoverCatalogArticle[],
  directory?: Awaited<ReturnType<typeof activeReadingSources>>, pin?: CatalogPin, traceServingVerify = false,
  publication?: {
    current: () => ReadonlyMap<string, DiscoverCatalogArticle>;
    facts: () => ReturnType<typeof rssOnlyOrigins>;
    directory: () => ReturnType<typeof activeReadingSources>;
  }, purpose?: "acquisition",
  requestCache?: DiscoverRequestProofCache,
  publicationFacts?: ReadonlySet<string>,
) {
  const valid = new Set<string>();
  if (!articles.length) return valid;
  const facts = publicationFacts ?? await (publication?.facts() ?? cachedRssOnlyFacts(env, requestCache));
  const candidates = articles.filter(i => !rssOnlyItem(i, facts));
  const imported = candidates.filter(x => x.catalog_source_id);
  if (imported.length !== candidates.length) {
    const wantedUrls = !publication && !requestCache
      ? new Set(
          candidates
            .filter((item) => !item.catalog_source_id)
            .map((item) => item.canonical_url),
        )
      : undefined;
    const snapshot = publication
      ? undefined
      : await cachedDailyCatalogEvidence(env, day, requestCache, pin, wantedUrls);
    const active = directory === undefined
      ? await (publication?.directory() ?? activeReadingSources(env, facts, purpose, undefined, purpose === "acquisition"))
      : directory;
    if (!active) throw new Error("reading_sources_unavailable");
    const current = publication?.current() ?? new Map(snapshot!.items.map(i => [i.canonical_url, i]));
    const pendingDaily: Array<{ item: DiscoverCatalogArticle; latest: DiscoverCatalogArticle }> = [];
    for (const item of candidates) {
      if (item.catalog_source_id || !canReadLink(item, env) || !active(item)) continue;
      const latest = current.get(item.canonical_url);
      if (!latest && item.carried_from) valid.add(item.canonical_url);
      if (latest && canReadLink(latest, env) && isAcceptedReading(latest) &&
          latest.daily_feed_key === item.daily_feed_key &&
          latest.source_slug === item.source_slug && latest.source_domain === item.source_domain &&
          latest.jev_intel_version === item.jev_intel_version && latest.jev_assessed_at === item.jev_assessed_at &&
          latest.jev_composite_score === item.jev_composite_score && latest.jev_standalone_prob === item.jev_standalone_prob &&
          latest.jev_evidence_hash === item.jev_evidence_hash) {
        pendingDaily.push({ item, latest });
      }
    }
    if (pendingDaily.length) {
      const matched = await Promise.all(pendingDaily.map(({ latest, item }) => matchesCatalogJevEvidence(latest, item)));
      for (let i = 0; i < pendingDaily.length; i += 1) {
        if (matched[i]) valid.add(pendingDaily[i].item.canonical_url);
      }
    }
  }
  for (let i = 0; i < imported.length; i += 200) {
    const group = imported.slice(i, i + 200);
    const page = await readPage(env, { lane: "verify", ids: group.map(x => x.id) }, facts, traceServingVerify);
    const byId = new Map(page.items.map(row => [row.id, row]));
    const pendingImported: Array<{ item: DiscoverCatalogArticle; current: DiscoverCatalogArticle }> = [];
    for (const item of group) {
      const row = byId.get(item.id);
      if (!row || row.source_id !== item.catalog_source_id || row.canonical_url !== item.canonical_url) continue;
      const current = fromRow(row, "archive");
      if (canReadLink(current, env) && firstPartyArticle(row.canonical_url, row.source_domain)) {
        pendingImported.push({ item, current });
      }
    }
    if (pendingImported.length) {
      const matched = await Promise.all(pendingImported.map(({ current, item }) => matchesCatalogJevEvidence(current, item)));
      for (let j = 0; j < pendingImported.length; j += 1) {
        if (matched[j]) valid.add(pendingImported[j].item.canonical_url);
      }
    }
  }
  return valid;
}

export async function syncReadingDecisions(env: DiscoverEnv, day: string, offset: number, items: DiscoverCatalogArticle[]) {
  const key = "jev-refresh:reading:" + day + ":" + offset;
  const response = await postReadingCatalog(env, "upsert-batch", {
    sync_key: key, run_date: day, sources: [], items: items.map(itemPayload),
  });
  if (!response.ok) throw new Error("reading_tags_http_" + response.status);
  const ack = (await response.json()) as {
    ok: boolean; sync_key: string; skipped_items: number; items_upserted: number; blocked_items: number;
  };
  if (ack?.ok !== true || ack.sync_key !== key || ack.skipped_items !== 0 ||
      ![ack.items_upserted, ack.blocked_items].every(n => Number.isSafeInteger(n) && n >= 0) ||
      ack.items_upserted + ack.blocked_items !== items.length) throw new Error("reading_tags_incomplete");
  return { accepted: ack.items_upserted, blocked: ack.blocked_items };
}
