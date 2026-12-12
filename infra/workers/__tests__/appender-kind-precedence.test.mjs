// Regression (Alex): weak podcast must never promote over authoritative text at the same
// URL in either insertion order; authoritative flag must follow the winning row.
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { createArticleAppender } from "../authors.ts";

const text = {
  url: "https://pub.example/p/essay", title: "Essay", author_name: "Writer Name",
  content_kind: "article", source_domain: "pub.example", kind_authoritative: true, published_at: "2024-01-01T00:00:00.000Z",
  evidence_url: "https://pub.example/archive", evidence_source_url: "https://pub.example/archive",
};
const podcast = {
  url: "https://pub.example/p/essay", title: "Essay", author_name: "Writer Name",
  content_kind: "podcast", source_domain: "pub.example", published_at: "2024-01-02T00:00:00.000Z",
  evidence_url: "https://pub.example/feed", evidence_source_url: "https://pub.example/feed",
};

describe("createArticleAppender kind precedence on collapse", () => {
  it("text-first order: podcast cannot demote authoritative text", () => {
    const appender = createArticleAppender();
    appender.append({ ...text });
    appender.append({ ...podcast });
    const rows = appender.articles;
    assert.equal(rows.length, 1);
    assert.equal(rows[0].content_kind, "article", "authoritative text survives");
    assert.equal(rows[0].kind_authoritative, true, "authority flag intact");
  });

  it("podcast-first order: authoritative text upgrades kind and flag together", () => {
    const appender = createArticleAppender();
    appender.append({ ...podcast });
    appender.append({ ...text });
    const rows = appender.articles;
    assert.equal(rows.length, 1);
    assert.equal(rows[0].content_kind, "article", "text upgrades over weak podcast");
    assert.equal(rows[0].kind_authoritative, true, "flag travels with winning row");
  });

  it("structured podcast positive control: authoritative podcast survives text-less weak article", () => {
    const strongPodcast = { ...podcast, kind_authoritative: true, content_kind: "podcast" };
    const weakArticle = { ...text, kind_authoritative: undefined, content_kind: "article" };
    const appender = createArticleAppender();
    appender.append({ ...strongPodcast });
    appender.append({ ...weakArticle });
    const rows = appender.articles;
    assert.equal(rows[0].content_kind, "podcast", "podcast outranks generic article");
    assert.equal(rows[0].kind_authoritative, true);
  });
});

// Chain proof per Alex: append → registry save-merge → persisted shape. The final stored
// row must carry the authoritative article kind+flag regardless of insertion order.
import { deduplicateAndMergeArticles } from "../author-registry.ts";

describe("append → save-merge chain: authoritative article survives end to end", () => {
  for (const order of ["text-first", "podcast-first"]) {
    it(`${order}: final merged row is authoritative article`, async () => {
      const appender = createArticleAppender();
      const pair = order === "text-first" ? [text, podcast] : [podcast, text];
      appender.append({ ...pair[0] });
      appender.append({ ...pair[1] });
      assert.equal(appender.articles.length, 1, "rows collapse at same URL");
      // Persist through the registry merge path (what saveAuthorRegistryRecord uses).
      const persisted = await deduplicateAndMergeArticles([], appender.articles);
      assert.equal(persisted.merged.length, 1);
      assert.equal(persisted.merged[0].content_kind, "article", `${order}: authoritative article kind wins end to end`);
      assert.equal(persisted.merged[0].kind_authoritative, true, `${order}: authority flag persisted`);
    });
  }
});
