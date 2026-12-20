import assert from "node:assert/strict";
import test from "node:test";
import { healAuthorRegistryRecord } from "../author-registry.ts";

const sample = {
  title: "Mapping the changing shores of a mountain lake",
  url: "https://journal.example/stable/3659276",
  content_kind: "article",
  byline_authors: ["Taylor Reed"],
  author_attribution_precision_version: 1,
};
const x = {
  ...sample, content_kind: "x_article", x_article_verified: true,
  x_article_id: "220000000001", url: "https://x.com/taylor/article/220000000002",
};
const unrelated = { ...sample, url: "https://journal.example/stable/3659277" };

for (const [type, first, address] of [
  ["tracking", sample, sample.url + "?utm_source=link"],
  ["navigation", sample, "http://www.journal.example/stable/3659276?seq=2"],
  ["X article", x, "https://x.com/taylor/article/220000000003"],
  ["X post", x, "https://x.com/taylor/status/220000000002"],
]) {
  test("cached credits survive duplicate " + type + " rows in either order", () => {
    const later = {
      ...first, url: address, summary: "A field report from the north shore",
      byline_authors: ["Taylor Reed", "Ari Patel"],
      author_attribution_precision_version: 5,
      evidence_source_url: "https://journal.example/by/taylor-reed",
    };
    for (const [a, b] of [[first, later], [later, first]]) {
      const input = {
        domain: "journal.example", display_name: "Taylor Reed", same_as: ["https://x.com/taylor"],
        articles: [a, unrelated, b], article_count: 3,
      };
      const { record, droppedCount } = healAuthorRegistryRecord(input);
      assert.equal(droppedCount, 1);
      assert.equal(record.article_count, 2);
      assert.equal(record.articles[1].url, unrelated.url);
      const merged = record.articles[0];
      assert.deepEqual(merged.byline_authors, later.byline_authors);
      assert.equal(merged.summary, later.summary);
      assert.equal(merged.evidence_source_url, later.evidence_source_url);
      assert.equal(merged.author_attribution_precision_version, 5);
      assert.deepEqual(record.articles[1].byline_authors, ["Taylor Reed"]);
      const replay = healAuthorRegistryRecord(JSON.parse(JSON.stringify(record)));
      assert.equal(replay.didHeal, false);
      assert.deepEqual(replay.record, JSON.parse(JSON.stringify(record)));
    }
  });
}

test("cached duplicates cannot contribute credits from an unrelated X account", () => {
  for (const id of ["taylor2", "other", "tay"]) {
    const other = { ...x, url: x.url.replace("/taylor/", "/" + id + "/"), byline_authors: ["Guest Writer"] };
    for (const articles of [[x, other], [other, x]]) {
      const { record } = healAuthorRegistryRecord({ profile_url: "https://x.com/taylor", articles });
      assert.equal(record.article_count, 1);
      assert.deepEqual(record.articles[0].byline_authors, x.byline_authors);
    }
  }
});

test("a later canonical copy can introduce an X identity for subsequent copies", () => {
  const legacy = { ...x, x_article_id: undefined };
  const alternate = { ...x, url: "https://x.com/taylor/article/220000000004", byline_authors: ["Ari Patel"] };
  const { record } = healAuthorRegistryRecord({
    profile_url: "https://x.com/taylor", articles: [legacy, x, alternate],
  });
  assert.equal(record.article_count, 1);
  assert.equal(record.articles[0].x_article_id, x.x_article_id);
  assert.deepEqual(record.articles[0].byline_authors, ["Taylor Reed", "Ari Patel"]);
});
