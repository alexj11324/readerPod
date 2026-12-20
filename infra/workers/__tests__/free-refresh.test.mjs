import assert from "node:assert/strict";
import { test } from "node:test";
import { runFreeRefresh, runJevRefresh } from "../free-refresh.ts";

test("free refresh requires directory, isolates bindings, resumes selective outbox and preserves daily catalog", async t => {
  const store = new Map(), sent = [];
  let online = false, fail = true, calls = 0;
  const env = {
    AI: { run() { calls++; } }, TYPESAFE_API_KEY: "test",
    WORKER_SHARED_SECRET: "test", BACKEND_ORIGIN: "https://backend.example",
    IMPORT_QUEUE: { async send(msg) {
      if (fail) throw new Error("offline");
      sent.push(msg);
    } },
    CONTENT_BUCKET: {
      async put(k, v) { store.set(k, v); return {}; },
      async get(k) { return store.has(k) ? { etag: k, json: async () => JSON.parse(store.get(k)) } : null; },
    },
  };
  const before = globalThis.fetch;
  t.after(() => { globalThis.fetch = before; });
  globalThis.fetch = async url => {
    if (String(url).startsWith(env.BACKEND_ORIGIN)) {
      return Response.json({ sources: online ? [{
        slug: "fixture", name: "Fixture", domain: "fixture.example",
        feed_url: "https://fixture.example/feed", topics: ["science"], is_active: true, is_withdrawn: false,
      }] : [] });
    }
    if (String(url) !== "https://fixture.example/feed") return new Response(null, { status: 304 });
    return new Response("<rss><channel><item><title>The deep history of early stars and the origin of the universe</title><link>https://fixture.example/p/stars</link></item></channel></rss>");
  };
  await assert.rejects(runFreeRefresh(env, "job"), /directory_unavailable/);
  online = true;
  await assert.rejects(runFreeRefresh(env, "job"), /outbox_failed/);
  fail = false;
  globalThis.fetch = async () => { calls++; throw new Error("unexpected replay"); };
  await runFreeRefresh(env, "job");
  await runFreeRefresh(env, "job");
  assert.equal(calls, 0);
  assert.deepEqual(sent.map(m => m.kind), ["discover_catalog_pg_sync"]);
  assert.deepEqual(sent[0].canonical_urls, ["https://fixture.example/p/stars"]);
  assert.equal(JSON.parse(store.get("discover/free-refresh/job/complete.json")).tagged, 1);
  assert.equal(store.has("discover/catalog_v1.json"), false);
  assert.equal([...store.keys()].some(k => k.startsWith("discover/daily-run/")), false);
});

function jevFixture(t, sourceStatus = { is_withdrawn: false }) {
  const fetched = [];
  const store = new Map(), sent = [], calls = [], forbidden = [];
  const env = {
    WORKER_SHARED_SECRET: "test", BACKEND_ORIGIN: "https://backend.example",
    CF_AIG_GATEWAY_ID: "test-gateway", CF_AIG_TOKEN: "gateway",
    FIRECRAWL_API_KEY: "forbidden", CF_AIG_FIRECRAWL_PROVIDER: "firecrawl",
    PUBLISHER_BRAND_FIRECRAWL_ENABLED: "true",
    IMPORT_QUEUE: { async send(message) { sent.push(message); } },
    CONTENT_BUCKET: {
      async put(key, value) { store.set(key, value); return {}; },
      async get(key) { return store.has(key) ? { etag: key, json: async () => JSON.parse(store.get(key)) } : null; },
    },
    AI: { async run(model, { state }, options) {
      calls.push([model, options.gateway.id]);
      const answers = {};
      for (const key of Object.keys(state.articles)) {
        for (const [field, choice] of Object.entries({
          content_format: "standalone_essay_or_report", primary_topic: "science", timeliness_type: "evergreen_deep",
        })) {
          answers[key + "_" + field] = { type: "choice", choice, confidence: 0.95, probabilities: { [choice]: 0.95 } };
        }
        for (const field of ["is_standalone_reading", "has_substantive_information", "fits_canonical_topic",
          "is_promotional_dominant", "is_seo_filler_or_repetitive"]) {
          answers[key + "_" + field] = { type: "noul", noul: /promotional|seo/.test(field) ? 0.01 : 0.96 };
        }
        answers[key + "_substantive_depth_score"] = { type: "score", score: 2.8, confidence: 0.95 };
      }
      return { model: "jev-1.14.0", answers, usage: { input_tokens: 1500, output_tokens: 0 } };
    } },
  };
  t.mock.method(globalThis, "fetch", async input => {
    const url = String(input.url || input);
    if (/firecrawl|gateway\.ai\.cloudflare|typesafe\.ai/i.test(url)) forbidden.push(url);
    if (url.startsWith(env.BACKEND_ORIGIN)) return Response.json({ sources: [{
      slug: "fixture", name: "Fixture", domain: "fixture.example",
      feed_url: "https://fixture.example/feed", topics: ["history"], is_active: true, ...sourceStatus,
    }] });
    if (url === "https://fixture.example/feed") fetched.push(url);
    if (url !== "https://fixture.example/feed") return new Response(null, { status: 304 });
    return new Response("<rss><channel><item><title>The deep history of early stars and the origin of the universe</title><link>https://fixture.example/p/stars</link><author>Angela Smith</author></item></channel></rss>");
  });
  return { env, store, sent, calls, forbidden, fetched };
}

test("a directory without an explicit withdrawal state cannot authorize a free or Jev refresh", async t => {
  const { env, store, sent, calls, forbidden, fetched } = jevFixture(t, {});
  await assert.rejects(runFreeRefresh(env, "missing"), /invalid_free_snapshot/);
  await assert.rejects(runJevRefresh(env, "missing"), /invalid_jev_snapshot/);
  assert.deepEqual([fetched, sent, calls, forbidden], [[], [], [], []]);
  assert.equal([...store.keys()].some(k => k.endsWith("/snapshot.json") || k.endsWith("/complete.json")), false);
});

test("Jev refresh isolates paid calls, accounts once, and replays only its own selective outbox", async t => {
  const { env, store, sent, calls, forbidden } = jevFixture(t);
  store.set("discover/free-refresh/job/complete.json", "{}");
  const offline = { ...env, IMPORT_QUEUE: { async send() { throw new Error("offline"); } } };
  await assert.rejects(runJevRefresh(offline, "job"), /jev_refresh_outbox_failed/);
  const prefix = "discover/jev-refresh/job/";
  const snapshot = JSON.parse(store.get(prefix + "snapshot.json"));
  assert.equal(snapshot.jev_enriched_count, 1);
  assert.equal(snapshot.items[0].jev_primary_topic, "science");
  assert.deepEqual(calls, [["typesafe/jev-1.14.0", "test-gateway"]]);
  const budget = [...store.keys()].find(key => key.startsWith("discover/jev-budget/"));
  assert.equal(JSON.parse(store.get(budget)).calls, 1);
  await runJevRefresh({ ...env, AI: undefined }, "job");
  await runJevRefresh(env, "job");
  assert.deepEqual(sent.map(m => [m.kind, m.sync_key]), [["discover_catalog_pg_sync", "jev-refresh:job:0"]]);
  assert.deepEqual(JSON.parse(store.get(prefix + "complete.json")).keys, ["jev-refresh:job:0"]);
  assert.equal(store.has("discover/catalog_v1.json"), false);
  assert.deepEqual(forbidden, []);
  assert.equal(calls.length, 1);
});

test("Jev refresh enforces configuration and operator spending limits", async t => {
  const { env, store, calls, forbidden } = jevFixture(t);
  await assert.rejects(runJevRefresh({ ...env, AI: undefined }, "missing"), /jev_refresh_unconfigured/);
  for (const [id, limits] of Object.entries({
    kill: { COST_KILL_SWITCH: "true" },
    month: { JEV_MONTHLY_BUDGET_USD: "0" },
    action: { EDGE_ACTION_BUDGET_CAP_MICROUSD: "0" },
  })) {
    await runJevRefresh({ ...env, ...limits }, id);
    const report = JSON.parse(store.get("discover/jev-refresh/" + id + "/complete.json"));
    assert.equal(report.jev_enriched_count, 0);
    assert.match(report.jev_last_error, /budget|kill_switch|cap/);
  }
  assert.deepEqual(calls, []);
  assert.deepEqual(forbidden, []);
});

test("Jev refresh reuses current assessments without replacing the daily catalog", async t => {
  const { env, store, calls, forbidden } = jevFixture(t);
  await runJevRefresh(env, "prior");
  const prior = store.get("discover/jev-refresh/prior/snapshot.json");
  store.set("discover/catalog_v1.json", prior);
  await runJevRefresh(env, "next");
  const report = JSON.parse(store.get("discover/jev-refresh/next/complete.json"));
  assert.equal(report.jev_total_assessed_count, 1);
  assert.equal(report.jev_enriched_count, 0);
  assert.equal(store.get("discover/catalog_v1.json"), prior);
  assert.equal(calls.length, 1);
  assert.deepEqual(forbidden, []);
});

test("publisher scope honors withdrawals, only fetches registered feeds and emits selective Jev sync", async t => {
  const { env, store, sent, calls } = jevFixture(t);
  const { PUBLISHER_FEEDS } = await import("../publisher-feeds.ts");
  const active = PUBLISHER_FEEDS.filter(s => ["techcrunch", "time-magazine", "al-jazeera", "new-republic", "guardian-technology"].includes(s.slug));
  const [techcrunch, suspended] = active;
  const visited = new Set();
  const original = globalThis.fetch;
  globalThis.fetch = async input => {
    const url = String(input.url || input);
    if (url.startsWith(env.BACKEND_ORIGIN)) return Response.json({ sources: active.map(x=>({
      slug:x.slug,name:x.name,domain:x.domain,feed_url:x.feedUrl,topics:["business"],
      is_active:x!==suspended,is_withdrawn:x===suspended,
    })) });
    visited.add(url);
    if (url !== techcrunch.feedUrl) return new Response(null, { status: 304 });
    return new Response(`<rss><channel><item><title>How AI oversight changes the working day</title>
      <link>https://techcrunch.com/article/ai-at-work/</link><pubDate>${new Date().toUTCString()}</pubDate>
      </item></channel></rss>`);
  };
  t.after(() => { globalThis.fetch = original; });
  await assert.rejects(runJevRefresh(env, "bad", "unknown"), /invalid_jev_scope/);
  await runJevRefresh(env, "focused", "publisher_feeds");
  assert.deepEqual(visited, new Set(active.filter(s => s !== suspended).map(s => s.feedUrl)));
  assert.equal(calls.length, 1);
  assert.equal(sent.length, 1);
  assert.deepEqual(sent[0].canonical_urls, ["https://techcrunch.com/article/ai-at-work"]);
  assert.equal(store.has("discover/catalog_v1.json"), false);
});

for (const mask of [1, 2, 3])
test("retry uses only previously failed registered publishers and records an empty attempt, mask=" + mask, async t => {
  const { env, store, sent, calls } = jevFixture(t);
  const parent = "a".repeat(32);
  await assert.rejects(runJevRefresh(env, "bad", "publisher_feeds", "../bad"), /invalid_retry_parent/);
  await assert.rejects(runJevRefresh(env, "bad", "publisher_feeds", parent), /no_failed_sources/);
  const failed = ["techcrunch", "time-magazine"].filter((_, i) => mask & (1 << i));
  store.set("discover/jev-refresh/" + parent + "/complete.json", JSON.stringify({
    failed_sources: [...failed, "fixture", "https://untrusted.example/", ...failed],
  }));
  const visited = new Set();
  const original = globalThis.fetch;
  globalThis.fetch = async input => {
    const url = String(input.url || input);
    if (url.startsWith(env.BACKEND_ORIGIN)) {
      const {PUBLISHER_FEEDS}=await import("../publisher-feeds.ts");
      return Response.json({sources:PUBLISHER_FEEDS.filter(x=>["techcrunch","time-magazine"].includes(x.slug))
        .map(x=>({slug:x.slug,name:x.name,domain:x.domain,feed_url:x.feedUrl,is_active:true,is_withdrawn:false}))});
    }
    visited.add(url);
    if (url.includes("techcrunch.com")) return new Response("", { status: 403 });
    return new Response("<html>unavailable</html>");
  };
  t.after(() => { globalThis.fetch = original; });
  await runJevRefresh(env, "retry", "publisher_feeds", parent);
  const urls = {techcrunch:"https://techcrunch.com/feed/", "time-magazine":"https://time.com/feed/"};
  assert.deepEqual(visited, new Set(failed.map(id => urls[id])));
  const report = JSON.parse(store.get("discover/jev-refresh/retry/failed.json"));
  const errors = {techcrunch:"http_403", "time-magazine":"no_eligible_items"};
  assert.deepEqual(report.source_failures, Object.fromEntries(failed.map(id => [id, errors[id]])));
  assert.equal(report.retryOf, parent);
  assert.equal(sent.length, 0);
  assert.equal(calls.length, 0);
});

test("publication index isolation includes only eligible external references and sends metadata through Jev", async t => {
  const { env, store, calls, sent } = jevFixture(t);
  const { PUBLICATION_INDEXES } = await import("../publication-index.ts");
  const visited = new Set();
  const original = globalThis.fetch;
  globalThis.fetch = async input => {
    const url = String(input.url || input);
    if (url.startsWith(env.BACKEND_ORIGIN)) return Response.json({sources:PUBLICATION_INDEXES
      .filter(x=>["index-cnbc","index-national-geographic"].includes(x.slug))
      .map(x=>({slug:x.slug,name:x.name,domain:x.domain,feed_url:x.feedUrl,is_active:true,is_withdrawn:false}))});
    visited.add(url);
    if (url.includes("www.bing.com") && url.includes("nationalgeographic.com")) return new Response(
      `<rss><channel><item><title>What changed in the world economy this year</title>
      <pubDate>${new Date().toUTCString()}</pubDate>
      <link>https://www.nationalgeographic.com/world/article/example</link></item></channel></rss>`);
    return new Response("", { status: 503 });
  };
  t.after(() => { globalThis.fetch = original; });
  await runJevRefresh(env, "indexed", "publication_indexes");
  const report = JSON.parse(store.get("discover/jev-refresh/indexed/complete.json"));
  assert.equal(report.source_count, 2);
  assert.equal(report.synced_sources, 1);
  assert.equal(report.jev_enriched_count, 1);
  assert.equal(report.source_failures["index-ap"], undefined);
  assert.equal(calls.length, 1);
  assert.deepEqual(sent[0].canonical_urls, ["https://www.nationalgeographic.com/world/article/example"]);
  assert.deepEqual(new Set([...visited].map(url => new URL(url).hostname)),
    new Set(["www.bing.com", "public.api.bsky.app", "hn.algolia.com"]));
});

for (const mode of ["free", "jev"])
test("selective "+mode+" capture stages all returned index links and reuses exact source work before any provider dispatch", async t=>{
  const { env, store, calls, sent } = jevFixture(t);
  const { PUBLICATION_INDEXES } = await import("../publication-index.ts");
  const index=PUBLICATION_INDEXES[0];
  env.JEV_MONTHLY_BUDGET_USD="0"; // Exercise route without actually calling a provider.
  const source={slug:index.slug,name:index.name,domain:index.domain,feed_url:index.feedUrl,
    kind:"curator",is_active:true,is_withdrawn:false,daily_candidate_budget:10};
  let queries=0, blockedQueue=true;
  const heads=[];
  const date=new Date().toISOString();
  const direct=Array.from({length:31},(_,i)=>"https://www."+index.domain+"/world/operator-direct-"+i);
  const short=Array.from({length:15},(_,i)=>"https://reut.rs/operator-"+i);
  const resolved=short.map((_,i)=>"https://www."+index.domain+"/world/operator-resolved-"+i);
  const cards=[...direct,...short].map((uri,i)=>({post:{author:{handle:index.domain},record:{createdAt:date},
    embed:{external:{title:"Synthetic science and research reporting "+i,uri}}}}));
  const localFetch=globalThis.fetch;
  t.mock.method(globalThis,"fetch",async(input,init)=>{
    const u=String(input.url||input);
    if(u.startsWith(env.BACKEND_ORIGIN))return Response.json({sources:[source]});
    if(u===index.feedUrl){queries++;return Response.json({feed:cards});}
    const ix=short.indexOf(u);
    assert.notEqual(ix,-1,"no destination, other feed, or model network call");
    assert.equal(init.method,"HEAD");heads.push(u);
    return new Response(null,{status:302,headers:{location:resolved[ix]}});
  });
  const originalSend=env.IMPORT_QUEUE.send;
  env.IMPORT_QUEUE.send=async m=>{
    if(blockedQueue) throw Error("synthetic outbox interruption");
    return originalSend(m);
  };
  const run=()=>mode==="free"?runFreeRefresh(env,"wide"):runJevRefresh(env,"wide","publication_indexes");
  const prefix="discover/"+mode+"-refresh/wide/";
  await assert.rejects(run(),/discover_operator_capture_pending/);
  const sourceKey=[...store.keys()].find(k=>k.startsWith(prefix+"source-"));
  const prepared=JSON.parse(store.get(sourceKey));
  assert.equal(prepared.items.length,43);
  assert.equal(prepared.indexContinuation.pending.length,3);
  assert.deepEqual([queries, heads.length, calls.length, sent.length],[1,12,0,0]);
  assert.equal(store.has(prefix+"snapshot.json"),false);
  await assert.rejects(run(),/outbox_failed/);
  assert.deepEqual([queries, heads.length, calls.length, sent.length],[1,15,0,0]);
  blockedQueue=false;
  globalThis.fetch=async()=>assert.fail("final snapshot replay must not fetch either origin or provider");
  try { await run();await run(); } finally { globalThis.fetch=localFetch; }
  assert.deepEqual(heads,short);
  assert.deepEqual(new Set(sent.flatMap(m=>m.canonical_urls)),new Set([...direct,...resolved]));
  assert.equal(sent.length,2);
  assert.equal(store.has("discover/catalog_v1.json"),false);
  assert.equal([...store.keys()].some(k=>k.startsWith("discover/daily-run/")),false);
});

test("learned RSS-only authority prevents a saved operator archive cursor from being replayed", async t=>{
  const {env,store,calls,sent}=jevFixture(t);
  const domain="scope-change-fixture.example", feed="https://"+domain+"/rss", next=feed+"?page=2";
  const originCalls=[];
  t.mock.method(globalThis,"fetch",async(input)=>{
    const url=String(input.url||input);
    if(url.startsWith(env.BACKEND_ORIGIN))return Response.json({sources:[{
      slug:"scope-change",name:"Synthetic source",domain,feed_url:feed,kind:"publisher",
      is_active:true,is_withdrawn:false,
    }]});
    originCalls.push(url);
    assert.equal(url,feed,"the hold must take effect before network");
    return new Response('<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom"><channel>'+
      '<title>Same returning feed with no generator marker</title><atom:link rel="next" href="'+next+'"/>'+
      '<item><title>Public synthetic reporting</title><link>https://'+domain+'/p/report</link></item>'+
      '</channel></rss>',{headers:{"content-type":"application/rss+xml"}});
  });
  const run=()=>runFreeRefresh(env,"scope-change");
  await assert.rejects(run(),/discover_operator_capture_pending/);
  const sourceKey=[...store.keys()].find(key=>key.startsWith("discover/free-refresh/scope-change/source-"));
  assert.equal(JSON.parse(store.get(sourceKey)).continuation.url,next);
  store.set("discover/rss-only/v1.json",JSON.stringify([domain]));
  await run();
  assert.deepEqual(originCalls,[feed,feed]);
  assert.equal(JSON.parse(store.get(sourceKey)).continuation,undefined);
  const report=JSON.parse(store.get("discover/free-refresh/scope-change/complete.json"));
  assert.equal(report.source_failures["scope-change"],"feed_continuation_unavailable");
  assert.deepEqual(sent.flatMap(m=>m.canonical_urls),["https://"+domain+"/p/report"]);
  assert.equal(calls.length,0);
});

for(const status of [404,410,503,200,"clipped"]) test("operator RSS continuation settlement "+status, async t=>{
  const {env,store,calls,sent}=jevFixture(t);
  const domain="rss-review-fixture-fixture.example", feed="https://"+domain+"/rss", next=feed+"?page=2";
  const originCalls=[];
  t.mock.method(globalThis,"fetch",async(input)=>{
    const url=String(input.url||input);
    if(url.startsWith(env.BACKEND_ORIGIN))return Response.json({sources:[{
      slug:"rss-review-fixture",name:"Synthetic source",domain,feed_url:feed,kind:"publisher",
      is_active:true,is_withdrawn:false,
    }]});
    originCalls.push(url);
    if(url===next && status==="clipped") return new Response(
      '<rss><channel><title>Fixture</title><item><title>Remainder clipped</title><description>'+
      'x'.repeat(4*1024*1024)+'</description><link>https://'+domain+'/p/unconfirmed</link></item></channel></rss>',
      {headers:{"content-type":"application/rss+xml"}});
    if(url===next) return status===200 ? new Response("<rss><channel><title>Fixture</title><item><title>Remaining public story</title><link>https://"+domain+"/p/tail</link></item></channel></rss>",{headers:{"content-type":"application/rss+xml"}}) : new Response(null,{status});
    assert.equal(url,feed);
    return new Response('<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom"><channel>'+
      '<title>Same returning feed with no generator marker</title><atom:link rel="next" href="'+next+'"/>'+
      '<item><title>Public synthetic reporting</title><link>https://'+domain+'/p/report</link></item>'+
      '</channel></rss>',{headers:{"content-type":"application/rss+xml"}});
  });
  const run=()=>runFreeRefresh(env,"rss-review-fixture");
  await assert.rejects(run(),/discover_operator_capture_pending/);
  const sourceKey=[...store.keys()].find(key=>key.startsWith("discover/free-refresh/rss-review-fixture/source-"));
  assert.equal(JSON.parse(store.get(sourceKey)).continuation.url,next);
  const prefix="discover/free-refresh/rss-review-fixture/";
  if(status===503) {
    await assert.rejects(run(),/discover_operator_capture_pending/);
    assert.equal(JSON.parse(store.get(sourceKey)).continuation.url,next);
    assert.equal(store.has(prefix+"complete.json"),false);
    assert.equal(sent.length,0);
  } else {
    await run();
    await run();
    assert.equal(store.has(prefix+"complete.json"),status===200);
    assert.equal(store.has(prefix+"partial.json"),status!==200);
    assert.deepEqual(new Set(sent.flatMap(m=>m.canonical_urls)),new Set(
      ["/p/report",...(status===200?["/p/tail"]:[])].map(path=>"https://"+domain+path)));
    if(status!==200) {
      assert.equal(JSON.parse(store.get(prefix+"partial.json")).incomplete_sources,1);
      assert.equal(JSON.parse(store.get(sourceKey)).operatorIncomplete.cursor.url,next);
    }
  }
  assert.deepEqual(originCalls,[feed,next]);
  assert.equal(calls.length,0);
});

test("legacy queue exhausts bounded shortlink work with explicit partial metadata-only handoff, without paid retry", async t=>{
  const worker=(await import("../index.ts")).default;
  const {env,store,calls,sent}=jevFixture(t);
  const {PUBLICATION_INDEXES}=await import("../publication-index.ts");
  const index=PUBLICATION_INDEXES[0], prefix="discover/jev-refresh/partial-case/";
  const date=new Date().toISOString(), short="https://reut.rs/still-unavailable";
  const direct=Array.from({length:16},(_,i)=>"https://www."+index.domain+"/world/synthetic-terminal-"+i);
  const source={slug:index.slug,name:index.name,domain:index.domain,feed_url:index.feedUrl,
    kind:"curator",is_active:true,is_withdrawn:false,daily_candidate_budget:10};
  let query=0, head=0, failQueue=true;
  t.mock.method(globalThis,"fetch",async(input,init)=>{
    const u=String(input.url||input);
    if(u.startsWith(env.BACKEND_ORIGIN))return Response.json({sources:[source]});
    if(u===index.feedUrl){query++;return Response.json({feed:[...direct,short].map((uri,i)=>({post:{
      author:{handle:index.domain},record:{createdAt:date},embed:{external:{title:"Synthetic verified result "+i,uri}},
    }}))});}
    assert.equal(u,short);assert.equal(init.method,"HEAD");head++;
    return new Response(null,{status:503});
  });
  const send=env.IMPORT_QUEUE.send;
  env.IMPORT_QUEUE.send=async message=>{
    if(failQueue)throw Error("synthetic unavailable handoff");
    return send(message);
  };
  let acks=0,retries=0;
  const deliver=attempts=>worker.queue({queue:"readerpod-import-jobs",messages:[{
    body:{kind:"discover_jev_refresh",scope:"publication_indexes"},id:"partial-case",attempts,
    ack(){acks++;},retry(){retries++;},
  }]},env,{waitUntil(){}});
  await deliver(4);
  assert.deepEqual([acks,retries,query,head,calls.length,sent.length],[0,1,1,1,0,0]);
  await deliver(5);
  assert.deepEqual([acks,retries,query,head,calls.length,sent.length],[0,2,1,2,0,0]);
  assert.equal(JSON.parse(store.get(prefix+"snapshot.json")).operator_pending_sources,1);
  assert.equal(store.has(prefix+"partial.json"),false);
  assert.equal(store.has(prefix+"complete.json"),false);
  failQueue=false;
  t.mock.method(globalThis,"fetch",async()=>assert.fail("final saved snapshot delivery must not request the origin or model"));
  await deliver(6);
  await deliver(6);
  assert.deepEqual([acks,retries,query,head,calls.length,sent.length],[2,2,1,2,0,1]);
  assert.deepEqual(new Set(sent[0].canonical_urls),new Set(direct));
  const terminal=JSON.parse(store.get(prefix+"partial.json"));
  assert.deepEqual(terminal,{reason:"source_continuation_remaining",pending_sources:1,metadata_handed_off:16,
    keys:["free-refresh:operator-partial:jev:partial-case:0"],paid_review:"not_attempted"});
  assert.equal(store.has(prefix+"complete.json"),false);
  const pending=[...store.keys()].find(key=>key.startsWith(prefix+"source-"));
  assert.equal(JSON.parse(store.get(pending)).indexContinuation.pending[0].url,short);
});

for(const restricted of [false,true]) test("operator RSS head looping continuation, restricted="+restricted, async t=>{
  const {env,store,calls,sent}=jevFixture(t);
  const domain=restricted?"head-only-fixture.substack.com":"looping-fixture.example";
  const feed="https://"+domain+"/feed", article="https://"+domain+"/p/story";
  const prefix="discover/free-refresh/looping-cursor/";
  const requests=[];
  t.mock.method(globalThis,"fetch",async input=>{
    const url=String(input.url||input);
    if(url.startsWith(env.BACKEND_ORIGIN))return Response.json({sources:[{
      slug:"looping-cursor",name:"Fixture",domain,feed_url:feed,kind:"publisher",is_active:true,is_withdrawn:false,
    }]});
    requests.push(url);
    assert.equal(url,feed);
    return new Response('<rss xmlns:atom="http://www.w3.org/2005/Atom"><channel><title>Fixture</title>'+
      '<atom:link rel="next" href="'+feed+'"/><item><title>Safe source prefix</title><link>'+article+'</link></item>'+
      '</channel></rss>',{headers:{"content-type":"application/rss+xml"}});
  });
  await runFreeRefresh(env,"looping-cursor");
  await runFreeRefresh(env,"looping-cursor");
  assert.equal(store.has(prefix+"complete.json"),restricted);
  assert.equal(store.has(prefix+"partial.json"),!restricted);
  assert.deepEqual(requests,[feed]);
  assert.deepEqual(sent.flatMap(m=>m.canonical_urls),[article]);
  assert.equal(calls.length,0);
});
