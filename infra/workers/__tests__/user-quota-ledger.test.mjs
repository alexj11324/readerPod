import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  DEFAULT_TIER_QUOTA_POLICIES,
  STALE_RESERVATION_TTL_MS,
  UserQuotaLedgerCore,
  estimateQuotaCostMicroUsd,
  utf8ByteLength,
} from "../user-quota-do.ts";
import { handleCachedTtsSynthesize } from "../index.ts";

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
  getCachedPaidTier(nowMs) {
    if (!this.cachedTier || this.cachedTier.expiresAtMs <= nowMs) return null;
    return this.cachedTier.tier;
  }
  setCachedPaidTier(tier, expiresAtMs) {
    this.cachedTier = { tier, expiresAtMs };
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

function makeMockQuotaNamespace(storeByName = new Map()) {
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
          if (path === "/reserve") {
            return Response.json(core.reserve(body), { status: 200 });
          }
          if (path === "/reconcile") {
            return Response.json({ updated: core.reconcile(body) }, { status: 200 });
          }
          if (path === "/status") {
            return Response.json(core.status(body), { status: 200 });
          }
          if (path === "/tier-cache/get") {
            return Response.json({ paidTier: store.getCachedPaidTier(body.nowMs ?? Date.now()) }, { status: 200 });
          }
          if (path === "/tier-cache/set") {
            store.setCachedPaidTier(body.paidTier, (body.nowMs ?? Date.now()) + (body.ttlMs ?? 300_000));
            return Response.json({ ok: true }, { status: 200 });
          }
          return Response.json({ error: "not_found" }, { status: 404 });
        },
      };
    },
  };
}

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

    // Plus -> Fish Audio frontier TTS: blocked with 402 FRONTIER_TTS_REQUIRES_PRO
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
    assert.equal(fish.code, "FRONTIER_TTS_REQUIRES_PRO");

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

    // Second call same day pushes past $0.60 daily trial cap -> 429 QUOTA_EXCEEDED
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
    assert.equal(res2.code, "QUOTA_EXCEEDED");
    assert.ok((res2.retryAfterSeconds ?? 0) >= 60);

    // Day 7 + 1ms: trial permanently expired -> reverts to free -> frontier TTS blocked with 402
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
    assert.equal(expired.status, 402);
    assert.equal(expired.code, "FRONTIER_TTS_REQUIRES_PRO");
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

    // Day 5 in same UTC month: even a tiny Gemini or MiMo call is blocked by unified $6.00 monthly cap
    const blocked = core.reserve({
      skuId: "xiaomi_mimo:mimo-v2.6-tts",
      capability: "tts_frontier",
      estimatedUnits: 1_000,
      paidTier: "pro",
      isAuthenticated: true,
      nowMs: BASE_NOW + 4 * 86_400_000,
    });
    assert.equal(blocked.allowed, false);
    assert.equal(blocked.status, 429);
    assert.equal(blocked.code, "QUOTA_EXCEEDED");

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
        r2Objects.set(key, {
          body: new Uint8Array(value),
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
    assert.equal((await plusResp.json()).code, "FRONTIER_TTS_REQUIRES_PRO");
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
