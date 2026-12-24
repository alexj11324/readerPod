import test from "node:test";
import assert from "node:assert/strict";
import { generateKeyPairSync, sign } from "node:crypto";
import { readFileSync } from "node:fs";
import { resetClerkJwksCacheForTests } from "../integrations.ts";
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

test("the ordinary production native setup uses only the pinned production Clerk instance", async t => {
  const { vars: env } = JSON.parse(readFileSync(new URL("../../wrangler.jsonc", import.meta.url), "utf8"));
  const issuer = "https://clerk.getreaderpod.app", jwks = issuer + "/.well-known/jwks.json";
  assert.equal(env.CLERK_ISSUER, issuer);
  assert.equal(env.CLERK_JWKS_URL, jwks);

  const keys = generateKeyPairSync("rsa", { modulusLength: 2048 });
  const fixtureJwk = { ...keys.publicKey.export({ format: "jwk" }), kid: "readerpod-fixture", alg: "RS256", use: "sig" };
  const base64 = value => Buffer.from(JSON.stringify(value)).toString("base64url");
  function bearer(iss) {
    const claims = { iss, sub: "fixture-readerpod-owner", sid: "fixture-readerpod-session",
      exp: Math.floor(Date.now() / 1000) + 60 };
    const signed = base64({ alg: "RS256", kid: fixtureJwk.kid }) + "." + base64(claims);
    return "Bearer " + signed + "." + sign("RSA-SHA256", Buffer.from(signed), keys.privateKey).toString("base64url");
  }
  let fetches = 0, forwarded = 0, forwardedBearer;
  resetClerkJwksCacheForTests();
  t.mock.method(globalThis, "fetch", async url => {
    ++fetches;
    assert.equal(String(url), jwks, "All network I/O must be intercepted at the pinned public-key location");
    return Response.json({ keys: [fixtureJwk] });
  });
  setContainerFetchForTests(async request => {
    ++forwarded;
    forwardedBearer = request.headers.get("Authorization");
    assert.equal(request.headers.get("X-ReaderPod-Onboarding"), "account-v1");
    assert.equal(new URL(request.url).pathname, "/v1/users/session/initialize");
    assert.equal(request.headers.get("X-ReaderPod-Expected-Django-Artifact"), null);
    return Response.json({ policy: "readerpod-account-v1", ready: true }, { headers: {
      "Cache-Control": "private, no-store", "X-ReaderPod-Native-Setup": "readerpod-native-setup-v1",
      ...(forwarded === 1 ? {"X-ReaderPod-Account-Created":"true"} : {}),
    } });
  });
  t.after(() => { resetClerkJwksCacheForTests(); setContainerFetchForTests(null); });

  const initialize = authorization => worker.fetch(new Request("https://readerpod.invalid/v1/users/session/initialize", {
    method: "POST", headers: { Authorization: authorization, "Content-Type": "application/json", "X-ReaderPod-Onboarding": "account-v1" }, body: "{}",
  }), env, { waitUntil() {} });

  for (const development of ["https://relaxed-oriole-2742.clerk.accounts.dev", "https://other.clerk.accounts.dev"]) {
    const denied = await initialize(bearer(development));
    assert.equal(denied.status, 401);
    assert.equal(denied.headers.get("Cache-Control"), "private, no-store");
  }
  assert.deepEqual({ fetches, forwarded }, { fetches: 0, forwarded: 0 });

  const signedFixture = bearer(issuer);
  const ready = await initialize(signedFixture);
  assert.equal(ready.status, 200);
  assert.deepEqual(await ready.json(), { policy: "readerpod-account-v1", ready: true });
  assert.equal(forwardedBearer, signedFixture);
  assert.equal(ready.headers.get("X-ReaderPod-Account-Created"), "true");
  assert.deepEqual({ fetches, forwarded }, { fetches: 1, forwarded: 1 });
  const retry = await initialize(signedFixture);
  assert.equal(retry.status, 200);
  assert.equal(retry.headers.get("X-ReaderPod-Account-Created"), null);
});
