import { getContainer } from "@cloudflare/containers";
import { isStagingEnvironment, type StagingIsolationEnv } from "./staging-r2-overlay";

export const DJANGO_PRIMARY_CONTAINER_INSTANCE = "primary" as const;
export const DJANGO_INTERACTIVE_POOL = ["primary", "replica-1", "replica-2"] as const;
export const DJANGO_AUTHOR_SYNC_CONTAINER_INSTANCE = "author-sync" as const;
export const DJANGO_AUTHOR_SYNC_FALLBACK_INSTANCE = "replica-1" as const;
export const DJANGO_ALL_CONTAINER_INSTANCES = [
  ...DJANGO_INTERACTIVE_POOL,
  DJANGO_AUTHOR_SYNC_CONTAINER_INSTANCE,
] as const;

const CAPACITY_ERROR_PATTERN =
  /max_instances|maximum number of running container instances|no container instance|capacity|too many instances|instance limit/i;
const CONTAINER_START_FAILURE_PATTERN = /^Failed to start container:/i;
const TRANSIENT_CONTAINER_PROXY_FAILURE_PATTERN =
  /^(?:Container suddenly disconnected, try again|Error proxying request to container:)/i;
const INSTANCE_PINNED_PROBE_PATHS = new Set([
  "/v1/internal/release-ready",
  "/v1/health",
  "/v1/health/deep",
]);

export function selectAuthorSyncContainerInstance(
  env?: Pick<StagingIsolationEnv, "READERPOD_ENVIRONMENT">
): string {
  // Staging configures `max_instances: 1` (`infra/wrangler.staging.jsonc`); keep all traffic pinned to "primary".
  if (env && isStagingEnvironment(env)) {
    return DJANGO_PRIMARY_CONTAINER_INSTANCE;
  }
  return DJANGO_AUTHOR_SYNC_CONTAINER_INSTANCE;
}

/**
 * Resolves the fallback container instance for a primary selection in `DJANGO_INTERACTIVE_POOL`.
 * Returns `null` in staging (`max_instances: 1`) and for instance-pinned health/readiness probes.
 */
export function selectInteractiveDjangoFallbackInstance(
  primaryInstance: string,
  pathname = "",
  env?: Pick<StagingIsolationEnv, "READERPOD_ENVIRONMENT">
): string | null {
  if (env && isStagingEnvironment(env)) {
    return null;
  }
  if (pathname && INSTANCE_PINNED_PROBE_PATHS.has(pathname)) {
    return null;
  }
  return primaryInstance === DJANGO_PRIMARY_CONTAINER_INSTANCE
    ? DJANGO_INTERACTIVE_POOL[1]
    : DJANGO_PRIMARY_CONTAINER_INSTANCE;
}

let workflowDjangoPoolCursor = 0;

/**
 * Selects a workflow-safe `(primaryInstance, fallbackInstance)` pair from
 * `DJANGO_INTERACTIVE_POOL` so background workflows distribute across the Django
 * container pool with automatic capacity fallback (pinned to `"primary"` in staging
 * where `max_instances: 1`).
 */
export function selectWorkflowDjangoContainerPool(
  env?: Pick<StagingIsolationEnv, "READERPOD_ENVIRONMENT">
): { primaryInstance: string; fallbackInstance: string | null } {
  if (env && isStagingEnvironment(env)) {
    return {
      primaryInstance: DJANGO_PRIMARY_CONTAINER_INSTANCE,
      fallbackInstance: null,
    };
  }
  const primaryInstance =
    DJANGO_INTERACTIVE_POOL[workflowDjangoPoolCursor % DJANGO_INTERACTIVE_POOL.length];
  workflowDjangoPoolCursor = (workflowDjangoPoolCursor + 1) % DJANGO_INTERACTIVE_POOL.length;
  return {
    primaryInstance,
    fallbackInstance: selectInteractiveDjangoFallbackInstance(primaryInstance, "", env),
  };
}

export function resetWorkflowDjangoContainerPoolCursorForTests(): void {
  workflowDjangoPoolCursor = 0;
}

export function isContainerCapacityText(text: string): boolean {
  return CAPACITY_ERROR_PATTERN.test(text);
}

export function isContainerCapacityError(error: unknown): boolean {
  return error instanceof Error && isContainerCapacityText(error.message);
}

export function isUpstreamTimeoutError(error: unknown): boolean {
  if (error instanceof Error) {
    const msg = error.message.toLowerCase();
    return (
      error.name === "TimeoutError" ||
      error.name === "AbortError" ||
      msg.includes("abort") ||
      msg.includes("timeout")
    );
  }
  if (typeof DOMException !== "undefined" && error instanceof DOMException) {
    return error.name === "AbortError" || error.name === "TimeoutError";
  }
  return false;
}

const STREAMING_CONTENT_TYPE_PREFIXES = ["audio/", "video/"] as const;
const STREAMING_CONTENT_TYPE_SUBSTRINGS = [
  "text/event-stream",
  "application/octet-stream",
  "application/pdf",
] as const;

export function isStreamingContainerResponse(upstream: Response): boolean {
  if (upstream.status === 101) {
    return true;
  }
  const contentType = (upstream.headers.get("content-type") || "").toLowerCase();
  if (!contentType) {
    return false;
  }
  return (
    STREAMING_CONTENT_TYPE_PREFIXES.some((prefix) => contentType.startsWith(prefix)) ||
    STREAMING_CONTENT_TYPE_SUBSTRINGS.some((sub) => contentType.includes(sub))
  );
}

/**
 * Buffers non-streaming container responses inside the DO before returning across RPC
 * so `@cloudflare/containers`' internal `IdentityTransformStream` `pipeTo()` finishes
 * cleanly and `decrementInflight()` fires synchronously.
 */
export async function bufferContainerProxyResponse(
  upstream: Response,
  options: { preserveStreaming?: boolean } = {}
): Promise<Response> {
  if (options.preserveStreaming && isStreamingContainerResponse(upstream)) {
    return upstream;
  }
  const body = await upstream.arrayBuffer();
  const responseHeaders = new Headers(upstream.headers);
  responseHeaders.delete("transfer-encoding");
  const isNullBodyStatus =
    upstream.status === 204 || upstream.status === 205 || upstream.status === 304;
  return new Response(isNullBodyStatus ? null : body, {
    status: upstream.status,
    statusText: upstream.statusText,
    headers: responseHeaders,
  });
}

/**
 * Drains a small control/sync response body without canceling the RPC stream prematurely,
 * preventing spurious `outcome: "canceled"` events on container Durable Objects.
 */
export async function drainContainerResponseBody(response: Response): Promise<void> {
  if (!response.body) {
    return;
  }
  await response.arrayBuffer().catch(() => undefined);
}

type ContainerFailureKind = "capacity" | "transient_proxy";

async function classifyNonJsonContainerFailure(
  response: Response
): Promise<ContainerFailureKind | null> {
  if (
    response.status === 502 &&
    response.headers.get("X-ReaderPod-Container-Error") === "unavailable"
  ) {
    return "transient_proxy";
  }
  if (response.status !== 500 && response.status !== 503) {
    return null;
  }
  const contentType = (response.headers.get("content-type") || "").toLowerCase();
  if (contentType.includes("application/json")) {
    return null;
  }
  const bodyText = (await response.clone().text().catch(() => "")).trim();
  if (isContainerCapacityText(bodyText) || CONTAINER_START_FAILURE_PATTERN.test(bodyText)) {
    return "capacity";
  }
  if (TRANSIENT_CONTAINER_PROXY_FAILURE_PATTERN.test(bodyText)) {
    return "transient_proxy";
  }
  return null;
}

/**
 * `@cloudflare/containers` `Container.containerFetch()` catches pre-dispatch container
 * startup failures (e.g. `max_instances` exceeded, `no container instance`, or
 * `Failed to start container: ...`) and returns HTTP 500/503 instead of rejecting
 * `fetch()`. Safe to fail over for any HTTP method because Django never received it.
 */
export async function isContainerCapacityResponse(response: Response): Promise<boolean> {
  return (await classifyNonJsonContainerFailure(response)) === "capacity";
}

/**
 * `@cloudflare/containers` `Container.containerFetch()` converts TCP proxy disconnects
 * (`Network connection lost.`) into plain-text HTTP 500 responses (`Container suddenly
 * disconnected, try again` / `Error proxying request to container: ...`), while
 * `DjangoBackendContainer.fetch()` maps thrown proxy errors to 502 with
 * `X-ReaderPod-Container-Error: unavailable`. Fail over only for safe methods (`GET`/`HEAD`).
 */
export async function isTransientContainerProxyFailureResponse(response: Response): Promise<boolean> {
  return (await classifyNonJsonContainerFailure(response)) === "transient_proxy";
}

export interface ContainerStubLike {
  fetch(request: Request): Promise<Response>;
}

export interface FetchDjangoWithCapacityFallbackOptions {
  primaryInstance: string;
  fallbackInstance: string | null;
  makeRequest: () => Request;
  makeFallbackRequest?: () => Request;
  getStub: (instanceName: string) => ContainerStubLike;
  allowNonCapacityGetFallback?: boolean;
  /**
   * Opt-in failover on mid-flight TCP proxy disconnects (`Container suddenly disconnected`) for
   * explicitly idempotent POST endpoints (such as keyed catalog upserts / read-only POST queries).
   */
  allowIdempotentTransientProxyFallback?: boolean;
  isTimeoutError?: (error: unknown) => boolean;
}

export async function fetchDjangoWithCapacityFallback({
  primaryInstance,
  fallbackInstance,
  makeRequest,
  makeFallbackRequest,
  getStub,
  allowNonCapacityGetFallback = false,
  allowIdempotentTransientProxyFallback = false,
  isTimeoutError = () => false,
}: FetchDjangoWithCapacityFallbackOptions): Promise<Response> {
  const canFallback = Boolean(fallbackInstance && fallbackInstance !== primaryInstance);
  const firstRequest = makeRequest();
  const clonedFallback =
    !makeFallbackRequest && canFallback && !firstRequest.bodyUsed ? firstRequest.clone() : null;
  const method = (clonedFallback?.method || firstRequest.method).toUpperCase();
  const isSafeMethod = method === "GET" || method === "HEAD";
  const allowTransientProxyFallback =
    (allowNonCapacityGetFallback && isSafeMethod) || allowIdempotentTransientProxyFallback;

  try {
    const response = await getStub(primaryInstance).fetch(firstRequest);
    if (canFallback && fallbackInstance && (makeFallbackRequest || clonedFallback)) {
      const failureKind = await classifyNonJsonContainerFailure(response);
      if (
        failureKind === "capacity" ||
        (failureKind === "transient_proxy" && allowTransientProxyFallback)
      ) {
        await response.body?.cancel().catch(() => {});
        const retryRequest = makeFallbackRequest ? makeFallbackRequest() : clonedFallback!;
        return getStub(fallbackInstance).fetch(retryRequest);
      }
    }
    return response;
  } catch (error) {
    if (!canFallback || !fallbackInstance || (!makeFallbackRequest && !clonedFallback) || isTimeoutError(error)) {
      throw error;
    }
    if (allowTransientProxyFallback || isContainerCapacityError(error)) {
      const retryRequest = makeFallbackRequest ? makeFallbackRequest() : clonedFallback!;
      return getStub(fallbackInstance).fetch(retryRequest);
    }
    throw error;
  }
}

export function getDjangoContainerStub(
  binding: DurableObjectNamespace<unknown>,
  instanceName: string
): ContainerStubLike {
  return getContainer(binding as never, instanceName);
}

/**
 * Keeps all production `DJANGO_INTERACTIVE_POOL` instances (`primary`, `replica-1`,
 * `replica-2`) warm from the quarter-hour cron so interactive user requests avoid
 * 3–4s cold container boots. Staging (`max_instances: 1`) is skipped cleanly.
 */
export async function warmDjangoInteractivePool(
  env: Pick<StagingIsolationEnv, "READERPOD_ENVIRONMENT"> & {
    DJANGO_BACKEND?: DurableObjectNamespace<unknown>;
  },
  workerSecret?: string,
  options?: { timeoutMs?: number; instances?: ReadonlyArray<string> }
): Promise<{ warmed: number; failed: number }> {
  const binding = env.DJANGO_BACKEND;
  if (!binding || typeof binding.idFromName !== "function" || isStagingEnvironment(env)) {
    return { warmed: 0, failed: 0 };
  }
  const timeoutMs = options?.timeoutMs ?? 15_000;
  const instances = options?.instances ?? DJANGO_INTERACTIVE_POOL;
  const secret = (workerSecret || "").trim();
  const results = await Promise.allSettled(
    instances.map(async (instanceName) => {
      const headers = new Headers();
      if (secret) headers.set("X-Worker-Secret", secret);
      const req = new Request("https://django.readerpod.internal/v1/health", {
        method: "GET",
        headers,
        signal: AbortSignal.timeout(timeoutMs),
      });
      const resp = await getDjangoContainerStub(binding, instanceName).fetch(req);
      await drainContainerResponseBody(resp);
      if (!resp.ok) {
        throw new Error(`django_warm_http_${resp.status}`);
      }
    })
  );
  let warmed = 0;
  let failed = 0;
  for (const r of results) {
    if (r.status === "fulfilled") warmed += 1;
    else failed += 1;
  }
  return { warmed, failed };
}
