import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import {
  DEFAULT_TIER_QUOTA_POLICIES,
  NON_PRO_TIER_CACHE_TTL_MS,
  PRO_FRONTIER_TTS_MONTHLY_MS,
  PRO_FRONTIER_TTS_MONTHLY_SECONDS,
  QUOTA_DEGRADED_HEADER,
  QUOTA_DEGRADED_MISSING_RC_SECRET,
  REQUIRED_QUOTA_CLOUDFLARE_SECRETS,
  SHORT_NON_PRO_TIER_CACHE_TTL_MS,
  STALE_RESERVATION_TTL_MS,
  TRIAL_FRONTIER_TTS_MONTHLY_SECONDS,
  UserQuotaLedgerCore,
  UserQuotaLedgerDO,
  buildQuotaErrorResponse,
  enforceEdgeMcpDailyQuota,
  enforceEdgeUserQuota,
  estimateFrontierTtsDurationMs,
  estimateQuotaCostMicroUsd,
  invalidateQuotaTierCache,
  invalidateShortPaidTierCache,
  reconcileEdgeUserQuota,
  resolveAuthoritativePaidTier,
  resolveQuotaPoliciesFromEnv,
  utf8ByteLength,
} from "../user-quota-do.ts";
import { handleMcpRequest } from "../mcp-server.ts";
import {
  EDGE_SKU_REGISTRY,
  EdgeBudgetAdmissionError,
  FISH_PROMO_EXPIRES_AT_ISO,
  admitEdgeFishSttCall,
  admitEdgeFishTtsCall,
  reconcileEdgeAdmission,
  resetDefaultEdgeBudgetGuard,
} from "../cost-budget-guard.ts";
import worker, {
  handleCachedTtsSynthesize,
  handleLiveBlockTranslation,
  handleLiveBlockTranslationStream,
  setClerkJwtVerifierForTests,
  setContainerFetchForTests,
} from "../index.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const INFRA_ROOT = path.resolve(__dirname, "../..");

class InMemoryQuotaStore {
  constructor() {
    this.trial = null;
    this.cachedTier = null;
    this.reservations = new Map();
    this.translationArticles = new Map(); // `${period}\u0000${articleKey}` -> { period, articleKey, status, createdAtMs, updatedAtMs }
    this.mcpDaily = new Map(); // day -> count
  }
  getTrialState() {
    return this.trial;
  }
  insertTrialState(startedAtMs, expiresAtMs, trialDays) {
    if (!this.trial) {
      this.trial = { startedAtMs, expiresAtMs, trialDays };
    }
  }
  getCachedPaidTier(nowMs, environment) {
    if (!this.cachedTier || this.cachedTier.expiresAtMs <= nowMs ||
        this.cachedTier.environment !== environment) return null;
    return this.cachedTier.tier;
  }
  setCachedPaidTier(tier, expiresAtMs, environment) {
    this.cachedTier = { tier, expiresAtMs, environment };
  }
  clearCachedPaidTier() {
    this.cachedTier = null;
  }
  releaseStaleReservations(cutoffMs, nowMs) {
    for (const row of this.reservations.values()) {
      if (row.status === "reserved" && row.createdAtMs < cutoffMs) {
        row.status = "released";
        row.settledMicroUsd = 0;
        row.actualDurationMs = 0;
        row.updatedAtMs = nowMs;
      }
    }
    for (const [key, entry] of this.translationArticles.entries()) {
      if (entry.status === "reserved" && entry.createdAtMs < cutoffMs) {
        const hasOtherActive = [...this.reservations.values()].some(
          (r) =>
            r.period === entry.period &&
            r.capability === "translation" &&
            r.articleKey === entry.articleKey &&
            (r.status === "reserved" || r.status === "settled")
        );
        if (!hasOtherActive) {
          this.translationArticles.delete(key);
        }
      }
    }
  }
  sumActiveUsage(period, day) {
    let dailyMicroUsd = 0;
    let monthlyMicroUsd = 0;
    for (const row of this.reservations.values()) {
      if (row.status !== "reserved" && row.status !== "settled") continue;
      const amount =
        row.status === "settled" ? (row.settledMicroUsd ?? row.reservedMicroUsd) : row.reservedMicroUsd;
      if (row.period === period) monthlyMicroUsd += amount;
      if (row.day === day) dailyMicroUsd += amount;
    }
    return { dailyMicroUsd, monthlyMicroUsd };
  }
  countTranslatedArticles(period) {
    let count = 0;
    for (const entry of this.translationArticles.values()) {
      if (entry.period === period && (entry.status === "reserved" || entry.status === "settled")) {
        count += 1;
      }
    }
    return count;
  }
  hasTranslatedArticle(period, articleKey) {
    const entry = this.translationArticles.get(`${period}\u0000${articleKey}`);
    return Boolean(entry && (entry.status === "reserved" || entry.status === "settled"));
  }
  countMonthlyCapabilityUsage(period, capability) {
    let count = 0;
    for (const row of this.reservations.values()) {
      if (row.period === period && row.capability === capability && (row.status === "reserved" || row.status === "settled")) {
        count += 1;
      }
    }
    return count;
  }
  sumMonthlyFrontierTtsMs(period) {
    let totalMs = 0;
    for (const row of this.reservations.values()) {
      if (row.period !== period || row.capability !== "tts_frontier") continue;
      if (row.status !== "reserved" && row.status !== "settled") continue;
      totalMs +=
        row.status === "settled"
          ? (row.actualDurationMs ?? row.estimatedDurationMs ?? 0)
          : (row.estimatedDurationMs ?? 0);
    }
    return totalMs;
  }
  getDailyMcpCount(day) {
    return this.mcpDaily.get(day) ?? 0;
  }
  incrementDailyMcpCount(day) {
    const next = (this.mcpDaily.get(day) ?? 0) + 1;
    this.mcpDaily.set(day, next);
    return next;
  }
  insertReservation(row) {
    this.reservations.set(row.reservationId, {
      ...row,
      estimatedDurationMs: row.estimatedDurationMs ?? 0,
      actualDurationMs: null,
      articleKey: row.articleKey ?? null,
      status: "reserved",
      settledMicroUsd: null,
      actualUnits: null,
      createdAtMs: row.nowMs,
      updatedAtMs: row.nowMs,
    });
    if (row.capability === "translation" && row.articleKey) {
      const key = `${row.period}\u0000${row.articleKey}`;
      if (!this.translationArticles.has(key)) {
        this.translationArticles.set(key, {
          period: row.period,
          articleKey: row.articleKey,
          status: "reserved",
          createdAtMs: row.nowMs,
          updatedAtMs: row.nowMs,
        });
      }
    }
  }
  reconcileReservation({ reservationId, succeeded, actualMicroUsd, actualUnits, actualAudioDurationMs, nowMs }) {
    const row = this.reservations.get(reservationId);
    if (!row || row.status !== "reserved") return false;
    row.status = succeeded ? "settled" : "released";
    row.settledMicroUsd = succeeded ? Math.max(0, Math.round(actualMicroUsd ?? row.reservedMicroUsd)) : 0;
    row.actualUnits = actualUnits ?? null;
    row.actualDurationMs = succeeded
      ? actualAudioDurationMs !== undefined
        ? Math.max(0, Math.round(actualAudioDurationMs))
        : actualUnits !== undefined && row.capability === "tts_frontier"
          ? estimateFrontierTtsDurationMs(actualUnits)
          : (row.estimatedDurationMs ?? 0)
      : 0;
    row.updatedAtMs = nowMs;
    if (row.capability === "translation" && row.articleKey) {
      const key = `${row.period}\u0000${row.articleKey}`;
      if (succeeded) {
        const entry = this.translationArticles.get(key);
        if (entry) {
          entry.status = "settled";
          entry.updatedAtMs = nowMs;
        }
      } else {
        const hasOtherActive = [...this.reservations.values()].some(
          (r) =>
            r.period === row.period &&
            r.capability === "translation" &&
            r.articleKey === row.articleKey &&
            (r.status === "reserved" || r.status === "settled")
        );
        if (!hasOtherActive) {
          const entry = this.translationArticles.get(key);
          if (entry && entry.status === "reserved") {
            this.translationArticles.delete(key);
          }
        }
      }
    }
    return true;
  }
}

function makeMockQuotaNamespace(storeByName = new Map(), { existingTrialProtocol = true, onRequest } = {}) {
  return {
    idFromName(name) {
      return { toString: () => name };
    },
    get(id) {
      const name = id.toString();
      if (!storeByName.has(name)) {
        const store = new InMemoryQuotaStore();
        storeByName.set(name, { store, core: new UserQuotaLedgerCore(store) });
      }
      const { store, core } = storeByName.get(name);
      return {
        async fetch(url, init) {
          const path = new URL(String(url)).pathname;
          const body = JSON.parse(String(init?.body || "{}"));
          onRequest?.(path, body);
          if (path === "/reserve" || (existingTrialProtocol && path === "/reserve/existing-trial")) {
            return Response.json(core.reserve({ ...body, paidTier: path === "/reserve" ? body.paidTier : null }), { status: 200 });
          }
          if (path === "/reconcile") {
            return Response.json({ updated: core.reconcile(body) }, { status: 200 });
          }
          if (path === "/status" || (existingTrialProtocol && path === "/status/existing-trial")) {
            return Response.json(core.status({ ...body, paidTier: path === "/status" ? body.paidTier : null }), { status: 200 });
          }
          const v2 = path.startsWith("/tier-cache-v2/");
          if (path === "/tier-cache/get" || path === "/tier-cache-v2/get") {
            return Response.json({ paidTier: store.getCachedPaidTier(body.nowMs ?? Date.now(), v2 ? body.environment : undefined) }, { status: 200 });
          }
          if (path === "/tier-cache/set" || path === "/tier-cache-v2/set") {
            store.setCachedPaidTier(body.paidTier, (body.nowMs ?? Date.now()) + (body.ttlMs ?? 300_000), v2 ? body.environment : undefined);
            return Response.json({ ok: true }, { status: 200 });
          }
          if (path === "/tier-cache/delete" || path === "/tier-cache-v2/delete") {
            store.clearCachedPaidTier();
            return Response.json({ ok: true }, { status: 200 });
          }
          return Response.json({ error: "not_found" }, { status: 404 });
        },
      };
    },
  };
}

it("keeps the admitted owner for cold Nova synthesis, preview and quota status (#547)", async (t) => {
  const ids = {
    intro: "fixture.rc.pro-intro",
    paid: "fixture.rc.pro-paid",
    trial: "fixture.readerpod.trial",
    plus: "fixture.rc.plus",
    capped: "fixture.rc.pro-cap",
  };
  const tiers = new Map([[ids.intro, "pro"], [ids.paid, "pro"], [ids.plus, "plus"], [ids.capped, "pro"]]);
  const users = new Set(Object.values(ids));
  const lookups = [];
  let synthCalls = 0;
  const expires = new Date(Date.now() + 86_400_000).toISOString();
  t.mock.method(globalThis, "fetch", async (input) => {
    const url = new URL(typeof input === "string" ? input : input.url);
    assert.equal(url.hostname, "api.revenuecat.com", "fixture must never call an audio provider");
    const id = decodeURIComponent(url.pathname.slice("/v1/subscribers/".length));
    assert.ok(users.has(id));
    lookups.push(id);
    const tier = tiers.get(id);
    if (!tier) return Response.json({ subscriber: { entitlements: {} } });
    return Response.json({ subscriber: {
      entitlements: { [tier]: { expires_date: expires, product_identifier: "product.fixture" } },
      subscriptions: { "product.fixture": { is_sandbox: false, period_type: id === ids.intro ? "trial" : "normal" } },
    } });
  });
  setClerkJwtVerifierForTests(async token => users.has(token) ? { ok: true, sub: token } : { ok: false });
  setContainerFetchForTests(async request => {
    if (new URL(request.url).pathname === "/v1/internal/accounts/product-session") {
      return existingOwnerReceipt(request, request.headers.get("Authorization"));
    }
    assert.equal(new URL(request.url).pathname, "/v1/reader-audio/audio/synthesize");
    assert.equal((await request.json()).provider, "fish_audio");
    synthCalls++;
    return new Response("ID3fixture", { headers: { "Content-Type": "audio/mpeg" } });
  });
  t.after(() => { setClerkJwtVerifierForTests(null); setContainerFetchForTests(null); });

  const capped = new InMemoryQuotaStore();
  capped.sumActiveUsage = () => ({ dailyMicroUsd: 0, monthlyMicroUsd: DEFAULT_TIER_QUOTA_POLICIES.pro.monthlyMicroUsd });
  const stores = new Map([[`user:${ids.capped}`, { store: capped, core: new UserQuotaLedgerCore(capped) }]]);
  // Match production's absent optional flag: only the product gate verifies the bearer.
  const env = { USER_QUOTA_LEDGER: makeMockQuotaNamespace(stores), REVENUECAT_SECRET_API_KEY: "fixture-only" };
  const ctx = { waitUntil() {} };
  const send = (id, pathname, body) => worker.fetch(new Request("https://readerpod.invalid" + pathname, {
    method: body ? "POST" : "GET",
    headers: id ? { Authorization: "Bearer " + id } : {},
    body: body ? JSON.stringify(body) : undefined,
  }), env, ctx);
  const synthPath = "/v1/reader-audio/audio/synthesize";
  const nova = { provider: "fish_audio", voice_id: "fish_en_nova", language: "en", text: "Synthetic Nova narration." };
  assert.equal((await send(null, synthPath, nova)).status, 401);
  for (const [id, tier] of [[ids.intro, "pro"], [ids.paid, "pro"], [ids.trial, "trial"]]) {
    const speech = await send(id, synthPath, nova);
    if (!speech.ok) assert.fail(id + " instead returned " + speech.status + " " + (await speech.json()).code);
    assert.equal(await speech.text(), "ID3fixture");
    const quota = await (await send(id, "/v1/quota/me")).json();
    assert.equal(quota.effective_tier, tier);
    assert.equal(quota.frontier_tts_allowed, true);
  }
  const preview = await send(ids.intro, "/v1/reader-audio/audio/voices/fish_en_nova/preview");
  assert.equal(preview.status, 200);
  assert.equal(await preview.text(), "ID3fixture");
  for (const [id, code] of [[ids.plus, "TIER_REQUIRED"], [ids.capped, "QUOTA_EXCEEDED"]]) {
    const refusal = await send(id, synthPath, nova);
    assert.equal(refusal.status, 402);
    assert.equal((await refusal.json()).code, code);
  }
  // Rollback receipts are not cached without environment provenance. Every read must still use the admitted owner.
  assert.deepEqual([...new Set(lookups)], Object.values(ids));
  assert.equal(synthCalls, 4, "only entitled, within-allowance calls get to synthesis");
  assert.ok([...stores.keys()].every(key => key.startsWith("user:") || key.startsWith("sandbox:user:")));
});

it("uses one read-only V2 membership for Nova, preview and quota after trial upgrades (#547)", async (t) => {
  const subject = "fixture.nova-v2-owner";
  const other = "fixture.nova-v2-other";
  const unknown = "fixture.nova-v2-unknown";
  const reviewOnly = "fixture.nova-sandbox-review-only";
  const stores = new Map();
  const ledger = makeMockQuotaNamespace(stores);
  const env = {
    USER_QUOTA_LEDGER: ledger,
    REVENUECAT_DJANGO_MEMBERSHIP_ENABLED: "true",
    REVENUECAT_DJANGO_READ_ONLY_API_KEY: "v2_fixture_only",
  };
  let paid = false;
  let revoked = false;
  let busy = false;
  let providerCalls = 0;
  let audioCalls = 0;
  t.mock.method(globalThis, "fetch", async (input, init) => {
    const url = new URL(input instanceof Request ? input.url : String(input));
    assert.equal(url.origin, "https://api.revenuecat.com");
    if (url.pathname === `/v1/subscribers/${reviewOnly}`) {
      return Response.json({ subscriber: {
        entitlements: { pro: { product_identifier: "sandbox.pro", expires_date: null } },
        subscriptions: { "sandbox.pro": { is_sandbox: true } },
      } });
    }
    const purchaseEnv = url.searchParams.get("environment");
    assert.ok(["production", "sandbox"].includes(purchaseEnv));
    assert.equal(new Headers(init.headers).get("Authorization"), "Bearer v2_fixture_only");
    const expected = `/v2/projects/proj8db184ba/customers/${subject}/subscriptions`;
    const expectedOther = `/v2/projects/proj8db184ba/customers/${other}/subscriptions`;
    const expectedReviewOnly = `/v2/projects/proj8db184ba/customers/${reviewOnly}/subscriptions`;
    assert.ok([expected, expectedOther, expectedReviewOnly, `/v2/projects/proj8db184ba/customers/${unknown}/subscriptions`].includes(url.pathname));
    providerCalls++;
    if (busy) return new Response(null, { status: 503 });
    if (url.pathname === expectedReviewOnly) {
      assert.equal(purchaseEnv, "production");
      // Even if a sandbox receipt appeared in a production response, it must not
      // become an App Store production entitlement on the shared gateway.
      return Response.json({ object: "list", next_page: null, items: [{
        environment: "sandbox", gives_access: true, status: "active",
        ends_at: Date.now() + 60_000, entitlements: { items: [{ lookup_key: "pro" }] },
      }] });
    }
    return Response.json({
      object: "list", next_page: null,
      items: paid && url.pathname === expected && purchaseEnv === "production" ? [{
        environment: "production", gives_access: !revoked, status: revoked ? "expired" : "trialing",
        ends_at: Date.now() + 60_000,
        entitlements: { items: [{ lookup_key: "pro" }] },
      }] : [],
    });
  });
  setClerkJwtVerifierForTests(async token => [subject, other, unknown, reviewOnly].includes(token)
    ? { ok: true, sub: token } : { ok: false });
  setContainerFetchForTests(async request => {
    if (new URL(request.url).pathname === "/v1/internal/accounts/product-session") {
      return existingOwnerReceipt(request, request.headers.get("Authorization"));
    }
    assert.equal(new URL(request.url).pathname, "/v1/reader-audio/audio/synthesize");
    assert.equal((await request.json()).provider, "fish_audio");
    audioCalls++;
    return new Response("ID3fixture", { headers: { "Content-Type": "audio/mpeg" } });
  });
  t.after(() => { setClerkJwtVerifierForTests(null); setContainerFetchForTests(null); });

  const nova = { provider: "fish_audio", voice_id: "fish_en_nova", language: "en", text: "V2 synthetic Nova narration." };
  function send(owner, pathname, body, bindings = env) {
    return worker.fetch(new Request("https://readerpod.invalid" + pathname, {
      method: body ? "POST" : "GET",
      headers: owner ? { Authorization: "Bearer " + owner } : {},
      ...(body ? { body: JSON.stringify(body) } : {}),
    }), bindings, { waitUntil() {} });
  }
  const synth = "/v1/tts";
  const quota = "/v1/quota/me";
  assert.equal((await send(null, synth, nova)).status, 401);
  assert.equal((await send(subject, synth, nova)).status, 200);
  assert.equal((await (await send(subject, quota)).json()).effective_tier, "trial");
  const priorTrial = { ...stores.get("user:" + subject).store.trial };
  assert.equal(priorTrial.trialDays, 7);
  // A previous cached Free verdict is immediately invalidated on explicit refresh/purchase sync
  // so a just-activated Pro StoreKit trial becomes visible right away.
  paid = true;
  const promoted = await (await send(subject, quota + "?refresh=1")).json();
  assert.equal(promoted.effective_tier, "pro");
  assert.equal(promoted.frontier_tts_allowed, true);
  assert.equal((await send(subject, synth, nova)).status, 200);
  assert.deepEqual(stores.get("user:" + subject).store.trial, priorTrial);
  assert.equal((await send(subject, "/v1/reader-audio/audio/voices/fish_en_nova/preview")).status, 200);
  assert.equal((await (await send(other, quota)).json()).effective_tier, "trial");
  assert.equal(audioCalls, 3);
  const store = stores.get("user:" + subject).store;
  assert.equal(store.cachedTier.environment, "production");
  assert.ok(store.cachedTier.expiresAtMs <= Date.now() + 60_000);

  // A scoped cached receipt neither crosses the purchase environment nor survives its deadline.
  const sandbox = { ...env, REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT: "sandbox" };
  assert.equal((await (await send(subject, quota, undefined, sandbox)).json()).effective_tier, "trial");
  const sandboxStore = stores.get("sandbox:user:" + subject).store;
  assert.notEqual(sandboxStore, store);
  assert.notEqual(sandboxStore.trial, store.trial);
  // Simulate a previous whole week of testing. Neither its trial nor its spend moves to production.
  sandboxStore.trial.expiresAtMs = Date.now() - 1;
  assert.equal((await (await send(subject, quota, undefined, sandbox)).json()).effective_tier, "free");
  assert.deepEqual(store.trial, priorTrial);
  store.cachedTier.expiresAtMs = Date.now() - 1;
  store.trial.expiresAtMs = Date.now() - 1;
  revoked = true;
  assert.equal((await send(subject, synth, nova)).status, 402);
  assert.equal((await (await send(subject, quota)).json()).effective_tier, "free");

  // Unknown does not upgrade another owner or silently mint a fresh 7-day trial.
  // A previously established, unexpired trial keeps its current allowance.
  busy = true;
  const otherStore = stores.get("user:" + other).store;
  if (otherStore.cachedTier) otherStore.cachedTier.expiresAtMs = Date.now() - 1;
  invalidateShortPaidTierCache(other);
  const alreadyHasTrial = otherStore.trial;
  assert.equal((await send(other, synth, nova)).status, 200);
  assert.equal(stores.get("user:" + other).store.trial, alreadyHasTrial);
  const trialStatus = await send(other, quota);
  const aiRoutes = [
    "/v1/translations/blocks", "/v1/translations/blocks/stream",
    "/v1/ai/coreader/ask", "/v1/ai/coreader/summary",
    "/v1/co-reader/co-reader/ask", "/v1/co-reader/co-reader/summary",
  ];
  const aiStatuses = [];
  const priorLookups = providerCalls;
  for (const path of aiRoutes) {
    assert.equal((await send(null, path, {})).status, 401);
    const response = await send(unknown, path, {});
    aiStatuses.push(response.status);
    if (response.status === 503) assert.equal((await response.json()).code, "MEMBERSHIP_UNAVAILABLE");
  }
  assert.deepEqual([trialStatus.status, ...aiStatuses], [200, ...aiRoutes.map(() => 503)]);
  assert.equal(providerCalls - priorLookups, aiRoutes.length);
  const shownTrial = await trialStatus.json();
  assert.equal(shownTrial.effective_tier, "trial");
  assert.equal(shownTrial.paid_tier, null);
  assert.equal(shownTrial.trial_active, true);
  assert.equal(shownTrial.frontier_tts_allowed, true);
  assert.ok([...stores.keys()].every(key => key.startsWith("user:") || key.startsWith("sandbox:user:")));
  const missing = await send(unknown, synth, nova);
  assert.equal(missing.status, 503);
  assert.equal((await missing.json()).code, "MEMBERSHIP_UNAVAILABLE");
  assert.equal((await send(unknown, quota)).status, 503);
  assert.equal(stores.get("user:" + unknown).store.trial, null);
  assert.equal(stores.get("user:" + unknown).store.reservations.size, 0);
  assert.equal(audioCalls, 4);

  for (const cutover of [undefined, "true"]) {
    const missingLedger = await send(subject, quota, undefined, {
      ...env, USER_QUOTA_LEDGER: undefined, REVENUECAT_DJANGO_MEMBERSHIP_ENABLED: cutover,
    });
    assert.equal(missingLedger.status, 503);
    assert.equal((await missingLedger.json()).code, "MEMBERSHIP_UNAVAILABLE");
  }
  const countBeforeMissingBinding = providerCalls;
  assert.equal((await send(unknown, synth, nova, { ...env, REVENUECAT_DJANGO_READ_ONLY_API_KEY: undefined })).status, 503);
  assert.equal(providerCalls, countBeforeMissingBinding);

  // With a previous ledger version, unknown verification must use only the new
  // existing-trial protocol, whose unsupported routes are harmlessly rejected.
  const previousStores = new Map();
  const previousRequests = [];
  const previousLedger = makeMockQuotaNamespace(previousStores, {
    existingTrialProtocol: false,
    onRequest(path, body) {
      previousRequests.push(path);
      if (path === "/reserve" || path === "/status") assert.notEqual(body.paidTier, null);
    },
  });
  const rollingEnv = { ...env, USER_QUOTA_LEDGER: previousLedger };
  for (const response of [await send(unknown, synth, nova, rollingEnv), await send(unknown, quota, undefined, rollingEnv)]) {
    assert.equal(response.status, 503);
    assert.equal((await response.json()).code, "MEMBERSHIP_UNAVAILABLE");
  }
  assert.deepEqual(previousRequests.filter(path => !path.startsWith("/tier-cache")), [
    "/reserve/existing-trial", "/status/existing-trial",
  ]);
  assert.equal(previousStores.get("user:" + unknown).store.trial, null);
  assert.equal(previousStores.get("user:" + unknown).store.reservations.size, 0);
  assert.equal(audioCalls, 4);

  // A sandbox-only review session retains today's server trial on the shared
  // production gateway, but a sandbox purchase does not grant production Pro.
  busy = false;
  for (const cutover of [undefined, "true"]) {
    const reviewStores = new Map();
    const bindings = {
      ...env,
      USER_QUOTA_LEDGER: makeMockQuotaNamespace(reviewStores),
      REVENUECAT_DJANGO_MEMBERSHIP_ENABLED: cutover,
      REVENUECAT_SECRET_API_KEY: "legacy_fixture_only",
    };
    const beforeReview = providerCalls;
    const initial = await (await send(reviewOnly, quota, undefined, bindings)).json();
    assert.equal(initial.effective_tier, "trial");
    assert.equal(initial.paid_tier, "free");
    assert.equal(initial.frontier_tts_allowed, true);
    assert.equal((await send(reviewOnly, synth, nova, bindings)).status, 200);
    const reviewStore = reviewStores.get("user:" + reviewOnly).store;
    assert.equal(reviewStore.trial.trialDays, 7);
    reviewStore.trial.expiresAtMs = Date.now() - 1;
    const ended = await (await send(reviewOnly, quota, undefined, bindings)).json();
    assert.equal(ended.effective_tier, "free");
    assert.equal(ended.frontier_tts_allowed, false);
    assert.equal((await send(reviewOnly, synth, nova, bindings)).status, 402);
    // P0-3: V2 caches non-Pro verdicts in the DO SQLite tier cache (120s TTL), cutting 4 calls to 1.
    assert.equal(providerCalls - beforeReview, cutover ? 1 : 0);
    if (cutover) {
      // Once the bounded DO tier cache expires, the next check refreshes live from RevenueCat V2.
      reviewStore.cachedTier.expiresAtMs = Date.now() - 1;
      assert.equal((await send(reviewOnly, synth, nova, bindings)).status, 402);
      assert.equal(providerCalls - beforeReview, 2);
    }
  }
  assert.equal(audioCalls, 6);
});

function sqliteQuotaLedger(t) {
  const db = new DatabaseSync(":memory:");
  t.after(() => db.close());
  const ctx = {
    blockConcurrencyWhile: callback => callback(),
    storage: { sql: { exec(sql, ...args) {
      if (!args.length && !sql.trimStart().startsWith("SELECT")) return db.exec(sql);
      const stmt = db.prepare(sql);
      if (sql.trimStart().startsWith("SELECT")) return { toArray: () => stmt.all(...args) };
      return { rowsWritten: stmt.run(...args).changes };
    } } },
  };
  const quota = new UserQuotaLedgerDO(ctx, { REVENUECAT_DJANGO_MEMBERSHIP_ENABLED: "true", REVENUECAT_DJANGO_READ_ONLY_API_KEY: "sql_fixture" });
  const request = async (path, body) => {
    const response = await quota.fetch(new Request("https://quota-do.internal/" + path, {
      method: "POST", body: JSON.stringify(body),
    }));
    assert.equal(response.status, 200);
    return response.json();
  };
  return { db, request };
}

it("reuses the real SQLite quota cache without trusting old or cross-environment receipts", async t => {
  const { db, request } = sqliteQuotaLedger(t);
  const at = { nowMs: 100, ttlMs: 10 };
  await request("tier-cache/set", { ...at, paidTier: "pro" });
  assert.equal((await request("tier-cache-v2/get", { ...at, environment: "production" })).paidTier, null);
  await request("tier-cache-v2/set", { ...at, paidTier: "pro", environment: "production" });
  assert.equal((await request("tier-cache-v2/get", { ...at, environment: "production" })).paidTier, "pro");
  assert.equal((await request("tier-cache-v2/get", { ...at, environment: "sandbox" })).paidTier, null);
  assert.equal((await request("tier-cache/get", at)).paidTier, null);
  assert.equal((await request("tier-cache-v2/get", { nowMs: 110, environment: "production" })).paidTier, null);

  const statusInput = { nowMs: 100, isAuthenticated: true };
  const reserveInput = {
    ...statusInput, skuId: "fish_audio:s3-pro-free", capability: "tts_frontier", estimatedUnits: 900,
  };
  assert.equal((await request("status/existing-trial", statusInput)).trialActive, false);
  assert.equal((await request("reserve/existing-trial", reserveInput)).allowed, false);
  assert.equal(db.prepare("SELECT COUNT(*) AS count FROM trial_state").get().count, 0);
  assert.equal((await request("status", { ...statusInput, paidTier: "free" })).trialActive, true);
  const existingTrial = await request("status/existing-trial", statusInput);
  assert.equal(existingTrial.trialActive, true);
  assert.equal(existingTrial.paidTier, null);
  assert.equal((await request("reserve/existing-trial", reserveInput)).effectiveTier, "trial");
  assert.equal(db.prepare("SELECT COUNT(*) AS count FROM trial_state").get().count, 1);
});

it("keeps daily and monthly SQLite usage at the first settlement after duplicate or conflicting results (#517)", async t => {
  const { request } = sqliteQuotaLedger(t);
  let monthly = 0;
  for (const [day, charge] of [[1, 2_500], [2, 0], [3, 7_300]]) {
    const account = { paidTier: "pro", isAuthenticated: true, nowMs: Date.UTC(2026, 11, day) };
    const reservation = await request("reserve", {
      ...account, skuId: "fish_audio:s3-pro-free", capability: "tts_frontier", estimatedUnits: 900,
    });
    assert.ok(reservation.reservationId);
    monthly += charge;
    for (const [index, amount] of [charge, charge, charge ? 0 : 5_000].entries()) {
      const nowMs = account.nowMs + index + 1;
      const result = await request("reconcile", {
        reservationId: reservation.reservationId, succeeded: amount > 0,
        actualMicroUsd: amount, nowMs,
      });
      assert.equal(result.updated, index === 0);
      const usage = await request("status", { ...account, nowMs });
      assert.equal(usage.dailyUsedMicroUsd, charge);
      assert.equal(usage.monthlyUsedMicroUsd, monthly);
    }
  }
});

describe("UserQuotaLedgerCore multi-model anti-abuse metering", () => {
  const BASE_NOW = Date.UTC(2026, 11, 17, 5, 0, 0);

  it("weighs different models accurately in integer micro-USD while charging 0 for Edge standard TTS & cache hits", () => {
    // Edge standard TTS -> always 0 micro-USD (unlimited)
    assert.equal(
      estimateQuotaCostMicroUsd({
        skuId: "edge_tts:neural",
        capability: "tts_standard",
        estimatedUnits: 100_000,
      }),
      0
    );

    // R2 cache hit on Fish Audio -> always 0 micro-USD
    assert.equal(
      estimateQuotaCostMicroUsd({
        skuId: "fish_audio:s3-pro-free",
        capability: "tts_frontier",
        estimatedUnits: 54_000,
        cacheHit: true,
      }),
      0
    );

    // Fish S3 Pro (54,000 UTF-8 bytes = 1 audio hour @ $15/1M bytes -> $0.81 = 810,000 micro-USD)
    const fish1Hr = estimateQuotaCostMicroUsd({
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 54_000,
    });
    assert.equal(fish1Hr, 810_000);

    // CJK UTF-8 byte counting accurately charges 3 bytes per Chinese char
    assert.equal(utf8ByteLength("你好世界"), 12);

    // Unpriced MiMo frontier TTS uses conservative shadow rate ($15/1M bytes) -> never a free loophole
    const mimo1Hr = estimateQuotaCostMicroUsd({
      skuId: "xiaomi_mimo:mimo-v2.6-tts",
      capability: "tts_frontier",
      estimatedUnits: 54_000,
    });
    assert.equal(mimo1Hr, 810_000);

    // Gemini 3.8 Flash translation (10,000 input + 5,000 output tokens)
    const geminiCost = estimateQuotaCostMicroUsd({
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "translation",
      estimatedUnits: 10_000,
      estimatedOutputUnits: 5_000,
    });
    assert.ok(geminiCost !== null && geminiCost > 0 && geminiCost < fish1Hr);

    // Unregistered SKU fails closed -> null
    assert.equal(
      estimateQuotaCostMicroUsd({
        skuId: "unknown_vendor:secret-expensive-model",
        capability: "translation",
        estimatedUnits: 1_000,
      }),
      null
    );
  });

  it("Plus tier allows unlimited Edge TTS + AI budget while strictly blocking frontier TTS (402)", () => {
    const store = new InMemoryQuotaStore();
    const core = new UserQuotaLedgerCore(store);

    // Plus -> Edge standard TTS: unlimited (0 micro-USD)
    const edge = core.reserve({
      skuId: "edge_tts:neural",
      capability: "tts_standard",
      estimatedUnits: 250_000,
      paidTier: "plus",
      isAuthenticated: true,
      nowMs: BASE_NOW,
    });
    assert.equal(edge.allowed, true);
    assert.equal(edge.code, "ZERO_COST_BYPASS");
    assert.equal(edge.monthlyUsedMicroUsd, 0);

    // Plus -> Fish Audio frontier TTS: blocked with 402 TIER_REQUIRED (required_tier: pro)
    const fish = core.reserve({
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 2_000,
      paidTier: "plus",
      isAuthenticated: true,
      nowMs: BASE_NOW,
    });
    assert.equal(fish.allowed, false);
    assert.equal(fish.status, 402);
    assert.equal(fish.code, "TIER_REQUIRED");
    assert.equal(fish.reason, "FRONTIER_TTS_REQUIRES_PRO");
    assert.equal(fish.requiredTier, "pro");
    assert.equal(fish.effectiveTier, "plus");
    assert.equal(fish.resetAtIso, null);

    // Plus -> Translation allowed within Plus monthly budget
    const tr = core.reserve({
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "translation",
      estimatedUnits: 10_000,
      estimatedOutputUnits: 5_000,
      paidTier: "plus",
      isAuthenticated: true,
      nowMs: BASE_NOW,
    });
    assert.equal(tr.allowed, true);
    assert.equal(tr.effectiveTier, "plus");
  });

  it("silently starts a server-authoritative 7-day trial, enforces trial cap, and permanently stops after 7 days", () => {
    const store = new InMemoryQuotaStore();
    const core = new UserQuotaLedgerCore(store);

    // Day 0: first authenticated call activates 7-day trial and allows frontier TTS
    const res1 = core.reserve({
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 30_000, // $0.45 = 450,000 micro-USD (< $0.60 daily trial cap)
      paidTier: "free",
      isAuthenticated: true,
      nowMs: BASE_NOW,
    });
    assert.equal(res1.allowed, true);
    assert.equal(res1.effectiveTier, "trial");
    assert.equal(res1.estimatedMicroUsd, 450_000);

    // Second call same day pushes past $0.60 daily trial cap -> 429 RATE_LIMITED with reset_at + retry_after
    const res2 = core.reserve({
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 20_000, // +$0.30 -> $0.75 > $0.60 daily cap
      paidTier: "free",
      isAuthenticated: true,
      nowMs: BASE_NOW + 1_000,
    });
    assert.equal(res2.allowed, false);
    assert.equal(res2.status, 429);
    assert.equal(res2.code, "RATE_LIMITED");
    assert.equal(res2.requiredTier, "pro");
    assert.equal(res2.effectiveTier, "trial");
    assert.equal(res2.resetAtIso, "2026-12-18T00:00:00.000Z");
    assert.ok((res2.retryAfterSeconds ?? 0) >= 60);

    // Day 7 + 1ms: trial permanently expired -> reverts to free -> frontier TTS blocked with 402 TIER_REQUIRED
    const after7Days = BASE_NOW + 7 * 86_400_000 + 1;
    const expired = core.reserve({
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 1_000,
      paidTier: "free",
      isAuthenticated: true,
      nowMs: after7Days,
    });
    assert.equal(expired.allowed, false);
    assert.equal(expired.effectiveTier, "free");
    assert.equal(expired.requiredTier, "pro");
    assert.equal(expired.status, 402);
    assert.equal(expired.code, "TIER_REQUIRED");
    assert.equal(expired.reason, "FRONTIER_TTS_REQUIRES_PRO");
  });

  it("refunds failed upstream reservations immediately and auto-reclaims stale abandoned reservations after 5 minutes", () => {
    const store = new InMemoryQuotaStore();
    const core = new UserQuotaLedgerCore(store);

    // Reserve $1.20 on Pro (daily cap = $1.50)
    const r1 = core.reserve({
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 80_000, // $1.20
      paidTier: "pro",
      isAuthenticated: true,
      nowMs: BASE_NOW,
    });
    assert.equal(r1.allowed, true);
    assert.equal(r1.dailyUsedMicroUsd, 1_200_000);

    // Upstream fails -> reconcile(succeeded: false) refunds 100%
    assert.equal(
      core.reconcile({ reservationId: r1.reservationId, succeeded: false, actualMicroUsd: 0, nowMs: BASE_NOW + 500 }),
      true
    );

    // Another $1.20 reservation now succeeds cleanly
    const r2 = core.reserve({
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 80_000,
      paidTier: "pro",
      isAuthenticated: true,
      nowMs: BASE_NOW + 1_000,
    });
    assert.equal(r2.allowed, true);

    // Suppose Worker crashed before reconciling r2 -> after 5 min + 1s, r2 auto-reclaims
    const afterStale = BASE_NOW + 1_000 + STALE_RESERVATION_TTL_MS + 1;
    const r3 = core.reserve({
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 80_000,
      paidTier: "pro",
      isAuthenticated: true,
      nowMs: afterStale,
    });
    assert.equal(r3.allowed, true);
    assert.equal(r3.dailyUsedMicroUsd, 1_200_000);
  });

  it("enforces unified multi-model Pro monthly cap across Fish Audio + MiMo + Gemini together", () => {
    const store = new InMemoryQuotaStore();
    const core = new UserQuotaLedgerCore(store);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.pro.monthlyMicroUsd, 6_000_000);

    // Spread 2 days of $1.50/day Fish S3 Pro (200,000 bytes = 13,334s < 18,000s 5h duration cap)
    // + 2 days of $1.50/day Gemini translation = $6.00 unified monthly micro-USD cap
    for (let dayOffset = 0; dayOffset < 2; dayOffset += 1) {
      const ts = BASE_NOW + dayOffset * 86_400_000;
      const r = core.reserve({
        skuId: "fish_audio:s3-pro-free",
        capability: "tts_frontier",
        estimatedUnits: 100_000, // $1.50
        paidTier: "pro",
        isAuthenticated: true,
        nowMs: ts,
      });
      assert.equal(r.allowed, true);
      core.reconcile({ reservationId: r.reservationId, succeeded: true, nowMs: ts + 100 });
    }
    for (let dayOffset = 2; dayOffset < 4; dayOffset += 1) {
      const ts = BASE_NOW + dayOffset * 86_400_000;
      const r = core.reserve({
        skuId: "google_vertex_ai:gemini-3.8-flash",
        capability: "translation",
        articleKey: `article_unified_${dayOffset}`,
        estimatedUnits: 10_000_000, // $1.50
        paidTier: "pro",
        isAuthenticated: true,
        nowMs: ts,
      });
      assert.equal(r.allowed, true);
      core.reconcile({ reservationId: r.reservationId, succeeded: true, nowMs: ts + 100 });
    }

    // Day 5 in same UTC month: even a tiny MiMo call (well under 5h duration) is blocked by unified $6.00 monthly cap
    const blocked = core.reserve({
      skuId: "xiaomi_mimo:mimo-v2.6-tts",
      capability: "tts_frontier",
      estimatedUnits: 1_000,
      paidTier: "pro",
      isAuthenticated: true,
      nowMs: BASE_NOW + 4 * 86_400_000,
    });
    assert.equal(blocked.allowed, false);
    assert.equal(blocked.status, 402);
    assert.equal(blocked.code, "QUOTA_EXCEEDED");
    assert.equal(blocked.reason, "MONTHLY_QUOTA_EXCEEDED");
    assert.equal(blocked.fallbackToStandard, true);
    assert.equal(blocked.requiredTier, null);
    assert.equal(blocked.effectiveTier, "pro");
    assert.equal(blocked.resetAtIso, "2027-01-01T00:00:00.000Z");

    // Standard Edge TTS remains unlimited even when monthly frontier cap is exhausted!
    const edgeStillWorks = core.reserve({
      skuId: "edge_tts:neural",
      capability: "tts_standard",
      estimatedUnits: 100_000,
      paidTier: "pro",
      isAuthenticated: true,
      nowMs: BASE_NOW + 4 * 86_400_000,
    });
    assert.equal(edgeStillWorks.allowed, true);
    assert.equal(edgeStillWorks.code, "ZERO_COST_BYPASS");
  });

  it("prioritizes monthly 402 QUOTA_EXCEEDED over daily 429 RATE_LIMITED when monthly pool is exhausted", () => {
    const store = new InMemoryQuotaStore();
    const core = new UserQuotaLedgerCore(store);

    // Pro user uses $1.50/day Fish on days 0..1 ($3.00, 13,334s < 18,000s) + $1.50 Gemini on day 2 ($4.50)
    // + $1.35 Gemini on day 3 ($5.85 monthly, $1.35 daily)
    for (let dayOffset = 0; dayOffset < 2; dayOffset += 1) {
      const ts = BASE_NOW + dayOffset * 86_400_000;
      const r = core.reserve({
        skuId: "fish_audio:s3-pro-free",
        capability: "tts_frontier",
        estimatedUnits: 100_000,
        paidTier: "pro",
        isAuthenticated: true,
        nowMs: ts,
      });
      assert.equal(r.allowed, true);
      core.reconcile({ reservationId: r.reservationId, succeeded: true, nowMs: ts + 100 });
    }
    const day2 = BASE_NOW + 2 * 86_400_000;
    const g2 = core.reserve({
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "translation",
      articleKey: "article_day2",
      estimatedUnits: 10_000_000, // $1.50
      paidTier: "pro",
      isAuthenticated: true,
      nowMs: day2,
    });
    assert.equal(g2.allowed, true);
    core.reconcile({ reservationId: g2.reservationId, succeeded: true, nowMs: day2 + 100 });

    const day3 = BASE_NOW + 3 * 86_400_000;
    const partial = core.reserve({
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "translation",
      articleKey: "article_day3",
      estimatedUnits: 9_000_000, // $1.35 -> monthly $5.85, daily $1.35
      paidTier: "pro",
      isAuthenticated: true,
      nowMs: day3,
    });
    assert.equal(partial.allowed, true);

    // Next $0.30 call exceeds BOTH daily ($1.65 > $1.50) AND monthly ($6.15 > $6.00) while staying under 5h duration.
    // Must report 402 QUOTA_EXCEEDED with next-month reset_at (never a misleading midnight retry).
    const blocked = core.reserve({
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 20_000, // $0.30 (1,334s -> total 14,668s < 18,000s)
      paidTier: "pro",
      isAuthenticated: true,
      nowMs: day3 + 1_000,
    });
    assert.equal(blocked.allowed, false);
    assert.equal(blocked.status, 402);
    assert.equal(blocked.code, "QUOTA_EXCEEDED");
    assert.equal(blocked.reason, "MONTHLY_QUOTA_EXCEEDED");
    assert.equal(blocked.resetAtIso, "2027-01-01T00:00:00.000Z");
  });
});

describe("Structured 402/429 JSON error payloads & REVENUECAT_SECRET_API_KEY fail-closed diagnostics", () => {
  const BASE_NOW = Date.UTC(2026, 11, 17, 5, 0, 0);

  it("emits complete structured 402 (TIER_REQUIRED / QUOTA_EXCEEDED) and 429 (RATE_LIMITED) JSON fields for iOS UI", async () => {
    const storeByName = new Map();
    const quotaNamespace = makeMockQuotaNamespace(storeByName);
    const configuredEnv = {
      USER_QUOTA_LEDGER: quotaNamespace,
      REVENUECAT_SECRET_API_KEY: "rc_secret_fixture_configured",
    };

    // 1. 402 TIER_REQUIRED: Plus user requests Fish frontier TTS
    const plusFrontier = await enforceEdgeUserQuota({
      env: configuredEnv,
      userId: "user_plus_structured",
      trustedWorkerTierHeader: "plus",
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 2_000,
      nowMs: BASE_NOW,
    });
    assert.equal(plusFrontier.allowed, false);
    assert.equal(plusFrontier.response.status, 402);
    assert.equal(plusFrontier.response.headers.get("X-ReaderPod-Tier"), "plus");
    assert.equal(plusFrontier.response.headers.get("Retry-After"), null);
    assert.equal(plusFrontier.response.headers.get(QUOTA_DEGRADED_HEADER), null);
    const tierBody = await plusFrontier.response.json();
    assert.equal(tierBody.code, "TIER_REQUIRED");
    assert.equal(typeof tierBody.message, "string");
    assert.ok(tierBody.message.length > 0);
    assert.equal(tierBody.required_tier, "pro");
    assert.equal(tierBody.current_tier, "plus");
    assert.equal(tierBody.tier, "plus");
    assert.equal(tierBody.retry_after_seconds, null);
    assert.equal(tierBody.reset_at, null);

    // 2. 429 RATE_LIMITED: Free anonymous user hits daily AI cap -> required_tier: "plus", retry_after_seconds, reset_at
    const freeDaily1 = await enforceEdgeUserQuota({
      env: configuredEnv,
      clientIp: "203.0.113.42",
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "translation",
      estimatedUnits: 500_000, // 75,000 micro-USD (< $0.10 daily cap)
      nowMs: BASE_NOW,
    });
    assert.equal(freeDaily1.allowed, true);
    const freeDaily2 = await enforceEdgeUserQuota({
      env: configuredEnv,
      clientIp: "203.0.113.42",
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "translation",
      estimatedUnits: 500_000, // +75,000 -> 150,000 > 100,000 daily cap
      nowMs: BASE_NOW + 1_000,
    });
    assert.equal(freeDaily2.allowed, false);
    assert.equal(freeDaily2.response.status, 429);
    assert.equal(freeDaily2.response.headers.get("X-ReaderPod-Tier"), "free");
    assert.equal(freeDaily2.response.headers.get(QUOTA_DEGRADED_HEADER), null);
    const retryAfterHeader = Number(freeDaily2.response.headers.get("Retry-After"));
    assert.ok(Number.isInteger(retryAfterHeader) && retryAfterHeader >= 60);
    const rateBody = await freeDaily2.response.json();
    assert.equal(rateBody.code, "RATE_LIMITED");
    assert.equal(typeof rateBody.message, "string");
    assert.equal(rateBody.required_tier, "plus");
    assert.equal(rateBody.current_tier, "free");
    assert.equal(rateBody.retry_after_seconds, retryAfterHeader);
    assert.equal(rateBody.reset_at, "2026-12-18T00:00:00.000Z");

    // 3. 402 QUOTA_EXCEEDED: Trial user exhausts $1.50 monthly cap across 3 days -> required_tier: "pro", reset_at: next month
    for (let dayOffset = 0; dayOffset < 3; dayOffset += 1) {
      const ts = BASE_NOW + dayOffset * 86_400_000;
      const ok = await enforceEdgeUserQuota({
        env: configuredEnv,
        userId: "user_trial_monthly",
        skuId: "fish_audio:s3-pro-free",
        capability: "tts_frontier",
        estimatedUnits: 33_333, // ~$0.50/day * 3 = ~$1.50
        revenueCatFetcher: async () => Response.json({ subscriber: { entitlements: {} } }),
        nowMs: ts,
      });
      assert.equal(ok.allowed, true);
      await reconcileEdgeUserQuota(ok, { succeeded: true, actualUnits: 33_333, nowMs: ts + 100 });
    }
    const monthlyBlocked = await enforceEdgeUserQuota({
      env: configuredEnv,
      userId: "user_trial_monthly",
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 2_000,
      revenueCatFetcher: async () => Response.json({ subscriber: { entitlements: {} } }),
      nowMs: BASE_NOW + 3 * 86_400_000,
    });
    assert.equal(monthlyBlocked.allowed, false);
    assert.equal(monthlyBlocked.response.status, 402);
    assert.equal(monthlyBlocked.response.headers.get("Retry-After"), null);
    const monthlyBody = await monthlyBlocked.response.json();
    assert.equal(monthlyBody.code, "QUOTA_EXCEEDED");
    assert.equal(typeof monthlyBody.message, "string");
    assert.equal(monthlyBody.required_tier, "pro");
    assert.equal(monthlyBody.current_tier, "trial");
    assert.equal(monthlyBody.retry_after_seconds, null);
    assert.equal(monthlyBody.reset_at, "2027-01-01T00:00:00.000Z");

    // 4. Direct helper guard: buildQuotaErrorResponse enforces complete fields even with minimal input
    const fallback429 = buildQuotaErrorResponse(
      {
        allowed: false,
        status: 429,
        code: "RATE_LIMITED",
        effectiveTier: "pro",
        requiredTier: null,
        estimatedMicroUsd: 100,
        dailyUsedMicroUsd: 1_500_000,
        dailyCapMicroUsd: 1_500_000,
        monthlyUsedMicroUsd: 1_500_000,
        monthlyCapMicroUsd: 6_000_000,
        resetAtIso: "2026-12-18T00:00:00.000Z",
      },
      configuredEnv
    );
    assert.equal(fallback429.status, 429);
    assert.equal(fallback429.headers.get("Retry-After"), "60");
    assert.equal(fallback429.headers.get(QUOTA_DEGRADED_HEADER), null);
    const fallback429Body = await fallback429.json();
    assert.equal(fallback429Body.retry_after_seconds, 60);
    assert.equal(fallback429Body.required_tier, null);
    assert.equal(fallback429Body.current_tier, "pro");
    assert.equal(fallback429Body.reset_at, "2026-12-18T00:00:00.000Z");
  });

  it("emits X-ReaderPod-Quota-Degraded: missing_rc_secret when REVENUECAT_SECRET_API_KEY is absent, fails closed, and never poisons tier cache", async () => {
    const storeByName = new Map();
    const quotaNamespace = makeMockQuotaNamespace(storeByName);
    const degradedEnv = {
      USER_QUOTA_LEDGER: quotaNamespace,
      WORKER_SHARED_SECRET: "real-internal-secret",
    };

    // 1. Unauthenticated / unverified caller cannot bypass Pro caps when REVENUECAT_SECRET_API_KEY is absent
    const spoofedAttempt = await enforceEdgeUserQuota({
      env: degradedEnv,
      clientIp: "198.51.100.10",
      trustedWorkerTierHeader: null, // Unverified external request
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 1_000,
      nowMs: BASE_NOW,
    });
    assert.equal(spoofedAttempt.allowed, false);
    assert.equal(spoofedAttempt.degradedReason, QUOTA_DEGRADED_MISSING_RC_SECRET);
    assert.equal(spoofedAttempt.response.status, 402);
    assert.equal(
      spoofedAttempt.response.headers.get(QUOTA_DEGRADED_HEADER),
      QUOTA_DEGRADED_MISSING_RC_SECRET
    );
    const spoofBody = await spoofedAttempt.response.json();
    assert.equal(spoofBody.code, "TIER_REQUIRED");
    assert.equal(spoofBody.current_tier, "free");
    assert.equal(spoofBody.required_tier, "pro");

    // 2. Missing RevenueCat verification is unknown, never verified Free,
    //    AND degraded "free" MUST NOT be written into the 5-min tier_cache so adding the secret recovers immediately.
    const stub = quotaNamespace.get(quotaNamespace.idFromName("user:user_pro_recovery"));
    let rcFetchCalls = 0;
    const rcFetcher = async () => {
      rcFetchCalls += 1;
      return Response.json({
        subscriber: {
          subscriptions: { "pro.monthly": { is_sandbox: false } },
          entitlements: {
            pro: { expires_date: "2027-06-01T00:00:00Z", product_identifier: "pro.monthly" },
          },
        },
      });
    };

    const degradedTier = await resolveAuthoritativePaidTier({
      env: degradedEnv,
      stub,
      userId: "user_pro_recovery",
      revenueCatFetcher: rcFetcher,
      nowMs: BASE_NOW,
    });
    assert.equal(degradedTier, null);
    assert.equal(rcFetchCalls, 0, "Must not call RevenueCat without REVENUECAT_SECRET_API_KEY");
    assert.equal(
      storeByName.get("user:user_pro_recovery").store.getCachedPaidTier(BASE_NOW),
      null,
      "Degraded missing-secret fallback must never poison the 5-minute DO tier cache"
    );

    // Immediately after operator provisions REVENUECAT_SECRET_API_KEY, same user resolves to "pro" with zero stale delay
    const recoveredEnv = { ...degradedEnv, REVENUECAT_SECRET_API_KEY: "rc_secret_fixture_restored" };
    const recoveredTier = await resolveAuthoritativePaidTier({
      env: recoveredEnv,
      stub,
      userId: "user_pro_recovery",
      revenueCatFetcher: rcFetcher,
      nowMs: BASE_NOW + 1_000,
    });
    assert.equal(recoveredTier, "pro");
    assert.equal(rcFetchCalls, 1);

    // 3. Direct UserQuotaLedgerDO.fetch also emits X-ReaderPod-Quota-Degraded when REVENUECAT_SECRET_API_KEY is absent
    const mockSql = {
      exec() {
        return { toArray: () => [] };
      },
    };
    const mockCtx = {
      storage: { sql: mockSql },
      blockConcurrencyWhile(fn) {
        return fn();
      },
    };
    const degradedDo = new UserQuotaLedgerDO(mockCtx, {});
    const doStatusDegraded = await degradedDo.fetch(
      new Request("https://quota-do.internal/status", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ paidTier: "free", isAuthenticated: false, nowMs: BASE_NOW }),
      })
    );
    assert.equal(doStatusDegraded.status, 200);
    assert.equal(
      doStatusDegraded.headers.get(QUOTA_DEGRADED_HEADER),
      QUOTA_DEGRADED_MISSING_RC_SECRET
    );

    const healthyDo = new UserQuotaLedgerDO(mockCtx, { REVENUECAT_SECRET_API_KEY: "rc_secret_fixture_healthy" });
    const doStatusHealthy = await healthyDo.fetch(
      new Request("https://quota-do.internal/status", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ paidTier: "free", isAuthenticated: false, nowMs: BASE_NOW }),
      })
    );
    assert.equal(doStatusHealthy.status, 200);
    assert.equal(doStatusHealthy.headers.get(QUOTA_DEGRADED_HEADER), null);
  });

  it("documents required Cloudflare Secrets and validates infra/wrangler.jsonc quota & post-promo fail-closed config", () => {
    assert.deepEqual([...REQUIRED_QUOTA_CLOUDFLARE_SECRETS], ["REVENUECAT_SECRET_API_KEY"]);

    const wranglerRaw = fs.readFileSync(path.join(INFRA_ROOT, "wrangler.jsonc"), "utf8");
    const wrangler = JSON.parse(wranglerRaw);

    const doBindings = wrangler.durable_objects?.bindings ?? [];
    assert.ok(
      doBindings.some((b) => b.name === "USER_QUOTA_LEDGER" && b.class_name === "UserQuotaLedgerDO"),
      "infra/wrangler.jsonc must bind USER_QUOTA_LEDGER -> UserQuotaLedgerDO"
    );

    const migrations = wrangler.migrations ?? [];
    assert.ok(
      migrations.some((m) => (m.new_sqlite_classes ?? []).includes("UserQuotaLedgerDO")),
      "infra/wrangler.jsonc must register UserQuotaLedgerDO in new_sqlite_classes migration"
    );

    const vars = wrangler.vars ?? {};
    assert.equal(
      "REVENUECAT_SECRET_API_KEY" in vars,
      false,
      "REVENUECAT_SECRET_API_KEY must be provisioned via `wrangler secret put`, NEVER committed to wrangler.jsonc vars"
    );
    assert.notEqual(
      String(vars.EDGE_TTS_ALLOW_PAID_POST_PROMO ?? "").trim().toLowerCase(),
      "true",
      "EDGE_TTS_ALLOW_PAID_POST_PROMO must remain fail-closed (unset/false) in wrangler.jsonc until post-promo approval"
    );
    assert.notEqual(
      String(vars.EDGE_STT_ALLOW_PAID_POST_PROMO ?? "").trim().toLowerCase(),
      "true",
      "EDGE_STT_ALLOW_PAID_POST_PROMO must remain fail-closed (unset/false) in wrangler.jsonc until post-promo approval"
    );
  });
});

describe("Fish Audio TTS & STT 2027-01-01T08:00:00Z post-promo expiry governance (cost-budget-guard)", () => {
  const PRE_PROMO_MS = Date.parse("2027-01-01T07:59:59Z");
  const AT_EXPIRY_MS = Date.parse(FISH_PROMO_EXPIRES_AT_ISO);
  const POST_PROMO_MS = Date.parse("2027-01-02T00:00:00Z");
  const FISH_TTS_ENDPOINT =
    "https://gateway.ai.cloudflare.com/v1/acc/readerpod-ai-gateway/custom-fish-audio/v1/tts";
  const VERCEL_TTS_ENDPOINT =
    "https://gateway.ai.cloudflare.com/v1/acc/readerpod-ai-gateway/custom-vercel-ai-gateway/v4/ai/speech-model";
  const VERCEL_STT_ENDPOINT =
    "https://gateway.ai.cloudflare.com/v1/acc/readerpod-ai-gateway/custom-vercel-ai-gateway/v4/ai/transcription-model";

  it("enforces 2027-01-01T08:00:00Z promo expiry on Fish Audio TTS SKUs with actionable EDGE_TTS_ALLOW_PAID_POST_PROMO guidance", () => {
    resetDefaultEdgeBudgetGuard();
    try {
      assert.equal(FISH_PROMO_EXPIRES_AT_ISO, "2027-01-01T08:00:00Z");
      assert.equal(EDGE_SKU_REGISTRY["fish_audio:s3-pro-free"].promoExpiresAt, FISH_PROMO_EXPIRES_AT_ISO);
      assert.equal(
        EDGE_SKU_REGISTRY["vercel_ai_gateway:fish-audio/s3-pro"].promoExpiresAt,
        FISH_PROMO_EXPIRES_AT_ISO
      );

      for (const [skuId, endpoint] of [
        ["fish_audio:s3-pro-free", FISH_TTS_ENDPOINT],
        ["vercel_ai_gateway:fish-audio/s3-pro", VERCEL_TTS_ENDPOINT],
      ]) {
        // 1 second before expiry -> $0 promo allowed without opt-in
        const pre = admitEdgeFishTtsCall(
          {},
          { skuId, text: "A".repeat(1_000), endpoint, nowMs: PRE_PROMO_MS }
        );
        assert.equal(pre.reservation.reservedGrossMicroUsd, 0);
        reconcileEdgeAdmission(pre, { succeeded: true, actualUnits: 1_000, nowMs: PRE_PROMO_MS });

        // Exactly at 2027-01-01T08:00:00Z -> fails closed with 403 promo_expired & actionable guidance
        assert.throws(
          () =>
            admitEdgeFishTtsCall(
              {},
              { skuId, text: "A".repeat(1_000), endpoint, nowMs: AT_EXPIRY_MS }
            ),
          (err) => {
            assert.ok(err instanceof EdgeBudgetAdmissionError);
            assert.equal(err.reason, "promo_expired");
            assert.equal(err.httpStatus, 403);
            assert.match(err.message, /2027-01-01T08:00:00Z/);
            assert.match(err.message, /\$15\.00\/1M char/);
            assert.match(err.message, /EDGE_TTS_ALLOW_PAID_POST_PROMO="true"/);
            assert.match(err.message, /REVENUECAT_SECRET_API_KEY/);
            return true;
          }
        );

        // Post-promo with explicit EDGE_TTS_ALLOW_PAID_POST_PROMO="true" -> admits at exact $15/1M char rate
        const postApproved = admitEdgeFishTtsCall(
          { EDGE_TTS_ALLOW_PAID_POST_PROMO: "true" },
          { skuId, text: "A".repeat(1_000), endpoint, nowMs: POST_PROMO_MS }
        );
        assert.equal(postApproved.reservation.reservedGrossMicroUsd, 15_000);
        reconcileEdgeAdmission(postApproved, {
          succeeded: false,
          cancelled: true,
          reason: "test_cleanup",
          nowMs: POST_PROMO_MS,
        });
      }
    } finally {
      resetDefaultEdgeBudgetGuard();
    }
  });

  it("enforces 2027-01-01T08:00:00Z promo expiry on Fish Audio STT with isolated EDGE_STT_ALLOW_PAID_POST_PROMO guidance", () => {
    resetDefaultEdgeBudgetGuard();
    try {
      assert.equal(
        EDGE_SKU_REGISTRY["vercel_ai_gateway:fish-audio/transcribe-2-pro"].promoExpiresAt,
        FISH_PROMO_EXPIRES_AT_ISO
      );
      assert.equal(
        EDGE_SKU_REGISTRY["fish_audio:transcribe-2-pro"].promoExpiresAt,
        FISH_PROMO_EXPIRES_AT_ISO
      );

      // Pre-promo Vercel Fish STT succeeds at $0
      const preStt = admitEdgeFishSttCall(
        {},
        {
          skuId: "vercel_ai_gateway:fish-audio/transcribe-2-pro",
          audioSeconds: 1800,
          endpoint: VERCEL_STT_ENDPOINT,
          nowMs: PRE_PROMO_MS,
        }
      );
      assert.equal(preStt.reservation.reservedGrossMicroUsd, 0);
      reconcileEdgeAdmission(preStt, { succeeded: true, actualUnits: 1800, nowMs: PRE_PROMO_MS });

      // Post-promo fails closed even if EDGE_TTS_ALLOW_PAID_POST_PROMO="true" (STT requires separate approval)
      assert.throws(
        () =>
          admitEdgeFishSttCall(
            { EDGE_TTS_ALLOW_PAID_POST_PROMO: "true" },
            {
              skuId: "vercel_ai_gateway:fish-audio/transcribe-2-pro",
              audioSeconds: 1800,
              endpoint: VERCEL_STT_ENDPOINT,
              nowMs: AT_EXPIRY_MS,
            }
          ),
        (err) => {
          assert.ok(err instanceof EdgeBudgetAdmissionError);
          assert.equal(err.reason, "promo_expired");
          assert.equal(err.httpStatus, 403);
          assert.match(err.message, /2027-01-01T08:00:00Z/);
          assert.match(err.message, /\$0\.16\/hr/);
          assert.match(err.message, /EDGE_STT_ALLOW_PAID_POST_PROMO="true"/);
          return true;
        }
      );

      // Post-promo with explicit EDGE_STT_ALLOW_PAID_POST_PROMO="true" admits at exact $0.16/hr ($0.08 per 1800s)
      const postSttApproved = admitEdgeFishSttCall(
        { EDGE_STT_ALLOW_PAID_POST_PROMO: "true" },
        {
          skuId: "vercel_ai_gateway:fish-audio/transcribe-2-pro",
          audioSeconds: 1800,
          endpoint: VERCEL_STT_ENDPOINT,
          nowMs: POST_PROMO_MS,
        }
      );
      assert.equal(postSttApproved.reservation.reservedGrossMicroUsd, 80_000);
      reconcileEdgeAdmission(postSttApproved, {
        succeeded: false,
        cancelled: true,
        reason: "test_cleanup",
        nowMs: POST_PROMO_MS,
      });
    } finally {
      resetDefaultEdgeBudgetGuard();
    }
  });
});

describe("handleCachedTtsSynthesize end-to-end integration with UserQuotaLedgerDO", () => {
  it("blocks Plus user on Fish Audio with 402, allows R2 cache hits at 0 cost, and refunds failed 503 calls", async () => {
    const storeByName = new Map();
    const quotaNamespace = makeMockQuotaNamespace(storeByName);
    const r2Objects = new Map();
    const bucket = {
      async get(key) {
        return r2Objects.get(key) ?? null;
      },
      async put(key, value, opts) {
        const bytes = new Uint8Array(value);
        r2Objects.set(key, {
          body: bytes,
          async arrayBuffer() {
            return bytes.slice().buffer;
          },
          httpMetadata: opts?.httpMetadata,
          customMetadata: opts?.customMetadata,
        });
      },
    };

    const env = {
      CONTENT_BUCKET: bucket,
      USER_QUOTA_LEDGER: quotaNamespace,
      WORKER_SHARED_SECRET: "test-worker-secret",
    };

    // 1. Plus user requests Fish Audio -> blocked with 402 before hitting upstream!
    let upstreamCalls = 0;
    const plusResp = await handleCachedTtsSynthesize(
      new Request("https://api.getreaderpod.app/v1/tts", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Worker-Secret": "test-worker-secret",
          "X-ReaderPod-Verified-Tier": "plus",
        },
        body: JSON.stringify({ text: "Hello frontier voice", provider: "fish_audio", voice_id: "fish_en_aria" }),
      }),
      env,
      undefined,
      async () => {
        upstreamCalls += 1;
        return new Response("audio", { status: 200 });
      },
      "user_plus_1"
    );
    assert.equal(plusResp.status, 402);
    assert.equal(
      plusResp.headers.get(QUOTA_DEGRADED_HEADER),
      QUOTA_DEGRADED_MISSING_RC_SECRET,
      "Missing REVENUECAT_SECRET_API_KEY in env must emit diagnostic degraded header"
    );
    const plusBody = await plusResp.json();
    assert.equal(plusBody.code, "TIER_REQUIRED");
    assert.equal(plusBody.required_tier, "pro");
    assert.equal(plusBody.current_tier, "plus");
    assert.equal(plusBody.retry_after_seconds, null);
    assert.equal(plusBody.reset_at, null);
    assert.equal(upstreamCalls, 0);

    // 1b. Unverified caller spoofing X-ReaderPod-Verified-Tier: pro WITHOUT X-Worker-Secret MUST fail closed to 402
    const spoofResp = await handleCachedTtsSynthesize(
      new Request("https://api.getreaderpod.app/v1/tts", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-ReaderPod-Verified-Tier": "pro",
        },
        body: JSON.stringify({ text: "Spoofed pro request", provider: "fish_audio", voice_id: "fish_en_aria" }),
      }),
      env,
      undefined,
      async () => {
        upstreamCalls += 1;
        return new Response("audio", { status: 200 });
      }
    );
    assert.equal(spoofResp.status, 402);
    assert.equal(spoofResp.headers.get(QUOTA_DEGRADED_HEADER), QUOTA_DEGRADED_MISSING_RC_SECRET);
    const spoofBody = await spoofResp.json();
    assert.equal(spoofBody.code, "TIER_REQUIRED");
    assert.equal(spoofBody.current_tier, "free");
    assert.equal(spoofBody.required_tier, "pro");
    assert.equal(upstreamCalls, 0);

    // 2. Pro user requests Fish Audio -> upstream returns 503 -> reservation refunded (0 micro-USD consumed)
    const proFailResp = await handleCachedTtsSynthesize(
      new Request("https://api.getreaderpod.app/v1/tts", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Worker-Secret": "test-worker-secret",
          "X-ReaderPod-Verified-Tier": "pro",
        },
        body: JSON.stringify({ text: "Fail and refund me", provider: "fish_audio", voice_id: "fish_en_aria" }),
      }),
      env,
      undefined,
      async () => new Response("upstream error", { status: 503 }),
      "user_pro_1"
    );
    assert.equal(proFailResp.status, 503);
    const proStatusAfterFail = storeByName.get("user:user_pro_1").core.status({
      paidTier: "pro",
      isAuthenticated: true,
    });
    assert.equal(proStatusAfterFail.monthlyUsedMicroUsd, 0);

    // 3. Pro user succeeds -> bills once, caches in R2, then second replay hits R2 at 0 extra cost
    const text = "A".repeat(1_000);
    const proOk1 = await handleCachedTtsSynthesize(
      new Request("https://api.getreaderpod.app/v1/tts", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Worker-Secret": "test-worker-secret",
          "X-ReaderPod-Verified-Tier": "pro",
        },
        body: JSON.stringify({ text, provider: "fish_audio", voice_id: "fish_en_aria" }),
      }),
      env,
      undefined,
      async () =>
        new Response(new Uint8Array([1, 2, 3, 4]), {
          status: 200,
          headers: { "Content-Type": "audio/mpeg" },
        }),
      "user_pro_1"
    );
    assert.equal(proOk1.status, 200);
    await proOk1.arrayBuffer();
    // Wait a tick for unawaited cache tee write in test mode
    await new Promise((r) => setTimeout(r, 20));
    const usedAfterFirst = storeByName.get("user:user_pro_1").core.status({
      paidTier: "pro",
      isAuthenticated: true,
    }).monthlyUsedMicroUsd;
    assert.equal(usedAfterFirst, 15_000); // 1,000 bytes @ $15/1M = 15,000 micro-USD

    const proOk2 = await handleCachedTtsSynthesize(
      new Request("https://api.getreaderpod.app/v1/tts", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Worker-Secret": "test-worker-secret",
          "X-ReaderPod-Verified-Tier": "pro",
        },
        body: JSON.stringify({ text, provider: "fish_audio", voice_id: "fish_en_aria" }),
      }),
      env,
      undefined,
      async () => {
        throw new Error("Should not hit upstream on R2 cache hit");
      },
      "user_pro_1"
    );
    assert.equal(proOk2.status, 200);
    assert.equal(proOk2.headers.get("X-ReaderPod-Cache"), "HIT");
    const usedAfterReplay = storeByName.get("user:user_pro_1").core.status({
      paidTier: "pro",
      isAuthenticated: true,
    }).monthlyUsedMicroUsd;
    assert.equal(usedAfterReplay, usedAfterFirst);
  });
});

it("rollback membership cannot trust old unscoped cache, opposite-store or unverifiable receipts (#602)", async () => {
  const BASE_NOW = Date.UTC(2026, 11, 17);
  const ledger = makeMockQuotaNamespace(new Map());
  const stub = ledger.get(ledger.idFromName("user:fixture.rollback"));
  await stub.fetch("https://quota-do.internal/tier-cache/set", {
    method: "POST", body: JSON.stringify({ paidTier: "pro", nowMs: BASE_NOW }),
  });
  const read = (payload, status = 200, environment = "production") => resolveAuthoritativePaidTier({
    env: { REVENUECAT_SECRET_API_KEY: "fixture", REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT: environment },
    stub, userId: "fixture.rollback", nowMs: BASE_NOW,
    revenueCatFetcher: async () => Response.json(payload, { status }),
  });
  const mixed = { subscriber: {
    entitlements: { pro: { product_identifier: "a", expires_date: null }, plus: { product_identifier: "b", expires_date: null } },
    subscriptions: { a: { is_sandbox: true }, b: { is_sandbox: false } },
  } };
  const grace = structuredClone(mixed);
  grace.subscriber.entitlements.plus.expires_date = new Date(BASE_NOW - 86400000).toISOString();
  grace.subscriber.entitlements.plus.grace_period_expires_date = new Date(BASE_NOW + 86400000).toISOString();
  assert.equal(await read(grace), "plus");
  grace.subscriber.entitlements.plus.grace_period_expires_date = new Date(BASE_NOW - 3600000).toISOString();
  assert.equal(await read(grace), "free");
  assert.equal(await read(mixed), "plus");
  assert.equal(await read(mixed, 200, "sandbox"), "pro");
  assert.equal(await read({ subscriber: { entitlements: {} } }), "free");
  assert.equal(await read({}), null);
  assert.equal(await read({}, 404), null);
  assert.equal(await read({}, 503), null);
  assert.equal(await read({ subscriber: { entitlements: mixed.subscriber.entitlements } }), null);
});

it("applies AbortSignal.timeout(3500) to V1 RevenueCat fallback and caches free/plus polls for 15s with immediate purchase bust", async (t) => {
  invalidateShortPaidTierCache();
  t.after(() => {
    invalidateShortPaidTierCache();
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
  });

  // 1. V1 RevenueCat fallback always passes a timeout AbortSignal and fails closed on TimeoutError
  const v1Ledger = makeMockQuotaNamespace(new Map());
  const v1Stub = v1Ledger.get(v1Ledger.idFromName("user:fixture.v1-timeout"));
  let observedV1Signal = null;
  const timedOutV1 = await resolveAuthoritativePaidTier({
    env: { REVENUECAT_SECRET_API_KEY: "v1_fixture" },
    stub: v1Stub,
    userId: "fixture.v1-timeout",
    revenueCatFetcher: async (_url, init) => {
      observedV1Signal = init?.signal ?? null;
      throw new DOMException("The operation timed out.", "TimeoutError");
    },
  });
  assert.ok(observedV1Signal instanceof AbortSignal, "V1 RevenueCat fallback must pass an AbortSignal.timeout");
  assert.equal(timedOutV1, null, "Timed-out V1 RevenueCat lookup must fail closed to null");

  // 2. Bounded DO SQLite non-Pro cache (120s) + short 15s isolate cache deduplicate repeated free/plus lookups
  assert.equal(SHORT_NON_PRO_TIER_CACHE_TTL_MS, 15_000);
  assert.equal(NON_PRO_TIER_CACHE_TTL_MS, 120_000);
  const pollLedger = makeMockQuotaNamespace(new Map());
  const pollStub = pollLedger.get(pollLedger.idFromName("user:fixture.short-cache"));
  const v2Env = {
    USER_QUOTA_LEDGER: pollLedger,
    REVENUECAT_DJANGO_MEMBERSHIP_ENABLED: "true",
    REVENUECAT_DJANGO_READ_ONLY_API_KEY: "v2_short_cache_key",
    INTERNAL_WORKER_SECRET: "short-cache-worker-secret",
  };
  let directRcCalls = 0;
  let directTier = "plus";
  const directFetcher = async () => {
    directRcCalls += 1;
    if (directTier === "free") {
      return Response.json({ object: "list", next_page: null, items: [] });
    }
    return Response.json({
      object: "list",
      next_page: null,
      items: [{
        environment: "production",
        gives_access: true,
        status: "active",
        ends_at: Date.UTC(2027, 6, 1),
        entitlements: { items: [{ lookup_key: directTier }] },
      }],
    });
  };

  const T0 = Date.UTC(2026, 11, 20, 4, 0, 0);
  assert.equal(
    await resolveAuthoritativePaidTier({
      env: v2Env, stub: pollStub, userId: "fixture.short-cache",
      revenueCatFetcher: directFetcher, nowMs: T0, allowShortNonProCache: true,
    }),
    "plus"
  );
  assert.equal(directRcCalls, 1);

  // Within 120s DO cache TTL -> cache hit (0 extra RevenueCat calls)
  assert.equal(
    await resolveAuthoritativePaidTier({
      env: v2Env, stub: pollStub, userId: "fixture.short-cache",
      revenueCatFetcher: directFetcher, nowMs: T0 + NON_PRO_TIER_CACHE_TTL_MS - 1, allowShortNonProCache: true,
    }),
    "plus"
  );
  assert.equal(directRcCalls, 1);

  // At 120s DO cache expiry -> cache miss -> refreshes live
  directTier = "free";
  assert.equal(
    await resolveAuthoritativePaidTier({
      env: v2Env, stub: pollStub, userId: "fixture.short-cache",
      revenueCatFetcher: directFetcher, nowMs: T0 + NON_PRO_TIER_CACHE_TTL_MS, allowShortNonProCache: true,
    }),
    "free"
  );
  assert.equal(directRcCalls, 2);

  // End-to-end GET /v1/quota/me polls deduplicate within 15s and bust immediately on purchase/verification calls
  const subject = "fixture.quota-poll-owner";
  let liveTier = "free";
  let rcFetchCount = 0;
  t.mock.method(globalThis, "fetch", async (input) => {
    const url = new URL(input instanceof Request ? input.url : String(input));
    assert.equal(url.origin, "https://api.revenuecat.com");
    rcFetchCount += 1;
    if (liveTier === "unavailable") return new Response(null, { status: 503 });
    if (liveTier === "free") return Response.json({ object: "list", next_page: null, items: [] });
    return Response.json({
      object: "list",
      next_page: null,
      items: [{
        environment: "production",
        gives_access: true,
        status: "active",
        ends_at: Date.now() + 60_000,
        entitlements: { items: [{ lookup_key: liveTier }] },
      }],
    });
  });
  setClerkJwtVerifierForTests(async token => token === subject ? { ok: true, sub: subject } : { ok: false });
  setContainerFetchForTests(async request => {
    const pathname = new URL(request.url).pathname;
    if (pathname === "/v1/internal/accounts/product-session") {
      return existingOwnerReceipt(request, "Bearer " + subject);
    }
    return Response.json({ ok: true });
  });

  const callWorker = (method, pathname, body) => worker.fetch(
    new Request("https://readerpod.invalid" + pathname, {
      method,
      headers: {
        Authorization: "Bearer " + subject,
        ...(body ? { "Content-Type": "application/json" } : {}),
      },
      ...(body ? { body: JSON.stringify(body) } : {}),
    }),
    v2Env,
    { waitUntil() {} }
  );

  // Two rapid GET /v1/quota/me polls -> only 1 RevenueCat HTTP call
  assert.equal((await callWorker("GET", "/v1/quota/me")).status, 200);
  assert.equal((await callWorker("GET", "/v1/quota/me")).status, 200);
  assert.equal(rcFetchCount, 1, "Repeated /v1/quota/me polls within 15s must reuse short free/plus cache");

  // Explicit refresh=1 bypasses and busts the short cache immediately
  liveTier = "plus";
  const refreshed = await callWorker("GET", "/v1/quota/me?refresh=1");
  assert.equal(refreshed.status, 200);
  assert.equal((await refreshed.json()).paid_tier, "plus");
  assert.equal(rcFetchCount, 2);

  // Next ordinary poll caches "plus" for 15s -> 1 miss (since refresh=1 bypassed), then hit
  assert.equal((await (await callWorker("GET", "/v1/quota/me")).json()).paid_tier, "plus");
  assert.equal((await (await callWorker("GET", "/v1/quota/me")).json()).paid_tier, "plus");
  assert.equal(rcFetchCount, 3);

  // Purchase sync (POST /v1/sync/entitlements/sync) busts short cache immediately -> upgraded Pro visible on very next /v1/quota/me
  liveTier = "pro";
  assert.equal((await callWorker("POST", "/v1/sync/entitlements/sync", {})).status, 200);
  const rcAfterSync = rcFetchCount;
  const afterUpgrade = await callWorker("GET", "/v1/quota/me");
  assert.equal(afterUpgrade.status, 200);
  assert.equal((await afterUpgrade.json()).effective_tier, "pro");
  assert.equal(rcFetchCount, rcAfterSync + 1, "POST /v1/sync/entitlements/sync must bust short poll cache immediately");
});

function makeRealSqliteQuotaNamespace(t, envOverrides = {}) {
  const instances = new Map();
  return {
    instances,
    idFromName(name) {
      return { toString: () => name };
    },
    get(id) {
      const name = id.toString();
      if (!instances.has(name)) {
        const db = new DatabaseSync(":memory:");
        t.after(() => db.close());
        const ctx = {
          blockConcurrencyWhile: (cb) => cb(),
          storage: {
            sql: {
              exec(sql, ...args) {
                if (!args.length && !sql.trimStart().startsWith("SELECT")) {
                  return db.exec(sql);
                }
                const stmt = db.prepare(sql);
                if (sql.trimStart().startsWith("SELECT")) {
                  return { toArray: () => stmt.all(...args) };
                }
                return { rowsWritten: stmt.run(...args).changes };
              },
            },
          },
        };
        const instance = new UserQuotaLedgerDO(ctx, {
          REVENUECAT_SECRET_API_KEY: "rc_secret_sqlite_fixture",
          ...envOverrides,
        });
        instances.set(name, { db, instance });
      }
      const { instance } = instances.get(name);
      return {
        fetch: (url, init) => instance.fetch(new Request(String(url), init)),
      };
    },
  };
}

describe("Owner-approved pricing & quota alignment (Standard TTS Free block, Frontier 5h/mo, Translation 15/150/500, Folio 30/200/600, MCP 5/day, /v1/quota/me)", () => {
  const BASE_NOW = Date.UTC(2026, 11, 17, 6, 0, 0);

  it("matches exact owner-approved DEFAULT_TIER_QUOTA_POLICIES and supports env overrides", () => {
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.free.allowStandardTts, false);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.free.allowFrontierTts, false);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.free.monthlyTranslationArticleLimit, 15);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.free.monthlyFolioQueryLimit, 30);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.free.dailyMcpLimit, 5);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.free.monthlyFrontierTtsSecondsLimit, 0);

    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.trial.allowStandardTts, true);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.trial.allowFrontierTts, true);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.trial.monthlyTranslationArticleLimit, 150);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.trial.monthlyFolioQueryLimit, 100);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.trial.dailyMcpLimit, null);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.trial.monthlyFrontierTtsSecondsLimit, TRIAL_FRONTIER_TTS_MONTHLY_SECONDS);

    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.plus.allowStandardTts, true);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.plus.allowFrontierTts, false);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.plus.monthlyTranslationArticleLimit, 150);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.plus.monthlyFolioQueryLimit, 200);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.plus.dailyMcpLimit, null);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.plus.monthlyFrontierTtsSecondsLimit, 0);

    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.pro.allowStandardTts, true);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.pro.allowFrontierTts, true);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.pro.monthlyTranslationArticleLimit, 500);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.pro.monthlyFolioQueryLimit, 600);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.pro.dailyMcpLimit, null);
    assert.equal(DEFAULT_TIER_QUOTA_POLICIES.pro.monthlyFrontierTtsSecondsLimit, PRO_FRONTIER_TTS_MONTHLY_SECONDS);
    assert.equal(PRO_FRONTIER_TTS_MONTHLY_SECONDS, 18_000);
    assert.equal(PRO_FRONTIER_TTS_MONTHLY_MS, 18_000_000);

    const overridden = resolveQuotaPoliciesFromEnv({
      QUOTA_FREE_MCP_DAILY_LIMIT: "3",
      QUOTA_PLUS_MCP_DAILY_LIMIT: "unlimited",
      QUOTA_FREE_TRANSLATION_MONTHLY_LIMIT: "20",
      QUOTA_FREE_FOLIO_MONTHLY_LIMIT: "40",
      QUOTA_PRO_FRONTIER_TTS_MONTHLY_SECONDS: "21600",
    });
    assert.equal(overridden.free.dailyMcpLimit, 3);
    assert.equal(overridden.plus.dailyMcpLimit, null);
    assert.equal(overridden.free.monthlyTranslationArticleLimit, 20);
    assert.equal(overridden.free.monthlyFolioQueryLimit, 40);
    assert.equal(overridden.pro.monthlyFrontierTtsSecondsLimit, 21_600);
  });

  it("blocks Standard AI voices (edge_tts) with 402 TIER_REQUIRED for Free (even on R2 cache HIT) while keeping Plus/Pro/Trial unlimited", async (t) => {
    const quotaNamespace = makeRealSqliteQuotaNamespace(t);
    const r2Objects = new Map();
    const bucket = {
      async get(key) {
        return r2Objects.get(key) ?? null;
      },
      async put(key, value, opts) {
        const bytes = new Uint8Array(value);
        r2Objects.set(key, {
          body: bytes,
          async arrayBuffer() {
            return bytes.slice().buffer;
          },
          httpMetadata: opts?.httpMetadata,
          customMetadata: opts?.customMetadata,
        });
      },
    };
    const env = {
      CONTENT_BUCKET: bucket,
      USER_QUOTA_LEDGER: quotaNamespace,
      WORKER_SHARED_SECRET: "tts-gate-secret",
      REVENUECAT_SECRET_API_KEY: "rc_secret_tts_gate",
    };

    // Expire trial for user_free_expired so effectiveTier is strictly "free"
    const freeStub = quotaNamespace.get(quotaNamespace.idFromName("user:user_free_expired"));
    await freeStub.fetch("https://quota-do.internal/status", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ paidTier: "free", isAuthenticated: true, nowMs: BASE_NOW }),
    });
    const afterTrialMs = BASE_NOW + 8 * 86_400_000;

    let upstreamCalls = 0;
    const fakeUpstream = async () => {
      upstreamCalls += 1;
      return new Response(new Uint8Array([0x49, 0x44, 0x33, 0x04]), {
        status: 200,
        headers: { "Content-Type": "audio/mpeg" },
      });
    };

    // 1. Free user requesting Standard AI voice (edge_tts) -> 402 TIER_REQUIRED, 0 upstream calls
    const freeEdgeCold = await handleCachedTtsSynthesize(
      new Request("https://api.getreaderpod.app/v1/tts", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Worker-Secret": "tts-gate-secret",
          "X-ReaderPod-Verified-Tier": "free",
        },
        body: JSON.stringify({ text: "Standard voice test clip.", provider: "edge_tts", voice_id: "edge_en_aria" }),
      }),
      env,
      undefined,
      fakeUpstream,
      { authenticatedUserId: "user_free_expired", nowMs: afterTrialMs }
    );
    assert.equal(freeEdgeCold.status, 402);
    const freeEdgeBody = await freeEdgeCold.json();
    assert.equal(freeEdgeBody.code, "TIER_REQUIRED");
    assert.equal(freeEdgeBody.reason, "STANDARD_TTS_REQUIRES_PLUS");
    assert.equal(freeEdgeBody.required_tier, "plus");
    assert.equal(freeEdgeBody.current_tier, "free");
    assert.equal(freeEdgeBody.message, "AI voices require ReaderPod Plus or Pro.");
    assert.equal(freeEdgeBody.fallback_to_standard, false);
    assert.equal(upstreamCalls, 0);

    // 2. Plus user requesting the same Standard AI voice -> 200 OK, caches clip in R2, 0 micro-USD
    const plusEdge = await handleCachedTtsSynthesize(
      new Request("https://api.getreaderpod.app/v1/tts", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Worker-Secret": "tts-gate-secret",
          "X-ReaderPod-Verified-Tier": "plus",
        },
        body: JSON.stringify({ text: "Standard voice test clip.", provider: "edge_tts", voice_id: "edge_en_aria" }),
      }),
      env,
      undefined,
      fakeUpstream,
      { authenticatedUserId: "user_plus_edge", nowMs: afterTrialMs }
    );
    assert.equal(plusEdge.status, 200);
    await plusEdge.arrayBuffer();
    assert.equal(upstreamCalls, 1);
    assert.equal(r2Objects.size, 1);

    // 3. Free user trying the SAME already-cached edge_tts clip -> STILL blocked 402 (never bypasses via R2 cache!)
    const freeEdgeCached = await handleCachedTtsSynthesize(
      new Request("https://api.getreaderpod.app/v1/tts", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Worker-Secret": "tts-gate-secret",
          "X-ReaderPod-Verified-Tier": "free",
        },
        body: JSON.stringify({ text: "Standard voice test clip.", provider: "edge_tts", voice_id: "edge_en_aria" }),
      }),
      env,
      undefined,
      fakeUpstream,
      { authenticatedUserId: "user_free_expired", nowMs: afterTrialMs }
    );
    assert.equal(freeEdgeCached.status, 402);
    assert.equal((await freeEdgeCached.json()).reason, "STANDARD_TTS_REQUIRES_PLUS");
    assert.equal(upstreamCalls, 1);

    // 4. Pro user & active Trial user hit the cached Standard voice cleanly with 0 cost
    const proEdge = await handleCachedTtsSynthesize(
      new Request("https://api.getreaderpod.app/v1/tts", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Worker-Secret": "tts-gate-secret",
          "X-ReaderPod-Verified-Tier": "pro",
        },
        body: JSON.stringify({ text: "Standard voice test clip.", provider: "edge_tts", voice_id: "edge_en_aria" }),
      }),
      env,
      undefined,
      fakeUpstream,
      { authenticatedUserId: "user_pro_edge", nowMs: afterTrialMs }
    );
    assert.equal(proEdge.status, 200);
    assert.equal(proEdge.headers.get("X-ReaderPod-Cache"), "HIT");

    const trialEdge = await handleCachedTtsSynthesize(
      new Request("https://api.getreaderpod.app/v1/tts", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Worker-Secret": "tts-gate-secret",
          "X-ReaderPod-Verified-Tier": "free",
        },
        body: JSON.stringify({ text: "Standard voice test clip.", provider: "edge_tts", voice_id: "edge_en_aria" }),
      }),
      env,
      undefined,
      fakeUpstream,
      { authenticatedUserId: "user_fresh_trial", nowMs: BASE_NOW }
    );
    assert.equal(trialEdge.status, 200);
    assert.equal(trialEdge.headers.get("X-ReaderPod-Cache"), "HIT");

    // 5. Free user requesting Frontier voice gets fallback_to_standard: false (no misleading Standard voice promise!)
    const freeFrontier = await handleCachedTtsSynthesize(
      new Request("https://api.getreaderpod.app/v1/tts", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Worker-Secret": "tts-gate-secret",
          "X-ReaderPod-Verified-Tier": "free",
        },
        body: JSON.stringify({ text: "Frontier test", provider: "fish_audio", voice_id: "fish_en_aria" }),
      }),
      env,
      undefined,
      fakeUpstream,
      { authenticatedUserId: "user_free_expired", nowMs: afterTrialMs }
    );
    assert.equal(freeFrontier.status, 402);
    const freeFrontierBody = await freeFrontier.json();
    assert.equal(freeFrontierBody.code, "TIER_REQUIRED");
    assert.equal(freeFrontierBody.required_tier, "pro");
    assert.equal(freeFrontierBody.fallback_to_standard, false);
    assert.doesNotMatch(freeFrontierBody.message, /standard.*remain available/i);
  });

  it("enforces Pro Frontier AI voices 5h/mo (18,000s) cap in SQLite DO with fallback_to_standard: true and unlimited Standard fallback", async (t) => {
    const { request } = sqliteQuotaLedger(t);
    const proAccount = { paidTier: "pro", isAuthenticated: true };

    // Spread 5 hours (5 x 54,000 UTF-8 bytes = 5 x 3,600s = 18,000s; $4.05 < $6.00 USD cap!) across 5 days
    for (let day = 0; day < 5; day += 1) {
      const ts = BASE_NOW + day * 86_400_000;
      const res = await request("reserve", {
        ...proAccount,
        skuId: "fish_audio:s3-pro-free",
        capability: "tts_frontier",
        estimatedUnits: 54_000, // exactly 1h = 3,600,000ms ($0.81 < $1.50 daily cap)
        nowMs: ts,
      });
      assert.equal(res.allowed, true, `Hour ${day + 1} should succeed`);
      await request("reconcile", {
        reservationId: res.reservationId,
        succeeded: true,
        actualUnits: 54_000,
        nowMs: ts + 500,
      });
    }

    const statusAtCap = await request("status", { ...proAccount, nowMs: BASE_NOW + 5 * 86_400_000 });
    assert.equal(statusAtCap.frontierTtsSecondsUsedMonth, 18_000);
    assert.equal(statusAtCap.frontierTtsSecondsLimitMonth, 18_000);
    assert.equal(statusAtCap.allowStandardTts, true);
    assert.ok(statusAtCap.monthlyUsedMicroUsd < statusAtCap.monthlyCapMicroUsd, "USD pool still has headroom");

    // Next Frontier TTS call hits 5h/mo duration cap -> 402 QUOTA_EXCEEDED with fallback_to_standard: true
    const blocked = await request("reserve", {
      ...proAccount,
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 1_500, // 100s
      nowMs: BASE_NOW + 5 * 86_400_000,
    });
    assert.equal(blocked.allowed, false);
    assert.equal(blocked.status, 402);
    assert.equal(blocked.code, "QUOTA_EXCEEDED");
    assert.equal(blocked.reason, "FRONTIER_TTS_DURATION_EXCEEDED");
    assert.equal(blocked.fallbackToStandard, true);
    assert.equal(blocked.used, 18_000);
    assert.equal(blocked.limit, 18_000);
    assert.equal(blocked.resetAtIso, "2027-01-01T00:00:00.000Z");

    const httpResp = buildQuotaErrorResponse(blocked);
    assert.equal(httpResp.status, 402);
    const httpBody = await httpResp.json();
    assert.equal(httpBody.reason, "FRONTIER_TTS_DURATION_EXCEEDED");
    assert.equal(httpBody.fallback_to_standard, true);
    assert.equal(httpBody.used, 18_000);
    assert.equal(httpBody.limit, 18_000);

    // Immediately after exhausting 5h Frontier voices, Standard AI voices remain unlimited!
    const fallbackStd = await request("reserve", {
      ...proAccount,
      skuId: "edge_tts:neural",
      capability: "tts_standard",
      estimatedUnits: 100_000,
      nowMs: BASE_NOW + 5 * 86_400_000,
    });
    assert.equal(fallbackStd.allowed, true);
    assert.equal(fallbackStd.code, "ZERO_COST_BYPASS");

    // Next UTC month resets frontier duration cleanly
    const nextMonthMs = Date.UTC(2027, 0, 1, 0, 1, 0);
    const resetOk = await request("reserve", {
      ...proAccount,
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 54_000,
      nowMs: nextMonthMs,
    });
    assert.equal(resetOk.allowed, true);
  });

  it("enforces distinct-article monthly translation cap (15/mo Free, 150 Plus, 500 Pro) without double-counting paragraphs or re-opens", async (t) => {
    const { request } = sqliteQuotaLedger(t);
    // Start & expire 7-day trial so account is strictly Free
    await request("status", { paidTier: "free", isAuthenticated: true, nowMs: BASE_NOW });
    const freeNow = Date.UTC(2027, 0, 5, 10, 0, 0); // new month, trial expired
    const freeAccount = { paidTier: "free", isAuthenticated: true };

    // Article 1: 20 paragraphs translated across 4 separate batch requests -> counts as 1 article!
    for (let batch = 0; batch < 4; batch += 1) {
      const r = await request("reserve", {
        ...freeAccount,
        skuId: "google_vertex_ai:gemini-3.8-flash",
        capability: "translation",
        articleKey: "id:article-01",
        estimatedUnits: 500,
        estimatedOutputUnits: 500,
        nowMs: freeNow + batch * 1_000,
      });
      assert.equal(r.allowed, true);
      await request("reconcile", { reservationId: r.reservationId, succeeded: true, nowMs: freeNow + batch * 1_000 + 200 });
    }
    // Re-opening Article 1 later in the same month -> still counts as 1!
    const reopen = await request("reserve", {
      ...freeAccount,
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "translation",
      articleKey: "id:article-01",
      estimatedUnits: 500,
      estimatedOutputUnits: 500,
      nowMs: freeNow + 86_400_000,
    });
    assert.equal(reopen.allowed, true);
    await request("reconcile", { reservationId: reopen.reservationId, succeeded: true, nowMs: freeNow + 86_400_000 + 100 });

    const afterOne = await request("status", { ...freeAccount, nowMs: freeNow + 86_400_000 + 200 });
    assert.equal(afterOne.translationUsedMonth, 1);
    assert.equal(afterOne.translationLimitMonth, 15);

    // Failed translation of a brand-new article refunds the article slot completely!
    const failedArt = await request("reserve", {
      ...freeAccount,
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "translation",
      articleKey: "id:article-failed-temp",
      estimatedUnits: 500,
      estimatedOutputUnits: 500,
      nowMs: freeNow + 86_400_000 + 500,
    });
    assert.equal(failedArt.allowed, true);
    await request("reconcile", {
      reservationId: failedArt.reservationId,
      succeeded: false,
      actualMicroUsd: 0,
      nowMs: freeNow + 86_400_000 + 600,
    });
    assert.equal(
      (await request("status", { ...freeAccount, nowMs: freeNow + 86_400_000 + 700 })).translationUsedMonth,
      1,
      "Failed translation must refund distinct article count"
    );

    // Translate distinct articles #2..#15 (14 more articles)
    for (let idx = 2; idx <= 15; idx += 1) {
      const ts = freeNow + 2 * 86_400_000 + idx * 1_000;
      const r = await request("reserve", {
        ...freeAccount,
        skuId: "google_vertex_ai:gemini-3.8-flash",
        capability: "translation",
        articleKey: `id:article-${String(idx).padStart(2, "0")}`,
        estimatedUnits: 500,
        estimatedOutputUnits: 500,
        nowMs: ts,
      });
      assert.equal(r.allowed, true, `Article #${idx} should be allowed on Free`);
      await request("reconcile", { reservationId: r.reservationId, succeeded: true, nowMs: ts + 100 });
    }

    const at15 = await request("status", { ...freeAccount, nowMs: freeNow + 2 * 86_400_000 + 20_000 });
    assert.equal(at15.translationUsedMonth, 15);

    // Translating another paragraph of already-counted Article #15 STILL succeeds!
    const moreOf15 = await request("reserve", {
      ...freeAccount,
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "translation",
      articleKey: "id:article-15",
      estimatedUnits: 500,
      estimatedOutputUnits: 500,
      nowMs: freeNow + 2 * 86_400_000 + 25_000,
    });
    assert.equal(moreOf15.allowed, true);
    await request("reconcile", { reservationId: moreOf15.reservationId, succeeded: true, nowMs: freeNow + 2 * 86_400_000 + 26_000 });

    // 16th distinct article on Free -> 402 QUOTA_EXCEEDED (TRANSLATION_LIMIT_EXCEEDED)
    const sixteenth = await request("reserve", {
      ...freeAccount,
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "translation",
      articleKey: "id:article-16",
      estimatedUnits: 500,
      estimatedOutputUnits: 500,
      nowMs: freeNow + 2 * 86_400_000 + 30_000,
    });
    assert.equal(sixteenth.allowed, false);
    assert.equal(sixteenth.status, 402);
    assert.equal(sixteenth.code, "QUOTA_EXCEEDED");
    assert.equal(sixteenth.reason, "TRANSLATION_LIMIT_EXCEEDED");
    assert.equal(sixteenth.used, 15);
    assert.equal(sixteenth.limit, 15);
    assert.equal(sixteenth.requiredTier, "plus");
    assert.equal(sixteenth.resetAtIso, "2027-02-01T00:00:00.000Z");

    // Upgrading to Plus immediately unlocks Article #16 (limit jumps to 150/mo)
    const sixteenthOnPlus = await request("reserve", {
      paidTier: "plus",
      isAuthenticated: true,
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "translation",
      articleKey: "id:article-16",
      estimatedUnits: 500,
      estimatedOutputUnits: 500,
      nowMs: freeNow + 2 * 86_400_000 + 31_000,
    });
    assert.equal(sixteenthOnPlus.allowed, true);
  });

  it("enforces Folio AI monthly query cap (30/mo Free, 100 Trial, 200 Plus, 600 Pro) in SQLite DO with failure refunds", async (t) => {
    const { request } = sqliteQuotaLedger(t);
    await request("status", { paidTier: "free", isAuthenticated: true, nowMs: BASE_NOW });
    const freeNow = Date.UTC(2027, 0, 10, 10, 0, 0);
    const freeAccount = { paidTier: "free", isAuthenticated: true };

    for (let i = 1; i <= 30; i += 1) {
      const ts = freeNow + i * 1_000;
      const r = await request("reserve", {
        ...freeAccount,
        skuId: "google_vertex_ai:gemini-3.8-flash",
        capability: "folio",
        estimatedUnits: 400,
        estimatedOutputUnits: 200,
        nowMs: ts,
      });
      assert.equal(r.allowed, true, `Folio query #${i} should be allowed on Free`);
      await request("reconcile", { reservationId: r.reservationId, succeeded: true, nowMs: ts + 100 });
    }

    // 31st Folio query on Free -> 402 QUOTA_EXCEEDED (FOLIO_LIMIT_EXCEEDED)
    const thirtyFirst = await request("reserve", {
      ...freeAccount,
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "folio",
      estimatedUnits: 400,
      estimatedOutputUnits: 200,
      nowMs: freeNow + 40_000,
    });
    assert.equal(thirtyFirst.allowed, false);
    assert.equal(thirtyFirst.status, 402);
    assert.equal(thirtyFirst.code, "QUOTA_EXCEEDED");
    assert.equal(thirtyFirst.reason, "FOLIO_LIMIT_EXCEEDED");
    assert.equal(thirtyFirst.used, 30);
    assert.equal(thirtyFirst.limit, 30);
    assert.equal(thirtyFirst.requiredTier, "plus");
    assert.equal(thirtyFirst.resetAtIso, "2027-02-01T00:00:00.000Z");

    const httpResp = buildQuotaErrorResponse(thirtyFirst);
    const httpBody = await httpResp.json();
    assert.equal(httpBody.reason, "FOLIO_LIMIT_EXCEEDED");
    assert.equal(httpBody.used, 30);
    assert.equal(httpBody.limit, 30);

    // Failed Folio query on Plus refunds count cleanly
    const plusFail = await request("reserve", {
      paidTier: "plus",
      isAuthenticated: true,
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "folio",
      estimatedUnits: 400,
      estimatedOutputUnits: 200,
      nowMs: freeNow + 41_000,
    });
    assert.equal(plusFail.allowed, true);
    await request("reconcile", {
      reservationId: plusFail.reservationId,
      succeeded: false,
      actualMicroUsd: 0,
      nowMs: freeNow + 41_500,
    });
    const plusStatus = await request("status", { paidTier: "plus", isAuthenticated: true, nowMs: freeNow + 42_000 });
    assert.equal(plusStatus.folioUsedMonth, 30);
    assert.equal(plusStatus.folioLimitMonth, 200);
  });

  it("enforces MCP (OAuth) daily cap (5/day Free -> 6th 429 vs Plus/Pro/Trial unlimited) on /v1/mcp and enforceEdgeMcpDailyQuota", async (t) => {
    const quotaNamespace = makeRealSqliteQuotaNamespace(t);
    const env = {
      USER_QUOTA_LEDGER: quotaNamespace,
      WORKER_SHARED_SECRET: "mcp-quota-secret",
      REVENUECAT_SECRET_API_KEY: "rc_secret_mcp_quota",
    };

    // Expire trial for user_mcp_free so effectiveTier is strictly "free"
    const freeStub = quotaNamespace.get(quotaNamespace.idFromName("user:user_mcp_free"));
    await freeStub.fetch("https://quota-do.internal/status", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ paidTier: "free", isAuthenticated: true, nowMs: BASE_NOW }),
    });
    const day1Ms = Date.UTC(2027, 0, 12, 8, 0, 0);

    const mcpRpc = (method, params, id, tier) =>
      new Request("https://api.getreaderpod.app/v1/mcp", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Worker-Secret": "mcp-quota-secret",
          "X-ReaderPod-Verified-Tier": tier,
        },
        body: JSON.stringify({ jsonrpc: "2.0", id, method, params }),
      });

    // Handshake / discovery methods NEVER consume daily MCP quota
    for (const method of ["initialize", "ping", "tools/list", "resources/list"]) {
      const resp = await handleMcpRequest(mcpRpc(method, {}, 1, "free"), env, {
        authenticatedUserId: "user_mcp_free",
        nowMs: day1Ms,
      });
      assert.equal(resp.status, 200, `${method} must succeed without burning MCP quota`);
    }

    // Calls 1..5 on Free succeed
    for (let i = 1; i <= 5; i += 1) {
      const resp = await handleMcpRequest(
        mcpRpc("tools/call", { name: "get_reading_memory", arguments: {} }, i + 10, "free"),
        env,
        { authenticatedUserId: "user_mcp_free", nowMs: day1Ms + i * 1_000 }
      );
      assert.equal(resp.status, 200, `MCP tool call #${i} should succeed on Free`);
    }

    // 6th MCP call on Free -> 429 RATE_LIMITED (MCP_DAILY_LIMIT_EXCEEDED)
    const sixth = await handleMcpRequest(
      mcpRpc("tools/call", { name: "get_reading_memory", arguments: {} }, 99, "free"),
      env,
      { authenticatedUserId: "user_mcp_free", nowMs: day1Ms + 10_000 }
    );
    assert.equal(sixth.status, 429);
    assert.ok(Number(sixth.headers.get("Retry-After")) >= 60);
    const sixthBody = await sixth.json();
    assert.equal(sixthBody.code, "RATE_LIMITED");
    assert.equal(sixthBody.reason, "MCP_DAILY_LIMIT_EXCEEDED");
    assert.equal(sixthBody.used, 5);
    assert.equal(sixthBody.limit, 5);
    assert.equal(sixthBody.required_tier, "plus");
    assert.equal(sixthBody.reset_at, "2027-01-13T00:00:00.000Z");

    // Next UTC day resets Free MCP daily quota cleanly!
    const day2Ms = Date.UTC(2027, 0, 13, 0, 5, 0);
    const day2Resp = await handleMcpRequest(
      mcpRpc("resources/read", { uri: "readerpod://memory" }, 100, "free"),
      env,
      { authenticatedUserId: "user_mcp_free", nowMs: day2Ms }
    );
    assert.equal(day2Resp.status, 200);

    // Plus user has unlimited MCP invocations (verify 10 consecutive calls all succeed)
    for (let i = 1; i <= 10; i += 1) {
      const gate = await enforceEdgeMcpDailyQuota({
        env,
        userId: "user_mcp_plus",
        trustedWorkerTierHeader: "plus",
        nowMs: day1Ms + i * 500,
      });
      assert.equal(gate.allowed, true, `Plus MCP call #${i} must be unlimited`);
    }

    // Env override QUOTA_FREE_MCP_DAILY_LIMIT=2 blocks 3rd call
    const customNs = makeRealSqliteQuotaNamespace(t, { QUOTA_FREE_MCP_DAILY_LIMIT: "2" });
    const customEnv = {
      USER_QUOTA_LEDGER: customNs,
      REVENUECAT_SECRET_API_KEY: "rc_secret_custom_mcp",
    };
    const customStub = customNs.get(customNs.idFromName("user:user_mcp_custom"));
    await customStub.fetch("https://quota-do.internal/status", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ paidTier: "free", isAuthenticated: true, nowMs: BASE_NOW }),
    });
    for (let i = 1; i <= 2; i += 1) {
      const ok = await enforceEdgeMcpDailyQuota({
        env: customEnv,
        userId: "user_mcp_custom",
        trustedWorkerTierHeader: "free",
        nowMs: day1Ms + i * 100,
      });
      assert.equal(ok.allowed, true);
    }
    const thirdBlocked = await enforceEdgeMcpDailyQuota({
      env: customEnv,
      userId: "user_mcp_custom",
      trustedWorkerTierHeader: "free",
      nowMs: day1Ms + 500,
    });
    assert.equal(thirdBlocked.allowed, false);
    assert.equal(thirdBlocked.response.status, 429);
    const thirdBody = await thirdBlocked.response.json();
    assert.equal(thirdBody.used, 2);
    assert.equal(thirdBody.limit, 2);
  });

  it("exposes all 10 additive structured usage fields on GET /v1/quota/me across Free, Trial, Plus & Pro", async (t) => {
    invalidateShortPaidTierCache();
    const quotaNamespace = makeRealSqliteQuotaNamespace(t);
    const tiers = new Map([
      ["owner.free", "free"],
      ["owner.trial", "free"],
      ["owner.plus", "plus"],
      ["owner.pro", "pro"],
    ]);
    t.mock.method(globalThis, "fetch", async (input) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      assert.equal(url.hostname, "api.revenuecat.com");
      const id = decodeURIComponent(url.pathname.slice("/v1/subscribers/".length));
      const tier = tiers.get(id);
      if (!tier || tier === "free") return Response.json({ subscriber: { entitlements: {} } });
      return Response.json({
        subscriber: {
          entitlements: { [tier]: { expires_date: null, product_identifier: `prod.${tier}` } },
          subscriptions: { [`prod.${tier}`]: { is_sandbox: false } },
        },
      });
    });
    setClerkJwtVerifierForTests(async (token) => (tiers.has(token) ? { ok: true, sub: token } : { ok: false }));
    setContainerFetchForTests(async (req) => {
      if (new URL(req.url).pathname === "/v1/internal/accounts/product-session") {
        return existingOwnerReceipt(req, req.headers.get("Authorization"));
      }
      return Response.json({ ok: true });
    });
    t.after(() => {
      invalidateShortPaidTierCache();
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    });

    // Expire owner.free's 7-day trial so effective_tier is "free"
    const freeStub = quotaNamespace.get(quotaNamespace.idFromName("user:owner.free"));
    await freeStub.fetch("https://quota-do.internal/status", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ paidTier: "free", isAuthenticated: true, nowMs: Date.now() - 10 * 86_400_000 }),
    });

    const env = {
      USER_QUOTA_LEDGER: quotaNamespace,
      REVENUECAT_SECRET_API_KEY: "rc_secret_quota_me_fields",
    };
    const fetchQuotaMe = async (subject) => {
      const resp = await worker.fetch(
        new Request("https://api.getreaderpod.app/v1/quota/me", {
          method: "GET",
          headers: { Authorization: `Bearer ${subject}` },
        }),
        env,
        { waitUntil() {} }
      );
      assert.equal(resp.status, 200);
      return resp.json();
    };

    const freeQ = await fetchQuotaMe("owner.free");
    assert.equal(freeQ.effective_tier, "free");
    assert.equal(freeQ.allow_standard_tts, false);
    assert.equal(freeQ.allow_frontier_tts, false);
    assert.equal(freeQ.frontier_tts_allowed, false);
    assert.equal(freeQ.translation_used_month, 0);
    assert.equal(freeQ.translation_limit_month, 15);
    assert.equal(freeQ.folio_used_month, 0);
    assert.equal(freeQ.folio_limit_month, 30);
    assert.equal(freeQ.mcp_used_day, 0);
    assert.equal(freeQ.mcp_limit_day, 5);
    assert.equal(freeQ.frontier_tts_seconds_used_month, 0);
    assert.equal(freeQ.frontier_tts_seconds_limit_month, 0);

    const trialQ = await fetchQuotaMe("owner.trial");
    assert.equal(trialQ.effective_tier, "trial");
    assert.equal(trialQ.allow_standard_tts, true);
    assert.equal(trialQ.allow_frontier_tts, true);
    assert.equal(trialQ.translation_limit_month, 150);
    assert.equal(trialQ.folio_limit_month, 100);
    assert.equal(trialQ.mcp_limit_day, null);
    assert.equal(trialQ.frontier_tts_seconds_limit_month, 7_200);

    const plusQ = await fetchQuotaMe("owner.plus");
    assert.equal(plusQ.effective_tier, "plus");
    assert.equal(plusQ.allow_standard_tts, true);
    assert.equal(plusQ.allow_frontier_tts, false);
    assert.equal(plusQ.translation_limit_month, 150);
    assert.equal(plusQ.folio_limit_month, 200);
    assert.equal(plusQ.mcp_limit_day, null);
    assert.equal(plusQ.frontier_tts_seconds_limit_month, 0);

    const proQ = await fetchQuotaMe("owner.pro");
    assert.equal(proQ.effective_tier, "pro");
    assert.equal(proQ.allow_standard_tts, true);
    assert.equal(proQ.allow_frontier_tts, true);
    assert.equal(proQ.translation_limit_month, 500);
    assert.equal(proQ.folio_limit_month, 600);
    assert.equal(proQ.mcp_limit_day, null);
    assert.equal(proQ.frontier_tts_seconds_limit_month, 18_000);
  });

  it("migrates legacy SQLite quota_reservations tables online without losing existing rows", async (t) => {
    const db = new DatabaseSync(":memory:");
    t.after(() => db.close());
    // Seed pre-migration schema lacking estimated_duration_ms, actual_duration_ms, article_key
    db.exec(`
      CREATE TABLE quota_reservations (
        reservation_id TEXT PRIMARY KEY,
        period TEXT NOT NULL,
        day TEXT NOT NULL,
        sku_id TEXT NOT NULL,
        capability TEXT NOT NULL,
        tier TEXT NOT NULL,
        estimated_units INTEGER NOT NULL,
        actual_units INTEGER,
        reserved_microusd INTEGER NOT NULL,
        settled_microusd INTEGER,
        status TEXT NOT NULL,
        created_at_ms INTEGER NOT NULL,
        updated_at_ms INTEGER NOT NULL
      );
      INSERT INTO quota_reservations (
        reservation_id, period, day, sku_id, capability, tier,
        estimated_units, actual_units, reserved_microusd, settled_microusd,
        status, created_at_ms, updated_at_ms
      ) VALUES (
        'legacy_res_1', '2026-12', '2026-12-17', 'google_vertex_ai:gemini-3.8-flash', 'folio', 'plus',
        1000, 1000, 1500, 1500, 'settled', 1797480000000, 1797480001000
      );
    `);
    const ctx = {
      blockConcurrencyWhile: (cb) => cb(),
      storage: {
        sql: {
          exec(sql, ...args) {
            if (!args.length && !sql.trimStart().startsWith("SELECT")) return db.exec(sql);
            const stmt = db.prepare(sql);
            if (sql.trimStart().startsWith("SELECT")) return { toArray: () => stmt.all(...args) };
            return { rowsWritten: stmt.run(...args).changes };
          },
        },
      },
    };
    const migrated = new UserQuotaLedgerDO(ctx, { REVENUECAT_SECRET_API_KEY: "rc_legacy_mig" });
    const statusResp = await migrated.fetch(
      new Request("https://quota-do.internal/status", {
        method: "POST",
        body: JSON.stringify({ paidTier: "plus", isAuthenticated: true, nowMs: BASE_NOW }),
      })
    );
    assert.equal(statusResp.status, 200);
    const snap = await statusResp.json();
    assert.equal(snap.folioUsedMonth, 1);
    assert.equal(snap.monthlyUsedMicroUsd, 1_500);
    assert.equal(snap.allowStandardTts, true);
  });

  it("wires handleLiveBlockTranslation distinct-article key so 20 paragraphs across 4 batches = 1 count and 16th article on Free = 402", async (t) => {
    const quotaNamespace = makeRealSqliteQuotaNamespace(t);
    // Expire trial for user_trans_free so effectiveTier is strictly "free"
    const stub = quotaNamespace.get(quotaNamespace.idFromName("user:user_trans_free"));
    await stub.fetch("https://quota-do.internal/status", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ paidTier: "free", isAuthenticated: true, nowMs: Date.now() - 10 * 86_400_000 }),
    });

    t.mock.method(globalThis, "fetch", async (_input, init) => {
      const parsed = JSON.parse(String(init?.body || "{}"));
      const userMsg = parsed?.messages?.find?.((m) => m.role === "user")?.content || "";
      const locators = [...String(userMsg).matchAll(/"locator_id"\s*:\s*"([^"]+)"/g)].map((m) => m[1]);
      const items = (locators.length ? locators : ["p0"]).map((locator_id) => ({
        locator_id,
        translated_text: `这是段落 ${locator_id} 关于分布式系统与专注阅读的中文译文内容。`,
      }));
      return Response.json({
        id: "chatcmpl_test_trans",
        object: "chat.completion",
        created: Math.floor(Date.now() / 1000),
        model: "google-vertex-ai/google/gemini-3.8-flash",
        choices: [
          {
            index: 0,
            message: { role: "assistant", content: JSON.stringify({ elements: items }) },
            finish_reason: "stop",
          },
        ],
        usage: { prompt_tokens: 120, completion_tokens: 80, total_tokens: 200 },
      });
    });

    const env = {
      USER_QUOTA_LEDGER: quotaNamespace,
      CF_AIG_TOKEN: "test-aig-token",
      REVENUECAT_SECRET_API_KEY: "rc_secret_trans_e2e",
      WORKER_SHARED_SECRET: "trans-e2e-secret",
    };

    const translateArticle = (title, context, locators) =>
      handleLiveBlockTranslation(
        new Request("https://api.getreaderpod.app/v1/translations/blocks", {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            "X-Worker-Secret": "trans-e2e-secret",
            "X-ReaderPod-Verified-Tier": "free",
          },
          body: JSON.stringify({
            target_lang: "zh-Hans",
            article_title: title,
            article_context: context,
            blocks: locators.map((id) => ({
              locator_id: id,
              text: `English paragraph ${id} about distributed systems and calm reading.`,
            })),
          }),
        }),
        env,
        undefined,
        {
          userId: "user_trans_free",
          clientIp: "198.51.100.5",
          fallbackInputTokens: 512,
          trustedWorkerTierHeader: "free",
        }
      );

    // Article #1: 20 paragraphs across 4 separate 5-paragraph batches -> counts as 1 distinct article!
    for (let batch = 0; batch < 4; batch += 1) {
      const locators = Array.from({ length: 5 }, (_, idx) => `p${batch * 5 + idx}`);
      const resp = await translateArticle("Essay One", "Stable article summary context #1", locators);
      assert.equal(resp.status, 200, `Batch ${batch + 1} of Essay One must succeed`);
    }

    const statusAfter1 = await (
      await stub.fetch("https://quota-do.internal/status", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ paidTier: "free", isAuthenticated: true }),
      })
    ).json();
    assert.equal(statusAfter1.translationUsedMonth, 1, "20 paragraphs of the same article must count as 1");

    // Articles #2..#15 succeed
    for (let art = 2; art <= 15; art += 1) {
      const resp = await translateArticle(`Essay #${art}`, `Stable article context #${art}`, ["p0"]);
      assert.equal(resp.status, 200, `Article #${art} must succeed on Free`);
    }

    // Article #16 -> 402 QUOTA_EXCEEDED (TRANSLATION_LIMIT_EXCEEDED)
    const sixteenth = await translateArticle("Essay #16", "Stable article context #16", ["p0"]);
    assert.equal(sixteenth.status, 402);
    const sixteenthBody = await sixteenth.json();
    assert.equal(sixteenthBody.code, "QUOTA_EXCEEDED");
    assert.equal(sixteenthBody.reason, "TRANSLATION_LIMIT_EXCEEDED");
    assert.equal(sixteenthBody.used, 15);
    assert.equal(sixteenthBody.limit, 15);
    assert.equal(sixteenthBody.required_tier, "plus");
    assert.ok(sixteenthBody.reset_at);
  });

  it("fails closed with 503 on DO stub.fetch outage across enforceEdgeMcpDailyQuota, /v1/mcp, enforceEdgeUserQuota, and GET /v1/quota/me, and cancels unconsumed error bodies", async (t) => {
    invalidateShortPaidTierCache();
    let cancelledErrorBodies = 0;
    let mode = "throw";
    const failingNamespace = {
      idFromName: (name) => ({ toString: () => name }),
      get: () => ({
        async fetch() {
          if (mode === "throw") {
            throw new Error("Simulated Durable Object outage");
          }
          const body = new ReadableStream({
            start(controller) {
              controller.enqueue(new TextEncoder().encode("internal error body"));
              controller.close();
            },
            cancel() {
              cancelledErrorBodies += 1;
            },
          });
          return new Response(body, { status: 500 });
        },
      }),
    };

    const env = {
      USER_QUOTA_LEDGER: failingNamespace,
      WORKER_SHARED_SECRET: "outage-secret",
      REVENUECAT_SECRET_API_KEY: "rc_secret_outage",
    };

    // 1. Direct enforceEdgeMcpDailyQuota throws -> 503 QUOTA_LEDGER_UNAVAILABLE (known tier)
    const mcpGate = await enforceEdgeMcpDailyQuota({
      env,
      userId: "user_outage_mcp",
      trustedWorkerTierHeader: "free",
    });
    assert.equal(mcpGate.allowed, false);
    assert.equal(mcpGate.response.status, 503);
    assert.equal((await mcpGate.response.json()).code, "QUOTA_LEDGER_UNAVAILABLE");

    // 2. /v1/mcp handler when DO throws -> 503 QUOTA_LEDGER_UNAVAILABLE (never unhandled rejection)
    const mcpResp = await handleMcpRequest(
      new Request("https://api.getreaderpod.app/v1/mcp", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Worker-Secret": "outage-secret",
          "X-ReaderPod-Verified-Tier": "free",
        },
        body: JSON.stringify({
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: { name: "get_reading_memory", arguments: {} },
        }),
      }),
      env,
      { authenticatedUserId: "user_outage_mcp" }
    );
    assert.equal(mcpResp.status, 503);
    assert.equal((await mcpResp.json()).code, "QUOTA_LEDGER_UNAVAILABLE");

    // 3. Unknown paidTier (RC unavailable) + DO outage -> 503 MEMBERSHIP_UNAVAILABLE
    const unknownGate = await enforceEdgeUserQuota({
      env,
      userId: "user_outage_unknown",
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "folio",
      estimatedUnits: 500,
      revenueCatFetcher: async () => new Response(null, { status: 503 }),
    });
    assert.equal(unknownGate.allowed, false);
    assert.equal(unknownGate.response.status, 503);
    assert.equal((await unknownGate.response.json()).code, "MEMBERSHIP_UNAVAILABLE");

    // 4. GET /v1/quota/me when DO throws -> 503 QUOTA_LEDGER_UNAVAILABLE
    t.mock.method(globalThis, "fetch", async () => Response.json({ subscriber: { entitlements: {} } }));
    setClerkJwtVerifierForTests(async (tok) => (tok === "user_outage_qme" ? { ok: true, sub: tok } : { ok: false }));
    setContainerFetchForTests(async (req) => {
      if (new URL(req.url).pathname === "/v1/internal/accounts/product-session") {
        return existingOwnerReceipt(req, req.headers.get("Authorization"));
      }
      return Response.json({ ok: true });
    });
    t.after(() => {
      invalidateShortPaidTierCache();
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    });

    const qmeThrow = await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/quota/me", {
        method: "GET",
        headers: { Authorization: "Bearer user_outage_qme" },
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(qmeThrow.status, 503);
    assert.equal((await qmeThrow.json()).code, "QUOTA_LEDGER_UNAVAILABLE");

    // 5. Non-2xx DO responses cancel unconsumed resp.body cleanly
    mode = "http500";
    const nonOkGate = await enforceEdgeMcpDailyQuota({
      env,
      userId: "user_outage_mcp",
      trustedWorkerTierHeader: "free",
    });
    assert.equal(nonOkGate.allowed, false);
    assert.equal(nonOkGate.response.status, 503);

    const qme500 = await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/quota/me?refresh=1", {
        method: "GET",
        headers: { Authorization: "Bearer user_outage_qme" },
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(qme500.status, 503);
    assert.equal(cancelledErrorBodies, 2, "Unconsumed non-ok DO error response bodies must be cancelled");
  });

  it("executes initSchema, /reserve, /reconcile, and /status inside ctx.storage.transactionSync", async (t) => {
    const db = new DatabaseSync(":memory:");
    t.after(() => db.close());
    let txCalls = 0;
    const ctx = {
      blockConcurrencyWhile: (cb) => cb(),
      storage: {
        transactionSync(fn) {
          txCalls += 1;
          db.exec("BEGIN");
          try {
            const out = fn();
            db.exec("COMMIT");
            return out;
          } catch (err) {
            db.exec("ROLLBACK");
            throw err;
          }
        },
        sql: {
          exec(sql, ...args) {
            if (!args.length && !sql.trimStart().startsWith("SELECT")) return db.exec(sql);
            const stmt = db.prepare(sql);
            if (sql.trimStart().startsWith("SELECT")) return { toArray: () => stmt.all(...args) };
            return { rowsWritten: stmt.run(...args).changes };
          },
        },
      },
    };
    const quota = new UserQuotaLedgerDO(ctx, { REVENUECAT_SECRET_API_KEY: "rc_tx_sync" });
    assert.equal(txCalls, 1, "initSchema must run inside transactionSync");

    const post = async (route, body) => {
      const resp = await quota.fetch(
        new Request(`https://quota-do.internal${route}`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(body),
        })
      );
      assert.equal(resp.status, 200);
      return resp.json();
    };

    const res = await post("/reserve", {
      paidTier: "plus",
      isAuthenticated: true,
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "translation",
      articleKey: "id:tx-article",
      estimatedUnits: 1_000,
      estimatedOutputUnits: 1_000,
      nowMs: BASE_NOW,
    });
    assert.equal(res.allowed, true);
    assert.equal(txCalls, 2, "/reserve must run inside transactionSync");

    const rec = await post("/reconcile", {
      reservationId: res.reservationId,
      succeeded: true,
      nowMs: BASE_NOW + 100,
    });
    assert.equal(rec.updated, true);
    assert.equal(txCalls, 3, "/reconcile must run inside transactionSync");

    const snap = await post("/status", {
      paidTier: "plus",
      isAuthenticated: true,
      nowMs: BASE_NOW + 200,
    });
    assert.equal(snap.translationUsedMonth, 1);
    assert.equal(txCalls, 4, "/status must run inside transactionSync");
  });

  it("refunds distinct-article quota on handleLiveBlockTranslationStream total upstream failure and 100%-coalesced requests", async (t) => {
    const quotaNamespace = makeRealSqliteQuotaNamespace(t);
    const expireUser = async (uid) => {
      const stub = quotaNamespace.get(quotaNamespace.idFromName(`user:${uid}`));
      await stub.fetch("https://quota-do.internal/status", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ paidTier: "free", isAuthenticated: true, nowMs: Date.now() - 10 * 86_400_000 }),
      });
      return stub;
    };
    const stubFail = await expireUser("user_sse_fail");
    const stubLeader = await expireUser("user_sse_leader");
    const stubFollower = await expireUser("user_sse_follower");

    const r2Objects = new Map();
    const bucket = {
      async get(key) {
        return r2Objects.get(key) ?? null;
      },
      async put(key, value) {
        r2Objects.set(key, {
          async json() {
            return JSON.parse(String(value));
          },
          async text() {
            return String(value);
          },
        });
      },
    };

    const env = {
      CONTENT_BUCKET: bucket,
      USER_QUOTA_LEDGER: quotaNamespace,
      CF_AIG_TOKEN: "test-sse-token",
      REVENUECAT_SECRET_API_KEY: "rc_secret_sse_refund",
      WORKER_SHARED_SECRET: "sse-refund-secret",
    };

    let mode = "fail";
    let releaseLeader;
    const leaderStarted = new Promise((resolve) => {
      t.mock.method(globalThis, "fetch", async (_input, init) => {
        if (mode === "fail") {
          return new Response("upstream down", { status: 503 });
        }
        resolve();
        await new Promise((r) => {
          releaseLeader = r;
        });
        const body = JSON.parse(String(init?.body || "{}"));
        if (body.stream) {
          const payload = JSON.stringify({
            elements: [{ locator_id: "p_coal", translated_text: "这是单飞合并测试段落的完整中文译文。" }],
          });
          const sse =
            `data: ${JSON.stringify({ id: "cmpl", object: "chat.completion.chunk", created: 1, model: "m", choices: [{ index: 0, delta: { role: "assistant", content: payload }, finish_reason: null }] })}\n\n` +
            `data: ${JSON.stringify({ id: "cmpl", object: "chat.completion.chunk", created: 1, model: "m", choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\n` +
            `data: [DONE]\n\n`;
          return new Response(sse, { status: 200, headers: { "Content-Type": "text/event-stream" } });
        }
        return Response.json({
          id: "cmpl",
          object: "chat.completion",
          created: 1,
          model: "m",
          choices: [
            {
              index: 0,
              message: {
                role: "assistant",
                content: JSON.stringify({
                  elements: [{ locator_id: "p_coal", translated_text: "这是单飞合并测试段落的完整中文译文。" }],
                }),
              },
              finish_reason: "stop",
            },
          ],
          usage: { prompt_tokens: 50, completion_tokens: 50, total_tokens: 100 },
        });
      });
    });

    const pendingWaitUntil = [];
    const ctx = { waitUntil: (p) => pendingWaitUntil.push(p) };

    const makeStreamReq = (title, locatorId, text) =>
      new Request("https://api.getreaderpod.app/v1/translations/blocks/stream", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Worker-Secret": "sse-refund-secret",
          "X-ReaderPod-Verified-Tier": "free",
        },
        body: JSON.stringify({
          target_lang: "zh-Hans",
          article_title: title,
          article_context: `Context for ${title}`,
          blocks: [{ locator_id: locatorId, text }],
        }),
      });

    // 1. Total upstream failure on SSE stream -> refunds distinct-article count & micro-USD
    const failResp = await handleLiveBlockTranslationStream(
      makeStreamReq("Total Failure Essay", "p_fail", "A paragraph whose upstream translation fails completely."),
      env,
      ctx,
      { userId: "user_sse_fail", clientIp: "198.51.100.7", fallbackInputTokens: 512, trustedWorkerTierHeader: "free" },
      { firstElementStallMs: 1_000, interElementStallMs: 1_000, streamTimeoutMs: 2_000, singleRetryTimeoutMs: 1_000 }
    );
    assert.equal(failResp.status, 200);
    await failResp.text();
    await Promise.all(pendingWaitUntil.splice(0));

    const failStatus = await (
      await stubFail.fetch("https://quota-do.internal/status", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ paidTier: "free", isAuthenticated: true }),
      })
    ).json();
    assert.equal(failStatus.translationUsedMonth, 0, "Total-failure SSE stream must refund distinct article count");
    assert.equal(failStatus.monthlyUsedMicroUsd, 0, "Total-failure SSE stream must refund micro-USD");

    // 2. 100%-coalesced follower SSE request -> refunds follower's reservation (0 article count, 0 micro-USD)
    mode = "coalesce";
    const sharedText = "A shared public paragraph coalesced across two concurrent readers.";
    const leaderResp = await handleLiveBlockTranslationStream(
      makeStreamReq("Coalesced Essay", "p_coal", sharedText),
      env,
      ctx,
      { userId: "user_sse_leader", clientIp: "198.51.100.8", fallbackInputTokens: 512, trustedWorkerTierHeader: "free" }
    );
    const leaderTextPromise = leaderResp.text();
    await leaderStarted;

    const followerResp = await handleLiveBlockTranslationStream(
      makeStreamReq("Coalesced Essay", "p_coal", sharedText),
      env,
      ctx,
      { userId: "user_sse_follower", clientIp: "198.51.100.9", fallbackInputTokens: 512, trustedWorkerTierHeader: "free" }
    );
    const followerTextPromise = followerResp.text();

    releaseLeader();
    await Promise.all([leaderTextPromise, followerTextPromise]);
    await Promise.all(pendingWaitUntil.splice(0));

    const leaderStatus = await (
      await stubLeader.fetch("https://quota-do.internal/status", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ paidTier: "free", isAuthenticated: true }),
      })
    ).json();
    const followerStatus = await (
      await stubFollower.fetch("https://quota-do.internal/status", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ paidTier: "free", isAuthenticated: true }),
      })
    ).json();
    assert.equal(leaderStatus.translationUsedMonth, 1, "Leader that ran upstream translation counts 1 article");
    assert.equal(followerStatus.translationUsedMonth, 0, "100%-coalesced follower must refund distinct article count");
    assert.equal(followerStatus.monthlyUsedMicroUsd, 0, "100%-coalesced follower must refund micro-USD");
  });

  it("handles SQLite DO multi-batch partial failure, stale translation rollback, actualAudioDurationMs override, Frontier duration refunds, and double-reconcile no-op", async (t) => {
    const { request } = sqliteQuotaLedger(t);
    const proAccount = { paidTier: "pro", isAuthenticated: true };

    // (a) Batch 1 of article A succeeds, Batch 2 fails & refunds -> article A stays counted as 1
    const b1 = await request("reserve", {
      ...proAccount,
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "translation",
      articleKey: "id:article-partial-fail",
      estimatedUnits: 500,
      estimatedOutputUnits: 500,
      nowMs: BASE_NOW,
    });
    assert.equal(b1.allowed, true);
    await request("reconcile", { reservationId: b1.reservationId, succeeded: true, nowMs: BASE_NOW + 100 });

    const b2 = await request("reserve", {
      ...proAccount,
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "translation",
      articleKey: "id:article-partial-fail",
      estimatedUnits: 500,
      estimatedOutputUnits: 500,
      nowMs: BASE_NOW + 200,
    });
    assert.equal(b2.allowed, true);
    await request("reconcile", {
      reservationId: b2.reservationId,
      succeeded: false,
      actualMicroUsd: 0,
      nowMs: BASE_NOW + 300,
    });
    const afterPartialFail = await request("status", { ...proAccount, nowMs: BASE_NOW + 400 });
    assert.equal(
      afterPartialFail.translationUsedMonth,
      1,
      "Refunding failed batch 2 must never delete settled article A from translation_monthly_articles"
    );

    // (b) Stale abandoned translation reservation for article B rolls back via releaseStaleReservations
    const staleArt = await request("reserve", {
      ...proAccount,
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "translation",
      articleKey: "id:article-stale-abandoned",
      estimatedUnits: 500,
      estimatedOutputUnits: 500,
      nowMs: BASE_NOW + 1_000,
    });
    assert.equal(staleArt.allowed, true);
    assert.equal(
      (await request("status", { ...proAccount, nowMs: BASE_NOW + 2_000 })).translationUsedMonth,
      2
    );
    const afterStaleMs = BASE_NOW + 1_000 + STALE_RESERVATION_TTL_MS + 1;
    assert.equal(
      (await request("status", { ...proAccount, nowMs: afterStaleMs })).translationUsedMonth,
      1,
      "Stale un-reconciled translation reservation must auto-reclaim its article slot after 5 minutes"
    );

    // (c) actualAudioDurationMs settlement override + failed/stale Frontier TTS duration refund + double-reconcile no-op
    const f1 = await request("reserve", {
      ...proAccount,
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 15_000, // estimated 1,000s (1,000,000 ms)
      nowMs: afterStaleMs + 1_000,
    });
    assert.equal(f1.allowed, true);
    // Reconcile with explicit actualAudioDurationMs = 420_000 ms (420s)
    const firstRec = await request("reconcile", {
      reservationId: f1.reservationId,
      succeeded: true,
      actualAudioDurationMs: 420_000,
      nowMs: afterStaleMs + 2_000,
    });
    assert.equal(firstRec.updated, true);
    // Double-reconcile with conflicting failure MUST be a strict no-op
    const secondRec = await request("reconcile", {
      reservationId: f1.reservationId,
      succeeded: false,
      actualAudioDurationMs: 0,
      actualMicroUsd: 0,
      nowMs: afterStaleMs + 3_000,
    });
    assert.equal(secondRec.updated, false);
    assert.equal(
      (await request("status", { ...proAccount, nowMs: afterStaleMs + 4_000 })).frontierTtsSecondsUsedMonth,
      420
    );

    // Failed Frontier TTS reservation refunds duration completely
    const fFail = await request("reserve", {
      ...proAccount,
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 15_000, // +1,000s while in-flight
      nowMs: afterStaleMs + 5_000,
    });
    assert.equal(fFail.allowed, true);
    assert.equal(
      (await request("status", { ...proAccount, nowMs: afterStaleMs + 6_000 })).frontierTtsSecondsUsedMonth,
      1_420
    );
    await request("reconcile", {
      reservationId: fFail.reservationId,
      succeeded: false,
      actualMicroUsd: 0,
      nowMs: afterStaleMs + 7_000,
    });
    assert.equal(
      (await request("status", { ...proAccount, nowMs: afterStaleMs + 8_000 })).frontierTtsSecondsUsedMonth,
      420,
      "Failed Frontier TTS reservation must refund 100% of reserved duration"
    );

    // Stale abandoned Frontier TTS reservation refunds duration after 5 minutes
    const fStale = await request("reserve", {
      ...proAccount,
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 15_000, // +1,000s
      nowMs: afterStaleMs + 9_000,
    });
    assert.equal(fStale.allowed, true);
    assert.equal(
      (await request("status", { ...proAccount, nowMs: afterStaleMs + 10_000 })).frontierTtsSecondsUsedMonth,
      1_420
    );
    assert.equal(
      (
        await request("status", {
          ...proAccount,
          nowMs: afterStaleMs + 9_000 + STALE_RESERVATION_TTL_MS + 1,
        })
      ).frontierTtsSecondsUsedMonth,
      420,
      "Stale abandoned Frontier TTS reservation must refund duration after 5 minutes"
    );
  });
});
