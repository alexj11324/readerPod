import { authorFetch } from "./author-budget";
// The Atlantic author deep-archive adapter (Tier-2 cursor exhaustion).
//
// The Atlantic author pages are client-rendered rivers backed by an official
// GraphQL cursor pagination API. The public SSR HTML embeds everything needed
// to walk it: GRAPHQL_API_URL and the public frontend GRAPHQL_API_KEY in the
// runtime config, plus the initial river edges and endCursor inside
// __NEXT_DATA__.props.pageProps.urqlState. The cursor is a stable base64
// `datetime|articleId` continuation token, so a walk interrupted by transient
// failure can resume exactly where it stopped.
//
// Acceptance semantics (Issue #12): works count only when the node's authors
// exactly include the target author; completed requires hasNextPage=false
// (positive cursor exhaustion); 429/5xx/timeout yield a resumable partial with
// the last cursor — never a guess, never silently completed.

export interface AtlanticArchiveWork {
  title: string;
  url: string;
  published_at: string | null;
  authors: string[];
  typename: string;
}

export interface AtlanticArchiveResult {
  works: AtlanticArchiveWork[];
  exhausted: boolean;
  /** Last successful cursor (base64 datetime|articleId) for resumable continuation. */
  lastCursor: string | null;
  pagesWalked: number;
  failure: "none" | "transient" | "definitive" | string;
}

const ATLANTIC_GRAPHQL_QUERY = `query AuthorLatestPage($slug: String!, $after: String) {
  author(slug: $slug) {
    river(first: 40, after: $after) {
      edges { cursor node { __typename id title dek url authors { id displayName url } datePublished } }
      pageInfo { hasNextPage endCursor }
    }
  }
}`;

const FETCH_TIMEOUT_MS = 15000;
const MAX_PAGES_PER_WALK = 120;

interface FetchLike {
  (input: string, init?: Record<string, unknown>): Promise<{
    ok: boolean;
    status: number;
    text(): Promise<string>;
  }>;
}

async function fetchWithTimeout(
  url: string,
  init: Record<string, unknown>,
  fetchImpl: FetchLike
): Promise<{ ok: boolean; status: number; text(): Promise<string> }> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), FETCH_TIMEOUT_MS);
  try {
    return await fetchImpl(url, { ...init, signal: controller.signal });
  } finally {
    clearTimeout(timer);
  }
}

function extractRuntimeConfig(html: string): { apiUrl: string | null; apiKey: string | null } {
  const apiUrl = /GRAPHQL_API_URL["':\s]+(https?:[^"',}]+)/.exec(html)?.[1] ?? null;
  const apiKey = /GRAPHQL_API_KEY["':\s]+([A-Za-z0-9_-]{10,})/.exec(html)?.[1] ?? null;
  return { apiUrl, apiKey };
}

function extractInitialRiver(html: string): {
  edges: Array<{ cursor: string; node: Record<string, unknown> }>;
  endCursor: string | null;
  hasNextPage: boolean | null;
} {
  const empty = { edges: [], endCursor: null, hasNextPage: null };
  const nextDataMatch = /<script id="__NEXT_DATA__" type="application\/json">([\s\S]*?)<\/script>/.exec(html);
  if (!nextDataMatch) return empty;
  try {
    const nextData = JSON.parse(nextDataMatch[1]);
    const urqlState = nextData?.props?.pageProps?.urqlState;
    if (!urqlState || typeof urqlState !== "object") return empty;
    for (const key of Object.keys(urqlState)) {
      const entry = urqlState[key];
      const dataRaw = entry?.data;
      if (!dataRaw) continue;
      let data: unknown = dataRaw;
      if (typeof dataRaw === "string") {
        try {
          data = JSON.parse(dataRaw);
        } catch {
          continue;
        }
      }
      const river = (data as Record<string, unknown>)?.author as Record<string, unknown> | undefined;
      const riverObj = river?.river as Record<string, unknown> | undefined;
      const edges = riverObj?.edges;
      const pageInfo = riverObj?.pageInfo as Record<string, unknown> | undefined;
      if (Array.isArray(edges)) {
        return {
          edges: edges as Array<{ cursor: string; node: Record<string, unknown> }>,
          endCursor: typeof pageInfo?.endCursor === "string" ? pageInfo.endCursor : null,
          hasNextPage: typeof pageInfo?.hasNextPage === "boolean" ? pageInfo.hasNextPage : null,
        };
      }
    }
  } catch {
    // fall through to empty
  }
  return empty;
}

function normalizeWork(node: Record<string, unknown>): AtlanticArchiveWork | null {
  let title = typeof node.title === "string" ? node.title.trim() : "";
  const url = typeof node.url === "string" ? node.url.trim() : "";
  if (!url) return null;
  if (!title) {
    // Blank-title nodes are real works (the API occasionally emits them); dropping
    // them silently loses recall. Derive a fallback from the URL slug.
    const slug = /\/archive\/\d{4}\/\d{2}\/([^/]+)\/\d+\/?$/.exec(url)?.[1]
      ?? /\/([^/]+)\/\d+\/?$/.exec(url)?.[1]
      ?? "";
    title = slug.replace(/-/g, " ").replace(/\s+/g, " ").trim() || "untitled";
  }
  const authorsRaw = Array.isArray(node.authors) ? node.authors : [];
  const authors = authorsRaw
    .map((a) => (a && typeof a === "object" ? String((a as Record<string, unknown>).displayName ?? "").trim() : ""))
    .filter(Boolean);
  const absoluteUrl = url.startsWith("http") ? url : `https://www.theatlantic.com${url}`;
  return {
    title,
    url: absoluteUrl,
    published_at: typeof node.datePublished === "string" ? node.datePublished : null,
    authors,
    typename: typeof node.__typename === "string" ? node.__typename : "unknown",
  };
}

function exactAuthorMatch(authors: string[], targetName: string): boolean {
  const normalizedTarget = targetName.trim().toLowerCase().replace(/\s+/g, " ");
  return authors.some((a) => a.trim().toLowerCase().replace(/\s+/g, " ") === normalizedTarget);
}

export interface AtlanticAuditEdge {
  cursor: string | null;
  page_index: number;
  url: string;
  title: string;
  date: string | null;
  typename: string;
  authors: string[];
  counted: boolean;
  count_reason: string;
}

export async function walkAtlanticAuthorArchive(options: {
  authorSlug: string;
  authorDisplayName: string;
  startCursor?: string | null;
  fetchImpl?: FetchLike;
  maxPages?: number;
  auditEdges?: AtlanticAuditEdge[];
  /** Invocation wall-clock deadline (epoch ms): stop starting new pages once crossed;
   *  the unconsumed cursor persists into the continuation ledger for exact resume. */
  deadlineMs?: number | null;
}): Promise<AtlanticArchiveResult> {
  const fetchImpl: FetchLike =
    options.fetchImpl ??
    ((url: string, init?: Record<string, unknown>) => authorFetch(url, init as RequestInit) as never);
  const maxPages = options.maxPages ?? MAX_PAGES_PER_WALK;
  const authorPageUrl = `https://www.theatlantic.com/author/${options.authorSlug}/`;

  const result: AtlanticArchiveResult = {
    works: [],
    exhausted: false,
    lastCursor: options.startCursor ?? null,
    pagesWalked: 0,
    failure: "none",
  };

  let apiUrl: string | null = null;
  let apiKey: string | null = null;
  let cursor: string | null = options.startCursor ?? null;
  let hasNextPage = true;
  const seenUrls = new Set<string>();
  const seenCursors = new Set(cursor ? [cursor] : []);
  // A missing flag or a stalled cursor must leave the last good checkpoint
  // available. Keep any readable articles even if the metadata is incomplete.
  function advance(hasNext: unknown, next: unknown): boolean {
    if (hasNext === false) {
      hasNextPage = false;
      return true;
    }
    if (hasNext !== true || typeof next !== "string" || !next.trim() || seenCursors.has(next)) {
      result.failure = "transient";
      return false;
    }
    seenCursors.add(next);
    cursor = next;
    result.lastCursor = next;
    return true;
  }

  try {
    if (!options.startCursor) {
      const ssrResp = await fetchWithTimeout(authorPageUrl, {
        headers: { "user-agent": "Frontend/1.0 (The Atlantic)", accept: "text/html" },
      }, fetchImpl);
      if (ssrResp.status === 404) {
        result.failure = "definitive";
        return result;
      }
      if (!ssrResp.ok) {
        result.failure = "transient";
        return result;
      }
      const html = await ssrResp.text();
      const config = extractRuntimeConfig(html);
      apiUrl = config.apiUrl;
      apiKey = config.apiKey;
      const initial = extractInitialRiver(html);
      for (const edge of initial.edges) {
        const work = normalizeWork(edge.node ?? {});
        const typename = String((edge.node as Record<string, unknown>)?.__typename ?? "unknown");
        const isTextKind = typename === "BlogArticle" || typename === "MagazineArticle" || typename === "unknown";
        const counted = !!work && isTextKind && !seenUrls.has(work.url) && exactAuthorMatch(work.authors, options.authorDisplayName);
        options.auditEdges?.push({
          cursor: edge.cursor ?? null,
          page_index: 0,
          url: work?.url ?? "",
          title: work?.title ?? "",
          date: work?.published_at ?? null,
          typename,
          authors: work?.authors ?? [],
          counted,
          count_reason: !work ? "unparsable_node" : !isTextKind ? "excluded_non_text_video" : seenUrls.has(work.url) ? "duplicate_url" : !exactAuthorMatch(work.authors, options.authorDisplayName) ? "author_mismatch" : "counted",
        });
        if (counted && work) {
          seenUrls.add(work.url);
          result.works.push(work);
        }
      }
      if (!advance(initial.hasNextPage, initial.endCursor)) return result;
    }

    while (hasNextPage && result.pagesWalked < maxPages) {
      if (typeof options.deadlineMs === "number" && Date.now() >= options.deadlineMs) break;
      if (!apiUrl || !apiKey) {
        // Continuation from a persisted cursor still needs the runtime config;
        // fetch it cheaply from the author page without re-walking the SSR river.
        const ssrResp = await fetchWithTimeout(authorPageUrl, {
          headers: { "user-agent": "Frontend/1.0 (The Atlantic)", accept: "text/html" },
        }, fetchImpl);
        if (!ssrResp.ok) {
          result.failure = "transient";
          return result;
        }
        const config = extractRuntimeConfig(await ssrResp.text());
        apiUrl = config.apiUrl;
        apiKey = config.apiKey;
        if (!apiUrl || !apiKey) {
          result.failure = "definitive";
          return result;
        }
      }

      let resp;
      try {
        resp = await fetchWithTimeout(apiUrl, {
          method: "POST",
          headers: {
            "content-type": "application/json",
            "x-api-key": apiKey,
            "x-forwarded-host": "www.theatlantic.com",
            "user-agent": "Frontend/1.0 (The Atlantic)",
          },
          body: JSON.stringify({
            operationName: "AuthorLatestPage",
            query: ATLANTIC_GRAPHQL_QUERY,
            variables: { slug: options.authorSlug, after: cursor },
          }),
        }, fetchImpl);
      } catch {
        result.failure = "transient";
        return result;
      }
      if (resp.status === 429 || resp.status >= 500 || resp.status === 403) {
        result.failure = "transient";
        return result;
      }
      if (!resp.ok) {
        result.failure = "transient";
        return result;
      }

      let payload: unknown;
      try {
        payload = JSON.parse(await resp.text());
      } catch {
        result.failure = "transient";
        return result;
      }
      const river = (payload as Record<string, unknown>)?.data as Record<string, unknown> | undefined;
      const author = river?.author as Record<string, unknown> | undefined;
      const riverObj = author?.river as Record<string, unknown> | undefined;
      const pageInfo = riverObj?.pageInfo as Record<string, unknown> | undefined;
      if (!Array.isArray(riverObj?.edges)) {
        result.failure = "transient";
        return result;
      }

      const edges = riverObj.edges as Array<{ cursor: string; node: Record<string, unknown> }>;
      result.pagesWalked += 1;
      for (const edge of edges) {
        const work = normalizeWork(edge.node ?? {});
        const typename = String((edge.node as Record<string, unknown>)?.__typename ?? "unknown");
        const isTextKind = typename === "BlogArticle" || typename === "MagazineArticle" || typename === "unknown";
        const counted = !!work && isTextKind && !seenUrls.has(work.url) && exactAuthorMatch(work.authors, options.authorDisplayName);
        options.auditEdges?.push({
          cursor: edge.cursor ?? null,
          page_index: result.pagesWalked,
          url: work?.url ?? "",
          title: work?.title ?? "",
          date: work?.published_at ?? null,
          typename,
          authors: work?.authors ?? [],
          counted,
          count_reason: !work ? "unparsable_node" : !isTextKind ? "excluded_non_text_video" : seenUrls.has(work.url) ? "duplicate_url" : !exactAuthorMatch(work.authors, options.authorDisplayName) ? "author_mismatch" : "counted",
        });
        if (counted && work) {
          seenUrls.add(work.url);
          result.works.push(work);
        }
      }
      if (!advance(pageInfo?.hasNextPage, pageInfo?.endCursor)) return result;
    }

    result.exhausted = !hasNextPage;
    return result;
  } catch {
    result.failure = "transient";
    return result;
  }
}

export interface PublisherDeepArchiveWork {
  title: string;
  url: string;
  published_at: string | null;
  authors: string[];
}

export interface PublisherDeepArchiveResult {
  works: PublisherDeepArchiveWork[];
  exhausted: boolean;
  lastCursor: string | null;
  failure: "none" | "transient" | "definitive" | string;
  adapter: string;
  /** Actual archive page URLs the adapter successfully walked — merged into the
   * fetched ledger so generic pagination ledger entries for the same archive are
   * reconciled as consumed instead of re-fetched forever. */
  fetchedArchivePageUrls: string[];
}

/**
 * Capability-dispatched publisher deep-archive walk. Adapter modules own their
 * publisher-specific knowledge; enrichment stays domain-agnostic (AGENTS.md D9:
 * no hardcoded editorial domain branching in authors.ts). Publishers without a
 * machine-readable deep-archive adapter return null — the caller keeps the
 * sliding-window feed semantics (never completed).
 */
import { walkAthleticAuthorArchive, extractAthleticAuthorId } from "./author-athletic-archive";

export async function walkPublisherDeepArchive(options: {
  publisherDomain: string;
  archiveUrl: string;
  authorDisplayName: string;
  resumeCursor?: string | null;
  deadlineMs?: number | null;
}): Promise<PublisherDeepArchiveResult | null> {
  const pageMatch = /^page:(\d+)$/.exec(options.resumeCursor || "");
  const pageCursor = pageMatch && Number.isSafeInteger(Number(pageMatch[1])) ? Number(pageMatch[1]) : null;
  if (options.publisherDomain === "vox.com") {
    const slugMatch = /\/authors?\/([^/?#]+)/.exec(options.archiveUrl);
    if (!slugMatch) return null;
    const { walkVoxAuthorArchive } = await import("./author-vox-archive");
    const walk = await walkVoxAuthorArchive({
      authorSlug: slugMatch[1],
      authorDisplayName: options.authorDisplayName,
      ...(pageCursor ? { startPage: pageCursor } : {}),
      ...(typeof options.deadlineMs === "number" ? { deadlineMs: options.deadlineMs } : {}),
    });
    return {
      works: walk.works,
      exhausted: walk.exhausted,
      lastCursor: walk.exhausted ? null : `page:${walk.lastPage + 1}`,
      failure: walk.failure,
      adapter: "vox_ssr_archive_pages",
      fetchedArchivePageUrls: walk.fetchedPageUrls,
    };
  }
  if (
    options.publisherDomain === "theathletic.com" ||
    (options.publisherDomain === "nytimes.com" && /\/athletic\//.test(options.archiveUrl))
  ) {
    try {
      const pageResp = await authorFetch(options.archiveUrl, {
        headers: { "user-agent": "Mozilla/5.0 (compatible; ReaderPod/1.0)" },
      });
      if (!pageResp.ok) return null;
      const html = await pageResp.text();
      const feedId = extractAthleticAuthorId(html);
      if (feedId === null) return null;
      const walk = await walkAthleticAuthorArchive({
        authorFeedId: feedId,
        startPage: pageCursor ?? 0,
        authorDisplayName: options.authorDisplayName,
      });
      return {
        works: walk.works,
        exhausted: walk.exhausted,
        lastCursor: walk.exhausted ? null : `page:${walk.lastPage + 1}`,
        failure: walk.failure === null ? "none" : /^http_(404|410)$/.test(walk.failure) ? "definitive" : "transient",
        adapter: "theathletic_graphql_pages",
        fetchedArchivePageUrls: [options.archiveUrl],
      };
    } catch {
      return null;
    }
  }
  if (options.publisherDomain === "newyorker.com") {
    const slugMatch = /\/contributors\/([^/?#]+)/.exec(options.archiveUrl);
    if (!slugMatch) return null;
    try {
      const { walkNewYorkerContributorArchive } = await import("./author-newyorker-archive");
      const walk = await walkNewYorkerContributorArchive({
        contributorPath: `/contributors/${slugMatch[1]}`,
        authorDisplayName: options.authorDisplayName,
      });
      return {
        works: walk.works,
        exhausted: walk.exhausted,
        lastCursor: walk.exhausted ? null : `page:${walk.lastPage}`,
        failure: walk.failure === null ? "none" : walk.failure.startsWith("total_mismatch") || /^http_(404|410)$/.test(walk.failure) ? "definitive" : "transient",
        adapter: "newyorker_verso_ssr_pages",
        fetchedArchivePageUrls: [options.archiveUrl],
      };
    } catch {
      return null;
    }
  }
  if (options.publisherDomain === "aeon.co") {
    const slugMatch = /\/users\/([^/?#]+)/.exec(options.archiveUrl);
    if (!slugMatch) return null;
    try {
      const { walkAeonAuthorArchive } = await import("./author-aeon-archive");
      const walk = await walkAeonAuthorArchive({
        authorSlug: slugMatch[1],
        startCursor: options.resumeCursor,
        deadlineMs: options.deadlineMs,
        authorDisplayName: options.authorDisplayName,
      });
      return {
        works: walk.works,
        exhausted: walk.exhausted,
        lastCursor: walk.lastCursor,
        failure: walk.failure === null ? "none" : /^http_(404|410)$/.test(walk.failure) ? "definitive" : "transient",
        adapter: "aeon_ssr_author_page",
        fetchedArchivePageUrls: [options.archiveUrl],
      };
    } catch {
      return null;
    }
  }
  if (options.publisherDomain === "theatlantic.com") {
    const slugMatch = /\/author\/([^/?#]+)/.exec(options.archiveUrl);
    if (!slugMatch) return null;
    const walk = await walkAtlanticAuthorArchive({
      authorSlug: slugMatch[1],
      startCursor: options.resumeCursor,
      authorDisplayName: options.authorDisplayName,
      ...(typeof options.deadlineMs === "number" ? { deadlineMs: options.deadlineMs } : {}),
    });
    return {
      works: walk.works,
      exhausted: walk.exhausted,
      lastCursor: walk.exhausted ? null : walk.lastCursor,
      failure: walk.failure,
      adapter: "atlantic_graphql_cursor",
      fetchedArchivePageUrls: [options.archiveUrl],
    };
  }
  return null;
}
