import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";
import assert from "node:assert/strict";
import { describe, it } from "node:test";

import worker, { setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import {
  handleDiscoverFeed,
  handleDiscoverSectionPage,
  resetDiscoverCacheForTests,
} from "../discover.ts";
import { buildDiscoverRecommendations } from "../discover-exposure.ts";
import {
  PUBLISHED_READING_KEY,
  createDiscoverRequestProofCache,
  prepareBoundedReadingFilter,
  readingKey,
} from "../public-reading.ts";
import { wholeWindowAuthority } from "../serving-authority.ts";
import { servingFixture } from "./fixtures/serving-authority.mjs";

function makeArticle(i, nowMs, options = {}) {
  const domain = options.domain ?? `journal-${i % (options.domains ?? 80)}.example.org`;
  const at = new Date(nowMs).toISOString();
  const publishedMs = options.historical && i % 7 === 0
    ? Date.parse("2021-06-15T12:00:00Z") + i * 1000
    : nowMs - (i % 12) * 3_600_000;
  return {
    id: `00000000-0000-4000-8000-${String(i + 1).padStart(12, "0")}`,
    canonical_url: `https://${domain}/articles/story-${i}`,
    title: `Systems and science technical essay ${i}`,
    summary: `Detailed technical analysis covering topic ${i}.`,
    source_name: domain,
    source_domain: domain,
    source_slug: `source-${i % (options.domains ?? 80)}`,
    author_name: `Writer ${i % 40}`,
    author_slug: `writer-${i % 40}`,
    topics: i % 3 === 0 ? ["ai", "science"] : ["science"],
    reading_time_minutes: i % 2 === 0 ? 14 : 5,
    word_count: 1400,
    detected_language: "en",
    content_kind: "article",
    published_at: new Date(publishedMs).toISOString(),
    discovered_at: at,
    jev_assessed: true,
    jev_assessed_at: at,
    jev_triage_action: "pass",
    jev_content_format: "standalone_essay_or_report",
    quality_weight: 0.8 + (i % 20) * 0.005,
    cover_image_url: null,
  };
}

describe("Issue #294 • single pagination owner, bounded proofs, and request-scoped deduplication", () => {
  it("coalesces 3 overlapping candidate windows in one request (40 slots -> 31 HEADs, 31 authority checks) without caching failures or cross-request auth", async () => {
    const now = Date.now();
    const at = new Date(now).toISOString();
    const items = Array.from({ length: 31 }, (_, i) => makeArticle(i, now, { domains: 31 }));
    const grant = servingFixture(items);
    const snapshot = {
      version: 1,
      automated: true,
      generated_at: at,
      run_completed_at: at,
      daily_run_date: at.slice(0, 10),
      item_count: items.length,
      items,
    };

    const headKeys = [];
    const verifiedIds = [];
    let failHeadKey = null;
    let failVerify = false;
    const deletedKeys = new Set();

    const bucket = {
      async get(key) {
        if (key === PUBLISHED_READING_KEY) {
          return { key, uploaded: new Date(now), json: async () => snapshot };
        }
        return null;
      },
      async head(key) {
        headKeys.push(key);
        if (failHeadKey === key) throw new Error("transient_r2_head_error");
        if (deletedKeys.has(key)) return null;
        return { key, uploaded: new Date(now) };
      },
      async list() {
        assert.fail("Bounded reading proofs must never LIST R2");
      },
    };

    const realFetch = globalThis.fetch;
    globalThis.fetch = async (url, init) => {
      if (String(url).endsWith("/v1/discover/catalog/reading-candidates")) {
        const body = JSON.parse(init.body);
        verifiedIds.push(...body.ids);
        if (failVerify) return new Response(null, { status: 503 });
      }
      return grant.verify(url, init);
    };

    const env = {
      CONTENT_BUCKET: bucket,
      DISCOVER_AUTOMATIC_READING: "true",
      DISCOVER_PUBLIC_READING: "true",
      ...grant.env,
    };

    try {
      // Three candidate windows totaling 40 slots over 31 unique items (9 overlapping items).
      const windows = [
        items.slice(0, 14),
        items.slice(9, 22),
        items.slice(18, 31),
      ];
      assert.equal(windows.reduce((n, w) => n + w.length, 0), 40);
      assert.equal(new Set(windows.flat().map(i => i.canonical_url)).size, 31);

      // Request 1: single per-HTTP-request proof cache coalesces all 9 overlaps cleanly.
      const requestCache = createDiscoverRequestProofCache();
      for (const windowItems of windows) {
        const proof = await prepareBoundedReadingFilter(env, snapshot, {
          urls: new Set(windowItems.map(i => i.canonical_url)),
          maxWindowSize: 200,
          requestCache,
        });
        assert.equal(proof.ready, true);
        const clear = await wholeWindowAuthority(env, snapshot, windowItems, requestCache);
        assert.ok(clear);
        assert.equal(windowItems.filter(item => proof.eligible(item) && clear(item)).length, windowItems.length);
      }
      assert.equal(headKeys.length, 31, "31 distinct keys must issue exactly 31 HEAD calls, never 40");
      assert.equal(new Set(headKeys).size, 31);
      assert.equal(verifiedIds.length, 31, "31 distinct credentials must be verified once, never 40");
      assert.equal(new Set(verifiedIds).size, 31);

      // Unknown / failed states must NEVER be cached or converted to empty success.
      const retryCache = createDiscoverRequestProofCache();
      const targetItem = items[25];
      failHeadKey = readingKey(targetItem.canonical_url);
      const failedHead = await prepareBoundedReadingFilter(env, snapshot, {
        urls: new Set([targetItem.canonical_url]),
        maxWindowSize: 200,
        requestCache: retryCache,
      });
      assert.equal(failedHead.ready, false);
      failHeadKey = null;
      const recoveredHead = await prepareBoundedReadingFilter(env, snapshot, {
        urls: new Set([targetItem.canonical_url]),
        maxWindowSize: 200,
        requestCache: retryCache,
      });
      assert.equal(recoveredHead.ready, true);
      assert.equal(recoveredHead.eligible(targetItem), true);

      failVerify = true;
      const failedAuth = await wholeWindowAuthority(env, snapshot, [targetItem], retryCache);
      assert.equal(failedAuth, null, "authority outage must fail closed, never empty success");
      failVerify = false;
      const recoveredAuth = await wholeWindowAuthority(env, snapshot, [targetItem], retryCache);
      assert.ok(recoveredAuth && recoveredAuth(targetItem));

      // Request 2 (new HTTP request): revocation and R2 body deletion take effect immediately.
      grant.rows = grant.rows.filter(r => r.id !== items[10].id);
      deletedKeys.add(readingKey(items[11].canonical_url));
      const nextRequestCache = createDiscoverRequestProofCache();
      const freshProof = await prepareBoundedReadingFilter(env, snapshot, {
        urls: new Set([items[10].canonical_url, items[11].canonical_url, items[12].canonical_url]),
        maxWindowSize: 200,
        requestCache: nextRequestCache,
      });
      assert.equal(freshProof.ready, true);
      assert.equal(freshProof.eligible(items[11]), false, "deleted R2 body must fail immediately on next request");
      assert.equal(freshProof.eligible(items[10]), true);
      const freshAuth = await wholeWindowAuthority(env, snapshot, [items[10], items[12]], nextRequestCache);
      assert.ok(freshAuth);
      assert.equal(freshAuth(items[10]), false, "revoked credential must not survive across HTTP requests");
      assert.equal(freshAuth(items[12]), true);
    } finally {
      globalThis.fetch = realFetch;
    }
  });

  it("eliminates full-directory R2 LIST and double evaluation of visible articles on Guest Home refresh", async () => {
    resetDiscoverCacheForTests();
    const now = Date.now();
    const at = new Date(now).toISOString();
    const items = Array.from({ length: 500 }, (_, i) => makeArticle(i, now, { domains: 50, historical: true }));
    const grant = servingFixture(items);
    const snapshot = {
      version: 1,
      automated: true,
      generated_at: at,
      run_completed_at: at,
      daily_run_date: at.slice(0, 10),
      synced_sources: 50,
      item_count: items.length,
      items,
    };

    const headKeys = [];
    const verifiedIds = [];
    let listCalls = 0;
    const bucket = {
      async get(key) {
        return key === PUBLISHED_READING_KEY
          ? { key, uploaded: new Date(now), json: async () => snapshot }
          : null;
      },
      async head(key) {
        headKeys.push(key);
        return { key, uploaded: new Date(now) };
      },
      async list() {
        listCalls++;
        throw new Error("Guest Home must never call bucket.list");
      },
    };

    const realFetch = globalThis.fetch;
    globalThis.fetch = async (url, init) => {
      if (String(url).endsWith("/v1/discover/catalog/reading-candidates")) {
        verifiedIds.push(...JSON.parse(init.body).ids);
      }
      return grant.verify(url, init);
    };

    const env = {
      CONTENT_BUCKET: bucket,
      DISCOVER_AUTOMATIC_READING: "true",
      DISCOVER_PUBLIC_READING: "true",
      ...grant.env,
    };

    try {
      const response = await handleDiscoverFeed(
        new Request("https://api.example/v1/discover/feed?topics=ai&limit_per_section=8"),
        env,
      );
      assert.equal(response.status, 200);
      const body = await response.json();
      const cards = body.sections.flatMap(s => s.cards);
      assert.ok(cards.length >= 24);
      assert.equal(listCalls, 0, "Home refresh must perform zero R2 LIST scans");
      assert.equal(headKeys.length, new Set(headKeys).size, "No R2 HEAD key may be checked twice in one request");
      assert.ok(headKeys.length <= 60, "HEAD count must stay bounded to the rendered Home window");
      assert.equal(verifiedIds.length, new Set(verifiedIds).size, "No visible article may be verified twice in one request");
    } finally {
      globalThis.fetch = realFetch;
      resetDiscoverCacheForTests();
    }
  });

  it("traverses a 5,001-item Home scan completely with zero duplicates, zero skips, and stable same-cursor recovery", async () => {
    resetDiscoverCacheForTests();
    const now = Date.now();
    const at = new Date(now).toISOString();
    const items = Array.from({ length: 5001 }, (_, i) => makeArticle(i, now, { domains: 80, historical: true }));
    const snapshot = {
      version: 1,
      automated: true,
      generated_at: at,
      run_completed_at: at,
      daily_run_date: at.slice(0, 10),
      synced_sources: 80,
      item_count: items.length,
      items,
    };
    const bucket = {
      async get(key) {
        return key === "discover/catalog_v1.json"
          ? { key, uploaded: new Date(now), json: async () => snapshot }
          : null;
      },
      async list() {
        assert.fail("Home scan must not LIST R2");
      },
    };
    const env = { CONTENT_BUCKET: bucket };
    const seen = new Set();
    let cursor = "start";
    let pages = 0;
    let injectedFailureOnce = false;
    const realNow = Date.now;
    let clockShift = 0;
    Date.now = () => realNow() + clockShift;

    try {
      while (cursor) {
        pages++;
        assert.ok(pages <= 200, "Home scan must converge cleanly");
        const shouldFail = pages === 10 && !injectedFailureOnce;
        const response = await handleDiscoverFeed(
          new Request("https://api.example/v1/discover/feed?user_id=reader-5001&limit_per_section=8", {
            headers: {
              Authorization: "Bearer synthetic-reader",
              "X-ReaderPod-Discover-Scan": cursor,
            },
          }),
          env,
          undefined,
          async () => {
            if (shouldFail) return new Response(null, { status: 503 });
            return Response.json(
              { sections: [] },
              {
                headers: {
                  "X-ReaderPod-Discover-Policy": "completed-v3",
                  "X-ReaderPod-Discover-Completed-V3": "-",
                },
              },
            );
          },
        );
        if (shouldFail) {
          assert.equal(response.status, 503);
          injectedFailureOnce = true;
          // Simulate wall-clock advance before retrying the exact same cursor.
          clockShift += 120_000;
          continue;
        }
        assert.equal(response.status, 200, `page ${pages} status`);
        const body = await response.json();
        for (const section of body.sections) {
          for (const card of section.cards) {
            assert.equal(seen.has(card.canonical_url), false, `duplicate ${card.canonical_url}`);
            seen.add(card.canonical_url);
          }
        }
        const next = body.home_scan?.next_cursor ?? null;
        assert.notEqual(next, cursor);
        cursor = next;
      }
      assert.equal(injectedFailureOnce, true);
      assert.equal(seen.size, 5001, "All 5,001 items must be served with zero skips");
    } finally {
      Date.now = realNow;
      resetDiscoverCacheForTests();
    }
  });

  it("traverses a 500-item #299 recommendation section at limit=20 with zero skips, zero duplicates, zero R2 LISTs, and same-cursor recovery", async () => {
    resetDiscoverCacheForTests();
    const now = Date.now();
    const at = new Date(now).toISOString();
    const items = Array.from({ length: 500 }, (_, i) => makeArticle(i, now, { domains: 50, historical: true }));
    const grant = servingFixture(items);
    const recs = buildDiscoverRecommendations(items, at.slice(0, 10), new Set(items.map(i => i.source_domain)));
    assert.equal(recs.keys.length, 500);
    const snapshot = {
      version: 1,
      automated: true,
      generated_at: at,
      run_completed_at: at,
      daily_run_date: at.slice(0, 10),
      synced_sources: 50,
      item_count: items.length,
      recommendations: recs,
      items,
    };

    let listCalls = 0;
    let headCalls = 0;
    let failVerifyOnce = true;
    const bucket = {
      async get(key) {
        return key === PUBLISHED_READING_KEY
          ? { key, uploaded: new Date(now), json: async () => snapshot }
          : null;
      },
      async head(key) {
        headCalls++;
        return { key, uploaded: new Date(now) };
      },
      async list() {
        listCalls++;
        throw new Error("Section pagination must never call bucket.list");
      },
    };

    const realFetch = globalThis.fetch;
    const realNow = Date.now;
    let clockShift = 0;
    let verifyCount = 0;
    Date.now = () => realNow() + clockShift;
    globalThis.fetch = async (url, init) => {
      if (String(url).endsWith("/v1/discover/catalog/reading-candidates")) {
        verifyCount++;
        if (verifyCount === 7 && failVerifyOnce) {
          failVerifyOnce = false;
          return new Response(null, { status: 503 });
        }
      }
      return grant.verify(url, init);
    };

    const env = {
      CONTENT_BUCKET: bucket,
      DISCOVER_AUTOMATIC_READING: "true",
      DISCOVER_PUBLIC_READING: "true",
      ...grant.env,
    };

    try {
      const seen = new Set();
      let cursor = "0";
      let pages = 0;
      let recovered503 = false;
      while (cursor) {
        const res = await handleDiscoverSectionPage(
          new Request(`https://api.example/v1/discover/sections/top_picks?user_id=u1&limit=20&cursor=${encodeURIComponent(cursor)}`),
          "top_picks",
          env,
          undefined,
          async () => new Response(null, {
            status: 204,
            headers: {
              "X-ReaderPod-Discover-Policy": "completed-v3",
              "X-ReaderPod-Discover-Completed-V3": "-",
            },
          }),
        );
        if (res.status === 503) {
          recovered503 = true;
          clockShift += 300_000;
          continue;
        }
        assert.equal(res.status, 200);
        const body = await res.json();
        pages++;
        assert.equal(body.cards.length, 20, `page ${pages} must not drop cards under #299`);
        const hostCounts = new Map();
        for (const card of body.cards) {
          assert.equal(seen.has(card.canonical_url), false, `duplicate ${card.canonical_url}`);
          seen.add(card.canonical_url);
          const host = new URL(card.canonical_url).hostname;
          hostCounts.set(host, (hostCounts.get(host) ?? 0) + 1);
        }
        for (const [host, count] of hostCounts) {
          assert.ok(count * 100 <= body.cards.length * 5, `publisher ${host} exceeded 5% ceiling`);
        }
        cursor = body.next_cursor;
      }
      assert.equal(recovered503, true, "same-cursor recovery after 503 must succeed");
      assert.equal(seen.size, 500, "all 500 items must be served with zero skips");
      assert.equal(listCalls, 0, "zero R2 LIST calls across the entire traversal");
      assert.equal(headCalls, 520, "bounded HEAD per page (500 + 20 on retried page)");
    } finally {
      globalThis.fetch = realFetch;
      Date.now = realNow;
      resetDiscoverCacheForTests();
    }
  });

  it("uses bounded R2 HEAD (zero LIST) in sectionProjectionFilter for signed for_you pages", async () => {
    resetDiscoverCacheForTests();
    const now = Date.now();
    const at = new Date(now).toISOString();
    const items = Array.from({ length: 120 }, (_, i) => makeArticle(i, now, { domains: 60 }));
    const grant = servingFixture(items);
    const snapshot = {
      version: 1,
      automated: true,
      generated_at: at,
      run_completed_at: at,
      daily_run_date: at.slice(0, 10),
      item_count: items.length,
      items,
    };

    const headKeys = [];
    let listCalls = 0;
    const bucket = {
      async get(key) {
        return key === PUBLISHED_READING_KEY
          ? { key, uploaded: new Date(now), json: async () => snapshot }
          : null;
      },
      async head(key) {
        headKeys.push(key);
        return { key, uploaded: new Date(now) };
      },
      async list() {
        listCalls++;
        throw new Error("sectionProjectionFilter must not LIST R2");
      },
    };
    const realFetch = globalThis.fetch;
    globalThis.fetch = grant.verify;
    try {
      setClerkJwtVerifierForTests(async token =>
        token === "clerk-local-fixture" ? { ok: true, sub: "reader_294" } : { ok: false, reason: "invalid" });
      setContainerFetchForTests(async req =>
        existingOwnerReceipt(req, "Bearer clerk-local-fixture") ?? Response.json(
          { section_key: "for_you", title: "For You", cards: items.slice(0, 10), next_cursor: null },
          { headers: { "X-ReaderPod-Discover-Policy": "completed-v3" } },
        )
      );
      const response = await worker.fetch(
        new Request("https://api.readerpod.app/v1/discover/sections/for_you?limit=10", {
          headers: { Authorization: "Bearer clerk-local-fixture" },
        }),
        {
          CONTENT_BUCKET: bucket,
          DISCOVER_AUTOMATIC_READING: "true",
          DISCOVER_PUBLIC_READING: "true",
          ...grant.env,
        },
        { waitUntil() {} },
      );
      assert.equal(response.status, 200);
      const body = await response.json();
      assert.equal(body.cards.length, 10);
      assert.equal(listCalls, 0);
      assert.equal(headKeys.length, 10, "only the 10 offered cards should be HEADed, never all 120");
    } finally {
      globalThis.fetch = realFetch;
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      resetDiscoverCacheForTests();
    }
  });
});

it("arbitrary window overlap reuses each successful check only inside that request", async t => {
  const now = Date.now();
  const at = new Date(now).toISOString();
  const items = Array.from({ length: 37 }, (_, i) => makeArticle(i, now, { domains: 37 }));
  const grant = servingFixture(items);
  const snapshot = {
    version: 1, automated: true, generated_at: at, run_completed_at: at,
    daily_run_date: at.slice(0, 10), item_count: items.length, items,
  };
  const heads = [];
  const verified = [];
  t.mock.method(globalThis, "fetch", async (url, init) => {
    if (String(url).endsWith("/v1/discover/catalog/reading-candidates")) verified.push(...JSON.parse(init.body).ids);
    return grant.verify(url, init);
  });
  const env = {
    CONTENT_BUCKET: {
      async get(key) {
        return key === PUBLISHED_READING_KEY ? { key, uploaded: new Date(now), json: async () => snapshot } : null;
      },
      async head(key) { heads.push(key); return { key, uploaded: new Date(now) }; },
      async list() { assert.fail("window must not scan all storage"); },
    },
    DISCOVER_AUTOMATIC_READING: "true", DISCOVER_PUBLIC_READING: "true", ...grant.env,
  };
  for (const stride of [1, 2, 7, 13, 16, 37]) {
    heads.length = verified.length = 0;
    const requestCache = createDiscoverRequestProofCache();
    const distinct = new Set();
    for (let start = 0; start < items.length; start += stride) {
      const page = items.slice(start, start + 13);
      const urls = new Set(page.map(row => row.canonical_url));
      const proof = await prepareBoundedReadingFilter(env, snapshot, { urls, maxWindowSize: 200, requestCache });
      const allowed = await wholeWindowAuthority(env, snapshot, page, requestCache);
      assert.ok(proof.ready && allowed && page.every(row => proof.eligible(row) && allowed(row)));
      for (const url of urls) distinct.add(readingKey(url));
      assert.equal(heads.length, distinct.size);
      assert.equal(verified.length, distinct.size);
    }
    assert.deepEqual(new Set(heads), distinct);
    assert.equal(new Set(verified).size, distinct.size);
  }
});
