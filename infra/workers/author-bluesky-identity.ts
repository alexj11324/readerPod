import { authorFetch } from "./author-budget";
import { validateSafePublicHttpUrl } from "./url-safety";
// Bluesky public-API identity evidence provider (Issue #12 v1).
//
// Bluesky profiles and author feeds are fully public structured APIs — no auth,
// no scraping. They carry author-controlled identity evidence: the bio's own
// employment claims ("Previously at Vox") and posts linking the author's other
// platforms (Substack). Per the identity model, these are evidence edges only:
// social posts NEVER enter the bibliography as works.

export interface BlueskyProfile {
  handle: string;
  displayName: string | null;
  description: string | null;
  avatar: string | null;
  did: string | null;
  createdAt: string | null;
  profileUrl: string;
}

export interface BlueskyExternalLink {
  uri: string;
  postUrl: string;
  createdAt: string | null;
  text: string | null;
}

const BSKY_API = "https://public.api.bsky.app/xrpc";
const BSKY_TIMEOUT_MS = 12000;

interface FetchLike {
  (input: string, init?: Record<string, unknown>): Promise<{
    ok: boolean;
    status: number;
    json(): Promise<unknown>;
  }>;
}

async function bskyGet(path: string, fetchImpl: FetchLike): Promise<unknown | null> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), BSKY_TIMEOUT_MS);
  try {
    const resp = await fetchImpl(`${BSKY_API}${path}`, { signal: controller.signal });
    if (!resp.ok) return null;
    return await resp.json();
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

export async function fetchBlueskyProfile(
  handle: string,
  fetchImpl?: FetchLike
): Promise<BlueskyProfile | null> {
  const cleanHandle = (handle || "").trim().replace(/^@+/, "");
  if (!cleanHandle) return null;
  const impl: FetchLike = fetchImpl ?? ((url: string, init?: Record<string, unknown>) => authorFetch(url, init as RequestInit) as never);
  const data = (await bskyGet(`/app.bsky.actor.getProfile?actor=${encodeURIComponent(cleanHandle)}`, impl)) as Record<string, unknown> | null;
  if (!data || typeof data.handle !== "string") return null;
  // Strictly extract `avatar` (never `banner`) and validate SSRF public HTTP(S) safety.
  let safeAvatar: string | null = null;
  if (typeof data.avatar === "string" && data.avatar.trim()) {
    const validated = validateSafePublicHttpUrl(data.avatar.trim());
    if (validated.ok) safeAvatar = validated.url.toString();
  }
  return {
    handle: data.handle,
    displayName: typeof data.displayName === "string" ? data.displayName : null,
    description: typeof data.description === "string" ? data.description : null,
    avatar: safeAvatar,
    did: typeof data.did === "string" ? data.did : null,
    createdAt: typeof data.createdAt === "string" ? data.createdAt : null,
    profileUrl: `https://bsky.app/profile/${data.handle}`,
  };
}

/** External links shared in the author's own posts (posts_with_links filter). */
export async function fetchBlueskyAuthorExternalLinks(
  handle: string,
  fetchImpl?: FetchLike,
  limit = 50
): Promise<BlueskyExternalLink[]> {
  const impl: FetchLike = fetchImpl ?? ((url: string, init?: Record<string, unknown>) => authorFetch(url, init as RequestInit) as never);
  const data = (await bskyGet(
    `/app.bsky.feed.getAuthorFeed?actor=${encodeURIComponent(handle)}&filter=posts_with_links&limit=${limit}`,
    impl
  )) as Record<string, unknown> | null;
  const feed = Array.isArray(data?.feed) ? (data.feed as Array<Record<string, unknown>>) : [];
  const links: BlueskyExternalLink[] = [];
  for (const item of feed) {
    const post = item.post as Record<string, unknown> | undefined;
    if (!post) continue;
    const record = post.record as Record<string, unknown> | undefined;
    const embed = post.embed as Record<string, unknown> | undefined;
    const external = embed?.external as Record<string, unknown> | undefined;
    const uri = typeof external?.uri === "string" ? external.uri : null;
    // Text-contained links count too (authors often paste URLs inline).
    const text = typeof record?.text === "string" ? record.text : null;
    const postUri = typeof post.uri === "string" ? post.uri : "";
    const rkey = /\/([^/]+)$/.exec(postUri)?.[1] ?? "";
    const postUrl = `https://bsky.app/profile/${handle}/post/${rkey}`;
    const createdAt = typeof record?.createdAt === "string" ? (record.createdAt as string) : null;
    if (uri) {
      links.push({ uri, postUrl, createdAt, text });
    }
    if (text) {
      for (const match of text.matchAll(/https?:\/\/[^\s)]+/g)) {
        links.push({ uri: match[0], postUrl, createdAt, text });
      }
    }
    // Richtext facet links: authors frequently link inline text ("my first story for
    // the New Yorker") without any embed — the URI lives in record.facets[].features[].
    const facets = Array.isArray(record?.facets) ? (record.facets as Array<Record<string, unknown>>) : [];
    for (const facet of facets) {
      const features = Array.isArray(facet.features) ? (facet.features as Array<Record<string, unknown>>) : [];
      for (const feature of features) {
        const facetUri = typeof feature.uri === "string" ? feature.uri : null;
        if (facetUri && /^https?:\/\//i.test(facetUri)) {
          links.push({ uri: facetUri, postUrl, createdAt, text });
        }
      }
    }
  }
  return links;
}

/** Extract candidate platform URLs (e.g. Substack) from author-shared external links. */
export function extractSubstackCandidates(links: BlueskyExternalLink[]): Array<{ url: string; evidence: BlueskyExternalLink }> {
  const out = new Map<string, { url: string; evidence: BlueskyExternalLink }>();
  for (const link of links) {
    const match = /^(https?:\/\/)?(?:www\.)?([a-z0-9-]+\.substack\.com)(\/[^\s]*)?/i.exec(link.uri)
      ?? /^(https?:\/\/)?(?:www\.)?(substack\.com)\/(@?[a-z0-9-]+)(\/[^\s]*)?/i.exec(link.uri);
    if (!match) continue;
    const normalized = link.uri.split("?")[0].replace(/\/+$/, "");
    if (!out.has(normalized)) out.set(normalized, { url: normalized, evidence: link });
  }
  return Array.from(out.values());
}
const FIRST_PERSON_CLAIM = /\bmy\s+(?:first\s+)?(?:piece|story|article|essay|column|review|feature|report|post)\b|\bi\s+wrote\b|\bmy\s+latest\b|\bnew\s+(?:piece|story|essay)\s+(?:by\s+me|from\s+me)/i;

/** Publisher article links shared in author-controlled posts carrying a first-person
 * authorship claim. These are candidates ONLY — bibliography entry requires publisher-page
 * exact metadata corroboration downstream. */
export function extractPublisherLinkCandidates(
  links: BlueskyExternalLink[]
): Array<{ url: string; evidence: BlueskyExternalLink; firstPersonClaim: boolean }> {
  const out = new Map<string, { url: string; evidence: BlueskyExternalLink; firstPersonClaim: boolean }>();
  for (const link of links) {
    let host = "";
    try {
      host = new URL(link.uri).hostname.replace(/^www\./, "");
    } catch {
      continue;
    }
    if (!host || host.includes("bsky.app") || host.includes("substack.com")) continue;
    // Fail closed on non-public destinations: links come from untrusted social posts and
    // enrichment fetches them server-side, so only canonical public http(s) web hosts pass.
    let scheme = "";
    try {
      scheme = new URL(link.uri).protocol;
    } catch {
      continue;
    }
    if (scheme !== "https:" && scheme !== "http:") continue;
    if (
      host === "localhost" ||
      host.endsWith(".local") ||
      host.endsWith(".internal") ||
      host.endsWith(".lan") ||
      /^\d{1,3}(\.\d{1,3}){3}$/.test(host) ||
      host.includes(":") ||
      host.startsWith("[")
    ) continue;
    const articleLike = /\/(?:\d{4}|culture|opinion|news|article|story|the-lede|magazine|books|arts|contributors?\/[^/]+\/.)/.test(link.uri)
      || /\/20\d{2}\//.test(link.uri);
    if (!articleLike) continue;
    const firstPersonClaim = FIRST_PERSON_CLAIM.test(link.text || "");
    const key = link.uri.split("?")[0];
    const existing = out.get(key);
    if (!existing || (firstPersonClaim && !existing.firstPersonClaim)) {
      out.set(key, { url: key, evidence: link, firstPersonClaim });
    }
  }
  return Array.from(out.values());
}
