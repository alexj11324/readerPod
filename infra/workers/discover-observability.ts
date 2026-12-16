// A separate terminal metric. discover_feed_served is an earlier measurement;
// the two are not comparable latency series or interchangeable denominators.
export const DISCOVER_RESPONSE_EVENT = "discover_feed_response_v1";
const MAX_DURATION = 120_000;
const MAX_COUNT = 100_000;
const stages = ["catalog", "proof", "projection", "rerank", "registry"] as const;
type Stage = typeof stages[number];
type StageFields = Partial<Record<`${Stage}_ms`, number>>;
type Projection = "not_requested" | "requested" | "merged" | "disabled" |
  "denied" | "unavailable" | "invalid" | "timeout";
type FeedObservation = StageFields & {
  schema_version: 1;
  request_kind: "pull" | "load" | "operator";
  outcome: "success" | "pending" | "empty" | "error" | "timeout";
  response_path: "final" | "early" | "exception";
  response_grade: "complete" | "degraded" | "failed";
  status_class: "2xx" | "4xx" | "5xx" | "other" | "exception";
  catalog_cache: "hit" | "miss" | "stale" | "unavailable";
  public_proof: "not_requested" | "available" | "unavailable" | "timeout";
  projection: Projection;
  proof_list_attempts: number;
  proof_list_rows: number;
  projection_calls: number;
  candidate_window: number;
  authorized_count?: number;
  card_count?: number;
  reserve_count?: number;
  wall_ms: number;
  duration_capped: boolean;
  count_capped: boolean;
};

export type FeedReviewSink = (fields: Readonly<FeedObservation>, ctx: ExecutionContext) => void;

// Only the explicit offline/review factory below accepts a sink. The normal
// export has none. No auth, telemetry preference or deployment is inferred.
// Never infer analytics consent from account state or personalization.
const enums = {
  request_kind: ["pull", "load", "operator"],
  outcome: ["success", "pending", "empty", "error", "timeout"],
  response_path: ["final", "early", "exception"],
  response_grade: ["complete", "degraded", "failed"],
  status_class: ["2xx", "4xx", "5xx", "other", "exception"],
  catalog_cache: ["hit", "miss", "stale", "unavailable"],
  public_proof: ["not_requested", "available", "unavailable", "timeout"],
  projection: ["not_requested", "requested", "merged", "disabled", "denied", "unavailable", "invalid", "timeout"],
} as const satisfies Partial<{ [K in keyof FeedObservation]: readonly FeedObservation[K][] }>;
const counts = ["proof_list_attempts", "proof_list_rows", "projection_calls", "candidate_window",
  "authorized_count", "card_count", "reserve_count"] as const;
const durations = ["wall_ms", ...stages.map(s => `${s}_ms` as const)] as const;

function approvedFields(fields: Readonly<FeedObservation>) {
  if (fields.schema_version !== 1) return;
  const clean: Record<string, string | number | boolean> = { schema_version: 1 };
  for (const name of Object.keys(enums) as (keyof typeof enums)[]) {
    const value = fields[name];
    if (!(enums[name] as readonly string[]).includes(value)) return;
    clean[name] = value;
  }
  for (const name of [...counts, ...durations]) {
    const value = fields[name];
    if (value === undefined && name !== "wall_ms") continue;
    const cap = name.endsWith("_ms") ? MAX_DURATION : MAX_COUNT;
    if (typeof value !== "number" || !Number.isInteger(value) || value < 0 || value > cap) return;
    // Only the conservative upper bound leaves the measurement scope.
    clean[name] = name.endsWith("_ms") ? Math.ceil(value / 25) * 25 : value;
  }
  for (const name of ["duration_capped", "count_capped"] as const) {
    if (typeof fields[name] !== "boolean") return;
    clean[name] = fields[name];
  }
  return clean;
}

// The first choice for a separately reviewed preview is local, aggregate
// Worker diagnostics. The default Worker uses platform metrics only; neither
// preview sink is installed, and this module has no network credentials.
type SafeFields = Readonly<Record<string, string | number | boolean>>;
export function reviewWorkerMetricsSink(write: (name: string, values: SafeFields) => void): FeedReviewSink {
  return fields => {
    const clean = approvedFields(fields);
    if (clean) write(DISCOVER_RESPONSE_EVENT, Object.freeze(clean));
  };
}

// An isolated contract seam, not an ingestion client. There is deliberately
// no request Env, host, project credential, global fetch or fallback to the
// old authors.ts capture helper. Only synthetic transports in tests use it.
type ReviewEnvelope = Readonly<{
  event: typeof DISCOVER_RESPONSE_EVENT;
  distinct_id: string;
  properties: SafeFields;
}>;
type ReviewHealth = "http_2xx" | "http_rejected" | "timeout" | "unreachable" | "unregistered";
type ReviewCapture = (event: ReviewEnvelope, signal: AbortSignal) => Promise<Response>;

export function reviewPostHogSink(
  capture: ReviewCapture, health: (status: ReviewHealth) => void,
): FeedReviewSink {
  const report = (status: ReviewHealth) => {
    try { health(status); } catch { /* No recursive diagnostics. */ }
  };
  return (fields, ctx) => {
    const clean = approvedFields(fields);
    if (!clean) return;
    let registered = false;
    const task = Promise.resolve().then(async () => {
      if (!registered) return;
      const controller = new AbortController();
      let timer: ReturnType<typeof setTimeout> | undefined;
      let status: ReviewHealth = "unreachable";
      try {
        const deadline = new Promise<"timeout">(resolve => {
          timer = setTimeout(() => {
            resolve("timeout");
            controller.abort();
          }, 1_000);
        });
        const delivery = capture(Object.freeze({
          event: DISCOVER_RESPONSE_EVENT,
          distinct_id: crypto.randomUUID(),
          properties: Object.freeze({ $process_person_profile: false, $geoip_disable: true, ...clean }),
        }), controller.signal).then(response => {
          void response.body?.cancel().catch(() => {});
          return response.ok ? "http_2xx" as const : "http_rejected" as const;
        });
        status = await Promise.race([deadline, delivery]);
      } catch {
        status = controller.signal.aborted ? "timeout" : "unreachable";
      } finally {
        clearTimeout(timer);
        report(status);
      }
    });
    try {
      ctx.waitUntil(task);
      registered = true;
    } catch {
      report("unregistered");
    }
  };
}

function timedOut(error: unknown): boolean {
  return error instanceof Error && error.name === "TimeoutError";
}

export class DiscoverResponseObservation {
  #sink: FeedReviewSink;
  #clock: () => number;
  #at = 0;
  #start: number;
  #ended = false;
  #kind: FeedObservation["request_kind"];
  #catalogTimedOut = false;
  #cache: FeedObservation["catalog_cache"] = "unavailable";
  #projection: Projection = "not_requested";
  #proof: FeedObservation["public_proof"] = "not_requested";
  #spans: StageFields = {};
  #calls = 0;
  #candidates = 0;
  #lists = 0;
  #rows = 0;
  #authorized?: number;
  #visible?: number;
  #reserve?: number;
  #pending = false;
  #countCapped = false;
  #durationCapped = false;

  constructor(sink: FeedReviewSink, mode: FeedObservation["request_kind"], clock = () => performance.now()) {
    this.#sink = sink;
    this.#kind = mode === "pull" || mode === "operator" ? mode : "load";
    this.#clock = clock;
    this.#start = this.#now();
  }

  #now() {
    // Worker clocks advance around I/O. No CPU or pure sort timing claims.
    const t = this.#clock();
    if (Number.isFinite(t) && t > this.#at) this.#at = t;
    return this.#at;
  }

  #count(n: number) {
    if (n > MAX_COUNT) this.#countCapped = true;
    return Number.isFinite(n) ? Math.min(MAX_COUNT, Math.max(0, Math.trunc(n))) : 0;
  }

  #elapsed(start: number) {
    const ms = this.#now() - start;
    if (ms > MAX_DURATION) this.#durationCapped = true;
    return Math.min(MAX_DURATION, Math.ceil(ms));
  }

  async time<T>(stage: Stage, task: () => Promise<T>): Promise<T> {
    const before = this.#now();
    try {
      return await task();
    } finally {
      if (stages.includes(stage)) this.#spans[`${stage}_ms`] = this.#elapsed(before);
    }
  }

  catalog(state: string) {
    this.#cache = state === "HIT" ? "hit" : state === "STALE" ? "stale" :
      state === "MISS" ? "miss" : "unavailable";
  }

  catalogFailed(error: unknown) { this.#catalogTimedOut = timedOut(error); }
  proofReady() { this.#proof = "available"; }

  listStarted() {
    this.#lists = this.#count(this.#lists + 1);
    this.#proof = "available";
  }
  listed(n: number) { this.#rows = this.#count(this.#rows + n); }
  proofFailed(error?: unknown) { this.#proof = timedOut(error) ? "timeout" : "unavailable"; }
  authorized(n: number) { this.#authorized = this.#count(n); }

  projectionStarted(n: number) {
    this.#calls = this.#count(this.#calls + 1);
    this.#candidates = this.#count(n);
    this.#projection = "requested";
  }
  projectionResponse(status?: number) {
    if (this.#projection === "timeout") return;
    this.#projection = status === 401 || status === 403 ? "denied" :
      status === 408 || status === 504 ? "timeout" : status === 200 ? "invalid" : "unavailable";
  }
  projectionException(error: unknown) {
    this.#projection = timedOut(error) ? "timeout" : "unavailable";
  }
  merged(disabled: boolean) { this.#projection = disabled ? "disabled" : "merged"; }

  // Count final serialized card slots, not source inventory, candidate IDs
  // or reserve entries. No Response clone/parsing and no late network read.
  serialized(cards: number, reserve: number, pending = false) {
    this.#pending = pending;
    this.#visible = this.#count(cards);
    this.#reserve = this.#count(reserve);
  }

  finish(ctx: ExecutionContext, status?: number, error?: unknown) {
    if (this.#ended) return;
    this.#ended = true;
    try {
      const statusClass = status === undefined ? "exception" :
        status >= 200 && status < 300 ? "2xx" : status >= 400 && status < 500 ? "4xx" :
        status >= 500 && status < 600 ? "5xx" : "other";
      const final = statusClass === "2xx" && this.#visible !== undefined;
      const degraded = this.#projection === "invalid" || this.#projection === "timeout" ||
        this.#projection === "unavailable" || this.#projection === "requested";
      const timeout = status === 408 || status === 504 || (status === undefined && timedOut(error)) ||
        this.#catalogTimedOut || this.#proof === "timeout" || (this.#projection === "timeout" && !this.#visible);
      const outcome = timeout ? "timeout" :
        !final || this.#proof === "unavailable" || (degraded && !this.#visible) ? "error" :
        this.#visible === 0 ? this.#pending ? "pending" : "empty" : "success";
      this.#sink(Object.freeze({
        schema_version: 1, request_kind: this.#kind, outcome,
        response_path: status === undefined ? "exception" : final ? "final" : "early",
        response_grade: outcome === "error" || outcome === "timeout" ? "failed" : degraded ? "degraded" : "complete",
        status_class: statusClass, catalog_cache: this.#cache, public_proof: this.#proof,
        projection: this.#projection, proof_list_attempts: this.#lists, proof_list_rows: this.#rows,
        projection_calls: this.#calls, candidate_window: this.#candidates,
        ...(this.#authorized === undefined ? {} : { authorized_count: this.#authorized }),
        ...(final ? { card_count: this.#visible, reserve_count: this.#reserve } : {}),
        ...this.#spans, wall_ms: this.#elapsed(this.#start),
        duration_capped: this.#durationCapped, count_capped: this.#countCapped,
      } satisfies FeedObservation), ctx);
    } catch {
      // A diagnostics failure must never change the result or trigger a retry.
    }
  }
}

export function beginFeedObservation(request: Request, sink?: FeedReviewSink) {
  if (!sink || request.method !== "GET") return;
  const url = new URL(request.url);
  if (url.pathname !== "/v1/discover/feed") return;
  const refresh = (url.searchParams.get("refresh") ?? "").trim().toLowerCase();
  const force = url.searchParams.get("force_sync");
  const operator = refresh === "catalog" || force === "1" || force === "true";
  return new DiscoverResponseObservation(sink, operator ? "operator" :
    refresh === "1" || refresh === "true" ? "pull" : "load");
}

export function timeFeedIO<T>(
  observation: DiscoverResponseObservation | undefined, stage: Stage, task: () => Promise<T>,
) {
  return observation ? observation.time(stage, task) : task();
}
