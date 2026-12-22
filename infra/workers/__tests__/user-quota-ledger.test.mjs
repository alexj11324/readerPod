import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import {
  DEFAULT_TIER_QUOTA_POLICIES,
  NON_PRO_TIER_CACHE_TTL_MS,
  QUOTA_DEGRADED_HEADER,
  QUOTA_DEGRADED_MISSING_RC_SECRET,
  REQUIRED_QUOTA_CLOUDFLARE_SECRETS,
  SHORT_NON_PRO_TIER_CACHE_TTL_MS,
  STALE_RESERVATION_TTL_MS,
  UserQuotaLedgerCore,
  UserQuotaLedgerDO,
  buildQuotaErrorResponse,
  enforceEdgeUserQuota,
  estimateQuotaCostMicroUsd,
  invalidateQuotaTierCache,
  invalidateShortPaidTierCache,
  reconcileEdgeUserQuota,
  resolveAuthoritativePaidTier,
  utf8ByteLength,
} from "../user-quota-do.ts";
import {
  EDGE_SKU_REGISTRY,
  EdgeBudgetAdmissionError,
  FISH_PROMO_EXPIRES_AT_ISO,
  admitEdgeFishSttCall,
  admitEdgeFishTtsCall,
  reconcileEdgeAdmission,
  resetDefaultEdgeBudgetGuard,
} from "../cost-budget-guard.ts";
import worker, { handleCachedTtsSynthesize, setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const INFRA_ROOT = path.resolve(__dirname, "../..");

class InMemoryQuotaStore {
  constructor() {
    this.trial = null;
    this.cachedTier = null;
    this.reservations = new Map();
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
        row.updatedAtMs = nowMs;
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
  insertReservation(row) {
    this.reservations.set(row.reservationId, {
      ...row,
      status: "reserved",
      settledMicroUsd: null,
      actualUnits: null,
      createdAtMs: row.nowMs,
      updatedAtMs: row.nowMs,
    });
  }
  reconcileReservation({ reservationId, succeeded, actualMicroUsd, actualUnits, nowMs }) {
    const row = this.reservations.get(reservationId);
    if (!row || row.status !== "reserved") return false;
    row.status = succeeded ? "settled" : "released";
    row.settledMicroUsd = succeeded ? Math.max(0, Math.round(actualMicroUsd ?? row.reservedMicroUsd)) : 0;
    row.actualUnits = actualUnits ?? null;
    row.updatedAtMs = nowMs;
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

    // Spread 4 days of $1.50/day Fish S3 Pro usage = $6.00 monthly cap
    for (let dayOffset = 0; dayOffset < 4; dayOffset += 1) {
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

    // Day 5 in same UTC month: even a tiny Gemini or MiMo call is blocked by unified $6.00 monthly cap (402 QUOTA_EXCEEDED)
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

    // Pro user uses $1.50/day on days 0..2 ($4.50) + $1.35 on day 3 ($5.85 monthly, $1.35 daily)
    for (let dayOffset = 0; dayOffset < 3; dayOffset += 1) {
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
    const day3 = BASE_NOW + 3 * 86_400_000;
    const partial = core.reserve({
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 90_000, // $1.35 -> monthly $5.85, daily $1.35
      paidTier: "pro",
      isAuthenticated: true,
      nowMs: day3,
    });
    assert.equal(partial.allowed, true);

    // Next $0.30 call exceeds BOTH daily ($1.65 > $1.50) AND monthly ($6.15 > $6.00).
    // Must report 402 QUOTA_EXCEEDED with next-month reset_at (never a misleading midnight retry).
    const blocked = core.reserve({
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: 20_000, // $0.30
      paidTier: "pro",
      isAuthenticated: true,
      nowMs: day3 + 1_000,
    });
    assert.equal(blocked.allowed, false);
    assert.equal(blocked.status, 402);
    assert.equal(blocked.code, "QUOTA_EXCEEDED");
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
