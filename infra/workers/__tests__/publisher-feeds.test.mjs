import assert from "node:assert/strict";
import { test } from "node:test";
import { CURATED_DISCOVER_SOURCES, allocateDiscoverSourceCandidateBudgets, parseRssOrAtomFeed } from "../discover.ts";
import { buildDiscoverSourceAccessRegistry } from "../discover-source-registry.ts";
import { PUBLISHER_FEEDS, acceptPublisherEntry } from "../publisher-feeds.ts";

const OWNER_HELD_PUBLISHER_SLUGS = new Set([
  "washington-post-business",
  "ft-technology",
  "wsj-technology",
  "wsj-world",
  "wsj-markets",
]);

test("publisher sections have unique feed URLs and share the normal daily ceiling", () => {
  const active = CURATED_DISCOVER_SOURCES.filter(s => s.isActive !== false);
  const allocations = allocateDiscoverSourceCandidateBudgets(active);
  assert.ok([...allocations.values()].reduce((a,b) => a+b,0) <= 700);
  assert.equal(PUBLISHER_FEEDS.length, 37);

  const venturebeat = PUBLISHER_FEEDS.find(s => s.slug === "venturebeat");
  assert.ok(venturebeat);
  assert.equal(venturebeat.isActive, false);
  const [vbAudit] = buildDiscoverSourceAccessRegistry([venturebeat]);
  assert.equal(vbAudit.status, "candidate_unverified");
  assert.equal(vbAudit.last_verified_at, null);

  for (const expectedNewSlug of [
    "the-economist",
    "the-information",
    "bloomberg-markets",
    "nature",
    "ars-technica",
    "the-verge",
    "stat-news",
    "smithsonian",
  ]) {
    const entry = PUBLISHER_FEEDS.find(s => s.slug === expectedNewSlug);
    assert.ok(entry, `Missing promoted major outlet ${expectedNewSlug}`);
    assert.equal(entry.isActive, true);
    assert.equal(entry.qualityWeight, 0.90);
  }

  const retained = PUBLISHER_FEEDS.filter(s => active.includes(s));
  assert.equal(retained.length, 36);
  for (const s of retained) {
    assert.equal(s.qualityWeight, 0.90, `${s.slug} should carry neutral qualityWeight 0.90`);
    assert.equal(active.filter(x => x.feedUrl === s.feedUrl).length, 1);
    assert.ok(allocations.get(s.slug) > 0);
    const [audit] = buildDiscoverSourceAccessRegistry([s]);
    const ownerHeld = OWNER_HELD_PUBLISHER_SLUGS.has(s.slug);
    assert.equal(audit.status, ownerHeld ? "active_legacy_unrevalidated" : "active_validated_free_public", s.slug);
    assert.equal(audit.last_verified_at, ownerHeld ? null : "2026-12-12", s.slug);
  }
});

test("acceptPublisherEntry accepts verified host aliases and safe subdomains while rejecting shared multi-tenant hosts", () => {
  const now = "2026-12-23T12:00:00Z";
  assert.equal(acceptPublisherEntry("https://www.bbc.co.uk/news/articles/c123", "bbc.com", now, now), true);
  assert.equal(acceptPublisherEntry("https://markets.businessinsider.com/news/stocks/example", "businessinsider.com", now, now), true);
  assert.equal(acceptPublisherEntry("https://alice.github.io/post/1", "github.io", now, now), false);
  assert.equal(acceptPublisherEntry("https://notfortune.com/article/1", "fortune.com", now, now), false);
});

test("foreign syndication, stale pinned entries and duplicates never crowd out current reports", () => {
  const now = "2026-12-12T16:00:00Z";
  const item = (url, date) => `<item><title>What changed at work this year</title><link>${url}</link>
    ${date ? "<pubDate>" + date + "</pubDate>" : ""}</item>`;
  const feed = items => '<rss version="2.0"><channel>' + items.join("") + '</channel></rss>';
  const url = "https://fortune.com/article/ai-work";
  const result = parseRssOrAtomFeed(feed([
    item("https://notfortune.com/article/1",now), item(url,"2013-07-08T00:00:00Z"),
    item(url, now), item(url+"?utm_source=test",now), item(url+"-missing"),
  ]), PUBLISHER_FEEDS.find(s=>s.slug==="fortune"), now);
  assert.deepEqual(result.map(x=>x.canonical_url), [url]);
  assert.equal(result[0].rights_state, "metadata_only");
  const nikkei = PUBLISHER_FEEDS.find(s=>s.slug==="nikkei-asia");
  assert.equal(parseRssOrAtomFeed(feed([item("https://asia.nikkei.com/business/example")]), nikkei, now)[0].published_at, null);
});

test("daily discovery never schedules paid-capable author or brand jobs for these feeds", async t => {
  const { refreshDiscoverCatalog } = await import("../discover.ts");
  const sent = [];
  t.mock.method(globalThis, "fetch", async () => new Response(
    `<rss><channel><item><title>The changing nature of knowledge work</title>
      <link>https://time.com/article/work</link><author>Alex Smith</author>
      <pubDate>${new Date().toUTCString()}</pubDate></item></channel></rss>`
  ));
  const snapshot = await refreshDiscoverCatalog({
    IMPORT_QUEUE: { async send(msg) { sent.push(msg.kind); } },
    FIRECRAWL_API_KEY: "unused", PUBLISHER_BRAND_FIRECRAWL_ENABLED: "true",
  }, undefined, [PUBLISHER_FEEDS.find(s => s.slug === "time-magazine")], { enrichCovers: false });
  assert.equal(snapshot.item_count, 1);
  assert.equal(sent.includes("author_enrich"), false);
  assert.equal(sent.includes("publisher_brand_enrich"), false);
});
