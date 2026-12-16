import assert from "node:assert/strict";
import { test } from "node:test";
import worker, { setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";

const owner = "fixture.synthetic.owner", held = "fixture.synthetic.held";
const proof = "/v1/internal/accounts/product-session";
const asset = "a".repeat(64) + ".png";
const product = [
  ["GET","/v1/discover/feed"], ["GET","/v1/discover/sections/top_picks"],
  ["GET","/v1/discover/related?url=https%3A%2F%2Fexample.invalid%2Farticle"],
  ["POST","/v1/discovery/search"], ["POST","/v1/discover/signals"], ["POST","/v1/discover/reading-events"],
  ["GET","/v1/library"], ["GET","/v1/library/items"], ["POST","/v1/library/imports"],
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
  assert.equal((await send("GET","/privacy")).status,200);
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
