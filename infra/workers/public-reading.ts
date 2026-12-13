import type { DiscoverCatalogArticle, DiscoverCatalogSnapshot } from "./discover";
import type { WebExtractResponse } from "./extract";
import { DISCOVER_CATALOG_R2_KEY } from "./discover-metadata";
import { validateSafePublicHttpUrl } from "./url-safety";
import { sha256HexSync } from "./markdown-content";
import { rssOnly, rssOnlyItem, rssOnlyOrigins } from "./rss-only";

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

export function isAcceptedReading(item: DiscoverCatalogArticle) {
  return item.content_kind === "article" && item.jev_assessed === true &&
    item.jev_triage_action === "pass" && item.jev_content_format === "standalone_essay_or_report";
}

// An authenticated source may nominate articles on its own host. Cross-site
// references retain the smaller, reviewed path registry. Never authorize a URL
// supplied directly by a reader or an arbitrary queue message.
export function publicArticleUrl(url: string) {
  if (!url || url.length > 2048) return false;
  const check = validateSafePublicHttpUrl(url);
  if (!check.ok) return false;
  const u = check.url;
  return u.href === url && u.protocol === "https:" && !u.port && !u.search && !u.hash &&
    u.hostname.includes(".") && !/^[\d.]+$/.test(u.hostname) && !u.hostname.endsWith(".") && !u.hostname.includes(":") &&
    !rssOnly(u.hostname) &&
    u.pathname.length > 1 && !/[?#%\\]|\/\/|\/(?:account|auth|admin|api|login|members?|preview|private|signin|sign-in|subscribe|unlock|wp-admin)(?:\/|$)/i.test(url.slice(8)) &&
    !/\.(?:pdf|xml|rss|atom|json|zip|mp[34]|mov|jpg|jpeg|gif|png|webp)$/i.test(u.pathname);
}

export function firstPartyArticle(url: string, domain: string) {
  return publicArticleUrl(url) && !!domain &&
    new URL(url).hostname.replace(/^www\./, "") === domain.trim().toLowerCase().replace(/^www\./, "");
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

export type ReadingFilter = (card: {canonical_url?: unknown; url?: unknown; content_kind?: unknown}) => boolean;

export async function publishedReading(env: ReadingEnv): Promise<DiscoverCatalogSnapshot | null> {
  if (env.DISCOVER_AUTOMATIC_READING !== "true" || !env.CONTENT_BUCKET) return null;
  const [obj, facts] = await Promise.all([env.CONTENT_BUCKET.get(PUBLISHED_READING_KEY), rssOnlyOrigins(env.CONTENT_BUCKET)]);
  if (!obj) {
    // First rollout only. Restrict the previous serving set to the same
    // editorial predicate for feeds, personalized results and direct opens.
    const prior = await (await env.CONTENT_BUCKET.get(DISCOVER_CATALOG_R2_KEY))?.json<DiscoverCatalogSnapshot>();
    if (!Array.isArray(prior?.items) || prior.collection_only) return null;
    const items = prior.items.filter(i => i.content_kind === "podcast_episode" ||
      (reviewedArticle(i.canonical_url) && isAcceptedReading(i) && !rssOnlyItem(i, facts)));
    return { ...prior, items, item_count: items.length, automated: false };
  }
  const result = await obj.json<DiscoverCatalogSnapshot>();
  if (!result.automated || !Array.isArray(result.items)) throw new Error("invalid_reading_publication");
  const items = result.items.filter(i => i.content_kind === "podcast_episode" || !rssOnlyItem(i, facts));
  return { ...result, items, item_count: items.length };
}

export async function readingFilter(env: ReadingEnv, snapshot?: DiscoverCatalogSnapshot): Promise<ReadingFilter> {
  if (env.DISCOVER_PUBLIC_READING !== "true") return () => true;
  const keys = new Set<string>();
  const bucket = env.CONTENT_BUCKET;
  let approved: Set<string> | undefined = env.DISCOVER_AUTOMATIC_READING === "true" ? new Set() : undefined;
  if (bucket) {
    try {
      const current = snapshot?.automated !== undefined ? snapshot : await publishedReading(env);
      if (current) approved = new Set(current.items.filter(isAcceptedReading).map(i => i.canonical_url));
      let cursor: string | undefined;
      do {
        const page = await bucket.list({prefix: READING_PREFIX, cursor});
        for (const item of page.objects) {
          if (isFreshProof(item.uploaded)) keys.add(item.key);
        }
        cursor = page.truncated ? page.cursor : undefined;
      } while (cursor);
    } catch {
      console.warn("discover_public_reading_unavailable");
      keys.clear();
    }
  }
  return card => {
    if (card.content_kind === "podcast_episode") return true;
    const url = card.canonical_url || card.url;
    return typeof url === "string" && (approved ? approved.has(url) && publicArticleUrl(url) : reviewedArticle(url)) &&
      keys.has(readingKey(url)) &&
      (!card.url || card.url === url);
  };
}
