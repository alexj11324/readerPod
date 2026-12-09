/**
 * Serverless Run-and-Stop Cloudflare Container for Open-Source RSSHub (Layer 1 Author Discovery)
 *
 * Cost-control architecture:
 *   - `sleepAfter = "15s"` acts strictly as a crash-safety backstop.
 *   - On every normal request, `RssHubContainer.fetch()` forwards to port 1200,
 *     fully buffers the upstream response body (`await upstream.arrayBuffer()`) so no
 *     unread stream lingers against the container, decrements `activeRequests`, and
 *     immediately triggers `this.stop()` via `ctx.waitUntil(...)` unless the caller
 *     explicitly sets `X-RssHub-Keep-Warm: 1` for a tight queue batch.
 *   - Multi-request batches (such as `queue()` `author_enrich` batches) pass
 *     `keepWarm: true` and explicitly call `stopRssHubContainer(env)` (`POST /__internal/stop`)
 *     in a `finally` block so zero idle compute is billed after the batch finishes.
 */

import { Container } from "@cloudflare/containers";
import type { Env } from "./index";

export const RSSHUB_CONTAINER_PORT = 1200;
export const RSSHUB_CONTAINER_SLEEP_AFTER = "15s";
export const RSSHUB_CONTAINER_INSTANCE_NAME = "primary";
export const RSSHUB_KEEP_WARM_HEADER = "X-RssHub-Keep-Warm";
export const RSSHUB_INTERNAL_STOP_PATH = "/__internal/stop";

const RSSHUB_INTERNAL_ORIGIN = "http://rsshub.internal";
const DEFAULT_USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app)";
const DEFAULT_CONTAINER_FETCH_TIMEOUT_MS = 15_000;
const DEFAULT_STOP_TIMEOUT_MS = 5_000;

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

export class RssHubContainer extends Container<Env> {
  defaultPort = RSSHUB_CONTAINER_PORT;
  sleepAfter = RSSHUB_CONTAINER_SLEEP_AFTER;
  #activeRequests = 0;
  #doCtx: DurableObjectState;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.#doCtx = ctx;
    this.envVars = {
      NODE_ENV: "production",
      PORT: String(RSSHUB_CONTAINER_PORT),
      LISTEN_INADDR_ANY: "1",
      CACHE_TYPE: "memory",
      CACHE_EXPIRE: "300",
      REQUEST_TIMEOUT: "12000",
      DISALLOW_ROBOT: "true",
    };
  }

  #scheduleImmediateStop(): void {
    let stopPromise: Promise<void>;
    try {
      stopPromise = Promise.resolve(this.stop()).catch(() => {});
    } catch {
      stopPromise = Promise.resolve();
    }
    if (typeof this.#doCtx?.waitUntil === "function") {
      this.#doCtx.waitUntil(stopPromise);
    }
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

    const keepWarm = request.headers.get(RSSHUB_KEEP_WARM_HEADER) === "1";

    // Strip internal control header before forwarding into RSSHub.
    const forwardHeaders = new Headers(request.headers);
    forwardHeaders.delete(RSSHUB_KEEP_WARM_HEADER);
    const hasBody = request.method !== "GET" && request.method !== "HEAD";
    const forwardRequest = new Request(request.url, {
      method: request.method,
      headers: forwardHeaders,
      body: hasBody ? request.body : undefined,
      signal: request.signal,
    });

    this.#activeRequests += 1;
    try {
      const upstream = await this.containerFetch(forwardRequest, this.defaultPort);

      // Fully buffer the upstream response body BEFORE stopping the container so
      // zero unread ReadableStream handles linger open (Cloudflare Containers requirement).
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
    } finally {
      this.#activeRequests = Math.max(0, this.#activeRequests - 1);
      if (this.#activeRequests === 0 && !keepWarm) {
        this.#scheduleImmediateStop();
      }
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
 * or `/twitter/user/paulg`). By default (`keepWarm: false`), `RssHubContainer` stops
 * immediately after buffering the response body; pass `keepWarm: true` during tight
 * multi-request batches and follow up with `stopRssHubContainer(env)`.
 */
export async function fetchFromRssHubContainer(
  env: RssHubContainerBindingEnv | undefined,
  path: string,
  options: RssHubContainerFetchOptions = {}
): Promise<Response | null> {
  const binding = env?.RSSHUB_CONTAINER;
  if (!binding) return null;

  const trimmedPath = path.trim();
  if (!trimmedPath) return null;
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
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const stub = getRssHubContainerStub(binding, options.instanceName);
    return await stub.fetch(
      new Request(targetUrl, {
        method: "GET",
        headers,
        signal: controller.signal,
      })
    );
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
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
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const stub = getRssHubContainerStub(binding, options.instanceName);
    const resp = await stub.fetch(
      new Request(`${RSSHUB_INTERNAL_ORIGIN}${RSSHUB_INTERNAL_STOP_PATH}`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        signal: controller.signal,
      })
    );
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
  }
}
