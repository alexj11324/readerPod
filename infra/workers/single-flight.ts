/**
 * Request-safe single-flight, deferred coalescing, and per-key mutex primitives
 * for Cloudflare Workers (`handle_cross_request_promise_resolution` compatible).
 *
 * Raw `Promise` instances created in one request `IoContext` must NEVER be stored
 * in module-level isolate maps and `await`ed by later requests: if the creator
 * request ends or cancels, awaiting its `Promise` throws
 * `"This promise was created by a request that has since ended, so it can never settle"`.
 *
 * Instead, module-level maps store only plain subscriber coordinators with bounded
 * deadlines, and every joining caller constructs and awaits its OWN local `Promise`
 * inside its own request context while unsubscribing on abort/timeout/cleanup.
 */

export interface SingleFlightExecutionContext {
  waitUntil?: (promise: Promise<unknown>) => void;
}

type SingleFlightOutcome<T> =
  | { settled: true; ok: true; value: T }
  | { settled: true; ok: false; error: unknown }
  | { settled: false; reason: "caller_aborted" | "waiter_timeout" };

interface SingleFlightEntry<T> {
  subscribers: Set<(outcome: SingleFlightOutcome<T>) => void>;
  deadlineAtMs: number;
  settled: boolean;
  settledOutcome?: SingleFlightOutcome<T>;
}

export class IsolateSingleFlightCoordinator<T> {
  private readonly entries = new Map<string, SingleFlightEntry<T>>();
  private readonly defaultMaxFlightMs: number;

  constructor(defaultMaxFlightMs: number) {
    this.defaultMaxFlightMs = Math.max(100, defaultMaxFlightMs);
  }

  get size(): number {
    return this.entries.size;
  }

  clear(): void {
    const snapshot = [...this.entries.values()];
    this.entries.clear();
    for (const entry of snapshot) {
      if (entry.settled) continue;
      entry.settled = true;
      entry.settledOutcome = { settled: false, reason: "waiter_timeout" };
      const subs = [...entry.subscribers];
      entry.subscribers.clear();
      for (const notify of subs) {
        notify({ settled: false, reason: "waiter_timeout" });
      }
    }
  }

  /**
   * Coalesce concurrent callers for `key` without storing cross-request Promises.
   * Each follower creates and awaits a Promise scoped strictly to its own request.
   */
  async run(
    key: string,
    fn: () => Promise<T>,
    options?: {
      ctx?: SingleFlightExecutionContext;
      maxFlightMs?: number;
      callerSignal?: AbortSignal;
      onFollowerTimeout?: () => Promise<T>;
    }
  ): Promise<T> {
    const maxFlightMs = Math.max(100, options?.maxFlightMs ?? this.defaultMaxFlightMs);
    const nowMs = Date.now();
    const existing = this.entries.get(key);

    if (existing && !existing.settled && nowMs < existing.deadlineAtMs) {
      const outcome = await this.waitForExisting(key, existing, options?.callerSignal);
      if (outcome.settled) {
        if (outcome.ok) return outcome.value;
        throw outcome.error;
      }
      if (outcome.reason === "waiter_timeout" && options?.onFollowerTimeout) {
        return options.onFollowerTimeout();
      }
      throw new DOMException(
        outcome.reason === "caller_aborted" ? "Caller aborted" : "Single-flight leader timed out",
        outcome.reason === "caller_aborted" ? "AbortError" : "TimeoutError"
      );
    }

    if (existing) {
      this.entries.delete(key);
    }

    const entry: SingleFlightEntry<T> = {
      subscribers: new Set(),
      deadlineAtMs: nowMs + maxFlightMs,
      settled: false,
    };
    this.entries.set(key, entry);

    const settleEntry = (outcome: SingleFlightOutcome<T>) => {
      if (entry.settled) return;
      entry.settled = true;
      entry.settledOutcome = outcome;
      if (this.entries.get(key) === entry) {
        this.entries.delete(key);
      }
      const subs = [...entry.subscribers];
      entry.subscribers.clear();
      for (const notify of subs) {
        notify(outcome);
      }
    };

    const leaderTask = (async (): Promise<T> => {
      try {
        const value = await fn();
        settleEntry({ settled: true, ok: true, value });
        return value;
      } catch (error) {
        settleEntry({ settled: true, ok: false, error });
        throw error;
      }
    })();

    // Anchor shared work to the creator request's ExecutionContext synchronously before yielding
    // so client cancellation does not abort shared backend/R2 work while joiners wait.
    let anchoredByWaitUntil = false;
    if (typeof options?.ctx?.waitUntil === "function") {
      try {
        options.ctx.waitUntil(leaderTask.then(() => undefined, () => undefined));
        anchoredByWaitUntil = true;
      } catch {
        // Ignore if ExecutionContext is unavailable or already closed in synthetic runtimes.
      }
    }

    if (!options?.callerSignal || !anchoredByWaitUntil) {
      return leaderTask;
    }

    const callerSignal = options.callerSignal;
    if (callerSignal.aborted) {
      return Promise.reject(new DOMException("Caller aborted", "AbortError"));
    }

    return new Promise<T>((resolve, reject) => {
      let settled = false;
      const cleanup = () => {
        callerSignal.removeEventListener("abort", onAbort);
      };
      const onAbort = () => {
        if (settled) return;
        settled = true;
        cleanup();
        reject(new DOMException("Caller aborted", "AbortError"));
      };
      callerSignal.addEventListener("abort", onAbort, { once: true });
      leaderTask.then(
        (value) => {
          if (settled) return;
          settled = true;
          cleanup();
          resolve(value);
        },
        (error) => {
          if (settled) return;
          settled = true;
          cleanup();
          reject(error);
        }
      );
    });
  }

  private waitForExisting(
    key: string,
    entry: SingleFlightEntry<T>,
    callerSignal?: AbortSignal
  ): Promise<SingleFlightOutcome<T>> {
    if (callerSignal?.aborted) {
      return Promise.resolve({ settled: false, reason: "caller_aborted" });
    }
    if (entry.settled && entry.settledOutcome) {
      return Promise.resolve(entry.settledOutcome);
    }
    return new Promise<SingleFlightOutcome<T>>((resolve) => {
      let done = false;
      let timer: ReturnType<typeof setTimeout> | undefined;

      const finish = (outcome: SingleFlightOutcome<T>) => {
        if (done) return;
        done = true;
        if (timer !== undefined) clearTimeout(timer);
        callerSignal?.removeEventListener("abort", onAbort);
        entry.subscribers.delete(subscriber);
        resolve(outcome);
      };

      const subscriber = (outcome: SingleFlightOutcome<T>) => finish(outcome);
      const onAbort = () => finish({ settled: false, reason: "caller_aborted" });

      callerSignal?.addEventListener("abort", onAbort, { once: true });
      const remainingMs = Math.max(1, entry.deadlineAtMs - Date.now());
      timer = setTimeout(() => {
        if (this.entries.get(key) === entry) {
          this.entries.delete(key);
        }
        if (!entry.settled) {
          entry.settled = true;
          entry.settledOutcome = { settled: false, reason: "waiter_timeout" };
          const subs = [...entry.subscribers];
          entry.subscribers.clear();
          for (const notify of subs) {
            notify({ settled: false, reason: "waiter_timeout" });
          }
        }
        finish({ settled: false, reason: "waiter_timeout" });
      }, remainingMs);

      entry.subscribers.add(subscriber);
    });
  }
}

interface DeferredEntry<T> {
  subscribers: Set<(value: T | null) => void>;
  deadlineAtMs: number;
  settled: boolean;
  settledValue?: T | null;
}

export interface DeferredFlightHandle<T> {
  entryRef: object;
  settle: (value: T | null) => void;
}

export type DeferredJoinResult<T> =
  | { leader: true; handle: DeferredFlightHandle<T> }
  | { leader: false; wait: (callerSignal?: AbortSignal) => Promise<T | null> };

/**
 * Deferred single-flight coordinator where one leader resolves keys incrementally
 * (e.g., streaming block translations) and followers subscribe using per-request Promises.
 */
export class IsolateDeferredCoordinator<T> {
  private readonly entries = new Map<string, DeferredEntry<T>>();
  private readonly defaultMaxWaitMs: number;

  constructor(defaultMaxWaitMs: number) {
    this.defaultMaxWaitMs = Math.max(100, defaultMaxWaitMs);
  }

  get size(): number {
    return this.entries.size;
  }

  has(key: string): boolean {
    const entry = this.entries.get(key);
    if (!entry) return false;
    if (entry.settled || Date.now() >= entry.deadlineAtMs) {
      this.entries.delete(key);
      return false;
    }
    return true;
  }

  clear(): void {
    const snapshot = [...this.entries.values()];
    this.entries.clear();
    for (const entry of snapshot) {
      if (entry.settled) continue;
      entry.settled = true;
      entry.settledValue = null;
      const subs = [...entry.subscribers];
      entry.subscribers.clear();
      for (const notify of subs) {
        notify(null);
      }
    }
  }

  acquireOrJoin(key: string, maxWaitMs?: number): DeferredJoinResult<T> {
    const nowMs = Date.now();
    const existing = this.entries.get(key);
    if (existing && !existing.settled && nowMs < existing.deadlineAtMs) {
      return {
        leader: false,
        wait: (callerSignal?: AbortSignal) => this.waitOnEntry(key, existing, callerSignal),
      };
    }
    if (existing) {
      this.entries.delete(key);
    }

    const entry: DeferredEntry<T> = {
      subscribers: new Set(),
      deadlineAtMs: nowMs + Math.max(100, maxWaitMs ?? this.defaultMaxWaitMs),
      settled: false,
    };
    this.entries.set(key, entry);

    return {
      leader: true,
      handle: {
        entryRef: entry,
        settle: (value: T | null) => {
          if (entry.settled) return;
          entry.settled = true;
          entry.settledValue = value;
          if (this.entries.get(key) === entry) {
            this.entries.delete(key);
          }
          const subs = [...entry.subscribers];
          entry.subscribers.clear();
          for (const notify of subs) {
            notify(value);
          }
        },
      },
    };
  }

  private waitOnEntry(
    key: string,
    entry: DeferredEntry<T>,
    callerSignal?: AbortSignal
  ): Promise<T | null> {
    if (callerSignal?.aborted) {
      return Promise.resolve(null);
    }
    if (entry.settled) {
      return Promise.resolve(entry.settledValue ?? null);
    }
    if (Date.now() >= entry.deadlineAtMs) {
      return Promise.resolve(null);
    }
    return new Promise<T | null>((resolve) => {
      let done = false;
      let timer: ReturnType<typeof setTimeout> | undefined;

      const finish = (value: T | null) => {
        if (done) return;
        done = true;
        if (timer !== undefined) clearTimeout(timer);
        callerSignal?.removeEventListener("abort", onAbort);
        entry.subscribers.delete(subscriber);
        resolve(value);
      };

      const subscriber = (value: T | null) => finish(value);
      const onAbort = () => finish(null);

      callerSignal?.addEventListener("abort", onAbort, { once: true });
      const remainingMs = Math.max(1, entry.deadlineAtMs - Date.now());
      timer = setTimeout(() => {
        if (this.entries.get(key) === entry) {
          this.entries.delete(key);
        }
        if (!entry.settled) {
          entry.settled = true;
          entry.settledValue = null;
          const subs = [...entry.subscribers];
          entry.subscribers.clear();
          for (const notify of subs) {
            notify(null);
          }
        }
        finish(null);
      }, remainingMs);

      entry.subscribers.add(subscriber);
    });
  }
}

interface MutexWaiter {
  maxHoldMs: number;
  wake: (holderToken: number) => void;
  fail: (err: Error) => void;
  aborted: () => boolean;
}

interface MutexState {
  active: boolean;
  holderToken: number;
  acquiredAtMs: number;
  maxHoldMs: number;
  waiters: MutexWaiter[];
}

/**
 * Isolate-local per-key FIFO mutex using request-local Promises for queued waiters
 * and monotonic holder tokens so stale/expired holders cannot unlock newer owners.
 * Avoids chaining `previous.then(...)` across different Cloudflare Worker requests.
 */
export class IsolateKeyMutex {
  private readonly locks = new Map<string, MutexState>();
  private readonly defaultMaxHoldMs: number;

  constructor(defaultMaxHoldMs: number = 60_000) {
    this.defaultMaxHoldMs = Math.max(100, defaultMaxHoldMs);
  }

  clear(): void {
    const snapshot = [...this.locks.values()];
    this.locks.clear();
    for (const state of snapshot) {
      const waiters = state.waiters.splice(0, state.waiters.length);
      state.active = false;
      state.holderToken += 1;
      for (const w of waiters) {
        w.fail(new DOMException("Mutex cleared", "AbortError"));
      }
    }
  }

  async run<T>(
    key: string,
    fn: () => Promise<T>,
    options?: { maxHoldMs?: number; callerSignal?: AbortSignal }
  ): Promise<T> {
    const maxHoldMs = Math.max(10, options?.maxHoldMs ?? this.defaultMaxHoldMs);
    if (options?.callerSignal?.aborted) {
      throw new DOMException("Caller aborted before lock acquisition", "AbortError");
    }

    let state = this.locks.get(key);
    const nowMs = Date.now();
    if (state && state.active && nowMs - state.acquiredAtMs > state.maxHoldMs) {
      // Previous lock holder exceeded its lease without releasing; hand off cleanly.
      this.grantNextOrDelete(key, state);
      state = this.locks.get(key);
    }

    let myToken: number;
    if (!state) {
      myToken = 1;
      state = {
        active: true,
        holderToken: myToken,
        acquiredAtMs: nowMs,
        maxHoldMs,
        waiters: [],
      };
      this.locks.set(key, state);
    } else if (!state.active) {
      myToken = state.holderToken + 1;
      state.holderToken = myToken;
      state.active = true;
      state.acquiredAtMs = nowMs;
      state.maxHoldMs = maxHoldMs;
    } else {
      myToken = await this.waitForTurn(key, state, maxHoldMs, options?.callerSignal);
    }

    try {
      return await fn();
    } finally {
      this.release(key, state, myToken);
    }
  }

  private waitForTurn(
    key: string,
    state: MutexState,
    maxHoldMs: number,
    callerSignal?: AbortSignal
  ): Promise<number> {
    return new Promise<number>((resolve, reject) => {
      let done = false;
      let callerAborted = false;
      let timer: ReturnType<typeof setTimeout> | undefined;

      const cleanup = () => {
        if (timer !== undefined) clearTimeout(timer);
        callerSignal?.removeEventListener("abort", onAbort);
        const idx = state.waiters.indexOf(waiter);
        if (idx !== -1) state.waiters.splice(idx, 1);
      };

      const waiter: MutexWaiter = {
        maxHoldMs,
        aborted: () => callerAborted || done,
        wake: (holderToken: number) => {
          if (done) return;
          done = true;
          cleanup();
          resolve(holderToken);
        },
        fail: (err: Error) => {
          if (done) return;
          done = true;
          cleanup();
          reject(err);
        },
      };

      const onAbort = () => {
        if (done) return;
        done = true;
        callerAborted = true;
        cleanup();
        if (!state.active && state.waiters.length === 0 && this.locks.get(key) === state) {
          this.locks.delete(key);
        }
        reject(new DOMException("Caller aborted while waiting for lock", "AbortError"));
      };

      callerSignal?.addEventListener("abort", onAbort, { once: true });

      const waiterDeadlineMs =
        Date.now() + Math.max(10, (state.waiters.length + 1) * maxHoldMs);

      const scheduleWatch = () => {
        const now = Date.now();
        const leaseRemainingMs = Math.max(1, state.acquiredAtMs + state.maxHoldMs - now);
        const callerRemainingMs = Math.max(1, waiterDeadlineMs - now);
        const nextCheckMs = Math.min(leaseRemainingMs + 2, callerRemainingMs);
        timer = setTimeout(() => {
          if (done) return;
          const nowCheck = Date.now();
          if (
            this.locks.get(key) === state &&
            state.active &&
            nowCheck - state.acquiredAtMs > state.maxHoldMs
          ) {
            // Holder lease genuinely expired: hand off exclusively to head live waiter.
            this.grantNextOrDelete(key, state);
            if (done) return;
          }
          if (nowCheck >= waiterDeadlineMs) {
            done = true;
            callerAborted = true;
            cleanup();
            if (!state.active && state.waiters.length === 0 && this.locks.get(key) === state) {
              this.locks.delete(key);
            }
            reject(new DOMException("Timed out waiting for isolate mutex", "TimeoutError"));
            return;
          }
          scheduleWatch();
        }, nextCheckMs);
      };

      state.waiters.push(waiter);
      scheduleWatch();
    });
  }

  private grantNextOrDelete(key: string, state: MutexState): void {
    if (this.locks.get(key) !== state) return;
    while (state.waiters.length > 0) {
      const next = state.waiters.shift()!;
      if (!next.aborted()) {
        const nextToken = state.holderToken + 1;
        state.holderToken = nextToken;
        state.active = true;
        state.acquiredAtMs = Date.now();
        state.maxHoldMs = next.maxHoldMs;
        next.wake(nextToken);
        return;
      }
    }
    state.active = false;
    state.holderToken += 1;
    if (this.locks.get(key) === state) {
      this.locks.delete(key);
    }
  }

  private release(key: string, state: MutexState, expectedToken: number): void {
    if (this.locks.get(key) !== state || state.holderToken !== expectedToken) return;
    this.grantNextOrDelete(key, state);
  }
}
