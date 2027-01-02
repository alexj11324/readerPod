import {
  fetchDjangoWithCapacityFallback,
  getDjangoContainerStub,
  isUpstreamTimeoutError,
  selectWorkflowDjangoContainerPool,
} from "./django-container";
import { rssOnly, rssOnlyOrigins } from "./rss-only";
import { directoryFeedKey } from "./article-identity";
import type { DiscoverCatalogArticle, DiscoverCatalogSnapshot, DiscoverSignalType, DiscoverSourceDef } from "./discover";
import {
  DEFAULT_DISCOVER_OPERATING_POLICY,
  parseDiscoverOperatingPolicy,
  type DiscoverOperatingPolicy,
  type OperatingPolicyEnv,
} from "./discover-operating-policy";
import { sha256Hex } from "./r2-cache";
import { streamCatalogSnapshot } from "./r2-catalog-stream";

export const DJANGO_CATALOG_SYNC_TIMEOUT_MS = 300_000;
const DJANGO_SIGNAL_SYNC_TIMEOUT_MS = 6_000;
// Directory projection runs in background jobs and may include a container cold start.
const DJANGO_DIRECTORY_TIMEOUT_MS = 45_000;
const TRANSIENT_CATALOG_GET_RETRY_DELAY_MS = 100;
export const DJANGO_SYNC_BATCH_SIZE = 50;
export const DJANGO_SYNC_MAX_CHUNKS_PER_INVOCATION = 16;
const DJANGO_SYNC_PROGRESS_FLUSH_EVERY_CHUNKS = 4;

export interface DiscoverCatalogPgSyncEnv extends OperatingPolicyEnv {
  READERPOD_ENVIRONMENT?: string;
  CONTENT_BUCKET?: R2Bucket;
  IMPORT_QUEUE?: Queue<unknown>;
  DJANGO_BACKEND?: DurableObjectNamespace<unknown>;
  BACKEND_ORIGIN?: string;
  WORKER_SHARED_SECRET?: string;
  INTERNAL_WORKER_SECRET?: string;
}

export interface DiscoverCatalogPgSyncQueueMessage {
  kind: "discover_catalog_pg_sync";
  sync_key: string;
  run_date: string;
  queued_at: string;
  canonical_urls?: string[];
  items_fingerprint?: string;
  run?: Record<string, unknown>;
}


function catalogSyncOutboxKey(syncKey: string): string {
  return `discover/pg_sync_outbox/${encodeURIComponent(syncKey)}.json`;
}

function catalogSyncSuccessKey(syncKey: string): string {
  return `discover/pg_sync_success/${encodeURIComponent(syncKey)}.json`;
}

function catalogSyncProgressKey(syncKey: string): string {
  return `discover/pg_sync_progress/${encodeURIComponent(syncKey)}.json`;
}

function catalogSyncLeaseKey(syncKey: string): string {
  return `discover/pg_sync_lease/${encodeURIComponent(syncKey)}.json`;
}

function catalogSyncOutboxMetaKey(syncKey: string): string {
  return `discover/pg_sync_outbox_meta/${encodeURIComponent(syncKey)}.json`;
}

interface DiscoverCatalogSyncOutboxMeta {
  kind: "discover_catalog_pg_sync_outbox_meta";
  sync_key: string;
  queue_publish_state?: "pending" | "sent";
  last_enqueued_at?: string;
}

function syncKeyFromOutboxKey(objectKey: string): string | null {
  const prefix = "discover/pg_sync_outbox/";
  const suffix = ".json";
  if (!objectKey.startsWith(prefix) || !objectKey.endsWith(suffix)) return null;
  try {
    return decodeURIComponent(objectKey.slice(prefix.length, -suffix.length));
  } catch {
    return null;
  }
}

interface DiscoverCatalogSyncOutboxRecord extends DiscoverCatalogPgSyncQueueMessage {
  captured_items?: DiscoverCatalogArticle[];
  queue_publish_state?: "pending" | "sent";
  last_enqueued_at?: string;
}

const CATALOG_SYNC_OUTBOX_REPUBLISH_AFTER_MS = 30 * 60 * 1000;
const CATALOG_SYNC_LEASE_TTL_MS = 15 * 60 * 1000;

function catalogSyncRetryDelaySeconds(attempts: number | undefined): number {
  const exponent = Math.max(0, (attempts || 1) - 1);
  return Math.min(300, 60 * 2 ** exponent);
}

interface DiscoverCatalogSyncSuccessRecord {
  kind: "discover_catalog_pg_sync_success";
  sync_key: string;
  run_date: string;
  item_count: number;
  items_fingerprint?: string;
  run_generated_at?: string;
  run_completion_time_source?: string;
  run_item_identity_fingerprint?: string;
  source_capture_digest?: string;
  synced_at: string;
}

interface DiscoverCatalogSyncProgressRecord {
  kind: "discover_catalog_pg_sync_progress";
  sync_key: string;
  items_fingerprint: string;
  /** Order-sensitive digest of `items.map(i => i.canonical_url)` required to apply `completed_offset`. */
  items_order_fingerprint?: string;
  /** Compact cursor offset into the deterministic point-in-time item list (O(1) R2 checkpoint). */
  completed_offset?: number;
  /** Legacy URL list retained for backward compatibility when reading older or non-prefix progress records. */
  completed_canonical_urls?: string[];
  run_replicated?: boolean;
  run_fingerprint?: string;
  source_capture_superseded?: string;
  updated_at: string;
}

async function captureCatalogItemsForOutbox(
  env: DiscoverCatalogPgSyncEnv,
  canonicalUrls?: string[]
): Promise<DiscoverCatalogArticle[]> {
  if (!env.CONTENT_BUCKET) return [];
  const object = await env.CONTENT_BUCKET.get("discover/catalog_v1.json");
  if (!object) return [];
  if (canonicalUrls && canonicalUrls.length > 0 && typeof (object as { body?: { getReader?: unknown } }).body?.getReader === "function") {
    const wanted = new Set(canonicalUrls);
    const matched: DiscoverCatalogArticle[] = [];
    await streamCatalogSnapshot<DiscoverCatalogArticle>(object, {
      onItem: (item) => {
        if (item && typeof item.canonical_url === "string" && wanted.has(item.canonical_url)) {
          matched.push(item);
        }
      },
    });
    return matched;
  }
  const snapshot = (await object.json()) as DiscoverCatalogSnapshot;
  const items = Array.isArray(snapshot.items) ? snapshot.items : [];
  if (!canonicalUrls || canonicalUrls.length === 0) return items;
  const wanted = new Set(canonicalUrls);
  return items.filter((item) => wanted.has(item.canonical_url));
}

interface DiscoverCatalogSyncLeaseRecord {
  kind: "discover_catalog_pg_sync_lease";
  sync_key: string;
  owner: string;
  acquired_at: string;
  expires_at: string;
}

function catalogSyncLeaseWriteOptions(object: R2ObjectBody | null): R2PutOptions {
  const etag = object?.etag || object?.httpEtag?.replace(/^W\//, "");
  return {
    httpMetadata: { contentType: "application/json; charset=utf-8" },
    onlyIf: etag ? { etagMatches: etag } : object ? undefined : new Headers({ "if-none-match": "*" }),
  };
}

async function acquireCatalogSyncLease(env: DiscoverCatalogPgSyncEnv, syncKey: string): Promise<string | null> {
  if (!env.CONTENT_BUCKET) return "no-r2-lease";
  const key = catalogSyncLeaseKey(syncKey);
  for (let attempt = 0; attempt < 2; attempt += 1) {
    const object = await env.CONTENT_BUCKET.get(key);
    if (object) {
      const existing = (await object.json().catch(() => null)) as Partial<DiscoverCatalogSyncLeaseRecord> | null;
      const expiresAtMs = Date.parse(existing?.expires_at || "");
      if (Number.isFinite(expiresAtMs) && expiresAtMs > Date.now()) return null;
    }
    const now = new Date();
    const lease: DiscoverCatalogSyncLeaseRecord = {
      kind: "discover_catalog_pg_sync_lease",
      sync_key: syncKey,
      owner: crypto.randomUUID(),
      acquired_at: now.toISOString(),
      expires_at: new Date(now.getTime() + CATALOG_SYNC_LEASE_TTL_MS).toISOString(),
    };
    const written = await env.CONTENT_BUCKET.put(key, JSON.stringify(lease), catalogSyncLeaseWriteOptions(object));
    if (written) return lease.owner;
  }
  return null;
}

async function releaseCatalogSyncLease(
  env: DiscoverCatalogPgSyncEnv,
  syncKey: string,
  owner: string
): Promise<void> {
  if (!env.CONTENT_BUCKET || owner === "no-r2-lease") return;
  const key = catalogSyncLeaseKey(syncKey);
  const object = await env.CONTENT_BUCKET.get(key);
  if (!object) return;
  const existing = (await object.json().catch(() => null)) as Partial<DiscoverCatalogSyncLeaseRecord> | null;
  if (existing?.owner !== owner) return;
  await env.CONTENT_BUCKET.put(
    key,
    JSON.stringify({
      ...existing,
      expires_at: new Date().toISOString(),
    }),
    catalogSyncLeaseWriteOptions(object)
  );
}

async function readCatalogSyncOutboxRecord(
  env: DiscoverCatalogPgSyncEnv,
  syncKey: string
): Promise<DiscoverCatalogSyncOutboxRecord | null> {
  if (!env.CONTENT_BUCKET) return null;
  // Transient R2/read/parse failures must propagate to the queue retry path. Treating them as a
  // missing record would let the consumer delete the only durable copy of rotated-out articles.
  const object = await env.CONTENT_BUCKET.get(catalogSyncOutboxKey(syncKey));
  if (!object) return null;
  const parsed = (await object.json()) as DiscoverCatalogSyncOutboxRecord;
  return parsed && parsed.kind === "discover_catalog_pg_sync" ? parsed : null;
}

function catalogSyncOutboxDueForRepublish(
  payload: Pick<DiscoverCatalogSyncOutboxRecord, "queue_publish_state" | "last_enqueued_at">,
  nowMs = Date.now(),
): boolean {
  if (payload.queue_publish_state !== "sent") return true;
  const lastEnqueuedAt = Date.parse(payload.last_enqueued_at || "");
  return !Number.isFinite(lastEnqueuedAt) || nowMs - lastEnqueuedAt >= CATALOG_SYNC_OUTBOX_REPUBLISH_AFTER_MS;
}

async function readCatalogSyncOutboxMeta(
  env: DiscoverCatalogPgSyncEnv,
  syncKey: string,
): Promise<DiscoverCatalogSyncOutboxMeta | null> {
  if (!env.CONTENT_BUCKET) return null;
  const obj = await env.CONTENT_BUCKET.get(catalogSyncOutboxMetaKey(syncKey)).catch(() => null);
  if (!obj) return null;
  const parsed = (await obj.json().catch(() => null)) as DiscoverCatalogSyncOutboxMeta | null;
  return parsed && parsed.kind === "discover_catalog_pg_sync_outbox_meta" && parsed.sync_key === syncKey
    ? parsed
    : null;
}

const MAX_INLINE_OUTBOX_REWRITE_BYTES = 512 * 1024;
export const MAX_CATALOG_SYNC_QUEUE_MESSAGE_BYTES = 96 * 1024;

function utf8JsonByteLength(value: unknown): number {
  return new TextEncoder().encode(JSON.stringify(value)).byteLength;
}

/**
 * Keeps queue payloads well beneath Cloudflare Queues' 128 KB limit.
 * Authoritative `run` metadata (including >200 KB `source_capture.publishers`) is persisted in
 * `discover/pg_sync_outbox/<syncKey>.json`, so queue pointers only need compact identity/digest
 * fields when oversized.
 */
export function compactCatalogSyncQueueMessage(
  rawMessage: DiscoverCatalogPgSyncQueueMessage | DiscoverCatalogSyncOutboxRecord
): DiscoverCatalogPgSyncQueueMessage {
  const {
    captured_items: _capturedItems,
    queue_publish_state: _queuePublishState,
    last_enqueued_at: _lastEnqueuedAt,
    ...base
  } = rawMessage as DiscoverCatalogSyncOutboxRecord;
  const candidate: DiscoverCatalogPgSyncQueueMessage = base;

  if (utf8JsonByteLength(candidate) <= MAX_CATALOG_SYNC_QUEUE_MESSAGE_BYTES) {
    return candidate;
  }

  const run = candidate.run;
  if (run && typeof run === "object") {
    const compactRun: Record<string, unknown> = { ...run };
    if (compactRun.source_capture && typeof compactRun.source_capture === "object") {
      const sc = compactRun.source_capture as Record<string, unknown>;
      compactRun.source_capture = {
        ...(typeof sc.completion === "string" ? { completion: sc.completion } : {}),
        ...(typeof sc.outbox_fingerprint === "string" ? { outbox_fingerprint: sc.outbox_fingerprint } : {}),
      };
    }
    const stepA: DiscoverCatalogPgSyncQueueMessage = { ...candidate, run: compactRun };
    if (utf8JsonByteLength(stepA) <= MAX_CATALOG_SYNC_QUEUE_MESSAGE_BYTES) {
      return stepA;
    }

    delete compactRun.skipped_inactive_source_slugs;
    delete compactRun.failed_source_slugs;
    const stepB: DiscoverCatalogPgSyncQueueMessage = { ...candidate, run: compactRun };
    if (utf8JsonByteLength(stepB) <= MAX_CATALOG_SYNC_QUEUE_MESSAGE_BYTES) {
      return stepB;
    }

    const minimalRun: Record<string, unknown> = {};
    for (const key of [
      "generated_at",
      "completion_time_source",
      "item_identity_fingerprint",
      "source_capture_digest",
      "source_capture",
    ]) {
      if (compactRun[key] !== undefined) minimalRun[key] = compactRun[key];
    }
    return { ...candidate, run: minimalRun };
  }

  return candidate;
}

async function markCatalogSyncOutboxSent(
  env: DiscoverCatalogPgSyncEnv,
  syncKey: string,
  options?: { updateInlineIfSmall?: boolean },
): Promise<void> {
  if (!env.CONTENT_BUCKET) return;
  const nowIso = new Date().toISOString();
  const meta: DiscoverCatalogSyncOutboxMeta = {
    kind: "discover_catalog_pg_sync_outbox_meta",
    sync_key: syncKey,
    queue_publish_state: "sent",
    last_enqueued_at: nowIso,
  };
  await env.CONTENT_BUCKET.put(catalogSyncOutboxMetaKey(syncKey), JSON.stringify(meta));
  if (!options?.updateInlineIfSmall) return;
  const headObj = typeof env.CONTENT_BUCKET.head === "function"
    ? await env.CONTENT_BUCKET.head(catalogSyncOutboxKey(syncKey)).catch(() => null)
    : null;
  if (headObj && typeof headObj.size === "number" && headObj.size > MAX_INLINE_OUTBOX_REWRITE_BYTES) return;
  const record = await readCatalogSyncOutboxRecord(env, syncKey);
  if (!record) return;
  await env.CONTENT_BUCKET.put(
    catalogSyncOutboxKey(syncKey),
    JSON.stringify({
      ...record,
      queue_publish_state: "sent",
      last_enqueued_at: nowIso,
    })
  );
}

export async function readCatalogSyncSuccessRecord(
  env: DiscoverCatalogPgSyncEnv,
  syncKey: string
): Promise<DiscoverCatalogSyncSuccessRecord | null> {
  if (!env.CONTENT_BUCKET) return null;
  const object = await env.CONTENT_BUCKET.get(catalogSyncSuccessKey(syncKey));
  if (!object) return null;
  const parsed = (await object.json()) as DiscoverCatalogSyncSuccessRecord;
  return parsed && parsed.kind === "discover_catalog_pg_sync_success" && parsed.sync_key === syncKey ? parsed : null;
}

export async function exactEmptySourceCaptureRecorded(
  env: DiscoverCatalogPgSyncEnv,
  receipt: { runDate: string; syncKey: string; outboxFingerprint: string; settlementDigest: string },
  completedAt: string,
) {
  const { runDate, syncKey, outboxFingerprint, settlementDigest } = receipt;
  const pending = await readCatalogSyncOutboxRecord(env, syncKey);
  const sourceCapture = pending?.run?.source_capture as { completion?: string; outbox_fingerprint?: string } | undefined;
  if (pending?.sync_key === syncKey && pending.run_date === runDate &&
      pending.items_fingerprint === outboxFingerprint && pending.captured_items?.length === 0 &&
      sourceCapture?.completion === "verified_empty" && sourceCapture.outbox_fingerprint === outboxFingerprint &&
      pending.run?.source_capture_digest === settlementDigest && catalogRunGeneratedAt(pending.run) === completedAt) return true;
  const final = await readCatalogSyncSuccessRecord(env, syncKey);
  return final?.run_date === runDate && final.item_count === 0 && final.items_fingerprint === outboxFingerprint &&
    final.source_capture_digest === settlementDigest && final.run_generated_at === completedAt;
}

async function readCatalogSyncProgressRecord(
  env: DiscoverCatalogPgSyncEnv,
  syncKey: string
): Promise<DiscoverCatalogSyncProgressRecord | null> {
  if (!env.CONTENT_BUCKET) return null;
  const object = await env.CONTENT_BUCKET.get(catalogSyncProgressKey(syncKey));
  if (!object) return null;
  const parsed = (await object.json()) as DiscoverCatalogSyncProgressRecord;
  return parsed && parsed.kind === "discover_catalog_pg_sync_progress" && parsed.sync_key === syncKey ? parsed : null;
}

function exactSupersededSourceCapture(
  payload: DiscoverCatalogPgSyncQueueMessage, progress: DiscoverCatalogSyncProgressRecord | null,
) {
  const digest = payload.run?.source_capture_digest;
  return Boolean(payload.run?.source_capture && typeof digest === "string" && /^[a-f0-9]{64}$/.test(digest) &&
    payload.sync_key === "full:" + payload.run_date && payload.items_fingerprint &&
    progress?.items_fingerprint === payload.items_fingerprint && progress.source_capture_superseded === digest);
}

async function writeCatalogSyncProgressRecord(
  env: DiscoverCatalogPgSyncEnv,
  record: DiscoverCatalogSyncProgressRecord
): Promise<void> {
  if (!env.CONTENT_BUCKET) return;
  await env.CONTENT_BUCKET.put(catalogSyncProgressKey(record.sync_key), JSON.stringify(record));
}

export async function catalogItemsFingerprint(items: readonly DiscoverCatalogArticle[]): Promise<string> {
  const ordered = items
    .map((item, idx) => ({ url: String(item.canonical_url || ""), idx }))
    .sort((left, right) => left.url.localeCompare(right.url));
  const jsonParts: string[] = ["["];
  for (let i = 0; i < ordered.length; i += 1) {
    if (i > 0) jsonParts.push(",");
    jsonParts.push(JSON.stringify(itemPayload(items[ordered[i].idx])));
  }
  jsonParts.push("]");
  const bytes = await new Blob(jsonParts).arrayBuffer();
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

export async function catalogItemOrderFingerprint(items: readonly DiscoverCatalogArticle[]): Promise<string> {
  return sha256Hex(JSON.stringify(items.map((item) => String(item.canonical_url || ""))));
}

export async function catalogItemIdentityFingerprint(items: readonly DiscoverCatalogArticle[]): Promise<string> {
  const identities = items
    .map((item) => String(item.canonical_url || ""))
    .filter(Boolean)
    .sort();
  return sha256Hex(JSON.stringify(identities));
}

function stableJsonValue(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(stableJsonValue);
  if (value && typeof value === "object") {
    return Object.fromEntries(
      Object.entries(value as Record<string, unknown>)
        .sort(([left], [right]) => left.localeCompare(right))
        .map(([key, entry]) => [key, stableJsonValue(entry)])
    );
  }
  return value;
}

export async function catalogRunFingerprint(run: Record<string, unknown> | null | undefined): Promise<string | null> {
  return run ? sha256Hex(JSON.stringify(stableJsonValue(run))) : null;
}

function catalogRunGeneratedAt(run: Record<string, unknown> | null | undefined): string | null {
  const value = run?.generated_at;
  return typeof value === "string" && value ? value : null;
}

async function readDailyRunCompletedAt(
  env: DiscoverCatalogPgSyncEnv,
  runDate: string
): Promise<string | null> {
  if (!env.CONTENT_BUCKET || !/^\d{4}-\d{2}-\d{2}$/.test(runDate)) return null;
  const object = await env.CONTENT_BUCKET.get(`discover/daily-run/v1/${runDate}.json`);
  if (!object) return null;
  const parsed = (await object.json()) as { completed_at?: unknown };
  return typeof parsed.completed_at === "string" && parsed.completed_at ? parsed.completed_at : null;
}

function catalogRunCompletionTimeSource(run: Record<string, unknown> | null | undefined): string | null {
  const value = run?.completion_time_source;
  return typeof value === "string" && value ? value : null;
}

function completionTimeSourceRank(source: string | null | undefined): number {
  return source === "run_completed_at" || source === "daily_run_marker" ? 1 : 0;
}

function catalogRunItemIdentityFingerprint(run: Record<string, unknown> | null | undefined): string | null {
  const value = run?.item_identity_fingerprint;
  return typeof value === "string" && value ? value : null;
}

function withCatalogRunItemIdentityFingerprint(
  run: Record<string, unknown> | null | undefined,
  itemIdentityFingerprint: string
): Record<string, unknown> | null | undefined {
  if (!run || !itemIdentityFingerprint || catalogRunItemIdentityFingerprint(run)) return run;
  return { ...run, item_identity_fingerprint: itemIdentityFingerprint };
}

function isCatalogRunCovered(
  successRecord: DiscoverCatalogSyncSuccessRecord,
  run: Record<string, unknown> | null | undefined
): boolean {
  if (run?.source_capture &&
      (typeof run.source_capture_digest !== "string" || successRecord.source_capture_digest !== run.source_capture_digest)) {
    return false;
  }
  const runGeneratedAt = catalogRunGeneratedAt(run);
  if (!runGeneratedAt) return true;
  const incomingMs = Date.parse(runGeneratedAt);
  if (!Number.isFinite(incomingMs)) return false;
  const syncedMs = Date.parse(successRecord.run_generated_at || "");
  const sameProjection = Boolean(
    catalogRunItemIdentityFingerprint(run) &&
    successRecord.run_item_identity_fingerprint &&
    catalogRunItemIdentityFingerprint(run) === successRecord.run_item_identity_fingerprint
  );
  if (sameProjection) {
    const incomingRank = completionTimeSourceRank(catalogRunCompletionTimeSource(run));
    const syncedRank = completionTimeSourceRank(successRecord.run_completion_time_source);
    if (incomingRank > syncedRank) return false;
    if (incomingRank < syncedRank) return true;
  }
  return Number.isFinite(syncedMs) && syncedMs >= incomingMs;
}

function isCompletedCatalogSyncRedelivery(
  message: DiscoverCatalogPgSyncQueueMessage,
  successRecord: DiscoverCatalogSyncSuccessRecord | null
): boolean {
  if (!successRecord || (message.run?.source_capture && !isCatalogRunCovered(successRecord, message.run))) return false;
  if (message.items_fingerprint && successRecord.items_fingerprint) {
    if (message.items_fingerprint !== successRecord.items_fingerprint) return false;
    return isCatalogRunCovered(successRecord, message.run);
  }
  const queuedAtMs = Date.parse(message.queued_at || "");
  const syncedAtMs = Date.parse(successRecord.synced_at || "");
  return Number.isFinite(queuedAtMs) && Number.isFinite(syncedAtMs) && queuedAtMs <= syncedAtMs;
}

export interface DiscoverUserSignalQueueMessage {
  kind: "discover_user_signal";
  queued_at: string;
  api_user_id: string;
  item_url: string;
  signal: DiscoverSignalType;
  timestamp?: string;
  section?: string;
  topics?: string[];
  source_domain?: string;
}

function backendConfigured(env: DiscoverCatalogPgSyncEnv): boolean {
  return Boolean(env.DJANGO_BACKEND || (env.BACKEND_ORIGIN || "").trim());
}

type DiscoverCatalogPgSyncInput = Omit<DiscoverCatalogPgSyncQueueMessage, "kind" | "queued_at">;

function buildCatalogSyncPayload(message: DiscoverCatalogPgSyncInput): DiscoverCatalogPgSyncQueueMessage {
  return {
    kind: "discover_catalog_pg_sync",
    queued_at: new Date().toISOString(),
    ...message,
  };
}

export function isDiscoverCatalogPgSyncConfigured(env: DiscoverCatalogPgSyncEnv): boolean {
  return Boolean(env.IMPORT_QUEUE && env.CONTENT_BUCKET && backendConfigured(env));
}

async function writeCatalogSyncOutbox(
  env: DiscoverCatalogPgSyncEnv,
  payload: DiscoverCatalogPgSyncQueueMessage,
  capturedItems?: DiscoverCatalogArticle[]
): Promise<boolean> {
  if (!env.CONTENT_BUCKET) return false;
  const outboxKey = catalogSyncOutboxKey(payload.sync_key);
  // R2 is the durable outbox for the authoritative PostgreSQL projection. Never send the queue
  // message unless the point-in-time item projection is durably written first: a worker crash or a
  // rotated serving snapshot must not leave PostgreSQL without a recoverable copy.
  try {
    const pointInTimeItems = capturedItems ?? (await captureCatalogItemsForOutbox(env, payload.canonical_urls));
    payload.items_fingerprint = await catalogItemsFingerprint(pointInTimeItems);
    payload.run = withCatalogRunItemIdentityFingerprint(payload.run, await catalogItemIdentityFingerprint(pointInTimeItems)) || undefined;
    if (payload.run && payload.sync_key === "full:" + payload.run_date && payload.run.source_capture &&
        typeof payload.run.source_capture === "object") {
      payload.run.source_capture = { ...payload.run.source_capture, outbox_fingerprint: payload.items_fingerprint };
      payload.run.source_capture_digest = await sha256Hex(JSON.stringify(stableJsonValue([payload.run_date, payload.run.source_capture])));
    }
    const outboxRecord: DiscoverCatalogSyncOutboxRecord = {
      ...payload,
      captured_items: pointInTimeItems,
    };
    await env.CONTENT_BUCKET.put(outboxKey, JSON.stringify(outboxRecord));
    if (typeof env.CONTENT_BUCKET.delete === "function") {
      await env.CONTENT_BUCKET.delete(catalogSyncOutboxMetaKey(payload.sync_key)).catch(() => undefined);
    }
    return true;
  } catch {
    return false;
  }
}

export async function prepareDiscoverCatalogPgSyncOutbox(
  env: DiscoverCatalogPgSyncEnv,
  message: DiscoverCatalogPgSyncInput,
  capturedItems?: DiscoverCatalogArticle[]
): Promise<DiscoverCatalogPgSyncQueueMessage | null> {
  if (!isDiscoverCatalogPgSyncConfigured(env)) return null;
  const payload = buildCatalogSyncPayload(message);
  return (await writeCatalogSyncOutbox(env, payload, capturedItems)) ? payload : null;
}

export async function enqueueDiscoverCatalogPgSync(
  env: DiscoverCatalogPgSyncEnv,
  message: DiscoverCatalogPgSyncInput,
  options: { capturedItems?: DiscoverCatalogArticle[]; preparedPayload?: DiscoverCatalogPgSyncQueueMessage } = {}
): Promise<boolean> {
  const queue = env.IMPORT_QUEUE;
  if (!queue || !isDiscoverCatalogPgSyncConfigured(env)) return false;
  const payload = options.preparedPayload ?? buildCatalogSyncPayload(message);
  if (!options.preparedPayload && !(await writeCatalogSyncOutbox(env, payload, options.capturedItems))) {
    return false;
  }
  try {
    await queue.send(compactCatalogSyncQueueMessage(payload));
    await markCatalogSyncOutboxSent(env, payload.sync_key, { updateInlineIfSmall: true }).catch(() => undefined);
    return true;
  } catch (error) {
    console.error("discover_catalog_pg_sync_enqueue_failed", payload.sync_key, error instanceof Error ? error.message : String(error));
    return false;
  }
}

export async function drainDiscoverCatalogPgSyncOutbox(env: DiscoverCatalogPgSyncEnv): Promise<number> {
  if (!env.CONTENT_BUCKET || !env.IMPORT_QUEUE || !backendConfigured(env)) return 0;
  let drained = 0;
  let cursor: string | undefined;
  do {
    const page = await env.CONTENT_BUCKET.list({
      prefix: "discover/pg_sync_outbox/",
      limit: 100,
      cursor,
    });
    for (const object of page.objects) {
      try {
        const inferredSyncKey = syncKeyFromOutboxKey(object.key);
        if (inferredSyncKey) {
          const meta = await readCatalogSyncOutboxMeta(env, inferredSyncKey);
          if (meta && !catalogSyncOutboxDueForRepublish(meta)) continue;
        }
        const stored = await env.CONTENT_BUCKET.get(object.key);
        if (!stored) continue;
        const payload = (await stored.json()) as DiscoverCatalogSyncOutboxRecord;
        if (payload.kind !== "discover_catalog_pg_sync" || !payload.sync_key || !payload.run_date) {
          await env.CONTENT_BUCKET.delete(object.key).catch(() => undefined);
          continue;
        }
        if (!catalogSyncOutboxDueForRepublish(payload)) {
          await env.CONTENT_BUCKET.put(
            catalogSyncOutboxMetaKey(payload.sync_key),
            JSON.stringify({
              kind: "discover_catalog_pg_sync_outbox_meta",
              sync_key: payload.sync_key,
              queue_publish_state: "sent",
              last_enqueued_at: payload.last_enqueued_at,
            } satisfies DiscoverCatalogSyncOutboxMeta)
          ).catch(() => undefined);
          continue;
        }
        if (payload.run?.source_capture &&
            exactSupersededSourceCapture(payload, await readCatalogSyncProgressRecord(env, payload.sync_key))) continue;
        const queueMessage = compactCatalogSyncQueueMessage(payload);
        await env.IMPORT_QUEUE.send(queueMessage);
        drained += 1;
        await markCatalogSyncOutboxSent(env, payload.sync_key).catch(() => undefined);
      } catch (error) {
        // Leave the object in place for the next drain; poison/transport failures must not be acked away.
        console.error("discover_catalog_pg_sync_drain_failed", object.key, error instanceof Error ? error.message : String(error));
      }
    }
    cursor = page.truncated ? page.cursor : undefined;
  } while (cursor);
  return drained;
}

async function writeCatalogSyncSuccess(
  env: DiscoverCatalogPgSyncEnv,
  message: DiscoverCatalogPgSyncQueueMessage,
  itemCount: number,
  itemsFingerprint: string,
  run: Record<string, unknown> | null | undefined
): Promise<void> {
  if (!env.CONTENT_BUCKET) return;
  const record: DiscoverCatalogSyncSuccessRecord = {
    kind: "discover_catalog_pg_sync_success",
    sync_key: message.sync_key,
    run_date: message.run_date,
    item_count: itemCount,
    items_fingerprint: itemsFingerprint,
    run_generated_at: catalogRunGeneratedAt(run) || undefined,
    run_completion_time_source: catalogRunCompletionTimeSource(run) || undefined,
    run_item_identity_fingerprint: catalogRunItemIdentityFingerprint(run) || undefined,
    source_capture_digest: typeof run?.source_capture_digest === "string" ? run.source_capture_digest : undefined,
    synced_at: new Date().toISOString(),
  };
  await env.CONTENT_BUCKET.put(catalogSyncSuccessKey(message.sync_key), JSON.stringify(record));
}

export type DiscoverCatalogPgSyncReconcileStatus =
  | "disabled"
  | "missing_snapshot"
  | "already_synced"
  | "outbox_pending"
  | "superseded_held"
  | "queued"
  | "outbox_write_failed";

export async function reconcileDiscoverCatalogPgSync(
  env: DiscoverCatalogPgSyncEnv
): Promise<DiscoverCatalogPgSyncReconcileStatus> {
  if (!isDiscoverCatalogPgSyncConfigured(env) || !env.CONTENT_BUCKET) return "disabled";
  await drainDiscoverCatalogPgSyncOutbox(env);
  const object = await env.CONTENT_BUCKET.get("discover/catalog_v1.json");
  if (!object) return "missing_snapshot";
  const snapshot = (await object.json()) as DiscoverCatalogSnapshot;
  const items = Array.isArray(snapshot.items) ? snapshot.items : [];
  const runDate = (snapshot.daily_run_date || snapshot.generated_at || "").slice(0, 10);
  if (items.length === 0 || !/^\d{4}-\d{2}-\d{2}$/.test(runDate)) return "missing_snapshot";

  const syncKey = `full:${runDate}`;
  const run = withCatalogRunItemIdentityFingerprint(
    discoverCatalogRunPayload(snapshot, await readDailyRunCompletedAt(env, runDate)),
    await catalogItemIdentityFingerprint(items)
  ) as Record<string, unknown>;
  const pending = await readCatalogSyncOutboxRecord(env, syncKey);
  if (pending?.run?.source_capture &&
      exactSupersededSourceCapture(pending, await readCatalogSyncProgressRecord(env, syncKey))) return "superseded_held";
  const successRecord = await readCatalogSyncSuccessRecord(env, syncKey);
  if (successRecord && isCatalogRunCovered(successRecord, run)) {
    return "already_synced";
  }
  if (pending) return "outbox_pending";

  const sent = await enqueueDiscoverCatalogPgSync(
    env,
    {
      sync_key: syncKey,
      run_date: runDate,
      run,
    },
    { capturedItems: items }
  );
  if (sent) return "queued";
  return (await env.CONTENT_BUCKET.get(catalogSyncOutboxKey(syncKey))) ? "outbox_pending" : "outbox_write_failed";
}


export async function enqueueDiscoverUserSignal(
  env: DiscoverCatalogPgSyncEnv,
  message: Omit<DiscoverUserSignalQueueMessage, "kind" | "queued_at">
): Promise<boolean> {
  if (!env.IMPORT_QUEUE || !backendConfigured(env)) return false;
  try {
    await env.IMPORT_QUEUE.send({
      kind: "discover_user_signal",
      queued_at: new Date().toISOString(),
      ...message,
    } satisfies DiscoverUserSignalQueueMessage);
    return true;
  } catch {
    return false;
  }
}

export function resolveDiscoverSourceCategory(
  source: Pick<DiscoverSourceDef, "domain" | "feedUrl" | "sourceCategory" | "kind" | "isLinkAggregator">,
  facts?: ReadonlySet<string>,
): string {
  if (rssOnly(source.domain, facts) || rssOnly(source.feedUrl, facts)) return "substack";
  if (source.sourceCategory) return source.sourceCategory;
  if (source.kind === "publisher" && !source.isLinkAggregator) return "traditional_media";
  return "independent_blog";
}

function sourcePayload(source: DiscoverSourceDef, facts: ReadonlySet<string>): Record<string, unknown> {
  return {
    slug: source.slug,
    name: source.name,
    domain: source.domain,
    feed_url: source.feedUrl,
    adapter: source.adapter || "rss",
    source_category: resolveDiscoverSourceCategory(source, facts),
    topics: source.topics || [],
    daily_candidate_budget: source.dailyCandidateBudget || 35,
  };
}

export function discoverCatalogRunPayload(
  snapshot: DiscoverCatalogSnapshot,
  legacyRunCompletedAt?: string | null
): Record<string, unknown> {
  const failedSources = Array.isArray(snapshot.failed_sources) ? snapshot.failed_sources : [];
  const skippedInactiveSources = Array.isArray(snapshot.skipped_inactive_sources) ? snapshot.skipped_inactive_sources : [];
  const completionTimeSource = snapshot.run_completed_at
    ? "run_completed_at"
    : legacyRunCompletedAt
      ? "daily_run_marker"
      : "legacy_snapshot_generated_at";
  return {
    generated_at: snapshot.run_completed_at || legacyRunCompletedAt || snapshot.generated_at,
    completion_time_source: completionTimeSource,
    source_count: snapshot.source_count || 0,
    synced_sources: snapshot.synced_sources || 0,
    skipped_inactive_sources: skippedInactiveSources.length,
    skipped_inactive_source_slugs: skippedInactiveSources,
    failed_sources: failedSources.length,
    failed_source_slugs: failedSources,
    item_count: snapshot.item_count || (Array.isArray(snapshot.items) ? snapshot.items.length : 0),
    daily_candidate_count: snapshot.daily_candidate_count || 0,
    xworkmind_item_count: snapshot.xworkmind_item_count || 0,
    podcast_item_count: snapshot.podcast_item_count || 0,
    jev_route_mode: snapshot.jev_route_mode || null,
    jev_enriched_count: snapshot.jev_enriched_count || 0,
    jev_total_assessed_count: snapshot.jev_total_assessed_count || 0,
    jev_batch_request_count: snapshot.jev_batch_request_count || 0,
    jev_input_tokens: snapshot.jev_input_tokens || 0,
    jev_output_tokens: snapshot.jev_output_tokens || 0,
    jev_estimated_cost_usd: snapshot.jev_estimated_cost_usd || 0,
    jev_last_error: snapshot.jev_last_error || null,
    zero_background_ai: {
      translation_calls: 0,
      summary_calls: 0,
      tts_calls: 0,
      stt_calls: 0,
      embedding_calls: 0,
      google_ranking_calls: 0,
      paid_search_calls: 0,
      paid_x_api_calls: 0,
    },
  };
}

export function itemPayload(item: DiscoverCatalogArticle): Record<string, unknown> {
  return {
    canonical_url: item.canonical_url,
    ...(item.manual_feed_url ? { manual_feed_url: item.manual_feed_url } : {}),
    title: item.title,
    summary: item.summary || "",
    author_name: item.author_name || "",
    source_slug: item.source_slug,
    source_name: item.source_name,
    source_domain: item.source_domain,
    cover_image_url: item.cover_image_url || null,
    detected_language: item.detected_language || "en",
    topics: item.topics || [],
    reading_time_minutes: item.reading_time_minutes ?? 0,
    word_count: item.word_count ?? 0,
    published_at: item.published_at || null,
    curation_at: item.curation_at || null,
    discovered_at: item.discovered_at || null,
    content_kind: item.content_kind || "article",
    external_guid: item.external_guid || null,
    audio_enclosure_url: item.audio_enclosure_url || "",
    duration_seconds: item.duration_seconds ?? null,
    metadata_enrichment_state: item.metadata_enrichment_state || null,
    metadata_enriched_at: item.metadata_enriched_at || null,
    metadata_completed_at: item.metadata_completed_at || null,
    metadata_failure_reason: item.metadata_failure_reason || null,
    quality_weight: item.quality_weight ?? null,
    external_bookmarks: item.external_bookmarks ?? null,
    jev_assessed: item.jev_assessed === true,
    jev_intel_version: item.jev_intel_version || null,
    jev_content_format: item.jev_content_format || null,
    jev_standalone_prob: item.jev_standalone_prob ?? null,
    jev_timeliness_type: item.jev_timeliness_type || null,
    jev_assessed_at: item.jev_assessed_at || null,
    jev_composite_score: item.jev_composite_score ?? null,
    jev_triage_action: item.jev_triage_action || null,
    jev_evidence_level: item.jev_evidence_level || null,
    jev_evidence_hash: item.jev_evidence_hash || null,
    jev_answers: item.jev_answers || null,
    jev_primary_topic: item.jev_primary_topic || null,
    jev_secondary_topics: item.jev_secondary_topics || [],
    jev_input_tokens: item.jev_input_tokens ?? null,
    jev_output_tokens: item.jev_output_tokens ?? null,
    jev_estimated_cost_usd: item.jev_estimated_cost_usd ?? null,
    jev_request_correlation_id: item.jev_request_correlation_id || null,
    jev_model_id: item.jev_model_id || null,
  };
}


export interface DiscoverCatalogSourceDirectoryEntry {
  slug: string;
  name: string;
  domain: string;
  feed_url: string;
  adapter?: string;
  source_category?: string;
  topics?: string[];
  default_author?: string | null;
  kind?: "publisher" | "author" | "newsletter" | "podcast" | "curator";
  quality_weight?: number;
  typical_read_minutes?: number;
  daily_candidate_budget?: number;
  is_active?: boolean;
  is_withdrawn?: boolean;
}

export interface DiscoverCatalogSourceLifecycleState {
  feed_url: string;
  is_active: boolean;
  is_withdrawn: boolean;
}

function fetchDjangoCatalogContainer(
  env: DiscoverCatalogPgSyncEnv,
  makeRequest: () => Request,
  allowNonCapacityGetFallback = false,
  allowIdempotentTransientProxyFallback = false
): Promise<Response> {
  const { primaryInstance, fallbackInstance } = selectWorkflowDjangoContainerPool(env);
  return fetchDjangoWithCapacityFallback({
    primaryInstance,
    fallbackInstance,
    makeRequest,
    makeFallbackRequest: makeRequest,
    getStub: (name) => getDjangoContainerStub(env.DJANGO_BACKEND!, name),
    allowNonCapacityGetFallback,
    allowIdempotentTransientProxyFallback,
    isTimeoutError: isUpstreamTimeoutError,
  });
}

async function fetchCatalogGetWithTransientRetry(
  env: DiscoverCatalogPgSyncEnv,
  path: string,
  init: RequestInit,
  signal: AbortSignal,
  allowTransientServerRetry = true,
): Promise<Response | null> {
  const backendOrigin = (env.BACKEND_ORIGIN || "").trim().replace(/\/+$/, "");
  const url = backendOrigin
    ? `${backendOrigin}/v1/discover${path}`
    : `https://django.readerpod.internal/v1/discover${path}`;

  const attemptFetch = async (): Promise<Response | null> => {
    if (backendOrigin) {
      return fetch(url, init);
    }
    if (env.DJANGO_BACKEND) {
      return fetchDjangoCatalogContainer(
        env,
        () => new Request(url, init),
        true
      );
    }
    return null;
  };

  let resp: Response | null;
  try {
    resp = await attemptFetch();
  } catch (error) {
    if (!allowTransientServerRetry || signal.aborted || isUpstreamTimeoutError(error)) {
      throw error;
    }
    await new Promise((resolve) => setTimeout(resolve, TRANSIENT_CATALOG_GET_RETRY_DELAY_MS));
    if (signal.aborted) {
      throw error;
    }
    return attemptFetch();
  }

  // Only retry 5xx transient server/proxy errors when enabled; leave 304 and 4xx fail-closed immediately.
  if (!allowTransientServerRetry || !resp || resp.status < 500 || signal.aborted) {
    return resp;
  }
  await resp.body?.cancel().catch(() => {});
  await new Promise((resolve) => setTimeout(resolve, TRANSIENT_CATALOG_GET_RETRY_DELAY_MS));
  if (signal.aborted) {
    return resp;
  }
  return attemptFetch();
}

export async function fetchDiscoverCatalogGetJson(
  env: DiscoverCatalogPgSyncEnv,
  path: string,
  timeoutMs = DJANGO_SIGNAL_SYNC_TIMEOUT_MS,
  verification?: "current",
  allowTransientServerRetry = false,
): Promise<unknown | null> {
  if (!backendConfigured(env)) return null;
  const workerSecret = (env.WORKER_SHARED_SECRET || env.INTERNAL_WORKER_SECRET || "").trim();
  if (!workerSecret) return null;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const headers: Record<string, string> = { Accept: "application/json", "X-Worker-Secret": workerSecret };
    // Only the rights-checking path requests fresh operator state. A stale
    // response, even if valid for display, may hide an intervening withdrawal.
    if (verification) headers["Cache-Control"] = "no-store, no-cache";
    const policy = verification ? { cache: "no-store" as const, redirect: "manual" as const } : {};
    const resp = await fetchCatalogGetWithTransientRetry(
      env,
      path,
      {
        method: "GET",
        ...policy,
        signal: controller.signal,
        headers,
      },
      controller.signal,
      allowTransientServerRetry,
    );
    if (!resp) return null;
    if (!resp.ok) return null;
    if (verification) {
      const status = resp.headers.get("CF-Cache-Status")?.trim().toUpperCase();
      if (resp.status !== 200 || resp.redirected || resp.headers.has("Age") ||
          (status && !["BYPASS", "DYNAMIC", "MISS", "NONE"].includes(status)) ||
          resp.headers.has("X-Cache") || resp.headers.has("Warning")) return null;
    }
    return await resp.json().catch(() => null);
  } catch {
    // Directory/lifecycle lookup must not turn a backend outage into a catalog outage. The next
    // refresh re-reads PostgreSQL; failed lookups simply retain the embedded fallback directory.
    return null;
  } finally {
    clearTimeout(timer);
  }
}

export async function fetchDiscoverCatalogSourceStates(
  env: DiscoverCatalogPgSyncEnv, verification?: "current"
): Promise<Map<string, DiscoverCatalogSourceLifecycleState>> {
  const states = new Map<string, DiscoverCatalogSourceLifecycleState>();
  const payload = (await fetchDiscoverCatalogGetJson(env, "/catalog/source-states", DJANGO_DIRECTORY_TIMEOUT_MS, verification)) as { sources?: DiscoverCatalogSourceLifecycleState[] } | null;
  for (const state of payload?.sources || []) {
    if (!state?.feed_url) continue;
    const key = directoryFeedKey(state.feed_url);
    if (!key) continue;
    // Exact aliases are one authority. A later positive alias never clears
    // a negative or incomplete operator statement in the same projection.
    const prior = states.get(key);
    states.set(key, {
      feed_url: state.feed_url,
      is_active: state.is_active === true && prior?.is_active !== false,
      is_withdrawn: state.is_withdrawn !== false || prior?.is_withdrawn === true,
    });
  }
  return states;
}

export interface DiscoverCatalogSourceDirectoryWithPolicy {
  sources: DiscoverCatalogSourceDirectoryEntry[];
  operatingPolicy?: DiscoverOperatingPolicy;
}

export async function fetchDiscoverOperatingPolicy(
  env: DiscoverCatalogPgSyncEnv,
  verification?: "current",
): Promise<DiscoverOperatingPolicy> {
  if (!backendConfigured(env)) return DEFAULT_DISCOVER_OPERATING_POLICY;
  const workerSecret = (env.WORKER_SHARED_SECRET || env.INTERNAL_WORKER_SECRET || "").trim();
  if (!workerSecret) return DEFAULT_DISCOVER_OPERATING_POLICY;

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 15_000);
  try {
    const headers: Record<string, string> = {
      Accept: "application/json",
      "X-Worker-Secret": workerSecret,
      "Cache-Control": "no-store, no-cache",
    };
    const init: RequestInit = {
      method: "GET",
      cache: "no-store",
      redirect: "manual",
      signal: controller.signal,
      headers,
    };
    const resp = await fetchCatalogGetWithTransientRetry(
      env,
      "/catalog/operating-policy",
      init,
      controller.signal,
    );
    if (!resp) {
      return DEFAULT_DISCOVER_OPERATING_POLICY;
    }
    if (!resp.ok) {
      throw new Error("discover_operating_policy_unavailable");
    }
    if (verification) {
      const status = resp.headers.get("CF-Cache-Status")?.trim().toUpperCase();
      if (
        resp.status !== 200 ||
        resp.redirected ||
        resp.headers.get("Cache-Control") !== "private, no-store" ||
        resp.headers.has("Age") ||
        (status && !["BYPASS", "DYNAMIC", "MISS", "NONE"].includes(status)) ||
        resp.headers.has("X-Cache") ||
        resp.headers.has("Warning")
      ) {
        throw new Error("discover_operating_policy_unavailable");
      }
    }
    let body: unknown;
    try {
      body = await resp.json();
    } catch {
      throw new Error("discover_operating_policy_unavailable");
    }
    return parseDiscoverOperatingPolicy(body);
  } catch (error) {
    if (error instanceof Error && error.message === "discover_operating_policy_unavailable") {
      throw error;
    }
    throw new Error("discover_operating_policy_unavailable");
  } finally {
    clearTimeout(timer);
  }
}

export async function fetchDiscoverCatalogSourceDirectoryWithPolicy(
  env: DiscoverCatalogPgSyncEnv,
  verification?: "current",
  purpose?: "acquisition",
  allowTransientServerRetry = false,
): Promise<DiscoverCatalogSourceDirectoryWithPolicy> {
  const path = "/catalog/source-directory" + (purpose ? "?purpose=" + purpose : "");
  const payload = (await fetchDiscoverCatalogGetJson(
    env, path, DJANGO_DIRECTORY_TIMEOUT_MS, verification, allowTransientServerRetry,
  )) as {
    sources?: DiscoverCatalogSourceDirectoryEntry[];
    purpose?: unknown;
    operating_policy?: unknown;
  } | null;
  if (purpose && payload?.purpose !== purpose) return { sources: [] };
  let operatingPolicy: DiscoverOperatingPolicy | undefined;
  if (payload && payload.operating_policy !== undefined && payload.operating_policy !== null) {
    // A present operating_policy on the authoritative source directory must be valid; never
    // fall back silently on a malformed runtime policy payload.
    operatingPolicy = parseDiscoverOperatingPolicy(payload.operating_policy);
  }
  const rows = payload?.sources;
  if (!Array.isArray(rows)) return { sources: [], operatingPolicy };
  if (verification && rows.some(source => !source?.feed_url || !source.slug || !source.name ||
      !source.domain || typeof source.is_active !== "boolean" || typeof source.is_withdrawn !== "boolean")) {
    return { sources: [], operatingPolicy }; // A malformed negative alias must not disappear during filtering.
  }
  return {
    sources: rows.filter((source) => Boolean(source?.feed_url && source?.slug && source?.name)),
    operatingPolicy,
  };
}

export async function fetchDiscoverCatalogSourceDirectory(
  env: DiscoverCatalogPgSyncEnv, verification?: "current", purpose?: "acquisition",
  allowTransientServerRetry = false,
): Promise<DiscoverCatalogSourceDirectoryEntry[]> {
  const { sources } = await fetchDiscoverCatalogSourceDirectoryWithPolicy(
    env, verification, purpose, allowTransientServerRetry,
  );
  return sources;
}

export async function postBatchToDjango(
  env: DiscoverCatalogPgSyncEnv,
  payload: Record<string, unknown>
): Promise<"replicated" | "superseded"> {
  const workerSecret = (env.WORKER_SHARED_SECRET || env.INTERNAL_WORKER_SECRET || "").trim();
  if (!workerSecret) throw new Error("missing_worker_secret");
  const headers: Record<string, string> = {
    "Content-Type": "application/json",
    Accept: "application/json",
  };
  headers["X-Worker-Secret"] = workerSecret;

  const encodedBody = JSON.stringify(payload);
  const timers: Array<ReturnType<typeof setTimeout>> = [];
  const createAttemptSignal = (): AbortSignal => {
    const controller = new AbortController();
    timers.push(setTimeout(() => controller.abort(), DJANGO_CATALOG_SYNC_TIMEOUT_MS));
    return controller.signal;
  };
  try {
    let resp: Response;
    const backendOrigin = (env.BACKEND_ORIGIN || "").trim().replace(/\/+$/, "");
    if (backendOrigin) {
      resp = await fetch(`${backendOrigin}/v1/discover/catalog/upsert-batch`, {
        method: "POST",
        signal: createAttemptSignal(),
        headers,
        body: encodedBody,
      });
    } else if (env.DJANGO_BACKEND) {
      resp = await fetchDjangoCatalogContainer(
        env,
        () =>
          new Request("https://django.readerpod.internal/v1/discover/catalog/upsert-batch", {
            method: "POST",
            signal: createAttemptSignal(),
            headers,
            body: encodedBody,
          }),
        false,
        true
      );
    } else {
      return "replicated";
    }

    const final = payload.run as {
      source_capture?: { outbox_fingerprint?: string }; source_capture_digest?: string;
    } | undefined;
    const captureFingerprint = final?.source_capture?.outbox_fingerprint;
    const settlementDigest = final?.source_capture_digest;
    if (resp.status === 409 && captureFingerprint && /^[a-f0-9]{64}$/.test(captureFingerprint) &&
        settlementDigest && /^[a-f0-9]{64}$/.test(settlementDigest) &&
        resp.headers.get("Cache-Control") === "private, no-store" &&
        resp.headers.get("X-ReaderPod-Source-Capture-Superseded") === `${captureFingerprint}:${settlementDigest}` &&
        !resp.redirected && !resp.headers.has("Age") &&
        !resp.headers.has("X-Cache") && !resp.headers.has("Warning")) {
      const detail = (await resp.json().catch(() => null)) as {code?: string} | null;
      if (detail?.code === "source_capture_superseded") return "superseded";
      throw new Error("django_source_capture_superseded_unconfirmed");
    }
    if (!resp.ok) {
      if (final?.source_capture) throw new Error(`django_source_capture_final_http_${resp.status}`);
      const body = await resp.text().catch(() => "");
      throw new Error(`django_catalog_sync_http_${resp.status}:${body.slice(0, 160)}`);
    }
    // A success marker removes this chunk from future retries. Only the exact
    // batch's terminal response can do that. Policy-blocked items are accounted
    // for separately from incomplete writes, which must be retried.
    const result = (await resp.json().catch(() => null)) as Record<string, unknown> | null;
    const isCount = (n: unknown): n is number => typeof n === "number" && Number.isSafeInteger(n) && n >= 0;
    if (resp.status !== 200 || result?.ok !== true ||
        result.sync_key !== payload.sync_key || result.run_date !== payload.run_date ||
        !isCount(result.skipped_items)) {
      throw new Error("django_catalog_sync_invalid_response");
    }
    if (result.skipped_items > 0) {
      throw new Error(`django_catalog_sync_skipped_items_${result.skipped_items}`);
    }
    if (!Array.isArray(payload.items) || !isCount(result.items_upserted) || !isCount(result.blocked_items) ||
        result.items_upserted + result.blocked_items !== payload.items.length) {
      throw new Error("django_catalog_sync_invalid_response");
    }
    if (final?.source_capture &&
        (!captureFingerprint || !settlementDigest || resp.status !== 200 || resp.redirected ||
         resp.headers.get("Cache-Control") !== "private, no-store" || resp.headers.has("Age") ||
         resp.headers.has("X-Cache") || resp.headers.has("Warning") ||
         resp.headers.get("X-ReaderPod-Source-Capture-Final") !== `${captureFingerprint}:${settlementDigest}`)) {
      throw new Error("django_source_capture_final_unconfirmed");
    }
    return "replicated";
  } finally {
    for (const timer of timers) {
      clearTimeout(timer);
    }
  }
}

async function syncCatalogItemsToPostgres(
  env: DiscoverCatalogPgSyncEnv,
  items: DiscoverCatalogArticle[],
  sources: readonly DiscoverSourceDef[],
  runDate: string,
  syncKey: string,
  run?: Record<string, unknown> | null,
  options: {
    itemsFingerprint?: string;
    itemsOrderFingerprint?: string;
    completedOffset?: number;
    remainingLegacyCompleted?: ReadonlySet<string>;
    runReplicated?: boolean;
    runFingerprint?: string | null;
    projectionVersion?: string;
    maxChunksPerInvocation?: number;
  } = {}
): Promise<"replicated" | "superseded" | "yielded"> {
  if (!backendConfigured(env)) return "replicated";
  const sourceBySlug = new Map(sources.map((source) => [source.slug, source]));
  const facts = await rssOnlyOrigins(env.CONTENT_BUCKET);
  let completedOffset = options.completedOffset ?? 0;
  const legacyCompleted = options.remainingLegacyCompleted ?? new Set<string>();
  while (completedOffset < items.length && legacyCompleted.has(items[completedOffset].canonical_url)) {
    completedOffset += 1;
  }
  let runReplicated = options.runReplicated === true;
  let superseded: string | undefined;
  let firstPostedChunk = true;
  let chunksPostedThisInvocation = 0;
  let chunksSinceFlush = 0;
  const maxChunksPerInvocation = Math.max(1, options.maxChunksPerInvocation ?? DJANGO_SYNC_MAX_CHUNKS_PER_INVOCATION);

  const trailingLegacyUrls = (): string[] => {
    if (legacyCompleted.size === 0 || completedOffset >= items.length) return [];
    const seen = new Set<string>();
    const out: string[] = [];
    for (let i = completedOffset; i < items.length; i += 1) {
      const url = items[i].canonical_url;
      if (legacyCompleted.has(url) && !seen.has(url)) {
        seen.add(url);
        out.push(url);
      }
    }
    return out;
  };

  const writeProgress = async () => {
    if (!options.itemsFingerprint) return;
    await writeCatalogSyncProgressRecord(env, {
      kind: "discover_catalog_pg_sync_progress",
      sync_key: syncKey,
      items_fingerprint: options.itemsFingerprint,
      items_order_fingerprint: options.itemsOrderFingerprint,
      completed_offset: completedOffset,
      completed_canonical_urls: trailingLegacyUrls(),
      run_replicated: runReplicated || undefined,
      run_fingerprint: options.runFingerprint || undefined,
      source_capture_superseded: superseded,
      updated_at: new Date().toISOString(),
    });
    chunksSinceFlush = 0;
  };

  const postFinalRun = async () => {
    if (!run || runReplicated) return;
    const result = await postBatchToDjango(env, {
      run_date: runDate,
      sync_key: `${syncKey}:run`,
      projection_version: options.projectionVersion,
      sources: [],
      items: [],
      run,
    });
    if (result === "superseded") {
      if (typeof run.source_capture_digest !== "string" || !options.itemsFingerprint) {
        throw new Error("django_source_capture_superseded_unbound");
      }
      superseded = run.source_capture_digest;
    } else {
      runReplicated = true;
    }
    await writeProgress();
  };
  if (completedOffset >= items.length) {
    await postFinalRun();
    return superseded ? "superseded" : "replicated";
  }
  while (completedOffset < items.length) {
    const chunk: DiscoverCatalogArticle[] = [];
    let nextOffset = completedOffset;
    while (nextOffset < items.length && chunk.length < DJANGO_SYNC_BATCH_SIZE) {
      const candidate = items[nextOffset];
      nextOffset += 1;
      if (legacyCompleted.has(candidate.canonical_url)) continue;
      chunk.push(candidate);
    }
    if (chunk.length === 0) {
      completedOffset = nextOffset;
      break;
    }
    if (chunksPostedThisInvocation >= maxChunksPerInvocation) {
      if (chunksSinceFlush > 0) await writeProgress();
      return "yielded";
    }
    const chunkSourcePayloads = (syncKey.startsWith("free-refresh:manual:") ? [] : Array.from(
      new Set(chunk.map((item) => item.source_slug))
    ))
      .map((slug) => sourceBySlug.get(slug))
      .filter((source): source is DiscoverSourceDef => Boolean(source))
      .map(source => sourcePayload(source, facts));
    const includeRun = firstPostedChunk && !runReplicated && Boolean(run) && !run?.source_capture;
    try {
      await postBatchToDjango(env, {
        run_date: runDate,
        sync_key: `${syncKey}:chunk:${Math.floor(completedOffset / DJANGO_SYNC_BATCH_SIZE)}`,
        projection_version: options.projectionVersion,
        sources: chunkSourcePayloads,
        items: chunk.map(itemPayload),
        run: includeRun && run ? run : undefined,
      });
    } catch (error) {
      if (chunksSinceFlush > 0) {
        await writeProgress().catch(() => undefined);
      }
      throw error;
    }
    completedOffset = nextOffset;
    while (completedOffset < items.length && legacyCompleted.has(items[completedOffset].canonical_url)) {
      completedOffset += 1;
    }
    runReplicated = runReplicated || includeRun;
    firstPostedChunk = false;
    chunksPostedThisInvocation += 1;
    chunksSinceFlush += 1;
    if (chunksSinceFlush >= DJANGO_SYNC_PROGRESS_FLUSH_EVERY_CHUNKS) {
      await writeProgress();
    }
  }
  if (run?.source_capture) {
    if (chunksPostedThisInvocation >= maxChunksPerInvocation) {
      if (chunksSinceFlush > 0) await writeProgress();
      return "yielded";
    }
    try {
      await postFinalRun();
    } catch (error) {
      if (chunksSinceFlush > 0) {
        await writeProgress().catch(() => undefined);
      }
      throw error;
    }
  }
  return superseded ? "superseded" : "replicated";
}

async function postUserSignalToDjango(
  env: DiscoverCatalogPgSyncEnv,
  message: DiscoverUserSignalQueueMessage
): Promise<void> {
  const workerSecret = (env.WORKER_SHARED_SECRET || env.INTERNAL_WORKER_SECRET || "").trim();
  if (!workerSecret) throw new Error("missing_worker_secret");
  const headers: Record<string, string> = {
    "Content-Type": "application/json",
    Accept: "application/json",
    "X-Worker-Secret": workerSecret,
    "X-ReaderPod-Api-User-Id": message.api_user_id,
  };
  const payload = {
    item_url: message.item_url,
    signal: message.signal,
    timestamp: message.timestamp || message.queued_at,
    section: message.section,
    topics: message.topics,
    source_domain: message.source_domain,
  };

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), DJANGO_SIGNAL_SYNC_TIMEOUT_MS);
  try {
    let resp: Response;
    const backendOrigin = (env.BACKEND_ORIGIN || "").trim().replace(/\/+$/, "");
    if (backendOrigin) {
      resp = await fetch(`${backendOrigin}/v1/discover/signals`, {
        method: "POST",
        signal: controller.signal,
        headers,
        body: JSON.stringify(payload),
      });
    } else if (env.DJANGO_BACKEND) {
      resp = await fetchDjangoCatalogContainer(
        env,
        () =>
          new Request("https://django.readerpod.internal/v1/discover/signals", {
            method: "POST",
            signal: controller.signal,
            headers,
            body: JSON.stringify(payload),
          })
      );
    } else {
      throw new Error("missing_django_backend");
    }
    if (!resp.ok) {
      const body = await resp.text().catch(() => "");
      throw new Error(`django_user_signal_http_${resp.status}:${body.slice(0, 160)}`);
    }
    const result = (await resp.json().catch(() => null)) as { accepted?: boolean } | null;
    if (result?.accepted !== true) {
      throw new Error("django_user_signal_not_accepted");
    }
  } finally {
    clearTimeout(timer);
  }
}

export async function handleDiscoverUserSignalQueue(
  messages: Message<DiscoverUserSignalQueueMessage>[],
  env: DiscoverCatalogPgSyncEnv
): Promise<void> {
  for (const message of messages) {
    const body = message.body;
    if (
      !body ||
      body.kind !== "discover_user_signal" ||
      !body.api_user_id ||
      !body.item_url ||
      !body.signal
    ) {
      message.ack();
      continue;
    }
    try {
      await postUserSignalToDjango(env, body);
      message.ack();
    } catch {
      message.retry({ delaySeconds: 60 });
    }
  }
}

const HEAVY_SYNC_ISOLATE_ITEM_THRESHOLD = 200;

export async function handleDiscoverCatalogPgSyncQueue(
  messages: Message<DiscoverCatalogPgSyncQueueMessage>[],
  env: DiscoverCatalogPgSyncEnv,
  sources: readonly DiscoverSourceDef[],
  options?: { maxChunksPerInvocation?: number },
): Promise<void> {
  if (messages.length === 0) return;
  if (!env.CONTENT_BUCKET || !backendConfigured(env)) {
    for (const message of messages) message.ack();
    return;
  }

  let legacyCatalogCache: DiscoverCatalogSnapshot | null | undefined;
  const loadLegacyCatalogSnapshot = async (): Promise<DiscoverCatalogSnapshot | null> => {
    if (legacyCatalogCache !== undefined) return legacyCatalogCache;
    const object = await env.CONTENT_BUCKET!.get("discover/catalog_v1.json");
    legacyCatalogCache = object ? ((await object.json()) as DiscoverCatalogSnapshot) : null;
    return legacyCatalogCache;
  };
  let processedHeavySync = false;

  for (const message of messages) {
    let leaseOwner: string | null = null;
    try {
      const body = message.body;
      const isFullCatalogSync = !Array.isArray(body.canonical_urls) || body.canonical_urls.length === 0;
      if (processedHeavySync && isFullCatalogSync) {
        // Defer additional full-catalog syncs to a clean isolate so sequential 13MB+ outbox parses
        // never stack inside one 128 MB Cloudflare Worker isolate.
        message.retry({ delaySeconds: 10 });
        continue;
      }
      const successRecord = await readCatalogSyncSuccessRecord(env, body.sync_key);
      let outboxRecord = await readCatalogSyncOutboxRecord(env, body.sync_key);
      const effectiveMessage: DiscoverCatalogPgSyncQueueMessage = {
        ...body,
        items_fingerprint: outboxRecord?.items_fingerprint || body.items_fingerprint,
        run:
          outboxRecord?.run && typeof outboxRecord.run === "object"
            ? outboxRecord.run
            : body.run && typeof body.run === "object"
              ? body.run
              : undefined,
      };
      if (effectiveMessage.run?.source_capture &&
          (body.sync_key !== "full:" + body.run_date || !/^\d{4}-\d{2}-\d{2}$/.test(body.run_date) ||
           body.canonical_urls?.length || outboxRecord?.canonical_urls?.length)) {
        throw new Error("catalog_source_capture_scope");
      }
      let verifiedCaptureFingerprint: string | undefined;
      if (effectiveMessage.run?.source_capture && outboxRecord) {
        const evidence = effectiveMessage.run.source_capture as {outbox_fingerprint?: string};
        if (!Array.isArray(outboxRecord.captured_items) || outboxRecord.run_date !== body.run_date ||
            outboxRecord.sync_key !== body.sync_key || evidence.outbox_fingerprint !== outboxRecord.items_fingerprint) {
          throw new Error("catalog_source_capture_outbox_mismatch");
        }
        verifiedCaptureFingerprint = await catalogItemsFingerprint(outboxRecord.captured_items);
        if (verifiedCaptureFingerprint !== outboxRecord.items_fingerprint) {
          throw new Error("catalog_source_capture_outbox_mismatch");
        }
      }
      if (outboxRecord?.run?.source_capture &&
          exactSupersededSourceCapture(outboxRecord, await readCatalogSyncProgressRecord(env, body.sync_key))) {
        message.ack();
        continue;
      }
      if (isCompletedCatalogSyncRedelivery(effectiveMessage, successRecord)) {
        await env.CONTENT_BUCKET.delete([
          catalogSyncOutboxKey(body.sync_key),
          catalogSyncOutboxMetaKey(body.sync_key),
          catalogSyncProgressKey(body.sync_key),
        ]);
        message.ack();
        continue;
      }
      // Queue redelivery can overlap with an earlier invocation that is still inside a long Django
      // chunk. The durable outbox already makes the message recoverable, so duplicates may ack while
      // the single active lease holder continues; the lease expires at the consumer wall-clock limit.
      leaseOwner = await acquireCatalogSyncLease(env, body.sync_key);
      if (!leaseOwner) {
        message.ack();
        continue;
      }
      if (effectiveMessage.run?.source_capture) {
        const evidence = effectiveMessage.run.source_capture as {outbox_fingerprint?: string};
        if (!outboxRecord || !verifiedCaptureFingerprint) throw new Error("catalog_source_capture_outbox_mismatch");
        const settlement = await sha256Hex(JSON.stringify(stableJsonValue([body.run_date, evidence])));
        const markerObject = await env.CONTENT_BUCKET.get(`discover/daily-run/v1/${body.run_date}.json`);
        const marker = await markerObject?.json<{
          run_date?: string; completed_at?: string;
          captureIntake?: { runDate?: string; syncKey?: string; outboxFingerprint?: string; settlementDigest?: string };
        }>();
        if (marker?.run_date !== body.run_date || marker.captureIntake?.runDate !== body.run_date ||
            marker.captureIntake?.syncKey !== body.sync_key || marker.captureIntake?.outboxFingerprint !== outboxRecord.items_fingerprint ||
            marker.captureIntake?.settlementDigest !== settlement || effectiveMessage.run.source_capture_digest !== settlement ||
            marker.completed_at !== effectiveMessage.run.generated_at) {
          throw new Error("catalog_source_capture_uncommitted");
        }
      }
      const wanted = Array.isArray(body.canonical_urls) && body.canonical_urls.length > 0
        ? new Set(body.canonical_urls)
        : null;
      // A durable outbox message represents one point-in-time projection. Replaying exactly that
      // projection keeps the progress fingerprint stable while metadata enrichment continues to patch
      // the serving snapshot; fresher metadata is replicated by its own selective outbox, and Django
      // additionally guards against stale metadata replays. Fall back to the serving snapshot only for
      // legacy messages that predate captured outbox items.
      const capturedItems = Array.isArray(outboxRecord?.captured_items) ? outboxRecord.captured_items : [];
      const evidence = outboxRecord?.run?.source_capture as {completion?: unknown; outbox_fingerprint?: unknown} | undefined;
      const explicitEmpty = Array.isArray(outboxRecord?.captured_items) && !capturedItems.length &&
        body.sync_key === "full:" + body.run_date && evidence?.completion === "verified_empty" &&
        typeof outboxRecord?.items_fingerprint === "string" && evidence.outbox_fingerprint === outboxRecord.items_fingerprint;
      const projectionVersion = outboxRecord?.queued_at || body.queued_at;
      // Release full outbox wrapper reference so GC can reclaim unused fields before chunking.
      outboxRecord = null;
      const runFromMessage = effectiveMessage.run && typeof effectiveMessage.run === "object"
        ? effectiveMessage.run
        : null;
      const needSnapshotForItems = !explicitEmpty && capturedItems.length === 0;
      const needSnapshotForRun = !runFromMessage && isFullCatalogSync;
      const snapshot = needSnapshotForItems || needSnapshotForRun
        ? await loadLegacyCatalogSnapshot()
        : null;
      const catalogItems = Array.isArray(snapshot?.items) ? snapshot.items : [];
      const recoverableItems = explicitEmpty || capturedItems.length > 0 ? capturedItems : catalogItems;
      const items = wanted
        ? recoverableItems.filter((item) => wanted.has(item.canonical_url))
        : recoverableItems;
      if (!items.length && !explicitEmpty) throw new Error("catalog_sync_items_unavailable");
      if (items.length >= HEAVY_SYNC_ISOLATE_ITEM_THRESHOLD) {
        processedHeavySync = true;
      }
      const itemsFingerprint = verifiedCaptureFingerprint || await catalogItemsFingerprint(items);
      const snapshotRunDate = (snapshot?.daily_run_date || snapshot?.generated_at || "").slice(0, 10);
      const replicatedRunBase = runFromMessage
        ? effectiveMessage.run
        : isFullCatalogSync && snapshot?.generated_at && snapshotRunDate === body.run_date
          ? discoverCatalogRunPayload(snapshot, await readDailyRunCompletedAt(env, body.run_date))
          : null;
      const identityItems = runFromMessage
        ? capturedItems.length > 0
          ? capturedItems
          : null
        : items;
      const replicatedRun =
        replicatedRunBase && !catalogRunItemIdentityFingerprint(replicatedRunBase) && identityItems
          ? withCatalogRunItemIdentityFingerprint(replicatedRunBase, await catalogItemIdentityFingerprint(identityItems)) || null
          : replicatedRunBase || null;
      const runFingerprint = await catalogRunFingerprint(replicatedRun);
      if (
        successRecord?.items_fingerprint === itemsFingerprint &&
        isCatalogRunCovered(successRecord, replicatedRun)
      ) {
        await env.CONTENT_BUCKET.delete([
          catalogSyncOutboxKey(body.sync_key),
          catalogSyncOutboxMetaKey(body.sync_key),
          catalogSyncProgressKey(body.sync_key),
        ]);
        message.ack();
        continue;
      }
      const progressRecord = await readCatalogSyncProgressRecord(env, body.sync_key);
      const progressApplies = progressRecord?.items_fingerprint === itemsFingerprint;
      const itemsOrderFingerprint = await catalogItemOrderFingerprint(items);
      const orderMatches = progressApplies && progressRecord?.items_order_fingerprint === itemsOrderFingerprint;
      const legacyCompletedUrls = new Set(
        progressApplies && Array.isArray(progressRecord.completed_canonical_urls)
          ? progressRecord.completed_canonical_urls
          : []
      );
      let completedOffset =
        orderMatches &&
        typeof progressRecord?.completed_offset === "number" &&
        Number.isSafeInteger(progressRecord.completed_offset) &&
        progressRecord.completed_offset >= 0 &&
        progressRecord.completed_offset <= items.length
          ? progressRecord.completed_offset
          : 0;
      while (completedOffset < items.length && legacyCompletedUrls.has(items[completedOffset].canonical_url)) {
        completedOffset += 1;
      }
      const remainingLegacyCompleted = new Set<string>();
      if (legacyCompletedUrls.size > 0) {
        for (let i = completedOffset; i < items.length; i += 1) {
          const url = items[i].canonical_url;
          if (legacyCompletedUrls.has(url)) remainingLegacyCompleted.add(url);
        }
      }
      const result = await syncCatalogItemsToPostgres(
        env,
        items,
        sources,
        body.run_date,
        body.sync_key,
        replicatedRun,
        {
          itemsFingerprint,
          itemsOrderFingerprint,
          completedOffset,
          remainingLegacyCompleted,
          runReplicated: progressApplies
            && progressRecord?.run_replicated === true
            && progressRecord?.run_fingerprint === runFingerprint,
          runFingerprint,
          projectionVersion,
          maxChunksPerInvocation: options?.maxChunksPerInvocation,
        }
      );
      if (result === "yielded") {
        if (leaseOwner) {
          await releaseCatalogSyncLease(env, body.sync_key, leaseOwner).catch(() => undefined);
          leaseOwner = null;
        }
        if (env.IMPORT_QUEUE) {
          const continuation: DiscoverCatalogPgSyncQueueMessage = compactCatalogSyncQueueMessage({
            kind: "discover_catalog_pg_sync",
            sync_key: body.sync_key,
            run_date: body.run_date,
            queued_at: new Date().toISOString(),
            ...(body.canonical_urls ? { canonical_urls: body.canonical_urls } : {}),
            ...(effectiveMessage.items_fingerprint ? { items_fingerprint: effectiveMessage.items_fingerprint } : {}),
            ...(effectiveMessage.run ? { run: effectiveMessage.run } : {}),
          });
          await env.IMPORT_QUEUE.send(continuation);
          await markCatalogSyncOutboxSent(env, body.sync_key).catch(() => undefined);
          message.ack();
        } else {
          message.retry({ delaySeconds: 5 });
        }
        continue;
      }
      if (result === "superseded") {
        // Keep the older exact capture outbox for audit/recovery. Its own
        // digest must match the progress disposition to stop redelivery.
        message.ack();
        continue;
      }
      await writeCatalogSyncSuccess(env, body, items.length, itemsFingerprint, replicatedRun);
      // Cleanup is part of successful completion. If R2 delete fails, the success marker lets a retry
      // finish cleanup without rewriting every PostgreSQL row.
      await env.CONTENT_BUCKET.delete([
        catalogSyncOutboxKey(body.sync_key),
        catalogSyncOutboxMetaKey(body.sync_key),
        catalogSyncProgressKey(body.sync_key),
      ]);
      message.ack();
    } catch {
      message.retry({ delaySeconds: catalogSyncRetryDelaySeconds(message.attempts) });
    } finally {
      if (leaseOwner) {
        await releaseCatalogSyncLease(env, message.body.sync_key, leaseOwner).catch(() => undefined);
      }
    }
  }
}
