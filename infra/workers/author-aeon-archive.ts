// Aeon author archive adapter (Issue #12 v1).
//
// Author pages (/users/{slug}) are fully server-rendered official archives:
// essay links plus schema.org Person identity. Positive exhaustion = the SSR
// listing itself (no pagination surface exists); row-level exact verification
// comes from each essay page's author metadata.

export interface AeonWork {
  url: string;
  title: string;
  published_at: string | null;
  typename: string;
  authors: string[];
}

const TIMEOUT_MS = 15000;

interface FetchLike {
  (input: string, init?: Record<string, unknown>): Promise<{ ok: boolean; status: number; text(): Promise<string> }>;
}

function normName(value: string): string {
  return value.toLowerCase().replace(/\s+/g, " ").trim();
}

export async function walkAeonAuthorArchive(options: {
  authorSlug: string;
  authorDisplayName: string;
  fetchImpl?: FetchLike;
  auditRows?: Array<Record<string, unknown>>;
}): Promise<{
  works: AeonWork[];
  exhausted: boolean;
  failure: string | null;
}> {
  const impl: FetchLike = options.fetchImpl ?? ((url: string, init?: Record<string, unknown>) => fetch(url, init as RequestInit) as never);
  const target = normName(options.authorDisplayName);
  const pageUrl = `https://aeon.co/users/${options.authorSlug}`;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), TIMEOUT_MS);
  let html: string;
  try {
    const resp = await impl(pageUrl, { signal: controller.signal, headers: { "user-agent": "Mozilla/5.0 (compatible; ReaderPod/1.0)" } });
    if (!resp.ok) {
      clearTimeout(timer);
      return { works: [], exhausted: false, failure: `http_${resp.status}` };
    }
    html = await resp.text();
  } catch (error) {
    clearTimeout(timer);
    return { works: [], exhausted: false, failure: `fetch_error:${error instanceof Error ? error.name : "unknown"}` };
  }
  clearTimeout(timer);

  const essayPaths = Array.from(new Set(
    Array.from(html.matchAll(/href="(\/essays\/[^"?#]+)"/g)).map((m) => m[1])
  ));
  const works: AeonWork[] = [];
  let unverifiedRows = 0;
  for (const path of essayPaths) {
    const url = `https://aeon.co${path}`;
    // Row-level exact verification: the essay page carries exact author metadata.
    let exactAuthor = false;
    let title = "";
    let publishedAt: string | null = null;
    let authors: string[] = [];
    try {
      const resp2 = await impl(url, { headers: { "user-agent": "Mozilla/5.0 (compatible; ReaderPod/1.0)" } });
      if (resp2.ok) {
        const essayHtml = await resp2.text();
        const ldBlocks = Array.from(essayHtml.matchAll(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/g));
        for (const block of ldBlocks) {
          try {
            const data = JSON.parse(block[1]) as Record<string, unknown>;
            const authorField = data.author;
            const list = Array.isArray(authorField) ? authorField : authorField ? [authorField] : [];
            for (const a of list) {
              const name = typeof a === "object" && a !== null ? String((a as Record<string, unknown>).name ?? "") : String(a ?? "");
              if (name) {
                authors.push(name);
                if (normName(name) === target) exactAuthor = true;
              }
            }
            if (!title && typeof data.headline === "string") title = data.headline as string;
            if (!publishedAt && typeof data.datePublished === "string") publishedAt = data.datePublished as string;
          } catch {
            // malformed ld+json block — skip
          }
        }
        if (!title) {
          title = /<meta[^>]+property=["']og:title["'][^>]+content=["']([^"']+)["']/i.exec(essayHtml)?.[1] ?? "";
        }
      }
    } catch {
      // essay fetch failure keeps the row unverified — excluded from exact recall
    }
    const counted = exactAuthor;
    const rowUnverified = authors.length === 0 && !exactAuthor;
    if (rowUnverified) unverifiedRows += 1;
    options.auditRows?.push({
      url, title, date: publishedAt, authors, counted,
      count_reason: counted ? "counted" : authors.length > 0 ? "author_mismatch" : "unverified_fetch_failed",
    });
    if (counted) {
      works.push({
        url,
        title: title || path.split("/").pop()?.replace(/-/g, " ") || "untitled",
        published_at: publishedAt,
        typename: "essay",
        authors,
      });
    }
  }
  // Positive exhaustion requires every archive-listed essay to be row-level verified
  // (exact author or definitively non-target). Any unverified row means recall is
  // incomplete/retryable — never masquerade "missed but unchecked" as complete.
  if (unverifiedRows > 0) {
    return { works, exhausted: false, failure: `unverified_rows:${unverifiedRows}` };
  }
  return { works, exhausted: true, failure: null };
}
