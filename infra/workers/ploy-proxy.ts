// Public marketing pages use the shared, atomic static build. A small legacy Ploy compatibility path remains for previously published assets/services.

import { handleSeoMetaRoute, isSeoMetaRoute } from "./seo-meta";
import { ALL_SEO_PAGES, findSeoPage } from "./seo-pages";
import type { SeoPageEntry } from "./seo-types";
import { marketingPageKey, isMarketingAsset, marketingNotFoundKey, serveMarketingAsset, type MarketingAssets } from "./marketing-assets";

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
  webCheckoutListed = false,
  marketingAssets?: MarketingAssets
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
    normalizedPath === "/" || isVersionedLegalPage || isSeoMetaPath || isSeoContentPath;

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
  if (publicRead && isSeoMetaPath) {
    const metaResponse = handleSeoMetaRoute(normalizedPath, seoPages);
    if (metaResponse) return toHeadIfNeeded(request.method, metaResponse);
  }
  if (incomingUrl.origin !== PUBLIC_SITE_ORIGIN) return new Response(null,{status:404});
  if (publicRead && (normalizedPath === "/" || isVersionedLegalPage || isSeoContentPath)) {
    const key=marketingPageKey(normalizedPath,webCheckoutListed);
    if(!key)return new Response("Marketing artifact unavailable",{status:503,headers:{"Cache-Control":"no-store"}});
    return serveMarketingAsset(marketingAssets,key,request.method);
  }
  if(publicRead && isMarketingAsset(incomingUrl.pathname))return serveMarketingAsset(marketingAssets,incomingUrl.pathname,request.method);
  // Only known prior marketing integrations/assets; no arbitrary Ploy HTML fallback.
  const legacy=publicRead&&["/_p/v1.js","/_p/script.js","/_ploy_static/_astro/site-footer.CVLN6gly.css","/_ploy_static/_astro/client.SaWFFlwU.js","/_ploy_static/_astro/page.DVjPWO1H.js","/_ploy_static/_astro/page.L9deajzs.js"].includes(incomingUrl.pathname)||request.method==="POST"&&["/_ploy/ingest","/_ploy/form-submit","/_ploy/forms/submit"].includes(incomingUrl.pathname);
  if(!legacy)return publicRead?serveMarketingAsset(marketingAssets,marketingNotFoundKey(),request.method,404):new Response(null,{status:404});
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
    return new Response("Upstream site temporarily unavailable", { status: 502 });
  } finally {
    clearTimeout(timer);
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
  if (responseHeaders.get("content-type")?.toLowerCase().includes("text/html")) return new Response("Legacy integration unavailable", {status:502});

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
    const rewritten = rewritePloyOriginText(rawText, ployOrigin, publicOrigin);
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
