// Tiny, exact exceptions to the signed ReaderPod product boundary. Each
// non-public service/input exception continues into its *existing* verifier.
// An application bearer, provider signature and worker secret do not confer
// the same authority and never substitute for each other.
const serviceEndpoints = new Set([
  "GET /v1/health", "HEAD /v1/health", "GET /v1/health/deep",
  "POST /v1/extended/internal/newsletters/inbound",
  "POST /v1/sync/billing/webhooks/revenuecat",
]);
const workerEndpoints = new Set([
  "POST /v1/email/send-template",
  "POST /v1/authors/upsert", "POST /v1/publishers/upsert",
  "GET /v1/internal/feeds/due", "POST /v1/internal/imports/process",
  "GET /v1/authors/cold-start/run", "POST /v1/authors/cold-start/run",
  "GET /v1/discover/catalog/source-directory", "GET /v1/discover/catalog/source-states",
  "GET /v1/discover/catalog/author-feeds", "GET /v1/discover/catalog/author-pending",
  "POST /v1/discover/catalog/author-arrivals", "POST /v1/discover/catalog/reading-candidates",
  "POST /v1/discover/catalog/editorial-backfill", "POST /v1/discover/catalog/upsert-batch",
  "POST /v1/discover/catalog/viewport-history",
]);
const erasureReceipt = /^\/v1\/sync\/account\/erasure-requests\/[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;

export function requiresReaderPodProductUser(method: string, path: string) {
  if (path !== "/v1" && !path.startsWith("/v1/")) return false;
  if (serviceEndpoints.has(method + " " + path)) return false;
  // Account erasure revokes the account credential. Its one-purpose
  // independently verified recovery receipt remains the authority here.
  return method !== "GET" || !erasureReceipt.test(path);
}

export function isReaderPodWorkerService(method: string, path: string, query: URLSearchParams) {
  if (workerEndpoints.has(method + " " + path)) return true;
  if (method === "POST" && /^\/v1\/internal\/feeds\/[0-9a-f-]{36}\/poll$/.test(path)) return true;
  return method === "GET" && path === "/v1/discover/feed" && (
    query.get("refresh")?.trim().toLowerCase() === "catalog" ||
    ["1","true"].includes(query.get("force_sync") ?? "")
  );
}

// The deliberately supported personal-token contract is account Library
// listing. Token management and interactive app routes require a Clerk session.
export function readerPodPersonalTokenAccess(method: string, path: string, scopes: readonly string[] | undefined) {
  return method === "GET" && (path === "/v1/library" || path === "/v1/library/items")
    && Boolean(scopes?.includes("read"));
}

// These routes can serve cached media, build a response, or touch an origin
// before Django route auth. Their verified Clerk session also needs the same
// linked active account authority that ordinary Django routes check directly.
const localAccountReads = new Set([
  "/v1/discover/feed", "/v1/discover/related", "/v1/email/preview",
  "/v1/reader-audio/audio/voices", "/v1/reader-audio/voices",
  "/v1/translations/blocks/capabilities",
]);
const localAccountWrites = new Set([
  "/v1/discover/reading-events", "/v1/discover/signals", "/v1/discovery/search",
  "/v1/reader-audio/audio/transcribe", "/v1/stt/transcribe",
  "/v1/reader-audio/audio/synthesize", "/v1/tts", "/v1/library/imports",
  "/v1/extract", "/v1/feeds/fetch", "/v1/entities/resolve",
  "/v1/translations/blocks", "/v1/translations/blocks/stream",
  "/v1/translations/blocks/stable", "/v1/translations/blocks/stable/stream",
  "/v1/co-reader/co-reader/ask", "/v1/co-reader/co-reader/summary",
  "/v1/ai/coreader/ask", "/v1/ai/coreader/summary",
]);
export function readerPodLocalProductNeedsActiveOwner(method: string, path: string) {
  // This retired alias returns its established typed hold with no reads or
  // forwarding. Keep the existing signed-only fence but don't call Django.
  if (method === "GET" && path === "/v1/integrations/forwarding/inbox") return false;
  if (path.startsWith("/v1/integrations/") &&
      path !== "/v1/integrations/gmail" && !path.startsWith("/v1/integrations/gmail/")) return true;
  if ((method === "GET" || method === "HEAD") &&
      (path.startsWith("/v1/authors/") || path.startsWith("/v1/publishers/"))) return true;
  if (method === "GET" && localAccountReads.has(path)) return true;
  return method === "POST" && (localAccountWrites.has(path) ||
    path === "/v1/authors/batch" || path === "/v1/authors/enrich" || path === "/v1/publishers/brand/enrich");
}

export function productSignInRequired() {
  return Response.json({code:"sign_in_required"}, {status:401, headers:{
    "WWW-Authenticate":"Bearer", "Cache-Control":"private, no-store", Vary:"Authorization",
  }});
}

// A signed product response must not be replayable by a shared HTTP cache
// using an uncredentialed URL. The content store remains behind the same gate.
export function privateReaderPodProductResponse(request: Request, response: Response) {
  let path: string;
  try { path = decodeURIComponent(new URL(request.url).pathname).replace(/\/+$/, ""); }
  catch { return response; }
  const privateReceipt = request.method === "GET" && erasureReceipt.test(path);
  if (!privateReceipt && !requiresReaderPodProductUser(request.method, path)) return response;
  const headers = new Headers(response.headers);
  const noTransform = (headers.get("Cache-Control") || "").split(",")
    .some(directive => directive.trim().toLowerCase() === "no-transform");
  headers.set("Cache-Control", noTransform ? "private, no-store, no-transform" : "private, no-store");
  headers.delete("CDN-Cache-Control");
  headers.delete("Cloudflare-CDN-Cache-Control");
  const vary = (headers.get("Vary") || "").split(",").map(value => value.trim()).filter(Boolean);
  if (!vary.some(value => value.toLowerCase() === "authorization" || value === "*")) vary.push("Authorization");
  headers.set("Vary", vary.join(", "));
  return new Response(response.body, {status:response.status, statusText:response.statusText, headers});
}
