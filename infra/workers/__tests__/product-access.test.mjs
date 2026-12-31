import assert from "node:assert/strict";
import { test } from "node:test";
import worker, { setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";
import { artifactBinding } from "./marketing-artifact.mjs";

const owner = "fixture.synthetic.owner", held = "fixture.synthetic.held";
const proof = "/v1/internal/accounts/product-session";
const asset = "a".repeat(64) + ".png";
const product = [
  ["GET","/v1/discover/feed"], ["GET","/v1/discover/sections/top_picks"],
  ["GET","/v1/discover/related?url=https%3A%2F%2Fexample.invalid%2Farticle"],
  ["POST","/v1/discovery/search"], ["POST","/v1/discover/signals"], ["POST","/v1/discover/reading-events"],
  ["GET","/v1/library"], ["GET","/v1/library/items"], ["POST","/v1/library/imports"],
  ["GET","/v1/integrations/tokens"], ["POST","/v1/integrations/tokens"], ["DELETE","/v1/integrations/tokens/tok_1"],
  ["POST","/v1/translations/blocks"], ["POST","/v1/ai/coreader/ask"], ["POST","/v1/tts"],
  ["POST","/v1/stt/transcribe"], ["GET","/v1/reader-audio/audio/voices"],
  ["GET","/v1/reader-audio/audio/voices/en-US-AriaNeural/preview"],
  ["HEAD","/v1/reader-audio/audio/voices/en-US-AriaNeural/preview"],
  ["GET","/v1/authors/resolve"], ["POST","/v1/authors/batch"], ["HEAD","/v1/authors/avatar/"+asset],
  ["POST","/v1/authors/enrich"],
  ["GET","/v1/publishers/brand"], ["GET","/v1/publishers/asset/"+asset],
  ["POST","/v1/extract"], ["POST","/v1/feeds/fetch"], ["GET","/v1/sync/pull"],
];

test("product routes stop before all cache/provider/origin work; only a fresh paired existing-owner proof admits", async t => {
  const logs = [];
  const cache = [];
  const providers = [];
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async input => {
    providers.push(new URL(typeof input === "string" ? input : input.url).pathname);
    assert.fail("No provider egress in this fixture");
  };
  setClerkJwtVerifierForTests(async token => [owner,held].includes(token) ? {ok:true,sub:token} :
    {ok:false,reason:"token_expired"});
  let mode = "ordinary";
  let permit = null;
  setContainerFetchForTests(async request => {
    const path = new URL(request.url).pathname;
    logs.push(path);
    if (path === "/v1/health") return Response.json({status:"ok"});
    if (path === proof) {
      assert.equal(new URL(request.url).search,"");
      const auth = request.headers.get("Authorization");
      if (auth === "Bearer "+held) return new Response(null,{status:401});
      if (mode === "old") return new Response(null,{status:204,headers:{"Cache-Control":"private, no-store"}});
      if (mode === "redirect") return new Response(null,{status:307,headers:{Location:"https://provider.invalid/"}});
      if (mode === "error") throw new Error("private origin unavailable");
      if (mode === "wrong") return new Response(null,{status:204,headers:{
        "Cache-Control":"private, no-store","X-ReaderPod-Product-Admission":"readerpod-existing-owner-v1",
        "X-ReaderPod-Django-Artifact":"b".repeat(64),
      }});
      return existingOwnerReceipt(request, "Bearer "+owner);
    }
    assert.equal(path,permit);
    assert.equal(request.headers.get("Authorization"),"Bearer "+owner);
    return Response.json({items:[{title:"owner content"}]},{headers:{"Cache-Control":"public, max-age=300"}});
  });
  t.after(()=>{globalThis.fetch=originalFetch;setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);});
  const env = {
    EDGE_REQUIRE_AUTH: "false",
    INTERNAL_WORKER_SECRET:"synthetic-only-worker-key",
    CONTENT_BUCKET:{
      async get(key){cache.push(key);return {
        body:new Uint8Array([1,2,3]),httpMetadata:{contentType:"image/png"},
      };},
    },
  };
  function send(method,path,token,{headers={},bindings=env}={}) {
    const hasBody = method === "POST";
    const init = {method,headers:new Headers({...headers,...(token?{Authorization:"Bearer "+token}:{}),
      ...(hasBody?{"Content-Type":"application/json"}:{})}),...(hasBody?{body:"{}"}:{})};
    return worker.fetch(new Request("https://readerpod.invalid"+path,init),bindings,{waitUntil(){}});
  }
  for(const [method,path] of product) {
    const response = await send(method,path);
    assert.equal(response.status,401,method+" "+path);
    assert.equal(response.headers.get("Cache-Control"),"private, no-store");
    assert.equal(response.headers.get("Vary"),"Authorization");
  }
  assert.equal((await send("GET","/v1/discover/feed","fixture.synthetic.expired")).status,401);
  assert.equal((await send("GET","/v1/discover/feed",null,{headers:{
    "X-Worker-Secret":"synthetic-only-worker-key","X-ReaderPod-Api-User-Id":owner,
  }})).status,401);
  assert.equal((await send("POST","/v1/integrations/tokens",null,{headers:{
    "X-Worker-Secret":"synthetic-only-worker-key","X-ReaderPod-User-Id":owner,
  }})).status,401);
  assert.equal((await send("GET",proof,owner)).status,404);
  assert.deepEqual([logs,cache,providers],[[],[],[]]);

  assert.equal((await send("POST","/v1/tts",held)).status,401);
  for (const missing of ["old","redirect","error"]) {
    mode=missing;
    assert.equal((await send("GET","/v1/publishers/asset/"+asset,owner)).status,503);
  }
  assert.deepEqual(logs,Array(4).fill(proof));
  assert.deepEqual(cache,[]);
  mode="wrong";
  const pinned={...env,RELEASE_PAIR_MODE:"artifact-v1",RELEASE_EXPECTED_DJANGO_ARTIFACT:"a".repeat(64)};
  assert.equal((await send("GET","/v1/library/items",owner,{bindings:pinned})).status,503);
  const count=logs.length;
  assert.equal((await send("GET","/v1/library/items",owner,{bindings:{...env,RELEASE_PAIR_MODE:""}})).status,503);
  assert.equal(logs.length,count);

  mode="ordinary";
  const resource = await send("GET","/v1/publishers/asset/"+asset,owner);
  assert.equal(resource.status,200);
  assert.match(resource.headers.get("Cache-Control"),/^private, max-age=/);
  assert.equal(resource.headers.get("Vary"),"Authorization");
  assert.equal(cache.length,1);
  permit="/v1/library/items";
  const reply=await send("GET",permit,owner,{bindings:pinned,headers:{
    Cookie:"must-not-propagate-to-admission","X-ReaderPod-Product-Admission":"spoofed",
  }});
  assert.equal(reply.status,200);
  assert.deepEqual(await reply.json(),{items:[{title:"owner content"}]});
  assert.equal(reply.headers.get("Cache-Control"),"private, no-store");
  assert.equal(reply.headers.get("X-ReaderPod-Product-Admission"),null);
  assert.deepEqual(logs.slice(-2),[proof,permit]);

  assert.equal((await send("GET","/health")).status,200);
  assert.equal((await send("GET","/v1/health")).status,200);
  // Public marketing admission remains unauthenticated, provider-free, and
  // confined to the actual canonical public host and verified asset binding.
  const beforePublic = [logs.length, cache.length, providers.length];
  const privacy = bindings => worker.fetch(new Request("https://getreaderpod.app/privacy"), bindings, {waitUntil(){}});
  const publicPrivacy = await privacy({...env, MARKETING_ASSETS:artifactBinding});
  assert.equal(publicPrivacy.status,200);
  assert.equal(publicPrivacy.headers.get("X-ReaderPod-Site-Origin"),"marketing");
  assert.match(await publicPrivacy.text(),/Privacy Policy/);
  assert.equal((await send("GET","/privacy",null,{bindings:{...env,MARKETING_ASSETS:artifactBinding}})).status,404);
  assert.equal((await privacy(env)).status,503);
  const corrupt = {async fetch(){return new Response("<html>corrupt fixture</html>",{headers:{"Content-Type":"text/html"}});}};
  assert.equal((await privacy({...env,MARKETING_ASSETS:corrupt})).status,503);
  assert.deepEqual([logs.length,cache.length,providers.length],beforePublic);
  assert.notEqual((await send("GET","/v1/integrations/gmail/callback")).status,401);
  assert.equal((await send("GET","/v1/users/session/initialize")).status,401);
  assert.equal((await send("POST","/v1/email/send-template")).status,401);
  assert.equal((await send("POST","/v1/authors/enrich",null,{headers:{
    "X-Worker-Secret":"synthetic-only-worker-key",
  }})).status,400, "existing verified service reaches the scoped input validation without an account");
  assert.equal((await send("GET","/v1/discover/feed?force_sync=1",null,{headers:{
    "X-Worker-Secret":"synthetic-only-worker-key",
  }})).status,410);
});

test("an existing owner can hear a cold official voice preview through authorized Django", async t => {
  const authorization = "Bearer " + owner;
  const forwarded = [];
  setClerkJwtVerifierForTests(async token => ({ok:token === owner,sub:owner}));
  setContainerFetchForTests(async request => {
    if (new URL(request.url).pathname === proof) return existingOwnerReceipt(request,authorization);
    assert.equal(request.headers.get("Authorization"),authorization);
    assert.equal(new URL(request.url).pathname,"/v1/reader-audio/audio/synthesize");
    forwarded.push(await request.json());
    return new Response("ID3synthetic",{headers:{"Content-Type":"audio/mpeg"}});
  });
  t.after(()=>{setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);});
  const response = await worker.fetch(
    new Request("https://readerpod.invalid/v1/reader-audio/audio/voices/en-US-AriaNeural/preview",{
      headers:{Authorization:authorization},
    }), {}, {waitUntil(){}},
  );
  assert.equal(response.status,200);
  assert.equal(await response.text(),"ID3synthetic");
  assert.equal(response.headers.get("Cache-Control"),"private, no-store");
  assert.equal(forwarded.length,1);
  assert.equal(forwarded[0].voice_id,"en-US-AriaNeural");
});

test("POST /v1/feeds/directory/refresh authorizes X-Worker-Secret (200) and fails closed (401) for unauth, wrong secret, and user JWT", async t => {
  const secret = "synthetic-only-worker-key";
  const r2Store = new Map();
  const bucket = {
    async get(key) {
      if (!r2Store.has(key)) return null;
      const val = r2Store.get(key);
      return { key, uploaded: new Date(), async text() { return val; }, async json() { return JSON.parse(val); } };
    },
    async head(key) {
      return r2Store.has(key) ? { key, uploaded: new Date() } : null;
    },
    async put(key, val) {
      r2Store.set(key, typeof val === "string" ? val : String(val));
      return { key };
    },
    async delete(key) { r2Store.delete(key); },
    async list() { return { objects: [], truncated: false }; },
  };
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (input) => {
    const url = typeof input === "string" ? input : input.url;
    if (url.includes("hn.algolia.com")) {
      return Response.json({ hits: [{ title: "Live Engineering Essay", url: "https://example.org/essay", points: 250, num_comments: 42 }] });
    }
    return new Response("not found", { status: 404 });
  };
  setClerkJwtVerifierForTests(async token => token === owner ? { ok: true, sub: owner } : { ok: false, reason: "invalid" });
  setContainerFetchForTests(async request => {
    const pathname = new URL(request.url).pathname;
    if (pathname === proof) return existingOwnerReceipt(request, "Bearer " + owner);
    return Response.json({ items: [] });
  });
  t.after(() => {
    globalThis.fetch = originalFetch;
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
  });

  const env = {
    WORKER_SHARED_SECRET: secret,
    CONTENT_BUCKET: bucket,
  };
  const sendRefresh = (headers = {}, body = JSON.stringify({ mode: "fast_bootstrap", probe_batch_size: 0 })) =>
    worker.fetch(
      new Request("https://readerpod.invalid/v1/feeds/directory/refresh", {
        method: "POST",
        headers: { "Content-Type": "application/json", ...headers },
        body,
      }),
      env,
      { waitUntil() {} }
    );

  // 1. Unauthenticated fails closed with 401
  const unauth = await sendRefresh();
  assert.equal(unauth.status, 401);
  assert.equal(unauth.headers.get("Cache-Control"), "private, no-store");
  assert.equal(unauth.headers.get("Vary"), "Authorization");

  // 2. Wrong X-Worker-Secret fails closed with 401
  const wrongSecret = await sendRefresh({ "X-Worker-Secret": "wrong-secret" });
  assert.equal(wrongSecret.status, 401);

  // 3. Regular user Bearer JWT (without valid X-Worker-Secret) fails closed with 401
  const userJwt = await sendRefresh({ Authorization: "Bearer " + owner });
  assert.equal(userJwt.status, 401);

  // 4. Valid X-Worker-Secret bypasses user session gate and reaches handleFeedDirectoryRefreshPost -> 200
  const validOperator = await sendRefresh({ "X-Worker-Secret": secret });
  assert.equal(validOperator.status, 200);
  const payload = await validOperator.json();
  assert.equal(payload.ok, true);
  assert.equal(payload.mode, "fast_bootstrap");
  assert.equal(validOperator.headers.get("Cache-Control"), "private, no-store");
  assert.equal(validOperator.headers.get("Vary"), "Authorization");
});

test("GET /v1/feeds/directory preserves private max-age=300 SWR=3600 cache headers and interactive GET container calls enforce bounded timeout", async t => {
  const authorization = "Bearer " + owner;
  const freshDirectorySnapshot = {
    schema_version: 2,
    generated_at: new Date().toISOString(),
    sync_mode: "full",
    item_count: 1,
    writer_count: 0,
    items: [
      {
        id: "live-eng-1",
        title: "Systems Engineering Blog",
        subtitle: "Deep systems essays",
        feed_url: "https://systems.example.org/feed.xml",
        fallback_feed_url: null,
        site_url: "https://systems.example.org",
        site_domain: "systems.example.org",
        language: "en",
        categories: ["popular", "engineering"],
        source_kind: "feed",
        transport: "direct_rss",
        featured_rank: 1,
        rank: 1,
        authority_score: 95.0,
        subscriber_count: 10,
        origin_source: "hn_algolia",
        source_badge: "HN Top",
        provenance_sources: ["hn_algolia"],
        recent_posts_7d: 3,
        last_published_at: new Date().toISOString(),
        verified_at: new Date().toISOString(),
      },
    ],
    writers: [],
    starter_packs_by_lang: {},
  };
  const r2Store = new Map([
    ["feeds/directory-live/v2.json", JSON.stringify(freshDirectorySnapshot)],
  ]);
  const bucket = {
    async get(key) {
      if (!r2Store.has(key)) return null;
      const val = r2Store.get(key);
      return { key, uploaded: new Date(), async text() { return val; }, async json() { return JSON.parse(val); } };
    },
    async head(key) { return r2Store.has(key) ? { key, uploaded: new Date() } : null; },
    async put(key, val) { r2Store.set(key, typeof val === "string" ? val : String(val)); return { key }; },
    async delete(key) { r2Store.delete(key); },
    async list() { return { objects: [], truncated: false }; },
  };
  let seenInteractiveGetSignal = null;
  let simulateTimeout = false;
  setClerkJwtVerifierForTests(async token => ({ ok: token === owner, sub: owner }));
  setContainerFetchForTests(async request => {
    const pathname = new URL(request.url).pathname;
    if (pathname === proof) return existingOwnerReceipt(request, authorization);
    if (pathname === "/v1/library/items") {
      seenInteractiveGetSignal = request.signal;
      if (simulateTimeout) {
        throw new DOMException("The operation timed out.", "TimeoutError");
      }
      return Response.json({ items: [] });
    }
    return Response.json({ ok: true });
  });
  t.after(() => {
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
  });

  // 1. Authenticated GET /v1/feeds/directory preserves private max-age=300 + stale-while-revalidate=3600 + Vary: Authorization
  const dirResp = await worker.fetch(
    new Request("https://readerpod.invalid/v1/feeds/directory?langs=en", {
      headers: { Authorization: authorization },
    }),
    { CONTENT_BUCKET: bucket },
    { waitUntil() {} }
  );
  assert.equal(dirResp.status, 200);
  assert.equal(dirResp.headers.get("Cache-Control"), "private, max-age=300, stale-while-revalidate=3600");
  assert.equal(dirResp.headers.get("Vary"), "Authorization");
  const dirBody = await dirResp.json();
  assert.equal(dirBody.items.length, 1);
  assert.equal(dirBody.items[0].source_badge, null, "Public directory responses must strip internal source_badge labels");
  assert.equal(dirBody.items[0].recent_posts_7d, 3, "Public directory responses must preserve recent_posts_7d");

  // Unauthenticated GET /v1/feeds/directory still fails closed with 401 + private, no-store
  const unauthDir = await worker.fetch(
    new Request("https://readerpod.invalid/v1/feeds/directory?langs=en"),
    { CONTENT_BUCKET: bucket },
    { waitUntil() {} }
  );
  assert.equal(unauthDir.status, 401);
  assert.equal(unauthDir.headers.get("Cache-Control"), "private, no-store");

  // 2. Interactive GET /v1/library/items receives bounded AbortSignal and maps TimeoutError cleanly to 504
  const okItems = await worker.fetch(
    new Request("https://readerpod.invalid/v1/library/items", {
      headers: { Authorization: authorization },
    }),
    {},
    { waitUntil() {} }
  );
  assert.equal(okItems.status, 200);
  assert.ok(seenInteractiveGetSignal instanceof AbortSignal, "Interactive GET container fetch must carry a timeout AbortSignal");

  simulateTimeout = true;
  const timedOutItems = await worker.fetch(
    new Request("https://readerpod.invalid/v1/library/items", {
      headers: { Authorization: authorization },
    }),
    {},
    { waitUntil() {} }
  );
  assert.equal(timedOutItems.status, 504);
  assert.equal(timedOutItems.headers.get("Cache-Control"), "private, no-store");
  assert.equal((await timedOutItems.json()).error_code, "upstream_timeout");
});
