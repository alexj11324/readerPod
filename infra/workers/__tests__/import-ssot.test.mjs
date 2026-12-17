import assert from "node:assert/strict";
import { describe, it } from "node:test";

import worker, { createReaderPodWorker, handleLibraryImportWithEdgeSSOT, setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";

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
    setContainerFetchForTests(async (req) => {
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
          original_url: "https://different.example.org/spoofed",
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
      assert.equal(forwarded.body.original_url, "https://example-journal.org/essays/edge-ssot");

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
    setContainerFetchForTests(async (req) => {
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

  it("settles the failed Edge attempt without allowing Django to fetch the source again", async () => {
    const originalFetch = globalThis.fetch;
    let originRequests = 0;
    globalThis.fetch = async () => {
      originRequests++;
      return new Response("Upstream Down", { status: 503 });
    };

    const capturedContainerCalls = [];
    setClerkJwtVerifierForTests(async token => ({ok:token==="clerk-user-jwt",sub:"fixture-import-owner"}));
    setContainerFetchForTests(async (req) => {
      const receipt = existingOwnerReceipt(req, "Bearer clerk-user-jwt");
      if (receipt) return receipt;
      if (new URL(req.url).pathname.endsWith("/imports/existing-readable")) return new Response(null, { status: 404 });
      capturedContainerCalls.push({
        workerSecret: req.headers.get("X-Worker-Secret"),
        attempt: req.headers.get("X-ReaderPod-Edge-Origin-Attempt"),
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
      assert.equal(originRequests, 1);
      assert.equal(capturedContainerCalls[0].workerSecret, "real-edge-secret-999");
      assert.equal(capturedContainerCalls[0].attempt, "30de2230-6312-4702-ade7-eacf3f95561d");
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
    setContainerFetchForTests(async (req) => {
      calls.push(new URL(req.url).pathname);
      assert.equal(req.headers.get("X-ReaderPod-Api-User-Id"), null);
      assert.equal(req.headers.get("Authorization"), "Bearer fixture-clerk");
      assert.equal(req.headers.get("X-ReaderPod-Import-Replay"), "1");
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

  it("does not begin origin after a late lookup misses unless Django confirms the claim", async () => {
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
    setContainerFetchForTests(async (req) => {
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
      assert.equal((await pending).status, 503);
      releaseLookup();
      await new Promise((resolve) => setImmediate(resolve));
      assert.deepEqual(calls, ["/v1/library/imports/existing-readable", "/v1/library/imports/origin-attempt"]);
    } finally {
      releaseLookup();
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
      globalThis.setTimeout = originalSetTimeout;
    }
  });
});


it("two gateway instances share the claim and replay the late result without a second origin", async () => {
  const gatewayA = createReaderPodWorker();
  const gatewayB = createReaderPodWorker();
  const env = { WORKER_SHARED_SECRET: "synthetic-import-secret" };
  const token = "fixture-clerk";
  const permit = "30de2230-6312-4702-ade7-eacf3f95561d";
  const source = "https://readerpod-fixture.example.org/post";
  const background = [];
  const ctx = { waitUntil(work) { background.push(work); } };
  const originalFetch = globalThis.fetch;
  const originalSetTimeout = globalThis.setTimeout;
  let triggerForegroundDeadline;
  let releaseOrigin;
  let signalOrigin;
  const entered = new Promise(resolve => { signalOrigin = resolve; });
  const held = new Promise(resolve => { releaseOrigin = resolve; });
  let originCalls = 0;
  let backendClaimed = false;
  let receipt;
  let deliveredBody;
  const request = key => new Request("https://readerpod-fixture.example.org/v1/library/imports", {
    method: "POST",
    headers: {
      Authorization: "Bearer " + token,
      "Content-Type": "application/json",
      "Idempotency-Key": key,
      "X-ReaderPod-Edge-Origin-Attempt": "client-supplied-not-trusted",
    },
    body: JSON.stringify({ url: source, saved_via: "manual" }),
  });
  globalThis.setTimeout = (fn, duration, ...args) => {
    if (duration === 8_000 && !triggerForegroundDeadline) {
      triggerForegroundDeadline = fn;
      return originalSetTimeout(() => {}, 60_000);
    }
    return originalSetTimeout(fn, duration, ...args);
  };
  globalThis.fetch = async input => {
    assert.equal(typeof input === "string" ? input : input.url || input.href, source);
    originCalls++;
    signalOrigin();
    await held;
    return new Response("# One synthetic source body\n\n" + "Synthetic public test paragraph with actual words for the extraction quality check. ".repeat(40), {
      headers: { "Content-Type": "text/markdown" },
    });
  };
  setClerkJwtVerifierForTests(async candidate => ({ ok: candidate === token, sub: "owner-fixture" }));
  setContainerFetchForTests(async req => {
    const path = new URL(req.url).pathname;
    if (path.endsWith("/existing-readable")) return new Response(null, { status: 404 });
    if (path.endsWith("/origin-attempt")) {
      assert.equal(req.headers.get("X-ReaderPod-Edge-Origin-Attempt"), null);
      if (receipt) return Response.json(receipt);
      if (backendClaimed) return Response.json({ code: "import_pending" }, { status: 503 });
      backendClaimed = true;
      return Response.json({ attempt_id: permit }, { status: 201 });
    }
    const product = existingOwnerReceipt(req, "Bearer " + token);
    if (product) return product;
    assert.equal(path, "/v1/library/imports");
    assert.equal(req.headers.get("X-ReaderPod-Edge-Origin-Attempt"), permit);
    deliveredBody = (await req.json()).preextracted_content?.markdown_body;
    receipt = { import_job_id: "one-original-job", library_item: { id: "one-original-item" } };
    return Response.json(receipt, { status: 201 });
  });
  try {
    const first = gatewayA.fetch(request("fixture-request-a"), env, ctx);
    let guard;
    try {
      await Promise.race([entered, new Promise((_, reject) => {
        guard = originalSetTimeout(() => reject(new Error("origin not reached")), 2_000);
      })]);
    } finally { clearTimeout(guard); }
    assert.equal((await gatewayB.fetch(request("fixture-request-b"), env, ctx)).status, 503);
    triggerForegroundDeadline();
    assert.equal((await first).status, 503);
    assert.equal(originCalls, 1, "origin is still held; neither waiter started a second request");
    releaseOrigin();
    await Promise.all(background);
    assert.match(deliveredBody ?? "", /Synthetic public test paragraph/);
    const replay = await gatewayB.fetch(request("fixture-request-c"), env, ctx);
    assert.equal(replay.status, 200);
    assert.deepEqual(await replay.json(), receipt);
    assert.equal(originCalls, 1);
  } finally {
    releaseOrigin();
    globalThis.fetch = originalFetch;
    globalThis.setTimeout = originalSetTimeout;
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
  }
});
