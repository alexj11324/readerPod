/**
 * Request-safe single-flight, deferred coalescing, and per-key mutex primitives
 * for Cloudflare Workers (`handle_cross_request_promise_resolution` compatible).
 *
 * Raw `Promise` instances created in one request `IoContext` must NEVER be stored
 * in module-level isolate maps and `await`ed by later requests: if the creator
 * request ends or cancels, awaiting its `Promise` throws
 * `"This promise was created by a request that has since ended, so it can never settle"`.
 *
 * In addition, `IsolateKeyMutex` must NEVER invoke a foreign waiter's `resolve` /
 * `reject` callback from another request's `release()`: if the queued request was
 * canceled without an `AbortSignal` (e.g. a queue consumer or client disconnect),
 * cross-request resolution cancels its continuation after marking `active = true`,
 * stranding the lock for the full `maxHoldMs` lease. `IsolateKeyMutex` stores only
 * plain data in `locks` and each queued caller claims ownership inside its own
 * request-local timer callback.
 */

export interface SingleFlightExecutionContext {
  waitUntil?: (promise: Promise<unknown>) => void;
}

const DEFAULT_POLL_BASE_MS = 4;
const LONG_WAIT_POLL_MS = 20;
const LONG_WAIT_THRESHOLD_MS = 200;
const DEFAULT_DEAD_HEAD_GRACE_MS = 250;

type PollStep<T> =
  | { done: true; value: T }
  | { done: true; error: unknown }
  | { done: false; delayMs: number };

type AbortSettlement<T> =
  | { resolve: true; value: T }
  | { resolve: false; error: unknown };

function nextRequestLocalPollMs(
  startedAtMs: number,
  remainingMs: number,
  basePollMs: number = DEFAULT_POLL_BASE_MS
): number {
  if (remainingMs <= 1) return 1;
  const elapsedMs = Date.now() - startedAtMs;
  const stepMs = elapsedMs >= LONG_WAIT_THRESHOLD_MS ? Math.max(basePollMs, LONG_WAIT_POLL_MS) : basePollMs;
  return Math.max(1, Math.min(stepMs, remainingMs));
}

function awaitRequestLocalPoll<T>(
  step: () => PollStep<T>,
  options?: {
    callerSignal?: AbortSignal;
    onAbort?: () => AbortSettlement<T>;
  }
): Promise<T> {
  const callerSignal = options?.callerSignal;
  if (callerSignal?.aborted && options?.onAbort) {
    const settled = options.onAbort();
    return settled.resolve ? Promise.resolve(settled.value) : Promise.reject(settled.error);
  }

  const initial = step();
  if (initial.done) {
    return "error" in initial ? Promise.reject(initial.error) : Promise.resolve(initial.value);
  }

  return new Promise<T>((resolve, reject) => {
    let finished = false;
    let timer: ReturnType<typeof setTimeout> | undefined;

    const cleanup = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
      if (callerSignal) {
        callerSignal.removeEventListener("abort", handleAbort);
      }
    };

    const settle = (outcome: AbortSettlement<T>) => {
      if (finished) return;
      finished = true;
      cleanup();
      if (outcome.resolve) {
        resolve(outcome.value);
      } else {
        reject(outcome.error);
      }
    };

    const handleAbort = () => {
      if (finished || !options?.onAbort) return;
      settle(options.onAbort());
    };

    const tick = () => {
      if (finished) return;
      const next = step();
      if (next.done) {
        if ("error" in next) {
          settle({ resolve: false, error: next.error });
        } else {
          settle({ resolve: true, value: next.value });
        }
        return;
      }
      timer = setTimeout(tick, Math.max(1, next.delayMs));
    };

    callerSignal?.addEventListener("abort", handleAbort, { once: true });
    timer = setTimeout(tick, Math.max(1, initial.delayMs));
  });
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
        try {
          notify({ settled: false, reason: "waiter_timeout" });
        } catch {
          // Ignore follower already closed.
        }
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
        try {
          notify(outcome);
        } catch {
          // Ignore follower already closed.
        }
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
            try {
              notify({ settled: false, reason: "waiter_timeout" });
            } catch {
              // Ignore follower already closed.
            }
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
        try {
          notify(null);
        } catch {
          // Ignore follower already closed.
        }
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
            try {
              notify(value);
            } catch {
              // Ignore follower already closed.
            }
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
            try {
              notify(null);
            } catch {
              // Ignore follower already closed.
            }
          }
        }
        finish(null);
      }, remainingMs);

      entry.subscribers.add(subscriber);
    });
  }
}

interface MutexWaiter {
  readonly maxHoldMs: number;
  readonly deadlineAtMs: number;
  aborted: boolean;
  evicted: boolean;
}

interface MutexState {
  active: boolean;
  holderToken: number;
  acquiredAtMs: number;
  maxHoldMs: number;
  unlockedAtMs: number | null;
  cleared: boolean;
  waiters: MutexWaiter[];
}

export interface IsolateKeyMutexOptions {
  deadHeadGraceMs?: number;
  pollIntervalMs?: number;
}

/**
 * Isolate-local per-key FIFO mutex using pure plain waiter records in `locks`.
 *
 * Neither `release()` nor `clear()` ever invokes another request's `Promise`
 * `resolve`/`reject`. Each waiting caller polls and claims ownership inside its
 * own request-local `setTimeout` callback, and dead/canceled head waiters that
 * fail to claim an unlocked lock within `deadHeadGraceMs` are cleanly evicted
 * instead of stranding the lock for `maxHoldMs`.
 */
export class IsolateKeyMutex {
  private readonly locks = new Map<string, MutexState>();
  private readonly defaultMaxHoldMs: number;
  private readonly deadHeadGraceMs: number;
  private readonly pollIntervalMs: number;

  constructor(defaultMaxHoldMs: number = 60_000, options?: IsolateKeyMutexOptions) {
    this.defaultMaxHoldMs = Math.max(100, defaultMaxHoldMs);
    this.deadHeadGraceMs = Math.max(1, options?.deadHeadGraceMs ?? DEFAULT_DEAD_HEAD_GRACE_MS);
    this.pollIntervalMs = Math.max(1, options?.pollIntervalMs ?? DEFAULT_POLL_BASE_MS);
  }

  clear(): void {
    const snapshot = [...this.locks.values()];
    this.locks.clear();
    for (const state of snapshot) {
      state.cleared = true;
      state.active = false;
      state.holderToken += 1;
      state.unlockedAtMs = null;
      for (const w of state.waiters) {
        w.aborted = true;
      }
      state.waiters.length = 0;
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

    const nowMs = Date.now();
    let state = this.locks.get(key);
    if (state) {
      this.advanceUnlockedState(state, nowMs, undefined);
      if (!state.active && state.waiters.length === 0) {
        if (this.locks.get(key) === state) {
          this.locks.delete(key);
          state = undefined;
        }
      }
    }

    let myToken: number;
    if (!state) {
      myToken = 1;
      state = {
        active: true,
        holderToken: myToken,
        acquiredAtMs: nowMs,
        maxHoldMs,
        unlockedAtMs: null,
        cleared: false,
        waiters: [],
      };
      this.locks.set(key, state);
    } else if (!state.active && state.waiters.length === 0) {
      myToken = state.holderToken + 1;
      state.holderToken = myToken;
      state.active = true;
      state.acquiredAtMs = nowMs;
      state.maxHoldMs = maxHoldMs;
      state.unlockedAtMs = null;
    } else {
      const acquired = await this.waitForTurn(key, state, maxHoldMs, options?.callerSignal);
      state = acquired.state;
      myToken = acquired.holderToken;
    }

    try {
      return await fn();
    } finally {
      this.release(key, state, myToken);
    }
  }

  private advanceUnlockedState(
    state: MutexState,
    nowMs: number,
    selfWaiter: MutexWaiter | undefined
  ): void {
    if (state.active && nowMs - state.acquiredAtMs > state.maxHoldMs) {
      // Previous lock holder exceeded its lease without releasing; unlock for head waiter.
      state.active = false;
      state.holderToken += 1;
      state.unlockedAtMs = nowMs;
    }

    while (state.waiters.length > 0) {
      const head = state.waiters[0];
      if (head === selfWaiter) break;
      if (head.aborted || nowMs >= head.deadlineAtMs) {
        head.aborted = true;
        state.waiters.shift();
        if (!state.active) {
          state.unlockedAtMs = nowMs;
        }
        continue;
      }
      if (
        !state.active &&
        state.unlockedAtMs !== null &&
        nowMs - state.unlockedAtMs >= this.deadHeadGraceMs
      ) {
        // Head waiter's request was canceled/dropped without AbortSignal and failed to
        // claim an unlocked mutex within deadHeadGraceMs. Mark evicted & advance FIFO.
        head.evicted = true;
        state.waiters.shift();
        state.unlockedAtMs = nowMs;
        continue;
      }
      break;
    }
  }

  private waitForTurn(
    key: string,
    initialState: MutexState,
    maxHoldMs: number,
    callerSignal?: AbortSignal
  ): Promise<{ state: MutexState; holderToken: number }> {
    const startedAtMs = Date.now();
    let activeState = initialState;
    const waiter: MutexWaiter = {
      maxHoldMs,
      deadlineAtMs: startedAtMs + Math.max(10, (activeState.waiters.length + 1) * maxHoldMs),
      aborted: false,
      evicted: false,
    };
    activeState.waiters.push(waiter);

    const removeWaiter = (targetState: MutexState) => {
      const idx = targetState.waiters.indexOf(waiter);
      if (idx !== -1) targetState.waiters.splice(idx, 1);
      if (!targetState.active && targetState.waiters.length === 0 && this.locks.get(key) === targetState) {
        this.locks.delete(key);
      }
    };

    return awaitRequestLocalPoll<{ state: MutexState; holderToken: number }>(
      () => {
        const nowCheck = Date.now();
        if (activeState.cleared) {
          removeWaiter(activeState);
          return { done: true, error: new DOMException("Mutex cleared", "AbortError") };
        }
        if (nowCheck >= waiter.deadlineAtMs) {
          waiter.aborted = true;
          removeWaiter(activeState);
          return {
            done: true,
            error: new DOMException("Timed out waiting for isolate mutex", "TimeoutError"),
          };
        }

        // Handle rare isolate GC stall where another waiter evicted us after deadHeadGraceMs,
        // or the map entry was deleted while idle.
        if (this.locks.get(key) !== activeState || waiter.evicted) {
          waiter.evicted = false;
          let latest = this.locks.get(key);
          if (!latest) {
            const myToken = 1;
            latest = {
              active: true,
              holderToken: myToken,
              acquiredAtMs: nowCheck,
              maxHoldMs,
              unlockedAtMs: null,
              cleared: false,
              waiters: [],
            };
            this.locks.set(key, latest);
            return { done: true, value: { state: latest, holderToken: myToken } };
          }
          activeState = latest;
          if (!activeState.waiters.includes(waiter)) {
            activeState.waiters.push(waiter);
          }
        }

        this.advanceUnlockedState(activeState, nowCheck, waiter);

        if (!activeState.active && activeState.waiters[0] === waiter) {
          activeState.waiters.shift();
          const nextToken = activeState.holderToken + 1;
          activeState.holderToken = nextToken;
          activeState.active = true;
          activeState.acquiredAtMs = nowCheck;
          activeState.maxHoldMs = waiter.maxHoldMs;
          activeState.unlockedAtMs = null;
          return { done: true, value: { state: activeState, holderToken: nextToken } };
        }

        const callerRemainingMs = Math.max(1, waiter.deadlineAtMs - nowCheck);
        let nextEventMs = callerRemainingMs;
        if (activeState.active) {
          const leaseRemainingMs = Math.max(1, activeState.acquiredAtMs + activeState.maxHoldMs - nowCheck + 1);
          nextEventMs = Math.min(nextEventMs, leaseRemainingMs);
        } else if (activeState.unlockedAtMs !== null) {
          const graceRemainingMs = Math.max(1, activeState.unlockedAtMs + this.deadHeadGraceMs - nowCheck);
          nextEventMs = Math.min(nextEventMs, graceRemainingMs);
        }

        return {
          done: false,
          delayMs: nextRequestLocalPollMs(startedAtMs, nextEventMs, this.pollIntervalMs),
        };
      },
      {
        callerSignal,
        onAbort: () => {
          waiter.aborted = true;
          removeWaiter(activeState);
          return {
            resolve: false,
            error: new DOMException("Caller aborted while waiting for lock", "AbortError"),
          };
        },
      }
    );
  }

  private release(key: string, state: MutexState, expectedToken: number): void {
    if (this.locks.get(key) !== state || state.holderToken !== expectedToken) return;
    const nowMs = Date.now();
    // Prune aborted/expired waiters without invoking any foreign request callbacks.
    while (state.waiters.length > 0) {
      const head = state.waiters[0];
      if (head.aborted || nowMs >= head.deadlineAtMs) {
        head.aborted = true;
        state.waiters.shift();
        continue;
      }
      break;
    }

    state.active = false;
    state.holderToken += 1;
    if (state.waiters.length === 0) {
      state.unlockedAtMs = null;
      if (this.locks.get(key) === state) {
        this.locks.delete(key);
      }
      return;
    }
    state.unlockedAtMs = nowMs;
  }
}
