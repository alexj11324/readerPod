import { authorFetch } from "./author-budget";
// New Yorker / Verso contributor archive adapter (Issue #12 v1).
//
// SSR window.__PRELOADED_STATE__.transformed.recentWork exposes official total,
// items[], and nextPage — walking ?page=N until nextPage empty is positive
// exhaustion reconciled against the official total (Tier-1 evidence).

export interface NewYorkerWork {
  url: string;
  title: string;
  published_at: string | null;
  typename: string;
  authors: string[];
}

export interface NewYorkerAuditRow {
  page: number;
  url: string;
  title: string;
  typename: string;
  counted: boolean;
  count_reason: string;
}

const TIMEOUT_MS = 20000;

export function extractPreloadedRecentWork(html: string): {
  total: number | null;
  items: Array<Record<string, unknown>>;
  nextPage: string | null;
} | null {
  const match = /window\.__PRELOADED_STATE__\s*=\s*(\{.*?\});?\s*(?:<\/script>|window\.)/s.exec(html)
    ?? /window\.__PRELOADED_STATE__\s*=\s*(\{[\s\S]*?)\s*;?\s*<\/script>/.exec(html);
  if (!match) return null;
  try {
    const data = JSON.parse(match[1]) as Record<string, unknown>;
    const transformed = data.transformed as Record<string, unknown> | undefined;
    const recentWork = transformed?.recentWork as Record<string, unknown> | undefined;
    if (!recentWork || !Array.isArray(recentWork.items)) return null;
    if (recentWork.nextPage != null && typeof recentWork.nextPage !== "string") return null;
    return {
      total: typeof recentWork.total === "number" ? (recentWork.total as number) : null,
      items: recentWork.items as Array<Record<string, unknown>>,
      nextPage: typeof recentWork.nextPage === "string" && recentWork.nextPage ? (recentWork.nextPage as string) : null,
    };
  } catch {
    return null;
  }
}

interface FetchLike {
  (input: string, init?: Record<string, unknown>): Promise<{ ok: boolean; status: number; text(): Promise<string> }>;
}

export async function walkNewYorkerContributorArchive(options: {
  contributorPath: string;
  authorDisplayName: string;
  fetchImpl?: FetchLike;
  maxPages?: number;
  auditRows?: NewYorkerAuditRow[];
}): Promise<{
  works: NewYorkerWork[];
  exhausted: boolean;
  lastPage: number;
  failure: string | null;
  officialTotal: number | null;
}> {
  const impl: FetchLike = options.fetchImpl ?? ((url: string, init?: Record<string, unknown>) => authorFetch(url, init as RequestInit) as never);
  const maxPages = options.maxPages ?? 150;
  const seen = new Set<string>();
  const visitedPages = new Set<string>();
  const works: NewYorkerWork[] = [];
  let officialTotal: number | null = null;
  let lastPage = 0;
  let nextPath: string | null = options.contributorPath;

  const finish = () => {
    const reconciled = officialTotal === null || seen.size === officialTotal;
    return {
      works, exhausted: reconciled, lastPage, officialTotal,
      failure: reconciled ? null : `total_mismatch:${seen.size}vs${officialTotal}`,
    };
  };

  for (let pageNum = 1; pageNum <= maxPages && nextPath; pageNum++) {
    const url = nextPath.startsWith("http") ? nextPath : `https://www.newyorker.com${nextPath}`;
    if (visitedPages.has(url)) {
      return { works, exhausted: false, lastPage, failure: "cursor_not_advancing", officialTotal };
    }
    visitedPages.add(url);
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), TIMEOUT_MS);
    let html: string | null = null;
    let status = 0;
    try {
      const resp = await impl(url, { signal: controller.signal, headers: { "user-agent": "Mozilla/5.0 (compatible; ReaderPod/1.0)" } });
      status = resp.status;
      if (!resp.ok) {
        clearTimeout(timer);
        // 404/410 past the end is positive exhaustion evidence; other statuses are transient.
        if (status === 404 || status === 410) {
          // Positive exhaustion only after at least one valid page; a first-page
          // 404/410 is an absent or wrong contributor archive, never empty-proof.
          if (works.length > 0 || lastPage > 0) {
            return finish();
          }
          return { works, exhausted: false, lastPage, failure: "archive_absent", officialTotal };
        }
        return { works, exhausted: false, lastPage, failure: `http_${status}`, officialTotal };
      }
      html = await resp.text();
    } catch (error) {
      clearTimeout(timer);
      return { works, exhausted: false, lastPage, failure: `fetch_error:${error instanceof Error ? error.name : "unknown"}`, officialTotal };
    }
    clearTimeout(timer);

    const state = extractPreloadedRecentWork(html);
    if (!state) {
      return { works, exhausted: false, lastPage, failure: "malformed_response", officialTotal };
    }
    if (officialTotal === null && state.total !== null) officialTotal = state.total;
    lastPage = pageNum;
    for (const item of state.items) {
      const itemUrl = typeof item.url === "string" ? (item.url as string) : "";
      const title = typeof item.dangerousHed === "string" ? (item.dangerousHed as string) : "";
      const typename = typeof item.contentType === "string" ? (item.contentType as string) : "";
      const absolute = itemUrl.startsWith("http") ? itemUrl : itemUrl ? `https://www.newyorker.com${itemUrl}` : "";
      let counted = false;
      let reason = "no_url";
      if (absolute && seen.has(absolute)) {
        reason = "duplicate";
      } else if (absolute) {
        seen.add(absolute);
        counted = true;
        reason = "counted";
        works.push({
          url: absolute,
          title: title.replace(/<[^>]+>/g, "") || "untitled",
          published_at: typeof item.publishDate === "string" ? (item.publishDate as string) : null,
          typename,
          authors: [options.authorDisplayName],
        });
      }
      options.auditRows?.push({ page: pageNum, url: absolute, title, typename, counted, count_reason: reason });
    }
    nextPath = state.nextPage;
    if (!nextPath) return finish();
  }
  return { works, exhausted: false, lastPage, failure: nextPath ? "max_pages_exceeded" : null, officialTotal };
}
