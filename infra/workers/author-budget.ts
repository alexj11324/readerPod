import { AsyncLocalStorage } from "node:async_hooks";

// Each concurrent queue invocation owns its cancellation signal. Never patch global
// fetch or race the registry writer against a timer that could outlive its lease.
const budget = new AsyncLocalStorage<{ deadline: number; signal: AbortSignal; ledger: readonly string[] }>();

export function authorDeadlineReached(deadline: number | null | undefined = budget.getStore()?.deadline): boolean {
  return deadline != null && Date.now() >= deadline;
}

export function authorRemainingBudgetMs(deadline: number | null | undefined = budget.getStore()?.deadline): number {
  return deadline == null ? Number.POSITIVE_INFINITY : Math.max(0, deadline - Date.now());
}

export async function withAuthorBudget<T>(deadline: number, work: () => Promise<T>, ledger: readonly string[] = []): Promise<T> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), Math.max(0, deadline - Date.now()));
  try {
    return await budget.run({ deadline, signal: controller.signal, ledger }, work);
  } finally {
    clearTimeout(timer);
  }
}

export function boundedAuthorFetch(transport: typeof fetch): typeof fetch {
  return async (input, init) => {
    const scope = budget.getStore();
    if (!scope) return transport(input, init);
    if (authorDeadlineReached() || scope.signal.aborted) throw new Error("author_deadline");
    const requestSignal = init?.signal ?? (input instanceof Request ? input.signal : null);
    const signal = requestSignal ? AbortSignal.any([scope.signal, requestSignal]) : scope.signal;
    return transport(input, { ...init, signal });
  };
}

export const authorFetch = boundedAuthorFetch((input, init) => globalThis.fetch(input, init));

export async function authorDelay(ms: number): Promise<void> {
  const deadline = budget.getStore()?.deadline;
  const wait = deadline == null ? ms : Math.min(ms, deadline - Date.now());
  if (wait > 0) await new Promise((resolve) => setTimeout(resolve, wait));
}

export function currentAuthorDeadline(): number | undefined {
  return budget.getStore()?.deadline;
}

// Rebuild the endpoint from the current trusted site and API key. Only take the
// page number from a checkpoint belonging to this origin and adapter.
export function archiveStartPage(origin: string, path: string): number {
  const site = new URL(origin);
  for (const token of budget.getStore()?.ledger || []) {
    try {
      const url = new URL(token);
      const page = Number(url.searchParams.get("page"));
      if (url.protocol === site.protocol && url.host.replace(/^www\./, "") === site.host.replace(/^www\./, "") &&
          url.pathname.replace(/\/$/, "") === path.replace(/\/$/, "") &&
          Number.isSafeInteger(page) && page > 1) return page;
    } catch { /* Other adapters may persist opaque tokens. */ }
  }
  return 1;
}
