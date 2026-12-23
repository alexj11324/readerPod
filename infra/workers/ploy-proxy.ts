// Transparent reverse proxy from https://getreaderpod.app -> Ploy production origin
// while keeping all backend/API routes (/v1/*, /admin/*, /health, /.well-known/*) on the Cloudflare Worker.

import { handlePublicSiteRoute } from "./legal-pages";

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

function configuredPloyOrigin(raw?: string): URL | null {
  try {
    const url = new URL(raw?.trim() ?? "");
    return url.protocol === "https:" && !url.username && !url.password && url.pathname === "/" &&
      !url.search && !url.hash ? url : null;
  } catch {
    return null;
  }
}

function builtInPage(path: string, method: string): Response | null {
  if (method !== "GET" && method !== "HEAD") return null;
  const page = handlePublicSiteRoute(path);
  return page && method === "HEAD" ? new Response(null, { status: page.status, headers: page.headers }) : page;
}

export async function handlePloySiteProxy(
  request: Request,
  ployOriginRaw?: string,
  fetchImpl: typeof fetch = fetch
): Promise<Response> {
  const incomingUrl = new URL(request.url);
  // App Review and the signed app must read the exact same versioned legal & support
  // disclosures (/privacy, /terms, /support) without stale marketing-origin drift.
  // Keep all other marketing site paths (including /) on their existing Ploy origin.
  const normalizedPath = incomingUrl.pathname.replace(/\/+$/, "");
  const isVersionedLegalPage =
    normalizedPath === "/privacy" ||
    normalizedPath === "/terms" ||
    normalizedPath === "/support";
  const publicRead = request.method === "GET" || request.method === "HEAD";
  if (publicRead && (incomingUrl.origin === PUBLIC_SITE_ORIGIN || incomingUrl.origin === "http://getreaderpod.app")) {
    const normalizePath = isVersionedLegalPage && incomingUrl.pathname !== normalizedPath;
    if (incomingUrl.protocol === "http:" || normalizePath) {
      incomingUrl.protocol = "https:";
      if (normalizePath) incomingUrl.pathname = normalizedPath;
      return Response.redirect(incomingUrl.href, 308);
    }
  }
  if (isVersionedLegalPage) {
    const page = builtInPage(normalizedPath, request.method);
    if (page) return page;
  }
  const upstreamUrl = configuredPloyOrigin(ployOriginRaw);
  if (!upstreamUrl) {
    return builtInPage(incomingUrl.pathname, request.method) ?? new Response(
      request.method === "HEAD" ? null : "Upstream site not configured",
      { status: 503, headers: { "Cache-Control": "no-store" } }
    );
  }
  const ployOrigin = upstreamUrl.origin;
  upstreamUrl.pathname = incomingUrl.pathname;
  upstreamUrl.search = incomingUrl.search;
  const publicOrigin =
    incomingUrl.hostname === "getreaderpod.app" || incomingUrl.hostname === "www.getreaderpod.app"
      ? `${incomingUrl.protocol}//${incomingUrl.host}`
      : PUBLIC_SITE_ORIGIN;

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
    return builtInPage(incomingUrl.pathname, request.method) ?? new Response(
      request.method === "HEAD" ? null : "Upstream site temporarily unavailable",
      { status: 502 }
    );
  } finally {
    clearTimeout(timer);
  }

  if (upstreamResponse.status >= 500) {
    const fallback = builtInPage(incomingUrl.pathname, request.method);
    if (fallback) return fallback;
  }

  const responseHeaders = new Headers();

  upstreamResponse.headers.forEach((value, key) => {
    const lowerKey = key.toLowerCase();
    // Skip hop-by-hop and upstream-domain cookies (e.g. Cloudflare __cf_bm for ploy.build)
    if (
      lowerKey === "transfer-encoding" ||
      lowerKey === "content-length" ||
      lowerKey === "content-encoding"
    ) {
      return;
    }
    if (lowerKey === "set-cookie" && value.toLowerCase().includes("ploy.build")) {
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
