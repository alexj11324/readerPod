// Product routes are signed by default; these APIs already own a different trust boundary.
const PRIVATE_SERVICE_PREFIXES = ["/v1/internal/", "/v1/discover/catalog/"];
const SERVICE_WRITES = new Set([
  "/v1/sync/billing/webhooks/revenuecat", "/v1/extended/internal/newsletters/inbound",
  "/v1/extended/extensions/imports", "/v1/email/send-template", "/v1/authors/cold-start/run",
  "/v1/authors/upsert", "/v1/publishers/upsert",
]);
const ERASURE_RECEIPT = /^\/v1\/sync\/account\/erasure-requests\/[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/i;

export const OWNER_SESSION_PATH = "/v1/internal/accounts/product-session";
export const OWNER_SESSION_CAPABILITY = "readerpod-existing-owner-v1";

export function isSignedProductRoute(method: string, path: string): boolean {
  if (path !== "/v1" && !path.startsWith("/v1/")) return false;
  if (PRIVATE_SERVICE_PREFIXES.some(prefix => path.startsWith(prefix))) return false;
  if ((method === "GET" || method === "HEAD") &&
      (path === "/v1/health" || path === "/v1/health/deep")) return false;
  if (method === "GET" && (path === "/v1/integrations/gmail/callback" ||
      path === "/v1/authors/cold-start/catalog-candidates" || path === "/v1/authors/cold-start/run" ||
      ERASURE_RECEIPT.test(path))) return false;
  return !(method === "POST" && SERVICE_WRITES.has(path));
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
  const assetAge = artwork && response.ok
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
