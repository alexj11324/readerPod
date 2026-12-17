/**
 * Held, feed-level metadata handoff. No scheduler, fetch, publication, model,
 * durable store or paid capability. The ordinary sample is a different output.
 * One normalized, byte-bounded parse feeds both consumers.
 */
import {
  canonicalizeUrl, isNonEssayDiscoverCandidate, observePublisherFeed,
  type DiscoverEnv, type DiscoverSourceDef,
} from "./discover";
import { discoverOwnerPaywallHeld } from "./discover-owner-paywall";
import { isBlocklistedDomain } from "./extract";
import { readFeedEnvelope } from "./feed-parser";
import { firstPartyArticle } from "./article-address";
import { sha256HexSync as digest } from "./markdown-content";
import { publisherHost, rssOnly, substackChannel } from "./rss-only";

const BATCH = 25;
const HEX = /^[a-f0-9]{64}$/;
type Scope = {
  source_id: string; feed_url: string; domain: string; revision: string;
  display_scope: "metadata_only" | "metadata_and_excerpt" | "public_full_authorized";
};
export type ObservationGrant = { scope: Scope; rssOnly: ReadonlySet<string> };
type Head = { etag: string | null; modified: string | null };
type Row = { canonical_url: string; title: string; summary: string; author_name: string; published_at: string | null };
type Manifest = {
  owner: string; headers: Head; hashes: string[]; count: number; complete: boolean;
};
export type Pending = { edition: string; manifest: Manifest; page: number };
export type Receipt = { coverage: "publisher-metadata-v1"; edition: string; manifest: Manifest; received: number };
type BatchAck = { digest: string; received: number; source_id: string; revision: string };
const ownerKey = (s: Scope) => digest(JSON.stringify([s.source_id, s.revision, s.domain, s.feed_url, s.display_scope]));
const identity = (m: Manifest) => digest(JSON.stringify([
  m.owner, m.headers.etag, m.headers.modified, m.count, m.hashes, m.complete,
]));

function requireGrant(env: DiscoverEnv, source: DiscoverSourceDef, grant: ObservationGrant) {
  const scope = grant.scope;
  const feed = new URL(scope.feed_url);
  if (!/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/.test(scope.source_id) ||
      !HEX.test(scope.revision) || !["metadata_only","metadata_and_excerpt","public_full_authorized"].includes(scope.display_scope) ||
      source.kind !== "publisher" || source.isActive !== true || (source.adapter ?? "rss") !== "rss" ||
      source.isLinkAggregator || source.sourceCategory === "substack" || source.blockerNote ||
      scope.domain !== source.domain || scope.feed_url !== source.feedUrl || feed.href !== source.feedUrl ||
      feed.protocol !== "https:" || feed.port || feed.username || feed.password || feed.search || feed.hash ||
      publisherHost(feed.hostname) !== source.domain || discoverOwnerPaywallHeld(source.domain) || rssOnly(source.domain, grant.rssOnly) ||
      isBlocklistedDomain(feed.href, env.EXTRACTION_DOMAIN_BLOCKLIST, env.EXTRACTION_BLOCKLIST_EXTRA)) {
    throw new Error("publisher_grant_unavailable");
  }
}

// Only the authoritative completed-state record may be supplied as receipt.
// Legacy ETag/Last-Modified and day-level sampled-run markers are never proof.
export function planPublisherPoll(
  env: DiscoverEnv, source: DiscoverSourceDef, grant: ObservationGrant, pending?: Pending, receipt?: Partial<Receipt>,
) {
  requireGrant(env, source, grant);
  const owner = ownerKey(grant.scope);
  if (pending) {
    if (pending.manifest.owner !== owner || pending.edition !== identity(pending.manifest)) {
      throw new Error("publisher_pending_changed");
    }
    return { kind: "resume" as const, pending };
  }
  const headers = new Headers();
  const m = receipt?.manifest;
  if (receipt?.coverage === "publisher-metadata-v1" && m?.owner === owner && m.complete &&
      m.headers && Array.isArray(m.hashes) && m.hashes.every(h => HEX.test(h)) && m.count > 0 &&
      receipt.received === m.count && m.hashes.length === Math.ceil(m.count / BATCH) && receipt.edition === identity(m)) {
    if (m.headers.etag) headers.set("If-None-Match", m.headers.etag);
    if (m.headers.modified) headers.set("If-Modified-Since", m.headers.modified);
  }
  return { kind: "poll" as const, headers };
}

export async function capturePublisher(
  env: DiscoverEnv, source: DiscoverSourceDef, grant: ObservationGrant,
  response: Response, finalUrl: string, receipt?: Partial<Receipt>,
) {
  const request = planPublisherPoll(env, source, grant, undefined, receipt);
  if (request.kind !== "poll" || finalUrl !== source.feedUrl) throw new Error("publisher_scope_changed");
  if (response.status === 304 && (request.headers.has("If-None-Match") || request.headers.has("If-Modified-Since"))) {
    const etag = response.headers.get("etag");
    if (etag && request.headers.has("If-None-Match") && request.headers.get("If-None-Match") !== etag) {
      throw new Error("publisher_validator_changed");
    }
    return { kind: "unchanged" as const };
  }
  if (response.status !== 200) throw new Error("publisher_coverage_unproven");
  const { text, clipped } = await readFeedEnvelope(response);
  const observed = observePublisherFeed(text, source, new Date().toISOString());
  if (!observed) throw new Error("publisher_channel_unverified");
  if (substackChannel(observed.metadata.generator, source.feedUrl)) {
    return { kind: "feed_only" as const };
  }
  const rows = new Map<string, Row>();
  let complete = !clipped;
  for (const entry of observed.metadata.entries) {
    const canonical_url = canonicalizeUrl(entry.url);
    const title = entry.title?.trim().slice(0, 500);
    const summary = grant.scope.display_scope === "metadata_only" ? "" : (entry.summary_text || "").slice(0, 260);
    const published_at = entry.published_at;
    if (!title || title.length < 4 || entry.podcast ||
        !firstPartyArticle(entry.url.split("#", 1)[0], source.domain) || !canonical_url || !firstPartyArticle(canonical_url, source.domain) ||
        canonical_url === canonicalizeUrl(source.feedUrl) || rows.has(canonical_url) ||
        isNonEssayDiscoverCandidate({ canonical_url, title, summary, content_kind: "article" })) continue;
    if (published_at && !(Date.parse(published_at) <= Date.now())) { complete = false; continue; }
    const author_name = entry.has_explicit_authorship ? (entry.primary_author || "").slice(0, 255) : "";
    rows.set(canonical_url, { canonical_url, title, summary, author_name, published_at: published_at || null });
  }
  // No article-age cutoff applies to observations. Sampling and assessment
  // budgets never control the number of independently reviewable works.
  const ordered = [...rows.keys()].sort();
  const chunks: string[] = [];
  for (let i = 0; i < ordered.length; i += BATCH) {
    const items = ordered.slice(i, i + BATCH).map(key => rows.get(key)!);
    chunks.push(JSON.stringify({ scope: grant.scope, items }));
  }
  const owner = ownerKey(grant.scope);
  const headers = { etag: response.headers.get("etag"), modified: response.headers.get("last-modified") };
  const manifest: Manifest = { owner, headers, hashes: chunks.map(x => digest(x)), count: rows.size, complete };
  // Empty or unparseable material isn't a receipt. Poll unconditionally again.
  if (!chunks.length) return { kind: "unproven" as const, sample: observed.sample };
  const pending: Pending = { edition: identity(manifest), manifest, page: 0 };
  return { kind: "stage" as const, pending, chunks, sample: observed.sample };
}

// The owner stages immutable shards then CAS-publishes the manifest before
// consuming it. One call describes exactly one atomic checkpoint. Do not
// clear a pending edition on errors, a new response, or a stale CAS.
export async function observeNext(
  env: DiscoverEnv, source: DiscoverSourceDef, grant: ObservationGrant, pending: Pending, raw: string,
  ingest: (raw: string) => Promise<BatchAck>,
) {
  requireGrant(env, source, grant);
  const { manifest: m, page, edition } = pending;
  if (m.owner !== ownerKey(grant.scope) || identity(m) !== edition ||
      !Number.isSafeInteger(page) || page < 0 || page >= m.hashes.length ||
      !Number.isSafeInteger(m.count) || m.count < 1 || Math.ceil(m.count / BATCH) !== m.hashes.length ||
      digest(raw) !== m.hashes[page]) throw new Error("publisher_checkpoint_invalid");
  const ack = await ingest(raw);
  if (!ack || ack.digest !== m.hashes[page] || ack.source_id !== grant.scope.source_id ||
      ack.revision !== grant.scope.revision || ack.received !== Math.min(BATCH, m.count - page * BATCH)) {
    throw new Error("publisher_receipt_invalid");
  }
  if (page + 1 < m.hashes.length) return { kind: "advance" as const, pending: { ...pending, page: page + 1 } };
  if (!m.complete) return { kind: "partial" as const };
  const receipt: Receipt = { coverage: "publisher-metadata-v1", edition, manifest: m, received: m.count };
  return { kind: "complete" as const, receipt };
}

// Explicitly injected by a trusted owner, never selected by an environment
// flag or a request. No production implementation. The owner must persist
// all immutable chunks, CAS-stage the edition and guard any assessment by
// its ordinary per-item evidence receipt before allowing the sample to run.
interface SnapshotOwner {
  load(source: DiscoverSourceDef): Promise<null | {
    grant: ObservationGrant; current: number; pending?: Pending; receipt?: Receipt;
  }>;
  // CAS reserves the existing daily sample once; it cannot be reset by
  // reordering entries or rotating an ETag. Metadata is never quota-limited.
  stage(expected: number, pending: Pending, chunks: string[], dailyKey: string, day: string):
    Promise<"sample" | "metadata_only" | "conflict">;
}

export function publisherObserver(env: DiscoverEnv, owner: SnapshotOwner) {
  return async (source: DiscoverSourceDef, day: string) => {
    const state = await owner.load(source);
    if (state === null) return null; // not an enrolled source
    const { grant, receipt, pending, current } = state;
    const plan = planPublisherPoll(env, source, grant, pending, receipt);
    if (plan.kind === "resume") return { kind: "resume" as const };
    return {
      kind: "poll" as const, headers: plan.headers, binding: ownerKey(grant.scope),
      accept: async (response: Response, finalUrl: string) => {
        const result = await capturePublisher(env, source, grant, response, finalUrl, receipt);
        if (result.kind === "feed_only") return result;
        if (result.kind === "unchanged") {
          // A 304 proves a representation, not the right to reuse its sample.
          const live = await owner.load(source);
          if (!live || live.current !== current || live.pending || ownerKey(live.grant.scope) !== ownerKey(grant.scope) ||
              live.receipt?.edition !== receipt?.edition) throw new Error("publisher_conditional_stale");
          requireGrant(env, source, live.grant);
          return result;
        }
        if (result.kind !== "stage" || !/^\d{4}-\d{2}-\d{2}$/.test(day)) {
          throw new Error("publisher_stage_incomplete");
        }
        const dailyKey = digest(JSON.stringify(["publisher-sample-v1", grant.scope.source_id, day]));
        const outcome = await owner.stage(current, result.pending, result.chunks, dailyKey, day);
        if (outcome === "metadata_only") return { kind: "unchanged" as const };
        if (outcome !== "sample") throw new Error("publisher_stage_conflict");
        return { kind: "staged" as const, items: result.sample };
      },
    };
  };
}

export type PublisherObserver = ReturnType<typeof publisherObserver>;
