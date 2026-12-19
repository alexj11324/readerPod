import assert from "node:assert/strict";
import { describe, it } from "node:test";

import { MEDIA_IMAGE_MAX_BYTES, handleMediaImageProxy } from "../media-image-proxy.ts";
import worker, { setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";

const PNG_BYTES = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00]);

describe("Authenticated SSRF-Hardened Media Image Proxy (GET /v1/media/image)", () => {
  it("fails closed with 401 when unauthenticated at both handler and Worker entrypoint", async () => {
    const handlerResp = await handleMediaImageProxy(
      new Request("https://api.getreaderpod.app/v1/media/image?url=https%3A%2F%2Fcdnfile.sspai.com%2Fhero.jpg"),
      {}
    );
    assert.equal(handlerResp.status, 401);

    const workerResp = await worker.fetch(
      new Request("https://api.getreaderpod.app/v1/media/image?url=https%3A%2F%2Fcdnfile.sspai.com%2Fhero.jpg"),
      { EDGE_REQUIRE_AUTH: "false" },
      { waitUntil() {} }
    );
    assert.equal(workerResp.status, 401);
  });

  it("proxies hotlink-protected image with validated Referer + browser UA and private 24h Cache-Control", async () => {
    const originalFetch = globalThis.fetch;
    let seenHeaders = null;
    globalThis.fetch = async (url, init) => {
      assert.equal(url, "https://cdnfile.sspai.com/2026/12/hero.jpeg?imageView2/2/w/1120");
      seenHeaders = new Headers(init?.headers);
      if (seenHeaders.get("Referer") !== "https://sspai.com/") {
        return new Response("Forbidden", { status: 403, headers: { "Content-Type": "text/html" } });
      }
      return new Response(PNG_BYTES, {
        status: 200,
        headers: { "Content-Type": "image/jpeg; charset=binary" },
      });
    };

    try {
      const target = encodeURIComponent("https://cdnfile.sspai.com/2026/12/hero.jpeg?imageView2/2/w/1120");
      const ref = encodeURIComponent("https://sspai.com/");
      const resp = await handleMediaImageProxy(
        new Request(`https://api.getreaderpod.app/v1/media/image?url=${target}&ref=${ref}`),
        { authenticatedUserId: "user_clerk_123" }
      );
      assert.equal(resp.status, 200);
      assert.equal(resp.headers.get("Content-Type"), "image/jpeg");
      assert.equal(resp.headers.get("Cache-Control"), "private, max-age=86400");
      assert.equal(resp.headers.get("X-Content-Type-Options"), "nosniff");
      assert.equal(seenHeaders.get("Referer"), "https://sspai.com/");
      assert.match(seenHeaders.get("User-Agent") || "", /Mozilla\/5\.0/);
      const body = new Uint8Array(await resp.arrayBuffer());
      assert.deepEqual(body, PNG_BYTES);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("blocks SSRF urls, SSRF referers, SSRF redirects, non-image/SVG MIME types, and >10MB bodies", async () => {
    // Private target URL -> 422
    const ssrfUrl = await handleMediaImageProxy(
      new Request("https://api.getreaderpod.app/v1/media/image?url=http%3A%2F%2F169.254.169.254%2Flatest"),
      { authenticatedUserId: "user_1" }
    );
    assert.equal(ssrfUrl.status, 422);

    // Private referer -> 422
    const ssrfRef = await handleMediaImageProxy(
      new Request(
        "https://api.getreaderpod.app/v1/media/image?url=https%3A%2F%2Fcdn.example.com%2Fa.png&ref=http%3A%2F%2F127.0.0.1%2F"
      ),
      { authenticatedUserId: "user_1" }
    );
    assert.equal(ssrfRef.status, 422);

    const originalFetch = globalThis.fetch;
    try {
      // Redirect to localhost -> 422
      globalThis.fetch = async () =>
        new Response(null, { status: 302, headers: { Location: "http://127.0.0.1:8080/secret.png" } });
      const ssrfRedirect = await handleMediaImageProxy(
        new Request("https://api.getreaderpod.app/v1/media/image?url=https%3A%2F%2Fcdn.example.com%2Fredir"),
        { authenticatedUserId: "user_1" }
      );
      assert.equal(ssrfRedirect.status, 422);

      // HTML or SVG response -> 415
      for (const badMime of ["text/html; charset=utf-8", "application/json", "image/svg+xml"]) {
        globalThis.fetch = async () =>
          new Response("<svg/>", { status: 200, headers: { "Content-Type": badMime } });
        const mimeResp = await handleMediaImageProxy(
          new Request("https://api.getreaderpod.app/v1/media/image?url=https%3A%2F%2Fcdn.example.com%2Fimg"),
          { authenticatedUserId: "user_1" }
        );
        assert.equal(mimeResp.status, 415, `Expected 415 for ${badMime}`);
      }

      // Declared Content-Length > 10MB -> 413
      globalThis.fetch = async () =>
        new Response(PNG_BYTES, {
          status: 200,
          headers: {
            "Content-Type": "image/png",
            "Content-Length": String(MEDIA_IMAGE_MAX_BYTES + 1),
          },
        });
      const tooBigDeclared = await handleMediaImageProxy(
        new Request("https://api.getreaderpod.app/v1/media/image?url=https%3A%2F%2Fcdn.example.com%2Fbig.png"),
        { authenticatedUserId: "user_1" }
      );
      assert.equal(tooBigDeclared.status, 413);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("works end-to-end through worker.fetch with Clerk session and owner admission receipt", async (t) => {
    const owner = "fixture.media.owner";
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () =>
      new Response(PNG_BYTES, { status: 200, headers: { "Content-Type": "image/png" } });
    setClerkJwtVerifierForTests(async (tok) => (tok === owner ? { ok: true, sub: owner } : { ok: false }));
    setContainerFetchForTests(async (req) => {
      if (new URL(req.url).pathname === "/v1/internal/accounts/product-session") {
        return existingOwnerReceipt(req, "Bearer " + owner);
      }
      throw new Error("unexpected container path " + req.url);
    });
    t.after(() => {
      globalThis.fetch = originalFetch;
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    });

    const resp = await worker.fetch(
      new Request(
        "https://readerpod.invalid/v1/media/image?url=https%3A%2F%2Fcdnfile.sspai.com%2Fok.png&ref=https%3A%2F%2Fsspai.com%2F",
        { headers: { Authorization: "Bearer " + owner } }
      ),
      { INTERNAL_WORKER_SECRET: "secret-media-test" },
      { waitUntil() {} }
    );
    assert.equal(resp.status, 200);
    assert.equal(resp.headers.get("Content-Type"), "image/png");
    assert.equal(resp.headers.get("Vary"), "Authorization");
  });
});
