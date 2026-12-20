import assert from "node:assert/strict";
import test from "node:test";
import {
  discoverAuthorViaLayer1, fetchAndParseFeedWithPagination, mergeLayer1AuthorDiscoveryResults, parseFeedDocument,
} from "../author-rsshub.ts";

const authorName = "Taylor Reed";
const profileUrl = "https://journal.example/author/taylor-reed";
const feedUrl = profileUrl + "/feed";
const nextUrl = feedUrl + "?page=2";
const work = (id, names = [authorName]) => ({
  title: "Field notes on changing mountain lakes volume " + id,
  url: "https://journal.example/stable/" + (100000 + id), byline_authors: names,
});
const feed = (items, next = null) => JSON.stringify({
  version: "https://jsonfeed.org/version/1.1", title: "Journal", next_url: next,
  items: items.map(({ title, url, byline_authors }, i) => ({
    id: "item-" + i, title, url, authors: byline_authors.map(name => ({ name })), content_text: title,
  })),
});

function serve(t, articles, split) {
  const requests = [];
  t.mock.method(globalThis, "fetch", async raw => {
    const url = String(raw);
    requests.push(url);
    const json = url === feedUrl ? feed(articles.slice(0, split), split < articles.length ? nextUrl : null)
      : url === nextUrl ? feed(articles.slice(split)) : null;
    if (!json) return new Response(null, { status: 404 });
    return new Response(json, { headers: { "content-type": "application/feed+json" } });
  });
  return requests;
}

for (const [count, split, limit] of [[31, 31], [83, 30], [100, 17, 91], [123, 53, 53], [56, 12, 13]]) {
  test("author archive respects the requested limit across pages " + [count, split, limit].join("/"), async t => {
    const works = Array.from({ length: count }, (_, i) => work(i));
    const requests = serve(t, works, split);
    const result = await discoverAuthorViaLayer1({
      domain: "journal.example", authorName, isPersonalSite: false, profileUrl,
      profileHtml: '<link rel="alternate" type="application/feed+json" href="' + feedUrl + '">',
      maxArticles: limit,
    }, {});
    assert.deepEqual(result.articles.map(a => a.url), works.slice(0, limit).map(a => a.url));
    assert.deepEqual(requests, split < Math.min(limit ?? count, count) ? [feedUrl, nextUrl] : [feedUrl]);
  });
}

test("overlapping pages contribute credits without using a second slot", async t => {
  const joint = work(1, [authorName, "Sofia Li"]);
  const requests = serve(t, [work(1), joint, work(2)], 1);
  const parsed = await fetchAndParseFeedWithPagination(feedUrl, { maxArticles: 2, authorName });
  assert.deepEqual(requests, [feedUrl, nextUrl]);
  assert.deepEqual(parsed.articles.map(a => a.url), [work(1).url, work(2).url]);
  assert.deepEqual(parsed.articles[0].byline_authors, joint.byline_authors);
});

test("within a page duplicate credits leave room for later distinct works", () => {
  const joint = work(1, [authorName, "Sofia Li"]);
  for (const rows of [[work(1), joint, work(2)], [work(1), work(2), joint], [joint, work(1), work(2)]]) {
    const raw = feed([work(1, ["Guest Writer"]), ...rows]);
    const { articles } = parseFeedDocument(raw, feedUrl, "application/feed+json", 2, { authorName });
    assert.deepEqual(articles.map(a => a.url), [work(1).url, work(2).url]);
    assert.deepEqual(articles[0].byline_authors, joint.byline_authors);
  }
});

test("a second source adds credits without displacing the primary feed or evidence", () => {
  const second = "https://second.example/author/taylor-reed/feed";
  const primary = {
    layer: "native_rss", profileUrl, feedUrl, distinctAuthors: [authorName],
    articles: [{ ...work(1), evidence_url: feedUrl }],
  };
  const joint = { ...work(1, ["TAYLOR REED", "Sofia Li"]), url: work(1).url + "?utm_source=other", evidence_url: second };
  for (const cap of [1, 2, 30, 5000]) {
    for (const rows of [[joint, work(2)], [work(2), joint]]) {
      const supplemental = { ...primary, articles: rows, feedUrl: second };
      const merged = mergeLayer1AuthorDiscoveryResults(primary, supplemental, cap);
      assert.deepEqual(merged.articles[0].byline_authors, [authorName, "Sofia Li"]);
      assert.equal(merged.articles[0].evidence_url, feedUrl);
      assert.deepEqual(merged.articles.map(a => a.url), [work(1).url, work(2).url].slice(0, cap));
      assert.deepEqual(merged.sourceFeeds.map(f => f.feedUrl), [feedUrl, second]);
      assert.deepEqual(mergeLayer1AuthorDiscoveryResults(merged, supplemental, cap), merged);
      assert.deepEqual(primary.articles[0].byline_authors, [authorName]);
    }
  }
});

test("an explicit newer cursor survives an overlap and a loop stops at the last page", async t => {
  const third = feedUrl + "?page=3";
  const pages = new Map([
    [feedUrl, feed([work(1)], nextUrl)],
    [nextUrl, feed([work(1)], third)],
    [third, feed([work(2)], nextUrl)],
  ]);
  const requests = [];
  t.mock.method(globalThis, "fetch", async raw => {
    requests.push(String(raw));
    return new Response(pages.get(String(raw)), { headers: { "content-type": "application/feed+json" } });
  });
  const parsed = await fetchAndParseFeedWithPagination(feedUrl, { maxPages: 6, maxArticles: 8, authorName });
  assert.deepEqual(requests, [feedUrl, nextUrl, third]);
  assert.deepEqual(parsed.articles.map(a => a.url), [work(1).url, work(2).url]);
  assert.equal(parsed.nextPageUrl, null);
});

test("only author selection looks beyond the first occurrence of a feed URL", async () => {
  const { parseCanonicalFeed, parseCompleteCanonicalFeed } = await import("../feed-parser.ts");
  const common = work(17);
  const names = ["Guest Writer", authorName];
  const atom = "<feed xmlns='http://www.w3.org/2005/Atom'><title>Journal</title>" +
    names.map((name, i) => "<entry><title>" + common.title + "</title><id>" + i +
      "</id><link href='" + common.url + "'/><author><name>" + name + "</name></author></entry>").join("") + "</feed>";
  const rss = "<rss version='2.0' xmlns:dc='http://purl.org/dc/elements/1.1/'><channel><title>Journal</title>" +
    names.map(name => "<item><title>" + common.title + "</title><link>" + common.url +
      "</link><dc:creator>" + name + "</dc:creator></item>").join("") + "</channel></rss>";
  for (const raw of [feed(names.map(name => work(17, [name]))), rss, atom]) {
    const result = parseFeedDocument(raw, feedUrl, "", 1, { authorName });
    assert.deepEqual(result.articles.map(a => a.byline_authors), [[authorName]]);
    for (const canonical of [parseCanonicalFeed(raw, feedUrl), parseCompleteCanonicalFeed(raw, feedUrl)]) {
      assert.deepEqual(canonical.entries.map(a => a.primary_author), ["Guest Writer"]);
    }
  }
});

test("standalone previews keep their default size while an explicit budget can go further", async t => {
  const works = Array.from({ length: 71 }, (_, i) => work(i));
  serve(t, works, 24);
  for (const maxArticles of [undefined, 1, 30, 31, 70, 71, 102]) {
    const result = await fetchAndParseFeedWithPagination(feedUrl, { maxArticles, authorName });
    assert.deepEqual(result.articles.map(a => a.url), works.slice(0, maxArticles ?? 30).map(a => a.url));
  }
});
