import assert from "node:assert/strict";
import { describe, it } from "node:test";

import worker, {
  DjangoBackendContainer,
  resetEdgeRateLimitStoreForTests,
  resolveAllowedCorsOrigin,
  setClerkJwtVerifierForTests,
  setContainerFetchForTests,
} from "../index.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";

const OWNER = "fixture.ext.owner";
const PROOF_PATH = "/v1/internal/accounts/product-session";
const SAMPLE_UUID = "3c84af11-2b4b-4d4c-b95c-76ac666ba584";

describe("Extension & Web App Edge Gateway Hardening (CORS, Auth Boundaries, Rate Limit, Zone C SSOT)", () => {
  it("handles CORS OPTIONS 204 for allowlisted origins and fails closed (403) for disallowed origins without wildcard credentials", async () => {
    const allowedOrigins = [
      "https://app.getreaderpod.app",
      "https://getreaderpod.app",
      "chrome-extension://abcdefghijklmnopabcdefghijklmnop",
      "http://localhost:5173",
      "http://127.0.0.1:4173",
    ];

    for (const origin of allowedOrigins) {
      const resp = await worker.fetch(
        new Request("https://getreaderpod.app/v1/extended/extensions/imports", {
          method: "OPTIONS",
          headers: {
            Origin: origin,
            "Access-Control-Request-Method": "POST",
            "Access-Control-Request-Headers": "Authorization, Content-Type, Idempotency-Key",
          },
        }),
        { READERPOD_ENVIRONMENT: "development" },
        { waitUntil() {} }
      );
      assert.equal(resp.status, 204, `Expected 204 for allowed origin ${origin}`);
      assert.equal(resp.headers.get("Access-Control-Allow-Origin"), origin);
      assert.notEqual(resp.headers.get("Access-Control-Allow-Origin"), "*");
      assert.equal(resp.headers.get("Access-Control-Allow-Credentials"), null);
      assert.equal(resp.headers.get("Access-Control-Allow-Methods"), "GET,POST,PATCH,DELETE,OPTIONS");
      assert.equal(resp.headers.get("Access-Control-Allow-Headers"), "Authorization,Content-Type,Idempotency-Key");
      assert.equal(resp.headers.get("Access-Control-Expose-Headers"), "Retry-After");
      assert.match(resp.headers.get("Vary") || "", /\bOrigin\b/);
    }

    // Disallowed origins fail closed with 403 and zero ACAO header
    for (const badOrigin of [
      "https://evil.example",
      "https://app.getreaderpod.app.evil.example",
      "http://app.getreaderpod.app",
      "null",
    ]) {
      const resp = await worker.fetch(
        new Request("https://getreaderpod.app/v1/library/items", {
          method: "OPTIONS",
          headers: { Origin: badOrigin },
        }),
        { READERPOD_ENVIRONMENT: "development" },
        { waitUntil() {} }
      );
      assert.equal(resp.status, 403, `Expected 403 for disallowed origin ${badOrigin}`);
      assert.equal(resp.headers.get("Access-Control-Allow-Origin"), null);
      assert.match(resp.headers.get("Vary") || "", /\bOrigin\b/);
    }

    // Localhost is rejected in production mode
    const prodLocal = await worker.fetch(
      new Request("https://getreaderpod.app/v1/library/items", {
        method: "OPTIONS",
        headers: { Origin: "http://localhost:5173" },
      }),
      { READERPOD_ENVIRONMENT: "production", CLERK_ISSUER: "https://clerk.getreaderpod.app" },
      { waitUntil() {} }
    );
    assert.equal(prodLocal.status, 403);
    assert.equal(prodLocal.headers.get("Access-Control-Allow-Origin"), null);
  });

  it("enforces strict auth boundaries: extension-bearer/PKCE routes pass to Django while Clerk routes stay protected", async (t) => {
    resetEdgeRateLimitStoreForTests();
    const containerCalls = [];
    setClerkJwtVerifierForTests(async (token) =>
      token === OWNER ? { ok: true, sub: OWNER } : { ok: false, reason: "invalid" }
    );
    setContainerFetchForTests(async (req) => {
      const pathname = new URL(req.url).pathname;
      containerCalls.push({ method: req.method, pathname, auth: req.headers.get("Authorization") });
      if (pathname === PROOF_PATH) return existingOwnerReceipt(req, "Bearer " + OWNER);
      return Response.json({ ok: true, pathname }, { status: 200 });
    });
    t.after(() => {
      resetEdgeRateLimitStoreForTests();
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    });

    const env = { WORKER_SHARED_SECRET: "edge-secret-test" };

    // 1. Clerk-protected routes MUST fail closed (401) without Clerk JWT + owner receipt
    const clerkRoutes = [
      ["POST", "/v1/extended/extensions/oauth/authorize"],
      ["GET", "/v1/library/tags"],
      ["GET", "/v1/library/items"],
      ["GET", "/v1/reader-audio/notebook/annotations"],
    ];
    for (const [method, path] of clerkRoutes) {
      const unauth = await worker.fetch(
        new Request("https://getreaderpod.app" + path, {
          method,
          headers: {
            Origin: "https://app.getreaderpod.app",
            ...(method === "POST" ? { "Content-Type": "application/json" } : {}),
          },
          ...(method === "POST" ? { body: "{}" } : {}),
        }),
        env,
        { waitUntil() {} }
      );
      assert.equal(unauth.status, 401, `Clerk route ${method} ${path} must fail closed`);
      assert.equal(unauth.headers.get("Access-Control-Allow-Origin"), "https://app.getreaderpod.app");
      assert.equal(unauth.headers.get("Cache-Control"), "private, no-store");
    }
    assert.equal(containerCalls.length, 0, "Unauthenticated Clerk routes must not touch Django");

    // Valid Clerk JWT + owner receipt reaches /oauth/authorize
    const authOk = await worker.fetch(
      new Request("https://getreaderpod.app/v1/extended/extensions/oauth/authorize", {
        method: "POST",
        headers: {
          Authorization: "Bearer " + OWNER,
          Origin: "https://app.getreaderpod.app",
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ client_id: "readerpod-chromium" }),
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(authOk.status, 200);
    assert.equal(authOk.headers.get("Cache-Control"), "private, no-store");
    assert.equal(authOk.headers.get("Access-Control-Allow-Origin"), "https://app.getreaderpod.app");
    // Direct-Django signed product route skips the redundant Edge product-session hop (#937)
    // and forwards the Clerk-verified request in a single hop to Django's ClerkBearerAuth.
    assert.deepEqual(
      containerCalls.map((c) => c.pathname),
      ["/v1/extended/extensions/oauth/authorize"]
    );

    // 2. Extension-bearer & PKCE endpoints pass cleanly to Django WITHOUT Clerk owner check
    containerCalls.length = 0;
    const extRoutes = [
      ["POST", "/v1/extended/extensions/oauth/token", null, JSON.stringify({ grant_type: "authorization_code" })],
      ["POST", "/v1/extended/extensions/oauth/revoke", "Bearer rp_ext_synthetic_token_001", "{}"],
      ["GET", "/v1/extended/extensions/me", "Bearer rp_ext_synthetic_token_001", null],
      ["GET", "/v1/extended/extensions/lookup?url=https%3A%2F%2Fexample.org", "Bearer rp_ext_synthetic_token_001", null],
      ["GET", "/v1/extended/extensions/highlights?url=https%3A%2F%2Fexample.org", "Bearer rp_ext_synthetic_token_001", null],
      ["POST", "/v1/extended/extensions/highlights", "Bearer rp_ext_synthetic_token_001", JSON.stringify({ url: "https://example.org", quoted_text: "hi" })],
      ["PATCH", `/v1/extended/extensions/highlights/${SAMPLE_UUID}`, "Bearer rp_ext_synthetic_token_001", JSON.stringify({ note_body: "edited" })],
      ["DELETE", `/v1/extended/extensions/highlights/${SAMPLE_UUID}`, "Bearer rp_ext_synthetic_token_001", null],
      ["PATCH", `/v1/extended/extensions/items/${SAMPLE_UUID}`, "Bearer rp_ext_synthetic_token_001", JSON.stringify({ tags: [], note: "" })],
    ];
    for (const [method, path, auth, body] of extRoutes) {
      const headers = new Headers({ Origin: "chrome-extension://abcdefghijklmnopabcdefghijklmnop" });
      if (auth) headers.set("Authorization", auth);
      if (body !== null) headers.set("Content-Type", "application/json");
      const resp = await worker.fetch(
        new Request("https://getreaderpod.app" + path, {
          method,
          headers,
          ...(body !== null ? { body } : {}),
        }),
        env,
        { waitUntil() {} }
      );
      assert.equal(resp.status, 200, `Extension route ${method} ${path} should forward to Django`);
      assert.equal(resp.headers.get("Cache-Control"), "private, no-store");
      assert.equal(
        resp.headers.get("Access-Control-Allow-Origin"),
        "chrome-extension://abcdefghijklmnopabcdefghijklmnop"
      );
      assert.match(resp.headers.get("Vary") || "", /Authorization/);
      assert.match(resp.headers.get("Vary") || "", /Origin/);
    }
    assert.ok(
      !containerCalls.some((c) => c.pathname === PROOF_PATH),
      "Extension-bearer/PKCE routes must not call Clerk product-session check"
    );
  });

  it("enforces edge rate limits and 2.5 MB bounded body ceiling on /v1/extended/extensions/*", async (t) => {
    resetEdgeRateLimitStoreForTests();
    let containerHits = 0;
    setContainerFetchForTests(async () => {
      containerHits += 1;
      return Response.json({ ok: true }, { status: 200 });
    });
    t.after(() => {
      resetEdgeRateLimitStoreForTests();
      setContainerFetchForTests(null);
    });

    // 1. Oversized body (> 2.5 MB) returns 413 before reaching Django
    const hugeBody = JSON.stringify({
      url: "https://example.org/huge",
      capture_mode: "authorized_dom",
      dom_html: "x".repeat(2_700_000),
    });
    const tooLarge = await worker.fetch(
      new Request("https://getreaderpod.app/v1/extended/extensions/imports", {
        method: "POST",
        headers: {
          Authorization: "Bearer rp_ext_synthetic_token_002",
          "Content-Type": "application/json",
          "CF-Connecting-IP": "198.51.100.10",
        },
        body: hugeBody,
      }),
      { EDGE_RATE_LIMIT_MAX_PER_MIN: "50" },
      { waitUntil() {} }
    );
    assert.equal(tooLarge.status, 413);
    assert.equal((await tooLarge.json()).error_code, "payload_too_large");
    assert.equal(tooLarge.headers.get("Cache-Control"), "private, no-store");
    assert.equal(containerHits, 0);

    // 2. Rate limit triggers 429 with Retry-After and private, no-store
    const rateEnv = { EDGE_RATE_LIMIT_MAX_PER_MIN: "2" };
    for (let i = 0; i < 2; i += 1) {
      const ok = await worker.fetch(
        new Request("https://getreaderpod.app/v1/extended/extensions/me", {
          method: "GET",
          headers: {
            Authorization: "Bearer rp_ext_synthetic_token_002",
            "CF-Connecting-IP": "198.51.100.11",
          },
        }),
        rateEnv,
        { waitUntil() {} }
      );
      assert.equal(ok.status, 200);
    }
    const limited = await worker.fetch(
      new Request("https://getreaderpod.app/v1/extended/extensions/me", {
        method: "GET",
        headers: {
          Authorization: "Bearer rp_ext_synthetic_token_002",
          "CF-Connecting-IP": "198.51.100.11",
          Origin: "chrome-extension://abcdefghijklmnopabcdefghijklmnop",
        },
      }),
      rateEnv,
      { waitUntil() {} }
    );
    assert.equal(limited.status, 429);
    assert.ok(Number(limited.headers.get("Retry-After")) >= 1);
    assert.equal(limited.headers.get("Cache-Control"), "private, no-store");
    assert.equal(
      limited.headers.get("Access-Control-Allow-Origin"),
      "chrome-extension://abcdefghijklmnopabcdefghijklmnop"
    );
  });

  it("intercepts POST /v1/extended/extensions/imports for Edge SSOT (url_only -> Zone A, authorized_dom -> Zone C bypassing R2 cache)", async (t) => {
    resetEdgeRateLimitStoreForTests();
    const r2Ops = [];
    const bucket = {
      async get(key) {
        r2Ops.push({ op: "get", key });
        return null;
      },
      async head(key) {
        r2Ops.push({ op: "head", key });
        return null;
      },
      async put(key) {
        r2Ops.push({ op: "put", key });
        return { key };
      },
      async delete(key) {
        r2Ops.push({ op: "delete", key });
      },
      async list() {
        return { objects: [], truncated: false };
      },
    };

    const originalFetch = globalThis.fetch;
    let originFetches = 0;
    const publicHtml = `<!doctype html><html><head><title>Public Edge Essay</title><link rel="canonical" href="https://open-journal.example.org/essays/canonical-redirect-target"><meta name="author" content="Ada Lovelace"></head><body><article><h1>Public Edge Essay</h1><p>Single source of truth extraction via Defuddle guarantees deterministic blocks for every client.</p><p>Second paragraph adds enough prose to satisfy full extraction quality checks cleanly.</p></article></body></html>`;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input.url;
      originFetches += 1;
      if (target === "https://open-journal.example.org/essays/public-one") {
        return new Response(publicHtml, {
          status: 200,
          headers: { "Content-Type": "text/html; charset=utf-8" },
        });
      }
      throw new Error(`Unexpected origin fetch: ${target}`);
    };

    const forwardedBodies = [];
    const meChecks = [];
    setContainerFetchForTests(async (req) => {
      const reqUrl = new URL(req.url);
      if (req.method === "GET" && reqUrl.pathname === "/v1/extended/extensions/me") {
        meChecks.push({ auth: req.headers.get("Authorization"), host: reqUrl.host });
        return Response.json(
          {
            token_info: {
              id: SAMPLE_UUID,
              browser: "chromium",
              label: "ReaderPod Browser Extension",
              scopes: ["import:write", "highlights:read", "highlights:write"],
              created_at: "2026-12-22T00:00:00Z",
              last_used_at: null,
            },
            user: { email: "qa@example.com" },
          },
          { status: 200 }
        );
      }
      forwardedBodies.push({
        workerSecret: req.headers.get("X-Worker-Secret"),
        auth: req.headers.get("Authorization"),
        body: JSON.parse(await req.text()),
      });
      return Response.json(
        {
          library_item_id: SAMPLE_UUID,
          article_id: SAMPLE_UUID,
          import_status: "ready",
          visibility_zone: "private",
          state: "queue",
          deduplicated: false,
        },
        { status: 201 }
      );
    });
    t.after(() => {
      resetEdgeRateLimitStoreForTests();
      globalThis.fetch = originalFetch;
      setContainerFetchForTests(null);
    });

    const env = {
      WORKER_SHARED_SECRET: "ext-edge-ssot-secret",
      CONTENT_BUCKET: bucket,
    };

    // 1. Unauthenticated import fails closed (401) before touching origin or Django
    const unauth = await worker.fetch(
      new Request("https://getreaderpod.app/v1/extended/extensions/imports", {
        method: "POST",
        headers: { "Content-Type": "application/json", "CF-Connecting-IP": "198.51.100.20" },
        body: JSON.stringify({
          url: "https://open-journal.example.org/essays/public-one",
          capture_mode: "url_only",
        }),
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(unauth.status, 401);
    assert.equal(originFetches, 0);
    assert.equal(forwardedBodies.length, 0);

    // 2. authorized_dom: extracts supplied DOM in-process with visibility_zone="private"
    //    -> ZERO origin fetches AND ZERO Zone A R2 cache reads or writes!
    const privateDomHtml = `<!doctype html><html><head><title>Subscriber Private Briefing</title></head><body><article><h1>Subscriber Private Briefing</h1><p>This member-only text was clipped explicitly by the user inside their own browser session.</p><p>It must never be read from or written into the shared Zone A extraction cache.</p></article></body></html>`;
    const privResp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/extended/extensions/imports", {
        method: "POST",
        headers: {
          Authorization: "Bearer rp_ext_synthetic_token_003",
          "Content-Type": "application/json",
          "Idempotency-Key": "ext-ssot-priv-01",
          "CF-Connecting-IP": "198.51.100.20",
        },
        body: JSON.stringify({
          url: "https://members-only.example.org/briefing-9",
          capture_mode: "authorized_dom",
          dom_html: privateDomHtml,
          pre_extracted: { title: "SPOOFED" },
        }),
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(privResp.status, 201);
    assert.equal(originFetches, 0, "authorized_dom MUST NOT fetch origin over the network");
    assert.deepEqual(
      r2Ops.filter((op) => op.key.startsWith("cache/extract/")),
      [],
      "authorized_dom MUST completely bypass Zone A cache/extract/ R2 reads and writes"
    );
    assert.equal(forwardedBodies.length, 1);
    assert.equal(forwardedBodies[0].workerSecret, "ext-edge-ssot-secret");
    assert.equal(forwardedBodies[0].body.pre_extracted.title, "Subscriber Private Briefing");
    assert.equal(forwardedBodies[0].body.pre_extracted.access_state, "authorized_full");
    assert.equal(forwardedBodies[0].body.pre_extracted.content_format, "markdown_v1");
    assert.ok(forwardedBodies[0].body.pre_extracted.blocks.length >= 2);

    // 3. url_only: strips stray dom_html and extracts via Edge SSOT into Zone A
    const pubResp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/extended/extensions/imports", {
        method: "POST",
        headers: {
          Authorization: "Bearer rp_ext_synthetic_token_003",
          "Content-Type": "application/json",
          "Idempotency-Key": "ext-ssot-pub-01",
          "CF-Connecting-IP": "198.51.100.20",
        },
        body: JSON.stringify({
          url: "https://open-journal.example.org/essays/public-one",
          capture_mode: "url_only",
          dom_html: "<p>stray dom must be stripped</p>",
        }),
      }),
      env,
      { waitUntil() {} }
    );
    assert.equal(pubResp.status, 201);
    assert.equal(originFetches, 1);
    assert.equal(forwardedBodies.length, 2);
    assert.equal(forwardedBodies[1].workerSecret, "ext-edge-ssot-secret");
    assert.equal(forwardedBodies[1].body.dom_html, undefined);
    // Finding #3: Edge SSOT MUST preserve caller's parsedBody.url intact (never clobber with canonical_url)
    assert.equal(
      forwardedBodies[1].body.url,
      "https://open-journal.example.org/essays/public-one",
      "Edge SSOT must NOT overwrite parsedBody.url with extracted canonical_url"
    );
    assert.equal(
      forwardedBodies[1].body.pre_extracted.canonical_url,
      "https://open-journal.example.org/essays/canonical-redirect-target"
    );
    assert.equal(forwardedBodies[1].body.pre_extracted.title, "Public Edge Essay");
    assert.equal(forwardedBodies[1].body.pre_extracted.access_state, "public_full");
    assert.equal(forwardedBodies[1].body.pre_extracted.content_format, "markdown_v1");
    assert.equal(meChecks.length, 2, "Each non-trusted import must verify extension token before Edge extraction");
    assert.deepEqual(
      meChecks.map((m) => m.host),
      ["getreaderpod.app", "getreaderpod.app"],
      "Pre-auth /me request must preserve caller Host instead of hardcoded internal.readerpod.local"
    );
  });

  it("fails closed before Edge origin fetch or R2 work when extension Bearer token is invalid (401), lacks import:write scope (403), or auth verification fails (503/504)", async (t) => {
    resetEdgeRateLimitStoreForTests();
    const r2Ops = [];
    const bucket = {
      async get(key) {
        r2Ops.push({ op: "get", key });
        return null;
      },
      async head(key) {
        r2Ops.push({ op: "head", key });
        return null;
      },
      async put(key) {
        r2Ops.push({ op: "put", key });
        return { key };
      },
      async delete(key) {
        r2Ops.push({ op: "delete", key });
      },
      async list() {
        return { objects: [], truncated: false };
      },
    };

    const originalFetch = globalThis.fetch;
    let originFetches = 0;
    globalThis.fetch = async () => {
      originFetches += 1;
      throw new Error("Origin fetch MUST NOT happen when extension token fails pre-verification");
    };

    let importForwards = 0;
    let meMode = "unauthorized";
    setContainerFetchForTests(async (req) => {
      const reqPath = new URL(req.url).pathname;
      if (req.method === "GET" && reqPath === "/v1/extended/extensions/me") {
        if (meMode === "unauthorized") {
          return Response.json({ error_code: "unauthorized" }, { status: 401 });
        }
        if (meMode === "read_only") {
          return Response.json(
            {
              token_info: {
                id: SAMPLE_UUID,
                browser: "chromium",
                label: "Read-only Extension",
                scopes: ["highlights:read"],
                created_at: "2026-12-22T00:00:00Z",
                last_used_at: null,
              },
              user: { email: "qa@example.com" },
            },
            { status: 200 }
          );
        }
        if (meMode === "malformed_missing_token_info") {
          return Response.json({ scopes: ["import:write"] }, { status: 200 });
        }
        if (meMode === "error") {
          return Response.json({ error_code: "internal_error" }, { status: 500 });
        }
        if (meMode === "timeout") {
          const err = new Error("auth check timed out");
          err.name = "TimeoutError";
          throw err;
        }
      }
      importForwards += 1;
      return Response.json({ ok: true }, { status: 201 });
    });
    t.after(() => {
      resetEdgeRateLimitStoreForTests();
      globalThis.fetch = originalFetch;
      setContainerFetchForTests(null);
    });

    const env = {
      WORKER_SHARED_SECRET: "ext-edge-ssot-secret",
      CONTENT_BUCKET: bucket,
    };
    const extOrigin = "chrome-extension://abcdefghijklmnopabcdefghijklmnop";

    const sendImport = (body, ipSuffix) =>
      worker.fetch(
        new Request("https://getreaderpod.app/v1/extended/extensions/imports", {
          method: "POST",
          headers: {
            Authorization: "Bearer rp_ext_forged_or_revoked_001",
            "Content-Type": "application/json",
            "Idempotency-Key": `ext-fail-closed-${ipSuffix}`,
            "CF-Connecting-IP": `198.51.100.${ipSuffix}`,
            Origin: extOrigin,
          },
          body: JSON.stringify(body),
        }),
        env,
        { waitUntil() {} }
      );

    // 1. Invalid/revoked token (401) blocks BOTH url_only and authorized_dom with 0 origin/R2/import calls
    meMode = "unauthorized";
    for (const payload of [
      { url: "https://open-journal.example.org/essays/blocked-1", capture_mode: "url_only" },
      {
        url: "https://members-only.example.org/blocked-2",
        capture_mode: "authorized_dom",
        dom_html: "<article><h1>Secret</h1><p>Should not be parsed for an invalid token.</p></article>",
      },
    ]) {
      const resp = await sendImport(payload, "41");
      assert.equal(resp.status, 401);
      assert.equal((await resp.json()).error_code, "unauthorized");
      assert.equal(resp.headers.get("Cache-Control"), "private, no-store");
      assert.equal(resp.headers.get("Access-Control-Allow-Origin"), extOrigin);
    }

    // 2. Token without import:write scope fails closed with 403 insufficient_scope
    meMode = "read_only";
    const forbidden = await sendImport(
      { url: "https://open-journal.example.org/essays/blocked-3", capture_mode: "url_only" },
      "42"
    );
    assert.equal(forbidden.status, 403);
    assert.equal((await forbidden.json()).error_code, "insufficient_scope");
    assert.equal(forbidden.headers.get("Cache-Control"), "private, no-store");

    // 3. Malformed /me response missing nested token_info.scopes fails closed with 403
    meMode = "malformed_missing_token_info";
    const malformed = await sendImport(
      { url: "https://open-journal.example.org/essays/blocked-3b", capture_mode: "url_only" },
      "45"
    );
    assert.equal(malformed.status, 403);
    assert.equal((await malformed.json()).error_code, "insufficient_scope");

    // 4. Upstream Django 500 during auth check fails closed with 503
    meMode = "error";
    const unavailable = await sendImport(
      { url: "https://open-journal.example.org/essays/blocked-4", capture_mode: "url_only" },
      "43"
    );
    assert.equal(unavailable.status, 503);
    assert.equal((await unavailable.json()).error_code, "auth_verification_unavailable");

    // 5. Upstream Django timeout during auth check fails closed with 504
    meMode = "timeout";
    const timedOut = await sendImport(
      { url: "https://open-journal.example.org/essays/blocked-5", capture_mode: "url_only" },
      "44"
    );
    assert.equal(timedOut.status, 504);
    assert.equal((await timedOut.json()).error_code, "upstream_timeout");

    assert.equal(originFetches, 0, "Zero origin fetches permitted for failed/unauthorized tokens");
    assert.equal(r2Ops.length, 0, "Zero R2 reads or writes permitted for failed/unauthorized tokens");
    assert.equal(importForwards, 0, "Django /imports must never be invoked when pre-check fails");
  });

  it("returns 504 upstream_timeout instead of uncaught 500 when Django container times out on extension imports", async (t) => {
    resetEdgeRateLimitStoreForTests();
    setContainerFetchForTests(async (req) => {
      if (req.method === "GET" && new URL(req.url).pathname === "/v1/extended/extensions/me") {
        return Response.json(
          {
            token_info: {
              id: SAMPLE_UUID,
              browser: "chromium",
              label: "ReaderPod Browser Extension",
              scopes: ["import:write"],
              created_at: "2026-12-22T00:00:00Z",
              last_used_at: null,
            },
            user: { email: "qa@example.com" },
          },
          { status: 200 }
        );
      }
      const err = new Error("upstream timed out");
      err.name = "TimeoutError";
      throw err;
    });
    t.after(() => {
      resetEdgeRateLimitStoreForTests();
      setContainerFetchForTests(null);
    });

    const resp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/extended/extensions/imports", {
        method: "POST",
        headers: {
          Authorization: "Bearer rp_ext_synthetic_token_004",
          "Content-Type": "application/json",
          "Idempotency-Key": "ext-ssot-timeout-01",
          "CF-Connecting-IP": "198.51.100.30",
          Origin: "chrome-extension://abcdefghijklmnopabcdefghijklmnop",
        },
        body: JSON.stringify({
          url: "https://members-only.example.org/timeout-case",
          capture_mode: "authorized_dom",
          dom_html: "<article><h1>Timed Out</h1><p>Content body for timeout test.</p></article>",
        }),
      }),
      { WORKER_SHARED_SECRET: "ext-edge-ssot-secret" },
      { waitUntil() {} }
    );
    assert.equal(resp.status, 504);
    const body = await resp.json();
    assert.equal(body.error_code, "upstream_timeout");
    assert.equal(resp.headers.get("Cache-Control"), "private, no-store");
    assert.equal(
      resp.headers.get("Access-Control-Allow-Origin"),
      "chrome-extension://abcdefghijklmnopabcdefghijklmnop"
    );
  });

  it("enforces strict Staging vs Production CORS isolation with zero wildcards and forwards READERPOD_ENVIRONMENT to Django container", async () => {
    const stagingOrigin = "https://readerpod-web-staging.orvilo-preview.workers.dev";
    const prodAppOrigin = "https://app.getreaderpod.app";
    const prodRootOrigin = "https://getreaderpod.app";
    const evilWorkersOrigin = "https://evil.orvilo-preview.workers.dev";
    const extOrigin = "chrome-extension://abcdefghijklmnopabcdefghijklmnop";
    const localOrigin = "http://localhost:5173";

    const stagingEnv = {
      READERPOD_ENVIRONMENT: "staging",
      CLERK_ISSUER: "https://clerk.staging.example",
    };
    const prodEnv = {
      READERPOD_ENVIRONMENT: "production",
      CLERK_ISSUER: "https://clerk.getreaderpod.app",
    };

    // 1. Staging accepts exact staging origin, extension origin, and local loopback;
    //    strictly rejects prod origins and any other *.workers.dev origin
    for (const okOrigin of [stagingOrigin, extOrigin, localOrigin]) {
      const preflight = await worker.fetch(
        new Request("https://readerpod-staging.orvilo-preview.workers.dev/v1/extended/extensions/oauth/authorize", {
          method: "OPTIONS",
          headers: { Origin: okOrigin },
        }),
        stagingEnv,
        { waitUntil() {} }
      );
      assert.equal(preflight.status, 204, `Staging must allow ${okOrigin}`);
      assert.equal(preflight.headers.get("Access-Control-Allow-Origin"), okOrigin);
    }

    for (const badOrigin of [
      prodAppOrigin,
      prodRootOrigin,
      evilWorkersOrigin,
      "https://readerpod-web-staging.orvilo-preview.workers.dev:8443",
      "https://*.orvilo-preview.workers.dev",
    ]) {
      assert.equal(
        resolveAllowedCorsOrigin(
          new Request("https://readerpod-staging.orvilo-preview.workers.dev/v1/library/items", {
            headers: { Origin: badOrigin },
          }),
          stagingEnv
        ),
        null,
        `Staging must reject ${badOrigin}`
      );
      const preflight = await worker.fetch(
        new Request("https://readerpod-staging.orvilo-preview.workers.dev/v1/library/items", {
          method: "OPTIONS",
          headers: { Origin: badOrigin },
        }),
        stagingEnv,
        { waitUntil() {} }
      );
      assert.equal(preflight.status, 403, `Staging OPTIONS must return 403 for ${badOrigin}`);
      assert.equal(preflight.headers.get("Access-Control-Allow-Origin"), null);
    }

    // 2. Production accepts exact prod origins & extension origin; strictly rejects staging, *.workers.dev, and localhost
    for (const okOrigin of [prodAppOrigin, prodRootOrigin, extOrigin]) {
      const preflight = await worker.fetch(
        new Request("https://getreaderpod.app/v1/extended/extensions/oauth/authorize", {
          method: "OPTIONS",
          headers: { Origin: okOrigin },
        }),
        prodEnv,
        { waitUntil() {} }
      );
      assert.equal(preflight.status, 204, `Production must allow ${okOrigin}`);
      assert.equal(preflight.headers.get("Access-Control-Allow-Origin"), okOrigin);
    }

    for (const badOrigin of [stagingOrigin, evilWorkersOrigin, localOrigin, "https://*.workers.dev"]) {
      assert.equal(
        resolveAllowedCorsOrigin(
          new Request("https://getreaderpod.app/v1/library/items", {
            headers: { Origin: badOrigin },
          }),
          prodEnv
        ),
        null,
        `Production must reject ${badOrigin}`
      );
      const preflight = await worker.fetch(
        new Request("https://getreaderpod.app/v1/library/items", {
          method: "OPTIONS",
          headers: { Origin: badOrigin },
        }),
        prodEnv,
        { waitUntil() {} }
      );
      assert.equal(preflight.status, 403, `Production OPTIONS must return 403 for ${badOrigin}`);
      assert.equal(preflight.headers.get("Access-Control-Allow-Origin"), null);
    }

    // 3. DjangoBackendContainer forwards READERPOD_ENVIRONMENT & READERPOD_EXTENSION_ALLOWED_CALLBACK_ORIGINS
    const stagingContainer = new DjangoBackendContainer(
      {},
      {
        READERPOD_ENVIRONMENT: "staging",
        STAGING_EXPECTED_DB_BRANCH_HOST_SUBSTRING: "11y9icfa49xj",
        DATABASE_URL: "postgres://user:pass@11y9icfa49xj.us-east-1.pg.psdb.cloud:5432/postgres",
        READERPOD_EXTENSION_ALLOWED_CALLBACK_ORIGINS: "https://preview.example.org",
      }
    );
    assert.equal(stagingContainer.envVars.READERPOD_ENVIRONMENT, "staging");
    assert.equal(
      stagingContainer.envVars.READERPOD_EXTENSION_ALLOWED_CALLBACK_ORIGINS,
      "https://preview.example.org"
    );
  });
});
