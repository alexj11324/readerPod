import { WorkflowEntrypoint, type WorkflowEvent, type WorkflowStep } from "cloudflare:workers";
import { resolveRssHubTransport } from "../workers/author-rsshub";
import {
  fetchDjangoWithCapacityFallback,
  getDjangoContainerStub,
  isUpstreamTimeoutError,
  selectWorkflowDjangoContainerPool,
} from "../workers/django-container";
import {
  fetchRawRssHubRoute,
  parseAndWriteRssHubFeedCache,
  type FeedFetchEnv,
} from "../workers/feed-fetch";
import {
  stopRssHubContainer,
  type RssHubContainerNamespace,
} from "../workers/rsshub-container";
import {
  RSSHUB_RAW_R2_CACHE_PREFIX,
  isRssHubUrl,
  parseSafeRssHubUrl,
  sha256Hex,
} from "../workers/rsshub-route";

export const RSS_POLL_QUEUE_NAME = "readerpod-rss-poll";
export const IMPORT_JOBS_QUEUE_NAME = "readerpod-import-jobs";
export const INGESTION_DLQ_NAME = "readerpod-ingestion-dlq";

export const MAX_QUEUE_ATTEMPTS = 5;
export const BASE_BACKOFF_SECONDS = 15;
export const MAX_BACKOFF_SECONDS = 3600; // 1 hour cap for queue redelivery
// Django container cold starts have exceeded the previous 30–45s step budgets in production.
export const DJANGO_CONTAINER_STEP_TIMEOUT = "2 minutes" as const;
// Bounded concurrency inside the single warm RssHubContainer batch window (Spec 011 FR-003: 4–6).
export const RSSHUB_BATCH_CONCURRENCY = 5;
// Safety cap on bounded `has_more` / `next_cursor` continuation hops per scheduled tick.
export const MAX_DUE_FEED_CONTINUATION_DEPTH = 10;

export interface IngestionEnv {
  CONTENT_BUCKET: R2Bucket;
  IMPORT_QUEUE: Queue<ImportJobQueueMessage>;
  RSS_QUEUE: Queue<RssPollQueueMessage>;
  INGESTION_DLQ: Queue<DeadLetterMessage>;
  RSS_INGESTION_WORKFLOW: Workflow<RssIngestionParams>;
  DJANGO_BACKEND?: DurableObjectNamespace<unknown>;
  RSSHUB_CONTAINER?: RssHubContainerNamespace;
  RSSHUB_BASE_URL?: string;
  RSSHUB_KEEP_WARM?: boolean;
  READERPOD_ENVIRONMENT?: string;
  BACKEND_ORIGIN?: string;
  INTERNAL_WORKER_SECRET?: string;
  WORKER_SHARED_SECRET?: string;
}

export { RSSHUB_RAW_R2_CACHE_PREFIX };

export async function buildRssHubRawCacheKey(canonicalRssHubUrl: string): Promise<string> {
  return `${RSSHUB_RAW_R2_CACHE_PREFIX}${await sha256Hex(canonicalRssHubUrl.toLowerCase())}.xml`;
}

export async function stageRssHubRawXmlInR2(
  bucket: R2Bucket | undefined,
  canonicalRssHubUrl: string,
  body: string,
  metadata: {
    contentType?: string | null;
    etag?: string | null;
    lastModified?: string | null;
    fetchedAt?: string;
  } = {}
): Promise<string | null> {
  if (!bucket) return null;
  const rawKey = await buildRssHubRawCacheKey(canonicalRssHubUrl);
  await bucket.put(rawKey, body, {
    httpMetadata: {
      contentType: metadata.contentType || "application/xml; charset=utf-8",
    },
    customMetadata: {
      canonical_feed_url: canonicalRssHubUrl,
      fetched_at: metadata.fetchedAt ?? new Date().toISOString(),
      ...(metadata.etag ? { etag: metadata.etag } : {}),
      ...(metadata.lastModified ? { last_modified: metadata.lastModified } : {}),
    },
  });
  return rawKey;
}

export type FeedRouteKind = "direct" | "rsshub";
export type FeedEffectiveTier = "pro" | "free";

export interface RssPollQueueMessage {
  kind: "poll_due_feeds" | "poll_feed";
  triggeredAt: string;
  idempotencyKey?: string;
  feedId?: string;
  feedUrl?: string;
  cursor?: string;
  continuationDepth?: number;
}

export interface ImportJobQueueMessage {
  kind: "import_job";
  jobId: string;
  url: string;
  userId?: string;
  sourceType?: string;
  idempotencyKey: string;
  enqueuedAt: string;
}

export type IngestionQueueMessage = RssPollQueueMessage | ImportJobQueueMessage;

export interface DeadLetterMessage {
  sourceQueue: string;
  messageId: string;
  idempotencyKey: string;
  attempts: number;
  reason: string;
  httpStatus?: number;
  failedAt: string;
  payload: unknown;
}

export interface RssIngestionParams {
  kind: "poll_due_feeds" | "poll_feed";
  triggeredAt: string;
  idempotencyKey: string;
  feedId?: string;
  feedUrl?: string;
  cursor?: string;
  continuationDepth?: number;
}

export interface DueFeedDescriptor {
  id: string;
  canonical_feed_url: string;
  etag?: string;
  last_modified?: string;
  route_kind?: FeedRouteKind;
  effective_tier?: FeedEffectiveTier;
}

interface DueFeedsPageResult {
  feeds: DueFeedDescriptor[];
  hasMore: boolean;
  nextCursor: string | null;
}

type RssHubBatchStageOutcome =
  | {
      ok: true;
      etag: string | null;
      lastModified: string | null;
    }
  | {
      ok: false;
      retryable: boolean;
      status: number;
      message: string;
    };

export function resolveDueFeedRouteKind(
  feed: Pick<DueFeedDescriptor, "canonical_feed_url" | "route_kind">
): FeedRouteKind {
  if (feed.route_kind === "rsshub") return "rsshub";
  if (isRssHubUrl(feed.canonical_feed_url)) return "rsshub";
  return "direct";
}

export function partitionDueFeeds(dueFeeds: readonly DueFeedDescriptor[]): {
  directFeeds: DueFeedDescriptor[];
  rsshubFeeds: DueFeedDescriptor[];
} {
  const directFeeds: DueFeedDescriptor[] = [];
  const rsshubFeeds: DueFeedDescriptor[] = [];
  for (const feed of dueFeeds) {
    if (resolveDueFeedRouteKind(feed) === "rsshub") {
      rsshubFeeds.push(feed);
    } else {
      directFeeds.push(feed);
    }
  }
  return { directFeeds, rsshubFeeds };
}

interface PollFeedOutcome {
  feed_id: string;
  status: "ok" | "not_modified" | "error";
  entries_created: number;
  entries_skipped: number;
  new_import_jobs?: Array<{
    job_id: string;
    url: string;
    user_id?: string;
    source_type?: string;
  }>;
  error_code?: string;
}

export interface RssWorkflowSummary {
  idempotencyKey: string;
  feedsProcessed: number;
  feedsSucceeded: number;
  feedsDeadLettered: number;
  entriesEnqueued: number;
  continuationEnqueued?: boolean;
}

class NonRetryableIngestionError extends Error {
  readonly httpStatus?: number;

  constructor(message: string, httpStatus?: number) {
    super(message);
    this.name = "NonRetryableIngestionError";
    this.httpStatus = httpStatus;
  }
}

export class RetryableIngestionError extends Error {
  readonly httpStatus?: number;

  constructor(message: string, httpStatus?: number) {
    super(message);
    this.name = "RetryableIngestionError";
    this.httpStatus = httpStatus;
  }
}

/**
 * Computes deterministic exponential backoff in seconds for queue retries,
 * capped at MAX_BACKOFF_SECONDS to keep redelivery predictable without
 * always-on polling loops.
 */
export function computeExponentialBackoffSeconds(attempt: number): number {
  const safeAttempt = Math.max(1, Math.floor(attempt));
  const raw = BASE_BACKOFF_SECONDS * Math.pow(2, safeAttempt - 1);
  return Math.min(raw, MAX_BACKOFF_SECONDS);
}

/**
 * Produces a deterministic Cloudflare Workflow instance ID (max 100 chars,
 * `[a-zA-Z0-9_-]`) so duplicate queue deliveries coalesce idempotently.
 */
export function buildWorkflowInstanceId(idempotencyKey: string): string {
  const normalized = idempotencyKey
    .replace(/[^a-zA-Z0-9_-]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 88);
  return `rss-${normalized || "default"}`;
}

function fnv1a32Hex(input: string): string {
  let hash = 0x811c9dc5;
  for (let i = 0; i < input.length; i += 1) {
    hash ^= input.charCodeAt(i);
    hash = Math.imul(hash, 0x01000193);
  }
  return (hash >>> 0).toString(16).padStart(8, "0");
}

/**
 * Produces a bounded, collision-resistant continuation idempotency key that stays well
 * within `buildWorkflowInstanceId`'s 88-char limit across arbitrary continuation depths
 * by stripping any prior `:cont:...` suffix and hashing the full `nextCursor`.
 */
export async function buildContinuationIdempotencyKey(
  baseIdempotencyKey: string,
  nextDepth: number,
  nextCursor: string
): Promise<string> {
  const rootKey = baseIdempotencyKey.replace(/:cont:\d+:.*$/, "").slice(0, 48);
  const cursorHash = (await sha256Hex(nextCursor)).slice(0, 16);
  return `${rootKey}:cont:${nextDepth}:${cursorHash}`;
}

/**
 * Derives a deterministic idempotency key for a queue message when the
 * producer omitted one.
 */
export function resolveIdempotencyKey(
  queueName: string,
  message: Message<IngestionQueueMessage>
): string {
  const body = message.body;
  if (body && typeof body === "object" && "idempotencyKey" in body && body.idempotencyKey) {
    return body.idempotencyKey;
  }
  if (body && typeof body === "object" && body.kind === "poll_due_feeds") {
    // Coalesce scheduled triggers into 15-minute buckets matching the Cron cadence.
    const bucket = body.triggeredAt ? body.triggeredAt.slice(0, 16) : message.id;
    if (typeof body.cursor === "string" && body.cursor.trim()) {
      const depth =
        typeof body.continuationDepth === "number" && Number.isFinite(body.continuationDepth)
          ? Math.max(1, Math.floor(body.continuationDepth))
          : 1;
      const root = `rss-due-${bucket}`.slice(0, 48);
      return `${root}:cont:${depth}:${fnv1a32Hex(body.cursor.trim())}`;
    }
    return `rss-due-${bucket}`;
  }
  if (body && typeof body === "object" && body.kind === "poll_feed" && body.feedId) {
    const bucket = body.triggeredAt ? body.triggeredAt.slice(0, 16) : message.id;
    return `rss-feed-${body.feedId}-${bucket}`;
  }
  return `${queueName}-${message.id}`;
}

function buildBackendHeaders(env: IngestionEnv, idempotencyKey: string): HeadersInit {
  const headers: Record<string, string> = {
    "Content-Type": "application/json",
    Accept: "application/json",
    "Idempotency-Key": idempotencyKey,
  };
  const workerSecret = (env.WORKER_SHARED_SECRET || env.INTERNAL_WORKER_SECRET || "").trim();
  if (workerSecret) {
    headers["X-Worker-Secret"] = workerSecret;
  }
  return headers;
}

function requireBackendOrigin(env: IngestionEnv): string {
  if (!env.BACKEND_ORIGIN) {
    throw new RetryableIngestionError("DJANGO_BACKEND or BACKEND_ORIGIN binding not configured", 503);
  }
  return env.BACKEND_ORIGIN.replace(/\/+$/, "");
}

async function fetchBackend(
  env: IngestionEnv,
  path: string,
  init: {
    method: "GET" | "POST";
    idempotencyKey: string;
    body?: unknown;
  }
): Promise<Response> {
  const requestInit: RequestInit = {
    method: init.method,
    headers: buildBackendHeaders(env, init.idempotencyKey),
    ...(init.body === undefined ? {} : { body: JSON.stringify(init.body) }),
  };

  // Workflows run outside the edge request path but still receive the Worker's bindings.
  // Route through the Django container pool with capacity fallback (ADR-0930 Pillar 3)
  // while preserving the 2-minute workflow step timeout (no 12s interactive GET abort).
  if (env.DJANGO_BACKEND) {
    const djangoBinding = env.DJANGO_BACKEND;
    const { primaryInstance, fallbackInstance } = selectWorkflowDjangoContainerPool(env);
    return fetchDjangoWithCapacityFallback({
      primaryInstance,
      fallbackInstance,
      makeRequest: () => new Request(`https://django.readerpod.internal${path}`, requestInit),
      getStub: (name) => getDjangoContainerStub(djangoBinding, name),
      allowNonCapacityGetFallback: init.method === "GET",
      isTimeoutError: isUpstreamTimeoutError,
    });
  }

  const origin = requireBackendOrigin(env);
  return fetch(`${origin}${path}`, requestInit);
}

async function postBackendJson<TResponse>(
  env: IngestionEnv,
  path: string,
  payload: unknown,
  idempotencyKey: string
): Promise<TResponse> {
  const response = await fetchBackend(env, path, {
    method: "POST",
    idempotencyKey,
    body: payload,
  });

  if (response.ok) {
    const text = await response.text();
    return (text ? JSON.parse(text) : {}) as TResponse;
  }

  const detail = await response.text().catch(() => "");
  if (response.status === 429 || response.status >= 500) {
    throw new RetryableIngestionError(
      `Backend transient error (${response.status}) on ${path}: ${detail.slice(0, 200)}`,
      response.status
    );
  }
  throw new NonRetryableIngestionError(
    `Backend rejected request (${response.status}) on ${path}: ${detail.slice(0, 200)}`,
    response.status
  );
}

async function sendToDeadLetterQueue(
  env: IngestionEnv,
  entry: DeadLetterMessage
): Promise<void> {
  await env.INGESTION_DLQ.send(entry, { contentType: "json" });
}

function isWorkflowAlreadyExistsError(error: unknown): boolean {
  if (!(error instanceof Error)) return false;
  const msg = error.message.toLowerCase();
  return msg.includes("already exists") || msg.includes("duplicate");
}

async function processRssPollMessage(
  message: Message<RssPollQueueMessage>,
  env: IngestionEnv,
  idempotencyKey: string
): Promise<void> {
  const payload = message.body;
  if (!payload || (payload.kind !== "poll_due_feeds" && payload.kind !== "poll_feed")) {
    throw new NonRetryableIngestionError("Invalid RSS poll queue payload");
  }

  const instanceId = buildWorkflowInstanceId(idempotencyKey);
  const params: RssIngestionParams = {
    kind: payload.kind,
    triggeredAt: payload.triggeredAt || new Date().toISOString(),
    idempotencyKey,
    feedId: payload.feedId,
    feedUrl: payload.feedUrl,
    ...(typeof payload.cursor === "string" && payload.cursor.trim()
      ? { cursor: payload.cursor.trim() }
      : {}),
    ...(typeof payload.continuationDepth === "number" && Number.isFinite(payload.continuationDepth)
      ? { continuationDepth: Math.max(0, Math.floor(payload.continuationDepth)) }
      : {}),
  };

  try {
    await env.RSS_INGESTION_WORKFLOW.create({
      id: instanceId,
      params,
    });
  } catch (error) {
    // Idempotent duplicate delivery: workflow instance with this key already exists.
    if (isWorkflowAlreadyExistsError(error)) {
      return;
    }
    throw error;
  }
}

export interface IngestionQueueOptions {
  preextractImportJob?: (
    payload: ImportJobQueueMessage
  ) => Promise<Record<string, unknown> | null>;
}

async function processImportJobMessage(
  message: Message<ImportJobQueueMessage>,
  env: IngestionEnv,
  idempotencyKey: string,
  options?: IngestionQueueOptions
): Promise<void> {
  const payload = message.body;
  if (!payload || payload.kind !== "import_job" || !payload.jobId || !payload.url) {
    throw new NonRetryableIngestionError("Invalid import job queue payload");
  }

  let preextractedContent: Record<string, unknown> | null = null;
  if (options?.preextractImportJob) {
    try {
      preextractedContent = await options.preextractImportJob(payload);
    } catch (error) {
      if (error instanceof RetryableIngestionError) {
        throw error;
      }
      preextractedContent = null;
    }
  }

  await postBackendJson(
    env,
    "/v1/internal/imports/process",
    {
      job_id: payload.jobId,
      url: payload.url,
      user_id: payload.userId,
      source_type: payload.sourceType,
      idempotency_key: idempotencyKey,
      ...(preextractedContent ? { preextracted_content: preextractedContent } : {}),
    },
    idempotencyKey
  );
}

/**
 * Cloudflare Queue consumer handler for `readerpod-rss-poll` and
 * `readerpod-import-jobs`. Enforces per-message idempotency, exponential
 * backoff retries, and dead-letter routing on permanent or exhausted failures.
 */
export async function handleIngestionQueue(
  batch: MessageBatch<IngestionQueueMessage>,
  env: IngestionEnv,
  _ctx: ExecutionContext,
  options?: IngestionQueueOptions
): Promise<void> {
  for (const message of batch.messages) {
    const idempotencyKey = resolveIdempotencyKey(batch.queue, message);

    try {
      if (batch.queue === RSS_POLL_QUEUE_NAME) {
        await processRssPollMessage(
          message as Message<RssPollQueueMessage>,
          env,
          idempotencyKey
        );
      } else if (batch.queue === IMPORT_JOBS_QUEUE_NAME) {
        await processImportJobMessage(
          message as Message<ImportJobQueueMessage>,
          env,
          idempotencyKey,
          options
        );
      } else {
        throw new NonRetryableIngestionError(`Unsupported queue binding: ${batch.queue}`);
      }

      message.ack();
    } catch (error) {
      const reason = error instanceof Error ? error.message : String(error);
      const httpStatus =
        error instanceof NonRetryableIngestionError || error instanceof RetryableIngestionError
          ? error.httpStatus
          : undefined;

      const isPermanent = error instanceof NonRetryableIngestionError;
      const retriesExhausted = message.attempts >= MAX_QUEUE_ATTEMPTS;

      if (isPermanent || retriesExhausted) {
        await sendToDeadLetterQueue(env, {
          sourceQueue: batch.queue,
          messageId: message.id,
          idempotencyKey,
          attempts: message.attempts,
          reason: isPermanent ? `non_retryable: ${reason}` : `max_retries_exhausted: ${reason}`,
          httpStatus,
          failedAt: new Date().toISOString(),
          payload: message.body,
        });
        message.ack();
      } else {
        message.retry({
          delaySeconds: computeExponentialBackoffSeconds(message.attempts),
        });
      }
    }
  }
}

async function runWithBoundedConcurrency<TItem>(
  items: readonly TItem[],
  concurrency: number,
  worker: (item: TItem) => Promise<void>
): Promise<void> {
  const safeConcurrency = Math.max(1, Math.min(concurrency, items.length || 1));
  let nextIndex = 0;
  const runners = Array.from({ length: safeConcurrency }, async () => {
    while (nextIndex < items.length) {
      const current = items[nextIndex];
      nextIndex += 1;
      await worker(current);
    }
  });
  await Promise.all(runners);
}

/**
 * Cloudflare Workflow for durable RSS/Atom feed ingestion (FR-011 / T028 / T033 / Spec 011 T008).
 * Triggered on demand by Cron -> Queue (zero always-on polling bots, zero AWS).
 */
export class RssIngestionWorkflow extends WorkflowEntrypoint<IngestionEnv, RssIngestionParams> {
  async run(
    event: WorkflowEvent<RssIngestionParams>,
    step: WorkflowStep
  ): Promise<RssWorkflowSummary> {
    const params = event.payload;
    const idempotencyKey = params.idempotencyKey || event.instanceId;

    const duePage = await step.do(
      "resolve-due-feeds",
      {
        retries: {
          limit: 3,
          delay: "10 seconds",
          backoff: "exponential",
        },
        timeout: DJANGO_CONTAINER_STEP_TIMEOUT,
      },
      async (): Promise<DueFeedsPageResult> => {
        if (params.kind === "poll_feed" && params.feedId) {
          const feedUrl = params.feedUrl || "";
          return {
            feeds: [
              {
                id: params.feedId,
                canonical_feed_url: feedUrl,
                route_kind: isRssHubUrl(feedUrl) ? "rsshub" : "direct",
              },
            ],
            hasMore: false,
            nextCursor: null,
          };
        }

        const duePath =
          typeof params.cursor === "string" && params.cursor.trim()
            ? `/v1/internal/feeds/due?cursor=${encodeURIComponent(params.cursor.trim())}`
            : "/v1/internal/feeds/due";
        const response = await fetchBackend(this.env, duePath, {
          method: "GET",
          idempotencyKey: `${idempotencyKey}:due`,
        });
        if (!response.ok) {
          throw new RetryableIngestionError(
            `Failed to fetch due feeds (${response.status})`,
            response.status
          );
        }
        const data = (await response.json()) as {
          feeds?: DueFeedDescriptor[];
          has_more?: boolean;
          next_cursor?: string | null;
        };
        const feeds = Array.isArray(data.feeds) ? data.feeds : [];
        const nextCursor =
          typeof data.next_cursor === "string" && data.next_cursor.trim()
            ? data.next_cursor.trim()
            : null;
        return {
          feeds,
          hasMore: data.has_more === true && Boolean(nextCursor),
          nextCursor,
        };
      }
    );

    const dueFeeds = duePage.feeds;
    const { rsshubFeeds } = partitionDueFeeds(dueFeeds);
    const rsshubFeedIds = new Set<string>(rsshubFeeds.map((feed) => feed.id));

    // Spec 011 FR-003: Execute all due `rsshub://` routes inside ONE single warm
    // `RssHubContainer` window (`RSSHUB_KEEP_WARM: true`, bounded concurrency 4–6),
    // staging both `feeds/rsshub-raw/v1/<sha256>.xml` (Django bridge) and
    // `feeds/rsshub-cache/v1/<sha256>.json` (shared SWR preview cache), then
    // unconditionally stop the container in `finally` to eliminate the 60s idle tail.
    let stagedRssHubOutcomes: Record<string, RssHubBatchStageOutcome> = {};
    if (rsshubFeeds.length > 0) {
      stagedRssHubOutcomes = await step.do(
        "batch-fetch-rsshub-feeds",
        {
          retries: {
            limit: 2,
            delay: "10 seconds",
            backoff: "exponential",
          },
          timeout: DJANGO_CONTAINER_STEP_TIMEOUT,
        },
        async (): Promise<Record<string, RssHubBatchStageOutcome>> => {
          const outcomes: Record<string, RssHubBatchStageOutcome> = {};
          const batchEnv: FeedFetchEnv = {
            CONTENT_BUCKET: this.env.CONTENT_BUCKET,
            RSSHUB_CONTAINER: this.env.RSSHUB_CONTAINER,
            RSSHUB_BASE_URL: this.env.RSSHUB_BASE_URL,
            RSSHUB_KEEP_WARM: true,
          };
          const inFlightByCanonicalUrl = new Map<string, Promise<RssHubBatchStageOutcome>>();
          const isContainerTransport = resolveRssHubTransport(batchEnv).kind === "container";
          let usedRssHubContainer = false;

          try {
            await runWithBoundedConcurrency(rsshubFeeds, RSSHUB_BATCH_CONCURRENCY, async (feed) => {
              const parsedRoute = parseSafeRssHubUrl(feed.canonical_feed_url);
              if (!parsedRoute) {
                outcomes[feed.id] = {
                  ok: false,
                  retryable: false,
                  status: 422,
                  message: `Invalid rsshub:// due feed URL: ${feed.canonical_feed_url}`,
                };
                return;
              }

              let task = inFlightByCanonicalUrl.get(parsedRoute.canonicalUrl);
              if (!task) {
                if (isContainerTransport) {
                  usedRssHubContainer = true;
                }
                task = (async (): Promise<RssHubBatchStageOutcome> => {
                  try {
                    const rawResult = await fetchRawRssHubRoute(parsedRoute, batchEnv, {
                      keepWarm: true,
                    });
                    if (!rawResult.ok) {
                      return {
                        ok: false,
                        retryable: rawResult.status === 429 || rawResult.status >= 500,
                        status: rawResult.status,
                        message: rawResult.message,
                      };
                    }

                    // Dual R2 staging:
                    // 1) Raw XML bridge for Django `poll_feed_source` (`feeds/rsshub-raw/v1/<sha256>.xml`)
                    // 2) Shared SWR preview cache for Add Source (`feeds/rsshub-cache/v1/<sha256>.json`)
                    await stageRssHubRawXmlInR2(
                      this.env.CONTENT_BUCKET,
                      parsedRoute.canonicalUrl,
                      rawResult.body,
                      {
                        contentType: rawResult.contentType,
                        etag: rawResult.etag,
                        lastModified: rawResult.lastModified,
                      }
                    );
                    await parseAndWriteRssHubFeedCache(parsedRoute, rawResult, batchEnv).catch(
                      () => null
                    );

                    return {
                      ok: true,
                      etag: rawResult.etag,
                      lastModified: rawResult.lastModified,
                    };
                  } catch (err) {
                    const msg = err instanceof Error ? err.message : String(err);
                    return {
                      ok: false,
                      retryable: true,
                      status: 503,
                      message: msg || "RSSHub batch route fetch failed",
                    };
                  }
                })();
                inFlightByCanonicalUrl.set(parsedRoute.canonicalUrl, task);
              }

              outcomes[feed.id] = await task;
            });
          } finally {
            if (usedRssHubContainer) {
              await stopRssHubContainer(this.env).catch(() => {});
            }
          }

          return outcomes;
        }
      );
    }

    let feedsSucceeded = 0;
    let feedsDeadLettered = 0;
    let entriesEnqueued = 0;

    // Preserve Django's Pro-before-Free ordering while polling directFeeds and staged rsshubFeeds.
    for (const feed of dueFeeds) {
      const feedIdempotencyKey = `${idempotencyKey}:feed:${feed.id}`;
      const isRssHub = rsshubFeedIds.has(feed.id);
      let failedAttempts = 4;

      try {
        if (isRssHub) {
          const staged = stagedRssHubOutcomes[feed.id];
          if (!staged || !staged.ok) {
            // Failed during pre-staging inside `batch-fetch-rsshub-feeds` before `poll-feed-*` ran.
            failedAttempts = 1;
            const status = staged?.status ?? 503;
            const message =
              staged?.message ?? `RSSHub route staging failed for ${feed.canonical_feed_url}`;
            if (staged && !staged.retryable) {
              throw new NonRetryableIngestionError(message, status);
            }
            throw new RetryableIngestionError(message, status);
          }
        }

        const stagedMeta = isRssHub ? stagedRssHubOutcomes[feed.id] : undefined;
        const outcome = await step.do(
          `poll-feed-${feed.id}`,
          {
            retries: {
              limit: 4,
              delay: "15 seconds",
              backoff: "exponential",
            },
            timeout: DJANGO_CONTAINER_STEP_TIMEOUT,
          },
          async (): Promise<PollFeedOutcome> => {
            return postBackendJson<PollFeedOutcome>(
              this.env,
              `/v1/internal/feeds/${encodeURIComponent(feed.id)}/poll`,
              {
                feed_id: feed.id,
                canonical_feed_url: feed.canonical_feed_url,
                etag: (stagedMeta && stagedMeta.ok ? stagedMeta.etag : undefined) ?? feed.etag,
                last_modified:
                  (stagedMeta && stagedMeta.ok ? stagedMeta.lastModified : undefined) ??
                  feed.last_modified,
                triggered_at: params.triggeredAt,
              },
              feedIdempotencyKey
            );
          }
        );

        feedsSucceeded += 1;

        if (outcome.new_import_jobs && outcome.new_import_jobs.length > 0) {
          const enqueuedCount = await step.do(
            `enqueue-feed-imports-${feed.id}`,
            {
              retries: {
                limit: 3,
                delay: "5 seconds",
                backoff: "exponential",
              },
              timeout: "20 seconds",
            },
            async (): Promise<number> => {
              const jobs = outcome.new_import_jobs ?? [];
              const messages = jobs.map((job) => ({
                body: {
                  kind: "import_job" as const,
                  jobId: job.job_id,
                  url: job.url,
                  userId: job.user_id,
                  sourceType: job.source_type,
                  idempotencyKey: `rss-import:${feed.id}:${job.job_id}`,
                  enqueuedAt: new Date().toISOString(),
                },
                contentType: "json" as const,
              }));
              // Cloudflare Queues sendBatch accepts at most 100 messages per batch.
              // ZERO background AI / translation / TTS jobs are ever emitted here (ADR-0014).
              for (let offset = 0; offset < messages.length; offset += 100) {
                await this.env.IMPORT_QUEUE.sendBatch(messages.slice(offset, offset + 100));
              }
              return jobs.length;
            }
          );
          entriesEnqueued += enqueuedCount;
        }
      } catch (error) {
        feedsDeadLettered += 1;
        const reason = error instanceof Error ? error.message : String(error);

        await step.do(
          `dead-letter-feed-${feed.id}`,
          {
            retries: {
              limit: 2,
              delay: "5 seconds",
              backoff: "constant",
            },
            timeout: "15 seconds",
          },
          async (): Promise<void> => {
            await sendToDeadLetterQueue(this.env, {
              sourceQueue: RSS_POLL_QUEUE_NAME,
              messageId: event.instanceId,
              idempotencyKey: feedIdempotencyKey,
              attempts: failedAttempts,
              reason: `workflow_step_failed: ${reason}`,
              failedAt: new Date().toISOString(),
              payload: {
                feedId: feed.id,
                canonical_feed_url: feed.canonical_feed_url,
                triggeredAt: params.triggeredAt,
              },
            });
          }
        );
      }
    }

    const currentDepth =
      typeof params.continuationDepth === "number" && Number.isFinite(params.continuationDepth)
        ? Math.max(0, Math.floor(params.continuationDepth))
        : 0;
    let continuationEnqueued = false;
    if (
      params.kind === "poll_due_feeds" &&
      duePage.hasMore &&
      duePage.nextCursor &&
      duePage.nextCursor !== params.cursor &&
      currentDepth < MAX_DUE_FEED_CONTINUATION_DEPTH &&
      this.env.RSS_QUEUE
    ) {
      const nextDepth = currentDepth + 1;
      const nextCursor = duePage.nextCursor;
      const continuationKey = await buildContinuationIdempotencyKey(
        idempotencyKey,
        nextDepth,
        nextCursor
      );
      await step.do(
        "enqueue-due-feeds-continuation",
        {
          retries: {
            limit: 3,
            delay: "5 seconds",
            backoff: "exponential",
          },
          timeout: "20 seconds",
        },
        async (): Promise<void> => {
          await this.env.RSS_QUEUE.send(
            {
              kind: "poll_due_feeds",
              triggeredAt: params.triggeredAt,
              idempotencyKey: continuationKey,
              cursor: nextCursor,
              continuationDepth: nextDepth,
            },
            { contentType: "json" }
          );
        }
      );
      continuationEnqueued = true;
    }

    return {
      idempotencyKey,
      feedsProcessed: dueFeeds.length,
      feedsSucceeded,
      feedsDeadLettered,
      entriesEnqueued,
      ...(continuationEnqueued ? { continuationEnqueued: true } : {}),
    };
  }
}
