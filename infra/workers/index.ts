import { prepareCurrentDiscoverSave, signDiscoverImportWitness } from "./current-discover-save";
import { isCurrentSavedBodyPath, resolveCurrentSavedBody } from "./current-saved-body";
import { ingestPublisherCaptions, type PublisherCaptionMessage } from "./publisher-captions";
import { preferenceCommand, preferencePath, preferenceWitness } from "./discover-preferences";
import { erasureReceipt, isReaderPodWorkerService, privateReaderPodProductResponse, productSignInRequired, readerPodLocalProductNeedsActiveOwner, readerPodPersonalTokenAccess, requiresReaderPodProductUser } from "./product-access";
import { MANUAL_COLLECTION_QUEUE, ManualOwnerProofPending, manualOwnerProofRetryDelay, observeManualIntakeAdmission, resumeManualDiscoverCollection, runManualDiscoverCollection, type ManualCollectionConfig, type ManualDiscoverCollectionJob } from "./manual-discover-collection";
import {
  dailyReadingFailureCode, runDailyReading, scheduleDailyReading, type DailyReadingJob, type DailyReadingPhase,
} from "./daily-reading";
import { runReadingJob, type ReadingJob } from "./discover-reading";
import { runFirecrawlOperator, type FirecrawlOperatorJob } from "./firecrawl-recovery";
import { runEditorialBackfill, type EditorialBackfillMessage } from "./editorial-backfill";
import { replayDjangoAuthorSync, type AuthorSyncMessage } from "./author-registry";
import { runAuthorJev, type AuthorJevMessage } from "./author-jev";
import { runFreeRefresh, type FreeRefreshMessage, runJevRefresh, type JevRefreshMessage } from "./free-refresh";
import { Container, getContainer } from "@cloudflare/containers";
import { DISCOVER_EXPOSURE_PROOF, finalDiscoverExposurePort } from "./discover-exposure";
import {
  READING_VERIFY_TRACE, observeReadingVerify, observeReadingVerifyPortReady, readingVerifyTrace,
} from "./reading-verify-observation";
import { authorizedReleaseStage, matchesPairedDjango, privateReleaseProbe } from "./release-readiness";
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
import { handleAuthorColdStartQueue, handleAuthorColdStartRun, type AuthorColdStartQueueMessage } from "./author-cold-start";
import { normalizeRssHubBaseUrl } from "./author-rsshub";
import { RssHubContainer, stopRssHubContainer } from "./rsshub-container";
import {
  handlePublisherAssetServe,
  handlePublisherBrandEnrichPost,
  handlePublisherBrandEnrichQueue,
  handlePublisherBrandGet,
  type PublisherBrandEnrichQueueMessage,
} from "./publisher-brand";
import { handleWebExtract, isBlocklistedDomain, type WebExtractResponse, withheldReading } from "./extract";
import { canonicalizeUrl } from "./article-identity";
import { publicArticleUrl, readingDigest, readingKey } from "./public-reading";
import { handleFeedFetch, resolveSafeRequestId, withRequestIdHeader } from "./feed-fetch";
import {
  handleInboundForwardedEmail,
  handleIntegrationsRoute,
  retiredIntegration,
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
import {
  beginFeedObservation, type DiscoverResponseObservation, type FeedReviewSink,
} from "./discover-observability";
import { runApifyGoogleSearch, type SearchResultItem } from "./apify";
import { handleListDynamicVoices } from "./voices";
import {
  generateArticleSummary,
  handleAISummarySseStream,
  handleCachedAISummarySseReplay,
} from "./ai/summary";
import {
  folioChatModelId,
  generateFolioChatStructured,
  handleAIFolioChatLegacySseStream,
  handleAIFolioChatUIMessageStream,
} from "./ai/folio-chat";
import type { ModelMessage } from "ai";
import { generateBlockTranslationsStructured, streamBlockTranslationsStructured } from "./ai/translation";
import { normalizeAIGatewayModelId } from "./ai/provider";
import { edgeAIGatewayMetadata } from "./ai/gateway-metadata";
import { handleOpsCanary, runScheduledSyntheticCanary } from "./canary";
import { normalizeCacheText, scheduleR2Write, sha256Hex } from "./r2-cache";
import { readBoundedBytes } from "./bounded-body";
import {
  publishedReadingEventKey,
  handleDiscoverFeed,
  handleDiscoverRelated,
  handleDiscoverSignals,
  isDiscoverSignal,
  DISCOVER_POLICY,
  confirmsPersonalSelection,
  CURATED_DISCOVER_SOURCES,
  isDailyDiscoverRunDue,
  mergeDiscoverSourceDirectories,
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
  fetchDiscoverCatalogSourceDirectory,
  handleDiscoverCatalogPgSyncQueue,
  handleDiscoverUserSignalQueue,
  reconcileDiscoverCatalogPgSync,
  type DiscoverCatalogPgSyncQueueMessage,
  type DiscoverUserSignalQueueMessage,
} from "./discover-catalog-sync";
import type { AiBindingLike } from "./jev";
import {
  admitEdgeFishTtsCall,
  EdgeBudgetAdmissionError,
  type CostGuardEnv,
} from "./cost-budget-guard";
import {
  parseMarkdownToCanonicalDocument,
  verifyMarkdownMarkerIntegrity,
  type MarkdownSidecar,
} from "./markdown-content";
import {
  FOLIO_QA_AI_PROMPT_VERSION,
  FOLIO_SUMMARY_PROMPT_VERSION,
  NO_TRANSLATION_NEEDED_SENTINEL,
  TRANSLATION_PROMPT_VERSION,
  buildBlockTranslationSystemInstruction,
  buildBlockTranslationUserPrompt,
  buildFolioQaAISystemInstruction,
  buildStreamTranslationSystemInstruction,
  buildStreamTranslationUserPrompt,
  buildSummarySystemInstruction,
  type TranslationContentFormat,
} from "./prompts";

export interface Env
  extends Omit<IngestionEnv, "IMPORT_QUEUE">,
    Omit<IntegrationsEnv, "CONTENT_BUCKET">,
    CostGuardEnv, ManualCollectionConfig {
  IMPORT_QUEUE: Queue<
    | ImportJobQueueMessage
    | EditorialBackfillMessage
    | AuthorEnrichQueueMessage
    | PublisherBrandEnrichQueueMessage
    | DiscoverMetadataEnrichQueueMessage
    | DiscoverCatalogPgSyncQueueMessage
    | DiscoverUserSignalQueueMessage
    | ManualDiscoverCollectionJob
  >;
  DJANGO_BACKEND: DurableObjectNamespace<DjangoBackendContainer>;
  RELEASE_VERIFY_HOST?: string;
  RELEASE_VERIFY_SECRET?: string;
  RELEASE_VERIFY_PUBLIC_KEY?: string;
  RELEASE_VERIFY_EXPIRES_AT?: string;
  RELEASE_VERIFY_PHASE?: string;
  RELEASE_VERIFY_DJANGO_SOURCE?: string;
  RELEASE_VERIFY_STAGE?: string;
  RELEASE_VERSION?: { id: string };
  RELEASE_PAIR_MODE?: string;
  RELEASE_EXPECTED_DJANGO_ARTIFACT?: string;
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
  CLERK_AUDIENCE?: string;
  CLERK_AUTHORIZED_PARTIES?: string;
  READERPOD_CLERK_SOURCE_ISSUER?: string;
  READERPOD_DISCOVER_PREFERENCE_COMMANDS_ENABLED?: string;
  CLOUDFLARE_R2_BUCKET?: string;
  CLOUDFLARE_R2_ENDPOINT?: string;
  CLOUDFLARE_R2_ACCESS_KEY_ID?: string;
  CLOUDFLARE_R2_SECRET_ACCESS_KEY?: string;
  DJANGO_AUTO_MIGRATE?: string;
  DJANGO_DEBUG?: string;
  DJANGO_SECRET_KEY?: string;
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
  AUTHOR_QUEUE_FIRECRAWL_ENABLED?: string;
  PUBLISHER_BRAND_FIRECRAWL_ENABLED?: string;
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
  DISCOVER_PUBLIC_READING?: string;
  DISCOVER_AUTOMATIC_READING?: string;
  DISCOVER_DAILY_AUTHOR_RSS?: string;
  FIRECRAWL_DAILY_ENABLED?: string;
  FIRECRAWL_RECOVERY_ALIASES?: string;
  FIRECRAWL_RECOVERY_DAILY_CAP?: string;
  FIRECRAWL_RECOVERY_HISTORY_CAP?: string;
  FIRECRAWL_RECOVERY_30D_CAP?: string;
  TYPESAFE_API_KEY?: string;
  JEV_MODEL?: string;
  JEV_BASE_URL?: string;
  JEV_MONTHLY_BUDGET_USD?: string;
  DISCOVER_JEV_PERSONALIZED_RERANK?: string;
  EXTRACTION_DOMAIN_BLOCKLIST?: string;
  EXTRACTION_BLOCKLIST_EXTRA?: string;
  PAYWALL_ALLOWLIST_DOMAINS?: string;
  DISCOVER_VIEWPORT_OWNER_MODE?: string;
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


// There is no vetted production cohort source in this runtime. This fixture
// reader is callable only with the existing injected synthetic Django transport.
type DiscoverViewportFixtureMembership = (verifiedSubject: string) => Promise<boolean>;
let discoverViewportFixtureMembership: DiscoverViewportFixtureMembership | null = null;
let discoverViewportFixtureHistory: Parameters<typeof handleDiscoverFeed>[6];

export function setDiscoverViewportFixtureMembershipForTests(
  reader: DiscoverViewportFixtureMembership | null,
  history?: Parameters<typeof handleDiscoverFeed>[6],
): void {
  discoverViewportFixtureMembership = reader;
  discoverViewportFixtureHistory = reader ? history : undefined;
}

async function permitsDiscoverViewport(
  verifiedSubject: string | undefined,
  syntheticTransport: boolean,
  readMembership: DiscoverViewportFixtureMembership | null,
): Promise<boolean> {
  if (!verifiedSubject || !syntheticTransport || !readMembership) return false;
  try {
    return (await readMembership(verifiedSubject)) === true;
  } catch {
    return false;
  }
}

const VIEWPORT_OWNER_PROTOCOL = "discover-viewport-owner-v2";

// Activated only by the release-owned paired mode and a verified user.
// Does not reuse request headers for service authority or forward the ticket.
function discoverViewportHistoryPort(env: Env, effective: Request, actor: string): NonNullable<Parameters<typeof handleDiscoverFeed>[6]> {
  return {
    async acknowledgeAndIntersect(scope, acknowledged, candidates, mayInitialize) {
      const body = JSON.stringify({ protocol: VIEWPORT_OWNER_PROTOCOL, scope_digest: scope,
        acknowledged, candidates, may_initialize: mayInitialize, subject: actor });
      const url = new URL(effective.url);
      url.search = "";
      const request = new Request(url, {
        method: "POST", headers: { "Content-Type": "application/json", "Cache-Control": "no-store" }, body,
      });
      const reply = await fetchPairedDiscoverBackend(env, buildContainerForwardRequest(request, {
        pathname: "/v1/discover/catalog/viewport-history", attachWorkerSecret: true,
        workerSecret: getConfiguredWorkerSecret(env),
      }));
      if (!reply || reply.status !== 200 || !reply.headers.get("Cache-Control")?.includes("no-store")) {
        return { state: "unavailable" };
      }
      const result = await reply.json() as { protocol?: string; state?: string; seen?: string[] };
      return result.protocol === VIEWPORT_OWNER_PROTOCOL && result.state === "current" && Array.isArray(result.seen)
        ? { state: "current", seen: result.seen }
        : { state: "unavailable" };
    }
  };
}

function discoverExposurePort(env: Env, effective: Request, subject: string) {
  const secret = getConfiguredWorkerSecret(env);
  return finalDiscoverExposurePort(secret, subject, async (body, proof, signal) => {
    const url = new URL(effective.url);
    url.search = "";
    const forwarded = buildContainerForwardRequest(new Request(url,{method:"POST"}), {
      pathname:"/v1/discover/catalog/viewport-history", attachWorkerSecret:true, workerSecret:secret, bodyOverride:body,
    });
    const headers = new Headers(forwarded.headers);
    headers.set(DISCOVER_EXPOSURE_PROOF, proof);
    return fetchPairedDiscoverBackend(env,new Request(forwarded,{headers,signal}));
  });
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

async function fetchPairedDiscoverBackend(env: Env, request: Request): Promise<Response | null> {
  const h=new Headers(request.headers);
  h.delete("X-ReaderPod-Expected-Django-Artifact");
  if (env.RELEASE_PAIR_MODE || env.RELEASE_EXPECTED_DJANGO_ARTIFACT) {
    const expected=env.RELEASE_EXPECTED_DJANGO_ARTIFACT;
    if (!expected || !matchesPairedDjango(env, expected)) return null;
    h.set("X-ReaderPod-Expected-Django-Artifact",expected);
  }
  const response=await fetchDjangoContainer(env,new Request(request,{headers:h}));
  // A private ready probe can race a Container replacement. Check the
  // mounted artifact on every successful signed Discover backend response.
  return response.ok && !matchesPairedDjango(env,response.headers.get("X-ReaderPod-Django-Artifact")) ? null : response;
}

async function activeLinkedProductOwner(request:Request, env:Env, owner:string):Promise<"ready"|"denied"|"unavailable"> {
  const secret=getConfiguredWorkerSecret(env);
  const bearer=request.headers.get("Authorization");
  if (!bearer || !secret || env.RELEASE_PAIR_MODE!=="artifact-v1" || !env.RELEASE_EXPECTED_DJANGO_ARTIFACT ||
      (!env.DJANGO_BACKEND && !containerFetchOverride)) return "unavailable";
  const headers=new Headers({
    "Authorization":bearer,"Content-Type":"application/json","Content-Length":"2",
    "X-Worker-Secret":secret,"X-ReaderPod-Api-User-Id":owner,
  });
  const origin=request.headers.get("Origin");
  if(origin!==null)headers.set("Origin",origin);
  const forwarded=new Request(new URL("/v1/internal/users/session/initialize-v1",request.url),{
    method:"POST",headers,body:"{}",redirect:"manual",signal:AbortSignal.any([request.signal,AbortSignal.timeout(8000)]),
  });
  const receipt=await fetchPairedDiscoverBackend(env,forwarded).catch(()=>null);
  if(!receipt || receipt.status!==200)return receipt?.status===401?"denied":"unavailable";
  try {
    const raw=await readBoundedBytes(receipt,129,8000);
    if(raw.length>128)return "unavailable";
    const value=JSON.parse(new TextDecoder("utf-8",{fatal:true}).decode(raw));
    if (!value || value.policy!=="readerpod-account-v1" || value.ready!==true ||
        Object.keys(value).length!==2 ||
        !receipt.headers.get("Cache-Control")?.split(",").some(v=>v.trim().toLowerCase()==="no-store")) return "unavailable";
    return "ready";
  } catch { return "unavailable"; }
}

function hasValidWorkerSecret(request: Request, env: Env): boolean {
  return hasValidInternalWorkerSecret(request, env);
}

const EXPORT_DIRECTORY = "/v1/extended/exports/integrations";
const RETIRED_EXPORT = /^\/v1\/extended\/exports\/integrations\/(?:notion|kindle)(?:\/trigger)?$/;

// The gateway must not advertise old configured connectors, even while a
// prior Django image can still list them. Never reuse its ETag or a 304.
async function activeExportDirectory(request: Request, env: Env, verifiedApiUserId?: string): Promise<Response> {
  const headers = { "Cache-Control": "private, no-store", Vary: "Authorization" };
  const unavailable = () => Response.json({error_code: "export_directory_unavailable"}, {status:503, headers});
  if (request.method !== "GET") {
    return Response.json({error_code: "method_not_allowed"}, {status:405, headers:{...headers, Allow:"GET"}});
  }
  const forwarded = buildContainerForwardRequest(request, {
    pathname: EXPORT_DIRECTORY, verifiedApiUserId, workerSecret: getConfiguredWorkerSecret(env),
  });
  forwarded.headers.delete("If-None-Match");
  forwarded.headers.delete("If-Modified-Since");
  try {
    const result = await fetchDjangoContainer(env, forwarded);
    if (result.status !== 200) {
      result.body?.cancel().catch(() => {});
      if (result.status === 401 || result.status === 403) {
        return Response.json({error_code:"unauthorized"}, {status:result.status, headers:{
          ...headers, ...(result.status === 401 ? {"WWW-Authenticate":"Bearer"} : {}),
        }});
      }
      return unavailable();
    }
    const max = 1024 * 1024;
    const bytes = await readBoundedBytes(result, max + 1, 5000);
    if (bytes.length > max) return unavailable();
    const data: unknown = JSON.parse(new TextDecoder("utf-8", {fatal:true}).decode(bytes));
    if (!data || typeof data !== "object" || !("integrations" in data) || !Array.isArray(data.integrations)) {
      return unavailable();
    }
    const integrations: unknown[] = [];
    for (const entry of data.integrations) {
      if (!entry || typeof entry !== "object" || Array.isArray(entry) || typeof entry.provider !== "string") {
        return unavailable();
      }
      if (entry.provider === "readwise" || entry.provider === "obsidian") integrations.push(entry);
      else if (entry.provider !== "notion" && entry.provider !== "kindle") return unavailable();
    }
    return Response.json({integrations}, {headers});
  } catch {
    return unavailable();
  }
}

export async function verifyOptionalEdgeAuth(
  request: Request,
  env: Env,
  preverifiedApiUserId?: string,
  requireProductUser = false,
): Promise<
  | {
      ok: true;
      trustedWorker: boolean;
      userId?: string;
      personalTokenScopes?: string[];
      authType?: "worker_secret" | "personal_api_token" | "bearer" | "anonymous";
    }
  | { ok: false; response: Response }
> {
  if (!requireProductUser && hasValidWorkerSecret(request, env)) {
    return { ok: true, trustedWorker: true, authType: "worker_secret" };
  }

  const requireStrictAuth = requireProductUser || (env.EDGE_REQUIRE_AUTH || "").trim().toLowerCase() === "true";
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
        personalTokenScopes: verified.scopes,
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
        { code: "UNAUTHORIZED", message: requireProductUser ? "Verified account bearer token is required" : "Bearer token or X-Worker-Secret is required" },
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
    discoverProjection?: "personalized" | "completed" | "owner-window";
    discoverWindow?: string;
    bodyOverride?: string;
  } = {}
): Request {
  const targetUrl = new URL(request.url);
  if (options.pathname) {
    targetUrl.pathname = options.pathname;
  }
  const headers = new Headers(request.headers);
  for (const key of [...headers.keys()]) {
    const normalized = key.replaceAll("_", "-");
    if (normalized === "x-worker-secret" || normalized === "x-readerpod-api-user-id" ||
        normalized === "x-readerpod-expected-django-artifact" || normalized === "x-readerpod-saved-body" ||
        normalized === READING_VERIFY_TRACE || normalized === DISCOVER_EXPOSURE_PROOF.toLowerCase() ||
        normalized === preferenceWitness.toLowerCase() ||
        normalized === "x-readerpod-import-witness" || normalized === "x-readerpod-import-origin" ||
        normalized === "x-readerpod-erasure-receipt") headers.delete(key);
  }
  headers.delete("X-ReaderPod-Api-User-Id");
  headers.delete("X-Worker-Secret");
  headers.delete("X-ReaderPod-Discover-Projection");
  headers.delete("X-ReaderPod-Discover-Window");
  headers.delete("X-ReaderPod-Discover-Completed");
  headers.delete("X-ReaderPod-Discover-Completed-V3");
  headers.delete("X-ReaderPod-Discover-Excluded");
  headers.delete("X-ReaderPod-Discover-Owner-Window");
  headers.delete("X-ReaderPod-Discover-Read-History-Policy");
  headers.delete("X-ReaderPod-Discover-Read-History-V1");
  headers.delete("X-ReaderPod-Discover-Projection-Version");
  headers.delete("X-ReaderPod-Discover-Scan");
  // Ephemeral viewport receipts belong to this Edge consumer, not Django, an analytics service, or another route.
  headers.delete("X-ReaderPod-Discover-Viewport");
  headers.delete("X-ReaderPod-Discover-Viewport-Accepts");
  headers.delete(DISCOVER_POLICY);
  if (options.discoverProjection) {
    // A completion-only lookup needs neither the caller's URL query nor reader ID.
    if (options.discoverProjection !== "personalized") targetUrl.search = "";
    headers.set("X-ReaderPod-Discover-Projection", options.discoverProjection);
    headers.set("X-ReaderPod-Discover-Projection-Version", "3");
    if (options.discoverWindow) headers.set("X-ReaderPod-Discover-Window", options.discoverWindow);
  }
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


async function handleReadingEvent(request: Request, env: Env, verifiedReaderId?: string): Promise<Response> {
  const headers = { "Cache-Control": "private, no-store", Vary: "Authorization" };
  const reject = (status: number) => Response.json({ code: "reading_event_not_confirmed" }, { status, headers });
  const actor = verifiedReaderId;
  if (!actor) return reject(401);
  const secret = getConfiguredWorkerSecret(env);
  if (!secret || !(env.DJANGO_BACKEND || containerFetchOverride)) return reject(503);

  let body: Record<string, unknown>;
  try {
    const bytes = await readBoundedBytes(new Response(request.body), 4097, 5000);
    if (bytes.length > 4096) return reject(422);
    const parsed: unknown = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed) || ![3, 5, 6].includes(Object.keys(parsed).length)) {
      return reject(422);
    }
    body = parsed as Record<string, unknown>;
  } catch {
    return reject(422);
  }
  const { item_url, event_type, dwell_seconds, session_id, occurred_at, publication_version } = body;
  const withHistory = Object.keys(body).length >= 5;
  const pinned = Object.keys(body).length === 6;
  if (pinned && (typeof publication_version !== "string" || !/^[0-9a-f]{64}$/.test(publication_version))) return reject(422);
  if (withHistory && (typeof session_id !== "string" || typeof occurred_at !== "string" ||
      !/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(session_id) ||
      !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?Z$/.test(occurred_at) ||
      !Number.isFinite(Date.parse(occurred_at)))) return reject(422);
  if (typeof item_url !== "string" || (event_type !== "valid_read" && event_type !== "completion") ||
      typeof dwell_seconds !== "number" || !Number.isInteger(dwell_seconds) || dwell_seconds < 15 || dwell_seconds > 86400) {
    return reject(422);
  }
  try {
    const path = "/v1/discover/reading-receipts-v1";
    const canonical = publicArticleUrl(item_url) && canonicalizeUrl(item_url);
    if (!canonical) return reject(409);
    const key = readingDigest(canonical);
    const pin = pinned ? publication_version as string : undefined;
    const fields = { event_type, ...(withHistory ? {session_id} : {}), ...(pin ? { publication_version: pin } : {}) };
    const accepted = () => Response.json({ accepted: true, ...fields }, { status: 202, headers });
    const send = (pathname: string) => fetchPairedDiscoverBackend(env, buildContainerForwardRequest(request, {
      pathname, verifiedApiUserId: actor, workerSecret: secret,
      discoverProjection: "completed", discoverWindow: key,
      bodyOverride: JSON.stringify({ ...fields, dwell_seconds, ...(withHistory ? {occurred_at} : {}) }),
    }));
    // An exact committed receipt is a fact, not permission to read a body.
    // Never send to the mutating endpoint until current authorization succeeds.
    if (pin) {
      const lookup = await send(path + "/lookup");
      if (lookup?.status === 401 || lookup?.status === 403) return reject(lookup.status);
      if (lookup?.status !== 200 || !confirmsPersonalSelection(lookup)) return reject(503);
      const record = await lookup.json() as Record<string, unknown>;
      if (record.session_id !== session_id || record.publication_version !== pin) return reject(503);
      if (record.status === "matched") return accepted();
      if (record.status === "conflict") return reject(409);
      if (record.status !== "missing") return reject(503);
    }
    const digest = await publishedReadingEventKey(env, item_url, pin, pin ? occurred_at as string : undefined, actor);
    if (digest !== key) return reject(409);
    const upstream = await send(path);
    if (!upstream) return reject(503);
    if (upstream.status === 401 || upstream.status === 403 || upstream.status === 409) return reject(upstream.status);
    if (upstream.status !== 202 || !confirmsPersonalSelection(upstream)) return reject(503);
    const result = await upstream.json() as Record<string, unknown>;
    if (result.content_source !== "published_public_prose_v1") return reject(503);
    if (result.event_type !== event_type || typeof result.accepted !== "boolean") return reject(503);
    if (!result.accepted) return reject(409);
    if (withHistory && result.session_id !== session_id) return reject(503);
    if (pin && result.publication_version !== pin) return reject(503);
    return accepted();
  } catch {
    return reject(503);
  }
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
  verifiedApiUserId?: string,
  verifiedOwner?: string,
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
  // Discover saves never enter ordinary origin scraping/capture. Only an
  // independently authenticated interactive actor can use this path.
  const prepared = await prepareCurrentDiscoverSave(
    request, env, callerIsTrustedWorker || verifiedApiUserId ? undefined : verifiedOwner,
    parsedBody, workerSecret,
  );
  if (prepared instanceof Response) return prepared;
  if (prepared.kind !== "ordinary") {
    const unavailable = () => Response.json({code:"discover_sync_pending"}, {
      status:503, headers:{"Cache-Control":"private, no-store",Vary:"Authorization"},
    });
    if (env.RELEASE_PAIR_MODE !== "artifact-v1" || !env.RELEASE_EXPECTED_DJANGO_ARTIFACT) return unavailable();
    const bytes = prepared.kind === "verified-save" ? prepared.body : rawBody;
    const signature = prepared.kind === "verified-save" ? prepared.signature :
      await signDiscoverImportWitness(request,bytes,workerSecret,"edge-discover-v1").catch(() => null);
    if (!signature) return unavailable();
    const forwarded = buildContainerForwardRequest(request, {
      workerSecret, attachWorkerSecret:true, bodyOverride:bytes,
    });
    forwarded.headers.set("X-ReaderPod-Import-Origin", signature);
    const result = await fetchPairedDiscoverBackend(env, forwarded).catch(() => null);
    if (!result || !matchesPairedDjango(env,result.headers.get("X-ReaderPod-Django-Artifact"))) return unavailable();
    return result;
  }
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

      if (!extractResp && env.DISCOVER_PUBLIC_READING === "true" &&
          env.DISCOVER_AUTOMATIC_READING === "true" && env.CONTENT_BUCKET) {
        // An unfinished cache check must not be mistaken for an ordinary
        // cache miss. Only an actual miss may use the old import fallback.
        try {
          if (await env.CONTENT_BUCKET.head(readingKey(rawUrl))) return withheldReading(null);
        } catch {
          return withheldReading(null);
        }
      }
      if (extractResp?.headers.get("X-Discover-Reading") === "withheld") {
        // Do not transform a denial into either trusted preextracted text
        // or a second unverified server-side extraction.
        return extractResp;
      }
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

const VERTEX_MODEL = "gemini-3.8-flash";

function translationModelId(env: Pick<Env, "AI_GATEWAY_MODEL">): string {
  return normalizeAIGatewayModelId(env.AI_GATEWAY_MODEL);
}

function canUseLegacyTranslationV1Cache(env: Pick<Env, "AI_GATEWAY_MODEL">): boolean {
  return translationModelId(env) === normalizeAIGatewayModelId();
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
  stableLeaf?: { revision: string; locatorId: string; verifiedOwner: string };
}): Promise<{ v2Key: string; v1Key: string; contextDigest: string; leafDigest?: string }> {
  const contentFormat: TranslationContentFormat =
    params.contentFormat === "markdown_v1" ? "markdown_v1" : "plain";
  const promptVersion = params.promptVersion || TRANSLATION_PROMPT_VERSION;
  const model = params.model || normalizeAIGatewayModelId();
  const normalizedText = normalizeCacheText(params.text);
  const titleNorm = normalizeCacheText(params.articleTitle || "");
  const contextNorm = normalizeCacheText((params.articleContext || "").slice(0, 2000));
  const contextDigest =
    titleNorm || contextNorm
      ? (await sha256Hex(`${titleNorm}\n${contextNorm}`)).slice(0, 16)
      : "none";

  if (params.stableLeaf) {
    const { verifiedOwner, revision, locatorId } = params.stableLeaf;
    const leafDigest = await sha256Hex(JSON.stringify([
      verifiedOwner, revision, locatorId, contentFormat, promptVersion, model, params.targetLang,
      params.articleTitle || "", (params.articleContext || "").slice(0, 2000), params.text,
    ]));
    return {
      v2Key: `cache/translations/stable-leaf-v1/${leafDigest}.json`,
      v1Key: "",
      contextDigest,
      leafDigest,
    };
  }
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
  allowV1Fallback: boolean;
  leafDigest?: string;
}): Promise<string | null> {
  const { bucket, ctx, block, targetLang, contentFormat, v2Key, v1Key, allowV1Fallback, leafDigest } = params;

  // 1. Primary v2 key lookup
  try {
    const cachedV2 = await bucket.get(v2Key);
    if (cachedV2) {
      const parsed = (await cachedV2.json()) as { translated_text?: string; leaf_digest?: string };
      if (leafDigest && parsed.leaf_digest !== leafDigest) return null;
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

  // 2. Read-only v1 fallback (only for the legacy Gemini model that historically wrote those entries)
  if (!allowV1Fallback) return null;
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
  contentFormat: TranslationContentFormat = "plain",
  requireCompleteBatch = false
): Promise<Map<string, string>> {
  const systemInstruction = buildBlockTranslationSystemInstruction({
    targetLang,
    articleTitle,
    articleContext,
    contentFormat,
    strictSingleRetry,
  });
  const userPrompt = buildBlockTranslationUserPrompt(blocks);
  const translations = await generateBlockTranslationsStructured({
    env,
    instructions: systemInstruction,
    userPrompt,
    blockCount: blocks.length,
    singleStaticAttempt: requireCompleteBatch,
  });

  const result = new Map<string, string>();
  const validIds = new Set(blocks.map((b) => b.locator_id));
  const seenIds = new Set<string>();
  for (const item of translations) {
    const locatorId = item.locator_id.trim();
    const translatedText = item.translated_text.trim();
    if (!validIds.has(locatorId) || seenIds.has(locatorId) || !translatedText) {
      if (requireCompleteBatch) return new Map();
      continue;
    }
    seenIds.add(locatorId);
    result.set(locatorId, translatedText);
  }
  return requireCompleteBatch && result.size !== validIds.size ? new Map() : result;
}


type TranslationLocatorMode = "legacy" | "stable" | "negotiated";

const STABLE_TRANSLATION_LOCATOR = /^[A-Za-z0-9._:-]{1,160}$/;

function translationLocatorContract(body: {
  locator_contract?: unknown;
  locator_revision?: unknown;
  blocks?: unknown;
} | null, mode: TranslationLocatorMode): { revision: string | null; error?: Response } {
  const invalid = (message: string) => ({
    revision: null,
    error: Response.json({ code: "BAD_REQUEST", message }, {
      status: 400, headers: { "Cache-Control": "no-store" },
    }),
  });
  if (!body || typeof body !== "object" || Array.isArray(body)) return invalid("Invalid translation body");
  if (mode === "legacy") return { revision: null };
  if (body.locator_contract === undefined && body.locator_revision === undefined) {
    return mode === "stable" ? invalid("Stable leaf translation contract required") : { revision: null };
  }
  if (body.locator_contract !== "stable_leaf_v1" ||
      typeof body.locator_revision !== "string" || !STABLE_TRANSLATION_LOCATOR.test(body.locator_revision)) {
    return invalid("Invalid translation locator contract or revision");
  }
  if (!Array.isArray(body.blocks) || body.blocks.length < 1 || body.blocks.length > 12) {
    return invalid("Stable leaf translation requires 1 to 12 blocks");
  }
  const ids = new Set<string>();
  for (const block of body.blocks) {
    if (!block || typeof block !== "object" || typeof block.locator_id !== "string" ||
        !STABLE_TRANSLATION_LOCATOR.test(block.locator_id) || ids.has(block.locator_id) ||
        typeof block.text !== "string" || !block.text.trim()) {
      return invalid("Stable leaf translation requires unique locator IDs and non-empty text");
    }
    ids.add(block.locator_id);
  }
  return { revision: body.locator_revision };
}

export async function handleLiveBlockTranslationStream(
  request: Request,
  env: Env,
  ctx?: Pick<ExecutionContext, "waitUntil">,
  verifiedCacheOwner?: string,
  locatorMode: TranslationLocatorMode = "negotiated"
): Promise<Response> {
  let body: {
    target_lang?: string;
    article_title?: string;
    article_context?: string;
    content_format?: TranslationContentFormat;
    locator_contract?: unknown;
    locator_revision?: unknown;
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

  const { revision, error } = translationLocatorContract(body, locatorMode);
  if (error) return error;
  const locatorReceipt = revision === null ? {} : { locator_revision: revision };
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

        const bucket = revision === null || verifiedCacheOwner ? env.CONTENT_BUCKET : undefined;
        const leafDigests = new Map<string, string>();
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
                model: translationModelId(env),
                stableLeaf: revision !== null && verifiedCacheOwner
                  ? { revision, locatorId: block.locator_id, verifiedOwner: verifiedCacheOwner }
                  : undefined,
              });
              blockWriteKeys.set(block.locator_id, keys.v2Key);
              if (keys.leafDigest) leafDigests.set(block.locator_id, keys.leafDigest);
              const cachedText = await lookupTranslationCacheWithFallback({
                bucket,
                ctx,
                block,
                targetLang,
                contentFormat,
                v2Key: keys.v2Key,
                v1Key: keys.v1Key,
                leafDigest: keys.leafDigest,
                allowV1Fallback: revision === null && canUseLegacyTranslationV1Cache(env),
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
                  ...locatorReceipt,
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

        if (missBlocks.length > 0 && !closed) {
          const systemInstruction = buildStreamTranslationSystemInstruction({
            targetLang,
            articleTitle,
            articleContext,
            contentFormat,
          });
          const userPrompt = buildStreamTranslationUserPrompt(missBlocks);
          const missBlockById = new Map(missBlocks.map((block) => [block.locator_id, block]));
          const seenStreamIds = new Set<string>();
          const pendingStable = new Map<string, string>();
          let malformedStableBatch = false;

          const publishTranslatedItem = (locatorId: string, text: string) => {
            verified.set(locatorId, text);
            newlyVerified.push({ locator_id: locatorId, translated_text: text });
            safeEnqueue(
              sseLine({
                type: "block",
                ...locatorReceipt,
                locator_id: locatorId,
                translated_text: text,
                cached: false,
              })
            );
          };

          const receiveTranslatedItem = (locatorId: string, rawTranslatedText: string) => {
            const block = missBlockById.get(locatorId);
            if (!block || seenStreamIds.has(locatorId) || verified.has(locatorId)) {
              malformedStableBatch = revision !== null;
              return;
            }
            seenStreamIds.add(locatorId);
            const validated = resolveValidatedTranslation(block.text, rawTranslatedText.trim(), targetLang, contentFormat);
            if (!validated.ok) {
              malformedStableBatch = revision !== null;
              return;
            }
            if (revision === null) publishTranslatedItem(locatorId, validated.text);
            else pendingStable.set(locatorId, validated.text);
          };

          try {
            const result = streamBlockTranslationsStructured({
              env,
              instructions: systemInstruction,
              userPrompt,
              blockCount: missBlocks.length,
              abortSignal: upstreamAbort.signal,
              singleStaticAttempt: revision !== null,
            });
            for await (const item of result.elementStream) {
              if (closed) break;
              receiveTranslatedItem(item.locator_id.trim(), item.translated_text);
            }

            if (!closed) {
              const finishReason = await result.finishReason;
              if (finishReason !== "stop") {
                throw new Error(`AI SDK structured translation finished with provider reason ${finishReason || "unknown"}`);
              }
              // Stable results are final only after a clean stop and a whole exact batch.
              if (!closed && revision !== null && !malformedStableBatch && pendingStable.size === missBlocks.length) {
                for (const [locatorId, text] of pendingStable) publishTranslatedItem(locatorId, text);
              }
            }
          } catch (err) {
            if (err instanceof EdgeBudgetAdmissionError) throw err;
          }

          // Keep the legacy fallback only. For stable, an unverified send can already have incurred cost.
          const failedBlocks = missBlocks.filter((b) => !verified.has(b.locator_id));
          if (revision === null && !closed && failedBlocks.length > 0) {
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
                        ...locatorReceipt,
                        locator_id: block.locator_id,
                        translated_text: validated.text,
                        cached: false,
                      })
                    );
                  }
                } catch (err) {
                  if (err instanceof EdgeBudgetAdmissionError) throw err;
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
                  provider_model: translationModelId(env),
                  cached_at: cachedAt,
                  ...(revision === null ? {} : { leaf_digest: leafDigests.get(item.locator_id) }),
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
            ...locatorReceipt,
            ...(revision === null ? {} : { unresolved_locator_ids: blocks.filter((b) => !verified.has(b.locator_id)).map((b) => b.locator_id) }),
            cache_hits: cacheHits,
            cache_misses: cacheMisses,
          })
        );
        safeClose();
      } catch (err) {
        safeEnqueue(
          sseLine({
            type: "error",
            ...locatorReceipt,
            message: revision !== null ? "Translation could not finish" : err instanceof Error ? err.message : String(err),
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
      "Cache-Control": revision === null ? "no-cache, no-transform" : "private, no-store, no-transform",
      "X-Accel-Buffering": "no",
    },
  });
}

export async function handleLiveBlockTranslation(
  request: Request,
  env: Env,
  ctx?: Pick<ExecutionContext, "waitUntil">,
  verifiedCacheOwner?: string,
  locatorMode: TranslationLocatorMode = "negotiated"
): Promise<Response> {
  try {
    const body = (await request.json()) as {
      target_lang?: string;
      article_title?: string;
      article_context?: string;
      content_format?: TranslationContentFormat;
      locator_contract?: unknown;
      locator_revision?: unknown;
      blocks?: Array<{ locator_id: string; text: string }>;
    };
    const { revision, error } = translationLocatorContract(body, locatorMode);
    if (error) return error;
    const locatorReceipt = revision === null ? {} : { locator_revision: revision };
    const targetLang = body.target_lang || "zh-Hans";
    const articleTitle = (body.article_title || "").trim();
    const articleContext = (body.article_context || "").trim().slice(0, 2000);
    const contentFormat: TranslationContentFormat =
      body.content_format === "markdown_v1" ? "markdown_v1" : "plain";
    const blocks = (body.blocks || []).slice(0, 12).filter((b) => b.locator_id && b.text?.trim());
    if (blocks.length === 0) {
      return Response.json({
        target_lang: targetLang,
        provider_model: translationModelId(env),
        validated_count: 0,
        retried_count: 0,
        cache_hits: 0,
        cache_misses: 0,
        blocks: [],
      });
    }

    const bucket = revision === null || verifiedCacheOwner ? env.CONTENT_BUCKET : undefined;
    const leafDigests = new Map<string, string>();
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
            model: translationModelId(env),
            stableLeaf: revision !== null && verifiedCacheOwner
              ? { revision, locatorId: block.locator_id, verifiedOwner: verifiedCacheOwner }
              : undefined,
          });
          blockWriteKeys.set(block.locator_id, keys.v2Key);
          if (keys.leafDigest) leafDigests.set(block.locator_id, keys.leafDigest);
          const cachedText = await lookupTranslationCacheWithFallback({
            bucket,
            ctx,
            block,
            targetLang,
            contentFormat,
            v2Key: keys.v2Key,
            v1Key: keys.v1Key,
            leafDigest: keys.leafDigest,
            allowV1Fallback: revision === null && canUseLegacyTranslationV1Cache(env),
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
      let batchMap = new Map<string, string>();
      try {
        batchMap = await translateBlocksOnce(
          env,
          targetLang,
          missBlocks,
          articleTitle,
          articleContext,
          false,
          contentFormat,
          revision !== null
        );
      } catch (err) {
        if (err instanceof EdgeBudgetAdmissionError) throw err;
      }
      const newlyVerified: Array<{ locator_id: string; translated_text: string }> = [];
      const failedBlocks: Array<{ locator_id: string; text: string }> = [];

      for (const b of missBlocks) {
        const rawCandidate = batchMap.get(b.locator_id) || "";
        const validated = resolveValidatedTranslation(b.text, rawCandidate, targetLang, contentFormat);
        if (validated.ok) {
          newlyVerified.push({ locator_id: b.locator_id, translated_text: validated.text });
        } else {
          failedBlocks.push(b);
        }
      }
      if (revision !== null && failedBlocks.length > 0) newlyVerified.length = 0;
      for (const { locator_id, translated_text } of newlyVerified) verified.set(locator_id, translated_text);

      // Keep the legacy fallback only; a stable ambiguous provider request is terminal.
      if (revision === null && failedBlocks.length > 0) {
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
            } catch (err) {
              if (err instanceof EdgeBudgetAdmissionError) throw err;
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
              provider_model: translationModelId(env),
              cached_at: cachedAt,
              ...(revision === null ? {} : { leaf_digest: leafDigests.get(item.locator_id) }),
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

    if (orderedOutput.length === 0 && cacheMisses > 0) {
      if (revision !== null) return Response.json({
        code: "TRANSLATION_UPSTREAM_ERROR",
        message: "Translation could not finish",
        ...locatorReceipt,
        validated_count: 0,
        retried_count: 0,
        unresolved_locator_ids: blocks.map((b) => b.locator_id),
      }, { status: 502, headers: { "Cache-Control": "no-store" } });
      throw new Error("Translation upstream failed for every requested block");
    }

    return Response.json(
      {
        target_lang: targetLang,
        provider_model: translationModelId(env),
        validated_count: orderedOutput.length,
        ...locatorReceipt,
        ...(revision === null ? {} : { unresolved_locator_ids: blocks.filter((b) => !verified.has(b.locator_id)).map((b) => b.locator_id) }),
        retried_count: retriedCount,
        cache_hits: cacheHits,
        cache_misses: cacheMisses,
        blocks: orderedOutput,
      },
      {
        headers: {
          ...(revision === null ? {} : { "Cache-Control": "private, no-store" }),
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
    const compactArticleBlocks = buildFolioMarkdownContext(resolvedBlocks);
    const userPrompt =
      `Article Title: ${body.article_title || "(Untitled)"}\n` +
      `<article_blocks>\n${compactArticleBlocks}\n</article_blocks>\n` +
      "Task: Produce the structured article brief requested by the system instructions.";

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
                  return handleCachedAISummarySseReplay({
                    providerModel: cached.provider_model || `google-vertex-ai/google/${VERTEX_MODEL}`,
                    answerMarkdown: cached.answer_markdown,
                    citations: cached.citations,
                    validIds,
                    resolveBlockId: resolveCanonicalCitation,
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

    // Folio Q&A mode: native multi-turn messages + schema-validated structured output.
    // The legacy outbound SSE adapter below is only an iOS compatibility bridge; upstream
    // Vertex/OpenAI-compatible SSE parsing and marker extraction are no longer used here.
    const allowExternalContext = body.allow_external_context !== false;
    const qaInstructions = buildFolioQaAISystemInstruction(languageDirective, allowExternalContext);
    const qaMessages: ModelMessage[] = [];
    for (const turn of history) {
      qaMessages.push({
        role: turn.role === "assistant" ? "assistant" : "user",
        content: turn.content,
      });
    }
    qaMessages.push({
      role: "user",
      content:
        `Article Title: ${body.article_title || "(Untitled)"}\n` +
        `<article_blocks>\n${compactArticleBlocks}\n</article_blocks>\n\n` +
        `Reader Question: ${question}`,
    });

    const generationParams = {
      env,
      instructions: qaInstructions,
      messages: qaMessages,
      blockTextById,
      resolveBlockId: resolveCanonicalCitation,
    };

    if (wantsSseStream) {
      const requestedProtocol = (request.headers.get("X-ReaderPod-AI-Protocol") || "").trim().toLowerCase();
      if (requestedProtocol === "vercel-ui-v1") {
        return handleAIFolioChatUIMessageStream(generationParams);
      }
      return handleAIFolioChatLegacySseStream(generationParams);
    }

    const output = await generateFolioChatStructured(generationParams);
    return Response.json({
      provider_model: folioChatModelId(env),
      mode: "qa",
      answer_markdown: output.answerMarkdown,
      citations: output.citations,
      grounding_used: false,
      grounding_queries: [],
      grounding_sources: [],
      suggested_follow_ups: output.suggestedFollowUps,
      ai_sdk_structured: true,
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
  try {
    const body = (await request.json()) as {
      to?: string;
      template?: EmailTemplateName;
      data?: Record<string, unknown>;
      from_address?: string;
      from_name?: string;
      reply_to?: string;
    };
    const template = body?.template;
    if (template === "kindle_setup") return retiredIntegration();
    if (!env.EMAIL) {
      return Response.json({ code: "EMAIL_BINDING_MISSING", message: "Cloudflare EMAIL binding is not configured" }, { status: 503 });
    }
    const to = typeof body?.to === "string" ? body.to.trim() : "";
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

  override fetch(request: Request) {
    const trace = readingVerifyTrace(request);
    return trace
      ? observeReadingVerify(trace, "container", request, () => super.fetch(request))
      : super.fetch(request);
  }

  override onStart() {
    observeReadingVerifyPortReady();
    return super.onStart();
  }

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    const workerSharedSecret = getConfiguredWorkerSecret(env);
    if (env.RELEASE_VERIFY_STAGE === "true") this.sleepAfter = "1m";
    const r2Endpoint =
      (env.CLOUDFLARE_R2_ENDPOINT || "").trim() ||
      ((env.CF_ACCOUNT_ID || "").trim()
        ? `https://${(env.CF_ACCOUNT_ID || "").trim()}.r2.cloudflarestorage.com`
        : "");
    this.envVars = {
      CLERK_ISSUER: env.CLERK_ISSUER ?? "",
      CLERK_JWKS_URL: env.CLERK_JWKS_URL ?? "",
      ...(env.CLERK_AUDIENCE ? { CLERK_AUDIENCE: env.CLERK_AUDIENCE } : {}),
      ...(env.CLERK_AUTHORIZED_PARTIES ? { CLERK_AUTHORIZED_PARTIES: env.CLERK_AUTHORIZED_PARTIES } : {}),
      ...(env.READERPOD_CLERK_SOURCE_ISSUER
        ? { READERPOD_CLERK_SOURCE_ISSUER: env.READERPOD_CLERK_SOURCE_ISSUER }
        : {}),
      ...(env.READERPOD_DISCOVER_PREFERENCE_COMMANDS_ENABLED === "true"
        ? { READERPOD_DISCOVER_PREFERENCE_COMMANDS_ENABLED: "true" }
        : {}),
      CLOUDFLARE_R2_BUCKET: env.CLOUDFLARE_R2_BUCKET ?? "readerpod-content",
      ...(r2Endpoint ? { CLOUDFLARE_R2_ENDPOINT: r2Endpoint } : {}),
      ...(env.CLOUDFLARE_R2_ACCESS_KEY_ID
        ? { CLOUDFLARE_R2_ACCESS_KEY_ID: env.CLOUDFLARE_R2_ACCESS_KEY_ID }
        : {}),
      ...(env.CLOUDFLARE_R2_SECRET_ACCESS_KEY
        ? { CLOUDFLARE_R2_SECRET_ACCESS_KEY: env.CLOUDFLARE_R2_SECRET_ACCESS_KEY }
        : {}),
      ...(env.DJANGO_AUTO_MIGRATE ? { DJANGO_AUTO_MIGRATE: env.DJANGO_AUTO_MIGRATE } : {}),
      // Production containers must fail closed: Django debug pages expose URLconf,
      // settings and request internals. Local/dev debug remains opt-in through env.
      DJANGO_DEBUG: env.DJANGO_DEBUG ?? "false",
      ...(env.DJANGO_SECRET_KEY ? { DJANGO_SECRET_KEY: env.DJANGO_SECRET_KEY } : {}),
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

// A review worker must be explicitly composed with an isolated sink. The
// ordinary export at the end passes none and sends no new analytics.
export const createReaderPodWorker = (review?: FeedReviewSink) => ({
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    const observation = beginFeedObservation(request, review);
    try {
      const requestId = resolveSafeRequestId(request);
      const response = await this.handleFetch(request, env, ctx, observation);
      const result = withRequestIdHeader(privateReaderPodProductResponse(request,response), requestId);
      observation?.finish(ctx, result.status);
      return result;
    } catch (error) {
      observation?.finish(ctx, undefined, error);
      throw error;
    }
  },

  async handleFetch(
    request: Request, env: Env, ctx: ExecutionContext, observation?: DiscoverResponseObservation,
  ): Promise<Response> {
    const url = new URL(request.url);
    if (env.RELEASE_VERIFY_STAGE === "true" && url.pathname !== "/v1/ops/release-ready") {
      if (!await authorizedReleaseStage(request, env)) {
        return Response.json({ code: "not_found" }, { status: 404, headers: { "Cache-Control": "private, no-store" } });
      }
      const sanitized = new Headers(request.headers);
      sanitized.delete("X-ReaderPod-Release-Verify");
      request = new Request(request, { headers: sanitized });
    }
    // This Django service route is reached through the internal adapter only.
    let endpointPath: string;
    try { endpointPath = decodeURIComponent(url.pathname).replace(/\/+$/, ""); }
    catch { return Response.json({code: "invalid_path"}, {status: 400}); }
    if (endpointPath === "/v1/discover/reading-receipts-v1" ||
        endpointPath === "/v1/discover/reading-receipts-v1/lookup") {
      return Response.json({code:"not_found"},{status:404,headers:{"Cache-Control":"private, no-store"}});
    }
    if (endpointPath === "/v1/sync/internal/push-v1" || endpointPath === "/v1/sync/internal/snapshot-v1" ||
        endpointPath === "/v1/sync/sync/push" || endpointPath === "/v1/sync/sync/snapshot") {
      return Response.json({code:"not_found"},{status:404,headers:{"Cache-Control":"private, no-store"}});
    }
    if (endpointPath === "/v1/extended/internal/extensions/imports-v1") {
      return Response.json({code:"not_found"},{status:404,headers:{"Cache-Control":"private, no-store"}});
    }
    if (endpointPath.startsWith("/v1/internal/publisher-captions/")) {
      return Response.json({code:"not_found"},{status:404,headers:{"Cache-Control":"private, no-store"}});
    }
    if (endpointPath === "/v1/internal/users/session/initialize-v1") {
      return Response.json({code:"not_found"},{status:404,headers:{"Cache-Control":"private, no-store"}});
    }
    if (endpointPath === "/v1/internal/release-ready") {
      return Response.json({ code: "not_found" }, { status: 404, headers: { "Cache-Control": "private, no-store" } });
    }
    if (endpointPath === "/v1/ops/release-ready") {
      return privateReleaseProbe(request, env, getConfiguredWorkerSecret(env),
        (internal) => fetchDjangoContainer(env, internal));
    }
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
          folio_qa: FOLIO_QA_AI_PROMPT_VERSION,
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
    if (!isBackendReservedPath(endpointPath)) {
      return handlePloySiteProxy(request, env.PLOY_SITE_ORIGIN);
    }

    if (endpointPath === "/v1/extended/extensions/imports") {
      // Single existing public browser-extension operation. Token syntax only
      // chooses the private authenticator; the exact paired backend owns the
      // hashed, active import:write credential, and old Django has no target.
      if (request.method !== "POST") return productSignInRequired();
      const raw = /^Bearer\s+(\S+)$/i.exec(request.headers.get("Authorization")?.trim() ?? "")?.[1];
      if (!raw || !/^rp_ext_[A-Za-z0-9_-]{43}$/.test(raw)) return productSignInRequired();
      const unavailable = () => Response.json({code:"extension_import_unavailable"},{
        status:503,headers:{"Cache-Control":"private, no-store",Vary:"Authorization"},
      });
      const secret=getConfiguredWorkerSecret(env);
      if (!secret || (!env.DJANGO_BACKEND && !containerFetchOverride))return unavailable();
      const forward=buildContainerForwardRequest(request,{pathname:"/v1/extended/internal/extensions/imports-v1",
        attachWorkerSecret:true,workerSecret:secret});
      const target=new URL(forward.url);
      target.search="";
      const headers=new Headers({"Authorization": "Bearer "+raw,"X-Worker-Secret": secret,
        "X-Request-Id":resolveSafeRequestId(request)});
      for(const name of ["Content-Type","Idempotency-Key"]){
        const value=forward.headers.get(name);
        if(value!==null)headers.set(name,value);
      }
      const paired=new Request(new Request(target,forward),{headers});
      const reply = await fetchPairedDiscoverBackend(env,paired).catch(()=>null);
      if (reply?.status===401)return productSignInRequired();
      if (reply?.status===404 || !reply)return unavailable();
      const replyHeaders=new Headers(reply.headers);
      replyHeaders.delete("X-ReaderPod-Django-Artifact");
      replyHeaders.set("Cache-Control","private, no-store");
      replyHeaders.append("Vary","Authorization");
      return new Response(reply.body,{status:reply.status,headers:replyHeaders});
    }

    const workerService = isReaderPodWorkerService(request.method, endpointPath) &&
      hasValidWorkerSecret(request, env);
    let productSession: Extract<Awaited<ReturnType<typeof verifyOptionalEdgeAuth>>, {ok:true}> | undefined;
    if (requiresReaderPodProductUser(request.method, endpointPath) && !workerService) {
      const checked = await verifyOptionalEdgeAuth(request, env, undefined, true);
      if (!checked.ok || !checked.userId) return productSignInRequired();
      if (checked.authType === "personal_api_token" &&
          !readerPodPersonalTokenAccess(request.method, endpointPath, checked.personalTokenScopes)) {
        return Response.json({code:"insufficient_scope"}, {status:403, headers:{
          "WWW-Authenticate":'Bearer error="insufficient_scope"', "Cache-Control":"private, no-store", Vary:"Authorization",
        }});
      }
      productSession = checked;
    }
    // A client Home refresh never starts catalog acquisition.
    if (request.method === "GET" && endpointPath === "/v1/discover/feed" &&
        (url.searchParams.get("refresh")?.trim().toLowerCase() === "catalog" ||
         ["1", "true"].includes(url.searchParams.get("force_sync") ?? ""))) {
      return Response.json({code:"discover_force_sync_retired"}, {
        status:410, headers:{"Cache-Control":"private, no-store",Vary:"Authorization"},
      });
    }
    if (request.method === "GET" && erasureReceipt.test(endpointPath)) {
      const receipt = request.headers.get("X-ReaderPod-Erasure-Receipt");
      const privateHeaders = {"Cache-Control":"private, no-store","Vary":"X-ReaderPod-Erasure-Receipt, Authorization"};
      if (url.pathname !== endpointPath || endpointPath !== endpointPath.toLowerCase() || url.search !== "" ||
          [...request.headers.keys()].some(key => key !== "x-readerpod-erasure-receipt" &&
            key.replaceAll("_","-") === "x-readerpod-erasure-receipt") ||
          !receipt || !/^[A-Za-z0-9_-]{43}$/.test(receipt)) {
        return Response.json({error_code:"not_found",message:"Erasure request not found or invalid receipt token."},
          {status:404,headers:privateHeaders});
      }
      const missing = () => Response.json({error_code:"not_found",message:"Erasure request not found or invalid receipt token."},
        {status:404,headers:privateHeaders});
      const unavailable = () => Response.json({
        error_code:"account_erasure_unavailable",message:"Account deletion status is currently unavailable.",
      },{status:503,headers:privateHeaders});
      // Send only the exact existing recovery credential. Never use a URL
      // token, fall back to the generic container, or echo credentials.
      const secret = getConfiguredWorkerSecret(env);
      const artifact = env.RELEASE_EXPECTED_DJANGO_ARTIFACT;
      if (!secret || env.RELEASE_PAIR_MODE !== "artifact-v1" || !artifact || !matchesPairedDjango(env, artifact)) return unavailable();
      const bare = new Request(new URL(endpointPath, url), {method:"GET",signal:request.signal});
      const headers = new Headers(buildContainerForwardRequest(bare,{workerSecret:secret,attachWorkerSecret:true}).headers);
      headers.set("Accept","application/json");
      headers.set("X-ReaderPod-Erasure-Receipt",receipt);
      const forward = new Request(bare,{headers,redirect:"manual"});
      const reply = await fetchPairedDiscoverBackend(env, forward).catch(() => null);
      if (!reply || !matchesPairedDjango(env, reply.headers.get("X-ReaderPod-Django-Artifact")) ||
          ![200,404,503].includes(reply.status)) return unavailable();
      if (reply.status === 404) return missing();
      if (reply.status !== 200) return unavailable();
      try {
        if (!reply.headers.get("Cache-Control")?.split(",").some(value => value.trim().toLowerCase() === "no-store")) return unavailable();
        const bytes = await readBoundedBytes(reply,513,5000);
        if (bytes.length > 512) return unavailable();
        const body = JSON.parse(new TextDecoder("utf-8",{fatal:true}).decode(bytes));
        const job = endpointPath.slice(endpointPath.lastIndexOf("/") + 1).toLowerCase();
        if (!body || Object.keys(body).length !== 4 || body.policy !== "readerpod-erasure-v1" ||
            body.job_id !== job || body.status !== "pending" || body.apple_revocation !== "pending") return unavailable();
        return Response.json({policy:"readerpod-erasure-v1",job_id:job,status:"pending",apple_revocation:"pending"},
          {status:200,headers:privateHeaders});
      } catch { return unavailable(); }
    }
    // The mounted predecessor formerly claimed provider deletion without proof.
    // Until real issuer-backed erasure is commissioned, don't give it a POST
    // during any Worker/Django mismatch. Token-bound historical GET is separate.
    if (request.method==="POST" && endpointPath==="/v1/sync/account/erasure-requests") {
      if (productSession?.authType!=="bearer" || !productSession.userId) return productSignInRequired();
      return Response.json({
        error_code:"account_erasure_unavailable",
        message:"Account deletion is currently unavailable. Your request did not start.",
      },{status:503,headers:{"Cache-Control":"private, no-store",Vary:"Authorization"}});
    }
    const verifiedApiUserId = productSession?.authType === "personal_api_token" ? productSession.userId : undefined;
    // The verified request-local product identity is reused; OPTIONAL auth is
    // retained only by existing service paths with their own authority.
    const routeAuth = () => productSession ?? verifyOptionalEdgeAuth(request, env, verifiedApiUserId);
    const discoverActor = () => productSession?.userId ?? resolveDiscoverSignalUserId(request, env, verifiedApiUserId);

    if (RETIRED_EXPORT.test(endpointPath) ||
        endpointPath === "/v1/integrations/kindle/send" ||
        endpointPath === "/v1/integrations/sync/notion" ||
        endpointPath === "/v1/integrations/sync/notion/import") return retiredIntegration();
    if (productSession?.authType==="bearer" && productSession.userId &&
        readerPodLocalProductNeedsActiveOwner(request.method,endpointPath)) {
      const linked=await activeLinkedProductOwner(request,env,productSession.userId);
      if(linked!=="ready")return linked==="denied"?productSignInRequired():
        Response.json({code:"account_initialization_unavailable"},{status:503,headers:{
          "Cache-Control":"private, no-store",Vary:"Authorization",
        }});
    }
    if(endpointPath===EXPORT_DIRECTORY)return activeExportDirectory(request, env, verifiedApiUserId);

    if (request.method === "GET" && url.pathname === "/v1/email/preview") {
      const tpl = (url.searchParams.get("template") || "welcome") as EmailTemplateName;
      if (tpl === "kindle_setup") return retiredIntegration();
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
      const auth = await routeAuth();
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
    if (request.method === "GET" && url.pathname === "/v1/translations/blocks/capabilities") {
      // Signed protocol metadata only; does not confer entitlement or call a provider.
      return Response.json({
        locator_contract: "stable_leaf_v1", revision_echo: true, max_blocks: 12, transport: ["json", "sse"],
      }, { headers: { "Cache-Control": "private, no-store", Vary: "Authorization" } });
    }
    const legacyTranslation = "/v1/translations/blocks";
    const stableTranslation = "/v1/translations/blocks/stable";
    const stableStream = url.pathname === `${stableTranslation}/stream`;
    const stableJson = url.pathname === stableTranslation;
    if (request.method === "POST" &&
        (url.pathname === `${legacyTranslation}/stream` || url.pathname === legacyTranslation ||
         stableStream || stableJson)) {
      const auth = await routeAuth();
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "translation");
      if (limited) return limited;
      if (stableStream || url.pathname === `${legacyTranslation}/stream`) {
        return handleLiveBlockTranslationStream(request, env, ctx, auth.userId, stableStream ? "stable" : "legacy");
      }
      return handleLiveBlockTranslation(request, env, ctx, auth.userId, stableJson ? "stable" : "legacy");
    }
    if (
      request.method === "POST" &&
      (url.pathname === "/v1/co-reader/co-reader/ask" || url.pathname === "/v1/ai/coreader/ask")
    ) {
      const auth = await routeAuth();
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "coreader");
      if (limited) return limited;
      return handleLiveCoReaderAsk(request, env, false, ctx);
    }
    if (
      request.method === "POST" &&
      (url.pathname === "/v1/co-reader/co-reader/summary" || url.pathname === "/v1/ai/coreader/summary")
    ) {
      const auth = await routeAuth();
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
    if ((request.method === "POST" || request.method === "GET") && url.pathname === "/v1/authors/cold-start/run") {
      if (!hasValidWorkerSecret(request, env)) {
        return Response.json(
          { code: "UNAUTHORIZED", message: "Valid worker secret required" },
          { status: 401, headers: { "Cache-Control": "no-store" } }
        );
      }
      return handleAuthorColdStartRun(request, ctx, env);
    }
    if (request.method === "POST" && url.pathname === "/v1/authors/enrich") {
      const auth = await routeAuth();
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
      const auth = await routeAuth();
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "publishers");
      if (limited) return limited;
      return handlePublisherBrandEnrichPost(request, env, ctx);
    }
    if (request.method === "POST" && url.pathname === "/v1/entities/resolve") {
      const auth = await routeAuth();
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "entities");
      if (limited) return limited;
      return handleEntityResolve(request, env);
    }
    if (request.method === "POST" && url.pathname === "/v1/extract") {
      const auth = await routeAuth();
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "extract");
      if (limited) return limited;
      return handleWebExtract(request, env, ctx, productSession?.userId);
    }
    if (request.method === "POST" && url.pathname === "/v1/feeds/fetch") {
      const auth = await routeAuth();
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "feeds");
      if (limited) return limited;
      return handleFeedFetch(request, env, ctx);
    }
    if (request.method === "POST" && url.pathname === "/v1/articles/classify") {
      const auth = await routeAuth();
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "classify");
      if (limited) return limited;
      // A legacy request supplies untrusted Library text and no verifiable
      // publication origin or opt-in. Do not read or replay it, even on cache hits.
      return Response.json({ code: "RAW_CLASSIFICATION_RETIRED" }, {
        status: 410, headers: { "Cache-Control": "private, no-store" },
      });
    }
    if (endpointPath === "/v1/integrations/gmail" || endpointPath.startsWith("/v1/integrations/gmail/")) {
      // Do not start, exchange or reuse a Gmail credential without an
      // owner-bound continuation and owner-scoped native credential custody.
      return Response.json({code:"gmail_connection_unavailable"}, {
        status:503, headers:{"Cache-Control":"private, no-store", Vary:"Authorization"},
      });
    }
    if (url.pathname.startsWith("/v1/integrations/")) {
      const auth = await routeAuth();
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "integrations");
      if (limited) return limited;
      const integrationResp = await handleIntegrationsRoute(request, env);
      if (integrationResp) return integrationResp;
    }
    if (request.method === "POST" && url.pathname === "/v1/discovery/search") {
      return handleDiscoverySearch(request, env);
    }
    if (request.method === "GET" && endpointPath.startsWith("/v1/discover/sections/")) {
      return Response.json({ code:"discover_section_retired", replacement:"/v1/discover/feed" }, {
        status:410, headers:{"Cache-Control":"private, no-store",Vary:"Authorization"},
      });
    }
    if (request.method === "GET" && endpointPath === "/v1/discover/feed") {
      const verifiedDiscoverUserId = await discoverActor();
      if (!verifiedDiscoverUserId || productSession?.authType !== "bearer") return productSignInRequired();
      const effectiveRequest = await discoverRequestWithVerifiedUser(request, verifiedDiscoverUserId);
      const canUseBackend = Boolean(env.DJANGO_BACKEND || containerFetchOverride);
      const loadProjection = (discoverWindow?: string, _ownerWindow?:boolean, signal?:AbortSignal) =>
        fetchPairedDiscoverBackend(
          env,
          new Request(buildContainerForwardRequest(effectiveRequest,{
            verifiedApiUserId:verifiedDiscoverUserId,
            workerSecret:getConfiguredWorkerSecret(env),
            pathname:"/v1/discover/feed",
            discoverProjection:"owner-window",
            discoverWindow,
          }),{signal}),
        ).catch(error => {
          observation?.projectionException(error);
          return null;
        });
      const hasViewportAck = request.headers.has("X-ReaderPod-Discover-Viewport");
      // Advertised decoding support is not authority or membership.
      const viewportOffered = request.headers.get("X-ReaderPod-Discover-Viewport-Accepts") === "imp5";
      const wantsViewport = hasViewportAck || viewportOffered;
      const pairedViewport = wantsViewport && canUseBackend && !!verifiedDiscoverUserId &&
        !verifiedApiUserId && env.DISCOVER_VIEWPORT_OWNER_MODE === VIEWPORT_OWNER_PROTOCOL &&
        !!getConfiguredWorkerSecret(env);
      const fixtureViewport = !pairedViewport && hasViewportAck && canUseBackend &&
        !!discoverViewportFixtureHistory && await permitsDiscoverViewport(
          verifiedDiscoverUserId, !!containerFetchOverride, discoverViewportFixtureMembership,
        );
      const viewportReady = pairedViewport || fixtureViewport;
      const viewportHistory = pairedViewport && verifiedDiscoverUserId
        ? discoverViewportHistoryPort(env, effectiveRequest, verifiedDiscoverUserId)
        : fixtureViewport ? discoverViewportFixtureHistory : undefined;
      if (hasViewportAck && !viewportReady) {
        return Response.json({ code: "discover_viewport_unavailable" }, {
          status: verifiedDiscoverUserId ? 503 : 401,
          headers: { "Cache-Control": "private, no-store", Vary: "Authorization" },
        });
      }
      let selectedRequest = effectiveRequest;
      if (pairedViewport && viewportOffered && !hasViewportAck) {
        const first = new URL(effectiveRequest.url);
        // Start from a positively checked cohort, not a caller-provided offset.
        first.searchParams.delete("top_reserve");
        if (first.searchParams.get("refresh") === "true" || first.searchParams.get("refresh") === "1") {
          first.searchParams.delete("refresh");
        }
        const headers = new Headers(effectiveRequest.headers);
        headers.set("X-ReaderPod-Discover-Viewport", "start");
        selectedRequest = new Request(first, { method: "GET", headers });
      }
      return handleDiscoverFeed(
        selectedRequest, env, ctx, canUseBackend ? loadProjection : undefined, observation, viewportReady,
        viewportHistory, discoverExposurePort(env,effectiveRequest,verifiedDiscoverUserId),
      );
    }
    if (endpointPath === "/v1/users/session/initialize") {
      if (productSession?.authType !== "bearer" || !productSession.userId) return productSignInRequired();
      const headers={"Cache-Control":"private, no-store",Vary:"Authorization","Referrer-Policy":"no-referrer"};
      if (request.method!=="POST") return Response.json({code:"method_not_allowed"},{
        status:405,headers:{...headers,Allow:"POST"},
      });
      const invalid=()=>Response.json({code:"invalid_account_initialization"},{status:400,headers});
      if (url.search || request.headers.get("Content-Type")?.split(";")[0]?.trim().toLowerCase()!=="application/json")
        return invalid();
      try {
        const raw=await readBoundedBytes(new Response(request.body),65,8000);
        if (!raw.length || raw.length>64 ||
            !/^\s*\{\s*\}\s*$/.test(new TextDecoder("utf-8",{fatal:true}).decode(raw))) return invalid();
      } catch { return invalid(); }
      const unavailable=()=>Response.json({code:"account_initialization_unavailable"},{status:503,headers});
      const status=await activeLinkedProductOwner(request,env,productSession.userId);
      if(status!=="ready")return status==="denied"?productSignInRequired():unavailable();
      return Response.json({policy:"readerpod-account-v1",ready:true},{headers});
    }
    if (endpointPath === "/v1/users/session/owner") {
      if (!productSession?.userId || request.method !== "GET" || url.search) return productSignInRequired();
      const headers={"Cache-Control":"private, no-store",Vary:"Authorization","Referrer-Policy":"no-referrer"};
      const unavailable=()=>Response.json({code:"clerk_owner_unavailable"},{status:503,headers});
      if (env.RELEASE_PAIR_MODE!=="artifact-v1" || !env.RELEASE_EXPECTED_DJANGO_ARTIFACT ||
          (!env.DJANGO_BACKEND && !containerFetchOverride)) return unavailable();
      const credential=request.headers.get("Authorization");
      if (!credential) return productSignInRequired();
      const target=new URL("/v1/users/session/owner",url);
      const privateHeaders=new Headers({Authorization:credential});
      const origin=request.headers.get("Origin");
      if (origin!==null) privateHeaders.set("Origin",origin);
      const reply=await fetchPairedDiscoverBackend(env,new Request(target,{
        method:"GET",headers:privateHeaders,redirect:"manual",
      })).catch(()=>null);
      if (!reply || reply.status!==200) return reply?.status===401 ? productSignInRequired() : unavailable();
      try {
        const bytes=await readBoundedBytes(reply,1025,8000);
        if (bytes.length>1024) return unavailable();
        const owner=JSON.parse(new TextDecoder("utf-8",{fatal:true}).decode(bytes)) as Record<string,unknown>;
        if (owner.policy!=="readerpod-identity-v1" || typeof owner.owner_handle!=="string" ||
            !/^rp_owner_[0-9a-f]{64}$/.test(owner.owner_handle) ||
            typeof owner.billing_identity!=="string" ||
            (owner.billing_identity!==owner.owner_handle && owner.billing_identity!==productSession.userId) ||
            !reply.headers.get("Cache-Control")?.split(",").some(v=>v.trim().toLowerCase()==="no-store")) return unavailable();
        return Response.json({policy:owner.policy,owner_handle:owner.owner_handle,billing_identity:owner.billing_identity},{headers});
      } catch { return unavailable(); }
    }
    if (endpointPath === "/v1/sync/push" || endpointPath === "/v1/sync/snapshot") {
      const signed = productSession?.userId;
      const command = endpointPath === "/v1/sync/push";
      if (!signed) return productSignInRequired();
      const method=command?"POST":"GET";
      if (request.method!==method) return Response.json({code:"method_not_allowed"},{
        status:405,headers:{"Cache-Control":"private, no-store",Vary:"Authorization",Allow:method},
      });
      const unavailable = () => Response.json({code:"sync_pair_unavailable"},{
        status:503,headers:{"Cache-Control":"private, no-store",Vary:"Authorization"},
      });
      const secret=getConfiguredWorkerSecret(env);
      if (env.RELEASE_PAIR_MODE!=="artifact-v1" || !env.RELEASE_EXPECTED_DJANGO_ARTIFACT ||
          !secret || (!env.DJANGO_BACKEND && !containerFetchOverride)) return unavailable();
      const forwarded=buildContainerForwardRequest(request,{
        pathname:command?"/v1/sync/internal/push-v1":"/v1/sync/internal/snapshot-v1",
        verifiedApiUserId:signed,workerSecret:secret,
      });
      const receipt=await fetchPairedDiscoverBackend(env,forwarded).catch(()=>null);
      if (!receipt || receipt.status===404) return unavailable();
      if (receipt.status===401) return productSignInRequired();
      const headers=new Headers(receipt.headers);
      headers.delete("X-ReaderPod-Django-Artifact");
      return new Response(receipt.body,{status:receipt.status,headers});
    }
    if (endpointPath === preferencePath) {
      return preferenceCommand(request, productSession?.userId, getConfiguredWorkerSecret(env),
        internal => fetchPairedDiscoverBackend(env, internal));
    }
    if (request.method === "POST" && url.pathname === "/v1/discover/reading-events") {
      return handleReadingEvent(request, env, productSession?.userId);
    }
    if (request.method === "POST" && url.pathname === "/v1/discover/signals") {
      const signalUserId = await discoverActor();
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
        const signal = typeof replicationPayload?.signal === "string" ? replicationPayload.signal.trim().toLowerCase() : "";
        const queued =
          signalUserId && itemUrl && isDiscoverSignal(signal)
            ? await enqueueDiscoverUserSignal(env, {
                api_user_id: signalUserId,
                item_url: itemUrl,
                signal,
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
          ? fetchPairedDiscoverBackend(
              env,
              buildContainerForwardRequest(request, {
                verifiedApiUserId,
                workerSecret: getConfiguredWorkerSecret(env),
              })
            ).catch(() => null)
          : null;
      const verifiedId = await discoverActor();
      return handleDiscoverRelated(request, env, ctx, {
        verifiedId, backend: backendPromise ?? undefined,
      });
    }
    if (isCurrentSavedBodyPath(request)) {
      if (!productSession?.userId || verifiedApiUserId) return productSignInRequired();
      const unavailable = () => Response.json({code:"content_verification_pending"},{status:503,headers:{
        "Cache-Control":"private, no-store",Vary:"Authorization",
      }});
      if (env.RELEASE_PAIR_MODE !== "artifact-v1" || !env.RELEASE_EXPECTED_DJANGO_ARTIFACT) return unavailable();
      const workerSecret = getConfiguredWorkerSecret(env);
      const witness = await signDiscoverImportWitness(request,"",workerSecret,"edge-discover-read-v1").catch(() => null);
      if (!witness) return unavailable();
      const forwarded = buildContainerForwardRequest(request,{workerSecret,attachWorkerSecret:true});
      forwarded.headers.set("X-ReaderPod-Import-Origin",witness);
      const upstream = await fetchPairedDiscoverBackend(env,forwarded).catch(() => null);
      if (!upstream || !matchesPairedDjango(env,upstream.headers.get("X-ReaderPod-Django-Artifact"))) return unavailable();
      return resolveCurrentSavedBody(env,request,upstream,productSession.userId);
    }
    if (
      request.method === "POST" &&
      (url.pathname === "/v1/library/imports" || url.pathname === "/v1/library/imports/")
    ) {
      return handleLibraryImportWithEdgeSSOT(request, env, ctx, verifiedApiUserId, productSession?.userId);
    }
    if (endpointPath === "/v1/stt/transcribe") {
      return Response.json({code:"not_found"},{status:404,headers:{"Cache-Control":"private, no-store",Vary:"Authorization"}});
    }
    if (endpointPath === "/v1/reader-audio/audio/transcribe") {
      const session = productSession?.authType === "bearer" ? productSession : undefined;
      if (!session?.userId) return productSignInRequired();
      const headers={"Cache-Control":"private, no-store",Vary:"Authorization"};
      const unavailable = () => Response.json({
        code:"transcript_unavailable",message:"Transcription is unavailable.",
      },{status:503,headers});
      const invalid = () => Response.json({code:"transcript_changed",message:"Refresh this episode."},{status:409,headers});
      if (request.method !== "POST" || url.search || !request.body ||
          request.headers.get("Content-Type")?.split(";",1)[0].trim().toLowerCase() !== "application/json") return invalid();
      const secret=getConfiguredWorkerSecret(env);
      if (env.RELEASE_PAIR_MODE!=="artifact-v1" || !env.RELEASE_EXPECTED_DJANGO_ARTIFACT ||
          !secret || (!env.DJANGO_BACKEND && !containerFetchOverride)) return unavailable();
      let command: { library_item_id:string; article_id:string; content_version:number };
      try {
        const bytes = await readBoundedBytes(new Response(request.body),8193,5000);
        if (bytes.length>8192) return invalid();
        const value=JSON.parse(new TextDecoder("utf-8",{fatal:true}).decode(bytes)) as Record<string,unknown>;
        const uuid=/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
        if (!value || Array.isArray(value) || typeof value.library_item_id!=="string" || !uuid.test(value.library_item_id) ||
            typeof value.article_id!=="string" || !uuid.test(value.article_id) ||
            typeof value.content_version!=="number" || !Number.isSafeInteger(value.content_version) || value.content_version<=0) return invalid();
        command={library_item_id:value.library_item_id,article_id:value.article_id,content_version:value.content_version};
      } catch { return invalid(); }
      // Never forward an audio URL, model choice or unauthenticated consent.
      // The prior raw backend requires audio_url, so a mixed install cannot dispatch.
      const forwarded=buildContainerForwardRequest(request,{
        pathname:"/v1/reader-audio/audio/transcribe",
        verifiedApiUserId:session.userId,workerSecret:secret,bodyOverride:JSON.stringify(command),
      });
      const reply=await fetchPairedDiscoverBackend(env,forwarded).catch(()=>null);
      if (!reply || !matchesPairedDjango(env,reply.headers.get("X-ReaderPod-Django-Artifact"))) return unavailable();
      const resultHeaders=new Headers(reply.headers);
      resultHeaders.delete("X-ReaderPod-Django-Artifact");
      return new Response(reply.body,{status:reply.status,headers:resultHeaders});
    }
    // Route /v1/* and all backend paths to the Django Cloudflare Container
    return fetchDjangoContainer(
      env,
      buildContainerForwardRequest(request, {
        verifiedApiUserId,
        workerSecret: getConfiguredWorkerSecret(env),
        attachWorkerSecret: workerService,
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

    // One UTC schedule owns Inbox, daily collection and repair. Ignore stale
    // Cloudflare invocations of the old dedicated 05:00 trigger while its
    // removal propagates. An omitted expression is accepted for local tests.
    if (cronExpr && cronExpr !== "*/15 * * * *") return;
    const isDailyDiscoverTick = scheduledDate.getUTCHours() === 5 && scheduledDate.getUTCMinutes() === 0;
    // Retiring a separate Cron must not put Inbox behind publisher I/O.
    const bucket = scheduledIso.slice(0, 16);
    const pollInbox = Promise.resolve().then(() => env.RSS_QUEUE.send({
      kind: "poll_due_feeds",
      triggeredAt: scheduledIso,
      idempotencyKey: `cron-rss-due-${bucket}`,
    })).then(() => ({ ok: true } as const), (error: unknown) => ({ ok: false, error } as const));
    // ZERO background translation, summary, TTS, STT, embedding, or paid-search pre-warming!
    if (env.DISCOVER_MANUAL_COLLECTION_ENABLED === "true") {
      await resumeManualDiscoverCollection(env).catch(() => console.warn("manual_discover_resume_unavailable"));
    }
    if (env.DISCOVER_AUTOMATIC_READING === "true") {
      // The quarter-hour poll also repairs missed and partially completed days.
      // Keep inbox polling independent from acquisition failures.
      let phase: DailyReadingPhase = "start";
      try {
        await scheduleDailyReading(env, scheduledDate, ctx, next => { phase = next; });
      } catch (error) {
        console.error("discover_cycle_failed", phase, dailyReadingFailureCode(error));
      }
    } else if (isDailyDiscoverTick) {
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
    }

    const inbox = await pollInbox;
    if (!inbox.ok) throw inbox.error;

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
      | JevRefreshMessage
      | ReadingJob
      | DailyReadingJob
      | ManualDiscoverCollectionJob
      | FirecrawlOperatorJob
      | EditorialBackfillMessage
      | AuthorSyncMessage
      | AuthorJevMessage
      | FreeRefreshMessage
      | DiscoverPrewarmQueueMessage
      | AuthorEnrichQueueMessage
      | AuthorColdStartQueueMessage
      | PublisherBrandEnrichQueueMessage
      | DiscoverMetadataEnrichQueueMessage
      | DiscoverCatalogPgSyncQueueMessage
      | DiscoverUserSignalQueueMessage
      | PublisherCaptionMessage
    >,
    env: Env,
    ctx: ExecutionContext
  ): Promise<void> {
    const authorDeadline = Date.now() + 900_000;
    const prewarmMessages: Message<DiscoverPrewarmQueueMessage>[] = [];
    const authorEnrichMessages: Message<AuthorEnrichQueueMessage>[] = [];
    const authorColdStartMessages: Message<AuthorColdStartQueueMessage>[] = [];
    const publisherBrandEnrichMessages: Message<PublisherBrandEnrichQueueMessage>[] = [];
    const discoverMetadataMessages: Message<DiscoverMetadataEnrichQueueMessage>[] = [];
    const discoverCatalogSyncMessages: Message<DiscoverCatalogPgSyncQueueMessage>[] = [];
    const discoverUserSignalMessages: Message<DiscoverUserSignalQueueMessage>[] = [];
    const ingestionMessages: Message<IngestionQueueMessage>[] = [];

    for (const message of batch.messages) {
      const body = message.body as { kind?: string } | null;
      if (body?.kind === "publisher_captions") {
        const outcome = await ingestPublisherCaptions(
          (message.body as PublisherCaptionMessage).articleId,
          async (path, fields, signal) => {
            const secret = getConfiguredWorkerSecret(env);
            if (!secret || env.RELEASE_PAIR_MODE !== "artifact-v1" || !env.RELEASE_EXPECTED_DJANGO_ARTIFACT) {
              throw new Error("caption_pair_unavailable");
            }
            const internal = new Request("https://internal.readerpod.local" + path, {
              method: "POST", body: JSON.stringify(fields), signal,
              headers: { "Content-Type": "application/json", "X-Worker-Secret": secret },
            });
            const response = await fetchPairedDiscoverBackend(env, internal);
            if (!response) throw new Error("caption_pair_unavailable");
            return response;
          });
        if (outcome.status === "unavailable") message.retry({ delaySeconds: Math.min(900, 60 * message.attempts) });
        else message.ack();
      } else if (body?.kind === "author_registry_sync") {
        try {
          await replayDjangoAuthorSync(env, (message.body as AuthorSyncMessage).authorId);
          message.ack();
        } catch {
          message.retry({ delaySeconds: Math.min(900, 60 * message.attempts) });
        }
      } else if (body?.kind === "discover_cycle" || body?.kind === "discover_publish" || body?.kind === "discover_acquire" || body?.kind === "discover_author_feed") {
        try {
          await runDailyReading(env, message.body as DailyReadingJob, message.attempts);
          message.ack();
        } catch (error) {
          const reason = error instanceof Error && /^[a-z0-9_]{1,70}$/.test(error.message) ? error.message : "unavailable";
          console.warn("discover_cycle_retry", body.kind, reason, message.attempts);
          message.retry({ delaySeconds: Math.min(600, 45 * message.attempts) });
        }
      } else if (body?.kind === "firecrawl_credit_check" || body?.kind === "public_article_recovery_plan" ||
          body?.kind === "public_article_recovery") {
        // Operator-only. Avoid replaying a potentially billable call on ambiguous failures.
        try {
          await runFirecrawlOperator(env, message.body as FirecrawlOperatorJob);
        } catch {
          console.warn("firecrawl_operator_failed", body.kind);
        }
        message.ack();
      } else if (body?.kind === "discover_manual_collect") {
        if (batch.queue !== MANUAL_COLLECTION_QUEUE) { message.ack(); continue; }
        const job = message.body as ManualDiscoverCollectionJob;
        try {
          const outcome = await runManualDiscoverCollection(env, job, message.attempts);
          if (outcome === "denied") observeManualIntakeAdmission(job, message.attempts, "denied");
          if (outcome === "held") observeManualIntakeAdmission(job, message.attempts, "terminal_origin_hold");
          message.ack();
        } catch (error) {
          if (error instanceof ManualOwnerProofPending) {
            const delay = manualOwnerProofRetryDelay(job, error);
            if (delay === null) {
              observeManualIntakeAdmission(job, message.attempts, "retry_window_closed");
              message.ack();
            } else {
              observeManualIntakeAdmission(job, message.attempts,
                error.retryKind === "throttled" ? "throttled_retry" : "transient_retry");
              message.retry({ delaySeconds: delay });
            }
          } else {
            observeManualIntakeAdmission(job, message.attempts,
              error instanceof Error && error.message === "manual_terminal_checkpoint_unverified"
                ? "terminal_checkpoint_pending" : "retrying_failure");
            message.retry({ delaySeconds: 45 });
          }
        }
      } else if (body?.kind === "discover_reading" || body?.kind === "discover_free_refresh" || body?.kind === "discover_jev_refresh" ||
          body?.kind === "author_catalog_jev" || body?.kind === "editorial_backfill") {
        try {
          if (body.kind === "discover_reading") await runReadingJob(env, message.body as ReadingJob);
          else if (body.kind === "editorial_backfill") await runEditorialBackfill(env, message.body as EditorialBackfillMessage);
          else if (body.kind === "author_catalog_jev") await runAuthorJev(env, message.body as AuthorJevMessage);
          else if (body.kind === "discover_jev_refresh") {
            const { scope, retryOf } = message.body as JevRefreshMessage;
            await runJevRefresh(env, message.id, scope, retryOf, message.attempts);
          } else await runFreeRefresh(env, message.id, message.attempts);
          message.ack();
        } catch {
          message.retry({ delaySeconds: 60 });
        }
      } else if (body && body.kind === "discover_prewarm") {
        prewarmMessages.push(message as Message<DiscoverPrewarmQueueMessage>);
      } else if (body && body.kind === "author_enrich") {
        authorEnrichMessages.push(message as Message<AuthorEnrichQueueMessage>);
      } else if (body && body.kind === "author_cold_start") {
        authorColdStartMessages.push(message as Message<AuthorColdStartQueueMessage>);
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


    // First-1,000-author cold-start orchestration is itself queue-backed because source
    // harvesting is a long-running operator job; it fans out author_enrich messages.
    if (authorColdStartMessages.length > 0) {
      await handleAuthorColdStartQueue(authorColdStartMessages, env, authorDeadline);
    }

    // Author Registry V2 async metadata/avatar/bibliography enrichment (`kind: "author_enrich"`).
    if (authorEnrichMessages.length > 0) {
      const useRssHubContainerBatch =
        Boolean(env.RSSHUB_CONTAINER) && !normalizeRssHubBaseUrl(env.RSSHUB_BASE_URL);
      const authorBatchEnv: Env = useRssHubContainerBatch
        ? { ...env, RSSHUB_KEEP_WARM: true }
        : env;
      try {
        await handleAuthorEnrichQueue(authorEnrichMessages, authorBatchEnv, ctx, { wallClockBudgetMs: authorDeadline - Date.now() });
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
      // Database-only sources are part of the polling directory, so PostgreSQL replication must use
      // the same merged source set. Passing only embedded fallback rows would erase feed provenance
      // for operator/backend-only sources during catalog upsert.
      const postgresDirectory = await fetchDiscoverCatalogSourceDirectory(env);
      const syncSources = mergeDiscoverSourceDirectories(CURATED_DISCOVER_SOURCES, postgresDirectory);
      await handleDiscoverCatalogPgSyncQueue(discoverCatalogSyncMessages, env, syncSources);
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
});

export default createReaderPodWorker();
