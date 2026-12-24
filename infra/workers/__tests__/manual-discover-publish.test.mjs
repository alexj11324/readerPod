import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash, generateKeyPairSync, randomUUID, sign } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import worker from "../index.ts";
import { resetDiscoverCacheForTests } from "../discover.ts";
import { scheduleDailyReading } from "../daily-reading.ts";
import { runManualDiscoverCollection } from "../manual-discover-collection.ts";
import {
  MANUAL_COLLECTION_QUEUE,
  resumeManualDiscoverPublish,
  runManualDiscoverPublish,
} from "../manual-discover-publish.ts";
import { DISCOVER_CATALOG_R2_KEY } from "../discover-metadata.ts";
import { PUBLISHED_READING_KEY } from "../public-reading.ts";
import { invalidateServingActiveReadingSourcesCache } from "../reading-catalog.ts";
import { today } from "../reading-store.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../..");

const OWNER_ACTOR_ID = "183887963";
const REPO_ID = "1486452289";
const ISSUER = "https://token.actions.githubusercontent.com";
const PUBLISH_AUDIENCE = "urn:readerpod:discover:manual-publish";
const COLLECTION_AUDIENCE = "urn:readerpod:discover:manual-collection";
const PUBLISH_WORKFLOW_REF =
  "alexj11324/readerPod/.github/workflows/readerpod-manual-discover-publish.yml@refs/heads/main";
const COLLECTION_WORKFLOW_REF =
  "alexj11324/readerPod/.github/workflows/readerpod-manual-discover-collect.yml@refs/heads/main";
const HEAD_SHA = "b".repeat(40);
const CONTEXT = { waitUntil() {} };

const rsaKey = generateKeyPairSync("rsa", { modulusLength: 2048 });
const b64url = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");

function deterministicRunId(workflowRunId) {
  const bytes = createHash("sha256")
    .update("alexj11324/readerpod:" + workflowRunId)
    .digest()
    .subarray(0, 16);
  bytes[6] = (bytes[6] & 15) | 64;
  bytes[8] = (bytes[8] & 63) | 128;
  const h = bytes.toString("hex");
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
}

function isoSecond(date = new Date()) {
  return date.toISOString().replace(/\.\d+Z$/, "Z");
}

function buildPublishJob(workflowRunId = "3001", extra = {}) {
  const issuedAt = extra.issued_at ?? isoSecond();
  return {
    kind: "discover_manual_publish",
    run_id: deterministicRunId(workflowRunId),
    day: issuedAt.slice(0, 10),
    actor_id: OWNER_ACTOR_ID,
    workflow_run_id: workflowRunId,
    issued_at: issuedAt,
    head_sha: HEAD_SHA,
    ...extra,
  };
}

function signProof(job, claimOverrides = {}, headerOverrides = {}, options = {}) {
  const iat = Math.floor(Date.now() / 1000);
  const audiencePrefix = options.audiencePrefix ?? PUBLISH_AUDIENCE;
  const workflowRef = options.workflowRef ?? PUBLISH_WORKFLOW_REF;
  const claims = {
    iss: ISSUER,
    aud: `${audiencePrefix}:${job.issued_at}`,
    environment: "production",
    repository_id: REPO_ID,
    repository_owner_id: OWNER_ACTOR_ID,
    repository: "alexj11324/readerPod",
    actor_id: OWNER_ACTOR_ID,
    run_id: job.workflow_run_id,
    run_attempt: "1",
    ref: "refs/heads/main",
    workflow_ref: workflowRef,
    event_name: "workflow_dispatch",
    sha: job.head_sha,
    iat,
    nbf: iat,
    exp: iat + 300,
    jti: randomUUID(),
    ...claimOverrides,
  };
  const body = `${b64url({ alg: "RS256", kid: "publish-fixture", ...headerOverrides })}.${b64url(claims)}`;
  const signature = sign("RSA-SHA256", Buffer.from(body), rsaKey.privateKey).toString("base64url");
  return { ...job, proof: `${body}.${signature}` };
}

function jwksResponse(url) {
  if (url !== `${ISSUER}/.well-known/jwks`) return null;
  return Response.json({
    keys: [{ ...rsaKey.publicKey.export({ format: "jwk" }), kid: "publish-fixture", alg: "RS256", use: "sig" }],
  });
}

function createMemoryR2() {
  const store = new Map();
  let version = 0;
  return {
    store,
    async head(key) {
      return store.get(key) ?? null;
    },
    async get(key) {
      return store.get(key) ?? null;
    },
    async put(key, raw, opts = {}) {
      const current = store.get(key);
      if (opts.onlyIf?.etagMatches && opts.onlyIf.etagMatches !== current?.etag) return null;
      if ((opts.onlyIf?.etagDoesNotMatch === "*" || opts.onlyIf?.get?.("if-none-match") === "*") && current) {
        return null;
      }
      const text = typeof raw === "string" ? raw : Buffer.from(raw).toString("utf8");
      const entry = {
        key,
        etag: `v${++version}`,
        uploaded: new Date(),
        customMetadata: opts.customMetadata,
        text: async () => text,
        json: async () => JSON.parse(text),
      };
      store.set(key, entry);
      return entry;
    },
    async list({ prefix = "", include, cursor = "0" } = {}) {
      const start = Number(cursor);
      const limit = 25;
      const keys = [...store.keys()].filter((k) => k.startsWith(prefix)).sort();
      const objects = keys.slice(start, start + limit).map((key) => ({
        key,
        etag: store.get(key).etag,
        uploaded: store.get(key).uploaded,
        customMetadata: include?.includes("customMetadata") ? store.get(key).customMetadata : undefined,
      }));
      return { objects, truncated: start + limit < keys.length, cursor: String(start + limit) };
    },
    async delete(keys) {
      for (const key of Array.isArray(keys) ? keys : [keys]) store.delete(key);
    },
  };
}

function articleHtml({ isFree = true, title = "Observatory Systems", paragraphs = 22 } = {}) {
  const ld = JSON.stringify({
    "@type": "Article",
    isAccessibleForFree: isFree,
    wordCount: 450,
  });
  const topics = [
    "optics and mirror calibration",
    "radio interferometry baselines",
    "atmospheric turbulence compensation",
    "archival photographic plates",
    "spectroscopic redshift catalogs",
    "orbital thermal shielding",
  ];
  const body = Array.from(
    { length: paragraphs },
    (_, i) =>
      `<p>Observation ${i + 1} describes how astronomers study ${topics[i % topics.length]} across independent observatories. Careful measurement over many nights shows how light behaves across distance, time, and seasons.</p>`,
  ).join("");
  return `<html><head><title>${title}</title><script type="application/ld+json">${ld}</script></head><body><article><h1>${title}</h1>${body}</article></body></html>`;
}

function mockJevResponse(state) {
  const answers = {};
  for (const [key, item] of Object.entries(state.articles)) {
    const noul = (n) => ({ type: "noul", noul: n });
    const choice = (c) => ({ type: "choice", choice: c });
    const isLow = String(item.title || "").toLowerCase().includes("low-signal");
    const values = {
      content_format: choice("standalone_essay_or_report"),
      is_standalone_reading: noul(isLow ? 0.35 : 0.92),
      is_promotional_dominant: noul(isLow ? 0.75 : 0.04),
      is_seo_filler_or_repetitive: noul(isLow ? 0.7 : 0.04),
      has_substantive_information: noul(isLow ? 0.35 : 0.92),
      fits_canonical_topic: noul(0.9),
      primary_topic: choice("science"),
      timeliness_type: choice("evergreen_deep"),
      substantive_depth_score: { type: "score", score: isLow ? 0.6 : 2.7 },
    };
    for (const [field, val] of Object.entries(values)) {
      answers[`${key}_${field}`] = val;
    }
  }
  return { model: "jev-1.14.0", answers, usage: { input_tokens: 1800, output_tokens: 20 } };
}

function createFixture(overrides = {}) {
  resetDiscoverCacheForTests();
  invalidateServingActiveReadingSourcesCache();
  const bucket = createMemoryR2();
  const queued = [];
  const assessments = [];
  const env = {
    CONTENT_BUCKET: bucket,
    IMPORT_QUEUE: {
      send: async (body, opts) => {
        queued.push({ body, ...(opts || {}) });
      },
      sendBatch: async (batch) => {
        for (const item of batch) queued.push({ body: item.body, delaySeconds: item.delaySeconds });
      },
    },
    DISCOVER_MANUAL_COLLECTION_ENABLED: "true",
    DISCOVER_AUTOMATIC_READING: "true",
    DISCOVER_PUBLIC_READING: "true",
    FIRECRAWL_DAILY_ENABLED: "true",
    CF_ACCOUNT_ID: "test-account",
    CF_AIG_GATEWAY_ID: "offline-gw",
    CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl",
    CF_AIG_TOKEN: "synthetic-aig-token",
    FIRECRAWL_RECOVERY_DAILY_CAP: "100",
    FIRECRAWL_RECOVERY_HISTORY_CAP: "20",
    FIRECRAWL_RECOVERY_30D_CAP: "1500",
    FIRECRAWL_RECOVERY_ALIASES: "primary",
    WORKER_SHARED_SECRET: "isolated-worker-secret",
    BACKEND_ORIGIN: "https://backend.example",
    AI: {
      run: async (_model, { state }) => {
        assessments.push(state);
        return mockJevResponse(state);
      },
    },
    ...overrides,
  };
  return { bucket, queued, assessments, env };
}

test("transient GitHub JWKS outage retries within admission window and stops once token expires", async (t) => {
  const fixedDay = "2026-12-24";
  const startMs = Date.parse(`${fixedDay}T00:14:00Z`);
  t.mock.timers.enable({ apis: ["Date"], now: new Date(startMs) });

  const { bucket, queued, env } = createFixture();
  let calls = 0;
  t.mock.method(globalThis, "fetch", async (input) => {
    assert.equal(String(input), `${ISSUER}/.well-known/jwks`);
    calls += 1;
    return new Response("upstream unavailable", { status: 503 });
  });

  const job = buildPublishJob("3020");
  let retries = 0;
  let acks = 0;

  await worker.queue(
    {
      queue: MANUAL_COLLECTION_QUEUE,
      messages: [
        {
          body: signProof(job, {}, { kid: "outage-fixture" }),
          attempts: 1,
          ack() {
            acks += 1;
          },
          retry(opts) {
            assert.equal(opts.delaySeconds, 45);
            retries += 1;
          },
        },
      ],
    },
    env,
    CONTEXT,
  );

  // Token expiring in 20s (< 45s) closes retry window cleanly
  await worker.queue(
    {
      queue: MANUAL_COLLECTION_QUEUE,
      messages: [
        {
          body: signProof(job, { exp: Math.floor(Date.now() / 1000) + 20 }, { kid: "outage-fixture" }),
          attempts: 2,
          ack() {
            acks += 1;
          },
          retry() {
            assert.fail("must not retry after token window closes");
          },
        },
      ],
    },
    env,
    CONTEXT,
  );

  assert.deepEqual([calls, retries, acks], [2, 1, 1]);
  assert.equal(bucket.store.size, 0);
  assert.deepEqual(queued, []);
});

test("end-to-end at 00:15 UTC (< 05:00 UTC): manual publish drives all 4 stages (catalog refresh -> Jev selection -> free + lawful Firecrawl extraction -> live PUBLISHED_READING_KEY) and 05:00 UTC cron is a zero-spend no-op", async (t) => {
  const fixedDay = "2026-12-24";
  const startMs = Date.parse(`${fixedDay}T00:15:00Z`);
  t.mock.timers.enable({ apis: ["Date"], now: new Date(startMs) });

  const { bucket, queued, assessments, env } = createFixture();
  const site = "observatory-press.example.org";
  const feedUrl = `https://${site}/rss.xml`;
  const directoryRow = {
    domain: site,
    slug: "observatory-press",
    name: "Observatory Press",
    feed_url: feedUrl,
    is_active: true,
    is_withdrawn: false,
    kind: "publisher",
    adapter: "rss",
  };

  const feedFetches = [];
  const originFetches = [];
  const firecrawlScrapes = [];

  t.mock.method(globalThis, "fetch", async (input, init = {}) => {
    const url = String(input.url || input);
    const jwks = jwksResponse(url);
    if (jwks) return jwks;

    if (url === "https://backend.example/v1/discover/catalog/source-directory?purpose=acquisition") {
      return Response.json({ purpose: "acquisition", sources: [directoryRow] });
    }
    if (
      url === "https://backend.example/v1/discover/catalog/source-directory?purpose=current" ||
      url === "https://backend.example/v1/discover/catalog/source-directory" ||
      url === "https://backend.example/v1/discover/catalog/source-states?purpose=current" ||
      url === "https://backend.example/v1/discover/catalog/source-states"
    ) {
      return Response.json({ sources: [directoryRow] });
    }
    if (url === "https://backend.example/v1/discover/catalog/reading-candidates") {
      return Response.json({ items: [], scanned: 0, next_cursor: "" });
    }
    if (url === "https://backend.example/v1/discover/catalog/upsert-batch") {
      const payload = JSON.parse(init.body);
      return Response.json({
        ok: true,
        sync_key: payload.sync_key,
        items_upserted: payload.items?.length ?? 0,
        blocked_items: 0,
        skipped_items: 0,
      });
    }
    if (url === feedUrl) {
      feedFetches.push(url);
      const pubDate = new Date(startMs - 3600_000).toUTCString();
      const xml = `<?xml version="1.0"?><rss version="2.0"><channel><title>Observatory Press</title>
        <item>
          <title>Direct Free Deep Essay on Telescopes</title>
          <link>https://${site}/articles/free-essay</link>
          <description>Long-form report examining modern astronomical surveys and instrumentation.</description>
          <pubDate>${pubDate}</pubDate>
        </item>
        <item>
          <title>WAF Protected Public Report on Radio Arrays</title>
          <link>https://${site}/articles/waf-blocked-public</link>
          <description>Public science report blocked by WAF challenge on direct fetch.</description>
          <pubDate>${pubDate}</pubDate>
        </item>
        <item>
          <title>Subscriber Only Paywalled Investigation</title>
          <link>https://${site}/articles/declared-paid</link>
          <description>Marked subscriber-only investigation that must never use Firecrawl recovery.</description>
          <pubDate>${pubDate}</pubDate>
        </item>
        <item>
          <title>Low-Signal Promotional Blurb</title>
          <link>https://${site}/articles/low-signal-blurb</link>
          <description>Short promotional item rejected by Jev quality triage.</description>
          <pubDate>${pubDate}</pubDate>
        </item>
      </channel></rss>`;
      return new Response(xml, {
        status: 200,
        headers: { "content-type": "application/rss+xml", etag: '"obs-v1"' },
      });
    }
    if (url.startsWith(`https://${site}/articles/`)) {
      originFetches.push(url);
      if (url.endsWith("/waf-blocked-public")) {
        return new Response("Just a moment...", { status: 403, headers: { "content-type": "text/html" } });
      }
      if (url.endsWith("/declared-paid")) {
        return new Response(articleHtml({ isFree: false, title: "Subscriber Only Paywalled Investigation" }), {
          status: 200,
          headers: { "content-type": "text/html" },
        });
      }
      return new Response(articleHtml({ isFree: true, title: "Direct Free Deep Essay on Telescopes" }), {
        status: 200,
        headers: { "content-type": "text/html" },
      });
    }
    if (url.startsWith("https://gateway.ai.cloudflare.com/v1/test-account/offline-gw/custom-firecrawl/v2/")) {
      if (init.method === "GET") {
        return Response.json({ success: true, data: { remainingCredits: 250 } });
      }
      const reqBody = JSON.parse(init.body);
      assert.equal(reqBody.proxy, "basic");
      assert.equal(reqBody.headers, undefined);
      firecrawlScrapes.push(reqBody.url);
      return Response.json({
        success: true,
        data: {
          metadata: { sourceURL: reqBody.url, url: reqBody.url, statusCode: 200 },
          rawHtml: articleHtml({ isFree: true, title: "WAF Protected Public Report on Radio Arrays" }),
        },
      });
    }
    assert.fail(`unexpected outbound fetch: ${url}`);
  });

  const job = buildPublishJob("3001");
  const signed = signProof(job);
  queued.push({ body: signed });

  // Drain the full queue pipeline strictly while UTC hour === 0 (< 05:00 UTC)
  let processed = 0;
  while (queued.length > 0) {
    assert.ok(++processed < 100, "pipeline queue loop did not converge");
    const next = queued.shift();
    const kind = next.body?.kind;
    if (
      ![
        "discover_manual_publish",
        "discover_cycle",
        "discover_acquire",
        "discover_publish",
      ].includes(kind)
    ) {
      continue;
    }
    let acked = false;
    await worker.queue(
      {
        queue: MANUAL_COLLECTION_QUEUE,
        messages: [
          {
            body: next.body,
            attempts: 1,
            ack() {
              acked = true;
            },
            retry() {
              assert.fail(`unexpected retry for ${kind}`);
            },
          },
        ],
      },
      env,
      CONTEXT,
    );
    assert.equal(acked, true, `expected ${kind} to ack`);
  }

  assert.equal(new Date().getUTCHours(), 0, "entire pipeline completed strictly before 05:00 UTC");

  // Stage 1: Request & receipt durably stored without leaking OIDC proof
  const runPrefix = `discover/manual-publish/v1/${fixedDay}/${job.run_id}/`;
  const storedRequest = await (await bucket.get(`${runPrefix}request.json`)).json();
  assert.deepEqual(storedRequest, job);
  assert.equal("proof" in storedRequest, false, "OIDC proof must never be persisted");
  const receipt = await (await bucket.get(`${runPrefix}receipt.json`)).json();
  assert.equal(receipt.status, "dispatched_discover_cycle");
  assert.equal(receipt.day, fixedDay);
  assert.equal(receipt.run_id, job.run_id);
  assert.equal(receipt.catalog_item_count, 4);
  assert.equal(receipt.hops, 1);
  assert.equal(feedFetches.length, 1);

  // Stage 2: Jev assessment ran; low-signal item filtered out of publication selection
  assert.ok(assessments.length >= 1, "Jev classification must run on catalog items");
  const selection = await (await bucket.get(`discover/acquisition/v1/${fixedDay}/selection.json`)).json();
  assert.equal(selection.items.length, 3, "Jev-suppressed low-signal item must be excluded from acquisition selection");

  // Stage 3: Free extraction + lawful anonymous Firecrawl recovery ONLY for WAF-blocked public item
  assert.deepEqual(firecrawlScrapes, [`https://${site}/articles/waf-blocked-public`]);
  assert.ok(originFetches.includes(`https://${site}/articles/free-essay`));
  assert.ok(originFetches.includes(`https://${site}/articles/declared-paid`));

  // Stage 4: Live PUBLISHED_READING_KEY + complete.json written
  const published = await (await bucket.get(PUBLISHED_READING_KEY)).json();
  assert.equal(published.automated, true);
  assert.equal(published.daily_run_date, fixedDay);
  assert.deepEqual(
    published.items.map((item) => item.canonical_url.split("/").at(-1)).sort(),
    ["free-essay", "waf-blocked-public"],
  );
  const complete = await (await bucket.get(`discover/acquisition/v1/${fixedDay}/complete.json`)).json();
  assert.equal(complete.free.saved, 1);
  assert.equal(complete.free.http_403, 1);
  assert.equal(complete.free.declared_paid, 1);
  assert.deepEqual(complete.recovery, { saved: 1 });

  // Later watchdog tick at 00:30 UTC and normal 05:00 UTC cron must perform ZERO duplicate work/spend
  const beforeFeedCount = feedFetches.length;
  const beforeOriginCount = originFetches.length;
  const beforeFirecrawlCount = firecrawlScrapes.length;
  const beforeAssessments = assessments.length;

  t.mock.timers.setTime(Date.parse(`${fixedDay}T00:30:00Z`));
  await resumeManualDiscoverPublish(env);
  assert.equal(queued.length, 0);

  t.mock.timers.setTime(Date.parse(`${fixedDay}T05:00:00Z`));
  await scheduleDailyReading(env, new Date(`${fixedDay}T05:00:00Z`));
  assert.equal(queued.length, 0);
  assert.equal(feedFetches.length, beforeFeedCount);
  assert.equal(originFetches.length, beforeOriginCount);
  assert.equal(firecrawlScrapes.length, beforeFirecrawlCount);
  assert.equal(assessments.length, beforeAssessments);
});

test("resumable collection_continuation_pending completes across 2 hops past 15-min OIDC expiry with zero collection lease deadlock and zero duplicate source polls", async (t) => {
  const fixedDay = "2026-12-24";
  const startMs = Date.parse(`${fixedDay}T00:16:00Z`);
  t.mock.timers.enable({ apis: ["Date"], now: new Date(startMs) });

  const { bucket, queued, env } = createFixture();

  // 140 active RSS sources => ~280 estimated subrequests > 250 DISCOVER_CAPTURE_MAX_SUBREQUESTS,
  // triggering a genuine refreshDiscoverCatalog yield (`collection_continuation_pending: true`).
  const sourceCount = 140;
  const directoryRows = Array.from({ length: sourceCount }, (_, i) => ({
    domain: `cont-${i}.example.org`,
    slug: `cont-${i}`,
    name: `Continuation Source ${i}`,
    feed_url: `https://cont-${i}.example.org/rss.xml`,
    is_active: true,
    is_withdrawn: false,
    kind: "publisher",
    adapter: "rss",
  }));

  const feedFetchCounts = new Map();
  let jwksFetches = 0;

  t.mock.method(globalThis, "fetch", async (input, init = {}) => {
    const url = String(input.url || input);
    if (url === `${ISSUER}/.well-known/jwks`) {
      jwksFetches += 1;
      assert.equal(Date.now(), startMs, "OIDC JWKS must only be consulted on initial admission, never on continuation");
      const jwk = rsaKey.publicKey.export({ format: "jwk" });
      return Response.json({
        keys: [
          { ...jwk, kid: "publish-fixture", alg: "RS256", use: "sig" },
          { ...jwk, kid: "continuation-fixture", alg: "RS256", use: "sig" },
        ],
      });
    }
    if (
      url.startsWith("https://backend.example/v1/discover/catalog/source-directory") ||
      url.startsWith("https://backend.example/v1/discover/catalog/source-states")
    ) {
      return Response.json({ sources: directoryRows });
    }
    if (url === "https://backend.example/v1/discover/catalog/upsert-batch") {
      const payload = JSON.parse(init.body);
      return Response.json({
        ok: true,
        sync_key: payload.sync_key,
        items_upserted: payload.items?.length ?? 0,
        blocked_items: 0,
        skipped_items: 0,
      });
    }
    const match = /^https:\/\/cont-(\d+)\.example\.org\/rss\.xml$/.exec(url);
    if (match) {
      const idx = Number(match[1]);
      feedFetchCounts.set(idx, (feedFetchCounts.get(idx) ?? 0) + 1);
      const pubDate = new Date(startMs - 1800_000).toUTCString();
      const xml = `<?xml version="1.0"?><rss version="2.0"><channel><title>Source ${idx}</title>
        <item>
          <title>Resumable Essay ${idx}</title>
          <link>https://cont-${idx}.example.org/articles/story-${idx}</link>
          <description>Long-form independent analysis ${idx}.</description>
          <pubDate>${pubDate}</pubDate>
        </item></channel></rss>`;
      return new Response(xml, {
        status: 200,
        headers: { "content-type": "application/rss+xml", etag: `"cont-${idx}"` },
      });
    }
    assert.fail(`unexpected fetch: ${url}`);
  });

  const job = buildPublishJob("3002");
  const signed = signProof(job, {}, { kid: "continuation-fixture" });
  const runPrefix = `discover/manual-publish/v1/${fixedDay}/${job.run_id}/`;

  // Hop 1: Admits via OIDC, hits subrequest budget, releases `collection` lease, and re-enqueues without proof
  const hop1 = await runManualDiscoverPublish(env, signed, CONTEXT);
  assert.equal(hop1, "continuing");
  assert.equal(jwksFetches, 1);

  const collectionLease = await bucket.get(`discover/acquisition/v1/${fixedDay}/claims/collection`);
  assert.equal(
    collectionLease?.customMetadata?.released,
    "true",
    "collection lease MUST be released before continuation hop to avoid 14-minute deadlock",
  );
  assert.equal(await bucket.get(`${runPrefix}receipt.json`), null, "receipt must not be written before collection finishes");
  assert.equal((await (await bucket.get(`${runPrefix}progress.json`)).json()).hops, 1);

  const continuationEnqueues = queued.filter((entry) => entry.body?.kind === "discover_manual_publish");
  assert.equal(continuationEnqueues.length, 1);
  assert.equal(continuationEnqueues[0].delaySeconds, 15);
  assert.deepEqual(continuationEnqueues[0].body, job);
  assert.equal("proof" in continuationEnqueues[0].body, false, "continuation message must omit OIDC proof");
  assert.equal(
    queued.filter((entry) => entry.body?.kind === "discover_cycle").length,
    0,
    "must not prematurely enqueue discover_cycle while collection is yielding",
  );

  // Advance clock by +20 minutes (past the 15-minute OIDC proof & admission window!)
  t.mock.timers.setTime(startMs + 20 * 60_000);
  queued.length = 0;

  // Hop 2 (and any remaining hops): Authenticates strictly against durable `request.json`, finishes collection, dispatches discover_cycle
  let outcome = await runManualDiscoverPublish(env, continuationEnqueues[0].body, CONTEXT);
  let hops = 2;
  while (outcome === "continuing" && hops < 10) {
    const nextCont = queued.find((entry) => entry.body?.kind === "discover_manual_publish");
    assert.ok(nextCont, "expected continuation message");
    queued.length = 0;
    hops += 1;
    outcome = await runManualDiscoverPublish(env, nextCont.body, CONTEXT);
  }

  assert.equal(outcome, "dispatched_discover_cycle");
  assert.equal(jwksFetches, 1, "continuation hops must NEVER require fresh OIDC verification");
  assert.equal(feedFetchCounts.size, sourceCount);
  for (let i = 0; i < sourceCount; i += 1) {
    assert.equal(feedFetchCounts.get(i), 1, `source ${i} must be fetched exactly once across all hops`);
  }
  const receipt = await (await bucket.get(`${runPrefix}receipt.json`)).json();
  assert.equal(receipt.status, "dispatched_discover_cycle");
  assert.equal(receipt.catalog_item_count, sourceCount);
  assert.equal(receipt.hops, hops);
  assert.ok(queued.some((entry) => entry.body?.kind === "discover_cycle" && entry.body?.day === fixedDay));
  assert.ok(await bucket.get(DISCOVER_CATALOG_R2_KEY));
});

test("replaying manual-collection OIDC token, wrong workflow, forged/expired claims, or wrong queue is denied with zero R2 writes and zero dispatches", async (t) => {
  const fixedDay = "2026-12-24";
  const startMs = Date.parse(`${fixedDay}T00:15:00Z`);
  t.mock.timers.enable({ apis: ["Date"], now: new Date(startMs) });

  const { bucket, queued, env } = createFixture();
  t.mock.method(globalThis, "fetch", async (input) => {
    const jwks = jwksResponse(String(input.url || input));
    if (jwks) return jwks;
    assert.fail(`unexpected network call during denied admission: ${String(input)}`);
  });

  const publishJob = buildPublishJob("3010");
  const validPublish = signProof(publishJob);
  const tamperedPublish = { ...validPublish, proof: validPublish.proof.replace(/\.[^.]+$/, ".AAAAAAAA") };

  // 1. Exact manual-collection token replayed as discover_manual_publish
  const collectionTokenAsPublish = signProof(
    publishJob,
    {},
    {},
    { audiencePrefix: COLLECTION_AUDIENCE, workflowRef: COLLECTION_WORKFLOW_REF },
  );
  // 2. Right publish audience, wrong workflow path (manual-collect workflow)
  const wrongWorkflowRef = signProof(
    publishJob,
    {},
    {},
    { audiencePrefix: PUBLISH_AUDIENCE, workflowRef: COLLECTION_WORKFLOW_REF },
  );
  // 3. Right publish workflow, wrong audience (manual-collection audience)
  const wrongAudience = signProof(
    publishJob,
    {},
    {},
    { audiencePrefix: COLLECTION_AUDIENCE, workflowRef: PUBLISH_WORKFLOW_REF },
  );

  const deniedMessages = [
    publishJob, // unsigned
    tamperedPublish,
    collectionTokenAsPublish,
    wrongWorkflowRef,
    wrongAudience,
    { ...validPublish, run_id: randomUUID() },
    { ...validPublish, extra_input: "forbidden" },
    signProof(buildPublishJob("3011", { actor_id: "999999" })),
    signProof(buildPublishJob("3012", { day: "2020-01-01", issued_at: "2020-01-01T00:00:00Z" })),
    signProof(publishJob, { exp: Math.floor(Date.now() / 1000) - 1 }),
    signProof(publishJob, { iss: "https://untrusted.invalid" }),
    signProof(publishJob, { environment: "staging" }),
    signProof(publishJob, { repository_id: "987654" }),
    signProof(publishJob, { repository_owner_id: "987654" }),
    signProof(publishJob, { actor_id: "987654" }),
    signProof(publishJob, { ref: "refs/heads/feature" }),
    signProof(publishJob, { event_name: "pull_request" }),
    signProof(publishJob, { sha: "c".repeat(40) }),
    signProof(publishJob, { run_id: "9999" }),
    signProof(publishJob, { run_attempt: "2" }),
    signProof(publishJob, {}, { alg: "none" }),
  ];

  for (const msg of deniedMessages) {
    assert.equal(await runManualDiscoverPublish(env, msg, CONTEXT), "denied");
  }

  // Bidirectional non-replay: valid manual-publish JWT MUST be rejected by manual-discover-collection too!
  const publishTokenAsCollect = {
    ...validPublish,
    kind: "discover_manual_collect",
  };
  assert.equal(await runManualDiscoverCollection(env, publishTokenAsCollect), "denied");

  // Wrong queue MUST fail closed (ack without executing)
  let wrongQueueAck = 0;
  await worker.queue(
    {
      queue: "readerpod-rss-poll",
      messages: [
        {
          body: validPublish,
          attempts: 1,
          ack() {
            wrongQueueAck += 1;
          },
          retry() {
            assert.fail("wrong queue message must not retry");
          },
        },
      ],
    },
    env,
    CONTEXT,
  );
  assert.equal(wrongQueueAck, 1);

  assert.equal(bucket.store.size, 0, "denied/wrong-queue attempts must perform ZERO R2 writes");
  assert.deepEqual(queued, [], "denied/wrong-queue attempts must dispatch ZERO queue messages");
});

test("already-published day (complete.json or released.json) returns already_published with zero duplicate catalog/Jev/Firecrawl spend", async (t) => {
  const fixedDay = "2026-12-24";
  const startMs = Date.parse(`${fixedDay}T00:15:00Z`);
  t.mock.timers.enable({ apis: ["Date"], now: new Date(startMs) });

  for (const markerFile of ["complete.json", "released.json"]) {
    const { bucket, queued, assessments, env } = createFixture();
    await bucket.put(
      `discover/acquisition/v1/${fixedDay}/${markerFile}`,
      JSON.stringify({ day: fixedDay, completed_at: `${fixedDay}T00:10:00Z` }),
    );

    t.mock.method(globalThis, "fetch", async (input) => {
      const jwks = jwksResponse(String(input.url || input));
      if (jwks) return jwks;
      assert.fail(`already-published day must make ZERO outbound fetches, saw ${String(input)}`);
    });

    const job = buildPublishJob(markerFile === "complete.json" ? "3030" : "3031");
    const signed = signProof(job);
    const outcome = await runManualDiscoverPublish(env, signed, CONTEXT);
    assert.equal(outcome, "already_published");

    // Idempotent replay without proof returns already_published without touching network
    assert.equal(await runManualDiscoverPublish(env, job, CONTEXT), "already_published");

    const receipt = await (
      await bucket.get(`discover/manual-publish/v1/${fixedDay}/${job.run_id}/receipt.json`)
    ).json();
    assert.equal(receipt.status, "already_published");
    assert.equal(receipt.day, fixedDay);
    assert.equal(receipt.run_id, job.run_id);
    assert.ok(receipt.completed_at);
    assert.equal(assessments.length, 0);
    assert.deepEqual(queued, []);
  }
});

test("disabled switches and COST_KILL_SWITCH fail closed cleanly with durable receipts (including mid-run kill-switch activation)", async (t) => {
  const fixedDay = "2026-12-24";
  const startMs = Date.parse(`${fixedDay}T00:15:00Z`);
  t.mock.timers.enable({ apis: ["Date"], now: new Date(startMs) });

  const cases = [
    { overrides: { COST_KILL_SWITCH: "true" }, expectedReason: "cost_kill_switch_active", run: "3040" },
    { overrides: { DISCOVER_MANUAL_COLLECTION_ENABLED: "false" }, expectedReason: "manual_collection_disabled", run: "3041" },
    { overrides: { DISCOVER_AUTOMATIC_READING: "false" }, expectedReason: "automatic_reading_disabled", run: "3042" },
    { overrides: { DISCOVER_PUBLIC_READING: "false" }, expectedReason: "public_reading_disabled", run: "3043" },
  ];

  for (const { overrides, expectedReason, run } of cases) {
    const { bucket, queued, assessments, env } = createFixture(overrides);
    t.mock.method(globalThis, "fetch", async (input) => {
      const jwks = jwksResponse(String(input.url || input));
      if (jwks) return jwks;
      assert.fail(`disabled/kill-switch run must make ZERO outbound fetches, saw ${String(input)}`);
    });

    const job = buildPublishJob(run);
    const outcome = await runManualDiscoverPublish(env, signProof(job), CONTEXT);
    assert.equal(outcome, "disabled");
    const receipt = await (
      await bucket.get(`discover/manual-publish/v1/${fixedDay}/${job.run_id}/receipt.json`)
    ).json();
    assert.equal(receipt.status, "disabled");
    assert.equal(receipt.reason, expectedReason);
    assert.equal(assessments.length, 0);
    assert.deepEqual(queued, []);
  }

  // Mid-run kill-switch activation on an already-admitted continuation halts cleanly
  const { bucket, queued, env } = createFixture({ COST_KILL_SWITCH: "true" });
  const admittedJob = buildPublishJob("3044");
  const prefix = `discover/manual-publish/v1/${fixedDay}/${admittedJob.run_id}/`;
  await bucket.put(`${prefix}request.json`, JSON.stringify(admittedJob));
  await bucket.put("discover/manual-publish/v1/active.json", JSON.stringify(admittedJob));
  assert.equal(await runManualDiscoverPublish(env, admittedJob, CONTEXT), "disabled");
  const midRunReceipt = await (await bucket.get(`${prefix}receipt.json`)).json();
  assert.equal(midRunReceipt.reason, "cost_kill_switch_active");
  assert.deepEqual(queued, []);
});

test("watchdog resumes unfinished pre-05:00 run, enforces 2-hour lifetime & hop cap, and prevents concurrent second run collision", async (t) => {
  const fixedDay = "2026-12-24";
  const startMs = Date.parse(`${fixedDay}T00:15:00Z`);
  t.mock.timers.enable({ apis: ["Date"], now: new Date(startMs) });

  const { bucket, queued, env } = createFixture();
  t.mock.method(globalThis, "fetch", async (input) => {
    const jwks = jwksResponse(String(input.url || input));
    if (jwks) return jwks;
    assert.fail(`unexpected network call: ${String(input)}`);
  });

  const activeJob = buildPublishJob("3050");
  const activePrefix = `discover/manual-publish/v1/${fixedDay}/${activeJob.run_id}/`;
  await bucket.put("discover/manual-publish/v1/active.json", JSON.stringify(activeJob));
  await bucket.put(`${activePrefix}request.json`, JSON.stringify(activeJob));
  await bucket.put(
    `${activePrefix}receipt.json`,
    JSON.stringify({
      status: "dispatched_discover_cycle",
      day: fixedDay,
      run_id: activeJob.run_id,
      dispatched_at: isoSecond(),
      catalog_item_count: 5,
      hops: 1,
    }),
  );

  // Concurrent second owner dispatch while first run is in-flight returns already_in_progress
  const secondJob = buildPublishJob("3051");
  assert.equal(await runManualDiscoverPublish(env, signProof(secondJob), CONTEXT), "already_in_progress");
  assert.equal(queued.length, 0);

  // At 00:30 UTC (< 05:00 UTC), watchdog wakes discover_cycle while publication is unfinished
  t.mock.timers.setTime(startMs + 15 * 60_000);
  await resumeManualDiscoverPublish(env);
  assert.deepEqual(
    queued.map((m) => m.body),
    [{ kind: "discover_cycle", day: fixedDay }],
  );

  // Past 2-hour max lifetime, watchdog stops and continuation expires cleanly
  queued.length = 0;
  t.mock.timers.setTime(startMs + 2 * 60 * 60_000 + 1000);
  await resumeManualDiscoverPublish(env);
  assert.deepEqual(queued, []);

  const expiringJob = buildPublishJob("3052", { issued_at: isoSecond(new Date(startMs)) });
  const expPrefix = `discover/manual-publish/v1/${fixedDay}/${expiringJob.run_id}/`;
  await bucket.put(`${expPrefix}request.json`, JSON.stringify(expiringJob));
  assert.equal(await runManualDiscoverPublish(env, expiringJob, CONTEXT), "expired");
  const expReceipt = await (await bucket.get(`${expPrefix}receipt.json`)).json();
  assert.equal(expReceipt.status, "expired");
  assert.equal(expReceipt.reason, "max_lifetime_exceeded");

  // Hop cap (24) terminates cleanly inside the 2-hour window
  t.mock.timers.setTime(startMs + 30 * 60_000);
  const hopCapJob = buildPublishJob("3053", { issued_at: isoSecond(new Date(startMs)) });
  const hopPrefix = `discover/manual-publish/v1/${fixedDay}/${hopCapJob.run_id}/`;
  await bucket.put("discover/manual-publish/v1/active.json", JSON.stringify(hopCapJob));
  await bucket.put(`${hopPrefix}request.json`, JSON.stringify(hopCapJob));
  await bucket.put(`${hopPrefix}progress.json`, JSON.stringify({ hops: 24, updated_at: isoSecond() }));
  assert.equal(await runManualDiscoverPublish(env, hopCapJob, CONTEXT), "expired");
  const hopReceipt = await (await bucket.get(`${hopPrefix}receipt.json`)).json();
  assert.equal(hopReceipt.status, "expired");
  assert.equal(hopReceipt.reason, "max_hops_exceeded");
  assert.equal(hopReceipt.hops, 24);
  assert.deepEqual(queued, []);

  // Verified-empty daily collection writes receipt and does NOT dispatch discover_cycle
  const emptyJob = buildPublishJob("3054", { issued_at: isoSecond(new Date(startMs)) });
  const emptyPrefix = `discover/manual-publish/v1/${fixedDay}/${emptyJob.run_id}/`;
  await bucket.put("discover/manual-publish/v1/active.json", JSON.stringify(emptyJob));
  await bucket.put(`${emptyPrefix}request.json`, JSON.stringify(emptyJob));
  await bucket.put(
    `discover/daily-run/v1/${fixedDay}.json`,
    JSON.stringify({ run_date: fixedDay, item_count: 0 }),
    { customMetadata: { source_capture: "verified_empty" } },
  );
  assert.equal(await runManualDiscoverPublish(env, emptyJob, CONTEXT), "verified_empty");
  const emptyReceipt = await (await bucket.get(`${emptyPrefix}receipt.json`)).json();
  assert.equal(emptyReceipt.status, "verified_empty");
  assert.deepEqual(queued, []);
});

test("regression: resumeManualDiscoverPublish yields >= 05:00 UTC exclusively to scheduleDailyReading (zero duplicate discover_cycle or Stage-1 race)", async (t) => {
  const fixedDay = "2026-12-24";
  const at0445 = Date.parse(`${fixedDay}T04:45:00Z`);
  const at0500 = Date.parse(`${fixedDay}T05:00:00Z`);
  t.mock.timers.enable({ apis: ["Date"], now: new Date(at0500) });

  // Case A: Post-dispatch (`dispatched_discover_cycle`, `!publicationFinished`) at 05:00 UTC via real worker.scheduled
  {
    const { bucket, queued, env } = createFixture();
    const job = buildPublishJob("3060", { issued_at: isoSecond(new Date(at0445)) });
    const prefix = `discover/manual-publish/v1/${fixedDay}/${job.run_id}/`;
    await bucket.put("discover/manual-publish/v1/active.json", JSON.stringify(job));
    await bucket.put(`${prefix}request.json`, JSON.stringify(job));
    await bucket.put(
      `${prefix}receipt.json`,
      JSON.stringify({
        status: "dispatched_discover_cycle",
        day: fixedDay,
        run_id: job.run_id,
        dispatched_at: isoSecond(new Date(at0445)),
        catalog_item_count: 1,
        hops: 1,
      }),
    );
    // Today's catalog is already collected and classified, awaiting Stage 2-4 completion
    await bucket.put(`discover/daily-run/v1/${fixedDay}.json`, JSON.stringify({ run_date: fixedDay, item_count: 1 }));
    await bucket.put(
      DISCOVER_CATALOG_R2_KEY,
      JSON.stringify({
        version: 1,
        generated_at: isoSecond(new Date(at0445)),
        run_completed_at: isoSecond(new Date(at0445)),
        daily_run_date: fixedDay,
        source_count: 1,
        synced_sources: 1,
        failed_sources: [],
        item_count: 1,
        items: [
          {
            canonical_url: "https://observatory-press.example.org/articles/ready",
            title: "Ready Essay",
            summary: "Summary",
            source_name: "Observatory Press",
            source_domain: "observatory-press.example.org",
            source_slug: "observatory-press",
            content_kind: "article",
            jev_assessed: true,
            jev_assessed_at: isoSecond(new Date(at0445)),
          },
        ],
      }),
    );

    const fetchStub = t.mock.method(globalThis, "fetch", async () => new Response("offline", { status: 503 }));
    await worker.scheduled({ scheduledTime: at0500, cron: "*/15 * * * *" }, env, CONTEXT);
    fetchStub.mock.restore();

    const cycleMessages = queued.filter((m) => m.body?.kind === "discover_cycle" && m.body?.day === fixedDay);
    const manualPublishMessages = queued.filter((m) => m.body?.kind === "discover_manual_publish");
    assert.equal(cycleMessages.length, 1, "05:00 UTC tick must enqueue exactly ONE discover_cycle (solely from scheduleDailyReading)");
    assert.equal(manualPublishMessages.length, 0);
  }

  // Case B: Stage-1 still pending (`!receipt`) at 05:00 UTC + UTC-day mismatch guard
  {
    const { bucket, queued, env } = createFixture();
    const job = buildPublishJob("3061", { issued_at: isoSecond(new Date(at0445)) });
    const prefix = `discover/manual-publish/v1/${fixedDay}/${job.run_id}/`;
    await bucket.put("discover/manual-publish/v1/active.json", JSON.stringify(job));
    await bucket.put(`${prefix}request.json`, JSON.stringify(job));

    await resumeManualDiscoverPublish(env, new Date(at0500));
    assert.deepEqual(queued, [], "resumeManualDiscoverPublish must return early at >= 05:00 UTC");

    // Non-today `at` date before 05:00 must also fail closed
    await resumeManualDiscoverPublish(env, new Date("2026-12-25T00:15:00Z"));
    assert.deepEqual(queued, [], "resumeManualDiscoverPublish must return early when `at` UTC day !== today()");

    // Verify full worker.scheduled at 05:00 UTC never emits discover_manual_publish while scheduleDailyReading runs
    const site = "stage1-race.example.org";
    const feedUrl = `https://${site}/rss.xml`;
    const directoryRow = {
      domain: site,
      slug: "stage1-race",
      name: "Stage1 Race",
      feed_url: feedUrl,
      is_active: true,
      is_withdrawn: false,
      kind: "publisher",
      adapter: "rss",
    };
    t.mock.method(globalThis, "fetch", async (input, init = {}) => {
      const url = String(input.url || input);
      if (
        url.startsWith("https://backend.example/v1/discover/catalog/source-directory") ||
        url.startsWith("https://backend.example/v1/discover/catalog/source-states")
      ) {
        return Response.json({ sources: [directoryRow] });
      }
      if (url === "https://backend.example/v1/discover/catalog/upsert-batch") {
        const payload = JSON.parse(init.body);
        return Response.json({ ok: true, sync_key: payload.sync_key, items_upserted: payload.items?.length ?? 0, blocked_items: 0, skipped_items: 0 });
      }
      if (url === feedUrl) {
        const pubDate = new Date(at0500 - 3600_000).toUTCString();
        return new Response(
          `<?xml version="1.0"?><rss version="2.0"><channel><title>Stage1 Race</title><item><title>Morning Dispatch</title><link>https://${site}/articles/morning</link><description>Substantive essay.</description><pubDate>${pubDate}</pubDate></item></channel></rss>`,
          { status: 200, headers: { "content-type": "application/rss+xml" } },
        );
      }
      return new Response("not found", { status: 404 });
    });

    await worker.scheduled({ scheduledTime: at0500, cron: "*/15 * * * *" }, env, CONTEXT);
    assert.equal(queued.filter((m) => m.body?.kind === "discover_manual_publish").length, 0);
    assert.equal(queued.filter((m) => m.body?.kind === "discover_cycle").length, 1);
  }
});

test("regression: unreleased claims/collection lease (simulated mid-refresh isolate crash) backs off at 60s, outlasts 14m TTL, and completes without hitting max_hops_exceeded", async (t) => {
  const fixedDay = "2026-12-24";
  const startMs = Date.parse(`${fixedDay}T00:15:00Z`);
  t.mock.timers.enable({ apis: ["Date"], now: new Date(startMs) });

  const { bucket, queued, env } = createFixture();
  const site = "crash-recovery.example.org";
  const feedUrl = `https://${site}/rss.xml`;
  const directoryRow = {
    domain: site,
    slug: "crash-recovery",
    name: "Crash Recovery Press",
    feed_url: feedUrl,
    is_active: true,
    is_withdrawn: false,
    kind: "publisher",
    adapter: "rss",
  };

  t.mock.method(globalThis, "fetch", async (input, init = {}) => {
    const url = String(input.url || input);
    const jwks = jwksResponse(url);
    if (jwks) return jwks;
    if (
      url.startsWith("https://backend.example/v1/discover/catalog/source-directory") ||
      url.startsWith("https://backend.example/v1/discover/catalog/source-states")
    ) {
      return Response.json({ sources: [directoryRow] });
    }
    if (url === "https://backend.example/v1/discover/catalog/upsert-batch") {
      const payload = JSON.parse(init.body);
      return Response.json({ ok: true, sync_key: payload.sync_key, items_upserted: payload.items?.length ?? 0, blocked_items: 0, skipped_items: 0 });
    }
    if (url === feedUrl) {
      const pubDate = new Date(startMs - 1800_000).toUTCString();
      return new Response(
        `<?xml version="1.0"?><rss version="2.0"><channel><title>Crash Recovery</title><item><title>Recovered Essay</title><link>https://${site}/articles/recovered</link><description>Detailed report recovered after lease expiry.</description><pubDate>${pubDate}</pubDate></item></channel></rss>`,
        { status: 200, headers: { "content-type": "application/rss+xml" } },
      );
    }
    assert.fail(`unexpected fetch: ${url}`);
  });

  // Simulate a prior Worker isolate crashing right after acquiring `claims/collection` (unreleased 14m lease)
  await bucket.put(`discover/acquisition/v1/${fixedDay}/claims/collection`, "crashed-isolate-lease");

  const job = buildPublishJob("3070");
  let nextMessage = signProof(job);
  let contentionHops = 0;
  let outcome = "";

  for (let step = 0; step < 24; step += 1) {
    queued.length = 0;
    outcome = await runManualDiscoverPublish(env, nextMessage, CONTEXT);
    if (outcome !== "continuing") break;
    contentionHops += 1;
    const cont = queued.find((entry) => entry.body?.kind === "discover_manual_publish");
    assert.ok(cont, `expected continuation enqueue at step ${step}`);
    assert.equal(cont.delaySeconds, 60, "lease-contention backoff must be >= 60s so 24 hops outlast the 14m TTL");
    assert.equal("proof" in cont.body, false);
    nextMessage = cont.body;
    t.mock.timers.setTime(Date.now() + cont.delaySeconds * 1000);
  }

  assert.equal(outcome, "dispatched_discover_cycle", "must recover once 14m lease expires instead of terminating with max_hops_exceeded");
  assert.equal(contentionHops, 14, "expected 14 × 60s contention hops to clear the 840s lease TTL");
  assert.ok(queued.some((entry) => entry.body?.kind === "discover_cycle" && entry.body?.day === fixedDay));
  const receipt = await (
    await bucket.get(`discover/manual-publish/v1/${fixedDay}/${job.run_id}/receipt.json`)
  ).json();
  assert.equal(receipt.status, "dispatched_discover_cycle");
  assert.equal(receipt.catalog_item_count, 1);
  assert.equal(receipt.hops, 15);
});

test("regression: transient R2 failure in releaseClaim before collection_continuation_pending propagates for queue retry instead of stranding an unreleased lease", async (t) => {
  const fixedDay = "2026-12-24";
  const startMs = Date.parse(`${fixedDay}T00:20:00Z`);
  t.mock.timers.enable({ apis: ["Date"], now: new Date(startMs) });

  const { bucket, queued, env } = createFixture();
  const sourceCount = 140;
  const directoryRows = Array.from({ length: sourceCount }, (_, i) => ({
    domain: `relfail-${i}.example.org`,
    slug: `relfail-${i}`,
    name: `Release Fail Source ${i}`,
    feed_url: `https://relfail-${i}.example.org/rss.xml`,
    is_active: true,
    is_withdrawn: false,
    kind: "publisher",
    adapter: "rss",
  }));

  t.mock.method(globalThis, "fetch", async (input, init = {}) => {
    const url = String(input.url || input);
    const jwks = jwksResponse(url);
    if (jwks) return jwks;
    if (
      url.startsWith("https://backend.example/v1/discover/catalog/source-directory") ||
      url.startsWith("https://backend.example/v1/discover/catalog/source-states")
    ) {
      return Response.json({ sources: directoryRows });
    }
    if (url === "https://backend.example/v1/discover/catalog/upsert-batch") {
      const payload = JSON.parse(init.body);
      return Response.json({ ok: true, sync_key: payload.sync_key, items_upserted: payload.items?.length ?? 0, blocked_items: 0, skipped_items: 0 });
    }
    const match = /^https:\/\/relfail-(\d+)\.example\.org\/rss\.xml$/.exec(url);
    if (match) {
      const idx = Number(match[1]);
      const pubDate = new Date(startMs - 1800_000).toUTCString();
      return new Response(
        `<?xml version="1.0"?><rss version="2.0"><channel><title>Source ${idx}</title><item><title>Essay ${idx}</title><link>https://relfail-${idx}.example.org/articles/a-${idx}</link><description>Report ${idx}.</description><pubDate>${pubDate}</pubDate></item></channel></rss>`,
        { status: 200, headers: { "content-type": "application/rss+xml", etag: `"rf-${idx}"` } },
      );
    }
    assert.fail(`unexpected fetch: ${url}`);
  });

  // Inject transient R2 failure ONLY on the first release write to `claims/collection`;
  // `finally`'s best-effort attempt succeeds, while the strict release error STILL propagates to queue retry.
  const collectionLeaseKey = `discover/acquisition/v1/${fixedDay}/claims/collection`;
  const originalPut = bucket.put.bind(bucket);
  let injectedReleaseFailures = 0;
  bucket.put = async (key, raw, opts = {}) => {
    if (key === collectionLeaseKey && opts.customMetadata?.released === "true" && injectedReleaseFailures === 0) {
      injectedReleaseFailures += 1;
      throw new Error("r2_transient_release_error");
    }
    return originalPut(key, raw, opts);
  };

  const job = buildPublishJob("3071");
  const signed = signProof(job);
  const runPrefix = `discover/manual-publish/v1/${fixedDay}/${job.run_id}/`;

  let retriedDelay = null;
  let acked = false;
  await worker.queue(
    {
      queue: MANUAL_COLLECTION_QUEUE,
      messages: [
        {
          body: signed,
          attempts: 1,
          ack() {
            acked = true;
          },
          retry(opts) {
            retriedDelay = opts.delaySeconds;
          },
        },
      ],
    },
    env,
    CONTEXT,
  );

  assert.equal(injectedReleaseFailures, 1);
  assert.equal(acked, false, "transient releaseClaim error must NOT silently ack");
  assert.equal(retriedDelay, 45, "transient releaseClaim error must propagate so queue retries cleanly");
  assert.equal(queued.length, 0, "must NOT enqueue a premature 15s continuation when strict release fails");
  assert.equal(await bucket.get(`${runPrefix}progress.json`), null, "must NOT burn a continuation hop on release failure");
  assert.equal(
    (await bucket.get(collectionLeaseKey))?.customMetadata?.released,
    "true",
    "finally best-effort release recovers the lease once transient R2 blip clears",
  );

  // Queue retry (attempt 2, even without OIDC proof since request.json is persisted) finishes cleanly!
  let outcome = await runManualDiscoverPublish(env, job, CONTEXT);
  let hops = 1;
  while (outcome === "continuing" && hops < 10) {
    const nextCont = queued.find((entry) => entry.body?.kind === "discover_manual_publish");
    assert.ok(nextCont);
    queued.length = 0;
    hops += 1;
    outcome = await runManualDiscoverPublish(env, nextCont.body, CONTEXT);
  }
  assert.equal(outcome, "dispatched_discover_cycle");
  assert.ok(queued.some((entry) => entry.body?.kind === "discover_cycle" && entry.body?.day === fixedDay));
});

test("regression: watchdog tick at 00:15:00Z and duplicate at-least-once delivery never fork continuation chains during 14m lease wait, while genuinely dropped messages rescue after staleness grace", async (t) => {
  const fixedDay = "2026-12-24";
  const crashAt = Date.parse(`${fixedDay}T00:14:00Z`);
  const admitAt = Date.parse(`${fixedDay}T00:14:30Z`);
  const watchdogAt = Date.parse(`${fixedDay}T00:15:00Z`);
  const dupAt = Date.parse(`${fixedDay}T00:15:05Z`);
  t.mock.timers.enable({ apis: ["Date"], now: new Date(crashAt) });

  const { bucket, queued, env } = createFixture();
  const site = "no-fork-recovery.example.org";
  const feedUrl = `https://${site}/rss.xml`;
  const directoryRow = {
    domain: site,
    slug: "no-fork-recovery",
    name: "No Fork Press",
    feed_url: feedUrl,
    is_active: true,
    is_withdrawn: false,
    kind: "publisher",
    adapter: "rss",
  };

  t.mock.method(globalThis, "fetch", async (input, init = {}) => {
    const url = String(input.url || input);
    const jwks = jwksResponse(url);
    if (jwks) return jwks;
    if (
      url.startsWith("https://backend.example/v1/discover/catalog/source-directory") ||
      url.startsWith("https://backend.example/v1/discover/catalog/source-states")
    ) {
      return Response.json({ sources: [directoryRow] });
    }
    if (url === "https://backend.example/v1/discover/catalog/upsert-batch") {
      const payload = JSON.parse(init.body);
      return Response.json({ ok: true, sync_key: payload.sync_key, items_upserted: payload.items?.length ?? 0, blocked_items: 0, skipped_items: 0 });
    }
    if (url === feedUrl) {
      const pubDate = new Date(crashAt - 1800_000).toUTCString();
      return new Response(
        `<?xml version="1.0"?><rss version="2.0"><channel><title>No Fork Press</title><item><title>Single Chain Essay</title><link>https://${site}/articles/single-chain</link><description>Detailed report verifying single-chain recovery.</description><pubDate>${pubDate}</pubDate></item></channel></rss>`,
        { status: 200, headers: { "content-type": "application/rss+xml" } },
      );
    }
    assert.fail(`unexpected fetch: ${url}`);
  });

  // 1. Crashed isolate holds unreleased claims/collection at 00:14:00Z (expires at 00:28:00Z)
  await bucket.put(`discover/acquisition/v1/${fixedDay}/claims/collection`, "crashed-lease");

  // 2. Owner run admitted at 00:14:30Z -> hits contention -> hops=1, scheduled_for=00:15:30Z
  t.mock.timers.setTime(admitAt);
  const job = buildPublishJob("3080");
  const runPrefix = `discover/manual-publish/v1/${fixedDay}/${job.run_id}/`;

  // Priority-queue event loop ordered by dueAt to track real queueDepth
  const pending = [{ dueAt: admitAt, body: signProof(job) }];
  let maxQueueDepth = 1;
  let watchdogChecked = false;
  let duplicateInjected = false;
  let finalOutcome = "";

  const enqueueSent = (nowMs) => {
    while (queued.length) {
      const msg = queued.shift();
      if (msg.body?.kind === "discover_manual_publish") {
        pending.push({ dueAt: nowMs + (msg.delaySeconds ?? 0) * 1000, body: msg.body });
      }
    }
    maxQueueDepth = Math.max(maxQueueDepth, pending.length);
  };

  while (pending.length > 0) {
    pending.sort((a, b) => a.dueAt - b.dueAt);
    const next = pending.shift();
    t.mock.timers.setTime(next.dueAt);

    finalOutcome = await runManualDiscoverPublish(env, next.body, CONTEXT);
    enqueueSent(next.dueAt);

    if (!watchdogChecked && next.dueAt === admitAt) {
      watchdogChecked = true;
      const progressAfterHop1 = await (await bucket.get(`${runPrefix}progress.json`)).json();
      assert.equal(progressAfterHop1.hops, 1);
      assert.equal(progressAfterHop1.scheduled_for, "2026-12-24T00:15:30.000Z");

      // 3. Production */15 watchdog fires at 00:15:00Z while continuation is scheduled for 00:15:30Z
      t.mock.timers.setTime(watchdogAt);
      await resumeManualDiscoverPublish(env, new Date(watchdogAt));
      assert.equal(queued.length, 0, "watchdog must NOT enqueue while scheduled_for + 2m grace has not elapsed");

      // 4. Duplicate Cloudflare Queues at-least-once delivery arrives early at 00:15:05Z
      duplicateInjected = true;
      t.mock.timers.setTime(dupAt);
      const dupOutcome = await runManualDiscoverPublish(env, job, CONTEXT);
      assert.equal(dupOutcome, "continuing");
      assert.equal(queued.length, 0, "early duplicate delivery must be absorbed without enqueueing another continuation");
      const progressAfterDup = await (await bucket.get(`${runPrefix}progress.json`)).json();
      assert.equal(progressAfterDup.hops, 1, "early duplicate delivery must NOT burn a continuation hop");
    }

    if (finalOutcome !== "continuing") break;
  }

  assert.equal(watchdogChecked, true);
  assert.equal(duplicateInjected, true);
  assert.equal(maxQueueDepth, 1, "continuation chain must NEVER fork (maxQueueDepth <= 1)");
  assert.equal(finalOutcome, "dispatched_discover_cycle", "must recover at 00:28:00Z once 14m lease expires");
  const receipt = await (await bucket.get(`${runPrefix}receipt.json`)).json();
  assert.equal(receipt.status, "dispatched_discover_cycle");
  assert.equal(receipt.catalog_item_count, 1);
  assert.ok(receipt.hops <= 16, `expected <= 16 hops with zero forking, got ${receipt.hops}`);

  // 5. Separately verify genuine dropped-message rescue once scheduled_for + 2m staleness grace elapses
  const droppedAt = Date.parse(`${fixedDay}T01:00:00Z`);
  t.mock.timers.setTime(droppedAt);
  const droppedJob = buildPublishJob("3081", { issued_at: isoSecond(new Date(droppedAt)) });
  const droppedPrefix = `discover/manual-publish/v1/${fixedDay}/${droppedJob.run_id}/`;
  await bucket.put("discover/manual-publish/v1/active.json", JSON.stringify(droppedJob));
  await bucket.put(`${droppedPrefix}request.json`, JSON.stringify(droppedJob));
  await bucket.put(
    `${droppedPrefix}progress.json`,
    JSON.stringify({
      hops: 1,
      updated_at: isoSecond(new Date(droppedAt)),
      scheduled_for: new Date(droppedAt + 60_000).toISOString(),
    }),
  );

  // Inside 2-min staleness grace (01:02:59Z < 01:03:00Z) -> no rescue yet
  queued.length = 0;
  await resumeManualDiscoverPublish(env, new Date(droppedAt + 179_000));
  assert.equal(queued.length, 0);

  // Active stepLease also prevents duplicate rescue even past grace
  t.mock.timers.setTime(droppedAt + 200_000);
  await bucket.put(`${droppedPrefix}lease`, "in-flight-step");
  await resumeManualDiscoverPublish(env, new Date(droppedAt + 200_000));
  assert.equal(queued.length, 0, "active stepLease must block watchdog enqueue");

  // Once stepLease is released and scheduled_for + 2m has elapsed -> watchdog rescues dropped message!
  await bucket.put(`${droppedPrefix}lease`, "", { customMetadata: { released: "true" } });
  await resumeManualDiscoverPublish(env, new Date(droppedAt + 200_000));
  assert.deepEqual(queued.map((m) => m.body), [droppedJob]);
});

test("static & embedded producer guard: readerpod-manual-discover-publish.yml preserves exact owner/main/Backend-CI/queue/OIDC invariants", () => {
  const workflowPath = path.join(REPO_ROOT, ".github/workflows/readerpod-manual-discover-publish.yml");
  const raw = fs.readFileSync(workflowPath, "utf8");

  assert.match(raw, /^name:\s*ReaderPod on-demand Discover full pipeline$/m);
  assert.match(raw, /^on:\s*\n\s*workflow_dispatch:\s*\{\}$/m);
  assert.match(raw, /permissions:\s*\n\s*contents:\s*read\s*\n\s*actions:\s*read/);
  assert.match(raw, /group:\s*readerpod-manual-discover-publish\s*\n\s*cancel-in-progress:\s*false/);
  assert.match(raw, /timeout-minutes:\s*5/);
  assert.match(raw, /environment:\s*production/);
  assert.match(raw, /id-token:\s*write/);
  assert.match(raw, /github\.ref == 'refs\/heads\/main'/);
  assert.match(raw, /github\.repository_id == '1486452289'/);
  assert.match(raw, /github\.actor_id == github\.repository_owner_id/);
  assert.match(raw, /github\.actor == github\.triggering_actor/);
  assert.match(raw, /github\.run_attempt == 1/);
  assert.match(raw, /vars\.READERPOD_MANUAL_COLLECTION_ENABLED == 'true'/);
  assert.match(raw, /workflows\/backend-ci\.yml\/runs\?branch=main&head_sha=\$backend_sha&event=push&status=success/);
  assert.match(raw, /urn:readerpod:discover:manual-publish:/);
  assert.equal(raw.includes("urn:readerpod:discover:manual-collection:"), false, "must never request collection audience");
  assert.match(raw, /kind="discover_manual_publish"/);

  // Execute the exact embedded Python producer script against a closed synthetic transport
  const pyCheck = `
import ast, json, os, urllib.parse, urllib.request
from contextlib import redirect_stdout
from datetime import datetime, timedelta, timezone
from io import BytesIO, StringIO
from pathlib import Path
from textwrap import dedent
from types import SimpleNamespace
from unittest.mock import patch

workflow = Path(${JSON.stringify(workflowPath)}).read_text()
source = dedent(workflow.split("python3 - <<'PY'\\n")[1].rsplit("          PY", 1)[0])
tree = ast.parse(source)
account = "d8f6630c7869111a5139bc5ed4d24ace"
queue_id = "f" * 32
worker_ref = {"type": "worker", "script": "readerpod-edge-gateway"}
token = "synthetic-queue-token"
assertion = "YWJj.ZGVm.Z2hp"
id_url = "https://pipelines.actions.githubusercontent.com/fixture?api-version=2.0"
id_tok = "synthetic-id-token"
started = "2026-12-24T00:15:00Z"
metadata = dict(queue_id=queue_id, queue_name="readerpod-import-jobs",
                producers=[worker_ref], producers_total_count=1,
                consumers=[worker_ref], consumers_total_count=1)

class Reply(BytesIO):
    status = 200

def run_trial(changed=None, *, started_iso=started, now_iso="2026-12-24T00:15:05Z", account_id=account):
    emitted, calls, bodies = StringIO(), [], []
    def fake_open(req, timeout):
        assert timeout == 15
        if req.full_url.startswith(id_url + "&"):
            assert urllib.parse.parse_qs(urllib.parse.urlsplit(req.full_url).query) == {
                "api-version": ["2.0"],
                "audience": ["urn:readerpod:discover:manual-publish:" + started_iso],
            }
            calls.append("OIDC")
            return Reply(json.dumps({"value": assertion}).encode())
        method = req.get_method()
        calls.append(method)
        if method == "GET":
            return Reply(json.dumps({"success": True, "result": {**metadata, **(changed or {})}}).encode())
        payload = json.loads(req.data)
        assert payload["content_type"] == "json"
        assert set(payload["body"]) == {"kind", "run_id", "day", "actor_id", "workflow_run_id", "issued_at", "head_sha", "proof"}
        assert payload["body"]["kind"] == "discover_manual_publish"
        assert payload["body"]["day"] == started_iso[:10]
        assert payload["body"]["proof"] == assertion
        bodies.append(payload["body"])
        return Reply(b'{"success": true}')

    env = dict(
        CF_ACCOUNT_ID=account_id, CF_QUEUE_ID=queue_id, CF_QUEUE_TOKEN=token,
        GITHUB_ACTOR_ID="183887963", GITHUB_RUN_ID="3099", OP_STARTED=started_iso,
        ACTIONS_ID_TOKEN_REQUEST_URL=id_url, ACTIONS_ID_TOKEN_REQUEST_TOKEN=id_tok,
        GITHUB_REPOSITORY="alexj11324/readerPod", GITHUB_SHA="b" * 40,
    )
    with patch.dict(os.environ, env, clear=True), \\
         patch.object(urllib.request, "build_opener", return_value=SimpleNamespace(open=fake_open)), \\
         patch("datetime.datetime", wraps=datetime) as clock, \\
         redirect_stdout(emitted):
        clock.now.return_value = datetime.fromisoformat(now_iso.replace("Z", "+00:00"))
        try:
            exec(compile(tree, "workflow", "exec"), {})
            error = None
        except SystemExit as exc:
            error = str(exc)
    for secret in (token, assertion, id_tok):
        assert secret not in emitted.getvalue() and secret not in (error or "")
    return calls, error, bodies

calls, err, bodies = run_trial()
assert calls == ["GET", "OIDC", "POST"] and err is None and len(bodies) == 1
# Wrong queue name fails closed before OIDC/POST
calls, err, _ = run_trial({"queue_name": "wrong-queue"})
assert calls == ["GET"] and "no message was submitted" in err
# Wrong account fails closed before GET
calls, err, _ = run_trial(account_id="a" * 32)
assert calls == [] and "Approved queue/account binding is absent" in err
# Expired admission window fails closed cleanly
calls, err, _ = run_trial(now_iso="2026-12-24T00:35:00Z")
assert calls == [] and "Admission window closed" in err
# UTC midnight rollover inside the 15-min window fails closed cleanly
calls, err, _ = run_trial(started_iso="2026-12-24T23:59:55Z", now_iso="2026-12-25T00:00:05Z")
assert calls == [] and "UTC day rolled over" in err
print("OK")
`;
  const result = execFileSync("python3", ["-c", pyCheck], { encoding: "utf8" }).trim();
  assert.equal(result, "OK");
});
