import assert from "node:assert/strict";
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
  FEED_REFRESH_COOLDOWN_ACQUIRE_PATH,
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
          requests.push({ name, pathname: url.pathname });
          if (typeof options.intercept === "function") {
            const intercepted = await options.intercept(name, url.pathname, req);
            if (intercepted) return intercepted;
          }
          const { doInstance } = getInstance(name);
          return doInstance.fetch(req);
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

  it("fails closed with 404 FEATURE_DISABLED and ZERO DO/Django/queue calls when flag is disabled (default false)", async (t) => {
    const { baseEnv, doHarness, djangoCalls, queueMessages, rcCalls, sendRefresh } =
      setupPhase4Fixture(t);

    // 1. Default omitted env var -> disabled
    const envDefault = { ...baseEnv };
    delete envDefault.PRO_MANUAL_FEED_REFRESH_ENABLED;
    const respDefault = await sendRefresh(SUB_A_SHARED, PRO_USER_A, envDefault);
    assert.equal(respDefault.status, 404);
    assert.equal(respDefault.headers.get("Cache-Control"), "private, no-store");
    assert.equal(respDefault.headers.get("Vary"), "Authorization");
    assert.deepEqual(await respDefault.json(), {
      code: "FEATURE_DISABLED",
      message: "Manual source refresh is currently disabled.",
    });

    // 2. Explicit "false" -> disabled
    const respFalse = await sendRefresh(SUB_A_SHARED, PRO_USER_A, {
      ...baseEnv,
      PRO_MANUAL_FEED_REFRESH_ENABLED: "false",
    });
    assert.equal(respFalse.status, 404);
    assert.deepEqual(await respFalse.json(), {
      code: "FEATURE_DISABLED",
      message: "Manual source refresh is currently disabled.",
    });

    assert.equal(doHarness.requests.length, 0, "Disabled flag must make 0 DO calls");
    assert.equal(djangoCalls.length, 0, "Disabled flag must make 0 Django calls");
    assert.equal(queueMessages.length, 0, "Disabled flag must enqueue 0 RSS_QUEUE messages");
    assert.equal(rcCalls.length, 0, "Disabled flag must make 0 RevenueCat calls");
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

    // Verify feed-scoped DO key & SQLite row + transactionSync usage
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

    // 5. RSS_QUEUE.send throws -> 503 fail-closed
    {
      const { baseEnv, sendRefresh } = setupPhase4Fixture(t);
      const envBrokenQueue = {
        ...baseEnv,
        RSS_QUEUE: {
          async send() {
            throw new Error("Queue unavailable");
          },
        },
      };
      const resp = await sendRefresh(SUB_A_SHARED, PRO_USER_A, envBrokenQueue);
      assert.equal(resp.status, 503);
      assert.equal((await resp.json()).code, "SERVICE_UNAVAILABLE");
    }
  });

  it("validates direct UserQuotaLedgerDO /feed-refresh-cooldown/acquire SQLite contract and rejects malformed inputs", async (t) => {
    const doHarness = createSqliteQuotaNamespace(t);
    const stub = doHarness.namespace.get(
      doHarness.namespace.idFromName(buildFeedRefreshGateKey(FEED_SOURCE_SHARED))
    );

    // Invalid empty fields -> 400
    const badReq = await stub.fetch(`https://quota-do.internal${FEED_REFRESH_COOLDOWN_ACQUIRE_PATH}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ feed_source_id: "", user_id: PRO_USER_A }),
    });
    assert.equal(badReq.status, 400);

    // Direct handler call with disabled flag -> 404 FEATURE_DISABLED
    const directDisabled = await handleFeedSubscriptionManualRefresh(
      new Request(`https://api.getreaderpod.app/v1/feeds/subscriptions/${SUB_A_SHARED}/refresh`, {
        method: "POST",
      }),
      SUB_A_SHARED,
      {},
      { userId: PRO_USER_A }
    );
    assert.equal(directDisabled.status, 404);
    assert.deepEqual(await directDisabled.json(), {
      code: "FEATURE_DISABLED",
      message: "Manual source refresh is currently disabled.",
    });
  });
});
