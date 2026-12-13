import type { DiscoverCatalogSnapshot, DiscoverEnv } from "./discover";
import { DISCOVER_CATALOG_R2_KEY } from "./discover-metadata";
import { evaluatePaywallPolicy, extractArticleFromHtml } from "./extract";
import { readBoundedHtml } from "./url-resolver";
import { READING_PREFIX, READING_TTL, readingKey, reviewedArticle } from "./public-reading";

export type ReadingJob = { kind: "discover_reading"; urls?: string[] };

export async function readPublicArticle(url: string, env: DiscoverEnv) {
  if (!reviewedArticle(url) || evaluatePaywallPolicy(url, env).decision !== "open") return null;
  const request = (target: string) => fetch(target, {
    redirect: "manual", credentials: "omit", signal: AbortSignal.timeout(10000),
    headers: { Accept: "text/html", "User-Agent": "ReaderPod/1.0 (+https://getreaderpod.app)" },
  });
  let res = await request(url);
  // A catalog URL omits the trailing slash. Never follow a different path or host.
  if ([301, 302, 307, 308].includes(res.status) && res.headers.get("location") &&
      new URL(res.headers.get("location")!, url).href === url + "/") {
    res = await request(url + "/");
  }
  if (res.status !== 200 || !/^text\/html\b/i.test(res.headers.get("content-type") || "")) return null;
  const html = await readBoundedHtml(res, 2_000_000, 8000);
  if (!/<\/html>\s*(?:<!--[\s\S]*?-->\s*)*$/i.test(html)) return null;
  const result = await extractArticleFromHtml(html, url, true);
  const path = (s: string) => new URL(s).pathname.replace(/\/$/, "");
  if (result.access_state !== "public_full" || !result.markdown_body ||
      (result.quality_signals?.word_count ?? 0) < 200 ||
      result.blocks.filter(b => (b.plain_text || "").length > 60).length < 3 ||
      path(result.canonical_url || url) !== path(url)) return null;
  return { ...result, canonical_url: url };
}

export async function runReadingJob(env: DiscoverEnv, job: ReadingJob) {
  const bucket = env.CONTENT_BUCKET;
  if (!bucket || !env.IMPORT_QUEUE) throw new Error("reading_bindings_missing");
  if (!job.urls) {
    const catalog = await (await bucket.get(DISCOVER_CATALOG_R2_KEY))?.json<DiscoverCatalogSnapshot>();
    if (!catalog) throw new Error("reading_catalog_missing");
    const urls = [...new Set(catalog.items.filter(i => i.jev_triage_action !== "suppress_from_discover" &&
      reviewedArticle(i.canonical_url)).map(i => i.canonical_url))];
    const keys = new Set(urls.map(readingKey));
    let cursor: string | undefined;
    do {
      const page = await bucket.list({ prefix: READING_PREFIX, cursor });
      const stale = page.objects.filter(o => !keys.has(o.key) || Date.now() - o.uploaded.getTime() >= READING_TTL);
      if (stale.length) await bucket.delete(stale.map(o => o.key));
      cursor = page.truncated ? page.cursor : undefined;
    } while (cursor);
    for (let i = 0; i < urls.length; i += 100) {
      await env.IMPORT_QUEUE.sendBatch(urls.slice(i, i + 100).map((url, j) => ({
        body: { kind: "discover_reading", urls: [url] }, delaySeconds: Math.min(900, (i + j) * 2),
      })));
    }
    console.log("discover_reading_queued", urls.length);
    return;
  }
  for (const url of job.urls) {
    if (!reviewedArticle(url)) continue;
    const key = readingKey(url);
    const article = await readPublicArticle(url, env).catch(() => null);
    if (article) await bucket.put(key, JSON.stringify(article), { httpMetadata: { contentType: "application/json" } });
    else await bucket.delete(key);
    console.log("discover_reading_result", new URL(url).hostname, article?.quality_signals?.word_count ?? 0);
  }
}
