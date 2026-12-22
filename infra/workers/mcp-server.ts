import { readBoundedBytes } from "./bounded-body";
import {
  appendSectionEntryToMemory,
  FOLIO_MEMORY_MAX_BYTES,
  parseFolioMemoryEntry,
  readUserFolioMemory,
  validateFolioMemoryUserId,
  writeUserFolioMemory,
  type FolioMemoryDocument,
  type FolioMemoryEnv,
  type FolioMemoryProvenance,
} from "./folio-memory";
import {
  extractBearerToken,
  isPersonalApiTokenValue,
  sha256Hex,
  timingSafeStringEqual,
  verifyClerkJWT,
  verifyPersonalApiToken,
} from "./integrations";
import { validateSafePublicHttpUrl } from "./url-safety";
import {
  enforceEdgeMcpDailyQuota,
  utf8ByteLength,
  type QuotaLedgerEnv,
} from "./user-quota-do";

export const MCP_SUPPORTED_PROTOCOL_VERSIONS = ["2025-03-26", "2024-11-05"] as const;
export const MCP_DEFAULT_PROTOCOL_VERSION = "2025-03-26";
export const MCP_SERVER_NAME = "readerpod";
export const MCP_SERVER_VERSION = "1.1.0";
export const MCP_MAX_REQUEST_BODY_BYTES = 256 * 1024;
export const MCP_MAX_ARTICLE_CHARS = 32_000;
const MCP_RECALL_SOURCE_TIMEOUT_MS = 5_000;
const MCP_RECALL_DEFAULT_LIMIT = 6;
const MCP_RECALL_MAX_LIMIT = 15;

const PRIVATE_MCP_HEADERS: Record<string, string> = {
  "Cache-Control": "private, no-store",
  Vary: "Authorization",
};

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const VALID_LIBRARY_STATES = new Set(["inbox", "queue", "archive"]);

export type McpBackendFetcher = (request: Request) => Promise<Response>;
export type McpEnv = FolioMemoryEnv & QuotaLedgerEnv;

export interface McpRouteOptions {
  authenticatedUserId?: string;
  authType?: "personal_api_token" | "bearer";
  tokenScopes?: string[];
  fetchBackend?: McpBackendFetcher;
  importUrl?: (request: Request) => Promise<Response>;
  /** Optional custom MCP daily quota gate override (defaults to `enforceEdgeMcpDailyQuota`). */
  enforceMcpQuota?: (userId: string) => Promise<Response | null>;
  trustedWorkerTierHeader?: string | null;
  nowMs?: number;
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
        source_item_id: {
          type: "string",
          description: "Optional ReaderPod LibraryItem ID citing the article this memory entry came from.",
        },
        source_title: {
          type: "string",
          description: "Optional article title citing where this memory entry came from.",
        },
        recorded_at: {
          type: "string",
          description: "Optional ISO date (YYYY-MM-DD) when this memory entry was recorded.",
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
  {
    name: "recall_reading_context",
    description:
      "Hybrid cross-library cited recall across the authenticated user's Folio Memory, Notebook highlights/notes, and saved Library articles. Returns ranked, provenance-cited snippets (English and CJK).",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      required: ["query"],
      properties: {
        query: {
          type: "string",
          minLength: 1,
          description: "Non-empty topic, keyword, or question to recall across Folio Memory, highlights, and saved articles.",
        },
        limit: {
          type: "integer",
          minimum: 1,
          maximum: 15,
          default: 6,
          description: "Maximum number of ranked cited snippets to return (1-15, default 6).",
        },
        include_memory: {
          type: "boolean",
          default: true,
          description: "Whether to include the user's Folio Memory entries in recall results (default true).",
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

export type McpRecallSourceType = "memory" | "highlight" | "article";

export interface McpRecallCandidate {
  source_type: McpRecallSourceType;
  title: string;
  snippet: string;
  note?: string;
  url?: string;
  item_id?: string;
  locator_id?: string;
  recorded_at?: string;
  searchable_title: string;
  searchable_body: string;
}

export interface McpRecallResultItem {
  source_type: McpRecallSourceType;
  title: string;
  snippet: string;
  note?: string;
  url?: string;
  item_id?: string;
  locator_id?: string;
  recorded_at?: string;
  score: number;
}

const ENGLISH_STOPWORDS = new Set([
  "a",
  "an",
  "the",
  "and",
  "or",
  "but",
  "in",
  "on",
  "at",
  "to",
  "for",
  "of",
  "with",
  "by",
  "from",
  "as",
  "is",
  "are",
  "was",
  "were",
  "be",
  "been",
  "being",
  "have",
  "has",
  "had",
  "do",
  "does",
  "did",
  "will",
  "would",
  "could",
  "should",
  "can",
  "may",
  "might",
  "this",
  "that",
  "these",
  "those",
  "it",
  "its",
  "my",
  "your",
  "our",
  "their",
  "about",
  "into",
  "over",
  "under",
  "what",
  "how",
  "why",
  "when",
  "where",
  "who",
  "which",
  "not",
  "no",
  "so",
  "if",
  "than",
  "then",
]);

const RECALL_SOURCE_WEIGHT: Record<McpRecallSourceType, number> = {
  memory: 1.25,
  highlight: 1.2,
  article: 1.0,
};

const RECALL_SOURCE_PRIORITY: Record<McpRecallSourceType, number> = {
  memory: 3,
  highlight: 2,
  article: 1,
};

const CJK_RUN_RE = /[\u3400-\u4DBF\u4E00-\u9FFF\u3040-\u30FF\uAC00-\uD7AF]+/g;
const LATIN_RUN_RE = /[a-z0-9]+/g;

function stemEnglishToken(token: string): string {
  let stem = token;
  if (stem.length >= 6 && stem.endsWith("ing")) {
    stem = stem.slice(0, -3);
  } else if (stem.length >= 5 && stem.endsWith("ies")) {
    stem = `${stem.slice(0, -3)}y`;
  } else if (
    stem.length >= 5 &&
    (stem.endsWith("ches") ||
      stem.endsWith("shes") ||
      stem.endsWith("sses") ||
      stem.endsWith("xes") ||
      stem.endsWith("zes"))
  ) {
    stem = stem.slice(0, -2);
  } else if (stem.length >= 5 && stem.endsWith("ed")) {
    stem = stem.slice(0, -2);
  } else if (
    stem.length >= 4 &&
    stem.endsWith("s") &&
    !stem.endsWith("ss") &&
    !stem.endsWith("us") &&
    !stem.endsWith("is")
  ) {
    stem = stem.slice(0, -1);
  }
  if (
    stem.length >= 5 &&
    stem.endsWith("e") &&
    !stem.endsWith("ee") &&
    !stem.endsWith("ie") &&
    !stem.endsWith("ue") &&
    !stem.endsWith("oe")
  ) {
    stem = stem.slice(0, -1);
  }
  return stem;
}

export function tokenizeRecallText(raw: string): string[] {
  const normalized = raw.normalize("NFKC").toLowerCase();
  const latinRaw: string[] = [];
  for (const match of normalized.matchAll(LATIN_RUN_RE)) {
    const tok = match[0];
    if (tok.length >= 2) {
      latinRaw.push(tok);
    }
  }

  const cjkTokens: string[] = [];
  for (const match of normalized.matchAll(CJK_RUN_RE)) {
    const run = match[0];
    if (run.length === 1) {
      cjkTokens.push(run);
    } else {
      for (let i = 0; i < run.length - 1; i += 1) {
        cjkTokens.push(run.slice(i, i + 2));
      }
    }
  }

  const filteredLatin = latinRaw.filter((t) => !ENGLISH_STOPWORDS.has(t));
  const activeLatin = filteredLatin.length > 0 || cjkTokens.length > 0 ? filteredLatin : latinRaw;
  const stemmedLatin = activeLatin.map(stemEnglishToken);

  return [...stemmedLatin, ...cjkTokens];
}

function normalizePhrase(raw: string): string {
  return raw.normalize("NFKC").toLowerCase().replace(/\s+/g, " ").trim();
}

function computeRecencyMultiplier(recordedAt: string | undefined, nowMs: number): number {
  if (!recordedAt) return 0.92;
  const parsedMs = Date.parse(recordedAt);
  if (!Number.isFinite(parsedMs)) return 0.92;
  const ageDays = Math.max(0, (nowMs - parsedMs) / 86_400_000);
  return 0.85 + 0.15 * Math.exp(-ageDays / 180);
}

/**
 * Deterministic bilingual scorer fusing Folio Memory, Notebook highlights, and Library articles.
 * Uses BM25-style TF-IDF + multi-term coverage + exact phrase boost + source-type boost + recency decay.
 */
export function scoreRecallCandidates(
  query: string,
  candidates: readonly McpRecallCandidate[],
  limit: number = MCP_RECALL_DEFAULT_LIMIT,
  nowMs: number = Date.now()
): McpRecallResultItem[] {
  const queryPhrase = normalizePhrase(query);
  const queryTokens = Array.from(new Set(tokenizeRecallText(query)));
  if ((!queryPhrase && queryTokens.length === 0) || candidates.length === 0) {
    return [];
  }

  interface IndexedCandidate {
    candidate: McpRecallCandidate;
    weightedTf: Map<string, number>;
    docLength: number;
    normalizedAll: string;
  }

  const indexed: IndexedCandidate[] = [];
  const docFreq = new Map<string, number>();
  let totalDocLength = 0;

  for (const candidate of candidates) {
    const titleTokens = tokenizeRecallText(candidate.searchable_title);
    const bodyTokens = tokenizeRecallText(candidate.searchable_body);
    const weightedTf = new Map<string, number>();
    for (const t of titleTokens) {
      weightedTf.set(t, (weightedTf.get(t) ?? 0) + 1.6);
    }
    for (const t of bodyTokens) {
      weightedTf.set(t, (weightedTf.get(t) ?? 0) + 1.0);
    }
    const docLength = Math.max(1, titleTokens.length + bodyTokens.length);
    totalDocLength += docLength;

    for (const term of weightedTf.keys()) {
      docFreq.set(term, (docFreq.get(term) ?? 0) + 1);
    }

    indexed.push({
      candidate,
      weightedTf,
      docLength,
      normalizedAll: normalizePhrase(`${candidate.searchable_title} ${candidate.searchable_body}`),
    });
  }

  const corpusSize = indexed.length;
  const avgDocLength = Math.max(1, totalDocLength / corpusSize);
  const k1 = 1.2;
  const b = 0.75;

  const scored: McpRecallResultItem[] = [];

  for (const entry of indexed) {
    let bm25 = 0;
    let matchedCount = 0;

    for (const qTerm of queryTokens) {
      const tf = entry.weightedTf.get(qTerm) ?? 0;
      if (tf <= 0) continue;
      matchedCount += 1;
      const df = docFreq.get(qTerm) ?? 0;
      const idf = Math.log(1 + (corpusSize - df + 0.5) / (df + 0.5));
      const denom = tf + k1 * (1 - b + b * (entry.docLength / avgDocLength));
      bm25 += idf * ((tf * (k1 + 1)) / denom);
    }

    const hasExactPhrase = queryPhrase.length >= 2 && entry.normalizedAll.includes(queryPhrase);
    if (matchedCount === 0 && !hasExactPhrase) {
      continue;
    }

    const baseLexical = bm25 > 0 ? bm25 : 1.0;
    const coverageBoost =
      queryTokens.length > 0 ? 1 + 0.25 * (matchedCount / queryTokens.length) : 1.0;
    const phraseBoost = hasExactPhrase ? 1.45 : 1.0;
    const sourceBoost = RECALL_SOURCE_WEIGHT[entry.candidate.source_type];
    const recencyBoost = computeRecencyMultiplier(entry.candidate.recorded_at, nowMs);

    const rawScore = baseLexical * coverageBoost * phraseBoost * sourceBoost * recencyBoost;
    const roundedScore = Math.round(rawScore * 10_000) / 10_000;

    const item: McpRecallResultItem = {
      source_type: entry.candidate.source_type,
      title: entry.candidate.title,
      snippet: entry.candidate.snippet,
      ...(entry.candidate.note ? { note: entry.candidate.note } : {}),
      ...(entry.candidate.url ? { url: entry.candidate.url } : {}),
      ...(entry.candidate.item_id ? { item_id: entry.candidate.item_id } : {}),
      ...(entry.candidate.locator_id ? { locator_id: entry.candidate.locator_id } : {}),
      ...(entry.candidate.recorded_at ? { recorded_at: entry.candidate.recorded_at } : {}),
      score: roundedScore,
    };
    scored.push(item);
  }

  scored.sort((a, bItem) => {
    if (bItem.score !== a.score) return bItem.score - a.score;
    const aTime = a.recorded_at ? Date.parse(a.recorded_at) : 0;
    const bTime = bItem.recorded_at ? Date.parse(bItem.recorded_at) : 0;
    const safeATime = Number.isFinite(aTime) ? aTime : 0;
    const safeBTime = Number.isFinite(bTime) ? bTime : 0;
    if (safeBTime !== safeATime) return safeBTime - safeATime;
    const prioDiff = RECALL_SOURCE_PRIORITY[bItem.source_type] - RECALL_SOURCE_PRIORITY[a.source_type];
    if (prioDiff !== 0) return prioDiff;
    const titleDiff = a.title.localeCompare(bItem.title);
    if (titleDiff !== 0) return titleDiff;
    return a.snippet.localeCompare(bItem.snippet);
  });

  return scored.slice(0, Math.max(1, limit));
}

async function withBoundedTimeout<T>(
  work: Promise<T>,
  timeoutMs: number,
  fallback: T
): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const safeWork = work.catch(() => fallback);
  try {
    const timeoutPromise = new Promise<T>((resolve) => {
      timer = setTimeout(() => resolve(fallback), timeoutMs);
    });
    return await Promise.race([safeWork, timeoutPromise]);
  } finally {
    if (timer !== undefined) {
      clearTimeout(timer);
    }
  }
}

interface RecallArticleRecord {
  item_id: string;
  title: string;
  url: string;
  source_domain: string;
  authors: string[];
  tags: string[];
  note: string;
  saved_at: string | null;
  published_at: string | null;
}

async function fetchRecallLibraryArticles(
  request: Request,
  fetchBackend: McpBackendFetcher | undefined,
  params: { query?: string; limit: number }
): Promise<{ ok: true; articles: RecallArticleRecord[] } | { ok: false }> {
  if (!fetchBackend) return { ok: false };
  try {
    const target = new URL("/v1/library/items", request.url);
    target.searchParams.set("sort", "date_added");
    target.searchParams.set("limit", String(params.limit));
    if (params.query) target.searchParams.set("q", params.query);

    const resp = await fetchBackend(new Request(target.toString(), { method: "GET" }));
    if (!resp.ok) return { ok: false };
    const data = (await resp.json()) as { items?: unknown[] };
    const articles: RecallArticleRecord[] = [];
    for (const raw of Array.isArray(data?.items) ? data.items : []) {
      if (!raw || typeof raw !== "object" || Array.isArray(raw)) continue;
      const rec = raw as Record<string, unknown>;
      const article =
        rec.article && typeof rec.article === "object" && !Array.isArray(rec.article)
          ? (rec.article as Record<string, unknown>)
          : {};
      const itemId = stringOrEmpty(rec.id);
      if (!itemId) continue;
      articles.push({
        item_id: itemId,
        title: stringOrEmpty(article.title) || "(Untitled)",
        url: stringOrEmpty(article.canonical_url),
        source_domain: stringOrEmpty(article.source_domain),
        authors: stringArray(article.authors),
        tags: stringArray(rec.tags),
        note: stringOrEmpty(rec.note).trim(),
        saved_at: stringOrEmpty(rec.saved_at) || null,
        published_at: stringOrEmpty(article.published_at) || null,
      });
    }
    return { ok: true, articles };
  } catch {
    return { ok: false };
  }
}

async function executeRecallReadingContext(
  request: Request,
  env: FolioMemoryEnv,
  auth: VerifiedMcpAuth,
  options: McpRouteOptions,
  params: { query: string; limit: number; includeMemory: boolean }
): Promise<{
  query: string;
  count: number;
  results: McpRecallResultItem[];
  sources_searched: string[];
}> {
  type MemoryFetchResult = { ok: true; doc: FolioMemoryDocument } | { ok: false };
  const memoryTask: Promise<MemoryFetchResult> = params.includeMemory
    ? withBoundedTimeout<MemoryFetchResult>(
        readUserFolioMemory(env.CONTENT_BUCKET, auth.userId).then((doc) => ({
          ok: true,
          doc,
        })),
        MCP_RECALL_SOURCE_TIMEOUT_MS,
        { ok: false }
      )
    : Promise.resolve({ ok: false });

  const highlightsQueryTask = options.fetchBackend
    ? withBoundedTimeout(
        fetchHighlightsData(request, options.fetchBackend, {
          query: params.query,
          limit: 30,
        }),
        MCP_RECALL_SOURCE_TIMEOUT_MS,
        { ok: false as const, code: "TIMEOUT", message: "Highlights query timed out." }
      )
    : Promise.resolve({ ok: false as const, code: "BACKEND_UNAVAILABLE", message: "No backend." });

  const highlightsRecentTask = options.fetchBackend
    ? withBoundedTimeout(
        fetchHighlightsData(request, options.fetchBackend, { limit: 40 }),
        MCP_RECALL_SOURCE_TIMEOUT_MS,
        { ok: false as const, code: "TIMEOUT", message: "Highlights recent timed out." }
      )
    : Promise.resolve({ ok: false as const, code: "BACKEND_UNAVAILABLE", message: "No backend." });

  const articlesQueryTask = options.fetchBackend
    ? withBoundedTimeout(
        fetchRecallLibraryArticles(request, options.fetchBackend, {
          query: params.query,
          limit: 25,
        }),
        MCP_RECALL_SOURCE_TIMEOUT_MS,
        { ok: false as const }
      )
    : Promise.resolve({ ok: false as const });

  const articlesRecentTask = options.fetchBackend
    ? withBoundedTimeout(
        fetchRecallLibraryArticles(request, options.fetchBackend, { limit: 50 }),
        MCP_RECALL_SOURCE_TIMEOUT_MS,
        { ok: false as const }
      )
    : Promise.resolve({ ok: false as const });

  const [memoryRes, hlQueryRes, hlRecentRes, artQueryRes, artRecentRes] = await Promise.all([
    memoryTask,
    highlightsQueryTask,
    highlightsRecentTask,
    articlesQueryTask,
    articlesRecentTask,
  ]);

  const sourcesSearched: string[] = [];
  const candidates: McpRecallCandidate[] = [];

  // 1. Deduplicated Library articles (collected first so memory & highlights can enrich canonical URLs)
  const articlesById = new Map<string, RecallArticleRecord>();
  const librarySucceeded = artQueryRes.ok || artRecentRes.ok;
  if (librarySucceeded) {
    sourcesSearched.push("library");
    for (const batch of [artQueryRes, artRecentRes]) {
      if (!batch.ok) continue;
      for (const art of batch.articles) {
        if (!articlesById.has(art.item_id)) {
          articlesById.set(art.item_id, art);
        }
      }
    }
  }

  // 2. Folio Memory candidates (Zone C strictly scoped to auth.userId)
  if (params.includeMemory && memoryRes.ok) {
    sourcesSearched.push("memory");
    const doc = memoryRes.doc;
    if (!doc.is_starter_template) {
      const fallbackDate = doc.updated_at ? doc.updated_at.slice(0, 10) : undefined;
      for (const section of doc.sections) {
        const entries =
          section.entries && section.entries.length > 0
            ? section.entries
            : section.items.map((item) => parseFolioMemoryEntry(item));
        for (const entry of entries) {
          const cleanText = entry.text.trim();
          if (!cleanText) continue;
          const title = entry.source_title?.trim() || `Folio Memory · ${section.heading}`;
          const itemId = entry.source_item_id?.trim() || undefined;
          const matchedArticle = itemId ? articlesById.get(itemId) : undefined;
          const recordedAt = entry.recorded_at?.trim() || fallbackDate;
          candidates.push({
            source_type: "memory",
            title,
            snippet: cleanText,
            url: matchedArticle?.url || (itemId ? `readerpod://item/${itemId}` : undefined),
            item_id: itemId,
            recorded_at: recordedAt,
            searchable_title: [section.heading, entry.source_title ?? ""].filter(Boolean).join(" "),
            searchable_body: cleanText,
          });
        }
      }
    }
  }

  // 3. Deduplicated Notebook highlights & notes
  const highlightsSucceeded = hlQueryRes.ok || hlRecentRes.ok;
  if (highlightsSucceeded) {
    sourcesSearched.push("highlights");
    const seenHighlightKeys = new Set<string>();
    for (const batch of [hlQueryRes, hlRecentRes]) {
      if (!batch.ok) continue;
      for (const hl of batch.highlights) {
        const id = stringOrEmpty(hl.id);
        const itemId = stringOrEmpty(hl.item_id);
        const locatorId = stringOrEmpty(hl.locator_id);
        const quoted = stringOrEmpty(hl.quoted_text).trim();
        const noteBody = stringOrEmpty(hl.note_body).trim();
        if (!quoted && !noteBody) continue;
        const dedupeKey = id || `${itemId}|${locatorId}|${quoted.slice(0, 80)}`;
        if (seenHighlightKeys.has(dedupeKey)) continue;
        seenHighlightKeys.add(dedupeKey);

        const articleTitle = stringOrEmpty(hl.article_title).trim() || "Notebook Highlight";
        const sourceDomain = stringOrEmpty(hl.source_domain).trim();
        const tags = stringArray(hl.tags);
        const createdAt = stringOrEmpty(hl.created_at) || undefined;
        const matchedArticle = itemId ? articlesById.get(itemId) : undefined;
        const snippet = quoted || noteBody;
        const note = quoted && noteBody ? noteBody : undefined;

        candidates.push({
          source_type: "highlight",
          title: articleTitle,
          snippet: snippet.slice(0, 400),
          note: note ? note.slice(0, 300) : undefined,
          url: matchedArticle?.url || undefined,
          item_id: itemId || undefined,
          locator_id: locatorId || undefined,
          recorded_at: createdAt,
          searchable_title: [articleTitle, sourceDomain, ...tags].filter(Boolean).join(" "),
          searchable_body: [quoted, noteBody].filter(Boolean).join(" "),
        });
      }
    }
  }

  // Add Library article candidates
  for (const art of articlesById.values()) {
    const metaParts: string[] = [];
    if (art.authors.length > 0) metaParts.push(`By ${art.authors.join(", ")}`);
    if (art.source_domain) metaParts.push(art.source_domain);
    if (art.tags.length > 0) metaParts.push(`Tags: ${art.tags.join(", ")}`);
    const snippetSource = art.note || [art.title, ...metaParts].filter(Boolean).join(" · ");

    candidates.push({
      source_type: "article",
      title: art.title,
      snippet: snippetSource.slice(0, 360),
      note: art.note ? art.note.slice(0, 300) : undefined,
      url: art.url || undefined,
      item_id: art.item_id,
      recorded_at: art.saved_at || art.published_at || undefined,
      searchable_title: [art.title, ...art.tags].filter(Boolean).join(" "),
      searchable_body: [art.note, ...art.authors, art.source_domain].filter(Boolean).join(" "),
    });
  }

  const results = scoreRecallCandidates(params.query, candidates, params.limit);

  return {
    query: params.query,
    count: results.length,
    results,
    sources_searched: sourcesSearched,
  };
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

      const provenance: FolioMemoryProvenance = {
        source_item_id: typeof args.source_item_id === "string" ? args.source_item_id : null,
        source_title: typeof args.source_title === "string" ? args.source_title : null,
        recorded_at: typeof args.recorded_at === "string" ? args.recorded_at : null,
      };

      const current = await readUserFolioMemory(env.CONTENT_BUCKET, auth.userId);
      const next = appendSectionEntryToMemory(current.content_markdown, section, entry, provenance);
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

    case "recall_reading_context": {
      if (!hasScope(auth, "read")) {
        return toolErr("FORBIDDEN", "Personal API token requires 'read' scope.");
      }
      const query = typeof args.query === "string" ? args.query.trim().slice(0, 500) : "";
      if (!query) {
        return toolErr("INVALID_QUERY", "query must be a non-empty string.");
      }
      const limit = clampLimit(args.limit, MCP_RECALL_DEFAULT_LIMIT, MCP_RECALL_MAX_LIMIT);
      const includeMemory = typeof args.include_memory === "boolean" ? args.include_memory : true;

      const recall = await executeRecallReadingContext(request, env, auth, options, {
        query,
        limit,
        includeMemory,
      });
      return toolOk({
        query: recall.query,
        count: recall.count,
        results: recall.results,
        sources_searched: recall.sources_searched,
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

function hasTrustedMcpWorkerSecret(request: Request, env: McpEnv): boolean {
  const configured = (env.WORKER_SHARED_SECRET || env.INTERNAL_WORKER_SECRET || "").trim();
  const provided = (request.headers.get("X-Worker-Secret") || "").trim();
  return Boolean(configured && provided && timingSafeStringEqual(configured, provided));
}

async function checkMcpDailyInvocationQuota(
  request: Request,
  env: McpEnv,
  userId: string,
  options: McpRouteOptions
): Promise<Response | null> {
  if (options.enforceMcpQuota) {
    return options.enforceMcpQuota(userId);
  }
  const trustedWorkerTierHeader =
    options.trustedWorkerTierHeader !== undefined
      ? options.trustedWorkerTierHeader
      : hasTrustedMcpWorkerSecret(request, env)
        ? request.headers.get("X-ReaderPod-Verified-Tier")
        : null;
  const gate = await enforceEdgeMcpDailyQuota({
    env,
    userId,
    clientIp:
      request.headers.get("CF-Connecting-IP") ||
      request.headers.get("X-Forwarded-For")?.split(",")[0]?.trim() ||
      "unknown",
    trustedWorkerTierHeader,
    nowMs: options.nowMs,
  });
  return gate.allowed ? null : gate.response;
}

export async function handleMcpRequest(
  request: Request,
  env: McpEnv,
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
          "ReaderPod personal reading library, Notebook highlights, and Folio Memory. Use recall_reading_context to search across memory, highlights, and saved articles with provenance citations. All tools and resources are strictly scoped to the authenticated user.",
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
      const mcpQuotaBlocked = await checkMcpDailyInvocationQuota(request, env, auth.userId, options);
      if (mcpQuotaBlocked) {
        return mcpQuotaBlocked;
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
      const mcpQuotaBlocked = await checkMcpDailyInvocationQuota(request, env, auth.userId, options);
      if (mcpQuotaBlocked) {
        return mcpQuotaBlocked;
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
