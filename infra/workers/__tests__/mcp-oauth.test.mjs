import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";

import worker, {
  resetClerkJwksCacheForTests,
  resetProductAdmissionCacheForTests,
  setClerkJwtVerifierForTests,
  setContainerFetchForTests,
  verifyOptionalEdgeAuth,
} from "../index.ts";
import { handleFolioMemoryRoute } from "../folio-memory.ts";
import { handleForwardingInbox, handleIntegrationsRoute, sha256Hex, verifyClerkJWT } from "../integrations.ts";
import {
  buildMcpResourceMetadataUrl,
  buildMcpWwwAuthenticateHeader,
  DEFAULT_MCP_RESOURCE_URL,
  handleOAuthProtectedResourceMetadata,
  MCP_PROTECTED_RESOURCE_ROOT_PATH,
  MCP_PROTECTED_RESOURCE_SCOPED_PATH,
  resolveCanonicalMcpResourceUrl,
  verifyMcpOAuthJwt,
} from "../mcp-oauth.ts";
import { handleMcpRequest, MCP_DEFAULT_PROTOCOL_VERSION, MCP_SUPPORTED_PROTOCOL_VERSIONS } from "../mcp-server.ts";
import { isBackendReservedPath } from "../ploy-proxy.ts";
import { isProductOperatorRequest } from "../product-access.ts";

const CLERK_ISSUER = "https://clerk.getreaderpod.app";
const CLERK_JWKS_URL = `${CLERK_ISSUER}/.well-known/jwks.json`;
const EXPECTED_RESOURCE_METADATA_URL = "https://getreaderpod.app/.well-known/oauth-protected-resource/v1/mcp";
const WORKER_SECRET = "spec009-edge-worker-secret";

function toBase64Url(input) {
  const buf = typeof input === "string" ? Buffer.from(input, "utf8") : Buffer.from(input);
  return buf.toString("base64").replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

async function generateRs256Key(kid) {
  const keyPair = await crypto.subtle.generateKey(
    {
      name: "RSASSA-PKCS1-v1_5",
      modulusLength: 2048,
      publicExponent: new Uint8Array([1, 0, 1]),
      hash: "SHA-256",
    },
    true,
    ["sign", "verify"]
  );
  const publicJwk = await crypto.subtle.exportKey("jwk", keyPair.publicKey);
  return {
    kid,
    privateKey: keyPair.privateKey,
    publicJwk: { ...publicJwk, kid, use: "sig", alg: "RS256" },
    async sign(payload, headerOverrides = {}) {
      const header = { alg: "RS256", typ: "JWT", kid, ...headerOverrides };
      const headerB64 = toBase64Url(JSON.stringify(header));
      const payloadB64 = toBase64Url(JSON.stringify(payload));
      const sig = await crypto.subtle.sign(
        "RSASSA-PKCS1-v1_5",
        keyPair.privateKey,
        new TextEncoder().encode(`${headerB64}.${payloadB64}`)
      );
      return `${headerB64}.${payloadB64}.${toBase64Url(new Uint8Array(sig))}`;
    },
  };
}

function createTrackedBucket(initialEntries = []) {
  const store = new Map(initialEntries);
  const ops = { get: [], put: [], delete: [] };
  return {
    store,
    ops,
    async get(key) {
      ops.get.push(key);
      const raw = store.get(key);
      if (raw === undefined) return null;
      return {
        key,
        async text() {
          return raw;
        },
        async json() {
          return JSON.parse(raw);
        },
      };
    },
    async put(key, value) {
      ops.put.push(key);
      store.set(key, typeof value === "string" ? value : new TextDecoder().decode(value));
    },
    async delete(key) {
      ops.delete.push(key);
      store.delete(key);
    },
  };
}

function makeOwnerReceiptResponse() {
  return new Response(null, {
    status: 204,
    headers: {
      "Cache-Control": "private, no-store",
      Vary: "Authorization",
      "X-ReaderPod-Product-Admission": "readerpod-existing-owner-v1",
    },
  });
}

describe("Spec 009: MCP OAuth 2.1, RFC 9728 Metadata, Audience Isolation & PAT/CLI Retirement", () => {
  it("serves RFC 9728 Protected Resource Metadata on both paths, honors CORS/methods, never reflects untrusted Host, and fails closed on missing CLERK_ISSUER", async (t) => {
    const originalFetch = globalThis.fetch;
    t.mock.method(globalThis, "fetch", async () => {
      throw new Error("RFC 9728 metadata must never make outbound or Ploy proxy fetches");
    });
    t.after(() => {
      globalThis.fetch = originalFetch;
    });

    const env = { CLERK_ISSUER };

    for (const pathname of [MCP_PROTECTED_RESOURCE_ROOT_PATH, MCP_PROTECTED_RESOURCE_SCOPED_PATH]) {
      assert.equal(isBackendReservedPath(pathname), true, `${pathname} must stay reserved off Ploy proxy`);

      const getResp = await worker.fetch(
        new Request(`https://untrusted-host.attacker.example${pathname}`, {
          method: "GET",
          headers: { Host: "untrusted-host.attacker.example" },
        }),
        env,
        {}
      );
      assert.equal(getResp.status, 200, pathname);
      assert.equal(getResp.headers.get("Content-Type"), "application/json; charset=utf-8");
      assert.equal(getResp.headers.get("Cache-Control"), "public, max-age=300");
      assert.equal(getResp.headers.get("Access-Control-Allow-Origin"), "*");
      const body = await getResp.json();
      assert.deepEqual(body, {
        resource: DEFAULT_MCP_RESOURCE_URL,
        authorization_servers: [CLERK_ISSUER],
        bearer_methods_supported: ["header"],
        scopes_supported: ["openid", "profile", "email"],
        resource_name: "ReaderPod MCP Server",
        resource_documentation: "https://getreaderpod.app/support",
      });

      const headResp = await worker.fetch(
        new Request(`https://getreaderpod.app${pathname}`, { method: "HEAD" }),
        env,
        {}
      );
      assert.equal(headResp.status, 200);
      assert.equal(await headResp.text(), "");
      assert.equal(headResp.headers.get("Cache-Control"), "public, max-age=300");

      const optionsResp = await worker.fetch(
        new Request(`https://getreaderpod.app${pathname}`, { method: "OPTIONS" }),
        env,
        {}
      );
      assert.equal(optionsResp.status, 204);
      assert.equal(optionsResp.headers.get("Access-Control-Allow-Origin"), "*");
      assert.equal(optionsResp.headers.get("Access-Control-Allow-Methods"), "GET, HEAD, OPTIONS");

      const postResp = await worker.fetch(
        new Request(`https://getreaderpod.app${pathname}`, { method: "POST" }),
        env,
        {}
      );
      assert.equal(postResp.status, 405);
      assert.equal(postResp.headers.get("Allow"), "GET, HEAD, OPTIONS");
    }

    // Missing or invalid CLERK_ISSUER -> fail closed 503 with Cache-Control: no-store
    for (const badEnv of [{}, { CLERK_ISSUER: "" }, { CLERK_ISSUER: "http://evil.example" }, { CLERK_ISSUER: "https://evil.example/path" }]) {
      const resp = handleOAuthProtectedResourceMetadata(
        new Request("https://getreaderpod.app/.well-known/oauth-protected-resource/v1/mcp"),
        badEnv
      );
      assert.equal(resp.status, 503);
      assert.equal(resp.headers.get("Cache-Control"), "no-store");
    }

    // Canonical MCP_RESOURCE_URL validation
    assert.equal(resolveCanonicalMcpResourceUrl({ MCP_RESOURCE_URL: "https://staging.getreaderpod.app/v1/mcp/" }), "https://staging.getreaderpod.app/v1/mcp");
    assert.equal(resolveCanonicalMcpResourceUrl({ MCP_RESOURCE_URL: "http://127.0.0.1:8787/v1/mcp" }), "http://127.0.0.1:8787/v1/mcp");
    assert.equal(resolveCanonicalMcpResourceUrl({ MCP_RESOURCE_URL: "http://evil.example/v1/mcp" }), DEFAULT_MCP_RESOURCE_URL);
    assert.equal(resolveCanonicalMcpResourceUrl({ MCP_RESOURCE_URL: "https://user:pass@getreaderpod.app/v1/mcp" }), DEFAULT_MCP_RESOURCE_URL);
    assert.equal(buildMcpResourceMetadataUrl(DEFAULT_MCP_RESOURCE_URL), EXPECTED_RESOURCE_METADATA_URL);
    assert.equal(
      buildMcpWwwAuthenticateHeader(DEFAULT_MCP_RESOURCE_URL),
      `Bearer resource_metadata="${EXPECTED_RESOURCE_METADATA_URL}"`
    );
  });

  it("enforces strict RS256 OAuth 2.1 JWT validation (iss, aud string & array, exp, nbf, alg, sig, key rotation, sub) and RFC 9728 WWW-Authenticate on every /v1/mcp 401", async (t) => {
    resetClerkJwksCacheForTests();
    resetProductAdmissionCacheForTests();
    setClerkJwtVerifierForTests(null);

    const key1 = await generateRs256Key("kid_oauth_1");
    const key2 = await generateRs256Key("kid_oauth_2");
    let activeKeys = [key1.publicJwk];
    let jwksFetchCount = 0;

    t.mock.method(globalThis, "fetch", async (input) => {
      const target = typeof input === "string" ? input : input.url;
      if (target === CLERK_JWKS_URL) {
        jwksFetchCount += 1;
        return Response.json({ keys: activeKeys });
      }
      throw new Error(`Unexpected outbound fetch: ${target}`);
    });
    t.after(() => {
      resetClerkJwksCacheForTests();
      resetProductAdmissionCacheForTests();
      setContainerFetchForTests(null);
    });

    const nowSec = Math.floor(Date.now() / 1000);
    const env = {
      CLERK_ISSUER,
      CLERK_JWKS_URL,
      WORKER_SHARED_SECRET: WORKER_SECRET,
    };

    // 1. Missing Authorization across GET / POST / DELETE -> 401 with RFC 9728 WWW-Authenticate
    for (const method of ["GET", "POST", "DELETE"]) {
      const resp = await worker.fetch(
        new Request("https://getreaderpod.app/v1/mcp", { method }),
        env,
        {}
      );
      assert.equal(resp.status, 401, `${method} /v1/mcp without auth must 401`);
      assert.equal(
        resp.headers.get("WWW-Authenticate"),
        `Bearer resource_metadata="${EXPECTED_RESOURCE_METADATA_URL}"`
      );
      assert.equal(resp.headers.get("Cache-Control"), "private, no-store");
      assert.equal(resp.headers.get("Vary"), "Authorization");
    }

    // 2. Valid string `aud` and array `aud` accepted
    const validStringAudJwt = await key1.sign({
      sub: "user_oauth_alice",
      iss: CLERK_ISSUER,
      aud: DEFAULT_MCP_RESOURCE_URL,
      exp: nowSec + 300,
      nbf: nowSec - 5,
    });
    const r1 = await verifyMcpOAuthJwt(validStringAudJwt, env);
    assert.equal(r1.ok, true);
    if (r1.ok) assert.equal(r1.sub, "user_oauth_alice");

    const validArrayAudJwt = await key1.sign({
      sub: "user_oauth_bob",
      iss: CLERK_ISSUER,
      aud: ["https://other.example/resource", DEFAULT_MCP_RESOURCE_URL],
      exp: nowSec + 300,
    });
    const r2 = await verifyMcpOAuthJwt(validArrayAudJwt, env);
    assert.equal(r2.ok, true);
    if (r2.ok) assert.equal(r2.sub, "user_oauth_bob");

    // 3. Key rotation: kid_oauth_2 triggers single JWKS refresh and succeeds
    activeKeys = [key1.publicJwk, key2.publicJwk];
    const rotatedJwt = await key2.sign({
      sub: "user_oauth_rotated",
      iss: CLERK_ISSUER,
      aud: DEFAULT_MCP_RESOURCE_URL,
      exp: nowSec + 300,
    });
    const beforeRefresh = jwksFetchCount;
    const rotatedResult = await verifyMcpOAuthJwt(rotatedJwt, env);
    assert.equal(rotatedResult.ok, true);
    assert.equal(jwksFetchCount, beforeRefresh + 1, "Key rotation must refresh JWKS once");

    // 4. Negative cases MUST all fail closed with 401 + RFC 9728 WWW-Authenticate error="invalid_token"
    const missingAudJwt = await key1.sign({
      sub: "user_session_only",
      sid: "sess_interactive_1",
      iss: CLERK_ISSUER,
      exp: nowSec + 300,
    });
    const wrongAudJwt = await key1.sign({
      sub: "user_oauth_alice",
      iss: CLERK_ISSUER,
      aud: "https://other.example/mcp",
      exp: nowSec + 300,
    });
    const trailingSlashAudJwt = await key1.sign({
      sub: "user_oauth_alice",
      iss: CLERK_ISSUER,
      aud: `${DEFAULT_MCP_RESOURCE_URL}/`,
      exp: nowSec + 300,
    });
    const wrongIssJwt = await key1.sign({
      sub: "user_oauth_alice",
      iss: "https://wrong.clerk.accounts.dev",
      aud: DEFAULT_MCP_RESOURCE_URL,
      exp: nowSec + 300,
    });
    const expiredJwt = await key1.sign({
      sub: "user_oauth_alice",
      iss: CLERK_ISSUER,
      aud: DEFAULT_MCP_RESOURCE_URL,
      exp: nowSec - 10,
    });
    const futureNbfJwt = await key1.sign({
      sub: "user_oauth_alice",
      iss: CLERK_ISSUER,
      aud: DEFAULT_MCP_RESOURCE_URL,
      exp: nowSec + 600,
      nbf: nowSec + 120,
    });
    const traversalSubJwt = await key1.sign({
      sub: "../etc/passwd",
      iss: CLERK_ISSUER,
      aud: DEFAULT_MCP_RESOURCE_URL,
      exp: nowSec + 300,
    });
    const hs256Jwt = `${toBase64Url(JSON.stringify({ alg: "HS256", typ: "JWT" }))}.${toBase64Url(
      JSON.stringify({ sub: "user_oauth_alice", iss: CLERK_ISSUER, aud: DEFAULT_MCP_RESOURCE_URL, exp: nowSec + 300 })
    )}.invalidsig`;
    const noneAlgJwt = `${toBase64Url(JSON.stringify({ alg: "none", typ: "JWT" }))}.${toBase64Url(
      JSON.stringify({ sub: "user_oauth_alice", iss: CLERK_ISSUER, aud: DEFAULT_MCP_RESOURCE_URL, exp: nowSec + 300 })
    )}.sig`;
    const tamperedSigJwt = `${validStringAudJwt.slice(0, -6)}AAAAAA`;

    const legacyPat = "rp_live_legacy_seeded_0123456789abcdef";
    const legacyPatHash = await sha256Hex(legacyPat);
    const trackedBucket = createTrackedBucket([
      [
        `integrations/token-index/${legacyPatHash}.json`,
        JSON.stringify({ user_id: "user_legacy", token_id: "tok_1", scopes: ["read", "write"] }),
      ],
      [
        "integrations/tokens/user_legacy.json",
        JSON.stringify({ tokens: [{ id: "tok_1", token_hash: legacyPatHash, scopes: ["read", "write"], revoked_at: null }] }),
      ],
    ]);

    const rejectedTokens = [
      ["missing_aud_session_jwt", missingAudJwt],
      ["wrong_aud", wrongAudJwt],
      ["trailing_slash_aud", trailingSlashAudJwt],
      ["wrong_iss", wrongIssJwt],
      ["expired", expiredJwt],
      ["future_nbf", futureNbfJwt],
      ["traversal_sub", traversalSubJwt],
      ["hs256", hs256Jwt],
      ["alg_none", noneAlgJwt],
      ["tampered_sig", tamperedSigJwt],
      ["retired_rp_live", legacyPat],
      ["retired_rp_pat", "rp_pat_legacy_0123456789abcdef"],
    ];

    for (const [label, tok] of rejectedTokens) {
      const resp = await worker.fetch(
        new Request("https://getreaderpod.app/v1/mcp", {
          method: "POST",
          headers: {
            Authorization: `Bearer ${tok}`,
            "Content-Type": "application/json",
          },
          body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} }),
        }),
        { ...env, CONTENT_BUCKET: trackedBucket },
        {}
      );
      assert.equal(resp.status, 401, `${label} must be rejected with 401`);
      const wwwAuth = resp.headers.get("WWW-Authenticate") || "";
      assert.ok(wwwAuth.includes('error="invalid_token"'), `${label}: missing invalid_token in ${wwwAuth}`);
      assert.ok(
        wwwAuth.includes(`resource_metadata="${EXPECTED_RESOURCE_METADATA_URL}"`),
        `${label}: missing resource_metadata in ${wwwAuth}`
      );
      assert.equal(resp.headers.get("Cache-Control"), "private, no-store");
    }

    assert.equal(trackedBucket.ops.get.length, 0, "Rejected PATs/tokens must perform ZERO R2 reads");
    assert.equal(trackedBucket.ops.put.length, 0, "Rejected PATs/tokens must perform ZERO R2 writes");

    // 5. CLERK_ISSUER unset on /v1/mcp -> fails closed (401)
    const unsetIssuerResp = await handleMcpRequest(
      new Request("https://getreaderpod.app/v1/mcp", {
        method: "POST",
        headers: { Authorization: `Bearer ${validStringAudJwt}`, "Content-Type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" }),
      }),
      { CLERK_JWKS_URL }
    );
    assert.equal(unsetIssuerResp.status, 401);
  });

  it("enforces existing-owner admission on /v1/mcp without forwarding OAuth Authorization header and strips OAuth Authorization on internal tool calls", async (t) => {
    resetClerkJwksCacheForTests();
    resetProductAdmissionCacheForTests();
    setClerkJwtVerifierForTests(null);

    const key = await generateRs256Key("kid_admission_1");
    t.mock.method(globalThis, "fetch", async (input) => {
      const target = typeof input === "string" ? input : input.url;
      if (target === CLERK_JWKS_URL) return Response.json({ keys: [key.publicJwk] });
      throw new Error(`Unexpected fetch: ${target}`);
    });
    t.after(() => {
      resetClerkJwksCacheForTests();
      resetProductAdmissionCacheForTests();
      setContainerFetchForTests(null);
    });

    const nowSec = Math.floor(Date.now() / 1000);
    const activeToken = await key.sign({
      sub: "user_active_owner",
      iss: CLERK_ISSUER,
      aud: DEFAULT_MCP_RESOURCE_URL,
      exp: nowSec + 300,
    });
    const unprovisionedToken = await key.sign({
      sub: "user_unprovisioned_owner",
      iss: CLERK_ISSUER,
      aud: DEFAULT_MCP_RESOURCE_URL,
      exp: nowSec + 300,
    });

    const capturedDjangoCalls = [];
    const cancelledBodies = [];
    const makeTrackedErrorResponse = (status, label) => {
      const stream = new ReadableStream({
        start(controller) {
          controller.enqueue(new TextEncoder().encode(JSON.stringify({ detail: label })));
          controller.close();
        },
        cancel() {
          cancelledBodies.push({ status, label });
        },
      });
      return new Response(stream, {
        status,
        headers: { "Content-Type": "application/json" },
      });
    };
    let admissionMode = "normal";
    setContainerFetchForTests(async (req) => {
      const url = new URL(req.url);
      capturedDjangoCalls.push({
        method: req.method,
        pathname: url.pathname,
        authorization: req.headers.get("Authorization"),
        workerSecret: req.headers.get("X-Worker-Secret"),
        apiUserId: req.headers.get("X-ReaderPod-Api-User-Id"),
      });

      if (url.pathname === "/v1/internal/accounts/product-session") {
        if (admissionMode === "unavailable") {
          throw new Error("Django container unreachable");
        }
        if (admissionMode === "error_500") {
          return makeTrackedErrorResponse(500, "internal_error");
        }
        if (req.headers.get("X-ReaderPod-Api-User-Id") === "user_active_owner") {
          return makeOwnerReceiptResponse();
        }
        return makeTrackedErrorResponse(401, "unauthorized_owner");
      }
      if (url.pathname === "/v1/library/items") {
        return Response.json({ items: [], next_cursor: null });
      }
      return new Response("Not Found", { status: 404 });
    });

    const env = {
      CLERK_ISSUER,
      CLERK_JWKS_URL,
      WORKER_SHARED_SECRET: WORKER_SECRET,
    };

    // 1. Unprovisioned / erased owner -> 401 with RFC 9728 WWW-Authenticate AND upstream body stream cancelled
    const unprovResp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/mcp", {
        method: "POST",
        headers: { Authorization: `Bearer ${unprovisionedToken}`, "Content-Type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} }),
      }),
      env,
      {}
    );
    assert.equal(unprovResp.status, 401);
    assert.ok((unprovResp.headers.get("WWW-Authenticate") || "").includes(`resource_metadata="${EXPECTED_RESOURCE_METADATA_URL}"`));
    assert.equal(capturedDjangoCalls[0].pathname, "/v1/internal/accounts/product-session");
    assert.equal(capturedDjangoCalls[0].authorization, null, "Admission check MUST NOT forward OAuth Authorization header");
    assert.equal(capturedDjangoCalls[0].workerSecret, WORKER_SECRET);
    assert.equal(capturedDjangoCalls[0].apiUserId, "user_unprovisioned_owner");
    assert.deepEqual(cancelledBodies, [{ status: 401, label: "unauthorized_owner" }], "401 admission body stream must be cancelled");

    // 2a. Django 500 error during admission -> 503 fail-closed AND upstream body stream cancelled
    admissionMode = "error_500";
    const err500Resp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/mcp", {
        method: "POST",
        headers: { Authorization: `Bearer ${activeToken}`, "Content-Type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 20, method: "initialize", params: {} }),
      }),
      env,
      {}
    );
    assert.equal(err500Resp.status, 503);
    assert.deepEqual(
      cancelledBodies,
      [
        { status: 401, label: "unauthorized_owner" },
        { status: 500, label: "internal_error" },
      ],
      "500 admission body stream must be cancelled"
    );

    // 2b. Django unreachable during admission -> 503 fail-closed
    admissionMode = "unavailable";
    const outageResp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/mcp", {
        method: "POST",
        headers: { Authorization: `Bearer ${activeToken}`, "Content-Type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 2, method: "initialize", params: {} }),
      }),
      env,
      {}
    );
    assert.equal(outageResp.status, 503);

    // 3. Active owner -> initialize negotiates 2025-06-18 default, and tools/call forwards ONLY internal Edge identity
    admissionMode = "normal";
    const initResp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/mcp", {
        method: "POST",
        headers: { Authorization: `Bearer ${activeToken}`, "Content-Type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 3, method: "initialize", params: {} }),
      }),
      env,
      {}
    );
    assert.equal(initResp.status, 200);
    const initBody = await initResp.json();
    assert.equal(initBody.result.protocolVersion, MCP_DEFAULT_PROTOCOL_VERSION);
    assert.equal(MCP_DEFAULT_PROTOCOL_VERSION, "2025-06-18");
    assert.deepEqual([...MCP_SUPPORTED_PROTOCOL_VERSIONS], ["2025-06-18", "2025-03-26", "2024-11-05"]);

    const searchResp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/mcp", {
        method: "POST",
        headers: { Authorization: `Bearer ${activeToken}`, "Content-Type": "application/json" },
        body: JSON.stringify({
          jsonrpc: "2.0",
          id: 4,
          method: "tools/call",
          params: { name: "search_library", arguments: { query: "systems" } },
        }),
      }),
      env,
      {}
    );
    assert.equal(searchResp.status, 200);
    const libraryCall = capturedDjangoCalls.find((c) => c.pathname === "/v1/library/items");
    assert.ok(libraryCall, "search_library must invoke internal Django /v1/library/items");
    assert.equal(libraryCall.authorization, null, "Internal MCP tool subrequests MUST strip caller OAuth Authorization");
    assert.equal(libraryCall.workerSecret, WORKER_SECRET);
    assert.equal(libraryCall.apiUserId, "user_active_owner");
  });

  it("enforces fail-closed MCP-audience isolation across ALL non-MCP Edge auth call sites", async (t) => {
    resetClerkJwksCacheForTests();
    resetProductAdmissionCacheForTests();
    setClerkJwtVerifierForTests(null);

    const key = await generateRs256Key("kid_iso_1");
    t.mock.method(globalThis, "fetch", async (input) => {
      const target = typeof input === "string" ? input : input.url;
      if (target === CLERK_JWKS_URL) return Response.json({ keys: [key.publicJwk] });
      throw new Error(`Unexpected fetch: ${target}`);
    });
    let djangoCalls = 0;
    setContainerFetchForTests(async () => {
      djangoCalls += 1;
      return Response.json({ ok: true });
    });
    t.after(() => {
      resetClerkJwksCacheForTests();
      resetProductAdmissionCacheForTests();
      setContainerFetchForTests(null);
    });

    const nowSec = Math.floor(Date.now() / 1000);
    const mcpOnlyJwt = await key.sign({
      sub: "user_mcp_isolated",
      sid: "sess_even_if_present",
      iss: CLERK_ISSUER,
      aud: DEFAULT_MCP_RESOURCE_URL,
      exp: nowSec + 300,
    });
    const mcpArrayOnlyJwt = await key.sign({
      sub: "user_mcp_isolated",
      sid: "sess_even_if_present",
      iss: CLERK_ISSUER,
      aud: [DEFAULT_MCP_RESOURCE_URL],
      exp: nowSec + 300,
    });
    const mcpMultiAudJwt = await key.sign({
      sub: "user_mcp_isolated",
      sid: "sess_even_if_present",
      iss: CLERK_ISSUER,
      aud: [DEFAULT_MCP_RESOURCE_URL, "https://other.example/resource"],
      exp: nowSec + 300,
    });
    const mcpTrailingSlashAudJwt = await key.sign({
      sub: "user_mcp_isolated",
      sid: "sess_even_if_present",
      iss: CLERK_ISSUER,
      aud: `${DEFAULT_MCP_RESOURCE_URL}/`,
      exp: nowSec + 300,
    });
    const mcpMultiTrailingSlashAudJwt = await key.sign({
      sub: "user_mcp_isolated",
      sid: "sess_even_if_present",
      iss: CLERK_ISSUER,
      aud: ["https://other.example/resource", `${DEFAULT_MCP_RESOURCE_URL}///`],
      exp: nowSec + 300,
    });

    const env = {
      CLERK_ISSUER,
      CLERK_JWKS_URL,
      WORKER_SHARED_SECRET: WORKER_SECRET,
      EDGE_REQUIRE_AUTH: "true",
      CONTENT_BUCKET: createTrackedBucket(),
    };

    // Direct verifyClerkJWT default rejection (single, array, multi-audience, and trailing-slash variants)
    const isolatedTokens = [
      ["single", mcpOnlyJwt],
      ["single_array", mcpArrayOnlyJwt],
      ["multi_audience_array", mcpMultiAudJwt],
      ["trailing_slash", mcpTrailingSlashAudJwt],
      ["multi_audience_trailing_slash", mcpMultiTrailingSlashAudJwt],
    ];
    for (const [label, tok] of isolatedTokens) {
      const res = await verifyClerkJWT(tok, env);
      assert.equal(res.ok, false, `verifyClerkJWT must reject ${label} MCP token by default`);
      assert.equal(res.reason, "mcp_audience_not_allowed", label);
    }

    // Verify multi-audience & trailing-slash MCP tokens also fail closed across all non-MCP call sites
    for (const [label, tok] of [
      ["multi_audience_array", mcpMultiAudJwt],
      ["trailing_slash", mcpTrailingSlashAudJwt],
    ]) {
      const nonMcpChecks = [
        worker.fetch(
          new Request("https://getreaderpod.app/v1/library/items", {
            headers: { Authorization: `Bearer ${tok}` },
          }),
          env,
          {}
        ),
        worker.fetch(
          new Request("https://getreaderpod.app/v1/users/session/initialize", {
            method: "POST",
            headers: { Authorization: `Bearer ${tok}`, "Content-Type": "application/json" },
            body: "{}",
          }),
          env,
          {}
        ),
        handleForwardingInbox(
          new Request("https://getreaderpod.app/v1/integrations/forwarding/inbox", {
            headers: { Authorization: `Bearer ${tok}` },
          }),
          env,
          { fetchBackend: async () => Response.json({ ok: true }) }
        ),
        handleFolioMemoryRoute(
          new Request("https://getreaderpod.app/v1/folio/memory", {
            headers: { Authorization: `Bearer ${tok}` },
          }),
          env
        ),
        worker.fetch(
          new Request("https://getreaderpod.app/v1/discover/reading-events", {
            method: "POST",
            headers: { Authorization: `Bearer ${tok}`, "Content-Type": "application/json" },
            body: JSON.stringify({
              item_url: "https://example.com/essay",
              event_type: "valid_read",
              dwell_seconds: 45,
            }),
          }),
          env,
          {}
        ),
      ];
      const replies = await Promise.all(nonMcpChecks);
      for (const reply of replies) {
        assert.equal(reply?.status, 401, `${label} MCP token must be rejected with 401 on non-MCP route`);
      }
    }

    // 1. verifyOptionalEdgeAuth + GET /v1/library/items
    const optAuth = await verifyOptionalEdgeAuth(
      new Request("https://getreaderpod.app/v1/library/items", {
        headers: { Authorization: `Bearer ${mcpOnlyJwt}` },
      }),
      env,
      true
    );
    assert.equal(optAuth.ok, false);
    const libItemsResp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/library/items", {
        headers: { Authorization: `Bearer ${mcpOnlyJwt}` },
      }),
      env,
      {}
    );
    assert.equal(libItemsResp.status, 401);

    // 2. initializeNativeProductAccount (/v1/users/session/initialize)
    const initResp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/users/session/initialize", {
        method: "POST",
        headers: { Authorization: `Bearer ${mcpOnlyJwt}`, "Content-Type": "application/json" },
        body: "{}",
      }),
      env,
      {}
    );
    assert.equal(initResp.status, 401);

    // 3. handleForwardingInbox (/v1/integrations/forwarding/inbox & /v1/extended/newsletters/inbox)
    for (const inboxPath of ["/v1/integrations/forwarding/inbox", "/v1/extended/newsletters/inbox"]) {
      const inboxResp = await worker.fetch(
        new Request(`https://getreaderpod.app${inboxPath}`, {
          headers: { Authorization: `Bearer ${mcpOnlyJwt}` },
        }),
        env,
        {}
      );
      assert.equal(inboxResp.status, 401, `${inboxPath} must reject MCP OAuth JWT`);
    }
    const directInboxResp = await handleForwardingInbox(
      new Request("https://getreaderpod.app/v1/integrations/forwarding/inbox", {
        headers: { Authorization: `Bearer ${mcpOnlyJwt}` },
      }),
      env,
      { fetchBackend: async () => Response.json({ ok: true }) }
    );
    assert.equal(directInboxResp.status, 401);

    // 4. handleFolioMemoryRoute (standalone & routed)
    const standaloneMemResp = await handleFolioMemoryRoute(
      new Request("https://getreaderpod.app/v1/folio/memory", {
        headers: { Authorization: `Bearer ${mcpOnlyJwt}` },
      }),
      env
    );
    assert.equal(standaloneMemResp?.status, 401);

    const routedMemResp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/folio/memory", {
        headers: { Authorization: `Bearer ${mcpOnlyJwt}` },
      }),
      env,
      {}
    );
    assert.equal(routedMemResp.status, 401);

    // 5. Discover reading events (/v1/discover/reading-events)
    const readingEventResp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/discover/reading-events", {
        method: "POST",
        headers: { Authorization: `Bearer ${mcpOnlyJwt}`, "Content-Type": "application/json" },
        body: JSON.stringify({
          item_url: "https://example.com/essay",
          event_type: "valid_read",
          dwell_seconds: 45,
        }),
      }),
      env,
      {}
    );
    assert.equal(readingEventResp.status, 401);

    // 6. Account erasure (/v1/sync/account/erasure-requests)
    const erasureResp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/sync/account/erasure-requests", {
        method: "POST",
        headers: { Authorization: `Bearer ${mcpOnlyJwt}`, "Content-Type": "application/json" },
        body: JSON.stringify({ confirmation_phrase: "DELETE MY ACCOUNT" }),
      }),
      env,
      {}
    );
    assert.equal(erasureResp.status, 401);

    assert.equal(djangoCalls, 0, "MCP-audience tokens rejected at Edge must NEVER reach Django");
  });

  it("retires /v1/integrations/tokens* (404 GET for iOS 1.0.0 erasure safety, 410 POST/DELETE) and GET /v1/library (410) with zero R2/Django I/O", async (t) => {
    resetClerkJwksCacheForTests();
    resetProductAdmissionCacheForTests();
    setClerkJwtVerifierForTests(async (tok) =>
      tok === "valid-clerk-session-jwt" ? { ok: true, sub: "user_session_owner", sid: "sess_1" } : { ok: false, reason: "invalid" }
    );

    const trackedBucket = createTrackedBucket();
    let djangoCalls = 0;
    setContainerFetchForTests(async (req) => {
      djangoCalls += 1;
      if (new URL(req.url).pathname === "/v1/library/items") {
        return Response.json({ items: [{ id: "item_1" }] });
      }
      return new Response("unexpected", { status: 500 });
    });
    t.after(() => {
      setClerkJwtVerifierForTests(null);
      setContainerFetchForTests(null);
    });

    const env = {
      WORKER_SHARED_SECRET: WORKER_SECRET,
      CONTENT_BUCKET: trackedBucket,
    };

    // Static operator route check: /v1/integrations/tokens* removed from isProductOperatorRequest
    assert.equal(
      isProductOperatorRequest("GET", "/v1/integrations/tokens", new URL("https://getreaderpod.app/v1/integrations/tokens")),
      false
    );
    assert.equal(
      isProductOperatorRequest("POST", "/v1/integrations/tokens", new URL("https://getreaderpod.app/v1/integrations/tokens")),
      false
    );
    assert.equal(
      isProductOperatorRequest("DELETE", "/v1/integrations/tokens/tok_1", new URL("https://getreaderpod.app/v1/integrations/tokens/tok_1")),
      false
    );

    // Unauthenticated & X-Worker-Secret bypass attempts -> 401
    for (const [method, route] of [
      ["GET", "/v1/integrations/tokens"],
      ["POST", "/v1/integrations/tokens"],
      ["DELETE", "/v1/integrations/tokens/tok_1"],
      ["GET", "/v1/library"],
      ["GET", "/v1/users/me/api-tokens"],
    ]) {
      const unauth = await worker.fetch(new Request(`https://getreaderpod.app${route}`, { method }), env, {});
      assert.equal(unauth.status, 401, `unauth ${method} ${route} must 401`);
      assert.equal(unauth.headers.get("Cache-Control"), "private, no-store");

      const secretAttempt = await worker.fetch(
        new Request(`https://getreaderpod.app${route}`, {
          method,
          headers: { "X-Worker-Secret": WORKER_SECRET, "X-ReaderPod-User-Id": "user_session_owner" },
        }),
        env,
        {}
      );
      assert.equal(secretAttempt.status, 401, `X-Worker-Secret ${method} ${route} must 401`);
    }

    const sessionHeaders = { Authorization: "Bearer valid-clerk-session-jwt" };

    // Authenticated GET /v1/integrations/tokens -> 404 API_TOKENS_RETIRED (iOS 1.0.0 account deletion safety!)
    const getTokens = await worker.fetch(
      new Request("https://getreaderpod.app/v1/integrations/tokens", { method: "GET", headers: sessionHeaders }),
      env,
      {}
    );
    assert.equal(getTokens.status, 404);
    assert.equal(getTokens.headers.get("Cache-Control"), "private, no-store");
    assert.equal(getTokens.headers.get("Vary"), "Authorization");
    const getTokensBody = await getTokens.json();
    assert.equal(getTokensBody.ok, false);
    assert.equal(getTokensBody.code, "API_TOKENS_RETIRED");
    assert.equal(getTokensBody.error_code, "API_TOKENS_RETIRED");

    // Authenticated POST /v1/integrations/tokens & DELETE /v1/integrations/tokens/:id -> 410 API_TOKENS_RETIRED
    for (const [method, route] of [
      ["POST", "/v1/integrations/tokens"],
      ["DELETE", "/v1/integrations/tokens/tok_123"],
    ]) {
      const resp = await worker.fetch(
        new Request(`https://getreaderpod.app${route}`, { method, headers: sessionHeaders }),
        env,
        {}
      );
      assert.equal(resp.status, 410, `${method} ${route} must return 410`);
      assert.equal(resp.headers.get("Cache-Control"), "private, no-store");
      const body = await resp.json();
      assert.equal(body.code, "API_TOKENS_RETIRED");
      assert.equal(body.error_code, "API_TOKENS_RETIRED");
    }

    // Authenticated GET /v1/library -> 410 CLI_API_RETIRED
    const retiredLib = await worker.fetch(
      new Request("https://getreaderpod.app/v1/library", { method: "GET", headers: sessionHeaders }),
      env,
      {}
    );
    assert.equal(retiredLib.status, 410);
    assert.equal(retiredLib.headers.get("Cache-Control"), "private, no-store");
    const retiredLibBody = await retiredLib.json();
    assert.equal(retiredLibBody.code, "CLI_API_RETIRED");
    assert.equal(retiredLibBody.error_code, "CLI_API_RETIRED");

    // Duplicate-slash, trailing-slash, and percent-encoded variants MUST NOT bypass retirement (0 R2/Django I/O)
    const normalizedVariants = [
      ["GET", "//v1/library", 410, "CLI_API_RETIRED"],
      ["GET", "/v1/library/", 410, "CLI_API_RETIRED"],
      ["GET", "/v1/integrations/tokens/", 404, "API_TOKENS_RETIRED"],
      ["POST", "/v1/integrations/tokens/", 410, "API_TOKENS_RETIRED"],
      ["GET", "/v1/integrations/%74okens", 404, "API_TOKENS_RETIRED"],
      ["POST", "/v1/integrations/%74okens", 410, "API_TOKENS_RETIRED"],
      ["DELETE", "/v1/integrations/%74okens/tok_1", 410, "API_TOKENS_RETIRED"],
      ["GET", "//v1//integrations//tokens", 404, "API_TOKENS_RETIRED"],
    ];
    for (const [method, variantPath, expectedStatus, expectedCode] of normalizedVariants) {
      const unauthVar = await worker.fetch(
        new Request(`https://getreaderpod.app${variantPath}`, { method }),
        env,
        {}
      );
      assert.equal(unauthVar.status, 401, `unauth ${method} ${variantPath} must 401`);

      const authVar = await worker.fetch(
        new Request(`https://getreaderpod.app${variantPath}`, { method, headers: sessionHeaders }),
        env,
        {}
      );
      assert.equal(authVar.status, expectedStatus, `authed ${method} ${variantPath} must return ${expectedStatus}`);
      assert.equal((await authVar.json()).code, expectedCode);
    }

    // Direct handleIntegrationsRoute also normalizes duplicate slashes cleanly
    const directDupUnauth = await handleIntegrationsRoute(
      new Request("https://getreaderpod.app//v1/integrations/tokens", { method: "GET" }),
      env
    );
    assert.equal(directDupUnauth?.status, 401);
    const directDupAuthed = await handleIntegrationsRoute(
      new Request("https://getreaderpod.app//v1/integrations/tokens", { method: "GET", headers: sessionHeaders }),
      env
    );
    assert.equal(directDupAuthed?.status, 404);
    assert.equal((await directDupAuthed?.json())?.code, "API_TOKENS_RETIRED");

    // Zero R2 and zero Django calls across all retired endpoints!
    assert.equal(trackedBucket.ops.get.length, 0);
    assert.equal(trackedBucket.ops.put.length, 0);
    assert.equal(trackedBucket.ops.delete.length, 0);
    assert.equal(djangoCalls, 0);

    // Ordinary native route GET /v1/library/items continues working cleanly
    const activeLib = await worker.fetch(
      new Request("https://getreaderpod.app/v1/library/items", { method: "GET", headers: sessionHeaders }),
      env,
      {}
    );
    assert.equal(activeLib.status, 200);
    assert.equal((await activeLib.json()).items.length, 1);
  });

  it("cancels unconsumed non-200 JWKS response body streams cleanly in workerd", async (t) => {
    resetClerkJwksCacheForTests();
    setClerkJwtVerifierForTests(null);
    const key = await generateRs256Key("kid_jwks_cancel");
    const nowSec = Math.floor(Date.now() / 1000);
    const token = await key.sign({
      sub: "user_jwks_cancel",
      iss: CLERK_ISSUER,
      aud: DEFAULT_MCP_RESOURCE_URL,
      exp: nowSec + 300,
    });

    let jwksBodyCancelled = false;
    t.mock.method(globalThis, "fetch", async () => {
      const stream = new ReadableStream({
        start(controller) {
          controller.enqueue(new TextEncoder().encode("upstream jwks error"));
          controller.close();
        },
        cancel() {
          jwksBodyCancelled = true;
        },
      });
      return new Response(stream, { status: 502 });
    });
    t.after(() => resetClerkJwksCacheForTests());

    const result = await verifyMcpOAuthJwt(token, { CLERK_ISSUER, CLERK_JWKS_URL });
    assert.equal(result.ok, false);
    assert.equal(jwksBodyCancelled, true, "Non-200 JWKS response body must be cancelled");
  });

  it("enforces zero retired PAT symbols or copy leftovers in production Edge Worker source files", () => {
    const workersDir = path.resolve("workers");
    const tsFiles = fs
      .readdirSync(workersDir)
      .filter((name) => name.endsWith(".ts"))
      .map((name) => path.join(workersDir, name));

    const forbiddenPatterns = [
      /\bverifyPersonalApiToken\b/,
      /\bisPersonalApiTokenValue\b/,
      /\bextractPersonalApiToken\b/,
      /\bresolveAuthenticatedTokenOwner\b/,
      /\bhandleListApiTokens\b/,
      /\bhandleCreateApiToken\b/,
      /\bhandleRevokeApiToken\b/,
      /\bpersonal_api_token\b/,
      /rp_live_/,
      /personal API Access \(REST API\)/i,
    ];

    for (const filePath of tsFiles) {
      const content = fs.readFileSync(filePath, "utf8");
      for (const re of forbiddenPatterns) {
        assert.equal(
          re.test(content),
          false,
          `Production file ${path.basename(filePath)} must not match retired PAT pattern ${re}`
        );
      }
    }
  });
});
