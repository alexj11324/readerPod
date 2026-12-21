import assert from "node:assert/strict";
import { it } from "node:test";
import {
  discoverHtmlIndexArticlesWithPagination,
  handleAuthorArticlesPage,
} from "../authors.ts";
import {
  healAuthorRegistryRecord,
  lookupAuthorRegistry,
  mergePaginationLedgers,
  normalizeArchivePageUrl,
  saveAuthorRegistryRecord,
} from "../author-registry.ts";

const archive = "https://writer.substack.com/api/v1/archive?sort=new&limit=20";
const checkpoint = normalizeArchivePageUrl(archive + "&cursor=abc%2B%2F%3D");
const custom = checkpoint.replace("writer.substack.com", "journal.example");

it("retires legacy Substack tokens without claiming a fetch or losing unrelated pending work", () => {
  const similar = custom.replace("/archive", "/archive-old");
  const page = "https://journal.example/archive?page=5";
  const pending = [checkpoint, similar, page, custom, archive, page];
  for (const rows of [pending, pending.toReversed()]) {
    for (let split = 0; split <= rows.length; split++) {
      const result = mergePaginationLedgers({
        existingNext: rows.slice(0, split), incomingNext: rows.slice(split),
      });
      const expected = rows === pending ? [similar, page] : [page, similar];
      assert.deepEqual(result.nextArchiveUrls, expected, "ledger split " + split);
      assert.deepEqual(result.fetchedPageUrls, []);
      const replay = mergePaginationLedgers({ existingNext: result.nextArchiveUrls,
        incomingNext: rows, incomingFetched: [page] });
      assert.deepEqual(replay, { nextArchiveUrls: [similar], fetchedPageUrls: [page] });
    }
  }
});

it("migrates an old custom publication without erasing other sources or claiming historical closure", () => {
  const other = "https://separate.example/archive?page=2";
  const deep = "deepwalk://adapter/journal.example?cursor=abc";
  const { record, didHeal } = healAuthorRegistryRecord({
    domain: "journal.example", display_name: "Example Writer", articles: [], article_count: 0,
    next_archive_urls: [custom, "https://www.journal.example/archive", other, deep],
    enrichment_status: "completed", bibliography_exhausted: true,
    exhaustion_evidence: "structured_source_closure",
  });
  assert.equal(didHeal, true);
  assert.equal(record.substack_rss_only, true);
  assert.equal(record.bibliography_exhausted, false);
  assert.equal(record.enrichment_status, "partial");
  assert.equal(record.exhaustion_evidence, undefined);
  assert.deepEqual(record.next_archive_urls, [other, deep]);
  assert.deepEqual(healAuthorRegistryRecord(record).record, record);
});

it("skips archive discovery for both hosted and custom Substack sites even with candidate links", async (t) => {
  const transport = t.mock.method(globalThis, "fetch", async () => new Response(null, { status: 404 }));
  for (const domain of ["writer.substack.com", "journal.example"]) {
    const origin = "https://" + domain;
    const homepage = domain === "journal.example"
      ? { finalUrl: origin + "/", html: '<script src="https://substackcdn.com/main.js"></script>' }
      : null;
    const result = await discoverHtmlIndexArticlesWithPagination(
      origin, homepage, [origin + "/archive"], domain, "Example Writer"
    );
    assert.deepEqual(result, { articles: [], nextArchiveUrls: [], fetchedUrls: [] });
  }
  assert.equal(transport.mock.callCount(), 0);
});

it("leaves provider JSON checkpoints to queued revalidation and emits a retry cursor on bottom scroll", async () => {
  const { sent, env, store } = createRegistry();
  const authorId = "aaaa1111-bbbb-cccc-dddd-123456789012";
  const pending = [checkpoint, "https://writer.example/ghost/api/content/posts?page=7"];
  const now = new Date().toISOString();
  await saveAuthorRegistryRecord(env, {
    schema_version: 2, author_id: authorId, domain: "writer.example",
    display_name: "Example Writer", normalized_name: "example writer",
    is_personal_site: false, same_as: [], articles: [], article_count: 0,
    next_archive_urls: pending, fetched_page_urls: [], enrichment_status: "partial",
    bibliography_exhausted: false, cached_at: now, updated_at: now,
  });
  // Replay a pre-migration registry image, bypassing current write-time normalization.
  const key = "authors/by-id/" + authorId + ".json";
  store.set(key, JSON.stringify({ ...JSON.parse(store.get(key)), next_archive_urls: pending }));
  const request = new Request("https://api.readerpod.app/v1/authors/" + authorId + "/articles?cursor=0");
  const response = await handleAuthorArticlesPage(request, authorId, undefined, env, {
    pageFetcher: async () => assert.fail("provider JSON must not enter the HTML fetcher"),
  });
  const body = await response.json();
  assert.equal(response.status, 200);
  assert.equal(body.continuation_incomplete, true);
  assert.equal(body.next_cursor, "v2:0:0");
  assert.equal(sent.length, 1);
  assert.equal(sent[0].trigger, "incomplete_revalidate");
  assert.equal(sent[0].authorId, authorId);
  const { record } = await lookupAuthorRegistry(env, { authorId });
  assert.deepEqual(record.next_archive_urls, [pending[1]]);
  assert.deepEqual(record.fetched_page_urls, []);
});

function createRegistry() {
  const store = new Map();
  const sent = [];
  const env = {
    CONTENT_BUCKET: {
      async put(key, value) { store.set(key, value); },
      async get(key) {
        const value = store.get(key);
        return value ? { async json() { return JSON.parse(value); }, async text() { return value; } } : null;
      },
    },
    IMPORT_QUEUE: { async send(body) { sent.push(body); } },
  };
  return { sent, env, store };
}
