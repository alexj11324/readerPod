import assert from "node:assert/strict";
import test from "node:test";
import { walkXArticles } from "../author-x-articles.ts";

const date = "2024-08-07T00:00:00.000Z";
const entry = (id, author = "42", post = id) => ({
  id: String(90000000000 + post), author: { id: author, screen_name: "writer" },
  url: "https://x.com/writer/status/" + (90000000000 + post),
  created_at: date,
  article: { id: String(80000000000 + id), title: "Notes from the north", created_at: "1970-01-01T00:00:00.000Z" },
});

function walk(body, options = {}) {
  return walkXArticles({
    numericUserId: "42", authorDisplayName: "Taylor Reed", maxPages: 1,
    fetchImpl: async () => Response.json(body), ...options,
  });
}

test("a short or unavailable X total never hides verified works or closes a partial archive", async () => {
  for (const total of [null, undefined, 0, 1, 2, 3, 7]) {
    for (const prior of [[], [entry(2).article.id], [entry(3).article.id, entry(1).article.id]]) {
      const priorCountedIds = new Set(prior);
      const rows = [entry(8, "99"), { ...entry(4), article: null }, entry(1), entry(1, "42", 7), entry(2)];
      const result = await walk({ articles: rows }, { priorCountedIds, officialArticleTotal: total });
      assert.deepEqual(result.works.map(w => w.x_article_id), [entry(1).article.id, entry(2).article.id]);
      const expected = new Set([...prior, ...result.works.map(w => w.x_article_id)]).size;
      assert.equal(result.exhausted, total === expected, JSON.stringify({ total, prior }));
      assert.equal(result.failure === null, result.exhausted);
      assert.deepEqual([...priorCountedIds], prior);
      for (const work of result.works) {
        assert.equal(work.url, "https://x.com/writer/article/" + work.x_source_post_id);
        assert.equal(work.published_at, date);
      }
    }
  }
});

test("an empty X page at the budget boundary hands off the next cursor", async () => {
  for (const startCursor of [null, "first", "old+=="]) {
    for (const bottom of ["next", "new+==", "next/页"]) {
      const first = await walk({ articles: [], cursor: { bottom } }, { startCursor, officialArticleTotal: 1 });
      assert.equal(first.exhausted, false);
      assert.equal(first.lastCursor, bottom);
      let received;
      const second = await walkXArticles({
        numericUserId: "42", authorDisplayName: "Taylor Reed", maxPages: 1,
        startCursor: first.lastCursor, officialArticleTotal: 1,
        fetchImpl: async url => {
          received = new URL(url).searchParams.get("cursor");
          return Response.json({ results: [entry(1)] });
        },
      });
      assert.equal(received, bottom);
      assert.equal(second.exhausted, true);
      assert.equal(second.lastCursor, null);
    }
  }
});

test("only a valid empty X result can confirm the official zero", async () => {
  for (const body of [{}, { articles: null }, { results: "missing" }, null, { articles: [] }, { results: [] }]) {
    const result = await walk(body, { officialArticleTotal: 0 });
    assert.equal(result.exhausted, Array.isArray(body?.articles) || Array.isArray(body?.results));
    assert.deepEqual(result.works, []);
  }
});

test("unchanged X continuations do not spend the rest of the page budget", async () => {
  for (const articles of [[], [entry(1)]]) {
    let n = 0;
    const result = await walkXArticles({
      numericUserId: "42", authorDisplayName: "Taylor Reed", maxPages: 3,
      startCursor: "repeated", officialArticleTotal: 2,
      fetchImpl: async () => {
        n++;
        return Response.json({ articles, cursor: { bottom: "repeated" } });
      },
    });
    assert.equal(n, 1);
    assert.equal(result.exhausted, false);
    assert.equal(result.works.length, articles.length);
    assert.equal(result.lastCursor, "repeated");
  }
});

test("one broken X timestamp cannot discard the remaining works", async () => {
  for (const [value, expected] of [[0, null], [-1, null], [1e14, null], [Date.parse(date) / 1000, date]]) {
    const first = { ...entry(1), created_at: "not available", created_timestamp: value };
    const result = await walk({ articles: [null, first, entry(2)] }, { officialArticleTotal: 2 });
    assert.deepEqual(result.works.map(w => w.published_at), [expected, date]);
  }
});
