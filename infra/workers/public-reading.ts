import { discoverOwnerPaywallHeld, discoverOwnerPaywallUrl } from "./discover-owner-paywall";
import type { DiscoverCatalogArticle, DiscoverCatalogSnapshot } from "./discover";
import type { WebExtractResponse } from "./extract";
import { DISCOVER_CATALOG_R2_KEY } from "./discover-metadata";
import { publicArticleUrl } from "./article-address";
export { publicArticleUrl, firstPartyArticle } from "./article-address";
import { sha256HexSync } from "./markdown-content";
import { rssOnlyItem, rssOnlyOrigins } from "./rss-only";

// Reviewed anonymous article paths only. The URL itself, never the curator's domain,
// determines eligibility. No short links, credentials, signed queries or preview paths.
const articlePaths = new Map<string, RegExp>([
  ["worksinprogress.co", /^\/issue\//],
  ["martinfowler.com", /^\/(articles|bliki|architecture|eaaCatalog)\//],
  ["www.ben-evans.com", /^\/benedictevans\//],
  ["aeon.co", /^\/(essays|ideas)\//],
  ["psyche.co", /^\/(ideas|guides)\//],
  ["fs.blog", /^\/[\w-]+\/?$/],
  ["simonwillison.net", /^\/20\d\d\//],
  ["www.quantamagazine.org", /^\/[\w-]+-\d{8}\/?$/],

  ["www.nasa.gov", /^\/(aeronautics|science|missions|news-release|technology|solar-system)\//],
  ["www.themarginalian.org", /^\/20\d\d\/\d\d\/\d\d\//],
  ["thenarwhal.ca", /^\/[\w-]+\/?$/],
  ["www.universetoday.com", /^\/articles\//],
  ["techcrunch.com", /^\/20\d\d\/\d\d\/\d\d\//],
  ["time.com", /^\/article\//],
  ["www.theguardian.com", /^\/[\w-]+\/20\d\d\/[a-z]{3}\/\d\d\//],
  ["newrepublic.com", /^\/(article|post)\/\d+\//],
  ["www.cnbc.com", /^\/(?:make-it\/)?20\d\d\/\d\d\/\d\d\/[\w-]+\.html$/],
  ["www.aljazeera.com", /^\/(news|economy|features|opinions)\//],
  ["www.nationalgeographic.com", /^\/[\w-]+\/article\/[\w-]+\/?$/],
]);

export function reviewedArticle(url: string): boolean {
  try {
    const u = new URL(url);
    return u.protocol === "https:" && !u.port && !u.username && !u.password && !u.search &&
      !u.hash && !/preview|%|\/\/|\/members\//i.test(u.pathname) &&
      !!articlePaths.get(u.hostname)?.test(u.pathname);
  } catch { return false; }
}

export const READING_PREFIX = "cache/discover-public/v1/";
export const READING_TTL = 26 * 3600_000;
export const readingKey = (url: string) => READING_PREFIX + sha256HexSync(url);

export const PUBLISHED_READING_KEY = "discover/publication/v1/current.json";
export const readingDigest = (url: string) => readingKey(url).slice(READING_PREFIX.length);

const WEEK = 7 * 86400_000;
const historicalLane = (item: DiscoverCatalogArticle) =>
  item.acquisition_lane === "priority" || item.acquisition_lane === "archive";

export function isArchive(item: DiscoverCatalogArticle) {
  const publication = Date.parse(item.published_at || item.discovered_at || "");
  return historicalLane(item) || (Number.isFinite(publication) && Date.now() - publication >= WEEK);
}

// Import time can guide acquisition, but never establish publication freshness.
export function isRecentPublication(item: DiscoverCatalogArticle, nowMs: number) {
  const age = nowMs - Date.parse(item.published_at || "");
  return !historicalLane(item) && age >= 0 && age < WEEK;
}

export function passesArticleReview(item: DiscoverCatalogArticle) {
  return item.jev_assessed === true && item.jev_triage_action === "pass" &&
    item.jev_content_format === "standalone_essay_or_report";
}

// The chart adapter supplies public episode links, not a right to serve audio.
// Never authorize a different URL by changing the card's content kind.
export function chartEpisode(item: DiscoverCatalogArticle) {
  if (item.content_kind !== "podcast_episode" || item.rights_state !== "metadata_only" ||
      item.jev_triage_action === "suppress_from_discover" || item.source_domain !== "podcasts.apple.com" ||
      !item.source_slug || !item.title?.trim() || !item.external_guid) return false;
  try {
    const url = new URL(item.canonical_url);
    return url.origin === "https://podcasts.apple.com" && !url.username && !url.password &&
      url.pathname.includes("/podcast/") && (item.external_guid === item.canonical_url ||
        item.external_guid.startsWith("apple-episode:"));
  } catch { return false; }
}

function currentEdition(snapshot: DiscoverCatalogSnapshot) {
  return snapshot.automated === true && snapshot.podcast_sources_checked === true &&
    isFreshProof(new Date(snapshot.run_completed_at || ""));
}

export function isCurrentReadingEdition(snapshot: DiscoverCatalogSnapshot) {
  return currentEdition(snapshot);
}

export function isAcceptedReading(item: DiscoverCatalogArticle) {
  return item.content_kind === "article" && passesArticleReview(item);
}

export function validPublicText(article: WebExtractResponse | null | undefined, url: string) {
  return article?.canonical_url === url && article.access_state === "public_full" &&
    Boolean(article.markdown_body?.trim()) && (article.quality_signals?.word_count ?? 0) >= 200 &&
    Array.isArray(article.blocks) && article.blocks.filter(b => (b.plain_text?.trim().length ?? 0) > 60).length >= 3;
}

export function recentlyVerified(uploaded: Date, now = Date.now()) {
  return isFreshProof(uploaded, now) && now - uploaded.getTime() < 2 * 3600_000;
}

export function isFreshProof(uploaded: Date, now = Date.now()) {
  const age = now - uploaded.getTime();
  return age >= 0 && age < READING_TTL;
}

interface ReadingEnv {
  DISCOVER_AUTOMATIC_READING?: string;
  CONTENT_BUCKET?: R2Bucket;
  DISCOVER_PUBLIC_READING?: string;
}

export type ReadingFilter = (card: {canonical_url?: unknown; url?: unknown; content_kind?: unknown; source_domain?: unknown}) => boolean;

export type ActiveReadingSourcesCheck = ((item: DiscoverCatalogArticle, directOnly?: boolean) => boolean) & {
  ordinaryRecommendationHosts?: readonly string[];
};

/**
 * Strictly per-HTTP-request confirmation memoizer. Never persist across HTTP requests
 * and never cache failed/unknown states so transient outages stay retryable and fail closed.
 */
export interface DiscoverRequestProofCache {
  headProofs: Map<string, Promise<Date | null>>;
  snapshotIndex?: {
    snapshot: DiscoverCatalogSnapshot;
    byUrl: Map<string, DiscoverCatalogArticle[]>;
  };
  authorityDecisions: Map<string, boolean>;
  rssOnlyFacts?: Promise<ReadonlySet<string>>;
  activeSources?: Promise<ActiveReadingSourcesCheck | null>;
  dailyCatalog: Map<string, Promise<DiscoverCatalogSnapshot>>;
}

export function createDiscoverRequestProofCache(): DiscoverRequestProofCache {
  return {
    headProofs: new Map(),
    authorityDecisions: new Map(),
    dailyCatalog: new Map(),
  };
}

export function getSnapshotByUrl(
  snapshot: DiscoverCatalogSnapshot,
  cache?: DiscoverRequestProofCache,
): ReadonlyMap<string, DiscoverCatalogArticle[]> {
  if (cache?.snapshotIndex && cache.snapshotIndex.snapshot === snapshot) {
    return cache.snapshotIndex.byUrl;
  }
  const byUrl = new Map<string, DiscoverCatalogArticle[]>();
  for (const item of snapshot.items) {
    const url = item.canonical_url;
    const existing = byUrl.get(url);
    if (existing) existing.push(item);
    else byUrl.set(url, [item]);
  }
  if (cache) {
    cache.snapshotIndex = { snapshot, byUrl };
  }
  return byUrl;
}

export async function publishedReading(env: ReadingEnv): Promise<DiscoverCatalogSnapshot | null> {
  if (env.DISCOVER_AUTOMATIC_READING !== "true" || !env.CONTENT_BUCKET) return null;
  const [obj, facts] = await Promise.all([env.CONTENT_BUCKET.get(PUBLISHED_READING_KEY), rssOnlyOrigins(env.CONTENT_BUCKET)]);
  if (!obj) {
    // First rollout only. Restrict the previous serving set to the same
    // editorial predicate for feeds, personalized results and direct opens.
    const prior = await (await env.CONTENT_BUCKET.get(DISCOVER_CATALOG_R2_KEY))?.json<DiscoverCatalogSnapshot>();
    if (!Array.isArray(prior?.items) || prior.collection_only) return null;
    const items = prior.items.filter(i => !discoverOwnerPaywallHeld(i.source_domain) &&
      !discoverOwnerPaywallUrl(i.canonical_url) && (i.content_kind === "podcast_episode" ||
      (reviewedArticle(i.canonical_url) && isAcceptedReading(i) && !rssOnlyItem(i, facts))));
    return { ...prior, items, item_count: items.length, automated: false };
  }
  const result = await obj.json<DiscoverCatalogSnapshot>();
  if (!result.automated || !Array.isArray(result.items)) throw new Error("invalid_reading_publication");
  const recent = currentEdition(result);
  const items = result.items.filter(i => !discoverOwnerPaywallHeld(i.source_domain) &&
    !discoverOwnerPaywallUrl(i.canonical_url) && (i.content_kind === "podcast_episode"
    ? recent && chartEpisode(i) : !rssOnlyItem(i, facts)));
  return { ...result, items, item_count: items.length,
    podcast_item_count: items.filter(i => i.content_kind === "podcast_episode").length };
}

export async function readingFilter(env: ReadingEnv, snapshot?: DiscoverCatalogSnapshot): Promise<ReadingFilter> {
  return (await prepareReadingFilter(env, snapshot)).eligible;
}

async function headReadingProof(
  bucket: R2Bucket,
  key: string,
  requestCache?: DiscoverRequestProofCache,
): Promise<Date | null> {
  const existing = requestCache?.headProofs.get(key);
  if (existing) return existing;
  const lookup = (async (): Promise<Date | null> => {
    const object = await bucket.head(key);
    if (!object) return null;
    if (object.key !== key || !(object.uploaded instanceof Date) || !Number.isFinite(object.uploaded.getTime())) {
      throw new Error("invalid_related_r2_proof");
    }
    return object.uploaded;
  })();
  if (requestCache) {
    requestCache.headProofs.set(key, lookup);
  }
  try {
    return await lookup;
  } catch (error) {
    // Unknown/failed R2 HEAD must stay retryable and never be cached as absent.
    if (requestCache?.headProofs.get(key) === lookup) {
      requestCache.headProofs.delete(key);
    }
    throw error;
  }
}

export interface BoundedReadingProofOptions {
  urls: ReadonlySet<string>;
  maxWindowSize?: number;
  requestCache?: DiscoverRequestProofCache;
  observation?: {
    proofAvailable?(): void;
    proofFailed(error?: unknown): void;
  };
}

/**
 * Bounded per-window R2 HEAD verification with single-request coalescing.
 * Performs ZERO R2 LIST operations; rechecks proof and chart-edition freshness at response time.
 */
export async function prepareBoundedReadingFilter(
  env: ReadingEnv,
  snapshot: DiscoverCatalogSnapshot | undefined,
  options: BoundedReadingProofOptions,
): Promise<{ ready: boolean; eligible: ReadingFilter; freshAt: (card: Parameters<ReadingFilter>[0], at: number) => boolean }> {
  const ownerPermits: ReadingFilter = card =>
    !(typeof card.source_domain === "string" && discoverOwnerPaywallHeld(card.source_domain)) &&
    !(typeof (card.canonical_url || card.url) === "string" && discoverOwnerPaywallUrl(String(card.canonical_url || card.url)));
  if (env.DISCOVER_PUBLIC_READING !== "true") {
    return { ready: true, eligible: ownerPermits, freshAt: () => true };
  }
  const maxWindowSize = options.maxWindowSize ?? 200;
  let ready = false;
  const keys = new Set<string>();
  const uploads = new Map<string, Date>();
  let episodeEdition: Date | undefined;
  const episodes = env.DISCOVER_AUTOMATIC_READING === "true" ? new Set<string>() : undefined;
  const bucket = env.CONTENT_BUCKET;
  let approved: Set<string> | undefined = env.DISCOVER_AUTOMATIC_READING === "true" ? new Set() : undefined;
  if (bucket && typeof bucket.head === "function") {
    try {
      if (options.urls.size > maxWindowSize) throw new Error("related_proof_window_too_large");
      const current = snapshot?.automated !== undefined ? snapshot : await publishedReading(env);
      if (current) {
        // Scope predicate checks strictly to the offered window without scanning
        // unrelated catalog rows or expanding chart episode scope.
        const candidates: DiscoverCatalogArticle[] = [];
        if (options.requestCache) {
          const byUrl = getSnapshotByUrl(current, options.requestCache);
          for (const url of options.urls) {
            const matched = byUrl.get(url);
            if (matched) candidates.push(...matched);
          }
        } else {
          for (const item of current.items) {
            if (options.urls.has(item.canonical_url)) candidates.push(item);
          }
        }
        approved = new Set(candidates.filter(isAcceptedReading).map(i => i.canonical_url));
        if (episodes && currentEdition(current)) {
          episodeEdition = new Date(current.run_completed_at || "");
          for (const item of candidates) {
            if (chartEpisode(item) && !approved.has(item.canonical_url)) episodes.add(item.canonical_url);
          }
        }
      }
      const exact = [...options.urls].filter(url =>
        approved ? approved.has(url) && publicArticleUrl(url) : reviewedArticle(url));
      const uniqueKeys = [...new Set(exact.map(readingKey))];
      for (let i = 0; i < uniqueKeys.length; i += 6) {
        await Promise.all(uniqueKeys.slice(i, i + 6).map(async key => {
          const uploaded = await headReadingProof(bucket, key, options.requestCache);
          if (uploaded) uploads.set(key, uploaded);
        }));
      }
      const now = Date.now();
      for (const [key, uploaded] of uploads) if (isFreshProof(uploaded, now)) keys.add(key);
      options.observation?.proofAvailable?.();
      ready = true;
    } catch (error) {
      options.observation?.proofFailed(error);
      console.warn("discover_public_reading_unavailable");
      keys.clear();
      uploads.clear();
      episodes?.clear();
    }
  } else {
    options.observation?.proofFailed();
  }
  const eligible: ReadingFilter = card => {
    const url = card.canonical_url || card.url;
    if (!ownerPermits(card)) return false;
    if (card.content_kind === "podcast_episode") {
      return !episodes || (typeof url === "string" && episodes.has(url) && (!card.url || card.url === url));
    }
    return typeof url === "string" && (approved ? approved.has(url) && publicArticleUrl(url) : reviewedArticle(url)) &&
      keys.has(readingKey(url)) &&
      (!card.url || card.url === url);
  };
  const freshAt = (card: Parameters<ReadingFilter>[0], at: number) => {
    if (card.content_kind === "podcast_episode") return !episodes || (!!episodeEdition && isFreshProof(episodeEdition, at));
    const url = card.canonical_url || card.url;
    const uploaded = typeof url === "string" ? uploads.get(readingKey(url)) : undefined;
    return !!uploaded && isFreshProof(uploaded, at);
  };
  return { ready, eligible, freshAt };
}

// Only a completed authoritative check can establish that a selection is empty.
// Return business status even when no diagnostic observer is registered.
export async function prepareReadingFilter(
  env: ReadingEnv, snapshot?: DiscoverCatalogSnapshot,
  observation?: { listStarted(): void; listed(n: number): void; proofFailed(error?: unknown): void; proofAvailable?(): void },
  relatedWindow?: ReadonlySet<string>,
  requestCache?: DiscoverRequestProofCache,
): Promise<{ ready: boolean; eligible: ReadingFilter; freshAt?: (card: Parameters<ReadingFilter>[0], at: number) => boolean }> {
  if (relatedWindow) {
    return prepareBoundedReadingFilter(env, snapshot, {
      urls: relatedWindow,
      maxWindowSize: 20,
      requestCache,
      observation,
    });
  }
  const ownerPermits: ReadingFilter = card =>
    !(typeof card.source_domain === "string" && discoverOwnerPaywallHeld(card.source_domain)) &&
    !(typeof (card.canonical_url || card.url) === "string" && discoverOwnerPaywallUrl(String(card.canonical_url || card.url)));
  if (env.DISCOVER_PUBLIC_READING !== "true") return { ready: true, eligible: ownerPermits };
  let ready = false;
  const keys = new Set<string>();
  const episodes = env.DISCOVER_AUTOMATIC_READING === "true" ? new Set<string>() : undefined;
  const bucket = env.CONTENT_BUCKET;
  let approved: Set<string> | undefined = env.DISCOVER_AUTOMATIC_READING === "true" ? new Set() : undefined;
  if (bucket) {
    try {
      const current = snapshot?.automated !== undefined ? snapshot : await publishedReading(env);
      if (current) {
        approved = new Set(current.items.filter(isAcceptedReading).map(i => i.canonical_url));
        if (episodes && currentEdition(current)) {
          for (const item of current.items) {
            if (chartEpisode(item) && !approved.has(item.canonical_url)) episodes.add(item.canonical_url);
          }
        }
      }
      let cursor: string | undefined;
      const visited = new Set<string>();
      do {
        observation?.listStarted();
        const page = await bucket.list({prefix: READING_PREFIX, cursor});
        observation?.listed(page.objects.length);
        for (const item of page.objects) {
          if (isFreshProof(item.uploaded)) keys.add(item.key);
        }
        if (typeof page.truncated !== "boolean") throw new Error("incomplete_proof_page");
        cursor = page.truncated ? page.cursor : undefined;
        if (page.truncated) {
          if (typeof cursor !== "string" || !cursor || visited.has(cursor)) throw new Error("invalid_proof_cursor");
          visited.add(cursor);
        }
      } while (cursor);
      ready = true;
    } catch (error) {
      observation?.proofFailed(error);
      console.warn("discover_public_reading_unavailable");
      keys.clear();
      episodes?.clear();
    }
  } else {
    observation?.proofFailed();
  }
  const eligible: ReadingFilter = card => {
    const url = card.canonical_url || card.url;
    if (!ownerPermits(card)) return false;
    if (card.content_kind === "podcast_episode") {
      return !episodes || (typeof url === "string" && episodes.has(url) && (!card.url || card.url === url));
    }
    return typeof url === "string" && (approved ? approved.has(url) && publicArticleUrl(url) : reviewedArticle(url)) &&
      keys.has(readingKey(url)) &&
      (!card.url || card.url === url);
  };
  return { ready, eligible };
}
