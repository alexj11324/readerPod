import { validateSafePublicHttpUrl } from "./url-safety";

const GOOGLE_NEWS_USER_AGENT =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15";

export interface GoogleNewsDecodeResult {
  targetUrl: string | null;
  reason?: string;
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

export async function decodeGoogleNewsTargetFromHtml(
  html: string,
  sourceUrl: string,
  fetchFn: typeof fetch = globalThis.fetch
): Promise<GoogleNewsDecodeResult> {
  const dataMatch = /<c-wiz\b[^>]*\bdata-p=["']([^"']+)["']/i.exec(html);
  if (!dataMatch) return { targetUrl: null, reason: "google_news_missing_decoding_params" };
  let requestParts: unknown[];
  try {
    const encoded = decodeBasicHtmlEntities(dataMatch[1]).replace(/%\.@\./, '["garturlreq",');
    const parsed = JSON.parse(encoded) as unknown;
    if (!Array.isArray(parsed) || parsed.length < 8) {
      return { targetUrl: null, reason: "google_news_invalid_decoding_params" };
    }
    requestParts = [...parsed.slice(0, -6), ...parsed.slice(-2)];
  } catch {
    return { targetUrl: null, reason: "google_news_invalid_decoding_params" };
  }

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 5_000);
  try {
    const payload = JSON.stringify([[
      ["Fbv4je", JSON.stringify(requestParts), "null", "generic"],
    ]]);
    const resp = await fetchFn("https://news.google.com/_/DotsSplashUi/data/batchexecute", {
      method: "POST",
      signal: controller.signal,
      headers: {
        "User-Agent": GOOGLE_NEWS_USER_AGENT,
        "Content-Type": "application/x-www-form-urlencoded;charset=UTF-8",
        Accept: "*/*",
      },
      body: `f.req=${encodeURIComponent(payload)}`,
    });
    if (!resp.ok) return { targetUrl: null, reason: `google_news_decode_http_${resp.status}` };
    const text = await resp.text();
    const jsonStart = text.indexOf("[");
    if (jsonStart < 0) return { targetUrl: null, reason: "google_news_decode_invalid_response" };
    const rows = JSON.parse(text.slice(jsonStart)) as unknown;
    const inner = Array.isArray(rows) ? rows[0]?.[2] : null;
    if (typeof inner !== "string") return { targetUrl: null, reason: "google_news_decode_invalid_response" };
    const decoded = JSON.parse(inner) as unknown;
    const target = Array.isArray(decoded) && decoded[0] === "garturlres" && typeof decoded[1] === "string"
      ? decoded[1]
      : null;
    if (!target) return { targetUrl: null, reason: "google_news_decode_missing_target" };
    const validated = validateSafePublicHttpUrl(target, sourceUrl);
    if (!validated.ok || validated.url.hostname.toLowerCase() === "news.google.com") {
      return { targetUrl: null, reason: "google_news_decode_unsafe_target" };
    }
    return { targetUrl: validated.url.toString() };
  } catch (err) {
    return {
      targetUrl: null,
      reason: err instanceof Error && err.name === "AbortError" ? "google_news_decode_timeout" : "google_news_decode_error",
    };
  } finally {
    clearTimeout(timer);
  }
}

export async function resolveGoogleNewsArticleUrl(
  articleUrl: string,
  fetchFn: typeof fetch = globalThis.fetch
): Promise<GoogleNewsDecodeResult> {
  const validated = validateSafePublicHttpUrl(articleUrl);
  if (!validated.ok || !isGoogleNewsArticleUrl(validated.url.toString())) {
    return { targetUrl: null, reason: "google_news_invalid_wrapper_url" };
  }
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
    if (!resp.ok) return { targetUrl: null, reason: `google_news_wrapper_http_${resp.status}` };
    const html = (await resp.text()).slice(0, 768_000);
    return await decodeGoogleNewsTargetFromHtml(html, validated.url.toString(), fetchFn);
  } catch (err) {
    return {
      targetUrl: null,
      reason: err instanceof Error && err.name === "AbortError" ? "google_news_wrapper_timeout" : "google_news_wrapper_error",
    };
  } finally {
    clearTimeout(timer);
  }
}
