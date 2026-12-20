import assert from "node:assert/strict";
import test from "node:test";

import { deduplicateAndMergeArticles, MAX_PERSISTED_AUTHOR_ARTICLES } from "../author-registry.ts";

const work = i => ({
  url: "https://journal.example/essays/chapter-" + i,
  title: "A long history of the city, chapter " + i,
  content_kind: "article",
  byline_authors: ["Taylor Reed"],
  published_at: null,
});

for (const limit of [1, 2, 17, 200, MAX_PERSISTED_AUTHOR_ARTICLES]) {
  test("a full bibliography still receives late coauthor credits at limit " + limit, async () => {
    const original = Array.from({ length: limit }, (_, i) => work(i));
    const retained = [...new Set([0, Math.floor(limit / 2), limit - 1])];
    const corrections = retained.map(i => ({
      ...work(i),
      url: work(i).url + "?utm_source=archive",
      byline_authors: ["TAYLOR REED", "Coauthor " + i],
      published_at: "2026-12-01T00:00:00.000Z",
      summary: "The complete chapter " + i,
    }));
    // A new work may be over the limit. It cannot hide fixes to earlier entries.
    const overflow = [work(limit), work(limit + 1)];
    const result = await deduplicateAndMergeArticles(original, [...overflow, ...corrections], limit);
    assert.equal(result.addedCount, 0);
    assert.deepEqual(result.merged.map(row => row.url), original.map(row => row.url));
    for (const [i, article] of result.merged.entries()) {
      if (!retained.includes(i)) {
        assert.deepEqual(article.byline_authors, ["Taylor Reed"]);
        continue;
      }
      assert.deepEqual(article.byline_authors, ["Taylor Reed", "Coauthor " + i]);
      assert.equal(article.summary, "The complete chapter " + i);
      assert.equal(article.published_at, corrections[0].published_at);
    }
    const replay = await deduplicateAndMergeArticles(result.merged, [...corrections, ...overflow], limit);
    assert.deepEqual(replay, result);
  });
}
