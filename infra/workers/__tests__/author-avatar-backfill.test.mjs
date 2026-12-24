import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { describe, it } from "node:test";

import {
  AUTHOR_AVATAR_BACKFILL_LEASE_TTL_MS,
  AUTHOR_AVATAR_BACKFILL_MAX_ENQUEUE_PER_TICK,
  AUTHOR_AVATAR_BACKFILL_MAX_SCAN_PER_TICK,
  AUTHOR_AVATAR_BACKFILL_MAX_SUBREQUESTS_PER_TICK,
  AUTHOR_AVATAR_BACKFILL_STATE_KEY,
  isBackfillEligibleAuthorName,
  maybeRunAuthorAvatarBackfill,
  shouldBackfillAuthorRecord,
} from "../author-avatar-backfill.ts";
import {
  AUTHOR_AVATAR_ENRICHMENT_VERSION,
  AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
  AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
  authorRegistryByCompositeKey,
  authorRegistrySummaryByCompositeKey,
  computeCompositeAuthorId,
  lookupAuthorRegistry,
  resetAuthorCardCacheForTests,
  saveAuthorRegistryRecord,
} from "../author-registry.ts";
import {
  DISCOVER_CARD_CHROME_KEY,
  buildAndWriteDiscoverCardChrome,
  resetDiscoverCardChromeCacheForTests,
} from "../discover-card-chrome.ts";
import {
  hydrateDiscoverCardsWithAuthorRegistry,
  resetDiscoverCacheForTests,
} from "../discover.ts";
import worker from "../index.ts";
import { PUBLISHED_READING_KEY, createDiscoverRequestProofCache } from "../public-reading.ts";
import { resetRssOnlyCacheForTests } from "../rss-only.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const INFRA_DIR = path.resolve(__dirname, "../..");

const TINY_PNG_BYTES = new Uint8Array([
  0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
  0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4,
  0x89, 0x00, 0x00, 0x00, 0x0a, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9c, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0d, 0x0a, 0x2d, 0xb4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae,
  0x42, 0x60, 0x82,
]);

function createPaginatedCountingR2Bucket() {
  const store = new Map();
  let versionSeq = 0;
  const counts = {
    gets: 0,
    puts: 0,
    deletes: 0,
    lists: 0,
    getKeys: [],
    listCalls: [],
  };

  function makeMeta(key, entry) {
    return {
      key,
      etag: entry.etag,
      version: entry.version,
      size: entry.bytes.byteLength,
      httpMetadata: entry.httpMetadata ?? {},
      customMetadata: entry.customMetadata ?? {},
    };
  }

  return {
    store,
    counts,
    resetCounts() {
      counts.gets = 0;
      counts.puts = 0;
      counts.deletes = 0;
      counts.lists = 0;
      counts.getKeys.length = 0;
      counts.listCalls.length = 0;
    },
    async get(key, options) {
      counts.gets += 1;
      counts.getKeys.push(key);
      const entry = store.get(key);
      if (!entry) return null;
      if (options?.onlyIf?.etagDoesNotMatch && options.onlyIf.etagDoesNotMatch === entry.etag) {
        return makeMeta(key, entry);
      }
      const bytes = entry.bytes;
      const text = entry.text ?? new TextDecoder().decode(bytes);
      return {
        ...makeMeta(key, entry),
        async text() {
          return text;
        },
        async json() {
          return JSON.parse(text);
        },
        async arrayBuffer() {
          return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
        },
      };
    },
    async put(key, value, options) {
      counts.puts += 1;
      const existing = store.get(key);
      if (options?.onlyIf?.etagDoesNotMatch === "*" && existing) return null;
      if (options?.onlyIf?.etagMatches && (!existing || existing.etag !== options.onlyIf.etagMatches)) {
        return null;
      }
      const bytes =
        value instanceof Uint8Array
          ? value
          : value instanceof ArrayBuffer
            ? new Uint8Array(value)
            : new TextEncoder().encode(String(value));
      versionSeq += 1;
      const etag = `etag-${versionSeq}`;
      const entry = {
        bytes,
        text: typeof value === "string" ? value : undefined,
        etag,
        version: `v${versionSeq}`,
        httpMetadata: options?.httpMetadata ?? {},
        customMetadata: options?.customMetadata ?? {},
      };
      store.set(key, entry);
      return makeMeta(key, entry);
    },
    async delete(key) {
      counts.deletes += 1;
      if (Array.isArray(key)) {
        for (const k of key) store.delete(k);
      } else {
        store.delete(key);
      }
    },
    async list({ prefix = "", cursor, limit = 1000 } = {}) {
      counts.lists += 1;
      counts.listCalls.push({ prefix, cursor: cursor ?? null, limit });
      const matching = Array.from(store.keys())
        .filter((k) => k.startsWith(prefix))
        .sort();
      const startIndex = cursor ? Number.parseInt(cursor, 10) : 0;
      const safeStart = Number.isFinite(startIndex) && startIndex >= 0 ? startIndex : 0;
      const slice = matching.slice(safeStart, safeStart + limit);
      const nextIndex = safeStart + slice.length;
      const truncated = nextIndex < matching.length;
      return {
        objects: slice.map((k) => makeMeta(k, store.get(k))),
        truncated,
        ...(truncated ? { cursor: String(nextIndex) } : {}),
      };
    },
  };
}

function createQueueMock() {
  const sent = [];
  return {
    sent,
    async send(body, options) {
      sent.push({ body, options });
    },
    async sendBatch(items) {
      for (const item of items) {
        sent.push({ body: item.body, options: item.delaySeconds ? { delaySeconds: item.delaySeconds } : undefined });
      }
    },
  };
}

function createExecutionContextMock() {
  const promises = [];
  return {
    waitUntil(p) {
      promises.push(Promise.resolve(p));
    },
    async flush() {
      await Promise.allSettled(promises.splice(0));
    },
  };
}

async function makeAuthorRecord(domain, displayName, overrides = {}) {
  const nowIso = "2026-12-23T12:00:00.000Z";
  const authorId = overrides.author_id || (await computeCompositeAuthorId(domain, displayName, false));
  return {
    schema_version: 2,
    author_id: authorId,
    domain,
    display_name: displayName,
    normalized_name: displayName.toLowerCase(),
    is_personal_site: false,
    avatar_source_url: null,
    avatar_r2_key: null,
    avatar_source: "none",
    avatar_license: null,
    avatar_attribution: null,
    feed_url: null,
    profile_url: null,
    rsshub_route: null,
    bio: null,
    same_as: [],
    articles: [
      {
        title: `Reporting by ${displayName}`,
        url: `https://www.${domain}/story/feature-1`,
        published_at: "2026-12-20T09:00:00Z",
        content_kind: "article",
      },
    ],
    article_count: 1,
    bibliography_exhausted: true,
    bibliography_discovery_version: AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
    bibliography_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
    source: "multi_author_publication",
    enrichment_layer: "native_rss",
    enrichment_status: "completed",
    identity_conflict: false,
    cached_at: nowIso,
    updated_at: nowIso,
    ...overrides,
  };
}

function buildHydrationProfileHtml(authorName, avatarUrl, bioText) {
  const stateJson = JSON.stringify({
    author: {
      name: authorName,
      bio: bioText,
      avatar: avatarUrl,
    },
  });
  return `<!doctype html>
<html>
  <head>
    <title>${authorName} | Profile</title>
  </head>
  <body>
    <main><h1>${authorName}</h1></main>
    <script id="__NEXT_DATA__" type="application/json">${stateJson}</script>
  </body>
</html>`;
}

describe("Cloud Author Avatar Backfill Sweep", () => {
  it("Pass 1 prioritizes live Discover authors across profile_url, social, articles-only, and missing records while skipping ineligible entries", async () => {
    resetRssOnlyCacheForTests();
    resetAuthorCardCacheForTests();
    const bucket = createPaginatedCountingR2Bucket();
    const queue = createQueueMock();
    const env = { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue };

    // 1. Legacy record with profile_url & null avatar (should enqueue)
    const withProfile = await makeAuthorRecord("magazine-a.example", "Casey Crownhart", {
      profile_url: "https://www.magazine-a.example/author/casey-crownhart/",
      same_as: ["https://www.magazine-a.example/author/casey-crownhart/"],
    });
    // 2. Legacy record with corroborated social same_as & null avatar (should enqueue)
    const withSocial = await makeAuthorRecord("magazine-b.example", "Elena Vance", {
      profile_url: null,
      same_as: ["https://bsky.app/profile/elenavance.bsky.social"],
    });
    // 3. Legacy exhausted record with NO profile_url and NO same_as — ONLY domain + display_name + articles (should enqueue!)
    const articlesOnly = await makeAuthorRecord("wired.example", "Steven Levy", {
      profile_url: null,
      same_as: [],
      articles: Array.from({ length: 22 }, (_, i) => ({
        title: `Feature ${i + 1}`,
        url: `https://www.wired.example/story/feature-${i + 1}/`,
        published_at: "2026-12-20T09:00:00Z",
        content_kind: "article",
      })),
      article_count: 22,
    });
    // 4. Already has R2-mirrored avatar (must SKIP)
    const alreadyHasAvatar = await makeAuthorRecord("wired.example", "Mirrored Writer", {
      avatar_r2_key: `authors/avatars/${"a".repeat(64)}.png`,
      avatar_source_url: "https://cdn.wired.example/mirrored.png",
    });
    // 5. Already stamped at current AUTHOR_AVATAR_ENRICHMENT_VERSION (must SKIP)
    const alreadyV2 = await makeAuthorRecord("wired.example", "Portraitless V2", {
      avatar_enrichment_version: AUTHOR_AVATAR_ENRICHMENT_VERSION,
    });
    // 6. identity_conflict === true (must SKIP)
    const conflicted = await makeAuthorRecord("wired.example", "Conflicted Name", {
      identity_conflict: true,
    });
    // 7. Registry-only author NOT in Discover (must wait until Pass 2!)
    const registryOnly = await makeAuthorRecord("archive-only.example", "Archive Author");

    for (const rec of [withProfile, withSocial, articlesOnly, alreadyHasAvatar, alreadyV2, conflicted, registryOnly]) {
      await saveAuthorRegistryRecord(env, rec);
    }

    // Live Discover current.json includes eligible, ineligible, podcast, generic, publisher-name, and missing-record authors
    await bucket.put(
      PUBLISHED_READING_KEY,
      JSON.stringify({
        automated: true,
        items: [
          { content_kind: "article", source_domain: "magazine-a.example", source_name: "Magazine A", author_name: "Casey Crownhart", canonical_url: "https://www.magazine-a.example/story/1" },
          { content_kind: "article", source_domain: "magazine-b.example", source_name: "Magazine B", author_name: "Elena Vance", canonical_url: "https://www.magazine-b.example/story/2" },
          { content_kind: "article", source_domain: "wired.example", source_name: "Wired", author_name: "Steven Levy", canonical_url: "https://www.wired.example/story/3" },
          { content_kind: "article", source_domain: "wired.example", source_name: "Wired", author_name: "Mirrored Writer", canonical_url: "https://www.wired.example/story/4" },
          { content_kind: "article", source_domain: "wired.example", source_name: "Wired", author_name: "Portraitless V2", canonical_url: "https://www.wired.example/story/5" },
          { content_kind: "article", source_domain: "wired.example", source_name: "Wired", author_name: "Conflicted Name", canonical_url: "https://www.wired.example/story/6" },
          // Missing by-key record for a live Discover author (must enqueue!)
          { content_kind: "article", source_domain: "new-journal.example", source_name: "New Journal", author_name: "W. David Marx", canonical_url: "https://www.new-journal.example/story/7" },
          // Must SKIP: podcasts, empty, generic editorial, publisher-name bylines, Substack rss-only
          { content_kind: "podcast_episode", source_domain: "podcasts.apple.com", source_name: "Podcast", author_name: "Podcast Host", canonical_url: "https://podcasts.apple.com/podcast/1" },
          { content_kind: "article", source_domain: "wired.example", source_name: "Wired", author_name: "", canonical_url: "https://www.wired.example/story/8" },
          { content_kind: "article", source_domain: "wired.example", source_name: "Wired", author_name: "WIRED", canonical_url: "https://www.wired.example/story/9" },
          { content_kind: "article", source_domain: "wired.example", source_name: "Wired", author_name: "WIRED Staff", canonical_url: "https://www.wired.example/story/10" },
          { content_kind: "article", source_domain: "newyorker.example", source_name: "The New Yorker", author_name: "The New Yorker", canonical_url: "https://www.newyorker.example/story/11" },
          { content_kind: "article", source_domain: "npr.example", source_name: "NPR", author_name: "NPR", canonical_url: "https://www.npr.example/story/12" },
          { content_kind: "article", source_domain: "writer.substack.com", source_name: "Substack", author_name: "Substack Writer", canonical_url: "https://writer.substack.com/p/post-1" },
        ],
      })
    );

    bucket.resetCounts();
    const tick1 = await maybeRunAuthorAvatarBackfill(env, new Date("2026-12-24T06:00:00Z"));
    assert.equal(tick1.ran, true);
    assert.equal(tick1.reason, "tick_completed");
    assert.equal(tick1.phase, "full_registry", "Pass 1 should transition to full_registry after exhausting Discover candidates");
    assert.equal(bucket.counts.lists, 0, "Pass 1 must not perform R2 LIST while prioritizing Discover");

    const enqueuedNames = queue.sent.map((m) => m.body.authorName);
    assert.deepEqual(enqueuedNames, [
      "Casey Crownhart",
      "Elena Vance",
      "Steven Levy",
      "W. David Marx",
    ]);
    for (const msg of queue.sent) {
      assert.equal(msg.body.kind, "author_enrich");
      assert.equal(msg.body.trigger, "avatar_backfill");
      assert.equal(msg.body.reason, `avatar_backfill_v${AUTHOR_AVATAR_ENRICHMENT_VERSION}`);
      assert.equal(msg.body.backfillPhase, "discover_priority");
      assert.equal(msg.body.disablePaidFallback, true);
    }

    // Verify personal site author matching domain core is still eligible (signal-driven, not over-filtered)
    assert.equal(isBackfillEligibleAuthorName("Troy Hunt", "troyhunt.com", { isPersonalSite: true }), true);
    assert.equal(isBackfillEligibleAuthorName("MIT Technology Review", "technologyreview.com", { isMultiAuthorDomain: true }), false);
  });

  it("Pass 2 paginates authors/by-key/ via resumable R2 cursor across ticks, enforces enqueue/scan/subrequest caps, skips __site__.json & aliases, and reaches idle 1-GET fast path", async () => {
    resetRssOnlyCacheForTests();
    resetAuthorCardCacheForTests();
    const bucket = createPaginatedCountingR2Bucket();
    const queue = createQueueMock();
    const env = { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue };

    // Seed 75 eligible legacy null-avatar authors + 5 already-has-avatar + 5 v2 + 3 identity_conflict + 4 __site__.json + 3 alias pointers
    for (let i = 1; i <= 75; i += 1) {
      const padded = String(i).padStart(3, "0");
      const rec = await makeAuthorRecord(`pub-${padded}.example`, `Author ${padded}`);
      await bucket.put(authorRegistryByCompositeKey(rec.domain, rec.display_name), JSON.stringify(rec));
    }
    for (let i = 1; i <= 5; i += 1) {
      const rec = await makeAuthorRecord(`has-avatar-${i}.example`, `Has Avatar ${i}`, {
        avatar_r2_key: `authors/avatars/${String(i).repeat(64).slice(0, 64)}.jpg`,
        avatar_source_url: `https://has-avatar-${i}.example/p.jpg`,
      });
      await bucket.put(authorRegistryByCompositeKey(rec.domain, rec.display_name), JSON.stringify(rec));
    }
    for (let i = 1; i <= 5; i += 1) {
      const rec = await makeAuthorRecord(`v2-done-${i}.example`, `Done V2 ${i}`, {
        avatar_enrichment_version: AUTHOR_AVATAR_ENRICHMENT_VERSION,
      });
      await bucket.put(authorRegistryByCompositeKey(rec.domain, rec.display_name), JSON.stringify(rec));
    }
    for (let i = 1; i <= 3; i += 1) {
      const rec = await makeAuthorRecord(`conflict-${i}.example`, `Conflict ${i}`, {
        identity_conflict: true,
      });
      await bucket.put(authorRegistryByCompositeKey(rec.domain, rec.display_name), JSON.stringify(rec));
    }
    for (let i = 1; i <= 4; i += 1) {
      await bucket.put(
        `authors/by-key/site-${i}.example::__site__.json`,
        JSON.stringify(await makeAuthorRecord(`site-${i}.example`, `Site Owner ${i}`, { is_personal_site: true }))
      );
    }
    for (let i = 1; i <= 3; i += 1) {
      await bucket.put(
        `authors/by-key/alias-${i}.example::alias-person.json`,
        JSON.stringify({ alias_of: "00000000-0000-5000-8000-000000000001", updated_at: "2026-12-23T00:00:00Z" })
      );
    }

    // No current.json -> transitions straight into Pass 2 and paginates over multiple ticks
    const tickResults = [];
    for (let t = 0; t < 10; t += 1) {
      bucket.resetCounts();
      const res = await maybeRunAuthorAvatarBackfill(env, new Date(Date.parse("2026-12-24T06:00:00Z") + t * 15 * 60_000));
      tickResults.push({ ...res, actualGets: bucket.counts.gets, actualLists: bucket.counts.lists });
      assert.ok(
        res.enqueued_this_tick <= AUTHOR_AVATAR_BACKFILL_MAX_ENQUEUE_PER_TICK,
        `Tick ${t} exceeded MAX_ENQUEUE_PER_TICK: ${res.enqueued_this_tick}`
      );
      assert.ok(
        res.scanned_this_tick <= AUTHOR_AVATAR_BACKFILL_MAX_SCAN_PER_TICK,
        `Tick ${t} exceeded MAX_SCAN_PER_TICK: ${res.scanned_this_tick}`
      );
      assert.ok(
        res.subrequests_used <= AUTHOR_AVATAR_BACKFILL_MAX_SUBREQUESTS_PER_TICK,
        `Tick ${t} exceeded MAX_SUBREQUESTS_PER_TICK: ${res.subrequests_used}`
      );
      assert.equal(
        bucket.counts.getKeys.some((k) => k.endsWith("::__site__.json")),
        false,
        "Pass 2 must skip __site__.json keys without doing R2 GETs"
      );
      if (res.phase === "complete") break;
    }

    const finalTick = tickResults[tickResults.length - 1];
    assert.equal(finalTick.phase, "complete");
    assert.equal(finalTick.reason, "sweep_completed");
    assert.equal(finalTick.completed_version, AUTHOR_AVATAR_ENRICHMENT_VERSION);
    assert.equal(finalTick.state?.cursor, null);
    assert.ok(tickResults.length >= 3, `Expected multi-tick cursor pagination for 75 authors, took ${tickResults.length} ticks`);

    // Every one of the 75 eligible authors must be enqueued exactly once (zero skips, zero duplicates!)
    const enqueuedNames = queue.sent.map((m) => m.body.authorName).sort();
    assert.equal(enqueuedNames.length, 75);
    assert.equal(new Set(enqueuedNames).size, 75);
    assert.equal(enqueuedNames[0], "Author 001");
    assert.equal(enqueuedNames[74], "Author 075");
    assert.ok(queue.sent.every((m) => m.body.backfillPhase === "full_registry" && m.body.disablePaidFallback === true));

    // Zero-Cost Idle Fast Path: once complete, subsequent tick does EXACTLY 1 R2 GET, 0 PUT, 0 LIST, 0 queue sends
    bucket.resetCounts();
    const sentBeforeIdle = queue.sent.length;
    const idleTick = await maybeRunAuthorAvatarBackfill(env, new Date("2026-12-24T09:00:00Z"));
    assert.equal(idleTick.ran, false);
    assert.equal(idleTick.reason, "already_completed");
    assert.equal(idleTick.completed_version, AUTHOR_AVATAR_ENRICHMENT_VERSION);
    assert.equal(bucket.counts.gets, 1, "Idle fast path must do exactly 1 R2 GET");
    assert.equal(bucket.counts.puts, 0, "Idle fast path must do 0 R2 PUTs");
    assert.equal(bucket.counts.lists, 0, "Idle fast path must do 0 R2 LISTs");
    assert.equal(queue.sent.length, sentBeforeIdle, "Idle fast path must send 0 queue messages");
  });

  it("Future version bump automatically restarts a fresh 2-pass sweep from discover_priority", async () => {
    resetRssOnlyCacheForTests();
    const bucket = createPaginatedCountingR2Bucket();
    const queue = createQueueMock();
    const env = { CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue };

    const recDiscover = await makeAuthorRecord("discover-v2.example", "Ada Lovelace", {
      avatar_enrichment_version: AUTHOR_AVATAR_ENRICHMENT_VERSION,
    });
    const recArchive = await makeAuthorRecord("archive-v2.example", "Grace Hopper", {
      avatar_enrichment_version: AUTHOR_AVATAR_ENRICHMENT_VERSION,
    });
    await bucket.put(authorRegistryByCompositeKey(recDiscover.domain, recDiscover.display_name), JSON.stringify(recDiscover));
    await bucket.put(authorRegistryByCompositeKey(recArchive.domain, recArchive.display_name), JSON.stringify(recArchive));
    await bucket.put(
      PUBLISHED_READING_KEY,
      JSON.stringify({
        automated: true,
        items: [
          { content_kind: "article", source_domain: "discover-v2.example", author_name: "Ada Lovelace", canonical_url: "https://www.discover-v2.example/story/1" },
        ],
      })
    );

    // Seed completed v2 state
    await bucket.put(
      AUTHOR_AVATAR_BACKFILL_STATE_KEY,
      JSON.stringify({
        target_version: AUTHOR_AVATAR_ENRICHMENT_VERSION,
        phase: "complete",
        completed_version: AUTHOR_AVATAR_ENRICHMENT_VERSION,
        cursor: null,
        discover_offset: 1,
        scanned_count: 2,
        enqueued_count: 0,
        updated_at: "2026-12-24T05:00:00.000Z",
      })
    );

    // At current version -> idle 1-GET fast path
    bucket.resetCounts();
    const idle = await maybeRunAuthorAvatarBackfill(env, new Date("2026-12-24T05:15:00Z"));
    assert.equal(idle.reason, "already_completed");
    assert.equal(bucket.counts.gets, 1);

    // Simulate bumping AUTHOR_AVATAR_ENRICHMENT_VERSION -> v3
    const bumpedVersion = AUTHOR_AVATAR_ENRICHMENT_VERSION + 1;
    const restartPass1 = await maybeRunAuthorAvatarBackfill(env, new Date("2026-12-24T05:30:00Z"), undefined, {
      targetVersion: bumpedVersion,
    });
    assert.equal(restartPass1.ran, true);
    assert.equal(restartPass1.target_version, bumpedVersion);
    assert.equal(restartPass1.phase, "full_registry");
    assert.deepEqual(queue.sent.map((m) => ({ name: m.body.authorName, reason: m.body.reason })), [
      { name: "Ada Lovelace", reason: `avatar_backfill_v${bumpedVersion}` },
    ]);

    // Next tick runs Pass 2 and completes at completed_version = v3
    const restartPass2 = await maybeRunAuthorAvatarBackfill(env, new Date("2026-12-24T05:45:00Z"), undefined, {
      targetVersion: bumpedVersion,
    });
    assert.equal(restartPass2.ran, true);
    assert.equal(restartPass2.phase, "complete");
    assert.equal(restartPass2.completed_version, bumpedVersion);
    assert.equal(queue.sent.some((m) => m.body.authorName === "Grace Hopper" && m.body.reason === `avatar_backfill_v${bumpedVersion}`), true);
  });

  it("Enforces staging guard, cost kill switch, R2 CAS lease safety, and non-fatal scheduled() isolation", async () => {
    resetRssOnlyCacheForTests();
    const bucket = createPaginatedCountingR2Bucket();
    const queue = createQueueMock();
    const now = new Date("2026-12-24T06:15:00Z");

    // 1. Staging guard
    const stagingRes = await maybeRunAuthorAvatarBackfill(
      { READERPOD_ENVIRONMENT: "staging", CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue },
      now
    );
    assert.equal(stagingRes.ran, false);
    assert.equal(stagingRes.reason, "staging_disabled");
    assert.equal(bucket.counts.gets, 0);

    // 2. Edge cost kill switch
    const killRes = await maybeRunAuthorAvatarBackfill(
      { COST_KILL_SWITCH: "true", CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue },
      now
    );
    assert.equal(killRes.ran, false);
    assert.equal(killRes.reason, "cost_kill_switch_active");
    assert.equal(bucket.counts.gets, 0);

    // 3. Active lease prevents overlapping tick
    await bucket.put(
      AUTHOR_AVATAR_BACKFILL_STATE_KEY,
      JSON.stringify({
        target_version: AUTHOR_AVATAR_ENRICHMENT_VERSION,
        phase: "full_registry",
        completed_version: 0,
        cursor: null,
        discover_offset: 0,
        scanned_count: 0,
        enqueued_count: 0,
        updated_at: now.toISOString(),
        lease_until_ms: now.getTime() + AUTHOR_AVATAR_BACKFILL_LEASE_TTL_MS,
        lease_token: "other-worker-token",
      })
    );
    bucket.resetCounts();
    const heldRes = await maybeRunAuthorAvatarBackfill({ CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue }, now);
    assert.equal(heldRes.ran, false);
    assert.equal(heldRes.reason, "lease_held");
    assert.equal(bucket.counts.lists, 0);
    assert.equal(queue.sent.length, 0);

    // 3b. Racing CAS claim failure returns lease_contention with 0 queue sends
    const casRaceBucket = {
      async get(key) {
        return bucket.get(key);
      },
      async put() {
        return null;
      },
      async list() {
        assert.fail("Must not list R2 after CAS lease contention");
      },
    };
    const expiredNow = new Date(now.getTime() + AUTHOR_AVATAR_BACKFILL_LEASE_TTL_MS + 60_000);
    const raceRes = await maybeRunAuthorAvatarBackfill({ CONTENT_BUCKET: casRaceBucket, IMPORT_QUEUE: queue }, expiredNow);
    assert.equal(raceRes.ran, false);
    assert.equal(raceRes.reason, "lease_contention");
    assert.equal(queue.sent.length, 0);

    // 3c. Once lease expires, next tick cleanly reclaims lease and completes the sweep
    const reclaimedRes = await maybeRunAuthorAvatarBackfill({ CONTENT_BUCKET: bucket, IMPORT_QUEUE: queue }, expiredNow);
    assert.equal(reclaimedRes.ran, true);
    assert.equal(reclaimedRes.phase, "complete");
    assert.equal(reclaimedRes.completed_version, AUTHOR_AVATAR_ENRICHMENT_VERSION);

    // 4. R2 error inside worker.scheduled() is strictly non-fatal and never breaks RSS polling
    const rssSent = [];
    const failingBucket = {
      async get() {
        throw new Error("simulated_r2_outage");
      },
      async put() {
        throw new Error("simulated_r2_outage");
      },
      async list() {
        throw new Error("simulated_r2_outage");
      },
    };
    const r2ErrRes = await maybeRunAuthorAvatarBackfill(
      { CONTENT_BUCKET: failingBucket, IMPORT_QUEUE: queue },
      now
    );
    assert.equal(r2ErrRes.ran, false);
    assert.equal(r2ErrRes.reason, "r2_error");

    const origFetch = globalThis.fetch;
    try {
      globalThis.fetch = async () => new Response("offline", { status: 503 });
      await worker.scheduled(
        { cron: "*/15 * * * *", scheduledTime: now.getTime(), noRetry() {} },
        {
          CONTENT_BUCKET: failingBucket,
          IMPORT_QUEUE: queue,
          RSS_QUEUE: {
            async send(msg) {
              rssSent.push(msg);
            },
          },
        },
        createExecutionContextMock()
      );
    } finally {
      globalThis.fetch = origFetch;
    }
    assert.equal(rssSent.length, 1);
    assert.equal(rssSent[0].kind, "poll_due_feeds");

    // 5. ADR-0296: Zero new Cron triggers added to infra/wrangler.jsonc
    const wrangler = JSON.parse(fs.readFileSync(path.join(INFRA_DIR, "wrangler.jsonc"), "utf8"));
    assert.deepEqual(wrangler.triggers?.crons, ["*/15 * * * *"]);
  });

  it("End-to-end free heal updates by-summary & discover card-chrome with zero Firecrawl/AI spend, no loops, and anti-bloat for full_registry", async () => {
    resetRssOnlyCacheForTests();
    resetAuthorCardCacheForTests();
    resetDiscoverCardChromeCacheForTests();
    resetDiscoverCacheForTests();

    const bucket = createPaginatedCountingR2Bucket();
    const queue = createQueueMock();
    const ctx = createExecutionContextMock();

    let aiCalls = 0;
    let firecrawlCalls = 0;

    // Populate paid/AI bindings intentionally to prove avatar_backfill strips ALL of them fail-closed!
    const env = {
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      PUBLIC_API_ORIGIN: "https://api.readerpod.example",
      AUTHOR_QUEUE_FIRECRAWL_ENABLED: "true",
      FIRECRAWL_API_KEY: "fc-secret-must-never-be-used",
      CF_AIG_TOKEN: "aig-secret-must-never-be-used",
      CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl",
      TYPESAFE_API_KEY: "jev-secret-must-never-be-used",
      AI: {
        async run() {
          aiCalls += 1;
          throw new Error("AI binding must NEVER be invoked during avatar_backfill");
        },
      },
    };

    // Author 1: Live Discover author with profile_url: null (only domain + display_name + articles) whose CMS profile has hydration portrait
    const healableDiscoverAuthor = await makeAuthorRecord("wired-test.example", "Steven Levy", {
      profile_url: null,
      same_as: [],
      articles: Array.from({ length: 22 }, (_, i) => ({
        title: `Tech Feature ${i + 1}`,
        url: `https://www.wired-test.example/story/tech-${i + 1}/`,
        published_at: "2026-12-20T09:00:00Z",
        content_kind: "article",
      })),
      article_count: 22,
    });
    // Author 2: Live Discover author who genuinely has no portrait anywhere (must get v2 stamped and NEVER loop!)
    const portraitlessAuthor = await makeAuthorRecord("wired-test.example", "No Portrait Writer", {
      profile_url: null,
      same_as: [],
    });
    // Author 3: Non-Discover full_registry author (must update by-summary WITHOUT bloating discover card-chrome.json!)
    const nonDiscoverAuthor = await makeAuthorRecord("archive-press.example", "Maya Lin", {
      profile_url: "https://www.archive-press.example/author/maya-lin/",
      same_as: ["https://www.archive-press.example/author/maya-lin/"],
    });

    await saveAuthorRegistryRecord(env, healableDiscoverAuthor);
    await saveAuthorRegistryRecord(env, portraitlessAuthor);
    await saveAuthorRegistryRecord(env, nonDiscoverAuthor);

    // Seed Discover current.json and initial stale card-chrome.json (both Discover authors have avatar_r2_key: null!)
    const discoverItems = [
      {
        content_kind: "article",
        source_domain: "wired-test.example",
        source_name: "Wired Test",
        author_name: "Steven Levy",
        canonical_url: "https://www.wired-test.example/story/tech-1/",
      },
      {
        content_kind: "article",
        source_domain: "wired-test.example",
        source_name: "Wired Test",
        author_name: "No Portrait Writer",
        canonical_url: "https://www.wired-test.example/story/no-portrait-1/",
      },
    ];
    await bucket.put(PUBLISHED_READING_KEY, JSON.stringify({ automated: true, items: discoverItems }));
    const initialChrome = await buildAndWriteDiscoverCardChrome(env, discoverItems);
    assert.equal(initialChrome?.authors["wired-test.example::steven-levy"]?.avatar_r2_key, null);
    assert.equal(initialChrome?.authors["archive-press.example::maya-lin"], undefined);

    // Tick 1 (Pass 1) enqueues the 2 Discover authors; Tick 2 (Pass 2) enqueues the non-Discover author
    const tick1 = await maybeRunAuthorAvatarBackfill(env, new Date("2026-12-24T06:00:00Z"), ctx);
    assert.equal(tick1.phase, "full_registry");
    assert.equal(tick1.enqueued_this_tick, 2);

    const origFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url.includes("firecrawl") || url.includes("ai.cloudflare.com") || url.includes("typesafe")) {
          firecrawlCalls += 1;
          throw new Error(`Paid/AI network call forbidden during avatar_backfill: ${url}`);
        }
        if (url === "https://wired-test.example/author/steven-levy/" || url === "https://www.wired-test.example/author/steven-levy/") {
          return new Response(
            buildHydrationProfileHtml(
              "Steven Levy",
              "https://cdn.wired-test.example/portraits/steven-levy.png",
              "Steven Levy is a veteran technology journalist covering computing and AI."
            ),
            { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } }
          );
        }
        if (url === "https://cdn.wired-test.example/portraits/steven-levy.png") {
          return new Response(TINY_PNG_BYTES, { status: 200, headers: { "Content-Type": "image/png" } });
        }
        if (url === "https://www.archive-press.example/author/maya-lin/") {
          return new Response(
            buildHydrationProfileHtml(
              "Maya Lin",
              "https://cdn.archive-press.example/portraits/maya-lin.png",
              "Maya Lin reports on architecture and environmental design."
            ),
            { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } }
          );
        }
        if (url === "https://cdn.archive-press.example/portraits/maya-lin.png") {
          return new Response(TINY_PNG_BYTES, { status: 200, headers: { "Content-Type": "image/png" } });
        }
        return new Response("Not Found", { status: 404 });
      };

      // Deliver Pass 1 messages through the full Worker queue consumer (exercises handleAuthorEnrichQueue + card-chrome refresh!)
      const pass1Messages = queue.sent.splice(0).map((item, idx) => ({
        id: `backfill-p1-${idx}`,
        attempts: 1,
        body: item.body,
        ack() {},
        retry() {
          assert.fail(`Unexpected retry for ${item.body.authorName}`);
        },
      }));
      await worker.queue(
        { queue: "readerpod-import-jobs", messages: pass1Messages, ackAll() {}, retryAll() {} },
        env,
        ctx
      );
      await ctx.flush();

      assert.equal(aiCalls, 0, "Zero AI calls permitted");
      assert.equal(firecrawlCalls, 0, "Zero Firecrawl calls permitted");

      // 1. Steven Levy is healed in R2 registry, by-summary, AND card-chrome.json!
      const healedSteven = await lookupAuthorRegistry(env, { authorId: healableDiscoverAuthor.author_id });
      assert.ok(healedSteven.record?.avatar_r2_key?.startsWith("authors/avatars/"));
      assert.equal(healedSteven.record?.avatar_source_url, "https://cdn.wired-test.example/portraits/steven-levy.png");
      assert.equal(healedSteven.record?.avatar_enrichment_version, AUTHOR_AVATAR_ENRICHMENT_VERSION);

      const summaryObj = await bucket.get(authorRegistrySummaryByCompositeKey("wired-test.example", "Steven Levy"));
      const summary = await summaryObj.json();
      assert.equal(summary.avatar_r2_key, healedSteven.record.avatar_r2_key);

      const chromeAfterPass1 = await (await bucket.get(DISCOVER_CARD_CHROME_KEY)).json();
      assert.equal(
        chromeAfterPass1.authors["wired-test.example::steven-levy"]?.avatar_r2_key,
        healedSteven.record.avatar_r2_key,
        "discover/publication/v1/card-chrome.json must immediately reflect healed avatar"
      );

      // Fresh cold isolate Discover hydration serves the healed avatar URL (not stuck behind stale null chrome!)
      resetDiscoverCardChromeCacheForTests();
      resetAuthorCardCacheForTests();
      const cards = [
        {
          canonical_url: "https://www.wired-test.example/story/tech-1/",
          source_domain: "wired-test.example",
          source_name: "Wired Test",
          author_name: "Steven Levy",
          primary_author_id: null,
          author_avatar_url: null,
          authors: [{ name: "Steven Levy" }],
        },
      ];
      await hydrateDiscoverCardsWithAuthorRegistry(
        cards,
        env,
        "https://api.readerpod.example/v1/discover/feed",
        ctx,
        { requestCache: createDiscoverRequestProofCache() }
      );
      assert.match(cards[0].author_avatar_url || "", /^https:\/\/api\.readerpod\.example\/v1\/authors\/avatar\/[a-f0-9]{64}\.png$/);

      // 2. Portraitless author got stamped with AUTHOR_AVATAR_ENRICHMENT_VERSION so it will NEVER loop!
      const checkedPortraitless = await lookupAuthorRegistry(env, { authorId: portraitlessAuthor.author_id });
      assert.equal(checkedPortraitless.record?.avatar_r2_key, null);
      assert.equal(checkedPortraitless.record?.avatar_enrichment_version, AUTHOR_AVATAR_ENRICHMENT_VERSION);
      assert.equal(shouldBackfillAuthorRecord(checkedPortraitless.record, AUTHOR_AVATAR_ENRICHMENT_VERSION), false);

      // 3. Tick 2 (Pass 2) sweeps remaining full_registry -> skips already-v2 Discover authors, enqueues only Maya Lin!
      const tick2 = await maybeRunAuthorAvatarBackfill(env, new Date("2026-12-24T06:15:00Z"), ctx);
      assert.equal(tick2.phase, "complete");
      assert.deepEqual(queue.sent.map((m) => m.body.authorName), ["Maya Lin"]);
      assert.equal(queue.sent[0].body.backfillPhase, "full_registry");

      const pass2Messages = queue.sent.splice(0).map((item, idx) => ({
        id: `backfill-p2-${idx}`,
        attempts: 1,
        body: item.body,
        ack() {},
        retry() {
          assert.fail(`Unexpected retry for ${item.body.authorName}`);
        },
      }));
      await worker.queue(
        { queue: "readerpod-import-jobs", messages: pass2Messages, ackAll() {}, retryAll() {} },
        env,
        ctx
      );
      await ctx.flush();

      // Maya Lin is healed in R2 + by-summary, AND card-chrome.json is NOT bloated with non-Discover authors!
      const healedMaya = await lookupAuthorRegistry(env, { authorId: nonDiscoverAuthor.author_id });
      assert.ok(healedMaya.record?.avatar_r2_key?.startsWith("authors/avatars/"));
      assert.equal(healedMaya.record?.avatar_enrichment_version, AUTHOR_AVATAR_ENRICHMENT_VERSION);

      const mayaSummary = await (await bucket.get(authorRegistrySummaryByCompositeKey("archive-press.example", "Maya Lin"))).json();
      assert.equal(mayaSummary.avatar_r2_key, healedMaya.record.avatar_r2_key);

      const chromeAfterPass2 = await (await bucket.get(DISCOVER_CARD_CHROME_KEY)).json();
      assert.equal(
        chromeAfterPass2.authors["archive-press.example::maya-lin"],
        undefined,
        "full_registry backfill must not bloat discover/publication/v1/card-chrome.json with non-Discover authors"
      );
      assert.equal(aiCalls, 0);
      assert.equal(firecrawlCalls, 0);
    } finally {
      globalThis.fetch = origFetch;
    }
  });

  it("Pass 1 resumes cleanly via discover_offset across bounded ticks and full_registry updates existing stale card-chrome entries", async () => {
    resetRssOnlyCacheForTests();
    resetAuthorCardCacheForTests();
    resetDiscoverCardChromeCacheForTests();
    resetDiscoverCacheForTests();

    const bucket = createPaginatedCountingR2Bucket();
    const queue = createQueueMock();
    const ctx = createExecutionContextMock();
    const env = {
      CONTENT_BUCKET: bucket,
      IMPORT_QUEUE: queue,
      PUBLIC_API_ORIGIN: "https://api.readerpod.example",
    };

    const items = Array.from({ length: 5 }, (_, i) => ({
      content_kind: "article",
      source_domain: `journal-${i + 1}.example`,
      source_name: `Journal ${i + 1}`,
      author_name: `Reporter ${i + 1}`,
      canonical_url: `https://www.journal-${i + 1}.example/story/1`,
    }));
    await bucket.put(PUBLISHED_READING_KEY, JSON.stringify({ automated: true, items }));

    // Bound Pass 1 to 2 enqueues per tick -> 5 authors span 3 ticks before advancing to full_registry
    const t1 = await maybeRunAuthorAvatarBackfill(env, new Date("2026-12-24T06:00:00Z"), ctx, { maxEnqueuePerTick: 2 });
    assert.equal(t1.phase, "discover_priority");
    assert.equal(t1.enqueued_this_tick, 2);
    assert.equal(t1.state?.discover_offset, 2);

    const t2 = await maybeRunAuthorAvatarBackfill(env, new Date("2026-12-24T06:15:00Z"), ctx, { maxEnqueuePerTick: 2 });
    assert.equal(t2.phase, "discover_priority");
    assert.equal(t2.enqueued_this_tick, 2);
    assert.equal(t2.state?.discover_offset, 4);

    const t3 = await maybeRunAuthorAvatarBackfill(env, new Date("2026-12-24T06:30:00Z"), ctx, { maxEnqueuePerTick: 2 });
    assert.equal(t3.phase, "full_registry");
    assert.equal(t3.enqueued_this_tick, 1);
    assert.equal(t3.state?.discover_offset, 5);
    assert.deepEqual(queue.sent.map((m) => m.body.authorName), [
      "Reporter 1",
      "Reporter 2",
      "Reporter 3",
      "Reporter 4",
      "Reporter 5",
    ]);

    // Verify full_registry backfill ALSO refreshes an author ALREADY present in card-chrome.json with stale null avatar
    const chromeAuthor = await makeAuthorRecord("chrome-pub.example", "Claire Bennett", {
      profile_url: "https://www.chrome-pub.example/author/claire-bennett/",
      same_as: ["https://www.chrome-pub.example/author/claire-bennett/"],
    });
    await saveAuthorRegistryRecord(env, chromeAuthor);
    await buildAndWriteDiscoverCardChrome(env, [
      { source_domain: "chrome-pub.example", author_name: "Claire Bennett" },
    ]);
    assert.equal(
      (await (await bucket.get(DISCOVER_CARD_CHROME_KEY)).json()).authors["chrome-pub.example::claire-bennett"]?.avatar_r2_key,
      null
    );

    const origFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (url === "https://www.chrome-pub.example/author/claire-bennett/") {
          return new Response(
            buildHydrationProfileHtml(
              "Claire Bennett",
              "https://cdn.chrome-pub.example/claire.png",
              "Claire Bennett writes essays on science and policy."
            ),
            { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } }
          );
        }
        if (url === "https://cdn.chrome-pub.example/claire.png") {
          return new Response(TINY_PNG_BYTES, { status: 200, headers: { "Content-Type": "image/png" } });
        }
        return new Response("Not Found", { status: 404 });
      };

      await worker.queue(
        {
          queue: "readerpod-import-jobs",
          messages: [
            {
              id: "full-reg-chrome-1",
              attempts: 1,
              body: {
                kind: "author_enrich",
                authorId: chromeAuthor.author_id,
                domain: "chrome-pub.example",
                authorName: "Claire Bennett",
                profileUrl: "https://www.chrome-pub.example/author/claire-bennett/",
                trigger: "avatar_backfill",
                reason: `avatar_backfill_v${AUTHOR_AVATAR_ENRICHMENT_VERSION}`,
                backfillPhase: "full_registry",
                disablePaidFallback: true,
                idempotencyKey: "test-full-reg-chrome-1",
                enqueuedAt: "2026-12-24T06:45:00.000Z",
              },
              ack() {},
              retry() {
                assert.fail("Unexpected retry for full_registry chrome refresh");
              },
            },
          ],
          ackAll() {},
          retryAll() {},
        },
        env,
        ctx
      );
      await ctx.flush();

      const updatedChrome = await (await bucket.get(DISCOVER_CARD_CHROME_KEY)).json();
      assert.ok(
        updatedChrome.authors["chrome-pub.example::claire-bennett"]?.avatar_r2_key?.startsWith("authors/avatars/"),
        "full_registry backfill must refresh stale avatar_r2_key for authors already present in card-chrome.json"
      );
    } finally {
      globalThis.fetch = origFetch;
    }
  });
});
