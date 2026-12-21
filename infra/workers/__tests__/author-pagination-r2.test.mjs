import assert from "node:assert/strict";
import { describe, it } from "node:test";

import {
  DEFAULT_AUTHOR_PAGE_SIZE,
  MAX_PERSISTED_AUTHOR_ARTICLES,
  authorRegistryByCompositeKey,
  authorRegistryByIdKey,
  canonicalizeArticleUrlForDedup,
  computeDeterministicAuthorId,
  deduplicateAndMergeArticles,
  fetchFreePodcastEpisodesForAuthor,
  healAuthorRegistryRecord,
  lookupAuthorRegistry,
  mergePaginationLedgers,
  normalizeArchivePageUrl,
  normalizeAuthorContentKind,
  saveAuthorRegistryRecord,
} from "../author-registry.ts";
import {
  extractPaginationLinksFromHtml,
  fetchIncrementalArchivePage,
  handleAuthorArticlesPage,
  handleAuthorById,
  handleAuthorResolve,
} from "../authors.ts";

const FULL_WIRE_CONTRACT_KEYS = [
  "author_id",
  "domain",
  "display_name",
  "is_personal_site",
  "avatar_url",
  "avatar_source",
  "avatar_license",
  "avatar_attribution",
  "feed_url",
  "bio",
  "same_as",
  "articles",
  "article_count",
  "has_more",
  "next_cursor",
  "content_kinds",
  "source_domains",
  "source",
  "enrichment_layer",
  "enrichment_status",
  "stale_while_revalidate",
  "cached_at",
  "identity_conflict",
];

function createMemoryR2() {
  const store = new Map();
  return {
    store,
    async list({ prefix = "" } = {}) {
      return { objects: [...store.keys()].filter(key => key.startsWith(prefix)).map(key => ({ key })), truncated: false };
    },
    async get(key) {
      const entry = store.get(key);
      if (!entry) return null;
      const isBinary = entry.value instanceof Uint8Array || entry.value instanceof ArrayBuffer;
      const bytes = isBinary
        ? entry.value instanceof Uint8Array
          ? entry.value
          : new Uint8Array(entry.value)
        : new TextEncoder().encode(String(entry.value));
      return {
        key,
        size: bytes.byteLength,
        body: null,
        httpMetadata: entry.options?.httpMetadata,
        customMetadata: entry.options?.customMetadata,
        async json() {
          return JSON.parse(
            typeof entry.value === "string" ? entry.value : new TextDecoder().decode(bytes)
          );
        },
        async text() {
          return typeof entry.value === "string"
            ? entry.value
            : new TextDecoder().decode(bytes);
        },
        async arrayBuffer() {
          return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
        },
      };
    },
    async put(key, value, options) {
      store.set(key, { value, options });
    },
    async delete(keys) {
      const list = Array.isArray(keys) ? keys : [keys];
      for (const k of list) store.delete(k);
    },
  };
}

function createWaitUntilCtx() {
  const pending = [];
  return {
    pending,
    waitUntil(p) {
      pending.push(Promise.resolve(p));
    },
    async flush() {
      await Promise.all(pending);
    },
  };
}

function createAcceptingJevBinding() {
  return {
    async run(model, inputs) {
      const answers = {};
      for (const questionKey of Object.keys(inputs.questions || {})) {
        answers[questionKey] = { type: "noul", noul: 0.95 };
      }
      return { model: "jev-1.14.0", answers, usage: { input_tokens: 1, output_tokens: 0 } };
    },
  };
}

function makeSampleArticle(idx, overrides = {}) {
  const day = String(28 - (idx % 27)).padStart(2, "0");
  return {
    title: `Essay Number ${idx}`,
    url: `https://outlet-a.example/2026/11/${day}/essay-${idx}`,
    published_at: `2026-11-${day}T12:00:00Z`,
    summary: `Summary for essay ${idx}.`,
    cover_image_url: `https://cdn.outlet-a.example/cover-${idx}.jpg`,
    reading_time_minutes: 6 + (idx % 5),
    source_name: "Outlet A",
    content_kind: "article",
    audio_url: null,
    ...overrides,
  };
}

describe("Author Registry V2 — Pagination, Deduplication Ledger & Free iTunes Podcasts", () => {
  it("returns 20-item first page with pagination metadata & facets while persisting up to 200 works in R2", async () => {
    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "outlet-a.example",
      authorName: "Elena Vance",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();

    const mixedWorks = [
      ...Array.from({ length: 30 }, (_, i) => makeSampleArticle(i + 1)),
      ...Array.from({ length: 10 }, (_, i) =>
        makeSampleArticle(i + 31, {
          title: `Cross-Platform Column ${i + 1}`,
          url: `https://outlet-b.example/columns/piece-${i + 1}`,
          source_domain: "outlet-a.example", // Intentionally wrong: must be overridden by URL's own domain!
          source_name: "Outlet B",
        })
      ),
      ...Array.from({ length: 5 }, (_, i) =>
        makeSampleArticle(i + 41, {
          title: `Deep Dive Interview #${i + 1} with Elena Vance`,
          url: `https://podcasts.apple.com/us/podcast/deep-dive/id123?i=${1000 + i}`,
          source_name: "Deep Dive Show",
          content_kind: "podcast",
          audio_url: `https://audio.example/ep-${i + 1}.mp3`,
          reading_time_minutes: 45,
        })
      ),
    ];

    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: 2,
        author_id: authorId,
        domain: "outlet-a.example",
        display_name: "Elena Vance",
        normalized_name: "elena vance",
        is_personal_site: false,
        avatar_source_url: "https://cdn.outlet-a.example/elena.jpg",
        avatar_r2_key: null,
        avatar_source: "json_ld_author_image",
        avatar_license: "first_party",
        avatar_attribution: null,
        feed_url: null,
        profile_url: "https://outlet-a.example/profile/elena-vance",
        rsshub_route: null,
        bio: "Investigative journalist and podcaster.",
        same_as: ["https://elenavance.example"],
        articles: mixedWorks,
        article_count: mixedWorks.length,
        fetched_page_urls: ["https://outlet-a.example/profile/elena-vance"],
        next_archive_urls: [],
        source: "json_ld_author_image",
        enrichment_layer: "native_signals",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    const originalFetch = globalThis.fetch;
    let fetchCalls = 0;
    try {
      globalThis.fetch = async () => {
        fetchCalls += 1;
        throw new Error("Cached R2 reads and cache-hit pagination MUST make 0 external fetches");
      };

      // 1. First page via /v1/authors/resolve
      const resolveResp = await handleAuthorResolve(
        new Request(
          "https://api.readerpod.app/v1/authors/resolve?domain=outlet-a.example&author=Elena%20Vance"
        ),
        undefined,
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(resolveResp.status, 200);
      assert.equal(resolveResp.headers.get("X-ReaderPod-Author-Cache"), "HIT");
      const firstPage = await resolveResp.json();

      for (const key of FULL_WIRE_CONTRACT_KEYS) {
        assert.ok(
          Object.prototype.hasOwnProperty.call(firstPage, key),
          `Missing wire contract key '${key}'`
        );
      }
      assert.equal(firstPage.articles.length, DEFAULT_AUTHOR_PAGE_SIZE);
      assert.equal(firstPage.article_count, 45);
      assert.equal(firstPage.has_more, true);
      assert.equal(firstPage.next_cursor, "20");
      assert.deepEqual(firstPage.content_kinds, ["article", "podcast"]);
      assert.deepEqual(firstPage.source_domains, [
        "outlet-a.example",
        "outlet-b.example",
        "podcasts.apple.com",
      ]);
      assert.equal(firstPage.articles[0].source_domain, "outlet-a.example");
      assert.equal(firstPage.articles[0].content_kind, "article");
      assert.equal(firstPage.articles[0].audio_url, null);

      // 2. First page via /v1/authors/{author_id} matches identically
      const byIdResp = await handleAuthorById(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}`),
        authorId,
        undefined,
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(byIdResp.status, 200);
      const byIdData = await byIdResp.json();
      assert.equal(byIdData.articles.length, 20);
      assert.equal(byIdData.article_count, 45);
      assert.equal(byIdData.has_more, true);
      assert.equal(byIdData.next_cursor, "20");

      // 3. Page 2 (cursor=20&limit=20) served straight from R2 (<100ms, 0 fetches)
      const page2Resp = await handleAuthorArticlesPage(
        new Request(
          `https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=20&limit=20&kind=all`
        ),
        authorId,
        undefined,
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(page2Resp.status, 200);
      assert.equal(page2Resp.headers.get("X-ReaderPod-Author-Cache"), "HIT");
      const page2 = await page2Resp.json();
      assert.equal(page2.author_id, authorId);
      assert.equal(page2.articles.length, 20);
      assert.equal(page2.returned_count, 20);
      assert.equal(page2.article_count, 45);
      assert.equal(page2.cursor, "20");
      assert.equal(page2.next_cursor, "40");
      assert.equal(page2.has_more, true);
      assert.equal(page2.fetched_new_count, 0);
      assert.equal(page2.served_from_cache, true);
      // Verify own source_domain on cross-platform outlet-b.example item (NOT forced to outlet-a.example!)
      const outletBItem = page2.articles.find((a) => a.url.includes("outlet-b.example"));
      assert.ok(outletBItem);
      assert.equal(outletBItem.source_domain, "outlet-b.example");
      assert.equal(outletBItem.source_name, "Outlet B");

      // 4. Page 3 (cursor=40&limit=20) exhausts persisted works cleanly
      const page3Resp = await handleAuthorArticlesPage(
        new Request(
          `https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=40&limit=20&kind=all`
        ),
        authorId,
        undefined,
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(page3Resp.status, 200);
      const page3 = await page3Resp.json();
      assert.equal(page3.returned_count, 5);
      assert.equal(page3.has_more, true, "the exact cached frontier must expose one continuation probe");
      assert.equal(page3.next_cursor, "45");
      assert.equal(page3.served_from_cache, true);
      assert.ok(page3.articles.every((a) => a.content_kind === "podcast" && a.audio_url));

      // 5. Content-kind filtering (kind=podcast & kind=article)
      const podResp = await handleAuthorArticlesPage(
        new Request(
          `https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=0&limit=20&kind=podcast`
        ),
        authorId,
        undefined,
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(podResp.status, 200);
      const podPage = await podResp.json();
      assert.equal(podPage.returned_count, 5);
      assert.equal(podPage.has_more, false);
      assert.equal(podPage.next_cursor, null);
      assert.equal(podPage.article_count, 45);
      assert.ok(podPage.articles.every((a) => a.content_kind === "podcast"));

      const artResp = await handleAuthorArticlesPage(
        new Request(
          `https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=0&limit=20&kind=article`
        ),
        authorId,
        undefined,
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(artResp.status, 200);
      const artPage = await artResp.json();
      assert.equal(artPage.returned_count, 20);
      assert.equal(artPage.has_more, true);
      assert.equal(artPage.next_cursor, "20");
      assert.ok(artPage.articles.every((a) => a.content_kind === "article"));

      assert.equal(fetchCalls, 0, "All cached pages MUST execute 0 external HTTP fetches");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("incrementally fetches ONLY unseen next_archive_urls, deduplicates by URL hash, persists to R2 + Django, and NEVER re-fetches stored pages", async () => {
    const bucket = createMemoryR2();
    const ctx = createWaitUntilCtx();
    const authorId = await computeDeterministicAuthorId({
      domain: "archive-pub.example",
      authorName: "Maya Chen",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();

    const page1Articles = Array.from({ length: 20 }, (_, i) =>
      makeSampleArticle(i + 1, {
        title: `Archive Story Page 1 #${i + 1}`,
        url: `https://archive-pub.example/2026/11/story-${i + 1}`,
        source_name: "Archive Pub",
      })
    );

    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: 2,
        author_id: authorId,
        domain: "archive-pub.example",
        display_name: "Maya Chen",
        normalized_name: "maya chen",
        is_personal_site: false,
        avatar_source_url: "https://archive-pub.example/maya.jpg",
        avatar_r2_key: null,
        avatar_source: "json_ld_author_image",
        avatar_license: "first_party",
        avatar_attribution: null,
        feed_url: null,
        profile_url: "https://archive-pub.example/profile/maya-chen",
        rsshub_route: null,
        bio: "Longform science correspondent.",
        same_as: [],
        articles: page1Articles,
        article_count: 20,
        fetched_page_urls: ["https://archive-pub.example/profile/maya-chen"],
        // Deliberately include already-fetched page 1 alongside unseen page 2
        next_archive_urls: [
          "https://archive-pub.example/profile/maya-chen",
          "https://archive-pub.example/profile/maya-chen?page=2",
        ],
        source: "json_ld_author_image",
        enrichment_layer: "native_signals",
        enrichment_status: "completed",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    const fetchedArchiveUrls = [];
    const djangoUpserts = [];
    const originalFetch = globalThis.fetch;

    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://django-sync.internal/v1/authors/upsert") {
          djangoUpserts.push(JSON.parse(String(init?.body || "{}")));
          return Response.json({ ok: true });
        }
        if (url.startsWith("https://news.google.com/rss/search")) {
          return new Response(`<?xml version="1.0"?><rss version="2.0"><channel><title>Google News</title></channel></rss>`, {
            status: 200,
            headers: { "Content-Type": "application/rss+xml" },
          });
        }
        if (url.startsWith("https://archive-pub.example/")) fetchedArchiveUrls.push(url);

        if (url === "https://archive-pub.example/profile/maya-chen?page=2") {
          // Includes 2 duplicates of Page 1 (with utm_source tracking param!) + 10 brand new essays + rel="next" to page=3 + backlink to page=2
          const duplicateLinks = [
            `<article><a href="https://archive-pub.example/2026/11/story-1?utm_source=newsletter">Archive Story Page 1 #1</a></article>`,
            `<article><a href="https://www.archive-pub.example/2026/11/story-2/?fbclid=xyz">Archive Story Page 1 #2</a></article>`,
          ];
          const newLinks = Array.from(
            { length: 10 },
            (_, i) =>
              `<article><a href="https://archive-pub.example/2026/10/story-${21 + i}">Archive Story Page 2 #${21 + i}</a></article>`
          );
          return new Response(
            `<!doctype html><html><head>
              <link rel="next" href="https://archive-pub.example/profile/maya-chen?page=3" />
            </head><body>
              <main>
                ${duplicateLinks.join("\n")}
                ${newLinks.join("\n")}
                <a href="https://archive-pub.example/profile/maya-chen">Page 1</a>
                <a href="https://archive-pub.example/profile/maya-chen?page=2">Page 2</a>
                <a rel="next" href="https://archive-pub.example/profile/maya-chen?page=3">Next</a>
              </main>
            </body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }

        if (url === "https://archive-pub.example/profile/maya-chen?page=3") {
          const page3Links = Array.from(
            { length: 6 },
            (_, i) =>
              `<article><a href="https://archive-pub.example/2026/09/story-${31 + i}">Archive Story Page 3 #${31 + i}</a></article>`
          );
          return new Response(
            `<!doctype html><html><body><main>
              ${page3Links.join("\n")}
              <a href="https://archive-pub.example/profile/maya-chen?page=2">Previous</a>
            </main></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }

        return new Response("Not Found", { status: 404 });
      };

      const env = {
        CONTENT_BUCKET: bucket,
        BACKEND_ORIGIN: "https://django-sync.internal",
        WORKER_SHARED_SECRET: "secret-pagination-test",
      };

      // 1. Scroll to bottom -> cursor=20 fetches ONLY unseen ?page=2, deduplicates tracking-param dupes, discovers ?page=3
      const p2Resp = await handleAuthorArticlesPage(
        new Request(
          `https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=20&limit=20&kind=all`
        ),
        authorId,
        ctx,
        env
      );
      await ctx.flush();
      assert.equal(p2Resp.status, 200);
      assert.equal(p2Resp.headers.get("X-ReaderPod-Author-Cache"), "MISS");
      const p2 = await p2Resp.json();
      assert.deepEqual(fetchedArchiveUrls, [
        "https://archive-pub.example/profile/maya-chen?page=2",
      ]);
      assert.equal(p2.served_from_cache, false);
      assert.equal(p2.fetched_new_count, 10, "Must deduplicate 2 tracking-param duplicates from Page 1");
      assert.equal(p2.returned_count, 10);
      assert.equal(p2.article_count, 30);
      assert.equal(p2.has_more, true);
      assert.equal(p2.next_cursor, "30");

      // Inspect persisted R2 record: page=2 is in fetched_page_urls, ONLY page=3 is in next_archive_urls
      const storedAfterP2 = await lookupAuthorRegistry(env, { authorId });
      assert.ok(storedAfterP2.record);
      assert.equal(storedAfterP2.record.articles.length, 30);
      assert.ok(
        storedAfterP2.record.fetched_page_urls?.includes(
          "https://archive-pub.example/profile/maya-chen?page=2"
        )
      );
      assert.deepEqual(storedAfterP2.record.next_archive_urls, [
        "https://archive-pub.example/profile/maya-chen?page=3",
      ]);
      assert.equal(djangoUpserts.length, 1);
      assert.equal(djangoUpserts[0].article_count, 30);
      assert.ok(
        djangoUpserts[0].fetched_page_urls.includes(
          "https://archive-pub.example/profile/maya-chen?page=2"
        )
      );

      // 2. Requesting cursor=20&limit=10 AGAIN MUST hit R2 with ZERO external fetches!
      const p2CachedResp = await handleAuthorArticlesPage(
        new Request(
          `https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=20&limit=10&kind=all`
        ),
        authorId,
        ctx,
        env
      );
      assert.equal(p2CachedResp.status, 200);
      assert.equal(p2CachedResp.headers.get("X-ReaderPod-Author-Cache"), "HIT");
      const p2Cached = await p2CachedResp.json();
      assert.equal(p2Cached.served_from_cache, true);
      assert.equal(p2Cached.fetched_new_count, 0);
      assert.equal(p2Cached.returned_count, 10);
      assert.equal(fetchedArchiveUrls.length, 1, "MUST NEVER re-fetch page=2 once stored in R2");

      // 3. Scroll further -> cursor=30 fetches ONLY unseen ?page=3 and exhausts pagination
      const p3Resp = await handleAuthorArticlesPage(
        new Request(
          `https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=30&limit=20&kind=all`
        ),
        authorId,
        ctx,
        env
      );
      await ctx.flush();
      assert.equal(p3Resp.status, 200);
      const p3 = await p3Resp.json();
      assert.deepEqual(fetchedArchiveUrls, [
        "https://archive-pub.example/profile/maya-chen?page=2",
        "https://archive-pub.example/profile/maya-chen?page=3",
      ]);
      assert.equal(p3.served_from_cache, false);
      assert.equal(p3.fetched_new_count, 6);
      assert.equal(p3.returned_count, 6);
      assert.equal(p3.article_count, 36);
      assert.equal(p3.has_more, true, "archive exhaustion must expose one cross-web continuation probe at the exact frontier");
      assert.equal(p3.next_cursor, "36");

      const storedAfterP3 = await lookupAuthorRegistry(env, { authorId });
      assert.deepEqual(storedAfterP3.record?.next_archive_urls, []);
      assert.ok(
        storedAfterP3.record?.fetched_page_urls?.includes(
          "https://archive-pub.example/profile/maya-chen?page=3"
        )
      );

      // 4. The exact-frontier cursor runs one bounded cross-web probe; a repeated cursor is negative-cached.
      const exhaustedResp = await handleAuthorArticlesPage(
        new Request(
          `https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=36&limit=20&kind=all`
        ),
        authorId,
        ctx,
        env
      );
      assert.equal(exhaustedResp.status, 200);
      const exhausted = await exhaustedResp.json();
      assert.equal(exhausted.served_from_cache, false);
      assert.equal(exhausted.returned_count, 0);
      assert.equal(exhausted.has_more, false);
      assert.equal(exhausted.next_cursor, null);
      assert.equal(fetchedArchiveUrls.length, 2, "Cross-web continuation must never re-fetch stored archive pages");

      const repeatedResp = await handleAuthorArticlesPage(
        new Request(
          `https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=36&limit=20&kind=all`
        ),
        authorId,
        ctx,
        env
      );
      assert.equal(repeatedResp.status, 200);
      const repeated = await repeatedResp.json();
      assert.equal(repeated.served_from_cache, true);
      assert.equal(repeated.returned_count, 0);
      assert.equal(repeated.has_more, false);
      assert.equal(repeated.next_cursor, null);
      assert.equal(fetchedArchiveUrls.length, 2, "Negative-cached continuation must not re-fetch archive pages");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("supports custom pageFetcher hook (Firecrawl v2 plug-in seam) and preserves per-article cross-domain attribution", async () => {
    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "primary-outlet.example",
      authorName: "Tariq Al-Mansoor",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();

    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: 2,
        author_id: authorId,
        domain: "primary-outlet.example",
        display_name: "Tariq Al-Mansoor",
        normalized_name: "tariq al mansoor",
        is_personal_site: false,
        avatar_source_url: null,
        avatar_r2_key: null,
        avatar_source: "none",
        avatar_license: null,
        avatar_attribution: null,
        feed_url: null,
        profile_url: "https://primary-outlet.example/author/tariq",
        rsshub_route: null,
        bio: "Foreign correspondent.",
        same_as: ["https://x.com/tariqreports"],
        articles: [
          makeSampleArticle(1, {
            title: "Dispatches from Amman",
            url: "https://primary-outlet.example/2026/amman",
            source_name: "Primary Outlet",
          }),
        ],
        article_count: 1,
        fetched_page_urls: ["https://primary-outlet.example/author/tariq"],
        next_archive_urls: ["https://primary-outlet.example/author/tariq?page=2"],
        source: "none",
        enrichment_layer: "native_signals",
        enrichment_status: "partial",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    const hookCalledWith = [];
    const resp = await handleAuthorArticlesPage(
      new Request(
        `https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=1&limit=20&kind=all`
      ),
      authorId,
      undefined,
      { CONTENT_BUCKET: bucket },
      {
        pageFetcher: async (pageUrl) => {
          hookCalledWith.push(pageUrl);
          return {
            pageUrl,
            finalUrl: pageUrl,
            articles: [
              {
                title: "Guest Essay in International Review",
                url: "https://intl-review.example/2026/guest-essay",
                published_at: "2026-10-05T00:00:00Z",
                summary: "Cross-platform reporting.",
                source_domain: "primary-outlet.example", // Must be corrected to intl-review.example!
                source_name: "International Review",
                content_kind: "article",
                audio_url: null,
              },
              {
                title: "Thread on Regional Trade",
                url: "https://x.com/tariqreports/status/1900000000000000123",
                x_article_verified: true,
                x_article_id: "1900000000000000456",
                published_at: "2026-10-01T00:00:00Z",
                source_name: "X",
              },
            ],
            discoveredNextUrls: [],
            method: "custom_hook",
          };
        },
      }
    );

    assert.equal(resp.status, 200);
    const data = await resp.json();
    assert.deepEqual(hookCalledWith, ["https://primary-outlet.example/author/tariq?page=2"]);
    assert.equal(data.fetched_new_count, 2);
    assert.equal(data.article_count, 3);
    assert.equal(data.articles[0].source_domain, "intl-review.example");
    assert.equal(data.articles[1].source_domain, "x.com");
    assert.equal(data.articles[1].content_kind, "x_article");
    assert.deepEqual(data.content_kinds, ["article", "x_article"]);
    assert.deepEqual(data.source_domains, [
      "primary-outlet.example",
      "intl-review.example",
      "x.com",
    ]);
  });



  it("requeues transient archive page failures instead of marking them fetched", async () => {
    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "retry-archive.example",
      authorName: "Nora Shah",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: 2,
        author_id: authorId,
        domain: "retry-archive.example",
        display_name: "Nora Shah",
        normalized_name: "nora shah",
        is_personal_site: false,
        avatar_source_url: null,
        avatar_r2_key: null,
        avatar_source: "none",
        avatar_license: null,
        avatar_attribution: null,
        feed_url: null,
        profile_url: "https://retry-archive.example/author/nora",
        rsshub_route: null,
        bio: "Reporter.",
        same_as: [],
        articles: [makeSampleArticle(1, {
          title: "First reported essay",
          url: "https://retry-archive.example/2026/first-essay",
          source_name: "Retry Archive",
        })],
        article_count: 1,
        fetched_page_urls: ["https://retry-archive.example/author/nora"],
        next_archive_urls: ["https://retry-archive.example/author/nora?page=2"],
        source: "none",
        enrichment_layer: "native_signals",
        enrichment_status: "partial",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    let shouldFail = true;
    const calls = [];
    const pageFetcher = async (pageUrl) => {
      calls.push(pageUrl);
      if (shouldFail) {
        return { pageUrl, finalUrl: pageUrl, articles: [], discoveredNextUrls: [], method: "failed" };
      }
      return {
        pageUrl,
        finalUrl: pageUrl,
        articles: [{
          title: "Recovered second page essay",
          url: "https://retry-archive.example/2026/recovered-second-page-essay",
          published_at: "2026-10-05T00:00:00Z",
          source_domain: "retry-archive.example",
          source_name: "Retry Archive",
          content_kind: "article",
          audio_url: null,
        }],
        discoveredNextUrls: [],
        method: "html",
      };
    };
    const makeRequest = () => new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=1&limit=20&kind=all`);

    const firstResp = await handleAuthorArticlesPage(makeRequest(), authorId, undefined, { CONTENT_BUCKET: bucket }, { pageFetcher });
    assert.equal(firstResp.status, 200);
    const firstPayload = await firstResp.json();
    assert.equal(firstPayload.fetched_new_count, 0);
    assert.equal(firstPayload.has_more, true);
    let stored = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
    assert.deepEqual(stored.record?.next_archive_urls, ["https://retry-archive.example/author/nora?page=2"]);
    assert.equal(stored.record?.fetched_page_urls?.includes("https://retry-archive.example/author/nora?page=2"), false);

    shouldFail = false;
    const secondResp = await handleAuthorArticlesPage(makeRequest(), authorId, undefined, { CONTENT_BUCKET: bucket }, { pageFetcher });
    assert.equal(secondResp.status, 200);
    const secondPayload = await secondResp.json();
    assert.equal(secondPayload.fetched_new_count, 1);
    assert.equal(secondPayload.articles[0]?.url, "https://retry-archive.example/2026/recovered-second-page-essay");
    assert.deepEqual(calls, [
      "https://retry-archive.example/author/nora?page=2",
      "https://retry-archive.example/author/nora?page=2",
    ]);
    stored = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
    assert.equal(stored.record?.fetched_page_urls?.includes("https://retry-archive.example/author/nora?page=2"), true);
  });

  it("extracts rel='next' and ?page=N pagination links automatically during handleAuthorResolve", async () => {
    const html = `<!doctype html><html><head>
      <link rel="next" href="/profile/claire-wu?page=2" />
    </head><body>
      <a href="/profile/claire-wu?page=3&utm_source=nav">Page 3</a>
      <a href="/profile/claire-wu/page/4">Page 4</a>
      <a href="https://unrelated-domain.example/?page=99">External</a>
    </body></html>`;
    const extractedLinks = extractPaginationLinksFromHtml(
      html,
      "https://fresh-journal.example/profile/claire-wu",
      "fresh-journal.example"
    );
    assert.deepEqual(extractedLinks, [
      "https://fresh-journal.example/profile/claire-wu?page=2",
      "https://fresh-journal.example/profile/claire-wu?page=3",
      "https://fresh-journal.example/profile/claire-wu/page/4",
    ]);

    const bucket = createMemoryR2();
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://fresh-journal.example/" || url === "https://www.fresh-journal.example/") {
          return new Response(
            `<!doctype html><html><head>
              <title>Fresh Journal</title>
              <script type="application/ld+json">{"@type":"NewsMediaOrganization","name":"Fresh Journal"}</script>
            </head><body></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://fresh-journal.example/2026/lead-story") {
          return new Response(
            `<!doctype html><html><head>
              <script type="application/ld+json">
                {"@type":"NewsArticle","publisher":{"@type":"NewsMediaOrganization","name":"Fresh Journal"},"author":{"@type":"Person","name":"Claire Wu","url":"https://fresh-journal.example/profile/claire-wu"}}
              </script>
            </head><body><h1>Lead Story</h1></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://fresh-journal.example/profile/claire-wu") {
          const articleLinks = Array.from(
            { length: 24 },
            (_, i) =>
              `<article><a href="/2026/11/claire-report-${i + 1}">Claire Wu Investigative Report #${i + 1}</a></article>`
          ).join("\n");
          return new Response(
            `<!doctype html><html><head>
              <link rel="next" href="https://fresh-journal.example/profile/claire-wu?page=2" />
            </head><body>
              <main>
                <img class="author-avatar" src="https://fresh-journal.example/claire.jpg" alt="Claire Wu" />
                ${articleLinks}
                <a rel="next" href="/profile/claire-wu?page=2">Older posts</a>
              </main>
            </body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const resp = await handleAuthorResolve(
        new Request(
          "https://api.readerpod.app/v1/authors/resolve?domain=fresh-journal.example&author=Claire%20Wu&url=https%3A%2F%2Ffresh-journal.example%2F2026%2Flead-story&refresh=1"
        ),
        undefined,
        { CONTENT_BUCKET: bucket, AI: createAcceptingJevBinding() }
      );
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.articles.length, 20, "Initial resolve returns lean 20-item first page");
      assert.equal(data.article_count, 24, "article_count reflects all 24 persisted works");
      assert.equal(data.has_more, true);
      assert.equal(data.next_cursor, "20");

      const stored = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId: data.author_id });
      assert.ok(stored.record);
      assert.equal(stored.record.articles.length, 24);
      assert.ok(
        stored.record.fetched_page_urls?.includes("https://fresh-journal.example/profile/claire-wu")
      );
      assert.deepEqual(stored.record.next_archive_urls, [
        "https://fresh-journal.example/profile/claire-wu?page=2",
      ]);
      assert.ok(bucket.store.has(authorRegistryByIdKey(data.author_id)));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("verifies native profile-page links per item before ingestion", async () => {
    const bucket = createMemoryR2();
    const correctUrl = "https://fresh-journal.example/essays/capitalism-and-slavery";
    const negativeUrl = "https://fresh-journal.example/politics/unrelated-election-news";
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://fresh-journal.example/" || url === "https://www.fresh-journal.example/") {
          return new Response(
            `<!doctype html><html><head><script type="application/ld+json">{"@type":"NewsMediaOrganization","name":"Fresh Journal"}</script></head><body></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://fresh-journal.example/2026/lead-story") {
          return new Response(
            `<!doctype html><html><head><script type="application/ld+json">{"@type":"NewsArticle","publisher":{"@type":"NewsMediaOrganization","name":"Fresh Journal"},"author":{"@type":"Person","name":"Sven Beckert","url":"https://fresh-journal.example/profile/sven-beckert"}}</script></head><body><h1>Lead Story</h1></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://fresh-journal.example/profile/sven-beckert") {
          return new Response(
            `<!doctype html><html><body><main>
              <article><a href="/essays/capitalism-and-slavery">Capitalism and slavery reshaped the modern world</a></article>
              <article><a href="/politics/unrelated-election-news">Unrelated election news reshape campaign expectations</a></article>
            </main></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === correctUrl) {
          return new Response(
            `<html><head><meta name="description" content="Sven Beckert argues that slavery shaped modern capitalism."></head><body>Sven Beckert argues that slavery shaped modern capitalism.</body></html>`,
            { status: 200, headers: { "content-type": "text/html" } }
          );
        }
        if (url === negativeUrl) {
          return new Response(
            `<html><head><meta name="description" content="Campaign staff disclosed new election timing."></head><body>Unrelated politics report.</body></html>`,
            { status: 200, headers: { "content-type": "text/html" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const resp = await handleAuthorResolve(
        new Request(
          "https://api.readerpod.app/v1/authors/resolve?domain=fresh-journal.example&author=Sven%20Beckert&url=https%3A%2F%2Ffresh-journal.example%2F2026%2Flead-story&refresh=1"
        ),
        undefined,
        {
          CONTENT_BUCKET: bucket,
          AI: {
            async run(model, inputs) {
              const answers = {};
              for (const questionKey of Object.keys(inputs.questions || {})) {
                const candidateKey = questionKey.replace("_authored_or_featured", "");
                const candidate = inputs.state.candidates[candidateKey];
                const hasExactEvidence = String(candidate?.page_evidence || "").includes("Sven Beckert");
                answers[questionKey] = { type: "noul", noul: hasExactEvidence ? 0.95 : 0.05 };
              }
              return { model: "jev-1.14.0", answers, usage: { input_tokens: 1, output_tokens: 0 } };
            },
          },
        }
      );
      assert.equal(resp.status, 200);
      const data = await resp.json();
      const urls = new Set(data.articles.map((article) => article.url));
      assert.ok(urls.has(correctUrl), "exact-evidence native profile work must be ingested");
      assert.equal(urls.has(negativeUrl), false, "site-wide native profile recommendation must not be ingested");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not mark a sparse bibliography exhausted when native attribution verification is incomplete", async () => {
    const bucket = createMemoryR2();
    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://sparse-journal.example/" || url === "https://www.sparse-journal.example/") {
          return new Response(
            `<!doctype html><html><head><script type="application/ld+json">{"@type":"NewsMediaOrganization","name":"Sparse Journal"}</script></head><body></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://sparse-journal.example/2026/lead-story") {
          return new Response(
            `<!doctype html><html><head><script type="application/ld+json">{"@type":"NewsArticle","publisher":{"@type":"NewsMediaOrganization","name":"Sparse Journal"},"author":{"@type":"Person","name":"Sven Beckert","url":"https://sparse-journal.example/profile/sven-beckert"}}</script></head><body><h1>Lead Story</h1></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://sparse-journal.example/profile/sven-beckert") {
          return new Response(
            `<!doctype html><html><body><main>
              <article><a href="/essays/capitalism-and-slavery">Capitalism and slavery reshaped the modern world</a></article>
            </main></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://api.firecrawl.dev/v2/search") {
          return Response.json({ success: true, data: [] });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape" || url === "https://api.firecrawl.dev/v2/map") {
          return Response.json({ success: true, data: {}, links: [] });
        }
        return new Response("Not Found", { status: 404 });
      };

      const resp = await handleAuthorResolve(
        new Request(
          "https://api.readerpod.app/v1/authors/resolve?domain=sparse-journal.example&author=Sven%20Beckert&url=https%3A%2F%2Fsparse-journal.example%2F2026%2Flead-story&refresh=1"
        ),
        undefined,
        {
          CONTENT_BUCKET: bucket,
          FIRECRAWL_API_KEY: "fc-native-incomplete-test",
          AI: {
            async run() {
              throw new Error("simulated TypeSafe outage during native profile verification");
            },
          },
        }
      );
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(
        data.bibliography_exhausted,
        false,
        "a successful empty deep search must not prove exhaustion while native profile candidates remain unevaluated"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("fetchFreePodcastEpisodesForAuthor keeps host ownership evidence and rejects guest-only podcast matches", async () => {
    const originalFetch = globalThis.fetch;
    let calledUrl = "";
    try {
      globalThis.fetch = async (input) => {
        calledUrl = typeof input === "string" ? input : input.url;
        return Response.json({
          resultCount: 4,
          results: [
            {
              trackName: "Moneyland and Kleptocracy with Oliver Bullough",
              collectionName: "The Oliver Bullough Show",
              artistName: "Oliver Bullough",
              shortDescription: "Journalist Oliver Bullough joins the show.",
              releaseDate: "2026-10-12T10:00:00Z",
              trackViewUrl: "https://podcasts.apple.com/us/podcast/longform/id100?i=5001",
              episodeUrl: "https://media.longform.example/ep-5001.mp3",
              artworkUrl600: "https://is1-ssl.mzstatic.com/image/thumb/longform600.jpg",
              trackTimeMillis: 3120000,
            },
            {
              trackName: "Follow the Money",
              collectionName: "Financial Crime Weekly",
              artistName: "Jane Host",
              description: "An in-depth interview with Oliver Bullough on offshore shell companies.",
              releaseDate: "2026-09-01T08:00:00Z",
              trackViewUrl: "https://podcasts.apple.com/us/podcast/fcw/id200?i=5002",
              previewUrl: "https://media.fcw.example/ep-5002.mp3",
              artworkUrl160: "https://is1-ssl.mzstatic.com/image/thumb/fcw160.jpg",
              trackTimeMillis: 2400000,
            },
            {
              trackName: "Oliver Stone on Cinema",
              collectionName: "Film Talk",
              description: "A conversation about directing.",
              trackViewUrl: "https://podcasts.apple.com/us/podcast/film/id300?i=5003",
              episodeUrl: "https://media.film.example/ep-5003.mp3",
            },
            {
              trackName: "Bullough County Historical Society",
              collectionName: "Local History",
              description: "Notes from Oliveria and Bulloughby.",
              trackViewUrl: "https://podcasts.apple.com/us/podcast/local/id400?i=5004",
              episodeUrl: "https://media.local.example/ep-5004.mp3",
            },
          ],
        });
      };

      const episodes = await fetchFreePodcastEpisodesForAuthor("Oliver Bullough", { limit: 10 });
      assert.ok(
        calledUrl.startsWith(
          "https://itunes.apple.com/search?media=podcast&entity=podcastEpisode&term=Oliver%20Bullough&limit=10"
        )
      );
      assert.equal(episodes.length, 1, "Guest mentions in episode titles/descriptions are not author-work evidence");
      assert.equal(episodes[0].content_kind, "podcast");
      assert.equal(episodes[0].audio_url, "https://media.longform.example/ep-5001.mp3");
      assert.equal(episodes[0].cover_image_url, "https://is1-ssl.mzstatic.com/image/thumb/longform600.jpg");
      assert.equal(episodes[0].reading_time_minutes, 52);
      assert.equal(episodes[0].source_domain, "podcasts.apple.com");
      assert.equal(episodes[0].source_name, "The Oliver Bullough Show");

      // Single-word name skips network call cleanly
      calledUrl = "";
      const skipped = await fetchFreePodcastEpisodesForAuthor("Madonna");
      assert.deepEqual(skipped, []);
      assert.equal(calledUrl, "");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("enforces query validation (400/404/405), 200-article persistence cap, and canonical URL ledger deduplication", async () => {
    // 1. Ledger dedup invariants
    assert.equal(
      normalizeArchivePageUrl("https://www.Example.org/author/ada/?utm_source=x&page=2#top"),
      "https://example.org/author/ada?page=2"
    );
    assert.equal(
      canonicalizeArticleUrlForDedup("https://theweek.com/health/example-work?lrh=abc&refid=%7EREFERENCE_ID%7E"),
      "https://theweek.com/health/example-work"
    );
    const ledgers = mergePaginationLedgers({
      existingFetched: ["https://www.example.org/author/ada?page=2&utm_medium=email"],
      existingNext: [
        "https://example.org/author/ada/?page=2",
        "https://example.org/author/ada?page=3",
      ],
      incomingNext: ["https://example.org/author/ada?page=3&fbclid=123", "https://example.org/author/ada?page=4"],
    });
    assert.deepEqual(ledgers.fetchedPageUrls, ["https://example.org/author/ada?page=2"]);
    assert.deepEqual(ledgers.nextArchiveUrls, [
      "https://example.org/author/ada?page=3",
      "https://example.org/author/ada?page=4",
    ]);

    // 2. Bounded article cap + URL hash dedup + in-place metadata enrichment
    const existing = [
      makeSampleArticle(1, { cover_image_url: null, summary: null }),
    ];
    const incoming = [
      makeSampleArticle(1, {
        url: `${existing[0].url}?utm_source=rss`,
        cover_image_url: "https://cdn.outlet-a.example/enriched-1.jpg",
        summary: "Enriched summary.",
      }),
      ...Array.from({ length: MAX_PERSISTED_AUTHOR_ARTICLES + 20 }, (_, i) => makeSampleArticle(i + 2)),
    ];
    const { merged, addedCount } = await deduplicateAndMergeArticles(existing, incoming);
    assert.equal(merged.length, MAX_PERSISTED_AUTHOR_ARTICLES);
    assert.equal(addedCount, MAX_PERSISTED_AUTHOR_ARTICLES - 1);
    assert.equal(merged[0].cover_image_url, "https://cdn.outlet-a.example/enriched-1.jpg");
    assert.equal(merged[0].summary, "Enriched summary.");

    // 3. HTTP validation errors on handleAuthorArticlesPage
    const bucket = createMemoryR2();
    const validId = "11111111-2222-5333-8444-555555555555";
    assert.equal(
      (
        await handleAuthorArticlesPage(
          new Request(`https://api.readerpod.app/v1/authors/${validId}/articles`, { method: "POST" }),
          validId,
          undefined,
          { CONTENT_BUCKET: bucket }
        )
      ).status,
      405
    );
    assert.equal(
      (
        await handleAuthorArticlesPage(
          new Request("https://api.readerpod.app/v1/authors/bad/articles"),
          "bad",
          undefined,
          { CONTENT_BUCKET: bucket }
        )
      ).status,
      400
    );
    assert.equal(
      (
        await handleAuthorArticlesPage(
          new Request(`https://api.readerpod.app/v1/authors/${validId}/articles?cursor=-5`),
          validId,
          undefined,
          { CONTENT_BUCKET: bucket }
        )
      ).status,
      400
    );
    assert.equal(
      (
        await handleAuthorArticlesPage(
          new Request(`https://api.readerpod.app/v1/authors/${validId}/articles?kind=unknown`),
          validId,
          undefined,
          { CONTENT_BUCKET: bucket }
        )
      ).status,
      400
    );
    assert.equal(
      (
        await handleAuthorArticlesPage(
          new Request(`https://api.readerpod.app/v1/authors/${validId}/articles?cursor=0&limit=20`),
          validId,
          undefined,
          { CONTENT_BUCKET: bucket }
        )
      ).status,
      404
    );
  });

  it("fetchIncrementalArchivePage parses unseen Atom/RSS archive pages, extracts rel='next' feed links, and isolates multi-author feeds", async () => {
    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "syndicate-news.example",
      authorName: "Elena Vance",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();

    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        schema_version: 2,
        bibliography_precision_version: 2,
        author_id: authorId,
        domain: "syndicate-news.example",
        display_name: "Elena Vance",
        normalized_name: "elena vance",
        is_personal_site: false,
        avatar_source_url: null,
        avatar_r2_key: null,
        avatar_source: "none",
        avatar_license: null,
        avatar_attribution: null,
        feed_url: null,
        profile_url: "https://syndicate-news.example/writers/elena-vance",
        rsshub_route: null,
        bio: null,
        same_as: [],
        articles: [
          makeSampleArticle(1, {
            title: "Initial Piece",
            url: "https://syndicate-news.example/2026/initial",
            source_name: "Syndicate News",
          }),
        ],
        article_count: 1,
        fetched_page_urls: ["https://syndicate-news.example/writers/elena-vance"],
        next_archive_urls: ["https://syndicate-news.example/writers/elena-vance/feed?page=2"],
        source: "none",
        enrichment_layer: "native_signals",
        enrichment_status: "partial",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://syndicate-news.example/writers/elena-vance/feed?page=2") {
          const wrongAuthorEntries = Array.from({ length: 30 }, (_, index) => `
              <entry>
                <title>Other Writer Archive ${index + 1}</title>
                <link rel="alternate" href="https://syndicate-news.example/2026/other-writer-${index + 1}" />
                <author><name>Marcus Reid</name></author>
                <published>2026-08-09T09:00:00Z</published>
                <summary>Must never appear on Elena's page or consume her archive slots.</summary>
              </entry>`).join("\n");
          return new Response(
            `<?xml version="1.0" encoding="utf-8"?>
            <feed xmlns="http://www.w3.org/2005/Atom">
              <title>Elena Vance</title>
              <link rel="next" href="https://syndicate-news.example/writers/elena-vance/feed?page=3" />
              ${wrongAuthorEntries}
              <entry>
                <title>Elena Archive Essay</title>
                <link rel="alternate" href="https://syndicate-news.example/2026/elena-archive" />
                <author><name>Elena Vance</name></author>
                <published>2026-08-10T09:00:00Z</published>
                <summary>Archive essay by Elena.</summary>
              </entry>
              <entry>
                <title>Book Talk: Elena Archive Recording</title>
                <link rel="alternate" href="https://syndicate-news.example/events/elena-archive-recording" />
                <link rel="enclosure" href="https://cdn.syndicate-news.example/audio/elena-archive-recording.mp3" type="audio/mpeg" />
                <author><name>Elena Vance</name></author>
                <published>2026-08-11T09:00:00Z</published>
                <summary>Recorded archive talk by Elena.</summary>
              </entry>
            </feed>`,
            { status: 200, headers: { "Content-Type": "application/atom+xml" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const resp = await handleAuthorArticlesPage(
        new Request(
          `https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=1&limit=20&kind=all`
        ),
        authorId,
        undefined,
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.fetched_new_count, 2);
      assert.equal(data.articles.length, 2);
      assert.deepEqual(
        data.articles.map((a) => a.title),
        ["Elena Archive Essay", "Book Talk: Elena Archive Recording"]
      );
      const recording = data.articles.find((a) => a.title === "Book Talk: Elena Archive Recording");
      assert.equal(recording.content_kind, "podcast");
      assert.equal(recording.audio_url, "https://cdn.syndicate-news.example/audio/elena-archive-recording.mp3");
      assert.equal(data.has_more, true);
      assert.equal(data.next_cursor, "3");

      const stored = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      assert.deepEqual(stored.record?.next_archive_urls, [
        "https://syndicate-news.example/writers/elena-vance/feed?page=3",
      ]);
      assert.ok(
        stored.record?.fetched_page_urls?.includes(
          "https://syndicate-news.example/writers/elena-vance/feed?page=2"
        )
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("auto-heals poisoned pre-fix R2 records on read-through & Page 2 pagination and upgrades /audio/ episodes to podcast", async () => {
    // 1. Direct normalizeAuthorContentKind upgrades legacy "article" /audio/ and "– podcast" works to "podcast"
    assert.equal(
      normalizeAuthorContentKind("article", {
        url: "https://daily-paper.example/news/audio/2026/sep/25/the-other-post-office-scandal-podcast",
        title: "The other Post Office scandal – podcast",
      }),
      "podcast"
    );
    assert.equal(
      normalizeAuthorContentKind("article", {
        url: "https://daily-paper.example/world/2026/sep/25/deep-report",
        title: "Deep Report – podcast",
      }),
      "podcast"
    );
    assert.equal(
      normalizeAuthorContentKind("article", {
        url: "https://daily-paper.example/world/2026/sep/25/deep-report",
        title: "Deep Report on Markets",
      }),
      "article"
    );

    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "daily-paper.example",
      authorName: "Oliver Bullough",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();

    const cleanPage1 = [
      ...Array.from({ length: 18 }, (_, i) =>
        makeSampleArticle(i + 1, {
          title: `Investigative Report #${i + 1}: Tracking Illicit Wealth`,
          url: `https://daily-paper.example/world/2026/nov/${String((i % 27) + 1).padStart(2, "0")}/report-${i + 1}`,
          source_name: "Daily Paper",
          content_kind: "article",
        })
      ),
      makeSampleArticle(19, {
        title: "The other Post Office scandal – podcast",
        url: "https://daily-paper.example/news/audio/2026/sep/25/the-other-post-office-scandal-podcast",
        source_name: "Daily Paper",
        content_kind: "article", // Pre-fix misclassified as article!
        audio_url: null,
      }),
      makeSampleArticle(20, {
        title: "Who really owns London's mansions? – podcast",
        url: "https://daily-paper.example/news/audio/2026/aug/14/who-really-owns-londons-mansions-podcast",
        source_name: "Daily Paper",
        content_kind: "article", // Pre-fix misclassified as article!
        audio_url: null,
      }),
    ];

    const poisonedPage2 = [
      { title: "Reading Lists", url: "https://review-site.example/reading-lists/", published_at: null, summary: null, content_kind: "article" },
      { title: "50 Years of BR", url: "https://review-site.example/50-years/", published_at: null, summary: null, content_kind: "article" },
      { title: "Biography & Memoir", url: "https://book-publisher.example/books/biography-memoir", published_at: null, summary: null, content_kind: "article" },
      { title: "Health & Wellness", url: "https://book-publisher.example/books/health-and-wellness", published_at: null, summary: null, content_kind: "article" },
      { title: "Mind, Body, Spirit", url: "https://book-publisher.example/books/mind-body-spirit", published_at: null, summary: null, content_kind: "article" },
      { title: "Oliver Bullough: Books", url: "https://www.amazon.com/Books-Oliver-Bullough/s?rh=n%3A283155%2Cp_27%3AOliver+Bullough", published_at: null, summary: null, content_kind: "article" },
      { title: "See Oliver Bullough's CV", url: "https://univ.example/files/Bullough%20CV%20Nov%202025.docx", published_at: null, summary: null, content_kind: "article" },
      { title: "OLIVER BULLOUGH - CV", url: "https://univ.example/files/Oliver%20Bullough%20CV.pdf", published_at: null, summary: null, content_kind: "article" },
      { title: "Moneyland Hardcover", url: "https://books-retail.example/Moneyland/dp/125020870X", published_at: null, summary: null, content_kind: "article" },
      { title: "Butler to the World", url: "https://books-retail.example/gp/product/125020870X", published_at: null, summary: null, content_kind: "article" },
      { title: "eCommerce Order Support", url: "https://support.books-retail.example/order-support", published_at: null, summary: null, content_kind: "article" },
    ];

    const preFixPoisonedRecord = {
      schema_version: 2,
        bibliography_precision_version: 2,
      author_id: authorId,
      domain: "daily-paper.example",
      display_name: "Oliver Bullough",
      normalized_name: "oliver bullough",
      is_personal_site: false,
      avatar_source_url: "https://daily-paper.example/oliver.jpg",
      avatar_r2_key: null,
      avatar_source: "json_ld_author_image",
      avatar_license: "first_party",
      avatar_attribution: null,
      feed_url: null,
      profile_url: "https://daily-paper.example/profile/oliverbullough",
      rsshub_route: null,
      bio: "Investigative journalist and author.",
      same_as: [],
      articles: [...cleanPage1, ...poisonedPage2],
      article_count: 31,
      fetched_page_urls: ["https://daily-paper.example/profile/oliverbullough"],
      next_archive_urls: [],
      source: "json_ld_author_image",
      enrichment_layer: "firecrawl",
      enrichment_status: "completed",
      identity_conflict: false,
      cached_at: nowIso,
      updated_at: nowIso,
    };

    const healPreview = healAuthorRegistryRecord(preFixPoisonedRecord);
    assert.equal(healPreview.droppedCount, 11);
    assert.equal(healPreview.reclassifiedCount, 2);
    assert.equal(healPreview.didHeal, true);
    assert.equal(healPreview.record.article_count, 20);

    // Seed raw pre-fix poisoned JSON directly into R2 (bypassing saveAuthorRegistryRecord)
    const rawJson = JSON.stringify(preFixPoisonedRecord);
    await bucket.put(authorRegistryByIdKey(authorId), rawJson);
    await bucket.put(authorRegistryByCompositeKey("daily-paper.example", "Oliver Bullough"), rawJson);

    // 2. Read-through on GET /v1/authors/resolve auto-heals immediately & persists clean record to R2
    const resolveResp = await handleAuthorResolve(
      new Request("https://api.readerpod.app/v1/authors/resolve?domain=daily-paper.example&author=Oliver%20Bullough"),
      undefined,
      { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" }
    );
    assert.equal(resolveResp.status, 200);
    assert.equal(resolveResp.headers.get("X-ReaderPod-Author-Cache"), "HIT");
    const resolved = await resolveResp.json();
    assert.equal(resolved.articles.length, 20);
    assert.equal(resolved.article_count, 20, "article_count must drop poisoned junk items");
    assert.equal(resolved.has_more, false, "Poisoned Page 2 must vanish once auto-healed");
    assert.deepEqual(resolved.content_kinds, ["article", "podcast"]);
    assert.equal(
      resolved.articles.filter((a) => a.content_kind === "podcast").length,
      2,
      "Both /news/audio/...-podcast episodes must upgrade to content_kind='podcast'"
    );

    // Verify raw R2 JSON on disk was permanently auto-healed (zero poisoned URLs remain)
    const rawAfterHeal = JSON.parse(await (await bucket.get(authorRegistryByIdKey(authorId))).text());
    assert.equal(rawAfterHeal.articles.length, 20);
    assert.equal(rawAfterHeal.article_count, 20);
    assert.equal(
      rawAfterHeal.articles.some((a) => a.url.includes("amazon.com") || a.title === "Reading Lists"),
      false
    );

    // 3. Re-seed poisoned R2 and hit Page 2 pagination endpoint directly -> 0 junk returned, podcast filter works
    await bucket.put(authorRegistryByIdKey(authorId), rawJson);
    const page2Resp = await handleAuthorArticlesPage(
      new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=20&limit=20&kind=all`),
      authorId,
      undefined,
      { CONTENT_BUCKET: bucket, GOOGLE_NEWS_RECALL_ENABLED: "false" }
    );
    assert.equal(page2Resp.status, 200);
    const page2Data = await page2Resp.json();
    assert.equal(page2Data.returned_count, 0, "Page 2 must return 0 poisoned pre-fix items");
    assert.equal(page2Data.article_count, 20);
    assert.equal(page2Data.has_more, false);

    const podResp = await handleAuthorArticlesPage(
      new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=0&limit=20&kind=podcast`),
      authorId,
      undefined,
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(podResp.status, 200);
    const podData = await podResp.json();
    assert.equal(podData.returned_count, 2);
    assert.ok(podData.articles.every((a) => a.content_kind === "podcast"));
  });

  it("purges 100% of stale pre-fix R2 junk and upgrades /audio/ episodes to podcast during refresh=1 merge", async () => {
    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "fresh-daily.example",
      authorName: "Oliver Bullough",
      isPersonalSite: false,
      sameAs: ["https://fresh-daily.example/profile/oliverbullough"],
    });
    const nowIso = new Date().toISOString();

    // Seed pre-fix R2 record with 2 real historical works (1 article + 1 /audio/ podcast misclassified as article) + 6 junk items
    const preFixPoisoned = {
      schema_version: 2,
        bibliography_precision_version: 2,
      author_id: authorId,
      domain: "fresh-daily.example",
      display_name: "Oliver Bullough",
      normalized_name: "oliver bullough",
      is_personal_site: false,
      avatar_source_url: "https://fresh-daily.example/oliver.jpg",
      avatar_r2_key: null,
      avatar_source: "json_ld_author_image",
      avatar_license: "first_party",
      avatar_attribution: null,
      feed_url: null,
      profile_url: "https://fresh-daily.example/profile/oliverbullough",
      rsshub_route: null,
      bio: "Investigative journalist.",
      same_as: ["https://fresh-daily.example/profile/oliverbullough"],
      articles: [
        makeSampleArticle(101, {
          title: "Historical Investigation from 2025",
          url: "https://fresh-daily.example/world/2025/oct/10/historical-investigation",
          published_at: "2025-10-10T00:00:00Z",
          source_name: "Fresh Daily",
          content_kind: "article",
        }),
        makeSampleArticle(102, {
          title: "Inside the Shadow Economy – podcast",
          url: "https://fresh-daily.example/news/audio/2025/nov/12/inside-the-shadow-economy-podcast",
          published_at: "2025-11-12T00:00:00Z",
          source_name: "Fresh Daily",
          content_kind: "article", // Pre-fix misclassified as article!
          audio_url: null,
        }),
        { title: "Reading Lists", url: "https://review-site.example/reading-lists/", published_at: null, summary: null, content_kind: "article" },
        { title: "50 Years of BR", url: "https://review-site.example/50-years/", published_at: null, summary: null, content_kind: "article" },
        { title: "Biography & Memoir", url: "https://book-pub.example/books/biography-memoir", published_at: null, summary: null, content_kind: "article" },
        { title: "Health & Wellness", url: "https://book-pub.example/books/health-and-wellness", published_at: null, summary: null, content_kind: "article" },
        { title: "Oliver Bullough: Books", url: "https://www.amazon.com/Books-Oliver-Bullough/s?rh=n%3A283155", published_at: null, summary: null, content_kind: "article" },
        { title: "See Oliver Bullough's CV", url: "https://univ.example/docs/Bullough%20CV.docx", published_at: null, summary: null, content_kind: "article" },
      ],
      article_count: 8,
      fetched_page_urls: ["https://fresh-daily.example/profile/oliverbullough"],
      next_archive_urls: [],
      source: "json_ld_author_image",
      enrichment_layer: "native_signals",
      enrichment_status: "completed",
      identity_conflict: false,
      cached_at: nowIso,
      updated_at: nowIso,
    };

    const rawPoisonedJson = JSON.stringify(preFixPoisoned);
    await bucket.put(authorRegistryByIdKey(authorId), rawPoisonedJson);
    await bucket.put(authorRegistryByCompositeKey("fresh-daily.example", "Oliver Bullough"), rawPoisonedJson);

    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://fresh-daily.example/" || url === "https://www.fresh-daily.example/") {
          return new Response(
            `<!doctype html><html><head>
              <script type="application/ld+json">{"@type":"NewsMediaOrganization","name":"Fresh Daily"}</script>
            </head><body></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://fresh-daily.example/2026/lead-investigation") {
          return new Response(
            `<!doctype html><html><head>
              <script type="application/ld+json">
                {"@type":"NewsArticle","publisher":{"@type":"NewsMediaOrganization","name":"Fresh Daily"},"author":{"@type":"Person","name":"Oliver Bullough","url":"https://fresh-daily.example/profile/oliverbullough"}}
              </script>
            </head><body><h1>Lead Investigation</h1></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (url === "https://fresh-daily.example/profile/oliverbullough") {
          const links = Array.from(
            { length: 20 },
            (_, i) =>
              `<article><a href="/world/2026/dec/01/fresh-report-${i + 1}">Fresh Investigative Report #${i + 1}</a></article>`
          ).join("\n");
          return new Response(
            `<!doctype html><html><body><main>
              <img class="author-avatar" src="https://fresh-daily.example/oliver.jpg" alt="Oliver Bullough" />
              ${links}
              <a href="https://univ.example/files/Bullough%20CV.docx">See Oliver Bullough's CV</a>
            </main></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        return new Response("Not Found", { status: 404 });
      };

      const resp = await handleAuthorResolve(
        new Request(
          "https://api.readerpod.app/v1/authors/resolve?domain=fresh-daily.example&author=Oliver%20Bullough&url=https%3A%2F%2Ffresh-daily.example%2F2026%2Flead-investigation&refresh=1"
        ),
        undefined,
        { CONTENT_BUCKET: bucket, AI: createAcceptingJevBinding() }
      );
      assert.equal(resp.status, 200);
      const data = await resp.json();
      assert.equal(data.author_id, authorId);
      assert.equal(data.articles.length, 20, "Page 1 must contain 20 clean fresh works");
      assert.equal(data.article_count, 22, "Only 20 fresh + 2 clean historical works survive (0/6 junk carryover!)");
      assert.deepEqual(data.content_kinds, ["article", "podcast"]);

      const p2Resp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=20&limit=20&kind=all`),
        authorId,
        undefined,
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(p2Resp.status, 200);
      const p2 = await p2Resp.json();
      assert.equal(p2.returned_count, 2);
      assert.equal(p2.has_more, true, "the exact post-heal frontier must expose one continuation probe");
      assert.equal(p2.next_cursor, "22");
      assert.deepEqual(
        p2.articles.map((a) => ({ title: a.title, content_kind: a.content_kind })),
        [
          { title: "Historical Investigation from 2025", content_kind: "article" },
          { title: "Inside the Shadow Economy – podcast", content_kind: "podcast" },
        ]
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("fetchIncrementalArchivePage filters raw HTML mega-menu/nav/aside/menu junk and falls back to 1-credit Firecrawl on multi-author ?page=2", async () => {
    const originalFetch = globalThis.fetch;
    const firecrawlRequests = [];
    const navOnlyHtml = `<!doctype html><html><head>
      <link rel="next" href="https://daily-news.example/profile/oliverbullough?page=3" />
    </head><body>
      <header>
        <nav>
          <a href="/us-news/us-politics">US politics</a>
          <a href="/us-news/midterms-2026">Midterms 2026</a>
          <a href="/environment/climate-crisis">Climate crisis</a>
        </nav>
      </header>
      <menu>
        <a href="/world/middleeast">Middle East</a>
        <a href="/us-news/us-immigration">US immigration</a>
      </menu>
      <aside>
        <a href="/thefilter">The Filter</a>
        <a href="/commentisfree">View all Opinion</a>
        <a href="/commentisfree/video">Opinion videos</a>
      </aside>
      <div class="mega-menu">
        <a href="/us-news/us-politics">US politics</a>
        <a href="/us-news/midterms-2026">Midterms 2026</a>
        <a href="/environment/climate-crisis">Climate crisis</a>
        <a href="/world/middleeast">Middle East</a>
        <a href="/us-news/us-immigration">US immigration</a>
        <a href="/thefilter">The Filter</a>
        <a href="/commentisfree">View all Opinion</a>
        <a href="/commentisfree/video">Opinion videos</a>
      </div>
      <main><!-- JS-hydrated article list --></main>
    </body></html>`;

    try {
      globalThis.fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.url;
        if (url === "https://daily-news.example/profile/oliverbullough?page=2") {
          return new Response(navOnlyHtml, {
            status: 200,
            headers: { "Content-Type": "text/html" },
          });
        }
        if (url === "https://api.firecrawl.dev/v2/scrape") {
          const body = JSON.parse(String(init?.body || "{}"));
          firecrawlRequests.push(body);
          return Response.json({
            success: true,
            data: {
              markdown: [
                "# Oliver Bullough",
                "",
                "## [How Illicit Capital Shaped Modern Offshore Havens](https://daily-news.example/world/2026/oct/20/how-illicit-capital-shaped-offshore-havens)",
                "Oct 20, 2026 — Deep investigation into offshore legal wrappers.",
                "",
                "## [Why Beneficial Ownership Registers Keep Failing](https://daily-news.example/world/2026/oct/12/why-beneficial-ownership-registers-keep-failing)",
                "Oct 12, 2026 — Tracking shell companies across European registries.",
                "",
                "## [Following Dirty Money Through London Property](https://daily-news.example/world/2026/oct/03/following-dirty-money-through-london-property)",
                "Oct 3, 2026 — How anonymous trusts buy luxury real estate.",
                "",
                "- [US politics](https://daily-news.example/us-news/us-politics)",
                "- [View all Opinion](https://daily-news.example/commentisfree)",
                "",
                "[Next page](https://daily-news.example/profile/oliverbullough?page=3)",
              ].join("\n"),
              links: ["https://daily-news.example/profile/oliverbullough?page=3"],
              metadata: {
                sourceURL: "https://daily-news.example/profile/oliverbullough?page=2",
              },
            },
          });
        }
        return new Response("Not Found", { status: 404 });
      };

      // 1. With Firecrawl configured: nav-only raw HTML must NOT count as success -> falls back to 1-credit Firecrawl!
      const withFc = await fetchIncrementalArchivePage(
        "https://daily-news.example/profile/oliverbullough?page=2",
        {
          authorId: "11111111-2222-5333-8444-555555555555",
          authorName: "Oliver Bullough",
          domain: "daily-news.example",
          isPersonalSite: false,
        },
        { FIRECRAWL_API_KEY: "fc-page2-fallback-key" }
      );

      assert.equal(withFc.method, "firecrawl");
      assert.equal(firecrawlRequests.length, 1, "Must spend exactly 1 Firecrawl scrape credit");
      assert.deepEqual(firecrawlRequests[0].formats, ["markdown", "links"]);
      assert.equal(firecrawlRequests[0].onlyMainContent, true);
      assert.deepEqual(
        withFc.articles.map((a) => a.title),
        [
          "How Illicit Capital Shaped Modern Offshore Havens",
          "Why Beneficial Ownership Registers Keep Failing",
          "Following Dirty Money Through London Property",
        ]
      );
      assert.deepEqual(withFc.discoveredNextUrls, [
        "https://daily-news.example/profile/oliverbullough?page=3",
      ]);

      // 2. Without Firecrawl configured: must NEVER fall back to chrome-inclusive raw HTML or leak nav links!
      const withoutFc = await fetchIncrementalArchivePage(
        "https://daily-news.example/profile/oliverbullough?page=2",
        {
          authorId: "11111111-2222-5333-8444-555555555555",
          authorName: "Oliver Bullough",
          domain: "daily-news.example",
          isPersonalSite: false,
        },
        {}
      );
      assert.equal(withoutFc.method, "html");
      assert.deepEqual(withoutFc.articles, [], "Must return 0 articles instead of injecting navbar junk");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("auto-heals live-observed nav/corporate/academic junk from R2 and immediately advances to unseen archive page when cursor exceeds healed count", async () => {
    const bucket = createMemoryR2();
    const authorId = await computeDeterministicAuthorId({
      domain: "daily-news.example",
      authorName: "Hannah Wohl",
      isPersonalSite: false,
    });
    const nowIso = new Date().toISOString();

    const cleanArticles = Array.from({ length: 18 }, (_, i) =>
      makeSampleArticle(i + 1, {
        title: `Sociological Field Study #${i + 1}: Art Markets and Creativity`,
        url: `https://daily-news.example/culture/2026/nov/${String((i % 27) + 1).padStart(2, "0")}/study-${i + 1}`,
        source_name: "Daily News",
      })
    );
    const livePoisonedEntries = [
      { title: "US politics", url: "https://daily-news.example/us-news/us-politics", published_at: null, summary: null },
      { title: "Midterms 2026", url: "https://daily-news.example/us-news/midterms-2026", published_at: null, summary: null },
      { title: "Climate crisis", url: "https://daily-news.example/environment/climate-crisis", published_at: null, summary: null },
      { title: "Middle East", url: "https://daily-news.example/world/middleeast", published_at: null, summary: null },
      { title: "US immigration", url: "https://daily-news.example/us-news/us-immigration", published_at: null, summary: null },
      { title: "The Filter", url: "https://daily-news.example/thefilter", published_at: null, summary: null },
      { title: "View all Opinion", url: "https://daily-news.example/commentisfree", published_at: null, summary: null },
      { title: "Opinion videos", url: "https://daily-news.example/commentisfree/video", published_at: null, summary: null },
      { title: "Author Events", url: "https://book-publisher.example/landing-page/author-events", published_at: null, summary: null },
      { title: "About Hachette Book Group", url: "https://book-publisher.example/landing-page/about-hachette-book-group", published_at: null, summary: null },
      { title: "Privacy Policy.", url: "https://book-publisher.example/legal-notice", published_at: null, summary: null },
      { title: "Our Leadership", url: "https://book-publisher.example/leadership", published_at: null, summary: null },
      { title: "Code of Ethics", url: "https://book-publisher.example/code-of-ethics", published_at: null, summary: null },
      { title: "Social Movements", url: "https://soc.ucsb.edu/research/social-movements", published_at: null, summary: null },
      { title: "Undergraduate Studies Overview", url: "https://soc.ucsb.edu/undergraduate-studies/overview", published_at: null, summary: null },
      { title: "Prospective Majors", url: "https://soc.ucsb.edu/undergraduate-studies/prospective-majors", published_at: null, summary: null },
      { title: "Change Of Major Procedures", url: "https://soc.ucsb.edu/undergraduate-studies/change-major-procedures", published_at: null, summary: null },
      { title: "Undergraduate Research Opportunities", url: "https://soc.ucsb.edu/undergraduate-studies/undergraduate-research-opportunities", published_at: null, summary: null },
      { title: "Honors Program", url: "https://soc.ucsb.edu/undergraduate-studies/honors-program", published_at: null, summary: null },
      { title: "Conversation Analysis", url: "https://soc.ucsb.edu/research/conversation-analysis", published_at: null, summary: null },
      { title: "Global Studies", url: "https://soc.ucsb.edu/research/global-studies", published_at: null, summary: null },
    ];

    const poisonedRecord = {
      schema_version: 2,
        bibliography_precision_version: 2,
      author_id: authorId,
      domain: "daily-news.example",
      display_name: "Hannah Wohl",
      normalized_name: "hannah wohl",
      is_personal_site: false,
      avatar_source_url: "https://daily-news.example/hannah.jpg",
      avatar_r2_key: null,
      avatar_source: "json_ld_author_image",
      avatar_license: "first_party",
      avatar_attribution: null,
      feed_url: null,
      profile_url: "https://daily-news.example/profile/hannah-wohl",
      rsshub_route: null,
      bio: "Sociologist studying art markets.",
      same_as: [],
      articles: [...cleanArticles, ...livePoisonedEntries],
      article_count: cleanArticles.length + livePoisonedEntries.length,
      fetched_page_urls: ["https://daily-news.example/profile/hannah-wohl"],
      next_archive_urls: ["https://daily-news.example/profile/hannah-wohl?page=2"],
      source: "json_ld_author_image",
      enrichment_layer: "firecrawl",
      enrichment_status: "completed",
      identity_conflict: false,
      cached_at: nowIso,
      updated_at: nowIso,
    };

    const healRes = healAuthorRegistryRecord(poisonedRecord);
    assert.equal(healRes.droppedCount, livePoisonedEntries.length);
    assert.equal(healRes.record.articles.length, 18);
    assert.equal(healRes.record.article_count, 18);

    await bucket.put(authorRegistryByIdKey(authorId), JSON.stringify(poisonedRecord));

    const fetchedPages = [];
    const resp = await handleAuthorArticlesPage(
      new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=18&limit=20&kind=all`),
      authorId,
      undefined,
      { CONTENT_BUCKET: bucket },
      {
        pageFetcher: async (pageUrl) => {
          fetchedPages.push(pageUrl);
          return {
            pageUrl,
            finalUrl: pageUrl,
            articles: [
              {
                title: "How Collectors Decide What Counts as Contemporary Art",
                url: "https://daily-news.example/culture/2026/oct/10/how-collectors-decide-contemporary-art",
                published_at: "2026-10-10T00:00:00Z",
                source_domain: "daily-news.example",
                source_name: "Daily News",
                content_kind: "article",
              },
              {
                title: "US politics",
                url: "https://daily-news.example/us-news/us-politics",
                published_at: null,
                summary: null,
              },
            ],
            discoveredNextUrls: [],
            method: "firecrawl",
          };
        },
      }
    );

    assert.equal(resp.status, 200);
    const data = await resp.json();
    assert.deepEqual(fetchedPages, ["https://daily-news.example/profile/hannah-wohl?page=2"]);
    assert.equal(data.fetched_new_count, 1);
    assert.equal(data.returned_count, 1);
    assert.equal(data.article_count, 19);
    assert.equal(data.articles[0].title, "How Collectors Decide What Counts as Contemporary Art");
  });

  it("shallow-first + rich-second rows converge to full unioned byline list", async () => {
    const shallow = [
      {
        title: "The Trick No. 2",
        url: "https://constancegrady.substack.com/p/the-trick-no-2",
        source_domain: "constancegrady.substack.com",
        content_kind: "newsletter",
        published_at: "2024-01-01T00:00:00.000Z",
      },
    ];
    const rich = [
      {
        title: "The Trick No. 2",
        url: "https://constancegrady.substack.com/p/the-trick-no-2",
        source_domain: "constancegrady.substack.com",
        content_kind: "newsletter",
        published_at: "2024-01-01T00:00:00.000Z",
        byline_authors: ["Constance Grady", "Coauthor One"],
      },
    ];
    const forward = await deduplicateAndMergeArticles(shallow, rich);
    assert.deepEqual(forward.merged[0].byline_authors, ["Constance Grady", "Coauthor One"]);
    // reverse order must converge identically — merge precedence must not be order-dependent
    const reverse = await deduplicateAndMergeArticles(rich, shallow);
    assert.deepEqual(reverse.merged[0].byline_authors, ["Constance Grady", "Coauthor One"]);
    // epoch dates never survive when either side carries a real timestamp
    const epochy = [{ ...shallow[0], published_at: "1970-01-01T00:00:00.000Z" }];
    const dated = await deduplicateAndMergeArticles(epochy, rich);
    assert.equal(dated.merged[0].published_at, "2024-01-01T00:00:00.000Z");
    // neither side valid -> cleared, not epoch
    const bothBad = await deduplicateAndMergeArticles(epochy, [{ ...rich[0], published_at: null }]);
    assert.equal(bothBad.merged[0].published_at, null);
  });
});


function numericXArchive(t, domain, id) {
  const env = { CONTENT_BUCKET: createMemoryR2() };
  const primary = domain === "x.com";
  const user = { id, name: "Taylor Reed", screen_name: "taylorreed" };
  const profileUrl = "https://x.com/" + user.screen_name;
  const request = new URL("https://api.readerpod.app/v1/authors/resolve");
  request.search = new URLSearchParams({ domain, author: user.name, refresh: "1" });
  if (primary) request.searchParams.set("handle", user.screen_name);
  const archive = { total: 2 };
  t.mock.method(globalThis, "fetch", async input => {
    const url = new URL(input);
    if (url.href === "https://taylorreed.example/") {
      const person = { "@type": "Person", name: user.name, sameAs: [profileUrl] };
      return new Response(`<title>Taylor Reed</title><script type="application/ld+json">${JSON.stringify(person)}</script>`,
        { headers: { "Content-Type": "text/html" } });
    }
    if (url.href === "https://api.fxtwitter.com/" + user.screen_name) return Response.json({ code: 200, user });
    if (url.href === profileUrl && (!primary || archive.total !== null)) {
      // The profile embeds an escaped JSON string. On a missing profile, only the user lookup supplies the UID.
      return Response.json(JSON.stringify({ screen_name: user.screen_name, rest_id: String(id), user_seed_tweet_count: archive.total }));
    }
    if (url.pathname === `/2/profile/id:${id}/articles`) {
      return archive.page(url.searchParams.get("cursor"));
    }
    return new Response(null, { status: 404 });
  });
  const row = n => ({
    id: "190000000000000010" + n, author: user, created_at: `2025-05-0${n}T00:00:00.000Z`,
    article: { id: "180000000000000010" + n, title: "Field report number " + n, created_at: "1970-01-01T00:00:00Z" },
  });
  return { env, request, row, archive, primary, user };
}

for (const [domain, id] of [["x.com", 42], ["x.com", "1800570811974912006"], ["taylorreed.example", 42]]) {
  it(`numeric X archives recover missing totals and dates from ${domain} for UID ${id}`, async t => {
    const { env, request, row, archive, primary, user } = numericXArchive(t, domain, id);
    const first = row(1), second = row(2), outsider = { ...row(3), author: { ...user, id: "99" } };
    let authorId;
    for (const [reported, rows, failure] of [
      [null, [outsider, first], "official_total_unavailable"],
      [2, [{ ...second, created_at: null }, first], "hydration_incomplete"],
      [2, [first, second, outsider], "none"],
      [2, [second, first, first], "none"],
    ]) {
      archive.total = reported;
      let resumed;
      archive.page = cursor => {
        resumed = cursor;
        return Response.json({ results: rows });
      };
      const response = await handleAuthorResolve(new Request(request), undefined, env);
      assert.equal(response.status, 200);
      const payload = await response.json();
      authorId ??= payload.author_id;
      assert.equal(payload.author_id, authorId);
      const { record } = await lookupAuthorRegistry(env, { authorId });
      const edge = record.cross_platform_evidence.find(e => e.publisher_domain === "x.com");
      const complete = failure === "none";
      assert.equal(edge.x_user_id, String(id));
      assert.equal(edge.recall_official_total ?? null, reported);
      assert.equal(edge.recall_failure, failure);
      assert.equal(edge.recall_exhausted, complete);
      if (primary) assert.equal(record.x_articles_enumeration_complete, complete);
      assert.equal(record.bibliography_exhausted, primary && complete);
      assert.equal(record.enrichment_status, primary && complete ? "completed" : "partial");
      const expected = complete ? [first, second] : [first];
      assert.equal(edge.recall_work_count, expected.length);
      assert.deepEqual(record.articles.map(a => [a.x_article_id, a.x_source_post_id, a.published_at, a.x_article_verified]).sort(),
        expected.map(r => [r.article.id, r.id, r.created_at, true]));
      if (primary && failure === "hydration_incomplete") {
        // The end of a resumed walk still cannot close an archive with an undated work.
        const token = `x-articles://id:${id}/articles?cursor=tail%2B%3D`;
        await saveAuthorRegistryRecord(env, { ...record, next_archive_urls: [token] });
        const page = new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=1`);
        assert.equal((await handleAuthorArticlesPage(page, authorId, undefined, env)).status, 200);
        assert.equal(resumed, "tail+=");
        const after = (await lookupAuthorRegistry(env, { authorId })).record;
        assert.equal(after.x_articles_enumeration_complete, false);
        assert.deepEqual(after.articles.map(a => a.x_article_id), [first.article.id]);
      }
    }
  });
}

for (const [id, tail] of [[42, "tail+="], ["1800570811974912006", "next/页"]]) {
  it(`numeric X refresh resumes the failed page and closes on the union for UID ${id}`, async t => {
    const { env, request, row, archive } = numericXArchive(t, "x.com", id);
    let authorId;
    for (const retry of [false, true]) {
      const cursors = [];
      archive.page = cursor => {
        cursors.push(cursor);
        if (!retry && cursor === null) return Response.json({ results: [row(1)], cursor: { bottom: tail } });
        if (retry && cursor === tail) return Response.json({ results: [row(2)] });
        return new Response(null, { status: 503 });
      };
      const response = await handleAuthorResolve(new Request(request), undefined, env);
      assert.equal(response.status, 200);
      const payload = await response.json();
      authorId ??= payload.author_id;
      assert.equal(payload.author_id, authorId);
      assert.deepEqual(cursors, retry ? [tail] : [null, tail]);
      const { record } = await lookupAuthorRegistry(env, { authorId });
      const token = `x-articles://id:${id}/articles?cursor=${encodeURIComponent(tail)}`;
      assert.deepEqual(record.next_archive_urls, retry ? [] : [token]);
      assert.deepEqual(record.articles.map(a => a.x_article_id).sort(), (retry ? [1, 2] : [1]).map(n => row(n).article.id));
      assert.equal(record.x_articles_enumeration_complete, retry);
      assert.equal(record.bibliography_exhausted, retry);
    }
  });
}

describe("structured x-articles continuation token — bottom-scroll inline consumption", () => {
  it("seeded 12/17 + valid cursor token resumes inline: rows merge, token drains, never same-cursor empty page", async () => {
    const bucket = createMemoryR2();
    const nowIso = new Date().toISOString();
    const authorId = await computeDeterministicAuthorId({ domain: "x.com", authorName: "GitHub", handle: "github" });
    // Seed 12 already-verified X articles (entity ids a1..a12) + exact continuation token.
    const cached = [];
    for (let i = 1; i <= 12; i++) {
      cached.push({
        title: `Article ${i}`,
        url: `https://x.com/github/article/${1000 + i}`,
        published_at: "2025-06-01T00:00:00.000Z",
        byline_authors: ["GitHub"],
        content_kind: "x_article",
        source_domain: "x.com",
        source_name: "X",
        x_article_id: `9000000000000${100 + i}`,
        x_source_post_id: `${1000 + i}`,
        x_article_verified: true,
      });
    }
    const token = "x-articles://id:13334762/articles?cursor=CURSOR_BOTTOM_A";
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        author_id: authorId,
        domain: "x.com",
        display_name: "GitHub",
        handle: "github",
        is_personal_site: false,
        profile_url: "https://x.com/github",
        same_as: [],
        articles: cached,
        article_count: cached.length,
        fetched_page_urls: [],
        next_archive_urls: [token],
        source: "x_profile",
        enrichment_layer: "native_signals",
        enrichment_status: "partial",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = String(input);
        // x.com SSR profile: embeds rest_id + user_seed_tweet_count=17
        if (url.startsWith("https://x.com/github")) {
          const ssr = '\\"screen_name\\":\\"github\\"' + "x".repeat(100) + '\\"rest_id\\":\\"13334762\\"' + "x".repeat(100) + '\\"user_seed_tweet_count\\":17';
          return new Response(ssr, { status: 200, headers: { "content-type": "text/html" } });
        }
        // FxTwitter articles endpoint: tail page returns the remaining 5 rows then null cursor
        if (url.includes("/profile/id:13334762/articles")) {
          if (!url.includes("cursor=CURSOR_BOTTOM_A")) {
            return new Response(JSON.stringify({ code: 200, results: [], cursor: {} }), { status: 200 });
          }
          const results = [];
          for (let i = 13; i <= 17; i++) {
            results.push({
              id: `${1000 + i}`,
              created_at: "Tue Jul 01 12:00:00 +0000 2025",
              author: { id: "13334762", screen_name: "github" },
              url: `https://x.com/github/status/${1000 + i}`,
              article: { id: `9000000000000${100 + i}`, title: `Article ${i}`, created_at: `2025-07-0${i - 12}T00:00:00.000Z` },
            });
          }
          return new Response(JSON.stringify({ code: 200, results, cursor: {} }), { status: 200 });
        }
        throw new Error(`unexpected fetch: ${url}`);
      };

      // Bottom-scroll past the cached frontier: cursor=12 with only 12 cached rows.
      const resp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=12&limit=20&kind=all`),
        authorId,
        undefined,
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(resp.status, 200);
      const page = await resp.json();
      // Inline consumption merged the tail rows: the page must serve them, never an
      // empty same-cursor loop.
      assert.ok(page.articles.length > 0, "inline consumption must produce rows, not an empty page");
      assert.notEqual(page.next_cursor, "12", "must never echo the same numeric cursor on this path");

      // Persisted record: 17 rows total, token drained, positive closure durable.
      const stored = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      assert.equal(stored.record.articles.length, 17);
      assert.deepEqual(stored.record.next_archive_urls, [], "terminal proof must drain the token");
      assert.equal(stored.record.x_articles_enumeration_complete, true, "positive closure must persist on the record");

      // Terminal durability: the follow-up request past the frontier must never overwrite
      // the closure state back to false nor erase the catalog.
      const terminalResp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=17&limit=20&kind=all`),
        authorId,
        undefined,
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(terminalResp.status, 200);
      const terminalPage = await terminalResp.json();
      assert.notEqual(terminalPage.next_cursor, "17", "never echoes the same numeric cursor");
      const storedAfter = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      assert.equal(storedAfter.record.x_articles_enumeration_complete, true, "closure is monotonic — later probes never unprove it");
      assert.equal(storedAfter.record.articles.length, 17, "continuation passes never erase the catalog");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("transient failure without cursor advancement keeps the token and emits v2 retry cursor", async () => {
    const bucket = createMemoryR2();
    const nowIso = new Date().toISOString();
    const authorId = await computeDeterministicAuthorId({ domain: "x.com", authorName: "GitHub", handle: "github" });
    const cached = [];
    for (let i = 1; i <= 12; i++) {
      cached.push({
        title: `Article ${i}`,
        url: `https://x.com/github/article/${1000 + i}`,
        published_at: "2025-06-01T00:00:00.000Z",
        byline_authors: ["GitHub"],
        content_kind: "x_article",
        source_domain: "x.com",
        source_name: "X",
        x_article_id: `9000000000000${100 + i}`,
        x_source_post_id: `${1000 + i}`,
        x_article_verified: true,
      });
    }
    const token = "x-articles://id:13334762/articles?cursor=CURSOR_BOTTOM_A";
    await saveAuthorRegistryRecord(
      { CONTENT_BUCKET: bucket },
      {
        author_id: authorId,
        domain: "x.com",
        display_name: "GitHub",
        handle: "github",
        is_personal_site: false,
        profile_url: "https://x.com/github",
        same_as: [],
        articles: cached,
        article_count: cached.length,
        fetched_page_urls: [],
        next_archive_urls: [token],
        source: "x_profile",
        enrichment_layer: "native_signals",
        enrichment_status: "partial",
        identity_conflict: false,
        cached_at: nowIso,
        updated_at: nowIso,
      }
    );

    const originalFetch = globalThis.fetch;
    try {
      globalThis.fetch = async (input) => {
        const url = String(input);
        if (url.startsWith("https://x.com/github")) {
          return new Response('\\"screen_name\\":\\"github\\"x\\"rest_id\\":\\"13334762\\"x\\"user_seed_tweet_count\\":17', { status: 200 });
        }
        if (url.includes("/profile/id:13334762/articles")) {
          return new Response("upstream meltdown", { status: 500 });
        }
        throw new Error(`unexpected fetch: ${url}`);
      };

      const resp = await handleAuthorArticlesPage(
        new Request(`https://api.readerpod.app/v1/authors/${authorId}/articles?cursor=12&limit=20&kind=all`),
        authorId,
        undefined,
        { CONTENT_BUCKET: bucket }
      );
      assert.equal(resp.status, 200);
      const page = await resp.json();
      // Deadlock invariant: never the same numeric cursor on an empty page — the v2
      // watermark retry cursor carries the continuation instead.
      assert.notEqual(page.next_cursor, "12");
      if (page.articles.length === 0) {
        assert.ok(String(page.next_cursor || "").startsWith("v2:"), `expected v2 retry cursor, got ${page.next_cursor}`);
      }
      const stored = await lookupAuthorRegistry({ CONTENT_BUCKET: bucket }, { authorId });
      assert.ok(
        stored.record.next_archive_urls.includes(token),
        "transient failure without advancement must KEEP the original token"
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});

it("uses the canonical bibliography for both pagination and Django after a save-time merge", async (t) => {
  const bucket = createMemoryR2();
  const ctx = createWaitUntilCtx();
  const env = { CONTENT_BUCKET: bucket, BACKEND_ORIGIN: "https://django-sync.internal", WORKER_SHARED_SECRET: "test-only" };
  const now = new Date().toISOString();
  const record = (author_id, domain, index) => ({
    schema_version: 2, author_id, domain, display_name: "Ada Writer", normalized_name: "ada writer",
    is_personal_site: false, same_as: ["https://x.com/ada_writer"], source_feeds: [],
    articles: [makeSampleArticle(index)], article_count: 1, fetched_page_urls: [], next_archive_urls: [],
    cached_at: now, updated_at: now, enrichment_status: "partial",
  });
  const winner = record("aaaaaaaa-1111-2222-3333-000000000000", "writer.example", 1);
  const incoming = record("bbbbbbbb-1111-2222-3333-000000000000", "outlet-a.example", 2);
  incoming.next_archive_urls = ["https://outlet-a.example/author/ada-writer?page=2"];
  await bucket.put(authorRegistryByIdKey(incoming.author_id), JSON.stringify(incoming));
  const upserts = [];
  t.mock.method(globalThis, "fetch", async (url, init) => {
    if (String(url) === "https://django-sync.internal/v1/authors/upsert") {
      upserts.push(JSON.parse(init.body));
      return Response.json({ ok: true });
    }
    return new Response(null, { status: 404 });
  });
  const response = await handleAuthorArticlesPage(
    new Request("https://api.readerpod.app/v1/authors/" + incoming.author_id + "/articles?cursor=1&limit=1&kind=all"),
    incoming.author_id, ctx, env, {
      pageFetcher: async () => {
        await saveAuthorRegistryRecord(env, winner);
        return { articles: [makeSampleArticle(3)], discoveredNextUrls: [], method: "html" };
      },
    });
  await ctx.flush();
  const page = await response.json();
  const saved = await (await bucket.get(authorRegistryByIdKey(winner.author_id))).json();
  assert.equal(page.author_id, winner.author_id);
  assert.equal(page.article_count, 3);
  assert.equal(page.works_snapshot_hash, saved.works_snapshot_hash);
  assert.equal(page.articles[0].url, winner.articles[0].url);
  assert.equal(page.next_cursor, "2");
  assert.equal(upserts.length, 1);
  assert.equal(upserts[0].author_id, winner.author_id);
  assert.deepEqual(upserts[0].articles.map(a => a.url), saved.articles.map(a => a.url));
});

it("keeps the read position when a verified X status is upgraded to an article URL", async () => {
  const bucket = createMemoryR2();
  const env = { CONTENT_BUCKET: bucket };
  const id = "cccccccc-1111-2222-3333-000000000000";
  const now = new Date().toISOString();
  const post = "1900000000000000123";
  const work = makeSampleArticle(1, {
    url: "https://x.com/ada_writer/status/" + post, content_kind: "x_article",
    x_article_verified: true, x_source_post_id: post, x_article_id: "1900000000000000456",
  });
  const upgraded = { ...work, url: "https://x.com/ada_writer/article/" + post };
  const fresh = makeSampleArticle(2);
  await saveAuthorRegistryRecord(env, {
    schema_version: 2, author_id: id, domain: "outlet-a.example", display_name: "Ada Writer",
    normalized_name: "ada writer", same_as: ["https://x.com/ada_writer"], is_personal_site: false,
    articles: [work], article_count: 1, fetched_page_urls: [],
    next_archive_urls: ["https://outlet-a.example/author/ada-writer?page=2"],
    cached_at: now, updated_at: now, enrichment_status: "partial",
  });
  const response = await handleAuthorArticlesPage(
    new Request("https://api.readerpod.app/v1/authors/" + id + "/articles?cursor=1&limit=1&kind=all"),
    id, undefined, env, {
      pageFetcher: async pageUrl => ({
        pageUrl, finalUrl: pageUrl, articles: [fresh, upgraded], discoveredNextUrls: [], method: "custom_hook",
      }),
    });
  const page = await response.json();
  const saved = await (await bucket.get(authorRegistryByIdKey(id))).json();
  assert.deepEqual(saved.articles.map(a => a.url), [upgraded.url, fresh.url]);
  assert.deepEqual(page.articles.map(a => a.url), [fresh.url]);
});
