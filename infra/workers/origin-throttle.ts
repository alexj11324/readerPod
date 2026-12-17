/**
 * Per-isolate whole-origin circuit breaker for upstream publisher/platform fetches.
 * A 429/5xx is transient upstream backpressure, not proof that a feed/article is absent.
 * The breaker is deliberately in-memory: it bounds bursts inside one Worker isolate without
 * adding a synchronous shared-state dependency to every extraction path.
 */

interface OriginThrottleState {
  retryUntilMs: number;
  consecutiveFailures: number;
}

const originStates = new Map<string, OriginThrottleState>();
const DEFAULT_RATE_LIMIT_COOLDOWN_MS = 120_000;
const DEFAULT_SERVER_ERROR_COOLDOWN_MS = 30_000;
const MAX_COOLDOWN_MS = 5 * 60_000;

function originKey(rawUrl: string): string | null {
  try {
    const url = new URL(rawUrl);
    if (url.protocol !== "http:" && url.protocol !== "https:") return null;
    return url.hostname.toLowerCase().replace(/^www\./, "");
  } catch {
    return null;
  }
}

// Preserve the upstream deadline for scheduled readers. The interactive
// circuit breaker applies its own bound when it records the result below.
export function retryAfterMs(value?: string | null, fallbackMs = DEFAULT_RATE_LIMIT_COOLDOWN_MS): number {
  const raw = value?.trim();
  if (!raw) return fallbackMs;
  if (/^\d+(?:\.\d+)?$/.test(raw)) return Math.min(Number(raw) * 1000, Number.MAX_SAFE_INTEGER - Date.now());
  if (/^[+-]?[\d.]+$/.test(raw)) return fallbackMs;
  const dateMs = Date.parse(raw);
  return Number.isFinite(dateMs) ? Math.max(0, dateMs - Date.now()) : fallbackMs;
}

export function isOriginThrottleOpen(rawUrl: string, nowMs = Date.now()): boolean {
  return originCooldownMs(rawUrl, nowMs) > 0;
}

export function originCooldownMs(rawUrl: string, nowMs = Date.now()): number {
  const key = originKey(rawUrl);
  if (!key) return 0;
  const state = originStates.get(key);
  if (!state) return 0;
  if (state.retryUntilMs <= nowMs) {
    originStates.delete(key);
    return 0;
  }
  return state.retryUntilMs - nowMs;
}

export function noteOriginHttpResult(rawUrl: string, status: number, retryAfterHeader?: string | null): void {
  const key = originKey(rawUrl);
  if (!key) return;
  if (status >= 200 && status < 400) {
    originStates.delete(key);
    return;
  }
  const retryable = status === 429 || status >= 500;
  if (!retryable) return;
  const previous = originStates.get(key);
  const consecutiveFailures = (previous?.consecutiveFailures || 0) + 1;
  const baseCooldown = status === 429 ? DEFAULT_RATE_LIMIT_COOLDOWN_MS : DEFAULT_SERVER_ERROR_COOLDOWN_MS;
  const exponentialCooldown = Math.min(baseCooldown * consecutiveFailures, MAX_COOLDOWN_MS);
  const cooldownMs = status === 429
    ? Math.min(MAX_COOLDOWN_MS, retryAfterMs(retryAfterHeader, exponentialCooldown))
    : exponentialCooldown;
  originStates.set(key, {
    retryUntilMs: Date.now() + Math.max(1_000, cooldownMs),
    consecutiveFailures,
  });
}

const originQueues = new Map<string, Promise<void>>();

/**
 * Serialize upstream requests per host inside this isolate. Whole-origin 429s are usually
 * self-inflicted when independent queue messages race the same platform; a small per-origin
 * queue is the bounded-concurrency half of the circuit breaker above.
 */
export async function withOriginConcurrency<T>(rawUrl: string, operation: () => Promise<T>): Promise<T> {
  const key = originKey(rawUrl);
  if (!key) return operation();
  const previous = originQueues.get(key) || Promise.resolve();
  let release!: () => void;
  const gate = new Promise<void>((resolve) => { release = resolve; });
  const current = previous.then(() => gate);
  originQueues.set(key, current);
  await previous;
  if (isOriginThrottleOpen(rawUrl)) {
    release();
    if (originQueues.get(key) === current) originQueues.delete(key);
    throw new Error("origin_throttle_open");
  }
  try {
    return await operation();
  } finally {
    release();
    if (originQueues.get(key) === current) originQueues.delete(key);
  }
}
