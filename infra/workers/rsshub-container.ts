/**
 * Serverless Cloudflare Container for Open-Source RSSHub (Layer 1 Author Discovery & Feed Fetch)
 *
 * Reliability & cost-control architecture:
 *   - Interactive single requests rely on Cloudflare Containers' built-in idle sleep
 *     (`sleepAfter = "60s"`) instead of immediately invoking `this.stop()` after every request.
 *     This prevents mid-shutdown `500 -> 502` races and repeated ~10s cold starts on retries.
 *   - `RssHubContainer.fetch()` forwards to port 1200 and fully buffers the upstream response
 *     body (`await upstream.arrayBuffer()`) so zero unread ReadableStream handles linger open.
 *   - Multi-request background batches (such as `queue()` `author_enrich` batches and directory
 *     sync) still explicitly call `stopRssHubContainer(env)` (`POST /__internal/stop`) in a
 *     `finally` block to tear down an idle container immediately once the batch finishes.
 */

import { Container } from "@cloudflare/containers";
import {
  bufferContainerProxyResponse,
  drainContainerResponseBody,
  isUpstreamTimeoutError,
} from "./django-container";
import type { Env } from "./index";

export const RSSHUB_CONTAINER_PORT = 1200;
export const RSSHUB_CONTAINER_SLEEP_AFTER = "60s";
export const RSSHUB_CONTAINER_INSTANCE_NAME = "primary";
export const RSSHUB_KEEP_WARM_HEADER = "X-RssHub-Keep-Warm";
export const RSSHUB_INTERNAL_STOP_PATH = "/__internal/stop";
export const DEFAULT_CONTAINER_FETCH_TIMEOUT_MS = 28_000;

const RSSHUB_INTERNAL_ORIGIN = "http://rsshub.internal";
const DEFAULT_USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app)";
const DEFAULT_STOP_TIMEOUT_MS = 10_000;

export interface RssHubContainerStub {
  fetch(input: RequestInfo | URL, init?: RequestInit): Promise<Response>;
}

export interface RssHubContainerNamespace {
  idFromName(name: string): DurableObjectId;
  get(id: DurableObjectId): RssHubContainerStub;
}

export interface RssHubContainerBindingEnv {
  RSSHUB_CONTAINER?: RssHubContainerNamespace;
  RSSHUB_KEEP_WARM?: boolean;
}

export interface RssHubContainerFetchOptions {
  keepWarm?: boolean;
  timeoutMs?: number;
  accept?: string;
  userAgent?: string;
  instanceName?: string;
}

export interface RssHubContainerStopOptions {
  instanceName?: string;
  timeoutMs?: number;
}

export type RssHubContainerFetchFailureReason =
  | "unconfigured"
  | "invalid_path"
  | "timeout"
  | "unavailable";

export type RssHubContainerFetchResult =
  | { ok: true; response: Response }
  | { ok: false; reason: RssHubContainerFetchFailureReason };

export class RssHubContainer extends Container<Env> {
  defaultPort = RSSHUB_CONTAINER_PORT;
  sleepAfter = RSSHUB_CONTAINER_SLEEP_AFTER;
  #activeRequests = 0;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.envVars = {
      NODE_ENV: "production",
      PORT: String(RSSHUB_CONTAINER_PORT),
      LISTEN_INADDR_ANY: "1",
      CACHE_TYPE: "memory",
      CACHE_EXPIRE: "300",
      REQUEST_TIMEOUT: "24000",
      DISALLOW_ROBOT: "true",
    };
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);

    // Explicit batch-end shutdown hook: stops the container immediately if idle.
    // Never wakes or starts a stopped container VM.
    if (url.pathname === RSSHUB_INTERNAL_STOP_PATH && request.method.toUpperCase() === "POST") {
      if (this.#activeRequests > 0) {
        return Response.json(
          {
            stopped: false,
            reason: "active_requests",
            active_requests: this.#activeRequests,
          },
          { status: 200, headers: { "Cache-Control": "no-store" } }
        );
      }
      try {
        await this.stop();
      } catch {
        // Container may already be stopped; treat stop as idempotent.
      }
      return Response.json(
        { stopped: true, active_requests: 0 },
        { status: 200, headers: { "Cache-Control": "no-store" } }
      );
    }

    // Strip internal control header before forwarding into RSSHub.
    const forwardHeaders = new Headers(request.headers);
    forwardHeaders.delete(RSSHUB_KEEP_WARM_HEADER);
    const hasBody = request.method !== "GET" && request.method !== "HEAD";
    // Link an explicit AbortController to request.signal and capture forwardRequest inside
    // onIncomingAbort so V8 GC cannot collect forwardRequest.signal via undici's WeakRef chain.
    const forwardController = new AbortController();
    const forwardRequest = new Request(request.url, {
      method: request.method,
      headers: forwardHeaders,
      body: hasBody ? request.body : undefined,
      signal: forwardController.signal,
    });
    const incomingSignal = request.signal;
    const onIncomingAbort = () => {
      void forwardRequest.signal;
      forwardController.abort(incomingSignal?.reason);
    };
    if (incomingSignal) {
      if (incomingSignal.aborted) {
        forwardController.abort(incomingSignal.reason);
      } else {
        incomingSignal.addEventListener("abort", onIncomingAbort, { once: true });
      }
    }

    if (forwardController.signal.aborted) {
      incomingSignal?.removeEventListener("abort", onIncomingAbort);
      return Response.json(
        {
          code: "RSSHUB_CONTAINER_TIMEOUT",
          message: "RSSHub container request aborted before dispatch.",
        },
        {
          status: 504,
          headers: { "Cache-Control": "no-store", "X-ReaderPod-Container-Error": "timeout" },
        }
      );
    }

    this.#activeRequests += 1;
    try {
      const upstream = await this.containerFetch(forwardRequest, this.defaultPort);
      // Fully buffer the upstream response body so zero unread ReadableStream handles
      // linger open against the container (Cloudflare Containers requirement).
      return await bufferContainerProxyResponse(upstream);
    } catch (error) {
      const aborted = forwardController.signal.aborted || isUpstreamTimeoutError(error);
      return Response.json(
        {
          code: aborted ? "RSSHUB_CONTAINER_TIMEOUT" : "RSSHUB_CONTAINER_UNAVAILABLE",
          message: aborted
            ? "RSSHub container request timed out or was aborted."
            : "RSSHub container proxy error.",
        },
        {
          status: aborted ? 504 : 502,
          headers: {
            "Cache-Control": "no-store",
            "X-ReaderPod-Container-Error": aborted ? "timeout" : "unavailable",
          },
        }
      );
    } finally {
      this.#activeRequests = Math.max(0, this.#activeRequests - 1);
      incomingSignal?.removeEventListener("abort", onIncomingAbort);
      // Retain Request instances across the await so WeakRef-backed signals cannot be collected early.
      void request.signal;
      void forwardRequest.signal;
    }
  }
}

export function getRssHubContainerStub(
  binding: RssHubContainerNamespace,
  instanceName: string = RSSHUB_CONTAINER_INSTANCE_NAME
): RssHubContainerStub {
  const objectId = binding.idFromName(instanceName);
  return binding.get(objectId);
}

/**
 * Sends a single GET request to `RssHubContainer` at `path` (e.g. `/api/radar/rules`
 * or `/sspai/index`) and distinguishes request timeout (`reason: "timeout"`) from
 * general container unavailability (`reason: "unavailable"`).
 */
export async function fetchFromRssHubContainerDetailed(
  env: RssHubContainerBindingEnv | undefined,
  path: string,
  options: RssHubContainerFetchOptions = {}
): Promise<RssHubContainerFetchResult> {
  const binding = env?.RSSHUB_CONTAINER;
  if (!binding) return { ok: false, reason: "unconfigured" };

  const trimmedPath = path.trim();
  if (!trimmedPath) return { ok: false, reason: "invalid_path" };
  const normalizedPath = trimmedPath.startsWith("/") ? trimmedPath : `/${trimmedPath}`;
  const targetUrl = `${RSSHUB_INTERNAL_ORIGIN}${normalizedPath}`;
  const timeoutMs = options.timeoutMs ?? DEFAULT_CONTAINER_FETCH_TIMEOUT_MS;
  const keepWarm = options.keepWarm ?? Boolean(env.RSSHUB_KEEP_WARM);

  const headers = new Headers();
  headers.set("User-Agent", options.userAgent ?? DEFAULT_USER_AGENT);
  if (options.accept) {
    headers.set("Accept", options.accept);
  }
  if (keepWarm) {
    headers.set(RSSHUB_KEEP_WARM_HEADER, "1");
  }

  const controller = new AbortController();
  const outboundRequest = new Request(targetUrl, {
    method: "GET",
    headers,
    signal: controller.signal,
  });
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    // Reference outboundRequest inside the live timer closure so V8 GC cannot collect
    // the Request and sever undici's WeakRef-backed AbortSignal propagation chain.
    void outboundRequest.signal;
    controller.abort();
  }, timeoutMs);
  try {
    const stub = getRssHubContainerStub(binding, options.instanceName);
    const response = await stub.fetch(outboundRequest);
    const containerError = response.headers.get("X-ReaderPod-Container-Error");
    if (timedOut || controller.signal.aborted || containerError === "timeout") {
      await drainContainerResponseBody(response);
      return { ok: false, reason: "timeout" };
    }
    if (containerError === "unavailable") {
      await drainContainerResponseBody(response);
      return { ok: false, reason: "unavailable" };
    }
    return { ok: true, response };
  } catch (err) {
    const isTimeout = timedOut || controller.signal.aborted || isUpstreamTimeoutError(err);
    return { ok: false, reason: isTimeout ? "timeout" : "unavailable" };
  } finally {
    clearTimeout(timer);
    void outboundRequest.signal;
  }
}

/**
 * Sends a single GET request to `RssHubContainer` at `path` (e.g. `/api/radar/rules`
 * or `/twitter/user/paulg`). Interactive single requests stay warm until `sleepAfter`
 * ("60s") elapses; batch callers should follow up with `stopRssHubContainer(env)`.
 */
export async function fetchFromRssHubContainer(
  env: RssHubContainerBindingEnv | undefined,
  path: string,
  options: RssHubContainerFetchOptions = {}
): Promise<Response | null> {
  const result = await fetchFromRssHubContainerDetailed(env, path, options);
  return result.ok ? result.response : null;
}

/**
 * Triggers immediate shutdown of `RssHubContainer` via `POST /__internal/stop`.
 * Safe and idempotent even if the container was never started.
 */
export async function stopRssHubContainer(
  env: RssHubContainerBindingEnv | undefined,
  options: RssHubContainerStopOptions = {}
): Promise<boolean> {
  const binding = env?.RSSHUB_CONTAINER;
  if (!binding) return false;

  const timeoutMs = options.timeoutMs ?? DEFAULT_STOP_TIMEOUT_MS;
  const controller = new AbortController();
  const stopRequest = new Request(`${RSSHUB_INTERNAL_ORIGIN}${RSSHUB_INTERNAL_STOP_PATH}`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    signal: controller.signal,
  });
  const timer = setTimeout(() => {
    void stopRequest.signal;
    controller.abort();
  }, timeoutMs);
  try {
    const stub = getRssHubContainerStub(binding, options.instanceName);
    const resp = await stub.fetch(stopRequest);
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      return false;
    }
    const payload = (await resp.json().catch(() => null)) as { stopped?: boolean } | null;
    return payload?.stopped === true;
  } catch {
    return false;
  } finally {
    clearTimeout(timer);
    void stopRequest.signal;
  }
}
