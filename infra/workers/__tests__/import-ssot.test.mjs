import assert from "node:assert/strict";
import { describe, it } from "node:test";

import worker, { handleLibraryImportWithEdgeSSOT, setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import { OWNER_PAYWALL_INTERNAL_PATH } from "../discover-owner-paywall.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";

function setImportBackend(handler) {
  setContainerFetchForTests(async req => new URL(req.url).pathname === OWNER_PAYWALL_INTERNAL_PATH
    ? Response.json({ revision: 1, domains: [] }, { headers: { "Cache-Control": "private, no-store" } })
    : handler(req));
}

describe("ADR-0019 Edge-to-Django SSOT Import Pipeline (POST /v1/library/imports)", () => {
  it("enriches public POST /v1/library/imports with Defuddle preextracted_content + X-Worker-Secret and strips untrusted client preextracted_content", async () => {
    const sampleHtml = `<!doctype html>
      <html>
      <head>
        <title>Edge SSOT Defuddle Test Article</title>
        <meta property="og:title" content="Edge SSOT Defuddle Test Article">
        <meta name="author" content="Ada Lovelace">
      </head>
      <body>
        <article>
          <h1>Edge SSOT Defuddle Test Article</h1>
          <figure>
            <img src="https://cdn.example-journal.org/lede-hero-2400.jpg" alt="Lead editorial illustration" width="2400" height="1350">
            <figcaption>Illustration by Ada Studio</figcaption>
          </figure>
          <p>Unifying content extraction onto a single Cloudflare Edge source of truth prevents Discover, Reader, and Queue from drifting apart on complex modern layouts.</p>
          <p>When a user saves a public URL to their Queue, the Edge gateway invokes Defuddle in-process and forwards the canonical cover, image, and prose blocks straight to Django for persistence.</p>
          <figure>
            <img src="https://cdn.example-journal.org/inline-diagram.png" alt="Architecture diagram" width="1200" height="800">
            <figcaption>Unified extraction flow</figcaption>
          </figure>
          <p>This completely eliminates the redundant BeautifulSoup scrape and guarantees identical locator identifiers across every reading surface.</p>
        </article>
      </body>
      </html>`;

    const originalFetch = globalThis.fetch;
    let upstreamFetches = 0;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === "https://example-journal.org/essays/edge-ssot") {
        upstreamFetches += 1;
        return new Response(sampleHtml, {
          status: 200,
          headers: { "Content-Type": "text/html; charset=utf-8" },
        });
      }
      throw new Error(`Unexpected fetch URL: ${target}`);
    };

    const capturedContainerCalls = [];
    setClerkJwtVerifierForTests(async token => ({ok:token==="clerk-user-jwt",sub:"fixture-import-owner"}));
    setImportBackend(async (req) => {
      const receipt = existingOwnerReceipt(req, "Bearer clerk-user-jwt");
      if (receipt) return receipt;
      if (new URL(req.url).pathname.endsWith("/imports/existing-readable")) return new Response(null, { status: 404 });
      const bodyText = await req.text();
      capturedContainerCalls.push({
        url: req.url,
        method: req.method,
        workerSecret: req.headers.get("X-Worker-Secret"),
        idempotencyKey: req.headers.get("Idempotency-Key"),
        auth: req.headers.get("Authorization"),
        body: JSON.parse(bodyText),
      });
      return Response.json({ deduplicated: false, import_job_id: "job-1" }, { status: 201 });
    });

    try {
      const req = new Request("https://api.getreaderpod.app/v1/library/imports", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: "Bearer clerk-user-jwt",
          "Idempotency-Key": "idem-edge-ssot-01",
          "X-Worker-Secret": "spoofed-client-secret",
        },
        body: JSON.stringify({
          url: "https://example-journal.org/essays/edge-ssot",
          saved_via: "manual",
          tags: ["architecture"],
          preextracted_content: {
            title: "SPOOFED BY CLIENT",
            blocks: [{ block_type: "paragraph", plain_text: "Untrusted payload" }],
          },
        }),
      });

      const resp = await worker.fetch(
        req,
        { WORKER_SHARED_SECRET: "real-edge-secret-999" },
        { waitUntil() {} }
      );
      assert.equal(resp.status, 201);
      assert.equal(upstreamFetches, 1, "Edge must fetch and extract the public URL once");
      assert.equal(capturedContainerCalls.length, 1);

      const forwarded = capturedContainerCalls[0];
      assert.equal(forwarded.workerSecret, "real-edge-secret-999");
      assert.equal(forwarded.idempotencyKey, "idem-edge-ssot-01");
      assert.equal(forwarded.auth, "Bearer clerk-user-jwt");
      assert.deepEqual(forwarded.body.tags, ["architecture"]);

      const pre = forwarded.body.preextracted_content;
      assert.ok(pre, "Forwarded request must include Edge preextracted_content");
      assert.equal(pre.title, "Edge SSOT Defuddle Test Article");
      assert.notEqual(pre.title, "SPOOFED BY CLIENT");
      assert.deepEqual(pre.authors, ["Ada Lovelace"]);
      assert.equal(pre.extractor_provider, "dom_defuddle");
      assert.equal(pre.blocks[0].block_type, "cover");
      assert.ok(pre.blocks[0].media_ref.includes("lede-hero-2400.jpg"));
      assert.ok(pre.blocks.some((b) => b.block_type === "image" && b.media_ref?.includes("inline-diagram.png")));
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
    }
  });

  it("bypasses Edge pre-extraction completely for Zone C authorized_web private captures", async () => {
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      throw new Error(`Zone C authorized_web MUST NOT trigger public Edge fetch: ${String(input)}`);
    };

    const capturedContainerCalls = [];
    setClerkJwtVerifierForTests(async token => ({ok:token==="clerk-user-jwt",sub:"fixture-import-owner"}));
    setImportBackend(async (req) => {
      const receipt = existingOwnerReceipt(req, "Bearer clerk-user-jwt");
      if (receipt) return receipt;
      if (new URL(req.url).pathname.endsWith("/imports/existing-readable")) return new Response(null, { status: 404 });
      capturedContainerCalls.push({
        workerSecret: req.headers.get("X-Worker-Secret"),
        body: JSON.parse(await req.text()),
      });
      return Response.json({ deduplicated: false }, { status: 201 });
    });

    try {
      const req = new Request("https://api.getreaderpod.app/v1/library/imports", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: "Bearer clerk-user-jwt",
          "Idempotency-Key": "idem-zone-c-01",
        },
        body: JSON.stringify({
          url: "https://private-subscriber.example.org/member-only/story",
          saved_via: "authorized_web",
        }),
      });

      const resp = await worker.fetch(
        req,
        { WORKER_SHARED_SECRET: "real-edge-secret-999" },
        { waitUntil() {} }
      );
      assert.equal(resp.status, 201);
      assert.equal(capturedContainerCalls.length, 1);
      assert.equal(capturedContainerCalls[0].workerSecret, null);
      assert.equal(capturedContainerCalls[0].body.preextracted_content, undefined);
      assert.equal(capturedContainerCalls[0].body.saved_via, "authorized_web");
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
    }
  });

  it("degrades gracefully and still forwards to Django when Edge extraction fails", async () => {
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async () => new Response("Upstream Down", { status: 503 });

    const capturedContainerCalls = [];
    setClerkJwtVerifierForTests(async token => ({ok:token==="clerk-user-jwt",sub:"fixture-import-owner"}));
    setImportBackend(async (req) => {
      const receipt = existingOwnerReceipt(req, "Bearer clerk-user-jwt");
      if (receipt) return receipt;
      if (new URL(req.url).pathname.endsWith("/imports/existing-readable")) return new Response(null, { status: 404 });
      capturedContainerCalls.push({
        workerSecret: req.headers.get("X-Worker-Secret"),
        body: JSON.parse(await req.text()),
      });
      return Response.json({ deduplicated: false }, { status: 201 });
    });

    try {
      const req = new Request("https://api.getreaderpod.app/v1/library/imports", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: "Bearer clerk-user-jwt",
          "Idempotency-Key": "idem-graceful-01",
        },
        body: JSON.stringify({
          url: "https://flaky-upstream.example.org/post",
          saved_via: "manual",
        }),
      });

      const resp = await worker.fetch(
        req,
        { WORKER_SHARED_SECRET: "real-edge-secret-999" },
        { waitUntil() {} }
      );
      assert.equal(resp.status, 201);
      assert.equal(capturedContainerCalls.length, 1);
      assert.equal(capturedContainerCalls[0].workerSecret, null);
      assert.equal(capturedContainerCalls[0].body.preextracted_content, undefined);
      assert.equal(capturedContainerCalls[0].body.url, "https://flaky-upstream.example.org/post");
    } finally {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
    }
  });
});


describe("same-owner readable replay before origin", () => {
  it("keeps the internal lookup off the public route and uses no origin on an exact hit", async () => {
    const origin = globalThis.fetch;
    const calls = [];
    globalThis.fetch = async () => { calls.push("origin"); throw new Error("unexpected origin"); };
    setImportBackend(async (req) => {
      calls.push(new URL(req.url).pathname);
      assert.equal(req.headers.get("X-ReaderPod-Api-User-Id"), null);
      assert.equal(req.headers.get("Authorization"), "Bearer fixture-clerk");
      assert.equal(req.headers.get("X-ReaderPod-Import-Replay"), "1");
      assert.equal(req.headers.get("X-ReaderPod-Owner-Paywall-Revision"), "1");
      assert.equal(req.headers.get("X-Worker-Secret"), "fixture-import-secret");
      assert.equal((await req.json()).preextracted_content, undefined);
      return Response.json({ deduplicated: true }, { status: 200 });
    });
    const request = (suffix = "") => new Request("https://api.getreaderpod.app/v1/library/imports" + suffix, {
      method: "POST",
      headers: { "Content-Type": "application/json", "Idempotency-Key": "same-owner-001", "Authorization": "Bearer fixture-clerk" },
      body: JSON.stringify({ url: "https://example-journal.org/essays/cached", saved_via: "manual" }),
    });
    const env = { WORKER_SHARED_SECRET: "fixture-import-secret" };
    try {
      assert.equal((await worker.fetch(request("/existing-readable"), env, { waitUntil() {} })).status, 404);
      assert.deepEqual(calls, []);
      const hit = await handleLibraryImportWithEdgeSSOT(request(), env, { waitUntil() {} });
      assert.equal(hit.status, 200);
      assert.deepEqual(await hit.json(), { deduplicated: true });
      assert.deepEqual(calls, ["/v1/library/imports/existing-readable"]);
    } finally {
      setContainerFetchForTests(null);
      globalThis.fetch = origin;
    }
  });

  it("does not begin origin after a late lookup misses and normal fallback was forwarded", async () => {
    const originalFetch = globalThis.fetch;
    const originalSetTimeout = globalThis.setTimeout;
    let cutoff;
    let releaseLookup;
    let enteredLookup;
    const held = new Promise((resolve) => { releaseLookup = resolve; });
    const entered = new Promise((resolve) => { enteredLookup = resolve; });
    const calls = [];
    globalThis.fetch = async () => { calls.push("origin"); throw new Error("unexpected origin"); };
    globalThis.setTimeout = (fn, ms, ...rest) => {
      if (ms !== 8_000) return originalSetTimeout(fn, ms, ...rest);
      cutoff = fn;
      return originalSetTimeout(() => {}, 60_000);
    };
    setImportBackend(async (req) => {
      const path = new URL(req.url).pathname;
      calls.push(path);
      if (path.endsWith("/existing-readable")) {
        enteredLookup();
        await held;
        return new Response(null, { status: 404 });
      }
      return Response.json({ deduplicated: false }, { status: 201 });
    });
    try {
      const pending = handleLibraryImportWithEdgeSSOT(new Request("https://api.getreaderpod.app/v1/library/imports", {
        method: "POST",
        headers: { "Content-Type": "application/json", Authorization: "Bearer fixture-clerk" },
        body: JSON.stringify({ url: "https://example-journal.org/essays/slow", saved_via: "manual" }),
      }), { WORKER_SHARED_SECRET: "fixture-import-secret" }, { waitUntil() {} });
      let harnessTimeout;
      try {
        await Promise.race([entered, new Promise((_, reject) => {
          harnessTimeout = originalSetTimeout(() => reject(new Error("lookup not reached")), 2_000);
        })]);
      } finally {
        clearTimeout(harnessTimeout);
      }
      assert.equal(typeof cutoff, "function");
      cutoff();
      assert.equal((await pending).status, 201);
      releaseLookup();
      await new Promise((resolve) => setImmediate(resolve));
      assert.deepEqual(calls, ["/v1/library/imports/existing-readable", "/v1/library/imports"]);
    } finally {
      releaseLookup();
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
      globalThis.setTimeout = originalSetTimeout;
    }
  });
});
