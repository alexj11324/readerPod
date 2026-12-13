// Author-only feeds use the same public catalog as publisher polling. Keep the
// bibliography source identity, never replace a snapshot with an RSS window.
import { canonicalizeUrl, isNonEssayDiscoverCandidate, withdrawn } from "./discover";
import { fetchDiscoverCatalogGetJson } from "./discover-catalog-sync";
import { evaluatePaywallPolicy } from "./extract";
import { parseCanonicalFeed, readFeedText, type CanonicalFeedDocument } from "./feed-parser";
import { rssOnly, rssOnlyOrigins, substackChannel } from "./rss-only";
import { retryAfterMs } from "./origin-throttle";
import { readingDigest } from "./public-reading";
import { postReadingCatalog } from "./reading-catalog";
import {
  claim, createOnce, dispatch, indexSelection, lookup, objects, objectOptions,
  prefix, read, stamp, today, type DailyEnv,
} from "./reading-store";
import { validateSafePublicHttpUrl } from "./url-safety";

export type AuthorFeedJob = { kind: "discover_author_feed"; day: string; digest: string };

interface Feed {
  author_id: string;
  source_id: string;
  feed_url: string;
  source_domain: string;
  author_name: string;
  is_substack: boolean;
  requires_byline: boolean;
}
interface Plan { entries: Feed[]; directory_count: number; started_at: string }
interface Validators { etag?: string; modified?: string }
interface Result { outcome: string; accepted?: number; skipped?: number }

const digestOf = (f: Feed) => readingDigest(f.author_id + "\n" + f.source_id + "\n" + f.feed_url);
const channel = (f: Feed) => f.is_substack ? "substack.com" : f.source_domain;
const receiptPrefix = (day: string) => prefix(day) + "author-receipts/";
const summaryKey = (day: string) => prefix(day) + "author-summary.json";
const uuid = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/;

// The server also checks authorship and source lifecycle at write time. No
// redirects, private tokens, archived pages or third-party targets are polled.
function publicLocation(url: string, f: Feed, env: DailyEnv) {
  if (!url || url.length > 2048 || /[?#\\]|%(?![0-9a-f]{2})/i.test(url)) return false;
  const check = validateSafePublicHttpUrl(url);
  if (!check.ok) return false;
  const u = check.url;
  const host = u.hostname.replace(/^www\./, "");
  return u.href === url && u.protocol === "https:" && !u.port && host === f.source_domain &&
    host.includes(".") && !host.endsWith(".") && !/^[\d.]+$/.test(host) && !host.includes(":") &&
    !/\/(?:admin|api|archive|login|preview|private|sign-in|subscribe|unlock)(?:\/|$)|%2f|%5c|\/\//i.test(u.pathname) &&
    !withdrawn(host) && evaluatePaywallPolicy(url, env).decision === "open";
}

function eligible(f: Feed, env: DailyEnv) {
  return !!f && uuid.test(f.author_id) && uuid.test(f.source_id) && !!f.author_name?.trim() &&
    typeof f.is_substack === "boolean" && typeof f.requires_byline === "boolean" &&
    publicLocation(f.feed_url, f, env) && (!/(?:^|\.)substack\.com$/.test(f.source_domain) || f.is_substack);
}

async function planFeeds(env: DailyEnv, day: string): Promise<Plan | undefined> {
  const key = prefix(day) + "author-feeds.json";
  const existing = await read<Plan>(env, key);
  if (existing) return existing;
  if (!await claim(env, day, "author-directory", 10 * 60)) return;
  const data = await fetchDiscoverCatalogGetJson(env, "/catalog/author-feeds", 45_000) as { feeds?: Feed[] } | null;
  if (!Array.isArray(data?.feeds)) throw new Error("author_directory_unavailable");
  const unique = new Map<string, Feed | null>();
  const active = data.feeds.filter(f => eligible(f, env));
  const learned = await rssOnlyOrigins(env.CONTENT_BUCKET, active.filter(f => f.is_substack).map(f => f.source_domain));
  for (const entry of active) {
    const f = rssOnly(entry.source_domain, learned) ? { ...entry, is_substack: true, requires_byline: true } : entry;
    if (f.is_substack && new URL(f.feed_url).pathname.replace(/\/+$/, "") !== "/feed") continue;
    const key = f.feed_url.replace(/\/+$/, "");
    const prior = unique.get(key);
    unique.set(key, prior === undefined || (prior && digestOf(prior) === digestOf(f)) ? f : null);
  }
  const entries = [...unique.values()].filter((f): f is Feed => f !== null);
  const plan = { entries, directory_count: data.feeds.length, started_at: stamp() };
  if (await env.CONTENT_BUCKET.put(key, JSON.stringify(plan), createOnce)) return plan;
}

// Use the first 40 minutes of the hour for shared platforms. Keep one
// Substack schedule across hosted and custom domains. Unrelated sites can
// start independently. The same policy works as the feed inventory changes.
function planDispatch(day: string, feeds: Feed[]) {
  const counts = new Map<string, number>();
  for (const f of feeds) counts.set(channel(f), (counts.get(channel(f)) ?? 0) + 1);
  const next = new Map<string, number>();
  let last = 0;
  const batch = feeds.map((f, i) => {
    const host = channel(f);
    const remaining = (counts.get(host) ?? 1) - 1;
    const delaySeconds = Math.max(next.get(host) ?? 0, Math.floor(i / 2));
    if (remaining) {
      const interval = Math.floor((40 * 60 - delaySeconds) / remaining);
      next.set(host, delaySeconds + Math.min(300, Math.max(8, interval)));
      counts.set(host, remaining);
    }
    last = Math.max(last, delaySeconds);
    return { body: { kind: "discover_author_feed", day, digest: digestOf(f) } satisfies AuthorFeedJob, delaySeconds };
  });
  return { batch, leaseSeconds: Math.max(44 * 60, last + 180) };
}

export async function scheduleAuthorFeeds(env: DailyEnv, day: string) {
  const bucket = env.CONTENT_BUCKET;
  if (await bucket.get(summaryKey(day))) return;
  const plan = await planFeeds(env, day);
  if (!plan) return;
  const receipts = await objects(bucket, receiptPrefix(day));
  const pending = plan.entries.filter(f => !receipts.has(digestOf(f)));
  if (!pending.length) {
    const outcomes: Record<string, number> = {};
    const facts = await rssOnlyOrigins(env.CONTENT_BUCKET);
    let accepted = 0, skipped = 0, rssOnlyCount = 0;
    for (const f of plan.entries) {
      const r = receipts.get(digestOf(f))?.customMetadata;
      const reason = r?.outcome ?? "unknown";
      outcomes[reason] = (outcomes[reason] || 0) + 1;
      accepted += Number(r?.accepted || 0);
      skipped += Number(r?.skipped || 0);
      if (f.is_substack || rssOnly(f.source_domain, facts)) rssOnlyCount++;
    }
    const report = {
      started_at: plan.started_at, completed_at: stamp(), directory: plan.directory_count,
      feeds: plan.entries.length, substack_feeds: rssOnlyCount, accepted, skipped, outcomes,
    };
    if (await bucket.put(summaryKey(day), JSON.stringify(report), createOnce)) {
      console.log("discover_author_intake_complete", JSON.stringify(report));
    }
    return;
  }
  const { batch, leaseSeconds } = planDispatch(day, pending);
  if (!await claim(env, day, "author-dispatch", leaseSeconds)) return;
  await indexSelection(env, day, "author", plan.entries, digestOf);
  await dispatch(env, batch);
}

function normalizeByline(value: string) {
  return value.normalize("NFKC").trim().toLowerCase().replace(/\s+/g, " ");
}

function arrivals(doc: CanonicalFeedDocument, feed: Feed, env: DailyEnv) {
  const seen = new Set<string>();
  const items = [];
  for (const entry of doc.entries) {
    const published = Date.parse(entry.published_at || "");
    const age = Date.now() - published;
    if (!(age >= 0 && age < 7 * 86400_000) || !entry.title?.trim() || entry.podcast) continue;
    const url = canonicalizeUrl(entry.url);
    if (!url || seen.has(url) || !publicLocation(url, feed, env) || new URL(url).pathname === "/") continue;
    const path = new URL(url).pathname;
    if (feed.is_substack && !/^\/p\/[^/]+$/.test(path)) continue;
    const author = (entry.primary_author || "").trim();
    if (!author && (feed.requires_byline || entry.has_explicit_authorship)) continue;
    if (author && normalizeByline(author) !== normalizeByline(feed.author_name)) continue;
    const title = entry.title.trim().slice(0, 500);
    const summary = (entry.summary_text || "").trim().slice(0, 420);
    if (isNonEssayDiscoverCandidate({ title, summary, canonical_url: url, content_kind: "article" })) continue;
    seen.add(url);
    items.push({ canonical_url: url, title, summary, author_name: author.slice(0, 255),
      published_at: new Date(published).toISOString() });
  }
  return items.sort((a,b) => b.published_at.localeCompare(a.published_at)).slice(0, 10);
}

// A queue consumer can run on any isolate. Store the host deadline separately
// from successful per-feed validators, and never shorten a concurrent pause.
async function rememberRateLimit(bucket: R2Bucket, key: string, until: number) {
  for (let attempt = 0; attempt < 3; attempt++) {
    const current = await bucket.get(key);
    if (current && await current.json<number>() >= until) return;
    const saved = await bucket.put(key, JSON.stringify(until), current
      ? { ...objectOptions, onlyIf: { etagMatches: current.etag } } : createOnce);
    if (saved) return;
  }
  throw new Error("host_cooldown_contention");
}

async function collect(env: DailyEnv, job: AuthorFeedJob, feed: Feed, attempt: number): Promise<Result> {
  const backoffKey = "discover/author-feed-backoff/v1/" + readingDigest(feed.source_domain);
  const until = await read<number>(env, backoffKey);
  if (until && until > Date.now()) return { outcome: "origin_cooldown" };
  const stateKey = "discover/author-feed-state/v1/" + job.digest;
  const current = await env.CONTENT_BUCKET.get(stateKey);
  const state = await current?.json<Validators>();
  const headers = new Headers({
    Accept: "application/atom+xml, application/rss+xml, application/xml, text/xml",
    "User-Agent": "ReaderPod/1.0 (+https://getreaderpod.app)",
  });
  if (state?.etag) headers.set("If-None-Match", state.etag);
  if (state?.modified) headers.set("If-Modified-Since", state.modified);
  const response = await fetch(feed.feed_url, {
    method: "GET", credentials: "omit", redirect: "manual", headers, signal: AbortSignal.timeout(10_000),
  });
  if (response.status === 429) {
    // A rate-limited feed is terminal today, even if saving its deadline fails.
    const deadline = Date.now() + Math.max(1000, retryAfterMs(response.headers.get("Retry-After")));
    await response.body?.cancel().catch(() => {});
    await rememberRateLimit(env.CONTENT_BUCKET, backoffKey, deadline)
      .catch(() => console.warn("discover_host_cooldown_unavailable", job.day));
    return { outcome: "http_429" };
  }
  if (response.status === 304 && current) return { outcome: "unchanged" };
  if (response.status !== 200) {
    await response.body?.cancel();
    if (response.status >= 500 && attempt < 3) throw new Error("transient_author_feed");
    return { outcome: "http_" + response.status };
  }
  const xml = await readFeedText(response, { maxBytes: 2_000_000 });
  const doc = parseCanonicalFeed(xml, feed.feed_url, { maxEntries: 50, includeGenerator: true });
  if (!doc) return { outcome: "invalid_feed" };
  if (!feed.is_substack && substackChannel(doc.generator, feed.feed_url)) {
    await rssOnlyOrigins(env.CONTENT_BUCKET, [feed.source_domain]);
    if (new URL(feed.feed_url).pathname.replace(/\/+$/, "") !== "/feed") return { outcome: "invalid_feed" };
    feed = { ...feed, is_substack: true, requires_byline: true };
  }
  const items = arrivals(doc, feed, env);
  let result: Result = { outcome: "no_recent_items" };
  if (items.length) {
    if (job.day !== today()) return { outcome: "expired" };
    const resp = await postReadingCatalog(env, "author-arrivals", {
      author_id: feed.author_id, source_id: feed.source_id, feed_url: feed.feed_url, items,
      is_substack: feed.is_substack || undefined,
    });
    if (resp.status === 409) return { outcome: "inactive" };
    if (!resp.ok) throw new Error("author_intake_http_" + resp.status);
    const ack = await resp.json<{ accepted: number; skipped: number }>();
    if (![ack.accepted, ack.skipped].every(n => Number.isSafeInteger(n) && n >= 0) ||
        ack.accepted + ack.skipped !== items.length) throw new Error("invalid_author_ack");
    result = { outcome: "processed", accepted: ack.accepted, skipped: ack.skipped };
  }
  // Only commit validators after the incremental writer acknowledged the batch.
  const next = { etag: response.headers.get("etag") || "", modified: response.headers.get("last-modified") || "" };
  if (current || next.etag || next.modified) {
    await env.CONTENT_BUCKET.put(stateKey, JSON.stringify(next), {
      ...objectOptions, onlyIf: current ? { etagMatches: current.etag } : { etagDoesNotMatch: "*" },
    });
  }
  return result;
}

export async function runAuthorFeed(env: DailyEnv, job: AuthorFeedJob, attempt: number) {
  if (env.DISCOVER_DAILY_AUTHOR_RSS !== "true" || !/^[0-9a-f]{64}$/.test(job.digest)) return;
  const key = receiptPrefix(job.day) + job.digest;
  if (await env.CONTENT_BUCKET.get(key)) return;
  const feed = await lookup<Feed>(env, job.day, "author", job.digest);
  if (!feed || digestOf(feed) !== job.digest) return;
  let result: Result = { outcome: "inactive" };
  if (eligible(feed, env)) {
    try {
      result = await collect(env, job, feed, attempt);
    } catch (error) {
      if (attempt < 3) throw error;
      const reason = error instanceof Error && /^(?:author_intake_http_\d{3}|invalid_author_ack)$/.test(error.message)
        ? error.message : "fetch_or_processing_error";
      result = { outcome: reason };
    }
  }
  const customMetadata = { outcome: result.outcome, accepted: String(result.accepted || 0), skipped: String(result.skipped || 0) };
  await env.CONTENT_BUCKET.put(key, JSON.stringify({ at: stamp(), ...result }), { ...createOnce, customMetadata });
}
