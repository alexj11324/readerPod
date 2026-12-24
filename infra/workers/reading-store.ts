import type { RecoveryEnv } from "./firecrawl-recovery";

export const ROOT = "discover/acquisition/v1/";
export const prefix = (day: string) => ROOT + day + "/";
export const stamp = () => new Date().toISOString();
export const today = () => stamp().slice(0, 10);
export const objectOptions = { httpMetadata: { contentType: "application/json" } };
export const createOnce = { ...objectOptions, onlyIf: { etagDoesNotMatch: "*" } };

export type DailyEnv = RecoveryEnv & { CONTENT_BUCKET: R2Bucket; IMPORT_QUEUE: Queue<unknown> };
export async function read<T>(env: DailyEnv, key: string) {
  return (await env.CONTENT_BUCKET.get(key))?.json<T>();
}

export type ClaimLease = { key: string; etag?: string };

export async function tryClaim(env: DailyEnv, day: string, stage: string, seconds: number): Promise<ClaimLease | null> {
  const key = prefix(day) + "claims/" + stage;
  const previous = await env.CONTENT_BUCKET.get(key);
  if (previous && (!previous.etag || (previous.customMetadata?.released !== "true" &&
      Date.now() - previous.uploaded.getTime() < seconds * 1000))) return null;
  const lock = await env.CONTENT_BUCKET.put(key, crypto.randomUUID(), {
    onlyIf: previous ? { etagMatches: previous.etag } : { etagDoesNotMatch: "*" },
  }) as { etag?: string } | null;
  return lock ? { key, etag: lock.etag } : null;
}

export async function claim(env: DailyEnv, day: string, stage: string, seconds: number) {
  return Boolean(await tryClaim(env, day, stage, seconds));
}

// This claim coalesces only *outstanding* wakeups. It is not a time
// window on approval or on visibility. Hand off before reading any receipts:
// a racing write is then either in this scan or causes another queued scan.
const APPROVAL_WAKE = "publication-wake";
export const PROJECTION_WAKE_DELAY_SECONDS = 15;

export async function releaseClaim(bucket: R2Bucket, claim: ClaimLease) {
  if (!claim.etag) return;
  await bucket.put(claim.key, crypto.randomUUID(), {
    onlyIf: { etagMatches: claim.etag }, customMetadata: { released: "true" },
  });
}

export async function requestProjection(env: DailyEnv, day: string) {
  const lease = await tryClaim(env, day, APPROVAL_WAKE, 60);
  if (!lease) return;
  try {
    await env.IMPORT_QUEUE.send(
      { kind: "discover_publish", day },
      { delaySeconds: PROJECTION_WAKE_DELAY_SECONDS },
    );
  } catch (error) {
    // The exact binding is already durable. Redelivery may signal again
    // but must never repeat extraction, recovery or a provider charge.
    await releaseClaim(env.CONTENT_BUCKET, lease);
    throw error;
  }
}

export async function consumeProjectionWake(env: DailyEnv, day: string) {
  const key = prefix(day) + "claims/" + APPROVAL_WAKE;
  const pending = await env.CONTENT_BUCKET.head(key);
  if (pending && pending.customMetadata?.released !== "true") {
    await releaseClaim(env.CONTENT_BUCKET, {key, etag: pending.etag});
  }
}

// An overlapping delivery must not finalize the first consumer's result. A
// failed owner hands off by ETag. A crashed owner is recovered by the watchdog.
export async function withJobLease(
  env: DailyEnv, day: string, stage: string, digest: string, work: () => Promise<void>,
) {
  const lease = await tryClaim(env, day, stage + "-" + digest, 6 * 60);
  if (!lease) return;
  try {
    await work();
  } catch (error) {
    if (lease.etag) {
      await env.CONTENT_BUCKET.put(lease.key, crypto.randomUUID(), {
        onlyIf: { etagMatches: lease.etag }, customMetadata: { released: "true" },
      });
    }
    throw error;
  }
}

export async function objects(bucket: R2Bucket, path: string) {
  const entries = new Map<string, R2Object>();
  const seen = new Set<string>();
  let cursor: string | undefined;
  do {
    const page = await bucket.list({ prefix: path, cursor, include: ["customMetadata"] });
    for (const obj of page.objects) entries.set(obj.key.slice(path.length), obj);
    if (typeof page.truncated !== "boolean" || (page.truncated && (!page.cursor || seen.has(page.cursor)))) {
      throw Error("incomplete_proof_page");
    }
    if (page.truncated && page.cursor) seen.add(page.cursor);
    cursor = page.truncated ? page.cursor : undefined;
  } while (cursor);
  return entries;
}

// Resolve a digest from a small, immutable slice of the sealed selection. A
// consumer never downloads the entire daily inventory or trusts an input URL.
export const workKey = (day: string, digest: string, stage: string) =>
  prefix(day) + "work/" + stage + "-" + digest[0] + ".json";

export async function lookup<T>(env: DailyEnv, day: string, stage: string, digest: string) {
  if (!/^[0-9a-f]{64}$/.test(digest)) return;
  return (await read<Record<string, T>>(env, workKey(day, digest, stage)))?.[digest];
}

export async function indexSelection<T>(env: DailyEnv, day: string, stage: string, items: T[], id: (item: T) => string) {
  const groups = new Map<string, Record<string, T>>();
  for (const item of items) {
    const digest = id(item);
    const key = workKey(day, digest, stage);
    const group = groups.get(key) || {};
    group[digest] = item;
    groups.set(key, group);
  }
  const parts = [...groups];
  for (let i = 0; i < parts.length; i += 4) {
    await Promise.all(parts.slice(i, i + 4).map(([key, group]) =>
      env.CONTENT_BUCKET.put(key, JSON.stringify(group), createOnce)));
  }
}

export async function dispatch<T>(env: DailyEnv, messages: { body: T; delaySeconds: number }[]) {
  for (let offset = 0; offset < messages.length; offset += 100) {
    await env.IMPORT_QUEUE.sendBatch(messages.slice(offset, offset + 100));
  }
}
