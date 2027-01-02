import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, it } from "node:test";
import worker, {
  DJANGO_CONTAINER_INTERACTIVE_GET_TIMEOUT_MS,
  OWNER_SESSION_COLD_START_TIMEOUT_MS,
  computeTranslationCacheKeys,
  resetClerkJwksCacheForTests,
  resetDjangoContainerPoolCursorForTests,
  resetInFlightTranslationsForTests,
  resetProductAdmissionCacheForTests,
  selectDjangoContainerInstance,
  setClerkJwtVerifierForTests,
  setContainerFetchForTests,
} from "../index.ts";
import {
  DJANGO_ALL_CONTAINER_INSTANCES,
  DJANGO_AUTHOR_SYNC_CONTAINER_INSTANCE,
  DJANGO_INTERACTIVE_POOL,
  fetchDjangoWithCapacityFallback,
  isContainerCapacityResponse,
  isTransientContainerProxyFailureResponse,
  resetWorkflowDjangoContainerPoolCursorForTests,
  selectAuthorSyncContainerInstance,
  selectInteractiveDjangoFallbackInstance,
} from "../django-container.ts";
import { fetchCatalogColdStartCandidates } from "../author-cold-start.ts";
import { fetchDiscoverDirectoryAuthority } from "../directory-sync.ts";
import { runEditorialBackfill } from "../editorial-backfill.ts";
import { postReadingCatalog } from "../reading-catalog.ts";
import {
  fetchDiscoverCatalogSourceDirectory,
  fetchDiscoverOperatingPolicy,
  handleDiscoverUserSignalQueue,
  postBatchToDjango,
} from "../discover-catalog-sync.ts";
import { DEFAULT_DISCOVER_OPERATING_POLICY } from "../discover-operating-policy.ts";
import { verifyClerkJWT } from "../integrations.ts";
import {
  isAccountErasureOrRevocationRoute,
  shouldForwardVerifiedSubjectToDjango,
} from "../product-access.ts";
import { handleAuthorAvatarServe } from "../author-registry.ts";
import { handlePublisherAssetServe, scheduleDjangoPublisherSync } from "../publisher-brand.ts";
import { RssIngestionWorkflow } from "../../workflows/rss-ingestion.ts";
import { extractArticleFromHtml, extractOriginMetadataFromHtml } from "../extract.ts";
import {
  NON_PRO_TIER_CACHE_TTL_MS,
  UserQuotaLedgerCore,
  UserQuotaLedgerDO,
  invalidateShortPaidTierCache,
} from "../user-quota-do.ts";
import {
  FOLIO_SUMMARY_PROMPT_VERSION,
  HN_COMMENT_TRANSLATION_PROMPT_VERSION,
  HN_DIGEST_PROMPT_VERSION,
  TRANSLATION_PROMPT_VERSION,
} from "../prompts";
import { normalizeAIGatewayModelId } from "../ai/provider.ts";
import { normalizeCacheText, sha256Hex } from "../r2-cache.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";

const PROOF_PATH = "/v1/internal/accounts/product-session";

function createMemoryR2(initialEntries = []) {
  const objects = new Map(initialEntries);
  const stats = { getCalls: 0, headCalls: 0, putCalls: 0 };
  const bucket = {
    stats,
    async get(key) {
      stats.getCalls += 1;
      const entry = objects.get(key);
      if (!entry) return null;
      const bytes = entry.bytes ?? new TextEncoder().encode(entry.text ?? "");
      return {
        key,
        size: bytes.byteLength,
        httpMetadata: entry.httpMetadata ?? { contentType: "application/json; charset=utf-8" },
        customMetadata: entry.customMetadata,
        body: new ReadableStream({
          start(controller) {
            controller.enqueue(bytes);
            controller.close();
          },
        }),
        async arrayBuffer() {
          return bytes.slice().buffer;
        },
        async text() {
          return entry.text ?? new TextDecoder().decode(bytes);
        },
        async json() {
          return JSON.parse(entry.text ?? new TextDecoder().decode(bytes));
        },
      };
    },
    async head(key) {
      stats.headCalls += 1;
      const entry = objects.get(key);
      if (!entry) return null;
      const bytes = entry.bytes ?? new TextEncoder().encode(entry.text ?? "");
      return {
        key,
        size: bytes.byteLength,
        httpMetadata: entry.httpMetadata ?? { contentType: "application/octet-stream" },
        customMetadata: entry.customMetadata,
      };
    },
    async put(key, value, opts) {
      stats.putCalls += 1;
      if (typeof value === "string") {
        objects.set(key, { text: value, httpMetadata: opts?.httpMetadata, customMetadata: opts?.customMetadata });
      } else {
        const bytes = value instanceof Uint8Array ? value.slice() : new Uint8Array(value);
        objects.set(key, { bytes, httpMetadata: opts?.httpMetadata, customMetadata: opts?.customMetadata });
      }
      return { key };
    },
    async delete(key) {
      objects.delete(key);
    },
  };
  return bucket;
}

function makeSqliteQuotaNamespace(t) {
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
        const ledger = new UserQuotaLedgerDO(ctx, {
          REVENUECAT_DJANGO_MEMBERSHIP_ENABLED: "true",
          REVENUECAT_DJANGO_READ_ONLY_API_KEY: "rc_v2_test_key",
        });
        instances.set(name, { db, ledger });
      }
      const { ledger } = instances.get(name);
      return {
        fetch: (url, init) =>
          ledger.fetch(url instanceof Request ? url : new Request(String(url), init)),
      };
    },
  };
}

describe("P0-1: Edge admission cache, direct proxy preflight skip, header delegation, and container pool", () => {
  it("caches positive admission receipts across burst requests, coalesces concurrent cold lookups, fails closed on negative/403, and immediately invalidates on erasure", async (t) => {
    resetProductAdmissionCacheForTests();
    const owner = "user_perf_owner_1";
    const deniedUser = "user_perf_denied_1";
    const assetKey = `${"a".repeat(64)}.png`;
    const pngBytes = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    const bucket = createMemoryR2([
      [`authors/avatars/${assetKey}`, { bytes: pngBytes, httpMetadata: { contentType: "image/png" } }],
    ]);

    let ownerErased = false;
    let proofCalls = 0;
    const forwardedHeaders = [];
    setClerkJwtVerifierForTests(async (token) => {
      if (token === owner || token === deniedUser) return { ok: true, sub: token };
      return { ok: false, reason: "invalid" };
    });
    setContainerFetchForTests(async (req) => {
      const path = new URL(req.url).pathname;
      if (path === PROOF_PATH) {
        proofCalls += 1;
        const auth = req.headers.get("Authorization");
        if (auth === `Bearer ${deniedUser}` || ownerErased) {
          return new Response(null, { status: 403 });
        }
        // Small async delay to test concurrent single-flight coalescing
        await new Promise((r) => setTimeout(r, 10));
        return existingOwnerReceipt(req, `Bearer ${owner}`);
      }
      forwardedHeaders.push({
        method: req.method,
        path,
        workerSecret: req.headers.get("X-Worker-Secret"),
        apiUserId: req.headers.get("X-ReaderPod-Api-User-Id"),
        authorization: req.headers.get("Authorization"),
      });
      if (path === "/v1/sync/account/erasure-requests" && req.method === "POST") {
        ownerErased = true;
        return Response.json({ job_id: "00000000-0000-4000-8000-000000000001", status: "completed" }, { status: 202 });
      }
      return Response.json({ items: [] }, { status: 200 });
    });
    t.after(() => {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      resetProductAdmissionCacheForTests();
    });

    const env = {
      CONTENT_BUCKET: bucket,
      WORKER_SHARED_SECRET: "worker-secret-p01",
    };

    // 1. 10 concurrent cold avatar requests coalesce to a SINGLE product-session lookup
    const burst = await Promise.all(
      Array.from({ length: 10 }, () =>
        worker.fetch(
          new Request(`https://api.getreaderpod.app/v1/authors/avatar/${assetKey}`, {
            headers: { Authorization: `Bearer ${owner}` },
          }),
          env,
          { waitUntil() {} }
        )
      )
    );
    for (const resp of burst) {
      assert.equal(resp.status, 200);
    }
    assert.equal(proofCalls, 1, "10 concurrent cold avatar requests must coalesce into 1 product-session call");

    // 2. Subsequent avatar request hits positive admission cache -> 0 additional product-session calls
    const warmResp = await worker.fetch(
      new Request(`https://api.getreaderpod.app/v1/authors/avatar/${assetKey}`, {
        headers: { Authorization: `Bearer ${owner}` },
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(warmResp.status, 200);
    assert.equal(proofCalls, 1, "Warm positive admission cache must serve with 0 product-session calls");

    // 3. Negative / 403 admission is NEVER cached (each denied attempt fails closed with 401)
    const denied1 = await worker.fetch(
      new Request(`https://api.getreaderpod.app/v1/authors/avatar/${assetKey}`, {
        headers: { Authorization: `Bearer ${deniedUser}` },
      }),
      env,
      { waitUntil() {} }
    );
    const denied2 = await worker.fetch(
      new Request(`https://api.getreaderpod.app/v1/authors/avatar/${assetKey}`, {
        headers: { Authorization: `Bearer ${deniedUser}` },
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(denied1.status, 401);
    assert.equal(denied2.status, 401);
    assert.equal(proofCalls, 3, "Denied/403 admission results must never be cached");

    // 4. Direct Django proxy route skips redundant preflight hop in ordinary mode AND delegates verified subject
    resetProductAdmissionCacheForTests();
    const proofBeforeDirect = proofCalls;
    const itemsResp = await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/library/items", {
        headers: { Authorization: `Bearer ${owner}` },
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(itemsResp.status, 200);
    assert.equal(proofCalls, proofBeforeDirect, "Direct Django proxy route must skip redundant product-session preflight");
    assert.equal(forwardedHeaders.at(-1).path, "/v1/library/items");
    assert.equal(forwardedHeaders.at(-1).workerSecret, "worker-secret-p01");
    assert.equal(forwardedHeaders.at(-1).apiUserId, owner);

    // 5. Re-warm admission cache, then call POST /v1/sync/account/erasure-requests:
    //    - Strictly NEVER forwards X-ReaderPod-Api-User-Id (direct Clerk JWT required per ADR-0925)
    //    - Immediately invalidates positive admission cache so next Edge request fails closed (401)
    assert.equal(
      (
        await worker.fetch(
          new Request(`https://api.getreaderpod.app/v1/authors/avatar/${assetKey}`, {
            headers: { Authorization: `Bearer ${owner}` },
          }),
          env,
          { waitUntil() {} }
        )
      ).status,
      200
    );
    const erasureResp = await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/sync/account/erasure-requests", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${owner}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ confirmation_phrase: "DELETE MY ACCOUNT" }),
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(erasureResp.status, 202);
    const erasureForwarded = forwardedHeaders.at(-1);
    assert.equal(erasureForwarded.path, "/v1/sync/account/erasure-requests");
    assert.equal(erasureForwarded.apiUserId, null, "Erasure route MUST NEVER forward X-ReaderPod-Api-User-Id");
    assert.equal(erasureForwarded.workerSecret, null, "Erasure route MUST NOT attach delegated X-Worker-Secret");
    assert.equal(erasureForwarded.authorization, `Bearer ${owner}`);

    // Next avatar fetch after erasure MUST fail closed immediately (401), never hitting stale cache!
    const afterErasure = await worker.fetch(
      new Request(`https://api.getreaderpod.app/v1/authors/avatar/${assetKey}`, {
        headers: { Authorization: `Bearer ${owner}` },
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(afterErasure.status, 401, "Admission cache must be immediately invalidated upon account erasure");
  });

  it("allocates full cold-start timeout budget to product-session admission and native setup while preserving 12s interactive GET and fail-closed retry cleanup", async (t) => {
    const owner = "user_cold_start_owner";
    const initToken = "header_cold.payload_cold.sig_cold";
    const assetKey = "b".repeat(64) + ".png";
    const bucket = createMemoryR2([
      [
        `publishers/assets/${assetKey}`,
        {
          bytes: new Uint8Array([1, 2, 3]),
          httpMetadata: { contentType: "image/png" },
        },
      ],
    ]);

    const originalTimeout = AbortSignal.timeout;
    const requestedTimeoutsByPhase = [];
    let currentPhase = "";
    AbortSignal.timeout = (ms) => {
      requestedTimeoutsByPhase.push({ phase: currentPhase, ms });
      return originalTimeout.call(AbortSignal, ms);
    };

    let simulateAdmissionTimeout = false;
    let simulateSetupTimeout = false;
    let proofCalls = 0;

    setClerkJwtVerifierForTests(async (token) =>
      token === owner || token === initToken ? { ok: true, sub: owner } : { ok: false }
    );
    setContainerFetchForTests(async (request) => {
      const pathname = new URL(request.url).pathname;
      if (pathname === PROOF_PATH) {
        proofCalls += 1;
        if (simulateAdmissionTimeout) {
          throw new DOMException("Timed out waiting for cold container", "TimeoutError");
        }
        return existingOwnerReceipt(request, `Bearer ${owner}`);
      }
      if (pathname === "/v1/users/session/initialize") {
        if (simulateSetupTimeout) {
          throw new DOMException("Timed out waiting for cold container", "TimeoutError");
        }
        return Response.json(
          { policy: "readerpod-account-v1", ready: true },
          {
            status: 200,
            headers: {
              "Cache-Control": "private, no-store",
              "X-ReaderPod-Native-Setup": "readerpod-native-setup-v1",
            },
          }
        );
      }
      if (pathname === "/v1/library/items") {
        return Response.json({ items: [] }, { status: 200 });
      }
      return Response.json({ ok: true }, { status: 200 });
    });

    t.after(() => {
      AbortSignal.timeout = originalTimeout;
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      resetProductAdmissionCacheForTests();
    });

    const env = {
      CONTENT_BUCKET: bucket,
      WORKER_SHARED_SECRET: "worker-secret-cold-start",
      EDGE_REVENUECAT_V2_ENABLED: "false",
      USER_QUOTA_LEDGER: {
        idFromName(name) {
          return name;
        },
        get() {
          return {
            async fetch() {
              return Response.json({
                effectiveTier: "trial",
                trialActive: true,
                trialStartedAtMs: Date.now(),
                trialExpiresAtMs: Date.now() + 7 * 86_400_000,
                trialDaysRemaining: 7,
                frontierTtsAllowed: false,
                dailyCapMicroUsd: 1000,
                dailyUsedMicroUsd: 0,
              });
            },
          };
        },
      },
    };

    assert.equal(OWNER_SESSION_COLD_START_TIMEOUT_MS, 25_000);
    assert.ok(
      OWNER_SESSION_COLD_START_TIMEOUT_MS > DJANGO_CONTAINER_INTERACTIVE_GET_TIMEOUT_MS,
      "Cold-start admission timeout must exceed 12s interactive GET timeout so cold container boot is not clipped prematurely"
    );

    // 1. Simulate cold-container TimeoutError on coalesced concurrent requests (/v1/quota/me + 4 publisher assets):
    //    must fail closed with 503 AND clear inFlightProductAdmissions so retry recovers cleanly.
    currentPhase = "coalesced_timeout";
    simulateAdmissionTimeout = true;
    const failedBurst = await Promise.all([
      worker.fetch(
        new Request("https://api.getreaderpod.app/v1/quota/me", {
          headers: { Authorization: `Bearer ${owner}` },
        }),
        env,
        { waitUntil() {} }
      ),
      ...Array.from({ length: 4 }, () =>
        worker.fetch(
          new Request(`https://api.getreaderpod.app/v1/publishers/asset/${assetKey}`, {
            headers: { Authorization: `Bearer ${owner}` },
          }),
          env,
          { waitUntil() {} }
        )
      ),
    ]);
    for (const resp of failedBurst) {
      assert.equal(resp.status, 503);
      assert.equal((await resp.json()).code, "account_access_unavailable");
    }
    assert.equal(proofCalls, 1);

    const admissionTimeouts = requestedTimeoutsByPhase
      .filter((entry) => entry.phase === "coalesced_timeout")
      .map((entry) => entry.ms);
    assert.ok(
      admissionTimeouts.length > 0 && admissionTimeouts.every((ms) => ms === OWNER_SESSION_COLD_START_TIMEOUT_MS),
      `Expected every admission/container timeout on ${PROOF_PATH} to be ${OWNER_SESSION_COLD_START_TIMEOUT_MS}ms, got ${JSON.stringify(admissionTimeouts)}`
    );

    // 2. Subsequent coalesced burst succeeds cleanly (200 OK) without stale rejected inflight promise
    currentPhase = "coalesced_recovery";
    simulateAdmissionTimeout = false;
    const recoveredBurst = await Promise.all([
      worker.fetch(
        new Request("https://api.getreaderpod.app/v1/quota/me", {
          headers: { Authorization: `Bearer ${owner}` },
        }),
        env,
        { waitUntil() {} }
      ),
      ...Array.from({ length: 4 }, () =>
        worker.fetch(
          new Request(`https://api.getreaderpod.app/v1/publishers/asset/${assetKey}`, {
            headers: { Authorization: `Bearer ${owner}` },
          }),
          env,
          { waitUntil() {} }
        )
      ),
    ]);
    for (const resp of recoveredBurst) {
      assert.equal(resp.status, 200);
    }
    assert.equal(proofCalls, 2);

    // 3. Sibling native account initialization (/v1/users/session/initialize) also receives full 25s budget
    currentPhase = "native_init_ok";
    const initResp = await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/users/session/initialize", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${initToken}`,
          "Content-Type": "application/json",
        },
        body: "{}",
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(initResp.status, 200);
    assert.deepEqual(
      requestedTimeoutsByPhase
        .filter((entry) => entry.phase === "native_init_ok")
        .map((entry) => entry.ms),
      [OWNER_SESSION_COLD_START_TIMEOUT_MS]
    );

    currentPhase = "native_init_timeout";
    simulateSetupTimeout = true;
    const initFailResp = await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/users/session/initialize", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${initToken}`,
          "Content-Type": "application/json",
        },
        body: "{}",
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(initFailResp.status, 503);
    assert.equal((await initFailResp.json()).code, "account_initialization_unavailable");

    // 4. Ordinary interactive GET (/v1/library/items) preserves strict 12s interactive timeout
    currentPhase = "interactive_get";
    const libraryResp = await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/library/items", {
        headers: { Authorization: `Bearer ${owner}` },
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(libraryResp.status, 200);
    assert.deepEqual(
      requestedTimeoutsByPhase
        .filter((entry) => entry.phase === "interactive_get")
        .map((entry) => entry.ms),
      [DJANGO_CONTAINER_INTERACTIVE_GET_TIMEOUT_MS]
    );
  });

  it("keeps product admission and block translations request-safe when leader cancels or disconnects", async (t) => {
    const owner = "user_leader_cancel_isolation";
    const assetKey = "c".repeat(64) + ".png";
    const bucket = createMemoryR2([
      [
        `publishers/assets/${assetKey}`,
        {
          bytes: new Uint8Array([4, 5, 6]),
          httpMetadata: { contentType: "image/png" },
        },
      ],
    ]);

    const originalFetch = globalThis.fetch;
    let proofCalls = 0;
    let releaseProof;
    const proofGate = new Promise((resolve) => {
      releaseProof = resolve;
    });
    const waitUntilPromises = [];
    let firstUpstreamRelease;
    const firstUpstreamGate = new Promise((resolve) => {
      firstUpstreamRelease = resolve;
    });
    let llmCalls = 0;

    setClerkJwtVerifierForTests(async (token) =>
      token === owner ? { ok: true, sub: owner } : { ok: false }
    );
    setContainerFetchForTests(async (request) => {
      const pathname = new URL(request.url).pathname;
      if (pathname === PROOF_PATH) {
        proofCalls += 1;
        await proofGate;
        return existingOwnerReceipt(request, `Bearer ${owner}`);
      }
      return Response.json({ ok: true }, { status: 200 });
    });

    globalThis.fetch = async (_url, init) => {
      llmCalls += 1;
      if (llmCalls === 1) {
        // First leader stream stalls until canceled, simulating client abort mid-flight.
        await new Promise((resolve) => {
          if (init?.signal?.aborted) {
            resolve();
            return;
          }
          init?.signal?.addEventListener("abort", () => resolve(), { once: true });
          void firstUpstreamGate.then(resolve);
        });
        throw new DOMException("Aborted", "AbortError");
      }
      const parsedReq = JSON.parse(String(init?.body || "{}"));
      const jsonPayload = JSON.stringify({
        elements: [{ locator_id: "blk_1", translated_text: "这是隔离恢复后的合法中文译文，包含完整句意。" }],
      });
      if (parsedReq.stream) {
        const encoder = new TextEncoder();
        const sse = new ReadableStream({
          start(controller) {
            controller.enqueue(encoder.encode(`data: ${JSON.stringify({ choices: [{ delta: { role: "assistant", content: jsonPayload }, index: 0 }] })}\n\n`));
            controller.enqueue(encoder.encode(`data: ${JSON.stringify({ choices: [{ delta: {}, finish_reason: "stop", index: 0 }] })}\n\n`));
            controller.enqueue(encoder.encode("data: [DONE]\n\n"));
            controller.close();
          },
        });
        return new Response(sse, { status: 200, headers: { "Content-Type": "text/event-stream; charset=utf-8" } });
      }
      return new Response(
        JSON.stringify({
          choices: [{ index: 0, message: { role: "assistant", content: jsonPayload }, finish_reason: "stop" }],
          usage: { prompt_tokens: 12, completion_tokens: 24, total_tokens: 36 },
        }),
        {
          status: 200,
          headers: { "Content-Type": "application/json" },
        }
      );
    };

    t.after(() => {
      globalThis.fetch = originalFetch;
      firstUpstreamRelease?.();
      releaseProof?.();
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      resetProductAdmissionCacheForTests();
      resetInFlightTranslationsForTests();
    });

    const env = {
      CONTENT_BUCKET: bucket,
      CF_AIG_TOKEN: "test-aig-token",
      WORKER_SHARED_SECRET: "worker-secret-isolation",
      EDGE_REVENUECAT_V2_ENABLED: "false",
      USER_QUOTA_LEDGER: {
        idFromName(name) {
          return name;
        },
        get() {
          return {
            async fetch(doReq) {
              const pathname = new URL(typeof doReq === "string" ? doReq : doReq.url).pathname;
              if (pathname.includes("reserve")) {
                return Response.json({
                  allowed: true,
                  reservationId: "res-1",
                  effectiveTier: "trial",
                  dailyCapMicroUsd: 1000,
                  dailyUsedMicroUsd: 0,
                });
              }
              if (pathname.includes("reconcile")) {
                return Response.json({ updated: true, reconciled: true });
              }
              return Response.json({
                effectiveTier: "trial",
                trialActive: true,
                trialStartedAtMs: Date.now(),
                trialExpiresAtMs: Date.now() + 7 * 86_400_000,
                trialDaysRemaining: 7,
                frontierTtsAllowed: false,
                dailyCapMicroUsd: 1000,
                dailyUsedMicroUsd: 0,
              });
            },
          };
        },
      },
    };

    // Phase 1: Leader request aborts client signal while Django product-session is in-flight.
    // Concurrent followers must coalesce safely via ctx.waitUntil without throwing 500.
    const leaderAbort = new AbortController();
    const leaderCtx = { waitUntil: (p) => waitUntilPromises.push(p) };
    const leaderReqPromise = worker.fetch(
      new Request("https://api.getreaderpod.app/v1/quota/me", {
        headers: { Authorization: `Bearer ${owner}` },
        signal: leaderAbort.signal,
      }),
      env,
      leaderCtx
    );
    await new Promise((r) => setTimeout(r, 15));
    leaderAbort.abort();
    const leaderResp = await leaderReqPromise;
    assert.equal(leaderResp.status, 503);

    const followerPromises = [
      worker.fetch(
        new Request("https://api.getreaderpod.app/v1/quota/me", {
          headers: { Authorization: `Bearer ${owner}` },
        }),
        env,
        { waitUntil: (p) => waitUntilPromises.push(p) }
      ),
      worker.fetch(
        new Request(`https://api.getreaderpod.app/v1/publishers/asset/${assetKey}`, {
          headers: { Authorization: `Bearer ${owner}` },
        }),
        env,
        { waitUntil: (p) => waitUntilPromises.push(p) }
      ),
      worker.fetch(
        new Request("https://api.getreaderpod.app/v1/quota/me", {
          headers: { Authorization: `Bearer ${owner}` },
        }),
        env,
        { waitUntil: (p) => waitUntilPromises.push(p) }
      ),
    ];

    releaseProof();
    const followerResponses = await Promise.all(followerPromises);
    for (const resp of followerResponses) {
      assert.equal(resp.status, 200, `Unexpected ${resp.status} for ${resp.url}: ${await resp.clone().text()}`);
    }
    assert.equal(proofCalls, 1);
    assert.ok(waitUntilPromises.length >= 1);

    // Phase 2: Leader SSE stream cancels mid-translation -> concurrent stream & batch requests recover cleanly.
    const translationBody = JSON.stringify({
      target_lang: "zh-Hans",
      article_key: "pub-article-cancel-test",
      blocks: [{ locator_id: "blk_1", text: "A paragraph needing resilient single-flight fallback translation." }],
    });
    const stream1Resp = await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/translations/blocks/stream", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${owner}`,
          "Content-Type": "application/json",
        },
        body: translationBody,
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(stream1Resp.status, 200);

    // Start concurrent stream & batch requests joining the same block key before stream 1 cancels.
    const stream2Promise = worker.fetch(
      new Request("https://api.getreaderpod.app/v1/translations/blocks/stream", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${owner}`,
          "Content-Type": "application/json",
        },
        body: translationBody,
      }),
      env,
      { waitUntil() {} }
    );
    const batch2Promise = worker.fetch(
      new Request("https://api.getreaderpod.app/v1/translations/blocks", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${owner}`,
          "Content-Type": "application/json",
        },
        body: translationBody,
      }),
      env,
      { waitUntil() {} }
    );

    await new Promise((r) => setTimeout(r, 15));
    await stream1Resp.body?.cancel();
    firstUpstreamRelease();

    const [stream2Resp, batch2Resp] = await Promise.all([stream2Promise, batch2Promise]);
    assert.equal(stream2Resp.status, 200);
    const stream2Text = await stream2Resp.text();
    assert.match(stream2Text, /这是隔离恢复后的合法中文译文/);

    assert.equal(batch2Resp.status, 200);
    const batch2Json = await batch2Resp.json();
    assert.equal(batch2Json.validated_count, 1);
    assert.match(batch2Json.blocks[0].translated_text, /这是隔离恢复后的合法中文译文/);
  });

  it("distributes interactive Django container requests across primary/replica-1/replica-2 while pinning health and internal probes to primary", () => {
    resetDjangoContainerPoolCursorForTests();
    assert.equal(selectDjangoContainerInstance("/v1/health"), "primary");
    assert.equal(selectDjangoContainerInstance("/v1/health/deep"), "primary");
    assert.equal(selectDjangoContainerInstance("/v1/internal/release-ready"), "primary");
    assert.equal(selectDjangoContainerInstance("/v1/discover/catalog/viewport-history"), "primary");

    const interactiveSequence = [
      selectDjangoContainerInstance("/v1/library/items"),
      selectDjangoContainerInstance("/v1/sync/pull"),
      selectDjangoContainerInstance("/v1/library/items"),
      selectDjangoContainerInstance("/v1/internal/accounts/product-session"),
    ];
    assert.deepEqual(interactiveSequence, ["primary", "replica-1", "replica-2", "primary"]);

    // Staging configures max_instances: 1 -> ALWAYS pinned to "primary"
    const stagingEnv = { READERPOD_ENVIRONMENT: "staging" };
    assert.deepEqual(
      [
        selectDjangoContainerInstance("/v1/library/items", stagingEnv),
        selectDjangoContainerInstance("/v1/sync/pull", stagingEnv),
        selectDjangoContainerInstance("/v1/internal/accounts/product-session", stagingEnv),
      ],
      ["primary", "primary", "primary"],
      "Staging (max_instances: 1) must pin all container traffic to primary"
    );

    // Repeated slashes must be normalized consistently across erasure & delegation guards
    assert.equal(isAccountErasureOrRevocationRoute("POST", "//v1//sync//account//erasure-requests//"), true);
    assert.equal(shouldForwardVerifiedSubjectToDjango("//v1//sync//account//erasure-requests//"), false);
    assert.equal(shouldForwardVerifiedSubjectToDjango("//v1//mcp//"), false);
    assert.equal(shouldForwardVerifiedSubjectToDjango("//v1//users//session//initialize"), false);
    assert.equal(shouldForwardVerifiedSubjectToDjango("//v1//library//items"), true);
  });

  it("enforces DjangoBackendContainer pool budget against wrangler max_instances and falls back to primary on capacity 500/503 responses", async (t) => {
    const repoRoot = path.resolve(path.dirname(new URL(import.meta.url).pathname), "../../..");
    const stripJsonc = (raw) =>
      raw
        .replace(/\/\*[\s\S]*?\*\//g, "")
        .replace(/^\s*\/\/.*$/gm, "");
    const prodWrangler = JSON.parse(stripJsonc(fs.readFileSync(path.join(repoRoot, "infra/wrangler.jsonc"), "utf8")));
    const stagingWrangler = JSON.parse(stripJsonc(fs.readFileSync(path.join(repoRoot, "infra/wrangler.staging.jsonc"), "utf8")));
    const prodMax = prodWrangler.containers.find((c) => c.class_name === "DjangoBackendContainer")?.max_instances;
    const stagingMax = stagingWrangler.containers.find((c) => c.class_name === "DjangoBackendContainer")?.max_instances;

    assert.ok(
      DJANGO_ALL_CONTAINER_INSTANCES.length <= prodMax,
      `Production container instances (${DJANGO_ALL_CONTAINER_INSTANCES.join(", ")}) must fit within wrangler.jsonc max_instances (${prodMax})`
    );
    assert.equal(selectAuthorSyncContainerInstance(), DJANGO_AUTHOR_SYNC_CONTAINER_INSTANCE);
    assert.equal(selectAuthorSyncContainerInstance({ READERPOD_ENVIRONMENT: "staging" }), "primary");
    assert.equal(stagingMax, 1);

    // Whole-family static scan: every getContainer(env.DJANGO_BACKEND, "<literal>") in infra/ must stay in DJANGO_ALL_CONTAINER_INSTANCES.
    const scanDirs = ["infra/workers", "infra/workflows"];
    for (const dir of scanDirs) {
      for (const entry of fs.readdirSync(path.join(repoRoot, dir))) {
        if (!entry.endsWith(".ts")) continue;
        const src = fs.readFileSync(path.join(repoRoot, dir, entry), "utf8");
        for (const match of src.matchAll(/\bgetContainer\s*\([^,]+,\s*(["'])([^"']+)\1\s*\)/g)) {
          assert.ok(
            DJANGO_ALL_CONTAINER_INSTANCES.includes(match[2]),
            `Unexpected hardcoded DjangoBackendContainer instance "${match[2]}" in ${dir}/${entry}`
          );
        }
      }
    }

    // Runtime capacity fallback: @cloudflare/containers returns HTTP 500/503 (does not reject) on max_instances.
    resetClerkJwksCacheForTests();
    resetProductAdmissionCacheForTests();
    resetDjangoContainerPoolCursorForTests();
    setContainerFetchForTests(null);
    t.after(() => {
      resetClerkJwksCacheForTests();
      resetProductAdmissionCacheForTests();
      resetDjangoContainerPoolCursorForTests();
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    });

    setClerkJwtVerifierForTests(async (token) => ({
      ok: true,
      sub: token,
      sid: "sess_cap_1",
      sts: "active",
    }));

    for (const [capStatus, capBody] of [
      [
        500,
        "Failed to start container: Maximum number of running container instances exceeded. Try again later, or try configuring a higher value for max_instances",
      ],
      [503, "There is no Container instance available at this time."],
    ]) {
      resetDjangoContainerPoolCursorForTests();
      const calls = [];
      const env = {
        CONTENT_BUCKET: createMemoryR2(),
        WORKER_SHARED_SECRET: "worker-secret-cap",
        DJANGO_BACKEND: {
          __getContainer(name) {
            return {
              async fetch(req) {
                const bodyText = req.method === "POST" ? await req.text() : "";
                calls.push({ name, method: req.method, path: new URL(req.url).pathname, bodyText });
                if (name !== "primary") {
                  return new Response(capBody, { status: capStatus });
                }
                return Response.json({ ok: true, instance: name });
              },
            };
          },
        },
      };

      // Cursor call #1 -> primary; call #2 -> replica-1 (hits capacity 500/503, retries on primary with intact POST body!)
      const first = await worker.fetch(
        new Request("https://api.getreaderpod.app/v1/library/items", {
          headers: { Authorization: "Bearer user_cap_1" },
        }),
        env,
        { waitUntil() {} }
      );
      assert.equal(first.status, 200);

      const postRetry = await worker.fetch(
        new Request("https://api.getreaderpod.app/v1/library/items", {
          method: "POST",
          headers: {
            Authorization: "Bearer user_cap_1",
            "Content-Type": "application/json",
          },
          body: JSON.stringify({ url: "https://example.com/post" }),
        }),
        env,
        { waitUntil() {} }
      );
      assert.equal(postRetry.status, 200);
      assert.deepEqual(calls.slice(1), [
        {
          name: "replica-1",
          method: "POST",
          path: "/v1/library/items",
          bodyText: JSON.stringify({ url: "https://example.com/post" }),
        },
        {
          name: "primary",
          method: "POST",
          path: "/v1/library/items",
          bodyText: JSON.stringify({ url: "https://example.com/post" }),
        },
      ]);
    }

    // Normal application HTTP 500 on replica MUST NOT be retried onto primary.
    resetDjangoContainerPoolCursorForTests();
    const nonCapCalls = [];
    const nonCapEnv = {
      CONTENT_BUCKET: createMemoryR2(),
      WORKER_SHARED_SECRET: "worker-secret-cap",
      DJANGO_BACKEND: {
        __getContainer(name) {
          return {
            async fetch(req) {
              nonCapCalls.push({ name, method: req.method });
              if (name === "replica-1") {
                return Response.json({ error: "internal" }, { status: 500 });
              }
              return Response.json({ ok: true });
            },
          };
        },
      },
    };
    await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/library/items", {
        headers: { Authorization: "Bearer user_cap_1" },
      }),
      nonCapEnv,
      { waitUntil() {} }
    );
    const nonCapPost = await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/library/items", {
        method: "POST",
        headers: { Authorization: "Bearer user_cap_1", "Content-Type": "application/json" },
        body: JSON.stringify({ url: "https://example.com/post" }),
      }),
      nonCapEnv,
      { waitUntil() {} }
    );
    assert.equal(nonCapPost.status, 500);
    assert.deepEqual(nonCapCalls, [
      { name: "primary", method: "GET" },
      { name: "replica-1", method: "POST" },
    ]);
  });

  it("recovers GET /v1/library/items/:id/content and sibling container callers from @cloudflare/containers disconnects & pre-dispatch start failures while keeping POST/JSON/probe isolation", async (t) => {
    resetClerkJwksCacheForTests();
    resetProductAdmissionCacheForTests();
    resetDjangoContainerPoolCursorForTests();
    resetWorkflowDjangoContainerPoolCursorForTests();
    setContainerFetchForTests(null);
    t.after(() => {
      resetClerkJwksCacheForTests();
      resetProductAdmissionCacheForTests();
      resetDjangoContainerPoolCursorForTests();
      resetWorkflowDjangoContainerPoolCursorForTests();
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    });

    setClerkJwtVerifierForTests(async (token) => ({
      ok: true,
      sub: token,
      sid: "sess_disc_1",
      sts: "active",
    }));

    // 1. Exact production 42-byte `@cloudflare/containers` disconnect on BOTH "primary" and "replica-1"
    // must fail over to a healthy peer ("replica-1" / "primary") for interactive GET /library/items/:id/content.
    for (const [failingInstance, expectedRecoveryInstance] of [
      ["primary", "replica-1"],
      ["replica-1", "primary"],
    ]) {
      resetDjangoContainerPoolCursorForTests();
      const attemptLog = [];
      const env = {
        CONTENT_BUCKET: createMemoryR2(),
        WORKER_SHARED_SECRET: "worker-secret-disc",
        DJANGO_BACKEND: {
          __getContainer(name) {
            return {
              async fetch(req) {
                const pathname = new URL(req.url).pathname;
                attemptLog.push({ name, method: req.method, pathname });
                if (pathname === "/v1/internal/accounts/product-session") {
                  return new Response(null, { status: 204 });
                }
                if (name === failingInstance) {
                  return new Response("Container suddenly disconnected, try again", { status: 500 });
                }
                return Response.json({
                  article_id: "00000000-0000-4000-8000-000000000101",
                  content_format: "markdown_v1",
                  blocks: [],
                });
              },
            };
          },
        },
      };

      // Admit `user_disc_1` into the session cache so `selectDjangoContainerInstance`
      // aligns deterministically with the `/content` request under test.
      await worker.fetch(
        new Request("https://getreaderpod.app/v1/library/items", {
          headers: { Authorization: "Bearer user_disc_1" },
        }),
        env,
        { waitUntil() {} }
      );
      resetDjangoContainerPoolCursorForTests();
      if (failingInstance === "replica-1") {
        // Advance pool cursor past "primary" so the next interactive GET starts on "replica-1".
        await worker.fetch(
          new Request("https://getreaderpod.app/v1/library/items", {
            headers: { Authorization: "Bearer user_disc_1" },
          }),
          env,
          { waitUntil() {} }
        );
      }
      attemptLog.length = 0;

      const contentResp = await worker.fetch(
        new Request(
          "https://getreaderpod.app/v1/library/items/00000000-0000-4000-8000-000000000101/content",
          {
            headers: {
              Authorization: "Bearer user_disc_1",
              "X-ReaderPod-Content-Format": "markdown_v1",
            },
          }
        ),
        env,
        { waitUntil() {} }
      );
      assert.equal(contentResp.status, 200);
      const bodyJson = await contentResp.json();
      assert.equal(bodyJson.article_id, "00000000-0000-4000-8000-000000000101");
      assert.deepEqual(
        attemptLog.filter((c) => c.pathname.endsWith("/content")),
        [
          {
            name: failingInstance,
            method: "GET",
            pathname: "/v1/library/items/00000000-0000-4000-8000-000000000101/content",
          },
          {
            name: expectedRecoveryInstance,
            method: "GET",
            pathname: "/v1/library/items/00000000-0000-4000-8000-000000000101/content",
          },
        ]
      );
    }

    // 2. Helper matrix: proxy disconnects (500 text & 502 unavailable) retry GET/HEAD only,
    // pre-dispatch start failures retry POST with intact body, JSON 500 never retries.
    assert.equal(
      await isContainerCapacityResponse(new Response("Failed to start container: boot timeout", { status: 500 })),
      true
    );
    assert.equal(
      await isContainerCapacityResponse(
        Response.json({ error: "Failed to start container: user payload" }, { status: 500 })
      ),
      false
    );
    assert.equal(
      await isTransientContainerProxyFailureResponse(
        new Response("Container suddenly disconnected, try again", { status: 500 })
      ),
      true
    );
    assert.equal(
      await isTransientContainerProxyFailureResponse(
        new Response("Error proxying request to container: ECONNRESET", { status: 500 })
      ),
      true
    );
    assert.equal(
      await isTransientContainerProxyFailureResponse(
        Response.json(
          { code: "DJANGO_CONTAINER_UNAVAILABLE", message: "proxy error" },
          { status: 502, headers: { "X-ReaderPod-Container-Error": "unavailable" } }
        )
      ),
      true
    );
    assert.equal(
      await isTransientContainerProxyFailureResponse(
        Response.json({ error: "Container suddenly disconnected, try again" }, { status: 500 })
      ),
      false
    );

    const postDisconnectCalls = [];
    const postDisconnectResp = await fetchDjangoWithCapacityFallback({
      primaryInstance: "primary",
      fallbackInstance: "replica-1",
      makeRequest: () =>
        new Request("https://django.readerpod.internal/v1/library/items", {
          method: "POST",
          body: JSON.stringify({ url: "https://example.com/no-retry-post" }),
        }),
      getStub: (name) => ({
        async fetch() {
          postDisconnectCalls.push(name);
          return new Response("Container suddenly disconnected, try again", { status: 500 });
        },
      }),
      allowNonCapacityGetFallback: true,
    });
    assert.equal(postDisconnectResp.status, 500);
    assert.deepEqual(postDisconnectCalls, ["primary"], "mid-flight disconnect on POST must not duplicate writes");

    const postStartFailCalls = [];
    const postStartFailResp = await fetchDjangoWithCapacityFallback({
      primaryInstance: "primary",
      fallbackInstance: "replica-1",
      makeRequest: () =>
        new Request("https://django.readerpod.internal/v1/library/items", {
          method: "POST",
          body: JSON.stringify({ url: "https://example.com/start-fail" }),
        }),
      getStub: (name) => ({
        async fetch(req) {
          postStartFailCalls.push({ name, bodyText: await req.text() });
          if (name === "primary") {
            return new Response("Failed to start container: VM startup error", { status: 500 });
          }
          return Response.json({ ok: true });
        },
      }),
      allowNonCapacityGetFallback: true,
    });
    assert.equal(postStartFailResp.status, 200);
    assert.deepEqual(postStartFailCalls, [
      { name: "primary", bodyText: JSON.stringify({ url: "https://example.com/start-fail" }) },
      { name: "replica-1", bodyText: JSON.stringify({ url: "https://example.com/start-fail" }) },
    ]);

    // 3. Health/readiness probes and staging keep fallbackInstance === null, while production primary falls back to replica-1.
    assert.equal(selectInteractiveDjangoFallbackInstance("primary", "/v1/library/items/123/content"), "replica-1");
    assert.equal(selectInteractiveDjangoFallbackInstance("replica-1", "/v1/library/items/123/content"), "primary");
    assert.equal(selectInteractiveDjangoFallbackInstance("primary", "/v1/health"), null);
    assert.equal(selectInteractiveDjangoFallbackInstance("primary", "/v1/health/deep"), null);
    assert.equal(selectInteractiveDjangoFallbackInstance("primary", "/v1/internal/release-ready"), null);
    assert.equal(
      selectInteractiveDjangoFallbackInstance("replica-1", "/v1/library/items/123/content", {
        READERPOD_ENVIRONMENT: "staging",
      }),
      null
    );

    // 4. Whole-family sibling callers (author-cold-start, directory-sync, editorial-backfill,
    // publisher-brand, and RssIngestionWorkflow GET) recover cleanly on primary disconnect / start failure.
    resetWorkflowDjangoContainerPoolCursorForTests();
    const siblingCalls = [];
    const siblingEnv = {
      WORKER_SHARED_SECRET: "worker-secret-sibling",
      CONTENT_BUCKET: {
        async get() { return null; },
        async put() { return { etag: "etag-1" }; },
      },
      IMPORT_QUEUE: { async send() {} },
      RSS_QUEUE: { async send() {} },
      INGESTION_DLQ: { async send() {} },
      DJANGO_BACKEND: {
        __getContainer(name) {
          return {
            async fetch(req) {
              const pathname = new URL(req.url).pathname;
              siblingCalls.push({ name, pathname });
              if (name === "primary") {
                return pathname.endsWith("/editorial-backfill") || pathname.endsWith("/publishers/upsert")
                  ? new Response("Failed to start container: boot timeout", { status: 500 })
                  : new Response("Container suddenly disconnected, try again", { status: 500 });
              }
              if (pathname.endsWith("/catalog-candidates")) {
                return Response.json({ candidates: [] });
              }
              if (pathname.endsWith("/directory-authority")) {
                return Response.json({ sources: [{ feed_url: "https://example.org/rss.xml" }], writers: [] });
              }
              if (pathname.endsWith("/v1/internal/feeds/due")) {
                return Response.json({ feeds: [] });
              }
              if (pathname.endsWith("/publishers/upsert")) {
                return Response.json({ ok: true });
              }
              return Response.json({ next_cursor: "", scanned: 0, updated: 0, with_subtopics: 0, with_entities: 0 });
            },
          };
        },
      },
    };
    const coldStartRes = await fetchCatalogColdStartCandidates(siblingEnv, 10);
    assert.deepEqual(coldStartRes, { candidates: [] });
    resetWorkflowDjangoContainerPoolCursorForTests();
    const authorityRes = await fetchDiscoverDirectoryAuthority(siblingEnv);
    assert.equal(authorityRes.sources.length, 1);
    resetWorkflowDjangoContainerPoolCursorForTests();
    await runEditorialBackfill(siblingEnv, { kind: "editorial_backfill", runId: "sib-1", cursor: "", step: 0 });
    resetWorkflowDjangoContainerPoolCursorForTests();
    const pendingSyncs = [];
    scheduleDjangoPublisherSync(
      siblingEnv,
      {
        schema_version: 1,
        domain: "example.org",
        site_name: "Example",
        brand_color_hex: null,
        brand_color_source: "none",
        brand_colors: [],
        logo_light_r2_key: null,
        logo_dark_r2_key: null,
        logo_light_svg_r2_key: null,
        logo_dark_svg_r2_key: null,
        symbol_svg_r2_key: null,
        symbol_light_svg_r2_key: null,
        symbol_dark_svg_r2_key: null,
        icon_r2_key: null,
        quality_status: "partial",
        fetch_status: "cached",
        fetched_at: "2026-12-24T00:00:00Z",
        updated_at: "2026-12-24T00:00:00Z",
      },
      { waitUntil(p) { pendingSyncs.push(p); } }
    );
    await Promise.all(pendingSyncs);
    resetWorkflowDjangoContainerPoolCursorForTests();
    const workflowSummary = await new RssIngestionWorkflow({}, siblingEnv).run(
      {
        instanceId: "sib-due-1",
        payload: { kind: "poll_due_feeds", triggeredAt: "2026-12-24T00:00:00Z", idempotencyKey: "sib-due-1" },
      },
      { do: async (_n, _o, fn) => fn() }
    );
    assert.equal(workflowSummary.feedsProcessed, 0);
    assert.ok(
      siblingCalls.some((c) => c.name === "replica-1" && c.pathname.endsWith("/catalog-candidates")) &&
        siblingCalls.some((c) => c.name === "replica-1" && c.pathname.endsWith("/directory-authority")) &&
        siblingCalls.some((c) => c.name === "replica-1" && c.pathname.endsWith("/editorial-backfill")) &&
        siblingCalls.some((c) => c.name === "replica-1" && c.pathname.endsWith("/publishers/upsert")) &&
        siblingCalls.some((c) => c.name === "replica-1" && c.pathname.endsWith("/v1/internal/feeds/due"))
    );

    // Verify fetchDiscoverDirectoryAuthority grants fallback a fresh un-aborted signal even when primary takes >50% of timeoutMs before disconnecting.
    resetWorkflowDjangoContainerPoolCursorForTests();
    const seenSignals = [];
    const slowDisconnectEnv = {
      WORKER_SHARED_SECRET: "sec",
      DJANGO_BACKEND: {
        __getContainer(name) {
          return {
            async fetch(req) {
              seenSignals.push({ name, aborted: req.signal?.aborted ?? false, signal: req.signal });
              if (name === "primary") {
                await new Promise((resolve) => setTimeout(resolve, 45));
                return new Response("Container suddenly disconnected, try again", { status: 500 });
              }
              await new Promise((resolve) => setTimeout(resolve, 35));
              assert.equal(req.signal?.aborted, false, "Fallback request must receive a fresh un-aborted AbortSignal");
              return Response.json({
                sources: [{ feed_url: "https://example.org/fresh-fallback.xml" }],
                writers: [],
              });
            },
          };
        },
      },
    };
    const fallbackBudgetRes = await fetchDiscoverDirectoryAuthority(
      slowDisconnectEnv,
      fetch,
      new Date(),
      { timeoutMs: 60 }
    );
    assert.equal(fallbackBudgetRes.sources.length, 1);
    assert.equal(seenSignals.length, 2);
    assert.notEqual(seenSignals[0].signal, seenSignals[1].signal, "Fallback must allocate an independent AbortController");
  });

  it("enforces full Clerk session/delegation claim parity (sid, sts, act, sub bounds) before admitting, caching, or delegating X-ReaderPod-Api-User-Id", async (t) => {
    resetClerkJwksCacheForTests();
    resetProductAdmissionCacheForTests();
    setClerkJwtVerifierForTests(null);

    const keyPair = await crypto.subtle.generateKey(
      {
        name: "RSASSA-PKCS1-v1_5",
        modulusLength: 2048,
        publicExponent: new Uint8Array([1, 0, 1]),
        hash: "SHA-256",
      },
      true,
      ["sign", "verify"]
    );
    const pubJwk = await crypto.subtle.exportKey("jwk", keyPair.publicKey);
    const kid = "kid_claim_parity_01";
    const issuer = "https://clerk.getreaderpod.app";
    const jwksUrl = `${issuer}/.well-known/jwks.json`;
    const encodeB64Url = (obj) => Buffer.from(JSON.stringify(obj)).toString("base64url");
    const signClaims = async (claims) => {
      const headerB64 = encodeB64Url({ alg: "RS256", typ: "JWT", kid });
      const payloadB64 = encodeB64Url(claims);
      const sigBuf = await crypto.subtle.sign(
        "RSASSA-PKCS1-v1_5",
        keyPair.privateKey,
        new TextEncoder().encode(`${headerB64}.${payloadB64}`)
      );
      return `${headerB64}.${payloadB64}.${Buffer.from(sigBuf).toString("base64url")}`;
    };

    t.mock.method(globalThis, "fetch", async (input) => {
      const url = typeof input === "string" ? input : input.url;
      assert.equal(url, jwksUrl);
      return Response.json({
        keys: [{ kty: "RSA", use: "sig", alg: "RS256", kid, n: pubJwk.n, e: pubJwk.e }],
      });
    });

    const containerCalls = [];
    setContainerFetchForTests(async (req) => {
      containerCalls.push({
        path: new URL(req.url).pathname,
        apiUserId: req.headers.get("X-ReaderPod-Api-User-Id"),
        workerSecret: req.headers.get("X-Worker-Secret"),
      });
      if (new URL(req.url).pathname === PROOF_PATH) {
        return existingOwnerReceipt(req, req.headers.get("Authorization"));
      }
      return Response.json({ items: [] }, { status: 200 });
    });
    t.after(() => {
      resetClerkJwksCacheForTests();
      resetProductAdmissionCacheForTests();
      setContainerFetchForTests(null);
    });

    const assetKey = `${"f".repeat(64)}.png`;
    const pngBytes = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    const bucket = createMemoryR2([
      [`authors/avatars/${assetKey}`, { bytes: pngBytes, httpMetadata: { contentType: "image/png" } }],
    ]);
    const env = {
      CLERK_ISSUER: issuer,
      CLERK_JWKS_URL: jwksUrl,
      WORKER_SHARED_SECRET: "worker-secret-parity",
      CONTENT_BUCKET: bucket,
    };

    const nowSec = Math.floor(Date.now() / 1000);
    const base = {
      sub: "user_claim_parity_1",
      sid: "sess_claim_parity_1",
      iss: issuer,
      exp: nowSec + 300,
      nbf: nowSec - 10,
    };

    const invalidCases = [
      { label: "sts=pending", claims: { ...base, sts: "pending" } },
      { label: "sts=revoked", claims: { ...base, sts: "revoked" } },
      { label: "delegated act claim", claims: { ...base, act: { sub: "user_impersonator" } } },
      { label: "missing sid", claims: { sub: base.sub, iss: base.iss, exp: base.exp, nbf: base.nbf } },
      { label: "whitespace sid", claims: { ...base, sid: " sess_bad " } },
      { label: "sub > 128 chars", claims: { ...base, sub: "u".repeat(129) } },
      { label: "whitespace sub", claims: { ...base, sub: " user_bad " } },
    ];

    for (const tc of invalidCases) {
      const badJwt = await signClaims(tc.claims);
      // Direct Django proxy route: must reject with 401 and make 0 container calls!
      const proxyResp = await worker.fetch(
        new Request("https://api.getreaderpod.app/v1/library/items", {
          headers: { Authorization: `Bearer ${badJwt}` },
        }),
        env,
        { waitUntil() {} }
      );
      assert.equal(proxyResp.status, 401, `${tc.label} must fail closed 401 on direct Django proxy`);

      // Edge product route: must reject with 401 and make 0 container/R2 calls!
      const edgeResp = await worker.fetch(
        new Request(`https://api.getreaderpod.app/v1/authors/avatar/${assetKey}`, {
          headers: { Authorization: `Bearer ${badJwt}` },
        }),
        env,
        { waitUntil() {} }
      );
      assert.equal(edgeResp.status, 401, `${tc.label} must fail closed 401 on Edge product route`);
    }

    assert.equal(containerCalls.length, 0, "Invalid Clerk session/actor claims must NEVER reach Django or be delegated");

    // Control: valid active session (sub 1..128, sid 1..128, sts="active", no act) succeeds and delegates cleanly
    const validJwt = await signClaims({ ...base, sts: "active" });
    const okResp = await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/library/items", {
        headers: { Authorization: `Bearer ${validJwt}` },
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(okResp.status, 200);
    assert.equal(containerCalls.length, 1);
    assert.equal(containerCalls[0].path, "/v1/library/items");
    assert.equal(containerCalls[0].apiUserId, "user_claim_parity_1");
    assert.equal(containerCalls[0].workerSecret, "worker-secret-parity");
  });
});

describe("P0-3: RevenueCat V2 non-Pro DO SQLite tier caching, invalidation, and 0-quota R2 cache hits", () => {
  it("caches non-Pro V2 verdicts in DO SQLite for 120s, invalidates on refresh=1 / entitlements/sync / verified webhook, and fails closed 503 on RC outage when uncached", async (t) => {
    invalidateShortPaidTierCache();
    resetProductAdmissionCacheForTests();
    const subject = "user_rc_v2_cache_1";
    const ledger = makeSqliteQuotaNamespace(t);
    let rcTier = "free";
    let rcCalls = 0;
    let webhookAuthorized = false;

    t.mock.method(globalThis, "fetch", async (input) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      assert.equal(url.origin, "https://api.revenuecat.com");
      rcCalls += 1;
      if (rcTier === "error") return new Response("unavailable", { status: 503 });
      if (rcTier === "free") {
        return Response.json({ object: "list", next_page: null, items: [] });
      }
      return Response.json({
        object: "list",
        next_page: null,
        items: [
          {
            environment: "production",
            gives_access: true,
            status: "active",
            ends_at: Date.now() + 3600_000,
            entitlements: { items: [{ lookup_key: rcTier }] },
          },
        ],
      });
    });

    setClerkJwtVerifierForTests(async (token) =>
      token === subject ? { ok: true, sub: subject } : { ok: false, reason: "invalid" }
    );
    setContainerFetchForTests(async (req) => {
      const path = new URL(req.url).pathname;
      if (path === PROOF_PATH) return existingOwnerReceipt(req, `Bearer ${subject}`);
      if (path === "/v1/sync/billing/webhooks/revenuecat") {
        return webhookAuthorized
          ? Response.json({ ok: true }, { status: 200 })
          : Response.json({ error_code: "invalid_webhook_auth" }, { status: 401 });
      }
      return Response.json({ ok: true }, { status: 200 });
    });
    t.after(() => {
      invalidateShortPaidTierCache();
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    });

    const env = {
      USER_QUOTA_LEDGER: ledger,
      REVENUECAT_DJANGO_MEMBERSHIP_ENABLED: "true",
      REVENUECAT_DJANGO_READ_ONLY_API_KEY: "rc_v2_ro_key",
      WORKER_SHARED_SECRET: "worker-secret-p03",
    };
    const send = (method, path, body, auth = true) =>
      worker.fetch(
        new Request(`https://api.getreaderpod.app${path}`, {
          method,
          headers: {
            ...(auth ? { Authorization: `Bearer ${subject}` } : {}),
            ...(body ? { "Content-Type": "application/json" } : {}),
          },
          ...(body ? { body: JSON.stringify(body) } : {}),
        }),
        env,
        { waitUntil() {} }
      );

    // 1. Cold /v1/quota/me -> calls RC V2 once, caches "free" in DO SQLite (120s)
    const q1 = await send("GET", "/v1/quota/me");
    assert.equal(q1.status, 200);
    assert.equal((await q1.json()).paid_tier, "free");
    assert.equal(rcCalls, 1);

    // Clear isolate cache ONLY (simulating a different Worker isolate/PoP!) -> DO SQLite cache still hits!
    invalidateShortPaidTierCache();
    const q2 = await send("GET", "/v1/quota/me");
    assert.equal(q2.status, 200);
    assert.equal((await q2.json()).paid_tier, "free");
    assert.equal(rcCalls, 1, "Non-Pro verdict must hit DO SQLite tier cache across isolates");

    // 2. Unauthenticated RevenueCat webhook (Django 401) MUST NOT bust DO tier cache
    webhookAuthorized = false;
    const badWebhook = await send(
      "POST",
      "/v1/sync/billing/webhooks/revenuecat",
      { event: { app_user_id: subject } },
      false
    );
    assert.equal(badWebhook.status, 401);
    invalidateShortPaidTierCache();
    assert.equal((await (await send("GET", "/v1/quota/me")).json()).paid_tier, "free");
    assert.equal(rcCalls, 1, "Unauthenticated webhook must not invalidate DO tier cache");

    // 3. Verified RevenueCat webhook (Django 200) immediately invalidates DO SQLite tier cache!
    rcTier = "plus";
    webhookAuthorized = true;
    const goodWebhook = await send(
      "POST",
      "/v1/sync/billing/webhooks/revenuecat",
      { event: { app_user_id: subject } },
      false
    );
    assert.equal(goodWebhook.status, 200);
    const qAfterWebhook = await send("GET", "/v1/quota/me");
    assert.equal(qAfterWebhook.status, 200);
    assert.equal((await qAfterWebhook.json()).paid_tier, "plus");
    assert.equal(rcCalls, 2, "Verified webhook must immediately bust DO SQLite tier cache");

    // 4. POST /v1/sync/entitlements/sync immediately invalidates DO SQLite tier cache -> Pro visible immediately
    rcTier = "pro";
    assert.equal((await send("POST", "/v1/sync/entitlements/sync", {})).status, 200);
    const rcAfterSync = rcCalls;
    const qAfterSync = await send("GET", "/v1/quota/me");
    assert.equal(qAfterSync.status, 200);
    assert.equal((await qAfterSync.json()).effective_tier, "pro");
    assert.equal(rcCalls, rcAfterSync + 1);

    // 5. GET /v1/quota/me?refresh=1 busts even cached Pro -> sees downgrade / live RC outage (503 fail-closed)
    const freshSubject = "user_rc_v2_outage_1";
    setClerkJwtVerifierForTests(async (token) =>
      token === freshSubject ? { ok: true, sub: freshSubject } : { ok: false, reason: "invalid" }
    );
    setContainerFetchForTests(async (req) => {
      if (new URL(req.url).pathname === PROOF_PATH) return existingOwnerReceipt(req, `Bearer ${freshSubject}`);
      return Response.json({ ok: true });
    });
    rcTier = "error";
    const outageResp = await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/quota/me", {
        headers: { Authorization: `Bearer ${freshSubject}` },
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(outageResp.status, 503);
    assert.equal((await outageResp.json()).code, "MEMBERSHIP_UNAVAILABLE");
  });

  it("checks R2 cache BEFORE enforceEdgeUserQuota on translation/summary/HN routes (0 quota charge, 0 RevenueCat calls on HIT; 401 fail-closed when unauthenticated)", async (t) => {
    invalidateShortPaidTierCache();
    resetProductAdmissionCacheForTests();
    const subject = "user_r2_hit_zero_quota";
    const ledger = makeSqliteQuotaNamespace(t);
    const model = normalizeAIGatewayModelId(undefined);

    // Seed R2 cache for:
    // 1. Translation block (shared by /v1/translations/blocks and /v1/translations/blocks/stream)
    const blockText = "Cloudflare Workers execute JavaScript at the edge.";
    const { v2Key: translationKey } = await computeTranslationCacheKeys({
      targetLang: "zh-Hans",
      text: blockText,
      contentFormat: "plain",
      model,
    });

    // 2. Folio Summary (/v1/ai/coreader/summary and /v1/co-reader/co-reader/summary)
    const summaryPrompt =
      "Article Title: Edge Caching\n" +
      "<article_blocks>\n[b1] Edge caching eliminates redundant origin round trips.\n</article_blocks>\n" +
      "Task: Produce the structured article brief requested by the system instructions.";
    const summaryHash = await sha256Hex(
      JSON.stringify([FOLIO_SUMMARY_PROMPT_VERSION, model, "en", summaryPrompt])
    );
    const summaryKey = `cache/summaries/v2/en/${summaryHash}.json`;

    // 3. HN Digest (/v1/hn/digest)
    const hnId = 424242;
    const hnDigestKey = `cache/hn/v1/digest-${hnId}-zh-Hans-${HN_DIGEST_PROMPT_VERSION}.json`;

    // 4. HN Translate Comments (/v1/hn/translate-comments)
    const hnTransKey = `cache/hn/v1/translations-${hnId}-zh-Hans.json`;

    const nowIso = new Date().toISOString();
    const bucket = createMemoryR2([
      [
        translationKey,
        {
          text: JSON.stringify({
            translated_text: "Cloudflare Workers 在边缘节点执行 JavaScript。",
            target_lang: "zh-Hans",
            prompt_version: TRANSLATION_PROMPT_VERSION,
            provider_model: model,
            content_format: "plain",
          }),
        },
      ],
      [
        summaryKey,
        {
          text: JSON.stringify({
            provider_model: model,
            answer_markdown:
              "- Edge caching removes redundant work across readers.\n" +
              "- Latency drops sharply when R2 serves warm hits directly.\n" +
              "- Quota metering skips zero-cost R2 cache hits cleanly.\n" +
              "- Authenticated users get immediate cached briefs without billing.",
            citations: [{ locator_id: "b1" }],
            cached_at: nowIso,
          }),
        },
      ],
      [
        hnDigestKey,
        {
          text: JSON.stringify({
            cached_at: nowIso,
            digest: {
              hn_id: hnId,
              target_lang: "zh-Hans",
              overview: "社区高度认可边缘缓存架构。",
              consensus: ["减少冗余网络往返"],
              debates: [],
              notable_insights: [],
              provider_model: model,
              prompt_version: HN_DIGEST_PROMPT_VERSION,
              generated_at: nowIso,
            },
          }),
        },
      ],
      [
        hnTransKey,
        {
          text: JSON.stringify({
            hn_id: hnId,
            target_lang: "zh-Hans",
            prompt_version: HN_COMMENT_TRANSLATION_PROMPT_VERSION,
            updated_at: nowIso,
            translations: { "1001": "这个优化非常扎实。" },
          }),
        },
      ],
    ]);

    let rcOrAiCalls = 0;
    t.mock.method(globalThis, "fetch", async () => {
      rcOrAiCalls += 1;
      throw new Error("100% R2 cache hits must make ZERO RevenueCat or AI Gateway HTTP calls!");
    });
    setClerkJwtVerifierForTests(async (token) =>
      token === subject ? { ok: true, sub: subject } : { ok: false, reason: "invalid" }
    );
    setContainerFetchForTests(async (req) => {
      if (new URL(req.url).pathname === PROOF_PATH) {
        return existingOwnerReceipt(req, `Bearer ${subject}`);
      }
      throw new Error(`Unexpected container call: ${req.url}`);
    });
    t.after(() => {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    });

    const env = {
      CONTENT_BUCKET: bucket,
      USER_QUOTA_LEDGER: ledger,
      REVENUECAT_DJANGO_MEMBERSHIP_ENABLED: "true",
      REVENUECAT_DJANGO_READ_ONLY_API_KEY: "rc_v2_ro_key",
      WORKER_SHARED_SECRET: "worker-secret-r2hit",
    };

    const routes = [
      {
        path: "/v1/translations/blocks",
        body: { target_lang: "zh-Hans", blocks: [{ locator_id: "b1", text: blockText }] },
      },
      {
        path: "/v1/translations/blocks/stream",
        body: { target_lang: "zh-Hans", blocks: [{ locator_id: "b1", text: blockText }] },
      },
      {
        path: "/v1/ai/coreader/summary",
        body: {
          article_title: "Edge Caching",
          response_language: "en",
          blocks: [{ locator_id: "b1", plain_text: "Edge caching eliminates redundant origin round trips." }],
        },
      },
      {
        path: "/v1/co-reader/co-reader/summary",
        body: {
          article_title: "Edge Caching",
          response_language: "en",
          blocks: [{ locator_id: "b1", plain_text: "Edge caching eliminates redundant origin round trips." }],
        },
      },
      {
        path: "/v1/hn/digest",
        body: { hn_id: hnId, target_lang: "zh-Hans" },
      },
      {
        path: "/v1/hn/translate-comments",
        body: { hn_id: hnId, target_lang: "zh-Hans", comment_ids: [1001] },
      },
    ];

    for (const route of routes) {
      // Unauthenticated MUST still be rejected fail-closed (401) before touching R2!
      const getsBeforeUnauth = bucket.stats.getCalls;
      const unauth = await worker.fetch(
        new Request(`https://api.getreaderpod.app${route.path}`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(route.body),
        }),
        env,
        { waitUntil() {} }
      );
      assert.equal(unauth.status, 401, `Unauthenticated ${route.path} must fail closed with 401`);
      assert.equal(bucket.stats.getCalls, getsBeforeUnauth, `Unauthenticated ${route.path} must not read R2`);

      // Authenticated 100% R2 HIT -> 200, X-ReaderPod-Cache: HIT, 0 RevenueCat calls, 0 DO reservations!
      const resp = await worker.fetch(
        new Request(`https://api.getreaderpod.app${route.path}`, {
          method: "POST",
          headers: {
            Authorization: `Bearer ${subject}`,
            "Content-Type": "application/json",
          },
          body: JSON.stringify(route.body),
        }),
        env,
        { waitUntil() {} }
      );
      assert.equal(resp.status, 200, `${route.path} should return 200 on R2 hit`);
      assert.equal(resp.headers.get("X-ReaderPod-Cache"), "HIT", `${route.path} must report HIT`);
      await resp.text();
    }

    assert.equal(rcOrAiCalls, 0, "100% R2 cache hits across all 6 routes must trigger 0 RevenueCat/AI calls");
    assert.equal(
      ledger.instances.size,
      0,
      "100% R2 cache hits must not touch or charge the UserQuotaLedgerDO"
    );
  });
});

describe("P2-1 & P2-2: JWT CryptoKey cache, deduped verifyOptionalEdgeAuth, and R2 HEAD / 304", () => {
  it("caches imported CryptoKey per kid across repeated verifyClerkJWT calls", async (t) => {
    resetClerkJwksCacheForTests();
    setClerkJwtVerifierForTests(null);

    const keyPair = await crypto.subtle.generateKey(
      {
        name: "RSASSA-PKCS1-v1_5",
        modulusLength: 2048,
        publicExponent: new Uint8Array([1, 0, 1]),
        hash: "SHA-256",
      },
      true,
      ["sign", "verify"]
    );
    const pubJwk = await crypto.subtle.exportKey("jwk", keyPair.publicKey);
    const kid = "kid_perf_cache_01";
    const issuer = "https://clerk.getreaderpod.app";
    const jwksUrl = `${issuer}/.well-known/jwks.json`;

    const encodeB64Url = (obj) =>
      Buffer.from(JSON.stringify(obj)).toString("base64url");
    const nowSec = Math.floor(Date.now() / 1000);
    const headerB64 = encodeB64Url({ alg: "RS256", typ: "JWT", kid });
    const payloadB64 = encodeB64Url({
      sub: "user_cryptokey_cache_1",
      sid: "sess_cryptokey_cache_1",
      iss: issuer,
      exp: nowSec + 300,
      nbf: nowSec - 10,
    });
    const sigBuf = await crypto.subtle.sign(
      "RSASSA-PKCS1-v1_5",
      keyPair.privateKey,
      new TextEncoder().encode(`${headerB64}.${payloadB64}`)
    );
    const jwt = `${headerB64}.${payloadB64}.${Buffer.from(sigBuf).toString("base64url")}`;

    let jwksFetches = 0;
    t.mock.method(globalThis, "fetch", async (input) => {
      const url = typeof input === "string" ? input : input.url;
      assert.equal(url, jwksUrl);
      jwksFetches += 1;
      return Response.json({
        keys: [{ kty: "RSA", use: "sig", alg: "RS256", kid, n: pubJwk.n, e: pubJwk.e }],
      });
    });

    const originalImportKey = crypto.subtle.importKey.bind(crypto.subtle);
    let importKeyCalls = 0;
    t.mock.method(crypto.subtle, "importKey", (...args) => {
      importKeyCalls += 1;
      return originalImportKey(...args);
    });

    t.after(() => resetClerkJwksCacheForTests());

    const env = { CLERK_ISSUER: issuer, CLERK_JWKS_URL: jwksUrl };
    const r1 = await verifyClerkJWT(jwt, env);
    const r2 = await verifyClerkJWT(jwt, env);
    const r3 = await verifyClerkJWT(jwt, env);
    assert.equal(r1.ok, true);
    assert.equal(r2.ok, true);
    assert.equal(r3.ok, true);
    assert.equal(r1.sub, "user_cryptokey_cache_1");
    assert.equal(jwksFetches, 1, "JWKS must be fetched once within TTL");
    assert.equal(importKeyCalls, 1, "crypto.subtle.importKey must be cached per kid and called only once");
  });

  it("verifies Clerk JWT only once per signed request (dedupes verifyOptionalEdgeAuth)", async (t) => {
    resetProductAdmissionCacheForTests();
    const subject = "user_dedup_auth_1";
    let jwtVerifyCalls = 0;
    setClerkJwtVerifierForTests(async (token) => {
      jwtVerifyCalls += 1;
      return token === subject ? { ok: true, sub: subject } : { ok: false, reason: "invalid" };
    });
    setContainerFetchForTests(async (req) => {
      if (new URL(req.url).pathname === PROOF_PATH) {
        return existingOwnerReceipt(req, `Bearer ${subject}`);
      }
      return Response.json({ items: [] }, { status: 200 });
    });
    t.after(() => {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    });

    const env = { WORKER_SHARED_SECRET: "worker-secret-dedup" };
    const resp = await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/library/items", {
        headers: { Authorization: `Bearer ${subject}` },
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(resp.status, 200);
    assert.equal(jwtVerifyCalls, 1, "Signed route must verify Clerk JWT once, never twice");
  });

  it("uses bucket.head() for HEAD and returns 304 Not Modified for If-None-Match on avatar and publisher assets", async (t) => {
    resetProductAdmissionCacheForTests();
    const avatarKey = `${"c".repeat(64)}.png`;
    const svgKey = `${"d".repeat(64)}.svg`;
    const pngBytes = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    const svgBytes = new TextEncoder().encode('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"></svg>');
    const bucket = createMemoryR2([
      [`authors/avatars/${avatarKey}`, { bytes: pngBytes, httpMetadata: { contentType: "image/png" } }],
      [`publishers/assets/${svgKey}`, { bytes: svgBytes, httpMetadata: { contentType: "image/svg+xml; charset=utf-8" } }],
    ]);

    // 1. Author avatar HEAD -> uses bucket.head() (0 bucket.get() calls)
    const avatarHead = await handleAuthorAvatarServe(
      new Request(`https://api.getreaderpod.app/v1/authors/avatar/${avatarKey}`, { method: "HEAD" }),
      avatarKey,
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(avatarHead.status, 200);
    assert.equal(avatarHead.headers.get("ETag"), `"${avatarKey}"`);
    assert.equal(avatarHead.headers.get("Content-Length"), String(pngBytes.byteLength));
    assert.equal(bucket.stats.headCalls, 1);
    assert.equal(bucket.stats.getCalls, 0, "HEAD must use bucket.head(), never bucket.get()");

    // 2. Author avatar GET with matching If-None-Match (exact and weak) -> 304 via bucket.head()
    const avatar304 = await handleAuthorAvatarServe(
      new Request(`https://api.getreaderpod.app/v1/authors/avatar/${avatarKey}`, {
        headers: { "If-None-Match": `W/"${avatarKey}"` },
      }),
      avatarKey,
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(avatar304.status, 304);
    assert.equal(avatar304.headers.get("ETag"), `"${avatarKey}"`);
    assert.equal(await avatar304.text(), "");
    assert.equal(bucket.stats.headCalls, 2);
    assert.equal(bucket.stats.getCalls, 0);

    // 3. Publisher SVG HEAD & If-None-Match 304 -> preserves SVG sandbox CSP and uses bucket.head()
    const pubHead = await handlePublisherAssetServe(
      new Request(`https://api.getreaderpod.app/v1/publishers/asset/${svgKey}`, { method: "HEAD" }),
      svgKey,
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(pubHead.status, 200);
    assert.ok(pubHead.headers.get("Content-Security-Policy")?.includes("sandbox"));
    assert.equal(bucket.stats.headCalls, 3);
    assert.equal(bucket.stats.getCalls, 0);

    const pub304 = await handlePublisherAssetServe(
      new Request(`https://api.getreaderpod.app/v1/publishers/asset/${svgKey}`, {
        headers: { "If-None-Match": `"other", "${svgKey}"` },
      }),
      svgKey,
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(pub304.status, 304);
    assert.equal(pub304.headers.get("ETag"), `"${svgKey}"`);
    assert.ok(pub304.headers.get("Content-Security-Policy")?.includes("sandbox"));
    assert.equal(bucket.stats.headCalls, 4);
    assert.equal(bucket.stats.getCalls, 0);

    // 4. Through worker.fetch: 304 on signed artwork route preserves private max-age/immutable Cache-Control!
    const subject = "user_304_artwork_1";
    setClerkJwtVerifierForTests(async (tok) =>
      tok === subject ? { ok: true, sub: subject } : { ok: false, reason: "invalid" }
    );
    setContainerFetchForTests(async (req) => {
      if (new URL(req.url).pathname === PROOF_PATH) return existingOwnerReceipt(req, `Bearer ${subject}`);
      throw new Error(`Unexpected container call: ${req.url}`);
    });
    t.after(() => {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    });
    const signed304 = await worker.fetch(
      new Request(`https://api.getreaderpod.app/v1/publishers/asset/${svgKey}`, {
        headers: {
          Authorization: `Bearer ${subject}`,
          "If-None-Match": `"${svgKey}"`,
        },
      }),
      { CONTENT_BUCKET: bucket },
      { waitUntil() {} }
    );
    assert.equal(signed304.status, 304);
    assert.match(signed304.headers.get("Cache-Control") || "", /^private, max-age=\d+, immutable$/);
    assert.equal(signed304.headers.get("Vary"), "Authorization");

    // 5. Missing key with If-None-Match still returns 404 (never falsely 304)
    const missingKey = `${"e".repeat(64)}.png`;
    const missing304 = await handleAuthorAvatarServe(
      new Request(`https://api.getreaderpod.app/v1/authors/avatar/${missingKey}`, {
        headers: { "If-None-Match": `"${missingKey}"` },
      }),
      missingKey,
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(missing304.status, 404);
  });
});

describe("P1-7: extract.ts DOM reuse preserves exact raw_img_count and extraction output", () => {
  it("counts editorial images accurately from origDoc without counting noise-container images or mutating metadata", async () => {
    const html = `<!doctype html>
      <html lang="en">
        <head>
          <title>DOM Reuse Verification Essay</title>
          <meta name="author" content="Ada Lovelace">
          <meta property="og:site_name" content="Analytical Notes">
          <meta name="theme-color" content="#1e40af">
        </head>
        <body>
          <nav><img src="https://example.org/nav-logo.png" width="400" height="300"></nav>
          <aside><img src="https://example.org/sidebar-ad.jpg" width="600" height="400"></aside>
          <article>
            <h1>DOM Reuse Verification Essay</h1>
            <p>First substantial editorial paragraph discussing how reusing an already-parsed linkedom Document avoids redundant full-HTML parsing passes while maintaining deterministic extraction fidelity across articles.</p>
            <figure>
              <img src="https://example.org/editorial-diagram-1.png" width="1200" height="800" alt="Architecture diagram">
              <figcaption>Figure 1: Single-pass DOM parsing flow.</figcaption>
            </figure>
            <p>Second substantial editorial paragraph explaining that image counts, theme colors, author metadata, and canonical Markdown blocks remain identical after removing redundant HTML parses.</p>
          </article>
          <footer><img src="https://example.org/footer-badge.png" width="500" height="300"></footer>
        </body>
      </html>`;

    const extracted = await extractArticleFromHtml(html, "https://example.org/essays/dom-reuse");
    assert.equal(extracted.title, "DOM Reuse Verification Essay");
    assert.deepEqual(extracted.authors, ["Ada Lovelace"]);
    assert.equal(extracted.site_name, "Analytical Notes");
    assert.equal(extracted.theme_color, "#1e40af");
    assert.equal(extracted.quality_signals.raw_img_count, 1, "Noise nav/aside/footer images must be excluded");
    assert.equal(extracted.quality_signals.extracted_image_count, 1);

    // Also verify extractOriginMetadataFromHtml without </head> tag (single parseHTML path)
    const headlessHtml = `<html><meta property="og:title" content="Headless Essay"><article><h1>Headless Essay</h1><p>Body prose here for verification.</p></article></html>`;
    const meta = extractOriginMetadataFromHtml(headlessHtml, "https://example.org/essays/headless");
    assert.equal(meta.title, "Headless Essay");
  });
});

describe("Catalog sync & author-arrivals container pool distribution and DB connection budget", () => {
  it("distributes reading-catalog and discover-catalog-sync calls across DJANGO_INTERACTIVE_POOL with capacity fallback and respects staging single-instance pinning", async (t) => {
    const repoRoot = path.resolve(path.dirname(new URL(import.meta.url).pathname), "../../..");
    // Whole-family static guard: across all infra/workers/*.ts and infra/workflows/*.ts,
    // no production caller may hardcode getContainer(..., "primary") directly (only the
    // explicit nativeReleaseFetch probe on index.ts is allowlisted).
    for (const dir of ["infra/workers", "infra/workflows"]) {
      for (const entry of fs.readdirSync(path.join(repoRoot, dir))) {
        if (!entry.endsWith(".ts")) continue;
        const rel = `${dir}/${entry}`;
        const src = fs.readFileSync(path.join(repoRoot, rel), "utf8");
        const matches = [...src.matchAll(/\bgetContainer\s*\([^,]+,\s*["']primary["']\s*\)[^\n]*/g)].map(
          (m) => m[0]
        );
        if (rel === "infra/workers/index.ts") {
          assert.equal(matches.length, 1, "Only nativeReleaseFetch may pin primary directly in index.ts");
          assert.match(matches[0], /\.nativeReleaseFetch\(/);
        } else {
          assert.equal(
            matches.length,
            0,
            `${rel} must never hardcode the single "primary" container instance: ${matches.join(", ")}`
          );
        }
      }
    }

    // Gunicorn default thread count * prod max_instances must stay strictly below PlanetScale max_connections (25)
    const entrypoint = fs.readFileSync(path.join(repoRoot, "infra/containers/entrypoint.sh"), "utf8");
    const threadMatch = entrypoint.match(/--threads "\$\{GUNICORN_THREADS:-(\d+)\}"/);
    assert.ok(threadMatch, "entrypoint.sh must configure default GUNICORN_THREADS");
    const defaultThreads = Number(threadMatch[1]);
    const prodWrangler = JSON.parse(
      fs
        .readFileSync(path.join(repoRoot, "infra/wrangler.jsonc"), "utf8")
        .replace(/\/\*[\s\S]*?\*\//g, "")
        .replace(/^\s*\/\/.*$/gm, "")
    );
    const prodMax = prodWrangler.containers.find((c) => c.class_name === "DjangoBackendContainer")?.max_instances;
    assert.ok(
      defaultThreads * prodMax <= 20,
      `defaultThreads (${defaultThreads}) * prodMax (${prodMax}) = ${defaultThreads * prodMax} must leave Postgres connection headroom below 25`
    );

    resetWorkflowDjangoContainerPoolCursorForTests();
    t.after(() => resetWorkflowDjangoContainerPoolCursorForTests());

    const calls = [];
    const env = {
      WORKER_SHARED_SECRET: "worker-secret-pool",
      DJANGO_BACKEND: {
        __getContainer(instanceName) {
          return {
            async fetch(req) {
              const pathname = new URL(req.url).pathname;
              const bodyText = req.method === "POST" ? await req.text() : "";
              calls.push({ instanceName, method: req.method, pathname, bodyText });
              // Simulate capacity 500 on replica-1 for POST author-arrivals to prove fallback with intact JSON body
              if (instanceName === "replica-1" && pathname.endsWith("/author-arrivals")) {
                return new Response(
                  "Failed to start container: Maximum number of running container instances exceeded.",
                  { status: 500 }
                );
              }
              if (pathname.endsWith("/operating-policy")) {
                return Response.json(
                  DEFAULT_DISCOVER_OPERATING_POLICY,
                  { headers: { "Cache-Control": "private, no-store" } }
                );
              }
              if (pathname.endsWith("/source-directory")) {
                return Response.json({ ok: true, sources: [] });
              }
              if (pathname.endsWith("/upsert-batch")) {
                return Response.json({
                  ok: true,
                  sync_key: "pool-sync-1",
                  run_date: "2026-12-24",
                  skipped_items: 0,
                  items_upserted: 0,
                  blocked_items: 0,
                });
              }
              if (pathname.endsWith("/signals")) {
                return Response.json({ accepted: true });
              }
              return Response.json({ accepted: 1, skipped: 0 });
            },
          };
        },
      },
    };

    const r1 = await postReadingCatalog(env, "author-arrivals", { a: 1 });
    assert.equal(r1.status, 200);
    const r2 = await postReadingCatalog(env, "author-arrivals", { a: 2 });
    assert.equal(r2.status, 200);
    const r3 = await postReadingCatalog(env, "author-arrivals", { a: 3 });
    assert.equal(r3.status, 200);
    await fetchDiscoverCatalogSourceDirectory(env);
    await fetchDiscoverOperatingPolicy(env);
    await postBatchToDjango(env, { sync_key: "pool-sync-1", run_date: "2026-12-24", run: {}, items: [] });
    await handleDiscoverUserSignalQueue(
      [
        {
          id: "sig-1",
          timestamp: new Date("2026-12-24T00:00:00Z"),
          attempts: 1,
          body: {
            kind: "discover_user_signal",
            api_user_id: "user_1",
            item_url: "https://example.org/essay-1",
            signal: "dismiss",
            queued_at: "2026-12-24T00:00:00Z",
          },
          ack() {},
          retry() {},
        },
      ],
      env
    );

    assert.deepEqual(
      calls.map((c) => [c.instanceName, c.pathname]),
      [
        ["primary", "/v1/discover/catalog/author-arrivals"],
        ["replica-1", "/v1/discover/catalog/author-arrivals"],
        ["primary", "/v1/discover/catalog/author-arrivals"], // capacity fallback preserved body & succeeded
        ["replica-2", "/v1/discover/catalog/author-arrivals"],
        ["primary", "/v1/discover/catalog/source-directory"],
        ["replica-1", "/v1/discover/catalog/operating-policy"],
        ["replica-2", "/v1/discover/catalog/upsert-batch"],
        ["primary", "/v1/discover/signals"],
      ]
    );
    assert.equal(calls[2].bodyText, JSON.stringify({ a: 2 }));

    // Staging (max_instances: 1) must keep every call pinned to "primary"
    const stagingCalls = [];
    const stagingEnv = {
      ...env,
      READERPOD_ENVIRONMENT: "staging",
      DJANGO_BACKEND: {
        __getContainer(instanceName) {
          return {
            async fetch(req) {
              stagingCalls.push(instanceName);
              if (new URL(req.url).pathname.endsWith("/upsert-batch")) {
                return Response.json({
                  ok: true,
                  sync_key: "pool-sync-1",
                  run_date: "2026-12-24",
                  skipped_items: 0,
                  items_upserted: 0,
                  blocked_items: 0,
                });
              }
              return Response.json({ accepted: 1, skipped: 0 });
            },
          };
        },
      },
    };
    await postReadingCatalog(stagingEnv, "author-arrivals", { s: 1 });
    await postBatchToDjango(stagingEnv, { sync_key: "pool-sync-1", run_date: "2026-12-24", run: {}, items: [] });
    assert.deepEqual(stagingCalls, ["primary", "primary"]);
  });

  it("recovers idempotent POST container proxy disconnects across pool instances and bounds readerpod-import-jobs consumer concurrency", async (t) => {
    resetWorkflowDjangoContainerPoolCursorForTests();
    const attemptLog = [];
    const seenSignals = [];
    const syncTimers = [];
    const origSetTimeout = globalThis.setTimeout;
    const origClearTimeout = globalThis.clearTimeout;
    const activeSyncHandles = new Set();
    const timerMock = t.mock.method(globalThis, "setTimeout", (cb, ms, ...args) => {
      const handle = origSetTimeout(cb, ms, ...args);
      if (ms === 300_000) {
        syncTimers.push({ handle, cb });
        activeSyncHandles.add(handle);
      }
      return handle;
    });
    const clearMock = t.mock.method(globalThis, "clearTimeout", (handle) => {
      activeSyncHandles.delete(handle);
      return origClearTimeout(handle);
    });
    const idempotentEnv = {
      WORKER_SHARED_SECRET: "worker-secret-idempotent-proxy",
      DJANGO_BACKEND: {
        __getContainer(instanceName) {
          return {
            async fetch(req) {
              const pathname = new URL(req.url).pathname;
              const bodyText = await req.text();
              attemptLog.push({ instanceName, pathname, bodyLen: bodyText.length });
              seenSignals.push(req.signal);
              if (instanceName === "primary") {
                return new Response("Container suddenly disconnected, try again", { status: 500 });
              }
              if (pathname.endsWith("/upsert-batch")) {
                return Response.json({
                  ok: true,
                  sync_key: "sync-proxy-retry-1",
                  run_date: "2027-01-02",
                  skipped_items: 0,
                  items_upserted: 0,
                  blocked_items: 0,
                });
              }
              return Response.json({ items: [], scanned: 0, next_cursor: "" });
            },
          };
        },
      },
    };

    try {
      const batchOutcome = await postBatchToDjango(idempotentEnv, {
        sync_key: "sync-proxy-retry-1",
        run_date: "2027-01-02",
        run: {},
        items: [],
      });
      assert.equal(batchOutcome, "replicated");
      assert.equal(syncTimers.length, 2, "Expected fresh per-attempt timeout timer on failover");
      assert.equal(activeSyncHandles.size, 0, "Expected all per-attempt timers cleared cleanly");
      syncTimers[0].cb();
      assert.equal(seenSignals[0].aborted, true);
      assert.equal(seenSignals[1].aborted, false, "Attempt 1 timeout must not abort Attempt 2 signal");

      resetWorkflowDjangoContainerPoolCursorForTests();
      const readingResp = await postReadingCatalog(idempotentEnv, "reading-candidates", {
        lane: "recent",
        cursor: "",
        limit: 5,
      });
      assert.equal(readingResp.status, 200);
      assert.deepEqual(
        attemptLog.map((c) => [c.instanceName, c.pathname]),
        [
          ["primary", "/v1/discover/catalog/upsert-batch"],
          ["replica-1", "/v1/discover/catalog/upsert-batch"],
          ["primary", "/v1/discover/catalog/reading-candidates"],
          ["replica-1", "/v1/discover/catalog/reading-candidates"],
        ]
      );
      assert.notEqual(seenSignals[0], seenSignals[1]);
      assert.notEqual(seenSignals[2], seenSignals[3]);
      assert.equal(seenSignals[2].aborted, false);
      assert.equal(seenSignals[3].aborted, false);
      assert.equal(attemptLog[0].bodyLen, attemptLog[1].bodyLen);
    } finally {
      timerMock.mock.restore();
      clearMock.mock.restore();
    }

    // Non-500-proxy JSON 500 from Django must still fail closed rather than silently succeeding
    resetWorkflowDjangoContainerPoolCursorForTests();
    const json500Env = {
      WORKER_SHARED_SECRET: "worker-secret-json-500",
      DJANGO_BACKEND: {
        __getContainer() {
          return {
            async fetch() {
              return Response.json({ detail: "Internal Server Error" }, { status: 500 });
            },
          };
        },
      },
    };
    await assert.rejects(
      () => postBatchToDjango(json500Env, { sync_key: "s1", run_date: "2027-01-02", run: {}, items: [] }),
      /django_catalog_sync_http_500/
    );

    // Queue consumer configuration must bound batch size & max_concurrency to prevent 128 MB isolate OOM spikes
    const wranglerRaw = fs.readFileSync(path.resolve(import.meta.dirname, "../../wrangler.jsonc"), "utf8");
    const wranglerParsed = JSON.parse(wranglerRaw.replace(/^\s*\/\/.*$/gm, ""));
    const importConsumer = wranglerParsed?.queues?.consumers?.find((c) => c.queue === "readerpod-import-jobs");
    assert.ok(importConsumer, "readerpod-import-jobs consumer must exist in infra/wrangler.jsonc");
    assert.ok(
      Number.isInteger(importConsumer.max_batch_size) && importConsumer.max_batch_size <= 4,
      `Expected bounded readerpod-import-jobs max_batch_size <= 4, got ${importConsumer.max_batch_size}`
    );
    assert.ok(
      Number.isInteger(importConsumer.max_concurrency) &&
        importConsumer.max_concurrency >= 1 &&
        importConsumer.max_concurrency <= 4,
      `Expected explicit bounded readerpod-import-jobs max_concurrency in [1..4], got ${importConsumer.max_concurrency}`
    );
  });
});
