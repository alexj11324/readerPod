import assert from "node:assert/strict";
import test from "node:test";
import { walkAeonAuthorArchive } from "../author-aeon-archive.ts";
import { walkAthleticAuthorArchive } from "../author-athletic-archive.ts";
import { walkAtlanticAuthorArchive, walkPublisherDeepArchive } from "../author-atlantic-archive.ts";
import { walkNewYorkerContributorArchive } from "../author-newyorker-archive.ts";
import { walkVoxAuthorArchive } from "../author-vox-archive.ts";

const writer = "Taylor Reed";
const options = { authorSlug: "taylor-reed", authorDisplayName: writer, authorFeedId: 77, contributorPath: "/contributors/taylor-reed" };
const title = "Field reporting from an alpine lake";
const nextData = pageProps => '<script id="__NEXT_DATA__" type="application/json">' +
  JSON.stringify({ props: { pageProps } }) + "</script>";
const aeon = pageInfo => ({ data: { author: { authoredArticles: {
  nodes: [{ slug: "alpine-lake", type: "essay", title }], pageInfo,
} } } });
const atlantic = pageInfo => nextData({ urqlState: { records: { data: { author: { river: {
  edges: [
    { node: { title, url: "/archive/2026/04/alpine-lake/123/", authors: [{ displayName: writer }], __typename: "MagazineArticle" } },
    { node: { title, url: "/video/other", authors: [{ displayName: writer }], __typename: "VideoArticle" } },
  ], pageInfo,
} } } } } });
const athletic = pageInfo => ({ data: { feedMulligan: {
  layouts: [{ contents: [{ __typename: "ArticleConsumable", title, permalink: "/athletic/111/2026/04/12/lake",
    author: { first_name: "Taylor", last_name: "Reed" } }] }], pageInfo,
} } });
const vox = (pageInfo, page = 1) => nextData({ hydration: { responses: [{ data: { node: { posts: {
  nodes: [
    { title, permalink: "https://www.vox.com/essay/" + page, authors: [{ name: "Ari Lee" }, { name: writer }], resourceType: "post" },
    { title, permalink: "https://www.vox.com/video/" + page, authors: [{ name: writer }], resourceType: "video" },
  ], pageInfo,
} } } }] } });
const newYorker = recentWork => "<script>window.__PRELOADED_STATE__ = " +
  JSON.stringify({ transformed: { recentWork } }) + ";</script>";
const response = body => typeof body === "number" ? new Response(null, { status: body })
  : typeof body === "string" ? new Response(body) : Response.json(body);

for (const [name, walk, page] of [
  ["Aeon", walkAeonAuthorArchive, aeon], ["Atlantic", walkAtlanticAuthorArchive, atlantic],
  ["Athletic", walkAthleticAuthorArchive, athletic], ["Vox", walkVoxAuthorArchive, vox],
]) {
  test(name + " keeps readable works but only a boolean end marker closes the archive", async () => {
    for (const info of [{ hasNextPage: false }, undefined, {}, { hasNextPage: null }, { hasNextPage: "false" }]) {
      const result = await walk({ ...options, fetchImpl: async () => response(page(info)) });
      assert.deepEqual(result.works.map(w => w.title), [title], name + " " + JSON.stringify(info));
      assert.equal(result.exhausted, info?.hasNextPage === false, name + " " + JSON.stringify(info));
      if (!result.exhausted) assert.ok(result.failure && result.failure !== "none");
    }
  });
}

test("an absent first page or missing item list is never an empty archive", async () => {
  for (const [walk, malformed] of [
    [walkAeonAuthorArchive, { data: { author: { authoredArticles: { pageInfo: { hasNextPage: false } } } } }],
    [walkAtlanticAuthorArchive, "<html><title>Try later</title></html>"],
    [walkAthleticAuthorArchive, { data: { feedMulligan: { pageInfo: { hasNextPage: false } } } }],
    [walkVoxAuthorArchive, nextData({})],
    [walkNewYorkerContributorArchive, newYorker({ total: 0, nextPage: null })],
  ]) {
    for (const value of [404, 410, 503, malformed]) {
      const result = await walk({ ...options, fetchImpl: async () => response(value) });
      assert.equal(result.exhausted, false, walk.name + " " + JSON.stringify(value));
      assert.equal(result.works.length, 0);
    }
  }
});

test("Vox never claims a missing middle page or a contradictory last page was the end", async () => {
  for (const stop of [2, 3, 5]) {
    for (const missing of [404, 410, 503, nextData({}), "maintenance"]) {
      let n = 0;
      const result = await walkVoxAuthorArchive({ ...options, fetchImpl: async () =>
        response(++n === stop ? missing : vox({ totalPages: 7, hasNextPage: true }, n)) });
      assert.equal(result.exhausted, false, String(missing));
      assert.equal(result.lastPage, stop - 1);
      assert.equal(result.works.length, stop - 1);
      assert.equal(result.fetchedPageUrls.length, stop - 1);
    }
  }
  for (const info of [{ totalPages: 4, hasNextPage: false }, { totalPages: 1, hasNextPage: true }]) {
    const result = await walkVoxAuthorArchive({ ...options, fetchImpl: async () => response(vox(info)) });
    assert.equal(result.exhausted, false);
    assert.equal(result.works.length, 1);
  }
});

test("an interrupted Vox walk resumes at the first unfinished page with only actual fetch receipts", async t => {
  const requests = [];
  const root = "https://www.vox.com/authors/taylor-reed";
  let stop;
  t.mock.method(globalThis, "fetch", async url => {
    requests.push(url);
    const page = Number(/archives\/(\d+)$/.exec(url)?.[1] ?? 1);
    return response(page === stop ? 503 : vox({ totalPages: 5, hasNextPage: page < 5 }, page));
  });
  const walk = resumeCursor => walkPublisherDeepArchive({
    publisherDomain: "vox.com", archiveUrl: root, authorDisplayName: writer, resumeCursor,
  });
  for (const page of [2, 3, 5]) {
    stop = page;
    const partial = await walk(null);
    assert.equal(partial.exhausted, false);
    const unavailable = await walk(partial.lastCursor);
    assert.deepEqual(unavailable.fetchedArchivePageUrls, []);
    assert.equal(unavailable.lastCursor, partial.lastCursor);
    stop = null;
    requests.length = 0;
    const resumed = await walk(partial.lastCursor);
    assert.equal(resumed.exhausted, true);
    assert.equal(requests[0], root + "/archives/" + page);
    assert.deepEqual(resumed.fetchedArchivePageUrls, requests);
    assert.deepEqual([...partial.works, ...resumed.works].map(w => w.url),
      [1, 2, 3, 4, 5].map(i => "https://www.vox.com/essay/" + i));
  }
});

test("New Yorker reconciles the official work count even after a missing page", async () => {
  for (const total of [1, 2, 9]) {
    for (const terminal of [404, 410, null]) {
      let n = 0;
      const body = newYorker({ total, items: [{ url: "/magazine/essay", dangerousHed: "<i>Lake</i>" }],
        nextPage: terminal ? "/archive/page/2" : null });
      const result = await walkNewYorkerContributorArchive({ ...options, fetchImpl: async () =>
        response(++n === 1 ? body : terminal) });
      assert.equal(result.exhausted, total === 1, String([total, terminal]));
      assert.deepEqual(result.works.map(w => [w.url, w.title]), [["https://www.newyorker.com/magazine/essay", "Lake"]]);
    }
  }
});

test("a cursor cycle stops before requesting a previously read page", async () => {
  for (const length of [1, 2, 5]) {
    for (const walk of [walkNewYorkerContributorArchive, walkAeonAuthorArchive]) {
      let n = 0;
      const result = await walk({ ...options, fetchImpl: async () => {
        const next = "page-" + (n++ % length);
        return response(walk === walkAeonAuthorArchive ? aeon({ hasNextPage: true, endCursor: next })
          : newYorker({ total: 3, items: [{ url: "/essay", dangerousHed: title }], nextPage: "/" + next }));
      } });
      assert.equal(result.exhausted, false);
      assert.equal(result.works.length, 1);
      assert.equal(n, length + 1, walk.name);
    }
  }
});

test("Aeon keeps the usable cursor across a failed request and resumes without replaying page one", async t => {
  const cursors = [];
  let interrupt = true;
  t.mock.method(globalThis, "fetch", async (_, init) => {
    const cursor = JSON.parse(init.body).variables.afterCursor;
    cursors.push(cursor);
    if (cursor && interrupt) return response(503);
    const body = aeon({ hasNextPage: !cursor, endCursor: "next+" });
    if (cursor) body.data.author.authoredArticles.nodes[0].slug = "second";
    return response(body);
  });
  const run = resumeCursor => walkPublisherDeepArchive({
    publisherDomain: "aeon.co", archiveUrl: "https://aeon.co/users/taylor-reed", authorDisplayName: writer, resumeCursor,
  });
  const first = await run(null);
  assert.equal(first.exhausted, false);
  assert.equal(first.lastCursor, "next+");
  interrupt = false;
  const rest = await run(first.lastCursor);
  assert.equal(rest.exhausted, true);
  assert.equal(rest.lastCursor, null);
  assert.deepEqual(cursors, [null, "next+", "next+"]);
  assert.equal(new Set([...first.works, ...rest.works].map(w => w.url)).size, 2);
});

test("Athletic resumes exactly at the interrupted zero-based page", async t => {
  let interrupt = true;
  const pages = [];
  t.mock.method(globalThis, "fetch", async (_, init) => {
    if (!init?.body) return response('{"author":{"id":77}}');
    const page = JSON.parse(init.body).variables.page;
    pages.push(page);
    if (page === 2 && interrupt) return response(503);
    const body = athletic({ hasNextPage: page < 3, totalCount: 4 });
    body.data.feedMulligan.layouts[0].contents[0].permalink += "-" + page;
    return response(body);
  });
  const run = resumeCursor => walkPublisherDeepArchive({
    publisherDomain: "theathletic.com", archiveUrl: "https://theathletic.com/author/taylor-reed",
    authorDisplayName: writer, resumeCursor,
  });
  const first = await run(null);
  assert.equal(first.exhausted, false);
  interrupt = false;
  const rest = await run(first.lastCursor);
  assert.equal(rest.exhausted, true);
  assert.deepEqual(pages, [0, 1, 2, 2, 3]);
  assert.equal(first.works.length + rest.works.length, 4);
});

test("Atlantic preserves the last good cursor across unreadable pages and detects a loop", async t => {
  let mode;
  const calls = [];
  t.mock.method(globalThis, "fetch", async (_, init) => {
    if (!init?.body) return response(authorProfile);
    const cursor = JSON.parse(init.body).variables.after;
    calls.push(cursor);
    if (mode === "interrupted") return response(503);
    const pageInfo = mode === "loop" ? { hasNextPage: true, endCursor: cursor } : { hasNextPage: false };
    const river = { edges: [{ node: {
      title: "", url: "/archive/2026/04/the-north-shore/989/", __typename: "BlogArticle", authors: [{ displayName: writer }],
    } }], pageInfo };
    return response({ data: { author: { river } } });
  });
  const authorProfile = atlantic({ hasNextPage: true, endCursor: "next" }) +
    ' GRAPHQL_API_URL:"https://journal.example/query" GRAPHQL_API_KEY:"fixtureonly"';
  const run = resumeCursor => walkPublisherDeepArchive({
    publisherDomain: "theatlantic.com", archiveUrl: "https://www.theatlantic.com/author/taylor-reed/",
    authorDisplayName: writer, resumeCursor,
  });
  mode = "interrupted";
  const first = await run(null);
  assert.equal(first.lastCursor, "next");
  assert.equal(first.works.length, 1);
  mode = "loop";
  const loop = await run(first.lastCursor);
  assert.equal(loop.exhausted, false);
  assert.equal(loop.lastCursor, "next");
  mode = "ok";
  const last = await run(loop.lastCursor);
  assert.equal(last.exhausted, true);
  assert.equal(last.lastCursor, null);
  assert.deepEqual(last.works.map(row => row.title), ["the north shore"]);
  assert.deepEqual(calls, ["next", "next", "next"]);
});

test("a missing page after a resume is retryable and cannot erase an earlier receipt", async () => {
  for (const startPage of [2, 3, 12]) {
    for (const status of [404, 410, 503]) {
      const result = await walkVoxAuthorArchive({ ...options, startPage, fetchImpl: async () => response(status) });
      assert.equal(result.exhausted, false);
      assert.equal(result.failure, "transient");
      assert.equal(result.lastPage, startPage - 1);
      assert.deepEqual(result.fetchedPageUrls, []);
    }
  }
});
