// X Articles enumeration via FxTwitter public mirror API (Issue #12 v1).
//
// Acceptance-locked rules (independently verified):
// - Handle-based profile endpoints are publicly unavailable (404); numeric
//   user-id routes work: /2/profile/id:{uid}/articles. Handle failure is a
//   retryable incomplete, never proof of zero articles.
// - count param is not a trusted page size (request 20, receive 12).
// - Terminal positive exhaustion = empty results page (bottom cursor may stay
//   non-null); a non-null bottom alone never proves more results.
// - Ordinary tweets/replies/reposts NEVER enter the bibliography.

export interface XArticleWork {
  url: string;
  title: string;
  published_at: string | null;
  typename: string;
  authors: string[];
}

const FX_API = "https://api.fxtwitter.com/2";
const TIMEOUT_MS = 15000;
const PAGE_DELAY_MS = 350;

interface FetchLike {
  (input: string, init?: Record<string, unknown>): Promise<{ ok: boolean; status: number; json(): Promise<unknown> }>;
}

export async function walkXArticles(options: {
  numericUserId: string;
  authorDisplayName: string;
  fetchImpl?: FetchLike;
  maxPages?: number;
  auditRows?: Array<Record<string, unknown>>;
}): Promise<{
  works: XArticleWork[];
  exhausted: boolean;
  lastCursor: string | null;
  failure: string | null;
  pagesWalked: number;
}> {
  const impl: FetchLike = options.fetchImpl ?? ((url: string, init?: Record<string, unknown>) => fetch(url, init as RequestInit) as never);
  const maxPages = options.maxPages ?? 50;
  const seen = new Set<string>();
  const works: XArticleWork[] = [];
  let cursor: string | null = null;
  let pages = 0;

  while (pages < maxPages) {
    if (pages > 0) await new Promise((r) => setTimeout(r, PAGE_DELAY_MS));
    const url = `${FX_API}/profile/id:${encodeURIComponent(options.numericUserId)}/articles?count=20${cursor ? `&cursor=${encodeURIComponent(cursor)}` : ""}`;
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), TIMEOUT_MS);
    let data: Record<string, unknown> | null = null;
    try {
      const resp = await impl(url, { signal: controller.signal });
      if (!resp.ok) {
        clearTimeout(timer);
        return { works, exhausted: false, lastCursor: cursor, failure: `http_${resp.status}`, pagesWalked: pages };
      }
      data = (await resp.json()) as Record<string, unknown>;
    } catch (error) {
      clearTimeout(timer);
      return { works, exhausted: false, lastCursor: cursor, failure: `fetch_error:${error instanceof Error ? error.name : "unknown"}`, pagesWalked: pages };
    }
    clearTimeout(timer);
    pages += 1;

    const articles = Array.isArray((data as { articles?: unknown }).articles)
      ? ((data as { articles: unknown[] }).articles)
      : Array.isArray((data as { results?: unknown }).results)
        ? ((data as { results: unknown[] }).results)
        : [];
    if (articles.length === 0) {
      // Empty results page = positive exhaustion, regardless of bottom cursor state.
      return { works, exhausted: true, lastCursor: null, failure: null, pagesWalked: pages };
    }
    for (const item of articles as Array<Record<string, unknown>>) {
      const postId = typeof item.id === "string" ? item.id : typeof item.post_id === "string" ? (item.post_id as string) : "";
      const screenName = typeof (item.author as Record<string, unknown> | undefined)?.screen_name === "string"
        ? ((item.author as Record<string, unknown>).screen_name as string)
        : "";
      // Canonical form is the article URL keyed by source post id; FxTwitter rows
      // carry the status URL for the same post.
      const rawUrl = typeof item.url === "string" && item.url ? (item.url as string) : "";
      const articleUrl = rawUrl
        ? rawUrl.replace(/\/status\/(\d+)/, "/article/$1")
        : postId && screenName
          ? `https://x.com/${screenName}/article/${postId}`
          : "";
      const title = typeof item.title === "string" ? (item.title as string) : "";
      const createdAt = typeof item.created_at === "string" ? (item.created_at as string) : null;
      const dedupeKey = articleUrl || postId;
      let counted = false;
      let reason = "no_url";
      if (dedupeKey && seen.has(dedupeKey)) {
        reason = "duplicate";
      } else if (articleUrl) {
        seen.add(dedupeKey);
        counted = true;
        reason = "counted";
        works.push({
          url: articleUrl,
          title: title || "untitled",
          published_at: createdAt,
          typename: "x_article",
          authors: [options.authorDisplayName],
        });
      }
      options.auditRows?.push({ page: pages, url: articleUrl, post_id: postId, title, date: createdAt, counted, count_reason: reason });
    }
    const cursorObj = (data as { cursor?: unknown }).cursor as Record<string, unknown> | undefined;
    const nextCursor = typeof cursorObj?.bottom === "string" && cursorObj.bottom
      ? cursorObj.bottom
      : typeof (data as { next_cursor?: unknown }).next_cursor === "string"
        ? ((data as { next_cursor: string }).next_cursor)
        : null;
    if (!nextCursor) {
      return { works, exhausted: true, lastCursor: null, failure: null, pagesWalked: pages };
    }
    cursor = nextCursor;
  }
  return { works, exhausted: false, lastCursor: cursor, failure: "max_pages_exceeded", pagesWalked: pages };
}
/** Resolve a numeric user id from tweet/status evidence. Handle-based lookup is
 * publicly dead (404); a known status URL embeds the author's numeric id. */
export async function resolveXNumericUserId(
  statusUrl: string,
  fetchImpl?: FetchLike
): Promise<{ userId: string; screenName: string } | null> {
  const impl: FetchLike = fetchImpl ?? ((url: string, init?: Record<string, unknown>) => fetch(url, init as RequestInit) as never);
  const idMatch = /(?:status|article)\/(\d+)/.exec(statusUrl);
  if (!idMatch) return null;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), TIMEOUT_MS);
  try {
    const resp = await impl(`${FX_API}/status/${idMatch[1]}`, { signal: controller.signal });
    if (!resp.ok) return null;
    const data = (await resp.json()) as Record<string, unknown>;
    const tweet = (data.tweet ?? data) as Record<string, unknown>;
    const author = tweet.author as Record<string, unknown> | undefined;
    const userId = typeof author?.id === "string" ? author.id : typeof author?.id === "number" ? String(author.id) : null;
    const screenName = typeof author?.screen_name === "string" ? (author.screen_name as string) : "";
    return userId ? { userId, screenName } : null;
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

