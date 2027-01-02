import {
  lookupAuthorCardSummariesBatch,
  normalizeAuthorKeySlug,
  normalizeRegistryDomain,
  seedAuthorCardSummariesIntoCache,
  shouldRevalidateIncompleteAuthorRecord,
  type AuthorCardSummary,
  type AuthorCardSummaryLookupResult,
  type AuthorRegistryEnv,
} from "./author-registry";
import type { DiscoverRequestProofCache } from "./public-reading";
import {
  lookupPublisherBrandBatch,
  normalizePublisherBrandRecord,
  normalizePublisherDomain,
  readCachedPublisherBrands,
  seedPublisherBrandsIntoCache,
  type PublisherBrandEnv,
  type PublisherBrandRecord,
} from "./publisher-brand";

export const DISCOVER_CARD_CHROME_KEY = "discover/publication/v1/card-chrome.json";
export const DISCOVER_CARD_CHROME_ABSENT_TTL_MS = 60_000;
export const DISCOVER_CARD_CHROME_MISS_TTL_MS = 30 * 60_000;
export const MAX_CHROME_AUTHORS = 2_500;
export const MAX_CHROME_BRANDS = 1_000;
export const MAX_CHROME_MISSES = 2_000;

export interface PublisherBrandChromeSummary {
  schema_version: 1;
  domain: string;
  site_name: string | null;
  brand_color_hex: string | null;
  brand_color_source: PublisherBrandRecord["brand_color_source"];
  brand_colors: PublisherBrandRecord["brand_colors"];
  logo_light_r2_key: string | null;
  logo_dark_r2_key: string | null;
  logo_light_svg_r2_key: string | null;
  logo_dark_svg_r2_key: string | null;
  symbol_svg_r2_key: string | null;
  icon_r2_key: string | null;
  logo_source: PublisherBrandRecord["logo_source"];
  status: PublisherBrandRecord["status"];
  firecrawl_used: boolean;
  firecrawl_attempted_at: string | null;
  svg_style_verified: boolean;
  updated_at: string;
}

export interface DiscoverCardChromeSnapshot {
  schema_version: 1;
  generated_at: string;
  authors: Record<string, AuthorCardSummary>;
  brands: Record<string, PublisherBrandChromeSummary>;
  author_misses?: Record<string, string>;
  brand_misses?: Record<string, string>;
}

export interface DiscoverCardChromeBackfillDelta {
  authors?: ReadonlyMap<string, AuthorCardSummaryLookupResult>;
  brands?: ReadonlyMap<string, PublisherBrandRecord>;
  checkedBrandDomains?: ReadonlyArray<string>;
}

interface CachedChromeEntry {
  etag: string | null;
  version: string | null;
  size: number;
  snapshot: DiscoverCardChromeSnapshot | null;
  absentUntilMs: number;
}

let chromeCacheByBucket = new WeakMap<R2Bucket, CachedChromeEntry>();
let pendingBackfillByBucket = new WeakMap<R2Bucket, DiscoverCardChromeBackfillDelta>();
let flushingBackfillBuckets = new WeakSet<R2Bucket>();
let queuedWaitUntilBuckets = new WeakSet<R2Bucket>();
let scheduledDeferredTasks = new WeakMap<Array<() => Promise<unknown>>, WeakSet<R2Bucket>>();

export function resetDiscoverCardChromeCacheForTests(): void {
  chromeCacheByBucket = new WeakMap();
  pendingBackfillByBucket = new WeakMap();
  flushingBackfillBuckets = new WeakSet();
  queuedWaitUntilBuckets = new WeakSet();
  scheduledDeferredTasks = new WeakMap();
}

export function projectPublisherBrandChromeSummary(
  record: PublisherBrandRecord
): PublisherBrandChromeSummary {
  return {
    schema_version: 1,
    domain: record.domain,
    site_name: record.site_name ?? null,
    brand_color_hex: record.brand_color_hex ?? null,
    brand_color_source: record.brand_color_source || "none",
    brand_colors: Array.isArray(record.brand_colors) ? record.brand_colors : [],
    logo_light_r2_key: record.logo_light_r2_key ?? null,
    logo_dark_r2_key: record.logo_dark_r2_key ?? null,
    logo_light_svg_r2_key: record.logo_light_svg_r2_key ?? null,
    logo_dark_svg_r2_key: record.logo_dark_svg_r2_key ?? null,
    symbol_svg_r2_key: record.symbol_svg_r2_key ?? null,
    icon_r2_key: record.icon_r2_key ?? null,
    logo_source: record.logo_source || "none",
    status: record.status,
    firecrawl_used: Boolean(record.firecrawl_used),
    firecrawl_attempted_at: record.firecrawl_attempted_at ?? null,
    svg_style_verified: Boolean(record.svg_style_verified),
    updated_at: record.updated_at || new Date().toISOString(),
  };
}

export function inflatePublisherBrandRecordFromChrome(
  domain: string,
  entry: Partial<PublisherBrandChromeSummary>
): PublisherBrandRecord | null {
  return normalizePublisherBrandRecord(domain, entry);
}

function isValidAuthorSummary(value: unknown): value is AuthorCardSummary {
  return (
    Boolean(value) &&
    typeof value === "object" &&
    typeof (value as AuthorCardSummary).author_id === "string" &&
    Boolean((value as AuthorCardSummary).author_id)
  );
}

function parseChromeSnapshot(raw: unknown): DiscoverCardChromeSnapshot | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const obj = raw as Record<string, unknown>;
  if (obj.schema_version !== 1) return null;
  const rawAuthors = obj.authors && typeof obj.authors === "object" && !Array.isArray(obj.authors)
    ? (obj.authors as Record<string, unknown>)
    : {};
  const rawBrands = obj.brands && typeof obj.brands === "object" && !Array.isArray(obj.brands)
    ? (obj.brands as Record<string, unknown>)
    : {};
  const authors: Record<string, AuthorCardSummary> = Object.create(null);
  for (const [k, v] of Object.entries(rawAuthors)) {
    if (isValidAuthorSummary(v)) {
      authors[k] = {
        author_id: v.author_id,
        avatar_r2_key: v.avatar_r2_key ?? null,
        avatar_source_url: v.avatar_source_url ?? null,
        needs_revalidation: Boolean(v.needs_revalidation),
      };
    }
  }
  const brands: Record<string, PublisherBrandChromeSummary> = Object.create(null);
  for (const [k, v] of Object.entries(rawBrands)) {
    if (!v || typeof v !== "object" || Array.isArray(v)) continue;
    const norm = normalizePublisherDomain(k);
    const inflated = norm ? normalizePublisherBrandRecord(norm, v as Partial<PublisherBrandRecord>) : null;
    if (norm && inflated) {
      brands[norm] = projectPublisherBrandChromeSummary(inflated);
    }
  }
  const authorMisses = normalizeMissMap(obj.author_misses);
  const brandMisses = normalizeMissMap(obj.brand_misses);
  return {
    schema_version: 1,
    generated_at: typeof obj.generated_at === "string" ? obj.generated_at : new Date().toISOString(),
    authors,
    brands,
    ...(authorMisses ? { author_misses: authorMisses } : {}),
    ...(brandMisses ? { brand_misses: brandMisses } : {}),
  };
}

function normalizeMissMap(raw: unknown): Record<string, string> | undefined {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined;
  const out: Record<string, string> = Object.create(null);
  let count = 0;
  for (const [k, v] of Object.entries(raw as Record<string, unknown>)) {
    if (typeof v === "string" && k) {
      out[k] = v;
      count += 1;
    }
  }
  return count > 0 ? out : undefined;
}

export function isFreshChromeMiss(iso: string | undefined, nowMs: number): boolean {
  if (!iso) return false;
  const ts = Date.parse(iso);
  return Number.isFinite(ts) && ts <= nowMs && nowMs - ts < DISCOVER_CARD_CHROME_MISS_TTL_MS;
}

export function hasLoadedDiscoverCardChrome(bucket: R2Bucket | undefined): boolean {
  if (!bucket) return false;
  return Boolean(chromeCacheByBucket.get(bucket)?.snapshot);
}

/**
 * Loads `discover/publication/v1/card-chrome.json` using ETag conditional reads and
 * per-request deduplication so author + brand hydration share a single R2 operation.
 */
export async function loadDiscoverCardChrome(
  bucket: R2Bucket | undefined,
  requestCache?: DiscoverRequestProofCache
): Promise<DiscoverCardChromeSnapshot | null> {
  if (!bucket || typeof bucket.get !== "function") return null;

  if (requestCache?.cardChrome) {
    return requestCache.cardChrome as Promise<DiscoverCardChromeSnapshot | null>;
  }

  const runLoad = async (): Promise<DiscoverCardChromeSnapshot | null> => {
    const nowMs = Date.now();
    const prior = chromeCacheByBucket.get(bucket);
    if (prior && !prior.etag && prior.snapshot === null && nowMs < prior.absentUntilMs) {
      return null;
    }
    try {
      const obj = prior?.etag
        ? await bucket.get(DISCOVER_CARD_CHROME_KEY, { onlyIf: { etagDoesNotMatch: prior.etag } })
        : await bucket.get(DISCOVER_CARD_CHROME_KEY);
      if (!obj) {
        chromeCacheByBucket.set(bucket, {
          etag: null,
          version: null,
          size: 0,
          snapshot: null,
          absentUntilMs: nowMs + DISCOVER_CARD_CHROME_ABSENT_TTL_MS,
        });
        return null;
      }
      if (!("json" in obj) || (prior?.snapshot && obj.etag && obj.etag === prior.etag && (!prior.version || !obj.version || obj.version === prior.version))) {
        if (
          prior?.snapshot &&
          (!("key" in obj) || obj.key === DISCOVER_CARD_CHROME_KEY) &&
          obj.etag === prior.etag &&
          (!prior.version || !obj.version || obj.version === prior.version)
        ) {
          return prior.snapshot;
        }
        const reloaded = "json" in obj ? obj : await bucket.get(DISCOVER_CARD_CHROME_KEY);
        if (!reloaded || !("json" in reloaded)) return null;
        const parsed = parseChromeSnapshot(await reloaded.json());
        if (!parsed) return null;
        chromeCacheByBucket.set(bucket, {
          etag: reloaded.etag ?? null,
          version: reloaded.version ?? null,
          size: reloaded.size ?? 0,
          snapshot: parsed,
          absentUntilMs: 0,
        });
        return parsed;
      }
      const parsed = parseChromeSnapshot(await obj.json());
      if (!parsed) return null;
      chromeCacheByBucket.set(bucket, {
        etag: obj.etag ?? null,
        version: obj.version ?? null,
        size: obj.size ?? 0,
        snapshot: parsed,
        absentUntilMs: 0,
      });
      return parsed;
    } catch {
      return prior?.snapshot ?? null;
    }
  };

  if (!requestCache) return runLoad();
  const promise = runLoad().catch(() => null);
  requestCache.cardChrome = promise;
  return promise;
}

export async function buildAndWriteDiscoverCardChrome(
  env: (AuthorRegistryEnv & PublisherBrandEnv) | undefined,
  items: ReadonlyArray<{ source_domain?: string | null; author_name?: string | null }>,
  options?: { nowMs?: number }
): Promise<DiscoverCardChromeSnapshot | null> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket || typeof bucket.put !== "function" || items.length === 0) return null;

  const nowMs = options?.nowMs ?? Date.now();
  const nowIso = new Date(nowMs).toISOString();
  const authorPairs: Array<{ domain: string; authorName: string }> = [];
  const authorKeys: string[] = [];
  const seenAuthorKeys = new Set<string>();
  const domainSet = new Set<string>();

  for (const item of items) {
    const rawDomain = (item.source_domain || "").trim();
    const pubDom = normalizePublisherDomain(rawDomain);
    if (pubDom) domainSet.add(pubDom);

    const regDom = normalizeRegistryDomain(rawDomain);
    const authorName = (item.author_name || "").trim();
    const slug = normalizeAuthorKeySlug(authorName);
    if (regDom && slug) {
      const mapKey = `${regDom}::${slug}`;
      if (!seenAuthorKeys.has(mapKey)) {
        seenAuthorKeys.add(mapKey);
        authorKeys.push(mapKey);
        authorPairs.push({ domain: regDom, authorName });
      }
    }
  }

  const domains = Array.from(domainSet);
  // Load sequentially inside 128 MB queue isolates so fallback `authors/by-key/*` blobs,
  // publisher brand SVG records, and existing chrome JSON do not peak concurrently in heap.
  const authorResults = authorPairs.length > 0
    ? await lookupAuthorCardSummariesBatch(env, authorPairs, {
        nowMs,
        computeNeedsRevalidation: shouldRevalidateIncompleteAuthorRecord,
      })
    : new Map<string, AuthorCardSummaryLookupResult>();
  const brandResults = domains.length > 0
    ? await lookupPublisherBrandBatch(env, domains, undefined, { nowMs, maxSvgHeals: 0 })
    : new Map<string, PublisherBrandRecord>();
  const existingChrome = typeof bucket.get === "function"
    ? await loadDiscoverCardChrome(bucket).catch(() => null)
    : null;

  const postBrandCache = domains.length > 0 ? readCachedPublisherBrands(bucket, domains, nowMs) : new Map();

  const authors: Record<string, AuthorCardSummary> = Object.create(null);
  const authorMisses: Record<string, string> = Object.create(null);
  let authorCount = 0;
  let authorMissCount = 0;
  for (const key of authorKeys) {
    const res = authorResults.get(key);
    if (res?.hit && res.summary) {
      authors[key] = res.summary;
      authorCount += 1;
    } else if (res?.missConfirmed) {
      authorMisses[key] = nowIso;
      authorMissCount += 1;
    }
  }
  if (existingChrome?.authors) {
    for (const [k, v] of Object.entries(existingChrome.authors)) {
      if (authorCount >= MAX_CHROME_AUTHORS) break;
      if (!(k in authors) && !(k in authorMisses)) {
        authors[k] = v;
        authorCount += 1;
      }
    }
  }
  if (existingChrome?.author_misses) {
    for (const [k, iso] of Object.entries(existingChrome.author_misses)) {
      if (authorMissCount >= MAX_CHROME_MISSES) break;
      if (!(k in authors) && !(k in authorMisses) && isFreshChromeMiss(iso, nowMs)) {
        authorMisses[k] = iso;
        authorMissCount += 1;
      }
    }
  }

  const brands: Record<string, PublisherBrandChromeSummary> = Object.create(null);
  const brandMisses: Record<string, string> = Object.create(null);
  let brandCount = 0;
  let brandMissCount = 0;
  for (const dom of domains) {
    const rec = brandResults.get(dom);
    if (rec) {
      brands[dom] = projectPublisherBrandChromeSummary(rec);
      brandCount += 1;
    } else if (postBrandCache.get(dom) === null) {
      brandMisses[dom] = nowIso;
      brandMissCount += 1;
    }
  }
  if (existingChrome?.brands) {
    for (const [k, v] of Object.entries(existingChrome.brands)) {
      if (brandCount >= MAX_CHROME_BRANDS) break;
      if (!(k in brands) && !(k in brandMisses)) {
        brands[k] = v;
        brandCount += 1;
      }
    }
  }
  if (existingChrome?.brand_misses) {
    for (const [k, iso] of Object.entries(existingChrome.brand_misses)) {
      if (brandMissCount >= MAX_CHROME_MISSES) break;
      if (!(k in brands) && !(k in brandMisses) && isFreshChromeMiss(iso, nowMs)) {
        brandMisses[k] = iso;
        brandMissCount += 1;
      }
    }
  }

  const snapshot: DiscoverCardChromeSnapshot = {
    schema_version: 1,
    generated_at: nowIso,
    authors,
    brands,
    ...(authorMissCount > 0 ? { author_misses: authorMisses } : {}),
    ...(brandMissCount > 0 ? { brand_misses: brandMisses } : {}),
  };

  const written = (await bucket.put(DISCOVER_CARD_CHROME_KEY, JSON.stringify(snapshot), {
    httpMetadata: { contentType: "application/json; charset=utf-8" },
  })) as { etag?: string; version?: string; size?: number } | null;
  chromeCacheByBucket.set(bucket, {
    etag: written?.etag ?? null,
    version: written?.version ?? null,
    size: written?.size ?? 0,
    snapshot,
    absentUntilMs: 0,
  });
  return snapshot;
}

function applyDeltaToChromeSnapshot(
  current: DiscoverCardChromeSnapshot | null,
  delta: DiscoverCardChromeBackfillDelta,
  nowMs: number
): DiscoverCardChromeSnapshot {
  const nowIso = new Date(nowMs).toISOString();
  const authors: Record<string, AuthorCardSummary> = { ...(current?.authors || {}) };
  const brands: Record<string, PublisherBrandChromeSummary> = { ...(current?.brands || {}) };
  const authorMisses: Record<string, string> = {};
  for (const [k, v] of Object.entries(current?.author_misses || {})) {
    if (isFreshChromeMiss(v, nowMs)) authorMisses[k] = v;
  }
  const brandMisses: Record<string, string> = {};
  for (const [k, v] of Object.entries(current?.brand_misses || {})) {
    if (isFreshChromeMiss(v, nowMs)) brandMisses[k] = v;
  }

  if (delta.authors) {
    for (const [mapKey, outcome] of delta.authors) {
      if (outcome.hit && outcome.summary) {
        authors[mapKey] = outcome.summary;
        delete authorMisses[mapKey];
      } else if (outcome.missConfirmed) {
        delete authors[mapKey];
        authorMisses[mapKey] = nowIso;
      }
    }
  }
  if (delta.brands) {
    for (const [dom, record] of delta.brands) {
      const norm = normalizePublisherDomain(dom);
      if (!norm) continue;
      brands[norm] = projectPublisherBrandChromeSummary(record);
      delete brandMisses[norm];
    }
  }
  if (delta.checkedBrandDomains) {
    for (const raw of delta.checkedBrandDomains) {
      const norm = normalizePublisherDomain(raw);
      if (!norm || delta.brands?.has(norm) || delta.brands?.has(raw)) continue;
      delete brands[norm];
      brandMisses[norm] = nowIso;
    }
  }

  return {
    schema_version: 1,
    generated_at: nowIso,
    authors,
    brands,
    ...(Object.keys(authorMisses).length > 0 ? { author_misses: authorMisses } : {}),
    ...(Object.keys(brandMisses).length > 0 ? { brand_misses: brandMisses } : {}),
  };
}

function mergeDeltas(
  base: DiscoverCardChromeBackfillDelta,
  incoming: DiscoverCardChromeBackfillDelta
): DiscoverCardChromeBackfillDelta {
  const authors = new Map<string, AuthorCardSummaryLookupResult>(base.authors || []);
  if (incoming.authors) {
    for (const [k, v] of incoming.authors) authors.set(k, v);
  }
  const brands = new Map<string, PublisherBrandRecord>(base.brands || []);
  if (incoming.brands) {
    for (const [k, v] of incoming.brands) brands.set(k, v);
  }
  const checkedBrandDomains = Array.from(
    new Set([...(base.checkedBrandDomains || []), ...(incoming.checkedBrandDomains || [])])
  );
  return { authors, brands, checkedBrandDomains };
}

export async function mergeDiscoverCardChromeEntries(
  bucket: R2Bucket | undefined,
  delta: DiscoverCardChromeBackfillDelta,
  options?: { requireExisting?: boolean; onlyExistingAuthorKeys?: boolean; maxAttempts?: number; nowMs?: number }
): Promise<boolean> {
  if (!bucket || typeof bucket.get !== "function" || typeof bucket.put !== "function") return false;
  const nowMs = options?.nowMs ?? Date.now();
  const maxAttempts = options?.maxAttempts ?? 2;

  for (let attempt = 0; attempt < maxAttempts; attempt += 1) {
    const obj = await bucket.get(DISCOVER_CARD_CHROME_KEY).catch(() => null);
    if (!obj && (options?.requireExisting || options?.onlyExistingAuthorKeys)) return false;
    let current: DiscoverCardChromeSnapshot | null = null;
    if (obj && "json" in obj) {
      current = parseChromeSnapshot(await obj.json().catch(() => null));
    }
    let effectiveDelta = delta;
    if (options?.onlyExistingAuthorKeys && delta.authors) {
      const filteredAuthors = new Map<string, AuthorCardSummaryLookupResult>();
      for (const [mapKey, outcome] of delta.authors) {
        if (
          current &&
          (Object.prototype.hasOwnProperty.call(current.authors, mapKey) ||
            (current.author_misses && Object.prototype.hasOwnProperty.call(current.author_misses, mapKey)))
        ) {
          filteredAuthors.set(mapKey, outcome);
        }
      }
      const hasBrandWork =
        (delta.brands && delta.brands.size > 0) ||
        (delta.checkedBrandDomains && delta.checkedBrandDomains.length > 0);
      if (filteredAuthors.size === 0 && !hasBrandWork) {
        return false;
      }
      effectiveDelta = { ...delta, authors: filteredAuthors };
    }
    const updated = applyDeltaToChromeSnapshot(current, effectiveDelta, nowMs);
    const written = (await bucket
      .put(DISCOVER_CARD_CHROME_KEY, JSON.stringify(updated), {
        httpMetadata: { contentType: "application/json; charset=utf-8" },
        ...(obj?.etag
          ? { onlyIf: { etagMatches: obj.etag } }
          : !obj
            ? { onlyIf: { etagDoesNotMatch: "*" } }
            : {}),
      })
      .catch(() => null)) as { etag?: string; version?: string; size?: number } | null;
    if (written !== null) {
      chromeCacheByBucket.set(bucket, {
        etag: written.etag ?? null,
        version: written.version ?? null,
        size: written.size ?? 0,
        snapshot: updated,
        absentUntilMs: 0,
      });
      // Seed per-isolate caches as well so subsequent checks avoid stale misses.
      if (effectiveDelta.authors && effectiveDelta.authors.size > 0) {
        seedAuthorCardSummariesIntoCache(bucket, effectiveDelta.authors, nowMs);
      }
      if (effectiveDelta.brands && effectiveDelta.brands.size > 0) {
        seedPublisherBrandsIntoCache(bucket, effectiveDelta.brands, nowMs);
      }
      return true;
    }
  }
  return false;
}

export function scheduleDiscoverCardChromeBackfill(
  bucket: R2Bucket | undefined,
  ctx: ExecutionContext | undefined,
  delta: DiscoverCardChromeBackfillDelta,
  deferredTasks?: Array<() => Promise<unknown>>
): void {
  if (!bucket || typeof bucket.put !== "function") return;
  if (!deferredTasks && (!ctx || typeof ctx.waitUntil !== "function")) return;

  const hasWork =
    (delta.authors && delta.authors.size > 0) ||
    (delta.brands && delta.brands.size > 0) ||
    (delta.checkedBrandDomains && delta.checkedBrandDomains.length > 0);
  if (!hasWork) return;

  const existingDelta = pendingBackfillByBucket.get(bucket);
  pendingBackfillByBucket.set(bucket, existingDelta ? mergeDeltas(existingDelta, delta) : delta);

  const flush = async () => {
    queuedWaitUntilBuckets.delete(bucket);
    if (flushingBackfillBuckets.has(bucket)) return;
    flushingBackfillBuckets.add(bucket);
    try {
      while (pendingBackfillByBucket.has(bucket)) {
        const queued = pendingBackfillByBucket.get(bucket);
        pendingBackfillByBucket.delete(bucket);
        if (!queued) continue;
        await mergeDiscoverCardChromeEntries(bucket, queued).catch(() => false);
      }
    } finally {
      flushingBackfillBuckets.delete(bucket);
    }
  };

  if (deferredTasks) {
    let bucketSet = scheduledDeferredTasks.get(deferredTasks);
    if (!bucketSet) {
      bucketSet = new WeakSet<R2Bucket>();
      scheduledDeferredTasks.set(deferredTasks, bucketSet);
    }
    if (!bucketSet.has(bucket)) {
      bucketSet.add(bucket);
      deferredTasks.push(flush);
    }
  } else if (ctx && typeof ctx.waitUntil === "function") {
    if (!queuedWaitUntilBuckets.has(bucket) && !flushingBackfillBuckets.has(bucket)) {
      queuedWaitUntilBuckets.add(bucket);
      ctx.waitUntil(Promise.resolve().then(flush));
    }
  }
}
