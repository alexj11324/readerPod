import assert from "node:assert/strict";
import {test} from "node:test";
import worker, {setClerkJwtVerifierForTests,setContainerFetchForTests} from "../index.ts";

const path="/v1/discover/preferences/commands-v1";
const origin="https://fixture.invalid";
const artifact="a".repeat(64);
const secret="synthetic-preference-fixture";
const owner="synthetic-reader-a";
const replyHeaders={"Cache-Control":"private, no-store","Vary":"Authorization","X-ReaderPod-Django-Artifact":artifact};

test("signed typed preferences prove one exact owner/mount before any command", async t=>{
  const calls=[];
  let exactArtifact=artifact;
  setClerkJwtVerifierForTests(async token=>token==="fixture-access" ? {ok:true,sub:owner} : {ok:false, reason:"invalid"});
  setContainerFetchForTests(async req=>{
    calls.push(req);
    assert.equal(req.url,origin+path);
    assert.equal(req.headers.get("X-Worker-Secret"),secret);
    assert.equal(req.headers.get("X-ReaderPod-Api-User-Id"),owner);
    assert.equal(req.headers.get("X-ReaderPod-Expected-Django-Artifact"),artifact);
    assert.match(req.headers.get("X-ReaderPod-Preference-Proof-V1"),/^\d+\.[a-f0-9]{64}$/);
    assert.equal(req.headers.get("X_ReaderPod_Preference_Proof_V1"),null);
    assert.equal(req.headers.get("Authorization"),null);
    return Response.json({policy:"owner-preferences-v1",revision:0,reset_epoch:"00000000-0000-0000-0000-000000000000"},
      {headers:{...replyHeaders,"X-ReaderPod-Django-Artifact":exactArtifact}});
  });
  t.after(()=>{setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);});
  const env={WORKER_SHARED_SECRET:secret,RELEASE_PAIR_MODE:"artifact-v1",RELEASE_EXPECTED_DJANGO_ARTIFACT:artifact};
  function call(pathname=path, token=null, method="GET", body) {
    return worker.fetch(new Request(origin+pathname,{method,headers:{
      ...(token?{Authorization:"Bearer "+token}:{}),
      "X-Worker-Secret":"forged","X_ReaderPod_Preference_Proof_V1":"forged",
      "X-ReaderPod-Api-User-Id":"synthetic-unrelated-owner",
    },...(body?{body}:{} )}),env,{waitUntil(){}});
  }
  assert.equal((await call()).status,401);
  assert.equal((await call(path,"fixture-invalid")).status,401);
  assert.equal((await call(path+"?actor=wrong","fixture-access")).status,400);
  assert.equal((await call(path,"fixture-access","POST","{}")).status,422);
  assert.equal(calls.length,0);
  assert.equal((await call(path,"fixture-access")).status,200);
  exactArtifact="b".repeat(64);
  const mismatch=await call(path,"fixture-access");
  assert.equal(mismatch.status,503);
  assert.match(mismatch.headers.get("Cache-Control"),/private, no-store/i);
  assert.equal(calls.length,2);
});
