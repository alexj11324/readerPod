import { currentBodyReceipt } from "./publication-body-receipt";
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

// Only a completed authoritative check can establish that a selection is empty.
// Return business status even when no diagnostic observer is registered.
export async function prepareReadingFilter(
  env: ReadingEnv, snapshot?: DiscoverCatalogSnapshot,
  observation?: { listStarted(): void; listed(n: number): void; proofReady?(): void; proofFailed(error?: unknown): void },
  // Only an exact ordered window from the current publication may use keyed
  // probes. Refresh does not walk every object in the shared body namespace.
  window?: readonly DiscoverCatalogArticle[],
): Promise<{
  ready: boolean; eligible: ReadingFilter;
  receipt?: (card: Parameters<ReadingFilter>[0], verifiedOwner: string) => string | null;
}> {
  const ownerPermits: ReadingFilter = card =>
    !(typeof card.source_domain === "string" && discoverOwnerPaywallHeld(card.source_domain)) &&
    !(typeof (card.canonical_url || card.url) === "string" && discoverOwnerPaywallUrl(String(card.canonical_url || card.url)));
  if (env.DISCOVER_PUBLIC_READING !== "true") return { ready: true, eligible: ownerPermits };
  let ready = false;
  const keys = new Set<string>();
  // Existing bounded HEAD metadata only, not a persistent or global index.
  const objects = new Map<string, R2Object>();
  let receiptWindow: { snapshot: DiscoverCatalogSnapshot; rows: DiscoverCatalogArticle[] } | undefined;
  const episodes = env.DISCOVER_AUTOMATIC_READING === "true" ? new Set<string>() : undefined;
  const bucket = env.CONTENT_BUCKET;
  let approved: Set<string> | undefined = env.DISCOVER_AUTOMATIC_READING === "true" ? new Set() : undefined;
  if (bucket) {
    try {
      const current = snapshot?.automated !== undefined ? snapshot : await publishedReading(env);
      if (window && (!current?.automated || window.length > 96)) throw new Error("invalid_reading_proof_window");
      if (current) {
        const urls = window && new Set(window.map(item => item.canonical_url));
        const rows = urls ? current.items.filter(item => urls.has(item.canonical_url)) : current.items;
        const acceptedRows = rows.filter(isAcceptedReading);
        approved = new Set(acceptedRows.map(i => i.canonical_url));
        if (window) receiptWindow = { snapshot: current, rows: acceptedRows };
        if (episodes && currentEdition(current)) {
          for (const item of rows) {
            if (chartEpisode(item) && !approved.has(item.canonical_url)) episodes.add(item.canonical_url);
          }
        }
      }
      if (window) {
        if (!approved || !receiptWindow) throw new Error("missing_reading_proof_window");
        const requested = [...new Set([...approved].map(readingKey))];
        const now = Date.now();
        // Worker's simultaneous open connections are limited; don't launch
        // 96 independent body checks or download any body JSON at once.
        for (let at = 0; at < requested.length; at += 6) {
          const group = requested.slice(at, at + 6);
          const results = await Promise.all(group.map(key => bucket.head(key)));
          for (const [i, proof] of results.entries()) {
            if (proof === null) continue;
            if (proof.key !== group[i] || !(proof.uploaded instanceof Date)) throw new Error("invalid_reading_proof");
            if (isFreshProof(proof.uploaded, now)) objects.set(proof.key, proof);
          }
        }
        observation?.proofReady?.();
      } else {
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
      }
      ready = true;
    } catch (error) {
      observation?.proofFailed(error);
      console.warn("discover_public_reading_unavailable");
      keys.clear();
      objects.clear();
      receiptWindow = undefined;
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
      (keys.has(readingKey(url)) || objects.has(readingKey(url))) &&
      (!card.url || card.url === url);
  };
  const receipt = (card: Parameters<ReadingFilter>[0], verifiedOwner: string) => {
    const url = card.canonical_url;
    if (!ready || !receiptWindow || card.content_kind === "podcast_episode" || typeof url !== "string" || !eligible(card)) return null;
    const exact = receiptWindow.rows.filter(row => row.canonical_url === url);
    if (exact.length !== 1) return null;
    const key = readingKey(url), object = objects.get(key);
    return object ? currentBodyReceipt(receiptWindow.snapshot, exact[0], key, object, verifiedOwner) : null;
  };
  return { ready, eligible, ...(receiptWindow ? { receipt } : {}) };
}
