// Regression: first-page native archive probes must distinguish retryable transient
// failures from definitive terminal negatives. 429/timeout/5xx stay in the continuation
// ledger; 404/410 must not be retried as open continuation state.
import assert from "node:assert/strict";
import { test, mock } from "node:test";
import { discoverHtmlIndexArticlesWithPagination } from "../authors.ts";

const GHOST_KEY = "0123456789abcdef0123456789";

async function runProbe({ domain, origin, html = "<html><title>Writer Name</title></html>", handler }) {
  const original = globalThis.fetch;
  const calls = [];
  globalThis.fetch = mock.fn(async (input) => {
    const url = String(input);
    calls.push(url);
    return handler(url);
  });
  try {
    const result = await discoverHtmlIndexArticlesWithPagination(
      origin,
      { html, finalUrl: `${origin}/` },
      [],
      domain,
      "Writer Name",
      { isPersonalSite: true, authorName: "Writer Name" }
    );
    return { result, calls };
  } finally {
    globalThis.fetch = original;
  }
}

const notFound = () => new Response("nf", { status: 404 });
const hasEndpoint = (urls, marker) => urls.some((url) => url.includes(marker));

test("first-page native probes ledger retryable transient failures but not terminal negatives", async () => {
  // WordPress: 429 is retryable continuation.
  {
    const { result } = await runProbe({
      domain: "wp429-test.com",
      origin: "https://wp429-test.com",
      handler: (url) => url.includes("/wp-json/wp/v2/posts") ? new Response("rate", { status: 429 }) : notFound(),
    });
    assert.ok(hasEndpoint(result.nextArchiveUrls, "/wp-json/wp/v2/posts"), `WP 429 must ledger first page: ${result.nextArchiveUrls}`);
  }
  // WordPress: 404 is terminal unsupported/no-retry.
  {
    const { result } = await runProbe({
      domain: "wp404-test.com",
      origin: "https://wp404-test.com",
      handler: () => notFound(),
    });
    assert.equal(hasEndpoint(result.nextArchiveUrls, "/wp-json/wp/v2/posts"), false, `WP 404 must not ledger: ${result.nextArchiveUrls}`);
  }
  // Ghost: 429 is retryable when the homepage itself carried a real Content API key.
  {
    const ghostHtml = `<html data-key="${GHOST_KEY}"><title>Ghost Writer</title><script>ghost</script></html>`;
    const { result } = await runProbe({
      domain: "ghost429-test.com",
      origin: "https://ghost429-test.com",
      html: ghostHtml,
      handler: (url) => {
        if (url.includes("/wp-json/wp/v2/posts")) return notFound();
        if (url.includes("/ghost/api/content/posts")) return new Response("rate", { status: 429 });
        return notFound();
      },
    });
    assert.ok(hasEndpoint(result.nextArchiveUrls, "/ghost/api/content/posts"), `Ghost 429 must ledger first page: ${result.nextArchiveUrls}`);
  }
  // Ghost: 410 is terminal/no-retry.
  {
    const ghostHtml = `<html data-key="${GHOST_KEY}"><title>Ghost Writer</title><script>ghost</script></html>`;
    const { result } = await runProbe({
      domain: "ghost410-test.com",
      origin: "https://ghost410-test.com",
      html: ghostHtml,
      handler: (url) => {
        if (url.includes("/wp-json/wp/v2/posts")) return notFound();
        if (url.includes("/ghost/api/content/posts")) return new Response("gone", { status: 410 });
        return notFound();
      },
    });
    assert.equal(hasEndpoint(result.nextArchiveUrls, "/ghost/api/content/posts"), false, `Ghost 410 must not ledger: ${result.nextArchiveUrls}`);
  }
  // Substack hosted site: network/timeout failure (no status) is retryable.
  {
    const { result } = await runProbe({
      domain: "writer-timeout.substack.com",
      origin: "https://writer-timeout.substack.com",
      handler: (url) => {
        if (url.includes("/api/v1/archive")) throw new Error("timeout");
        return notFound();
      },
    });
    assert.ok(hasEndpoint(result.nextArchiveUrls, "/api/v1/archive"), `Substack timeout must ledger first page: ${result.nextArchiveUrls}`);
  }
  // Substack hosted site: 404 is terminal unsupported/no-retry.
  {
    const { result } = await runProbe({
      domain: "writer404.substack.com",
      origin: "https://writer404.substack.com",
      handler: () => notFound(),
    });
    assert.equal(hasEndpoint(result.nextArchiveUrls, "/api/v1/archive"), false, `Substack 404 must not ledger: ${result.nextArchiveUrls}`);
  }
});
