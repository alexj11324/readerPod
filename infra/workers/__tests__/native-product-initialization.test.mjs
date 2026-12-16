import test from "node:test";
import assert from "node:assert/strict";
import worker, { setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";

test("native setup is bearer-only and trusts the exact paired artifact and receipt", async t => {
  const route="https://readerpod.invalid/v1/users/session/initialize";
  const artifact="a".repeat(64), env={RELEASE_PAIR_MODE:"artifact-v1",RELEASE_EXPECTED_DJANGO_ARTIFACT:artifact};
  const bearer="Bearer fixture.native.signed";
  const expected={policy:"readerpod-account-v1",ready:true};
  const protocol="readerpod-native-setup-v1";
  let verifyCalls=0, containerCalls=0, sentArtifact=artifact, reported=artifact;
  let receipt=expected, upstream=200, marker=protocol, responseCache="private, no-store";
  setClerkJwtVerifierForTests(async token=>{
    verifyCalls++;
    return token==="fixture.native.signed"?{ok:true,sub:"fixture-legal-owner"}:{ok:false,reason:"token_expired"};
  });
  setContainerFetchForTests(async request=>{
    containerCalls++;
    assert.equal(request.headers.get("Authorization"),bearer);
    assert.equal(request.headers.get("X-ReaderPod-Expected-Django-Artifact"),sentArtifact);
    assert.equal(request.headers.get("X-ReaderPod-Native-Setup"),null);
    assert.equal(request.headers.get("Cookie"),null);
    assert.equal(await request.text(),"{}");
    return Response.json(receipt,{status:upstream, headers:{
      "Cache-Control":responseCache,
      ...(reported?{"X-ReaderPod-Django-Artifact":reported}:{}),
      ...(marker?{"X-ReaderPod-Native-Setup":marker}:{}),
    }});
  });
  t.after(()=>{setClerkJwtVerifierForTests(null);setContainerFetchForTests(null);});
  function send(authorization=bearer,{target=route,method="POST",body="{}",headers={},bindings=env}={}){
    return worker.fetch(new Request(target,{method,
      headers:{"Content-Type":"application/json",...(authorization?{Authorization:authorization}:{}),...headers},
      ...(method==="POST"?{body}:{})}),bindings,{waitUntil(){}});
  }
  for(const token of ["","Bearer fixture-personal-api-token"]){
    const response=await send(token);
    assert.equal(response.status,401);
    assert.equal(response.headers.get("Cache-Control"),"private, no-store");
    assert.equal(response.headers.get("Vary"),"Authorization");
  }
  assert.equal(verifyCalls,0);
  assert.equal((await send(bearer,{headers:{"X-ReaderPod-Api-User-Id":"fixture-other"}})).status,401);
  assert.equal((await send("Bearer fixture.native.expired")).status,401);
  assert.equal((await send(bearer,{method:"GET"})).status,405);
  assert.equal((await send(bearer,{body:'{"subject":"fixture-other"}'})).status,400);
  assert.equal((await send(bearer,{target:route+"?wrong=true"})).status,400);
  for (const bindings of [
    {RELEASE_PAIR_MODE:"artifact-v1"},
    {RELEASE_EXPECTED_DJANGO_ARTIFACT:artifact},
    {RELEASE_PAIR_MODE:""},
    {RELEASE_PAIR_MODE:"ignored",RELEASE_EXPECTED_DJANGO_ARTIFACT:artifact},
  ]) assert.equal((await send(bearer,{bindings})).status,503);
  assert.equal(containerCalls,0);

  const success=await send(bearer,{body:" { } ",headers:{Cookie:"fixture-cookie", "X-ReaderPod-Expected-Django-Artifact":"f".repeat(64)}});
  assert.equal(success.status,200);assert.deepEqual(await success.json(),expected);
  assert.equal(success.headers.get("X-ReaderPod-Django-Artifact"),null);
  assert.equal(success.headers.get("Cache-Control"),"private, no-store");
  assert.equal(success.headers.get("X-ReaderPod-Native-Setup"),null);
  reported="b".repeat(64);
  assert.equal((await send()).status,503);
  reported=artifact;receipt={...expected,other:"unexpected"};
  assert.equal((await send()).status,503);
  upstream=401;receipt={code:"old-format"};
  assert.deepEqual(await (await send()).json(),{code:"sign_in_required"});

  upstream=200;receipt=expected;sentArtifact=null;reported=null;marker=protocol;
  const ordinary=await send(bearer,{bindings:{},headers:{
    "X-ReaderPod-Native-Setup":protocol,"X-ReaderPod-Expected-Django-Artifact":"f".repeat(64),
  }});
  assert.equal(ordinary.status,200);assert.deepEqual(await ordinary.json(),expected);
  marker=null;
  assert.equal((await send(bearer,{bindings:{},headers:{"X-ReaderPod-Native-Setup":protocol}})).status,503);
  marker=protocol;responseCache="public, no-store";
  assert.equal((await send(bearer,{bindings:{}})).status,503);
});
