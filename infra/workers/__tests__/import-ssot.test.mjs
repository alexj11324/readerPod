import assert from "node:assert/strict";
import { describe, it } from "node:test";

import worker, { handleLibraryImportWithEdgeSSOT, setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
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
      if (new URL(req.url).pathname.endsWith("/imports/existing-readable")) return Response.json({ code: "not_found" }, { status: 404, headers: { "X-ReaderPod-Import-Lookup": "miss" } });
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
    setContainerFetchForTests(async (req) => {
      const receipt = existingOwnerReceipt(req, "Bearer clerk-user-jwt");
      if (receipt) return receipt;
      if (new URL(req.url).pathname.endsWith("/imports/existing-readable")) return Response.json({ code: "not_found" }, { status: 404, headers: { "X-ReaderPod-Import-Lookup": "miss" } });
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
    setContainerFetchForTests(async (req) => {
      const receipt = existingOwnerReceipt(req, "Bearer clerk-user-jwt");
      if (receipt) return receipt;
      if (new URL(req.url).pathname.endsWith("/imports/existing-readable")) return Response.json({ code: "not_found" }, { status: 404, headers: { "X-ReaderPod-Import-Lookup": "miss" } });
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

  it("preserves structured non-2xx terminal states (451 blocklist, 403 paywall, 422 MIME, 404 fetch_failed) on POST /v1/library/imports", async () => {
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target.includes("paywall-403.example.org")) return new Response("Forbidden", { status: 403 });
      if (target.includes("missing-404.example.org")) return new Response("Not Found", { status: 404 });
      if (target.includes("binary-422.example.org")) {
        return new Response("%PDF-1.7", { status: 200, headers: { "Content-Type": "application/pdf" } });
      }
      throw new Error(`Unexpected upstream fetch: ${target}`);
    };

    const captured = new Map();
    setClerkJwtVerifierForTests(async (token) => ({ ok: token === "clerk-user-jwt", sub: "fixture-import-owner" }));
    setContainerFetchForTests(async (req) => {
      const receipt = existingOwnerReceipt(req, "Bearer clerk-user-jwt");
      if (receipt) return receipt;
      if (new URL(req.url).pathname.endsWith("/imports/existing-readable")) {
        return Response.json({ code: "not_found" }, { status: 404, headers: { "X-ReaderPod-Import-Lookup": "miss" } });
      }
      const body = JSON.parse(await req.text());
      captured.set(body.url, { workerSecret: req.headers.get("X-Worker-Secret"), body });
      return Response.json({ deduplicated: false }, { status: 201 });
    });

    try {
      const env = {
        WORKER_SHARED_SECRET: "real-edge-secret-999",
        EXTRACTION_DOMAIN_BLOCKLIST: "blocked-pub.example.org",
      };
      const urls = [
        "https://blocked-pub.example.org/story",
        "https://paywall-403.example.org/story",
        "https://binary-422.example.org/doc",
        "https://missing-404.example.org/gone",
      ];
      for (const [idx, url] of urls.entries()) {
        const req = new Request("https://api.getreaderpod.app/v1/library/imports", {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            Authorization: "Bearer clerk-user-jwt",
            "Idempotency-Key": `idem-non2xx-${idx}`,
          },
          body: JSON.stringify({ url, saved_via: "manual" }),
        });
        const resp = await worker.fetch(req, env, { waitUntil() {} });
        assert.equal(resp.status, 201);
      }

      assert.equal(captured.get(urls[0]).workerSecret, "real-edge-secret-999");
      assert.equal(captured.get(urls[0]).body.preextracted_content.access_state, "paywall_preview");
      assert.equal(captured.get(urls[0]).body.preextracted_content.fallback_reason, "domain_blocklisted");
      assert.equal(captured.get(urls[0]).body.preextracted_content.extractor_provider, "domain_blocklist");

      assert.equal(captured.get(urls[1]).body.preextracted_content.access_state, "paywall_preview");
      assert.equal(captured.get(urls[1]).body.preextracted_content.fallback_reason, "http_403");

      assert.equal(captured.get(urls[2]).body.preextracted_content.access_state, "unsupported_format");
      assert.equal(captured.get(urls[2]).body.preextracted_content.fallback_reason, "unsupported_mime");

      assert.equal(captured.get(urls[3]).body.preextracted_content.access_state, "fetch_failed");
      assert.equal(captured.get(urls[3]).body.preextracted_content.fallback_reason, "http_404");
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

  it("does not begin origin or forward to an unverifiable fallback after a late lookup", async () => {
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
        return Response.json({ code: "not_found" }, { status: 404, headers: { "X-ReaderPod-Import-Lookup": "miss" } });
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
      assert.deepEqual(calls, ["/v1/library/imports/existing-readable"]);
    } finally {
      releaseLookup();
      setContainerFetchForTests(null);
      globalThis.fetch = originalFetch;
      globalThis.setTimeout = originalSetTimeout;
    }
  });
});

it("existing import lookup needs an explicit miss before an origin request", async t => {
  const calls = [];
  t.mock.method(globalThis, "fetch", async () => { calls.push("origin"); throw Error("unexpected origin"); });
  t.after(() => setContainerFetchForTests(null));
  for (const [kind, status] of [["transport",503],["ambiguous",503],["invalid",503],["error",503],["stored",200]]) {
    calls.length = 0;
    setContainerFetchForTests(async req => {
      const path = new URL(req.url).pathname;
      calls.push(path);
      if (path.endsWith("/existing-readable")) {
        if (kind === "transport") throw Error("unavailable");
        if (kind === "error") return new Response(null, {status:502});
        return Response.json({code:kind === "invalid" ? "other" : "not_found"}, {
          status:404, headers:kind === "ambiguous" ? {} : {"X-ReaderPod-Import-Lookup":kind === "stored" ? "stored" : "miss"},
        });
      }
      return Response.json({deduplicated:true});
    });
    const result = await handleLibraryImportWithEdgeSSOT(new Request("https://api.example/v1/library/imports", {
      method:"POST", headers:{Authorization:"Bearer fixture-owner","Content-Type":"application/json"},
      body:JSON.stringify({url:"https://research.example/articles/existing", saved_via:"manual"}),
    }), {WORKER_SHARED_SECRET:"test"}, {waitUntil(){}});
    assert.equal(result.status,status,kind);
    assert.deepEqual(calls, ["/v1/library/imports/existing-readable", ...(kind === "stored"?["/v1/library/imports"]:[])]);
  }
});

it("missing replay binding cannot authorize a duplicate Bearer import", async t => {
  let origins = 0;
  t.mock.method(globalThis,"fetch",async () => { origins++; return new Response(null,{status:502}); });
  setContainerFetchForTests(async () => Response.json({deduplicated:true}));
  t.after(() => setContainerFetchForTests(null));
  const response = await handleLibraryImportWithEdgeSSOT(new Request("https://api.example/v1/library/imports", {
    method:"POST", headers:{Authorization:"Bearer example-owner","Content-Type":"application/json"},
    body:JSON.stringify({url:"https://research.example/articles/existing",saved_via:"manual"}),
  }), {}, {waitUntil(){}});
  assert.equal(origins,0);
  assert.equal(response.status,503);
});

it("a wrapper or HTTP redirect to a stored article stops before the publisher", async t => {
  const target = "https://research.example/articles/wrapped";
  const wrapper = "https://apple.news/Aj1Vhu_eaTdOYit8XfIzPpA";
  const origins = [], lookups = [], forwarded = [];
  const env = {WORKER_SHARED_SECRET:"test"};
  t.mock.method(globalThis,"fetch",async input => {
    const url = String(input);
    origins.push(url);
    if (url !== wrapper) return new Response(null,{status:502});
    return new Response(null,{status:302,headers:{Location:target}});
  });
  setContainerFetchForTests(async req => {
    const {url,original_url} = await req.json();
    if (new URL(req.url).pathname.endsWith("/existing-readable")) {
      lookups.push(url);
      assert.equal(original_url,url === wrapper ? undefined : wrapper);
      return Response.json({code:"not_found"},{status:404,headers:{"X-ReaderPod-Import-Lookup":url === target ? "stored" : "miss"}});
    }
    assert.equal(req.headers.get("X-Worker-Secret"),"test");
    forwarded.push({url,original_url});
    return Response.json({deduplicated:true});
  });
  t.after(() => setContainerFetchForTests(null));
  const response = await handleLibraryImportWithEdgeSSOT(new Request("https://api.example/v1/library/imports", {
    method:"POST", headers:{Authorization:"Bearer example-owner","Content-Type":"application/json"},
    body:JSON.stringify({url:wrapper,original_url:"https://spoof.invalid/forgery",saved_via:"manual"}),
  }),env,{waitUntil(){}});
  assert.deepEqual(origins,[wrapper]);
  assert.deepEqual(lookups,[wrapper,target]);
  assert.deepEqual(forwarded,[{url:target,original_url:wrapper}]);
  assert.equal(response.status,200);
});

it("replaying a public import from a policy-controlled publisher never refreshes even its metadata", async t => {
  const origins = [];
  t.mock.method(globalThis,"fetch",async input => {origins.push(String(input));return new Response(null,{status:403});});
  setContainerFetchForTests(async req => {
    assert.equal(new URL(req.url).pathname,"/v1/library/imports/existing-readable");
    return Response.json({deduplicated:true});
  });
  t.after(() => setContainerFetchForTests(null));
  for (const host of ["www.nytimes.com","www.wsj.com"]) {
    const response = await handleLibraryImportWithEdgeSSOT(new Request("https://api.example/v1/library/imports", {
      method:"POST", headers:{Authorization:"Bearer example-owner","Content-Type":"application/json"},
      body:JSON.stringify({url:"https://"+host+"/articles/saved",saved_via:"manual"}),
    }),{WORKER_SHARED_SECRET:"test"},{waitUntil(){}});
    assert.equal(response.status,200);
    assert.equal((await response.json()).deduplicated,true);
  }
  assert.deepEqual(origins,[]);
});

it("attaches worker secret when forwarding a resolved alias even without preextracted blocks", async t => {
  const wrapper = "https://short.example.org/empty-redirect";
  const target = "https://research.example/articles/empty-body";
  const forwarded = [];
  t.mock.method(globalThis, "fetch", async input => {
    const url = String(input);
    if (url === wrapper) return new Response(null, { status: 301, headers: { Location: target } });
    if (url === target) return new Response("<html><head><title>Empty</title></head><body></body></html>", {
      headers: { "Content-Type": "text/html" },
    });
    throw Error("unexpected fetch " + url);
  });
  setContainerFetchForTests(async req => {
    const pathname = new URL(req.url).pathname;
    if (pathname.endsWith("/existing-readable")) {
      return Response.json({ code: "not_found" }, { status: 404, headers: { "X-ReaderPod-Import-Lookup": "miss" } });
    }
    const payload = await req.json();
    forwarded.push({
      url: payload.url,
      original_url: payload.original_url,
      hasSecret: req.headers.get("X-Worker-Secret") === "test-secret",
    });
    return Response.json({ deduplicated: false }, { status: 201 });
  });
  t.after(() => setContainerFetchForTests(null));
  const response = await handleLibraryImportWithEdgeSSOT(new Request("https://api.example/v1/library/imports", {
    method: "POST",
    headers: { Authorization: "Bearer example-owner", "Content-Type": "application/json", "Idempotency-Key": "empty-alias-001" },
    body: JSON.stringify({ url: wrapper, saved_via: "manual" }),
  }), { WORKER_SHARED_SECRET: "test-secret" }, { waitUntil() {} });
  assert.equal(response.status, 201);
  assert.deepEqual(forwarded, [{ url: target, original_url: wrapper, hasSecret: true }]);
});
