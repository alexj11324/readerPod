import assert from "node:assert/strict";
import {test} from "node:test";
import {handleDiscoverFeed,handleDiscoverRelated,handleDiscoverSectionPage} from "../discover.ts";
import {createReaderPodWorker,setClerkJwtVerifierForTests,setContainerFetchForTests} from "../index.ts";
import {directOwnerReply} from "./fixtures/direct-home.mjs";
const base="https://fixture.invalid";
test("cold ordinary guest/signed/pull/section/related report typed unavailable without collection",async t=>{
 let egress=0,writes=0,queues=0,projections=0;
 t.mock.method(globalThis,"fetch",async()=>{egress++;throw Error("external disabled");});
 for(const automatic of ["false","true"]){
  const env={DISCOVER_AUTOMATIC_READING:automatic,DISCOVER_PUBLIC_READING:"true",CONTENT_BUCKET:{
    async get(){return null;},async put(){writes++;},async list(){return {objects:[],truncated:false};}},
   IMPORT_QUEUE:{async send(){queues++;}}};
  const ctx={waitUntil(){}};
  const prove=async(response)=>{assert.equal(response.status,503);
    assert.match(response.headers.get("Cache-Control"),/no-store/);
    assert(!Object.hasOwn(await response.json(),"sections"),"not an empty edition");};
  const home=(suffix="",headers={})=>handleDiscoverFeed(new Request(base+"/v1/discover/feed"+suffix,{headers}),env,ctx,
      headers.Authorization?async()=>{projections++;throw Error("should not run fallback");}:undefined);
  await prove(await home());
  await prove(await home("?refresh=1"));
  await prove(await home("?user_id=fixture-synthetic",{Authorization:"Bearer fixture"}));
  await prove(await handleDiscoverSectionPage(new Request(base+"/v1/discover/sections/top_picks"),"top_picks",env,ctx));
  await prove(await handleDiscoverRelated(new Request(base+"/v1/discover/related?title=example"),env,ctx));
  const forbidden=await createReaderPodWorker().fetch(new Request(base+"/v1/discover/feed?refresh=catalog"),env,ctx);
  assert.equal(forbidden.status,401);
 }
 assert.deepEqual([egress,writes,queues,projections],[0,0,0,0]);
});
test("valid held empty publication is ordinary empty, not authority unavailable",async t=>{
 t.mock.method(globalThis,"fetch",async()=>assert.fail("no external fetch for true empty"));
 const stamp=new Date().toISOString();
 const snapshot={version:1,automated:true,items:[],generated_at:stamp,run_completed_at:stamp,
   daily_run_date:stamp.slice(0,10),item_count:0,source_count:0,synced_sources:0,failed_sources:[]};
 const env={DISCOVER_AUTOMATIC_READING:"true",DISCOVER_PUBLIC_READING:"true",WORKER_SHARED_SECRET:"isolated",CONTENT_BUCKET:{
    async get(key){return key==="discover/publication/v1/current.json"?{json:async()=>snapshot}:null;},
    async put(){assert.fail("no write");},async list(){return {objects:[],truncated:false};}},
    IMPORT_QUEUE:{async send(){assert.fail("no enqueue");}}};
 setClerkJwtVerifierForTests(async()=>({ok:true,sub:"true-empty-owner-fixture"}));
 let projections=0;
 setContainerFetchForTests(async req=>{
   projections++;
   assert.equal(req.headers.get("X-ReaderPod-Discover-Window"),null);
   return directOwnerReply(req);
 });
 t.after(()=>{setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);});
 const r=await createReaderPodWorker().fetch(new Request(base+"/v1/discover/feed",{
   headers:{Authorization:"Bearer clerk-fixture-empty"},
 }),env,{waitUntil(){}});
 assert.equal(projections,1);
 assert.equal(r.status,200);
 const out=await r.json();
 assert.equal(out.item_count,0);assert.equal(out.catalog_synced_at,stamp);
 assert(out.sections.every(section=>!section.cards.length));
 assert.deepEqual(out.home_scan,{state:"end",next_cursor:null});
});
