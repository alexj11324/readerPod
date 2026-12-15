// Author-only feeds use the same public catalog as publisher polling. Keep the
// bibliography source identity, never replace a snapshot with an RSS window.
import { canonicalizeUrl, isNonEssayDiscoverCandidate } from "./discover";
import { fetchDiscoverCatalogGetJson } from "./discover-catalog-sync";
import { isBlocklistedDomain } from "./extract";
import { discoverOwnerPaywallHeld } from "./discover-owner-paywall";
import { parseAuthorFeed, readFeedEnvelope, type AuthorFeedDocument } from "./feed-parser";
import { rssOnly, rssOnlyOrigins, substackChannel } from "./rss-only";
import { retryAfterMs } from "./origin-throttle";
import { readingDigest } from "./public-reading";
import { matchesPairedDjango } from "./release-readiness";
import { postReadingCatalog } from "./reading-catalog";
import {
  claim, createOnce, dispatch, indexSelection, lookup, objects, objectOptions,
  prefix, read, stamp, today, withJobLease, type DailyEnv,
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

const digestOf = (f: Pick<Feed, "author_id" | "source_id" | "feed_url">) => readingDigest(f.author_id + "\n" + f.source_id + "\n" + f.feed_url);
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
    !discoverOwnerPaywallHeld(host) && !isBlocklistedDomain(url, env.EXTRACTION_DOMAIN_BLOCKLIST, env.EXTRACTION_BLOCKLIST_EXTRA);
}

function eligible(f: Feed, env: DailyEnv) {
  return !!f && uuid.test(f.author_id) && uuid.test(f.source_id) && !!f.author_name?.trim() &&
    typeof f.is_substack === "boolean" && typeof f.requires_byline === "boolean" &&
    publicLocation(f.feed_url, f, env) && (!/(?:^|\.)substack\.com$/.test(f.source_domain) || f.is_substack);
}

async function currentAuthorDirectory(env: DailyEnv) {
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
  return { entries, directory_count: data.feeds.length };
}

async function planFeeds(env: DailyEnv, day: string): Promise<Plan | undefined> {
  const key = prefix(day) + "author-feeds.json";
  const existing = await read<Plan>(env, key);
  if (existing) return existing;
  if (!await claim(env, day, "author-directory", 10 * 60)) return;
  const { entries, directory_count } = await currentAuthorDirectory(env);
  const plan = { entries, directory_count, started_at: stamp() };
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

function arrivals(doc: AuthorFeedDocument, feed: Feed, env: DailyEnv) {
  const seen = new Set<string>();
  const items: Arrival[] = [];
  let future = false;
  for (const entry of doc.entries) {
    const published = Date.parse(entry.published_at || "");
    const age = Date.now() - published;
    if (age < 0) future = true;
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
  items.sort((a, b) => b.published_at.localeCompare(a.published_at) || a.canonical_url.localeCompare(b.canonical_url));
  return { items, future };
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

type Arrival = {
  canonical_url: string; title: string; summary: string; author_name: string; published_at: string;
};
const shardRows = 200;
const batchRows = 10;

interface Snapshot {
  day: string; chunks: string[]; total: number; substack: boolean;
  cursor: number; accepted: number; skipped: number; clipped: boolean; validators: Validators;
}
interface FeedState extends Validators {
  coverage: 2;
  scope: string;
  pending?: Snapshot;
  finished?: { day: string; result: Result };
}

// Only staged, public metadata enters the existing seven-day private work
// namespace. A validator attests to the *whole* representation, not one POST.
function chunkKey(day: string, digest: string, hash: string, namespace?: string) {
  return (namespace || prefix(day)) + "author-input/" + digest + "/" + hash;
}

async function stage(env: DailyEnv, job: AuthorFeedJob, items: Arrival[], namespace?: string) {
  const chunks: string[] = [];
  for (let i = 0; i < items.length; i += shardRows) {
    const json = JSON.stringify(items.slice(i, i + shardRows));
    const hash = readingDigest(json);
    const key = chunkKey(job.day, job.digest, hash, namespace);
    const wrote = await env.CONTENT_BUCKET.put(key, json, createOnce);
    if (!wrote) {
      const existing = await env.CONTENT_BUCKET.get(key);
      if (!existing || await existing.text() !== json) throw new Error("invalid_author_input");
    }
    chunks.push(hash);
  }
  return chunks;
}

class ManualAuthorExpired extends Error {}
const checkpointKey = (job: AuthorFeedJob) => "discover/author-feed-state/v1/" + job.digest;

async function collect(env: DailyEnv, job: AuthorFeedJob, feed: Feed, attempt: number,
  current: R2ObjectBody | null, namespace?: string, manualContinue?: () => boolean, beforeOrigin?: () => Promise<boolean>): Promise<Result | "continue"> {
  const bucket = env.CONTENT_BUCKET;
  const canContinue = () => manualContinue ? manualContinue() : job.day === today();
  if (manualContinue && !canContinue()) return { outcome: "expired" };
  const stateKey = namespace ? namespace + "author-checkpoint/" + job.digest : checkpointKey(job);
  const scope = readingDigest(JSON.stringify([job.digest, feed.source_domain, normalizeByline(feed.author_name),
    feed.is_substack, feed.requires_byline]));
  if (current && !current.etag) throw new Error("missing_author_version");
  const version = current?.etag;
  const stored = await current?.json<FeedState>();
  // V1 checkpoints were allowed to omit all but ten URLs; they aren't a
  // coverage receipt, even if the feed's ETag has not changed.
  const normal = namespace && !stored ? await read<FeedState>(env, checkpointKey(job)) : undefined;
  const state = stored?.coverage === 2 && stored.scope === scope ? stored :
    normal?.coverage === 2 && normal.scope === scope && !normal.pending && normal.finished
      ? { coverage: 2, scope, etag: normal.etag, modified: normal.modified } satisfies FeedState : undefined;

  async function persist(update: Omit<FeedState, "coverage" | "scope">) {
    if (manualContinue && !canContinue()) throw new ManualAuthorExpired();
    const next: FeedState = { coverage: 2, scope, ...update };
    const result = await bucket.put(stateKey, JSON.stringify(next), { ...objectOptions,
      onlyIf: version ? { etagMatches: version } : { etagDoesNotMatch: "*" },
    }) as { etag?: string } | null;
    if (!result?.etag) throw new Error("author_checkpoint_race");
  }

  async function finish(result: Result, validators: Validators = {}, day = job.day): Promise<Result | "continue"> {
    await persist({ ...validators, finished: { day, result } });
    // Draining yesterday's pending work must not consume today's poll.
    return day === job.day ? result : "continue";
  }

  async function deliver(snapshot: Snapshot): Promise<Result | "continue"> {
    if (manualContinue && !canContinue()) return { outcome: "expired" };
    const { day, total, cursor, chunks } = snapshot;
    const shard = Math.floor(cursor / shardRows);
    const hash = chunks[shard];
    if (!/^[0-9a-f]{64}$/.test(hash) || !Number.isSafeInteger(cursor) || cursor < 0 ||
        cursor >= total || !Number.isSafeInteger(total) || cursor % batchRows ||
        chunks.length !== Math.ceil(total / shardRows) || cursor !== snapshot.accepted + snapshot.skipped) throw new Error("invalid_author_checkpoint");
    const raw = await (await bucket.get(chunkKey(day, job.digest, hash, namespace)))?.text();
    if (!raw || readingDigest(raw) !== hash) throw new Error("invalid_author_input");
    const batch: Arrival[] = JSON.parse(raw);
    const offset = cursor % shardRows;
    const items = batch.slice(offset, offset + batchRows);
    if (items.length !== Math.min(batchRows, total - cursor)) throw new Error("invalid_author_window");
    if (!canContinue()) return { outcome: "expired" };
    // Current source, byline, age and ownership are rechecked by the existing
    // transactional route, never taken from a replay message or a prior ACK.
    if (items.some(row => !publicLocation(row.canonical_url, feed, env))) return finish({ outcome: "inactive" });
    const resp = await postReadingCatalog(env, "author-arrivals", {
      author_id: feed.author_id, source_id: feed.source_id, feed_url: feed.feed_url, items,
      is_substack: snapshot.substack || undefined,
    });
    if (resp.status === 409) return finish({ outcome: "inactive" });
    if (!resp.ok) throw new Error("author_intake_http_" + resp.status);
    const ack = await resp.json<{ accepted: number; skipped: number }>();
    if (![ack?.accepted, ack?.skipped].every(n => Number.isSafeInteger(n) && n >= 0) ||
        ack.accepted + ack.skipped !== items.length) throw new Error("invalid_author_ack");
    const accepted = snapshot.accepted + ack.accepted, skipped = snapshot.skipped + ack.skipped;
    if (accepted + skipped < total) {
      await persist({ pending: { ...snapshot, cursor: cursor + items.length, accepted, skipped } });
      return "continue";
    }
    return finish({ outcome: snapshot.clipped ? "partial_feed" : "processed", accepted, skipped },
      snapshot.validators, day);
  }

  if (state?.finished?.day === job.day) return state.finished.result;
  if (state?.pending && Date.parse(state.pending.day) > Date.parse(job.day) - 7 * 86400_000) {
    return deliver(state.pending);
  }
  const backoffKey = "discover/author-feed-backoff/v1/" + readingDigest(feed.source_domain);
  const until = await read<number>(env, backoffKey);
  if (until && until > Date.now()) return { outcome: "origin_cooldown" };
  const headers = new Headers({
    Accept: "application/atom+xml, application/rss+xml, application/xml, text/xml",
    "User-Agent": "ReaderPod/1.0 (+https://getreaderpod.app)",
  });
  if (state?.etag) headers.set("If-None-Match", state.etag);
  if (state?.modified) headers.set("If-Modified-Since", state.modified);
  if (beforeOrigin && !await beforeOrigin()) return { outcome: "inactive" };
  if (manualContinue && !canContinue()) return { outcome: "expired" };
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
  if (response.status === 304) {
    if (!state?.etag && !state?.modified) throw new Error("unverified_feed_validator");
    return { outcome: "unchanged" };
  }
  if (response.status !== 200) {
    await response.body?.cancel();
    if (response.status >= 500 && attempt < 3) throw new Error("transient_author_feed");
    return { outcome: "http_" + response.status };
  }
  const { text, clipped } = await readFeedEnvelope(response, { maxBytes: 2_000_000 });
  const doc = parseAuthorFeed(text, feed.feed_url);
  if (!doc) return { outcome: "invalid_feed" };
  if (!feed.is_substack && substackChannel(doc.generator, feed.feed_url)) {
    await rssOnlyOrigins(env.CONTENT_BUCKET, [feed.source_domain]);
    if (new URL(feed.feed_url).pathname.replace(/\/+$/, "") !== "/feed") return { outcome: "invalid_feed" };
    feed = { ...feed, is_substack: true, requires_byline: true };
  }
  if (!canContinue()) return { outcome: "expired" };
  const { items, future } = arrivals(doc, feed, env);
  // A clipped prefix or a future-dated work must be revisited without a 304.
  const validators: Validators = clipped || future ? {} : {
    etag: response.headers.get("etag") || "", modified: response.headers.get("last-modified") || "",
  };
  if (!items.length) return finish({ outcome: clipped ? "partial_feed" : "no_recent_items" }, validators);
  const snapshot: Snapshot = { day: job.day, chunks: await stage(env, job, items, namespace), total: items.length,
    substack: feed.is_substack, cursor: 0, accepted: 0, skipped: 0, clipped, validators };
  await persist({ pending: snapshot });
  return "continue";
}

export async function runAuthorFeed(env: DailyEnv, job: AuthorFeedJob, attempt: number) {
  if (env.DISCOVER_DAILY_AUTHOR_RSS !== "true" || !/^[0-9a-f]{64}$/.test(job.digest)) return;
  const key = receiptPrefix(job.day) + job.digest;
  if (await env.CONTENT_BUCKET.get(key)) return;
  const feed = await lookup<Feed>(env, job.day, "author", job.digest);
  if (!feed || digestOf(feed) !== job.digest) return;
  const current = await env.CONTENT_BUCKET.get(checkpointKey(job));
  // One lease per committed generation, not one lease across a whole feed.
  // Advance the state key at most once per delivery. A replay after the send
  // fails can use the new generation without a second origin request.
  const lease = readingDigest(job.digest + "\n" + (current?.etag || "initial"));
  let next = false;
  await withJobLease(env, job.day, "author", lease, async () => {
    let result: Result = { outcome: "inactive" };
    if (eligible(feed, env)) {
      try {
        const step = await collect(env, job, feed, attempt, current);
        if (step === "continue") {
          next = true;
          return;
        }
        result = step;
      } catch (error) {
        if (attempt < 3) throw error;
        const reason = error instanceof Error && /^(?:author_intake_http_\d{3}|invalid_author_ack)$/.test(error.message)
          ? error.message : "fetch_or_processing_error";
        result = { outcome: reason };
      }
    }
    const customMetadata = {
      outcome: result.outcome, accepted: String(result.accepted || 0), skipped: String(result.skipped || 0),
    };
    await env.CONTENT_BUCKET.put(key, JSON.stringify({ at: stamp(), ...result }), { ...createOnce, customMetadata });
  });
  if (next) {
    // The queue carries neither the work data nor a caller-chosen offset.
    await env.IMPORT_QUEUE.send({ kind: job.kind, day: job.day, digest: job.digest }, { delaySeconds: 2 });
  }
}


// Reuse the exact author parser, server receipt and staged cursor. Only
// current directory digests originating in a protected manual plan reach here.
type ManualAuthorEnv = DailyEnv & Parameters<typeof matchesPairedDjango>[0];
export type ManualAuthorTarget = Pick<Feed, "author_id" | "source_id" | "feed_url">;
export async function currentManualAuthorRefs(env: DailyEnv) {
  if (env.DISCOVER_DAILY_AUTHOR_RSS !== "true") return [];
  const { entries } = await currentAuthorDirectory(env);
  return entries.map(feed => ({
    reference: digestOf(feed),
    target: { author_id: feed.author_id, source_id: feed.source_id, feed_url: feed.feed_url },
  }));
}

async function currentManualAuthor(env: ManualAuthorEnv, digest: string, target?: ManualAuthorTarget) {
  // Incomplete mixed-version legacy plans still revalidate; no old plan
  // can invent an exact identity or authorize a poll from cached metadata.
  if (!target) return (await currentAuthorDirectory(env)).entries.find(row => digestOf(row) === digest);
  if (!uuid.test(target.author_id) || !uuid.test(target.source_id) ||
      typeof target.feed_url !== "string" || digestOf(target) !== digest) throw new Error("invalid_manual_author_target");
  const response = await postReadingCatalog(env, "manual-author-feed", target);
  if (!response.ok || response.redirected || !matchesPairedDjango(env, response.headers.get("X-ReaderPod-Django-Artifact"))) {
    throw new Error("author_directory_unavailable");
  }
  const value = await response.json<{ feeds?: Feed[] }>();
  if (!Array.isArray(value?.feeds) || value.feeds.length > 1) throw new Error("author_directory_unavailable");
  const feed = value.feeds[0];
  if (!feed || digestOf(feed) !== digest || !eligible(feed, env)) return;
  const learned = await rssOnlyOrigins(env.CONTENT_BUCKET, feed.is_substack ? [feed.source_domain] : []);
  const current = rssOnly(feed.source_domain, learned) ? { ...feed, is_substack: true, requires_byline: true } : feed;
  return current.is_substack && new URL(current.feed_url).pathname.replace(/\/+$/, "") !== "/feed" ? undefined : current;
}

export async function collectManualAuthorStep(env: ManualAuthorEnv, day: string, digest: string, namespace: string,
  attempt: number, canContinue: () => boolean, beforeOrigin: () => Promise<void>, target?: ManualAuthorTarget): Promise<Result | "continue"> {
  if (!canContinue()) return { outcome: "expired" };
  if (env.DISCOVER_DAILY_AUTHOR_RSS !== "true" || !/^[0-9a-f]{64}$/.test(digest)) return { outcome: "inactive" };
  const feed = await currentManualAuthor(env, digest, target);
  if (!feed || !eligible(feed, env)) return { outcome: "inactive" };
  const current = await env.CONTENT_BUCKET.get(namespace + "author-checkpoint/" + digest);
  try {
    return await collect(env, { kind:"discover_author_feed", day, digest }, feed, attempt, current, namespace, canContinue, async () => {
      await beforeOrigin();
      const fresh = await currentManualAuthor(env, digest, target);
      return !!fresh && eligible(fresh, env) && fresh.source_domain === feed.source_domain &&
        fresh.author_name === feed.author_name && fresh.is_substack === feed.is_substack &&
        fresh.requires_byline === feed.requires_byline;
    });
  } catch (error) {
    if (error instanceof ManualAuthorExpired) return { outcome: "expired" };
    throw error;
  }
}
