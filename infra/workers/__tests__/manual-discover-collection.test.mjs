import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { createHash, randomUUID } from "node:crypto";
import worker from "../index.ts";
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
function github(url, expectedActor=actor) {
  const match=url.match(/^https:\/\/api\.github\.com\/repos\/alexj11324\/readerpod\/actions\/runs\/(\d+)(.*)$/);
  if(!match) return null;
  if(match[2]) {
    return Response.json({jobs:[{name:"collect",steps:[{
      name:"Verify approved main run and submit one existing-queue request",status:"in_progress",
    }]}]});
  }
  const identity={id:Number(expectedActor)};
  return Response.json({id:Number(match[1]),head_sha:revision,head_branch:"main",event:"workflow_dispatch",
    path:".github/workflows/readerpod-manual-discover-collect.yml",created_at:issued,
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

test("immediate manual run keeps completed daily and edition untouched; 51 rows, durable receipts and no repeats",async t=>{
  const {env,bucket,queued}=fixture(), origin="https://publisher.example.org", feed=origin+"/rss.xml";
  const req=process.env.READERPOD_TEST_EXACT_MANUAL_PRODUCER === "1"
    ? JSON.parse(execFileSync("python3",[
        "-B",fileURLToPath(new URL("../../../scripts/readerpod-manual-discover-producer-smoke.py",import.meta.url)),"--body",
      ],{env:{...process.env,MANUAL_FIXTURE_TIME:issued},encoding:"utf8"}))
    : request();
  assert.deepEqual(req,request());
  const prefix="discover/manual-collection/v1/"+req.day+"/"+req.run_id+"/";
  const oldDay="discover/acquisition/v1/"+today()+"/complete.json", edition="discover/publication/v1/current.json";
  await bucket.put(oldDay,'{"completed":true}');
  await bucket.put(edition,JSON.stringify({automated:true,items:[],original:true,generated_at:issued,run_completed_at:issued}));
  const before=[await bucket.get(oldDay),await bucket.get(edition)];
  let origins=0, posts=0, delivered=0;
  const source={slug:"case-source",name:"Fixture journals",domain:"publisher.example.org",feed_url:feed,
    is_active:true,is_withdrawn:false,kind:"publisher",adapter:"rss",daily_candidate_budget:10};
  let permitOrigin;
  const waitForOrigin=new Promise(resolve=>{permitOrigin=resolve;});
  let entered;
  const startedOrigin=new Promise(resolve=>{entered=resolve;});
  t.mock.method(globalThis,"fetch",async (input, init)=>{
    const u=String(input.url||input);
    const proof=github(u);
    if(proof) return proof;
    if (u===env.BACKEND_ORIGIN+"/v1/discover/catalog/source-directory" ||
        u===env.BACKEND_ORIGIN+"/v1/discover/catalog/source-states") return Response.json({sources:[source]});
    if (u===env.BACKEND_ORIGIN+"/v1/discover/catalog/upsert-batch"){
      const data=JSON.parse(init.body);posts++;delivered+=data.items.length;
      assert.deepEqual(data.sources,[]);
      assert.ok(data.items.every(i=>i.manual_feed_url===feed));
      assert.ok(!data.run && data.sync_key.startsWith("free-refresh:manual:"+req.run_id));
      return Response.json({ok:true,items_upserted:data.items.length,blocked_items:0,skipped_items:0});
    }
    assert.equal(u,feed);
    origins++;entered();await waitForOrigin;
    const date=new Date().toUTCString();
    return new Response("<rss><channel><title>Research Journal</title>"+
      Array.from({length:51},(_,i)=>"<item><title>Verified open public science report number "+i+"</title><link>"+origin+
        "/stories/item-"+i+"</link><description>Long-form background about clinical research and the observable natural world.</description>"+
        "<pubDate>"+date+"</pubDate></item>").join("")+"</channel></rss>",{
      headers:{"content-type":"application/rss+xml"}});
  });
  const beforeRefresh=bucket.records.size;
  const refresh=await worker.fetch(new Request("https://api.example/v1/discover/feed?refresh=1"),{
    ...env,DISCOVER_AUTOMATIC_READING:"true",DISCOVER_PUBLIC_READING:"true",
  }, {waitUntil(){}});
  assert.ok([200,503].includes(refresh.status));
  assert.equal(bucket.records.size,beforeRefresh);
  assert.equal(origins,0);
  assert.deepEqual(queued,[]);
  let starterAck=0, starterRetries=0;
  const task=worker.queue({queue:"readerpod-import-jobs",messages:[{
    body:req,attempts:1,ack(){starterAck++;},retry(){starterRetries++;},
  }]},env,{waitUntil(){}});
  await startedOrigin;
  await assert.rejects(runManualDiscoverCollection(env,req),/manual_step_busy/);
  await assert.rejects(runManualDiscoverCollection(env,request("2002")),/manual_day_already_running/);
  permitOrigin();
  await task;
  assert.equal(starterAck,1);
  assert.equal(starterRetries,0);
  assert.equal((await (await bucket.get(prefix+"capture-0.json")).json()).items.length,51);
  assert.equal(await bucket.get(prefix+"position.json"),null);
  await resumeManualDiscoverCollection(env);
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
  assert.strictEqual(await bucket.get(oldDay),before[0]);
  assert.strictEqual(await bucket.get(edition),before[1]);
  assert.equal(await runManualDiscoverCollection(env,req),"complete");
  assert.equal(await runManualDiscoverCollection(env,request("2002",{run_id:req.run_id})),"denied");
  assert.equal(origins,1);
});
