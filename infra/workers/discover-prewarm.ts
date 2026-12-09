/**
 * Legacy Discover AI Pre-Warming Tombstone & Safe Queue Drain (2026-12-09 Decision — Issues #11 & #14, ADR-0014).
 *
 * All Discover background generative AI pre-warming (title/summary/full-text/batch translation,
 * AI summary generation, full-article TTS including free Aria/Fish/MiMo/Edge TTS, and Podcast STT)
 * is permanently DISABLED.
 *
 * - `enqueueDiscoverPrewarmUrls` is a strict no-op (zero queue sends).
 * - `prewarmDiscoverArticle` is a strict no-op (zero extract/summarize/translate/synthesizeTts calls).
 * - `drainLegacyPrewarmMessage` safely drains and acknowledges any legacy in-flight `discover_prewarm`
 *   messages still sitting in `IMPORT_QUEUE` without deleting the shared queue or deleting existing
 *   legitimate R2 cache objects (`cache/extract/v1/`, `cache/summaries/v1/`, `cache/tts/v1/`).
 */

import { sha256Hex } from "./r2-cache";

export const DISCOVER_AI_PREWARM_ENABLED = false as const;
export const DISCOVER_PREWARM_DISABLED_REASON = "discover_ai_prewarm_disabled_2026_12_09" as const;

// Preserved read-only legacy constants for backward import compatibility only (never triggered).
export const DEFAULT_PREWARM_TTS_PROVIDER = "disabled";
export const DEFAULT_PREWARM_TTS_VOICE_ID = "";
export const PREWARM_SUMMARY_LANGUAGES: readonly string[] = [];
export const PREWARM_TRANSLATION_TARGET_LANG = "";

const PREWARM_MARKER_TTL_MS = 24 * 60 * 60 * 1000;

export interface DiscoverPrewarmQueueMessage {
  kind: "discover_prewarm";
  url: string;
  idempotencyKey: string;
  enqueuedAt: string;
  force?: boolean;
}

export interface PrewarmHandlers {
  extract: (request: Request) => Promise<Response>;
  summarize: (request: Request) => Promise<Response>;
  translate: (request: Request) => Promise<Response>;
  synthesizeTts: (request: Request) => Promise<Response>;
}

export interface PrewarmArticleResult {
  url: string;
  status: "disabled_by_policy";
  reason: typeof DISCOVER_PREWARM_DISABLED_REASON;
  totalBlocks: 0;
  summariesWarmed: 0;
  summaryCacheHits: 0;
  translatedBlocks: 0;
  translationCacheHits: 0;
  ttsBlocksWarmed: 0;
  ttsCacheHits: 0;
  durationMs: number;
}

export interface LegacyPrewarmDrainSummary {
  drained: number;
  urls: string[];
  reason: typeof DISCOVER_PREWARM_DISABLED_REASON;
}

function canonicalizeUrl(rawUrl: string): string {
  try {
    const u = new URL(rawUrl.trim());
    u.hash = "";
    return u.toString();
  } catch {
    return rawUrl.trim();
  }
}

export async function prewarmMarkerKey(url: string): Promise<string> {
  const hash = await sha256Hex(canonicalizeUrl(url));
  return `cache/prewarm/v1/${hash}.json`;
}

/**
 * Read-only compatibility helper for inspecting historical R2 prewarm markers without deleting
 * legitimate historical cache artifacts.
 */
export async function isArticlePrewarmed(
  url: string,
  bucket?: R2Bucket
): Promise<boolean> {
  if (!bucket) return false;
  try {
    const key = await prewarmMarkerKey(url);
    const obj = await bucket.get(key);
    if (!obj) return false;
    const parsed = (await obj.json()) as { warmed_at?: number };
    const warmedAt = typeof parsed.warmed_at === "number" ? parsed.warmed_at : 0;
    return warmedAt > 0 && Date.now() - warmedAt < PREWARM_MARKER_TTL_MS;
  } catch {
    return false;
  }
}

/**
 * Disabled per 2026-12-09 Issue #11 / #14. Never enqueues Discover pre-warming messages.
 */
export async function enqueueDiscoverPrewarmUrls(
  _urls: string[],
  _env: {
    CONTENT_BUCKET?: R2Bucket;
    IMPORT_QUEUE?: Queue<unknown>;
  },
  _options?: { limit?: number; force?: boolean }
): Promise<{
  enqueued: 0;
  skippedAlreadyWarm: 0;
  disabled: true;
  reason: typeof DISCOVER_PREWARM_DISABLED_REASON;
  urls: [];
}> {
  return {
    enqueued: 0,
    skippedAlreadyWarm: 0,
    disabled: true,
    reason: DISCOVER_PREWARM_DISABLED_REASON,
    urls: [],
  };
}

/**
 * Disabled per 2026-12-09 Issue #11 / #14. Guarantees ZERO extract, summary, translation, or TTS calls.
 */
export async function prewarmDiscoverArticle(
  rawUrl: string,
  _bucket: R2Bucket | undefined,
  _handlers: PrewarmHandlers,
  _options?: { force?: boolean; skipTts?: boolean; includeTranslation?: boolean }
): Promise<PrewarmArticleResult> {
  return {
    url: canonicalizeUrl(rawUrl),
    status: "disabled_by_policy",
    reason: DISCOVER_PREWARM_DISABLED_REASON,
    totalBlocks: 0,
    summariesWarmed: 0,
    summaryCacheHits: 0,
    translatedBlocks: 0,
    translationCacheHits: 0,
    ttsBlocksWarmed: 0,
    ttsCacheHits: 0,
    durationMs: 0,
  };
}

/**
 * Safely drains legacy `kind: "discover_prewarm"` messages from `IMPORT_QUEUE` by acknowledging
 * them without invoking any extraction, translation, summary, TTS, or STT providers.
 */
export function drainLegacyPrewarmMessages(
  messages: ReadonlyArray<{ body: DiscoverPrewarmQueueMessage; ack: () => void }>
): LegacyPrewarmDrainSummary {
  const urls: string[] = [];
  for (const msg of messages) {
    if (msg.body?.url) {
      urls.push(canonicalizeUrl(msg.body.url));
    }
    msg.ack();
  }
  return {
    drained: messages.length,
    urls,
    reason: DISCOVER_PREWARM_DISABLED_REASON,
  };
}
