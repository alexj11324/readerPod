import { linkedReceiptForSyntheticActor } from "./fixtures/verified-product.mjs";
import assert from "node:assert/strict";
import {test} from "node:test";
import worker,{setClerkJwtVerifierForTests,setContainerFetchForTests} from "../index.ts";
import {currentBodyReceipt} from "../publication-body-receipt.ts";
import {PUBLISHED_READING_KEY,readingKey} from "../public-reading.ts";
import {servingFixture} from "./fixtures/serving-authority.mjs";

test("fresh receipt uses one held object once; proven committed replay uses no object or latest authority", async t=>{
  const now=Date.now(), stamp=new Date(now-1000).toISOString();
  const row={canonical_url:"https://journal.example.org/exact-work",source_domain:"journal.example.org",
    source_slug:"fixture",source_name:"Fixture Journal",content_kind:"article",title:"Synthetic proving receipt",
    summary:"Synthetic full-length summary of the verified current publication",published_at:stamp,discovered_at:stamp,
    jev_assessed_at:stamp,jev_assessed:true,jev_triage_action:"pass",jev_content_format:"standalone_essay_or_report",
    quality_weight:0.8,reading_time_minutes:8,topics:["history"]};
  const grant=servingFixture([row],"synthetic-read");
  const publication={automated:true,generated_at:stamp,run_completed_at:stamp,items:[row],synced_sources:1,version:1};
  const object={key:readingKey(row.canonical_url),etag:"fixture-etag",version:"fixture-version",
    size:7200,uploaded:new Date(now-2000)};
  const authorityArtifact="a".repeat(64);
  const path="/v1/discover/reading-events";
  const privatePath="/v1/discover/reading-receipts-v1";
  const owner="fixture-a", other="fixture-b";
  const pin=currentBodyReceipt(publication,row,object.key,object,owner);
  assert.match(pin,/^[a-f0-9]{64}$/);
  const start={event_type:"completion",dwell_seconds:45,session_id:"0568c2fa-ac4d-4afc-82ec-601d5822163e",
    item_url:row.canonical_url,occurred_at:new Date(now).toISOString(),publication_version:pin};
  let bodyGets=0,bodyOpens=0,snapshots=0,committed=null,mutations=0,lost=false;
  setClerkJwtVerifierForTests(async token=>[owner,other].includes(token)?{ok:true,sub:token}:{ok:false,reason:"invalid"});
  setContainerFetchForTests(async req=>{
    const target=new URL(req.url).pathname;
    const actor=req.headers.get("X-ReaderPod-Api-User-Id");
    if(new URL(req.url).pathname==="/v1/internal/users/session/initialize-v1"){
      assert.ok([owner,other].includes(actor));
      return linkedReceiptForSyntheticActor(req,{actor,artifact:authorityArtifact,secret:"synthetic-read"});
    }
    const body=await req.json();
    const hdr={"X-ReaderPod-Django-Artifact":authorityArtifact,"X-ReaderPod-Discover-Policy":"completed-v3"};
    if(target===privatePath+"/lookup"){
      const same=committed?.owner===actor && committed?.pin===body.publication_version;
      return Response.json({status:same?"matched":committed?.owner===actor?"conflict":"missing",
        session_id:body.session_id,publication_version:body.publication_version},{headers:hdr});
    }
    assert.equal(target,privatePath);
    assert.equal(actor,owner);
    assert.equal(body.publication_version,pin);
    mutations++;
    committed={owner:actor,pin:body.publication_version};
    if(!lost){lost=true;throw Error("synthetic lost response");}
    assert.fail("must recover instead of mutating again");
  });
  t.after(()=>{setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);});
  t.mock.method(globalThis,"fetch",grant.verify);
  const env={...grant.env,RELEASE_PAIR_MODE:"artifact-v1",RELEASE_EXPECTED_DJANGO_ARTIFACT:authorityArtifact,
    DISCOVER_PUBLIC_READING:"true",DISCOVER_AUTOMATIC_READING:"true",
    CONTENT_BUCKET:{
      async get(key){
        if(key===PUBLISHED_READING_KEY){snapshots++;return {json:async()=>publication};}
        if(key!==object.key) return null;
        bodyGets++;
        return {...object,async json(){
          bodyOpens++;
          return {canonical_url:row.canonical_url,access_state:"public_full",
            markdown_body:"Adequate fully authorized synthetic prose.",quality_signals:{word_count:600},
            blocks:Array.from({length:4},()=>({plain_text:"Synthetic prose paragraph ".repeat(20)}))};
        }};
      },async head(){assert.fail("unexpected head or second object");},async list(){assert.fail("no listing or recrawl");},
    }};
  const send=(token=owner,body=start)=>worker.fetch(new Request("https://fixture.invalid"+path,{method:"POST",
    headers:{Authorization:"Bearer "+token},body:JSON.stringify(body)}),env,{waitUntil(){}});
  assert.equal((await send()).status,503);
  assert.equal(mutations,1);
  assert.deepEqual([snapshots,bodyGets,bodyOpens,grant.calls.length],[1,1,1,1]);
  // The same committed observation survives a later authorization outage.
  grant.rows=[];
  const replay=await send();
  assert.equal(replay.status,202);
  assert.equal((await replay.json()).publication_version,pin);
  assert.deepEqual([snapshots,bodyGets,bodyOpens,grant.calls.length,mutations],[1,1,1,1,1]);
  assert.equal((await send(other)).status,409);
  assert.equal(bodyOpens,1,"foreign copied edition stops before opening object bytes");
  assert.equal(mutations,1);
  assert.equal((await send(owner,{...start,publication_version:"b".repeat(64)})).status,409);
});
