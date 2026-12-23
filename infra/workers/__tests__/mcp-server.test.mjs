import assert from "node:assert/strict";
import { describe, it } from "node:test";

import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";
import worker, {
  resetClerkJwksCacheForTests,
  resetProductAdmissionCacheForTests,
  setClerkJwtVerifierForTests,
  setContainerFetchForTests,
} from "../index.ts";
import { sha256Hex } from "../integrations.ts";
import { DEFAULT_MCP_RESOURCE_URL } from "../mcp-oauth.ts";
import { writeUserFolioMemory } from "../folio-memory.ts";
import { handleMcpRequest, MCP_MAX_ARTICLE_CHARS, scoreRecallCandidates } from "../mcp-server.ts";

const TEST_CLERK_ISSUER = "https://clerk.getreaderpod.app";
const TEST_CLERK_JWKS_URL = `${TEST_CLERK_ISSUER}/.well-known/jwks.json`;
const EXPECTED_RESOURCE_METADATA = "https://getreaderpod.app/.well-known/oauth-protected-resource/v1/mcp";

function toBase64Url(input) {
  const buf = typeof input === "string" ? Buffer.from(input, "utf8") : Buffer.from(input);
  return buf.toString("base64").replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

async function createOAuthFixture(t) {
  resetClerkJwksCacheForTests();
  resetProductAdmissionCacheForTests();
  setClerkJwtVerifierForTests(null);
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
  const publicJwk = {
    ...(await crypto.subtle.exportKey("jwk", keyPair.publicKey)),
    kid: "kid_mcp_suite_1",
    use: "sig",
    alg: "RS256",
  };
  t.mock.method(globalThis, "fetch", async (input) => {
    const target = typeof input === "string" ? input : input.url;
    if (target === TEST_CLERK_JWKS_URL) {
      return Response.json({ keys: [publicJwk] });
    }
    throw new Error(`Unexpected outbound fetch in mcp-server.test.mjs: ${target}`);
  });
  t.after(() => {
    resetClerkJwksCacheForTests();
    resetProductAdmissionCacheForTests();
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
  });
  const signOAuthToken = async (sub, overrides = {}) => {
    const nowSec = Math.floor(Date.now() / 1000);
    const headerB64 = toBase64Url(JSON.stringify({ alg: "RS256", typ: "JWT", kid: "kid_mcp_suite_1" }));
    const payloadB64 = toBase64Url(
      JSON.stringify({
        sub,
        iss: TEST_CLERK_ISSUER,
        aud: DEFAULT_MCP_RESOURCE_URL,
        exp: nowSec + 300,
        nbf: nowSec - 5,
        ...overrides,
      })
    );
    const sig = await crypto.subtle.sign(
      "RSASSA-PKCS1-v1_5",
      keyPair.privateKey,
      new TextEncoder().encode(`${headerB64}.${payloadB64}`)
    );
    return `${headerB64}.${payloadB64}.${toBase64Url(new Uint8Array(sig))}`;
  };
  return {
    envBase: { CLERK_ISSUER: TEST_CLERK_ISSUER, CLERK_JWKS_URL: TEST_CLERK_JWKS_URL },
    signOAuthToken,
  };
}

function createInMemoryR2Bucket() {
  const store = new Map();
  let getCount = 0;
  return {
    store,
    get getCount() {
      return getCount;
    },
    async get(key) {
      getCount += 1;
      const entry = store.get(key);
      if (!entry) return null;
      return {
        key,
        size: entry.bytes.byteLength,
        body: entry.bytes,
        httpMetadata: entry.httpMetadata,
        customMetadata: entry.customMetadata,
        async text() {
          return new TextDecoder().decode(entry.bytes);
        },
        async json() {
          return JSON.parse(new TextDecoder().decode(entry.bytes));
        },
      };
    },
    async put(key, value, options) {
      const bytes = typeof value === "string" ? new TextEncoder().encode(value) : new Uint8Array(value);
      store.set(key, {
        bytes,
        httpMetadata: options?.httpMetadata || {},
        customMetadata: options?.customMetadata || {},
      });
    },
    async delete(keys) {
      for (const k of Array.isArray(keys) ? keys : [keys]) store.delete(k);
    },
    async list() {
      return { objects: [], truncated: false };
    },
  };
}

async function seedLegacyPatObjectsInR2(bucket, { userId, token }) {
  const tokenHash = await sha256Hex(token);
  await bucket.put(
    `integrations/tokens/${userId}.json`,
    JSON.stringify({
      version: 1,
      tokens: [{ id: `tok_${userId}`, token_hash: tokenHash, scopes: ["read", "write"], revoked_at: null }],
    })
  );
  await bucket.put(
    `integrations/token-index/${tokenHash}.json`,
    JSON.stringify({ user_id: userId, token_id: `tok_${userId}`, scopes: ["read", "write"] })
  );
}

function rpcRequest(method, params, { id = 1, token } = {}) {
  const headers = { "Content-Type": "application/json" };
  if (token) headers.Authorization = `Bearer ${token}`;
  const body = { jsonrpc: "2.0", method };
  if (id !== undefined) body.id = id;
  if (params !== undefined) body.params = params;
  return new Request("https://getreaderpod.app/v1/mcp", {
    method: "POST",
    headers,
    body: JSON.stringify(body),
  });
}

const SAMPLE_ITEM_ID = "11111111-2222-4333-8444-555555555555";
const SAMPLE_ARTICLE_ID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";

describe("ReaderPod Cloud MCP Server (/v1/mcp)", () => {
  it("fails closed with 401 + RFC 9728 WWW-Authenticate on missing auth or retired PATs with zero R2 lookups", async () => {
    const bucket = createInMemoryR2Bucket();
    const legacyPat = "rp_live_deadbeef000000000000";
    await seedLegacyPatObjectsInR2(bucket, { userId: "user_legacy", token: legacyPat });

    const noAuthPost = await handleMcpRequest(
      rpcRequest("tools/list", {}),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(noAuthPost.status, 401);
    assert.equal(
      noAuthPost.headers.get("WWW-Authenticate"),
      `Bearer resource_metadata="${EXPECTED_RESOURCE_METADATA}"`
    );
    assert.equal(noAuthPost.headers.get("Cache-Control"), "private, no-store");

    const noAuthGet = await handleMcpRequest(
      new Request("https://getreaderpod.app/v1/mcp", { method: "GET" }),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(noAuthGet.status, 401);
    assert.equal(
      noAuthGet.headers.get("WWW-Authenticate"),
      `Bearer resource_metadata="${EXPECTED_RESOURCE_METADATA}"`
    );

    const retiredPat = await handleMcpRequest(
      rpcRequest("initialize", {}, { token: legacyPat }),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(retiredPat.status, 401);
    assert.match(retiredPat.headers.get("WWW-Authenticate") || "", /error="invalid_token"/);
    assert.match(retiredPat.headers.get("WWW-Authenticate") || "", /resource_metadata="/);
    assert.equal(bucket.getCount, 0, "Retired PAT must perform zero R2 lookups");
  });

  it("handles initialize (2025-06-18, 2025-03-26, 2024-11-05), notifications/initialized, ping, GET discovery, and invalid JSON-RPC errors under OAuth 2.1", async (t) => {
    const { envBase, signOAuthToken } = await createOAuthFixture(t);
    const bucket = createInMemoryR2Bucket();
    const token = await signOAuthToken("user_mcp_1");
    const env = { ...envBase, CONTENT_BUCKET: bucket };

    // Authenticated GET discovery
    const getResp = await handleMcpRequest(
      new Request("https://getreaderpod.app/v1/mcp", {
        method: "GET",
        headers: { Authorization: `Bearer ${token}` },
      }),
      env
    );
    assert.equal(getResp.status, 200);
    const getJson = await getResp.json();
    assert.equal(getJson.transport, "streamable-http");
    assert.equal(getJson.serverInfo.name, "readerpod");
    assert.deepEqual(getJson.protocol_versions, ["2025-06-18", "2025-03-26", "2024-11-05"]);

    // initialize defaults to 2025-06-18 and negotiates 2024-11-05
    const defaultInitResp = await handleMcpRequest(
      rpcRequest("initialize", {}, { id: "init-default", token }),
      env
    );
    assert.equal(defaultInitResp.status, 200);
    assert.equal((await defaultInitResp.json()).result.protocolVersion, "2025-06-18");

    const initResp = await handleMcpRequest(
      rpcRequest("initialize", { protocolVersion: "2024-11-05" }, { id: "init-1", token }),
      env
    );
    assert.equal(initResp.status, 200);
    const initJson = await initResp.json();
    assert.equal(initJson.id, "init-1");
    assert.equal(initJson.result.protocolVersion, "2024-11-05");
    assert.equal(initJson.result.serverInfo.name, "readerpod");
    assert.ok(initJson.result.capabilities.tools);
    assert.ok(initJson.result.capabilities.resources);

    // notifications/initialized -> 202 Accepted
    const notifResp = await handleMcpRequest(
      rpcRequest("notifications/initialized", {}, { id: undefined, token }),
      env
    );
    assert.equal(notifResp.status, 202);

    // ping -> {}
    const pingResp = await handleMcpRequest(
      rpcRequest("ping", {}, { id: 42, token }),
      env
    );
    assert.equal(pingResp.status, 200);
    assert.deepEqual((await pingResp.json()).result, {});

    // Parse error (-32700)
    const parseErrResp = await handleMcpRequest(
      new Request("https://getreaderpod.app/v1/mcp", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${token}`,
          "Content-Type": "application/json",
        },
        body: "{not valid json",
      }),
      env
    );
    assert.equal(parseErrResp.status, 400);
    assert.equal((await parseErrResp.json()).error.code, -32700);

    // Invalid Request (-32600)
    const invalidReqResp = await handleMcpRequest(
      new Request("https://getreaderpod.app/v1/mcp", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${token}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ jsonrpc: "1.0", id: 2, method: "ping" }),
      }),
      env
    );
    assert.equal(invalidReqResp.status, 400);
    assert.equal((await invalidReqResp.json()).error.code, -32600);

    // Unknown method (-32601)
    const unknownMethodResp = await handleMcpRequest(
      rpcRequest("nonexistent/method", {}, { id: 3, token }),
      env
    );
    assert.equal((await unknownMethodResp.json()).error.code, -32601);

    // Unknown tool (-32602)
    const unknownToolResp = await handleMcpRequest(
      rpcRequest("tools/call", { name: "delete_everything", arguments: {} }, { id: 4, token }),
      env
    );
    assert.equal((await unknownToolResp.json()).error.code, -32602);
  });

  it("lists and executes all 7 MCP tools and all 3 MCP resources with strict user scoping & SSRF guards under OAuth 2.1", async (t) => {
    const { envBase, signOAuthToken } = await createOAuthFixture(t);
    const bucket = createInMemoryR2Bucket();
    const token = await signOAuthToken("user_mcp_tools");
    await writeUserFolioMemory(bucket, "user_mcp_tools", {
      content_markdown: "# Reading Memory\n\n## Interests\n- Systems engineering\n",
      auto_inject_enabled: true,
    });

    const recordedImports = [];
    const longMarkdown = `# Deep Systems Essay\n\n${"Paragraph about consensus. ".repeat(2000)}`;
    const mockBackend = async (req) => {
      const u = new URL(req.url);
      if (req.method === "GET" && u.pathname === "/v1/library/items") {
        return Response.json({
          items: [
            {
              id: SAMPLE_ITEM_ID,
              article_id: SAMPLE_ARTICLE_ID,
              state: u.searchParams.get("state") || "queue",
              tags: ["systems", "storage"],
              progress_ratio: 0.45,
              is_completed: false,
              is_favorite: true,
              saved_at: "2026-12-19T12:00:00Z",
              article: {
                id: SAMPLE_ARTICLE_ID,
                title: "Deep Systems Essay",
                canonical_url: "https://example.com/systems",
                source_domain: "example.com",
                source_type: "web",
                authors: ["Jane Doe"],
                word_count: 4200,
              },
            },
          ],
          next_cursor: null,
        });
      }
      if (req.method === "GET" && u.pathname === `/v1/library/items/${SAMPLE_ITEM_ID}`) {
        return Response.json({
          id: SAMPLE_ITEM_ID,
          article_id: SAMPLE_ARTICLE_ID,
          state: "queue",
          tags: ["systems"],
          progress_ratio: 0.45,
          is_completed: false,
          is_favorite: true,
          saved_at: "2026-12-19T12:00:00Z",
          article: {
            id: SAMPLE_ARTICLE_ID,
            title: "Deep Systems Essay",
            canonical_url: "https://example.com/systems",
            source_domain: "example.com",
            source_type: "web",
            authors: ["Jane Doe"],
            word_count: 4200,
          },
        });
      }
      if (req.method === "GET" && u.pathname === `/v1/library/items/${SAMPLE_ITEM_ID}/content`) {
        assert.equal(req.headers.get("X-ReaderPod-Content-Format"), "markdown_v1");
        return Response.json({
          content_format: "markdown_v1",
          markdown_body: longMarkdown,
          blocks: [],
        });
      }
      if (req.method === "GET" && u.pathname === "/v1/reader-audio/notebook/annotations") {
        return Response.json({
          items: [
            {
              article_title: "Deep Systems Essay",
              source_domain: "example.com",
              tags: ["systems"],
              annotation: {
                id: "22222222-3333-4444-8555-666666666666",
                library_item_id: SAMPLE_ITEM_ID,
                kind: "highlight",
                quoted_text: "Consensus protocols trade latency for safety under partitions.",
                note_body: "Relates to Raft vs Paxos",
                color: "yellow",
                start_locator_id: "blk_v1_0004_a",
                created_at: "2026-12-19T13:00:00Z",
              },
            },
          ],
          next_cursor: null,
        });
      }
      if (req.method === "GET" && u.pathname === `/v1/reader-audio/library/items/${SAMPLE_ITEM_ID}/annotations`) {
        return Response.json({
          items: [
            {
              id: "22222222-3333-4444-8555-666666666666",
              library_item_id: SAMPLE_ITEM_ID,
              kind: "highlight",
              quoted_text: "Consensus protocols trade latency for safety under partitions.",
              note_body: "Relates to Raft vs Paxos",
              color: "yellow",
              start_locator_id: "blk_v1_0004_a",
              created_at: "2026-12-19T13:00:00Z",
            },
          ],
        });
      }
      if (req.method === "POST" && u.pathname === "/v1/library/imports") {
        const body = await req.json();
        recordedImports.push({
          idempotencyKey: req.headers.get("Idempotency-Key"),
          body,
        });
        return Response.json(
          {
            deduplicated: false,
            import_job_id: "33333333-4444-4555-8666-777777777777",
            library_item: {
              id: SAMPLE_ITEM_ID,
              article_id: SAMPLE_ARTICLE_ID,
              state: "queue",
              tags: body.tags || [],
              progress_ratio: 0,
              is_completed: false,
              is_favorite: false,
              saved_at: "2026-12-19T14:00:00Z",
              article: {
                id: SAMPLE_ARTICLE_ID,
                title: body.url,
                canonical_url: body.url,
                source_domain: new URL(body.url).hostname,
                source_type: "web",
                authors: [],
                word_count: 0,
              },
            },
          },
          { status: 201 }
        );
      }
      return new Response("Not Found", { status: 404 });
    };

    const opts = { fetchBackend: mockBackend, importUrl: mockBackend };
    const env = { ...envBase, CONTENT_BUCKET: bucket };

    // tools/list
    const listToolsResp = await handleMcpRequest(rpcRequest("tools/list", {}, { id: 10, token }), env, opts);
    const listedTools = (await listToolsResp.json()).result.tools;
    assert.deepEqual(
      listedTools.map((t) => t.name),
      [
        "search_library",
        "get_article",
        "list_highlights",
        "save_url",
        "get_reading_memory",
        "update_reading_memory",
        "recall_reading_context",
      ]
    );

    // 1. search_library
    const searchResp = await handleMcpRequest(
      rpcRequest("tools/call", { name: "search_library", arguments: { query: "systems", state: "queue", limit: 10 } }, { id: 11, token }),
      env,
      opts
    );
    const searchResult = (await searchResp.json()).result;
    assert.equal(searchResult.isError, undefined);
    assert.equal(searchResult.structuredContent.count, 1);
    assert.equal(searchResult.structuredContent.items[0].item_id, SAMPLE_ITEM_ID);

    // 2. get_article (bounded truncation + invalid UUID guard)
    const badArticleResp = await handleMcpRequest(
      rpcRequest("tools/call", { name: "get_article", arguments: { item_id: "../etc/passwd" } }, { id: 12, token }),
      env,
      opts
    );
    assert.equal((await badArticleResp.json()).result.isError, true);

    const articleResp = await handleMcpRequest(
      rpcRequest("tools/call", { name: "get_article", arguments: { item_id: SAMPLE_ITEM_ID } }, { id: 13, token }),
      env,
      opts
    );
    const articleResult = (await articleResp.json()).result.structuredContent;
    assert.equal(articleResult.truncated, true);
    assert.ok(articleResult.total_characters > MCP_MAX_ARTICLE_CHARS);
    assert.ok(articleResult.content_markdown.includes("Article truncated at"));

    // 3. list_highlights (notebook & single-item)
    const hlNotebookResp = await handleMcpRequest(
      rpcRequest("tools/call", { name: "list_highlights", arguments: { query: "Raft", limit: 5 } }, { id: 14, token }),
      env,
      opts
    );
    assert.equal((await hlNotebookResp.json()).result.structuredContent.count, 1);

    const hlItemResp = await handleMcpRequest(
      rpcRequest("tools/call", { name: "list_highlights", arguments: { item_id: SAMPLE_ITEM_ID, query: "Consensus" } }, { id: 15, token }),
      env,
      opts
    );
    assert.equal((await hlItemResp.json()).result.structuredContent.count, 1);

    // 4. save_url (SSRF rejection + valid public URL)
    for (const ssrfUrl of [
      "http://127.0.0.1/admin",
      "http://169.254.169.254/latest/meta-data/",
      "http://[::1]/secret",
      "file:///etc/passwd",
      "https://user:pass@example.com/article",
    ]) {
      const blocked = await handleMcpRequest(
        rpcRequest("tools/call", { name: "save_url", arguments: { url: ssrfUrl } }, { id: 16, token }),
        env,
        opts
      );
      const blockedResult = (await blocked.json()).result;
      assert.equal(blockedResult.isError, true, `SSRF URL must be blocked: ${ssrfUrl}`);
    }
    assert.equal(recordedImports.length, 0);

    const saveResp = await handleMcpRequest(
      rpcRequest(
        "tools/call",
        { name: "save_url", arguments: { url: "https://example.com/new-essay", tags: ["ai", "reading"] } },
        { id: 17, token }
      ),
      env,
      opts
    );
    const saveResult = (await saveResp.json()).result.structuredContent;
    assert.equal(saveResult.saved, true);
    assert.equal(recordedImports.length, 1);
    assert.match(recordedImports[0].idempotencyKey, /^mcp-[a-f0-9]{32}$/);
    assert.deepEqual(recordedImports[0].body.tags, ["ai", "reading"]);

    // 5. get_reading_memory
    const getMemResp = await handleMcpRequest(
      rpcRequest("tools/call", { name: "get_reading_memory", arguments: {} }, { id: 18, token }),
      env,
      opts
    );
    assert.ok((await getMemResp.json()).result.structuredContent.content_markdown.includes("Systems engineering"));

    // 6. update_reading_memory (section append + full replace + 16 KB cap)
    const appendMemResp = await handleMcpRequest(
      rpcRequest(
        "tools/call",
        { name: "update_reading_memory", arguments: { section: "Current Focus", entry: "Cloudflare Workers MCP" } },
        { id: 19, token }
      ),
      env,
      opts
    );
    const appendData = (await appendMemResp.json()).result.structuredContent;
    assert.equal(appendData.updated, true);
    assert.equal(appendData.added, true);
    assert.ok(appendData.content_markdown.includes("- Cloudflare Workers MCP"));

    const oversizeMemResp = await handleMcpRequest(
      rpcRequest(
        "tools/call",
        { name: "update_reading_memory", arguments: { content_markdown: "x".repeat(17000) } },
        { id: 20, token }
      ),
      env,
      opts
    );
    assert.equal((await oversizeMemResp.json()).result.isError, true);

    // resources/list & resources/read (all 3 + unknown URI)
    const listResResp = await handleMcpRequest(rpcRequest("resources/list", {}, { id: 21, token }), env, opts);
    assert.deepEqual(
      (await listResResp.json()).result.resources.map((r) => r.uri),
      ["readerpod://memory", "readerpod://library/recent", "readerpod://highlights/recent"]
    );

    const readMemRes = await handleMcpRequest(
      rpcRequest("resources/read", { uri: "readerpod://memory" }, { id: 22, token }),
      env,
      opts
    );
    const memContents = (await readMemRes.json()).result.contents;
    assert.equal(memContents[0].mimeType, "text/markdown");
    assert.ok(memContents[0].text.includes("Cloudflare Workers MCP"));

    const readLibRes = await handleMcpRequest(
      rpcRequest("resources/read", { uri: "readerpod://library/recent" }, { id: 23, token }),
      env,
      opts
    );
    assert.equal(JSON.parse((await readLibRes.json()).result.contents[0].text).count, 1);

    const readHlRes = await handleMcpRequest(
      rpcRequest("resources/read", { uri: "readerpod://highlights/recent" }, { id: 24, token }),
      env,
      opts
    );
    assert.equal(JSON.parse((await readHlRes.json()).result.contents[0].text).count, 1);

    const unknownRes = await handleMcpRequest(
      rpcRequest("resources/read", { uri: "readerpod://secrets/other-user" }, { id: 25, token }),
      env,
      opts
    );
    assert.equal((await unknownRes.json()).error.code, -32002);
  });

  it("routes /v1/mcp cleanly through worker.fetch with OAuth 2.1, RFC 9728 challenges, and existing-owner admission", async (t) => {
    const { envBase, signOAuthToken } = await createOAuthFixture(t);
    const bucket = createInMemoryR2Bucket();
    const oauthToken = await signOAuthToken("user_mcp_routed");

    setContainerFetchForTests(async (req) => {
      if (new URL(req.url).pathname === "/v1/internal/accounts/product-session") {
        assert.equal(req.headers.get("Authorization"), null);
        assert.equal(req.headers.get("X-Worker-Secret"), "test-worker-secret");
        assert.equal(req.headers.get("X-ReaderPod-Api-User-Id"), "user_mcp_routed");
        return existingOwnerReceipt(req, null);
      }
      return new Response("Not Found", { status: 404 });
    });

    const env = {
      ...envBase,
      CONTENT_BUCKET: bucket,
      WORKER_SHARED_SECRET: "test-worker-secret",
    };

    // Through worker.fetch: missing auth -> 401 with RFC 9728 resource_metadata
    const unauth = await worker.fetch(
      rpcRequest("initialize", {}),
      env,
      {}
    );
    assert.equal(unauth.status, 401);
    assert.equal(
      unauth.headers.get("WWW-Authenticate"),
      `Bearer resource_metadata="${EXPECTED_RESOURCE_METADATA}"`
    );

    // Through worker.fetch: valid OAuth 2.1 JWT initializes and mutates owner's reading memory cleanly
    const initResp = await worker.fetch(
      rpcRequest("initialize", { protocolVersion: "2025-03-26" }, { id: 1, token: oauthToken }),
      env,
      {}
    );
    assert.equal(initResp.status, 200);
    assert.equal((await initResp.json()).result.protocolVersion, "2025-03-26");

    const writeOk = await worker.fetch(
      rpcRequest(
        "tools/call",
        { name: "update_reading_memory", arguments: { section: "Interests", entry: "OAuth 2.1 MCP" } },
        { id: 2, token: oauthToken }
      ),
      env,
      {}
    );
    assert.equal(writeOk.status, 200);
    const writeBody = await writeOk.json();
    assert.equal(writeBody.result.isError, undefined);
    assert.equal(writeBody.result.structuredContent.updated, true);
  });

  it("executes recall_reading_context across memory, highlights, and articles (EN + CJK) with partial degradation and strict OAuth 2.1 auth", async (t) => {
    const { envBase, signOAuthToken } = await createOAuthFixture(t);
    const bucket = createInMemoryR2Bucket();
    const tokenA = await signOAuthToken("user_recall_a");
    const tokenB = await signOAuthToken("user_recall_b");

    // Seed User A cited memory (EN + CJK)
    await writeUserFolioMemory(bucket, "user_recall_a", {
      content_markdown:
        "# Reading Memory\n\n" +
        "## Current Focus\n" +
        `- Prefers usage-based pricing over seat tiers · [Pricing in AI](readerpod://item/${SAMPLE_ITEM_ID}) · 2026-12-19\n` +
        "- 深入研究分布式存储与共识算法 · [存储架构演进](readerpod://item/item_zh_01) · 2026-12-18\n",
      auto_inject_enabled: true,
    });

    const mockBackend = async (req) => {
      const u = new URL(req.url);
      if (req.method === "GET" && u.pathname === "/v1/library/items") {
        const allItems = [
          {
            id: SAMPLE_ITEM_ID,
            article_id: SAMPLE_ARTICLE_ID,
            state: "queue",
            tags: ["ai", "pricing"],
            note: "Great breakdown of usage-based pricing models for developer tools",
            progress_ratio: 0.7,
            is_completed: false,
            is_favorite: true,
            saved_at: "2026-12-18T10:00:00Z",
            article: {
              id: SAMPLE_ARTICLE_ID,
              title: "Pricing in AI Products",
              canonical_url: "https://example.com/ai-pricing",
              source_domain: "example.com",
              source_type: "web",
              authors: ["Alex Rivera"],
              word_count: 3100,
              published_at: "2026-12-17T08:00:00Z",
            },
          },
          {
            id: "44444444-5555-4666-8777-888888888888",
            article_id: "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff",
            state: "archive",
            tags: ["分布式存储", "系统设计"],
            note: "重点对比了 Raft 共识与分片存储延迟",
            progress_ratio: 1.0,
            is_completed: true,
            is_favorite: false,
            saved_at: "2026-12-17T09:00:00Z",
            article: {
              id: "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff",
              title: "现代分布式存储引擎架构指南",
              canonical_url: "https://example.cn/distributed-storage",
              source_domain: "example.cn",
              source_type: "web",
              authors: ["林墨"],
              word_count: 5200,
              published_at: "2026-12-15T08:00:00Z",
            },
          },
          {
            id: "55555555-6666-4777-8888-999999999999",
            article_id: "cccccccc-dddd-4eee-8fff-000000000000",
            state: "queue",
            tags: ["cooking"],
            note: "Sourdough hydration guide",
            progress_ratio: 0.1,
            is_completed: false,
            is_favorite: false,
            saved_at: "2026-12-19T09:00:00Z",
            article: {
              id: "cccccccc-dddd-4eee-8fff-000000000000",
              title: "Artisan Sourdough Baking",
              canonical_url: "https://bakery.example/sourdough",
              source_domain: "bakery.example",
              source_type: "web",
              authors: ["Chef Sam"],
              word_count: 1400,
            },
          },
        ];
        const q = (u.searchParams.get("q") || "").trim().toLowerCase();
        const filtered = q
          ? allItems.filter(
              (item) =>
                item.article.title.toLowerCase().includes(q) ||
                item.note.toLowerCase().includes(q) ||
                item.tags.some((t) => t.toLowerCase().includes(q))
            )
          : allItems;
        return Response.json({ items: filtered, next_cursor: null });
      }

      if (req.method === "GET" && u.pathname === "/v1/reader-audio/notebook/annotations") {
        const allHighlights = [
          {
            article_title: "Pricing in AI Products",
            source_domain: "example.com",
            tags: ["ai", "pricing"],
            annotation: {
              id: "hl_en_1",
              library_item_id: SAMPLE_ITEM_ID,
              kind: "highlight",
              quoted_text: "Usage-based pricing aligns software revenue directly with inference workloads.",
              note_body: "Why seat tiers struggle as AI automation scales",
              color: "yellow",
              start_locator_id: "blk_v1_0007_p",
              created_at: "2026-12-19T11:00:00Z",
            },
          },
          {
            article_title: "现代分布式存储引擎架构指南",
            source_domain: "example.cn",
            tags: ["分布式存储"],
            annotation: {
              id: "hl_zh_1",
              library_item_id: "44444444-5555-4666-8777-888888888888",
              kind: "highlight",
              quoted_text: "共识算法在跨区容灾时会显著放大写路径尾延迟。",
              note_body: "对照 Raft 与 Paxos 的持久化日志优化",
              color: "blue",
              start_locator_id: "blk_v1_0012_z",
              created_at: "2026-12-18T16:00:00Z",
            },
          },
        ];
        const q = (u.searchParams.get("q") || "").trim().toLowerCase();
        const filtered = q
          ? allHighlights.filter(
              (h) =>
                h.article_title.toLowerCase().includes(q) ||
                h.annotation.quoted_text.toLowerCase().includes(q) ||
                h.annotation.note_body.toLowerCase().includes(q)
            )
          : allHighlights;
        return Response.json({ items: filtered, next_cursor: null });
      }
      return new Response("Not Found", { status: 404 });
    };

    const env = { ...envBase, CONTENT_BUCKET: bucket };
    const opts = { fetchBackend: mockBackend };

    // 1. Fail-closed 401 on unauthenticated recall_reading_context
    const unauthRecall = await handleMcpRequest(
      rpcRequest("tools/call", { name: "recall_reading_context", arguments: { query: "usage pricing" } }),
      env,
      opts
    );
    assert.equal(unauthRecall.status, 401);

    // 2. Empty query rejected cleanly
    const emptyQueryResp = await handleMcpRequest(
      rpcRequest("tools/call", { name: "recall_reading_context", arguments: { query: "   " } }, { id: 30, token: tokenA }),
      env,
      opts
    );
    assert.equal((await emptyQueryResp.json()).result.isError, true);

    // 3. Cross-source English fusion across memory + highlight + article (excludes unrelated sourdough article!)
    const enRecallResp = await handleMcpRequest(
      rpcRequest(
        "tools/call",
        { name: "recall_reading_context", arguments: { query: "usage-based pricing AI", limit: 6 } },
        { id: 31, token: tokenA }
      ),
      env,
      opts
    );
    assert.equal(enRecallResp.status, 200);
    const enRecall = (await enRecallResp.json()).result.structuredContent;
    assert.equal(enRecall.query, "usage-based pricing AI");
    assert.deepEqual(new Set(enRecall.sources_searched), new Set(["memory", "highlights", "library"]));
    assert.equal(enRecall.results.length, 3);
    const sourceTypes = new Set(enRecall.results.map((r) => r.source_type));
    assert.deepEqual(sourceTypes, new Set(["memory", "highlight", "article"]));

    const memHit = enRecall.results.find((r) => r.source_type === "memory");
    assert.equal(memHit.item_id, SAMPLE_ITEM_ID);
    assert.equal(memHit.title, "Pricing in AI");
    assert.equal(memHit.recorded_at, "2026-12-19");
    assert.equal(memHit.url, "https://example.com/ai-pricing");

    const hlHit = enRecall.results.find((r) => r.source_type === "highlight");
    assert.equal(hlHit.locator_id, "blk_v1_0007_p");
    assert.equal(hlHit.item_id, SAMPLE_ITEM_ID);
    assert.equal(hlHit.url, "https://example.com/ai-pricing");
    assert.ok(hlHit.note.includes("seat tiers"));

    // Verify unrelated sourdough article was excluded
    assert.equal(enRecall.results.some((r) => r.title.includes("Sourdough")), false);

    // 4. include_memory: false excludes memory source
    const noMemResp = await handleMcpRequest(
      rpcRequest(
        "tools/call",
        { name: "recall_reading_context", arguments: { query: "usage-based pricing", include_memory: false } },
        { id: 32, token: tokenA }
      ),
      env,
      opts
    );
    const noMemData = (await noMemResp.json()).result.structuredContent;
    assert.equal(noMemData.sources_searched.includes("memory"), false);
    assert.equal(noMemData.results.some((r) => r.source_type === "memory"), false);
    assert.equal(noMemData.results.length, 2);

    // 5. CJK bilingual bigram recall across all 3 sources
    const zhRecallResp = await handleMcpRequest(
      rpcRequest(
        "tools/call",
        { name: "recall_reading_context", arguments: { query: "分布式存储 共识算法", limit: 6 } },
        { id: 33, token: tokenA }
      ),
      env,
      opts
    );
    const zhRecall = (await zhRecallResp.json()).result.structuredContent;
    assert.equal(zhRecall.results.length, 3);
    assert.deepEqual(
      new Set(zhRecall.results.map((r) => r.source_type)),
      new Set(["memory", "highlight", "article"])
    );

    // 6. Strict user isolation: User B must NOT see User A's memory
    const userBRecallResp = await handleMcpRequest(
      rpcRequest(
        "tools/call",
        { name: "recall_reading_context", arguments: { query: "usage-based pricing" } },
        { id: 34, token: tokenB }
      ),
      env,
      { fetchBackend: async () => Response.json({ items: [], next_cursor: null }) }
    );
    const userBData = (await userBRecallResp.json()).result.structuredContent;
    assert.equal(userBData.results.length, 0);

    // 7. Graceful partial degradation when Django backend fails -> Folio Memory still recalled!
    const degradedResp = await handleMcpRequest(
      rpcRequest(
        "tools/call",
        { name: "recall_reading_context", arguments: { query: "usage-based pricing" } },
        { id: 35, token: tokenA }
      ),
      env,
      { fetchBackend: async () => new Response("Internal Server Error", { status: 500 }) }
    );
    const degradedResult = (await degradedResp.json()).result;
    assert.equal(degradedResult.isError, undefined);
    assert.deepEqual(degradedResult.structuredContent.sources_searched, ["memory"]);
    assert.equal(degradedResult.structuredContent.results.length, 1);
    assert.equal(degradedResult.structuredContent.results[0].source_type, "memory");

    // 8. update_reading_memory optional provenance persists cited bullet
    const citedAppendResp = await handleMcpRequest(
      rpcRequest(
        "tools/call",
        {
          name: "update_reading_memory",
          arguments: {
            section: "Interests",
            entry: "Studies edge inference latency",
            source_item_id: SAMPLE_ITEM_ID,
            source_title: "Pricing in AI Products",
            recorded_at: "2026-12-19",
          },
        },
        { id: 36, token: tokenA }
      ),
      env,
      opts
    );
    const citedAppend = (await citedAppendResp.json()).result.structuredContent;
    assert.equal(citedAppend.added, true);
    assert.ok(
      citedAppend.content_markdown.includes(
        `Studies edge inference latency · [Pricing in AI Products](readerpod://item/${SAMPLE_ITEM_ID}) · 2026-12-19`
      )
    );

    // 9. Deterministic recency decay check
    const fixedNow = Date.parse("2026-12-20T00:00:00Z");
    const ranked = scoreRecallCandidates(
      "edge caching",
      [
        {
          source_type: "highlight",
          title: "Old Post",
          snippet: "Edge caching reduces p95 latency.",
          recorded_at: "2024-01-01",
          searchable_title: "Old Post",
          searchable_body: "Edge caching reduces p95 latency.",
        },
        {
          source_type: "highlight",
          title: "New Post",
          snippet: "Edge caching reduces p95 latency.",
          recorded_at: "2026-12-19",
          searchable_title: "New Post",
          searchable_body: "Edge caching reduces p95 latency.",
        },
      ],
      6,
      fixedNow
    );
    assert.equal(ranked.length, 2);
    assert.equal(ranked[0].title, "New Post");
    assert.ok(ranked[0].score > ranked[1].score);
  });
});
