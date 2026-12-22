import type { DiscoverCatalogSnapshot, DiscoverEnv } from "./discover";
import { DISCOVER_CATALOG_R2_KEY } from "./discover-metadata";
import {
  evaluatePaywallPolicy, extractArticleFromHtml, PublicArticleShortfall, recoveryAccess, type WebExtractResponse,
} from "./extract";
import { articleRedirect, publisherAddress } from "./article-address";
import { readBoundedHtml } from "./url-resolver";
import { READING_PREFIX, storedArticleDigests, readingDigest, readingKey, reviewedArticle, firstPartyArticle, validPublicText } from "./public-reading";

export type ReadingJob = { kind: "discover_reading"; urls?: string[]; audit?: boolean };

export function reviewedReadingItem(item: DiscoverCatalogSnapshot["items"][number]) {
  return item.jev_triage_action !== "suppress_from_discover" && reviewedArticle(item.canonical_url);
}

// Only the internal queue can request a dry run. Do not grant a serving exception,
// store the response, or follow tracking links while diagnosing origin failures.
const diagnosticHosts = new Set([
  "www.caixinglobal.com", "www.latimes.com", "www.theglobeandmail.com", "foreignpolicy.com",
  "venturebeat.com", "www.politico.com", "www.nytimes.com", "www.newyorker.com",
  "www.fastcompany.com", "www.inc.com", "www.project-syndicate.org", "www.nationalgeographic.com",
  "www.axios.com", "www.businessinsider.com", "www.forbes.com", "www.cnn.com", "www.marketwatch.com",
  "www.newscientist.com", "www.newstatesman.com", "www.scientificamerican.com", "www.thehindu.com",
  "www.vanityfair.com", "fortune.com",
]);

function diagnosticUrl(url: string): boolean {
  try {
    const u = new URL(url);
    return u.protocol === "https:" && !u.username && !u.password && !u.port && !u.search && !u.hash &&
      diagnosticHosts.has(u.hostname) &&
      (/^\/[a-zA-Z0-9_-]+\/[a-zA-Z0-9_./-]+$/.test(u.pathname) ||
        (["www.businessinsider.com", "www.vanityfair.com"].includes(u.hostname) && /^\/[a-z0-9-]{25,}$/.test(u.pathname))) &&
      !/preview|unlock|subscribe|login|account|sign-in|\/api\//i.test(u.pathname);
  } catch { return false; }
}

type ReadingInspection = { reason: string; article?: WebExtractResponse };

// Scripts may follow </html>. Reject a capped response even if it contains a closing tag.
function completeHtml(html: string) {
  return new TextEncoder().encode(html).length < 2_000_000 && /<\/html>/i.test(html);
}

interface ReadingRequest {
  stage: "free" | "recovery" | "confirm";
  sourceDomain?: string;
  feedTrailingSlash?: boolean;
  // A redirect is a new outbound request, not inherited permission.
  beforeRedirect?: () => Promise<boolean>;
}

async function fetchReviewedPage(url: string, env: DiscoverEnv, audit: boolean, options?: ReadingRequest) {
  const sourceDomain = options?.sourceDomain;
  const firstParty = sourceDomain && firstPartyArticle(url, sourceDomain) ? sourceDomain : undefined;
  if (!firstParty && !reviewedArticle(url) && !(audit && diagnosticUrl(url))) return { reason: "unreviewed_path" };
  const policy = evaluatePaywallPolicy(url, env);
  if (policy.decision === "blocklisted" || (!audit && policy.decision !== "open")) return { reason: "policy" };
  const request = (target: string) => fetch(target, {
    redirect: "manual", credentials: "omit", signal: AbortSignal.timeout(10000),
    headers: { Accept: "text/html", "User-Agent": "ReaderPod/1.0 (+https://getreaderpod.app)" },
  });
  const initial = new URL(publisherAddress(url, !!firstParty && options?.feedTrailingSlash));
  let current = initial;
  let res = await request(current.href);
  // A change of host is only a free reading opportunity. Payment and
  // confirmation remain bound to the publisher on the original catalog item.
  for (let hop = 0; hop < 2 && res.status >= 300 && res.status < 400; hop++) {
    const next = articleRedirect(initial, current, res.status, res.headers.get("location"),
      options?.stage === "free" ? firstParty : undefined);
    if (!next || evaluatePaywallPolicy(next.href, env).decision !== "open") break;
    await res.body?.cancel().catch(() => {});
    if (options?.beforeRedirect && !(await options.beforeRedirect())) return { reason: "eligibility_changed" };
    current = next;
    res = await request(current.href);
  }
  if (res.status !== 200) return { reason: "http_" + res.status };
  if (!/^text\/html\b/i.test(res.headers.get("content-type") || "")) return { reason: "not_html" };
  const html = await readBoundedHtml(res, 2_000_000, 8000);
  return { html, address: current.href, movedHost: current.hostname !== initial.hostname, requireFreeDeclaration: policy.isKnownPaywalled };
}

async function inspectArticle(url: string, env: DiscoverEnv, audit: boolean): Promise<ReadingInspection> {
  const page = await fetchReviewedPage(url, env, audit);
  if (page.html === undefined) return { reason: page.reason };
  return inspectPublicHtml(url, page.html, page.requireFreeDeclaration);
}

type RecoveryOrigin =
  | { reason: "stop"; detail?: string }
  | { reason: "public_full"; article: WebExtractResponse }
  | { reason: "shortfall" | "marked"; expectedWords: number };

// This check cannot grant access. A subscription label on an otherwise
// accessible article is distinct from an HTTP denial, login or bot challenge.
export async function inspectRecoveryOrigin(url: string, env: DiscoverEnv, options: ReadingRequest): Promise<RecoveryOrigin> {
  try {
    const page = await fetchReviewedPage(url, env, false, options);
    if (!page.html || !completeHtml(page.html)) return { reason: "stop", detail: page.reason || "incomplete_html" };
    const access = recoveryAccess(page.html, page.address);
    if (access.state === "blocked" || (options.stage === "confirm" && access.state !== "free") ||
        (page.movedHost && access.state === "marked")) return { reason: "stop", detail: "access_denied" };
    if (access.state === "marked") return { reason: "marked", expectedWords: access.expectedWords };
    try {
      // Resolve canonical declarations and relative assets at the actual
      // document, then bind the verified result to the unchanged catalog key.
      const { article } = await inspectPublicHtml(page.address, page.html, page.requireFreeDeclaration);
      if (article) return { reason: "public_full", article: { ...article, canonical_url: url } };
    } catch (error) {
      if (!page.movedHost && access.state === "free" && error instanceof PublicArticleShortfall) {
        return { reason: "shortfall", expectedWords: Math.max(access.expectedWords, error.expectedWords) };
      }
      if (error instanceof Error && error.message === "restricted_article") return { reason: "stop", detail: "access_denied" };
    }
  } catch { return { reason: "stop", detail: "transient" }; }
  return { reason: "stop", detail: "incomplete_article" };
}

export async function inspectPublicHtml(url: string, html: string, requireFreeDeclaration: boolean): Promise<ReadingInspection> {
  if (!completeHtml(html)) return { reason: "incomplete_html" };
  if (/"isAccessibleForFree"\s*:\s*"?false/i.test(html)) return { reason: "declared_paid" };
  if (requireFreeDeclaration && recoveryAccess(html, url).state !== "free") {
    return { reason: "no_free_declaration" };
  }
  const result = await extractArticleFromHtml(html, url, true);
  const canonical = new URL(result.canonical_url || url);
  const candidate = new URL(url);
  const article = { ...result, canonical_url: url };
  if (!validPublicText(article, url) || canonical.origin !== candidate.origin || canonical.pathname.replace(/\/$/, "") !== candidate.pathname.replace(/\/$/, "")) return { reason: "incomplete_article" };
  return { reason: "public_full", article };
}

export async function readPublicArticle(url: string, env: DiscoverEnv) {
  return (await inspectArticle(url, env, false)).article ?? null;
}

export async function runReadingJob(env: DiscoverEnv, job: ReadingJob) {
  const bucket = env.CONTENT_BUCKET;
  if (!bucket || !env.IMPORT_QUEUE) throw new Error("reading_bindings_missing");
  // 文章首次收录成功后，禁止再次检查文章状态或回源。只有管理员明确撤回或更新才能改变已收录版本。
  if (!job.audit && env.DISCOVER_AUTOMATIC_READING === "true") return;
  const settled = await storedArticleDigests(bucket);
  if (job.audit) {
    if (job.urls?.length !== 1) throw new Error("one_audit_url_required");
    const url = job.urls[0];
    if (settled.has(readingDigest(url)) || await bucket.get(readingKey(url))) return;
    const result = await inspectArticle(url, env, true).catch((error: Error) => ({
      reason: ["restricted_article", "incomplete_article", "body_timeout"].includes(error.message)
        ? error.message : error.name === "TimeoutError" ? "timeout" : "fetch_or_parse_failed",
      article: undefined,
    }));
    // Outcome and URL digest only. No article body, user data or query parameters.
    await bucket.put("discover/reading-audit/v1/" + result.reason + "/" + readingKey(url).slice(READING_PREFIX.length),
      JSON.stringify({ checked_at: new Date().toISOString(), words: result.article?.quality_signals?.word_count ?? 0 }));
    return;
  }
  if (!job.urls) {
    const catalog = await (await bucket.get(DISCOVER_CATALOG_R2_KEY))?.json<DiscoverCatalogSnapshot>();
    if (!catalog) throw new Error("reading_catalog_missing");
    const urls = [...new Set(catalog.items.filter(reviewedReadingItem).map(i => i.canonical_url))]
      .filter(url => !settled.has(readingDigest(url)));
    for (let i = 0; i < urls.length; i += 100) {
      await env.IMPORT_QUEUE.sendBatch(urls.slice(i, i + 100).map((url, j) => ({
        body: { kind: "discover_reading", urls: [url] }, delaySeconds: Math.min(900, (i + j) * 2),
      })));
    }
    console.log("discover_reading_queued", urls.length);
    return;
  }
  for (const url of job.urls) {
    if (!reviewedArticle(url) || settled.has(readingDigest(url))) continue;
    const key = readingKey(url);
    const existing = await bucket.get(key);
    if (existing && validPublicText(await existing.json<WebExtractResponse>().catch(() => null), url)) continue;
    const article = await readPublicArticle(url, env).catch(() => null);
    if (article) await bucket.put(key, JSON.stringify(article), {
      httpMetadata: { contentType: "application/json" },
      onlyIf: existing ? { etagMatches: existing.etag } : { etagDoesNotMatch: "*" },
    });
    console.log("discover_reading_result", new URL(url).hostname, article?.quality_signals?.word_count ?? 0);
  }
}
