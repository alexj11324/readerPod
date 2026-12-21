import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const comparator = fileURLToPath(new URL("../../scripts/matrix-baseline.mjs", import.meta.url));
const domains = ["vox.com", "newyorker.com", "aeon.co", "theatlantic.com", "writer.substack.com", "x.com", "journal.example"];

// Install these synthetic sources in the comparator process before its first request.
function fixtures(mode) {
  const counts = new Map();
  const author = "Taylor Reed";
  const script = props => '<script id="__NEXT_DATA__" type="application/json">' + JSON.stringify({ props: { pageProps: props } }) + "</script>";
  const timer = globalThis.setTimeout;
  globalThis.setTimeout = fn => timer(fn, 0);
  globalThis.fetch = async input => {
    const url = new URL(input);
    const host = url.hostname.replace(/^(www|graphql)\./, "");
    if (url.searchParams.get("limit") === "1") return new Response(null, { status: 404 });
    const n = (counts.get(host) ?? 0) + 1;
    counts.set(host, n);
    const failed = () => new Response(null, { status: 403 });
    if (mode === "offline" || (mode === "interrupted" && n === 2)) return failed();
    if (n > 5) throw new Error("walk did not stop");
    const next = mode === "loop" || (n === 1 && mode !== "missing");
    const pageInfo = mode === "missing" ? {} : { hasNextPage: next, totalPages: 2, endCursor: next ? "again" : null };
    const path = "/writing/field-report-" + n;
    const link = "https://" + host + path;
    if (host === "vox.com") {
      const post = { authors: [{ name: author }], permalink: link, resourceType: "Post" };
      const posts = { nodes: [post, { ...post, resourceType: "Video", permalink: link + "-film" }], pageInfo };
      if (mode === "missing") posts.pageInfo = { totalPages: 1 };
      return new Response(script({ hydration: { responses: [{ data: { node: { posts } } }] } }));
    }
    if (host === "newyorker.com") {
      const items = [{ url: path, contentType: "article" }, { url: path + "-film", contentType: "video" }];
      const recentWork = { items, total: 4, nextPage: next ? "/page-two" : null };
      return new Response("<script>window.__PRELOADED_STATE__=" + JSON.stringify({ transformed: { recentWork } }) + ";</script>");
    }
    if (host === "api.aeonmedia.co") {
      const nodes = [{ type: "essay", slug: "field-" + n }, { type: "video", slug: "film-" + n }];
      return Response.json({ data: { author: { authoredArticles: { nodes, pageInfo } } } });
    }
    if (host === "theatlantic.com") {
      const text = { authors: [{ displayName: author }], url: link, __typename: "BlogArticle" };
      const edges = [{ node: text }, { node: { ...text, url: link + "-film", __typename: "VideoArticle" } }];
      const data = { author: { river: { edges, pageInfo } } };
      if (n > 1) return Response.json({ data });
      return new Response(script({ urqlState: { entry: { data } }, GRAPHQL_API_KEY: "test-fixture" }));
    }
    if (host === "writer.substack.com") {
      if (mode === "missing") return Response.json({ notice: "try again" });
      const post = { publishedBylines: [{ name: author }], canonical_url: link, type: "post" };
      const posts = [post, { ...post, canonical_url: link + "-film", type: "video" }];
      return Response.json({ posts, nextCursor: next ? "again" : null });
    }
    if (host === "x.com") {
      const profile = { screen_name: "writer", rest_id: "123456789", user_seed_tweet_count: mode === "missing" ? 0 : mode === "loop" ? 3 : 2 };
      return new Response(JSON.stringify(JSON.stringify(profile)));
    }
    if (host === "api.fxtwitter.com") {
      if (mode === "missing") return Response.json({ notice: "try again" });
      const row = { author: { id: "123456789", screen_name: "writer" }, id: "111122223333" + n, article: { id: "222233334444" + n } };
      return Response.json({ articles: [row, { ...row, author: { id: "999" } }], cursor: { bottom: next ? "again" : null } });
    }
    if (host === "bing.com") return new Response(n === 1 ? '<a href="https://journal.example/essay">Essay</a>' : "");
    throw new Error("unexpected fixture " + host);
  };
}

function check(t, mode, install = fixtures, sources = domains) {
  const dir = mkdtempSync(join(tmpdir(), "matrix-counts-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const output = join(dir, "result.json");
  const setup = "(" + install.toString() + ")(" + JSON.stringify(mode) + ")";
  execFileSync(process.execPath, ["--import", "data:text/javascript," + encodeURIComponent(setup), comparator], {
    stdio: "pipe", timeout: 15000,
    env: { PATH: process.env.PATH, BASELINE_OUTPUT_PATH: output,
      BASELINE_SEEDS: sources.map(domain => "Taylor Reed" + (domain === "x.com" ? " (@writer)" : "") + "@" + domain).join("\n") },
  });
  return JSON.parse(readFileSync(output, "utf8")).rows;
}

function substackRetries({ status, retryAfter, failures, delays }) {
  const cursors = [];
  const waits = [];
  let elapsed = 0;
  globalThis.setTimeout = (fn, ms) => queueMicrotask(() => {
    elapsed += ms;
    fn();
  });
  globalThis.fetch = async input => {
    const cursor = new URL(input).searchParams.get("cursor");
    if (cursors.at(-1) === cursor) waits.push(elapsed);
    elapsed = 0;
    cursors.push(cursor);
    // Fail once on the first page, then exercise a fresh retry budget on the next.
    const n = cursors.length;
    if (n === 1 || (n > 2 && n <= 2 + failures)) {
      return new Response(null, { status, headers: retryAfter ? { "Retry-After": retryAfter } : {} });
    }
    const canonical_url = "https://writer.substack.com/p/" + (cursor ? "second" : "first");
    const post = { publishedBylines: [{ name: "Taylor Reed" }], canonical_url, type: "post" };
    return Response.json({ posts: [post], nextCursor: cursor ? null : "page+2" });
  };
  process.once("exit", () => {
    const assert = process.getBuiltinModule("node:assert/strict");
    assert.deepEqual(cursors, [null, null, ...Array(Math.min(failures + 1, 5)).fill("page+2")]);
    assert.deepEqual(waits, [delays[0], ...delays.slice(0, failures)]);
    assert.equal(elapsed, 0);
  });
}

for (const [status, retryAfter, delays] of [
  [429, "3", [3000, 3000, 3000, 3000]],
  [429, null, [2000, 4000, 8000, 16000]],
  [500, "invalid", [2000, 4000, 8000, 16000]],
  [503, "120", [60000, 60000, 60000, 60000]],
]) {
  test(`Substack baseline bounds retries per cursor for ${status} with Retry-After ${retryAfter}`, t => {
    for (const failures of [1, 4, 5]) {
      const [{ baseline }] = check(t, { status, retryAfter, failures, delays }, substackRetries, ["writer.substack.com"]);
      const complete = failures < 5;
      const pages = complete ? 2 : 1;
      assert.equal(baseline.walk_telemetry.pages_requested, 2 + Math.min(failures + 1, 5));
      assert.equal(baseline.walk_telemetry.pages_succeeded, pages);
      assert.equal(baseline.walk_failure, complete ? null : "http_" + status);
      assert.equal(baseline.exhaustive, complete);
      assert.equal(baseline.expected_count, complete ? 2 : null);
      assert.equal(baseline.collected_count, pages);
      assert.deepEqual(baseline.expected_urls, ["first", "second"].slice(0, pages)
        .map(slug => "https://writer.substack.com/p/" + slug));
    }
  });
}

for (const mode of ["complete", "interrupted", "missing", "offline", "loop"]) {
  test("independent inventories record only confirmed totals when pages are " + mode, t => {
    const rows = check(t, mode);
    assert.equal(rows.length, domains.length);
    for (const { domain, baseline: b } of rows) {
      const search = domain === "journal.example";
      const complete = mode === "complete" && !search;
      assert.equal(b.exhaustive, complete, domain);
      assert.equal(b.expected_count, complete ? 2 : null, domain);
      assert.equal(b.collected_count, b.expected_urls.length, domain);
      assert.ok(b.crawl_cutoff && Number.isFinite(Date.parse(b.crawl_cutoff)), domain);
      if (complete) assert.equal(b.collected_count, 2, domain);
      if (mode === "interrupted") assert.equal(b.collected_count, 1, domain);
      if (mode === "offline") assert.equal(b.collected_count, 0, domain);
      assert.ok(b.expected_urls.every(u => !u.includes("film")), domain);
      const stats = b.walk_telemetry;
      assert.ok(stats.pages_succeeded <= stats.pages_requested, domain);
      if (mode === "offline") assert.equal(stats.pages_succeeded, 0, domain);
      if (mode === "loop" && !search) {
        assert.equal(stats.pages_requested, 2, domain);
        assert.equal(b.collected_count, 2, domain);
        assert.ok(b.walk_failure, domain);
      }
      if (mode === "interrupted") {
        assert.equal(stats.pages_requested, 2, domain);
        assert.equal(stats.pages_succeeded, 1, domain);
      }
    }
  });
}
