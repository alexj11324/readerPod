// Product routes are signed by default; these APIs already own a different trust boundary.
const PRIVATE_SERVICE_PREFIXES = ["/v1/internal/", "/v1/discover/catalog/"];
const SERVICE_WRITES = new Set([
  "/v1/sync/billing/webhooks/revenuecat", "/v1/extended/internal/newsletters/inbound",
  "/v1/extended/extensions/imports", "/v1/email/send-template", "/v1/authors/cold-start/run",
  "/v1/authors/upsert", "/v1/publishers/upsert",
]);
const ERASURE_RECEIPT = /^\/v1\/sync\/account\/erasure-requests\/[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/i;
const EXTENSION_HIGHLIGHT_ITEM = /^\/v1\/extended\/extensions\/highlights\/[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/i;
const EXTENSION_LIBRARY_ITEM = /^\/v1\/extended\/extensions\/items\/[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/i;

export const OWNER_SESSION_PATH = "/v1/internal/accounts/product-session";
export const OWNER_SESSION_CAPABILITY = "readerpod-existing-owner-v1";
export const PRODUCT_ADMISSION_CACHE_TTL_MS = 60_000;
const PRODUCT_ADMISSION_CACHE_MAX_ENTRIES = 4_096;

interface PositiveAdmissionEntry {
  readonly expiresAtMs: number;
}

const positiveProductAdmissionCache = new Map<string, PositiveAdmissionEntry>();

function admissionCacheKey(
  subject: string,
  releasePairMode: string,
  expectedArtifact: string
): string {
  return `${subject}\u0000${releasePairMode}\u0000${expectedArtifact}`;
}

export function readPositiveProductAdmissionCache(
  subject: string,
  releasePairMode: string,
  expectedArtifact: string,
  nowMs: number = Date.now()
): boolean {
  const key = admissionCacheKey(subject, releasePairMode, expectedArtifact);
  const entry = positiveProductAdmissionCache.get(key);
  if (!entry) return false;
  if (entry.expiresAtMs <= nowMs || entry.expiresAtMs - nowMs > PRODUCT_ADMISSION_CACHE_TTL_MS) {
    positiveProductAdmissionCache.delete(key);
    return false;
  }
  return true;
}

export function writePositiveProductAdmissionCache(
  subject: string,
  releasePairMode: string,
  expectedArtifact: string,
  nowMs: number = Date.now(),
  ttlMs: number = PRODUCT_ADMISSION_CACHE_TTL_MS
): void {
  if (!subject || ttlMs <= 0) return;
  const boundedTtl = Math.min(ttlMs, PRODUCT_ADMISSION_CACHE_TTL_MS);
  const key = admissionCacheKey(subject, releasePairMode, expectedArtifact);
  if (
    positiveProductAdmissionCache.size >= PRODUCT_ADMISSION_CACHE_MAX_ENTRIES &&
    !positiveProductAdmissionCache.has(key)
  ) {
    const oldestKey = positiveProductAdmissionCache.keys().next().value;
    if (oldestKey !== undefined) {
      positiveProductAdmissionCache.delete(oldestKey);
    }
  }
  positiveProductAdmissionCache.set(key, { expiresAtMs: nowMs + boundedTtl });
}

export function invalidateProductAdmissionCache(subject?: string): void {
  if (!subject) {
    positiveProductAdmissionCache.clear();
    return;
  }
  const prefix = `${subject}\u0000`;
  for (const key of [...positiveProductAdmissionCache.keys()]) {
    if (key.startsWith(prefix)) {
      positiveProductAdmissionCache.delete(key);
    }
  }
}

export function resetProductAdmissionCacheForTests(): void {
  positiveProductAdmissionCache.clear();
}

function normalizeProductPath(path: string): string {
  const collapsed = path.replace(/\/{2,}/g, "/").replace(/\/+$/, "");
  return collapsed || "/";
}

export function isAccountErasureOrRevocationRoute(method: string, path: string): boolean {
  const upper = method.toUpperCase();
  const normalized = normalizeProductPath(path);
  if (
    normalized === "/v1/sync/account/erasure-requests" ||
    normalized.startsWith("/v1/sync/account/erasure-requests/")
  ) {
    return upper !== "GET" && upper !== "HEAD";
  }
  if (normalized === "/v1/accounts" || normalized.startsWith("/v1/accounts/")) {
    return upper === "DELETE" || upper === "POST" || upper === "PUT" || upper === "PATCH";
  }
  if (normalized === "/v1/users/me" || normalized.startsWith("/v1/users/")) {
    return upper === "DELETE";
  }
  return false;
}

/**
 * Direct-Clerk-JWT-only routes (ADR-0925 erasure, enrollment setup, and /v1/mcp) must
 * NEVER receive a delegated `X-ReaderPod-Api-User-Id` header for Clerk Bearer sessions.
 */
export function shouldForwardVerifiedSubjectToDjango(path: string): boolean {
  const normalized = normalizeProductPath(path);
  if (
    normalized === "/v1/sync/account/erasure-requests" ||
    normalized.startsWith("/v1/sync/account/erasure-requests/")
  ) {
    return false;
  }
  if (normalized === "/v1/mcp" || normalized.startsWith("/v1/mcp/")) {
    return false;
  }
  if (normalized === "/v1/users/session/initialize") {
    return false;
  }
  return true;
}

const LIBRARY_REEXTRACT_ROUTE_RE =
  /^\/v1\/library\/items\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\/reextract$/i;
const FEED_SUBSCRIPTION_REFRESH_ROUTE_RE =
  /^\/v1\/feeds\/subscriptions\/[^/]+\/refresh$/i;

/**
 * Returns true ONLY for signed product routes that forward directly to Django without
 * performing any Edge R2 cache, AI, origin fetch, or external provider work beforehand.
 * Django's own `ClerkBearerAuth` (`active_product_profile`) enforces the identical
 * existing-owner + non-erased check on the single forwarded hop.
 */
export function isDirectDjangoProxyRoute(method: string, path: string): boolean {
  const upper = method.toUpperCase();
  const normalized = normalizeProductPath(path);
  if (normalized === "/v1/library" || normalized === "/v1/extended/exports/integrations") {
    return upper === "GET";
  }
  if (normalized === "/v1/library/imports" && upper === "POST") return false;
  if (normalized === "/v1/feeds/subscriptions" && upper === "POST") return false;
  if (upper === "POST" && FEED_SUBSCRIPTION_REFRESH_ROUTE_RE.test(normalized)) return false;
  if (upper === "POST" && LIBRARY_REEXTRACT_ROUTE_RE.test(normalized)) return false;
  if (
    normalized === "/v1/quota/me" ||
    normalized === "/v1/email/preview" ||
    normalized === "/v1/translations/blocks" ||
    normalized === "/v1/translations/blocks/stream" ||
    normalized === "/v1/co-reader/co-reader/ask" ||
    normalized === "/v1/ai/coreader/ask" ||
    normalized === "/v1/ai/folio/chat" ||
    normalized === "/v1/co-reader/co-reader/summary" ||
    normalized === "/v1/ai/coreader/summary" ||
    normalized === "/v1/folio/memory" ||
    normalized === "/v1/folio/memory/distill" ||
    normalized === "/v1/mcp" ||
    normalized.startsWith("/v1/hn/") ||
    normalized === "/v1/reader-audio/audio/synthesize" ||
    normalized === "/v1/tts" ||
    normalized === "/v1/reader-audio/audio/voices" ||
    normalized === "/v1/reader-audio/voices" ||
    /^\/v1\/reader-audio\/(?:audio\/)?voices\/[^/]+\/preview$/.test(normalized) ||
    normalized === "/v1/stt/transcribe" ||
    normalized === "/v1/reader-audio/audio/transcribe" ||
    normalized.startsWith("/v1/authors/") ||
    normalized.startsWith("/v1/publishers/") ||
    normalized === "/v1/entities/resolve" ||
    normalized === "/v1/extract" ||
    normalized === "/v1/feeds/fetch" ||
    normalized === "/v1/feeds/directory" ||
    normalized === "/v1/feeds/directory/refresh" ||
    normalized === "/v1/feeds/resolve" ||
    normalized === "/v1/media/image" ||
    normalized === "/v1/articles/classify" ||
    normalized.startsWith("/v1/integrations/") ||
    normalized === "/v1/discovery/search" ||
    normalized.startsWith("/v1/discover/") ||
    normalized === "/v1/extended/newsletters/inbox" ||
    /^\/v1\/extended\/exports\/integrations\/(?:notion|kindle)(?:\/trigger)?$/.test(normalized) ||
    normalized.startsWith("/v1/ops/")
  ) {
    return false;
  }
  return normalized.startsWith("/v1/");
}

export function isExtensionApiPath(path: string): boolean {
  const normalized = normalizeProductPath(path);
  return normalized === "/v1/extended/extensions" || normalized.startsWith("/v1/extended/extensions/");
}

export function isExtensionBearerRoute(method: string, path: string): boolean {
  const upper = method.toUpperCase();
  const normalized = normalizeProductPath(path);
  if (
    upper === "POST" &&
    (normalized === "/v1/extended/extensions/imports" ||
      normalized === "/v1/extended/extensions/oauth/token" ||
      normalized === "/v1/extended/extensions/oauth/revoke" ||
      normalized === "/v1/extended/extensions/highlights")
  ) {
    return true;
  }
  if (
    upper === "GET" &&
    (normalized === "/v1/extended/extensions/me" ||
      normalized === "/v1/extended/extensions/lookup" ||
      normalized === "/v1/extended/extensions/highlights")
  ) {
    return true;
  }
  if ((upper === "PATCH" || upper === "DELETE") && EXTENSION_HIGHLIGHT_ITEM.test(normalized)) {
    return true;
  }
  if (upper === "PATCH" && EXTENSION_LIBRARY_ITEM.test(normalized)) {
    return true;
  }
  return false;
}

export function isSignedProductRoute(method: string, path: string): boolean {
  const upper = method.toUpperCase();
  if (upper === "OPTIONS") return false;
  const normalized = normalizeProductPath(path);
  if (normalized !== "/v1" && !normalized.startsWith("/v1/")) return false;
  if (PRIVATE_SERVICE_PREFIXES.some(prefix => normalized.startsWith(prefix))) return false;
  if (isExtensionBearerRoute(upper, normalized)) return false;
  if ((upper === "GET" || upper === "HEAD") &&
      (normalized === "/v1/health" || normalized === "/v1/health/deep")) return false;
  if (upper === "GET" && (normalized === "/v1/integrations/gmail/callback" ||
      normalized === "/v1/authors/cold-start/catalog-candidates" || normalized === "/v1/authors/cold-start/run" ||
      ERASURE_RECEIPT.test(normalized))) return false;
  return !(upper === "POST" && SERVICE_WRITES.has(normalized));
}

export function isRetiredCatalogRefresh(path: string, url: URL): boolean {
  if (path !== "/v1/discover/feed" && !path.startsWith("/v1/discover/sections/")) return false;
  return (url.searchParams.get("refresh") || "").trim().toLowerCase() === "catalog" ||
    url.searchParams.get("force_sync") === "1" || url.searchParams.get("force_sync") === "true";
}

export function isProductOperatorRequest(method: string, path: string, url: URL): boolean {
  if (method === "GET" && (path === "/v1/email/preview" || isRetiredCatalogRefresh(path, url))) return true;
  // The existing author & live feed-directory refresh services still independently check the Worker secret.
  if (method === "POST" && (path === "/v1/authors/enrich" || path === "/v1/feeds/directory/refresh")) return true;
  // Internal token administration retains its own existing per-owner service contract.
  if ((method === "GET" || method === "POST") && path === "/v1/integrations/tokens") return true;
  return method === "DELETE" && /^\/v1\/integrations\/tokens\/[^/]+$/.test(path);
}

export function hideSignedProductFromSharedCaches(response: Response, path: string): Response {
  const headers = new Headers(response.headers);
  const artwork = path.startsWith("/v1/authors/avatar/") || path.startsWith("/v1/publishers/asset/");
  const directives = (headers.get("Cache-Control") || "").split(",").map(part => part.trim());
  const assetAge = artwork && (response.ok || response.status === 304)
    ? directives.filter(part => /^(?:max-age=[0-9]+|immutable|no-store)$/i.test(part)) : [];
  const directoryCacheable = path === "/v1/feeds/directory" && response.ok &&
    !directives.some(part => /^no-store$/i.test(part));
  const directoryDirectives = directoryCacheable
    ? [
        directives.find(part => /^max-age=[0-9]+$/i.test(part)) ?? "max-age=300",
        directives.find(part => /^stale-while-revalidate=[0-9]+$/i.test(part)) ?? "stale-while-revalidate=3600",
      ]
    : [];
  const retainedCache = assetAge.length ? assetAge : directoryDirectives;
  const streamDirectives = directives.filter(part => /^(?:no-cache|no-transform)$/i.test(part));
  headers.set("Cache-Control", ["private", ...(retainedCache.length ? retainedCache : ["no-store"]), ...streamDirectives].join(", "));
  const vary = headers.get("Vary");
  if (!vary?.split(",").some(value => /^(?:authorization|\*)$/i.test(value.trim()))) {
    headers.set("Vary", vary ? vary + ", Authorization" : "Authorization");
  }
  return new Response(response.body, {status: response.status, statusText: response.statusText, headers});
}

export function hasExistingOwnerReceipt(response: Response | null): boolean {
  if (!response || response.status !== 204 ||
      response.headers.get("X-ReaderPod-Product-Admission") !== OWNER_SESSION_CAPABILITY) return false;
  const cache = (response.headers.get("Cache-Control") || "").split(",").map(part => part.trim().toLowerCase());
  return cache.includes("private") && cache.includes("no-store") && !cache.includes("public");
}
