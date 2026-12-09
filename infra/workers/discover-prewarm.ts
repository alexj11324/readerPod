import { sha256Hex } from "./r2-cache";

export const DEFAULT_PREWARM_TTS_PROVIDER = "fish_audio";
export const DEFAULT_PREWARM_TTS_VOICE_ID = "933563129e564b19a115bedd57b7406a"; // Aria (iOS default)
export const PREWARM_SUMMARY_LANGUAGES: readonly string[] = ["en", "zh-Hans"];
export const PREWARM_TRANSLATION_TARGET_LANG = "zh-Hans";
const PREWARM_MARKER_TTL_MS = 24 * 60 * 60 * 1000;
const TRANSLATION_BATCH_SIZE = 12;
const MAX_TTS_BLOCKS_PER_ARTICLE = 80;
const TTS_CONCURRENCY = 2;

const TRANSLATABLE_BLOCK_TYPES = new Set([
  "paragraph",
  "heading",
  "quote",
  "list_item",
  "caption",
  "callout",
  "lead",
]);

const SPOKEN_BLOCK_TYPES = new Set([
  "paragraph",
  "heading",
  "quote",
  "list_item",
  "callout",
  "lead",
]);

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
  status: "warmed" | "skipped_cached" | "skipped_paywall" | "skipped_empty" | "error";
  title?: string;
  extractCache?: string;
  totalBlocks: number;
  summariesWarmed: number;
  summaryCacheHits: number;
  translatedBlocks: number;
  translationCacheHits: number;
  ttsBlocksWarmed: number;
  ttsCacheHits: number;
  durationMs: number;
  error?: string;
}

interface ExtractedBlockLike {
  locator_id?: string;
  block_type?: string;
  type?: string;
  plain_text?: string;
  text?: string;
}

interface ExtractedPayloadLike {
  title?: string;
  access_state?: string;
  blocks?: ExtractedBlockLike[];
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

export async function enqueueDiscoverPrewarmUrls(
  urls: string[],
  env: {
    CONTENT_BUCKET?: R2Bucket;
    IMPORT_QUEUE?: Queue<unknown>;
  },
  options?: { limit?: number; force?: boolean }
): Promise<{ enqueued: number; skippedAlreadyWarm: number; urls: string[] }> {
  const limit = Math.max(1, Math.min(options?.limit ?? 30, 60));
  const force = options?.force === true;
  if (!env.IMPORT_QUEUE) {
    return { enqueued: 0, skippedAlreadyWarm: 0, urls: [] };
  }

  const seen = new Set<string>();
  const uniqueUrls: string[] = [];
  for (const raw of urls) {
    const clean = canonicalizeUrl(raw);
    if (!clean || (!clean.startsWith("http://") && !clean.startsWith("https://"))) continue;
    if (seen.has(clean)) continue;
    seen.add(clean);
    uniqueUrls.push(clean);
    if (uniqueUrls.length >= limit) break;
  }

  const enqueuedUrls: string[] = [];
  let skippedAlreadyWarm = 0;
  const nowIso = new Date().toISOString();

  for (const url of uniqueUrls) {
    if (!force && (await isArticlePrewarmed(url, env.CONTENT_BUCKET))) {
      skippedAlreadyWarm += 1;
      continue;
    }
    const urlHash = await sha256Hex(url);
    const msg: DiscoverPrewarmQueueMessage = {
      kind: "discover_prewarm",
      url,
      idempotencyKey: `discover-prewarm-${urlHash.slice(0, 16)}`,
      enqueuedAt: nowIso,
      ...(force ? { force: true } : {}),
    };
    try {
      await env.IMPORT_QUEUE.send(msg);
      enqueuedUrls.push(url);
    } catch {
      // Keep enqueueing remaining articles if one queue send fails transiently
    }
  }

  return {
    enqueued: enqueuedUrls.length,
    skippedAlreadyWarm,
    urls: enqueuedUrls,
  };
}

export async function prewarmDiscoverArticle(
  rawUrl: string,
  bucket: R2Bucket | undefined,
  handlers: PrewarmHandlers,
  options?: { force?: boolean; skipTts?: boolean; includeTranslation?: boolean }
): Promise<PrewarmArticleResult> {
  const startedAt = Date.now();
  const url = canonicalizeUrl(rawUrl);
  const force = options?.force === true;

  if (!force && (await isArticlePrewarmed(url, bucket))) {
    return {
      url,
      status: "skipped_cached",
      totalBlocks: 0,
      summariesWarmed: 0,
      summaryCacheHits: 0,
      translatedBlocks: 0,
      translationCacheHits: 0,
      ttsBlocksWarmed: 0,
      ttsCacheHits: 0,
      durationMs: Date.now() - startedAt,
    };
  }

  // Stage 1: Extract full article + video metadata (populates cache/extract/v1/)
  const extractReq = new Request("https://internal.readerpod/v1/extract", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ url, ...(force ? { force_refresh: true } : {}) }),
  });
  const extractRes = await handlers.extract(extractReq);
  if (!extractRes.ok) {
    return {
      url,
      status: "error",
      totalBlocks: 0,
      summariesWarmed: 0,
      summaryCacheHits: 0,
      translatedBlocks: 0,
      translationCacheHits: 0,
      ttsBlocksWarmed: 0,
      ttsCacheHits: 0,
      durationMs: Date.now() - startedAt,
      error: `extract_http_${extractRes.status}`,
    };
  }

  const extractCache = extractRes.headers.get("X-ReaderPod-Cache") || "MISS";
  const extracted = (await extractRes.json()) as ExtractedPayloadLike;
  if (extracted.access_state === "paywall_preview") {
    return {
      url,
      status: "skipped_paywall",
      title: extracted.title,
      extractCache,
      totalBlocks: 0,
      summariesWarmed: 0,
      summaryCacheHits: 0,
      translatedBlocks: 0,
      translationCacheHits: 0,
      ttsBlocksWarmed: 0,
      ttsCacheHits: 0,
      durationMs: Date.now() - startedAt,
    };
  }

  const blocks = Array.isArray(extracted.blocks) ? extracted.blocks : [];
  const textBlocks = blocks
    .map((b, idx) => ({
      locator_id: (b.locator_id || `blk_${idx}`).trim(),
      block_type: (b.block_type || b.type || "paragraph").toLowerCase(),
      plain_text: (b.plain_text || b.text || "").trim(),
    }))
    .filter((b) => b.plain_text.length >= 2);

  if (textBlocks.length === 0) {
    return {
      url,
      status: "skipped_empty",
      title: extracted.title,
      extractCache,
      totalBlocks: 0,
      summariesWarmed: 0,
      summaryCacheHits: 0,
      translatedBlocks: 0,
      translationCacheHits: 0,
      ttsBlocksWarmed: 0,
      ttsCacheHits: 0,
      durationMs: Date.now() - startedAt,
    };
  }

  // Stage 2: Pre-warm structured AI Summary for both en and zh-Hans (cache/summaries/v1/)
  let summariesWarmed = 0;
  let summaryCacheHits = 0;
  const summaryBlocksPayload = textBlocks.slice(0, 60).map((b) => ({
    locator_id: b.locator_id,
    plain_text: b.plain_text,
    text: b.plain_text,
  }));

  await Promise.all(
    PREWARM_SUMMARY_LANGUAGES.map(async (lang) => {
      try {
        const sumReq = new Request("https://internal.readerpod/v1/co-reader/co-reader/summary", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            article_title: extracted.title || "",
            target_language: lang,
            blocks: summaryBlocksPayload,
          }),
        });
        const sumRes = await handlers.summarize(sumReq);
        if (sumRes.ok) {
          summariesWarmed += 1;
          if (sumRes.headers.get("X-ReaderPod-Cache") === "HIT") {
            summaryCacheHits += 1;
          }
        }
      } catch {
        // Non-fatal: continue warming remaining stages
      }
    })
  );

  // Stage 3: Full-article translation pre-warming is OFF by default (on-demand viewport
  // translation still caches into R2). Enable only when explicitly requested.
  let translatedBlocks = 0;
  let translationCacheHits = 0;

  if (options?.includeTranslation === true) {
    const translatable = textBlocks.filter((b) => TRANSLATABLE_BLOCK_TYPES.has(b.block_type));
    for (let i = 0; i < translatable.length; i += TRANSLATION_BATCH_SIZE) {
      const chunk = translatable.slice(i, i + TRANSLATION_BATCH_SIZE);
      try {
        const trReq = new Request("https://internal.readerpod/v1/translations/blocks", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            target_language: PREWARM_TRANSLATION_TARGET_LANG,
            blocks: chunk.map((b) => ({ locator_id: b.locator_id, text: b.plain_text })),
          }),
        });
        const trRes = await handlers.translate(trReq);
        if (trRes.ok) {
          const trJson = (await trRes.json()) as {
            translations?: unknown[];
            cache_hits?: number;
          };
          translatedBlocks += Array.isArray(trJson.translations) ? trJson.translations.length : chunk.length;
          translationCacheHits += typeof trJson.cache_hits === "number" ? trJson.cache_hits : 0;
        }
      } catch {
        // Non-fatal: continue remaining batches
      }
    }
  }

  // Stage 4: Pre-warm FULL-ARTICLE TTS audio (default iOS voice Aria / fish_audio) for every spoken block
  let ttsBlocksWarmed = 0;
  let ttsCacheHits = 0;

  if (!options?.skipTts) {
    const spoken = textBlocks
      .filter((b) => SPOKEN_BLOCK_TYPES.has(b.block_type))
      .slice(0, MAX_TTS_BLOCKS_PER_ARTICLE);

    let cursor = 0;
    const worker = async () => {
      while (cursor < spoken.length) {
        const idx = cursor;
        cursor += 1;
        const block = spoken[idx];
        try {
          const ttsReq = new Request("https://internal.readerpod/v1/reader-audio/audio/synthesize", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({
              text: block.plain_text.slice(0, 3800),
              provider: DEFAULT_PREWARM_TTS_PROVIDER,
              voice_id: DEFAULT_PREWARM_TTS_VOICE_ID,
            }),
          });
          const ttsRes = await handlers.synthesizeTts(ttsReq);
          if (ttsRes.ok) {
            ttsBlocksWarmed += 1;
            if (ttsRes.headers.get("X-ReaderPod-Cache") === "HIT") {
              ttsCacheHits += 1;
            }
            // Drain body so Cloudflare Worker fetch streams close cleanly
            await ttsRes.arrayBuffer();
          }
        } catch {
          // Non-fatal: continue warming remaining paragraphs
        }
      }
    };

    const workers = Array.from({ length: Math.min(TTS_CONCURRENCY, spoken.length) }, () => worker());
    await Promise.all(workers);
  }

  // Record completion marker in R2 so cron skips already-warmed articles for 24h
  if (bucket) {
    const key = await prewarmMarkerKey(url);
    try {
      await bucket.put(
        key,
        JSON.stringify({
          url,
          title: extracted.title || "",
          total_blocks: textBlocks.length,
          summaries_warmed: summariesWarmed,
          translated_blocks: translatedBlocks,
          tts_blocks_warmed: ttsBlocksWarmed,
          warmed_at: Date.now(),
        }),
        { httpMetadata: { contentType: "application/json; charset=utf-8" } }
      );
    } catch {
      // Ignore marker write error
    }
  }

  return {
    url,
    status: "warmed",
    title: extracted.title,
    extractCache,
    totalBlocks: textBlocks.length,
    summariesWarmed,
    summaryCacheHits,
    translatedBlocks,
    translationCacheHits,
    ttsBlocksWarmed,
    ttsCacheHits,
    durationMs: Date.now() - startedAt,
  };
}
