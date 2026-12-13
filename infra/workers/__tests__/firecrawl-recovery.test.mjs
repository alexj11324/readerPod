import { test } from "node:test";
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";
import { runFirecrawlOperator } from "../firecrawl-recovery.ts";
import { authorResolveEnvironmentForQueueTrigger } from "../author-registry.ts";
import { DISCOVER_CATALOG_R2_KEY } from "../discover-metadata.ts";
import { readingKey, READING_PREFIX } from "../public-reading.ts";
import worker from "../index.ts";

const url = "https://aeon.co/essays/observatories";
const digest = readingKey(url).slice(READING_PREFIX.length);
const day = new Date().toISOString().slice(0, 10);
const job = { kind: "public_article_recovery", day, digest };
const prefix = "ops/firecrawl-recovery/v1/";
const usage = remainingCredits => Response.json({success:true,data:{remainingCredits,planCredits:1000}});
const exhausted = () => Response.json({success:false,code:"insufficient_credits"},{status:402});
const full = (html, target=url, statusCode=200) => Response.json({
  success:true, data:{ rawHtml:html, metadata:{statusCode,sourceURL:url,url:target} }
});
function page(n=12, free=true, claim=500) {
  const ld = JSON.stringify({"@type":"Article",isAccessibleForFree:free,wordCount:claim});
  const paragraphs=Array.from({length:n},(_,i)=>
    `<p>Observation ${i} describes the relationship between science and art. During the Renaissance many people studied how light changed with distance, time and the seasons.</p>`).join("");
  return `<!doctype html><html><head><title>Observatories</title><script type="application/ld+json">${ld}</script></head><body><article><h1>Observatories</h1>${paragraphs}</article></body></html>`;
}
function setup(t) {
  const store = new Map(), calls = [], origins = [];
  let version = 0;
  const put = (key, value, options) => {
    if (options?.onlyIf?.etagDoesNotMatch === "*" && store.has(key)) return null;
    if (options?.onlyIf?.etagMatches && store.get(key)?.etag !== options.onlyIf.etagMatches) return null;
    const obj = { etag: String(++version), uploaded:new Date(), json:async()=>JSON.parse(value), value };
    store.set(key,obj);
    return obj;
  };
  const item = {canonical_url:url,source_domain:"aeon.co",source_slug:"aeon",content_kind:"article"};
  const source = {domain:"aeon.co",slug:"aeon-auto",name:"Aeon",feed_url:"https://aeon.co/feed.rss",is_active:true,is_withdrawn:false};
  const catalog = (items=[item]) => put(DISCOVER_CATALOG_R2_KEY,JSON.stringify({items}));
  catalog();
  const env = {
    BACKEND_ORIGIN:"https://backend.example",WORKER_SHARED_SECRET:"sample-worker",
    CF_AIG_FIRECRAWL_PROVIDER:"custom-firecrawl", CF_AIG_TOKEN:"sample-gateway",
    CF_ACCOUNT_ID:"example",CF_AIG_GATEWAY_ID:"test",CF_AIG_BYOK_ALIAS:"another-provider",
    FIRECRAWL_RECOVERY_ALIASES:"default,70,90,Decal,Fenn",FIRECRAWL_RECOVERY_DAILY_CAP:"2",
    DISCOVER_PUBLIC_READING:"true",CONTENT_BUCKET:{get:async k=>store.get(k),put},
  };
  const f = {store,calls,origins,source,env,item,catalog,put,html:page(),
    run:(j=job)=>runFirecrawlOperator(env,j), balance:()=>usage(10), scrape:()=>full(page(22))};
  t.mock.method(globalThis,"fetch",async (target,init)=>{
    if(target==="https://backend.example/v1/discover/catalog/source-directory") return Response.json({sources:[source]});
    if(target.startsWith("https://aeon.co/")) {
      origins.push({target,init});
      return f.deny?new Response(null,{status:f.deny}):new Response(f.html,{headers:{"content-type":"text/html"}});
    }
    const alias = init.headers["cf-aig-byok-alias"];
    calls.push({target,init,alias});
    return init.method==="GET" ? f.balance(alias) : f.scrape(alias);
  });
  return f;
}

test("operator balance check routes five GETs through isolated Gateway aliases and never writes a body",async t=>{
  const f=setup(t);
  let ack=0;
  await worker.queue({messages:[{body:{kind:"firecrawl_credit_check"},ack(){ack++}}]}, f.env,{});
  assert.equal(ack,1);
  assert.deepEqual(f.calls.map(c=>c.alias),["default","70","90","Decal","Fenn"]);
  for(const {target,init} of f.calls) {
    assert.equal(target,"https://gateway.ai.cloudflare.com/v1/example/test/custom-firecrawl/v2/team/credit-usage");
    assert.equal(init.method,"GET");
    assert.equal(init.body,undefined);
    assert.equal(init.redirect,"error");
    assert.equal(init.headers["cf-aig-authorization"],"Bearer sample-gateway");
    assert.equal(init.headers.Authorization,undefined);
    assert.equal(init.headers["cf-aig-skip-cache"],"true");
    assert.equal(init.headers["cf-aig-max-attempts"],"1");
  }
  assert.equal(f.origins.length,0);
  const report=f.store.get(prefix+"balances.json");
  assert.equal((await report.json()).results.length,5);
  assert.doesNotMatch(report.value,/sample-|Fenn|Decal|aeon|api_key/i);
  assert.equal(f.env.CF_AIG_BYOK_ALIAS,"another-provider");
});

test("skip empty teams, switch once on explicit 402 and verify raw HTML before publication",async t=>{
  const f=setup(t);
  f.balance=a=>usage(a==="default"?0:50);
  f.scrape=a=>a==="70"?exhausted():full(page(22),url+"/");
  await f.run();
  assert.deepEqual(f.calls.map(c=>c.init.method+" "+c.alias),["GET default","GET 70","POST 70","GET 90","POST 90"]);
  assert.equal(f.origins[0].init.credentials,"omit");
  const payload=JSON.parse(f.calls[2].init.body);
  assert.deepEqual(payload.formats,["rawHtml"]);
  assert.equal(payload.proxy,"basic");
  assert.equal(payload.headers,undefined);
  const article=await f.store.get(readingKey(url)).json();
  assert.equal(article.extractor_provider,"firecrawl");
  assert.equal(article.access_state,"public_full");
  assert.equal(article.canonical_url,url);
  assert.ok(article.quality_signals.word_count>=425);
  await f.run();
  assert.equal(f.calls.length,5);
  assert.equal(f.origins.length,1);
  assert.deepEqual(await f.store.get(prefix+day+"/reservations.json").json(),[digest]);
});

test("ordinary access errors, invalid provider responses and uncertainty never switch aliases", async t=>{
  for (const [name,failure] of [
    ...[401,402,403,429,503].map(code=>[String(code),()=>Response.json({error:"rejected"},{status:code})]),
    ["timeout",()=>{throw new Error("timeout")}],
    ["402 with job",()=>Response.json({success:false,code:"insufficient_credits",jobId:"already-started"},{status:402})],
    ["different origin",()=>full(page(22),"https://example.net/essays/observatories")],
    ["redirect",()=>full(page(22),url+"?key=private")],
    ["publisher refusal",()=>full(page(22),url,403)],
    ["rendered paywall",()=>full(page(22,false))],
    ["lost declaration",()=>full(page(22,null))],
    ["shorter claim",()=>full(page(13,true,300))],
  ]) await t.test(name,async sub=>{
    const f=setup(sub); f.scrape=failure;
    await f.run();
    assert.equal(f.store.has(readingKey(url)),false);
    await f.run();
    assert.deepEqual(f.calls.filter(c=>c.init.method==="POST").map(c=>c.alias),["default"]);
  });
});

test("only two explicitly unexecuted requests at most, no double spend on redelivery or concurrency",async t=>{
  const f=setup(t);
  f.scrape=exhausted;
  await Promise.all([f.run(),f.run()]);
  await f.run();
  assert.deepEqual(f.calls.filter(c=>c.init.method==="POST").map(c=>c.alias),["default","70"]);
  assert.equal(f.store.has(readingKey(url)),false);
});

test("missing or rate-limited team data, budget cap and kill switch stop recovery",async t=>{
  const f=setup(t);
  f.env.COST_KILL_SWITCH="true";
  await f.run();
  await f.run({kind:"firecrawl_credit_check"});
  f.env.COST_KILL_SWITCH="false";
  f.env.FIRECRAWL_RECOVERY_DAILY_CAP="0";
  await f.run();
  assert.equal(f.calls.length,0);
  f.env.FIRECRAWL_RECOVERY_DAILY_CAP="1";
  f.balance=()=>new Response(null,{status:429});
  await f.run();
  assert.equal(f.calls.length,1);
  f.balance=()=>Response.json({success:true});
  await f.run();
  assert.equal(f.calls.length,2);
  f.balance=()=>usage(5);
  f.env.EDGE_ACTION_BUDGET_CAP_MICROUSD="0";
  await assert.rejects(f.run());
  delete f.env.EDGE_ACTION_BUDGET_CAP_MICROUSD;
  f.put(prefix+day+"/reservations.json",JSON.stringify(["already-consumed"]));
  await f.run();
  assert.equal(f.calls.filter(c=>c.init.method==="POST").length,0);
});

test("deny private/unknown, suppressed, expired, withdrawn, blocked, non-public and short links before Firecrawl",async t=>{
  const f=setup(t);
  await f.run({...job,day:"2000-01-01"});
  await f.run({...job,digest:"0".repeat(64)});
  f.catalog([{...f.item,jev_triage_action:"suppress_from_discover"}]);
  await f.run();
  f.catalog();
  f.source.is_withdrawn=true;
  await f.run();
  f.source.is_withdrawn=false;
  f.env.EXTRACTION_DOMAIN_BLOCKLIST="aeon.co";
  await f.run();
  assert.equal(f.origins.length,0);
  delete f.env.EXTRACTION_DOMAIN_BLOCKLIST;
  for(const status of [401,403,429]){ f.deny=status; await f.run(); }
  f.deny=0;
  for(const html of [page(12,false),page(12,null),page(3),page(12).replace("<article>",'<article class="paywall">')]){
    f.html=html; await f.run();
  }
  assert.equal(f.store.has(readingKey(url)),false);
  f.html=page(22);
  await f.run();
  assert.equal((await f.store.get(readingKey(url)).json()).access_state,"public_full");
  assert.equal(f.calls.length,0);
});

test("withdrawal during rendering prevents overwrite",async t=>{
  const f=setup(t);
  f.scrape=()=>{f.source.is_withdrawn=true;return full(page(22))};
  await f.run();
  assert.equal(f.store.has(readingKey(url)),false);
});

test("no Gateway means no direct credential fallback and background author queue keeps its free providers",async t=>{
  const f=setup(t);
  f.env.FIRECRAWL_API_KEY="sample-direct";
  f.env.AUTHOR_QUEUE_FIRECRAWL_ENABLED="false";
  const isolated=authorResolveEnvironmentForQueueTrigger(f.env,"discover_feed");
  assert.equal(isolated.CF_AIG_FIRECRAWL_PROVIDER,"");
  assert.equal(isolated.FIRECRAWL_API_KEY,"");
  assert.equal(isolated.CF_AIG_TOKEN,f.env.CF_AIG_TOKEN);
  delete f.env.CF_AIG_TOKEN;
  await f.run({kind:"firecrawl_credit_check"});
  await f.run();
  assert.equal(f.calls.length,0);
});

test("a concurrent free proof or a changed catalog cannot be overwritten by a late rendered response", async t=>{
  for(const mode of ["proof","catalog"]) await t.test(mode,async sub=>{
    const f=setup(sub);
    f.scrape=()=>{
      if(mode==="proof") f.put(readingKey(url),JSON.stringify({fresh:true}));
      else f.catalog([]);
      return full(page(22));
    };
    await f.run();
    assert.equal(f.calls.filter(c=>c.init.method==="POST").length,1);
    if(mode==="proof") assert.deepEqual(await f.store.get(readingKey(url)).json(),{fresh:true});
    else assert.equal(f.store.has(readingKey(url)),false);
  });
});

test("the deployed Workers runtime enables fail-closed redirects for Gateway and public indexes", () => {
  const config = JSON.parse(readFileSync(new URL("../../wrangler.jsonc", import.meta.url), "utf8"));
  const flags = config.compatibility_flags ?? [];
  assert.ok(!flags.includes("no_fetch_redirect_error"));
  assert.ok(flags.includes("fetch_redirect_error") || config.compatibility_date >= "2026-12-22");
});

test("a plain-text 429 stops balance checks and preserves the real status without saving the body",async t=>{
  const f=setup(t);
  f.balance=()=>new Response("provider private diagnostic",{status:429});
  await f.run({kind:"firecrawl_credit_check"});
  assert.equal(f.calls.length,1);
  const report=f.store.get(prefix+"balances.json");
  assert.deepEqual((await report.json()).results,[{slot:0,status:429,remaining:null,plan:null}]);
  assert.doesNotMatch(report.value,/provider private diagnostic/);
});
