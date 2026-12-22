/**
 * Pillar 5 Edge Worker Performance Telemetry (`Server-Timing` + `perf_slo_breach` tracker).
 *
 * Lightweight, zero-allocation-overhead per-request counter designed for Cloudflare
 * Workers hot paths. Ready to wire into `infra/workers/index.ts` right after Wave 1 merges.
 */

export type PerfRouteName =
  | "discover_feed"
  | "media_proxy"
  | "translation_stream"
  | "tts_synthesize"
  | "feed_directory"
  | "default";

export interface PerfSloBudget {
  readonly maxR2Ops: number;
  readonly maxDjangoHops: number;
  readonly maxRevenueCatCalls: number;
  readonly maxSubrequests: number;
  readonly maxWallMs: number;
}

export interface PerfSnapshot {
  readonly route: PerfRouteName;
  readonly requestId: string;
  readonly r2Gets: number;
  readonly r2Heads: number;
  readonly r2Puts: number;
  readonly r2Ops: number;
  readonly r2Ms: number;
  readonly djangoHops: number;
  readonly djangoMs: number;
  readonly rcCalls: number;
  readonly rcMs: number;
  readonly subrequests: number;
  readonly wallMs: number;
}

export interface PerfSloBreachEvent {
  readonly event: "perf_slo_breach";
  readonly layer: "edge_worker";
  readonly route: PerfRouteName;
  readonly request_id: string;
  readonly r2_ops: number;
  readonly r2_gets: number;
  readonly r2_heads: number;
  readonly r2_puts: number;
  readonly django_hops: number;
  readonly rc_calls: number;
  readonly subrequests: number;
  readonly wall_ms: number;
  readonly breaches: readonly string[];
  readonly budget: PerfSloBudget;
}

export interface RequestPerfTrackerOptions {
  readonly route?: PerfRouteName;
  readonly requestId?: string;
  readonly budgetOverride?: Partial<PerfSloBudget>;
  readonly nowFn?: () => number;
}

export const DEFAULT_ROUTE_SLO_BUDGETS: Readonly<Record<PerfRouteName, PerfSloBudget>> = {
  discover_feed: {
    maxR2Ops: 4,
    maxDjangoHops: 1,
    maxRevenueCatCalls: 0,
    maxSubrequests: 6,
    maxWallMs: 350,
  },
  media_proxy: {
    maxR2Ops: 2,
    maxDjangoHops: 0,
    maxRevenueCatCalls: 0,
    maxSubrequests: 3,
    maxWallMs: 400,
  },
  translation_stream: {
    maxR2Ops: 3,
    maxDjangoHops: 1,
    maxRevenueCatCalls: 1,
    maxSubrequests: 6,
    maxWallMs: 1200,
  },
  tts_synthesize: {
    maxR2Ops: 2,
    maxDjangoHops: 0,
    maxRevenueCatCalls: 1,
    maxSubrequests: 4,
    maxWallMs: 1500,
  },
  feed_directory: {
    maxR2Ops: 2,
    maxDjangoHops: 0,
    maxRevenueCatCalls: 0,
    maxSubrequests: 2,
    maxWallMs: 250,
  },
  default: {
    maxR2Ops: 6,
    maxDjangoHops: 2,
    maxRevenueCatCalls: 1,
    maxSubrequests: 10,
    maxWallMs: 1000,
  },
};

function defaultNowMs(): number {
  return typeof performance !== "undefined" && typeof performance.now === "function"
    ? performance.now()
    : Date.now();
}

function roundMs(value: number): number {
  return Math.round(Math.max(0, value) * 100) / 100;
}

export class RequestPerfTracker {
  public readonly route: PerfRouteName;
  public readonly requestId: string;
  public readonly budget: PerfSloBudget;

  public r2Gets = 0;
  public r2Heads = 0;
  public r2Puts = 0;
  public djangoHops = 0;
  public revenueCatCalls = 0;
  public subrequests = 0;

  private r2MsAcc = 0;
  private djangoMsAcc = 0;
  private rcMsAcc = 0;
  private readonly startedAtMs: number;
  private readonly nowFn: () => number;

  public constructor(options: RequestPerfTrackerOptions = {}) {
    this.route = options.route ?? "default";
    this.requestId = options.requestId ?? "-";
    const baseBudget = DEFAULT_ROUTE_SLO_BUDGETS[this.route];
    this.budget = {
      maxR2Ops: options.budgetOverride?.maxR2Ops ?? baseBudget.maxR2Ops,
      maxDjangoHops: options.budgetOverride?.maxDjangoHops ?? baseBudget.maxDjangoHops,
      maxRevenueCatCalls:
        options.budgetOverride?.maxRevenueCatCalls ?? baseBudget.maxRevenueCatCalls,
      maxSubrequests: options.budgetOverride?.maxSubrequests ?? baseBudget.maxSubrequests,
      maxWallMs: options.budgetOverride?.maxWallMs ?? baseBudget.maxWallMs,
    };
    this.nowFn = options.nowFn ?? defaultNowMs;
    this.startedAtMs = this.nowFn();
  }

  public get totalR2Ops(): number {
    return this.r2Gets + this.r2Heads + this.r2Puts;
  }

  public recordR2Get(durationMs = 0): void {
    this.r2Gets += 1;
    if (durationMs > 0) this.r2MsAcc += durationMs;
  }

  public recordR2Head(durationMs = 0): void {
    this.r2Heads += 1;
    if (durationMs > 0) this.r2MsAcc += durationMs;
  }

  public recordR2Put(durationMs = 0): void {
    this.r2Puts += 1;
    if (durationMs > 0) this.r2MsAcc += durationMs;
  }

  public recordDjangoHop(durationMs = 0): void {
    this.djangoHops += 1;
    this.subrequests += 1;
    if (durationMs > 0) this.djangoMsAcc += durationMs;
  }

  public recordRevenueCatCall(durationMs = 0): void {
    this.revenueCatCalls += 1;
    this.subrequests += 1;
    if (durationMs > 0) this.rcMsAcc += durationMs;
  }

  public recordSubrequest(): void {
    this.subrequests += 1;
  }

  public elapsedMs(nowMs?: number): number {
    const current = nowMs ?? this.nowFn();
    return roundMs(current - this.startedAtMs);
  }

  public snapshot(nowMs?: number): PerfSnapshot {
    return {
      route: this.route,
      requestId: this.requestId,
      r2Gets: this.r2Gets,
      r2Heads: this.r2Heads,
      r2Puts: this.r2Puts,
      r2Ops: this.totalR2Ops,
      r2Ms: roundMs(this.r2MsAcc),
      djangoHops: this.djangoHops,
      djangoMs: roundMs(this.djangoMsAcc),
      rcCalls: this.revenueCatCalls,
      rcMs: roundMs(this.rcMsAcc),
      subrequests: this.subrequests,
      wallMs: this.elapsedMs(nowMs),
    };
  }

  public toServerTimingHeader(nowMs?: number): string {
    const snap = this.snapshot(nowMs);
    const parts: string[] = [
      `edge;dur=${snap.wallMs.toFixed(2)}`,
      `r2;dur=${snap.r2Ms.toFixed(2)};desc="ops=${snap.r2Ops}"`,
    ];
    if (snap.djangoHops > 0) {
      parts.push(`django;dur=${snap.djangoMs.toFixed(2)};desc="hops=${snap.djangoHops}"`);
    }
    if (snap.rcCalls > 0) {
      parts.push(`rc;dur=${snap.rcMs.toFixed(2)};desc="calls=${snap.rcCalls}"`);
    }
    return parts.join(", ");
  }

  public applyServerTiming(headers: Headers, nowMs?: number): void {
    const value = this.toServerTimingHeader(nowMs);
    const existing = headers.get("Server-Timing");
    headers.set("Server-Timing", existing ? `${existing}, ${value}` : value);
  }

  public attachServerTiming(response: Response, nowMs?: number): Response {
    const headers = new Headers(response.headers);
    this.applyServerTiming(headers, nowMs);
    return new Response(response.body, {
      status: response.status,
      statusText: response.statusText,
      headers,
    });
  }

  public evaluateSloBreaches(nowMs?: number): PerfSloBreachEvent | null {
    const snap = this.snapshot(nowMs);
    const breaches: string[] = [];

    if (snap.r2Ops > this.budget.maxR2Ops) {
      breaches.push(`r2_ops:${snap.r2Ops}>${this.budget.maxR2Ops}`);
    }
    if (snap.djangoHops > this.budget.maxDjangoHops) {
      breaches.push(`django_hops:${snap.djangoHops}>${this.budget.maxDjangoHops}`);
    }
    if (snap.rcCalls > this.budget.maxRevenueCatCalls) {
      breaches.push(`rc_calls:${snap.rcCalls}>${this.budget.maxRevenueCatCalls}`);
    }
    if (snap.subrequests > this.budget.maxSubrequests) {
      breaches.push(`subrequests:${snap.subrequests}>${this.budget.maxSubrequests}`);
    }
    if (snap.wallMs > this.budget.maxWallMs) {
      breaches.push(`wall_ms:${snap.wallMs.toFixed(2)}>${this.budget.maxWallMs.toFixed(2)}`);
    }

    if (breaches.length === 0) {
      return null;
    }

    return {
      event: "perf_slo_breach",
      layer: "edge_worker",
      route: snap.route,
      request_id: snap.requestId,
      r2_ops: snap.r2Ops,
      r2_gets: snap.r2Gets,
      r2_heads: snap.r2Heads,
      r2_puts: snap.r2Puts,
      django_hops: snap.djangoHops,
      rc_calls: snap.rcCalls,
      subrequests: snap.subrequests,
      wall_ms: snap.wallMs,
      breaches,
      budget: this.budget,
    };
  }

  public emitIfBreached(
    logFn: (line: string) => void = (line) => console.warn(line),
    nowMs?: number
  ): PerfSloBreachEvent | null {
    const event = this.evaluateSloBreaches(nowMs);
    if (event !== null) {
      logFn(JSON.stringify(event));
    }
    return event;
  }
}
