import { authorFetch } from "./author-budget";
// Aeon author archive adapter (Issue #12 v1).
//
// Primary archive = the official public GraphQL API (api.aeonmedia.co/graphql)
// authoredArticles cursor chain: author-exact by construction, properly paginated,
// and cleanly separated from the edited-articles surface that dominates SSR profile
// pages. Positive exhaustion = cursor chain walked to hasNextPage=false.

export interface AeonWork {
  url: string;
  title: string;
  published_at: string | null;
  typename: string;
  authors: string[];
}

const TIMEOUT_MS = 15000;
const MAX_PAGES = 100;
const PAGE_SIZE = 12;

interface FetchLike {
  (input: string, init?: Record<string, unknown>): Promise<{ ok: boolean; status: number; text(): Promise<string> }>;
}

const AEON_AUTHORED_ARTICLES_QUERY = `query getAeonUserAuthoredArticles($slug: String!, $afterCursor: String) {
  author(slug: $slug) {
    authoredArticles: articles(site: aeon, first: ${PAGE_SIZE}, after: $afterCursor) {
      nodes { slug title type publishedAt }
      pageInfo { hasNextPage endCursor }
    }
  }
}`;

// Authored text surfaces only; video/audio are not bibliography rows.
const TEXT_TYPES = new Set(["essay", "idea"]);

function aeonTypePath(type: string): string {
  return type === "idea" ? "ideas" : type === "essay" ? "essays" : `${type}s`;
}

export async function walkAeonAuthorArchive(options: {
  authorSlug: string;
  authorDisplayName: string;
  startCursor?: string | null;
  deadlineMs?: number | null;
  fetchImpl?: FetchLike;
  auditRows?: Array<Record<string, unknown>>;
}): Promise<{
  works: AeonWork[];
  exhausted: boolean;
  failure: string | null;
  lastCursor: string | null;
}> {
  const impl: FetchLike = options.fetchImpl ?? ((url: string, init?: Record<string, unknown>) => authorFetch(url, init as RequestInit) as never);
  const works: AeonWork[] = [];
  const seenSlugs = new Set<string>();
  let afterCursor = options.startCursor ?? null;
  const seenCursors = new Set(afterCursor ? [afterCursor] : []);
  const incomplete = (failure: string) => ({ works, exhausted: false, failure, lastCursor: afterCursor });
  let pages = 0;

  while (pages < MAX_PAGES) {
    if (options.deadlineMs != null && Date.now() >= options.deadlineMs) return incomplete("deadline");
    pages += 1;
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), TIMEOUT_MS);
    let payload: unknown;
    try {
      const resp = await impl("https://api.aeonmedia.co/graphql", {
        method: "POST",
        signal: controller.signal,
        headers: {
          "content-type": "application/json",
          "user-agent": "Mozilla/5.0 (compatible; ReaderPod/1.0)",
        },
        body: JSON.stringify({
          query: AEON_AUTHORED_ARTICLES_QUERY,
          variables: { slug: options.authorSlug, afterCursor },
        }),
      });
      clearTimeout(timer);
      if (!resp.ok) {
        return incomplete(`http_${resp.status}`);
      }
      payload = JSON.parse(await resp.text());
    } catch (error) {
      clearTimeout(timer);
      return incomplete(`fetch_error:${error instanceof Error ? error.name : "unknown"}`);
    }

    const data = (payload as { data?: { author?: { authoredArticles?: {
      nodes?: Array<{ slug?: unknown; title?: unknown; type?: unknown; publishedAt?: unknown }>;
      pageInfo?: { hasNextPage?: unknown; endCursor?: unknown };
    } | null } | null } })?.data;
    if (data && data.author === null) {
      return incomplete("author_not_found");
    }
    const authored = data?.author?.authoredArticles ?? null;
    if (!authored || !Array.isArray(authored.nodes)) {
      return incomplete("malformed_graphql_response");
    }

    for (const node of authored.nodes) {
      const slug = String(node?.slug ?? "");
      const type = String(node?.type ?? "");
      if (!slug || !TEXT_TYPES.has(type) || seenSlugs.has(slug)) continue;
      seenSlugs.add(slug);
      const url = `https://aeon.co/${aeonTypePath(type)}/${slug}`;
      const title = String(node?.title ?? "") || slug.replace(/-/g, " ");
      const publishedAt = typeof node?.publishedAt === "string" ? node.publishedAt : null;
      options.auditRows?.push({
        url,
        title,
        date: publishedAt,
        authors: [options.authorDisplayName],
        counted: true,
        count_reason: "counted",
      });
      works.push({
        url,
        title,
        published_at: publishedAt,
        typename: type,
        authors: [options.authorDisplayName],
      });
    }

    const pageInfo = authored.pageInfo ?? {};
    if (typeof pageInfo.hasNextPage !== "boolean") {
      return incomplete("malformed_graphql_response");
    }
    const hasNext = pageInfo.hasNextPage;
    const endCursor = typeof pageInfo.endCursor === "string" && pageInfo.endCursor ? pageInfo.endCursor : null;
    if (!hasNext) {
      return { works, exhausted: true, failure: null, lastCursor: null };
    }
    if (!endCursor?.trim() || seenCursors.has(endCursor)) {
      // Cursor not advancing despite hasNextPage — never loop forever, never claim exhaustion.
      return incomplete("cursor_not_advancing");
    }
    seenCursors.add(endCursor);
    afterCursor = endCursor;
  }

  return incomplete(`page_budget_exceeded:${MAX_PAGES}`);
}
