// A request-local correlation marker for the existing foreground authority RPC.
// This is deliberately not a receipt, credential, or cache key.
import { AsyncLocalStorage } from "node:async_hooks";

export const READING_VERIFY_TRACE = "x-readerpod-reading-verify-trace";
export const READING_VERIFY_PATH = "/v1/discover/catalog/reading-candidates";
export const READING_VERIFY_INTERNAL_ORIGIN = "https://django.readerpod.internal";
const tracePattern = /^[0-9a-f]{32}$/;
type Stage = "worker" | "container";
type Outcome = "enter" | "port_ready" | "reply" | "aborted" | "failed";
type Observation = { trace: string; start: number };
const containerReadingVerify = new AsyncLocalStorage<Observation>();

export function readingVerifyTrace(request: Request) {
  const trace = request.headers.get(READING_VERIFY_TRACE);
  return trace && tracePattern.test(trace) && request.method === "POST" &&
    request.url === READING_VERIFY_INTERNAL_ORIGIN + READING_VERIFY_PATH ? trace : null;
}

function log(observation: Observation, stage: Stage, outcome: Outcome, status?: number) {
  console.info({
    event: "readerpod_reading_verify",
    trace: observation.trace, stage, outcome,
    elapsed_ms: Math.max(0, Math.round(performance.now() - observation.start)),
    ...(status !== undefined ? { status } : {}),
  });
}

export async function observeReadingVerify(
  trace: string, stage: Stage, request: Request, fetch: () => Promise<Response>,
) {
  const observation = { trace, start: performance.now() };
  log(observation, stage, "enter");
  try {
    const response = await (stage === "container" ? containerReadingVerify.run(observation, fetch) : fetch());
    log(observation, stage, request.signal.aborted ? "aborted" : "reply", response.status);
    return response;
  } catch (error) {
    log(observation, stage, request.signal.aborted ? "aborted" : "failed");
    throw error;
  }
}

export function observeReadingVerifyPortReady() {
  const observation = containerReadingVerify.getStore();
  if (observation) log(observation, "container", "port_ready");
}
