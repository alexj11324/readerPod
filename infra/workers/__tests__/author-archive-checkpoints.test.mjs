import assert from "node:assert/strict";
import { it } from "node:test";
import {
  discoverHtmlIndexArticlesWithPagination,
  handleAuthorArticlesPage,
  enrichAuthorAndPersist,
  substackCursorForOrigin,
} from "../authors.ts";
import {
  lookupAuthorRegistry,
  mergePaginationLedgers,
  normalizeArchivePageUrl,
  saveAuthorRegistryRecord,
} from "../author-registry.ts";

const archive = "https://writer.substack.com/api/v1/archive?sort=new&limit=20";
const checkpoint = normalizeArchivePageUrl(archive + "&cursor=abc%2B%2F%3D");
const other = checkpoint.replace("writer.", "another.").replace("abc", "xyz");

it("scopes checkpoints to the verified origin and exact archive path", () => {
  const ledger = [other, checkpoint.replace("/archive", "/archive-old"), checkpoint];
  assert.equal(substackCursorForOrigin("https://writer.substack.com", ledger), "abc+/=");
  assert.equal(substackCursorForOrigin("https://another.substack.com", ledger), "xyz+/=");
  assert.equal(substackCursorForOrigin("https://unrelated.substack.com", ledger), null);
  assert.equal(substackCursorForOrigin("https://writer.substack.com:8443", ledger), null);
  assert.equal(substackCursorForOrigin("http://writer.substack.com", ledger), null);
});

it("keeps an empty Substack page with a live cursor retryable, retiring it only on terminal success", async (t) => {
  const cursors = [];
  t.mock.method(globalThis, "fetch", async (input) => {
    const url = new URL(input);
    if (url.pathname !== "/api/v1/archive") return new Response(null, { status: 404 });
    cursors.push(url.searchParams.get("cursor"));
    return Response.json({ posts: [], nextCursor: cursors.length === 1 ? "unconfirmed" : null });
  });
  async function resume(ledger) {
    const result = await discoverHtmlIndexArticlesWithPagination("https://writer.substack.com",
      null, [], "writer.substack.com", null, { substackCheckpoints: ledger });
    return mergePaginationLedgers({
      existingNext: ledger, incomingNext: result.nextArchiveUrls, incomingFetched: result.fetchedUrls,
    });
  }
  const partial = await resume([other, checkpoint]);
  assert.deepEqual(partial.nextArchiveUrls, [other, checkpoint]);
  assert.ok(!partial.fetchedPageUrls.includes(checkpoint));
  const terminal = await resume(partial.nextArchiveUrls);
  assert.deepEqual(terminal.nextArchiveUrls, [other]);
  assert.ok(terminal.fetchedPageUrls.includes(checkpoint));
  assert.deepEqual(cursors, ["abc+/=", "abc+/="]);
});

it("leaves provider JSON checkpoints to queued revalidation and emits a retry cursor on bottom scroll", async () => {
  const { sent, env } = createRegistry();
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
  assert.deepEqual(record.next_archive_urls, pending);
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
  return { sent, env };
}

it("persists a corroborated secondary publication cursor and resumes without replaying its first page", async (t) => {
  const { env } = createRegistry();
  const cursors = [];
  t.mock.method(globalThis, "fetch", async (input) => {
    const url = new URL(input);
    if (url.pathname.endsWith("app.bsky.actor.getProfile")) {
      return Response.json({ handle: "examplewriter.bsky.social", displayName: "Example Writer" });
    }
    if (url.pathname.endsWith("app.bsky.feed.getAuthorFeed")) {
      return Response.json({ feed: [{ post: { record: { text: "https://writer.substack.com/p/essay" } } }] });
    }
    if (url.hostname === "writer.substack.com") {
      if (url.pathname === "/feed") return new Response("<rss><channel><title>Example Writer</title></channel></rss>");
      if (url.pathname === "/api/v1/archive") {
        cursors.push(url.searchParams.get("cursor"));
        return Response.json({ posts: [], nextCursor: cursors.length < 3 ? "abc+/=" : null });
      }
    }
    return new Response(null, { status: 404 });
  });
  const job = { domain: "examplewriter.org", authorName: "Example Writer" };
  const first = await enrichAuthorAndPersist(job, env);
  const read = async () => (await lookupAuthorRegistry(env, { authorId: first.author_id })).record;
  assert.ok((await read()).next_archive_urls.includes(checkpoint));
  await enrichAuthorAndPersist({ ...job, existingAuthorId: first.author_id }, env);
  assert.deepEqual(cursors, [null, "abc+/=", "abc+/="]);
  assert.ok(!(await read()).next_archive_urls.includes(checkpoint));
  assert.ok((await read()).fetched_page_urls.includes(checkpoint));
});
