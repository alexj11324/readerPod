import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { describe, it } from "node:test";

import worker, {
  FEED_SUBSCRIPTION_REFRESH_PATH_RE,
  handleFeedSubscriptionManualRefresh,
  isProManualFeedRefreshEnabled,
  setClerkJwtVerifierForTests,
  setContainerFetchForTests,
} from "../index.ts";
import {
  isDirectDjangoProxyRoute,
  OWNER_SESSION_PATH,
  resetProductAdmissionCacheForTests,
} from "../product-access.ts";
import {
  DEFAULT_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS,
  EXISTING_TRIAL_STATUS_PATH,
  FEED_REFRESH_COOLDOWN_ACQUIRE_PATH,
  FEED_REFRESH_COOLDOWN_RELEASE_PATH,
  MAX_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS,
  MIN_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS,
  UserQuotaLedgerDO,
  buildFeedRefreshGateKey,
  invalidateShortPaidTierCache,
  resolveProManualFeedRefreshCooldownSeconds,
} from "../user-quota-do.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";

const PRO_USER_A = "fixture.spec011.pro-a";
const PRO_USER_B = "fixture.spec011.pro-b";
const PLUS_USER = "fixture.spec011.plus";
const TRIAL_USER = "fixture.spec011.trial";
const FREE_USER = "fixture.spec011.free";
const EXPIRED_TRIAL_USER = "fixture.spec011.expired-trial";
const HELD_USER = "fixture.spec011.held";
const UNKNOWN_TIER_USER = "fixture.spec011.unknown-tier";

const SUB_A_SHARED = "11111111-1111-4111-8111-111111111111";
const SUB_B_SHARED = "22222222-2222-4222-8222-222222222222";
const SUB_A_OTHER = "33333333-3333-4333-8333-333333333333";
const SUB_PLUS = "44444444-4444-4444-8444-444444444444";
const SUB_TRIAL = "55555555-5555-4555-8555-555555555555";
const SUB_MISSING = "99999999-9999-4999-8999-999999999999";

const FEED_SOURCE_SHARED = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const FEED_SOURCE_OTHER = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const FEED_URL_SHARED = "https://sspai.com/feed";
const FEED_URL_OTHER = "rsshub://sspai/matrix";

/**
 * Real node:sqlite-backed DurableObjectNamespace running the actual `UserQuotaLedgerDO` class
 * with transactional `ctx.storage.transactionSync(...)` support.
 */
function createSqliteQuotaNamespace(t, options = {}) {
  const instances = new Map();
  const requests = [];
  let txCount = 0;

  const getInstance = (name) => {
    if (!instances.has(name)) {
      const db = new DatabaseSync(":memory:");
      t.after(() => db.close());
      const ctx = {
        id: { toString: () => name },
        blockConcurrencyWhile: (cb) => cb(),
        waitUntil() {},
        storage: {
          sql: {
            exec(sql, ...args) {
              const trimmed = sql.trimStart();
              if (!args.length && !trimmed.toUpperCase().startsWith("SELECT")) {
                db.exec(sql);
                return { toArray: () => [] };
              }
              const stmt = db.prepare(sql);
              if (trimmed.toUpperCase().startsWith("SELECT")) {
                return { toArray: () => stmt.all(...args) };
              }
              const info = stmt.run(...args);
              return { rowsWritten: info.changes, toArray: () => [] };
            },
          },
          transactionSync(closure) {
            txCount += 1;
            db.exec("BEGIN IMMEDIATE");
            try {
              const value = closure();
              db.exec("COMMIT");
              return value;
            } catch (err) {
              db.exec("ROLLBACK");
              throw err;
            }
          },
        },
      };
      const doInstance = new UserQuotaLedgerDO(ctx, options.doEnv ?? { REVENUECAT_SECRET_API_KEY: "rc_fixture" });
      instances.set(name, { db, doInstance });
    }
    return instances.get(name);
  };

  const namespace = {
    idFromName(name) {
      return { toString: () => name };
    },
    get(id) {
      const name = id.toString();
      return {
        async fetch(input, init) {
          const req = input instanceof Request ? input : new Request(input, init);
          const url = new URL(req.url);
          const rawBody = req.method === "POST" ? await req.text() : undefined;
          let parsedBody;
          if (rawBody !== undefined) {
            try {
              parsedBody = JSON.parse(rawBody);
            } catch {
              parsedBody = undefined;
            }
          }
          requests.push({ name, pathname: url.pathname, body: parsedBody });
          const forwardReq =
            rawBody !== undefined
              ? new Request(req.url, { method: req.method, headers: req.headers, body: rawBody })
              : req;
          if (typeof options.intercept === "function") {
            const intercepted = await options.intercept(name, url.pathname, forwardReq);
            if (intercepted) return intercepted;
          }
          const { doInstance } = getInstance(name);
          return doInstance.fetch(forwardReq);
        },
      };
    },
  };

  return {
    namespace,
    instances,
    requests,
    getInstance,
    getTxCount: () => txCount,
  };
}

function setupPhase4Fixture(t, options = {}) {
  resetProductAdmissionCacheForTests();
  invalidateShortPaidTierCache();

  const knownUsers = new Set([
    PRO_USER_A,
    PRO_USER_B,
    PLUS_USER,
    TRIAL_USER,
    FREE_USER,
    EXPIRED_TRIAL_USER,
    HELD_USER,
    UNKNOWN_TIER_USER,
  ]);
  const tierByUser = new Map([
    [PRO_USER_A, "pro"],
    [PRO_USER_B, "pro"],
    [PLUS_USER, "plus"],
    [TRIAL_USER, "free"],
    [FREE_USER, "free"],
    [EXPIRED_TRIAL_USER, "free"],
    [HELD_USER, "pro"],
  ]);
  const subscriptionsByUser = new Map([
    [
      PRO_USER_A,
      [
        {
          id: SUB_A_SHARED,
          feed_source_id: FEED_SOURCE_SHARED,
          feed_url: FEED_URL_SHARED,
          title: "SSPAI",
          status: "active",
        },
        {
          id: SUB_A_OTHER,
          feed_source_id: FEED_SOURCE_OTHER,
          feed_url: FEED_URL_OTHER,
          title: "SSPAI Matrix",
          status: "active",
        },
      ],
    ],
    [
      PRO_USER_B,
      [
        {
          id: SUB_B_SHARED,
          feed_source_id: FEED_SOURCE_SHARED,
          feed_url: FEED_URL_SHARED,
          title: "SSPAI",
          status: "active",
        },
      ],
    ],
    [
      PLUS_USER,
      [
        {
          id: SUB_PLUS,
          feed_source_id: FEED_SOURCE_OTHER,
          feed_url: FEED_URL_OTHER,
          title: "SSPAI Matrix",
          status: "active",
        },
      ],
    ],
    [
      TRIAL_USER,
      [
        {
          id: SUB_TRIAL,
          feed_source_id: FEED_SOURCE_OTHER,
          feed_url: FEED_URL_OTHER,
          title: "SSPAI Matrix",
          status: "active",
        },
      ],
    ],
    [FREE_USER, []],
    [EXPIRED_TRIAL_USER, []],
  ]);

  const djangoCalls = [];
  const queueMessages = [];
  const rcCalls = [];
  const doHarness = createSqliteQuotaNamespace(t, options.doOptions);

  const futureExpiryIso = "2027-06-01T00:00:00.000Z";
  t.mock.method(globalThis, "fetch", async (input) => {
    const url = new URL(typeof input === "string" ? input : input.url);
    assert.equal(url.hostname, "api.revenuecat.com", "Unexpected external egress in fixture");
    const userId = decodeURIComponent(url.pathname.slice("/v1/subscribers/".length));
    rcCalls.push(userId);
    if (userId === UNKNOWN_TIER_USER) {
      return new Response("Upstream outage", { status: 503 });
    }
    const tier = tierByUser.get(userId);
    if (!tier || tier === "free") {
      return Response.json({ subscriber: { entitlements: {}, subscriptions: {} } });
    }
    return Response.json({
      subscriber: {
        entitlements: {
          [tier]: { product_identifier: `prod.${tier}`, expires_date: futureExpiryIso },
        },
        subscriptions: {
          [`prod.${tier}`]: { is_sandbox: false, refunded_at: null },
        },
      },
    });
  });

  setClerkJwtVerifierForTests(async (token) =>
    knownUsers.has(token) ? { ok: true, sub: token } : { ok: false, reason: "invalid_token" }
  );

  setContainerFetchForTests(async (request) => {
    const url = new URL(request.url);
    const auth = request.headers.get("Authorization") || "";
    const userId = auth.startsWith("Bearer ") ? auth.slice("Bearer ".length) : "";
    djangoCalls.push({ method: request.method, pathname: url.pathname, userId });

    if (url.pathname === OWNER_SESSION_PATH) {
      if (userId === HELD_USER) {
        return new Response(null, { status: 401 });
      }
      return existingOwnerReceipt(request, auth);
    }

    if (url.pathname === "/v1/feeds/subscriptions" && request.method === "GET") {
      return Response.json({
        subscriptions: subscriptionsByUser.get(userId) ?? [],
      });
    }

    return Response.json({ code: "unexpected" }, { status: 404 });
  });

  t.after(() => {
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
    resetProductAdmissionCacheForTests();
    invalidateShortPaidTierCache();
  });

  const rssQueue = {
    async send(message, opts) {
      queueMessages.push({ message, opts });
    },
  };

  const baseEnv = {
    PRO_MANUAL_FEED_REFRESH_ENABLED: "true",
    REVENUECAT_SECRET_API_KEY: "rc_fixture_secret",
    WORKER_SHARED_SECRET: "spec011-worker-secret",
    USER_QUOTA_LEDGER: doHarness.namespace,
    RSS_QUEUE: rssQueue,
    ...(options.envOverrides ?? {}),
  };

  const sendRefresh = (subscriptionId, token, envOverride) =>
    worker.fetch(
      new Request(`https://api.getreaderpod.app/v1/feeds/subscriptions/${subscriptionId}/refresh`, {
        method: "POST",
        headers: token ? { Authorization: `Bearer ${token}` } : {},
      }),
      envOverride ?? baseEnv,
      { waitUntil() {} }
    );

  return {
    baseEnv,
    doHarness,
    djangoCalls,
    queueMessages,
    rcCalls,
    sendRefresh,
  };
}

describe("Spec 011 Phase 4 (T021) — Pro Single-Source Manual Refresh With 15-Minute Cooldown", () => {
  it("registers POST /v1/feeds/subscriptions/{id}/refresh as non-direct proxy and parses/clamps env config safely", () => {
    assert.equal(
      isDirectDjangoProxyRoute("POST", `/v1/feeds/subscriptions/${SUB_A_SHARED}/refresh`),
      false
    );
    assert.equal(
      isDirectDjangoProxyRoute("POST", `/v1/feeds/subscriptions/${SUB_A_SHARED}/refresh/`),
      false
    );
    assert.equal(isDirectDjangoProxyRoute("GET", "/v1/feeds/subscriptions"), true);
    assert.ok(FEED_SUBSCRIPTION_REFRESH_PATH_RE.test(`/v1/feeds/subscriptions/${SUB_A_SHARED}/refresh`));
    assert.equal(buildFeedRefreshGateKey(FEED_SOURCE_SHARED), `feed-refresh-gate:${FEED_SOURCE_SHARED}`);

    // Safe default flag is false
    assert.equal(isProManualFeedRefreshEnabled({}), false);
    assert.equal(isProManualFeedRefreshEnabled({ PRO_MANUAL_FEED_REFRESH_ENABLED: "false" }), false);
    assert.equal(isProManualFeedRefreshEnabled({ PRO_MANUAL_FEED_REFRESH_ENABLED: "0" }), false);
    assert.equal(isProManualFeedRefreshEnabled({ PRO_MANUAL_FEED_REFRESH_ENABLED: "true" }), true);
    assert.equal(isProManualFeedRefreshEnabled({ PRO_MANUAL_FEED_REFRESH_ENABLED: "1" }), true);

    // Cooldown seconds defaults to 900 and clamps safely to [60, 86400]
    assert.equal(
      resolveProManualFeedRefreshCooldownSeconds({}),
      DEFAULT_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS
    );
    assert.equal(
      resolveProManualFeedRefreshCooldownSeconds({ PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS: "invalid" }),
      DEFAULT_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS
    );
    assert.equal(
      resolveProManualFeedRefreshCooldownSeconds({ PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS: "10" }),
      MIN_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS
    );
    assert.equal(
      resolveProManualFeedRefreshCooldownSeconds({ PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS: "999999" }),
      MAX_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS
    );
    assert.equal(
      resolveProManualFeedRefreshCooldownSeconds({ PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS: "900" }),
      900
    );
  });

  it("fails closed with 401 for unauth (/v1 and //v1) and held accounts even when flag is disabled, and returns 404 FEATURE_DISABLED for admitted owners with 0 DO/subscriptions/queue calls", async (t) => {
    const { baseEnv, doHarness, djangoCalls, queueMessages, rcCalls, sendRefresh } =
      setupPhase4Fixture(t);

    const envDefault = { ...baseEnv };
    delete envDefault.PRO_MANUAL_FEED_REFRESH_ENABLED;
    const envFalse = { ...baseEnv, PRO_MANUAL_FEED_REFRESH_ENABLED: "false" };

    // 1. Unauthenticated /v1/... with flag disabled -> 401 fail-closed (0 Django/DO/RC/queue calls)
    const unauthDefault = await sendRefresh(SUB_A_SHARED, null, envDefault);
    assert.equal(unauthDefault.status, 401);
    assert.equal(unauthDefault.headers.get("Cache-Control"), "private, no-store");
    assert.equal(unauthDefault.headers.get("Vary"), "Authorization");

    // 2. Unauthenticated //v1/... (double leading slash) with flag disabled -> 401 fail-closed (never Ploy, never 404)
    const doubleSlashUnauth = await worker.fetch(
      new Request(`https://api.getreaderpod.app//v1/feeds/subscriptions/${SUB_A_SHARED}/refresh`, {
        method: "POST",
      }),
      envDefault,
      { waitUntil() {} }
    );
    assert.equal(doubleSlashUnauth.status, 401);
    assert.equal(doubleSlashUnauth.headers.get("Cache-Control"), "private, no-store");
    assert.equal(doubleSlashUnauth.headers.get("Vary"), "Authorization");
    assert.equal(djangoCalls.length, 0);

    // 3. Held account with flag disabled -> 401 via checkExistingProductOwner (0 subscriptions/DO/RC/queue calls)
    const heldDisabled = await sendRefresh(SUB_A_SHARED, HELD_USER, envFalse);
    assert.equal(heldDisabled.status, 401);
    assert.deepEqual(
      djangoCalls.map((c) => c.pathname),
      [OWNER_SESSION_PATH]
    );

    // 4. Admitted active owner with default omitted flag -> 404 FEATURE_DISABLED
    const respDefault = await sendRefresh(SUB_A_SHARED, PRO_USER_A, envDefault);
    assert.equal(respDefault.status, 404);
    assert.equal(respDefault.headers.get("Cache-Control"), "private, no-store");
    assert.equal(respDefault.headers.get("Vary"), "Authorization");
    assert.deepEqual(await respDefault.json(), {
      code: "FEATURE_DISABLED",
      message: "Manual source refresh is currently disabled.",
    });

    // 5. Admitted active owner with explicit "false" -> 404 FEATURE_DISABLED
    const respFalse = await sendRefresh(SUB_A_SHARED, PRO_USER_A, envFalse);
    assert.equal(respFalse.status, 404);
    assert.deepEqual(await respFalse.json(), {
      code: "FEATURE_DISABLED",
      message: "Manual source refresh is currently disabled.",
    });

    // 6. Admitted active owner with double leading slash (POST //v1/...) when disabled -> 404 FEATURE_DISABLED (never forwarded to Django!)
    const doubleSlashAuthedDisabled = await worker.fetch(
      new Request(`https://api.getreaderpod.app//v1/feeds/subscriptions/${SUB_A_SHARED}/refresh`, {
        method: "POST",
        headers: { Authorization: `Bearer ${PRO_USER_A}` },
      }),
      envFalse,
      { waitUntil() {} }
    );
    assert.equal(doubleSlashAuthedDisabled.status, 404);
    assert.equal(doubleSlashAuthedDisabled.headers.get("Cache-Control"), "private, no-store");
    assert.equal(doubleSlashAuthedDisabled.headers.get("Vary"), "Authorization");
    assert.deepEqual(await doubleSlashAuthedDisabled.json(), {
      code: "FEATURE_DISABLED",
      message: "Manual source refresh is currently disabled.",
    });

    assert.equal(doHarness.requests.length, 0, "Disabled flag must make 0 DO calls");
    assert.equal(
      djangoCalls.some((c) => c.pathname !== OWNER_SESSION_PATH),
      false,
      "Disabled flag must never query Django subscriptions or feature routes"
    );
    assert.equal(queueMessages.length, 0, "Disabled flag must enqueue 0 RSS_QUEUE messages");
    assert.equal(rcCalls.length, 0, "Disabled flag must make 0 RevenueCat calls");
  });

  it("blocks double-leading-slash internal blocklist probes at Edge (404, 0 Django calls) and routes enabled //v1/... refresh to 202", async (t) => {
    const { baseEnv, djangoCalls, queueMessages } = setupPhase4Fixture(t);

    // 1. Unauthenticated //v1/... probes against Edge-blocklisted internal routes MUST return 404 with 0 Django calls
    const blockedProbes = [
      ["GET", "//v1/internal/accounts/product-session"],
      ["GET", "//v1/internal/release-ready"],
      ["POST", "//v1/extended/internal/newsletters/inbound"],
      ["GET", "//v1/library/imports/existing-readable"],
    ];
    for (const [method, path] of blockedProbes) {
      const resp = await worker.fetch(
        new Request(`https://api.getreaderpod.app${path}`, { method }),
        baseEnv,
        { waitUntil() {} }
      );
      assert.equal(resp.status, 404, `${method} ${path} must be blocked at Edge with 404`);
      assert.deepEqual(await resp.json(), { code: "not_found" });
    }
    assert.equal(djangoCalls.length, 0, "Double-slash internal probes must make 0 Django calls");
    assert.equal(queueMessages.length, 0);

    // 2. Authenticated POST //v1/feeds/subscriptions/{id}/refresh when enabled -> handled by Edge refresh -> 202 Accepted
    const enabledDoubleSlash = await worker.fetch(
      new Request(`https://api.getreaderpod.app//v1/feeds/subscriptions/${SUB_A_SHARED}/refresh`, {
        method: "POST",
        headers: { Authorization: `Bearer ${PRO_USER_A}` },
      }),
      baseEnv,
      { waitUntil() {} }
    );
    assert.equal(enabledDoubleSlash.status, 202);
    const body = await enabledDoubleSlash.json();
    assert.equal(body.status, "queued");
    assert.equal(body.subscription_id, SUB_A_SHARED);
    assert.equal(body.feed_source_id, FEED_SOURCE_SHARED);
    assert.equal(queueMessages.length, 1);
    assert.equal(
      djangoCalls.some((c) => c.pathname.endsWith("/refresh")),
      false,
      "Authenticated //v1/.../refresh must never fall through to Django proxy"
    );
  });

  it("fails closed with 401 on unauthenticated, invalid-token, and held accounts", async (t) => {
    const { doHarness, djangoCalls, queueMessages, sendRefresh } = setupPhase4Fixture(t);

    // 1. No Authorization header -> 401 with 0 DO/Django/queue calls
    const unauth = await sendRefresh(SUB_A_SHARED, null);
    assert.equal(unauth.status, 401);
    assert.equal(unauth.headers.get("Cache-Control"), "private, no-store");
    assert.equal(unauth.headers.get("Vary"), "Authorization");
    assert.equal(djangoCalls.length, 0);
    assert.equal(doHarness.requests.length, 0);
    assert.equal(queueMessages.length, 0);

    // 2. Expired / invalid token -> 401 with 0 DO/Django/queue calls
    const invalid = await sendRefresh(SUB_A_SHARED, "fixture.invalid.jwt");
    assert.equal(invalid.status, 401);
    assert.equal(djangoCalls.length, 0);
    assert.equal(doHarness.requests.length, 0);
    assert.equal(queueMessages.length, 0);

    // 3. Held account -> checkExistingProductOwner denies with 401 before entitlement/DO/subscriptions/queue
    const held = await sendRefresh(SUB_A_SHARED, HELD_USER);
    assert.equal(held.status, 401);
    assert.deepEqual(
      djangoCalls.map((c) => c.pathname),
      [OWNER_SESSION_PATH],
      "Held account must stop at existing-owner check and never query subscriptions"
    );
    assert.equal(doHarness.requests.length, 0);
    assert.equal(queueMessages.length, 0);
  });

  it("blocks Free users (including never-trialed and expired-trial) with 402 TIER_REQUIRED without starting a trial, and allows Plus & active Trial", async (t) => {
    const baseNowMs = Date.UTC(2026, 11, 22, 12, 0, 0);
    t.mock.timers.enable({ apis: ["Date"], now: baseNowMs });

    const { doHarness, djangoCalls, queueMessages, sendRefresh } = setupPhase4Fixture(t);

    // 1. Free user with no trial record -> 402 TIER_REQUIRED, MUST NOT silently start a trial
    const freeResp = await sendRefresh(SUB_A_SHARED, FREE_USER);
    assert.equal(freeResp.status, 402);
    const freeBody = await freeResp.json();
    assert.equal(freeBody.code, "TIER_REQUIRED");
    assert.equal(freeBody.current_tier, "free");
    assert.equal(queueMessages.length, 0);
    assert.equal(
      djangoCalls.some((c) => c.pathname === "/v1/feeds/subscriptions"),
      false,
      "Free user must be rejected before querying Django subscriptions"
    );
    const freeDb = doHarness.getInstance(`user:${FREE_USER}`).db;
    assert.equal(
      freeDb.prepare("SELECT COUNT(*) AS cnt FROM trial_state").get().cnt,
      0,
      "Checking eligibility for a Free user must never silently start a trial"
    );

    // 2. Expired-trial Free user -> 402 TIER_REQUIRED
    const expiredDb = doHarness.getInstance(`user:${EXPIRED_TRIAL_USER}`).db;
    expiredDb
      .prepare("INSERT INTO trial_state (id, started_at_ms, expires_at_ms, trial_days) VALUES (1, ?, ?, 7)")
      .run(baseNowMs - 10 * 86_400_000, baseNowMs - 3 * 86_400_000);
    const expiredResp = await sendRefresh(SUB_A_SHARED, EXPIRED_TRIAL_USER);
    assert.equal(expiredResp.status, 402);
    assert.equal((await expiredResp.json()).code, "TIER_REQUIRED");
    assert.equal(queueMessages.length, 0);

    // 3. Membership verification failure (RC 503, no active trial) -> 503 fail-closed
    const unknownResp = await sendRefresh(SUB_A_SHARED, UNKNOWN_TIER_USER);
    assert.equal(unknownResp.status, 503);
    assert.equal(queueMessages.length, 0);

    // 4. Active Trial user -> 202 Accepted
    const trialDb = doHarness.getInstance(`user:${TRIAL_USER}`).db;
    trialDb
      .prepare("INSERT INTO trial_state (id, started_at_ms, expires_at_ms, trial_days) VALUES (1, ?, ?, 7)")
      .run(baseNowMs - 86_400_000, baseNowMs + 6 * 86_400_000);
    const trialResp = await sendRefresh(SUB_TRIAL, TRIAL_USER);
    assert.equal(trialResp.status, 202);
    assert.equal((await trialResp.json()).status, "queued");
    assert.equal(queueMessages.length, 1);

    // 5. Active Plus user -> eligible (same feed_source_id hits cooldown -> 429; after 15m -> 202)
    t.mock.timers.tick(900_000);
    const plusResp = await sendRefresh(SUB_PLUS, PLUS_USER);
    assert.equal(plusResp.status, 202);
    assert.equal((await plusResp.json()).status, "queued");
    assert.equal(queueMessages.length, 2);
  });

  it("returns 404 when subscription_id is missing or owned by another user, with 0 DO cooldown writes and 0 queue sends", async (t) => {
    const { doHarness, queueMessages, sendRefresh } = setupPhase4Fixture(t);

    // Non-existent subscription_id
    const missingResp = await sendRefresh(SUB_MISSING, PRO_USER_A);
    assert.equal(missingResp.status, 404);
    assert.equal((await missingResp.json()).code, "NOT_FOUND");

    // Subscription owned by PRO_USER_B, requested by PRO_USER_A (cross-tenant isolation)
    const crossTenantResp = await sendRefresh(SUB_B_SHARED, PRO_USER_A);
    assert.equal(crossTenantResp.status, 404);
    assert.equal((await crossTenantResp.json()).code, "NOT_FOUND");

    assert.equal(
      doHarness.requests.some((r) => r.pathname === FEED_REFRESH_COOLDOWN_ACQUIRE_PATH),
      false,
      "Non-owned/missing subscription must never touch the cooldown DO"
    );
    assert.equal(queueMessages.length, 0);
  });

  it("enforces shared per-source 15m cooldown across same and different Pro users, isolates distinct sources, and allows refresh once 15m expires", async (t) => {
    const t0 = Date.UTC(2026, 11, 22, 14, 0, 0);
    t.mock.timers.enable({ apis: ["Date"], now: t0 });

    const { doHarness, queueMessages, sendRefresh } = setupPhase4Fixture(t);

    // 1. Pro user A first refresh -> 202 Accepted + 1 poll_feed message + next_allowed_at = t0 + 15m
    const firstResp = await sendRefresh(SUB_A_SHARED, PRO_USER_A);
    assert.equal(firstResp.status, 202);
    assert.equal(firstResp.headers.get("Cache-Control"), "private, no-store");
    assert.equal(firstResp.headers.get("Vary"), "Authorization");
    const firstBody = await firstResp.json();
    const expectedNextAtT0 = new Date(t0 + 900_000).toISOString();
    assert.deepEqual(firstBody, {
      status: "queued",
      subscription_id: SUB_A_SHARED,
      feed_source_id: FEED_SOURCE_SHARED,
      next_allowed_at: expectedNextAtT0,
    });
    assert.equal(queueMessages.length, 1);
    assert.equal(queueMessages[0].message.kind, "poll_feed");
    assert.equal(queueMessages[0].message.feedId, FEED_SOURCE_SHARED);
    assert.equal(queueMessages[0].message.feedUrl, FEED_URL_SHARED);
    assert.equal(queueMessages[0].message.triggeredAt, new Date(t0).toISOString());
    assert.ok(queueMessages[0].message.idempotencyKey.startsWith(`manual-refresh-${FEED_SOURCE_SHARED}-`));
    assert.equal(queueMessages[0].opts?.contentType, "json");

    // Verify feed-scoped DO key, single-DO clock ownership (production omits now_ms), & SQLite row + transactionSync usage
    const acquireReq = doHarness.requests.find((r) => r.pathname === FEED_REFRESH_COOLDOWN_ACQUIRE_PATH);
    assert.ok(acquireReq, "Expected cooldown acquire request");
    assert.equal(
      Object.prototype.hasOwnProperty.call(acquireReq.body, "now_ms"),
      false,
      "Production worker requests must omit now_ms so the single global DO owns wall-clock Date.now()"
    );
    const gateKey = `feed-refresh-gate:${FEED_SOURCE_SHARED}`;
    assert.ok(doHarness.instances.has(gateKey), "Cooldown must use global feed-refresh-gate:<feed_source_id> DO");
    assert.ok(doHarness.getTxCount() >= 1, "Cooldown acquire must run inside SQLite transactionSync");
    const gateDb = doHarness.getInstance(gateKey).db;
    const rowAfterFirst = gateDb
      .prepare("SELECT feed_source_id, last_triggered_at_ms, triggered_by_user_id FROM source_refresh_cooldown WHERE feed_source_id = ?")
      .get(FEED_SOURCE_SHARED);
    assert.deepEqual(
      { ...rowAfterFirst },
      {
        feed_source_id: FEED_SOURCE_SHARED,
        last_triggered_at_ms: t0,
        triggered_by_user_id: PRO_USER_A,
      }
    );

    // 2. Same Pro user A tries again 2 minutes later -> 429 RATE_LIMITED + Retry-After: 780 + 0 new queue messages
    t.mock.timers.tick(120_000);
    const sameUserRetry = await sendRefresh(SUB_A_SHARED, PRO_USER_A);
    assert.equal(sameUserRetry.status, 429);
    assert.equal(sameUserRetry.headers.get("Retry-After"), "780");
    assert.equal(sameUserRetry.headers.get("Cache-Control"), "private, no-store");
    const sameUserBody = await sameUserRetry.json();
    assert.equal(sameUserBody.code, "RATE_LIMITED");
    assert.equal(sameUserBody.retry_after_seconds, 780);
    assert.equal(sameUserBody.next_allowed_at, expectedNextAtT0);
    assert.equal(queueMessages.length, 1);

    // 3. DIFFERENT Pro user B subscribed to SAME feed_source_id tries 3 minutes after t0 -> 429 RATE_LIMITED + Retry-After: 720
    t.mock.timers.tick(60_000);
    const otherUserRetry = await sendRefresh(SUB_B_SHARED, PRO_USER_B);
    assert.equal(otherUserRetry.status, 429);
    assert.equal(otherUserRetry.headers.get("Retry-After"), "720");
    const otherUserBody = await otherUserRetry.json();
    assert.equal(otherUserBody.code, "RATE_LIMITED");
    assert.equal(otherUserBody.retry_after_seconds, 720);
    assert.equal(otherUserBody.next_allowed_at, expectedNextAtT0);
    assert.equal(queueMessages.length, 1);

    // Verify NO write happened on either 429 (still records PRO_USER_A at t0)
    const rowAfter429 = gateDb
      .prepare("SELECT feed_source_id, last_triggered_at_ms, triggered_by_user_id FROM source_refresh_cooldown WHERE feed_source_id = ?")
      .get(FEED_SOURCE_SHARED);
    assert.deepEqual(
      { ...rowAfter429 },
      {
        feed_source_id: FEED_SOURCE_SHARED,
        last_triggered_at_ms: t0,
        triggered_by_user_id: PRO_USER_A,
      }
    );

    // 4. Pro user A refreshes a DIFFERENT feed_source_id within the same 15m -> 202 Accepted (per-source isolation)
    const otherSourceResp = await sendRefresh(SUB_A_OTHER, PRO_USER_A);
    assert.equal(otherSourceResp.status, 202);
    assert.equal((await otherSourceResp.json()).feed_source_id, FEED_SOURCE_OTHER);
    assert.equal(queueMessages.length, 2);
    assert.equal(queueMessages[1].message.feedId, FEED_SOURCE_OTHER);
    assert.equal(queueMessages[1].message.feedUrl, FEED_URL_OTHER);

    // 5. After full 15 minutes (t0 + 900s) elapse, Pro user B refreshes shared source -> 202 Accepted
    t.mock.timers.tick(720_000);
    const tAfterCooldown = t0 + 900_000;
    const afterCooldownResp = await sendRefresh(SUB_B_SHARED, PRO_USER_B);
    assert.equal(afterCooldownResp.status, 202);
    const afterBody = await afterCooldownResp.json();
    assert.deepEqual(afterBody, {
      status: "queued",
      subscription_id: SUB_B_SHARED,
      feed_source_id: FEED_SOURCE_SHARED,
      next_allowed_at: new Date(tAfterCooldown + 900_000).toISOString(),
    });
    assert.equal(queueMessages.length, 3);
    assert.equal(queueMessages[2].message.feedId, FEED_SOURCE_SHARED);
    assert.notEqual(
      queueMessages[2].message.idempotencyKey,
      queueMessages[0].message.idempotencyKey,
      "Post-cooldown manual refresh must carry a new idempotencyKey"
    );

    // SQLite row updated atomically to PRO_USER_B at tAfterCooldown
    const rowAfterSecond = gateDb
      .prepare("SELECT feed_source_id, last_triggered_at_ms, triggered_by_user_id FROM source_refresh_cooldown WHERE feed_source_id = ?")
      .get(FEED_SOURCE_SHARED);
    assert.deepEqual(
      { ...rowAfterSecond },
      {
        feed_source_id: FEED_SOURCE_SHARED,
        last_triggered_at_ms: tAfterCooldown,
        triggered_by_user_id: PRO_USER_B,
      }
    );
  });

  it("fails closed with 503 and 0 queue messages on DO outage, DO 5xx, missing DO binding, or unavailable RSS_QUEUE", async (t) => {
    // 1. Missing USER_QUOTA_LEDGER binding -> 503 + 0 queue messages
    {
      const { baseEnv, queueMessages, sendRefresh } = setupPhase4Fixture(t);
      const envNoDo = { ...baseEnv, USER_QUOTA_LEDGER: undefined };
      const resp = await sendRefresh(SUB_A_SHARED, PRO_USER_A, envNoDo);
      assert.equal(resp.status, 503);
      assert.equal(queueMessages.length, 0);
    }

    // 2. Feed-refresh cooldown DO throws -> 503 + 0 queue messages
    {
      const { queueMessages, sendRefresh } = setupPhase4Fixture(t, {
        doOptions: {
          intercept(_name, pathname) {
            if (pathname === FEED_REFRESH_COOLDOWN_ACQUIRE_PATH) {
              throw new Error("Simulated Durable Object network partition");
            }
          },
        },
      });
      const resp = await sendRefresh(SUB_A_SHARED, PRO_USER_A);
      assert.equal(resp.status, 503);
      assert.equal((await resp.json()).code, "SERVICE_UNAVAILABLE");
      assert.equal(queueMessages.length, 0);
    }

    // 3. Feed-refresh cooldown DO returns HTTP 500 -> 503 + 0 queue messages
    {
      const { queueMessages, sendRefresh } = setupPhase4Fixture(t, {
        doOptions: {
          intercept(_name, pathname) {
            if (pathname === FEED_REFRESH_COOLDOWN_ACQUIRE_PATH) {
              return Response.json({ error: "quota_do_error" }, { status: 500 });
            }
          },
        },
      });
      const resp = await sendRefresh(SUB_A_SHARED, PRO_USER_A);
      assert.equal(resp.status, 503);
      assert.equal((await resp.json()).code, "SERVICE_UNAVAILABLE");
      assert.equal(queueMessages.length, 0);
    }

    // 4. Missing RSS_QUEUE binding -> 503 fail-closed BEFORE writing cooldown
    {
      const { baseEnv, doHarness, sendRefresh } = setupPhase4Fixture(t);
      const envNoQueue = { ...baseEnv, RSS_QUEUE: undefined };
      const resp = await sendRefresh(SUB_A_SHARED, PRO_USER_A, envNoQueue);
      assert.equal(resp.status, 503);
      assert.equal(
        doHarness.requests.some((r) => r.pathname === FEED_REFRESH_COOLDOWN_ACQUIRE_PATH),
        false,
        "Missing RSS_QUEUE must fail closed before mutating the cooldown gate"
      );
    }

    // 5. Transient RSS_QUEUE.send failure -> 503 + atomic compare-and-delete rollback so immediate retry succeeds with 202!
    {
      const t0 = Date.UTC(2026, 11, 22, 16, 0, 0);
      t.mock.timers.enable({ apis: ["Date"], now: t0 });
      let failOnce = true;
      let releaseBodyCancelled = false;
      const sent = [];
      const { baseEnv, doHarness, sendRefresh } = setupPhase4Fixture(t, {
        doOptions: {
          async intercept(name, pathname, req) {
            if (pathname === FEED_REFRESH_COOLDOWN_RELEASE_PATH) {
              const innerResp = await doHarness.getInstance(name).doInstance.fetch(req);
              const payloadText = await innerResp.text();
              const trackedBody = new ReadableStream({
                start(controller) {
                  controller.enqueue(new TextEncoder().encode(payloadText));
                  controller.close();
                },
                cancel() {
                  releaseBodyCancelled = true;
                },
              });
              return new Response(trackedBody, { status: innerResp.status, headers: innerResp.headers });
            }
          },
        },
      });
      const envFlakyQueue = {
        ...baseEnv,
        RSS_QUEUE: {
          async send(msg) {
            if (failOnce) {
              failOnce = false;
              throw new Error("Transient queue outage");
            }
            sent.push(msg);
          },
        },
      };

      const failedResp = await sendRefresh(SUB_A_SHARED, PRO_USER_A, envFlakyQueue);
      assert.equal(failedResp.status, 503);
      assert.equal((await failedResp.json()).code, "SERVICE_UNAVAILABLE");
      assert.equal(sent.length, 0);
      assert.equal(releaseBodyCancelled, true, "Release response stream must be cancelled to prevent workerd leaks");
      const gateDb = doHarness.getInstance(`feed-refresh-gate:${FEED_SOURCE_SHARED}`).db;
      assert.equal(
        gateDb
          .prepare("SELECT COUNT(*) AS cnt FROM source_refresh_cooldown WHERE feed_source_id = ?")
          .get(FEED_SOURCE_SHARED).cnt,
        0,
        "Cooldown row must be atomically rolled back after transient RSS_QUEUE.send failure"
      );

      // Immediate retry (same timestamp, 0ms elapsed) succeeds with 202!
      const retryResp = await sendRefresh(SUB_A_SHARED, PRO_USER_A, envFlakyQueue);
      assert.equal(retryResp.status, 202);
      assert.equal((await retryResp.json()).status, "queued");
      assert.equal(sent.length, 1);
    }
  });

  it("cancels unconsumed response streams on all error branches (statusResp, subsResp 401/500, cooldownResp 500)", async (t) => {
    const makeTrackedErrorResponse = (status, bodyText) => {
      let cancelled = false;
      const stream = new ReadableStream({
        start(controller) {
          controller.enqueue(new TextEncoder().encode(bodyText));
          controller.close();
        },
        cancel() {
          cancelled = true;
        },
      });
      return {
        response: new Response(stream, { status, headers: { "Content-Type": "application/json" } }),
        wasCancelled: () => cancelled,
      };
    };

    // 1. statusResp non-OK (500) -> cancelled
    {
      const tracked = makeTrackedErrorResponse(500, '{"error":"status_boom"}');
      const { sendRefresh } = setupPhase4Fixture(t, {
        doOptions: {
          intercept(_name, pathname) {
            if (pathname === EXISTING_TRIAL_STATUS_PATH) return tracked.response;
          },
        },
      });
      const resp = await sendRefresh(SUB_A_SHARED, FREE_USER);
      assert.equal(resp.status, 503);
      assert.equal(tracked.wasCancelled(), true, "statusResp body must be cancelled on non-OK");
    }

    // 2. subsResp 401 -> cancelled
    {
      const tracked = makeTrackedErrorResponse(401, '{"code":"unauthorized"}');
      const { baseEnv } = setupPhase4Fixture(t);
      const resp = await handleFeedSubscriptionManualRefresh(
        new Request(`https://api.getreaderpod.app/v1/feeds/subscriptions/${SUB_A_SHARED}/refresh`, {
          method: "POST",
        }),
        SUB_A_SHARED,
        baseEnv,
        {
          userId: PRO_USER_A,
          forwardToDjango: async () => tracked.response,
        }
      );
      assert.equal(resp.status, 401);
      assert.equal(tracked.wasCancelled(), true, "subsResp body must be cancelled on 401/403");
    }

    // 3. subsResp 500 -> cancelled
    {
      const tracked = makeTrackedErrorResponse(500, '{"code":"server_error"}');
      const { baseEnv } = setupPhase4Fixture(t);
      const resp = await handleFeedSubscriptionManualRefresh(
        new Request(`https://api.getreaderpod.app/v1/feeds/subscriptions/${SUB_A_SHARED}/refresh`, {
          method: "POST",
        }),
        SUB_A_SHARED,
        baseEnv,
        {
          userId: PRO_USER_A,
          forwardToDjango: async () => tracked.response,
        }
      );
      assert.equal(resp.status, 503);
      assert.equal(tracked.wasCancelled(), true, "subsResp body must be cancelled on 5xx");
    }

    // 4. cooldownResp 500 -> cancelled
    {
      const tracked = makeTrackedErrorResponse(500, '{"error":"do_500"}');
      const { sendRefresh } = setupPhase4Fixture(t, {
        doOptions: {
          intercept(_name, pathname) {
            if (pathname === FEED_REFRESH_COOLDOWN_ACQUIRE_PATH) return tracked.response;
          },
        },
      });
      const resp = await sendRefresh(SUB_A_SHARED, PRO_USER_A);
      assert.equal(resp.status, 503);
      assert.equal(tracked.wasCancelled(), true, "cooldownResp body must be cancelled on non-200/429");
    }
  });

  it("caps backward clock skew in UserQuotaLedgerDO (never wedging a source) and enforces compare-and-delete release + auth-before-flag ordering", async (t) => {
    const doHarness = createSqliteQuotaNamespace(t);
    const gateKey = buildFeedRefreshGateKey(FEED_SOURCE_SHARED);
    const stub = doHarness.namespace.get(doHarness.namespace.idFromName(gateKey));

    // 1. Invalid empty fields -> 400
    const badReq = await stub.fetch(`https://quota-do.internal${FEED_REFRESH_COOLDOWN_ACQUIRE_PATH}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ feed_source_id: "", user_id: PRO_USER_A }),
    });
    assert.equal(badReq.status, 400);

    // 2. Backward clock skew: persisted row is 1 hour in the future relative to now_ms.
    // Must cap retry_after_seconds <= 900, next_allowed_at <= now_ms + 900_000, and unlock after 900s!
    const t0 = Date.UTC(2026, 11, 22, 18, 0, 0);
    const futureRowMs = t0 + 3_600_000;
    const firstFuture = await stub.fetch(`https://quota-do.internal${FEED_REFRESH_COOLDOWN_ACQUIRE_PATH}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        feed_source_id: FEED_SOURCE_SHARED,
        user_id: PRO_USER_A,
        cooldown_seconds: 900,
        now_ms: futureRowMs,
      }),
    });
    assert.equal(firstFuture.status, 200);

    const skewedResp = await stub.fetch(`https://quota-do.internal${FEED_REFRESH_COOLDOWN_ACQUIRE_PATH}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        feed_source_id: FEED_SOURCE_SHARED,
        user_id: PRO_USER_B,
        cooldown_seconds: 900,
        now_ms: t0,
      }),
    });
    assert.equal(skewedResp.status, 429);
    assert.equal(skewedResp.headers.get("Retry-After"), "900");
    const skewedBody = await skewedResp.json();
    assert.equal(skewedBody.allowed, false);
    assert.equal(skewedBody.retry_after_seconds, 900);
    assert.equal(skewedBody.next_allowed_at, new Date(t0 + 900_000).toISOString());

    // 15 minutes after t0, source unlocks cleanly (never wedged for 1 hour!)
    const recoveredResp = await stub.fetch(`https://quota-do.internal${FEED_REFRESH_COOLDOWN_ACQUIRE_PATH}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        feed_source_id: FEED_SOURCE_SHARED,
        user_id: PRO_USER_B,
        cooldown_seconds: 900,
        now_ms: t0 + 900_000,
      }),
    });
    assert.equal(recoveredResp.status, 200);
    const recoveredBody = await recoveredResp.json();
    assert.equal(recoveredBody.allowed, true);
    assert.equal(recoveredBody.triggered_at_ms, t0 + 900_000);

    // 3. Compare-and-delete release refuses mismatched user_id OR mismatched last_triggered_at_ms, and deletes exact match
    const wrongUserRelease = await stub.fetch(`https://quota-do.internal${FEED_REFRESH_COOLDOWN_RELEASE_PATH}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        feed_source_id: FEED_SOURCE_SHARED,
        user_id: PRO_USER_A,
        last_triggered_at_ms: t0 + 900_000,
      }),
    });
    assert.equal(wrongUserRelease.status, 200);
    assert.deepEqual(await wrongUserRelease.json(), { released: false });

    const wrongTimestampRelease = await stub.fetch(`https://quota-do.internal${FEED_REFRESH_COOLDOWN_RELEASE_PATH}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        feed_source_id: FEED_SOURCE_SHARED,
        user_id: PRO_USER_B,
        last_triggered_at_ms: t0 + 899_000,
      }),
    });
    assert.equal(wrongTimestampRelease.status, 200);
    assert.deepEqual(await wrongTimestampRelease.json(), { released: false });
    assert.equal(
      doHarness
        .getInstance(gateKey)
        .db.prepare("SELECT COUNT(*) AS cnt FROM source_refresh_cooldown WHERE feed_source_id = ?")
        .get(FEED_SOURCE_SHARED).cnt,
      1,
      "Mismatched last_triggered_at_ms with matching user_id must leave cooldown row intact"
    );

    const exactRelease = await stub.fetch(`https://quota-do.internal${FEED_REFRESH_COOLDOWN_RELEASE_PATH}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        feed_source_id: FEED_SOURCE_SHARED,
        user_id: PRO_USER_B,
        last_triggered_at_ms: t0 + 900_000,
      }),
    });
    assert.equal(exactRelease.status, 200);
    assert.deepEqual(await exactRelease.json(), { released: true });

    // 4. Direct handler call enforces auth (!userId -> 401) BEFORE disabled flag (404)
    const directNoUserDisabled = await handleFeedSubscriptionManualRefresh(
      new Request(`https://api.getreaderpod.app/v1/feeds/subscriptions/${SUB_A_SHARED}/refresh`, {
        method: "POST",
      }),
      SUB_A_SHARED,
      {},
      {}
    );
    assert.equal(directNoUserDisabled.status, 401);

    const directAuthedDisabled = await handleFeedSubscriptionManualRefresh(
      new Request(`https://api.getreaderpod.app/v1/feeds/subscriptions/${SUB_A_SHARED}/refresh`, {
        method: "POST",
      }),
      SUB_A_SHARED,
      {},
      { userId: PRO_USER_A }
    );
    assert.equal(directAuthedDisabled.status, 404);
    assert.deepEqual(await directAuthedDisabled.json(), {
      code: "FEATURE_DISABLED",
      message: "Manual source refresh is currently disabled.",
    });
  });

  it("enables PRO_MANUAL_FEED_REFRESH_ENABLED in production infra/wrangler.jsonc while keeping the 900s default cooldown", () => {
    const wrangler = JSON.parse(
      readFileSync(new URL("../../wrangler.jsonc", import.meta.url), "utf8")
    );
    const vars = wrangler.vars ?? {};
    assert.equal(vars.PRO_MANUAL_FEED_REFRESH_ENABLED, "true");
    assert.equal(isProManualFeedRefreshEnabled(vars), true);
    assert.equal(
      "PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS" in vars,
      false,
      "Keep PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS unset so the 900s default remains authoritative"
    );
    assert.equal(
      resolveProManualFeedRefreshCooldownSeconds(vars),
      DEFAULT_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS
    );
  });
});
