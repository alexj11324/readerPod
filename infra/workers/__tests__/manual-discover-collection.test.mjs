import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { createHash, randomUUID } from "node:crypto";
import worker, { setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import test from "node:test";
import { handleDiscoverCatalogPgSyncQueue } from "../discover-catalog-sync.ts";
import { resumeManualDiscoverCollection, runManualDiscoverCollection } from "../manual-discover-collection.ts";
import { today } from "../reading-store.ts";

const actor="1001";
const issued=new Date().toISOString().replace(/\.\d+Z$/,"Z");
const revision="a".repeat(40);
function request(workflow="2001", extra) {
  const bytes=createHash("sha256").update("alexj11324/readerpod:"+workflow).digest().subarray(0,16);
  bytes[6]=(bytes[6]&15)|64;bytes[8]=(bytes[8]&63)|128;
  const h=bytes.toString("hex"), run=h.slice(0,8)+"-"+h.slice(8,12)+"-"+h.slice(12,16)+"-"+h.slice(16,20)+"-"+h.slice(20);
  return {kind:"discover_manual_collect",run_id:run,day:today(),actor_id:actor,workflow_run_id:workflow,
    issued_at:issued,head_sha:revision,...extra};
}
function github(url, expectedActor=actor, issuedAt=issued) {
  const match=url.match(/^https:\/\/api\.github\.com\/repos\/alexj11324\/readerpod\/actions\/runs\/(\d+)(.*)$/);
  if(!match) return null;
  if(match[2]) {
    return Response.json({jobs:[{name:"collect",steps:[{
      name:"Verify approved main run and submit one existing-queue request",status:"in_progress",
    }]}]});
  }
  const identity={id:Number(expectedActor)};
  return Response.json({id:Number(match[1]),head_sha:revision,head_branch:"main",event:"workflow_dispatch",
    path:".github/workflows/readerpod-manual-discover-collect.yml",created_at:issuedAt,
    actor:identity,triggering_actor:identity,repository:{full_name:"alexj11324/readerPod",owner:{id:Number(actor)}}});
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

test("unverified actor/run, expired day or disabled messages never mutate discovery",async t=>{
  const {env,bucket,queued}=fixture();
  const ok=request();
  t.mock.method(globalThis,"fetch",async input=>github(String(input),"9999")??assert.fail("unexpected origin fetch"));
  const failure=[
    {...ok,run_id:randomUUID()},request("2002",{actor_id:"1002"}),ok,
    request("2003",{day:"2020-01-01"}),{...ok,feed_url:"https://invalid.example/rss"},
  ];
  for (const msg of failure) assert.equal(await runManualDiscoverCollection(env,msg),"denied");
  let ack=0;
  await worker.queue({queue:"readerpod-rss-poll",messages:[{
    body:ok,attempts:1,ack(){ack++;},retry(){assert.fail("unexpected retry");},
  }]},env,{waitUntil(){}});
  assert.equal(ack,1);
  env.DISCOVER_MANUAL_COLLECTION_ENABLED="false";
  assert.equal(await runManualDiscoverCollection(env,ok),"denied");
  assert.equal(bucket.records.size,0);assert.deepEqual(queued,[]);
});

test("temporary GitHub owner proof lag retries privately without writing or collecting", async t=>{
  const {env,queued,bucket}=fixture();
  const active=request();
  let lookups=0;
  t.mock.method(globalThis,"fetch",async input=>{
    const u=String(input.url||input);
    assert.ok(u.startsWith("https://api.github.com/"),"origin cannot run before owner proof");
    lookups++;
    if (!u.includes("/jobs")) {
      const proof=await github(u).json();
      return Response.json({...proof,status:"in_progress"});
    }
    return lookups===2 ? new Response("",{status:503}) : Response.json({jobs:[]});
  });
  for (let attempt=1;attempt<=2;attempt++) {
    let retries=0;
    await worker.queue({queue:"readerpod-import-jobs",messages:[{
      body:active,attempts:attempt,ack(){assert.fail("pending proof cannot be acknowledged");},
      retry(options){assert.equal(options.delaySeconds,45);retries++;},
    }]},env,{waitUntil(){}});
    assert.equal(retries,1);
    assert.equal(bucket.records.size,0);
    assert.deepEqual(queued,[]);
  }
  const expired=request("2008",{issued_at:new Date(Date.now()-16*60_000).toISOString().replace(/\.\d+Z$/,"Z")});
  await worker.queue({queue:"readerpod-import-jobs",messages:[{
    body:expired,attempts:3,ack(){},retry(){assert.fail("expired proof not retryable");},
  }]},env,{waitUntil(){}});
  assert.equal(lookups,4);
});

test("GitHub throttle hints are bounded; ordinary forbidden never retries or admits", async t=>{
  const now=Date.parse(issued);
  t.mock.method(Date,"now",()=>now);
  const cases=[
    [403,{},null],
    [403,{"X-RateLimit-Reset":String(now/1000+120)},null], // Common quota header alone is not throttle evidence.
    [403,{"Retry-After":"not a date"},null],
    [403,{"Retry-After":"90"},90],
    [403,{"X-RateLimit-Remaining":"0","X-RateLimit-Reset":String(now/1000+120)},120],
    [403,{"X-RateLimit-Remaining":"0"},60],
    [429,{"Retry-After":new Date(now+75_000).toUTCString()},75],
    [429,{"Retry-After":"3","X-RateLimit-Remaining":"0","X-RateLimit-Reset":String(now/1000+120)},120],
    [429,{},60],
    [429,{"Retry-After":"1000"},null],
    [429,{"Retry-After":"60"},null,870],
  ];
  let status,headers;
  const safeEvents=[];
  t.mock.method(console,"info",(event,payload)=>safeEvents.push([event,payload]));
  t.mock.method(globalThis,"fetch",async input=>{
    assert.ok(String(input).startsWith("https://api.github.com/"));
    return new Response("private provider body ignored",{status,headers});
  });
  for (const [code,raw,delay,age] of cases) {
    status=code;headers=raw;
    const {env,queued,bucket}=fixture();
    const req=request("2005",age ? {issued_at:new Date(now-age*1000).toISOString().replace(/\.\d+Z$/,"Z")} : {});
    let retry=null,ack=0;
    await worker.queue({queue:"readerpod-import-jobs",messages:[{
      body:req,attempts:1,ack(){ack++;},retry(options){retry=options.delaySeconds;},
    }]},env,{waitUntil(){}});
    assert.equal(retry,delay);
    assert.equal(ack,delay===null ? 1 : 0);
    assert.equal(bucket.records.size,0);
    assert.deepEqual(queued,[]);
    const [event,payload]=safeEvents.at(-1);
    assert.equal(event,"discover_manual_intake_admission");
    assert.deepEqual(Object.keys(payload).sort(),["attempt","day","outcome","run"]);
    assert.equal(payload.run,req.run_id);
    assert.equal(payload.outcome,delay===null ?
      (code===403 ? "denied" : "retry_window_closed") : "throttled_retry");
  }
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
  t.mock.method(globalThis,"fetch",async input=>github(String(input.url||input),actor,ownerTime) ?? assert.fail("no crawl before takeover"));
  await assert.rejects(runManualDiscoverCollection(env,request("2020",{issued_at:ownerTime})),/manual_day_already_running/);
  assert.equal((await (await bucket.get(root+"active.json")).json()).run_id,old.run_id);
});

test("older admitted plans reattest before new origins, never after revoked owner proof", async t=>{
  const {env,queued,bucket}=fixture();
  const now=Date.parse(issued);
  t.mock.timers.enable({apis:["Date"],now:new Date(now-16*60_000)});
  const job=request("2012",{day:today(),issued_at:new Date().toISOString().replace(/\.\d+Z$/,"Z")});
  const root="discover/manual-collection/v1/";
  const prefix=root+job.day+"/"+job.run_id+"/";
  await bucket.put(root+"active.json",JSON.stringify(job));
  await bucket.put(prefix+"request.json",JSON.stringify(job));
  t.mock.timers.setTime(now);
  let reads=0, crawls=0, revoked=false;
  const feed="https://publisher.example.org/fresh.xml";
  const source={slug:"fresh-source",name:"Fixture fresh journal",domain:"publisher.example.org",feed_url:feed,
    is_active:true,is_withdrawn:false,kind:"publisher",adapter:"rss"};
  t.mock.method(globalThis,"fetch",async input=>{
    const url=String(input.url||input);
    const workflow=/\/runs\/(\d+)/.exec(url)?.[1];
    const current=workflow && workflow!=="2012";
    const timestamp=current ? new Date().toISOString().replace(/\.\d+Z$/,"Z") : job.issued_at;
    const g=github(url,revoked&&!current?"9999":actor,timestamp);
    if(g){reads++;return g;}
    if(url.startsWith(env.BACKEND_ORIGIN)) return Response.json({sources:[source,
      {...source,slug:"second-source",name:"Second fixture journal",feed_url:feed+"?edition=second"},
    ]});
    assert.ok(url===feed || url===feed+"?edition=second");
    if (!revoked) assert.equal(reads,2);
    crawls++;
    return new Response("<rss><channel><title>Fixture</title></channel></rss>",{headers:{"content-type":"application/rss+xml"}});
  });
  assert.equal(await runManualDiscoverCollection(env,job),"advanced");
  assert.equal(crawls,1);
  assert.equal(reads,2);
  const approved=await (await bucket.get(prefix+"origin-authority.json")).json();
  assert.equal(approved.verified_at,now);
  const plan=await (await bucket.get(prefix+"plan.json")).json();
  assert.equal(plan.entries.length,2);
  t.mock.timers.setTime(now+16*60_000);
  revoked=true;
  assert.equal(await runManualDiscoverCollection(env,job),"held");
  assert.equal(crawls,1);
  assert.equal(reads,3);
  const terminal=await bucket.get(prefix+"hold.json");
  const saved=await terminal.json();
  assert.equal(saved.kind,"origin_authority_unavailable");
  assert.equal(saved.cursor,1);
  const count=queued.length;
  await resumeManualDiscoverCollection(env);
  assert.equal(queued.length,count);

  const queuedPrior=prefix+"sent-0-0"; // Previously processed scope is preserved, never replayed by takeover.
  await bucket.put(queuedPrior,"original checkpoint");
  const evidence=await bucket.get(queuedPrior);
  const nextTime=new Date().toISOString().replace(/\.\d+Z$/,"Z");
  const next=request("2013",{issued_at:nextTime}), racer=request("2014",{issued_at:nextTime});
  const currentLease=await bucket.get(prefix+"lease");
  await bucket.put(prefix+"lease","unreleased witness");
  await assert.rejects(runManualDiscoverCollection(env,next),/manual_terminal_checkpoint_unverified/);
  assert.equal(crawls,1);
  await bucket.put(prefix+"lease","",{customMetadata:currentLease.customMetadata});
  const ambiguous=prefix+"sent-1-0";
  await bucket.put(ambiguous,"outbox still pending");
  await assert.rejects(runManualDiscoverCollection(env,next),/manual_terminal_checkpoint_unverified/);
  await bucket.delete(ambiguous);
  assert.equal(crawls,1);
  const both=await Promise.allSettled([runManualDiscoverCollection(env,next),runManualDiscoverCollection(env,racer)]);
  assert.equal(both.filter(result=>result.status==="fulfilled" && result.value==="advanced").length,1);
  assert.equal(crawls,2);
  assert.equal(await runManualDiscoverCollection(env,job),"denied");
  assert.equal(crawls,2);
  assert.strictEqual(await bucket.get(prefix+"hold.json"),terminal);
  assert.strictEqual(await bucket.get(queuedPrior),evidence);
});

test("a planned author starts only after fresh owner proof and keeps its scheduled compatibility across midnight", async t=>{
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
  let githubReads=0,publisherReads=0,authorReads=0,authorPosts=0;
  t.mock.method(globalThis,"fetch",async (input,init)=>{
    const url=String(input.url||input);
    const g=github(url,actor,job.issued_at);
    if(g){githubReads++;return g;}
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
    assert.equal(githubReads,4);
    authorReads++;
    return new Response("<rss><channel><title>Fixture Writer</title>"+
      "<item><title>Current synthetic author story</title><link>https://author.example.org/current</link><pubDate>"+
      new Date(Date.now()-3600_000).toUTCString()+"</pubDate></item>"+
      "<item><title>Older than eligible arrival window</title><link>https://author.example.org/old</link><pubDate>"+
      new Date(Date.now()-8*86400_000).toUTCString()+"</pubDate></item></channel></rss>",
      {headers:{"content-type":"application/rss+xml"}});
  });
  assert.equal(await runManualDiscoverCollection(env,job),"advanced");
  assert.equal(githubReads,2);
  assert.equal(authorReads,0);
  t.mock.timers.setTime(start+16*60_000);
  assert.notEqual(today(),job.day);
  for(let i=0;i<6 && queued.length;i++) await runManualDiscoverCollection(env,queued.shift());
  const done=await (await bucket.get("discover/manual-collection/v1/"+job.day+"/"+job.run_id+"/complete.json")).json();
  assert.equal(done.authorsAccepted,1);
  assert.equal(done.paid_dispatches,0);
  assert.deepEqual([publisherReads,authorReads,authorPosts,githubReads],[1,1,1,4]);
});

for (const crossing of [false,true]) test(
  crossing ? "verified manual collection resumes across UTC midnight without repeating or losing already captured rows" :
    "immediate manual run keeps completed daily and edition untouched; 51 rows, durable receipts and no repeats",
  async t=>{
  const fixtureTime = crossing ? issued.slice(0,10) + "T23:59:30Z" : issued;
  if (crossing) t.mock.timers.enable({apis:["Date"],now:new Date(fixtureTime)});
  const originalDay=today();
  const {env,bucket,queued}=fixture(), origin="https://publisher.example.org", feed=origin+"/rss.xml";
  const req=!crossing && process.env.READERPOD_TEST_EXACT_MANUAL_PRODUCER === "1"
    ? JSON.parse(execFileSync("python3",[
        "-B",fileURLToPath(new URL("../../../scripts/readerpod-manual-discover-producer-smoke.py",import.meta.url)),"--body",
      ],{env:{...process.env,MANUAL_FIXTURE_TIME:issued},encoding:"utf8"}))
    : request("2001",{issued_at:fixtureTime});
  assert.deepEqual(req,request("2001",{issued_at:fixtureTime}));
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
    const runId=/\/runs\/(\d+)/.exec(u)?.[1];
    const proof=github(u,actor,runId==="2003"?new Date().toISOString().replace(/\.\d+Z$/,"Z"):fixtureTime);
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
      return Response.json({ok:true,items_upserted:data.items.length,blocked_items:0,skipped_items:0});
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
  const refreshURL="https://api.example/v1/discover/feed?refresh=1";
  const refreshEnv={...env,DISCOVER_AUTOMATIC_READING:"true",DISCOVER_PUBLIC_READING:"true"};
  const ctx={waitUntil(){}};
  const reader="verified-manual-refresh-fixture";
  setClerkJwtVerifierForTests(async token=>({ok:token===reader,sub:"manual-ordinary-reader"}));
  t.after(()=>setClerkJwtVerifierForTests(null));
  let ownerChecks=0;
  setContainerFetchForTests(async request=>{
    const path=new URL(request.url).pathname;
    if(path==="/v1/internal/accounts/product-session"){
      assert.equal(request.headers.get("Authorization"),"Bearer "+reader);
      ownerChecks++;
      return new Response(null,{status:204,headers:{"Cache-Control":"private, no-store"}});
    }
    assert.equal(path,"/v1/discover/feed");
    return new Response(null,{status:503});
  });
  t.after(()=>setContainerFetchForTests(null));
  assert.equal((await worker.fetch(new Request(refreshURL),refreshEnv,ctx)).status,401);
  const refresh=await worker.fetch(new Request(refreshURL,{headers:{Authorization:"Bearer "+reader}}),refreshEnv,ctx);
  assert.ok([200,503].includes(refresh.status));
  assert.equal(ownerChecks,1);
  assert.equal(bucket.records.size,beforeRefresh);
  assert.equal(origins,0);
  assert.deepEqual(queued,[]);
  let starterAck=0, starterRetries=0;
  const task=worker.queue({queue:"readerpod-import-jobs",messages:[{
    body:req,attempts:1,ack(){starterAck++;},retry(){starterRetries++;},
  }]},env,{waitUntil(){}});
  await startedOrigin;
  await assert.rejects(runManualDiscoverCollection(env,req),/manual_step_busy/);
  await assert.rejects(runManualDiscoverCollection(env,request("2002",{issued_at:fixtureTime})),/manual_day_already_running/);
  permitOrigin();
  await task;
  assert.equal(starterAck,1);
  assert.equal(starterRetries,0);
  assert.equal((await (await bucket.get(prefix+"capture-0.json")).json()).items.length,51);
  assert.equal(await bucket.get(prefix+"position.json"),null);
  assert.equal(inserted.size,0);
  if (crossing) {
    t.mock.timers.setTime(Date.parse(fixtureTime)+65_000);
    assert.notEqual(today(),originalDay);
    await assert.rejects(runManualDiscoverCollection(env,request("2003",{
      issued_at:new Date().toISOString().replace(/\.\d+Z$/,"Z"),
    })),/manual_day_already_running/);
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
  assert.equal(receipt.published_by_this_run,false);
  assert.equal(receipt.paid_dispatches,0);
  assert.equal(origins,1);assert.equal(sent.size,3);assert.equal(posts,7);assert.equal(delivered,51);
  assert.equal(inserted.size,51);
  assert.strictEqual(await bucket.get(oldDay),before[0]);
  assert.strictEqual(await bucket.get(edition),before[1]);
  assert.equal(await runManualDiscoverCollection(env,req),"complete");
  assert.equal(await runManualDiscoverCollection(env,request("2002",{run_id:req.run_id})),"denied");
  assert.equal(origins,1);
});

const indexedScenarios=["ordinary","revoked","expired"];
if (process.env.READERPOD_TEST_LOCAL_INDEXED_D) indexedScenarios.push("paired-final","paired-unfinished");
for(const scenario of indexedScenarios) test("manual index preserves exact page receipts; "+scenario, async t=>{
  const paired=scenario.startsWith("paired-");
  const unfinished=scenario==="paired-unfinished";
  const revoked=scenario==="revoked", expired=scenario==="expired"||paired;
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
    const replacement=/\/runs\/(2036|2037)(?:\/|$)/.test(u);
    const proof=github(u,withdraw&&!replacement?"9999":actor,replacement?new Date().toISOString().replace(/\.\d+Z$/,"Z"):issued);
    if(proof)return proof;
    if(u===env.BACKEND_ORIGIN+"/v1/discover/catalog/source-directory"||
       u===env.BACKEND_ORIGIN+"/v1/discover/catalog/source-states")return Response.json({sources:[source]});
    if(u===index.feedUrl){samples++;return Response.json({feed:cards});}
    if(shorts.includes(u)){
      assert.equal(init.method,"HEAD");assert.equal(init.redirect,"manual");
      calls.push(u);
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
    return Response.json({ok:true,items_upserted:data.items.length,blocked_items:0,skipped_items:0});
  });
  assert.equal(await runManualDiscoverCollection(env,req),"awaiting_catalog");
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
      if(revoked && (await position?.json())?.indexPage===1){
        withdraw=true;
        t.mock.timers.setTime(now+16*60_000);
        assert.equal(await runManualDiscoverCollection(env,m),"held");
        break;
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
          body:newRun, attempts:1, ack(){ack++;}, retry(options){assert.equal(options.delaySeconds,45);retry++;},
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
          body:newRun,attempts:1,ack(){ack++;},retry(){assert.fail("exact receipt should finish the retry");},
        }]},env,ctx);
        assert.deepEqual([ack,retry],[1,1]);
        assert.equal((await (await bucket.get(activeKey)).json()).run_id,newRun.run_id);
        const hold=await (await bucket.get(prefix+"hold.json")).json();
        assert.deepEqual([hold.kind,hold.cursor,hold.index_page],["expired_reconciled",0,1]);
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
          await assert.rejects(runManualDiscoverCollection(env,contender),/manual_day_already_running/);
          assert.strictEqual(await bucket.get(activeKey),current);
        }
        assert.strictEqual(await bucket.get(edition),unchanged[0]); assert.strictEqual(await bucket.get(daily),unchanged[1]);
        return;
      }
      await handleDiscoverCatalogPgSyncQueue([{body:m,ack(){},retry(){assert.fail("unexpected retry");}}],env,[]);
    }
  }
  if(revoked){
    const seal=await (await bucket.get(prefix+"hold.json")).json();
    assert.deepEqual([seal.kind,seal.cursor,seal.index_page],["origin_authority_unavailable",0,1]);
    assert.equal(await bucket.get(prefix+"complete.json"),null);
    assert.equal(await bucket.get(prefix+"capture-0-index-1.json"),null);
    assert.deepEqual(calls,shorts.slice(0,12));
    assert.deepEqual(persisted,new Set([...direct,...resolved.slice(0,12)]));
    const firstCapture=await bucket.get(prefix+"capture-0.json");
    const firstSent=await bucket.get(prefix+"sent-0-0");
    assert.ok(firstCapture && firstSent);
    const fresh=request("2036",{issued_at:new Date().toISOString().replace(/\.\d+Z$/,"Z")});
    const currentHold=await bucket.get(prefix+"hold.json");
    await bucket.put(prefix+"hold.json",JSON.stringify({...seal,index_page:2}));
    await assert.rejects(runManualDiscoverCollection(env,fresh),/manual_terminal_checkpoint_unverified/);
    await bucket.put(prefix+"hold.json",await currentHold.text());
    const uncertain=prefix+"sent-0-index-1-0";
    await bucket.put(uncertain,"not proven clean");
    await assert.rejects(runManualDiscoverCollection(env,fresh),/manual_terminal_checkpoint_unverified/);
    await bucket.delete(uncertain);
    assert.equal(samples,1);
    assert.equal(await runManualDiscoverCollection(env,fresh),"awaiting_catalog");
    assert.equal(samples,2);
    assert.equal(await runManualDiscoverCollection(env,req),"denied");
    assert.strictEqual(await bucket.get(prefix+"capture-0.json"),firstCapture);
    assert.strictEqual(await bucket.get(prefix+"sent-0-0"),firstSent);
    assert.strictEqual(await bucket.get(edition),unchanged[0]);assert.strictEqual(await bucket.get(daily),unchanged[1]);
    return;
  }
  const complete=await (await bucket.get(prefix+"complete.json")).json();
  assert.deepEqual([complete.acknowledged,complete.observed,complete.paid_dispatches,complete.published_by_this_run],
    [46,46,0,false]);
  assert.deepEqual(persisted,new Set([...direct,...resolved]));
  assert.equal(rows.size,3); assert.equal(samples,1); assert.deepEqual(calls,shorts);
  assert.strictEqual(await bucket.get(edition),unchanged[0]);assert.strictEqual(await bucket.get(daily),unchanged[1]);
});
