import { hostMatchesPublisher } from "./article-address";
import type { DiscoverSourceDef } from "./discover";
import { parseCanonicalFeed, parseCompleteCanonicalFeed, readFeedEnvelope, stripHtmlToPlainText } from "./feed-parser";
import { sha256HexSync } from "./markdown-content";

export const INDEX_AUDIT = "public_link_index_2026-12-13";
const bluesky = (domain: string) =>
  `https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed?actor=${domain}&limit=50`;
const bing = (domain: string) =>
  `https://www.bing.com/news/search?q=site%3A${domain}&format=rss`;
const hn = (domain: string) =>
  `https://hn.algolia.com/api/v1/search_by_date?query=${domain}&restrictSearchableAttributes=url&tags=story&hitsPerPage=100`;

function indexed(slug: string, name: string, domain: string, topic: string, primary = bluesky): DiscoverSourceDef {
  return {
    slug: "index-" + slug, name, domain, feedUrl: primary(domain),
    topics: [topic], kind: "curator", sourceCategory: "cross_media_curated",
    adapter: "publication_index", validationProvenance: INDEX_AUDIT,
    qualityWeight: 0.90, typicalReadMinutes: 5, dailyCandidateBudget: 10,
    isActive: true, isLinkAggregator: true,
  };
}

export const PUBLICATION_INDEXES: readonly DiscoverSourceDef[] = [
  indexed("reuters", "Reuters", "reuters.com", "world"),
  indexed("ap", "Associated Press", "apnews.com", "news"),
  indexed("cnbc", "CNBC", "cnbc.com", "business"),
  indexed("barrons", "Barron's", "barrons.com", "business"),
  indexed("cnn", "CNN", "cnn.com", "news", bing),
  indexed("foreign-policy", "Foreign Policy", "foreignpolicy.com", "world"),
  indexed("politico", "POLITICO", "politico.com", "politics"),
  indexed("national-geographic", "National Geographic", "nationalgeographic.com", "science", bing),
  indexed("caixin-global", "Caixin Global", "caixinglobal.com", "business", bing),
  indexed("la-times", "Los Angeles Times", "latimes.com", "news"),
  indexed("globe-mail", "The Globe and Mail", "theglobeandmail.com", "news"),
];

export function isIndexedDomain(host: string): boolean {
  return PUBLICATION_INDEXES.some(s => hostMatchesPublisher(host, s.domain));
}

const shortHosts = new Map([["reuters.com", "reut.rs"], ["apnews.com", "bit.ly"], ["cnbc.com", "cnb.cx"]]);
type Link = { title: string; url: string; observed: string; summary?: string };
type Post = { author?: { handle?: string }; record?: { createdAt?: string };
  embed?: { external?: { uri?: string; title?: string; description?: string } } };

// Use only the description already supplied by the index. Never follow its links
// or let a duplicate title or tracking URL masquerade as additional evidence.
function publicDescription(title: string, raw: unknown): string {
  if (typeof raw !== "string") return "";
  const text = stripHtmlToPlainText(raw.slice(0, 2048)).replace(/https?:\/\/\S+/gi, "").replace(/\s+/g, " ").trim();
  return text.toLowerCase() === stripHtmlToPlainText(title).toLowerCase() ? "" : text.slice(0, 420);
}

function readIndexRows<T>(rows: T[] | undefined, isRow: (row: T) => boolean) {
  if (!Array.isArray(rows)) throw new Error("invalid_index_sample");
  const valid = rows.filter(row => !!row && typeof row === "object" && !Array.isArray(row) && isRow(row));
  if (rows.length && !valid.length) throw new Error("invalid_index_sample");
  return { rows: valid, partial: valid.length !== rows.length };
}

async function readIndex(
  endpoint: string, domain: string, init: RequestInit, completeCapture: boolean,
): Promise<{links: Link[]; partial: boolean}> {
  const response = await fetch(endpoint, init);
  if (!response.ok) throw new Error("http_" + response.status);
  if (endpoint === bluesky(domain)) {
    const data = await response.json() as { feed?: { post?: Post; reason?: object }[] };
    const { rows, partial } = readIndexRows(data?.feed, row => {
      const card = row.post?.embed?.external;
      return typeof row.post?.author?.handle === "string" && (card == null ||
        (typeof card.title === "string" && typeof card.uri === "string"));
    });
    const links = rows.flatMap(({ post, reason }) => {
      const card = post?.embed?.external;
      if (reason || post?.author?.handle !== domain || typeof card?.title !== "string" || typeof card.uri !== "string") return [];
      return [{ title: card.title, url: card.uri, observed: post.record?.createdAt ?? "",
        summary: publicDescription(card.title, card.description) }];
    });
    return { links, partial };
  }
  if (endpoint === hn(domain)) {
    const data = await response.json() as { hits?: { title: string; url: string; created_at: string }[] };
    const { rows, partial } = readIndexRows(data?.hits,
      row => typeof row.title === "string" && typeof row.url === "string" && typeof row.created_at === "string");
    return { links: rows.map(hit => ({ title: hit.title, url: hit.url, observed: hit.created_at })), partial };
  }
  const envelope = await readFeedEnvelope(response);
  let rawCount = 0;
  const countEntries = (count: number) => { rawCount = count; };
  const feed = completeCapture ? parseCompleteCanonicalFeed(envelope.text, endpoint, countEntries) :
    parseCanonicalFeed(envelope.text, endpoint, { maxEntries: 40, onRawEntryCount: countEntries });
  if (!feed) throw new Error("invalid_index_sample");
  const links = feed.entries.map(entry => {
    // The wrapper is data only. Never request the tracking URL.
    const wrapper = new URL(entry.url);
    const target = wrapper.hostname === "www.bing.com" && wrapper.pathname === "/news/apiclick.aspx"
      ? wrapper.searchParams.get("url") : entry.url;
    return { title: entry.title, url: target ?? "", observed: entry.published_at ?? "",
      summary: publicDescription(entry.title, entry.summary_text) };
  });
  return { links, partial: envelope.clipped || !!feed.next_page_url || rawCount > links.length };
}

const INDEX_STRIPPED_QUERY_PARAMS = new Set([
  "link_source",
  "taid",
  "date",
  "profile",
  "fbclid",
  "gclid",
  "mc_cid",
  "mc_eid",
  "maca",
  "smid",
  "ocid",
  "pk_campaign",
  "pk_kwd",
  "at_medium",
  "at_campaign",
  "unlocked_article_code",
  "accesstoken",
  "view_token",
  "gift_code",
]);

function destination(raw: string, domain: string): string | null {
  let u: URL;
  try { u = new URL(raw); } catch { return null; }
  if (u.protocol !== "https:" || u.username || u.password || u.port ||
      !hostMatchesPublisher(u.hostname, domain) ||
      u.pathname.length < 12 || /^\/(video|videos|gallery|podcasts?|live|liveblog|pictures|games|hub|profile|authors?)\//i.test(u.pathname)) return null;
  for (const key of [...u.searchParams.keys()]) {
    const lower = key.toLowerCase();
    if (lower.startsWith("utm_") || INDEX_STRIPPED_QUERY_PARAMS.has(lower)) {
      u.searchParams.delete(key);
    }
  }
  u.hash = "";
  return u.href;
}

export type PublicationIndexEvidence = { parsed: number; partial: number; malformed: number; unavailable: number };

// An unresolved short link is private source work, not an article or a
// publisher-coverage result. It can only resume through the same fixed adapter.
export type PendingPublicationLink = Link;
export type IndexCaptureContinuation = {
  pending: PendingPublicationLink[];
  resume: boolean;
  resolved?: Record<string,string|null>;
};

export async function readPublicationLinks(
  source: DiscoverSourceDef, now: string, workBudget: number, agent: string, capture?: IndexCaptureContinuation,
) {
  const fixed = PUBLICATION_INDEXES.find(s => s.feedUrl === source.feedUrl && s.domain === source.domain);
  if (!fixed) return { links: [], failure: "unregistered_index" };
  const { domain } = fixed;
  const errors: string[] = [];
  const indexEvidence: PublicationIndexEvidence = { parsed: 0, partial: 0, malformed: 0, unavailable: 0 };
  const links = new Map<string, Link>();
  const pending = new Map((capture?.pending ?? []).map(row => [row.url, row]));
  const retry = new Map<string, PendingPublicationLink>();
  const resolved = new Map(capture?.resume ? Object.entries(capture.resolved ?? {}) : []);
  const continuation = (resume: boolean): IndexCaptureContinuation | undefined => {
    if (!capture) return undefined;
    const remaining = [...pending.values(), ...retry.values()];
    return remaining.length || resolved.size
      ? { pending: remaining, resume: remaining.length > 0 && resume, resolved: Object.fromEntries(resolved) } : undefined;
  };
  const seen = new Set<string>();
  const reached = new Set<string>();
  // Legacy read-only preview may return up to its requested display size.
  // Collection always retains direct cards; this budget only caps HEAD work.
  const previewRows = workBudget;
  const headBudget = workBudget + 2;
  let remainingHeads = headBudget;

  const accept = async (entries: readonly Link[], init: RequestInit, controller: AbortController) => {
    let attempts = 0;
    for (const entry of entries) {
      // The response is already parsed. A shortlink deadline only stops
      // more network work; it cannot discard direct links in these bytes.
      if (!capture && (controller.signal.aborted || links.size >= previewRows)) break;
      const pendingInput = capture?.pending.length ? entry.url : undefined;
      if (pendingInput) reached.add(pendingInput);
      const age = Date.parse(now) - Date.parse(entry.observed);
      if (!Number.isFinite(age) || age < -3600000 || (!capture && age > 7 * 86400000) || !entry.title || !entry.url) continue;
      let staged: PendingPublicationLink | undefined;
      try {
        const url = new URL(entry.url);
        let target = entry.url;
        if (url.hostname === shortHosts.get(domain)) {
          if (url.origin !== "https://" + url.hostname || url.username || url.password ||
              !/^\/[A-Za-z0-9_-]{3,32}$/.test(url.pathname)) continue;
          const key = url.origin + url.pathname;
          if (seen.has(key)) continue;
          seen.add(key);
          pending.delete(key);
          staged = { ...entry, url: key };
          const resolutionKey = sha256HexSync(JSON.stringify([key, entry.observed, entry.title]));
          const cached = capture?.resolved?.[resolutionKey];
          if (cached === null) {
            resolved.set(resolutionKey, null);
            continue;
          }
          if (cached) {
            const direct = destination(cached, domain);
            if (direct) {
              resolved.set(resolutionKey, direct);
              links.set(direct, { ...entry, url: direct });
              continue;
            }
          }
          if (capture ? controller.signal.aborted || remainingHeads <= 0 : ++attempts > headBudget) {
            if (capture) pending.set(key, staged);
            continue;
          }
          if (capture) remainingHeads--;
          const head = await fetch(key, { ...init, method: "HEAD", redirect: "manual" }).catch(() => null);
          if (!head) {
            if (capture) retry.set(key, staged);
            continue;
          }
          if (![301,302,303,307,308].includes(head.status)) {
            if (capture && (head.status === 429 || head.status >= 500)) retry.set(key, staged);
            else if (capture) resolved.set(resolutionKey, null);
            continue;
          }
          target = head.headers.get("location") ?? "";
          const direct = destination(target, domain);
          if (capture) resolved.set(resolutionKey, direct);
        }
        const direct = destination(target, domain);
        if (direct) links.set(direct, { ...entry, url: direct });
      } catch { /* Invalid card or blocked shortlink stays out of the catalog. */ }
    }
  };

  if (capture?.resume && capture.pending.length) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 12000);
    const init: RequestInit = { headers: { "User-Agent": agent }, redirect: "error", signal: controller.signal };
    try {
      await accept(capture.pending, init, controller);
      // Work that was not reached remains private for the next permitted wave.
      for (const entry of capture.pending) if (reached.has(entry.url) && !seen.has(entry.url)) pending.delete(entry.url);
      // Alternate continuation with a normal fresh sample if work remains,
      // so temporarily failing shortlinks cannot starve new observations.
      return { links: [...links.values()], continuation: continuation(links.size > 0) };
    } finally { clearTimeout(timer); }
  }

  const endpoints = [...new Set([fixed.feedUrl, bing(domain), hn(domain)])];
  for (const endpoint of endpoints) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 12000);
    const init: RequestInit = { headers: { "User-Agent": agent }, redirect: "error", signal: controller.signal };
    try {
      const { links: entries, partial } = await readIndex(endpoint, domain, init, !!capture);
      indexEvidence[partial ? "partial" : "parsed"]++;
      await accept(entries, init, controller);
      if (links.size) return { links: [...links.values()], provider: new URL(endpoint).hostname, continuation: continuation(true), indexEvidence };
      errors.push("no_links");
    } catch (err) {
      const malformed = err instanceof SyntaxError || (err instanceof Error && err.message === "invalid_index_sample");
      indexEvidence[malformed ? "malformed" : "unavailable"]++;
      errors.push(malformed ? "invalid_index_sample" : err instanceof Error && /^http_\d{3}$/.test(err.message) ? err.message : "unavailable");
    } finally {
      clearTimeout(timer);
    }
  }
  return { links: [], failure: errors.join(","), continuation: continuation(true), indexEvidence };
}
