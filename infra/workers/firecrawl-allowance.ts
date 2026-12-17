// All Gateway aliases and both manual and scheduled recovery share one UTC ledger.
export interface AllowanceEnv {
  FIRECRAWL_RECOVERY_DAILY_CAP?: string;
  FIRECRAWL_RECOVERY_HISTORY_CAP?: string;
  FIRECRAWL_RECOVERY_30D_CAP?: string;
}

const PREFIX = "ops/firecrawl-recovery/v1/";
const DAY = 86_400_000;
const DIGEST = /^[0-9a-f]{64}$/;
const HISTORY = "history:";
const utcDay = (ms = Date.now()) => new Date(ms).toISOString().slice(0, 10);
const ledgerKey = (day: string) => PREFIX + day + "/reservations.json";

function cap(value: string | undefined, max: number): number {
  if (typeof value !== "string" || !/^(0|[1-9]\d*)$/.test(value)) return -1;
  return Number(value) <= max ? Number(value) : -1;
}

function limits(env: AllowanceEnv) {
  const legacy = env.FIRECRAWL_RECOVERY_HISTORY_CAP === undefined && env.FIRECRAWL_RECOVERY_30D_CAP === undefined;
  const daily = cap(env.FIRECRAWL_RECOVERY_DAILY_CAP, legacy ? 10 : 100);
  const history = legacy ? 0 : cap(env.FIRECRAWL_RECOVERY_HISTORY_CAP, 20);
  const rolling = legacy ? 1500 : cap(env.FIRECRAWL_RECOVERY_30D_CAP, 1500);
  return { legacy, daily: daily > 0 && history >= 0 && rolling > 0 ? daily : 0, history, rolling };
}

export function dailyLimit(env: AllowanceEnv): number {
  return limits(env).daily;
}

// A history prefix keeps the on-disk array compatible with old readers counting
// slots. A fresh reservation is still the original bare digest.
async function readDay(bucket: R2Bucket, day: string, legacy: boolean) {
  const object = await bucket.get(ledgerKey(day));
  const entries: unknown = object ? await object.json() : [];
  if ((object && !object.etag) || !Array.isArray(entries) || entries.length > 100) {
    throw new Error("invalid_recovery_ledger");
  }
  let historyUsed = 0;
  const reserved = entries.map((entry): string => {
    if (typeof entry !== "string") throw new Error("invalid_recovery_ledger");
    const historical = entry.startsWith(HISTORY);
    const digest = historical ? entry.slice(HISTORY.length) : entry;
    if (!DIGEST.test(digest) && !(legacy && !historical && /^[a-zA-Z0-9_-]{1,64}$/.test(digest))) {
      throw new Error("invalid_recovery_ledger");
    }
    if (historical) historyUsed++;
    return digest;
  });
  if (historyUsed > 20 || new Set(reserved).size !== entries.length) throw new Error("invalid_recovery_ledger");
  return { entries, reserved, historyUsed, etag: object?.etag };
}

// Keep yesterday live across midnight. Only days 2..29 are immutable and safe
// to summarize. A preview may read the cache but must never create it.
async function closedDays(bucket: R2Bucket, day: string, midnight: number, legacy: boolean, cache: boolean) {
  const key = PREFIX + day + "/closed-days.json";
  const saved = await bucket.get(key);
  if (saved) {
    const summary = await saved.json<{ day: string; counts: number[] }>();
    if (summary?.day !== day || !Array.isArray(summary.counts) || summary.counts.length !== 28 ||
        !summary.counts.every(n => Number.isInteger(n) && n >= 0 && n <= 100)) {
      throw new Error("invalid_recovery_summary");
    }
    return summary.counts.reduce((sum, n) => sum + n, 0);
  }
  const counts: number[] = [];
  for (let ago = 2; ago <= 29; ago += 4) {
    counts.push(...await Promise.all([0, 1, 2, 3].map(async offset => {
      const date = utcDay(midnight - (ago + offset) * DAY);
      return (await readDay(bucket, date, legacy)).reserved.length;
    })));
  }
  if (cache && day === utcDay()) {
    await bucket.put(key, JSON.stringify({ day, counts }), { onlyIf: { etagDoesNotMatch: "*" } });
  }
  return counts.reduce((sum, n) => sum + n, 0);
}

async function allowance(bucket: R2Bucket, day: string, env: AllowanceEnv, cache: boolean) {
  if (day !== utcDay()) throw new Error("invalid_recovery_day");
  const { daily, rolling, history, legacy } = limits(env);
  const midnight = Date.parse(day + "T00:00:00Z");
  const closed = await closedDays(bucket, day, midnight, legacy, cache);
  const yesterday = await readDay(bucket, utcDay(midnight - DAY), legacy);
  const current = await readDay(bucket, day, legacy);
  const { reserved, historyUsed } = current;
  const used30d = closed + yesterday.reserved.length + reserved.length;
  const remaining = Math.max(0, Math.min(daily - reserved.length, rolling - used30d));
  const historyRemaining = Math.max(0, Math.min(remaining, history - historyUsed));
  return { current, result: { reserved, remaining, historyRemaining, used30d, historyUsed } };
}

export async function readAllowance(bucket: R2Bucket, day: string, env: AllowanceEnv) {
  return (await allowance(bucket, day, env, false)).result;
}

export async function reserveRecovery(
  bucket: R2Bucket, day: string, digest: string, env: AllowanceEnv, history: boolean, prior?: string,
): Promise<boolean> {
  if (typeof digest !== "string" || !DIGEST.test(digest) || typeof history !== "boolean" ||
      day !== utcDay() || !dailyLimit(env)) return false;
  const recentKey = PREFIX + "recent/" + digest;
  const recent = await bucket.get(recentKey);
  if (recent?.etag !== prior) return false;
  if (recent) {
    const age = Date.now() - recent.uploaded.getTime();
    if (!recent.etag || !Number.isFinite(age) || age < 7 * DAY) return false;
  }
  const { current, result } = await allowance(bucket, day, env, true);
  if (!result.remaining || (history && !result.historyRemaining) || result.reserved.includes(digest) || day !== utcDay()) {
    return false;
  }
  // The ETag belongs to the exact daily snapshot used to compute all three
  // limits. Losing either CAS can waste a slot but can never authorize a call.
  const entries = [...current.entries, history ? HISTORY + digest : digest];
  const slot = await bucket.put(ledgerKey(day), JSON.stringify(entries), {
    onlyIf: current.etag ? { etagMatches: current.etag } : { etagDoesNotMatch: "*" },
  });
  if (!slot || day !== utcDay()) return false;
  const marker = await bucket.put(recentKey, JSON.stringify({ checked_at: new Date().toISOString() }), {
    onlyIf: prior ? { etagMatches: prior } : { etagDoesNotMatch: "*" },
  });
  return Boolean(marker) && day === utcDay();
}
