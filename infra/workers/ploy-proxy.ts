// Transparent reverse proxy from https://getreaderpod.app -> Ploy production origin
// while keeping all backend/API routes (/v1/*, /admin/*, /health, /.well-known/*) on the Cloudflare Worker.

import { handlePublicSiteRoute } from "./legal-pages";
import { enrichHomepageHtml, handleSeoMetaRoute, isSeoMetaRoute } from "./seo-meta";
import { ALL_SEO_PAGES, findSeoPage, handleSeoContentRoute } from "./seo-pages";
import type { SeoPageEntry } from "./seo-types";

export const DEFAULT_PLOY_SITE_ORIGIN = "https://my-site-267c9698.ploy.build";
export const PUBLIC_SITE_ORIGIN = "https://getreaderpod.app";
const PLOY_PROXY_TIMEOUT_MS = 8_000;

export function isBackendReservedPath(pathname: string): boolean {
  const collapsed = pathname.replace(/\/{2,}/g, "/");
  return (
    collapsed === "/health" ||
    collapsed === "/v1" ||
    collapsed.startsWith("/v1/") ||
    collapsed === "/admin" ||
    collapsed.startsWith("/admin/") ||
    collapsed.startsWith("/.well-known/")
  );
}

function isRewritableTextContentType(contentType: string): boolean {
  const lower = contentType.toLowerCase();
  return (
    lower.includes("text/html") ||
    lower.includes("application/xml") ||
    lower.includes("text/xml") ||
    lower.includes("text/plain")
  );
}

export function rewritePloyOriginText(body: string, ployOrigin: string, publicOrigin: string): string {
  const cleanPloy = ployOrigin.replace(/\/+$/, "");
  const cleanPublic = publicOrigin.replace(/\/+$/, "");
  let result = body.split(cleanPloy).join(cleanPublic);
  try {
    const ployHost = new URL(cleanPloy).host;
    const publicHost = new URL(cleanPublic).host;
    if (ployHost && publicHost && ployHost !== publicHost) {
      result = result.split(ployHost).join(publicHost);
    }
  } catch {
    // ignore malformed URL
  }
  return result;
}

function toHeadIfNeeded(method: string, response: Response): Response {
  return method === "HEAD"
    ? new Response(null, { status: response.status, headers: response.headers })
    : response;
}

export async function handlePloySiteProxy(
  request: Request,
  ployOriginRaw?: string,
  fetchImpl: typeof fetch = fetch,
  seoPages: readonly SeoPageEntry[] = ALL_SEO_PAGES,
  webCheckoutListed = false
): Promise<Response> {
  const incomingUrl = new URL(request.url);
  const publicRead = request.method === "GET" || request.method === "HEAD";

  // Consolidate www.getreaderpod.app onto the canonical apex domain in a single hop.
  if (incomingUrl.hostname.toLowerCase() === "www.getreaderpod.app") {
    const target = new URL(incomingUrl.href);
    target.protocol = "https:";
    target.hostname = "getreaderpod.app";
    target.port = "";
    return Response.redirect(target.href, publicRead ? 301 : 308);
  }

  // App Review and the signed app must read the exact same versioned legal & support
  // disclosures (/privacy, /terms, /support) without stale marketing-origin drift.
  // First-party technical SEO endpoints (/robots.txt, /sitemap*, /llms*.txt) and SEO/AEO
  // editorial pages are also served directly from the Worker.
  const normalizedPath =
    incomingUrl.pathname.length > 1
      ? incomingUrl.pathname.replace(/\/+$/, "")
      : incomingUrl.pathname;
  const isVersionedLegalPage =
    normalizedPath === "/privacy" ||
    normalizedPath === "/terms" ||
    normalizedPath === "/support";
  const isSeoMetaPath = isSeoMetaRoute(normalizedPath);
  const isSeoContentPath =
    normalizedPath !== "/" && findSeoPage(normalizedPath, seoPages) !== undefined;
  const isFirstPartySlashNormalized =
    isVersionedLegalPage || isSeoMetaPath || isSeoContentPath;

  if (publicRead && (incomingUrl.origin === PUBLIC_SITE_ORIGIN || incomingUrl.origin === "http://getreaderpod.app")) {
    const normalizePath = isFirstPartySlashNormalized && incomingUrl.pathname !== normalizedPath;
    if (incomingUrl.protocol === "http:" || normalizePath) {
      incomingUrl.protocol = "https:";
      if (normalizePath) incomingUrl.pathname = normalizedPath;
      return Response.redirect(incomingUrl.href, 308);
    }
  }
  if (incomingUrl.origin === PUBLIC_SITE_ORIGIN && normalizedPath === "/membership") {
    const headers = { "Cache-Control": "no-store" };
    return publicRead && webCheckoutListed
      ? new Response(null, { status: 302, headers: { ...headers, Location: "https://app.getreaderpod.app/membership" } })
      : new Response(null, { status: 404, headers });
  }
  if (publicRead && isVersionedLegalPage) {
    const page = handlePublicSiteRoute(normalizedPath, webCheckoutListed);
    if (page) {
      return toHeadIfNeeded(request.method, page);
    }
  }
  if (publicRead && isSeoMetaPath) {
    const metaResponse = handleSeoMetaRoute(normalizedPath, seoPages);
    if (metaResponse) {
      return toHeadIfNeeded(request.method, metaResponse);
    }
  }
  if (publicRead && isSeoContentPath) {
    const seoResponse = handleSeoContentRoute(normalizedPath, seoPages);
    if (seoResponse) {
      return toHeadIfNeeded(request.method, seoResponse);
    }
  }
  // The finite editorial directory is owned by the public Worker, never the Ploy fallback.
  if (publicRead && incomingUrl.origin === PUBLIC_SITE_ORIGIN &&
      (normalizedPath === "/reading-lists" || normalizedPath.startsWith("/reading-lists/"))) {
    return new Response(null, { status: 404, headers: { "Cache-Control": "no-store" } });
  }
  const ployOrigin = (ployOriginRaw || DEFAULT_PLOY_SITE_ORIGIN).trim().replace(/\/+$/, "");
  const publicOrigin =
    incomingUrl.hostname === "getreaderpod.app" || incomingUrl.hostname === "www.getreaderpod.app"
      ? `${incomingUrl.protocol}//${incomingUrl.host}`
      : PUBLIC_SITE_ORIGIN;

  const upstreamUrl = new URL(incomingUrl.pathname + incomingUrl.search, ployOrigin);

  const forwardHeaders = new Headers();
  const passthroughHeaders = [
    "accept",
    "accept-language",
    "content-type",
    "if-none-match",
    "if-modified-since",
    "range",
    "referer",
    "user-agent",
    "cookie",
  ];
  // Intentionally omit `Origin` when proxying to *.ploy.build so Ploy's analytics &
  // visitor-enrichment endpoints do not reject beacons due to an origin mismatch.
  for (const name of passthroughHeaders) {
    const val = request.headers.get(name);
    if (val) forwardHeaders.set(name, val);
  }

  const clientIp =
    (request.headers.get("CF-Connecting-IP") || "").trim() ||
    (request.headers.get("X-Forwarded-For") || "").split(",")[0]?.trim() ||
    "";
  if (clientIp) {
    forwardHeaders.set("X-Forwarded-For", clientIp);
    forwardHeaders.set("X-Real-IP", clientIp);
  }
  forwardHeaders.set("X-Forwarded-Host", incomingUrl.host);
  forwardHeaders.set("X-Forwarded-Proto", incomingUrl.protocol.replace(":", ""));

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), PLOY_PROXY_TIMEOUT_MS);

  let upstreamResponse: Response;
  try {
    const hasBody = request.method !== "GET" && request.method !== "HEAD";
    upstreamResponse = await fetchImpl(upstreamUrl.toString(), {
      method: request.method,
      headers: forwardHeaders,
      body: hasBody ? request.body : undefined,
      redirect: "manual",
      signal: controller.signal,
    });
  } catch {
    clearTimeout(timer);
    const fallback =
      request.method === "GET" || request.method === "HEAD"
        ? handlePublicSiteRoute(incomingUrl.pathname)
        : null;
    if (fallback) {
      if (request.method === "HEAD") {
        return new Response(null, { status: fallback.status, headers: fallback.headers });
      }
      return fallback;
    }
    return new Response("Upstream site temporarily unavailable", { status: 502 });
  } finally {
    clearTimeout(timer);
  }

  if (upstreamResponse.status >= 500 && (request.method === "GET" || request.method === "HEAD")) {
    const fallback = handlePublicSiteRoute(incomingUrl.pathname);
    if (fallback) {
      if (request.method === "HEAD") {
        return new Response(null, { status: fallback.status, headers: fallback.headers });
      }
      return fallback;
    }
  }

  const responseHeaders = new Headers();
  const ployHost = (() => {
    try {
      return new URL(ployOrigin).host;
    } catch {
      return "";
    }
  })();

  upstreamResponse.headers.forEach((value, key) => {
    const lowerKey = key.toLowerCase();
    // Skip hop-by-hop headers, upstream-domain cookies, and upstream X-Robots-Tag
    // (so disabling indexing on the Ploy origin subdomain never leaks noindex onto getreaderpod.app).
    if (
      lowerKey === "transfer-encoding" ||
      lowerKey === "content-length" ||
      lowerKey === "content-encoding" ||
      lowerKey === "x-robots-tag"
    ) {
      return;
    }
    if (lowerKey === "set-cookie" && ployHost && value.toLowerCase().includes("ploy.build")) {
      return;
    }
    if (lowerKey === "location") {
      responseHeaders.set(key, rewritePloyOriginText(value, ployOrigin, publicOrigin));
      return;
    }
    responseHeaders.append(key, value);
  });
  responseHeaders.set("X-ReaderPod-Site-Origin", "ploy");

  if (request.method === "HEAD" || upstreamResponse.status === 304) {
    return new Response(null, {
      status: upstreamResponse.status,
      statusText: upstreamResponse.statusText,
      headers: responseHeaders,
    });
  }

  const contentType = responseHeaders.get("content-type") || "";
  if (isRewritableTextContentType(contentType)) {
    const rawText = await upstreamResponse.text();
    let rewritten = rewritePloyOriginText(rawText, ployOrigin, publicOrigin);
    if (
      (incomingUrl.pathname === "/" || incomingUrl.pathname === "") &&
      upstreamResponse.status === 200 &&
      contentType.toLowerCase().includes("text/html")
    ) {
      rewritten = enrichHomepageHtml(rewritten);
    }
    return new Response(rewritten, {
      status: upstreamResponse.status,
      statusText: upstreamResponse.statusText,
      headers: responseHeaders,
    });
  }

  return new Response(upstreamResponse.body, {
    status: upstreamResponse.status,
    statusText: upstreamResponse.statusText,
    headers: responseHeaders,
  });
}
