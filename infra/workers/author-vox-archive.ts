import { authorFetch } from "./author-budget";
// Vox (Chorus/WordPress) author deep-archive adapter (Tier-1 official-total exhaustion).
//
// Vox author archive pages server-render the posts connection into
// __NEXT_DATA__.props.pageProps.hydration.responses[].data.node.posts with
// pageInfo { hasNextPage, totalPages } and nodes carrying title/permalink/
// publishedAt/authors/resourceType. The public wp-json REST is credential-gated
// (401), but the SSR pages at /authors/{slug}/archives/{n} are fully public —
// walking them to totalPages with the official total aligned is positive
// exhaustion evidence, not a sliding window.

export interface VoxArchiveWork {
  title: string;
  url: string;
  published_at: string | null;
  authors: string[];
  typename: string;
}

export interface VoxArchiveResult {
  works: VoxArchiveWork[];
  exhausted: boolean;
  totalPages: number | null;
  pagesWalked: number;
  fetchedPageUrls: string[];
  lastPage: number;
  failure: "none" | "transient" | "definitive" | "bot_blocked" | "archive_absent" | "first_page_empty_unproven" | string;
}

const VOX_FETCH_TIMEOUT_MS = 15000;
const VOX_MAX_PAGES_PER_WALK = 200;

interface FetchLike {
  (input: string, init?: Record<string, unknown>): Promise<{
    ok: boolean;
    status: number;
    text(): Promise<string>;
  }>;
}

async function voxFetch(
  url: string,
  fetchImpl: FetchLike
): Promise<{ ok: boolean; status: number; text(): Promise<string> }> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), VOX_FETCH_TIMEOUT_MS);
  try {
    return await fetchImpl(url, {
      headers: { "user-agent": "ReaderPod/1.0 (+https://readerpod.app)", accept: "text/html" },
      signal: controller.signal,
    });
  } finally {
    clearTimeout(timer);
  }
}

function extractPostsConnection(html: string): {
  nodes: Array<Record<string, unknown>>;
  hasNextPage: boolean | null;
  totalPages: number | null;
} {
  const empty = { nodes: [], hasNextPage: null, totalPages: null };
  const match = /<script id="__NEXT_DATA__" type="application\/json">([\s\S]*?)<\/script>/.exec(html);
  if (!match) return empty;
  try {
    const nextData = JSON.parse(match[1]);
    const responses = nextData?.props?.pageProps?.hydration?.responses;
    if (!Array.isArray(responses)) return empty;
    for (const resp of responses) {
      const posts = resp?.data?.node?.posts;
      if (posts && Array.isArray(posts.nodes)) {
        const pageInfo = posts.pageInfo ?? {};
        return {
          nodes: posts.nodes as Array<Record<string, unknown>>,
          hasNextPage: typeof pageInfo.hasNextPage === "boolean" ? pageInfo.hasNextPage : null,
          totalPages: typeof pageInfo.totalPages === "number" ? pageInfo.totalPages : null,
        };
      }
    }
  } catch {
    // fall through
  }
  return empty;
}

function exactNameMatch(authors: string[], target: string): boolean {
  const norm = target.trim().toLowerCase().replace(/\s+/g, " ");
  return authors.some((a) => a.trim().toLowerCase().replace(/\s+/g, " ") === norm);
}

export interface VoxAuditRow {
  page: number;
  url: string;
  title: string;
  date: string | null;
  typename: string;
  resource_type: string;
  authors: string[];
  counted: boolean;
  count_reason: string;
}

export async function walkVoxAuthorArchive(options: {
  authorSlug: string;
  authorDisplayName: string;
  startPage?: number;
  fetchImpl?: FetchLike;
  maxPages?: number;
  auditRows?: VoxAuditRow[];
  perPageCounts?: number[];
  /** Invocation wall-clock deadline (epoch ms): stop starting new pages once crossed;
   *  the unconsumed page cursor persists into the continuation ledger for exact resume. */
  deadlineMs?: number | null;
}): Promise<VoxArchiveResult> {
  const fetchImpl: FetchLike =
    options.fetchImpl ??
    ((url: string, init?: Record<string, unknown>) => authorFetch(url, init as RequestInit) as never);
  const maxPages = options.maxPages ?? VOX_MAX_PAGES_PER_WALK;
  const result: VoxArchiveResult = {
    works: [],
    exhausted: false,
    totalPages: null,
    pagesWalked: 0,
    fetchedPageUrls: [],
    lastPage: (options.startPage ?? 1) - 1,
    failure: "none",
  };
  const seenUrls = new Set<string>();
  let page = options.startPage ?? 1;
  let hasNextPage = true;

  while (hasNextPage && result.pagesWalked < maxPages) {
    if (typeof options.deadlineMs === "number" && Date.now() >= options.deadlineMs) break;
    const url =
      page === 1
        ? `https://www.vox.com/authors/${options.authorSlug}`
        : `https://www.vox.com/authors/${options.authorSlug}/archives/${page}`;
    let resp;
    try {
      resp = await voxFetch(url, fetchImpl);
    } catch {
      result.failure = "transient";
      return result;
    }
    if (resp.status === 404 || resp.status === 410) {
      if (page === 1) {
        // A first-page 404/410 means the author archive is absent or the slug is wrong —
        // an adapter-candidate failure, never positive proof of an empty archive.
        result.failure = "archive_absent";
        return result;
      }
      // A missing page contradicts the preceding page's explicit continuation.
      // Keep the last valid position so a later pass can retry this page.
      result.failure = "transient";
      return result;
    }
    if (!resp.ok) {
      result.failure = resp.status === 403 || resp.status === 401 ? "bot_blocked" : "transient";
      return result;
    }
    const conn = extractPostsConnection(await resp.text().catch(() => ""));
    if (conn.nodes.length === 0) {
      // Zero rows on page one with no positive pageInfo proof of an empty archive is
      // markup drift / anti-bot / parse failure — retryable incomplete, never definitive.
      if (page === 1 && conn.totalPages === 0 && conn.hasNextPage !== true) {
        result.exhausted = true;
        return result;
      }
      result.failure = page === 1 ? "first_page_empty_unproven" : "transient";
      return result;
    }
    if (conn.totalPages !== null) result.totalPages = conn.totalPages;

    options.perPageCounts?.push(conn.nodes.length);
    for (const node of conn.nodes) {
      const title = typeof node.title === "string" ? node.title.trim() : "";
      const permalink = typeof node.permalink === "string" ? node.permalink.trim() : "";
      const authorsRaw = Array.isArray(node.authors) ? node.authors : [];
      const authors = authorsRaw
        .map((a) => (a && typeof a === "object" ? String((a as Record<string, unknown>).name ?? "").trim() : ""))
        .filter(Boolean);
      const parsed = !!title && !!permalink;
      const dupe = parsed && seenUrls.has(permalink);
      const match = exactNameMatch(authors, options.authorDisplayName);
      // Evidence-based text scope (same contract as the independent baseline): the real
      // discriminator is resourceType — "post" rows are text articles; video/gallery/audio
      // resource types are non-text surface and must never enter the authoritative text
      // bibliography. __typename is always PostResourceType and carries no kind signal.
      const resourceType = typeof node.resourceType === "string" ? node.resourceType.toLowerCase() : "unknown";
      const isText = resourceType === "post";
      const counted = parsed && !dupe && match && isText;
      options.auditRows?.push({
        page,
        url: permalink,
        title,
        date: typeof node.publishedAt === "string" ? node.publishedAt : null,
        typename: typeof node.__typename === "string" ? node.__typename : "unknown",
        resource_type: resourceType,
        authors,
        counted,
        count_reason: !parsed ? "unparsable_node" : dupe ? "duplicate_url" : !match ? "author_mismatch" : !isText ? "excluded_non_text_resource_type" : "counted",
      });
      if (!counted) continue;
      seenUrls.add(permalink);
      result.works.push({
        title,
        url: permalink,
        published_at: typeof node.publishedAt === "string" ? node.publishedAt : null,
        authors,
        typename: typeof node.__typename === "string" ? node.__typename : "unknown",
      });
    }

    // Keep verified rows from an incomplete response, but only checkpoint a
    // page whose continuation agrees with the publisher's page count.
    if (conn.hasNextPage === null ||
        (result.totalPages !== null && (page > result.totalPages || conn.hasNextPage !== (page < result.totalPages)))) {
      result.failure = "transient";
      return result;
    }
    result.pagesWalked += 1;
    result.fetchedPageUrls.push(url);
    result.lastPage = page;
    hasNextPage = conn.hasNextPage;
    if (!hasNextPage) {
      result.exhausted = true;
      return result;
    }
    page += 1;
  }
  return result;
}
