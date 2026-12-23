import assert from "node:assert/strict";
import { test } from "node:test";
import worker, { setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import { handleIntegrationsRoute } from "../integrations.ts";
import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";

const api="https://api.readerpod.invalid/v1/";
const secret="synthetic-secret-for-guard";
const workerAuth={"X-Worker-Secret":secret,"X-ReaderPod-User-Id":"actor-a"};
const auth={Authorization:"Bearer verified-j25-fixture-owner"};
function syntheticClerk(t) {
  setClerkJwtVerifierForTests(async token=>({ok:token==="verified-j25-fixture-owner",sub:"actor-a"}));
  t.after(()=>setClerkJwtVerifierForTests(null));
}
function withActiveOwnerProof(backend) {
  return async request => existingOwnerReceipt(request,auth.Authorization) ?? backend(request);
}
function request(path,body,extra=auth){
  return new Request(api+path,{method:"POST",headers:{...extra,"Content-Type":"application/json"},
    body:typeof body==="string"?body:JSON.stringify(body)});
}

async function rejected(response){
  assert.equal(response.status,410);
  assert.match(response.headers.get("Cache-Control"),/no-store/);
  const body=await response.json();
  assert.equal(body.code,"INTEGRATION_RETIRED");
  assert.equal(body.ok,false);
  assert.doesNotMatch(JSON.stringify(body),/receipt_version|delivery_id|synced_count|page_id|privately/);
}

for(const path of ["kindle/send","sync/notion","sync/notion/import","sync/%6Eotion/import/"]){
  test("retired direct route "+path+" has no reads, writes, mail or provider traffic",async t=>{
    syntheticClerk(t);
    let calls=0;
    const stop=async()=>{calls++;throw new Error("unexpected dispatch");};
    setContainerFetchForTests(stop);
    t.after(()=>setContainerFetchForTests(null));
    t.mock.method(globalThis,"fetch",stop);
    const env={WORKER_SHARED_SECRET:secret,EDGE_REQUIRE_AUTH:"true",EMAIL:{send:stop},CONTENT_BUCKET:{get:stop,put:stop},
      NOTION_API_BASE_URL:"https://example.invalid/legacy",KINDLE_SMTP_RELAY_URL:"https://example.invalid/relay"};
    const route="integrations/"+path;
    const unauthorized=await worker.fetch(request(route,"ignored",{}),env,{});
    assert.equal(unauthorized.status,401);
    const legacy={to:"fixture@kindle.com",title:"privately",html_content:"<p>Test</p>",
      api_key:"privately",database_id:"11111111-2222-4333-8444-555555555555",highlights:["A"]};
    // The same stale queue entry can be submitted again after an interrupted response.
    for(const payload of ["not valid JSON",legacy,legacy]){
      const req=request(route,payload,{...auth,"Idempotency-Key":"same-old-request"});
      await rejected(await worker.fetch(req,env,{}));
      assert.equal(req.bodyUsed,false);
    }
    assert.equal(calls,0);
  });
}

test("retired mail setup never substitutes welcome or sends, unrelated digest still works",async ()=>{
  const sent=[];
  const env={INTERNAL_WORKER_SECRET:secret,EMAIL:{send:async msg=>sent.push(msg)}};
  const body={to:"test@example.invalid",template:"kindle_setup",data:{kindleEmail:"fixture@kindle.com"}};
  assert.equal((await worker.fetch(request("email/send-template",body,{}),env,{})).status,401);
  await rejected(await worker.fetch(request("email/send-template",body,workerAuth),env,{}));
  assert.equal((await worker.fetch(new Request(api+"email/preview?template=kindle_setup"),env,{})).status,401);
  await rejected(await worker.fetch(new Request(api+"email/preview?template=kindle_setup",{headers:workerAuth}),env,{}));
  await rejected(await worker.fetch(request("email/send-template",body,workerAuth),{...env,EMAIL:undefined},{}));
  assert.equal(sent.length,0);
  const welcome=await worker.fetch(request("email/send-template",{to:body.to,template:"welcome",data:{userName:"QA",appUrl:"https://example.invalid"}},workerAuth),env,{});
  assert.equal(welcome.status,200);
  assert.equal(sent.length,1);
  const preview=await worker.fetch(new Request(api+"email/preview?template=reading_digest",{headers:workerAuth}),env,{});
  assert.equal(preview.status,200);
  assert.doesNotMatch(await preview.text(),/kindle|notion/i);
});

test("personal API token endpoints and CLI /v1/library alias are permanently retired with zero R2 or Django I/O",async t=>{
  syntheticClerk(t);
  let calls=0;
  const stop=async()=>{calls++;throw new Error("unexpected dispatch");};
  setContainerFetchForTests(stop);
  t.after(()=>setContainerFetchForTests(null));
  const env={ WORKER_SHARED_SECRET:secret, CONTENT_BUCKET:{ get:stop, put:stop, delete:stop } };

  // Unauthenticated and X-Worker-Secret bypass attempts fail closed with 401
  for (const [method, route, headers] of [
    ["GET", "integrations/tokens", {}],
    ["POST", "integrations/tokens", {}],
    ["DELETE", "integrations/tokens/tok_legacy_1", {}],
    ["GET", "library", {}],
    ["GET", "integrations/tokens", workerAuth],
    ["POST", "integrations/tokens", workerAuth],
    ["DELETE", "integrations/tokens/tok_legacy_1", workerAuth],
    ["GET", "library", { Authorization: "Bearer rp_live_legacy0123456789abcdef" }],
    ["GET", "library", { Authorization: "Bearer rp_pat_legacy0123456789abcdef" }],
  ]) {
    const resp = await worker.fetch(
      new Request(api + route, { method, headers, ...(method === "POST" ? { body: "{}" } : {}) }),
      env,
      {}
    );
    assert.equal(resp.status, 401, `${method} ${route} must fail closed with 401`);
    assert.match(resp.headers.get("Cache-Control") || "", /no-store/);
  }

  // Authenticated GET /v1/integrations/tokens -> 404 API_TOKENS_RETIRED (iOS 1.0.0 erasure safety)
  const getTokens = await worker.fetch(new Request(api + "integrations/tokens", { method: "GET", headers: auth }), env, {});
  assert.equal(getTokens.status, 404);
  assert.equal(getTokens.headers.get("Cache-Control"), "private, no-store");
  assert.equal((await getTokens.json()).code, "API_TOKENS_RETIRED");

  // Authenticated POST/DELETE /v1/integrations/tokens* -> 410 API_TOKENS_RETIRED
  const postTokens = await worker.fetch(request("integrations/tokens", { name: "old app", scopes: ["read"] }), env, {});
  assert.equal(postTokens.status, 410);
  assert.equal((await postTokens.json()).code, "API_TOKENS_RETIRED");

  const delTokens = await worker.fetch(new Request(api + "integrations/tokens/tok_legacy_1", { method: "DELETE", headers: auth }), env, {});
  assert.equal(delTokens.status, 410);
  assert.equal((await delTokens.json()).code, "API_TOKENS_RETIRED");

  // Direct handleIntegrationsRoute also enforces fail-closed 401 unauth / 404 GET / 410 POST
  assert.equal((await handleIntegrationsRoute(new Request(api + "integrations/tokens"), env)).status, 401);
  assert.equal((await handleIntegrationsRoute(new Request(api + "integrations/tokens", { headers: auth }), env)).status, 404);
  assert.equal((await handleIntegrationsRoute(request("integrations/tokens", { name: "old" }), env)).status, 410);

  // Authenticated GET /v1/library -> 410 CLI_API_RETIRED
  const cliLib = await worker.fetch(new Request(api + "library", { method: "GET", headers: auth }), env, {});
  assert.equal(cliLib.status, 410);
  assert.equal(cliLib.headers.get("Cache-Control"), "private, no-store");
  assert.equal((await cliLib.json()).code, "CLI_API_RETIRED");

  assert.equal(calls, 0, "Retired token and CLI routes must perform zero R2 or Django calls");
});

// The decommissioning Worker must be safe before the Django rollout, during
// partial convergence, and while acting as the post-retirement restore floor.
for (const provider of ["kindle", "notion"]) {
  test("old configured " + provider + " entries cannot reach prior Django via setup, delete or retry", async t => {
    syntheticClerk(t);
    let djangoCalls = 0, outgoing = 0;
    setContainerFetchForTests(async () => { djangoCalls++; return Response.json({status:"queued"},{status:202}); });
    t.after(() => setContainerFetchForTests(null));
    const stop = async () => { outgoing++; throw new Error("unexpected external dispatch"); };
    t.mock.method(globalThis, "fetch", stop);
    const env = { WORKER_SHARED_SECRET: secret, EDGE_REQUIRE_AUTH:"true", EMAIL:{send:stop} };
    const url = api + "extended/exports/integrations/" + provider;
    const op = (route, method, headers=auth) =>
      new Request(route, {method,headers:{...headers,"Idempotency-Key":"immutable-intent"},
        ...(method !== "DELETE" ? {body:JSON.stringify({api_token:"private-legacy-config"})} : {})});
    const anonymous = await worker.fetch(op(url+"/trigger","POST",{}),env,{});
    assert.equal(anonymous.status,401);
    for(const [target,method] of [
      [url,"PUT"], [url,"DELETE"], [url+"/trigger","POST"], [url+"/trigger","POST"],
      [url+"/trigger/?retry=true","POST"],
      [url.replace("/integrations/","%2Fintegrations/")+"/trigger","POST"],
    ]) {
      const req=op(target,method);
      const response=await worker.fetch(req,env,{});
      const copy=response.clone();
      await rejected(response);
      assert.equal((await copy.json()).error_code,"INTEGRATION_RETIRED");
      assert.equal(req.bodyUsed,false);
    }
    assert.deepEqual({djangoCalls,outgoing},{djangoCalls:0,outgoing:0});
  });
}

test("mixed Django discovery reveals only active export providers; no old validator survives",async t=>{
  syntheticClerk(t);
  const url=api+"extended/exports/integrations";
  let seen=0;
  const live=[{provider:"readwise",status:"active"},{provider:"obsidian",status:"disconnected"}];
  const stale=[{provider:"kindle",config:{email:"old@example.invalid"}},{provider:"notion",config:{api_token:"old"}}];
  const payloads=[
    Response.json({integrations:[...stale,...live]},{headers:{ETag:'"stale"', "Cache-Control":"public"}}),
    Response.json({integrations:live}), Response.json({integrations:stale}),
    Response.json({bad:"missing"}),Response.json({integrations:[null]}),
    new Response(null,{status:304}),Response.json({code:"auth"},{status:401}),
  ];
  setContainerFetchForTests(withActiveOwnerProof(async req=>{
    assert.equal(req.method,"GET");
    assert.equal(req.headers.get("If-None-Match"),null);
    assert.equal(req.headers.get("If-Modified-Since"),null);
    assert.equal(req.headers.get("X-ReaderPod-Api-User-Id"),null);
    return payloads[seen++];
  }));
  t.after(()=>setContainerFetchForTests(null));
  for(const [status,items] of [[200,live],[200,live],[200,[]],[503],[503],[503],[401]]){
    const req=new Request(url,{headers:{...auth,"If-None-Match":'"stale"',
      "If-Modified-Since":"Mon, 15 Dec 2025 00:00:00 GMT","X-ReaderPod-Api-User-Id":"forged"}});
    const r=await worker.fetch(req,{WORKER_SHARED_SECRET:secret},{});
    assert.equal(r.status,status);
    assert.match(r.headers.get("Cache-Control"),/private, no-store/);
    assert.equal(r.headers.get("ETag"),null);
    const data=await r.json();
    assert.doesNotMatch(JSON.stringify(data),/notion|kindle|old@/i);
    if(items)assert.deepEqual(data,{integrations:items});
  }
  assert.equal(seen,7);
});

test("retiring integrations does not suppress active targets or generic exports",async t=>{
  syntheticClerk(t);
  let count=0;
  setContainerFetchForTests(withActiveOwnerProof(async req=>{count++;return Response.json({path:new URL(req.url).pathname})}));
  t.after(()=>setContainerFetchForTests(null));
  for(const path of ["extended/exports/integrations/readwise/trigger","sync/portability/exports","extended/exports/integrations/obsidian"]){
    const req = path.endsWith("obsidian") ? new Request(api+path,{method:"PUT",headers:auth,body:"{}"}) : request(path,{});
    const r=await worker.fetch(req,{WORKER_SHARED_SECRET:secret},{});
    assert.deepEqual(await r.json(),{path:"/v1/"+path});
  }
  assert.equal(count,3);
});
