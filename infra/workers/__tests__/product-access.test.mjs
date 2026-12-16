import {test} from "node:test";
import assert from "node:assert/strict";
import worker,{setClerkJwtVerifierForTests,setContainerFetchForTests} from "../index.ts";
import {requiresReaderPodProductUser} from "../product-access.ts";
import {PUBLISHED_READING_KEY,readingDigest,readingKey} from "../public-reading.ts";
import {directOwnerReply,mountDirectHome} from "./fixtures/direct-home.mjs";

const origin="https://readerpod.fixture.invalid";
const ctx={waitUntil(){}};
const auth={Authorization:"Bearer clerk-fixture-valid-owner"};
const secret="isolated-worker-fixture";
const cases=[
 ["GET","/v1/discover/feed"],["GET","/v1/discover/sections/top_picks"],
 ["GET","/v1/discover/related?title=fixture"],["POST","/v1/discovery/search"],
 ["GET","/v1/library"],["GET","/v1/library/items"],["POST","/v1/library/imports"],["POST","/v1/extract"],
 ["POST","/v1/discover/reading-events"],["POST","/v1/discover/signals"],["POST","/v1/feeds/fetch"],
 ["GET","/v1/reader-audio/audio/voices"],["POST","/v1/reader-audio/audio/transcribe"],
 ["POST","/v1/reader-audio/audio/synthesize"],["POST","/v1/tts"],
 ["POST","/v1/translations/blocks"],["POST","/v1/translations/blocks/stream"],
 ["POST","/v1/co-reader/co-reader/ask"],["GET","/v1/authors/resolve"],
 ["GET","/v1/authors/avatar/object.png"],["GET","/v1/publishers/asset/object.png"],
 ["GET","/v1/publishers/brand"],["POST","/v1/integrations/gmail/connect"],
 ["GET","/v1/integrations/forwarding/inbox?token=fixture"],["GET","/v1/integrations/gmail/callback"],["GET","/v1/sync/snapshot"],["POST","/v1/sync/portability/exports"],
];
function request(method,path,headers={}){
 return new Request(origin+path,{method,headers,body:method==="POST"?"{}":undefined});
}
const linkedArtifact="d".repeat(64);
const linkedPath="/v1/internal/users/session/initialize-v1";
function pairedLinkedEnv(env){
 return {...env,RELEASE_PAIR_MODE:"artifact-v1",RELEASE_EXPECTED_DJANGO_ARTIFACT:linkedArtifact};
}
function artifactReceipt(resp){
 const headers=new Headers(resp.headers);
 headers.set("X-ReaderPod-Django-Artifact",linkedArtifact);
 return new Response(resp.body,{status:resp.status,headers});
}
async function linkedOwnerReceipt(req,subject){
 assert.equal(req.method,"POST");
 assert.equal(req.headers.get("X-ReaderPod-Api-User-Id"),subject);
 assert.equal(req.headers.get("X-ReaderPod-Expected-Django-Artifact"),linkedArtifact);
 assert.equal(await req.text(),"{}");
 return artifactReceipt(Response.json({policy:"readerpod-account-v1",ready:true},{
   headers:{"Cache-Control":"private, no-store"},
 }));
}

test("#307 missing, malformed and invalid credentials stop each product boundary before features",async t=>{
 let read=0,write=0,backend=0,provider=0,enqueue=0,network=0;
 const env={WORKER_SHARED_SECRET:secret,EDGE_REQUIRE_AUTH:"false",CONTENT_BUCKET:{
   async get(){read++;},async head(){read++;},async list(){read++;},async put(){write++;},
 },AI:{async run(){provider++;}},IMPORT_QUEUE:{async send(){enqueue++;}}};
 setClerkJwtVerifierForTests(async()=>({ok:false,reason:"invalid"}));
 setContainerFetchForTests(async()=>{backend++;return Response.json({});});
 t.mock.method(globalThis,"fetch",async()=>{network++;throw Error("No network");});
 t.after(()=>{setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);});
 for(const [method,path] of cases) for(const headers of [
   {},{Authorization:"garbage"},{Authorization:"Bearer clerk-fixture-invalid"},
   {"X-ReaderPod-Api-User-Id":"forged","X-Worker-Secret":secret},
 ]) {
   const res=await worker.fetch(request(method,path,headers),env,ctx);
   assert.equal(res.status,401,method+" "+path);
   assert.deepEqual(await res.json(),{code:"sign_in_required"});
   assert.equal(res.headers.get("Cache-Control"),"private, no-store");
   assert.equal(res.headers.get("Vary"),"Authorization");
   assert.equal(res.headers.get("WWW-Authenticate"),"Bearer");
 }
 assert.deepEqual([read,write,backend,provider,enqueue,network],[0,0,0,0,0,0]);
 const health=await worker.fetch(request("GET","/health"),env,ctx);
 assert.equal(health.status,200);
 assert.equal((await health.json()).status,"ok");
});

test("#307 verified Clerk reaches exactly one signed owner window; sparse results and anonymous requests fail distinctly",async t=>{
 const when=new Date(),stamp=when.toISOString();
 const row={source_domain:"source.fixture.invalid",source_slug:"fixture",source_name:"Fixture Journal",
   title:"A verified synthetic archive essay",summary:"Long documentary archive over the centuries.",
   canonical_url:"https://source.fixture.invalid/articles/archive",topics:["history"],reading_time_minutes:14,
   published_at:"2022-01-01T00:00:00Z",discovered_at:stamp,quality_weight:.9,jev_assessed:true,jev_assessed_at:stamp,
   jev_triage_action:"pass",jev_content_format:"standalone_essay_or_report",content_kind:"article"};
 const store=new Map();let reads=0,projections=0,authChecks=0,linked=0;
 const bucket={
   async put(key,raw){store.set(key,raw);},
   async get(key){reads++;const raw=store.get(key);return raw?{json:async()=>JSON.parse(raw)}:null;},
   async list(){assert.fail("no proof namespace LIST");},
 };
 const direct=await mountDirectHome(bucket,{version:1,generated_at:stamp,items:[row],synced_sources:1});
 assert(store.has(PUBLISHED_READING_KEY));assert.equal(typeof readingKey(row.canonical_url),"string");
 setClerkJwtVerifierForTests(async token=>{authChecks++;return token==="clerk-fixture-valid-owner"
   ?{ok:true,sub:"owner-real-fixture"}:{ok:false,reason:"invalid"};});
 setContainerFetchForTests(async req=>{
   if(new URL(req.url).pathname===linkedPath){
     linked++;
     return linkedOwnerReceipt(req,"owner-real-fixture");
   }
   projections++;
   assert.equal(req.headers.get("X-ReaderPod-Api-User-Id"),"owner-real-fixture");
   assert.equal(req.headers.get("X-Worker-Secret"),"fixture-only");
   assert.equal(req.headers.get("X-ReaderPod-Discover-Read-History-V1"),null);
   return artifactReceipt(directOwnerReply(req));
 });
 t.after(()=>{setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);});
 t.mock.method(globalThis,"fetch",direct.grant.verify);
 const r=await worker.fetch(request("GET","/v1/discover/feed",{
   ...auth,"X-ReaderPod-Discover-Read-History-V1":"0","X-ReaderPod-Api-User-Id":"forged",
 }),pairedLinkedEnv(direct.env),ctx);
 assert.equal(r.status,409);assert.equal(r.headers.get("Cache-Control"),"private, no-store");
 const b=await r.json();assert.equal(b.code,"discover_insufficient_diversity");
 assert.equal(b.sections,undefined);
 assert.equal(authChecks,1,"one verified identity before serving");
 assert.equal(projections,1);
 assert.equal(linked,1);
 const before=reads;
 assert.equal((await worker.fetch(request("GET","/v1/discover/feed"),direct.env,ctx)).status,401);
 assert.equal(reads,before);assert.equal(projections,1);
});

test("#307 exact public health and authority-bearing callback methods only",async t=>{
 const calls=[];
 setContainerFetchForTests(async req=>{
   calls.push([req.method,new URL(req.url).pathname]);
   assert.equal(req.headers.get("X-ReaderPod-Api-User-Id"),null);
   return new Response(null,{status:401});
 });
 t.after(()=>setContainerFetchForTests(null));
 const env={WORKER_SHARED_SECRET:secret};
 for(const path of ["/v1/sync/billing/webhooks/revenuecat","/v1/extended/internal/newsletters/inbound"]){
   assert(requiresReaderPodProductUser("GET",path));
   assert.equal((await worker.fetch(request("POST",path),env,ctx)).status,401);
   assert.equal((await worker.fetch(request("GET",path),env,ctx)).status,401);
 }
 assert.deepEqual(calls,[
   ["POST","/v1/sync/billing/webhooks/revenuecat"],
   ["POST","/v1/extended/internal/newsletters/inbound"],
 ]);
 assert(!requiresReaderPodProductUser("GET","/support"));
 assert(!requiresReaderPodProductUser("GET","/privacy"));
 assert(!requiresReaderPodProductUser("GET","/v1/health"));
 assert(requiresReaderPodProductUser("GET","/v1/integrations/gmail/callback/anything"));
});

test("#307 Gmail connect and exchange are honestly unavailable even for signed-in readers",async t=>{
  setClerkJwtVerifierForTests(async()=>({ok:true,sub:"owner-gmail-fixture"}));
  t.after(()=>setClerkJwtVerifierForTests(null));
  t.mock.method(globalThis,"fetch",async()=>assert.fail("no credential exchange or Gmail provider"));
  for (const [method,path] of [
    ["GET","connect"],["GET","callback"],["POST","senders"],["POST","sync"],
  ]) {
    const res=await worker.fetch(request(method,"/v1/integrations/gmail/"+path,auth),{},ctx);
    assert.equal(res.status,503);
    assert.deepEqual(await res.json(),{code:"gmail_connection_unavailable"});
  }
});

test("#307 a signed session cannot substitute for forwarding alias ownership", async t => {
  setClerkJwtVerifierForTests(async (token) => ({ok:true, sub: token.endsWith("-two") ? "fixture-two" : "fixture-one"}));
  t.after(() => setClerkJwtVerifierForTests(null));
  const env = {CONTENT_BUCKET:{
    async list(){assert.fail("unverified alias must not list storage");},
    async get(){assert.fail("unverified alias must not read storage");},
  }};
  for (const suffix of ["-one", "-two"]) {
    const res = await worker.fetch(request("GET", "/v1/integrations/forwarding/inbox?token=fixture-unbound",
      {Authorization:"Bearer clerk-fixture"+suffix}),env,ctx);
    assert.equal(res.status,503);
    assert.deepEqual(await res.json(),{code:"forwarding_inbox_unavailable"});
    assert.match(res.headers.get("Cache-Control"), /private, no-store/i);
  }
});

test("#294/#299/#307 complete signed Home selects from exact qualified owners only", async t => {
  const stamp = new Date().toISOString();
  const rows = Array.from({length:42}, (_, i) => {
    const domain = "journal-"+i+".example.org";
    return {source_domain:domain,source_slug:"journal-"+i,source_name:"Journal "+i,
      title:"Qualified historical synthetic article "+i,summary:"Independent archival report "+i,
      canonical_url:"https://"+domain+"/articles/archive",topics:["history"],reading_time_minutes:14,
      published_at:"2022-01-01T00:00:00Z",discovered_at:stamp,quality_weight:.9,jev_assessed:true,
      jev_assessed_at:stamp,jev_triage_action:"pass",jev_content_format:"standalone_essay_or_report",content_kind:"article"};
  });
  const store=new Map();
  const bucket={async put(k,v){store.set(k,v);},async get(k){const raw=store.get(k);return raw?{json:async()=>JSON.parse(raw)}:null;},async list(){assert.fail("no proof LIST");}};
  const direct=await mountDirectHome(bucket,{version:1,generated_at:stamp,items:rows,synced_sources:42});
  setClerkJwtVerifierForTests(async()=>({ok:true,sub:"fixture-exact-owner"}));
  let ownerReads=0, limits=0, linked=0;
  setContainerFetchForTests(async req => {
    if(new URL(req.url).pathname===linkedPath){
      linked++;
      return linkedOwnerReceipt(req,"fixture-exact-owner");
    }
    if (new URL(req.url).pathname==="/v1/discover/catalog/viewport-history") {
      limits++;
      const raw=await req.text(), body=JSON.parse(raw);
      assert.equal(body.subject,"fixture-exact-owner");
      assert.match(req.headers.get("X-ReaderPod-Discover-Exposure-Proof"),/^[a-f0-9]{64}$/);
      const selected=Array.from({length:body.cards.length},(_,i)=>i);
      const tail=selected.slice(-19).map(i=>readingDigest("discover-publisher:"+body.cards[i].publisher).slice(0,32));
      return artifactReceipt(Response.json({protocol:body.protocol,window:readingDigest(raw),selected,tail},
        {headers:{"Cache-Control":"private, no-store"}}));
    }
    ownerReads++;
    const keys=req.headers.get("X-ReaderPod-Discover-Window").split(",");
    assert.equal(req.headers.get("X-ReaderPod-Api-User-Id"),"fixture-exact-owner");
    assert.equal(keys.length,42);
    return artifactReceipt(directOwnerReply(req,{meaningful:"0"}));
  });
  t.after(()=>{setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);});
  t.mock.method(globalThis,"fetch",direct.grant.verify);
  const res=await worker.fetch(request("GET","/v1/discover/feed?limit_per_section=20",auth),pairedLinkedEnv(direct.env),ctx);
  assert.equal(res.status,200);
  assert.match(res.headers.get("Cache-Control"), /private, no-store/i);
  const data=await res.json();
  assert.equal(data.home_history_policy,"meaningful-v1");
  assert.ok(data.item_count>=20 && data.item_count<=41);
  assert.equal(new Set(data.sections.flatMap(rail=>rail.cards.map(card=>card.canonical_url))).size,data.item_count);
  assert.equal(ownerReads,1);
  assert.equal(linked,1);
  assert.equal(limits,1);
});

test("#307 personal API tokens can only read their own documented Library list", async t => {
  const token = "rp_live_synthetic_scope_control";
  const hash = readingDigest(token);
  const owner = "scope-owner-fixture";
  let scopes = ["write"], projected = 0;
  const env = {WORKER_SHARED_SECRET:secret,CONTENT_BUCKET:{
    async get(key) {
      if (key === "integrations/token-index/"+hash+".json") {
        return {json:async()=>({user_id:owner,token_id:"fixture-id",scopes})};
      }
      if (key === "integrations/tokens/"+owner+".json") {
        return {json:async()=>({tokens:[{id:"fixture-id",token_hash:hash,scopes,revoked_at:null}]})};
      }
      assert.fail("not a token registry read: "+key);
    },
    async head(){assert.fail("no content read");},
    async list(){assert.fail("no content list");},
  }};
  setContainerFetchForTests(async req=>{
    projected++;
    assert.equal(new URL(req.url).pathname,"/v1/library/items");
    assert.equal(req.headers.get("X-ReaderPod-Api-User-Id"),owner);
    assert.equal(req.headers.get("X-Worker-Secret"),secret);
    return Response.json({items:[]});
  });
  t.after(()=>setContainerFetchForTests(null));
  const headers={Authorization:"Bearer "+token,"X-ReaderPod-Api-User-Id":"forged-other-owner"};
  for(const path of ["/v1/library","/v1/library/items"]) {
    const res=await worker.fetch(request("GET",path,headers),env,ctx);
    assert.equal(res.status,403);
    assert.deepEqual(await res.json(),{code:"insufficient_scope"});
  }
  assert.equal(projected,0);
  scopes=["read"];
  for(const [method,path] of [
    ["POST","/v1/library/imports"],["GET","/v1/discover/feed"],["GET","/v1/integrations/tokens"],
    ["POST","/v1/reader-audio/audio/transcribe"],
  ]) {
    const res=await worker.fetch(request(method,path,headers),env,ctx);
    assert.equal(res.status,403);
    assert.deepEqual(await res.json(),{code:"insufficient_scope"});
  }
  assert.equal(projected,0);
  for(const path of ["/v1/library","/v1/library/items"]) {
    const res=await worker.fetch(request("GET",path,headers),env,ctx);
    assert.equal(res.status,200);
    assert.match(res.headers.get("Cache-Control"),/private, no-store/i);
  }
  assert.equal(projected,2);
});

test("extension import passes only the existing capability to its exact private paired target", async t => {
  const token = "rp_ext_" + "A".repeat(43);
  let calls=0, status=201;
  setContainerFetchForTests(async req=>{
    calls++;
    const url=new URL(req.url);
    assert.equal(url.pathname,"/v1/extended/internal/extensions/imports-v1");
    assert.equal(url.search,"");
    assert.equal(req.method,"POST");
    assert.equal(req.headers.get("Authorization"),"Bearer "+token);
    assert.equal(req.headers.get("X-Worker-Secret"),secret);
    assert.equal(req.headers.get("X-ReaderPod-Api-User-Id"),null);
    assert.equal(req.headers.get("Idempotency-Key"),"synthetic-idempotency");
    assert.deepEqual(await req.json(),{});
    return Response.json({synthetic: status}, {status});
  });
  t.after(()=>setContainerFetchForTests(null));
  const env={WORKER_SHARED_SECRET:secret};
  const headers={Authorization:"Bearer "+token, "Idempotency-Key":"synthetic-idempotency",
    "X-Worker-Secret":"untrusted", "X-ReaderPod-Api-User-Id":"separate-actor"};
  const path="/v1/extended/extensions/imports";
  assert.equal((await worker.fetch(request("POST","/v1/extended/internal/extensions/imports-v1",headers),env,ctx)).status,404);
  assert.equal((await worker.fetch(request("POST","/v1/library/imports",headers),env,ctx)).status,401);
  assert.equal((await worker.fetch(request("POST",path,auth),env,ctx)).status,401);
  assert.equal((await worker.fetch(request("GET",path,headers),env,ctx)).status,401);
  assert.equal(calls,0);
  const run=()=>worker.fetch(request("POST",path+"?actor=ignored",headers),env,ctx);
  assert.equal((await run()).status,201);
  status=404;
  const old=await run();
  assert.equal(old.status,503);
  assert.deepEqual(await old.json(),{code:"extension_import_unavailable"});
  status=401;
  assert.deepEqual(await (await run()).json(),{code:"sign_in_required"});
  assert.equal(calls,3);
});

test("only exact erasure recovery GET can reach its private no-store capability reader", async t => {
  const path="/v1/sync/account/erasure-requests/10000000-0000-0000-0000-000000000000";
  let calls=0;
  setContainerFetchForTests(async req=>{
    calls++;
    assert.equal(new URL(req.url).pathname,path);
    assert.equal(req.method,"GET");
    return Response.json({code:"not_found"},{
      status:404,headers:{"CDN-Cache-Control":"public, max-age=600","Cache-Control":"public"},
    });
  });
  t.after(()=>setContainerFetchForTests(null));
  const env={WORKER_SHARED_SECRET:secret};
  for(const [method,candidate] of [["GET",path],["GET",path+"?receipt_token=synthetic-invalid"]]){
    const response=await worker.fetch(request(method,candidate),env,ctx);
    assert.equal(response.status,404);
    assert.equal(response.headers.get("Cache-Control"),"private, no-store");
    assert.equal(response.headers.get("CDN-Cache-Control"),null);
  }
  for(const [method,candidate] of [
    ["GET",path+"/details"],["HEAD",path],["POST",path],["GET","/v1/sync/account/erasure-requests"]
  ]){
    assert.equal((await worker.fetch(request(method,candidate),env,ctx)).status,401);
  }
  assert.equal(calls,2);
});
