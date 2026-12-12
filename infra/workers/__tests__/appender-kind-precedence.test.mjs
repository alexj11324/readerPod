// Regression (Alex): weak podcast must never promote over authoritative text at the same
// URL in either insertion order; authoritative flag must follow the winning row.
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { countEditorialBibliographyWorks, createArticleAppender } from "../authors.ts";
import { computeAuthorArticleFacets, computeCompositeAuthorId, lookupAuthorRegistry, saveAuthorRegistryRecord } from "../author-registry.ts";

const text = {
  url: "https://pub.example/p/essay", title: "episode 15 recap", author_name: "Writer Name",
  content_kind: "article", source_domain: "pub.example", kind_authoritative: true, published_at: "2024-01-01T00:00:00.000Z",
  evidence_url: "https://pub.example/archive", evidence_source_url: "https://pub.example/archive",
};
const podcast = {
  url: "https://pub.example/p/essay", title: "episode 15 recap", author_name: "Writer Name",
  content_kind: "podcast", source_domain: "pub.example", published_at: "2024-01-02T00:00:00.000Z",
  evidence_url: "https://pub.example/feed", evidence_source_url: "https://pub.example/feed",
};


function createCasMemoryR2() {
  const store = new Map();
  let etagCounter = 1;
  return {
    store,
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      return {
        key,
        etag: entry.etag,
        httpEtag: entry.etag,
        async json() { return JSON.parse(String(entry.value)); },
        async text() { return String(entry.value); },
        async arrayBuffer() { return new TextEncoder().encode(String(entry.value)).buffer; },
      };
    },
    async put(key, value, options) {
      const existing = store.get(key);
      const onlyIf = options?.onlyIf;
      if (onlyIf?.etagMatches && (!existing || existing.etag !== onlyIf.etagMatches)) return null;
      if (onlyIf instanceof Headers && onlyIf.get("if-none-match") === "*" && existing) return null;
      const etag = `etag${etagCounter++}`;
      store.set(key, { value, options, etag });
      return { etag };
    },
    async delete(keys) {
      for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key);
    },
    async list() {
      return { objects: [...store.keys()].map((key) => ({ key })), truncated: false, cursor: "" };
    },
  };
}

async function appendSaveReadFacetCount(first, second) {
  const appender = createArticleAppender();
  appender.append({ ...first });
  appender.append({ ...second });
  assert.equal(appender.articles.length, 1);
  const bucket = createCasMemoryR2();
  const authorId = await computeCompositeAuthorId("pub.example", "Writer Name", false, null);
  const nowIso = new Date().toISOString();
  await saveAuthorRegistryRecord({ CONTENT_BUCKET: bucket }, {
    schema_version: 2,
    author_id: authorId,
    domain: "pub.example",
    display_name: "Writer Name",
    normalized_name: "writer name",
    is_personal_site: false,
    avatar_source_url: null,
    avatar_r2_key: null,
    avatar_source: "none",
    avatar_license: null,
    avatar_attribution: null,
    feed_url: null,
    profile_url: null,
    rsshub_route: null,
    source_feeds: [],
    bio: null,
    same_as: [],
    articles: appender.articles,
    article_count: appender.articles.length,
    fetched_page_urls: [],
    next_archive_urls: [],
    source: "test",
    discovered_at: nowIso,
    enriched_at: nowIso,
    last_validated_at: nowIso,
    enrichment_status: "completed",
  });
  const lookup = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, {
    authorId,
    domain: "pub.example",
    authorName: "Writer Name",
  });
  assert.equal(lookup.hit, true, "saved record readable");
  const rows = lookup.record.articles.filter((row) => row.url === text.url);
  assert.equal(rows.length, 1, "one collapsed row after save/read");
  const facets = computeAuthorArticleFacets(rows);
  const editorial = countEditorialBibliographyWorks(rows);
  return { row: rows[0], facets, editorial };
}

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


  it("authoritative article titled episode 15 recap survives append → save/read → facet/count in both orders", async () => {
    for (const pair of [[text, podcast], [podcast, text]]) {
      const result = await appendSaveReadFacetCount(pair[0], pair[1]);
      assert.equal(result.row.content_kind, "article", `authoritative article survives order ${pair[0] === text ? "text-first" : "podcast-first"}`);
      assert.equal(result.row.kind_authoritative, true, "authority flag survives save/read");
      assert.ok(result.facets.contentKinds.includes("article"), "facet exposes authoritative text kind");
      assert.equal(result.editorial, 1, "authoritative text counts editorially");
    }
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
