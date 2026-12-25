import { discoverOwnerPaywallHeld, discoverOwnerPaywallUrl } from "./discover-owner-paywall";
import type { DiscoverCatalogArticle, DiscoverCatalogSnapshot } from "./discover";
import type { WebExtractResponse } from "./extract";
import { decodeSafePublicPath, publicArticleUrl } from "./article-address";
import { canonicalizeUrl } from "./article-identity";
export { publicArticleUrl, firstPartyArticle } from "./article-address";
import { sha256HexSync } from "./markdown-content";
import { streamCatalogSnapshot } from "./r2-catalog-stream";
import { rssOnlyItem, rssOnlyOrigins } from "./rss-only";

// Reviewed anonymous article paths only. The URL itself, never the curator's domain,
// determines eligibility. No short links, credentials, signed queries or preview paths.
const BBC_ARTICLE_PATH =
  /^\/(?:news|weather|sport|business|innovation|culture|arts|travel|earth|future|worklife)(?:\/[\w-]+)*\/(?:articles?|resources)\/[\w-]+\/?$|^\/(?:news|sport)\/[a-z][\w-]*-\d{6,}\/?$/i;
const REUTERS_ARTICLE_PATH =
  /^\/(?:world|business|markets|technology|sustainability|legal|science|lifestyle|investigations|sports)\/(?:[\w-]+\/)*[\w]+-[\w-]+\/?$/;
const APNEWS_ARTICLE_PATH = /^\/article\/[\w]+-[\w-]+\/?$/;
const NPR_ARTICLE_PATH =
  /^\/(?:20\d\d\/\d\d\/\d\d\/\d+\/[\w-]+|nx-s1-\d+\/[\w-]+|sections\/[\w-]+\/20\d\d\/\d\d\/\d\d\/\d+\/[\w-]+)\/?$/;
const PBS_ARTICLE_PATH = /^\/newshour\/[\w-]+\/[\w]+-[\w-]+\/?$/;
const CBS_ARTICLE_PATH = /^\/(?:[\w-]+\/)?news\/[\w]+-[\w-]+\/?$/;
const CNN_ARTICLE_PATH = /^\/20\d\d\/\d\d\/\d\d\/(?:[\w-]+\/)+[\w-]+(?:\/index\.html)?\/?$/;
const AXIOS_ARTICLE_PATH = /^\/(?:local\/[\w-]+\/)?20\d\d\/\d\d\/\d\d\/[\w-]+\/?$/;
const POLITICO_ARTICLE_PATH = /^\/(?:news|newsletters|magazine)\/(?:[\w-]+\/)*20\d\d\/\d\d\/\d\d\/[\w-]+\/?$/;
const PROPUBLICA_ARTICLE_PATH = /^\/(?:article|series)\/[\w-]+\/?$/;
const DW_ARTICLE_PATH = /^\/[a-z]{2}\/[^/]+\/a-\d+\/?$/i;
const FRANCE24_ARTICLE_PATH = /^\/[a-z]{2}\/(?:[\w-]+\/)*20\d{6}-[^/]+\/?$/i;
const SEMAFOR_ARTICLE_PATH = /^\/article\/\d\d\/\d\d\/20\d\d\/[\w-]+\/?$/;
const NATURE_ARTICLE_PATH = /^\/articles\/[\w-]+\/?$/;
const SCIENCE_ARTICLE_PATH = /^\/(?:content\/article|doi)\/[^/]+(?:\/[^/]+)*\/?$/;
const ARS_ARTICLE_PATH = /^\/[\w-]+\/20\d\d\/\d\d\/[\w-]+\/?$/;
const VERGE_ARTICLE_PATH = /^\/(?:20\d\d\/\d+\/\d+\/\d+\/[\w-]+|[\w-]+\/\d+\/[\w-]+)\/?$/;
const MIT_TECH_REVIEW_PATH = /^\/20\d\d\/\d\d\/\d\d\/\d+\/[\w-]+\/?$/;
const BELLINGCAT_ARTICLE_PATH = /^\/news\/(?:[\w-]+\/)*20\d\d\/\d\d\/\d\d\/[\w-]+\/?$/;
const INTERCEPT_ARTICLE_PATH = /^\/20\d\d\/\d\d\/\d\d\/[\w-]+\/?$/;
const NYTIMES_ARTICLE_PATH = /^\/(?:interactive\/)?20\d\d\/\d\d\/\d\d\/(?:[\w-]+\/)+[\w-]+\.html$/;
const BLOOMBERG_ARTICLE_PATH = /^\/(?:news|opinion)\/(?:articles|features|newsletters)\/20\d\d-\d\d-\d\d\/[\w-]+\/?$/;
const ATLANTIC_ARTICLE_PATH = /^\/[\w-]+\/archive\/20\d\d\/\d\d\/[\w-]+\/\d+\/?$/;
const NEWYORKER_ARTICLE_PATH =
  /^\/(?:magazine\/20\d\d\/\d\d\/\d\d|news\/[\w-]+|culture\/[\w-]+|books\/[\w-]+|science\/[\w-]+|tech\/[\w-]+|business\/[\w-]+)\/[\w-]+\/?$/;
const ECONOMIST_ARTICLE_PATH = /^\/[\w-]+\/20\d\d\/\d\d\/\d\d\/[\w-]+\/?$/;
const WIRED_ARTICLE_PATH = /^\/story\/[\w-]+\/?$/;
const FORBES_ARTICLE_PATH = /^\/sites\/[\w-]+\/20\d\d\/\d\d\/\d\d\/[\w-]+\/?$/;
const FORTUNE_ARTICLE_PATH = /^\/(?:20\d\d\/\d\d\/\d\d\/[\w-]+|article\/[\w]+-[\w-]+)\/?$/;
const FASTCOMPANY_ARTICLE_PATH = /^\/\d{6,}\/[\w-]+\/?$/;
const BUSINESSINSIDER_ARTICLE_PATH = /^\/(?:news\/[\w-]+\/)?[\w]+-[\w-]+(?:-\d{4}-\d{1,2})?\/?$/;
const SCIAM_ARTICLE_PATH = /^\/article\/[\w-]+\/?$/;
const VANITYFAIR_ARTICLE_PATH = /^\/(?:[\w-]+\/)*story\/[\w-]+\/?$|^\/[\w-]+\/20\d\d\/\d\d\/[\w-]+\/?$/;
const NYMAG_ARTICLE_PATH = /^\/(?:intelligencer|strategist)\/(?:article\/)?20\d\d\/\d\d\/[\w-]+(?:\.html)?\/?$/;
const FOREIGNPOLICY_ARTICLE_PATH = /^\/20\d\d\/\d\d\/\d\d\/[\w-]+\/?$/;
const SCMP_ARTICLE_PATH = /^\/(?:[\w-]+\/)*article\/\d+\/[\w-]+\/?$/;
const LATIMES_ARTICLE_PATH = /^\/(?:[\w-]+\/)*story\/20\d\d-\d\d-\d\d\/[\w-]+\/?$/;
const GLOBEMAIL_ARTICLE_PATH = /^\/(?:[\w-]+\/)*article-[\w-]+\/?$/;
const PROJECT_SYNDICATE_PATH = /^\/(?:commentary|onpoint|bigpicture)\/[\w-]+\/?$/;
const THEHINDU_ARTICLE_PATH = /^\/(?:[\w-]+\/)+article\d+\.ece$/;
const NEWSTATESMAN_ARTICLE_PATH = /^\/(?:[\w-]+\/)*20\d\d\/\d\d\/[\w-]+\/?$/;
const MARKETWATCH_ARTICLE_PATH = /^\/story\/[\w-]+\/?$/;
const INC_ARTICLE_PATH = /^\/[\w-]+\/[\w]+-[\w-]+\.html$/;
const NEWSCIENTIST_ARTICLE_PATH = /^\/article\/[\w-]+\/?$/;
const BARRONS_ARTICLE_PATH = /^\/articles\/[\w-]+\/?$/;
const CAIXINGLOBAL_ARTICLE_PATH = /^\/(?:20\d\d-\d\d-\d\d|20\d\d)\/[\w-]+\.html$/;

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
  ["science.nasa.gov", /^\/[\w-]+(?:\/[\w-]+)+\/?$/],
  ["www.themarginalian.org", /^\/20\d\d\/\d\d\/\d\d\//],
  ["thenarwhal.ca", /^\/[\w-]+\/?$/],
  ["www.universetoday.com", /^\/articles\//],
  ["techcrunch.com", /^\/20\d\d\/\d\d\/\d\d\//],
  ["time.com", /^\/article\//],
  ["www.theguardian.com", /^\/[\w-]+\/20\d\d\/[a-z]{3}\/\d\d\//],
  ["newrepublic.com", /^\/(article|post)\/\d+\//],
  ["www.cnbc.com", /^\/(?:make-it\/)?20\d\d\/\d\d\/\d\d\/[\w-]+\.html$/],
  ["make-it.cnbc.com", /^\/20\d\d\/\d\d\/\d\d\/[\w-]+\.html$/],
  ["www.aljazeera.com", /^\/(news|economy|features|opinions)\//],
  ["www.nationalgeographic.com", /^\/[\w-]+\/article\/[\w-]+\/?$/],

  // Verified open and major outlets discovered via link aggregators and public indexes
  ["www.bbc.com", BBC_ARTICLE_PATH],
  ["bbc.com", BBC_ARTICLE_PATH],
  ["www.bbc.co.uk", BBC_ARTICLE_PATH],
  ["bbc.co.uk", BBC_ARTICLE_PATH],
  ["www.reuters.com", REUTERS_ARTICLE_PATH],
  ["reuters.com", REUTERS_ARTICLE_PATH],
  ["uk.reuters.com", REUTERS_ARTICLE_PATH],
  ["ca.reuters.com", REUTERS_ARTICLE_PATH],
  ["apnews.com", APNEWS_ARTICLE_PATH],
  ["www.apnews.com", APNEWS_ARTICLE_PATH],
  ["www.npr.org", NPR_ARTICLE_PATH],
  ["npr.org", NPR_ARTICLE_PATH],
  ["www.pbs.org", PBS_ARTICLE_PATH],
  ["pbs.org", PBS_ARTICLE_PATH],
  ["www.cbsnews.com", CBS_ARTICLE_PATH],
  ["cbsnews.com", CBS_ARTICLE_PATH],
  ["www.cnn.com", CNN_ARTICLE_PATH],
  ["cnn.com", CNN_ARTICLE_PATH],
  ["edition.cnn.com", CNN_ARTICLE_PATH],
  ["amp.cnn.com", CNN_ARTICLE_PATH],
  ["www.axios.com", AXIOS_ARTICLE_PATH],
  ["axios.com", AXIOS_ARTICLE_PATH],
  ["www.politico.com", POLITICO_ARTICLE_PATH],
  ["politico.com", POLITICO_ARTICLE_PATH],
  ["www.propublica.org", PROPUBLICA_ARTICLE_PATH],
  ["propublica.org", PROPUBLICA_ARTICLE_PATH],
  ["projects.propublica.org", /^\/[\w-]+(?:\/[\w-]+)*\/?$/],
  ["www.dw.com", DW_ARTICLE_PATH],
  ["dw.com", DW_ARTICLE_PATH],
  ["www.france24.com", FRANCE24_ARTICLE_PATH],
  ["france24.com", FRANCE24_ARTICLE_PATH],
  ["www.semafor.com", SEMAFOR_ARTICLE_PATH],
  ["semafor.com", SEMAFOR_ARTICLE_PATH],
  ["www.nature.com", NATURE_ARTICLE_PATH],
  ["nature.com", NATURE_ARTICLE_PATH],
  ["www.science.org", SCIENCE_ARTICLE_PATH],
  ["science.org", SCIENCE_ARTICLE_PATH],
  ["arstechnica.com", ARS_ARTICLE_PATH],
  ["www.arstechnica.com", ARS_ARTICLE_PATH],
  ["www.theverge.com", VERGE_ARTICLE_PATH],
  ["theverge.com", VERGE_ARTICLE_PATH],
  ["www.technologyreview.com", MIT_TECH_REVIEW_PATH],
  ["technologyreview.com", MIT_TECH_REVIEW_PATH],
  ["e360.yale.edu", /^\/(?:features|digest)\/[\w-]+\/?$/],
  ["www.bellingcat.com", BELLINGCAT_ARTICLE_PATH],
  ["bellingcat.com", BELLINGCAT_ARTICLE_PATH],
  ["theintercept.com", INTERCEPT_ARTICLE_PATH],
  ["www.theintercept.com", INTERCEPT_ARTICLE_PATH],
  ["www.nytimes.com", NYTIMES_ARTICLE_PATH],
  ["nytimes.com", NYTIMES_ARTICLE_PATH],
  ["www.bloomberg.com", BLOOMBERG_ARTICLE_PATH],
  ["bloomberg.com", BLOOMBERG_ARTICLE_PATH],
  ["www.theatlantic.com", ATLANTIC_ARTICLE_PATH],
  ["theatlantic.com", ATLANTIC_ARTICLE_PATH],
  ["www.newyorker.com", NEWYORKER_ARTICLE_PATH],
  ["newyorker.com", NEWYORKER_ARTICLE_PATH],
  ["www.economist.com", ECONOMIST_ARTICLE_PATH],
  ["economist.com", ECONOMIST_ARTICLE_PATH],
  ["www.wired.com", WIRED_ARTICLE_PATH],
  ["wired.com", WIRED_ARTICLE_PATH],
  ["www.forbes.com", FORBES_ARTICLE_PATH],
  ["forbes.com", FORBES_ARTICLE_PATH],
  ["fortune.com", FORTUNE_ARTICLE_PATH],
  ["www.fortune.com", FORTUNE_ARTICLE_PATH],
  ["www.fastcompany.com", FASTCOMPANY_ARTICLE_PATH],
  ["fastcompany.com", FASTCOMPANY_ARTICLE_PATH],
  ["www.businessinsider.com", BUSINESSINSIDER_ARTICLE_PATH],
  ["businessinsider.com", BUSINESSINSIDER_ARTICLE_PATH],
  ["markets.businessinsider.com", BUSINESSINSIDER_ARTICLE_PATH],
  ["www.scientificamerican.com", SCIAM_ARTICLE_PATH],
  ["scientificamerican.com", SCIAM_ARTICLE_PATH],
  ["www.vanityfair.com", VANITYFAIR_ARTICLE_PATH],
  ["vanityfair.com", VANITYFAIR_ARTICLE_PATH],
  ["nymag.com", NYMAG_ARTICLE_PATH],
  ["www.nymag.com", NYMAG_ARTICLE_PATH],
  ["foreignpolicy.com", FOREIGNPOLICY_ARTICLE_PATH],
  ["www.foreignpolicy.com", FOREIGNPOLICY_ARTICLE_PATH],
  ["www.scmp.com", SCMP_ARTICLE_PATH],
  ["scmp.com", SCMP_ARTICLE_PATH],
  ["asia.nikkei.com", /^\/(?:[\w-]+\/)+[\w]+-[\w-]+\/?$/],
  ["www.latimes.com", LATIMES_ARTICLE_PATH],
  ["latimes.com", LATIMES_ARTICLE_PATH],
  ["www.theglobeandmail.com", GLOBEMAIL_ARTICLE_PATH],
  ["theglobeandmail.com", GLOBEMAIL_ARTICLE_PATH],
  ["www.project-syndicate.org", PROJECT_SYNDICATE_PATH],
  ["project-syndicate.org", PROJECT_SYNDICATE_PATH],
  ["www.thehindu.com", THEHINDU_ARTICLE_PATH],
  ["thehindu.com", THEHINDU_ARTICLE_PATH],
  ["www.newstatesman.com", NEWSTATESMAN_ARTICLE_PATH],
  ["newstatesman.com", NEWSTATESMAN_ARTICLE_PATH],
  ["www.marketwatch.com", MARKETWATCH_ARTICLE_PATH],
  ["marketwatch.com", MARKETWATCH_ARTICLE_PATH],
  ["www.inc.com", INC_ARTICLE_PATH],
  ["inc.com", INC_ARTICLE_PATH],
  ["www.newscientist.com", NEWSCIENTIST_ARTICLE_PATH],
  ["newscientist.com", NEWSCIENTIST_ARTICLE_PATH],
  ["www.barrons.com", BARRONS_ARTICLE_PATH],
  ["barrons.com", BARRONS_ARTICLE_PATH],
  ["www.caixinglobal.com", CAIXINGLOBAL_ARTICLE_PATH],
  ["caixinglobal.com", CAIXINGLOBAL_ARTICLE_PATH],
]);

export function reviewedArticle(url: string): boolean {
  if (!publicArticleUrl(url) || discoverOwnerPaywallUrl(url)) return false;
  try {
    const u = new URL(url);
    const decoded = decodeSafePublicPath(u.pathname);
    if (!decoded || /preview|\/\/|\/members?\//i.test(decoded)) return false;
    return !!articlePaths.get(u.hostname)?.test(u.pathname);
  } catch { return false; }
}

export const READING_PREFIX = "cache/discover-public/v1/";
export const READING_TTL = 48 * 3600_000;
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
  DISCOVER_READ_ONLY_PUBLICATION?: string;
  CONTENT_BUCKET?: R2Bucket;
  DISCOVER_PUBLIC_READING?: string;
}

export function usesPublishedReadingCatalog(
  env: Pick<ReadingEnv, "DISCOVER_AUTOMATIC_READING" | "DISCOVER_READ_ONLY_PUBLICATION">,
): boolean {
  return env.DISCOVER_AUTOMATIC_READING === "true" || env.DISCOVER_READ_ONLY_PUBLICATION === "true";
}

// 文章首次收录成功后，禁止再次检查文章状态或回源。只有管理员明确撤回或更新才能改变已收录版本。
// The upload must belong to the admitted version. Its age never expires it.
export function matchesReadingBody(uploaded: Date, row?: DiscoverCatalogArticle) {
  const at = uploaded?.getTime();
  const approved = row?.approval_proof_cutoff_at;
  if (!Number.isFinite(at) || at > Date.now()) return false;
  if (approved === undefined) return true;
  const cutoff = Date.parse(approved);
  return at <= cutoff && cutoff <= Date.now();
}

function validatePublication(snapshot: DiscoverCatalogSnapshot) {
  if (!snapshot || snapshot.automated !== true || !Array.isArray(snapshot.items) ||
      (snapshot.withdrawn_article_digests !== undefined && (!Array.isArray(snapshot.withdrawn_article_digests) ||
        snapshot.withdrawn_article_digests.some(key => typeof key !== "string" || !/^[a-f0-9]{64}$/.test(key))))) {
    throw new Error("invalid_reading_publication");
  }
}

export function publicationDigests(snapshot?: DiscoverCatalogSnapshot | null) {
  if (snapshot) validatePublication(snapshot);
  // A hold or withdrawal prevents reacquisition. Neither grants read access.
  const digests = new Set(snapshot?.withdrawn_article_digests);
  for (const digest of Object.keys(snapshot?.unproved_prior_approvals ?? {})) digests.add(digest);
  for (const item of snapshot?.items ?? []) {
    if (item.content_kind !== "article" || !item.canonical_url) continue;
    digests.add(readingDigest(item.canonical_url));
    const canonical = canonicalizeUrl(item.canonical_url);
    if (canonical && canonical !== item.canonical_url) digests.add(readingDigest(canonical));
  }
  return digests;
}

export function storedArticleUrl(digests: ReadonlySet<string>, url: string) {
  if (!digests.size) return false;
  const canonical = canonicalizeUrl(url);
  return digests.has(readingDigest(url)) || !!(canonical && canonical !== url && digests.has(readingDigest(canonical)));
}

// A queue batch can contain many unrelated first admissions. Retain only the
// digest index for the exact R2 version, never a stale answer after a failed read.
const storedIndexes = new WeakMap<R2Bucket, {
  etag: string; version: string; size: number; digests: ReadonlySet<string>;
}>();
export async function storedArticleDigests(bucket?: R2Bucket): Promise<ReadonlySet<string>> {
  if (!bucket) return new Set();
  const prior = storedIndexes.get(bucket);
  const current = prior
    ? await bucket.get(PUBLISHED_READING_KEY, { onlyIf: { etagDoesNotMatch: prior.etag } })
    : await bucket.get(PUBLISHED_READING_KEY);
  if (!current) {
    storedIndexes.delete(bucket);
    return new Set();
  }
  if (!("json" in current)) {
    if (prior && current.key === PUBLISHED_READING_KEY && current.version === prior.version &&
        current.etag === prior.etag && current.size === prior.size) return prior.digests;
    throw new Error("invalid_reading_publication");
  }
  const digests = new Set<string>();
  const streamed = await streamCatalogSnapshot<DiscoverCatalogArticle, DiscoverCatalogSnapshot>(current, {
    onItem: (item) => {
      if (item?.content_kind !== "article" || !item.canonical_url) return;
      digests.add(readingDigest(item.canonical_url));
      const canonical = canonicalizeUrl(item.canonical_url);
      if (canonical && canonical !== item.canonical_url) digests.add(readingDigest(canonical));
    },
  });
  if (!streamed.header) throw new Error("invalid_publication");
  validatePublication(streamed.header);
  for (const digest of streamed.header.withdrawn_article_digests ?? []) digests.add(digest);
  for (const digest of Object.keys(streamed.header.unproved_prior_approvals ?? {})) digests.add(digest);
  if (current.key === PUBLISHED_READING_KEY && current.etag && current.version && current.size > 0) {
    storedIndexes.set(bucket, { etag: current.etag, version: current.version, size: current.size, digests });
  }
  return digests;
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
  cardChrome?: Promise<unknown>;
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

export function cachedRssOnlyOrigins(
  bucket?: R2Bucket,
  requestCache?: DiscoverRequestProofCache,
): Promise<ReadonlySet<string>> {
  if (!requestCache) return rssOnlyOrigins(bucket);
  if (requestCache.rssOnlyFacts) return requestCache.rssOnlyFacts;
  const pending = rssOnlyOrigins(bucket).catch(error => {
    if (requestCache.rssOnlyFacts === pending) requestCache.rssOnlyFacts = undefined;
    throw error;
  });
  requestCache.rssOnlyFacts = pending;
  return pending;
}

interface CachedPublishedReading {
  etag: string;
  version: string;
  size: number;
  automated: boolean;
  podcastSourcesChecked: boolean;
  runCompletedAt: string;
  factsSignature: string;
  recent: boolean;
  filtered: DiscoverCatalogSnapshot;
}

// Retain only the filtered publication (never a second full raw item array) for the
// exact live R2 ETag/version. Every request still validates live R2 state via conditional
// GET; a failed read or deletion always clears the entry and fails closed.
let publishedReadingCache = new WeakMap<R2Bucket, CachedPublishedReading>();

export function resetPublishedReadingCacheForTests(): void {
  publishedReadingCache = new WeakMap();
}

function buildFilteredPublishedReading(
  result: DiscoverCatalogSnapshot,
  facts: ReadonlySet<string>,
  recent: boolean,
): DiscoverCatalogSnapshot {
  const withdrawn = new Set(result.withdrawn_article_digests);
  const items = result.items.filter(i => !(withdrawn.size && withdrawn.has(readingDigest(i.canonical_url))) &&
    !discoverOwnerPaywallHeld(i.source_domain) &&
    !discoverOwnerPaywallUrl(i.canonical_url) && (i.content_kind === "podcast_episode"
    ? recent && chartEpisode(i) : !rssOnlyItem(i, facts))).map(item =>
    isAcceptedReading(item) && item.approval_proof_cutoff_at === undefined && (item.carried_from || result.generated_at)
      ? { ...item, approval_proof_cutoff_at: item.carried_from || result.generated_at } : item);
  return { ...result, items, item_count: items.length,
    podcast_item_count: items.filter(i => i.content_kind === "podcast_episode").length };
}

function rssOnlyFactsSignature(facts: ReadonlySet<string>): string {
  return [...facts].sort().join(",");
}

export async function publishedReading(
  env: ReadingEnv,
  requestCache?: DiscoverRequestProofCache,
): Promise<DiscoverCatalogSnapshot | null> {
  if (!usesPublishedReadingCatalog(env) || !env.CONTENT_BUCKET) return null;
  const bucket = env.CONTENT_BUCKET;
  const prior = publishedReadingCache.get(bucket);
  // No stale fallback. A failed read could otherwise undo an administrator withdrawal.
  const [obj, facts] = await Promise.all([
    (prior
      ? bucket.get(PUBLISHED_READING_KEY, { onlyIf: { etagDoesNotMatch: prior.etag } })
      : bucket.get(PUBLISHED_READING_KEY)
    ).catch(() => null),
    cachedRssOnlyOrigins(bucket, requestCache),
  ]);
  if (!obj) {
    publishedReadingCache.delete(bucket);
    return null;
  }
  const factsSignature = rssOnlyFactsSignature(facts);
  let bodyObj: R2ObjectBody | null = null;
  if (!("json" in obj)) {
    if (prior && obj.key === PUBLISHED_READING_KEY && obj.version === prior.version &&
        obj.etag === prior.etag && obj.size === prior.size) {
      const recent = prior.automated && prior.podcastSourcesChecked &&
        isFreshProof(new Date(prior.runCompletedAt));
      if (prior.factsSignature === factsSignature && prior.recent === recent) {
        return prior.filtered;
      }
      // Facts or recency window changed while the R2 object ETag stayed identical;
      // reload the object cleanly instead of retaining a duplicate raw snapshot in heap.
      const reloaded = await bucket.get(PUBLISHED_READING_KEY).catch(() => null);
      if (!reloaded) {
        publishedReadingCache.delete(bucket);
        return null;
      }
      if (!("json" in reloaded)) {
        publishedReadingCache.delete(bucket);
        throw new Error("invalid_reading_publication");
      }
      bodyObj = reloaded;
    } else {
      publishedReadingCache.delete(bucket);
      throw new Error("invalid_reading_publication");
    }
  } else {
    bodyObj = obj;
  }
  const result = await bodyObj.json<DiscoverCatalogSnapshot>();
  validatePublication(result);
  const recent = currentEdition(result);
  const filtered = buildFilteredPublishedReading(result, facts, recent);
  if (bodyObj.key === PUBLISHED_READING_KEY && bodyObj.etag && bodyObj.version && bodyObj.size > 0) {
    publishedReadingCache.set(bucket, {
      etag: bodyObj.etag,
      version: bodyObj.version,
      size: bodyObj.size,
      automated: result.automated === true,
      podcastSourcesChecked: result.podcast_sources_checked === true,
      runCompletedAt: result.run_completed_at || "",
      factsSignature,
      recent,
      filtered,
    });
  } else {
    publishedReadingCache.delete(bucket);
  }
  return filtered;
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
  maxConcurrency?: number;
  requestCache?: DiscoverRequestProofCache;
  observation?: {
    proofAvailable?(): void;
    proofFailed(error?: unknown): void;
  };
}

export interface BoundedReadingProofStats {
  freshCount: number;
  staleCount: number;
  missingCount: number;
  failedCount: number;
}

// A display window uses the admission already in the official edition. Only a
// request for actual text reads the body. The legacy path has no such edition.
function publicationFilter(
  current: DiscoverCatalogSnapshot, urls?: ReadonlySet<string>, requestCache?: DiscoverRequestProofCache,
) {
  const approved = new Set<string>(), episodes = new Set<string>();
  const chart = currentEdition(current);
  const take = (item: DiscoverCatalogArticle) => {
    if (isAcceptedReading(item) && publicArticleUrl(item.canonical_url)) approved.add(item.canonical_url);
    else if (chart && chartEpisode(item)) episodes.add(item.canonical_url);
  };
  if (urls && requestCache) {
    const byUrl = getSnapshotByUrl(current, requestCache);
    for (const url of urls) for (const item of byUrl.get(url) ?? []) take(item);
  } else {
    for (const item of current.items) if (!urls || urls.has(item.canonical_url)) take(item);
  }
  const eligible: ReadingFilter = card => {
    const url = card.canonical_url || card.url;
    if (typeof url !== "string" || (card.url && card.url !== url) || discoverOwnerPaywallUrl(url) ||
        (typeof card.source_domain === "string" && discoverOwnerPaywallHeld(card.source_domain))) return false;
    return card.content_kind === "podcast_episode" ? episodes.has(url) && !approved.has(url) : approved.has(url);
  };
  return {
    ready: true, eligible,
    freshAt: (card: Parameters<ReadingFilter>[0], at: number) => eligible(card) &&
      (card.content_kind !== "podcast_episode" || isFreshProof(new Date(current.run_completed_at || ""), at)),
    stats: { freshCount: approved.size, staleCount: 0, missingCount: 0, failedCount: 0 },
  };
}

export async function prepareBoundedReadingFilter(
  env: ReadingEnv,
  snapshot: DiscoverCatalogSnapshot | undefined,
  options: BoundedReadingProofOptions,
): Promise<{
  ready: boolean;
  eligible: ReadingFilter;
  freshAt: (card: Parameters<ReadingFilter>[0], at: number) => boolean;
  stats: BoundedReadingProofStats;
}> {
  const ownerPermits: ReadingFilter = card =>
    !(typeof card.source_domain === "string" && discoverOwnerPaywallHeld(card.source_domain)) &&
    !(typeof (card.canonical_url || card.url) === "string" && discoverOwnerPaywallUrl(String(card.canonical_url || card.url)));
  const stats: BoundedReadingProofStats = { freshCount: 0, staleCount: 0, missingCount: 0, failedCount: 0 };
  if (env.DISCOVER_PUBLIC_READING !== "true") {
    return { ready: true, eligible: ownerPermits, freshAt: () => true, stats };
  }
  const maxWindowSize = options.maxWindowSize ?? 200;
  let ready = false;
  const keys = new Set<string>();
  const uploads = new Map<string, Date>();
  const bucket = env.CONTENT_BUCKET;
  if (usesPublishedReadingCatalog(env)) {
    try {
      if (options.urls.size > maxWindowSize) throw new Error("related_proof_window_too_large");
      const current = snapshot?.automated === true ? snapshot : await publishedReading(env);
      if (!current) throw new Error("reading_publication_unavailable");
      const result = publicationFilter(current, options.urls, options.requestCache);
      options.observation?.proofAvailable?.();
      return result;
    } catch (error) {
      options.observation?.proofFailed(error);
      return { ready: false, eligible: () => false, freshAt: () => false, stats };
    }
  }
  if (bucket && typeof bucket.head === "function") {
    try {
      if (options.urls.size > maxWindowSize) throw new Error("related_proof_window_too_large");
      const uniqueKeys = [...options.urls].filter(reviewedArticle).map(readingKey);
      let lastTransientError: unknown;
      let transientFailures = 0;
      const headConcurrency = options.maxConcurrency ?? (maxWindowSize <= 20 ? 6 : 16);
      const retryIsolatedHead = uniqueKeys.length > 2;
      for (let i = 0; i < uniqueKeys.length; i += headConcurrency) {
        await Promise.all(uniqueKeys.slice(i, i + headConcurrency).map(async key => {
          let uploaded: Date | null;
          try {
            uploaded = await headReadingProof(bucket, key, options.requestCache);
          } catch (error) {
            if (error instanceof Error && error.message === "invalid_related_r2_proof") {
              throw error;
            }
            if (!retryIsolatedHead) {
              transientFailures += 1;
              lastTransientError = error;
              return;
            }
            // Retry once for isolated transient R2 HEAD errors before dropping only this URL.
            try {
              uploaded = await headReadingProof(bucket, key, options.requestCache);
            } catch (retryError) {
              if (retryError instanceof Error && retryError.message === "invalid_related_r2_proof") {
                throw retryError;
              }
              transientFailures += 1;
              lastTransientError = retryError;
              return;
            }
          }
          if (uploaded) uploads.set(key, uploaded);
          else stats.missingCount += 1;
        }));
      }
      stats.failedCount = transientFailures;
      const outageThreshold = uniqueKeys.length <= 2 ? 1 : Math.max(2, Math.floor(uniqueKeys.length * 0.25));
      if (uniqueKeys.length > 0 && transientFailures >= outageThreshold) {
        throw lastTransientError ?? new Error("discover_proof_head_outage");
      }
      for (const [key, uploaded] of uploads) {
        if (matchesReadingBody(uploaded)) {
          keys.add(key);
          stats.freshCount += 1;
        } else {
          stats.staleCount += 1;
        }
      }
      options.observation?.proofAvailable?.();
      ready = true;
    } catch (error) {
      options.observation?.proofFailed(error);
      console.warn("discover_public_reading_unavailable");
      keys.clear();
      uploads.clear();
    }
  } else {
    options.observation?.proofFailed();
  }
  const eligible: ReadingFilter = card => {
    const url = card.canonical_url || card.url;
    if (!ownerPermits(card)) return false;
    if (card.content_kind === "podcast_episode") {
      return true;
    }
    return typeof url === "string" && reviewedArticle(url) &&
      keys.has(readingKey(url)) &&
      (!card.url || card.url === url);
  };
  const freshAt = (card: Parameters<ReadingFilter>[0]) => {
    if (card.content_kind === "podcast_episode") return true;
    const url = card.canonical_url || card.url;
    return typeof url === "string" && keys.has(readingKey(url));
  };
  return { ready, eligible, freshAt, stats };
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
  const bucket = env.CONTENT_BUCKET;
  if (bucket) {
    try {
      if (usesPublishedReadingCatalog(env)) {
        const current = snapshot?.automated === true ? snapshot : await publishedReading(env);
        if (!current) throw new Error("reading_publication_unavailable");
        return publicationFilter(current);
      }
      let cursor: string | undefined;
      const visited = new Set<string>();
      do {
        observation?.listStarted();
        const page = await bucket.list({prefix: READING_PREFIX, cursor});
        observation?.listed(page.objects.length);
        for (const item of page.objects) {
          if (matchesReadingBody(item.uploaded)) keys.add(item.key);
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
    }
  } else {
    observation?.proofFailed();
  }
  const eligible: ReadingFilter = card => {
    const url = card.canonical_url || card.url;
    if (!ownerPermits(card)) return false;
    if (card.content_kind === "podcast_episode") {
      return true;
    }
    return typeof url === "string" && reviewedArticle(url) &&
      keys.has(readingKey(url)) &&
      (!card.url || card.url === url);
  };
  return { ready, eligible };
}
