// Regression (Alex): weak podcast must never promote over authoritative text at the same
// URL in either insertion order; authoritative flag must follow the winning row.
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { createArticleAppender } from "../authors.ts";

const text = {
  url: "https://pub.example/p/essay", title: "Essay", author_name: "Writer Name",
  content_kind: "newsletter", source_domain: "pub.example", kind_authoritative: true, published_at: "2024-01-01T00:00:00.000Z",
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
    assert.equal(rows[0].content_kind, "newsletter", "authoritative text survives");
    assert.equal(rows[0].kind_authoritative, true, "authority flag intact");
  });

  it("podcast-first order: authoritative text upgrades kind and flag together", () => {
    const appender = createArticleAppender();
    appender.append({ ...podcast });
    appender.append({ ...text });
    const rows = appender.articles;
    assert.equal(rows.length, 1);
    assert.equal(rows[0].content_kind, "newsletter", "text upgrades over weak podcast");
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
