// One paid path for daily and operator recovery. Reader, feed and author requests
// have no authority to supply a URL or grant a spending decision.
import { dailyLimit, readAllowance, reserveRecovery, type AllowanceEnv } from "./firecrawl-allowance";
import { edgeAIGatewayMetadata } from "./ai/gateway-metadata";
import { resolveFirecrawlTransport, type FirecrawlEnv } from "./author-firecrawl";
import {
  EdgeBudgetAdmissionGuard, isEdgeCostKillSwitchActive, resolveEdgeSafetyLimits, type CostGuardEnv,
} from "./cost-budget-guard";
import type { DiscoverCatalogArticle, DiscoverCatalogSnapshot, DiscoverEnv } from "./discover";
import { qualifiesForRecovery } from "./reading-policy";
import { activeReadingSources } from "./reading-catalog";
import { DISCOVER_CATALOG_R2_KEY } from "./discover-metadata";
import { inspectPublicHtml, inspectRecoveryOrigin, reviewedReadingItem } from "./discover-reading";
import { evaluatePaywallPolicy, type WebExtractResponse } from "./extract";
import { JEV_ARTICLE_INTEL_VERSION } from "./jev";
import { READING_PREFIX, READING_TTL, readingKey, reviewedArticle, isArchive, recentlyVerified, validPublicText, readingDigest, storedArticleDigests } from "./public-reading";
import { readBoundedHtml } from "./url-resolver";

export type FirecrawlOperatorJob =
  | { kind: "firecrawl_credit_check" }
  | { kind: "public_article_recovery_plan"; day: string }
  | { kind: "public_article_recovery"; digest: string; day: string };

export type RecoveryEnv = DiscoverEnv & FirecrawlEnv & CostGuardEnv & AllowanceEnv & {
  FIRECRAWL_RECOVERY_ALIASES?: string;
  FIRECRAWL_DAILY_ENABLED?: string;
};

const PREFIX = "ops/firecrawl-recovery/v1/";
const today = () => new Date().toISOString().slice(0, 10);
const WEEK = 7 * 86400_000;

function gateways(env: RecoveryEnv) {
  const aliases = [...new Set((env.FIRECRAWL_RECOVERY_ALIASES ?? "").split(",").map(s => s.trim()))];
  if (aliases.length > 5 || aliases.some(a => !/^[a-zA-Z0-9_-]{1,32}$/.test(a))) return [];
  return aliases.flatMap((alias, slot) => {
    const route = resolveFirecrawlTransport({ ...env, CF_AIG_BYOK_ALIAS: alias });
    if (route.mode !== "cf_ai_gateway_byok" || route.providerSlug !== "custom-firecrawl") return [];
    return [{ ...route, slot }];
  });
}
type Route = ReturnType<typeof gateways>[number];

interface GatewayResponse {
  success?: boolean;
  code?: string;
  jobId?: string;
  data?: {
    remainingCredits?: number;
    planCredits?: number;
    rawHtml?: string;
    metadata?: { statusCode?: number; url?: string; sourceURL?: string };
  };
}

async function request(route: Route, url?: string, automatic = false) {
  const path = url ? "/scrape" : "/team/credit-usage";
  const action = url ? "firecrawl_public_scrape" : "firecrawl_credit_check";
  let status = 0;
  try {
    const response = await fetch(route.baseUrl + path, {
      method: url ? "POST" : "GET", redirect: "error", credentials: "omit",
      signal: AbortSignal.timeout(url ? 20_000 : 5_000),
      headers: {
        ...route.headers,
        "cf-aig-skip-cache": "true",
        "cf-aig-collect-log-payload": "false",
        "cf-aig-max-attempts": "1",
        "cf-aig-metadata": edgeAIGatewayMetadata(action, automatic ? "system_public_recovery" : "operator_public_recovery", { slot: String(route.slot) }),
      },
      ...(url ? { body: JSON.stringify({
        url, formats: ["rawHtml"], proxy: "basic", onlyMainContent: false,
        storeInCache: false, maxAge: 0, timeout: 15_000, parsers: [],
      }) } : {}),
    });
    status = response.status;
    const limit = url && response.ok ? 4_000_000 : 8192;
    const raw = await readBoundedHtml(response, limit, 5000);
    if (new TextEncoder().encode(raw).length >= limit) return { status };
    const payload = JSON.parse(raw) as GatewayResponse;
    return { status, payload };
  } catch {
    // A plain-text 429 is still a rate limit. Preserve status without logging upstream data.
    return { status };
  }
}

async function credits(route: Route, automatic = false) {
  const { status, payload } = await request(route, undefined, automatic);
  const data = status === 200 && payload?.success === true ? payload.data : undefined;
  const remaining = data?.remainingCredits;
  return {
    slot: route.slot, status,
    remaining: typeof remaining === "number" && Number.isSafeInteger(remaining) ? remaining : null,
    plan: Number.isSafeInteger(data?.planCredits) ? data?.planCredits : null,
  };
}

// A plan is an inventory of possible free rechecks. It cannot dispatch jobs or
// confer permission to spend. Recovery re-reads the catalog and source status.
async function previewRecovery(env: RecoveryEnv, bucket: R2Bucket, day: string) {
  const prefix = PREFIX + day + "/";
  const snapshot = await bucket.get(DISCOVER_CATALOG_R2_KEY);
  if (!snapshot?.etag || Date.now() - snapshot.uploaded.getTime() >= READING_TTL) {
    await bucket.put(prefix + "plan.json", JSON.stringify({ checked_at: new Date().toISOString(), error: "stale_catalog", candidates: [] }));
    return;
  }
  const catalog = await snapshot.json<DiscoverCatalogSnapshot>();
  const { reserved: reservations, remaining, historyRemaining, used30d } = await readAllowance(bucket, day, env);
  // A cold Django read can time out. Only repeat the read-only directory lookup.
  const active = await activeReadingSources(env) ?? await activeReadingSources(env);
  if (!active) {
    await bucket.put(prefix + "plan.json", JSON.stringify({
      checked_at: new Date().toISOString(), error: "source_directory_unavailable", candidates: [],
    }));
    return;
  }
  const settled = await storedArticleDigests(bucket);
  const fresh = new Set<string>();
  let cursor: string | undefined;
  do {
    const page = await bucket.list({ prefix: READING_PREFIX, cursor });
    for (const o of page.objects) if (Date.now() - o.uploaded.getTime() < READING_TTL) fresh.add(o.key);
    cursor = page.truncated ? page.cursor : undefined;
  } while (cursor);
  const seen = new Set<string>();
  const ranked: {digest: string; score: number}[] = [];
  let cached = 0, priorVersion = 0, sourceExcluded = 0;
  for (const item of catalog.items) {
    if (!reviewedReadingItem(item)) continue;
    const key = readingKey(item.canonical_url);
    if (seen.has(key)) continue;
    seen.add(key);
    if (settled.has(readingDigest(item.canonical_url)) || fresh.has(key)) { cached++; continue; }
    if (!active(item, true) || evaluatePaywallPolicy(item.canonical_url, env).decision !== "open") { sourceExcluded++; continue; }
    if (item.jev_intel_version !== JEV_ARTICLE_INTEL_VERSION) { priorVersion++; continue; }
    if (await qualifiesForRecovery(item)) {
      ranked.push({ digest: key.slice(READING_PREFIX.length), score: item.jev_composite_score! });
    }
  }
  const candidates: typeof ranked = [];
  for (const item of ranked.sort((a,b) => b.score - a.score || a.digest.localeCompare(b.digest))) {
    if (candidates.length >= remaining) break;
    if (reservations.includes(item.digest)) continue;
    const prior = await bucket.get(PREFIX + "recent/" + item.digest);
    if (!prior || (prior.etag && Date.now() - prior.uploaded.getTime() >= WEEK)) candidates.push(item);
  }
  if (day !== today() || (await bucket.get(DISCOVER_CATALOG_R2_KEY))?.etag !== snapshot.etag) return;
  await bucket.put(prefix + "plan.json", JSON.stringify({
    checked_at: new Date().toISOString(), catalog_at: catalog.generated_at, reviewed: seen.size,
    cached, missing: seen.size - cached, source_excluded: sourceExcluded, prior_version: priorVersion,
    below_gate: seen.size - cached - sourceExcluded - priorVersion - ranked.length, high_value: ranked.length,
    remaining, history_remaining: historyRemaining, used_30d: used30d, candidates,
  }));
}

interface ScheduledArticle {
  item: DiscoverCatalogArticle;
  stillEligible: () => Promise<boolean>;
}

// Only a verified entry from the sealed daily plan reaches this internal function.
export async function recoverScheduledArticle(env: RecoveryEnv, day: string, entry: ScheduledArticle) {
  if (day !== today() || env.DISCOVER_AUTOMATIC_READING !== "true" || env.DISCOVER_PUBLIC_READING !== "true" ||
      env.FIRECRAWL_DAILY_ENABLED !== "true" || !env.CONTENT_BUCKET || isEdgeCostKillSwitchActive(env)) return "disabled";
  return recover(env, env.CONTENT_BUCKET, gateways(env), day, readingDigest(entry.item.canonical_url), entry);
}

async function recover(env: RecoveryEnv, bucket: R2Bucket, routes: Route[], day: string, digest: string, scheduled?: ScheduledArticle) {
  const limit = dailyLimit(env);
  if (!limit) return "disabled";
  if (!scheduled && (await storedArticleDigests(bucket)).has(digest)) return "settled";
  const key = READING_PREFIX + digest;
  const existing = await bucket.get(key);
  if (existing) {
    if (!scheduled) {
      const body = await existing.json<WebExtractResponse>().catch(() => null);
      if (body?.canonical_url && readingDigest(body.canonical_url) === digest && validPublicText(body, body.canonical_url)) return "cached";
    }
    if (!existing.etag) return "changed";
    if (scheduled && recentlyVerified(existing.uploaded) &&
        validPublicText(await existing.json<WebExtractResponse>().catch(() => null), scheduled.item.canonical_url)) {
      return "cached";
    }
  }
  const snapshot = await bucket.get(DISCOVER_CATALOG_R2_KEY);
  if (!snapshot?.etag || Date.now() - snapshot.uploaded.getTime() >= READING_TTL) return "stale_catalog";
  const catalog = await snapshot.json<DiscoverCatalogSnapshot>();
  if (catalog.run_completed_at && !(Date.now() - Date.parse(catalog.run_completed_at) < READING_TTL)) return "stale_catalog";
  const item = scheduled?.item ?? catalog.items.find(i => reviewedArticle(i.canonical_url) && readingKey(i.canonical_url) === key);
  if (!item) return "not_eligible";
  if (!await qualifiesForRecovery(item)) return "jev_ineligible";
  const url = item.canonical_url;
  if (evaluatePaywallPolicy(url, env).decision !== "open") return "policy";
  const active = async () => scheduled ? scheduled.stillEligible() : (await activeReadingSources(env))?.(item, true);
  const unchanged = async () => scheduled ? day === today() :
    (await bucket.get(DISCOVER_CATALOG_R2_KEY))?.etag === snapshot.etag;
  const state = await active();
  if (state === undefined) return "source_directory_unavailable";
  if (!state) return scheduled ? "eligibility_changed" : "inactive_source";

  const publish = async (article: WebExtractResponse) => {
    if (!await active() || !await unchanged()) return "changed";
    const saved = await bucket.put(key, JSON.stringify(article), {
      onlyIf: existing ? { etagMatches: existing.etag } : { etagDoesNotMatch: "*" },
      httpMetadata: { contentType: "application/json" },
      customMetadata: { words: String(article.quality_signals?.word_count ?? 0) },
    });
    return saved ? "saved" : "changed";
  };
  const beforeOutbound = async () => day === today() && await unchanged() && (await active()) === true;
  const publisher = {
    sourceDomain: scheduled?.item.source_domain, feedTrailingSlash: scheduled?.item.feed_trailing_slash,
    beforeRedirect: beforeOutbound,
  };
  const origin = await inspectRecoveryOrigin(url, env, { ...publisher, stage: "recovery" });
  if (origin.reason === "public_full") return publish(origin.article);
  if (origin.reason === "stop") return "not_recoverable";
  const previous = await bucket.get(PREFIX + "recent/" + digest);
  if (previous && (!previous.etag || Date.now() - previous.uploaded.getTime() < WEEK)) return "cooldown";

  const guard = new EdgeBudgetAdmissionGuard({
    defaultLimits: resolveEdgeSafetyLimits(env), killSwitchEnvValue: env.COST_KILL_SWITCH,
  });
  let attempts = 0;
  for (const route of routes) {
    const balance = await credits(route, !!scheduled);
    if (balance.remaining === null) return "credit_check_failed";
    if (balance.remaining <= 0) continue;
    const reservation = guard.reserve({
      skuId: "firecrawl:cloud", context: "ops", action: scheduled ? "system_public_recovery" : "operator_public_recovery",
      estimatedUnits: 1, allowPaidFallback: true, routedViaGateway: true,
      gatewayEndpoint: route.baseUrl + "/scrape", retryCount: attempts, timeoutSeconds: 20,
    });
    let reconciled = false;
    let status = 0;
    let payload: GatewayResponse | undefined;
    try {
      if (!await unchanged() ||
          (await bucket.get(key))?.etag !== existing?.etag || !await active()) return "changed";
      if (attempts === 0 && !await reserveRecovery(bucket, day, digest, env, isArchive(item), previous?.etag)) return "duplicate_or_capped";
      if (day !== today()) return "expired";
      // The first slot reservation performs asynchronous storage I/O. It is
      // not authorization. Keep its conservative ledger on a lost approval.
      if (attempts === 0 && !await beforeOutbound()) return "changed";
      ({ status, payload } = await request(route, url, !!scheduled));
      const exhausted = status === 402 && payload?.success === false && payload.code === "insufficient_credits" && !payload.jobId && !payload.data;
      const success = status === 200 && payload?.success === true;
      const noCreditCharged = exhausted || status === 0 || status === 429;
      guard.reconcile(reservation.reservationId, {
        actualUnits: noCreditCharged ? 0 : 1,
        succeeded: success,
        cancelled: noCreditCharged,
      });
      reconciled = true;
    } finally {
      if (!reconciled) {
        guard.reconcile(reservation.reservationId, {
          succeeded: false,
          cancelled: true,
          reason: "aborted_before_firecrawl_scrape",
        });
      }
    }
    const exhausted = status === 402 && payload?.success === false && payload.code === "insufficient_credits" && !payload.jobId && !payload.data;
    const success = status === 200 && payload?.success === true;
    await bucket.put(PREFIX + day + "/" + digest + "-" + attempts + ".json", JSON.stringify({
      slot: route.slot, status, exhausted, scheduled: !!scheduled, checked_at: new Date().toISOString(),
    }), { onlyIf: { etagDoesNotMatch: "*" } });
    attempts++;
    if (exhausted && attempts === 1) continue;
    const data = payload?.data;
    const meta = data?.metadata;
    if (!success || meta?.statusCode !== 200 || meta.sourceURL !== url ||
        (meta.url !== url && meta.url !== url + "/") || typeof data?.rawHtml !== "string") return "provider_failed";
    const rendered = await inspectPublicHtml(url, data.rawHtml, true).catch(() => null);
    const article = rendered?.article;
    if (!article) return rendered?.reason === "declared_paid" ? "still_restricted" : "failed_verification";
    let expectedWords = origin.expectedWords;
    if (origin.reason === "marked") {
      // Provider HTML alone can never override a contrary publisher declaration.
      if (!await beforeOutbound()) return "changed";
      const confirmation = await inspectRecoveryOrigin(url, env, { ...publisher, stage: "confirm" });
      if (confirmation.reason === "public_full") {
        return (confirmation.article.quality_signals?.word_count ?? 0) >= expectedWords * 0.85
          ? publish(confirmation.article) : "failed_verification";
      }
      if (confirmation.reason !== "shortfall") return "access_conflict";
      expectedWords = Math.max(expectedWords, confirmation.expectedWords);
    }
    if ((article.quality_signals?.word_count ?? 0) >= expectedWords * 0.85) {
      return publish({ ...article, extractor_provider: "firecrawl" });
    }
    return "failed_verification";
  }
  return "no_credits";
}

export async function runFirecrawlOperator(env: RecoveryEnv, job: FirecrawlOperatorJob) {
  const bucket = env.CONTENT_BUCKET;
  if (!bucket || isEdgeCostKillSwitchActive(env)) return;
  if (job.kind === "public_article_recovery_plan") {
    if (job.day === today() && env.DISCOVER_PUBLIC_READING === "true") await previewRecovery(env, bucket, job.day);
    return;
  }
  const routes = gateways(env);
  if (!routes.length) return;
  if (job.kind === "firecrawl_credit_check") {
    const results = [];
    for (const route of routes) {
      const result = await credits(route);
      results.push(result);
      if (result.status === 429) break;
    }
    await bucket.put(PREFIX + "balances.json", JSON.stringify({ checked_at: new Date().toISOString(), results }));
  } else if (job.kind === "public_article_recovery" && env.DISCOVER_PUBLIC_READING === "true") {
    if (job.day !== today() || typeof job.digest !== "string" || !/^[a-f0-9]{64}$/.test(job.digest)) return;
    const outcome = await recover(env, bucket, routes, job.day, job.digest);
    // Keep negative controls auditable without collecting article URLs or text.
    await bucket.put(PREFIX + job.day + "/outcomes/" + outcome + "/" + job.digest, JSON.stringify({
      checked_at: new Date().toISOString(),
    }), { onlyIf: { etagDoesNotMatch: "*" } });
  }
}
