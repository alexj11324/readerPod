import { linkedReceiptForSyntheticActor } from "./fixtures/verified-product.mjs";
import assert from "node:assert/strict";
import {test} from "node:test";
import worker,{setClerkJwtVerifierForTests,setContainerFetchForTests} from "../index.ts";
import {readingDigest} from "../public-reading.ts";

test("committed private reading replay does not recrawl, recheck eligibility, or send a second mutation", async t=>{
  const requestPath="/v1/discover/reading-events";
  const internal="/v1/discover/reading-receipts-v1";
  const route="https://fixture.invalid";
  const artifact="a".repeat(64);
  const start={event_type:"valid_read",dwell_seconds:31,session_id:"0568c2fa-ac4d-4afc-82ec-601d5822163e",
    item_url:"https://journal.example.org/exact-work",occurred_at:"2026-12-15T23:00:05.000Z",publication_version:"b".repeat(64)};
  const calls=[];
  let wrongEcho=false, lookupAvailable=true;
  setClerkJwtVerifierForTests(async token=> /^fixture-[ab]$/.test(token) ? {ok:true,sub:token} : {ok:false,reason:"invalid"});
  setContainerFetchForTests(async req=>{
    const actor=req.headers.get("X-ReaderPod-Api-User-Id");
    if(new URL(req.url).pathname==="/v1/internal/users/session/initialize-v1"){
      assert.ok(["fixture-a","fixture-b"].includes(actor));
      return linkedReceiptForSyntheticActor(req,{actor,artifact:artifact,secret:"synthetic-read"});
    }
    calls.push(actor);
    assert.equal(new URL(req.url).pathname,internal+"/lookup");
    assert.equal(new URL(req.url).search,"");
    assert.equal(req.headers.get("X-ReaderPod-Discover-Window"),readingDigest(start.item_url));
    assert.equal(req.headers.get("X-ReaderPod-Expected-Django-Artifact"),artifact);
    const incoming=await req.json();
    assert.equal(incoming.session_id,start.session_id);
    if (!lookupAvailable) return new Response(null,{status:404});
    return Response.json({
      session_id:incoming.session_id,publication_version:wrongEcho?"e".repeat(64):incoming.publication_version,
      status:actor==="fixture-b"?"missing":incoming.publication_version===start.publication_version?"matched":"conflict",
    },{status:200,headers:{"X-ReaderPod-Django-Artifact":artifact,"X-ReaderPod-Discover-Policy":"completed-v3"}});
  });
  t.after(()=>{setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);});
  t.mock.method(globalThis,"fetch",async()=>assert.fail("no external request"));
  const env={WORKER_SHARED_SECRET:"synthetic-read",RELEASE_PAIR_MODE:"artifact-v1",RELEASE_EXPECTED_DJANGO_ARTIFACT:artifact,
    DISCOVER_PUBLIC_READING:"true",DISCOVER_AUTOMATIC_READING:"true",CONTENT_BUCKET:{
      async get(){assert.fail("no stored body or publication check on exact replay");},
      async head(){assert.fail("no body HEAD");},async list(){assert.fail("no body LIST");},
    }};
  const send=(path=requestPath,token="fixture-a",body=start)=>
    worker.fetch(new Request(route+path,{method:"POST",headers:token?{Authorization:"Bearer "+token}:{},
      body:JSON.stringify(body)}),env,{waitUntil(){}});
  assert.equal((await send(requestPath,null)).status,401);
  assert.equal((await send(internal)).status,404);
  assert.equal((await send(internal+"/lookup")).status,404);
  assert.equal(calls.length,0);
  for (let i=0;i<2;i++){
    const response=await send();
    assert.equal(response.status,202);
    assert.equal((await response.json()).publication_version,start.publication_version);
  }
  assert.equal((await send(requestPath,"fixture-b")).status,503,"no edition/write proof for a different owner");
  assert.equal((await send(requestPath,"fixture-a",{...start,publication_version:"c".repeat(64)})).status,409);
  wrongEcho=true;
  assert.equal((await send()).status,503);
  wrongEcho=false;
  lookupAvailable=false;
  assert.equal((await send()).status,503,"old Django not equivalent");
  assert.deepEqual(calls,["fixture-a","fixture-a","fixture-b","fixture-a","fixture-a","fixture-a"]);
});
