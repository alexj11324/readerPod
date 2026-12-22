import { catalogReceipt } from "./fixtures/catalog-receipt.mjs";
import { useProductFixture } from "./authenticated-product-fixture.mjs";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { createHash, generateKeyPairSync, randomUUID, sign } from "node:crypto";
import worker from "../index.ts";
import test from "node:test";
import { handleDiscoverCatalogPgSyncQueue } from "../discover-catalog-sync.ts";
import { resumeManualDiscoverCollection, runManualDiscoverCollection } from "../manual-discover-collection.ts";
import { today } from "../reading-store.ts";

const actor="183887963";
const issued=new Date().toISOString().replace(/\.\d+Z$/,"Z");
const revision="a".repeat(40);
function request(workflow="2001", extra) {
  const bytes=createHash("sha256").update("alexj11324/readerpod:"+workflow).digest().subarray(0,16);
  bytes[6]=(bytes[6]&15)|64;bytes[8]=(bytes[8]&63)|128;
  const h=bytes.toString("hex"), run=h.slice(0,8)+"-"+h.slice(8,12)+"-"+h.slice(12,16)+"-"+h.slice(16,20)+"-"+h.slice(20);
  return {kind:"discover_manual_collect",run_id:run,day:today(),actor_id:actor,workflow_run_id:workflow,
    issued_at:issued,head_sha:revision,...extra};
}
const issuer="https://token.actions.githubusercontent.com";
const audience="urn:readerpod:discover:manual-collection";
const key=generateKeyPairSync("rsa",{modulusLength:2048});
const encode=x=>Buffer.from(JSON.stringify(x)).toString("base64url");
function authorized(job, overrides={}, header={}) {
  const iat=Math.floor(Date.now()/1000);
  const claims={iss:issuer,aud:audience+":"+job.issued_at,environment:"production",
    repository_id:"1486452289",repository_owner_id:actor,repository:"alexj11324/readerPod",
    actor_id:actor,run_id:job.workflow_run_id,run_attempt:"1",ref:"refs/heads/main",
    workflow_ref:"alexj11324/readerPod/.github/workflows/readerpod-manual-discover-collect.yml@refs/heads/main",
    event_name:"workflow_dispatch",sha:job.head_sha,iat,nbf:iat,exp:iat+300,jti:randomUUID(),...overrides};
  const body=encode({alg:"RS256",kid:"fixture",...header})+"."+encode(claims);
  return {...job,proof:body+"."+sign("RSA-SHA256",Buffer.from(body),key.privateKey).toString("base64url")};
}
function signingKeys(url) {
  return url===issuer+"/.well-known/jwks" ? Response.json({
    keys:[{...key.publicKey.export({format:"jwk"}),kid:"fixture",alg:"RS256",use:"sig"}],
  }) : null;
}
function store() {
  const records=new Map();
  let number=0;
  return {records,
    async get(key){ return records.get(key)??null; },
    async put(key, value, opts={}) {
      const old=records.get(key);
      if (opts.onlyIf?.etagMatches && old?.etag!==opts.onlyIf.etagMatches) return null;
      if (old && (opts.onlyIf?.etagDoesNotMatch==="*" || opts.onlyIf?.get?.("if-none-match")==="*")) return null;
      const item={key,etag:"v"+(++number),uploaded:new Date(),customMetadata:opts.customMetadata,
        text:async()=>value,json:async()=>JSON.parse(value)};
      records.set(key,item);return item;
    },
    async list({prefix=""}={}){return {objects:[...records.values()].filter(v=>v.key.startsWith(prefix)),truncated:false};},
    async delete(keys){ for(const key of Array.isArray(keys)?keys:[keys])records.delete(key); },
  };
}
function fixture() {
  const bucket=store(),queued=[];
  const env={CONTENT_BUCKET:bucket,IMPORT_QUEUE:{send:async x=>{queued.push(x);}},
    DISCOVER_MANUAL_COLLECTION_ENABLED:"true",WORKER_SHARED_SECRET:"isolated-worker",
    BACKEND_ORIGIN:"https://backend.invalid", AI:{ run:async()=>assert.fail("paid model not permitted") }};
  return {env,queued,bucket};
}

test("temporary issuer key outages do not admit; a fresh signed request retries within its window",async t=>{
  const {env,queued,bucket}=fixture();
  let calls=0;
  t.mock.method(globalThis,"fetch",async input=>{
    assert.equal(String(input),issuer+"/.well-known/jwks");
    calls++;
    return new Response("private response is never logged",{status:503});
  });
  const job=request();
  let retries=0,ack=0;
  await worker.queue({queue:"readerpod-import-jobs",messages:[{
    body:authorized(job),attempts:1,ack(){ack++;},retry(options){assert.equal(options.delaySeconds,45);retries++;},
  }]},env,{waitUntil(){}});
  const expiresSoon=authorized(job,{exp:Math.floor(Date.now()/1000)+20});
  await worker.queue({queue:"readerpod-import-jobs",messages:[{
    body:expiresSoon,attempts:2,ack(){ack++;},retry(){assert.fail("expired before retry");},
  }]},env,{waitUntil(){}});
  assert.deepEqual([calls,ack,retries],[2,1,1]);
  assert.equal(bucket.records.size,0);
  assert.deepEqual(queued,[]);
});

test("unsigned, expired, altered or ineligible Actions identity cannot mutate discovery",async t=>{
  const {env,bucket,queued}=fixture(), ok=request();
  t.mock.method(globalThis,"fetch",async u=>signingKeys(String(u))??assert.fail("unexpected network"));
  const valid=authorized(ok);
  const tampered={...valid,proof:valid.proof.replace(/\.[^.]+$/, ".AAAAAAAA")};
  const failure=[
    ok,{...valid,run_id:randomUUID()},{...valid,feed_url:"https://invalid.example/rss"},tampered,
    authorized(request("2002",{actor_id:"1002"})),
    authorized(request("2003",{day:"2020-01-01"})),
    authorized(ok,{exp:Math.floor(Date.now()/1000)-1}),
    authorized(ok,{iss:"https://untrusted.invalid"}),
    authorized(ok,{aud:"different-service"}),
    authorized(ok,{environment:"preview"}),
    authorized(ok,{repository_id:"987"}),
    authorized(ok,{repository_owner_id:"987"}),
    authorized(ok,{actor_id:"987"}),
    authorized(ok,{ref:"refs/heads/topic"}),
    authorized(ok,{event_name:"pull_request"}),
    authorized(ok,{workflow_ref:"alexj11324/readerPod/.github/workflows/other.yml@refs/heads/main"}),
    authorized(ok,{sha:"b".repeat(40)}),
    authorized(ok,{run_id:"999"}),
    authorized(ok,{run_attempt:"2"}),
    authorized(ok,{}, {alg:"none"}),
  ];
  for (const msg of failure) assert.equal(await runManualDiscoverCollection(env,msg),"denied");
  let ack=0;
  await worker.queue({queue:"readerpod-rss-poll",messages:[{
    body:valid,attempts:1,ack(){ack++;},retry(){assert.fail("unexpected retry");},
  }]},env,{waitUntil(){}});
  assert.equal(ack,1);
  env.DISCOVER_MANUAL_COLLECTION_ENABLED="false";
  assert.equal(await runManualDiscoverCollection(env,valid),"denied");
  assert.equal(bucket.records.size,0);assert.deepEqual(queued,[]);
});

test("the same valid assertion cannot be replayed into a different UTC submission partition",async t=>{
  const now=new Date(issued.slice(0,10)+"T00:00:05Z");
  t.mock.timers.enable({apis:["Date"],now});
  const original=new Date(now.getTime()-10_000).toISOString().replace(".000Z","Z");
  const retimed=now.toISOString().replace(".000Z","Z");
  const job=request("2030",{issued_at:original,day:original.slice(0,10)});
  const signed=authorized(job);
  const {env,bucket,queued}=fixture();
  t.mock.method(globalThis,"fetch",async u=>signingKeys(String(u))??assert.fail("no collection for retimed proof"));
  assert.notEqual(original.slice(0,10),retimed.slice(0,10));
  assert.equal(await runManualDiscoverCollection(env,{...signed,issued_at:retimed,day:retimed.slice(0,10)}),"denied");
  assert.equal(bucket.records.size,0);
  assert.deepEqual(queued,[]);
});

test("an admitted run past six hours is not resumed, and a live lease prevents another owner taking over", async t=>{
  const {env,bucket,queued}=fixture();
  const y=issued.slice(0,10)+"T23:30:00Z";
  const start=Date.parse(y);
  t.mock.timers.enable({apis:["Date"],now:new Date(start+6*3600_000-1)});
  const old=request("2019",{issued_at:y,day:y.slice(0,10)});
  const root="discover/manual-collection/v1/";
  const prefix=root+old.day+"/"+old.run_id+"/";
  await bucket.put(root+"active.json",JSON.stringify(old));
  await bucket.put(prefix+"request.json",JSON.stringify(old));
  await bucket.put(prefix+"lease","inflight");
  await resumeManualDiscoverCollection(env);
  assert.deepEqual(queued,[old]);
  t.mock.timers.setTime(start+6*3600_000);
  await resumeManualDiscoverCollection(env);
  assert.deepEqual(queued,[old]);
  assert.equal(await runManualDiscoverCollection(env,old),"expired");
  assert.equal(await bucket.get(prefix+"complete.json"),null);
  const ownerTime=new Date().toISOString().replace(/\.\d+Z$/,"Z");
  t.mock.method(globalThis,"fetch",async input=>signingKeys(String(input.url||input)) ?? assert.fail("no crawl before takeover"));
  await assert.rejects(runManualDiscoverCollection(env,authorized(request("2020",{issued_at:ownerTime}))),/manual_day_already_running/);
  assert.equal((await (await bucket.get(root+"active.json")).json()).run_id,old.run_id);
});

for (const [change, minutes] of [["withdrawn", 16], ["paused", 60], ["removed", 180], ["moved", 359]]) {
  test("a sealed operator run retains only its original scope after the assertion expires: " + change, async t=>{
    const {env,queued,bucket}=fixture();
    const now=Date.parse(issued);
    t.mock.timers.enable({apis:["Date"],now:new Date(now)});
    const job=request("2012"), admission=authorized(job);
    const root="discover/manual-collection/v1/";
    const prefix=root+job.day+"/"+job.run_id+"/";
    const feed="https://publisher.example.org/fresh.xml";
    const source={slug:"fresh-source",name:"Fixture fresh journal",domain:"publisher.example.org",feed_url:feed,
      is_active:true,is_withdrawn:false,kind:"publisher",adapter:"rss"};
    const second={...source,slug:"second-source",name:"Second fixture journal",feed_url:feed+"?edition=second"};
    const failed={...source,slug:"failed-source",name:"Failed fixture journal",feed_url:feed+"?edition=failed"};
    let sources=[source,second,failed];
    const fetched=[];
    t.mock.method(globalThis,"fetch",async input=>{
      const url=String(input.url||input);
      const jwks=signingKeys(url);
      if(jwks) { assert.equal(Date.now(),now,"no new identity check after admission");return jwks; }
      if(url.startsWith(env.BACKEND_ORIGIN))return Response.json({sources});
      fetched.push(url);
      if(url===feed+"?edition=failed") return new Response(null,{status:503});
      assert.equal(url,feed,"only the original, still-active sources may be fetched");
      return new Response("<rss><channel><title>Fixture</title></channel></rss>",{headers:{"content-type":"application/rss+xml"}});
    });
    assert.equal(await runManualDiscoverCollection(env,admission),"advanced");
    assert.deepEqual(await (await bucket.get(prefix+"request.json")).json(),job);
    assert.deepEqual(await (await bucket.get(root+"active.json")).json(),job);
    assert.ok(queued.every(x=>!x.proof));
    assert.equal((await (await bucket.get(prefix+"plan.json")).json()).entries.length,3);
    const firstOutcome=await (await bucket.get(prefix+"position.json")).json();
    t.mock.timers.setTime(now+minutes*60_000);
    sources=[failed,{...source,slug:"new-source",feed_url:feed+"?edition=new"},source];
    if(change==="withdrawn") sources.push({...second,is_withdrawn:true});
    if(change==="paused") sources.push({...second,is_active:false});
    if(change==="moved") sources.push({...second,feed_url:feed+"?edition=replacement"});
    queued.length=0;
    await resumeManualDiscoverCollection(env);
    assert.deepEqual(queued,[job]);
    assert.equal(await runManualDiscoverCollection(env,{...job,head_sha:"b".repeat(40)}),"denied");
    assert.equal(await runManualDiscoverCollection(env,job),"advanced");
    assert.equal(await runManualDiscoverCollection(env,job),"advanced");
    assert.equal(await runManualDiscoverCollection(env,job),"complete");
    assert.equal(await runManualDiscoverCollection(env,job),"complete");
    queued.length=0;
    await resumeManualDiscoverCollection(env);
    assert.deepEqual(queued,[]);
    assert.deepEqual(fetched,[feed,feed+"?edition=failed"]);
    const complete=await (await bucket.get(prefix+"complete.json")).json();
    assert.equal(complete.unsuccessful,firstOutcome.unsuccessful+2);
    assert.deepEqual(complete.settlements.map(({outcome,stage})=>[outcome,stage]),
      [["zero","capture"],["not_attempted","admission"],["failed","capture"]]);
    const { inspectManualReceipt } = await import("../../../scripts/readerpod-manual-verify-receipt.mjs");
    const proof=await inspectManualReceipt({day:job.day, run:job.run_id, read:async key=>(await bucket.get(key))?.json()});
    assert.deepEqual(proof.settlements,complete.settlements);
    assert.equal(complete.paid_dispatches,0);
    assert.equal(complete.published_by_this_run,false);
  });
}

for(const mode of ["ordinary","empty","unusable-entry","continued","continued-items"]) test("a planned author stays scoped across midnight: "+mode, async t=>{
  const {env,bucket,queued}=fixture();
  env.DISCOVER_DAILY_AUTHOR_RSS="true";
  const start=Date.parse(issued.slice(0,10)+"T23:59:20Z");
  t.mock.timers.enable({apis:["Date"],now:new Date(start)});
  const job=request("2050",{day:today(),issued_at:new Date().toISOString().replace(/\.\d+Z$/,"Z")});
  const publisher="https://news.example.org/feed", authorUrl="https://author.example.org/feed";
  const author={author_id:"a".repeat(8)+"-aaaa-aaaa-aaaa-"+"a".repeat(12),
    source_id:"b".repeat(8)+"-bbbb-bbbb-bbbb-"+"b".repeat(12),feed_url:authorUrl,source_domain:"author.example.org",
    author_name:"Fixture Writer",is_substack:false,requires_byline:false};
  const source={slug:"fixture-publisher",name:"Fixture news",domain:"news.example.org",feed_url:publisher,
    is_active:true,is_withdrawn:false,kind:"publisher",adapter:"rss"};
  let publisherReads=0,authorReads=0,authorPosts=0;
  t.mock.method(globalThis,"fetch",async (input,init)=>{
    const url=String(input.url||input);
    const g=signingKeys(url);
    if(g)return g;
    if(url.endsWith("/catalog/source-directory") || url.endsWith("/catalog/source-states")) return Response.json({sources:[source]});
    if(url.endsWith("/catalog/author-feeds")) return Response.json({feeds:[author]});
    if(url.endsWith("/catalog/author-arrivals")){
      authorPosts++;
      const body=JSON.parse(init.body);
      assert.equal(body.feed_url,authorUrl);
      assert.equal(body.items.length,1);
      assert.equal(body.items[0].canonical_url,"https://author.example.org/current");
      return Response.json({accepted:1,skipped:0});
    }
    if(url===publisher){
      publisherReads++;
      return new Response("<rss><channel><title>Fixture</title></channel></rss>",{headers:{"content-type":"application/rss+xml"}});
    }
    assert.equal(url,authorUrl);
    authorReads++;
    if(mode!=="ordinary" && mode!=="continued-items") {
      const shape=mode==="unusable-entry"?"<item><title>Actual entry has no link</title></item>":
        mode==="continued"?'<atom:link rel="next" href="https://author.example.org/page2"/>':"";
      return new Response('<rss xmlns:atom="http://www.w3.org/2005/Atom"><channel><title>Fixture Writer</title>'+shape+'</channel></rss>',
        {headers:{"content-type":"application/rss+xml"}});
    }
    const continuation=mode==="continued-items"?'<atom:link rel="next" href="https://author.example.org/page2"/>':"";
    return new Response('<rss xmlns:atom="http://www.w3.org/2005/Atom"><channel><title>Fixture Writer</title>'+continuation+
      "<item><title>Current synthetic author story</title><link>https://author.example.org/current</link><pubDate>"+
      new Date(Date.now()-3600_000).toUTCString()+"</pubDate></item>"+
      "<item><title>Older than eligible arrival window</title><link>https://author.example.org/old</link><pubDate>"+
      new Date(Date.now()-8*86400_000).toUTCString()+"</pubDate></item></channel></rss>",
      {headers:{"content-type":"application/rss+xml"}});
  });
  assert.equal(await runManualDiscoverCollection(env,authorized(job)),"advanced");
  assert.equal(authorReads,0);
  t.mock.timers.setTime(start+16*60_000);
  assert.notEqual(today(),job.day);
  for(let i=0;i<6 && queued.length;i++) await runManualDiscoverCollection(env,queued.shift());
  const done=await (await bucket.get("discover/manual-collection/v1/"+job.day+"/"+job.run_id+"/complete.json")).json();
  assert.equal(done.authorsAccepted,(mode==="ordinary" || mode==="continued-items")?1:0);
  assert.equal(done.paid_dispatches,0);
  assert.deepEqual([publisherReads,authorReads,authorPosts],[1,1,(mode==="ordinary" || mode==="continued-items")?1:0]);
  const outcome={ordinary:"observed",empty:"zero","unusable-entry":"no_eligible_items",continued:"failed","continued-items":"failed"}[mode];
  assert.deepEqual(done.settlements.map(({outcome})=>outcome),["zero",outcome]);
});

for (const crossing of [false,true]) test(
  crossing ? "verified manual collection resumes across UTC midnight without repeating or losing already captured rows" :
    "immediate manual run keeps completed daily and edition untouched; 51 rows, durable receipts and no repeats",
  async t=>{
  const fixtureTime = crossing ? issued.slice(0,10) + "T23:59:30Z" : issued;
  if (crossing) t.mock.timers.enable({apis:["Date"],now:new Date(fixtureTime)});
  const originalDay=today();
  const {env,bucket,queued}=fixture(), origin="https://publisher.example.org", feed=origin+"/rss.xml";
  const req=request("2001",{issued_at:fixtureTime}), admission=authorized(req);
  if (!crossing && process.env.READERPOD_TEST_EXACT_MANUAL_PRODUCER === "1") {
    const body=JSON.parse(execFileSync("python3",[
      "-B",fileURLToPath(new URL("../../../scripts/readerpod-manual-discover-producer-smoke.py",import.meta.url)),"--body",
    ],{env:{...process.env,MANUAL_FIXTURE_TIME:issued,MANUAL_FIXTURE_ASSERTION:admission.proof},encoding:"utf8"}));
    assert.deepEqual(body,admission);
  }
  const prefix="discover/manual-collection/v1/"+req.day+"/"+req.run_id+"/";
  const oldDay="discover/acquisition/v1/"+today()+"/complete.json", edition="discover/publication/v1/current.json";
  await bucket.put(oldDay,'{"completed":true}');
  await bucket.put(edition,JSON.stringify({automated:true,items:[],original:true,generated_at:issued,run_completed_at:issued}));
  const before=[await bucket.get(oldDay),await bucket.get(edition)];
  let origins=0, posts=0, delivered=0;
  const inserted=new Set();
  const pairedD=crossing && process.env.READERPOD_TEST_LOCAL_MANUAL_D;
  assert.ok(!pairedD || /^http:\/\/127\.0\.0\.1:[0-9]+$/.test(pairedD));
  const localFetch=globalThis.fetch;
  const source={slug:"case-source",name:"Fixture journals",domain:"publisher.example.org",feed_url:feed,
    is_active:true,is_withdrawn:false,kind:"publisher",adapter:"rss",daily_candidate_budget:10};
  let permitOrigin;
  const waitForOrigin=new Promise(resolve=>{permitOrigin=resolve;});
  let entered;
  const startedOrigin=new Promise(resolve=>{entered=resolve;});
  t.mock.method(globalThis,"fetch",async (input, init)=>{
    const u=String(input.url||input);
    const proof=signingKeys(u);
    if(proof) return proof;
    if (u===env.BACKEND_ORIGIN+"/v1/discover/catalog/source-directory" ||
        u===env.BACKEND_ORIGIN+"/v1/discover/catalog/source-states") return Response.json({sources:[source]});
    if (u===env.BACKEND_ORIGIN+"/v1/discover/catalog/upsert-batch"){
      const data=JSON.parse(init.body);posts++;delivered+=data.items.length;
      assert.deepEqual(data.sources,[]);
      assert.ok(data.items.every(i=>i.manual_feed_url===feed));
      for (const row of data.items) {
        assert.ok(!inserted.has(row.canonical_url));
        inserted.add(row.canonical_url);
      }
      assert.ok(!data.run && data.run_date === originalDay && data.sync_key.startsWith("free-refresh:manual:"+req.run_id));
      if (pairedD) {
        const actual = await localFetch(pairedD + "/v1/discover/catalog/upsert-batch", init);
        const counts = await actual.json();
        assert.equal(actual.status,200);
        assert.deepEqual([counts.items_upserted,counts.blocked_items,counts.skipped_items],[data.items.length,0,0]);
        return Response.json(counts);
      }
      return Response.json(catalogReceipt(data));
    }
    assert.equal(u,feed);
    origins++;entered();await waitForOrigin;
    const date=new Date(Date.now()-2*3600_000).toUTCString();
    return new Response("<rss><channel><title>Research Journal</title>"+
      Array.from({length:51},(_,i)=>"<item><title>Verified open public science report number "+i+"</title><link>"+origin+
        "/stories/item-"+i+"</link><description>Long-form background about clinical research and the observable natural world.</description>"+
        "<pubDate>"+date+"</pubDate></item>").join("")+"</channel></rss>",{
      headers:{"content-type":"application/rss+xml"}});
  });
  const beforeRefresh=bucket.records.size;
  const headers=useProductFixture(t,{backend:async () => new Response(null,{status:503})});
  const refreshUrl="https://api.example/v1/discover/feed?refresh=1";
  const refreshEnv={...env,DISCOVER_AUTOMATIC_READING:"true",DISCOVER_PUBLIC_READING:"true"};
  assert.equal((await worker.fetch(new Request(refreshUrl),refreshEnv,{waitUntil(){}})).status,401);
  const refresh=await worker.fetch(new Request(refreshUrl,{headers}),refreshEnv,{waitUntil(){}});
  assert.ok([200,503].includes(refresh.status));
  assert.equal(bucket.records.size,beforeRefresh);
  assert.equal(origins,0);
  assert.deepEqual(queued,[]);
  let starterAck=0, starterRetries=0;
  const task=worker.queue({queue:"readerpod-import-jobs",messages:[{
    body:admission,attempts:1,ack(){starterAck++;},retry(){starterRetries++;},
  }]},env,{waitUntil(){}});
  await startedOrigin;
  await assert.rejects(runManualDiscoverCollection(env,req),/manual_step_busy/);
  await assert.rejects(runManualDiscoverCollection(env,authorized(request("2002",{issued_at:fixtureTime}))),/manual_day_already_running/);
  permitOrigin();
  await task;
  assert.equal(starterAck,1);
  assert.equal(starterRetries,0);
  assert.equal((await (await bucket.get(prefix+"capture-0.json")).json()).items.length,51);
  const waiting = await (await bucket.get(prefix+"position.json")).json();
  assert.deepEqual([waiting.cursor,waiting.offset,waiting.observed,waiting.acknowledged],[0,0,0,0]);
  assert.equal(waiting.pendingSettlement.stage,"catalog");
  assert.deepEqual(waiting.settlements,[]);
  assert.equal(inserted.size,0);
  if (crossing) {
    t.mock.timers.setTime(Date.parse(fixtureTime)+65_000);
    assert.notEqual(today(),originalDay);
    await assert.rejects(runManualDiscoverCollection(env,authorized(request("2003",{
      issued_at:new Date().toISOString().replace(/\.\d+Z$/,"Z"),
    }))),/manual_day_already_running/);
    const beforeWake=queued.length;
    await resumeManualDiscoverCollection(env);
    assert.equal(queued.length,beforeWake+1);
    assert.deepEqual(queued.at(-1),req);
  } else await resumeManualDiscoverCollection(env);
  const sent=new Set();
  let processed=0;
  while(queued.length){
    assert.ok(++processed<45);
    const message=queued.shift();
    if(message.kind==="discover_manual_collect") await runManualDiscoverCollection(env,message);
    else {
      assert.equal(message.kind,"discover_catalog_pg_sync");
      sent.add(message.sync_key);
      await handleDiscoverCatalogPgSyncQueue([{body:message,ack(){},retry(){assert.fail("unexpected catalog retry");}}],env,[]);
    }
  }
  const receipt=await (await bucket.get(prefix+"complete.json")).json();
  assert.equal(receipt.observed,51);
  assert.equal(receipt.acknowledged,51);
  assert.deepEqual(receipt.settlements.map(({outcome,stage})=>[outcome,stage]),[["observed","catalog"]]);
  assert.equal(receipt.published_by_this_run,false);
  assert.equal(receipt.paid_dispatches,0);
  assert.equal(origins,1);assert.equal(sent.size,3);assert.equal(posts,3);assert.equal(delivered,51);
  assert.equal(inserted.size,51);
  assert.strictEqual(await bucket.get(oldDay),before[0]);
  assert.strictEqual(await bucket.get(edition),before[1]);
  assert.equal(await runManualDiscoverCollection(env,req),"complete");
  assert.equal(await runManualDiscoverCollection(env,request("2002",{run_id:req.run_id})),"denied");
  assert.equal(origins,1);
});

const indexedScenarios=["ordinary","partial-sample","no-eligible-links","negative-resolve","withdrawn","expired"];
if (process.env.READERPOD_TEST_LOCAL_INDEXED_D) indexedScenarios.push("paired-final","paired-unfinished");
for(const scenario of indexedScenarios) test("manual index preserves exact page receipts; "+scenario, async t=>{
  const paired=scenario.startsWith("paired-");
  const unfinished=scenario==="paired-unfinished";
  const withdrawn=scenario==="withdrawn", expired=scenario==="expired"||paired;
  const pairedD=paired && process.env.READERPOD_TEST_LOCAL_INDEXED_D;
  assert.ok(!pairedD || /^http:\/\/127\.0\.0\.1:[0-9]+$/.test(pairedD));
  const localFetch=globalThis.fetch;
  const {PUBLICATION_INDEXES}=await import("../publication-index.ts");
  const index=PUBLICATION_INDEXES[0], {env,bucket,queued}=fixture(), req=request("2035");
  const now=Date.parse(issued);
  t.mock.timers.enable({apis:["Date"],now});
  let withdraw=false;
  const prefix="discover/manual-collection/v1/"+req.day+"/"+req.run_id+"/";
  const edition="discover/publication/v1/current.json", daily="discover/acquisition/v1/"+req.day+"/complete.json";
  await bucket.put(edition,"{}"); await bucket.put(daily,"{}");
  const unchanged=[await bucket.get(edition),await bucket.get(daily)];
  const source={slug:index.slug,name:index.name,domain:index.domain,feed_url:index.feedUrl,kind:"curator",
    is_active:true,is_withdrawn:false,daily_candidate_budget:10};
  const direct=Array.from({length:unfinished?24:31},(_,i)=>"https://www."+index.domain+"/world/synthetic-direct-"+i);
  const shorts=Array.from({length:unfinished?27:paired?20:15},(_,i)=>"https://reut.rs/test-"+i);
  const resolved=shorts.map((_,i)=>"https://www."+index.domain+"/world/synthetic-resolved-"+i);
  const cards=[...direct,...shorts].map((uri,i)=>({post:{author:{handle:index.domain},record:{createdAt:issued},
    embed:{external:{title:"Synthetic long form public reporting "+i,uri}}}}));
  let samples=0, calls=[];
  const djangoWrites=[];
  const persisted=new Set();
  t.mock.method(globalThis,"fetch",async(input,init)=>{
    const u=String(input.url||input);
    const proof=signingKeys(u);
    if(proof)return proof;
    if(u===env.BACKEND_ORIGIN+"/v1/discover/catalog/source-directory"||
       u===env.BACKEND_ORIGIN+"/v1/discover/catalog/source-states")return Response.json({sources:[{...source,is_withdrawn:withdraw}]});
    if(u===index.feedUrl){
      samples++;
      if(scenario==="no-eligible-links") return Response.json({feed:[{...cards[0],post:{...cards[0].post,embed:{external:{title:"Other host",uri:"https://not-enrolled.example/story"}}}}]});
      return Response.json({feed:scenario==="partial-sample"?[...cards,{post:{}}]:cards});
    }
    if(shorts.includes(u)){
      assert.equal(init.method,"HEAD");assert.equal(init.redirect,"manual");
      calls.push(u);
      if(scenario==="negative-resolve" && shorts.indexOf(u)>=12) return new Response(null,{status:404});
      return new Response(null,{status:302,headers:{location:resolved[shorts.indexOf(u)]}});
    }
    assert.equal(u,env.BACKEND_ORIGIN+"/v1/discover/catalog/upsert-batch","never fetch resolved publisher articles");
    const data=JSON.parse(init.body);
    assert.ok(!data.run);
    for(const row of data.items){
      assert.equal(row.manual_feed_url,index.feedUrl);
      assert.ok(!persisted.has(row.canonical_url),"lost collection ACK must not send the same item again");
      persisted.add(row.canonical_url);
    }
    if(pairedD){
      const response=await localFetch(pairedD+"/v1/discover/catalog/upsert-batch",init);
      assert.equal(response.status,200);
      const counts=await response.json();
      assert.deepEqual([counts.items_upserted,counts.blocked_items,counts.skipped_items],[data.items.length,0,0]);
      djangoWrites.push([data.sync_key, data.items.length]);
      return Response.json(counts);
    }
    return Response.json(catalogReceipt(data));
  });
  if(scenario==="no-eligible-links"){
    assert.equal(await runManualDiscoverCollection(env,authorized(req)),"advanced");
    assert.equal(await runManualDiscoverCollection(env,req),"complete");
    const done=await (await bucket.get(prefix+"complete.json")).json();
    assert.deepEqual(done.settlements.map(({outcome,stage})=>[outcome,stage]),[["no_eligible_items","capture"]]);
    assert.equal(done.unsuccessful,0);
    assert.equal(persisted.size,0);
    return;
  }
  assert.equal(await runManualDiscoverCollection(env,authorized(req)),"awaiting_catalog");
  const staged=await (await bucket.get(prefix+"capture-0.json")).json();
  assert.equal(staged.items.length,direct.length+12);
  assert.equal(staged.indexContinuation.pending.length,shorts.length-12);
  assert.equal(await runManualDiscoverCollection(env,req),"awaiting_catalog");
  assert.equal(samples,1);
  assert.equal(await bucket.get(prefix+"capture-0-index-1.json"),null,"do not resolve remainder before prior chunk ACKs");
  const rows=new Set();
  for(let i=0;queued.length;i++){
    assert.ok(i<30);
    const m=queued.shift();
    if(m.kind==="discover_manual_collect"){
      const position=await bucket.get(prefix+"position.json");
      if(withdrawn && (await position?.json())?.indexPage===1){
        withdraw=true;
        t.mock.timers.setTime(now+16*60_000);
      }
      await runManualDiscoverCollection(env,m);
    }
    else {
      rows.add(m.sync_key);
      if(expired && m.sync_key.endsWith(":0-index-1:0")){
        const activeKey="discover/manual-collection/v1/active.json";
        const originalOwner=await bucket.get(activeKey), oldCapture=await bucket.get(prefix+"capture-0-index-1.json");
        const sent=await bucket.get(prefix+"sent-0-index-1-0");
        const oldPosition=await bucket.get(prefix+"position.json"), oldFirst=await bucket.get(prefix+"capture-0.json");
        assert.ok(oldCapture&&sent&&oldPosition&&oldFirst);
        const captured=await oldCapture.json();
        const pageItems=Math.min(shorts.length-12,12);
        assert.equal(captured.items.length,pageItems);
        assert.equal(captured.indexContinuation?.pending.length??0,shorts.length-12-pageItems);
        const priorOriginCount=samples;
        t.mock.timers.setTime(now+6*3600_000+2000);
        const newRun=request("2036",{issued_at:new Date().toISOString().replace(/\.\d+Z$/,"Z")});
        let ack=0,retry=0;
        const ctx={waitUntil(){}};
        await worker.queue({queue:"readerpod-import-jobs",messages:[{
          body:authorized(newRun), attempts:1, ack(){ack++;}, retry(options){assert.equal(options.delaySeconds,45);retry++;},
        }]},env,ctx);
        assert.deepEqual([ack,retry],[0,1]);
        assert.strictEqual(await bucket.get(activeKey),originalOwner);
        assert.equal(await bucket.get(prefix+"hold.json"),null);
        assert.equal(samples,priorOriginCount);
        let catalogAck=0;
        await worker.queue({queue:"readerpod-import-jobs",messages:[{
          body:m,attempts:1,ack(){catalogAck++;},retry(){assert.fail("unexpected catalog retry");},
        }]},env,ctx);
        assert.equal(catalogAck,1);
        const {readCatalogSyncSuccessRecord}=await import("../discover-catalog-sync.ts");
        const receipt=await readCatalogSyncSuccessRecord(env,m.sync_key);
        assert.equal(receipt?.item_count,pageItems);
        assert.match(receipt.items_fingerprint,/^[0-9a-f]{64}$/);
        await worker.queue({queue:"readerpod-import-jobs",messages:[{
          body:authorized(newRun),attempts:1,ack(){ack++;},retry(){assert.fail("exact receipt should finish the retry");},
        }]},env,ctx);
        assert.deepEqual([ack,retry],[1,1]);
        assert.equal((await (await bucket.get(activeKey)).json()).run_id,newRun.run_id);
        const hold=await (await bucket.get(prefix+"hold.json")).json();
        assert.deepEqual([hold.kind,hold.cursor,hold.index_page],["expired_reconciled",0,1]);
        assert.equal((await oldPosition.json()).pendingSettlement.stage,"catalog");
        const {inspectManualReceipt}=await import("../../../scripts/readerpod-manual-verify-receipt.mjs");
        const summary=await inspectManualReceipt({day:req.day,run:req.run_id,read:async key=>(await bucket.get(key))?.json()});
        assert.equal(summary.state,"terminal_expired_reconciled");
        assert.equal(summary.pendingSettlement,undefined,"settled expiry is never still waiting on an ACK");
        await worker.queue({queue:"readerpod-import-jobs",messages:[{
          body:req,attempts:1,ack(){ack++;},retry(){assert.fail("old replay must not retry");},
        }]},env,ctx);
        assert.strictEqual(await bucket.get(prefix+"capture-0-index-1.json"),oldCapture);
        assert.strictEqual(await bucket.get(prefix+"capture-0.json"),oldFirst);
        assert.strictEqual(await bucket.get(prefix+"position.json"),oldPosition);
        assert.strictEqual(await bucket.get(prefix+"sent-0-index-1-0"),sent);
        assert.equal(await bucket.get(prefix+"complete.json"),null);
        assert.equal(await bucket.get(prefix+"capture-0-index-2.json"),null);
        assert.deepEqual(persisted,new Set([...direct,...resolved.slice(0,12+pageItems)]));
        assert.equal(samples,priorOriginCount+1);
        if(pairedD){
          const writes=djangoWrites.length, current=await bucket.get(activeKey);
          const savedHold=await bucket.get(prefix+"hold.json");
          const syncPrefix="free-refresh:manual:"+req.run_id+":";
          assert.deepEqual(djangoWrites.map(([syncKey,count])=>[syncKey.slice(syncPrefix.length),count]),[
            ["0:0:chunk:0",10],["0:0:chunk:1",10],["0:0:chunk:2",5],
            ["0:25:chunk:0",10],["0:25:chunk:1",unfinished?1:8],
            ...(unfinished?[["0-index-1:0:chunk:0",10],["0-index-1:0:chunk:1",2]]:[["0-index-1:0:chunk:0",8]]),
          ],"two page-zero batches and one exact late page-one batch, split into existing Django chunks");
          assert.ok(djangoWrites.every(([syncKey])=>syncKey.startsWith(syncPrefix)));
          await worker.queue({queue:"readerpod-import-jobs",messages:[{
            body:m,attempts:1,ack(){},retry(){assert.fail("durable duplicate ACK must not retry");},
          }]},env,ctx);
          assert.equal(djangoWrites.length,writes,"durable duplicate must not contact Django");
          assert.deepEqual(await readCatalogSyncSuccessRecord(env,m.sync_key),receipt);
          assert.strictEqual(await bucket.get(prefix+"hold.json"),savedHold);
          assert.strictEqual(await bucket.get(prefix+"position.json"),oldPosition);
          assert.strictEqual(await bucket.get(prefix+"capture-0.json"),oldFirst);
          assert.strictEqual(await bucket.get(prefix+"capture-0-index-1.json"),oldCapture);
          assert.strictEqual(await bucket.get(prefix+"sent-0-index-1-0"),sent);
          assert.equal(await bucket.get(prefix+"capture-0-index-2.json"),null);
          assert.deepEqual(persisted,new Set([...direct,...resolved.slice(0,12+pageItems)]));
          assert.strictEqual(await bucket.get(edition),unchanged[0]);
          assert.strictEqual(await bucket.get(daily),unchanged[1]);
          const contender=request("2037",{issued_at:newRun.issued_at});
          await assert.rejects(runManualDiscoverCollection(env,authorized(contender)),/manual_day_already_running/);
          assert.strictEqual(await bucket.get(activeKey),current);
        }
        assert.strictEqual(await bucket.get(edition),unchanged[0]); assert.strictEqual(await bucket.get(daily),unchanged[1]);
        return;
      }
      await handleDiscoverCatalogPgSyncQueue([{body:m,ack(){},retry(){assert.fail("unexpected retry");}}],env,[]);
    }
  }
  if(withdrawn){
    const complete=await (await bucket.get(prefix+"complete.json")).json();
    assert.equal(complete.unsuccessful,1);
    assert.equal(complete.acknowledged,direct.length+12);
    assert.equal(complete.published_by_this_run,false);
    assert.deepEqual(calls,shorts.slice(0,12));
    assert.deepEqual(persisted,new Set([...direct,...resolved.slice(0,12)]));
    assert.strictEqual(await bucket.get(prefix+"capture-0.json").then(x=>x.json()).then(x=>x.items.length),direct.length+12);
    assert.strictEqual(await bucket.get(edition),unchanged[0]); assert.strictEqual(await bucket.get(daily),unchanged[1]);
    return;
  }
  const complete=await (await bucket.get(prefix+"complete.json")).json();
  assert.deepEqual([complete.acknowledged,complete.observed,complete.paid_dispatches,complete.published_by_this_run],
    scenario==="negative-resolve"?[43,43,0,false]:[46,46,0,false]);
  assert.deepEqual(persisted,new Set([...direct,...(scenario==="negative-resolve"?resolved.slice(0,12):resolved)]));
  assert.deepEqual(complete.settlements.map(({outcome,stage})=>[outcome,stage]),
    scenario==="partial-sample"?[["failed","capture"]]:[["observed","catalog"]]);
  assert.equal(complete.unsuccessful,scenario==="partial-sample"?1:0);
  assert.equal(rows.size,scenario==="negative-resolve"?2:3); assert.equal(samples,1); assert.deepEqual(calls,shorts);
  assert.strictEqual(await bucket.get(edition),unchanged[0]);assert.strictEqual(await bucket.get(daily),unchanged[1]);
});
