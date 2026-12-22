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
  isSharedRootDomainIndexHost,
  isThirdPartyFeedProxyUrl,
  isUserScopedPathUrl,
  normalizeLanguageCode,
  syncLiveFeedDirectory,
} from "../directory-sync.ts";
import {
  CURATED_DISCOVER_SOURCES,
  allocateDiscoverSourceCandidateBudgets,
  parseRssOrAtomFeed,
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

const FORBIDDEN_PAYWALL_CDN_ALIAS_HOSTS = new Set([
  "feeds.a.dj.com",
  "feeds.content.dowjones.io",
]);

const FORBIDDEN_OWNER_PAYWALL_TITLE_PATTERNS = [
  /\bwsj(?:\.com)?\b/i,
  /\bwall street journal\b/i,
  /\bfinancial times\b/i,
  /\bwashington post\b/i,
];

const FORBIDDEN_PODCAST_HOST_SUFFIXES = [
  "anchor.fm",
  "audioboom.com",
  "libsyn.com",
  "libsynpro.com",
  "podbean.com",
  "megaphone.fm",
  "simplecast.com",
  "redcircle.com",
  "fireside.fm",
  "art19.com",
  "acast.com",
  "transistor.fm",
  "buzzsprout.com",
  "omnycontent.com",
  "atp.fm",
  "twit.tv",
  "relay.fm",
  "podcasts.files.bbci.co.uk",
  "feeds.npr.org",
  "feeds.wnyc.org",
  "feeds.codenewbie.org",
  "feeds.thememorypalace.us",
  "feed.songexploder.net",
];

const FORBIDDEN_PODCAST_SUBTITLE_OR_TITLE_PATTERNS = [
  /\b(?:weekly|daily|monthly|bi-?weekly|information security|history|science|tech)\s+podcast\b/i,
  /\bthe podcast['’]s\b/i,
  /\bhardcore history\b/i,
  /\bandroid developers backstage\b/i,
  /\bsong exploder\b/i,
];

const FORBIDDEN_BROADCAST_DUPE_HOSTS = new Set([
  "feeds.bbci.co.uk",
  "rss.cnn.com",
  "feeds.skynews.com",
  "rss.sciam.com",
]);

const SHARED_MULTI_TENANT_ROOT_DOMAINS = [
  "buttondown.com",
  "bearblog.dev",
  "world.hey.com",
  "quaily.com",
  "persumi.com",
  "devblogs.microsoft.com",
  "blogs.msdn.microsoft.com",
  "chiark.greenend.org.uk",
  "utcc.utoronto.ca",
  "substack.com",
  "medium.com",
  "github.io",
  "feeds.feedburner.com",
  "feeds2.feedburner.com",
  "wordpress.com",
  "blogspot.com",
  "tumblr.com",
];

const FOLLOW_VERIFICATION_TOKEN_RE = /feedId\s*:|userId\s*:|follow_challenge/i;

function matchesHostSuffix(host, suffix) {
  return host === suffix || host.endsWith(`.${suffix}`);
}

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
  it("enforces single-source registry integrity: unique slugs & feed URLs, public HTTP(S), valid languages, clean titles/subtitles, and non-future timestamps", () => {
    assert.equal(INDEPENDENT_BLOGS_CATALOG.schema_version, 1);
    assert.equal(INDEPENDENT_BLOGS_CATALOG.validation_provenance, "live_rss_validated_2026-12-22");
    assert.equal(INDEPENDENT_BLOGS_PROVENANCE, "live_rss_validated_2026-12-22");
    assert.ok(INDEPENDENT_BLOGS_CATALOG.blogs.length >= 1_000, `Expected >= 1,000 live blogs, got ${INDEPENDENT_BLOGS_CATALOG.blogs.length}`);

    const validatedAt = INDEPENDENT_BLOGS_CATALOG.validated_at;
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

      // Generic feed-CDN or feeds.*/rss.*/feed.* subdomains must not be stored as the blog's own domain
      assert.equal(
        /^(?:feeds?2?|rss)\./i.test(blog.domain),
        false,
        `Feed/RSS subdomain stored as blog domain on ${blog.slug}: ${blog.domain}`
      );
      // Zero stub-feeds, corrupted search-result titles, or reblogged TechCrunch FeedBurner wrappers
      assert.equal(/stub-feeds?/i.test(blog.feed_url), false, `Stub feed leaked on ${blog.slug}: ${blog.feed_url}`);
      assert.equal(/search records found/i.test(blog.name), false, `Corrupted search-result title on ${blog.slug}: ${blog.name}`);
      assert.equal(
        blog.feed_url.toLowerCase() === "https://feeds.feedburner.com/techcrunch",
        false,
        `Spam TechCrunch FeedBurner alias leaked on ${blog.slug}`
      );

      // Zero Follow / verification tokens in subtitles or titles
      assert.equal(FOLLOW_VERIFICATION_TOKEN_RE.test(blog.subtitle || ""), false, `Follow verification token leaked in subtitle of ${blog.slug}: ${blog.subtitle}`);
      assert.equal(FOLLOW_VERIFICATION_TOKEN_RE.test(blog.name || ""), false, `Follow verification token leaked in name of ${blog.slug}`);

      // Zero future last_published_at timestamps (> validated_at)
      if (blog.last_published_at) {
        assert.ok(
          blog.last_published_at <= validatedAt,
          `Future last_published_at (${blog.last_published_at} > ${validatedAt}) on ${blog.slug}`
        );
      }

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
      // Explicitly verify previously misclassified Chinese blogs are zh-Hans
      if (["indie-supertechfans", "indie-kefan", "indie-linchangyu"].includes(blog.slug)) {
        assert.equal(blog.language, "zh-Hans", `${blog.slug} must be classified as zh-Hans`);
      }
    }

    assert.ok((langCounts.get("en") ?? 0) >= 500, `Expected >= 500 en blogs, got ${langCounts.get("en")}`);
    assert.ok((langCounts.get("zh-Hans") ?? 0) >= 500, `Expected >= 500 zh-Hans blogs, got ${langCounts.get("zh-Hans")}`);
  });

  it("contains ZERO overlap with owner paywall domains/CDN aliases, ZERO third-party proxy hosts, and ZERO audio-only podcast/broadcast-dupe feeds", () => {
    // Also verify rss.qiaomu.ai is rejected by directory-sync proxy detector
    assert.equal(isThirdPartyFeedProxyUrl("https://rss.qiaomu.ai/feed/test"), true);
    assert.equal(isThirdPartyFeedProxyUrl("https://rsshub.bestblogs.dev/mp/123"), true);
    assert.equal(isThirdPartyFeedProxyUrl("https://wechat2rss.xlab.app/feed/abc.xml"), true);

    for (const blog of INDEPENDENT_BLOGS_CATALOG.blogs) {
      assert.equal(discoverOwnerPaywallHeld(blog.domain), false, `Owner paywall domain leaked: ${blog.domain}`);
      assert.equal(discoverOwnerPaywallUrl(blog.feed_url), false, `Owner paywall feed leaked: ${blog.feed_url}`);
      assert.equal(discoverOwnerPaywallUrl(blog.site_url), false, `Owner paywall site leaked: ${blog.site_url}`);

      const feedHost = new URL(blog.feed_url).hostname.toLowerCase();
      const siteHost = new URL(blog.site_url).hostname.toLowerCase();
      const domain = blog.domain.toLowerCase();

      // Paywall CDN aliases (e.g. WSJ Dow Jones RSS hosts) and owner-paywall publisher titles
      assert.equal(FORBIDDEN_PAYWALL_CDN_ALIAS_HOSTS.has(domain), false, `Paywall CDN alias domain leaked: ${domain}`);
      assert.equal(FORBIDDEN_PAYWALL_CDN_ALIAS_HOSTS.has(feedHost), false, `Paywall CDN alias feed host leaked: ${feedHost}`);
      assert.equal(FORBIDDEN_PAYWALL_CDN_ALIAS_HOSTS.has(siteHost), false, `Paywall CDN alias site host leaked: ${siteHost}`);
      for (const re of FORBIDDEN_OWNER_PAYWALL_TITLE_PATTERNS) {
        assert.equal(re.test(blog.name), false, `Owner paywall publisher title leaked on ${blog.slug}: ${blog.name}`);
      }

      // Third-party proxy hosts
      assert.equal(isThirdPartyFeedProxyUrl(blog.feed_url), false, `Proxy feed leaked: ${blog.feed_url}`);
      assert.equal(isThirdPartyFeedProxyUrl(blog.site_url), false, `Proxy site leaked: ${blog.site_url}`);
      for (const re of EXTRA_FORBIDDEN_PROXY_PATTERNS) {
        assert.equal(re.test(feedHost), false, `Forbidden proxy feed host ${feedHost} on ${blog.slug}`);
        assert.equal(re.test(siteHost), false, `Forbidden proxy site host ${siteHost} on ${blog.slug}`);
      }

      // Audio-only podcast hosting CDNs, podcast title/subtitle markers, & duplicate broadcast news feeds
      for (const suffix of FORBIDDEN_PODCAST_HOST_SUFFIXES) {
        assert.equal(matchesHostSuffix(domain, suffix), false, `Podcast host ${suffix} leaked in domain of ${blog.slug}`);
        assert.equal(matchesHostSuffix(feedHost, suffix), false, `Podcast host ${suffix} leaked in feed_url of ${blog.slug}`);
        assert.equal(matchesHostSuffix(siteHost, suffix), false, `Podcast host ${suffix} leaked in site_url of ${blog.slug}`);
      }
      for (const re of FORBIDDEN_PODCAST_SUBTITLE_OR_TITLE_PATTERNS) {
        assert.equal(re.test(blog.name), false, `Audio podcast title leaked on ${blog.slug}: ${blog.name}`);
        assert.equal(re.test(blog.subtitle || ""), false, `Audio podcast subtitle leaked on ${blog.slug}: ${blog.subtitle}`);
      }
      assert.equal(FORBIDDEN_BROADCAST_DUPE_HOSTS.has(domain), false, `Broadcast dupe domain leaked: ${domain}`);
      assert.equal(FORBIDDEN_BROADCAST_DUPE_HOSTS.has(feedHost), false, `Broadcast dupe feed host leaked: ${feedHost}`);
    }
  });

  it("merges all live-validated blogs into synced R2 search & domain indexes without letting shared multi-tenant root domains hijack v2-domain-index.json", async () => {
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

    // Shared multi-tenant / feed-CDN root domains MUST NEVER hijack v2-domain-index.json
    for (const rootHost of SHARED_MULTI_TENANT_ROOT_DOMAINS) {
      assert.equal(isSharedRootDomainIndexHost(rootHost), true, `${rootHost} must be recognized as shared root`);
      assert.equal(
        Object.hasOwn(syncRes.domainIndex.domains, rootHost),
        false,
        `Shared multi-tenant/feed-CDN root ${rootHost} must NEVER be registered in v2-domain-index.json`
      );
    }
    // User-scoped path URLs (/~user/, /u/user/, /@user/) must also NEVER hijack a host's root domainIndex entry
    assert.equal(isUserScopedPathUrl("https://chiark.greenend.org.uk/~sgtatham/quasiblog/feed.xml"), true);
    assert.equal(isUserScopedPathUrl("https://persumi.com/u/fredwu/feed/rss"), true);
    assert.equal(isUserScopedPathUrl("https://example.org/@alice/rss"), true);
    assert.equal(isUserScopedPathUrl("https://example.org/blog/feed.xml"), false);
    for (const [host, feedUrl] of Object.entries(syncRes.domainIndex.domains)) {
      assert.equal(
        isUserScopedPathUrl(feedUrl),
        false,
        `User-scoped feed URL ${feedUrl} must never hijack root domainIndex key ${host}`
      );
    }
    // Distinct tenant subdomains (e.g. addyo.substack.com) remain indexed cleanly
    assert.equal(isSharedRootDomainIndexHost("addyo.substack.com"), false);
    assert.equal(syncRes.domainIndex.domains["addyo.substack.com"], "https://addyo.substack.com/feed");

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

  it("maintains Discover supply parity, propagates zh-Hans language through parseRssOrAtomFeed, and keeps dailyCandidateBudget healthy", () => {
    const rawJson = JSON.parse(
      fs.readFileSync(path.join(REPO_ROOT, "backend/apps/discovery/independent_blogs_catalog.json"), "utf8")
    );
    const eligibleFromJson = rawJson.blogs.filter((b) => b.discover_eligible);
    assert.equal(INDEPENDENT_DISCOVER_SOURCES.length, eligibleFromJson.length);
    assert.ok(INDEPENDENT_DISCOVER_SOURCES.length >= 350 && INDEPENDENT_DISCOVER_SOURCES.length <= 400);

    const workerBySlug = new Map(CURATED_DISCOVER_SOURCES.map((s) => [s.slug, s]));
    const registryBySlug = new Map(
      buildCompleteDiscoverSourceAccessRegistry(CURATED_DISCOVER_SOURCES).map((e) => [e.slug, e])
    );

    for (const entry of eligibleFromJson) {
      assert.ok(entry.feed_url.startsWith("https://"), `Discover source must use HTTPS: ${entry.slug}`);
      assert.ok(
        entry.last_published_at &&
          entry.last_published_at >= "2025-12-22T00:00:00Z" &&
          entry.last_published_at <= rawJson.validated_at,
        `Discover source must be active within 12m and non-future: ${entry.slug}`
      );
      const workerSrc = workerBySlug.get(entry.slug);
      assert.ok(workerSrc, `Missing independent Discover source in Worker: ${entry.slug}`);
      assert.equal(workerSrc.feedUrl, entry.feed_url);
      assert.equal(workerSrc.domain, entry.domain);
      assert.equal(workerSrc.language, entry.language);
      assert.equal(workerSrc.sourceCategory, "independent_blog");
      assert.equal(workerSrc.dailyCandidateBudget, 2);
      assert.equal(workerSrc.validationProvenance, INDEPENDENT_BLOGS_PROVENANCE);

      const audit = registryBySlug.get(entry.slug);
      assert.equal(audit?.status, "active_validated_free_public");
      assert.equal(audit?.last_verified_at, "2026-12-22");
    }

    // Verify parseRssOrAtomFeed propagates source.language ("zh-Hans") instead of hardcoding "en"
    const zhSource = INDEPENDENT_DISCOVER_SOURCES.find((s) => s.language === "zh-Hans");
    assert.ok(zhSource, "Expected at least one zh-Hans independent Discover source");
    const sampleZhRss = `<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0"><channel>
  <title>${zhSource.name}</title>
  <link>https://${zhSource.domain}/</link>
  <item>
    <title>分布式系统设计实践与思考</title>
    <link>https://${zhSource.domain}/posts/distributed-systems-2026</link>
    <pubDate>Mon, 21 Dec 2026 08:00:00 GMT</pubDate>
    <description>探讨分布式一致性协议与工程权衡。</description>
  </item>
</channel></rss>`;
    const zhItems = parseRssOrAtomFeed(sampleZhRss, zhSource, "2026-12-22T12:40:00Z");
    assert.equal(zhItems.length, 1);
    assert.equal(zhItems[0].detected_language, "zh-Hans", "zh-Hans DiscoverSourceDef must emit detected_language: 'zh-Hans'");

    // And sources without an explicit language continue defaulting to "en"
    const defaultLangSource = CURATED_DISCOVER_SOURCES.find((s) => s.slug === "aeon");
    assert.ok(defaultLangSource);
    const sampleEnRss = `<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0"><channel>
  <title>Aeon</title>
  <link>https://aeon.co/</link>
  <item>
    <title>How Deep Reading Shapes Attention</title>
    <link>https://aeon.co/essays/deep-reading-shapes-attention</link>
    <pubDate>Mon, 21 Dec 2026 08:00:00 GMT</pubDate>
    <description>An essay on contemplative reading.</description>
  </item>
</channel></rss>`;
    const enItems = parseRssOrAtomFeed(sampleEnRss, defaultLangSource, "2026-12-22T12:40:00Z");
    assert.equal(enItems.length, 1);
    assert.equal(enItems[0].detected_language, "en");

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
