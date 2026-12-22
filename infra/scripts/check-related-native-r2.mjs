// Same installed Miniflare/esbuild and compatibility surface as check-reading-catalog-r2.
// Invoke separately in approved isolated Linux: node infra/scripts/check-related-native-r2.mjs /path/to/pinned-wrangler/package.json
import assert from "node:assert/strict";
import { readFileSync, realpathSync } from "node:fs";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const tools = createRequire(realpathSync(process.argv[2]));
const { Miniflare, convertV4MiniflareOptions } = tools("miniflare");
const { build } = tools("esbuild");
const config = JSON.parse(readFileSync(new URL("../wrangler.jsonc", import.meta.url), "utf8"));
const source = `
import { handleDiscoverRelated } from "./workers/discover.ts";
import { PUBLISHED_READING_KEY, READING_PREFIX, READING_TTL, readingDigest, readingKey } from "./workers/public-reading.ts";

export default { async fetch(request, { LOCAL }) {
  const mode = new URL(request.url).pathname.slice(1);
  if (!["legacy", "bounded", "withdraw", "expired", "unknown"].includes(mode)) return new Response(null, {status:400});
  const start = new Date();
  const artifact = Array.from({length:30}, (_, i) => {
    const domain = "journal-" + i + ".example.org";
    const title = "A distinct independently verified synthetic technical article " + i;
    return { id: crypto.randomUUID(), catalog_source_id: crypto.randomUUID(), canonical_url: "https://" + domain + "/articles/synthetic",
      content_kind:"article", source_domain:domain, source_name:domain, source_slug:"journal-" + i, title,
      summary:"", topics:["ai"], published_at:start.toISOString(), discovered_at:start.toISOString(),
      reading_time_minutes:8, word_count:1000, quality_weight:0.9, jev_assessed:true, jev_assessed_at:start.toISOString(),
      jev_triage_action:"pass", jev_content_format:"standalone_essay_or_report", jev_evidence_level:"metadata_only" };
  });
  for (const row of artifact) {
    const evidence = {content_kind:"article", domain:row.source_domain, evidence_level:"metadata_only", source:row.source_name, title:row.title};
    const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(JSON.stringify(evidence)));
    row.jev_evidence_hash = Array.from(new Uint8Array(hash), b => b.toString(16).padStart(2, "0")).join("");
  }
  const publishedItems = mode === "withdraw" ? artifact.slice(1) : artifact;
  await LOCAL.put(PUBLISHED_READING_KEY, JSON.stringify({version:1, automated:true, generated_at:start.toISOString(),
    daily_run_date:start.toISOString().slice(0,10), item_count:publishedItems.length, items:publishedItems,
    ...(mode === "withdraw" ? {withdrawn_article_digests:[readingDigest(artifact[0].canonical_url)]} : {})}));
  const first = await LOCAL.put(readingKey(artifact[0].canonical_url), "native fixture body proof");
  await new Promise(resolve => setTimeout(resolve, 25));
  const rest = await Promise.all(artifact.slice(1).map(row => LOCAL.put(readingKey(row.canonical_url), "native fixture body proof")));
  if (mode === "expired" && rest.some(upload => upload.uploaded.getTime() <= first.uploaded.getTime()+2)) {
    throw new Error("fixture_native_clock_no_separation");
  }

  const allHeads = [], counters = {lists:0, headInFlight:0, peak:0, rights:0, checked:0};
  const counted = {
    async get(key, ...restArgs) {
      if (mode === "unknown" && key === PUBLISHED_READING_KEY) {
        throw new Error("fixture_publication_outage");
      }
      return LOCAL.get(key, ...restArgs);
    },
    async list(options) {
      if (options?.prefix === READING_PREFIX) counters.lists++;
      return LOCAL.list(options);
    },
    async head(key) {
      if (!key.startsWith(READING_PREFIX)) throw new Error("fixture_non_proof_head");
      allHeads.push(key);
      counters.peak = Math.max(counters.peak, ++counters.headInFlight);
      try { return await LOCAL.head(key); } finally { counters.headInFlight--; }
    }
  };
  const selected = artifact.slice(0,20);
  const previousFetch = globalThis.fetch;
  const previousNow = Date.now;
  const latestUpload = Math.max(first.uploaded.getTime(), ...rest.map(upload => upload.uploaded.getTime()));
  const clock = mode === "expired" ? latestUpload + READING_TTL + 1000 : previousNow();
  Date.now = () => clock;
  globalThis.fetch = async () => {
    counters.rights++;
    throw new Error("fixture_no_external_fetch");
  };
  try {
    const reply = await handleDiscoverRelated(new Request("https://synthetic.invalid/v1/discover/related?topics=ai&limit=20",
      {headers:{Authorization:"Bearer synthetic-linked-scope"}}), {
      DISCOVER_AUTOMATIC_READING:"true", DISCOVER_PUBLIC_READING:"true", CONTENT_BUCKET:counted,
      BACKEND_ORIGIN:"https://catalog.fixture.invalid", WORKER_SHARED_SECRET:"synthetic-local"
    }, undefined, {
      // Legacy mode still receives a completed private projection, but does not
      // independently establish the verified actor. It is comparison-only.
      verifiedId: mode === "legacy" ? undefined : "synthetic-owner",
      backend:Promise.resolve(Response.json({cards:selected}, {headers:{"X-ReaderPod-Discover-Policy":"completed-v3"}}))
    });
    const body = await reply.json();
    const indexes = (body.cards ?? []).map(card => artifact.findIndex(item => item.canonical_url === card.canonical_url));
    const expectedKeys = new Set(selected.map(row => readingKey(row.canonical_url)));
    return Response.json({status:reply.status, indexes, lists:counters.lists, heads:allHeads.length, peak:counters.peak,
      onlyOffered:allHeads.every(k => expectedKeys.has(k)) && new Set(allHeads).size === allHeads.length,
      rights:counters.rights, checked:counters.checked});
  } finally {
    globalThis.fetch = previousFetch;
    Date.now = previousNow;
  }
}};`;
const { outputFiles } = await build({
  stdin: { contents: source, resolveDir: fileURLToPath(new URL("../", import.meta.url)) },
  bundle: true, write: false, format: "esm", target: "es2022", conditions: ["workerd", "worker", "browser"],
  external: ["cloudflare:*", "node:async_hooks"], loader: { ".wasm": "binary" },
});
const mf = new Miniflare(convertV4MiniflareOptions({
  cf: false, host: "127.0.0.1", port: 0, modules: true, script: outputFiles[0].text,
  compatibilityDate: config.compatibility_date, compatibilityFlags: config.compatibility_flags,
  r2Buckets: ["LOCAL"], outboundService() { throw Error("offline_fixture"); },
}));
try {
  const probe = async mode => {
    const res = await mf.dispatchFetch("http://127.0.0.1/" + mode);
    assert.equal(res.status, 200, mode);
    return res.json();
  };
  // First-publication immutability: foreground Related reads admission directly from the
  // official R2 publication artifact with zero body LIST/HEAD scans and zero foreground
  // reading-candidates RPCs; published articles survive past the former 48h READING_TTL,
  // explicit admin R2 withdrawn_article_digests still removes withdrawn articles from stale
  // overlays, and an R2 publication read outage fails closed with HTTP 503.
  const expected = Array.from({length:20}, (_,i)=>i);
  const legacy = await probe("legacy");
  assert.equal(legacy.status, 200, "legacy");
  assert.deepEqual(legacy.indexes, expected, "legacy");
  assert.equal(legacy.heads, 0, "legacy");
  assert.equal(legacy.peak, 0, "legacy");
  assert.equal(legacy.lists, 0, "legacy");
  assert.equal(legacy.rights, 0, "legacy");
  assert.equal(legacy.checked, 0, "legacy");
  for (const mode of ["bounded", "withdraw", "expired", "unknown"]) {
    const x = await probe(mode);
    assert.equal(x.status, mode === "unknown" ? 503 : 200, mode);
    assert.deepEqual(
      x.indexes,
      mode === "unknown" ? [] : mode === "withdraw" ? expected.slice(1) : mode === "bounded" ? legacy.indexes : expected,
      mode,
    );
    assert.equal(x.heads, 0, mode);
    assert.equal(x.peak, 0, mode);
    assert.equal(x.lists, 0, mode);
    assert.equal(x.rights, 0, mode);
    assert.equal(x.checked, 0, mode);
  }
  console.log("Native R2 Related parity, zero body scans/RPCs, former-expiry survival, R2 withdrawal and fail-closed outage verified");
} finally {
  await mf.dispose();
}
