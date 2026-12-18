import assert from "node:assert/strict";
import test from "node:test";
import { DatabaseSync } from "node:sqlite";
import { authoritativeGrantedAccess, claimComplimentaryPro, READERPOD_PRO_GRANT_ENTITLEMENT_ID } from "../revenuecat-granted-trial.ts";
import { readRevenueCatAccess } from "../revenuecat-membership.ts";
import { UserQuotaLedgerDO } from "../user-quota-do.ts";
import worker from "../index.ts";
import {useProductFixture} from "./authenticated-product-fixture.mjs";

const DAY = 86400000;
const env = {
  REVENUECAT_GRANTED_TRIALS_ENABLED: "true", REVENUECAT_DJANGO_MEMBERSHIP_ENABLED: "true",
  REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT: "production", CLERK_ISSUER: "https://clerk.getreaderpod.app",
  REVENUECAT_DJANGO_READ_ONLY_API_KEY: "fixture-reader", REVENUECAT_TRIAL_GRANT_WRITE_KEY: "fixture-writer",
  INTERNAL_WORKER_SECRET: "fixture-internal",
};
const free = {membership:{tier:"free"}, source:null, paidTier:"free", priorProGrant:false, customerExists:true, historyComplete:true};
const now = Date.now();
function row(store, tier, end, {environment="production", access=true}={}) {
  return {store, environment, gives_access:access, status:access?"active":"expired",
    starts_at:now-86400000, ends_at:end, entitlements:{items:[{lookup_key:tier, products:{items:[]}}]}};
}
test("only confirmed eligible store-account writes; stable absolute deadline even after a lost response", async () => {
  const sent = [];
  const params = {env, owner:"owner-fixture", access:free, nowMs:now,
    verifyProductionInstall:async()=>true, claimWindow:async()=>({expiresAtMs:now+DAY, delivered:false}),
    markDelivered:async()=>{}, request:async(url,init)=>{
      assert.equal(new URL(url).pathname,"/v2/projects/proj8db184ba/customers/owner-fixture/actions/grant_entitlement");
      assert.equal(init.headers.Authorization,"Bearer fixture-writer");
      sent.push(JSON.parse(init.body));
      if (sent.length===1) throw Error("synthetic timeout");
      return new Response(null,{status:201});
    }};
  assert.equal(await claimComplimentaryPro(params),"unavailable");
  assert.equal(await claimComplimentaryPro({...params,nowMs:now+3600000}),"accepted");
  assert.deepEqual(sent,[{entitlement_id:READERPOD_PRO_GRANT_ENTITLEMENT_ID,expires_at:now+DAY},{entitlement_id:READERPOD_PRO_GRANT_ENTITLEMENT_ID,expires_at:now+DAY}]);
  for (const [overrides,expected] of [
    [{env:{...env,REVENUECAT_GRANTED_TRIALS_ENABLED:undefined}},"disabled"],
    [{env:{...env,REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT:"sandbox"}},"ineligible"],
    [{env:{...env,CLERK_ISSUER:"https://dev.invalid"}},"ineligible"],
    [{owner:"$RCAnonymousID:not_an_owner"},"ineligible"],
    [{access:null},"unavailable"], [{access:{...free,customerExists:false}},"unavailable"],
    [{access:{...free,priorProGrant:true}},"unchanged"],
    [{access:{...free,historyComplete:false}},"unavailable"],
    [{access:{...free,membership:{tier:"plus"}}},"unchanged"],
    [{access:{...free,membership:{tier:"pro"}}},"unchanged"],
    [{verifyProductionInstall:async()=>false},"ineligible"], [{verifyProductionInstall:async()=>null},"unavailable"],
    [{claimWindow:async()=>({expiresAtMs:now,delivered:false})},"unchanged"],
    [{claimWindow:async()=>({expiresAtMs:now+DAY,delivered:true})},"pending"],
    [{env:{...env,REVENUECAT_TRIAL_GRANT_WRITE_KEY:undefined}},"unavailable"],
  ]) assert.equal(await claimComplimentaryPro({...params,...overrides}),expected);
  assert.equal(sent.length,2);
});

test("paid and promotional history are independent of ordering, and never imported from sandbox", async () => {
  const orig = row("promotional","pro",now+DAY);
  const paid = row("app_store","pro",now+7*DAY);
  async function read(items) {
    return readRevenueCatAccess("owner-fixture","fixture-reader","production",async() => Response.json({items}));
  }
  assert.equal(await authoritativeGrantedAccess(env,"new-identified-user", async () =>
    Response.json({type:"resource_missing",message:"Could not find customer ID associated with this project"},{status:404})
  ),null);
  for (const rows of [[orig,paid],[paid,orig]]) {
    const access = await read(rows);
    assert.equal(access.source, "store"); assert.equal(access.paidTier,"pro");
    assert.equal(Date.parse(access.membership.expires_at),now+7*DAY);
  }
  const both=await read([row("app_store","plus",now+40*DAY),orig]);
  assert.equal(both.source,"complimentary"); assert.equal(both.paidTier,"plus");
  assert.equal(both.membership.tier,"pro");
  const old=await read([row("promotional","pro",now-DAY,{access:false}),row("app_store","pro",now+DAY,{environment:"sandbox"})]);
  assert.equal((await read([row(undefined,"pro",now-DAY,{access:false})])).historyComplete,false);
  assert.equal(old.priorProGrant,true); assert.equal(old.membership.tier,"free");
});

function sqliteLedger(t,doEnv) {
  const db=new DatabaseSync(":memory:"); t.after(()=>db.close());
  const kv=new Map();
  const ctx={blockConcurrencyWhile:cb=>cb(),storage:{
    get:async k=>kv.get(k),put:async(k,v)=>kv.set(k,v),
    sql:{exec(sql,...args){
      if (!args.length&&!sql.trimStart().startsWith("SELECT")) return db.exec(sql);
      const stmt=db.prepare(sql);
      return sql.trimStart().startsWith("SELECT")?{toArray:()=>stmt.all(...args)}:{rowsWritten:stmt.run(...args).changes};
    }}
  }};
  return {db, ledger: new UserQuotaLedgerDO(ctx,doEnv)};
}

test("two accounts have independent fixed seven-day windows; expired history stays expired", async t => {
  const first=sqliteLedger(t,env).ledger;
  const {ledger:second,db}=sqliteLedger(t,env);
  function call(ledger,path) {return ledger.fetch(new Request("https://internal.invalid/grant/"+path,{method:"POST"}));}
  const before=Date.now();
  const fresh=await (await call(first,"window")).json();
  const after=Date.now();
  assert.ok(fresh.expiresAtMs>=before+7*DAY && fresh.expiresAtMs<=after+7*DAY);
  assert.equal(fresh.delivered,false);
  const repeated=await Promise.all([call(first,"window"),call(first,"window")]);
  for (const r of repeated) assert.equal((await r.json()).expiresAtMs,fresh.expiresAtMs);
  await call(first,"ack");
  assert.equal((await (await call(first,"window")).json()).delivered,true);
  // An expired historical trial in the second account is not influenced by the new one.
  db.prepare("INSERT INTO trial_state VALUES (1,?,?,7)").run(before-8*DAY,before-DAY);
  const secondWindow=await (await call(second,"window")).json();
  assert.equal(secondWindow.expiresAtMs,before-DAY);assert.equal(secondWindow.delivered,false);
});

test("a four-day ambiguous-delivery retry preserves day seven; a store renewal does not confirm a grant", async t => {
  const {ledger}=sqliteLedger(t,env);
  const doCall=async (path,body={})=>ledger.fetch(new Request("https://internal.invalid/"+path,{
    method:"POST",body:JSON.stringify(body),headers:{"Content-Type":"application/json"},
  }));
  const window=async ()=>(await doCall("grant/window")).json();
  const original=await window();
  const dayZero=original.expiresAtMs-7*DAY, dayFour=dayZero+4*DAY;
  const bodies=[];
  let deliveryMarks=0;
  const params={env,owner:"delayed-customer",access:free,verifyProductionInstall:async()=>true,
    claimWindow:window,markDelivered:async()=>{deliveryMarks++;await doCall("grant/ack");},
    request:async(_url,init)=>{
      bodies.push(JSON.parse(init.body));
      if (bodies.length===1) throw Error("simulated lost provider response");
      return new Response(null,{status:201});
    }};
  assert.equal(await claimComplimentaryPro({...params,nowMs:dayZero}),"unavailable");
  assert.equal(deliveryMarks,0);
  assert.equal(await claimComplimentaryPro({...params,nowMs:dayFour}),"accepted");
  assert.deepEqual(bodies.map(b=>b.expires_at),[original.expiresAtMs,original.expiresAtMs]);
  assert.equal(bodies[1].expires_at-dayFour,3*DAY); // never 7 new days from the retry
  assert.equal(deliveryMarks,1);

  // Only after the delivery ACK, the provider independently reports an actual paid store renewal.
  // That account may use its purchased Pro, but neither our original deadline nor paid renewal is gift evidence.
  const read=items=>readRevenueCatAccess("delayed-customer","fixture-reader","production",
    async()=>Response.json({items}));
  const actualPaid=await read([row("app_store","pro",dayFour+30*DAY)]);
  const snapshot=async providerAccess=>(await doCall("status",{
    providerAccess,paidTier:providerAccess.paidTier,isAuthenticated:true,nowMs:dayFour,
  })).json();
  const paying=await snapshot(actualPaid);
  assert.equal(actualPaid.source,"store");assert.equal(actualPaid.priorProGrant,false);
  assert.equal(paying.effectiveTier,"pro");assert.equal(paying.trialActive,false);
  assert.equal(paying.trialExpiresAtMs,null);
  assert.equal(Date.parse(actualPaid.membership.expires_at),dayFour+30*DAY);
  assert.equal(await claimComplimentaryPro({...params,access:actualPaid,nowMs:dayFour}),"unchanged");
  assert.equal(deliveryMarks,1);
  const actualGrant=await read([row("promotional","pro",original.expiresAtMs)]);
  const gifted=await snapshot(actualGrant);
  assert.equal(actualGrant.source,"complimentary");assert.equal(actualGrant.paidTier,"free");
  assert.equal(gifted.trialActive,true);assert.equal(gifted.trialDaysRemaining,3);
  assert.equal(gifted.trialExpiresAtMs,original.expiresAtMs);
  assert.equal(await claimComplimentaryPro({...params,nowMs:dayZero+8*DAY}),"unchanged");
  assert.equal(bodies.length,2);
});

test("real gateway + per-owner SQLite: preserve legacy remaining day, money-free grant, revoke, rollback", async t => {
  const uid="trial-fixture";
  const doEnv={...env};
  const {db,ledger}=sqliteLedger(t,doEnv);
  const actualEnv={...env, USER_QUOTA_LEDGER:{
    idFromName:name=>name,
    get:name=>{assert.equal(name,"user:"+uid);return {fetch:async (url,init)=>ledger.fetch(new Request(url,init))};},
  }};
  let authentic=true, upstream=true, payments=[], deadlines=[], recorded=false;
  const headers=useProductFixture(t,{subject:uid,backend:async request=>{
    assert.equal(new URL(request.url).pathname,"/v1/internal/accounts/store-download");
    assert.equal(request.headers.get("X-Worker-Secret"),env.INTERNAL_WORKER_SECRET);
    assert.equal(request.headers.get("Authorization"),null);
    assert.deepEqual(await request.json(),{signed_app_transaction:"opaque-fixture"});
    return new Response(null,{status:authentic?204:403});
  }});
  const originalFetch=globalThis.fetch;t.after(()=>{globalThis.fetch=originalFetch});
  globalThis.fetch=async(target,init={})=>{
    const url=new URL(target.toString());
    assert.equal(url.hostname,"api.revenuecat.com");
    if (url.pathname.endsWith("grant_entitlement")) {
      const {expires_at:e}=JSON.parse(init.body); deadlines.push(e);
      recorded=true;payments=[row("promotional","pro",e)];
      return new Response(null,{status:201});
    }
    assert.equal(url.searchParams.get("environment"),"production");
    return upstream?Response.json({items:payments}):new Response(null,{status:503});
  };
  const at=Date.now();
  db.prepare("INSERT INTO trial_state VALUES (1,?,?,7)").run(at-6*DAY,at+DAY);
  const path=(action)=>worker.fetch(new Request("https://fixture.invalid/v1/quota/"+(action?"complimentary-trial":"me"),{
    method:action?"POST":"GET",headers:{...headers,"Content-Type":"application/json"},
    ...(action?{body:JSON.stringify({signed_app_transaction:"opaque-fixture"})}:{}),
  }),actualEnv,{waitUntil(){}});
  const before=await (await path(false)).json();
  assert.equal(before.effective_tier,"free"); assert.equal(before.trial_claim_available,true);
  authentic=false;assert.equal((await path(true)).status,403);assert.equal(recorded,false);
  authentic=true;assert.equal((await path(true)).status,204);assert.deepEqual(deadlines,[at+DAY]);
  const after=await (await path(false)).json();
  assert.equal(after.effective_tier,"trial");assert.equal(after.paid_tier,"free");assert.equal(after.access_source,"complimentary");
  assert.equal(after.trial_started_at,new Date(at-6*DAY).toISOString());assert.equal(after.trial_expires_at,new Date(at+DAY).toISOString());
  assert.equal(after.frontier_tts_allowed,true);
  assert.equal((await path(true)).status,204);assert.equal(deadlines.length,1);
  // RevenueCat revocation is authoritative even while the original legacy window is still active.
  payments=[row("promotional","pro",at,{access:false})];
  assert.equal((await (await path(false)).json()).effective_tier,"free");
  assert.equal((await (await path(false)).json()).trial_claim_available,false);
  upstream=false;assert.equal((await path(false)).status,503);
  assert.deepEqual(deadlines,[at+DAY]);
  // A rollback never resets the claim's fixed expiry and emits no provider writes.
  doEnv.REVENUECAT_GRANTED_TRIALS_ENABLED="read_only";actualEnv.REVENUECAT_GRANTED_TRIALS_ENABLED="read_only";
  upstream=true;
  assert.equal((await (await path(false)).json()).effective_tier,"free");
  assert.equal((await path(true)).status,404);
  payments=[row("promotional","pro",at+DAY)];
  const rollback=await (await path(false)).json();
  assert.equal(rollback.trial_expires_at,new Date(at+DAY).toISOString());assert.deepEqual(deadlines,[at+DAY]);
});
