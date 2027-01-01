import { AsyncLocalStorage } from "node:async_hooks";
import {
  IsolateDeferredCoordinator,
  IsolateSingleFlightCoordinator,
  type DeferredFlightHandle,
} from "./single-flight";
import {
  DJANGO_MEMBERSHIP_HEADER, needsDjangoMembership, revenueCatPurchaseEnvironment,
  revenueCatV2Enabled, verifiedRevenueCatMembership, type MembershipSnapshot,
} from "./revenuecat-membership";
import { MANUAL_COLLECTION_QUEUE, ManualIdentityUnavailable, manualOwnerProofRetryDelay, observeManualIntakeAdmission, resumeManualDiscoverCollection, runManualDiscoverCollection, type ManualCollectionConfig, type ManualDiscoverCollectionMessage } from "./manual-discover-collection";
import { observeManualPublishAdmission, resumeManualDiscoverPublish, runManualDiscoverPublish, type ManualDiscoverPublishMessage } from "./manual-discover-publish";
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
import {
  READING_VERIFY_TRACE, observeReadingVerify, observeReadingVerifyPortReady, readingVerifyTrace,
} from "./reading-verify-observation";
import { authorizedReleaseStage, matchesPairedDjango, nativeReleaseContainerFetch, privateReleaseProbe, releaseArrivalHeaders } from "./release-readiness";
import {
  buildRssHubRawCacheKey,
  handleIngestionQueue,
  RetryableIngestionError,
  RssIngestionWorkflow,
  stageRssHubRawXmlInR2,
  type ImportJobQueueMessage,
  type IngestionEnv,
  type IngestionQueueMessage,
  type RssPollQueueMessage,
} from "../workflows/rss-ingestion";
import {
  renderEmailTemplate,
  type EmailTemplateName,
  type EmailTemplatePayloads,
} from "./email-templates";
import type { MarketingAssets } from "./marketing-assets";
import { handlePloySiteProxy, isBackendReservedPath } from "./ploy-proxy";
import {
  hasExistingOwnerReceipt,
  hideSignedProductFromSharedCaches,
  invalidateProductAdmissionCache,
  isAccountErasureOrRevocationRoute,
  isDirectDjangoProxyRoute,
  isExtensionApiPath,
  isProductOperatorRequest,
  isRetiredCatalogRefresh,
  isSignedProductRoute,
  OWNER_SESSION_PATH,
  readPositiveProductAdmissionCache,
  resetProductAdmissionCacheForTests,
  shouldForwardVerifiedSubjectToDjango,
  writePositiveProductAdmissionCache,
} from "./product-access";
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
import { maybeRunAuthorAvatarBackfill } from "./author-avatar-backfill";
import { normalizeRssHubBaseUrl, resolveRssHubTransport } from "./author-rsshub";
import { RssHubContainer, stopRssHubContainer } from "./rsshub-container";
import { isRssHubUrl, parseSafeRssHubUrl } from "./rsshub-route";
import {
  handlePublisherAssetServe,
  handlePublisherBrandEnrichPost,
  handlePublisherBrandEnrichQueue,
  handlePublisherBrandGet,
  lookupPublisherBrandBatch,
  type PublisherBrandEnrichQueueMessage,
} from "./publisher-brand";
import { mergeDiscoverCardChromeEntries } from "./discover-card-chrome";
import {
  AUTHOR_ENRICH_BATCH_WALL_CLOCK_MS,
  lookupAuthorCardSummariesBatch,
  shouldRevalidateIncompleteAuthorRecord,
} from "./author-registry";
import {
  evaluatePaywallPolicy,
  handleWebExtract,
  isBlocklistedDomain,
  type WebExtractResponse,
  withheldReading,
} from "./extract";
import { discoverOwnerPaywallHeld, discoverOwnerPaywallUrl } from "./discover-owner-paywall";
import { isPrivateOrBlockedHost } from "./url-resolver";
import {
  FEED_CACHE_STATUS_HEADER,
  RSSHUB_FEED_STALE_TTL_MS,
  fetchRawRssHubRoute,
  handleFeedFetch,
  parseAndWriteRssHubFeedCache,
  readRssHubFeedCache,
  resolveSafeRequestId,
  serializeCanonicalFeedToRssXml,
  withRequestIdHeader,
  type FeedCacheStatus,
} from "./feed-fetch";
import { maybeRunScheduledDirectorySync } from "./directory-sync";
import {
  handleFeedDirectoryGet,
  handleFeedDirectoryRefreshPost,
  handleFeedResolvePost,
} from "./feed-directory";
import { handleMediaImageProxy } from "./media-image-proxy";
import {
  HN_DIGEST_CACHE_TTL_MS,
  HN_MAX_TRANSLATE_BATCH,
  HN_TRANSLATION_CACHE_TTL_MS,
  handleHNDigest,
  handleHNLookup,
  handleHNTranslateComments,
} from "./hacker-news";
import {
  extractBearerToken,
  handleForwardingInbox,
  handleInboundForwardedEmail,
  handleIntegrationsRoute,
  retiredApiTokensResponse,
  retiredIntegration,
  hasValidInternalWorkerSecret,
  isStructurallyRs256Jwt,
  resetClerkJwksCacheForTests,
  setClerkJwtVerifierForTests,
  verifyClerkJWT,
  type InboundEmailMessage,
  type IntegrationsEnv,
} from "./integrations";
import {
  handleOAuthProtectedResourceMetadata,
  isMcpProtectedResourceMetadataPath,
  mcpUnauthorizedResponse,
  verifyMcpOAuthJwt,
} from "./mcp-oauth";
import { capturePostHogEvent } from "./authors";
import {
  beginFeedObservation, type DiscoverResponseObservation, type FeedReviewSink,
} from "./discover-observability";
import { runApifyGoogleSearch, type SearchResultItem } from "./apify";
import {
  handleListDynamicVoices,
  handleVoicePreview,
  validateVoiceForSynthesis,
} from "./voices";
import {
  generateArticleSummary,
  handleAISummarySseStream,
  handleCachedAISummarySseReplay,
} from "./ai/summary";
import { isCompleteSummaryMarkdown } from "./ai/schemas";
import {
  folioChatModelId,
  generateFolioChatStructured,
  handleAIFolioChatLegacySseStream,
  handleAIFolioChatUIMessageStream,
} from "./ai/folio-chat";
import type { ModelMessage } from "ai";
import {
  generateBlockTranslationsStructured,
  streamBlockTranslationsStructured,
  TRANSLATION_FIRST_ELEMENT_STALL_MS,
  TRANSLATION_INTER_ELEMENT_STALL_MS,
  TRANSLATION_SINGLE_RETRY_MAX_ATTEMPTS,
  TRANSLATION_SINGLE_RETRY_TIMEOUT_MS,
  TRANSLATION_STREAM_MAX_ATTEMPTS,
  TRANSLATION_STREAM_TIMEOUT_MS,
  type TranslationStreamTimingOptions,
} from "./ai/translation";
import { normalizeAIGatewayModelId } from "./ai/provider";
import { edgeAIGatewayMetadata } from "./ai/gateway-metadata";
import { handleCachedSttTranscribe } from "./stt-proxy";
import { handleOpsCanary, runScheduledSyntheticCanary } from "./canary";
import { isPrivateVisibilityZone, normalizeCacheText, scheduleR2Write, sha256Hex } from "./r2-cache";
import { readBoundedBytes } from "./bounded-body";
import { finalDiscoverRecommendations, liveRecommendationKeys, type ExposureCard } from "./discover-exposure";
import {
  DISCOVER_OPERATING_POLICY_R2_KEY,
  OPERATING_POLICY_DIGEST_HEADER,
  OPERATING_POLICY_REVISION_HEADER,
  cacheDiscoverOperatingPolicy,
  canonicalPolicyJson,
  invalidateDiscoverOperatingPolicyCache,
  parseDiscoverOperatingPolicy,
} from "./discover-operating-policy";
import {
  publishedReadingEventKey,
  handleDiscoverFeed,
  handleDiscoverRelated,
  handleDiscoverSectionPage,
  isEdgeSectionCursor,
  isBackendSectionCursor,
  invalidDiscoverCursor,
  handleDiscoverSignals,
  isDiscoverSignal,
  normalizeBackendDiscoverSectionPayload,
  sectionProjectionFilter,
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
  EDGE_SKU_REGISTRY,
  EdgeBudgetAdmissionError,
  admitEdgeFishTtsCall,
  effectiveEdgeTier,
  estimateEdgeCostMicroUsd,
  isCloudflareGatewayEndpoint,
  isEdgeCostKillSwitchActive,
  reconcileEdgeAdmission,
  resolveEdgeSafetyLimits,
  type CostGuardEnv,
  type EdgeLiveAdmissionHandle,
  type EdgeSkuPricingSpec,
} from "./cost-budget-guard";
import {
  DEFAULT_TIER_QUOTA_POLICIES,
  enforceEdgeUserQuota,
  EXISTING_TRIAL_STATUS_PATH,
  FEED_REFRESH_COOLDOWN_ACQUIRE_PATH,
  FEED_REFRESH_COOLDOWN_RELEASE_PATH,
  invalidateQuotaTierCache,
  invalidateShortPaidTierCache,
  reconcileEdgeUserQuota,
  resolveAuthoritativePaidTier,
  resolveFeedRefreshGateStub,
  resolveProManualFeedRefreshCooldownSeconds,
  quotaMembershipUnavailable,
  resolveQuotaStub,
  UserQuotaLedgerDO,
  utf8ByteLength,
  type EdgeQuotaGateHandle,
  type PaidSubscriptionTier,
  type QuotaLedgerEnv,
  type QuotaStatusResponse,
  type SourceRefreshCooldownAcquireResult,
} from "./user-quota-do";
import {
  hasMarkdownTranslationSyntax,
  parseMarkdownToCanonicalDocument,
  verifyMarkdownMarkerIntegrity,
  type MarkdownSidecar,
} from "./markdown-content";
import {
  applyStagingEnvironmentIsolation,
  assertStagingDatabaseIsolation,
  isStagingEnvironment,
} from "./staging-r2-overlay";
import {
  bufferContainerProxyResponse,
  DJANGO_INTERACTIVE_POOL,
  fetchDjangoWithCapacityFallback,
  isUpstreamTimeoutError,
  selectInteractiveDjangoFallbackInstance,
  warmDjangoInteractivePool,
} from "./django-container";
import {
  FOLIO_QA_AI_PROMPT_VERSION,
  FOLIO_SUMMARY_PROMPT_VERSION,
  HN_COMMENT_TRANSLATION_PROMPT_VERSION,
  HN_DIGEST_PROMPT_VERSION,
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
import {
  handleFolioMemoryRoute,
  loadFolioPromptMemoryForUser,
  wrapReaderMemoryForPrompt,
} from "./folio-memory";
import { handleMcpRequest } from "./mcp-server";

export interface Env
  extends Omit<IngestionEnv, "IMPORT_QUEUE" | "RSS_QUEUE">,
    Omit<IntegrationsEnv, "CONTENT_BUCKET">,
    CostGuardEnv,
    QuotaLedgerEnv,
    ManualCollectionConfig {
  READERPOD_ENVIRONMENT?: string;
  READERPOD_EXTENSION_ALLOWED_CALLBACK_ORIGINS?: string;
  STAGING_EXPECTED_DB_BRANCH_HOST_SUBSTRING?: string;
  PROD_PUBLIC_CONTENT_BUCKET?: R2Bucket;
  REVENUECAT_WEBHOOK_SECRET?: string;
  RSS_QUEUE?: IngestionEnv["RSS_QUEUE"];
  IMPORT_QUEUE?: Queue<
    | ImportJobQueueMessage
    | EditorialBackfillMessage
    | AuthorEnrichQueueMessage
    | PublisherBrandEnrichQueueMessage
    | DiscoverMetadataEnrichQueueMessage
    | DiscoverCatalogPgSyncQueueMessage
    | DiscoverUserSignalQueueMessage
    | ManualDiscoverCollectionMessage
    | ManualDiscoverPublishMessage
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
  MCP_RESOURCE_URL?: string;
  CLERK_SECRET_KEY?: string;
  CLOUDFLARE_R2_BUCKET?: string;
  CLOUDFLARE_R2_ENDPOINT?: string;
  CLOUDFLARE_R2_ACCESS_KEY_ID?: string;
  CLOUDFLARE_R2_SECRET_ACCESS_KEY?: string;
  DJANGO_AUTO_MIGRATE?: string;
  DJANGO_DEBUG?: string;
  DJANGO_SECRET_KEY?: string;
  DISABLE_DJANGO_PUBLIC_WEB_SCRAPING?: string;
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
  EDGE_MIMO_TTS_APPROVED?: string;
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
  DISCOVER_READ_ONLY_PUBLICATION?: string;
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
  PRO_MANUAL_FEED_REFRESH_ENABLED?: string;
  GOOGLE_DISCOVERY_ENGINE_PROJECT_ID?: string;
  GOOGLE_DISCOVERY_ENGINE_ACCESS_TOKEN?: string;
  GOOGLE_RANKING_API_KEY?: string;
  WEB_MEMBERSHIP_LISTED?: "true" | "false";
  PLOY_SITE_ORIGIN?: string;
  MARKETING_ASSETS?: MarketingAssets;
}

const RATE_LIMIT_WINDOW_MS = 60_000;
const RATE_LIMIT_MAX_KEYS = 2_000;
const DEFAULT_ROUTE_LIMITS: Record<string, number> = {
  extract: 30,
  translation: 120,
  coreader: 25,
  tts: 40,
  stt: 20,
  entities: 40,
  classify: 40,
  integrations: 40,
  authors: 40,
  publishers: 40,
  feeds: 60,
  media: 120,
  hn: 60,
  folio_memory: 60,
  mcp: 120,
  extensions: 60,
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

export {
  resetClerkJwksCacheForTests,
  resetProductAdmissionCacheForTests,
  setClerkJwtVerifierForTests,
  UserQuotaLedgerDO,
  verifyClerkJWT,
};

type ContainerFetchHook = (request: Request, env: Env) => Promise<Response>;
let containerFetchOverride: ContainerFetchHook | null = null;
const productAdmissionFlight = new IsolateSingleFlightCoordinator<"active" | "denied" | "unavailable">(
  26_000
);

export function setContainerFetchForTests(fetcher: ContainerFetchHook | null): void {
  containerFetchOverride = fetcher;
  resetProductAdmissionCacheForTests();
  productAdmissionFlight.clear();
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

function getConfiguredWorkerSecret(
  env: Pick<Env, "WORKER_SHARED_SECRET" | "INTERNAL_WORKER_SECRET">
): string {
  return (env.WORKER_SHARED_SECRET || env.INTERNAL_WORKER_SECRET || "").trim();
}

export const DJANGO_CONTAINER_INTERACTIVE_GET_TIMEOUT_MS = 12_000;
export const OWNER_SESSION_COLD_START_TIMEOUT_MS = 25_000;

function composeBoundedSignal(timeoutMs: number, callerSignal?: AbortSignal): AbortSignal {
  const timeoutSignal = AbortSignal.timeout(timeoutMs);
  return callerSignal ? AbortSignal.any([callerSignal, timeoutSignal]) : timeoutSignal;
}

function withInteractiveContainerTimeout(request: Request): Request {
  const method = request.method.toUpperCase();
  if (method !== "GET" && method !== "HEAD") {
    return request;
  }
  const pathname = new URL(request.url).pathname;
  // Preserve explicit long-running operator/release-readiness deadlines (e.g. 31s/43s).
  if (pathname === "/v1/internal/release-ready" || pathname === "/v1/health/deep") {
    return request;
  }
  // Cold Django container boots frequently exceed 12s right after deploys; match the
  // admission/setup cold-start budget so `product-session` isn't clipped early to 503.
  const timeoutMs =
    pathname === OWNER_SESSION_PATH
      ? OWNER_SESSION_COLD_START_TIMEOUT_MS
      : DJANGO_CONTAINER_INTERACTIVE_GET_TIMEOUT_MS;
  return new Request(request, {
    signal: composeBoundedSignal(timeoutMs, request.signal),
  });
}

let djangoPoolCursor = 0;

export function selectDjangoContainerInstance(
  pathname: string,
  env?: Pick<Env, "READERPOD_ENVIRONMENT">
): string {
  // Staging configures `max_instances: 1` (`infra/wrangler.staging.jsonc`); keep all traffic pinned to "primary".
  if (env && isStagingEnvironment(env)) {
    return "primary";
  }
  // Keep release-readiness, health, and internal/catalog probes pinned to "primary".
  if (
    pathname === "/v1/internal/release-ready" ||
    pathname === "/v1/health" ||
    pathname === "/v1/health/deep" ||
    pathname.startsWith("/v1/discover/catalog/") ||
    (pathname.startsWith("/v1/internal/") && pathname !== OWNER_SESSION_PATH)
  ) {
    return "primary";
  }
  const instance = DJANGO_INTERACTIVE_POOL[djangoPoolCursor % DJANGO_INTERACTIVE_POOL.length];
  djangoPoolCursor = (djangoPoolCursor + 1) % DJANGO_INTERACTIVE_POOL.length;
  return instance;
}

export function resetDjangoContainerPoolCursorForTests(): void {
  djangoPoolCursor = 0;
}

async function fetchDjangoContainer(env: Env, request: Request): Promise<Response> {
  const boundedRequest = withInteractiveContainerTimeout(request);
  if (containerFetchOverride) {
    return containerFetchOverride(boundedRequest, env);
  }
  const pathname = new URL(boundedRequest.url).pathname;
  const instanceName = selectDjangoContainerInstance(pathname, env);
  return fetchDjangoWithCapacityFallback({
    primaryInstance: instanceName,
    fallbackInstance: selectInteractiveDjangoFallbackInstance(instanceName, pathname, env),
    makeRequest: () => boundedRequest,
    getStub: (name) => getContainer(env.DJANGO_BACKEND, name),
    allowNonCapacityGetFallback: true,
    isTimeoutError: isUpstreamTimeoutError,
  });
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

const PRODUCT_ACCOUNT_INITIALIZATION = "/v1/users/session/initialize";
const PRODUCT_ACCOUNT_CAPABILITY = "readerpod-native-setup-v1";

async function initializeNativeProductAccount(request: Request, env: Env, url: URL): Promise<Response> {
  const headers = {"Cache-Control":"private, no-store",Vary:"Authorization","Referrer-Policy":"no-referrer"};
  const denied = () => Response.json({code:"sign_in_required"},{status:401,headers:{...headers,"WWW-Authenticate":"Bearer"}});
  const invalid = () => Response.json({code:"invalid_account_initialization"},{status:400,headers});
  const unavailable = () => Response.json({code:"account_initialization_unavailable"},{status:503,headers});
  const authorization = request.headers.get("Authorization") || "";
  const match = /^Bearer ([A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)$/i.exec(authorization);
  // This one explicit product setup endpoint accepts no delegated/admin or personal API credential.
  if (!match || authorization.length > 16392 || request.headers.has("X-Worker-Secret") ||
      request.headers.has("X-ReaderPod-Api-User-Id")) return denied();
  const identity = await verifyClerkJWT(match[1], env, { requireActiveSession: true });
  if (!identity.ok || !identity.sub) return denied();
  if (request.method !== "POST") {
    return Response.json({code:"method_not_allowed"},{status:405,headers:{...headers,Allow:"POST"}});
  }
  if (url.pathname !== PRODUCT_ACCOUNT_INITIALIZATION || url.search ||
      request.headers.get("Content-Type")?.split(";")[0]?.trim().toLowerCase() !== "application/json") return invalid();
  try {
    const body = await readBoundedBytes(new Response(request.body),65,8000);
    if (!body.length || body.length > 64 ||
        !/^\s*\{\s*\}\s*$/.test(new TextDecoder("utf-8",{fatal:true}).decode(body))) return invalid();
  } catch {
    return invalid();
  }
  const ordinary = env.RELEASE_PAIR_MODE === undefined && env.RELEASE_EXPECTED_DJANGO_ARTIFACT === undefined;
  if (!ordinary && (env.RELEASE_PAIR_MODE !== "artifact-v1" ||
      !matchesPairedDjango(env, env.RELEASE_EXPECTED_DJANGO_ARTIFACT))) return unavailable();

  const reply = await fetchPairedDiscoverBackend(env,new Request(new URL(PRODUCT_ACCOUNT_INITIALIZATION,url),{
    method:"POST",headers:{Authorization:authorization,"Content-Type":"application/json","Content-Length":"2",
      ...(request.headers.get("X-ReaderPod-Onboarding") === "account-v1" ? {"X-ReaderPod-Onboarding":"account-v1"} : {}),
    },
    body:"{}",redirect:"manual",signal:composeBoundedSignal(OWNER_SESSION_COLD_START_TIMEOUT_MS, request.signal),
  })).catch(()=>null);
  if (reply?.status === 401) return denied();
  const cache = (reply?.headers.get("Cache-Control") || "").split(",").map(v=>v.trim().toLowerCase());
  if (reply?.status !== 200 || reply.headers.get("X-ReaderPod-Native-Setup") !== PRODUCT_ACCOUNT_CAPABILITY ||
      !cache.includes("private") || !cache.includes("no-store") || cache.includes("public")) return unavailable();
  try {
    const bytes = await readBoundedBytes(reply,129,8000);
    if (bytes.length > 128) return unavailable();
    const receipt = JSON.parse(new TextDecoder("utf-8",{fatal:true}).decode(bytes));
    if (receipt?.policy !== "readerpod-account-v1" || receipt.ready !== true ||
        Object.keys(receipt).length !== 2) return unavailable();
    return Response.json({policy:"readerpod-account-v1",ready:true},{
      headers: reply.headers.get("X-ReaderPod-Account-Created") === "true"
        ? {...headers,"X-ReaderPod-Account-Created":"true"}
        : headers,
    });
  } catch {
    return unavailable();
  }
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

async function checkExistingProductOwner(
  request: Request,
  env: Env,
  verifiedApiUserId: string | undefined,
  verifiedSubject?: string,
  options?: { bypassCache?: boolean; ctx?: Pick<ExecutionContext, "waitUntil"> }
): Promise<"active" | "denied" | "unavailable"> {
  const ordinary = env.RELEASE_PAIR_MODE === undefined && env.RELEASE_EXPECTED_DJANGO_ARTIFACT === undefined;
  if (!ordinary && (env.RELEASE_PAIR_MODE !== "artifact-v1" ||
      !matchesPairedDjango(env, env.RELEASE_EXPECTED_DJANGO_ARTIFACT))) return "unavailable";
  const authorization = request.headers.get("Authorization");
  const workerSecret = getConfiguredWorkerSecret(env);
  if (!authorization || (verifiedApiUserId && !workerSecret)) return "unavailable";

  const subject = verifiedSubject || verifiedApiUserId;
  const releasePairMode = env.RELEASE_PAIR_MODE ?? "";
  const expectedArtifact = env.RELEASE_EXPECTED_DJANGO_ARTIFACT ?? "";
  const bypassCache = options?.bypassCache === true;

  if (!bypassCache && subject && readPositiveProductAdmissionCache(subject, releasePairMode, expectedArtifact)) {
    return "active";
  }

  const runCheck = async (signal: AbortSignal): Promise<"active" | "denied" | "unavailable"> => {
    // A credential travels only to the fixed private Django binding, never to a
    // product URL, another origin, a cache, or a caller-supplied redirect.
    const headers = new Headers({ Authorization: authorization });
    const delegatedSubject = verifiedApiUserId ?? (workerSecret ? subject : undefined);
    if (delegatedSubject && workerSecret) {
      headers.set("X-Worker-Secret", workerSecret);
      headers.set("X-ReaderPod-Api-User-Id", delegatedSubject);
    }
    try {
      const check = new Request(new URL(OWNER_SESSION_PATH, request.url), {
        headers,
        redirect: "manual",
        signal,
      });
      const reply = await fetchPairedDiscoverBackend(env, check);
      if (reply?.status === 401 || reply?.status === 403) {
        if (subject) invalidateProductAdmissionCache(subject);
        return "denied";
      }
      if (hasExistingOwnerReceipt(reply)) {
        if (!bypassCache && subject) {
          writePositiveProductAdmissionCache(subject, releasePairMode, expectedArtifact);
        }
        return "active";
      }
    } catch {
      // Unavailable authority is not an anonymous product fallback.
    }
    return "unavailable";
  };

  if (bypassCache || !subject || request.signal?.aborted) {
    return runCheck(composeBoundedSignal(OWNER_SESSION_COLD_START_TIMEOUT_MS, request.signal));
  }

  // Coalesce concurrent cold-cache admission checks for the exact same credential + artifact
  // using request-local waiter Promises so client cancellation cannot poison future callers.
  const inflightKey = `${subject}\u0000${releasePairMode}\u0000${expectedArtifact}\u0000${authorization}`;
  try {
    return await productAdmissionFlight.run(
      inflightKey,
      () => runCheck(composeBoundedSignal(OWNER_SESSION_COLD_START_TIMEOUT_MS)),
      {
        ctx: options?.ctx,
        maxFlightMs: OWNER_SESSION_COLD_START_TIMEOUT_MS + 1_000,
        callerSignal: request.signal,
        onFollowerTimeout: () =>
          runCheck(composeBoundedSignal(OWNER_SESSION_COLD_START_TIMEOUT_MS, request.signal)),
      }
    );
  } catch {
    return "unavailable";
  }
}

async function checkExistingMcpOwner(
  request: Request,
  env: Env,
  oauthUserId: string,
  options?: { ctx?: Pick<ExecutionContext, "waitUntil"> }
): Promise<"active" | "denied" | "unavailable"> {
  const ordinary = env.RELEASE_PAIR_MODE === undefined && env.RELEASE_EXPECTED_DJANGO_ARTIFACT === undefined;
  if (!ordinary && (env.RELEASE_PAIR_MODE !== "artifact-v1" ||
      !matchesPairedDjango(env, env.RELEASE_EXPECTED_DJANGO_ARTIFACT))) return "unavailable";
  const workerSecret = getConfiguredWorkerSecret(env);
  if (!workerSecret || !oauthUserId) return "unavailable";

  const releasePairMode = env.RELEASE_PAIR_MODE ?? "";
  const expectedArtifact = env.RELEASE_EXPECTED_DJANGO_ARTIFACT ?? "";

  if (readPositiveProductAdmissionCache(oauthUserId, releasePairMode, expectedArtifact)) {
    return "active";
  }

  const runCheck = async (signal: AbortSignal): Promise<"active" | "denied" | "unavailable"> => {
    // Verify active existing owner via private Django binding using internal Edge identity ONLY
    // (never forward the caller's MCP OAuth Authorization header to Django).
    const headers = new Headers({
      "X-Worker-Secret": workerSecret,
      "X-ReaderPod-Api-User-Id": oauthUserId,
    });
    let reply: Response | null = null;
    try {
      const check = new Request(new URL(OWNER_SESSION_PATH, request.url), {
        headers,
        redirect: "manual",
        signal,
      });
      reply = await fetchPairedDiscoverBackend(env, check);
      if (reply?.status === 401 || reply?.status === 403) {
        invalidateProductAdmissionCache(oauthUserId);
        return "denied";
      }
      if (hasExistingOwnerReceipt(reply)) {
        writePositiveProductAdmissionCache(oauthUserId, releasePairMode, expectedArtifact);
        return "active";
      }
    } catch {
      // Unavailable authority is not an anonymous product fallback.
    } finally {
      await reply?.body?.cancel().catch(() => {});
    }
    return "unavailable";
  };

  if (request.signal?.aborted) {
    return runCheck(composeBoundedSignal(OWNER_SESSION_COLD_START_TIMEOUT_MS, request.signal));
  }

  const inflightKey = `mcp\u0000${oauthUserId}\u0000${releasePairMode}\u0000${expectedArtifact}`;
  try {
    return await productAdmissionFlight.run(
      inflightKey,
      () => runCheck(composeBoundedSignal(OWNER_SESSION_COLD_START_TIMEOUT_MS)),
      {
        ctx: options?.ctx,
        maxFlightMs: OWNER_SESSION_COLD_START_TIMEOUT_MS + 1_000,
        callerSignal: request.signal,
        onFollowerTimeout: () =>
          runCheck(composeBoundedSignal(OWNER_SESSION_COLD_START_TIMEOUT_MS, request.signal)),
      }
    );
  } catch {
    return "unavailable";
  }
}

export async function verifyOptionalEdgeAuth(
  request: Request,
  env: Env,
  requireSignedIdentity = false,
): Promise<
  | {
      ok: true;
      trustedWorker: boolean;
      userId?: string;
      authType?: "worker_secret" | "bearer" | "anonymous";
    }
  | { ok: false; response: Response }
> {
  if (hasValidWorkerSecret(request, env)) {
    return { ok: true, trustedWorker: true, authType: "worker_secret" };
  }

  const requireStrictAuth = requireSignedIdentity || (env.EDGE_REQUIRE_AUTH || "").trim().toLowerCase() === "true";
  const authHeader = (request.headers.get("Authorization") || "").trim();
  if (authHeader) {
    const match = /^Bearer\s+([A-Za-z0-9._~+/=-]{8,})$/i.exec(authHeader);
    if (!match) {
      return {
        ok: false,
        response: Response.json(
          { code: "UNAUTHORIZED", message: "Malformed Authorization Bearer token" },
          {
            status: 401,
            headers: {
              "WWW-Authenticate": 'Bearer error="invalid_token"',
              "Cache-Control": "private, no-store",
              Vary: "Authorization",
            },
          }
        ),
      };
    }

    const token = match[1].trim();
    if (requireStrictAuth) {
      const verifiedJwt = await verifyClerkJWT(token, env, {
        requireActiveSession: requireSignedIdentity,
      });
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
                "Cache-Control": "private, no-store",
                Vary: "Authorization",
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

    // Even in non-strict preview mode, reject any non-RS256-JWT static bearer token with zero R2 I/O.
    if (!isStructurallyRs256Jwt(token)) {
      return {
        ok: false,
        response: Response.json(
          { code: "UNAUTHORIZED", message: "Static personal API tokens have been retired." },
          {
            status: 401,
            headers: {
              "WWW-Authenticate": 'Bearer error="invalid_token"',
              "Cache-Control": "private, no-store",
              Vary: "Authorization",
            },
          }
        ),
      };
    }

    return { ok: true, trustedWorker: false, authType: "bearer" };
  }

  if (requireStrictAuth) {
    return {
      ok: false,
      response: Response.json(
        { code: "UNAUTHORIZED", message: "Bearer token or X-Worker-Secret is required" },
        {
          status: 401,
          headers: {
            "WWW-Authenticate": "Bearer",
            "Cache-Control": "private, no-store",
            Vary: "Authorization",
          },
        }
      ),
    };
  }

  return { ok: true, trustedWorker: false, authType: "anonymous" };
}

const activeRequestIdStore = new AsyncLocalStorage<string>();

export function buildContainerForwardRequest(
  request: Request,
  options: {
    method?: string;
    pathname?: string;
    clearSearch?: boolean;
    requestId?: string;
    verifiedApiUserId?: string;
    workerSecret?: string;
    attachWorkerSecret?: boolean;
    existingReadableImport?: true;
    manualReextract?: true;
    membership?: MembershipSnapshot;
    discoverProjection?: "personalized" | "completed";
    discoverWindow?: string;
    bodyOverride?: string;
  } = {}
): Request {
  const targetUrl = new URL(request.url);
  if (options.pathname) {
    targetUrl.pathname = options.pathname;
  }
  if (options.clearSearch) {
    targetUrl.search = "";
  }
  const headers = new Headers(request.headers);
  for (const key of [...headers.keys()]) {
    const normalized = key.replaceAll("_", "-");
    if (
      normalized === READING_VERIFY_TRACE ||
      normalized === "x-readerpod-import-replay" ||
      normalized === "x-readerpod-manual-reextract" ||
      normalized === "x-readerpod-api-user-id" ||
      normalized === "x-worker-secret" ||
      normalized === DJANGO_MEMBERSHIP_HEADER.toLowerCase() ||
      normalized === OPERATING_POLICY_REVISION_HEADER.toLowerCase() ||
      normalized === OPERATING_POLICY_DIGEST_HEADER.toLowerCase()
    ) {
      headers.delete(key);
    }
  }
  headers.delete("X-ReaderPod-Discover-Projection");
  headers.delete("X-ReaderPod-Discover-Window");
  headers.delete("X-ReaderPod-Discover-Completed");
  headers.delete("X-ReaderPod-Discover-Completed-V3");
  headers.delete("X-ReaderPod-Discover-Projection-Version");
  headers.delete("X-ReaderPod-Discover-Scan");
  // Ephemeral viewport receipts belong to this Edge consumer, not Django, an analytics service, or another route.
  headers.delete("X-ReaderPod-Discover-Viewport");
  headers.delete("X-ReaderPod-Discover-Viewport-Accepts");
  headers.delete(DISCOVER_POLICY);
  if (options.existingReadableImport) headers.set("X-ReaderPod-Import-Replay", "1");
  if (options.manualReextract) headers.set("X-ReaderPod-Manual-Reextract", "1");
  if (options.discoverProjection) {
    // A completion-only lookup needs neither the caller's URL query nor reader ID.
    if (options.discoverProjection === "completed") targetUrl.search = "";
    headers.set("X-ReaderPod-Discover-Projection", options.discoverProjection);
    headers.set("X-ReaderPod-Discover-Projection-Version", "3");
    if (options.discoverWindow) headers.set("X-ReaderPod-Discover-Window", options.discoverWindow);
  }
  headers.set("X-Request-Id", options.requestId || activeRequestIdStore.getStore() || resolveSafeRequestId(request));
  const workerSecret = (options.workerSecret || "").trim();
  if (options.verifiedApiUserId) {
    headers.set("X-ReaderPod-Api-User-Id", options.verifiedApiUserId);
    if (workerSecret) {
      headers.set("X-Worker-Secret", workerSecret);
      if (options.membership) headers.set(DJANGO_MEMBERSHIP_HEADER, JSON.stringify(options.membership));
    }
  } else if (options.attachWorkerSecret && workerSecret) {
    headers.set("X-Worker-Secret", workerSecret);
  }
  const method = options.method || request.method;
  const init: RequestInit & { duplex?: "half" } = {
    method,
    headers,
  };
  if (method === "GET" || method === "HEAD") {
    headers.delete("Content-Type");
    headers.delete("Content-Length");
  } else if (options.bodyOverride !== undefined) {
    headers.set("Content-Type", "application/json");
    headers.delete("Content-Length");
    init.body = options.bodyOverride;
  } else if (request.body !== null) {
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
  const verified = await verifyClerkJWT(token, env, { requireActiveSession: true });
  return verified.ok && verified.sub ? verified.sub : undefined;
}


async function handleReadingEvent(request: Request, env: Env, verifiedApiUserId?: string): Promise<Response> {
  const headers = { "Cache-Control": "private, no-store", Vary: "Authorization" };
  const reject = (status: number) => Response.json({ code: "reading_event_not_confirmed" }, { status, headers });
  const actor = await resolveDiscoverSignalUserId(request, env, verifiedApiUserId);
  if (!actor) return reject(401);
  const secret = getConfiguredWorkerSecret(env);
  if (!secret || !(env.DJANGO_BACKEND || containerFetchOverride)) return reject(503);

  let body: Record<string, unknown>;
  try {
    const bytes = await readBoundedBytes(new Response(request.body), 4097, 5000);
    if (bytes.length > 4096) return reject(422);
    const parsed: unknown = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed) || ![3, 5].includes(Object.keys(parsed).length)) {
      return reject(422);
    }
    body = parsed as Record<string, unknown>;
  } catch {
    return reject(422);
  }
  const { item_url, event_type, dwell_seconds, session_id, occurred_at } = body;
  const withHistory = Object.keys(body).length === 5;
  if (withHistory && (typeof session_id !== "string" || typeof occurred_at !== "string" ||
      !/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(session_id) ||
      !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?Z$/.test(occurred_at) ||
      !Number.isFinite(Date.parse(occurred_at)))) return reject(422);
  if (typeof item_url !== "string" || (event_type !== "valid_read" && event_type !== "completion") ||
      typeof dwell_seconds !== "number" || !Number.isInteger(dwell_seconds) || dwell_seconds < 15 || dwell_seconds > 86400) {
    return reject(422);
  }
  try {
    const digest = await publishedReadingEventKey(env, item_url);
    if (!digest) return reject(409);
    const upstream = await fetchPairedDiscoverBackend(env, buildContainerForwardRequest(request, {
      pathname: "/v1/discover/reading-receipts-v1",
      verifiedApiUserId: actor, workerSecret: secret,
      discoverProjection: "completed", discoverWindow: digest,
      bodyOverride: JSON.stringify({ event_type, dwell_seconds, ...(withHistory ? {session_id, occurred_at} : {}) }),
    }));
    if (!upstream) return reject(503);
    if (upstream.status === 401) return reject(401);
    if (upstream.status !== 202 || !confirmsPersonalSelection(upstream)) return reject(503);
    const result = await upstream.json() as Record<string, unknown>;
    if (result.content_source !== "published_public_prose_v1") return reject(503);
    if (result.event_type !== event_type || typeof result.accepted !== "boolean") return reject(503);
    if (!result.accepted) return reject(409);
    if (withHistory && result.session_id !== session_id) return reject(503);
    return Response.json({ accepted: true, event_type, ...(withHistory ? {session_id} : {}) }, { status: 202, headers });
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

const PREEXTRACTED_NON_TEXT_BLOCK_TYPES = new Set([
  "image",
  "cover",
  "video",
  "divider",
]);

const EDGE_IMPORT_PREEXTRACT_TIMEOUT_MS = 8_000;
const EDGE_MANUAL_REEXTRACT_TIMEOUT_MS = 20_000;
const EDGE_QUEUE_IMPORT_PREEXTRACT_TIMEOUT_MS = 15_000;
const LIBRARY_ITEM_REEXTRACT_PATH_RE =
  /^\/v1\/library\/items\/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\/reextract$/i;
const NON_WEB_MEDIA_EXT_RE = /\.(?:pdf|epub|mp3|m4a|wav|ogg|aac|mp4|mov|webm)(?:$|[?#])/i;
const YOUTUBE_HOSTS = new Set(["youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be"]);
const MAX_EXTENSION_BODY_BYTES = Math.floor(2.5 * 1024 * 1024); // 2,621,440 bytes (2.5 MB)
const MAX_EXTENSION_DOM_HTML_BYTES = 2 * 1024 * 1024; // 2,097,152 bytes (2 MB)

const PROD_ALLOWED_CORS_ORIGINS = new Set([
  "https://app.getreaderpod.app",
  "https://getreaderpod.app",
]);
const STAGING_ALLOWED_CORS_ORIGIN = "https://readerpod-web-staging.orvilo-preview.workers.dev";
const CHROME_EXTENSION_ORIGIN_RE = /^chrome-extension:\/\/[a-z0-9_-]{4,64}$/i;
const LOCALHOST_CORS_ORIGIN_RE = /^http:\/\/(?:localhost|127\.0\.0\.1)(?::\d{1,5})?$/i;

export function resolveAllowedCorsOrigin(request: Request, env: Env): string | null {
  const rawOrigin = (request.headers.get("Origin") || "").trim();
  if (!rawOrigin || rawOrigin.includes("*")) return null;
  if (CHROME_EXTENSION_ORIGIN_RE.test(rawOrigin)) return rawOrigin;

  const envName = (env.READERPOD_ENVIRONMENT || "").trim().toLowerCase();
  const debugEnabled = (env.DJANGO_DEBUG || "").trim().toLowerCase() === "true";

  if (envName === "staging") {
    if (rawOrigin === STAGING_ALLOWED_CORS_ORIGIN) return rawOrigin;
    if (LOCALHOST_CORS_ORIGIN_RE.test(rawOrigin)) return rawOrigin;
    return null;
  }

  if (envName === "production") {
    return PROD_ALLOWED_CORS_ORIGINS.has(rawOrigin) ? rawOrigin : null;
  }

  // Default / local dev (envName unset or "development"): allow prod origins,
  // allow local loopback only when dev/debug or CLERK_ISSUER unset, and strictly reject staging workers.dev.
  if (PROD_ALLOWED_CORS_ORIGINS.has(rawOrigin)) return rawOrigin;
  const allowLocalDev = debugEnabled || envName === "development" || !env.CLERK_ISSUER;
  if (allowLocalDev && LOCALHOST_CORS_ORIGIN_RE.test(rawOrigin)) {
    return rawOrigin;
  }
  return null;
}

function appendVaryToken(headers: Headers, token: string): void {
  const existing = headers.get("Vary");
  if (!existing) {
    headers.set("Vary", token);
    return;
  }
  const parts = existing.split(",").map((part) => part.trim().toLowerCase());
  if (!parts.includes(token.toLowerCase()) && !parts.includes("*")) {
    headers.set("Vary", `${existing}, ${token}`);
  }
}

export function handleCorsPreflight(request: Request, env: Env): Response {
  const rawOrigin = (request.headers.get("Origin") || "").trim();
  if (!rawOrigin) {
    return new Response(null, {
      status: 204,
      headers: {
        Allow: "GET,POST,PATCH,DELETE,OPTIONS",
        Vary: "Origin",
      },
    });
  }
  const allowedOrigin = resolveAllowedCorsOrigin(request, env);
  if (!allowedOrigin) {
    return new Response(null, {
      status: 403,
      headers: {
        "Cache-Control": "private, no-store",
        Vary: "Origin",
      },
    });
  }
  return new Response(null, {
    status: 204,
    headers: {
      "Access-Control-Allow-Origin": allowedOrigin,
      "Access-Control-Allow-Methods": "GET,POST,PATCH,DELETE,OPTIONS",
      "Access-Control-Allow-Headers": "Authorization,Content-Type,Idempotency-Key",
      "Access-Control-Expose-Headers": "Retry-After",
      "Access-Control-Max-Age": "600",
      Vary: "Origin",
    },
  });
}

function applyCorsHeaders(request: Request, env: Env, response: Response): Response {
  const rawOrigin = (request.headers.get("Origin") || "").trim();
  if (!rawOrigin) return response;
  const headers = new Headers(response.headers);
  appendVaryToken(headers, "Origin");
  const allowedOrigin = resolveAllowedCorsOrigin(request, env);
  if (allowedOrigin) {
    headers.set("Access-Control-Allow-Origin", allowedOrigin);
    headers.set("Access-Control-Expose-Headers", "Retry-After");
    headers.delete("Access-Control-Allow-Credentials");
  } else {
    headers.delete("Access-Control-Allow-Origin");
    headers.delete("Access-Control-Allow-Credentials");
  }
  return new Response(response.body, {
    status: response.status,
    statusText: response.statusText,
    headers,
  });
}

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

function normalizePreextractedTimestamp(raw: unknown): string | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const parsedMs = Date.parse(trimmed);
  if (!Number.isFinite(parsedMs)) return null;
  if (/^\d{4}-\d{2}-\d{2}/.test(trimmed)) return trimmed;
  return new Date(parsedMs).toISOString();
}

function normalizePreextractedBlocks(extracted: WebExtractResponse) {
  return (Array.isArray(extracted.blocks) ? extracted.blocks : [])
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
}

function hasReadablePreextractedTextBlocks(
  blocks: Array<{ block_type: string; plain_text: string }>
): boolean {
  return blocks.some(
    (b) =>
      !PREEXTRACTED_NON_TEXT_BLOCK_TYPES.has(b.block_type) &&
      /[\p{L}\p{N}]/u.test(b.plain_text || "")
  );
}

function buildPreextractedContentPayload(
  extracted: WebExtractResponse,
  normalizedBlocks: ReturnType<typeof normalizePreextractedBlocks>,
  accessState:
    | "public_full"
    | "authorized_full"
    | "paywall_preview"
    | "partial_extraction"
    | "fetch_failed",
  options: { includeCanonicalUrl?: boolean } = {}
): Record<string, unknown> {
  const canonicalUrl =
    options.includeCanonicalUrl && typeof extracted.canonical_url === "string"
      ? extracted.canonical_url.trim()
      : "";
  return {
    title: extracted.title || null,
    authors: Array.isArray(extracted.authors) ? extracted.authors : [],
    published_at: normalizePreextractedTimestamp(extracted.published_at),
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
    ...(canonicalUrl ? { canonical_url: canonicalUrl } : {}),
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
}

function buildPreextractedPayloadFromExtract(
  extracted: WebExtractResponse,
  options: { forceAuthorizedFullWhenReadable?: boolean } = {}
): Record<string, unknown> | null {
  const normalizedBlocks = normalizePreextractedBlocks(extracted);
  let accessState:
    | "public_full"
    | "authorized_full"
    | "paywall_preview"
    | "partial_extraction"
    | "fetch_failed" =
    extracted.access_state === "paywall_preview" || extracted.access_state === "paywall_direct"
      ? "paywall_preview"
      : extracted.access_state === "partial_extraction"
        ? "partial_extraction"
        : extracted.access_state === "fetch_failed"
          ? "fetch_failed"
          : "public_full";
  if (options.forceAuthorizedFullWhenReadable && normalizedBlocks.length > 0) {
    accessState = "authorized_full";
  }
  const isTerminalNonFullState =
    accessState === "paywall_preview" ||
    accessState === "partial_extraction" ||
    accessState === "fetch_failed";

  if (normalizedBlocks.length === 0 && !isTerminalNonFullState) {
    return null;
  }

  return buildPreextractedContentPayload(extracted, normalizedBlocks, accessState, {
    includeCanonicalUrl: true,
  });
}

function buildImportPreextractedContentPayload(
  extracted: WebExtractResponse
): Record<string, unknown> | null {
  const normalizedBlocks = normalizePreextractedBlocks(extracted);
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

  if (normalizedBlocks.length === 0 && !isTerminalNonFullState) {
    return null;
  }

  return buildPreextractedContentPayload(extracted, normalizedBlocks, accessState);
}

async function buildNonOkPreextractedPayload(
  extractResp: Response,
  mode: "sync_import" | "queue_import"
): Promise<Record<string, unknown> | null> {
  const errBody = (await extractResp.clone().json().catch(() => null)) as
    | {
        code?: string;
        status?: number;
        upstream_status?: number;
        fallback_reason?: string;
        message?: string;
      }
    | null;
  const code = typeof errBody?.code === "string" ? errBody.code : "";

  if (extractResp.status === 451 || code === "DOMAIN_BLOCKLISTED") {
    return {
      title: null,
      authors: [],
      published_at: null,
      detected_language: null,
      access_state: "paywall_preview",
      fallback_reason: "domain_blocklisted",
      word_count: 0,
      hero_image_url: null,
      extractor_provider: "domain_blocklist",
      blocks: [],
    };
  }

  if (extractResp.status === 422 || code === "UNSUPPORTED_CONTENT_TYPE") {
    return {
      title: null,
      authors: [],
      published_at: null,
      detected_language: null,
      access_state: "unsupported_format",
      fallback_reason: "unsupported_mime",
      word_count: 0,
      hero_image_url: null,
      extractor_provider: "edge_preextracted",
      blocks: [],
    };
  }

  if (extractResp.status === 502 && code === "UPSTREAM_HTTP_ERROR") {
    const upstreamStatus = Number(errBody?.upstream_status ?? errBody?.status ?? 0);
    if (upstreamStatus === 401 || upstreamStatus === 403) {
      return {
        title: null,
        authors: [],
        published_at: null,
        detected_language: null,
        access_state: "paywall_preview",
        fallback_reason: `http_${upstreamStatus}`,
        word_count: 0,
        hero_image_url: null,
        extractor_provider: "edge_preextracted",
        blocks: [],
      };
    }
    if (upstreamStatus === 429 || (upstreamStatus >= 500 && upstreamStatus <= 599)) {
      if (mode === "queue_import") {
        throw new RetryableIngestionError(
          `Transient upstream HTTP error (${upstreamStatus}) during Edge pre-extraction`,
          upstreamStatus
        );
      }
      return null;
    }
    if (upstreamStatus >= 400 && upstreamStatus <= 499) {
      return {
        title: null,
        authors: [],
        published_at: null,
        detected_language: null,
        access_state: "fetch_failed",
        fallback_reason: `http_${upstreamStatus}`,
        word_count: 0,
        hero_image_url: null,
        extractor_provider: "edge_preextracted",
        blocks: [],
      };
    }
  }

  if (
    mode === "queue_import" &&
    (extractResp.status === 429 || extractResp.status >= 500 || code === "URL_RESOLUTION_FAILED")
  ) {
    throw new RetryableIngestionError(
      `Transient Edge pre-extraction error (${extractResp.status}${code ? ` ${code}` : ""})`,
      extractResp.status
    );
  }

  return null;
}

function shouldPreextractImportJob(payload: ImportJobQueueMessage): boolean {
  const sourceType = (payload.sourceType || "").trim().toLowerCase();
  if (sourceType && sourceType !== "web") {
    return false;
  }
  const rawUrl = (payload.url || "").trim();
  if (!rawUrl) return false;
  try {
    const parsed = new URL(rawUrl);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
      return false;
    }
    const host = parsed.hostname.toLowerCase();
    if (YOUTUBE_HOSTS.has(host) || NON_WEB_MEDIA_EXT_RE.test(parsed.pathname)) {
      return false;
    }
    return true;
  } catch {
    return false;
  }
}

async function preextractImportJobWithEdgeSSOT(
  payload: ImportJobQueueMessage,
  env: Env,
  ctx?: ExecutionContext,
  batchMemo?: Map<string, Promise<Record<string, unknown> | null>>
): Promise<Record<string, unknown> | null> {
  if (!shouldPreextractImportJob(payload)) {
    return null;
  }
  const rawUrl = payload.url.trim();
  const cachedPromise = batchMemo?.get(rawUrl);
  if (cachedPromise) {
    return cachedPromise;
  }

  const runExtraction = async (): Promise<Record<string, unknown> | null> => {
    let timeoutHandle: ReturnType<typeof setTimeout> | undefined;
    try {
      const extractReq = new Request("https://internal.readerpod.local/v1/extract", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: rawUrl, context: "import" }),
      });
      let timedOut = false;
      const timeoutPromise = new Promise<null>((resolve) => {
        timeoutHandle = setTimeout(() => {
          timedOut = true;
          resolve(null);
        }, EDGE_QUEUE_IMPORT_PREEXTRACT_TIMEOUT_MS);
      });
      const extractResp = await Promise.race<Response | null>([
        handleWebExtract(extractReq, env, ctx, undefined, () => timedOut),
        timeoutPromise,
      ]);
      if (!extractResp) {
        throw new RetryableIngestionError("Edge pre-extraction timed out", 504);
      }
      if (extractResp.headers.get("X-Discover-Reading") === "withheld") {
        if (extractResp.status === 503) {
          throw new RetryableIngestionError(
            "Reading authority temporarily unavailable (503)",
            503
          );
        }
        return {
          title: null,
          authors: [],
          published_at: null,
          detected_language: null,
          access_state: "metadata_only",
          fallback_reason: "publication_withheld",
          word_count: 0,
          hero_image_url: null,
          extractor_provider: "publication_withheld",
          blocks: [],
        };
      }
      if (!extractResp.ok) {
        return await buildNonOkPreextractedPayload(extractResp, "queue_import");
      }
      const extracted = (await extractResp.json()) as WebExtractResponse;
      return buildImportPreextractedContentPayload(extracted);
    } catch (error) {
      if (error instanceof RetryableIngestionError) {
        throw error;
      }
      return null;
    } finally {
      if (timeoutHandle !== undefined) {
        clearTimeout(timeoutHandle);
      }
    }
  };

  const promise = runExtraction().then(
    (result) => {
      if (result === null) {
        batchMemo?.delete(rawUrl);
      }
      return result;
    },
    (error) => {
      batchMemo?.delete(rawUrl);
      throw error;
    }
  );
  batchMemo?.set(rawUrl, promise);
  return promise;
}

export const COLD_SUBSCRIBE_RSSHUB_TIMEOUT_MS = 8_000;

export interface HandleFeedSubscriptionAssistOptions {
  verifiedApiUserId?: string;
  workerSecret?: string;
  coldFetchTimeoutMs?: number;
  forwardToDjango?: (forwarded: Request) => Promise<Response>;
}

const COLD_SUBSCRIBE_TIMEOUT_SENTINEL = Symbol("cold_subscribe_rsshub_timeout");

async function raceWithBoundedDeadline<T>(
  promise: Promise<T>,
  timeoutMs: number
): Promise<T | typeof COLD_SUBSCRIBE_TIMEOUT_SENTINEL> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  // Swallow late rejections if the deadline fires first so no unhandled rejection escapes.
  void promise.then(() => undefined, () => undefined);
  const deadlinePromise = new Promise<typeof COLD_SUBSCRIBE_TIMEOUT_SENTINEL>((resolve) => {
    timer = setTimeout(() => resolve(COLD_SUBSCRIBE_TIMEOUT_SENTINEL), timeoutMs);
  });
  try {
    return await Promise.race([promise, deadlinePromise]);
  } finally {
    if (timer !== undefined) {
      clearTimeout(timer);
    }
  }
}

async function hasUsableStagedRssHubRawXml(
  bucket: R2Bucket | undefined,
  canonicalRssHubUrl: string
): Promise<boolean> {
  if (!bucket) return false;
  try {
    const rawKey = await buildRssHubRawCacheKey(canonicalRssHubUrl);
    const obj = await bucket.get(rawKey);
    if (!obj) return false;
    const fetchedAtRaw = obj.customMetadata?.fetched_at;
    if (fetchedAtRaw) {
      const fetchedMs = Date.parse(fetchedAtRaw);
      if (Number.isFinite(fetchedMs)) {
        const ageMs = Date.now() - fetchedMs;
        if (ageMs < -60_000 || ageMs > RSSHUB_FEED_STALE_TTL_MS) {
          await obj.body?.cancel().catch(() => {});
          return false;
        }
      }
    }
    const text = await obj.text();
    return text.trim().length > 0;
  } catch {
    return false;
  }
}

/**
 * Spec 011 FR-006 / T009: Edge-assisted bounded initial fetch for cold `rsshub://`
 * subscriptions on `POST /v1/feeds/subscriptions`:
 * 1) Direct HTTP(S) subscriptions pass straight through to Django with zero overhead.
 * 2) For `rsshub://` subscriptions, checks R2 (`feeds/rsshub-raw/v1/<sha256>.xml` and
 *    `feeds/rsshub-cache/v1/<sha256>.json`) first for <50ms hits with 0 container wakeups
 *    (synthesizing raw XML from the JSON SWR cache when only JSON is present).
 * 3) On cold miss, runs ONE bounded 8s container fetch (`COLD_SUBSCRIBE_RSSHUB_TIMEOUT_MS`)
 *    to stage both R2 keys before forwarding to Django.
 * 4) If the bounded fetch times out or fails (or RSSHub transport is unavailable), forwards
 *    immediately to Django (never hangs or 504s!) and dispatches an immediate `poll_feed`
 *    (or `poll_due_feeds` on pre-1A Django) job onto `RSS_QUEUE`, returning
 *    `initial_sync_status: "pending"`.
 */
export async function handleFeedSubscriptionPostWithRssHubAssist(
  request: Request,
  env: Env,
  ctx?: ExecutionContext,
  options: HandleFeedSubscriptionAssistOptions = {}
): Promise<Response> {
  const workerSecret = options.workerSecret ?? getConfiguredWorkerSecret(env);
  const forward =
    options.forwardToDjango ?? ((forwarded: Request) => fetchDjangoContainer(env, forwarded));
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

  const rawFeedUrl = typeof parsedBody?.feed_url === "string" ? parsedBody.feed_url.trim() : "";
  if (!rawFeedUrl || !isRssHubUrl(rawFeedUrl)) {
    return forward(
      buildContainerForwardRequest(request, {
        verifiedApiUserId: options.verifiedApiUserId,
        workerSecret,
        bodyOverride: rawBody,
      })
    );
  }

  const parsedRoute = parseSafeRssHubUrl(rawFeedUrl);
  if (!parsedRoute) {
    return forward(
      buildContainerForwardRequest(request, {
        verifiedApiUserId: options.verifiedApiUserId,
        workerSecret,
        bodyOverride: rawBody,
      })
    );
  }

  const coldTimeoutMs =
    typeof options.coldFetchTimeoutMs === "number" &&
    Number.isFinite(options.coldFetchTimeoutMs) &&
    options.coldFetchTimeoutMs >= 0
      ? options.coldFetchTimeoutMs
      : COLD_SUBSCRIBE_RSSHUB_TIMEOUT_MS;

  let cacheStatus: FeedCacheStatus = "MISS";
  let initialSyncMode: "cache_hit" | "staged" | "pending" = "pending";
  let coldFetchPending = false;

  // 1. Check R2 raw XML bridge and shared SWR preview cache in parallel (< 50ms, 0 container wakeups).
  const [hasRawXml, swrCache] = await Promise.all([
    hasUsableStagedRssHubRawXml(env.CONTENT_BUCKET, parsedRoute.canonicalUrl),
    readRssHubFeedCache(env, parsedRoute.canonicalUrl),
  ]);

  if (hasRawXml) {
    cacheStatus = swrCache?.freshness === "stale" ? "STALE" : "HIT";
    initialSyncMode = "cache_hit";
  } else if (swrCache) {
    // Shared SWR preview cache hit: synthesize valid RSS 2.0 XML into the Django raw bridge
    // so Django ingests initial entries immediately with ZERO RssHubContainer wakeups.
    const synthesizedXml = serializeCanonicalFeedToRssXml(
      swrCache.entry.document,
      parsedRoute.canonicalUrl
    );
    const stagedKey = await stageRssHubRawXmlInR2(
      env.CONTENT_BUCKET,
      parsedRoute.canonicalUrl,
      synthesizedXml,
      {
        contentType: "application/rss+xml; charset=utf-8",
        etag: swrCache.entry.etag,
        lastModified: swrCache.entry.last_modified,
      }
    ).catch(() => null);
    cacheStatus = swrCache.freshness === "fresh" ? "HIT" : "STALE";
    if (stagedKey) {
      initialSyncMode = "cache_hit";
    } else {
      // R2 staging write failed: fall back to pending RSS_QUEUE dispatch instead of silently dropping sync.
      coldFetchPending = true;
      initialSyncMode = "pending";
    }
  } else {
    // 2. Cold miss: bounded 8s interactive container fetch (respects interactive `sleepAfter`).
    const transport = resolveRssHubTransport(env);
    if (transport.kind !== "none" && coldTimeoutMs > 0) {
      const fetchPromise = fetchRawRssHubRoute(parsedRoute, env, {
        timeoutMs: coldTimeoutMs,
      });
      const raced = await raceWithBoundedDeadline(fetchPromise, coldTimeoutMs);
      if (raced === COLD_SUBSCRIBE_TIMEOUT_SENTINEL) {
        // Anchor the settling fetch promise in the Worker's IoContext so late abort/cleanup finishes cleanly.
        if (typeof ctx?.waitUntil === "function") {
          ctx.waitUntil(fetchPromise.then(() => undefined, () => undefined));
        }
        coldFetchPending = true;
        cacheStatus = "MISS";
        initialSyncMode = "pending";
      } else if (raced.ok) {
        const stagedKey = await stageRssHubRawXmlInR2(
          env.CONTENT_BUCKET,
          parsedRoute.canonicalUrl,
          raced.body,
          {
            contentType: raced.contentType,
            etag: raced.etag,
            lastModified: raced.lastModified,
          }
        ).catch(() => null);
        await parseAndWriteRssHubFeedCache(parsedRoute, raced, env).catch(() => null);
        cacheStatus = "MISS";
        if (stagedKey) {
          initialSyncMode = "staged";
        } else {
          coldFetchPending = true;
          initialSyncMode = "pending";
        }
      } else {
        coldFetchPending = true;
        cacheStatus = "MISS";
        initialSyncMode = "pending";
      }
    } else {
      coldFetchPending = true;
      cacheStatus = "MISS";
      initialSyncMode = "pending";
    }
  }

  const djangoResp = await forward(
    buildContainerForwardRequest(request, {
      verifiedApiUserId: options.verifiedApiUserId,
      workerSecret,
      bodyOverride: rawBody,
    })
  );

  if (!djangoResp.ok) {
    return djangoResp;
  }

  if (coldFetchPending) {
    // Fully consume `djangoResp.body` once to avoid leaking an unconsumed response stream in workerd.
    const rawRespText = await djangoResp.text();
    let djangoJson: Record<string, unknown> | null = null;
    try {
      const parsed = JSON.parse(rawRespText);
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        djangoJson = parsed as Record<string, unknown>;
      }
    } catch {
      djangoJson = null;
    }

    if (djangoJson) {
      const alreadyPolled = Boolean(djangoJson.last_polled_at);
      if (!alreadyPolled) {
        if (env.RSS_QUEUE) {
          const nowIso = new Date().toISOString();
          const bucketMinute = nowIso.slice(0, 16);
          const feedSourceId =
            typeof djangoJson.feed_source_id === "string" && djangoJson.feed_source_id.trim()
              ? djangoJson.feed_source_id.trim()
              : null;
          let queueMessage: RssPollQueueMessage;
          if (feedSourceId) {
            queueMessage = {
              kind: "poll_feed",
              feedId: feedSourceId,
              feedUrl: parsedRoute.canonicalUrl,
              triggeredAt: nowIso,
              idempotencyKey: `cold-sub-feed-${feedSourceId}-${bucketMinute}`,
            };
          } else {
            const routeHash = (await sha256Hex(parsedRoute.canonicalUrl.toLowerCase())).slice(0, 16);
            queueMessage = {
              kind: "poll_due_feeds",
              triggeredAt: nowIso,
              idempotencyKey: `cold-sub-due-${routeHash}-${bucketMinute}`,
            };
          }
          await env.RSS_QUEUE.send(queueMessage, { contentType: "json" }).catch(() => {});
        }
        const headers = new Headers(djangoResp.headers);
        headers.delete("content-length");
        headers.set("Content-Type", "application/json; charset=utf-8");
        headers.set(FEED_CACHE_STATUS_HEADER, cacheStatus);
        headers.set("X-ReaderPod-Initial-Sync", "pending");
        return new Response(
          JSON.stringify({
            ...djangoJson,
            initial_sync_status: "pending",
          }),
          {
            status: djangoResp.status,
            statusText: djangoResp.statusText,
            headers,
          }
        );
      }

      const headers = new Headers(djangoResp.headers);
      headers.delete("content-length");
      headers.set(FEED_CACHE_STATUS_HEADER, cacheStatus);
      headers.set("X-ReaderPod-Initial-Sync", "warm");
      return new Response(rawRespText, {
        status: djangoResp.status,
        statusText: djangoResp.statusText,
        headers,
      });
    }

    const headers = new Headers(djangoResp.headers);
    headers.delete("content-length");
    headers.set(FEED_CACHE_STATUS_HEADER, cacheStatus);
    headers.set("X-ReaderPod-Initial-Sync", initialSyncMode);
    return new Response(rawRespText, {
      status: djangoResp.status,
      statusText: djangoResp.statusText,
      headers,
    });
  }

  const headers = new Headers(djangoResp.headers);
  headers.set(FEED_CACHE_STATUS_HEADER, cacheStatus);
  headers.set("X-ReaderPod-Initial-Sync", initialSyncMode);
  return new Response(djangoResp.body, {
    status: djangoResp.status,
    statusText: djangoResp.statusText,
    headers,
  });
}

export const FEED_SUBSCRIPTION_REFRESH_PATH_RE =
  /^\/v1\/feeds\/subscriptions\/([^/]+)\/refresh$/i;

export function isProManualFeedRefreshEnabled(
  env: Pick<Env, "PRO_MANUAL_FEED_REFRESH_ENABLED">
): boolean {
  const raw = (env.PRO_MANUAL_FEED_REFRESH_ENABLED || "").trim().toLowerCase();
  return raw === "true" || raw === "1";
}

interface HandleFeedSubscriptionManualRefreshOptions {
  userId?: string;
  delegatedDjangoSubject?: string;
  workerSecret?: string;
  forwardToDjango?: (request: Request) => Promise<Response>;
  nowMs?: number;
}

interface DjangoFeedSubscriptionRow {
  id?: unknown;
  feed_url?: unknown;
  feed_source_id?: unknown;
}

/**
 * Spec 011 Phase 4 (FR-007 / T021): Pro single-source manual feed refresh with
 * shared per-source 15-minute cooldown in `UserQuotaLedgerDO` (`feed-refresh-gate:<feed_source_id>`).
 *
 * Fail-closed invariants:
 * - Gated behind ADR-0564 flag `pro_manual_feed_refresh_enabled` (`PRO_MANUAL_FEED_REFRESH_ENABLED`,
 *   safe default `false` -> 404 `FEATURE_DISABLED` with 0 DO/Django/queue calls).
 * - Requires verified Clerk/API user subject + active Pro/Plus/Trial entitlement
 *   (`402 TIER_REQUIRED` for Free, `503` if membership/DO check fails).
 * - Verifies caller owns `subscription_id` via Django `GET /v1/feeds/subscriptions` (`404` if not owned).
 * - Acquires atomic per-source cooldown in `feed-refresh-gate:<feed_source_id>` (`429 RATE_LIMITED` +
 *   `Retry-After` within cooldown, `503` on DO outage/missing binding, `0` queue messages).
 * - Enqueues `{ kind: "poll_feed", feedId, feedUrl, triggeredAt, idempotencyKey }` onto `RSS_QUEUE`
 *   (`503` if `RSS_QUEUE` unavailable) and returns `202 Accepted`.
 */
async function cancelResponseBodySafely(response: Response): Promise<void> {
  try {
    await response.body?.cancel();
  } catch {
    // Ignore stream cancellation errors on already-closed bodies.
  }
}

async function readJsonResponseSafely<T>(response: Response): Promise<T | null> {
  try {
    const raw = await response.text();
    return JSON.parse(raw) as T;
  } catch {
    return null;
  }
}

export async function handleFeedSubscriptionManualRefresh(
  request: Request,
  subscriptionId: string,
  env: Env,
  options: HandleFeedSubscriptionManualRefreshOptions = {}
): Promise<Response> {
  const privateHeaders = {
    "Cache-Control": "private, no-store",
    Vary: "Authorization",
  };

  const userId = options.userId?.trim();
  if (!userId) {
    return Response.json(
      {
        code: "sign_in_required",
        message: "Authentication is required to refresh a feed.",
      },
      { status: 401, headers: { ...privateHeaders, "WWW-Authenticate": "Bearer" } }
    );
  }

  if (!isProManualFeedRefreshEnabled(env)) {
    return Response.json(
      {
        code: "FEATURE_DISABLED",
        message: "Manual source refresh is currently disabled.",
      },
      { status: 404, headers: privateHeaders }
    );
  }

  const normalizedSubscriptionId = subscriptionId.trim();
  if (!normalizedSubscriptionId || !/^[A-Za-z0-9._-]{1,128}$/.test(normalizedSubscriptionId)) {
    return Response.json(
      {
        code: "NOT_FOUND",
        message: "Feed subscription not found.",
      },
      { status: 404, headers: privateHeaders }
    );
  }

  const explicitNowMs = options.nowMs;
  const fallbackNowMs = explicitNowMs ?? Date.now();

  // 1. Fail-closed active Pro/Plus/Trial entitlement verification.
  const userQuotaStub = resolveQuotaStub(env, `user:${userId}`);
  if (!userQuotaStub) {
    return quotaMembershipUnavailable(env);
  }

  let paidTier: PaidSubscriptionTier | null;
  try {
    paidTier = await resolveAuthoritativePaidTier({
      env,
      stub: userQuotaStub,
      userId,
      nowMs: explicitNowMs,
      allowShortNonProCache: false,
    });
  } catch {
    return quotaMembershipUnavailable(env);
  }

  let effectiveTier: "pro" | "plus" | "trial" | "free";
  if (paidTier === "pro" || paidTier === "plus") {
    effectiveTier = paidTier;
  } else {
    // Use EXISTING_TRIAL_STATUS_PATH so checking eligibility NEVER silently starts a new trial
    // for a Free user, while still honoring any existing active server-authoritative trial.
    let statusResp: Response;
    try {
      statusResp = await userQuotaStub.fetch(`https://quota-do.internal${EXISTING_TRIAL_STATUS_PATH}`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          paidTier: null,
          isAuthenticated: true,
          ...(explicitNowMs !== undefined ? { nowMs: explicitNowMs } : {}),
        }),
      });
    } catch {
      return quotaMembershipUnavailable(env);
    }
    if (!statusResp.ok) {
      await cancelResponseBodySafely(statusResp);
      return quotaMembershipUnavailable(env);
    }
    const snap = await readJsonResponseSafely<QuotaStatusResponse>(statusResp);
    if (!snap || typeof snap.trialActive !== "boolean") {
      return quotaMembershipUnavailable(env);
    }
    if (snap.trialActive) {
      effectiveTier = "trial";
    } else if (paidTier === null) {
      return quotaMembershipUnavailable(env);
    } else {
      effectiveTier = "free";
    }
  }

  if (effectiveTier === "free") {
    return Response.json(
      {
        code: "TIER_REQUIRED",
        message: "Manual source refresh requires an active ReaderPod Pro, Plus, or Trial plan.",
        required_tier: "pro",
        current_tier: "free",
        tier: "free",
      },
      {
        status: 402,
        headers: {
          ...privateHeaders,
          "X-ReaderPod-Tier": "free",
        },
      }
    );
  }

  // 2. Verify subscription ownership via Django (never trust client-supplied feed_source_id/feed_url).
  const workerSecret = options.workerSecret ?? getConfiguredWorkerSecret(env);
  const forward =
    options.forwardToDjango ?? ((forwarded: Request) => fetchDjangoContainer(env, forwarded));

  let subsResp: Response;
  try {
    subsResp = await forward(
      buildContainerForwardRequest(request, {
        method: "GET",
        pathname: "/v1/feeds/subscriptions",
        clearSearch: true,
        verifiedApiUserId: options.delegatedDjangoSubject,
        workerSecret,
      })
    );
  } catch (error) {
    if (isUpstreamTimeoutError(error)) {
      return Response.json(
        {
          code: "upstream_timeout",
          message: "Backend request timed out. Please try again.",
        },
        { status: 504, headers: privateHeaders }
      );
    }
    return Response.json(
      {
        code: "SERVICE_UNAVAILABLE",
        message: "Failed to verify feed subscription ownership.",
      },
      { status: 503, headers: privateHeaders }
    );
  }

  if (subsResp.status === 401 || subsResp.status === 403) {
    await cancelResponseBodySafely(subsResp);
    invalidateProductAdmissionCache(userId);
    return Response.json(
      {
        code: "sign_in_required",
        message: "Authentication is required to refresh a feed.",
      },
      { status: 401, headers: { ...privateHeaders, "WWW-Authenticate": "Bearer" } }
    );
  }

  if (!subsResp.ok) {
    await cancelResponseBodySafely(subsResp);
    return Response.json(
      {
        code: "SERVICE_UNAVAILABLE",
        message: "Unable to verify feed subscription ownership right now.",
      },
      { status: 503, headers: privateHeaders }
    );
  }

  const parsedSubs = await readJsonResponseSafely<unknown>(subsResp);
  const subscriptionsPayload =
    parsedSubs && typeof parsedSubs === "object" && !Array.isArray(parsedSubs)
      ? (parsedSubs as { subscriptions?: unknown })
      : null;

  if (!subscriptionsPayload || !Array.isArray(subscriptionsPayload.subscriptions)) {
    return Response.json(
      {
        code: "SERVICE_UNAVAILABLE",
        message: "Authoritative feed subscription payload was malformed.",
      },
      { status: 503, headers: privateHeaders }
    );
  }

  const targetIdLower = normalizedSubscriptionId.toLowerCase();
  const matched = (subscriptionsPayload.subscriptions as DjangoFeedSubscriptionRow[]).find(
    (row) => typeof row?.id === "string" && row.id.trim().toLowerCase() === targetIdLower
  );

  if (!matched || typeof matched.id !== "string") {
    return Response.json(
      {
        code: "NOT_FOUND",
        message: "Feed subscription not found.",
      },
      { status: 404, headers: privateHeaders }
    );
  }

  const matchedSubscriptionId = matched.id.trim();
  const feedSourceId =
    typeof matched.feed_source_id === "string" ? matched.feed_source_id.trim() : "";
  const feedUrl = typeof matched.feed_url === "string" ? matched.feed_url.trim() : "";

  if (!feedSourceId || !feedUrl) {
    return Response.json(
      {
        code: "SERVICE_UNAVAILABLE",
        message: "Canonical feed source metadata is unavailable for manual refresh.",
      },
      { status: 503, headers: privateHeaders }
    );
  }

  // 3. Fail closed if RSS_QUEUE is unbound BEFORE mutating the shared cooldown ledger.
  if (!env.RSS_QUEUE) {
    return Response.json(
      {
        code: "SERVICE_UNAVAILABLE",
        message: "Feed refresh queue is unavailable.",
      },
      { status: 503, headers: privateHeaders }
    );
  }

  // 4. Acquire atomic shared per-source cooldown via feed-scoped UserQuotaLedgerDO.
  // Omit `now_ms` in production so the single global DO owns wall-clock `Date.now()`.
  const feedGateStub = resolveFeedRefreshGateStub(env, feedSourceId);
  if (!feedGateStub) {
    return Response.json(
      {
        code: "SERVICE_UNAVAILABLE",
        message: "Manual refresh cooldown service is unavailable.",
      },
      { status: 503, headers: privateHeaders }
    );
  }

  const cooldownSeconds = resolveProManualFeedRefreshCooldownSeconds(env);
  let cooldownResp: Response;
  try {
    cooldownResp = await feedGateStub.fetch(
      `https://quota-do.internal${FEED_REFRESH_COOLDOWN_ACQUIRE_PATH}`,
      {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          feed_source_id: feedSourceId,
          user_id: userId,
          cooldown_seconds: cooldownSeconds,
          ...(explicitNowMs !== undefined ? { now_ms: explicitNowMs } : {}),
        }),
      }
    );
  } catch {
    return Response.json(
      {
        code: "SERVICE_UNAVAILABLE",
        message: "Manual refresh cooldown service is unavailable.",
      },
      { status: 503, headers: privateHeaders }
    );
  }

  if (cooldownResp.status === 429) {
    const denied = await readJsonResponseSafely<
      Partial<Extract<SourceRefreshCooldownAcquireResult, { allowed: false }>>
    >(cooldownResp);
    const retryAfterSeconds =
      typeof denied?.retry_after_seconds === "number" &&
      Number.isFinite(denied.retry_after_seconds) &&
      denied.retry_after_seconds > 0
        ? Math.min(cooldownSeconds, Math.max(1, Math.ceil(denied.retry_after_seconds)))
        : cooldownSeconds;
    const nextAllowedAt =
      typeof denied?.next_allowed_at === "string" && denied.next_allowed_at.trim()
        ? denied.next_allowed_at.trim()
        : new Date(fallbackNowMs + retryAfterSeconds * 1000).toISOString();
    return Response.json(
      {
        code: "RATE_LIMITED",
        message: "This source was refreshed recently. Please try again after the cooldown window.",
        retry_after_seconds: retryAfterSeconds,
        next_allowed_at: nextAllowedAt,
      },
      {
        status: 429,
        headers: {
          ...privateHeaders,
          "Retry-After": String(retryAfterSeconds),
        },
      }
    );
  }

  if (cooldownResp.status !== 200) {
    await cancelResponseBodySafely(cooldownResp);
    return Response.json(
      {
        code: "SERVICE_UNAVAILABLE",
        message: "Manual refresh cooldown service is unavailable.",
      },
      { status: 503, headers: privateHeaders }
    );
  }

  const acquired = await readJsonResponseSafely<
    Partial<Extract<SourceRefreshCooldownAcquireResult, { allowed: true }>>
  >(cooldownResp);

  if (!acquired || acquired.allowed !== true || typeof acquired.next_allowed_at !== "string") {
    return Response.json(
      {
        code: "SERVICE_UNAVAILABLE",
        message: "Manual refresh cooldown response was malformed.",
      },
      { status: 503, headers: privateHeaders }
    );
  }

  const authoritativeTriggeredAtMs =
    typeof acquired.triggered_at_ms === "number" &&
    Number.isFinite(acquired.triggered_at_ms) &&
    acquired.triggered_at_ms > 0
      ? Math.floor(acquired.triggered_at_ms)
      : fallbackNowMs;

  // 5. Enqueue single-source poll_feed job onto RSS_QUEUE and return 202 Accepted.
  // On transient queue send failure, roll back the acquired cooldown row atomically
  // via compare-and-delete so subscribers are not wedged for 15 minutes with 0 queued polls.
  const triggeredIso = new Date(authoritativeTriggeredAtMs).toISOString();
  const queueMessage: RssPollQueueMessage = {
    kind: "poll_feed",
    feedId: feedSourceId,
    feedUrl,
    triggeredAt: triggeredIso,
    idempotencyKey: `manual-refresh-${feedSourceId}-${Math.floor(authoritativeTriggeredAtMs / 1000)}`,
  };
  try {
    await env.RSS_QUEUE.send(queueMessage, { contentType: "json" });
  } catch {
    if (
      typeof acquired.triggered_at_ms === "number" &&
      Number.isFinite(acquired.triggered_at_ms) &&
      acquired.triggered_at_ms > 0
    ) {
      try {
        const releaseResp = await feedGateStub.fetch(
          `https://quota-do.internal${FEED_REFRESH_COOLDOWN_RELEASE_PATH}`,
          {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({
              feed_source_id: feedSourceId,
              user_id: userId,
              last_triggered_at_ms: Math.floor(acquired.triggered_at_ms),
            }),
          }
        );
        await cancelResponseBodySafely(releaseResp);
      } catch {
        // Best-effort rollback; always fail closed with 503 on queue failure.
      }
    }
    return Response.json(
      {
        code: "SERVICE_UNAVAILABLE",
        message: "Unable to queue manual feed refresh right now.",
      },
      { status: 503, headers: privateHeaders }
    );
  }

  return Response.json(
    {
      status: "queued",
      subscription_id: matchedSubscriptionId,
      feed_source_id: feedSourceId,
      next_allowed_at: acquired.next_allowed_at,
    },
    { status: 202, headers: privateHeaders }
  );
}

async function forwardDjangoWithTimeoutResponse(
  env: Env,
  forwarded: Request
): Promise<Response> {
  try {
    return await fetchDjangoContainer(env, forwarded);
  } catch (error) {
    if (isUpstreamTimeoutError(error)) {
      return Response.json(
        {
          error_code: "upstream_timeout",
          message: "Backend request timed out. Please try again.",
        },
        { status: 504, headers: { "Cache-Control": "private, no-store" } }
      );
    }
    throw error;
  }
}

async function verifyExtensionImportTokenBeforeEdgeWork(
  request: Request,
  env: Env,
  authHeader: string
): Promise<Response | null> {
  const verifyHeaders = new Headers({
    Authorization: authHeader,
    Accept: "application/json",
  });
  const reqId = request.headers.get("X-Request-Id");
  if (reqId) {
    verifyHeaders.set("X-Request-Id", reqId);
  }
  const verifyReq = new Request(new URL("/v1/extended/extensions/me", request.url), {
    method: "GET",
    headers: verifyHeaders,
  });

  const verifyResp = await forwardDjangoWithTimeoutResponse(env, verifyReq);
  if (verifyResp.status === 401) {
    await verifyResp.body?.cancel().catch(() => {});
    return Response.json(
      { error_code: "unauthorized", message: "Invalid or revoked extension token." },
      {
        status: 401,
        headers: {
          "Cache-Control": "private, no-store",
          "WWW-Authenticate": "Bearer",
          Vary: "Authorization",
        },
      }
    );
  }
  if (verifyResp.status === 403) {
    await verifyResp.body?.cancel().catch(() => {});
    return Response.json(
      { error_code: "forbidden", message: "Extension token is not authorized." },
      {
        status: 403,
        headers: {
          "Cache-Control": "private, no-store",
          Vary: "Authorization",
        },
      }
    );
  }
  if (!verifyResp.ok) {
    await verifyResp.body?.cancel().catch(() => {});
    const status = verifyResp.status === 504 ? 504 : 503;
    return Response.json(
      {
        error_code: status === 504 ? "upstream_timeout" : "auth_verification_unavailable",
        message: "Could not verify extension credentials.",
      },
      {
        status,
        headers: {
          "Cache-Control": "private, no-store",
          Vary: "Authorization",
        },
      }
    );
  }

  let payload: Record<string, unknown> | null = null;
  try {
    const parsed = await verifyResp.json();
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
      payload = parsed as Record<string, unknown>;
    }
  } catch {
    payload = null;
  }

  const tokenInfo =
    payload?.token_info &&
    typeof payload.token_info === "object" &&
    !Array.isArray(payload.token_info)
      ? (payload.token_info as Record<string, unknown>)
      : null;
  const scopes = Array.isArray(tokenInfo?.scopes) ? tokenInfo.scopes : [];
  if (!scopes.includes("import:write")) {
    return Response.json(
      {
        error_code: "insufficient_scope",
        message: "Extension token lacks required 'import:write' scope.",
      },
      {
        status: 403,
        headers: {
          "Cache-Control": "private, no-store",
          Vary: "Authorization",
        },
      }
    );
  }

  return null;
}

export async function handleExtensionImportWithEdgeSSOT(
  request: Request,
  env: Env,
  ctx?: ExecutionContext,
  rawBodyOverride?: string
): Promise<Response> {
  const authHeader = (request.headers.get("Authorization") || "").trim();
  if (!/^Bearer\s+\S{8,}$/i.test(authHeader)) {
    return Response.json(
      { error_code: "unauthorized", message: "Extension Bearer token is required." },
      {
        status: 401,
        headers: {
          "Cache-Control": "private, no-store",
          "WWW-Authenticate": "Bearer",
          Vary: "Authorization",
        },
      }
    );
  }

  const workerSecret = getConfiguredWorkerSecret(env);
  const rawBody = rawBodyOverride !== undefined ? rawBodyOverride : await request.text();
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
    return forwardDjangoWithTimeoutResponse(
      env,
      buildContainerForwardRequest(request, {
        workerSecret,
        bodyOverride: rawBody,
      })
    );
  }

  const callerIsTrustedWorker = hasValidWorkerSecret(request, env);
  if (!callerIsTrustedWorker) {
    delete parsedBody.pre_extracted;
    delete parsedBody.preextracted_content;
  }

  const rawUrl = typeof parsedBody.url === "string" ? parsedBody.url.trim() : "";
  const captureMode = typeof parsedBody.capture_mode === "string" ? parsedBody.capture_mode.trim() : "";
  const domHtml = typeof parsedBody.dom_html === "string" ? parsedBody.dom_html : "";
  const alreadyHasPreextracted = Boolean(parsedBody.pre_extracted || parsedBody.preextracted_content);
  let attachWorkerSecret = callerIsTrustedWorker && alreadyHasPreextracted;

  if (captureMode === "url_only" && "dom_html" in parsedBody) {
    delete parsedBody.dom_html;
  }

  if (captureMode === "authorized_dom" && domHtml && utf8ByteLength(domHtml) > MAX_EXTENSION_DOM_HTML_BYTES) {
    return Response.json(
      { error_code: "payload_too_large", message: "dom_html exceeds 2 MB UTF-8 limit." },
      { status: 413, headers: { "Cache-Control": "private, no-store", Vary: "Authorization" } }
    );
  }

  let isPublicHttpUrl = false;
  if (rawUrl) {
    try {
      const u = new URL(rawUrl);
      isPublicHttpUrl = u.protocol === "http:" || u.protocol === "https:";
    } catch {
      isPublicHttpUrl = false;
    }
  }

  const shouldExtractUrlOnly = isPublicHttpUrl && captureMode === "url_only" && !alreadyHasPreextracted;
  const shouldExtractAuthorizedDom =
    isPublicHttpUrl &&
    captureMode === "authorized_dom" &&
    domHtml.trim().length > 0 &&
    !alreadyHasPreextracted;

  if (shouldExtractUrlOnly || shouldExtractAuthorizedDom) {
    // ADR-0307 fail-closed gate: verify the extension Bearer token is active and holds
    // `import:write` scope BEFORE any Edge origin fetch, R2 read/write, or DOM parsing.
    if (!callerIsTrustedWorker) {
      const authFailure = await verifyExtensionImportTokenBeforeEdgeWork(request, env, authHeader);
      if (authFailure) {
        return authFailure;
      }
    }

    let timeoutHandle: ReturnType<typeof setTimeout> | undefined;
    try {
      const extractPayload = shouldExtractAuthorizedDom
        ? {
            url: rawUrl,
            html: domHtml,
            visibility_zone: "private",
            context: "import" as const,
          }
        : {
            url: rawUrl,
            context: "import" as const,
          };
      const extractReq = new Request("https://internal.readerpod.local/v1/extract", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(extractPayload),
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
        // Preserve caller's parsedBody.url intact so immediate /lookup and subsequent
        // authorized_dom upgrades match the exact same item without redirect/canonical
        // drift or duplicates; canonical_url is preserved inside pre_extracted metadata.
        const preExtracted = buildPreextractedPayloadFromExtract(extracted, {
          forceAuthorizedFullWhenReadable: shouldExtractAuthorizedDom,
        });
        if (preExtracted) {
          parsedBody.pre_extracted = preExtracted;
          attachWorkerSecret = true;
        }
      }
    } catch {
      // Non-fatal: fall through cleanly so Django handles fallback extraction
    } finally {
      if (timeoutHandle !== undefined) {
        clearTimeout(timeoutHandle);
      }
    }
  }

  return forwardDjangoWithTimeoutResponse(
    env,
    buildContainerForwardRequest(request, {
      workerSecret,
      attachWorkerSecret,
      bodyOverride: JSON.stringify(parsedBody),
    })
  );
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
  // Only a resolver observation made by this Worker can bind an import alias.
  if (!callerIsTrustedWorker && savedVia !== "authorized_web") delete parsedBody.original_url;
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
    const hasBearer = /^Bearer [^\s]+$/i.test(request.headers.get("Authorization") || "");
    if (!workerSecret && (verifiedApiUserId || hasBearer)) return withheldReading(null);
    let timeoutHandle: ReturnType<typeof setTimeout> | undefined;
    try {
      const extractReq = new Request("https://internal.readerpod.local/v1/extract", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ url: rawUrl, context: "import" }),
      });
      let fallbackStarted = false;
      const timeoutPromise = new Promise<null>((resolve) => {
        timeoutHandle = setTimeout(() => {
          fallbackStarted = true;
          resolve(null);
        }, EDGE_IMPORT_PREEXTRACT_TIMEOUT_MS);
      });
      // 文章首次收录成功后，禁止再次检查文章状态或回源。只有管理员明确撤回或更新才能改变已收录版本。
      let existingImport: Response | null = null;
      let pendingLookup = false;
      const stopBeforeOrigin = new Response(null, { status: 499 });
      const lookup = workerSecret && (verifiedApiUserId || hasBearer) ? async (target: string) => {
        if (fallbackStarted) return stopBeforeOrigin;
        pendingLookup = true;
        const candidate = target === rawUrl ? parsedBody : { ...parsedBody, url: target, original_url: parsedBody.original_url || rawUrl };
        try {
          const replay = await fetchDjangoContainer(
            env,
            buildContainerForwardRequest(request, {
              pathname: "/v1/library/imports/existing-readable",
              verifiedApiUserId,
              workerSecret,
              bodyOverride: JSON.stringify(candidate),
              existingReadableImport: true,
              attachWorkerSecret: true,
            })
          );
          if (fallbackStarted) return stopBeforeOrigin;
          if (replay.status === 200) {
            existingImport = replay;
            return replay;
          }
          const disposition = replay.headers.get("X-ReaderPod-Import-Lookup");
          // Only Django may attach a previously saved article to a new owner.
          if (replay.status === 404 && disposition === "stored") {
            Object.assign(parsedBody, candidate);
            attachWorkerSecret = target !== rawUrl;
            return stopBeforeOrigin;
          }
          if (replay.status === 404 && disposition === "miss" &&
              (await replay.json() as {code?: string}).code === "not_found") {
            pendingLookup = false;
            return fallbackStarted ? stopBeforeOrigin : null;
          }
        } catch {
          // An unavailable owner lookup cannot authorize a second extraction.
        }
        return withheldReading(null);
      } : undefined;
      const extractResp = await Promise.race<Response | null>([
        handleWebExtract(extractReq, env, ctx, lookup, () => fallbackStarted),
        timeoutPromise,
      ]);
      if (extractResp && extractResp === existingImport) return extractResp;

      if (!extractResp && (pendingLookup || env.DISCOVER_AUTOMATIC_READING === "true")) return withheldReading(null);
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
              attachWorkerSecret = true;
            }
          } catch {
            // Keep rawUrl if canonical_url is malformed
          }
        }

        const preextractedPayload = buildImportPreextractedContentPayload(extracted);
        if (preextractedPayload) {
          parsedBody.preextracted_content = preextractedPayload;
          attachWorkerSecret = true;
        }
      } else if (extractResp && !extractResp.ok) {
        const nonOkPayload = await buildNonOkPreextractedPayload(extractResp, "sync_import");
        if (nonOkPayload) {
          parsedBody.preextracted_content = nonOkPayload;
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

interface AuthoritativeLibraryItemPayload {
  id?: string;
  saved_via?: string;
  article?: {
    id?: string;
    source_type?: string;
    canonical_url?: string;
    access_state?: string;
  };
}

export async function handleLibraryItemReextract(
  request: Request,
  itemId: string,
  env: Env,
  ctx?: ExecutionContext,
  verifiedApiUserId?: string
): Promise<Response> {
  const privateHeaders = {
    "Cache-Control": "private, no-store",
    Vary: "Authorization",
  };
  const hasBearer = /^Bearer\s+[^\s]+$/i.test(request.headers.get("Authorization") || "");
  if (!verifiedApiUserId && !hasBearer) {
    return Response.json(
      { code: "sign_in_required", message: "Authentication is required to re-extract an article." },
      { status: 401, headers: { ...privateHeaders, "WWW-Authenticate": "Bearer" } }
    );
  }

  const workerSecret = getConfiguredWorkerSecret(env);
  if (!workerSecret) {
    return Response.json(
      { code: "reextract_unavailable", message: "Re-extraction service is not configured." },
      { status: 503, headers: privateHeaders }
    );
  }

  // Step A: Authoritative ownership & metadata lookup via Django (never trust client body/url).
  let itemResp: Response;
  try {
    itemResp = await fetchDjangoContainer(
      env,
      buildContainerForwardRequest(request, {
        method: "GET",
        pathname: `/v1/library/items/${itemId}`,
        clearSearch: true,
        verifiedApiUserId,
        workerSecret,
      })
    );
  } catch (error) {
    if (isUpstreamTimeoutError(error)) {
      return Response.json(
        { code: "upstream_timeout", message: "Backend request timed out. Please try again." },
        { status: 504, headers: privateHeaders }
      );
    }
    return Response.json(
      { code: "reextract_failed", message: "Failed to verify library item before re-extraction." },
      { status: 502, headers: privateHeaders }
    );
  }

  if (itemResp.status !== 200) {
    return itemResp;
  }

  let itemData: AuthoritativeLibraryItemPayload | null = null;
  try {
    const candidate = await itemResp.json();
    if (candidate && typeof candidate === "object" && !Array.isArray(candidate)) {
      itemData = candidate as AuthoritativeLibraryItemPayload;
    }
  } catch {
    itemData = null;
  }

  const article = itemData?.article;
  if (!article || typeof article !== "object") {
    return Response.json(
      { code: "reextract_failed", message: "Authoritative library item metadata was malformed." },
      { status: 502, headers: privateHeaders }
    );
  }

  const savedVia = typeof itemData?.saved_via === "string" ? itemData.saved_via.trim().toLowerCase() : "";
  const sourceType = typeof article.source_type === "string" ? article.source_type.trim().toLowerCase() : "";
  const existingAccessState =
    typeof article.access_state === "string" ? article.access_state.trim().toLowerCase() : "";
  const canonicalUrl =
    typeof article.canonical_url === "string" ? article.canonical_url.trim() : "";

  let parsedCanonicalUrl: URL | null = null;
  if (canonicalUrl) {
    try {
      parsedCanonicalUrl = new URL(canonicalUrl);
    } catch {
      parsedCanonicalUrl = null;
    }
  }

  const isEligible =
    savedVia !== "file_import" &&
    savedVia !== "authorized_web" &&
    existingAccessState !== "authorized_full" &&
    (sourceType === "web" || sourceType === "x_post") &&
    parsedCanonicalUrl !== null &&
    (parsedCanonicalUrl.protocol === "http:" || parsedCanonicalUrl.protocol === "https:") &&
    !isPrivateOrBlockedHost(parsedCanonicalUrl.hostname);

  if (!isEligible || !parsedCanonicalUrl) {
    return Response.json(
      {
        code: "reextract_not_eligible",
        message: "This library item is not eligible for public web re-extraction.",
      },
      { status: 422, headers: privateHeaders }
    );
  }

  if (existingAccessState === "paywall_preview") {
    return Response.json(
      {
        code: "reextract_withheld",
        message: "This article is already classified as paywalled and cannot be overwritten via public re-extraction.",
      },
      { status: 422, headers: privateHeaders }
    );
  }

  if (discoverOwnerPaywallHeld(parsedCanonicalUrl.hostname)) {
    return Response.json(
      {
        code: "reextract_withheld",
        message: "This publication is excluded from public re-extraction.",
      },
      { status: 422, headers: privateHeaders }
    );
  }

  // Django is the edition authority. An accepted edition is returned as-is;
  // only the explicit first-capture decision authorizes publisher acquisition.
  let admission: Response;
  try {
    admission = await fetchDjangoContainer(env, buildContainerForwardRequest(request, {
      method: "POST",
      pathname: `/v1/library/items/${itemId}/reextract`,
      verifiedApiUserId,
      workerSecret,
      attachWorkerSecret: true,
      manualReextract: true,
      bodyOverride: "{}",
    }));
  } catch (error) {
    return Response.json(
      { code: "reextract_failed", message: "Could not verify the stored article edition." },
      { status: isUpstreamTimeoutError(error) ? 504 : 502, headers: privateHeaders }
    );
  }
  if (admission.status === 200) {
    // Preserve the existing stored Discover publication/administrative rights
    // check even on reuse. Never return its body or permit origin acquisition.
    const rights = await handleWebExtract(new Request("https://internal.readerpod.local/v1/extract", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ url: canonicalUrl, context: "manual_reextract" }),
    }), env, ctx, undefined, undefined, true);
    if (rights.status === 200 || rights.status === 204) return admission;
    if (rights.status === 451 || (rights.headers.get("X-Discover-Reading") === "withheld" && rights.status !== 503)) {
      return Response.json({ code: "reextract_withheld", message: "This article is withheld or excluded from public re-extraction." }, { status: 422, headers: privateHeaders });
    }
    return Response.json({ code: "reextract_failed", message: "Reading authority is temporarily unavailable; please retry." }, { status: 503, headers: privateHeaders });
  }
  if (admission.status !== 422) return admission;
  let firstCaptureRequired = false;
  try {
    const decision = await admission.clone().json() as { code?: unknown };
    firstCaptureRequired = decision?.code === "reextract_first_capture_required";
  } catch { /* An unreadable decision is never permission to fetch origin. */ }
  if (!firstCaptureRequired) return admission;

  // Step B: First permitted capture uses the existing bounded extraction path.
  let extractResp: Response | null = null;
  let timeoutHandle: ReturnType<typeof setTimeout> | undefined;
  let timedOut = false;
  try {
    const extractReq = new Request("https://internal.readerpod.local/v1/extract", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        url: canonicalUrl,
        force_refresh: true,
        context: "manual_reextract",
      }),
    });
    const timeoutPromise = new Promise<null>((resolve) => {
      timeoutHandle = setTimeout(() => {
        timedOut = true;
        resolve(null);
      }, EDGE_MANUAL_REEXTRACT_TIMEOUT_MS);
    });
    extractResp = await Promise.race<Response | null>([
      handleWebExtract(extractReq, env, ctx, undefined, () => timedOut),
      timeoutPromise,
    ]);
  } catch {
    extractResp = null;
  } finally {
    if (timeoutHandle !== undefined) {
      clearTimeout(timeoutHandle);
    }
  }

  if (!extractResp) {
    return Response.json(
      { code: "reextract_failed", message: "Article re-extraction timed out or failed." },
      { status: 502, headers: privateHeaders }
    );
  }

  if (extractResp.headers.get("X-Discover-Reading") === "withheld") {
    if (extractResp.status === 503) {
      return Response.json(
        {
          code: "reextract_failed",
          message: "Reading authority is temporarily unavailable; please retry.",
        },
        { status: 503, headers: privateHeaders }
      );
    }
    return Response.json(
      {
        code: "reextract_withheld",
        message: "This article is withheld or excluded from public re-extraction.",
      },
      { status: 422, headers: privateHeaders }
    );
  }

  if (extractResp.status === 451) {
    return Response.json(
      {
        code: "reextract_withheld",
        message: "This article is withheld or excluded from public re-extraction.",
      },
      { status: 422, headers: privateHeaders }
    );
  }

  if (!extractResp.ok) {
    return Response.json(
      { code: "reextract_failed", message: "Upstream article extraction failed." },
      { status: 502, headers: privateHeaders }
    );
  }

  let extracted: WebExtractResponse;
  try {
    extracted = (await extractResp.json()) as WebExtractResponse;
  } catch {
    return Response.json(
      { code: "reextract_failed", message: "Upstream article extraction returned invalid JSON." },
      { status: 502, headers: privateHeaders }
    );
  }

  const extractedCanonicalRaw =
    typeof extracted.canonical_url === "string" ? extracted.canonical_url.trim() : "";
  if (extractedCanonicalRaw) {
    let parsedExtractedCanonical: URL | null = null;
    try {
      parsedExtractedCanonical = new URL(extractedCanonicalRaw);
    } catch {
      parsedExtractedCanonical = null;
    }
    if (
      parsedExtractedCanonical === null ||
      (parsedExtractedCanonical.protocol !== "http:" &&
        parsedExtractedCanonical.protocol !== "https:") ||
      isPrivateOrBlockedHost(parsedExtractedCanonical.hostname)
    ) {
      return Response.json(
        {
          code: "reextract_not_eligible",
          message: "Re-extracted target resolved to an invalid or restricted URL.",
        },
        { status: 422, headers: privateHeaders }
      );
    }
    const resolvedPolicy = evaluatePaywallPolicy(parsedExtractedCanonical.hostname, env);
    if (
      discoverOwnerPaywallUrl(parsedExtractedCanonical.toString()) ||
      resolvedPolicy.decision === "blocklisted"
    ) {
      return Response.json(
        {
          code: "reextract_withheld",
          message: "This publication is excluded from public re-extraction.",
        },
        { status: 422, headers: privateHeaders }
      );
    }
  }

  if (
    extracted.access_state === "paywall_preview" ||
    extracted.access_state === "paywall_direct" ||
    extracted.paywall_policy === "allowlist_handoff" ||
    extracted.paywall_policy === "domain_blocklisted"
  ) {
    return Response.json(
      {
        code: "reextract_withheld",
        message: "This article is paywalled or restricted and cannot be overwritten via re-extraction.",
      },
      { status: 422, headers: privateHeaders }
    );
  }

  const normalizedBlocks = normalizePreextractedBlocks(extracted);
  const hasEmptyMarkdownBody =
    extracted.content_format === "markdown_v1" &&
    !(typeof extracted.markdown_body === "string" && extracted.markdown_body.trim().length > 0);

  if (
    extracted.access_state !== "public_full" ||
    hasEmptyMarkdownBody ||
    !hasReadablePreextractedTextBlocks(normalizedBlocks)
  ) {
    return Response.json(
      {
        code: "reextract_failed",
        message: "Re-extraction did not produce readable public article content.",
      },
      { status: 502, headers: privateHeaders }
    );
  }

  const preextractedContent = buildPreextractedContentPayload(
    extracted,
    normalizedBlocks,
    "public_full",
    { includeCanonicalUrl: true }
  );

  // Step C: Forward trusted re-extracted payload to Django for atomic R2 + PostgreSQL persistence.
  try {
    return await fetchDjangoContainer(
      env,
      buildContainerForwardRequest(request, {
        method: "POST",
        pathname: `/v1/library/items/${itemId}/reextract`,
        verifiedApiUserId,
        workerSecret,
        attachWorkerSecret: true,
        manualReextract: true,
        bodyOverride: JSON.stringify({ preextracted_content: preextractedContent }),
      })
    );
  } catch (error) {
    if (isUpstreamTimeoutError(error)) {
      return Response.json(
        { code: "upstream_timeout", message: "Backend request timed out. Please try again." },
        { status: 504, headers: privateHeaders }
      );
    }
    return Response.json(
      { code: "reextract_failed", message: "Failed to persist re-extracted article content." },
      { status: 502, headers: privateHeaders }
    );
  }
}

export function checkEdgeRateLimit(
  request: Request,
  env: Env,
  routeGroup:
    | "extract"
    | "translation"
    | "coreader"
    | "tts"
    | "stt"
    | "entities"
    | "classify"
    | "integrations"
    | "authors"
    | "publishers"
    | "feeds"
    | "media"
    | "hn"
    | "folio_memory"
    | "mcp"
    | "extensions",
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
const MAX_TRANSLATION_BLOCKS_PER_REQUEST = 64;
const SINGLE_CALL_MAX_BLOCKS = 6;
const SINGLE_CALL_MAX_CHARS = 3200;
const FIRST_CHUNK_MAX_BLOCKS = 4;
const FIRST_CHUNK_MAX_CHARS = 1600;
const REMAINING_CHUNK_MAX_BLOCKS = 8;
const REMAINING_CHUNK_MAX_CHARS = 3600;
const TRANSLATION_MAX_CONCURRENT_CHUNKS = 3;
const TRANSLATION_MAX_CHUNK_STALL_RETRIES = 1;

type WatchdogNextResult<T> =
  | { stalled: true }
  | { stalled: false; done: true }
  | { stalled: false; done: false; value: T };

function nextElementWithStallTimeout<T>(
  iterator: AsyncIterator<T>,
  timeoutMs: number,
  onStall: () => void,
  parentAbortSignal?: AbortSignal
): Promise<WatchdogNextResult<T>> {
  return new Promise<WatchdogNextResult<T>>((resolve, reject) => {
    if (parentAbortSignal?.aborted) {
      reject(parentAbortSignal.reason ?? new Error("Translation stream aborted"));
      return;
    }

    let settled = false;
    const cleanup = () => {
      clearTimeout(timer);
      parentAbortSignal?.removeEventListener("abort", onParentAbort);
    };

    const onParentAbort = () => {
      if (settled) return;
      settled = true;
      cleanup();
      reject(parentAbortSignal?.reason ?? new Error("Translation stream aborted"));
    };

    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      cleanup();
      onStall();
      resolve({ stalled: true });
    }, timeoutMs);

    parentAbortSignal?.addEventListener("abort", onParentAbort, { once: true });

    try {
      iterator.next().then(
        (res) => {
          if (settled) return;
          settled = true;
          cleanup();
          if (res.done) {
            resolve({ stalled: false, done: true });
          } else {
            resolve({ stalled: false, done: false, value: res.value });
          }
        },
        (err) => {
          if (settled) return;
          settled = true;
          cleanup();
          reject(err);
        }
      );
    } catch (err) {
      if (settled) return;
      settled = true;
      cleanup();
      reject(err);
    }
  });
}

interface TranslationBlockInput {
  locator_id: string;
  text: string;
}

const inFlightBlockTranslations = new IsolateDeferredCoordinator<string>(
  90_000
);

export function resetInFlightTranslationsForTests(): void {
  inFlightBlockTranslations.clear();
}

function translationModelId(env: Pick<Env, "AI_GATEWAY_MODEL">): string {
  return normalizeAIGatewayModelId(env.AI_GATEWAY_MODEL);
}

function canUseLegacyTranslationV1Cache(env: Pick<Env, "AI_GATEWAY_MODEL">): boolean {
  return translationModelId(env) === normalizeAIGatewayModelId();
}

function stripFencedCodeBlocksForQualityCheck(text: string): string {
  if (!text.includes("```") && !text.includes("~~~")) return text;
  const lines = text.split("\n");
  const out: string[] = [];
  let i = 0;
  while (i < lines.length) {
    const openMatch = lines[i].match(/^[ \t]*(`{3,}|~{3,})/);
    if (openMatch) {
      const fenceChar = openMatch[1][0];
      const fenceLen = openMatch[1].length;
      let closeIdx = -1;
      for (let j = i + 1; j < lines.length; j += 1) {
        const trimmed = lines[j].trim();
        if (trimmed.length >= fenceLen && [...trimmed].every((ch) => ch === fenceChar)) {
          closeIdx = j;
          break;
        }
      }
      if (closeIdx !== -1) {
        out.push(" ");
        i = closeIdx + 1;
        continue;
      }
    }
    out.push(lines[i]);
    i += 1;
  }
  return out.join("\n");
}

function stripInlineCodeSpansForQualityCheck(text: string): string {
  if (!text.includes("`")) return text;
  let out = "";
  let i = 0;
  while (i < text.length) {
    if (text[i] === "\\" && text[i + 1] === "`") {
      out += text.slice(i, i + 2);
      i += 2;
      continue;
    }
    if (text[i] === "`") {
      let openEnd = i;
      while (openEnd < text.length && text[openEnd] === "`") {
        openEnd += 1;
      }
      const openLen = openEnd - i;
      let j = openEnd;
      let closeEnd = -1;
      while (j < text.length && text[j] !== "\n") {
        if (text[j] === "`") {
          let runEnd = j;
          while (runEnd < text.length && text[runEnd] === "`") {
            runEnd += 1;
          }
          if (runEnd - j === openLen && j > openEnd) {
            closeEnd = runEnd;
            break;
          }
          j = runEnd;
          continue;
        }
        j += 1;
      }
      if (closeEnd !== -1) {
        out += " ";
        i = closeEnd;
        continue;
      }
      out += text.slice(i, openEnd);
      i = openEnd;
      continue;
    }
    out += text[i];
    i += 1;
  }
  return out;
}

function stripNonProseForQualityCheck(text: string): string {
  // Remove fenced code blocks and inline code spans so code delimiters/identifiers do not distort checks.
  const withoutCode = stripInlineCodeSpansForQualityCheck(
    stripFencedCodeBlocksForQualityCheck(text)
  );
  // Unwrap Markdown links `[label](url)` -> `[label]` (handling balanced parentheses in URLs).
  let unwrapped = "";
  let i = 0;
  while (i < withoutCode.length) {
    if (withoutCode[i] === "]" && withoutCode[i + 1] === "(") {
      let j = i + 2;
      let depth = 1;
      while (j < withoutCode.length && depth > 0 && withoutCode[j] !== "\n") {
        if (withoutCode[j] === "\\") {
          j += 2;
          continue;
        }
        if (withoutCode[j] === "(") depth += 1;
        else if (withoutCode[j] === ")") depth -= 1;
        j += 1;
      }
      if (depth === 0) {
        unwrapped += "]";
        i = j;
        continue;
      }
    }
    unwrapped += withoutCode[i];
    i += 1;
  }
  // Iteratively unwrap innermost balanced `[...]` spans (including nested brackets in link labels)
  // while leaving genuinely dangling `[` intact for truncation detection.
  let withoutBracketWrappers = unwrapped;
  for (let pass = 0; pass < 4; pass += 1) {
    const next = withoutBracketWrappers.replace(/\[([^\[\]\n]*)\]/g, "$1");
    if (next === withoutBracketWrappers) break;
    withoutBracketWrappers = next;
  }
  return withoutBracketWrappers
    // Stop bare-URL matching before CJK/fullwidth punctuation & closing quotes so `（https://...）` keeps `）`.
    .replace(/(?:https?:\/\/|mailto:)[^\s)>\]\u3000-\u303f\uff00-\uffef“”‘’]+/gi, " ")
    .replace(/^\s*\|[\s:|-]+\|\s*$/gm, " ")
    .replace(/\|/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}

const TRAILING_DANGLING_OPENERS = new Set(["《", "【", "「", "『", "（", "“", "["]);

const STRICT_CJK_BRACKET_PAIRS: ReadonlyArray<readonly [string, string]> = [
  ["《", "》"],
  ["【", "】"],
  ["「", "」"],
  ["『", "』"],
];

function countSingleChar(text: string, target: string): number {
  let count = 0;
  for (const ch of text) {
    if (ch === target) count += 1;
  }
  return count;
}

function isBracketPairBalanced(text: string, open: string, close: string): boolean {
  let depth = 0;
  for (const ch of text) {
    if (ch === open) {
      depth += 1;
    } else if (ch === close) {
      depth -= 1;
      if (depth < 0) return false;
    }
  }
  return depth === 0;
}

function hasUnclosedOpenDelimiter(text: string, open: string, close: string): boolean {
  let depth = 0;
  for (const ch of text) {
    if (ch === open) {
      depth += 1;
    } else if (ch === close) {
      if (depth > 0) depth -= 1;
    }
  }
  return depth > 0;
}

function hasUnclosedLeadingQuote(text: string): boolean {
  if (!text) return false;
  if (text.startsWith("“")) {
    return countSingleChar(text, "“") > countSingleChar(text, "”");
  }
  if (text.startsWith('"')) {
    return countSingleChar(text, '"') % 2 === 1;
  }
  if (text.startsWith("‘")) {
    const withoutContractions = text.replace(/[A-Za-z]’[A-Za-z]/g, "");
    return countSingleChar(withoutContractions, "‘") > countSingleChar(withoutContractions, "’");
  }
  return false;
}

function hasValidTranslationDelimiters(srcProse: string, dstProse: string): boolean {
  if (!dstProse) return true;

  // 1. Reject dangling opening delimiters at the end of translated prose unless source ends the same way
  const dstLast = dstProse[dstProse.length - 1];
  const srcLast = srcProse.length > 0 ? srcProse[srcProse.length - 1] : "";
  if (TRAILING_DANGLING_OPENERS.has(dstLast) && srcLast !== dstLast) {
    // In German/Czech/Slovak typography `„...“`, U+201C (`“`) is the closing quote paired with `„`.
    if (!(dstLast === "“" && dstProse.includes("„"))) {
      return false;
    }
  }

  // 2. Reject unbalanced strict CJK bracket pairs (`《》`, `【】`, `「」`, `『』`) when source is balanced
  const srcHasMultiParaQuote = hasUnclosedLeadingQuote(srcProse);
  for (const [open, close] of STRICT_CJK_BRACKET_PAIRS) {
    if (!isBracketPairBalanced(srcProse, open, close)) continue;
    if (!isBracketPairBalanced(dstProse, open, close)) {
      // Allow legitimate multi-paragraph quoted speech translated into a single leading `「` (ja / zh-Hant)
      if (
        open === "「" &&
        srcHasMultiParaQuote &&
        dstProse.startsWith("「") &&
        countSingleChar(dstProse, "「") === 1 &&
        countSingleChar(dstProse, "」") === 0
      ) {
        continue;
      }
      return false;
    }
  }

  // 3. Reject unclosed full-width parenthesis `（` without matching `）` when source parens are not unclosed
  //    (ignores extra `）` from numbered list markers like `1）` / `一）`)
  const srcHasUnclosedParen =
    hasUnclosedOpenDelimiter(srcProse, "（", "）") ||
    hasUnclosedOpenDelimiter(srcProse, "(", ")");
  if (!srcHasUnclosedParen && hasUnclosedOpenDelimiter(dstProse, "（", "）")) {
    return false;
  }

  return true;
}

export function isTranslationQualityValid(
  sourceText: string,
  translatedText: string,
  targetLang: string
): boolean {
  const src = sourceText.trim();
  const dst = translatedText.trim();
  if (!dst) return false;

  const srcProse = stripNonProseForQualityCheck(src);
  const dstProse = stripNonProseForQualityCheck(dst);
  const latinCount = (srcProse.match(/[A-Za-z]/g) || []).length;
  // 1. Target script check (prevent returning untranslated English when translating to CJK/JA/KO)
  if (latinCount >= 12) {
    if (targetLang.startsWith("zh")) {
      const hanCount = (dstProse.match(/[\u4e00-\u9fff]/g) || []).length;
      if (hanCount < 2) return false;
    } else if (targetLang === "ja") {
      const jpCount = (dstProse.match(/[\u3040-\u30ff\u4e00-\u9fff]/g) || []).length;
      if (jpCount < 2) return false;
    } else if (targetLang === "ko") {
      const koCount = (dstProse.match(/[\uac00-\ud7af]/g) || []).length;
      if (koCount < 2) return false;
    }
  }

  // 2. Anti-summarization & anti-bloat length ratio check for non-trivial prose paragraphs
  if (srcProse.length >= 120) {
    const ratio = dstProse.length / srcProse.length;
    if (targetLang.startsWith("zh") || targetLang === "ja" || targetLang === "ko") {
      // English -> CJK typically compresses to ~0.25x-0.55x chars; reject <0.12x (summarized/omitted) or >1.4x (hallucinated bloat)
      if (ratio < 0.12 || ratio > 1.4) return false;
    } else {
      if (ratio < 0.25 || ratio > 2.5) return false;
    }
  }

  // 3. Truncation & CJK bracket-integrity check (reject mid-word/unclosed delimiter truncation)
  if (!hasValidTranslationDelimiters(srcProse, dstProse)) {
    return false;
  }

  return true;
}

async function computeTranslationContextDigest(
  articleTitle?: string,
  articleContext?: string
): Promise<string> {
  const titleNorm = normalizeCacheText(articleTitle || "");
  const contextNorm = normalizeCacheText((articleContext || "").slice(0, 2000));
  return titleNorm || contextNorm
    ? (await sha256Hex(`${titleNorm}\n${contextNorm}`)).slice(0, 16)
    : "none";
}

export async function computeTranslationCacheKeys(params: {
  targetLang: string;
  text: string;
  contentFormat?: TranslationContentFormat;
  articleTitle?: string;
  articleContext?: string;
  contextDigest?: string;
  promptVersion?: string;
  model?: string;
}): Promise<{ v2Key: string; v1Key: string; contextDigest: string }> {
  const contentFormat: TranslationContentFormat =
    params.contentFormat === "markdown_v1" ? "markdown_v1" : "plain";
  const promptVersion = params.promptVersion || TRANSLATION_PROMPT_VERSION;
  const model = params.model || normalizeAIGatewayModelId();
  const normalizedText = normalizeCacheText(params.text);
  const contextDigest =
    params.contextDigest !== undefined
      ? params.contextDigest
      : await computeTranslationContextDigest(params.articleTitle, params.articleContext);

  const v2Hash = await sha256Hex(
    `${contentFormat}|${promptVersion}|${model}|${params.targetLang}|none|${normalizedText}`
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

  void contentFormat;
  return { ok: true, text: effectiveText };
}

async function lookupTranslationCacheWithFallback(params: {
  bucket: R2Bucket;
  ctx?: Pick<ExecutionContext, "waitUntil">;
  block: TranslationBlockInput;
  targetLang: string;
  contentFormat: TranslationContentFormat;
  v2Key: string;
  v1Key: string;
  allowV1Fallback: boolean;
}): Promise<string | null> {
  const { bucket, ctx, block, targetLang, contentFormat, v2Key, v1Key, allowV1Fallback } = params;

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

  // 2. Read-only v1 fallback (only for the legacy Gemini model and only when legacy plain text
  //    can plausibly satisfy the request — skip guaranteed-miss v1 GETs for Markdown-formatted blocks)
  if (!allowV1Fallback) return null;
  if (contentFormat === "markdown_v1" && hasMarkdownTranslationSyntax(block.text)) {
    return null;
  }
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

export function partitionTranslationChunks(
  blocks: TranslationBlockInput[]
): TranslationBlockInput[][] {
  if (blocks.length === 0) return [];
  const totalChars = blocks.reduce((acc, b) => acc + b.text.length, 0);
  if (blocks.length <= SINGLE_CALL_MAX_BLOCKS && totalChars <= SINGLE_CALL_MAX_CHARS) {
    return [blocks];
  }

  const chunks: TranslationBlockInput[][] = [];
  let current: TranslationBlockInput[] = [];
  let currentChars = 0;

  for (const block of blocks) {
    const isFirstChunk = chunks.length === 0;
    const maxBlocks = isFirstChunk ? FIRST_CHUNK_MAX_BLOCKS : REMAINING_CHUNK_MAX_BLOCKS;
    const maxChars = isFirstChunk ? FIRST_CHUNK_MAX_CHARS : REMAINING_CHUNK_MAX_CHARS;
    if (current.length > 0 && (current.length >= maxBlocks || currentChars + block.text.length > maxChars)) {
      chunks.push(current);
      current = [];
      currentChars = 0;
    }
    current.push(block);
    currentChars += block.text.length;
  }
  if (current.length > 0) {
    chunks.push(current);
  }
  return chunks;
}

async function runWithBoundedConcurrency<T>(
  items: T[],
  maxConcurrency: number,
  worker: (item: T, index: number) => Promise<void>
): Promise<void> {
  if (items.length === 0) return;
  const workerCount = Math.max(1, Math.min(maxConcurrency, items.length));
  let nextIndex = 0;
  await Promise.all(
    Array.from({ length: workerCount }, async () => {
      while (nextIndex < items.length) {
        const idx = nextIndex;
        nextIndex += 1;
        await worker(items[idx], idx);
      }
    })
  );
}

function persistVerifiedBlockToR2(params: {
  bucket: R2Bucket | undefined;
  ctx?: Pick<ExecutionContext, "waitUntil">;
  r2Key: string | undefined;
  translatedText: string;
  targetLang: string;
  contentFormat: TranslationContentFormat;
  providerModel: string;
}): Promise<void> | null {
  const { bucket, ctx, r2Key, translatedText, targetLang, contentFormat, providerModel } = params;
  if (!bucket || !r2Key) return null;
  const payload = JSON.stringify({
    translated_text: translatedText,
    target_lang: targetLang,
    content_format: contentFormat,
    prompt_version: TRANSLATION_PROMPT_VERSION,
    provider_model: providerModel,
    cached_at: new Date().toISOString(),
  });
  const options = { httpMetadata: { contentType: "application/json; charset=utf-8" } };
  const writePromise = (async (): Promise<void> => {
    try {
      await bucket.put(r2Key, payload, options);
    } catch {
      try {
        await bucket.put(r2Key, payload, options);
      } catch {
        // Best-effort cache write; never fail a validated user translation response.
      }
    }
  })();
  if (ctx && typeof ctx.waitUntil === "function") {
    ctx.waitUntil(writePromise);
  }
  return writePromise;
}

interface TranslationCachePlan {
  blockWriteKeys: Map<string, string>;
  verified: Map<string, string>;
  r2HitLocators: string[];
  coalescedWaiters: Array<{
    block: TranslationBlockInput;
    wait: (callerSignal?: AbortSignal) => Promise<string | null>;
  }>;
  missBlocks: TranslationBlockInput[];
  ownedInFlight: Map<string, DeferredFlightHandle<string>>;
  cacheLookupMs: number;
}

async function resolveTranslationCacheAndSingleFlight(params: {
  blocks: TranslationBlockInput[];
  env: Env;
  ctx?: Pick<ExecutionContext, "waitUntil">;
  targetLang: string;
  articleTitle: string;
  articleContext: string;
  contentFormat: TranslationContentFormat;
  bypassSharedCache?: boolean;
}): Promise<TranslationCachePlan> {
  const { blocks, env, ctx, targetLang, articleTitle, articleContext, contentFormat, bypassSharedCache } = params;
  const startedAt = Date.now();
  const blockWriteKeys = new Map<string, string>();
  const verified = new Map<string, string>();
  const r2HitLocators: string[] = [];
  const coalescedWaiters: TranslationCachePlan["coalescedWaiters"] = [];
  const missBlocks: TranslationBlockInput[] = [];
  const ownedInFlight = new Map<string, DeferredFlightHandle<string>>();

  if (bypassSharedCache) {
    return {
      blockWriteKeys,
      verified,
      r2HitLocators,
      coalescedWaiters,
      missBlocks: [...blocks],
      ownedInFlight,
      cacheLookupMs: 0,
    };
  }

  const bucket = env.CONTENT_BUCKET;
  const model = translationModelId(env);
  const allowV1Fallback = canUseLegacyTranslationV1Cache(env);
  const contextDigest = await computeTranslationContextDigest(articleTitle, articleContext);

  const lookups = await Promise.all(
    blocks.map(async (block) => {
      const keys = await computeTranslationCacheKeys({
        targetLang,
        text: block.text,
        contentFormat,
        contextDigest,
        model,
      });
      blockWriteKeys.set(block.locator_id, keys.v2Key);
      const cachedText = bucket
        ? await lookupTranslationCacheWithFallback({
            bucket,
            ctx,
            block,
            targetLang,
            contentFormat,
            v2Key: keys.v2Key,
            v1Key: keys.v1Key,
            allowV1Fallback,
          })
        : null;
      return { block, v2Key: keys.v2Key, cachedText };
    })
  );

  for (const entry of lookups) {
    if (entry.cachedText) {
      verified.set(entry.block.locator_id, entry.cachedText);
      r2HitLocators.push(entry.block.locator_id);
      continue;
    }
    const flight = inFlightBlockTranslations.acquireOrJoin(entry.v2Key);
    if (!flight.leader) {
      coalescedWaiters.push({ block: entry.block, wait: flight.wait });
      continue;
    }
    ownedInFlight.set(entry.v2Key, flight.handle);
    missBlocks.push(entry.block);
  }

  return {
    blockWriteKeys,
    verified,
    r2HitLocators,
    coalescedWaiters,
    missBlocks,
    ownedInFlight,
    cacheLookupMs: Math.max(0, Date.now() - startedAt),
  };
}

function settleOwnedInFlight(
  ownedInFlight: Map<string, DeferredFlightHandle<string>>,
  r2Key: string | undefined,
  value: string | null
): void {
  if (!r2Key) return;
  const handle = ownedInFlight.get(r2Key);
  if (!handle) return;
  ownedInFlight.delete(r2Key);
  handle.settle(value);
}

function releaseRemainingOwnedInFlight(ownedInFlight: Map<string, DeferredFlightHandle<string>>): void {
  for (const handle of ownedInFlight.values()) {
    handle.settle(null);
  }
  ownedInFlight.clear();
}

function promoteFallbackBlockToOwnedFlight(
  ownedInFlight: Map<string, DeferredFlightHandle<string>>,
  r2Key: string | undefined
): void {
  if (!r2Key || ownedInFlight.has(r2Key)) return;
  const flight = inFlightBlockTranslations.acquireOrJoin(r2Key);
  if (flight.leader) {
    ownedInFlight.set(r2Key, flight.handle);
  }
}

async function translateBlocksOnce(
  env: Env,
  targetLang: string,
  blocks: TranslationBlockInput[],
  articleTitle: string,
  articleContext: string,
  strictSingleRetry: boolean = false,
  contentFormat: TranslationContentFormat = "plain",
  options?: {
    timeoutMs?: number;
    maxAttempts?: number;
    abortSignal?: AbortSignal;
  }
): Promise<Map<string, string>> {
  const systemInstruction = buildBlockTranslationSystemInstruction({
    targetLang,
    articleTitle,
    articleContext,
    contentFormat,
    strictSingleRetry,
  });
  const userPrompt = buildBlockTranslationUserPrompt(blocks);
  const timeoutMs =
    options?.timeoutMs ??
    (strictSingleRetry ? TRANSLATION_SINGLE_RETRY_TIMEOUT_MS : TRANSLATION_STREAM_TIMEOUT_MS);
  const maxAttempts =
    options?.maxAttempts ??
    (strictSingleRetry ? TRANSLATION_SINGLE_RETRY_MAX_ATTEMPTS : TRANSLATION_STREAM_MAX_ATTEMPTS);
  const translations = await generateBlockTranslationsStructured({
    env,
    instructions: systemInstruction,
    userPrompt,
    blockCount: blocks.length,
    timeoutMs,
    maxAttempts,
    abortSignal: options?.abortSignal,
  });

  const result = new Map<string, string>();
  const validIds = new Set(blocks.map((b) => b.locator_id));
  const seenIds = new Set<string>();
  for (const item of translations) {
    const locatorId = item.locator_id.trim();
    const translatedText = item.translated_text.trim();
    if (!validIds.has(locatorId) || seenIds.has(locatorId) || !translatedText) continue;
    seenIds.add(locatorId);
    result.set(locatorId, translatedText);
  }
  return result;
}

function shouldBypassSharedTranslationCache(
  request: Request,
  body: { visibility_zone?: string | null; privacy_zone?: string | null; cache_bypass?: boolean }
): boolean {
  const headerZone = request.headers.get("X-ReaderPod-Visibility-Zone");
  if (headerZone !== null && headerZone.trim() !== "") {
    if (headerZone.trim().toLowerCase() !== "public") return true;
  }
  if (body.visibility_zone !== undefined && body.visibility_zone !== null) {
    if (String(body.visibility_zone).trim().toLowerCase() !== "public") return true;
  }
  if (isPrivateVisibilityZone(body.visibility_zone ?? undefined, body.privacy_zone ?? undefined)) {
    return true;
  }
  return body.cache_bypass === true;
}

function createPrivateBypassTranslationPlan(blocks: TranslationBlockInput[]): TranslationCachePlan {
  return {
    blockWriteKeys: new Map<string, string>(),
    verified: new Map<string, string>(),
    r2HitLocators: [],
    coalescedWaiters: [],
    missBlocks: blocks,
    ownedInFlight: new Map<string, DeferredFlightHandle<string>>(),
    cacheLookupMs: 0,
  };
}

interface RouteQuotaContext {
  readonly userId?: string;
  readonly clientIp?: string;
  readonly fallbackInputTokens: number;
  readonly trustedWorkerTierHeader?: string | null;
}

/**
 * Resolves a deterministic per-article key for monthly distinct-article translation metering
 * so translating multiple paragraph batches or re-opening an article NEVER double-counts.
 */
async function resolveTranslationArticleKey(params: {
  articleKey?: string | null;
  articleId?: string | null;
  libraryItemId?: string | null;
  canonicalUrl?: string | null;
  articleUrl?: string | null;
  articleTitle?: string;
  articleContext?: string;
  blocks?: readonly TranslationBlockInput[];
}): Promise<string | null> {
  const explicitId = (params.articleKey || params.articleId || params.libraryItemId || "").trim();
  if (explicitId) {
    return `id:${explicitId.slice(0, 220)}`;
  }
  const explicitUrl = (params.canonicalUrl || params.articleUrl || "").trim();
  if (explicitUrl) {
    const hash = (await sha256Hex(explicitUrl.toLowerCase())).slice(0, 32);
    return `url:${hash}`;
  }
  const title = (params.articleTitle || "").trim();
  const context = (params.articleContext || "").trim().slice(0, 512);
  if (title || context) {
    const hash = (await sha256Hex(`${title.toLowerCase()}\u0000${context}`)).slice(0, 32);
    return `ctx:${hash}`;
  }
  if (params.blocks && params.blocks.length > 0) {
    const signature = params.blocks
      .slice(0, 8)
      .map((b) => `${b.locator_id}:${(b.text || "").trim().slice(0, 120)}`)
      .join("\u0000");
    if (signature) {
      const hash = (await sha256Hex(signature)).slice(0, 32);
      return `blocks:${hash}`;
    }
  }
  return null;
}

function estimateTranslationTokensForBlocks(blocks: readonly TranslationBlockInput[]): number {
  let totalChars = 0;
  for (const b of blocks) {
    totalChars += (b.text || "").length;
  }
  return Math.max(512, Math.ceil(totalChars / 3));
}

export async function handleLiveBlockTranslationStream(
  request: Request,
  env: Env,
  ctx?: Pick<ExecutionContext, "waitUntil">,
  quotaContext?: RouteQuotaContext,
  timingOverrides?: TranslationStreamTimingOptions
): Promise<Response> {
  let body: {
    target_lang?: string;
    article_key?: string | null;
    article_id?: string | null;
    library_item_id?: string | null;
    canonical_url?: string | null;
    article_url?: string | null;
    article_title?: string;
    article_context?: string;
    content_format?: TranslationContentFormat;
    visibility_zone?: string | null;
    privacy_zone?: string | null;
    cache_bypass?: boolean;
    blocks?: TranslationBlockInput[];
  };
  try {
    body = (await request.json()) as typeof body;
  } catch {
    return Response.json(
      { code: "INVALID_REQUEST", message: "Invalid JSON body" },
      { status: 400, headers: { "Cache-Control": "private, no-store" } }
    );
  }

  const bypassSharedCache = shouldBypassSharedTranslationCache(request, body);
  const targetLang = body.target_lang || "zh-Hans";
  const articleTitle = (body.article_title || "").trim();
  const articleContext = (body.article_context || "").trim().slice(0, 2000);
  const contentFormat: TranslationContentFormat =
    body.content_format === "markdown_v1" ? "markdown_v1" : "plain";
  const blocks = (body.blocks || [])
    .slice(0, MAX_TRANSLATION_BLOCKS_PER_REQUEST)
    .filter((b) => b.locator_id && b.text?.trim());

  const encoder = new TextEncoder();
  const sseLine = (payload: Record<string, unknown>): Uint8Array =>
    encoder.encode(`data: ${JSON.stringify(payload)}\n\n`);

  if (blocks.length === 0) {
    if (quotaContext) {
      const emptyGate = await enforceEdgeUserQuota({
        env,
        userId: quotaContext.userId,
        clientIp: quotaContext.clientIp,
        trustedWorkerTierHeader: quotaContext.trustedWorkerTierHeader,
        skuId: "google_vertex_ai:gemini-3.8-flash",
        capability: "translation",
        estimatedUnits: quotaContext.fallbackInputTokens,
        estimatedOutputUnits: quotaContext.fallbackInputTokens,
        skipCapabilityQuota: true,
      });
      if (!emptyGate.allowed) return emptyGate.response;
      await scheduleR2Write(
        ctx,
        reconcileEdgeUserQuota(emptyGate, { succeeded: false, actualMicroUsd: 0 })
      );
    }
    const emptyStream = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(
          sseLine({
            type: "done",
            validated_count: 0,
            cache_hits: 0,
            cache_misses: 0,
          })
        );
        controller.close();
      },
    });
    return new Response(emptyStream, {
      status: 200,
      headers: {
        "Content-Type": "text/event-stream; charset=utf-8",
        "Cache-Control": bypassSharedCache ? "private, no-store, no-transform" : "no-cache, no-transform",
        "X-Accel-Buffering": "no",
        "X-ReaderPod-Cache": bypassSharedCache ? "BYPASS" : "HIT",
        "X-ReaderPod-Cost-MicroUSD": "0",
        ...(bypassSharedCache ? { Vary: "Authorization" } : {}),
      },
    });
  }

  // Private / Zone B & C requests strictly bypass shared Zone A R2 cache and
  // cross-request single-flight coalescing; authorized public Zone A keeps full caching.
  const plan = bypassSharedCache
    ? createPrivateBypassTranslationPlan(blocks)
    : await resolveTranslationCacheAndSingleFlight({
        blocks,
        env,
        ctx,
        targetLang,
        articleTitle,
        articleContext,
        contentFormat,
      });

  const isFullR2Hit =
    !bypassSharedCache &&
    plan.missBlocks.length === 0 &&
    plan.coalescedWaiters.length === 0 &&
    plan.r2HitLocators.length > 0;

  // Enforce user quota ONLY when there are actual cache misses (or private Zone B/C bypass).
  // 100% R2 cache hits trigger 0 quota reservations and 0 RevenueCat lookups.
  let quotaGate: EdgeQuotaGateHandle | null = null;
  if (quotaContext && !isFullR2Hit) {
    const potentialMissBlocks =
      plan.missBlocks.length > 0
        ? [...plan.missBlocks, ...plan.coalescedWaiters.map((w) => w.block)]
        : plan.coalescedWaiters.map((w) => w.block);
    const estMissTokens = estimateTranslationTokensForBlocks(
      potentialMissBlocks.length > 0 ? potentialMissBlocks : blocks
    );
    const articleKey = await resolveTranslationArticleKey({
      articleKey: body.article_key,
      articleId: body.article_id,
      libraryItemId: body.library_item_id,
      canonicalUrl: body.canonical_url,
      articleUrl: body.article_url,
      articleTitle,
      articleContext,
      blocks,
    });
    const gateResult = await enforceEdgeUserQuota({
      env,
      userId: quotaContext.userId,
      clientIp: quotaContext.clientIp,
      trustedWorkerTierHeader: quotaContext.trustedWorkerTierHeader,
      skuId: "google_vertex_ai:gemini-3.8-flash",
      capability: "translation",
      estimatedUnits: estMissTokens,
      estimatedOutputUnits: estMissTokens,
      articleKey,
    });
    if (!gateResult.allowed) {
      releaseRemainingOwnedInFlight(plan.ownedInFlight);
      return gateResult.response;
    }
    quotaGate = gateResult;
  }

  const bucket = bypassSharedCache ? undefined : env.CONTENT_BUCKET;
  const providerModel = translationModelId(env);
  const initialCacheHeader = bypassSharedCache
    ? "BYPASS"
    : isFullR2Hit
      ? "HIT"
      : plan.r2HitLocators.length > 0 || plan.coalescedWaiters.length > 0
        ? "PARTIAL"
        : "MISS";

  const upstreamAbort = new AbortController();
  let closed = false;
  let quotaReconciled = false;
  const finalizeStreamQuota = (succeeded: boolean, actualMicroUsd?: number) => {
    if (!quotaGate || quotaReconciled) return;
    quotaReconciled = true;
    void scheduleR2Write(
      ctx,
      reconcileEdgeUserQuota(quotaGate, { succeeded, actualMicroUsd })
    );
  };

  const effectiveTiming = {
    firstElementStallMs: Math.max(
      1,
      timingOverrides?.firstElementStallMs ?? TRANSLATION_FIRST_ELEMENT_STALL_MS
    ),
    interElementStallMs: Math.max(
      1,
      timingOverrides?.interElementStallMs ?? TRANSLATION_INTER_ELEMENT_STALL_MS
    ),
    streamTimeoutMs: Math.max(
      1,
      timingOverrides?.streamTimeoutMs ?? TRANSLATION_STREAM_TIMEOUT_MS
    ),
    singleRetryTimeoutMs: Math.max(
      1,
      timingOverrides?.singleRetryTimeoutMs ?? TRANSLATION_SINGLE_RETRY_TIMEOUT_MS
    ),
  };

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

      const pendingR2Writes: Promise<unknown>[] = [];
      try {
        let cacheHits = 0;
        const verified = plan.verified;

        // Ordered SSE emission frontier keyed by input blocks[] index (0 .. blocks.length - 1).
        // R2 persistence and single-flight settlement still execute immediately on arrival;
        // only client SSE emission waits for the contiguous prefix to be ready or settledFailed.
        type FrontierSlotState =
          | { kind: "pending" }
          | { kind: "ready"; locatorId: string; translatedText: string; cached: boolean }
          | { kind: "settledFailed" };

        const indexByLocatorId = new Map<string, number>();
        const frontierSlots: FrontierSlotState[] = blocks.map((block, idx) => {
          if (indexByLocatorId.has(block.locator_id)) {
            return { kind: "settledFailed" };
          }
          indexByLocatorId.set(block.locator_id, idx);
          return { kind: "pending" };
        });
        const emittedLocators = new Set<string>();
        let nextEmitIndex = 0;

        const flushFrontier = () => {
          while (nextEmitIndex < frontierSlots.length && !closed) {
            const slot = frontierSlots[nextEmitIndex];
            if (slot.kind === "pending") break;
            nextEmitIndex += 1;
            if (slot.kind === "ready" && !emittedLocators.has(slot.locatorId)) {
              emittedLocators.add(slot.locatorId);
              safeEnqueue(
                sseLine({
                  type: "block",
                  locator_id: slot.locatorId,
                  translated_text: slot.translatedText,
                  cached: slot.cached,
                })
              );
            }
          }
        };

        const markBlockReady = (locatorId: string, translatedText: string, cached: boolean) => {
          const idx = indexByLocatorId.get(locatorId);
          if (idx === undefined) return;
          if (frontierSlots[idx].kind !== "pending") return;
          frontierSlots[idx] = { kind: "ready", locatorId, translatedText, cached };
          flushFrontier();
        };

        const markBlockSettledFailed = (locatorId: string) => {
          const idx = indexByLocatorId.get(locatorId);
          if (idx === undefined) return;
          if (frontierSlots[idx].kind !== "pending") return;
          frontierSlots[idx] = { kind: "settledFailed" };
          flushFrontier();
        };

        for (const locatorId of plan.r2HitLocators) {
          const text = verified.get(locatorId);
          if (!text) continue;
          cacheHits += 1;
          markBlockReady(locatorId, text, true);
        }

        const pendingMissBlocks: TranslationBlockInput[] = [...plan.missBlocks];

        // Resolve any concurrent single-flight coalesced blocks (0 duplicate LLM calls!)
        if (plan.coalescedWaiters.length > 0 && !closed) {
          const settled = await Promise.all(
            plan.coalescedWaiters.map(async (waiter) => ({
              block: waiter.block,
              text: await waiter.wait(upstreamAbort.signal),
            }))
          );
          for (const item of settled) {
            if (closed) break;
            if (item.text) {
              const validated = resolveValidatedTranslation(
                item.block.text,
                item.text,
                targetLang,
                contentFormat
              );
              if (validated.ok) {
                verified.set(item.block.locator_id, validated.text);
                cacheHits += 1;
                markBlockReady(item.block.locator_id, validated.text, true);
                continue;
              }
            }
            // Leader failed or cancelled before producing this block: fall back cleanly to translating it here.
            promoteFallbackBlockToOwnedFlight(
              plan.ownedInFlight,
              plan.blockWriteKeys.get(item.block.locator_id)
            );
            pendingMissBlocks.push(item.block);
          }
        }

        // Preserve input order so chunk 0 always translates the earliest missing indices first.
        pendingMissBlocks.sort(
          (a, b) =>
            (indexByLocatorId.get(a.locator_id) ?? Number.MAX_SAFE_INTEGER) -
            (indexByLocatorId.get(b.locator_id) ?? Number.MAX_SAFE_INTEGER)
        );

        const cacheMisses = pendingMissBlocks.length;

        const commitAndPersistBlock = (
          block: TranslationBlockInput,
          rawTranslatedText: string
        ): boolean => {
          if (verified.has(block.locator_id)) return false;
          const validated = resolveValidatedTranslation(
            block.text,
            rawTranslatedText.trim(),
            targetLang,
            contentFormat
          );
          if (!validated.ok) return false;
          verified.set(block.locator_id, validated.text);
          const r2Key = plan.blockWriteKeys.get(block.locator_id);
          settleOwnedInFlight(plan.ownedInFlight, r2Key, validated.text);
          const writePromise = persistVerifiedBlockToR2({
            bucket,
            ctx,
            r2Key,
            translatedText: validated.text,
            targetLang,
            contentFormat,
            providerModel,
          });
          if (writePromise) pendingR2Writes.push(writePromise);
          markBlockReady(block.locator_id, validated.text, false);
          return true;
        };

        if (pendingMissBlocks.length > 0 && !closed) {
          const systemInstruction = buildStreamTranslationSystemInstruction({
            targetLang,
            articleTitle,
            articleContext,
            contentFormat,
          });
          const chunks = partitionTranslationChunks(pendingMissBlocks);

          await runWithBoundedConcurrency(
            chunks,
            TRANSLATION_MAX_CONCURRENT_CHUNKS,
            async (chunkBlocks) => {
              if (closed || upstreamAbort.signal.aborted) return;
              const chunkBlockById = new Map(chunkBlocks.map((b) => [b.locator_id, b]));

              for (let stallAttempt = 0; stallAttempt <= TRANSLATION_MAX_CHUNK_STALL_RETRIES; stallAttempt += 1) {
                if (closed || upstreamAbort.signal.aborted) break;
                const remainingBlocks = chunkBlocks.filter((b) => !verified.has(b.locator_id));
                if (remainingBlocks.length === 0) break;

                const attemptAbort = new AbortController();
                const onParentAbort = () => {
                  attemptAbort.abort(upstreamAbort.signal.reason);
                };
                if (upstreamAbort.signal.aborted) {
                  attemptAbort.abort(upstreamAbort.signal.reason);
                } else {
                  upstreamAbort.signal.addEventListener("abort", onParentAbort, { once: true });
                }

                const seenStreamIds = new Set<string>();
                const userPrompt = buildStreamTranslationUserPrompt(remainingBlocks);
                let elementsSeen = 0;
                let verifiedInAttempt = 0;
                let stallReason: "first_element_stall" | "inter_element_stall" | null = null;
                let iterator: AsyncIterator<{ locator_id: string; translated_text: string }> | null = null;
                let streamResult: ReturnType<typeof streamBlockTranslationsStructured> | null = null;

                try {
                  streamResult = streamBlockTranslationsStructured({
                    env,
                    instructions: systemInstruction,
                    userPrompt,
                    blockCount: remainingBlocks.length,
                    abortSignal: attemptAbort.signal,
                    timeoutMs: effectiveTiming.streamTimeoutMs,
                  });
                  iterator = streamResult.elementStream[Symbol.asyncIterator]();

                  while (!closed && !upstreamAbort.signal.aborted) {
                    const stallBudgetMs =
                      elementsSeen === 0
                        ? effectiveTiming.firstElementStallMs
                        : effectiveTiming.interElementStallMs;
                    const step = await nextElementWithStallTimeout(
                      iterator,
                      stallBudgetMs,
                      () => {
                        stallReason = elementsSeen === 0 ? "first_element_stall" : "inter_element_stall";
                        attemptAbort.abort(
                          new Error(`Translation stream ${stallReason} after ${stallBudgetMs}ms`)
                        );
                      },
                      upstreamAbort.signal
                    );
                    if (step.stalled || step.done || closed || upstreamAbort.signal.aborted) {
                      break;
                    }
                    elementsSeen += 1;
                    const item = step.value;
                    const locatorId = item.locator_id.trim();
                    const block = chunkBlockById.get(locatorId);
                    if (!block || seenStreamIds.has(locatorId) || verified.has(locatorId)) continue;
                    seenStreamIds.add(locatorId);
                    if (commitAndPersistBlock(block, item.translated_text)) {
                      verifiedInAttempt += 1;
                    }
                  }

                  if (stallReason) {
                    if (
                      verifiedInAttempt === 0 &&
                      stallAttempt < TRANSLATION_MAX_CHUNK_STALL_RETRIES &&
                      !closed &&
                      !upstreamAbort.signal.aborted
                    ) {
                      continue;
                    }
                    break;
                  }

                  if (!closed && !upstreamAbort.signal.aborted) {
                    const finishReason = await streamResult.finishReason;
                    if (finishReason !== "stop") {
                      throw new Error(
                        `AI SDK structured translation finished with provider reason ${finishReason || "unknown"}`
                      );
                    }
                  }
                  break;
                } catch (err) {
                  if (err instanceof EdgeBudgetAdmissionError) {
                    upstreamAbort.abort(err);
                    throw err;
                  }
                  if (
                    stallReason &&
                    verifiedInAttempt === 0 &&
                    stallAttempt < TRANSLATION_MAX_CHUNK_STALL_RETRIES &&
                    !closed &&
                    !upstreamAbort.signal.aborted
                  ) {
                    continue;
                  }
                  // Fall through to bounded individual retries for blocks that remain unverified.
                  break;
                } finally {
                  upstreamAbort.signal.removeEventListener("abort", onParentAbort);
                  if (streamResult) {
                    void Promise.resolve(streamResult.finishReason).catch(() => {});
                  }
                  void iterator?.return?.().catch(() => {});
                }
              }

              // Bounded individual fallback for any blocks missed or failing quality/marker validation
              const failedBlocks = chunkBlocks.filter((b) => !verified.has(b.locator_id));
              const retryTargets =
                !closed && !upstreamAbort.signal.aborted ? failedBlocks.slice(0, 4) : [];
              const skippedBlocks = failedBlocks.slice(retryTargets.length);
              for (const block of skippedBlocks) {
                settleOwnedInFlight(plan.ownedInFlight, plan.blockWriteKeys.get(block.locator_id), null);
                markBlockSettledFailed(block.locator_id);
              }

              if (!closed && !upstreamAbort.signal.aborted && retryTargets.length > 0) {
                await Promise.all(
                  retryTargets.map(async (block) => {
                    if (closed || upstreamAbort.signal.aborted) {
                      settleOwnedInFlight(
                        plan.ownedInFlight,
                        plan.blockWriteKeys.get(block.locator_id),
                        null
                      );
                      markBlockSettledFailed(block.locator_id);
                      return;
                    }
                    let isFatal = false;
                    try {
                      const singleMap = await translateBlocksOnce(
                        env,
                        targetLang,
                        [block],
                        articleTitle,
                        articleContext,
                        true,
                        contentFormat,
                        {
                          timeoutMs: effectiveTiming.singleRetryTimeoutMs,
                          abortSignal: upstreamAbort.signal,
                        }
                      );
                      if (closed || upstreamAbort.signal.aborted) return;
                      const rawCandidate = singleMap.get(block.locator_id) || "";
                      commitAndPersistBlock(block, rawCandidate);
                    } catch (err) {
                      if (err instanceof EdgeBudgetAdmissionError) {
                        isFatal = true;
                        upstreamAbort.abort(err);
                        throw err;
                      }
                      // Ignore single-block retry error
                    } finally {
                      if (!isFatal && !closed && !upstreamAbort.signal.aborted && !verified.has(block.locator_id)) {
                        settleOwnedInFlight(
                          plan.ownedInFlight,
                          plan.blockWriteKeys.get(block.locator_id),
                          null
                        );
                        markBlockSettledFailed(block.locator_id);
                      }
                    }
                  })
                );
              }
            }
          );

          if (pendingR2Writes.length > 0) {
            await Promise.allSettled(pendingR2Writes);
          }
        }

        // Defensive sweep: ensure no ready suffix can remain buffered before emitting done.
        for (let i = nextEmitIndex; i < frontierSlots.length; i += 1) {
          if (frontierSlots[i].kind === "pending") {
            frontierSlots[i] = { kind: "settledFailed" };
          }
        }
        flushFrontier();

        safeEnqueue(
          sseLine({
            type: "done",
            validated_count: verified.size,
            cache_hits: cacheHits,
            cache_misses: cacheMisses,
          })
        );
        const newlyTranslated = Math.max(0, verified.size - cacheHits);
        finalizeStreamQuota(newlyTranslated > 0, newlyTranslated > 0 ? undefined : 0);
        safeClose();
      } catch (err) {
        upstreamAbort.abort(err);
        finalizeStreamQuota(false, 0);
        safeEnqueue(
          sseLine({
            type: "error",
            message: err instanceof Error ? err.message : String(err),
          })
        );
        safeClose();
      } finally {
        if (closed && !upstreamAbort.signal.aborted) {
          upstreamAbort.abort();
        }
        if (pendingR2Writes.length > 0) {
          await Promise.allSettled(pendingR2Writes);
        }
        finalizeStreamQuota(false, 0);
        releaseRemainingOwnedInFlight(plan.ownedInFlight);
      }
    },
    cancel() {
      closed = true;
      upstreamAbort.abort();
      finalizeStreamQuota(false, 0);
      releaseRemainingOwnedInFlight(plan.ownedInFlight);
    },
  });

  return new Response(stream, {
    status: 200,
    headers: {
      "Content-Type": "text/event-stream; charset=utf-8",
      "Cache-Control": bypassSharedCache ? "private, no-store, no-transform" : "no-cache, no-transform",
      "X-Accel-Buffering": "no",
      "X-ReaderPod-Cache": initialCacheHeader,
      ...(isFullR2Hit ? { "X-ReaderPod-Cost-MicroUSD": "0" } : {}),
      ...(bypassSharedCache ? { Vary: "Authorization" } : {}),
      "Server-Timing": `cache;dur=${plan.cacheLookupMs.toFixed(1)}`,
    },
  });
}

export async function handleLiveBlockTranslation(
  request: Request,
  env: Env,
  ctx?: Pick<ExecutionContext, "waitUntil">,
  quotaContext?: RouteQuotaContext
): Promise<Response> {
  const startedAt = Date.now();
  let quotaGate: EdgeQuotaGateHandle | null = null;
  let quotaReconciled = false;
  const finalizeQuota = async (succeeded: boolean, actualMicroUsd?: number) => {
    if (!quotaGate || quotaReconciled) return;
    quotaReconciled = true;
    await scheduleR2Write(
      ctx,
      reconcileEdgeUserQuota(quotaGate, { succeeded, actualMicroUsd })
    );
  };
  try {
    const body = (await request.json()) as {
      target_lang?: string;
      article_key?: string | null;
      article_id?: string | null;
      library_item_id?: string | null;
      canonical_url?: string | null;
      article_url?: string | null;
      article_title?: string;
      article_context?: string;
      content_format?: TranslationContentFormat;
      visibility_zone?: string | null;
      privacy_zone?: string | null;
      cache_bypass?: boolean;
      blocks?: TranslationBlockInput[];
    };
    const bypassSharedCache = shouldBypassSharedTranslationCache(request, body);
    const targetLang = body.target_lang || "zh-Hans";
    const articleTitle = (body.article_title || "").trim();
    const articleContext = (body.article_context || "").trim().slice(0, 2000);
    const contentFormat: TranslationContentFormat =
      body.content_format === "markdown_v1" ? "markdown_v1" : "plain";
      const blocks = (body.blocks || [])
      .slice(0, MAX_TRANSLATION_BLOCKS_PER_REQUEST)
      .filter((b) => b.locator_id && b.text?.trim());
    const providerModel = translationModelId(env);

    if (blocks.length === 0) {
      if (quotaContext) {
        const emptyGate = await enforceEdgeUserQuota({
          env,
          userId: quotaContext.userId,
          clientIp: quotaContext.clientIp,
          trustedWorkerTierHeader: quotaContext.trustedWorkerTierHeader,
          skuId: "google_vertex_ai:gemini-3.8-flash",
          capability: "translation",
          estimatedUnits: quotaContext.fallbackInputTokens,
          estimatedOutputUnits: quotaContext.fallbackInputTokens,
          skipCapabilityQuota: true,
        });
        if (!emptyGate.allowed) return emptyGate.response;
        await scheduleR2Write(
          ctx,
          reconcileEdgeUserQuota(emptyGate, { succeeded: false, actualMicroUsd: 0 })
        );
      }
      return Response.json(
        {
          target_lang: targetLang,
          provider_model: providerModel,
          validated_count: 0,
          retried_count: 0,
          cache_hits: 0,
          cache_misses: 0,
          blocks: [],
        },
        bypassSharedCache
          ? {
              headers: {
                "Cache-Control": "private, no-store",
                Vary: "Authorization",
                "X-ReaderPod-Cache": "BYPASS",
                "X-ReaderPod-Cost-MicroUSD": "0",
              },
            }
          : {
              headers: {
                "X-ReaderPod-Cache": "HIT",
                "X-ReaderPod-Cost-MicroUSD": "0",
              },
            }
      );
    }

    // Private / Zone B & C requests strictly bypass shared Zone A R2 cache and
    // cross-request single-flight coalescing; authorized public Zone A keeps full caching.
    const plan = bypassSharedCache
      ? createPrivateBypassTranslationPlan(blocks)
      : await resolveTranslationCacheAndSingleFlight({
          blocks,
          env,
          ctx,
          targetLang,
          articleTitle,
          articleContext,
          contentFormat,
        });

    const bucket = bypassSharedCache ? undefined : env.CONTENT_BUCKET;
    const verified = plan.verified;
    let cacheHits = plan.r2HitLocators.length;
    const pendingMissBlocks: TranslationBlockInput[] = [...plan.missBlocks];
    let retriedCount = 0;
    const pendingR2Writes: Promise<unknown>[] = [];
    try {
      // Wait for any single-flight coalesced blocks first (0 duplicate LLM calls!)
      if (plan.coalescedWaiters.length > 0) {
        const waiterAbort = new AbortController();
        const onReqAbort = () => waiterAbort.abort();
        if (request.signal?.aborted) {
          waiterAbort.abort();
        } else {
          request.signal?.addEventListener("abort", onReqAbort, { once: true });
        }
        let settled: Array<{ block: TranslationBlockInput; text: string | null }>;
        try {
          settled = await Promise.all(
            plan.coalescedWaiters.map(async (waiter) => ({
              block: waiter.block,
              text: await waiter.wait(waiterAbort.signal),
            }))
          );
        } finally {
          waiterAbort.abort();
          request.signal?.removeEventListener("abort", onReqAbort);
        }
        for (const item of settled) {
          if (item.text) {
            const validated = resolveValidatedTranslation(
              item.block.text,
              item.text,
              targetLang,
              contentFormat
            );
            if (validated.ok) {
              verified.set(item.block.locator_id, validated.text);
              cacheHits += 1;
              continue;
            }
          }
          promoteFallbackBlockToOwnedFlight(
            plan.ownedInFlight,
            plan.blockWriteKeys.get(item.block.locator_id)
          );
          pendingMissBlocks.push(item.block);
        }
      }

      const cacheMisses = pendingMissBlocks.length;

      // Enforce user quota ONLY when there are actual cache misses (0 quota & 0 RC calls on 100% cache hit).
      if (quotaContext && cacheMisses > 0) {
        const estMissTokens = estimateTranslationTokensForBlocks(pendingMissBlocks);
        const articleKey = await resolveTranslationArticleKey({
          articleKey: body.article_key,
          articleId: body.article_id,
          libraryItemId: body.library_item_id,
          canonicalUrl: body.canonical_url,
          articleUrl: body.article_url,
          articleTitle,
          articleContext,
          blocks,
        });
        const gateResult = await enforceEdgeUserQuota({
          env,
          userId: quotaContext.userId,
          clientIp: quotaContext.clientIp,
          trustedWorkerTierHeader: quotaContext.trustedWorkerTierHeader,
          skuId: "google_vertex_ai:gemini-3.8-flash",
          capability: "translation",
          estimatedUnits: estMissTokens,
          estimatedOutputUnits: estMissTokens,
          articleKey,
        });
        if (!gateResult.allowed) {
          return gateResult.response;
        }
        quotaGate = gateResult;
      }

      const recordVerified = (block: TranslationBlockInput, text: string): void => {
        verified.set(block.locator_id, text);
        const r2Key = plan.blockWriteKeys.get(block.locator_id);
        settleOwnedInFlight(plan.ownedInFlight, r2Key, text);
        const writePromise = persistVerifiedBlockToR2({
          bucket,
          ctx,
          r2Key,
          translatedText: text,
          targetLang,
          contentFormat,
          providerModel,
        });
        if (writePromise) pendingR2Writes.push(writePromise);
      };

      if (pendingMissBlocks.length > 0) {
        const chunks = partitionTranslationChunks(pendingMissBlocks);
        await runWithBoundedConcurrency(
          chunks,
          TRANSLATION_MAX_CONCURRENT_CHUNKS,
          async (chunkBlocks) => {
            let batchMap = new Map<string, string>();
            try {
              batchMap = await translateBlocksOnce(
                env,
                targetLang,
                chunkBlocks,
                articleTitle,
                articleContext,
                false,
                contentFormat
              );
            } catch (err) {
              if (err instanceof EdgeBudgetAdmissionError) throw err;
              // Structured batch generation can fail as a whole; bounded single-block retries below
              // still give independent paragraphs a chance without caching malformed output.
            }

            const failedBlocks: TranslationBlockInput[] = [];
            for (const b of chunkBlocks) {
              const rawCandidate = batchMap.get(b.locator_id) || "";
              const validated = resolveValidatedTranslation(b.text, rawCandidate, targetLang, contentFormat);
              if (validated.ok) {
                recordVerified(b, validated.text);
              } else {
                failedBlocks.push(b);
              }
            }

            // Batch-split fallback: retry failed/missing paragraphs individually (up to 4 per chunk)
            if (failedBlocks.length > 0) {
              const retryTargets = failedBlocks.slice(0, 4);
              retriedCount += retryTargets.length;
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
                      return { block, translatedText: validated.text };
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
                  recordVerified(r.block, r.translatedText);
                }
              }
            }
          }
        );

        if (pendingR2Writes.length > 0) {
          await Promise.allSettled(pendingR2Writes);
        }
      }

      const orderedOutput = blocks
        .filter((b) => verified.has(b.locator_id))
        .map((b) => ({
          locator_id: b.locator_id,
          translated_text: verified.get(b.locator_id)!,
        }));

      if (orderedOutput.length === 0 && cacheMisses > 0) {
        throw new Error("Translation upstream failed for every requested block");
      }

      const totalMs = Math.max(0, Date.now() - startedAt);
      const isFullHit = !bypassSharedCache && cacheMisses === 0 && cacheHits > 0;
      const newlyTranslated = Math.max(0, verified.size - cacheHits);
      await finalizeQuota(newlyTranslated > 0, newlyTranslated > 0 ? undefined : 0);
      return Response.json(
        {
          target_lang: targetLang,
          provider_model: providerModel,
          validated_count: orderedOutput.length,
          retried_count: retriedCount,
          cache_hits: cacheHits,
          cache_misses: cacheMisses,
          blocks: orderedOutput,
        },
        {
          headers: {
            "X-ReaderPod-Cache": bypassSharedCache
              ? "BYPASS"
              : isFullHit
                ? "HIT"
                : cacheHits > 0
                  ? "PARTIAL"
                  : "MISS",
            ...(isFullHit ? { "X-ReaderPod-Cost-MicroUSD": "0" } : {}),
            ...(bypassSharedCache ? { "Cache-Control": "private, no-store", Vary: "Authorization" } : {}),
            "Server-Timing": `cache;dur=${plan.cacheLookupMs.toFixed(1)}, total;dur=${totalMs.toFixed(1)}`,
          },
        }
      );
    } finally {
      if (pendingR2Writes.length > 0) {
        await Promise.allSettled(pendingR2Writes);
      }
      releaseRemainingOwnedInFlight(plan.ownedInFlight);
    }
  } catch (err) {
    await finalizeQuota(false, 0);
    if (err instanceof EdgeBudgetAdmissionError) {
      return Response.json(
        { code: err.reason.toUpperCase(), message: err.message, sku_id: err.skuId },
        { status: err.httpStatus, headers: { "Cache-Control": "private, no-store" } }
      );
    }
    return Response.json(
      { code: "TRANSLATION_UPSTREAM_ERROR", message: err instanceof Error ? err.message : String(err) },
      { status: 502, headers: { "Cache-Control": "private, no-store" } }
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
  ctx?: Pick<ExecutionContext, "waitUntil">,
  authenticatedUserId?: string,
  summaryQuotaContext?: RouteQuotaContext
): Promise<Response> {
  try {
    const body = (await request.json()) as {
      article_title?: string;
      question?: string;
      mode?: "qa" | "summary";
      force_refresh?: boolean;
      allow_external_context?: boolean;
      response_language?: string;
      visibility_zone?: string;
      privacy_zone?: string;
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
      const isPrivate = isPrivateVisibilityZone(body.visibility_zone, body.privacy_zone);
      const bucket = env.CONTENT_BUCKET;
      const canUseSummaryCache = Boolean(bucket) && !isPrivate;
      const summaryLang = responseLanguage || "default";
      let summaryCacheKey: string | null = null;

      if (canUseSummaryCache) {
        // Match everything the model sees, including late corrections and
        // Markdown-only changes. Keep field boundaries unambiguous even when
        // a title or article contains a separator.
        const hash = await sha256Hex(JSON.stringify([
          FOLIO_SUMMARY_PROMPT_VERSION,
          normalizeAIGatewayModelId(env.AI_GATEWAY_MODEL),
          summaryLang,
          userPrompt,
        ]));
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
              if (isCompleteSummaryMarkdown(cached.answer_markdown)) {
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
                  { headers: { "X-ReaderPod-Cache": "HIT", "X-ReaderPod-Cost-MicroUSD": "0" } }
                );
              }
            }
          } catch {
            // Ignore R2 read errors and fall through to live summary generation
          }
        }
      }

      // Enforce user quota ONLY on R2 cache misses (or private/force_refresh summary requests).
      let summaryQuotaGate: EdgeQuotaGateHandle | null = null;
      if (summaryQuotaContext) {
        const estSummaryTokens = Math.max(
          summaryQuotaContext.fallbackInputTokens,
          Math.ceil(userPrompt.length / 3)
        );
        const gateResult = await enforceEdgeUserQuota({
          env,
          userId: summaryQuotaContext.userId,
          clientIp: summaryQuotaContext.clientIp,
          trustedWorkerTierHeader: summaryQuotaContext.trustedWorkerTierHeader,
          skuId: "google_vertex_ai:gemini-3.8-flash",
          capability: "folio",
          estimatedUnits: estSummaryTokens,
          estimatedOutputUnits: 1024,
        });
        if (!gateResult.allowed) return gateResult.response;
        summaryQuotaGate = gateResult;
      }

      const summaryInstruction = buildSummarySystemInstruction(languageDirective);
      if (wantsSseStream) {
        try {
          const sseResp = handleAISummarySseStream({
            env,
            ctx,
            systemInstruction: summaryInstruction,
            userPrompt,
            summaryCacheKey,
          });
          if (summaryQuotaGate) {
            await scheduleR2Write(
              ctx,
              reconcileEdgeUserQuota(summaryQuotaGate, {
                succeeded: sseResp.ok,
                actualMicroUsd: sseResp.ok ? undefined : 0,
              })
            );
          }
          return sseResp;
        } catch (err) {
          if (summaryQuotaGate) {
            await scheduleR2Write(
              ctx,
              reconcileEdgeUserQuota(summaryQuotaGate, { succeeded: false, actualMicroUsd: 0 })
            );
          }
          throw err;
        }
      }

      let generatedSummary: Awaited<ReturnType<typeof generateArticleSummary>>;
      try {
        generatedSummary = await generateArticleSummary(env, {
          systemInstruction: summaryInstruction,
          userPrompt,
        });
      } catch (err) {
        if (summaryQuotaGate) {
          await scheduleR2Write(
            ctx,
            reconcileEdgeUserQuota(summaryQuotaGate, { succeeded: false, actualMicroUsd: 0 })
          );
        }
        throw err;
      }
      if (summaryQuotaGate) {
        await scheduleR2Write(
          ctx,
          reconcileEdgeUserQuota(summaryQuotaGate, { succeeded: true })
        );
      }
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
        {
          headers: {
            "X-ReaderPod-Cache": isPrivate ? "BYPASS" : "MISS",
            ...(isPrivate ? { "Cache-Control": "private, no-store" } : {}),
          },
        }
      );
    }

    // Folio Q&A mode: native multi-turn messages + schema-validated structured output.
    // The legacy outbound SSE adapter below is only an iOS compatibility bridge; upstream
    // Vertex/OpenAI-compatible SSE parsing and marker extraction are no longer used here.
    const allowExternalContext = body.allow_external_context !== false;
    const readerMemory = authenticatedUserId
      ? await loadFolioPromptMemoryForUser(env.CONTENT_BUCKET, authenticatedUserId)
      : null;
    const wrappedReaderMemory = readerMemory ? wrapReaderMemoryForPrompt(readerMemory) : "";
    const qaInstructions = buildFolioQaAISystemInstruction(
      languageDirective,
      allowExternalContext,
      wrappedReaderMemory.length > 0
    );
    const qaMessages: ModelMessage[] = [];
    for (const turn of history) {
      qaMessages.push({
        role: turn.role === "assistant" ? "assistant" : "user",
        content: turn.content,
      });
    }
    const memoryContextPrefix = wrappedReaderMemory ? `${wrappedReaderMemory}\n\n` : "";
    qaMessages.push({
      role: "user",
      content:
        `${memoryContextPrefix}` +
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
      omitLogPayload: wrappedReaderMemory.length > 0,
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
      template?: string;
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

function decodeBase64ToUint8Array(base64Input: string): Uint8Array<ArrayBuffer> {
  const cleaned = base64Input.replace(/^data:[^;]+;base64,/i, "").replace(/\s+/g, "");
  const binary = atob(cleaned);
  const buffer = new ArrayBuffer(binary.length);
  const bytes = new Uint8Array(buffer);
  for (let i = 0; i < binary.length; i += 1) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

function extractBase64AudioPayload(data: unknown): Uint8Array<ArrayBuffer> | null {
  if (!data || typeof data !== "object") return null;
  const record = data as {
    audio?: string | { base64?: string; data?: string };
    base64?: string;
    data?: string;
  };
  const base64Audio =
    typeof record.audio === "string"
      ? record.audio
      : typeof record.audio?.base64 === "string"
        ? record.audio.base64
        : typeof record.audio?.data === "string"
          ? record.audio.data
          : typeof record.base64 === "string"
            ? record.base64
            : typeof record.data === "string"
              ? record.data
              : null;
  if (!base64Audio) return null;
  try {
    const decoded = decodeBase64ToUint8Array(base64Audio);
    return decoded.byteLength > 0 ? decoded : null;
  } catch {
    return null;
  }
}

function secureRandomUnit(): number {
  const buf = new Uint32Array(1);
  crypto.getRandomValues(buf);
  return buf[0] / 0x100000000;
}

function parseRetryAfterSeconds(headerValue: string | null, maxSeconds = 8): number | null {
  if (!headerValue) return null;
  const trimmed = headerValue.trim();
  if (!trimmed) return null;
  const numeric = Number(trimmed);
  if (Number.isFinite(numeric) && numeric >= 0) {
    return Math.min(numeric, maxSeconds);
  }
  const dateMs = Date.parse(trimmed);
  if (Number.isFinite(dateMs)) {
    const deltaSec = Math.max(0, (dateMs - Date.now()) / 1000);
    return Math.min(deltaSec, maxSeconds);
  }
  return null;
}

function computeTtsRetryDelayMs(attempt: number, retryAfterSeconds: number | null, maxMs = 4_000): number {
  const jitterMs = Math.round(25 + secureRandomUnit() * 125);
  if (retryAfterSeconds !== null) {
    return Math.min(Math.round(retryAfterSeconds * 1000) + jitterMs, maxMs);
  }
  return Math.min(250 * 2 ** attempt + jitterMs, maxMs);
}

function abortableSleep(ms: number, signal?: AbortSignal): Promise<boolean> {
  if (signal?.aborted) return Promise.resolve(false);
  if (ms <= 0) return Promise.resolve(true);
  return new Promise<boolean>((resolve) => {
    const onAbort = () => {
      clearTimeout(timer);
      resolve(false);
    };
    const timer = setTimeout(() => {
      signal?.removeEventListener("abort", onAbort);
      resolve(true);
    }, ms);
    signal?.addEventListener("abort", onAbort, { once: true });
  });
}

function concatUint8Arrays(chunks: readonly Uint8Array[], expectedBytes?: number): ArrayBuffer {
  let actualBytes = 0;
  for (const part of chunks) {
    actualBytes += part.byteLength;
  }
  if (actualBytes <= 0 || (expectedBytes !== undefined && actualBytes !== expectedBytes)) {
    return new ArrayBuffer(0);
  }
  const buffer = new ArrayBuffer(actualBytes);
  const merged = new Uint8Array(buffer);
  let offset = 0;
  for (const part of chunks) {
    merged.set(part, offset);
    offset += part.byteLength;
  }
  return buffer;
}

/**
 * Validates that synthesized or cached audio bytes are genuinely playable audio
 * and never empty or all-zero null buffers (e.g. from aborted stream buffers).
 * For MP3 (`audio/mpeg`), requires either an ID3 header (`49 44 33`) or an MPEG
 * frame sync header (`0xFF` + `0xE0` mask) within the first 4096 bytes.
 */
export function isValidAudioBytes(bytes: Uint8Array, contentType: string): boolean {
  if (!bytes || bytes.byteLength < 3) return false;
  let firstNonSpace = -1;
  let hasNonZero = false;
  const sampleLimit = Math.min(bytes.byteLength, 4096);
  for (let i = 0; i < sampleLimit; i += 1) {
    const b = bytes[i];
    if (b !== 0) {
      hasNonZero = true;
      if (firstNonSpace === -1 && b !== 0x20 && b !== 0x09 && b !== 0x0a && b !== 0x0d) {
        firstNonSpace = b;
      }
    }
  }
  if (!hasNonZero) return false;
  // Reject JSON/HTML error payloads mistakenly tagged as audio/*
  if (firstNonSpace === 0x7b /* { */ || firstNonSpace === 0x5b /* [ */ || firstNonSpace === 0x3c /* < */) {
    return false;
  }

  const lowerType = (contentType || "").toLowerCase();
  // For real production MP3 payloads (>= 256 bytes), require an ID3 header or MPEG frame sync word.
  if (bytes.byteLength >= 256 && (lowerType.includes("mpeg") || lowerType.includes("mp3"))) {
    if (bytes[0] === 0x49 && bytes[1] === 0x44 && bytes[2] === 0x33) {
      return true;
    }
    const scanLimit = Math.min(bytes.byteLength - 1, 4096);
    for (let i = 0; i < scanLimit; i += 1) {
      const b0 = bytes[i];
      const b1 = bytes[i + 1];
      if (b0 === 0xff && (b1 & 0xe0) === 0xe0 && (b1 & 0x18) !== 0x08 && (b1 & 0x06) !== 0x00) {
        return true;
      }
    }
    return false;
  }
  return true;
}

const FISH_NATIVE_FIRST_BYTE_TIMEOUT_MS = 25_000;
const FISH_FREE_HEDGE_DELAY_MS = 1_200;
const FISH_PAID_HEDGE_DELAY_MS = 2_500;
const VERCEL_FISH_TIMEOUT_MS = 45_000;
const MIMO_STREAM_FIRST_BYTE_TIMEOUT_MS = 10_000;
const FISH_NATIVE_MAX_CONCURRENCY = 5;
const MAX_TTS_CACHE_BYTES = 25 * 1024 * 1024; // 25 MiB cap prevents unbounded Worker buffering

let activeFishNativeStreams = 0;

export function getActiveFishNativeConcurrencyForTests(): number {
  return activeFishNativeStreams;
}

export function resetFishNativeConcurrencyForTests(): void {
  activeFishNativeStreams = 0;
}

function tryAcquireFishNativeSlot(maxSlots = FISH_NATIVE_MAX_CONCURRENCY): (() => void) | null {
  if (activeFishNativeStreams >= maxSlots) {
    return null;
  }
  activeFishNativeStreams += 1;
  let released = false;
  return () => {
    if (released) return;
    released = true;
    activeFishNativeStreams = Math.max(0, activeFishNativeStreams - 1);
  };
}

type AudioStreamAttemptResult =
  | { ok: true; stream: ReadableStream<Uint8Array>; contentType: string }
  | { ok: false; status: number; retryAfterSeconds: number | null; aborted: boolean };

type AudioBytesAttemptResult =
  | { ok: true; bytes: ArrayBuffer; contentType: string }
  | { ok: false; status: number; retryAfterSeconds: number | null; aborted: boolean };

function isRetryableTtsStatus(status: number): boolean {
  return status === 429 || status === 502 || status === 503 || status === 504;
}

/**
 * Opens an upstream HTTP audio stream and waits up to `firstByteTimeoutMs` for BOTH HTTP 200
 * headers AND the first non-empty audio byte chunk before committing to the stream.
 * Once the first chunk arrives, remaining bytes flow directly to the client while keeping
 * `externalSignal` wired and releasing any concurrency slot cleanly on EOF, error, or cancel.
 */
async function openAudioStreamWithFirstByteTimeout(
  url: string,
  init: RequestInit,
  firstByteTimeoutMs: number,
  externalSignal?: AbortSignal,
  onRelease?: () => void
): Promise<AudioStreamAttemptResult> {
  let released = false;
  const releaseOnce = () => {
    if (released) return;
    released = true;
    onRelease?.();
  };

  if (externalSignal?.aborted) {
    releaseOnce();
    return { ok: false, status: 499, retryAfterSeconds: null, aborted: true };
  }

  const controller = new AbortController();
  let firstByteTimer: ReturnType<typeof setTimeout> | undefined;
  let reader: ReadableStreamDefaultReader<Uint8Array> | undefined;
  let timedOut = false;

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

  const detachAndRelease = () => {
    externalSignal?.removeEventListener("abort", onExternalAbort);
    releaseOnce();
  };

  try {
    type FirstByteOutcome =
      | { ok: true; firstChunk: Uint8Array; reader: ReadableStreamDefaultReader<Uint8Array>; contentType: string }
      | { ok: false; status: number; retryAfterSeconds: number | null };

    const firstBytePromise = (async (): Promise<FirstByteOutcome> => {
      try {
        const resp = await fetch(url, { ...init, signal: controller.signal });
        if (!resp.ok || !resp.body) {
          const retryAfterSeconds = parseRetryAfterSeconds(resp.headers.get("Retry-After"));
          resp.body?.cancel().catch(() => {});
          return { ok: false, status: resp.status || 502, retryAfterSeconds };
        }
        const rawContentType = (resp.headers.get("Content-Type") || "").toLowerCase();
        // Reject unexpected JSON error/wrapper payloads on a raw audio stream endpoint
        if (rawContentType.includes("application/json")) {
          resp.body.cancel().catch(() => {});
          return { ok: false, status: 502, retryAfterSeconds: null };
        }
        const localReader = resp.body.getReader();
        reader = localReader;
        while (true) {
          const { done, value } = await localReader.read();
          if (done) {
            return { ok: false, status: 502, retryAfterSeconds: null };
          }
          if (value && value.byteLength > 0) {
            const contentType = rawContentType.startsWith("audio/")
              ? rawContentType.split(";")[0].trim()
              : "audio/mpeg";
            return { ok: true, firstChunk: value, reader: localReader, contentType };
          }
        }
      } catch {
        return {
          ok: false,
          status: externalSignal?.aborted ? 499 : timedOut ? 504 : 503,
          retryAfterSeconds: null,
        };
      }
    })();

    const timeoutPromise = new Promise<FirstByteOutcome>((resolve) => {
      firstByteTimer = setTimeout(() => {
        timedOut = true;
        try {
          controller.abort();
        } catch {
          // Ignore abort errors
        }
        resolve({ ok: false, status: 504, retryAfterSeconds: null });
      }, firstByteTimeoutMs);
    });

    const opened = await Promise.race([firstBytePromise, timeoutPromise]);
    if (firstByteTimer !== undefined) {
      clearTimeout(firstByteTimer);
      firstByteTimer = undefined;
    }
    if (!opened.ok) {
      if (reader) {
        reader.cancel().catch(() => {});
      }
      detachAndRelease();
      return {
        ok: false,
        status: opened.status,
        retryAfterSeconds: opened.retryAfterSeconds,
        aborted: Boolean(externalSignal?.aborted),
      };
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
          while (true) {
            const { done, value } = await activeReader.read();
            if (done) {
              detachAndRelease();
              streamController.close();
              return;
            }
            if (value && value.byteLength > 0) {
              streamController.enqueue(value);
              return;
            }
          }
        } catch (err) {
          detachAndRelease();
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
        detachAndRelease();
      },
    });

    return { ok: true, stream, contentType: opened.contentType };
  } catch {
    if (firstByteTimer !== undefined) {
      clearTimeout(firstByteTimer);
    }
    if (reader) {
      reader.cancel().catch(() => {});
    }
    detachAndRelease();
    return {
      ok: false,
      status: externalSignal?.aborted ? 499 : 503,
      retryAfterSeconds: null,
      aborted: Boolean(externalSignal?.aborted),
    };
  }
}

/**
 * Official Fish Audio HTTP chunked streaming (`POST /v1/tts`, `Transfer-Encoding: chunked`).
 * Sends the entire paragraph intact with `condition_on_previous_chunks: true`, `latency: "balanced"`,
 * and `cf-aig-skip-cache: true` (so Cloudflare AI Gateway does not buffer the audio stream; our Worker
 * caches complete MP3s in R2 on clean EOF). Enforces Fish's 5-slot per-isolate concurrency ceiling.
 */
async function openFishAudioNativeStream(
  env: Env,
  text: string,
  voice: string,
  language: string,
  endpoint: string,
  externalSignal?: AbortSignal
): Promise<AudioStreamAttemptResult> {
  const token = (env.CF_AIG_TOKEN || "").trim();
  if (!token) {
    return { ok: false, status: 503, retryAfterSeconds: null, aborted: false };
  }

  let admission: EdgeLiveAdmissionHandle;
  try {
    admission = admitEdgeFishTtsCall(env, {
      skuId: "fish_audio:s3-pro-free",
      text,
      endpoint,
    });
  } catch (err) {
    const status = err instanceof EdgeBudgetAdmissionError ? err.httpStatus : 403;
    return {
      ok: false,
      status,
      retryAfterSeconds: status === 429 ? 1 : null,
      aborted: false,
    };
  }

  const releaseSlot = tryAcquireFishNativeSlot();
  if (!releaseSlot) {
    reconcileEdgeAdmission(admission, {
      succeeded: false,
      cancelled: true,
      reason: "fish_native_concurrency_limit",
    });
    return { ok: false, status: 429, retryAfterSeconds: 1, aborted: false };
  }

  const model = (env.FISH_TTS_MODEL || "s3-pro-free").trim() || "s3-pro-free";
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

  let openedOk = false;
  try {
    const attempt = await openAudioStreamWithFirstByteTimeout(
      endpoint,
      {
        method: "POST",
        headers,
        body: JSON.stringify(payload),
      },
      FISH_NATIVE_FIRST_BYTE_TIMEOUT_MS,
      externalSignal,
      releaseSlot
    );
    openedOk = attempt.ok;
    return attempt;
  } finally {
    if (openedOk) {
      reconcileEdgeAdmission(admission, {
        actualUnits: text.length,
        succeeded: true,
        reason: "fish_native_tts_opened",
      });
    } else {
      reconcileEdgeAdmission(admission, {
        succeeded: false,
        cancelled: true,
        reason: "fish_native_tts_failed",
      });
    }
  }
}

/**
 * Same-voice Fish Audio `s3-pro` synthesis via Vercel AI Gateway (`POST /v4/ai/speech-model`).
 * Sends the entire unsplit paragraph with `conditionOnPreviousChunks: true` and bounded
 * jittered retries honoring `Retry-After` on 429/5xx (never retrying 400/401/403/404).
 */
async function synthesizeViaVercelFishS3Pro(
  env: Env,
  text: string,
  voice: string,
  language: string,
  endpoint: string,
  maxAttempts = 2,
  externalSignal?: AbortSignal
): Promise<AudioBytesAttemptResult> {
  const token = (env.CF_AIG_TOKEN || "").trim();
  if (!token) {
    return { ok: false, status: 503, retryAfterSeconds: null, aborted: false };
  }

  let admission: EdgeLiveAdmissionHandle;
  try {
    admission = admitEdgeFishTtsCall(env, {
      skuId: "vercel_ai_gateway:fish-audio/s3-pro",
      text,
      endpoint,
    });
  } catch (err) {
    const status = err instanceof EdgeBudgetAdmissionError ? err.httpStatus : 403;
    return {
      ok: false,
      status,
      retryAfterSeconds: status === 429 ? 1 : null,
      aborted: false,
    };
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

  let lastStatus = 503;
  let lastRetryAfter: number | null = null;
  let synthesized = false;

  try {
    for (let attempt = 0; attempt < maxAttempts; attempt += 1) {
      if (externalSignal?.aborted) {
        return { ok: false, status: 499, retryAfterSeconds: null, aborted: true };
      }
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
          lastStatus = resp.status;
          lastRetryAfter = parseRetryAfterSeconds(resp.headers.get("Retry-After"));
          if (isRetryableTtsStatus(resp.status) && attempt + 1 < maxAttempts && !externalSignal?.aborted) {
            const slept = await abortableSleep(computeTtsRetryDelayMs(attempt, lastRetryAfter), externalSignal);
            if (!slept) {
              return { ok: false, status: 499, retryAfterSeconds: null, aborted: true };
            }
            continue;
          }
          return { ok: false, status: lastStatus, retryAfterSeconds: lastRetryAfter, aborted: false };
        }

        const rawContentType = (resp.headers.get("Content-Type") || "").toLowerCase();
        if (rawContentType.includes("application/json")) {
          const decoded = extractBase64AudioPayload(await resp.json());
          if (!decoded) {
            return { ok: false, status: 502, retryAfterSeconds: null, aborted: false };
          }
          synthesized = true;
          return { ok: true, bytes: decoded.buffer, contentType: "audio/mpeg" };
        }

        const rawBytes = await resp.arrayBuffer();
        if (rawBytes.byteLength === 0) {
          return { ok: false, status: 502, retryAfterSeconds: null, aborted: false };
        }

        // Fallback: handle JSON-encoded base64 even if upstream omitted application/json Content-Type
        const firstByte = new Uint8Array(rawBytes, 0, 1)[0];
        if (firstByte === 0x7b) {
          try {
            const parsed = JSON.parse(new TextDecoder().decode(rawBytes)) as unknown;
            const decoded = extractBase64AudioPayload(parsed);
            if (decoded) {
              synthesized = true;
              return { ok: true, bytes: decoded.buffer, contentType: "audio/mpeg" };
            }
            return { ok: false, status: 502, retryAfterSeconds: null, aborted: false };
          } catch {
            return { ok: false, status: 502, retryAfterSeconds: null, aborted: false };
          }
        }

        const contentType = rawContentType.startsWith("audio/")
          ? rawContentType.split(";")[0].trim()
          : "audio/mpeg";
        synthesized = true;
        return { ok: true, bytes: rawBytes, contentType };
      } catch {
        if (externalSignal?.aborted) {
          return { ok: false, status: 499, retryAfterSeconds: null, aborted: true };
        }
        lastStatus = 503;
        if (attempt + 1 < maxAttempts) {
          const slept = await abortableSleep(computeTtsRetryDelayMs(attempt, null), externalSignal);
          if (!slept) {
            return { ok: false, status: 499, retryAfterSeconds: null, aborted: true };
          }
          continue;
        }
        return { ok: false, status: lastStatus, retryAfterSeconds: lastRetryAfter, aborted: false };
      }
    }
    return { ok: false, status: lastStatus, retryAfterSeconds: lastRetryAfter, aborted: false };
  } finally {
    if (synthesized) {
      reconcileEdgeAdmission(admission, {
        actualUnits: text.length,
        succeeded: true,
        reason: "vercel_fish_tts_ok",
      });
    } else {
      reconcileEdgeAdmission(admission, {
        succeeded: false,
        cancelled: true,
        reason: "vercel_fish_tts_failed",
      });
    }
  }
}

type HedgedFishTtsResult =
  | { kind: "stream"; stream: ReadableStream<Uint8Array>; contentType: string; ttsProvider: "fish_audio_stream" }
  | { kind: "bytes"; bytes: ArrayBuffer; contentType: string; ttsProvider: "vercel_fish_s3_pro" }
  | { kind: "error"; status: number; retryAfterSeconds: number | null; aborted: boolean };

/**
 * Same-voice parallel hedge across Fish Audio's two exact-same `s3-pro` endpoints:
 *   1. T=0ms: Official Fish Audio HTTP chunked streaming (`custom-fish-audio/v1/tts`).
 *      If byte 1 arrives within `hedgeDelayMs`, ZERO secondary request is sent (0% overhead).
 *   2. T=hedgeDelayMs (or immediately if native fails fast / hits 5-slot cap): Same-voice
 *      `fish-audio/s3-pro` via Vercel AI Gateway launches in parallel while keeping native alive.
 *   3. Whichever exact-same-voice route produces playable audio FIRST wins and aborts the loser.
 *   4. Request cancellation aborts BOTH branches immediately without leaking concurrency slots.
 * NEVER falls back to `edge_tts` or any different voice.
 */
async function openHedgedFishAudioTts(
  env: Env,
  text: string,
  voice: string,
  language: string,
  endpoints: {
    nativeEndpoint: string | null;
    vercelEndpoint: string | null;
  },
  requestSignal?: AbortSignal
): Promise<HedgedFishTtsResult> {
  if (requestSignal?.aborted) {
    return { kind: "error", status: 499, retryAfterSeconds: null, aborted: true };
  }

  const model = (env.FISH_TTS_MODEL || "s3-pro-free").trim() || "s3-pro-free";
  const defaultDelay = model.endsWith("-free") ? FISH_FREE_HEDGE_DELAY_MS : FISH_PAID_HEDGE_DELAY_MS;
  const configured = Number(env.FISH_TTS_HEDGE_DELAY_MS);
  const hedgeDelayMs =
    Number.isFinite(configured) && configured >= 10 && configured <= 15_000
      ? Math.round(configured)
      : defaultDelay;

  return new Promise<HedgedFishTtsResult>((resolve) => {
    let settled = false;
    let nativeDone = !endpoints.nativeEndpoint;
    let vercelStarted = false;
    let vercelDone = !endpoints.vercelEndpoint;
    let hedgeTimer: ReturnType<typeof setTimeout> | undefined;
    let nativeFailure: { status: number; retryAfterSeconds: number | null } | null = null;
    let vercelFailure: { status: number; retryAfterSeconds: number | null } | null = null;

    const nativeAbort = new AbortController();
    const vercelAbort = new AbortController();

    const clearTimer = () => {
      if (hedgeTimer !== undefined) {
        clearTimeout(hedgeTimer);
        hedgeTimer = undefined;
      }
    };

    const onRequestAbort = () => {
      try {
        nativeAbort.abort();
      } catch {
        // Ignore abort errors
      }
      try {
        vercelAbort.abort();
      } catch {
        // Ignore abort errors
      }
      finish({ kind: "error", status: 499, retryAfterSeconds: null, aborted: true });
    };

    const finish = (result: HedgedFishTtsResult) => {
      if (settled) return;
      settled = true;
      clearTimer();
      requestSignal?.removeEventListener("abort", onRequestAbort);
      resolve(result);
    };

    requestSignal?.addEventListener("abort", onRequestAbort, { once: true });

    const maybeFinishError = () => {
      if (nativeDone && (vercelDone || !endpoints.vercelEndpoint)) {
        const rateLimited =
          vercelFailure?.status === 429 ||
          (nativeFailure?.status === 429 && (!vercelFailure || vercelFailure.status === 429));
        const retryAfterSeconds = vercelFailure?.retryAfterSeconds ?? nativeFailure?.retryAfterSeconds ?? null;
        finish({
          kind: "error",
          status: rateLimited ? 429 : 503,
          retryAfterSeconds,
          aborted: Boolean(requestSignal?.aborted),
        });
      }
    };

    const startVercel = () => {
      if (settled || vercelStarted || !endpoints.vercelEndpoint) return;
      vercelStarted = true;
      clearTimer();
      const vercelEndpoint = endpoints.vercelEndpoint;
      void synthesizeViaVercelFishS3Pro(env, text, voice, language, vercelEndpoint, 2, vercelAbort.signal)
        .then((vercelResult) => {
          vercelDone = true;
          if (settled) return;
          if (vercelResult.ok && vercelResult.bytes.byteLength > 0) {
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
          if (!vercelResult.ok) {
            vercelFailure = {
              status: vercelResult.status,
              retryAfterSeconds: vercelResult.retryAfterSeconds,
            };
          }
          maybeFinishError();
        })
        .catch(() => {
          vercelDone = true;
          vercelFailure = { status: 503, retryAfterSeconds: null };
          maybeFinishError();
        });
    };

    if (!endpoints.nativeEndpoint) {
      startVercel();
      return;
    }

    if (endpoints.vercelEndpoint) {
      hedgeTimer = setTimeout(startVercel, hedgeDelayMs);
    }

    void openFishAudioNativeStream(
      env,
      text,
      voice,
      language,
      endpoints.nativeEndpoint,
      nativeAbort.signal
    )
      .then((fishResult) => {
        nativeDone = true;
        if (settled) {
          if (fishResult.ok) {
            fishResult.stream.cancel().catch(() => {});
          }
          return;
        }
        if (fishResult.ok) {
          try {
            vercelAbort.abort();
          } catch {
            // Ignore abort errors
          }
          finish({
            kind: "stream",
            stream: fishResult.stream,
            contentType: fishResult.contentType,
            ttsProvider: "fish_audio_stream",
          });
          return;
        }
        nativeFailure = {
          status: fishResult.status,
          retryAfterSeconds: fishResult.retryAfterSeconds,
        };
        // Native stream failed fast — launch same-voice Vercel immediately without waiting for hedgeTimer
        if (endpoints.vercelEndpoint && !vercelStarted) {
          startVercel();
        } else {
          maybeFinishError();
        }
      })
      .catch(() => {
        nativeDone = true;
        nativeFailure = { status: 503, retryAfterSeconds: null };
        if (settled) return;
        if (endpoints.vercelEndpoint && !vercelStarted) {
          startVercel();
        } else {
          maybeFinishError();
        }
      });
  });
}

/**
 * Direct Cloudflare AI Gateway HTTP stream for Xiaomi MiMo TTS (`POST custom-xiaomi-mimo/v1/audio/speech`).
 * Retries once with bounded jittered backoff on HTTP 429 (honoring `Retry-After`) before byte 1.
 */
async function openXiaomiMimoStream(
  env: Env,
  text: string,
  voice: string,
  endpoint: string,
  externalSignal?: AbortSignal
): Promise<AudioStreamAttemptResult> {
  const token = (env.CF_AIG_TOKEN || "").trim();
  if (!token) {
    return { ok: false, status: 503, retryAfterSeconds: null, aborted: false };
  }

  const model = (env.MIMO_TTS_MODEL || "mimo-v2.6-tts").trim() || "mimo-v2.6-tts";
  const headers: Record<string, string> = {
    "Content-Type": "application/json",
    "cf-aig-authorization": `Bearer ${token}`,
    "cf-aig-skip-cache": "true",
    "cf-aig-metadata": edgeAIGatewayMetadata("tts:xiaomi_mimo_stream", "user_tap_tts"),
  };
  if (env.CF_AIG_BYOK_ALIAS) {
    headers["cf-aig-byok-alias"] = env.CF_AIG_BYOK_ALIAS;
  }

  const body = JSON.stringify({
    model,
    voice,
    input: text,
    response_format: "mp3",
  });

  const maxAttempts = 2;
  let lastResult: AudioStreamAttemptResult = {
    ok: false,
    status: 503,
    retryAfterSeconds: null,
    aborted: false,
  };

  for (let attempt = 0; attempt < maxAttempts; attempt += 1) {
    const result = await openAudioStreamWithFirstByteTimeout(
      endpoint,
      { method: "POST", headers, body },
      MIMO_STREAM_FIRST_BYTE_TIMEOUT_MS,
      externalSignal
    );
    if (result.ok || result.aborted) {
      return result;
    }
    lastResult = result;
    if (result.status === 429 && attempt + 1 < maxAttempts) {
      const slept = await abortableSleep(
        computeTtsRetryDelayMs(attempt, result.retryAfterSeconds),
        externalSignal
      );
      if (!slept) {
        return { ok: false, status: 499, retryAfterSeconds: null, aborted: true };
      }
      continue;
    }
    return result;
  }
  return lastResult;
}

type EdgeTtsSkuId =
  | "fish_audio:s3-pro-free"
  | "vercel_ai_gateway:fish-audio/s3-pro"
  | "xiaomi_mimo:mimo-v2.6-tts";

/**
 * Direct O(1) fail-closed policy check for Edge TTS synthesis (Fish / Vercel Fish / MiMo).
 * Enforces kill-switch, SKU registry approval, promo expiry (`2027-01-01T08:00:00Z`),
 * input length bounds, per-action cost cap, and Cloudflare AI Gateway routing without
 * allocating throwaway per-request audit ledgers or prematurely reconciling before `fetch()`.
 */
function evaluateEdgeTtsPolicy(
  env: Env,
  params: {
    skuId: EdgeTtsSkuId;
    charCount: number;
    endpoint: string;
    nowMs?: number;
  }
): EdgeSkuPricingSpec {
  const nowMs = params.nowMs ?? Date.now();
  if (isEdgeCostKillSwitchActive(env)) {
    throw new EdgeBudgetAdmissionError("Global cost kill-switch is active.", {
      reason: "kill_switch_active",
      skuId: params.skuId,
      httpStatus: 503,
    });
  }
  const spec = EDGE_SKU_REGISTRY[params.skuId];
  if (!spec) {
    throw new EdgeBudgetAdmissionError(`Unknown Edge TTS SKU '${params.skuId}'.`, {
      reason: "unknown_sku",
      skuId: params.skuId,
      httpStatus: 403,
    });
  }
  if (spec.gatewayRequired && !isCloudflareGatewayEndpoint(params.endpoint)) {
    throw new EdgeBudgetAdmissionError(
      `Direct gateway bypass detected for '${params.skuId}'.`,
      {
        reason: "gateway_bypass_detected",
        skuId: params.skuId,
        httpStatus: 403,
      }
    );
  }
  if (spec.maxInputUnits !== null && params.charCount > spec.maxInputUnits) {
    throw new EdgeBudgetAdmissionError(
      `TTS input length ${params.charCount} exceeds SKU limit ${spec.maxInputUnits}.`,
      {
        reason: "input_limit_exceeded",
        skuId: params.skuId,
        httpStatus: 400,
      }
    );
  }

  const mimoExplicitlyApproved =
    params.skuId === "xiaomi_mimo:mimo-v2.6-tts" &&
    (env.EDGE_MIMO_TTS_APPROVED || "").trim().toLowerCase() === "true";

  if (spec.approvalStatus === "unapproved" && !mimoExplicitlyApproved) {
    throw new EdgeBudgetAdmissionError(
      `SKU '${params.skuId}' is unapproved pending account pricing/commercial verification (fail-closed).`,
      {
        reason: "unapproved_sku",
        skuId: params.skuId,
        httpStatus: 403,
      }
    );
  }
  if (mimoExplicitlyApproved) {
    return spec;
  }

  const tier = effectiveEdgeTier(spec, nowMs);
  if (tier === "zero_unit_cost" || tier === "time_limited_free") {
    return spec;
  }
  if (tier === "unknown") {
    throw new EdgeBudgetAdmissionError(
      `SKU '${params.skuId}' has unknown pricing or expired promo without verified post-promo price (fail-closed).`,
      {
        reason: spec.billingTier === "time_limited_free" ? "promo_expired" : "missing_price",
        skuId: params.skuId,
        httpStatus: 403,
      }
    );
  }

  const allowPaidPostPromo =
    (env.EDGE_TTS_ALLOW_PAID_POST_PROMO || "").trim().toLowerCase() === "true";
  if (!allowPaidPostPromo) {
    throw new EdgeBudgetAdmissionError(
      `SKU '${params.skuId}' requires paid execution (${tier}) without EDGE_TTS_ALLOW_PAID_POST_PROMO=true.`,
      {
        reason: spec.billingTier === "time_limited_free" ? "promo_expired" : "paid_fallback_disallowed",
        skuId: params.skuId,
        httpStatus: 403,
      }
    );
  }

  const estimatedMicroUsd = estimateEdgeCostMicroUsd(params.skuId, Math.max(1, params.charCount), nowMs);
  if (estimatedMicroUsd === null) {
    throw new EdgeBudgetAdmissionError(`Unit price missing for '${params.skuId}'.`, {
      reason: "missing_price",
      skuId: params.skuId,
      httpStatus: 403,
    });
  }
  const perActionCap = resolveEdgeSafetyLimits(env).perActionMicroUsd;
  if (perActionCap !== undefined && perActionCap !== null && estimatedMicroUsd > perActionCap) {
    throw new EdgeBudgetAdmissionError(
      `Estimated TTS cost ${estimatedMicroUsd} microUSD exceeds per-action cap ${perActionCap} microUSD.`,
      {
        reason: "action_budget_exceeded",
        skuId: params.skuId,
        httpStatus: 429,
      }
    );
  }

  return spec;
}

export async function handleCachedTtsSynthesize(
  request: Request,
  env: Env,
  ctx?: Pick<ExecutionContext, "waitUntil">,
  upstreamFetcher?: (req: Request) => Promise<Response>,
  optionsOrUserId?: string | { nowMs?: number; authenticatedUserId?: string }
): Promise<Response> {
  const options =
    typeof optionsOrUserId === "string"
      ? { authenticatedUserId: optionsOrUserId }
      : optionsOrUserId;
  const authenticatedUserId = options?.authenticatedUserId;
  if (request.signal?.aborted) {
    return Response.json(
      { code: "TTS_REQUEST_CANCELLED", message: "TTS synthesis request was cancelled." },
      { status: 499, headers: { "Cache-Control": "no-store" } }
    );
  }

  const rawBody = await request.text();
  interface TtsProxyBody {
    text?: string;
    provider?: string;
    voice_id?: string;
    voice?: string;
    language?: string;
    lang?: string;
    speed?: number | string;
    visibility_zone?: string;
    privacy_zone?: string;
  }

  let parsedBody: TtsProxyBody | null = null;
  try {
    parsedBody = JSON.parse(rawBody) as TtsProxyBody | null;
  } catch {
    parsedBody = null;
  }

  const rawText = typeof parsedBody?.text === "string" ? parsedBody.text.trim() : "";
  if (!parsedBody || !rawText) {
    return Response.json(
      { code: "INVALID_TTS_REQUEST", message: "Request body must be valid JSON with a non-empty text field." },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }
  const normalizedText = normalizeCacheText(rawText);
  const rawProvider = (parsedBody.provider || "edge_tts").trim();
  if (
    rawProvider !== "fish_audio" &&
    rawProvider !== "xiaomi_mimo" &&
    rawProvider !== "edge_tts"
  ) {
    return Response.json(
      { code: "INVALID_TTS_PROVIDER", message: `Unsupported TTS provider '${rawProvider}'.` },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }
  const rawVoice = (parsedBody.voice_id || parsedBody.voice || "en-US-AriaNeural").trim();
  const lang = (parsedBody.language || parsedBody.lang || "").trim();

  const voiceCheck = validateVoiceForSynthesis({
    provider: rawProvider,
    voiceId: rawVoice,
    language: lang,
  });
  if (!voiceCheck.ok) {
    return Response.json(
      {
        code: voiceCheck.code,
        provider: rawProvider,
        voice_id: rawVoice,
        fallback_voice_id: voiceCheck.fallbackVoiceId,
        message: voiceCheck.message,
      },
      { status: voiceCheck.status, headers: { "Cache-Control": "no-store" } }
    );
  }

  const requestedProvider = voiceCheck.provider;
  const requestedVoice = voiceCheck.providerVoiceId;
  const isPrivate = isPrivateVisibilityZone(parsedBody.visibility_zone, parsedBody.privacy_zone);
  const bucket = isPrivate ? undefined : env.CONTENT_BUCKET;
  let r2Key: string | null = null;
  const trustedWorkerTierHeader = hasValidWorkerSecret(request, env)
    ? request.headers.get("X-ReaderPod-Verified-Tier")
    : null;

  // Fail-closed Standard AI voices tier gate BEFORE R2 cache or Django forwarding:
  // Free (non-trial) accounts cannot access Standard AI voices (402 TIER_REQUIRED);
  // Plus, Pro, and active Trial accounts enjoy unlimited 0-cost Standard AI voices.
  if (requestedProvider === "edge_tts") {
    const standardQuotaGate = await enforceEdgeUserQuota({
      env,
      userId: authenticatedUserId,
      clientIp: getClientIp(request),
      trustedWorkerTierHeader,
      skuId: "edge_tts:neural",
      capability: "tts_standard",
      estimatedUnits: utf8ByteLength(rawText),
      cacheHit: false,
      nowMs: options?.nowMs,
    });
    if (!standardQuotaGate.allowed) {
      return standardQuotaGate.response;
    }
  }

  if (bucket && normalizedText) {
    const speed =
      parsedBody.speed !== undefined && parsedBody.speed !== null ? String(parsedBody.speed) : "1";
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
          const cachedContentType = cached.httpMetadata?.contentType || "audio/mpeg";
          const cachedBytes = new Uint8Array(await cached.arrayBuffer());
          // Auto-heal corrupt / all-zero R2 entries (e.g., from mid-stream cancellations)
          // by falling through to live synthesis so the entry is cleanly overwritten.
          if (isValidAudioBytes(cachedBytes, cachedContentType)) {
            // Ensure Free/Plus accounts cannot bypass Pro Frontier TTS gating via shared R2 cache,
            // while Pro/Trial R2 hits consume 0 micro-USD and 0 frontier seconds.
            if (requestedProvider === "fish_audio" || requestedProvider === "xiaomi_mimo") {
              const frontierHitGate = await enforceEdgeUserQuota({
                env,
                userId: authenticatedUserId,
                clientIp: getClientIp(request),
                trustedWorkerTierHeader,
                skuId:
                  requestedProvider === "fish_audio"
                    ? "fish_audio:s3-pro-free"
                    : "xiaomi_mimo:mimo-v2.6-tts",
                capability: "tts_frontier",
                estimatedUnits: 0,
                cacheHit: true,
                nowMs: options?.nowMs,
              });
              if (!frontierHitGate.allowed) {
                return frontierHitGate.response;
              }
            }
            const hitHeaders: Record<string, string> = {
              "Content-Type": cachedContentType,
              "X-ReaderPod-Cache": "HIT",
              "Cache-Control": "public, max-age=86400",
            };
            if (cachedProvider) {
              hitHeaders["X-ReaderPod-TTS-Provider"] = cachedProvider;
            }
            return new Response(cachedBytes, {
              status: 200,
              headers: hitHeaders,
            });
          }
        }
      }
    } catch {
      // Fall through to TTS synthesis on R2 read error
    }
  }

  const fetchUpstream = (req: Request): Promise<Response> =>
    upstreamFetcher ? upstreamFetcher(req) : fetchDjangoContainer(env, req);

  const persistBytesAndReturn = async (
    audioBytes: ArrayBuffer,
    contentType: string,
    ttsProvider: string,
    status = 200
  ): Promise<Response> => {
    const view = new Uint8Array(audioBytes);
    if (
      bucket &&
      r2Key &&
      audioBytes.byteLength > 0 &&
      !request.signal?.aborted &&
      isValidAudioBytes(view, contentType)
    ) {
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
        "X-ReaderPod-Cache": isPrivate ? "BYPASS" : "MISS",
        "X-ReaderPod-TTS-Provider": ttsProvider,
        ...(isPrivate ? { "Cache-Control": "private, no-store" } : {}),
      },
    });
  };

  /**
   * Single pass-through streaming wrapper (no `ReadableStream.tee()`):
   * - Streams upstream audio bytes to the client immediately with zero extra TTFB delay.
   * - Persists complete, validated audio bytes to R2 ONLY on clean EOF (never on cancel/abort).
   * - On client cancel, request abort, or upstream mid-stream error, immediately cancels/aborts
   *   the upstream reader (releasing concurrency slots) and discards partial bytes (never cached).
   */
  const streamAndCacheResponse = (
    bodyStream: ReadableStream<Uint8Array>,
    contentType: string,
    ttsProvider: string,
    status = 200
  ): Response => {
    const reader = bodyStream.getReader();
    const cacheKeyToWrite = bucket && r2Key ? r2Key : null;
    const chunks: Uint8Array[] = [];
    let totalBytes = 0;
    let exceededCap = false;
    let finalized = false;
    let cancelled = false;

    const abortBuffering = () => {
      cancelled = true;
      finalized = true;
      chunks.length = 0;
      totalBytes = 0;
    };

    const onRequestAbort = () => {
      if (finalized) return;
      abortBuffering();
      reader.cancel("client_aborted").catch(() => {});
    };

    const cleanup = () => {
      request.signal?.removeEventListener("abort", onRequestAbort);
    };

    request.signal?.addEventListener("abort", onRequestAbort, { once: true });

    const responseBody = new ReadableStream<Uint8Array>({
      async pull(streamController) {
        if (finalized || cancelled || request.signal?.aborted) {
          abortBuffering();
          cleanup();
          reader.cancel("client_aborted").catch(() => {});
          try {
            streamController.close();
          } catch {
            // Controller may already be closed/cancelled
          }
          return;
        }
        try {
          while (true) {
            const { done, value } = await reader.read();
            if (done) {
              // Per WHATWG Streams, `reader.cancel()` resolves an in-flight `reader.read()` with
              // `{ done: true }`. Check `finalized || cancelled` BEFORE marking finalized so a
              // cancelled stream NEVER writes empty/zero-filled buffers to R2.
              const abortedOrCancelled = finalized || cancelled || Boolean(request.signal?.aborted);
              finalized = true;
              try {
                reader.releaseLock();
              } catch {
                // Lock may already be released on cancel
              }
              cleanup();
              if (abortedOrCancelled) {
                chunks.length = 0;
                totalBytes = 0;
                return;
              }
              if (bucket && cacheKeyToWrite && chunks.length > 0 && totalBytes > 0 && !exceededCap) {
                const fullBytes = concatUint8Arrays(chunks, totalBytes);
                chunks.length = 0;
                totalBytes = 0;
                const fullView = new Uint8Array(fullBytes);
                if (fullView.byteLength > 0 && isValidAudioBytes(fullView, contentType)) {
                  const putPromise = bucket.put(cacheKeyToWrite, fullBytes, {
                    httpMetadata: { contentType },
                    customMetadata: { ttsProvider },
                  });
                  if (ctx) {
                    void scheduleR2Write(ctx, putPromise);
                  } else {
                    await scheduleR2Write(undefined, putPromise);
                  }
                }
              } else {
                chunks.length = 0;
                totalBytes = 0;
              }
              streamController.close();
              return;
            }
            if (finalized || cancelled || request.signal?.aborted) {
              abortBuffering();
              cleanup();
              reader.cancel("client_aborted").catch(() => {});
              return;
            }
            if (value && value.byteLength > 0) {
              if (cacheKeyToWrite && !exceededCap) {
                if (totalBytes + value.byteLength <= MAX_TTS_CACHE_BYTES) {
                  // Clone chunk before storing so buffering never aliases a buffer handed to enqueue().
                  chunks.push(value.slice());
                  totalBytes += value.byteLength;
                } else {
                  exceededCap = true;
                  chunks.length = 0;
                  totalBytes = 0;
                }
              }
              streamController.enqueue(value);
              return;
            }
          }
        } catch (err) {
          abortBuffering();
          cleanup();
          reader.cancel().catch(() => {});
          streamController.error(err);
        }
      },
      cancel(reason) {
        abortBuffering();
        cleanup();
        return reader.cancel(reason).catch(() => {});
      },
    });

    return new Response(responseBody, {
      status,
      headers: {
        "Content-Type": contentType,
        "X-ReaderPod-Cache": isPrivate ? "BYPASS" : "MISS",
        "X-ReaderPod-TTS-Provider": ttsProvider,
        ...(isPrivate ? { "Cache-Control": "private, no-store" } : {}),
      },
    });
  };

  const policyErrorResponse = (err: EdgeBudgetAdmissionError, provider: string): Response => {
    const code = err.reason === "kill_switch_active" ? "KILL_SWITCH_ACTIVE" : "TTS_BILLING_NOT_APPROVED";
    return Response.json(
      {
        code,
        reason: err.reason,
        provider,
        voice_id: requestedVoice,
        message: err.message,
      },
      { status: err.httpStatus, headers: { "Cache-Control": "no-store" } }
    );
  };

  const accountId = env.CF_ACCOUNT_ID || env.CF_AI_GATEWAY_ACCOUNT_ID || "d8f6630c7869111a5139bc5ed4d24ace";
  const gatewayId = env.CF_AIG_GATEWAY_ID || env.CF_AI_GATEWAY_ID || "readerpod-ai-gateway";

  // STRICT SAME-VOICE POLICY (Zero silent cross-voice fallback):
  //   `fish_audio`:
  //     1. Fail-closed upfront policy check (kill-switch, promo expiry, input bounds, gateway URL).
  //     2. User quota ledger admission check (anti-abuse tier & multi-model spend cap).
  //     3. Parallel same-voice hedge between Fish native HTTP chunked stream and Vercel Fish s3-pro.
  //     NEVER falls back to `edge_tts` or any different voice.
  if (requestedProvider === "fish_audio") {
    const utf8Bytes = utf8ByteLength(rawText);
    const quotaGate = await enforceEdgeUserQuota({
      env,
      userId: authenticatedUserId,
      clientIp: getClientIp(request),
      trustedWorkerTierHeader,
      skuId: "fish_audio:s3-pro-free",
      capability: "tts_frontier",
      estimatedUnits: utf8Bytes,
      cacheHit: false,
      nowMs: options?.nowMs,
    });
    if (!quotaGate.allowed) {
      return quotaGate.response;
    }

    if (env.CF_AIG_TOKEN) {
      const nativeEndpoint = `https://gateway.ai.cloudflare.com/v1/${accountId}/${gatewayId}/custom-fish-audio/v1/tts`;
      const vercelEndpoint = `https://gateway.ai.cloudflare.com/v1/${accountId}/${gatewayId}/custom-vercel-ai-gateway/v4/ai/speech-model`;

      let allowedNative: string | null = null;
      let allowedVercel: string | null = null;
      let firstPolicyErr: EdgeBudgetAdmissionError | null = null;

      try {
        evaluateEdgeTtsPolicy(env, {
          skuId: "fish_audio:s3-pro-free",
          charCount: rawText.length,
          endpoint: nativeEndpoint,
          nowMs: options?.nowMs,
        });
        allowedNative = nativeEndpoint;
      } catch (err) {
        if (err instanceof EdgeBudgetAdmissionError) {
          firstPolicyErr = err;
        }
      }

      try {
        evaluateEdgeTtsPolicy(env, {
          skuId: "vercel_ai_gateway:fish-audio/s3-pro",
          charCount: rawText.length,
          endpoint: vercelEndpoint,
          nowMs: options?.nowMs,
        });
        allowedVercel = vercelEndpoint;
      } catch (err) {
        if (err instanceof EdgeBudgetAdmissionError && !firstPolicyErr) {
          firstPolicyErr = err;
        }
      }

      if (!allowedNative && !allowedVercel) {
        await reconcileEdgeUserQuota(quotaGate, { succeeded: false, actualMicroUsd: 0, actualUnits: 0 });
        return firstPolicyErr
          ? policyErrorResponse(firstPolicyErr, "fish_audio")
          : Response.json(
              {
                code: "TTS_BILLING_NOT_APPROVED",
                provider: "fish_audio",
                voice_id: requestedVoice,
                message: "Fish Audio synthesis is currently disabled by billing policy.",
              },
              { status: 403, headers: { "Cache-Control": "no-store" } }
            );
      }

      const winner = await openHedgedFishAudioTts(
        env,
        rawText,
        requestedVoice,
        lang,
        { nativeEndpoint: allowedNative, vercelEndpoint: allowedVercel },
        request.signal
      );
      if (winner.kind === "stream") {
        await scheduleR2Write(
          ctx,
          reconcileEdgeUserQuota(quotaGate, { succeeded: true, actualUnits: utf8Bytes })
        );
        return streamAndCacheResponse(winner.stream, winner.contentType, winner.ttsProvider);
      }
      if (winner.kind === "bytes") {
        await scheduleR2Write(
          ctx,
          reconcileEdgeUserQuota(quotaGate, { succeeded: true, actualUnits: utf8Bytes })
        );
        return persistBytesAndReturn(winner.bytes, winner.contentType, winner.ttsProvider);
      }
      if (winner.aborted) {
        await reconcileEdgeUserQuota(quotaGate, { succeeded: false, actualMicroUsd: 0, actualUnits: 0 });
        return Response.json(
          { code: "TTS_REQUEST_CANCELLED", provider: "fish_audio", voice_id: requestedVoice, message: "Request cancelled." },
          { status: 499, headers: { "Cache-Control": "no-store" } }
        );
      }
      if (winner.status === 429) {
        await reconcileEdgeUserQuota(quotaGate, { succeeded: false, actualMicroUsd: 0, actualUnits: 0 });
        const retryAfter = String(Math.max(1, Math.ceil(winner.retryAfterSeconds ?? 2)));
        return Response.json(
          {
            code: "TTS_RATE_LIMITED",
            provider: "fish_audio",
            voice_id: requestedVoice,
            retry_after_seconds: Number(retryAfter),
            message: "Fish Audio rate limit reached. Please retry shortly.",
          },
          { status: 429, headers: { "Cache-Control": "no-store", "Retry-After": retryAfter } }
        );
      }
    } else if (upstreamFetcher) {
      const sameVoiceReq = new Request(request.url, {
        method: request.method,
        headers: request.headers,
        body: rawBody,
        signal: request.signal,
      });
      const upstreamResp = await fetchUpstream(sameVoiceReq);
      if (upstreamResp.ok && upstreamResp.body) {
        await scheduleR2Write(
          ctx,
          reconcileEdgeUserQuota(quotaGate, { succeeded: true, actualUnits: utf8Bytes })
        );
        const contentType = upstreamResp.headers.get("Content-Type") || "audio/mpeg";
        return streamAndCacheResponse(upstreamResp.body, contentType, "fish_audio_stream", upstreamResp.status);
      }
    }

    await reconcileEdgeUserQuota(quotaGate, { succeeded: false, actualMicroUsd: 0, actualUnits: 0 });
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

  // `xiaomi_mimo`: fail-closed billing governance + user quota ledger + direct Cloudflare AI Gateway stream (ZERO fallback to edge_tts)
  if (requestedProvider === "xiaomi_mimo") {
    const mimoEndpoint = `https://gateway.ai.cloudflare.com/v1/${accountId}/${gatewayId}/custom-xiaomi-mimo/v1/audio/speech`;
    try {
      evaluateEdgeTtsPolicy(env, {
        skuId: "xiaomi_mimo:mimo-v2.6-tts",
        charCount: rawText.length,
        endpoint: mimoEndpoint,
        nowMs: options?.nowMs,
      });
    } catch (err) {
      if (err instanceof EdgeBudgetAdmissionError) {
        return policyErrorResponse(err, "xiaomi_mimo");
      }
      return Response.json(
        {
          code: "TTS_BILLING_NOT_APPROVED",
          provider: "xiaomi_mimo",
          voice_id: requestedVoice,
          message: "MiMo TTS is currently disabled by billing policy.",
        },
        { status: 403, headers: { "Cache-Control": "no-store" } }
      );
    }

    const utf8Bytes = utf8ByteLength(rawText);
    const quotaGate = await enforceEdgeUserQuota({
      env,
      userId: authenticatedUserId,
      clientIp: getClientIp(request),
      trustedWorkerTierHeader,
      skuId: "xiaomi_mimo:mimo-v2.6-tts",
      capability: "tts_frontier",
      estimatedUnits: utf8Bytes,
      cacheHit: false,
      nowMs: options?.nowMs,
    });
    if (!quotaGate.allowed) {
      return quotaGate.response;
    }

    if (env.CF_AIG_TOKEN) {
      const mimoResult = await openXiaomiMimoStream(env, rawText, requestedVoice, mimoEndpoint, request.signal);
      if (mimoResult.ok) {
        await scheduleR2Write(
          ctx,
          reconcileEdgeUserQuota(quotaGate, { succeeded: true, actualUnits: utf8Bytes })
        );
        return streamAndCacheResponse(mimoResult.stream, mimoResult.contentType, "xiaomi_mimo_stream");
      }
      if (mimoResult.aborted) {
        await reconcileEdgeUserQuota(quotaGate, { succeeded: false, actualMicroUsd: 0, actualUnits: 0 });
        return Response.json(
          { code: "TTS_REQUEST_CANCELLED", provider: "xiaomi_mimo", voice_id: requestedVoice, message: "Request cancelled." },
          { status: 499, headers: { "Cache-Control": "no-store" } }
        );
      }
      if (mimoResult.status === 429) {
        await reconcileEdgeUserQuota(quotaGate, { succeeded: false, actualMicroUsd: 0, actualUnits: 0 });
        const retryAfter = String(Math.max(1, Math.ceil(mimoResult.retryAfterSeconds ?? 2)));
        return Response.json(
          {
            code: "TTS_RATE_LIMITED",
            provider: "xiaomi_mimo",
            voice_id: requestedVoice,
            retry_after_seconds: Number(retryAfter),
            message: "MiMo TTS rate limit reached. Please retry shortly.",
          },
          { status: 429, headers: { "Cache-Control": "no-store", "Retry-After": retryAfter } }
        );
      }
    }

    await reconcileEdgeUserQuota(quotaGate, { succeeded: false, actualMicroUsd: 0, actualUnits: 0 });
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

  // `edge_tts`: stream from Django StreamingHttpResponse with canonical voice ID and abort propagation
  const forwardBody =
    requestedVoice !== rawVoice
      ? JSON.stringify({ ...parsedBody, provider: requestedProvider, voice_id: requestedVoice })
      : rawBody;
  const forwarded = new Request(request.url, {
    method: request.method,
    headers: request.headers,
    body: forwardBody,
    signal: request.signal,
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
  private readonly releaseContainer: Parameters<typeof nativeReleaseContainerFetch>[0];
  private readonly releaseOperatorHost?: string;
  defaultPort = 8000;
  pingEndpoint = "localhost/v1/health";
  sleepAfter = "16m";

  override async fetch(request: Request): Promise<Response> {
    if (request.signal?.aborted) {
      return Response.json(
        {
          code: "DJANGO_CONTAINER_TIMEOUT",
          message: "Django container request aborted before dispatch.",
        },
        { status: 504, headers: { "Cache-Control": "no-store" } }
      );
    }
    const forwardContainer = async (): Promise<Response> => {
      try {
        const upstream = await super.fetch(request);
        return await bufferContainerProxyResponse(upstream, { preserveStreaming: true });
      } catch (error) {
        const aborted = request.signal?.aborted || isUpstreamTimeoutError(error);
        return Response.json(
          {
            code: aborted ? "DJANGO_CONTAINER_TIMEOUT" : "DJANGO_CONTAINER_UNAVAILABLE",
            message: aborted
              ? "Django container request timed out or was aborted."
              : "Django container proxy error.",
          },
          {
            status: aborted ? 504 : 502,
            headers: {
              "Cache-Control": "no-store",
              "X-ReaderPod-Container-Error": aborted ? "timeout" : "unavailable",
            },
          }
        );
      }
    };
    const trace = readingVerifyTrace(request);
    return trace
      ? observeReadingVerify(trace, "container", request, forwardContainer)
      : forwardContainer();
  }

  async nativeReleaseFetch(readiness: boolean, nonce: string, workerServiceSecret: string): Promise<Response> {
    return nativeReleaseContainerFetch(this.releaseContainer, this.releaseOperatorHost, readiness, nonce, workerServiceSecret,
      signal => this.start(undefined, { signal, portToCheck: this.defaultPort }),
      () => this.renewActivityTimeout());
  }

  override onStart() {
    observeReadingVerifyPortReady();
    return super.onStart();
  }

  constructor(ctx: DurableObjectState & { readonly container?: Parameters<typeof nativeReleaseContainerFetch>[0] }, env: Env) {
    super(ctx, env);
    assertStagingDatabaseIsolation(env);
    // The legacy SDK public types do not expose its inherited context/environment.
    this.releaseContainer = ctx.container;
    this.releaseOperatorHost = env.RELEASE_VERIFY_HOST;
    const workerSharedSecret = getConfiguredWorkerSecret(env);
    if (env.RELEASE_VERIFY_STAGE === "true") this.sleepAfter = "1m";
    const r2Endpoint =
      (env.CLOUDFLARE_R2_ENDPOINT || "").trim() ||
      ((env.CF_ACCOUNT_ID || "").trim()
        ? `https://${(env.CF_ACCOUNT_ID || "").trim()}.r2.cloudflarestorage.com`
        : "");
    const cleanClerkIssuer = (env.CLERK_ISSUER ?? "").trim().replace(/\/+$/, "");
    const effectiveClerkJwksUrl =
      (env.CLERK_JWKS_URL ?? "").trim() ||
      (cleanClerkIssuer ? `${cleanClerkIssuer}/.well-known/jwks.json` : "");
    this.envVars = {
      CLERK_ISSUER: cleanClerkIssuer,
      CLERK_JWKS_URL: effectiveClerkJwksUrl,
      REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT: revenueCatPurchaseEnvironment(env),
      ...(env.REVENUECAT_WEBHOOK_SECRET ? { REVENUECAT_WEBHOOK_SECRET: env.REVENUECAT_WEBHOOK_SECRET } : {}),
      REVENUECAT_DJANGO_MEMBERSHIP_ENABLED: env.REVENUECAT_DJANGO_MEMBERSHIP_ENABLED ?? "false",
      ...(env.CLERK_SECRET_KEY ? { CLERK_SECRET_KEY: env.CLERK_SECRET_KEY } : {}),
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
      // ADR-0019 SSOT: seal off direct public web HTML scraping in production Django containers;
      // public web articles must arrive via Cloudflare Edge Defuddle preextracted_content.
      DISABLE_DJANGO_PUBLIC_WEB_SCRAPING: env.DISABLE_DJANGO_PUBLIC_WEB_SCRAPING ?? "true",
      ...(env.READERPOD_ENVIRONMENT ? { READERPOD_ENVIRONMENT: env.READERPOD_ENVIRONMENT } : {}),
      ...(env.READERPOD_EXTENSION_ALLOWED_CALLBACK_ORIGINS
        ? {
            READERPOD_EXTENSION_ALLOWED_CALLBACK_ORIGINS:
              env.READERPOD_EXTENSION_ALLOWED_CALLBACK_ORIGINS,
          }
        : {}),
      ...(env.DJANGO_SECRET_KEY ? { DJANGO_SECRET_KEY: env.DJANGO_SECRET_KEY } : {}),
      ...(workerSharedSecret
        ? {
            WORKER_SHARED_SECRET: workerSharedSecret,
            INTERNAL_WORKER_SECRET: workerSharedSecret,
          }
        : {}),
      ...(env.EMAIL_WORKER_SECRET ? { EMAIL_WORKER_SECRET: env.EMAIL_WORKER_SECRET } : {}),
      ...(env.READERPOD_NEWSLETTER_DOMAIN
        ? { READERPOD_NEWSLETTER_DOMAIN: env.READERPOD_NEWSLETTER_DOMAIN }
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
    const effectiveEnv = applyStagingEnvironmentIsolation(env);
    const observation = beginFeedObservation(request, review);
    try {
      const requestId = resolveSafeRequestId(request);
      let response = await activeRequestIdStore.run(requestId, () =>
        this.handleFetch(request, effectiveEnv, ctx, observation)
      );
      let productPath = "";
      try {
        productPath = decodeURIComponent(new URL(request.url).pathname)
          .replace(/\/{2,}/g, "/")
          .replace(/\/+$/, "");
      } catch { /* Malformed paths have already been rejected. */ }
      if (
        (!productPath.startsWith("/v1/ops/") && isSignedProductRoute(request.method, productPath)) ||
        (request.method !== "OPTIONS" && isExtensionApiPath(productPath))
      ) {
        response = hideSignedProductFromSharedCaches(response, productPath);
      }
      if (productPath.startsWith("/v1/") && request.method !== "OPTIONS") {
        response = applyCorsHeaders(request, effectiveEnv, response);
      }
      const result = withRequestIdHeader(response, requestId);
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
    try {
      endpointPath = decodeURIComponent(url.pathname)
        .replace(/\/{2,}/g, "/")
        .replace(/\/+$/, "");
    } catch { return Response.json({code: "invalid_path"}, {status: 400}); }
    if (
      endpointPath === "/v1/internal/release-ready" ||
      endpointPath === OWNER_SESSION_PATH ||
      endpointPath === "/v1/library/imports/existing-readable" ||
      endpointPath === "/v1/extended/internal" ||
      endpointPath.startsWith("/v1/extended/internal/")
    ) {
      return Response.json({ code: "not_found" }, { status: 404, headers: { "Cache-Control": "private, no-store" } });
    }
    if (endpointPath === "/v1/ops/release-ready") {
      return privateReleaseProbe(request, env, getConfiguredWorkerSecret(env),
        (internal) => fetchDjangoContainer(env, internal),
        // The pinned Worker compatibility date cannot transfer Request.signal over RPC.
        (readiness, nonce, secret) => getContainer(env.DJANGO_BACKEND, "primary").nativeReleaseFetch(readiness, nonce, secret));
    }
    if (url.pathname === "/health") {
      return Response.json({
        status: "ok",
        environment: (env.READERPOD_ENVIRONMENT || "production").trim() || "production",
        gateway: "cloudflare-worker",
        container_backend: "enabled",
        vertex_model: VERTEX_MODEL,
        domain: "getreaderpod.app",
        prompt_versions: {
          translation: TRANSLATION_PROMPT_VERSION,
          folio_summary: FOLIO_SUMMARY_PROMPT_VERSION,
          folio_qa: FOLIO_QA_AI_PROMPT_VERSION,
        },
      }, { headers: releaseArrivalHeaders(request, env) });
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
      return handlePloySiteProxy(request, env.PLOY_SITE_ORIGIN, undefined, undefined,
        env.WEB_MEMBERSHIP_LISTED === "true", env.MARKETING_ASSETS);
    }

    // RFC 9728 Protected Resource Metadata for OAuth 2.1 MCP discovery (public, unauthenticated)
    if (isMcpProtectedResourceMetadataPath(endpointPath)) {
      return handleOAuthProtectedResourceMetadata(request, env);
    }

    if (request.method === "OPTIONS" && endpointPath.startsWith("/v1/")) {
      return handleCorsPreflight(request, env);
    }

    if (endpointPath === PRODUCT_ACCOUNT_INITIALIZATION) {
      return initializeNativeProductAccount(request,env,url);
    }

    // Dedicated OAuth 2.1 + existing-owner admission gate for /v1/mcp (Spec 009 / ADR-0925).
    // Bypasses generic bare WWW-Authenticate: Bearer so every 401 advertises RFC 9728 resource_metadata.
    if (endpointPath === "/v1/mcp") {
      const limited = checkEdgeRateLimit(request, env, "mcp");
      if (limited) return limited;

      const token = extractBearerToken(request);
      if (!token) {
        return mcpUnauthorizedResponse(env, {
          code: "UNAUTHORIZED",
          message: "OAuth 2.1 Bearer access token is required for MCP access.",
        });
      }

      const oauthResult = await verifyMcpOAuthJwt(token, env);
      if (!oauthResult.ok) {
        const code = oauthResult.reason === "token_expired" ? "TOKEN_EXPIRED" : "UNAUTHORIZED";
        const message =
          oauthResult.reason === "token_expired"
            ? "OAuth 2.1 access token has expired."
            : "Invalid or unverified MCP OAuth 2.1 access token.";
        return mcpUnauthorizedResponse(env, {
          code,
          message,
          error: "invalid_token",
          errorDescription: message,
        });
      }

      const oauthUserId = oauthResult.sub;
      const admission = await checkExistingMcpOwner(request, env, oauthUserId, { ctx });
      if (admission === "denied") {
        return mcpUnauthorizedResponse(env, {
          code: "UNAUTHORIZED",
          message: "Active ReaderPod account required for MCP access.",
          error: "invalid_token",
          errorDescription: "Active ReaderPod account required for MCP access.",
        });
      }
      if (admission !== "active") {
        return Response.json(
          { code: "account_access_unavailable", message: "MCP owner verification is temporarily unavailable." },
          { status: 503, headers: { "Cache-Control": "private, no-store", Vary: "Authorization" } }
        );
      }

      const workerSecret = getConfiguredWorkerSecret(env);
      const hasBackend = Boolean(env.DJANGO_BACKEND || containerFetchOverride);
      const fetchBackend = hasBackend
        ? (backendReq: Request) => {
            const headers = new Headers(backendReq.headers);
            headers.delete("Authorization");
            return fetchDjangoContainer(
              env,
              buildContainerForwardRequest(new Request(backendReq, { headers }), {
                verifiedApiUserId: oauthUserId,
                workerSecret,
              })
            );
          }
        : undefined;
      const importUrl = hasBackend
        ? (importReq: Request) => {
            const headers = new Headers(importReq.headers);
            headers.delete("Authorization");
            return handleLibraryImportWithEdgeSSOT(
              new Request(importReq, { headers }),
              env,
              ctx,
              oauthUserId
            );
          }
        : undefined;
      const trustedMcpWorkerTier = hasValidWorkerSecret(request, env)
        ? request.headers.get("X-ReaderPod-Verified-Tier")
        : null;

      return handleMcpRequest(request, env, {
        authenticatedUserId: oauthUserId,
        fetchBackend,
        importUrl,
        trustedWorkerTierHeader: trustedMcpWorkerTier,
      });
    }

    if (
      endpointPath === "/v1/integrations/forwarding/inbox" ||
      endpointPath === "/v1/extended/newsletters/inbox"
    ) {
      if (request.method !== "GET") {
        return Response.json(
          { ok: false, code: "METHOD_NOT_ALLOWED", message: "Only GET is supported for forwarding inbox." },
          { status: 405, headers: { "Cache-Control": "private, no-store", Allow: "GET", Vary: "Authorization" } }
        );
      }
      const limited = checkEdgeRateLimit(request, env, "integrations");
      if (limited) return limited;
      const correlationId = activeRequestIdStore.getStore() || resolveSafeRequestId(request);
      return handleForwardingInbox(request, env, {
        fetchBackend:
          env.DJANGO_BACKEND || containerFetchOverride
            ? (backendReq) => {
                const headers = new Headers(backendReq.headers);
                headers.set("X-Request-Id", correlationId);
                return fetchDjangoContainer(env, new Request(backendReq, { headers }));
              }
            : undefined,
      });
    }

    let productSubject: string | undefined;
    const manualFeedRefreshMatch =
      request.method === "POST" && endpointPath.startsWith("/v1/")
        ? FEED_SUBSCRIPTION_REFRESH_PATH_RE.exec(endpointPath)
        : null;
    const retiredIntegrationPath = RETIRED_EXPORT.test(endpointPath) ||
      endpointPath === "/v1/integrations/kindle/send" || endpointPath === "/v1/integrations/sync/notion" ||
      endpointPath === "/v1/integrations/sync/notion/import";
    const isRetiredApiTokensPath =
      endpointPath === "/v1/integrations/tokens" || endpointPath.startsWith("/v1/integrations/tokens/");
    const isRetiredCliLibraryPath = request.method === "GET" && endpointPath === "/v1/library";
    const isStaticRetirement =
      retiredIntegrationPath ||
      isRetiredApiTokensPath ||
      isRetiredCliLibraryPath ||
      (request.method === "POST" && endpointPath === "/v1/articles/classify");
    const productOperator = hasValidWorkerSecret(request, env) &&
      isProductOperatorRequest(request.method, endpointPath, url);
    const isErasureOrRevocation = isAccountErasureOrRevocationRoute(request.method, endpointPath);
    if (isSignedProductRoute(request.method, endpointPath) && !productOperator) {
      const access = await verifyOptionalEdgeAuth(request, env, true);
      if (!access.ok) return access.response;
      if (!access.userId) {
        return Response.json({code: "sign_in_required"}, {status: 401, headers: {"WWW-Authenticate": "Bearer"}});
      }
      if (isErasureOrRevocation) {
        invalidateProductAdmissionCache(access.userId);
      }
      const ordinaryReleaseMode =
        env.RELEASE_PAIR_MODE === undefined && env.RELEASE_EXPECTED_DJANGO_ARTIFACT === undefined;
      const requiresEdgeMembershipPrefetch =
        revenueCatV2Enabled(env) && needsDjangoMembership(request.method, endpointPath);
      const skipDirectProxyPreflight =
        ordinaryReleaseMode &&
        !isErasureOrRevocation &&
        !requiresEdgeMembershipPrefetch &&
        isDirectDjangoProxyRoute(request.method, endpointPath);
      if (!isStaticRetirement && !skipDirectProxyPreflight) {
        const admission = await checkExistingProductOwner(
          request,
          env,
          undefined,
          access.userId,
          { bypassCache: isErasureOrRevocation, ctx }
        );
        if (admission === "denied") {
          return Response.json({code: "sign_in_required"}, {status: 401, headers: {"WWW-Authenticate": "Bearer"}});
        }
        if (admission !== "active") return Response.json({code:"account_access_unavailable"}, {status: 503});
      }
      productSubject = access.userId;
    }

    const resolveRouteAuth = (routeEnv: Env = env, requireSigned = false) => {
      if (productSubject) {
        return Promise.resolve({
          ok: true as const,
          trustedWorker: false,
          userId: productSubject,
          authType: "bearer" as const,
        });
      }
      return verifyOptionalEdgeAuth(request, routeEnv, requireSigned);
    };

    const configuredWorkerSecret = getConfiguredWorkerSecret(env);
    const delegatedDjangoSubject =
      configuredWorkerSecret &&
      productSubject &&
      shouldForwardVerifiedSubjectToDjango(endpointPath)
        ? productSubject
        : undefined;

    if (retiredIntegrationPath) return retiredIntegration();
    if (isRetiredApiTokensPath) {
      if (request.method === "GET" && endpointPath === "/v1/integrations/tokens") {
        return retiredApiTokensResponse(404);
      }
      return retiredApiTokensResponse(410);
    }
    if (isRetiredCliLibraryPath) {
      return Response.json(
        {
          ok: false,
          code: "CLI_API_RETIRED",
          error_code: "CLI_API_RETIRED",
          message:
            "The CLI /v1/library endpoint has been retired. Use /v1/library/items or connect AI agents via OAuth 2.1 at /v1/mcp.",
        },
        {
          status: 410,
          headers: {
            "Cache-Control": "private, no-store",
            Vary: "Authorization",
          },
        }
      );
    }
    if (endpointPath === EXPORT_DIRECTORY) {
      const exportResp = await activeExportDirectory(request, env);
      if ((exportResp.status === 401 || exportResp.status === 403) && productSubject) {
        invalidateProductAdmissionCache(productSubject);
      }
      return exportResp;
    }

    if (request.method === "GET" && url.pathname === "/v1/email/preview") {
      const requestedTemplate = url.searchParams.get("template") || "welcome";
      if (requestedTemplate === "kindle_setup") return retiredIntegration();
      const samplePayloads: EmailTemplatePayloads = {
        welcome: { userName: "Alex", appUrl: "https://getreaderpod.app" },
        verification_code: { code: "482910", expiresMinutes: 10 },
        support_receipt: { ticketId: "RP-1042", topic: "Bilingual Reader", messagePreview: "Love the bilingual mode!" },
        reading_digest: {
          userName: "Alex",
          periodLabel: "Weekly Digest",
          items: [
            { title: "How to Think for Yourself", source: "paulgraham.com", url: "https://paulgraham.com/think.html", minutes: 16 },
          ],
        },
      };
      const tpl = Object.hasOwn(samplePayloads, requestedTemplate) ? requestedTemplate as EmailTemplateName : "welcome";
      const rendered = renderEmailTemplate(tpl, samplePayloads[tpl]);
      return new Response(rendered.html, {
        status: 200,
        headers: { "Content-Type": "text/html; charset=utf-8" },
      });
    }
    if (request.method === "POST" && url.pathname === "/v1/email/send-template") {
      return handleSendTemplateEmail(request, env);
    }
    if (request.method === "GET" && url.pathname === "/v1/quota/me") {
      const ledgerKey = productSubject
        ? `user:${productSubject}`
        : `anon:${getClientIp(request)}`;
      const stub = resolveQuotaStub(env, ledgerKey);
      // A missing ledger is not evidence of a trial, a free account, or paid access.
      if (!stub) return quotaMembershipUnavailable(env);
      const forceQuotaRefresh =
        url.searchParams.get("refresh") === "1" ||
        url.searchParams.get("refresh") === "true";
      const paidTier = await resolveAuthoritativePaidTier({
        env,
        stub,
        userId: productSubject,
        allowShortNonProCache: !forceQuotaRefresh,
        forceRefresh: forceQuotaRefresh,
      });
      const statusPath = paidTier === null ? EXISTING_TRIAL_STATUS_PATH : "/status";
      let statusResp: Response;
      try {
        statusResp = await stub.fetch(`https://quota-do.internal${statusPath}`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ paidTier, isAuthenticated: Boolean(productSubject) }),
        });
      } catch {
        if (paidTier === null) return quotaMembershipUnavailable(env);
        return Response.json(
          { code: "QUOTA_LEDGER_UNAVAILABLE", message: "Could not read quota status." },
          { status: 503, headers: { "Cache-Control": "no-store" } }
        );
      }
      if (!statusResp.ok) {
        await statusResp.body?.cancel().catch(() => undefined);
        if (paidTier === null) return quotaMembershipUnavailable(env);
        return Response.json(
          { code: "QUOTA_LEDGER_UNAVAILABLE", message: "Could not read quota status." },
          { status: 503, headers: { "Cache-Control": "no-store" } }
        );
      }
      let snap: QuotaStatusResponse;
      try {
        snap = (await statusResp.json()) as QuotaStatusResponse;
      } catch {
        if (paidTier === null) return quotaMembershipUnavailable(env);
        return Response.json(
          { code: "QUOTA_LEDGER_UNAVAILABLE", message: "Could not read quota status." },
          { status: 503, headers: { "Cache-Control": "no-store" } }
        );
      }
      if (paidTier === null && !snap.trialActive) return quotaMembershipUnavailable(env);
      const fallbackPolicy = DEFAULT_TIER_QUOTA_POLICIES[snap.effectiveTier] ?? DEFAULT_TIER_QUOTA_POLICIES.free;
      const allowStandardTts = snap.allowStandardTts ?? fallbackPolicy.allowStandardTts;
      const allowFrontierTts = snap.frontierTtsAllowed ?? fallbackPolicy.allowFrontierTts;
      return Response.json(
        {
          effective_tier: snap.effectiveTier,
          paid_tier: paidTier,
          trial_active: snap.trialActive,
          trial_started_at: snap.trialStartedAtMs ? new Date(snap.trialStartedAtMs).toISOString() : null,
          trial_expires_at: snap.trialExpiresAtMs ? new Date(snap.trialExpiresAtMs).toISOString() : null,
          trial_days_remaining: snap.trialDaysRemaining,
          frontier_tts_allowed: allowFrontierTts,
          allow_standard_tts: allowStandardTts,
          allow_frontier_tts: allowFrontierTts,
          translation_used_month: snap.translationUsedMonth ?? 0,
          translation_limit_month:
            snap.translationLimitMonth !== undefined
              ? snap.translationLimitMonth
              : fallbackPolicy.monthlyTranslationArticleLimit,
          folio_used_month: snap.folioUsedMonth ?? 0,
          folio_limit_month:
            snap.folioLimitMonth !== undefined
              ? snap.folioLimitMonth
              : fallbackPolicy.monthlyFolioQueryLimit,
          mcp_used_day: snap.mcpUsedDay ?? 0,
          mcp_limit_day:
            snap.mcpLimitDay !== undefined ? snap.mcpLimitDay : fallbackPolicy.dailyMcpLimit,
          frontier_tts_seconds_used_month: snap.frontierTtsSecondsUsedMonth ?? 0,
          frontier_tts_seconds_limit_month:
            snap.frontierTtsSecondsLimitMonth !== undefined
              ? snap.frontierTtsSecondsLimitMonth
              : fallbackPolicy.monthlyFrontierTtsSecondsLimit,
          daily_remaining_ratio:
            snap.dailyCapMicroUsd > 0
              ? Math.max(0, Number(((snap.dailyCapMicroUsd - snap.dailyUsedMicroUsd) / snap.dailyCapMicroUsd).toFixed(4)))
              : 0,
          monthly_remaining_ratio:
            snap.monthlyCapMicroUsd > 0
              ? Math.max(0, Number(((snap.monthlyCapMicroUsd - snap.monthlyUsedMicroUsd) / snap.monthlyCapMicroUsd).toFixed(4)))
              : 0,
          period: snap.period,
          reset_at: snap.resetAtIso,
        },
        { status: 200, headers: { "Cache-Control": "no-store" } }
      );
    }
    const trustedRouteWorkerTier = hasValidWorkerSecret(request, env)
      ? request.headers.get("X-ReaderPod-Verified-Tier")
      : null;
    if (request.method === "POST" && url.pathname === "/v1/translations/blocks/stream") {
      const limited = checkEdgeRateLimit(request, env, "translation");
      if (limited) return limited;
      const estInputTokens = Math.max(
        512,
        Math.ceil(Number(request.headers.get("Content-Length") || 4096) / 3)
      );
      return handleLiveBlockTranslationStream(request, env, ctx, {
        userId: productSubject,
        clientIp: getClientIp(request),
        fallbackInputTokens: estInputTokens,
        trustedWorkerTierHeader: trustedRouteWorkerTier,
      });
    }
    if (request.method === "POST" && url.pathname === "/v1/translations/blocks") {
      const limited = checkEdgeRateLimit(request, env, "translation");
      if (limited) return limited;
      const estInputTokens = Math.max(
        512,
        Math.ceil(Number(request.headers.get("Content-Length") || 4096) / 3)
      );
      return handleLiveBlockTranslation(request, env, ctx, {
        userId: productSubject,
        clientIp: getClientIp(request),
        fallbackInputTokens: estInputTokens,
        trustedWorkerTierHeader: trustedRouteWorkerTier,
      });
    }
    if (
      request.method === "POST" &&
      (url.pathname === "/v1/co-reader/co-reader/ask" ||
        url.pathname === "/v1/ai/coreader/ask" ||
        url.pathname === "/v1/ai/folio/chat")
    ) {
      const limited = checkEdgeRateLimit(request, env, "coreader");
      if (limited) return limited;
      const estInputTokens = Math.max(
        512,
        Math.ceil(Number(request.headers.get("Content-Length") || 4096) / 3)
      );
      const quotaGate = await enforceEdgeUserQuota({
        env,
        userId: productSubject,
        trustedWorkerTierHeader: trustedRouteWorkerTier,
        skuId: "google_vertex_ai:gemini-3.8-flash",
        capability: "folio",
        estimatedUnits: estInputTokens,
        estimatedOutputUnits: 1024,
      });
      if (!quotaGate.allowed) return quotaGate.response;
      const resp = await handleLiveCoReaderAsk(request, env, false, ctx, productSubject);
      await scheduleR2Write(
        ctx,
        reconcileEdgeUserQuota(quotaGate, { succeeded: resp.ok, actualMicroUsd: resp.ok ? undefined : 0 })
      );
      return resp;
    }
    if (endpointPath === "/v1/folio/memory" || endpointPath === "/v1/folio/memory/distill") {
      const limited = checkEdgeRateLimit(request, env, "folio_memory");
      if (limited) return limited;
      const isDistill = request.method === "POST" && endpointPath === "/v1/folio/memory/distill";
      const quotaGate = isDistill
        ? await enforceEdgeUserQuota({
            env,
            userId: productSubject,
            trustedWorkerTierHeader: trustedRouteWorkerTier,
            skuId: "google_vertex_ai:gemini-3.8-flash",
            capability: "folio",
            estimatedUnits: Math.max(512, Math.ceil(Number(request.headers.get("Content-Length") || 2048) / 3)),
            estimatedOutputUnits: 512,
          })
        : null;
      if (quotaGate && !quotaGate.allowed) return quotaGate.response;

      const authHeader = request.headers.get("Authorization");
      const workerSecret = getConfiguredWorkerSecret(env);
      const forwardedUserId = workerSecret ? productSubject : undefined;
      const fetchBackend =
        env.DJANGO_BACKEND || containerFetchOverride
          ? (backendReq: Request) => {
              const headers = new Headers(backendReq.headers);
              if (authHeader && !headers.has("Authorization")) {
                headers.set("Authorization", authHeader);
              }
              return fetchDjangoContainer(
                env,
                buildContainerForwardRequest(new Request(backendReq, { headers }), {
                  verifiedApiUserId: forwardedUserId,
                  workerSecret,
                })
              );
            }
          : undefined;

      const memoryResp = await handleFolioMemoryRoute(request, env, {
        authenticatedUserId: productSubject,
        fetchBackend,
      });
      if (quotaGate) {
        await scheduleR2Write(
          ctx,
          reconcileEdgeUserQuota(quotaGate, {
            succeeded: Boolean(memoryResp?.ok),
            actualMicroUsd: memoryResp?.ok ? undefined : 0,
          })
        );
      }
      if (memoryResp) return memoryResp;
    }
    if (
      request.method === "POST" &&
      (url.pathname === "/v1/co-reader/co-reader/summary" || url.pathname === "/v1/ai/coreader/summary")
    ) {
      const limited = checkEdgeRateLimit(request, env, "coreader");
      if (limited) return limited;
      const estInputTokens = Math.max(
        512,
        Math.ceil(Number(request.headers.get("Content-Length") || 4096) / 3)
      );
      return handleLiveCoReaderAsk(request, env, true, ctx, productSubject, {
        userId: productSubject,
        clientIp: getClientIp(request),
        fallbackInputTokens: estInputTokens,
        trustedWorkerTierHeader: trustedRouteWorkerTier,
      });
    }
    if (request.method === "GET" && url.pathname === "/v1/hn/lookup") {
      const limited = checkEdgeRateLimit(request, env, "hn");
      if (limited) return limited;
      return handleHNLookup(request, env, ctx);
    }
    if (request.method === "POST" && url.pathname === "/v1/hn/digest") {
      const limited = checkEdgeRateLimit(request, env, "coreader");
      if (limited) return limited;
      const rawBody = await request.text();
      let parsedDigestBody: { hn_id?: unknown; target_lang?: unknown; force_refresh?: unknown } | null = null;
      try {
        const candidate = JSON.parse(rawBody);
        if (candidate && typeof candidate === "object" && !Array.isArray(candidate)) {
          parsedDigestBody = candidate as { hn_id?: unknown; target_lang?: unknown; force_refresh?: unknown };
        }
      } catch {
        parsedDigestBody = null;
      }
      const hnId =
        typeof parsedDigestBody?.hn_id === "number" &&
        Number.isSafeInteger(parsedDigestBody.hn_id) &&
        parsedDigestBody.hn_id > 0
          ? parsedDigestBody.hn_id
          : null;
      if (hnId !== null && parsedDigestBody?.force_refresh !== true && env.CONTENT_BUCKET) {
        const rawLang = typeof parsedDigestBody?.target_lang === "string" ? parsedDigestBody.target_lang.trim() : "";
        const targetLang =
          rawLang && /^[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})*$/.test(rawLang) ? rawLang : "zh-Hans";
        const digestKey = `cache/hn/v1/digest-${hnId}-${targetLang}-${HN_DIGEST_PROMPT_VERSION}.json`;
        try {
          const cachedObj = await env.CONTENT_BUCKET.get(digestKey);
          if (cachedObj) {
            const cachedRecord = (await cachedObj.json()) as {
              cached_at?: string;
              digest?: Record<string, unknown>;
            };
            const cachedAtMs = cachedRecord?.cached_at ? Date.parse(cachedRecord.cached_at) : NaN;
            if (
              cachedRecord?.digest &&
              Number.isFinite(cachedAtMs) &&
              Date.now() - cachedAtMs < HN_DIGEST_CACHE_TTL_MS
            ) {
              return Response.json(
                { ...cachedRecord.digest, cached: true },
                {
                  status: 200,
                  headers: {
                    "X-ReaderPod-Cache": "HIT",
                    "X-ReaderPod-Cost-MicroUSD": "0",
                  },
                }
              );
            }
          }
        } catch {
          // Fall through to quota + live HN digest on R2 read error
        }
      }
      const quotaGate = await enforceEdgeUserQuota({
        env,
        userId: productSubject,
        clientIp: getClientIp(request),
        trustedWorkerTierHeader: trustedRouteWorkerTier,
        skuId: "google_vertex_ai:gemini-3.8-flash",
        capability: "folio",
        estimatedUnits: 3000,
        estimatedOutputUnits: 1200,
      });
      if (!quotaGate.allowed) return quotaGate.response;
      const rebuiltRequest = new Request(request.url, {
        method: request.method,
        headers: request.headers,
        body: rawBody,
      });
      const resp = await handleHNDigest(rebuiltRequest, env, ctx);
      const isZeroCostHit =
        resp.headers.get("X-ReaderPod-Cache") === "HIT" ||
        resp.headers.get("X-ReaderPod-Cost-MicroUSD") === "0";
      await scheduleR2Write(
        ctx,
        reconcileEdgeUserQuota(quotaGate, {
          succeeded: resp.ok && !isZeroCostHit,
          actualMicroUsd: !resp.ok || isZeroCostHit ? 0 : undefined,
        })
      );
      return resp;
    }
    if (request.method === "POST" && url.pathname === "/v1/hn/translate-comments") {
      const limited = checkEdgeRateLimit(request, env, "translation");
      if (limited) return limited;
      const rawBody = await request.text();
      let parsedTranslateBody: { hn_id?: unknown; comment_ids?: unknown; target_lang?: unknown } | null = null;
      try {
        const candidate = JSON.parse(rawBody);
        if (candidate && typeof candidate === "object" && !Array.isArray(candidate)) {
          parsedTranslateBody = candidate as { hn_id?: unknown; comment_ids?: unknown; target_lang?: unknown };
        }
      } catch {
        parsedTranslateBody = null;
      }
      const hnId =
        typeof parsedTranslateBody?.hn_id === "number" &&
        Number.isSafeInteger(parsedTranslateBody.hn_id) &&
        parsedTranslateBody.hn_id > 0
          ? parsedTranslateBody.hn_id
          : null;
      const rawLang =
        typeof parsedTranslateBody?.target_lang === "string" ? parsedTranslateBody.target_lang.trim() : "";
      const targetLang =
        rawLang && /^[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})*$/.test(rawLang) ? rawLang : "";
      const requestedIds: number[] = [];
      if (Array.isArray(parsedTranslateBody?.comment_ids)) {
        const seen = new Set<number>();
        for (const rawId of parsedTranslateBody.comment_ids) {
          if (typeof rawId === "number" && Number.isSafeInteger(rawId) && rawId > 0 && !seen.has(rawId)) {
            seen.add(rawId);
            requestedIds.push(rawId);
            if (requestedIds.length >= HN_MAX_TRANSLATE_BATCH) break;
          }
        }
      }
      if (hnId !== null && targetLang && requestedIds.length > 0 && env.CONTENT_BUCKET) {
        const tCacheKey = `cache/hn/v1/translations-${hnId}-${targetLang}.json`;
        try {
          const cachedObj = await env.CONTENT_BUCKET.get(tCacheKey);
          if (cachedObj) {
            const cachedRecord = (await cachedObj.json()) as {
              prompt_version?: string;
              updated_at?: string;
              translations?: Record<string, string>;
            };
            const updatedAtMs = cachedRecord?.updated_at ? Date.parse(cachedRecord.updated_at) : NaN;
            if (
              cachedRecord &&
              cachedRecord.prompt_version === HN_COMMENT_TRANSLATION_PROMPT_VERSION &&
              Number.isFinite(updatedAtMs) &&
              Date.now() - updatedAtMs < HN_TRANSLATION_CACHE_TTL_MS &&
              cachedRecord.translations
            ) {
              const hitTranslations: Record<string, string> = {};
              let allCached = true;
              for (const id of requestedIds) {
                const key = String(id);
                const text = cachedRecord.translations[key];
                if (typeof text === "string" && text.trim().length > 0) {
                  hitTranslations[key] = text;
                } else {
                  allCached = false;
                  break;
                }
              }
              if (allCached) {
                return Response.json(
                  {
                    hn_id: hnId,
                    target_lang: targetLang,
                    translations: hitTranslations,
                    cached_count: requestedIds.length,
                    translated_count: 0,
                  },
                  {
                    status: 200,
                    headers: {
                      "X-ReaderPod-Cache": "HIT",
                      "X-ReaderPod-Cost-MicroUSD": "0",
                    },
                  }
                );
              }
            }
          }
        } catch {
          // Fall through to quota + live HN comment translation on R2 read error
        }
      }
      const estInputTokens = Math.max(
        512,
        Math.ceil(Math.max(rawBody.length, Number(request.headers.get("Content-Length") || 4096)) / 3)
      );
      const quotaGate = await enforceEdgeUserQuota({
        env,
        userId: productSubject,
        clientIp: getClientIp(request),
        trustedWorkerTierHeader: trustedRouteWorkerTier,
        skuId: "google_vertex_ai:gemini-3.8-flash",
        capability: "translation",
        estimatedUnits: estInputTokens,
        estimatedOutputUnits: estInputTokens,
        articleKey: hnId !== null ? `hn:${hnId}` : null,
      });
      if (!quotaGate.allowed) return quotaGate.response;
      const rebuiltRequest = new Request(request.url, {
        method: request.method,
        headers: request.headers,
        body: rawBody,
      });
      const resp = await handleHNTranslateComments(rebuiltRequest, env, ctx);
      const isZeroCostHit =
        resp.headers.get("X-ReaderPod-Cache") === "HIT" ||
        resp.headers.get("X-ReaderPod-Cost-MicroUSD") === "0";
      await scheduleR2Write(
        ctx,
        reconcileEdgeUserQuota(quotaGate, {
          succeeded: resp.ok && !isZeroCostHit,
          actualMicroUsd: !resp.ok || isZeroCostHit ? 0 : undefined,
        })
      );
      return resp;
    }
    // The product gate already verified the Clerk subject and active account.
    const synthesizeAuthorizedClip = (clip: Request) =>
      handleCachedTtsSynthesize(
        clip,
        env,
        ctx,
        forwarded =>
          fetchDjangoContainer(
            env,
            buildContainerForwardRequest(forwarded, {
              pathname: "/v1/reader-audio/audio/synthesize",
              workerSecret: getConfiguredWorkerSecret(env),
            })
          ),
        { authenticatedUserId: productSubject }
      );
    if (
      request.method === "POST" &&
      (url.pathname === "/v1/reader-audio/audio/synthesize" || url.pathname === "/v1/tts")
    ) {
      const limited = checkEdgeRateLimit(request, env, "tts");
      if (limited) return limited;
      return synthesizeAuthorizedClip(request);
    }
    if (
      request.method === "GET" &&
      (url.pathname === "/v1/reader-audio/audio/voices" || url.pathname === "/v1/reader-audio/voices")
    ) {
      return handleListDynamicVoices(request);
    }
    if (request.method === "GET" || request.method === "HEAD") {
      const voicePreviewMatch = /^\/v1\/reader-audio\/(?:audio\/)?voices\/([^/]+)\/preview$/.exec(
        url.pathname
      );
      if (voicePreviewMatch) {
        return handleVoicePreview(
          request,
          voicePreviewMatch[1],
          env,
          ctx,
          (synthReq) => {
            const headers = new Headers(synthReq.headers);
            const authorization = request.headers.get("Authorization");
            if (authorization) headers.set("Authorization", authorization);
            return synthesizeAuthorizedClip(new Request(synthReq, {headers}));
          }
        );
      }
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
      const auth = await resolveRouteAuth();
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
      const auth = await resolveRouteAuth();
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "publishers");
      if (limited) return limited;
      return handlePublisherBrandEnrichPost(request, env, ctx);
    }
    if (request.method === "POST" && url.pathname === "/v1/entities/resolve") {
      const auth = await resolveRouteAuth();
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "entities");
      if (limited) return limited;
      return handleEntityResolve(request, env);
    }
    if (request.method === "POST" && url.pathname === "/v1/extract") {
      const auth = await resolveRouteAuth();
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "extract");
      if (limited) return limited;
      return handleWebExtract(request, env, ctx);
    }
    if (request.method === "POST" && url.pathname === "/v1/feeds/fetch") {
      const auth = await resolveRouteAuth();
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "feeds");
      if (limited) return limited;
      return handleFeedFetch(request, env, ctx);
    }
    if (request.method === "GET" && url.pathname === "/v1/feeds/directory") {
      const limited = checkEdgeRateLimit(request, env, "feeds");
      if (limited) return limited;
      return handleFeedDirectoryGet(request, env, { ctx });
    }
    if (request.method === "POST" && endpointPath === "/v1/feeds/directory/refresh") {
      if (!hasValidWorkerSecret(request, env)) {
        return Response.json(
          {
            code: "UNAUTHORIZED",
            message: "X-Worker-Secret is required for live feed directory refresh.",
          },
          { status: 401, headers: { "Cache-Control": "no-store" } }
        );
      }
      return handleFeedDirectoryRefreshPost(request, env);
    }
    if (request.method === "POST" && url.pathname === "/v1/feeds/resolve") {
      const auth = await resolveRouteAuth();
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "feeds");
      if (limited) return limited;
      return handleFeedResolvePost(request, env);
    }
    if ((request.method === "GET" || request.method === "HEAD") && url.pathname === "/v1/media/image") {
      const auth = await resolveRouteAuth(env, true);
      if (!auth.ok) return auth.response;
      const effectiveUserId = productSubject || auth.userId;
      if (!effectiveUserId) {
        return Response.json(
          { code: "UNAUTHORIZED", message: "Authenticated Clerk session required." },
          {
            status: 401,
            headers: {
              "WWW-Authenticate": "Bearer",
              "Cache-Control": "private, no-store",
              Vary: "Authorization",
            },
          }
        );
      }
      const limited = checkEdgeRateLimit(request, env, "media");
      if (limited) return limited;
      return handleMediaImageProxy(request, { authenticatedUserId: effectiveUserId });
    }
    if (request.method === "POST" && url.pathname === "/v1/articles/classify") {
      const auth = await resolveRouteAuth();
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "classify");
      if (limited) return limited;
      // A legacy request supplies untrusted Library text and no verifiable
      // publication origin or opt-in. Do not read or replay it, even on cache hits.
      return Response.json({ code: "RAW_CLASSIFICATION_RETIRED" }, {
        status: 410, headers: { "Cache-Control": "private, no-store" },
      });
    }
    if (url.pathname.startsWith("/v1/integrations/")) {
      const normalizedPath = url.pathname.replace(/\/+$/, "");
      const isPublicOAuthCallback =
        request.method === "GET" && normalizedPath === "/v1/integrations/gmail/callback";
      if (!isPublicOAuthCallback) {
        const auth = await resolveRouteAuth();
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
      const forceCatalogSync = isRetiredCatalogRefresh(endpointPath, url);
      if (forceCatalogSync && !hasValidWorkerSecret(request, env)) {
        return Response.json(
          {
            code: "UNAUTHORIZED",
            message: "X-Worker-Secret is required for Discover catalog force sync",
          },
          { status: 401, headers: { "Cache-Control": "no-store" } }
        );
      }
      if (forceCatalogSync) {
        return Response.json({ code: "discover_force_sync_retired" }, {
          status: 410, headers: { "Cache-Control": "private, no-store", Vary: "Authorization" },
        });
      }
      const verifiedDiscoverUserId = productSubject;
      const effectiveRequest = await discoverRequestWithVerifiedUser(request, verifiedDiscoverUserId);
      const hasUserCredential = Boolean((request.headers.get("Authorization") || "").trim());
      const sectionSlug = url.pathname.startsWith("/v1/discover/sections/")
        ? decodeURIComponent(url.pathname.slice("/v1/discover/sections/".length)).replace(/\/+$/, "")
        : "";
      const rawCursor = url.searchParams.get("cursor");
      const continuation = sectionSlug && rawCursor !== "0" ? rawCursor : null;
      const edgeContinuation = isEdgeSectionCursor(continuation);
      const backendOwnsSection = !edgeContinuation && (sectionSlug === "for_you" || sectionSlug === "because_you_read");
      if (continuation && (edgeContinuation
        ? sectionSlug === "because_you_read" || (sectionSlug === "for_you" && hasUserCredential)
        : !backendOwnsSection || !isBackendSectionCursor(continuation))) {
        return invalidDiscoverCursor();
      }
      const checkEdgeReads = !!sectionSlug && !backendOwnsSection && hasUserCredential;
      if (checkEdgeReads && !verifiedDiscoverUserId) {
        return Response.json({ code: "discover_access_denied" }, {
          status: 401, headers: { "Cache-Control": "private, no-store", Vary: "Authorization" },
        });
      }
      const canUseBackend =
        hasUserCredential &&
        Boolean(env.DJANGO_BACKEND || containerFetchOverride) &&
        (url.pathname === "/v1/discover/feed" || backendOwnsSection || checkEdgeReads);
      const loadProjection = (discoverWindow?: string) =>
        fetchPairedDiscoverBackend(
          env,
          buildContainerForwardRequest(effectiveRequest, {
            workerSecret: getConfiguredWorkerSecret(env),
            // One established private completion route for every Edge-owned
            // section. Its bodyless receipt is scoped to this one shortlist.
            pathname: checkEdgeReads ? "/v1/discover/sections/top_picks" : undefined,
            discoverProjection: checkEdgeReads ? "completed"
              : url.pathname === "/v1/discover/feed" ? "personalized" : undefined,
            discoverWindow,
          })
        ).catch(error => {
          observation?.projectionException(error);
          return null;
        });

      if (url.pathname === "/v1/discover/feed") {
        const hasViewportAck = request.headers.has("X-ReaderPod-Discover-Viewport");
        // Advertised decoding support is not authority or membership.
        const viewportOffered = request.headers.get("X-ReaderPod-Discover-Viewport-Accepts") === "imp5";
        const wantsViewport = hasViewportAck || viewportOffered;
        const pairedViewport = wantsViewport && canUseBackend && !!verifiedDiscoverUserId &&
          env.DISCOVER_VIEWPORT_OWNER_MODE === VIEWPORT_OWNER_PROTOCOL &&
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
          viewportHistory,
        );
      }

      const slug = sectionSlug;
      // A missing backend or a signed-out client must never restart a page
      // using the fallback sort after receiving a backend continuation.
      if (continuation && backendOwnsSection && !canUseBackend) return invalidDiscoverCursor();
      if (backendOwnsSection && hasUserCredential) {
        const backendResp = canUseBackend ? await loadProjection() : null;
        const headers = { "Cache-Control": "private, no-store", Vary: "Authorization" };
        if (backendResp?.status === 200 && confirmsPersonalSelection(backendResp)) {
          try {
            const raw = (await backendResp.json()) as Record<string, unknown>;
            const next = raw.next_cursor;
            const offset = (cursor: string) => Number(cursor.slice(cursor.lastIndexOf(".") + 1));
            const validNext = next === null || (typeof next === "string" && isBackendSectionCursor(next)
              && (!continuation || offset(next) > offset(continuation)));
            if (validNext && (Array.isArray(raw.cards) || Array.isArray(raw.items))) {
              const selection = await sectionProjectionFilter(env, raw, verifiedDiscoverUserId);
              if (!selection) {
                console.error("discover_degradation", JSON.stringify({
                  route: "section",
                  section_slug: slug,
                  stage: "section_projection_filter_unavailable",
                  status: 503,
                  outcome: "error",
                  served_count: 0,
                }));
                return Response.json({ code: "section_unavailable" }, { status: 503, headers });
              }
              // [] with a null cursor is authoritative exhaustion, not a provider failure.
              const payload = normalizeBackendDiscoverSectionPayload(raw, selection.filter);
              const recommendationKeys = liveRecommendationKeys(selection.recommendationGate);
              if (recommendationKeys && Array.isArray(payload.cards)) {
                const beforeCeilingCount = payload.cards.length;
                const filteredCards = finalDiscoverRecommendations(
                  payload.cards as ExposureCard[],
                  recommendationKeys,
                  selection.operatingPolicy,
                );
                payload.cards = filteredCards;
                payload.items = filteredCards;
                if (beforeCeilingCount > 0 && filteredCards.length === 0) {
                  console.error("discover_degradation", JSON.stringify({
                    route: "section",
                    section_slug: slug,
                    stage: "section_exposure_ceiling_empty",
                    status: 200,
                    outcome: "empty",
                    served_count: 0,
                    candidate_window: beforeCeilingCount,
                  }));
                }
              }
              // A backend continuation promises another candidate window, not
              // another public, undisputed article. Never turn a short page
              // into an implicit end or advertise an unverified aggregate.
              delete payload.total_count;
              delete payload.has_more;
              payload.continuation_state = next ? "scan" : "end";
              if (!next) {
                payload.has_more = false;
                if (!continuation && Array.isArray(payload.cards)) payload.total_count = payload.cards.length;
              }
              return Response.json(payload, {
                status: 200,
                headers: { ...headers, "X-Discover-Ranking-Engine": "postgres_bm25_sql_hybrid" },
              });
            }
          } catch {
            // Unknown status cannot become either a guest first page or a continuation.
          }
        }
        if (backendResp && backendResp.status >= 400 && backendResp.status < 500) {
          return Response.json(
            { code: backendResp.status === 400 ? "invalid_cursor" : "section_unavailable" },
            { status: backendResp.status, headers }
          );
        }
        console.error("discover_degradation", JSON.stringify({
          route: "section",
          section_slug: slug,
          stage: "backend_section_unavailable",
          status: 503,
          outcome: "error",
          served_count: 0,
          backend_status: backendResp?.status ?? null,
        }));
        return Response.json({ code: "section_unavailable" }, { status: 503, headers });
      }
      const completion = checkEdgeReads ? (canUseBackend ? loadProjection : async () => null) : undefined;
      return handleDiscoverSectionPage(effectiveRequest, slug, env, ctx, completion);
    }
    if (request.method === "POST" && url.pathname === "/v1/discover/reading-events") {
      return handleReadingEvent(request, env, productSubject);
    }
    if (request.method === "POST" && url.pathname === "/v1/discover/signals") {
      const signalUserId = productSubject;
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
                workerSecret: getConfiguredWorkerSecret(env),
              })
            ).catch(() => null)
          : null;
      const verifiedId = productSubject;
      return handleDiscoverRelated(request, env, ctx, {
        verifiedId, backend: backendPromise ?? undefined,
      });
    }
    if (
      url.pathname === "/v1/discover/catalog/operating-policy" ||
      url.pathname.startsWith("/v1/discover/catalog/operating-policy/")
    ) {
      const hasUserContext =
        Boolean((request.headers.get("Authorization") || "").trim()) ||
        Boolean((request.headers.get("X-ReaderPod-Api-User-Id") || "").trim());
      if (!hasValidWorkerSecret(request, env) || hasUserContext) {
        if (request.method === "POST" && (env.DJANGO_BACKEND || containerFetchOverride)) {
          return fetchDjangoContainer(
            env,
            buildContainerForwardRequest(request, {
              workerSecret: getConfiguredWorkerSecret(env),
            })
          );
        }
        return Response.json(
          { code: "UNAUTHORIZED", message: "Service authentication required for operating policy." },
          { status: 401, headers: { "Cache-Control": "private, no-store" } }
        );
      }
      const upstream = await fetchDjangoContainer(
        env,
        buildContainerForwardRequest(request, {
          attachWorkerSecret: true,
          workerSecret: getConfiguredWorkerSecret(env),
        })
      );
      if (request.method === "POST" && upstream.status === 200) {
        invalidateDiscoverOperatingPolicyCache(env.CONTENT_BUCKET);
        try {
          const parsed = (await upstream.clone().json()) as { policy?: unknown };
          if (parsed && typeof parsed === "object" && parsed.policy) {
            const validated = parseDiscoverOperatingPolicy(parsed.policy);
            if (env.CONTENT_BUCKET) {
              await env.CONTENT_BUCKET.put(
                DISCOVER_OPERATING_POLICY_R2_KEY,
                canonicalPolicyJson(validated),
                { httpMetadata: { contentType: "application/json; charset=utf-8" } }
              );
              cacheDiscoverOperatingPolicy(env.CONTENT_BUCKET, validated);
            }
          }
        } catch {
          // PostgreSQL commit remains authoritative; next fresh read will reconcile.
        }
      }
      return upstream;
    }

    if (
      request.method === "POST" &&
      (url.pathname === "/v1/library/imports" || url.pathname === "/v1/library/imports/")
    ) {
      return handleLibraryImportWithEdgeSSOT(request, env, ctx);
    }
    const normalizedEndpointPath = endpointPath.replace(/\/{2,}/g, "/");
    const reextractMatch =
      request.method === "POST"
        ? LIBRARY_ITEM_REEXTRACT_PATH_RE.exec(normalizedEndpointPath)
        : null;
    if (reextractMatch) {
      const limited = checkEdgeRateLimit(request, env, "extract");
      if (limited) return limited;
      return handleLibraryItemReextract(request, reextractMatch[1], env, ctx);
    }
    if (isExtensionApiPath(endpointPath)) {
      const limited = checkEdgeRateLimit(request, env, "extensions");
      if (limited) return limited;

      let extensionBodyText: string | undefined;
      if (request.method === "POST" || request.method === "PATCH" || request.method === "PUT") {
        const declaredLen = Number.parseInt(request.headers.get("Content-Length") || "", 10);
        if (Number.isFinite(declaredLen) && declaredLen > MAX_EXTENSION_BODY_BYTES) {
          return Response.json(
            { error_code: "payload_too_large", message: "Request body exceeds 2.5 MB limit." },
            { status: 413, headers: { "Cache-Control": "private, no-store" } }
          );
        }
        try {
          const bodyBytes = await readBoundedBytes(
            new Response(request.body),
            MAX_EXTENSION_BODY_BYTES + 1,
            10_000
          );
          if (bodyBytes.byteLength > MAX_EXTENSION_BODY_BYTES) {
            return Response.json(
              { error_code: "payload_too_large", message: "Request body exceeds 2.5 MB limit." },
              { status: 413, headers: { "Cache-Control": "private, no-store" } }
            );
          }
          extensionBodyText = new TextDecoder("utf-8").decode(bodyBytes);
        } catch {
          return Response.json(
            { error_code: "request_body_timeout", message: "Timed out reading request body." },
            { status: 408, headers: { "Cache-Control": "private, no-store" } }
          );
        }
      }

      if (request.method === "POST" && endpointPath === "/v1/extended/extensions/imports") {
        return handleExtensionImportWithEdgeSSOT(request, env, ctx, extensionBodyText);
      }

      return forwardDjangoWithTimeoutResponse(
        env,
        buildContainerForwardRequest(request, {
          workerSecret: getConfiguredWorkerSecret(env),
          ...(extensionBodyText !== undefined ? { bodyOverride: extensionBodyText } : {}),
        })
      );
    }
    if (
      request.method === "POST" &&
      (url.pathname === "/v1/stt/transcribe" || url.pathname === "/v1/reader-audio/audio/transcribe")
    ) {
      const hasWorkerSecret = hasValidWorkerSecret(request, env);
      const hasAuthHeader = Boolean((request.headers.get("Authorization") || "").trim());
      if (!hasWorkerSecret && !hasAuthHeader) {
        return Response.json(
          { code: "UNAUTHORIZED", message: "Authorization Bearer token is required" },
          { status: 401, headers: { "WWW-Authenticate": "Bearer", "Cache-Control": "no-store" } }
        );
      }
      const sttAuthEnv =
        env.CLERK_JWKS_URL || env.CLERK_ISSUER
          ? Object.assign(Object.create(env) as Env, { EDGE_REQUIRE_AUTH: "true" })
          : env;
      const auth = await resolveRouteAuth(sttAuthEnv);
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "stt");
      if (limited) return limited;
      return handleCachedSttTranscribe(request, env, ctx, (forwarded) =>
        fetchDjangoContainer(
          env,
          buildContainerForwardRequest(forwarded, {
            pathname: "/v1/reader-audio/audio/transcribe",
            verifiedApiUserId: auth.userId,
            workerSecret: getConfiguredWorkerSecret(env),
          })
        )
      );
    }
    const forwardWithTimeoutResponse = async (forwarded: Request): Promise<Response> => {
      try {
        const resp = await fetchDjangoContainer(env, forwarded);
        if (productSubject && (isErasureOrRevocation || resp.status === 401 || resp.status === 403)) {
          invalidateProductAdmissionCache(productSubject);
        }
        return resp;
      } catch (error) {
        if (isUpstreamTimeoutError(error)) {
          return Response.json(
            {
              error_code: "upstream_timeout",
              message: "Backend request timed out. Please try again.",
            },
            { status: 504, headers: { "Cache-Control": "private, no-store" } }
          );
        }
        throw error;
      }
    };
    if (request.method === "POST" && endpointPath === "/v1/sync/billing/webhooks/revenuecat") {
      const rawWebhookBody = await request.text();
      const webhookResp = await forwardWithTimeoutResponse(
        buildContainerForwardRequest(request, {
          workerSecret: configuredWorkerSecret,
          bodyOverride: rawWebhookBody,
        })
      );
      if (webhookResp.ok) {
        invalidateShortPaidTierCache();
        try {
          const parsed = JSON.parse(rawWebhookBody) as {
            event?: {
              app_user_id?: unknown;
              original_app_user_id?: unknown;
              aliases?: unknown;
              transferred_to?: unknown;
              transferred_from?: unknown;
            };
          };
          const event = parsed?.event;
          const userIds = new Set<string>();
          const addUserId = (candidate: unknown) => {
            if (typeof candidate === "string" && candidate.trim()) {
              userIds.add(candidate.trim());
            }
          };
          if (event && typeof event === "object") {
            addUserId(event.app_user_id);
            addUserId(event.original_app_user_id);
            if (Array.isArray(event.aliases)) event.aliases.forEach(addUserId);
            if (Array.isArray(event.transferred_to)) event.transferred_to.forEach(addUserId);
            if (Array.isArray(event.transferred_from)) event.transferred_from.forEach(addUserId);
          }
          if (userIds.size > 0) {
            await Promise.all([...userIds].map((uid) => invalidateQuotaTierCache(env, uid)));
          }
        } catch {
          // Ignore malformed webhook JSON; isolate cache already invalidated above.
        }
      }
      return webhookResp;
    }
    // Only billing-sensitive Django routes need a fresh membership verdict.
    if (productSubject && needsDjangoMembership(request.method, endpointPath)) {
      await invalidateQuotaTierCache(env, productSubject);
    }
    const revenueCatReadKey = env.REVENUECAT_DJANGO_READ_ONLY_API_KEY?.trim();
    if (revenueCatV2Enabled(env) &&
        productSubject && needsDjangoMembership(request.method, endpointPath)) {
      const workerSecret = configuredWorkerSecret;
      const membership = workerSecret && revenueCatReadKey ? await verifiedRevenueCatMembership(
        productSubject,
        revenueCatReadKey,
        revenueCatPurchaseEnvironment(env),
      ) : null;
      if (!membership) {
        return Response.json({
          error_code: "membership_unavailable",
          message: "Membership could not be verified. Try again shortly.",
        }, { status: 503 });
      }
      // Billing needs the exact admitted account and provider environment from
      // this read, not separately decoded bearer claims or a legacy DB snapshot.
      if (request.method === "GET" && endpointPath === "/v1/sync/entitlements/me" &&
          request.headers.get("X-ReaderPod-Billing-Admission") === "v1") {
        return Response.json({
          subject: productSubject,
          environment: revenueCatPurchaseEnvironment(env),
          tier: membership.tier,
          status: membership.status,
        }, { headers: { "Cache-Control": "private, no-store" } });
      }
      return forwardWithTimeoutResponse(buildContainerForwardRequest(request, {
        verifiedApiUserId: productSubject,
        workerSecret,
        membership,
      }));
    }

    if (manualFeedRefreshMatch) {
      return handleFeedSubscriptionManualRefresh(request, manualFeedRefreshMatch[1], env, {
        userId: productSubject,
        delegatedDjangoSubject,
        workerSecret: configuredWorkerSecret,
        forwardToDjango: forwardWithTimeoutResponse,
      });
    }

    if (
      request.method === "POST" &&
      (endpointPath === "/v1/feeds/subscriptions" || url.pathname === "/v1/feeds/subscriptions/")
    ) {
      return handleFeedSubscriptionPostWithRssHubAssist(request, env, ctx, {
        verifiedApiUserId: delegatedDjangoSubject,
        workerSecret: configuredWorkerSecret,
        forwardToDjango: forwardWithTimeoutResponse,
      });
    }

    // Route /v1/* and all backend paths to the Django Cloudflare Container
    return forwardWithTimeoutResponse(
      buildContainerForwardRequest(request, {
        verifiedApiUserId: delegatedDjangoSubject,
        workerSecret: configuredWorkerSecret,
      })
    );
  },

  async scheduled(
    controller: ScheduledController,
    env: Env,
    ctx: ExecutionContext
  ): Promise<void> {
    if (isStagingEnvironment(env)) {
      return;
    }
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
    if (ctx && typeof ctx.waitUntil === "function" && env.DJANGO_BACKEND && typeof env.DJANGO_BACKEND.idFromName === "function") {
      ctx.waitUntil(warmDjangoInteractivePool(env, getConfiguredWorkerSecret(env) ?? undefined).catch(() => {}));
    }
    const pollInbox = env.RSS_QUEUE
      ? Promise.resolve().then(() => env.RSS_QUEUE!.send({
          kind: "poll_due_feeds",
          triggeredAt: scheduledIso,
          idempotencyKey: `cron-rss-due-${bucket}`,
        })).then(() => ({ ok: true } as const), (error: unknown) => ({ ok: false, error } as const))
      : Promise.resolve({ ok: true } as const);
    // ZERO background translation, summary, TTS, STT, embedding, or paid-search pre-warming!
    if (env.DISCOVER_MANUAL_COLLECTION_ENABLED === "true" && env.IMPORT_QUEUE) {
      await resumeManualDiscoverCollection({ ...env, IMPORT_QUEUE: env.IMPORT_QUEUE }).catch(() =>
        console.warn("manual_discover_resume_unavailable")
      );
      if (env.CONTENT_BUCKET) {
        await resumeManualDiscoverPublish(
          {
            ...env,
            CONTENT_BUCKET: env.CONTENT_BUCKET,
            IMPORT_QUEUE: env.IMPORT_QUEUE,
          },
          scheduledDate,
        ).catch(() => console.warn("manual_discover_publish_resume_unavailable"));
      }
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

    // 5. Dynamic authoritative feed directory sync on :15 and :45 ticks (R2 timestamp-gated:
    //    6h realtime refresh, 24h MIT/CC0 open registry + RSSHub refresh — zero new Crons).
    if (scheduledDate.getUTCMinutes() % 30 === 15) {
      try {
        await maybeRunScheduledDirectorySync(env, scheduledDate);
      } catch {
        // Non-fatal: never interrupt Inbox RSS polling or Discover collection
      }
    }

    // 6. Automated version-gated 2-pass cloud author avatar backfill sweep (ADR-0296 zero new
    //    Crons; ADR-0014/0020 zero paid Firecrawl/AI spend; 1 R2 GET idle fast path once complete).
    if (
      !isStagingEnvironment(env) &&
      !isEdgeCostKillSwitchActive(env) &&
      env.CONTENT_BUCKET &&
      env.IMPORT_QUEUE
    ) {
      try {
        await maybeRunAuthorAvatarBackfill(env, scheduledDate, ctx);
      } catch {
        // Non-fatal: never interrupt Inbox RSS polling, Discover collection, canary, or directory sync
      }
    }
  },

  async queue(
    batch: MessageBatch<
      | IngestionQueueMessage
      | JevRefreshMessage
      | ReadingJob
      | DailyReadingJob
      | ManualDiscoverCollectionMessage
      | ManualDiscoverPublishMessage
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
    >,
    env: Env,
    ctx: ExecutionContext
  ): Promise<void> {
    const authorDeadline = Date.now() + AUTHOR_ENRICH_BATCH_WALL_CLOCK_MS;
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
      if (body?.kind === "author_registry_sync") {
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
        if (batch.queue !== MANUAL_COLLECTION_QUEUE || !env.IMPORT_QUEUE) { message.ack(); continue; }
        const job = message.body as ManualDiscoverCollectionMessage;
        try {
          const outcome = await runManualDiscoverCollection({ ...env, IMPORT_QUEUE: env.IMPORT_QUEUE }, job, message.attempts);
          if (outcome === "denied") observeManualIntakeAdmission(job, message.attempts, "denied");
          message.ack();
        } catch (error) {
          if (error instanceof ManualIdentityUnavailable) {
            const delay = manualOwnerProofRetryDelay(job, error);
            if (delay === null) {
              observeManualIntakeAdmission(job, message.attempts, "retry_window_closed");
              message.ack();
            } else {
              observeManualIntakeAdmission(job, message.attempts, "transient_retry");
              message.retry({ delaySeconds: delay });
            }
          } else {
            observeManualIntakeAdmission(job, message.attempts,
              error instanceof Error && error.message === "manual_terminal_checkpoint_unverified"
                ? "terminal_checkpoint_pending" : "retrying_failure");
            message.retry({ delaySeconds: 45 });
          }
        }
      } else if (body?.kind === "discover_manual_publish") {
        if (batch.queue !== MANUAL_COLLECTION_QUEUE || !env.IMPORT_QUEUE || !env.CONTENT_BUCKET) {
          message.ack();
          continue;
        }
        const job = message.body as ManualDiscoverPublishMessage;
        try {
          const outcome = await runManualDiscoverPublish(
            { ...env, CONTENT_BUCKET: env.CONTENT_BUCKET, IMPORT_QUEUE: env.IMPORT_QUEUE },
            job,
            ctx,
          );
          observeManualPublishAdmission(job, message.attempts, outcome);
          message.ack();
        } catch (error) {
          if (error instanceof ManualIdentityUnavailable) {
            const delay = manualOwnerProofRetryDelay(job, error);
            if (delay === null) {
              observeManualPublishAdmission(job, message.attempts, "retry_window_closed");
              message.ack();
            } else {
              observeManualPublishAdmission(job, message.attempts, "transient_retry");
              message.retry({ delaySeconds: delay });
            }
          } else {
            observeManualPublishAdmission(job, message.attempts, "retrying_failure");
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
        const authorQueueRes = await handleAuthorEnrichQueue(authorEnrichMessages, authorBatchEnv, ctx, { wallClockBudgetMs: authorDeadline - Date.now() });
        if (authorQueueRes.succeeded > 0 && env.CONTENT_BUCKET) {
          const validBodies = authorEnrichMessages
            .map((m) => m.body)
            .filter((b) => Boolean(b?.domain) && Boolean(b?.authorName));
          const standardPairs = validBodies
            .filter((b) => b.backfillPhase !== "full_registry")
            .map((b) => ({ domain: b.domain, authorName: b.authorName, handle: b.handle ?? null }));
          const fullRegistryBackfillPairs = validBodies
            .filter((b) => b.backfillPhase === "full_registry")
            .map((b) => ({ domain: b.domain, authorName: b.authorName, handle: b.handle ?? null }));
          if (standardPairs.length > 0) {
            const refreshed = await lookupAuthorCardSummariesBatch(env, standardPairs, {
              computeNeedsRevalidation: shouldRevalidateIncompleteAuthorRecord,
            });
            if (refreshed.size > 0) {
              await mergeDiscoverCardChromeEntries(env.CONTENT_BUCKET, { authors: refreshed }, { requireExisting: true }).catch(() => false);
            }
          }
          if (fullRegistryBackfillPairs.length > 0) {
            const refreshed = await lookupAuthorCardSummariesBatch(env, fullRegistryBackfillPairs, {
              computeNeedsRevalidation: shouldRevalidateIncompleteAuthorRecord,
            });
            if (refreshed.size > 0) {
              await mergeDiscoverCardChromeEntries(
                env.CONTENT_BUCKET,
                { authors: refreshed },
                { requireExisting: true, onlyExistingAuthorKeys: true }
              ).catch(() => false);
            }
          }
        }
      } finally {
        if (useRssHubContainerBatch) {
          await stopRssHubContainer(env).catch(() => {});
        }
      }
    }

    // Publisher Brand Registry V2 async logo/SVG/brand-color enrichment (`kind: "publisher_brand_enrich"`).
    if (publisherBrandEnrichMessages.length > 0) {
      const brandQueueRes = await handlePublisherBrandEnrichQueue(publisherBrandEnrichMessages, env, ctx);
      if (brandQueueRes.succeeded > 0 && env.CONTENT_BUCKET) {
        const domains = publisherBrandEnrichMessages
          .map((m) => m.body?.domain)
          .filter((dom): dom is string => typeof dom === "string" && dom.length > 0);
        if (domains.length > 0) {
          const refreshedBrands = await lookupPublisherBrandBatch(env, domains, ctx, { maxSvgHeals: 0 });
          if (refreshedBrands.size > 0) {
            await mergeDiscoverCardChromeEntries(env.CONTENT_BUCKET, { brands: refreshedBrands }, { requireExisting: true }).catch(() => false);
          }
        }
      }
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

    if (ingestionMessages.length > 0 && env.IMPORT_QUEUE && env.RSS_QUEUE) {
      const filteredBatch: MessageBatch<IngestionQueueMessage> = {
        queue: batch.queue,
        messages: ingestionMessages,
        ackAll: () => ingestionMessages.forEach((m) => m.ack()),
        retryAll: (opts) => ingestionMessages.forEach((m) => m.retry(opts)),
      };
      const batchPreextractMemo = new Map<string, Promise<Record<string, unknown> | null>>();
      await handleIngestionQueue(
        filteredBatch,
        {
          ...env,
          IMPORT_QUEUE: env.IMPORT_QUEUE as Queue<ImportJobQueueMessage>,
          RSS_QUEUE: env.RSS_QUEUE,
        },
        ctx,
        {
          preextractImportJob: (payload) =>
            preextractImportJobWithEdgeSSOT(payload, env, ctx, batchPreextractMemo),
        }
      );
    }
  },

  async email(
    message: InboundEmailMessage,
    env: Env,
    ctx: ExecutionContext
  ): Promise<void> {
    await handleInboundForwardedEmail(message, env, ctx, {
      fetchBackend:
        env.DJANGO_BACKEND || containerFetchOverride
          ? (backendReq) => fetchDjangoContainer(env, backendReq)
          : undefined,
    });
  },
});

export default createReaderPodWorker();
