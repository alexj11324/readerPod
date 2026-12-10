import { Container, getContainer } from "@cloudflare/containers";
import {
  handleIngestionQueue,
  RssIngestionWorkflow,
  type ImportJobQueueMessage,
  type IngestionEnv,
  type IngestionQueueMessage,
} from "../workflows/rss-ingestion";
import {
  renderEmailTemplate,
  type EmailTemplateName,
  type EmailTemplatePayloads,
} from "./email-templates";
import { handlePloySiteProxy, isBackendReservedPath } from "./ploy-proxy";
import { handleEntityResolve } from "./entity-resolver";
import {
  handleAuthorArticlesPage,
  handleAuthorAvatarServe,
  handleAuthorBatchLookup,
  handleAuthorById,
  handleAuthorEnrichQueue,
  handleAuthorEnrichRequest,
  handleAuthorResolve,
  type AuthorEnrichQueueMessage,
} from "./authors";
import { normalizeRssHubBaseUrl } from "./author-rsshub";
import { RssHubContainer, stopRssHubContainer } from "./rsshub-container";
import {
  handlePublisherAssetServe,
  handlePublisherBrandEnrichPost,
  handlePublisherBrandEnrichQueue,
  handlePublisherBrandGet,
  type PublisherBrandEnrichQueueMessage,
} from "./publisher-brand";
import { handleWebExtract, isBlocklistedDomain, type WebExtractResponse } from "./extract";
import { handleFeedFetch, resolveSafeRequestId, withRequestIdHeader } from "./feed-fetch";
import { handleClassifyArticle } from "./classify";
import {
  extractPersonalApiToken,
  handleInboundForwardedEmail,
  handleIntegrationsRoute,
  hasValidInternalWorkerSecret,
  isPersonalApiTokenValue,
  resetClerkJwksCacheForTests,
  setClerkJwtVerifierForTests,
  verifyClerkJWT,
  verifyPersonalApiToken,
  type InboundEmailMessage,
  type IntegrationsEnv,
} from "./integrations";
import { capturePostHogEvent } from "./authors";
import { runApifyGoogleSearch, type SearchResultItem } from "./apify";
import { handleListDynamicVoices } from "./voices";
import { handleFolioSseStream } from "./folio-stream";
import { generateArticleSummary, handleAISummarySseStream } from "./ai/summary";
import { edgeAIGatewayMetadata, type EdgeVertexAIGatewayTrigger } from "./ai/gateway-metadata";
import { handleCachedSttTranscribe } from "./stt-proxy";
import { handleOpsCanary, runScheduledSyntheticCanary } from "./canary";
import { normalizeCacheText, scheduleR2Write, sha256Hex } from "./r2-cache";
import {
  handleDiscoverFeed,
  handleDiscoverRelated,
  handleDiscoverSectionPage,
  handleDiscoverSignals,
  mergeBackendPersonalizedDiscoverFeed,
  normalizeBackendDiscoverSectionPayload,
  CURATED_DISCOVER_SOURCES,
  isDailyDiscoverRunDue,
  refreshDiscoverCatalog,
} from "./discover";
import {
  DISCOVER_PREWARM_DISABLED_REASON,
  drainLegacyPrewarmMessages,
  type DiscoverPrewarmQueueMessage,
} from "./discover-prewarm";
import {
  handleDiscoverMetadataEnrichQueue,
  type DiscoverMetadataEnrichQueueMessage,
} from "./discover-metadata";
import {
  enqueueDiscoverUserSignal,
  handleDiscoverCatalogPgSyncQueue,
  handleDiscoverUserSignalQueue,
  reconcileDiscoverCatalogPgSync,
  type DiscoverCatalogPgSyncQueueMessage,
  type DiscoverUserSignalQueueMessage,
} from "./discover-catalog-sync";
import type { AiBindingLike } from "./jev";
import {
  admitEdgeFishTtsCall,
  admitEdgeVertexCall,
  EdgeBudgetAdmissionError,
  type CostGuardEnv,
} from "./cost-budget-guard";
import {
  parseMarkdownToCanonicalDocument,
  verifyMarkdownMarkerIntegrity,
  type MarkdownSidecar,
} from "./markdown-content";
import {
  BLOCK_TRANSLATION_SCHEMA,
  FOLIO_QA_PROMPT_VERSION,
  FOLIO_SUMMARY_PROMPT_VERSION,
  NO_TRANSLATION_NEEDED_SENTINEL,
  STREAM_BATCH_SEPARATOR,
  TRANSLATION_PROMPT_VERSION,
  buildBlockTranslationSystemInstruction,
  buildBlockTranslationUserPrompt,
  buildFolioQaSystemInstruction,
  buildStreamTranslationSystemInstruction,
  buildStreamTranslationUserPrompt,
  buildSummarySystemInstruction,
  type TranslationContentFormat,
} from "./prompts";

export interface Env
  extends Omit<IngestionEnv, "IMPORT_QUEUE">,
    Omit<IntegrationsEnv, "CONTENT_BUCKET">,
    CostGuardEnv {
  IMPORT_QUEUE: Queue<
    | ImportJobQueueMessage
    | AuthorEnrichQueueMessage
    | PublisherBrandEnrichQueueMessage
    | DiscoverMetadataEnrichQueueMessage
    | DiscoverCatalogPgSyncQueueMessage
    | DiscoverUserSignalQueueMessage
  >;
  DJANGO_BACKEND: DurableObjectNamespace<DjangoBackendContainer>;
  RSSHUB_CONTAINER?: DurableObjectNamespace<RssHubContainer>;
  RSSHUB_KEEP_WARM?: boolean;
  AI?: AiBindingLike;
  EMAIL?: SendEmail;
  INTERNAL_WORKER_SECRET?: string;
  WORKER_SHARED_SECRET?: string;
  PUBLIC_API_ORIGIN?: string;
  RSSHUB_BASE_URL?: string;
  CLERK_ISSUER?: string;
  CLERK_JWKS_URL?: string;
  CLOUDFLARE_R2_BUCKET?: string;
  CLOUDFLARE_R2_ENDPOINT?: string;
  CLOUDFLARE_R2_ACCESS_KEY_ID?: string;
  CLOUDFLARE_R2_SECRET_ACCESS_KEY?: string;
  DJANGO_AUTO_MIGRATE?: string;
  DATABASE_URL?: string;
  POSTHOG_PROJECT_TOKEN?: string;
  POSTHOG_HOST?: string;
  CF_ACCOUNT_ID?: string;
  CF_AI_GATEWAY_ACCOUNT_ID?: string;
  CF_AIG_GATEWAY_ID?: string;
  CF_AI_GATEWAY_ID?: string;
  CF_AIG_TOKEN?: string;
  CF_AIG_BYOK_ALIAS?: string;
  CF_AIG_FIRECRAWL_PROVIDER?: string;
  PUBLISHER_BRAND_FIRECRAWL_ENABLED?: string;
  CF_VERTEX_PROJECT_ID?: string;
  CF_VERTEX_REGION?: string;
  CF_VERTEX_HEDGE_REGION?: string;
  TRANSLATION_HEDGE_DELAY_MS?: string;
  FOLIO_HEDGE_DELAY_MS?: string;
  AI_GATEWAY_MODEL?: string;
  FISH_TTS_MODEL?: string;
  FISH_TTS_HEDGE_DELAY_MS?: string;
  MIMO_TTS_MODEL?: string;
  APIFY_API_TOKEN?: string;
  EXA_API_KEY?: string;
  FIRECRAWL_API_KEY?: string;
  FIRECRAWL_LOCAL_URL?: string;
  FIRECRAWL_LOCAL_TOKEN?: string;
  CF_BROWSER_RUN_URL?: string;
  CF_BROWSER_RUN_TOKEN?: string;
  ALLOW_PAID_EXTRACTION_FALLBACK?: string;
  DISCOVER_ALLOW_PAID_SEARCH?: string;
  TYPESAFE_API_KEY?: string;
  JEV_MODEL?: string;
  JEV_BASE_URL?: string;
  JEV_MONTHLY_BUDGET_USD?: string;
  DISCOVER_JEV_PERSONALIZED_RERANK?: string;
  EXTRACTION_DOMAIN_BLOCKLIST?: string;
  EXTRACTION_BLOCKLIST_EXTRA?: string;
  PAYWALL_ALLOWLIST_DOMAINS?: string;
  EDGE_REQUIRE_AUTH?: string;
  EDGE_RATE_LIMIT_MAX_PER_MIN?: string;
  GOOGLE_DISCOVERY_ENGINE_PROJECT_ID?: string;
  GOOGLE_DISCOVERY_ENGINE_ACCESS_TOKEN?: string;
  GOOGLE_RANKING_API_KEY?: string;
  PLOY_SITE_ORIGIN?: string;
}

const RATE_LIMIT_WINDOW_MS = 60_000;
const RATE_LIMIT_MAX_KEYS = 2_000;
const DEFAULT_ROUTE_LIMITS: Record<string, number> = {
  extract: 30,
  translation: 40,
  coreader: 25,
  entities: 40,
  classify: 40,
  integrations: 40,
  authors: 40,
  publishers: 40,
  feeds: 60,
};

const edgeRateLimitBuckets = new Map<string, number[]>();

export function resetEdgeRateLimitStoreForTests(): void {
  edgeRateLimitBuckets.clear();
}

function getClientIp(request: Request): string {
  const cfIp = (request.headers.get("CF-Connecting-IP") || "").trim();
  if (cfIp) return cfIp;
  const xff = (request.headers.get("X-Forwarded-For") || "").split(",")[0]?.trim() || "";
  if (xff) return xff;
  return "unknown";
}

export { resetClerkJwksCacheForTests, setClerkJwtVerifierForTests, verifyClerkJWT };

type ContainerFetchHook = (request: Request, env: Env) => Promise<Response>;
let containerFetchOverride: ContainerFetchHook | null = null;

export function setContainerFetchForTests(fetcher: ContainerFetchHook | null): void {
  containerFetchOverride = fetcher;
}

function getConfiguredWorkerSecret(
  env: Pick<Env, "WORKER_SHARED_SECRET" | "INTERNAL_WORKER_SECRET">
): string {
  return (env.WORKER_SHARED_SECRET || env.INTERNAL_WORKER_SECRET || "").trim();
}

function fetchDjangoContainer(env: Env, request: Request): Promise<Response> {
  if (containerFetchOverride) {
    return containerFetchOverride(request, env);
  }
  const container = getContainer(env.DJANGO_BACKEND, "primary");
  return container.fetch(request);
}

function hasValidWorkerSecret(request: Request, env: Env): boolean {
  return hasValidInternalWorkerSecret(request, env);
}

export async function verifyOptionalEdgeAuth(
  request: Request,
  env: Env,
  preverifiedApiUserId?: string
): Promise<
  | {
      ok: true;
      trustedWorker: boolean;
      userId?: string;
      authType?: "worker_secret" | "personal_api_token" | "bearer" | "anonymous";
    }
  | { ok: false; response: Response }
> {
  if (hasValidWorkerSecret(request, env)) {
    return { ok: true, trustedWorker: true, authType: "worker_secret" };
  }

  const requireStrictAuth = (env.EDGE_REQUIRE_AUTH || "").trim().toLowerCase() === "true";
  const authHeader = (request.headers.get("Authorization") || "").trim();
  if (authHeader) {
    const match = /^Bearer\s+([A-Za-z0-9._~+/=-]{8,})$/i.exec(authHeader);
    if (!match) {
      return {
        ok: false,
        response: Response.json(
          { code: "UNAUTHORIZED", message: "Malformed Authorization Bearer token" },
          { status: 401, headers: { "WWW-Authenticate": 'Bearer error="invalid_token"' } }
        ),
      };
    }

    const token = match[1].trim();
    if (isPersonalApiTokenValue(token)) {
      if (preverifiedApiUserId) {
        return {
          ok: true,
          trustedWorker: false,
          userId: preverifiedApiUserId,
          authType: "personal_api_token",
        };
      }
      const verified = await verifyPersonalApiToken(request, env);
      if (!verified.ok || !verified.userId) {
        return {
          ok: false,
          response: Response.json(
            { code: "UNAUTHORIZED", message: "Invalid or revoked personal API token" },
            {
              status: 401,
              headers: {
                "WWW-Authenticate": 'Bearer error="invalid_token"',
                "Cache-Control": "no-store",
              },
            }
          ),
        };
      }
      return {
        ok: true,
        trustedWorker: false,
        userId: verified.userId,
        authType: "personal_api_token",
      };
    }

    if (requireStrictAuth) {
      const verifiedJwt = await verifyClerkJWT(token, env);
      if (!verifiedJwt.ok || !verifiedJwt.sub) {
        const code = verifiedJwt.reason === "token_expired" ? "TOKEN_EXPIRED" : "UNAUTHORIZED";
        const message =
          verifiedJwt.reason === "token_expired"
            ? "Authorization token has expired"
            : "Invalid or unverified Clerk JWT";
        return {
          ok: false,
          response: Response.json(
            { code, message },
            {
              status: 401,
              headers: {
                "WWW-Authenticate": 'Bearer error="invalid_token"',
                "Cache-Control": "no-store",
              },
            }
          ),
        };
      }
      return {
        ok: true,
        trustedWorker: false,
        userId: verifiedJwt.sub,
        authType: "bearer",
      };
    }

    return { ok: true, trustedWorker: false, authType: "bearer" };
  }

  if (requireStrictAuth) {
    return {
      ok: false,
      response: Response.json(
        { code: "UNAUTHORIZED", message: "Bearer token or X-Worker-Secret is required" },
        { status: 401, headers: { "WWW-Authenticate": "Bearer" } }
      ),
    };
  }

  return { ok: true, trustedWorker: false, authType: "anonymous" };
}

export function buildContainerForwardRequest(
  request: Request,
  options: {
    pathname?: string;
    verifiedApiUserId?: string;
    workerSecret?: string;
    attachWorkerSecret?: boolean;
    bodyOverride?: string;
  } = {}
): Request {
  const targetUrl = new URL(request.url);
  if (options.pathname) {
    targetUrl.pathname = options.pathname;
  }
  const headers = new Headers(request.headers);
  headers.delete("X-ReaderPod-Api-User-Id");
  headers.delete("X-Worker-Secret");
  headers.set("X-Request-Id", resolveSafeRequestId(request));
  const workerSecret = (options.workerSecret || "").trim();
  if (options.verifiedApiUserId) {
    headers.set("X-ReaderPod-Api-User-Id", options.verifiedApiUserId);
    if (workerSecret) {
      headers.set("X-Worker-Secret", workerSecret);
    }
  } else if (options.attachWorkerSecret && workerSecret) {
    headers.set("X-Worker-Secret", workerSecret);
  }
  const init: RequestInit & { duplex?: "half" } = {
    method: request.method,
    headers,
  };
  if (options.bodyOverride !== undefined) {
    headers.set("Content-Type", "application/json");
    headers.delete("Content-Length");
    init.body = options.bodyOverride;
  } else if (request.method !== "GET" && request.method !== "HEAD" && request.body !== null) {
    init.body = request.body;
    init.duplex = "half";
  }
  return new Request(targetUrl.toString(), init);
}

async function resolveDiscoverSignalUserId(
  request: Request,
  env: Env,
  verifiedApiUserId?: string
): Promise<string | undefined> {
  if (verifiedApiUserId) return verifiedApiUserId;
  const authHeader = (request.headers.get("Authorization") || "").trim();
  const match = /^Bearer\s+([A-Za-z0-9._~+/=-]{8,})$/i.exec(authHeader);
  if (!match) return undefined;
  const token = match[1].trim();
  if (isPersonalApiTokenValue(token)) return undefined;
  const verified = await verifyClerkJWT(token, env);
  return verified.ok && verified.sub ? verified.sub : undefined;
}


async function discoverRequestWithVerifiedUser(request: Request, verifiedUserId?: string): Promise<Request> {
  const targetUrl = new URL(request.url);
  if (request.method === "GET" || request.method === "HEAD") {
    if (verifiedUserId) {
      targetUrl.searchParams.set("user_id", verifiedUserId);
    } else {
      targetUrl.searchParams.delete("user_id");
    }
    return new Request(targetUrl.toString(), request);
  }

  const bodyText = await request.text();
  let nextBody = bodyText;
  try {
    const parsed = JSON.parse(bodyText) as unknown;
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
      const mutable = parsed as Record<string, unknown>;
      if (verifiedUserId) {
        mutable.user_id = verifiedUserId;
      } else {
        delete mutable.user_id;
      }
      nextBody = JSON.stringify(mutable);
    }
  } catch {
    // Malformed JSON remains malformed for the route's normal validation path.
  }
  return new Request(targetUrl.toString(), {
    method: request.method,
    headers: request.headers,
    body: nextBody,
  });
}

const PREEXTRACTED_ALLOWED_BLOCK_TYPES = new Set([
  "heading",
  "paragraph",
  "blockquote",
  "list_item",
  "code",
  "table",
  "formula",
  "image",
  "cover",
  "video",
  "tweet",
  "divider",
]);

const EDGE_IMPORT_PREEXTRACT_TIMEOUT_MS = 8_000;

function inferPreextractedLanguage(blocks: Array<{ plain_text?: string }>, title?: string): string {
  const sample = blocks
    .slice(0, 20)
    .map((b) => b.plain_text || "")
    .join(" ")
    .trim() || (title || "");
  if (!sample) return "en";
  const cjkMatches = sample.match(/[\u4e00-\u9fff]/g);
  const cjkCount = cjkMatches ? cjkMatches.length : 0;
  return cjkCount >= Math.max(8, Math.floor(sample.length * 0.12)) ? "zh-Hans" : "en";
}

export async function handleLibraryImportWithEdgeSSOT(
  request: Request,
  env: Env,
  ctx?: ExecutionContext,
  verifiedApiUserId?: string
): Promise<Response> {
  const workerSecret = getConfiguredWorkerSecret(env);
  const rawBody = await request.text();
  let parsedBody: Record<string, unknown> | null = null;
  try {
    const candidate = JSON.parse(rawBody);
    if (candidate && typeof candidate === "object" && !Array.isArray(candidate)) {
      parsedBody = candidate as Record<string, unknown>;
    }
  } catch {
    parsedBody = null;
  }

  if (!parsedBody) {
    return fetchDjangoContainer(
      env,
      buildContainerForwardRequest(request, {
        verifiedApiUserId,
        workerSecret,
        bodyOverride: rawBody,
      })
    );
  }

  const callerIsTrustedWorker = hasValidWorkerSecret(request, env);
  if (!callerIsTrustedWorker && "preextracted_content" in parsedBody) {
    // Never trust client-supplied Zone A preextracted payloads from public callers
    delete parsedBody.preextracted_content;
  }

  const rawUrl = typeof parsedBody.url === "string" ? parsedBody.url.trim() : "";
  const savedVia = typeof parsedBody.saved_via === "string" ? parsedBody.saved_via.trim() : "";
  const alreadyHasPreextracted = Boolean(parsedBody.preextracted_content);
  let attachWorkerSecret = callerIsTrustedWorker && alreadyHasPreextracted;

  let isPublicHttpUrl = false;
  if (rawUrl) {
    try {
      const u = new URL(rawUrl);
      isPublicHttpUrl = u.protocol === "http:" || u.protocol === "https:";
    } catch {
      isPublicHttpUrl = false;
    }
  }

  // ADR-0019 SSOT: Pre-extract public imports in-process with Edge Defuddle/Readability/FxTwitter
  // so Django persists canonical cover/image/prose blocks directly without a conflicting BS4 scrape.
  // Zone C private captures (`authorized_web`) bypass Edge pre-extraction completely.
  if (isPublicHttpUrl && savedVia !== "authorized_web" && !alreadyHasPreextracted) {
    let timeoutHandle: ReturnType<typeof setTimeout> | undefined;
    try {
      const extractReq = new Request("https://internal.readerpod.local/v1/extract", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: rawUrl, context: "import" }),
      });
      const timeoutPromise = new Promise<null>((resolve) => {
        timeoutHandle = setTimeout(() => resolve(null), EDGE_IMPORT_PREEXTRACT_TIMEOUT_MS);
      });
      const extractResp = await Promise.race<Response | null>([
        handleWebExtract(extractReq, env, ctx),
        timeoutPromise,
      ]);

      if (extractResp && extractResp.ok) {
        const extracted = (await extractResp.json()) as WebExtractResponse;
        const resolvedCanonicalUrl =
          typeof extracted.canonical_url === "string" ? extracted.canonical_url.trim() : "";
        if (resolvedCanonicalUrl && resolvedCanonicalUrl !== rawUrl) {
          try {
            const resolvedParsed = new URL(resolvedCanonicalUrl);
            if (resolvedParsed.protocol === "http:" || resolvedParsed.protocol === "https:") {
              parsedBody.url = resolvedParsed.toString();
              if (!parsedBody.original_url) {
                parsedBody.original_url = rawUrl;
              }
            }
          } catch {
            // Keep rawUrl if canonical_url is malformed
          }
        }

        const normalizedBlocks = (Array.isArray(extracted.blocks) ? extracted.blocks : [])
          .filter((b) => PREEXTRACTED_ALLOWED_BLOCK_TYPES.has(b.block_type))
          .map((b, idx) => ({
            locator_id: b.locator_id,
            position: typeof b.position === "number" ? b.position : idx,
            block_type: b.block_type,
            level: b.level ?? null,
            plain_text: typeof b.plain_text === "string" ? b.plain_text : "",
            media_ref: b.media_ref ?? b.image_url ?? b.poster ?? null,
            ...(Array.isArray(b.rich_spans) && b.rich_spans.length > 0 ? { rich_spans: b.rich_spans } : {}),
            ...(b.media_meta ? { media_meta: b.media_meta } : {}),
            ...(b.block_type === "video"
              ? {
                  type: b.type ?? ("video" as const),
                  video_url: b.video_url ?? null,
                  embed_url: b.embed_url ?? null,
                  poster: b.poster ?? b.media_ref ?? b.image_url ?? null,
                  image_url: b.image_url ?? b.poster ?? b.media_ref ?? null,
                  duration_seconds: b.duration_seconds ?? null,
                  provider: b.provider ?? null,
                }
              : {}),
          }));

        const accessState =
          extracted.access_state === "paywall_preview" || extracted.access_state === "paywall_direct"
            ? "paywall_preview"
            : extracted.access_state === "partial_extraction"
              ? "partial_extraction"
              : extracted.access_state === "fetch_failed"
                ? "fetch_failed"
                : "public_full";
        const isTerminalNonFullState =
          accessState === "paywall_preview" ||
          accessState === "partial_extraction" ||
          accessState === "fetch_failed";

        if (normalizedBlocks.length > 0 || isTerminalNonFullState) {
          parsedBody.preextracted_content = {
            title: extracted.title || null,
            authors: Array.isArray(extracted.authors) ? extracted.authors : [],
            published_at: extracted.published_at || null,
            detected_language: inferPreextractedLanguage(normalizedBlocks, extracted.title),
            access_state: accessState,
            fallback_reason:
              extracted.fallback_reason ||
              (extracted.paywall_policy === "allowlist_handoff"
                ? "paywall_allowlist_handoff"
                : null),
            word_count: extracted.quality_signals?.word_count ?? null,
            hero_image_url: extracted.hero_image_url || null,
            extractor_provider: extracted.extractor_provider || "dom_defuddle",
            ...(extracted.content_format ? { content_format: extracted.content_format } : {}),
            ...(typeof extracted.markdown_body === "string"
              ? { markdown_body: extracted.markdown_body }
              : {}),
            ...(typeof extracted.content_sha256 === "string"
              ? { content_sha256: extracted.content_sha256 }
              : {}),
            ...(extracted.sidecar ? { sidecar: extracted.sidecar } : {}),
            blocks: normalizedBlocks,
          };
          attachWorkerSecret = true;
        }
      }
    } catch {
      // Non-fatal: fall through cleanly so Django's fallback extractor handles the import
    } finally {
      if (timeoutHandle !== undefined) {
        clearTimeout(timeoutHandle);
      }
    }
  }

  return fetchDjangoContainer(
    env,
    buildContainerForwardRequest(request, {
      verifiedApiUserId,
      workerSecret,
      attachWorkerSecret,
      bodyOverride: JSON.stringify(parsedBody),
    })
  );
}

export function checkEdgeRateLimit(
  request: Request,
  env: Env,
  routeGroup:
    | "extract"
    | "translation"
    | "coreader"
    | "entities"
    | "classify"
    | "integrations"
    | "authors"
    | "publishers"
    | "feeds",
  nowMs: number = Date.now()
): Response | null {
  if (hasValidWorkerSecret(request, env)) {
    return null;
  }

  const configuredMax = Number.parseInt((env.EDGE_RATE_LIMIT_MAX_PER_MIN || "").trim(), 10);
  const limit =
    Number.isFinite(configuredMax) && configuredMax > 0
      ? configuredMax
      : (DEFAULT_ROUTE_LIMITS[routeGroup] ?? 30);

  const clientIp = getClientIp(request);
  const bucketKey = `${routeGroup}:${clientIp}`;
  const cutoff = nowMs - RATE_LIMIT_WINDOW_MS;

  if (edgeRateLimitBuckets.size >= RATE_LIMIT_MAX_KEYS && !edgeRateLimitBuckets.has(bucketKey)) {
    for (const [k, timestamps] of edgeRateLimitBuckets.entries()) {
      const fresh = timestamps.filter((ts) => ts > cutoff);
      if (fresh.length === 0) {
        edgeRateLimitBuckets.delete(k);
      } else {
        edgeRateLimitBuckets.set(k, fresh);
      }
    }
  }

  const existing = (edgeRateLimitBuckets.get(bucketKey) || []).filter((ts) => ts > cutoff);
  if (existing.length >= limit) {
    const oldest = existing[0] ?? nowMs;
    const retryAfterSec = Math.max(1, Math.ceil((oldest + RATE_LIMIT_WINDOW_MS - nowMs) / 1000));
    edgeRateLimitBuckets.set(bucketKey, existing);
    return Response.json(
      {
        code: "RATE_LIMIT_EXCEEDED",
        message: `Rate limit exceeded for ${routeGroup}. Retry after ${retryAfterSec}s.`,
        retry_after_seconds: retryAfterSec,
      },
      {
        status: 429,
        headers: {
          "Retry-After": String(retryAfterSec),
          "X-RateLimit-Limit": String(limit),
          "X-RateLimit-Remaining": "0",
          "X-RateLimit-Reset": String(Math.ceil((oldest + RATE_LIMIT_WINDOW_MS) / 1000)),
          "Cache-Control": "no-store",
        },
      }
    );
  }

  existing.push(nowMs);
  edgeRateLimitBuckets.set(bucketKey, existing);
  return null;
}

export function stripJsonCodeFences(raw: string): string {
  const trimmed = raw.trim();
  const fenced = /^```(?:json)?\s*([\s\S]*?)\s*```$/i.exec(trimmed);
  return fenced ? fenced[1].trim() : trimmed;
}

const VERTEX_MODEL = "gemini-3.8-flash";

export type GeminiThinkingLevel = "LOW" | "MEDIUM" | "HIGH";

const VERTEX_RETRY_BASE_DELAYS_MS = [400, 900] as const;
const VERTEX_MAX_RETRY_AFTER_MS = 3_000;

function computeVertexRetryDelayMs(attempt: number, retryAfterHeader: string | null): number {
  const raw = retryAfterHeader?.trim() || "";
  if (raw) {
    const seconds = Number(raw);
    if (Number.isFinite(seconds) && seconds >= 0 && seconds * 1000 <= VERTEX_MAX_RETRY_AFTER_MS) {
      return Math.round(seconds * 1000);
    }
    const parsedDate = Date.parse(raw);
    if (Number.isFinite(parsedDate)) {
      const deltaMs = parsedDate - Date.now();
      if (deltaMs >= 0 && deltaMs <= VERTEX_MAX_RETRY_AFTER_MS) {
        return deltaMs;
      }
    }
  }
  const baseMs = VERTEX_RETRY_BASE_DELAYS_MS[Math.min(attempt, VERTEX_RETRY_BASE_DELAYS_MS.length - 1)];
  const jitterMs = crypto.getRandomValues(new Uint32Array(1))[0] % 150;
  return baseMs + jitterMs;
}

interface GroundingSource {
  title: string;
  url: string;
}

interface VertexGeminiResult {
  text: string;
  groundingUsed: boolean;
  groundingQueries: string[];
  groundingSources: GroundingSource[];
}

interface VertexGeminiOptions {
  responseMimeType?: string;
  responseSchema?: Record<string, unknown>;
  thinkingLevel?: GeminiThinkingLevel;
  temperature?: number;
  enableGoogleSearch?: boolean;
  action?: string;
  trigger?: EdgeVertexAIGatewayTrigger;
}

export async function callVertexGeminiDetailed(
  env: Env,
  systemInstruction: string,
  userPrompt: string,
  options: VertexGeminiOptions = {}
): Promise<VertexGeminiResult> {
  const accountId = env.CF_ACCOUNT_ID || "d8f6630c7869111a5139bc5ed4d24ace";
  const gatewayId = env.CF_AIG_GATEWAY_ID || "readerpod-ai-gateway";
  const projectId = env.CF_VERTEX_PROJECT_ID || "crucial-robot-487704-q4";
  const region = env.CF_VERTEX_REGION || "global";
  const token = env.CF_AIG_TOKEN || "";
  if (!token) {
    throw new Error("CF_AIG_TOKEN is not configured");
  }

  const endpoint = `https://gateway.ai.cloudflare.com/v1/${accountId}/${gatewayId}/google-vertex-ai/v1/projects/${projectId}/locations/${region}/publishers/google/models/${VERTEX_MODEL}:generateContent`;
  const action = options.action || "edge:vertex_generate_content";
  const trigger = options.trigger || "user_tap_translate";
  const admission = admitEdgeVertexCall(env, {
    action,
    promptChars: systemInstruction.length + userPrompt.length,
    endpoint,
    trigger,
  });
  const generationConfig: Record<string, unknown> = {
    temperature: options.temperature ?? 0.15,
    thinkingConfig: { thinkingLevel: options.thinkingLevel ?? "LOW" },
  };
  if (options.responseMimeType) {
    generationConfig.responseMimeType = options.responseMimeType;
  }
  if (options.responseSchema) {
    generationConfig.responseSchema = options.responseSchema;
  }

  const requestBody: Record<string, unknown> = {
    systemInstruction: { parts: [{ text: systemInstruction }] },
    contents: [{ role: "user", parts: [{ text: userPrompt }] }],
    generationConfig,
  };
  if (options.enableGoogleSearch) {
    requestBody.tools = [{ googleSearch: {} }];
  }

  const serializedBody = JSON.stringify(requestBody);
  let resp: Response | undefined;
  try {
    for (let attempt = 0; attempt <= VERTEX_RETRY_BASE_DELAYS_MS.length; attempt += 1) {
      resp = await fetch(endpoint, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "cf-aig-authorization": `Bearer ${token}`,
          "cf-aig-metadata": edgeAIGatewayMetadata(action, trigger),
        },
        body: serializedBody,
      });

      if (resp.ok) {
        break;
      }

      const errText = await resp.text();
      const isRetryable = resp.status === 429 || resp.status === 503;
      if (isRetryable && attempt < VERTEX_RETRY_BASE_DELAYS_MS.length) {
        const delayMs = computeVertexRetryDelayMs(attempt, resp.headers.get("Retry-After"));
        if (delayMs > 0) {
          await new Promise((resolve) => setTimeout(resolve, delayMs));
        }
        continue;
      }

      throw new Error(`Vertex AI HTTP ${resp.status}: ${errText.slice(0, 300)}`);
    }

    if (!resp || !resp.ok) {
      throw new Error("Vertex AI request failed after retries");
    }
  } catch (err) {
    admission.guard.reconcile(admission.reservation.reservationId, {
      succeeded: false,
      cancelled: true,
      reason: "vertex_generate_error",
    });
    throw err;
  }
  admission.guard.reconcile(admission.reservation.reservationId, {
    succeeded: true,
    reason: "vertex_generate_ok",
  });

  const data = (await resp.json()) as {
    candidates?: Array<{
      content?: { parts?: Array<{ text?: string; thought?: boolean }> };
      groundingMetadata?: {
        webSearchQueries?: string[];
        groundingChunks?: Array<{
          web?: { uri?: string; title?: string };
        }>;
      };
    }>;
  };
  const candidate = data.candidates?.[0];
  const text =
    candidate?.content?.parts
      ?.map((p) => (p.thought === true ? "" : (p.text ?? "")))
      .join("")
      .trim() || "";
  if (!text) {
    throw new Error("Vertex AI returned empty text");
  }

  const gm = candidate?.groundingMetadata;
  const groundingQueries = Array.isArray(gm?.webSearchQueries)
    ? gm!.webSearchQueries.map((q) => q.trim()).filter(Boolean)
    : [];
  const seenUrls = new Set<string>();
  const groundingSources: GroundingSource[] = [];
  for (const chunk of gm?.groundingChunks || []) {
    const uri = (chunk.web?.uri || "").trim();
    if (!uri || seenUrls.has(uri)) continue;
    seenUrls.add(uri);
    groundingSources.push({
      title: (chunk.web?.title || uri).trim(),
      url: uri,
    });
    if (groundingSources.length >= 6) break;
  }

  return {
    text,
    groundingUsed: groundingSources.length > 0 || groundingQueries.length > 0,
    groundingQueries,
    groundingSources,
  };
}

const ALLOWED_VERTEX_REGIONS = new Set(["global", "us"]);

function sanitizeVertexRegion(raw: string | undefined): string | undefined {
  const cleaned = (raw || "").trim().toLowerCase();
  return ALLOWED_VERTEX_REGIONS.has(cleaned) ? cleaned : undefined;
}

async function callVertexGeminiStreamResponse(
  env: Env,
  systemInstruction: string,
  userPrompt: string,
  options: {
    region?: string;
    temperature?: number;
    thinkingLevel?: "LOW" | "MEDIUM" | "HIGH";
    signal?: AbortSignal;
    action?: string;
    trigger?: EdgeVertexAIGatewayTrigger;
  } = {}
): Promise<Response> {
  const accountId = env.CF_ACCOUNT_ID || "d8f6630c7869111a5139bc5ed4d24ace";
  const gatewayId = env.CF_AIG_GATEWAY_ID || "readerpod-ai-gateway";
  const projectId = env.CF_VERTEX_PROJECT_ID || "crucial-robot-487704-q4";
  const region = options.region || env.CF_VERTEX_REGION || "global";
  const token = env.CF_AIG_TOKEN || "";
  if (!token) {
    throw new Error("CF_AIG_TOKEN is not configured");
  }

  const endpoint = `https://gateway.ai.cloudflare.com/v1/${accountId}/${gatewayId}/google-vertex-ai/v1/projects/${projectId}/locations/${region}/publishers/google/models/${VERTEX_MODEL}:streamGenerateContent?alt=sse`;
  const action = options.action || "edge:vertex_stream_generate";
  const trigger = options.trigger || "user_tap_translate";
  const admission = admitEdgeVertexCall(env, {
    action,
    promptChars: systemInstruction.length + userPrompt.length,
    endpoint,
    trigger,
  });
  const requestBody = {
    systemInstruction: { parts: [{ text: systemInstruction }] },
    contents: [{ role: "user", parts: [{ text: userPrompt }] }],
    generationConfig: {
      temperature: options.temperature ?? 0.15,
      thinkingConfig: { thinkingLevel: options.thinkingLevel ?? "LOW" },
    },
  };

  let resp: Response;
  try {
    resp = await fetch(endpoint, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Accept: "text/event-stream",
        "cf-aig-authorization": `Bearer ${token}`,
        "cf-aig-skip-cache": "true",
        "cf-aig-metadata": edgeAIGatewayMetadata(action, trigger),
      },
      body: JSON.stringify(requestBody),
      signal: options.signal,
    });
  } catch (err) {
    admission.guard.reconcile(admission.reservation.reservationId, {
      succeeded: false,
      cancelled: true,
      reason: "vertex_stream_fetch_error",
    });
    throw err;
  }

  if (!resp.ok) {
    admission.guard.reconcile(admission.reservation.reservationId, {
      succeeded: false,
      cancelled: true,
      reason: `vertex_stream_http_${resp.status}`,
    });
    const errText = await resp.text().catch(() => "");
    throw new Error(`Vertex AI stream (${region}) HTTP ${resp.status}: ${errText.slice(0, 300)}`);
  }
  admission.guard.reconcile(admission.reservation.reservationId, {
    succeeded: true,
    reason: "vertex_stream_ok",
  });
  return resp;
}

const DEFAULT_STREAM_HEDGE_DELAY_MS = 2_500;
const STREAM_HEDGE_MAX_ATTEMPTS = 3;

interface HedgedVertexStreamWinner {
  reader: ReadableStreamDefaultReader<Uint8Array>;
  firstChunk: Uint8Array;
  attemptsLaunched: number;
  winnerAttempt: number;
  winnerRegion: string;
  abortWinner: () => void;
}

/**
 * Same-model hedged SSE opener for Vertex AI (`gemini-3.8-flash`).
 *
 * When a healthy replica answers in <2.5s, only 1 upstream request is ever sent (0% overhead).
 * When a request lands on a congested `locations/global` replica that stalls before emitting
 * its first chunk, parallel hedged requests on the exact same `gemini-3.8-flash` model launch
 * at T=2.5s (and T=5.5s if needed). If an attempt fails fast (e.g., 404 on a regional endpoint
 * or 503), the next attempt launches immediately without waiting for the timer.
 */
async function openHedgedVertexGeminiStream(
  env: Env,
  systemInstruction: string,
  userPrompt: string,
  options: {
    temperature?: number;
    thinkingLevel?: "LOW" | "MEDIUM" | "HIGH";
    signal?: AbortSignal;
    action?: string;
    trigger?: EdgeVertexAIGatewayTrigger;
  } = {}
): Promise<HedgedVertexStreamWinner> {
  const primaryRegion = sanitizeVertexRegion(env.CF_VERTEX_REGION) || "global";
  const defaultHedgeRegion = primaryRegion === "global" ? "us" : "global";
  const hedgeRegion = sanitizeVertexRegion(env.CF_VERTEX_HEDGE_REGION) || defaultHedgeRegion;
  const attemptRegions = [primaryRegion, hedgeRegion, primaryRegion];
  const maxAttempts = Math.min(STREAM_HEDGE_MAX_ATTEMPTS, attemptRegions.length);

  const configuredDelay = Number(env.TRANSLATION_HEDGE_DELAY_MS);
  const firstHedgeMs =
    Number.isFinite(configuredDelay) && configuredDelay >= 10 && configuredDelay <= 15_000
      ? Math.round(configuredDelay)
      : DEFAULT_STREAM_HEDGE_DELAY_MS;
  const hedgeScheduleMs = [firstHedgeMs, Math.round(firstHedgeMs * 2.2)];

  return new Promise<HedgedVertexStreamWinner>((resolve, reject) => {
    if (options.signal?.aborted) {
      reject(new Error("Client aborted before stream start"));
      return;
    }

    let settled = false;
    let nextLaunchIdx = 0;
    let attemptsLaunched = 0;
    let failedAttempts = 0;
    let lastError: unknown = new Error("Vertex AI stream failed");

    const controllers: Array<AbortController | undefined> = [];
    const readers: Array<ReadableStreamDefaultReader<Uint8Array> | undefined> = [];
    const timers: Array<ReturnType<typeof setTimeout> | undefined> = [];

    const clearAllTimers = () => {
      for (let i = 0; i < timers.length; i += 1) {
        if (timers[i] !== undefined) {
          clearTimeout(timers[i]);
          timers[i] = undefined;
        }
      }
    };

    const abortAllExcept = (winnerIdx: number) => {
      for (let i = 0; i < controllers.length; i += 1) {
        if (i === winnerIdx) continue;
        try {
          controllers[i]?.abort();
        } catch {
          // Ignore abort errors
        }
        const loserReader = readers[i];
        if (loserReader) {
          readers[i] = undefined;
          loserReader.cancel().catch(() => {});
        }
      }
    };

    const onClientAbort = () => {
      if (settled) return;
      settled = true;
      clearAllTimers();
      abortAllExcept(-1);
      reject(new Error("Client aborted"));
    };
    options.signal?.addEventListener("abort", onClientAbort, { once: true });

    const launchNext = () => {
      if (settled || options.signal?.aborted || nextLaunchIdx >= maxAttempts) {
        return;
      }
      const attemptIdx = nextLaunchIdx;
      const attemptRegion = attemptRegions[attemptIdx] || primaryRegion;
      nextLaunchIdx += 1;
      attemptsLaunched += 1;

      if (attemptIdx > 0 && timers[attemptIdx - 1] !== undefined) {
        clearTimeout(timers[attemptIdx - 1]);
        timers[attemptIdx - 1] = undefined;
      }

      const ctrl = new AbortController();
      controllers[attemptIdx] = ctrl;

      void (async () => {
        let localReader: ReadableStreamDefaultReader<Uint8Array> | undefined;
        try {
          const resp = await callVertexGeminiStreamResponse(env, systemInstruction, userPrompt, {
            region: attemptRegion,
            temperature: options.temperature,
            thinkingLevel: options.thinkingLevel,
            signal: ctrl.signal,
            action: options.action,
            trigger: options.trigger,
          });
          localReader = resp.body?.getReader();
          if (!localReader) {
            throw new Error("Vertex AI stream missing response body");
          }
          readers[attemptIdx] = localReader;

          let firstChunk: Uint8Array | null = null;
          while (!settled && !ctrl.signal.aborted) {
            const { done, value } = await localReader.read();
            if (done) break;
            if (value && value.byteLength > 0) {
              firstChunk = value;
              break;
            }
          }

          if (!firstChunk) {
            throw new Error("Vertex AI stream closed before emitting first chunk");
          }

          if (settled || options.signal?.aborted) {
            ctrl.abort();
            localReader.cancel().catch(() => {});
            return;
          }

          settled = true;
          clearAllTimers();
          options.signal?.removeEventListener("abort", onClientAbort);
          abortAllExcept(attemptIdx);
          resolve({
            reader: localReader,
            firstChunk,
            attemptsLaunched,
            winnerAttempt: attemptIdx + 1,
            winnerRegion: attemptRegion,
            abortWinner: () => {
              try {
                ctrl.abort();
              } catch {
                // Ignore abort errors
              }
            },
          });
        } catch (err) {
          if (localReader && readers[attemptIdx] === localReader) {
            readers[attemptIdx] = undefined;
            localReader.cancel().catch(() => {});
          }
          if (settled) return;
          failedAttempts += 1;
          lastError = err;
          if (nextLaunchIdx < maxAttempts) {
            // Do not wait for the hedge timer when an attempt fails fast (e.g. HTTP 404/429/503)
            launchNext();
          } else if (failedAttempts >= attemptsLaunched) {
            settled = true;
            clearAllTimers();
            options.signal?.removeEventListener("abort", onClientAbort);
            reject(lastError);
          }
        }
      })();
    };

    // Attempt 1 starts immediately; hedges fire only if no first chunk arrives within the schedule.
    launchNext();
    for (let h = 0; h < hedgeScheduleMs.length && h + 1 < maxAttempts; h += 1) {
      timers[h] = setTimeout(() => {
        timers[h] = undefined;
        launchNext();
      }, hedgeScheduleMs[h]);
    }
  });
}

async function callVertexGemini(
  env: Env,
  systemInstruction: string,
  userPrompt: string,
  responseMimeType: string = "application/json",
  responseSchema?: Record<string, unknown>,
  thinkingLevel: GeminiThinkingLevel = "LOW",
  attribution: Pick<VertexGeminiOptions, "action" | "trigger"> = {}
): Promise<string> {
  const result = await callVertexGeminiDetailed(env, systemInstruction, userPrompt, {
    responseMimeType,
    responseSchema,
    thinkingLevel,
    action: attribution.action,
    trigger: attribution.trigger,
  });
  return result.text;
}

export function isTranslationQualityValid(
  sourceText: string,
  translatedText: string,
  targetLang: string
): boolean {
  const src = sourceText.trim();
  const dst = translatedText.trim();
  if (!dst) return false;

  const latinCount = (src.match(/[A-Za-z]/g) || []).length;
  // 1. Target script check (prevent returning untranslated English when translating to CJK/JA/KO)
  if (latinCount >= 12) {
    if (targetLang.startsWith("zh")) {
      const hanCount = (dst.match(/[\u4e00-\u9fff]/g) || []).length;
      if (hanCount < 2) return false;
    } else if (targetLang === "ja") {
      const jpCount = (dst.match(/[\u3040-\u30ff\u4e00-\u9fff]/g) || []).length;
      if (jpCount < 2) return false;
    } else if (targetLang === "ko") {
      const koCount = (dst.match(/[\uac00-\ud7af]/g) || []).length;
      if (koCount < 2) return false;
    }
  }

  // 2. Anti-summarization & anti-bloat length ratio check for non-trivial paragraphs
  if (src.length >= 120) {
    const ratio = dst.length / src.length;
    if (targetLang.startsWith("zh") || targetLang === "ja" || targetLang === "ko") {
      // English -> CJK typically compresses to ~0.25x-0.55x chars; reject <0.12x (summarized/omitted) or >1.4x (hallucinated bloat)
      if (ratio < 0.12 || ratio > 1.4) return false;
    } else {
      if (ratio < 0.25 || ratio > 2.5) return false;
    }
  }

  return true;
}

export async function computeTranslationCacheKeys(params: {
  targetLang: string;
  text: string;
  contentFormat?: TranslationContentFormat;
  articleTitle?: string;
  articleContext?: string;
  promptVersion?: string;
  model?: string;
}): Promise<{ v2Key: string; v1Key: string; contextDigest: string }> {
  const contentFormat: TranslationContentFormat =
    params.contentFormat === "markdown_v1" ? "markdown_v1" : "plain";
  const promptVersion = params.promptVersion || TRANSLATION_PROMPT_VERSION;
  const model = params.model || VERTEX_MODEL;
  const normalizedText = normalizeCacheText(params.text);
  const titleNorm = normalizeCacheText(params.articleTitle || "");
  const contextNorm = normalizeCacheText((params.articleContext || "").slice(0, 2000));
  const contextDigest =
    titleNorm || contextNorm
      ? (await sha256Hex(`${titleNorm}\n${contextNorm}`)).slice(0, 16)
      : "none";

  const v2Hash = await sha256Hex(
    `${contentFormat}|${promptVersion}|${model}|${params.targetLang}|${contextDigest}|${normalizedText}`
  );
  const v1Hash = await sha256Hex(`${params.targetLang}\n${normalizedText}`);

  return {
    v2Key: `cache/translations/v2/${params.targetLang}/${v2Hash}.json`,
    v1Key: `cache/translations/v1/${params.targetLang}/${v1Hash}.json`,
    contextDigest,
  };
}

function resolveValidatedTranslation(
  sourceText: string,
  rawCandidate: string,
  targetLang: string,
  contentFormat: TranslationContentFormat
): { ok: boolean; text: string; reason?: string } {
  const candidate = rawCandidate.trim();
  if (!candidate) {
    return { ok: false, text: "", reason: "empty_translation" };
  }

  // Handle NO_TRANSLATION_NEEDED sentinel gracefully when source is already valid in targetLang
  const effectiveText =
    candidate === NO_TRANSLATION_NEEDED_SENTINEL ? sourceText.trim() : candidate;

  if (!isTranslationQualityValid(sourceText, effectiveText, targetLang)) {
    return { ok: false, text: "", reason: "quality_check_failed" };
  }

  const markerCheck = verifyMarkdownMarkerIntegrity(sourceText, effectiveText);
  if (!markerCheck.ok) {
    return { ok: false, text: "", reason: markerCheck.reason || "marker_integrity_failed" };
  }

  // In plain mode, verifyMarkdownMarkerIntegrity already protects against broken Markdown markers
  // without false positives on plain prose; in markdown_v1 mode it enforces full link/code/math/emphasis parity.
  void contentFormat;
  return { ok: true, text: effectiveText };
}

async function lookupTranslationCacheWithFallback(params: {
  bucket: R2Bucket;
  ctx?: Pick<ExecutionContext, "waitUntil">;
  block: { locator_id: string; text: string };
  targetLang: string;
  contentFormat: TranslationContentFormat;
  v2Key: string;
  v1Key: string;
}): Promise<string | null> {
  const { bucket, ctx, block, targetLang, contentFormat, v2Key, v1Key } = params;

  // 1. Primary v2 key lookup
  try {
    const cachedV2 = await bucket.get(v2Key);
    if (cachedV2) {
      const parsed = (await cachedV2.json()) as { translated_text?: string };
      const candidate = (parsed.translated_text || "").trim();
      const validated = resolveValidatedTranslation(block.text, candidate, targetLang, contentFormat);
      if (validated.ok) {
        return validated.text;
      }
      // Poisoned v2 cache hit: evict and bypass cleanly
      await scheduleR2Write(ctx, bucket.delete(v2Key));
    }
  } catch {
    // Fall through cleanly on transient R2 read error
  }

  // 2. Read-only v1 fallback (preserves existing historical entries with zero re-translation)
  try {
    const cachedV1 = await bucket.get(v1Key);
    if (cachedV1) {
      const parsed = (await cachedV1.json()) as { translated_text?: string };
      const candidate = (parsed.translated_text || "").trim();
      if (!isTranslationQualityValid(block.text, candidate, targetLang)) {
        // Poisoned v1 entry: evict and bypass cleanly
        await scheduleR2Write(ctx, bucket.delete(v1Key));
        return null;
      }
      const markerCheck = verifyMarkdownMarkerIntegrity(block.text, candidate);
      if (markerCheck.ok) {
        return candidate;
      }
      // Valid plain v1 entry lacking Markdown markers for a markdown_v1 request:
      // bypass without deleting v1 so legacy plain callers keep hitting v1.
      if (contentFormat !== "markdown_v1") {
        await scheduleR2Write(ctx, bucket.delete(v1Key));
      }
    }
  } catch {
    // Fall through cleanly to live translation
  }

  return null;
}

async function translateBlocksOnce(
  env: Env,
  targetLang: string,
  blocks: Array<{ locator_id: string; text: string }>,
  articleTitle: string,
  articleContext: string,
  strictSingleRetry: boolean = false,
  contentFormat: TranslationContentFormat = "plain"
): Promise<Map<string, string>> {
  const systemInstruction = buildBlockTranslationSystemInstruction({
    targetLang,
    articleTitle,
    articleContext,
    contentFormat,
    strictSingleRetry,
  });
  const userPrompt = buildBlockTranslationUserPrompt(blocks);

  const raw = await callVertexGemini(
    env,
    systemInstruction,
    userPrompt,
    "application/json",
    BLOCK_TRANSLATION_SCHEMA,
    "LOW"
  );
  const parsed = JSON.parse(stripJsonCodeFences(raw)) as {
    translations?: Array<{ locator_id: string; translated_text: string }>;
  };

  const result = new Map<string, string>();
  const validIds = new Set(blocks.map((b) => b.locator_id));
  for (const item of parsed.translations || []) {
    if (item.locator_id && validIds.has(item.locator_id) && item.translated_text?.trim()) {
      result.set(item.locator_id, item.translated_text.trim());
    }
  }
  return result;
}

export async function handleLiveBlockTranslationStream(
  request: Request,
  env: Env,
  ctx?: Pick<ExecutionContext, "waitUntil">
): Promise<Response> {
  let body: {
    target_lang?: string;
    article_title?: string;
    article_context?: string;
    content_format?: TranslationContentFormat;
    blocks?: Array<{ locator_id: string; text: string }>;
  };
  try {
    body = (await request.json()) as typeof body;
  } catch {
    return Response.json(
      { code: "INVALID_REQUEST", message: "Invalid JSON body" },
      { status: 400 }
    );
  }

  const targetLang = body.target_lang || "zh-Hans";
  const articleTitle = (body.article_title || "").trim();
  const articleContext = (body.article_context || "").trim().slice(0, 2000);
  const contentFormat: TranslationContentFormat =
    body.content_format === "markdown_v1" ? "markdown_v1" : "plain";
  const blocks = (body.blocks || []).slice(0, 12).filter((b) => b.locator_id && b.text?.trim());

  const encoder = new TextEncoder();
  const upstreamAbort = new AbortController();
  let closed = false;

  const sseLine = (payload: Record<string, unknown>): Uint8Array =>
    encoder.encode(`data: ${JSON.stringify(payload)}\n\n`);

  const stream = new ReadableStream<Uint8Array>({
    async start(controller) {
      const safeEnqueue = (chunk: Uint8Array) => {
        if (closed) return;
        try {
          controller.enqueue(chunk);
        } catch {
          closed = true;
          upstreamAbort.abort();
        }
      };
      const safeClose = () => {
        if (closed) return;
        closed = true;
        try {
          controller.close();
        } catch {
          // Ignore double-close
        }
      };

      try {
        if (blocks.length === 0) {
          safeEnqueue(
            sseLine({
              type: "done",
              validated_count: 0,
              cache_hits: 0,
              cache_misses: 0,
            })
          );
          safeClose();
          return;
        }

        const bucket = env.CONTENT_BUCKET;
        const blockWriteKeys = new Map<string, string>();
        const verified = new Map<string, string>();
        const missBlocks: Array<{ locator_id: string; text: string }> = [];
        let cacheHits = 0;

        if (bucket) {
          const lookups = await Promise.all(
            blocks.map(async (block) => {
              const keys = await computeTranslationCacheKeys({
                targetLang,
                text: block.text,
                contentFormat,
                articleTitle,
                articleContext,
              });
              blockWriteKeys.set(block.locator_id, keys.v2Key);
              const cachedText = await lookupTranslationCacheWithFallback({
                bucket,
                ctx,
                block,
                targetLang,
                contentFormat,
                v2Key: keys.v2Key,
                v1Key: keys.v1Key,
              });
              return { block, cachedText };
            })
          );

          for (const entry of lookups) {
            if (entry.cachedText) {
              verified.set(entry.block.locator_id, entry.cachedText);
              cacheHits += 1;
              safeEnqueue(
                sseLine({
                  type: "block",
                  locator_id: entry.block.locator_id,
                  translated_text: entry.cachedText,
                  cached: true,
                })
              );
            } else {
              missBlocks.push(entry.block);
            }
          }
        } else {
          missBlocks.push(...blocks);
        }

        const cacheMisses = missBlocks.length;
        const newlyVerified: Array<{ locator_id: string; translated_text: string }> = [];
        let streamAttemptsLaunched = 0;
        let streamWinnerAttempt = 0;
        let streamWinnerRegion = sanitizeVertexRegion(env.CF_VERTEX_REGION) || "global";

        if (missBlocks.length > 0 && !closed) {
          const systemInstruction = buildStreamTranslationSystemInstruction({
            targetLang,
            articleTitle,
            articleContext,
            contentFormat,
          });
          const userPrompt = buildStreamTranslationUserPrompt(missBlocks);

          const commitSegment = (segIndex: number, rawSegment: string) => {
            if (segIndex >= missBlocks.length) return;
            const block = missBlocks[segIndex];
            const cleaned = rawSegment
              .trim()
              .replace(/^```[a-z]*\s*/i, "")
              .replace(/\s*```$/i, "")
              .replace(/^<\/?source_paragraphs>\s*/i, "")
              .replace(/\s*<\/?source_paragraphs>$/i, "")
              .trim();
            const validated = resolveValidatedTranslation(
              block.text,
              cleaned,
              targetLang,
              contentFormat
            );
            if (validated.ok) {
              verified.set(block.locator_id, validated.text);
              newlyVerified.push({ locator_id: block.locator_id, translated_text: validated.text });
              safeEnqueue(
                sseLine({
                  type: "block",
                  locator_id: block.locator_id,
                  translated_text: validated.text,
                  cached: false,
                })
              );
            }
          };

          try {
            const winningStream = await openHedgedVertexGeminiStream(
              env,
              systemInstruction,
              userPrompt,
              {
                thinkingLevel: "LOW",
                signal: upstreamAbort.signal,
              }
            );
            streamAttemptsLaunched = winningStream.attemptsLaunched;
            streamWinnerAttempt = winningStream.winnerAttempt;
            streamWinnerRegion = winningStream.winnerRegion;
            const onMidStreamAbort = () => winningStream.abortWinner();
            upstreamAbort.signal.addEventListener("abort", onMidStreamAbort, { once: true });

            const reader = winningStream.reader;
            if (reader) {
              const decoder = new TextDecoder("utf-8");
              let sseBuf = "";
              let textBuf = "";
              let segIdx = 0;
              let lastDeltaAt = 0;
              let lastDeltaText = "";
              const escapedSep = STREAM_BATCH_SEPARATOR.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
              const sourceContainsSeparator = missBlocks.some((b) =>
                b.text.includes(STREAM_BATCH_SEPARATOR)
              );
              const sepRegex = sourceContainsSeparator
                ? new RegExp(`\\r?\\n[ \\t]*${escapedSep}[ \\t]*\\r?\\n`)
                : new RegExp(`(?:\\r?\\n)?[ \\t]*${escapedSep}(?!%)[ \\t]*(?:\\r?\\n)?`);
              const endSepRegex = sourceContainsSeparator
                ? new RegExp(`\\r?\\n[ \\t]*${escapedSep}[ \\t]*(?:\\r?\\n|$)`)
                : new RegExp(`(?:\\r?\\n)?[ \\t]*${escapedSep}(?!%)[ \\t]*(?:\\r?\\n|$)`);
              const leadingSepRegex = new RegExp(
                `^\\s*(?:\`\`\`[a-z]*\\s*)?(?:<source_paragraphs>\\s*)?${escapedSep}[ \\t]*(?:\\r?\\n|$)`,
                "i"
              );

              const stripLeadingSeparator = () => {
                if (segIdx === 0) {
                  textBuf = textBuf.replace(leadingSepRegex, "");
                }
              };

              const flushCompletedSegments = () => {
                stripLeadingSeparator();
                while (segIdx < missBlocks.length - 1) {
                  const match = sepRegex.exec(textBuf);
                  if (!match || match.index === undefined) break;
                  const segment = textBuf.slice(0, match.index);
                  textBuf = textBuf.slice(match.index + match[0].length);
                  commitSegment(segIdx, segment);
                  segIdx += 1;
                  lastDeltaAt = 0;
                  lastDeltaText = "";
                }

                // Emit throttled live token delta for the active streaming paragraph
                if (segIdx < missBlocks.length) {
                  const now = Date.now();
                  // Hold back any trailing partial separator ("%", "%%", "\n%", "\n%%\r") or sentinel prefix
                  const cleanPartial = textBuf
                    .trimStart()
                    .replace(/^```[a-z]*\s*/i, "")
                    .replace(/\s*```$/i, "")
                    .replace(/^<\/?source_paragraphs>\s*/i, "")
                    .replace(/\s*<\/?source_paragraphs>$/i, "")
                    .replace(/(?:\r?\n)?[ \t]*%{1,2}[ \t]*\r?$/, "")
                    .replace(/(?:\r?\n[ \t]*)+$/, "")
                    .trimStart();
                  const looksLikeSentinelPrefix =
                    cleanPartial.length > 0 &&
                    NO_TRANSLATION_NEEDED_SENTINEL.startsWith(cleanPartial.toUpperCase());
                  if (
                    !looksLikeSentinelPrefix &&
                    cleanPartial.length >= 4 &&
                    cleanPartial !== lastDeltaText &&
                    now - lastDeltaAt >= 75
                  ) {
                    lastDeltaAt = now;
                    lastDeltaText = cleanPartial;
                    safeEnqueue(
                      sseLine({
                        type: "delta",
                        locator_id: missBlocks[segIdx].locator_id,
                        translated_text: cleanPartial,
                      })
                    );
                  }
                }
              };

              const processSseFrame = (frame: string) => {
                const lines = frame.split(/\r?\n/);
                const dataLines: string[] = [];
                for (const line of lines) {
                  if (line.startsWith("data:")) {
                    dataLines.push(line.slice(5).trim());
                  }
                }
                if (dataLines.length === 0) return;
                const jsonStr = dataLines.join("\n");
                if (!jsonStr || jsonStr === "[DONE]") return;
                try {
                  const parsed = JSON.parse(jsonStr) as {
                    candidates?: Array<{
                      content?: { parts?: Array<{ text?: string; thought?: boolean }> };
                    }>;
                  };
                  const parts = parsed.candidates?.[0]?.content?.parts || [];
                  let appended = false;
                  for (const part of parts) {
                    if (part.thought === true) continue;
                    if (typeof part.text === "string" && part.text.length > 0) {
                      textBuf += part.text;
                      appended = true;
                    }
                  }
                  if (appended) {
                    flushCompletedSegments();
                  }
                } catch {
                  // Ignore malformed SSE chunk
                }
              };

              const consumeChunk = (chunk: Uint8Array) => {
                sseBuf += decoder.decode(chunk, { stream: true });
                let frameMatch: RegExpExecArray | null;
                while ((frameMatch = /\r?\n\r?\n/.exec(sseBuf)) !== null) {
                  const frame = sseBuf.slice(0, frameMatch.index);
                  sseBuf = sseBuf.slice(frameMatch.index + frameMatch[0].length);
                  processSseFrame(frame);
                }
              };

              try {
                consumeChunk(winningStream.firstChunk);
                while (!closed) {
                  const { done, value } = await reader.read();
                  if (done) break;
                  if (value && value.byteLength > 0) {
                    consumeChunk(value);
                  }
                }
                sseBuf += decoder.decode();
                if (!closed && sseBuf.trim()) {
                  processSseFrame(sseBuf);
                }

                // Finalize any remaining segments separated by `%%` (handles trailing newline omission)
                stripLeadingSeparator();
                if (!closed && textBuf.trim()) {
                  const remaining = textBuf.split(endSepRegex);
                  for (const seg of remaining) {
                    if (segIdx >= missBlocks.length) break;
                    commitSegment(segIdx, seg);
                    segIdx += 1;
                  }
                }
              } finally {
                upstreamAbort.signal.removeEventListener("abort", onMidStreamAbort);
                if (closed) {
                  winningStream.abortWinner();
                  await reader.cancel().catch(() => {});
                } else {
                  reader.releaseLock();
                }
              }
            }
          } catch {
            // Fall through to individual retry for any unverified missBlocks when client is still connected
          }

          // Bounded individual fallback for any blocks missed or failing quality/marker validation
          const failedBlocks = missBlocks.filter((b) => !verified.has(b.locator_id));
          if (!closed && failedBlocks.length > 0) {
            const retryTargets = failedBlocks.slice(0, 4);
            await Promise.all(
              retryTargets.map(async (block) => {
                if (closed) return;
                try {
                  const singleMap = await translateBlocksOnce(
                    env,
                    targetLang,
                    [block],
                    articleTitle,
                    articleContext,
                    true,
                    contentFormat
                  );
                  const rawCandidate = singleMap.get(block.locator_id) || "";
                  const validated = resolveValidatedTranslation(
                    block.text,
                    rawCandidate,
                    targetLang,
                    contentFormat
                  );
                  if (validated.ok) {
                    verified.set(block.locator_id, validated.text);
                    newlyVerified.push({ locator_id: block.locator_id, translated_text: validated.text });
                    safeEnqueue(
                      sseLine({
                        type: "block",
                        locator_id: block.locator_id,
                        translated_text: validated.text,
                        cached: false,
                      })
                    );
                  }
                } catch {
                  // Ignore single-block retry error
                }
              })
            );
          }

          if (bucket && newlyVerified.length > 0) {
            const cachedAt = new Date().toISOString();
            const writes = newlyVerified.map((item) => {
              const r2Key = blockWriteKeys.get(item.locator_id);
              if (!r2Key) return Promise.resolve();
              return bucket.put(
                r2Key,
                JSON.stringify({
                  translated_text: item.translated_text,
                  target_lang: targetLang,
                  content_format: contentFormat,
                  prompt_version: TRANSLATION_PROMPT_VERSION,
                  provider_model: `google-vertex-ai/${VERTEX_MODEL}`,
                  cached_at: cachedAt,
                }),
                { httpMetadata: { contentType: "application/json; charset=utf-8" } }
              );
            });
            await scheduleR2Write(ctx, Promise.all(writes));
          }
        }

        safeEnqueue(
          sseLine({
            type: "done",
            validated_count: verified.size,
            cache_hits: cacheHits,
            cache_misses: cacheMisses,
            ...(streamAttemptsLaunched > 1
              ? {
                  hedged: true,
                  attempts: streamAttemptsLaunched,
                  winner_attempt: streamWinnerAttempt,
                  winner_region: streamWinnerRegion,
                }
              : {}),
          })
        );
        safeClose();
      } catch (err) {
        safeEnqueue(
          sseLine({
            type: "error",
            message: err instanceof Error ? err.message : String(err),
          })
        );
        safeClose();
      }
    },
    cancel() {
      closed = true;
      upstreamAbort.abort();
    },
  });

  return new Response(stream, {
    status: 200,
    headers: {
      "Content-Type": "text/event-stream; charset=utf-8",
      "Cache-Control": "no-cache, no-transform",
      "X-Accel-Buffering": "no",
    },
  });
}

export async function handleLiveBlockTranslation(
  request: Request,
  env: Env,
  ctx?: Pick<ExecutionContext, "waitUntil">
): Promise<Response> {
  try {
    const body = (await request.json()) as {
      target_lang?: string;
      article_title?: string;
      article_context?: string;
      content_format?: TranslationContentFormat;
      blocks?: Array<{ locator_id: string; text: string }>;
    };
    const targetLang = body.target_lang || "zh-Hans";
    const articleTitle = (body.article_title || "").trim();
    const articleContext = (body.article_context || "").trim().slice(0, 2000);
    const contentFormat: TranslationContentFormat =
      body.content_format === "markdown_v1" ? "markdown_v1" : "plain";
    const blocks = (body.blocks || []).slice(0, 12).filter((b) => b.locator_id && b.text?.trim());
    if (blocks.length === 0) {
      return Response.json({
        target_lang: targetLang,
        provider_model: `google-vertex-ai/${VERTEX_MODEL}`,
        validated_count: 0,
        retried_count: 0,
        cache_hits: 0,
        cache_misses: 0,
        blocks: [],
      });
    }

    const bucket = env.CONTENT_BUCKET;
    const blockWriteKeys = new Map<string, string>();
    const verified = new Map<string, string>();
    const missBlocks: Array<{ locator_id: string; text: string }> = [];
    let cacheHits = 0;

    if (bucket) {
      const lookups = await Promise.all(
        blocks.map(async (block) => {
          const keys = await computeTranslationCacheKeys({
            targetLang,
            text: block.text,
            contentFormat,
            articleTitle,
            articleContext,
          });
          blockWriteKeys.set(block.locator_id, keys.v2Key);
          const cachedText = await lookupTranslationCacheWithFallback({
            bucket,
            ctx,
            block,
            targetLang,
            contentFormat,
            v2Key: keys.v2Key,
            v1Key: keys.v1Key,
          });
          return { block, cachedText };
        })
      );

      for (const entry of lookups) {
        if (entry.cachedText) {
          verified.set(entry.block.locator_id, entry.cachedText);
          cacheHits += 1;
        } else {
          missBlocks.push(entry.block);
        }
      }
    } else {
      missBlocks.push(...blocks);
    }

    const cacheMisses = missBlocks.length;
    let retriedCount = 0;

    if (missBlocks.length > 0) {
      const batchMap = await translateBlocksOnce(
        env,
        targetLang,
        missBlocks,
        articleTitle,
        articleContext,
        false,
        contentFormat
      );
      const newlyVerified: Array<{ locator_id: string; translated_text: string }> = [];
      const failedBlocks: Array<{ locator_id: string; text: string }> = [];

      for (const b of missBlocks) {
        const rawCandidate = batchMap.get(b.locator_id) || "";
        const validated = resolveValidatedTranslation(b.text, rawCandidate, targetLang, contentFormat);
        if (validated.ok) {
          verified.set(b.locator_id, validated.text);
          newlyVerified.push({ locator_id: b.locator_id, translated_text: validated.text });
        } else {
          failedBlocks.push(b);
        }
      }

      // Batch-split fallback: retry failed/missing paragraphs individually (up to 4)
      if (failedBlocks.length > 0) {
        const retryTargets = failedBlocks.slice(0, 4);
        retriedCount = retryTargets.length;
        const retryResults = await Promise.all(
          retryTargets.map(async (block) => {
            try {
              const singleMap = await translateBlocksOnce(
                env,
                targetLang,
                [block],
                articleTitle,
                articleContext,
                true,
                contentFormat
              );
              const rawCandidate = singleMap.get(block.locator_id) || "";
              const validated = resolveValidatedTranslation(
                block.text,
                rawCandidate,
                targetLang,
                contentFormat
              );
              if (validated.ok) {
                return { locator_id: block.locator_id, translated_text: validated.text };
              }
            } catch {
              // Leave out invalid translation rather than returning garbage
            }
            return null;
          })
        );
        for (const r of retryResults) {
          if (r) {
            verified.set(r.locator_id, r.translated_text);
            newlyVerified.push(r);
          }
        }
      }

      if (bucket && newlyVerified.length > 0) {
        const cachedAt = new Date().toISOString();
        const writes = newlyVerified.map((item) => {
          const r2Key = blockWriteKeys.get(item.locator_id);
          if (!r2Key) return Promise.resolve();
          return bucket.put(
            r2Key,
            JSON.stringify({
              translated_text: item.translated_text,
              target_lang: targetLang,
              content_format: contentFormat,
              prompt_version: TRANSLATION_PROMPT_VERSION,
              provider_model: `google-vertex-ai/${VERTEX_MODEL}`,
              cached_at: cachedAt,
            }),
            { httpMetadata: { contentType: "application/json; charset=utf-8" } }
          );
        });
        await scheduleR2Write(ctx, Promise.all(writes));
      }
    }

    const orderedOutput = blocks
      .filter((b) => verified.has(b.locator_id))
      .map((b) => ({
        locator_id: b.locator_id,
        translated_text: verified.get(b.locator_id)!,
      }));

    return Response.json(
      {
        target_lang: targetLang,
        provider_model: `google-vertex-ai/${VERTEX_MODEL}`,
        validated_count: orderedOutput.length,
        retried_count: retriedCount,
        cache_hits: cacheHits,
        cache_misses: cacheMisses,
        blocks: orderedOutput,
      },
      {
        headers: {
          "X-ReaderPod-Cache": cacheMisses === 0 && cacheHits > 0 ? "HIT" : cacheHits > 0 ? "PARTIAL" : "MISS",
        },
      }
    );
  } catch (err) {
    if (err instanceof EdgeBudgetAdmissionError) {
      return Response.json(
        { code: err.reason.toUpperCase(), message: err.message, sku_id: err.skuId },
        { status: err.httpStatus }
      );
    }
    return Response.json(
      { code: "TRANSLATION_UPSTREAM_ERROR", message: err instanceof Error ? err.message : String(err) },
      { status: 502 }
    );
  }
}

export function extractInlineLocatorCitations(
  markdown: string,
  blockTextById: Map<string, string>,
  locatorAliases?: ReadonlyMap<string, string>
): { cleanedMarkdown: string; citations: Array<{ locator_id: string; quoted_text: string }> } {
  const citations: Array<{ locator_id: string; quoted_text: string }> = [];
  const seen = new Set<string>();
  const recordCitation = (rawId: string): void => {
    const trimmed = rawId.trim();
    const canonicalId = locatorAliases?.get(trimmed) ?? trimmed;
    const text = blockTextById.get(canonicalId);
    if (text && !seen.has(canonicalId) && citations.length < 3) {
      seen.add(canonicalId);
      citations.push({ locator_id: canonicalId, quoted_text: text.slice(0, 140) });
    }
  };
  const recordMulti = (rawList: string): void => {
    for (const part of rawList.split(/[,;、\s]+/)) {
      if (part.trim()) recordCitation(part);
    }
  };

  const cleanedMarkdown = markdown
    // Double-bracket citations (single or comma-separated)
    .replace(/[ \t]*\[\[([A-Za-z0-9_:,;\s-]+)\]\](?=[，。！？；：、.,!?;:])/g, (_match, rawList: string) => {
      recordMulti(rawList);
      return "";
    })
    .replace(/\[\[([A-Za-z0-9_:,;\s-]+)\]\]/g, (_match, rawList: string) => {
      recordMulti(rawList);
      return "";
    })
    // Single-bracket / parenthesized / backticked / bare internal blk_v* or seg_v* locator IDs
    .replace(
      /[ \t]*(?:\[|\(|`)\s*((?:blk|seg)_v\d+_[A-Za-z0-9_]+(?:\s*[,;、]\s*(?:blk|seg)_v\d+_[A-Za-z0-9_]+)*)\s*(?:\]|\)|`)(?=[，。！？；：、.,!?;:])/gi,
      (_match, rawList: string) => {
        recordMulti(rawList);
        return "";
      }
    )
    .replace(
      /(?:\[|\(|`)\s*((?:blk|seg)_v\d+_[A-Za-z0-9_]+(?:\s*[,;、]\s*(?:blk|seg)_v\d+_[A-Za-z0-9_]+)*)\s*(?:\]|\)|`)/gi,
      (_match, rawList: string) => {
        recordMulti(rawList);
        return "";
      }
    )
    .replace(/\b(?:blk|seg)_v\d+_[A-Za-z0-9_]+\b/gi, (match: string) => {
      recordCitation(match);
      return "";
    })
    .replace(/[ \t]{2,}/g, " ")
    .replace(/\n{3,}/g, "\n\n")
    .trim();

  return { cleanedMarkdown, citations };
}

export interface FolioContextBlockInput {
  locator_id: string;
  plain_text?: string;
  text?: string;
  block_type?: string;
  level?: number | null;
  md_fragment?: string;
}

export function buildFolioMarkdownContext(blocks: ReadonlyArray<FolioContextBlockInput>): string {
  const lines: string[] = [];
  for (const b of blocks) {
    const body = (b.md_fragment || b.plain_text || b.text || "").trim().slice(0, 700);
    if (!body) continue;
    let formatted = body;
    if (!b.md_fragment) {
      if (b.block_type === "heading") {
        const level = Math.max(1, Math.min(6, b.level ?? 2));
        formatted = `${"#".repeat(level)} ${body}`;
      } else if (b.block_type === "blockquote") {
        formatted = `> ${body}`;
      } else if (b.block_type === "list_item") {
        formatted = `- ${body}`;
      }
    }
    lines.push(`[${b.locator_id}] ${formatted}`);
  }
  return lines.join("\n");
}

function cleanFollowUpItem(raw: string): string {
  return raw
    .replace(/\[\[[A-Za-z0-9_:-]+\]\]/g, "")
    .replace(/^\s*(?:[-*•–—]+|\d+\s*[.)、:])\s*/, "")
    .replace(/^\s*["'“”‘’](.*)["'“”‘’]\s*$/, "$1")
    .replace(/\s+/g, " ")
    .trim();
}

function normalizeSuggestedFollowUps(items: unknown): string[] {
  if (!Array.isArray(items)) return [];
  const result: string[] = [];
  const seen = new Set<string>();
  for (const item of items) {
    if (typeof item !== "string") continue;
    const cleaned = cleanFollowUpItem(item);
    if (cleaned.length < 3) continue;
    const key = cleaned.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    result.push(cleaned);
    if (result.length >= 3) break;
  }
  return result;
}

export function extractSuggestedFollowUps(markdown: string): {
  cleanedMarkdown: string;
  followUps: string[];
} {
  const rawLines: string[] = [];
  let working = markdown;

  // Match closed <<<FOLLOW_UPS>>>...<<<END_FOLLOW_UPS>>> blocks
  working = working.replace(
    /<<<\s*FOLLOW_UPS\s*>>>([\s\S]*?)<<<\s*END_FOLLOW_UPS\s*>>>/gi,
    (_match, inner: string) => {
      rawLines.push(...inner.split(/\r?\n/));
      return "";
    }
  );

  // Match unclosed <<<FOLLOW_UPS>>> block at end of output so raw markers never leak
  working = working.replace(/<<<\s*FOLLOW_UPS\s*>>>([\s\S]*)$/i, (_match, inner: string) => {
    rawLines.push(...inner.split(/\r?\n/));
    return "";
  });

  // Strip any stray lone markers
  working = working.replace(/<<<\s*(?:END_)?FOLLOW_UPS\s*>>>/gi, "");

  const cleanedMarkdown = working.replace(/\n{3,}/g, "\n\n").trim();
  const followUps = normalizeSuggestedFollowUps(rawLines);
  return { cleanedMarkdown, followUps };
}

export async function handleLiveCoReaderAsk(
  request: Request,
  env: Env,
  forceSummaryMode: boolean = false,
  ctx?: Pick<ExecutionContext, "waitUntil">
): Promise<Response> {
  try {
    const body = (await request.json()) as {
      article_title?: string;
      question?: string;
      mode?: "qa" | "summary";
      force_refresh?: boolean;
      allow_external_context?: boolean;
      response_language?: string;
      history?: Array<{ role?: string; content?: string; text?: string }>;
      markdown_body?: string;
      sidecar?: MarkdownSidecar | null;
      blocks?: Array<FolioContextBlockInput>;
    };
    const isSummaryMode = forceSummaryMode || body.mode === "summary";
    const question = (body.question || "").trim();
    const responseLanguage = (body.response_language || "").trim();

    const locatorAliases = new Map<string, string>();
    let resolvedBlocks: FolioContextBlockInput[] = [];

    if (typeof body.markdown_body === "string" && body.markdown_body.trim().length > 0) {
      const parsedDoc = parseMarkdownToCanonicalDocument(body.markdown_body, body.sidecar ?? null);
      if (parsedDoc.sidecar.locator_aliases) {
        for (const [alias, target] of Object.entries(parsedDoc.sidecar.locator_aliases)) {
          locatorAliases.set(alias, target);
        }
      }
      resolvedBlocks = parsedDoc.blocks
        .filter((b) => b.block_type !== "divider" && b.plain_text.trim().length > 0)
        .slice(0, 30)
        .map((b) => ({
          locator_id: b.locator_id,
          plain_text: b.plain_text,
          block_type: b.block_type,
          level: b.level,
          md_fragment: b.md_fragment,
        }));
    }

    if (resolvedBlocks.length === 0) {
      resolvedBlocks = (body.blocks || [])
        .filter((b) => (b.plain_text || b.text || "").trim().length > 0)
        .slice(0, 30);
    }

    if (body.sidecar?.locator_aliases) {
      for (const [alias, target] of Object.entries(body.sidecar.locator_aliases)) {
        if (!locatorAliases.has(alias)) {
          locatorAliases.set(alias, target);
        }
      }
    }

    const history = (body.history || [])
      .slice(-12)
      .map((turn) => ({
        role: turn.role === "assistant" ? "assistant" : "user",
        content: (turn.content || turn.text || "").trim().slice(0, 1200),
      }))
      .filter((turn) => turn.content.length > 0);
    if (!question && !isSummaryMode) {
      return Response.json({ code: "INVALID_REQUEST", message: "question is required" }, { status: 400 });
    }

    const validIds = new Set(resolvedBlocks.map((b) => b.locator_id));
    const blockTextById = new Map<string, string>(
      resolvedBlocks.map((b) => [b.locator_id, (b.plain_text || b.text || "").trim()])
    );
    const resolveCanonicalCitation = (id: string): string => locatorAliases.get(id) ?? id;
    const languageDirective = responseLanguage
      ? `Always respond in ${responseLanguage}. `
      : "Always respond in the exact language of the reader's question. ";
    const historyDirective =
      history.length > 0
        ? "Use conversation_history to maintain natural multi-turn follow-up context. "
        : "";

    const compactArticleBlocks = buildFolioMarkdownContext(resolvedBlocks);
    const userPrompt =
      `Article Title: ${body.article_title || "(Untitled)"}\n` +
      (!isSummaryMode && history.length > 0 ? `<conversation_history>\n${JSON.stringify(history)}\n</conversation_history>\n` : "") +
      `<article_blocks>\n${compactArticleBlocks}\n</article_blocks>\n` +
      (isSummaryMode
        ? "Task: Produce the structured article brief requested by the system instructions."
        : `Reader Question: ${question}`);

    const wantsSseStream = (request.headers.get("Accept") || "").toLowerCase().includes("text/event-stream");

    // Summary mode: dedicated systemInstruction, NO Google Search (low latency & cost)
    if (isSummaryMode) {
      const bucket = env.CONTENT_BUCKET;
      const canUseSummaryCache = Boolean(bucket);
      const summaryLang = responseLanguage || "default";
      let summaryCacheKey: string | null = null;

      if (canUseSummaryCache) {
        const first1500Chars = normalizeCacheText(
          resolvedBlocks.map((b) => (b.plain_text || b.text || "").trim()).join(" ")
        ).slice(0, 1500);
        const articleTitleNorm = normalizeCacheText(body.article_title || "");
        const hash = await sha256Hex(
          `${FOLIO_SUMMARY_PROMPT_VERSION}|${summaryLang}|${articleTitleNorm}|${first1500Chars}`
        );
        summaryCacheKey = `cache/summaries/v2/${summaryLang}/${hash}.json`;

        if (body.force_refresh !== true && bucket) {
          try {
            const cachedObj = await bucket.get(summaryCacheKey);
            if (cachedObj) {
              const cached = (await cachedObj.json()) as {
                provider_model?: string;
                answer_markdown?: string;
                citations?: Array<{ locator_id: string; quoted_text?: string }>;
              };
              if (cached.answer_markdown?.trim()) {
                if (wantsSseStream) {
                  return handleFolioSseStream({
                    env,
                    ctx,
                    isSummaryMode: true,
                    systemInstruction: buildSummarySystemInstruction(languageDirective),
                    userPrompt,
                    enableGoogleSearch: false,
                    vertexModel: VERTEX_MODEL,
                    blockTextById,
                    validIds,
                    locatorAliases,
                    summaryCacheHit: {
                      provider_model: cached.provider_model || `google-vertex-ai/google/${VERTEX_MODEL}`,
                      answer_markdown: cached.answer_markdown,
                      citations: cached.citations,
                    },
                    summaryCacheKey,
                    extractInlineLocatorCitations,
                    extractSuggestedFollowUps,
                  });
                }
                return Response.json(
                  {
                    provider_model: cached.provider_model || `google-vertex-ai/google/${VERTEX_MODEL}`,
                    mode: "summary",
                    answer_markdown: cached.answer_markdown,
                    citations: (cached.citations || [])
                      .map((c) => ({ ...c, locator_id: resolveCanonicalCitation(c.locator_id) }))
                      .filter((c) => validIds.has(c.locator_id)),
                    grounding_used: false,
                    grounding_sources: [],
                    cached: true,
                  },
                  { headers: { "X-ReaderPod-Cache": "HIT" } }
                );
              }
            }
          } catch {
            // Ignore R2 read errors and fall through to live summary generation
          }
        }
      }

      const summaryInstruction = buildSummarySystemInstruction(languageDirective);
      if (wantsSseStream) {
        return handleAISummarySseStream({
          env,
          ctx,
          systemInstruction: summaryInstruction,
          userPrompt,
          summaryCacheKey,
        });
      }

      const generatedSummary = await generateArticleSummary(env, {
        systemInstruction: summaryInstruction,
        userPrompt,
      });
      const groundedCitations: Array<{ locator_id: string; quoted_text?: string }> = [];
      const answerMarkdown = generatedSummary.answerMarkdown;

      if (bucket && summaryCacheKey && answerMarkdown.trim()) {
        await scheduleR2Write(
          ctx,
          bucket.put(
            summaryCacheKey,
            JSON.stringify({
              provider_model: generatedSummary.providerModel,
              answer_markdown: answerMarkdown,
              citations: groundedCitations,
              cached_at: new Date().toISOString(),
            }),
            { httpMetadata: { contentType: "application/json; charset=utf-8" } }
          )
        );
      }

      return Response.json(
        {
          provider_model: generatedSummary.providerModel,
          mode: "summary",
          answer_markdown: answerMarkdown,
          citations: groundedCitations,
          grounding_used: false,
          grounding_sources: [],
          cached: false,
        },
        { headers: { "X-ReaderPod-Cache": "MISS" } }
      );
    }

    // Folio Q&A mode: enable Vertex AI Grounding with Google Search (unless explicitly disabled)
    const allowSearch = body.allow_external_context !== false;
    if (wantsSseStream) {
      const qaMarkdownInstruction = buildFolioQaSystemInstruction(languageDirective, historyDirective, false);
      return handleFolioSseStream({
        env,
        ctx,
        isSummaryMode: false,
        systemInstruction: qaMarkdownInstruction,
        fallbackSystemInstruction: qaMarkdownInstruction,
        userPrompt,
        enableGoogleSearch: allowSearch,
        vertexModel: VERTEX_MODEL,
        blockTextById,
        validIds,
        locatorAliases,
        summaryCacheHit: null,
        summaryCacheKey: null,
        extractInlineLocatorCitations,
        extractSuggestedFollowUps,
      });
    }

    if (allowSearch) {
      try {
        const qaMarkdownInstruction = buildFolioQaSystemInstruction(languageDirective, historyDirective, false);
        const grounded = await callVertexGeminiDetailed(env, qaMarkdownInstruction, userPrompt, {
          thinkingLevel: "LOW",
          temperature: 0.25,
          enableGoogleSearch: true,
          action: "folio:answer_question_grounded",
          trigger: "user_tap_folio",
        });
        const { cleanedMarkdown: withoutFollowUps, followUps } = extractSuggestedFollowUps(grounded.text);
        const { cleanedMarkdown, citations } = extractInlineLocatorCitations(
          withoutFollowUps,
          blockTextById,
          locatorAliases
        );
        return Response.json({
          provider_model: `google-vertex-ai/${VERTEX_MODEL}`,
          mode: "qa",
          answer_markdown: cleanedMarkdown,
          citations,
          grounding_used: grounded.groundingUsed,
          grounding_queries: grounded.groundingQueries,
          grounding_sources: grounded.groundingSources,
          suggested_follow_ups: followUps,
        });
      } catch (searchErr) {
        if (searchErr instanceof EdgeBudgetAdmissionError) {
          throw searchErr;
        }
        // Graceful fallback without Google Search so Folio Q&A never fails
      }
    }

    const qaJsonInstruction = buildFolioQaSystemInstruction(languageDirective, historyDirective, true);
    const raw = await callVertexGemini(env, qaJsonInstruction, userPrompt, "application/json", undefined, "LOW", {
      action: "folio:answer_question",
      trigger: "user_tap_folio",
    });
    const parsed = JSON.parse(stripJsonCodeFences(raw)) as {
      answer_markdown?: string;
      citations?: Array<{ locator_id: string; quoted_text?: string }>;
      suggested_follow_ups?: unknown;
    };
    const groundedCitations = (parsed.citations || [])
      .map((c) => ({ ...c, locator_id: resolveCanonicalCitation(c.locator_id) }))
      .filter((c) => validIds.has(c.locator_id));
    const { cleanedMarkdown, followUps: markerFollowUps } = extractSuggestedFollowUps(parsed.answer_markdown || "");
    const structuredFollowUps = normalizeSuggestedFollowUps(parsed.suggested_follow_ups);
    const suggestedFollowUps = structuredFollowUps.length > 0 ? structuredFollowUps : markerFollowUps;

    return Response.json({
      provider_model: `google-vertex-ai/${VERTEX_MODEL}`,
      mode: "qa",
      answer_markdown: cleanedMarkdown,
      citations: groundedCitations,
      grounding_used: false,
      grounding_sources: [],
      suggested_follow_ups: suggestedFollowUps,
    });
  } catch (err) {
    if (err instanceof EdgeBudgetAdmissionError) {
      return Response.json(
        { code: err.reason.toUpperCase(), message: err.message, sku_id: err.skuId },
        { status: err.httpStatus }
      );
    }
    return Response.json(
      { code: "COREADER_UPSTREAM_ERROR", message: err instanceof Error ? err.message : String(err) },
      { status: 502 }
    );
  }
}

async function handleSendTemplateEmail(request: Request, env: Env): Promise<Response> {
  if (!env.INTERNAL_WORKER_SECRET) {
    return Response.json({ code: "EMAIL_AUTH_NOT_CONFIGURED", message: "INTERNAL_WORKER_SECRET is required" }, { status: 503 });
  }
  const provided = request.headers.get("X-Worker-Secret") || "";
  if (provided !== env.INTERNAL_WORKER_SECRET) {
    return Response.json({ code: "UNAUTHORIZED", message: "Invalid worker secret" }, { status: 401 });
  }
  if (!env.EMAIL) {
    return Response.json({ code: "EMAIL_BINDING_MISSING", message: "Cloudflare EMAIL binding is not configured" }, { status: 503 });
  }

  try {
    const body = (await request.json()) as {
      to?: string;
      template?: EmailTemplateName;
      data?: Record<string, unknown>;
      from_address?: string;
      from_name?: string;
      reply_to?: string;
    };
    const to = (body.to || "").trim();
    const template = body.template;
    if (!to || !template) {
      return Response.json({ code: "INVALID_REQUEST", message: "to and template are required" }, { status: 400 });
    }

    let rendered;
    const rawData = body.data || {};
    switch (template) {
      case "welcome":
        rendered = renderEmailTemplate("welcome", rawData as EmailTemplatePayloads["welcome"]);
        break;
      case "verification_code":
        rendered = renderEmailTemplate("verification_code", rawData as EmailTemplatePayloads["verification_code"]);
        break;
      case "support_receipt":
        rendered = renderEmailTemplate("support_receipt", rawData as EmailTemplatePayloads["support_receipt"]);
        break;
      case "kindle_setup":
        rendered = renderEmailTemplate("kindle_setup", rawData as EmailTemplatePayloads["kindle_setup"]);
        break;
      case "reading_digest":
        rendered = renderEmailTemplate("reading_digest", rawData as EmailTemplatePayloads["reading_digest"]);
        break;
      default:
        return Response.json({ code: "UNKNOWN_TEMPLATE", message: `Unknown template: ${String(template)}` }, { status: 400 });
    }

    const fromAddress = (body.from_address || "noreply@getreaderpod.app").trim();
    const fromName = (body.from_name || "ReaderPod").trim();
    const replyTo = (body.reply_to || "support@getreaderpod.app").trim();

    await env.EMAIL.send({
      to,
      from: { email: fromAddress, name: fromName },
      replyTo,
      subject: rendered.subject,
      html: rendered.html,
      text: rendered.text,
    });

    return Response.json({
      status: "sent",
      to,
      from: fromAddress,
      template,
      subject: rendered.subject,
    });
  } catch (err) {
    return Response.json(
      { code: "EMAIL_SEND_ERROR", message: err instanceof Error ? err.message : String(err) },
      { status: 502 }
    );
  }
}

async function runExaWebSearch(
  query: string,
  apiKey: string,
  maxResults: number
): Promise<SearchResultItem[]> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 12_000);

  try {
    const resp = await fetch("https://api.exa.ai/search", {
      method: "POST",
      signal: controller.signal,
      headers: {
        "Content-Type": "application/json",
        Accept: "application/json",
        "x-api-key": apiKey,
      },
      body: JSON.stringify({
        query,
        numResults: maxResults,
        type: "auto",
        contents: {
          highlights: {
            numSentences: 2,
          },
        },
      }),
    });
    if (!resp.ok) return [];

    const data = (await resp.json()) as {
      results?: Array<{
        title?: string;
        url?: string;
        publishedDate?: string;
        highlights?: string[];
        text?: string;
      }>;
    };

    const items: SearchResultItem[] = [];
    const seen = new Set<string>();
    for (const r of data.results || []) {
      if (items.length >= maxResults) break;
      const rawUrl = (r.url || "").trim();
      if (!rawUrl || seen.has(rawUrl)) continue;
      try {
        const parsed = new URL(rawUrl);
        if (parsed.protocol !== "http:" && parsed.protocol !== "https:") continue;
      } catch {
        continue;
      }
      const title = (r.title || "").replace(/\s+/g, " ").trim();
      if (!title) continue;
      seen.add(rawUrl);

      const snippetSource =
        (Array.isArray(r.highlights) && r.highlights.length > 0 ? r.highlights.join(" ") : r.text || "")
          .replace(/\s+/g, " ")
          .trim();
      const snippet = snippetSource.length > 280 ? `${snippetSource.slice(0, 277).trimEnd()}...` : snippetSource;

      let publishedAt: string | null = null;
      if (r.publishedDate) {
        const d = new Date(r.publishedDate);
        if (!Number.isNaN(d.getTime()) && d.getUTCFullYear() >= 1990 && d.getUTCFullYear() <= 2100) {
          publishedAt = d.toISOString();
        }
      }

      items.push({
        title,
        url: rawUrl,
        snippet,
        published_at: publishedAt,
        source: "exa_search",
      });
    }
    return items;
  } catch {
    return [];
  } finally {
    clearTimeout(timer);
  }
}

async function handleDiscoverySearch(request: Request, env: Env): Promise<Response> {
  try {
    const body = (await request.json()) as {
      query?: string;
      max_results?: number;
      include_blocklisted?: boolean;
      language_code?: string;
      country_code?: string;
    };
    const query = (body.query || "").trim();
    if (!query) {
      return Response.json({ code: "INVALID_REQUEST", message: "query is required" }, { status: 400 });
    }

    const maxResults = Math.min(Math.max(Math.floor(Number(body.max_results) || 8), 1), 10);
    const includeBlocklisted = body.include_blocklisted === true;

    // Discover V2 (2026-12-09, Issue #11): Paid search (Exa / Apify) is DISABLED by default.
    // Must never execute automatically even if API keys are present in env.
    if ((env.DISCOVER_ALLOW_PAID_SEARCH || "").trim().toLowerCase() !== "true") {
      return Response.json(
        {
          query,
          provider: "none",
          results: [],
          filtered_blocklisted_count: 0,
          skipped_providers: ["exa_search", "apify_google_search"],
          disabled_by_policy: true,
        },
        {
          status: 200,
          headers: { "Cache-Control": "no-store" },
        }
      );
    }

    const skippedProviders: string[] = [];
    const combined: SearchResultItem[] = [];
    const seenUrls = new Set<string>();
    let filteredBlocklistedCount = 0;

    const appendFiltered = (candidates: SearchResultItem[]): void => {
      for (const item of candidates) {
        if (combined.length >= maxResults) break;
        if (seenUrls.has(item.url)) continue;
        const blocked = isBlocklistedDomain(
          item.url,
          env.EXTRACTION_DOMAIN_BLOCKLIST,
          env.EXTRACTION_BLOCKLIST_EXTRA
        );
        if (blocked && !includeBlocklisted) {
          filteredBlocklistedCount += 1;
          continue;
        }
        seenUrls.add(item.url);
        combined.push(blocked ? { ...item, blocklisted: true } : item);
      }
    };

    let usedExa = false;
    let usedApify = false;

    const exaKey = (env.EXA_API_KEY || "").trim();
    if (!exaKey) {
      skippedProviders.push("exa_search");
    } else {
      const exaResults = await runExaWebSearch(query, exaKey, maxResults);
      if (exaResults.length > 0) {
        usedExa = true;
        appendFiltered(exaResults);
      }
    }

    const minSufficient = Math.min(3, maxResults);
    if (combined.length < minSufficient) {
      const apifyToken = (env.APIFY_API_TOKEN || "").trim();
      if (!apifyToken) {
        skippedProviders.push("apify_google_search");
      } else {
        const apifyResults = await runApifyGoogleSearch(query, env, {
          maxResults,
          languageCode: body.language_code,
          countryCode: body.country_code,
        });
        if (apifyResults.length > 0) {
          usedApify = true;
          appendFiltered(apifyResults);
        }
      }
    }

    const provider =
      usedExa && usedApify
        ? "exa_search+apify_google_search"
        : usedExa
          ? "exa_search"
          : usedApify
            ? "apify_google_search"
            : "none";

    return Response.json(
      {
        query,
        provider,
        results: combined,
        filtered_blocklisted_count: filteredBlocklistedCount,
        skipped_providers: skippedProviders,
      },
      {
        status: 200,
        headers: { "Cache-Control": "no-store" },
      }
    );
  } catch (err) {
    return Response.json(
      { code: "DISCOVERY_SEARCH_ERROR", message: err instanceof Error ? err.message : String(err) },
      { status: 502 }
    );
  }
}

function decodeBase64ToUint8Array(base64Input: string): Uint8Array {
  const cleaned = base64Input.replace(/^data:[^;]+;base64,/i, "").replace(/\s+/g, "");
  const binary = atob(cleaned);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

const FISH_NATIVE_FIRST_BYTE_TIMEOUT_MS = 25_000;
const FISH_FREE_HEDGE_DELAY_MS = 1_200;
const FISH_PAID_HEDGE_DELAY_MS = 2_500;
const VERCEL_FISH_TIMEOUT_MS = 45_000;
const MIMO_STREAM_FIRST_BYTE_TIMEOUT_MS = 10_000;

interface OpenedAudioStream {
  stream: ReadableStream<Uint8Array>;
  contentType: string;
}

/**
 * Opens an upstream HTTP audio stream and waits up to `firstByteTimeoutMs` for BOTH HTTP 200
 * headers AND the first non-empty audio byte chunk before committing to the stream.
 * Once the first chunk arrives, the remaining bytes flow directly to the client with zero buffering.
 */
async function openAudioStreamWithFirstByteTimeout(
  url: string,
  init: RequestInit,
  firstByteTimeoutMs: number,
  externalSignal?: AbortSignal
): Promise<OpenedAudioStream | null> {
  if (externalSignal?.aborted) {
    return null;
  }
  const controller = new AbortController();
  let firstByteTimer: ReturnType<typeof setTimeout> | undefined;
  let reader: ReadableStreamDefaultReader<Uint8Array> | undefined;

  const onExternalAbort = () => {
    try {
      controller.abort();
    } catch {
      // Ignore abort errors
    }
    if (reader) {
      reader.cancel().catch(() => {});
    }
  };
  externalSignal?.addEventListener("abort", onExternalAbort, { once: true });

  try {
    const firstBytePromise = (async (): Promise<{
      firstChunk: Uint8Array;
      reader: ReadableStreamDefaultReader<Uint8Array>;
      contentType: string;
    } | null> => {
      try {
        const resp = await fetch(url, { ...init, signal: controller.signal });
        if (!resp.ok || !resp.body) {
          return null;
        }
        const rawContentType = (resp.headers.get("Content-Type") || "").toLowerCase();
        // Reject unexpected JSON error/wrapper payloads on a raw audio stream endpoint
        if (rawContentType.includes("application/json")) {
          return null;
        }
        const localReader = resp.body.getReader();
        reader = localReader;
        while (true) {
          const { done, value } = await localReader.read();
          if (done) return null;
          if (value && value.byteLength > 0) {
            const contentType = rawContentType.startsWith("audio/")
              ? rawContentType.split(";")[0].trim()
              : "audio/mpeg";
            return { firstChunk: value, reader: localReader, contentType };
          }
        }
      } catch {
        return null;
      }
    })();

    const timeoutPromise = new Promise<null>((resolve) => {
      firstByteTimer = setTimeout(() => {
        try {
          controller.abort();
        } catch {
          // Ignore abort errors
        }
        resolve(null);
      }, firstByteTimeoutMs);
    });

    const opened = await Promise.race([firstBytePromise, timeoutPromise]);
    if (firstByteTimer !== undefined) {
      clearTimeout(firstByteTimer);
      firstByteTimer = undefined;
    }
    if (!opened) {
      if (reader) {
        reader.cancel().catch(() => {});
      }
      return null;
    }

    const activeReader = opened.reader;
    let emittedFirst = false;
    const stream = new ReadableStream<Uint8Array>({
      async pull(streamController) {
        if (!emittedFirst) {
          emittedFirst = true;
          streamController.enqueue(opened.firstChunk);
          return;
        }
        try {
          const { done, value } = await activeReader.read();
          if (done) {
            streamController.close();
            return;
          }
          if (value && value.byteLength > 0) {
            streamController.enqueue(value);
          }
        } catch (err) {
          streamController.error(err);
        }
      },
      cancel() {
        try {
          controller.abort();
        } catch {
          // Ignore abort errors
        }
        activeReader.cancel().catch(() => {});
      },
    });

    return { stream, contentType: opened.contentType };
  } catch {
    if (reader) {
      reader.cancel().catch(() => {});
    }
    return null;
  } finally {
    externalSignal?.removeEventListener("abort", onExternalAbort);
    if (firstByteTimer !== undefined) {
      clearTimeout(firstByteTimer);
    }
  }
}

/**
 * Official Fish Audio HTTP chunked streaming (`POST /v1/tts`, `Transfer-Encoding: chunked`).
 * Sends the entire paragraph intact with `condition_on_previous_chunks: true`, `latency: "balanced"`,
 * and `cf-aig-skip-cache: true` (so Cloudflare AI Gateway does not buffer the audio stream; our Worker
 * caches full MP3s in R2 on EOF via `ReadableStream.tee()`).
 */
async function openFishAudioNativeStream(
  env: Env,
  text: string,
  voice: string,
  language: string,
  externalSignal?: AbortSignal
): Promise<OpenedAudioStream | null> {
  const token = (env.CF_AIG_TOKEN || "").trim();
  if (!token) return null;

  const accountId = env.CF_ACCOUNT_ID || env.CF_AI_GATEWAY_ACCOUNT_ID || "d8f6630c7869111a5139bc5ed4d24ace";
  const gatewayId = env.CF_AIG_GATEWAY_ID || env.CF_AI_GATEWAY_ID || "readerpod-ai-gateway";
  const model = (env.FISH_TTS_MODEL || "s3-pro-free").trim() || "s3-pro-free";
  const endpoint = `https://gateway.ai.cloudflare.com/v1/${accountId}/${gatewayId}/custom-fish-audio/v1/tts`;

  try {
    const admission = admitEdgeFishTtsCall(env, {
      skuId: "fish_audio:s3-pro-free",
      text,
      endpoint,
    });
    admission.guard.reconcile(admission.reservation.reservationId, {
      actualUnits: text.length,
      succeeded: true,
      reason: "fish_native_tts_admitted",
    });
  } catch {
    return null;
  }

  const headers: Record<string, string> = {
    "Content-Type": "application/json",
    "cf-aig-authorization": `Bearer ${token}`,
    "cf-aig-skip-cache": "true",
    "cf-aig-metadata": edgeAIGatewayMetadata("tts:fish_native_stream", "user_tap_tts"),
    model,
  };
  if (env.CF_AIG_BYOK_ALIAS) {
    headers["cf-aig-byok-alias"] = env.CF_AIG_BYOK_ALIAS;
  }

  const payload: Record<string, unknown> = {
    text,
    format: "mp3",
    sample_rate: 44100,
    mp3_bitrate: 128,
    latency: "balanced",
    normalize: true,
    condition_on_previous_chunks: true,
  };
  if (voice && !voice.startsWith("fish_official_")) {
    payload.reference_id = voice;
  }
  if (language && language.toLowerCase() !== "auto") {
    payload.language = language;
  }

  return openAudioStreamWithFirstByteTimeout(
    endpoint,
    {
      method: "POST",
      headers,
      body: JSON.stringify(payload),
    },
    FISH_NATIVE_FIRST_BYTE_TIMEOUT_MS,
    externalSignal
  );
}

/**
 * Same-voice Fish Audio `s3-pro` synthesis via Vercel AI Gateway (`POST /v4/ai/speech-model`).
 * Sends the entire unsplit paragraph with `conditionOnPreviousChunks: true` and generous 45s timeout.
 * Note: Vercel AI Gateway currently only exposes non-streaming JSON for `fish-audio/s3-pro`,
 * so this serves as our same-voice hedged route when native Fish HTTP streaming queues up.
 */
async function synthesizeViaVercelFishS3Pro(
  env: Env,
  text: string,
  voice: string,
  language: string,
  maxAttempts = 2,
  externalSignal?: AbortSignal
): Promise<{ bytes: ArrayBuffer; contentType: string } | null> {
  const token = (env.CF_AIG_TOKEN || "").trim();
  if (!token) return null;

  const accountId = env.CF_ACCOUNT_ID || env.CF_AI_GATEWAY_ACCOUNT_ID || "d8f6630c7869111a5139bc5ed4d24ace";
  const gatewayId = env.CF_AIG_GATEWAY_ID || env.CF_AI_GATEWAY_ID || "readerpod-ai-gateway";
  const endpoint = `https://gateway.ai.cloudflare.com/v1/${accountId}/${gatewayId}/custom-vercel-ai-gateway/v4/ai/speech-model`;

  try {
    const admission = admitEdgeFishTtsCall(env, {
      skuId: "vercel_ai_gateway:fish-audio/s3-pro",
      text,
      endpoint,
    });
    admission.guard.reconcile(admission.reservation.reservationId, {
      actualUnits: text.length,
      succeeded: true,
      reason: "vercel_fish_tts_admitted",
    });
  } catch {
    return null;
  }

  const headers: Record<string, string> = {
    "Content-Type": "application/json",
    "cf-aig-authorization": `Bearer ${token}`,
    "cf-aig-metadata": edgeAIGatewayMetadata("tts:vercel_fish_s3pro", "user_tap_tts"),
    "ai-gateway-protocol-version": "0.0.1",
    "ai-speech-model-specification-version": "4",
    "ai-model-id": "fish-audio/s3-pro",
  };
  if (env.CF_AIG_BYOK_ALIAS) {
    headers["cf-aig-byok-alias"] = env.CF_AIG_BYOK_ALIAS;
  }

  const payload: Record<string, unknown> = {
    text,
    outputFormat: "mp3",
    providerOptions: {
      fishAudio: {
        conditionOnPreviousChunks: true,
        latency: "balanced",
        normalize: true,
      },
    },
  };
  if (voice && !voice.startsWith("fish_official_")) {
    payload.voice = voice;
  }
  if (language && language.toLowerCase() !== "auto") {
    payload.language = language;
  }
  const serializedPayload = JSON.stringify(payload);

  for (let attempt = 0; attempt < maxAttempts; attempt += 1) {
    if (externalSignal?.aborted) return null;
    try {
      const timeoutSignal = AbortSignal.timeout(VERCEL_FISH_TIMEOUT_MS);
      const signal = externalSignal ? AbortSignal.any([externalSignal, timeoutSignal]) : timeoutSignal;
      const resp = await fetch(endpoint, {
        method: "POST",
        headers,
        body: serializedPayload,
        signal,
      });
      if (!resp.ok) {
        if ((resp.status === 429 || resp.status >= 500) && attempt + 1 < maxAttempts && !externalSignal?.aborted) {
          await new Promise((resolve) => setTimeout(resolve, 250 * (attempt + 1)));
          continue;
        }
        return null;
      }

      const rawContentType = (resp.headers.get("Content-Type") || "").toLowerCase();
      if (rawContentType.includes("application/json")) {
        const data = (await resp.json()) as {
          audio?: string | { base64?: string; data?: string };
          base64?: string;
          data?: string;
        };
        const base64Audio =
          typeof data.audio === "string"
            ? data.audio
            : typeof data.audio?.base64 === "string"
              ? data.audio.base64
              : typeof data.audio?.data === "string"
                ? data.audio.data
                : typeof data.base64 === "string"
                  ? data.base64
                  : typeof data.data === "string"
                    ? data.data
                    : null;
        if (!base64Audio) return null;
        const decoded = decodeBase64ToUint8Array(base64Audio);
        if (decoded.byteLength === 0) return null;
        return { bytes: decoded.buffer as ArrayBuffer, contentType: "audio/mpeg" };
      }

      const rawBytes = await resp.arrayBuffer();
      if (rawBytes.byteLength === 0) return null;

      // Fallback: handle JSON-encoded base64 even if upstream omitted application/json Content-Type
      const firstByte = new Uint8Array(rawBytes, 0, 1)[0];
      if (firstByte === 0x7b) {
        try {
          const textBody = new TextDecoder().decode(rawBytes);
          const data = JSON.parse(textBody) as {
            audio?: string | { base64?: string; data?: string };
            base64?: string;
            data?: string;
          };
          const base64Audio =
            typeof data.audio === "string"
              ? data.audio
              : typeof data.audio?.base64 === "string"
                ? data.audio.base64
                : typeof data.audio?.data === "string"
                  ? data.audio.data
                  : typeof data.base64 === "string"
                    ? data.base64
                    : typeof data.data === "string"
                      ? data.data
                      : null;
          if (base64Audio) {
            const decoded = decodeBase64ToUint8Array(base64Audio);
            if (decoded.byteLength > 0) {
              return { bytes: decoded.buffer as ArrayBuffer, contentType: "audio/mpeg" };
            }
          }
          return null;
        } catch {
          return null;
        }
      }

      const contentType = rawContentType.startsWith("audio/")
        ? rawContentType.split(";")[0].trim()
        : "audio/mpeg";
      return { bytes: rawBytes, contentType };
    } catch {
      if (externalSignal?.aborted) return null;
      if (attempt + 1 < maxAttempts) {
        await new Promise((resolve) => setTimeout(resolve, 250 * (attempt + 1)));
        continue;
      }
      return null;
    }
  }
  return null;
}

type HedgedFishTtsResult =
  | { kind: "stream"; stream: ReadableStream<Uint8Array>; contentType: string; ttsProvider: "fish_audio_stream" }
  | { kind: "bytes"; bytes: ArrayBuffer; contentType: string; ttsProvider: "vercel_fish_s3_pro" };

/**
 * Same-voice parallel hedge across Fish Audio's two exact-same `s3-pro` endpoints:
 *   1. T=0ms: Official Fish Audio HTTP chunked streaming (`custom-fish-audio/v1/tts`).
 *      If byte 1 arrives within `hedgeDelayMs`, ZERO secondary request is sent (0% overhead).
 *   2. T=hedgeDelayMs (or immediately if native fails fast): Same-voice `fish-audio/s3-pro` via
 *      Vercel AI Gateway launches in parallel while keeping native streaming alive.
 *   3. Whichever exact-same-voice route produces playable audio FIRST wins and aborts the loser.
 * NEVER falls back to `edge_tts` or any different voice.
 */
async function openHedgedFishAudioTts(
  env: Env,
  text: string,
  voice: string,
  language: string
): Promise<HedgedFishTtsResult | null> {
  const model = (env.FISH_TTS_MODEL || "s3-pro-free").trim() || "s3-pro-free";
  const defaultDelay = model.endsWith("-free") ? FISH_FREE_HEDGE_DELAY_MS : FISH_PAID_HEDGE_DELAY_MS;
  const configured = Number(env.FISH_TTS_HEDGE_DELAY_MS);
  const hedgeDelayMs =
    Number.isFinite(configured) && configured >= 10 && configured <= 15_000
      ? Math.round(configured)
      : defaultDelay;

  return new Promise<HedgedFishTtsResult | null>((resolve) => {
    let settled = false;
    let nativeDone = false;
    let vercelStarted = false;
    let vercelDone = false;
    let hedgeTimer: ReturnType<typeof setTimeout> | undefined;

    const nativeAbort = new AbortController();
    const vercelAbort = new AbortController();

    const clearTimer = () => {
      if (hedgeTimer !== undefined) {
        clearTimeout(hedgeTimer);
        hedgeTimer = undefined;
      }
    };

    const finish = (result: HedgedFishTtsResult | null) => {
      if (settled) return;
      settled = true;
      clearTimer();
      resolve(result);
    };

    const maybeFinishNull = () => {
      if (nativeDone && vercelStarted && vercelDone) {
        finish(null);
      }
    };

    const startVercel = () => {
      if (settled || vercelStarted) return;
      vercelStarted = true;
      clearTimer();
      void synthesizeViaVercelFishS3Pro(env, text, voice, language, 2, vercelAbort.signal)
        .then((vercelResult) => {
          vercelDone = true;
          if (settled) return;
          if (vercelResult && vercelResult.bytes.byteLength > 0) {
            try {
              nativeAbort.abort();
            } catch {
              // Ignore abort errors
            }
            finish({
              kind: "bytes",
              bytes: vercelResult.bytes,
              contentType: vercelResult.contentType,
              ttsProvider: "vercel_fish_s3_pro",
            });
            return;
          }
          maybeFinishNull();
        })
        .catch(() => {
          vercelDone = true;
          maybeFinishNull();
        });
    };

    hedgeTimer = setTimeout(startVercel, hedgeDelayMs);

    void openFishAudioNativeStream(env, text, voice, language, nativeAbort.signal)
      .then((fishStream) => {
        nativeDone = true;
        if (settled) {
          if (fishStream) {
            fishStream.stream.cancel().catch(() => {});
          }
          return;
        }
        if (fishStream) {
          try {
            vercelAbort.abort();
          } catch {
            // Ignore abort errors
          }
          finish({
            kind: "stream",
            stream: fishStream.stream,
            contentType: fishStream.contentType,
            ttsProvider: "fish_audio_stream",
          });
          return;
        }
        // Native stream failed fast — launch same-voice Vercel immediately without waiting for hedgeTimer
        if (!vercelStarted) {
          startVercel();
        } else {
          maybeFinishNull();
        }
      })
      .catch(() => {
        nativeDone = true;
        if (settled) return;
        if (!vercelStarted) {
          startVercel();
        } else {
          maybeFinishNull();
        }
      });
  });
}

/**
 * Direct Cloudflare AI Gateway HTTP stream for Xiaomi MiMo TTS (`POST custom-xiaomi-mimo/v1/audio/speech`).
 */
async function openXiaomiMimoStream(
  env: Env,
  text: string,
  voice: string
): Promise<OpenedAudioStream | null> {
  const token = (env.CF_AIG_TOKEN || "").trim();
  if (!token) return null;

  const accountId = env.CF_ACCOUNT_ID || env.CF_AI_GATEWAY_ACCOUNT_ID || "d8f6630c7869111a5139bc5ed4d24ace";
  const gatewayId = env.CF_AIG_GATEWAY_ID || env.CF_AI_GATEWAY_ID || "readerpod-ai-gateway";
  const model = (env.MIMO_TTS_MODEL || "mimo-v2.6-tts").trim() || "mimo-v2.6-tts";
  const endpoint = `https://gateway.ai.cloudflare.com/v1/${accountId}/${gatewayId}/custom-xiaomi-mimo/v1/audio/speech`;

  const headers: Record<string, string> = {
    "Content-Type": "application/json",
    "cf-aig-authorization": `Bearer ${token}`,
    "cf-aig-skip-cache": "true",
    "cf-aig-metadata": edgeAIGatewayMetadata("tts:xiaomi_mimo_stream", "user_tap_tts"),
  };
  if (env.CF_AIG_BYOK_ALIAS) {
    headers["cf-aig-byok-alias"] = env.CF_AIG_BYOK_ALIAS;
  }

  return openAudioStreamWithFirstByteTimeout(
    endpoint,
    {
      method: "POST",
      headers,
      body: JSON.stringify({
        model,
        voice,
        input: text,
        response_format: "mp3",
      }),
    },
    MIMO_STREAM_FIRST_BYTE_TIMEOUT_MS
  );
}

async function drainStreamToArrayBuffer(stream: ReadableStream<Uint8Array>): Promise<ArrayBuffer | null> {
  const reader = stream.getReader();
  const chunks: Uint8Array[] = [];
  let totalBytes = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value && value.byteLength > 0) {
        chunks.push(value);
        totalBytes += value.byteLength;
      }
    }
    if (totalBytes === 0) return null;
    const merged = new Uint8Array(totalBytes);
    let offset = 0;
    for (const part of chunks) {
      merged.set(part, offset);
      offset += part.byteLength;
    }
    return merged.buffer as ArrayBuffer;
  } catch {
    return null;
  } finally {
    reader.releaseLock();
  }
}

export async function handleCachedTtsSynthesize(
  request: Request,
  env: Env,
  ctx?: Pick<ExecutionContext, "waitUntil">,
  upstreamFetcher?: (req: Request) => Promise<Response>
): Promise<Response> {
  const rawBody = await request.text();
  interface TtsProxyBody {
    text?: string;
    provider?: string;
    voice_id?: string;
    voice?: string;
    language?: string;
    lang?: string;
    speed?: number | string;
  }

  let parsedBody: TtsProxyBody | null = null;

  try {
    parsedBody = JSON.parse(rawBody) as TtsProxyBody | null;
  } catch {
    parsedBody = null;
  }

  const rawText = (parsedBody?.text || "").trim();
  const normalizedText = normalizeCacheText(rawText);
  const requestedProvider = (parsedBody?.provider || "edge_tts").trim();
  const requestedVoice = (parsedBody?.voice_id || parsedBody?.voice || "en-US-AriaNeural").trim();
  const lang = (parsedBody?.language || parsedBody?.lang || "").trim();
  const bucket = env.CONTENT_BUCKET;
  let r2Key: string | null = null;

  if (bucket && normalizedText) {
    const speed =
      parsedBody?.speed !== undefined && parsedBody?.speed !== null ? String(parsedBody.speed) : "1";
    const hash = await sha256Hex(`${requestedProvider}|${requestedVoice}|${lang}|${speed}|${normalizedText}`);
    r2Key = `cache/tts/v1/${hash}.bin`;

    try {
      const cached = await bucket.get(r2Key);
      if (cached) {
        const cachedProvider = cached.customMetadata?.ttsProvider;
        // Auto-heal poisoned R2 entries where a legacy timeout cached `edge_tts_fallback` under
        // a `fish_audio` or `xiaomi_mimo` voice key.
        const isPoisonedFallbackCache =
          requestedProvider !== "edge_tts" && cachedProvider === "edge_tts_fallback";
        if (!isPoisonedFallbackCache) {
          const hitHeaders: Record<string, string> = {
            "Content-Type": cached.httpMetadata?.contentType || "audio/mpeg",
            "X-ReaderPod-Cache": "HIT",
            "Cache-Control": "public, max-age=86400",
          };
          if (cachedProvider) {
            hitHeaders["X-ReaderPod-TTS-Provider"] = cachedProvider;
          }
          return new Response(cached.body, {
            status: 200,
            headers: hitHeaders,
          });
        }
      }
    } catch {
      // Fall through to TTS synthesis on R2 read error
    }
  }

  const fetchUpstream = (req: Request): Promise<Response> =>
    upstreamFetcher ? upstreamFetcher(req) : getContainer(env.DJANGO_BACKEND, "primary").fetch(req);

  const persistBytesAndReturn = async (
    audioBytes: ArrayBuffer,
    contentType: string,
    ttsProvider: string,
    status = 200
  ): Promise<Response> => {
    if (bucket && r2Key && audioBytes.byteLength > 0) {
      await scheduleR2Write(
        ctx,
        bucket.put(r2Key, audioBytes, {
          httpMetadata: { contentType },
          customMetadata: { ttsProvider },
        })
      );
    }
    return new Response(audioBytes, {
      status,
      headers: {
        "Content-Type": contentType,
        "X-ReaderPod-Cache": "MISS",
        "X-ReaderPod-TTS-Provider": ttsProvider,
      },
    });
  };

  const streamAndCacheResponse = (
    bodyStream: ReadableStream<Uint8Array>,
    contentType: string,
    ttsProvider: string,
    status = 200
  ): Response => {
    let responseBody: ReadableStream<Uint8Array> = bodyStream;
    if (bucket && r2Key) {
      const [clientBranch, cacheBranch] = bodyStream.tee();
      responseBody = clientBranch;
      const cacheKeyToWrite = r2Key;
      const cacheWritePromise = drainStreamToArrayBuffer(cacheBranch).then(async (fullBytes) => {
        if (fullBytes && fullBytes.byteLength > 0) {
          await bucket.put(cacheKeyToWrite, fullBytes, {
            httpMetadata: { contentType },
            customMetadata: { ttsProvider },
          });
        }
      });
      if (ctx) {
        ctx.waitUntil(cacheWritePromise.catch(() => {}));
      } else {
        // In unit tests without ExecutionContext, start draining immediately so cache populates on EOF
        cacheWritePromise.catch(() => {});
      }
    }
    return new Response(responseBody, {
      status,
      headers: {
        "Content-Type": contentType,
        "X-ReaderPod-Cache": "MISS",
        "X-ReaderPod-TTS-Provider": ttsProvider,
      },
    });
  };

  // STRICT SAME-VOICE POLICY (Zero silent cross-voice fallback):
  //   `fish_audio`:
  //     Parallel same-voice hedge between:
  //     1. Official Fish Audio HTTP chunked stream (`POST custom-fish-audio/v1/tts`, `condition_on_previous_chunks: true`, `cf-aig-skip-cache: true`)
  //     2. Same-voice Fish Audio `s3-pro` via Vercel AI Gateway (`POST custom-vercel-ai-gateway/v4/ai/speech-model`, unsplit)
  //     NEVER falls back to `edge_tts` or any other voice. Returns explicit 503 JSON on failure.
  if (requestedProvider === "fish_audio" && rawText) {
    if (env.CF_AIG_TOKEN) {
      const winner = await openHedgedFishAudioTts(env, rawText, requestedVoice, lang);
      if (winner) {
        if (winner.kind === "stream") {
          return streamAndCacheResponse(winner.stream, winner.contentType, winner.ttsProvider);
        }
        return persistBytesAndReturn(winner.bytes, winner.contentType, winner.ttsProvider);
      }
    } else if (upstreamFetcher) {
      const sameVoiceReq = new Request(request.url, {
        method: request.method,
        headers: request.headers,
        body: rawBody,
      });
      const upstreamResp = await fetchUpstream(sameVoiceReq);
      if (upstreamResp.ok && upstreamResp.body) {
        const contentType = upstreamResp.headers.get("Content-Type") || "audio/mpeg";
        return streamAndCacheResponse(upstreamResp.body, contentType, "fish_audio_stream", upstreamResp.status);
      }
    }

    return Response.json(
      {
        code: "TTS_UPSTREAM_UNAVAILABLE",
        provider: "fish_audio",
        voice_id: requestedVoice,
        message: "Selected Fish Audio voice is temporarily unavailable. Please try again.",
      },
      { status: 503, headers: { "Cache-Control": "no-store" } }
    );
  }

  // `xiaomi_mimo`: stream directly via Cloudflare AI Gateway BYOK (ZERO fallback to edge_tts)
  if (requestedProvider === "xiaomi_mimo" && rawText) {
    if (env.CF_AIG_TOKEN) {
      const mimoStream = await openXiaomiMimoStream(env, rawText, requestedVoice);
      if (mimoStream) {
        return streamAndCacheResponse(mimoStream.stream, mimoStream.contentType, "xiaomi_mimo_stream");
      }
      return Response.json(
        {
          code: "TTS_UPSTREAM_UNAVAILABLE",
          provider: "xiaomi_mimo",
          voice_id: requestedVoice,
          message: "Selected MiMo voice is temporarily unavailable. Please try again.",
        },
        { status: 503, headers: { "Cache-Control": "no-store" } }
      );
    }
  }

  // `edge_tts` (or explicit container fallback when CF_AIG_TOKEN is absent): stream from Django StreamingHttpResponse
  const forwarded = new Request(request.url, {
    method: request.method,
    headers: request.headers,
    body: rawBody,
  });

  const upstream = await fetchUpstream(forwarded);
  if (!upstream) {
    return Response.json(
      { code: "TTS_UPSTREAM_TIMEOUT", message: "TTS synthesis timed out." },
      { status: 504, headers: { "Cache-Control": "no-store" } }
    );
  }

  if (!upstream.ok) {
    return upstream;
  }

  const contentType = upstream.headers.get("Content-Type") || "audio/mpeg";
  if (upstream.body) {
    return streamAndCacheResponse(upstream.body, contentType, requestedProvider, upstream.status);
  }
  const audioBytes = await upstream.arrayBuffer();
  return persistBytesAndReturn(audioBytes, contentType, requestedProvider, upstream.status);
}

export class DjangoBackendContainer extends Container<Env> {
  defaultPort = 8000;
  sleepAfter = "10m";

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    const workerSharedSecret = getConfiguredWorkerSecret(env);
    const r2Endpoint =
      (env.CLOUDFLARE_R2_ENDPOINT || "").trim() ||
      ((env.CF_ACCOUNT_ID || "").trim()
        ? `https://${(env.CF_ACCOUNT_ID || "").trim()}.r2.cloudflarestorage.com`
        : "");
    this.envVars = {
      CLERK_ISSUER: env.CLERK_ISSUER ?? "",
      CLERK_JWKS_URL: env.CLERK_JWKS_URL ?? "",
      CLOUDFLARE_R2_BUCKET: env.CLOUDFLARE_R2_BUCKET ?? "readerpod-content",
      ...(r2Endpoint ? { CLOUDFLARE_R2_ENDPOINT: r2Endpoint } : {}),
      ...(env.CLOUDFLARE_R2_ACCESS_KEY_ID
        ? { CLOUDFLARE_R2_ACCESS_KEY_ID: env.CLOUDFLARE_R2_ACCESS_KEY_ID }
        : {}),
      ...(env.CLOUDFLARE_R2_SECRET_ACCESS_KEY
        ? { CLOUDFLARE_R2_SECRET_ACCESS_KEY: env.CLOUDFLARE_R2_SECRET_ACCESS_KEY }
        : {}),
      ...(env.DJANGO_AUTO_MIGRATE ? { DJANGO_AUTO_MIGRATE: env.DJANGO_AUTO_MIGRATE } : {}),
      ...(workerSharedSecret
        ? {
            WORKER_SHARED_SECRET: workerSharedSecret,
            INTERNAL_WORKER_SECRET: workerSharedSecret,
          }
        : {}),
      ...(env.DATABASE_URL ? { DATABASE_URL: env.DATABASE_URL } : {}),
      ...(env.POSTHOG_PROJECT_TOKEN ? { POSTHOG_PROJECT_TOKEN: env.POSTHOG_PROJECT_TOKEN } : {}),
      ...(env.POSTHOG_HOST ? { POSTHOG_HOST: env.POSTHOG_HOST } : {}),
      ...(env.CF_ACCOUNT_ID ? { CF_ACCOUNT_ID: env.CF_ACCOUNT_ID } : {}),
      ...(env.CF_AIG_GATEWAY_ID ? { CF_AIG_GATEWAY_ID: env.CF_AIG_GATEWAY_ID } : {}),
      ...(env.CF_AIG_TOKEN ? { CF_AIG_TOKEN: env.CF_AIG_TOKEN } : {}),
      ...(env.CF_AIG_BYOK_ALIAS ? { CF_AIG_BYOK_ALIAS: env.CF_AIG_BYOK_ALIAS } : {}),
      ...(env.CF_AIG_FIRECRAWL_PROVIDER
        ? { CF_AIG_FIRECRAWL_PROVIDER: env.CF_AIG_FIRECRAWL_PROVIDER }
        : {}),
      ...(env.CF_VERTEX_PROJECT_ID ? { CF_VERTEX_PROJECT_ID: env.CF_VERTEX_PROJECT_ID } : {}),
      ...(env.CF_VERTEX_REGION ? { CF_VERTEX_REGION: env.CF_VERTEX_REGION } : {}),
      ...(env.AI_GATEWAY_MODEL ? { CLOUDFLARE_AI_GATEWAY_MODEL: env.AI_GATEWAY_MODEL } : {}),
      ...(env.EXTRACTION_DOMAIN_BLOCKLIST
        ? { EXTRACTION_DOMAIN_BLOCKLIST: env.EXTRACTION_DOMAIN_BLOCKLIST }
        : {}),
      ...(env.EXTRACTION_BLOCKLIST_EXTRA
        ? { EXTRACTION_BLOCKLIST_EXTRA: env.EXTRACTION_BLOCKLIST_EXTRA }
        : {}),
      ...(env.PAYWALL_ALLOWLIST_DOMAINS
        ? { PAYWALL_ALLOWLIST_DOMAINS: env.PAYWALL_ALLOWLIST_DOMAINS }
        : {}),
      ...(env.TYPESAFE_API_KEY ? { TYPESAFE_API_KEY: env.TYPESAFE_API_KEY } : {}),
      ...(env.JEV_MODEL ? { JEV_MODEL: env.JEV_MODEL } : {}),
      ...(env.JEV_MONTHLY_BUDGET_USD ? { JEV_MONTHLY_BUDGET_USD: env.JEV_MONTHLY_BUDGET_USD } : {}),
      ...(env.FIRECRAWL_API_KEY ? { FIRECRAWL_API_KEY: env.FIRECRAWL_API_KEY } : {}),
      ...(env.RSSHUB_BASE_URL ? { RSSHUB_BASE_URL: env.RSSHUB_BASE_URL } : {}),
      ...(env.FIRECRAWL_LOCAL_URL ? { FIRECRAWL_LOCAL_URL: env.FIRECRAWL_LOCAL_URL } : {}),
      ...(env.FIRECRAWL_LOCAL_TOKEN ? { FIRECRAWL_LOCAL_TOKEN: env.FIRECRAWL_LOCAL_TOKEN } : {}),
      ...(env.CF_BROWSER_RUN_URL ? { CF_BROWSER_RUN_URL: env.CF_BROWSER_RUN_URL } : {}),
      ...(env.ALLOW_PAID_EXTRACTION_FALLBACK
        ? { ALLOW_PAID_EXTRACTION_FALLBACK: env.ALLOW_PAID_EXTRACTION_FALLBACK }
        : {}),
      ...(env.DISCOVER_JEV_PERSONALIZED_RERANK
        ? { DISCOVER_JEV_PERSONALIZED_RERANK: env.DISCOVER_JEV_PERSONALIZED_RERANK }
        : {}),
    };
  }
}

export { RssHubContainer, RssIngestionWorkflow };

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    const requestId = resolveSafeRequestId(request);
    const response = await this.handleFetch(request, env, ctx);
    return withRequestIdHeader(response, requestId);
  },

  async handleFetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname === "/health") {
      return Response.json({
        status: "ok",
        gateway: "cloudflare-worker",
        container_backend: "enabled",
        vertex_model: VERTEX_MODEL,
        domain: "getreaderpod.app",
        prompt_versions: {
          translation: TRANSLATION_PROMPT_VERSION,
          folio_summary: FOLIO_SUMMARY_PROMPT_VERSION,
          folio_qa: FOLIO_QA_PROMPT_VERSION,
        },
      });
    }
    if (url.pathname === "/v1/ops/canary") {
      return handleOpsCanary(request, env, ctx);
    }
    if (request.method === "POST" && url.pathname === "/v1/ops/discover/prewarm") {
      // Discover V2 (2026-12-09, Issues #11 & #14, ADR-0014): Background AI pre-warming is permanently disabled.
      return Response.json(
        {
          code: "DISCOVER_PREWARM_DISABLED",
          reason: DISCOVER_PREWARM_DISABLED_REASON,
          message:
            "Discover background AI pre-warming (translation, summaries, TTS, STT) is permanently disabled per 2026-12-09 ADR-0014. User-initiated on-demand Reader actions remain active.",
        },
        { status: 410, headers: { "Cache-Control": "no-store" } }
      );
    }
    if (!isBackendReservedPath(url.pathname)) {
      return handlePloySiteProxy(request, env.PLOY_SITE_ORIGIN);
    }

    let verifiedApiUserId: string | undefined;
    if (url.pathname.startsWith("/v1/") && extractPersonalApiToken(request)) {
      const verified = await verifyPersonalApiToken(request, env);
      if (!verified.ok || !verified.userId) {
        return Response.json(
          { code: "UNAUTHORIZED", message: "Invalid or revoked personal API token" },
          {
            status: 401,
            headers: {
              "WWW-Authenticate": 'Bearer error="invalid_token"',
              "Cache-Control": "no-store",
            },
          }
        );
      }
      verifiedApiUserId = verified.userId;
    }

    if (request.method === "GET" && url.pathname === "/v1/email/preview") {
      const tpl = (url.searchParams.get("template") || "welcome") as EmailTemplateName;
      const samplePayloads: EmailTemplatePayloads = {
        welcome: { userName: "Alex", appUrl: "https://getreaderpod.app" },
        verification_code: { code: "482910", expiresMinutes: 10 },
        support_receipt: { ticketId: "RP-1042", topic: "Bilingual Reader", messagePreview: "Love the bilingual mode!" },
        kindle_setup: { kindleEmail: "reader@kindle.com" },
        reading_digest: {
          userName: "Alex",
          periodLabel: "Weekly Digest",
          items: [
            { title: "How to Think for Yourself", source: "paulgraham.com", url: "https://paulgraham.com/think.html", minutes: 16 },
          ],
        },
      };
      const payload = samplePayloads[tpl] || samplePayloads.welcome;
      const rendered = renderEmailTemplate(tpl in samplePayloads ? tpl : "welcome", payload as never);
      return new Response(rendered.html, {
        status: 200,
        headers: { "Content-Type": "text/html; charset=utf-8" },
      });
    }
    if (request.method === "POST" && url.pathname === "/v1/email/send-template") {
      return handleSendTemplateEmail(request, env);
    }
    if (request.method === "GET" && (url.pathname === "/v1/library" || url.pathname === "/v1/library/")) {
      const hasWorkerSecret = hasValidWorkerSecret(request, env);
      const hasAuthHeader = Boolean((request.headers.get("Authorization") || "").trim());
      if (!hasWorkerSecret && !hasAuthHeader) {
        return Response.json(
          { code: "UNAUTHORIZED", message: "Authorization Bearer token is required" },
          { status: 401, headers: { "WWW-Authenticate": "Bearer", "Cache-Control": "no-store" } }
        );
      }
      const auth = await verifyOptionalEdgeAuth(request, env, verifiedApiUserId);
      if (!auth.ok) return auth.response;

      if (!env.DJANGO_BACKEND && !containerFetchOverride) {
        return Response.json(
          {
            code: "BACKEND_UNAVAILABLE",
            message: "Django backend container binding is not configured.",
          },
          { status: 503, headers: { "Cache-Control": "no-store" } }
        );
      }

      const forwarded = buildContainerForwardRequest(request, {
        pathname: "/v1/library/items",
        verifiedApiUserId: auth.authType === "personal_api_token" ? auth.userId : undefined,
        workerSecret: getConfiguredWorkerSecret(env),
      });
      try {
        return await fetchDjangoContainer(env, forwarded);
      } catch (err) {
        return Response.json(
          {
            code: "BACKEND_UNAVAILABLE",
            message: err instanceof Error ? err.message : "Django backend request failed.",
          },
          { status: 503, headers: { "Cache-Control": "no-store" } }
        );
      }
    }
    if (request.method === "POST" && url.pathname === "/v1/translations/blocks/stream") {
      const auth = await verifyOptionalEdgeAuth(request, env, verifiedApiUserId);
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "translation");
      if (limited) return limited;
      return handleLiveBlockTranslationStream(request, env, ctx);
    }
    if (request.method === "POST" && url.pathname === "/v1/translations/blocks") {
      const auth = await verifyOptionalEdgeAuth(request, env, verifiedApiUserId);
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "translation");
      if (limited) return limited;
      return handleLiveBlockTranslation(request, env, ctx);
    }
    if (
      request.method === "POST" &&
      (url.pathname === "/v1/co-reader/co-reader/ask" || url.pathname === "/v1/ai/coreader/ask")
    ) {
      const auth = await verifyOptionalEdgeAuth(request, env, verifiedApiUserId);
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "coreader");
      if (limited) return limited;
      return handleLiveCoReaderAsk(request, env, false, ctx);
    }
    if (
      request.method === "POST" &&
      (url.pathname === "/v1/co-reader/co-reader/summary" || url.pathname === "/v1/ai/coreader/summary")
    ) {
      const auth = await verifyOptionalEdgeAuth(request, env, verifiedApiUserId);
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "coreader");
      if (limited) return limited;
      return handleLiveCoReaderAsk(request, env, true, ctx);
    }
    if (
      request.method === "POST" &&
      (url.pathname === "/v1/reader-audio/audio/synthesize" || url.pathname === "/v1/tts")
    ) {
      return handleCachedTtsSynthesize(request, env, ctx);
    }
    if (
      request.method === "GET" &&
      (url.pathname === "/v1/reader-audio/audio/voices" || url.pathname === "/v1/reader-audio/voices")
    ) {
      return handleListDynamicVoices(request);
    }
    if (request.method === "GET" && url.pathname === "/v1/authors/resolve") {
      return handleAuthorResolve(request, ctx, env);
    }
    if (
      (request.method === "GET" || request.method === "HEAD") &&
      url.pathname.startsWith("/v1/authors/avatar/")
    ) {
      const avatarKey = url.pathname.slice("/v1/authors/avatar/".length).replace(/\/+$/, "");
      return handleAuthorAvatarServe(request, avatarKey, env);
    }
    if (request.method === "POST" && url.pathname === "/v1/authors/batch") {
      const limited = checkEdgeRateLimit(request, env, "authors");
      if (limited) return limited;
      return handleAuthorBatchLookup(request, env);
    }
    if (request.method === "POST" && url.pathname === "/v1/authors/enrich") {
      const auth = await verifyOptionalEdgeAuth(request, env, verifiedApiUserId);
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "authors");
      if (limited) return limited;
      return handleAuthorEnrichRequest(request, ctx, env);
    }
    if (request.method === "GET" && url.pathname.startsWith("/v1/authors/")) {
      const subPath = url.pathname.slice("/v1/authors/".length).replace(/\/+$/, "");
      if (subPath.endsWith("/articles")) {
        const authorId = subPath.slice(0, -"/articles".length).replace(/\/+$/, "");
        if (
          authorId &&
          !authorId.includes("/") &&
          authorId !== "resolve" &&
          authorId !== "enrich" &&
          authorId !== "batch" &&
          authorId !== "upsert" &&
          authorId !== "avatar"
        ) {
          return handleAuthorArticlesPage(request, authorId, ctx, env);
        }
      }
      if (
        subPath &&
        !subPath.includes("/") &&
        subPath !== "resolve" &&
        subPath !== "enrich" &&
        subPath !== "batch" &&
        subPath !== "upsert" &&
        subPath !== "avatar"
      ) {
        return handleAuthorById(request, subPath, ctx, env);
      }
    }
    if (request.method === "GET" && url.pathname === "/v1/publishers/brand") {
      return handlePublisherBrandGet(request, env, ctx, {
        checkMissRateLimit: () => checkEdgeRateLimit(request, env, "publishers"),
      });
    }
    if (
      (request.method === "GET" || request.method === "HEAD") &&
      url.pathname.startsWith("/v1/publishers/asset/")
    ) {
      const assetKey = url.pathname.slice("/v1/publishers/asset/".length).replace(/\/+$/, "");
      return handlePublisherAssetServe(request, assetKey, env);
    }
    if (request.method === "POST" && url.pathname === "/v1/publishers/brand/enrich") {
      const auth = await verifyOptionalEdgeAuth(request, env, verifiedApiUserId);
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "publishers");
      if (limited) return limited;
      return handlePublisherBrandEnrichPost(request, env, ctx);
    }
    if (request.method === "POST" && url.pathname === "/v1/entities/resolve") {
      const auth = await verifyOptionalEdgeAuth(request, env, verifiedApiUserId);
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "entities");
      if (limited) return limited;
      return handleEntityResolve(request, env, callVertexGemini);
    }
    if (request.method === "POST" && url.pathname === "/v1/extract") {
      const auth = await verifyOptionalEdgeAuth(request, env, verifiedApiUserId);
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "extract");
      if (limited) return limited;
      return handleWebExtract(request, env, ctx);
    }
    if (request.method === "POST" && url.pathname === "/v1/feeds/fetch") {
      const auth = await verifyOptionalEdgeAuth(request, env, verifiedApiUserId);
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "feeds");
      if (limited) return limited;
      return handleFeedFetch(request, env, ctx);
    }
    if (request.method === "POST" && url.pathname === "/v1/articles/classify") {
      const auth = await verifyOptionalEdgeAuth(request, env, verifiedApiUserId);
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "classify");
      if (limited) return limited;
      return handleClassifyArticle(request, env, ctx);
    }
    if (url.pathname.startsWith("/v1/integrations/")) {
      const normalizedPath = url.pathname.replace(/\/+$/, "");
      const isPublicOAuthCallback =
        request.method === "GET" && normalizedPath === "/v1/integrations/gmail/callback";
      if (!isPublicOAuthCallback) {
        const auth = await verifyOptionalEdgeAuth(request, env, verifiedApiUserId);
        if (!auth.ok) return auth.response;
      }
      const limited = checkEdgeRateLimit(request, env, "integrations");
      if (limited) return limited;
      const integrationResp = await handleIntegrationsRoute(request, env);
      if (integrationResp) return integrationResp;
    }
    if (request.method === "POST" && url.pathname === "/v1/discovery/search") {
      return handleDiscoverySearch(request, env);
    }
    if (
      request.method === "GET" &&
      (url.pathname === "/v1/discover/feed" || url.pathname.startsWith("/v1/discover/sections/"))
    ) {
      const refreshParam = (url.searchParams.get("refresh") || "").trim().toLowerCase();
      const forceCatalogSync =
        refreshParam === "catalog" ||
        url.searchParams.get("force_sync") === "1" ||
        url.searchParams.get("force_sync") === "true";
      if (forceCatalogSync && !hasValidWorkerSecret(request, env)) {
        return Response.json(
          {
            code: "UNAUTHORIZED",
            message: "X-Worker-Secret is required for Discover catalog force sync",
          },
          { status: 401, headers: { "Cache-Control": "no-store" } }
        );
      }
      const verifiedDiscoverUserId = await resolveDiscoverSignalUserId(request, env, verifiedApiUserId);
      const effectiveRequest = await discoverRequestWithVerifiedUser(request, verifiedDiscoverUserId);
      const hasUserCredential = Boolean((request.headers.get("Authorization") || "").trim());
      const sectionSlug = url.pathname.startsWith("/v1/discover/sections/")
        ? decodeURIComponent(url.pathname.slice("/v1/discover/sections/".length)).replace(/\/+$/, "")
        : "";
      const backendOwnsSection = sectionSlug === "for_you" || sectionSlug === "because_you_read";
      const canUseBackend =
        hasUserCredential &&
        Boolean(env.DJANGO_BACKEND || containerFetchOverride) &&
        (url.pathname === "/v1/discover/feed" || backendOwnsSection);
      const backendPromise = canUseBackend
        ? fetchDjangoContainer(
            env,
            buildContainerForwardRequest(effectiveRequest, {
              verifiedApiUserId,
              workerSecret: getConfiguredWorkerSecret(env),
            })
          ).catch(() => null)
        : null;

      if (url.pathname === "/v1/discover/feed") {
        const edgeResp = await handleDiscoverFeed(effectiveRequest, env, ctx);
        const backendResp = backendPromise ? await backendPromise : null;
        if (backendResp?.status === 200) {
          try {
            const [edgePayload, backendPayload] = await Promise.all([
              edgeResp.clone().json() as Promise<Record<string, unknown>>,
              backendResp.json() as Promise<Record<string, unknown>>,
            ]);
            const merged = mergeBackendPersonalizedDiscoverFeed(edgePayload, backendPayload);
            return Response.json(merged, {
              status: 200,
              headers: {
                "Cache-Control": "private, max-age=60",
                Vary: "Authorization",
                "X-Discover-Cache": edgeResp.headers.get("X-Discover-Cache") || "hybrid",
                "X-Discover-Ranking-Engine": "postgres_bm25_sql_hybrid",
              },
            });
          } catch {
            // Fall through to the complete Edge feed if either payload is malformed.
          }
        }
        return edgeResp;
      }

      const slug = sectionSlug;
      if (backendOwnsSection && backendPromise) {
        const backendResp = await backendPromise;
        if (backendResp?.status === 200) {
          try {
            const payload = normalizeBackendDiscoverSectionPayload(
              (await backendResp.json()) as Record<string, unknown>
            );
            const cards = Array.isArray(payload.cards) ? payload.cards : [];
            if (cards.length > 0) {
              return Response.json(payload, {
                status: 200,
                headers: {
                  "Cache-Control": backendResp.headers.get("Cache-Control") || "private, max-age=60",
                  "X-Discover-Ranking-Engine": "postgres_bm25_sql_hybrid",
                },
              });
            }
          } catch {
            // Fall through to the bounded R2 snapshot when the Django payload is malformed.
          }
        }
      }
      return handleDiscoverSectionPage(effectiveRequest, slug, env, ctx);
    }
    if (request.method === "POST" && url.pathname === "/v1/discover/signals") {
      const signalUserId = await resolveDiscoverSignalUserId(request, env, verifiedApiUserId);
      const effectiveRequest = await discoverRequestWithVerifiedUser(request, signalUserId);
      const replicationRequest = effectiveRequest.clone();
      let replicationPayload: Record<string, unknown> | null = null;
      try {
        const parsed = await replicationRequest.clone().json();
        if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
          replicationPayload = parsed as Record<string, unknown>;
        }
      } catch {
        replicationPayload = null;
      }
      const edgeResp = await handleDiscoverSignals(effectiveRequest, env, ctx);
      const hasUserCredential = Boolean((request.headers.get("Authorization") || "").trim());
      if (edgeResp.status < 300 && hasUserCredential && (env.DJANGO_BACKEND || containerFetchOverride)) {
        const itemUrl = typeof replicationPayload?.item_url === "string" ? replicationPayload.item_url.trim() : "";
        const signal = typeof replicationPayload?.signal === "string" ? replicationPayload.signal.trim() : "";
        const validSignals = new Set(["open", "save", "thumbs_up", "thumbs_down", "dismiss", "undo_not_interested"]);
        const queued =
          signalUserId && itemUrl && validSignals.has(signal)
            ? await enqueueDiscoverUserSignal(env, {
                api_user_id: signalUserId,
                item_url: itemUrl,
                signal: signal as "open" | "save" | "thumbs_up" | "thumbs_down" | "dismiss" | "undo_not_interested",
                timestamp:
                  typeof replicationPayload?.timestamp === "string" ? replicationPayload.timestamp : undefined,
                section: typeof replicationPayload?.section === "string" ? replicationPayload.section : undefined,
                topics: Array.isArray(replicationPayload?.topics)
                  ? replicationPayload.topics.filter((topic): topic is string => typeof topic === "string")
                  : undefined,
                source_domain:
                  typeof replicationPayload?.source_domain === "string" ? replicationPayload.source_domain : undefined,
              })
            : false;
        if (!queued) {
          const replication = fetchDjangoContainer(
            env,
            buildContainerForwardRequest(replicationRequest, {
              verifiedApiUserId: signalUserId,
              workerSecret: getConfiguredWorkerSecret(env),
            })
          ).catch(() => null);
          if (ctx?.waitUntil) {
            ctx.waitUntil(replication);
          } else {
            await replication;
          }
        }
      }
      return edgeResp;
    }
    if (request.method === "GET" && url.pathname === "/v1/discover/related") {
      const hasUserCredential = Boolean((request.headers.get("Authorization") || "").trim());
      const backendPromise =
        hasUserCredential && Boolean(env.DJANGO_BACKEND || containerFetchOverride)
          ? fetchDjangoContainer(
              env,
              buildContainerForwardRequest(request, {
                verifiedApiUserId,
                workerSecret: getConfiguredWorkerSecret(env),
              })
            ).catch(() => null)
          : null;
      const edgeResp = await handleDiscoverRelated(request, env, ctx);
      const backendResp = backendPromise ? await backendPromise : null;
      if (backendResp?.status === 200) {
        try {
          const payload = normalizeBackendDiscoverSectionPayload(
            (await backendResp.json()) as Record<string, unknown>
          );
          if (Array.isArray(payload.cards)) {
            return Response.json(payload, {
              status: 200,
              headers: {
                "Cache-Control": "private, max-age=60",
                Vary: "Authorization",
                "X-Discover-Ranking-Engine": "postgres_bm25_sql_hybrid",
              },
            });
          }
        } catch {
          // Fall through to the bounded R2 snapshot when the Django payload is malformed.
        }
      }
      return edgeResp;
    }
    if (
      request.method === "POST" &&
      (url.pathname === "/v1/library/imports" || url.pathname === "/v1/library/imports/")
    ) {
      return handleLibraryImportWithEdgeSSOT(request, env, ctx, verifiedApiUserId);
    }
    if (
      request.method === "POST" &&
      (url.pathname === "/v1/stt/transcribe" || url.pathname === "/v1/reader-audio/audio/transcribe")
    ) {
      return handleCachedSttTranscribe(request, env, ctx, (forwarded) =>
        fetchDjangoContainer(
          env,
          buildContainerForwardRequest(forwarded, {
            pathname: "/v1/reader-audio/audio/transcribe",
            verifiedApiUserId,
            workerSecret: getConfiguredWorkerSecret(env),
          })
        )
      );
    }
    // Route /v1/* and all backend paths to the Django Cloudflare Container
    return fetchDjangoContainer(
      env,
      buildContainerForwardRequest(request, {
        verifiedApiUserId,
        workerSecret: getConfiguredWorkerSecret(env),
      })
    );
  },

  async scheduled(
    controller: ScheduledController,
    env: Env,
    ctx: ExecutionContext
  ): Promise<void> {
    const scheduledDate = new Date(controller.scheduledTime || Date.now());
    const scheduledIso = scheduledDate.toISOString();
    const todayUtc = scheduledIso.slice(0, 10);
    const cronExpr = (controller.cron || "").trim();

    // 1. Daily 24-hour public Discover collection Cron (`0 5 * * *`, idempotent once per UTC day).
    //    ZERO background translation, summary, TTS, STT, embedding, or paid-search pre-warming!
    const isDailyDiscoverTick =
      cronExpr === "0 5 * * *" ||
      (!cronExpr && scheduledDate.getUTCHours() === 5 && scheduledDate.getUTCMinutes() === 0);
    if (isDailyDiscoverTick) {
      try {
        if (await isDailyDiscoverRunDue(env, todayUtc)) {
          await refreshDiscoverCatalog(env, ctx, undefined, { dailyRunDate: todayUtc });
        }
      } catch (error) {
        capturePostHogEvent(
          env,
          "discover_supply_failed",
          {
            distinct_id: "readerpod-discover-cron",
            daily_run_date: todayUtc,
            error: error instanceof Error ? error.message : String(error),
          },
          ctx
        );
        // Discover daily refresh failures must not break the shared RSS/canary schedules.
      }
      return;
    }

    // 2. User-subscribed Inbox RSS polling (`*/15 * * * *`) — preserves independent user feed contract
    const bucket = scheduledIso.slice(0, 16);
    await env.RSS_QUEUE.send({
      kind: "poll_due_feeds",
      triggeredAt: scheduledIso,
      idempotencyKey: `cron-rss-due-${bucket}`,
    });

    // 3. Reconcile the already-published Discover serving snapshot into PostgreSQL. This only
    //    republishes durable catalog metadata; it never crawls upstream sources or invokes Jev/AI.
    try {
      const reconcileStatus = await reconcileDiscoverCatalogPgSync(env);
      if (reconcileStatus === "queued" || reconcileStatus === "outbox_write_failed") {
        capturePostHogEvent(
          env,
          "discover_catalog_pg_sync_reconcile",
          {
            distinct_id: "readerpod-discover-catalog-sync",
            status: reconcileStatus,
          },
          ctx
        );
      }
    } catch (error) {
      capturePostHogEvent(
        env,
        "discover_catalog_pg_sync_reconcile_failed",
        {
          distinct_id: "readerpod-discover-catalog-sync",
          error: error instanceof Error ? error.message : String(error),
        },
        ctx
      );
    }

    // 4. L3 synthetic canary on :00 and :30 ticks (non-AI extraction health check)
    if (scheduledDate.getUTCMinutes() % 30 === 0) {
      try {
        await runScheduledSyntheticCanary(controller, env, ctx);
      } catch {
        // Canary failures are reported via PostHog; never fail RSS polling cron
      }
    }
  },

  async queue(
    batch: MessageBatch<
      | IngestionQueueMessage
      | DiscoverPrewarmQueueMessage
      | AuthorEnrichQueueMessage
      | PublisherBrandEnrichQueueMessage
      | DiscoverMetadataEnrichQueueMessage
      | DiscoverCatalogPgSyncQueueMessage
      | DiscoverUserSignalQueueMessage
    >,
    env: Env,
    ctx: ExecutionContext
  ): Promise<void> {
    const prewarmMessages: Message<DiscoverPrewarmQueueMessage>[] = [];
    const authorEnrichMessages: Message<AuthorEnrichQueueMessage>[] = [];
    const publisherBrandEnrichMessages: Message<PublisherBrandEnrichQueueMessage>[] = [];
    const discoverMetadataMessages: Message<DiscoverMetadataEnrichQueueMessage>[] = [];
    const discoverCatalogSyncMessages: Message<DiscoverCatalogPgSyncQueueMessage>[] = [];
    const discoverUserSignalMessages: Message<DiscoverUserSignalQueueMessage>[] = [];
    const ingestionMessages: Message<IngestionQueueMessage>[] = [];

    for (const message of batch.messages) {
      const body = message.body as { kind?: string } | null;
      if (body && body.kind === "discover_prewarm") {
        prewarmMessages.push(message as Message<DiscoverPrewarmQueueMessage>);
      } else if (body && body.kind === "author_enrich") {
        authorEnrichMessages.push(message as Message<AuthorEnrichQueueMessage>);
      } else if (body && body.kind === "publisher_brand_enrich") {
        publisherBrandEnrichMessages.push(message as Message<PublisherBrandEnrichQueueMessage>);
      } else if (body && body.kind === "discover_metadata_enrich") {
        discoverMetadataMessages.push(message as Message<DiscoverMetadataEnrichQueueMessage>);
      } else if (body && body.kind === "discover_catalog_pg_sync") {
        discoverCatalogSyncMessages.push(message as Message<DiscoverCatalogPgSyncQueueMessage>);
      } else if (body && body.kind === "discover_user_signal") {
        discoverUserSignalMessages.push(message as Message<DiscoverUserSignalQueueMessage>);
      } else {
        ingestionMessages.push(message as Message<IngestionQueueMessage>);
      }
    }

    // Safely drain legacy `discover_prewarm` messages without invoking any AI/TTS/translation/summary
    // providers and without deleting the shared `IMPORT_QUEUE` or affecting `import_job` messages.
    if (prewarmMessages.length > 0) {
      drainLegacyPrewarmMessages(prewarmMessages);
    }

    // Author Registry V2 async metadata/avatar/bibliography enrichment (`kind: "author_enrich"`).
    if (authorEnrichMessages.length > 0) {
      const useRssHubContainerBatch =
        Boolean(env.RSSHUB_CONTAINER) && !normalizeRssHubBaseUrl(env.RSSHUB_BASE_URL);
      const authorBatchEnv: Env = useRssHubContainerBatch
        ? { ...env, RSSHUB_KEEP_WARM: true }
        : env;
      try {
        await handleAuthorEnrichQueue(authorEnrichMessages, authorBatchEnv, ctx);
      } finally {
        if (useRssHubContainerBatch) {
          await stopRssHubContainer(env).catch(() => {});
        }
      }
    }

    // Publisher Brand Registry V2 async logo/SVG/brand-color enrichment (`kind: "publisher_brand_enrich"`).
    if (publisherBrandEnrichMessages.length > 0) {
      await handlePublisherBrandEnrichQueue(publisherBrandEnrichMessages, env, ctx);
    }

    // Discover V2 persistent origin metadata/cover completion (`kind: "discover_metadata_enrich"`).
    // Uses deterministic task keys, R2 conditional leases/CAS catalog patches, bounded per-domain
    // serial processing, exponential retry/backoff, and the existing queue DLQ.
    if (discoverMetadataMessages.length > 0) {
      await handleDiscoverMetadataEnrichQueue(discoverMetadataMessages, env, ctx);
    }

    // Replicate the public Edge catalog projection into PostgreSQL without coupling serving latency
    // to Django/container availability. Upserts are idempotent, so queue duplicates are safe.
    if (discoverUserSignalMessages.length > 0) {
      await handleDiscoverUserSignalQueue(discoverUserSignalMessages, env);
    }

    if (discoverCatalogSyncMessages.length > 0) {
      await handleDiscoverCatalogPgSyncQueue(discoverCatalogSyncMessages, env, CURATED_DISCOVER_SOURCES);
    }

    if (ingestionMessages.length > 0) {
      const filteredBatch: MessageBatch<IngestionQueueMessage> = {
        queue: batch.queue,
        messages: ingestionMessages,
        ackAll: () => ingestionMessages.forEach((m) => m.ack()),
        retryAll: (opts) => ingestionMessages.forEach((m) => m.retry(opts)),
      };
      await handleIngestionQueue(filteredBatch, env, ctx);
    }
  },

  async email(
    message: InboundEmailMessage,
    env: Env,
    ctx: ExecutionContext
  ): Promise<void> {
    await handleInboundForwardedEmail(message, env, ctx);
  },
};
