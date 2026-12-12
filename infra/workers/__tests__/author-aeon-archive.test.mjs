import assert from "node:assert/strict";
import { test } from "node:test";
import { walkAeonAuthorArchive } from "../author-aeon-archive.ts";

function graphqlMock(pages, { failStatus } = {}) {
  const calls = [];
  return {
    calls,
    async fetch(url, init) {
      calls.push({ url, body: JSON.parse(init?.body ?? "{}") });
      if (failStatus) return { ok: false, status: failStatus, async text() { return ""; } };
      const after = calls[calls.length - 1].body.variables.afterCursor ?? null;
      const page = pages.find((p) => p.after === after) ?? { nodes: [], hasNextPage: false, endCursor: null };
      return {
        ok: true,
        status: 200,
        async text() {
          return JSON.stringify({
            data: {
              author: {
                authoredArticles: {
                  nodes: page.nodes,
                  pageInfo: { hasNextPage: page.hasNextPage, endCursor: page.endCursor },
                },
              },
            },
          });
        },
      };
    },
  };
}

test("aeon graphql walker: authored-only cursor chain exhausts multi-page archives", async () => {
  const mock = graphqlMock([
    {
      after: null,
      nodes: [
        { slug: "essay-one", title: "Essay One", type: "essay", publishedAt: "2020-01-01T00:00:00Z" },
        { slug: "idea-one", title: "Idea One", type: "idea", publishedAt: "2020-02-01T00:00:00Z" },
        // video rows are not bibliography text and must be dropped
        { slug: "video-one", title: "Video One", type: "video", publishedAt: "2020-03-01T00:00:00Z" },
      ],
      hasNextPage: true,
      endCursor: "cursor-1",
    },
    {
      after: "cursor-1",
      nodes: [
        { slug: "essay-two", title: "Essay Two", type: "essay", publishedAt: "2019-01-01T00:00:00Z" },
      ],
      hasNextPage: false,
      endCursor: "cursor-2",
    },
  ]);
  const auditRows = [];
  const walk = await walkAeonAuthorArchive({
    authorSlug: "test-author",
    authorDisplayName: "Test Author",
    fetchImpl: mock.fetch,
    auditRows,
  });
  assert.equal(walk.exhausted, true);
  assert.equal(walk.failure, null);
  assert.equal(walk.works.length, 3);
  assert.deepEqual(
    walk.works.map((w) => w.url),
    [
      "https://aeon.co/essays/essay-one",
      "https://aeon.co/ideas/idea-one",
      "https://aeon.co/essays/essay-two",
    ]
  );
  assert.equal(mock.calls.length, 2, "cursor chain must advance exactly to exhaustion");
  assert.equal(mock.calls[1].body.variables.afterCursor, "cursor-1");
  assert.equal(auditRows.length, 3);
  assert.ok(auditRows.every((r) => r.counted === true), "authoredArticles rows are author-exact by construction");
});

test("aeon graphql walker: edited-article domination cannot pollute authored bibliography", async () => {
  // The SSR profile page surface conflated 61 edited rows with 4 authored rows.
  // The GraphQL authoredArticles field returns ONLY authored works.
  const mock = graphqlMock([
    {
      after: null,
      nodes: [
        { slug: "authored-essay", title: "Authored", type: "essay", publishedAt: "2016-06-07T10:00:16Z" },
      ],
      hasNextPage: false,
      endCursor: "NA",
    },
  ]);
  const walk = await walkAeonAuthorArchive({
    authorSlug: "nigel-warburton",
    authorDisplayName: "Nigel Warburton",
    fetchImpl: mock.fetch,
  });
  assert.equal(walk.works.length, 1);
  assert.equal(walk.exhausted, true);
});

test("aeon graphql walker: cursor not advancing is retryable-incomplete, never exhausted", async () => {
  const mock = graphqlMock([
    {
      after: null,
      nodes: [{ slug: "essay-one", title: "E", type: "essay", publishedAt: null }],
      hasNextPage: true,
      endCursor: "same-cursor",
    },
    {
      after: "same-cursor",
      nodes: [{ slug: "essay-one", title: "E", type: "essay", publishedAt: null }],
      hasNextPage: true,
      endCursor: "same-cursor",
    },
  ]);
  const walk = await walkAeonAuthorArchive({
    authorSlug: "test-author",
    authorDisplayName: "Test Author",
    fetchImpl: mock.fetch,
  });
  assert.equal(walk.exhausted, false);
  assert.equal(walk.failure, "cursor_not_advancing");
});

test("aeon graphql walker: http failure is explicit retryable failure", async () => {
  const mock = graphqlMock([], { failStatus: 429 });
  const walk = await walkAeonAuthorArchive({
    authorSlug: "test-author",
    authorDisplayName: "Test Author",
    fetchImpl: mock.fetch,
  });
  assert.equal(walk.exhausted, false);
  assert.equal(walk.failure, "http_429");
});

test("aeon graphql walker: null author means author_not_found", async () => {
  const walk = await walkAeonAuthorArchive({
    authorSlug: "nobody",
    authorDisplayName: "Nobody",
    fetchImpl: async () => ({
      ok: true,
      status: 200,
      async text() { return JSON.stringify({ data: { author: null } }); },
    }),
  });
  assert.equal(walk.exhausted, false);
  assert.equal(walk.failure, "author_not_found");
});
