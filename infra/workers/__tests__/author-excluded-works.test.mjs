import assert from "node:assert/strict";
import test from "node:test";
import {
  computeAuthorArticleFacets, deduplicateAndMergeArticles, healAuthorRegistryRecord,
  normalizeAuthorContentKind, parseAuthorContentKindFilter,
} from "../author-registry.ts";
import { countEditorialBibliographyWorks, createArticleAppender } from "../authors.ts";

const entry = (url, content_kind = "article") => ({
  title: "Notes from the north shore of an alpine lake", url, content_kind, published_at: "2026-02-02",
});
const essay = entry("https://journal.example/stable/3659276");

for (const row of [
  entry("https://archive.example/stable/12345678", "excluded_non_article"),
  entry("https://archive.example/stable/12345678", " EXCLUDED_NON_ARTICLE "),
  entry("https://writer.substack.com/s/science"),
  entry("https://writer.substack.com/s/features/archive?ref=home", "newsletter"),
]) {
  test("a non-work cannot displace a real essay " + row.content_kind + " " + row.url, async () => {
    for (const supplied of [[row, essay], [essay, row], [row, row, essay, row]]) {
      const appender = createArticleAppender(1);
      supplied.forEach(appender.append);
      const { record, droppedCount } = healAuthorRegistryRecord({ articles: supplied });
      const { merged } = await deduplicateAndMergeArticles([], supplied, 1);
      for (const works of [appender.articles, record.articles, merged]) {
        assert.deepEqual(works.map(work => work.url), [essay.url]);
      }
      assert.equal(record.article_count, 1);
      assert.equal(droppedCount, supplied.length - 1);
      assert.equal(countEditorialBibliographyWorks(supplied), 1);
      assert.deepEqual(computeAuthorArticleFacets(supplied), {
        contentKinds: ["article"], sourceDomains: ["journal.example"],
      });
    }
    assert.equal(normalizeAuthorContentKind(row.content_kind, { url: row.url }), "excluded_non_article");
    assert.equal(parseAuthorContentKindFilter("excluded_non_article"), null);
  });
}

test("a real essay can refer to a Substack section without becoming a section itself", async () => {
  for (const url of [
    essay.url + "?next=https://writer.substack.com/s/science",
    essay.url + "#https://writer.substack.com/s/science",
    "https://journal.example/2026/02/writer.substack.com/s/science",
    "https://writer.substack.com/p/science",
  ]) {
    const row = entry(url);
    assert.equal(normalizeAuthorContentKind("article", { url }), "article", url);
    assert.equal(countEditorialBibliographyWorks([row]), 1);
    assert.equal((await deduplicateAndMergeArticles([], [row])).addedCount, 1);
  }
});
