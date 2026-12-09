/**
 * ReaderPod Edge Integrations Worker Module
 *
 * Implements real external integrations and personal API token management:
 * - POST   /v1/integrations/kindle/send          (Send-to-Kindle via CF Email or SMTP relay)
 * - GET    /v1/integrations/gmail/connect        (Google OAuth2 authorization URL / emulator)
 * - GET    /v1/integrations/gmail/callback       (Google OAuth2 authorization code exchange)
 * - POST   /v1/integrations/gmail/senders        (Fast Matter-parity newsletter sender discovery)
 * - POST   /v1/integrations/gmail/sync           (Targeted followed-sender sync + structured HTML blocks)
 * - GET    /v1/integrations/forwarding/inbox     (Cloudflare Email Routing forwarded newsletters inbox)
 * - POST   /v1/integrations/sync/notion          (Notion Pages API v1/pages export)
 * - POST   /v1/integrations/sync/notion/import   (Notion Databases API v1/databases/:id/query import)
 * - POST   /v1/integrations/sync/readwise        (Readwise Highlights v2 API export)
 * - GET    /v1/integrations/tokens               (List active personal API tokens from R2)
 * - POST   /v1/integrations/tokens               (Mint rp_live_... token, store SHA-256 hash in R2)
 * - DELETE /v1/integrations/tokens/:id           (Revoke personal API token in R2)
 */

import { parseHTML } from "linkedom/worker";

export interface IntegrationsEnv {
  CONTENT_BUCKET?: R2Bucket;
  EMAIL?: SendEmail;
  EDGE_REQUIRE_AUTH?: string;
  INTERNAL_WORKER_SECRET?: string;
  WORKER_SHARED_SECRET?: string;
  CLERK_ISSUER?: string;
  CLERK_JWKS_URL?: string;
  KINDLE_SMTP_RELAY_URL?: string;
  KINDLE_SMTP_RELAY_TOKEN?: string;
  KINDLE_FROM_EMAIL?: string;
  GMAIL_CLIENT_ID?: string;
  GMAIL_CLIENT_SECRET?: string;
  GMAIL_REDIRECT_URI?: string;
  GMAIL_API_BASE_URL?: string;
  NOTION_API_BASE_URL?: string;
  READWISE_API_BASE_URL?: string;
}

interface R2ObjectLike {
  text?: () => Promise<string>;
  json?: <T = unknown>() => Promise<T>;
}

interface R2ListResultLike {
  objects?: Array<{ key: string; uploaded?: Date }>;
  truncated?: boolean;
  cursor?: string;
}

interface R2BucketWithList extends R2Bucket {
  list?: (options?: { prefix?: string; limit?: number; cursor?: string }) => Promise<R2ListResultLike>;
}

export interface InboundEmailMessage {
  readonly from: string;
  readonly to: string;
  readonly headers: Headers;
  readonly raw: ReadableStream<Uint8Array> | ArrayBuffer | Uint8Array | string;
  readonly rawSize?: number;
  setReject(reason: string): void;
  forward?(rcptTo: string, headers?: Headers): Promise<void>;
}

export interface NewsletterContentBlock {
  locator_id: string;
  position: number;
  block_type: "heading" | "paragraph" | "blockquote" | "list_item" | "image" | "code" | "divider";
  level: number | null;
  plain_text: string;
  media_ref: string | null;
}

export interface GmailSenderSummary {
  sender_email: string;
  sender_name: string;
  domain: string;
  issue_count: number;
  latest_subject: string;
  latest_received_at: string;
  has_list_header: boolean;
}

export interface GmailNewsletterItem {
  id: string;
  thread_id: string | null;
  title: string;
  sender_name: string;
  sender_email: string;
  list_id: string | null;
  received_at: string;
  snippet: string;
  html_content: string;
  plain_text: string;
  blocks: NewsletterContentBlock[];
  hero_image_url: string | null;
  word_count: number;
  estimated_read_minutes: number;
  source: "gmail" | "forwarding";
}

const DEFAULT_GMAIL_API_BASE = "https://gmail.googleapis.com/gmail/v1";
const DEFAULT_GMAIL_REDIRECT_URI = "https://getreaderpod.app/v1/integrations/gmail/callback";
const GMAIL_READONLY_SCOPE = "https://www.googleapis.com/auth/gmail.readonly";
const BROAD_GMAIL_NEWSLETTER_QUERY =
  '(list:* OR "unsubscribe" OR label:newsletters OR category:updates OR category:promotions OR substack OR beehiiv OR convertkit OR ghost) -from:usps.com -subject:("receipt" OR "invoice" OR "order confirmation" OR "verification code" OR "security alert" OR "one-time")';
const DEFAULT_GMAIL_SYNC_QUERY =
  '(list:* OR label:newsletters OR subject:(newsletter OR digest OR issue OR substack)) -from:usps.com -subject:("receipt" OR "invoice" OR "order" OR "shipped" OR "delivery")';
const GMAIL_SENDERS_LIST_LIMIT = 150;
const GMAIL_SENDERS_MAX_SCAN = 120;
const GMAIL_SENDERS_BATCH_SIZE = 20;
const GMAIL_SYNC_DEFAULT_MAX_RESULTS = 20;
const GMAIL_SYNC_MAX_RESULTS = 30;
const GMAIL_SYNC_BATCH_SIZE = 10;
const FORWARDING_DOMAIN = "mail.getreaderpod.app";
const FORWARDING_R2_PREFIX = "forwarding/inbox";
const MAX_INBOUND_EMAIL_BYTES = 8 * 1024 * 1024;
const DEFAULT_NOTION_API_BASE = "https://api.notion.com";
const NOTION_API_VERSION = "2022-06-28";
const DEFAULT_READWISE_API_BASE = "https://readwise.io";
const KINDLE_EMAIL_REGEX = /^[a-zA-Z0-9._%+-]+@(?:free\.)?kindle\.com$/i;
const MAX_ACTIVE_TOKENS_PER_USER = 25;
const MAX_REVOKED_HISTORY_PER_USER = 50;
const CJK_GLOBAL_RE = /[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uac00-\ud7af]/g;

function jsonResponse(payload: unknown, status: number = 200, extraHeaders?: Record<string, string>): Response {
  return Response.json(payload, {
    status,
    headers: {
      "Cache-Control": "no-store",
      ...(extraHeaders || {}),
    },
  });
}

function escapeHtml(raw: string): string {
  return raw
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function randomHex(byteCount: number): string {
  const bytes = new Uint8Array(byteCount);
  crypto.getRandomValues(bytes);
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

export async function sha256Hex(input: string): Promise<string> {
  const encoded = new TextEncoder().encode(input);
  const digest = await crypto.subtle.digest("SHA-256", encoded);
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
}

function utf8ToBase64(input: string): string {
  const bytes = new TextEncoder().encode(input);
  let binary = "";
  const chunkSize = 0x8000;
  for (let i = 0; i < bytes.length; i += chunkSize) {
    const slice = bytes.subarray(i, i + chunkSize);
    binary += String.fromCharCode(...slice);
  }
  return btoa(binary);
}

function base64UrlToBytes(input: string): Uint8Array<ArrayBuffer> | null {
  if (!input || !/^[A-Za-z0-9_-]+$/.test(input)) return null;
  const normalized = input.replace(/-/g, "+").replace(/_/g, "/");
  const padding = normalized.length % 4 === 0 ? "" : "=".repeat(4 - (normalized.length % 4));
  try {
    const binary = atob(normalized + padding);
    const bytes = new Uint8Array(new ArrayBuffer(binary.length));
    for (let i = 0; i < binary.length; i += 1) {
      bytes[i] = binary.charCodeAt(i);
    }
    return bytes;
  } catch {
    return null;
  }
}

export function timingSafeStringEqual(a: string, b: string): boolean {
  const aBytes = new TextEncoder().encode(a);
  const bBytes = new TextEncoder().encode(b);
  if (aBytes.length !== bBytes.length || aBytes.length === 0) {
    return false;
  }
  let diff = 0;
  for (let i = 0; i < aBytes.length; i += 1) {
    diff |= aBytes[i] ^ bBytes[i];
  }
  return diff === 0;
}

function base64UrlToUtf8(input: string): string {
  if (!input) return "";
  const normalized = input.replace(/-/g, "+").replace(/_/g, "/");
  const padding = normalized.length % 4 === 0 ? "" : "=".repeat(4 - (normalized.length % 4));
  const binary = atob(normalized + padding);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) {
    bytes[i] = binary.charCodeAt(i);
  }
  return new TextDecoder("utf-8", { fatal: false }).decode(bytes);
}

function stripHtmlTags(html: string): string {
  return html
    .replace(/<style[\s\S]*?<\/style>/gi, " ")
    .replace(/<script[\s\S]*?<\/script>/gi, " ")
    .replace(/<[^>]+>/g, " ")
    .replace(/&nbsp;/gi, " ")
    .replace(/&amp;/gi, "&")
    .replace(/&lt;/gi, "<")
    .replace(/&gt;/gi, ">")
    .replace(/&quot;/gi, '"')
    .replace(/&#39;/gi, "'")
    .replace(/\s+/g, " ")
    .trim();
}

function slugifyFilename(title: string): string {
  const slug = title
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 64);
  return `${slug || "readerpod-article"}.html`;
}

function normalizeBaseUrl(raw: string | undefined, fallback: string): string {
  const trimmed = (raw || "").trim();
  const base = trimmed || fallback;
  return base.replace(/\/+$/, "");
}

function parseRetryAfterHeader(resp: Response): string {
  const header = (resp.headers.get("Retry-After") || "").trim();
  return header || "60";
}

async function safeJsonBody<T>(request: Request): Promise<{ ok: true; data: T } | { ok: false; response: Response }> {
  try {
    const data = (await request.json()) as T;
    if (!data || typeof data !== "object") {
      return {
        ok: false,
        response: jsonResponse({ ok: false, code: "INVALID_JSON", message: "JSON object body is required." }, 400),
      };
    }
    return { ok: true, data };
  } catch {
    return {
      ok: false,
      response: jsonResponse({ ok: false, code: "INVALID_JSON", message: "Request body must be valid JSON." }, 400),
    };
  }
}

async function safeOptionalJsonBody<T>(request: Request): Promise<{ ok: true; data: T } | { ok: false; response: Response }> {
  try {
    const raw = (await request.text()).trim();
    if (!raw) {
      return { ok: true, data: {} as T };
    }
    const data = JSON.parse(raw) as T;
    if (!data || typeof data !== "object" || Array.isArray(data)) {
      return {
        ok: false,
        response: jsonResponse({ ok: false, code: "INVALID_JSON", message: "JSON object body is required." }, 400),
      };
    }
    return { ok: true, data };
  } catch {
    return {
      ok: false,
      response: jsonResponse({ ok: false, code: "INVALID_JSON", message: "Request body must be valid JSON." }, 400),
    };
  }
}

// ============================================================================
// 1. Send-to-Kindle: POST /v1/integrations/kindle/send
// ============================================================================

export function isValidKindleEmail(email: string): boolean {
  const trimmed = email.trim();
  if (!trimmed || trimmed.length > 254) return false;
  if (/[\r\n\s]/.test(trimmed)) return false;
  return KINDLE_EMAIL_REGEX.test(trimmed);
}

interface KindleBlockInput {
  kind?: string;
  text?: string;
  plain_text?: string;
  heading_level?: number;
}

export function buildKindleArticleHtml(params: {
  title: string;
  author?: string;
  url?: string;
  htmlContent?: string;
  blocks?: KindleBlockInput[];
}): { html: string; plainText: string } {
  const safeTitle = escapeHtml(params.title);
  const safeAuthor = params.author ? escapeHtml(params.author) : "";
  const safeUrl = params.url ? escapeHtml(params.url) : "";

  let bodyHtml = "";
  if (params.htmlContent && params.htmlContent.trim()) {
    bodyHtml = params.htmlContent.trim();
  } else if (Array.isArray(params.blocks) && params.blocks.length > 0) {
    bodyHtml = params.blocks
      .map((block) => {
        const text = (block.plain_text || block.text || "").trim();
        if (!text) return "";
        const escaped = escapeHtml(text);
        if (block.kind === "heading") {
          const level = Math.min(Math.max(Number(block.heading_level) || 2, 2), 4);
          return `<h${level}>${escaped}</h${level}>`;
        }
        if (block.kind === "quote" || block.kind === "blockquote") {
          return `<blockquote><p>${escaped}</p></blockquote>`;
        }
        return `<p>${escaped}</p>`;
      })
      .filter(Boolean)
      .join("\n");
  }

  const metaParts: string[] = [];
  if (safeAuthor) metaParts.push(`<span>By ${safeAuthor}</span>`);
  if (safeUrl) metaParts.push(`<span><a href="${safeUrl}">${safeUrl}</a></span>`);
  const metaHtml = metaParts.length > 0 ? `<p class="meta">${metaParts.join(" &middot; ")}</p>` : "";

  const html = `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <title>${safeTitle}</title>
  <meta name="author" content="${safeAuthor || "ReaderPod"}" />
  <style>
    body { font-family: Georgia, serif; line-height: 1.6; max-width: 680px; margin: 0 auto; padding: 24px; color: #111; }
    h1 { font-size: 1.75em; line-height: 1.25; margin-bottom: 0.4em; }
    .meta { color: #555; font-size: 0.9em; margin-bottom: 1.5em; }
    blockquote { border-left: 3px solid #999; margin: 1em 0; padding-left: 1em; color: #333; }
    img { max-width: 100%; height: auto; }
  </style>
</head>
<body>
  <article>
    <header>
      <h1>${safeTitle}</h1>
      ${metaHtml}
    </header>
    <section>
      ${bodyHtml}
    </section>
  </article>
</body>
</html>`;

  const plainText = [
    params.title,
    params.author ? `By ${params.author}` : "",
    params.url ? params.url : "",
    "",
    stripHtmlTags(bodyHtml),
  ]
    .filter((line, idx) => idx === 3 || Boolean(line))
    .join("\n");

  return { html, plainText };
}

export async function handleKindleSend(request: Request, env: IntegrationsEnv): Promise<Response> {
  const parsed = await safeJsonBody<{
    to?: string;
    kindle_email?: string;
    email?: string;
    title?: string;
    author?: string;
    url?: string;
    html_content?: string;
    html?: string;
    blocks?: KindleBlockInput[];
  }>(request);
  if (!parsed.ok) return parsed.response;

  const body = parsed.data;
  const to = (body.to || body.kindle_email || body.email || "").trim().toLowerCase();
  if (!isValidKindleEmail(to)) {
    return jsonResponse(
      {
        ok: false,
        code: "INVALID_KINDLE_EMAIL",
        message: "A valid @kindle.com or @free.kindle.com email address is required.",
      },
      400
    );
  }

  const title = (body.title || "").trim();
  const htmlContent = (body.html_content || body.html || "").trim();
  const blocks = Array.isArray(body.blocks) ? body.blocks : [];
  if (!title) {
    return jsonResponse({ ok: false, code: "INVALID_REQUEST", message: "Article title is required." }, 400);
  }
  if (!htmlContent && blocks.length === 0) {
    return jsonResponse(
      { ok: false, code: "INVALID_REQUEST", message: "Article html_content or blocks is required." },
      400
    );
  }

  const author = (body.author || "").trim() || undefined;
  const sourceUrl = (body.url || "").trim() || undefined;
  const { html, plainText } = buildKindleArticleHtml({
    title,
    author,
    url: sourceUrl,
    htmlContent: htmlContent || undefined,
    blocks,
  });

  const deliveryId = `kdl_${randomHex(12)}`;
  const filename = slugifyFilename(title);
  const fromEmail = (env.KINDLE_FROM_EMAIL || "kindle@getreaderpod.app").trim();
  const byteLength = new TextEncoder().encode(html).byteLength;

  // Mode 1: Configurable SMTP / HTTP Relay (used in production relay or local emulator)
  const relayUrl = (env.KINDLE_SMTP_RELAY_URL || "").trim();
  if (relayUrl) {
    try {
      const headers: Record<string, string> = {
        "Content-Type": "application/json",
        Accept: "application/json",
      };
      if (env.KINDLE_SMTP_RELAY_TOKEN?.trim()) {
        headers["Authorization"] = `Bearer ${env.KINDLE_SMTP_RELAY_TOKEN.trim()}`;
      }

      const relayResp = await fetch(relayUrl, {
        method: "POST",
        headers,
        body: JSON.stringify({
          delivery_id: deliveryId,
          to,
          from: fromEmail,
          subject: title,
          text: plainText,
          html,
          attachments: [
            {
              filename,
              content_type: "text/html; charset=utf-8",
              content_base64: utf8ToBase64(html),
            },
          ],
          metadata: {
            title,
            author: author ?? null,
            url: sourceUrl ?? null,
          },
        }),
      });

      if (relayResp.status === 401 || relayResp.status === 403) {
        return jsonResponse(
          { ok: false, code: "KINDLE_RELAY_UNAUTHORIZED", message: "Kindle relay rejected credentials." },
          401
        );
      }
      if (relayResp.status === 429) {
        const retryAfter = parseRetryAfterHeader(relayResp);
        return jsonResponse(
          { ok: false, code: "KINDLE_RATE_LIMITED", message: "Kindle delivery rate limited.", retry_after: retryAfter },
          429,
          { "Retry-After": retryAfter }
        );
      }
      if (!relayResp.ok) {
        const errText = await relayResp.text();
        return jsonResponse(
          {
            ok: false,
            code: "KINDLE_RELAY_ERROR",
            message: `Kindle relay returned HTTP ${relayResp.status}: ${errText.slice(0, 200)}`,
          },
          502
        );
      }

      let remoteDeliveryId = deliveryId;
      try {
        const relayData = (await relayResp.json()) as { delivery_id?: string; id?: string; message_id?: string };
        remoteDeliveryId = relayData.delivery_id || relayData.id || relayData.message_id || deliveryId;
      } catch {
        // Accept empty/non-JSON 2xx responses from relays
      }

      return jsonResponse({
        ok: true,
        delivery_id: remoteDeliveryId,
        to,
        mode: "smtp_relay",
        filename,
        bytes: byteLength,
      });
    } catch (err) {
      return jsonResponse(
        {
          ok: false,
          code: "KINDLE_RELAY_ERROR",
          message: err instanceof Error ? err.message : String(err),
        },
        502
      );
    }
  }

  // Mode 2: Cloudflare Workers Send Email binding (env.EMAIL)
  if (env.EMAIL) {
    try {
      const sendResult = await env.EMAIL.send({
        to,
        from: { email: fromEmail, name: "ReaderPod Kindle Delivery" },
        replyTo: "support@getreaderpod.app",
        subject: title,
        html,
        text: plainText,
        attachments: [
          {
            filename,
            content: new TextEncoder().encode(html),
            type: "text/html",
            disposition: "attachment",
          },
        ],
        headers: {
          "X-ReaderPod-Delivery-Id": deliveryId,
          "X-ReaderPod-Attachment-Filename": filename,
        },
      });
      const resolvedId =
        sendResult && typeof sendResult === "object" && typeof sendResult.messageId === "string" && sendResult.messageId
          ? sendResult.messageId
          : deliveryId;
      return jsonResponse({
        ok: true,
        delivery_id: resolvedId,
        to,
        mode: "cloudflare_email",
        filename,
        bytes: byteLength,
      });
    } catch (err) {
      return jsonResponse(
        {
          ok: false,
          code: "KINDLE_EMAIL_ERROR",
          message: err instanceof Error ? err.message : String(err),
        },
        502
      );
    }
  }

  return jsonResponse(
    {
      ok: false,
      code: "KINDLE_DELIVERY_UNCONFIGURED",
      message: "Kindle delivery is not configured on this edge gateway.",
    },
    503
  );
}

// ============================================================================
// 2. Gmail Newsletters: GET /v1/integrations/gmail/connect & POST /v1/integrations/gmail/sync
// ============================================================================

function isAllowedRedirectUri(uri: string): boolean {
  try {
    const parsed = new URL(uri);
    return parsed.protocol === "https:" || parsed.protocol === "readerpod:" || parsed.hostname === "127.0.0.1" || parsed.hostname === "localhost";
  } catch {
    return false;
  }
}

export async function handleGmailConnect(request: Request, env: IntegrationsEnv): Promise<Response> {
  const reqUrl = new URL(request.url);
  const requestedRedirect = (reqUrl.searchParams.get("redirect_uri") || "").trim();
  const redirectUri = requestedRedirect || (env.GMAIL_REDIRECT_URI || DEFAULT_GMAIL_REDIRECT_URI).trim();
  if (!isAllowedRedirectUri(redirectUri)) {
    return jsonResponse(
      { ok: false, code: "INVALID_REDIRECT_URI", message: "redirect_uri must use https:// or readerpod:// scheme." },
      400
    );
  }

  const state = (reqUrl.searchParams.get("state") || "").trim() || `rp_gmail_${randomHex(16)}`;
  const loginHint = (reqUrl.searchParams.get("login_hint") || "").trim();

  const clientId = (env.GMAIL_CLIENT_ID || "").trim();
  const emulatorBase = (env.GMAIL_API_BASE_URL || "").trim();

  if (clientId) {
    const oauthUrl = new URL("https://accounts.google.com/o/oauth2/v2/auth");
    oauthUrl.searchParams.set("client_id", clientId);
    oauthUrl.searchParams.set("redirect_uri", redirectUri);
    oauthUrl.searchParams.set("response_type", "code");
    oauthUrl.searchParams.set("scope", GMAIL_READONLY_SCOPE);
    oauthUrl.searchParams.set("access_type", "offline");
    oauthUrl.searchParams.set("prompt", "consent");
    oauthUrl.searchParams.set("state", state);
    if (loginHint) {
      oauthUrl.searchParams.set("login_hint", loginHint);
    }

    return jsonResponse({
      ok: true,
      configured: true,
      mode: "google_oauth2",
      auth_url: oauthUrl.toString(),
      url: oauthUrl.toString(),
      state,
      scope: GMAIL_READONLY_SCOPE,
      redirect_uri: redirectUri,
    });
  }

  if (emulatorBase) {
    const oauthUrl = new URL(`${emulatorBase.replace(/\/+$/, "")}/oauth2/v2/auth`);
    oauthUrl.searchParams.set("client_id", "emulator-readerpod-gmail");
    oauthUrl.searchParams.set("redirect_uri", redirectUri);
    oauthUrl.searchParams.set("response_type", "code");
    oauthUrl.searchParams.set("scope", GMAIL_READONLY_SCOPE);
    oauthUrl.searchParams.set("state", state);
    if (loginHint) {
      oauthUrl.searchParams.set("login_hint", loginHint);
    }

    return jsonResponse({
      ok: true,
      configured: true,
      mode: "emulator",
      auth_url: oauthUrl.toString(),
      url: oauthUrl.toString(),
      state,
      scope: GMAIL_READONLY_SCOPE,
      redirect_uri: redirectUri,
    });
  }

  return jsonResponse({
    ok: true,
    configured: false,
    mode: "unconfigured",
    auth_url: null,
    url: null,
    state,
    scope: GMAIL_READONLY_SCOPE,
    redirect_uri: redirectUri,
    message: "Gmail OAuth client is not configured yet. Configure GMAIL_CLIENT_ID or use your ReaderPod forwarding address.",
  });
}

export async function handleGmailCallback(request: Request, env: IntegrationsEnv): Promise<Response> {
  const reqUrl = new URL(request.url);
  const code = (reqUrl.searchParams.get("code") || "").trim();
  const state = (reqUrl.searchParams.get("state") || "").trim();
  const error = (reqUrl.searchParams.get("error") || "").trim();
  const requestedRedirect = (reqUrl.searchParams.get("redirect_uri") || "").trim();
  const format = (reqUrl.searchParams.get("format") || "").trim().toLowerCase();
  const acceptHeader = (request.headers.get("Accept") || "").toLowerCase();
  const wantsJson =
    format === "json" ||
    (acceptHeader.includes("application/json") && !acceptHeader.includes("text/html"));

  const buildCallbackErrorResponse = (
    errorCode: string,
    message: string,
    status: number,
    options: { redirectError?: string; extraJson?: Record<string, unknown> } = {}
  ): Response => {
    if (wantsJson) {
      return jsonResponse(
        {
          ok: false,
          code: errorCode,
          ...(state ? { state } : {}),
          ...(options.extraJson || {}),
          message,
        },
        status
      );
    }
    const redirectParams = new URLSearchParams();
    redirectParams.set("error", options.redirectError || errorCode);
    if (state) {
      redirectParams.set("state", state);
    }
    return new Response(null, {
      status: 302,
      headers: {
        Location: `readerpod://oauth/gmail?${redirectParams.toString()}`,
        "Cache-Control": "no-store",
      },
    });
  };

  if (error) {
    return buildCallbackErrorResponse(
      "GMAIL_OAUTH_ERROR",
      `Google OAuth returned error: ${error}`,
      400,
      {
        redirectError: error,
        extraJson: { error, state: state || null },
      }
    );
  }

  if (!code) {
    return jsonResponse(
      { ok: false, code: "MISSING_OAUTH_CODE", message: "OAuth authorization code is required." },
      400
    );
  }

  const clientId = (env.GMAIL_CLIENT_ID || "").trim();
  const emulatorBase = (env.GMAIL_API_BASE_URL || "").trim();
  if (!clientId && !emulatorBase) {
    return buildCallbackErrorResponse(
      "GMAIL_OAUTH_UNCONFIGURED",
      "Gmail OAuth client is not configured on this edge gateway.",
      503
    );
  }

  const redirectUri = requestedRedirect || (env.GMAIL_REDIRECT_URI || DEFAULT_GMAIL_REDIRECT_URI).trim();
  if (!isAllowedRedirectUri(redirectUri)) {
    return buildCallbackErrorResponse(
      "INVALID_REDIRECT_URI",
      "redirect_uri must use https:// or readerpod:// scheme.",
      400
    );
  }

  const tokenEndpoint = emulatorBase
    ? `${normalizeBaseUrl(emulatorBase, "")}/oauth2/v4/token`
    : "https://oauth2.googleapis.com/token";

  const formParams = new URLSearchParams();
  formParams.set("code", code);
  formParams.set("client_id", clientId || "emulator-readerpod-gmail");
  if (env.GMAIL_CLIENT_SECRET?.trim()) {
    formParams.set("client_secret", env.GMAIL_CLIENT_SECRET.trim());
  }
  formParams.set("redirect_uri", redirectUri);
  formParams.set("grant_type", "authorization_code");

  try {
    const tokenResp = await fetch(tokenEndpoint, {
      method: "POST",
      headers: {
        "Content-Type": "application/x-www-form-urlencoded",
        Accept: "application/json",
      },
      body: formParams.toString(),
    });

    if (!tokenResp.ok) {
      const errText = await tokenResp.text();
      return buildCallbackErrorResponse(
        "GMAIL_TOKEN_EXCHANGE_FAILED",
        `Gmail OAuth token exchange failed (HTTP ${tokenResp.status}): ${errText.slice(0, 200)}`,
        tokenResp.status >= 400 && tokenResp.status < 500 ? 401 : 502
      );
    }

    const tokenData = (await tokenResp.json()) as {
      access_token?: string;
      refresh_token?: string;
      expires_in?: number;
      token_type?: string;
      scope?: string;
    };

    const accessToken = (tokenData.access_token || "").trim();
    if (!accessToken) {
      return buildCallbackErrorResponse(
        "GMAIL_TOKEN_EXCHANGE_FAILED",
        "Token endpoint did not return access_token.",
        502
      );
    }

    const refreshToken = (tokenData.refresh_token || "").trim() || null;
    const expiresIn = typeof tokenData.expires_in === "number" ? tokenData.expires_in : null;
    const tokenType = (tokenData.token_type || "Bearer").trim();
    const scope = (tokenData.scope || GMAIL_READONLY_SCOPE).trim();

    if (wantsJson) {
      return jsonResponse({
        ok: true,
        access_token: accessToken,
        refresh_token: refreshToken,
        expires_in: expiresIn,
        token_type: tokenType,
        scope,
        state: state || null,
      });
    }

    const deepLinkParams = new URLSearchParams();
    deepLinkParams.set("access_token", accessToken);
    if (refreshToken) {
      deepLinkParams.set("refresh_token", refreshToken);
    }
    if (expiresIn !== null) {
      deepLinkParams.set("expires_in", String(expiresIn));
    }
    if (state) {
      deepLinkParams.set("state", state);
    }

    return new Response(null, {
      status: 302,
      headers: {
        Location: `readerpod://oauth/gmail?${deepLinkParams.toString()}`,
        "Cache-Control": "no-store",
      },
    });
  } catch (err) {
    return buildCallbackErrorResponse(
      "GMAIL_TOKEN_EXCHANGE_FAILED",
      err instanceof Error ? err.message : String(err),
      502
    );
  }
}

interface GmailMessagePart {
  mimeType?: string;
  body?: { data?: string; size?: number };
  parts?: GmailMessagePart[];
}

interface GmailMessageResponse {
  id?: string;
  threadId?: string;
  snippet?: string;
  internalDate?: string;
  payload?: {
    mimeType?: string;
    headers?: Array<{ name?: string; value?: string }>;
    body?: { data?: string; size?: number };
    parts?: GmailMessagePart[];
  };
}

export type GmailTokenRefreshResult =
  | {
      ok: true;
      accessToken: string;
      refreshed: boolean;
      expiresIn: number | null;
    }
  | {
      ok: false;
      status: number;
      code: string;
      message: string;
    };

function resolveGmailTokenEndpoint(env: IntegrationsEnv): string {
  const emulatorBase = (env.GMAIL_API_BASE_URL || "").trim();
  return emulatorBase
    ? `${normalizeBaseUrl(emulatorBase, "")}/oauth2/v4/token`
    : "https://oauth2.googleapis.com/token";
}

export async function refreshGmailAccessTokenIfNeeded(params: {
  accessToken: string;
  refreshToken: string;
  forceRefresh?: boolean;
  env: IntegrationsEnv;
}): Promise<GmailTokenRefreshResult> {
  const cleanAccess = params.accessToken.trim();
  const cleanRefresh = params.refreshToken.trim();

  if (!params.forceRefresh && cleanAccess) {
    return {
      ok: true,
      accessToken: cleanAccess,
      refreshed: false,
      expiresIn: null,
    };
  }

  if (!cleanRefresh) {
    return {
      ok: false,
      status: 401,
      code: cleanAccess ? "GMAIL_UNAUTHORIZED" : "GMAIL_TOKEN_REQUIRED",
      message: cleanAccess
        ? "Gmail access token is expired or unauthorized."
        : "Gmail OAuth access_token is required.",
    };
  }

  const clientId = (params.env.GMAIL_CLIENT_ID || "").trim();
  const emulatorBase = (params.env.GMAIL_API_BASE_URL || "").trim();
  if (!clientId && !emulatorBase) {
    return {
      ok: false,
      status: 503,
      code: "GMAIL_OAUTH_UNCONFIGURED",
      message: "Gmail OAuth client is not configured on this edge gateway.",
    };
  }

  const tokenEndpoint = resolveGmailTokenEndpoint(params.env);
  const formParams = new URLSearchParams();
  formParams.set("grant_type", "refresh_token");
  formParams.set("refresh_token", cleanRefresh);
  formParams.set("client_id", clientId || "emulator-readerpod-gmail");
  if (params.env.GMAIL_CLIENT_SECRET?.trim()) {
    formParams.set("client_secret", params.env.GMAIL_CLIENT_SECRET.trim());
  }

  try {
    const tokenResp = await fetch(tokenEndpoint, {
      method: "POST",
      headers: {
        "Content-Type": "application/x-www-form-urlencoded",
        Accept: "application/json",
      },
      body: formParams.toString(),
    });

    if (!tokenResp.ok) {
      const errText = await tokenResp.text();
      if (tokenResp.status >= 400 && tokenResp.status < 500) {
        return {
          ok: false,
          status: 401,
          code: "GMAIL_UNAUTHORIZED",
          message: `Gmail refresh token was rejected (HTTP ${tokenResp.status}): ${errText.slice(0, 180)}`,
        };
      }
      return {
        ok: false,
        status: 502,
        code: "GMAIL_TOKEN_REFRESH_FAILED",
        message: `Gmail token refresh failed (HTTP ${tokenResp.status}): ${errText.slice(0, 180)}`,
      };
    }

    const tokenData = (await tokenResp.json()) as {
      access_token?: string;
      expires_in?: number;
    };
    const freshAccessToken = (tokenData.access_token || "").trim();
    if (!freshAccessToken) {
      return {
        ok: false,
        status: 502,
        code: "GMAIL_TOKEN_REFRESH_FAILED",
        message: "OAuth token endpoint did not return a refreshed access_token.",
      };
    }

    const expiresIn =
      typeof tokenData.expires_in === "number" && Number.isFinite(tokenData.expires_in) && tokenData.expires_in > 0
        ? Math.floor(tokenData.expires_in)
        : null;

    return {
      ok: true,
      accessToken: freshAccessToken,
      refreshed: true,
      expiresIn,
    };
  } catch (err) {
    return {
      ok: false,
      status: 502,
      code: "GMAIL_TOKEN_REFRESH_FAILED",
      message: err instanceof Error ? err.message : String(err),
    };
  }
}

interface GmailAuthSession {
  currentAccessToken: string;
  refreshToken: string;
  refreshedAccessToken: string | null;
  expiresIn: number | null;
  didRefresh: boolean;
  inFlightRefresh: Promise<GmailTokenRefreshResult> | null;
  fetchAuthed: (url: string) => Promise<{ response: Response; refreshError?: Response }>;
  refreshFields: () => Record<string, unknown>;
}

async function initGmailAuthSession(
  rawAccessToken: string,
  rawRefreshToken: string,
  env: IntegrationsEnv
): Promise<{ ok: true; session: GmailAuthSession } | { ok: false; response: Response }> {
  const accessToken = rawAccessToken.trim();
  const refreshToken = rawRefreshToken.trim();

  if (!accessToken && !refreshToken) {
    return {
      ok: false,
      response: jsonResponse(
        { ok: false, code: "GMAIL_TOKEN_REQUIRED", message: "Gmail OAuth access_token is required." },
        401
      ),
    };
  }

  let initialAccessToken = accessToken;
  let initialRefreshedToken: string | null = null;
  let initialExpiresIn: number | null = null;
  let didRefresh = false;

  if (!initialAccessToken && refreshToken) {
    const refreshed = await refreshGmailAccessTokenIfNeeded({
      accessToken: "",
      refreshToken,
      forceRefresh: true,
      env,
    });
    if (!refreshed.ok) {
      return {
        ok: false,
        response: jsonResponse({ ok: false, code: refreshed.code, message: refreshed.message }, refreshed.status),
      };
    }
    initialAccessToken = refreshed.accessToken;
    initialRefreshedToken = refreshed.accessToken;
    initialExpiresIn = refreshed.expiresIn;
    didRefresh = true;
  }

  const session: GmailAuthSession = {
    currentAccessToken: initialAccessToken,
    refreshToken,
    refreshedAccessToken: initialRefreshedToken,
    expiresIn: initialExpiresIn,
    didRefresh,
    inFlightRefresh: null,
    async fetchAuthed(url: string): Promise<{ response: Response; refreshError?: Response }> {
      const attemptFetch = (token: string): Promise<Response> =>
        fetch(url, {
          method: "GET",
          headers: {
            Authorization: `Bearer ${token}`,
            Accept: "application/json",
          },
        });

      const firstResp = await attemptFetch(session.currentAccessToken);
      if (firstResp.status !== 401 || !session.refreshToken || session.didRefresh) {
        return { response: firstResp };
      }

      if (!session.inFlightRefresh) {
        session.inFlightRefresh = refreshGmailAccessTokenIfNeeded({
          accessToken: session.currentAccessToken,
          refreshToken: session.refreshToken,
          forceRefresh: true,
          env,
        });
      }

      const refreshResult = await session.inFlightRefresh;
      session.inFlightRefresh = null;

      if (!refreshResult.ok) {
        return {
          response: firstResp,
          refreshError: jsonResponse(
            { ok: false, code: refreshResult.code, message: refreshResult.message },
            refreshResult.status
          ),
        };
      }

      session.currentAccessToken = refreshResult.accessToken;
      session.refreshedAccessToken = refreshResult.accessToken;
      session.expiresIn = refreshResult.expiresIn;
      session.didRefresh = true;

      const retryResp = await attemptFetch(session.currentAccessToken);
      return { response: retryResp };
    },
    refreshFields(): Record<string, unknown> {
      if (!session.refreshedAccessToken) return {};
      const fields: Record<string, unknown> = {
        refreshed_access_token: session.refreshedAccessToken,
      };
      if (session.expiresIn !== null) {
        fields.expires_in = session.expiresIn;
      }
      return fields;
    },
  };

  return { ok: true, session };
}

function decodeCharsetBytes(bytes: Uint8Array, rawCharset: string = "utf-8"): string {
  const normalized = rawCharset.trim().toLowerCase().replace(/^["']|["']$/g, "") || "utf-8";
  try {
    return new TextDecoder(normalized, { fatal: false }).decode(bytes);
  } catch {
    return new TextDecoder("utf-8", { fatal: false }).decode(bytes);
  }
}

function decodeBase64ToBytes(input: string): Uint8Array {
  const cleaned = input.replace(/\s+/g, "").replace(/-/g, "+").replace(/_/g, "/");
  if (!cleaned) return new Uint8Array(0);
  const pad = cleaned.length % 4 === 0 ? "" : "=".repeat(4 - (cleaned.length % 4));
  try {
    const binary = atob(cleaned + pad);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i += 1) {
      bytes[i] = binary.charCodeAt(i);
    }
    return bytes;
  } catch {
    return new Uint8Array(0);
  }
}

function decodeQuotedPrintableToBytes(input: string, underscoreAsSpace: boolean = false): Uint8Array {
  const unfolded = underscoreAsSpace ? input : input.replace(/=\r?\n/g, "");
  const out: number[] = [];
  for (let i = 0; i < unfolded.length; i += 1) {
    const ch = unfolded[i];
    if (ch === "=" && i + 2 < unfolded.length) {
      const hex = unfolded.slice(i + 1, i + 3);
      if (/^[0-9a-fA-F]{2}$/.test(hex)) {
        out.push(Number.parseInt(hex, 16));
        i += 2;
        continue;
      }
    }
    if (underscoreAsSpace && ch === "_") {
      out.push(0x20);
      continue;
    }
    const code = unfolded.charCodeAt(i);
    if (code <= 0xff) {
      out.push(code);
    } else {
      const encoded = new TextEncoder().encode(ch);
      for (const b of encoded) out.push(b);
    }
  }
  return new Uint8Array(out);
}

function decodeMimeEncodedWords(raw: string): string {
  if (!raw || !raw.includes("=?")) return raw;
  // Per RFC 2047 §6.2, whitespace between consecutive encoded-words is ignored.
  const collapsed = raw.replace(/\?=\s+=\?/g, "?==?");
  return collapsed.replace(/=\?([^?]+)\?([bBqQ])\?([^?]*)\?=/g, (_match, charset: string, encoding: string, text: string) => {
    const enc = encoding.toUpperCase();
    const bytes = enc === "B" ? decodeBase64ToBytes(text) : decodeQuotedPrintableToBytes(text, true);
    return bytes.length > 0 ? decodeCharsetBytes(bytes, charset) : text;
  });
}

const GENERIC_SENDER_LOCAL_PARTS = new Set([
  "newsletter",
  "newsletters",
  "noreply",
  "no-reply",
  "donotreply",
  "do-not-reply",
  "hello",
  "hi",
  "info",
  "mail",
  "news",
  "team",
  "digest",
  "updates",
  "update",
  "editors",
  "editor",
  "editorial",
  "contact",
  "notifications",
  "notify",
  "post",
  "posts",
  "email",
]);

function prettifyDomainBrand(domain: string): string {
  const clean = domain.trim().toLowerCase().replace(/^(?:www|mail|mg|email|newsletter|news|e|m|em|bounce|send)\./, "");
  const label = clean.split(".")[0] || clean;
  if (!label) return "Newsletter";
  return label
    .split(/[-_]+/)
    .filter(Boolean)
    .map((part) => part.charAt(0).toUpperCase() + part.slice(1))
    .join(" ");
}

function parseFromHeaderDetailed(rawFrom: string): {
  senderName: string;
  senderEmail: string;
  domain: string;
  hasExplicitName: boolean;
} {
  const decoded = decodeMimeEncodedWords(rawFrom).trim();
  const angleMatch = /^(.*?)\s*<([^>]+)>/.exec(decoded);
  if (angleMatch) {
    const email = angleMatch[2].trim().toLowerCase();
    const rawName = (angleMatch[1] || "")
      .trim()
      .replace(/^["'“”]+|["'“”]+$/g, "")
      .replace(/\\"/g, '"')
      .trim();
    const domain = email.includes("@") ? email.split("@")[1] || "" : "";
    const hasExplicitName = Boolean(rawName) && rawName.toLowerCase() !== email;
    const senderName = hasExplicitName ? rawName : email.split("@")[0] || "Newsletter";
    return { senderName, senderEmail: email, domain, hasExplicitName };
  }
  const cleanBare = decoded.replace(/^["']+|["']+$/g, "").trim();
  if (cleanBare.includes("@")) {
    const email = cleanBare.toLowerCase();
    const domain = email.split("@")[1] || "";
    return {
      senderName: email.split("@")[0] || "Newsletter",
      senderEmail: email,
      domain,
      hasExplicitName: false,
    };
  }
  return {
    senderName: cleanBare || "Newsletter",
    senderEmail: "",
    domain: "",
    hasExplicitName: Boolean(cleanBare),
  };
}

function parseFromHeader(rawFrom: string): { senderName: string; senderEmail: string } {
  const parsed = parseFromHeaderDetailed(rawFrom);
  return { senderName: parsed.senderName, senderEmail: parsed.senderEmail };
}

function deriveCleanSenderDisplayName(parsed: ReturnType<typeof parseFromHeaderDetailed>): string {
  if (parsed.hasExplicitName) {
    return parsed.senderName;
  }
  const local = parsed.senderEmail.split("@")[0] || "";
  if (local && !GENERIC_SENDER_LOCAL_PARTS.has(local.toLowerCase())) {
    return local
      .split(/[._+-]+/)
      .filter(Boolean)
      .map((part) => part.charAt(0).toUpperCase() + part.slice(1))
      .join(" ");
  }
  if (parsed.domain) {
    return prettifyDomainBrand(parsed.domain);
  }
  return parsed.senderName || "Newsletter";
}

function resolveMessageTimestamp(internalDate?: string, dateHeader?: string): { ms: number; iso: string } {
  if (internalDate && /^\d+$/.test(internalDate.trim())) {
    const parsedMs = Number.parseInt(internalDate.trim(), 10);
    if (Number.isFinite(parsedMs) && parsedMs > 0) {
      return { ms: parsedMs, iso: new Date(parsedMs).toISOString() };
    }
  }
  if (dateHeader && dateHeader.trim()) {
    const d = new Date(dateHeader.trim());
    if (!Number.isNaN(d.getTime())) {
      return { ms: d.getTime(), iso: d.toISOString() };
    }
  }
  const now = Date.now();
  return { ms: now, iso: new Date(now).toISOString() };
}

function extractGmailBodies(part: GmailMessagePart | undefined): { html: string; plain: string } {
  if (!part) return { html: "", plain: "" };
  let html = "";
  let plain = "";

  const walk = (node: GmailMessagePart): void => {
    const mime = (node.mimeType || "").toLowerCase();
    if (mime === "text/html" && node.body?.data && !html) {
      html = base64UrlToUtf8(node.body.data);
    } else if (mime === "text/plain" && node.body?.data && !plain) {
      plain = base64UrlToUtf8(node.body.data);
    }
    if (Array.isArray(node.parts)) {
      for (const child of node.parts) {
        walk(child);
      }
    }
  };

  walk(part);
  return { html, plain };
}

// ============================================================================
// Structured Newsletter HTML -> Content Blocks Parser
// ============================================================================

const NEWSLETTER_HIDDEN_CLASS_ID_RE =
  /(?:^|[\s_-])(preheader|preview[-_]?text|mcnpreviewtext|email[-_]?preheader|email[-_]?footer|newsletter[-_]?footer|post[-_]?footer|subscription[-_]?footer|substack[-_]?footer|beehiiv[-_]?footer|unsubscribe|view[-_]?in[-_]?browser|social[-_]?(?:bar|links|buttons|icons)|share[-_]?(?:bar|buttons|links)|app[-_]?banner)(?:$|[\s_-])/i;

const NEWSLETTER_TRACKING_IMAGE_URL_RE =
  /(?:(?:^|\/)(?:pixel|spacer|blank|1x1|beacon)\.(?:gif|png|jpe?g|webp)(?:[?#]|$)|\/1x1\/|\/(?:tracking|pixel)\/|open[-_]?pixel|\/open(?:[?#]|$)|\/track\/(?:open|click|pixel)|\/wf\/open(?:[/?#]|$)|\/tr(?:\?|$)|eotrx\.substackcdn\.com\/open|substack\.com\/api\/v1\/email\/open|list-manage\.com\/track|mailchimp\.com\/track|sendgrid\.net\/wf\/open|beehiiv\.com\/o\/|customeriomail\.com\/e\/o\/|doubleclick\.net|google-analytics\.com|facebook\.com\/tr|\.svg(?:[?#]|$)|\.ico(?:[?#]|$)|\/avatar\/|\/avatars\/|gravatar\.com\/avatar|social[-_]?icon|twitter[-_]?icon|facebook[-_]?icon|instagram[-_]?icon|linkedin[-_]?icon|youtube[-_]?icon|unsubscribe[-_]?icon)/i;

const NEWSLETTER_NOISE_IMAGE_ATTR_RE =
  /(?:tracking|open\s*pixel|spacer|1x1|social[-_]?icon|avatar|profile[-_]?pic|brand[-_]?badge|heart[-_]?icon|comment[-_]?icon|restack[-_]?icon|share[-_]?icon)/i;

const NEWSLETTER_CHROME_PARAGRAPH_PATTERNS: RegExp[] = [
  /^(?:view|read|open)\s+(?:this\s+email\s+)?(?:in\s+(?:your\s+)?browser|online|in\s+(?:the\s+)?app)\.?$/i,
  /^(?:forward(?:ed)?\s+this\s+email\??\s*(?:subscribe\s+here)?|forward\s+to\s+a\s+friend|share\s+this\s+post|like|comment|restack|share|subscribe|upgrade\s+to\s+paid|start\s+writing|get\s+the\s+app)\.?$/i,
  /^(?:unsubscribe|manage\s+(?:your\s+)?(?:subscription|preferences)|update\s+(?:your\s+)?preferences|email\s+preferences|opt\s+out)(?:\s*[|·•-].*)?$/i,
  /(?:you(?:'re|\s+are)?\s+(?:receiving|getting)\s+this\s+email\s+because|you\s+received\s+this\s+email\s+because|you're\s+on\s+the\s+free\s+list\s+for|to\s+stop\s+receiving\s+these\s+emails|click\s+here\s+to\s+unsubscribe|unsubscribe\s+from\s+this\s+list|unsubscribe\s+at\s+any\s+time)/i,
  /(?:sent\s+via\s+substack|powered\s+by\s+(?:beehiiv|ghost|convertkit|kit|mailchimp|buttondown)|©\s*20\d{2}\b.*(?:unsubscribe|all\s+rights\s+reserved|street|ave\b|blvd\b|san\s+francisco|new\s+york))/i,
];

function cleanNewsletterText(raw: string): string {
  let text = raw
    .replace(/\u00a0/g, " ")
    .replace(/[\u200b-\u200f\u034f\u00ad\ufeff]/g, "")
    .replace(/\s+/g, " ")
    .trim();
  text = text.replace(
    /([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef]) ([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef])/g,
    "$1$2"
  );
  text = text.replace(
    /([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef]) ([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef])/g,
    "$1$2"
  );
  return text.trim();
}

function isNoiseNewsletterParagraph(text: string): boolean {
  const cleaned = text.trim();
  if (!cleaned) return true;
  if (/^[\s\-_=•·|~*]+$/.test(cleaned)) return true;
  if (cleaned.length <= 280) {
    for (const pattern of NEWSLETTER_CHROME_PARAGRAPH_PATTERNS) {
      if (pattern.test(cleaned)) return true;
    }
    if (/\bunsubscribe\b/i.test(cleaned) && cleaned.length <= 160) {
      return true;
    }
  }
  return false;
}

function isHiddenNewsletterElement(el: Element): boolean {
  if (el.hasAttribute("hidden")) return true;
  if ((el.getAttribute("aria-hidden") || "").trim().toLowerCase() === "true") return true;

  const classAndId = `${el.getAttribute("class") || ""} ${el.getAttribute("id") || ""}`.trim();
  if (classAndId && NEWSLETTER_HIDDEN_CLASS_ID_RE.test(classAndId)) {
    return true;
  }

  const style = (el.getAttribute("style") || "").toLowerCase();
  if (style) {
    if (/display\s*:\s*none/.test(style)) return true;
    if (/visibility\s*:\s*hidden/.test(style)) return true;
    if (/mso-hide\s*:\s*all/.test(style)) return true;
    if (/opacity\s*:\s*0(?:\.0+)?(?:\s*;|$)/.test(style)) return true;
    if (/font-size\s*:\s*(?:0(?:px|em|rem|pt|%)?|1px)(?:\s*;|$)/.test(style)) return true;
    if (/(?:^|;)\s*(?:max-)?height\s*:\s*0(?:px)?(?:\s*;|$)/.test(style) && /overflow\s*:\s*hidden/.test(style)) {
      return true;
    }
  }
  return false;
}

function parsePixelDimension(raw: string | null | undefined): number | null {
  if (!raw) return null;
  const match = /^\s*(\d+(?:\.\d+)?)\s*(?:px)?\s*$/i.exec(raw);
  if (!match) return null;
  const num = Number.parseFloat(match[1]);
  return Number.isFinite(num) ? num : null;
}

function extractInlineStyleDim(style: string, prop: "width" | "height"): number | null {
  const re = new RegExp(`(?:^|;)\\s*${prop}\\s*:\\s*(\\d+(?:\\.\\d+)?)\\s*px`, "i");
  const m = re.exec(style);
  if (!m) return null;
  const val = Number.parseFloat(m[1]);
  return Number.isFinite(val) ? val : null;
}

function resolveEditorialNewsletterImage(img: Element): { url: string; caption: string } | null {
  const rawSrc = (img.getAttribute("src") || img.getAttribute("data-src") || "").trim();
  if (!rawSrc || rawSrc.startsWith("data:") || rawSrc.startsWith("cid:") || rawSrc.startsWith("blob:")) {
    return null;
  }

  let normalizedUrl: string;
  try {
    const parsed = new URL(rawSrc.startsWith("//") ? `https:${rawSrc}` : rawSrc);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    normalizedUrl = parsed.toString();
  } catch {
    return null;
  }

  if (NEWSLETTER_TRACKING_IMAGE_URL_RE.test(normalizedUrl)) {
    return null;
  }

  const style = img.getAttribute("style") || "";
  const width = parsePixelDimension(img.getAttribute("width")) ?? extractInlineStyleDim(style, "width");
  const height = parsePixelDimension(img.getAttribute("height")) ?? extractInlineStyleDim(style, "height");
  if ((width !== null && width <= 2) || (height !== null && height <= 2)) {
    return null;
  }
  if (width !== null && height !== null && width <= 40 && height <= 40) {
    return null;
  }

  const attrSummary = `${img.getAttribute("alt") || ""} ${img.getAttribute("class") || ""} ${img.getAttribute("id") || ""}`.trim();
  if (attrSummary && NEWSLETTER_NOISE_IMAGE_ATTR_RE.test(attrSummary)) {
    return null;
  }

  const rawAlt = cleanNewsletterText(img.getAttribute("alt") || "");
  const caption = rawAlt.length <= 240 ? rawAlt : "";
  return { url: normalizedUrl, caption };
}

function normalizedImageDedupKey(urlStr: string): string {
  try {
    const u = new URL(urlStr);
    return `${u.hostname.toLowerCase().replace(/^www\./, "")}${u.pathname.replace(/\/+$/, "")}`;
  } catch {
    return urlStr.trim().toLowerCase();
  }
}

async function computeNewsletterBlockLocator(position: number, plainText: string): Promise<string> {
  const normalized = plainText.trim().split(/\s+/).filter(Boolean).join(" ");
  const digest = await sha256Hex(normalized);
  return `blk_v1_${String(position).padStart(4, "0")}_${digest.slice(0, 8)}`;
}

function countEffectiveNewsletterWords(blocks: Array<{ block_type: string; plain_text: string }>, fallbackPlain: string): number {
  let effectiveWords = 0;
  for (const b of blocks) {
    if (b.block_type === "image" || b.block_type === "divider") continue;
    const text = b.plain_text;
    const cjkCount = (text.match(CJK_GLOBAL_RE) || []).length;
    const nonCjk = text.replace(CJK_GLOBAL_RE, " ");
    const latinWords = nonCjk.trim().split(/\s+/).filter(Boolean).length;
    effectiveWords += latinWords + Math.ceil(cjkCount / 2);
  }
  if (effectiveWords === 0 && fallbackPlain.trim()) {
    const cjkCount = (fallbackPlain.match(CJK_GLOBAL_RE) || []).length;
    const nonCjk = fallbackPlain.replace(CJK_GLOBAL_RE, " ");
    const latinWords = nonCjk.trim().split(/\s+/).filter(Boolean).length;
    effectiveWords = latinWords + Math.ceil(cjkCount / 2);
  }
  return effectiveWords;
}

interface RawNewsletterBlock {
  block_type: NewsletterContentBlock["block_type"];
  level: number | null;
  plain_text: string;
  media_ref: string | null;
}

function parsePlainTextFallbackToRawBlocks(plainText: string): RawNewsletterBlock[] {
  const normalized = plainText.replace(/\r\n/g, "\n").replace(/\r/g, "\n").trim();
  if (!normalized) return [];

  let chunks = normalized
    .split(/\n{2,}/)
    .map((c) => c.trim())
    .filter(Boolean);
  if (chunks.length <= 1) {
    const singleLines = normalized
      .split(/\n/)
      .map((c) => c.trim())
      .filter(Boolean);
    if (singleLines.length > 1) {
      chunks = singleLines;
    }
  }

  const rawBlocks: RawNewsletterBlock[] = [];
  for (const chunk of chunks) {
    if (chunk.startsWith(">")) {
      const cleaned = cleanNewsletterText(chunk.replace(/^>\s*/gm, ""));
      if (cleaned && !isNoiseNewsletterParagraph(cleaned)) {
        rawBlocks.push({ block_type: "blockquote", level: null, plain_text: cleaned, media_ref: null });
      }
      continue;
    }
    if (/^(?:[-*•])\s+/.test(chunk)) {
      const lines = chunk.split(/\n/).map((l) => l.trim()).filter(Boolean);
      for (const line of lines) {
        const cleaned = cleanNewsletterText(line.replace(/^(?:[-*•])\s+/, ""));
        if (cleaned && !isNoiseNewsletterParagraph(cleaned)) {
          rawBlocks.push({ block_type: "list_item", level: null, plain_text: cleaned, media_ref: null });
        }
      }
      continue;
    }
    const cleaned = cleanNewsletterText(chunk.replace(/\n+/g, " "));
    if (cleaned && !isNoiseNewsletterParagraph(cleaned)) {
      rawBlocks.push({ block_type: "paragraph", level: null, plain_text: cleaned, media_ref: null });
    }
  }
  return rawBlocks;
}

export async function parseNewsletterHtmlToBlocks(
  html: string,
  plainFallback: string = ""
): Promise<NewsletterContentBlock[]> {
  const rawBlocks: RawNewsletterBlock[] = [];
  const seenImageKeys = new Set<string>();

  const trimmedHtml = html.trim();
  if (trimmedHtml) {
    try {
      const wrappedHtml = /<body\b/i.test(trimmedHtml)
        ? trimmedHtml
        : `<!DOCTYPE html><html><body>${trimmedHtml}</body></html>`;
      const { document } = parseHTML(wrappedHtml);
      const root = document.body || document.documentElement;

      if (root) {
        const SKIP_TAGS = new Set([
          "script",
          "style",
          "noscript",
          "template",
          "svg",
          "canvas",
          "iframe",
          "form",
          "input",
          "select",
          "textarea",
          "button",
          "head",
          "meta",
          "link",
          "title",
          "footer",
          "nav",
        ]);

        const BLOCK_TAGS = new Set([
          "p",
          "div",
          "section",
          "article",
          "main",
          "header",
          "center",
          "blockquote",
          "pre",
          "ul",
          "ol",
          "li",
          "figure",
          "table",
          "thead",
          "tbody",
          "tfoot",
          "tr",
          "td",
          "th",
          "h1",
          "h2",
          "h3",
          "h4",
          "h5",
          "h6",
          "hr",
          "dl",
          "dt",
          "dd",
        ]);

        const emitTextParagraphs = (rawText: string, blockType: "paragraph" | "blockquote" | "list_item"): void => {
          const chunks = rawText.split(/\n{2,}/);
          for (const chunk of chunks) {
            const cleaned = cleanNewsletterText(chunk.replace(/\n+/g, " "));
            if (!cleaned || isNoiseNewsletterParagraph(cleaned)) continue;
            const prev = rawBlocks[rawBlocks.length - 1];
            if (prev && prev.block_type === blockType && prev.plain_text === cleaned) continue;
            rawBlocks.push({
              block_type: blockType,
              level: null,
              plain_text: cleaned,
              media_ref: null,
            });
          }
        };

        const emitImage = (img: Element, explicitCaption: string = ""): void => {
          const resolved = resolveEditorialNewsletterImage(img);
          if (!resolved) return;
          const dedupKey = normalizedImageDedupKey(resolved.url);
          if (seenImageKeys.has(dedupKey)) return;
          seenImageKeys.add(dedupKey);
          rawBlocks.push({
            block_type: "image",
            level: null,
            plain_text: explicitCaption ? cleanNewsletterText(explicitCaption).slice(0, 240) : resolved.caption,
            media_ref: resolved.url,
          });
        };

        const collectInlineText = (node: Node): string => {
          if (node.nodeType === 3) return node.nodeValue || "";
          if (node.nodeType !== 1) return "";
          const el = node as Element;
          const tag = el.tagName.toLowerCase();
          if (SKIP_TAGS.has(tag) || isHiddenNewsletterElement(el)) return "";
          if (tag === "br") return "\n";
          let acc = "";
          for (const child of Array.from(el.childNodes)) {
            const piece = collectInlineText(child);
            if (!piece) continue;
            if (acc && !/\s$/.test(acc) && !/^\s/.test(piece) && !/^[,.;:!?)]/.test(piece)) {
              const lastChar = acc[acc.length - 1];
              const firstChar = piece[0];
              if (/[A-Za-z0-9]/.test(lastChar) && /[A-Za-z0-9]/.test(firstChar)) {
                acc += " ";
              }
            }
            acc += piece;
          }
          return acc;
        };

        const hasBlockDescendants = (el: Element): boolean => {
          for (const child of Array.from(el.children)) {
            const t = child.tagName.toLowerCase();
            if (BLOCK_TAGS.has(t)) return true;
            if (hasBlockDescendants(child)) return true;
          }
          return false;
        };

        const walkMixedInlineContainer = (el: Element, textType: "paragraph" | "blockquote" | "list_item"): void => {
          let textBuf = "";
          const flush = (): void => {
            if (textBuf.trim()) {
              emitTextParagraphs(textBuf, textType);
            }
            textBuf = "";
          };

          const visitInline = (node: Node): void => {
            if (node.nodeType === 3) {
              const v = node.nodeValue || "";
              if (v) textBuf += v;
              return;
            }
            if (node.nodeType !== 1) return;
            const childEl = node as Element;
            const tag = childEl.tagName.toLowerCase();
            if (SKIP_TAGS.has(tag) || isHiddenNewsletterElement(childEl)) return;
            if (tag === "br") {
              textBuf += "\n";
              return;
            }
            if (tag === "img") {
              flush();
              emitImage(childEl);
              return;
            }
            if (tag === "hr") {
              flush();
              if (rawBlocks.length > 0 && rawBlocks[rawBlocks.length - 1].block_type !== "divider") {
                rawBlocks.push({ block_type: "divider", level: null, plain_text: "", media_ref: null });
              }
              return;
            }
            for (const grandChild of Array.from(childEl.childNodes)) {
              visitInline(grandChild);
            }
          };

          for (const child of Array.from(el.childNodes)) {
            visitInline(child);
          }
          flush();
        };

        const walkNode = (node: Node): void => {
          if (node.nodeType === 3) {
            const txt = cleanNewsletterText(node.nodeValue || "");
            if (txt && txt.length >= 2 && !isNoiseNewsletterParagraph(txt)) {
              rawBlocks.push({ block_type: "paragraph", level: null, plain_text: txt, media_ref: null });
            }
            return;
          }
          if (node.nodeType !== 1) return;
          const el = node as Element;
          const tag = el.tagName.toLowerCase();
          if (SKIP_TAGS.has(tag) || isHiddenNewsletterElement(el)) return;

          if (/^h[1-6]$/.test(tag)) {
            const level = Math.min(Math.max(Number.parseInt(tag[1], 10) || 2, 1), 6);
            const text = cleanNewsletterText(collectInlineText(el).replace(/\n+/g, " "));
            if (text && !isNoiseNewsletterParagraph(text)) {
              rawBlocks.push({ block_type: "heading", level, plain_text: text, media_ref: null });
            }
            return;
          }

          if (tag === "hr") {
            if (rawBlocks.length > 0 && rawBlocks[rawBlocks.length - 1].block_type !== "divider") {
              rawBlocks.push({ block_type: "divider", level: null, plain_text: "", media_ref: null });
            }
            return;
          }

          if (tag === "pre") {
            const codeEl = el.querySelector("code") || el;
            const codeText = (codeEl.textContent || "").replace(/\r\n/g, "\n").trim();
            if (codeText) {
              rawBlocks.push({ block_type: "code", level: null, plain_text: codeText, media_ref: null });
            }
            return;
          }

          if (tag === "img") {
            emitImage(el);
            return;
          }

          if (tag === "figure") {
            const imgs = Array.from(el.querySelectorAll("img"));
            const figcaption = el.querySelector("figcaption");
            const caption = figcaption ? cleanNewsletterText(collectInlineText(figcaption)) : "";
            if (imgs.length > 0) {
              imgs.forEach((img, idx) => emitImage(img, idx === imgs.length - 1 ? caption : ""));
              return;
            }
            for (const child of Array.from(el.childNodes)) {
              walkNode(child);
            }
            return;
          }

          if (tag === "blockquote") {
            if (!hasBlockDescendants(el)) {
              walkMixedInlineContainer(el, "blockquote");
              return;
            }
            const beforeCount = rawBlocks.length;
            for (const child of Array.from(el.childNodes)) {
              walkNode(child);
            }
            for (let i = beforeCount; i < rawBlocks.length; i += 1) {
              if (rawBlocks[i].block_type === "paragraph") {
                rawBlocks[i].block_type = "blockquote";
              }
            }
            return;
          }

          if (tag === "ul" || tag === "ol") {
            for (const child of Array.from(el.children)) {
              if (child.tagName.toLowerCase() === "li") {
                if (!hasBlockDescendants(child)) {
                  walkMixedInlineContainer(child, "list_item");
                } else {
                  const beforeCount = rawBlocks.length;
                  for (const grandChild of Array.from(child.childNodes)) {
                    walkNode(grandChild);
                  }
                  for (let i = beforeCount; i < rawBlocks.length; i += 1) {
                    if (rawBlocks[i].block_type === "paragraph") {
                      rawBlocks[i].block_type = "list_item";
                    }
                  }
                }
              }
            }
            return;
          }

          if (tag === "p" || !hasBlockDescendants(el)) {
            walkMixedInlineContainer(el, "paragraph");
            return;
          }

          let inlineBuf = "";
          const flushInlineBuf = (): void => {
            if (inlineBuf.trim()) {
              emitTextParagraphs(inlineBuf, "paragraph");
            }
            inlineBuf = "";
          };

          for (const child of Array.from(el.childNodes)) {
            if (child.nodeType === 3) {
              const val = child.nodeValue || "";
              if (val.trim()) inlineBuf += val;
            } else if (child.nodeType === 1) {
              const childEl = child as Element;
              const childTag = childEl.tagName.toLowerCase();
              if (SKIP_TAGS.has(childTag) || isHiddenNewsletterElement(childEl)) continue;
              if (childTag === "br") {
                inlineBuf += "\n";
              } else if (BLOCK_TAGS.has(childTag) || childTag === "img") {
                flushInlineBuf();
                walkNode(childEl);
              } else if (childEl.querySelector("img")) {
                flushInlineBuf();
                walkMixedInlineContainer(childEl, "paragraph");
              } else {
                const txt = collectInlineText(childEl);
                if (txt.trim()) inlineBuf += txt;
              }
            }
          }
          flushInlineBuf();
        };

        for (const child of Array.from(root.childNodes)) {
          walkNode(child);
        }
      }
    } catch {
      // Fall back to plain text below if HTML parsing fails
    }
  }

  let effectiveBlocks = rawBlocks;
  const hasNonImageContent = effectiveBlocks.some((b) => b.block_type !== "image" && b.block_type !== "divider");
  if (!hasNonImageContent && plainFallback.trim()) {
    const fallbackBlocks = parsePlainTextFallbackToRawBlocks(plainFallback);
    if (fallbackBlocks.length > 0) {
      effectiveBlocks = [...effectiveBlocks, ...fallbackBlocks];
    }
  }

  while (effectiveBlocks.length > 0 && effectiveBlocks[0].block_type === "divider") {
    effectiveBlocks.shift();
  }
  while (effectiveBlocks.length > 0 && effectiveBlocks[effectiveBlocks.length - 1].block_type === "divider") {
    effectiveBlocks.pop();
  }

  const finalBlocks: NewsletterContentBlock[] = [];
  for (let i = 0; i < effectiveBlocks.length; i += 1) {
    const raw = effectiveBlocks[i];
    const hashInput = raw.plain_text || raw.media_ref || raw.block_type;
    const locatorId = await computeNewsletterBlockLocator(i, hashInput);
    finalBlocks.push({
      locator_id: locatorId,
      position: i,
      block_type: raw.block_type,
      level: raw.level,
      plain_text: raw.plain_text,
      media_ref: raw.media_ref,
    });
  }

  return finalBlocks;
}

async function buildNormalizedNewsletterItem(params: {
  id: string;
  threadId: string | null;
  title: string;
  senderName: string;
  senderEmail: string;
  listId: string | null;
  receivedAt: string;
  snippetHint?: string;
  html: string;
  plain: string;
  source: "gmail" | "forwarding";
}): Promise<GmailNewsletterItem> {
  const blocks = await parseNewsletterHtmlToBlocks(params.html, params.plain);
  const blockPlainText = blocks
    .filter((b) => b.block_type !== "image" && b.block_type !== "divider" && b.plain_text)
    .map((b) => b.plain_text)
    .join("\n\n");

  const resolvedPlain =
    params.plain.trim() ||
    blockPlainText ||
    (params.html ? stripHtmlTags(params.html) : (params.snippetHint || "").trim());
  const resolvedHtml =
    params.html.trim() ||
    (resolvedPlain
      ? `<article><p>${escapeHtml(resolvedPlain).replace(/\n{2,}/g, "</p><p>")}</p></article>`
      : "");

  const heroImageUrl = blocks.find((b) => b.block_type === "image" && b.media_ref)?.media_ref ?? null;
  const wordCount = countEffectiveNewsletterWords(blocks, resolvedPlain);
  const estimatedReadMinutes = Math.max(1, Math.ceil(wordCount / 225));
  const snippetSource =
    (params.snippetHint || "").trim() ||
    blocks.find((b) => b.block_type === "paragraph" && b.plain_text)?.plain_text ||
    resolvedPlain;
  const snippet = snippetSource.replace(/\s+/g, " ").trim().slice(0, 240);

  return {
    id: params.id,
    thread_id: params.threadId,
    title: params.title,
    sender_name: params.senderName,
    sender_email: params.senderEmail,
    list_id: params.listId,
    received_at: params.receivedAt,
    snippet,
    html_content: resolvedHtml,
    plain_text: resolvedPlain,
    blocks,
    hero_image_url: heroImageUrl,
    word_count: wordCount,
    estimated_read_minutes: estimatedReadMinutes,
    source: params.source,
  };
}

// ============================================================================
// 2b. Fast Matter-Parity Sender Discovery: POST /v1/integrations/gmail/senders
// ============================================================================

export async function handleGmailSenders(request: Request, env: IntegrationsEnv): Promise<Response> {
  const parsed = await safeOptionalJsonBody<{
    access_token?: string;
    refresh_token?: string;
    max_messages?: number;
    query?: string;
  }>(request);
  if (!parsed.ok) return parsed.response;

  const body = parsed.data;
  const rawAccessToken = body.access_token || request.headers.get("X-Gmail-Access-Token") || "";
  const rawRefreshToken = body.refresh_token || request.headers.get("X-Gmail-Refresh-Token") || "";

  const authInit = await initGmailAuthSession(rawAccessToken, rawRefreshToken, env);
  if (!authInit.ok) return authInit.response;
  const session = authInit.session;

  const maxScan = Math.min(
    Math.max(Math.floor(Number(body.max_messages) || GMAIL_SENDERS_MAX_SCAN), 1),
    GMAIL_SENDERS_MAX_SCAN
  );
  const query = (body.query || "").trim() || BROAD_GMAIL_NEWSLETTER_QUERY;
  const baseUrl = normalizeBaseUrl(env.GMAIL_API_BASE_URL, DEFAULT_GMAIL_API_BASE);

  try {
    const listUrl = `${baseUrl}/users/me/messages?q=${encodeURIComponent(query)}&maxResults=${GMAIL_SENDERS_LIST_LIMIT}`;
    const { response: listResp, refreshError } = await session.fetchAuthed(listUrl);
    if (refreshError) return refreshError;

    if (listResp.status === 401 || listResp.status === 403) {
      return jsonResponse(
        { ok: false, code: "GMAIL_UNAUTHORIZED", message: "Gmail access token is expired or unauthorized." },
        401
      );
    }
    if (listResp.status === 429) {
      const retryAfter = parseRetryAfterHeader(listResp);
      return jsonResponse(
        { ok: false, code: "GMAIL_RATE_LIMITED", message: "Gmail API rate limit exceeded.", retry_after: retryAfter },
        429,
        { "Retry-After": retryAfter }
      );
    }
    if (!listResp.ok) {
      const errText = await listResp.text();
      return jsonResponse(
        { ok: false, code: "GMAIL_UPSTREAM_ERROR", message: `Gmail API HTTP ${listResp.status}: ${errText.slice(0, 200)}` },
        502
      );
    }

    const listData = (await listResp.json()) as {
      messages?: Array<{ id?: string; threadId?: string }>;
    };
    const messageRefs = (listData.messages || [])
      .filter((m): m is { id: string; threadId?: string } => Boolean(m.id))
      .slice(0, maxScan);

    const metadataQuery =
      "format=metadata&metadataHeaders=From&metadataHeaders=List-Id&metadataHeaders=List-Unsubscribe&metadataHeaders=Subject&metadataHeaders=Date";

    interface SenderAccumulator {
      sender_email: string;
      sender_name: string;
      domain: string;
      issue_count: number;
      latest_subject: string;
      latest_received_at: string;
      latest_received_ms: number;
      has_list_header: boolean;
      has_explicit_name: boolean;
    }

    const grouped = new Map<string, SenderAccumulator>();
    let totalScanned = 0;

    for (let i = 0; i < messageRefs.length; i += GMAIL_SENDERS_BATCH_SIZE) {
      const batch = messageRefs.slice(i, i + GMAIL_SENDERS_BATCH_SIZE);
      const batchResults = await Promise.all(
        batch.map(async (ref) => {
          const metaUrl = `${baseUrl}/users/me/messages/${encodeURIComponent(ref.id)}?${metadataQuery}`;
          try {
            const { response: msgResp } = await session.fetchAuthed(metaUrl);
            if (!msgResp.ok) return null;
            return (await msgResp.json()) as GmailMessageResponse;
          } catch {
            return null;
          }
        })
      );

      for (const msg of batchResults) {
        if (!msg) continue;
        totalScanned += 1;
        const headersMap = new Map<string, string>();
        for (const h of msg.payload?.headers || []) {
          if (h.name && h.value) {
            headersMap.set(h.name.toLowerCase(), h.value.trim());
          }
        }

        const parsedFrom = parseFromHeaderDetailed(headersMap.get("from") || "");
        const senderEmail = parsedFrom.senderEmail.trim().toLowerCase();
        if (!senderEmail || !senderEmail.includes("@")) continue;

        const cleanName = deriveCleanSenderDisplayName(parsedFrom);
        const domain = parsedFrom.domain || senderEmail.split("@")[1] || "";
        const subject = decodeMimeEncodedWords(headersMap.get("subject") || "").trim() || "(Untitled Newsletter)";
        const ts = resolveMessageTimestamp(msg.internalDate, headersMap.get("date"));
        const hasListHeader = Boolean(headersMap.get("list-id") || headersMap.get("list-unsubscribe"));

        const existing = grouped.get(senderEmail);
        if (!existing) {
          grouped.set(senderEmail, {
            sender_email: senderEmail,
            sender_name: cleanName,
            domain,
            issue_count: 1,
            latest_subject: subject,
            latest_received_at: ts.iso,
            latest_received_ms: ts.ms,
            has_list_header: hasListHeader,
            has_explicit_name: parsedFrom.hasExplicitName,
          });
        } else {
          existing.issue_count += 1;
          existing.has_list_header = existing.has_list_header || hasListHeader;
          if (parsedFrom.hasExplicitName && !existing.has_explicit_name) {
            existing.sender_name = cleanName;
            existing.has_explicit_name = true;
          }
          if (ts.ms >= existing.latest_received_ms) {
            existing.latest_received_ms = ts.ms;
            existing.latest_received_at = ts.iso;
            existing.latest_subject = subject;
          }
        }
      }
    }

    const senders: GmailSenderSummary[] = Array.from(grouped.values())
      .map((entry) => ({
        sender_email: entry.sender_email,
        sender_name: entry.sender_name,
        domain: entry.domain,
        issue_count: entry.issue_count,
        latest_subject: entry.latest_subject,
        latest_received_at: entry.latest_received_at,
        has_list_header: entry.has_list_header,
      }))
      .sort(
        (a, b) =>
          a.sender_name.localeCompare(b.sender_name, "en", { sensitivity: "base" }) ||
          a.sender_email.localeCompare(b.sender_email)
      );

    return jsonResponse({
      ok: true,
      total_scanned: totalScanned,
      senders,
      ...session.refreshFields(),
    });
  } catch (err) {
    return jsonResponse(
      { ok: false, code: "GMAIL_UPSTREAM_ERROR", message: err instanceof Error ? err.message : String(err) },
      502
    );
  }
}

// ============================================================================
// 2c. Followed-Sender Targeted Sync: POST /v1/integrations/gmail/sync
// ============================================================================

function buildFollowedSendersGmailQuery(rawFollowed: unknown): string | null {
  if (!Array.isArray(rawFollowed)) return null;
  const cleanedTerms: string[] = [];
  const seen = new Set<string>();
  let totalChars = 0;

  for (const raw of rawFollowed) {
    if (typeof raw !== "string") continue;
    const normalized = raw.trim().toLowerCase().replace(/^@+/, "");
    if (!normalized || normalized.length < 3 || normalized.length > 254) continue;
    if (!/^[a-z0-9._%+-]+(?:@[a-z0-9.-]+)?$/.test(normalized)) continue;
    if (!normalized.includes("@") && !normalized.includes(".")) continue;
    if (seen.has(normalized)) continue;
    // Keep Gmail query well under URL length limits
    if (totalChars + normalized.length + 4 > 1400) break;
    seen.add(normalized);
    cleanedTerms.push(normalized);
    totalChars += normalized.length + 4;
  }

  if (cleanedTerms.length === 0) return null;
  return `from:(${cleanedTerms.join(" OR ")})`;
}

export async function handleGmailSync(request: Request, env: IntegrationsEnv): Promise<Response> {
  const parsed = await safeOptionalJsonBody<{
    access_token?: string;
    refresh_token?: string;
    followed_senders?: string[];
    max_results?: number;
    query?: string;
  }>(request);
  if (!parsed.ok) return parsed.response;

  const body = parsed.data;
  const rawAccessToken = body.access_token || request.headers.get("X-Gmail-Access-Token") || "";
  const rawRefreshToken = body.refresh_token || request.headers.get("X-Gmail-Refresh-Token") || "";

  const authInit = await initGmailAuthSession(rawAccessToken, rawRefreshToken, env);
  if (!authInit.ok) return authInit.response;
  const session = authInit.session;

  const maxResults = Math.min(
    Math.max(Math.floor(Number(body.max_results) || GMAIL_SYNC_DEFAULT_MAX_RESULTS), 1),
    GMAIL_SYNC_MAX_RESULTS
  );

  const followedFilter = buildFollowedSendersGmailQuery(body.followed_senders);
  const customQuery = (body.query || "").trim();
  const query = followedFilter
    ? customQuery
      ? `${followedFilter} (${customQuery})`
      : followedFilter
    : customQuery || DEFAULT_GMAIL_SYNC_QUERY;

  const baseUrl = normalizeBaseUrl(env.GMAIL_API_BASE_URL, DEFAULT_GMAIL_API_BASE);

  try {
    const listUrl = `${baseUrl}/users/me/messages?q=${encodeURIComponent(query)}&maxResults=${maxResults}`;
    const { response: listResp, refreshError } = await session.fetchAuthed(listUrl);
    if (refreshError) return refreshError;

    if (listResp.status === 401 || listResp.status === 403) {
      return jsonResponse(
        { ok: false, code: "GMAIL_UNAUTHORIZED", message: "Gmail access token is expired or unauthorized." },
        401
      );
    }
    if (listResp.status === 429) {
      const retryAfter = parseRetryAfterHeader(listResp);
      return jsonResponse(
        { ok: false, code: "GMAIL_RATE_LIMITED", message: "Gmail API rate limit exceeded.", retry_after: retryAfter },
        429,
        { "Retry-After": retryAfter }
      );
    }
    if (!listResp.ok) {
      const errText = await listResp.text();
      return jsonResponse(
        { ok: false, code: "GMAIL_UPSTREAM_ERROR", message: `Gmail API HTTP ${listResp.status}: ${errText.slice(0, 200)}` },
        502
      );
    }

    const listData = (await listResp.json()) as {
      messages?: Array<{ id?: string; threadId?: string }>;
      resultSizeEstimate?: number;
    };
    const messageRefs = (listData.messages || [])
      .filter((m): m is { id: string; threadId?: string } => Boolean(m.id))
      .slice(0, maxResults);

    const items: GmailNewsletterItem[] = [];
    for (let i = 0; i < messageRefs.length; i += GMAIL_SYNC_BATCH_SIZE) {
      const batch = messageRefs.slice(i, i + GMAIL_SYNC_BATCH_SIZE);
      const batchItems = await Promise.all(
        batch.map(async (ref): Promise<GmailNewsletterItem | null> => {
          const msgUrl = `${baseUrl}/users/me/messages/${encodeURIComponent(ref.id)}?format=full`;
          try {
            const { response: msgResp } = await session.fetchAuthed(msgUrl);
            if (!msgResp.ok) return null;
            const msg = (await msgResp.json()) as GmailMessageResponse;
            const headersMap = new Map<string, string>();
            for (const h of msg.payload?.headers || []) {
              if (h.name && h.value) {
                headersMap.set(h.name.toLowerCase(), h.value.trim());
              }
            }

            const title = decodeMimeEncodedWords(headersMap.get("subject") || "").trim() || "(Untitled Newsletter)";
            const { senderName, senderEmail } = parseFromHeader(headersMap.get("from") || "");
            const listId = headersMap.get("list-id") || null;
            const receivedAt = resolveMessageTimestamp(msg.internalDate, headersMap.get("date")).iso;
            const { html, plain } = extractGmailBodies(msg.payload);

            return buildNormalizedNewsletterItem({
              id: msg.id || ref.id,
              threadId: msg.threadId || ref.threadId || null,
              title,
              senderName,
              senderEmail,
              listId,
              receivedAt,
              snippetHint: msg.snippet,
              html,
              plain,
              source: "gmail",
            });
          } catch {
            return null;
          }
        })
      );

      for (const item of batchItems) {
        if (item) items.push(item);
      }
    }

    return jsonResponse({
      ok: true,
      synced_count: items.length,
      query,
      items,
      ...session.refreshFields(),
    });
  } catch (err) {
    return jsonResponse(
      { ok: false, code: "GMAIL_UPSTREAM_ERROR", message: err instanceof Error ? err.message : String(err) },
      502
    );
  }
}

// ============================================================================
// 2d. Cloudflare Email Routing Inbound Forwarding + GET /v1/integrations/forwarding/inbox
// ============================================================================

const FORWARDING_TOKEN_RE = /^[a-z0-9][a-z0-9_-]{2,63}$/;

export function extractForwardingTokenFromRecipientAddress(rawTo: string): string | null {
  const trimmed = rawTo.trim();
  if (!trimmed) return null;
  const angleMatch = /<([^>]+)>/.exec(trimmed);
  const address = (angleMatch ? angleMatch[1] : trimmed).trim().toLowerCase();
  const atIndex = address.indexOf("@");
  if (atIndex <= 0) return null;
  const localPart = address.slice(0, atIndex).split("+")[0];
  if (!localPart.startsWith("reader-")) return null;
  const token = localPart.slice("reader-".length);
  return FORWARDING_TOKEN_RE.test(token) ? token : null;
}

export function normalizeForwardingInboxToken(rawInput: string): string | null {
  const trimmed = rawInput.trim();
  if (!trimmed) return null;
  const angleMatch = /<([^>]+)>/.exec(trimmed);
  let candidate = (angleMatch ? angleMatch[1] : trimmed).trim().toLowerCase();
  const atIndex = candidate.indexOf("@");
  if (atIndex > 0) {
    candidate = candidate.slice(0, atIndex);
  }
  candidate = candidate.split("+")[0];
  if (candidate.startsWith("reader-")) {
    candidate = candidate.slice("reader-".length);
  }
  return FORWARDING_TOKEN_RE.test(candidate) ? candidate : null;
}

async function readInboundRawBytes(
  raw: InboundEmailMessage["raw"],
  maxBytes: number = MAX_INBOUND_EMAIL_BYTES
): Promise<Uint8Array> {
  if (typeof raw === "string") {
    return new TextEncoder().encode(raw).slice(0, maxBytes);
  }
  if (raw instanceof Uint8Array) {
    return raw.byteLength > maxBytes ? raw.subarray(0, maxBytes) : raw;
  }
  if (raw instanceof ArrayBuffer) {
    const view = new Uint8Array(raw);
    return view.byteLength > maxBytes ? view.subarray(0, maxBytes) : view;
  }
  if (raw && typeof (raw as ReadableStream<Uint8Array>).getReader === "function") {
    const reader = (raw as ReadableStream<Uint8Array>).getReader();
    const chunks: Uint8Array[] = [];
    let total = 0;
    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        if (!value || value.byteLength === 0) continue;
        const remaining = maxBytes - total;
        if (remaining <= 0) break;
        const slice = value.byteLength > remaining ? value.subarray(0, remaining) : value;
        chunks.push(slice);
        total += slice.byteLength;
      }
    } finally {
      reader.releaseLock();
    }
    const merged = new Uint8Array(total);
    let offset = 0;
    for (const chunk of chunks) {
      merged.set(chunk, offset);
      offset += chunk.byteLength;
    }
    return merged;
  }
  return new Uint8Array(0);
}

function parseMimeHeadersAndBody(rawAscii: string): { headers: Map<string, string>; body: string } {
  let sepIndex = rawAscii.indexOf("\r\n\r\n");
  let sepLen = 4;
  const lfSepIndex = rawAscii.indexOf("\n\n");
  if (lfSepIndex !== -1 && (sepIndex === -1 || lfSepIndex < sepIndex)) {
    sepIndex = lfSepIndex;
    sepLen = 2;
  }

  const headerSection = sepIndex >= 0 ? rawAscii.slice(0, sepIndex) : rawAscii;
  const body = sepIndex >= 0 ? rawAscii.slice(sepIndex + sepLen) : "";
  const unfolded = headerSection.replace(/\r?\n[ \t]+/g, " ");
  const headers = new Map<string, string>();
  for (const line of unfolded.split(/\r?\n/)) {
    const colon = line.indexOf(":");
    if (colon <= 0) continue;
    const name = line.slice(0, colon).trim().toLowerCase();
    const value = line.slice(colon + 1).trim();
    if (name && !headers.has(name)) {
      headers.set(name, value);
    }
  }
  return { headers, body };
}

function parseContentTypeParams(contentTypeHeader: string): {
  mimeType: string;
  boundary: string | null;
  charset: string;
} {
  const parts = contentTypeHeader.split(";").map((p) => p.trim());
  const mimeType = (parts[0] || "text/plain").toLowerCase();
  let boundary: string | null = null;
  let charset = "utf-8";

  for (const param of parts.slice(1)) {
    const eq = param.indexOf("=");
    if (eq <= 0) continue;
    const key = param.slice(0, eq).trim().toLowerCase();
    const val = param.slice(eq + 1).trim().replace(/^["']|["']$/g, "");
    if (key === "boundary" && val) {
      boundary = val;
    } else if (key === "charset" && val) {
      charset = val;
    }
  }
  return { mimeType, boundary, charset };
}

function decodeMimePartPayload(bodyAscii: string, transferEncoding: string, charset: string): string {
  const enc = transferEncoding.trim().toLowerCase();
  if (enc === "base64") {
    return decodeCharsetBytes(decodeBase64ToBytes(bodyAscii), charset);
  }
  if (enc === "quoted-printable") {
    return decodeCharsetBytes(decodeQuotedPrintableToBytes(bodyAscii, false), charset);
  }
  // Convert raw binary-string chars back to bytes before UTF-8 decoding
  const bytes = new Uint8Array(bodyAscii.length);
  for (let i = 0; i < bodyAscii.length; i += 1) {
    bytes[i] = bodyAscii.charCodeAt(i) & 0xff;
  }
  return decodeCharsetBytes(bytes, charset);
}

function parseRawMimeEmail(rawBytes: Uint8Array): {
  headers: Map<string, string>;
  html: string;
  plain: string;
} {
  // Decode raw bytes as ISO-8859-1 (1:1 byte-to-char mapping) to split MIME boundaries without corrupting bytes
  let rawBinaryStr = "";
  const chunkSize = 0x8000;
  for (let i = 0; i < rawBytes.length; i += chunkSize) {
    const slice = rawBytes.subarray(i, i + chunkSize);
    rawBinaryStr += String.fromCharCode(...slice);
  }

  const root = parseMimeHeadersAndBody(rawBinaryStr);
  let html = "";
  let plain = "";

  const walkPart = (partHeaders: Map<string, string>, partBody: string, depth: number): void => {
    if (depth > 8) return;
    const disposition = (partHeaders.get("content-disposition") || "").toLowerCase();
    if (disposition.startsWith("attachment")) return;

    const ct = parseContentTypeParams(partHeaders.get("content-type") || "text/plain; charset=utf-8");
    const transferEncoding = partHeaders.get("content-transfer-encoding") || "7bit";

    if (ct.mimeType.startsWith("multipart/") && ct.boundary) {
      const marker = `--${ct.boundary}`;
      const segments = partBody.split(marker);
      for (let i = 1; i < segments.length; i += 1) {
        const segment = segments[i];
        if (!segment || segment.startsWith("--")) break;
        const trimmedSegment = segment.replace(/^\r?\n/, "").replace(/\r?\n$/, "");
        if (!trimmedSegment) continue;
        const child = parseMimeHeadersAndBody(trimmedSegment);
        walkPart(child.headers, child.body, depth + 1);
      }
      return;
    }

    if (ct.mimeType === "text/html" && !html) {
      html = decodeMimePartPayload(partBody, transferEncoding, ct.charset);
    } else if (ct.mimeType === "text/plain" && !plain) {
      plain = decodeMimePartPayload(partBody, transferEncoding, ct.charset);
    }
  };

  walkPart(root.headers, root.body, 0);
  return { headers: root.headers, html, plain };
}

function cleanForwardedSubject(rawSubject: string): string {
  const decoded = decodeMimeEncodedWords(rawSubject).trim();
  if (!decoded) return "(Untitled Forwarded Newsletter)";
  const stripped = decoded.replace(/^(?:(?:fwd?|转发)\s*[:：]\s*)+/i, "").trim();
  return stripped || decoded;
}

export async function handleInboundForwardedEmail(
  message: InboundEmailMessage,
  env: IntegrationsEnv,
  _ctx?: ExecutionContext
): Promise<{
  stored: boolean;
  key?: string;
  token?: string;
  item?: GmailNewsletterItem;
  rejectedReason?: string;
}> {
  const token = extractForwardingTokenFromRecipientAddress(message.to || "");
  if (!token) {
    message.setReject("Unknown ReaderPod forwarding address.");
    return { stored: false, rejectedReason: "INVALID_RECIPIENT" };
  }

  if (!env.CONTENT_BUCKET) {
    message.setReject("ReaderPod forwarding inbox storage is temporarily unavailable.");
    return { stored: false, rejectedReason: "STORAGE_UNCONFIGURED" };
  }

  const rawBytes = await readInboundRawBytes(message.raw);
  const parsedMime = parseRawMimeEmail(rawBytes);

  const getHeader = (name: string): string => {
    const fromCf = message.headers?.get(name);
    if (fromCf && fromCf.trim()) return fromCf.trim();
    return parsedMime.headers.get(name.toLowerCase()) || "";
  };

  const fromHeader = getHeader("from") || message.from || "";
  const { senderName, senderEmail } = parseFromHeader(fromHeader);
  const title = cleanForwardedSubject(getHeader("subject"));
  const listId = getHeader("list-id") || null;
  const messageId = getHeader("message-id") || null;
  const ts = resolveMessageTimestamp(undefined, getHeader("date"));
  const id = `fwd_${randomHex(8)}`;

  const item = await buildNormalizedNewsletterItem({
    id,
    threadId: messageId,
    title,
    senderName,
    senderEmail: senderEmail || (message.from || "").trim().toLowerCase(),
    listId,
    receivedAt: ts.iso,
    html: parsedMime.html,
    plain: parsedMime.plain,
    source: "forwarding",
  });

  const key = `${FORWARDING_R2_PREFIX}/${token}/${String(ts.ms).padStart(13, "0")}-${id}.json`;
  await env.CONTENT_BUCKET.put(key, JSON.stringify(item));

  return { stored: true, key, token, item };
}

async function readR2Json<T>(bucket: R2Bucket, key: string): Promise<T | null> {
  const obj = (await bucket.get(key)) as R2ObjectLike | null;
  if (!obj) return null;
  try {
    if (typeof obj.text === "function") {
      return JSON.parse(await obj.text()) as T;
    }
    if (typeof obj.json === "function") {
      return await obj.json<T>();
    }
    return null;
  } catch {
    return null;
  }
}

export async function handleForwardingInbox(request: Request, env: IntegrationsEnv): Promise<Response> {
  if (!env.CONTENT_BUCKET) {
    return jsonResponse({ ok: false, code: "STORAGE_UNCONFIGURED", message: "R2 CONTENT_BUCKET is not bound." }, 503);
  }

  const reqUrl = new URL(request.url);
  const rawToken = reqUrl.searchParams.get("token") || reqUrl.searchParams.get("address") || "";
  const token = normalizeForwardingInboxToken(rawToken);
  if (!token) {
    return jsonResponse(
      { ok: false, code: "INVALID_FORWARDING_TOKEN", message: "A valid ReaderPod forwarding token is required." },
      400
    );
  }

  const limit = Math.min(Math.max(Math.floor(Number(reqUrl.searchParams.get("limit")) || 25), 1), 50);
  const prefix = `${FORWARDING_R2_PREFIX}/${token}/`;
  const bucketWithList = env.CONTENT_BUCKET as R2BucketWithList;

  const allKeys: string[] = [];
  if (typeof bucketWithList.list === "function") {
    let cursor: string | undefined;
    for (let page = 0; page < 3; page += 1) {
      const listed = await bucketWithList.list({ prefix, limit: 1000, cursor });
      for (const obj of listed.objects || []) {
        if (obj?.key && obj.key.endsWith(".json")) {
          allKeys.push(obj.key);
        }
      }
      if (!listed.truncated || !listed.cursor) break;
      cursor = listed.cursor;
    }
  }

  // Keys are `<13-digit-timestamp>-<id>.json`, so reverse lexicographical order is newest-first
  const targetKeys = allKeys.sort((a, b) => b.localeCompare(a)).slice(0, limit);
  const loaded = await Promise.all(
    targetKeys.map((key) => readR2Json<GmailNewsletterItem>(env.CONTENT_BUCKET!, key))
  );

  const items = loaded
    .filter((item): item is GmailNewsletterItem => Boolean(item && typeof item === "object" && typeof item.id === "string"))
    .sort((a, b) => Date.parse(b.received_at || "") - Date.parse(a.received_at || ""));

  return jsonResponse({
    ok: true,
    token,
    forwarding_address: `reader-${token}@${FORWARDING_DOMAIN}`,
    count: items.length,
    items,
  });
}

// ============================================================================
// 3. Notion Sync: POST /v1/integrations/sync/notion
// ============================================================================

export function extractNotionDatabaseId(raw: string): string {
  const trimmed = raw.trim();
  if (!trimmed) return "";

  // Strip query parameters (e.g. ?v=<32hex-view-id>) and fragments first so view IDs are never matched
  let candidate = trimmed;
  const isHttpUrl = /^https?:\/\//i.test(candidate);
  if (isHttpUrl) {
    try {
      const parsed = new URL(candidate);
      candidate = parsed.pathname;
    } catch {
      candidate = candidate.split(/[?#]/, 1)[0] || "";
    }
  } else {
    candidate = candidate.split(/[?#]/, 1)[0] || "";
  }

  try {
    candidate = decodeURIComponent(candidate);
  } catch {
    // Preserve raw candidate when percent-encoding is malformed
  }
  candidate = candidate.replace(/\/+$/, "").trim();

  // Match canonical hyphenated UUID (8-4-4-4-12); prefer last match in path segment
  const hyphenatedMatches = Array.from(
    candidate.matchAll(
      /(?:^|[^0-9a-fA-F])([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})(?=$|[^0-9a-fA-F])/g
    ),
    (m) => m[1]
  );
  if (hyphenatedMatches.length > 0) {
    return hyphenatedMatches[hyphenatedMatches.length - 1].toLowerCase();
  }

  // Match contiguous 32-hex Notion ID (e.g. /Reading-List-83a1b2c3d4e54f67890123456789abcd)
  const hex32Matches = Array.from(
    candidate.matchAll(/(?:^|[^0-9a-fA-F])([0-9a-fA-F]{32})(?=$|[^0-9a-fA-F])/g),
    (m) => m[1]
  );
  if (hex32Matches.length > 0) {
    const hex = hex32Matches[hex32Matches.length - 1].toLowerCase();
    return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
  }

  // Reject full URLs that do not contain a 32-hex Notion database UUID
  if (isHttpUrl) {
    return "";
  }
  return candidate;
}

interface NotionArticlePayload {
  title?: string;
  url?: string;
  author?: string;
  summary?: string;
  highlights?: Array<string | { text?: string; note?: string }>;
  notes?: Array<string | { text?: string; body?: string; note?: string }>;
  tags?: string[];
  published_at?: string;
}

export async function handleNotionSync(request: Request, env: IntegrationsEnv): Promise<Response> {
  const parsed = await safeJsonBody<
    NotionArticlePayload & {
      api_key?: string;
      token?: string;
      notion_token?: string;
      database_id?: string;
      parent_database_id?: string;
      article?: NotionArticlePayload;
    }
  >(request);
  if (!parsed.ok) return parsed.response;

  const body = parsed.data;
  const apiKey = (body.api_key || body.token || body.notion_token || "").trim();
  if (!apiKey) {
    return jsonResponse(
      { ok: false, code: "NOTION_TOKEN_REQUIRED", message: "Notion integration api_key is required." },
      401
    );
  }

  const databaseId = extractNotionDatabaseId(body.database_id || body.parent_database_id || "");
  if (!databaseId) {
    return jsonResponse(
      { ok: false, code: "INVALID_REQUEST", message: "A valid Notion database_id or Notion database URL is required." },
      400
    );
  }

  const article = body.article && typeof body.article === "object" ? body.article : body;
  const title = (article.title || "").trim();
  if (!title) {
    return jsonResponse({ ok: false, code: "INVALID_REQUEST", message: "Article title is required." }, 400);
  }

  const children: Array<Record<string, unknown>> = [];
  const metaParts: string[] = [];
  if (article.author?.trim()) metaParts.push(`Author: ${article.author.trim()}`);
  if (article.url?.trim()) metaParts.push(`Source: ${article.url.trim()}`);
  if (Array.isArray(article.tags) && article.tags.length > 0) {
    metaParts.push(`Tags: ${article.tags.map((t) => String(t).trim()).filter(Boolean).join(", ")}`);
  }

  if (metaParts.length > 0) {
    children.push({
      object: "block",
      type: "paragraph",
      paragraph: {
        rich_text: [{ type: "text", text: { content: metaParts.join(" | ").slice(0, 1900) } }],
      },
    });
  }

  if (article.summary?.trim()) {
    children.push({
      object: "block",
      type: "heading_2",
      heading_2: {
        rich_text: [{ type: "text", text: { content: "Summary" } }],
      },
    });
    children.push({
      object: "block",
      type: "paragraph",
      paragraph: {
        rich_text: [{ type: "text", text: { content: article.summary.trim().slice(0, 1900) } }],
      },
    });
  }

  const highlights = Array.isArray(article.highlights) ? article.highlights : [];
  if (highlights.length > 0 && children.length < 99) {
    children.push({
      object: "block",
      type: "heading_2",
      heading_2: {
        rich_text: [{ type: "text", text: { content: "Highlights" } }],
      },
    });
    for (const h of highlights.slice(0, 50)) {
      if (children.length >= 100) break;
      const text = typeof h === "string" ? h.trim() : (h?.text || "").trim();
      const note = typeof h === "string" ? "" : (h?.note || "").trim();
      if (!text) continue;
      children.push({
        object: "block",
        type: "quote",
        quote: {
          rich_text: [{ type: "text", text: { content: text.slice(0, 1900) } }],
        },
      });
      if (note && children.length < 100) {
        children.push({
          object: "block",
          type: "paragraph",
          paragraph: {
            rich_text: [{ type: "text", text: { content: `Note: ${note}`.slice(0, 1900) } }],
          },
        });
      }
    }
  }

  const rawNotes: Array<string | { text?: string; body?: string; note?: string }> = [];
  if (Array.isArray(article.notes)) {
    rawNotes.push(...article.notes);
  }
  if (article !== body && Array.isArray(body.notes)) {
    rawNotes.push(...body.notes);
  }
  const normalizedNotes = rawNotes
    .map((entry) => {
      if (typeof entry === "string") return entry.trim();
      if (entry && typeof entry === "object") {
        return String(entry.text || entry.body || entry.note || "").trim();
      }
      return "";
    })
    .filter(Boolean)
    .slice(0, 50);

  if (normalizedNotes.length > 0 && children.length < 99) {
    children.push({
      object: "block",
      type: "heading_2",
      heading_2: {
        rich_text: [{ type: "text", text: { content: "Notes" } }],
      },
    });
    for (const noteText of normalizedNotes) {
      if (children.length >= 100) break;
      children.push({
        object: "block",
        type: "callout",
        callout: {
          rich_text: [{ type: "text", text: { content: noteText.slice(0, 1900) } }],
          icon: { type: "emoji", emoji: "📝" },
        },
      });
    }
  }

  const notionBaseUrl = normalizeBaseUrl(env.NOTION_API_BASE_URL, DEFAULT_NOTION_API_BASE);
  try {
    const titlePropertyKey = await discoverNotionTitleProperty(notionBaseUrl, databaseId, apiKey);
    const notionResp = await fetch(`${notionBaseUrl}/v1/pages`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${apiKey}`,
        "Notion-Version": NOTION_API_VERSION,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        parent: { database_id: databaseId },
        properties: {
          [titlePropertyKey]: {
            title: [{ text: { content: title.slice(0, 200) } }],
          },
        },
        children,
      }),
    });

    if (notionResp.status === 401 || notionResp.status === 403) {
      return jsonResponse(
        { ok: false, code: "NOTION_UNAUTHORIZED", message: "Notion rejected the integration token." },
        401
      );
    }
    if (notionResp.status === 429) {
      const retryAfter = parseRetryAfterHeader(notionResp);
      return jsonResponse(
        { ok: false, code: "NOTION_RATE_LIMITED", message: "Notion API rate limit exceeded.", retry_after: retryAfter },
        429,
        { "Retry-After": retryAfter }
      );
    }
    if (!notionResp.ok) {
      const errText = await notionResp.text();
      return jsonResponse(
        {
          ok: false,
          code: "NOTION_UPSTREAM_ERROR",
          message: `Notion API HTTP ${notionResp.status}: ${errText.slice(0, 240)}`,
        },
        notionResp.status >= 400 && notionResp.status < 500 ? notionResp.status : 502
      );
    }

    const notionData = (await notionResp.json()) as { id?: string; url?: string };
    return jsonResponse({
      ok: true,
      provider: "notion",
      page_id: notionData.id || null,
      url: notionData.url || null,
      blocks_synced: children.length,
    });
  } catch (err) {
    return jsonResponse(
      { ok: false, code: "NOTION_UPSTREAM_ERROR", message: err instanceof Error ? err.message : String(err) },
      502
    );
  }
}

interface NotionRichTextPart {
  plain_text?: string;
  text?: { content?: string };
}

interface NotionPropertyValue {
  type?: string;
  title?: NotionRichTextPart[];
  rich_text?: NotionRichTextPart[];
  url?: string | null;
  multi_select?: Array<{ name?: string }>;
}

interface NotionPageObject {
  id?: string;
  url?: string;
  created_time?: string;
  last_edited_time?: string;
  properties?: Record<string, NotionPropertyValue>;
}

function extractNotionRichText(parts: NotionRichTextPart[] | undefined): string {
  if (!Array.isArray(parts)) return "";
  return parts
    .map((p) => (typeof p.plain_text === "string" ? p.plain_text : p.text?.content || ""))
    .join("")
    .trim();
}

async function discoverNotionTitleProperty(
  notionBaseUrl: string,
  databaseId: string,
  apiKey: string
): Promise<string> {
  try {
    const dbResp = await fetch(`${notionBaseUrl}/v1/databases/${encodeURIComponent(databaseId)}`, {
      method: "GET",
      headers: {
        Authorization: `Bearer ${apiKey}`,
        "Notion-Version": NOTION_API_VERSION,
        Accept: "application/json",
      },
    });
    if (!dbResp.ok) return "Name";
    const dbData = (await dbResp.json()) as {
      properties?: Record<string, { type?: string }>;
    };
    if (dbData.properties && typeof dbData.properties === "object") {
      for (const [key, prop] of Object.entries(dbData.properties)) {
        if (prop && prop.type === "title") {
          return key;
        }
      }
    }
  } catch {
    // Fallback to default "Name" property
  }
  return "Name";
}

export async function handleNotionImport(request: Request, env: IntegrationsEnv): Promise<Response> {
  const parsed = await safeJsonBody<{
    api_key?: string;
    token?: string;
    notion_token?: string;
    database_id?: string;
    parent_database_id?: string;
    page_size?: number;
    start_cursor?: string;
  }>(request);
  if (!parsed.ok) return parsed.response;

  const body = parsed.data;
  const apiKey = (body.api_key || body.token || body.notion_token || "").trim();
  if (!apiKey) {
    return jsonResponse(
      { ok: false, code: "NOTION_TOKEN_REQUIRED", message: "Notion integration api_key is required." },
      401
    );
  }

  const databaseId = extractNotionDatabaseId(body.database_id || body.parent_database_id || "");
  if (!databaseId) {
    return jsonResponse(
      { ok: false, code: "INVALID_REQUEST", message: "A valid Notion database_id or Notion database URL is required." },
      400
    );
  }

  const pageSize = Math.min(Math.max(Math.floor(Number(body.page_size) || 10), 1), 100);
  const startCursor = typeof body.start_cursor === "string" ? body.start_cursor.trim() : "";
  const queryPayload: Record<string, unknown> = { page_size: pageSize };
  if (startCursor) {
    queryPayload.start_cursor = startCursor;
  }
  const notionBaseUrl = normalizeBaseUrl(env.NOTION_API_BASE_URL, DEFAULT_NOTION_API_BASE);

  try {
    const queryResp = await fetch(`${notionBaseUrl}/v1/databases/${encodeURIComponent(databaseId)}/query`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${apiKey}`,
        "Notion-Version": NOTION_API_VERSION,
        "Content-Type": "application/json",
        Accept: "application/json",
      },
      body: JSON.stringify(queryPayload),
    });

    if (queryResp.status === 401 || queryResp.status === 403) {
      return jsonResponse(
        { ok: false, code: "NOTION_UNAUTHORIZED", message: "Notion rejected the integration token." },
        401
      );
    }
    if (queryResp.status === 429) {
      const retryAfter = parseRetryAfterHeader(queryResp);
      return jsonResponse(
        { ok: false, code: "NOTION_RATE_LIMITED", message: "Notion API rate limit exceeded.", retry_after: retryAfter },
        429,
        { "Retry-After": retryAfter }
      );
    }
    if (!queryResp.ok) {
      const errText = await queryResp.text();
      return jsonResponse(
        {
          ok: false,
          code: "NOTION_UPSTREAM_ERROR",
          message: `Notion API HTTP ${queryResp.status}: ${errText.slice(0, 240)}`,
        },
        queryResp.status >= 400 && queryResp.status < 500 ? queryResp.status : 502
      );
    }

    const queryData = (await queryResp.json()) as {
      results?: NotionPageObject[];
      has_more?: boolean;
      next_cursor?: string | null;
    };

    const items = (queryData.results || []).map((page) => {
      const props = page.properties && typeof page.properties === "object" ? Object.values(page.properties) : [];
      let title = "";
      let sourceUrl: string | null = null;
      const tags: string[] = [];
      let summary = "";

      for (const prop of props) {
        if (!prop || typeof prop !== "object") continue;
        if (prop.type === "title" && !title) {
          title = extractNotionRichText(prop.title);
        } else if (prop.type === "url" && !sourceUrl && typeof prop.url === "string" && prop.url.trim()) {
          sourceUrl = prop.url.trim();
        } else if (prop.type === "multi_select" && Array.isArray(prop.multi_select)) {
          for (const opt of prop.multi_select) {
            if (opt?.name?.trim()) {
              tags.push(opt.name.trim());
            }
          }
        } else if (prop.type === "rich_text" && !summary) {
          const text = extractNotionRichText(prop.rich_text);
          if (text) summary = text;
        }
      }

      return {
        id: page.id || "",
        title: title || "(Untitled)",
        url: page.url || null,
        source_url: sourceUrl,
        tags: Array.from(new Set(tags)),
        summary,
        created_at: page.created_time || null,
        last_edited_at: page.last_edited_time || null,
        source: "notion" as const,
      };
    });

    return jsonResponse({
      ok: true,
      provider: "notion",
      imported_count: items.length,
      has_more: Boolean(queryData.has_more),
      next_cursor: queryData.next_cursor || null,
      items,
    });
  } catch (err) {
    return jsonResponse(
      { ok: false, code: "NOTION_UPSTREAM_ERROR", message: err instanceof Error ? err.message : String(err) },
      502
    );
  }
}

// ============================================================================
// 4. Readwise Sync: POST /v1/integrations/sync/readwise
// ============================================================================

interface ReadwiseHighlightInput {
  text?: string;
  title?: string;
  author?: string;
  source_url?: string;
  url?: string;
  note?: string;
  location?: number | string | null;
  highlighted_at?: string;
  category?: string;
}

export function sanitizeReadwiseSourceUrl(raw: string): string | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
      return null;
    }
    if (!parsed.hostname) {
      return null;
    }
    return trimmed.slice(0, 2047);
  } catch {
    return null;
  }
}

function parseReadwiseLocation(raw: unknown): number | null {
  if (typeof raw === "number") {
    return Number.isFinite(raw) ? Math.max(0, Math.floor(raw)) : null;
  }
  if (typeof raw === "string") {
    const trimmed = raw.trim();
    if (!trimmed) return null;
    if (/^[+-]?\d+(?:\.\d+)?$/.test(trimmed)) {
      const parsedNumber = Number(trimmed);
      return Number.isFinite(parsedNumber) ? Math.max(0, Math.floor(parsedNumber)) : null;
    }
    const locatorMatch = /^blk_v\d+_(\d+)(?:_|$)/i.exec(trimmed);
    if (locatorMatch) {
      const idx = Number.parseInt(locatorMatch[1], 10);
      return Number.isFinite(idx) ? Math.max(0, idx) : null;
    }
  }
  return null;
}

export async function handleReadwiseSync(request: Request, env: IntegrationsEnv): Promise<Response> {
  const parsed = await safeJsonBody<{
    token?: string;
    api_key?: string;
    readwise_token?: string;
    title?: string;
    author?: string;
    source_url?: string;
    highlights?: ReadwiseHighlightInput[];
  }>(request);
  if (!parsed.ok) return parsed.response;

  const body = parsed.data;
  const token = (body.token || body.api_key || body.readwise_token || "").trim();
  if (!token) {
    return jsonResponse(
      { ok: false, code: "READWISE_TOKEN_REQUIRED", message: "Readwise access token is required." },
      401
    );
  }

  const rawHighlights = Array.isArray(body.highlights) ? body.highlights : [];
  const normalizedHighlights = rawHighlights
    .map((h) => {
      const text = (h.text || "").trim();
      if (!text) return null;
      const entry: Record<string, unknown> = {
        text: text.slice(0, 8191),
        source_type: "readerpod",
        category: (h.category || "articles").trim(),
      };
      const title = (h.title || body.title || "").trim();
      if (title) entry.title = title.slice(0, 511);
      const author = (h.author || body.author || "").trim();
      if (author) entry.author = author.slice(0, 1024);
      const rawSourceUrl = (h.source_url || h.url || body.source_url || "").trim();
      const validSourceUrl = sanitizeReadwiseSourceUrl(rawSourceUrl);
      if (validSourceUrl) entry.source_url = validSourceUrl;
      if (h.note?.trim()) entry.note = h.note.trim().slice(0, 8191);
      const parsedLocation = parseReadwiseLocation(h.location);
      if (parsedLocation !== null) entry.location = parsedLocation;
      if (h.highlighted_at?.trim()) entry.highlighted_at = h.highlighted_at.trim();
      return entry;
    })
    .filter((entry): entry is Record<string, unknown> => entry !== null);

  if (normalizedHighlights.length === 0) {
    return jsonResponse(
      { ok: false, code: "INVALID_REQUEST", message: "At least one non-empty highlight is required." },
      400
    );
  }

  const readwiseBaseUrl = normalizeBaseUrl(env.READWISE_API_BASE_URL, DEFAULT_READWISE_API_BASE);
  try {
    const rwResp = await fetch(`${readwiseBaseUrl}/api/v2/highlights/`, {
      method: "POST",
      headers: {
        Authorization: `Token ${token}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ highlights: normalizedHighlights }),
    });

    if (rwResp.status === 401 || rwResp.status === 403) {
      return jsonResponse(
        { ok: false, code: "READWISE_UNAUTHORIZED", message: "Readwise rejected the access token." },
        401
      );
    }
    if (rwResp.status === 429) {
      const retryAfter = parseRetryAfterHeader(rwResp);
      return jsonResponse(
        { ok: false, code: "READWISE_RATE_LIMITED", message: "Readwise API rate limit exceeded.", retry_after: retryAfter },
        429,
        { "Retry-After": retryAfter }
      );
    }
    if (!rwResp.ok) {
      const errText = await rwResp.text();
      return jsonResponse(
        {
          ok: false,
          code: "READWISE_UPSTREAM_ERROR",
          message: `Readwise API HTTP ${rwResp.status}: ${errText.slice(0, 240)}`,
        },
        rwResp.status >= 400 && rwResp.status < 500 ? rwResp.status : 502
      );
    }

    let bookIds: number[] = [];
    try {
      const rwData = (await rwResp.json()) as Array<{ id?: number }>;
      if (Array.isArray(rwData)) {
        bookIds = rwData.map((item) => item.id).filter((id): id is number => typeof id === "number");
      }
    } catch {
      // Allow empty JSON body
    }

    return jsonResponse({
      ok: true,
      provider: "readwise",
      synced_count: normalizedHighlights.length,
      book_ids: bookIds,
    });
  } catch (err) {
    return jsonResponse(
      { ok: false, code: "READWISE_UPSTREAM_ERROR", message: err instanceof Error ? err.message : String(err) },
      502
    );
  }
}

// ============================================================================
// 5. Personal API Tokens: GET/POST /v1/integrations/tokens, DELETE /v1/integrations/tokens/:id
// ============================================================================

interface StoredApiTokenRecord {
  id: string;
  name: string;
  prefix: string;
  token_hash: string;
  scopes: string[];
  created_at: string;
  last_used_at: string | null;
  revoked_at: string | null;
}

interface PublicApiToken {
  id: string;
  name: string;
  prefix: string;
  scopes: string[];
  created_at: string;
  last_used_at: string | null;
}

function toPublicToken(record: StoredApiTokenRecord): PublicApiToken {
  return {
    id: record.id,
    name: record.name,
    prefix: record.prefix,
    scopes: record.scopes,
    created_at: record.created_at,
    last_used_at: record.last_used_at,
  };
}

function sanitizeUserKey(raw: string): string {
  const cleaned = raw.trim().replace(/[^a-zA-Z0-9._-]/g, "_").slice(0, 64);
  return cleaned || "default";
}

const TOKEN_INDEX_R2_PREFIX = "integrations/token-index";

interface StoredTokenIndexEntry {
  user_id: string;
  token_id: string;
  prefix: string;
  scopes?: string[];
  created_at: string;
}

export interface PersonalApiTokenVerificationResult {
  ok: boolean;
  userId?: string;
  tokenId?: string;
  scopes?: string[];
}

export type AuthenticatedTokenOwnerResult =
  | {
      ok: true;
      userKey: string;
      source: "jwt" | "personal_api_token" | "worker_secret";
    }
  | {
      ok: false;
      response: Response;
    };

export interface ClerkJwtVerificationResult {
  ok: boolean;
  sub?: string;
  iss?: string;
  reason?: string;
}

export type ClerkJwtVerifierHook = (
  token: string,
  env: IntegrationsEnv
) => Promise<ClerkJwtVerificationResult>;

interface ClerkJwkRecord {
  kty?: string;
  use?: string;
  alg?: string;
  kid?: string;
  n?: string;
  e?: string;
}

const CLERK_JWKS_CACHE_TTL_MS = 5 * 60 * 1000;
const clerkJwksCache = new Map<string, { keys: ClerkJwkRecord[]; fetchedAt: number; missRefreshed?: boolean }>();
let clerkJwtVerifierOverride: ClerkJwtVerifierHook | null = null;

export function setClerkJwtVerifierForTests(verifier: ClerkJwtVerifierHook | null): void {
  clerkJwtVerifierOverride = verifier;
}

export function resetClerkJwksCacheForTests(): void {
  clerkJwksCache.clear();
}

function normalizeIssuerUrl(raw: string): string {
  return raw.trim().replace(/\/+$/, "");
}

function isAllowedClerkIssuer(issuer: string, configuredIssuer: string): boolean {
  const cleanIssuer = normalizeIssuerUrl(issuer);
  if (!cleanIssuer) return false;
  let parsed: URL;
  try {
    parsed = new URL(cleanIssuer);
  } catch {
    return false;
  }
  if (parsed.username || parsed.password || parsed.search || parsed.hash) {
    return false;
  }
  if (parsed.pathname && parsed.pathname !== "/") {
    return false;
  }

  const cleanConfigured = normalizeIssuerUrl(configuredIssuer);
  if (cleanConfigured) {
    if (cleanIssuer !== cleanConfigured) return false;
    return (
      parsed.protocol === "https:" ||
      parsed.hostname === "127.0.0.1" ||
      parsed.hostname === "localhost"
    );
  }

  if (parsed.protocol !== "https:") return false;
  const host = parsed.hostname.toLowerCase();
  if (host === "clerk.getreaderpod.app") return true;
  return /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.clerk\.accounts\.dev$/i.test(host);
}

async function fetchClerkJwksKeys(
  jwksUrl: string,
  bypassCache: boolean = false
): Promise<{ keys: ClerkJwkRecord[]; fromCache: boolean; missRefreshed: boolean }> {
  const now = Date.now();
  const cached = clerkJwksCache.get(jwksUrl);
  if (!bypassCache && cached && now - cached.fetchedAt < CLERK_JWKS_CACHE_TTL_MS) {
    return { keys: cached.keys, fromCache: true, missRefreshed: Boolean(cached.missRefreshed) };
  }

  try {
    const resp = await fetch(jwksUrl, {
      method: "GET",
      headers: { Accept: "application/json" },
    });
    if (!resp.ok) {
      return { keys: [], fromCache: false, missRefreshed: bypassCache };
    }
    const data = (await resp.json()) as { keys?: unknown };
    if (!data || !Array.isArray(data.keys)) {
      return { keys: [], fromCache: false, missRefreshed: bypassCache };
    }
    const rsaKeys = data.keys.filter((item): item is ClerkJwkRecord => {
      if (!item || typeof item !== "object") return false;
      const jwk = item as ClerkJwkRecord;
      return (
        jwk.kty === "RSA" &&
        typeof jwk.n === "string" &&
        jwk.n.length > 0 &&
        typeof jwk.e === "string" &&
        jwk.e.length > 0 &&
        (!jwk.use || jwk.use === "sig") &&
        (!jwk.alg || jwk.alg === "RS256")
      );
    });
    if (rsaKeys.length > 0) {
      clerkJwksCache.set(jwksUrl, { keys: rsaKeys, fetchedAt: now, missRefreshed: bypassCache });
    }
    return { keys: rsaKeys, fromCache: false, missRefreshed: bypassCache };
  } catch {
    return { keys: [], fromCache: false, missRefreshed: bypassCache };
  }
}

export async function verifyClerkJWT(
  token: string,
  env: Pick<IntegrationsEnv, "CLERK_JWKS_URL" | "CLERK_ISSUER">
): Promise<ClerkJwtVerificationResult> {
  if (clerkJwtVerifierOverride) {
    return clerkJwtVerifierOverride(token, env);
  }

  const trimmed = token.trim();
  const parts = trimmed.split(".");
  if (parts.length !== 3 || !parts[0] || !parts[1] || !parts[2]) {
    return { ok: false, reason: "malformed_jwt" };
  }

  const [headerB64, payloadB64, sigB64] = parts;
  let header: { alg?: unknown; kid?: unknown };
  let payload: { sub?: unknown; iss?: unknown; exp?: unknown; nbf?: unknown };
  try {
    header = JSON.parse(base64UrlToUtf8(headerB64)) as { alg?: unknown; kid?: unknown };
    payload = JSON.parse(base64UrlToUtf8(payloadB64)) as {
      sub?: unknown;
      iss?: unknown;
      exp?: unknown;
      nbf?: unknown;
    };
  } catch {
    return { ok: false, reason: "invalid_jwt_json" };
  }

  if (!header || typeof header !== "object" || header.alg !== "RS256") {
    return { ok: false, reason: "unsupported_alg" };
  }
  if (!payload || typeof payload !== "object") {
    return { ok: false, reason: "invalid_payload" };
  }

  const sub = typeof payload.sub === "string" ? payload.sub.trim() : "";
  if (!sub) {
    return { ok: false, reason: "missing_sub" };
  }

  const nowSec = Math.floor(Date.now() / 1000);
  if (typeof payload.exp !== "number" || !Number.isFinite(payload.exp)) {
    return { ok: false, reason: "missing_exp" };
  }
  if (payload.exp <= nowSec) {
    return { ok: false, reason: "token_expired" };
  }
  if (payload.nbf !== undefined) {
    if (typeof payload.nbf !== "number" || !Number.isFinite(payload.nbf) || payload.nbf > nowSec) {
      return { ok: false, reason: "token_not_yet_valid" };
    }
  }

  const configuredIssuer = normalizeIssuerUrl(env.CLERK_ISSUER || "");
  const tokenIssuer = typeof payload.iss === "string" ? normalizeIssuerUrl(payload.iss) : "";
  if (configuredIssuer && tokenIssuer !== configuredIssuer) {
    return { ok: false, reason: "issuer_mismatch" };
  }

  const configuredJwksUrl = (env.CLERK_JWKS_URL || "").trim();
  let jwksUrl = configuredJwksUrl;
  if (!jwksUrl) {
    if (!tokenIssuer || !isAllowedClerkIssuer(tokenIssuer, configuredIssuer)) {
      return { ok: false, reason: "untrusted_issuer" };
    }
    jwksUrl = `${tokenIssuer}/.well-known/jwks.json`;
  }

  const signatureBytes = base64UrlToBytes(sigB64);
  if (!signatureBytes || signatureBytes.byteLength === 0) {
    return { ok: false, reason: "invalid_signature_encoding" };
  }

  const kid = typeof header.kid === "string" && header.kid.trim() ? header.kid.trim() : undefined;
  let jwksResult = await fetchClerkJwksKeys(jwksUrl, false);
  let candidateKeys = kid ? jwksResult.keys.filter((k) => k.kid === kid) : jwksResult.keys;

  // Handle Clerk key rotation cleanly: refresh JWKS once if kid wasn't present in cached entry
  if (kid && candidateKeys.length === 0 && jwksResult.fromCache && !jwksResult.missRefreshed) {
    jwksResult = await fetchClerkJwksKeys(jwksUrl, true);
    candidateKeys = jwksResult.keys.filter((k) => k.kid === kid);
    if (candidateKeys.length > 0) {
      const updated = clerkJwksCache.get(jwksUrl);
      if (updated) updated.missRefreshed = false;
    }
  }

  if (candidateKeys.length === 0) {
    return { ok: false, reason: "no_matching_jwk" };
  }

  const signingInput = new TextEncoder().encode(`${headerB64}.${payloadB64}`);
  for (const jwk of candidateKeys.slice(0, 10)) {
    try {
      const cryptoKey = await crypto.subtle.importKey(
        "jwk",
        { kty: "RSA", n: jwk.n, e: jwk.e, alg: "RS256", ext: true },
        { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
        false,
        ["verify"]
      );
      const valid = await crypto.subtle.verify(
        "RSASSA-PKCS1-v1_5",
        cryptoKey,
        signatureBytes,
        signingInput
      );
      if (valid) {
        return { ok: true, sub, iss: tokenIssuer || undefined };
      }
    } catch {
      // Try next candidate JWK on malformed key
    }
  }

  return { ok: false, reason: "invalid_signature" };
}

function tokenIndexR2Key(tokenHash: string): string {
  return `${TOKEN_INDEX_R2_PREFIX}/${tokenHash}.json`;
}

export function extractBearerToken(request: Request): string | null {
  const authHeader = (request.headers.get("Authorization") || "").trim();
  if (!authHeader) return null;
  const match = /^Bearer\s+(\S+)$/i.exec(authHeader);
  return match ? match[1].trim() : null;
}

export function isPersonalApiTokenValue(token: string): boolean {
  return token.toLowerCase().startsWith("rp_live_");
}

export function extractPersonalApiToken(request: Request): string | null {
  const token = extractBearerToken(request);
  if (!token || !isPersonalApiTokenValue(token)) return null;
  return token;
}

export function hasValidInternalWorkerSecret(
  request: Request,
  env: Pick<IntegrationsEnv, "WORKER_SHARED_SECRET" | "INTERNAL_WORKER_SECRET">
): boolean {
  const provided = (request.headers.get("X-Worker-Secret") || "").trim();
  if (!provided) return false;
  const shared = (env.WORKER_SHARED_SECRET || "").trim();
  if (shared && timingSafeStringEqual(provided, shared)) {
    return true;
  }
  const internal = (env.INTERNAL_WORKER_SECRET || "").trim();
  if (internal && timingSafeStringEqual(provided, internal)) {
    return true;
  }
  return false;
}

export async function verifyPersonalApiToken(
  request: Request,
  env: IntegrationsEnv
): Promise<PersonalApiTokenVerificationResult> {
  const token = extractPersonalApiToken(request);
  if (!token) {
    return { ok: false };
  }
  if (!/^rp_live_[A-Za-z0-9_-]{8,}$/i.test(token)) {
    return { ok: false };
  }
  if (!env.CONTENT_BUCKET) {
    return { ok: false };
  }

  const tokenHash = await sha256Hex(token);
  const indexEntry = await readR2Json<StoredTokenIndexEntry>(
    env.CONTENT_BUCKET,
    tokenIndexR2Key(tokenHash)
  );
  if (!indexEntry || typeof indexEntry.user_id !== "string" || !indexEntry.user_id.trim()) {
    return { ok: false };
  }

  const userId = sanitizeUserKey(indexEntry.user_id);
  const userRecords = await readUserTokens(env.CONTENT_BUCKET, userId);
  const matchedRecord = userRecords.find(
    (r) => r.token_hash === tokenHash || (Boolean(indexEntry.token_id) && r.id === indexEntry.token_id)
  );
  if (matchedRecord && matchedRecord.revoked_at) {
    return { ok: false };
  }

  return {
    ok: true,
    userId,
    tokenId: typeof indexEntry.token_id === "string" ? indexEntry.token_id : undefined,
    scopes: Array.isArray(indexEntry.scopes) ? indexEntry.scopes : matchedRecord?.scopes,
  };
}

export async function resolveAuthenticatedTokenOwner(
  request: Request,
  env: IntegrationsEnv
): Promise<AuthenticatedTokenOwnerResult> {
  const authHeader = (request.headers.get("Authorization") || "").trim();
  if (authHeader) {
    const bearerMatch = /^Bearer\s+([A-Za-z0-9._~+/=-]{8,})$/i.exec(authHeader);
    if (!bearerMatch) {
      return {
        ok: false,
        response: jsonResponse(
          { ok: false, code: "UNAUTHORIZED", message: "Malformed Authorization Bearer token." },
          401,
          { "WWW-Authenticate": 'Bearer error="invalid_token"' }
        ),
      };
    }

    const token = bearerMatch[1].trim();
    if (isPersonalApiTokenValue(token)) {
      const verified = await verifyPersonalApiToken(request, env);
      if (!verified.ok || !verified.userId) {
        return {
          ok: false,
          response: jsonResponse(
            { ok: false, code: "UNAUTHORIZED", message: "Personal API token is invalid or revoked." },
            401,
            { "WWW-Authenticate": 'Bearer error="invalid_token"' }
          ),
        };
      }
      return { ok: true, userKey: sanitizeUserKey(verified.userId), source: "personal_api_token" };
    }

    const verifiedJwt = await verifyClerkJWT(token, env);
    if (!verifiedJwt.ok || !verifiedJwt.sub) {
      const code = verifiedJwt.reason === "token_expired" ? "TOKEN_EXPIRED" : "UNAUTHORIZED";
      const message =
        verifiedJwt.reason === "token_expired"
          ? "Authorization token has expired."
          : "Invalid or unverified Clerk JWT.";
      return {
        ok: false,
        response: jsonResponse(
          { ok: false, code, message },
          401,
          { "WWW-Authenticate": 'Bearer error="invalid_token"' }
        ),
      };
    }
    return { ok: true, userKey: sanitizeUserKey(verifiedJwt.sub), source: "jwt" };
  }

  if (hasValidInternalWorkerSecret(request, env)) {
    const explicitUser = (request.headers.get("X-ReaderPod-User-Id") || "").trim();
    return {
      ok: true,
      userKey: explicitUser ? sanitizeUserKey(explicitUser) : "default",
      source: "worker_secret",
    };
  }

  // ALWAYS fail closed on /v1/integrations/tokens* regardless of EDGE_REQUIRE_AUTH
  return {
    ok: false,
    response: jsonResponse(
      {
        ok: false,
        code: "UNAUTHORIZED",
        message: "A verified Clerk JWT, personal API token, or X-Worker-Secret is required.",
      },
      401,
      { "WWW-Authenticate": "Bearer" }
    ),
  };
}

async function readUserTokens(bucket: R2Bucket, userKey: string): Promise<StoredApiTokenRecord[]> {
  const key = `integrations/tokens/${userKey}.json`;
  const obj = (await bucket.get(key)) as R2ObjectLike | null;
  if (!obj) return [];
  try {
    let rawData: unknown;
    if (typeof obj.text === "function") {
      rawData = JSON.parse(await obj.text());
    } else if (typeof obj.json === "function") {
      rawData = await obj.json();
    } else {
      return [];
    }
    const records = Array.isArray(rawData)
      ? rawData
      : rawData && typeof rawData === "object" && Array.isArray((rawData as { tokens?: unknown[] }).tokens)
        ? (rawData as { tokens: unknown[] }).tokens
        : [];
    return records.filter(
      (r): r is StoredApiTokenRecord =>
        Boolean(r) &&
        typeof r === "object" &&
        typeof (r as StoredApiTokenRecord).id === "string" &&
        typeof (r as StoredApiTokenRecord).token_hash === "string"
    );
  } catch {
    return [];
  }
}

async function writeUserTokens(bucket: R2Bucket, userKey: string, records: StoredApiTokenRecord[]): Promise<void> {
  const key = `integrations/tokens/${userKey}.json`;
  const active = records.filter((r) => !r.revoked_at);
  const revoked = records.filter((r) => Boolean(r.revoked_at)).slice(-MAX_REVOKED_HISTORY_PER_USER);
  const payload = JSON.stringify(
    {
      version: 1,
      updated_at: new Date().toISOString(),
      tokens: [...active, ...revoked],
    },
    null,
    2
  );
  await bucket.put(key, payload);
}

export async function handleListApiTokens(request: Request, env: IntegrationsEnv): Promise<Response> {
  if (!env.CONTENT_BUCKET) {
    return jsonResponse({ ok: false, code: "STORAGE_UNCONFIGURED", message: "R2 CONTENT_BUCKET is not bound." }, 503);
  }
  const owner = await resolveAuthenticatedTokenOwner(request, env);
  if (!owner.ok) return owner.response;
  const records = await readUserTokens(env.CONTENT_BUCKET, owner.userKey);
  const activeTokens = records.filter((r) => !r.revoked_at).map(toPublicToken);
  return jsonResponse({
    ok: true,
    tokens: activeTokens,
  });
}

export async function handleCreateApiToken(request: Request, env: IntegrationsEnv): Promise<Response> {
  if (!env.CONTENT_BUCKET) {
    return jsonResponse({ ok: false, code: "STORAGE_UNCONFIGURED", message: "R2 CONTENT_BUCKET is not bound." }, 503);
  }
  const owner = await resolveAuthenticatedTokenOwner(request, env);
  if (!owner.ok) return owner.response;
  const userKey = owner.userKey;

  const parsed = await safeJsonBody<{ name?: string; scopes?: string[] }>(request);
  if (!parsed.ok) return parsed.response;

  const name = (parsed.data.name || "").trim();
  if (!name || name.length > 80) {
    return jsonResponse(
      { ok: false, code: "INVALID_REQUEST", message: "Token name is required (1-80 characters)." },
      400
    );
  }

  const allowedScopes = new Set(["read", "write", "sync", "kindle", "inbox"]);
  const requestedScopes = Array.isArray(parsed.data.scopes)
    ? parsed.data.scopes.map((s) => String(s).trim().toLowerCase()).filter((s) => allowedScopes.has(s))
    : [];
  const scopes = requestedScopes.length > 0 ? Array.from(new Set(requestedScopes)) : ["read", "write"];

  const records = await readUserTokens(env.CONTENT_BUCKET, userKey);
  const activeCount = records.filter((r) => !r.revoked_at).length;
  if (activeCount >= MAX_ACTIVE_TOKENS_PER_USER) {
    return jsonResponse(
      {
        ok: false,
        code: "TOKEN_LIMIT_REACHED",
        message: `Maximum of ${MAX_ACTIVE_TOKENS_PER_USER} active API tokens reached. Revoke an existing token first.`,
      },
      400
    );
  }

  const secret = `rp_live_${randomHex(24)}`;
  const tokenHash = await sha256Hex(secret);
  const createdAt = new Date().toISOString();
  const record: StoredApiTokenRecord = {
    id: `tok_${randomHex(8)}`,
    name,
    prefix: secret.slice(0, 16),
    token_hash: tokenHash,
    scopes,
    created_at: createdAt,
    last_used_at: null,
    revoked_at: null,
  };

  const indexEntry: StoredTokenIndexEntry = {
    user_id: userKey,
    token_id: record.id,
    prefix: record.prefix,
    scopes: record.scopes,
    created_at: createdAt,
  };

  records.push(record);
  await Promise.all([
    writeUserTokens(env.CONTENT_BUCKET, userKey, records),
    env.CONTENT_BUCKET.put(tokenIndexR2Key(tokenHash), JSON.stringify(indexEntry)),
  ]);

  const publicToken = toPublicToken(record);
  return jsonResponse(
    {
      ok: true,
      id: publicToken.id,
      name: publicToken.name,
      prefix: publicToken.prefix,
      created_at: publicToken.created_at,
      token: publicToken,
      secret,
    },
    201
  );
}

export async function handleRevokeApiToken(
  request: Request,
  env: IntegrationsEnv,
  tokenId: string
): Promise<Response> {
  if (!env.CONTENT_BUCKET) {
    return jsonResponse({ ok: false, code: "STORAGE_UNCONFIGURED", message: "R2 CONTENT_BUCKET is not bound." }, 503);
  }
  const owner = await resolveAuthenticatedTokenOwner(request, env);
  if (!owner.ok) return owner.response;
  const userKey = owner.userKey;

  const cleanId = tokenId.trim();
  if (!cleanId) {
    return jsonResponse({ ok: false, code: "INVALID_REQUEST", message: "Token id is required." }, 400);
  }

  const records = await readUserTokens(env.CONTENT_BUCKET, userKey);
  const target = records.find((r) => r.id === cleanId && !r.revoked_at);
  if (!target) {
    return jsonResponse({ ok: false, code: "TOKEN_NOT_FOUND", message: "API token not found." }, 404);
  }

  target.revoked_at = new Date().toISOString();
  await Promise.all([
    writeUserTokens(env.CONTENT_BUCKET, userKey, records),
    env.CONTENT_BUCKET.delete(tokenIndexR2Key(target.token_hash)),
  ]);

  return jsonResponse({
    ok: true,
    revoked: true,
    id: cleanId,
  });
}

// ============================================================================
// Route Dispatcher for /v1/integrations/*
// ============================================================================

export async function handleIntegrationsRoute(request: Request, env: IntegrationsEnv): Promise<Response | null> {
  const url = new URL(request.url);
  const path = url.pathname.replace(/\/+$/, "");

  if (request.method === "POST" && path === "/v1/integrations/kindle/send") {
    return handleKindleSend(request, env);
  }
  if (request.method === "GET" && path === "/v1/integrations/gmail/connect") {
    return handleGmailConnect(request, env);
  }
  if (request.method === "GET" && path === "/v1/integrations/gmail/callback") {
    return handleGmailCallback(request, env);
  }
  if (request.method === "POST" && path === "/v1/integrations/gmail/senders") {
    return handleGmailSenders(request, env);
  }
  if (request.method === "POST" && path === "/v1/integrations/gmail/sync") {
    return handleGmailSync(request, env);
  }
  if (request.method === "GET" && path === "/v1/integrations/forwarding/inbox") {
    return handleForwardingInbox(request, env);
  }
  if (request.method === "POST" && path === "/v1/integrations/sync/notion") {
    return handleNotionSync(request, env);
  }
  if (request.method === "POST" && path === "/v1/integrations/sync/notion/import") {
    return handleNotionImport(request, env);
  }
  if (request.method === "POST" && path === "/v1/integrations/sync/readwise") {
    return handleReadwiseSync(request, env);
  }
  if (request.method === "GET" && path === "/v1/integrations/tokens") {
    return handleListApiTokens(request, env);
  }
  if (request.method === "POST" && path === "/v1/integrations/tokens") {
    return handleCreateApiToken(request, env);
  }
  if (request.method === "DELETE" && path.startsWith("/v1/integrations/tokens/")) {
    const tokenId = decodeURIComponent(path.slice("/v1/integrations/tokens/".length));
    return handleRevokeApiToken(request, env, tokenId);
  }

  return null;
}
