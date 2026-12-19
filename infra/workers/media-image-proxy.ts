/**
 * ReaderPod Authenticated SSRF-Hardened Media Image Proxy (`GET /v1/media/image?url=...&ref=...`)
 *
 * Defense-in-depth fallback for iOS when direct client fetch hits strict anti-hotlink / geo /
 * cross-domain Referer CDNs (e.g. `cdnfile.sspai.com`, `picx.zhimg.com`, `i0.hdslb.com`, `mmbiz.qpic.cn`).
 *
 * Security & Cost Guarantees:
 * - Fail-closed authentication: caller MUST provide a verified authenticated Clerk session
 *   (enforced both by Worker product-access gate AND explicit handler guard).
 * - SSRF-hardened: validates `url`, optional `ref`, and every redirect hop (`redirect: "manual"`,
 *   max 5 hops) via `isSafePublicHttpUrl` and rejects embedded credentials.
 * - Strict MIME allowlist: rejects any upstream response whose `Content-Type` is not `image/*`
 *   (excluding `image/svg+xml` to eliminate active script payloads).
 * - Hard 10 MB streaming cap via `readBoundedBytes`.
 * - Forwards validated `Referer` + browser `User-Agent`, returns `Cache-Control: private, max-age=86400`.
 */

import { readBoundedBytes } from "./bounded-body";
import { resolveSafeRequestId } from "./feed-fetch";
import { isSafePublicHttpUrl } from "./feed-parser";

export const MEDIA_IMAGE_MAX_BYTES = 10 * 1024 * 1024;
const MEDIA_IMAGE_TIMEOUT_MS = 12_000;
const MEDIA_IMAGE_MAX_REDIRECTS = 5;
const MEDIA_IMAGE_BROWSER_UA =
  "Mozilla/5.0 (iPhone; CPU iPhone OS 18_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.4 Mobile/15E148 Safari/604.1";

export interface MediaImageProxyOptions {
  authenticatedUserId?: string;
}

function isSafeNoCredPublicHttpUrl(rawUrl: string): boolean {
  if (!isSafePublicHttpUrl(rawUrl)) return false;
  try {
    const parsed = new URL(rawUrl);
    if (parsed.username || parsed.password) return false;
    return true;
  } catch {
    return false;
  }
}

function isAllowedImageContentType(rawContentType: string | null): boolean {
  if (!rawContentType) return false;
  const mime = rawContentType.split(";")[0].trim().toLowerCase();
  if (!mime.startsWith("image/")) return false;
  // Block SVG scriptable payloads through the binary image proxy.
  if (mime === "image/svg+xml") return false;
  return true;
}

function jsonError(
  status: number,
  code: string,
  message: string,
  requestId: string
): Response {
  return Response.json(
    { code, message, request_id: requestId },
    {
      status,
      headers: {
        "Cache-Control": "private, no-store",
        "X-Request-Id": requestId,
        Vary: "Authorization",
      },
    }
  );
}

/**
 * `GET /v1/media/image?url=<encoded>&ref=<encoded>`
 */
export async function handleMediaImageProxy(
  request: Request,
  options: MediaImageProxyOptions = {}
): Promise<Response> {
  const requestId = resolveSafeRequestId(request);

  if (request.method !== "GET" && request.method !== "HEAD") {
    return jsonError(405, "method_not_allowed", "Only GET and HEAD are supported.", requestId);
  }

  // Fail-closed auth check: never proxy arbitrary images for anonymous callers.
  const userId = (options.authenticatedUserId || "").trim();
  if (!userId) {
    return Response.json(
      { code: "UNAUTHORIZED", message: "Authenticated Clerk session required.", request_id: requestId },
      {
        status: 401,
        headers: {
          "WWW-Authenticate": "Bearer",
          "Cache-Control": "private, no-store",
          "X-Request-Id": requestId,
          Vary: "Authorization",
        },
      }
    );
  }

  const reqUrl = new URL(request.url);
  const rawTargetUrl = (reqUrl.searchParams.get("url") || "").trim();
  if (!rawTargetUrl) {
    return jsonError(400, "missing_url", "Query parameter `url` is required.", requestId);
  }
  if (!isSafeNoCredPublicHttpUrl(rawTargetUrl)) {
    return jsonError(422, "unsafe_url", "Image URL must be a safe public http(s) URL.", requestId);
  }

  const rawRef = (reqUrl.searchParams.get("ref") || "").trim();
  let validatedReferer: string | null = null;
  if (rawRef) {
    if (!isSafeNoCredPublicHttpUrl(rawRef)) {
      return jsonError(422, "unsafe_referer", "Referer URL must be a safe public http(s) URL.", requestId);
    }
    validatedReferer = rawRef;
  }

  let currentUrl = rawTargetUrl;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), MEDIA_IMAGE_TIMEOUT_MS);

  try {
    let upstream: Response | null = null;

    for (let hop = 0; hop <= MEDIA_IMAGE_MAX_REDIRECTS; hop += 1) {
      const headers = new Headers({
        "User-Agent": MEDIA_IMAGE_BROWSER_UA,
        Accept: "image/avif,image/webp,image/apng,image/jpeg,image/png,image/*;q=0.8,*/*;q=0.5",
      });
      if (validatedReferer) {
        headers.set("Referer", validatedReferer);
      }

      const resp = await fetch(currentUrl, {
        method: request.method === "HEAD" ? "HEAD" : "GET",
        headers,
        redirect: "manual",
        signal: controller.signal,
      });

      if (resp.status >= 300 && resp.status < 400) {
        const location = resp.headers.get("Location");
        await resp.body?.cancel().catch(() => {});
        if (!location) {
          return jsonError(502, "upstream_redirect_error", "Upstream redirect missing Location header.", requestId);
        }
        let resolvedNext: string;
        try {
          resolvedNext = new URL(location, currentUrl).toString();
        } catch {
          return jsonError(422, "unsafe_redirect", "Upstream redirect target is malformed.", requestId);
        }
        if (!isSafeNoCredPublicHttpUrl(resolvedNext)) {
          return jsonError(422, "unsafe_redirect", "Upstream redirected to a restricted or non-public address.", requestId);
        }
        currentUrl = resolvedNext;
        if (hop === MEDIA_IMAGE_MAX_REDIRECTS) {
          return jsonError(502, "too_many_redirects", "Upstream image exceeded redirect limit.", requestId);
        }
        continue;
      }

      upstream = resp;
      break;
    }

    if (!upstream) {
      return jsonError(502, "upstream_error", "Failed to fetch upstream image.", requestId);
    }

    if (upstream.status < 200 || upstream.status >= 300) {
      await upstream.body?.cancel().catch(() => {});
      const mappedStatus = upstream.status === 404 ? 404 : upstream.status === 429 ? 429 : 502;
      return jsonError(
        mappedStatus,
        "upstream_http_error",
        `Upstream image origin returned HTTP ${upstream.status}.`,
        requestId
      );
    }

    const contentType = upstream.headers.get("Content-Type");
    if (!isAllowedImageContentType(contentType)) {
      await upstream.body?.cancel().catch(() => {});
      return jsonError(
        415,
        "unsupported_media_type",
        "Upstream response did not return an allowed image/* Content-Type.",
        requestId
      );
    }

    const declaredLenHeader = upstream.headers.get("Content-Length");
    if (declaredLenHeader) {
      const declaredBytes = Number.parseInt(declaredLenHeader, 10);
      if (Number.isFinite(declaredBytes) && declaredBytes > MEDIA_IMAGE_MAX_BYTES) {
        await upstream.body?.cancel().catch(() => {});
        return jsonError(
          413,
          "payload_too_large",
          `Image exceeded maximum allowed size of ${MEDIA_IMAGE_MAX_BYTES} bytes.`,
          requestId
        );
      }
    }

    const responseHeaders = new Headers({
      "Content-Type": contentType!.split(";")[0].trim().toLowerCase(),
      "Cache-Control": "private, max-age=86400",
      "X-Content-Type-Options": "nosniff",
      "X-Request-Id": requestId,
      Vary: "Authorization",
    });

    if (request.method === "HEAD") {
      if (declaredLenHeader && /^\d+$/.test(declaredLenHeader.trim())) {
        responseHeaders.set("Content-Length", declaredLenHeader.trim());
      }
      await upstream.body?.cancel().catch(() => {});
      return new Response(null, { status: 200, headers: responseHeaders });
    }

    // Read up to MEDIA_IMAGE_MAX_BYTES + 1 bytes so oversized chunked streams fail closed with 413.
    const bytes = await readBoundedBytes(upstream, MEDIA_IMAGE_MAX_BYTES + 1, MEDIA_IMAGE_TIMEOUT_MS);
    if (bytes.byteLength > MEDIA_IMAGE_MAX_BYTES) {
      return jsonError(
        413,
        "payload_too_large",
        `Image exceeded maximum allowed size of ${MEDIA_IMAGE_MAX_BYTES} bytes.`,
        requestId
      );
    }
    if (bytes.byteLength === 0) {
      return jsonError(502, "empty_image", "Upstream returned an empty image body.", requestId);
    }

    const bodyBuffer = bytes.buffer.slice(
      bytes.byteOffset,
      bytes.byteOffset + bytes.byteLength
    ) as ArrayBuffer;
    responseHeaders.set("Content-Length", String(bytes.byteLength));
    return new Response(bodyBuffer, { status: 200, headers: responseHeaders });
  } catch (err) {
    const isAbort =
      err instanceof Error &&
      (err.name === "AbortError" ||
        err.message.toLowerCase().includes("abort") ||
        err.message.toLowerCase().includes("timeout"));
    return jsonError(
      isAbort ? 504 : 502,
      isAbort ? "upstream_timeout" : "upstream_network_error",
      isAbort ? "Upstream image request timed out." : "Failed to fetch upstream image.",
      requestId
    );
  } finally {
    clearTimeout(timer);
  }
}
