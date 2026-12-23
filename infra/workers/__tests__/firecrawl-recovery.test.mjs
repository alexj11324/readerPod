import { test } from "node:test";
import { readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import assert from "node:assert/strict";
import { qualifiesForRecovery } from "../reading-policy.ts";
import { runFirecrawlOperator } from "../firecrawl-recovery.ts";
import { evaluateDiscoverArticleJevAnswers, JEV_ARTICLE_INTEL_VERSION } from "../jev.ts";
import { authorResolveEnvironmentForQueueTrigger } from "../author-registry.ts";
import { DISCOVER_CATALOG_R2_KEY } from "../discover-metadata.ts";
import { runReadingJob } from "../discover-reading.ts";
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
function assessed(summary = "", depth = 2.6, standalone = 0.9, substantive = 0.9) {
  const title = "How observatories changed science";
  const evidence = {
    content_kind: "article", domain: "aeon.co", evidence_level: summary ? "excerpt" : "metadata_only",
    ...(summary ? { excerpt: summary.slice(0,420) } : {}), source: "Aeon", title,
  };
  const answers = {
    content_format: { type:"choice", choice:"standalone_essay_or_report" },
    is_standalone_reading: { type:"noul", noul:standalone },
    is_promotional_dominant: { type:"noul", noul:0.05 },
    is_seo_filler_or_repetitive: { type:"noul", noul:0.05 },
    has_substantive_information: { type:"noul", noul:substantive },
    fits_canonical_topic: { type:"noul", noul:0.9 },
    primary_topic: { type:"choice", choice:"science" },
    timeliness_type: { type:"choice", choice:"evergreen_deep" },
    substantive_depth_score: { type:"score", score:depth },
  };
  const decision = evaluateDiscoverArticleJevAnswers(answers, {hasSummary: !!summary});
  return {
    canonical_url:url, source_domain:"aeon.co", source_slug:"aeon", source_name:"Aeon", content_kind:"article",
    daily_feed_key:createHash("sha256").update(JSON.stringify(["https://aeon.co/feed.rss","aeon.co","rss"])).digest("hex"),
    title,summary,jev_assessed:true,jev_assessed_at:new Date().toISOString(),jev_intel_version:JEV_ARTICLE_INTEL_VERSION,
    jev_triage_action:decision.triageAction, jev_content_format:decision.contentFormat,
    jev_standalone_prob:decision.standaloneProbability,jev_composite_score:decision.compositeScore,jev_answers:answers,
    jev_evidence_level:evidence.evidence_level,jev_evidence_hash:createHash("sha256").update(JSON.stringify(evidence)).digest("hex"),
  };
}
function setup(t) {
  const store = new Map(), calls = [], origins = [];
  let version = 0;
  const put = (key, value, options) => {
    if (options?.onlyIf?.etagDoesNotMatch === "*" && store.has(key)) return null;
    if (options?.onlyIf?.etagMatches && store.get(key)?.etag !== options.onlyIf.etagMatches) return null;
    const obj = { etag: String(++version), uploaded:new Date(), customMetadata: options?.customMetadata, json:async()=>JSON.parse(value), value };
    store.set(key,obj);
    return obj;
  };
  const item = assessed();
  const source = {domain:"aeon.co",slug:"aeon-auto",name:"Aeon",feed_url:"https://aeon.co/feed.rss",is_active:true,is_withdrawn:false};
  const catalog = (items=[item]) => put(DISCOVER_CATALOG_R2_KEY,JSON.stringify({items}));
  catalog();
  const env = {
    BACKEND_ORIGIN:"https://backend.example",WORKER_SHARED_SECRET:"sample-worker",
    CF_AIG_FIRECRAWL_PROVIDER:"custom-firecrawl", CF_AIG_TOKEN:"sample-gateway",
    CF_ACCOUNT_ID:"example",CF_AIG_GATEWAY_ID:"test",CF_AIG_BYOK_ALIAS:"another-provider",
    FIRECRAWL_RECOVERY_ALIASES:"default,70,90,Decal,Fenn",FIRECRAWL_RECOVERY_DAILY_CAP:"2",
    DISCOVER_PUBLIC_READING:"true",CONTENT_BUCKET:{get:async k=>store.get(k),put,delete:async k=>store.delete(k)},
  };
  const f = {store,calls,origins,source,env,item,catalog,put,html:page(),
    run:(j=job)=>runFirecrawlOperator(env,j), balance:()=>usage(10), scrape:()=>full(page(22))};
  t.mock.method(globalThis,"fetch",async (target,init)=>{
    if(target==="https://backend.example/v1/discover/catalog/source-directory") return f.directory?.() ?? Response.json({sources:[source]});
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

test("a plan ranks only missing high scores within the shared limit and has no billable side effects",async t=>{
  const f=setup(t);
  const plan={kind:"public_article_recovery_plan",day};
  const key=prefix+day+"/plan.json";
  const high={...assessed("",2.95),canonical_url:url+"-high"};
  const cached={...high,canonical_url:url+"-cached"};
  const cooling={...high,canonical_url:url+"-cooling"};
  const old={...high,canonical_url:url+"-old",jev_intel_version:"old"};
  const lower={...assessed("",0.2,0.65,0.5),canonical_url:url+"-low"};
  f.catalog([f.item,lower,old,cooling,high,high,cached]);
  f.env.CONTENT_BUCKET.list=async()=>({objects:[{key:readingKey(cached.canonical_url),uploaded:new Date()}],truncated:false});
  f.env.IMPORT_QUEUE={sendBatch:()=>assert.fail("planning never dispatches"),send:()=>assert.fail("planning never dispatches")};
  f.put(prefix+"recent/"+readingKey(cooling.canonical_url).slice(READING_PREFIX.length),"{}");
  f.put(prefix+day+"/reservations.json",JSON.stringify(["prior"]));
  await f.run({...plan,day:"2020-01-01"});
  assert.equal(f.store.has(key),false);
  let ack=0;
  await worker.queue({messages:[{body:plan,ack:()=>ack++}]},f.env,{});
  assert.equal(ack,1);
  const result=await f.store.get(key).json();
  assert.equal(result.reviewed,6);
  assert.equal(result.cached,1);
  assert.equal(result.missing,5);
  assert.equal(result.prior_version,1);
  assert.equal(result.high_value,3);
  assert.equal(result.remaining,1);
  assert.deepEqual(result.candidates,[{score:high.jev_composite_score,digest:readingKey(high.canonical_url).slice(READING_PREFIX.length)}]);
  assert.doesNotMatch(f.store.get(key).value,/aeon|Observatories|https:|sample-/i);
  f.source.is_withdrawn=true;
  await f.run(plan);
  assert.equal((await f.store.get(key).json()).candidates.length,0);
  f.store.get(DISCOVER_CATALOG_R2_KEY).uploaded=new Date(0);
  await f.run(plan);
  assert.equal((await f.store.get(key).json()).error,"stale_catalog");
  assert.equal(f.calls.length,0);
  assert.equal(f.origins.length,0);
  assert.deepEqual(await f.store.get(prefix+day+"/reservations.json").json(),["prior"]);
});

test("preview and free reading agree on suppressed, syndicated and duplicate links",async t=>{
  const f=setup(t);
  const cross={...f.item,source_slug:"curator",canonical_url:url+"-cited"};
  const muted={...f.item,jev_triage_action:"suppress_from_discover",canonical_url:url+"-muted"};
  const missing={...cross,canonical_url:url+"-not-cached"};
  f.catalog([f.item,muted,cross,cross,missing]);
  const queued=[];
  f.env.IMPORT_QUEUE={sendBatch:async jobs=>queued.push(...jobs)};
  f.env.CONTENT_BUCKET.list=async()=>({objects:[{key:readingKey(cross.canonical_url),uploaded:new Date()}],truncated:false});
  await runReadingJob(f.env,{kind:"discover_reading"});
  assert.deepEqual(queued.map(j=>j.body.urls[0]),[url,cross.canonical_url,missing.canonical_url]);
  await f.run({kind:"public_article_recovery_plan",day});
  const plan=await f.store.get(prefix+day+"/plan.json").json();
  assert.equal(plan.reviewed,queued.length);
  assert.equal(plan.cached,1);
  assert.equal(plan.missing,2);
  assert.equal(plan.source_excluded,1);
  assert.equal(plan.prior_version+plan.high_value+plan.below_gate+plan.source_excluded,plan.missing);
  assert.deepEqual(plan.candidates.map(c=>c.digest),[digest]);
  assert.equal(f.calls.length,0);
});

test("a failed directory read cannot pretend there are zero articles or authorize spend",async t=>{
  const f=setup(t);
  const plan={kind:"public_article_recovery_plan",day};
  const key=prefix+day+"/plan.json";
  f.env.CONTENT_BUCKET.list=async()=>({objects:[],truncated:false});
  let reads=0;
  f.directory=()=>++reads===2 ? Response.json({sources:[f.source]}) : new Response("",{status:503});
  await f.run(plan);
  assert.equal(reads,2);
  assert.equal((await f.store.get(key).json()).reviewed,1);
  await f.run(plan);
  const failed=await f.store.get(key).json();
  assert.equal(reads,4);
  assert.equal(failed.error,"source_directory_unavailable");
  assert.equal(failed.reviewed,undefined);
  assert.deepEqual(failed.candidates,[]);
  await f.run();
  assert.equal(reads,5);
  assert.ok(f.store.has(prefix+day+"/outcomes/source_directory_unavailable/"+digest));
  assert.equal(f.calls.length,0);
  assert.equal(f.origins.length,0);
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
    ["paywall teaser",()=>full(page(22,null).replace("<article>",'<article class="paywall">'))],
    ["login redirect",()=>full(page(22),"https://aeon.co/login")],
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

test("deny private/unknown, suppressed, expired, withdrawn, blocked, challenge and short links before Firecrawl",async t=>{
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
  for(const status of [401,402,404,410,451]){ f.deny=status; await f.run(); }
  f.deny=0;
  for(const html of [page(12,false).replace("Observatories","Sign in"),page(12,false),page(3,null,100),
      page(12).replace("<article>",'<article class="paywall">')]){
    f.html=html; await f.run();
  }
  assert.equal(f.store.has(readingKey(url)),false);
  f.html=page(22);
  await f.run();
  assert.equal((await f.store.get(readingKey(url)).json()).access_state,"public_full");
  assert.equal(f.calls.length,0);
});

test("only a reproducible high Jev decision can use a credit, even for an operator",async t=>{
  const f = setup(t);
  const description = "Observations at night from the world's first scientific observatories.";
  const sample = assessed(description);
  assert.equal(await qualifiesForRecovery(sample),true);
  assert.equal(await qualifiesForRecovery(f.item),true);
  assert.equal(await qualifiesForRecovery(assessed("",1.2,0.65)),true);
  assert.equal(await qualifiesForRecovery(assessed("",0.2,0.65,0.5)),false);
  for (const entry of [
    assessed("",0.2,0.65,0.5), assessed("",3,0.64), {...sample, summary:description+" Correction."},
    {...sample, title:"A different story"}, {...sample, jev_assessed:false},
    {...sample, jev_evidence_hash:null}, {...sample, jev_intel_version:"obsolete"},
    {...sample, jev_assessed_at:"2000-01-01T00:00:00Z"}, {...sample, jev_assessed_at:"not-a-date"},
    {...sample, jev_triage_action:"uncertain"}, {...sample, jev_triage_action:"downrank"},
    {...sample, jev_content_format:"podcast_episode"}, {...sample, jev_answers:null},
    {...sample, jev_composite_score:1}, {...sample, jev_standalone_prob:1},
    {...sample, jev_answers: {...sample.jev_answers, is_promotional_dominant:null}},
    {...sample, jev_answers: {...sample.jev_answers, is_standalone_reading:{type:"noul",noul:1.1}}},
  ]) {
    f.catalog([entry]);
    await f.run({...job,jev_composite_score:1, url:"https://example.com/"});
  }
  assert.equal(f.calls.length,0);
  assert.equal(f.origins.length,0);
  assert.equal(f.store.has(prefix+day+"/reservations.json"),false);
  assert.ok(f.store.has(prefix+day+"/outcomes/jev_ineligible/"+digest));
});

test("high-value subscription labels get an ordinary anonymous original-URL check, never a publication grant",async t=>{
  // Genuine declared_paid / metered articles stop before Firecrawl with 0 paid calls.
  for (const [name,origin] of [
    ["declared paid",page(12,false)],
    ["metered label",page(12,null).replace("</head>",'<meta name="article:access" content="metered"></head>')],
  ]) await t.test(name,async sub=>{
    const f=setup(sub);
    f.html=origin;
    await f.run();
    assert.equal(f.calls.length,0);
    assert.equal(f.store.has(readingKey(url)),false);
    assert.ok(f.store.has(prefix+day+"/outcomes/not_recoverable/"+digest));
  });

  // Recoverable origins that render paywall/login/short text in Firecrawl never publish or leak content.
  for (const [name,reply,reason] of [
    ["still marked",page(22,false),"still_restricted"],
    ["paywall markup",page(22,null).replace("<article>",'<article class="paywall">'),"still_restricted"],
    ["login form",page(22,null).replace("<h1>",'<form><input type="password"></form><h1>'),"still_restricted"],
    ["short excerpt",page(3,null,100),"failed_verification"],
  ]) await t.test(name,async sub=>{
    const f=setup(sub);
    f.deny=403;
    f.scrape=()=>full(reply);
    await f.run();
    const posts=f.calls.filter(c=>c.init.method==="POST");
    assert.equal(posts.length,1);
    assert.equal(posts[0].init.headers["cf-aig-collect-log-payload"],"false");
    const body=JSON.parse(posts[0].init.body);
    assert.equal(body.url,url);
    assert.equal(body.proxy,"basic");
    assert.equal(body.headers,undefined);
    assert.equal(body.actions,undefined);
    assert.equal(f.store.has(readingKey(url)),false);
    assert.ok(f.store.has(prefix+day+"/outcomes/"+reason+"/"+digest));
    for(const [key,obj] of f.store) if(key.startsWith(prefix)) assert.doesNotMatch(obj.value,/Observation|rawHtml|aeon|sample-/);
  });
});

test("the same original can become public but a shorter rendered claim cannot relax its declared length",async t=>{
  for(const expected of [true,false]) await t.test(String(expected),async sub=>{
    const f=setup(sub);
    f.html=page(12,true,expected?500:1200);
    f.scrape=()=>full(page(22,null,500));
    await f.run();
    assert.equal(f.origins.length,1);
    assert.equal(f.store.has(readingKey(url)),expected);
    if (expected) assert.equal((await f.store.get(readingKey(url)).json()).extractor_provider,"firecrawl");
  });
});

test("a failed anonymous check cannot charge again across midnight and stops before balance lookups",async t=>{
  const f=setup(t);
  f.deny=403;
  f.scrape=()=>full(page(22,false));
  await f.run();
  f.store.delete(prefix+day+"/reservations.json");
  await f.run();
  assert.equal(f.calls.length,2);
  assert.ok(f.store.has(prefix+day+"/outcomes/cooldown/"+digest));
  f.store.get(prefix+"recent/"+digest).uploaded=new Date(Date.now()-8*86400000);
  await f.run();
  assert.equal(f.calls.length,4);
});

test("login forms, short paid notes and unrelated labels stop before Firecrawl",async t=>{
  const f=setup(t);
  for (const html of [
    page(12,false).replace(/<article>.*<\/article>/,'<form><input type="email"/>Sign in to continue reading</form>'),
    page(1,false,20),page(12,null).replace("</head>",'<meta name="article:access" content="unpaid"></head>'),
    page(1,null,20).replace("</head>",'<meta name="article:access" content="paid"></head>'),
    page(12,false).replace("Observatories","Just a moment..."),
  ]) { f.html=html; await f.run(); }
  assert.equal(f.calls.length,0);
  assert.equal(f.store.has(readingKey(url)),false);
});

test("a new shorter declaration cannot justify publishing the second direct response",async t=>{
  const f=setup(t);
  f.html=page(12,true,1200);
  f.scrape=()=>full(page(22,true,500));
  await f.run();
  assert.equal(f.origins.length,1);
  assert.equal(f.store.has(readingKey(url)),false);
});

test("normal free retries never refetch, renew or remove a verified render",async t=>{
  const f=setup(t);
  await f.run();
  const prior=f.store.get(readingKey(url));
  assert.ok(prior);
  const count=f.origins.length;
  const free=()=>runReadingJob({...f.env,IMPORT_QUEUE:{}},{kind:"discover_reading",urls:[url]});
  await free();
  assert.equal(f.store.get(readingKey(url)),prior);
  f.html=page(12,false);
  await free();
  assert.equal(f.store.get(readingKey(url)),prior);
  assert.equal(f.origins.length,count);
  assert.equal(f.calls.filter(c=>c.init.method==="POST").length,1);
});

test("a concurrent free result or changed source during credit lookup prevents spending",async t=>{
  for (const change of ["source","catalog","free"]) await t.test(change,async sub=>{
    const f=setup(sub);
    f.balance=()=>{
      if(change==="source") f.source.is_withdrawn=true;
      if(change==="catalog") f.catalog([]);
      if(change==="free") f.put(readingKey(url),JSON.stringify({fresh:true}));
      return usage(10);
    };
    await f.run();
    assert.equal(f.calls.length,1);
    assert.equal(f.store.has(prefix+day+"/reservations.json"),false);
  });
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

test("unreadable Gateway replies preserve HTTP status, stop balance scans only on 429 and never authorize another scrape", async t => {
  const diagnostic = "private-provider-diagnostic";
  const failures = [
    [0, "transport before headers", () => { throw Error(diagnostic); }],
    [503, "transport after headers", () => new Response(new ReadableStream({
      start(controller) { controller.error(Error(diagnostic)); },
    }), { status: 503 })],
  ];
  for (const status of [200, 402, 429, 503]) {
    failures.push(
      [status, "plain text", () => new Response(diagnostic, { status })],
      [status, "truncated JSON", () => new Response(
        `{"success":false,"code":"insufficient_credits","error":"${diagnostic}"`, { status })],
      [status, "empty", () => new Response(null, { status })],
    );
  }
  for (const [status, kind, failure] of failures) await t.test(status + " " + kind, async sub => {
    const f = setup(sub);
    f.env.FIRECRAWL_RECOVERY_ALIASES = "default,70,90";
    f.balance = alias => alias === "70" ? failure() : usage(10);
    await f.run({ kind: "firecrawl_credit_check" });
    const balance = slot => ({ slot, status: 200, remaining: 10, plan: 1000 });
    const expected = [balance(0), { slot: 1, status, remaining: null, plan: null }];
    if (status !== 429) expected.push(balance(2));
    assert.deepEqual((await f.store.get(prefix + "balances.json").json()).results, expected);
    const requests = () => f.calls.splice(0).map(c => c.init.method + " " + c.alias);
    assert.deepEqual(requests(), status === 429 ? ["GET default", "GET 70"] : ["GET default", "GET 70", "GET 90"]);

    f.balance = failure;
    await f.run();
    assert.deepEqual(requests(), ["GET default"]);
    assert.equal(f.store.has(prefix + day + "/reservations.json"), false);
    f.balance = () => usage(10);
    f.scrape = failure;
    await f.run();
    await f.run();
    assert.deepEqual(requests(), ["GET default", "POST default"]);
    const receipt = await f.store.get(prefix + day + "/" + digest + "-0.json").json();
    assert.equal(receipt.status, status);
    assert.equal(receipt.exhausted, false);
    assert.equal(f.store.has(readingKey(url)), false);
    for (const [key, object] of f.store) assert.equal((key + object.value).includes(diagnostic), false);
  });
});

for(const stage of ["legacy", "cached", "conditional", "changed"])
test("operator recovery reuses the same enrollment gate, not a prior approval: "+stage,async t=>{
  const f=setup(t);
  if(stage==="legacy"){
    delete f.item.daily_feed_key;
    f.catalog();
  } else if(stage==="cached"){
    f.directory=()=>Response.json({sources:[f.source]},{headers:{"CF-Cache-Status":"HIT"}});
  } else if(stage==="conditional"){
    f.directory=()=>new Response(null,{status:304});
  } else {
    f.source.feed_url="https://aeon.co/other.rss";
  }
  await f.run();
  assert.equal(f.calls.length,0);
  assert.equal(f.origins.length,0);
});

test("recoverable 403/520/bot_challenge/js_shell origins recover via Firecrawl without explicit isAccessibleForFree:true", async t => {
  const plainPublicHtml = `<!doctype html><html><head><title>Observatories</title>
    <meta property="og:image" content="https://images.aeon.co/hero-1200x630.jpg">
    <script type="application/ld+json">{"@type":"Article","datePublished":"2026-12-20T12:00:00Z"}</script>
    </head><body><article><h1>Observatories</h1>${Array.from({length:22},(_,i)=>
      `<p>Observation ${i} describes the relationship between science and art. During the Renaissance many people studied how light changed with distance, time and the seasons.</p>`).join("")}</article></body></html>`;
  for (const [label, configure] of [
    ["http_403", (f) => { f.deny = 403; }],
    ["http_520", (f) => { f.deny = 520; }],
    ["http_429", (f) => { f.deny = 429; }],
    ["bot_challenge", (f) => { f.html = "<html><head><title>Just a moment...</title></head><body>Checking your browser before accessing. Verify you are human.</body></html>"; }],
    ["js_shell", (f) => { f.html = `<html><head><title>App</title><script src="/a.js"></script><script src="/b.js"></script><script src="/c.js"></script></head><body><div id="__next"></div><script>${"x".repeat(25_000)}</script></body></html>`; }],
    ["incomplete_html", (f) => { f.html = "<html><body><article><p>Truncated response"; }],
  ]) await t.test(label, async sub => {
    const f = setup(sub);
    configure(f);
    f.scrape = () => full(plainPublicHtml, "https://aeon.co/essays/observatories-canonical/");
    await f.run();
    assert.equal(f.calls.filter(c => c.init.method === "POST").length, 1);
    const savedObj = f.store.get(readingKey(url));
    assert.ok(savedObj, `${label} should recover and save`);
    const article = await savedObj.json();
    assert.equal(article.extractor_provider, "firecrawl");
    assert.equal(article.access_state, "public_full");
    assert.equal(article.canonical_url, url);
    assert.equal(savedObj.customMetadata?.hero_image_url, "https://images.aeon.co/hero-1200x630.jpg");
    assert.equal(savedObj.customMetadata?.published_at, "2026-12-20T12:00:00.000Z");
    assert.ok(f.store.has(prefix + day + "/outcomes/saved/" + digest));
  });
});

test("owner-paywall domains stop with policy and zero origin or Firecrawl calls", async t => {
  const f = setup(t);
  const wsjUrl = "https://www.wsj.com/world/market-brief";
  const wsjDigest = readingKey(wsjUrl).slice(READING_PREFIX.length);
  const wsjItem = {
    ...f.item,
    canonical_url: wsjUrl,
    source_domain: "wsj.com",
    source_slug: "wsj",
    daily_feed_key: createHash("sha256").update(JSON.stringify(["https://www.wsj.com/feed.rss", "wsj.com", "rss"])).digest("hex"),
  };
  f.catalog([wsjItem]);
  await f.run({ kind: "public_article_recovery", day, digest: wsjDigest });
  assert.equal(f.calls.length, 0);
  assert.equal(f.origins.length, 0);
});

test("Firecrawl recovery accepts verified host-alias meta.url redirects and rejects cross-domain or subscribe redirects", async t => {
  const { recoverScheduledArticle } = await import("../firecrawl-recovery.ts");
  const f = setup(t);
  const bbcUkUrl = "https://www.bbc.co.uk/news/articles/c123456";
  const bbcComUrl = "https://www.bbc.com/news/articles/c123456";
  const bbcEvidence = {
    content_kind: "article", domain: "bbc.co.uk", evidence_level: "metadata_only",
    source: "BBC News", title: f.item.title,
  };
  const bbcItem = {
    ...f.item,
    canonical_url: bbcUkUrl,
    source_domain: "bbc.co.uk",
    source_slug: "bbc-news",
    source_name: "BBC News",
    jev_evidence_hash: createHash("sha256").update(JSON.stringify(bbcEvidence)).digest("hex"),
  };
  f.env.DISCOVER_AUTOMATIC_READING = "true";
  f.env.FIRECRAWL_DAILY_ENABLED = "true";
  const plainPublic = `<!doctype html><html><head><title>World News</title><link rel="canonical" href="${bbcComUrl}"></head><body><article><h1>World News</h1>${Array.from({ length: 22 }, (_, i) =>
    `<p>Dispatch ${i} describes independent reporting from international bureaus covering climate science, public policy and economic research across multiple regions.</p>`).join("")}</article></body></html>`;

  let redirectTarget = bbcComUrl;
  t.mock.method(globalThis, "fetch", async (target, init) => {
    if (String(target).startsWith("https://www.bbc.co.uk/")) {
      return new Response(null, { status: 403 });
    }
    if (init.method === "GET") return usage(10);
    return Response.json({
      success: true,
      data: { rawHtml: plainPublic, metadata: { statusCode: 200, sourceURL: bbcUkUrl, url: redirectTarget } },
    });
  });

  const okOutcome = await recoverScheduledArticle(f.env, day, { item: bbcItem, stillEligible: async () => true });
  assert.equal(okOutcome, "saved");
  const saved = await f.store.get(readingKey(bbcUkUrl)).json();
  assert.equal(saved.canonical_url, bbcUkUrl);
  assert.equal(saved.extractor_provider, "firecrawl");

  // Cross-domain, subscription/paywall, section/subsection, and unrelated-article redirects must fail closed with provider_failed.
  for (const badTarget of [
    "https://other.example.com/news/articles/c123456",
    "https://www.bbc.com/subscribe",
    "https://www.bbc.com/subscription",
    "https://www.bbc.com/register",
    "https://www.bbc.com/paywall",
    "https://www.bbc.com/section/world",
    "https://www.bbc.com/section/world/europe",
    "https://www.bbc.com/news/articles/c999999",
  ]) {
    f.store.delete(readingKey(bbcUkUrl));
    f.store.delete(prefix + "recent/" + readingKey(bbcUkUrl).slice(READING_PREFIX.length));
    f.store.delete(prefix + day + "/reservations.json");
    redirectTarget = badTarget;
    const outcome = await recoverScheduledArticle(f.env, day, { item: bbcItem, stillEligible: async () => true });
    assert.equal(outcome, "provider_failed", badTarget);
    assert.equal(f.store.has(readingKey(bbcUkUrl)), false);
  }
});

test("Firecrawl recovery fails closed (still_restricted) on ~290w metered paywall previews including CSS-module 5-word publisher gates", async t => {
  const { recoverScheduledArticle } = await import("../firecrawl-recovery.ts");
  for (const [label, articleUrl, sourceDomain, sourceSlug, sourceName, gateHtml] of [
    [
      "Atlantic banner",
      "https://www.theatlantic.com/ideas/archive/2026/12/paid-feature/123456/",
      "theatlantic.com",
      "the-atlantic",
      "The Atlantic",
      '<div class="paywall-banner"><p>Subscribe to The Atlantic to continue reading.</p></div>',
    ],
    [
      "NYT CSS-module gate",
      "https://www.nytimes.com/2026/12/23/business/economy-tariffs-report.html",
      "nytimes.com",
      "nytimes",
      "The New York Times",
      '<div class="metered-gate"><p>Subscribe to The New York Times to continue reading.</p></div>',
    ],
  ]) await t.test(label, async sub => {
    const f = setup(sub);
    const evidence = {
      content_kind: "article", domain: sourceDomain, evidence_level: "metadata_only",
      source: sourceName, title: f.item.title,
    };
    const item = {
      ...f.item,
      canonical_url: articleUrl,
      source_domain: sourceDomain,
      source_slug: sourceSlug,
      source_name: sourceName,
      jev_evidence_hash: createHash("sha256").update(JSON.stringify(evidence)).digest("hex"),
    };
    f.env.DISCOVER_AUTOMATIC_READING = "true";
    f.env.FIRECRAWL_DAILY_ENABLED = "true";
    const meteredPreviewHtml = `<!doctype html><html><head><title>Paid Feature</title></head><body>
      <article><h1>Paid Feature</h1>${Array.from({ length: 12 }, (_, i) =>
        `<p>Preview paragraph ${i} examines historical institutional shifts, fiscal constraints, and global energy markets across major democracies.</p>`).join("")}</article>
      ${gateHtml}
    </body></html>`;

    sub.mock.method(globalThis, "fetch", async (target, init) => {
      if (String(target).startsWith(`https://www.${sourceDomain}/`)) {
        return new Response(null, { status: 403 });
      }
      if (init.method === "GET") return usage(10);
      return Response.json({
        success: true,
        data: { rawHtml: meteredPreviewHtml, metadata: { statusCode: 200, sourceURL: articleUrl, url: articleUrl } },
      });
    });

    const outcome = await recoverScheduledArticle(f.env, day, { item, stillEligible: async () => true });
    assert.equal(outcome, "still_restricted", label);
    assert.equal(f.store.has(readingKey(articleUrl)), false, label);
  });
});
