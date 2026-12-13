import { sha256HexSync } from "./markdown-content";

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

interface ReadingEnv {
  CONTENT_BUCKET?: R2Bucket;
  DISCOVER_PUBLIC_READING?: string;
}

export type ReadingFilter = (card: {canonical_url?: unknown; url?: unknown; content_kind?: unknown}) => boolean;

export async function readingFilter(env: ReadingEnv): Promise<ReadingFilter> {
  if (env.DISCOVER_PUBLIC_READING !== "true") return () => true;
  const keys = new Set<string>();
  const bucket = env.CONTENT_BUCKET;
  if (bucket) {
    try {
      let cursor: string | undefined;
      do {
        const page = await bucket.list({prefix: READING_PREFIX, cursor});
        for (const item of page.objects) {
          if (Date.now() - item.uploaded.getTime() < READING_TTL) keys.add(item.key);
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
    return typeof url === "string" && reviewedArticle(url) && keys.has(readingKey(url)) &&
      (!card.url || card.url === url);
  };
}
