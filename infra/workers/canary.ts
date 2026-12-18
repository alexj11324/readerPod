import {
  capturePostHogEvent,
  handleAuthorResolve,
  type AuthorResolveEnv,
  type AuthorResolvePayload,
} from "./authors";
import { handleWebExtract, type ExtractEnv } from "./extract";
import { firstOwnerPaywallDomain, ownerPaywallSnapshot, withOwnerPaywallSnapshot, type OwnerPaywallSnapshot } from "./discover-owner-paywall";

export interface CanaryEnv extends ExtractEnv, AuthorResolveEnv {
  INTERNAL_WORKER_SECRET?: string;
}

export type CanaryTargetId =
  | "open_essay"
  | "author_portrait"
  | "non_allowlisted_paywall"
  | "open_illustrated";

export interface CanaryCheckResult {
  id: CanaryTargetId;
  label: string;
  target: string;
  passed: boolean;
  http_status: number;
  latency_ms: number;
  details: string;
  failure_reason?: string;
}

export interface SyntheticCanaryReport {
  ok: boolean;
  passed_count: number;
  total_count: number;
  duration_ms: number;
  executed_at: string;
  checks: CanaryCheckResult[];
}

const IOS_CLIENT_USER_AGENT = "ReaderPod/1.0 (https://readerpod.app; ios)";
const HEAD_TIMEOUT_MS = 8000;
const PAYWALL_MAX_LATENCY_MS = 3000;

export const CANARY_TARGETS = {
  openEssayUrl: "https://paulgraham.com/think.html",
  authorResolveQuery: "domain=oliverburkeman.com&author=Oliver+Burkeman",
  illustratedArticleUrl:
    "https://www.theguardian.com/lifeandstyle/2020/sep/04/oliver-burkemans-last-column-the-eight-secrets-to-a-fairly-fulfilled-life",
} as const;

interface ExtractCanaryPayload {
  title?: string | null;
  word_count?: number | null;
  paywall_policy?: string | null;
  is_paywall_allowlisted?: boolean | null;
  hero_image_url?: string | null;
  cover_image_url?: string | null;
  blocks?: Array<{
    plain_text?: string | null;
    text?: string | null;
  }>;
}

function countExtractWords(payload: ExtractCanaryPayload): number {
  if (typeof payload.word_count === "number" && Number.isFinite(payload.word_count)) {
    return payload.word_count;
  }
  if (!Array.isArray(payload.blocks)) return 0;
  let total = 0;
  for (const block of payload.blocks) {
    const raw = (block?.plain_text ?? block?.text ?? "").trim();
    if (!raw) continue;
    total += raw.split(/\s+/).filter(Boolean).length;
  }
  return total;
}

async function probeHeadStatus(url: string): Promise<{ status: number; error?: string }> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), HEAD_TIMEOUT_MS);
  try {
    const resp = await fetch(url, {
      method: "HEAD",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": IOS_CLIENT_USER_AGENT,
      },
    });
    await resp.body?.cancel().catch(() => {});
    return { status: resp.status };
  } catch (err) {
    return {
      status: 0,
      error: err instanceof Error ? err.message : String(err),
    };
  } finally {
    clearTimeout(timer);
  }
}

async function runOpenEssayCheck(
  env: CanaryEnv,
  ctx?: ExecutionContext
): Promise<CanaryCheckResult> {
  const startedAt = Date.now();
  const target = CANARY_TARGETS.openEssayUrl;
  try {
    const req = new Request("https://canary.readerpod.internal/v1/extract", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ url: target }),
    });
    const resp = await handleWebExtract(req, env, ctx);
    const latencyMs = Date.now() - startedAt;
    const payload = (await resp.json().catch(() => ({}))) as ExtractCanaryPayload;
    const wordCount = countExtractWords(payload);
    const paywallPolicy = payload.paywall_policy ?? null;

    const failures: string[] = [];
    if (resp.status !== 200) failures.push(`HTTP ${resp.status} != 200`);
    if (wordCount < 500) failures.push(`word_count ${wordCount} < 500`);
    if (paywallPolicy !== "open_web") {
      failures.push(`paywall_policy=${String(paywallPolicy)} != open_web`);
    }

    return {
      id: "open_essay",
      label: "Open essay extraction",
      target,
      passed: failures.length === 0,
      http_status: resp.status,
      latency_ms: latencyMs,
      details: `words=${wordCount} policy=${String(paywallPolicy)}`,
      ...(failures.length > 0 ? { failure_reason: failures.join("; ") } : {}),
    };
  } catch (err) {
    return {
      id: "open_essay",
      label: "Open essay extraction",
      target,
      passed: false,
      http_status: 0,
      latency_ms: Date.now() - startedAt,
      details: "exception",
      failure_reason: err instanceof Error ? err.message : String(err),
    };
  }
}

async function runAuthorPortraitCheck(
  env: CanaryEnv,
  ctx?: ExecutionContext
): Promise<CanaryCheckResult> {
  const startedAt = Date.now();
  const target = CANARY_TARGETS.authorResolveQuery;
  try {
    const req = new Request(`https://canary.readerpod.internal/v1/authors/resolve?${target}`, {
      method: "GET",
    });
    const resp = await handleAuthorResolve(req, ctx, env);
    const payload = (await resp.json().catch(() => ({}))) as Partial<AuthorResolvePayload>;
    const avatarUrl = typeof payload.avatar_url === "string" ? payload.avatar_url.trim() : "";
    const articleCount = Array.isArray(payload.articles) ? payload.articles.length : 0;

    let avatarHeadStatus = 0;
    let avatarHeadError: string | undefined;
    if (avatarUrl) {
      const head = await probeHeadStatus(avatarUrl);
      avatarHeadStatus = head.status;
      avatarHeadError = head.error;
    }

    const latencyMs = Date.now() - startedAt;
    const failures: string[] = [];
    if (resp.status !== 200) failures.push(`HTTP ${resp.status} != 200`);
    if (!avatarUrl) failures.push("avatar_url is null/empty");
    if (articleCount < 5) failures.push(`articles.length ${articleCount} < 5`);
    if (avatarUrl && avatarHeadStatus !== 200) {
      failures.push(
        `avatar HEAD ${avatarHeadStatus}${avatarHeadError ? ` (${avatarHeadError})` : ""} != 200`
      );
    }

    return {
      id: "author_portrait",
      label: "Author resolve + portrait",
      target,
      passed: failures.length === 0,
      http_status: resp.status,
      latency_ms: latencyMs,
      details: `articles=${articleCount} avatar_head=${avatarHeadStatus}`,
      ...(failures.length > 0 ? { failure_reason: failures.join("; ") } : {}),
    };
  } catch (err) {
    return {
      id: "author_portrait",
      label: "Author resolve + portrait",
      target,
      passed: false,
      http_status: 0,
      latency_ms: Date.now() - startedAt,
      details: "exception",
      failure_reason: err instanceof Error ? err.message : String(err),
    };
  }
}

async function runPaywallCheck(
  env: CanaryEnv,
  ctx?: ExecutionContext
): Promise<CanaryCheckResult> {
  const startedAt = Date.now();
  const snapshot = ownerPaywallSnapshot();
  if (!snapshot) return { id: "non_allowlisted_paywall", label: "Owner policy handoff", target: "owner-policy-unknown",
    passed: false, http_status: 503, latency_ms: 0, details: "owner policy unavailable" };
  const domain = firstOwnerPaywallDomain();
  const target = domain ? `https://${domain}/` : "owner-policy-empty";
  if (!domain) return { id: "non_allowlisted_paywall", label: "Owner policy handoff", target,
    passed: true, http_status: 200, latency_ms: 0, details: "empty approved policy" };
  try {
    const req = new Request("https://canary.readerpod.internal/v1/extract", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ url: target }),
    });
    const resp = await handleWebExtract(req, env, ctx);
    const latencyMs = Date.now() - startedAt;
    const payload = (await resp.json().catch(() => ({}))) as ExtractCanaryPayload;
    const paywallPolicy = payload.paywall_policy ?? null;
    const isAllowlisted = payload.is_paywall_allowlisted;

    const failures: string[] = [];
    if (resp.status !== 200) failures.push(`HTTP ${resp.status} != 200`);
    if (paywallPolicy !== "owner_paywall") {
      failures.push(`paywall_policy=${String(paywallPolicy)} != owner_paywall`);
    }
    if (isAllowlisted !== false) {
      failures.push(`is_paywall_allowlisted=${String(isAllowlisted)} != false`);
    }
    if (latencyMs >= PAYWALL_MAX_LATENCY_MS) {
      failures.push(`latency ${latencyMs}ms >= ${PAYWALL_MAX_LATENCY_MS}ms`);
    }

    return {
      id: "non_allowlisted_paywall",
      label: "Owner policy handoff",
      target,
      passed: failures.length === 0,
      http_status: resp.status,
      latency_ms: latencyMs,
      details: `policy=${String(paywallPolicy)} allowlisted=${String(isAllowlisted)}`,
      ...(failures.length > 0 ? { failure_reason: failures.join("; ") } : {}),
    };
  } catch (err) {
    return {
      id: "non_allowlisted_paywall",
      label: "Owner policy handoff",
      target,
      passed: false,
      http_status: 0,
      latency_ms: Date.now() - startedAt,
      details: "exception",
      failure_reason: err instanceof Error ? err.message : String(err),
    };
  }
}

async function runOpenIllustratedCheck(
  env: CanaryEnv,
  ctx?: ExecutionContext
): Promise<CanaryCheckResult> {
  const startedAt = Date.now();
  const target = CANARY_TARGETS.illustratedArticleUrl;
  try {
    const req = new Request("https://canary.readerpod.internal/v1/extract", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ url: target }),
    });
    const resp = await handleWebExtract(req, env, ctx);
    const payload = (await resp.json().catch(() => ({}))) as ExtractCanaryPayload;
    const wordCount = countExtractWords(payload);
    const paywallPolicy = payload.paywall_policy ?? null;
    const imageUrl = (payload.hero_image_url ?? payload.cover_image_url ?? "").trim();

    let imageHeadStatus = 0;
    let imageHeadError: string | undefined;
    if (imageUrl) {
      const head = await probeHeadStatus(imageUrl);
      imageHeadStatus = head.status;
      imageHeadError = head.error;
    }

    const latencyMs = Date.now() - startedAt;
    const failures: string[] = [];
    if (resp.status !== 200) failures.push(`HTTP ${resp.status} != 200`);
    if (!imageUrl) failures.push("hero_image_url/cover_image_url is null/empty");
    if (wordCount < 500) failures.push(`word_count ${wordCount} < 500`);
    if (paywallPolicy !== "open_web") {
      failures.push(`paywall_policy=${String(paywallPolicy)} != open_web`);
    }
    if (imageUrl && imageHeadStatus !== 200) {
      failures.push(
        `image HEAD ${imageHeadStatus}${imageHeadError ? ` (${imageHeadError})` : ""} != 200`
      );
    }

    return {
      id: "open_illustrated",
      label: "Open illustrated article",
      target,
      passed: failures.length === 0,
      http_status: resp.status,
      latency_ms: latencyMs,
      details: `words=${wordCount} image_head=${imageHeadStatus}`,
      ...(failures.length > 0 ? { failure_reason: failures.join("; ") } : {}),
    };
  } catch (err) {
    return {
      id: "open_illustrated",
      label: "Open illustrated article",
      target,
      passed: false,
      http_status: 0,
      latency_ms: Date.now() - startedAt,
      details: "exception",
      failure_reason: err instanceof Error ? err.message : String(err),
    };
  }
}

export async function runSyntheticCanary(
  env: CanaryEnv,
  ctx?: ExecutionContext
): Promise<SyntheticCanaryReport> {
  const suiteStartedAt = Date.now();
  const checks = await Promise.all([
    runOpenEssayCheck(env, ctx),
    runAuthorPortraitCheck(env, ctx),
    runPaywallCheck(env, ctx),
    runOpenIllustratedCheck(env, ctx),
  ]);

  const passedCount = checks.filter((c) => c.passed).length;
  const ok = passedCount === checks.length;
  const durationMs = Date.now() - suiteStartedAt;
  const report: SyntheticCanaryReport = {
    ok,
    passed_count: passedCount,
    total_count: checks.length,
    duration_ms: durationMs,
    executed_at: new Date().toISOString(),
    checks,
  };

  capturePostHogEvent(
    env,
    ok ? "synthetic_canary_completed" : "synthetic_canary_failed",
    {
      distinct_id: "readerpod-synthetic-canary",
      ok,
      passed_count: passedCount,
      total_count: checks.length,
      duration_ms: durationMs,
      failed_checks: checks.filter((c) => !c.passed).map((c) => `${c.id}:${c.failure_reason ?? "failed"}`),
      check_latencies_ms: Object.fromEntries(checks.map((c) => [c.id, c.latency_ms])),
    },
    ctx
  );

  return report;
}

/**
 * Clean HTTP handler helper for `POST /v1/ops/canary`.
 * Wire into `infra/workers/index.ts` when exposing the on-demand canary route.
 */
export async function handleOpsCanary(
  request: Request,
  env: CanaryEnv,
  ctx?: ExecutionContext,
  loadPolicy?: () => Promise<OwnerPaywallSnapshot | null>,
): Promise<Response> {
  if (request.method !== "POST") {
    return Response.json(
      { code: "METHOD_NOT_ALLOWED", message: "Use POST /v1/ops/canary" },
      { status: 405, headers: { Allow: "POST" } }
    );
  }

  const expectedSecret = (env.INTERNAL_WORKER_SECRET || "").trim();
  if (expectedSecret) {
    const providedSecret = (request.headers.get("X-Worker-Secret") || "").trim();
    if (providedSecret !== expectedSecret) {
      return Response.json(
        { code: "UNAUTHORIZED", message: "Invalid worker secret" },
        { status: 401 }
      );
    }
  }

  const report = loadPolicy
    ? await withOwnerPaywallSnapshot(await loadPolicy(), () => runSyntheticCanary(env, ctx))
    : await runSyntheticCanary(env, ctx);
  return Response.json(report, {
    status: report.ok ? 200 : 503,
    headers: { "Cache-Control": "no-store" },
  });
}

/**
 * Clean Cloudflare Worker `scheduled()` helper for cron-driven canary runs.
 */
export async function runScheduledSyntheticCanary(
  controller: ScheduledController,
  env: CanaryEnv,
  ctx?: ExecutionContext
): Promise<SyntheticCanaryReport> {
  void controller.scheduledTime;
  return runSyntheticCanary(env, ctx);
}
