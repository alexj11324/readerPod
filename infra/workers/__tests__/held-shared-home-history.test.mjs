import {test} from "node:test";
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import worker,{setClerkJwtVerifierForTests,setContainerFetchForTests} from "../index.ts";
import {directOwnerReply} from "./fixtures/direct-home.mjs";
import {readingDigest,readingKey,PUBLISHED_READING_KEY} from "../public-reading.ts";
const now=new Date(),stamp=now.toISOString(), day=stamp.slice(0,10);
const id=i=>`00000000-0000-4000-8000-${String(i).padStart(12,"0")}`;
function item(i,age,title){
 const source_name="Synthetic Publisher",source_domain="publisher-"+i+".example.org",content_kind="article";
 const body={content_kind,domain:source_domain,evidence_level:"metadata_only",source:source_name,title};
 return {id:id(i),catalog_source_id:id(500+i),source_id:id(500+i),source_slug:"fixture-publisher-"+i,source_name,source_domain,title,summary:"Short fixture text",
   canonical_url:`https://${source_domain}/world/2026/dec/15/fixture-${i}`,published_at:new Date(now.getTime()-age*86400_000).toISOString(),
   discovered_at:new Date(now.getTime()-86400_000).toISOString(),topics:["world"],content_kind,quality_weight:1,jev_assessed:true,jev_assessed_at:stamp,
   jev_triage_action:"pass",jev_content_format:"standalone_essay_or_report",jev_evidence_level:"metadata_only",
   jev_evidence_hash:createHash("sha256").update(JSON.stringify(body)).digest("hex")};
}
test("shared published cohort includes old and current, but independently read history suppresses old for signed owner",async t=>{
 const young=item(1,0,"Synthetic current public reading"),old=item(2,600,"Synthetic archive public reading");
 const rows=[young,old,...Array.from({length:22},(_,i)=>item(10+i,2,"Synthetic other work "+i))];
 const snapshot={version:1,automated:true,items:rows,generated_at:stamp,run_completed_at:stamp,daily_run_date:day,
   item_count:rows.length,source_count:rows.length,synced_sources:rows.length,failed_sources:[]};
 let requests=0,heads=0,lists=0,dropOld=false,outage=false;
 const examined=[];
 t.mock.method(globalThis,"fetch",async(target,opts)=>{
   requests++;
   assert.equal(new URL(target).pathname,"/v1/discover/catalog/reading-candidates");
   assert.equal(new Headers(opts.headers).get("x-worker-secret"),"fixture-only");
   const args=JSON.parse(opts.body);assert.equal(args.lane,"verify");examined.push(args.ids);
   if(outage)return new Response(null,{status:503});
   const items=rows.filter(x=>args.ids.includes(x.id)&&!(dropOld&&x===old));
   return Response.json({items,scanned:items.length,next_cursor:""});
 });
 const env={DISCOVER_AUTOMATIC_READING:"true",DISCOVER_PUBLIC_READING:"true",BACKEND_ORIGIN:"https://fixture.invalid",
   WORKER_SHARED_SECRET:"fixture-only",CONTENT_BUCKET:{
     async get(key){return key===PUBLISHED_READING_KEY?{json:async()=>snapshot}:null;},
     async head(key){heads++;return {key,uploaded:now};},
     async list(){lists++;assert.fail("no proof namespace scans");},
     async put(){assert.fail("no request-side writes");},
   },IMPORT_QUEUE:{async send(){assert.fail("no acquisition or personal model dispatch");}}};
 setClerkJwtVerifierForTests(async token=>({ok:true,sub:token}));
 setContainerFetchForTests(async req=>{
   if(new URL(req.url).pathname.endsWith("viewport-history")){
     const raw=await req.text(),body=JSON.parse(raw);
     const selected=body.cards.map((_,i)=>i);
     const tail=[...body.preceding,...body.cards.map(c=>readingDigest("discover-publisher:"+c.publisher).slice(0,32))].slice(-19);
     return Response.json({protocol:body.protocol,window:readingDigest(raw),selected,tail},
       {headers:{"Cache-Control":"private, no-store"}});
   }
   const keys=req.headers.get("X-ReaderPod-Discover-Window")?.split(",")??[];
   const position=keys.indexOf(readingDigest(old.canonical_url));
   assert(position>=0);
   return directOwnerReply(req,{meaningful:req.headers.get("Authorization").endsWith("owner-one")?String(position):"-"});
 });
 t.after(()=>{setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);});
 const ctx={waitUntil(){}};
 const route="https://gateway.invalid/v1/discover/feed?limit_per_section=20";
 const load=(token)=>worker.fetch(new Request(route,{headers:token?{Authorization:"Bearer "+token}:{}}),env,ctx);
 assert.equal((await load()).status,401);
 assert.equal(requests,0);
 async function signed(token){
   const r=await load(token);
   assert.equal(r.status,200);
   const b=await r.json();
   assert.equal(b.home_history_policy,"meaningful-v1");
   return new Set(b.sections.flatMap(x=>x.cards).map(x=>x.canonical_url));
 }
 const b=await signed("synthetic-owner-two");
 assert(b.has(young.canonical_url)&&b.has(old.canonical_url));
 const first=await signed("synthetic-owner-one");
 assert(first.has(young.canonical_url)&&!first.has(old.canonical_url));
 assert(examined[0].includes(old.id)&&!examined[1].includes(old.id));
 dropOld=true;
 const after=await signed("synthetic-owner-two");
 assert(after.has(young.canonical_url)&&!after.has(old.canonical_url));
 assert.equal(requests,3,"one current source authority lookup per signed Home");
 outage=true;
 const unavailable=await load("synthetic-owner-one");
 assert.equal(unavailable.status,503);
 assert.deepEqual(await unavailable.json(),{code:"discover_selection_unavailable"});
 outage=false;
 assert.deepEqual(await signed("synthetic-owner-one"),first);
 assert.equal(requests,5);
 assert(heads>0);
 assert.equal(lists,0);
});
