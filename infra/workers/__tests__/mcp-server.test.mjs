import assert from "node:assert/strict";
import { describe, it } from "node:test";

import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";
import worker, { setContainerFetchForTests } from "../index.ts";
import { sha256Hex } from "../integrations.ts";
import { writeUserFolioMemory } from "../folio-memory.ts";
import { handleMcpRequest, MCP_MAX_ARTICLE_CHARS } from "../mcp-server.ts";

function createInMemoryR2Bucket() {
  const store = new Map();
  return {
    store,
    async get(key) {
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

async function seedPersonalApiToken(bucket, { userId, token, scopes = ["read", "write"] }) {
  const tokenHash = await sha256Hex(token);
  const tokenId = `tok_${userId}`;
  await bucket.put(
    `integrations/tokens/${userId}.json`,
    JSON.stringify({
      version: 1,
      updated_at: "2026-12-19T00:00:00.000Z",
      tokens: [
        {
          id: tokenId,
          name: "Claude Code MCP",
          prefix: token.slice(0, 16),
          token_hash: tokenHash,
          scopes,
          created_at: "2026-12-19T00:00:00.000Z",
          last_used_at: null,
          revoked_at: null,
        },
      ],
    })
  );
  await bucket.put(
    `integrations/token-index/${tokenHash}.json`,
    JSON.stringify({
      user_id: userId,
      token_id: tokenId,
      prefix: token.slice(0, 16),
      scopes,
      created_at: "2026-12-19T00:00:00.000Z",
    })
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
  it("fails closed with 401 + WWW-Authenticate on missing or bad auth across POST and GET", async () => {
    const bucket = createInMemoryR2Bucket();

    const noAuthPost = await handleMcpRequest(
      rpcRequest("tools/list", {}),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(noAuthPost.status, 401);
    assert.equal(noAuthPost.headers.get("WWW-Authenticate"), "Bearer");
    assert.equal(noAuthPost.headers.get("Cache-Control"), "private, no-store");

    const noAuthGet = await handleMcpRequest(
      new Request("https://getreaderpod.app/v1/mcp", { method: "GET" }),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(noAuthGet.status, 401);
    assert.equal(noAuthGet.headers.get("WWW-Authenticate"), "Bearer");

    const badPat = await handleMcpRequest(
      rpcRequest("initialize", {}, { token: "rp_live_deadbeef000000000000" }),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(badPat.status, 401);
    assert.match(badPat.headers.get("WWW-Authenticate") || "", /^Bearer/);
  });

  it("handles initialize, notifications/initialized, ping, GET discovery, and invalid JSON-RPC errors", async () => {
    const bucket = createInMemoryR2Bucket();
    const token = "rp_live_mcp_protocol_token_0001";
    await seedPersonalApiToken(bucket, { userId: "user_mcp_1", token });

    // Authenticated GET discovery
    const getResp = await handleMcpRequest(
      new Request("https://getreaderpod.app/v1/mcp", {
        method: "GET",
        headers: { Authorization: `Bearer ${token}` },
      }),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(getResp.status, 200);
    const getJson = await getResp.json();
    assert.equal(getJson.transport, "streamable-http");
    assert.equal(getJson.serverInfo.name, "readerpod");

    // initialize (2025-03-26 and 2024-11-05)
    const initResp = await handleMcpRequest(
      rpcRequest("initialize", { protocolVersion: "2024-11-05" }, { id: "init-1", token }),
      { CONTENT_BUCKET: bucket }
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
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(notifResp.status, 202);

    // ping -> {}
    const pingResp = await handleMcpRequest(
      rpcRequest("ping", {}, { id: 42, token }),
      { CONTENT_BUCKET: bucket }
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
      { CONTENT_BUCKET: bucket }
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
      { CONTENT_BUCKET: bucket }
    );
    assert.equal(invalidReqResp.status, 400);
    assert.equal((await invalidReqResp.json()).error.code, -32600);

    // Unknown method (-32601)
    const unknownMethodResp = await handleMcpRequest(
      rpcRequest("nonexistent/method", {}, { id: 3, token }),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal((await unknownMethodResp.json()).error.code, -32601);

    // Unknown tool (-32602)
    const unknownToolResp = await handleMcpRequest(
      rpcRequest("tools/call", { name: "delete_everything", arguments: {} }, { id: 4, token }),
      { CONTENT_BUCKET: bucket }
    );
    assert.equal((await unknownToolResp.json()).error.code, -32602);
  });

  it("lists and executes all 6 MCP tools and all 3 MCP resources with strict user scoping & SSRF guards", async () => {
    const bucket = createInMemoryR2Bucket();
    const token = "rp_live_mcp_all_tools_token_0001";
    await seedPersonalApiToken(bucket, { userId: "user_mcp_tools", token, scopes: ["read", "write"] });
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
    const env = { CONTENT_BUCKET: bucket };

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

  it("enforces read-only Personal API Token scope on write MCP tools and wires cleanly through worker.fetch", async (t) => {
    const bucket = createInMemoryR2Bucket();
    const roToken = "rp_live_mcp_readonly_token_0001";
    await seedPersonalApiToken(bucket, { userId: "user_ro", token: roToken, scopes: ["read"] });

    setContainerFetchForTests(async (req) => {
      const receipt = existingOwnerReceipt(req, `Bearer ${roToken}`);
      if (receipt) return receipt;
      return new Response("Not Found", { status: 404 });
    });
    t.after(() => setContainerFetchForTests(null));

    const env = {
      CONTENT_BUCKET: bucket,
      WORKER_SHARED_SECRET: "test-worker-secret",
    };

    // Through worker.fetch: missing auth -> 401
    const unauth = await worker.fetch(
      rpcRequest("initialize", {}),
      env,
      {}
    );
    assert.equal(unauth.status, 401);
    assert.equal(unauth.headers.get("WWW-Authenticate"), "Bearer");

    // Through worker.fetch: valid read-only PAT can initialize and read memory, but cannot mutate memory
    const initResp = await worker.fetch(
      rpcRequest("initialize", { protocolVersion: "2025-03-26" }, { id: 1, token: roToken }),
      env,
      {}
    );
    assert.equal(initResp.status, 200);
    assert.equal((await initResp.json()).result.protocolVersion, "2025-03-26");

    const writeBlocked = await worker.fetch(
      rpcRequest(
        "tools/call",
        { name: "update_reading_memory", arguments: { section: "Interests", entry: "Should fail" } },
        { id: 2, token: roToken }
      ),
      env,
      {}
    );
    assert.equal(writeBlocked.status, 200);
    assert.equal((await writeBlocked.json()).result.isError, true);
  });
});
