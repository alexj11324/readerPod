import {test} from "node:test";
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {handleDiscoverFeed} from "../discover.ts";
import worker,{setClerkJwtVerifierForTests,setContainerFetchForTests} from "../index.ts";
import {directOwnerReply} from "./fixtures/direct-home.mjs";
import {readingDigest,readingKey,PUBLISHED_READING_KEY} from "../public-reading.ts";
const now=new Date(),stamp=now.toISOString(), day=stamp.slice(0,10);
const id=i=>`00000000-0000-4000-8000-${String(i).padStart(12,"0")}`;
function item(i,age,title){
 const source_name="Synthetic Publisher",source_domain="journal-"+i+".example.org",content_kind="article";
 const body={content_kind,domain:source_domain,evidence_level:"metadata_only",source:source_name,title};
 return {id:id(i),catalog_source_id:id(500+i),source_id:id(500+i),source_slug:"fixture-publisher-"+i,source_name,source_domain,title,summary:"Short fixture text",
   canonical_url:`https://${source_domain}/world/2026/dec/15/fixture-${i}`,published_at:new Date(now.getTime()-age*86400_000).toISOString(),
   discovered_at:new Date(now.getTime()-86400_000).toISOString(),topics:["world"],content_kind,quality_weight:1,jev_assessed:true,jev_assessed_at:stamp,
   jev_triage_action:"pass",jev_content_format:"standalone_essay_or_report",jev_evidence_level:"metadata_only",
   jev_evidence_hash:createHash("sha256").update(JSON.stringify(body)).digest("hex")};
}
test("signed Home reaches 600-day qualified bodies with bounded windows; anonymous never accesses the pool",async t=>{
 const rows=Array.from({length:230},(_,i)=>item(i+1,i<210?0:600,`Synthetic row ${i+1}`));
 const kept=rows.slice(210);
 const live=new Set(kept.map(x=>readingKey(x.canonical_url)));
 const snapshot={version:1,automated:true,items:rows,generated_at:stamp,run_completed_at:stamp,daily_run_date:day,item_count:rows.length,source_count:1,synced_sources:1,failed_sources:[]};
 let checks=0, heads=0, fail=false;
 t.mock.method(globalThis,"fetch",async(target,opts)=>{
   assert.equal(new URL(target).pathname,"/v1/discover/catalog/reading-candidates");
   const args=JSON.parse(opts.body);checks++;assert(args.ids.length<=96);
   if(fail) return Response.json({}, {status:503});
   return Response.json({items:rows.filter(x=>args.ids.includes(x.id)),scanned:args.ids.length,next_cursor:""});
 });
 const env={DISCOVER_AUTOMATIC_READING:"true",DISCOVER_PUBLIC_READING:"true",BACKEND_ORIGIN:"https://fixture.invalid",WORKER_SHARED_SECRET:"fixture-only",COST_KILL_SWITCH:"true",
  CONTENT_BUCKET:{
   async get(key){return key===PUBLISHED_READING_KEY?{json:async()=>snapshot}:null;},
   async head(key){heads++;return live.has(key)?{key,uploaded:now}:null;},
   async list(){assert.fail("no namespace scan in negotiated guest");},
   async put(){assert.fail("no write");},
  }};
 setClerkJwtVerifierForTests(async token=>token==="clerk-fixture-valid-owner" ? {ok:true,sub:"historical-fixture"} : {ok:false,reason:"invalid"});
 setContainerFetchForTests(async request=>{
   if(new URL(request.url).pathname==="/v1/discover/feed")return directOwnerReply(request);
   assert.equal(new URL(request.url).pathname,"/v1/discover/catalog/viewport-history");
   const raw=await request.text(),body=JSON.parse(raw);
   const selected=Array.from({length:body.cards.length},(_,i)=>i);
   const tail=[...body.preceding,...selected.map(i=>readingDigest("discover-publisher:"+body.cards[i].publisher).slice(0,32))].slice(-19);
   return Response.json({protocol:body.protocol,window:readingDigest(raw),selected,tail},
     {headers:{"Cache-Control":"private, no-store"}});
 });
 t.after(()=>{setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);});
 const req=(token, credential, topics="")=>new Request("https://gateway.invalid/v1/discover/feed?limit_per_section=20"+topics,{
  headers:{...token&&{"X-ReaderPod-Discover-Scan":token},...credential&&{Authorization:"Bearer clerk-fixture-valid-owner"}}
 });
 assert.equal((await handleDiscoverFeed(req("start.lossless","fixture"),env)).status,503);
 const ctx={waitUntil(){}};
 const ordinary=await worker.fetch(req(null),env,ctx);
 assert.equal(ordinary.status,401);
 assert.equal(checks,0);
 let cursor="start.lossless";let firstContinuation;const got=new Set();
 for(let page=0;page<100&&cursor;page++){
   const mounted=()=>worker.fetch(req(cursor,true),env,ctx);
   if(page===1){
     fail=true;const retry=await mounted();fail=false;
     assert.equal(retry.status,503);assert.deepEqual(await retry.json(),{code:"discover_selection_unavailable"});
   }
   const res=await mounted();
   assert.equal(res.status,200);
   const b=await res.json();assert(b.home_scan);
   for(const row of b.sections.flatMap(s=>s.cards))got.add(row.canonical_url);
   assert(b.item_count<=96);
   assert.equal(b.home_scan.state,b.home_scan.next_cursor?"more":"end");
   cursor=b.home_scan.next_cursor;
   if(page===0)firstContinuation=cursor;
 }
 assert(firstContinuation);
 const previous=checks;
 assert.equal((await worker.fetch(req(firstContinuation,false),env,ctx)).status,401);
 assert.equal((await worker.fetch(req(firstContinuation,true,"&topics=changed"),env,ctx)).status,400);
 assert.equal(checks,previous);
 assert.equal(cursor,null);assert.deepEqual(got,new Set(kept.map(x=>x.canonical_url)));
 assert(checks>1);assert(heads>0&&heads<=rows.length);
});
