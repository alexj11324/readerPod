// Operator-only recovery. Never called by the daily sweep, reader API or author jobs.
import { edgeAIGatewayMetadata } from "./ai/gateway-metadata";
import { resolveFirecrawlTransport, type FirecrawlEnv } from "./author-firecrawl";
import {
  EdgeBudgetAdmissionGuard, isEdgeCostKillSwitchActive, resolveEdgeSafetyLimits, type CostGuardEnv,
} from "./cost-budget-guard";
import { CURATED_DISCOVER_SOURCES, mergeDiscoverSourceDirectories, type DiscoverCatalogSnapshot, type DiscoverEnv } from "./discover";
import { fetchDiscoverCatalogSourceDirectory } from "./discover-catalog-sync";
import { DISCOVER_CATALOG_R2_KEY } from "./discover-metadata";
import { inspectPublicHtml, readPublicArticle } from "./discover-reading";
import { evaluatePaywallPolicy, PublicArticleShortfall } from "./extract";
import { READING_PREFIX, READING_TTL, readingKey, reviewedArticle } from "./public-reading";
import { readBoundedHtml } from "./url-resolver";

export type FirecrawlOperatorJob =
  | { kind: "firecrawl_credit_check" }
  | { kind: "public_article_recovery"; digest: string; day: string };

type RecoveryEnv = DiscoverEnv & FirecrawlEnv & CostGuardEnv & {
  FIRECRAWL_RECOVERY_ALIASES?: string;
  FIRECRAWL_RECOVERY_DAILY_CAP?: string;
};

const PREFIX = "ops/firecrawl-recovery/v1/";
const today = () => new Date().toISOString().slice(0, 10);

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

async function request(route: Route, url?: string) {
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
        "cf-aig-max-attempts": "1",
        "cf-aig-metadata": edgeAIGatewayMetadata(action, "operator_public_recovery", { slot: String(route.slot) }),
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

async function credits(route: Route) {
  const { status, payload } = await request(route);
  const data = status === 200 && payload?.success === true ? payload.data : undefined;
  const remaining = data?.remainingCredits;
  return {
    slot: route.slot, status,
    remaining: typeof remaining === "number" && Number.isSafeInteger(remaining) ? remaining : null,
    plan: Number.isSafeInteger(data?.planCredits) ? data?.planCredits : null,
  };
}

// One CAS ledger across all aliases. Do not return a slot on timeout or after
// redelivery. A lost race can only reduce spend.
async function reserve(bucket: R2Bucket, day: string, digest: string, limit: number) {
  const key = PREFIX + day + "/reservations.json";
  const current = await bucket.get(key);
  if (current && !current.etag) return false;
  const entries = await current?.json<string[]>() ?? [];
  if (!Array.isArray(entries) || entries.length >= limit || entries.includes(digest) || day !== today()) return false;
  return Boolean(await bucket.put(key, JSON.stringify([...entries, digest]), {
    onlyIf: current ? { etagMatches: current.etag } : { etagDoesNotMatch: "*" },
  }));
}

async function recover(env: RecoveryEnv, bucket: R2Bucket, routes: Route[], day: string, digest: string) {
  const limit = Number(env.FIRECRAWL_RECOVERY_DAILY_CAP);
  if (!Number.isInteger(limit) || limit < 1 || limit > 10) return "disabled";
  const key = READING_PREFIX + digest;
  const existing = await bucket.get(key);
  if (existing && (!existing.etag || Date.now() - existing.uploaded.getTime() < READING_TTL)) return "cached";
  const snapshot = await bucket.get(DISCOVER_CATALOG_R2_KEY);
  if (!snapshot?.etag || Date.now() - snapshot.uploaded.getTime() >= READING_TTL) return "stale_catalog";
  const catalog = await snapshot.json<DiscoverCatalogSnapshot>();
  const item = catalog.items.find(i => reviewedArticle(i.canonical_url) && readingKey(i.canonical_url) === key);
  if (!item || item.jev_triage_action === "suppress_from_discover" || (item.content_kind && item.content_kind !== "article")) return "not_eligible";
  const url = item.canonical_url;
  if (evaluatePaywallPolicy(url, env).decision !== "open") return "policy";
  const active = async () => {
    const rows = await fetchDiscoverCatalogSourceDirectory(env);
    // Catalog slugs can be the embedded slug rather than PostgreSQL's generated
    // slug. Use the same feed identity and retirement rules as catalog refresh.
    const directory = mergeDiscoverSourceDirectories(CURATED_DISCOVER_SOURCES, rows);
    return directory.some(s => s.slug === item.source_slug && s.domain === item.source_domain &&
      s.isActive === true && rows.some(r => r.feed_url === s.feedUrl &&
        r.is_active === true && r.is_withdrawn === false));
  };
  if (!await active()) return "inactive_source";

  const publish = async (article: NonNullable<Awaited<ReturnType<typeof readPublicArticle>>>) => {
    if (!await active() || (await bucket.get(DISCOVER_CATALOG_R2_KEY))?.etag !== snapshot.etag) return "changed";
    const saved = await bucket.put(key, JSON.stringify(article), {
      onlyIf: existing ? { etagMatches: existing.etag } : { etagDoesNotMatch: "*" },
      httpMetadata: { contentType: "application/json" },
    });
    return saved ? "saved" : "changed";
  };
  let expectedWords: number;
  try {
    const direct = await readPublicArticle(url, env);
    return direct ? publish(direct) : "no_public_shortfall";
  } catch (error) {
    if (!(error instanceof PublicArticleShortfall)) return "not_recoverable";
    expectedWords = error.expectedWords;
  }

  const guard = new EdgeBudgetAdmissionGuard({
    defaultLimits: resolveEdgeSafetyLimits(env), killSwitchEnvValue: env.COST_KILL_SWITCH,
  });
  let attempts = 0;
  for (const route of routes) {
    const balance = await credits(route);
    if (balance.remaining === null) return "credit_check_failed";
    if (balance.remaining <= 0) continue;
    const reservation = guard.reserve({
      skuId: "firecrawl:cloud", context: "ops", action: "operator_public_recovery",
      estimatedUnits: 1, allowPaidFallback: true, routedViaGateway: true,
      gatewayEndpoint: route.baseUrl + "/scrape", retryCount: attempts, timeoutSeconds: 20,
    });
    if (attempts === 0 && !await reserve(bucket, day, digest, limit)) return "duplicate_or_capped";
    if (day !== today()) return "expired";
    const { status, payload } = await request(route, url);
    const exhausted = status === 402 && payload?.success === false && payload.code === "insufficient_credits" && !payload.jobId && !payload.data;
    const success = status === 200 && payload?.success === true;
    guard.reconcile(reservation.reservationId, { actualUnits: exhausted ? 0 : 1, succeeded: success });
    await bucket.put(PREFIX + day + "/" + digest + "-" + attempts + ".json", JSON.stringify({
      slot: route.slot, status, exhausted, checked_at: new Date().toISOString(),
    }), { onlyIf: { etagDoesNotMatch: "*" } });
    attempts++;
    if (exhausted && attempts === 1) continue;
    const data = payload?.data;
    const meta = data?.metadata;
    if (!success || meta?.statusCode !== 200 || meta.sourceURL !== url ||
        (meta.url !== url && meta.url !== url + "/") || typeof data?.rawHtml !== "string") return "provider_failed";
    const rendered = await inspectPublicHtml(url, data.rawHtml, true).catch(() => null);
    const article = rendered?.article;
    if (article && (article.quality_signals?.word_count ?? 0) >= expectedWords * 0.85) {
      return publish({ ...article, extractor_provider: "firecrawl" });
    }
    return "failed_verification";
  }
  return "no_credits";
}

export async function runFirecrawlOperator(env: RecoveryEnv, job: FirecrawlOperatorJob) {
  const bucket = env.CONTENT_BUCKET;
  if (!bucket || isEdgeCostKillSwitchActive(env)) return;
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
