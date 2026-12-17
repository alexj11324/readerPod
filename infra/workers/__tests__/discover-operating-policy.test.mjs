import assert from "node:assert/strict";
import test from "node:test";

import {
  DEFAULT_DISCOVER_OPERATING_POLICY,
  DISCOVER_OPERATING_POLICY_R2_KEY,
  OPERATING_POLICY_DIGEST_HEADER,
  OPERATING_POLICY_REVISION_HEADER,
  OPERATING_POLICY_TTL_MS,
  applyOperatingPolicyToSources,
  computeOperatingPolicyDigest,
  invalidateDiscoverOperatingPolicyCache,
  loadDiscoverOperatingPolicy,
  parseDiscoverOperatingPolicy,
} from "../discover-operating-policy.ts";
import {
  buildDiscoverRecommendations,
  discoverExposureKey,
  finalDiscoverRecommendations,
  ordinaryRecommendationPublishers,
  readDiscoverRecommendationGate,
} from "../discover-exposure.ts";
import { fetchDiscoverOperatingPolicy } from "../discover-catalog-sync.ts";
import {
  handleDiscoverFeed,
  handleDiscoverSectionPage,
  refreshDiscoverCatalog,
  resetDiscoverCacheForTests,
  sourcePollingDisposition,
} from "../discover.ts";
import { DISCOVER_CATALOG_R2_KEY } from "../discover-metadata.ts";
import { PUBLISHED_READING_KEY, readingKey } from "../public-reading.ts";
import worker, { buildContainerForwardRequest, setContainerFetchForTests } from "../index.ts";

const CANONICAL_DEFAULT_DIGEST = "8b05d100608cb0a1aa3e541bcfe8fb973e2f58e6d9626a2048d65835e0a2b65d";

function makePolicy(overrides = {}) {
  const sortedOverrides = [...(overrides.source_overrides ?? [])].sort((a, b) =>
    a.target_feed_url < b.target_feed_url ? -1 : a.target_feed_url > b.target_feed_url ? 1 : 0
  );
  const body = {
    schema_version: 1,
    publisher_tiers: overrides.publisher_tiers ?? {
      top_publishers: ["reuters.com"],
      ordinary_publishers: [],
    },
    concentration_limits: overrides.concentration_limits ?? {
      top_publisher_ceiling_pct: 10,
      normal_publisher_ceiling_pct: 5,
      independent_daily_cap: 2,
    },
    source_overrides: sortedOverrides,
  };
  return {
    ...body,
    revision: overrides.revision ?? 1,
    digest: overrides.digest ?? computeOperatingPolicyDigest(body),
    updated_at: overrides.updated_at ?? "2026-12-16T23:00:00+00:00",
    updated_by: overrides.updated_by ?? "ops:alice",
    reason: overrides.reason ?? "Synthetic runtime operating policy update",
  };
}

function makeMemoryBucket(initial = {}) {
  const store = new Map();
  for (const [k, v] of Object.entries(initial)) {
    store.set(k, {
      text: typeof v === "string" ? v : JSON.stringify(v),
      uploaded: new Date(),
      etag: "etag-" + k,
    });
  }
  return {
    store,
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      return {
        key,
        etag: entry.etag,
        uploaded: entry.uploaded,
        size: Buffer.byteLength(entry.text, "utf8"),
        async text() {
          return entry.text;
        },
        async json() {
          return JSON.parse(entry.text);
        },
      };
    },
    async head(key) {
      const entry = store.get(key);
      if (!entry) return null;
      return { key, etag: entry.etag, uploaded: entry.uploaded };
    },
    async put(key, value) {
      const text = typeof value === "string" ? value : new TextDecoder().decode(value);
      store.set(key, { text, uploaded: new Date(), etag: "etag-" + store.size });
    },
    async list({ prefix = "" } = {}) {
      const objects = [];
      for (const [key, entry] of store.entries()) {
        if (key.startsWith(prefix)) objects.push({ key, uploaded: entry.uploaded, etag: entry.etag });
      }
      return { objects, truncated: false };
    },
  };
}

const card = (domain, slug, extra = {}) => ({
  canonical_url: `https://${domain}/article/${slug}`,
  source_domain: domain,
  content_kind: "article",
  ...extra,
});
const repeat = (domain, count) => Array.from({ length: count }, (_, i) => card(domain, `s${i}`));
const diverseRows = (count, prefix = "pub") =>
  Array.from({ length: count }, (_, i) => card(`${prefix}${i}.example`, "item"));

test("cross-language canonical digest parity between Django Python and Worker TypeScript", () => {
  assert.equal(DEFAULT_DISCOVER_OPERATING_POLICY.digest, CANONICAL_DEFAULT_DIGEST);
  assert.equal(parseDiscoverOperatingPolicy(DEFAULT_DISCOVER_OPERATING_POLICY).digest, CANONICAL_DEFAULT_DIGEST);
});

test("strict parser rejects paywall fields, tampered digests, reversed ceilings, and unsafe URLs", () => {
  const valid = makePolicy({
    revision: 2,
    publisher_tiers: { top_publishers: ["apnews.com", "reuters.com"], ordinary_publishers: ["aeon.co"] },
    concentration_limits: { top_publisher_ceiling_pct: 12, normal_publisher_ceiling_pct: 6, independent_daily_cap: 3 },
  });
  assert.equal(parseDiscoverOperatingPolicy(valid).revision, 2);

  // Tampered digest fails closed.
  assert.throws(
    () => parseDiscoverOperatingPolicy({ ...valid, digest: "a".repeat(64) }),
    /discover_operating_policy_unavailable/
  );
  // Paywall key fails closed.
  assert.throws(
    () => parseDiscoverOperatingPolicy({ ...valid, paywall_domains: ["ft.com"] }),
    /discover_operating_policy_unavailable/
  );
  // Normal ceiling > top ceiling fails closed.
  assert.throws(
    () =>
      parseDiscoverOperatingPolicy(
        makePolicy({
          concentration_limits: {
            top_publisher_ceiling_pct: 5,
            normal_publisher_ceiling_pct: 10,
            independent_daily_cap: 2,
          },
        })
      ),
    /discover_operating_policy_unavailable/
  );
  // Non-HTTPS or credentialed override URL fails closed.
  assert.throws(
    () =>
      parseDiscoverOperatingPolicy(
        makePolicy({
          source_overrides: [
            {
              source_id: null,
              target_feed_url: "https://user:pass@site.example/rss",
              is_active: false,
              feed_url_override: null,
            },
          ],
        })
      ),
    /discover_operating_policy_unavailable/
  );
});

test("hot-updated publisher tiers, ceilings, and independent daily cap take effect without deploy", () => {
  const day = "2026-12-16";
  // Baseline compiled defaults: only reuters.com is 10%, apnews.com is 5%, independent cap is 2.
  const candidates = [...repeat("apnews.com", 10), ...diverseRows(44)];
  const baselinePicked = finalDiscoverRecommendations(candidates);
  assert.equal(baselinePicked.length, 46); // 44 diverse + 2 apnews (floor(46 * 5 / 100) = 2)
  assert.equal(baselinePicked.filter(c => c.source_domain === "apnews.com").length, 2);

  // Hot-update policy: promote apnews.com to top tier (12% ceiling), normal ceiling 6%, independent cap 3.
  const hotPolicy = makePolicy({
    revision: 1,
    publisher_tiers: { top_publishers: ["apnews.com", "reuters.com"], ordinary_publishers: ["indie-promoted.example"] },
    concentration_limits: {
      top_publisher_ceiling_pct: 12,
      normal_publisher_ceiling_pct: 6,
      independent_daily_cap: 3,
    },
  });
  const hotPicked = finalDiscoverRecommendations(candidates, undefined, hotPolicy);
  assert.equal(hotPicked.length, 50); // 44 diverse + 6 apnews (floor(50 * 12 / 100) = 6)
  assert.equal(hotPicked.filter(c => c.source_domain === "apnews.com").length, 6);

  // Independent cap raised to 3 + indie-promoted.example promoted to ordinary tier (exempt from independent cap).
  const indie = repeat("small-blog.example", 5);
  const promoted = repeat("indie-promoted.example", 5);
  const ordinary = ordinaryRecommendationPublishers([], [], hotPolicy);
  const slateHigh = buildDiscoverRecommendations([...indie, ...promoted, ...diverseRows(60)], day, ordinary, undefined, hotPolicy);
  assert.equal(slateHigh.independent["small-blog.example"].length, 3);
  assert.equal(slateHigh.independent["indie-promoted.example"], undefined);
  assert.equal(slateHigh.independent_daily_cap, 3);

  // Mid-day hot-update lowering independent_daily_cap from 3 -> 1 must NOT crash existing slate and caps emitted slots to 1.
  const tighterPolicy = makePolicy({
    revision: 2,
    publisher_tiers: hotPolicy.publisher_tiers,
    concentration_limits: {
      top_publisher_ceiling_pct: 12,
      normal_publisher_ceiling_pct: 6,
      independent_daily_cap: 1,
    },
  });
  assert.equal(
    readDiscoverRecommendationGate({ daily_run_date: day, recommendations: slateHigh }, tighterPolicy).state,
    "published"
  );
  const slateTight = buildDiscoverRecommendations(
    [...indie, ...diverseRows(60)],
    day,
    ordinary,
    slateHigh,
    tighterPolicy
  );
  const emittedIndie = slateTight.keys.filter(k => new URL(k).hostname === "small-blog.example");
  assert.equal(emittedIndie.length, 1);
  // Prior 3 issued slots remain tracked so no 4th article can sneak in.
  assert.equal(slateTight.independent["small-blog.example"].length, 3);
});

test("short-TTL R2 cache serves hot updates after TTL expiry and fails closed on corrupt config", async () => {
  const rev1 = makePolicy({ revision: 1, concentration_limits: { top_publisher_ceiling_pct: 12, normal_publisher_ceiling_pct: 5, independent_daily_cap: 2 } });
  const rev2 = makePolicy({ revision: 2, concentration_limits: { top_publisher_ceiling_pct: 15, normal_publisher_ceiling_pct: 6, independent_daily_cap: 3 } });
  const bucket = makeMemoryBucket({ [DISCOVER_OPERATING_POLICY_R2_KEY]: rev1 });

  const t0 = 1_700_000_000_000;
  const loaded1 = await loadDiscoverOperatingPolicy({ CONTENT_BUCKET: bucket }, { nowMs: t0 });
  assert.equal(loaded1.revision, 1);

  // Write rev2 to R2 while TTL cache is still warm.
  await bucket.put(DISCOVER_OPERATING_POLICY_R2_KEY, JSON.stringify(rev2));
  const cached = await loadDiscoverOperatingPolicy(
    { CONTENT_BUCKET: bucket },
    { nowMs: t0 + OPERATING_POLICY_TTL_MS - 1_000 }
  );
  assert.equal(cached.revision, 1);

  // Fresh read bypasses TTL immediately; expired TTL picks up rev2 automatically.
  const fresh = await loadDiscoverOperatingPolicy({ CONTENT_BUCKET: bucket }, { fresh: true, nowMs: t0 + 1_000 });
  assert.equal(fresh.revision, 2);
  invalidateDiscoverOperatingPolicyCache(bucket);
  const afterTtl = await loadDiscoverOperatingPolicy(
    { CONTENT_BUCKET: bucket },
    { nowMs: t0 + OPERATING_POLICY_TTL_MS + 1 }
  );
  assert.equal(afterTtl.revision, 2);

  // Corrupt R2 projection MUST fail closed (never fall back to rev0 compiled defaults!).
  await bucket.put(DISCOVER_OPERATING_POLICY_R2_KEY, "{not-valid-json");
  await assert.rejects(
    loadDiscoverOperatingPolicy({ CONTENT_BUCKET: bucket }, { fresh: true }),
    /discover_operating_policy_unavailable/
  );
});

test("source_overrides pause and redirect endpoints while strictly preserving #341 paywall and withdrawn invariants", async () => {
  const sources = [
    {
      slug: "open-journal",
      name: "Open Journal",
      domain: "open.fixture.example",
      feedUrl: "https://open.fixture.example/rss.xml",
      topics: ["science"],
      kind: "publisher",
      qualityWeight: 0.9,
      typicalReadMinutes: 8,
      isActive: true,
    },
    {
      slug: "migrated-journal",
      name: "Migrated Journal",
      domain: "old.fixture.example",
      feedUrl: "https://old.fixture.example/feed.xml",
      topics: ["technology"],
      kind: "publisher",
      qualityWeight: 0.9,
      typicalReadMinutes: 8,
      isActive: true,
    },
    {
      slug: "withdrawn-journal",
      name: "Withdrawn Journal",
      domain: "withdrawn.fixture.example",
      feedUrl: "https://withdrawn.fixture.example/feed.xml",
      topics: ["culture"],
      kind: "publisher",
      qualityWeight: 0.9,
      typicalReadMinutes: 8,
      isActive: false,
    },
    {
      slug: "ft-home",
      name: "Financial Times",
      domain: "ft.com",
      feedUrl: "https://www.ft.com/rss/home",
      topics: ["economics"],
      kind: "publisher",
      qualityWeight: 0.9,
      typicalReadMinutes: 8,
      isActive: true,
    },
  ];
  const lifecycle = new Map([
    ["https://open.fixture.example/rss.xml", { feed_url: "https://open.fixture.example/rss.xml", is_active: true, is_withdrawn: false }],
    ["https://old.fixture.example/feed.xml", { feed_url: "https://old.fixture.example/feed.xml", is_active: true, is_withdrawn: false }],
    ["https://withdrawn.fixture.example/feed.xml", { feed_url: "https://withdrawn.fixture.example/feed.xml", is_active: false, is_withdrawn: true }],
    ["https://www.ft.com/rss/home", { feed_url: "https://www.ft.com/rss/home", is_active: true, is_withdrawn: false }],
  ]);

  const policy = makePolicy({
    revision: 1,
    source_overrides: [
      {
        source_id: null,
        target_feed_url: "https://open.fixture.example/rss.xml",
        is_active: false,
        feed_url_override: null,
      },
      {
        source_id: null,
        target_feed_url: "https://old.fixture.example/feed.xml",
        is_active: true,
        feed_url_override: "https://new.fixture.example/atom.xml",
      },
      {
        source_id: null,
        target_feed_url: "https://withdrawn.fixture.example/feed.xml",
        is_active: true,
        feed_url_override: null,
      },
      {
        source_id: null,
        target_feed_url: "https://www.ft.com/rss/home",
        is_active: true,
        feed_url_override: null,
      },
    ],
  });

  const applied = applyOperatingPolicyToSources(sources, lifecycle, policy);
  const bySlug = new Map(applied.sources.map(s => [s.slug, s]));

  // 1. Paused via source_override -> disposition "paused"
  assert.equal(
    sourcePollingDisposition(bySlug.get("open-journal"), applied.lifecycleStates.get("https://open.fixture.example/rss.xml"), true),
    "paused"
  );
  // 2. Endpoint redirected -> new feedUrl & active
  assert.equal(bySlug.get("migrated-journal").feedUrl, "https://new.fixture.example/atom.xml");
  assert.equal(
    sourcePollingDisposition(bySlug.get("migrated-journal"), applied.lifecycleStates.get("https://new.fixture.example/atom.xml"), true),
    "active"
  );
  // 3. Withdrawn tombstone CANNOT be overridden back to active!
  assert.equal(
    sourcePollingDisposition(bySlug.get("withdrawn-journal"), applied.lifecycleStates.get("https://withdrawn.fixture.example/feed.xml"), true),
    "withdrawn"
  );
  // 4. #341 paywall overlay stays "policy_hold" even if source_override says is_active: true!
  assert.equal(
    sourcePollingDisposition(
      bySlug.get("ft-home"), applied.lifecycleStates.get("https://www.ft.com/rss/home"), true, new Set(["ft.com"]),
    ),
    "policy_hold"
  );
});

test("refreshDiscoverCatalog honors live source_overrides from R2 policy without deploy", async t => {
  const fetched = [];
  t.mock.method(globalThis, "fetch", async input => {
    const url = String(input.url || input);
    fetched.push(url);
    return new Response(
      `<rss version="2.0"><channel><title>Migrated Feed</title><item><title>A substantive essay on distributed operating policies</title><link>https://new.fixture.example/articles/policy-essay</link><description>Detailed technical essay on runtime operating configuration.</description><pubDate>${new Date().toUTCString()}</pubDate></item></channel></rss>`,
      { status: 200, headers: { "Content-Type": "application/xml" } }
    );
  });

  const policy = makePolicy({
    revision: 1,
    source_overrides: [
      {
        source_id: null,
        target_feed_url: "https://paused.fixture.example/rss.xml",
        is_active: false,
        feed_url_override: null,
      },
      {
        source_id: null,
        target_feed_url: "https://old.fixture.example/rss.xml",
        is_active: true,
        feed_url_override: "https://new.fixture.example/v2.xml",
      },
    ],
  });
  const bucket = makeMemoryBucket({ [DISCOVER_OPERATING_POLICY_R2_KEY]: policy });
  const customSources = [
    {
      slug: "paused-source",
      name: "Paused Source",
      domain: "paused.fixture.example",
      feedUrl: "https://paused.fixture.example/rss.xml",
      topics: ["science"],
      kind: "publisher",
      qualityWeight: 0.9,
      typicalReadMinutes: 8,
      isActive: true,
    },
    {
      slug: "migrated-source",
      name: "Migrated Source",
      domain: "old.fixture.example",
      feedUrl: "https://old.fixture.example/rss.xml",
      topics: ["technology"],
      kind: "publisher",
      qualityWeight: 0.9,
      typicalReadMinutes: 8,
      isActive: true,
    },
  ];
  const snapshot = await refreshDiscoverCatalog({ CONTENT_BUCKET: bucket }, undefined, customSources, { force: true });
  assert.deepEqual(fetched, ["https://new.fixture.example/v2.xml"]);
  assert.ok(snapshot.skipped_inactive_sources?.includes("paused-source"));
});

test("handleDiscoverFeed and handleDiscoverSectionPage fail closed (503) on corrupt R2 operating policy", async () => {
  const day = new Date().toISOString().slice(0, 10);
  const articleUrl = "https://aeon.co/essays/valid-essay-example";
  const snapshot = {
    schema_version: 2,
    generated_at: new Date().toISOString(),
    run_completed_at: new Date().toISOString(),
    daily_run_date: day,
    automated: true,
    source_count: 1,
    synced_sources: 1,
    item_count: 1,
    items: [
      {
        id: "11111111-1111-4111-8111-111111111111",
        canonical_url: articleUrl,
        source_slug: "aeon",
        source_name: "Aeon",
        source_domain: "aeon.co",
        title: "Valid Essay",
        summary: "Substantive long-form essay.",
        author_name: "Jane Doe",
        author_slug: "jane-doe",
        published_at: new Date().toISOString(),
        discovered_at: new Date().toISOString(),
        topics: ["philosophy"],
        reading_time_minutes: 8,
        word_count: 1800,
        detected_language: "en",
        cover_image_url: null,
        content_kind: "article",
        rights_state: "public_or_licensed_full",
        quality_weight: 0.9,
        jev_assessed: true,
        jev_triage_action: "pass",
        jev_content_format: "standalone_essay_or_report",
      },
    ],
  };

  const bucket = makeMemoryBucket({
    [PUBLISHED_READING_KEY]: snapshot,
    [readingKey(articleUrl)]: { canonical_url: articleUrl, access_state: "public_full", blocks: [] },
    [DISCOVER_OPERATING_POLICY_R2_KEY]: JSON.stringify({ schema_version: 1, revision: 9, digest: "0".repeat(64) }),
  });
  const env = {
    CONTENT_BUCKET: bucket,
    DISCOVER_PUBLIC_READING: "true",
    DISCOVER_AUTOMATIC_READING: "true",
  };

  const feedResp = await handleDiscoverFeed(new Request("https://api.readerpod.app/v1/discover/feed"), env);
  assert.equal(feedResp.status, 503);

  const secResp = await handleDiscoverSectionPage(
    new Request("https://api.readerpod.app/v1/discover/sections/top_picks"),
    "top_picks",
    env
  );
  assert.equal(secResp.status, 503);
});

test("fetchDiscoverOperatingPolicy reads authoritative Django endpoint and fails closed on 503/stale/corrupt", async t => {
  const rev1 = makePolicy({ revision: 1 });
  let mode = "ok";
  t.mock.method(globalThis, "fetch", async (url, init) => {
    assert.equal(String(url), "https://backend.invalid/v1/discover/catalog/operating-policy");
    assert.equal(init.headers["X-Worker-Secret"], "secret-fixture");
    if (mode === "ok") {
      return Response.json(rev1, { headers: { "Cache-Control": "private, no-store" } });
    }
    if (mode === "stale") {
      return Response.json(rev1, { headers: { "Cache-Control": "private, no-store", Age: "5" } });
    }
    if (mode === "503") {
      return Response.json({ code: "discover_operating_policy_unavailable" }, { status: 503 });
    }
    return Response.json({ ...rev1, digest: "f".repeat(64) }, { headers: { "Cache-Control": "private, no-store" } });
  });
  const env = { BACKEND_ORIGIN: "https://backend.invalid", WORKER_SHARED_SECRET: "secret-fixture" };
  const okPolicy = await fetchDiscoverOperatingPolicy(env, "current");
  assert.equal(okPolicy.revision, 1);

  for (const fault of ["stale", "503", "tampered"]) {
    mode = fault;
    await assert.rejects(fetchDiscoverOperatingPolicy(env, "current"), /discover_operating_policy_unavailable/);
  }
});

test("Edge gateway strips internal policy headers, blocks unauthorized callers, and syncs R2 on accepted POST", async () => {
  const stripped = buildContainerForwardRequest(
    new Request("https://api.readerpod.app/v1/discover/feed", {
      headers: {
        [OPERATING_POLICY_REVISION_HEADER]: "99",
        [OPERATING_POLICY_DIGEST_HEADER.replaceAll("-", "_")]: "a".repeat(64),
        "X-Worker-Secret": "untrusted",
      },
    }),
    { verifiedApiUserId: "user-1", workerSecret: "server-secret" }
  );
  assert.equal(stripped.headers.get(OPERATING_POLICY_REVISION_HEADER), null);
  assert.equal(stripped.headers.get(OPERATING_POLICY_DIGEST_HEADER.replaceAll("-", "_")), null);

  const bucket = makeMemoryBucket();
  const rev1 = makePolicy({
    revision: 1,
    publisher_tiers: { top_publishers: ["apnews.com", "reuters.com"], ordinary_publishers: [] },
  });
  const seenUpstream = [];
  setContainerFetchForTests(async req => {
    seenUpstream.push({
      path: new URL(req.url).pathname,
      secret: req.headers.get("X-Worker-Secret"),
    });
    if (req.headers.get("X-Worker-Secret") !== "edge-secret") {
      return Response.json({ code: "UNAUTHORIZED" }, { status: 401 });
    }
    return Response.json({ policy: rev1, audit: { outcome: "accepted" } }, { status: 200 });
  });
  try {
    const env = { CONTENT_BUCKET: bucket, WORKER_SHARED_SECRET: "edge-secret" };

    // Unauthenticated GET fails closed immediately at edge without hitting Django.
    const unauthGet = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/catalog/operating-policy"),
      env
    );
    assert.equal(unauthGet.status, 401);
    assert.equal(seenUpstream.length, 0);

    // User-credentialed POST cannot spoof service secret; stripped secret forwarded for Django 401 audit.
    const userPost = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/catalog/operating-policy", {
        method: "POST",
        headers: { "X-Worker-Secret": "edge-secret", Authorization: "Bearer fake-user-token" },
        body: JSON.stringify({ expected_revision: 0 }),
      }),
      env
    );
    assert.equal(userPost.status, 401);
    assert.equal(seenUpstream[0].secret, null);

    // Authorized service POST forwards secret and immediately syncs validated R2 projection + cache.
    const okPost = await worker.fetch(
      new Request("https://api.readerpod.app/v1/discover/catalog/operating-policy", {
        method: "POST",
        headers: { "X-Worker-Secret": "edge-secret", "Content-Type": "application/json" },
        body: JSON.stringify({ expected_revision: 0 }),
      }),
      env
    );
    assert.equal(okPost.status, 200);
    const live = await loadDiscoverOperatingPolicy({ CONTENT_BUCKET: bucket });
    assert.equal(live.revision, 1);
    assert.deepEqual(live.publisher_tiers.top_publishers, ["apnews.com", "reuters.com"]);
    assert.equal(discoverExposureKey({ canonical_url: "https://apnews.com/story/1" }), "https://apnews.com/story/1");
  } finally {
    setContainerFetchForTests(null);
  }
});

test("handleDiscoverSectionPage enforces hot-updated publisher tiers and rollback without code deploy", async () => {
  resetDiscoverCacheForTests();
  const day = new Date().toISOString().slice(0, 10);
  const nowIso = new Date().toISOString();
  const apArticles = Array.from({ length: 4 }, (_, i) => ({
    id: `10000000-0000-4000-8000-00000000000${i + 1}`,
    canonical_url: `https://apnews.com/article/story-${i + 1}`,
    source_slug: "apnews",
    source_name: "AP News",
    source_domain: "apnews.com",
    title: `AP Long-form Report ${i + 1}`,
    summary: "Substantive long-form journalism report.",
    author_name: "Staff Writer",
    author_slug: "staff-writer",
    published_at: nowIso,
    discovered_at: nowIso,
    topics: ["world"],
    reading_time_minutes: 8,
    word_count: 1600,
    detected_language: "en",
    cover_image_url: null,
    content_kind: "article",
    rights_state: "public_or_licensed_full",
    quality_weight: 0.95,
    jev_assessed: true,
    jev_assessed_at: nowIso,
    jev_triage_action: "pass",
    jev_content_format: "standalone_essay_or_report",
  }));
  const otherArticles = Array.from({ length: 20 }, (_, i) => ({
    id: `20000000-0000-4000-8000-0000000000${String(i + 1).padStart(2, "0")}`,
    canonical_url: `https://pub${i}.example/article/story-1`,
    source_slug: `pub-${i}`,
    source_name: `Pub ${i}`,
    source_domain: `pub${i}.example`,
    title: `Pub ${i} Essay`,
    summary: "Substantive essay from independent publisher.",
    author_name: `Author ${i}`,
    author_slug: `author-${i}`,
    published_at: nowIso,
    discovered_at: nowIso,
    topics: ["world"],
    reading_time_minutes: 7,
    word_count: 1400,
    detected_language: "en",
    cover_image_url: null,
    content_kind: "article",
    rights_state: "public_or_licensed_full",
    quality_weight: 0.9,
    jev_assessed: true,
    jev_assessed_at: nowIso,
    jev_triage_action: "pass",
    jev_content_format: "standalone_essay_or_report",
  }));
  const items = [...apArticles, ...otherArticles];
  const snapshot = {
    schema_version: 2,
    generated_at: nowIso,
    run_completed_at: nowIso,
    daily_run_date: day,
    automated: true,
    source_count: 21,
    synced_sources: 21,
    item_count: items.length,
    recommendations: {
      day,
      keys: items.map(item => discoverExposureKey(item)),
      independent: {},
    },
    items,
  };
  const initialObjects = {
    [DISCOVER_CATALOG_R2_KEY]: snapshot,
    [PUBLISHED_READING_KEY]: snapshot,
  };
  const bucket = makeMemoryBucket(initialObjects);
  const env = {
    CONTENT_BUCKET: bucket,
    DISCOVER_PUBLIC_READING: "false",
    DISCOVER_AUTOMATIC_READING: "false",
  };

  // Under compiled defaults (rev 0): apnews.com is normal tier (5%) -> floor(21 * 5 / 100) = 1 article.
  const rev0Resp = await handleDiscoverSectionPage(
    new Request("https://api.readerpod.app/v1/discover/sections/topics?topics=world&limit=50"),
    "topics",
    env
  );
  assert.equal(rev0Resp.status, 200);
  const rev0Cards = (await rev0Resp.json()).cards;
  assert.equal(rev0Cards.filter(c => c.source_domain === "apnews.com").length, 1);

  // Hot-update R2 projection to rev 1: apnews.com promoted to top tier (15% ceiling) -> floor(23 * 15 / 100) = 3 articles!
  const rev1 = makePolicy({
    revision: 1,
    publisher_tiers: { top_publishers: ["apnews.com", "reuters.com"], ordinary_publishers: [] },
    concentration_limits: { top_publisher_ceiling_pct: 15, normal_publisher_ceiling_pct: 5, independent_daily_cap: 2 },
  });
  await bucket.put(DISCOVER_OPERATING_POLICY_R2_KEY, JSON.stringify(rev1));
  invalidateDiscoverOperatingPolicyCache(bucket);
  const rev1Resp = await handleDiscoverSectionPage(
    new Request("https://api.readerpod.app/v1/discover/sections/topics?topics=world&limit=50"),
    "topics",
    env
  );
  assert.equal(rev1Resp.status, 200);
  const rev1Cards = (await rev1Resp.json()).cards;
  assert.equal(rev1Cards.filter(c => c.source_domain === "apnews.com").length, 3);

  // Rollback projection to rev 2 matching compiled defaults -> apnews.com drops cleanly back to 1 article!
  const rev2Rollback = makePolicy({
    revision: 2,
    publisher_tiers: { top_publishers: ["reuters.com"], ordinary_publishers: [] },
    concentration_limits: { top_publisher_ceiling_pct: 10, normal_publisher_ceiling_pct: 5, independent_daily_cap: 2 },
    reason: "Rollback apnews tier promotion",
  });
  await bucket.put(DISCOVER_OPERATING_POLICY_R2_KEY, JSON.stringify(rev2Rollback));
  invalidateDiscoverOperatingPolicyCache(bucket);
  const rev2Resp = await handleDiscoverSectionPage(
    new Request("https://api.readerpod.app/v1/discover/sections/topics?topics=world&limit=50"),
    "topics",
    env
  );
  assert.equal(rev2Resp.status, 200);
  const rev2Cards = (await rev2Resp.json()).cards;
  assert.equal(rev2Cards.filter(c => c.source_domain === "apnews.com").length, 1);
});
