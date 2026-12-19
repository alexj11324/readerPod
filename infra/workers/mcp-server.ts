import { readBoundedBytes } from "./bounded-body";
import {
  appendSectionEntryToMemory,
  FOLIO_MEMORY_MAX_BYTES,
  readUserFolioMemory,
  validateFolioMemoryUserId,
  writeUserFolioMemory,
  type FolioMemoryEnv,
} from "./folio-memory";
import {
  extractBearerToken,
  isPersonalApiTokenValue,
  sha256Hex,
  verifyClerkJWT,
  verifyPersonalApiToken,
} from "./integrations";
import { validateSafePublicHttpUrl } from "./url-safety";
import { utf8ByteLength } from "./user-quota-do";

export const MCP_SUPPORTED_PROTOCOL_VERSIONS = ["2025-03-26", "2024-11-05"] as const;
export const MCP_DEFAULT_PROTOCOL_VERSION = "2025-03-26";
export const MCP_SERVER_NAME = "readerpod";
export const MCP_SERVER_VERSION = "1.0.0";
export const MCP_MAX_REQUEST_BODY_BYTES = 256 * 1024;
export const MCP_MAX_ARTICLE_CHARS = 32_000;

const PRIVATE_MCP_HEADERS: Record<string, string> = {
  "Cache-Control": "private, no-store",
  Vary: "Authorization",
};

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const VALID_LIBRARY_STATES = new Set(["inbox", "queue", "archive"]);

export type McpBackendFetcher = (request: Request) => Promise<Response>;

export interface McpRouteOptions {
  authenticatedUserId?: string;
  authType?: "personal_api_token" | "bearer";
  tokenScopes?: string[];
  fetchBackend?: McpBackendFetcher;
  importUrl?: (request: Request) => Promise<Response>;
}

interface JsonRpcRequest {
  jsonrpc: "2.0";
  id?: string | number | null;
  method: string;
  params?: Record<string, unknown>;
}

interface McpToolAnnotations {
  readOnlyHint: boolean;
  destructiveHint: boolean;
  idempotentHint: boolean;
  openWorldHint: boolean;
}

interface McpToolDefinition {
  name: string;
  description: string;
  inputSchema: Record<string, unknown>;
  annotations: McpToolAnnotations;
}

interface McpResourceDefinition {
  uri: string;
  name: string;
  description: string;
  mimeType: string;
}

interface McpToolExecutionResult {
  content: Array<{ type: "text"; text: string }>;
  structuredContent?: Record<string, unknown>;
  isError?: boolean;
}

interface VerifiedMcpAuth {
  userId: string;
  authType: "personal_api_token" | "bearer";
  tokenScopes?: string[];
}

export const MCP_TOOL_DEFINITIONS: readonly McpToolDefinition[] = [
  {
    name: "search_library",
    description:
      "Search or browse the authenticated user's ReaderPod personal library (Queue, Feeds/Inbox, Archive). Returns titles, URLs, item IDs, tags, and reading progress.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        query: {
          type: "string",
          description: "Optional search query matching title, domain, author, tags, or note.",
        },
        state: {
          type: "string",
          enum: ["inbox", "queue", "archive"],
          description: "Optional library shelf filter: inbox (Feeds), queue, or archive.",
        },
        limit: {
          type: "integer",
          minimum: 1,
          maximum: 50,
          default: 20,
          description: "Maximum number of items to return (1-50, default 20).",
        },
      },
    },
    annotations: {
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  {
    name: "get_article",
    description:
      "Fetch clean article metadata and canonical markdown_v1 body for one library item owned by the authenticated user. Large articles are bounded cleanly with a truncation indicator.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      required: ["item_id"],
      properties: {
        item_id: {
          type: "string",
          description: "UUID of the user's LibraryItem (from search_library).",
        },
      },
    },
    annotations: {
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  {
    name: "list_highlights",
    description:
      "List the authenticated user's highlights and notes from ReaderPod Notebook, optionally filtered by query or item_id.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        query: {
          type: "string",
          description: "Optional keyword filter across highlighted passages and notes.",
        },
        item_id: {
          type: "string",
          description: "Optional LibraryItem UUID to list highlights from a single article.",
        },
        limit: {
          type: "integer",
          minimum: 1,
          maximum: 50,
          default: 20,
          description: "Maximum number of highlights to return (1-50, default 20).",
        },
      },
    },
    annotations: {
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  {
    name: "save_url",
    description:
      "Save a public http(s) URL to the authenticated user's ReaderPod reading Queue with optional tags.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      required: ["url"],
      properties: {
        url: {
          type: "string",
          description: "Public http:// or https:// URL to import into the user's Queue.",
        },
        tags: {
          type: "array",
          items: { type: "string" },
          maxItems: 10,
          description: "Optional list of tags to attach to the saved item.",
        },
      },
    },
    annotations: {
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: true,
    },
  },
  {
    name: "get_reading_memory",
    description:
      "Read the authenticated user's private Folio Reading Memory (MEMORY.md) containing their background, interests, current focus, and reading style.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {},
    },
    annotations: {
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  {
    name: "update_reading_memory",
    description:
      "Update the authenticated user's private Folio Reading Memory (MEMORY.md), either by appending a bullet to a section ({ section, entry }) or replacing the full markdown ({ content_markdown }). Enforces the 16 KB UTF-8 limit.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        section: {
          type: "string",
          description: "Section heading to append to (e.g. Background, Interests, Current Focus, Reading Style).",
        },
        entry: {
          type: "string",
          description: "Concise bullet entry to append under `section`.",
        },
        content_markdown: {
          type: "string",
          description: "Complete replacement MEMORY.md markdown (max 16 KB UTF-8).",
        },
        auto_inject_enabled: {
          type: "boolean",
          description: "Optional toggle controlling whether Folio automatically includes MEMORY.md in Q&A.",
        },
      },
    },
    annotations: {
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
];

export const MCP_RESOURCE_DEFINITIONS: readonly McpResourceDefinition[] = [
  {
    uri: "readerpod://memory",
    name: "Reading Memory (MEMORY.md)",
    description: "The authenticated user's private Folio reading preferences and background profile.",
    mimeType: "text/markdown",
  },
  {
    uri: "readerpod://library/recent",
    name: "Recent Library Items",
    description: "The authenticated user's 20 most recently saved ReaderPod articles.",
    mimeType: "application/json",
  },
  {
    uri: "readerpod://highlights/recent",
    name: "Recent Highlights & Notes",
    description: "The authenticated user's 20 most recent Notebook highlights and notes.",
    mimeType: "application/json",
  },
];

function mcpJsonResponse(
  payload: unknown,
  status: number = 200,
  extraHeaders?: Record<string, string>
): Response {
  return Response.json(payload, {
    status,
    headers: {
      ...PRIVATE_MCP_HEADERS,
      ...(extraHeaders || {}),
    },
  });
}

function jsonRpcSuccess(id: string | number | null, result: unknown): Response {
  return mcpJsonResponse({
    jsonrpc: "2.0",
    id,
    result,
  });
}

function jsonRpcError(
  id: string | number | null,
  code: number,
  message: string,
  httpStatus: number = 200,
  data?: unknown
): Response {
  return mcpJsonResponse(
    {
      jsonrpc: "2.0",
      id,
      error: {
        code,
        message,
        ...(data !== undefined ? { data } : {}),
      },
    },
    httpStatus
  );
}

function toolOk(payload: Record<string, unknown>): McpToolExecutionResult {
  return {
    content: [{ type: "text", text: JSON.stringify(payload, null, 2) }],
    structuredContent: payload,
  };
}

function toolErr(code: string, message: string): McpToolExecutionResult {
  return {
    content: [{ type: "text", text: JSON.stringify({ error: { code, message } }) }],
    isError: true,
  };
}

function hasScope(auth: VerifiedMcpAuth, required: "read" | "write"): boolean {
  if (auth.authType !== "personal_api_token") return true;
  if (!auth.tokenScopes) return true;
  return auth.tokenScopes.includes(required);
}

async function resolveStrictMcpAuth(
  request: Request,
  env: FolioMemoryEnv,
  options: McpRouteOptions
): Promise<{ ok: true; auth: VerifiedMcpAuth } | { ok: false; response: Response }> {
  if (options.authenticatedUserId) {
    const validUserId = validateFolioMemoryUserId(options.authenticatedUserId);
    if (!validUserId) {
      return {
        ok: false,
        response: mcpJsonResponse(
          { code: "UNAUTHORIZED", message: "Invalid authenticated user identifier." },
          401,
          { "WWW-Authenticate": "Bearer" }
        ),
      };
    }
    return {
      ok: true,
      auth: {
        userId: validUserId,
        authType: options.authType ?? "bearer",
        tokenScopes: options.tokenScopes,
      },
    };
  }

  const token = extractBearerToken(request);
  if (!token) {
    return {
      ok: false,
      response: mcpJsonResponse(
        { code: "UNAUTHORIZED", message: "Authorization Bearer token is required for MCP access." },
        401,
        { "WWW-Authenticate": "Bearer" }
      ),
    };
  }

  if (isPersonalApiTokenValue(token)) {
    const verified = await verifyPersonalApiToken(request, env);
    const validUserId = verified.ok ? validateFolioMemoryUserId(verified.userId) : null;
    if (!validUserId) {
      return {
        ok: false,
        response: mcpJsonResponse(
          { code: "UNAUTHORIZED", message: "Invalid or revoked personal API token." },
          401,
          { "WWW-Authenticate": 'Bearer error="invalid_token"' }
        ),
      };
    }
    return {
      ok: true,
      auth: {
        userId: validUserId,
        authType: "personal_api_token",
        tokenScopes: verified.scopes,
      },
    };
  }

  const verifiedJwt = await verifyClerkJWT(token, env);
  const validUserId = verifiedJwt.ok ? validateFolioMemoryUserId(verifiedJwt.sub) : null;
  if (!validUserId) {
    const code = verifiedJwt.reason === "token_expired" ? "TOKEN_EXPIRED" : "UNAUTHORIZED";
    const message =
      verifiedJwt.reason === "token_expired"
        ? "Authorization token has expired."
        : "Invalid or unverified Clerk JWT.";
    return {
      ok: false,
      response: mcpJsonResponse({ code, message }, 401, {
        "WWW-Authenticate": 'Bearer error="invalid_token"',
      }),
    };
  }

  return {
    ok: true,
    auth: {
      userId: validUserId,
      authType: "bearer",
    },
  };
}

function clampLimit(raw: unknown, fallback: number = 20, max: number = 50): number {
  if (typeof raw !== "number" || !Number.isFinite(raw)) return fallback;
  return Math.max(1, Math.min(max, Math.floor(raw)));
}

function stringOrEmpty(value: unknown): string {
  return typeof value === "string" ? value : "";
}

function stringArray(value: unknown): string[] {
  if (!Array.isArray(value)) return [];
  return value.filter((item): item is string => typeof item === "string" && item.trim().length > 0);
}

function formatLibraryItemSummary(raw: unknown): Record<string, unknown> | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const item = raw as Record<string, unknown>;
  const article =
    item.article && typeof item.article === "object" && !Array.isArray(item.article)
      ? (item.article as Record<string, unknown>)
      : {};
  const itemId = stringOrEmpty(item.id);
  if (!itemId) return null;

  return {
    item_id: itemId,
    article_id: stringOrEmpty(item.article_id) || stringOrEmpty(article.id),
    title: stringOrEmpty(article.title) || "(Untitled)",
    url: stringOrEmpty(article.canonical_url),
    source_domain: stringOrEmpty(article.source_domain),
    source_type: stringOrEmpty(article.source_type),
    authors: stringArray(article.authors),
    state: stringOrEmpty(item.state),
    tags: stringArray(item.tags),
    progress_ratio: typeof item.progress_ratio === "number" ? item.progress_ratio : 0,
    is_completed: Boolean(item.is_completed),
    is_favorite: Boolean(item.is_favorite),
    word_count: typeof article.word_count === "number" ? article.word_count : 0,
    saved_at: stringOrEmpty(item.saved_at) || null,
  };
}

function blocksToMarkdownFallback(blocks: unknown): string {
  if (!Array.isArray(blocks)) return "";
  const parts: string[] = [];
  for (const rawBlock of blocks) {
    if (!rawBlock || typeof rawBlock !== "object" || Array.isArray(rawBlock)) continue;
    const block = rawBlock as Record<string, unknown>;
    const text = stringOrEmpty(block.plain_text).trim();
    if (!text) continue;
    const blockType = stringOrEmpty(block.block_type);
    if (blockType === "heading") {
      const level = typeof block.level === "number" ? Math.max(1, Math.min(6, Math.floor(block.level))) : 2;
      parts.push(`${"#".repeat(level)} ${text}`);
    } else if (blockType === "blockquote") {
      parts.push(`> ${text}`);
    } else if (blockType === "list_item") {
      parts.push(`- ${text}`);
    } else if (blockType === "code") {
      parts.push(`\`\`\`\n${text}\n\`\`\``);
    } else {
      parts.push(text);
    }
  }
  return parts.join("\n\n");
}

function truncateArticleMarkdown(markdown: string): {
  markdown: string;
  truncated: boolean;
  totalChars: number;
} {
  const totalChars = markdown.length;
  if (totalChars <= MCP_MAX_ARTICLE_CHARS) {
    return { markdown, truncated: false, totalChars };
  }
  let cut = MCP_MAX_ARTICLE_CHARS;
  const code = markdown.charCodeAt(cut - 1);
  if (code >= 0xd800 && code <= 0xdbff) {
    cut -= 1;
  }
  const body = markdown.slice(0, cut).trimEnd();
  return {
    markdown: `${body}\n\n[... Article truncated at ${MCP_MAX_ARTICLE_CHARS.toLocaleString("en-US")} characters of ${totalChars.toLocaleString("en-US")} total ...]`,
    truncated: true,
    totalChars,
  };
}

async function fetchLibraryItemsData(
  request: Request,
  fetchBackend: McpBackendFetcher | undefined,
  params: { query?: string; state?: string; limit: number }
): Promise<{ ok: true; items: Record<string, unknown>[]; nextCursor: string | null } | { ok: false; code: string; message: string }> {
  if (!fetchBackend) {
    return { ok: false, code: "BACKEND_UNAVAILABLE", message: "Library backend is not configured." };
  }
  const target = new URL("/v1/library/items", request.url);
  target.searchParams.set("sort", "date_added");
  target.searchParams.set("limit", String(params.limit));
  if (params.query) target.searchParams.set("q", params.query);
  if (params.state) target.searchParams.set("state", params.state);

  const resp = await fetchBackend(new Request(target.toString(), { method: "GET" }));
  if (resp.status === 401 || resp.status === 403) {
    return { ok: false, code: "UNAUTHORIZED", message: "Backend rejected credentials for library access." };
  }
  if (!resp.ok) {
    return { ok: false, code: "UPSTREAM_ERROR", message: `Library query failed with HTTP ${resp.status}.` };
  }
  const data = (await resp.json()) as { items?: unknown[]; next_cursor?: unknown };
  const items = Array.isArray(data?.items)
    ? data.items.map(formatLibraryItemSummary).filter((x): x is Record<string, unknown> => x !== null)
    : [];
  const nextCursor = typeof data?.next_cursor === "string" ? data.next_cursor : null;
  return { ok: true, items, nextCursor };
}

async function fetchHighlightsData(
  request: Request,
  fetchBackend: McpBackendFetcher | undefined,
  params: { query?: string; itemId?: string; limit: number }
): Promise<{ ok: true; highlights: Record<string, unknown>[] } | { ok: false; code: string; message: string }> {
  if (!fetchBackend) {
    return { ok: false, code: "BACKEND_UNAVAILABLE", message: "Notebook backend is not configured." };
  }

  if (params.itemId) {
    if (!UUID_RE.test(params.itemId)) {
      return { ok: false, code: "INVALID_ITEM_ID", message: "item_id must be a valid UUID." };
    }
    const target = new URL(`/v1/reader-audio/library/items/${params.itemId}/annotations`, request.url);
    const resp = await fetchBackend(new Request(target.toString(), { method: "GET" }));
    if (resp.status === 404) {
      return { ok: false, code: "NOT_FOUND", message: "Library item not found." };
    }
    if (!resp.ok) {
      return { ok: false, code: "UPSTREAM_ERROR", message: `Highlights query failed with HTTP ${resp.status}.` };
    }
    const data = (await resp.json()) as { items?: unknown[] };
    const queryLower = (params.query || "").trim().toLowerCase();
    const highlights: Record<string, unknown>[] = [];
    for (const raw of Array.isArray(data?.items) ? data.items : []) {
      if (!raw || typeof raw !== "object" || Array.isArray(raw)) continue;
      const ann = raw as Record<string, unknown>;
      const quote = stringOrEmpty(ann.quoted_text);
      const note = stringOrEmpty(ann.note_body);
      if (queryLower && !quote.toLowerCase().includes(queryLower) && !note.toLowerCase().includes(queryLower)) {
        continue;
      }
      highlights.push({
        id: stringOrEmpty(ann.id),
        item_id: stringOrEmpty(ann.library_item_id) || params.itemId,
        kind: stringOrEmpty(ann.kind) || "highlight",
        quoted_text: quote,
        note_body: note,
        color: stringOrEmpty(ann.color) || "yellow",
        locator_id: stringOrEmpty(ann.start_locator_id),
        created_at: stringOrEmpty(ann.created_at) || null,
      });
      if (highlights.length >= params.limit) break;
    }
    return { ok: true, highlights };
  }

  const target = new URL("/v1/reader-audio/notebook/annotations", request.url);
  if (params.query) target.searchParams.set("q", params.query);
  const resp = await fetchBackend(new Request(target.toString(), { method: "GET" }));
  if (resp.status === 401 || resp.status === 403) {
    return { ok: false, code: "UNAUTHORIZED", message: "Backend rejected credentials for highlights access." };
  }
  if (!resp.ok) {
    return { ok: false, code: "UPSTREAM_ERROR", message: `Highlights query failed with HTTP ${resp.status}.` };
  }

  const data = (await resp.json()) as { items?: unknown[] };
  const highlights: Record<string, unknown>[] = [];
  for (const raw of Array.isArray(data?.items) ? data.items : []) {
    if (!raw || typeof raw !== "object" || Array.isArray(raw)) continue;
    const entry = raw as Record<string, unknown>;
    const ann =
      entry.annotation && typeof entry.annotation === "object" && !Array.isArray(entry.annotation)
        ? (entry.annotation as Record<string, unknown>)
        : entry;
    highlights.push({
      id: stringOrEmpty(ann.id),
      item_id: stringOrEmpty(ann.library_item_id),
      article_title: stringOrEmpty(entry.article_title),
      source_domain: stringOrEmpty(entry.source_domain),
      tags: stringArray(entry.tags),
      kind: stringOrEmpty(ann.kind) || "highlight",
      quoted_text: stringOrEmpty(ann.quoted_text),
      note_body: stringOrEmpty(ann.note_body),
      color: stringOrEmpty(ann.color) || "yellow",
      locator_id: stringOrEmpty(ann.start_locator_id),
      created_at: stringOrEmpty(ann.created_at) || null,
    });
    if (highlights.length >= params.limit) break;
  }
  return { ok: true, highlights };
}

async function executeMcpTool(
  toolName: string,
  args: Record<string, unknown>,
  request: Request,
  env: FolioMemoryEnv,
  auth: VerifiedMcpAuth,
  options: McpRouteOptions
): Promise<McpToolExecutionResult> {
  switch (toolName) {
    case "search_library": {
      if (!hasScope(auth, "read")) {
        return toolErr("FORBIDDEN", "Personal API token requires 'read' scope.");
      }
      const query = typeof args.query === "string" ? args.query.trim().slice(0, 256) : undefined;
      const rawState = typeof args.state === "string" ? args.state.trim().toLowerCase() : undefined;
      if (rawState && !VALID_LIBRARY_STATES.has(rawState)) {
        return toolErr("INVALID_STATE", "state must be one of: inbox, queue, archive.");
      }
      const limit = clampLimit(args.limit, 20, 50);
      const result = await fetchLibraryItemsData(request, options.fetchBackend, {
        query: query || undefined,
        state: rawState,
        limit,
      });
      if (!result.ok) return toolErr(result.code, result.message);
      return toolOk({
        count: result.items.length,
        next_cursor: result.nextCursor,
        items: result.items,
      });
    }

    case "get_article": {
      if (!hasScope(auth, "read")) {
        return toolErr("FORBIDDEN", "Personal API token requires 'read' scope.");
      }
      const itemId = typeof args.item_id === "string" ? args.item_id.trim() : "";
      if (!UUID_RE.test(itemId)) {
        return toolErr("INVALID_ITEM_ID", "item_id must be a valid LibraryItem UUID.");
      }
      if (!options.fetchBackend) {
        return toolErr("BACKEND_UNAVAILABLE", "Library backend is not configured.");
      }
      const itemUrl = new URL(`/v1/library/items/${itemId}`, request.url);
      const contentUrl = new URL(`/v1/library/items/${itemId}/content?format=markdown_v1`, request.url);
      const [itemResp, contentResp] = await Promise.all([
        options.fetchBackend(new Request(itemUrl.toString(), { method: "GET" })),
        options.fetchBackend(
          new Request(contentUrl.toString(), {
            method: "GET",
            headers: { "X-ReaderPod-Content-Format": "markdown_v1" },
          })
        ),
      ]);
      if (itemResp.status === 404) {
        return toolErr("NOT_FOUND", "Library item not found.");
      }
      if (!itemResp.ok) {
        return toolErr("UPSTREAM_ERROR", `Failed to load library item (HTTP ${itemResp.status}).`);
      }

      const itemSummary = formatLibraryItemSummary(await itemResp.json());
      if (!itemSummary) {
        return toolErr("UPSTREAM_ERROR", "Backend returned malformed library item payload.");
      }

      let rawMarkdown = "";
      let contentFormat = "markdown_v1";
      let contentReady = false;
      if (contentResp.ok) {
        const contentData = (await contentResp.json()) as {
          content_format?: unknown;
          markdown_body?: unknown;
          blocks?: unknown;
        };
        if (typeof contentData?.markdown_body === "string" && contentData.markdown_body.trim().length > 0) {
          rawMarkdown = contentData.markdown_body;
          contentFormat = stringOrEmpty(contentData.content_format) || "markdown_v1";
          contentReady = true;
        } else if (Array.isArray(contentData?.blocks)) {
          rawMarkdown = blocksToMarkdownFallback(contentData.blocks);
          contentFormat = stringOrEmpty(contentData.content_format) || "blocks_v1";
          contentReady = rawMarkdown.length > 0;
        }
      }

      const bounded = truncateArticleMarkdown(rawMarkdown);
      return toolOk({
        ...itemSummary,
        content_ready: contentReady,
        content_format: contentFormat,
        content_markdown: bounded.markdown,
        truncated: bounded.truncated,
        total_characters: bounded.totalChars,
      });
    }

    case "list_highlights": {
      if (!hasScope(auth, "read")) {
        return toolErr("FORBIDDEN", "Personal API token requires 'read' scope.");
      }
      const query = typeof args.query === "string" ? args.query.trim().slice(0, 256) : undefined;
      const itemId = typeof args.item_id === "string" && args.item_id.trim() ? args.item_id.trim() : undefined;
      const limit = clampLimit(args.limit, 20, 50);
      const result = await fetchHighlightsData(request, options.fetchBackend, {
        query: query || undefined,
        itemId,
        limit,
      });
      if (!result.ok) return toolErr(result.code, result.message);
      return toolOk({
        count: result.highlights.length,
        highlights: result.highlights,
      });
    }

    case "save_url": {
      if (!hasScope(auth, "write")) {
        return toolErr("FORBIDDEN", "Personal API token requires 'write' scope.");
      }
      const rawUrl = typeof args.url === "string" ? args.url.trim() : "";
      const safe = validateSafePublicHttpUrl(rawUrl);
      if (!safe.ok) {
        return toolErr("UNSAFE_URL", `URL rejected by security policy (${safe.reason}).`);
      }

      const tags = Array.isArray(args.tags)
        ? args.tags
            .filter((t): t is string => typeof t === "string")
            .map((t) => t.trim().slice(0, 48))
            .filter((t) => t.length > 0)
            .slice(0, 10)
        : [];

      const importHandler = options.importUrl ?? options.fetchBackend;
      if (!importHandler) {
        return toolErr("BACKEND_UNAVAILABLE", "Import backend is not configured.");
      }

      const idempotencyDigest = await sha256Hex(`mcp-save:${auth.userId}:${safe.url.href}`);
      const idempotencyKey = `mcp-${idempotencyDigest.slice(0, 32)}`;
      const importUrl = new URL("/v1/library/imports", request.url);
      const importReq = new Request(importUrl.toString(), {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "Idempotency-Key": idempotencyKey,
        },
        body: JSON.stringify({
          url: safe.url.href,
          saved_via: "manual",
          tags,
        }),
      });
      const resp = await importHandler(importReq);
      if (!resp.ok) {
        return toolErr("IMPORT_FAILED", `Saving URL failed with HTTP ${resp.status}.`);
      }
      const imported = (await resp.json()) as {
        deduplicated?: unknown;
        import_job_id?: unknown;
        library_item?: unknown;
      };
      const itemSummary = formatLibraryItemSummary(imported?.library_item);
      return toolOk({
        saved: true,
        deduplicated: Boolean(imported?.deduplicated),
        import_job_id: stringOrEmpty(imported?.import_job_id) || null,
        item: itemSummary ?? { url: safe.url.href, tags },
      });
    }

    case "get_reading_memory": {
      if (!hasScope(auth, "read")) {
        return toolErr("FORBIDDEN", "Personal API token requires 'read' scope.");
      }
      const doc = await readUserFolioMemory(env.CONTENT_BUCKET, auth.userId);
      return toolOk({
        content_markdown: doc.content_markdown,
        auto_inject_enabled: doc.auto_inject_enabled,
        updated_at: doc.updated_at,
        sections: doc.sections,
        byte_length: doc.byte_length,
        max_bytes: doc.max_bytes,
      });
    }

    case "update_reading_memory": {
      if (!hasScope(auth, "write")) {
        return toolErr("FORBIDDEN", "Personal API token requires 'write' scope.");
      }
      const autoInject =
        typeof args.auto_inject_enabled === "boolean" ? args.auto_inject_enabled : undefined;

      if (typeof args.content_markdown === "string") {
        const saved = await writeUserFolioMemory(env.CONTENT_BUCKET, auth.userId, {
          content_markdown: args.content_markdown,
          auto_inject_enabled: autoInject,
        });
        if (!saved.ok) return toolErr(saved.code, saved.message);
        return toolOk({
          updated: true,
          mode: "replace",
          content_markdown: saved.document.content_markdown,
          auto_inject_enabled: saved.document.auto_inject_enabled,
          updated_at: saved.document.updated_at,
          byte_length: saved.document.byte_length,
          max_bytes: saved.document.max_bytes,
        });
      }

      const section = typeof args.section === "string" ? args.section.trim() : "";
      const entry = typeof args.entry === "string" ? args.entry.trim() : "";
      if (!section || !entry) {
        return toolErr(
          "INVALID_ARGUMENTS",
          "Provide either { content_markdown } or both { section, entry }."
        );
      }

      const current = await readUserFolioMemory(env.CONTENT_BUCKET, auth.userId);
      const next = appendSectionEntryToMemory(current.content_markdown, section, entry);
      if (utf8ByteLength(next.markdown) > FOLIO_MEMORY_MAX_BYTES) {
        return toolErr(
          "MEMORY_TOO_LARGE",
          `Appending this entry would exceed the ${FOLIO_MEMORY_MAX_BYTES}-byte MEMORY.md limit.`
        );
      }

      const saved = await writeUserFolioMemory(env.CONTENT_BUCKET, auth.userId, {
        content_markdown: next.markdown,
        auto_inject_enabled: autoInject,
      });
      if (!saved.ok) return toolErr(saved.code, saved.message);
      return toolOk({
        updated: true,
        mode: "append",
        added: next.added,
        section: next.heading,
        entry: next.entry,
        content_markdown: saved.document.content_markdown,
        auto_inject_enabled: saved.document.auto_inject_enabled,
        updated_at: saved.document.updated_at,
        byte_length: saved.document.byte_length,
        max_bytes: saved.document.max_bytes,
      });
    }

    default:
      return toolErr("UNKNOWN_TOOL", `Unknown tool: ${toolName}`);
  }
}

async function readMcpResource(
  uri: string,
  request: Request,
  env: FolioMemoryEnv,
  auth: VerifiedMcpAuth,
  options: McpRouteOptions
): Promise<
  | { ok: true; contents: Array<{ uri: string; mimeType: string; text: string }> }
  | { ok: false; code: number; message: string }
> {
  if (!hasScope(auth, "read")) {
    return { ok: false, code: -32001, message: "Personal API token requires 'read' scope." };
  }

  if (uri === "readerpod://memory") {
    const doc = await readUserFolioMemory(env.CONTENT_BUCKET, auth.userId);
    return {
      ok: true,
      contents: [
        {
          uri,
          mimeType: "text/markdown",
          text: doc.content_markdown,
        },
      ],
    };
  }

  if (uri === "readerpod://library/recent") {
    const result = await fetchLibraryItemsData(request, options.fetchBackend, { limit: 20 });
    if (!result.ok) {
      return { ok: false, code: -32003, message: result.message };
    }
    return {
      ok: true,
      contents: [
        {
          uri,
          mimeType: "application/json",
          text: JSON.stringify({ count: result.items.length, items: result.items }, null, 2),
        },
      ],
    };
  }

  if (uri === "readerpod://highlights/recent") {
    const result = await fetchHighlightsData(request, options.fetchBackend, { limit: 20 });
    if (!result.ok) {
      return { ok: false, code: -32003, message: result.message };
    }
    return {
      ok: true,
      contents: [
        {
          uri,
          mimeType: "application/json",
          text: JSON.stringify({ count: result.highlights.length, highlights: result.highlights }, null, 2),
        },
      ],
    };
  }

  return { ok: false, code: -32002, message: `Resource not found: ${uri}` };
}

function negotiateProtocolVersion(raw: unknown): string {
  if (typeof raw === "string") {
    const trimmed = raw.trim();
    if ((MCP_SUPPORTED_PROTOCOL_VERSIONS as readonly string[]).includes(trimmed)) {
      return trimmed;
    }
  }
  return MCP_DEFAULT_PROTOCOL_VERSION;
}

export async function handleMcpRequest(
  request: Request,
  env: FolioMemoryEnv,
  options: McpRouteOptions = {}
): Promise<Response> {
  // Fail-closed auth BEFORE touching any protocol metadata, tools, or user data
  const authResult = await resolveStrictMcpAuth(request, env, options);
  if (!authResult.ok) return authResult.response;
  const auth = authResult.auth;

  if (request.method === "GET") {
    return mcpJsonResponse({
      ok: true,
      transport: "streamable-http",
      endpoint: "/v1/mcp",
      protocol_versions: MCP_SUPPORTED_PROTOCOL_VERSIONS,
      serverInfo: {
        name: MCP_SERVER_NAME,
        version: MCP_SERVER_VERSION,
      },
      capabilities: {
        tools: { listChanged: false },
        resources: { subscribe: false, listChanged: false },
      },
    });
  }

  if (request.method === "DELETE") {
    return new Response(null, { status: 204, headers: PRIVATE_MCP_HEADERS });
  }

  if (request.method !== "POST") {
    return mcpJsonResponse(
      { code: "METHOD_NOT_ALLOWED", message: "Only POST, GET, and DELETE are supported on /v1/mcp." },
      405,
      { Allow: "POST, GET, DELETE" }
    );
  }

  let parsedRaw: unknown;
  try {
    const bytes = await readBoundedBytes(new Response(request.body), MCP_MAX_REQUEST_BODY_BYTES + 1, 5000);
    if (bytes.byteLength > MCP_MAX_REQUEST_BODY_BYTES) {
      return jsonRpcError(null, -32600, "MCP request payload exceeds maximum size.", 413);
    }
    const rawText = new TextDecoder("utf-8", { fatal: true }).decode(bytes).trim();
    if (!rawText) {
      return jsonRpcError(null, -32700, "Parse error: empty JSON-RPC body.", 400);
    }
    parsedRaw = JSON.parse(rawText);
  } catch {
    return jsonRpcError(null, -32700, "Parse error: invalid JSON.", 400);
  }

  if (!parsedRaw || typeof parsedRaw !== "object" || Array.isArray(parsedRaw)) {
    return jsonRpcError(null, -32600, "Invalid Request: expected a JSON-RPC 2.0 object.", 400);
  }

  const candidate = parsedRaw as Record<string, unknown>;
  const rawId = candidate.id;
  const id: string | number | null =
    typeof rawId === "string" || (typeof rawId === "number" && Number.isFinite(rawId)) || rawId === null
      ? rawId
      : null;

  if (
    candidate.jsonrpc !== "2.0" ||
    typeof candidate.method !== "string" ||
    candidate.method.trim().length === 0
  ) {
    return jsonRpcError(id, -32600, "Invalid Request: jsonrpc='2.0' and non-empty method are required.", 400);
  }

  if (
    candidate.params !== undefined &&
    (candidate.params === null || typeof candidate.params !== "object" || Array.isArray(candidate.params))
  ) {
    return jsonRpcError(id, -32602, "Invalid params: expected an object.", 200);
  }

  const rpc: JsonRpcRequest = {
    jsonrpc: "2.0",
    id: rawId !== undefined ? id : undefined,
    method: candidate.method.trim(),
    params: candidate.params as Record<string, unknown> | undefined,
  };

  // MCP notifications carry no response body (HTTP 202 Accepted)
  if (rpc.method === "notifications/initialized" || (rpc.id === undefined && rpc.method.startsWith("notifications/"))) {
    return new Response(null, { status: 202, headers: PRIVATE_MCP_HEADERS });
  }

  const responseId = rpc.id ?? null;

  switch (rpc.method) {
    case "initialize": {
      const protocolVersion = negotiateProtocolVersion(rpc.params?.protocolVersion);
      return jsonRpcSuccess(responseId, {
        protocolVersion,
        capabilities: {
          tools: { listChanged: false },
          resources: { subscribe: false, listChanged: false },
        },
        serverInfo: {
          name: MCP_SERVER_NAME,
          version: MCP_SERVER_VERSION,
        },
        instructions:
          "ReaderPod personal reading library, highlights, and Folio reading memory (MEMORY.md). All tools and resources are strictly scoped to the authenticated user.",
      });
    }

    case "ping": {
      return jsonRpcSuccess(responseId, {});
    }

    case "tools/list": {
      return jsonRpcSuccess(responseId, {
        tools: MCP_TOOL_DEFINITIONS,
      });
    }

    case "tools/call": {
      const name = typeof rpc.params?.name === "string" ? rpc.params.name.trim() : "";
      if (!name) {
        return jsonRpcError(responseId, -32602, "Invalid params: tool name is required.");
      }
      const isKnownTool = MCP_TOOL_DEFINITIONS.some((t) => t.name === name);
      if (!isKnownTool) {
        return jsonRpcError(responseId, -32602, `Unknown tool: ${name}`);
      }
      const rawArgs = rpc.params?.arguments;
      if (rawArgs !== undefined && (rawArgs === null || typeof rawArgs !== "object" || Array.isArray(rawArgs))) {
        return jsonRpcError(responseId, -32602, "Invalid params: tool arguments must be an object.");
      }
      const toolArgs = (rawArgs as Record<string, unknown> | undefined) ?? {};
      const result = await executeMcpTool(name, toolArgs, request, env, auth, options);
      return jsonRpcSuccess(responseId, result);
    }

    case "resources/list": {
      return jsonRpcSuccess(responseId, {
        resources: MCP_RESOURCE_DEFINITIONS,
      });
    }

    case "resources/read": {
      const uri = typeof rpc.params?.uri === "string" ? rpc.params.uri.trim() : "";
      if (!uri) {
        return jsonRpcError(responseId, -32602, "Invalid params: resource uri is required.");
      }
      const readResult = await readMcpResource(uri, request, env, auth, options);
      if (!readResult.ok) {
        return jsonRpcError(responseId, readResult.code, readResult.message);
      }
      return jsonRpcSuccess(responseId, { contents: readResult.contents });
    }

    default:
      return jsonRpcError(responseId, -32601, `Method not found: ${rpc.method}`);
  }
}
