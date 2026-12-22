/**
 * ReaderPod Edge Integrations Worker Module
 *
 * Implements real external integrations and personal API token management:
 * - GET    /v1/integrations/gmail/connect        (Google OAuth2 authorization URL / emulator)
 * - GET    /v1/integrations/gmail/callback       (Google OAuth2 authorization code exchange)
 * - POST   /v1/integrations/gmail/senders        (Newsletter sender discovery)
 * - POST   /v1/integrations/gmail/sync           (Targeted followed-sender sync + structured HTML blocks)
 * - GET    /v1/integrations/forwarding/inbox     (Cloudflare Email Routing forwarded newsletters inbox)
 * - POST   /v1/integrations/sync/readwise        (Readwise Highlights v2 API export)
 * - GET    /v1/integrations/tokens               (List active personal API tokens from R2)
 * - POST   /v1/integrations/tokens               (Mint rp_live_... token, store SHA-256 hash in R2)
 * - DELETE /v1/integrations/tokens/:id           (Revoke personal API token in R2)
 */

import { decodeWords } from "postal-mime";
import {
  extractGmailStructuredBodies,
  MAX_INBOUND_EMAIL_BYTES as NEWSLETTER_MAX_INBOUND_BYTES,
  normalizeNewsletterDocument,
  parseRawEmailWithPostalMime,
  type NewsletterContentBlock,
  type NormalizedNewsletterDocument,
} from "./newsletter-parser";

export type { NewsletterContentBlock };

export interface IntegrationsEnv {
  CONTENT_BUCKET?: R2Bucket;
  EDGE_REQUIRE_AUTH?: string;
  EMAIL_WORKER_SECRET?: string;
  READERPOD_NEWSLETTER_DOMAIN?: string;
  INTERNAL_WORKER_SECRET?: string;
  WORKER_SHARED_SECRET?: string;
  CLERK_ISSUER?: string;
  CLERK_JWKS_URL?: string;
  GMAIL_CLIENT_ID?: string;
  GMAIL_CLIENT_SECRET?: string;
  GMAIL_REDIRECT_URI?: string;
  GMAIL_API_BASE_URL?: string;
  READWISE_API_BASE_URL?: string;
}

export type ForwardingBackendFetcher = (request: Request) => Promise<Response>;

export interface ForwardingInboxOptions {
  fetchBackend?: ForwardingBackendFetcher;
  verifiedApiUserId?: string;
  verifiedApiTokenScopes?: string[];
}

export interface InboundEmailOptions {
  fetchBackend?: ForwardingBackendFetcher;
}

interface R2ObjectLike {
  text?: () => Promise<string>;
  json?: <T = unknown>() => Promise<T>;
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

export interface GmailSenderSummary {
  sender_email: string;
  sender_name: string;
  domain: string;
  issue_count: number;
  latest_subject: string;
  latest_received_at: string;
  has_list_header: boolean;
}

export type GmailNewsletterItem = NormalizedNewsletterDocument;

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
const MAX_INBOUND_EMAIL_BYTES = 8 * 1024 * 1024;
const DEFAULT_READWISE_API_BASE = "https://readwise.io";
const MAX_ACTIVE_TOKENS_PER_USER = 25;
const ACTIVE_TOKEN_SCOPES = new Set(["read", "write", "sync", "inbox"]);
const retiredScope = (scope: string) => ["kindle", "notion"].includes(scope.trim().toLowerCase());
export function retiredIntegration(): Response {
  return jsonResponse({
    ok: false, code: "INTEGRATION_RETIRED", error_code: "INTEGRATION_RETIRED",
    message: "This integration has been removed. Nothing was sent.",
  }, 410, { "Cache-Control": "private, no-store" });
}

const MAX_REVOKED_HISTORY_PER_USER = 50;

function jsonResponse(payload: unknown, status: number = 200, extraHeaders?: Record<string, string>): Response {
  return Response.json(payload, {
    status,
    headers: {
      "Cache-Control": "no-store",
      ...(extraHeaders || {}),
    },
  });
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

function decodeMimeEncodedWords(raw: string): string {
  if (!raw || !raw.includes("=?")) return raw;
  try {
    return decodeWords(raw);
  } catch {
    return raw;
  }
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
  const extracted = extractGmailStructuredBodies(part);
  return { html: extracted.html, plain: extracted.plain };
}

export async function parseNewsletterHtmlToBlocks(
  html: string,
  plainFallback: string = ""
): Promise<NewsletterContentBlock[]> {
  const doc = await normalizeNewsletterDocument({
    id: "preview",
    threadId: null,
    title: "",
    senderName: "",
    senderEmail: "",
    listId: null,
    receivedAt: new Date(0).toISOString(),
    html,
    plain: plainFallback,
    source: "gmail",
  });
  return doc.blocks;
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
  malformedMime?: boolean;
  mimeFallbackReason?: string | null;
}): Promise<GmailNewsletterItem> {
  return normalizeNewsletterDocument(params);
}

// ============================================================================
// 2b. Newsletter sender discovery: POST /v1/integrations/gmail/senders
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
const AUTHORITATIVE_ALIAS_LOCAL_PART_RE = /^rp-[a-z0-9][a-z0-9_-]{1,60}$/;
const PRIVATE_INBOX_HEADERS: Record<string, string> = {
  "Cache-Control": "private, no-store",
  Vary: "Authorization",
};

export function extractForwardingTokenFromRecipientAddress(rawTo: string): string | null {
  const trimmed = rawTo.trim();
  if (!trimmed || trimmed.length > 254) return null;
  const angleMatch = /<([^>]+)>/.exec(trimmed);
  const address = (angleMatch ? angleMatch[1] : trimmed).trim().toLowerCase();
  const atIndex = address.indexOf("@");
  if (atIndex <= 0 || address.indexOf("@", atIndex + 1) !== -1) return null;
  const domain = address.slice(atIndex + 1).trim();
  if (!domain || /[\s/\\]/.test(domain)) return null;
  const localPart = address.slice(0, atIndex).split("+")[0].trim();
  return AUTHORITATIVE_ALIAS_LOCAL_PART_RE.test(localPart) ? localPart : null;
}

export function normalizeForwardingInboxToken(rawInput: string): string | null {
  const trimmed = rawInput.trim();
  if (!trimmed || trimmed.length > 254) return null;
  const angleMatch = /<([^>]+)>/.exec(trimmed);
  const candidate = (angleMatch ? angleMatch[1] : trimmed).trim().toLowerCase();
  const atIndex = candidate.indexOf("@");
  let localRaw = candidate;
  if (atIndex !== -1) {
    if (atIndex === 0 || candidate.indexOf("@", atIndex + 1) !== -1) return null;
    const domain = candidate.slice(atIndex + 1).trim();
    if (!domain || /[\s/\\]/.test(domain)) return null;
    localRaw = candidate.slice(0, atIndex);
  }
  const localPart = localRaw.split("+")[0].trim();
  return FORWARDING_TOKEN_RE.test(localPart) ? localPart : null;
}

function parseInboundEmailAuthResults(rawHeader: string): { spfPass: boolean; dkimPass: boolean } {
  const lowered = rawHeader.toLowerCase();
  return {
    spfPass: /\bspf=pass\b/.test(lowered),
    dkimPass: /\bdkim=pass\b/.test(lowered),
  };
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

function cleanForwardedSubject(rawSubject: string): string {
  const decoded = decodeMimeEncodedWords(rawSubject).trim();
  if (!decoded) return "(Untitled Forwarded Newsletter)";
  const stripped = decoded.replace(/^(?:(?:fwd?|转发)\s*[:：]\s*)+/i, "").trim();
  return stripped || decoded;
}

export async function handleInboundForwardedEmail(
  message: InboundEmailMessage,
  env: IntegrationsEnv,
  _ctx?: ExecutionContext,
  options?: InboundEmailOptions
): Promise<{
  stored: boolean;
  duplicate?: boolean;
  jobId?: string | null;
  token?: string;
  item?: GmailNewsletterItem;
  rejectedReason?: string;
}> {
  const localPart = extractForwardingTokenFromRecipientAddress(message.to || "");
  if (!localPart) {
    message.setReject("Unknown ReaderPod forwarding address.");
    return { stored: false, rejectedReason: "INVALID_RECIPIENT" };
  }

  const emailWorkerSecret = (env.EMAIL_WORKER_SECRET || "").trim();
  if (!emailWorkerSecret || !options?.fetchBackend) {
    message.setReject("ReaderPod forwarding inbox is temporarily unavailable.");
    return { stored: false, token: localPart, rejectedReason: "BACKEND_UNCONFIGURED" };
  }

  const rawBytes = await readInboundRawBytes(message.raw, NEWSLETTER_MAX_INBOUND_BYTES);
  const parsedMime = await parseRawEmailWithPostalMime(rawBytes, NEWSLETTER_MAX_INBOUND_BYTES);

  const getHeader = (name: string): string => {
    const fromCf = message.headers?.get(name);
    if (fromCf && fromCf.trim()) return fromCf.trim();
    return parsedMime.headers.get(name.toLowerCase()) || "";
  };

  const authResults = parseInboundEmailAuthResults(getHeader("authentication-results"));
  const fromHeader = getHeader("from") || message.from || "";
  const fallbackParsedFrom = parseFromHeader(fromHeader);
  const senderEmail =
    parsedMime.fromAddress ||
    fallbackParsedFrom.senderEmail ||
    (message.from || "").trim().toLowerCase();
  const senderName = parsedMime.fromName || fallbackParsedFrom.senderName;
  const title = cleanForwardedSubject(parsedMime.subject || getHeader("subject"));
  const listId = parsedMime.listId || getHeader("list-id") || null;
  const messageId = parsedMime.messageId || getHeader("message-id") || null;
  const ts = resolveMessageTimestamp(undefined, parsedMime.date || getHeader("date"));
  const id = `fwd_${randomHex(8)}`;

  const item = await buildNormalizedNewsletterItem({
    id,
    threadId: messageId,
    title,
    senderName,
    senderEmail,
    listId,
    receivedAt: ts.iso,
    html: parsedMime.html,
    plain: parsedMime.plain,
    source: "forwarding",
    malformedMime: parsedMime.malformedMime,
    mimeFallbackReason: parsedMime.fallbackReason,
  });

  const inboundPayload = {
    recipient_local_part: localPart,
    sender_email: senderEmail,
    sender_name: senderName,
    message_id: messageId || id,
    subject: title,
    html_body: parsedMime.html || null,
    text_body: parsedMime.plain || null,
    spf_pass: authResults.spfPass,
    dkim_pass: authResults.dkimPass,
    received_at: ts.iso,
    list_id: listId,
    snippet: item.snippet,
    hero_image_url: item.hero_image_url,
    markdown_body: item.markdown_body,
    blocks: item.blocks,
  };

  try {
    const backendResp = await options.fetchBackend(
      new Request("https://internal.readerpod.local/v1/extended/internal/newsletters/inbound", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${emailWorkerSecret}`,
          "Content-Type": "application/json",
          Accept: "application/json",
        },
        body: JSON.stringify(inboundPayload),
      })
    );

    if (!backendResp.ok) {
      message.setReject("ReaderPod forwarding inbox could not accept this message.");
      return { stored: false, token: localPart, rejectedReason: "BACKEND_REJECTED" };
    }

    const body = (await backendResp.json()) as { status?: string; job_id?: string | null };
    if (body?.status === "queued") {
      return { stored: true, jobId: body.job_id ?? null, token: localPart, item };
    }
    if (body?.status === "ignored_duplicate") {
      return { stored: false, duplicate: true, jobId: null, token: localPart };
    }

    message.setReject("ReaderPod forwarding address is unavailable or sender is blocked.");
    return {
      stored: false,
      token: localPart,
      rejectedReason: body?.status || "REJECTED",
    };
  } catch {
    message.setReject("ReaderPod forwarding inbox is temporarily unavailable.");
    return { stored: false, token: localPart, rejectedReason: "BACKEND_ERROR" };
  }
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

export async function handleForwardingInbox(
  request: Request,
  env: IntegrationsEnv,
  options?: ForwardingInboxOptions
): Promise<Response> {
  // ALWAYS fail closed on end-user identity regardless of EDGE_REQUIRE_AUTH,
  // and never accept bare service secrets or untrusted X-ReaderPod-User-Id hints.
  const authHeader = (request.headers.get("Authorization") || "").trim();
  const bearerMatch = /^Bearer\s+([A-Za-z0-9._~+/=-]{8,})$/i.exec(authHeader);
  if (!bearerMatch) {
    return jsonResponse(
      {
        ok: false,
        code: "UNAUTHORIZED",
        message: "A verified Clerk JWT or personal API token is required.",
      },
      401,
      { ...PRIVATE_INBOX_HEADERS, "WWW-Authenticate": "Bearer" }
    );
  }

  const bearerToken = bearerMatch[1].trim();
  let authMode: "clerk_jwt" | "personal_api_token";
  let verifiedApiUserId: string | undefined;

  if (isPersonalApiTokenValue(bearerToken)) {
    let scopes = options?.verifiedApiTokenScopes;
    verifiedApiUserId = options?.verifiedApiUserId;
    if (!verifiedApiUserId || !scopes) {
      const verified = await verifyPersonalApiToken(request, env);
      if (!verified.ok || !verified.userId) {
        return jsonResponse(
          { ok: false, code: "UNAUTHORIZED", message: "Personal API token is invalid or revoked." },
          401,
          { ...PRIVATE_INBOX_HEADERS, "WWW-Authenticate": 'Bearer error="invalid_token"' }
        );
      }
      verifiedApiUserId = verified.userId;
      scopes = verified.scopes || [];
    }
    if (!scopes.includes("inbox") && !scopes.includes("read")) {
      return jsonResponse(
        {
          ok: false,
          code: "INSUFFICIENT_SCOPE",
          message: "Personal API token requires read or inbox scope.",
        },
        403,
        PRIVATE_INBOX_HEADERS
      );
    }
    authMode = "personal_api_token";
  } else {
    const verifiedJwt = await verifyClerkJWT(bearerToken, env);
    if (!verifiedJwt.ok || !verifiedJwt.sub) {
      const code = verifiedJwt.reason === "token_expired" ? "TOKEN_EXPIRED" : "UNAUTHORIZED";
      const message =
        verifiedJwt.reason === "token_expired"
          ? "Authorization token has expired."
          : "Invalid or unverified Clerk JWT.";
      return jsonResponse(
        { ok: false, code, message },
        401,
        { ...PRIVATE_INBOX_HEADERS, "WWW-Authenticate": 'Bearer error="invalid_token"' }
      );
    }
    authMode = "clerk_jwt";
  }

  const reqUrl = new URL(request.url);
  const rawToken = (reqUrl.searchParams.get("token") || "").trim();
  const rawAddress = (reqUrl.searchParams.get("address") || "").trim();
  if (rawToken && !normalizeForwardingInboxToken(rawToken)) {
    return jsonResponse(
      { ok: false, code: "INVALID_FORWARDING_TOKEN", message: "A valid ReaderPod forwarding token is required." },
      400,
      PRIVATE_INBOX_HEADERS
    );
  }
  if (!rawToken && rawAddress && !normalizeForwardingInboxToken(rawAddress)) {
    return jsonResponse(
      { ok: false, code: "INVALID_FORWARDING_TOKEN", message: "A valid ReaderPod forwarding token is required." },
      400,
      PRIVATE_INBOX_HEADERS
    );
  }

  if (!options?.fetchBackend) {
    return jsonResponse(
      { ok: false, code: "FORWARDING_INBOX_UNAVAILABLE", message: "Forwarding inbox authority is unavailable." },
      503,
      PRIVATE_INBOX_HEADERS
    );
  }

  const limit = Math.min(Math.max(Math.floor(Number(reqUrl.searchParams.get("limit")) || 25), 1), 50);
  const backendUrl = new URL("/v1/extended/newsletters/inbox", reqUrl.origin);
  backendUrl.searchParams.set("limit", String(limit));
  if (rawToken) {
    backendUrl.searchParams.set("token", rawToken);
  } else if (rawAddress) {
    backendUrl.searchParams.set("address", rawAddress);
  }

  const backendHeaders = new Headers({ Accept: "application/json" });
  const requestId = (request.headers.get("X-Request-Id") || "").trim();
  if (requestId) {
    backendHeaders.set("X-Request-Id", requestId);
  }

  if (authMode === "personal_api_token") {
    const workerSecret = (env.WORKER_SHARED_SECRET || env.INTERNAL_WORKER_SECRET || "").trim();
    if (!workerSecret || !verifiedApiUserId) {
      return jsonResponse(
        { ok: false, code: "FORWARDING_INBOX_UNAVAILABLE", message: "Forwarding inbox authority is unavailable." },
        503,
        PRIVATE_INBOX_HEADERS
      );
    }
    backendHeaders.set("X-Worker-Secret", workerSecret);
    backendHeaders.set("X-ReaderPod-Api-User-Id", verifiedApiUserId);
  } else {
    backendHeaders.set("Authorization", authHeader);
  }

  try {
    const backendResp = await options.fetchBackend(
      new Request(backendUrl.toString(), {
        method: "GET",
        headers: backendHeaders,
      })
    );

    if (backendResp.status === 401) {
      return jsonResponse(
        { ok: false, code: "UNAUTHORIZED", message: "Signed-in account verification failed." },
        401,
        { ...PRIVATE_INBOX_HEADERS, "WWW-Authenticate": "Bearer" }
      );
    }

    if (backendResp.status === 400 || backendResp.status === 403) {
      let errPayload: { code?: string; error_code?: string; message?: string } | null = null;
      try {
        errPayload = (await backendResp.json()) as { code?: string; error_code?: string; message?: string };
      } catch {
        errPayload = null;
      }
      const code =
        errPayload?.code ||
        errPayload?.error_code ||
        (backendResp.status === 400 ? "INVALID_FORWARDING_TOKEN" : "FORWARDING_ALIAS_FORBIDDEN");
      const message =
        errPayload?.message ||
        (backendResp.status === 400
          ? "A valid ReaderPod forwarding token is required."
          : "This forwarding inbox is not available for the signed-in account.");
      return jsonResponse({ ok: false, code, message }, backendResp.status, PRIVATE_INBOX_HEADERS);
    }

    if (backendResp.status !== 200) {
      return jsonResponse(
        { ok: false, code: "FORWARDING_INBOX_UNAVAILABLE", message: "Forwarding inbox authority is unavailable." },
        503,
        PRIVATE_INBOX_HEADERS
      );
    }

    const payload = (await backendResp.json()) as {
      ok?: unknown;
      token?: unknown;
      forwarding_address?: unknown;
      count?: unknown;
      items?: unknown;
    };
    if (
      payload?.ok !== true ||
      typeof payload.token !== "string" ||
      typeof payload.forwarding_address !== "string" ||
      !Array.isArray(payload.items)
    ) {
      return jsonResponse(
        { ok: false, code: "FORWARDING_INBOX_UNAVAILABLE", message: "Forwarding inbox authority returned an invalid payload." },
        503,
        PRIVATE_INBOX_HEADERS
      );
    }

    return jsonResponse(
      {
        ok: true,
        token: payload.token,
        forwarding_address: payload.forwarding_address,
        count: payload.items.length,
        items: payload.items,
      },
      200,
      PRIVATE_INBOX_HEADERS
    );
  } catch {
    return jsonResponse(
      { ok: false, code: "FORWARDING_INBOX_UNAVAILABLE", message: "Forwarding inbox authority is unavailable." },
      503,
      PRIVATE_INBOX_HEADERS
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
    scopes: record.scopes.filter(scope=>ACTIVE_TOKEN_SCOPES.has(scope)),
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
  sid?: string;
  activeSession?: boolean;
  reason?: string;
}

export interface ClerkJwtVerificationOptions {
  requireActiveSession?: boolean;
}

export type ClerkJwtVerifierHook = (
  token: string,
  env: IntegrationsEnv,
  options?: ClerkJwtVerificationOptions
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
const clerkJwksCache = new Map<
  string,
  { keys: ClerkJwkRecord[]; fetchedAt: number; missRefreshed?: boolean; importedKeys: Map<string, CryptoKey> }
>();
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
      clerkJwksCache.set(jwksUrl, {
        keys: rsaKeys,
        fetchedAt: now,
        missRefreshed: bypassCache,
        importedKeys: new Map<string, CryptoKey>(),
      });
    }
    return { keys: rsaKeys, fromCache: false, missRefreshed: bypassCache };
  } catch {
    return { keys: [], fromCache: false, missRefreshed: bypassCache };
  }
}

export async function verifyClerkJWT(
  token: string,
  env: Pick<IntegrationsEnv, "CLERK_JWKS_URL" | "CLERK_ISSUER">,
  options?: ClerkJwtVerificationOptions
): Promise<ClerkJwtVerificationResult> {
  if (clerkJwtVerifierOverride) {
    return clerkJwtVerifierOverride(token, env, options);
  }

  const trimmed = token.trim();
  const parts = trimmed.split(".");
  if (parts.length !== 3 || !parts[0] || !parts[1] || !parts[2]) {
    return { ok: false, reason: "malformed_jwt" };
  }

  const [headerB64, payloadB64, sigB64] = parts;
  let header: { alg?: unknown; kid?: unknown };
  let payload: { sub?: unknown; iss?: unknown; exp?: unknown; nbf?: unknown; sid?: unknown; sts?: unknown; act?: unknown };
  try {
    header = JSON.parse(base64UrlToUtf8(headerB64)) as { alg?: unknown; kid?: unknown };
    payload = JSON.parse(base64UrlToUtf8(payloadB64)) as {
      sub?: unknown;
      iss?: unknown;
      exp?: unknown;
      nbf?: unknown;
      sid?: unknown;
      sts?: unknown;
      act?: unknown;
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

  // Enforce strict parity with Django's `_clerk_identity()` (`backend/apps/accounts/auth.py`):
  // - `sub`: string, 1..128 chars, no leading/trailing whitespace
  // - `sts`: undefined | null | "active" (reject "pending", "revoked", etc.)
  // - `act`: undefined | null (reject delegated/impersonated actor tokens)
  // - `sid`: string, 1..128 chars, no leading/trailing whitespace (required when `requireActiveSession`)
  if (
    typeof payload.sub !== "string" ||
    payload.sub.length < 1 ||
    payload.sub.length > 128 ||
    payload.sub.trim() !== payload.sub
  ) {
    return { ok: false, reason: payload.sub ? "invalid_sub" : "missing_sub" };
  }
  const sub = payload.sub;

  if (payload.sts !== undefined && payload.sts !== null && payload.sts !== "active") {
    return { ok: false, reason: "inactive_session" };
  }
  if (payload.act !== undefined && payload.act !== null) {
    return { ok: false, reason: "delegated_actor_not_allowed" };
  }
  let validSid: string | undefined;
  if (payload.sid !== undefined) {
    if (
      typeof payload.sid !== "string" ||
      payload.sid.length < 1 ||
      payload.sid.length > 128 ||
      payload.sid.trim() !== payload.sid
    ) {
      return { ok: false, reason: "invalid_sid" };
    }
    validSid = payload.sid;
  }
  if (options?.requireActiveSession === true && !validSid) {
    return { ok: false, reason: "missing_sid" };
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
  const jwksCacheEntry = clerkJwksCache.get(jwksUrl);
  for (const jwk of candidateKeys.slice(0, 10)) {
    try {
      const keyCacheId = `${jwk.kid ?? ""}|${jwk.n ?? ""}|${jwk.e ?? ""}`;
      let cryptoKey = jwksCacheEntry?.importedKeys.get(keyCacheId);
      if (!cryptoKey) {
        cryptoKey = await crypto.subtle.importKey(
          "jwk",
          { kty: "RSA", n: jwk.n, e: jwk.e, alg: "RS256", ext: true },
          { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
          false,
          ["verify"]
        );
        jwksCacheEntry?.importedKeys.set(keyCacheId, cryptoKey);
      }
      const valid = await crypto.subtle.verify(
        "RSASSA-PKCS1-v1_5",
        cryptoKey,
        signatureBytes,
        signingInput
      );
      if (valid) {
        return {
          ok: true,
          sub,
          iss: tokenIssuer || undefined,
          sid: validSid,
          activeSession: Boolean(validSid),
        };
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

  // An index can outlive its owner during revocation or account erasure.
  // Only a unique, current owner record confers authority and scopes.
  const userId = sanitizeUserKey(indexEntry.user_id);
  if (userId !== indexEntry.user_id || typeof indexEntry.token_id !== "string" || !indexEntry.token_id.trim()) {
    return { ok: false };
  }
  const userRecords = await readUserTokens(env.CONTENT_BUCKET, userId);
  const matches = userRecords.filter((r) => r.token_hash === tokenHash || r.id === indexEntry.token_id);
  const record = matches[0];
  if (
    matches.length !== 1 ||
    !record ||
    record.token_hash !== tokenHash ||
    record.id !== indexEntry.token_id ||
    record.revoked_at !== null ||
    !Array.isArray(record.scopes) ||
    !record.scopes.length ||
    !record.scopes.every((scope) => typeof scope === "string" && scope.trim().length > 0)
  ) {
    return { ok: false };
  }

  // Historical entries stay intact and can still be listed/revoked. Retired-only
  // scopes can no longer authenticate, even if a secondary index outlives them.
  const scopes = record.scopes.filter(scope => ACTIVE_TOKEN_SCOPES.has(scope));
  if (!scopes.length) return { ok: false };
  return { ok: true, userId, tokenId: record.id, scopes };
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

    const verifiedJwt = await verifyClerkJWT(token, env, { requireActiveSession: true });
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

  // A stale request must not silently become the more powerful default read/write pair.
  if (parsed.data.scopes !== undefined && !Array.isArray(parsed.data.scopes)) {
    return jsonResponse({ok:false,code:"INVALID_REQUEST",message:"Expected a list of token scopes."},400);
  }
  if (Array.isArray(parsed.data.scopes) && parsed.data.scopes.some(v => retiredScope(String(v)))) {
    return retiredIntegration();
  }
  const requestedScopes = Array.isArray(parsed.data.scopes)
    ? parsed.data.scopes.map((s) => String(s).trim().toLowerCase()).filter((s) => ACTIVE_TOKEN_SCOPES.has(s))
    : [];
  if (parsed.data.scopes?.length && !requestedScopes.length) {
    return jsonResponse({ok:false,code:"INVALID_REQUEST",message:"No supported token scope."},400);
  }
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

export async function handleIntegrationsRoute(
  request: Request,
  env: IntegrationsEnv,
  forwardingOptions?: ForwardingInboxOptions
): Promise<Response | null> {
  const url = new URL(request.url);
  let path: string;
  try {
    path = decodeURIComponent(url.pathname).replace(/\/+$/, "");
  } catch {
    return jsonResponse({ ok: false, code: "INVALID_PATH", message: "Invalid request path." }, 400);
  }

  if (request.method === "POST" && path === "/v1/integrations/kindle/send") {
    return retiredIntegration();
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
    return handleForwardingInbox(request, env, forwardingOptions);
  }
  if (request.method === "POST" && path === "/v1/integrations/sync/notion") {
    return retiredIntegration();
  }
  if (request.method === "POST" && path === "/v1/integrations/sync/notion/import") {
    return retiredIntegration();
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
    const tokenId = path.slice("/v1/integrations/tokens/".length);
    return handleRevokeApiToken(request, env, tokenId);
  }

  return null;
}
