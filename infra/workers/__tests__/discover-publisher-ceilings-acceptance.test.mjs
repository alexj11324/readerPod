import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";
import assert from "node:assert/strict";
import test from "node:test";
import worker, {
  setClerkJwtVerifierForTests,
  setContainerFetchForTests,
} from "../index.ts";
import {
  buildDiscoverRecommendations,
  discoverExposureKey,
  discoverExposurePublisher,
  finalDiscoverRecommendations,
  liveRecommendationKeys,
  ordinaryRecommendationPublishers,
  readDiscoverRecommendationGate,
} from "../discover-exposure.ts";
import {
  PUBLISHED_READING_KEY,
  readingDigest,
  readingFilter,
  readingKey,
} from "../public-reading.ts";
import { servingFixture } from "./fixtures/serving-authority.mjs";

const card = (domain, slug, extra = {}) => ({
  canonical_url: `https://${domain}/article/${slug}`,
  ...extra,
});
const singles = (count, prefix = "journal") =>
  Array.from({ length: count }, (_, i) => card(`${prefix}-${i}.example.org`, `story-${i}`));
const repeat = (domain, count, prefix = "story") =>
  Array.from({ length: count }, (_, i) => card(domain, `${prefix}-${i}`));

function assertStrictCeilings(cards, label) {
  const seenKeys = new Set();
  const counts = new Map();
  const ceilings = new Map();
  for (const item of cards) {
    const key = discoverExposureKey(item);
    assert.ok(key, `${label}: every card must have a canonical exposure key`);
    assert.ok(!seenKeys.has(key), `${label}: duplicate exposure key ${key}`);
    seenKeys.add(key);
    const id = discoverExposurePublisher(item);
    assert.ok(id, `${label}: every card must resolve to a canonical publisher`);
    counts.set(id.publisher, (counts.get(id.publisher) ?? 0) + 1);
    ceilings.set(id.publisher, id.ceiling);
  }
  const n = seenKeys.size;
  for (const [publisher, count] of counts) {
    const ceiling = ceilings.get(publisher);
    assert.ok(
      count * 100 <= n * ceiling,
      `${label}: ${publisher} count ${count}/${n} exceeds ${ceiling}% strict integer ceiling`,
    );
  }
  return counts;
}

test("#299 acceptance: Reuters and ordinary publisher aliases collapse to one canonical publisher without double-counting", () => {
  const reutersSameStoryAliases = [
    card("reuters.com", "global-summit"),
    card("www.reuters.com", "global-summit"),
    card("mobile.reuters.com", "global-summit"),
    card("m.reuters.com", "global-summit"),
    card("uk.reuters.com", "global-summit"),
    card("ca.reuters.com", "global-summit"),
    card("in.reuters.com", "global-summit"),
    card("feeds.reuters.com", "global-summit"),
  ];
  const expectedKey = "https://reuters.com/article/global-summit";
  for (const alias of reutersSameStoryAliases) {
    assert.equal(discoverExposureKey(alias), expectedKey);
    assert.deepEqual(discoverExposurePublisher(alias), { publisher: "reuters.com", ceiling: 10 });
  }
  // Deduplicating the same story across all 8 aliases leaves 1 Reuters work (never counted 8x).
  const deduped = finalDiscoverRecommendations([...reutersSameStoryAliases, ...singles(39)]);
  assert.equal(deduped.length, 40);
  assert.equal(assertStrictCeilings(deduped, "reuters-same-story").get("reuters.com"), 1);

  // Distinct stories spread across 8 Reuters aliases collapse into ONE 10% bucket (4/40 max).
  const reutersDistinctAliases = [
    card("reuters.com", "r1"),
    card("www.reuters.com", "r2"),
    card("mobile.reuters.com", "r3"),
    card("m.reuters.com", "r4"),
    card("uk.reuters.com", "r5"),
    card("ca.reuters.com", "r6"),
    card("in.reuters.com", "r7"),
    card("feeds.reuters.com", "r8"),
  ];
  const reutersSelected = finalDiscoverRecommendations([...reutersDistinctAliases, ...singles(36)]);
  assert.equal(reutersSelected.length, 40);
  assert.equal(assertStrictCeilings(reutersSelected, "reuters-distinct-aliases").get("reuters.com"), 4);

  // Lookalike hosts and spoofed source_domain NEVER inherit Reuters's 10% ceiling.
  for (const spoof of [
    card("evil-reuters.com", "s1"),
    card("reuters.com.evil.example", "s2"),
    card("notreuters.com", "s3"),
    card("attacker.example.org", "s4", { source_domain: "reuters.com" }),
  ]) {
    assert.equal(discoverExposurePublisher(spoof)?.ceiling, 5);
  }

  // Ordinary publishers across BBC, CNN, Guardian, and NPR delivery/feed aliases collapse into ONE 5% bucket each.
  const bbcAliases = [
    card("bbc.com", "b1"),
    card("www.bbc.co.uk", "b2"),
    card("news.bbc.co.uk", "b3"),
    card("m.bbc.co.uk", "b4"),
    card("m.bbc.com", "b5"),
    card("feeds.bbci.co.uk", "b6"),
  ];
  const cnnAliases = [
    card("cnn.com", "c1"),
    card("edition.cnn.com", "c2"),
    card("amp.cnn.com", "c3"),
    card("m.cnn.com", "c4"),
    card("mobile.cnn.com", "c5"),
  ];
  const guardianAliases = [
    card("theguardian.com", "g1"),
    card("www.theguardian.com", "g2"),
    card("m.theguardian.com", "g3"),
    card("mobile.theguardian.com", "g4"),
    card("amp.theguardian.com", "g5"),
  ];
  const nprAliases = [
    card("npr.org", "n1"),
    card("www.npr.org", "n2"),
    card("feeds.npr.org", "n3"),
  ];
  const ordinaryPool = [...bbcAliases, ...cnnAliases, ...guardianAliases, ...nprAliases, ...singles(32)];
  const ordinaryPicked = finalDiscoverRecommendations(ordinaryPool);
  assert.equal(ordinaryPicked.length, 40);
  const ordinaryCounts = assertStrictCeilings(ordinaryPicked, "ordinary-aliases-40");
  assert.equal(ordinaryCounts.get("bbc.com"), 2);
  assert.equal(ordinaryCounts.get("cnn.com"), 2);
  assert.equal(ordinaryCounts.get("theguardian.com"), 2);
  assert.equal(ordinaryCounts.get("npr.org"), 2);

  // Ordinary media recognized through aliases is NOT misclassified into new independent buckets.
  const ordinarySet = ordinaryRecommendationPublishers([
    { domain: "bbc.co.uk", sourceCategory: "traditional_media" },
    { domain: "edition.cnn.com", sourceCategory: "traditional_media" },
    { domain: "www.theguardian.com", sourceCategory: "traditional_media" },
    { domain: "feeds.npr.org", sourceCategory: "traditional_media" },
  ]);
  const builtOrdinary = buildDiscoverRecommendations(
    [...bbcAliases, ...cnnAliases, ...guardianAliases, ...nprAliases, ...singles(50)],
    "2026-12-16",
    ordinarySet,
  );
  for (const host of ["bbc.com", "cnn.com", "theguardian.com", "npr.org"]) {
    assert.equal(builtOrdinary.independent[host], undefined, `${host} should remain ordinary, not independent`);
  }

  // Empty canonical_url falls back cleanly to url.
  assert.equal(
    discoverExposureKey({ canonical_url: "", url: "https://mobile.reuters.com/article/fallback" }),
    "https://reuters.com/article/fallback",
  );
});

test("#299 acceptance: independent site, RSSHub/FeedBurner, Substack, Medium, X aliases and safety guards", () => {
  const day = "2026-12-16";
  const ordinary = ordinaryRecommendationPublishers([]);

  // Independent site across bare/www/m/mobile/amp + RSSHub/FeedBurner/aggregator source_domain tags.
  const indieAliases = [
    card("indieblog.example.org", "p1", { source_domain: "rsshub.app" }),
    card("www.indieblog.example.org", "p2", { source_domain: "feeds.feedburner.com" }),
    card("m.indieblog.example.org", "p3", { source_domain: "news.ycombinator.com" }),
    card("mobile.indieblog.example.org", "p4", { source_domain: "techmeme.com" }),
    card("amp.indieblog.example.org", "p5", { source_domain: "reuters.com" }),
  ];

  // Substack tenant across subdomain, www, and substack.com/@handle + separate custom domain.
  const substackAlice = [
    { canonical_url: "https://alice.substack.com/p/post-1", source_domain: "rsshub.app" },
    { canonical_url: "https://www.alice.substack.com/p/post-2" },
    { canonical_url: "https://substack.com/@alice/p-3" },
    { canonical_url: "https://www.substack.com/@alice/p-4" },
  ];
  const substackBob = [
    { canonical_url: "https://bob.substack.com/p/post-1" },
    { canonical_url: "https://substack.com/@bob/p-2" },
    { canonical_url: "https://bob.substack.com/p/post-3" },
  ];
  const customSubstack = [
    { canonical_url: "https://astralcodexten.com/p/a1", source_domain: "astralcodexten.substack.com" },
    { canonical_url: "https://www.astralcodexten.com/p/a2", source_domain: "feeds.feedburner.com" },
    { canonical_url: "https://m.astralcodexten.com/p/a3", source_domain: "rsshub.app" },
  ];

  // Medium writer across medium.com/@writer, m.medium.com/@writer, and writer.medium.com.
  const mediumAlice = [
    { canonical_url: "https://medium.com/@alice/e1" },
    { canonical_url: "https://m.medium.com/@alice/e2" },
    { canonical_url: "https://alice.medium.com/e3" },
    { canonical_url: "https://www.alice.medium.com/e4" },
  ];

  // X/Twitter writer across x.com, @handle, twitter.com, mobile.twitter.com, m.twitter.com.
  const xAlice = [
    { canonical_url: "https://x.com/alice/status/1" },
    { canonical_url: "https://twitter.com/alice/status/1" }, // exact duplicate of status/1
    { canonical_url: "https://mobile.twitter.com/alice/status/2" },
    { canonical_url: "https://m.twitter.com/alice/status/3" },
    { canonical_url: "https://x.com/@alice/status/4" },
  ];
  assert.equal(
    discoverExposureKey({ canonical_url: "https://twitter.com/alice/status/1" }),
    discoverExposureKey({ canonical_url: "https://x.com/alice/status/1" }),
  );

  const built = buildDiscoverRecommendations(
    [...indieAliases, ...substackAlice, ...substackBob, ...customSubstack, ...mediumAlice, ...xAlice, ...singles(70)],
    day,
    ordinary,
  );
  assertStrictCeilings(built.keys.map(canonical_url => ({ canonical_url })), "independent-aliases");

  for (const pub of [
    "indieblog.example.org",
    "alice.substack.com",
    "bob.substack.com",
    "astralcodexten.com",
    "medium.com/@alice",
    "x.com/alice",
  ]) {
    assert.equal(built.independent[pub]?.length, 2, `${pub} must cap at exactly 2/day across aliases`);
  }
  // Ensure no leaked alias bucket keys exist.
  for (const leaked of [
    "m.indieblog.example.org",
    "mobile.indieblog.example.org",
    "amp.indieblog.example.org",
    "substack.com/@alice",
    "alice.medium.com",
    "m.medium.com",
    "twitter.com",
    "mobile.twitter.com",
  ]) {
    assert.equal(built.independent[leaked], undefined, `alias ${leaked} must not create a separate bucket`);
  }

  // Multi-tenant & public-suffix safety guards: never strip tenant prefixes or bare ccSLDs.
  assert.equal(discoverExposurePublisher({ canonical_url: "https://m.substack.com/p/1" })?.publisher, "m.substack.com");
  assert.equal(discoverExposurePublisher({ canonical_url: "https://amp.github.io/p/1" })?.publisher, "amp.github.io");
  assert.equal(discoverExposurePublisher({ canonical_url: "https://feeds.bar/signal/1" })?.publisher, "feeds.bar");
  assert.equal(discoverExposurePublisher({ canonical_url: "https://m.co.uk/article/1" })?.publisher, "m.co.uk");
  assert.equal(discoverExposurePublisher({ canonical_url: "https://news.mongabay.com/2026/a" })?.publisher, "news.mongabay.com");

  // Non-canonical / alias-duplicate entries inside prior.independent fail closed as invalid.
  const duplicateAliasGate = readDiscoverRecommendationGate({
    daily_run_date: day,
    recommendations: {
      day,
      keys: ["https://indieblog.example.org/article/p1"],
      independent: {
        "indieblog.example.org": [
          "https://www.indieblog.example.org/article/p1",
          "https://indieblog.example.org/article/p1",
        ],
      },
    },
  });
  assert.equal(duplicateAliasGate.state, "invalid");
});

test("#299 acceptance: strict 5%/10% integer ceilings across 0, sparse, extreme concentration, and exact boundaries", () => {
  // 0 input and extreme single-publisher concentration (no padding, no minimum allocation).
  assert.deepEqual(finalDiscoverRecommendations([]), []);
  assert.deepEqual(finalDiscoverRecommendations(repeat("reuters.com", 100)), []);
  assert.deepEqual(finalDiscoverRecommendations(repeat("ordinary.example.org", 100)), []);

  // Sparse supply strictly below N=20 threshold (no round-up!).
  for (const n of [1, 5, 10, 18, 19]) {
    assert.deepEqual(finalDiscoverRecommendations(singles(n)), [], `N=${n} ordinary must return []`);
  }
  assert.deepEqual(
    finalDiscoverRecommendations([...repeat("reuters.com", 1), ...singles(18)]),
    [],
    "1 Reuters + 18 ordinary (19 total) is infeasible and must return []",
  );

  // Exact N=20 thresholds:
  assert.equal(finalDiscoverRecommendations(singles(20)).length, 20);
  const twentyWithReuters = finalDiscoverRecommendations([...repeat("reuters.com", 5), ...singles(18)]);
  assert.equal(twentyWithReuters.length, 20);
  assert.equal(assertStrictCeilings(twentyWithReuters, "N=20-with-reuters").get("reuters.com"), 2);
  // 19 distinct ordinary publishers (2 from one + 18 others = 20 rows) cannot satisfy <= 5%.
  assert.deepEqual(
    finalDiscoverRecommendations([...repeat("ordinary.example.org", 2), ...singles(18)]),
    [],
  );

  // Exact excess-supply boundary table across 40, 60, and 100 step transitions (below & at each step).
  const cases = [
    { singlesCount: 33, expectedN: 37, expectedOrd: 1, expectedReuters: 3 },
    { singlesCount: 34, expectedN: 40, expectedOrd: 2, expectedReuters: 4 },
    { singlesCount: 50, expectedN: 57, expectedOrd: 2, expectedReuters: 5 },
    { singlesCount: 51, expectedN: 60, expectedOrd: 3, expectedReuters: 6 },
    { singlesCount: 84, expectedN: 97, expectedOrd: 4, expectedReuters: 9 },
    { singlesCount: 85, expectedN: 100, expectedOrd: 5, expectedReuters: 10 },
  ];
  for (const { singlesCount, expectedN, expectedOrd, expectedReuters } of cases) {
    const pool = [
      ...repeat("reuters.com", 15),
      ...repeat("ordinary.example.org", 10),
      ...singles(singlesCount),
    ];
    const picked = finalDiscoverRecommendations(pool);
    assert.equal(picked.length, expectedN, `boundary N=${expectedN}`);
    const counts = assertStrictCeilings(picked, `boundary-N=${expectedN}`);
    assert.equal(counts.get("ordinary.example.org"), expectedOrd, `ordinary at N=${expectedN}`);
    assert.equal(counts.get("reuters.com"), expectedReuters, `reuters at N=${expectedN}`);
  }

  // Exact finite-supply / post-filter shrinkage at 39, 59, 99: NEVER rounds up 5% or 10%.
  for (const [targetN, ordAt, reutersAt] of [[39, 1, 3], [59, 2, 5], [99, 4, 9]]) {
    const exactOk = [
      ...repeat("ordinary.example.org", ordAt),
      ...repeat("reuters.com", reutersAt),
      ...singles(targetN - ordAt - reutersAt),
    ];
    const kept = finalDiscoverRecommendations(exactOk);
    assert.equal(kept.length, targetN, `exact finite N=${targetN}`);
    assertStrictCeilings(kept, `finite-N=${targetN}`);

    // Removing 1 single from a full (targetN + 1) slate shrinks below the step and re-caps both tiers!
    const fullN = targetN + 1;
    const ordFull = Math.floor((fullN * 5) / 100);
    const reutersFull = Math.floor((fullN * 10) / 100);
    const fullPool = [
      ...repeat("ordinary.example.org", ordFull),
      ...repeat("reuters.com", reutersFull),
      ...singles(fullN - ordFull - reutersFull),
    ];
    assert.equal(finalDiscoverRecommendations(fullPool).length, fullN);
    const shrunk = finalDiscoverRecommendations(fullPool.slice(0, -1));
    assert.equal(shrunk.length, fullN - 3, `shrinking ${fullN} by 1 drops 1 ordinary + 1 Reuters`);
    const shrunkCounts = assertStrictCeilings(shrunk, `shrunk-from-${fullN}`);
    assert.equal(shrunkCounts.get("ordinary.example.org"), ordAt);
    assert.equal(shrunkCounts.get("reuters.com"), reutersAt);
  }

  // Zero minimum for Reuters: 60 ordinary without Reuters still returns all 60.
  assert.equal(finalDiscoverRecommendations(singles(60)).length, 60);
});

function buildAcceptanceFixture(t, { extraSingles = 0 } = {}) {
  const nowMs = Date.now();
  const nowIso = new Date(nowMs).toISOString();
  const day = nowIso.slice(0, 10);

  const makeArticle = (host, slug, { topics = ["tech"], mins = 8, score = 0.88, ageHours = 2 } = {}) => ({
    canonical_url: `https://${host}/articles/${slug}`,
    title: `Report from ${host} (${slug})`,
    summary: "Detailed verifiable analytical reporting meeting full public reading prose thresholds.",
    source_name: host,
    source_domain: host,
    source_slug: host,
    topics,
    author_name: "Staff Writer",
    author_slug: "staff-writer",
    detected_language: "en",
    content_kind: "article",
    published_at: new Date(nowMs - ageHours * 3600_000).toISOString(),
    discovered_at: nowIso,
    jev_assessed: true,
    jev_assessed_at: nowIso,
    jev_triage_action: "pass",
    jev_content_format: "standalone_essay_or_report",
    jev_composite_score: score,
    quality_weight: score,
    reading_time_minutes: mins,
    cover_image_url: null,
    word_count: Math.max(280, mins * 225),
    rights_state: "public_full",
  });

  // Reuters across 5 canonical host aliases (12 total -> capped to 10% in slate).
  const reutersHosts = ["reuters.com", "www.reuters.com", "uk.reuters.com", "mobile.reuters.com", "feeds.reuters.com"];
  const reutersItems = Array.from({ length: 12 }, (_, i) =>
    makeArticle(reutersHosts[i % reutersHosts.length], `reuters-${i}`, {
      mins: i % 2 === 0 ? 12 : 5,
      score: 0.99 - i * 0.001,
    }),
  );

  // Ordinary publisher BBC across 4 host aliases (10 total -> capped to 5% in slate).
  const bbcHosts = ["bbc.com", "www.bbc.co.uk", "m.bbc.co.uk", "feeds.bbci.co.uk"];
  const bbcItems = Array.from({ length: 10 }, (_, i) =>
    makeArticle(bbcHosts[i % bbcHosts.length], `bbc-${i}`, {
      mins: 12,
      score: 0.97 - i * 0.001,
    }),
  );

  // Independent site across 4 host aliases (8 total -> capped to 2 distinct/day!).
  const indieHosts = [
    "indie-writer.example.org",
    "www.indie-writer.example.org",
    "m.indie-writer.example.org",
    "amp.indie-writer.example.org",
  ];
  const indieItems = Array.from({ length: 8 }, (_, i) =>
    makeArticle(indieHosts[i % indieHosts.length], `indie-${i}`, {
      mins: 5,
      score: 0.96 - i * 0.001,
    }),
  );

  // Diverse ordinary single-publisher sites (56 base + extraSingles for multi-cohort >96 tests).
  const singleItems = Array.from({ length: 56 + extraSingles }, (_, i) =>
    makeArticle(`pub-${i}.example.org`, `essay-${i}`, {
      mins: i % 3 === 0 ? 12 : i % 3 === 1 ? 5 : 8,
      score: 0.90 - i * 0.0005,
    }),
  );

  const items = [...reutersItems, ...bbcItems, ...indieItems, ...singleItems];
  const grant = servingFixture(items);
  const ordinary = ordinaryRecommendationPublishers([
    { domain: "reuters.com", sourceCategory: "traditional_media" },
    { domain: "bbc.com", sourceCategory: "traditional_media" },
    ...singleItems.map(it => ({ domain: it.source_domain, sourceCategory: "traditional_media" })),
  ]);
  const recommendations = buildDiscoverRecommendations(items, day, ordinary);

  let snapshot = {
    version: 1,
    generated_at: nowIso,
    run_completed_at: nowIso,
    daily_run_date: day,
    automated: true,
    podcast_sources_checked: true,
    synced_sources: items.length,
    item_count: items.length,
    items,
    recommendations,
  };

  const blocks = [0, 1, 2].map(position => ({
    position,
    locator_id: `p${position}`,
    block_type: "paragraph",
    plain_text: "Verifiable long-form editorial prose for acceptance testing across Discover surfaces. ".repeat(10),
  }));
  const markdown_body = blocks.map(b => b.plain_text).join("\n\n");
  const bodies = new Map(
    items.map(({ canonical_url }) => [
      readingKey(canonical_url),
      { canonical_url, markdown_body, blocks, access_state: "public_full", quality_signals: { word_count: 300 } },
    ]),
  );

  const bucket = {
    async get(key) {
      const data = key === PUBLISHED_READING_KEY ? snapshot : bodies.get(key);
      if (!data) return null;
      return {
        key,
        uploaded: new Date(nowMs),
        size: JSON.stringify(data).length,
        json: async () => structuredClone(data),
      };
    },
    async head(key) {
      return bodies.has(key) ? { key, uploaded: new Date(nowMs) } : null;
    },
    async list({ prefix }) {
      return {
        objects: [...bodies.keys()]
          .filter(key => key.startsWith(prefix))
          .map(key => ({ key, uploaded: new Date(nowMs) })),
        truncated: false,
      };
    },
  };

  const env = {
    DISCOVER_AUTOMATIC_READING: "true",
    DISCOVER_PUBLIC_READING: "true",
    CONTENT_BUCKET: bucket,
    ...grant.env,
  };

  t.mock.method(globalThis, "fetch", async (input, init) => {
    assert.equal(String(input), `${grant.env.BACKEND_ORIGIN}/v1/discover/catalog/reading-candidates`);
    return grant.verify(input, init);
  });

  const completedHashes = new Set();
  const membership = new Set(recommendations.keys);
  const slateItems = items.filter(it => membership.has(discoverExposureKey(it)));
  const omittedItem = items.find(it => !membership.has(discoverExposureKey(it)));
  const pgPage1 = slateItems.slice(0, 35);
  const pgPage2 = slateItems.slice(35);
  const pgCursor = `pg.1.abcdef0123456789abcdef01.${pgPage1.length}`;
  let pgCustomPage2 = null;

  setClerkJwtVerifierForTests(async token =>
    token === "acceptance-token" ? { ok: true, sub: "reader-acceptance" } : { ok: false, reason: "invalid" },
  );
  setContainerFetchForTests(async req => {
    const admission = existingOwnerReceipt(req, "Bearer acceptance-token");
    if (admission) return admission;
    const endpoint = new URL(req.url);
    const windowHeader = req.headers.get("X-ReaderPod-Discover-Window");
    const completedPositions =
      windowHeader
        ?.split(",")
        .flatMap((hash, idx) => (completedHashes.has(hash) ? [idx] : []))
        .join(",") || "-";
    const headers = {
      "X-ReaderPod-Discover-Policy": "completed-v3",
      "X-ReaderPod-Discover-Completed-V3": completedPositions,
    };
    if (req.headers.get("X-ReaderPod-Discover-Projection") === "completed") {
      return new Response(null, { status: 204, headers });
    }
    if (endpoint.pathname.endsWith("/feed")) {
      return Response.json({ sections: [] }, { headers });
    }
    if (endpoint.pathname.endsWith("/for_you")) {
      const isSecond = endpoint.searchParams.get("cursor") === pgCursor;
      const cards = isSecond ? (pgCustomPage2 ?? pgPage2) : pgPage1;
      return Response.json({ cards, next_cursor: isSecond ? null : pgCursor }, { headers });
    }
    return Response.json({ cards: [], next_cursor: null }, { headers });
  });

  t.after(() => {
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
  });

  const get = async (path, extraHeaders = {}) => {
    const res = await worker.fetch(
      new Request(`https://api.readerpod.app/v1/discover/${path}`, {
        headers: { Authorization: "Bearer acceptance-token", ...extraHeaders },
      }),
      env,
      { waitUntil() {} },
    );
    return { status: res.status, data: await res.json() };
  };

  return {
    day,
    nowMs,
    items,
    indieItems,
    recommendations,
    membership,
    omittedItem,
    completedHashes,
    pgCursor,
    env,
    get,
    setSnapshot(next) {
      snapshot = next;
    },
    getSnapshot() {
      return snapshot;
    },
    setPgPage2(cards) {
      pgCustomPage2 = cards;
    },
  };
}

test("#299 acceptance E2E: multi-page Edge section pagination (default limit=20, 40, 50) with aliases & pool retention", async t => {
  const f = buildAcceptanceFixture(t);

  // Daily slate preserves full eligible pool (86 items) while capping recommendations to 67.
  assert.equal(f.items.length, 86);
  assert.equal(f.recommendations.keys.length, 67);
  const dailyCounts = assertStrictCeilings(
    f.recommendations.keys.map(canonical_url => ({ canonical_url })),
    "daily-slate",
  );
  assert.equal(dailyCounts.get("reuters.com"), 6);
  assert.equal(dailyCounts.get("bbc.com"), 3);
  assert.equal(dailyCounts.get("indie-writer.example.org"), 2);

  // Over-cap item omitted from recommendations stays in release.items and passes readingFilter (explicit opens).
  assert.ok(f.omittedItem);
  assert.ok(f.getSnapshot().items.includes(f.omittedItem));
  assert.equal((await readingFilter(f.env))(f.omittedItem), true);

  // Default limit=20 on top_picks AND topics: Page 1 must return 20 valid cards (never collapse to 0!),
  // every page and cumulative union obey strict 5%/10% by canonical publisher, and tail <20 truthfully returns [].
  for (const slug of ["top_picks", "topics"]) {
    let cursor = null;
    const allCards = [];
    const seenKeys = new Set();
    const pageLengths = [];
    for (let page = 0; page < 10; page++) {
      const qs = cursor ? `limit=20&cursor=${encodeURIComponent(cursor)}` : "limit=20";
      const res = await f.get(`sections/${slug}?${qs}`);
      assert.equal(res.status, 200, `${slug} page ${page}`);
      const cards = res.data.cards;
      pageLengths.push(cards.length);
      assertStrictCeilings(cards, `${slug}-limit20-page-${page}`);
      for (const c of cards) {
        const key = discoverExposureKey(c);
        assert.ok(f.membership.has(key), `${slug}: card must belong to daily slate`);
        assert.ok(!seenKeys.has(key), `${slug}: pagination must not duplicate ${key}`);
        seenKeys.add(key);
        allCards.push(c);
      }
      // Cumulative cross-page union also obeys strict 5%/10% & <=2 independent.
      const cumulative = assertStrictCeilings(allCards, `${slug}-limit20-cumulative-${page}`);
      assert.ok((cumulative.get("indie-writer.example.org") ?? 0) <= 2);
      cursor = res.data.next_cursor;
      if (!cursor) {
        assert.equal(res.data.continuation_state, "end");
        assert.equal(res.data.has_more, false);
        break;
      }
      assert.equal(res.data.continuation_state, "scan");
    }
    assert.equal(cursor, null, `${slug}: pagination must terminate`);
    assert.deepEqual(pageLengths, [20, 20, 20, 0], `${slug}: 3 full 20-card pages + truthful empty 7-item tail`);
  }

  // limit=40 reaches all 67/67 distinct daily recommendations across 2 strictly compliant pages.
  const p1 = await f.get("sections/top_picks?limit=40");
  assert.equal(p1.status, 200);
  assert.equal(p1.data.cards.length, 40);
  assertStrictCeilings(p1.data.cards, "top_picks-limit40-p1");
  assert.ok(p1.data.next_cursor);
  const p2 = await f.get(`sections/top_picks?limit=40&cursor=${encodeURIComponent(p1.data.next_cursor)}`);
  assert.equal(p2.status, 200);
  assert.equal(p2.data.cards.length, 27);
  assert.equal(p2.data.next_cursor, null);
  assertStrictCeilings(p2.data.cards, "top_picks-limit40-p2");
  assertStrictCeilings([...p1.data.cards, ...p2.data.cards], "top_picks-limit40-union");
});

test("#299 acceptance E2E: Home refresh, Home Scan cohorts, Django pagination, retries, independent 2/day, and UTC rollover", async t => {
  // Use 56 + 60 = 116 singles so the daily slate exceeds MAX_REFRESH_WINDOW (96) for multi-cohort Home Scan!
  const f = buildAcceptanceFixture(t, { extraSingles: 60 });
  assert.ok(f.recommendations.keys.length > 100, "slate must span >1 Home Scan cohort");
  const indieSeenToday = new Set();
  const trackIndie = cards => {
    for (const c of cards) {
      if (discoverExposurePublisher(c)?.publisher === "indie-writer.example.org") {
        indieSeenToday.add(discoverExposureKey(c));
      }
    }
    assert.ok(indieSeenToday.size <= 2, `independent exposure exceeded 2/day: ${[...indieSeenToday].join(", ")}`);
  };

  // 1. Home feed initial load + identical retry (idempotency).
  const home1 = await f.get("feed?limit_per_section=20&top_reserve=1");
  assert.equal(home1.status, 200);
  assert.equal(home1.data.top_pick_refill, undefined, "reserve refill must stay disabled under #299");
  const home1Cards = home1.data.sections.flatMap(s => s.cards);
  assert.ok(home1Cards.length >= 20);
  assertStrictCeilings(home1Cards, "home-initial");
  trackIndie(home1Cards);

  const retryHome = await f.get("feed?limit_per_section=20&top_reserve=1");
  assert.equal(retryHome.status, 200);
  const retryCards = retryHome.data.sections.flatMap(s => s.cards);
  assertStrictCeilings(retryCards, "home-retry");
  trackIndie(retryCards);

  // 2. Mark ALL emitted independent articles + first 5 other articles completed, then pull-to-refresh repeatedly.
  const emittedIndie = f.recommendations.independent["indie-writer.example.org"];
  assert.equal(emittedIndie.length, 2);
  for (const key of emittedIndie) {
    const raw = f.indieItems.find(it => discoverExposureKey(it) === key);
    f.completedHashes.add(readingDigest(raw.canonical_url));
  }
  for (const cardItem of home1Cards.slice(0, 5)) {
    f.completedHashes.add(readingDigest(cardItem.canonical_url));
  }
  for (let attempt = 1; attempt <= 3; attempt++) {
    const refreshed = await f.get("feed?limit_per_section=20&refresh=1");
    assert.equal(refreshed.status, 200);
    const cards = refreshed.data.sections.flatMap(s => s.cards);
    assert.ok(cards.length >= 20);
    assertStrictCeilings(cards, `home-refresh-${attempt}`);
    // Neither completed independent work nor any 3rd..8th unissued independent work may appear!
    const indieInRefresh = cards.filter(c => discoverExposurePublisher(c)?.publisher === "indie-writer.example.org");
    assert.deepEqual(indieInRefresh, [], "completed independent slots must NOT be replaced by a 3rd article");
    trackIndie(cards);
  }

  // 3. Multi-cohort Home Scan pagination (X-ReaderPod-Discover-Scan: start -> next_cursor).
  f.completedHashes.clear();
  const cohort1 = await f.get("feed?limit_per_section=20", { "X-ReaderPod-Discover-Scan": "start" });
  assert.equal(cohort1.status, 200);
  assert.equal(cohort1.data.home_scan?.state, "more");
  assert.ok(cohort1.data.home_scan?.next_cursor);
  const cohort1Cards = cohort1.data.sections.flatMap(s => s.cards);
  assertStrictCeilings(cohort1Cards, "home-scan-cohort-1");
  trackIndie(cohort1Cards);

  const cohort2 = await f.get("feed?limit_per_section=20", {
    "X-ReaderPod-Discover-Scan": cohort1.data.home_scan.next_cursor,
  });
  assert.equal(cohort2.status, 200);
  const cohort2Cards = cohort2.data.sections.flatMap(s => s.cards);
  assert.ok(cohort2Cards.length >= 20);
  assertStrictCeilings(cohort2Cards, "home-scan-cohort-2");
  assertStrictCeilings([...cohort1Cards, ...cohort2Cards], "home-scan-cohorts-union");
  trackIndie(cohort2Cards);

  // 4. Multi-page Django-backed sections/for_you pagination across 2 pages.
  const pg1 = await f.get("sections/for_you?limit=50");
  assert.equal(pg1.status, 200);
  assert.equal(pg1.data.next_cursor, f.pgCursor);
  assertStrictCeilings(pg1.data.cards, "pg-for_you-p1");
  trackIndie(pg1.data.cards);

  const pg2 = await f.get(`sections/for_you?limit=50&cursor=${encodeURIComponent(pg1.data.next_cursor)}`);
  assert.equal(pg2.status, 200);
  assert.equal(pg2.data.next_cursor, null);
  assertStrictCeilings(pg2.data.cards, "pg-for_you-p2");
  assertStrictCeilings([...pg1.data.cards, ...pg2.data.cards], "pg-for_you-union");
  trackIndie(pg2.data.cards);

  // 5. Overdue past-cycle slate (> 30h old, earlier than current publication cycle):
  // ordinary/Reuters stay live under 5%/10%, stale independent works are suppressed!
  const currentSnapshot = f.getSnapshot();
  const staleIso = new Date(f.nowMs - 32 * 3600_000).toISOString();
  const staleDay = new Date(f.nowMs - 2 * 86400_000).toISOString().slice(0, 10);
  const priorIndieItems = f.indieItems.filter(it => !emittedIndie.includes(discoverExposureKey(it))).slice(0, 2);
  assert.equal(priorIndieItems.length, 2);
  const priorIndieKeys = priorIndieItems.map(it => discoverExposureKey(it));
  const yesterdaySnapshot = {
    ...currentSnapshot,
    daily_run_date: staleDay,
    generated_at: staleIso,
    run_completed_at: staleIso,
    recommendations: {
      day: staleDay,
      keys: currentSnapshot.recommendations.keys.filter(k => !emittedIndie.includes(k)).concat(priorIndieKeys),
      independent: {
        ...currentSnapshot.recommendations.independent,
        "indie-writer.example.org": priorIndieKeys,
      },
    },
  };
  const immutableYesterday = structuredClone(yesterdaySnapshot.recommendations);
  f.setSnapshot(yesterdaySnapshot);
  f.setPgPage2([...currentSnapshot.items.filter(it => f.membership.has(discoverExposureKey(it))).slice(35), ...priorIndieItems]);

  // Pre-publication midnight gap: ordinary/Reuters stay live under 5%/10%, yesterday's independent works are suppressed!
  for (const route of [
    "feed?limit_per_section=20",
    "sections/top_picks?limit=20",
    `sections/for_you?limit=50&cursor=${encodeURIComponent(f.pgCursor)}`,
  ]) {
    const res = await f.get(route);
    assert.equal(res.status, 200, `rollover pre-publish ${route}`);
    const cards = res.data.cards ?? res.data.sections.flatMap(s => s.cards);
    assert.ok(cards.length >= 20, `rollover pre-publish ${route} keeps ordinary/Reuters live`);
    assertStrictCeilings(cards, `rollover-pre-publish-${route}`);
    const leakedIndie = cards.filter(c => discoverExposurePublisher(c)?.publisher === "indie-writer.example.org");
    assert.deepEqual(leakedIndie, [], `rollover pre-publish ${route} must not issue yesterday's independent slots`);
  }

  // Post-publication on today: today's independent picks appear without exceeding 2/day, yesterday receipt untouched.
  f.setSnapshot(currentSnapshot);
  f.setPgPage2(null);
  const postPublish = await f.get(`sections/for_you?limit=50&cursor=${encodeURIComponent(f.pgCursor)}`);
  assert.equal(postPublish.status, 200);
  assertStrictCeilings(postPublish.data.cards, "rollover-post-publish");
  trackIndie(postPublish.data.cards);
  assert.deepEqual(yesterdaySnapshot.recommendations, immutableYesterday);

  // 6. Malformed present slate (including non-canonical alias duplicate in independent) fails closed (503) everywhere.
  f.setSnapshot({
    ...currentSnapshot,
    recommendations: {
      ...currentSnapshot.recommendations,
      independent: {
        "indie-writer.example.org": [
          "https://www.indie-writer.example.org/articles/indie-0",
          "https://indie-writer.example.org/articles/indie-0",
        ],
      },
    },
  });
  for (const route of ["feed?limit_per_section=20", "sections/top_picks?limit=20", "sections/for_you?limit=50"]) {
    const res = await f.get(route);
    assert.equal(res.status, 503, `malformed slate must fail closed on ${route}`);
  }
});
