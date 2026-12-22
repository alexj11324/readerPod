import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import {
  DIRECTORY_DOMAIN_INDEX_R2_KEY,
  DIRECTORY_LIVE_SNAPSHOT_R2_KEY,
  DIRECTORY_SEARCH_INDEX_R2_KEY,
  canonicalFeedKey,
  isDirtyDirectoryTitle,
  isThirdPartyFeedProxyUrl,
  normalizeLanguageCode,
  syncLiveFeedDirectory,
} from "../directory-sync.ts";
import {
  CURATED_DISCOVER_SOURCES,
  allocateDiscoverSourceCandidateBudgets,
} from "../discover.ts";
import { discoverOwnerPaywallHeld, discoverOwnerPaywallUrl } from "../discover-owner-paywall.ts";
import { buildCompleteDiscoverSourceAccessRegistry } from "../discover-source-registry.ts";
import { handleFeedDirectoryGet, handleFeedResolvePost } from "../feed-directory.ts";
import { isSafePublicHttpUrl } from "../feed-parser.ts";
import {
  INDEPENDENT_BLOGS_CATALOG,
  INDEPENDENT_BLOGS_PROVENANCE,
  INDEPENDENT_DISCOVER_SOURCES,
} from "../independent-blogs.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../..");

const EXTRA_FORBIDDEN_PROXY_PATTERNS = [
  /(?:^|\.)rsshub\.bestblogs\.dev$/i,
  /(?:^|\.)wechat2rss\./i,
  /(?:^|\.)rss\.qiaomu\.ai$/i,
  /(?:^|\.)rssweball\.top$/i,
  /(?:^|\.)hnrss\.org$/i,
  /^my-rssh-/i,
  /^raw\.githubusercontent\.com$/i,
];

function createMemoryR2(initial = {}) {
  const store = new Map(Object.entries(initial));
  return {
    store,
    async get(key) {
      if (!store.has(key)) return null;
      const val = store.get(key);
      const raw = typeof val === "string" ? val : JSON.stringify(val);
      return {
        key,
        size: raw.length,
        async text() {
          return raw;
        },
        async json() {
          return JSON.parse(raw);
        },
      };
    },
    async put(key, value) {
      store.set(key, typeof value === "string" ? value : String(value));
    },
  };
}

describe("Live-Validated Independent Blogs Catalog (Phase 1 Expansion)", () => {
  it("enforces single-source registry integrity: unique slugs & feed URLs, public HTTP(S), valid languages, clean titles, and language-clean subtitles", () => {
    assert.equal(INDEPENDENT_BLOGS_CATALOG.schema_version, 1);
    assert.equal(INDEPENDENT_BLOGS_CATALOG.validation_provenance, "live_rss_validated_2026-12-22");
    assert.equal(INDEPENDENT_BLOGS_PROVENANCE, "live_rss_validated_2026-12-22");
    assert.ok(INDEPENDENT_BLOGS_CATALOG.blogs.length >= 1_000, `Expected >= 1,000 live blogs, got ${INDEPENDENT_BLOGS_CATALOG.blogs.length}`);

    const seenSlugs = new Set();
    const seenFeedKeys = new Set();
    const langCounts = new Map();

    for (const blog of INDEPENDENT_BLOGS_CATALOG.blogs) {
      assert.match(blog.slug, /^[a-z0-9][a-z0-9-]*$/, `Invalid slug format: ${blog.slug}`);
      assert.equal(seenSlugs.has(blog.slug), false, `Duplicate slug: ${blog.slug}`);
      seenSlugs.add(blog.slug);

      assert.equal(isDirtyDirectoryTitle(blog.name), false, `Dirty title for ${blog.slug}: ${blog.name}`);
      assert.equal(isSafePublicHttpUrl(blog.feed_url), true, `Unsafe feed_url for ${blog.slug}: ${blog.feed_url}`);
      assert.equal(isSafePublicHttpUrl(blog.site_url), true, `Unsafe site_url for ${blog.slug}: ${blog.site_url}`);

      const feedKey = canonicalFeedKey(blog.feed_url);
      assert.ok(feedKey, `Missing canonical feed key for ${blog.slug}`);
      assert.equal(seenFeedKeys.has(feedKey), false, `Duplicate feed_url key: ${feedKey}`);
      seenFeedKeys.add(feedKey);

      const normalizedLang = normalizeLanguageCode(blog.language);
      assert.equal(normalizedLang, blog.language, `Non-canonical language for ${blog.slug}: ${blog.language}`);
      assert.notEqual(normalizedLang, "all");
      langCounts.set(normalizedLang, (langCounts.get(normalizedLang) ?? 0) + 1);

      assert.ok(Array.isArray(blog.topics) && blog.topics.length >= 1, `Missing topics for ${blog.slug}`);

      // English entries must not leak Chinese descriptions into their subtitle
      if (blog.language === "en" && blog.subtitle) {
        assert.equal(
          /[\u4e00-\u9fff]/.test(blog.subtitle),
          false,
          `English blog ${blog.slug} must not carry CJK subtitle: ${blog.subtitle}`
        );
      }
    }

    assert.ok((langCounts.get("en") ?? 0) >= 500, `Expected >= 500 en blogs, got ${langCounts.get("en")}`);
    assert.ok((langCounts.get("zh-Hans") ?? 0) >= 500, `Expected >= 500 zh-Hans blogs, got ${langCounts.get("zh-Hans")}`);
  });

  it("contains ZERO overlap with owner paywall domains (ft.com, washingtonpost.com, wsj.com) and ZERO third-party proxy hosts", () => {
    // Also verify rss.qiaomu.ai is rejected by directory-sync proxy detector
    assert.equal(isThirdPartyFeedProxyUrl("https://rss.qiaomu.ai/feed/test"), true);
    assert.equal(isThirdPartyFeedProxyUrl("https://rsshub.bestblogs.dev/mp/123"), true);
    assert.equal(isThirdPartyFeedProxyUrl("https://wechat2rss.xlab.app/feed/abc.xml"), true);

    for (const blog of INDEPENDENT_BLOGS_CATALOG.blogs) {
      assert.equal(discoverOwnerPaywallHeld(blog.domain), false, `Owner paywall domain leaked: ${blog.domain}`);
      assert.equal(discoverOwnerPaywallUrl(blog.feed_url), false, `Owner paywall feed leaked: ${blog.feed_url}`);
      assert.equal(discoverOwnerPaywallUrl(blog.site_url), false, `Owner paywall site leaked: ${blog.site_url}`);

      assert.equal(isThirdPartyFeedProxyUrl(blog.feed_url), false, `Proxy feed leaked: ${blog.feed_url}`);
      assert.equal(isThirdPartyFeedProxyUrl(blog.site_url), false, `Proxy site leaked: ${blog.site_url}`);

      const feedHost = new URL(blog.feed_url).hostname.toLowerCase();
      const siteHost = new URL(blog.site_url).hostname.toLowerCase();
      for (const re of EXTRA_FORBIDDEN_PROXY_PATTERNS) {
        assert.equal(re.test(feedHost), false, `Forbidden proxy feed host ${feedHost} on ${blog.slug}`);
        assert.equal(re.test(siteHost), false, `Forbidden proxy site host ${siteHost} on ${blog.slug}`);
      }
    }
  });

  it("merges all live-validated blogs into synced R2 search & domain indexes for POST /v1/feeds/resolve while preserving GET /v1/feeds/directory authority & language isolation", async () => {
    const bucket = createMemoryR2();
    const mockFetch = async (input) => {
      const url = String(input);
      if (url.includes("rss.applemarketingtools.com/api/v2/us/podcasts/top/50/podcasts.json")) {
        return Response.json({
          feed: { results: [{ id: "701", name: "Authoritative Pod", artistName: "Host", url: "https://podcasts.apple.com/us/podcast/a/id701" }] },
        });
      }
      if (url.includes("itunes.apple.com/lookup") && url.includes("country=us")) {
        return Response.json({
          results: [{ collectionId: 701, collectionName: "Authoritative Pod", artistName: "Host", feedUrl: "https://podcasts.example.org/auth.xml" }],
        });
      }
      return new Response("Not Found", { status: 404 });
    };

    const now = new Date("2026-12-22T12:40:00Z");
    const syncRes = await syncLiveFeedDirectory(
      { CONTENT_BUCKET: bucket },
      { mode: "full", fetchImpl: mockFetch, now, probeBatchSize: 0, maxDomainDiscoveryProbes: 0, storefronts: ["us"] }
    );

    assert.equal(syncRes.sourceStats.live_validated_independent_blogs, INDEPENDENT_BLOGS_CATALOG.blogs.length);
    assert.equal(syncRes.searchIndex.items.length, INDEPENDENT_BLOGS_CATALOG.blogs.length);
    assert.ok(bucket.store.has(DIRECTORY_LIVE_SNAPSHOT_R2_KEY));
    assert.ok(bucket.store.has(DIRECTORY_SEARCH_INDEX_R2_KEY));
    assert.ok(bucket.store.has(DIRECTORY_DOMAIN_INDEX_R2_KEY));

    const sampleEn = INDEPENDENT_BLOGS_CATALOG.blogs.find((b) => b.language === "en" && b.discover_eligible);
    const sampleZh = INDEPENDENT_BLOGS_CATALOG.blogs.find((b) => b.language === "zh-Hans" && b.discover_eligible);
    assert.ok(sampleEn && sampleZh);

    // Unranked independent blogs never leak directly into GET /v1/feeds/directory charts
    const dirEnResp = await handleFeedDirectoryGet(
      new Request("https://api.getreaderpod.app/v1/feeds/directory?langs=en"),
      { CONTENT_BUCKET: bucket },
      { now }
    );
    const dirEnBody = await dirEnResp.json();
    assert.ok(dirEnBody.items.every((i) => i.language === "en"));
    assert.equal(dirEnBody.items.some((i) => i.feed_url === sampleEn.feed_url), false);
    assert.equal(dirEnBody.items.some((i) => i.feed_url === sampleZh.feed_url), false);

    // Both EN and zh-Hans blogs are immediately searchable via POST /v1/feeds/resolve
    const enResolveResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: sampleEn.name, langs: ["en"] }),
      }),
      { CONTENT_BUCKET: bucket },
      { now }
    );
    assert.equal(enResolveResp.status, 200);
    const enResolveBody = await enResolveResp.json();
    assert.ok(
      enResolveBody.candidates.some((c) => c.feed_url === sampleEn.feed_url && c.language === "en" && c.discovered_via === "directory_registry"),
      `Expected ${sampleEn.name} (${sampleEn.feed_url}) to resolve from v2-search-index.json`
    );

    const zhResolveResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: sampleZh.name, langs: ["zh-Hans"] }),
      }),
      { CONTENT_BUCKET: bucket },
      { now }
    );
    assert.equal(zhResolveResp.status, 200);
    const zhResolveBody = await zhResolveResp.json();
    assert.ok(
      zhResolveBody.candidates.some((c) => c.feed_url === sampleZh.feed_url && c.language === "zh-Hans" && c.discovered_via === "directory_registry"),
      `Expected ${sampleZh.name} (${sampleZh.feed_url}) to resolve from v2-search-index.json`
    );

    // Domain resolution hits v2-search-index / v2-domain-index with zero HTTP needed
    const domResolveResp = await handleFeedResolvePost(
      new Request("https://api.getreaderpod.app/v1/feeds/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ input: sampleZh.domain }),
      }),
      { CONTENT_BUCKET: bucket },
      { fetchImpl: async () => new Response("Not Found", { status: 404 }), now }
    );
    const domResolveBody = await domResolveResp.json();
    assert.ok(
      domResolveBody.candidates.some((c) => c.feed_url === sampleZh.feed_url),
      `Expected domain lookup for ${sampleZh.domain} to return ${sampleZh.feed_url}`
    );
  });

  it("maintains Discover supply parity between Edge Worker and Django catalog JSON with healthy dailyCandidateBudget allocation", () => {
    const rawJson = JSON.parse(
      fs.readFileSync(path.join(REPO_ROOT, "backend/apps/discovery/independent_blogs_catalog.json"), "utf8")
    );
    const eligibleFromJson = rawJson.blogs.filter((b) => b.discover_eligible);
    assert.equal(INDEPENDENT_DISCOVER_SOURCES.length, eligibleFromJson.length);
    assert.equal(INDEPENDENT_DISCOVER_SOURCES.length, 400);

    const workerBySlug = new Map(CURATED_DISCOVER_SOURCES.map((s) => [s.slug, s]));
    const registryBySlug = new Map(
      buildCompleteDiscoverSourceAccessRegistry(CURATED_DISCOVER_SOURCES).map((e) => [e.slug, e])
    );

    for (const entry of eligibleFromJson) {
      assert.ok(entry.feed_url.startsWith("https://"), `Discover source must use HTTPS: ${entry.slug}`);
      assert.ok(entry.last_published_at && entry.last_published_at >= "2025-12-22T00:00:00Z", `Discover source must be active within 12m: ${entry.slug}`);
      const workerSrc = workerBySlug.get(entry.slug);
      assert.ok(workerSrc, `Missing independent Discover source in Worker: ${entry.slug}`);
      assert.equal(workerSrc.feedUrl, entry.feed_url);
      assert.equal(workerSrc.domain, entry.domain);
      assert.equal(workerSrc.sourceCategory, "independent_blog");
      assert.equal(workerSrc.dailyCandidateBudget, 2);
      assert.equal(workerSrc.validationProvenance, INDEPENDENT_BLOGS_PROVENANCE);

      const audit = registryBySlug.get(entry.slug);
      assert.equal(audit?.status, "active_validated_free_public");
      assert.equal(audit?.last_verified_at, "2026-12-22");
    }

    // Verify daily candidate budget allocation keeps every active Discover source >= 1 (zero daily starvation)
    const activeSources = CURATED_DISCOVER_SOURCES.filter((s) => s.isActive !== false);
    const budgets = allocateDiscoverSourceCandidateBudgets(activeSources);
    const totalAllocated = [...budgets.values()].reduce((sum, n) => sum + n, 0);
    assert.ok(totalAllocated <= 700, `Total allocated daily budget must stay <= 700, got ${totalAllocated}`);
    for (const src of activeSources) {
      assert.ok((budgets.get(src.slug) ?? 0) >= 1, `Active Discover source starved to 0 candidates: ${src.slug}`);
    }
  });
});
