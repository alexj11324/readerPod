import { validateSafePublicHttpUrl } from "./url-safety";

const GOOGLE_NEWS_USER_AGENT =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15";

const GOOGLE_NEWS_BATCHEXECUTE_URL = "https://news.google.com/_/DotsSplashUi/data/batchexecute";
const GOOGLE_NEWS_GARTURLREQ_CONTEXT = [
  ["X", "X", ["X", "X"], null, null, 1, 1, "US:en", null, 1, null, null, null, null, null, 0, 1],
  "X",
  "X",
  1,
  [1, 1, 1],
  1,
  1,
  null,
  0,
  0,
  null,
  0,
];

export interface GoogleNewsDecodeResult {
  targetUrl: string | null;
  reason?: string;
  cacheHit?: boolean;
}

interface PreparedGoogleNewsDecodeRequest {
  articleUrl: string;
  requestPayload: unknown[];
}

function decodeBasicHtmlEntities(raw: string): string {
  return raw
    .replace(/&amp;/gi, "&")
    .replace(/&quot;/gi, '"')
    .replace(/&#39;|&apos;/gi, "'")
    .replace(/&lt;/gi, "<")
    .replace(/&gt;/gi, ">")
    .trim();
}

export function isGoogleNewsArticleUrl(rawUrl: string): boolean {
  try {
    const url = new URL(rawUrl);
    return url.hostname.toLowerCase() === "news.google.com" && /^\/(?:rss\/)?(?:articles|read)\/[^/]+/i.test(url.pathname);
  } catch {
    return false;
  }
}

function googleNewsArticleId(rawUrl: string): string | null {
  try {
    const url = new URL(rawUrl);
    const match = /^\/(?:rss\/)?(?:articles|read)\/([^/?#]+)/i.exec(url.pathname);
    return match?.[1] || null;
  } catch {
    return null;
  }
}

function decodeBase64UrlToBytes(value: string): Uint8Array | null {
  try {
    const padded = value.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (value.length % 4)) % 4);
    const binary = atob(padded);
    const bytes = new Uint8Array(binary.length);
    for (let index = 0; index < binary.length; index += 1) bytes[index] = binary.charCodeAt(index);
    return bytes;
  } catch {
    return null;
  }
}

export function decodeGoogleNewsArticleUrlDirect(articleUrl: string): string | null {
  const articleId = googleNewsArticleId(articleUrl);
  if (!articleId) return null;
  const bytes = decodeBase64UrlToBytes(articleId);
  if (!bytes || bytes.length < 4) return null;
  let start = 0;
  let end = bytes.length;
  if (bytes[0] === 0x08 && bytes[1] === 0x13 && bytes[2] === 0x22) start = 3;
  if (bytes[end - 3] === 0xd2 && bytes[end - 2] === 0x01 && bytes[end - 1] === 0x00) end -= 3;
  if (start >= end) return null;
  let length = 0;
  let shift = 0;
  let cursor = start;
  let lengthByte = 0;
  do {
    if (cursor >= end || shift > 28) return null;
    lengthByte = bytes[cursor];
    length |= (lengthByte & 0x7f) << shift;
    cursor += 1;
    shift += 7;
  } while ((lengthByte & 0x80) !== 0);
  const payloadStart = cursor;
  const payloadEnd = payloadStart + length;
  if (payloadStart >= payloadEnd || payloadEnd > end) return null;
  const decoded = new TextDecoder("utf-8", { fatal: false }).decode(bytes.slice(payloadStart, payloadEnd));
  if (!/^https?:\/\//i.test(decoded)) return null;
  const validated = validateSafePublicHttpUrl(decoded);
  if (!validated.ok || validated.url.hostname.toLowerCase() === "news.google.com") return null;
  return validated.url.toString();
}

function parseLegacyGoogleNewsDataParams(html: string): unknown[] | null {
  const dataMatch = /<c-wiz\b[^>]*\bdata-p=["']([^"']+)["']/i.exec(html);
  if (!dataMatch) return null;
  try {
    const encoded = decodeBasicHtmlEntities(dataMatch[1]).replace(/%\.@\./, '["garturlreq",');
    const parsed = JSON.parse(encoded) as unknown;
    if (!Array.isArray(parsed) || parsed.length < 8) return null;
    return [...parsed.slice(0, -6), ...parsed.slice(-2)];
  } catch {
    return null;
  }
}

export function parseGoogleNewsDecodeParamsFromHtml(
  html: string,
  articleUrl: string
): { requestPayload: unknown[] } | null {
  const signature = /data-n-a-sg=["']([^"']+)["']/i.exec(html)?.[1];
  const timestamp = /data-n-a-ts=["']([^"']+)["']/i.exec(html)?.[1];
  const articleId = googleNewsArticleId(articleUrl);
  if (signature && timestamp && articleId) {
    return {
      requestPayload: [
        "garturlreq",
        GOOGLE_NEWS_GARTURLREQ_CONTEXT,
        articleId,
        /^\d+$/.test(timestamp) ? Number(timestamp) : timestamp,
        signature,
      ],
    };
  }
  const legacy = parseLegacyGoogleNewsDataParams(html);
  return legacy ? { requestPayload: legacy } : null;
}

export async function fetchGoogleNewsDecodeParams(
  articleUrl: string,
  fetchFn: typeof fetch = globalThis.fetch
): Promise<{ prepared?: PreparedGoogleNewsDecodeRequest; result?: GoogleNewsDecodeResult }> {
  const validated = validateSafePublicHttpUrl(articleUrl);
  if (!validated.ok || !isGoogleNewsArticleUrl(validated.url.toString())) {
    return { result: { targetUrl: null, reason: "google_news_invalid_wrapper_url" } };
  }
  const directTarget = decodeGoogleNewsArticleUrlDirect(validated.url.toString());
  if (directTarget) return { result: { targetUrl: directTarget, cacheHit: false } };
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 5_000);
  try {
    const resp = await fetchFn(validated.url.toString(), {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": GOOGLE_NEWS_USER_AGENT,
        Accept: "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1",
      },
    });
    if (!resp.ok) return { result: { targetUrl: null, reason: `google_news_wrapper_http_${resp.status}` } };
    const html = (await resp.text()).slice(0, 768_000);
    const parsed = parseGoogleNewsDecodeParamsFromHtml(html, validated.url.toString());
    if (!parsed) return { result: { targetUrl: null, reason: "google_news_missing_decoding_params" } };
    return { prepared: { articleUrl: validated.url.toString(), requestPayload: parsed.requestPayload } };
  } catch (err) {
    return {
      result: {
        targetUrl: null,
        reason: err instanceof Error && err.name === "AbortError" ? "google_news_wrapper_timeout" : "google_news_wrapper_error",
      },
    };
  } finally {
    clearTimeout(timer);
  }
}

function parseGoogleNewsBatchexecuteRows(text: string): unknown[][] {
  const rows: unknown[][] = [];
  for (const line of text.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed.startsWith("[")) continue;
    try {
      const parsed = JSON.parse(trimmed) as unknown;
      if (Array.isArray(parsed)) rows.push(...parsed.filter((row): row is unknown[] => Array.isArray(row)));
    } catch {
      // Length-prefixed batchexecute chunks and trailing byte-count lines are not JSON arrays.
    }
  }
  return rows;
}

function parseGoogleNewsBatchexecutePairs(text: string): Array<{ requestId: string | null; targetUrl: string }> {
  const rows = parseGoogleNewsBatchexecuteRows(text);
  const pairs: Array<{ requestId: string | null; targetUrl: string }> = [];
  for (const row of rows) {
    if (!Array.isArray(row) || row.length < 3) continue;
    if (row[0] !== "wrb.fr" && row[1] !== "Fbv4je") continue;
    let payload = row[2] as unknown;
    if (typeof payload === "string") {
      try {
        payload = JSON.parse(payload);
      } catch {
        continue;
      }
    }
    if (!Array.isArray(payload) || payload[0] !== "garturlres" || typeof payload[1] !== "string") continue;
    let requestId: string | null = null;
    for (const cell of [...row.slice(3)].reverse()) {
      if (cell !== null && cell !== undefined) {
        requestId = String(cell);
        break;
      }
    }
    pairs.push({ requestId, targetUrl: payload[1] });
  }
  return pairs;
}

export async function decodeGoogleNewsTargetsBatch(
  requests: ReadonlyArray<PreparedGoogleNewsDecodeRequest>,
  sourceUrl: string,
  fetchFn: typeof fetch = globalThis.fetch
): Promise<GoogleNewsDecodeResult[]> {
  if (requests.length === 0) return [];
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 8_000);
  try {
    const envelopes = requests.map((request) => [
      "Fbv4je",
      JSON.stringify(request.requestPayload),
      null,
      "generic",
    ]);
    const payload = JSON.stringify([envelopes]);
    const resp = await fetchFn(GOOGLE_NEWS_BATCHEXECUTE_URL, {
      method: "POST",
      signal: controller.signal,
      headers: {
        "User-Agent": GOOGLE_NEWS_USER_AGENT,
        "Content-Type": "application/x-www-form-urlencoded;charset=UTF-8",
        Accept: "*/*",
      },
      body: `f.req=${encodeURIComponent(payload)}`,
    });
    if (!resp.ok) {
      return requests.map(() => ({ targetUrl: null, reason: `google_news_decode_http_${resp.status}` }));
    }
    const text = await resp.text();
    const pairs = parseGoogleNewsBatchexecutePairs(text);
    const byRequestId = new Map(
      pairs
        .filter((pair) => pair.requestId !== null && /^\d+$/.test(pair.requestId))
        .map((pair) => [pair.requestId as string, pair.targetUrl])
    );
    const orderedTargets = pairs.map((pair) => pair.targetUrl);
    return requests.map((_request, index) => {
      let target = byRequestId.get(String(index)) || null;
      if (!target && byRequestId.size === 0 && orderedTargets.length === requests.length && orderedTargets.length > index) {
        target = orderedTargets[index];
      }
      if (!target && requests.length === 1 && orderedTargets.length === 1) {
        target = orderedTargets[0];
      }
      if (!target) return { targetUrl: null, reason: "google_news_decode_missing_target" };
      const validated = validateSafePublicHttpUrl(target, sourceUrl);
      if (!validated.ok || validated.url.hostname.toLowerCase() === "news.google.com") {
        return { targetUrl: null, reason: "google_news_decode_unsafe_target" };
      }
      return { targetUrl: validated.url.toString() };
    });
  } catch (err) {
    const reason = err instanceof Error && err.name === "AbortError" ? "google_news_decode_timeout" : "google_news_decode_error";
    return requests.map(() => ({ targetUrl: null, reason }));
  } finally {
    clearTimeout(timer);
  }
}

export async function decodeGoogleNewsTargetFromHtml(
  html: string,
  sourceUrl: string,
  fetchFn: typeof fetch = globalThis.fetch
): Promise<GoogleNewsDecodeResult> {
  const parsed = parseGoogleNewsDecodeParamsFromHtml(html, sourceUrl);
  if (!parsed) return { targetUrl: null, reason: "google_news_missing_decoding_params" };
  return (await decodeGoogleNewsTargetsBatch([{ articleUrl: sourceUrl, requestPayload: parsed.requestPayload }], sourceUrl, fetchFn))[0];
}

export async function resolveGoogleNewsArticleUrl(
  articleUrl: string,
  fetchFn: typeof fetch = globalThis.fetch
): Promise<GoogleNewsDecodeResult> {
  const prepared = await fetchGoogleNewsDecodeParams(articleUrl, fetchFn);
  if (prepared.result) return prepared.result;
  if (!prepared.prepared) return { targetUrl: null, reason: "google_news_missing_decoding_params" };
  return (await decodeGoogleNewsTargetsBatch([prepared.prepared], articleUrl, fetchFn))[0];
}
