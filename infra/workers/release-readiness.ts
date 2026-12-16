import { verifiesReleaseTicket } from "./release-ticket";
import { releasePurpose, verifiesNativeReleaseTicket } from "./release-native-ticket";

type ReleaseEnv = {
  RELEASE_VERIFY_HOST?: string;
  RELEASE_VERIFY_STAGE?: string;
  RELEASE_VERIFY_SECRET?: string;
  RELEASE_VERIFY_PUBLIC_KEY?: string;
  RELEASE_VERIFY_EXPIRES_AT?: string;
  RELEASE_VERIFY_PHASE?: string;
  RELEASE_VERIFY_DJANGO_SOURCE?: string;
  RELEASE_VERSION?: { id: string };
  RELEASE_PAIR_MODE?: string;
  RELEASE_EXPECTED_DJANGO_ARTIFACT?: string;
};

export async function authorizedReleaseStage(request: Request, env: ReleaseEnv): Promise<boolean> {
  if (new URL(request.url).hostname !== env.RELEASE_VERIFY_HOST) return false;
  const configured = env.RELEASE_VERIFY_SECRET ?? "";
  const presented = request.headers.get("X-ReaderPod-Release-Verify") ?? "";
  if (!/^[0-9a-f]{64}$/.test(configured) || !/^[0-9a-f]{64}$/.test(presented)) return false;
  const encode = new TextEncoder();
  const hash = (value: string) => crypto.subtle.digest("SHA-256", encode.encode(value));
  const [a, b] = await Promise.all([hash(configured), hash(presented)]);
  const subtle = crypto.subtle as SubtleCrypto & {
    timingSafeEqual(left: ArrayBuffer, right: ArrayBuffer): boolean;
  };
  return subtle.timingSafeEqual?.(a, b) === true;
}

export function matchesPairedDjango(
  env: Pick<ReleaseEnv, "RELEASE_PAIR_MODE" | "RELEASE_EXPECTED_DJANGO_ARTIFACT">,
  reported?: string | null,
): boolean {
  if (!env.RELEASE_PAIR_MODE) return !env.RELEASE_EXPECTED_DJANGO_ARTIFACT;
  const expected=env.RELEASE_EXPECTED_DJANGO_ARTIFACT ?? "";
  return env.RELEASE_PAIR_MODE === "artifact-v1" && /^[0-9a-f]{64}$/.test(expected) && expected === reported;
}

export function releaseArrivalHeaders(request: Request, env: ReleaseEnv): HeadersInit | undefined {
  const url = new URL(request.url);
  const version = env.RELEASE_VERSION?.id ?? "";
  if (request.method !== "GET" || url.protocol !== "https:" || url.host !== env.RELEASE_VERIFY_HOST ||
      url.pathname !== "/health" || url.search ||
      request.headers.get("X-ReaderPod-Observe-Version") !== "1" || env.RELEASE_PAIR_MODE !== "artifact-v1" ||
      !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(version)) return undefined;
  // This is an arrival marker, not a release attestation.
  return { "Cache-Control": "private, no-store", "Vary": "X-ReaderPod-Observe-Version",
    "X-ReaderPod-Worker-Version": version };
}

export async function privateReleaseProbe(
  request: Request, env: ReleaseEnv,
  workerServiceSecret: string, forward: (request: Request) => Promise<Response>,
  nativeForward?: (readiness: boolean, nonce: string, workerServiceSecret: string) => Promise<Response>,
): Promise<Response> {
  const url = new URL(request.url);
  const headers = { "Cache-Control": "private, no-store" };
  const artifactMode = env.RELEASE_PAIR_MODE === "artifact-v1";
  const purpose = releasePurpose(request);
  const authorized = purpose === "proof"
    ? (artifactMode ? await verifiesReleaseTicket(request, env)
      : env.RELEASE_VERIFY_STAGE === "true" && await authorizedReleaseStage(request, env))
    : artifactMode && purpose !== undefined && await verifiesNativeReleaseTicket(request, env);
  if (request.method !== "GET" || !authorized) {
    return Response.json({ code: "not_found" }, { status: 404, headers });
  }
  const unready = () => Response.json({ code: "release_pair_unavailable" }, { status: 503, headers });
  const nonce = url.searchParams.get("nonce") ?? "";
  const workerVersion = env.RELEASE_VERSION?.id ?? "";
  if (!/^[0-9a-f]{32}$/.test(nonce) || !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(workerVersion) ||
      url.searchParams.getAll("nonce").length !== 1 || !workerServiceSecret) return unready();
  if (purpose !== "proof" && !nativeForward) return unready();
  if (purpose === "ready") {
    try {
      const response = await nativeForward!(true, "", "");
      const body: unknown = response.status === 200 ? await response.json() : undefined;
      if (!isDjangoHttpReady(body) || request.signal.aborted) return unready();
      // This authentic receipt proves HTTP transport on this Worker, not the mounted artifact.
      return Response.json({ nonce, workerVersion }, { headers });
    } catch {
      return unready();
    }
  }
  const internal = new URL("/v1/internal/release-ready", url);
  internal.searchParams.set("nonce", nonce);
  // Log fixed milestones only after the protected gate and nonce shape pass.
  const started = performance.now();
  type Rejection = "upstream_http" | "cache_control" | "nonce" | "source_shape" | "source_mismatch" |
    "migration_leaf_shape" | "pending_migrations" | "db_vendor" | "artifact_mismatch";
  const observe = (
    stage: "forward_begin" | "forward_http" | "response_rejected" | "proof_ok" | "forward_error" | "request_aborted",
    reason?: Rejection,
  ) => console.info("readerpod_release_proof", {
    stage, elapsed_ms: Math.round(performance.now() - started), ...(reason ? { reason } : {}),
  });
  const reject = (reason: Rejection) => {
    observe("response_rejected", reason);
    return unready();
  };
  const stopIfAborted = () => {
    if (!request.signal.aborted) return false;
    observe("request_aborted");
    return true;
  };
  try {
    if (stopIfAborted()) return unready();
    // Fresh request: discard every incoming credential, cookie and header.
    observe("forward_begin");
    const result = await (purpose === "native-proof"
      ? nativeForward!(false, nonce, workerServiceSecret)
      : forward(new Request(internal, { headers: { "X-Worker-Secret": workerServiceSecret }, signal: request.signal })));
    if (stopIfAborted()) return unready();
    observe("forward_http");
    if (result.status !== 200) return reject("upstream_http");
    if (result.headers.get("cache-control") !== "private, no-store") return reject("cache_control");
    const proof: {
      nonce?: string; djangoSource?: string; migrationLeafDigest?: string; djangoArtifact?: string;
      pendingMigrations?: number; dbVendor?: string;
    } = await result.json();
    if (stopIfAborted()) return unready();
    if (proof.nonce !== nonce) return reject("nonce");
    if (!/^[0-9a-f]{40}$/.test(proof.djangoSource ?? "")) return reject("source_shape");
    if (artifactMode && proof.djangoSource !== env.RELEASE_VERIFY_DJANGO_SOURCE) return reject("source_mismatch");
    if (!/^sha256:[0-9a-f]{64}$/.test(proof.migrationLeafDigest ?? "")) return reject("migration_leaf_shape");
    if (proof.pendingMigrations !== 0) return reject("pending_migrations");
    if (proof.dbVendor !== "postgresql") return reject("db_vendor");
    if (!matchesPairedDjango(env, proof.djangoArtifact)) return reject("artifact_mismatch");
    observe("proof_ok");
    return Response.json({ nonce, workerVersion, djangoSource: proof.djangoSource,
      migrationLeafDigest: proof.migrationLeafDigest, pendingMigrations: 0, dbVendor: "postgresql",
      ...(env.RELEASE_PAIR_MODE ? { djangoArtifact: proof.djangoArtifact } : {}),
    }, { headers });
  } catch {
    if (!stopIfAborted()) observe("forward_error");
    return unready();
  }
}

function isDjangoHttpReady(value: unknown): boolean {
  if (!value || typeof value !== "object") return false;
  const body = value as Record<string, unknown>;
  return Object.keys(body).length === 3 && body.status === "ok" && body.service === "readerpod-backend" &&
    typeof body.version === "string" && /^\d+\.\d+\.\d+$/.test(body.version);
}

type NativePort = { fetch(request: Request): Promise<Response> };
type NativeContainer = { readonly running: boolean; getTcpPort(port: number): NativePort };

export async function nativeReleaseContainerFetch(
  container: NativeContainer | undefined, operatorHost: string | undefined, readiness: boolean,
  nonce: string, workerServiceSecret: string, start: (signal: AbortSignal) => Promise<void>, renewActivity: () => void,
): Promise<Response> {
  const unavailable = () => new Response(null, { status: 503, headers: { "Cache-Control": "private, no-store" } });
  if (!container || !operatorHost || !/^[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?$/.test(operatorHost) ||
      (readiness ? nonce !== "" || workerServiceSecret !== "" : !/^[0-9a-f]{32}$/.test(nonce) || !workerServiceSecret)) {
    return unavailable();
  }
  const url = new URL(readiness ? "/v1/health" : "/v1/internal/release-ready", `http://${operatorHost}`);
  if (!readiness) url.searchParams.set("nonce", nonce);
  // RPC uses scalars on our pinned compatibility date; the deadline is local to the DO.
  const signal = AbortSignal.timeout(readiness ? 43_000 : 31_000);
  try {
    if (readiness && !container.running && !signal.aborted) await start(signal);
    if (!container.running || signal.aborted) return unavailable();
    renewActivity();
    const tcp = container.getTcpPort(8000);
    const headers = readiness ? undefined : { "X-Worker-Secret": workerServiceSecret };
    const internal = new Request(url, { headers, signal, redirect: "manual" });
    if (!readiness && !signal.aborted) {
      const started = performance.now();
      try {
        const result = await tcp.fetch(internal);
        console.info("readerpod_release_native_tcp", {
          stage: "wire_response", status: result.status, aborted: signal.aborted,
          elapsed_ms: Math.round(performance.now() - started),
        });
        return signal.aborted ? unavailable() : result;
      } catch {
        console.info("readerpod_release_native_tcp", {
          stage: signal.aborted ? "local_timeout" : "transport_error",
          elapsed_ms: Math.round(performance.now() - started),
        });
        return unavailable();
      }
    }
    while (!signal.aborted) {
      try {
        const result = await tcp.fetch(internal);
        if (result.status !== 200) return unavailable();
        const body: unknown = await result.json();
        return !signal.aborted && isDjangoHttpReady(body) ? Response.json(body) : unavailable();
      } catch (error) {
        // An otherwise running instance may not yet be listening. Never retry a real HTTP response.
        if (signal.aborted || !container.running ||
            !(error instanceof Error) || !/not listening|connection refused/i.test(error.message)) return unavailable();
        await new Promise(resolve => setTimeout(resolve, 200));
      }
    }
  } catch {
    return unavailable();
  }
  return unavailable();
}
