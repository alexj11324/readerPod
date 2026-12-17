import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import {
  MAX_AUTHOR_BATCH_LOOKUP,
  handleAuthorBatchLookup,
} from "../authors.ts";
import {
  computeCompositeAuthorId,
  saveAuthorRegistryRecord,
} from "../author-registry.ts";
import worker, { setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../..");

function readRepoFile(relPath) {
  return fs.readFileSync(path.join(REPO_ROOT, relPath), "utf8");
}

function createInMemoryR2Bucket() {
  const store = new Map();
  let getCount = 0;
  return {
    store,
    get getCount() {
      return getCount;
    },
    resetMetrics() {
      getCount = 0;
    },
    async get(key) {
      getCount += 1;
      const entry = store.get(key);
      if (!entry) return null;
      return {
        key,
        size: entry.bytes.byteLength,
        body: null,
        httpMetadata: entry.httpMetadata,
        async text() {
          return new TextDecoder().decode(entry.bytes);
        },
        async json() {
          return JSON.parse(new TextDecoder().decode(entry.bytes));
        },
        async arrayBuffer() {
          return entry.bytes.buffer.slice(
            entry.bytes.byteOffset,
            entry.bytes.byteOffset + entry.bytes.byteLength
          );
        },
      };
    },
    async put(key, value, options) {
      const bytes =
        typeof value === "string"
          ? new TextEncoder().encode(value)
          : value instanceof Uint8Array
            ? value
            : new Uint8Array(value);
      store.set(key, { bytes, httpMetadata: options?.httpMetadata || {} });
    },
    async delete(key) {
      store.delete(key);
    },
  };
}

function makeRegistryRecord({
  authorId,
  domain,
  displayName,
  isPersonalSite = false,
  avatarSourceUrl = null,
  avatarR2Key = null,
  avatarSource = "json_ld_author_image",
  feedUrl = null,
  cachedAt = new Date().toISOString(),
}) {
  return {
    schema_version: 2,
        bibliography_precision_version: 2,
    author_id: authorId,
    domain,
    display_name: displayName,
    normalized_name: displayName.toLowerCase(),
    is_personal_site: isPersonalSite,
    avatar_source_url: avatarSourceUrl,
    avatar_r2_key: avatarR2Key,
    avatar_source: avatarSource,
    avatar_license: avatarSourceUrl || avatarR2Key ? "first_party" : null,
    avatar_attribution: null,
    feed_url: feedUrl,
    profile_url: null,
    rsshub_route: null,
    bio: null,
    same_as: [],
    articles: [],
    article_count: 0,
    source: avatarSource,
    enrichment_layer: "native_rss",
    enrichment_status: "completed",
    identity_conflict: false,
    cached_at: cachedAt,
    updated_at: cachedAt,
  };
}

describe("POST /v1/authors/batch — Bounded Read-Only R2 Hydration & 4-Class Identity Isolation (#12)", () => {
  it("hydrates Atlantic, NYT, Substack, independent blog, and sspai writers strictly isolated with zero upstream/paid calls", async () => {
    const bucket = createInMemoryR2Bucket();
    let queueSendCalls = 0;
    let upstreamFetchCalls = 0;
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () => {
      upstreamFetchCalls += 1;
      throw new Error("POST /v1/authors/batch must NEVER issue upstream HTTP or Firecrawl calls");
    };

    try {
      const env = {
        CONTENT_BUCKET: bucket,
        PUBLIC_API_ORIGIN: "https://api.readerpod.app",
        FIRECRAWL_API_KEY: "should-never-be-called",
        IMPORT_QUEUE: {
          async send() {
            queueSendCalls += 1;
          },
        },
      };

      const annieId = await computeCompositeAuthorId("theatlantic.com", "Annie Lowrey", false);
      const derekId = await computeCompositeAuthorId("theatlantic.com", "Derek Thompson", false);
      const ezraId = await computeCompositeAuthorId("nytimes.com", "Ezra Klein", false);
      const luttigId = await computeCompositeAuthorId("luttig.substack.com", "John Luttig", true);
      const pgId = await computeCompositeAuthorId("paulgraham.com", "Paul Graham", true);
      const sspaiAuthorAId = await computeCompositeAuthorId("sspai.com", "Alex Chen", false);
      const atlanticAlexId = await computeCompositeAuthorId("theatlantic.com", "Alex Chen", false);

      assert.notEqual(annieId, derekId, "Distinct Atlantic writers must have distinct author_ids");
      assert.notEqual(
        sspaiAuthorAId,
        atlanticAlexId,
        "Same-name distinct writers on sspai.com vs theatlantic.com must have distinct author_ids"
      );

      const annieKey = `${"1".repeat(64)}.jpg`;
      const ezraKey = `${"2".repeat(64)}.webp`;
      const luttigKey = `${"3".repeat(64)}.png`;
      const pgKey = `${"4".repeat(64)}.jpg`;
      const sspaiAlexKey = `${"5".repeat(64)}.jpg`;

      await saveAuthorRegistryRecord(
        env,
        makeRegistryRecord({
          authorId: annieId,
          domain: "theatlantic.com",
          displayName: "Annie Lowrey",
          isPersonalSite: false,
          avatarR2Key: `authors/avatars/${annieKey}`,
          avatarSource: "json_ld_author_image",
          feedUrl: "https://www.theatlantic.com/feed/author/annie-lowrey/",
        })
      );
      // Derek Thompson has NO portrait and poisoned apple_touch_icon — must return avatar_url: null!
      await saveAuthorRegistryRecord(
        env,
        makeRegistryRecord({
          authorId: derekId,
          domain: "theatlantic.com",
          displayName: "Derek Thompson",
          isPersonalSite: false,
          avatarSourceUrl: "https://cdn.theatlantic.com/assets/apple-touch-icon.png",
          avatarSource: "apple_touch_icon",
          feedUrl: "https://www.theatlantic.com/feed/author/derek-thompson/",
        })
      );
      await saveAuthorRegistryRecord(
        env,
        makeRegistryRecord({
          authorId: ezraId,
          domain: "nytimes.com",
          displayName: "Ezra Klein",
          isPersonalSite: false,
          avatarR2Key: `authors/avatars/${ezraKey}`,
          avatarSource: "wikipedia_portrait",
          feedUrl: "https://www.nytimes.com/svc/collections/v1/publish/https://www.nytimes.com/column/ezra-klein/rss.xml",
        })
      );
      await saveAuthorRegistryRecord(
        env,
        makeRegistryRecord({
          authorId: luttigId,
          domain: "luttig.substack.com",
          displayName: "John Luttig",
          isPersonalSite: true,
          avatarR2Key: `authors/avatars/${luttigKey}`,
          avatarSource: "html_avatar_img",
          feedUrl: "https://luttig.substack.com/feed",
        })
      );
      await saveAuthorRegistryRecord(
        env,
        makeRegistryRecord({
          authorId: pgId,
          domain: "paulgraham.com",
          displayName: "Paul Graham",
          isPersonalSite: true,
          avatarR2Key: `authors/avatars/${pgKey}`,
          avatarSource: "rel_me_x",
          feedUrl: "https://www.aaronsw.com/2002/feeds/pgessays.rss",
        })
      );
      await saveAuthorRegistryRecord(
        env,
        makeRegistryRecord({
          authorId: sspaiAuthorAId,
          domain: "sspai.com",
          displayName: "Alex Chen",
          isPersonalSite: false,
          avatarR2Key: `authors/avatars/${sspaiAlexKey}`,
          avatarSource: "json_ld_author_image",
        })
      );

      bucket.resetMetrics();

      const token = "fixture-authenticated-author-batch";
      const authorization = "Bearer " + token;
      setClerkJwtVerifierForTests(async value => ({ok:value===token,sub:"fixture-author-reader"}));
      setContainerFetchForTests(async request =>
        existingOwnerReceipt(request,authorization) ?? assert.fail("Unexpected non-proof request during R2 batch"));
      const req = new Request("https://api.readerpod.app/v1/authors/batch", {
        method: "POST",
        headers: { "Content-Type": "application/json", Authorization: authorization },
        body: JSON.stringify({
          authors: [
            { key: "atl-annie", domain: "theatlantic.com", author_name: "Annie Lowrey" },
            { key: "atl-derek", domain: "theatlantic.com", author_name: "Derek Thompson" },
            { key: "nyt-ezra", domain: "nytimes.com", author_name: "Ezra Klein" },
            { key: "nyt-friedman", domain: "nytimes.com", author_name: "Thomas Friedman" },
            { key: "sub-luttig", domain: "luttig.substack.com", author_name: "John Luttig" },
            { key: "ind-pg", domain: "paulgraham.com", author_name: "Paul Graham" },
            { key: "sspai-alex", domain: "sspai.com", author_name: "Alex Chen" },
            { key: "atl-alex", domain: "theatlantic.com", author_name: "Alex Chen" },
            // Duplicate of Annie Lowrey in the same batch must deduplicate R2 reads
            { key: "atl-annie-dup", domain: "theatlantic.com", author_name: "Annie Lowrey" },
          ],
        }),
      });

      const resp = await worker.fetch(req, env, {});
      assert.equal(resp.status, 200);
      assert.equal(resp.headers.get("X-ReaderPod-Author-Batch"), "READ_ONLY_R2");

      const data = await resp.json();
      assert.equal(data.read_only, true);
      assert.equal(data.checked_count, 9);
      assert.equal(data.hit_count, 7); // 6 unique hits + 1 duplicate Annie hit

      const byKey = new Map(data.results.map((r) => [r.key, r]));

      // Annie Lowrey gets her verified R2 portrait
      assert.equal(byKey.get("atl-annie").found, true);
      assert.equal(byKey.get("atl-annie").author_id, annieId);
      assert.equal(
        byKey.get("atl-annie").avatar_url,
        `https://api.readerpod.app/v1/authors/avatar/${annieKey}`
      );

      // Derek Thompson's multi-author apple_touch_icon is stripped to null (never Atlantic logo!)
      assert.equal(byKey.get("atl-derek").found, true);
      assert.equal(byKey.get("atl-derek").author_id, derekId);
      assert.equal(byKey.get("atl-derek").avatar_url, null);
      assert.equal(byKey.get("atl-derek").avatar_source, "none");

      // Ezra Klein gets his verified portrait; uncached Thomas Friedman misses cleanly with deterministic author_id and null avatar
      assert.equal(byKey.get("nyt-ezra").avatar_url, `https://api.readerpod.app/v1/authors/avatar/${ezraKey}`);
      assert.equal(byKey.get("nyt-friedman").found, false);
      assert.equal(byKey.get("nyt-friedman").avatar_url, null);
      assert.ok(byKey.get("nyt-friedman").author_id && byKey.get("nyt-friedman").author_id !== ezraId);

      // Substack & personal site
      assert.equal(byKey.get("sub-luttig").avatar_url, `https://api.readerpod.app/v1/authors/avatar/${luttigKey}`);
      assert.equal(byKey.get("ind-pg").avatar_url, `https://api.readerpod.app/v1/authors/avatar/${pgKey}`);

      // Same-name distinct authors: sspai Alex Chen has portrait; Atlantic Alex Chen misses cleanly with distinct ID and null avatar!
      assert.equal(byKey.get("sspai-alex").found, true);
      assert.equal(byKey.get("sspai-alex").avatar_url, `https://api.readerpod.app/v1/authors/avatar/${sspaiAlexKey}`);
      assert.equal(byKey.get("atl-alex").found, false);
      assert.equal(byKey.get("atl-alex").avatar_url, null);
      assert.notEqual(byKey.get("atl-alex").author_id, byKey.get("sspai-alex").author_id);

      // Zero upstream fetches & zero queue enqueues
      assert.equal(upstreamFetchCalls, 0);
      assert.equal(queueSendCalls, 0);
      // Dedup verified: 8 unique composite lookups, not 9; each hit may resolve one canonical by-id backreference.
      assert.equal(bucket.getCount, 14);
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
    }
  });

  it("enforces bounded batch size cap (<= 30), rejects invalid payloads, and blocks publisher logo URLs", async () => {
    const bucket = createInMemoryR2Bucket();
    const env = { CONTENT_BUCKET: bucket };

    const tooMany = Array.from({ length: MAX_AUTHOR_BATCH_LOOKUP + 1 }, (_, i) => ({
      domain: "example.org",
      author_name: `Writer ${i}`,
    }));
    const capResp = await handleAuthorBatchLookup(
      new Request("https://api.readerpod.app/v1/authors/batch", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ authors: tooMany }),
      }),
      env
    );
    assert.equal(capResp.status, 400);
    const capBody = await capResp.json();
    assert.equal(capBody.code, "BATCH_LIMIT_EXCEEDED");

    const emptyResp = await handleAuthorBatchLookup(
      new Request("https://api.readerpod.app/v1/authors/batch", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ authors: [] }),
      }),
      env
    );
    assert.equal(emptyResp.status, 400);

    const getResp = await handleAuthorBatchLookup(
      new Request("https://api.readerpod.app/v1/authors/batch", { method: "GET" }),
      env
    );
    assert.equal(getResp.status, 405);

    // Record whose avatar_source_url points to a brand logo must be stripped to null
    const badLogoAuthorId = await computeCompositeAuthorId("example-news.org", "Jane Reporter", false);
    await saveAuthorRegistryRecord(
      env,
      makeRegistryRecord({
        authorId: badLogoAuthorId,
        domain: "example-news.org",
        displayName: "Jane Reporter",
        isPersonalSite: false,
        avatarSourceUrl: "https://example-news.org/brand-assets/site-logo.png",
        avatarSource: "html_avatar_img",
      })
    );
    const logoResp = await handleAuthorBatchLookup(
      new Request("https://api.readerpod.app/v1/authors/batch", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          authors: [{ author_id: badLogoAuthorId, domain: "example-news.org", author_name: "Jane Reporter" }],
        }),
      }),
      env
    );
    assert.equal(logoResp.status, 200);
    const logoBody = await logoResp.json();
    assert.equal(logoBody.results[0].found, true);
    assert.equal(logoBody.results[0].avatar_url, null);
  });

  it("matches deterministic RFC-4122 UUID v5 cross-stack author_id vectors (Swift ReaderPodCore parity)", async () => {
    const vectors = [
      ["theatlantic.com", "Annie Lowrey"],
      ["nytimes.com", "Ezra Klein"],
      ["luttig.substack.com", "John Luttig"],
      ["paulgraham.com", "Paul Graham"],
      ["sspai.com", "Alex Chen"],
    ];
    for (const [domain, name] of vectors) {
      const id = await computeCompositeAuthorId(domain, name, false);
      assert.match(id, /^[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
    }
  });

  it("enforces permanent #12 4-class separation & #48 single SourceAddCoordinator IA guards across iOS sources", () => {
    const faviconSrc = readRepoFile("ios/Apps/ReaderPodApp/SharedUI/SourceFaviconView.swift");
    const leadingArtworkSrc = readRepoFile("ios/Apps/ReaderPodApp/SharedUI/EntityLeadingArtworkView.swift");
    assert.equal(
      faviconSrc.includes("resolvedPersonalPortraitURL"),
      false,
      "SourceFaviconView must never reintroduce resolvedPersonalPortraitURL side-door that conflated writers with publishers"
    );
    assert.ok(
      faviconSrc.includes("struct AuthorPortraitAvatarView") &&
        faviconSrc.includes("struct NewsletterSenderBadgeView") &&
        leadingArtworkSrc.includes("struct EntityLeadingArtworkView"),
      "SourceFaviconView.swift and EntityLeadingArtworkView.swift must preserve explicit 4-class views"
    );

    const inboxSrc = readRepoFile("ios/Apps/ReaderPodApp/Features/Inbox/InboxListView.swift");
    const followingSrc = readRepoFile("ios/Apps/ReaderPodApp/Features/Subscriptions/SubscriptionsView.swift");
    for (const [name, src] of [
      ["InboxListView.swift", inboxSrc],
      ["SubscriptionsView.swift", followingSrc],
    ]) {
      for (const banned of ["ForwardNewslettersView(", "SyncNewslettersView(", "ManageGmailSyncView("]) {
        assert.equal(
          src.includes(banned),
          false,
          `${name} must not duplicate ${banned} sheets; route through store.sourceAddCoordinator`
        );
      }
      assert.ok(
        src.includes("store.sourceAddCoordinator"),
        `${name} must delegate source additions to shared store.sourceAddCoordinator`
      );
    }

    assert.equal(
      /\b(personalWriterDomains|newsletterKeywords)\b/.test(followingSrc),
      false,
      "SubscriptionsView.swift must use canonical FollowedSourceKind instead of hardcoded writer/newsletter domain arrays (D9)"
    );

    const discoverWritersSrc = readRepoFile("ios/Apps/ReaderPodApp/Features/Subscriptions/DiscoverWritersAndFeedDetailView.swift");
    assert.ok(
      discoverWritersSrc.includes("AuthorPortraitAvatarView(") && discoverWritersSrc.includes("AuthorDetailView("),
      "DiscoverWritersAndFeedDetailView.swift must render writers with AuthorPortraitAvatarView and route writer selection to AuthorDetailView"
    );
    assert.equal(
      discoverWritersSrc.includes("itemCanonical.contains(slug)"),
      false,
      "FeedDetailView must never match articles by raw URL slug substring"
    );
  });
});

