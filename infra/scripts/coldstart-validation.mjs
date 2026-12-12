import { createHash } from "node:crypto";
import { execSync } from "node:child_process";
// Local cold-start validation driver for Issue #12.
//
// Runs the REAL cold-start selection + enrichment pipeline end-to-end against live
// sources (no mocks): discovery channels -> selection -> per-author enrichment ->
// admission report. Cloudflare R2/Queue bindings are emulated in-process; a
// file-backed R2 store reproduces warm/cold cache behavior honestly.
//
// Usage (from infra/):
//   node --import ./workers/__tests__/ts-loader.mjs scripts/coldstart-validation.mjs
//
// Environment knobs:
//   COLD_START_R2_STORE_PATH   file-backed R2 store to load before the run (warm mode);
//                              omit for a fresh cold-start.
//   COLD_START_R2_PATH         where to dump the resulting R2 store after the run.
//   COLD_START_SUMMARY_PATH    where to write the final summary JSON.
//   COLD_START_PROGRESS_PATH   where to write periodic progress JSON.
//   COLD_START_VALIDATION_WORKERS  enrichment concurrency (default 4).
//   COLD_START_VALIDATION_NAMES    pipe-separated entries, each "Name@domain" or
//                                  "Display Name (@handle)@x.com"; when set,
//                              skips selection and enriches just those authors
//                              (single-author regression mode).
//   COLD_START_TRIGGER         trigger label recorded on enrich jobs
//                              (default "cold_start"; use "incomplete_revalidate" for retry waves).

import fs from "node:fs";
import {
  AUTHOR_COLD_START_MANIFEST_PREFIX,
  buildColdStartAdmissionReport,
  processAuthorColdStartQueueMessage,
} from "../workers/author-cold-start.ts";
import { handleAuthorEnrichQueue, substackWalkTelemetryByDomain } from "../workers/authors.ts";
import { normalizeAuthorKeySlug, normalizeRegistryDomain } from "../workers/author-registry.ts";

function loadStore(path) {
  if (!path || !fs.existsSync(path)) return new Map();
  const raw = JSON.parse(fs.readFileSync(path, "utf8"));
  return new Map(Object.entries(raw.objects || {}));
}

function dumpStore(store, path) {
  fs.writeFileSync(path, JSON.stringify({ objects: Object.fromEntries(store) }));
}

function createFileBackedR2Bucket(store) {
  const encode = async (value) => {
    if (typeof value === "string") return Buffer.from(value, "utf8").toString("base64");
    if (value instanceof ArrayBuffer) return Buffer.from(value).toString("base64");
    if (value instanceof Uint8Array) return Buffer.from(value).toString("base64");
    if (value && typeof value.getReader === "function") {
      const chunks = [];
      const reader = value.getReader();
      for (;;) {
        const { done, value: chunk } = await reader.read();
        if (done) break;
        chunks.push(Buffer.from(chunk));
      }
      return Buffer.concat(chunks).toString("base64");
    }
    return Buffer.from(String(value), "utf8").toString("base64");
  };
  const makeObject = (key, entry) => ({
    key,
    size: Buffer.from(entry.value, "base64").length,
    etag: entry.etag || "",
    uploaded: new Date(entry.uploaded || Date.now()),
    httpMetadata: entry.httpMetadata || {},
    customMetadata: entry.customMetadata || {},
    async text() {
      return Buffer.from(entry.value, "base64").toString("utf8");
    },
    async json() {
      return JSON.parse(Buffer.from(entry.value, "base64").toString("utf8"));
    },
    async arrayBuffer() {
      const buf = Buffer.from(entry.value, "base64");
      return buf.buffer.slice(buf.byteOffset, buf.byteOffset + buf.byteLength);
    },
  });
  let etagCounter = 0;
  const nextEtag = () => `etag-${Date.now().toString(36)}-${(etagCounter += 1)}`;
  return {
    async put(key, value, options = {}) {
      // Real R2 conditional-write semantics, ATOMIC emulation: encode FIRST, then the
      // condition check + store.set run synchronously in one continuation — no await
      // between read-check and write, or two concurrent writers both pass CAS before
      // either writes and the harness false-passes exactly the race it must prove.
      const encoded = await encode(value);
      const existing = store.get(key);
      const onlyIf = options.onlyIf || null;
      if (onlyIf) {
        const conditions = Array.isArray(onlyIf) ? onlyIf : [onlyIf];
        for (const cond of conditions) {
          if (!cond || typeof cond !== "object") continue;
          if (typeof cond.etagMatches === "string") {
            if (!existing || existing.etag !== cond.etagMatches) return null;
          }
          if (cond.etagDoesNotMatch === "*" || (typeof cond.ifNoneMatch === "string" && cond.ifNoneMatch === "*")) {
            if (existing) return null;
          }
        }
      }
      // Headers form: new Headers({"if-none-match":"*"}) — Workers accepts Headers instances.
      if (onlyIf instanceof Object && typeof onlyIf.get === "function") {
        if (onlyIf.get("if-none-match") === "*" && existing) return null;
      }
      store.set(key, {
        value: encoded,
        uploaded: new Date().toISOString(),
        etag: nextEtag(),
        httpMetadata: options.httpMetadata || {},
        customMetadata: options.customMetadata || {},
      });
      return makeObject(key, store.get(key));
    },
    async get(key) {
      const entry = store.get(key);
      return entry ? makeObject(key, entry) : null;
    },
    async head(key) {
      const entry = store.get(key);
      return entry ? makeObject(key, entry) : null;
    },
    async delete(keys) {
      for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key);
    },
    async list(options = {}) {
      const prefix = options.prefix || "";
      // Honest key-based cursor pagination: production R2 paginates, and any consumer that
      // follows cursors (the reconciliation sweep included) must see ALL pages in the harness
      // — otherwise >1000-key matrices silently measure only the first page.
      const allKeys = [...store.keys()].filter((key) => key.startsWith(prefix)).sort();
      const limit = options.limit || 1000;
      const startIdx = options.cursor ? allKeys.findIndex((k) => k > options.cursor) : 0;
      const start = startIdx === -1 ? allKeys.length : startIdx;
      const limited = allKeys.slice(start, start + limit);
      const hasMore = start + limit < allKeys.length;
      return {
        objects: limited.map((key) => makeObject(key, store.get(key))),
        truncated: hasMore,
        cursor: hasMore && limited.length > 0 ? limited[limited.length - 1] : "",
      };
    },
  };
}

// --- Cost/latency instrumentation ---------------------------------------------------------
// Harness-level global fetch wrap: the worker-side cold-start/enrichment chain is the system
// under test — zeros in matrix cost rows must mean the instrumented chain really made zero
// provider calls, never that the overlay script didn't make them.
const fetchStats = {
  active: true,
  requests_total: 0,
  by_host: {},
  by_status_class: { "2xx": 0, "3xx": 0, "4xx": 0, "5xx": 0, error: 0 },
  elapsed_ms_total: 0,
};
const perSeedEnrichMs = new Map(); // seedKey -> elapsed wall-clock ms (last attempt)
let activeSeedKey = null; // attribution scope for per-seed fetch time (single-threaded await chain)
const _origFetch = globalThis.fetch;
globalThis.fetch = async (input, init) => {
  const started = Date.now();
  const host = (() => { try { return new URL(typeof input === "string" ? input : input.url).host; } catch { return "unknown"; } })();
  try {
    const resp = await _origFetch(input, init);
    const cls = `${Math.floor(resp.status / 100)}xx`;
    fetchStats.requests_total += 1;
    fetchStats.by_host[host] = (fetchStats.by_host[host] || 0) + 1;
    fetchStats.by_status_class[cls] = (fetchStats.by_status_class[cls] || 0) + 1;
    fetchStats.elapsed_ms_total += Date.now() - started;
    return resp;
  } catch (err) {
    fetchStats.requests_total += 1;
    fetchStats.by_host[host] = (fetchStats.by_host[host] || 0) + 1;
    fetchStats.by_status_class.error = (fetchStats.by_status_class.error || 0) + 1;
    fetchStats.elapsed_ms_total += Date.now() - started;
    throw err;
  }
};

function createMessage(body, attempts = 1) {
  return {
    body,
    attempts,
    id: `local-${Math.random().toString(36).slice(2)}`,
    timestamp: new Date(),
    ack() {
      this._acked = true;
    },
    retry(options) {
      this._retry = true;
      // Production queue retry backoff: the redelivery delay is part of the semantics
      // (lease contention must not spin hot), so the harness carries it into visibleAt.
      this._retryDelaySeconds = typeof options?.delaySeconds === "number" ? options.delaySeconds : 0;
    },
  };
}

const gitProbe = () => {
  try {
    return {
      head: execSync("git rev-parse HEAD", { encoding: "utf8" }).trim(),
      branch: execSync("git rev-parse --abbrev-ref HEAD", { encoding: "utf8" }).trim(),
      dirty: execSync("git status --porcelain", { encoding: "utf8" }).trim(),
    };
  } catch {
    return { head: null, branch: null, dirty: null };
  }
};

async function main() {
  const startedAt = Date.now();
  // Frozen-runtime provenance must be captured before any work starts. End-of-run-only
  // provenance can falsely attribute post-launch commits to a long matrix process.
  const startupGit = gitProbe();
  const storePath = process.env.COLD_START_R2_STORE_PATH || "";
  const outR2Path = process.env.COLD_START_R2_PATH || "/tmp/coldstart-validation-r2.json";
  const summaryPath = process.env.COLD_START_SUMMARY_PATH || "/tmp/coldstart-validation-summary.json";
  const progressPath = process.env.COLD_START_PROGRESS_PATH || "/tmp/coldstart-validation-progress.json";
  const workerCount = Math.max(1, Number(process.env.COLD_START_VALIDATION_WORKERS || 4));
  const namesSpec = (process.env.COLD_START_VALIDATION_NAMES || "").trim();
  const trigger = process.env.COLD_START_TRIGGER || "cold_start";
  const warmStore = loadStore(storePath);

  const env = {
    CONTENT_BUCKET: createFileBackedR2Bucket(warmStore),
    WORKER_SHARED_SECRET: process.env.WORKER_SHARED_SECRET || "local-validation-secret",
    // Jev transport propagation: the healing chain reads isJevConfigured(env) — without these
    // the harness silently exercises the no-model deterministic path even when a real key exists.
    // transparency: the run summary records which mode actually executed.
    ...(process.env.TYPESAFE_API_KEY ? { TYPESAFE_API_KEY: process.env.TYPESAFE_API_KEY } : {}),
    ...(process.env.JEV_BASE_URL ? { JEV_BASE_URL: process.env.JEV_BASE_URL } : {}),
  };

  const queue = [];
  let inFlight = 0;
  let processed = 0;
  let coldStartMessages = 0;
  let enrichMessages = 0;
  let retried = 0;
  let failed = 0;
  let done = false;

  const writeProgress = () => {
    try {
      fs.writeFileSync(
        progressPath,
        JSON.stringify({
          elapsed_seconds: Math.round((Date.now() - startedAt) / 1000),
          queued: queue.length,
          in_flight: inFlight,
          processed,
          retried,
          failed,
          warm_start: Boolean(storePath),
        })
      );
    } catch {
      // progress is best-effort
    }
  };

  // Production-shaped redelivery: retry backoff delays are NOT time-compressed even when
  // the revalidation wave is — lease/backoff semantics are part of what is being validated.
  const requeueWithRetryDelay = (body, attempts, delaySeconds) => {
    queue.push({ body, attempts, visibleAt: Date.now() + Math.max(0, (delaySeconds || 0) * 1000) });
  };

  const pumpOne = async (raw) => {
    const { body, attempts } = raw;
    inFlight += 1;
    writeProgress();
    try {
      if (body.kind === "author_cold_start") {
        const msg = createMessage(body, attempts);
        const discoveryStarted = Date.now();
        await processAuthorColdStartQueueMessage(msg, env);
        fetchStats.discovery_elapsed_ms = (fetchStats.discovery_elapsed_ms || 0) + (Date.now() - discoveryStarted);
        if (msg._retry) requeueWithRetryDelay(body, attempts + 1, msg._retryDelaySeconds || 0);
      } else if (body.kind === "author_enrich") {
        const msg = createMessage(body, attempts);
        const seedKey = `${body.domain || ""}::${(body.handle || body.authorName || "").toLowerCase().replace(/\s+/g, "-")}`;
        const enrichStarted = Date.now();
        await handleAuthorEnrichQueue([msg], env, undefined);
        perSeedEnrichMs.set(seedKey, (perSeedEnrichMs.get(seedKey) || 0) + (Date.now() - enrichStarted));
        if (msg._retry) {
          requeueWithRetryDelay(body, attempts + 1, msg._retryDelaySeconds || 0);
          retried += 1;
        }
      }
      processed += 1;
      if (body.kind === "author_cold_start") coldStartMessages += 1;
      else if (body.kind === "author_enrich") enrichMessages += 1;
    } catch (err) {
      failed += 1;
      if (attempts < 3) queue.push({ body, attempts: attempts + 1 });
      else console.error(`dropped after retries: ${body.kind} ${body.authorName || body.runId || ""}: ${err instanceof Error ? err.message : err}`);
    } finally {
      inFlight -= 1;
      writeProgress();
    }
  };

  // Production-shaped batch composition: the deployed consumer uses max_batch_size 10, so
  // a single invocation receives up to 10 visible author_enrich messages and the batch-level
  // wall-clock admission/requeue behavior is genuinely exercised. Per-message outcomes are
  // read back from each message's ack/retry flags exactly like the single-message path.
  const MAX_BATCH_SIZE = Math.max(1, Number(process.env.COLD_START_BATCH_SIZE || 10));
  const pumpEnrichBatch = async (items) => {
    inFlight += items.length;
    writeProgress();
    const msgs = items.map((item) => createMessage(item.body, item.attempts));
    try {
      const batchResult = await handleAuthorEnrichQueue(msgs, env, undefined);
      for (let i = 0; i < items.length; i += 1) {
        const item = items[i];
        const msg = msgs[i];
        const seedKey = `${item.body.domain || ""}::${(item.body.handle || item.body.authorName || "").toLowerCase().replace(/\s+/g, "-")}`;
        const measuredMs = batchResult?.message_timings?.[i]?.elapsed_ms;
        perSeedEnrichMs.set(seedKey, (perSeedEnrichMs.get(seedKey) || 0) + (typeof measuredMs === "number" ? measuredMs : 0));
        if (msg._retry) {
          requeueWithRetryDelay(item.body, item.attempts + 1, msg._retryDelaySeconds || 0);
          retried += 1;
        }
        processed += 1;
        enrichMessages += 1;
      }
    } catch (err) {
      // Batch-level transport failure: each message independently requeues, mirroring
      // Cloudflare redelivery semantics for an invocation that dies mid-batch.
      for (const item of items) {
        failed += 1;
        if (item.attempts < 3) queue.push({ body: item.body, attempts: item.attempts + 1 });
        else console.error(`dropped after retries: ${item.body.kind} ${item.body.authorName || ""}: ${err instanceof Error ? err.message : err}`);
      }
    } finally {
      inFlight -= items.length;
      writeProgress();
    }
  };

  const pumpLoop = async () => {
    while (!done) {
      const now = Date.now();
      // Batch composition: gather up to MAX_BATCH_SIZE visible author_enrich messages in
      // one consumer invocation; cold_start messages process singly (separate production
      // consumer semantics). Batching is greedy-but-fair in queue order.
      const visibleEnrich = [];
      let coldStartIdx = -1;
      for (let i = 0; i < queue.length; i += 1) {
        const item = queue[i];
        if ((item.visibleAt || 0) > now) continue;
        if (item.body.kind === "author_enrich" && visibleEnrich.length < MAX_BATCH_SIZE) {
          visibleEnrich.push(i);
        } else if (item.body.kind !== "author_enrich" && coldStartIdx === -1) {
          coldStartIdx = i;
        }
      }
      if (visibleEnrich.length === 0 && coldStartIdx === -1) {
        await new Promise((resolve) => setTimeout(resolve, 200));
        continue;
      }
      if (visibleEnrich.length > 0) {
        const items = [];
        for (let i = visibleEnrich.length - 1; i >= 0; i -= 1) {
          items.unshift(queue.splice(visibleEnrich[i], 1)[0]);
        }
        await pumpEnrichBatch(items);
      } else {
        const item = queue.splice(coldStartIdx, 1)[0];
        await pumpOne(item);
      }
    }
  };

  // Delayed visibility semantics: production queue send({delaySeconds}) means the message is
  // invisible until the delay elapses — the 30-minute incomplete_revalidate wave must not fire
  // immediately. COLD_START_REVALIDATE_DELAY_SECONDS compresses ONLY revalidation delays for
  // matrix practicality, and the artifact labels compressed-time validation honestly.
  const revalidateDelayOverride = process.env.COLD_START_REVALIDATE_DELAY_SECONDS;
  const delayScale = revalidateDelayOverride !== undefined && revalidateDelayOverride !== ""
    ? Math.max(0, Number(revalidateDelayOverride) / 1800)
    : 1;
  const effectiveDelayMs = (delaySeconds) => Math.max(0, (delaySeconds || 0) * 1000 * delayScale);
  const enqueueWithDelay = (body, delaySeconds) => {
    queue.push({ body, attempts: 1, visibleAt: Date.now() + effectiveDelayMs(delaySeconds) });
  };
  env.IMPORT_QUEUE = {
    async send(body, options) {
      enqueueWithDelay(body, options?.delaySeconds || 0);
    },
    async sendBatch(batch) {
      for (const entry of batch) enqueueWithDelay(entry.body, entry.options?.delaySeconds || 0);
    },
  };

  let inputSeedCount = 0;
  const uniqueSeedKeys = new Set();
  const seedProductionKeys = new Map();
  const workers = Array.from({ length: workerCount }, () => pumpLoop());

  let overlayManifestSha = null;
  if (namesSpec) {
    // Fixed-sample overlay regression mode: same newline/person-prefix parser contract as
    // matrix-baseline.mjs. personId is measurement metadata only — never enrichment identity
    // evidence. Production-shaped seed payloads come from the overlay manifest
    // (COLD_START_OVERLAY_MANIFEST JSON keyed domain::slug-or-handle); X rows carry profile_url
    // only, publisher rows real archive surfaces, no invented feeds. Bare-name rediscovery is
    // not what fixed overlay validates.
    const overlayManifestPath = process.env.COLD_START_OVERLAY_MANIFEST || "";
    // Fail closed: a missing/unreadable manifest must never silently degrade to root-homepage
    // seeding — that invalidates the fixed-overlay methodology.
    let overlayManifest = {};
    if (overlayManifestPath) {
      if (!fs.existsSync(overlayManifestPath)) {
        console.error(`FATAL: COLD_START_OVERLAY_MANIFEST not found: ${overlayManifestPath}`);
        process.exit(2);
      }
      try {
        const rawManifest = fs.readFileSync(overlayManifestPath, "utf8");
        overlayManifest = JSON.parse(rawManifest);
        overlayManifestSha = createHash("sha256").update(rawManifest, "utf8").digest("hex");
      } catch (err) {
        console.error(`FATAL: COLD_START_OVERLAY_MANIFEST malformed JSON: ${err instanceof Error ? err.message : err}`);
        process.exit(2);
      }
    }
    const entries = namesSpec.includes("\n")
      ? namesSpec.split("\n").map((l) => l.trim()).filter((l) => l && !l.startsWith("#"))
      : [namesSpec.trim()].filter(Boolean);
    for (const entryRaw of entries) {
      let entry = entryRaw;
      // Strip explicit person id prefix — measurement metadata, never enrichment evidence.
      const pm = /^person:[a-z0-9-]+\s*\|\s*(.+)$/i.exec(entry);
      if (pm) entry = pm[1];
      // Split on the LAST @ so handle-bearing seeds like "Balaji Srinivasan (@balajis)@x.com" parse.
      const at = entry.lastIndexOf("@");
      const authorName = at > 0 ? entry.slice(0, at).trim() : "";
      const domain = at > 0 ? entry.slice(at + 1).trim() : "";
      if (!authorName || !domain) {
        console.error(`FATAL: invalid overlay seed entry ${JSON.stringify(entryRaw)} — expected "person:<id> | Name@domain" or "Name@domain"`);
        process.exit(2);
      }
      const handleMatch = authorName.match(/\((@?[A-Za-z0-9_]{1,15})\)\s*$/);
      const handle = handleMatch ? handleMatch[1].replace(/^@/, "") : undefined;
      const displayName = authorName.replace(/\s*\((@?[A-Za-z0-9_]{1,15})\)\s*$/, "");
      // Raw measurement key = exact audited manifest/inventory contract. Canonical
      // production lookup keys are derived separately below; never collapse the two.
      const seedKey = `${domain}::${(handle || authorName).toLowerCase().replace(/\s+/g, "-")}`;
      inputSeedCount += 1;
      uniqueSeedKeys.add(seedKey);
      const canonicalDomain = normalizeRegistryDomain(domain);
      const productionKeys = new Set();
      if (handle) productionKeys.add(`${canonicalDomain}::${normalizeAuthorKeySlug(handle)}`);
      productionKeys.add(`${canonicalDomain}::${normalizeAuthorKeySlug(displayName)}`);
      seedProductionKeys.set(seedKey, [...productionKeys].filter((key) => !key.endsWith("::")));
      const shaped = overlayManifestPath ? overlayManifest[seedKey] : (overlayManifest[seedKey] || {});
      if (overlayManifestPath && !(seedKey in overlayManifest)) {
        console.error(`FATAL: overlay manifest missing exact entry for seed key ${seedKey} — no silent fallback allowed`);
        process.exit(2);
      }
      const enrichBody = {
        kind: "author_enrich",
        domain,
        authorName: displayName,
        handle,
        profileUrl: shaped.profileUrl || (domain === "x.com" && handle ? `https://x.com/${handle}` : undefined),
        homepageUrl: shaped.homepageUrl === null ? undefined : (shaped.homepageUrl || (domain === "x.com" ? undefined : `https://${domain}/`)),
        feedUrl: shaped.feedUrl || undefined,
        trigger,
        disablePaidFallback: true,
      };
      queue.push({ body: enrichBody, attempts: 1 });
      if (trigger === "cold_start") {
        // Fixed-sample validation must reproduce the production cold-start contract:
        // initial enrichment PLUS one delayed incomplete-revalidate wave. Without this,
        // overlay runs measure only a partial first pass and falsely look like terminal
        // recall regressions.
        queue.push({
          body: {
            ...enrichBody,
            trigger: "incomplete_revalidate",
            forceRefresh: false,
          },
          attempts: 1,
          visibleAt: Date.now() + effectiveDelayMs(1800),
        });
      }
    }
  } else if (storePath && trigger === "incomplete_revalidate") {
    // Warm retry wave: do NOT re-run selection. Enumerate existing registry records and
    // re-enqueue the incomplete ones for revalidation — the queue consumer's own
    // freshness/terminal checks decide per-record whether work is needed.
    let enqueued = 0;
    const enqueuedAuthorIds = new Set();
    for (const [key, entry] of warmStore) {
      if (!key.startsWith("authors/by-key/") || key.endsWith("::__site__.json")) continue;
      try {
        const rec = JSON.parse(Buffer.from(entry.value, "base64").toString("utf8"));
        if (!rec.domain || !rec.display_name) continue;
        // Alias composite keys replicate the same canonical record across every
        // corroborated edge domain: enqueueing per key would revalidate the same natural
        // person concurrently once per alias. Dedupe by canonical author_id — first key wins.
        const canonicalId = rec.author_id || rec.alias_of || key;
        if (enqueuedAuthorIds.has(canonicalId)) continue;
        enqueuedAuthorIds.add(canonicalId);
        const warmDomain = normalizeRegistryDomain(rec.domain);
        const warmSlug = normalizeAuthorKeySlug(rec.display_name);
        const warmSeedKey = `${warmDomain}::${warmSlug}`;
        inputSeedCount += 1;
        uniqueSeedKeys.add(warmSeedKey);
        seedProductionKeys.set(warmSeedKey, [warmSeedKey]);
        queue.push({
          body: {
            kind: "author_enrich",
            domain: rec.domain,
            authorName: rec.display_name,
            authorId: rec.author_id || null,
            // Production-shaped queue semantics: homepageUrl is the site ROOT or candidate
            // homepage, NEVER rec.profile_url — a publisher author-archive URL must never be
            // probed as a personal homepage (real wrong-author contamination vector).
            homepageUrl: `https://${rec.domain}/`,
            feedUrl: rec.feed_url || null,
            trigger: "incomplete_revalidate",
            disablePaidFallback: true,
            forceRefresh: false,
          },
          attempts: 1,
        });
        enqueued += 1;
      } catch {
        // skip malformed records
      }
    }
    console.log(`warm retry wave: enqueued ${enqueued} records for revalidation`);
  } else {
    queue.push({
      body: {
        kind: "author_cold_start",
        runId: `local-${Date.now()}-validation`,
        requestedAt: new Date().toISOString(),
        options: { trigger },
      },
      attempts: 1,
    });
  }

  // Wait until queue drains: no queued items, no in-flight work, and a quiet period
  // to let downstream enqueues (continuation waves) surface.
  for (;;) {
    await new Promise((resolve) => setTimeout(resolve, 3000));
    if (queue.length === 0 && inFlight === 0) {
      await new Promise((resolve) => setTimeout(resolve, 8000));
      if (queue.length === 0 && inFlight === 0) break;
    }
  }
  done = true;
  await Promise.allSettled(workers);

  // Bounded reconciliation sweep: converges any duplicate-live identities left by truly
  // simultaneous distributed first-seed writes before measurement. Metrics go into the report.
  const { reconcilePublisherEdgeDuplicateIdentities } = await import("../workers/author-registry.ts");
  const sweepMetrics = await reconcilePublisherEdgeDuplicateIdentities(env);
  console.log(`reconciliation sweep: ${JSON.stringify(sweepMetrics)}`);

  const report = await buildColdStartAdmissionReport(env);
  if (report && typeof report === "object") {
    report.reconciliation_sweep = sweepMetrics;
    report.cost_instrumentation = {
      active: fetchStats.active,
      requests_total: fetchStats.requests_total,
      http_requests_by_host: fetchStats.by_host,
      by_status_class: fetchStats.by_status_class,
      transport_elapsed_ms_total: fetchStats.elapsed_ms_total,
      per_seed_enrich_ms: Object.fromEntries(perSeedEnrichMs),
      // Same semantics as isJevConfigured: direct mode needs only TYPESAFE_API_KEY
      // (JEV_BASE_URL has a default); env.AI binding is another valid mode (absent locally).
      discovery_elapsed_ms: fetchStats.discovery_elapsed_ms ?? null,
      jev_configured: Boolean((process.env.TYPESAFE_API_KEY || "").trim()),
      // EFFECTIVE pipeline truth: harness seed messages always carry disablePaidFallback:true,
      // so Firecrawl is effectively OFF for matrix runs even when a key exists. Report both
      // key presence and effective use — never let a stripped key look like an active provider.
      firecrawl_key_present: Boolean((process.env.FIRECRAWL_API_KEY || "").trim()),
      firecrawl_configured: false,
    };
  }
  const elapsed = Math.round((Date.now() - startedAt) / 1000);
  let rows = report?.rows || [];
  // Scope rows to the selected (state=queued) manifest entries only. The run manifest
  // entries also carry rejected candidates, and admission accounting must cover exactly
  // the 1000 selected seeds — otherwise row counts inflate beyond the sample size.
  var droppedNonSeedRows = 0;
  if (!namesSpec) {
    const manifestKey = [...warmStore.keys()].find(
      (k) => /^authors\/cold-start\/v1\/runs\/.+\.json$/.test(k) && !k.endsWith(".status.json")
    );
    if (manifestKey) {
      try {
        const manifest = JSON.parse(Buffer.from(warmStore.get(manifestKey).value, "base64").toString("utf8"));
        const queuedSeedKeys = new Set(
          (manifest.entries || []).filter((e) => e.state === "queued").map((e) => e.seed_key)
        );
        if (queuedSeedKeys.size > 0) {
          const scoped = rows.filter((row) => queuedSeedKeys.has(row.seed_key));
          droppedNonSeedRows = rows.length - scoped.length;
          rows = scoped;
        }
      } catch {
        // manifest unreadable — fall back to unscoped rows
      }
    }
  }
  let aliasBindings = [];
  if ((namesSpec || trigger === "incomplete_revalidate") && rows.length === 0) {
    // Regression mode and warm retry waves have no cold-start manifest; report directly
    // from registry records — otherwise revalidated rows are invisible in acceptance evidence.
    // Alias composite keys (x.com::name vs x.com::handle) point at the same canonical
    // record — dedupe by author_id or the matrix double-counts one author as several.
    rows = [];
    const seenAuthorIds = new Set();
    aliasBindings = [];
    const productionKeyToSeedKey = new Map();
    for (const [seedKey, productionKeys] of seedProductionKeys.entries()) {
      for (const productionKey of productionKeys) productionKeyToSeedKey.set(productionKey, seedKey);
    }
    const candidatesBySeed = new Map([...uniqueSeedKeys].map((seedKey) => [seedKey, []]));
    for (const [key, entry] of warmStore) {
      if (!key.startsWith("authors/by-key/") || key.endsWith("::__site__.json")) continue;
      const bare = key.replace("authors/by-key/", "").replace(/\.json$/, "");
      const seedKey = productionKeyToSeedKey.get(bare);
      if (!seedKey) {
        // Out-of-scope composite aliases are evidence of correct identity expansion, not
        // input rows — expose them as diagnostics so consolidation is auditable without
        // inflating seed accounting.
        aliasBindings.push(bare);
        continue;
      }
      try {
        const rec = JSON.parse(Buffer.from(entry.value, "base64").toString("utf8"));
        candidatesBySeed.get(seedKey)?.push({ rec, bare });
      } catch {
        // skip malformed records
      }
    }
    for (const seedKey of uniqueSeedKeys) {
      const candidates = candidatesBySeed.get(seedKey) || [];
      const productionOrder = new Map((seedProductionKeys.get(seedKey) || []).map((key, index) => [key, index]));
      candidates.sort((a, b) => {
        const orderDelta = (productionOrder.get(a.bare) ?? 99) - (productionOrder.get(b.bare) ?? 99);
        if (orderDelta !== 0) return orderDelta;
        const aCount = Array.isArray(a.rec.articles) ? a.rec.articles.length : 0;
        const bCount = Array.isArray(b.rec.articles) ? b.rec.articles.length : 0;
        return bCount - aCount;
      });
      const seenAuthorIds = new Set();
      const distinct = [];
      for (const candidate of candidates) {
        const keyDomain = candidate.bare.split("::")[0] || candidate.rec.domain || "";
        const dedupeKey = `${candidate.rec.author_id || candidate.bare}::${keyDomain}`;
        if (seenAuthorIds.has(dedupeKey)) continue;
        seenAuthorIds.add(dedupeKey);
        distinct.push(candidate);
      }
      if (distinct.length > 1) {
        aliasBindings.push(`duplicate_live_seed_binding:${seedKey}:${distinct.map((c) => c.rec.author_id || c.bare).join(",")}`);
      }
      const chosen = distinct[0] || null;
      if (!chosen) {
        rows.push({
          seed_key: seedKey,
          matched_composite_key: null,
          author_name: "",
          primary_domain: seedKey.split("::")[0] || "",
          primary_category: "regression",
          admission_state: "missing_registry_record",
          enrichment_status: "missing",
          editorial_work_count: 0,
          total_work_count: 0,
          incomplete_archive_urls: [],
          closure_reason: "missing_registry_record",
          next_archive_count: 0,
          next_archive_urls: [],
          continuation_states: [],
        });
        continue;
      }
      const rec = chosen.rec;
      const articles = Array.isArray(rec.articles) ? rec.articles : [];
      const editorial = articles.filter((a) => (a.content_kind || "article") !== "podcast" && (a.content_kind || "article") !== "video" && (a.content_kind || "article") !== "book");
      rows.push({
        seed_key: seedKey,
        matched_composite_key: chosen.bare,
        author_name: rec.display_name || rec.normalized_name || "",
        primary_domain: rec.domain || "",
        primary_category: "regression",
        admission_state: articles.length > 0 || rec.enrichment_status === "completed" ? "admitted" : "incomplete",
        enrichment_status: rec.enrichment_status || "unknown",
        editorial_work_count: editorial.length,
        total_work_count: articles.length,
        incomplete_archive_urls: rec.next_archive_urls || rec.incomplete_archive_urls || [],
        closure_reason: (() => {
          const openEdges = (rec.cross_platform_evidence || []).filter((e) => {
            if (!e || typeof e !== "object") return false;
            if (e.incomplete_cause === "structurally_unsupported") return false;
            if (e.disposition === "negative_verified" || e.disposition === "excluded_non_bibliographic") return false;
            if (e.corroborated === false) return true;
            if (e.incomplete_cause) return true;
            return e.recall_exhausted !== true;
          });
          if (rec.enrichment_status === "completed") return "positive_closure";
          const reasons = [];
          if ((rec.next_archive_urls || []).length > 0) reasons.push("continuation_ledger_open");
          for (const e of openEdges) {
            reasons.push(`open_edge:${e.publisher_domain}:${e.incomplete_cause || e.recall_failure || "unexhausted"}`);
          }
          if (reasons.length === 0) reasons.push("insufficient_positive_evidence");
          return reasons.join("; ");
        })(),
        next_archive_count: (rec.next_archive_urls || []).length,
        next_archive_urls: rec.next_archive_urls || [],
        continuation_states: (rec.cross_platform_evidence || [])
          .filter((e) => e && (e.recall_incomplete_continuation || (e.recall_exhausted === false && e.recall_cursor)))
          .map((e) => ({
            publisher_domain: e.publisher_domain,
            continuation: e.recall_incomplete_continuation || null,
            cursor: e.recall_cursor || null,
            failure: e.recall_failure || null,
          })),
      });
    }
  }
  const admitted = rows.filter((row) => row.admission_state === "admitted").length;
  const incomplete = rows.filter((row) => row.admission_state === "incomplete").length;
  const missing = rows.filter((row) => row.admission_state === "missing_registry_record").length;
  const byStatus = {};
  for (const row of rows) {
    if (row.admission_state !== "admitted") continue;
    byStatus[row.enrichment_status || "unknown"] = (byStatus[row.enrichment_status || "unknown"] || 0) + 1;
  }
  const byCategory = {};
  for (const row of rows) {
    const cat = row.primary_category || "unknown";
    byCategory[cat] ||= { admitted: 0, incomplete: 0, missing: 0, total: 0 };
    byCategory[cat].total += 1;
    if (row.admission_state === "admitted") byCategory[cat].admitted += 1;
    else if (row.admission_state === "incomplete") byCategory[cat].incomplete += 1;
    else byCategory[cat].missing += 1;
  }
  const summary = {
    elapsed_seconds: elapsed,
    elapsed_minutes: Math.round((elapsed / 60) * 10) / 10,
    warm_start: Boolean(storePath),
    store_path_used: storePath || null,
    processed,
    retried,
    failed,
    input_seed_count: inputSeedCount || rows.length,
  alias_bindings: aliasBindings,
    unique_seed_keys: uniqueSeedKeys.size || rows.length,
    queue_messages_processed: processed,
    cold_start_messages: coldStartMessages,
    enrich_messages: enrichMessages,
    author_records_scoped: rows.length + droppedNonSeedRows,
    total_rows: rows.length,
    dropped_non_seed_rows: droppedNonSeedRows,
    admitted,
    incomplete,
    missing_registry_record: missing,
    reconciliation_exact: admitted + incomplete + missing === rows.length,
    admitted_by_enrichment_status: byStatus,
    by_category: byCategory,
    rows,
  };
  summary.substack_walk_telemetry = Object.fromEntries(substackWalkTelemetryByDomain.entries());
  // Cost sidecar emission is independent of manifest/report existence: regression mode has no
  // cold-start manifest (report null) but the harness really measured the run — regression
  // overlay is exactly where row-level enrichment timing is needed.
  // Artifact provenance: exact runtime SHA + config — matrix artifacts must state precisely
  // what code and knobs produced them. Startup state is the authoritative frozen-runtime
  // truth; end state is retained only to prove the checkout was not mutated during the run.
  const endGit = gitProbe();
  const gitHead = startupGit.head;
  const gitBranch = startupGit.branch;
  summary.provenance = {
    git_head_sha: gitHead,
    git_branch: gitBranch,
    runtime_frozen_sha_full: startupGit.head,
    runtime_git_dirty_at_start: startupGit.dirty,
    runtime_git_head_at_end: endGit.head,
    runtime_git_dirty_at_end: endGit.dirty,
    runtime_checkout_mutated_during_run: startupGit.head !== endGit.head || startupGit.dirty !== endGit.dirty,
    matrix_started_at: new Date(startedAt).toISOString(),
    matrix_ended_at: new Date().toISOString(),
    harness_config: {
      worker_count: workerCount,
      compression_disabled: delayScale === 1,
      revalidate_delay_scale: delayScale,
      trigger,
      warm_start: Boolean(storePath),
      store_path_used: storePath || null,
      names_mode: Boolean(namesSpec),
      overlay_manifest_path: process.env.COLD_START_OVERLAY_MANIFEST || null,
    },
  };
  if (typeof overlayManifestSha === "string" && overlayManifestSha) {
    summary.provenance.harness_config.overlay_manifest_sha256 = overlayManifestSha;
  }
  summary.time_compression = delayScale < 1
    ? { compressed: true, revalidate_delay_scale: delayScale, note: "compressed-time validation — retry wave timing shortened, NOT full-fidelity 1800s" }
    : { compressed: false };
  summary.cost_instrumentation = {
    active: fetchStats.active,
    requests_total: fetchStats.requests_total,
    http_requests_by_host: fetchStats.by_host,
    by_status_class: fetchStats.by_status_class,
    transport_elapsed_ms_total: fetchStats.elapsed_ms_total,
    per_seed_enrich_ms: Object.fromEntries(perSeedEnrichMs),
    discovery_elapsed_ms: fetchStats.discovery_elapsed_ms ?? null,
    jev_configured: Boolean((process.env.TYPESAFE_API_KEY || "").trim()),
    firecrawl_key_present: Boolean((process.env.FIRECRAWL_API_KEY || "").trim()),
    firecrawl_configured: false,
  };
  fs.writeFileSync(summaryPath, JSON.stringify(summary, null, 2));
  if (outR2Path) dumpStore(warmStore, outR2Path);
  console.log(`done in ${elapsed}s: admitted=${admitted} incomplete=${incomplete} missing=${missing} total=${rows.length}`);
  console.log(`summary: ${summaryPath}`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
