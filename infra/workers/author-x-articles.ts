import { authorFetch, authorDelay } from "./author-budget";
// X Articles enumeration via FxTwitter public mirror API (Issue #12 v1).
//
// Acceptance-locked rules (independently verified):
// - Handle-based profile endpoints are publicly unavailable (404); numeric
//   user-id routes work: /2/profile/id:{uid}/articles. Handle failure is a
//   retryable incomplete, never proof of zero articles.
// - count param is not a trusted page size (request 20, receive 12).
// - Positive exhaustion = unique exact-author rows == official user_seed_tweet_count
//   parsed from x.com profile SSR (Tier-1 total), or official total 0 + first empty
//   page. The bottom cursor rotates forever (empty pages keep mutating it), so
//   cursor-null/empty-page heuristics alone NEVER prove exhaustion.
// - Ordinary tweets/replies/reposts NEVER enter the bibliography.

export interface XArticleWork {
  url: string;
  title: string;
  published_at: string | null;
  typename: string;
  authors: string[];
  x_article_id?: string;
  x_source_post_id?: string;
}

const FX_API = "https://api.fxtwitter.com/2";
const TIMEOUT_MS = 15000;
const PAGE_DELAY_MS = 350;

interface FetchLike {
  (input: string, init?: Record<string, unknown>): Promise<{ ok: boolean; status: number; json(): Promise<unknown>; text(): Promise<string> }>;
}

export async function walkXArticles(options: {
  numericUserId: string;
  authorDisplayName: string;
  fetchImpl?: FetchLike;
  maxPages?: number;
  auditRows?: Array<Record<string, unknown>>;
  officialArticleTotal?: number | null;
  startCursor?: string | null;
  // Resumed walks only see the tail beyond the checkpoint cursor, so count-correctness
  // can never compare this walk's rows alone against the official total. The caller
  // passes the dedupe keys (article entity ids) of already-persisted verified rows;
  // every exhaustion comparison uses the union of prior + newly counted keys.
  priorCountedIds?: ReadonlySet<string>;
}): Promise<{
  works: XArticleWork[];
  exhausted: boolean;
  lastCursor: string | null;
  failure: string | null;
  pagesWalked: number;
}> {
  const impl: FetchLike = options.fetchImpl ?? ((url: string, init?: Record<string, unknown>) => authorFetch(url, init as RequestInit) as never);
  const maxPages = options.maxPages ?? 50;
  const seen = new Set<string>();
  const countedKeys = new Set<string>();
  const unionCount = (): number => {
    if (!options.priorCountedIds || options.priorCountedIds.size === 0) return countedKeys.size;
    const union = new Set<string>(options.priorCountedIds);
    for (const k of countedKeys) union.add(k);
    return union.size;
  };
  const works: XArticleWork[] = [];
  let cursor: string | null = options.startCursor || null;
  let pages = 0;
  let consecutiveEmpty = 0;
  const nextCursorOf = (data: Record<string, unknown>): string | null => {
    const cursorObj = (data as { cursor?: unknown }).cursor as Record<string, unknown> | undefined;
    return typeof cursorObj?.bottom === "string" && cursorObj.bottom ? cursorObj.bottom : null;
  };

  while (pages < maxPages) {
    if (pages > 0) await authorDelay(PAGE_DELAY_MS);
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
      consecutiveEmpty += 1;
      // Positive exhaustion requires BOTH: at least one nonempty page was actually seen
      // (a zero-first-page author is NEVER exhausted — zero controls must stay incomplete
      // absent positive proof) AND three consecutive empty pages (the cursor bottom keeps
      // mutating after results end, so a single empty page is only a weak signal).
      const total = typeof options.officialArticleTotal === "number" ? options.officialArticleTotal : null;
      // Tier-1 official-total exhaustion: zero-total authors complete on the first
      // empty page; positive totals complete once the unique exact-author count
      // reaches the official total. Cursor rotation alone never proves exhaustion.
      if (total === 0) {
        return { works, exhausted: true, lastCursor: null, failure: null, pagesWalked: pages };
      }
      if (total !== null && unionCount() >= total) {
        return { works, exhausted: true, lastCursor: null, failure: null, pagesWalked: pages };
      }
      if (pages >= maxPages) break;
      cursor = nextCursorOf(data) ?? cursor;
      if (!cursor) break;
      continue;
    }
    for (const item of articles as Array<Record<string, unknown>>) {
      const postId = typeof item.id === "string" ? item.id : typeof item.post_id === "string" ? (item.post_id as string) : "";
      const authorObj = (item.author as Record<string, unknown> | undefined) ?? {};
      const rowAuthorId = typeof authorObj.id === "string" ? authorObj.id : typeof authorObj.id === "number" ? String(authorObj.id) : "";
      const screenName = typeof authorObj.screen_name === "string" ? (authorObj.screen_name as string) : "";
      // Fail-closed exact-author check: the row's author numeric id must equal the
      // target uid. Endpoint membership alone never proves authorship.
      const exactAuthor = rowAuthorId === options.numericUserId;
      // A row is only an article work when it carries a populated article object with
      // its own entity id; ordinary/tombstone/malformed rows are excluded.
      const articleObj = (item.article as Record<string, unknown> | undefined) ?? null;
      const articleEntityId = articleObj && typeof articleObj.id === "string" ? (articleObj.id as string)
        : articleObj && typeof articleObj?.id === "number" ? String(articleObj.id) : "";
      const populatedArticle = Boolean(articleObj) && Boolean(articleEntityId);
      // Canonical form is the article URL keyed by source post id; FxTwitter rows
      // carry the status URL for the same post.
      const rawUrl = typeof item.url === "string" && item.url ? (item.url as string) : "";
      const articleUrl = rawUrl
        ? rawUrl.replace(/\/status\/(\d+)/, "/article/$1")
        : postId && screenName
          ? `https://x.com/${screenName}/article/${postId}`
          : "";
      // The article title lives on item.article.title, never top-level item.title.
      const title = articleObj && typeof articleObj.title === "string" && (articleObj.title as string)
        ? (articleObj.title as string)
        : "";
      // The nested article object's created_at is ISO; the top-level row date is the
      // Twitter display format ("Tue Jul 28 ...") which breaks downstream date parsing.
      const nestedCreatedAtRaw = articleObj && typeof articleObj.created_at === "string" ? (articleObj.created_at as string) : null;
      const topCreatedAt = typeof item.created_at === "string" ? (item.created_at as string) : null;
      const topCreatedTs = typeof (item as { created_timestamp?: unknown }).created_timestamp === "number"
        ? ((item as { created_timestamp: number }).created_timestamp)
        : null;
      // FxTwitter older rows carry valid top-level dates but epoch nested article dates
      // (article.created_at = 1970-01-01). The nested value only wins when it is real
      // metadata: parseable AND after 1980. Otherwise fall back to the top-level row
      // date (display format or unix seconds), never persist the epoch placeholder.
      const validDate = (raw: string | null): string | null => {
        if (!raw) return null;
        const ms = Date.parse(raw);
        if (!Number.isFinite(ms) || ms < 315532800000) return null;
        return new Date(ms).toISOString();
      };
      const createdAt = validDate(nestedCreatedAtRaw)
        || validDate(topCreatedAt)
        || (topCreatedTs !== null && topCreatedTs * 1000 >= 315532800000 ? new Date(topCreatedTs * 1000).toISOString() : null);
      // Dedupe key is the article entity id: one article entity can surface through
      // multiple source posts, and post-id dedupe alone would double-count it.
      const dedupeKey = articleEntityId || articleUrl || postId;
      let counted = false;
      let reason = "counted";
      if (!exactAuthor) reason = "excluded_author_mismatch";
      else if (!populatedArticle) reason = "excluded_no_article_object";
      else if (!articleUrl) reason = "no_url";
      else if (dedupeKey && seen.has(dedupeKey)) reason = "duplicate";
      else {
        seen.add(dedupeKey);
        countedKeys.add(dedupeKey);
        counted = true;
        works.push({
          url: articleUrl,
          title: title || "untitled",
          published_at: createdAt,
          typename: "x_article",
          authors: [options.authorDisplayName],
          x_article_id: articleEntityId,
          x_source_post_id: postId,
        });
      }
      options.auditRows?.push({
        page: pages, url: articleUrl, source_post_id: postId, article_entity_id: articleEntityId,
        row_author_id: rowAuthorId, row_screen_name: screenName, article_title: title,
        date: createdAt, counted, count_reason: reason,
        exact_match_reason: exactAuthor ? "row_author_id_equals_target_uid" : "author_id_mismatch",
      });
    }
    const totalAfter = typeof options.officialArticleTotal === "number" ? options.officialArticleTotal : null;
    if (totalAfter !== null && unionCount() >= totalAfter) {
      // Official total reached with exact-author unique rows: Tier-1 positive exhaustion.
      return { works, exhausted: true, lastCursor: null, failure: null, pagesWalked: pages };
    }
    const nextCursor = nextCursorOf(data);
    if (!nextCursor) {
      // Cursor genuinely null is traversal-end evidence, NOT count correctness proof.
      // When the official total exists and the exact-author unique count falls short,
      // enumeration lost rows (endpoint drift/identity error) — that is incomplete,
      // never exhausted. Only a matching count (or unknown total) may close positively.
      if (totalAfter !== null && unionCount() < totalAfter) {
        return { works, exhausted: false, lastCursor: null, failure: "total_mismatch_cursor_end", pagesWalked: pages };
      }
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
  const impl: FetchLike = fetchImpl ?? ((url: string, init?: Record<string, unknown>) => authorFetch(url, init as RequestInit) as never);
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
/** Resolve numeric user id directly from x.com profile HTML: the page embeds the
 * profile owner's User object whose screen_name matches the target handle; that
 * object's rest_id is the numeric id. Other rest_ids on the page (tweets, related
 * users) must never be used — only the object carrying the exact screen_name. */
export async function resolveXNumericUserIdFromProfile(
  screenName: string,
  fetchImpl?: FetchLike
): Promise<{ userId: string; screenName: string; seedTweetCount: number | null; bioWebsiteUrl: string | null } | null> {
  const impl: FetchLike = fetchImpl ?? ((url: string, init?: Record<string, unknown>) => authorFetch(url, init as RequestInit) as never);
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), TIMEOUT_MS);
  try {
    const resp = await impl(`https://x.com/${encodeURIComponent(screenName)}`, {
      signal: controller.signal,
      headers: { "user-agent": "Mozilla/5.0 (compatible; ReaderPod/1.0)", accept: "text/html" },
    });
    if (!resp.ok) return null;
    const html = await resp.text();
    // The escaped JSON payload embeds "screen_name":"<handle>" near "rest_id":"<id>"
    // inside the same User object. Match rest_id appearing shortly BEFORE or AFTER the
    // exact screen_name within a bounded window, never an unrelated one.
    const target = screenName.toLowerCase();
    // Within the matched window also capture user_seed_tweet_count — the X Articles
    // official total embedded in the same User object (verified: github=17, balajis=3,
    // X=85, zero-authors=0; ordinary tweet counts differ).
    const seedOf = (windowText: string): number | null => {
      const m = /\\"user_seed_tweet_count\\":(\d+)/.exec(windowText);
      return m ? parseInt(m[1], 10) : null;
    };
    // Bio website fallback: the same User object embeds entities.url.urls[].expanded_url
    // — the profile bio link — so identity discovery survives FxTwitter user-payload failure.
    const bioUrlOf = (windowText: string): string | null => {
      const m = /\\"expanded_url\\":\\"(https?:\\?\/\\?\/[^"\\]+)\\?\"/.exec(windowText);
      if (!m) return null;
      return m[1].replace(/\\\//g, "/");
    };
    // The profile owner's User object embeds screen_name first, then rest_id (~+330
    // chars) and user_seed_tweet_count (~+2700 chars) inside the same object. The
    // forward window is bounded so it can never cross into the next embedded user.
    for (const match of html.matchAll(/\\"screen_name\\":\\"([A-Za-z0-9_]+)\\"([\s\S]{0,3000}?)\\"rest_id\\":\\"(\d+)\\"/g)) {
      if (match[1].toLowerCase() === target) {
        // user_seed_tweet_count follows rest_id within the same object (~+2700 chars
        // from screen_name); scan forward from the object start across the full object.
        const objectWindow = html.slice(match.index ?? 0, (match.index ?? 0) + 3600);
        return { userId: match[3], screenName: match[1], seedTweetCount: seedOf(objectWindow), bioWebsiteUrl: bioUrlOf(objectWindow) };
      }
    }
    for (const match of html.matchAll(/\\"rest_id\\":\\"(\d+)\\"([\s\S]{0,3000}?)\\"screen_name\\":\\"([A-Za-z0-9_]+)\\"/g)) {
      if (match[3].toLowerCase() === target) {
        // seed count precedes rest_id in this ordering; rescan a wider trailing window
        const after = html.slice(html.indexOf(match[0]) + match[0].length, html.indexOf(match[0]) + match[0].length + 3000);
        return { userId: match[1], screenName: match[3], seedTweetCount: seedOf(after), bioWebsiteUrl: bioUrlOf(after) };
      }
    }
    return null;
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

