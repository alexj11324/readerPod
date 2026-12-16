import type { DiscoverCatalogSnapshot, DiscoverEnv } from "./discover";
import { DISCOVER_CATALOG_R2_KEY } from "./discover-metadata";
import {
  evaluatePaywallPolicy, extractArticleFromHtml, PublicArticleShortfall, recoveryAccess, type ExtractEnv, type WebExtractResponse,
} from "./extract";
import { articleRedirect, publisherAddress } from "./article-address";
import { canonicalizeUrl } from "./article-identity";
import { readBoundedHtml } from "./url-resolver";
import { READING_PREFIX, READING_TTL, readingKey, reviewedArticle, firstPartyArticle, validPublicText } from "./public-reading";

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
  ordinaryScmp?: boolean;
  // A redirect is a new outbound request, not inherited permission.
  beforeRedirect?: () => Promise<boolean>;
}

async function fetchReviewedPage(url: string, env: ExtractEnv, audit: boolean, options?: ReadingRequest) {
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
    if (!next) break;
    const nextPolicy = evaluatePaywallPolicy(next.href, env);
    // articleRedirect has already limited this to the same path and approved
    // slash / www spelling. Never follow a different publisher or admin hold.
    if (nextPolicy.decision !== "open" && !(options?.ordinaryScmp &&
        nextPolicy.decision === "paywall_handoff" && nextPolicy.matchedPublisherDomain === "scmp.com")) break;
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

// An explicit public declaration for an exact SCMP article can clear the
// legacy reader handoff. It cannot authorize Discover or another publisher.
export async function inspectOrdinaryScmpArticle(url: string, env: ExtractEnv): Promise<ReadingInspection> {
  const canonical = canonicalizeUrl(url);
  if (!canonical || !firstPartyArticle(canonical, "scmp.com")) return { reason: "unreviewed_path" };
  try {
    const page = await fetchReviewedPage(canonical, env, true, {
      stage: "free", sourceDomain: "scmp.com", ordinaryScmp: true,
      feedTrailingSlash: new URL(url).pathname.endsWith("/"),
    });
    if (!page.html || !completeHtml(page.html)) return { reason: page.reason || "incomplete_html" };
    const access = recoveryAccess(page.html, page.address).state;
    if (access === "marked" || access === "blocked") return { reason: "access_denied" };
    return await inspectPublicHtml(page.address, page.html, true);
  } catch (error) {
    return { reason: error instanceof Error && error.message === "restricted_article" ? "access_denied" : "unverified" };
  }
}

export async function readPublicArticle(url: string, env: DiscoverEnv) {
  return (await inspectArticle(url, env, false)).article ?? null;
}

export async function runReadingJob(env: DiscoverEnv, job: ReadingJob) {
  const bucket = env.CONTENT_BUCKET;
  if (!bucket || !env.IMPORT_QUEUE) throw new Error("reading_bindings_missing");
  if (job.audit) {
    if (job.urls?.length !== 1) throw new Error("one_audit_url_required");
    const url = job.urls[0];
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
  // Old in-flight work cannot overwrite approved proofs or sweep the new catalog.
  if (env.DISCOVER_AUTOMATIC_READING === "true") return;
  if (!job.urls) {
    const catalog = await (await bucket.get(DISCOVER_CATALOG_R2_KEY))?.json<DiscoverCatalogSnapshot>();
    if (!catalog) throw new Error("reading_catalog_missing");
    const urls = [...new Set(catalog.items.filter(reviewedReadingItem).map(i => i.canonical_url))];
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
    let article: WebExtractResponse | null = null;
    try {
      article = await readPublicArticle(url, env);
    } catch (error) {
      // A later free parser may still see the same shortfall. Do not delete a
      // verified rendered body or reset its TTL. A new restriction still revokes it.
      if (error instanceof PublicArticleShortfall) {
        const stored = await bucket.get(key);
        if (!stored) continue;
        if (Date.now() - stored.uploaded.getTime() < READING_TTL) {
          const prior = await stored.json<WebExtractResponse>().catch(() => null);
          if (prior?.extractor_provider === "firecrawl" && prior.access_state === "public_full" &&
              prior.canonical_url === url && (prior.quality_signals?.word_count ?? 0) >= error.expectedWords * 0.85) continue;
        }
      }
    }
    if (article) await bucket.put(key, JSON.stringify(article), { httpMetadata: { contentType: "application/json" } });
    else await bucket.delete(key);
    console.log("discover_reading_result", new URL(url).hostname, article?.quality_signals?.word_count ?? 0);
  }
}
