import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  applySignalToProfile,
  buildSectionItems,
  computeExposureFatiguePenalty,
  handleDiscoverFeed,
  handleDiscoverSignals,
  mergeBackendPersonalizedDiscoverFeed,
  resetDiscoverCacheForTests,
} from "../discover.ts";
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
  DEFAULT_DISCOVER_OPERATING_POLICY,
  invalidateDiscoverOperatingPolicyCache,
  loadDiscoverOperatingPolicy,
} from "../discover-operating-policy.ts";
import { discoverCatalogWitnessKey, DISCOVER_CATALOG_R2_KEY } from "../discover-metadata.ts";
import {
  isFreshProof,
  prepareBoundedReadingFilter,
  matchesReadingBody,
  PUBLISHED_READING_KEY,
  publishedReading,
  READING_PREFIX,
  READING_TTL,
  readingDigest,
  readingKey,
} from "../public-reading.ts";
import { revalidateArticles } from "../reading-catalog.ts";
import { rssOnlyOrigins } from "../rss-only.ts";
import {
  applyStagingEnvironmentIsolation,
  createStagingReadOnlyOverlayBucket,
  isProdAuthoritativeZoneAKey,
  isPublicZoneAReadThroughKey,
} from "../staging-r2-overlay.ts";

function makeCasMemoryR2Bucket(initial = {}) {
  const store = new Map();
  let versionCounter = 0;
  for (const [k, v] of Object.entries(initial)) {
    const raw = typeof v === "string" ? v : v.body;
    const uploaded = typeof v === "string" ? new Date() : (v.uploaded ?? new Date());
    versionCounter += 1;
    store.set(k, {
      body: raw,
      etag: `etag-${versionCounter}`,
      uploaded,
      customMetadata: typeof v === "string" ? {} : (v.customMetadata ?? {}),
    });
  }
  return {
    store,
    headCalls: [],
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      return {
        key,
        etag: entry.etag,
        uploaded: entry.uploaded,
        customMetadata: entry.customMetadata,
        size: Buffer.byteLength(entry.body),
        text: async () => entry.body,
        json: async () => JSON.parse(entry.body),
        arrayBuffer: async () => new TextEncoder().encode(entry.body).buffer,
      };
    },
    async head(key) {
      this.headCalls.push(key);
      const entry = store.get(key);
      if (!entry) return null;
      return {
        key,
        etag: entry.etag,
        uploaded: entry.uploaded,
        customMetadata: entry.customMetadata,
        size: Buffer.byteLength(entry.body),
      };
    },
    async put(key, value, options = {}) {
      const existing = store.get(key);
      if (options.onlyIf?.etagMatches && existing?.etag !== options.onlyIf.etagMatches) {
        return null;
      }
      if (options.onlyIf?.etagDoesNotMatch === "*" && existing) {
        return null;
      }
      const raw = typeof value === "string" ? value : JSON.stringify(value);
      versionCounter += 1;
      const entry = {
        body: raw,
        etag: `etag-${versionCounter}`,
        uploaded: new Date(),
        customMetadata: options.customMetadata ?? {},
      };
      store.set(key, entry);
      return { key, etag: entry.etag, uploaded: entry.uploaded };
    },
    async delete(keys) {
      const list = Array.isArray(keys) ? keys : [keys];
      for (const k of list) store.delete(k);
    },
    async list(options = {}) {
      const prefix = options.prefix || "";
      const objects = [];
      for (const [key, entry] of store.entries()) {
        if (key.startsWith(prefix)) {
          objects.push({
            key,
            etag: entry.etag,
            uploaded: entry.uploaded,
            customMetadata: entry.customMetadata,
          });
        }
      }
      return { objects, truncated: false };
    },
  };
}

function makePublishedCatalog({
  count = 140,
  publisherCount = 40,
  nowMs = Date.now(),
  day = new Date(nowMs).toISOString().slice(0, 10),
  dominantLeadingCount = 0,
  independentDomain = "indie-essayist.example.org",
  independentCount = 2,
} = {}) {
  const nowIso = new Date(nowMs).toISOString();
  const items = [];
  for (let i = 0; i < count; i += 1) {
    let domain;
    if (i < independentCount) {
      domain = independentDomain;
    } else if (i < independentCount + dominantLeadingCount) {
      domain = "dominant-media.example.org";
    } else {
      domain = `pub-${(i - independentCount) % publisherCount}.example.org`;
    }
    const pubMs = nowMs - (i % 72) * 3_600_000;
    const quality = Number((0.95 - (i / Math.max(1, count)) * 0.18).toFixed(4));
    items.push({
      id: `00000000-0000-4000-8000-${String(i + 1).padStart(12, "0")}`,
      canonical_url: `https://${domain}/essays/article-${i}`,
      title: `Analytical Essay ${i} from ${domain}`,
      summary: `Deep independent reporting and systems analysis for article ${i}.`,
      author_name: `Author ${i % 15}`,
      author_slug: `author-${i % 15}`,
      source_slug: domain.replace(/\./g, "-"),
      source_name: `Journal ${domain}`,
      source_domain: domain,
      cover_image_url: `https://cdn.example.org/covers/c-${i}.jpg`,
      detected_language: "en",
      topics: i % 3 === 0 ? ["ai", "tech"] : i % 3 === 1 ? ["science", "history"] : ["economics", "policy"],
      reading_time_minutes: i % 4 === 0 ? 14 : i % 4 === 1 ? 5 : 8,
      word_count: i % 4 === 0 ? 3200 : i % 4 === 1 ? 1100 : 1900,
      published_at: new Date(pubMs).toISOString(),
      discovered_at: nowIso,
      quality_weight: quality,
      jev_assessed: true,
      jev_assessed_at: nowIso,
      jev_intel_version: "article_intel_v3",
      jev_triage_action: "pass",
      jev_content_format: "standalone_essay_or_report",
      jev_composite_score: quality,
      jev_standalone_prob: 0.94,
      jev_timeliness_type: i % 5 === 0 ? "evergreen_deep" : "timely_discussion",
      content_kind: "article",
      daily_feed_key: `https://${domain}/feed.xml`,
    });
  }
  const ordinary = ordinaryRecommendationPublishers(
    [],
    items.map((it) => it.source_domain).filter((d) => d !== independentDomain),
  );
  const recommendations = buildDiscoverRecommendations(items, day, ordinary);
  return {
    version: 1,
    automated: true,
    podcast_sources_checked: false,
    generated_at: nowIso,
    run_completed_at: nowIso,
    daily_run_date: day,
    synced_sources: publisherCount + 1,
    item_count: items.length,
    recommendations,
    items,
  };
}

function makeSignedProjection(overrides = {}) {
  return async (windowCsv) => {
    const keys = windowCsv ? windowCsv.split(",").filter(Boolean) : [];
    const completedSet = overrides.completedDigests ?? new Set();
    const positions = keys.flatMap((digest, idx) => (completedSet.has(digest) ? [idx] : []));
    return Response.json(
      {
        sections: overrides.sections ?? [],
        personalization_state: overrides.personalizationState ?? "personalized",
        dismissed_article_urls: overrides.dismissedUrls ?? [],
        dismissed_authors: overrides.dismissedAuthors ?? [],
        dismissed_sources: overrides.dismissedSources ?? [],
        dismissed_topics: overrides.dismissedTopics ?? [],
      },
      {
        status: 200,
        headers: {
          "X-ReaderPod-Discover-Policy": "completed-v3",
          "X-ReaderPod-Discover-Completed-V3": positions.join(",") || "-",
        },
      },
    );
  };
}

function seedProofs(bucket, items, { expiredPredicate = () => false, uploadedMs = Date.now() - 3600_000 } = {}) {
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i];
    const expired = expiredPredicate(item, i);
    const uploaded = new Date(expired ? Date.now() - READING_TTL - 3600_000 : uploadedMs);
    bucket.store.set(readingKey(item.canonical_url), {
      body: JSON.stringify({
        canonical_url: item.canonical_url,
        access_state: "public_full",
        markdown_body: "Long substantive public text ".repeat(60),
        quality_signals: { word_count: 500 },
        blocks: [
          { plain_text: "Paragraph one with well over sixty characters of real prose content." },
          { plain_text: "Paragraph two with well over sixty characters of real prose content." },
          { plain_text: "Paragraph three with well over sixty characters of real prose content." },
        ],
      }),
      etag: `proof-${i}`,
      uploaded,
      customMetadata: { words: "500" },
    });
  }
}

describe("Discover Recommender & Backend Holistic Resilience (P0-1 through P0-6)", () => {
  it("P0-2 & P0-3: 50 consecutive refresh=1 calls with accumulating seen_impressions never collapse to 0 cards or 503 and preserve ADR-0299 ceilings", async () => {
    resetDiscoverCacheForTests();
    const nowMs = Date.now();
    // Skew the top 60 ranked items heavily toward one publisher so un-diversified slicing would collapse!
    const snapshot = makePublishedCatalog({
      count: 160,
      publisherCount: 45,
      nowMs,
      dominantLeadingCount: 55,
    });
    const bucket = makeCasMemoryR2Bucket({
      [PUBLISHED_READING_KEY]: JSON.stringify(snapshot),
    });
    seedProofs(bucket, snapshot.items);

    const env = {
      CONTENT_BUCKET: bucket,
      DISCOVER_PUBLIC_READING: "true",
      DISCOVER_READ_ONLY_PUBLICATION: "true",
    };

    for (let step = 0; step < 50; step += 1) {
      const waitTasks = [];
      const resp = await handleDiscoverFeed(
        new Request("https://api.readerpod.app/v1/discover/feed?user_id=chaos-user&refresh=1&limit_per_section=8", {
          headers: { Authorization: "Bearer synthetic-chaos-token" },
        }),
        env,
        { waitUntil: (p) => waitTasks.push(p) },
        makeSignedProjection(),
      );
      assert.equal(resp.status, 200, `refresh iteration ${step + 1} must return HTTP 200, never 503`);
      const body = await resp.json();
      assert.ok(body.sections.length > 0, `refresh iteration ${step + 1} must have non-empty sections`);
      assert.ok(
        body.sections.every((sec) => sec.cards.length > 0),
        `refresh iteration ${step + 1} must prune all empty sections`,
      );
      const cards = body.sections.flatMap((sec) => sec.cards);
      assert.ok(cards.length >= 20, `refresh iteration ${step + 1} must serve >= 20 cards (got ${cards.length})`);

      // Verify strict ADR-0299 5% normal publisher ceiling on every single served feed.
      const pubCounts = new Map();
      for (const card of cards) {
        const identity = discoverExposurePublisher(card);
        assert.ok(identity);
        pubCounts.set(identity.publisher, (pubCounts.get(identity.publisher) ?? 0) + 1);
      }
      for (const [pub, count] of pubCounts.entries()) {
        assert.ok(
          count * 100 <= cards.length * 5,
          `iteration ${step + 1}: publisher ${pub} exceeded 5% ceiling (${count}/${cards.length})`,
        );
      }
      await Promise.all(waitTasks);
    }
  });

  it("P0-1 & P0-2: 40% old R2 bodies still return a full diversified HTTP 200 feed without body probes", async () => {
    resetDiscoverCacheForTests();
    const nowMs = Date.now();
    const snapshot = makePublishedCatalog({ count: 180, publisherCount: 55, nowMs });
    const bucket = makeCasMemoryR2Bucket({
      [PUBLISHED_READING_KEY]: JSON.stringify(snapshot),
    });
    // Expire 40% of proofs — AND specifically expire 80% of the first 96 items to force window-2 backfill!
    seedProofs(bucket, snapshot.items, {
      expiredPredicate: (_item, idx) => (idx < 96 ? idx % 5 !== 0 : idx % 10 === 0),
    });

    const env = {
      CONTENT_BUCKET: bucket,
      DISCOVER_PUBLIC_READING: "true",
      DISCOVER_READ_ONLY_PUBLICATION: "true",
    };

    const resp = await handleDiscoverFeed(
      new Request("https://api.readerpod.app/v1/discover/feed?user_id=backfill-user&limit_per_section=8", {
        headers: { Authorization: "Bearer synthetic-token" },
      }),
      env,
      undefined,
      makeSignedProjection(),
    );
    assert.equal(resp.status, 200);
    assert.deepEqual(bucket.headCalls,[]);
    const body = await resp.json();
    const cards = body.sections.flatMap((s) => s.cards);
    assert.ok(cards.length >= 20, `expected >= 20 cards after backfill (got ${cards.length})`);
    const uniquePubs = new Set(cards.map((c) => discoverExposurePublisher(c)?.publisher));
    assert.ok(uniquePubs.size >= 20, `expected >= 20 unique publishers after backfill (got ${uniquePubs.size})`);
  });

  it("P0-1: only provisional proofs expire after 48h, published bodies survive former renewal windows", () => {
    const now = Date.now();
    assert.equal(READING_TTL, 48 * 3600_000);
    for (const hours of [2,18,24,48,168,8760]) assert.equal(matchesReadingBody(new Date(now - hours * 3600_000)), true);
    // Unpublished work and podcast charts still use the acquisition window.
    assert.equal(isFreshProof(new Date(now - 26 * 3600_000), now), true);
    assert.equal(isFreshProof(new Date(now - 30 * 3600_000), now), true);
    assert.equal(isFreshProof(new Date(now - 47 * 3600_000), now), true);
    // 48h+ proof expires cleanly
    assert.equal(isFreshProof(new Date(now - 48 * 3600_000), now), false);
  });

  it("P0-4: UTC 02:05Z (00:00–05:15Z pre-publish window) preserves independent-writer slots while >30h stale slate strips them", () => {
    const publishedAt = "2026-12-16T05:10:00.000Z";
    const day = "2026-12-16";
    const indieCards = [
      { canonical_url: "https://indie-blog.example.org/p/essay-1" },
      { canonical_url: "https://indie-blog.example.org/p/essay-2" },
    ];
    const ordinaryCards = Array.from({ length: 45 }, (_, i) => ({
      canonical_url: `https://paper-${i}.example.org/news/story`,
    }));
    const ordinarySet = ordinaryRecommendationPublishers(
      [],
      ordinaryCards.map((c) => new URL(c.canonical_url).hostname),
    );
    const recommendations = buildDiscoverRecommendations([...indieCards, ...ordinaryCards], day, ordinarySet);
    const gate = readDiscoverRecommendationGate({
      daily_run_date: day,
      generated_at: publishedAt,
      run_completed_at: publishedAt,
      recommendations,
    });
    assert.equal(gate.state, "published");

    // At 02:05 UTC next day (before 05:00 UTC publish even starts!): independent writers MUST stay live!
    const at0205Utc = Date.parse("2026-12-17T02:05:00.000Z");
    const keys0205 = liveRecommendationKeys(gate, at0205Utc);
    for (const card of indieCards) {
      assert.equal(keys0205.has(discoverExposureKey(card)), true, "02:05Z must preserve independent writer slots");
    }

    // At 05:15 UTC next day (24h05m old, inside 30h publish transition grace): still live!
    const at0515Utc = Date.parse("2026-12-17T05:15:00.000Z");
    const keys0515 = liveRecommendationKeys(gate, at0515Utc);
    for (const card of indieCards) {
      assert.equal(keys0515.has(discoverExposureKey(card)), true, "05:15Z publish window must preserve independent slots");
    }

    // At 12:00 UTC next day (30h50m old, overdue missed daily publish): independent slots ARE stripped!
    const at1200Utc = Date.parse("2026-12-17T12:00:00.000Z");
    const keys1200 = liveRecommendationKeys(gate, at1200Utc);
    for (const card of indieCards) {
      assert.equal(keys1200.has(discoverExposureKey(card)), false, ">30h stale slate must strip independent slots");
    }
    assert.equal(keys1200.has(discoverExposureKey(ordinaryCards[0])), true, "ordinary publishers remain live");
  });

  it("P0-4: 05:00Z catalog_v1.json rollover does not trigger reading_catalog_not_current when per-day witness exists", async () => {
    const nowMs = Date.now();
    const publishedDay = new Date(nowMs - 20 * 3600_000).toISOString().slice(0, 10);
    const tomorrowDay = new Date(nowMs + 86400_000).toISOString().slice(0, 10);
    const publishedAt = new Date(nowMs - 20 * 3600_000).toISOString();
    const item = {
      id: "daily-witness-item",
      canonical_url: "https://witness-journal.example.org/essays/rollover-safe",
      title: "Rollover Safe Essay",
      summary: "Substantive long-form essay verified during daily publication.",
      source_slug: "witness-journal",
      source_name: "Witness Journal",
      source_domain: "witness-journal.example.org",
      daily_feed_key: "https://witness-journal.example.org/rss.xml",
      detected_language: "en",
      topics: ["science"],
      reading_time_minutes: 8,
      published_at: publishedAt,
      discovered_at: publishedAt,
      quality_weight: 0.9,
      jev_assessed: true,
      jev_assessed_at: publishedAt,
      jev_intel_version: "article_intel_v3",
      jev_triage_action: "pass",
      jev_content_format: "standalone_essay_or_report",
      jev_composite_score: 0.9,
      jev_standalone_prob: 0.95,
      jev_evidence_hash: "",
      content_kind: "article",
    };
    const { matchesCatalogJevEvidence } = await import("../jev.ts");
    // Ensure item has a valid matching evidence hash (or let revalidateArticles compute with real hash)
    const { assessCatalogBatch } = await import("../discover.ts");
    // Build witness + rolled-over catalog_v1.json
    const witnessSnapshot = {
      version: 1,
      daily_run_date: publishedDay,
      generated_at: publishedAt,
      run_completed_at: publishedAt,
      items: [item],
    };
    const rolledOverCatalog = {
      version: 1,
      daily_run_date: tomorrowDay,
      generated_at: new Date(nowMs).toISOString(),
      run_completed_at: new Date(nowMs).toISOString(),
      items: [],
    };
    const bucket = makeCasMemoryR2Bucket({
      [DISCOVER_CATALOG_R2_KEY]: JSON.stringify(rolledOverCatalog),
      [discoverCatalogWitnessKey(publishedDay)]: JSON.stringify(witnessSnapshot),
    });

    // revalidateArticles must read the immutable witness without throwing reading_catalog_not_current!
    const valid = await revalidateArticles(
      { CONTENT_BUCKET: bucket },
      publishedDay,
      [item],
      () => true,
      false,
      undefined,
      new Set(),
    );
    assert.ok(valid instanceof Set, "revalidateArticles must succeed via immutable per-day witness during rollover");
    // Now verify removing the witness DOES throw reading_catalog_not_current on mismatched catalog_v1.json
    await bucket.delete(discoverCatalogWitnessKey(publishedDay));
    await assert.rejects(
      () => revalidateArticles({ CONTENT_BUCKET: bucket }, publishedDay, [item], () => true, false, undefined, new Set()),
      /reading_catalog_not_current/,
    );
    void matchesCatalogJevEvidence;
    void assessCatalogBatch;
  });

  it("P0-2 & P0-6: <20 distinct publishers preserves ADR-0299 contract, prunes empty sections, and logs structured discover_degradation telemetry", async (t) => {
    resetDiscoverCacheForTests();
    const nowMs = Date.now();
    // Build a pool with only 12 distinct publishers (< 20 ADR-0299 minimum)
    const snapshot = makePublishedCatalog({ count: 30, publisherCount: 12, nowMs, independentCount: 0 });
    // Force recommendations.keys to include all 30 items so we test serving-side ADR-0299 enforcement
    snapshot.recommendations = {
      day: snapshot.daily_run_date,
      keys: snapshot.items.map((it) => discoverExposureKey(it)),
      independent: {},
    };
    const bucket = makeCasMemoryR2Bucket({
      [PUBLISHED_READING_KEY]: JSON.stringify(snapshot),
    });
    seedProofs(bucket, snapshot.items);

    const logged = [];
    t.mock.method(console, "error", (...args) => logged.push(args));

    const resp = await handleDiscoverFeed(
      new Request("https://api.readerpod.app/v1/discover/feed?user_id=sparse-user&limit_per_section=8", {
        headers: { Authorization: "Bearer synthetic-token" },
      }),
      {
        CONTENT_BUCKET: bucket,
        DISCOVER_PUBLIC_READING: "true",
        DISCOVER_READ_ONLY_PUBLICATION: "true",
      },
      undefined,
      makeSignedProjection(),
    );
    assert.equal(resp.status, 200);
    const body = await resp.json();
    assert.deepEqual(body.sections, [], "infeasible <20 publisher slate must prune all empty sections");
    const degLog = logged.find((args) => args[0] === "discover_degradation");
    assert.ok(degLog, "must emit structured discover_degradation telemetry");
    const event = JSON.parse(degLog[1]);
    assert.equal(event.stage, "exposure_ceiling_empty");
    assert.equal(event.served_count, 0);
    assert.equal(event.outcome, "empty");
    assert.equal(event.unique_publishers, 12);
    assert.ok(event.fresh_proofs >= 20);
  });

  it("P0-5: Staging read-only publication mode loads Prod current.json via overlay and serves diverse sources outside legacy 19-domain regex", async () => {
    resetDiscoverCacheForTests();
    const nowMs = Date.now();
    const diverseDomains = [
      "stratechery.com",
      "lwn.net",
      "danluu.com",
      "nautil.us",
      "asteriskmag.com",
      "asimov.press",
      "construction-physics.com",
      "noahpinion.blog",
      "jvns.ca",
      "rachelbythebay.com",
      "gwern.net",
      "overreacted.io",
      "antirez.com",
      "paulgraham.com",
      "kalzumeus.com",
      "matklad.github.io",
      "mitchellh.com",
      "drewdevault.com",
      "xeiaso.net",
      "fasterthanli.me",
      "smallstep.com",
      "fly.io",
      "tailscale.com",
      "oxide.computer",
      "cloudflare.com",
    ];
    const nowIso = new Date(nowMs).toISOString();
    const day = nowIso.slice(0, 10);
    const items = diverseDomains.map((domain, i) => ({
      id: `stage-item-${i}`,
      canonical_url: `https://${domain}/articles/post-${i}`,
      title: `Systems Essay ${i} on ${domain}`,
      summary: "Long-form engineering and scientific writing.",
      author_name: `Writer ${i}`,
      author_slug: `writer-${i}`,
      source_slug: domain.replace(/\./g, "-"),
      source_name: domain,
      source_domain: domain,
      cover_image_url: `https://cdn.example.org/c-${i}.jpg`,
      detected_language: "en",
      topics: ["tech", "science"],
      reading_time_minutes: 9,
      word_count: 2200,
      published_at: new Date(nowMs - i * 3_600_000).toISOString(),
      discovered_at: nowIso,
      quality_weight: 0.88,
      jev_assessed: true,
      jev_assessed_at: nowIso,
      jev_intel_version: "article_intel_v3",
      jev_triage_action: "pass",
      jev_content_format: "standalone_essay_or_report",
      jev_composite_score: 0.88,
      jev_standalone_prob: 0.95,
      content_kind: "article",
      daily_feed_key: `https://${domain}/feed.xml`,
    }));
    const ordinary = ordinaryRecommendationPublishers([], diverseDomains);
    const snapshot = {
      version: 1,
      automated: true,
      podcast_sources_checked: false,
      generated_at: nowIso,
      run_completed_at: nowIso,
      daily_run_date: day,
      synced_sources: diverseDomains.length,
      item_count: items.length,
      recommendations: buildDiscoverRecommendations(items, day, ordinary),
      items,
    };

    const prodBucket = makeCasMemoryR2Bucket({
      [PUBLISHED_READING_KEY]: JSON.stringify(snapshot),
    });
    seedProofs(prodBucket, items);
    const stagingBucket = makeCasMemoryR2Bucket({
      "discover/signals/stage_user.json": JSON.stringify({ user_id: "stage_user", saved_urls: [], dismissed_urls: [], topic_weights: {}, source_weights: {}, recent_signals: [] }),
    });

    assert.equal(isProdAuthoritativeZoneAKey("discover/catalog_v1.json"), true);
    assert.equal(isProdAuthoritativeZoneAKey("discover/policy/v1/operating-policy.json"), true);
    assert.equal(isProdAuthoritativeZoneAKey(`discover/catalog-witness/v1/${day}.json`), true);
    assert.equal(isPublicZoneAReadThroughKey(`discover/catalog-witness/v1/${day}.json`), true);

    const overlay = createStagingReadOnlyOverlayBucket(stagingBucket, prodBucket);
    // Allowlisted Zone A prefix list merges Prod proofs; broad "discover/" stays strictly staging-only!
    const proofList = await overlay.list({ prefix: READING_PREFIX });
    assert.equal(proofList.objects.length, diverseDomains.length, "Zone A prefix list must include Prod proofs");
    const broadList = await overlay.list({ prefix: "discover/" });
    assert.deepEqual(
      broadList.objects.map((o) => o.key),
      ["discover/signals/stage_user.json"],
      "Broad discover/ list must NEVER leak Prod keys",
    );

    const stagedEnv = applyStagingEnvironmentIsolation({
      READERPOD_ENVIRONMENT: "staging",
      CONTENT_BUCKET: stagingBucket,
      PROD_PUBLIC_CONTENT_BUCKET: prodBucket,
      DISCOVER_PUBLIC_READING: "true",
      DISCOVER_READ_ONLY_PUBLICATION: "true",
      DISCOVER_AUTOMATIC_READING: "false",
    });

    const resp = await handleDiscoverFeed(
      new Request("https://staging-api.readerpod.app/v1/discover/feed?user_id=stage_user&limit_per_section=8", {
        headers: { Authorization: "Bearer staging-user" },
      }),
      stagedEnv,
      undefined,
      makeSignedProjection(),
    );
    assert.equal(resp.status, 200);
    const body = await resp.json();
    const servedDomains = new Set(body.sections.flatMap((s) => s.cards).map((c) => c.source_domain));
    assert.ok(servedDomains.size >= 20, `Staging must serve >= 20 diverse Prod domains (got ${servedDomains.size})`);
    assert.ok(servedDomains.has("lwn.net") || servedDomains.has("stratechery.com") || servedDomains.has("danluu.com"));
  });

  it("P0-3: multiplicative exposure fatigue preserves relative quality ordering (zero 0.01 tie-collapse) and deduplicates positive topics", () => {
    const nowMs = Date.parse("2026-12-20T12:00:00.000Z");
    const nowIso = new Date(nowMs).toISOString();
    const highItem = {
      id: "high",
      canonical_url: "https://z-high.example.org/essay",
      title: "High Quality",
      summary: "Summary",
      source_slug: "z-high",
      source_name: "Z High",
      source_domain: "z-high.example.org",
      cover_image_url: "https://cdn.example.org/high.jpg",
      detected_language: "en",
      topics: ["ai"],
      reading_time_minutes: 10,
      published_at: nowIso,
      discovered_at: nowIso,
      quality_weight: 0.95,
      jev_assessed: true,
      jev_assessed_at: nowIso,
      jev_triage_action: "pass",
      jev_content_format: "standalone_essay_or_report",
      jev_composite_score: 0.96,
      content_kind: "article",
    };
    const lowItem = {
      ...highItem,
      id: "low",
      canonical_url: "https://a-low.example.org/essay",
      title: "Lower Quality",
      source_slug: "a-low",
      source_name: "A Low",
      source_domain: "a-low.example.org",
      quality_weight: 0.45,
      jev_composite_score: 0.45,
      published_at: new Date(nowMs - 10 * 86400_000).toISOString(),
    };
    const profile = {
      user_id: "fatigue-order-user",
      updated_at: nowIso,
      saved_urls: [],
      dismissed_urls: [],
      topic_weights: {},
      source_weights: {},
      recent_signals: [],
      seen_impressions: {
        [highItem.canonical_url]: { count: 5, last_seen_at: nowIso },
        [lowItem.canonical_url]: { count: 5, last_seen_at: nowIso },
      },
    };
    const ranked = buildSectionItems("top_picks", [lowItem, highItem], {
      nowMs,
      preferredTopics: new Set(),
      profile,
      applyExposureFatigue: true,
    });
    assert.equal(ranked[0].item.id, "high", "multiplicative fatigue must preserve quality ordering even after 5 impressions");
    assert.ok(ranked[0].score > ranked[1].score && ranked[1].score > 0.01, "neither item should clamp to 0.01 tie");

    // Duplicate topics in a positive signal must only increment once!
    const sigProfile = applySignalToProfile(null, "u1", {
      item_url: highItem.canonical_url,
      signal: "save",
      topics: ["ai", "AI", "ai", "science"],
      source_domain: "z-high.example.org",
      recorded_at: nowIso,
    });
    assert.equal(sigProfile.topic_weights.ai, 1.2, "duplicate positive topics must be deduplicated");
    assert.equal(sigProfile.topic_weights.science, 1.2);

    // Fatigue factor cap <= 0.45 even with saved + opened + 5x seen combined
    const maxFactor = computeExposureFatiguePenalty(highItem.canonical_url, nowMs, {
      savedUrls: new Set([highItem.canonical_url]),
      openedUrls: new Map([[highItem.canonical_url, nowMs]]),
      seenImpressions: new Map([[highItem.canonical_url, { count: 5, lastSeenMs: nowMs }]]),
    });
    assert.ok(maxFactor <= 0.45, `max multiplicative fatigue factor must be <= 0.45 (got ${maxFactor})`);
  });

  it("P0-3: R2 signal profile ETag CAS retries cleanly on concurrent signal + impression writes without lost updates", async () => {
    const initialProfile = {
      user_id: "cas-user",
      updated_at: "2026-12-20T10:00:00.000Z",
      saved_urls: [],
      dismissed_urls: [],
      topic_weights: {},
      source_weights: {},
      recent_signals: [],
      seen_impressions: {
        "https://seen.example.org/article-1": { count: 1, last_seen_at: "2026-12-20T10:00:00.000Z" },
      },
    };
    const bucket = makeCasMemoryR2Bucket({
      "discover/signals/cas-user.json": JSON.stringify(initialProfile),
    });
    const origPut = bucket.put.bind(bucket);
    let injectedRace = false;
    bucket.put = async (key, value, options) => {
      if (key === "discover/signals/cas-user.json" && !injectedRace) {
        injectedRace = true;
        // Simulate a concurrent background impression write landing right before our first put!
        const concurrent = {
          ...initialProfile,
          seen_impressions: {
            ...initialProfile.seen_impressions,
            "https://concurrent-impression.example.org/story": { count: 1, last_seen_at: "2026-12-20T10:05:00.000Z" },
          },
        };
        await origPut(key, JSON.stringify(concurrent), {});
      }
      return origPut(key, value, options);
    };

    const resp = await handleDiscoverSignals(
      new Request("https://api.readerpod.app/v1/discover/signals", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          user_id: "cas-user",
          item_url: "https://dismissed.example.org/bad",
          signal: "dismiss",
          topics: ["crypto"],
          source_domain: "dismissed.example.org",
        }),
      }),
      { CONTENT_BUCKET: bucket },
    );
    assert.equal(resp.status, 202);
    const saved = JSON.parse(bucket.store.get("discover/signals/cas-user.json").body);
    assert.ok(saved.dismissed_urls.includes("https://dismissed.example.org/bad"), "explicit dismiss must be saved");
    assert.ok(
      saved.seen_impressions["https://concurrent-impression.example.org/story"],
      "concurrent seen_impression must NOT be lost on ETag CAS retry",
    );
  });

  it("racing saves and dismissals retain each decision once on both new and existing profiles", async () => {
    const user = "racing-reader", key = "discover/signals/" + user + ".json";
    const events = ["save", "dismiss", "save"].map((signal, i) => ({
      user_id: user, signal, item_url: "https://journal.example.org/essay-" + i, topics: ["science", "SCIENCE"],
    }));
    for (const offset of [0, 1, 2]) {
      const ordered = [...events.slice(offset), ...events.slice(0, offset)];
      for (const warm of [false, true]) {
        const bucket = makeCasMemoryR2Bucket();
        const record = event => handleDiscoverSignals(new Request("https://api.example/v1/discover/signals", {
          method: "POST", body: JSON.stringify(event),
        }), { CONTENT_BUCKET: bucket });
        if (warm) assert.equal((await record(ordered[0])).status, 202);
        const put = bucket.put.bind(bucket);
        let conflicts = 0;
        bucket.put = async (...args) => {
          const result = await put(...args);
          if (!result) conflicts++;
          return result;
        };
        const responses = await Promise.all(ordered.slice(warm ? 1 : 0).map(record));
        for (const response of responses) assert.equal(response.status, 202);
        assert.ok(conflicts > 0, "exercise a real write conflict");
        const saved = await (await bucket.get(key)).json();
        assert.deepEqual(saved.dismissed_urls, [events[1].item_url]);
        assert.deepEqual(saved.saved_urls.sort(), [events[0].item_url, events[2].item_url]);
        assert.deepEqual(saved.recent_signals.map(s => s.item_url).sort(), events.map(e => e.item_url));
      }
    }
  });

  it("#814: a publication outage cannot replay a potentially withdrawn edition, even in the same bucket", async t => {
    const start = Date.UTC(2026, 11, 20, 12);
    t.mock.timers.enable({ apis: ["Date"], now: start });
    const snapshot = makePublishedCatalog({ count: 40, independentCount: 0 });
    const bucket = makeCasMemoryR2Bucket({ [PUBLISHED_READING_KEY]: JSON.stringify(snapshot) });
    seedProofs(bucket, snapshot.items);
    const env = { CONTENT_BUCKET: bucket, DISCOVER_PUBLIC_READING: "true", DISCOVER_READ_ONLY_PUBLICATION: "true" };
    const feed = async (status = 200) => {
      const response = await handleDiscoverFeed(new Request("https://api.example/v1/discover/feed"), env);
      assert.equal(response.status, status);
      if (status === 503) return;
      const cards = (await response.json()).sections.flatMap(section => section.cards);
      assert.ok(cards.length >= 20);
      return cards;
    };
    const [first] = await feed();
    await rssOnlyOrigins(bucket, [first.source_domain]);
    const get = bucket.get.bind(bucket);
    const outage = t.mock.method(bucket, "get", async key => {
      if (key === PUBLISHED_READING_KEY) throw new Error("publication temporarily unavailable");
      return get(key);
    });
    assert.equal(await publishedReading({ ...env, CONTENT_BUCKET: { ...bucket } }), null);
    for (const elapsed of [1, 60_000, 299_999]) {
      t.mock.timers.setTime(start + elapsed);
      assert.equal(await publishedReading(env),null);
      await feed(503);
    }
    t.mock.timers.tick(1);
    assert.equal(await publishedReading(env),null);
    await feed(503);
    outage.mock.restore();
    const next = makePublishedCatalog({ count: 24, independentCount: 0 });
    await bucket.put(PUBLISHED_READING_KEY, next);
    assert.equal((await publishedReading(env)).generated_at, next.generated_at);
    await feed();
    await bucket.delete(PUBLISHED_READING_KEY);
    assert.equal(await publishedReading(env), null, "an explicit removal is not a transient failure");
  });

  it("P0-6: R2 publication errors fail closed and unavailable per-article HEADs never affect display", async () => {
    const failingBucket = {
      async get() {
        throw new Error("synthetic_r2_transient_outage");
      },
      async head() {
        throw new Error("synthetic_r2_transient_outage");
      },
      async put() {
        return null;
      },
      async delete() {},
      async list() {
        return { objects: [], truncated: false };
      },
    };
    invalidateDiscoverOperatingPolicyCache(failingBucket);
    const policy = await loadDiscoverOperatingPolicy({ CONTENT_BUCKET: failingBucket });
    assert.equal(policy.revision, DEFAULT_DISCOVER_OPERATING_POLICY.revision);

    const facts = await rssOnlyOrigins(failingBucket);
    assert.ok(facts instanceof Set);

    const pub = await publishedReading({ CONTENT_BUCKET: failingBucket, DISCOVER_AUTOMATIC_READING: "true" });
    assert.equal(pub, null);

    // Move the missing proof through the batch and distinguish transient from persistent failures.
    const nowMs = Date.now();
    const snapshot = makePublishedCatalog({ count: 10, publisherCount: 10, nowMs, independentCount: 0 });
    const bucket = makeCasMemoryR2Bucket({
      [PUBLISHED_READING_KEY]: JSON.stringify(snapshot),
    });
    seedProofs(bucket, snapshot.items);
    const origHead = bucket.head.bind(bucket);
    for (const index of [0, 3, 9]) {
      const flaky = snapshot.items[index];
      const flakyKey = readingKey(flaky.canonical_url);
      for (const persistent of [false, true]) {
        let failures = 0;
        bucket.head = async key => {
          if (key === flakyKey && (persistent || !failures)) {
            failures++;
            throw new Error("single_key_flaky_head");
          }
          return origHead(key);
        };
        const proof = await prepareBoundedReadingFilter(
          { CONTENT_BUCKET: bucket, DISCOVER_PUBLIC_READING: "true", DISCOVER_READ_ONLY_PUBLICATION: "true" },
          snapshot,
          { urls: new Set(snapshot.items.map(i => i.canonical_url)) },
        );
        assert.equal(failures,0);
        assert.equal(proof.ready, true, "one failed URL must not abort the entire batch");
        const expected = snapshot.items;
        assert.deepEqual(snapshot.items.filter(proof.eligible), expected, "proof at " + index);
        assert.equal(proof.stats.failedCount, 0);
        assert.equal(proof.stats.freshCount, expected.length);
      }
    }
  });

  it("P0-6: Edge enforces Django dismissed_authors/dismissed_sources/dismissed_topics and hydrates merged Django cards with publisher brand logos", async () => {
    resetDiscoverCacheForTests();
    const nowMs = Date.now();
    const snapshot = makePublishedCatalog({ count: 90, publisherCount: 50, nowMs, independentCount: 0 });
    const dismissedAuthorSlug = snapshot.items[0].author_slug;
    const dismissedSourceDomain = snapshot.items[1].source_domain;
    // Pick a card that is NOT dismissed by author, source, or topic ("economics" is i % 3 === 2)
    const djangoCardItem = snapshot.items.find(
      (it) =>
        it.author_slug !== dismissedAuthorSlug &&
        it.source_domain !== dismissedSourceDomain &&
        !it.topics.includes("economics"),
    );
    assert.ok(djangoCardItem);

    const logoAssetName = `${"b".repeat(64)}.png`;
    const bucket = makeCasMemoryR2Bucket({
      [PUBLISHED_READING_KEY]: JSON.stringify(snapshot),
      [`publishers/by-domain/${djangoCardItem.source_domain}.json`]: JSON.stringify({
        domain: djangoCardItem.source_domain,
        site_name: "Hydrated Brand Name",
        brand_color_hex: "#224488",
        logo_light_r2_key: `publishers/assets/${logoAssetName}`,
        updated_at: new Date(nowMs).toISOString(),
      }),
    });
    seedProofs(bucket, snapshot.items);

    const resp = await handleDiscoverFeed(
      new Request("https://api.readerpod.app/v1/discover/feed?user_id=entity-dismiss-user&limit_per_section=8", {
        headers: { Authorization: "Bearer synthetic-token" },
      }),
      {
        CONTENT_BUCKET: bucket,
        DISCOVER_PUBLIC_READING: "true",
        DISCOVER_READ_ONLY_PUBLICATION: "true",
      },
      undefined,
      makeSignedProjection({
        dismissedAuthors: [dismissedAuthorSlug],
        dismissedSources: [dismissedSourceDomain],
        dismissedTopics: ["economics"],
        sections: [
          {
            section_key: "because_you_read",
            slug: "because_you_read",
            title: "Because You Read",
            subtitle: "Related to your library",
            layout: "horizontal_carousel",
            cards: [
              {
                id: djangoCardItem.id,
                canonical_url: djangoCardItem.canonical_url,
                url: djangoCardItem.canonical_url,
                title: djangoCardItem.title,
                summary: djangoCardItem.summary,
                author_name: djangoCardItem.author_name,
                author_slug: djangoCardItem.author_slug,
                source_domain: djangoCardItem.source_domain,
                source_name: djangoCardItem.source_name,
                topics: djangoCardItem.topics,
                reading_time_minutes: djangoCardItem.reading_time_minutes,
                content_kind: "article",
              },
            ],
          },
        ],
      }),
    );
    assert.equal(resp.status, 200);
    const body = await resp.json();
    const allCards = body.sections.flatMap((s) => s.cards);
    assert.ok(allCards.length >= 20);
    assert.equal(
      allCards.some((c) => c.author_slug === dismissedAuthorSlug),
      false,
      "dismissed_authors must be filtered out on Edge",
    );
    assert.equal(
      allCards.some((c) => c.source_domain === dismissedSourceDomain),
      false,
      "dismissed_sources must be filtered out on Edge",
    );
    assert.equal(
      allCards.some((c) => Array.isArray(c.topics) && c.topics.includes("economics")),
      false,
      "dismissed_topics must be filtered out on Edge",
    );
    const mergedCard = allCards.find((c) => c.canonical_url === djangoCardItem.canonical_url);
    assert.ok(mergedCard, "Django card should be present");
    assert.equal(
      mergedCard.publisher_site_name,
      "Hydrated Brand Name",
      "Django-injected cards must receive post-merge publisher brand hydration",
    );
    assert.equal(mergedCard.publisher_brand_color, "#224488");
    assert.ok(
      typeof mergedCard.publisher_logo_url === "string" && mergedCard.publisher_logo_url.includes(logoAssetName),
      "Django-injected cards must receive resolved publisher logo URL",
    );

    // Direct mergeBackendPersonalizedDiscoverFeed check for entity dismissals
    const directMerged = mergeBackendPersonalizedDiscoverFeed(
      {
        sections: [
          {
            section_key: "top_picks",
            slug: "top_picks",
            cards: [
              { canonical_url: "https://blocked-src.example.org/a", source_domain: "blocked-src.example.org", author_slug: "ok", topics: ["tech"] },
              { canonical_url: "https://ok.example.org/b", source_domain: "ok.example.org", author_slug: "blocked-writer", topics: ["tech"] },
              { canonical_url: "https://ok.example.org/c", source_domain: "ok.example.org", author_slug: "ok", topics: ["crypto"] },
              { canonical_url: "https://ok.example.org/d", source_domain: "ok.example.org", author_slug: "ok", topics: ["science"] },
            ],
          },
        ],
      },
      {
        sections: [],
        dismissed_authors: ["blocked-writer"],
        dismissed_sources: ["blocked-src.example.org"],
        dismissed_topics: ["crypto"],
      },
    );
    assert.deepEqual(
      directMerged.sections[0].cards.map((c) => c.canonical_url),
      ["https://ok.example.org/d"],
    );
  });

  it("sources per-section top slices for deep_reads, five_min_reads, and rising inside the 96-item Home projection & 200-URL proof budget while upholding ADR-0299 ceilings", async () => {
    resetDiscoverCacheForTests();
    const nowMs = Date.parse("2026-12-23T12:00:00.000Z");
    const realNow = Date.now;
    Date.now = () => nowMs;
    try {
      const nowIso = new Date(nowMs).toISOString();
      const day = nowIso.slice(0, 10);
      const staleNonRisingIso = new Date(nowMs - 10 * 86400_000).toISOString();
      const freshIso = new Date(nowMs - 4 * 3_600_000).toISOString();

      // Build 180 items across 60 distinct publishers:
      // - Top 100 global top_picks are medium-length (8 min), 10-day-old evergreen_deep essays
      //   so NONE of them qualify for deep_reads (>=10m), five_min_reads (1..5m), or rising (<7d).
      // - Ranks #101..#180 hold dedicated deep_reads (15m), five_min_reads (4m), and rising (fresh <7d, 8m)
      //   articles from major media publishers that previously starved out of the single top96 cohort!
      const items = [];
      for (let i = 0; i < 100; i += 1) {
        const pub = `global-top-${i % 40}.example.org`;
        items.push({
          id: `top-med-${i}`,
          canonical_url: `https://${pub}/essays/medium-${i}`,
          title: `Medium Top Essay ${i}`,
          summary: `Substantive medium essay ${i}.`,
          author_name: `Writer ${i}`,
          author_slug: `writer-${i}`,
          source_slug: `global-top-${i % 40}`,
          source_name: `Global Top ${i % 40}`,
          source_domain: pub,
          cover_image_url: `https://cdn.example.org/med-${i}.jpg`,
          cover_image_width: 1200,
          cover_image_height: 675,
          cover_image_probed: true,
          detected_language: "en",
          topics: ["science", "culture"],
          reading_time_minutes: 8,
          word_count: 1800,
          published_at: staleNonRisingIso,
          discovered_at: nowIso,
          quality_weight: 0.96,
          content_kind: "article",
          rights_state: "public_full",
          daily_feed_key: `feed-top-${i % 40}`,
          jev_assessed: true,
          jev_assessed_at: nowIso,
          jev_intel_version: "article_intel_v3",
          jev_content_format: "standalone_essay_or_report",
          jev_standalone_prob: 0.96,
          jev_composite_score: Number((0.95 - i * 0.0005).toFixed(4)),
          jev_triage_action: "pass",
          jev_timeliness_type: "evergreen_deep",
          approval_proof_cutoff_at: nowIso,
        });
      }
      for (let i = 0; i < 25; i += 1) {
        const pub = `deep-media-${i}.example.org`;
        items.push({
          id: `deep-slice-${i}`,
          canonical_url: `https://${pub}/features/longform-${i}`,
          title: `Major Deep Investigation ${i}`,
          summary: `Long-form investigation ${i}.`,
          author_name: `Investigator ${i}`,
          author_slug: `investigator-${i}`,
          source_slug: `deep-media-${i}`,
          source_name: `Deep Media ${i}`,
          source_domain: pub,
          cover_image_url: null,
          detected_language: "en",
          topics: ["world", "science"],
          reading_time_minutes: 15,
          word_count: 3400,
          published_at: staleNonRisingIso,
          discovered_at: nowIso,
          quality_weight: 0.88,
          content_kind: "article",
          rights_state: "public_full",
          daily_feed_key: `feed-deep-${i}`,
          jev_assessed: true,
          jev_assessed_at: nowIso,
          jev_intel_version: "article_intel_v3",
          jev_content_format: "standalone_essay_or_report",
          jev_standalone_prob: 0.92,
          jev_composite_score: 0.74,
          jev_triage_action: "pass",
          jev_timeliness_type: "timely_discussion",
          approval_proof_cutoff_at: nowIso,
        });
      }
      for (let i = 0; i < 25; i += 1) {
        const pub = `five-min-news-${i}.example.org`;
        items.push({
          id: `five-min-slice-${i}`,
          canonical_url: `https://${pub}/news/brief-${i}`,
          title: `Major 5-Min News Dispatch ${i}`,
          summary: `Crisp reporting ${i}.`,
          author_name: `Correspondent ${i}`,
          author_slug: `correspondent-${i}`,
          source_slug: `five-min-news-${i}`,
          source_name: `Five Min News ${i}`,
          source_domain: pub,
          cover_image_url: null,
          detected_language: "en",
          topics: ["news", "world"],
          reading_time_minutes: 4,
          word_count: 900,
          published_at: staleNonRisingIso,
          discovered_at: nowIso,
          quality_weight: 0.88,
          content_kind: "article",
          rights_state: "public_full",
          daily_feed_key: `feed-five-${i}`,
          jev_assessed: true,
          jev_assessed_at: nowIso,
          jev_intel_version: "article_intel_v3",
          jev_content_format: "standalone_essay_or_report",
          jev_standalone_prob: 0.92,
          jev_composite_score: 0.74,
          jev_triage_action: "pass",
          jev_timeliness_type: "timely_discussion",
          approval_proof_cutoff_at: nowIso,
        });
      }
      for (let i = 0; i < 30; i += 1) {
        const pub = `rising-news-${i}.example.org`;
        items.push({
          id: `rising-slice-${i}`,
          canonical_url: `https://${pub}/today/breaking-${i}`,
          title: `Fresh Rising Report ${i}`,
          summary: `Today's dispatch ${i}.`,
          author_name: `Desk ${i}`,
          author_slug: `desk-${i}`,
          source_slug: `rising-news-${i}`,
          source_name: `Rising News ${i}`,
          source_domain: pub,
          cover_image_url: null,
          detected_language: "en",
          topics: ["news", "tech"],
          reading_time_minutes: 7,
          word_count: 1550,
          published_at: freshIso,
          discovered_at: nowIso,
          quality_weight: 0.85,
          content_kind: "article",
          rights_state: "public_full",
          daily_feed_key: `feed-rising-${i}`,
          jev_assessed: true,
          jev_assessed_at: nowIso,
          jev_intel_version: "article_intel_v3",
          jev_content_format: "standalone_essay_or_report",
          jev_standalone_prob: 0.9,
          jev_composite_score: 0.62,
          jev_triage_action: "pass",
          jev_timeliness_type: "breaking_news",
          approval_proof_cutoff_at: nowIso,
        });
      }

      const ordinaryHosts = new Set(items.map((it) => it.source_domain));
      const recommendations = buildDiscoverRecommendations(items, day, ordinaryHosts);
      const snapshot = {
        version: 1,
        automated: true,
        podcast_sources_checked: true,
        generated_at: nowIso,
        run_completed_at: nowIso,
        daily_run_date: day,
        cadence_hours: 24,
        source_count: ordinaryHosts.size,
        synced_sources: ordinaryHosts.size,
        failed_sources: [],
        item_count: items.length,
        items,
        recommendations,
      };
      const bucket = makeCasMemoryR2Bucket({
        [PUBLISHED_READING_KEY]: JSON.stringify(snapshot),
      });
      const env = {
        CONTENT_BUCKET: bucket,
        DISCOVER_PUBLIC_READING: "true",
        DISCOVER_READ_ONLY_PUBLICATION: "true",
      };

      let projectionCalls = 0;
      let maxProjectionWindow = 0;
      const resp = await handleDiscoverFeed(
        new Request("https://api.readerpod.app/v1/discover/feed?user_id=section-balance-user&limit_per_section=8", {
          headers: { Authorization: "Bearer synthetic-token" },
        }),
        env,
        undefined,
        async (window) => {
          projectionCalls += 1;
          const count = window ? window.split(",").filter(Boolean).length : 0;
          maxProjectionWindow = Math.max(maxProjectionWindow, count);
          return Response.json(
            { personalization_state: "personalized", sections: [] },
            {
              headers: {
                "X-ReaderPod-Discover-Policy": "completed-v3",
                "X-ReaderPod-Discover-Completed-V3": "-",
              },
            },
          );
        },
      );
      assert.equal(resp.status, 200);
      assert.equal(projectionCalls, 1, "must keep a single bounded private projection request");
      assert.ok(maxProjectionWindow <= 96, `private projection window must stay <= 96, got ${maxProjectionWindow}`);
      const body = await resp.json();
      const bySlug = new Map(body.sections.map((s) => [s.slug, s.cards]));

      // Every specialized section must draw from its own top-ranked slice instead of starving out of top96!
      assert.equal(bySlug.get("top_picks")?.length, 8);
      assert.equal(bySlug.get("deep_reads")?.length, 8, "deep_reads must be populated from its own top-ranked slice");
      assert.equal(bySlug.get("five_min_reads")?.length, 8, "five_min_reads must be populated from its own top-ranked slice");
      assert.equal(bySlug.get("rising")?.length, 8, "rising must be populated from its own top-ranked slice");
      assert.ok(bySlug.get("deep_reads").every((c) => c.source_domain.startsWith("deep-media-")));
      assert.ok(bySlug.get("five_min_reads").every((c) => c.source_domain.startsWith("five-min-news-")));
      assert.ok(bySlug.get("rising").every((c) => c.source_domain.startsWith("rising-news-")));

      // Strict ADR-0299 5% ordinary publisher ceiling across all served cards.
      const allCards = body.sections.flatMap((s) => s.cards);
      const pubCounts = new Map();
      for (const card of allCards) {
        const pub = discoverExposurePublisher(card)?.publisher;
        assert.ok(pub);
        pubCounts.set(pub, (pubCounts.get(pub) ?? 0) + 1);
      }
      for (const [pub, count] of pubCounts.entries()) {
        assert.ok(count * 100 <= allCards.length * 5, `publisher ${pub} exceeded 5% ceiling (${count}/${allCards.length})`);
      }
    } finally {
      Date.now = realNow;
      resetDiscoverCacheForTests();
    }
  });
});
