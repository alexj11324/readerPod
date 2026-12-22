import { getContainer } from "@cloudflare/containers";
import { WorkflowEntrypoint, type WorkflowEvent, type WorkflowStep } from "cloudflare:workers";
import { fetchRawRssHubRoute } from "../workers/feed-fetch";
import type { RssHubContainerNamespace } from "../workers/rsshub-container";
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
  BACKEND_ORIGIN?: string;
  INTERNAL_WORKER_SECRET?: string;
  WORKER_SHARED_SECRET?: string;
}

export { RSSHUB_RAW_R2_CACHE_PREFIX };

export async function buildRssHubRawCacheKey(canonicalRssHubUrl: string): Promise<string> {
  return `${RSSHUB_RAW_R2_CACHE_PREFIX}${await sha256Hex(canonicalRssHubUrl.toLowerCase())}.xml`;
}

export interface RssPollQueueMessage {
  kind: "poll_due_feeds" | "poll_feed";
  triggeredAt: string;
  idempotencyKey?: string;
  feedId?: string;
  feedUrl?: string;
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
}

interface DueFeedDescriptor {
  id: string;
  canonical_feed_url: string;
  etag?: string;
  last_modified?: string;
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
  // Use the existing container binding rather than looping back through the public edge endpoint.
  if (env.DJANGO_BACKEND) {
    const container = getContainer(env.DJANGO_BACKEND as never, "primary");
    return container.fetch(new Request(`https://django.readerpod.internal${path}`, requestInit));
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

/**
 * Cloudflare Workflow for durable RSS/Atom feed ingestion (FR-011 / T028 / T033).
 * Triggered on demand by Cron -> Queue (zero always-on polling bots, zero AWS).
 */
export class RssIngestionWorkflow extends WorkflowEntrypoint<IngestionEnv, RssIngestionParams> {
  async run(
    event: WorkflowEvent<RssIngestionParams>,
    step: WorkflowStep
  ): Promise<RssWorkflowSummary> {
    const params = event.payload;
    const idempotencyKey = params.idempotencyKey || event.instanceId;

    const dueFeeds = await step.do(
      "resolve-due-feeds",
      {
        retries: {
          limit: 3,
          delay: "10 seconds",
          backoff: "exponential",
        },
        timeout: DJANGO_CONTAINER_STEP_TIMEOUT,
      },
      async (): Promise<DueFeedDescriptor[]> => {
        if (params.kind === "poll_feed" && params.feedId) {
          return [
            {
              id: params.feedId,
              canonical_feed_url: params.feedUrl || "",
            },
          ];
        }

        const response = await fetchBackend(this.env, "/v1/internal/feeds/due", {
          method: "GET",
          idempotencyKey: `${idempotencyKey}:due`,
        });
        if (!response.ok) {
          throw new RetryableIngestionError(
            `Failed to fetch due feeds (${response.status})`,
            response.status
          );
        }
        const data = (await response.json()) as { feeds?: DueFeedDescriptor[] };
        return Array.isArray(data.feeds) ? data.feeds : [];
      }
    );

    let feedsSucceeded = 0;
    let feedsDeadLettered = 0;
    let entriesEnqueued = 0;

    for (const feed of dueFeeds) {
      const feedIdempotencyKey = `${idempotencyKey}:feed:${feed.id}`;

      try {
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
            if (isRssHubUrl(feed.canonical_feed_url)) {
              const parsedRoute = parseSafeRssHubUrl(feed.canonical_feed_url);
              if (!parsedRoute) {
                throw new NonRetryableIngestionError(
                  `Invalid rsshub:// due feed URL: ${feed.canonical_feed_url}`,
                  422
                );
              }
              const rawResult = await fetchRawRssHubRoute(parsedRoute, {
                CONTENT_BUCKET: this.env.CONTENT_BUCKET,
                RSSHUB_CONTAINER: this.env.RSSHUB_CONTAINER,
                RSSHUB_BASE_URL: this.env.RSSHUB_BASE_URL,
                RSSHUB_KEEP_WARM: this.env.RSSHUB_KEEP_WARM,
              });
              if (!rawResult.ok) {
                if (rawResult.status === 429 || rawResult.status >= 500) {
                  throw new RetryableIngestionError(rawResult.message, rawResult.status);
                }
                throw new NonRetryableIngestionError(rawResult.message, rawResult.status);
              }

              // Persist raw XML in R2 under the deterministic key so Django `poll_feed_source`
              // can read it without requiring any schema/internal_api change, while also keeping
              // the internal poll request payload 100% compatible with existing Django schemas.
              if (this.env.CONTENT_BUCKET) {
                const rawKey = await buildRssHubRawCacheKey(parsedRoute.canonicalUrl);
                await this.env.CONTENT_BUCKET.put(rawKey, rawResult.body, {
                  httpMetadata: { contentType: rawResult.contentType || "application/xml; charset=utf-8" },
                  customMetadata: {
                    canonical_feed_url: parsedRoute.canonicalUrl,
                    fetched_at: new Date().toISOString(),
                    ...(rawResult.etag ? { etag: rawResult.etag } : {}),
                    ...(rawResult.lastModified ? { last_modified: rawResult.lastModified } : {}),
                  },
                });
              }

              return postBackendJson<PollFeedOutcome>(
                this.env,
                `/v1/internal/feeds/${encodeURIComponent(feed.id)}/poll`,
                {
                  feed_id: feed.id,
                  canonical_feed_url: feed.canonical_feed_url,
                  etag: rawResult.etag ?? feed.etag,
                  last_modified: rawResult.lastModified ?? feed.last_modified,
                  triggered_at: params.triggeredAt,
                },
                feedIdempotencyKey
              );
            }

            return postBackendJson<PollFeedOutcome>(
              this.env,
              `/v1/internal/feeds/${encodeURIComponent(feed.id)}/poll`,
              {
                feed_id: feed.id,
                canonical_feed_url: feed.canonical_feed_url,
                etag: feed.etag,
                last_modified: feed.last_modified,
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
              attempts: 4,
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

    return {
      idempotencyKey,
      feedsProcessed: dueFeeds.length,
      feedsSucceeded,
      feedsDeadLettered,
      entriesEnqueued,
    };
  }
}
