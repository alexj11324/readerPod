import { authorFetch } from "./author-budget";
// The Athletic internal GraphQL deep archive adapter (Issue #12 v1).
//
// Public internal GraphQL — no login/cookie/api key. feedMulligan pagination:
// page0=25 rows, pages 1..N=20 rows, hasNextPage=false = positive exhaustion.
// totalCount is feed cardinality (may include hero dupes), never trusted as
// unique-work count; acceptance is raw/unique/exact-author row accounting.

export interface AthleticWork {
  url: string;
  title: string;
  published_at: string | null;
  typename: string;
  authors: string[];
  consumable_id: string | null;
}

export interface AthleticAuditRow {
  page: number;
  url: string;
  title: string;
  date: string | null;
  date_source: "started_at" | "url_path" | "none";
  typename: string;
  content_kind: string;
  display_byline: string;
  visible_chad_exact: boolean;
  archive_associated: boolean;
  attribution_state: "sole_exact" | "explicit_cobyline" | "collective_archive_associated" | "true_mismatch" | "unresolved";
  counted: boolean;
  count_reason: string;
}

const ATHLETIC_QUERY = `query AuthorFeedQuery($feed: String!, $feed_id: Int, $page: Int!) {
  feedMulligan(feed: $feed, feed_id: $feed_id, page: $page) {
    layouts { contents { __typename ... on ArticleConsumable { id consumable_id type title permalink started_at author { first_name last_name } } } }
    pageInfo { currentPage hasNextPage hasPreviousPage totalCount }
  }
}`;

const TIMEOUT_MS = 20000;

interface FetchLike {
  (input: string, init?: Record<string, unknown>): Promise<{
    ok: boolean; status: number; json(): Promise<unknown>; text(): Promise<string>;
  }>;
}

function normName(value: string): string {
  return value.toLowerCase().replace(/\s+/g, " ").trim();
}

export function extractAthleticAuthorId(html: string): number | null {
  // SSR author page embeds pageProps.author.id
  const m = /"author"\s*:\s*\{[^{}]*"id"\s*:\s*(\d+)/.exec(html)
    ?? /\\"author\\":\{\\"id\\":(\d+)/.exec(html)
    ?? /"author"\s*:\s*\{\s*"id"\s*:\s*(\d+)/.exec(html);
  if (m) return parseInt(m[1], 10);
  const m2 = /pageProps[\s\S]{0,2000}?"author"[\s\S]{0,200}?"id"\s*:\s*(\d+)/.exec(html);
  return m2 ? parseInt(m2[1], 10) : null;
}

export async function walkAthleticAuthorArchive(options: {
  authorFeedId: number;
  authorDisplayName: string;
  startPage?: number;
  fetchImpl?: FetchLike;
  maxPages?: number;
  auditRows?: AthleticAuditRow[];
}): Promise<{
  works: AthleticWork[];
  exhausted: boolean;
  lastPage: number;
  failure: string | null;
  totalCount: number | null;
}> {
  const impl: FetchLike = options.fetchImpl ?? ((url: string, init?: Record<string, unknown>) => authorFetch(url, init as RequestInit) as never);
  const target = normName(options.authorDisplayName);
  const maxPages = options.maxPages ?? 120;
  const seen = new Set<string>();
  const works: AthleticWork[] = [];
  let page = options.startPage ?? 0;
  let lastPage = page - 1;
  let totalCount: number | null = null;

  for (let n = 0; n < maxPages; n++) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), TIMEOUT_MS);
    let data: Record<string, unknown> | null = null;
    let status = 0;
    try {
      const resp = await impl("https://api.theathletic.com/graphql", {
        method: "POST",
        signal: controller.signal,
        headers: {
          "content-type": "application/json",
          accept: "application/json",
          origin: "https://www.nytimes.com",
          "user-agent": "Mozilla/5.0 (compatible; ReaderPod/1.0)",
        },
        body: JSON.stringify({
          operationName: "AuthorFeedQuery",
          query: ATHLETIC_QUERY,
          variables: { feed: "author", feed_id: options.authorFeedId, page },
        }),
      });
      status = resp.status;
      if (!resp.ok) {
        clearTimeout(timer);
        return { works, exhausted: false, lastPage, failure: `http_${status}`, totalCount };
      }
      data = (await resp.json()) as Record<string, unknown>;
    } catch (error) {
      clearTimeout(timer);
      return { works, exhausted: false, lastPage, failure: `fetch_error:${error instanceof Error ? error.name : "unknown"}`, totalCount };
    }
    clearTimeout(timer);

    const fm = (data?.data as Record<string, unknown> | undefined)?.feedMulligan as Record<string, unknown> | undefined;
    if (!fm || !Array.isArray(fm.layouts)) {
      return { works, exhausted: false, lastPage, failure: "malformed_response", totalCount };
    }
    const pageInfo = fm.pageInfo as Record<string, unknown> | undefined;
    if (totalCount === null && typeof pageInfo?.totalCount === "number") totalCount = pageInfo.totalCount as number;
    const layouts = fm.layouts as Array<Record<string, unknown>>;
    let rowsThisPage = 0;
    for (const layout of layouts) {
      const contents = Array.isArray(layout.contents) ? (layout.contents as Array<Record<string, unknown>>) : [];
      for (const node of contents) {
        const typename = typeof node.__typename === "string" ? node.__typename : "";
        if (typename !== "ArticleConsumable") continue;
        rowsThisPage += 1;
        const permalink = typeof node.permalink === "string" ? node.permalink : "";
        const title = typeof node.title === "string" ? node.title : "";
        const typename2 = typeof node.type === "string" ? (node.type as string) : typename;
        const startedAt = typeof node.started_at === "string" && node.started_at ? node.started_at : null;
        const urlEarly = permalink.startsWith("http") ? permalink : permalink ? `https://www.nytimes.com${permalink}` : "";
        const urlDate = /athletic\/\d+\/(\d{4})\/(\d{2})\/(\d{2})\//.exec(urlEarly);
        const dateValue = startedAt ?? (urlDate ? `${urlDate[1]}-${urlDate[2]}-${urlDate[3]}` : null);
        const dateSource: "started_at" | "url_path" | "none" = startedAt ? "started_at" : urlDate ? "url_path" : "none";
        const author = node.author as Record<string, unknown> | undefined;
        const authorName = author
          ? `${typeof author.first_name === "string" ? author.first_name : ""} ${typeof author.last_name === "string" ? author.last_name : ""}`.trim()
          : "";
        const authors = authorName ? [authorName] : [];
        const url = urlEarly;
        const dedupeKey = url || (typeof node.consumable_id === "string" ? `cid:${node.consumable_id}` : "");
        // SCHEMA DEFINITION (acceptance-locked): sole_exact = the only named NATURAL
        // PERSON is the target author; collective staff entities ("The Athletic Staff",
        // "The Athletic NFL staff") are not natural-person coauthors and are ignored
        // for the coauthor count. Thus "Chad Graff and The Athletic Staff" classifies
        // as sole_exact, while "Chad Graff and Josh Kendall" is explicit_cobyline.
        // The Athletic joins co-authors into one display string. Attribution states:
        // sole_exact (only Chad) / explicit_cobyline (Chad among named people) /
        // collective_archive_associated ("The Athletic NFL Staff", "X, Y and more"
        // — Chad not visible but the row lives in his author archive; cannot be
        // negative-proofed from the feed alone) / true_mismatch (explicit other people).
        const displayByline = authorName;
        const rawParts = authorName.split(/,|\s+and\s+/i).map((p) => p.trim()).filter(Boolean);
        const isCollective = /staff|and more/i.test(authorName);
        const chadVisible = rawParts.some((p) => normName(p) === target);
        const otherPeopleVisible = rawParts.some((p) => normName(p) !== target && !/staff|and more/i.test(p));
        let attributionState: "sole_exact" | "explicit_cobyline" | "collective_archive_associated" | "true_mismatch" | "unresolved";
        if (chadVisible && rawParts.filter((p) => !/staff|and more/i.test(p)).length === 1) {
          attributionState = "sole_exact";
        } else if (chadVisible) {
          attributionState = "explicit_cobyline";
        } else if (isCollective) {
          attributionState = "collective_archive_associated";
        } else if (otherPeopleVisible) {
          attributionState = "true_mismatch";
        } else {
          attributionState = "unresolved";
        }
        const contentKind = /discussion/i.test(typename2) ? "discussion" : /qanda|q&a/i.test(typename2) ? "qanda" : "article";
        // Counted = explicit visible byline only (sole or co-byline). Collective rows are
        // archive-associated but never counted as exact-author works without article-level proof.
        const exactAuthor = attributionState === "sole_exact" || attributionState === "explicit_cobyline";
        let counted = false;
        let reason = "no_url";
        if (dedupeKey && seen.has(dedupeKey)) {
          reason = "duplicate";
        } else if (!url) {
          reason = "no_url";
        } else if (!exactAuthor) {
          reason = attributionState;
        } else {
          seen.add(dedupeKey);
          counted = true;
          reason = "counted";
          works.push({
            url,
            title: title || (/athletic\/\d+\/\d{4}\/\d{2}\/\d{2}\/([^/]+)/.exec(url)?.[1] || "untitled").replace(/-/g, " "),
            published_at: dateValue,
            typename: contentKind,
            authors,
            consumable_id: typeof node.consumable_id === "string" ? (node.consumable_id as string) : null,
          });
        }
        options.auditRows?.push({
          page, url, title, date: dateValue, date_source: dateSource,
          typename: typename2, content_kind: contentKind, display_byline: displayByline,
          visible_chad_exact: chadVisible, archive_associated: true,
          attribution_state: attributionState, counted, count_reason: reason,
        });
      }
    }
    if (typeof pageInfo?.hasNextPage !== "boolean" || (pageInfo.hasNextPage && rowsThisPage === 0)) {
      return { works, exhausted: false, lastPage, failure: "malformed_response", totalCount };
    }
    lastPage = page;
    if (!pageInfo.hasNextPage) {
      return { works, exhausted: true, lastPage, failure: null, totalCount };
    }
    page += 1;
  }
  return { works, exhausted: false, lastPage, failure: "max_pages_exceeded", totalCount };
}
