import assert from "node:assert/strict";
import {test} from "node:test";
import worker,{setClerkJwtVerifierForTests,setContainerFetchForTests} from "../index.ts";

test("existing billing-owner receipt uses only the exact direct committed partner",async t=>{
  const path="/v1/users/session/owner", host="https://example.invalid", artifact="e".repeat(64);
  const actorA="user_fixtureA",actorB="user_fixtureB";
  const tokens=new Map([["fixture-a",actorA],["fixture-b",actorB]]);
  let calls=0, wrongOwner=false, wrongArtifact=false;
  setClerkJwtVerifierForTests(async token=>{
    const sub=tokens.get(token);
    return sub?{ok:true,sub}:{ok:false,reason:"invalid"};
  });
  setContainerFetchForTests(async request=>{
    calls++;
    assert.equal(request.url,host+path);
    assert.equal(request.method,"GET");
    assert.equal(request.headers.get("X-ReaderPod-Expected-Django-Artifact"),artifact);
    for (const key of ["X-Worker-Secret","X_Worker_Secret","X-ReaderPod-Api-User-Id","X_ReaderPod_Api_User_Id"]){
      assert.equal(request.headers.get(key),null);
    }
    const token=request.headers.get("Authorization")?.slice(7);
    const account=tokens.get(token);
    assert(account);
    const owner_handle="rp_owner_"+(account===actorA?"a":"b").repeat(64);
    return Response.json({policy:"readerpod-identity-v1",owner_handle,
      billing_identity:wrongOwner?actorA:account,unexpected_owner_email:"fixture-should-not-escape"},
      {headers:{"Cache-Control":"private, no-store","X-ReaderPod-Django-Artifact":wrongArtifact?"d".repeat(64):artifact}});
  });
  t.after(()=>{setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);});
  const env={RELEASE_PAIR_MODE:"artifact-v1",RELEASE_EXPECTED_DJANGO_ARTIFACT:artifact};
  const send=(owner,p=path,method="GET")=>worker.fetch(new Request(host+p,{method,headers:{
    ...(owner?{Authorization:"Bearer "+owner}:{}),"X-Worker-Secret":"spoof","X_ReaderPod_Api_User_Id":"spoofed",
  }}),env,{waitUntil(){}});
  assert.equal((await send(null)).status,401);
  assert.equal((await send("fixture-a",path+"?owner="+actorB)).status,401);
  assert.equal((await send("fixture-a",path,"POST")).status,401);
  assert.equal(calls,0);
  for(const [token,actor] of tokens){
    const reply=await send(token);
    assert.equal(reply.status,200);
    assert.equal(reply.headers.get("Cache-Control"),"private, no-store");
    assert.equal(reply.headers.get("Referrer-Policy"),"no-referrer");
    const dto=await reply.json();
    assert.deepEqual(Object.keys(dto).sort(),["billing_identity","owner_handle","policy"]);
    assert.equal(dto.billing_identity,actor);
  }
  wrongOwner=true;
  assert.equal((await send("fixture-b")).status,503);
  wrongOwner=false; wrongArtifact=true;
  assert.equal((await send("fixture-a")).status,503);
  assert.equal(calls,4);
});
