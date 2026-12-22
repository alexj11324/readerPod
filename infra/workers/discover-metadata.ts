import { storedArticleUrl, storedArticleDigests } from "./public-reading";
import { publisherAddress } from "./article-address";
import { fetchOriginMetadata, type ExtractEnv } from "./extract";
import { enqueueDiscoverCatalogPgSync } from "./discover-catalog-sync";
import { sha256Hex } from "./r2-cache";
import { rssOnly, rssOnlyItem, rssOnlyOrigins } from "./rss-only";
import type { DiscoverCatalogArticle, DiscoverCatalogSnapshot } from "./discover";
import {
  isLowResOrRejectedCoverUrl,
  normalizeCoverImageUrl,
  probeCoverImageDimensions,
} from "./discover-media";

export const DISCOVER_CATALOG_R2_KEY = "discover/catalog_v1.json";
export const DISCOVER_CATALOG_WITNESS_PREFIX = "discover/catalog-witness/v1/";
export function discoverCatalogWitnessKey(day: string): string {
  return `${DISCOVER_CATALOG_WITNESS_PREFIX}${day}.json`;
}
const DISCOVER_METADATA_TASK_PREFIX = "discover/metadata-tasks/v1/";
const DISCOVER_METADATA_LEASE_MS = 90_000;
const DISCOVER_METADATA_STALE_QUEUE_MS = 2 * 60 * 60 * 1000;
const DISCOVER_METADATA_TERMINAL_RETRY_MS = 30 * 24 * 60 * 60 * 1000;
const DISCOVER_METADATA_RETRY_DELAYS_SECONDS = [60, 300, 900, 3600, 7200];
const DISCOVER_METADATA_MAX_ATTEMPTS = 5;
const DISCOVER_METADATA_BATCH_SIZE = 6;

const JSON_METADATA = { contentType: "application/json; charset=utf-8" };

export interface DiscoverMetadataEnv extends ExtractEnv {
  CONTENT_BUCKET?: R2Bucket;
  IMPORT_QUEUE?: Queue<unknown>;
  DJANGO_BACKEND?: DurableObjectNamespace<unknown>;
  BACKEND_ORIGIN?: string;
  WORKER_SHARED_SECRET?: string;
  INTERNAL_WORKER_SECRET?: string;
}

export type DiscoverMetadataEnrichmentState =
  | "queued"
  | "leased"
  | "succeeded"
  | "no_cover"
  | "access_restricted"
  | "retryable_failed"
  | "failed";

export interface DiscoverMetadataTaskItem {
  feed_trailing_slash?: boolean;
  task_key: string;
  canonical_url: string;
  source_slug: string;
}

export interface DiscoverMetadataEnrichQueueMessage {
  kind: "discover_metadata_enrich";
  batch_key: string;
  run_date: string;
  queued_at: string;
  items: DiscoverMetadataTaskItem[];
}

interface DiscoverMetadataTaskRecord {
  schema_version: 1;
  task_key: string;
  canonical_url: string;
  source_slug: string;
  operation: "origin_metadata_cover";
  status: DiscoverMetadataEnrichmentState;
  attempts: number;
  lease_token: string | null;
  lease_expires_at_ms: number;
  next_retry_at_ms: number;
  failure_reason: string | null;
  last_run_date: string;
  created_at: string;
  updated_at: string;
}

interface R2Read<T> {
  object: R2ObjectBody | null;
  value: T | null;
}

function metadataTaskKey(taskKey: string): string {
  return `${DISCOVER_METADATA_TASK_PREFIX}${taskKey}.json`;
}

async function readJsonObject<T>(bucket: R2Bucket, key: string): Promise<R2Read<T>> {
  const object = await bucket.get(key);
  if (!object) return { object: null, value: null };
  try {
    return { object, value: (await object.json()) as T };
  } catch {
    return { object, value: null };
  }
}

export function conditionalWriteOptions(object: R2ObjectBody | null): R2PutOptions {
  const etag = object?.etag || object?.httpEtag?.replace(/^W\//, "");
  return {
    httpMetadata: JSON_METADATA,
    // RFC 7232 If-None-Match:* is the create-if-absent primitive; etagMatches is the CAS
    // primitive for an existing strong-consistent R2 object. Test doubles without ETags fall
    // back to an unconditional write, while production R2 always exposes an ETag.
    onlyIf: etag ? { etagMatches: etag } : object ? undefined : new Headers({ "if-none-match": "*" }),
  };
}

function writeDidLoseRace(result: unknown): boolean {
  return result === null;
}

async function writeTaskRecord(
  bucket: R2Bucket,
  record: DiscoverMetadataTaskRecord,
  priorObject: R2ObjectBody | null
): Promise<boolean> {
  try {
    const result = await bucket.put(metadataTaskKey(record.task_key), JSON.stringify(record), conditionalWriteOptions(priorObject));
    return !writeDidLoseRace(result);
  } catch {
    return false;
  }
}

function terminalRetryAt(nowMs: number): number {
  return nowMs + DISCOVER_METADATA_TERMINAL_RETRY_MS;
}

function taskHost(url: string): string {
  try {
    return new URL(url).hostname.toLowerCase().replace(/^www\./, "");
  } catch {
    return "unknown";
  }
}

export function discoverMetadataNeedsEnrichment(item: DiscoverCatalogArticle, nowMs: number = Date.now()): boolean {
  const state = item.metadata_enrichment_state;
  if (!state) return true;
  const nextRetryAt = item.metadata_next_retry_at ? Date.parse(item.metadata_next_retry_at) : 0;
  if ((state === "retryable_failed" || state === "failed") && nextRetryAt > nowMs) return false;
  if ((state === "succeeded" || state === "no_cover" || state === "access_restricted") && nextRetryAt > nowMs) return false;
  if ((state === "queued" || state === "leased") && item.metadata_enriched_at) {
    return nowMs - Date.parse(item.metadata_enriched_at) >= DISCOVER_METADATA_STALE_QUEUE_MS;
  }
  if (state === "queued" || state === "leased") return false;
  return true;
}

async function buildTaskItem(item: DiscoverCatalogArticle): Promise<DiscoverMetadataTaskItem> {
  const taskKey = await sha256Hex(`discover-metadata-v1:${item.canonical_url}`);
  return {
    task_key: taskKey,
    canonical_url: item.canonical_url,
    ...(item.feed_trailing_slash === true ? { feed_trailing_slash: true } : {}),
    source_slug: item.source_slug,
  };
}

interface PreparedDiscoverMetadataTasks {
  candidateCount: number;
  send: () => Promise<void>;
}

export async function prepareDiscoverMetadataTasks(
  env: DiscoverMetadataEnv,
  items: DiscoverCatalogArticle[],
  runDate: string,
  ctx?: ExecutionContext
): Promise<PreparedDiscoverMetadataTasks> {
  if (!env.IMPORT_QUEUE) return { candidateCount: 0, send: async () => undefined };
  const nowMs = Date.now();
  const facts = await rssOnlyOrigins(env.CONTENT_BUCKET);
  const candidates = items.filter(item => !rssOnlyItem(item, facts) && discoverMetadataNeedsEnrichment(item, nowMs));
  if (candidates.length === 0) return { candidateCount: 0, send: async () => undefined };

  const byHost = new Map<string, DiscoverCatalogArticle[]>();
  for (const item of candidates) {
    const host = taskHost(item.canonical_url);
    const list = byHost.get(host) || [];
    list.push(item);
    byHost.set(host, list);
  }

  const groups: DiscoverCatalogArticle[][] = [];
  for (const host of Array.from(byHost.keys()).sort()) {
    const hostItems = (byHost.get(host) || []).sort((a, b) => a.canonical_url.localeCompare(b.canonical_url));
    for (let i = 0; i < hostItems.length; i += DISCOVER_METADATA_BATCH_SIZE) {
      groups.push(hostItems.slice(i, i + DISCOVER_METADATA_BATCH_SIZE));
    }
  }
  const queuedAt = new Date().toISOString();
  const messages: Array<{ body: DiscoverMetadataEnrichQueueMessage; contentType: "json"; delaySeconds: number }> = [];
  for (let groupIndex = 0; groupIndex < groups.length; groupIndex += 1) {
    const taskItems: DiscoverMetadataTaskItem[] = [];
    for (const item of groups[groupIndex]) {
      taskItems.push(await buildTaskItem(item));
    }
    const batchKey = await sha256Hex(
      `discover-metadata-batch-v1:${runDate}:${groupIndex}:${taskItems.map((it) => it.task_key).join(",")}`
    );
    messages.push({
      body: {
        kind: "discover_metadata_enrich",
        batch_key: batchKey,
        run_date: runDate,
        queued_at: queuedAt,
        items: taskItems,
      },
      contentType: "json",
      // Spread domain-grouped metadata work across ten minutes instead of bursting hundreds of
      // simultaneous origin fetches. Queue retry/backoff remains controlled per task ledger.
      delaySeconds: Math.min(7200, groupIndex * 5),
    });
    for (const item of groups[groupIndex]) {
      item.metadata_enrichment_state = "queued";
      item.metadata_enriched_at = queuedAt;
      item.metadata_next_retry_at = null;
      item.metadata_failure_reason = null;
    }
  }

  const send = async () => {
    const sendPromise = (async () => {
      for (let i = 0; i < messages.length; i += 100) {
        await env.IMPORT_QUEUE!.sendBatch(messages.slice(i, i + 100));
      }
    })();
    if (ctx && typeof ctx.waitUntil === "function") {
      ctx.waitUntil(sendPromise.catch(() => undefined));
    } else {
      await sendPromise.catch(() => undefined);
    }
  };
  return { candidateCount: candidates.length, send };
}

export async function enqueueDiscoverMetadataTasks(
  env: DiscoverMetadataEnv,
  items: DiscoverCatalogArticle[],
  runDate: string,
  ctx?: ExecutionContext
): Promise<number> {
  const prepared = await prepareDiscoverMetadataTasks(env, items, runDate, ctx);
  await prepared.send();
  return prepared.candidateCount;
}

async function acquireTaskLease(
  env: DiscoverMetadataEnv,
  task: DiscoverMetadataTaskItem,
  runDate: string
): Promise<{ acquired: boolean; reason: string; record: DiscoverMetadataTaskRecord | null; object: R2ObjectBody | null }> {
  const bucket = env.CONTENT_BUCKET;
  const nowMs = Date.now();
  const nowIso = new Date(nowMs).toISOString();
  const leaseToken = crypto.randomUUID();
  const baseRecord: DiscoverMetadataTaskRecord = {
    schema_version: 1,
    task_key: task.task_key,
    canonical_url: task.canonical_url,
    source_slug: task.source_slug,
    operation: "origin_metadata_cover",
    status: "leased",
    attempts: 1,
    lease_token: leaseToken,
    lease_expires_at_ms: nowMs + DISCOVER_METADATA_LEASE_MS,
    next_retry_at_ms: 0,
    failure_reason: null,
    last_run_date: runDate,
    created_at: nowIso,
    updated_at: nowIso,
  };
  if (!bucket) {
    return { acquired: true, reason: "no_bucket_test_mode", record: baseRecord, object: null };
  }

  for (let attempt = 0; attempt < 3; attempt += 1) {
    const existing = await readJsonObject<DiscoverMetadataTaskRecord>(bucket, metadataTaskKey(task.task_key));
    const prior = existing.value;
    if (prior) {
      const terminal = prior.status === "succeeded" || prior.status === "no_cover" || prior.status === "access_restricted" || prior.status === "failed";
      if (terminal && prior.next_retry_at_ms > nowMs) {
        return { acquired: false, reason: `terminal_${prior.status}`, record: prior, object: existing.object };
      }
      if (
        (prior.status === "leased" || prior.status === "queued") &&
        prior.lease_expires_at_ms > nowMs
      ) {
        return { acquired: false, reason: "lease_in_progress", record: prior, object: existing.object };
      }
      if ((prior.status === "retryable_failed" || prior.status === "failed") && prior.next_retry_at_ms > nowMs) {
        return { acquired: false, reason: "backoff_active", record: prior, object: existing.object };
      }
    }

    const record: DiscoverMetadataTaskRecord = {
      ...baseRecord,
      attempts: Math.max(1, (prior?.attempts || 0) + 1),
      created_at: prior?.created_at || nowIso,
    };
    if (await writeTaskRecord(bucket, record, existing.object)) {
      return { acquired: true, reason: "acquired", record, object: existing.object };
    }
  }
  return { acquired: false, reason: "lease_race", record: null, object: null };
}

async function finishTaskRecord(
  env: DiscoverMetadataEnv,
  leaseRecord: DiscoverMetadataTaskRecord | null,
  status: DiscoverMetadataEnrichmentState,
  failureReason: string | null,
  retryDelaySeconds = 0
): Promise<void> {
  if (!env.CONTENT_BUCKET || !leaseRecord) return;
  const nowMs = Date.now();
  const terminal = status === "succeeded" || status === "no_cover" || status === "access_restricted" || status === "failed";
  const finalRecord: DiscoverMetadataTaskRecord = {
    ...leaseRecord,
    status,
    lease_token: null,
    lease_expires_at_ms: 0,
    next_retry_at_ms: terminal
      ? terminalRetryAt(nowMs)
      : retryDelaySeconds > 0
        ? nowMs + retryDelaySeconds * 1000
        : 0,
    failure_reason: failureReason,
    updated_at: new Date(nowMs).toISOString(),
  };
  const current = await env.CONTENT_BUCKET.get(metadataTaskKey(finalRecord.task_key));
  await writeTaskRecord(env.CONTENT_BUCKET, finalRecord, current);
}

async function patchCatalogItem(
  env: DiscoverMetadataEnv,
  canonicalUrl: string,
  mutate: (item: DiscoverCatalogArticle) => void
): Promise<boolean> {
  const bucket = env.CONTENT_BUCKET;
  if (!bucket) return false;
  for (let attempt = 0; attempt < 4; attempt += 1) {
    const read = await readJsonObject<DiscoverCatalogSnapshot>(bucket, DISCOVER_CATALOG_R2_KEY);
    const snapshot = read.value;
    if (!snapshot || !Array.isArray(snapshot.items)) return false;
    const item = snapshot.items.find((candidate) => candidate.canonical_url === canonicalUrl);
    if (!item) return false;
    mutate(item);
    snapshot.generated_at = new Date().toISOString();
    try {
      const result = await bucket.put(DISCOVER_CATALOG_R2_KEY, JSON.stringify(snapshot), conditionalWriteOptions(read.object));
      if (!writeDidLoseRace(result)) return true;
    } catch {
      // Conditional-write conflict or transient R2 failure; retry with a fresh object/ETag.
    }
  }
  return false;
}

function applyMetadataToItem(item: DiscoverCatalogArticle, metadata: Awaited<ReturnType<typeof fetchOriginMetadata>>): void {
  // Check the current row inside the CAS loop. The feed can finish a Jev
  // assessment while this task is in flight, including a title-only decision.
  if (!item.jev_assessed && !item.jev_evidence_hash) {
    if (metadata.title && metadata.title.length >= Math.min(item.title.length, 12)) {
      item.title = metadata.title;
    }
    if (!item.summary && metadata.description) item.summary = metadata.description.slice(0, 320);
  }
  if ((!item.author_name || item.author_name === item.source_name) && metadata.authors.length > 0) {
    item.author_name = metadata.authors[0];
  }
  if (!item.published_at && metadata.published_at) {
    item.published_at = metadata.published_at;
  }
  if (metadata.language) {
    item.detected_language = metadata.language.split(/[-_]/)[0].toLowerCase() || item.detected_language;
  }
}

interface ResolvedDiscoverCover {
  url: string;
  width: number | null;
  height: number | null;
  aspectRatio: number | null;
}

interface DiscoverCoverResolution {
  cover: ResolvedDiscoverCover | null;
  failureKind: "none" | "no_cover" | "access_restricted" | "transient";
  reason: string | null;
}

async function resolveAndProbeCover(
  metadata: Awaited<ReturnType<typeof fetchOriginMetadata>>
): Promise<DiscoverCoverResolution> {
  const noCover = (reason: string): DiscoverCoverResolution => ({
    cover: null,
    failureKind: "no_cover",
    reason,
  });
  if (!metadata.cover || metadata.cover.kind === "publisher_logo" || metadata.cover.kind === "author_portrait") {
    return noCover("no_editorial_cover_metadata");
  }
  const normalized = normalizeCoverImageUrl(metadata.cover.url);
  if (!normalized) return noCover("unsafe_or_invalid_cover_url");

  // Reachability/content-type verification is mandatory even when OG declares dimensions:
  // publisher metadata often points at expired or hotlink-blocked image URLs.
  const probed = await probeCoverImageDimensions(normalized, { strict: true });
  if (!probed.ok) {
    if (probed.status === 401 || probed.status === 403) {
      return { cover: null, failureKind: "access_restricted", reason: probed.reason || "cover_access_restricted" };
    }
    if (probed.reason === "probe_timeout" || probed.reason === "probe_failed" || (probed.status !== undefined && (probed.status === 429 || probed.status >= 500))) {
      return { cover: null, failureKind: "transient", reason: probed.reason || "cover_probe_failed" };
    }
    return noCover(probed.reason || "cover_unavailable");
  }

  const width = metadata.cover.width ?? probed.width;
  const height = metadata.cover.height ?? probed.height;
  if (isLowResOrRejectedCoverUrl(normalized, width, height)) return noCover("low_resolution_or_rejected_cover");
  return {
    cover: {
      url: normalized,
      width: width ?? null,
      height: height ?? null,
      aspectRatio: width && height ? Number((width / height).toFixed(3)) : null,
    },
    failureKind: "none",
    reason: null,
  };
}

async function processOneMetadataTask(
  env: DiscoverMetadataEnv,
  task: DiscoverMetadataTaskItem,
  runDate: string,
  facts: ReadonlySet<string>,
  settled: ReadonlySet<string>,
  ctx?: ExecutionContext
): Promise<{ outcome: "done" | "retry" | "skipped"; retryDelaySeconds: number; reason: string }> {
  const lease = await acquireTaskLease(env, task, runDate);
  if (!lease.acquired) {
    if (lease.reason === "backoff_active" && lease.record?.next_retry_at_ms) {
      const remainingSeconds = Math.min(43_200, Math.max(30, Math.ceil((lease.record.next_retry_at_ms - Date.now()) / 1000)));
      return { outcome: "retry", retryDelaySeconds: remainingSeconds, reason: lease.reason };
    }
    return { outcome: "skipped", retryDelaySeconds: 0, reason: lease.reason };
  }

  const address = publisherAddress(task.canonical_url, task.feed_trailing_slash);
  const metadata = await fetchOriginMetadata(address, env, ctx, {
    timeoutMs: 4_000,
    maxBytes: 96 * 1024,
    allowUrl: url => !storedArticleUrl(settled, url) && !rssOnly(url, facts) && (!address.startsWith("https:") || url.startsWith("https:")),
  });

  let state: DiscoverMetadataEnrichmentState;
  let failureReason: string | null = null;
  let coverResolution: DiscoverCoverResolution = {
    cover: null,
    failureKind: "transient",
    reason: "metadata_fetch_failed",
  };
  if (metadata.extraction_status === "failed") {
    state = metadata.access_state === "access_restricted" ? "access_restricted" : "retryable_failed";
    failureReason = metadata.failure_reason || "metadata_fetch_failed";
  } else {
    coverResolution = await resolveAndProbeCover(metadata);
    state =
      metadata.access_state === "access_restricted"
        ? "access_restricted"
        : coverResolution.failureKind === "none"
          ? "succeeded"
          : coverResolution.failureKind === "access_restricted"
            ? "access_restricted"
            : coverResolution.failureKind === "transient"
              ? "retryable_failed"
              : "no_cover";
    failureReason = metadata.access_state === "access_restricted"
      ? metadata.failure_reason || coverResolution.reason || "origin_access_restricted"
      : coverResolution.reason;
  }
  const cover = coverResolution.cover;

  const taskAttempts = lease.record?.attempts || 1;
  if (state === "retryable_failed" && taskAttempts >= DISCOVER_METADATA_MAX_ATTEMPTS) {
    state = "failed";
    failureReason = failureReason || "metadata_attempts_exhausted";
  }
  const terminal = state === "succeeded" || state === "no_cover" || state === "access_restricted" || state === "failed";
  const nowIso = new Date().toISOString();
  const nextRetryAt = terminal
    ? new Date(terminalRetryAt(Date.now())).toISOString()
    : new Date(Date.now() + DISCOVER_METADATA_RETRY_DELAYS_SECONDS[Math.min((lease.record?.attempts || 1) - 1, DISCOVER_METADATA_RETRY_DELAYS_SECONDS.length - 1)] * 1000).toISOString();

  const patched = await patchCatalogItem(env, task.canonical_url, (item) => {
    if (metadata.extraction_status !== "failed") {
      applyMetadataToItem(item, metadata);
      item.metadata_completed_at = nowIso;
    }
    if (cover) {
      item.cover_image_url = cover.url;
      item.cover_image_width = cover.width;
      item.cover_image_height = cover.height;
      item.cover_image_aspect_ratio = cover.aspectRatio;
      item.cover_image_probed = true;
    } else if (state === "no_cover" || state === "access_restricted") {
      item.cover_image_probed = true;
    }
    item.metadata_enrichment_state = state;
    item.metadata_enriched_at = nowIso;
    item.metadata_next_retry_at = nextRetryAt;
    item.metadata_failure_reason = failureReason;
  });

  if (!patched && env.CONTENT_BUCKET) {
    state = taskAttempts >= DISCOVER_METADATA_MAX_ATTEMPTS ? "failed" : "retryable_failed";
    failureReason = "catalog_patch_failed";
  }
  await finishTaskRecord(
    env,
    lease.record,
    state,
    failureReason,
    state === "retryable_failed"
      ? DISCOVER_METADATA_RETRY_DELAYS_SECONDS[Math.min((lease.record?.attempts || 1) - 1, DISCOVER_METADATA_RETRY_DELAYS_SECONDS.length - 1)]
      : 0
  );

  if (state === "retryable_failed" || state === "failed") {
    return {
      outcome: "retry",
      retryDelaySeconds: state === "failed"
        ? 0
        : DISCOVER_METADATA_RETRY_DELAYS_SECONDS[Math.min((lease.record?.attempts || 1) - 1, DISCOVER_METADATA_RETRY_DELAYS_SECONDS.length - 1)],
      reason: failureReason || state,
    };
  }
  return { outcome: "done", retryDelaySeconds: 0, reason: failureReason || state };
}

export async function handleDiscoverMetadataEnrichQueue(
  messages: Message<DiscoverMetadataEnrichQueueMessage>[],
  env: DiscoverMetadataEnv,
  ctx?: ExecutionContext
): Promise<void> {
  const facts = await rssOnlyOrigins(env.CONTENT_BUCKET);
  const settled = await storedArticleDigests(env.CONTENT_BUCKET);
  for (const message of messages) {
    const body = message.body;
    if (!body || body.kind !== "discover_metadata_enrich" || !Array.isArray(body.items)) {
      message.ack();
      continue;
    }

    const eligible = body.items.filter(item => !storedArticleUrl(settled, item.canonical_url) && !rssOnly(item.canonical_url, facts));
    if (!eligible.length) {
      message.ack();
      continue;
    }
    let retryDelaySeconds = 0;
    let shouldRetry = false;
    // Items are grouped by publisher host at enqueue time; process them serially so one queue
    // invocation cannot burst a single origin domain. At-least-once duplicates are made safe by
    // deterministic task keys + conditional R2 leases/catalog patches.
    for (const item of eligible) {
      try {
        const result = await processOneMetadataTask(env, item, body.run_date, facts, settled, ctx);
        if (result.outcome === "retry") {
          shouldRetry = true;
          retryDelaySeconds = Math.max(retryDelaySeconds, result.retryDelaySeconds);
        }
      } catch {
        shouldRetry = true;
        retryDelaySeconds = Math.max(retryDelaySeconds, DISCOVER_METADATA_RETRY_DELAYS_SECONDS[0]);
      }
    }

    // Replicate the latest metadata projection into PostgreSQL through the same idempotent queue.
    // This covers asynchronous completions that happen after the daily full-catalog sync.
    await enqueueDiscoverCatalogPgSync(env, {
      sync_key: `metadata:${body.batch_key}:attempt:${message.attempts || 1}`,
      run_date: body.run_date,
      canonical_urls: eligible.map((item) => item.canonical_url),
    });

    if (shouldRetry) {
      // Let the queue transport exhaust max_retries and route genuinely unrecoverable batches to
      // the configured dead-letter queue. Application-level attempt state remains in the task ledger;
      // swallowing the final retry here would hide exactly the jobs operators need to inspect/replay.
      message.retry({ delaySeconds: retryDelaySeconds });
    } else {
      message.ack();
    }
  }
}
