import assert from "node:assert/strict";
import http from "node:http";
import { after, before, beforeEach, describe, it } from "node:test";

import {
  extractNotionDatabaseId,
  resetClerkJwksCacheForTests,
  resolveAuthenticatedTokenOwner,
  sanitizeReadwiseSourceUrl,
  setClerkJwtVerifierForTests,
  sha256Hex,
  verifyClerkJWT,
  verifyPersonalApiToken,
} from "../integrations.ts";
import worker, {
  buildContainerForwardRequest,
  resetEdgeRateLimitStoreForTests,
  setContainerFetchForTests,
} from "../index.ts";

function toBase64Url(input) {
  const buf = typeof input === "string" ? Buffer.from(input, "utf8") : Buffer.from(input);
  return buf
    .toString("base64")
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
}

async function createEphemeralRs256KeyPair(kid = "kid_emu_1") {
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
  const jwk = { ...publicJwk, kid, use: "sig", alg: "RS256" };
  const signJwt = async (payload, headerOverrides = {}) => {
    const header = { alg: "RS256", typ: "JWT", kid, ...headerOverrides };
    const headerPart = toBase64Url(JSON.stringify(header));
    const payloadPart = toBase64Url(JSON.stringify(payload));
    const sig = await crypto.subtle.sign(
      "RSASSA-PKCS1-v1_5",
      keyPair.privateKey,
      new TextEncoder().encode(`${headerPart}.${payloadPart}`)
    );
    return `${headerPart}.${payloadPart}.${toBase64Url(new Uint8Array(sig))}`;
  };
  return { keyPair, jwk, kid, signJwt };
}

function createMemoryR2Bucket() {
  const store = new Map();
  return {
    store,
    async get(key) {
      if (!store.has(key)) return null;
      const value = store.get(key);
      return {
        async text() {
          return String(value);
        },
        async json() {
          return JSON.parse(String(value));
        },
      };
    },
    async put(key, value) {
      store.set(key, typeof value === "string" ? value : JSON.stringify(value));
    },
    async delete(keys) {
      for (const k of Array.isArray(keys) ? keys : [keys]) {
        store.delete(k);
      }
    },
    async list(options = {}) {
      const prefix = options.prefix || "";
      const limit = options.limit || 1000;
      const startIndex = options.cursor ? Number.parseInt(options.cursor, 10) || 0 : 0;
      const matchedKeys = Array.from(store.keys())
        .filter((k) => k.startsWith(prefix))
        .sort((a, b) => a.localeCompare(b));
      const slice = matchedKeys.slice(startIndex, startIndex + limit);
      const nextIndex = startIndex + slice.length;
      const truncated = nextIndex < matchedKeys.length;
      return {
        objects: slice.map((key) => ({ key, uploaded: new Date() })),
        truncated,
        cursor: truncated ? String(nextIndex) : undefined,
      };
    },
  };
}

function createFakeCtx() {
  return {
    waitUntil() {},
  };
}

async function readRequestBody(req) {
  const chunks = [];
  for await (const chunk of req) {
    chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
  }
  return Buffer.concat(chunks).toString("utf8");
}

function startLocalIntegrationsEmulator(jwksKeys = []) {
  const recorded = {
    kindle: [],
    gmail: [],
    notion: [],
    readwise: [],
    jwks: [],
  };

  const seededMessages = {
    msg_stratechery_01: {
      id: "msg_stratechery_01",
      threadId: "thr_stratechery_01",
      snippet: "AI infrastructure economics are shifting from training clusters to inference latency...",
      internalDate: "1765180800000",
      payload: {
        mimeType: "multipart/alternative",
        headers: [
          { name: "Subject", value: "The Inference Era and Edge Computing" },
          { name: "From", value: '"Ben Thompson" <ben@stratechery.com>' },
          { name: "List-Id", value: "<stratechery.substack.com>" },
          { name: "List-Unsubscribe", value: "<https://stratechery.com/unsubscribe>" },
          { name: "Date", value: "Mon, 08 Dec 2025 08:00:00 +0000" },
        ],
        parts: [
          {
            mimeType: "text/plain",
            body: {
              data: toBase64Url(
                "AI infrastructure economics are shifting from training clusters to inference latency and local-first reading."
              ),
            },
          },
          {
            mimeType: "text/html",
            body: {
              data: toBase64Url(
                `<div class="preheader" style="display:none;max-height:0;overflow:hidden;">Invisible preheader text &zwnj;&nbsp;&zwnj;</div>
                 <table><tr><td><p><a href="https://stratechery.com">View in browser</a></p></td></tr>
                 <tr><td><article>
                   <h1>The Inference Era</h1>
                   <p>AI infrastructure economics are shifting from training clusters to inference latency.</p>
                   <img src="https://eotrx.substackcdn.com/open?token=abc" width="1" height="1" alt="" />
                   <img src="https://cdn.example.com/pixel.gif" width="1" height="1" />
                   <img src="https://substackcdn.com/image/fetch/open-weights-chart.png" width="640" height="360" alt="Inference cost curve" />
                   <blockquote><p>Latency is now the binding constraint for agentic systems.</p></blockquote>
                   <ul><li>Edge routing reduces tail latency</li><li>Local-first storage makes reading instantaneous</li></ul>
                   <div class="email-footer"><p>You received this email because you subscribed to Stratechery. Click here to unsubscribe.</p></div>
                 </article></td></tr></table>`
              ),
            },
          },
        ],
      },
    },
    msg_cjk_digest_02: {
      id: "msg_cjk_digest_02",
      threadId: "thr_cjk_digest_02",
      snippet: "本周精选长文：双语阅读与知识管理工作流",
      internalDate: "1765267200000",
      payload: {
        mimeType: "text/plain",
        headers: [
          { name: "Subject", value: "ReaderPod Weekly Bilingual Digest — 双语周刊" },
          { name: "From", value: "digest@getreaderpod.app" },
          { name: "List-Id", value: "<weekly.getreaderpod.app>" },
          { name: "Date", value: "Tue, 09 Dec 2025 08:00:00 +0000" },
        ],
        body: {
          data: toBase64Url("本周精选长文：如何在 iPhone 和 Kindle 上建立高效的双语阅读工作流。"),
        },
      },
    },
    msg_stratechery_03: {
      id: "msg_stratechery_03",
      threadId: "thr_stratechery_03",
      snippet: "Second Stratechery issue testing sender deduplication and newest subject selection.",
      internalDate: "1765353600000",
      payload: {
        mimeType: "text/html",
        headers: [
          { name: "Subject", value: "Cloudflare Edge and Sovereign Compute" },
          { name: "From", value: '"Ben Thompson" <BEN@stratechery.com>' },
          { name: "List-Id", value: "<stratechery.substack.com>" },
          { name: "Date", value: "Wed, 10 Dec 2025 08:00:00 +0000" },
        ],
        body: {
          data: toBase64Url("<article><h2>Sovereign Compute</h2><p>Edge workers remove cold starts for global readers.</p></article>"),
        },
      },
    },
    msg_lenny_04: {
      id: "msg_lenny_04",
      threadId: "thr_lenny_04",
      snippet: "How top product teams build retention loops.",
      internalDate: "1765300000000",
      payload: {
        mimeType: "text/html",
        headers: [
          { name: "Subject", value: "How Top Teams Design Retention Loops" },
          { name: "From", value: "Lenny's Newsletter <lenny@substack.com>" },
          { name: "List-Unsubscribe", value: "<https://lennysnewsletter.com/unsubscribe>" },
          { name: "Date", value: "Tue, 09 Dec 2025 17:06:40 +0000" },
        ],
        body: {
          data: toBase64Url("<article><h2>Retention Loops</h2><p>Habit-forming reading apps respect user attention.</p></article>"),
        },
      },
    },
    msg_morningbrew_05: {
      id: "msg_morningbrew_05",
      threadId: "thr_morningbrew_05",
      snippet: "Daily business briefing.",
      internalDate: "1765200000000",
      payload: {
        mimeType: "text/plain",
        headers: [
          { name: "Subject", value: "Markets Open Higher on AI Spending" },
          { name: "From", value: "newsletter@morningbrew.com" },
          { name: "Date", value: "Mon, 08 Dec 2025 13:20:00 +0000" },
        ],
        body: {
          data: toBase64Url("Morning Brew daily markets summary."),
        },
      },
    },
  };

  const server = http.createServer(async (req, res) => {
    const parsedUrl = new URL(req.url || "/", "http://127.0.0.1");
    const method = req.method || "GET";
    const pathname = parsedUrl.pathname;
    const rawBody = method === "POST" || method === "PUT" ? await readRequestBody(req) : "";
    let jsonBody = null;
    if (rawBody && (req.headers["content-type"] || "").includes("application/json")) {
      jsonBody = JSON.parse(rawBody);
    }

    const sendJson = (status, data, extraHeaders = {}) => {
      res.writeHead(status, { "Content-Type": "application/json", ...extraHeaders });
      res.end(JSON.stringify(data));
    };

    // 0. Clerk JWKS Emulator
    if (method === "GET" && pathname === "/.well-known/jwks.json") {
      recorded.jwks.push({ path: pathname });
      return sendJson(200, { keys: jwksKeys });
    }

    // 1. Kindle SMTP/HTTP Relay Emulator
    if (method === "POST" && pathname === "/kindle/relay") {
      const auth = req.headers["authorization"] || "";
      if (auth === "Bearer bad-relay-token") {
        return sendJson(401, { error: "invalid_relay_token" });
      }
      if (jsonBody?.to === "rate-limited@kindle.com") {
        return sendJson(429, { error: "too_many_requests" }, { "Retry-After": "45" });
      }
      recorded.kindle.push({ headers: req.headers, body: jsonBody });
      return sendJson(202, { delivery_id: `emu_kdl_${recorded.kindle.length}`, status: "queued" });
    }

    // 2. Gmail OAuth2 Token Exchange & Refresh + REST API Emulator
    if (method === "POST" && pathname === "/gmail/v1/oauth2/v4/token") {
      const form = new URLSearchParams(rawBody);
      const grantType = form.get("grant_type") || "";
      if (grantType === "refresh_token") {
        const refreshToken = form.get("refresh_token") || "";
        recorded.gmail.push({
          path: pathname,
          grant_type: grantType,
          refresh_token: refreshToken,
          client_id: form.get("client_id"),
          client_secret: form.get("client_secret"),
        });
        if (refreshToken === "revoked-refresh-token") {
          return sendJson(400, { error: "invalid_grant", error_description: "Token has been expired or revoked." });
        }
        return sendJson(200, {
          access_token: "valid-gmail-token",
          expires_in: 3600,
          token_type: "Bearer",
          scope: "https://www.googleapis.com/auth/gmail.readonly",
        });
      }

      const code = form.get("code") || "";
      if (code === "bad-code") {
        return sendJson(400, { error: "invalid_grant", error_description: "Malformed auth code." });
      }
      if (code === "server-500") {
        return sendJson(500, { error: "server_error", error_description: "Google token service unavailable." });
      }
      if (code === "empty-token") {
        return sendJson(200, { token_type: "Bearer", expires_in: 3600 });
      }
      recorded.gmail.push({
        path: pathname,
        code,
        client_id: form.get("client_id"),
        client_secret: form.get("client_secret"),
        redirect_uri: form.get("redirect_uri"),
        grant_type: grantType,
      });
      return sendJson(200, {
        access_token: "emu_gmail_access_tok_999",
        refresh_token: "emu_gmail_refresh_tok_888",
        expires_in: 3600,
        token_type: "Bearer",
        scope: "https://www.googleapis.com/auth/gmail.readonly",
      });
    }

    if (method === "GET" && pathname === "/gmail/v1/users/me/messages") {
      const auth = req.headers["authorization"] || "";
      if (auth !== "Bearer valid-gmail-token") {
        if (auth === "Bearer throttled-gmail-token") {
          return sendJson(429, { error: { code: 429, message: "Rate Limit Exceeded" } }, { "Retry-After": "30" });
        }
        return sendJson(401, { error: { code: 401, message: "Invalid Credentials" } });
      }
      const query = parsedUrl.searchParams.get("q") || "";
      const maxResultsParam = parsedUrl.searchParams.get("maxResults") || "";
      recorded.gmail.push({ path: pathname, query, maxResults: maxResultsParam });

      let refs;
      const fromMatch = /^from:\(([^)]+)\)/i.exec(query);
      if (fromMatch) {
        const filters = fromMatch[1]
          .split(/\s+OR\s+/i)
          .map((s) => s.trim().toLowerCase())
          .filter(Boolean);
        refs = Object.values(seededMessages)
          .filter((msg) => {
            const fromHeader = (msg.payload.headers.find((h) => h.name.toLowerCase() === "from")?.value || "").toLowerCase();
            return filters.some((f) => fromHeader.includes(f));
          })
          .map((m) => ({ id: m.id, threadId: m.threadId }));
      } else if (query.includes("category:updates") || query.includes("beehiiv")) {
        refs = Object.values(seededMessages).map((m) => ({ id: m.id, threadId: m.threadId }));
      } else {
        refs = [
          { id: "msg_stratechery_01", threadId: "thr_stratechery_01" },
          { id: "msg_cjk_digest_02", threadId: "thr_cjk_digest_02" },
        ];
      }
      return sendJson(200, {
        messages: refs,
        resultSizeEstimate: refs.length,
      });
    }

    if (method === "GET" && pathname.startsWith("/gmail/v1/users/me/messages/")) {
      const auth = req.headers["authorization"] || "";
      if (auth !== "Bearer valid-gmail-token") {
        return sendJson(401, { error: { code: 401, message: "Invalid Credentials" } });
      }
      const msgId = decodeURIComponent(pathname.slice("/gmail/v1/users/me/messages/".length));
      const found = seededMessages[msgId];
      if (!found) {
        return sendJson(404, { error: { code: 404, message: "Not Found" } });
      }
      const format = parsedUrl.searchParams.get("format") || "full";
      const metadataHeaders = parsedUrl.searchParams.getAll("metadataHeaders");
      recorded.gmail.push({ path: pathname, msgId, format, metadataHeaders });
      if (format === "metadata") {
        const wanted = new Set(metadataHeaders.map((h) => h.toLowerCase()));
        return sendJson(200, {
          id: found.id,
          threadId: found.threadId,
          internalDate: found.internalDate,
          payload: {
            headers: (found.payload.headers || []).filter((h) => wanted.size === 0 || wanted.has(h.name.toLowerCase())),
          },
        });
      }
      return sendJson(200, found);
    }

    // 3. Notion Databases & Pages API Emulator
    if (method === "GET" && pathname.startsWith("/v1/databases/") && !pathname.endsWith("/query")) {
      const auth = req.headers["authorization"] || "";
      const notionVersion = req.headers["notion-version"] || "";
      if (!notionVersion) {
        return sendJson(400, { object: "error", code: "missing_version", message: "Notion-Version header required" });
      }
      if (auth === "Bearer invalid-notion-key") {
        return sendJson(401, { object: "error", code: "unauthorized", message: "API token is invalid." });
      }
      const dbId = decodeURIComponent(pathname.slice("/v1/databases/".length));
      if (dbId === "db_cjk_title") {
        return sendJson(200, {
          object: "database",
          id: dbId,
          properties: {
            "标题": { id: "title", type: "title", title: {} },
            "URL": { id: "url", type: "url", url: {} },
          },
        });
      }
      if (dbId === "db_readerpod_articles" || dbId === "83a1b2c3-d4e5-4f67-8901-23456789abcd") {
        return sendJson(200, {
          object: "database",
          id: dbId,
          properties: {
            Title: { id: "title", type: "title", title: {} },
            Source: { id: "url", type: "url", url: {} },
          },
        });
      }
      return sendJson(404, { object: "error", code: "object_not_found", message: "Database not found" });
    }

    if (method === "POST" && pathname.startsWith("/v1/databases/") && pathname.endsWith("/query")) {
      const auth = req.headers["authorization"] || "";
      const notionVersion = req.headers["notion-version"] || "";
      if (!notionVersion) {
        return sendJson(400, { object: "error", code: "missing_version", message: "Notion-Version header required" });
      }
      if (auth === "Bearer invalid-notion-key") {
        return sendJson(401, { object: "error", code: "unauthorized", message: "API token is invalid." });
      }
      if (auth === "Bearer throttled-notion-key") {
        return sendJson(429, { object: "error", code: "rate_limited", message: "Rate limited" }, { "Retry-After": "12" });
      }
      recorded.notion.push({ path: pathname, headers: req.headers, body: jsonBody });
      return sendJson(200, {
        object: "list",
        has_more: false,
        next_cursor: null,
        results: [
          {
            id: "notion-import-1",
            url: "https://www.notion.so/notion-import-1",
            created_time: "2026-12-01T10:00:00.000Z",
            last_edited_time: "2026-12-05T12:30:00.000Z",
            properties: {
              "标题": {
                type: "title",
                title: [{ plain_text: "Local-First Software Architecture" }],
              },
              Source: {
                type: "url",
                url: "https://www.inkandswitch.com/local-first/",
              },
              Tags: {
                type: "multi_select",
                multi_select: [{ name: "architecture" }, { name: "local-first" }],
              },
              Notes: {
                type: "rich_text",
                rich_text: [{ plain_text: "Seven ideals for local-first software." }],
              },
            },
          },
        ],
      });
    }

    if (method === "POST" && pathname === "/v1/pages") {
      const auth = req.headers["authorization"] || "";
      const notionVersion = req.headers["notion-version"] || "";
      if (!notionVersion) {
        return sendJson(400, { object: "error", code: "missing_version", message: "Notion-Version header required" });
      }
      if (auth === "Bearer invalid-notion-key") {
        return sendJson(401, { object: "error", code: "unauthorized", message: "API token is invalid." });
      }
      if (auth === "Bearer throttled-notion-key") {
        return sendJson(429, { object: "error", code: "rate_limited", message: "Rate limited" }, { "Retry-After": "15" });
      }
      recorded.notion.push({ headers: req.headers, body: jsonBody });
      return sendJson(200, {
        object: "page",
        id: `notion-page-${recorded.notion.length}`,
        url: `https://www.notion.so/readerpod-page-${recorded.notion.length}`,
      });
    }

    // 4. Readwise Highlights v2 API Emulator
    if (method === "POST" && pathname === "/api/v2/highlights/") {
      const auth = req.headers["authorization"] || "";
      if (!auth.startsWith("Token ")) {
        return sendJson(401, { detail: "Authentication credentials must use Token scheme." });
      }
      if (auth === "Token invalid-rw-token") {
        return sendJson(401, { detail: "Invalid token." });
      }
      if (auth === "Token throttled-rw-token") {
        return sendJson(429, { detail: "Request was throttled." }, { "Retry-After": "20" });
      }
      // Enforce Readwise v2 API rule: source_url, if present, must be http:// or https://
      for (const h of jsonBody?.highlights || []) {
        if (h.source_url !== undefined) {
          let validHttp = false;
          try {
            const parsed = new URL(h.source_url);
            validHttp = parsed.protocol === "http:" || parsed.protocol === "https:";
          } catch {
            validHttp = false;
          }
          if (!validHttp) {
            return sendJson(400, { source_url: ["Enter a valid URL."] });
          }
        }
      }
      recorded.readwise.push({ headers: req.headers, body: jsonBody });
      return sendJson(200, [{ id: 9000 + recorded.readwise.length, title: jsonBody?.highlights?.[0]?.title || "Article" }]);
    }

    sendJson(404, { error: "not_found", pathname });
  });

  return new Promise((resolve) => {
    server.listen(0, "127.0.0.1", () => {
      const addr = server.address();
      const baseUrl = `http://127.0.0.1:${addr.port}`;
      resolve({
        baseUrl,
        recorded,
        reset() {
          recorded.kindle.length = 0;
          recorded.gmail.length = 0;
          recorded.notion.length = 0;
          recorded.readwise.length = 0;
          recorded.jwks.length = 0;
        },
        close() {
          return new Promise((done) => server.close(() => done()));
        },
      });
    });
  });
}

describe("ReaderPod Edge Integrations — Local API Emulator E2E Suite", () => {
  let emulator;
  let clerkKeyPair;

  before(async () => {
    clerkKeyPair = await createEphemeralRs256KeyPair("kid_emu_1");
    emulator = await startLocalIntegrationsEmulator([clerkKeyPair.jwk]);
  });

  after(async () => {
    setContainerFetchForTests(null);
    setClerkJwtVerifierForTests(null);
    await emulator.close();
  });

  beforeEach(() => {
    resetEdgeRateLimitStoreForTests();
    resetClerkJwksCacheForTests();
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
    emulator.reset();
  });

  function buildEnv(overrides = {}) {
    return {
      CONTENT_BUCKET: createMemoryR2Bucket(),
      CLERK_ISSUER: emulator.baseUrl,
      CLERK_JWKS_URL: `${emulator.baseUrl}/.well-known/jwks.json`,
      WORKER_SHARED_SECRET: "test-worker-shared-secret",
      KINDLE_SMTP_RELAY_URL: `${emulator.baseUrl}/kindle/relay`,
      KINDLE_SMTP_RELAY_TOKEN: "valid-relay-token",
      GMAIL_API_BASE_URL: `${emulator.baseUrl}/gmail/v1`,
      NOTION_API_BASE_URL: emulator.baseUrl,
      READWISE_API_BASE_URL: emulator.baseUrl,
      ...overrides,
    };
  }

  async function signValidClerkJwt(sub, extraClaims = {}) {
    const nowSec = Math.floor(Date.now() / 1000);
    return clerkKeyPair.signJwt({
      sub,
      iss: emulator.baseUrl,
      exp: nowSec + 3600,
      nbf: nowSec - 10,
      ...extraClaims,
    });
  }

  // --------------------------------------------------------------------------
  // 1. Send-to-Kindle
  // --------------------------------------------------------------------------

  it("POST /v1/integrations/kindle/send delivers formatted HTML attachment via SMTP relay emulator", async () => {
    const env = buildEnv();
    const req = new Request("https://edge.getreaderpod.app/v1/integrations/kindle/send", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        to: "alex_reader@free.kindle.com",
        title: "How to Think for Yourself",
        author: "Paul Graham",
        url: "https://paulgraham.com/think.html",
        blocks: [
          { kind: "heading", heading_level: 2, plain_text: "Independent Mindedness" },
          { kind: "paragraph", plain_text: "There are some kinds of work that you can't do well without thinking differently from your peers." },
        ],
      }),
    });

    const resp = await worker.fetch(req, env, createFakeCtx());
    assert.equal(resp.status, 200);
    const data = await resp.json();
    assert.equal(data.ok, true);
    assert.equal(data.to, "alex_reader@free.kindle.com");
    assert.equal(data.mode, "smtp_relay");
    assert.equal(data.delivery_id, "emu_kdl_1");
    assert.equal(data.filename, "how-to-think-for-yourself.html");
    assert.ok(data.bytes > 100);

    assert.equal(emulator.recorded.kindle.length, 1);
    const delivered = emulator.recorded.kindle[0].body;
    assert.equal(delivered.to, "alex_reader@free.kindle.com");
    assert.equal(delivered.attachments.length, 1);
    const decodedHtml = Buffer.from(delivered.attachments[0].content_base64, "base64").toString("utf8");
    assert.ok(decodedHtml.includes("<h1>How to Think for Yourself</h1>"));
    assert.ok(decodedHtml.includes("<h2>Independent Mindedness</h2>"));
    assert.ok(decodedHtml.includes("By Paul Graham"));
  });

  it("POST /v1/integrations/kindle/send falls back to Cloudflare env.EMAIL binding when relay URL is unset", async () => {
    const sentEmails = [];
    const env = buildEnv({
      KINDLE_SMTP_RELAY_URL: undefined,
      EMAIL: {
        async send(message) {
          sentEmails.push(message);
          return { messageId: "cf_msg_991" };
        },
      },
    });

    const req = new Request("https://edge.getreaderpod.app/v1/integrations/kindle/send", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        kindle_email: "reader@kindle.com",
        title: "Cloudflare Email Delivery",
        html_content: "<p>Direct delivery via Cloudflare Email binding.</p>",
      }),
    });

    const resp = await worker.fetch(req, env, createFakeCtx());
    assert.equal(resp.status, 200);
    const data = await resp.json();
    assert.equal(data.ok, true);
    assert.equal(data.mode, "cloudflare_email");
    assert.equal(data.delivery_id, "cf_msg_991");
    assert.equal(sentEmails.length, 1);
    assert.equal(sentEmails[0].to, "reader@kindle.com");
    assert.ok(sentEmails[0].html.includes("Direct delivery via Cloudflare Email binding."));
    assert.ok(Array.isArray(sentEmails[0].attachments), "env.EMAIL.send must include attachments array");
    assert.equal(sentEmails[0].attachments.length, 1);
    assert.equal(sentEmails[0].attachments[0].filename, "cloudflare-email-delivery.html");
    assert.equal(sentEmails[0].attachments[0].type, "text/html");
    assert.equal(sentEmails[0].attachments[0].disposition, "attachment");
    assert.ok(sentEmails[0].attachments[0].content instanceof Uint8Array);
    const decodedAttachment = new TextDecoder().decode(sentEmails[0].attachments[0].content);
    assert.ok(decodedAttachment.includes("Direct delivery via Cloudflare Email binding."));
  });

  it("POST /v1/integrations/kindle/send rejects non-Kindle emails and propagates 401/429 relay errors", async () => {
    const env = buildEnv();

    // Invalid email domain
    const badEmailResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/kindle/send", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ to: "alex@gmail.com", title: "Test", html_content: "<p>Hello</p>" }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(badEmailResp.status, 400);
    const badEmailData = await badEmailResp.json();
    assert.equal(badEmailData.code, "INVALID_KINDLE_EMAIL");

    // 401 from relay
    const unauthResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/kindle/send", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ to: "alex@kindle.com", title: "Test", html_content: "<p>Hello</p>" }),
      }),
      buildEnv({ KINDLE_SMTP_RELAY_TOKEN: "bad-relay-token" }),
      createFakeCtx()
    );
    assert.equal(unauthResp.status, 401);

    // 429 from relay with Retry-After
    const rateLimitResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/kindle/send", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ to: "rate-limited@kindle.com", title: "Test", html_content: "<p>Hello</p>" }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(rateLimitResp.status, 429);
    assert.equal(rateLimitResp.headers.get("Retry-After"), "45");

    // 503 when neither relay nor env.EMAIL configured
    const unconfiguredResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/kindle/send", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ to: "alex@kindle.com", title: "Test", html_content: "<p>Hello</p>" }),
      }),
      buildEnv({ KINDLE_SMTP_RELAY_URL: undefined, EMAIL: undefined }),
      createFakeCtx()
    );
    assert.equal(unconfiguredResp.status, 503);
  });

  // --------------------------------------------------------------------------
  // 2. Gmail Connect & Sync
  // --------------------------------------------------------------------------

  it("GET /v1/integrations/gmail/connect supports Google OAuth2, Emulator, and Unconfigured modes", async () => {
    // Google OAuth2 mode
    const oauthResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/connect?redirect_uri=readerpod://oauth/gmail&state=st_123"),
      buildEnv({ GMAIL_CLIENT_ID: "12345.apps.googleusercontent.com" }),
      createFakeCtx()
    );
    assert.equal(oauthResp.status, 200);
    const oauthData = await oauthResp.json();
    assert.equal(oauthData.configured, true);
    assert.equal(oauthData.mode, "google_oauth2");
    assert.ok(oauthData.auth_url.startsWith("https://accounts.google.com/o/oauth2/v2/auth?"));
    assert.ok(oauthData.auth_url.includes("client_id=12345.apps.googleusercontent.com"));
    assert.ok(oauthData.auth_url.includes("state=st_123"));

    // Emulator mode (no GMAIL_CLIENT_ID, has GMAIL_API_BASE_URL)
    const emuResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/connect"),
      buildEnv({ GMAIL_CLIENT_ID: undefined }),
      createFakeCtx()
    );
    assert.equal(emuResp.status, 200);
    const emuData = await emuResp.json();
    assert.equal(emuData.configured, true);
    assert.equal(emuData.mode, "emulator");
    assert.ok(emuData.auth_url.startsWith(`${emulator.baseUrl}/gmail/v1/oauth2/v2/auth?`));

    // Unconfigured mode
    const noneResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/connect"),
      buildEnv({ GMAIL_CLIENT_ID: undefined, GMAIL_API_BASE_URL: undefined }),
      createFakeCtx()
    );
    assert.equal(noneResp.status, 200);
    const noneData = await noneResp.json();
    assert.equal(noneData.configured, false);
    assert.equal(noneData.auth_url, null);

    // Invalid redirect_uri rejected
    const badRedirect = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/connect?redirect_uri=javascript:alert(1)"),
      buildEnv(),
      createFakeCtx()
    );
    assert.equal(badRedirect.status, 400);
  });

  it("GET /v1/integrations/gmail/callback exchanges code via emulator and redirects to readerpod://oauth/gmail", async () => {
    const env = buildEnv({
      GMAIL_CLIENT_ID: "test-client-id",
      GMAIL_CLIENT_SECRET: "test-client-secret",
      EDGE_REQUIRE_AUTH: "true",
    });

    // 302 redirect on success (even without Bearer auth because OAuth callbacks come from the browser)
    const redirectResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/callback?code=auth_code_123&state=st_abc"),
      env,
      createFakeCtx()
    );
    assert.equal(redirectResp.status, 302);
    const location = redirectResp.headers.get("Location") || "";
    assert.ok(location.startsWith("readerpod://oauth/gmail?"), `Unexpected Location: ${location}`);
    const parsedLoc = new URL(location);
    assert.equal(parsedLoc.searchParams.get("access_token"), "emu_gmail_access_tok_999");
    assert.equal(parsedLoc.searchParams.get("refresh_token"), "emu_gmail_refresh_tok_888");
    assert.equal(parsedLoc.searchParams.get("expires_in"), "3600");
    assert.equal(parsedLoc.searchParams.get("state"), "st_abc");

    assert.equal(emulator.recorded.gmail.length, 1);
    assert.equal(emulator.recorded.gmail[0].code, "auth_code_123");
    assert.equal(emulator.recorded.gmail[0].client_secret, "test-client-secret");
    assert.equal(emulator.recorded.gmail[0].grant_type, "authorization_code");

    // JSON response when format=json
    const jsonResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/callback?code=auth_code_456&state=st_json&format=json"),
      env,
      createFakeCtx()
    );
    assert.equal(jsonResp.status, 200);
    const jsonData = await jsonResp.json();
    assert.equal(jsonData.ok, true);
    assert.equal(jsonData.access_token, "emu_gmail_access_tok_999");
    assert.equal(jsonData.refresh_token, "emu_gmail_refresh_tok_888");
    assert.equal(jsonData.state, "st_json");

    // Error param redirects 302
    const errRedirect = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/callback?error=access_denied&state=st_err"),
      env,
      createFakeCtx()
    );
    assert.equal(errRedirect.status, 302);
    assert.equal(
      errRedirect.headers.get("Location"),
      "readerpod://oauth/gmail?error=access_denied&state=st_err"
    );

    // Error param with format=json returns 400
    const errJson = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/callback?error=access_denied&format=json"),
      env,
      createFakeCtx()
    );
    assert.equal(errJson.status, 400);

    // Missing code returns 400 MISSING_OAUTH_CODE
    const missingCode = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/callback"),
      env,
      createFakeCtx()
    );
    assert.equal(missingCode.status, 400);
    assert.equal((await missingCode.json()).code, "MISSING_OAUTH_CODE");

    // P1 #18: ALL error branches after ?code= return 302 readerpod://oauth/gmail?error=<code>&state=...
    // when format !== "json" and Accept does not prefer application/json (ASWebAuthenticationSession)
    const browserHeaders = { Accept: "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8" };

    // 1. Unconfigured -> 302 redirect (browser) vs 503 JSON (format=json / Accept: application/json)
    const unconfiguredRedirect = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/callback?code=abc&state=st_unconf", {
        headers: browserHeaders,
      }),
      buildEnv({ GMAIL_CLIENT_ID: undefined, GMAIL_API_BASE_URL: undefined }),
      createFakeCtx()
    );
    assert.equal(unconfiguredRedirect.status, 302);
    assert.equal(
      unconfiguredRedirect.headers.get("Location"),
      "readerpod://oauth/gmail?error=GMAIL_OAUTH_UNCONFIGURED&state=st_unconf"
    );

    const unconfiguredJson = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/callback?code=abc&format=json"),
      buildEnv({ GMAIL_CLIENT_ID: undefined, GMAIL_API_BASE_URL: undefined }),
      createFakeCtx()
    );
    assert.equal(unconfiguredJson.status, 503);
    assert.equal((await unconfiguredJson.json()).code, "GMAIL_OAUTH_UNCONFIGURED");

    // 2. Token exchange 4xx -> 302 redirect (browser) vs 401 JSON (Accept: application/json)
    const badCodeRedirect = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/callback?code=bad-code&state=st_4xx", {
        headers: browserHeaders,
      }),
      env,
      createFakeCtx()
    );
    assert.equal(badCodeRedirect.status, 302);
    assert.equal(
      badCodeRedirect.headers.get("Location"),
      "readerpod://oauth/gmail?error=GMAIL_TOKEN_EXCHANGE_FAILED&state=st_4xx"
    );

    const badCodeJson = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/callback?code=bad-code&state=st_4xx", {
        headers: { Accept: "application/json" },
      }),
      env,
      createFakeCtx()
    );
    assert.equal(badCodeJson.status, 401);
    assert.equal((await badCodeJson.json()).code, "GMAIL_TOKEN_EXCHANGE_FAILED");

    // 3. Token exchange 5xx -> 302 redirect
    const serverErrRedirect = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/callback?code=server-500&state=st_5xx"),
      env,
      createFakeCtx()
    );
    assert.equal(serverErrRedirect.status, 302);
    assert.equal(
      serverErrRedirect.headers.get("Location"),
      "readerpod://oauth/gmail?error=GMAIL_TOKEN_EXCHANGE_FAILED&state=st_5xx"
    );

    // 4. Missing access_token in 200 payload -> 302 redirect
    const emptyTokenRedirect = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/callback?code=empty-token&state=st_empty"),
      env,
      createFakeCtx()
    );
    assert.equal(emptyTokenRedirect.status, 302);
    assert.equal(
      emptyTokenRedirect.headers.get("Location"),
      "readerpod://oauth/gmail?error=GMAIL_TOKEN_EXCHANGE_FAILED&state=st_empty"
    );

    // 5. Network failure -> 302 redirect
    const networkFailRedirect = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/callback?code=net-err&state=st_net"),
      buildEnv({ GMAIL_API_BASE_URL: "http://127.0.0.1:1" }),
      createFakeCtx()
    );
    assert.equal(networkFailRedirect.status, 302);
    assert.equal(
      networkFailRedirect.headers.get("Location"),
      "readerpod://oauth/gmail?error=GMAIL_TOKEN_EXCHANGE_FAILED&state=st_net"
    );
  });

  it("POST /v1/integrations/gmail/sync fetches and normalizes English + CJK newsletters from Gmail emulator", async () => {
    const env = buildEnv();
    const resp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/sync", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          access_token: "valid-gmail-token",
          max_results: 5,
        }),
      }),
      env,
      createFakeCtx()
    );

    assert.equal(resp.status, 200);
    const data = await resp.json();
    assert.equal(data.ok, true);
    assert.equal(data.synced_count, 2);
    assert.equal(data.items.length, 2);

    const first = data.items[0];
    assert.equal(first.id, "msg_stratechery_01");
    assert.equal(first.title, "The Inference Era and Edge Computing");
    assert.equal(first.sender_name, "Ben Thompson");
    assert.equal(first.sender_email, "ben@stratechery.com");
    assert.equal(first.source, "gmail");
    assert.ok(first.html_content.includes("<h1>The Inference Era</h1>"));
    assert.ok(first.word_count >= 10);

    const second = data.items[1];
    assert.equal(second.id, "msg_cjk_digest_02");
    assert.ok(second.title.includes("双语周刊"));
    assert.ok(second.plain_text.includes("双语阅读工作流"));
    assert.ok(data.query.includes("-from:usps.com"), "Default Gmail query should exclude shipping/receipts");
  });

  it("POST /v1/integrations/gmail/sync handles missing token (401), expired token (401), and 429 rate limit", async () => {
    const env = buildEnv();

    const missingResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/sync", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({}),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(missingResp.status, 401);

    const expiredResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/sync", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ access_token: "expired-gmail-token" }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(expiredResp.status, 401);

    const throttledResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/sync", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ access_token: "throttled-gmail-token" }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(throttledResp.status, 429);
    assert.equal(throttledResp.headers.get("Retry-After"), "30");
  });

  it("POST /v1/integrations/gmail/senders discovers, deduplicates, and sorts newsletter senders via lightweight metadata", async () => {
    const env = buildEnv();

    // Missing token (even with empty body) returns 401 GMAIL_TOKEN_REQUIRED
    const missingResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/senders", { method: "POST" }),
      env,
      createFakeCtx()
    );
    assert.equal(missingResp.status, 401);
    assert.equal((await missingResp.json()).code, "GMAIL_TOKEN_REQUIRED");

    const resp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/senders", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ access_token: "valid-gmail-token" }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(resp.status, 200);
    const data = await resp.json();
    assert.equal(data.ok, true);
    assert.equal(data.total_scanned, 5);
    assert.equal(data.senders.length, 4);

    // Verify metadata-only fetches and maxResults=150
    const listCall = emulator.recorded.gmail.find((c) => c.path === "/gmail/v1/users/me/messages");
    assert.equal(listCall.maxResults, "150");
    assert.ok(listCall.query.includes("beehiiv"));
    assert.ok(listCall.query.includes("-from:usps.com"));
    const metaCalls = emulator.recorded.gmail.filter((c) => c.format === "metadata");
    assert.equal(metaCalls.length, 5);
    assert.ok(metaCalls[0].metadataHeaders.includes("From"));
    assert.ok(metaCalls[0].metadataHeaders.includes("List-Unsubscribe"));

    // Sorted alphabetically by sender_name: Ben Thompson, Getreaderpod, Lenny's Newsletter, Morningbrew
    assert.deepEqual(
      data.senders.map((s) => s.sender_name),
      ["Ben Thompson", "Getreaderpod", "Lenny's Newsletter", "Morningbrew"]
    );

    // Ben Thompson deduplicated across ben@stratechery.com & BEN@stratechery.com
    const ben = data.senders[0];
    assert.equal(ben.sender_email, "ben@stratechery.com");
    assert.equal(ben.domain, "stratechery.com");
    assert.equal(ben.issue_count, 2);
    assert.equal(ben.latest_subject, "Cloudflare Edge and Sovereign Compute");
    assert.equal(ben.has_list_header, true);

    const morningBrew = data.senders[3];
    assert.equal(morningBrew.sender_email, "newsletter@morningbrew.com");
    assert.equal(morningBrew.has_list_header, false);
  });

  it("automatically refreshes expired/empty Gmail OAuth access_token on 401 for both /senders and /sync", async () => {
    const env = buildEnv({
      GMAIL_CLIENT_ID: "test-gmail-client-id",
      GMAIL_CLIENT_SECRET: "test-gmail-client-secret",
    });

    // 1. Expired access_token triggers refresh on 401 in /gmail/senders
    const sendersResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/senders", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          access_token: "expired-gmail-token",
          refresh_token: "valid-gmail-refresh-token",
        }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(sendersResp.status, 200);
    const sendersData = await sendersResp.json();
    assert.equal(sendersData.ok, true);
    assert.equal(sendersData.refreshed_access_token, "valid-gmail-token");
    assert.equal(sendersData.expires_in, 3600);
    assert.equal(sendersData.senders.length, 4);

    const refreshCalls = emulator.recorded.gmail.filter((c) => c.grant_type === "refresh_token");
    assert.equal(refreshCalls.length, 1);
    assert.equal(refreshCalls[0].refresh_token, "valid-gmail-refresh-token");
    assert.equal(refreshCalls[0].client_id, "test-gmail-client-id");
    assert.equal(refreshCalls[0].client_secret, "test-gmail-client-secret");

    // 2. Empty access_token + valid refresh_token proactively refreshes in /gmail/sync
    emulator.reset();
    const syncResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/sync", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          access_token: "",
          refresh_token: "valid-gmail-refresh-token",
          followed_senders: ["lenny@substack.com"],
        }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(syncResp.status, 200);
    const syncData = await syncResp.json();
    assert.equal(syncData.ok, true);
    assert.equal(syncData.refreshed_access_token, "valid-gmail-token");
    assert.equal(syncData.expires_in, 3600);
    assert.equal(syncData.synced_count, 1);
    assert.equal(syncData.items[0].sender_email, "lenny@substack.com");

    // 3. Revoked refresh_token returns 401 GMAIL_UNAUTHORIZED
    const revokedResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/sync", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          access_token: "expired-gmail-token",
          refresh_token: "revoked-refresh-token",
        }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(revokedResp.status, 401);
    assert.equal((await revokedResp.json()).code, "GMAIL_UNAUTHORIZED");
  });

  it("POST /v1/integrations/gmail/sync filters by followed_senders and parses clean structured HTML blocks", async () => {
    const env = buildEnv();
    const resp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/gmail/sync", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          access_token: "valid-gmail-token",
          followed_senders: ["ben@stratechery.com", "lenny@substack.com"],
          max_results: 30,
        }),
      }),
      env,
      createFakeCtx()
    );

    assert.equal(resp.status, 200);
    const data = await resp.json();
    assert.equal(data.ok, true);
    assert.equal(data.query, "from:(ben@stratechery.com OR lenny@substack.com)");
    assert.equal(data.synced_count, 3);

    const stratechery = data.items.find((i) => i.id === "msg_stratechery_01");
    assert.ok(stratechery, "Expected msg_stratechery_01 in followed sync results");
    assert.ok(Array.isArray(stratechery.blocks) && stratechery.blocks.length >= 6);

    const blockTypes = stratechery.blocks.map((b) => b.block_type);
    assert.ok(blockTypes.includes("heading"), "Should preserve heading block");
    assert.ok(blockTypes.includes("paragraph"), "Should preserve paragraph block");
    assert.ok(blockTypes.includes("image"), "Should preserve editorial inline image block");
    assert.ok(blockTypes.includes("blockquote"), "Should preserve blockquote block");
    assert.ok(blockTypes.includes("list_item"), "Should preserve list_item blocks");

    const heading = stratechery.blocks.find((b) => b.block_type === "heading");
    assert.equal(heading.level, 1);
    assert.equal(heading.plain_text, "The Inference Era");

    const images = stratechery.blocks.filter((b) => b.block_type === "image");
    assert.equal(images.length, 1, "Tracking pixels must be filtered out, keeping only editorial image");
    assert.equal(images[0].media_ref, "https://substackcdn.com/image/fetch/open-weights-chart.png");
    assert.equal(images[0].plain_text, "Inference cost curve");
    assert.equal(stratechery.hero_image_url, "https://substackcdn.com/image/fetch/open-weights-chart.png");

    // Preheader, "View in browser", and unsubscribe footer must be stripped
    const allBlockText = stratechery.blocks.map((b) => b.plain_text).join(" ");
    assert.equal(allBlockText.includes("Invisible preheader"), false, "Preheader must be stripped");
    assert.equal(allBlockText.includes("View in browser"), false, "View-in-browser chrome must be stripped");
    assert.equal(allBlockText.toLowerCase().includes("unsubscribe"), false, "Unsubscribe footer must be stripped");

    // Sequential positions and deterministic locator_ids
    stratechery.blocks.forEach((b, idx) => {
      assert.equal(b.position, idx);
      assert.ok(b.locator_id.startsWith(`blk_v1_${String(idx).padStart(4, "0")}_`));
    });
  });

  it("Cloudflare Email Routing email() ingests forwarded newsletters to R2 and serves GET /v1/integrations/forwarding/inbox", async () => {
    const bucket = createMemoryR2Bucket();
    const env = buildEnv({ CONTENT_BUCKET: bucket });

    const boundary = "----=_Part_ReaderPod_001";
    const rawMime = [
      "From: =?UTF-8?B?U3RyYXRlY2hlcnkgRGlzcGF0Y2g=?= <dispatch@stratechery.com>",
      "To: reader-a7f2@mail.getreaderpod.app",
      "Subject: Fwd: =?UTF-8?B?5Y+M6K+t6ZiF6K+75ZGo5YiK?=",
      "Date: Tue, 09 Dec 2025 10:30:00 +0000",
      "Message-ID: <fwd-msg-001@stratechery.com>",
      `Content-Type: multipart/alternative; boundary="${boundary}"`,
      "",
      `--${boundary}`,
      'Content-Type: text/plain; charset="utf-8"',
      "Content-Transfer-Encoding: 8bit",
      "",
      "Fallback plain text content.",
      `--${boundary}`,
      'Content-Type: text/html; charset="utf-8"',
      "Content-Transfer-Encoding: quoted-printable",
      "",
      '<div style=3D"display:none">Hidden preheader</div>',
      "<h2>Edge Reading Pipelines</h2>",
      "<p>Cloudflare Email Routing delivers forwarded issues directly into R2 =E2=80=94 zero polling latency.</p>",
      '<img src=3D"https://cdn.example.com/pixel.gif" width=3D"1" height=3D"1" />',
      '<img src=3D"https://cdn.example.com/architecture.png" width=3D"800" height=3D"420" alt=3D"Pipeline diagram" />',
      "<blockquote><p>Own your reading inbox with zero lock-in.</p></blockquote>",
      '<footer><p>Unsubscribe from this list at any time.</p></footer>',
      `--${boundary}--`,
    ].join("\r\n");

    const rawStream = new ReadableStream({
      start(controller) {
        controller.enqueue(new TextEncoder().encode(rawMime));
        controller.close();
      },
    });

    let rejectedReason = null;
    await worker.email(
      {
        from: "alex@gmail.com",
        to: "reader-a7f2@mail.getreaderpod.app",
        headers: new Headers({
          from: "=?UTF-8?B?U3RyYXRlY2hlcnkgRGlzcGF0Y2g=?= <dispatch@stratechery.com>",
          subject: "Fwd: =?UTF-8?B?5Y+M6K+t6ZiF6K+75ZGo5YiK?=",
          date: "Tue, 09 Dec 2025 10:30:00 +0000",
        }),
        raw: rawStream,
        rawSize: rawMime.length,
        setReject(reason) {
          rejectedReason = reason;
        },
      },
      env,
      createFakeCtx()
    );

    assert.equal(rejectedReason, null);
    const storedKeys = Array.from(bucket.store.keys()).filter((k) => k.startsWith("forwarding/inbox/a7f2/"));
    assert.equal(storedKeys.length, 1, "Forwarded email must be persisted under forwarding/inbox/<token>/");

    // Fetch via bare token, reader- prefix, AND full email address
    for (const tokenQuery of ["a7f2", "reader-a7f2", "reader-a7f2@mail.getreaderpod.app"]) {
      const inboxResp = await worker.fetch(
        new Request(`https://edge.getreaderpod.app/v1/integrations/forwarding/inbox?token=${encodeURIComponent(tokenQuery)}`),
        env,
        createFakeCtx()
      );
      assert.equal(inboxResp.status, 200);
      const inboxData = await inboxResp.json();
      assert.equal(inboxData.ok, true);
      assert.equal(inboxData.token, "a7f2");
      assert.equal(inboxData.forwarding_address, "reader-a7f2@mail.getreaderpod.app");
      assert.equal(inboxData.count, 1);
      assert.equal(inboxData.items.length, 1);

      const item = inboxData.items[0];
      assert.equal(item.source, "forwarding");
      assert.equal(item.title, "双语阅读周刊");
      assert.equal(item.sender_name, "Stratechery Dispatch");
      assert.equal(item.sender_email, "dispatch@stratechery.com");
      assert.equal(item.hero_image_url, "https://cdn.example.com/architecture.png");
      assert.ok(item.blocks.some((b) => b.block_type === "heading" && b.plain_text === "Edge Reading Pipelines"));
      assert.ok(item.blocks.some((b) => b.block_type === "paragraph" && b.plain_text.includes("zero polling latency")));
      assert.ok(item.blocks.some((b) => b.block_type === "blockquote" && b.plain_text.includes("zero lock-in")));
      assert.ok(item.blocks.some((b) => b.block_type === "image" && b.media_ref === "https://cdn.example.com/architecture.png"));
      const joinedText = item.blocks.map((b) => b.plain_text).join(" ");
      assert.equal(joinedText.includes("Hidden preheader"), false);
      assert.equal(joinedText.toLowerCase().includes("unsubscribe"), false);
    }

    // Invalid recipient address is rejected cleanly and not persisted
    let spamReject = null;
    await worker.email(
      {
        from: "spammer@evil.example",
        to: "admin@mail.getreaderpod.app",
        headers: new Headers(),
        raw: "Subject: Spam\r\n\r\nBuy now",
        setReject(reason) {
          spamReject = reason;
        },
      },
      env,
      createFakeCtx()
    );
    assert.ok(spamReject, "Non-reader-* recipient must be rejected");
    assert.equal(bucket.store.size, 1);

    // Invalid/traversal token rejected with 400
    const badTokenResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/forwarding/inbox?token=../secret"),
      env,
      createFakeCtx()
    );
    assert.equal(badTokenResp.status, 400);
    assert.equal((await badTokenResp.json()).code, "INVALID_FORWARDING_TOKEN");
  });

  // --------------------------------------------------------------------------
  // 3. Notion & Readwise Sync
  // --------------------------------------------------------------------------

  it("POST /v1/integrations/sync/notion creates a structured page via Notion API emulator and handles 401/429", async () => {
    const env = buildEnv();

    const okResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/notion", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          api_key: "secret_valid_notion_key",
          database_id: "db_readerpod_articles",
          article: {
            title: "Designing Data-Intensive Reading Systems",
            author: "Martin Kleppmann",
            url: "https://example.com/reading-systems",
            summary: "A concise overview of local-first sync and durable storage.",
            tags: ["systems", "reading"],
            highlights: [
              { text: "Local-first apps make offline reading instant.", note: "Core ReaderPod principle" },
            ],
          },
        }),
      }),
      env,
      createFakeCtx()
    );

    assert.equal(okResp.status, 200);
    const okData = await okResp.json();
    assert.equal(okData.ok, true);
    assert.equal(okData.provider, "notion");
    assert.equal(okData.page_id, "notion-page-1");
    assert.ok(okData.blocks_synced >= 5);
    assert.equal(emulator.recorded.notion.length, 1);
    assert.equal(emulator.recorded.notion[0].headers["notion-version"], "2022-06-28");
    assert.equal(emulator.recorded.notion[0].body.parent.database_id, "db_readerpod_articles");
    assert.ok(
      emulator.recorded.notion[0].body.properties.Title,
      "Should dynamically discover 'Title' property from GET /v1/databases/:id"
    );

    // Non-ASCII custom title property ("标题") discovery
    const cjkDbResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/notion", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          api_key: "secret_valid_notion_key",
          database_id: "db_cjk_title",
          title: "深入理解分布式阅读系统",
        }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(cjkDbResp.status, 200);
    assert.equal(emulator.recorded.notion.length, 2);
    assert.equal(
      emulator.recorded.notion[1].body.properties["标题"].title[0].text.content,
      "深入理解分布式阅读系统"
    );

    // Top-level notes alongside highlights are appended as Notion callout blocks (P0 #10)
    const withNotesResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/notion", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          api_key: "secret_valid_notion_key",
          database_id: "db_readerpod_articles",
          title: "Local-First Notes Export",
          url: "https://example.com/local-first-notes",
          author: "Alex Reader",
          highlights: ["Highlight one from the essay."],
          notes: ["Key takeaway: never drop user notes.", "Follow up with team next week."],
        }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(withNotesResp.status, 200);
    const withNotesPayload = emulator.recorded.notion[2].body;
    const notesHeading = withNotesPayload.children.find(
      (b) => b.type === "heading_2" && b.heading_2?.rich_text?.[0]?.text?.content === "Notes"
    );
    assert.ok(notesHeading, "Expected a 'Notes' heading_2 block when top-level notes are provided");
    const calloutBlocks = withNotesPayload.children.filter((b) => b.type === "callout");
    assert.equal(calloutBlocks.length, 2, "Expected one Notion callout block per top-level note");
    assert.equal(
      calloutBlocks[0].callout.rich_text[0].text.content,
      "Key takeaway: never drop user notes."
    );
    assert.equal(
      calloutBlocks[1].callout.rich_text[0].text.content,
      "Follow up with team next week."
    );

    // P1 #10 Edge: Full Notion database URLs (including ?v=<view-id>) are normalized to UUID in sync & import
    assert.equal(
      extractNotionDatabaseId(
        "https://www.notion.so/myworkspace/Reading-List-83a1b2c3d4e54f67890123456789abcd?v=11112222333344445555666677778888&pvs=4"
      ),
      "83a1b2c3-d4e5-4f67-8901-23456789abcd"
    );
    assert.equal(
      extractNotionDatabaseId("https://workspace.notion.site/83A1B2C3-D4E5-4F67-8901-23456789ABCD#section"),
      "83a1b2c3-d4e5-4f67-8901-23456789abcd"
    );
    assert.equal(
      extractNotionDatabaseId("83a1b2c3d4e54f67890123456789abcd"),
      "83a1b2c3-d4e5-4f67-8901-23456789abcd"
    );
    assert.equal(extractNotionDatabaseId("https://www.notion.so/myworkspace/no-id-here"), "");

    const fullUrlSyncResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/notion", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          api_key: "secret_valid_notion_key",
          database_id:
            "https://www.notion.so/myworkspace/Reading-List-83a1b2c3d4e54f67890123456789abcd?v=99998888777766665555444433332222",
          title: "Pasted Full Notion URL Export",
        }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(fullUrlSyncResp.status, 200);
    const fullUrlNotionReq = emulator.recorded.notion[emulator.recorded.notion.length - 1];
    assert.equal(
      fullUrlNotionReq.body.parent.database_id,
      "83a1b2c3-d4e5-4f67-8901-23456789abcd",
      "Sync must extract database UUID and ignore ?v= view query param"
    );
    assert.ok(fullUrlNotionReq.body.properties.Title, "Normalized UUID must also be used for title property discovery");

    // 401 unauthorized
    const unauthResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/notion", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          api_key: "invalid-notion-key",
          database_id: "db_1",
          title: "Test",
        }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(unauthResp.status, 401);

    // 429 rate limited
    const rateResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/notion", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          api_key: "throttled-notion-key",
          database_id: "db_1",
          title: "Test",
        }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(rateResp.status, 429);
    assert.equal(rateResp.headers.get("Retry-After"), "15");
  });

  it("POST /v1/integrations/sync/notion/import queries Notion database and normalizes items", async () => {
    const env = buildEnv();

    const okResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/notion/import", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          api_key: "secret_valid_notion_key",
          database_id: "db_cjk_title",
          page_size: 5,
        }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(okResp.status, 200);
    const data = await okResp.json();
    assert.equal(data.ok, true);
    assert.equal(data.provider, "notion");
    assert.equal(data.imported_count, 1);
    assert.equal(data.items.length, 1);
    assert.equal(data.items[0].id, "notion-import-1");
    assert.equal(data.items[0].title, "Local-First Software Architecture");
    assert.equal(data.items[0].url, "https://www.notion.so/notion-import-1");
    assert.equal(data.items[0].source_url, "https://www.inkandswitch.com/local-first/");
    assert.deepEqual(data.items[0].tags, ["architecture", "local-first"]);
    assert.equal(data.items[0].summary, "Seven ideals for local-first software.");
    assert.equal(data.items[0].created_at, "2026-12-01T10:00:00.000Z");
    assert.equal(data.items[0].last_edited_at, "2026-12-05T12:30:00.000Z");
    assert.equal(data.items[0].source, "notion");

    // Multi-page pagination: forwards start_cursor and supports page_size up to 100
    const pagedResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/notion/import", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          api_key: "secret_valid_notion_key",
          database_id: "db_cjk_title",
          page_size: 50,
          start_cursor: "cursor_page_2",
        }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(pagedResp.status, 200);
    const lastNotionQuery = emulator.recorded.notion[emulator.recorded.notion.length - 1];
    assert.equal(lastNotionQuery.body.page_size, 50);
    assert.equal(lastNotionQuery.body.start_cursor, "cursor_page_2");

    // P1 #10 Edge: Notion import also normalizes pasted full database URLs (ignoring ?v= view param)
    const fullUrlImportResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/notion/import", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          api_key: "secret_valid_notion_key",
          database_id:
            "https://www.notion.so/alex/83a1b2c3d4e54f67890123456789abcd?v=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(fullUrlImportResp.status, 200);
    const fullUrlImportQuery = emulator.recorded.notion[emulator.recorded.notion.length - 1];
    assert.equal(fullUrlImportQuery.path, "/v1/databases/83a1b2c3-d4e5-4f67-8901-23456789abcd/query");

    // Invalid URL without a 32-hex ID fails cleanly with 400
    const invalidNotionUrlResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/notion/import", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          api_key: "secret_valid_notion_key",
          database_id: "https://www.notion.so/alex/not-a-valid-database",
        }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(invalidNotionUrlResp.status, 400);

    // 401 unauthorized
    const unauthResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/notion/import", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ api_key: "invalid-notion-key", database_id: "db_cjk_title" }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(unauthResp.status, 401);
    assert.equal((await unauthResp.json()).code, "NOTION_UNAUTHORIZED");

    // 429 rate limited
    const rateResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/notion/import", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ api_key: "throttled-notion-key", database_id: "db_cjk_title" }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(rateResp.status, 429);
    assert.equal(rateResp.headers.get("Retry-After"), "12");
  });

  it("POST /v1/integrations/sync/readwise syncs highlights with Token auth via Readwise emulator and handles 401/429", async () => {
    const env = buildEnv();

    const okResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/readwise", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          token: "valid-rw-token",
          title: "The Bitter Lesson",
          author: "Rich Sutton",
          source_url: "http://www.incompleteideas.net/IncIdeas/BitterLesson.html",
          highlights: [
            { text: "General methods that leverage computation are ultimately the most effective.", note: "Key thesis" },
            { text: "Seeking an improvement that makes a difference in the shorter term often hurts long-term progress." },
          ],
        }),
      }),
      env,
      createFakeCtx()
    );

    assert.equal(okResp.status, 200);
    const okData = await okResp.json();
    assert.equal(okData.ok, true);
    assert.equal(okData.provider, "readwise");
    assert.equal(okData.synced_count, 2);
    assert.deepEqual(okData.book_ids, [9001]);

    assert.equal(emulator.recorded.readwise.length, 1);
    assert.equal(emulator.recorded.readwise[0].headers["authorization"], "Token valid-rw-token");
    assert.equal(emulator.recorded.readwise[0].body.highlights.length, 2);
    assert.equal(emulator.recorded.readwise[0].body.highlights[0].source_type, "readerpod");

    // P1 #8: Coerce numeric string locations ("42" -> 42), zero ("0" -> 0), block locators, and numeric values
    const locResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/readwise", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          token: "valid-rw-token",
          title: "Location Coercion Essay",
          highlights: [
            { text: "String integer location", location: "42" },
            { text: "Zero string location", location: "0" },
            { text: "Numeric float location", location: 17.8 },
            { text: "Block locator ID", location: "blk_v1_0009_deadbeef" },
            { text: "Invalid non-numeric location", location: "not-a-location" },
          ],
        }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(locResp.status, 200);
    const sentHighlights = emulator.recorded.readwise[1].body.highlights;
    assert.equal(sentHighlights.length, 5);
    assert.equal(sentHighlights[0].location, 42);
    assert.equal(sentHighlights[1].location, 0);
    assert.equal(sentHighlights[2].location, 17);
    assert.equal(sentHighlights[3].location, 9);
    assert.equal(sentHighlights[4].location, undefined);

    // P1 #11 Edge: Omit non-http(s) source_url schemes so Readwise v2 never rejects with HTTP 400
    assert.equal(sanitizeReadwiseSourceUrl("https://paulgraham.com/think.html"), "https://paulgraham.com/think.html");
    assert.equal(sanitizeReadwiseSourceUrl("http://example.com/a"), "http://example.com/a");
    assert.equal(sanitizeReadwiseSourceUrl("readerpod-mail://msg_123"), null);
    assert.equal(sanitizeReadwiseSourceUrl("readerpod://article/abc"), null);
    assert.equal(sanitizeReadwiseSourceUrl("readwise://book/99"), null);
    assert.equal(sanitizeReadwiseSourceUrl("javascript:alert(1)"), null);

    const schemeResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/readwise", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          token: "valid-rw-token",
          title: "Newsletter & Deep Link Mix",
          source_url: "readerpod-mail://msg_default",
          highlights: [
            { text: "Newsletter quote with custom mail scheme", source_url: "readerpod-mail://msg_42" },
            { text: "Local app scheme quote", source_url: "readerpod://article/123" },
            { text: "Readwise scheme quote", source_url: "readwise://highlight/55" },
            { text: "Fallback inherits non-http body.source_url and must also omit" },
            { text: "Valid HTTPS quote", source_url: "https://stratechery.com/2026/edge-reading/" },
          ],
        }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(schemeResp.status, 200);
    const schemeHighlights = emulator.recorded.readwise[2].body.highlights;
    assert.equal(schemeHighlights.length, 5);
    assert.equal(schemeHighlights[0].source_url, undefined);
    assert.equal(schemeHighlights[1].source_url, undefined);
    assert.equal(schemeHighlights[2].source_url, undefined);
    assert.equal(schemeHighlights[3].source_url, undefined);
    assert.equal(schemeHighlights[4].source_url, "https://stratechery.com/2026/edge-reading/");

    // 400 empty highlights
    const emptyResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/readwise", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: "valid-rw-token", highlights: [] }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(emptyResp.status, 400);

    // 401 unauthorized
    const unauthResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/readwise", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: "invalid-rw-token", highlights: [{ text: "Quote" }] }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(unauthResp.status, 401);

    // 429 rate limited
    const rateResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/sync/readwise", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: "throttled-rw-token", highlights: [{ text: "Quote" }] }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(rateResp.status, 429);
    assert.equal(rateResp.headers.get("Retry-After"), "20");
  });

  // --------------------------------------------------------------------------
  // 4. Personal API Tokens (Fail-Closed Auth + RS256 JWKS + R2 Persistence + Django Forwarding)
  // --------------------------------------------------------------------------

  it("GET/POST/DELETE /v1/integrations/tokens ALWAYS fails closed (401) for raw X-ReaderPod-User-Id and forged unsigned JWTs, and succeeds with valid X-Worker-Secret", async () => {
    const bucket = createMemoryR2Bucket();
    // Note: EDGE_REQUIRE_AUTH is intentionally UNSET (production default) — /v1/integrations/tokens* MUST still fail closed!
    const env = buildEnv({ CONTENT_BUCKET: bucket });

    // P0 #1: Raw X-ReaderPod-User-Id without auth -> 401
    const rawHeaderPost = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/tokens", {
        method: "POST",
        headers: { "Content-Type": "application/json", "X-ReaderPod-User-Id": "victim" },
        body: JSON.stringify({ name: "pwn" }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(rawHeaderPost.status, 401);

    const rawHeaderList = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/tokens", {
        headers: { "X-ReaderPod-User-Id": "victim" },
      }),
      env,
      createFakeCtx()
    );
    assert.equal(rawHeaderList.status, 401);

    // P0 #1: Forged unsigned JWT (a.<base64>.b) -> 401
    const forgedJwt = `${toBase64Url(JSON.stringify({ alg: "RS256", typ: "JWT", kid: "kid_emu_1" }))}.${toBase64Url(
      JSON.stringify({ sub: "user_victim", iss: emulator.baseUrl, exp: Math.floor(Date.now() / 1000) + 3600 })
    )}.forged_sig_bytes`;
    const forgedResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/tokens", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: `Bearer ${forgedJwt}`,
        },
        body: JSON.stringify({ name: "forged-jwt-pwn" }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(forgedResp.status, 401);

    // Wrong X-Worker-Secret -> 401
    const wrongWorkerSecret = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/tokens", {
        headers: {
          "X-Worker-Secret": "wrong-secret",
          "X-ReaderPod-User-Id": "user_alex_42",
        },
      }),
      env,
      createFakeCtx()
    );
    assert.equal(wrongWorkerSecret.status, 401);

    // Valid X-Worker-Secret + X-ReaderPod-User-Id works cleanly for internal/test calls
    const userHeaders = {
      "Content-Type": "application/json",
      "X-Worker-Secret": env.WORKER_SHARED_SECRET,
      "X-ReaderPod-User-Id": "user_alex_42",
    };

    // Initially empty
    const list0 = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/tokens", { headers: userHeaders }),
      env,
      createFakeCtx()
    );
    assert.equal(list0.status, 200);
    assert.deepEqual((await list0.json()).tokens, []);

    // Create token
    const createResp = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/tokens", {
        method: "POST",
        headers: userHeaders,
        body: JSON.stringify({ name: "Obsidian Sync CLI", scopes: ["read", "sync"] }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(createResp.status, 201);
    const created = await createResp.json();
    assert.equal(created.ok, true);
    assert.ok(created.secret.startsWith("rp_live_"), "Secret must start with rp_live_");
    assert.equal(created.token.name, "Obsidian Sync CLI");
    assert.equal(created.token.prefix, created.secret.slice(0, 16));
    assert.deepEqual(created.token.scopes, ["read", "sync"]);

    // Verify R2 stored SHA-256 hash and NEVER plaintext secret
    const r2Key = "integrations/tokens/user_alex_42.json";
    assert.ok(bucket.store.has(r2Key), "Token metadata must be persisted in R2");
    const rawR2 = bucket.store.get(r2Key);
    assert.equal(rawR2.includes(created.secret), false, "Plaintext secret MUST NEVER be stored in R2");
    const expectedHash = await sha256Hex(created.secret);
    assert.ok(rawR2.includes(expectedHash), "SHA-256 hash must be stored in R2");

    // List tokens returns metadata without secret or hash
    const list1 = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/tokens", { headers: userHeaders }),
      env,
      createFakeCtx()
    );
    const list1Data = await list1.json();
    assert.equal(list1Data.tokens.length, 1);
    assert.equal(list1Data.tokens[0].id, created.token.id);
    assert.equal(list1Data.tokens[0].secret, undefined);
    assert.equal(list1Data.tokens[0].token_hash, undefined);

    // Other user cannot see alex's tokens
    const otherUserList = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/tokens", {
        headers: {
          "X-Worker-Secret": env.WORKER_SHARED_SECRET,
          "X-ReaderPod-User-Id": "user_other_99",
        },
      }),
      env,
      createFakeCtx()
    );
    assert.deepEqual((await otherUserList.json()).tokens, []);

    // Revoke token
    const delResp = await worker.fetch(
      new Request(`https://edge.getreaderpod.app/v1/integrations/tokens/${created.token.id}`, {
        method: "DELETE",
        headers: userHeaders,
      }),
      env,
      createFakeCtx()
    );
    assert.equal(delResp.status, 200);
    const delData = await delResp.json();
    assert.equal(delData.ok, true);
    assert.equal(delData.revoked, true);

    // List is empty again, and revoking twice returns 404
    const list2 = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/tokens", { headers: userHeaders }),
      env,
      createFakeCtx()
    );
    assert.deepEqual((await list2.json()).tokens, []);

    const delAgain = await worker.fetch(
      new Request(`https://edge.getreaderpod.app/v1/integrations/tokens/${created.token.id}`, {
        method: "DELETE",
        headers: userHeaders,
      }),
      env,
      createFakeCtx()
    );
    assert.equal(delAgain.status, 404);
  });

  it("verifies Clerk RS256 JWKS signatures (with 5-min cache, exp/nbf/iss checks), R2 token-index lifecycle, and forwards rp_live_* to Django with X-Worker-Secret without swallowing 401", async () => {
    const bucket = createMemoryR2Bucket();
    const env = buildEnv({ CONTENT_BUCKET: bucket, EDGE_REQUIRE_AUTH: "true" });

    const aliceJwt = await signValidClerkJwt("user_alice_jwt");
    const bobJwt = await signValidClerkJwt("user_bob_jwt");

    // 0. Direct verifyClerkJWT negative checks: expired, future nbf, alg:none, untrusted iss
    const nowSec = Math.floor(Date.now() / 1000);
    const expiredJwt = await signValidClerkJwt("user_alice_jwt", { exp: nowSec - 30 });
    assert.equal((await verifyClerkJWT(expiredJwt, env)).ok, false);
    assert.equal((await verifyClerkJWT(expiredJwt, env)).reason, "token_expired");

    const futureNbfJwt = await signValidClerkJwt("user_alice_jwt", { nbf: nowSec + 300 });
    assert.equal((await verifyClerkJWT(futureNbfJwt, env)).ok, false);
    assert.equal((await verifyClerkJWT(futureNbfJwt, env)).reason, "token_not_yet_valid");

    const algNoneJwt = `${toBase64Url(JSON.stringify({ alg: "none", typ: "JWT" }))}.${toBase64Url(
      JSON.stringify({ sub: "user_alice_jwt", iss: emulator.baseUrl, exp: nowSec + 3600 })
    )}.sig`;
    assert.equal((await verifyClerkJWT(algNoneJwt, env)).ok, false);

    // Untrusted issuer with CLERK_JWKS_URL unset MUST fail closed without SSRF fetch
    const evilIssJwt = await signValidClerkJwt("user_evil", { iss: "https://evil.attacker.com" });
    const evilRes = await verifyClerkJWT(evilIssJwt, {});
    assert.equal(evilRes.ok, false);
    assert.equal(evilRes.reason, "untrusted_issuer");

    // 1. Fail-closed (401) when no Authorization header is sent (even with spoofed X-ReaderPod-User-Id)
    const noAuthOwner = await resolveAuthenticatedTokenOwner(
      new Request("https://getreaderpod.app/v1/integrations/tokens", {
        headers: { "X-ReaderPod-User-Id": "user_bob_jwt" },
      }),
      env
    );
    assert.equal(noAuthOwner.ok, false);
    if (!noAuthOwner.ok) assert.equal(noAuthOwner.response.status, 401);

    // 2. Spoofed X-ReaderPod-User-Id NEVER overrides cryptographically verified JWT sub claim
    const createResp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/integrations/tokens", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: `Bearer ${aliceJwt}`,
          "X-ReaderPod-User-Id": "user_bob_jwt",
        },
        body: JSON.stringify({ name: "CLI Agent", scopes: ["read", "sync"] }),
      }),
      env,
      createFakeCtx()
    );
    assert.equal(createResp.status, 201);
    const created = await createResp.json();
    assert.equal(created.ok, true);
    assert.equal(created.id, created.token.id);
    assert.equal(created.name, "CLI Agent");
    assert.ok(created.secret.startsWith("rp_live_"));

    // Stored under Alice (verified JWT sub), NOT spoofed Bob
    assert.ok(bucket.store.has("integrations/tokens/user_alice_jwt.json"));
    assert.equal(bucket.store.has("integrations/tokens/user_bob_jwt.json"), false);

    // Reverse-lookup hash index stored in R2 without plaintext secret
    const tokenHash = await sha256Hex(created.secret);
    const indexKey = `integrations/token-index/${tokenHash}.json`;
    assert.ok(bucket.store.has(indexKey), "Reverse-lookup hash index must be written on token creation");
    const indexRecord = JSON.parse(bucket.store.get(indexKey));
    assert.equal(indexRecord.user_id, "user_alice_jwt");
    assert.equal(indexRecord.token_id, created.token.id);
    assert.equal(indexRecord.prefix, created.secret.slice(0, 16));
    assert.equal(bucket.store.get(indexKey).includes(created.secret), false);

    // Bob cannot see Alice's tokens — and 2nd JWT verification MUST hit 5-minute in-memory JWKS cache!
    const bobList = await worker.fetch(
      new Request("https://getreaderpod.app/v1/integrations/tokens", {
        headers: { Authorization: `Bearer ${bobJwt}` },
      }),
      env,
      createFakeCtx()
    );
    assert.equal(bobList.status, 200);
    assert.deepEqual((await bobList.json()).tokens, []);
    assert.equal(emulator.recorded.jwks.length, 1, "JWKS response must be cached in memory for 5 minutes");

    // 3. verifyPersonalApiToken validates Bearer rp_live_* against R2 hash index
    const verified = await verifyPersonalApiToken(
      new Request("https://getreaderpod.app/v1/library", {
        headers: { Authorization: `Bearer ${created.secret}` },
      }),
      env
    );
    assert.equal(verified.ok, true);
    assert.equal(verified.userId, "user_alice_jwt");

    // 4a. P1 #8: buildContainerForwardRequest strips spoofed client headers and injects verified headers
    const rawForwarded = buildContainerForwardRequest(
      new Request("https://getreaderpod.app/v1/library", {
        headers: {
          "X-Worker-Secret": "attacker-secret",
          "X-ReaderPod-Api-User-Id": "attacker-victim",
        },
      }),
      { pathname: "/v1/library/items" }
    );
    assert.equal(rawForwarded.headers.get("X-Worker-Secret"), null);
    assert.equal(rawForwarded.headers.get("X-ReaderPod-Api-User-Id"), null);

    // 4b. Without DJANGO_BACKEND binding, GET /v1/library returns clean 503 (NEVER fake 200 { items: [] })
    const noBackendResp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/library", {
        headers: { Authorization: `Bearer ${created.secret}` },
      }),
      env,
      createFakeCtx()
    );
    assert.equal(noBackendResp.status, 503);

    // 4c. With Django container mock: GET /v1/library forwards to /v1/library/items with X-Worker-Secret + verified X-ReaderPod-Api-User-Id
    const capturedForwardRequests = [];
    setContainerFetchForTests(async (forwardedReq) => {
      capturedForwardRequests.push(forwardedReq);
      return Response.json(
        {
          items: [{ id: "item-real-1", title: "Real Django Library Article" }],
          next_cursor: null,
        },
        { status: 200 }
      );
    });

    const libResp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/library", {
        headers: {
          Authorization: `Bearer ${created.secret}`,
          "X-ReaderPod-Api-User-Id": "spoofed_attacker",
          "X-Worker-Secret": "spoofed_secret",
        },
      }),
      env,
      createFakeCtx()
    );
    assert.equal(libResp.status, 200);
    const libData = await libResp.json();
    assert.equal(libData.items.length, 1);
    assert.equal(libData.items[0].id, "item-real-1");
    assert.equal(capturedForwardRequests.length, 1);
    assert.equal(new URL(capturedForwardRequests[0].url).pathname, "/v1/library/items");
    assert.equal(capturedForwardRequests[0].headers.get("X-ReaderPod-Api-User-Id"), "user_alice_jwt");
    assert.equal(capturedForwardRequests[0].headers.get("X-Worker-Secret"), env.WORKER_SHARED_SECRET);

    // 4d. P1 #8: NEVER swallow Django 401 into fake HTTP 200 { items: [] }!
    setContainerFetchForTests(async () => Response.json({ detail: "Unauthorized" }, { status: 401 }));
    const upstream401Resp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/library", {
        headers: { Authorization: `Bearer ${created.secret}` },
      }),
      env,
      createFakeCtx()
    );
    assert.equal(upstream401Resp.status, 401);
    setContainerFetchForTests(null);

    // Unauthenticated GET /v1/library fails closed with 401
    const unauthLib = await worker.fetch(
      new Request("https://getreaderpod.app/v1/library"),
      env,
      createFakeCtx()
    );
    assert.equal(unauthLib.status, 401);

    // Invalid rp_live_* fails closed with 401 on /v1/library and /v1/integrations/tokens
    const badLib = await worker.fetch(
      new Request("https://getreaderpod.app/v1/library", {
        headers: { Authorization: "Bearer rp_live_000000000000000000000000" },
      }),
      env,
      createFakeCtx()
    );
    assert.equal(badLib.status, 401);

    // Valid rp_live_* also authenticates /v1/integrations/tokens isolated to Alice (ignoring spoofed X-ReaderPod-User-Id)
    const tokenListWithApiKey = await worker.fetch(
      new Request("https://getreaderpod.app/v1/integrations/tokens", {
        headers: {
          Authorization: `Bearer ${created.secret}`,
          "X-ReaderPod-User-Id": "user_bob_jwt",
        },
      }),
      env,
      createFakeCtx()
    );
    assert.equal(tokenListWithApiKey.status, 200);
    const tokenListBody = await tokenListWithApiKey.json();
    assert.equal(tokenListBody.tokens.length, 1);
    assert.equal(tokenListBody.tokens[0].id, created.token.id);

    // 5. Revoking deletes the R2 reverse-lookup index and immediately rejects further requests with 401
    const revokeResp = await worker.fetch(
      new Request(`https://getreaderpod.app/v1/integrations/tokens/${created.token.id}`, {
        method: "DELETE",
        headers: { Authorization: `Bearer ${aliceJwt}` },
      }),
      env,
      createFakeCtx()
    );
    assert.equal(revokeResp.status, 200);
    assert.equal(bucket.store.has(indexKey), false, "R2 reverse-lookup index MUST be deleted on revoke");

    const revokedVerify = await verifyPersonalApiToken(
      new Request("https://getreaderpod.app/v1/library", {
        headers: { Authorization: `Bearer ${created.secret}` },
      }),
      env
    );
    assert.equal(revokedVerify.ok, false);

    const revokedLibResp = await worker.fetch(
      new Request("https://getreaderpod.app/v1/library", {
        headers: { Authorization: `Bearer ${created.secret}` },
      }),
      env,
      createFakeCtx()
    );
    assert.equal(revokedLibResp.status, 401);
  });

  // --------------------------------------------------------------------------
  // 5. Edge Auth & Rate Limiting Enforcement
  // --------------------------------------------------------------------------

  it("enforces EDGE_REQUIRE_AUTH (real RS256 JWT) and EDGE_RATE_LIMIT_MAX_PER_MIN on /v1/integrations/*", async () => {
    const env = buildEnv({ EDGE_REQUIRE_AUTH: "true", EDGE_RATE_LIMIT_MAX_PER_MIN: "2" });

    // Unauthenticated request rejected with 401
    const unauth = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/tokens"),
      env,
      createFakeCtx()
    );
    assert.equal(unauth.status, 401);

    // Arbitrary non-JWT opaque Bearer token rejected with 401
    const fakeBearer = await worker.fetch(
      new Request("https://edge.getreaderpod.app/v1/integrations/tokens", {
        headers: { Authorization: "Bearer valid_test_token_12345678" },
      }),
      env,
      createFakeCtx()
    );
    assert.equal(fakeBearer.status, 401);

    // Real RS256-signed Clerk JWT succeeds up to rate limit, then 429
    const validJwt = await signValidClerkJwt("user_rate_limit_1");
    const authedReq = () =>
      new Request("https://edge.getreaderpod.app/v1/integrations/tokens", {
        headers: {
          Authorization: `Bearer ${validJwt}`,
          "CF-Connecting-IP": "203.0.113.10",
        },
      });

    assert.equal((await worker.fetch(authedReq(), env, createFakeCtx())).status, 200);
    assert.equal((await worker.fetch(authedReq(), env, createFakeCtx())).status, 200);
    const limited = await worker.fetch(authedReq(), env, createFakeCtx());
    assert.equal(limited.status, 429);
    assert.ok(Number(limited.headers.get("Retry-After")) >= 1);
  });
});
